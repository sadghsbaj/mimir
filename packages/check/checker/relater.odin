#+vet explicit-allocators
// Core type relation state, public entry points, dispatch loop, and discriminated union splitting.
package checker

import "core:mem"
import "mimir:diag"
import sp "mimir:span"
import "mimir:str"
import binder "mimir_check:binder"
import ct "mimir_check:types"

Relation_Kind :: enum u8 {
	Identity       = 0,
	Subtype        = 1,
	Strict_Subtype = 2,
	Assignable     = 3,
	Comparable     = 4,
}

Relater_Key :: struct {
	source: ct.Type_Id,
	target: ct.Type_Id,
	state:  u8,
	kind:   Relation_Kind,
}

// Structured mismatch details recorded on relation failure for crisp AI-first diagnostics.
Mismatch_Info :: struct {
	has_mismatch:      bool,
	source:            ct.Type_Id,
	target:            ct.Type_Id,
	prop_name:         str.Atom,
	prop_path:         [4]str.Atom,
	prop_path_len:     u8,
	missing_prop:      bool,
	excess_prop:       bool,
	weak_type:         bool,
	private_mismatch:  bool,
	readonly_mismatch: bool,
}

MAX_RELATE_CALL_DEPTH :: 128
RELATER_KEY_STACK_CAP :: 256
RELATER_KEY_UNSET     :: ~u64(0)
RELATER_KEY_WRAPPED   :: u64(1) << 63 // set when stack entry required `_recursion_identity_target` unwrapping

@(private = "file")
_ERASED_SIG_INIT_CAP :: u32(64)

@(private = "package")
_Erased_Sig_Entry :: struct {
	src:           ct.Sig_Id, // SIG_ID_NONE == empty
	erased_params: ct.Sig_Id, // params + this_param erased, type_params cleared; raw return_type & predicate
	erased_mapper: ct.Mapper_Id, // mapper mapping src.type_params -> any for lazy return/predicate erasure
	erased_ret:    ct.Type_Id, // lazily erased return_type
	erased_pred:   ct.Type_Id, // lazily erased predicate.type_id
	ret_erased:    bool,
}

@(private = "file")
_Erased_Sig_Cache :: struct {
	entries: []_Erased_Sig_Entry,
	count:   u32,
	mask:    u32,
	alloc:   mem.Allocator,
}

// Reusable coinductive relater state stored on `Checker` (zero per-call heap allocations).
Relater_State :: struct {
	source_stack:    [dynamic]ct.Type_Id,
	target_stack:    [dynamic]ct.Type_Id,
	source_keys:     [RELATER_KEY_STACK_CAP]u64, // cached `_recursion_identity_key` parallel to `source_stack`
	target_keys:     [RELATER_KEY_STACK_CAP]u64, // cached `_recursion_identity_key` parallel to `target_stack`
	maybe_keys:      [dynamic]Relater_Key,
	active_deferred: [dynamic]u64, // packed `(u64(source) << 32) | u64(target)` for deferred/non-object cycles
	erased_sigs:     _Erased_Sig_Cache, // lazily allocated `(sig_id -> erased-to-any sig_id)` cache
	prop_path_stack: [16]str.Atom,
	prop_path_depth: int,
	relation_count:        int,
	depth_limit:           int,
	budget_limit:          int,
	probe_inst_limit:      int, // >0 only inside empirical variance probes
	probe_type_limit:      int, // max `len(c.store.headers)` during an empirical variance probe
	probe_sig_limit:       int, // max `len(c.store.signatures)` during an empirical variance probe
	call_depth:            u32,
	expanding_flags:       u8,
	mismatch:              Mismatch_Info,
	report_errors:         bool,
	had_unreliable_cutoff: bool,
}

@(private = "package")
_relater_state_init :: proc(r: ^Relater_State, allocator: mem.Allocator) {
	r^ = Relater_State{
		depth_limit  = 100,
		budget_limit = 250_000,
		erased_sigs  = _Erased_Sig_Cache{alloc = allocator},
	}
	r.source_stack, _ = make([dynamic]ct.Type_Id, 0, 32, allocator)
	r.target_stack, _ = make([dynamic]ct.Type_Id, 0, 32, allocator)
	r.maybe_keys, _ = make([dynamic]Relater_Key, 0, 32, allocator)
	r.active_deferred, _ = make([dynamic]u64, 0, 32, allocator)
}

@(private = "package", require_results)
_relater_heap_bytes :: proc "contextless" (r: ^Relater_State) -> uint {
	if r == nil {
		return 0
	}
	return uint(len(r.erased_sigs.entries)) * size_of(_Erased_Sig_Entry)
}

@(private = "package")
_relater_state_destroy :: proc(r: ^Relater_State) {
	if r == nil {
		return
	}
	delete(r.source_stack)
	delete(r.target_stack)
	delete(r.maybe_keys)
	delete(r.active_deferred)
	if r.erased_sigs.entries != nil {
		delete(r.erased_sigs.entries, r.erased_sigs.alloc)
	}
	r^ = {}
}

@(private = "package", require_results)
_can_cache_relation :: #force_inline proc "contextless" (c: ^Checker, hits_before: u32) -> bool {
	return c.members_resolving_depth == 0 &&
		c.relater.probe_inst_limit == 0 &&
		c.instantiation_limit_hits == hits_before &&
		c.instantiation_count <= INSTANTIATION_COUNT_BUDGET &&
		!c.oom &&
		!c.file_aborted &&
		!c.store.budget_exceeded
}

@(private = "package", require_results)
_relater_should_abort :: #force_inline proc "contextless" (c: ^Checker) -> bool {
	return c.oom ||
		c.file_aborted ||
		c.store.budget_exceeded ||
		c.relater.relation_count > c.relater.budget_limit ||
		c.file_relation_steps > FILE_RELATION_BUDGET
}

@(private = "package", require_results)
_erased_sig_cache_get_ptr :: #force_inline proc "contextless" (
	m: ^_Erased_Sig_Cache,
	sig_id: ct.Sig_Id,
) -> ^_Erased_Sig_Entry {
	if len(m.entries) == 0 || sig_id == ct.SIG_ID_NONE {
		return nil
	}
	mask := m.mask
	slot := (u32(sig_id) * 2654435761) & mask
	for {
		e := &m.entries[slot]
		if e.src == ct.SIG_ID_NONE {
			return nil
		}
		if e.src == sig_id {
			return e
		}
		slot = (slot + 1) & mask
	}
}

@(private = "package")
_erased_sig_cache_put :: proc(
	m: ^_Erased_Sig_Cache,
	entry: _Erased_Sig_Entry,
) {
	if entry.src == ct.SIG_ID_NONE || entry.erased_params == ct.SIG_ID_NONE || m.alloc.procedure == nil {
		return
	}
	if len(m.entries) == 0 || (m.count + 1) * 4 >= u32(len(m.entries)) * 3 {
		new_cap := _ERASED_SIG_INIT_CAP if len(m.entries) == 0 else u32(len(m.entries)) * 2
		if new_cap > (u32(1) << 20) {
			return
		}
		new_entries, err := make([]_Erased_Sig_Entry, int(new_cap), m.alloc)
		if err != nil {
			return
		}
		new_mask := new_cap - 1
		for e in m.entries {
			if e.src == ct.SIG_ID_NONE {
				continue
			}
			slot := (u32(e.src) * 2654435761) & new_mask
			for new_entries[slot].src != ct.SIG_ID_NONE {
				slot = (slot + 1) & new_mask
			}
			new_entries[slot] = e
		}
		if m.entries != nil {
			delete(m.entries, m.alloc)
		}
		m.entries = new_entries
		m.mask = new_mask
	}
	mask := m.mask
	slot := (u32(entry.src) * 2654435761) & mask
	for {
		e := &m.entries[slot]
		if e.src == ct.SIG_ID_NONE {
			e^ = entry
			m.count += 1
			return
		}
		if e.src == entry.src {
			e^ = entry
			return
		}
		slot = (slot + 1) & mask
	}
}

@(private = "package", require_results)
_probe_budget_exceeded :: #force_inline proc "contextless" (c: ^Checker) -> bool {
	if c.relater.probe_inst_limit == 0 {
		return false
	}
	return (c.variance_cache.active_reliability & u8(ct.Relation_Result.Reports_Unmeasurable)) != 0 ||
		c.relater.relation_count > c.relater.budget_limit ||
		c.instantiation_count > c.relater.probe_inst_limit ||
		ct.store_type_count(&c.store) > c.relater.probe_type_limit ||
		ct.store_sig_count(&c.store) > c.relater.probe_sig_limit
}

@(private = "package", require_results)
_pack_relater_pair :: #force_inline proc "contextless" (source, target: ct.Type_Id) -> u64 {
	return (u64(source) << 32) | u64(target)
}

@(private = "package", require_results)
_is_relater_root :: #force_inline proc "contextless" (r: ^Relater_State) -> bool {
	return len(r.source_stack) == 0 && len(r.active_deferred) == 0
}

@(private = "package")
_relater_push_pair :: #force_inline proc(c: ^Checker, source, target: ct.Type_Id) {
	idx := len(c.relater.source_stack)
	_, _ = append(&c.relater.source_stack, source)
	_, _ = append(&c.relater.target_stack, target)
	if idx < RELATER_KEY_STACK_CAP {
		c.relater.source_keys[idx] = RELATER_KEY_UNSET
		c.relater.target_keys[idx] = RELATER_KEY_UNSET
	}
}

@(private = "package")
_relater_pop_pair :: #force_inline proc(c: ^Checker) {
	_ = pop(&c.relater.source_stack)
	_ = pop(&c.relater.target_stack)
}

@(private = "package", require_results)
_relater_source_keys :: #force_inline proc "contextless" (r: ^Relater_State) -> []u64 {
	n := min(len(r.source_stack), RELATER_KEY_STACK_CAP)
	return r.source_keys[:n]
}

@(private = "package", require_results)
_relater_target_keys :: #force_inline proc "contextless" (r: ^Relater_State) -> []u64 {
	n := min(len(r.target_stack), RELATER_KEY_STACK_CAP)
	return r.target_keys[:n]
}

@(private = "package", require_results)
_is_active_relation_pair :: #force_inline proc "contextless" (
	r: ^Relater_State,
	source, target: ct.Type_Id,
) -> bool {
	n := len(r.source_stack)
	for i in 0 ..< n {
		if r.source_stack[i] == source && r.target_stack[i] == target {
			return true
		}
	}
	return false
}

@(private = "package", require_results)
_is_in_maybe_keys :: #force_inline proc "contextless" (
	r: ^Relater_State,
	source, target: ct.Type_Id,
	state: u8,
	kind: Relation_Kind,
) -> bool {
	n := len(r.maybe_keys)
	if n == 0 {
		return false
	}
	start := n - 64 if n > 64 else 0
	for i := n - 1; i >= start; i -= 1 {
		mk := r.maybe_keys[i]
		if mk.source == source && mk.target == target && mk.state == state && mk.kind == kind {
			return true
		}
	}
	return false
}

@(private = "package")
_promote_maybe_keys_at_root :: proc(
	c: ^Checker,
	root_cache: ^ct.Relation_Cache,
	source, target: ct.Type_Id,
	state: u8,
	kind: Relation_Kind,
	hits_before: u32 = 0,
) {
	if _can_cache_relation(c, hits_before) && !c.relater.had_unreliable_cutoff {
		_ = ct.relation_cache_put(root_cache, source, target, u8(ct.Relation_Result.Succeeded), state)
		for mk in c.relater.maybe_keys {
			if mk.kind == kind || mk.kind == .Comparable {
				_ = ct.relation_cache_put(
					_cache_for_kind(c, mk.kind),
					mk.source,
					mk.target,
					u8(ct.Relation_Result.Succeeded),
					mk.state,
				)
			}
		}
	}
	clear(&c.relater.maybe_keys)
	c.relater.had_unreliable_cutoff = false
}

@(private = "package", require_results)
_is_active_deferred_pair :: #force_inline proc "contextless" (
	r: ^Relater_State,
	key: u64,
) -> bool {
	for k in r.active_deferred {
		if k == key {
			return true
		}
	}
	return false
}

// =============================================================================
// Public Relation Entry Points
// =============================================================================

@(require_results)
is_type_related_to :: proc(
	c: ^Checker,
	source, target: ct.Type_Id,
	kind: Relation_Kind,
) -> bool {
	if c == nil {
		return false
	}
	return _relate_entry(c, source, target, kind, false) != .False
}

@(require_results)
is_type_assignable_to :: proc(c: ^Checker, source, target: ct.Type_Id) -> bool {
	return is_type_related_to(c, source, target, .Assignable)
}

@(require_results)
is_type_subtype_of :: proc(c: ^Checker, source, target: ct.Type_Id) -> bool {
	return is_type_related_to(c, source, target, .Subtype)
}

@(require_results)
is_type_comparable_to :: proc(c: ^Checker, source, target: ct.Type_Id) -> bool {
	return is_type_related_to(c, source, target, .Comparable)
}

@(require_results)
is_type_identical_to :: proc(c: ^Checker, source, target: ct.Type_Id) -> bool {
	return is_type_related_to(c, source, target, .Identity)
}

// Check assignability and emit an actionable AI-first diagnostic on failure.
// Automatically upgrades to DIAG_T_EXCESS_PROPERTY or DIAG_T_WEAK_TYPE when detected.
check_type_assignable_to :: proc(
	c: ^Checker,
	source, target: ct.Type_Id,
	file_id: binder.File_Id,
	span: sp.Span,
	diag_code: diag.Diag_Code = diag.DIAG_T_TYPE_NOT_ASSIGNABLE,
) -> bool {
	if c == nil {
		return true
	}
	if _relate_entry(c, source, target, .Assignable, true) != .False {
		return true
	}
	_emit_assign_mismatch(c, source, target, c.relater.mismatch, file_id, span, diag_code)
	return false
}

@(private = "package")
_emit_assign_mismatch :: proc(
	c: ^Checker,
	source, target: ct.Type_Id,
	m: Mismatch_Info,
	file_id: binder.File_Id,
	span: sp.Span,
	diag_code: diag.Diag_Code = diag.DIAG_T_TYPE_NOT_ASSIGNABLE,
) {
	if m.has_mismatch && m.excess_prop {
		prop_str := prop_display_name(c, m.prop_name)
		emit_diag(
			c,
			file_id,
			span,
			diag.DIAG_T_EXCESS_PROPERTY,
			"excess_property",
			type_string(c, target),
			prop_str,
			"object literal may only specify known properties",
		)
		return
	}
	if m.has_mismatch && m.weak_type {
		emit_assign_error(
			c,
			file_id,
			span,
			diag.DIAG_T_WEAK_TYPE,
			source,
			target,
			"weak_type_no_common_props",
			"type has no properties in common with weak target type",
		)
		return
	}

	hint := ""
	if m.has_mismatch {
		m_copy := m
		path_str := _fmt_mismatch_path(c, &m_copy)
		if m.missing_prop && len(path_str) > 0 {
			hint = _fmt_arena_pair(c, "missing property: ", path_str)
		} else if m.private_mismatch && len(path_str) > 0 {
			hint = _fmt_arena_pair(c, "separate private/protected declarations of: ", path_str)
		} else if len(path_str) > 0 {
			hint = _fmt_arena_pair(c, "incompatible property: ", path_str)
		}
	}
	tag := "type_not_assignable"
	if diag_code == diag.DIAG_T_ARG_NOT_ASSIGNABLE {
		tag = "arg_not_assignable"
	} else if diag_code == diag.DIAG_T_CLASS_IMPLEMENTS {
		tag = "class_implements_mismatch"
	}
	emit_assign_error(c, file_id, span, diag_code, source, target, tag, hint)
}

