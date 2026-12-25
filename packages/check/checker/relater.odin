#+vet explicit-allocators
package checker

import "core:mem"
import "core:strings"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import sp "mimir:span"
import "mimir:str"
import "mimir:syntax"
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

@(private = "file")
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

@(private = "file", require_results)
_relater_should_abort :: #force_inline proc "contextless" (c: ^Checker) -> bool {
	return c.oom ||
		c.file_aborted ||
		c.store.budget_exceeded ||
		c.relater.relation_count > c.relater.budget_limit ||
		c.file_relation_steps > FILE_RELATION_BUDGET
}

@(private = "file", require_results)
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

@(private = "file")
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

@(private = "file", require_results)
_pack_relater_pair :: #force_inline proc "contextless" (source, target: ct.Type_Id) -> u64 {
	return (u64(source) << 32) | u64(target)
}

@(private = "file", require_results)
_is_relater_root :: #force_inline proc "contextless" (r: ^Relater_State) -> bool {
	return len(r.source_stack) == 0 && len(r.active_deferred) == 0
}

@(private = "file")
_relater_push_pair :: #force_inline proc(c: ^Checker, source, target: ct.Type_Id) {
	idx := len(c.relater.source_stack)
	_, _ = append(&c.relater.source_stack, source)
	_, _ = append(&c.relater.target_stack, target)
	if idx < RELATER_KEY_STACK_CAP {
		c.relater.source_keys[idx] = RELATER_KEY_UNSET
		c.relater.target_keys[idx] = RELATER_KEY_UNSET
	}
}

@(private = "file")
_relater_pop_pair :: #force_inline proc(c: ^Checker) {
	_ = pop(&c.relater.source_stack)
	_ = pop(&c.relater.target_stack)
}

@(private = "file", require_results)
_relater_source_keys :: #force_inline proc "contextless" (r: ^Relater_State) -> []u64 {
	n := min(len(r.source_stack), RELATER_KEY_STACK_CAP)
	return r.source_keys[:n]
}

@(private = "file", require_results)
_relater_target_keys :: #force_inline proc "contextless" (r: ^Relater_State) -> []u64 {
	n := min(len(r.target_stack), RELATER_KEY_STACK_CAP)
	return r.target_keys[:n]
}

@(private = "file", require_results)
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

@(private = "file", require_results)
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
		return _relate_types(c, source, target, kind, true, true)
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

@(private = "file", require_results)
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
	if sk != .Union && sk != .Intersection && tk != .Union && tk != .Intersection {
		return false
	}
	if check_excess && (sk == .Object || sk == .Union) {
		return false
	}
	// Intersections of objects/compounds are expensive to merge structurally: always cache.
	if sk == .Intersection || tk == .Intersection {
		return true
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

@(private = "file", require_results)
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
		_emit_complexity_limit_once(c, sp.SPAN_EMPTY, "relation_budget_limit")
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
			r := _relate_types(c, m, target, kind, false, in_target_intersection = in_target_intersection)
			if r == .True {
				// Guard against optional-property conflicts across intersection constituents:
				// `{ __typename?: "TypeTwo" } & { a: boolean }` must NOT pass `{ __typename?: "TypeOne" }`
				// just because `{ a: boolean }` lacks `__typename`.
				if tk_pre == .Object && target != ct.TYPE_EMPTY_OBJECT && kind != .Comparable &&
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
			res := _relate_intersection_source_to_object(c, source, inter_types, target, kind)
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
				base_src := get_base_constraint_type(c, source)
				if base_src != source && base_src != ct.TYPE_NONE && base_src != ct.TYPE_UNKNOWN {
					is_root := _is_relater_root(&c.relater)
					_, _ = append(&c.relater.active_deferred, ik)
					br := _relate_types(c, base_src, target, kind, false, in_target_intersection = in_target_intersection)
					_ = pop(&c.relater.active_deferred)
					if br != .False {
						if is_root {
							clear(&c.relater.maybe_keys)
							c.relater.had_unreliable_cutoff = false
							if br == .Maybe {
								br = .True
							}
						}
						if can_cache_compound && _can_cache_relation(c, hits_before) && br == .True {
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
	if tk == .Type_Parameter {
		// Allow deferred conditional / mapped / indexed-access sources to simplify to their
		// base constraints (e.g. `Substitution(T, string) <: T`) in Step 6 before rejecting!
		if sk == .Conditional || sk == .Mapped || sk == .Indexed_Access {
			return _relate_type_level(c, source, target, kind, check_excess, in_target_intersection)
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
// Object vs Object Structural & Coinductive Relation
// =============================================================================

@(private = "file", require_results)
_relate_objects :: proc(
	c: ^Checker,
	source, target: ct.Type_Id,
	kind: Relation_Kind,
	check_excess: bool,
	source_is_primitive: bool = false,
	in_target_intersection: bool = false,
) -> ct.Ternary {
	hits_before := c.instantiation_limit_hits
	sh_init := ct.store_header(&c.store, source)
	th_init := ct.store_header(&c.store, target)
	if sh_init == nil || th_init == nil {
		return .False
	}
	// Fast path for Array<S> vs Array<T> / ReadonlyArray<T>.
	if (.Reference in sh_init.object_flags) && (.Reference in th_init.object_flags) {
		s_arr_elem, s_arr_ro, s_is_arr := get_array_element_type(c, source)
		t_arr_elem, t_arr_ro, t_is_arr := get_array_element_type(c, target)
		if s_is_arr && t_is_arr {
			if kind == .Identity && s_arr_ro != t_arr_ro {
				return .False
			}
			if s_arr_ro && !t_arr_ro && kind != .Comparable {
				return .False
			}
			arr_cache := _cache_for_kind(c, kind)
			if cached := ct.relation_cache_get(arr_cache, source, target, 0); cached != 0 {
				if (cached & u8(ct.Relation_Result.Succeeded)) != 0 {
					return .True
				}
				if (cached & u8(ct.Relation_Result.Failed)) != 0 {
					return .False
				}
			}
			// Coinductive cycle guard for recursive array aliases (e.g. `type A = string | A[]`).
			if _is_active_relation_pair(&c.relater, source, target) {
				return .Maybe
			}
			is_root := _is_relater_root(&c.relater)
			_relater_push_pair(c, source, target)
			arr_res := _relate_types(c, s_arr_elem, t_arr_elem, kind, false)
			_relater_pop_pair(c)
			unreliable := c.relater.had_unreliable_cutoff
			was_maybe := arr_res == .Maybe
			if is_root {
				clear(&c.relater.maybe_keys)
				c.relater.had_unreliable_cutoff = false
				if arr_res == .Maybe {
					arr_res = .True
				}
			}
			if arr_res != .Maybe && !(was_maybe && unreliable) && _can_cache_relation(c, hits_before) {
				res_flag := u8(ct.Relation_Result.Succeeded) if arr_res == .True else u8(ct.Relation_Result.Failed)
				_ = ct.relation_cache_put(arr_cache, source, target, res_flag, 0)
			}
			return arr_res
		}
	}

	// Cache lookup (state bit 0 = fresh-literal excess check, state bit 1 = source_is_primitive
	// so apparent `interface String` never collides with primitive `string` in the relation cache;
	// state 3 / bit 2 = in_target_intersection so skipped weak-type checks never poison standalone checks!).
	cache := _cache_for_kind(c, kind)
	state := u8(1 if (check_excess && (.Fresh_Literal in sh_init.object_flags)) else 0)
	if source_is_primitive {
		state |= 2
	}
	if in_target_intersection {
		state = 3 if state == 0 else (state | 4)
	}
	if cached := ct.relation_cache_get(cache, source, target, state); cached != 0 {
		if (cached & u8(ct.Relation_Result.Succeeded)) != 0 {
			return .True
		}
		if (cached & u8(ct.Relation_Result.Failed)) != 0 {
			return .False
		}
	}

	// Coinductive cycle check on active stack & active-root coinductive memo table.
	if _is_active_relation_pair(&c.relater, source, target) ||
		_is_in_maybe_keys(&c.relater, source, target, state, kind) {
		return .Maybe
	}

	// Hard non-termination guard for infinitely expanding generic coinductive types
	// (e.g. `interface Inf<T> { next: Inf<Box<T>> }`).
	save_expanding := c.relater.expanding_flags
	nest_limit :: 2
	if len(c.relater.source_stack) >= nest_limit {
		if (c.relater.expanding_flags & 1) == 0 && is_deeply_nested_type(c, source, c.relater.source_stack[:], nest_limit, _relater_source_keys(&c.relater)) {
			c.relater.expanding_flags |= 1
		}
		if (c.relater.expanding_flags & 2) == 0 && is_deeply_nested_type(c, target, c.relater.target_stack[:], nest_limit, _relater_target_keys(&c.relater)) {
			c.relater.expanding_flags |= 2
		}
	}
	defer c.relater.expanding_flags = save_expanding
	if c.relater.expanding_flags == 3 {
		c.relater.had_unreliable_cutoff = true
		c.variance_cache.active_reliability |= u8(ct.Relation_Result.Reports_Unreliable)
		return .Maybe
	}

	// Empirical / explicit variance O(arity) fast-path for two instantiations of the same generic
	// declaration (including raw generic shell `source == tobj.target`, e.g. polymorphic `this`
	// in `ZodError` vs `ZodError<any>`, or `sobj.target == target`).
	// Inside an active variance probe, short-circuit immediately on mutual-recursion cycles
	// (`A -> B -> A` on `c.variance_cache.stack`) instead of materializing cyclic partner overloads!
	sh_pre := sh_init
	th_pre := th_init
	if (.Reference in sh_pre.object_flags) || (.Reference in th_pre.object_flags) {
		sobj_pre := ct.store_object(&c.store, source)
		tobj_pre := ct.store_object(&c.store, target)
		if sobj_pre != nil && tobj_pre != nil {
			s_is_ref := .Reference in sh_pre.object_flags
			t_is_ref := .Reference in th_pre.object_flags
			var_target := ct.TYPE_NONE
			s_vargs: []ct.Type_Id
			t_vargs: []ct.Type_Id
			if s_is_ref && t_is_ref {
				if sobj_pre.target != ct.TYPE_NONE && sobj_pre.target == tobj_pre.target {
					var_target = sobj_pre.target
					s_vargs = ct.object_type_args(&c.store, sobj_pre)
					t_vargs = ct.object_type_args(&c.store, tobj_pre)
				}
			} else if !s_is_ref && t_is_ref && tobj_pre.target == source {
				var_target = source
				s_vargs = ct.object_type_params(&c.store, sobj_pre)
				t_vargs = ct.object_type_args(&c.store, tobj_pre)
			} else if s_is_ref && !t_is_ref && sobj_pre.target == target {
				var_target = target
				s_vargs = ct.object_type_args(&c.store, sobj_pre)
				t_vargs = ct.object_type_params(&c.store, tobj_pre)
			}
			if var_target != ct.TYPE_NONE && len(s_vargs) > 0 && len(s_vargs) == len(t_vargs) {
				// O(1) identical-argument short-circuit: `Foo<A, B> <: Foo<A, B>` NEVER needs variance probing!
				all_args_eq := true
				for i in 0 ..< len(s_vargs) {
					if s_vargs[i] != t_vargs[i] {
						all_args_eq = false
						break
					}
				}
				if all_args_eq {
					if _can_cache_relation(c, hits_before) {
						_ = ct.relation_cache_put(cache, source, target, u8(ct.Relation_Result.Succeeded), state)
					}
					return .True
				}

				can_var, is_mutual_cycle := _can_use_variance_fast_path(c, var_target)
				if is_mutual_cycle {
					c.relater.had_unreliable_cutoff = true
					return .Maybe
				}
				if can_var {
					is_root := _is_relater_root(&c.relater)
					_relater_push_pair(c, source, target)
					var_res, decided := _relate_same_target_via_variance(c, s_vargs, t_vargs, var_target, kind)
					_relater_pop_pair(c)
					if decided {
						unreliable := c.relater.had_unreliable_cutoff
						was_maybe := var_res == .Maybe
						if is_root {
							clear(&c.relater.maybe_keys)
							c.relater.had_unreliable_cutoff = false
							if var_res == .Maybe {
								var_res = .True
							}
						}
						if var_res != .Maybe && !(was_maybe && unreliable) && _can_cache_relation(c, hits_before) {
							res_flag := u8(ct.Relation_Result.Succeeded) if var_res == .True else u8(ct.Relation_Result.Failed)
							_ = ct.relation_cache_put(cache, source, target, res_flag, state)
						}
						return var_res
					}
				}
			}
		}
	}

	// Heritage base-type O(depth) fast-path: if `source` is a named interface/class (or generic
	// Type_Reference) that extends `target`'s declaration (e.g. `ZodString extends ZodType<...>`
	// or `ZodOptional<T> extends ZodType<...>`), check the matching instantiated base type directly
	// without materializing all 50+ fluent methods of `source`!
	// For `.Comparable` (`as` casts), also check the symmetric direction (`target extends source`,
	// e.g. `ZodNumberFormat<...> as ZodInt`).
	// Re-fetch headers because `_relate_same_target_via_variance` above may have grown `c.store.headers`.
	sh_base := ct.store_header(&c.store, source)
	th_base := ct.store_header(&c.store, target)
	if (kind == .Assignable || kind == .Subtype || kind == .Comparable) &&
		len(c.variance_cache.stack) == 0 && sh_base != nil && th_base != nil &&
		(.Fresh_Literal not_in sh_base.object_flags) &&
		(.Is_Constructor_Type not_in sh_base.object_flags) &&
		(.Is_Constructor_Type not_in th_base.object_flags) {
		s_has_sym := sh_base.symbol != binder.SYMBOL_ID_NONE
		s_is_ref_b := .Reference in sh_base.object_flags
		t_has_sym := th_base.symbol != binder.SYMBOL_ID_NONE
		t_is_ref_b := .Reference in th_base.object_flags
		if t_has_sym && (s_has_sym || s_is_ref_b) {
			if base_res, base_ok, base_cacheable := _try_relate_via_base_type(c, source, target, kind); base_ok {
				if base_cacheable && base_res != .Maybe && _can_cache_relation(c, hits_before) {
					res_flag := u8(ct.Relation_Result.Succeeded) if base_res == .True else u8(ct.Relation_Result.Failed)
					_ = ct.relation_cache_put(cache, source, target, res_flag, state)
				}
				return base_res
			}
		}
		// Sibling empty-interface shared-generic-base fast path:
		// when two distinct named interfaces each have 0 own members and both extend the exact
		// same single generic base interface/class (`interface A extends Base<X> {}` vs
		// `interface B extends Base<Y> {}`), relate `Base<X>` vs `Base<Y>` directly in O(1)!
		if !source_is_primitive && (s_has_sym || s_is_ref_b) && (t_has_sym || t_is_ref_b) &&
			((.Interface in sh_base.object_flags) || s_is_ref_b) &&
			((.Interface in th_base.object_flags) || t_is_ref_b) {
			if sib_res, sib_ok, sib_cacheable := _try_relate_sibling_empty_interfaces(c, source, target, kind); sib_ok {
				if sib_cacheable && sib_res != .Maybe && _can_cache_relation(c, hits_before) {
					res_flag := u8(ct.Relation_Result.Succeeded) if sib_res == .True else u8(ct.Relation_Result.Failed)
					_ = ct.relation_cache_put(cache, source, target, res_flag, state)
				}
				return sib_res
			}
		}
	}

	// Resolve only the uninstantiated generic declaration shape for unmaterialized Type_References
	// so `_relate_object_members` instantiates properties lazily on demand instead of eagerly
	// materializing all 40-70 sibling methods of fluent builders / schema classes!
	s_owner, s_lazy := _obj_shape_owner(c, source)
	t_owner, t_lazy := _obj_shape_owner(c, target)

	sobj := ct.store_object(&c.store, s_owner)
	tobj := ct.store_object(&c.store, t_owner)
	if sobj == nil || tobj == nil {
		return .False
	}

	// In TypeScript, any callable or constructable object is assignable/subtype to global `Function`.
	if kind != .Identity &&
		(len(ct.object_call_sigs(&c.store, sobj)) > 0 || len(ct.object_construct_sigs(&c.store, sobj)) > 0) &&
		_is_global_function_type(c, target) {
		if _can_cache_relation(c, hits_before) {
			_ = ct.relation_cache_put(cache, source, target, u8(ct.Relation_Result.Succeeded), state)
		}
		return .True
	}

	// Excess property check for fresh object literals (runs BEFORE empty-object fast exit for Jsx_Attributes).
	s_obj_flags := ct.store_object_flags(&c.store, source)
	if check_excess && kind == .Assignable && (.Fresh_Literal in s_obj_flags) {
		if t_lazy {
			ensure_object_members_resolved(c, target)
			t_owner = target
			t_lazy = false
		}
		if excess_prop, has_excess := _find_excess_property(c, source, target); has_excess {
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
		// Re-fetch because pattern index matching inside `_find_excess_property` may grow `c.store.objects`.
		sobj = ct.store_object(&c.store, s_owner)
		tobj = ct.store_object(&c.store, t_owner)
		if sobj == nil || tobj == nil {
			return .False
		}
	}

	// Target has zero members, zero signatures, zero indexers -> empty object `{}` accepts any object!
	if len(ct.object_props(&c.store, tobj)) == 0 && len(ct.object_call_sigs(&c.store, tobj)) == 0 &&
		len(ct.object_construct_sigs(&c.store, tobj)) == 0 && len(ct.object_index_infos(&c.store, tobj)) == 0 {
		if kind == .Identity {
			if len(ct.object_props(&c.store, sobj)) != 0 || len(ct.object_call_sigs(&c.store, sobj)) != 0 ||
				len(ct.object_construct_sigs(&c.store, sobj)) != 0 || len(ct.object_index_infos(&c.store, sobj)) != 0 {
				return .False
			}
		}
		return .True
	}

	// Weak-type detection (target has >=1 optional props, 0 required props, 0 call/construct/index sigs).
	// Decoupled from `check_excess`: runs on Assignable, Subtype, and Strict_Subtype — including for
	// primitive sources via their apparent boxed interfaces (e.g. `'utf8'` must NOT match
	// `{ encoding?: null }`, matching `tsgo` `relater.go:2708-2713`), while primitives without a
	// boxed lib interface (falling back to `TYPE_EMPTY_OBJECT`) remain exempt via 0-prop check.
	// Skipped ONLY when checking individual constituents of an intersection target
	// (`in_target_intersection == true`), where intersection-level weak-type detection runs instead.
	if !in_target_intersection && kind != .Comparable && kind != .Identity && _is_weak_object_type(&c.store, tobj) {
		if _has_non_exempt_props_for_weak_check(c, source, sobj) &&
			!_has_common_properties(&c.store, sobj, tobj) &&
			(!is_global_this_type(c, source) || !_global_this_has_common_property(c, tobj)) {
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

	// Push active coinductive pair onto stack.
	is_root := _is_relater_root(&c.relater)
	_relater_push_pair(c, source, target)
	defer _relater_pop_pair(c)

	result := _relate_object_members(c, source, target, kind, check_excess, s_owner, s_lazy, t_owner, t_lazy, source_is_primitive)

	// For Identity, require symmetry in member count/direction.
	if kind == .Identity && result != .False {
		rev := _relate_object_members(c, target, source, .Identity, false, t_owner, t_lazy, s_owner, s_lazy, false)
		result = ct.ternary_and(result, rev)
	}

	// Record / promote in 8-byte bit-packed relation cache (never cache while any object
	// is mid-resolution, or if depth/budget limits fired during this relation check).
	if result == .Maybe {
		if is_root {
			// Depth-0 promotion: all coinductive assumptions held (skip permanent cache on unreliable cutoffs).
			_promote_maybe_keys_at_root(c, cache, source, target, state, kind, hits_before)
			return .True
		}
		_, _ = append(&c.relater.maybe_keys, Relater_Key{source = source, target = target, state = state, kind = kind})
		return .Maybe
	}

	if is_root {
		clear(&c.relater.maybe_keys)
		c.relater.had_unreliable_cutoff = false
	}
	if _can_cache_relation(c, hits_before) {
		res_flag := u8(ct.Relation_Result.Succeeded) if result == .True else u8(ct.Relation_Result.Failed)
		_ = ct.relation_cache_put(cache, source, target, res_flag, state)
	}
	return result
}

@(private = "package", require_results)
_obj_shape_owner :: proc(c: ^Checker, id: ct.Type_Id) -> (owner: ct.Type_Id, is_lazy: bool) {
	h := ct.store_header(&c.store, id)
	if h != nil && (.Reference in h.object_flags) && (.Members_Resolved not_in h.object_flags) {
		if obj := ct.store_object(&c.store, id); obj != nil && obj.target != ct.TYPE_NONE {
			t_decl := obj.target
			ensure_object_members_resolved(c, t_decl)
			return t_decl, true
		}
	}
	ensure_object_members_resolved(c, id)
	return id, false
}

@(private = "file", require_results)
_relate_object_members :: proc(
	c: ^Checker,
	source, target: ct.Type_Id,
	kind: Relation_Kind,
	check_excess: bool,
	s_owner_in: ct.Type_Id,
	s_lazy_in: bool,
	t_owner_in: ct.Type_Id,
	t_lazy_in: bool,
	source_is_primitive: bool = false,
) -> ct.Ternary {
	// NOTE: Re-fetch pointers via store_object after any recursive call because `c.store.objects` may grow!
	result := ct.Ternary.True
	s_owner := s_owner_in
	s_lazy := s_lazy_in
	t_owner := t_owner_in
	t_lazy := t_lazy_in

	// 1. Properties: every property on target must be satisfied by source.
	// When an object has 4+ properties, check non-method data properties in pass 0 BEFORE
	// callable methods in pass 1 so mismatches on `def`/`type`/`in`/`out` fail fast without
	// expanding fluent self-returning wrapper methods first!
	s_obj_init := ct.store_object(&c.store, s_owner)
	t_obj_init := ct.store_object(&c.store, t_owner)
	if c.relater.probe_inst_limit > 0 &&
		(_probe_budget_exceeded(c) ||
			(t_obj_init != nil &&
				(len(ct.object_call_sigs(&c.store, t_obj_init)) > 8 ||
					len(ct.object_construct_sigs(&c.store, t_obj_init)) > 8))) {
		c.variance_cache.active_reliability |= u8(ct.Relation_Result.Reports_Unmeasurable)
		c.relater.had_unreliable_cutoff = true
		return .Maybe
	}
	s_this_t := s_obj_init.this_type if s_obj_init != nil else ct.TYPE_NONE
	s_may_have_this := !s_lazy && s_obj_init != nil && (.Reference not_in ct.store_object_flags(&c.store, source)) &&
		(s_this_t != ct.TYPE_NONE || len(ct.object_base_types(&c.store, s_obj_init)) > 0)
	t_may_have_this := !t_lazy && t_obj_init != nil && (.Reference not_in ct.store_object_flags(&c.store, target)) &&
		(t_obj_init.this_type != ct.TYPE_NONE || len(ct.object_base_types(&c.store, t_obj_init)) > 0)
	s_this_mapper := ct.MAPPER_ID_NONE
	t_this_mapper := ct.MAPPER_ID_NONE
	s_this_mapper_checked := false
	t_this_mapper_checked := false

	t_prop_count := len(ct.object_props(&c.store, t_obj_init))
	t_is_global_obj_checked := false
	t_is_global_obj := false
	num_passes := 2 if t_prop_count >= 4 else 1
	has_methods := false
	for pass in 0 ..< num_passes {
	if pass == 1 && !has_methods {
		break
	}
	for i in 0 ..< t_prop_count {
		if _relater_should_abort(c) {
			c.relater.had_unreliable_cutoff = true
			return .Maybe
		}
		if _probe_budget_exceeded(c) {
			c.variance_cache.active_reliability |= u8(ct.Relation_Result.Reports_Unmeasurable)
			c.relater.had_unreliable_cutoff = true
			return .Maybe
		}
		tp_shape := ct.object_props(&c.store, ct.store_object(&c.store, t_owner))[i]
		if num_passes == 2 {
			is_m := .Method in tp_shape.flags
			if pass == 0 {
				if is_m {
					has_methods = true
					continue
				}
			} else if !is_m {
				continue
			}
		}
		sobj_shape := ct.store_object(&c.store, s_owner)
		sp_shape_ptr, found := ct.object_find_prop(&c.store, sobj_shape, tp_shape.name)
		sp_shape: ct.Prop_Info
		if found {
			sp_shape = sp_shape_ptr^
		} else if is_global_this_type(c, s_owner) {
			if gp, gok := lookup_global_this_property(c, tp_shape.name); gok {
				sp_shape = gp
				found = true
			}
		}

		if !found {
			if .Optional in tp_shape.flags {
				continue
			}
			// ES `#private` field inherited by a derived class: every subclass instance possesses
			// the base class's private brand slot automatically.
			if (.Private in tp_shape.flags) && _is_es_private_brand_inherited(c, source, tp_shape) {
				continue
			}
			// Apparent `Function` / `Object` prototype member fallback (matching `get_property_of_type`):
			// every non-nullish object/callable/primitive structurally inherits `Object` (and `Function`)
			// prototype members unless shadowed by an incompatible own property (already checked above).
			// Note: per `tsgo` `relater.go:978-988`, a source string index signature does NOT satisfy
			// missing required named properties on `target`.
			if (.Private not_in tp_shape.flags) && (.Protected not_in tp_shape.flags) && kind != .Identity {
				if !t_is_global_obj_checked {
					t_is_global_obj_checked = true
					t_is_global_obj = _is_global_object_type(c, t_owner)
				}
				if t_is_global_obj {
					continue
				}
				if proto_prop, has_proto := _lookup_apparent_proto_prop(c, s_owner, sobj_shape, tp_shape.name); has_proto {
					if (.Optional in proto_prop.flags) && (.Optional not_in tp_shape.flags) {
						if c.relater.report_errors {
							_record_prop_mismatch(c, proto_prop.type_id, tp_shape.type_id, tp_shape.name, false, false)
						}
						return .False
					}
					tp_full := tp_shape
					if t_lazy {
						if inst_tp, ok := get_instantiated_property_of_ref(c, target, tp_shape.name); ok {
							tp_full = inst_tp
						}
					}
					t_prop_t := tp_full.type_id
					if t_may_have_this && t_prop_t >= ct.TYPE_FIRST_DYNAMIC {
						t_prop_t = _relater_instantiate_this_in_type(c, t_prop_t, target, &t_this_mapper, &t_this_mapper_checked)
					}
					if (.Optional in tp_full.flags) && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
						t_prop_t, _ = ct.make_union2(&c.store, t_prop_t, ct.TYPE_UNDEFINED)
					}
					s_prop_t := proto_prop.type_id
					if (.Optional in proto_prop.flags) && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
						s_prop_t, _ = ct.make_union2(&c.store, s_prop_t, ct.TYPE_UNDEFINED)
					}
					_push_mismatch_prop(c, tp_full.name)
					r := _relate_types(c, s_prop_t, t_prop_t, kind, false)
					_pop_mismatch_prop(c)
					if r == .False {
						if c.relater.report_errors {
							_record_prop_mismatch(c, s_prop_t, t_prop_t, tp_full.name, false, false)
						}
						return .False
					}
					result = ct.ternary_and(result, r)
					continue
				}
			}
			if c.relater.report_errors {
				_record_prop_mismatch(c, source, target, tp_shape.name, true, false)
			}
			return .False
		}

		// Nominal origin check for private/protected members (zero instantiation needed!).
		if (.Private in tp_shape.flags) || (.Protected in tp_shape.flags) {
			// ES `#private` fields are lexically scoped per class: if a subclass declares its own
			// `#foo` (different symbol from `tp.symbol`), the subclass STILL inherits the base
			// class's separate `#foo` slot unchanged (e.g. `Kysely.#props` vs `QueryCreator.#props`).
			if (.Private in tp_shape.flags) && sp_shape.symbol != tp_shape.symbol && _is_es_private_brand_inherited(c, source, tp_shape) {
				continue
			}
			if !_is_nominal_member_compatible(c, sp_shape, tp_shape) {
				if c.relater.report_errors {
					_record_prop_mismatch(c, source, target, tp_shape.name, false, true)
				}
				return .False
			}
		}

		// Optional source property cannot satisfy required target property (zero instantiation needed!),
		// except under `.Comparable` (matching tsgo `propertyRelatedTo` `skipOptional`).
		if kind != .Comparable && (.Optional in sp_shape.flags) && (.Optional not_in tp_shape.flags) {
			if c.relater.report_errors {
				_record_prop_mismatch(c, sp_shape.type_id, tp_shape.type_id, tp_shape.name, false, false)
			}
			return .False
		}

		// Lazily instantiate ONLY this property on `source` / `target` if either is an unmaterialized Type_Reference!
		sp_info := sp_shape
		if s_lazy {
			if inst_sp, ok := get_instantiated_property_of_ref(c, source, tp_shape.name); ok {
				sp_info = inst_sp
			}
		}
		tp := tp_shape
		if t_lazy {
			if inst_tp, ok := get_instantiated_property_of_ref(c, target, tp_shape.name); ok {
				tp = inst_tp
			}
		}

		// Compute effective property types (respecting polymorphic `this` and exactOptionalPropertyTypes).
		s_prop_t := sp_info.type_id
		t_prop_t := tp.type_id
		if t_may_have_this && t_prop_t >= ct.TYPE_FIRST_DYNAMIC {
			t_prop_t = _relater_instantiate_this_in_type(c, t_prop_t, target, &t_this_mapper, &t_this_mapper_checked)
		}
		if s_may_have_this && s_prop_t >= ct.TYPE_FIRST_DYNAMIC {
			if t_may_have_this || s_this_t == ct.TYPE_NONE || !_type_mentions_this_type(c, t_prop_t, s_this_t, 0) {
				s_prop_t = _relater_instantiate_this_in_type(c, s_prop_t, source, &s_this_mapper, &s_this_mapper_checked)
			}
		}
		if (.Optional in tp.flags) && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
			t_prop_t, _ = ct.make_union2(&c.store, t_prop_t, ct.TYPE_UNDEFINED)
		}
		if (.Optional in sp_info.flags) && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
			s_prop_t, _ = ct.make_union2(&c.store, s_prop_t, ct.TYPE_UNDEFINED)
		}

		_push_mismatch_prop(c, tp.name)
		r := _relate_types(c, s_prop_t, t_prop_t, kind, check_excess)
		_pop_mismatch_prop(c)
		if r == .False {
			if c.relater.report_errors {
				_record_prop_mismatch(c, s_prop_t, t_prop_t, tp.name, false, false)
			}
			return .False
		}
		result = ct.ternary_and(result, r)
	}
	}

	// 2. Index signatures on target (lazily instantiate individual indexers & matching properties
	//    on demand instead of eagerly materializing all sibling methods of `Type_Reference`s!).
	s_ref_mapper := ct.MAPPER_ID_NONE
	t_ref_mapper := ct.MAPPER_ID_NONE

	t_idx_count := len(ct.object_index_infos(&c.store, ct.store_object(&c.store, t_owner)))
	if t_idx_count > 0 {
		seen_t_idx_keys: [4]ct.Type_Id = ---
		seen_t_idx_n := 0
		for i in 0 ..< t_idx_count {
			if _relater_should_abort(c) {
				c.relater.had_unreliable_cutoff = true
				return .Maybe
			}
			t_idx := ct.object_index_infos(&c.store, ct.store_object(&c.store, t_owner))[i]
			if t_lazy {
				if t_ref_mapper == ct.MAPPER_ID_NONE {
					t_ref_mapper = _build_base_ref_mapper(c, target, t_owner)
				}
				if t_ref_mapper != ct.MAPPER_ID_NONE {
					t_idx.key_type = instantiate_type(c, t_idx.key_type, t_ref_mapper)
					t_idx.value_type = instantiate_type(c, t_idx.value_type, t_ref_mapper)
				}
				dup_t_key := false
				for k in 0 ..< seen_t_idx_n {
					if seen_t_idx_keys[k] == t_idx.key_type {
						dup_t_key = true
						break
					}
				}
				if dup_t_key {
					continue
				}
				if seen_t_idx_n < len(seen_t_idx_keys) {
					seen_t_idx_keys[seen_t_idx_n] = t_idx.key_type
					seen_t_idx_n += 1
				}
			}

			// Check source's own index signatures if present (lazily instantiated from `s_owner`).
			// Match TS `getApplicableIndexInfo`: prefer an exact `s_idx.key_type == t_idx.key_type`
			// match and only fall back to `s_idx.key_type == string` for `number`/template-literal
			// target keys when `source` has NO exact matching index signature.
			has_matching_src_idx := false
			has_fallback_str_idx := false
			fallback_str_val := ct.TYPE_NONE
			s_idx_count := len(ct.object_index_infos(&c.store, ct.store_object(&c.store, s_owner)))
			seen_s_idx_keys: [4]ct.Type_Id = ---
			seen_s_idx_n := 0
			for j in 0 ..< s_idx_count {
				s_idx := ct.object_index_infos(&c.store, ct.store_object(&c.store, s_owner))[j]
				if s_lazy {
					if s_ref_mapper == ct.MAPPER_ID_NONE {
						s_ref_mapper = _build_base_ref_mapper(c, source, s_owner)
					}
					if s_ref_mapper != ct.MAPPER_ID_NONE {
						s_idx.key_type = instantiate_type(c, s_idx.key_type, s_ref_mapper)
						s_idx.value_type = instantiate_type(c, s_idx.value_type, s_ref_mapper)
					}
					dup_s_key := false
					for k in 0 ..< seen_s_idx_n {
						if seen_s_idx_keys[k] == s_idx.key_type {
							dup_s_key = true
							break
						}
					}
					if dup_s_key {
						continue
					}
					if seen_s_idx_n < len(seen_s_idx_keys) {
						seen_s_idx_keys[seen_s_idx_n] = s_idx.key_type
						seen_s_idx_n += 1
					}
				}
				if s_idx.key_type == t_idx.key_type {
					has_matching_src_idx = true
					r := _relate_types(c, s_idx.value_type, t_idx.value_type, kind, false)
					if r == .False {
						return .False
					}
					result = ct.ternary_and(result, r)
				} else if !has_matching_src_idx && s_idx.key_type == ct.TYPE_STRING &&
					(t_idx.key_type == ct.TYPE_NUMBER || ct.store_kind(&c.store, t_idx.key_type) == .Template_Literal) {
					has_fallback_str_idx = true
					fallback_str_val = s_idx.value_type
				}
			}
			if !has_matching_src_idx && has_fallback_str_idx {
				has_matching_src_idx = true
				r := _relate_types(c, fallback_str_val, t_idx.value_type, kind, false)
				if r == .False {
					return .False
				}
				result = ct.ternary_and(result, r)
			}

			// For anonymous / object-literal / type-alias sources WITHOUT call or construct signatures
			// (or when target index value is `any`, e.g. `Record<string, any>`), verify every property
			// whose key matches `t_idx.key_type`.
			// Note: in TS (`tsgo` `indexSignaturesRelatedTo`), primitives are NEVER implicitly indexable
			// against string/symbol index signatures (even when `t_idx.value_type == any`), and interfaces /
			// callable objects do not have implicit index signatures for stricter value types.
			sobj_now := ct.store_object(&c.store, s_owner)
			s_obj_flags := ct.store_object_flags(&c.store, source)
			has_sigs := len(ct.object_call_sigs(&c.store, sobj_now)) > 0 || len(ct.object_construct_sigs(&c.store, sobj_now)) > 0
			is_implicit_indexable := !source_is_primitive && (((!has_sigs) && ((.Anonymous in s_obj_flags) || (.Object_Literal in s_obj_flags))) || t_idx.value_type == ct.TYPE_ANY)
			if !has_matching_src_idx && !is_implicit_indexable {
				return .False
			}

			// Fast skip: every property value is assignable/subtype/comparable to `any` (zero property materialization!).
			if t_idx.value_type == ct.TYPE_ANY && kind != .Identity {
				continue
			}

			t_idx_flags := ct.store_flags(&c.store, t_idx.key_type)
			s_prop_count := len(ct.object_props(&c.store, ct.store_object(&c.store, s_owner)))
			for j in 0 ..< s_prop_count {
				if _relater_should_abort(c) {
					c.relater.had_unreliable_cutoff = true
					return .Maybe
				}
				sp_shape := ct.object_props(&c.store, ct.store_object(&c.store, s_owner))[j]
				prop_str := atom_str(c, sp_shape.name)
				is_sym_prop := _is_unique_symbol_key_str(prop_str)
				if (.ES_Symbol in t_idx_flags) || (.Unique_ES_Symbol in t_idx_flags) {
					if !is_sym_prop {
						continue
					}
				} else {
					if is_sym_prop {
						continue
					}
					if t_idx.key_type != ct.TYPE_STRING {
						if !_match_pattern_index_key(c, t_idx.key_type, prop_str, 0) {
							continue
						}
					}
				}
				sp_info := sp_shape
				if s_lazy {
					if inst_sp, ok := get_instantiated_property_of_ref(c, source, sp_shape.name); ok {
						sp_info = inst_sp
					}
				}
				prop_val_t := sp_info.type_id
				if (.Optional in sp_info.flags) && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
					prop_val_t, _ = ct.make_union2(&c.store, prop_val_t, ct.TYPE_UNDEFINED)
				}
				r := _relate_types(c, prop_val_t, t_idx.value_type, kind, check_excess)
				if r == .False {
					if c.relater.report_errors && !c.relater.mismatch.has_mismatch {
						c.relater.mismatch = Mismatch_Info{
							has_mismatch = true,
							source       = prop_val_t,
							target       = t_idx.value_type,
							prop_name    = sp_info.name,
						}
					}
					return .False
				}
				result = ct.ternary_and(result, r)
			}
		}
	}

	// 3. Call signatures: every target call signature must be matched by at least one source call signature
	//    (lazily instantiated on demand from `t_owner`/`s_owner`, failing fast on first mismatch!).
	t_call_count := len(ct.object_call_sigs(&c.store, ct.store_object(&c.store, t_owner)))
	if t_call_count > 0 {
		s_call_count := len(ct.object_call_sigs(&c.store, ct.store_object(&c.store, s_owner)))
		if s_call_count == 0 {
			return .False
		}
		s_inst_stack: [16]ct.Sig_Id = ---
		s_inst_sigs: []ct.Sig_Id
		s_inst_heap := false
		if s_lazy && s_call_count > 1 {
			s_inst_sigs, s_inst_heap = _stack_or_heap_alloc(ct.Sig_Id, s_inst_stack[:], s_call_count, c.heap_alloc)
			for k in 0 ..< len(s_inst_sigs) {
				s_inst_sigs[k] = ct.SIG_ID_NONE
			}
		}
		defer if s_inst_heap {
			delete(s_inst_sigs, c.heap_alloc)
		}

		same_call_owner := s_owner == t_owner && s_call_count == t_call_count && s_call_count > 1 && kind != .Identity
		call_erase := (kind == .Comparable) if (s_call_count == 1 && t_call_count == 1) else (kind != .Identity)
		for i in 0 ..< t_call_count {
			if _relater_should_abort(c) {
				c.relater.had_unreliable_cutoff = true
				return .Maybe
			}
			if _probe_budget_exceeded(c) {
				c.variance_cache.active_reliability |= u8(ct.Relation_Result.Reports_Unmeasurable)
				c.relater.had_unreliable_cutoff = true
				return .Maybe
			}
			raw_tsig := ct.object_call_sigs(&c.store, ct.store_object(&c.store, t_owner))[i]

			// Exact `tsgo` O(N) pairwise fast path (`relater.go:4506-4518`):
			// - When either side is an unmaterialized generic Type_Reference (`s_lazy || t_lazy`) and the
			//   raw signature is generic, erase the raw signature's own type params ONCE globally BEFORE
			//   applying `s_ref_mapper`/`t_ref_mapper` (eliminating 214x33 type-param cloning &
			//   `MergePath`/`ToSchema` instantiation explosion on Hono's `HandlerInterface`!).
			// - Otherwise try symbolic comparison FIRST (`erase = false`) and fall back to `erase = true`
			//   only if symbolic fails on a generic signature.
			if same_call_owner {
				raw_ssig := ct.object_call_sigs(&c.store, ct.store_object(&c.store, s_owner))[i]
				if (s_lazy || t_lazy) && _raw_sig_has_type_params(&c.store, raw_ssig) {
					if s_lazy && s_ref_mapper == ct.MAPPER_ID_NONE {
						s_ref_mapper = _build_base_ref_mapper(c, source, s_owner)
					}
					if t_lazy && t_ref_mapper == ct.MAPPER_ID_NONE {
						t_ref_mapper = _build_base_ref_mapper(c, target, t_owner)
					}
					s_in := raw_ssig
					if !s_lazy && s_may_have_this {
						s_in = _relater_instantiate_this_in_sig(c, s_in, source, &s_this_mapper, &s_this_mapper_checked)
					}
					t_in := raw_tsig
					if !t_lazy && t_may_have_this {
						t_in = _relater_instantiate_this_in_sig(c, t_in, target, &t_this_mapper, &t_this_mapper_checked)
					}
					r := _relate_erased_ref_signatures(
						c,
						s_in,
						s_ref_mapper if s_lazy else ct.MAPPER_ID_NONE,
						t_in,
						t_ref_mapper if t_lazy else ct.MAPPER_ID_NONE,
						kind,
					)
					if r == .False {
						return .False
					}
					result = ct.ternary_and(result, r)
					continue
				}
				tsig_id := raw_tsig
				if t_lazy {
					tsig_id = _instantiate_ref_sig(c, target, t_owner, tsig_id, false, &t_ref_mapper)
				} else if t_may_have_this {
					tsig_id = _relater_instantiate_this_in_sig(c, tsig_id, target, &t_this_mapper, &t_this_mapper_checked)
				}
				ssig_id := raw_ssig
				if s_lazy {
					ssig_id = _instantiate_ref_sig(c, source, s_owner, ssig_id, false, &s_ref_mapper)
				} else if s_may_have_this {
					ssig_id = _relater_instantiate_this_in_sig(c, ssig_id, source, &s_this_mapper, &s_this_mapper_checked)
				}
				saved_maybe := len(c.relater.maybe_keys)
				saved_unreliable := c.relater.had_unreliable_cutoff
				r := _relate_signatures(c, ssig_id, tsig_id, kind, erase = false)
				if r == .False {
					ssig_chk := ct.store_signature(&c.store, ssig_id)
					tsig_chk := ct.store_signature(&c.store, tsig_id)
					if (ssig_chk != nil && len(ssig_chk.type_params) > 0) ||
						(tsig_chk != nil && len(tsig_chk.type_params) > 0) {
						if len(c.relater.maybe_keys) > saved_maybe {
							resize(&c.relater.maybe_keys, saved_maybe)
						}
						c.relater.had_unreliable_cutoff = saved_unreliable
						r = _relate_signatures(c, ssig_id, tsig_id, kind, erase = true)
					}
				}
				if r == .False {
					return .False
				}
				result = ct.ternary_and(result, r)
				continue
			}

			// Fast erased-ref path for overloaded cross-owner lazy references (`call_erase && (s_lazy || t_lazy)`):
			// avoids eagerly instantiating/cloning generic signature type params on rejected overloads!
			if call_erase && (s_lazy || t_lazy) {
				if t_lazy && t_ref_mapper == ct.MAPPER_ID_NONE {
					t_ref_mapper = _build_base_ref_mapper(c, target, t_owner)
				}
				if s_lazy && s_ref_mapper == ct.MAPPER_ID_NONE {
					s_ref_mapper = _build_base_ref_mapper(c, source, s_owner)
				}
				t_in := raw_tsig
				if !t_lazy && t_may_have_this {
					t_in = _relater_instantiate_this_in_sig(c, t_in, target, &t_this_mapper, &t_this_mapper_checked)
				}
				t_raw_ptr := ct.store_signature(&c.store, t_in)
				t_fixed_arity := len(t_raw_ptr.params) if (t_raw_ptr != nil && !t_raw_ptr.has_rest) else -1

				loop_maybe_start := len(c.relater.maybe_keys)
				loop_unreliable_start := c.relater.had_unreliable_cutoff
				matched := ct.Ternary.False
				for j in 0 ..< s_call_count {
					if _relater_should_abort(c) {
						c.relater.had_unreliable_cutoff = true
						return .Maybe
					}
					raw_ssig := ct.object_call_sigs(&c.store, ct.store_object(&c.store, s_owner))[j]
					if t_fixed_arity >= 0 && _raw_sig_exceeds_fixed_arity(&c.store, raw_ssig, t_fixed_arity) {
						continue
					}
					saved_maybe := len(c.relater.maybe_keys)
					saved_unreliable := c.relater.had_unreliable_cutoff
					s_in := raw_ssig
					if !s_lazy && s_may_have_this {
						s_in = _relater_instantiate_this_in_sig(c, s_in, source, &s_this_mapper, &s_this_mapper_checked)
					}
					r := _relate_erased_ref_signatures(
						c,
						s_in,
						s_ref_mapper if s_lazy else ct.MAPPER_ID_NONE,
						t_in,
						t_ref_mapper if t_lazy else ct.MAPPER_ID_NONE,
						kind,
					)
					if r == .True {
						if len(c.relater.maybe_keys) > loop_maybe_start {
							resize(&c.relater.maybe_keys, loop_maybe_start)
						}
						c.relater.had_unreliable_cutoff = loop_unreliable_start
						matched = .True
						break
					}
					if r == .False {
						if len(c.relater.maybe_keys) > saved_maybe {
							resize(&c.relater.maybe_keys, saved_maybe)
						}
						c.relater.had_unreliable_cutoff = saved_unreliable
					}
					matched = ct.ternary_or(matched, r)
				}
				if matched == .False {
					return .False
				}
				result = ct.ternary_and(result, matched)
				continue
			}

			tsig_id := raw_tsig
			if t_lazy {
				tsig_id = _instantiate_ref_sig(c, target, t_owner, tsig_id, false, &t_ref_mapper)
			} else if t_may_have_this {
				tsig_id = _relater_instantiate_this_in_sig(c, tsig_id, target, &t_this_mapper, &t_this_mapper_checked)
			}

			tsig_ptr := ct.store_signature(&c.store, tsig_id)
			t_fixed_arity := len(tsig_ptr.params) if (tsig_ptr != nil && !tsig_ptr.has_rest) else -1

			loop_maybe_start := len(c.relater.maybe_keys)
			loop_unreliable_start := c.relater.had_unreliable_cutoff
			matched := ct.Ternary.False
			for j in 0 ..< s_call_count {
				if _relater_should_abort(c) {
					c.relater.had_unreliable_cutoff = true
					return .Maybe
				}
				if s_lazy && t_fixed_arity >= 0 && (j >= len(s_inst_sigs) || s_inst_sigs[j] == ct.SIG_ID_NONE) {
					raw_ssig := ct.object_call_sigs(&c.store, ct.store_object(&c.store, s_owner))[j]
					if _raw_sig_exceeds_fixed_arity(&c.store, raw_ssig, t_fixed_arity) {
						continue
					}
				}
				saved_maybe := len(c.relater.maybe_keys)
				saved_unreliable := c.relater.had_unreliable_cutoff
				ssig_id: ct.Sig_Id
				if s_lazy {
					if j < len(s_inst_sigs) && s_inst_sigs[j] != ct.SIG_ID_NONE {
						ssig_id = s_inst_sigs[j]
					} else {
						raw_ssig := ct.object_call_sigs(&c.store, ct.store_object(&c.store, s_owner))[j]
						ssig_id = _instantiate_ref_sig(c, source, s_owner, raw_ssig, false, &s_ref_mapper)
						if j < len(s_inst_sigs) {
							s_inst_sigs[j] = ssig_id
						}
					}
				} else {
					ssig_id = ct.object_call_sigs(&c.store, ct.store_object(&c.store, s_owner))[j]
					if s_may_have_this {
						ssig_id = _relater_instantiate_this_in_sig(c, ssig_id, source, &s_this_mapper, &s_this_mapper_checked)
					}
				}
				r := _relate_signatures(c, ssig_id, tsig_id, kind, erase = call_erase)
				if r == .True {
					if len(c.relater.maybe_keys) > loop_maybe_start {
						resize(&c.relater.maybe_keys, loop_maybe_start)
					}
					c.relater.had_unreliable_cutoff = loop_unreliable_start
					matched = .True
					break
				}
				if r == .False {
					if len(c.relater.maybe_keys) > saved_maybe {
						resize(&c.relater.maybe_keys, saved_maybe)
					}
					c.relater.had_unreliable_cutoff = saved_unreliable
				}
				matched = ct.ternary_or(matched, r)
			}
			if matched == .False {
				return .False
			}
			result = ct.ternary_and(result, matched)
		}
	}

	// 4. Construct signatures: every target construct signature must be matched by at least one source construct sig.
	t_ctor_count := len(ct.object_construct_sigs(&c.store, ct.store_object(&c.store, t_owner)))
	if t_ctor_count > 0 {
		s_ctor_count := len(ct.object_construct_sigs(&c.store, ct.store_object(&c.store, s_owner)))
		if s_ctor_count == 0 {
			return .False
		}
		s_ctor_stack: [16]ct.Sig_Id = ---
		s_inst_ctors: []ct.Sig_Id
		s_ctor_heap := false
		if s_lazy && s_ctor_count > 1 {
			s_inst_ctors, s_ctor_heap = _stack_or_heap_alloc(ct.Sig_Id, s_ctor_stack[:], s_ctor_count, c.heap_alloc)
			for k in 0 ..< len(s_inst_ctors) {
				s_inst_ctors[k] = ct.SIG_ID_NONE
			}
		}
		defer if s_ctor_heap {
			delete(s_inst_ctors, c.heap_alloc)
		}

		same_ctor_owner := s_owner == t_owner && s_ctor_count == t_ctor_count && s_ctor_count > 1 && kind != .Identity
		ctor_erase := (kind == .Comparable) if (s_ctor_count == 1 && t_ctor_count == 1) else (kind != .Identity)
		for i in 0 ..< t_ctor_count {
			if _relater_should_abort(c) {
				c.relater.had_unreliable_cutoff = true
				return .Maybe
			}
			if _probe_budget_exceeded(c) {
				c.variance_cache.active_reliability |= u8(ct.Relation_Result.Reports_Unmeasurable)
				c.relater.had_unreliable_cutoff = true
				return .Maybe
			}
			tsig_id := ct.object_construct_sigs(&c.store, ct.store_object(&c.store, t_owner))[i]
			if t_lazy {
				tsig_id = _instantiate_ref_sig(c, target, t_owner, tsig_id, true, &t_ref_mapper)
			} else if t_may_have_this {
				tsig_id = _relater_instantiate_this_in_sig(c, tsig_id, target, &t_this_mapper, &t_this_mapper_checked)
			}

			if same_ctor_owner {
				ssig_id: ct.Sig_Id
				if s_lazy {
					raw_ssig := ct.object_construct_sigs(&c.store, ct.store_object(&c.store, s_owner))[i]
					ssig_id = _instantiate_ref_sig(c, source, s_owner, raw_ssig, true, &s_ref_mapper)
				} else {
					ssig_id = ct.object_construct_sigs(&c.store, ct.store_object(&c.store, s_owner))[i]
					if s_may_have_this {
						ssig_id = _relater_instantiate_this_in_sig(c, ssig_id, source, &s_this_mapper, &s_this_mapper_checked)
					}
				}
				if kind != .Comparable && !_ctor_visibilities_compatible(c, ssig_id, tsig_id) {
					return .False
				}
				saved_maybe := len(c.relater.maybe_keys)
				saved_unreliable := c.relater.had_unreliable_cutoff
				r := _relate_signatures(c, ssig_id, tsig_id, kind, erase = false)
				if r == .False {
					ssig_chk := ct.store_signature(&c.store, ssig_id)
					tsig_chk := ct.store_signature(&c.store, tsig_id)
					if (ssig_chk != nil && len(ssig_chk.type_params) > 0) ||
						(tsig_chk != nil && len(tsig_chk.type_params) > 0) {
						if len(c.relater.maybe_keys) > saved_maybe {
							resize(&c.relater.maybe_keys, saved_maybe)
						}
						c.relater.had_unreliable_cutoff = saved_unreliable
						r = _relate_signatures(c, ssig_id, tsig_id, kind, erase = true)
					}
				}
				if r == .False {
					return .False
				}
				result = ct.ternary_and(result, r)
				continue
			}

			loop_maybe_start := len(c.relater.maybe_keys)
			loop_unreliable_start := c.relater.had_unreliable_cutoff
			matched := ct.Ternary.False
			for j in 0 ..< s_ctor_count {
				if _relater_should_abort(c) {
					c.relater.had_unreliable_cutoff = true
					return .Maybe
				}
				saved_maybe := len(c.relater.maybe_keys)
				saved_unreliable := c.relater.had_unreliable_cutoff
				ssig_id: ct.Sig_Id
				if s_lazy {
					if j < len(s_inst_ctors) && s_inst_ctors[j] != ct.SIG_ID_NONE {
						ssig_id = s_inst_ctors[j]
					} else {
						raw_ssig := ct.object_construct_sigs(&c.store, ct.store_object(&c.store, s_owner))[j]
						ssig_id = _instantiate_ref_sig(c, source, s_owner, raw_ssig, true, &s_ref_mapper)
						if j < len(s_inst_ctors) {
							s_inst_ctors[j] = ssig_id
						}
					}
				} else {
					ssig_id = ct.object_construct_sigs(&c.store, ct.store_object(&c.store, s_owner))[j]
					if s_may_have_this {
						ssig_id = _relater_instantiate_this_in_sig(c, ssig_id, source, &s_this_mapper, &s_this_mapper_checked)
					}
				}
				if kind != .Comparable && !_ctor_visibilities_compatible(c, ssig_id, tsig_id) {
					continue
				}
				r := _relate_signatures(c, ssig_id, tsig_id, kind, erase = ctor_erase)
				if r == .True {
					if len(c.relater.maybe_keys) > loop_maybe_start {
						resize(&c.relater.maybe_keys, loop_maybe_start)
					}
					c.relater.had_unreliable_cutoff = loop_unreliable_start
					matched = .True
					break
				}
				if r == .False {
					if len(c.relater.maybe_keys) > saved_maybe {
						resize(&c.relater.maybe_keys, saved_maybe)
					}
					c.relater.had_unreliable_cutoff = saved_unreliable
				}
				matched = ct.ternary_or(matched, r)
			}
			if matched == .False {
				return .False
			}
			result = ct.ternary_and(result, matched)
		}
	}

	return result
}

// =============================================================================
// Signature Relation (Contravariant params / Method Bivariance / Void Return)
// =============================================================================

@(private = "package", require_results)
_relate_signatures :: proc(
	c: ^Checker,
	src_sig_id_in, tgt_sig_id_in: ct.Sig_Id,
	kind: Relation_Kind,
	erase: bool = false,
) -> ct.Ternary {
	src_sig_id := src_sig_id_in
	tgt_sig_id := tgt_sig_id_in
	if erase && kind != .Identity {
		ssig0 := ct.store_signature(&c.store, src_sig_id)
		tsig0 := ct.store_signature(&c.store, tgt_sig_id)
		if ssig0 == nil || tsig0 == nil {
			return .False
		}
		// Fast-reject incompatible abstract/arity BEFORE erasing any type parameters!
		if ssig0.is_abstract && !tsig0.is_abstract && kind != .Comparable {
			return .False
		}
		if !tsig0.has_rest && _raw_sig_exceeds_fixed_arity(&c.store, src_sig_id, len(tsig0.params)) {
			return .False
		}
		s_ep_id, s_has_tp := _get_erased_sig_params(c, src_sig_id)
		t_ep_id, t_has_tp := _get_erased_sig_params(c, tgt_sig_id)
		ssig_ep := ct.store_signature(&c.store, s_ep_id)
		tsig_ep := ct.store_signature(&c.store, t_ep_id)
		if ssig_ep == nil || tsig_ep == nil {
			return .False
		}
		s_ep := ssig_ep^
		t_ep := tsig_ep^
		param_res := _relate_instantiated_sig_params(c, &s_ep, &t_ep, kind)
		if param_res == .False {
			return .False
		}
		// Predicate check (only erase predicates if target actually expects one).
		if t_ep.predicate.kind != .None && kind != .Comparable {
			if s_ep.predicate.kind != t_ep.predicate.kind {
				return .False
			}
			if t_ep.predicate.type_id != ct.TYPE_NONE {
				if s_ep.predicate.type_id == ct.TYPE_NONE {
					return .False
				}
				s_pred_t := s_ep.predicate.type_id
				if s_has_tp {
					_, s_pred_t = _get_erased_sig_ret_and_pred(c, src_sig_id, s_ep.return_type, s_ep.predicate.type_id)
				}
				t_pred_t := t_ep.predicate.type_id
				if t_has_tp {
					_, t_pred_t = _get_erased_sig_ret_and_pred(c, tgt_sig_id, t_ep.return_type, t_ep.predicate.type_id)
				}
				pred_r := _relate_types(c, s_pred_t, t_pred_t, kind, false)
				if pred_r == .False {
					return .False
				}
				param_res = ct.ternary_and(param_res, pred_r)
			}
		}
		// Trivial return-type short-circuits BEFORE erasing return types!
		s_raw_ret := s_ep.return_type
		t_raw_ret := t_ep.return_type
		if t_raw_ret == ct.TYPE_VOID && kind == .Assignable {
			return param_res
		}
		if t_raw_ret == ct.TYPE_ANY || (t_raw_ret == ct.TYPE_UNKNOWN && kind != .Strict_Subtype) {
			return param_res
		}
		if s_raw_ret == ct.TYPE_NEVER {
			return param_res
		}
		if s_raw_ret == ct.TYPE_ANY && (kind == .Assignable || kind == .Comparable) && ct.store_kind(&c.store, t_raw_ret) == .Object {
			return param_res
		}
		s_ret := s_raw_ret
		if s_has_tp {
			s_ret, _ = _get_erased_sig_ret_and_pred(c, src_sig_id, s_raw_ret, s_ep.predicate.type_id)
		}
		t_ret := t_raw_ret
		if t_has_tp {
			t_ret, _ = _get_erased_sig_ret_and_pred(c, tgt_sig_id, t_raw_ret, t_ep.predicate.type_id)
		}
		if t_ret == ct.TYPE_VOID && kind == .Assignable {
			return param_res
		}
		ret_r := _relate_types(c, s_ret, t_ret, kind, false)
		if ret_r == .False {
			return .False
		}
		return ct.ternary_and(param_res, ret_r)
	}
	ssig := ct.store_signature(&c.store, src_sig_id)
	tsig := ct.store_signature(&c.store, tgt_sig_id)
	if ssig == nil || tsig == nil {
		return .False
	}

	// Copy signature headers by value because recursive relation calls may grow `c.store.signatures`.
	s := ssig^
	t := tsig^

	// Alpha-rename matching generic signature type parameters (`<K1>(x: K1)` vs `<K2>(x: K2)`)
	// when constraints are compatible, or instantiate generic source signature against target
	// (e.g. `<T extends {p:string}>(x: T[]) => void` vs `<S extends {p:string}[]>(x: S) => void`,
	// or `<T extends 1|2|3>(x: `${T}`) => NMap[T]` vs `<T extends 1|2|3|4>(x: `${T}`) => NMap[T]`).
	if kind == .Identity && len(s.type_params) != len(t.type_params) {
		return .False
	}
	if len(s.type_params) > 0 {
		same_tps := len(s.type_params) == len(t.type_params)
		if same_tps {
			for i in 0 ..< len(s.type_params) {
				if s.type_params[i] != t.type_params[i] {
					same_tps = false
					break
				}
			}
		}
		if !same_tps {
			if len(s.type_params) == len(t.type_params) {
				s_tp_stack: [8]ct.Type_Id = ---
				t_tp_stack: [8]ct.Type_Id = ---
				s_tps, s_heap := _stack_or_heap_copy(s.type_params, s_tp_stack[:], c.heap_alloc)
				t_tps, t_heap := _stack_or_heap_copy(t.type_params, t_tp_stack[:], c.heap_alloc)
				defer {
					if s_heap {
						delete(s_tps, c.heap_alloc)
					}
					if t_heap {
						delete(t_tps, c.heap_alloc)
					}
				}
				if len(s_tps) == len(t_tps) {
					mapper, m_err := ct.make_array_mapper(&c.store, s_tps, t_tps)
					if m_err == nil && mapper != ct.MAPPER_ID_NONE {
						// Verify constraint compatibility before accepting alpha-renaming!
						constraints_ok := true
						for i in 0 ..< len(s_tps) {
							s_con := get_type_param_constraint(c, s_tps[i])
							t_con := get_type_param_constraint(c, t_tps[i])
							if kind == .Identity {
								if (s_con == ct.TYPE_NONE) != (t_con == ct.TYPE_NONE) {
									constraints_ok = false
									break
								}
								if s_con != ct.TYPE_NONE {
									inst_s_con := instantiate_type(c, s_con, mapper)
									if !is_type_identical_to(c, inst_s_con, t_con) {
										constraints_ok = false
										break
									}
								}
							} else if s_con != ct.TYPE_NONE {
								if t_con == ct.TYPE_NONE {
									constraints_ok = false
									break
								}
								inst_s_con := instantiate_type(c, s_con, mapper)
								if !is_type_assignable_to(c, t_con, inst_s_con) &&
									!((s.is_method || t.is_method) && is_type_assignable_to(c, inst_s_con, t_con)) {
									constraints_ok = false
									break
								}
							}
						}
						if kind == .Identity && !constraints_ok {
							return .False
						}
						if constraints_ok {
							inst_s_id := instantiate_signature(c, src_sig_id, mapper, true)
							if inst_s := ct.store_signature(&c.store, inst_s_id); inst_s != nil {
								res_alpha := _relate_instantiated_signatures(c, inst_s^, t, kind)
								if res_alpha != .False || kind == .Identity {
									return res_alpha
								}
							}
						}
					}
				}
			}
			// General contextual signature instantiation (handles differing arity, differing
			// constraints, and structural parameter shapes like `T[]` vs `S extends U[]`).
			inst_s_id, inst_ok := instantiate_generic_sig_for_target(c, src_sig_id, &t, true, true)
			if !inst_ok {
				erased_id, erased_ok := _instantiate_erased_signature(c, src_sig_id)
				if !erased_ok {
					return .False
				}
				inst_s_id = erased_id
			}
			if inst_s := ct.store_signature(&c.store, inst_s_id); inst_s != nil {
				s = inst_s^
			} else {
				return .False
			}
		}
	}

	return _relate_instantiated_signatures(c, s, t, kind)
}

@(private = "file", require_results)
_relate_instantiated_sig_params :: proc(
	c: ^Checker,
	s, t: ^ct.Signature,
	kind: Relation_Kind,
) -> ct.Ternary {
	// Abstract constructor cannot be assigned to non-abstract constructor target.
	if s.is_abstract && !t.is_abstract && kind != .Comparable {
		return .False
	}

	// Source cannot require more parameters than target provides (unless target has an unbounded rest param,
	// or every extra trailing required source parameter accepts `void`, e.g. `(v: void | PromiseLike<void>) => void` <: `() => void`).
	if kind == .Identity && s.min_arg_count != t.min_arg_count {
		return .False
	}
	s_min, s_fixed_total, s_unbounded := _sig_effective_arity(c, s)
	_, t_fixed_total, t_unbounded := _sig_effective_arity(c, t)
	if !t_unbounded && s_min > t_fixed_total {
		return .False
	}

	// Determine parameter variance: contravariant under strictFunctionTypes for non-methods, bivariant for methods.
	contravariant := c.opts.strict_function_types && !s.is_method && !t.is_method && kind != .Comparable

	result := ct.Ternary.True

	// Compare `this` parameter if both specify one.
	if s.this_param != ct.TYPE_NONE && t.this_param != ct.TYPE_NONE {
		r := _relate_param_types(c, s.this_param, t.this_param, kind, contravariant)
		if r == .False {
			return .False
		}
		result = ct.ternary_and(result, r)
	}

	// Compare shared positional parameters (fewer params in source callback is allowed!).
	check_len := max(s_fixed_total, t_fixed_total)
	if !s_unbounded {
		check_len = min(check_len, s_fixed_total)
	}

	for i in 0 ..< check_len {
		sp_t, s_ok := _sig_param_type_at(c, s, i)
		tp_t, t_ok := _sig_param_type_at(c, t, i)
		if !s_ok || !t_ok {
			break
		}
		r := _relate_param_types(c, sp_t, tp_t, kind, contravariant)
		if r == .False {
			return .False
		}
		result = ct.ternary_and(result, r)
	}

	// Compare rest element types if both have unbounded rest params.
	if s_unbounded && t_unbounded && len(s.params) > 0 && len(t.params) > 0 {
		s_rest := _rest_param_elem_type(c, s.params[len(s.params) - 1].type_id)
		t_rest := _rest_param_elem_type(c, t.params[len(t.params) - 1].type_id)
		r := _relate_param_types(c, s_rest, t_rest, kind, contravariant)
		if r == .False {
			return .False
		}
		result = ct.ternary_and(result, r)
	}

	return result
}

@(private = "file", require_results)
_relate_instantiated_signatures :: proc(
	c: ^Checker,
	s_in, t_in: ct.Signature,
	kind: Relation_Kind,
) -> ct.Ternary {
	s := s_in
	t := t_in

	result := _relate_instantiated_sig_params(c, &s, &t, kind)
	if result == .False {
		return .False
	}

	// Type predicate check: a target expecting a type guard (`x is S`) cannot be satisfied by a plain `boolean` fn!
	if t.predicate.kind != .None && kind != .Comparable {
		if s.predicate.kind != t.predicate.kind {
			return .False
		}
		if t.predicate.type_id != ct.TYPE_NONE {
			if s.predicate.type_id == ct.TYPE_NONE {
				return .False
			}
			pred_r := _relate_types(c, s.predicate.type_id, t.predicate.type_id, kind, false)
			if pred_r == .False {
				return .False
			}
			result = ct.ternary_and(result, pred_r)
		}
	}

	// Return type check: `void` target return type accepts ANY source return type in Assignable!
	if t.return_type == ct.TYPE_VOID && kind == .Assignable {
		return result
	}
	ret_r := _relate_types(c, s.return_type, t.return_type, kind, false)
	if ret_r == .False {
		return .False
	}
	return ct.ternary_and(result, ret_r)
}

@(private = "package", require_results)
_sig_effective_arity :: proc(c: ^Checker, sig: ^ct.Signature) -> (min_args: int, max_fixed: int, unbounded: bool) {
	fixed := len(sig.params) - (1 if sig.has_rest else 0)
	min_args = int(sig.min_arg_count)
	max_fixed = fixed
	unbounded = false
	if sig.has_rest && len(sig.params) > 0 {
		rest_t := sig.params[len(sig.params) - 1].type_id
		rk := ct.store_kind(&c.store, rest_t)
		if rk == .Tuple {
			if tup := ct.store_tuple(&c.store, rest_t); tup != nil {
				min_args += int(tup.min_length)
				max_fixed += len(tup.elem_types)
				unbounded = (.Rest in tup.combined_flags) || (.Variadic in tup.combined_flags)
			} else {
				unbounded = true
			}
		} else if rk == .Union {
			if u := ct.store_union(&c.store, rest_t); u != nil && len(u.types) > 0 {
				all_tuples := true
				u_min := max(int)
				u_max := 0
				u_unbounded := false
				for m in u.types {
					if ct.store_kind(&c.store, m) == .Tuple {
						if tup := ct.store_tuple(&c.store, m); tup != nil {
							if int(tup.min_length) < u_min {
								u_min = int(tup.min_length)
							}
							if len(tup.elem_types) > u_max {
								u_max = len(tup.elem_types)
							}
							if (.Rest in tup.combined_flags) || (.Variadic in tup.combined_flags) {
								u_unbounded = true
							}
							continue
						}
					}
					all_tuples = false
					break
				}
				if all_tuples {
					min_args += u_min
					max_fixed += u_max
					unbounded = u_unbounded
				} else {
					unbounded = true
				}
			} else {
				unbounded = true
			}
		} else {
			unbounded = true
		}
	}
	// Exact `tsgo` `getMinArgumentCount` (`relater.go:1770-1775`): trailing required parameters whose
	// type includes `void` (e.g. `resolve: (value: void | PromiseLike<void>) => void`) are optional!
	for i := min_args - 1; i >= 0; i -= 1 {
		pt: ct.Type_Id
		if i < fixed {
			pt = sig.params[i].type_id
			if pt != ct.TYPE_VOID {
				pk := ct.store_kind(&c.store, pt)
				if pk != .Union && pk != .Type_Parameter && pk != .Conditional && pk != .Substitution {
					break
				}
			}
		} else {
			ok: bool
			pt, ok = _sig_param_type_at(c, sig, i)
			if !ok {
				break
			}
		}
		if !_type_includes_void(c, pt) {
			break
		}
		min_args = i
	}
	return min_args, max_fixed, unbounded
}

@(private = "file", require_results)
_relate_param_types :: proc(
	c: ^Checker,
	src_param, tgt_param: ct.Type_Id,
	kind: Relation_Kind,
	contravariant: bool,
) -> ct.Ternary {
	if kind == .Identity {
		return _relate_types(c, src_param, tgt_param, .Identity, false)
	}
	if contravariant {
		// In `.Subtype` (BCT / subtype reduction), a target signature parameter of `any`
		// accepts any non-`never` source parameter (so `(x: string) => string <: (x: any) => any`
		// while `(x: any) => any <: (x: string) => string` remains false via return type!).
		if kind == .Subtype && tgt_param == ct.TYPE_ANY && src_param != ct.TYPE_NEVER {
			return .True
		}
		return _relate_types(c, tgt_param, src_param, kind, false)
	}
	// Bivariant check: target -> source OR source -> target.
	saved_maybe := len(c.relater.maybe_keys)
	saved_unreliable := c.relater.had_unreliable_cutoff
	r1 := _relate_types(c, tgt_param, src_param, kind, false)
	if r1 != .False {
		return r1
	}
	if len(c.relater.maybe_keys) > saved_maybe {
		resize(&c.relater.maybe_keys, saved_maybe)
	}
	c.relater.had_unreliable_cutoff = saved_unreliable
	return _relate_types(c, src_param, tgt_param, kind, false)
}

@(private = "package", require_results)
_sig_param_type_at :: proc(c: ^Checker, sig: ^ct.Signature, idx: int) -> (ct.Type_Id, bool) {
	fixed := len(sig.params) - (1 if sig.has_rest else 0)
	if idx < fixed {
		p := sig.params[idx]
		t := p.type_id
		if p.is_optional && c.opts.strict_null_checks {
			t, _ = ct.make_union2(&c.store, t, ct.TYPE_UNDEFINED)
		}
		return t, true
	}
	if sig.has_rest && len(sig.params) > 0 {
		rest_t := sig.params[len(sig.params) - 1].type_id
		rk := ct.store_kind(&c.store, rest_t)
		if rk == .Tuple {
			el, _, ok := _tuple_elem_type_at_variadic(c, rest_t, idx - fixed)
			return el, ok
		}
		if rk == .Union {
			if u := ct.store_union(&c.store, rest_t); u != nil && len(u.types) > 0 {
				m_stack: [8]ct.Type_Id = ---
				members, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
				defer if m_heap {
					delete(members, c.heap_alloc)
				}
				elem_stack: [8]ct.Type_Id = ---
				elems, e_heap := _stack_or_heap_alloc(ct.Type_Id, elem_stack[:], len(members), c.heap_alloc)
				defer if e_heap {
					delete(elems, c.heap_alloc)
				}
				if len(elems) == len(members) {
					n_elems := 0
					all_structured := true
					for m in members {
						if ct.store_kind(&c.store, m) == .Tuple {
							if el, _, ok := _tuple_elem_type_at_variadic(c, m, idx - fixed); ok {
								elems[n_elems] = el
								n_elems += 1
							}
						} else if el, _, is_arr := get_array_element_type(c, m); is_arr {
							elems[n_elems] = el
							n_elems += 1
						} else {
							all_structured = false
							break
						}
					}
					if all_structured {
						if n_elems == 0 {
							return ct.TYPE_NONE, false
						}
						if n_elems == 1 {
							return elems[0], true
						}
						u_el, _ := ct.make_union(&c.store, elems[:n_elems])
						return u_el, true
					}
				}
			}
		}
		return _rest_param_elem_type(c, rest_t), true
	}
	return ct.TYPE_NONE, false
}

@(private = "package", require_results)
_rest_param_elem_type :: proc(c: ^Checker, rest_type: ct.Type_Id) -> ct.Type_Id {
	if elem, _, is_arr := get_array_element_type(c, rest_type); is_arr {
		return elem
	}
	if ct.store_kind(&c.store, rest_type) == .Tuple {
		if tup := ct.store_tuple(&c.store, rest_type); tup != nil && len(tup.elem_types) > 0 {
			// For unbounded rest tuples like `[number, ...string[]]`, return ONLY the trailing
			// rest/variadic element type (not fixed leading prefix elements!).
			for i := len(tup.elem_types) - 1; i >= 0; i -= 1 {
				ef := tup.elem_flags[i]
				if (.Rest in ef) || (.Variadic in ef) {
					return _unwrap_tuple_rest_elem(c, tup.elem_types[i], ef, true)
				}
			}
			return _tuple_element_union(c, rest_type)
		}
	}
	return ct.TYPE_ANY
}

// =============================================================================
// Tuple & Intersection Source Relations
// =============================================================================

@(private = "file", require_results)
_relate_tuples :: proc(
	c: ^Checker,
	source, target: ct.Type_Id,
	kind: Relation_Kind,
) -> ct.Ternary {
	st := ct.store_tuple(&c.store, source)
	tt := ct.store_tuple(&c.store, target)
	if st == nil || tt == nil {
		return .False
	}

	// Readonly tuple cannot be assigned to mutable tuple.
	if st.is_readonly && !tt.is_readonly && kind != .Comparable {
		return .False
	}
	if kind == .Identity && st.is_readonly != tt.is_readonly {
		return .False
	}

	// Relation cache lookup for tuples (breaks exponential re-traversal on recursive union-of-tuple DAGs).
	tup_cache := _cache_for_kind(c, kind)
	if cached := ct.relation_cache_get(tup_cache, source, target, 0); cached != 0 {
		if (cached & u8(ct.Relation_Result.Succeeded)) != 0 {
			return .True
		}
		if (cached & u8(ct.Relation_Result.Failed)) != 0 {
			return .False
		}
	}

	// Coinductive cycle guard for recursive tuple aliases (e.g. `type T = number | [T, T]`).
	if _is_active_relation_pair(&c.relater, source, target) {
		return .Maybe
	}
	hits_before := c.instantiation_limit_hits
	is_root := _is_relater_root(&c.relater)
	_relater_push_pair(c, source, target)
	res := _relate_tuples_body(c, source, target, kind)
	_relater_pop_pair(c)
	if res == .Maybe {
		if is_root {
			_promote_maybe_keys_at_root(c, tup_cache, source, target, 0, kind, hits_before)
			return .True
		}
		_, _ = append(&c.relater.maybe_keys, Relater_Key{source = source, target = target, state = 0, kind = kind})
		return .Maybe
	}
	if is_root {
		clear(&c.relater.maybe_keys)
		c.relater.had_unreliable_cutoff = false
	}
	if _can_cache_relation(c, hits_before) {
		res_flag := u8(ct.Relation_Result.Succeeded) if res == .True else u8(ct.Relation_Result.Failed)
		_ = ct.relation_cache_put(tup_cache, source, target, res_flag, 0)
	}
	return res
}

@(private = "file", require_results)
_relate_tuples_body :: proc(
	c: ^Checker,
	source, target: ct.Type_Id,
	kind: Relation_Kind,
) -> ct.Ternary {
	st := ct.store_tuple(&c.store, source)
	tt := ct.store_tuple(&c.store, target)
	if st == nil || tt == nil {
		return .False
	}

	s_has_rest := (.Rest in st.combined_flags) || (.Variadic in st.combined_flags)
	t_has_rest := (.Rest in tt.combined_flags) || (.Variadic in tt.combined_flags)

	if kind == .Identity {
		if len(st.elem_types) != len(tt.elem_types) {
			return .False
		}
		s_elems := st.elem_types
		t_elems := tt.elem_types
		s_flags := st.elem_flags
		t_flags := tt.elem_flags
		for i in 0 ..< len(s_elems) {
			if s_flags[i] != t_flags[i] {
				return .False
			}
			if _relate_types(c, s_elems[i], t_elems[i], .Identity, false) == .False {
				return .False
			}
		}
		return .True
	}

	// Minimum length check.
	if st.min_length < tt.min_length {
		return .False
	}
	// Maximum length check when target has no rest/variadic element.
	if !t_has_rest {
		if s_has_rest || len(st.elem_types) > len(tt.elem_types) {
			return .False
		}
	}

	s_len := len(st.elem_types)
	t_len := len(tt.elem_types)

	// Locate first rest/variadic element on each side (supports leading, middle, and trailing rest!).
	s_rest_idx := -1
	for i in 0 ..< s_len {
		if (.Rest in st.elem_flags[i]) || (.Variadic in st.elem_flags[i]) {
			s_rest_idx = i
			break
		}
	}
	t_rest_idx := -1
	for i in 0 ..< t_len {
		if (.Rest in tt.elem_flags[i]) || (.Variadic in tt.elem_flags[i]) {
			t_rest_idx = i
			break
		}
	}

	// Case A: Neither side has a rest/variadic element -> exact positional comparison.
	if s_rest_idx < 0 && t_rest_idx < 0 {
		result := ct.Ternary.True
		for i in 0 ..< t_len {
			st_now := ct.store_tuple(&c.store, source)
			tt_now := ct.store_tuple(&c.store, target)
			if i >= s_len {
				if .Optional not_in tt_now.elem_flags[i] {
					return .False
				}
				continue
			}
			se_opt := .Optional in st_now.elem_flags[i]
			te_opt := .Optional in tt_now.elem_flags[i]
			if se_opt && !te_opt {
				return .False
			}
			se := st_now.elem_types[i]
			te := tt_now.elem_types[i]
			if se_opt && c.opts.strict_null_checks {
				se, _ = ct.make_union2(&c.store, se, ct.TYPE_UNDEFINED)
			}
			if te_opt && c.opts.strict_null_checks {
				te, _ = ct.make_union2(&c.store, te, ct.TYPE_UNDEFINED)
			}
			r := _relate_types(c, se, te, kind, false)
			if r == .False {
				return .False
			}
			result = ct.ternary_and(result, r)
		}
		return result
	}

	// Case B: Target has a leading/middle/trailing rest or variadic element at `t_rest_idx`.
	if t_rest_idx >= 0 {
		t_pre := t_rest_idx
		t_suf := t_len - t_rest_idx - 1
		result := ct.Ternary.True

		if s_rest_idx < 0 {
			// Fixed source vs variadic/rest target (e.g. `[number, number, string]` -> `[...number[], string]`!).
			if s_len < t_suf {
				return .False
			}
			mid_end := s_len - t_suf

			// 1. Match leading prefix `0 ..< t_pre`.
			for i in 0 ..< t_pre {
				st_now := ct.store_tuple(&c.store, source)
				tt_now := ct.store_tuple(&c.store, target)
				if i >= mid_end {
					if .Optional not_in tt_now.elem_flags[i] {
						return .False
					}
					continue
				}
				se_opt := .Optional in st_now.elem_flags[i]
				te_opt := .Optional in tt_now.elem_flags[i]
				if se_opt && !te_opt {
					return .False
				}
				se := st_now.elem_types[i]
				te := tt_now.elem_types[i]
				if se_opt && c.opts.strict_null_checks {
					se, _ = ct.make_union2(&c.store, se, ct.TYPE_UNDEFINED)
				}
				if te_opt && c.opts.strict_null_checks {
					te, _ = ct.make_union2(&c.store, te, ct.TYPE_UNDEFINED)
				}
				r := _relate_types(c, se, te, kind, false)
				if r == .False {
					return .False
				}
				result = ct.ternary_and(result, r)
			}

			// 2. Match trailing suffix `0 ..< t_suf`.
			for j in 0 ..< t_suf {
				st_now := ct.store_tuple(&c.store, source)
				tt_now := ct.store_tuple(&c.store, target)
				si := mid_end + j
				ti := t_rest_idx + 1 + j
				se_opt := .Optional in st_now.elem_flags[si]
				te_opt := .Optional in tt_now.elem_flags[ti]
				if se_opt && !te_opt {
					return .False
				}
				se := st_now.elem_types[si]
				te := tt_now.elem_types[ti]
				if se_opt && c.opts.strict_null_checks {
					se, _ = ct.make_union2(&c.store, se, ct.TYPE_UNDEFINED)
				}
				if te_opt && c.opts.strict_null_checks {
					te, _ = ct.make_union2(&c.store, te, ct.TYPE_UNDEFINED)
				}
				r := _relate_types(c, se, te, kind, false)
				if r == .False {
					return .False
				}
				result = ct.ternary_and(result, r)
			}

			// 3. Match middle elements `t_pre ..< mid_end` against target rest/variadic element.
			tt_now := ct.store_tuple(&c.store, target)
			t_rest_el := _unwrap_tuple_rest_elem(c, tt_now.elem_types[t_rest_idx], tt_now.elem_flags[t_rest_idx], false)
			for k := t_pre; k < mid_end; k += 1 {
				st_now := ct.store_tuple(&c.store, source)
				se := st_now.elem_types[k]
				if (.Optional in st_now.elem_flags[k]) && c.opts.strict_null_checks {
					se, _ = ct.make_union2(&c.store, se, ct.TYPE_UNDEFINED)
				}
				r := _relate_types(c, se, t_rest_el, kind, false)
				if r == .False {
					return .False
				}
				result = ct.ternary_and(result, r)
			}
			return result
		}

		// Both source and target have rest/variadic elements!
		s_pre := s_rest_idx
		s_suf := s_len - s_rest_idx - 1
		if s_suf < t_suf {
			return .False
		}

		// Leading prefix up to max(s_pre, t_pre).
		max_pre := max(s_pre, t_pre)
		for i in 0 ..< max_pre {
			st_now := ct.store_tuple(&c.store, source)
			tt_now := ct.store_tuple(&c.store, target)
			// Copy tuple fields BEFORE calling `_unwrap_tuple_rest_elem` or `ct.make_union2` (which may grow `c.store.tuples`).
			s_et := st_now.elem_types[i] if i < s_pre else st_now.elem_types[s_rest_idx]
			s_ef := st_now.elem_flags[i] if i < s_pre else st_now.elem_flags[s_rest_idx]
			t_et := tt_now.elem_types[i] if i < t_pre else tt_now.elem_types[t_rest_idx]
			t_ef := tt_now.elem_flags[i] if i < t_pre else tt_now.elem_flags[t_rest_idx]
			se := s_et if i < s_pre else _unwrap_tuple_rest_elem(c, s_et, s_ef, true)
			te := t_et if i < t_pre else _unwrap_tuple_rest_elem(c, t_et, t_ef, false)
			if i < s_pre && (.Optional in s_ef) && c.opts.strict_null_checks {
				se, _ = ct.make_union2(&c.store, se, ct.TYPE_UNDEFINED)
			}
			if i < t_pre && (.Optional in t_ef) && c.opts.strict_null_checks {
				te, _ = ct.make_union2(&c.store, te, ct.TYPE_UNDEFINED)
			}
			r := _relate_types(c, se, te, kind, false)
			if r == .False {
				return .False
			}
			result = ct.ternary_and(result, r)
		}

		// Trailing suffix up to s_suf (matching right-aligned against t_suf and t_rest).
		for j in 0 ..< s_suf {
			st_now := ct.store_tuple(&c.store, source)
			tt_now := ct.store_tuple(&c.store, target)
			si := s_len - 1 - j
			s_ef := st_now.elem_flags[si]
			se := st_now.elem_types[si]
			r: ct.Ternary
			if j < t_suf {
				ti := t_len - 1 - j
				t_ef := tt_now.elem_flags[ti]
				te := tt_now.elem_types[ti]
				if (.Variadic in s_ef) && (.Variadic in t_ef) {
					r = _relate_variadic_tuple_elems(c, se, s_ef, te, t_ef, kind)
				} else {
					if (.Variadic in s_ef) || (.Rest in s_ef) {
						se = _unwrap_tuple_rest_elem(c, se, s_ef, true)
					}
					if (.Variadic in t_ef) || (.Rest in t_ef) {
						te = _unwrap_tuple_rest_elem(c, te, t_ef, false)
					}
					r = _relate_types(c, se, te, kind, false)
				}
			} else {
				// Extra trailing elements in source (including second variadic `...U` in `[...T, ...U]`)
				// must all be assignable to target's rest element.
				t_rest_et := tt_now.elem_types[t_rest_idx]
				t_rest_ef := tt_now.elem_flags[t_rest_idx]
				if (.Variadic in s_ef) || (.Rest in s_ef) {
					se = _unwrap_tuple_rest_elem(c, se, s_ef, true)
				}
				t_rest_el := _unwrap_tuple_rest_elem(c, t_rest_et, t_rest_ef, false)
				r = _relate_types(c, se, t_rest_el, kind, false)
			}
			if r == .False {
				return .False
			}
			result = ct.ternary_and(result, r)
		}

		// Compare rest/variadic elements directly (preserving generic `[...T]` vs `[...U]` soundness!).
		st_now := ct.store_tuple(&c.store, source)
		tt_now := ct.store_tuple(&c.store, target)
		r := _relate_variadic_tuple_elems(
			c,
			st_now.elem_types[s_rest_idx],
			st_now.elem_flags[s_rest_idx],
			tt_now.elem_types[t_rest_idx],
			tt_now.elem_flags[t_rest_idx],
			kind,
		)
		if r == .False {
			return .False
		}
		return ct.ternary_and(result, r)
	}

	return .False
}

@(private = "file", require_results)
_is_readonly_array_or_tuple_constraint :: proc(c: ^Checker, tp_id: ct.Type_Id) -> bool {
	con := get_base_constraint_type(c, tp_id)
	if con == ct.TYPE_NONE || con == tp_id {
		return false
	}
	if _, is_ro, is_arr := get_array_element_type(c, con); is_arr {
		return is_ro
	}
	if ct.store_kind(&c.store, con) == .Tuple {
		if tup := ct.store_tuple(&c.store, con); tup != nil {
			return tup.is_readonly
		}
	}
	return false
}

@(private = "file", require_results)
_relate_variadic_tuple_elems :: proc(
	c: ^Checker,
	s_et: ct.Type_Id,
	s_ef: ct.Tuple_Elem_Flags,
	t_et: ct.Type_Id,
	t_ef: ct.Tuple_Elem_Flags,
	kind: Relation_Kind,
) -> ct.Ternary {
	// If both are variadic spreads (`...T` vs `...U`), check direct assignability `T <: U` first.
	if (.Variadic in s_ef) && (.Variadic in t_ef) {
		if r := _relate_types(c, s_et, t_et, kind, false); r != .False {
			return r
		}
		// Never unwrap a target Type_Parameter to its constraint (`[...T]` is NOT assignable to `[...U]`).
		if ct.store_kind(&c.store, t_et) == .Type_Parameter {
			return .False
		}
	}
	s_rest_el := _unwrap_tuple_rest_elem(c, s_et, s_ef, true)
	t_rest_el := _unwrap_tuple_rest_elem(c, t_et, t_ef, false)
	return _relate_types(c, s_rest_el, t_rest_el, kind, false)
}

@(private = "file", require_results)
_extract_variadic_elem_type :: proc(
	c: ^Checker,
	ty: ct.Type_Id,
	depth: int = 0,
) -> (ct.Type_Id, bool) {
	if depth >= 8 || ty == ct.TYPE_NONE || c.eval_depth >= MAX_EVAL_DEPTH {
		return ct.TYPE_NONE, false
	}
	if arr_el, _, is_arr := get_array_element_type(c, ty); is_arr {
		return arr_el, true
	}
	k := ct.store_kind(&c.store, ty)
	if k == .Tuple {
		c.eval_depth += 1
		defer c.eval_depth -= 1
		return _tuple_element_union(c, ty), true
	}
	if k == .Union {
		u := ct.store_union(&c.store, ty)
		if u == nil || len(u.types) == 0 {
			return ct.TYPE_NONE, false
		}
		m_stack: [16]ct.Type_Id = ---
		members, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
		if len(members) != len(u.types) {
			return ct.TYPE_NONE, false
		}
		defer if m_heap {
			delete(members, c.heap_alloc)
		}
		p_stack: [16]ct.Type_Id = ---
		parts, p_heap := _stack_or_heap_alloc(ct.Type_Id, p_stack[:], len(members), c.heap_alloc)
		if len(parts) != len(members) {
			return ct.TYPE_NONE, false
		}
		defer if p_heap {
			delete(parts, c.heap_alloc)
		}
		for m, i in members {
			if m == ct.TYPE_NEVER {
				parts[i] = ct.TYPE_NEVER
				continue
			}
			el, ok := _extract_variadic_elem_type(c, m, depth + 1)
			if !ok {
				return ct.TYPE_NONE, false
			}
			parts[i] = el
		}
		res, _ := ct.make_union(&c.store, parts)
		return res, true
	}
	if k == .Intersection {
		inter := ct.store_intersection(&c.store, ty)
		if inter == nil || len(inter.types) == 0 {
			return ct.TYPE_NONE, false
		}
		m_stack: [16]ct.Type_Id = ---
		members, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
		if len(members) != len(inter.types) {
			return ct.TYPE_NONE, false
		}
		defer if m_heap {
			delete(members, c.heap_alloc)
		}
		p_stack: [16]ct.Type_Id = ---
		parts, p_heap := _stack_or_heap_alloc(ct.Type_Id, p_stack[:], len(members), c.heap_alloc)
		if len(parts) != len(members) {
			return ct.TYPE_NONE, false
		}
		defer if p_heap {
			delete(parts, c.heap_alloc)
		}
		n := 0
		for m in members {
			if el, ok := _extract_variadic_elem_type(c, m, depth + 1); ok {
				parts[n] = el
				n += 1
			}
		}
		if n == 1 {
			return parts[0], true
		}
		if n > 1 {
			res, _ := ct.make_intersection(&c.store, parts[:n])
			return res, true
		}
	}
	return ct.TYPE_NONE, false
}

@(private = "file", require_results)
_unwrap_tuple_rest_elem :: proc(
	c: ^Checker,
	et: ct.Type_Id,
	ef: ct.Tuple_Elem_Flags,
	unwrap_tparam: bool,
) -> ct.Type_Id {
	if .Variadic in ef {
		if el, ok := _extract_variadic_elem_type(c, et); ok {
			return el
		}
		if unwrap_tparam {
			if con := get_base_constraint_type(c, et); con != ct.TYPE_NONE && con != et {
				if el, ok := _extract_variadic_elem_type(c, con); ok {
					return el
				}
			}
		}
	}
	return et
}

@(private = "file", require_results)
_relate_tuple_to_object :: proc(
	c: ^Checker,
	source, target: ct.Type_Id,
	kind: Relation_Kind,
) -> ct.Ternary {
	tup := ct.store_tuple(&c.store, source)
	if tup == nil {
		return .False
	}
	// Copy scalar fields BEFORE any helper call that may grow `c.store.tuples`.
	tup_is_readonly := tup.is_readonly
	n := len(tup.elem_types)

	// Tuple -> Array<T> / ReadonlyArray<T>.
	if t_elem, t_ro, is_arr := get_array_element_type(c, target); is_arr {
		if tup_is_readonly && !t_ro && kind != .Comparable {
			return .False
		}
		// Coinductive cycle guard for recursive tuple vs recursive array (e.g. `type RT = [RT]; type RA = RA[]`).
		if _is_active_relation_pair(&c.relater, source, target) {
			return .Maybe
		}
		is_root := _is_relater_root(&c.relater)
		_relater_push_pair(c, source, target)
		result := ct.Ternary.True
		for i in 0 ..< n {
			tup_now := ct.store_tuple(&c.store, source)
			et := tup_now.elem_types[i]
			ef := tup_now.elem_flags[i]
			if .Variadic in ef {
				et = _unwrap_tuple_rest_elem(c, et, ef, true)
			} else if .Optional in ef && c.opts.strict_null_checks {
				et, _ = ct.make_union2(&c.store, et, ct.TYPE_UNDEFINED)
			}
			r := _relate_types(c, et, t_elem, kind, false)
			if r == .False {
				result = .False
				break
			}
			result = ct.ternary_and(result, r)
		}
		_relater_pop_pair(c)
		if is_root {
			clear(&c.relater.maybe_keys)
			c.relater.had_unreliable_cutoff = false
			if result == .Maybe {
				return .True
			}
		}
		return result
	}

	// Tuple -> general Object (e.g. `{ length: number }`, `Iterable<T>`):
	// convert tuple to its apparent Array<UnionOfElems> / ReadonlyArray<UnionOfElems>.
	elem_union := _tuple_element_union(c, source)
	arr_t := make_array_type(c, elem_union, tup_is_readonly)
	return _relate_types(c, arr_t, target, kind, false)
}

@(private = "package", require_results)
_tuple_element_union :: proc(c: ^Checker, tuple_id: ct.Type_Id) -> ct.Type_Id {
	tup := ct.store_tuple(&c.store, tuple_id)
	if tup == nil || len(tup.elem_types) == 0 {
		return ct.TYPE_NEVER
	}
	// Copy arena-backed slice headers before calling helpers that may grow `c.store.tuples`.
	elem_types := tup.elem_types
	elem_flags := tup.elem_flags
	elems, err := make([dynamic]ct.Type_Id, 0, len(elem_types), c.heap_alloc)
	if err != nil {
		return ct.TYPE_ANY
	}
	defer delete(elems)
	for et, i in elem_types {
		ef := elem_flags[i]
		t := et
		if .Variadic in ef {
			t = _unwrap_tuple_rest_elem(c, t, ef, true)
		} else if .Optional in ef && c.opts.strict_null_checks {
			t, _ = ct.make_union2(&c.store, t, ct.TYPE_UNDEFINED)
		}
		_, _ = append(&elems, t)
	}
	u, _ := ct.make_union(&c.store, elems[:])
	return u
}

@(private = "file", require_results)
_is_empty_object_intersection :: proc(c: ^Checker, inter_types: []ct.Type_Id) -> bool {
	if len(inter_types) < 2 {
		return false
	}
	obj_stack: [8]ct.Type_Id = ---
	objs: [dynamic]ct.Type_Id
	obj_len := 0
	use_heap := false
	for m in inter_types {
		if ct.store_kind(&c.store, m) == .Object {
			if !use_heap {
				if obj_len < len(obj_stack) {
					obj_stack[obj_len] = m
					obj_len += 1
				} else {
					objs, _ = make([dynamic]ct.Type_Id, 0, len(inter_types), c.heap_alloc)
					for k in 0 ..< obj_len {
						_, _ = append(&objs, obj_stack[k])
					}
					_, _ = append(&objs, m)
					use_heap = true
				}
			} else {
				_, _ = append(&objs, m)
			}
		}
	}
	defer if use_heap {
		delete(objs)
	}
	list := objs[:] if use_heap else obj_stack[:obj_len]
	if len(list) < 2 {
		return false
	}
	for id in list {
		ensure_object_members_resolved(c, id)
	}
	for i in 0 ..< len(list) {
		oi := ct.store_object(&c.store, list[i])
		if oi == nil || len(ct.object_props(&c.store, oi)) == 0 {
			continue
		}
		for j in i + 1 ..< len(list) {
			oj := ct.store_object(&c.store, list[j])
			if oj == nil || len(ct.object_props(&c.store, oj)) == 0 {
				continue
			}
			if ct.are_object_props_discriminant_disjoint(&c.store, oi, oj) {
				return true
			}
		}
	}
	return false
}

@(private = "file", require_results)
_relate_intersection_source_to_object :: proc(
	c: ^Checker,
	source: ct.Type_Id,
	members: []ct.Type_Id,
	target: ct.Type_Id,
	kind: Relation_Kind,
) -> ct.Ternary {
	ensure_object_members_resolved(c, target)
	tobj := ct.store_object(&c.store, target)
	if tobj == nil {
		return .False
	}
	if len(ct.object_props(&c.store, tobj)) == 0 && len(ct.object_call_sigs(&c.store, tobj)) == 0 &&
		len(ct.object_construct_sigs(&c.store, tobj)) == 0 && len(ct.object_index_infos(&c.store, tobj)) == 0 {
		return .True
	}

	// Coinductive cycle guard for recursive intersection aliases (e.g. `type Node = { a: number; next: Node } & { b: string }`).
	if _is_active_relation_pair(&c.relater, source, target) {
		return .Maybe
	}
	is_root := _is_relater_root(&c.relater)
	_relater_push_pair(c, source, target)
	defer _relater_pop_pair(c)

	// Copy member list because recursive calls may reallocate store slices.
	m_stack: [16]ct.Type_Id = ---
	m_copy, m_heap := _stack_or_heap_copy(members, m_stack[:], c.heap_alloc)
	if len(m_copy) == 0 && len(members) > 0 {
		if is_root {
			clear(&c.relater.maybe_keys)
			c.relater.had_unreliable_cutoff = false
		}
		return .False
	}
	defer if m_heap {
		delete(m_copy, c.heap_alloc)
	}

	result := _relate_intersection_source_to_object_body(c, source, m_copy, target, kind)
	if is_root {
		clear(&c.relater.maybe_keys)
		c.relater.had_unreliable_cutoff = false
		if result == .Maybe {
			return .True
		}
	}
	return result
}

@(private = "file", require_results)
_relate_intersection_source_to_object_body :: proc(
	c: ^Checker,
	source: ct.Type_Id,
	m_copy: []ct.Type_Id,
	target: ct.Type_Id,
	kind: Relation_Kind,
) -> ct.Ternary {
	result := ct.Ternary.True

	// Check every target property against the merged property across intersection constituents.
	t_prop_count := len(ct.object_props(&c.store, ct.store_object(&c.store, target)))
	for i in 0 ..< t_prop_count {
		tp := ct.object_props(&c.store, ct.store_object(&c.store, target))[i]
		sp_info, found := get_property_of_type(c, source, tp.name)
		if !found {
			if .Optional in tp.flags {
				continue
			}
			if c.relater.report_errors {
				c.relater.mismatch = Mismatch_Info{
					has_mismatch = true,
					source       = source,
					target       = target,
					prop_name    = tp.name,
					missing_prop = true,
				}
			}
			return .False
		}
		if (.Optional in sp_info.flags) && (.Optional not_in tp.flags) {
			return .False
		}
		t_prop_t := tp.type_id
		if (.Optional in tp.flags) && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
			t_prop_t, _ = ct.make_union2(&c.store, t_prop_t, ct.TYPE_UNDEFINED)
		}
		r := _relate_types(c, sp_info.type_id, t_prop_t, kind, false)
		if r == .False {
			return .False
		}
		result = ct.ternary_and(result, r)
	}

	// Check target call signatures against any constituent's call signatures.
	t_call_count := len(ct.object_call_sigs(&c.store, ct.store_object(&c.store, target)))
	if t_call_count > 0 {
		s_total_calls := 0
		for m in m_copy {
			if ct.store_kind(&c.store, m) != .Object {
				continue
			}
			ensure_object_members_resolved(c, m)
			s_total_calls += len(ct.object_call_sigs(&c.store, ct.store_object(&c.store, m)))
		}
		if s_total_calls == 0 {
			return .False
		}
		inter_call_erase := (kind == .Comparable) if (s_total_calls == 1 && t_call_count == 1) else (kind != .Identity)
		for i in 0 ..< t_call_count {
			tsig_id := ct.object_call_sigs(&c.store, ct.store_object(&c.store, target))[i]
			loop_maybe_start := len(c.relater.maybe_keys)
			loop_unreliable_start := c.relater.had_unreliable_cutoff
			matched := ct.Ternary.False
			for m in m_copy {
				if ct.store_kind(&c.store, m) != .Object {
					continue
				}
				s_count := len(ct.object_call_sigs(&c.store, ct.store_object(&c.store, m)))
				for j in 0 ..< s_count {
					saved_maybe := len(c.relater.maybe_keys)
					saved_unreliable := c.relater.had_unreliable_cutoff
					ssig_id := ct.object_call_sigs(&c.store, ct.store_object(&c.store, m))[j]
					r := _relate_signatures(c, ssig_id, tsig_id, kind, erase = inter_call_erase)
					if r == .True {
						if len(c.relater.maybe_keys) > loop_maybe_start {
							resize(&c.relater.maybe_keys, loop_maybe_start)
						}
						c.relater.had_unreliable_cutoff = loop_unreliable_start
						matched = .True
						break
					}
					if r == .False {
						if len(c.relater.maybe_keys) > saved_maybe {
							resize(&c.relater.maybe_keys, saved_maybe)
						}
						c.relater.had_unreliable_cutoff = saved_unreliable
					}
					matched = ct.ternary_or(matched, r)
				}
				if matched == .True {
					break
				}
			}
			if matched == .False {
				return .False
			}
			result = ct.ternary_and(result, matched)
		}
	}

	// Check target construct signatures against any constituent's construct signatures.
	t_ctor_count := len(ct.object_construct_sigs(&c.store, ct.store_object(&c.store, target)))
	if t_ctor_count > 0 {
		s_total_ctors := 0
		for m in m_copy {
			if ct.store_kind(&c.store, m) != .Object {
				continue
			}
			ensure_object_members_resolved(c, m)
			s_total_ctors += len(ct.object_construct_sigs(&c.store, ct.store_object(&c.store, m)))
		}
		if s_total_ctors == 0 {
			return .False
		}
		inter_ctor_erase := (kind == .Comparable) if (s_total_ctors == 1 && t_ctor_count == 1) else (kind != .Identity)
		for i in 0 ..< t_ctor_count {
			tsig_id := ct.object_construct_sigs(&c.store, ct.store_object(&c.store, target))[i]
			loop_maybe_start := len(c.relater.maybe_keys)
			loop_unreliable_start := c.relater.had_unreliable_cutoff
			matched := ct.Ternary.False
			for m in m_copy {
				if ct.store_kind(&c.store, m) != .Object {
					continue
				}
				s_count := len(ct.object_construct_sigs(&c.store, ct.store_object(&c.store, m)))
				for j in 0 ..< s_count {
					saved_maybe := len(c.relater.maybe_keys)
					saved_unreliable := c.relater.had_unreliable_cutoff
					ssig_id := ct.object_construct_sigs(&c.store, ct.store_object(&c.store, m))[j]
					if kind != .Comparable && !_ctor_visibilities_compatible(c, ssig_id, tsig_id) {
						continue
					}
					r := _relate_signatures(c, ssig_id, tsig_id, kind, erase = inter_ctor_erase)
					if r == .True {
						if len(c.relater.maybe_keys) > loop_maybe_start {
							resize(&c.relater.maybe_keys, loop_maybe_start)
						}
						c.relater.had_unreliable_cutoff = loop_unreliable_start
						matched = .True
						break
					}
					if r == .False {
						if len(c.relater.maybe_keys) > saved_maybe {
							resize(&c.relater.maybe_keys, saved_maybe)
						}
						c.relater.had_unreliable_cutoff = saved_unreliable
					}
					matched = ct.ternary_or(matched, r)
				}
				if matched == .True {
					break
				}
			}
			if matched == .False {
				return .False
			}
			result = ct.ternary_and(result, matched)
		}
	}

	return result
}

// =============================================================================
// Type-Level Relations (Template Literals, String Mappings, Mapped, Conditional, Index)
// =============================================================================

@(private = "file", require_results)
_relate_type_level :: proc(
	c: ^Checker,
	source, target: ct.Type_Id,
	kind: Relation_Kind,
	check_excess: bool,
	in_target_intersection: bool = false,
) -> ct.Ternary {
	sk := ct.store_kind(&c.store, source)
	tk := ct.store_kind(&c.store, target)

	// 1. String literal -> Template_Literal (`"onClick"` -> `` `on${string}` ``, `"user_42"` -> `` `user_${number}` ``).
	if tk == .Template_Literal && sk == .Literal {
		if lit := ct.store_literal(&c.store, source); lit != nil && lit.kind == .String {
			if _string_matches_template_literal(c, lit.raw_text, target) {
				return .True
			}
			return .False
		}
	}

	// 2. Template_Literal -> Template_Literal (`` `prefix_${number}` `` -> `` `prefix_${string}` ``).
	if sk == .Template_Literal && tk == .Template_Literal {
		if r := _relate_template_to_template(c, source, target, kind); r != .False {
			return r
		}
	}

	// 3. String_Mapping relations (`"ABC"` -> `Uppercase<string>`, `Uppercase<S>` -> `Uppercase<T>`).
	if tk == .String_Mapping {
		sm := ct.store_string_mapping(&c.store, target)
		if sm != nil {
			sm_kind := sm.kind
			sm_target := sm.target
			if sk == .Literal {
				if lit := ct.store_literal(&c.store, source); lit != nil && lit.kind == .String {
					lit_raw := lit.raw_text
					transformed := transform_string_by_mapping(c, sm_kind, lit_raw)
					if transformed == lit_raw && _relate_types(c, source, sm_target, kind, false) != .False {
						return .True
					}
					return .False
				}
			}
			if sk == .String_Mapping {
				ssm := ct.store_string_mapping(&c.store, source)
				if ssm != nil && ssm.kind == sm_kind {
					if r := _relate_types(c, ssm.target, sm_target, kind, false); r != .False {
						return r
					}
				}
			}
		}
	}

	// 3b. Deferred Template_Literal / String_Mapping source base constraints:
	//     e.g. `` `pre_${T}` `` with `T extends "a" | "b"` has base constraint `"pre_a" | "pre_b"`;
	//     `` `id_${T}` `` with `T extends number` has base constraint `` `id_${number}` ``;
	//     `Uppercase<T>` with `T extends "a" | "b"` has base constraint `"A" | "B"`.
	if kind != .Identity && (sk == .Template_Literal || sk == .String_Mapping) {
		key := _pack_relater_pair(source, target)
		if !_is_active_deferred_pair(&c.relater, key) {
			base_t := get_template_literal_base_constraint(c, source) if sk == .Template_Literal else get_string_mapping_base_constraint(c, source)
			if base_t != source && base_t != ct.TYPE_NONE {
				is_root := _is_relater_root(&c.relater)
				_, _ = append(&c.relater.active_deferred, key)
				r := _relate_types(c, base_t, target, kind, false)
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

	// 4..7. Deferred type-level relations (Mapped, Conditional, Index, Indexed_Access):
	// consult relation cache, enforce coinductive cycle + expanding-depth guards via
	// `source_stack`/`target_stack`, and cache definitive results so recursive conditionals
	// (e.g. `DeepReadonly<T>`, `InferDefaults<TSchema>`) terminate in O(1) instead of exploding!
	if sk == .Mapped || tk == .Mapped || sk == .Conditional || tk == .Conditional ||
		sk == .Index || tk == .Index || sk == .Indexed_Access || tk == .Indexed_Access {
		// Inside `async function f<T>(): Promise<T>`, returning `Awaited<T>` (e.g. from `await Promise.race`)
		// is valid in TypeScript without poisoning non-async `Awaited<T> <: T` relation cache entries.
		if c.in_async && kind == .Assignable && sk == .Conditional && _is_awaited_of_type(c, source, target) {
			return .True
		}

		cache := _cache_for_kind(c, kind)
		state := u8(1 if (check_excess && (.Fresh_Literal in ct.store_object_flags(&c.store, source))) else 0) |
			u8(2 if in_target_intersection else 0)
		if cached := ct.relation_cache_get(cache, source, target, state); cached != 0 {
			if (cached & u8(ct.Relation_Result.Succeeded)) != 0 {
				return .True
			}
			if (cached & u8(ct.Relation_Result.Failed)) != 0 {
				return .False
			}
		}

		key := _pack_relater_pair(source, target)
		if _is_active_deferred_pair(&c.relater, key) ||
			_is_active_relation_pair(&c.relater, source, target) ||
			_is_in_maybe_keys(&c.relater, source, target, state, kind) {
			return .Maybe
		}

		save_expanding := c.relater.expanding_flags
		if len(c.relater.source_stack) >= 3 {
			if (c.relater.expanding_flags & 1) == 0 && is_deeply_nested_type(c, source, c.relater.source_stack[:], 3, _relater_source_keys(&c.relater)) {
				c.relater.expanding_flags |= 1
			}
			if (c.relater.expanding_flags & 2) == 0 && is_deeply_nested_type(c, target, c.relater.target_stack[:], 3, _relater_target_keys(&c.relater)) {
				c.relater.expanding_flags |= 2
			}
		}
		defer c.relater.expanding_flags = save_expanding
		if c.relater.expanding_flags == 3 {
			c.relater.had_unreliable_cutoff = true
			c.variance_cache.active_reliability |= u8(ct.Relation_Result.Reports_Unreliable)
			return .Maybe
		}

		hits_before := c.instantiation_limit_hits
		is_root := _is_relater_root(&c.relater)
		_, _ = append(&c.relater.active_deferred, key)
		_relater_push_pair(c, source, target)
		res := _relate_type_level_deferred(c, source, target, sk, tk, kind, check_excess, in_target_intersection)
		_relater_pop_pair(c)
		_ = pop(&c.relater.active_deferred)

		if res == .Maybe {
			if is_root {
				_promote_maybe_keys_at_root(c, cache, source, target, state, kind, hits_before)
				return .True
			}
			_, _ = append(&c.relater.maybe_keys, Relater_Key{source = source, target = target, state = state, kind = kind})
			return .Maybe
		}
		if is_root {
			clear(&c.relater.maybe_keys)
			c.relater.had_unreliable_cutoff = false
		}
		if _can_cache_relation(c, hits_before) {
			res_flag := u8(ct.Relation_Result.Succeeded) if res == .True else u8(ct.Relation_Result.Failed)
			_ = ct.relation_cache_put(cache, source, target, res_flag, state)
		}
		return res
	}

	if kind == .Comparable {
		return .True
	}
	return .False
}

@(private = "file", require_results)
_relate_type_level_deferred :: proc(
	c: ^Checker,
	source, target: ct.Type_Id,
	sk, tk: ct.Type_Kind,
	kind: Relation_Kind,
	check_excess: bool,
	in_target_intersection: bool = false,
) -> ct.Ternary {
	// 4. Mapped types: resolve mapped object/tuple/array if concrete, or relate deferred homomorphic mapped types.
	if sk == .Mapped && tk == .Mapped {
		// O(1) structural-identity short-circuit for identical lazy/deferred mapped types with distinct Type_Ids.
		if smd := ct.store_mapped(&c.store, source); smd != nil {
			if tmd := ct.store_mapped(&c.store, target); tmd != nil &&
				smd.decl != binder.NODE_REF_NONE && smd.decl == tmd.decl &&
				smd.constraint_type == tmd.constraint_type &&
				smd.template_type == tmd.template_type &&
				smd.name_type == tmd.name_type &&
				smd.optional_mod == tmd.optional_mod &&
				smd.readonly_mod == tmd.readonly_mod &&
				(smd.mapper == tmd.mapper || _mappers_structurally_equal(c, smd.mapper, tmd.mapper, 0)) {
				return .True
			}
		}
		s_res := resolve_mapped_type(c, source)
		t_res := resolve_mapped_type(c, target)
		if s_res != source || t_res != target {
			return _relate_types(c, s_res, t_res, kind, check_excess, in_target_intersection = in_target_intersection)
		}
		if r, handled := _relate_deferred_homomorphic_mapped(c, source, target, kind); handled {
			return r
		}
		if r := _relate_deferred_mapped_structural(c, source, target, kind); r != .False {
			return r
		}
		// Target is a deferred identity/Readonly mapped wrapper over an index-signature `.Object`
		// (e.g. `Pick<Shape, ...>` / `Omit<Shape, ...>` <: `Readonly<{ [k: string]: $ZodType }>`).
		if kind != .Identity {
			if t_src, t_orig, t_ok := _get_homomorphic_mapped_source(c, target); t_ok && ct.store_kind(&c.store, t_src) == .Object {
				if tmd := ct.store_mapped(&c.store, target); tmd != nil {
					t_md := tmd^
					if t_md.optional_mod != .Remove && _is_identity_homomorphic_template(c, t_md, t_src, t_orig) {
						if r := _relate_deferred_mapped_to_object_index(c, source, t_src, kind); r != .False {
							return r
						}
					}
				}
			}
		}
	}
	if sk == .Mapped {
		resolved := resolve_mapped_type(c, source)
		if resolved != source && resolved != ct.TYPE_NONE {
			return _relate_types(c, resolved, target, kind, false)
		}
		// Homomorphic identity mapped source `{ [K in keyof T]: T[K] }` (with `optional_mod != .Add`,
		// including `Simplify<T>` / `Flatten<T>` / `Readonly<T>`, AND flattened union-keyof forms
		// like `{ readonly [P in "joins" | keyof T]: (T & { joins: ... })[P] }` or
		// `{ readonly [P in keyof A | keyof B]: (A & B)[P] }`) is assignable to `T` / `A & B`
		// (except `Readonly<T>` under `.Strict_Subtype`).
		if kind != .Identity {
			if smd := ct.store_mapped(&c.store, source); smd != nil {
				s_md := smd^
				if s_md.name_type == ct.TYPE_NONE && s_md.optional_mod != .Add &&
					!(kind == .Strict_Subtype && s_md.readonly_mod == .Add) {
					hom_src := ct.TYPE_NONE
					if s_src, s_orig, s_ok := _get_homomorphic_mapped_source(c, source); s_ok &&
						s_src != source && s_src != ct.TYPE_NONE &&
						_is_identity_homomorphic_template(c, s_md, s_src, s_orig) {
						hom_src = s_src
					} else if s_md.template_type != ct.TYPE_NONE {
						s_tmpl := instantiate_type(c, s_md.template_type, s_md.mapper)
						if ct.store_kind(&c.store, s_tmpl) == .Indexed_Access {
							if sia := ct.store_indexed_access(&c.store, s_tmpl); sia != nil && sia.index_type == s_md.type_param {
								s_obj := sia.object_type
								s_con := instantiate_type(c, s_md.constraint_type, s_md.mapper)
								if s_obj != source && s_obj != ct.TYPE_NONE && _mapped_keys_cover_object(c, s_con, s_obj) {
									hom_src = s_obj
								}
							}
						}
					}
					if hom_src != ct.TYPE_NONE {
						saved_maybe := len(c.relater.maybe_keys)
						saved_unreliable := c.relater.had_unreliable_cutoff
						if r := _relate_types(c, hom_src, target, kind, false); r != .False {
							return r
						}
						if len(c.relater.maybe_keys) > saved_maybe {
							resize(&c.relater.maybe_keys, saved_maybe)
						}
						c.relater.had_unreliable_cutoff = saved_unreliable
					}
				}
			}
		}
		// Base constraint of a deferred homomorphic mapped type (e.g. `Partial<Props>` where
		// `Props extends Record<string, any>` has base constraint `Partial<Record<string, any>>` = `{ [key: string]: any }`,
		// or `{ [P in keyof T]: Template }` over a tuple/array-constrained `T` has base constraint `readonly (Template[P := number])[]`).
		if base_mapped := _eval_homomorphic_mapped_base_constraint(c, source, target); base_mapped != ct.TYPE_NONE && base_mapped != source {
			saved_maybe := len(c.relater.maybe_keys)
			saved_unreliable := c.relater.had_unreliable_cutoff
			if r := _relate_types(c, base_mapped, target, kind, false); r != .False {
				return r
			}
			if len(c.relater.maybe_keys) > saved_maybe {
				resize(&c.relater.maybe_keys, saved_maybe)
			}
			c.relater.had_unreliable_cutoff = saved_unreliable
		}
		// Deferred / non-homomorphic mapped type `{ [P in C]: Template }` assigned to an index-signature
		// target (e.g. `{ [P in allKeys<T>]?: string[] } <: { [k: string]: string[] | undefined }` or
		// `{ [k in keyof S & string]: k } <: Readonly<Record<string, string | number>>`).
		if kind != .Identity && tk == .Object {
			if r := _relate_deferred_mapped_to_object_index(c, source, target, kind); r != .False {
				return r
			}
		}
	}
	if tk == .Mapped {
		resolved := resolve_mapped_type(c, target)
		if resolved != target && resolved != ct.TYPE_NONE {
			return _relate_types(c, source, resolved, kind, check_excess, in_target_intersection = in_target_intersection)
		}
		// Exact `tsgo` generic mapped target relation (`relater.go:3625-3685`):
		// Check if source `S` relates to `{ [P in Q]: T }` or `{ [P in Q]?: T }`:
		//   1. `S <: { [P in Q]: S[P] }` (covers `S <: Omit<S, K>`, `S <: Pick<S, K>`, `S <: Partial<Omit<S, K>>`).
		//   2. `S <: { [P in Q]: Obj[P] }` when `Q <: keyof S` (or optional `+?`) and `S <: Obj`
		//      (covers `S <: Omit<T, K>` when `S <: T` / `T & {...}`).
		//   3. `S <: { [P in Q]: V }` when `Q <: keyof S` (or optional `+?`) and `S[P] <: V`
		//      (trivially true for `V = unknown | any`, e.g. `S <: { [K in keyof S]: unknown }`).
		if kind != .Identity {
			if tmd := ct.store_mapped(&c.store, target); tmd != nil {
				t_md := tmd^
				if t_md.optional_mod != .Remove {
					keys_remapped := t_md.name_type != ct.TYPE_NONE
					t_tmpl := instantiate_type(c, t_md.template_type, t_md.mapper)
					// 1. Direct identity `{ [P in Q]: S[P] }` (without key remapping).
					if !keys_remapped && ct.store_kind(&c.store, t_tmpl) == .Indexed_Access {
						if tia := ct.store_indexed_access(&c.store, t_tmpl); tia != nil &&
							tia.object_type == source && tia.index_type == t_md.type_param {
							return .True
						}
					}
					// 2 & 3. Non-mapped source against deferred mapped target.
					if sk != .Mapped {
						t_keys := instantiate_type(c, t_md.name_type, t_md.mapper) if keys_remapped else instantiate_type(c, t_md.constraint_type, t_md.mapper)
						include_opt := t_md.optional_mod == .Add
						keys_ok := include_opt
						if !keys_ok {
							if !keys_remapped {
								if tidx := ct.store_index_type(&c.store, t_keys); tidx != nil && tidx.target == source {
									keys_ok = true
								}
							}
							if !keys_ok {
								src_keys := eval_keyof_type(c, source)
								if src_keys != ct.TYPE_NONE && _relate_types(c, t_keys, src_keys, kind, false) != .False {
									keys_ok = true
								}
							}
						}
						if keys_ok {
							non_null_tmpl := _strip_nullable_for_mapped_tmpl(c, t_tmpl)
							if !keys_remapped && ct.store_kind(&c.store, non_null_tmpl) == .Indexed_Access {
								if tia := ct.store_indexed_access(&c.store, non_null_tmpl); tia != nil && tia.index_type == t_md.type_param {
									t_obj := tia.object_type
									saved_maybe := len(c.relater.maybe_keys)
									saved_unreliable := c.relater.had_unreliable_cutoff
									if r := _relate_types(c, source, t_obj, kind, false, in_target_intersection = in_target_intersection); r != .False {
										return r
									}
									if len(c.relater.maybe_keys) > saved_maybe {
										resize(&c.relater.maybe_keys, saved_maybe)
									}
									c.relater.had_unreliable_cutoff = saved_unreliable
									// When `target` is `Omit<A & B, K_omit>` where `t_obj` is an intersection
									// and `source <: t_obj` only failed on omitted keys in `K_omit` (e.g.
									// `Omit<SchemaWithPipe, '~standard'>`), relate `source` to `t_obj`
									// skipping the omitted literal properties!
									if r_omit := _relate_source_to_omitted_intersection(c, source, t_obj, t_keys, t_md.constraint_type, t_md.mapper, kind); r_omit != .False {
										return r_omit
									}
									if len(c.relater.maybe_keys) > saved_maybe {
										resize(&c.relater.maybe_keys, saved_maybe)
									}
									c.relater.had_unreliable_cutoff = saved_unreliable
								}
							} else {
								if t_tmpl == ct.TYPE_UNKNOWN || t_tmpl == ct.TYPE_ANY {
									return .True
								}
								if !keys_remapped && t_md.type_param != ct.TYPE_NONE {
									if ia_t, ia_err := ct.make_indexed_access_type(&c.store, source, t_md.type_param); ia_err == nil && ia_t != ct.TYPE_NONE {
										saved_maybe := len(c.relater.maybe_keys)
										saved_unreliable := c.relater.had_unreliable_cutoff
										if r := _relate_types(c, ia_t, t_tmpl, kind, false); r != .False {
											return r
										}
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
			}
		}
		// Empty object `{}` is assignable to weak optional mapped types (e.g. `Partial<T>`).
		if kind == .Assignable && sk == .Object {
			if tmd := ct.store_mapped(&c.store, target); tmd != nil && tmd.optional_mod == .Add {
				ensure_object_members_resolved(c, source)
				if sobj := ct.store_object(&c.store, source); sobj != nil &&
					len(ct.object_props(&c.store, sobj)) == 0 && len(ct.object_call_sigs(&c.store, sobj)) == 0 &&
					len(ct.object_construct_sigs(&c.store, sobj)) == 0 && len(ct.object_index_infos(&c.store, sobj)) == 0 {
					return .True
				}
			}
		}
	}

	// 5. Conditional types: try evaluating, structural deferred comparison, or base constraint (`true | false`)!
	// Exact tsgo unilateral conditional cutoff (relater.go:3575, 3756): if we reach 10 levels of nesting
	// for the same conditional type on either source or target, assume it is an infinitely expanding
	// recursive conditional type and bail out with `.Maybe`.
	if sk == .Conditional && is_deeply_nested_type(c, source, c.relater.source_stack[:], 10, _relater_source_keys(&c.relater)) {
		c.relater.had_unreliable_cutoff = true
		c.variance_cache.active_reliability |= u8(ct.Relation_Result.Reports_Unreliable)
		return .Maybe
	}
	if tk == .Conditional && is_deeply_nested_type(c, target, c.relater.target_stack[:], 10, _relater_target_keys(&c.relater)) {
		c.relater.had_unreliable_cutoff = true
		c.variance_cache.active_reliability |= u8(ct.Relation_Result.Reports_Unreliable)
		return .Maybe
	}
	if sk == .Conditional && tk == .Conditional {
		s_res := eval_conditional_type(c, source)
		t_res := eval_conditional_type(c, target)
		if s_res != source || t_res != target {
			return _relate_types(c, s_res, t_res, kind, check_excess, in_target_intersection = in_target_intersection)
		}
		if r := _relate_deferred_conditionals(c, source, target, kind); r != .False {
			return r
		}
	}
	if sk == .Conditional {
		resolved := eval_conditional_type(c, source)
		if resolved != source && resolved != ct.TYPE_NONE {
			return _relate_types(c, resolved, target, kind, false, in_target_intersection = in_target_intersection)
		}
		// 5a. O(1)-cached resolved base constraint (distributive conditional constraint +
		//     recursive nested conditional reduction with least-fixed-point cycle guard!).
		base_c := get_conditional_base_constraint(c, source)
		if base_c != source && base_c != ct.TYPE_NONE && base_c != ct.TYPE_UNKNOWN {
			saved_maybe := len(c.relater.maybe_keys)
			saved_unreliable := c.relater.had_unreliable_cutoff
			if r := _relate_types(c, base_c, target, kind, false, in_target_intersection = in_target_intersection); r != .False {
				return r
			}
			if len(c.relater.maybe_keys) > saved_maybe {
				resize(&c.relater.maybe_keys, saved_maybe)
			}
			c.relater.had_unreliable_cutoff = saved_unreliable
			// Exact `tsgo` `relater.go:3709` polymorphic-`this` fallback for deferred conditional
			// base constraints (e.g. `InstanceType<Request>` -> `IncomingMessage[this := InstanceType<Request>]`).
			if base_with_this := get_type_with_this_argument(c, base_c, source); base_with_this != base_c {
				if r := _relate_types(c, base_with_this, target, kind, false, in_target_intersection = in_target_intersection); r != .False {
					return r
				}
				if len(c.relater.maybe_keys) > saved_maybe {
					resize(&c.relater.maybe_keys, saved_maybe)
				}
				c.relater.had_unreliable_cutoff = saved_unreliable
			}
		}
		// 5b. Default constraint preserving `Substitution(T, U)` and exact `tsgo` unconstrained `infer`
		//     bounds (`relater.go:3785`): run when target is instantiable (with `base_check` inference)
		//     OR when the conditional has `infer` params against a concrete target (with unconstrained
		//     `infer -> unknown` bounds, matching `tsgo`'s `getDefaultConstraintOfConditionalType` for
		//     contravariant `infer` positions such as `@types/node` `stream.compose`).
		cond_has_infer := false
		if scd := ct.store_conditional(&c.store, source); scd != nil && len(scd.infer_params) > 0 {
			cond_has_infer = true
		}
		t_flags := ct.store_flags(&c.store, target)
		target_is_instantiable := (t_flags & ct.TYPE_FLAGS_INSTANTIABLE) != {}
		if !target_is_instantiable && tk == .Union {
			if u := ct.store_union(&c.store, target); u != nil {
				for m in u.types {
					if (ct.store_flags(&c.store, m) & ct.TYPE_FLAGS_INSTANTIABLE) != {} {
						target_is_instantiable = true
						break
					}
				}
			}
		}
		if target_is_instantiable || cond_has_infer {
			default_c := get_conditional_default_constraint(c, source, use_base_check_infer = target_is_instantiable)
			if default_c != source && default_c != base_c && default_c != ct.TYPE_NONE && default_c != ct.TYPE_UNKNOWN {
				return _relate_types(c, default_c, target, kind, false, in_target_intersection = in_target_intersection)
			}
		}
	}
	if tk == .Conditional {
		resolved := eval_conditional_type(c, target)
		if resolved != target && resolved != ct.TYPE_NONE {
			return _relate_types(c, source, resolved, kind, check_excess, in_target_intersection = in_target_intersection)
		}
		// In `.Comparable` (`as` casts), matching `tsgo`: `source` is comparable to deferred
		// `T extends U ? X : Y` iff comparable to EITHER branch (`X | Y`).
		if kind == .Comparable {
			t_true := get_conditional_true_type(c, target)
			if t_true != ct.TYPE_NONE && t_true != target {
				if rt := _relate_types(c, source, t_true, .Comparable, false, in_target_intersection = in_target_intersection); rt != .False {
					return rt
				}
			}
			t_false := get_conditional_false_type(c, target)
			if t_false != ct.TYPE_NONE && t_false != target {
				if rf := _relate_types(c, source, t_false, .Comparable, false, in_target_intersection = in_target_intersection); rf != .False {
					return rf
				}
			}
		} else if kind != .Identity {
			// Non-conditional source is assignable to deferred `T extends U ? X : Y` iff assignable to BOTH branches!
			t_true := get_conditional_true_type(c, target)
			t_false := get_conditional_false_type(c, target)
			if t_true != ct.TYPE_NONE && t_true != target {
				rt := _relate_types(c, source, t_true, kind, false, in_target_intersection = in_target_intersection)
				if rt != .False {
					if t_false != ct.TYPE_NONE && t_false != target {
						rf := _relate_types(c, source, t_false, kind, false, in_target_intersection = in_target_intersection)
						if rf != .False {
							return ct.ternary_and(rt, rf)
						}
					}
					// Exact `tsgo` distributive conditional target rule (`relater.go:3583-3595, 5024`):
					// only accept when `extends_type` is `any` or `unknown` (e.g. `DistributiveNoInfer<TData>`
					// = `TData extends unknown ? NoInfer<TData> : never`), NOT arbitrary `base(C) <: E`.
					if tc := ct.store_conditional(&c.store, target); tc != nil && tc.is_distributive && len(tc.infer_params) == 0 {
						t_data := tc^
						t_check := instantiate_type(c, t_data.check_type, t_data.mapper)
						t_ext := instantiate_type(c, t_data.extends_type, t_data.mapper)
						ext_flags := ct.store_flags(&c.store, t_ext)
						check_fits_ext := (ext_flags & ct.Type_Flags{.Any, .Unknown}) != {}
						if check_fits_ext && t_check != ct.TYPE_NONE {
							if rc := _relate_types(c, source, t_check, kind, false); rc != .False {
								return ct.ternary_and(rc, rt)
							}
						}
					}
				}
			}
		}
	}

	// 6. Index (`keyof T`) relations (contravariant in T).
	if sk == .Index {
		if tk == .Index {
			si := ct.store_index_type(&c.store, source)
			ti := ct.store_index_type(&c.store, target)
			if si != nil && ti != nil {
				if r := _relate_types(c, ti.target, si.target, kind, false); r != .False || kind == .Identity {
					return r
				}
			}
		}
		if (ct.store_flags(&c.store, target) & ct.Type_Flags{.String, .Number, .ES_Symbol}) != {} {
			return .False
		}
	}
	if tk == .Index && kind != .Identity {
		if ti := ct.store_index_type(&c.store, target); ti != nil {
			// Copy `ti.target` BEFORE any helper call (which may grow `c.store.index_types`).
			ti_target := ti.target
			// Match `tsgo` `relater.go:3542` (`getSimplifiedTypeOrConstraint` -> `getConstraintOfType`):
			// check the immediate un-widened constraint first so `TObject extends InferEntriesInput<TEntries>`
			// preserves `keyof TEntries` (without over-widening `TEntries`) and deferred `C ? T : F` yields
			// `keyof (T | F) == keyof T & keyof F`. Require `.True` (not `.Maybe`) to prevent circular
			// constraints (`T extends { [K in keyof T]: string }`) from falsely succeeding.
			imm_con := ct.TYPE_NONE
			ti_k := ct.store_kind(&c.store, ti_target)
			if ti_k == .Type_Parameter {
				imm_con = get_type_param_constraint(c, ti_target)
			} else if ti_k == .Conditional {
				saved_diags := c.diags
				c.diags = nil
				imm_con = get_conditional_default_constraint(c, ti_target)
				c.diags = saved_diags
			}
			if imm_con != ct.TYPE_NONE && imm_con != ti_target && imm_con != ct.TYPE_ANY && imm_con != ct.TYPE_UNKNOWN {
				imm_keys := eval_keyof_type(c, imm_con)
				if imm_keys != ct.TYPE_NONE && imm_keys != ct.TYPE_NEVER && imm_keys != target {
					saved_maybe := len(c.relater.maybe_keys)
					saved_unreliable := c.relater.had_unreliable_cutoff
					if r := _relate_types(c, source, imm_keys, kind, false); r == .True {
						return .True
					}
					if len(c.relater.maybe_keys) > saved_maybe {
						resize(&c.relater.maybe_keys, saved_maybe)
					}
					c.relater.had_unreliable_cutoff = saved_unreliable
				}
			}
			// Fallback: contravariance via full base constraint `keyof base(T) <: keyof T`,
			// e.g. `string <: keyof Props` when `Props extends Record<string, any>`.
			if !(ti_k == .Type_Parameter && imm_con != ct.TYPE_NONE && !could_contain_type_variables(c, imm_con)) {
				base_t := get_base_constraint_type(c, ti_target)
				if base_t != ti_target && base_t != imm_con && base_t != ct.TYPE_NONE && base_t != ct.TYPE_ANY {
					base_keys := eval_keyof_type(c, base_t)
					if base_keys != ct.TYPE_NONE && base_keys != ct.TYPE_NEVER && base_keys != target {
						if r := _relate_types(c, source, base_keys, kind, false); r != .False {
							return r
						}
					}
				}
			}
		}
	}

	// 7. Indexed_Access: structural `S[K1]` <: `T[K2]` (when S <: T and K1 <: K2, e.g.
	//    `HTMLElementEventMap[K]` <: `ElementEventMap[K]` in lib.dom.d.ts `addEventListener`),
	//    source base constraint (including `substitute_indexed_mapped_type`, homomorphic array/tuple
	//    mapped indexing, and intersection base objects), and concrete-key target `T["k"]` unwrap!
	if sk == .Indexed_Access && tk == .Indexed_Access {
		sia := ct.store_indexed_access(&c.store, source)
		tia := ct.store_indexed_access(&c.store, target)
		if sia != nil && tia != nil {
			s_obj, s_idx := sia.object_type, sia.index_type
			t_obj, t_idx := tia.object_type, tia.index_type
			r_obj := _relate_types(c, s_obj, t_obj, kind, false)
			if r_obj != .False {
				r_idx := _relate_types(c, s_idx, t_idx, kind, false)
				if r_idx != .False {
					return ct.ternary_and(r_obj, r_idx)
				}
			}
		}
	}
	if sk == .Indexed_Access {
		base_ia := get_indexed_access_base_constraint(c, source)
		if base_ia != source && base_ia != ct.TYPE_NONE && base_ia != ct.TYPE_UNKNOWN {
			if r := _relate_types(c, base_ia, target, kind, false); r != .False {
				return r
			}
			if base_with_this := get_type_with_this_argument(c, base_ia, source); base_with_this != base_ia {
				return _relate_types(c, base_with_this, target, kind, false)
			}
			return .False
		}
	}
	if tk == .Indexed_Access && kind != .Identity {
		// Exact `tsgo` rule (`relater.go:3492`): only unwrap target `T["k"]` to its base-constraint
		// property in Assignable/Comparable (NEVER in Subtype/Strict_Subtype, so narrowing `typeof x === "function"`
		// on `Inner["_input"]` keeps `Inner["_input"] & Function` instead of replacing with bare `Function`!).
		if kind == .Assignable || kind == .Comparable {
			if prop_t, ok := get_concrete_key_property_of_indexed_access(c, target); ok && prop_t != target {
				return _relate_types(c, source, prop_t, kind, check_excess)
			}
			if prop_t, ok := _unwrap_concrete_key_ia_fallback(c, target, 0); ok && prop_t != target {
				return _relate_types(c, source, prop_t, kind, check_excess)
			}
			// Any type is assignable to `Obj[any]` when `Obj`'s base constraint is not a generic
			// object type (matching `tsgo` `relater.go:3500` + `checker.go:25005-25025`), while still
			// rejecting unconstrained `<T>(x: unknown): T[any]`.
			if tia := ct.store_indexed_access(&c.store, target); tia != nil {
				t_obj := tia.object_type
				t_idx := tia.index_type
				if get_base_constraint_type(c, t_idx) == ct.TYPE_ANY {
					base_obj := get_indexed_access_base_constraint(c, t_obj) if ct.store_kind(&c.store, t_obj) == .Indexed_Access else get_base_constraint_type(c, t_obj)
					if base_obj != ct.TYPE_NONE && base_obj != ct.TYPE_UNKNOWN && !_is_generic_object_type(c, base_obj) {
						return .True
					}
				}
			}
		}
		// Deferred `{ [P in K]: V }[I]` target (e.g. `Boxified<T>[keyof T]`, `{ [P in TList[number]]: T }[TList[number]]`):
		// instantiate `tmd.constraint_type` via `tmd.mapper` before checking `I <: K`, then substitute `P := I` into `V`.
		if tia := ct.store_indexed_access(&c.store, target); tia != nil && ct.store_kind(&c.store, tia.object_type) == .Mapped {
			t_obj := tia.object_type
			t_idx := tia.index_type
			if tmd := ct.store_mapped(&c.store, t_obj); tmd != nil && tmd.name_type == ct.TYPE_NONE {
				tmpl_k := ct.store_kind(&c.store, tmd.template_type)
				t_con := instantiate_type(c, tmd.constraint_type, tmd.mapper)
				if (tmpl_k != .Conditional || _is_distributive_cond_mapped_template(c, tmd.template_type, tmd.type_param)) &&
					tmpl_k != .Mapped &&
					(t_idx == t_con || is_type_assignable_to(c, t_idx, t_con)) {
					if sub_t := substitute_indexed_mapped_type(c, t_obj, t_idx); sub_t != ct.TYPE_NONE && sub_t != target {
						if r := _relate_types(c, source, sub_t, kind, check_excess); r != .False {
							return r
						}
					}
				}
			}
		}
	}

	if kind == .Comparable {
		return .True
	}
	return .False
}

@(private = "file")
_TPL_MATCH_MAX_STEPS :: 8192

@(private = "file")
_TPL_MATCH_MAX_MEMO_STATES :: 65536

@(private = "file")
_Tpl_Match_Ctx :: struct {
	full_text:   string,
	texts:       []string,
	types:       []ct.Type_Id,
	failed_bits: []u64,
	stride:      int,
	steps:       int,
}

@(private = "file", require_results)
_string_matches_template_literal :: proc(c: ^Checker, text: string, tpl_id: ct.Type_Id) -> bool {
	tpl := ct.store_template_literal(&c.store, tpl_id)
	if tpl == nil || len(tpl.texts) == 0 {
		return false
	}
	texts_stack: [8]string = ---
	types_stack: [8]ct.Type_Id = ---
	texts, texts_heap := _stack_or_heap_copy(tpl.texts, texts_stack[:], c.heap_alloc)
	types, types_heap := _stack_or_heap_copy(tpl.types, types_stack[:], c.heap_alloc)
	defer {
		if texts_heap {
			delete(texts, c.heap_alloc)
		}
		if types_heap {
			delete(types, c.heap_alloc)
		}
	}
	if len(texts) != len(tpl.texts) || len(types) != len(tpl.types) {
		return false
	}

	stride := len(text) + 1
	total_states := len(types) * stride
	bits_stack: [64]u64
	failed_bits: []u64
	bits_heap := false
	if total_states > 0 && total_states <= _TPL_MATCH_MAX_MEMO_STATES {
		words := (total_states + 63) / 64
		if words <= len(bits_stack) {
			failed_bits = bits_stack[:words]
		} else {
			if buf, err := make([]u64, words, c.heap_alloc); err == nil {
				failed_bits = buf
				bits_heap = true
			}
		}
	}
	defer if bits_heap {
		delete(failed_bits, c.heap_alloc)
	}

	m := _Tpl_Match_Ctx{
		full_text   = text,
		texts       = texts,
		types       = types,
		failed_bits = failed_bits,
		stride      = stride,
		steps       = 0,
	}
	return _match_string_to_template_segments(c, &m, 0, 0, 0)
}

@(private = "file", require_results)
_match_string_to_template_segments :: proc(
	c: ^Checker,
	m: ^_Tpl_Match_Ctx,
	idx: int,
	offset: int,
	depth: int,
) -> bool {
	if depth >= 32 || m.steps >= _TPL_MATCH_MAX_STEPS {
		return false
	}
	m.steps += 1

	if idx >= len(m.types) {
		return m.full_text[offset:] == m.texts[idx]
	}

	bit_idx := idx * m.stride + offset
	memo_ok := len(m.failed_bits) > 0 && bit_idx >= 0 && (bit_idx / 64) < len(m.failed_bits)
	if memo_ok {
		if (m.failed_bits[bit_idx / 64] & (u64(1) << u64(bit_idx & 63))) != 0 {
			return false
		}
	}

	rem := m.full_text[offset:]
	prefix := m.texts[idx]
	if !strings.has_prefix(rem, prefix) {
		if memo_ok {
			m.failed_bits[bit_idx / 64] |= u64(1) << u64(bit_idx & 63)
		}
		return false
	}
	after_off := offset + len(prefix)
	after_pre := m.full_text[after_off:]
	hole := m.types[idx]
	next_sep := m.texts[idx + 1]

	// Last placeholder: strip trailing suffix and validate the entire middle slice.
	if idx == len(m.types) - 1 {
		if !strings.has_suffix(after_pre, next_sep) {
			if memo_ok {
				m.failed_bits[bit_idx / 64] |= u64(1) << u64(bit_idx & 63)
			}
			return false
		}
		piece := after_pre[:len(after_pre) - len(next_sep)]
		if _string_matches_template_hole(c, piece, hole) {
			return true
		}
		if memo_ok {
			m.failed_bits[bit_idx / 64] |= u64(1) << u64(bit_idx & 63)
		}
		return false
	}

	// Non-empty separator: try each occurrence of `next_sep` (memoized backtracking on failure).
	if len(next_sep) > 0 {
		search_from := 0
		for search_from <= len(after_pre) && m.steps < _TPL_MATCH_MAX_STEPS {
			rel := strings.index(after_pre[search_from:], next_sep)
			if rel < 0 {
				break
			}
			split := search_from + rel
			if _string_matches_template_hole(c, after_pre[:split], hole) {
				if _match_string_to_template_segments(c, m, idx + 1, after_off + split, depth + 1) {
					return true
				}
			}
			search_from = split + 1
		}
		if memo_ok {
			m.failed_bits[bit_idx / 64] |= u64(1) << u64(bit_idx & 63)
		}
		return false
	}

	// Adjacent placeholders with empty separator: try splits bounded to string length, memoizing failed states.
	for split in 0 ..= len(after_pre) {
		if m.steps >= _TPL_MATCH_MAX_STEPS {
			break
		}
		if _string_matches_template_hole(c, after_pre[:split], hole) {
			if _match_string_to_template_segments(c, m, idx + 1, after_off + split, depth + 1) {
				return true
			}
		}
	}
	if memo_ok {
		m.failed_bits[bit_idx / 64] |= u64(1) << u64(bit_idx & 63)
	}
	return false
}

@(private = "file", require_results)
_string_matches_template_hole :: proc(c: ^Checker, piece: string, hole: ct.Type_Id, depth: int = 0) -> bool {
	if depth >= 16 {
		return false
	}
	h := ct.store_header(&c.store, hole)
	if h == nil {
		return false
	}
	hf := h.flags
	if (.String in hf) || (.Any in hf) || (.Error_Flag in hf) {
		return true
	}
	if .Never in hf {
		return false
	}
	if .Number in hf {
		_, ok := _parse_ts_number_str(piece)
		return ok
	}
	if .BigInt in hf {
		return _is_ts_bigint_str(piece)
	}
	if .Boolean in hf {
		return piece == "true" || piece == "false"
	}
	if .Null in hf {
		return piece == "null"
	}
	if .Undefined in hf {
		return piece == "undefined"
	}
	if h.kind == .Literal {
		if lit := ct.store_literal(&c.store, hole); lit != nil {
			switch lit.kind {
			case .String, .Number:
				return piece == lit.raw_text
			case .BigInt:
				raw := lit.raw_text
				if len(raw) > 0 && raw[len(raw) - 1] == 'n' {
					raw = raw[:len(raw) - 1]
				}
				return piece == raw
			case .Boolean:
				return piece == ("true" if lit.bool_val else "false")
			}
		}
		return false
	}
	if h.kind == .Template_Literal {
		return _string_matches_template_literal(c, piece, hole)
	}
	if h.kind == .String_Mapping {
		if sm := ct.store_string_mapping(&c.store, hole); sm != nil {
			sm_kind := sm.kind
			sm_target := sm.target
			transformed := transform_string_by_mapping(c, sm_kind, piece)
			return transformed == piece && _string_matches_template_hole(c, piece, sm_target, depth + 1)
		}
	}
	if h.kind == .Union {
		if u := ct.store_union(&c.store, hole); u != nil {
			u_types := u.types
			for m in u_types {
				if _string_matches_template_hole(c, piece, m, depth + 1) {
					return true
				}
			}
		}
		return false
	}
	return false
}

@(private = "file", require_results)
_relate_template_to_template :: proc(
	c: ^Checker,
	src_id, tgt_id: ct.Type_Id,
	kind: Relation_Kind,
) -> ct.Ternary {
	if src_id == tgt_id {
		return .True
	}
	st := ct.store_template_literal(&c.store, src_id)
	tt := ct.store_template_literal(&c.store, tgt_id)
	if st == nil || tt == nil || len(st.texts) == 0 || len(tt.texts) == 0 {
		return .False
	}

	// Copy slices locally before recursive calls.
	s_texts, e1 := make([]string, len(st.texts), c.heap_alloc)
	s_types, e2 := make([]ct.Type_Id, len(st.types), c.heap_alloc)
	t_texts, e3 := make([]string, len(tt.texts), c.heap_alloc)
	t_types, e4 := make([]ct.Type_Id, len(tt.types), c.heap_alloc)
	if e1 != nil || e2 != nil || e3 != nil || e4 != nil {
		delete(s_texts, c.heap_alloc)
		delete(s_types, c.heap_alloc)
		delete(t_texts, c.heap_alloc)
		delete(t_types, c.heap_alloc)
		return .False
	}
	defer {
		delete(s_texts, c.heap_alloc)
		delete(s_types, c.heap_alloc)
		delete(t_texts, c.heap_alloc)
		delete(t_types, c.heap_alloc)
	}
	copy(s_texts, st.texts)
	copy(s_types, st.types)
	copy(t_texts, tt.texts)
	copy(t_types, tt.types)

	if kind == .Identity {
		if len(s_texts) != len(t_texts) || len(s_types) != len(t_types) {
			return .False
		}
		for i in 0 ..< len(s_texts) {
			if s_texts[i] != t_texts[i] {
				return .False
			}
		}
		for i in 0 ..< len(s_types) {
			if _relate_types(c, s_types[i], t_types[i], .Identity, false) == .False {
				return .False
			}
		}
		return .True
	}

	// Fast case 1: identical static segments -> compare placeholders pairwise!
	if len(s_texts) == len(t_texts) && len(s_types) == len(t_types) {
		same_texts := true
		for i in 0 ..< len(s_texts) {
			if s_texts[i] != t_texts[i] {
				same_texts = false
				break
			}
		}
		if same_texts {
			result := ct.Ternary.True
			for i in 0 ..< len(s_types) {
				r := _relate_template_placeholder(c, s_types[i], t_types[i], kind)
				if r == .False {
					return .False
				}
				result = ct.ternary_and(result, r)
			}
			return result
		}
	}

	// Fast case 2: target is single `${string}` (or `${any}`) with prefix & suffix
	// (e.g. `` `onClick_${number}` `` -> `` `on${string}` ``, `` `a_${number}_b` `` -> `` `a_${string}_b` ``).
	if len(t_types) == 1 && (t_types[0] == ct.TYPE_STRING || t_types[0] == ct.TYPE_ANY) {
		if strings.has_prefix(s_texts[0], t_texts[0]) &&
			strings.has_suffix(s_texts[len(s_texts) - 1], t_texts[1]) {
			return .True
		}
		return .False
	}

	// General prefix/suffix & hole check when target has multiple segments.
	if !strings.has_prefix(s_texts[0], t_texts[0]) ||
		!strings.has_suffix(s_texts[len(s_texts) - 1], t_texts[len(t_texts) - 1]) {
		return .False
	}
	if len(t_types) == 1 {
		// Single non-string hole in target: only succeeds if source collapses cleanly within that hole.
		if len(s_types) == 1 && s_texts[0] == t_texts[0] && s_texts[1] == t_texts[1] {
			return _relate_template_placeholder(c, s_types[0], t_types[0], kind)
		}
	}
	return .False
}

// Relate two types in template-literal interpolation position (where `${number}`, `${bigint}`,
// `${boolean}`, `${null}`, `${undefined}` are all subtypes of `${string}`!).
@(private = "file", require_results)
_relate_template_placeholder :: proc(
	c: ^Checker,
	s_hole, t_hole: ct.Type_Id,
	kind: Relation_Kind,
) -> ct.Ternary {
	if s_hole == t_hole {
		return .True
	}
	if t_hole == ct.TYPE_STRING || t_hole == ct.TYPE_ANY {
		sf := ct.store_flags(&c.store, s_hole)
		if (sf & (ct.TYPE_FLAGS_STRING_LIKE | ct.TYPE_FLAGS_NUMBER_LIKE | ct.TYPE_FLAGS_BIGINT_LIKE |
			ct.TYPE_FLAGS_BOOLEAN_LIKE | ct.TYPE_FLAGS_NULLABLE | ct.Type_Flags{.Any, .Never})) != {} {
			return .True
		}
	}
	return _relate_types(c, s_hole, t_hole, kind, false)
}

// =============================================================================
// Excess Property, Weak Type, and Nominal Accessibility Helpers
// =============================================================================

@(private = "file", require_results)
_is_hyphenated_jsx_attr_name :: #force_inline proc "contextless" (name: string) -> bool {
	return strings.index_byte(name, '-') >= 0
}

// Zero-alloc matcher for non-intrinsic pattern index signature keys (`.Template_Literal`,
// `.Union`, `.Literal`, `.String_Mapping`, constrained `.Type_Parameter`).
@(private = "file", require_results)
_match_pattern_index_key :: proc(
	c: ^Checker,
	key_type: ct.Type_Id,
	prop_str: string,
	depth: int = 0,
) -> bool {
	if depth >= 8 || key_type == ct.TYPE_NONE || _is_unique_symbol_key_str(prop_str) {
		return false
	}
	if key_type == ct.TYPE_STRING {
		return true
	}
	if key_type == ct.TYPE_NUMBER {
		return _is_numeric_prop_name(prop_str)
	}
	h := ct.store_header(&c.store, key_type)
	if h == nil {
		return false
	}
	#partial switch h.kind {
	case .Template_Literal:
		return _string_matches_template_literal(c, prop_str, key_type)
	case .Literal:
		if lit := ct.store_literal(&c.store, key_type); lit != nil {
			if lit.kind == .String || lit.kind == .Number {
				return lit.raw_text == prop_str
			}
		}
		return false
	case .String_Mapping:
		if sm := ct.store_string_mapping(&c.store, key_type); sm != nil {
			sm_kind := sm.kind
			sm_target := sm.target
			transformed := transform_string_by_mapping(c, sm_kind, prop_str)
			return transformed == prop_str && _match_pattern_index_key(c, sm_target, prop_str, depth + 1)
		}
		return false
	case .Union:
		if u := ct.store_union(&c.store, key_type); u != nil {
			u_types := u.types
			for m in u_types {
				if _match_pattern_index_key(c, m, prop_str, depth + 1) {
					return true
				}
			}
		}
		return false
	case .Type_Parameter:
		if con := get_type_param_constraint(c, key_type); con != ct.TYPE_NONE && con != key_type {
			return _match_pattern_index_key(c, con, prop_str, depth + 1)
		}
		return false
	}
	return false
}

@(private = "file", require_results)
_matches_any_pattern_index_info :: proc(
	c: ^Checker,
	target: ct.Type_Id,
	prop_str: string,
) -> bool {
	tobj := ct.store_object(&c.store, target)
	if tobj == nil {
		return false
	}
	idx_count := len(ct.object_index_infos(&c.store, tobj))
	for i in 0 ..< idx_count {
		// Re-fetch because `_match_pattern_index_key` -> `get_type_param_constraint` may grow `c.store.objects`.
		ii := ct.object_index_infos(&c.store, ct.store_object(&c.store, target))[i]
		if ii.key_type == ct.TYPE_STRING || ii.key_type == ct.TYPE_NUMBER ||
			ii.key_type == ct.TYPE_ES_SYMBOL || ii.key_type == ct.TYPE_NONE {
			continue
		}
		if _match_pattern_index_key(c, ii.key_type, prop_str, 0) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_find_excess_property :: proc(
	c: ^Checker,
	source, target: ct.Type_Id,
) -> (str.Atom, bool) {
	sobj := ct.store_object(&c.store, source)
	tobj := ct.store_object(&c.store, target)
	if sobj == nil || tobj == nil {
		return str.ATOM_NONE, false
	}
	// Target with string index signature allows arbitrary string properties.
	if _, has_str_idx := _find_index_value_type(&c.store, tobj, ct.TYPE_STRING); has_str_idx {
		return str.ATOM_NONE, false
	}
	is_jsx_attrs := .Jsx_Attributes in ct.store_object_flags(&c.store, source)
	t_idxs := ct.object_index_infos(&c.store, tobj)
	// Empty object target `{}` accepts anything EXCEPT fresh JSX attributes (matches TS/tsgo).
	if !is_jsx_attrs && len(ct.object_props(&c.store, tobj)) == 0 && len(ct.object_call_sigs(&c.store, tobj)) == 0 &&
		len(ct.object_construct_sigs(&c.store, tobj)) == 0 && len(t_idxs) == 0 {
		return str.ATOM_NONE, false
	}
	has_num_idx := false
	has_sym_idx := false
	has_pattern_idx := false
	if len(t_idxs) > 0 {
		for ii in t_idxs {
			if ii.key_type == ct.TYPE_NUMBER {
				has_num_idx = true
			} else if ii.key_type == ct.TYPE_ES_SYMBOL {
				has_sym_idx = true
			} else if ii.key_type != ct.TYPE_STRING && ii.key_type != ct.TYPE_NONE {
				has_pattern_idx = true
			}
		}
	}
	s_prop_count := len(ct.object_props(&c.store, sobj))
	for i in 0 ..< s_prop_count {
		// Re-fetch because `_matches_any_pattern_index_info` may grow `c.store.objects`.
		p := ct.object_props(&c.store, ct.store_object(&c.store, source))[i]
		prop_str := atom_str(c, p.name)
		if is_jsx_attrs && _is_hyphenated_jsx_attr_name(prop_str) {
			continue
		}
		if _, exists := ct.object_find_prop(&c.store, ct.store_object(&c.store, target), p.name); exists {
			continue
		}
		if _is_unique_symbol_key_str(prop_str) {
			if has_sym_idx {
				continue
			}
			return p.name, true
		}
		if has_num_idx && _is_numeric_prop_name(prop_str) {
			continue
		}
		if has_pattern_idx && _matches_any_pattern_index_info(c, target, prop_str) {
			continue
		}
		return p.name, true
	}
	return str.ATOM_NONE, false
}

@(private = "file", require_results)
_target_member_allows_any_prop :: proc(
	c: ^Checker,
	tm_in: ct.Type_Id,
	is_jsx_attrs: bool,
	depth: int,
) -> bool {
	if depth >= 8 || tm_in == ct.TYPE_NONE {
		return false
	}
	tm := tm_in
	if ct.store_kind(&c.store, tm) == .Mapped {
		if resolved := resolve_mapped_type(c, tm); resolved != ct.TYPE_NONE {
			tm = resolved
		}
	} else if ct.store_kind(&c.store, tm) == .Conditional {
		if resolved := eval_conditional_type(c, tm); resolved != ct.TYPE_NONE {
			tm = resolved
		}
	}
	tf := ct.store_flags(&c.store, tm)
	if (tf & ct.Type_Flags{.Any, .Unknown, .Non_Primitive, .Error_Flag}) != {} {
		return true
	}
	if !is_jsx_attrs && tm == ct.TYPE_EMPTY_OBJECT {
		return true
	}
	#partial switch ct.store_kind(&c.store, tm) {
	case .Object:
		ensure_object_members_resolved(c, tm)
		tobj := ct.store_object(&c.store, tm)
		if tobj != nil {
			if _, has_str := _find_index_value_type(&c.store, tobj, ct.TYPE_STRING); has_str {
				return true
			}
			if !is_jsx_attrs && len(ct.object_props(&c.store, tobj)) == 0 && len(ct.object_call_sigs(&c.store, tobj)) == 0 &&
				len(ct.object_construct_sigs(&c.store, tobj)) == 0 && len(ct.object_index_infos(&c.store, tobj)) == 0 {
				return true
			}
		}
	case .Union:
		if u := ct.store_union(&c.store, tm); u != nil {
			m_stack: [16]ct.Type_Id = ---
			members, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
			defer if m_heap {
				delete(members, c.heap_alloc)
			}
			for m in members {
				if _target_member_allows_any_prop(c, m, is_jsx_attrs, depth + 1) {
					return true
				}
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, tm); inter != nil {
			m_stack: [16]ct.Type_Id = ---
			members, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
			defer if m_heap {
				delete(members, c.heap_alloc)
			}
			for m in members {
				if _target_member_allows_any_prop(c, m, is_jsx_attrs, depth + 1) {
					return true
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
_target_member_has_prop :: proc(
	c: ^Checker,
	tm_in: ct.Type_Id,
	prop_name: str.Atom,
	depth: int,
) -> bool {
	if depth >= 8 || tm_in == ct.TYPE_NONE {
		return false
	}
	tm := tm_in
	if ct.store_kind(&c.store, tm) == .Mapped {
		if resolved := resolve_mapped_type(c, tm); resolved != ct.TYPE_NONE {
			tm = resolved
		}
	} else if ct.store_kind(&c.store, tm) == .Conditional {
		if resolved := eval_conditional_type(c, tm); resolved != ct.TYPE_NONE {
			tm = resolved
		}
	}
	#partial switch ct.store_kind(&c.store, tm) {
	case .Object:
		ensure_object_members_resolved(c, tm)
		tobj := ct.store_object(&c.store, tm)
		if tobj == nil {
			return false
		}
		if _, ok := ct.object_find_prop(&c.store, tobj, prop_name); ok {
			return true
		}
		t_idxs := ct.object_index_infos(&c.store, tobj)
		if len(t_idxs) > 0 {
			prop_str := atom_str(c, prop_name)
			if _is_unique_symbol_key_str(prop_str) {
				if _, has_sym := _find_index_value_type(&c.store, tobj, ct.TYPE_ES_SYMBOL); has_sym {
					return true
				}
			} else {
				idx_count := len(t_idxs)
				for i in 0 ..< idx_count {
					// Re-fetch because `_match_pattern_index_key` may grow `c.store.objects`.
					ii := ct.object_index_infos(&c.store, ct.store_object(&c.store, tm))[i]
					if ii.key_type == ct.TYPE_STRING {
						return true
					}
					if ii.key_type == ct.TYPE_NUMBER {
						if _is_numeric_prop_name(prop_str) {
							return true
						}
						continue
					}
					if ii.key_type != ct.TYPE_ES_SYMBOL && ii.key_type != ct.TYPE_NONE {
						if _match_pattern_index_key(c, ii.key_type, prop_str, 0) {
							return true
						}
					}
				}
			}
		}
	case .Union:
		if u := ct.store_union(&c.store, tm); u != nil {
			m_stack: [16]ct.Type_Id = ---
			members, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
			defer if m_heap {
				delete(members, c.heap_alloc)
			}
			for m in members {
				if _target_member_has_prop(c, m, prop_name, depth + 1) {
					return true
				}
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, tm); inter != nil {
			m_stack: [16]ct.Type_Id = ---
			members, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
			defer if m_heap {
				delete(members, c.heap_alloc)
			}
			for m in members {
				if _target_member_has_prop(c, m, prop_name, depth + 1) {
					return true
				}
			}
		}
	}
	return false
}

// Return true iff `t` is a unit literal type (string/number/bigint/boolean/enum/null/undefined/unique-symbol)
// or a union composed exclusively of unit literal types — eligible to act as a discriminant property type.
@(private = "file", require_results)
_is_excess_discriminant_type :: proc(c: ^Checker, t: ct.Type_Id) -> bool {
	if t == ct.TYPE_NONE || t == ct.TYPE_ERROR || t == ct.TYPE_ANY || t == ct.TYPE_NEVER {
		return false
	}
	f := ct.store_flags(&c.store, t)
	if (f & (ct.TYPE_FLAGS_UNIT | ct.TYPE_FLAGS_NULLABLE | ct.Type_Flags{.Unique_ES_Symbol})) != {} {
		return true
	}
	if ct.store_kind(&c.store, t) == .Union {
		if u := ct.store_union(&c.store, t); u != nil && len(u.types) > 0 {
			for m in u.types {
				mf := ct.store_flags(&c.store, m)
				if (mf & (ct.TYPE_FLAGS_UNIT | ct.TYPE_FLAGS_NULLABLE | ct.Type_Flags{.Unique_ES_Symbol})) == {} {
					return false
				}
			}
			return true
		}
	}
	return false
}

// Narrow `target_members` to the constituents whose discriminant property values match
// unit-typed properties on the fresh object literal `source` (matching `tsgo` `hasExcessProperties`).
// Non-discriminated unions (e.g. `{ a: number } | { b: string }`) are returned unchanged.
@(private = "file", require_results)
_filter_union_by_discriminant_props :: proc(
	c: ^Checker,
	source: ct.Type_Id,
	target_members: []ct.Type_Id,
	stack_buf: []ct.Type_Id,
) -> (filtered: []ct.Type_Id, on_heap: bool) {
	if len(target_members) < 2 {
		return target_members, false
	}
	ensure_object_members_resolved(c, source)
	sobj := ct.store_object(&c.store, source)
	if sobj == nil || len(ct.object_props(&c.store, sobj)) == 0 {
		return target_members, false
	}

	cands, cands_heap := _stack_or_heap_copy(target_members, stack_buf, c.heap_alloc)
	cur_len := len(cands)
	if cur_len < 2 {
		return cands, cands_heap
	}

	s_prop_count := len(ct.object_props(&c.store, ct.store_object(&c.store, source)))
	for i in 0 ..< s_prop_count {
		if cur_len <= 1 {
			break
		}
		p := ct.object_props(&c.store, ct.store_object(&c.store, source))[i]
		s_pt := ct.get_regular_type(&c.store, p.type_id)
		if !_is_excess_discriminant_type(c, s_pt) {
			continue
		}

		// Check whether `p.name` discriminates the current candidate set:
		// at least one candidate must have `p.name` with a unit/unit-union type matching `s_pt`,
		// AND at least one candidate must have a conflicting unit/unit-union type (or fail to match).
		has_unit_disc := false
		match_count := 0
		for j in 0 ..< cur_len {
			tm := cands[j]
			if tp, ok := get_property_of_type(c, tm, p.name); ok {
				t_pt := tp.type_id
				if (.Optional in tp.flags) && c.opts.strict_null_checks {
					t_pt, _ = ct.make_union2(&c.store, t_pt, ct.TYPE_UNDEFINED)
				}
				if _is_excess_discriminant_type(c, t_pt) {
					has_unit_disc = true
				}
				if is_type_assignable_to(c, s_pt, t_pt) {
					match_count += 1
				}
			}
		}
		if has_unit_disc && match_count > 0 && match_count < cur_len {
			w := 0
			for j in 0 ..< cur_len {
				tm := cands[j]
				if tp, ok := get_property_of_type(c, tm, p.name); ok {
					t_pt := tp.type_id
					if (.Optional in tp.flags) && c.opts.strict_null_checks {
						t_pt, _ = ct.make_union2(&c.store, t_pt, ct.TYPE_UNDEFINED)
					}
					if is_type_assignable_to(c, s_pt, t_pt) {
						cands[w] = tm
						w += 1
					}
				}
			}
			cur_len = w
		}
	}

	return cands[:cur_len], cands_heap
}

@(private = "file", require_results)
_find_excess_property_in_union :: proc(
	c: ^Checker,
	source: ct.Type_Id,
	target_members: []ct.Type_Id,
) -> (str.Atom, bool) {
	ensure_object_members_resolved(c, source)
	is_jsx_attrs := .Jsx_Attributes in ct.store_object_flags(&c.store, source)
	// First check if any target member is any/unknown/empty-object/non-primitive/string-indexed.
	for tm in target_members {
		if _target_member_allows_any_prop(c, tm, is_jsx_attrs, 0) {
			return str.ATOM_NONE, false
		}
	}

	s_prop_count := len(ct.object_props(&c.store, ct.store_object(&c.store, source)))
	for i in 0 ..< s_prop_count {
		p := ct.object_props(&c.store, ct.store_object(&c.store, source))[i]
		if is_jsx_attrs && _is_hyphenated_jsx_attr_name(atom_str(c, p.name)) {
			continue
		}
		known_somewhere := false
		for tm in target_members {
			if _target_member_has_prop(c, tm, p.name, 0) {
				known_somewhere = true
				break
			}
		}
		if !known_somewhere {
			return p.name, true
		}
	}
	return str.ATOM_NONE, false
}

@(private = "file", require_results)
_has_non_exempt_props_for_weak_check :: proc(c: ^Checker, source: ct.Type_Id, sobj: ^ct.Object_Type_Data) -> bool {
	if _is_global_object_type(c, source) {
		return false
	}
	if len(ct.object_index_infos(&c.store, sobj)) > 0 ||
		len(ct.object_call_sigs(&c.store, sobj)) > 0 ||
		len(ct.object_construct_sigs(&c.store, sobj)) > 0 {
		return true
	}
	s_props := ct.object_props(&c.store, sobj)
	if len(s_props) == 0 {
		return false
	}
	if .Jsx_Attributes not_in ct.store_object_flags(&c.store, source) {
		return true
	}
	for p in s_props {
		if !_is_hyphenated_jsx_attr_name(atom_str(c, p.name)) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_is_weak_intersection :: proc(c: ^Checker, members: []ct.Type_Id, depth: int = 0) -> bool {
	if depth >= 8 {
		return false
	}
	has_any_weak := false
	for m in members {
		eff := m
		mk := ct.store_kind(&c.store, eff)
		if mk == .Mapped {
			if resolved := resolve_mapped_type(c, eff); resolved != eff && resolved != ct.TYPE_NONE {
				eff = resolved
				mk = ct.store_kind(&c.store, eff)
			}
		}
		if mk == .Intersection {
			if sub := ct.store_intersection(&c.store, eff); sub != nil && len(sub.types) > 0 {
				if !_is_weak_intersection(c, sub.types, depth + 1) {
					return false
				}
				has_any_weak = true
				continue
			}
			return false
		}
		if mk != .Object {
			return false
		}
		ensure_object_members_resolved(c, eff)
		tobj := ct.store_object(&c.store, eff)
		if tobj == nil {
			return false
		}
		if len(ct.object_call_sigs(&c.store, tobj)) > 0 || len(ct.object_construct_sigs(&c.store, tobj)) > 0 ||
			len(ct.object_index_infos(&c.store, tobj)) > 0 {
			return false
		}
		t_props := ct.object_props(&c.store, tobj)
		if len(t_props) == 0 {
			continue
		}
		for p in t_props {
			if .Optional not_in p.flags {
				return false
			}
		}
		has_any_weak = true
	}
	return has_any_weak
}

@(private = "file", require_results)
_has_common_properties_with_any :: proc(c: ^Checker, source: ct.Type_Id, members: []ct.Type_Id, depth: int = 0) -> bool {
	if depth >= 8 {
		return false
	}
	is_gt := is_global_this_type(c, source)
	for m in members {
		eff := m
		mk := ct.store_kind(&c.store, eff)
		if mk == .Mapped {
			if resolved := resolve_mapped_type(c, eff); resolved != eff && resolved != ct.TYPE_NONE {
				eff = resolved
				mk = ct.store_kind(&c.store, eff)
			}
		}
		if mk == .Intersection {
			if sub := ct.store_intersection(&c.store, eff); sub != nil && len(sub.types) > 0 {
				if _has_common_properties_with_any(c, source, sub.types, depth + 1) {
					return true
				}
			}
			continue
		}
		if mk != .Object {
			continue
		}
		ensure_object_members_resolved(c, eff)
		cur_sobj := ct.store_object(&c.store, source)
		if tobj := ct.store_object(&c.store, eff); tobj != nil && cur_sobj != nil {
			if _has_common_properties(&c.store, cur_sobj, tobj) {
				return true
			}
			if is_gt && _global_this_has_common_property(c, tobj) {
				return true
			}
		}
	}
	return false
}

@(private = "file", require_results)
_global_this_has_common_property :: proc(c: ^Checker, tobj: ^ct.Object_Type_Data) -> bool {
	tprops := ct.object_props(&c.store, tobj)
	n := len(tprops)
	if n == 0 {
		return false
	}
	names_stack: [16]str.Atom = ---
	names, names_heap := _stack_or_heap_alloc(str.Atom, names_stack[:], n, c.heap_alloc)
	defer if names_heap {
		delete(names, c.heap_alloc)
	}
	if len(names) != n {
		return false
	}
	for tp, i in tprops {
		names[i] = tp.name
	}
	for name in names {
		if _, ok := lookup_global_this_property(c, name); ok {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_is_generic_index_type :: proc(c: ^Checker, t: ct.Type_Id, depth: int = 0) -> bool {
	if t == ct.TYPE_NONE || depth >= 16 {
		return false
	}
	h := ct.store_header(&c.store, t)
	if h == nil {
		return false
	}
	if h.kind == .Union {
		if u := ct.store_union(&c.store, t); u != nil {
			for m in u.types {
				if _is_generic_index_type(c, m, depth + 1) {
					return true
				}
			}
		}
		return false
	}
	if h.kind == .Intersection {
		if inter := ct.store_intersection(&c.store, t); inter != nil {
			for m in inter.types {
				if _is_generic_index_type(c, m, depth + 1) {
					return true
				}
			}
		}
		return false
	}
	if h.kind == .Substitution {
		if sub := ct.store_substitution(&c.store, t); sub != nil {
			return _is_generic_index_type(c, sub.base_type, depth + 1) ||
				_is_generic_index_type(c, sub.constraint, depth + 1)
		}
		return false
	}
	return (h.flags & ct.TYPE_FLAGS_INSTANTIABLE) != {}
}

// Mirrors `tsgo` `isGenericObjectType` (`checker.go:25005-25045`).
@(private = "file", require_results)
_is_generic_object_type :: proc(c: ^Checker, t: ct.Type_Id, depth: int = 0) -> bool {
	if t == ct.TYPE_NONE || depth >= 16 {
		return false
	}
	h := ct.store_header(&c.store, t)
	if h == nil {
		return false
	}
	if h.kind == .Union {
		if u := ct.store_union(&c.store, t); u != nil {
			m_stack: [16]ct.Type_Id = ---
			members, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
			defer if m_heap {
				delete(members, c.heap_alloc)
			}
			for m in members {
				if _is_generic_object_type(c, m, depth + 1) {
					return true
				}
			}
		}
		return false
	}
	if h.kind == .Intersection {
		if inter := ct.store_intersection(&c.store, t); inter != nil {
			m_stack: [16]ct.Type_Id = ---
			members, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
			defer if m_heap {
				delete(members, c.heap_alloc)
			}
			for m in members {
				if _is_generic_object_type(c, m, depth + 1) {
					return true
				}
			}
		}
		return false
	}
	if h.kind == .Substitution {
		if sub := ct.store_substitution(&c.store, t); sub != nil {
			base_t := sub.base_type
			con_t := sub.constraint
			return _is_generic_object_type(c, base_t, depth + 1) ||
				_is_generic_object_type(c, con_t, depth + 1)
		}
		return false
	}
	INSTANTIABLE_NON_PRIM :: ct.Type_Flags{.Type_Parameter, .Substitution, .Indexed_Access, .Conditional}
	if (h.flags & INSTANTIABLE_NON_PRIM) != {} {
		return true
	}
	if h.kind == .Tuple {
		if tup := ct.store_tuple(&c.store, t); tup != nil {
			return .Variadic in tup.combined_flags
		}
		return false
	}
	if h.kind == .Mapped {
		if md := ct.store_mapped(&c.store, t); md != nil {
			data := md^
			con := data.constraint_type
			if _is_generic_index_type(c, con, depth + 1) {
				return true
			}
			if data.name_type != ct.TYPE_NONE {
				name_m: ct.Mapper_Id
				if data.mapper != ct.MAPPER_ID_NONE {
					name_m, _ = ct.make_shadow_simple_mapper(&c.store, data.type_param, con)
					name_m, _ = ct.merge_mappers(&c.store, name_m, data.mapper)
				} else {
					name_m, _ = ct.make_simple_mapper(&c.store, data.type_param, con)
				}
				inst_name := instantiate_type(c, data.name_type, name_m)
				if _is_generic_index_type(c, inst_name, depth + 1) {
					return true
				}
			}
		}
		return false
	}
	return false
}

@(private = "file", require_results)
_is_weak_object_type :: proc "contextless" (s: ^ct.Type_Store, obj: ^ct.Object_Type_Data) -> bool {
	if obj == nil {
		return false
	}
	props := ct.object_props(s, obj)
	if len(props) == 0 || (.Optional not_in props[0].flags) {
		return false
	}
	if len(ct.object_call_sigs(s, obj)) > 0 || len(ct.object_construct_sigs(s, obj)) > 0 || len(ct.object_index_infos(s, obj)) > 0 {
		return false
	}
	for p in props[1:] {
		if .Optional not_in p.flags {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_has_common_properties :: proc "contextless" (s: ^ct.Type_Store, sobj, tobj: ^ct.Object_Type_Data) -> bool {
	if _, has_str := _find_index_value_type(s, sobj, ct.TYPE_STRING); has_str {
		return true
	}
	for tp in ct.object_props(s, tobj) {
		if _, found := ct.object_find_prop(s, sobj, tp.name); found {
			return true
		}
	}
	return false
}

@(private = "package", require_results)
_find_index_value_type :: proc "contextless" (
	s: ^ct.Type_Store,
	obj: ^ct.Object_Type_Data,
	key_type: ct.Type_Id,
) -> (ct.Type_Id, bool) {
	if obj == nil {
		return ct.TYPE_NONE, false
	}
	for idx in ct.object_index_infos(s, obj) {
		if idx.key_type == key_type {
			return idx.value_type, true
		}
	}
	return ct.TYPE_NONE, false
}

@(private = "file", require_results)
_is_nominal_member_compatible :: proc(
	c: ^Checker,
	sp_info, tp_info: ct.Prop_Info,
) -> bool {
	if (.Private in tp_info.flags) {
		if .Private not_in sp_info.flags {
			return false
		}
		return sp_info.symbol != binder.SYMBOL_ID_NONE && sp_info.symbol == tp_info.symbol
	}
	if (.Protected in tp_info.flags) {
		if (.Private in sp_info.flags) {
			return false
		}
		if sp_info.symbol != binder.SYMBOL_ID_NONE && sp_info.symbol == tp_info.symbol {
			return true
		}
		// Check if source member's declaring class derives from target member's declaring class.
		s_sym := binder.get_symbol(c.pb, sp_info.symbol)
		t_sym := binder.get_symbol(c.pb, tp_info.symbol)
		if s_sym != nil && t_sym != nil && s_sym.parent != binder.SYMBOL_ID_NONE && t_sym.parent != binder.SYMBOL_ID_NONE {
			return _is_class_derived_from(c, s_sym.parent, t_sym.parent)
		}
		return false
	}
	return true
}

@(private = "package", require_results)
_is_numeric_prop_name :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	i := 0
	if s[0] == '-' {
		i = 1
		if len(s) == 1 {
			return false
		}
	}
	has_digit := false
	has_dot := false
	for ; i < len(s); i += 1 {
		ch := s[i]
		if ch >= '0' && ch <= '9' {
			has_digit = true
		} else if ch == '.' && !has_dot {
			has_dot = true
		} else {
			return false
		}
	}
	return has_digit
}

@(private = "file", require_results)
_fmt_arena_pair :: proc(c: ^Checker, prefix, value: string) -> string {
	b, err := strings.builder_make(0, len(prefix) + len(value), arena.allocator(&c.arena))
	if err != nil {
		return prefix
	}
	strings.write_string(&b, prefix)
	strings.write_string(&b, value)
	return strings.to_string(b)
}

// =============================================================================
// Variance Fast-Path, Deep Nesting Guard, Deferred Conditionals & Mismatch Paths
// =============================================================================

// Return true iff `t` appears `>= depth_limit` times on `stack` with the same recursion
// identity and non-decreasing `Type_Id` (detecting infinite coinductive expansions like
// `interface Inf<T> { next: Inf<Box<T>> }`).
@(require_results)
is_deeply_nested_type :: proc(
	c: ^Checker,
	t: ct.Type_Id,
	stack: []ct.Type_Id,
	depth_limit: int = 3,
	keys: []u64 = nil,
) -> bool {
	if c == nil || len(stack) < depth_limit || t == ct.TYPE_NONE {
		return false
	}
	target := t
	th := ct.store_header(&c.store, target)
	if th != nil && (th.kind == .Indexed_Access || th.kind == .Substitution) {
		target = _recursion_identity_target(c, t)
		th = ct.store_header(&c.store, target)
	}
	if th == nil {
		return false
	}
	if th.kind == .Intersection {
		if inter := ct.store_intersection(&c.store, target); inter != nil {
			for m in inter.types {
				if is_deeply_nested_type(c, m, stack, depth_limit, keys) {
					return true
				}
			}
		}
		return false
	}
	id_key, has_id := _recursion_identity_key(c, target)
	if !has_id {
		return false
	}

	// Fuse same-identity counting AND mutually-recursive generic wrapper detection into a
	// single pass over `stack`. Bit 63 (`RELATER_KEY_WRAPPED`) avoids `store_header` lookups
	// for direct Object frames (99%+ of stack entries) inside the hot loop!
	check_inc_refs := th.kind == .Object && (.Reference in th.object_flags)
	count := 0
	last_id := ct.TYPE_NONE
	inc_refs := 0
	last_ref := ct.TYPE_NONE
	keys_n := len(keys)
	for st, i in stack {
		raw_key: u64
		if i < keys_n {
			raw_key = keys[i]
			if raw_key == RELATER_KEY_UNSET {
				st_t := _recursion_identity_target(c, st)
				st_k, _ := _recursion_identity_key(c, st_t)
				if st_t != st {
					st_k |= RELATER_KEY_WRAPPED
				}
				raw_key = st_k
				keys[i] = raw_key
			}
		} else {
			st_t := _recursion_identity_target(c, st)
			st_k, _ := _recursion_identity_key(c, st_t)
			if st_t != st {
				st_k |= RELATER_KEY_WRAPPED
			}
			raw_key = st_k
		}
		st_key := raw_key & ~RELATER_KEY_WRAPPED
		if st_key == id_key {
			if st >= last_id {
				count += 1
				if count >= depth_limit {
					return true
				}
			}
			last_id = st
		}
		if check_inc_refs && (st_key >> 56) == 1 {
			st_t := _recursion_identity_target(c, st) if (raw_key & RELATER_KEY_WRAPPED) != 0 else st
			if st_t >= last_ref {
				inc_refs += 1
			}
			last_ref = st_t
		}
	}
	if check_inc_refs && inc_refs >= 2 &&
		((count >= 1 && target > last_id) || (target > last_ref && _generic_ref_nesting_depth(c, target, 0) >= 3)) {
		return true
	}
	return false
}

@(private = "file", require_results)
_generic_ref_nesting_depth :: proc "contextless" (c: ^Checker, t: ct.Type_Id, depth: int) -> int {
	if depth >= 3 || t < ct.TYPE_FIRST_DYNAMIC {
		return depth
	}
	h := ct.store_header(&c.store, t)
	if h == nil || h.kind != .Object || (.Reference not_in h.object_flags) {
		return depth
	}
	obj := ct.store_object(&c.store, t)
	obj_args := ct.object_type_args(&c.store, obj)
	if obj == nil || len(obj_args) == 0 {
		return depth
	}
	best := depth + 1
	for a in obj_args {
		d := _generic_ref_nesting_depth(c, a, depth + 1)
		if d > best {
			best = d
			if best >= 3 {
				return best
			}
		}
	}
	return best
}

@(private = "file", require_results)
_is_global_object_type :: proc(c: ^Checker, target: ct.Type_Id) -> bool {
	if c == nil || target == ct.TYPE_NONE {
		return false
	}
	th := ct.store_header(&c.store, target)
	if th == nil || th.kind != .Object || th.symbol == binder.SYMBOL_ID_NONE {
		return false
	}
	if .Is_Constructor_Type in th.object_flags {
		return false
	}
	if !c.globals_cached {
		_ensure_globals_cached(c)
	}
	obj_sym := c.global_object_sym
	if obj_sym == binder.SYMBOL_ID_NONE {
		return false
	}
	if th.symbol == obj_sym {
		return true
	}
	if c.pb == nil || int(th.symbol) >= len(c.pb.symbols) || c.pb.symbols[th.symbol].merged_into == binder.SYMBOL_ID_NONE {
		return false
	}
	return binder.get_canonical_symbol(c.pb, th.symbol) == obj_sym
}

@(private = "file", require_results)
_fast_global_object_data :: proc(c: ^Checker, sym: binder.Symbol_Id, exclude_owner: ct.Type_Id) -> ^ct.Object_Type_Data {
	if sym == binder.SYMBOL_ID_NONE {
		return nil
	}
	t := ct.TYPE_NONE
	if int(sym) < len(c.declared_types) {
		t = c.declared_types[sym]
	}
	if t == ct.TYPE_NONE {
		t = get_declared_type_of_symbol(c, sym)
	}
	if t == ct.TYPE_NONE || t == exclude_owner {
		return nil
	}
	h := ct.store_header(&c.store, t)
	if h == nil || h.kind != .Object {
		return nil
	}
	if .Members_Resolved not_in h.object_flags {
		ensure_object_members_resolved(c, t)
	}
	return ct.store_object(&c.store, t)
}

@(private = "file", require_results)
_lookup_apparent_proto_prop :: proc(
	c: ^Checker,
	s_owner: ct.Type_Id,
	sobj_shape: ^ct.Object_Type_Data,
	prop_name: str.Atom,
) -> (ct.Prop_Info, bool) {
	if sobj_shape == nil {
		return {}, false
	}
	if !c.globals_cached {
		_ensure_globals_cached(c)
	}
	has_sigs := len(ct.object_call_sigs(&c.store, sobj_shape)) > 0 || len(ct.object_construct_sigs(&c.store, sobj_shape)) > 0
	if has_sigs && c.global_function_sym != binder.SYMBOL_ID_NONE {
		if fn_o := _fast_global_object_data(c, c.global_function_sym, s_owner); fn_o != nil {
			if p, ok := ct.object_find_prop(&c.store, fn_o, prop_name); ok {
				return p^, true
			}
		}
	}
	if c.global_object_sym != binder.SYMBOL_ID_NONE {
		if base_o := _fast_global_object_data(c, c.global_object_sym, s_owner); base_o != nil {
			if p, ok := ct.object_find_prop(&c.store, base_o, prop_name); ok {
				return p^, true
			}
		}
	}
	return {}, false
}

@(private = "file", require_results)
_ctor_sig_accessibility :: proc(c: ^Checker, sig_id: ct.Sig_Id) -> ast.Ts_Accessibility {
	sig := ct.store_signature(&c.store, sig_id)
	if sig == nil || sig.decl.node == syntax.NODE_ID_NONE {
		return .None
	}
	f := binder.get_file(c.pb, sig.decl.file)
	if f == nil || int(sig.decl.node) >= len(f.nodes) {
		return .None
	}
	if md, is_md := f.nodes[sig.decl.node].(^ast.Method_Definition); is_md && md != nil {
		return md.accessibility
	}
	return .None
}

// Match tsgo `constructorVisibilitiesAreCompatible` (`relater.go:4550-4572`):
//   target == private   -> any source (public/protected/private) allowed
//   target == protected -> public or protected source allowed (private rejected)
//   target == public    -> only public source allowed (protected/private rejected)
@(private = "file", require_results)
_ctor_visibilities_compatible :: proc(c: ^Checker, src_sig_id, tgt_sig_id: ct.Sig_Id) -> bool {
	tgt_acc := _ctor_sig_accessibility(c, tgt_sig_id)
	if tgt_acc == .Private {
		return true
	}
	src_acc := _ctor_sig_accessibility(c, src_sig_id)
	if tgt_acc == .Protected {
		return src_acc != .Private
	}
	return src_acc != .Protected && src_acc != .Private
}

@(private = "file", require_results)
_intersection_conflicts_with_target_optional_props :: proc(
	c: ^Checker,
	source: ct.Type_Id,
	inter_types: []ct.Type_Id,
	matched_idx: int,
	target: ct.Type_Id,
	kind: Relation_Kind,
) -> bool {
	// Only enable required-property verification when the winning constituent could have
	// bypassed structural required-property verification via same-alias variance
	// (e.g. `Omit<any, K> & { ... } <: Omit<Obj, K>`).
	same_alias_match := false
	if matched_idx >= 0 && matched_idx < len(inter_types) && c.variance_cache.alias_origins.count > 0 {
		m_win := inter_types[matched_idx]
		if m_win != target {
			if t_asym, _, t_aok := _alias_origin_get(&c.variance_cache, target); t_aok {
				if s_asym, _, s_aok := _alias_origin_get(&c.variance_cache, m_win); s_aok && s_asym == t_asym {
					same_alias_match = true
				} else if ct.store_kind(&c.store, m_win) == .Mapped {
					if md := ct.store_mapped(&c.store, m_win); md != nil && md.resolved_object != ct.TYPE_NONE {
						if s_asym2, _, s_aok2 := _alias_origin_get(&c.variance_cache, md.resolved_object); s_aok2 && s_asym2 == t_asym {
							same_alias_match = true
						}
					}
				}
			}
		}
	}

	// Early exit if no OTHER constituent can contribute conflicting object properties,
	// while also tracking whether every constituent is concrete when `same_alias_match` holds.
	has_other_obj := false
	source_all_concrete := same_alias_match
	for m, j in inter_types {
		mk := ct.store_kind(&c.store, m)
		if j != matched_idx && (mk == .Object || mk == .Intersection || mk == .Mapped) {
			has_other_obj = true
		}
		if source_all_concrete {
			mf := ct.store_flags(&c.store, m)
			if (mf & (ct.TYPE_FLAGS_INSTANTIABLE | ct.Type_Flags{.Any, .Never, .Unknown, .Error_Flag})) != {} {
				source_all_concrete = false
			} else if mk == .Mapped {
				if md := ct.store_mapped(&c.store, m); md == nil || md.resolved_object == ct.TYPE_NONE {
					source_all_concrete = false
				}
			}
		}
	}
	if !has_other_obj && !source_all_concrete {
		return false
	}

	t_owner, t_lazy := _obj_shape_owner(c, target)
	tobj := ct.store_object(&c.store, t_owner)
	if tobj == nil {
		return false
	}
	t_props := ct.object_props(&c.store, tobj)
	want_req_check := false
	if source_all_concrete {
		_, _, target_is_arr := get_array_element_type(c, target)
		if !target_is_arr && !_is_global_object_type(c, t_owner) && !_is_generic_object_type(c, target) {
			want_req_check = true
		}
	}
	has_opt := false
	has_req := false
	if !want_req_check {
		for tp in t_props {
			if .Optional in tp.flags {
				has_opt = true
				break
			}
		}
	} else {
		for tp in t_props {
			if .Optional in tp.flags {
				has_opt = true
				if has_req {
					break
				}
			} else {
				has_req = true
				if has_opt || !has_other_obj {
					break
				}
			}
		}
	}
	check_required := want_req_check && has_req
	if (!has_other_obj || !has_opt) && !check_required {
		return false
	}

	matched_owner := ct.TYPE_NONE
	if matched_idx >= 0 && matched_idx < len(inter_types) {
		m_win := inter_types[matched_idx]
		mwk := ct.store_kind(&c.store, m_win)
		if mwk == .Object {
			matched_owner, _ = _obj_shape_owner(c, m_win)
		} else if mwk == .Mapped {
			if md := ct.store_mapped(&c.store, m_win); md != nil && md.resolved_object != ct.TYPE_NONE {
				matched_owner, _ = _obj_shape_owner(c, md.resolved_object)
			}
		}
	}

	t_count := len(t_props)
	for i in 0 ..< t_count {
		tp := ct.object_props(&c.store, ct.store_object(&c.store, t_owner))[i]
		if .Optional not_in tp.flags {
			if !check_required || (.Private in tp.flags) || (.Protected in tp.flags) {
				continue
			}
			if matched_owner != ct.TYPE_NONE {
				if mobj := ct.store_object(&c.store, matched_owner); mobj != nil {
					if _, owned := ct.object_find_prop(&c.store, mobj, tp.name); owned {
						continue
					}
				}
			}
			if _, found := get_property_of_type(c, source, tp.name); !found {
				return true
			}
			continue
		}
		if !has_other_obj {
			continue
		}
		// If the winning constituent already owns `tp.name`, it was already checked against `target`
		// and intersecting it with other constituents can only narrow its type further.
		if matched_owner != ct.TYPE_NONE {
			if mobj := ct.store_object(&c.store, matched_owner); mobj != nil {
				if _, owned := ct.object_find_prop(&c.store, mobj, tp.name); owned {
					continue
				}
			}
		}
		sp_info, found := get_property_of_type(c, source, tp.name)
		if !found {
			continue
		}
		tp_full := tp
		if t_lazy {
			if inst_tp, ok := get_instantiated_property_of_ref(c, target, tp.name); ok {
				tp_full = inst_tp
			}
		}
		t_prop_t := tp_full.type_id
		if c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
			t_prop_t, _ = ct.make_union2(&c.store, t_prop_t, ct.TYPE_UNDEFINED)
		}
		s_prop_t := sp_info.type_id
		if (.Optional in sp_info.flags) && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
			s_prop_t, _ = ct.make_union2(&c.store, s_prop_t, ct.TYPE_UNDEFINED)
		}
		if _relate_types(c, s_prop_t, t_prop_t, kind, false) == .False {
			return true
		}
	}
	return false
}

// Verify ONLY target properties overridden in `source` (or an intermediate subclass) when
// taking the nominal `extends` shortcut across 2+ inheritance hops (`cur_depth >= 1`).
// Unchanged inherited methods (`sp.decl == tp.decl && sp.symbol == tp.symbol`) are skipped
// completely, avoiding full structural re-checking of large generic class hierarchies (e.g. Kysely).
@(private = "file", require_results)
_relate_class_overridden_props :: proc(
	c: ^Checker,
	source, s_decl, target, t_decl: ct.Type_Id,
	kind: Relation_Kind,
) -> ct.Ternary {
	ensure_object_members_resolved(c, s_decl)
	ensure_object_members_resolved(c, t_decl)
	s_owner, s_lazy := _obj_shape_owner(c, source)
	t_owner, t_lazy := _obj_shape_owner(c, target)
	sobj0 := ct.store_object(&c.store, s_owner)
	tobj0 := ct.store_object(&c.store, t_owner)
	if sobj0 == nil || tobj0 == nil {
		return .True
	}
	t_props_len := len(ct.object_props(&c.store, tobj0))
	if t_props_len == 0 {
		return .True
	}

	s_this_t := sobj0.this_type
	s_may_have_this := !s_lazy && (.Reference not_in ct.store_object_flags(&c.store, source)) &&
		(s_this_t != ct.TYPE_NONE || len(ct.object_base_types(&c.store, sobj0)) > 0)
	t_may_have_this := !t_lazy && (.Reference not_in ct.store_object_flags(&c.store, target)) &&
		(tobj0.this_type != ct.TYPE_NONE || len(ct.object_base_types(&c.store, tobj0)) > 0)
	s_this_mapper := ct.MAPPER_ID_NONE
	t_this_mapper := ct.MAPPER_ID_NONE
	s_this_mapper_checked := false
	t_this_mapper_checked := false

	result := ct.Ternary.True
	for i in 0 ..< t_props_len {
		tp_shape := ct.object_props(&c.store, ct.store_object(&c.store, t_owner))[i]
		sobj := ct.store_object(&c.store, s_owner)
		sp_ptr, found := ct.object_find_prop(&c.store, sobj, tp_shape.name)
		sp_shape: ct.Prop_Info
		if found {
			sp_shape = sp_ptr^
		} else if is_global_this_type(c, s_owner) {
			if gp, gok := lookup_global_this_property(c, tp_shape.name); gok {
				sp_shape = gp
				found = true
			}
		}
		if !found {
			if .Optional in tp_shape.flags {
				continue
			}
			if (.Private in tp_shape.flags) && _is_es_private_brand_inherited(c, source, tp_shape) {
				continue
			}
			return .False
		}
		if sp_shape.decl == tp_shape.decl && sp_shape.symbol == tp_shape.symbol {
			continue
		}
		if (.Private in tp_shape.flags) || (.Protected in tp_shape.flags) {
			if (.Private in tp_shape.flags) && sp_shape.symbol != tp_shape.symbol && _is_es_private_brand_inherited(c, source, tp_shape) {
				continue
			}
			if !_is_nominal_member_compatible(c, sp_shape, tp_shape) {
				return .False
			}
		}
		if (.Optional in sp_shape.flags) && (.Optional not_in tp_shape.flags) {
			return .False
		}
		sp_full := sp_shape
		if s_lazy {
			if inst_sp, ok := get_instantiated_property_of_ref(c, source, tp_shape.name); ok {
				sp_full = inst_sp
			}
		}
		tp_full := tp_shape
		if t_lazy {
			if inst_tp, ok := get_instantiated_property_of_ref(c, target, tp_shape.name); ok {
				tp_full = inst_tp
			}
		}
		s_prop_t := sp_full.type_id
		t_prop_t := tp_full.type_id
		if t_may_have_this && t_prop_t >= ct.TYPE_FIRST_DYNAMIC {
			t_prop_t = _relater_instantiate_this_in_type(c, t_prop_t, target, &t_this_mapper, &t_this_mapper_checked)
		}
		if s_may_have_this && s_prop_t >= ct.TYPE_FIRST_DYNAMIC {
			if t_may_have_this || s_this_t == ct.TYPE_NONE || !_type_mentions_this_type(c, t_prop_t, s_this_t, 0) {
				s_prop_t = _relater_instantiate_this_in_type(c, s_prop_t, source, &s_this_mapper, &s_this_mapper_checked)
			}
		}
		if (.Optional in tp_full.flags) && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
			t_prop_t, _ = ct.make_union2(&c.store, t_prop_t, ct.TYPE_UNDEFINED)
		}
		if (.Optional in sp_full.flags) && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
			s_prop_t, _ = ct.make_union2(&c.store, s_prop_t, ct.TYPE_UNDEFINED)
		}
		r := _relate_types(c, s_prop_t, t_prop_t, kind, false)
		if r == .False {
			return .False
		}
		result = ct.ternary_and(result, r)
	}
	return result
}

@(private = "file", require_results)
_is_global_function_type :: proc(c: ^Checker, target: ct.Type_Id) -> bool {
	if c == nil || target == ct.TYPE_NONE {
		return false
	}
	th := ct.store_header(&c.store, target)
	if th == nil || th.kind != .Object || th.symbol == binder.SYMBOL_ID_NONE {
		return false
	}
	if .Is_Constructor_Type in th.object_flags {
		return false
	}
	if !c.globals_cached {
		_ensure_globals_cached(c)
	}
	fn_sym := c.global_function_sym
	if fn_sym == binder.SYMBOL_ID_NONE {
		return false
	}
	if th.symbol == fn_sym {
		return true
	}
	if c.pb == nil || int(th.symbol) >= len(c.pb.symbols) || c.pb.symbols[th.symbol].merged_into == binder.SYMBOL_ID_NONE {
		return false
	}
	return binder.get_canonical_symbol(c.pb, th.symbol) == fn_sym
}

@(private = "file", require_results)
_relater_variance_cache_has :: proc "contextless" (vc: ^Variance_Cache, sym: binder.Symbol_Id) -> bool {
	if vc == nil || len(vc.entries) == 0 || sym == binder.SYMBOL_ID_NONE {
		return false
	}
	mask := vc.mask
	h := u32(sym) * u32(2654435769)
	slot := (h ~ (h >> 16)) & mask
	for {
		e := vc.entries[slot]
		if e.sym == binder.SYMBOL_ID_NONE {
			return false
		}
		if e.sym == sym {
			return true
		}
		slot = (slot + 1) & mask
	}
}

@(private = "file", require_results)
_can_use_variance_fast_path :: proc(c: ^Checker, target_type: ct.Type_Id) -> (can_use: bool, is_mutual_cycle: bool) {
	if len(c.variance_cache.stack) == 0 {
		return true, false
	}
	th := ct.store_header(&c.store, target_type)
	if th == nil || th.symbol == binder.SYMBOL_ID_NONE {
		return false, false
	}
	t_can := binder.get_canonical_symbol(c.pb, th.symbol)
	stack_len := len(c.variance_cache.stack)
	for active_sym, idx in c.variance_cache.stack {
		if active_sym == t_can {
			if idx < stack_len - 1 {
				c.variance_cache.active_reliability |=
					u8(ct.Relation_Result.Reports_Unmeasurable) | u8(ct.Relation_Result.Reports_Unreliable)
				return false, true
			}
			return false, false
		}
	}
	// Always allow built-in Array/ReadonlyArray and already-cached variances inside a probe.
	// Never launch nested uncached empirical probes (`stack_len >= 1`): `_get_type_param_variances_ex`
	// still allows explicit `in`/`out` annotations if called, while structural fallback runs under
	// the tight per-probe budget.
	_ensure_globals_cached(c)
	if t_can == c.global_array_sym || t_can == c.global_readonly_array_sym ||
		_relater_variance_cache_has(&c.variance_cache, t_can) {
		return true, false
	}
	return false, false
}

@(private = "package", require_results)
_build_base_ref_mapper :: proc(c: ^Checker, ref_id, target_id: ct.Type_Id) -> ct.Mapper_Id {
	obj := ct.store_object(&c.store, ref_id)
	if obj == nil {
		return ct.MAPPER_ID_NONE
	}
	if obj.mapper != ct.MAPPER_ID_NONE {
		return obj.mapper
	}
	tobj := ct.store_object(&c.store, target_id)
	if tobj == nil {
		return ct.MAPPER_ID_NONE
	}
	this_tps: [dynamic; 8]ct.Type_Id
	_collect_hierarchy_this_types(c, target_id, &this_tps)

	t_tps := ct.object_type_params(&c.store, tobj)
	o_args := ct.object_type_args(&c.store, obj)
	n_tp := min(len(t_tps), len(o_args))
	total := n_tp + len(this_tps)
	if total == 0 {
		return ct.MAPPER_ID_NONE
	}
	tp_stack: [16]ct.Type_Id = ---
	arg_stack: [16]ct.Type_Id = ---
	tps, tp_heap := _stack_or_heap_alloc(ct.Type_Id, tp_stack[:], total, c.heap_alloc)
	args, arg_heap := _stack_or_heap_alloc(ct.Type_Id, arg_stack[:], total, c.heap_alloc)
	defer {
		if tp_heap {
			delete(tps, c.heap_alloc)
		}
		if arg_heap {
			delete(args, c.heap_alloc)
		}
	}
	if len(tps) != total || len(args) != total {
		return ct.MAPPER_ID_NONE
	}
	for i in 0 ..< n_tp {
		tps[i] = t_tps[i]
		args[i] = o_args[i]
	}
	for tp, i in this_tps {
		tps[n_tp + i] = tp
		args[n_tp + i] = ref_id
	}
	m, _ := ct.make_array_mapper(&c.store, tps, args)
	if ref_obj := ct.store_object(&c.store, ref_id); ref_obj != nil {
		ref_obj.mapper = m
	}
	return m
}

// Lazily instantiate a single call or construct signature of an unmaterialized generic
// `Type_Reference`, rebinding any signature-local type parameter constraints/defaults
// that reference outer class/interface type parameters.
// Sound O(1) pre-filter: returns true iff uninstantiated `raw_sid` definitely requires more
// non-void/non-undefined/non-any arguments than `t_fixed_arity`, avoiding wasted lazy
// instantiation on incompatible overloads of giant interfaces (e.g. `HandlerInterface`).
@(private = "file", require_results)
_raw_sig_exceeds_fixed_arity :: #force_inline proc "contextless" (
	s: ^ct.Type_Store,
	raw_sid: ct.Sig_Id,
	t_fixed_arity: int,
) -> bool {
	raw_s := ct.store_signature(s, raw_sid)
	if raw_s == nil || raw_s.has_rest || int(raw_s.min_arg_count) <= t_fixed_arity {
		return false
	}
	if t_fixed_arity >= len(raw_s.params) {
		return false
	}
	extra_t := raw_s.params[t_fixed_arity].type_id
	if extra_t == ct.TYPE_NONE {
		return false
	}
	ef := ct.store_flags(s, extra_t)
	return (ef & ({.Any, .Unknown, .Void, .Undefined} | ct.TYPE_FLAGS_INSTANTIABLE | ct.TYPE_FLAGS_UNION_OR_INTERSECTION)) == {}
}

@(private = "package", require_results)
_instantiate_ref_sig :: proc(
	c: ^Checker,
	ref_id, owner_id: ct.Type_Id,
	raw_sid: ct.Sig_Id,
	is_construct: bool,
	mapper_slot: ^ct.Mapper_Id,
) -> ct.Sig_Id {
	if raw_sid == ct.SIG_ID_NONE {
		return ct.SIG_ID_NONE
	}
	m := mapper_slot^
	if m == ct.MAPPER_ID_NONE {
		m = _build_base_ref_mapper(c, ref_id, owner_id)
		mapper_slot^ = m
	}
	if m == ct.MAPPER_ID_NONE {
		return raw_sid
	}
	inst := instantiate_signature(c, raw_sid, m)
	if is_construct {
		return inst
	}
	return _rebind_ref_sig_tparams(c, inst, m)
}

@(private = "file", require_results)
_rebind_ref_sig_tparams :: proc(
	c: ^Checker,
	sig_id: ct.Sig_Id,
	outer_mapper: ct.Mapper_Id,
) -> ct.Sig_Id {
	if sig_id == ct.SIG_ID_NONE || outer_mapper == ct.MAPPER_ID_NONE {
		return sig_id
	}
	sig := ct.store_signature(&c.store, sig_id)
	if sig == nil || len(sig.type_params) == 0 {
		return sig_id
	}
	old_stack: [8]ct.Type_Id = ---
	old_tps, old_heap := _stack_or_heap_copy(sig.type_params, old_stack[:], c.heap_alloc)
	if len(old_tps) == 0 {
		return sig_id
	}
	defer if old_heap {
		delete(old_tps, c.heap_alloc)
	}

	new_stack: [8]ct.Type_Id = ---
	new_tps, new_heap := _stack_or_heap_alloc(ct.Type_Id, new_stack[:], len(old_tps), c.heap_alloc)
	if len(new_tps) != len(old_tps) {
		return sig_id
	}
	defer if new_heap {
		delete(new_tps, c.heap_alloc)
	}

	any_changed := false
	for tp, i in old_tps {
		new_tps[i] = tp
		tpd := ct.store_type_param(&c.store, tp)
		if tpd == nil {
			continue
		}
		orig_con := tpd.constraint
		orig_def := tpd.default_type
		inst_con := instantiate_type(c, orig_con, outer_mapper) if orig_con != ct.TYPE_NONE else ct.TYPE_NONE
		inst_def := instantiate_type(c, orig_def, outer_mapper) if orig_def != ct.TYPE_NONE else ct.TYPE_NONE
		if inst_con != orig_con || inst_def != orig_def {
			tpd2 := ct.store_type_param(&c.store, tp)
			if cloned, c_err := ct.make_type_param(&c.store, tpd2.symbol, tpd2.name, inst_con, inst_def, tpd2.is_this_type, tpd2.is_const); c_err == nil {
				new_tps[i] = cloned
				any_changed = true
			}
		}
	}
	if !any_changed {
		return sig_id
	}

	rebind_mapper, m_err := ct.make_array_mapper(&c.store, old_tps, new_tps)
	if m_err != nil || rebind_mapper == ct.MAPPER_ID_NONE {
		return sig_id
	}
	for tp in new_tps {
		tpd := ct.store_type_param(&c.store, tp)
		if tpd == nil {
			continue
		}
		con := tpd.constraint
		def := tpd.default_type
		if con != ct.TYPE_NONE {
			nc := instantiate_type(c, con, rebind_mapper)
			ct.store_type_param(&c.store, tp).constraint = nc
		}
		if def != ct.TYPE_NONE {
			nd := instantiate_type(c, def, rebind_mapper)
			ct.store_type_param(&c.store, tp).default_type = nd
		}
	}

	rebound_sid := instantiate_signature(c, sig_id, rebind_mapper, true)
	_ = ct.store_signature_set_type_params(&c.store, rebound_sid, new_tps)
	return rebound_sid
}

@(private = "package", require_results)
_type_mentions_this_type :: proc(c: ^Checker, t, this_t: ct.Type_Id, depth: int) -> bool {
	if depth > 4 || t < ct.TYPE_FIRST_DYNAMIC {
		return false
	}
	if this_t != ct.TYPE_NONE && t == this_t {
		return true
	}
	switch ct.store_kind(&c.store, t) {
	case .Type_Parameter:
		if this_t == ct.TYPE_NONE {
			if tp := ct.store_type_param(&c.store, t); tp != nil && tp.is_this_type {
				return true
			}
		}
	case .Union:
		if u := ct.store_union(&c.store, t); u != nil {
			for m in u.types {
				if _type_mentions_this_type(c, m, this_t, depth + 1) {
					return true
				}
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, t); inter != nil {
			for m in inter.types {
				if _type_mentions_this_type(c, m, this_t, depth + 1) {
					return true
				}
			}
		}
	case .Tuple:
		if tup := ct.store_tuple(&c.store, t); tup != nil {
			for e in tup.elem_types {
				if _type_mentions_this_type(c, e, this_t, depth + 1) {
					return true
				}
			}
		}
	case .Object:
		if obj := ct.store_object(&c.store, t); obj != nil {
			for a in ct.object_type_args(&c.store, obj) {
				if _type_mentions_this_type(c, a, this_t, depth + 1) {
					return true
				}
			}
			h := ct.store_header(&c.store, t)
			// Only inspect members of anonymous/inline objects (`h.symbol == SYMBOL_ID_NONE`),
			// never unrelated named class/interface declarations (whose own `this` is distinct).
			if h != nil && (.Reference not_in h.object_flags) && h.symbol == binder.SYMBOL_ID_NONE {
				if (.Instantiated in h.object_flags) && (.Members_Resolved not_in h.object_flags) && obj.target != ct.TYPE_NONE {
					if _mapper_mentions_this_type(c, obj.mapper, this_t, depth + 1) {
						return true
					}
					if this_t != ct.TYPE_NONE {
						return _type_mentions_this_type(c, obj.target, this_t, depth + 1)
					}
					// If `obj.target` mentions any `this_type`, resolve `t` to check whether `obj.mapper`
					// substituted it to a concrete type or left an unmapped `this_type` intact.
					if !_type_mentions_this_type(c, obj.target, ct.TYPE_NONE, depth + 1) {
						return false
					}
					ensure_object_members_resolved(c, t)
					obj = ct.store_object(&c.store, t)
					if obj == nil {
						return false
					}
				}
				o_props := ct.object_props(&c.store, obj)
				if len(o_props) <= 16 {
					for p in o_props {
						if _type_mentions_this_type(c, p.type_id, this_t, depth + 1) {
							return true
						}
					}
				}
				for sid in ct.object_call_sigs(&c.store, obj) {
					if sig := ct.store_signature(&c.store, sid); sig != nil {
						if sig.this_param != ct.TYPE_NONE && _type_mentions_this_type(c, sig.this_param, this_t, depth + 1) {
							return true
						}
						for prm in sig.params {
							if _type_mentions_this_type(c, prm.type_id, this_t, depth + 1) {
								return true
							}
						}
						if _type_mentions_this_type(c, sig.return_type, this_t, depth + 1) {
							return true
						}
					}
				}
				for sid in ct.object_construct_sigs(&c.store, obj) {
					if sig := ct.store_signature(&c.store, sid); sig != nil {
						for prm in sig.params {
							if _type_mentions_this_type(c, prm.type_id, this_t, depth + 1) {
								return true
							}
						}
						if _type_mentions_this_type(c, sig.return_type, this_t, depth + 1) {
							return true
						}
					}
				}
				for idx in ct.object_index_infos(&c.store, obj) {
					if _type_mentions_this_type(c, idx.value_type, this_t, depth + 1) {
						return true
					}
				}
			}
		}
	case .Substitution:
		if sub := ct.store_substitution(&c.store, t); sub != nil {
			if _type_mentions_this_type(c, sub.base_type, this_t, depth + 1) ||
				_type_mentions_this_type(c, sub.constraint, this_t, depth + 1) {
				return true
			}
		}
	case .Indexed_Access:
		if ia := ct.store_indexed_access(&c.store, t); ia != nil {
			if _type_mentions_this_type(c, ia.object_type, this_t, depth + 1) ||
				_type_mentions_this_type(c, ia.index_type, this_t, depth + 1) {
				return true
			}
		}
	case .Conditional:
		if cond := ct.store_conditional(&c.store, t); cond != nil {
			if _type_mentions_this_type(c, cond.check_type, this_t, depth + 1) ||
				_type_mentions_this_type(c, cond.extends_type, this_t, depth + 1) ||
				_type_mentions_this_type(c, cond.true_type, this_t, depth + 1) ||
				_type_mentions_this_type(c, cond.false_type, this_t, depth + 1) ||
				(cond.mapper != ct.MAPPER_ID_NONE && _mapper_mentions_this_type(c, cond.mapper, this_t, depth + 1)) {
				return true
			}
		}
	case .Mapped:
		if md := ct.store_mapped(&c.store, t); md != nil {
			if _type_mentions_this_type(c, md.constraint_type, this_t, depth + 1) ||
				_type_mentions_this_type(c, md.template_type, this_t, depth + 1) ||
				(md.name_type != ct.TYPE_NONE && _type_mentions_this_type(c, md.name_type, this_t, depth + 1)) ||
				(md.mapper != ct.MAPPER_ID_NONE && _mapper_mentions_this_type(c, md.mapper, this_t, depth + 1)) {
				return true
			}
		}
	case .Index:
		if idx := ct.store_index_type(&c.store, t); idx != nil {
			if _type_mentions_this_type(c, idx.target, this_t, depth + 1) {
				return true
			}
		}
	case .Template_Literal:
		if tpl := ct.store_template_literal(&c.store, t); tpl != nil {
			for sub_t in tpl.types {
				if _type_mentions_this_type(c, sub_t, this_t, depth + 1) {
					return true
				}
			}
		}
	case .String_Mapping:
		if sm := ct.store_string_mapping(&c.store, t); sm != nil {
			if _type_mentions_this_type(c, sm.target, this_t, depth + 1) {
				return true
			}
		}
	case .Intrinsic, .Literal, .Unique_Symbol:
	}
	return false
}

@(private = "file", require_results)
_mapper_mentions_this_type :: proc(c: ^Checker, mapper_id: ct.Mapper_Id, this_t: ct.Type_Id, depth: int) -> bool {
	if depth > 6 || mapper_id == ct.MAPPER_ID_NONE {
		return false
	}
	m := ct.store_mapper(&c.store, mapper_id)
	if m == nil {
		return false
	}
	switch m.kind {
	case .Identity:
		return false
	case .Simple:
		return _type_mentions_this_type(c, ct.Type_Id(m.b), this_t, depth + 1)
	case .Array:
		tgts := ct.store_type_list(&c.store, ct.Type_List_Id(m.b))
		for tgt in tgts {
			if _type_mentions_this_type(c, tgt, this_t, depth + 1) {
				return true
			}
		}
		return false
	case .Merged, .Composite:
		return _mapper_mentions_this_type(c, ct.Mapper_Id(m.a), this_t, depth + 1) ||
			_mapper_mentions_this_type(c, ct.Mapper_Id(m.b), this_t, depth + 1)
	}
	return false
}

@(private = "file")
_relater_collect_hierarchy_this_types :: proc(
	c: ^Checker,
	obj_id: ct.Type_Id,
	out: ^[dynamic; 8]ct.Type_Id,
	depth: int = 0,
) {
	if depth >= 16 || obj_id == ct.TYPE_NONE || len(out) >= cap(out) {
		return
	}
	h := ct.store_header(&c.store, obj_id)
	if h == nil || h.kind != .Object {
		return
	}
	obj := ct.store_object(&c.store, obj_id)
	if obj == nil {
		return
	}
	if obj.this_type != ct.TYPE_NONE {
		dup := false
		for existing in out {
			if existing == obj.this_type {
				dup = true
				break
			}
		}
		if !dup && len(out) < cap(out) {
			append(out, obj.this_type)
		}
	}
	if (.Reference in h.object_flags) && obj.target != ct.TYPE_NONE {
		_relater_collect_hierarchy_this_types(c, obj.target, out, depth + 1)
	}
	for bt in ct.object_base_types(&c.store, obj) {
		_relater_collect_hierarchy_this_types(c, bt, out, depth + 1)
	}
}

@(private = "file", require_results)
_relater_get_this_mapper :: proc(
	c: ^Checker,
	owner_id: ct.Type_Id,
	cached_mapper: ^ct.Mapper_Id,
	checked: ^bool,
) -> ct.Mapper_Id {
	if checked^ {
		return cached_mapper^
	}
	checked^ = true
	this_tps: [dynamic; 8]ct.Type_Id
	_relater_collect_hierarchy_this_types(c, owner_id, &this_tps)
	if len(this_tps) == 0 {
		return ct.MAPPER_ID_NONE
	}
	targets: [8]ct.Type_Id = ---
	for i in 0 ..< len(this_tps) {
		targets[i] = owner_id
	}
	m, err := ct.make_array_mapper(&c.store, this_tps[:], targets[:len(this_tps)])
	if err == nil {
		cached_mapper^ = m
	}
	return cached_mapper^
}

@(private = "file", require_results)
_relater_instantiate_this_in_type :: proc(
	c: ^Checker,
	t: ct.Type_Id,
	owner_id: ct.Type_Id,
	cached_mapper: ^ct.Mapper_Id,
	checked: ^bool,
) -> ct.Type_Id {
	if !_type_mentions_this_type(c, t, ct.TYPE_NONE, 0) {
		return t
	}
	m := _relater_get_this_mapper(c, owner_id, cached_mapper, checked)
	if m == ct.MAPPER_ID_NONE {
		return t
	}
	return instantiate_type(c, t, m)
}

@(private = "file", require_results)
_relater_instantiate_this_in_sig :: proc(
	c: ^Checker,
	sid: ct.Sig_Id,
	owner_id: ct.Type_Id,
	cached_mapper: ^ct.Mapper_Id,
	checked: ^bool,
) -> ct.Sig_Id {
	sig := ct.store_signature(&c.store, sid)
	if sig == nil {
		return sid
	}
	has_this := sig.this_param != ct.TYPE_NONE && _type_mentions_this_type(c, sig.this_param, ct.TYPE_NONE, 0)
	if !has_this {
		for prm in sig.params {
			if _type_mentions_this_type(c, prm.type_id, ct.TYPE_NONE, 0) {
				has_this = true
				break
			}
		}
	}
	if !has_this && _type_mentions_this_type(c, sig.return_type, ct.TYPE_NONE, 0) {
		has_this = true
	}
	if !has_this {
		return sid
	}
	m := _relater_get_this_mapper(c, owner_id, cached_mapper, checked)
	if m == ct.MAPPER_ID_NONE {
		return sid
	}
	return instantiate_signature(c, sid, m, true)
}

@(private = "file", require_results)
_prop_has_contravariant_this :: proc(c: ^Checker, t, this_t: ct.Type_Id, depth: int) -> bool {
	if depth > 3 || t == ct.TYPE_NONE {
		return false
	}
	switch ct.store_kind(&c.store, t) {
	case .Union:
		if u := ct.store_union(&c.store, t); u != nil {
			for m in u.types {
				if _prop_has_contravariant_this(c, m, this_t, depth + 1) {
					return true
				}
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, t); inter != nil {
			for m in inter.types {
				if _prop_has_contravariant_this(c, m, this_t, depth + 1) {
					return true
				}
			}
		}
	case .Object:
		if po := ct.store_object(&c.store, t); po != nil {
			for sid in ct.object_call_sigs(&c.store, po) {
				if sig := ct.store_signature(&c.store, sid); sig != nil && !sig.is_method {
					if sig.this_param != ct.TYPE_NONE && _type_mentions_this_type(c, sig.this_param, this_t, 0) {
						return true
					}
					for prm in sig.params {
						if _type_mentions_this_type(c, prm.type_id, this_t, 0) {
							return true
						}
					}
				}
			}
			for sid in ct.object_construct_sigs(&c.store, po) {
				if sig := ct.store_signature(&c.store, sid); sig != nil {
					for prm in sig.params {
						if _type_mentions_this_type(c, prm.type_id, this_t, 0) {
							return true
						}
					}
				}
			}
			t_args_raw := ct.object_type_args(&c.store, po)
			if len(t_args_raw) > 0 {
				// Copy type args before calling `get_type_param_variances` (which may grow `c.store.objects`).
				arg_stack: [8]ct.Type_Id = ---
				t_args, arg_heap := _stack_or_heap_copy(t_args_raw, arg_stack[:], c.heap_alloc)
				if len(t_args) != len(t_args_raw) {
					return true
				}
				defer if arg_heap {
					delete(t_args, c.heap_alloc)
				}
				target_sym := binder.SYMBOL_ID_NONE
				if po.target != ct.TYPE_NONE {
					if th := ct.store_header(&c.store, po.target); th != nil {
						target_sym = th.symbol
					}
				}
				var_mask: u64 = 0
				any_mentions := false
				for a, ai in t_args {
					if _type_mentions_this_type(c, a, this_t, 0) {
						any_mentions = true
						if ai < 64 {
							var_mask |= (u64(1) << uint(ai))
						} else {
							var_mask = ~u64(0)
						}
					}
				}
				if any_mentions {
					variances := get_type_param_variances(c, target_sym, var_mask) if target_sym != binder.SYMBOL_ID_NONE else nil
					for a, ai in t_args {
						if !_type_mentions_this_type(c, a, this_t, 0) {
							continue
						}
						if ai >= len(variances) {
							return true
						}
						vf := variances[ai]
						if (.Contravariant in vf) || (.Unmeasurable in vf) || (.Unreliable in vf) {
							return true
						}
						// Parameter is covariant/independent/bivariant: still recurse into `a` in case
						// `a` itself contains a contravariant `this` (e.g. `Box<(x: this) => void>`).
						if _prop_has_contravariant_this(c, a, this_t, depth + 1) {
							return true
						}
					}
				}
			}
		}
	case .Intrinsic, .Literal, .Unique_Symbol, .Type_Parameter, .Tuple, .Index, .Indexed_Access, .Conditional, .Mapped, .Substitution, .Template_Literal, .String_Mapping:
	}
	return false
}

@(private = "file", require_results)
_target_decl_blocks_base_shortcut :: proc(c: ^Checker, t_decl: ct.Type_Id) -> bool {
	t_decl_obj := ct.store_object(&c.store, t_decl)
	if t_decl_obj == nil || t_decl_obj.this_type == ct.TYPE_NONE {
		return false
	}
	if .Members_Resolved not_in ct.store_object_flags(&c.store, t_decl) {
		if c.members_resolving_depth > 0 {
			return true
		}
		ensure_object_members_resolved(c, t_decl)
		if .Members_Resolved not_in ct.store_object_flags(&c.store, t_decl) {
			return true
		}
		t_decl_obj = ct.store_object(&c.store, t_decl)
		if t_decl_obj == nil {
			return true
		}
	}
	// Match any polymorphic `this` type parameter (`this_t = TYPE_NONE`), including inherited base `this_type`s.
	for sid in ct.object_call_sigs(&c.store, t_decl_obj) {
		if sig := ct.store_signature(&c.store, sid); sig != nil && !sig.is_method {
			if sig.this_param != ct.TYPE_NONE && _type_mentions_this_type(c, sig.this_param, ct.TYPE_NONE, 0) {
				return true
			}
			for prm in sig.params {
				if _type_mentions_this_type(c, prm.type_id, ct.TYPE_NONE, 0) {
					return true
				}
			}
		}
	}
	for sid in ct.object_construct_sigs(&c.store, t_decl_obj) {
		if sig := ct.store_signature(&c.store, sid); sig != nil {
			for prm in sig.params {
				if _type_mentions_this_type(c, prm.type_id, ct.TYPE_NONE, 0) {
					return true
				}
			}
		}
	}
	for p in ct.object_props(&c.store, t_decl_obj) {
		if .Method in p.flags {
			continue
		}
		if _prop_has_contravariant_this(c, p.type_id, ct.TYPE_NONE, 0) {
			return true
		}
	}
	for idx in ct.object_index_infos(&c.store, t_decl_obj) {
		if _prop_has_contravariant_this(c, idx.value_type, ct.TYPE_NONE, 0) {
			return true
		}
	}
	return false
}

// Fast-path relation via declared `extends` heritage chain (without materializing all methods of `source`).
// Only returns `(.True/.Maybe, true)` on positive proof; falls back to structural comparison on `.False`.
@(private = "file", require_results)
_try_relate_via_base_type :: proc(
	c: ^Checker,
	source, target: ct.Type_Id,
	kind: Relation_Kind,
) -> (ct.Ternary, bool, bool) {
	// Fast O(1) pre-check: if `source`'s declaration has no `extends` bases, bail immediately
	// without touching `target`, canonical symbols, or scanning `t_decl` members!
	sh0 := ct.store_header(&c.store, source)
	if sh0 == nil || sh0.kind != .Object {
		return .Unknown, false, false
	}
	s0_owner := source
	if .Reference in sh0.object_flags {
		if s0_obj := ct.store_object(&c.store, source); s0_obj != nil && s0_obj.target != ct.TYPE_NONE {
			s0_owner = s0_obj.target
		} else {
			return .Unknown, false, false
		}
	} else if sh0.symbol == binder.SYMBOL_ID_NONE {
		return .Unknown, false, false
	}
	ensure_object_members_resolved(c, s0_owner)
	if s0_bobj := ct.store_object(&c.store, s0_owner); s0_bobj == nil || len(ct.object_base_types(&c.store, s0_bobj)) == 0 {
		return .Unknown, false, false
	}

	th := ct.store_header(&c.store, target)
	if th == nil || th.symbol == binder.SYMBOL_ID_NONE {
		return .Unknown, false, false
	}
	t_can := binder.get_canonical_symbol(c.pb, th.symbol)
	if t_can == binder.SYMBOL_ID_NONE {
		return .Unknown, false, false
	}

	t_decl := target
	if .Reference in th.object_flags {
		if tobj := ct.store_object(&c.store, target); tobj != nil && tobj.target != ct.TYPE_NONE {
			t_decl = tobj.target
		}
	}
	checked_t_this := false

	s0_is_class := .Class in ct.store_object_flags(&c.store, s0_owner)

	// Small stack-allocated BFS over `source`'s `extends` base chain (max 16 visited).
	queue: [16]ct.Type_Id = ---
	q_depth: [16]u8 = ---
	q_head := 0
	q_tail := 1
	queue[0] = source
	q_depth[0] = 0

	for q_head < q_tail {
		cur := queue[q_head]
		cur_depth := q_depth[q_head]
		q_head += 1

		ch := ct.store_header(&c.store, cur)
		if ch == nil || ch.kind != .Object {
			continue
		}

		base_owner := cur
		ref_mapper := ct.MAPPER_ID_NONE
		if .Reference in ch.object_flags {
			if cobj := ct.store_object(&c.store, cur); cobj != nil && cobj.target != ct.TYPE_NONE {
				base_owner = cobj.target
				ensure_object_members_resolved(c, base_owner)
				ref_mapper = _build_base_ref_mapper(c, cur, base_owner)
			} else {
				continue
			}
		} else {
			if ch.symbol == binder.SYMBOL_ID_NONE {
				continue
			}
			ensure_object_members_resolved(c, base_owner)
		}

		bobj := ct.store_object(&c.store, base_owner)
		b_bases := ct.object_base_types(&c.store, bobj)
		if bobj == nil || len(b_bases) == 0 {
			continue
		}

		n_bases := len(b_bases)
		for bi in 0 ..< n_bases {
			raw_b := ct.object_base_types(&c.store, ct.store_object(&c.store, base_owner))[bi]
			if raw_b == ct.TYPE_NONE || raw_b == cur {
				continue
			}
			inst_b := instantiate_type(c, raw_b, ref_mapper) if ref_mapper != ct.MAPPER_ID_NONE else raw_b
			if inst_b == ct.TYPE_NONE || inst_b == source {
				continue
			}

			if inst_b == target {
				if !checked_t_this {
					checked_t_this = true
					if _target_decl_blocks_base_shortcut(c, t_decl) {
						return .Unknown, false, false
					}
				}
				// Class inheritance is NOT transitive when intermediate classes override members
				// (e.g. `C.foo(x: number)` <- `D.foo()` <- `E.foo(x?: string)` or `D.x: any` <- `E.x: string`).
				// Relate ONLY overridden target properties under coinductive `(source, target)` guard,
				// skipping all unchanged inherited methods.
				if s0_is_class && cur_depth >= 1 {
					is_root := _is_relater_root(&c.relater)
					saved_maybe := len(c.relater.maybe_keys)
					saved_unreliable := c.relater.had_unreliable_cutoff
					_relater_push_pair(c, source, target)
					r := _relate_class_overridden_props(c, source, s0_owner, target, t_decl, kind)
					_relater_pop_pair(c)
					if r == .False {
						if is_root {
							clear(&c.relater.maybe_keys)
							c.relater.had_unreliable_cutoff = false
						} else {
							if len(c.relater.maybe_keys) > saved_maybe {
								resize(&c.relater.maybe_keys, saved_maybe)
							}
							c.relater.had_unreliable_cutoff = saved_unreliable
						}
						return .Unknown, false, false
					}
					unreliable := c.relater.had_unreliable_cutoff
					was_maybe := r == .Maybe
					if is_root {
						clear(&c.relater.maybe_keys)
						c.relater.had_unreliable_cutoff = false
						if r == .Maybe {
							return .True, true, !unreliable
						}
					}
					return r, true, !(was_maybe && unreliable)
				}
				return .True, true, true
			}

			bh := ct.store_header(&c.store, inst_b)
			if bh != nil && bh.kind == .Object && bh.symbol != binder.SYMBOL_ID_NONE {
				b_can := binder.get_canonical_symbol(c.pb, bh.symbol)
				if b_can == t_can {
					if !checked_t_this {
						checked_t_this = true
						if _target_decl_blocks_base_shortcut(c, t_decl) {
							return .Unknown, false, false
						}
					}
					is_root := _is_relater_root(&c.relater)
					saved_maybe := len(c.relater.maybe_keys)
					saved_unreliable := c.relater.had_unreliable_cutoff
					_relater_push_pair(c, source, target)
					r := _relate_types(c, inst_b, target, kind, false)
					if r != .False && s0_is_class && cur_depth >= 1 {
						r_ov := _relate_class_overridden_props(c, source, s0_owner, target, t_decl, kind)
						r = ct.ternary_and(r, r_ov)
					}
					_relater_pop_pair(c)
					if r != .False {
						unreliable := c.relater.had_unreliable_cutoff
						was_maybe := r == .Maybe
						if is_root {
							clear(&c.relater.maybe_keys)
							c.relater.had_unreliable_cutoff = false
							if r == .Maybe {
								return .True, true, !unreliable
							}
						}
						return r, true, !(was_maybe && unreliable)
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
					continue
				}
			}

			if q_tail < len(queue) {
				seen := false
				for qi in 0 ..< q_tail {
					if queue[qi] == inst_b {
						seen = true
						break
					}
				}
				if !seen {
					queue[q_tail] = inst_b
					q_depth[q_tail] = cur_depth + 1
					q_tail += 1
				}
			}
		}
	}

	return .Unknown, false, false
}

// Fast O(1) AST check: return `(decl_id, can_sym, is_ref, true)` iff `id` is a named pure interface
// (or Type_Reference to one) whose merged declarations have ZERO own members/signatures and EXACTLY 1 `extends` clause.
@(private = "file", require_results)
_empty_single_extends_interface_decl :: proc(
	c: ^Checker,
	id: ct.Type_Id,
) -> (decl_id: ct.Type_Id, can_sym: binder.Symbol_Id, is_ref: bool, ok: bool) {
	h := ct.store_header(&c.store, id)
	if h == nil || h.kind != .Object {
		return ct.TYPE_NONE, binder.SYMBOL_ID_NONE, false, false
	}
	decl_id = id
	is_ref = .Reference in h.object_flags
	if is_ref {
		obj := ct.store_object(&c.store, id)
		if obj == nil || obj.target == ct.TYPE_NONE {
			return ct.TYPE_NONE, binder.SYMBOL_ID_NONE, false, false
		}
		decl_id = obj.target
	}
	dh := ct.store_header(&c.store, decl_id)
	if dh == nil || dh.kind != .Object || (.Interface not_in dh.object_flags) || (.Class in dh.object_flags) ||
		dh.symbol == binder.SYMBOL_ID_NONE {
		return ct.TYPE_NONE, binder.SYMBOL_ID_NONE, false, false
	}
	// Fast O(1) rejection for already-resolved interfaces that do not have exactly 1 base type
	// (eliminates symbol/AST lookup for 95%+ of interfaces on the hot path!).
	if .Members_Resolved in dh.object_flags {
		dobj := ct.store_object(&c.store, decl_id)
		if dobj == nil || len(ct.object_base_types(&c.store, dobj)) != 1 {
			return ct.TYPE_NONE, binder.SYMBOL_ID_NONE, false, false
		}
	}
	can_sym = binder.get_canonical_symbol(c.pb, dh.symbol)
	if can_sym == binder.SYMBOL_ID_NONE {
		return ct.TYPE_NONE, binder.SYMBOL_ID_NONE, false, false
	}
	sym := binder.get_symbol(c.pb, can_sym)
	if sym == nil || (.Class in sym.flags) {
		return ct.TYPE_NONE, binder.SYMBOL_ID_NONE, false, false
	}
	extends_count := 0
	it := binder.symbol_decl_iter(c.pb, sym)
	for ref in binder.symbol_decl_next(&it) {
		f := binder.get_file(c.pb, ref.file)
		if f == nil || int(ref.node) >= len(f.nodes) {
			return ct.TYPE_NONE, binder.SYMBOL_ID_NONE, false, false
		}
		d, is_iface := f.nodes[ref.node].(^ast.Ts_Interface_Declaration)
		if !is_iface || d == nil {
			return ct.TYPE_NONE, binder.SYMBOL_ID_NONE, false, false
		}
		if d.body != nil && len(d.body.body) > 0 {
			return ct.TYPE_NONE, binder.SYMBOL_ID_NONE, false, false
		}
		extends_count += len(d.extends)
		if extends_count > 1 {
			return ct.TYPE_NONE, binder.SYMBOL_ID_NONE, false, false
		}
	}
	if extends_count != 1 {
		return ct.TYPE_NONE, binder.SYMBOL_ID_NONE, false, false
	}
	return decl_id, can_sym, is_ref, true
}

// General TS sibling empty-interface shared-generic-base fast path:
// When `source` (`interface A extends Base<X> {}`) and `target` (`interface B extends Base<Y> {}`)
// are distinct empty interfaces that both inherit from the exact same single generic base `Base`,
// relate their instantiated bases `Base<X>` vs `Base<Y>` directly (hitting O(1) variance!).
@(private = "file", require_results)
_try_relate_sibling_empty_interfaces :: proc(
	c: ^Checker,
	source, target: ct.Type_Id,
	kind: Relation_Kind,
) -> (ct.Ternary, bool, bool) {
	s_decl, s_can, s_is_ref, s_ok := _empty_single_extends_interface_decl(c, source)
	if !s_ok {
		return .Unknown, false, false
	}
	t_decl, t_can, t_is_ref, t_ok := _empty_single_extends_interface_decl(c, target)
	if !t_ok || s_can == t_can {
		return .Unknown, false, false
	}

	ensure_object_members_resolved(c, s_decl)
	ensure_object_members_resolved(c, t_decl)

	s_obj := ct.store_object(&c.store, s_decl)
	t_obj := ct.store_object(&c.store, t_decl)
	if s_obj == nil || t_obj == nil {
		return .Unknown, false, false
	}
	s_bases := ct.object_base_types(&c.store, s_obj)
	t_bases := ct.object_base_types(&c.store, t_obj)
	if len(s_bases) != 1 || len(t_bases) != 1 {
		return .Unknown, false, false
	}
	raw_s_base := s_bases[0]
	raw_t_base := t_bases[0]
	if raw_s_base == ct.TYPE_NONE || raw_t_base == ct.TYPE_NONE {
		return .Unknown, false, false
	}
	sbh := ct.store_header(&c.store, raw_s_base)
	tbh := ct.store_header(&c.store, raw_t_base)
	if sbh == nil || tbh == nil || sbh.kind != .Object || tbh.kind != .Object ||
		(.Reference not_in sbh.object_flags) || (.Reference not_in tbh.object_flags) {
		return .Unknown, false, false
	}
	sb_obj := ct.store_object(&c.store, raw_s_base)
	tb_obj := ct.store_object(&c.store, raw_t_base)
	if sb_obj == nil || tb_obj == nil || sb_obj.target == ct.TYPE_NONE || sb_obj.target != tb_obj.target {
		return .Unknown, false, false
	}
	shared_base_target := sb_obj.target
	if _target_decl_blocks_base_shortcut(c, shared_base_target) {
		return .Unknown, false, false
	}

	inst_s_base := raw_s_base
	if s_is_ref {
		if s_mapper := _build_base_ref_mapper(c, source, s_decl); s_mapper != ct.MAPPER_ID_NONE {
			inst_s_base = instantiate_type(c, raw_s_base, s_mapper)
		}
	}
	inst_t_base := raw_t_base
	if t_is_ref {
		if t_mapper := _build_base_ref_mapper(c, target, t_decl); t_mapper != ct.MAPPER_ID_NONE {
			inst_t_base = instantiate_type(c, raw_t_base, t_mapper)
		}
	}
	if inst_s_base == ct.TYPE_NONE || inst_t_base == ct.TYPE_NONE ||
		inst_s_base == source || inst_t_base == target {
		return .Unknown, false, false
	}

	is_root := _is_relater_root(&c.relater)
	_relater_push_pair(c, source, target)
	r := _relate_types(c, inst_s_base, inst_t_base, kind, false)
	_relater_pop_pair(c)

	unreliable := c.relater.had_unreliable_cutoff
	was_maybe := r == .Maybe
	if is_root {
		clear(&c.relater.maybe_keys)
		c.relater.had_unreliable_cutoff = false
		if r == .Maybe {
			return .True, true, !unreliable
		}
	}
	return r, true, !(was_maybe && unreliable)
}

@(private = "package", require_results)
_recursion_identity_target :: proc "contextless" (c: ^Checker, t_in: ct.Type_Id) -> ct.Type_Id {
	t := t_in
	for _ in 0 ..< 8 {
		h := ct.store_header(&c.store, t)
		if h == nil {
			return t
		}
		if h.kind == .Indexed_Access {
			if ia := ct.store_indexed_access(&c.store, t); ia != nil {
				t = ia.object_type
				continue
			}
		}
		if h.kind == .Substitution {
			if sub := ct.store_substitution(&c.store, t); sub != nil {
				t = sub.base_type
				continue
			}
		}
		break
	}
	return t
}

// Canonical identity key for recursion detection: distinguishes generic instantiations
// originating from the same generic interface/class/mapped/conditional declaration.
@(private = "package", require_results)
_recursion_identity_key :: proc "contextless" (c: ^Checker, t: ct.Type_Id) -> (u64, bool) {
	h := ct.store_header(&c.store, t)
	if h == nil {
		return 0, false
	}
	#partial switch h.kind {
	case .Object:
		obj := ct.store_object(&c.store, t)
		if obj == nil {
			return 0, false
		}
		if (.Reference in h.object_flags) && obj.target != ct.TYPE_NONE {
			if th := ct.store_header(&c.store, obj.target); th != nil && th.symbol != binder.SYMBOL_ID_NONE {
				return (u64(1) << 56) | u64(th.symbol), true
			}
			return (u64(1) << 56) | u64(obj.target), true
		}
		if h.symbol != binder.SYMBOL_ID_NONE {
			return (u64(1) << 56) | u64(h.symbol), true
		}
		if obj.decl != binder.NODE_REF_NONE && obj.decl.node != 0 {
			return (u64(3) << 56) | (u64(obj.decl.file) << 32) | u64(obj.decl.node), true
		}
	case .Mapped:
		if md := ct.store_mapped(&c.store, t); md != nil && md.decl != binder.NODE_REF_NONE && md.decl.node != 0 {
			return (u64(4) << 56) | (u64(md.decl.file) << 32) | u64(md.decl.node), true
		}
	case .Conditional:
		if cd := ct.store_conditional(&c.store, t); cd != nil && cd.decl != binder.NODE_REF_NONE && cd.decl.node != 0 {
			return (u64(5) << 56) | (u64(cd.decl.file) << 32) | u64(cd.decl.node), true
		}
	}
	return 0, false
}

// Fast-path relation for two generic instantiations sharing `target_type` (e.g. `Tree<Sub>` vs `Tree<Base>`
// or raw generic shell `ZodError` vs `ZodError<any>`).
// Returns `(result, true)` if variance definitively decides the relation, or `(.Unknown, false)` to fall back structurally.
@(private = "file", require_results)
_relate_same_target_via_variance :: proc(
	c: ^Checker,
	src_args_in, tgt_args_in: []ct.Type_Id,
	target_type: ct.Type_Id,
	kind: Relation_Kind,
) -> (ct.Ternary, bool) {
	th := ct.store_header(&c.store, target_type)
	if th == nil || th.symbol == binder.SYMBOL_ID_NONE {
		return .Unknown, false
	}

	// Pre-filter identical args BEFORE copying or probing variance:
	// - If ALL args are identical, immediately return `.True, true` (zero variance probing!).
	// - Otherwise measure variance ONLY for differing parameter indices (`needed_mask`).
	n_raw := min(len(src_args_in), len(tgt_args_in))
	if n_raw == 0 || len(src_args_in) != len(tgt_args_in) {
		return .Unknown, false
	}
	needed_mask: u64 = 0
	all_equal := true
	for i in 0 ..< n_raw {
		if src_args_in[i] != tgt_args_in[i] {
			all_equal = false
			if i < 64 {
				needed_mask |= (u64(1) << uint(i))
			} else {
				needed_mask = ~u64(0)
			}
		}
	}
	if all_equal {
		return .True, true
	}

	// Copy type arguments BEFORE `_get_type_param_variances_ex` because variance probing may grow store arrays.
	s_stack: [8]ct.Type_Id = ---
	t_stack: [8]ct.Type_Id = ---
	s_args, s_heap := _stack_or_heap_copy(src_args_in[:n_raw], s_stack[:], c.heap_alloc)
	t_args, t_heap := _stack_or_heap_copy(tgt_args_in[:n_raw], t_stack[:], c.heap_alloc)
	if len(s_args) != n_raw || len(t_args) != n_raw {
		if s_heap {
			delete(s_args, c.heap_alloc)
		}
		if t_heap {
			delete(t_args, c.heap_alloc)
		}
		return .Unknown, false
	}
	defer {
		if s_heap {
			delete(s_args, c.heap_alloc)
		}
		if t_heap {
			delete(t_args, c.heap_alloc)
		}
	}

	variances, has_explicit := _get_type_param_variances_ex(c, th.symbol, needed_mask)
	if len(variances) == 0 {
		return .Unknown, false
	}
	n := min(n_raw, len(variances))
	if n == 0 {
		return .Unknown, false
	}

	result := ct.Ternary.True
	for i in 0 ..< n {
		if s_args[i] == t_args[i] {
			continue
		}
		vf := variances[i]
		base_v := vf & VARIANCE_MASK_BASE
		s_arg := s_args[i]
		t_arg := t_args[i]
		arg_r := ct.Ternary.False

		// Exact `tsgo` variance relation (`relater.go:3955-3994`):
		// 1. `.Unmeasurable`: test identity first (so structurally identical args like
		//    `Transaction<DB> <: Transaction<DB>` succeed in O(1) without expanding 70 methods);
		//    only bail to structural comparison when identity fails.
		// 2. `.Unreliable`: STILL run the variance check; succeed in O(1) if all params pass,
		//    and fall back to structural comparison ONLY on failure.
		if .Unmeasurable in vf {
			arg_r = _relate_types(c, s_arg, t_arg, .Identity, false)
		} else if base_v == {.Independent} {
			continue
		} else if kind == .Identity {
			arg_r = _relate_types(c, s_arg, t_arg, .Identity, false)
		} else if base_v == {.Covariant} {
			arg_r = _relate_types(c, s_arg, t_arg, kind, false)
		} else if base_v == {.Contravariant} {
			arg_r = _relate_types(c, t_arg, s_arg, kind, false)
		} else if base_v == {.Covariant, .Contravariant} {
			// Invariant: requires BOTH A <: B and B <: A!
			r1 := _relate_types(c, s_arg, t_arg, kind, false)
			if r1 != .False {
				r2 := _relate_types(c, t_arg, s_arg, kind, false)
				arg_r = ct.ternary_and(r1, r2)
			}
		} else {
			// Bivariant (`{}`): succeeds if A <: B OR B <: A.
			r1 := _relate_types(c, s_arg, t_arg, kind, false)
			if r1 != .False {
				arg_r = r1
			} else {
				arg_r = _relate_types(c, t_arg, s_arg, kind, false)
			}
		}

		if arg_r == .False {
			// Explicit TS 4.7 `in`/`out`/`in out` annotations are authoritative even if structurally compatible.
			if has_explicit {
				return .False, true
			}
			// Exact `tsgo` fast-fail (`relater.go:3303-3330`):
			// Allow structural fallback ONLY if any differing parameter is Unmeasurable/Unreliable,
			// or has a covariant `void` target argument, or (when reporting errors) is invariant so
			// structural comparison can produce crisp property mismatch elaborations.
			allows_structural := (.Unmeasurable in vf) || (.Unreliable in vf)
			has_invariant := false
			if !allows_structural {
				for j in 0 ..< n {
					if s_args[j] == t_args[j] {
						continue
					}
					vj := variances[j]
					if (.Unmeasurable in vj) || (.Unreliable in vj) {
						allows_structural = true
						break
					}
					bvj := vj & VARIANCE_MASK_BASE
					if bvj == {.Covariant} && _type_includes_void(c, t_args[j]) {
						allows_structural = true
						break
					}
					if bvj == {.Contravariant} && _is_contravariant_rest_tuple_candidate(c, s_args[j]) {
						allows_structural = true
						break
					}
					if bvj == {.Covariant, .Contravariant} {
						has_invariant = true
					}
				}
			}
			if allows_structural || (c.relater.report_errors && has_invariant) {
				return .Unknown, false
			}
			return .False, true
		}
		result = ct.ternary_and(result, arg_r)
	}

	return result, true
}

@(private = "file", require_results)
_relate_same_alias_via_variance :: proc(
	c: ^Checker,
	alias_sym: binder.Symbol_Id,
	src_args_in, tgt_args_in: []ct.Type_Id,
	kind: Relation_Kind,
) -> (ct.Ternary, bool) {
	n_raw := min(len(src_args_in), len(tgt_args_in))
	if n_raw == 0 || len(src_args_in) != len(tgt_args_in) {
		return .Unknown, false
	}
	needed_mask: u64 = 0
	all_equal := true
	for i in 0 ..< n_raw {
		if src_args_in[i] != tgt_args_in[i] {
			all_equal = false
			if i < 64 {
				needed_mask |= (u64(1) << uint(i))
			} else {
				needed_mask = ~u64(0)
			}
		}
	}
	if all_equal {
		return .True, true
	}

	s_stack: [8]ct.Type_Id = ---
	t_stack: [8]ct.Type_Id = ---
	s_args, s_heap := _stack_or_heap_copy(src_args_in[:n_raw], s_stack[:], c.heap_alloc)
	t_args, t_heap := _stack_or_heap_copy(tgt_args_in[:n_raw], t_stack[:], c.heap_alloc)
	if len(s_args) != n_raw || len(t_args) != n_raw {
		if s_heap {
			delete(s_args, c.heap_alloc)
		}
		if t_heap {
			delete(t_args, c.heap_alloc)
		}
		return .Unknown, false
	}
	defer {
		if s_heap {
			delete(s_args, c.heap_alloc)
		}
		if t_heap {
			delete(t_args, c.heap_alloc)
		}
	}

	variances, has_explicit := _get_alias_type_param_variances_ex(c, alias_sym, needed_mask)
	if len(variances) == 0 {
		return .Unknown, false
	}
	n := min(n_raw, len(variances))
	if n == 0 {
		return .Unknown, false
	}

	result := ct.Ternary.True
	for i in 0 ..< n {
		if s_args[i] == t_args[i] {
			continue
		}
		vf := variances[i]
		base_v := vf & VARIANCE_MASK_BASE
		s_arg := s_args[i]
		t_arg := t_args[i]
		arg_r := ct.Ternary.False

		if .Unmeasurable in vf {
			arg_r = _relate_types(c, s_arg, t_arg, .Identity, false)
		} else if base_v == {.Independent} {
			// Never treat an `.Unreliable` `.Independent` result as `.True` without structural
			// verification (only verified zero-usage in the structural walk skips the argument).
			if .Unreliable in vf {
				return .Unknown, false
			}
			continue
		} else if base_v == {.Covariant} {
			arg_r = _relate_types(c, s_arg, t_arg, kind, false)
		} else if base_v == {.Contravariant} {
			arg_r = _relate_types(c, t_arg, s_arg, kind, false)
		} else if base_v == {.Covariant, .Contravariant} {
			r1 := _relate_types(c, s_arg, t_arg, kind, false)
			if r1 != .False {
				r2 := _relate_types(c, t_arg, s_arg, kind, false)
				arg_r = ct.ternary_and(r1, r2)
			}
		} else {
			r1 := _relate_types(c, s_arg, t_arg, kind, false)
			if r1 != .False {
				arg_r = r1
			} else {
				arg_r = _relate_types(c, t_arg, s_arg, kind, false)
			}
		}

		if arg_r == .False {
			if has_explicit {
				return .False, true
			}
			// Non-explicit alias variance is `.Unreliable`: fall back cleanly to structural comparison!
			return .Unknown, false
		}
		result = ct.ternary_and(result, arg_r)
	}
	return result, true
}

@(private = "file", require_results)
_relate_deferred_conditionals :: proc(
	c: ^Checker,
	source, target: ct.Type_Id,
	kind: Relation_Kind,
) -> (result: ct.Ternary) {
	sc := ct.store_conditional(&c.store, source)
	tc := ct.store_conditional(&c.store, target)
	if sc == nil || tc == nil {
		return .False
	}
	s_data := sc^
	t_data := tc^

	if s_data.decl != binder.NODE_REF_NONE && s_data.decl == t_data.decl &&
		(s_data.mapper == t_data.mapper || _mappers_structurally_equal(c, s_data.mapper, t_data.mapper, 0)) {
		return .True
	}

	if s_data.is_distributive != t_data.is_distributive {
		return .False
	}

	// Roll back coinductive `maybe_keys` and `had_unreliable_cutoff` on EVERY `.False` return
	// so failed speculative deferred-conditional probes never poison subsequent relation checks.
	saved_maybe := len(c.relater.maybe_keys)
	saved_unreliable := c.relater.had_unreliable_cutoff
	defer if result == .False {
		if len(c.relater.maybe_keys) > saved_maybe {
			resize(&c.relater.maybe_keys, saved_maybe)
		}
		c.relater.had_unreliable_cutoff = saved_unreliable
	}

	res := ct.Ternary.True

	// 1. Bidirectional checkType relation BEFORE expensive `infer` inference on `extends`.
	s_check := instantiate_type(c, s_data.check_type, s_data.mapper)
	t_check := instantiate_type(c, t_data.check_type, t_data.mapper)
	if s_check != t_check {
		chk_maybe := len(c.relater.maybe_keys)
		chk_unreliable := c.relater.had_unreliable_cutoff
		r_chk := _relate_types(c, s_check, t_check, kind, false)
		if r_chk == .False {
			if len(c.relater.maybe_keys) > chk_maybe {
				resize(&c.relater.maybe_keys, chk_maybe)
			}
			c.relater.had_unreliable_cutoff = chk_unreliable
			r_chk = _relate_types(c, t_check, s_check, kind, false)
			if r_chk == .False {
				return .False
			}
		}
		res = ct.ternary_and(res, r_chk)
	}

	// 2. Mirrors `tsgo` `relater.go:3755-3776`:
	//    Instantiate `extends` types; if `source` has `infer` params, infer them from `t_ext`
	//    against `s_ext` and instantiate `s_ext` (and later `s_true`) with the inferred mapper.
	t_ext := instantiate_type(c, t_data.extends_type, t_data.mapper)
	s_ext: ct.Type_Id
	infer_mapper := ct.MAPPER_ID_NONE
	if len(s_data.infer_params) > 0 {
		inf_stack: [8]ct.Type_Id = ---
		inf_params, inf_heap := _stack_or_heap_copy(s_data.infer_params, inf_stack[:], c.heap_alloc)
		defer if inf_heap {
			delete(inf_params, c.heap_alloc)
		}
		if len(inf_params) != len(s_data.infer_params) {
			return .False
		}
		pat_mapper := s_data.mapper
		if pat_mapper != ct.MAPPER_ID_NONE {
			id_inf_mapper, _ := ct.make_shadow_array_mapper(&c.store, inf_params, inf_params)
			pat_mapper, _ = ct.merge_mappers(&c.store, id_inf_mapper, s_data.mapper)
		}
		s_ext = instantiate_type(c, s_data.extends_type, pat_mapper)

		n_inf := len(inf_params)
		infos_stack: [8]Inference_Info
		infos: []Inference_Info
		infos_heap := false
		if n_inf <= len(infos_stack) {
			infos = infos_stack[:n_inf]
		} else {
			ib, i_err := make([]Inference_Info, n_inf, c.heap_alloc)
			if i_err != nil {
				return .False
			}
			infos = ib
			infos_heap = true
		}
		defer {
			for &info in infos {
				delete(info.candidates)
				delete(info.contra_candidates)
			}
			if infos_heap {
				delete(infos, c.heap_alloc)
			}
		}
		for tp, i in inf_params {
			tpd := ct.store_type_param(&c.store, tp)
			is_const := tpd != nil && tpd.is_const
			infos[i] = Inference_Info{
				type_param     = tp,
				priority       = INFERENCE_PRIORITY_MAX,
				top_level      = true,
				is_const_param = is_const,
				prefer_literal = is_const,
				implied_arity  = -1,
			}
		}
		_infer_types_entry(c, infos, t_ext, s_ext, u16(Inference_Priority.Direct), false)

		vals_stack: [8]ct.Type_Id = ---
		inferred_vals, vals_heap := _stack_or_heap_alloc(ct.Type_Id, vals_stack[:], n_inf, c.heap_alloc)
		defer if vals_heap {
			delete(inferred_vals, c.heap_alloc)
		}
		if len(inferred_vals) != n_inf {
			return .False
		}
		for &info, i in infos {
			cov_t := ct.TYPE_NONE
			if len(info.candidates) == 1 {
				cov_t = info.candidates[0]
			} else if len(info.candidates) > 1 {
				cov_t, _ = ct.make_union(&c.store, info.candidates[:])
			}
			contra_t := ct.TYPE_NONE
			if len(info.contra_candidates) == 1 {
				contra_t = info.contra_candidates[0]
			} else if len(info.contra_candidates) > 1 {
				contra_t, _ = ct.make_intersection(&c.store, info.contra_candidates[:])
			}
			resolved := ct.TYPE_NONE
			if cov_t == ct.TYPE_NONE {
				resolved = contra_t
			} else if contra_t == ct.TYPE_NONE {
				resolved = cov_t
			} else if (ct.store_flags(&c.store, cov_t) & ct.Type_Flags{.Never, .Any}) == {} {
				matches_contra := false
				for cc in info.contra_candidates {
					p_maybe := len(c.relater.maybe_keys)
					p_unrel := c.relater.had_unreliable_cutoff
					pr := _relate_types(c, cov_t, cc, .Assignable, false)
					if pr != .False {
						matches_contra = true
						break
					}
					if len(c.relater.maybe_keys) > p_maybe {
						resize(&c.relater.maybe_keys, p_maybe)
					}
					c.relater.had_unreliable_cutoff = p_unrel
				}
				resolved = cov_t if matches_contra else contra_t
			} else {
				resolved = contra_t
			}
			if resolved == ct.TYPE_NONE {
				resolved = ct.TYPE_UNKNOWN
			} else if tpd := ct.store_type_param(&c.store, info.type_param); tpd != nil && tpd.constraint != ct.TYPE_NONE {
				con := instantiate_type(c, tpd.constraint, pat_mapper)
				if con != ct.TYPE_NONE && con != ct.TYPE_ANY && con != ct.TYPE_UNKNOWN {
					p_maybe := len(c.relater.maybe_keys)
					p_unrel := c.relater.had_unreliable_cutoff
					pr := _relate_types(c, resolved, con, .Assignable, false)
					if pr == .False {
						if len(c.relater.maybe_keys) > p_maybe {
							resize(&c.relater.maybe_keys, p_maybe)
						}
						c.relater.had_unreliable_cutoff = p_unrel
						return .False
					}
					res = ct.ternary_and(res, pr)
				}
			}
			inferred_vals[i] = resolved
		}
		if m, m_err := ct.make_array_mapper(&c.store, inf_params, inferred_vals); m_err == nil {
			infer_mapper = m
			s_ext = instantiate_type(c, s_ext, infer_mapper)
		}
	} else {
		s_ext = instantiate_type(c, s_data.extends_type, s_data.mapper)
	}

	r_ext := _relate_types(c, s_ext, t_ext, .Identity, false)
	if r_ext == .False {
		return .False
	}
	res = ct.ternary_and(res, r_ext)

	// 3. Relate instantiated true and false branches under `kind`.
	s_true := get_conditional_true_type(c, source)
	if infer_mapper != ct.MAPPER_ID_NONE {
		s_true = instantiate_type(c, s_true, infer_mapper)
	}
	t_true := get_conditional_true_type(c, target)
	rt := _relate_types(c, s_true, t_true, kind, false)
	if rt == .False {
		return .False
	}
	res = ct.ternary_and(res, rt)

	s_false := get_conditional_false_type(c, source)
	t_false := get_conditional_false_type(c, target)
	rf := _relate_types(c, s_false, t_false, kind, false)
	if rf == .False {
		return .False
	}
	return ct.ternary_and(res, rf)
}

@(private = "file")
_push_mismatch_prop :: #force_inline proc "contextless" (c: ^Checker, name: str.Atom) {
	if c.relater.prop_path_depth < len(c.relater.prop_path_stack) {
		c.relater.prop_path_stack[c.relater.prop_path_depth] = name
	}
	c.relater.prop_path_depth += 1
}

@(private = "file")
_pop_mismatch_prop :: #force_inline proc "contextless" (c: ^Checker) {
	if c.relater.prop_path_depth > 0 {
		c.relater.prop_path_depth -= 1
	}
}

@(private = "file")
_record_prop_mismatch :: proc "contextless" (
	c: ^Checker,
	src, tgt: ct.Type_Id,
	prop_name: str.Atom,
	missing: bool,
	priv: bool,
) {
	// Keep the deepest leaf failure so nested paths like `user.address.zip` are never overwritten by outer frames!
	if c.relater.mismatch.has_mismatch {
		return
	}
	info := Mismatch_Info{
		has_mismatch     = true,
		source           = src,
		target           = tgt,
		prop_name        = prop_name,
		missing_prop     = missing,
		private_mismatch = priv,
	}
	depth := min(c.relater.prop_path_depth, len(c.relater.prop_path_stack))
	start := 0
	if depth > 4 {
		start = depth - 4
	}
	idx := 0
	for i := start; i < depth && idx < 4; i += 1 {
		info.prop_path[idx] = c.relater.prop_path_stack[i]
		idx += 1
	}
	// If leaf prop_name was not already pushed (e.g. missing/optional/private prop), append it!
	if prop_name != str.ATOM_NONE && (idx == 0 || info.prop_path[idx - 1] != prop_name) {
		if idx < 4 {
			info.prop_path[idx] = prop_name
			idx += 1
		} else {
			info.prop_path[0] = info.prop_path[1]
			info.prop_path[1] = info.prop_path[2]
			info.prop_path[2] = info.prop_path[3]
			info.prop_path[3] = prop_name
		}
	}
	info.prop_path_len = u8(idx)
	c.relater.mismatch = info
}

@(private = "file", require_results)
_fmt_mismatch_path :: proc(c: ^Checker, m: ^Mismatch_Info) -> string {
	if m.prop_path_len == 0 {
		if m.prop_name == str.ATOM_NONE {
			return ""
		}
		return prop_display_name(c, m.prop_name)
	}
	if m.prop_path_len == 1 {
		return prop_display_name(c, m.prop_path[0])
	}
	total_len := int(m.prop_path_len) - 1
	for i in 0 ..< int(m.prop_path_len) {
		total_len += len(prop_display_name(c, m.prop_path[i]))
	}
	b, err := strings.builder_make(0, total_len, arena.allocator(&c.arena))
	if err != nil {
		return prop_display_name(c, m.prop_name)
	}
	for i in 0 ..< int(m.prop_path_len) {
		if i > 0 {
			strings.write_byte(&b, '.')
		}
		strings.write_string(&b, prop_display_name(c, m.prop_path[i]))
	}
	return strings.to_string(b)
}

// =============================================================================
// Deferred Homomorphic Mapped Type Helpers (`Partial<T>`, `Readonly<T>`, `Required<T>`)
// =============================================================================

@(private = "package", require_results)
_get_homomorphic_mapped_source :: proc(
	c: ^Checker,
	mapped_id: ct.Type_Id,
) -> (src: ct.Type_Id, orig_target: ct.Type_Id, ok: bool) {
	md := ct.store_mapped(&c.store, mapped_id)
	if md == nil || md.name_type != ct.TYPE_NONE {
		return ct.TYPE_NONE, ct.TYPE_NONE, false
	}
	if idx_t := ct.store_index_type(&c.store, md.constraint_type); idx_t != nil {
		orig := idx_t.target
		inst := instantiate_type(c, orig, md.mapper)
		return inst, orig, true
	}
	return ct.TYPE_NONE, ct.TYPE_NONE, false
}

@(private = "file", require_results)
_is_identity_homomorphic_template :: proc(
	c: ^Checker,
	md: ct.Mapped_Data,
	src: ct.Type_Id,
	orig_target: ct.Type_Id,
) -> bool {
	if md.template_type == ct.TYPE_NONE {
		return false
	}
	if ct.store_kind(&c.store, md.template_type) != .Indexed_Access {
		return false
	}
	ia := ct.store_indexed_access(&c.store, md.template_type)
	if ia == nil || ia.index_type != md.type_param {
		return false
	}
	if ia.object_type == orig_target {
		return true
	}
	if md.mapper != ct.MAPPER_ID_NONE {
		return instantiate_type(c, ia.object_type, md.mapper) == src
	}
	return false
}

@(private = "file", require_results)
_relate_deferred_homomorphic_mapped :: proc(
	c: ^Checker,
	source, target: ct.Type_Id,
	kind: Relation_Kind,
) -> (ct.Ternary, bool) {
	s_src, s_orig, s_ok := _get_homomorphic_mapped_source(c, source)
	t_src, t_orig, t_ok := _get_homomorphic_mapped_source(c, target)
	if !s_ok || !t_ok {
		return .False, false
	}
	smd := ct.store_mapped(&c.store, source)
	tmd := ct.store_mapped(&c.store, target)
	if smd == nil || tmd == nil {
		return .False, false
	}
	// Copy by value BEFORE `_is_identity_homomorphic_template` (which calls `instantiate_type` and may grow `c.store.mapped_types`).
	s_md := smd^
	t_md := tmd^
	if !_is_identity_homomorphic_template(c, s_md, s_src, s_orig) || !_is_identity_homomorphic_template(c, t_md, t_src, t_orig) {
		return .False, false
	}
	if kind == .Identity {
		if s_md.optional_mod != t_md.optional_mod || s_md.readonly_mod != t_md.readonly_mod {
			return .False, true
		}
		return _relate_types(c, s_src, t_src, .Identity, false), true
	}
	// Check optionality modifier monotonicity: target `-?` requires source `-?`; target unchanged rejects source `+?`.
	if t_md.optional_mod == .Remove && s_md.optional_mod != .Remove {
		return .False, true
	}
	if t_md.optional_mod == .None && s_md.optional_mod == .Add {
		return .False, true
	}
	return _relate_types(c, s_src, t_src, kind, false), true
}

@(private = "file", require_results)
_type_has_type_param_constituent :: proc(c: ^Checker, t: ct.Type_Id) -> bool {
	if t == ct.TYPE_NONE {
		return false
	}
	#partial switch ct.store_kind(&c.store, t) {
	case .Type_Parameter:
		return true
	case .Union:
		if u := ct.store_union(&c.store, t); u != nil {
			for m in u.types {
				if ct.store_kind(&c.store, m) == .Type_Parameter {
					return true
				}
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, t); inter != nil {
			for m in inter.types {
				if ct.store_kind(&c.store, m) == .Type_Parameter {
					return true
				}
			}
		}
	}
	return false
}

@(private = "package", require_results)
_is_array_or_tuple_base_for_mapped :: proc(c: ^Checker, t: ct.Type_Id, depth: int = 0) -> (ok: bool, is_ro: bool) {
	if depth >= 5 || t == ct.TYPE_NONE {
		return false, false
	}
	if _, ro, is_arr := get_array_element_type(c, t); is_arr {
		return true, ro
	}
	#partial switch ct.store_kind(&c.store, t) {
	case .Tuple:
		if tup := ct.store_tuple(&c.store, t); tup != nil {
			return true, tup.is_readonly
		}
	case .Type_Parameter, .Substitution, .Conditional:
		bt := get_base_constraint_type(c, t)
		if bt != t && bt != ct.TYPE_NONE && bt != ct.TYPE_ERROR && bt != ct.TYPE_UNKNOWN {
			return _is_array_or_tuple_base_for_mapped(c, bt, depth + 1)
		}
	case .Indexed_Access:
		bt := get_base_constraint_type(c, t)
		if bt != t && bt != ct.TYPE_NONE && bt != ct.TYPE_ERROR && bt != ct.TYPE_UNKNOWN {
			if m_ok, m_ro := _is_array_or_tuple_base_for_mapped(c, bt, depth + 1); m_ok {
				return true, m_ro
			}
		}
		// Homomorphic nested array/tuple indexing (e.g. `{ [K in keyof Chunks[I]]: ... }` where
		// `Chunks extends readonly (readonly unknown[])[]` and `I extends keyof Chunks` or `number`).
		if ia := ct.store_indexed_access(&c.store, t); ia != nil {
			ia_obj := ia.object_type
			ia_idx := ia.index_type
			base_obj := get_base_constraint_type(c, ia_obj)
			if elem, _, is_arr := get_array_element_type(c, base_obj); is_arr {
				idx_ok := _is_array_index_for_mapped(c, ia_idx)
				if !idx_ok && ct.store_kind(&c.store, ia_idx) == .Type_Parameter {
					icon := get_type_param_constraint(c, ia_idx)
					if _is_array_index_for_mapped(c, icon) {
						idx_ok = true
					}
				}
				if idx_ok {
					return _is_array_or_tuple_base_for_mapped(c, elem, depth + 1)
				}
			}
		}
	case .Union:
		if u := ct.store_union(&c.store, t); u != nil && len(u.types) > 0 {
			m_stack: [16]ct.Type_Id = ---
			members, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
			if len(members) != len(u.types) {
				return false, false
			}
			defer if m_heap {
				delete(members, c.heap_alloc)
			}
			any_ro := false
			for m in members {
				m_ok, m_ro := _is_array_or_tuple_base_for_mapped(c, m, depth + 1)
				if !m_ok {
					return false, false
				}
				if m_ro {
					any_ro = true
				}
			}
			return true, any_ro
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, t); inter != nil && len(inter.types) > 0 {
			m_stack: [16]ct.Type_Id = ---
			members, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
			if len(members) != len(inter.types) {
				return false, false
			}
			defer if m_heap {
				delete(members, c.heap_alloc)
			}
			for m in members {
				if m_ok, m_ro := _is_array_or_tuple_base_for_mapped(c, m, depth + 1); m_ok {
					return true, m_ro
				}
			}
		}
	}
	return false, false
}

@(private = "file", require_results)
_target_can_accept_array_base :: proc(c: ^Checker, target: ct.Type_Id) -> bool {
	if target == ct.TYPE_ANY || target == ct.TYPE_UNKNOWN ||
		target == ct.TYPE_NON_PRIMITIVE_OBJECT || target == ct.TYPE_EMPTY_OBJECT {
		return true
	}
	tk := ct.store_kind(&c.store, target)
	if tk == .Tuple {
		return true
	}
	if tk == .Object {
		if _, _, is_arr := get_array_element_type(c, target); is_arr {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_eval_homomorphic_mapped_base_constraint :: proc(c: ^Checker, mapped_id, target: ct.Type_Id) -> ct.Type_Id {
	s_src, orig_target, ok := _get_homomorphic_mapped_source(c, mapped_id)
	if !ok || s_src == ct.TYPE_NONE {
		return ct.TYPE_NONE
	}
	s_kind := ct.store_kind(&c.store, s_src)

	// 1. For a Type_Parameter homomorphic source with a concrete base constraint (e.g.
	//    `Props extends Record<string, any>` or `T extends [string, number]`), try substituting
	//    `s_src -> base_src` so concrete objects and fixed tuples preserve their exact shape!
	if s_kind == .Type_Parameter {
		base_src := get_base_constraint_type(c, s_src)
		if base_src == s_src || base_src == ct.TYPE_NONE || base_src == ct.TYPE_ERROR || base_src == ct.TYPE_UNKNOWN {
			return ct.TYPE_NONE
		}
		sm, _ := ct.make_simple_mapper(&c.store, s_src, base_src)
		inst := instantiate_type(c, mapped_id, sm)
		if inst != ct.TYPE_NONE && inst != mapped_id {
			res := resolve_mapped_type(c, inst)
			if res != ct.TYPE_NONE && res != mapped_id && ct.store_kind(&c.store, res) != .Mapped {
				return res
			}
			if is_arr_base, orig_ro := _is_array_or_tuple_base_for_mapped(c, base_src); is_arr_base {
				return _make_homomorphic_mapped_array_base(c, mapped_id, s_src, orig_target, base_src, orig_ro)
			}
			return inst
		}
		return ct.TYPE_NONE
	}

	// 2. Non-Type_Parameter homomorphic source (Conditional, Indexed_Access, Substitution, generic Tuple):
	//    only compute array/tuple base constraint when `target` can actually accept an array/tuple
	//    (avoids expensive nested conditional constraint walks on unrelated targets in `type-fest`!).
	if !_target_can_accept_array_base(c, target) {
		return ct.TYPE_NONE
	}
	is_arr_or_tup, orig_ro := _is_array_or_tuple_base_for_mapped(c, s_src)
	if !is_arr_or_tup {
		return ct.TYPE_NONE
	}
	base_src := s_src if s_kind == .Tuple else get_base_constraint_type(c, s_src)
	if base_src == ct.TYPE_NONE || base_src == ct.TYPE_ERROR || base_src == ct.TYPE_UNKNOWN {
		base_src = s_src
	}
	return _make_homomorphic_mapped_array_base(c, mapped_id, s_src, orig_target, base_src, orig_ro)
}

@(private = "file", require_results)
_make_homomorphic_mapped_array_base :: proc(
	c: ^Checker,
	mapped_id, s_src, orig_target, base_src: ct.Type_Id,
	orig_ro: bool,
) -> ct.Type_Id {
	smd := ct.store_mapped(&c.store, mapped_id)
	if smd == nil {
		return ct.TYPE_NONE
	}
	md := smd^

	key_m := md.mapper
	if orig_target != ct.TYPE_NONE && ct.store_kind(&c.store, orig_target) == .Type_Parameter {
		if om, err := ct.make_simple_mapper(&c.store, orig_target, base_src); err == nil && om != ct.MAPPER_ID_NONE {
			key_m, _ = ct.merge_mappers(&c.store, om, key_m)
		}
	}
	if s_src != orig_target && ct.store_kind(&c.store, s_src) == .Type_Parameter {
		if sm2, err := ct.make_simple_mapper(&c.store, s_src, base_src); err == nil && sm2 != ct.MAPPER_ID_NONE {
			key_m, _ = ct.merge_mappers(&c.store, sm2, key_m)
		}
	}
	if md.type_param != ct.TYPE_NONE {
		if pm, err := ct.make_simple_mapper(&c.store, md.type_param, ct.TYPE_NUMBER); err == nil && pm != ct.MAPPER_ID_NONE {
			key_m, _ = ct.merge_mappers(&c.store, pm, key_m)
		}
	}

	elem := instantiate_type(c, md.template_type, key_m)
	if md.optional_mod == .Add && c.opts.strict_null_checks {
		elem, _ = ct.make_union2(&c.store, elem, ct.TYPE_UNDEFINED)
	}
	new_ro := orig_ro
	switch md.readonly_mod {
	case .None:
	case .Add:
		new_ro = true
	case .Remove:
		new_ro = false
	}
	return make_array_type(c, elem, new_ro)
}

// Relate a deferred / non-homomorphic `.Mapped` source `{ [P in C]: Template }` to an `.Object`
// target with index signatures (and no required concrete properties that `source` cannot guarantee).
// Examples:
//   `{ [P in allKeys<T>]?: string[] }` <: `{ [k: string]: string[] | undefined; [k: number]: ...; [k: symbol]: ... }`
//   `{ [k in keyof S & string]: k }`   <: `Readonly<Record<string, string | number>>`
@(private = "file", require_results)
_relate_deferred_mapped_to_object_index :: proc(
	c: ^Checker,
	source, target: ct.Type_Id,
	kind: Relation_Kind,
) -> ct.Ternary {
	smd := ct.store_mapped(&c.store, source)
	if smd == nil {
		return .False
	}
	s_md := smd^

	t_owner, t_lazy := _obj_shape_owner(c, target)
	tobj := ct.store_object(&c.store, t_owner)
	if tobj == nil {
		return .False
	}
	if len(ct.object_call_sigs(&c.store, tobj)) > 0 || len(ct.object_construct_sigs(&c.store, tobj)) > 0 {
		return .False
	}

	t_props_init := ct.object_props(&c.store, tobj)
	t_idx_count := len(ct.object_index_infos(&c.store, tobj))
	if t_idx_count == 0 {
		return .True if len(t_props_init) == 0 else .False
	}
	// Deferred mapped types cannot guarantee concrete required properties on `target`.
	for tp in t_props_init {
		if .Optional not_in tp.flags {
			return .False
		}
	}

	// Exact `tsgo` template value (`relater.go:4622`): instantiate template with `s_md.mapper`
	// keeping `s_md.type_param` intact (preserving its constraint `s_con_inst`, e.g. `Pick<Shape, ...>`
	// where `Shape[P]` has base constraint `$ZodType` even when `Shape` only has a string indexer!).
	s_val_raw := instantiate_type(c, s_md.template_type, s_md.mapper)
	if s_md.optional_mod == .Add && c.opts.strict_null_checks {
		s_val_raw, _ = ct.make_union2(&c.store, s_val_raw, ct.TYPE_UNDEFINED)
	}

	// Compute source's constraint base and template value type with `P := base_constraint(C)`
	// (with lazy fallback to `P := C` for conditional constraints like `Extract<keyof T, K>`).
	s_con_inst := instantiate_type(c, s_md.constraint_type, s_md.mapper)
	s_con_base := get_base_constraint_type(c, s_con_inst)
	if s_con_base == ct.TYPE_NONE || s_con_base == ct.TYPE_ERROR || s_con_base == ct.TYPE_UNKNOWN {
		s_con_base = s_con_inst
	}

	val_mapper := s_md.mapper
	if s_md.type_param != ct.TYPE_NONE && s_con_base != ct.TYPE_NONE {
		if pm, err := ct.make_simple_mapper(&c.store, s_md.type_param, s_con_base); err == nil && pm != ct.MAPPER_ID_NONE {
			val_mapper, _ = ct.merge_mappers(&c.store, pm, val_mapper)
		}
	}
	s_val := instantiate_type(c, s_md.template_type, val_mapper)
	if s_md.optional_mod == .Add && c.opts.strict_null_checks {
		s_val, _ = ct.make_union2(&c.store, s_val, ct.TYPE_UNDEFINED)
	}
	s_val_inst := ct.TYPE_NONE
	s_val_inst_computed := false

	s_key_base := s_con_base
	if s_md.name_type != ct.TYPE_NONE {
		s_name := instantiate_type(c, s_md.name_type, val_mapper)
		s_name_base := get_base_constraint_type(c, s_name)
		if s_name_base == ct.TYPE_NONE || s_name_base == ct.TYPE_ERROR || s_name_base == ct.TYPE_UNKNOWN {
			s_name_base = s_name
		}
		s_key_base = s_name_base
	}

	t_ref_mapper := ct.MAPPER_ID_NONE
	if t_lazy {
		t_ref_mapper = _build_base_ref_mapper(c, target, t_owner)
	}

	// Exact `tsgo` rule (`relater.go:4615-4623`): when `target` has a string index signature,
	// every index signature on `target` (including co-occurring number/symbol indexers such as
	// `Record<any, V>` / `{ [P in keyof any]: V }`) is satisfied as long as `s_val <: targetInfo.valueType`!
	target_has_string_index := false
	for i in 0 ..< t_idx_count {
		t_key := ct.object_index_infos(&c.store, ct.store_object(&c.store, t_owner))[i].key_type
		if t_lazy && t_ref_mapper != ct.MAPPER_ID_NONE {
			t_key = instantiate_type(c, t_key, t_ref_mapper)
		}
		if t_key == ct.TYPE_STRING {
			target_has_string_index = true
			break
		}
	}

	result := ct.Ternary.True
	for i in 0 ..< t_idx_count {
		t_idx := ct.object_index_infos(&c.store, ct.store_object(&c.store, t_owner))[i]
		if t_lazy && t_ref_mapper != ct.MAPPER_ID_NONE {
			t_idx.key_type = instantiate_type(c, t_idx.key_type, t_ref_mapper)
			t_idx.value_type = instantiate_type(c, t_idx.value_type, t_ref_mapper)
		}

		if !target_has_string_index {
			key_ok := false
			if t_idx.key_type == ct.TYPE_NUMBER {
				key_ok = (_relate_types(c, s_key_base, ct.TYPE_NUMBER, kind, false) != .False) ||
					(_relate_types(c, s_key_base, ct.TYPE_STRING, kind, false) != .False)
			} else {
				key_ok = _relate_types(c, s_key_base, t_idx.key_type, kind, false) != .False
			}
			if !key_ok {
				return .False
			}
		}

		vr := _relate_types(c, s_val_raw, t_idx.value_type, kind, false)
		if vr == .False && s_val != s_val_raw {
			vr = _relate_types(c, s_val, t_idx.value_type, kind, false)
		}
		if vr == .False && s_con_inst != s_con_base && s_md.type_param != ct.TYPE_NONE {
			if !s_val_inst_computed {
				s_val_inst_computed = true
				inst_m := s_md.mapper
				if pm2, err := ct.make_simple_mapper(&c.store, s_md.type_param, s_con_inst); err == nil && pm2 != ct.MAPPER_ID_NONE {
					inst_m, _ = ct.merge_mappers(&c.store, pm2, inst_m)
				}
				s_val_inst = instantiate_type(c, s_md.template_type, inst_m)
				if s_md.optional_mod == .Add && c.opts.strict_null_checks {
					s_val_inst, _ = ct.make_union2(&c.store, s_val_inst, ct.TYPE_UNDEFINED)
				}
			}
			if s_val_inst != ct.TYPE_NONE && s_val_inst != s_val && s_val_inst != s_val_raw {
				vr = _relate_types(c, s_val_inst, t_idx.value_type, kind, false)
			}
		}
		if vr == .False {
			return .False
		}
		result = ct.ternary_and(result, vr)
	}

	// Verify any optional concrete properties on `target` also accept `s_val`.
	t_prop_count := len(ct.object_props(&c.store, ct.store_object(&c.store, t_owner)))
	for i in 0 ..< t_prop_count {
		tp := ct.object_props(&c.store, ct.store_object(&c.store, t_owner))[i]
		if t_lazy {
			if inst_tp, ok := get_instantiated_property_of_ref(c, target, tp.name); ok {
				tp = inst_tp
			}
		}
		t_pt := tp.type_id
		if c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
			t_pt, _ = ct.make_union2(&c.store, t_pt, ct.TYPE_UNDEFINED)
		}
		pr := _relate_types(c, s_val_raw, t_pt, kind, false)
		if pr == .False && s_val != s_val_raw {
			pr = _relate_types(c, s_val, t_pt, kind, false)
		}
		if pr == .False {
			return .False
		}
		result = ct.ternary_and(result, pr)
	}

	return result
}

// Structural comparison for general deferred mapped types `{ [P in C1]: T1 }` vs `{ [Q in C2]: T2 }`
// (e.g. Kysely `{ [T in TB]: `${T & string}.${keyof DB[T] & string}` }` across distinct Type_Ids).
@(private = "file", require_results)
_relate_deferred_mapped_structural :: proc(
	c: ^Checker,
	source, target: ct.Type_Id,
	kind: Relation_Kind,
) -> ct.Ternary {
	smd := ct.store_mapped(&c.store, source)
	tmd := ct.store_mapped(&c.store, target)
	if smd == nil || tmd == nil {
		return .False
	}
	s_md := smd^
	t_md := tmd^

	if kind == .Identity {
		if s_md.optional_mod != t_md.optional_mod || s_md.readonly_mod != t_md.readonly_mod {
			return .False
		}
	} else {
		if t_md.optional_mod == .Remove && s_md.optional_mod != .Remove {
			return .False
		}
		if t_md.optional_mod == .None && s_md.optional_mod == .Add {
			return .False
		}
	}

	// Both must agree on whether a `name_type` (`as` clause) is present.
	if (s_md.name_type == ct.TYPE_NONE) != (t_md.name_type == ct.TYPE_NONE) {
		return .False
	}

	// Constraint relation: instantiate both constraints through their mappers before comparing
	// (e.g. two distinct `type Unzip<K> = { [I in keyof K]: K[I][] }` aliases instantiated with `T`).
	s_con := instantiate_type(c, s_md.constraint_type, s_md.mapper)
	t_con := instantiate_type(c, t_md.constraint_type, t_md.mapper)
	con_r: ct.Ternary
	if kind == .Identity {
		con_r = _relate_types(c, s_con, t_con, .Identity, false)
	} else {
		con_r = _relate_types(c, t_con, s_con, kind, false)
	}
	if con_r == .False {
		return .False
	}

	// Alpha-rename `s_md.type_param -> t_md.type_param` when instantiating source template/name_type.
	s_mapper := s_md.mapper
	if s_md.type_param != ct.TYPE_NONE && t_md.type_param != ct.TYPE_NONE && s_md.type_param != t_md.type_param {
		if alpha, a_err := ct.make_simple_mapper(&c.store, s_md.type_param, t_md.type_param); a_err == nil && alpha != ct.MAPPER_ID_NONE {
			if s_mapper != ct.MAPPER_ID_NONE {
				s_mapper, _ = ct.merge_mappers(&c.store, alpha, s_mapper)
			} else {
				s_mapper = alpha
			}
		}
	}

	if s_md.name_type != ct.TYPE_NONE {
		s_name := instantiate_type(c, s_md.name_type, s_mapper)
		t_name := instantiate_type(c, t_md.name_type, t_md.mapper)
		name_r := _relate_types(c, s_name, t_name, .Identity, false)
		if name_r == .False {
			return .False
		}
		con_r = ct.ternary_and(con_r, name_r)
	}

	s_tmpl := instantiate_type(c, s_md.template_type, s_mapper)
	t_tmpl := instantiate_type(c, t_md.template_type, t_md.mapper)
	tmpl_r := _relate_types(c, s_tmpl, t_tmpl, kind, false)
	if tmpl_r == .False {
		return .False
	}
	return ct.ternary_and(con_r, tmpl_r)
}

// Check if a raw signature has generic type parameters (O(1) read-only check).
@(private = "file", require_results)
_raw_sig_has_type_params :: #force_inline proc "contextless" (
	s: ^ct.Type_Store,
	sig_id: ct.Sig_Id,
) -> bool {
	sig := ct.store_signature(s, sig_id)
	return sig != nil && len(sig.type_params) > 0
}

// Relate two signatures with `erase = true` where either side may be an uninstantiated generic
// `Type_Reference` signature paired with its outer ref mapper (`s_mapper` / `t_mapper`).
// Erases each raw signature's own type params to `any` ONCE globally BEFORE applying outer ref
// mappers, and defers return-type/predicate erasure & outer instantiation until params pass!
@(private = "file", require_results)
_relate_erased_ref_signatures :: proc(
	c: ^Checker,
	raw_ssig: ct.Sig_Id,
	s_mapper: ct.Mapper_Id,
	raw_tsig: ct.Sig_Id,
	t_mapper: ct.Mapper_Id,
	kind: Relation_Kind,
) -> ct.Ternary {
	ssig0 := ct.store_signature(&c.store, raw_ssig)
	tsig0 := ct.store_signature(&c.store, raw_tsig)
	if ssig0 == nil || tsig0 == nil {
		return .False
	}
	if ssig0.is_abstract && !tsig0.is_abstract && kind != .Comparable {
		return .False
	}
	if !tsig0.has_rest && _raw_sig_exceeds_fixed_arity(&c.store, raw_ssig, len(tsig0.params)) {
		return .False
	}

	s_ep_id, s_has_tp := _get_erased_sig_params(c, raw_ssig)
	t_ep_id, t_has_tp := _get_erased_sig_params(c, raw_tsig)
	ssig_ep := ct.store_signature(&c.store, s_ep_id)
	tsig_ep := ct.store_signature(&c.store, t_ep_id)
	if ssig_ep == nil || tsig_ep == nil {
		return .False
	}
	s_ep := ssig_ep^
	t_ep := tsig_ep^

	// Instantiate erased params on stack buffers (zero Type_Store signature allocation!).
	s_params_stack: [8]ct.Param_Info = ---
	s_params_heap := false
	if s_mapper != ct.MAPPER_ID_NONE && len(s_ep.params) > 0 {
		s_ep.params, s_params_heap = _stack_or_heap_copy(s_ep.params, s_params_stack[:], c.heap_alloc)
		for &p in s_ep.params {
			if p.type_id >= ct.TYPE_FIRST_DYNAMIC && could_contain_type_variables(c, p.type_id) {
				p.type_id = instantiate_type(c, p.type_id, s_mapper)
			}
		}
	}
	defer if s_params_heap {
		delete(s_ep.params, c.heap_alloc)
	}
	if s_mapper != ct.MAPPER_ID_NONE && s_ep.this_param >= ct.TYPE_FIRST_DYNAMIC && could_contain_type_variables(c, s_ep.this_param) {
		s_ep.this_param = instantiate_type(c, s_ep.this_param, s_mapper)
	}

	t_params_stack: [8]ct.Param_Info = ---
	t_params_heap := false
	if t_mapper != ct.MAPPER_ID_NONE && len(t_ep.params) > 0 {
		t_ep.params, t_params_heap = _stack_or_heap_copy(t_ep.params, t_params_stack[:], c.heap_alloc)
		for &p in t_ep.params {
			if p.type_id >= ct.TYPE_FIRST_DYNAMIC && could_contain_type_variables(c, p.type_id) {
				p.type_id = instantiate_type(c, p.type_id, t_mapper)
			}
		}
	}
	defer if t_params_heap {
		delete(t_ep.params, c.heap_alloc)
	}
	if t_mapper != ct.MAPPER_ID_NONE && t_ep.this_param >= ct.TYPE_FIRST_DYNAMIC && could_contain_type_variables(c, t_ep.this_param) {
		t_ep.this_param = instantiate_type(c, t_ep.this_param, t_mapper)
	}

	param_res := _relate_instantiated_sig_params(c, &s_ep, &t_ep, kind)
	if param_res == .False {
		return .False
	}

	// Predicate check (only erase & instantiate predicates if target actually expects one).
	if t_ep.predicate.kind != .None && kind != .Comparable {
		if s_ep.predicate.kind != t_ep.predicate.kind {
			return .False
		}
		if t_ep.predicate.type_id != ct.TYPE_NONE {
			if s_ep.predicate.type_id == ct.TYPE_NONE {
				return .False
			}
			s_pred_t := s_ep.predicate.type_id
			if s_has_tp {
				_, s_pred_t = _get_erased_sig_ret_and_pred(c, raw_ssig, s_ep.return_type, s_ep.predicate.type_id)
			}
			if s_mapper != ct.MAPPER_ID_NONE && s_pred_t >= ct.TYPE_FIRST_DYNAMIC && could_contain_type_variables(c, s_pred_t) {
				s_pred_t = instantiate_type(c, s_pred_t, s_mapper)
			}
			t_pred_t := t_ep.predicate.type_id
			if t_has_tp {
				_, t_pred_t = _get_erased_sig_ret_and_pred(c, raw_tsig, t_ep.return_type, t_ep.predicate.type_id)
			}
			if t_mapper != ct.MAPPER_ID_NONE && t_pred_t >= ct.TYPE_FIRST_DYNAMIC && could_contain_type_variables(c, t_pred_t) {
				t_pred_t = instantiate_type(c, t_pred_t, t_mapper)
			}
			pred_r := _relate_types(c, s_pred_t, t_pred_t, kind, false)
			if pred_r == .False {
				return .False
			}
			param_res = ct.ternary_and(param_res, pred_r)
		}
	}

	// Trivial return-type short-circuits BEFORE erasing or outer-instantiating return types!
	s_raw_ret := s_ep.return_type
	t_raw_ret := t_ep.return_type
	if t_raw_ret == ct.TYPE_VOID && kind == .Assignable {
		return param_res
	}
	if t_raw_ret == ct.TYPE_ANY || (t_raw_ret == ct.TYPE_UNKNOWN && kind != .Strict_Subtype) {
		return param_res
	}
	if s_raw_ret == ct.TYPE_NEVER {
		return param_res
	}
	if s_raw_ret == ct.TYPE_ANY && (kind == .Assignable || kind == .Comparable) && ct.store_kind(&c.store, t_raw_ret) == .Object {
		return param_res
	}

	s_ret := s_raw_ret
	if s_has_tp {
		s_ret, _ = _get_erased_sig_ret_and_pred(c, raw_ssig, s_raw_ret, s_ep.predicate.type_id)
	}
	if s_mapper != ct.MAPPER_ID_NONE && s_ret >= ct.TYPE_FIRST_DYNAMIC && could_contain_type_variables(c, s_ret) {
		s_ret = instantiate_type(c, s_ret, s_mapper)
	}

	t_ret := t_raw_ret
	if t_has_tp {
		t_ret, _ = _get_erased_sig_ret_and_pred(c, raw_tsig, t_raw_ret, t_ep.predicate.type_id)
	}
	if t_mapper != ct.MAPPER_ID_NONE && t_ret >= ct.TYPE_FIRST_DYNAMIC && could_contain_type_variables(c, t_ret) {
		t_ret = instantiate_type(c, t_ret, t_mapper)
	}

	if t_ret == ct.TYPE_VOID && kind == .Assignable {
		return param_res
	}
	ret_r := _relate_types(c, s_ret, t_ret, kind, false)
	if ret_r == .False {
		return .False
	}
	return ct.ternary_and(param_res, ret_r)
}

// Lazy params-only erasure (`tsgo` `getErasedSignature` split into params + lazy return/predicate):
// substitute all signature type parameters with `ct.TYPE_ANY` on `params` and `this_param` FIRST,
// deferring `return_type` / `predicate` erasure until parameter comparison actually succeeds.
@(private = "file", require_results)
_get_erased_sig_params :: proc(c: ^Checker, src_sig_id: ct.Sig_Id) -> (erased_id: ct.Sig_Id, has_tparams: bool) {
	if src_sig_id == ct.SIG_ID_NONE {
		return src_sig_id, false
	}
	ssig := ct.store_signature(&c.store, src_sig_id)
	if ssig == nil || len(ssig.type_params) == 0 {
		return src_sig_id, false
	}
	if entry := _erased_sig_cache_get_ptr(&c.relater.erased_sigs, src_sig_id); entry != nil && entry.erased_params != ct.SIG_ID_NONE {
		return entry.erased_params, true
	}
	if c.instantiation_depth >= INSTANTIATION_DEPTH_LIMIT {
		return src_sig_id, false
	}

	s := ssig^
	tp_stack: [8]ct.Type_Id = ---
	s_tps, tp_heap := _stack_or_heap_copy(s.type_params, tp_stack[:], c.heap_alloc)
	if len(s_tps) != len(s.type_params) {
		return src_sig_id, false
	}
	defer if tp_heap {
		delete(s_tps, c.heap_alloc)
	}

	any_stack: [8]ct.Type_Id = ---
	any_args, any_heap := _stack_or_heap_alloc(ct.Type_Id, any_stack[:], len(s_tps), c.heap_alloc)
	if len(any_args) != len(s_tps) {
		return src_sig_id, false
	}
	defer if any_heap {
		delete(any_args, c.heap_alloc)
	}
	for i in 0 ..< len(any_args) {
		any_args[i] = ct.TYPE_ANY
	}

	hits_before := c.instantiation_limit_hits
	c.instantiation_depth += 1
	defer c.instantiation_depth -= 1

	mapper, m_err := ct.make_array_mapper(&c.store, s_tps, any_args)
	if m_err != nil || mapper == ct.MAPPER_ID_NONE {
		return src_sig_id, false
	}

	params_stack: [8]ct.Param_Info = ---
	params_copy, params_heap := _stack_or_heap_copy(s.params, params_stack[:], c.heap_alloc)
	defer if params_heap {
		delete(params_copy, c.heap_alloc)
	}
	for &p in params_copy {
		p.type_id = instantiate_type(c, p.type_id, mapper)
	}
	new_this := instantiate_type(c, s.this_param, mapper) if s.this_param != ct.TYPE_NONE else ct.TYPE_NONE

	new_id, add_err := ct.store_add_signature(&c.store, ct.Signature{
		type_params         = nil,
		params              = params_copy,
		decl                = s.decl,
		predicate           = s.predicate,
		this_param          = new_this,
		return_type         = s.return_type,
		min_arg_count       = s.min_arg_count,
		target              = ct.SIG_ID_NONE,
		mapper              = ct.MAPPER_ID_NONE,
		has_rest            = s.has_rest,
		is_abstract         = s.is_abstract,
		is_method           = s.is_method,
		literal_param_state = s.literal_param_state,
	})
	if add_err != nil || new_id == ct.SIG_ID_NONE || ct.store_signature(&c.store, new_id) == nil {
		return src_sig_id, false
	}
	if c.instantiation_limit_hits == hits_before &&
		c.instantiation_count <= INSTANTIATION_COUNT_BUDGET &&
		!c.oom {
		_erased_sig_cache_put(&c.relater.erased_sigs, _Erased_Sig_Entry{
			src           = src_sig_id,
			erased_params = new_id,
			erased_mapper = mapper,
			erased_ret    = ct.TYPE_NONE,
			erased_pred   = ct.TYPE_NONE,
			ret_erased    = false,
		})
	}
	return new_id, true
}

@(private = "file", require_results)
_get_erased_sig_ret_and_pred :: proc(
	c: ^Checker,
	src_sig_id: ct.Sig_Id,
	raw_ret, raw_pred: ct.Type_Id,
) -> (erased_ret: ct.Type_Id, erased_pred: ct.Type_Id) {
	mapper := ct.MAPPER_ID_NONE
	if entry := _erased_sig_cache_get_ptr(&c.relater.erased_sigs, src_sig_id); entry != nil {
		if entry.ret_erased {
			return entry.erased_ret, entry.erased_pred
		}
		mapper = entry.erased_mapper
	}
	if mapper == ct.MAPPER_ID_NONE {
		ssig := ct.store_signature(&c.store, src_sig_id)
		if ssig == nil || len(ssig.type_params) == 0 || c.instantiation_depth >= INSTANTIATION_DEPTH_LIMIT {
			return raw_ret, raw_pred
		}
		tp_stack: [8]ct.Type_Id = ---
		s_tps, tp_heap := _stack_or_heap_copy(ssig.type_params, tp_stack[:], c.heap_alloc)
		if len(s_tps) != len(ssig.type_params) {
			return raw_ret, raw_pred
		}
		defer if tp_heap {
			delete(s_tps, c.heap_alloc)
		}
		any_stack: [8]ct.Type_Id = ---
		any_args, any_heap := _stack_or_heap_alloc(ct.Type_Id, any_stack[:], len(s_tps), c.heap_alloc)
		if len(any_args) != len(s_tps) {
			return raw_ret, raw_pred
		}
		defer if any_heap {
			delete(any_args, c.heap_alloc)
		}
		for i in 0 ..< len(any_args) {
			any_args[i] = ct.TYPE_ANY
		}
		m_err: mem.Allocator_Error
		mapper, m_err = ct.make_array_mapper(&c.store, s_tps, any_args)
		if m_err != nil || mapper == ct.MAPPER_ID_NONE {
			return raw_ret, raw_pred
		}
	}

	hits_before := c.instantiation_limit_hits
	c.instantiation_depth += 1
	defer c.instantiation_depth -= 1

	e_ret := instantiate_type(c, raw_ret, mapper)
	e_pred := instantiate_type(c, raw_pred, mapper) if raw_pred != ct.TYPE_NONE else ct.TYPE_NONE

	if c.instantiation_limit_hits == hits_before &&
		c.instantiation_count <= INSTANTIATION_COUNT_BUDGET &&
		!c.oom {
		if entry := _erased_sig_cache_get_ptr(&c.relater.erased_sigs, src_sig_id); entry != nil {
			entry.erased_ret = e_ret
			entry.erased_pred = e_pred
			entry.ret_erased = true
		}
	}
	return e_ret, e_pred
}

// Extract concrete string/number literal keys from a key union `K` (e.g. `"input" | "received"`).
@(private = "file", require_results)
_extract_literal_omit_keys :: proc(
	c: ^Checker,
	key_t: ct.Type_Id,
	out_lits: []ct.Type_Id,
	out_atoms: []str.Atom,
) -> (count: int, ok: bool) {
	if key_t == ct.TYPE_NONE || len(out_lits) == 0 || len(out_lits) != len(out_atoms) {
		return 0, false
	}
	if ct.store_kind(&c.store, key_t) == .Union {
		u := ct.store_union(&c.store, key_t)
		if u == nil || len(u.types) == 0 || len(u.types) > len(out_lits) {
			return 0, false
		}
		u_types := u.types
		for m in u_types {
			atom, atom_ok := _literal_key_to_atom(c, m)
			if !atom_ok {
				return 0, false
			}
			out_lits[count] = m
			out_atoms[count] = atom
			count += 1
		}
		return count, count > 0
	}
	atom, atom_ok := _literal_key_to_atom(c, key_t)
	if !atom_ok {
		return 0, false
	}
	out_lits[0] = key_t
	out_atoms[0] = atom
	return 1, true
}

@(private = "file", require_results)
_literal_key_to_atom :: proc(c: ^Checker, t: ct.Type_Id) -> (str.Atom, bool) {
	if ct.store_kind(&c.store, t) != .Literal {
		return str.ATOM_NONE, false
	}
	lit := ct.store_literal(&c.store, t)
	if lit == nil {
		return str.ATOM_NONE, false
	}
	if lit.kind == .String && lit.str_atom != str.ATOM_NONE {
		return lit.str_atom, true
	}
	if lit.kind == .Number && len(lit.raw_text) > 0 {
		atom := intern_str(c, lit.raw_text)
		return atom, atom != str.ATOM_NONE
	}
	return str.ATOM_NONE, false
}

// Fallback concrete-key unwrap for nested indexed accesses rooted at a tuple/array-constrained
// parameter indexed by `number` or a deferred conditional/instantiable index (e.g.
// `LastTupleItem<readonly [TSchema, ...TItems]>["~types"] & {}` or `TPipe[number]["~types"] & {}`
// indexed by `"output"` / `"issue"`).
@(private = "file", require_results)
_unwrap_concrete_key_ia_fallback :: proc(
	c: ^Checker,
	tid: ct.Type_Id,
	depth: int,
) -> (ct.Type_Id, bool) {
	if depth >= 6 || tid == ct.TYPE_NONE || c.eval_depth >= MAX_EVAL_DEPTH {
		return ct.TYPE_NONE, false
	}
	#partial switch ct.store_kind(&c.store, tid) {
	case .Union:
		u := ct.store_union(&c.store, tid)
		if u == nil || len(u.types) == 0 {
			return ct.TYPE_NONE, false
		}
		m_stack: [8]ct.Type_Id = ---
		members, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
		if len(members) != len(u.types) {
			return ct.TYPE_NONE, false
		}
		defer if m_heap {
			delete(members, c.heap_alloc)
		}
		changed := false
		for &m in members {
			if sub, ok := _unwrap_concrete_key_ia_fallback(c, m, depth + 1); ok && sub != m {
				m = sub
				changed = true
			}
		}
		if !changed {
			return ct.TYPE_NONE, false
		}
		res, err := ct.make_union(&c.store, members)
		if err != nil || res == ct.TYPE_NONE {
			return ct.TYPE_NONE, false
		}
		return res, true

	case .Intersection:
		inter := ct.store_intersection(&c.store, tid)
		if inter == nil || len(inter.types) == 0 {
			return ct.TYPE_NONE, false
		}
		m_stack: [8]ct.Type_Id = ---
		members, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
		if len(members) != len(inter.types) {
			return ct.TYPE_NONE, false
		}
		defer if m_heap {
			delete(members, c.heap_alloc)
		}
		changed := false
		for &m in members {
			if sub, ok := _unwrap_concrete_key_ia_fallback(c, m, depth + 1); ok && sub != m {
				m = sub
				changed = true
			}
		}
		if !changed {
			return ct.TYPE_NONE, false
		}
		res, err := ct.make_intersection(&c.store, members)
		if err != nil || res == ct.TYPE_NONE {
			return ct.TYPE_NONE, false
		}
		return res, true

	case .Indexed_Access:
		ia := ct.store_indexed_access(&c.store, tid)
		if ia == nil {
			return ct.TYPE_NONE, false
		}
		ia_obj := ia.object_type
		ia_idx := ia.index_type

		// Base case 1: `Tuple[number]` or `Tuple[DeferredIdx]` where `DeferredIdx` has base constraint (e.g. `number`).
		if ct.store_kind(&c.store, ia_obj) == .Tuple && ct.store_kind(&c.store, ia_idx) != .Literal {
			eff_idx := ia_idx
			if ia_idx != ct.TYPE_NUMBER {
				eff_idx = get_base_constraint_type(c, ia_idx)
			}
			if eff_idx != ct.TYPE_NONE && eff_idx != ct.TYPE_ERROR && eff_idx != ct.TYPE_UNKNOWN &&
				(ia_idx == ct.TYPE_NUMBER || eff_idx != ia_idx) {
				elem := eval_indexed_access_type(c, ia_obj, eff_idx)
				if elem != ct.TYPE_NONE && elem != ct.TYPE_ERROR && elem != tid {
					if sub, ok := _unwrap_concrete_key_ia_fallback(c, elem, depth + 1); ok && sub != elem {
						return sub, true
					}
					return elem, true
				}
			}
		}

		// Base case 2: `T[number]` where `T` is a tuple/array-constrained type parameter (e.g. `TItems[number]`).
		if ia_idx == ct.TYPE_NUMBER && ct.store_kind(&c.store, ia_obj) == .Type_Parameter {
			base_o := get_base_constraint_type(c, ia_obj)
			if base_o != ct.TYPE_NONE && base_o != ct.TYPE_ERROR && base_o != ct.TYPE_UNKNOWN && base_o != ia_obj {
				elem := eval_indexed_access_type(c, base_o, ct.TYPE_NUMBER)
				if elem != ct.TYPE_NONE && elem != ct.TYPE_ERROR && elem != tid {
					return elem, true
				}
			}
		}

		// Recursive step: concrete literal key on a nested `.Indexed_Access` / `.Intersection` / `.Union`
		// rooted in a tuple/array element (Base cases 1 & 2) or nested deferred conditional (`depth > 0`,
		// e.g. `LastTupleItem<...>["~types"] & {}` indexed by `"output"`). Never unwrap bare `T["k"]`
		// at `depth == 0` on a non-tuple type parameter (e.g. `T extends Record<string, number>`) —
		// explicit named properties are already handled by `get_concrete_key_property_of_indexed_access`.
		if _, is_lit := _literal_key_to_atom(c, ia_idx); is_lit {
			inner, ok := _unwrap_concrete_key_ia_fallback(c, ia_obj, depth + 1)
			if !ok && depth > 0 {
				base_o := get_base_constraint_type(c, ia_obj)
				if base_o != ct.TYPE_NONE && base_o != ct.TYPE_ERROR && base_o != ct.TYPE_UNKNOWN && base_o != ia_obj {
					inner = base_o
					ok = true
				}
			}
			if ok && inner != ia_obj {
				base_inner := get_base_constraint_type(c, inner)
				if base_inner != ct.TYPE_NONE && base_inner != ct.TYPE_ERROR && base_inner != ct.TYPE_UNKNOWN {
					inner = base_inner
				}
				prop_t := eval_indexed_access_type(c, inner, ia_idx)
				if prop_t != ct.TYPE_NONE && prop_t != ct.TYPE_ERROR && prop_t != tid {
					return prop_t, true
				}
			}
		}
	}
	return ct.TYPE_NONE, false
}

// Recognize `Exclude<BaseKeys, OmittedKeys>` (`T extends U ? never : T`) — including its
// distributed form `Exclude<k1, U> | Exclude<k2, U> | ...` — and return `(base_keys, omitted_keys, true)`.
@(private = "file", require_results)
_unwrap_exclude_key_type :: proc(
	c: ^Checker,
	key_t: ct.Type_Id,
) -> (base_keys: ct.Type_Id, omitted_keys: ct.Type_Id, ok: bool) {
	k := ct.store_kind(&c.store, key_t)
	if k == .Conditional {
		cd_ptr := ct.store_conditional(&c.store, key_t)
		if cd_ptr == nil {
			return ct.TYPE_NONE, ct.TYPE_NONE, false
		}
		cd := cd_ptr^
		if !cd.is_distributive || !_is_exclude_conditional(c, cd) {
			return ct.TYPE_NONE, ct.TYPE_NONE, false
		}
		base_k := instantiate_type(c, cd.check_type, cd.mapper) if cd.mapper != ct.MAPPER_ID_NONE else cd.check_type
		omit_k := instantiate_type(c, cd.extends_type, cd.mapper) if cd.mapper != ct.MAPPER_ID_NONE else cd.extends_type
		if base_k == ct.TYPE_NONE || omit_k == ct.TYPE_NONE {
			return ct.TYPE_NONE, ct.TYPE_NONE, false
		}
		return base_k, omit_k, true
	}
	if k == .Union {
		u := ct.store_union(&c.store, key_t)
		if u == nil || len(u.types) < 2 || len(u.types) > 64 {
			return ct.TYPE_NONE, ct.TYPE_NONE, false
		}
		m_stack: [64]ct.Type_Id = ---
		n_m := len(u.types)
		copy(m_stack[:n_m], u.types)
		base_stack: [64]ct.Type_Id = ---
		shared_omit := ct.TYPE_NONE
		for i in 0 ..< n_m {
			bk, ok_t, is_ex := _unwrap_exclude_key_type(c, m_stack[i])
			if !is_ex {
				return ct.TYPE_NONE, ct.TYPE_NONE, false
			}
			if shared_omit == ct.TYPE_NONE {
				shared_omit = ok_t
			} else if shared_omit != ok_t {
				return ct.TYPE_NONE, ct.TYPE_NONE, false
			}
			base_stack[i] = bk
		}
		if shared_omit == ct.TYPE_NONE {
			return ct.TYPE_NONE, ct.TYPE_NONE, false
		}
		base_u, u_err := ct.make_union(&c.store, base_stack[:n_m])
		if u_err != nil || base_u == ct.TYPE_NONE {
			return ct.TYPE_NONE, ct.TYPE_NONE, false
		}
		return base_u, shared_omit, true
	}
	return ct.TYPE_NONE, ct.TYPE_NONE, false
}

// True iff `t` is a tuple (or union containing a tuple), which in a contravariant rest-parameter
// position (`(...args: Args) => R`) can be structurally assignable to a wider tuple/array rest
// parameter (`(...args: []) => R <: (...args: any[]) => R`, `(...args: [A]) => R <: (...args: [A, B]) => R`)
// even though `target_arg </: source_arg`.
@(private = "file", require_results)
_is_contravariant_rest_tuple_candidate :: proc "contextless" (c: ^Checker, t: ct.Type_Id) -> bool {
	k := ct.store_kind(&c.store, t)
	if k == .Tuple {
		return true
	}
	if k == .Union {
		if u := ct.store_union(&c.store, t); u != nil {
			for m in u.types {
				if ct.store_kind(&c.store, m) == .Tuple {
					return true
				}
			}
		}
	}
	return false
}

// Compute a sound upper bound of literal keys that `omit_keys` may evaluate to when `omit_keys`
// is a deferred `keyof (C ? T : F)` (union of `keyof` over every non-`never` branch).
@(private = "file", require_results)
_resolve_omit_keys_upper_bound :: proc(c: ^Checker, omit_keys: ct.Type_Id, depth: int = 0) -> ct.Type_Id {
	if omit_keys == ct.TYPE_NONE || depth >= 4 {
		return omit_keys
	}
	if ct.store_kind(&c.store, omit_keys) != .Index {
		return omit_keys
	}
	idx := ct.store_index_type(&c.store, omit_keys)
	if idx == nil {
		return omit_keys
	}
	idx_target := idx.target
	tk := ct.store_kind(&c.store, idx_target)
	if tk == .Conditional {
		t_br := get_conditional_true_type(c, idx_target)
		f_br := get_conditional_false_type(c, idx_target)
		parts: [2]ct.Type_Id
		n := 0
		branches := [2]ct.Type_Id{t_br, f_br}
		for br in branches {
			if br == ct.TYPE_NONE || br == ct.TYPE_NEVER || br == ct.TYPE_SILENT_NEVER {
				continue
			}
			bk := eval_keyof_type(c, br)
			if bk == ct.TYPE_NONE || bk == ct.TYPE_NEVER {
				continue
			}
			if ct.store_kind(&c.store, bk) == .Index {
				bk = _resolve_omit_keys_upper_bound(c, bk, depth + 1)
			}
			parts[n] = bk
			n += 1
		}
		if n == 1 {
			return parts[0]
		}
		if n == 2 {
			u, _ := ct.make_union2(&c.store, parts[0], parts[1])
			return u
		}
		return ct.TYPE_NEVER
	}
	return omit_keys
}

// `Omit`-complement intersection relation:
// When `source` is an intersection containing a deferred `Omit<X, K>` (`{ [P in Exclude<keyof X, K>]: X[P] }`)
// and `X == target` (or `X <: target`), check that every omitted literal key `k in K` required by `target`
// exists on the remaining intersection constituents with compatible type.
@(private = "file", require_results)
_relate_omit_complement_intersection :: proc(
	c: ^Checker,
	source: ct.Type_Id,
	inter_types_in: []ct.Type_Id,
	target: ct.Type_Id,
	kind: Relation_Kind,
) -> ct.Ternary {
	if len(inter_types_in) < 2 {
		return .False
	}
	has_mapped := false
	for m in inter_types_in {
		if ct.store_kind(&c.store, m) == .Mapped {
			has_mapped = true
			break
		}
	}
	if !has_mapped {
		return .False
	}

	m_stack: [16]ct.Type_Id = ---
	members, m_heap := _stack_or_heap_copy(inter_types_in, m_stack[:], c.heap_alloc)
	if len(members) != len(inter_types_in) {
		return .False
	}
	defer if m_heap {
		delete(members, c.heap_alloc)
	}

	for m, omit_idx in members {
		if ct.store_kind(&c.store, m) != .Mapped {
			continue
		}
		md_ptr := ct.store_mapped(&c.store, m)
		if md_ptr == nil {
			continue
		}
		md := md_ptr^
		if md.resolved_object != ct.TYPE_NONE || md.name_type != ct.TYPE_NONE || md.optional_mod == .Add ||
			(kind == .Strict_Subtype && md.readonly_mod == .Add) {
			continue
		}
		s_tmpl := instantiate_type(c, md.template_type, md.mapper)
		if ct.store_kind(&c.store, s_tmpl) != .Indexed_Access {
			continue
		}
		sia := ct.store_indexed_access(&c.store, s_tmpl)
		if sia == nil || sia.index_type != md.type_param {
			continue
		}
		x_type := sia.object_type
		if x_type == ct.TYPE_NONE || x_type == source || x_type == ct.TYPE_ANY || x_type == ct.TYPE_NEVER || x_type == ct.TYPE_UNKNOWN {
			continue
		}
		s_con := instantiate_type(c, md.constraint_type, md.mapper)
		base_keys, omit_keys, is_excl := _unwrap_exclude_key_type(c, s_con)
		if !is_excl {
			continue
		}
		base_matches_x := false
		if bidx := ct.store_index_type(&c.store, base_keys); bidx != nil && bidx.target == x_type {
			base_matches_x = true
		} else if x_keys := eval_keyof_type(c, x_type); x_keys != ct.TYPE_NONE && x_keys != ct.TYPE_NEVER {
			if base_keys == x_keys || _relate_types(c, x_keys, base_keys, .Assignable, false) == .True {
				base_matches_x = true
			}
		}
		if !base_matches_x {
			continue
		}

		eff_omit_keys := _resolve_omit_keys_upper_bound(c, omit_keys)
		key_lits: [32]ct.Type_Id = ---
		key_atoms: [32]str.Atom = ---
		n_keys := 0
		keys_ok := false
		if eff_omit_keys == ct.TYPE_NEVER {
			keys_ok = true
		} else {
			n_keys, keys_ok = _extract_literal_omit_keys(c, eff_omit_keys, key_lits[:], key_atoms[:])
		}
		if !keys_ok {
			continue
		}

		saved_maybe := len(c.relater.maybe_keys)
		saved_unreliable := c.relater.had_unreliable_cutoff
		acc := ct.Ternary.True
		if x_type != target {
			rx := _relate_types(c, x_type, target, kind, false)
			if rx == .False {
				if len(c.relater.maybe_keys) > saved_maybe {
					resize(&c.relater.maybe_keys, saved_maybe)
				}
				c.relater.had_unreliable_cutoff = saved_unreliable
				continue
			}
			acc = ct.ternary_and(acc, rx)
		}

		// When `target` is a concrete object without index signatures, omitted keys that do not
		// appear on `target` at all cannot invalidate `Omit<X, K> & Rest <: target`.
		target_is_closed_obj := false
		if ct.store_kind(&c.store, target) == .Object {
			ensure_object_members_resolved(c, target)
			if tobj := ct.store_object(&c.store, target); tobj != nil &&
				len(ct.object_index_infos(&c.store, tobj)) == 0 {
				target_is_closed_obj = true
			}
		}

		all_keys_ok := true
		for ki in 0 ..< n_keys {
			k_atom := key_atoms[ki]
			k_lit := key_lits[ki]
			expected_t := ct.TYPE_NONE
			if target_is_closed_obj {
				if tp, has_tp := get_property_of_type(c, target, k_atom); has_tp {
					expected_t = tp.type_id
					if (.Optional in tp.flags) && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
						expected_t, _ = ct.make_union2(&c.store, expected_t, ct.TYPE_UNDEFINED)
					}
				} else {
					continue
				}
			}
			prop_t := ct.TYPE_NONE
			found_prop := false
			for other, oi in members {
				if oi == omit_idx {
					continue
				}
				if pi, ok := get_property_of_type(c, other, k_atom); ok {
					pt := pi.type_id
					if (.Optional in pi.flags) && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
						pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
					}
					if !found_prop {
						prop_t = pt
						found_prop = true
					} else if prop_t != pt {
						prop_t, _ = ct.make_intersection2(&c.store, prop_t, pt)
					}
				}
			}
			if !found_prop {
				all_keys_ok = false
				break
			}
			if expected_t == ct.TYPE_NONE {
				expected_t = get_indexed_access_type(c, x_type, k_lit)
			}
			if expected_t == ct.TYPE_NONE || expected_t == ct.TYPE_ERROR {
				all_keys_ok = false
				break
			}
			rk := _relate_types(c, prop_t, expected_t, kind, false)
			if rk == .False {
				all_keys_ok = false
				break
			}
			acc = ct.ternary_and(acc, rk)
		}
		if all_keys_ok {
			return acc
		}
		if len(c.relater.maybe_keys) > saved_maybe {
			resize(&c.relater.maybe_keys, saved_maybe)
		}
		c.relater.had_unreliable_cutoff = saved_unreliable
	}
	return .False
}

// Relate `source` to `Omit<t_obj, K_omit>` when `t_obj` is an intersection (`A & { omitted: ...; kept: ... }`)
// and `t_keys` is `Exclude<..., K_omit>` with concrete omitted literal keys `K_omit`:
// check every non-object constituent of `t_obj` directly, and for every `.Object` constituent check all
// properties EXCEPT those in `K_omit` (plus call/construct/index signatures).
@(private = "file", require_results)
_relate_source_to_omitted_intersection :: proc(
	c: ^Checker,
	source, t_obj, t_keys, raw_con: ct.Type_Id,
	md_mapper: ct.Mapper_Id,
	kind: Relation_Kind,
) -> ct.Ternary {
	if ct.store_kind(&c.store, t_obj) != .Intersection {
		return .False
	}
	_, omit_keys, is_excl := _unwrap_exclude_key_type(c, t_keys)
	if !is_excl && raw_con != ct.TYPE_NONE {
		if _, raw_omit, raw_ok := _unwrap_exclude_key_type(c, raw_con); raw_ok {
			omit_keys = instantiate_type(c, raw_omit, md_mapper) if md_mapper != ct.MAPPER_ID_NONE else raw_omit
			is_excl = omit_keys != ct.TYPE_NONE
		}
	}
	if !is_excl {
		return .False
	}
	omit_lits: [32]ct.Type_Id = ---
	omit_atoms: [32]str.Atom = ---
	n_omit, ok := _extract_literal_omit_keys(c, omit_keys, omit_lits[:], omit_atoms[:])
	if !ok || n_omit == 0 {
		return .False
	}
	inter := ct.store_intersection(&c.store, t_obj)
	if inter == nil || len(inter.types) == 0 {
		return .False
	}
	m_stack: [16]ct.Type_Id = ---
	members, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
	if len(members) != len(inter.types) {
		return .False
	}
	defer if m_heap {
		delete(members, c.heap_alloc)
	}

	acc := ct.Ternary.True
	for tm in members {
		if ct.store_kind(&c.store, tm) != .Object {
			r := _relate_types(c, source, tm, kind, false, in_target_intersection = true)
			if r == .False {
				return .False
			}
			acc = ct.ternary_and(acc, r)
			continue
		}
		ensure_object_members_resolved(c, tm)
		tobj := ct.store_object(&c.store, tm)
		if tobj == nil {
			return .False
		}
		// Only handle pure property-bearing object constituents here; if it has call/construct/index sigs,
		// fall back to regular relation (only skipping omitted keys when it actually has one of them).
		has_omitted_prop := false
		for tp in ct.object_props(&c.store, tobj) {
			for oi in 0 ..< n_omit {
				if tp.name == omit_atoms[oi] {
					has_omitted_prop = true
					break
				}
			}
			if has_omitted_prop {
				break
			}
		}
		if !has_omitted_prop ||
			len(ct.object_call_sigs(&c.store, tobj)) > 0 ||
			len(ct.object_construct_sigs(&c.store, tobj)) > 0 ||
			len(ct.object_index_infos(&c.store, tobj)) > 0 {
			r := _relate_types(c, source, tm, kind, false, in_target_intersection = true)
			if r == .False {
				return .False
			}
			acc = ct.ternary_and(acc, r)
			continue
		}
		t_prop_count := len(ct.object_props(&c.store, tobj))
		for pi in 0 ..< t_prop_count {
			tp := ct.object_props(&c.store, ct.store_object(&c.store, tm))[pi]
			is_omitted := false
			for oi in 0 ..< n_omit {
				if tp.name == omit_atoms[oi] {
					is_omitted = true
					break
				}
			}
			if is_omitted {
				continue
			}
			sp_info, found := get_property_of_type(c, source, tp.name)
			if !found {
				if .Optional in tp.flags {
					continue
				}
				return .False
			}
			if kind != .Comparable && (.Optional in sp_info.flags) && (.Optional not_in tp.flags) {
				return .False
			}
			s_prop_t := sp_info.type_id
			t_prop_t := tp.type_id
			if (.Optional in tp.flags) && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
				t_prop_t, _ = ct.make_union2(&c.store, t_prop_t, ct.TYPE_UNDEFINED)
			}
			if (.Optional in sp_info.flags) && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
				s_prop_t, _ = ct.make_union2(&c.store, s_prop_t, ct.TYPE_UNDEFINED)
			}
			r := _relate_types(c, s_prop_t, t_prop_t, kind, false)
			if r == .False {
				return .False
			}
			acc = ct.ternary_and(acc, r)
		}
	}
	return acc
}

@(private = "file", require_results)
_is_array_index_for_mapped :: proc(c: ^Checker, t: ct.Type_Id) -> bool {
	if t == ct.TYPE_NUMBER || ct.store_kind(&c.store, t) == .Index {
		return true
	}
	if ct.store_kind(&c.store, t) == .Intersection {
		if inter := ct.store_intersection(&c.store, t); inter != nil {
			for m in inter.types {
				if m == ct.TYPE_NUMBER || ct.store_kind(&c.store, m) == .Index {
					return true
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
_mapped_keys_cover_object :: proc(c: ^Checker, key_con, obj_t: ct.Type_Id) -> bool {
	if key_con == ct.TYPE_NONE || obj_t == ct.TYPE_NONE {
		return false
	}
	if idx := ct.store_index_type(&c.store, key_con); idx != nil && idx.target == obj_t {
		return true
	}
	if ct.store_kind(&c.store, key_con) != .Union {
		return false
	}
	u := ct.store_union(&c.store, key_con)
	if u == nil || len(u.types) == 0 {
		return false
	}
	// If `obj_t` is a single type `T`, `keyof T` in `key_con` covers all of `T`'s keys.
	if ct.store_kind(&c.store, obj_t) != .Intersection {
		for km in u.types {
			if idx := ct.store_index_type(&c.store, km); idx != nil && idx.target == obj_t {
				return true
			}
		}
		return false
	}
	// If `obj_t` is an intersection `A & B`, every non-object constituent `m` must have `keyof m` in `key_con`,
	// and every object constituent must have its keys represented in `key_con`.
	inter := ct.store_intersection(&c.store, obj_t)
	if inter == nil || len(inter.types) == 0 {
		return false
	}
	for m in inter.types {
		found := false
		for km in u.types {
			if idx := ct.store_index_type(&c.store, km); idx != nil && idx.target == m {
				found = true
				break
			}
		}
		if !found {
			if ct.store_kind(&c.store, m) == .Object {
				ensure_object_members_resolved(c, m)
				if obj := ct.store_object(&c.store, m); obj != nil {
					if len(ct.object_index_infos(&c.store, obj)) == 0 &&
						len(ct.object_call_sigs(&c.store, obj)) == 0 &&
						len(ct.object_construct_sigs(&c.store, obj)) == 0 {
						all_props_covered := true
						for p in ct.object_props(&c.store, obj) {
							p_found := false
							for km in u.types {
								if lit := ct.store_literal(&c.store, km); lit != nil && lit.kind == .String && lit.str_atom == p.name {
									p_found = true
									break
								}
							}
							if !p_found {
								all_props_covered = false
								break
							}
						}
						found = all_props_covered
					}
				}
			}
		}
		if !found {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_strip_nullable_for_mapped_tmpl :: proc(c: ^Checker, t: ct.Type_Id) -> ct.Type_Id {
	if ct.store_kind(&c.store, t) != .Union {
		return t
	}
	u := ct.store_union(&c.store, t)
	if u == nil {
		return t
	}
	found := ct.TYPE_NONE
	for m in u.types {
		if m == ct.TYPE_UNDEFINED || m == ct.TYPE_NULL {
			continue
		}
		if found != ct.TYPE_NONE {
			return t
		}
		found = m
	}
	return found if found != ct.TYPE_NONE else t
}

// Recognize `Awaited<X>` conditional type where `X` relates to `target` (used strictly inside
// `async` function return checks for `async function f<T>(): Promise<T>` returning `Awaited<T>`).
@(private = "file", require_results)
_is_awaited_of_type :: proc(c: ^Checker, source, target: ct.Type_Id) -> bool {
	sh := ct.store_header(&c.store, source)
	if sh == nil || sh.kind != .Conditional {
		return false
	}
	is_awaited := false
	if sh.alias_symbol != binder.SYMBOL_ID_NONE {
		if sym := binder.get_symbol(c.pb, sh.alias_symbol); sym != nil && atom_str(c, sym.name) == "Awaited" {
			is_awaited = true
		}
	}
	cd := ct.store_conditional(&c.store, source)
	if cd == nil {
		return false
	}
	if !is_awaited && cd.decl != binder.NODE_REF_NONE {
		f := binder.get_file(c.pb, cd.decl.file)
		if f != nil && int(cd.decl.node) < len(f.parents) {
			p := f.parents[cd.decl.node]
			if p != syntax.NODE_ID_NONE && int(p) < len(f.nodes) {
				if al, ok := f.nodes[p].(^ast.Ts_Type_Alias_Declaration); ok && al != nil && al.name != nil && al.name.name == "Awaited" {
					is_awaited = true
				}
			}
		}
	}
	if !is_awaited {
		return false
	}
	chk := instantiate_type(c, cd.check_type, cd.mapper)
	if chk == target {
		return true
	}
	key := _pack_relater_pair(source, target)
	if _is_active_deferred_pair(&c.relater, key) {
		return false
	}
	_, _ = append(&c.relater.active_deferred, key)
	r := _relate_types(c, chk, target, .Assignable, false)
	_ = pop(&c.relater.active_deferred)
	return r != .False
}

// Distribute small union-bearing intersections (product <= 25) over `&`, e.g.:
//   `(readonly T[] | undefined) & (T[] | undefined)` -> `T[] | undefined`
//   `(false | true) & true` -> `true`
//   `(string | number) & (string | boolean)` -> `string`
@(private = "file", require_results)
_relate_distributed_union_intersection :: proc(
	c: ^Checker,
	source: ct.Type_Id,
	inter_types: []ct.Type_Id,
	target: ct.Type_Id,
	kind: Relation_Kind,
) -> (ct.Ternary, bool) {
	if len(inter_types) < 2 || len(inter_types) > 8 {
		return .False, false
	}
	bool_pair := [2]ct.Type_Id{ct.TYPE_FALSE, ct.TYPE_TRUE}
	slices: [8][]ct.Type_Id
	singles: [8]ct.Type_Id
	has_union := false
	combos := 1
	for m, i in inter_types {
		if m == ct.TYPE_BOOLEAN {
			has_union = true
			slices[i] = bool_pair[:]
			combos *= 2
		} else if ct.store_kind(&c.store, m) == .Union {
			u := ct.store_union(&c.store, m)
			if u == nil || len(u.types) == 0 {
				return .False, false
			}
			has_union = true
			slices[i] = u.types
			combos *= len(u.types)
		} else {
			singles[i] = m
			slices[i] = singles[i:i + 1]
		}
		if combos > 25 {
			return .False, false
		}
	}
	if !has_union {
		return .False, false
	}

	ik := _pack_relater_pair(source, target)
	if _is_active_deferred_pair(&c.relater, ik) {
		return .Maybe, true
	}
	_, _ = append(&c.relater.active_deferred, ik)
	defer _ = pop(&c.relater.active_deferred)

	n := len(inter_types)
	parts: [8]ct.Type_Id
	acc := ct.Ternary.True
	for ci in 0 ..< combos {
		rem := ci
		for j := n - 1; j >= 0; j -= 1 {
			sl := slices[j]
			parts[j] = sl[rem % len(sl)]
			rem /= len(sl)
		}
		comb, _ := ct.make_intersection(&c.store, parts[:n])
		if comb == ct.TYPE_NEVER {
			continue
		}
		if comb == source {
			return .False, false
		}
		r := _relate_types(c, comb, target, kind, false)
		if r == .False {
			return .False, true
		}
		acc = ct.ternary_and(acc, r)
	}
	return acc, true
}

// Instantiate a generic signature by erasing each type parameter to its base constraint
// (or `unknown` if unconstrained), substituting earlier erased parameters into later constraints.
@(private = "file", require_results)
_instantiate_erased_signature :: proc(c: ^Checker, src_sig_id: ct.Sig_Id) -> (ct.Sig_Id, bool) {
	if c.instantiation_depth >= INSTANTIATION_DEPTH_LIMIT {
		return src_sig_id, false
	}
	ssig := ct.store_signature(&c.store, src_sig_id)
	if ssig == nil || len(ssig.type_params) == 0 {
		return src_sig_id, true
	}
	tp_stack: [8]ct.Type_Id = ---
	s_tps, tp_heap := _stack_or_heap_copy(ssig.type_params, tp_stack[:], c.heap_alloc)
	if len(s_tps) != len(ssig.type_params) {
		return src_sig_id, false
	}
	defer if tp_heap {
		delete(s_tps, c.heap_alloc)
	}

	erased_stack: [8]ct.Type_Id = ---
	erased, er_heap := _stack_or_heap_alloc(ct.Type_Id, erased_stack[:], len(s_tps), c.heap_alloc)
	if len(erased) != len(s_tps) {
		return src_sig_id, false
	}
	defer if er_heap {
		delete(erased, c.heap_alloc)
	}

	c.instantiation_depth += 1
	defer c.instantiation_depth -= 1

	for tp, i in s_tps {
		con := get_type_param_constraint(c, tp)
		if con != ct.TYPE_NONE && con != tp {
			if i > 0 {
				if cm, m_err := ct.make_array_mapper(&c.store, s_tps[:i], erased[:i]); m_err == nil && cm != ct.MAPPER_ID_NONE {
					con = instantiate_type(c, con, cm)
				}
			}
			erased[i] = con
		} else {
			erased[i] = ct.TYPE_UNKNOWN
		}
	}

	mapper, m_err := ct.make_array_mapper(&c.store, s_tps, erased)
	if m_err != nil || mapper == ct.MAPPER_ID_NONE {
		return src_sig_id, false
	}
	inst_id := instantiate_signature(c, src_sig_id, mapper, true)
	if ct.store_signature(&c.store, inst_id) == nil {
		return src_sig_id, false
	}
	return inst_id, true
}

// True iff `t` is `void` or a union containing `void` (e.g. `void | PromiseLike<void>`).
@(private = "file", require_results)
_type_includes_void :: proc(c: ^Checker, t: ct.Type_Id) -> bool {
	if t == ct.TYPE_VOID {
		return true
	}
	if ct.store_kind(&c.store, t) == .Union {
		if u := ct.store_union(&c.store, t); u != nil {
			for m in u.types {
				if m == ct.TYPE_VOID {
					return true
				}
			}
		}
	}
	return false
}

// Return true iff `tp` is an ES `#private` field whose declaring class is a strict base class
// of `source`'s class (meaning `source` inherits the base class's separate `#private` brand slot).
@(private = "file", require_results)
_is_es_private_brand_inherited :: proc(c: ^Checker, source: ct.Type_Id, tp: ct.Prop_Info) -> bool {
	if tp.symbol == binder.SYMBOL_ID_NONE {
		return false
	}
	pname := atom_str(c, tp.name)
	if len(pname) == 0 || pname[0] != '#' {
		return false
	}
	t_sym := binder.get_symbol(c.pb, tp.symbol)
	if t_sym == nil || t_sym.parent == binder.SYMBOL_ID_NONE {
		return false
	}
	s_cls := binder.SYMBOL_ID_NONE
	if sh := ct.store_header(&c.store, source); sh != nil {
		s_cls = sh.symbol
		if s_cls == binder.SYMBOL_ID_NONE && sh.kind == .Object {
			if sobj := ct.store_object(&c.store, source); sobj != nil && sobj.target != ct.TYPE_NONE {
				if th := ct.store_header(&c.store, sobj.target); th != nil {
					s_cls = th.symbol
				}
			}
		}
	}
	if s_cls == binder.SYMBOL_ID_NONE {
		return false
	}
	s_can := binder.get_canonical_symbol(c.pb, s_cls)
	t_can := binder.get_canonical_symbol(c.pb, t_sym.parent)
	if s_can == t_can {
		return false
	}
	return _is_class_derived_from(c, s_can, t_can)
}

// Fast structural equality check for two mappers (avoids re-expanding identical recursive
// Compare two Type_Mappers for structural equality.
// Because Type_Store value-interns all Type_Mappers (and their Type_List_Id arrays),
// structural equality is O(1) Mapper_Id identity!
@(private = "file", require_results)
_mappers_structurally_equal :: #force_inline proc "contextless" (
	_c: ^Checker,
	m1, m2: ct.Mapper_Id,
	_depth: int,
) -> bool {
	return m1 == m2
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
	} else if _is_discriminant_unit_type(&c.store, t) {
		if !push_unit(out, &count, ct.get_regular_type(&c.store, t)) {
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
				return 0, false
			}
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
					((.Optional in p.flags) && _is_discriminant_unit_type(&c.store, p.type_id)) {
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