// =============================================================================
// Core Relater Dispatch
// =============================================================================

@(private = "package", require_results)
_relate_entry :: proc(
	c: ^Checker,
	source, target: ct.Type_Id,
	kind: Relation_Kind,
	report: bool,
) -> ct.Ternary {
	// Fast path before touching relater stacks (re-entrant safe).
	if c.relater.call_depth == 0 && _is_relater_root(&c.relater) {
		if simple := is_simple_type_related_to(c, source, target, kind); simple != .Unknown {
			if simple == .False && report {
				c.relater.mismatch = {}
			}
			return simple
		}
		if report {
			c.relater.mismatch = {}
		}
		c.relater.relation_count = 0
		c.relater.expanding_flags = 0
		c.relater.prop_path_depth = 0
		c.relater.report_errors = report
		c.relater.had_unreliable_cutoff = false
		clear(&c.relater.maybe_keys)
		res := _relate_types(c, source, target, kind, true, true)
		if c.members_resolving_depth == 0 &&
			c.resolving_type_alias_depth == 0 &&
			len(c.variance_cache.stack) == 0 &&
			len(c.pending_heritage_merges) == 0 &&
			len(c.pending_constraint_checks) > 0 {
			saved_mismatch := c.relater.mismatch
			_drain_pending_constraint_checks(c)
			c.relater.mismatch = saved_mismatch
		}
		return res
	}
	// Re-entrant call (e.g. from eval_conditional_type / resolve_mapped_type / variance probe):
	// take the O(1) simple fast path and preserve outer mismatch/report state when `!report`.
	if simple := is_simple_type_related_to(c, source, target, kind); simple != .Unknown {
		return simple
	}
	saved_report := c.relater.report_errors
	if !report {
		c.relater.report_errors = false
	}
	res := _relate_types(c, source, target, kind, true, true)
	c.relater.report_errors = saved_report
	return res
}

@(private = "package", require_results)
_cache_for_kind :: #force_inline proc "contextless" (c: ^Checker, kind: Relation_Kind) -> ^ct.Relation_Cache {
	switch kind {
	case .Identity:
		return &c.relations.identity
	case .Subtype:
		return &c.relations.subtype
	case .Strict_Subtype:
		return &c.relations.strict_subtype
	case .Assignable:
		return &c.relations.assignable
	case .Comparable:
		return &c.relations.comparable
	}
	return &c.relations.assignable
}

// O(1) bitflag fast-path relation check returning .True, .False, or .Unknown (needs structural check).
@(require_results)
is_simple_type_related_to :: proc "contextless" (
	c: ^Checker,
	source, target: ct.Type_Id,
	kind: Relation_Kind,
) -> ct.Ternary {
	if source == target {
		return .True
	}
	if source == ct.TYPE_NONE || target == ct.TYPE_NONE {
		return .True
	}
	if source == ct.TYPE_ERROR || target == ct.TYPE_ERROR {
		return .True
	}
	// Permissive wildcard (`TYPE_WILDCARD`) relates to/from anything (including `never` in conditional checks).
	if (source == ct.TYPE_WILDCARD || target == ct.TYPE_WILDCARD) && kind != .Identity {
		return .True
	}

	sh := ct.store_header(&c.store, source)
	th := ct.store_header(&c.store, target)
	if sh == nil || th == nil {
		return .True
	}
	sf := sh.flags
	tf := th.flags

	if .Error_Flag in sf || .Error_Flag in tf {
		return .True
	}

	// Empirical variance probing markers: `TYPE_MARKER_SUB <: TYPE_MARKER_SUPER` only.
	if _is_variance_marker(source) || _is_variance_marker(target) {
		if kind == .Identity {
			return .True if source == target else .False
		}
		if source == ct.TYPE_MARKER_SUB && target == ct.TYPE_MARKER_SUPER {
			return .True
		}
		if .Never in sf || .Unknown in tf || .Any in tf {
			return .True
		}
		if .Any in sf && .Never not_in tf && (kind == .Assignable || kind == .Comparable) {
			return .True
		}
		if target == ct.TYPE_EMPTY_OBJECT && _is_variance_marker(source) {
			return .True
		}
		if (sf & (ct.TYPE_FLAGS_UNION_OR_INTERSECTION | ct.TYPE_FLAGS_INSTANTIABLE)) == {} &&
			(tf & (ct.TYPE_FLAGS_UNION_OR_INTERSECTION | ct.TYPE_FLAGS_INSTANTIABLE)) == {} {
			return .False
		}
		return .Unknown
	}

	if kind == .Identity {
		// Fresh vs regular of the same literal are identical in type identity.
		if sh.kind == .Literal && th.kind == .Literal &&
			ct.get_regular_type(&c.store, source) == ct.get_regular_type(&c.store, target) {
			return .True
		}
		// Distinct primitives cannot be identical.
		if (sf & ct.TYPE_FLAGS_PRIMITIVE) != {} && (tf & ct.TYPE_FLAGS_PRIMITIVE) != {} && sf != tf {
			return .False
		}
		if (.Any in sf) != (.Any in tf) || (.Unknown in sf) != (.Unknown in tf) || (.Never in sf) != (.Never in tf) {
			return .False
		}
		return .Unknown
	}

	// `never` is assignable/subtype/comparable to everything.
	if .Never in sf {
		return .True
	}
	// `unknown` accepts everything except `any` in `Strict_Subtype` (and in Comparable, everything is comparable to unknown).
	if .Unknown in tf && !(kind == .Strict_Subtype && (.Any in sf)) {
		return .True
	}
	if kind == .Comparable && (.Unknown in sf || .Never in tf) {
		return .True
	}

	// `any` rules (exact `tsgo` `relater.go:260`): `any` accepts everything; `any` is assignable/comparable
	// to everything EXCEPT `never`, and is NOT a Subtype/Strict_Subtype of non-any/non-unknown types!
	if .Any in tf {
		return .True
	}
	if .Any in sf {
		if .Never in tf && kind != .Comparable {
			return .False
		}
		if kind == .Subtype || kind == .Strict_Subtype {
			if (tf & (ct.TYPE_FLAGS_UNION_OR_INTERSECTION | ct.TYPE_FLAGS_INSTANTIABLE)) == {} {
				return .False
			}
			return .Unknown
		}
		return .True
	}

	// Non-never cannot be assigned to `never` (unless source is a union/intersection/type-param/deferred that might reduce).
	if .Never in tf {
		if (sf & (ct.TYPE_FLAGS_UNION_OR_INTERSECTION | ct.TYPE_FLAGS_INSTANTIABLE)) == {} {
			return .False
		}
	}

	// `unknown` as source is only assignable to `unknown`, `any`, or unions containing them.
	if .Unknown in sf {
		if (tf & (ct.TYPE_FLAGS_UNION_OR_INTERSECTION | ct.TYPE_FLAGS_INSTANTIABLE)) == {} {
			return .False
		}
	}

	// `undefined` -> `void`.
	if .Undefined in sf && .Void in tf {
		return .True
	}
	if kind == .Comparable && .Void in sf && .Undefined in tf {
		return .True
	}

	// Non-strictNullChecks: `null` and `undefined` are assignable to any non-never type.
	if !c.opts.strict_null_checks && (sf & ct.TYPE_FLAGS_NULLABLE) != {} {
		if .Never not_in tf {
			return .True
		}
	}

	// Same literal with different freshness (fresh vs regular).
	if sh.kind == .Literal && th.kind == .Literal {
		if ct.get_regular_type(&c.store, source) == ct.get_regular_type(&c.store, target) {
			return .True
		}
		sl := ct.store_literal(&c.store, source)
		tl := ct.store_literal(&c.store, target)
		if sl != nil && tl != nil {
			// String enum literal -> plain string literal with same value (exact `tsgo` `relater.go:217-220`):
			// one-way (`E.A <: "a"` true; `"a" <: E.A` false; `E1.A <: E2.A` false), symmetric in Comparable.
			if sl.kind == .String && tl.kind == .String && sl.str_atom == tl.str_atom {
				if (.Enum_Literal in sf) && (.Enum_Literal not_in tf) {
					return .True
				}
				if kind == .Comparable && (.Enum_Literal not_in sf) && (.Enum_Literal in tf) {
					return .True
				}
			}
			// Numeric enum literal vs plain number literal with same value.
			if sl.kind == .Number && tl.kind == .Number && sl.num_val == tl.num_val {
				if (.Enum_Literal in sf) && (.Enum_Literal not_in tf) {
					return .True
				}
				if kind == .Assignable || kind == .Comparable {
					// Distinct numeric enums (e.g. `enum A { X = 0 }` vs `enum B { X = 0 }`) are NOT mutually assignable.
					if (.Enum_Literal in sf) && (.Enum_Literal in tf) && sl.enum_parent != tl.enum_parent {
						return .False
					}
					return .True
				}
			}
		}
		return .False
	}

	// Literals / sub-primitives -> base primitives.
	if .String in tf && (sf & ct.TYPE_FLAGS_STRING_LIKE) != {} {
		return .True
	}
	if .Number in tf && (sf & ct.TYPE_FLAGS_NUMBER_LIKE) != {} {
		return .True
	}
	if .BigInt in tf && (sf & ct.TYPE_FLAGS_BIGINT_LIKE) != {} {
		return .True
	}
	if .Boolean in tf && (sf & ct.TYPE_FLAGS_BOOLEAN_LIKE) != {} {
		return .True
	}
	if .ES_Symbol in tf && (sf & ct.TYPE_FLAGS_ES_SYMBOL_LIKE) != {} {
		return .True
	}

	// Numeric enum <-> number compatibility in Assignable/Comparable.
	if (kind == .Assignable || kind == .Comparable) && .Enum_Literal in tf && .Number_Literal in sf {
		// Handled by literal match above; plain `number` assignable to numeric enum in TS.
	}
	if (kind == .Assignable || kind == .Comparable) && .Number in sf && (.Enum in tf || (.Enum_Literal in tf && .Number_Literal in tf)) {
		return .True
	}

	// Comparable symmetry for primitive -> literal (`string` comparable to `"foo"`).
	if kind == .Comparable {
		if .String in sf && (tf & ct.TYPE_FLAGS_STRING_LIKE) != {} {
			return .True
		}
		if .Number in sf && (tf & ct.TYPE_FLAGS_NUMBER_LIKE) != {} {
			return .True
		}
		if .BigInt in sf && (tf & ct.TYPE_FLAGS_BIGINT_LIKE) != {} {
			return .True
		}
		if .Boolean in sf && (tf & ct.TYPE_FLAGS_BOOLEAN_LIKE) != {} {
			return .True
		}
		if .ES_Symbol in sf && (tf & ct.TYPE_FLAGS_ES_SYMBOL_LIKE) != {} {
			return .True
		}
		if (.Null in sf || .Undefined in sf) && !c.opts.strict_null_checks {
			return .True
		}
	}

	// Non-primitive `object` keyword target.
	if .Non_Primitive in tf {
		if .Object in sf || .Non_Primitive in sf {
			return .True
		}
		if (sf & ct.TYPE_FLAGS_PRIMITIVE) != {} {
			return .False
		}
	}
	if .Non_Primitive in sf && (tf & ct.TYPE_FLAGS_PRIMITIVE) != {} {
		return .False
	}

	// Empty object `{}` target accepts any non-nullable, non-void, non-unknown type,
	// EXCEPT fresh JSX attribute objects (which must still check excess properties against `{}`).
	if target == ct.TYPE_EMPTY_OBJECT {
		if (.Jsx_Attributes in ct.store_object_flags(&c.store, source)) &&
			(.Fresh_Literal in ct.store_object_flags(&c.store, source)) {
			// Fall through to object excess-property check.
		} else if (sf & (ct.TYPE_FLAGS_UNION_OR_INTERSECTION | ct.TYPE_FLAGS_INSTANTIABLE)) == {} {
			if (sf & (ct.TYPE_FLAGS_NULLABLE | ct.Type_Flags{.Void, .Unknown})) != {} {
				if c.opts.strict_null_checks || (.Void in sf) || (.Unknown in sf) {
					return .False
				}
			}
			return .True
		}
	}

	// Disjoint primitive pairs fail in O(1).
	if (sf & ct.TYPE_FLAGS_PRIMITIVE) != {} && (tf & ct.TYPE_FLAGS_PRIMITIVE) != {} {
		// Same base flag already returned True above if equal.
		// Handle `Unique_ES_Symbol` vs `Unique_ES_Symbol` (distinct symbols are unrelated).
		if .Unique_ES_Symbol in sf && .Unique_ES_Symbol in tf {
			return .False
		}
		return .False
	}

	return .Unknown
}

@(private = "file", require_results)
_should_cache_compound :: #force_inline proc "contextless" (
	c: ^Checker,
	source, target: ct.Type_Id,
	sk, tk: ct.Type_Kind,
	check_excess: bool,
) -> bool {
	if c.relater.probe_inst_limit > 0 {
		return false
	}
	if c.in_async && sk == .Conditional {
		return false
	}
	if check_excess && (sk == .Object || sk == .Union) {
		return false
	}
	// Intersections of objects/compounds are expensive to merge structurally: always cache.
	if sk == .Intersection || tk == .Intersection {
		return true
	}
	// Deferred Conditional / Indexed_Access / Mapped pairs are expensive to reduce/relate
	// structurally: cache steady reliable results (skip `sk == .Type_Parameter` because
	// Step 5 calls `_relate_type_level` before widening `source` to its constraint).
	if sk != .Type_Parameter &&
		(sk == .Conditional || tk == .Conditional ||
			sk == .Indexed_Access || tk == .Indexed_Access ||
			sk == .Mapped || tk == .Mapped) {
		return true
	}
	if sk != .Union && tk != .Union {
		return false
	}
	// Unions: skip cheap 2-4 member flat unions (e.g. `string | undefined`, `Result<T, E>`,
	// `AppAction`) whose individual object pairs are already cached in `_relate_objects`;
	// cache large unions (len >= 5), quadratic union-vs-union pairs (len >= 3 each), or nested
	// unions containing Union/Intersection/Conditional/Mapped constituents.
	s_len := 0
	if sk == .Union {
		if u := ct.store_union(&c.store, source); u != nil {
			s_len = len(u.types)
			if s_len >= 5 {
				return true
			}
			for m in u.types {
				mk := ct.store_kind(&c.store, m)
				if mk == .Union || mk == .Intersection || mk == .Conditional || mk == .Mapped {
					return true
				}
			}
		}
	}
	if tk == .Union {
		if u := ct.store_union(&c.store, target); u != nil {
			t_len := len(u.types)
			if t_len >= 5 {
				return true
			}
			if s_len >= 3 && t_len >= 3 {
				return true
			}
			for m in u.types {
				mk := ct.store_kind(&c.store, m)
				if mk == .Union || mk == .Intersection || mk == .Conditional || mk == .Mapped {
					return true
				}
			}
		}
	}
	return false
}

@(private = "package", require_results)
_relate_types :: proc(
	c: ^Checker,
	source_in, target_in: ct.Type_Id,
	kind: Relation_Kind,
	check_excess: bool,
	skip_simple: bool = false,
	in_target_intersection: bool = false,
) -> ct.Ternary {
	if source_in == target_in {
		return .True
	}
	if source_in < ct.TYPE_FIRST_DYNAMIC && target_in < ct.TYPE_FIRST_DYNAMIC {
		if simple := is_simple_type_related_to(c, source_in, target_in, kind); simple != .Unknown {
			return simple
		}
	}
	// Hard O(1) stack-overflow guard across all mutual recursion paths
	// (Union, Intersection, Substitution, Conditional, Mapped, Indexed_Access, Objects, Signatures).
	if c.relater.call_depth >= MAX_RELATE_CALL_DEPTH {
		c.relater.had_unreliable_cutoff = true
		c.variance_cache.active_reliability |= u8(ct.Relation_Result.Reports_Unreliable)
		return .Maybe
	}
	c.relater.call_depth += 1
	defer c.relater.call_depth -= 1

	source := source_in
	target := target_in
	sk_pre := ct.store_kind(&c.store, source)
	tk_pre := ct.store_kind(&c.store, target)

	// Substitution types (`NoInfer<T>` vs narrowed conditional `Substitution(base, constraint)`):
	// `NoInfer<T>` is transparent to assignability; unwrap ALL nested `is_no_infer` wrappers FIRST
	// so `NoInfer<Substitution(T, U)>` (e.g. `DistributiveNoInfer<T>`) still reaches the narrowed
	// substitution handler below! Narrowed substitutions behave semantically like intersections
	// `base & constraint`, so TARGET substitution MUST decompose BEFORE SOURCE substitution.
	for sk_pre == .Substitution {
		if sub := ct.store_substitution(&c.store, source); sub != nil && sub.is_no_infer {
			source = sub.base_type
			sk_pre = ct.store_kind(&c.store, source)
			continue
		}
		break
	}
	for tk_pre == .Substitution {
		if sub := ct.store_substitution(&c.store, target); sub != nil && sub.is_no_infer {
			target = sub.base_type
			tk_pre = ct.store_kind(&c.store, target)
			continue
		}
		break
	}
	if source == target {
		return .True
	}
	if tk_pre == .Substitution {
		if sub := ct.store_substitution(&c.store, target); sub != nil {
			t_base := sub.base_type
			t_con := sub.constraint
			sub_key := _pack_relater_pair(source, target)
			if _is_active_deferred_pair(&c.relater, sub_key) {
				return .Maybe
			}
			is_root := _is_relater_root(&c.relater)
			_, _ = append(&c.relater.active_deferred, sub_key)
			sub_res: ct.Ternary
			if kind == .Identity {
				if sk_pre == .Substitution {
					if ssub := ct.store_substitution(&c.store, source); ssub != nil && !ssub.is_no_infer {
						s_base := ssub.base_type
						s_con := ssub.constraint
						r1 := _relate_types(c, s_base, t_base, .Identity, false)
						r2 := _relate_types(c, s_con, t_con, .Identity, false)
						sub_res = ct.ternary_and(r1, r2)
					} else {
						sub_res = _relate_types(c, source, t_base, .Identity, false)
					}
				} else {
					sub_res = _relate_types(c, source, t_base, .Identity, false)
				}
			} else {
				// Match `tsgo` `getNormalizedType(target, writing = true)` (`checker.go:28007-28009`):
				// on the target side, `Substitution(base, constraint)` resolves to `base` (the type variable).
				sub_res = _relate_types(c, source, t_base, kind, check_excess, in_target_intersection = in_target_intersection)
			}
			_ = pop(&c.relater.active_deferred)
			if is_root {
				clear(&c.relater.maybe_keys)
				c.relater.had_unreliable_cutoff = false
				if sub_res == .Maybe {
					return .True
				}
			}
			return sub_res
		}
	}
	if sk_pre == .Substitution {
		if sub := ct.store_substitution(&c.store, source); sub != nil && !sub.is_no_infer {
			s_base := sub.base_type
			s_con := sub.constraint
			sub_key := _pack_relater_pair(source, target)
			if _is_active_deferred_pair(&c.relater, sub_key) {
				return .Maybe
			}
			is_root := _is_relater_root(&c.relater)
			_, _ = append(&c.relater.active_deferred, sub_key)
			sub_res: ct.Ternary
			if kind == .Identity {
				sub_res = _relate_types(c, s_base, target, .Identity, false)
			} else {
				saved_maybe := len(c.relater.maybe_keys)
				saved_unreliable := c.relater.had_unreliable_cutoff
				if r := _relate_types(c, s_base, target, kind, check_excess, in_target_intersection = in_target_intersection); r != .False {
					sub_res = r
				} else {
					if len(c.relater.maybe_keys) > saved_maybe {
						resize(&c.relater.maybe_keys, saved_maybe)
					}
					c.relater.had_unreliable_cutoff = saved_unreliable
					if s_con != ct.TYPE_NONE && s_con != ct.TYPE_UNKNOWN && s_con != s_base {
						sub_res = _relate_types(c, s_con, target, kind, false, in_target_intersection = in_target_intersection)
					} else {
						sub_res = .False
					}
					// If `target` is an `.Intersection` (e.g. `NonNullable<U>` = `U & {}`), `Substitution(U, {})`
					// satisfies every constituent (`U` via `s_base`, `{}` via `s_con`) even though neither
					// `s_base` nor `s_con` alone satisfies the entire intersection!
					if sub_res == .False && tk_pre == .Intersection {
						if t_inter := ct.store_intersection(&c.store, target); t_inter != nil && len(t_inter.types) > 0 {
							t_types := t_inter.types
							acc := ct.Ternary.True
							for tm in t_types {
								mr := _relate_types(c, source, tm, kind, false, in_target_intersection = true)
								if mr == .False {
									acc = .False
									break
								}
								acc = ct.ternary_and(acc, mr)
							}
							sub_res = acc
						}
					}
				}
			}
			_ = pop(&c.relater.active_deferred)
			if is_root {
				clear(&c.relater.maybe_keys)
				c.relater.had_unreliable_cutoff = false
				if sub_res == .Maybe {
					return .True
				}
			}
			return sub_res
		}
	}

	if !skip_simple || source != source_in || target != target_in {
		if simple := is_simple_type_related_to(c, source, target, kind); simple != .Unknown {
			return simple
		}
	}

	// Hard complexity, budget & depth guards.
	if c.oom || c.file_aborted || c.store.budget_exceeded {
		c.relater.had_unreliable_cutoff = true
		return .Maybe
	}
	c.relater.relation_count += 1
	c.file_relation_steps += 1
	if _probe_budget_exceeded(c) {
		c.variance_cache.active_reliability |= u8(ct.Relation_Result.Reports_Unmeasurable)
		c.relater.had_unreliable_cutoff = true
		return .Maybe
	}
	if c.file_relation_steps > FILE_RELATION_BUDGET {
		_abort_file_complexity(c, sp.SPAN_EMPTY, "file_relation_budget_limit")
		c.relater.had_unreliable_cutoff = true
		return .Maybe
	}
	if c.relater.relation_count > c.relater.budget_limit {
		// Soft per-relation cutoff: never poisons `Type_Store` / `symbol_types` and already
		// isolates itself via `had_unreliable_cutoff`, so do NOT mark `file_had_complexity_error`
		// (which would force worker `Type_Store` resets in `pool.odin`).
		prev_cplx := c.file_had_complexity_error
		_emit_complexity_limit_once(c, sp.SPAN_EMPTY, "relation_budget_limit")
		c.file_had_complexity_error = prev_cplx
		c.relater.had_unreliable_cutoff = true
		return .Maybe
	}
	if len(c.relater.source_stack) >= c.relater.depth_limit {
		if c.relater.probe_inst_limit > 0 {
			c.variance_cache.active_reliability |= u8(ct.Relation_Result.Reports_Unmeasurable)
		}
		c.relater.had_unreliable_cutoff = true
		return .Maybe
	}

	// 1. Source is Union: every member must relate to target (except Comparable: any member suffices!).
	hits_before := c.instantiation_limit_hits
	can_cache_compound := _should_cache_compound(c, source, target, sk_pre, tk_pre, check_excess)
	compound_state := u8(3 if in_target_intersection else 0)
	if can_cache_compound {
		compound_cache := _cache_for_kind(c, kind)
		if cached := ct.relation_cache_get(compound_cache, source, target, compound_state); cached != 0 {
			if (cached & u8(ct.Relation_Result.Succeeded)) != 0 {
				return .True
			}
			if (cached & u8(ct.Relation_Result.Failed)) != 0 {
				return .False
			}
		}
	}

	if sk_pre == .Union {
		u := ct.store_union(&c.store, source)
		if u == nil || len(u.types) == 0 {
			return .True
		}
		// Copy slice header by value because recursive relation calls may reallocate `c.store.unions`.
		u_types := u.types
		u_res: ct.Ternary
		loop_maybe_start := len(c.relater.maybe_keys)
		loop_unreliable_start := c.relater.had_unreliable_cutoff
		if kind == .Comparable {
			best := ct.Ternary.False
			for m in u_types {
				if _relater_should_abort(c) {
					c.relater.had_unreliable_cutoff = true
					return .Maybe
				}
				saved_maybe := len(c.relater.maybe_keys)
				saved_unreliable := c.relater.had_unreliable_cutoff
				r := _relate_types(c, m, target, kind, false, in_target_intersection = in_target_intersection)
				if r == .True {
					if len(c.relater.maybe_keys) > loop_maybe_start {
						resize(&c.relater.maybe_keys, loop_maybe_start)
					}
					c.relater.had_unreliable_cutoff = loop_unreliable_start
					best = .True
					break
				}
				if r == .False {
					if len(c.relater.maybe_keys) > saved_maybe {
						resize(&c.relater.maybe_keys, saved_maybe)
					}
					c.relater.had_unreliable_cutoff = saved_unreliable
				}
				best = ct.ternary_or(best, r)
			}
			u_res = best
		} else {
			acc := ct.Ternary.True
			for m in u_types {
				if _relater_should_abort(c) {
					c.relater.had_unreliable_cutoff = true
					return .Maybe
				}
				r := _relate_types(c, m, target, kind, check_excess, in_target_intersection = in_target_intersection)
				if r == .False {
					if len(c.relater.maybe_keys) > loop_maybe_start {
						resize(&c.relater.maybe_keys, loop_maybe_start)
					}
					c.relater.had_unreliable_cutoff = loop_unreliable_start
					acc = .False
					break
				}
				acc = ct.ternary_and(acc, r)
			}
			u_res = acc
		}
		if can_cache_compound && _can_cache_relation(c, hits_before) && u_res != .Maybe {
			res_flag := u8(ct.Relation_Result.Succeeded) if u_res == .True else u8(ct.Relation_Result.Failed)
			_ = ct.relation_cache_put(_cache_for_kind(c, kind), source, target, res_flag, compound_state)
		}
		return u_res
	}

	// 2. Target is Union: source must relate to at least one constituent.
	if tk_pre == .Union {
		if len(c.relater.active_deferred) > 0 && _is_active_deferred_pair(&c.relater, _pack_relater_pair(source, target)) {
			return .Maybe
		}
		u := ct.store_union(&c.store, target)
		if u == nil || len(u.types) == 0 {
			return .False
		}
		// Copy slice header by value because recursive relation calls may reallocate `c.store.unions`.
		u_types := u.types
		// `keyof T` is always assignable to `string | number | symbol` (PropertyKey).
		if ct.store_kind(&c.store, source) == .Index {
			has_str, has_num, has_sym := false, false, false
			for m in u_types {
				mf := ct.store_flags(&c.store, m)
				if .String in mf {
					has_str = true
				}
				if .Number in mf {
					has_num = true
				}
				if .ES_Symbol in mf {
					has_sym = true
				}
			}
			if has_str && has_num && has_sym {
				return .True
			}
		}
		// Check excess properties across the discriminant-matched subset of the target union
		// (matching `tsgo` `relater.go` `hasExcessProperties` + `findMatchingDiscriminantType`).
		if check_excess && kind == .Assignable && (.Fresh_Literal in ct.store_object_flags(&c.store, source)) &&
			ct.store_kind(&c.store, source) == .Object {
			disc_stack: [16]ct.Type_Id = ---
			excess_targets, disc_heap := _filter_union_by_discriminant_props(c, source, u_types, disc_stack[:])
			defer if disc_heap {
				delete(excess_targets, c.heap_alloc)
			}
			if excess_prop, has_excess := _find_excess_property_in_union(c, source, excess_targets); has_excess {
				if c.relater.report_errors {
					err_target := target
					if len(excess_targets) == 1 {
						err_target = excess_targets[0]
					} else if len(excess_targets) > 1 && len(excess_targets) < len(u_types) {
						if narrowed_u, u_err := ct.make_union(&c.store, excess_targets); u_err == nil {
							err_target = narrowed_u
						}
					}
					c.relater.mismatch = Mismatch_Info{
						has_mismatch = true,
						source       = source,
						target       = err_target,
						prop_name    = excess_prop,
						excess_prop  = true,
					}
				}
				return .False
			}
		}

		// Fast O(N) Type_Id membership check for large target unions (avoids O(N^2) structural
		// comparisons when checking discriminated conditional unions like `WithName<T> <: BigUnion`).
		if len(u_types) >= 16 && kind != .Identity {
			for m in u_types {
				if m == source {
					return .True
				}
			}
			if sk_pre == .Conditional && (kind == .Assignable || kind == .Subtype) {
				// O(N) branch-direct membership check (avoids allocating intersections for
				// discriminated large-union conditionals like `M_i extends Record<K, V> ? M_i : never`).
				if cd := ct.store_conditional(&c.store, source); cd != nil && len(cd.infer_params) == 0 {
					t_br := get_conditional_true_type(c, source)
					f_br := get_conditional_false_type(c, source)
					if ct.store_kind(&c.store, t_br) == .Substitution {
						if sub := ct.store_substitution(&c.store, t_br); sub != nil {
							t_br = sub.base_type
						}
					}
					if ct.store_kind(&c.store, f_br) == .Substitution {
						if sub := ct.store_substitution(&c.store, f_br); sub != nil {
							f_br = sub.base_type
						}
					}
					t_in := t_br == ct.TYPE_NEVER
					if !t_in && t_br != ct.TYPE_NONE {
						for m in u_types {
							if m == t_br {
								t_in = true
								break
							}
						}
					}
					if t_in {
						f_in := f_br == ct.TYPE_NEVER
						if !f_in && f_br != ct.TYPE_NONE {
							for m in u_types {
								if m == f_br {
									f_in = true
									break
								}
							}
						}
						if f_in {
							return .True
						}
					}
				}
				if base_s := get_conditional_base_constraint(c, source); base_s != ct.TYPE_NONE && base_s != source {
					if base_s == ct.TYPE_NEVER {
						return .True
					}
					if ct.store_kind(&c.store, base_s) == .Substitution {
						if sub := ct.store_substitution(&c.store, base_s); sub != nil {
							base_s = sub.base_type
						}
					}
					bk := ct.store_kind(&c.store, base_s)
					if bk == .Intersection {
						if bi := ct.store_intersection(&c.store, base_s); bi != nil {
							for im in bi.types {
								for m in u_types {
									if m == im {
										return .True
									}
								}
							}
						}
					} else if bk == .Union {
						if bu := ct.store_union(&c.store, base_s); bu != nil && len(bu.types) > 0 && len(bu.types) <= 8 {
							all_in := true
							for bm in bu.types {
								found_bm := false
								for m in u_types {
									if m == bm {
										found_bm = true
										break
									}
								}
								if !found_bm {
									all_in = false
									break
								}
							}
							if all_in {
								return .True
							}
						}
					} else {
						for m in u_types {
							if m == base_s {
								return .True
							}
						}
					}
				}
			}
		}

		// Try each constituent without per-member excess check (union-level check already ran above).
		saved_mismatch := c.relater.mismatch
		loop_maybe_start := len(c.relater.maybe_keys)
		loop_unreliable_start := c.relater.had_unreliable_cutoff
		best := ct.Ternary.False
		for m in u_types {
			if _relater_should_abort(c) {
				c.relater.had_unreliable_cutoff = true
				c.relater.mismatch = saved_mismatch
				return .Maybe
			}
			saved_maybe := len(c.relater.maybe_keys)
			saved_unreliable := c.relater.had_unreliable_cutoff
			r := _relate_types(c, source, m, kind, false, in_target_intersection = in_target_intersection)
			if r == .True {
				if len(c.relater.maybe_keys) > loop_maybe_start {
					resize(&c.relater.maybe_keys, loop_maybe_start)
				}
				c.relater.had_unreliable_cutoff = loop_unreliable_start
				c.relater.mismatch = saved_mismatch
				if can_cache_compound && _can_cache_relation(c, hits_before) {
					_ = ct.relation_cache_put(_cache_for_kind(c, kind), source, target, u8(ct.Relation_Result.Succeeded), compound_state)
				}
				return .True
			}
			if r == .False {
				if len(c.relater.maybe_keys) > saved_maybe {
					resize(&c.relater.maybe_keys, saved_maybe)
				}
				c.relater.had_unreliable_cutoff = saved_unreliable
			}
			best = ct.ternary_or(best, r)
		}
		if best != .False {
			c.relater.mismatch = saved_mismatch
			return best
		}
		// Discriminated union splitting (matches `tsgo`'s `isRelatedToDiscriminatedType`, capped at 25 combinations):
		// e.g. `{ status: "aborted" | "valid", value: any }` <: `{ status: "aborted" } | { status: "valid", value: any }`.
		// Fast O(1) pre-check matching `tsgo`: only enter when target has >= 2 object/intersection/substitution
		// members (skips 99% of unions like `T | undefined`, `T | null`, `string | number` with zero resolution!).
		if kind != .Identity && (sk_pre == .Object || sk_pre == .Intersection) && len(u_types) >= 2 {
			obj_target_count := 0
			for m in u_types {
				mk := ct.store_kind(&c.store, m)
				if mk == .Object || mk == .Intersection || mk == .Substitution {
					obj_target_count += 1
					if obj_target_count >= 2 {
						break
					}
				}
			}
			if obj_target_count >= 2 {
				disc_maybe_start := len(c.relater.maybe_keys)
				disc_unreliable_start := c.relater.had_unreliable_cutoff
				if disc_r := _relate_to_discriminated_union(c, source, target, u_types, kind); disc_r != .False {
					c.relater.mismatch = saved_mismatch
					if can_cache_compound && _can_cache_relation(c, hits_before) && disc_r == .True {
						_ = ct.relation_cache_put(_cache_for_kind(c, kind), source, target, u8(ct.Relation_Result.Succeeded), compound_state)
					}
					return disc_r
				}
				if len(c.relater.maybe_keys) > disc_maybe_start {
					resize(&c.relater.maybe_keys, disc_maybe_start)
				}
				c.relater.had_unreliable_cutoff = disc_unreliable_start
			}
		}
		// Finite unit-union generic-key splitting for correlated mapped-indexed functions
		// (e.g. `(x: ArgMap[K]) => void` <: `((x: number) => void) | ((x: string) => void)` where
		// `K extends "a" | "b"`): sound iff `source[K := base_con]` AND every `source[K := U_i]` relate to `target`.
		if (kind == .Assignable || kind == .Subtype) && sk_pre == .Object && len(u_types) >= 2 &&
			could_contain_type_variables(c, source) {
			if _relate_indexed_fn_to_union_by_finite_key(c, source, target, kind) {
				c.relater.mismatch = saved_mismatch
				if can_cache_compound && _can_cache_relation(c, hits_before) {
					_ = ct.relation_cache_put(_cache_for_kind(c, kind), source, target, u8(ct.Relation_Result.Succeeded), compound_state)
				}
				return .True
			}
		}
		// `unknown` (and unconstrained instantiable types whose base constraint is `unknown`) is
		// equivalent to `{} | null | undefined` under strictNullChecks (or `{}` otherwise), and
		// under strictNullChecks `void` is assignable to `{} | null | undefined` (since that union
		// is equivalent to `unknown`). Check `u_types` directly for a true empty non-nullish
		// anonymous object `{}` (never calling `_relate_types(TYPE_EMPTY_OBJECT, target)` which
		// would unsoundly accept `Record<string, T>`, `{ a?: T }`, `Partial<X>`, `{ toString() }`,
		// or `object`!).
		if kind != .Identity && len(u_types) >= 2 {
			is_unk_src := source == ct.TYPE_UNKNOWN
			if !is_unk_src && (ct.store_flags(&c.store, source) & ct.TYPE_FLAGS_INSTANTIABLE) != {} {
				base_src := get_base_constraint_type(c, source)
				is_unk_src = base_src == ct.TYPE_UNKNOWN || (sk_pre == .Type_Parameter && base_src == ct.TYPE_NONE)
			}
			is_void_src := !is_unk_src && source == ct.TYPE_VOID && c.opts.strict_null_checks
			if is_unk_src || is_void_src {
				has_empty_obj := false
				has_null := false
				has_undef := false
				for m in u_types {
					mf := ct.store_flags(&c.store, m)
					if .Null in mf {
						has_null = true
					} else if .Undefined in mf {
						has_undef = true
					} else if !has_empty_obj && _is_empty_non_nullish_object(c, m) {
						has_empty_obj = true
					}
				}
				union_covers_all := has_empty_obj && (!c.opts.strict_null_checks || (has_null && has_undef))
				if (is_unk_src && union_covers_all) || (is_void_src && has_empty_obj && has_null && has_undef) {
					c.relater.mismatch = saved_mismatch
					if can_cache_compound && _can_cache_relation(c, hits_before) {
						_ = ct.relation_cache_put(_cache_for_kind(c, kind), source, target, u8(ct.Relation_Result.Succeeded), compound_state)
					}
					return .True
				}
			}
		}
		// If `source` is a deferred/constrained/intersection type (Conditional, Mapped, Indexed_Access,
		// Type_Parameter, Template_Literal, String_Mapping, Intersection, Substitution), its constituents
		// or base constraint may match different constituents of `target` (e.g.
		// `(keyof A & keyof B) <: (string | number | symbol)` or
		// `(readonly T[] | undefined) & (T[] | undefined) <: (T[] | undefined)`). Fall through!
		if kind != .Identity {
			sk_u := ct.store_kind(&c.store, source)
			if sk_u == .Conditional || sk_u == .Mapped || sk_u == .Indexed_Access || sk_u == .Type_Parameter ||
				sk_u == .Template_Literal || sk_u == .String_Mapping || sk_u == .Intersection || sk_u == .Substitution {
				c.relater.mismatch = saved_mismatch
			} else {
				if can_cache_compound && _can_cache_relation(c, hits_before) {
					_ = ct.relation_cache_put(_cache_for_kind(c, kind), source, target, u8(ct.Relation_Result.Failed), compound_state)
				}
				return .False
			}
		} else {
			if can_cache_compound && _can_cache_relation(c, hits_before) {
				_ = ct.relation_cache_put(_cache_for_kind(c, kind), source, target, u8(ct.Relation_Result.Failed), compound_state)
			}
			return .False
		}
	}

	// 3. Target is Intersection: source must relate to EVERY constituent (including Comparable,
	//    matching tsgo `unionOrIntersectionRelatedTo`: `target.flags&TypeFlagsIntersection != 0`
	//    always calls `typeRelatedToEachType`).
	if tk_pre == .Intersection {
		inter := ct.store_intersection(&c.store, target)
		if inter == nil || len(inter.types) == 0 {
			return .True
		}
		// Copy slice header by value because recursive relation calls may reallocate `c.store.intersections`.
		inter_types := inter.types
		// Excess property check for fresh object literal against intersection target.
		if check_excess && kind == .Assignable && (.Fresh_Literal in ct.store_object_flags(&c.store, source)) &&
			ct.store_kind(&c.store, source) == .Object {
			if excess_prop, has_excess := _find_excess_property_in_union(c, source, inter_types); has_excess {
				if c.relater.report_errors {
					c.relater.mismatch = Mismatch_Info{
						has_mismatch = true,
						source       = source,
						target       = target,
						prop_name    = excess_prop,
						excess_prop  = true,
					}
				}
				return .False
			}
		}
		// Intersection-level weak-type detection (decoupled from `check_excess`, active for
		// Assignable/Subtype/Strict_Subtype matching `tsgo` `relater.go:2708-2713`): an intersection
		// target is weak only if ALL constituents are weak (or empty) AND the source (or boxed
		// apparent type for non-nullish primitives) shares no property with ANY constituent.
		if !in_target_intersection && kind != .Comparable && kind != .Identity {
			weak_src := ct.TYPE_NONE
			if sk_pre == .Object {
				weak_src = source
			} else {
				sf_w := ct.store_flags(&c.store, source)
				if (sf_w & ct.TYPE_FLAGS_PRIMITIVE) != {} && (sf_w & (ct.TYPE_FLAGS_NULLABLE | ct.Type_Flags{.Void})) == {} {
					apparent_w := get_apparent_type(c, source)
					if apparent_w != source && apparent_w != ct.TYPE_NONE && ct.store_kind(&c.store, apparent_w) == .Object {
						weak_src = apparent_w
					}
				}
			}
			if weak_src != ct.TYPE_NONE {
				ensure_object_members_resolved(c, weak_src)
				sobj := ct.store_object(&c.store, weak_src)
				if sobj != nil && _has_non_exempt_props_for_weak_check(c, weak_src, sobj) && _is_weak_intersection(c, inter_types) {
					// Re-fetch `sobj` because `_is_weak_intersection` resolves members and may grow `c.store.objects`.
					sobj = ct.store_object(&c.store, weak_src)
					if sobj != nil && !_has_common_properties_with_any(c, weak_src, inter_types) {
						if c.relater.report_errors {
							c.relater.mismatch = Mismatch_Info{
								has_mismatch = true,
								source       = source,
								target       = target,
								weak_type    = true,
							}
						}
						return .False
					}
				}
			}
		}
		loop_maybe_start := len(c.relater.maybe_keys)
		loop_unreliable_start := c.relater.had_unreliable_cutoff
		acc := ct.Ternary.True
		for m in inter_types {
			if _relater_should_abort(c) {
				c.relater.had_unreliable_cutoff = true
				return .Maybe
			}
			r := _relate_types(c, source, m, kind, false, in_target_intersection = true)
			if r == .False {
				if len(c.relater.maybe_keys) > loop_maybe_start {
					resize(&c.relater.maybe_keys, loop_maybe_start)
				}
				c.relater.had_unreliable_cutoff = loop_unreliable_start
				if can_cache_compound && _can_cache_relation(c, hits_before) {
					_ = ct.relation_cache_put(_cache_for_kind(c, kind), source, target, u8(ct.Relation_Result.Failed), compound_state)
				}
				return .False
			}
			acc = ct.ternary_and(acc, r)
		}
		if can_cache_compound && _can_cache_relation(c, hits_before) && acc == .True {
			_ = ct.relation_cache_put(_cache_for_kind(c, kind), source, target, u8(ct.Relation_Result.Succeeded), compound_state)
		}
		return acc
	}

	// 4. Source is Intersection: either some constituent relates directly, OR merged properties relate.
	if sk_pre == .Intersection {
		inter := ct.store_intersection(&c.store, source)
		if inter == nil || len(inter.types) == 0 {
			return .False
		}
		// Copy slice header by value because recursive relation calls may reallocate `c.store.intersections`.
		inter_types := inter.types
		// Match tsgo `unionOrIntersectionRelatedTo` (relater.go:2920-2941):
		// For `.Comparable` against a primitive target, hoist base constraints of instantiable
		// constituents into a new intersection so `T & number` (where `T extends string | number`)
		// reduces to `number` and does NOT falsely appear comparable to `"hello"`!
		if kind == .Comparable && (ct.store_flags(&c.store, target) & ct.TYPE_FLAGS_PRIMITIVE) != {} {
			has_inst := false
			for m in inter_types {
				if (ct.store_flags(&c.store, m) & ct.TYPE_FLAGS_INSTANTIABLE) != {} {
					has_inst = true
					break
				}
			}
			if has_inst {
				c_stack: [16]ct.Type_Id = ---
				c_buf, c_heap := _stack_or_heap_alloc(ct.Type_Id, c_stack[:], len(inter_types), c.heap_alloc)
				if len(c_buf) == len(inter_types) {
					defer if c_heap {
						delete(c_buf, c.heap_alloc)
					}
					for m, i in inter_types {
						if (ct.store_flags(&c.store, m) & ct.TYPE_FLAGS_INSTANTIABLE) != {} {
							con := get_base_constraint_type(c, m)
							c_buf[i] = con if (con != ct.TYPE_NONE && con != ct.TYPE_ERROR) else ct.TYPE_UNKNOWN
						} else {
							c_buf[i] = m
						}
					}
					reduced_src, _ := ct.make_intersection(&c.store, c_buf)
					if reduced_src == ct.TYPE_NEVER {
						return .False
					}
					if reduced_src != source && ct.store_kind(&c.store, reduced_src) != .Intersection {
						r1 := _relate_types(c, reduced_src, target, .Comparable, false)
						if r1 != .False {
							return r1
						}
						return _relate_types(c, target, reduced_src, .Comparable, false)
					}
				}
			}
		}
		// When `target` is an Object with non-`any` index signatures — OR a Union containing such
		// an Object (e.g. `{ [s: string]: unknown } | ArrayLike<unknown>` in `Object.values`) —
		// a single implicitly-indexable intersection constituent `m` (e.g. `{ a: number }` in
		// `{ a: number } & { b: string }`, or `Partial<Core>` in `Partial<Core> & T`) must NOT
		// short-circuit `source <: target`: only allow the single-member shortcut if `m` has
		// explicit compatible index signatures for the matched target!
		target_needs_explicit_idx := tk_pre == .Object && kind != .Comparable && _object_has_non_any_index_sig(c, target)
		target_union_has_idx := false
		t_u_stack: [16]ct.Type_Id = ---
		target_u_members: []ct.Type_Id
		target_u_heap := false
		if tk_pre == .Union && kind != .Comparable {
			if tu := ct.store_union(&c.store, target); tu != nil && len(tu.types) > 0 {
				tu_types := tu.types
				for u in tu_types {
					if _object_has_non_any_index_sig(c, u) {
						target_union_has_idx = true
						break
					}
				}
				if target_union_has_idx {
					target_u_members, target_u_heap = _stack_or_heap_copy(tu_types, t_u_stack[:], c.heap_alloc)
					if len(target_u_members) != len(tu_types) {
						target_union_has_idx = false
					}
				}
			}
		}
		defer if target_u_heap {
			delete(target_u_members, c.heap_alloc)
		}

		saved_mismatch := c.relater.mismatch
		loop_maybe_start := len(c.relater.maybe_keys)
		loop_unreliable_start := c.relater.had_unreliable_cutoff
		best := ct.Ternary.False
		for m, m_idx in inter_types {
			if _relater_should_abort(c) {
				c.relater.had_unreliable_cutoff = true
				c.relater.mismatch = saved_mismatch
				return .Maybe
			}
			saved_maybe := len(c.relater.maybe_keys)
			saved_unreliable := c.relater.had_unreliable_cutoff
			r: ct.Ternary
			if target_union_has_idx {
				r = .False
				for u in target_u_members {
					if _relater_should_abort(c) {
						c.relater.had_unreliable_cutoff = true
						c.relater.mismatch = saved_mismatch
						return .Maybe
					}
					u_maybe := len(c.relater.maybe_keys)
					u_unreliable := c.relater.had_unreliable_cutoff
					ur := _relate_types(c, m, u, kind, false, in_target_intersection = in_target_intersection)
					if ur != .False && _object_has_non_any_index_sig(c, u) &&
						!_constituent_has_explicit_index_sigs_for_target(c, m, u, kind) {
						if len(c.relater.maybe_keys) > u_maybe {
							resize(&c.relater.maybe_keys, u_maybe)
						}
						c.relater.had_unreliable_cutoff = u_unreliable
						c.relater.mismatch = saved_mismatch
						continue
					}
					if ur == .True && ct.store_kind(&c.store, u) == .Object && u != ct.TYPE_EMPTY_OBJECT &&
						_intersection_conflicts_with_target_optional_props(c, source, inter_types, m_idx, u, kind) {
						if len(c.relater.maybe_keys) > u_maybe {
							resize(&c.relater.maybe_keys, u_maybe)
						}
						c.relater.had_unreliable_cutoff = u_unreliable
						c.relater.mismatch = saved_mismatch
						continue
					}
					if ur == .True {
						r = .True
						break
					}
					if ur == .False {
						if len(c.relater.maybe_keys) > u_maybe {
							resize(&c.relater.maybe_keys, u_maybe)
						}
						c.relater.had_unreliable_cutoff = u_unreliable
						c.relater.mismatch = saved_mismatch
					}
					r = ct.ternary_or(r, ur)
				}
			} else {
				r = _relate_types(c, m, target, kind, false, in_target_intersection = in_target_intersection)
				if r != .False && target_needs_explicit_idx &&
					!_constituent_has_explicit_index_sigs_for_target(c, m, target, kind) {
					if len(c.relater.maybe_keys) > saved_maybe {
						resize(&c.relater.maybe_keys, saved_maybe)
					}
					c.relater.had_unreliable_cutoff = saved_unreliable
					c.relater.mismatch = saved_mismatch
					continue
				}
			}
			if r == .True {
				// Guard against optional-property conflicts across intersection constituents:
				// `{ __typename?: "TypeTwo" } & { a: boolean }` must NOT pass `{ __typename?: "TypeOne" }`
				// just because `{ a: boolean }` lacks `__typename`.
				if !target_union_has_idx && tk_pre == .Object && target != ct.TYPE_EMPTY_OBJECT && kind != .Comparable &&
					_intersection_conflicts_with_target_optional_props(c, source, inter_types, m_idx, target, kind) {
					if len(c.relater.maybe_keys) > saved_maybe {
						resize(&c.relater.maybe_keys, saved_maybe)
					}
					c.relater.had_unreliable_cutoff = saved_unreliable
					c.relater.mismatch = saved_mismatch
					continue
				}
				if len(c.relater.maybe_keys) > loop_maybe_start {
					resize(&c.relater.maybe_keys, loop_maybe_start)
				}
				c.relater.had_unreliable_cutoff = loop_unreliable_start
				c.relater.mismatch = saved_mismatch
				if can_cache_compound && _can_cache_relation(c, hits_before) {
					_ = ct.relation_cache_put(_cache_for_kind(c, kind), source, target, u8(ct.Relation_Result.Succeeded), compound_state)
				}
				return .True
			}
			if r == .False {
				if len(c.relater.maybe_keys) > saved_maybe {
					resize(&c.relater.maybe_keys, saved_maybe)
				}
				c.relater.had_unreliable_cutoff = saved_unreliable
				c.relater.mismatch = saved_mismatch
			}
			best = ct.ternary_or(best, r)
		}
		if best != .False {
			c.relater.mismatch = saved_mismatch
			return best
		}
		// Structural check against target using flattened intersection properties/signatures.
		if ct.store_kind(&c.store, target) == .Object {
			inter_maybe_start := len(c.relater.maybe_keys)
			inter_unreliable_start := c.relater.had_unreliable_cutoff
			res := _relate_intersection_source_to_object(c, source, inter_types, target, kind, in_target_intersection)
			if res != .False {
				if can_cache_compound && _can_cache_relation(c, hits_before) && res == .True {
					_ = ct.relation_cache_put(_cache_for_kind(c, kind), source, target, u8(ct.Relation_Result.Succeeded), compound_state)
				}
				return res
			}
			if len(c.relater.maybe_keys) > inter_maybe_start {
				resize(&c.relater.maybe_keys, inter_maybe_start)
			}
			c.relater.had_unreliable_cutoff = inter_unreliable_start
		}
		// `Omit`-complement intersection (`Omit<X, K> & { k1: ...; k2: ... } <: X` or `target` where `X <: target`).
		if kind != .Identity {
			omit_maybe_start := len(c.relater.maybe_keys)
			omit_unreliable_start := c.relater.had_unreliable_cutoff
			if omit_r := _relate_omit_complement_intersection(c, source, inter_types, target, kind); omit_r != .False {
				if can_cache_compound && _can_cache_relation(c, hits_before) && omit_r == .True {
					_ = ct.relation_cache_put(_cache_for_kind(c, kind), source, target, u8(ct.Relation_Result.Succeeded), compound_state)
				}
				return omit_r
			}
			if len(c.relater.maybe_keys) > omit_maybe_start {
				resize(&c.relater.maybe_keys, omit_maybe_start)
			}
			c.relater.had_unreliable_cutoff = omit_unreliable_start
		}
		// TS 3.9+ uninhabited object intersection (conflicting required discriminant properties):
		// equivalent to `never`, which is assignable/subtype to every target (including `never`).
		if _is_empty_object_intersection(c, inter_types) {
			if can_cache_compound && _can_cache_relation(c, hits_before) {
				_ = ct.relation_cache_put(_cache_for_kind(c, kind), source, target, u8(ct.Relation_Result.Succeeded), compound_state)
			}
			return .True
		}
		// Distribute small union-bearing intersections (e.g. `(readonly T[] | undefined) & (T[] | undefined)`,
		// `(false | true) & true`, `(string | number) & (string | boolean)`):
		// distributing `&` over `|` eliminates disjoint branches (`string & boolean -> never`).
		if kind != .Identity {
			dist_maybe_start := len(c.relater.maybe_keys)
			dist_unreliable_start := c.relater.had_unreliable_cutoff
			if dist_r, dist_ok := _relate_distributed_union_intersection(c, source, inter_types, target, kind); dist_ok && dist_r != .False {
				if can_cache_compound && _can_cache_relation(c, hits_before) && dist_r == .True {
					_ = ct.relation_cache_put(_cache_for_kind(c, kind), source, target, u8(ct.Relation_Result.Succeeded), compound_state)
				}
				return dist_r
			}
			if len(c.relater.maybe_keys) > dist_maybe_start {
				resize(&c.relater.maybe_keys, dist_maybe_start)
			}
			c.relater.had_unreliable_cutoff = dist_unreliable_start
		}
		// Generic intersection base constraint (e.g. `NonNullable<T["x"]>` = `T["x"] & {}` where
		// `T["x"]` has base constraint `Issue | undefined`, so `base(source) = (Issue | undefined) & {} = Issue`):
		if kind != .Identity && could_contain_type_variables(c, source) {
			ik := _pack_relater_pair(source, target)
			if !_is_active_deferred_pair(&c.relater, ik) {
				// Cluster X-E2: First try one-step shallow base-constraint reduction on non-Type_Parameter
				// instantiable constituents (`.Indexed_Access`, `.Conditional`, `.Mapped`) WITHOUT widening
				// bare `.Type_Parameter`s — e.g. `Config["context"] & {}` -> `(TContext | undefined) & {}`
				// -> `TContext & {}` instead of transitively widening `TContext` to `Record<string, any>`.
				if shallow_src := _get_shallow_intersection_base_constraint(c, inter_types); shallow_src != ct.TYPE_NONE && shallow_src != source && shallow_src != ct.TYPE_UNKNOWN {
					is_root := _is_relater_root(&c.relater)
					sh_maybe := len(c.relater.maybe_keys)
					sh_unreliable := c.relater.had_unreliable_cutoff
					sh_mismatch := c.relater.mismatch
					_, _ = append(&c.relater.active_deferred, ik)
					sr := _relate_types(c, shallow_src, target, kind, false, in_target_intersection = in_target_intersection)
					_ = pop(&c.relater.active_deferred)
					if sr != .False {
						sr_unreliable := c.relater.had_unreliable_cutoff
						sr_was_maybe := sr == .Maybe
						if is_root {
							clear(&c.relater.maybe_keys)
							c.relater.had_unreliable_cutoff = false
							if sr == .Maybe {
								sr = .True
							}
						}
						if can_cache_compound && _can_cache_relation(c, hits_before) && sr == .True && !(sr_was_maybe && sr_unreliable) {
							_ = ct.relation_cache_put(_cache_for_kind(c, kind), source, target, u8(ct.Relation_Result.Succeeded), compound_state)
						}
						return sr
					}
					if is_root {
						clear(&c.relater.maybe_keys)
						c.relater.had_unreliable_cutoff = false
					} else {
						if len(c.relater.maybe_keys) > sh_maybe {
							resize(&c.relater.maybe_keys, sh_maybe)
						}
						c.relater.had_unreliable_cutoff = sh_unreliable
					}
					c.relater.mismatch = sh_mismatch
				}
				base_src := get_base_constraint_type(c, source)
				if base_src != source && base_src != ct.TYPE_NONE && base_src != ct.TYPE_UNKNOWN {
					is_root := _is_relater_root(&c.relater)
					_, _ = append(&c.relater.active_deferred, ik)
					br := _relate_types(c, base_src, target, kind, false, in_target_intersection = in_target_intersection)
					_ = pop(&c.relater.active_deferred)
					if br != .False {
						br_unreliable := c.relater.had_unreliable_cutoff
						br_was_maybe := br == .Maybe
						if is_root {
							clear(&c.relater.maybe_keys)
							c.relater.had_unreliable_cutoff = false
							if br == .Maybe {
								br = .True
							}
						}
						if can_cache_compound && _can_cache_relation(c, hits_before) && br == .True && !(br_was_maybe && br_unreliable) {
							_ = ct.relation_cache_put(_cache_for_kind(c, kind), source, target, u8(ct.Relation_Result.Succeeded), compound_state)
						}
						return br
					}
					if is_root {
						clear(&c.relater.maybe_keys)
						c.relater.had_unreliable_cutoff = false
					}
				}
			}
		}
		// Deferred type-level targets (e.g. `TSchema & { fallback: F } <: Omit<TSchema & { readonly fallback: F }, '~standard'>`):
		if kind != .Identity && (tk_pre == .Mapped || tk_pre == .Conditional || tk_pre == .Indexed_Access) {
			tl_maybe_start := len(c.relater.maybe_keys)
			tl_unreliable_start := c.relater.had_unreliable_cutoff
			if tl_r := _relate_type_level(c, source, target, kind, check_excess, in_target_intersection); tl_r != .False {
				if can_cache_compound && _can_cache_relation(c, hits_before) && tl_r == .True {
					_ = ct.relation_cache_put(_cache_for_kind(c, kind), source, target, u8(ct.Relation_Result.Succeeded), compound_state)
				}
				return tl_r
			}
			if len(c.relater.maybe_keys) > tl_maybe_start {
				resize(&c.relater.maybe_keys, tl_maybe_start)
			}
			c.relater.had_unreliable_cutoff = tl_unreliable_start
		}
		if can_cache_compound && _can_cache_relation(c, hits_before) {
			_ = ct.relation_cache_put(_cache_for_kind(c, kind), source, target, u8(ct.Relation_Result.Failed), compound_state)
		}
		return .False
	}

	// 5. Type_Parameter handling.
	sk := sk_pre
	tk := tk_pre
	if sk == .Type_Parameter {
		if kind == .Identity {
			return .True if source == target else .False
		}
		// O(1) direct constraint hit (`K <: keyof T` when `K extends keyof T`).
		if con := get_type_param_constraint(c, source); con != ct.TYPE_NONE && con == target {
			return .True
		}
		// Try deferred type-level target rules BEFORE widening `source` to its constraint!
		// Otherwise `T <: Omit<T, K>`, `T <: Partial<Omit<T, K>>`, `T <: { [K in keyof T]: unknown }`,
		// and `T <: Record<K, T>[K]` would prematurely replace `T` with its base constraint and fail!
		if tk == .Mapped || tk == .Indexed_Access || tk == .Conditional || tk == .Index {
			saved_maybe := len(c.relater.maybe_keys)
			saved_unreliable := c.relater.had_unreliable_cutoff
			if r := _relate_type_level(c, source, target, kind, check_excess, in_target_intersection); r != .False {
				return r
			}
			if len(c.relater.maybe_keys) > saved_maybe {
				resize(&c.relater.maybe_keys, saved_maybe)
			}
			c.relater.had_unreliable_cutoff = saved_unreliable
		}
		// Exact `tsgo` comparability carve-out (`relater.go:3467-3474`):
		// Two distinct type parameters `T` and `U` are NOT comparable unless `source`'s constraint
		// contains a type parameter (e.g. `T extends U` or `T extends U | string`) that relates to `target`.
		if kind == .Comparable && tk == .Type_Parameter {
			constraint := get_type_param_constraint(c, source)
			if constraint != ct.TYPE_NONE && constraint != source && _type_has_type_param_constituent(c, constraint) {
				tp_key := _pack_relater_pair(source, target)
				if _is_active_deferred_pair(&c.relater, tp_key) {
					return .Maybe
				}
				is_root := _is_relater_root(&c.relater)
				_, _ = append(&c.relater.active_deferred, tp_key)
				res := _relate_types(c, constraint, target, .Comparable, false)
				_ = pop(&c.relater.active_deferred)
				if is_root {
					clear(&c.relater.maybe_keys)
					c.relater.had_unreliable_cutoff = false
					if res == .Maybe {
						return .True
					}
				}
				return res
			}
			return .False
		}
		// `T` is assignable to single-element variadic tuple `[...X]` (or `readonly [...X]`)
		// when `T <: X` and mutability matches (`readonly` target always ok; mutable target
		// requires `T`'s constraint not to be readonly).
		if tk == .Tuple {
			if tt := ct.store_tuple(&c.store, target); tt != nil && len(tt.elem_types) == 1 && (.Variadic in tt.elem_flags[0]) {
				// Copy fields BEFORE `_is_readonly_array_or_tuple_constraint` (which may grow `c.store.tuples`).
				t_ro := tt.is_readonly
				t_elem0 := tt.elem_types[0]
				can_assign_ro := t_ro || kind == .Comparable || !_is_readonly_array_or_tuple_constraint(c, source)
				if can_assign_ro {
					tp_key := _pack_relater_pair(source, target)
					if _is_active_deferred_pair(&c.relater, tp_key) {
						return .Maybe
					}
					is_root := _is_relater_root(&c.relater)
					_, _ = append(&c.relater.active_deferred, tp_key)
					r := _relate_types(c, source, t_elem0, kind, false)
					_ = pop(&c.relater.active_deferred)
					if r != .False {
						if is_root {
							clear(&c.relater.maybe_keys)
							c.relater.had_unreliable_cutoff = false
							if r == .Maybe {
								return .True
							}
						}
						return r
					}
					if is_root {
						clear(&c.relater.maybe_keys)
						c.relater.had_unreliable_cutoff = false
					}
				}
			}
		}
		// Tuple/array-constrained type parameter `T` assignable to `Array<E>` / `ReadonlyArray<E>` /
		// `Iterable<E>` (e.g. `T extends [string, ...string[]]` <: `readonly T[number][]` or `Iterable<T[number]>`):
		// relate `T[number]` directly to `E` BEFORE widening `T` to its base constraint!
		if tk == .Object && kind != .Identity {
			t_elem := ct.TYPE_NONE
			t_allows_ro := false
			if arr_elem, arr_ro, is_arr := get_array_element_type(c, target); is_arr {
				t_elem = arr_elem
				t_allows_ro = arr_ro || kind == .Comparable
			} else if (.Reference in ct.store_object_flags(&c.store, target)) {
				_ensure_globals_cached(c)
				if c.global_iterable_sym != binder.SYMBOL_ID_NONE {
					if tobj := ct.store_object(&c.store, target); tobj != nil && tobj.target != ct.TYPE_NONE {
						if th := ct.store_header(&c.store, tobj.target); th != nil && th.symbol != binder.SYMBOL_ID_NONE &&
							binder.get_canonical_symbol(c.pb, th.symbol) == c.global_iterable_sym {
							targs := ct.object_type_args(&c.store, tobj)
							if len(targs) >= 1 {
								t_elem = targs[0]
								t_allows_ro = true
							}
						}
					}
				}
			}
			if t_elem != ct.TYPE_NONE {
				con_arr, con_ro := _is_array_or_tuple_base_for_mapped(c, source)
				if con_arr && (t_allows_ro || !con_ro) {
					tp_key := _pack_relater_pair(source, target)
					if !_is_active_deferred_pair(&c.relater, tp_key) {
						elem_t := get_indexed_access_type(c, source, ct.TYPE_NUMBER)
						if elem_t != ct.TYPE_NONE && elem_t != ct.TYPE_ERROR {
							is_root := _is_relater_root(&c.relater)
							saved_maybe := len(c.relater.maybe_keys)
							saved_unreliable := c.relater.had_unreliable_cutoff
							_, _ = append(&c.relater.active_deferred, tp_key)
							r := _relate_types(c, elem_t, t_elem, kind, false)
							_ = pop(&c.relater.active_deferred)
							if r != .False {
								if is_root {
									clear(&c.relater.maybe_keys)
									c.relater.had_unreliable_cutoff = false
									if r == .Maybe {
										return .True
									}
								}
								return r
							}
							if is_root {
								clear(&c.relater.maybe_keys)
								c.relater.had_unreliable_cutoff = false
							} else {
								if len(c.relater.maybe_keys) > saved_maybe {
									resize(&c.relater.maybe_keys, saved_maybe)
								}
								c.relater.had_unreliable_cutoff = saved_unreliable
							}
						}
					}
				}
			}
		}
		constraint := get_type_param_constraint(c, source)
		if constraint != ct.TYPE_NONE && constraint != source {
			if simple := is_simple_type_related_to(c, constraint, target, kind); simple != .Unknown {
				return simple
			}
			tp_key := _pack_relater_pair(source, target)
			if _is_active_deferred_pair(&c.relater, tp_key) {
				return .Maybe
			}
			is_root := _is_relater_root(&c.relater)
			_, _ = append(&c.relater.active_deferred, tp_key)
			res := _relate_types(c, constraint, target, kind, false, in_target_intersection = in_target_intersection)
			if res == .False {
				// Exact `tsgo` `relater.go:3709` fallback: when `constraint` uses polymorphic `this`
				// (e.g. `Request extends IncomingMessage` checked against `IncomingMessage[this := Request]`),
				// substitute `this := source` into `constraint` and retry!
				if con_with_this := get_type_with_this_argument(c, constraint, source); con_with_this != constraint {
					res = _relate_types(c, con_with_this, target, kind, false, in_target_intersection = in_target_intersection)
				}
			}
			_ = pop(&c.relater.active_deferred)
			if is_root {
				clear(&c.relater.maybe_keys)
				c.relater.had_unreliable_cutoff = false
				if res == .Maybe {
					return .True
				}
			}
			return res
		}
		if target == ct.TYPE_EMPTY_OBJECT {
			return .True if (!c.opts.strict_null_checks && kind != .Identity) else .False
		}
		// Under `!strictNullChecks`, an unconstrained type parameter `T` has effective constraint `{}`
		// and is assignable to `Object` and empty/weak object types (e.g. `{ s?: number }`).
		if !c.opts.strict_null_checks && kind != .Identity && tk == .Object {
			if _is_global_object_type(c, target) {
				return .True
			}
			t_owner, _ := _obj_shape_owner(c, target)
			if tobj := ct.store_object(&c.store, t_owner); tobj != nil {
				if len(ct.object_call_sigs(&c.store, tobj)) == 0 &&
					len(ct.object_construct_sigs(&c.store, tobj)) == 0 &&
					len(ct.object_index_infos(&c.store, tobj)) == 0 {
					all_opt := true
					for tp in ct.object_props(&c.store, tobj) {
						if .Optional not_in tp.flags {
							all_opt = false
							break
						}
					}
					if all_opt {
						return .True
					}
				}
			}
		}
		return .True if kind == .Comparable else .False
	}
	// Single-element variadic tuple source `[...X]` (or `readonly [...X]`) is assignable to `T`
	// when `X <: T` and mutability is compatible (`[...X]` always ok; `readonly [...X]` requires
	// `Comparable` or a concretely readonly array/tuple target — never a generic `Type_Parameter`,
	// which could be instantiated with a mutable tuple).
	if sk == .Tuple && kind != .Identity {
		if st := ct.store_tuple(&c.store, source); st != nil && len(st.elem_types) == 1 && (.Variadic in st.elem_flags[0]) {
			s_ro := st.is_readonly
			s_elem0 := st.elem_types[0]
			ro_ok := !s_ro || kind == .Comparable
			if !ro_ok {
				if tk == .Tuple {
					if tt := ct.store_tuple(&c.store, target); tt != nil && tt.is_readonly {
						ro_ok = true
					}
				} else if tk == .Object {
					if _, t_arr_ro, is_arr := get_array_element_type(c, target); is_arr && t_arr_ro {
						ro_ok = true
					}
				}
			}
			if ro_ok {
				v_key := _pack_relater_pair(source, target)
				if !_is_active_deferred_pair(&c.relater, v_key) {
					is_root := _is_relater_root(&c.relater)
					saved_maybe := len(c.relater.maybe_keys)
					saved_unreliable := c.relater.had_unreliable_cutoff
					_, _ = append(&c.relater.active_deferred, v_key)
					vr := _relate_types(c, s_elem0, target, kind, false, in_target_intersection = in_target_intersection)
					_ = pop(&c.relater.active_deferred)
					if vr != .False {
						if is_root {
							clear(&c.relater.maybe_keys)
							c.relater.had_unreliable_cutoff = false
							if vr == .Maybe {
								return .True
							}
						}
						return vr
					}
					if is_root {
						clear(&c.relater.maybe_keys)
						c.relater.had_unreliable_cutoff = false
					} else {
						if len(c.relater.maybe_keys) > saved_maybe {
							resize(&c.relater.maybe_keys, saved_maybe)
						}
						c.relater.had_unreliable_cutoff = saved_unreliable
					}
				}
			}
		}
	}
	if tk == .Type_Parameter {
		// Allow deferred conditional / mapped / indexed-access sources to simplify to their
		// base constraints (e.g. `Substitution(T, string) <: T`) in Step 6 before rejecting!
		if sk == .Conditional || sk == .Mapped || sk == .Indexed_Access {
			return _relate_type_level(c, source, target, kind, check_excess, in_target_intersection)
		}
		// Materialized non-remapped mapped source (e.g. `Record<PropertyKey, any>` recorded in
		// `c.mapped_homomorphic_src`) assigned to a generic `Type_Parameter` target: matches `tsgo`
		// `structuredTypeRelatedTo` (`relater.go:3698`) — ONLY for `.Assignable` (so `Record<any, any>`
		// is assignable to `T`, NOT a subtype of `T` during union/intersection subtype reduction!).
		if sk == .Object && kind == .Assignable {
			if orig_mapped, has_m := _steady_type_map_get(&c.mapped_homomorphic_src, source); has_m &&
				orig_mapped != ct.TYPE_NONE && ct.store_kind(&c.store, orig_mapped) == .Mapped {
				if r := _relate_mapped_origin_to_generic_target(c, orig_mapped, target, kind); r != .False {
					return r
				}
			}
		}
		if kind == .Comparable {
			constraint := get_type_param_constraint(c, target)
			if constraint != ct.TYPE_NONE && constraint != target {
				if simple := is_simple_type_related_to(c, source, constraint, kind); simple != .Unknown {
					return simple
				}
				tp_key := _pack_relater_pair(source, target)
				if _is_active_deferred_pair(&c.relater, tp_key) {
					return .Maybe
				}
				is_root := _is_relater_root(&c.relater)
				_, _ = append(&c.relater.active_deferred, tp_key)
				res := _relate_types(c, source, constraint, kind, false)
				_ = pop(&c.relater.active_deferred)
				if is_root {
					clear(&c.relater.maybe_keys)
					c.relater.had_unreliable_cutoff = false
					if res == .Maybe {
						return .True
					}
				}
				return res
			}
			return .True
		}
		return .False
	}

	// 5b. Same generic type-alias variance fast-path (e.g. `QueryFunction<T, K, TPageParam>` <:
	//     `QueryFunction<T, K, never>` via contravariant `TPageParam`). Alias variances are
	//     measured by the pure read-only structural walker (zero marker probing); failing
	//     non-explicit checks safely fall back to structural comparison.
	if kind != .Identity && kind != .Comparable &&
		source >= ct.TYPE_FIRST_DYNAMIC && target >= ct.TYPE_FIRST_DYNAMIC &&
		c.variance_cache.alias_origins.count > 0 &&
		len(c.variance_cache.stack) == 0 && c.relater.probe_inst_limit == 0 {
		if s_asym, s_aargs, s_aok := _alias_origin_get(&c.variance_cache, source); s_aok {
			if t_asym, t_aargs, t_aok := _alias_origin_get(&c.variance_cache, target); t_aok &&
				s_asym == t_asym && len(s_aargs) == len(t_aargs) && len(s_aargs) > 0 &&
				!_is_active_relation_pair(&c.relater, source, target) {
				is_root := _is_relater_root(&c.relater)
				_relater_push_pair(c, source, target)
				var_res, decided := _relate_same_alias_via_variance(c, s_asym, s_aargs, t_aargs, kind)
				_relater_pop_pair(c)
				if decided {
					if is_root {
						clear(&c.relater.maybe_keys)
						c.relater.had_unreliable_cutoff = false
						if var_res == .Maybe {
							var_res = .True
						}
					}
					return var_res
				}
			}
		}
	}

	// 6. Index (`keyof T`) / Indexed_Access / Conditional / Mapped / Template_Literal / String_Mapping.
	// Before delegating to type-level base-constraint widening, check single-element variadic tuple
	// target `[...X]` (e.g. `Parameters<T> <: [...Parameters<T>]` in `memoize.ts:166`)!
	if tk == .Tuple && (sk == .Conditional || sk == .Mapped || sk == .Indexed_Access) {
		if tt := ct.store_tuple(&c.store, target); tt != nil && len(tt.elem_types) == 1 && (.Variadic in tt.elem_flags[0]) {
			t_ro := tt.is_readonly
			t_elem0 := tt.elem_types[0]
			is_src_ro := false
			if !t_ro && kind != .Comparable {
				if is_arr_tup, ro := _is_array_or_tuple_base_for_mapped(c, source); is_arr_tup && ro {
					is_src_ro = true
				}
			}
			if !is_src_ro {
				v_key := _pack_relater_pair(source, target)
				if !_is_active_deferred_pair(&c.relater, v_key) {
					is_root := _is_relater_root(&c.relater)
					_, _ = append(&c.relater.active_deferred, v_key)
					vr := _relate_types(c, source, t_elem0, kind, false)
					_ = pop(&c.relater.active_deferred)
					if vr != .False {
						if is_root {
							clear(&c.relater.maybe_keys)
							c.relater.had_unreliable_cutoff = false
							if vr == .Maybe {
								return .True
							}
						}
						return vr
					}
					if is_root {
						clear(&c.relater.maybe_keys)
						c.relater.had_unreliable_cutoff = false
					}
				}
			}
		}
	}
	if sk == .Index || tk == .Index || sk == .Indexed_Access || tk == .Indexed_Access ||
		sk == .Conditional || tk == .Conditional || sk == .Mapped || tk == .Mapped ||
		sk == .Template_Literal || tk == .Template_Literal || sk == .String_Mapping || tk == .String_Mapping {
		return _relate_type_level(c, source, target, kind, check_excess, in_target_intersection)
	}

	// 7. Tuple relations.
	if sk == .Tuple && tk == .Tuple {
		return _relate_tuples(c, source, target, kind)
	}
	if sk == .Tuple && tk == .Object {
		return _relate_tuple_to_object(c, source, target, kind)
	}
	if sk == .Object && tk == .Tuple {
		// An array type `S[]` / `readonly S[]` is structurally equivalent to a single-element
		// unbounded rest tuple `[...T[]]` / `readonly [...T[]]` (`len == 1 && .Rest in elem_flags[0]`).
		if tt := ct.store_tuple(&c.store, target); tt != nil && len(tt.elem_types) == 1 && (.Rest in tt.elem_flags[0]) {
			t_ro := tt.is_readonly
			t_elem := tt.elem_types[0]
			if s_elem, s_ro, is_arr := get_array_element_type(c, source); is_arr {
				if kind == .Identity {
					if s_ro != t_ro {
						return .False
					}
					return _relate_types(c, s_elem, t_elem, .Identity, false)
				}
				if s_ro && !t_ro && kind != .Comparable {
					return .False
				}
				return _relate_types(c, s_elem, t_elem, kind, false)
			}
		}
		if kind == .Comparable {
			return _relate_tuple_to_object(c, target, source, .Comparable)
		}
		return .False
	}

	// 8. Primitive source against Object target (apparent type, e.g., `string` -> `{ length: number }`).
	//    Preserve `source_is_primitive = true` so primitives are NEVER implicitly indexable against
	//    string/symbol index signatures (even when target index value is `any`, matching `tsgo`).
	if (ct.store_flags(&c.store, source) & ct.TYPE_FLAGS_PRIMITIVE) != {} && tk == .Object {
		// Null/undefined/void do not have apparent object types.
		sf := ct.store_flags(&c.store, source)
		if (sf & (ct.TYPE_FLAGS_NULLABLE | ct.Type_Flags{.Void})) != {} {
			return .False
		}
		apparent := get_apparent_type(c, source)
		if apparent != source && apparent != ct.TYPE_NONE {
			if ct.store_kind(&c.store, apparent) == .Object {
				return _relate_objects(c, apparent, target, kind, false, source_is_primitive = true, in_target_intersection = in_target_intersection)
			}
			return _relate_types(c, apparent, target, kind, false, in_target_intersection = in_target_intersection)
		}
		// Fallback when the boxed primitive interface (e.g. `BigInt` under ES2019 lib) is not declared:
		// primitive still matches `{}` / `Object` / all-optional weak object types, without implicit indexing.
		if kind != .Identity {
			return _relate_objects(c, ct.TYPE_EMPTY_OBJECT, target, kind, false, source_is_primitive = true, in_target_intersection = in_target_intersection)
		}
		return .False
	}
	if sk == .Object && (ct.store_flags(&c.store, target) & ct.TYPE_FLAGS_PRIMITIVE) != {} {
		if kind == .Comparable {
			apparent := get_apparent_type(c, target)
			if apparent != target && apparent != ct.TYPE_NONE {
				return _relate_types(c, source, apparent, .Comparable, false)
			}
		}
		return .False
	}

	// 8b. Non-primitive `object` keyword against Object target (e.g. `object` -> `{ t?: string }`,
	//     `object` -> `Object`, `object` -> `{ toString(): string }`).
	//     `object` has zero own properties (exempt from weak-type check) and inherits `Object` prototype
	//     members, but is NOT implicitly indexable against non-`any` index signatures.
	if (.Non_Primitive in ct.store_flags(&c.store, source)) && tk == .Object && kind != .Identity {
		t_owner, t_lazy := _obj_shape_owner(c, target)
		if tobj := ct.store_object(&c.store, t_owner); tobj != nil {
			t_idxs := ct.object_index_infos(&c.store, tobj)
			if len(t_idxs) > 0 {
				t_mapper := _build_base_ref_mapper(c, target, t_owner) if t_lazy else ct.MAPPER_ID_NONE
				for ii in t_idxs {
					vt := instantiate_type(c, ii.value_type, t_mapper) if t_mapper != ct.MAPPER_ID_NONE else ii.value_type
					if vt != ct.TYPE_ANY {
						return .False
					}
				}
			}
		}
		return _relate_objects(c, ct.TYPE_EMPTY_OBJECT, target, kind, false, in_target_intersection = in_target_intersection)
	}

	// 9. Object vs Object (interfaces, classes, references, anonymous objects, callables).
	if sk == .Object && tk == .Object {
		return _relate_objects(c, source, target, kind, check_excess, in_target_intersection = in_target_intersection)
	}

	return .False
}

// =============================================================================
// Empty Non-Nullish Object & Non-Any Index Signature Helpers
// =============================================================================

// Return true iff `m` is truly an empty non-nullish anonymous object `{}` (or an intersection
// whose constituents are all empty non-nullish anonymous objects). Rejects `object`, `Object`,
// interfaces, `Record<string, T>`, `{ a?: T }`, `Partial<X>`, `{ toString(): string }`, etc.
@(private = "file", require_results)
_is_empty_non_nullish_object :: proc(c: ^Checker, m: ct.Type_Id, depth: int = 0) -> bool {
	if depth >= 4 || m == ct.TYPE_NONE {
		return false
	}
	if m == ct.TYPE_EMPTY_OBJECT {
		return true
	}
	h := ct.store_header(&c.store, m)
	if h == nil {
		return false
	}
	if h.kind == .Intersection {
		inter := ct.store_intersection(&c.store, m)
		if inter == nil || len(inter.types) == 0 {
			return false
		}
		// Copy slice header by value before any recursive call.
		inter_types := inter.types
		for im in inter_types {
			if !_is_empty_non_nullish_object(c, im, depth + 1) {
				return false
			}
		}
		return true
	}
	if h.kind != .Object {
		return false
	}
	if (.Anonymous not_in h.object_flags) || (.Mapped in h.object_flags) {
		return false
	}
	ensure_object_members_resolved(c, m)
	obj := ct.store_object(&c.store, m)
	if obj == nil {
		return false
	}
	return len(ct.object_props(&c.store, obj)) == 0 &&
		len(ct.object_call_sigs(&c.store, obj)) == 0 &&
		len(ct.object_construct_sigs(&c.store, obj)) == 0 &&
		len(ct.object_index_infos(&c.store, obj)) == 0
}

// Return true iff `target` is an `.Object` with at least one index signature other than
// permissive `{ [k: string]: any }`.
@(private = "file", require_results)
_object_has_non_any_index_sig :: proc(c: ^Checker, target: ct.Type_Id) -> bool {
	if ct.store_kind(&c.store, target) != .Object {
		return false
	}
	t_owner, t_lazy := _obj_shape_owner(c, target)
	tobj := ct.store_object(&c.store, t_owner)
	if tobj == nil {
		return false
	}
	t_idx_count := len(ct.object_index_infos(&c.store, tobj))
	if t_idx_count == 0 {
		return false
	}
	t_ref_m := _build_base_ref_mapper(c, target, t_owner) if t_lazy else ct.MAPPER_ID_NONE
	has_str_any := false
	all_any := true
	for i in 0 ..< t_idx_count {
		ii := ct.object_index_infos(&c.store, ct.store_object(&c.store, t_owner))[i]
		kt := instantiate_type(c, ii.key_type, t_ref_m) if (t_lazy && t_ref_m != ct.MAPPER_ID_NONE) else ii.key_type
		vt := instantiate_type(c, ii.value_type, t_ref_m) if (t_lazy && t_ref_m != ct.MAPPER_ID_NONE) else ii.value_type
		if vt != ct.TYPE_ANY {
			all_any = false
			break
		}
		if kt == ct.TYPE_STRING {
			has_str_any = true
		}
	}
	return !(all_any && has_str_any)
}

// =============================================================================
// Discriminated Union Splitting (`tsgo`'s `isRelatedToDiscriminatedType`)
// =============================================================================

@(private = "file")
DISCRIMINATED_COMBINATION_CAP :: 25

@(private = "file")
DISCRIMINATED_MAX_PROPS :: 4

@(private = "file")
_Disc_Prop :: struct {
	name:         str.Atom,
	vals:         [DISCRIMINATED_COMBINATION_CAP]ct.Type_Id,
	val_count:    int,
	was_optional: bool,
}

@(private = "file", require_results)
_is_discriminant_unit_type :: #force_inline proc "contextless" (s: ^ct.Type_Store, tid: ct.Type_Id) -> bool {
	f := ct.store_flags(s, tid)
	return (f & (ct.TYPE_FLAGS_LITERAL | ct.Type_Flags{.Unique_ES_Symbol, .Undefined, .Null, .Void})) != {}
}

@(private = "file", require_results)
_extract_unit_discriminant_values :: proc(
	c: ^Checker,
	t: ct.Type_Id,
	is_opt: bool,
	out: ^[DISCRIMINATED_COMBINATION_CAP]ct.Type_Id,
) -> (int, bool) {
	count := 0
	push_unit :: proc(out: ^[DISCRIMINATED_COMBINATION_CAP]ct.Type_Id, count: ^int, v: ct.Type_Id) -> bool {
		for i in 0 ..< count^ {
			if out[i] == v {
				return true
			}
		}
		if count^ >= DISCRIMINATED_COMBINATION_CAP {
			return false
		}
		out[count^] = v
		count^ += 1
		return true
	}

	if t == ct.TYPE_BOOLEAN {
		if !push_unit(out, &count, ct.TYPE_TRUE) || !push_unit(out, &count, ct.TYPE_FALSE) {
			return 0, false
		}
	} else if ct.store_kind(&c.store, t) == .Union {
		u := ct.store_union(&c.store, t)
		if u == nil || len(u.types) == 0 || len(u.types) > DISCRIMINATED_COMBINATION_CAP {
			return 0, false
		}
		for m in u.types {
			if m == ct.TYPE_BOOLEAN {
				if !push_unit(out, &count, ct.TYPE_TRUE) || !push_unit(out, &count, ct.TYPE_FALSE) {
					return 0, false
				}
			} else if _is_discriminant_unit_type(&c.store, m) {
				if !push_unit(out, &count, ct.get_regular_type(&c.store, m)) {
					return 0, false
				}
			} else {
				if !push_unit(out, &count, m) {
					return 0, false
				}
			}
		}
	} else if _is_discriminant_unit_type(&c.store, t) {
		if !push_unit(out, &count, ct.get_regular_type(&c.store, t)) {
			return 0, false
		}
	} else if is_opt && c.opts.strict_null_checks {
		if !push_unit(out, &count, t) {
			return 0, false
		}
	} else {
		return 0, false
	}

	if is_opt && c.opts.strict_null_checks {
		if !push_unit(out, &count, ct.TYPE_UNDEFINED) {
			return 0, false
		}
	}
	return count, count >= 2
}

@(private = "file", require_results)
_target_member_accepts_disc_val :: proc(
	c: ^Checker,
	tm: ct.Type_Id,
	prop_name: str.Atom,
	val: ct.Type_Id,
	was_opt: bool,
) -> bool {
	if tp, found := get_property_of_type(c, tm, prop_name); found {
		if val == ct.TYPE_UNDEFINED && was_opt && (.Optional in tp.flags) {
			return true
		}
		t_pt := tp.type_id
		if (.Optional in tp.flags) && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
			t_pt, _ = ct.make_union2(&c.store, t_pt, ct.TYPE_UNDEFINED)
		}
		return is_type_assignable_to(c, val, t_pt)
	}
	// Target member does not declare `prop_name`: it still accepts any value for an extra property
	// (excess-property checks already ran at the union level!).
	return true
}

@(private = "file", require_results)
_prop_is_discriminated_in_union :: proc(
	c: ^Checker,
	d: ^_Disc_Prop,
	targets: []ct.Type_Id,
) -> bool {
	// A property genuinely discriminates `targets` if at least one target member explicitly
	// declares `d.name` AND rejects at least one of `d.vals` while accepting another!
	for tm in targets {
		if tp, found := get_property_of_type(c, tm, d.name); found {
			t_pt := tp.type_id
			if (.Optional in tp.flags) && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
				t_pt, _ = ct.make_union2(&c.store, t_pt, ct.TYPE_UNDEFINED)
			}
			accepted_any := false
			rejected_any := false
			for i in 0 ..< d.val_count {
				v := d.vals[i]
				ok := (v == ct.TYPE_UNDEFINED && d.was_optional && (.Optional in tp.flags)) ||
					is_type_assignable_to(c, v, t_pt)
				if ok {
					accepted_any = true
				} else {
					rejected_any = true
				}
				if accepted_any && rejected_any {
					return true
				}
			}
		}
	}
	return false
}

// Collect flattened properties/signatures/indexers from an Object or Intersection source
// so we can materialize narrowed discriminant combinations cleanly.
@(private = "file")
_collect_source_props_for_disc_split :: proc(
	c: ^Checker,
	source: ct.Type_Id,
	out_props: ^[dynamic]ct.Prop_Info,
	out_calls: ^[dynamic]ct.Sig_Id,
	out_ctors: ^[dynamic]ct.Sig_Id,
	out_idxs: ^[dynamic]ct.Index_Info,
) -> bool {
	sk := ct.store_kind(&c.store, source)
	if sk == .Object {
		ensure_object_members_resolved(c, source)
		obj := ct.store_object(&c.store, source)
		if obj == nil {
			return false
		}
		for p in ct.object_props(&c.store, obj) {
			_, _ = append(out_props, p)
		}
		for s in ct.object_call_sigs(&c.store, obj) {
			_, _ = append(out_calls, s)
		}
		for s in ct.object_construct_sigs(&c.store, obj) {
			_, _ = append(out_ctors, s)
		}
		for ii in ct.object_index_infos(&c.store, obj) {
			_, _ = append(out_idxs, ii)
		}
		return len(out_props^) > 0
	}
	if sk == .Intersection {
		inter := ct.store_intersection(&c.store, source)
		if inter == nil || len(inter.types) == 0 {
			return false
		}
		m_stack: [16]ct.Type_Id = ---
		m_copy, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
		if len(m_copy) != len(inter.types) {
			return false
		}
		defer if m_heap {
			delete(m_copy, c.heap_alloc)
		}
		for m in m_copy {
			if ct.store_kind(&c.store, m) != .Object {
				continue
			}
			ensure_object_members_resolved(c, m)
			mobj := ct.store_object(&c.store, m)
			if mobj == nil {
				continue
			}
			p_count := len(ct.object_props(&c.store, mobj))
			for i in 0 ..< p_count {
				mp := ct.object_props(&c.store, ct.store_object(&c.store, m))[i]
				seen := false
				for existing in out_props^ {
					if existing.name == mp.name {
						seen = true
						break
					}
				}
				if !seen {
					if merged_p, ok := get_property_of_type(c, source, mp.name); ok {
						_, _ = append(out_props, merged_p)
					} else {
						_, _ = append(out_props, mp)
					}
				}
			}
			for s in ct.object_call_sigs(&c.store, ct.store_object(&c.store, m)) {
				_, _ = append(out_calls, s)
			}
			for s in ct.object_construct_sigs(&c.store, ct.store_object(&c.store, m)) {
				_, _ = append(out_ctors, s)
			}
			for ii in ct.object_index_infos(&c.store, ct.store_object(&c.store, m)) {
				_, _ = append(out_idxs, ii)
			}
		}
		return len(out_props^) > 0
	}
	return false
}

// Split an object/intersection source across its union-typed discriminant properties
// (capped at `DISCRIMINATED_COMBINATION_CAP = 25` combinations, matching `tsgo`'s
// `isRelatedToDiscriminatedType`) and verify every combination relates to some constituent
// of `target_union`!
@(private = "file", require_results)
_relate_to_discriminated_union :: proc(
	c: ^Checker,
	source, target_union: ct.Type_Id,
	target_members_in: []ct.Type_Id,
	kind: Relation_Kind,
) -> ct.Ternary {
	if len(target_members_in) < 2 {
		return .False
	}
	disc_key := _pack_relater_pair(source, target_union)
	if _is_active_deferred_pair(&c.relater, disc_key) {
		return .False
	}

	// Zero-alloc O(1) fast bailout: if `source` is an `.Object` with no unit-union / boolean /
	// optional-unit property at all (99% of failing object-to-union checks), return immediately!
	if ct.store_kind(&c.store, source) == .Object {
		// Arrays never carry unit-union discriminant properties: skip without resolving members!
		if _, _, is_arr := get_array_element_type(c, source); is_arr {
			return .False
		}
		sh := ct.store_header(&c.store, source)
		s_owner := source
		if sh != nil && (.Members_Resolved not_in sh.object_flags) {
			s_owner, _ = _obj_shape_owner(c, source)
		}
		if sobj := ct.store_object(&c.store, s_owner); sobj != nil {
			props := ct.object_props(&c.store, sobj)
			if len(props) == 0 || len(props) > 32 {
				return .False
			}
			has_cand := false
			for p in props {
				if p.type_id == ct.TYPE_BOOLEAN || ct.store_kind(&c.store, p.type_id) == .Union ||
					((.Optional in p.flags) && c.opts.strict_null_checks) {
					has_cand = true
					break
				}
			}
			if !has_cand {
				return .False
			}
		} else {
			return .False
		}
	}

	// Copy target union members BEFORE any resolution/allocation that may grow `c.store.unions`.
	t_stack: [16]ct.Type_Id = ---
	targets, t_heap := _stack_or_heap_copy(target_members_in, t_stack[:], c.heap_alloc)
	if len(targets) != len(target_members_in) {
		return .False
	}
	defer if t_heap {
		delete(targets, c.heap_alloc)
	}

	src_props, e1 := make([dynamic]ct.Prop_Info, 0, 8, c.heap_alloc)
	src_calls, e2 := make([dynamic]ct.Sig_Id, 0, 2, c.heap_alloc)
	src_ctors, e3 := make([dynamic]ct.Sig_Id, 0, 2, c.heap_alloc)
	src_idxs, e4 := make([dynamic]ct.Index_Info, 0, 2, c.heap_alloc)
	defer {
		delete(src_props)
		delete(src_calls)
		delete(src_ctors)
		delete(src_idxs)
	}
	if e1 != nil || e2 != nil || e3 != nil || e4 != nil {
		return .False
	}
	if !_collect_source_props_for_disc_split(c, source, &src_props, &src_calls, &src_ctors, &src_idxs) {
		return .False
	}

	// Discover discriminant properties on `source` whose product of cardinalities <= 25.
	discs: [DISCRIMINATED_MAX_PROPS]_Disc_Prop
	disc_count := 0
	total_combos := 1

	for p in src_props {
		if disc_count >= DISCRIMINATED_MAX_PROPS {
			break
		}
		cand := _Disc_Prop{
			name         = p.name,
			was_optional = .Optional in p.flags,
		}
		vc, ok := _extract_unit_discriminant_values(c, p.type_id, cand.was_optional, &cand.vals)
		if !ok || vc < 2 {
			continue
		}
		cand.val_count = vc
		if total_combos * vc > DISCRIMINATED_COMBINATION_CAP {
			continue
		}
		if !_prop_is_discriminated_in_union(c, &cand, targets) {
			continue
		}
		discs[disc_count] = cand
		disc_count += 1
		total_combos *= vc
	}
	if disc_count == 0 {
		return .False
	}

	_, _ = append(&c.relater.active_deferred, disc_key)
	defer _ = pop(&c.relater.active_deferred)

	// Enumerate all `total_combos` combinations via mixed-radix odometer.
	odometer: [DISCRIMINATED_MAX_PROPS]int
	overall := ct.Ternary.True

	for _ in 0 ..< total_combos {
		// Pre-filter target members that accept this combination's discriminant values in O(1).
		any_cand_target := false
		for tm in targets {
			accepts := true
			for di in 0 ..< disc_count {
				d := &discs[di]
				if !_target_member_accepts_disc_val(c, tm, d.name, d.vals[odometer[di]], d.was_optional) {
					accepts = false
					break
				}
			}
			if accepts {
				any_cand_target = true
				break
			}
		}
		if !any_cand_target {
			return .False
		}

		// Build narrowed anonymous object for this combination.
		split_obj, o_err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
		if o_err != nil {
			return .False
		}
		mb_mark := member_builder_push(c)
		for sp in src_props {
			p_out := sp
			for di in 0 ..< disc_count {
				d := &discs[di]
				if sp.name == d.name {
					v := d.vals[odometer[di]]
					p_out.type_id = v
					if v == ct.TYPE_UNDEFINED && d.was_optional {
						p_out.flags += {.Optional}
					} else {
						p_out.flags -= {.Optional}
					}
					break
				}
			}
			member_builder_push_prop_unique(c, p_out)
		}
		for s in src_calls {
			member_builder_add_call_sig(c, mb_mark, s)
		}
		for s in src_ctors {
			member_builder_add_construct_sig(c, mb_mark, s)
		}
		for ii in src_idxs {
			member_builder_add_index_info(c, mb_mark, ii)
		}
		member_builder_freeze(c, split_obj, mb_mark)
		member_builder_pop(c, mb_mark)

		// Verify this narrowed combination matches at least one discriminant-compatible target member!
		combo_best := ct.Ternary.False
		for tm in targets {
			accepts := true
			for di in 0 ..< disc_count {
				d := &discs[di]
				if !_target_member_accepts_disc_val(c, tm, d.name, d.vals[odometer[di]], d.was_optional) {
					accepts = false
					break
				}
			}
			if !accepts {
				continue
			}
			r := _relate_types(c, split_obj, tm, kind, false)
			if r == .True {
				combo_best = .True
				break
			}
			combo_best = ct.ternary_or(combo_best, r)
		}
		if combo_best == .False {
			return .False
		}
		overall = ct.ternary_and(overall, combo_best)

		// Advance odometer.
		for di := disc_count - 1; di >= 0; di -= 1 {
			odometer[di] += 1
			if odometer[di] < discs[di].val_count {
				break
			}
			odometer[di] = 0
		}
	}

	return overall
}

@(private = "file", require_results)
_find_indexed_access_key_tp :: proc(c: ^Checker, t: ct.Type_Id, depth: int) -> ct.Type_Id {
	if depth >= 6 || t < ct.TYPE_FIRST_DYNAMIC {
		return ct.TYPE_NONE
	}
	#partial switch ct.store_kind(&c.store, t) {
	case .Indexed_Access:
		if ia := ct.store_indexed_access(&c.store, t); ia != nil {
			if ct.store_kind(&c.store, ia.index_type) == .Type_Parameter {
				return ia.index_type
			}
			if k := _find_indexed_access_key_tp(c, ia.object_type, depth + 1); k != ct.TYPE_NONE {
				return k
			}
			return _find_indexed_access_key_tp(c, ia.index_type, depth + 1)
		}
	case .Union:
		if u := ct.store_union(&c.store, t); u != nil {
			for m in u.types {
				if k := _find_indexed_access_key_tp(c, m, depth + 1); k != ct.TYPE_NONE {
					return k
				}
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, t); inter != nil {
			for m in inter.types {
				if k := _find_indexed_access_key_tp(c, m, depth + 1); k != ct.TYPE_NONE {
					return k
				}
			}
		}
	}
	return ct.TYPE_NONE
}

@(private = "file", require_results)
_relate_indexed_fn_to_union_by_finite_key :: proc(
	c: ^Checker,
	source, target: ct.Type_Id,
	kind: Relation_Kind,
) -> bool {
	if c.eval_depth >= MAX_EVAL_DEPTH {
		return false
	}
	ensure_object_members_resolved(c, source)
	sobj := ct.store_object(&c.store, source)
	if sobj == nil || len(ct.object_props(&c.store, sobj)) > 0 {
		return false
	}
	calls := ct.object_call_sigs(&c.store, sobj)
	if len(calls) != 1 {
		return false
	}
	sig := ct.store_signature(&c.store, calls[0])
	if sig == nil || len(sig.type_params) > 0 || len(sig.params) == 0 {
		return false
	}
	key_tp := ct.TYPE_NONE
	for p in sig.params {
		if k := _find_indexed_access_key_tp(c, p.type_id, 0); k != ct.TYPE_NONE {
			if key_tp == ct.TYPE_NONE {
				key_tp = k
			} else if key_tp != k {
				return false
			}
		}
	}
	if key_tp == ct.TYPE_NONE {
		return false
	}
	base_con := get_base_constraint_type(c, key_tp)
	if base_con == ct.TYPE_NONE || ct.store_kind(&c.store, base_con) != .Union {
		return false
	}
	bu := ct.store_union(&c.store, base_con)
	if bu == nil || len(bu.types) < 2 || len(bu.types) > 8 {
		return false
	}
	u_stack: [8]ct.Type_Id = ---
	u_copy := u_stack[:len(bu.types)]
	copy(u_copy, bu.types)
	for um in u_copy {
		if (ct.store_flags(&c.store, um) & ct.TYPE_FLAGS_UNIT) == {} {
			return false
		}
	}
	// Soundness gate: check full union `K := base_con` AND every singleton `K := U_i`.
	full_m, fm_err := ct.make_simple_mapper(&c.store, key_tp, base_con)
	if fm_err != nil {
		return false
	}
	inst_full := instantiate_type(c, source, full_m)
	if inst_full == source || inst_full == ct.TYPE_NONE || _relate_types(c, inst_full, target, kind, false) == .False {
		return false
	}
	for um in u_copy {
		sm, sm_err := ct.make_simple_mapper(&c.store, key_tp, um)
		if sm_err != nil {
			return false
		}
		inst_u := instantiate_type(c, source, sm)
		if inst_u == source || inst_u == ct.TYPE_NONE || _relate_types(c, inst_u, target, kind, false) == .False {
			return false
		}
	}
	return true
}

// One-step shallow base-constraint reduction on non-`Type_Parameter` instantiable
// constituents of an intersection (`.Indexed_Access`, `.Conditional`, `.Mapped`) WITHOUT
// widening bare `.Type_Parameter`s — e.g. `Config["context"] & {}` -> `(TContext | undefined) & {}`
// -> `TContext & {}` (preserving `TContext` instead of transitively widening it to its constraint).
@(private = "file", require_results)
_get_shallow_intersection_base_constraint :: proc(
	c: ^Checker,
	inter_types: []ct.Type_Id,
) -> ct.Type_Id {
	if len(inter_types) == 0 {
		return ct.TYPE_NONE
	}
	s_stack: [16]ct.Type_Id = ---
	s_buf, s_heap := _stack_or_heap_alloc(ct.Type_Id, s_stack[:], len(inter_types), c.heap_alloc)
	if len(s_buf) != len(inter_types) {
		return ct.TYPE_NONE
	}
	defer if s_heap {
		delete(s_buf, c.heap_alloc)
	}

	changed := false
	for m, i in inter_types {
		reduced := m
		#partial switch ct.store_kind(&c.store, m) {
		case .Indexed_Access:
			if b := get_indexed_access_base_constraint(c, m); b != ct.TYPE_NONE && b != m && b != ct.TYPE_ERROR && b != ct.TYPE_UNKNOWN {
				reduced = b
			}
		case .Conditional:
			if b := get_conditional_default_constraint(c, m); b != ct.TYPE_NONE && b != m && b != ct.TYPE_ERROR && b != ct.TYPE_UNKNOWN {
				reduced = b
			}
		case .Mapped:
			if mmd := ct.store_mapped(&c.store, m); mmd != nil && mmd.optional_mod != .Remove {
				if b := get_mapped_base_constraint(c, m); b != ct.TYPE_NONE && b != m && b != ct.TYPE_ERROR && b != ct.TYPE_UNKNOWN {
					reduced = b
				}
			}
		}
		s_buf[i] = reduced
		if reduced != m {
			changed = true
		}
	}
	if !changed {
		return ct.TYPE_NONE
	}
	return make_reduced_intersection(c, s_buf)
}
