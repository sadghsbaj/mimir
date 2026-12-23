#+vet explicit-allocators
package checker

import "core:mem"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import binder "mimir_check:binder"
import ct "mimir_check:types"

// =============================================================================
// Empirical & Explicit Variance Cache (Flat Open-Addressed Table, Zero Type_Info)
// =============================================================================

@(private = "file")
VARIANCE_CACHE_INIT_CAP :: u32(32)

@(private = "file")
VARIANCE_FIB_HASH_32 :: u32(2654435769)

// Shape & per-probe budget caps preventing nested empirical variance probing storms
// on giant fluent builders / 100-overload handler interfaces (`HonoBase`, `HandlerInterface`,
// `SelectQueryBuilder`). Exceeding these safely falls back to lazy structural comparison.
@(private = "file")
VARIANCE_MAX_PROPS :: 64

@(private = "file")
VARIANCE_MAX_CALL_SIGS :: 8

@(private = "file")
VARIANCE_MAX_CONSTRUCT_SIGS :: 8

@(private = "file")
VARIANCE_PROBE_BUDGET_LIMIT :: 1024

@(private = "file")
VARIANCE_PROBE_DEPTH_LIMIT :: 24

@(private = "file")
VARIANCE_PROBE_INST_DELTA :: 256

@(private = "file")
VARIANCE_PROBE_TYPE_DELTA :: 512

@(private = "file")
VARIANCE_PROBE_SIG_DELTA :: 256

// Cached variance vector for a generic interface, class, or type alias symbol.
// `sym == binder.SYMBOL_ID_NONE` marks an empty slot.
// `measured_mask` bit `i` == 1 iff type parameter `i` has been measured (for `i < 64`).
Variance_Cache_Entry :: struct {
	sym:           binder.Symbol_Id,
	variances:     []ct.Variance_Flags,
	measured_mask: u64,
	has_explicit:  bool,
}

// Per-checker variance table + active cycle-detection stack.
Variance_Cache :: struct {
	entries:            []Variance_Cache_Entry,
	count:              u32,
	mask:               u32,
	stack:              [dynamic]binder.Symbol_Id,
	active_reliability: u8,
	alloc:              mem.Allocator,
}

@(private = "package")
_variance_cache_init :: proc(vc: ^Variance_Cache, allocator: mem.Allocator) {
	vc^ = {}
	vc.alloc = allocator
	vc.stack, _ = make([dynamic]binder.Symbol_Id, 0, 16, allocator)
}

@(private = "package")
_variance_cache_destroy :: proc(vc: ^Variance_Cache) {
	if vc == nil {
		return
	}
	if vc.entries != nil && vc.alloc.procedure != nil {
		delete(vc.entries, vc.alloc)
	}
	delete(vc.stack)
	vc^ = {}
}

// Variance classification encoding using `ct.Variance_Flags`:
//   - `{.Covariant}`                   : Covariant     (check A <: B)
//   - `{.Contravariant}`               : Contravariant (check B <: A)
//   - `{.Covariant, .Contravariant}`   : Invariant     (check A <: B && B <: A)
//   - `{.Independent}`                 : Independent   (skip check; unreferenced type param)
//   - `{}` (empty mask)                : Bivariant     (check A <: B || B <: A)
//   - `.Unmeasurable` / `.Unreliable`  : Fallback safely to structural comparison.
VARIANCE_MASK_BASE :: ct.Variance_Flags{.Covariant, .Contravariant, .Independent}

// =============================================================================
// Public & Package Entry Points
// =============================================================================

// Measure (and cache) the variance flags for every type parameter of generic symbol `sym_id`.
// Honors explicit TS 4.7 `in` / `out` / `in out` annotations immediately; otherwise probes
// empirically with `TYPE_MARKER_SUPER`, `TYPE_MARKER_SUB`, and `TYPE_MARKER_OTHER`.
@(require_results)
get_type_param_variances :: proc(
	c: ^Checker,
	sym_id: binder.Symbol_Id,
	needed_mask: u64 = ~u64(0),
) -> []ct.Variance_Flags {
	vars, _ := _get_type_param_variances_ex(c, sym_id, needed_mask)
	return vars
}

@(private = "package", require_results)
_get_type_param_variances_ex :: proc(
	c: ^Checker,
	sym_id_in: binder.Symbol_Id,
	needed_mask: u64 = ~u64(0),
) -> (variances: []ct.Variance_Flags, has_explicit: bool) {
	if c == nil || c.pb == nil || sym_id_in == binder.SYMBOL_ID_NONE || needed_mask == 0 {
		return nil, false
	}
	sym_id := binder.get_canonical_symbol(c.pb, sym_id_in)
	if sym_id == binder.SYMBOL_ID_NONE {
		return nil, false
	}

	// O(1) cache hit when all requested parameter positions are already measured.
	cached_entry := _variance_cache_get_ptr(&c.variance_cache, sym_id)
	existing_out: []ct.Variance_Flags
	existing_mask: u64 = 0
	any_explicit := false
	if cached_entry != nil {
		n_cached := len(cached_entry.variances)
		all_cached_mask := (u64(1) << uint(n_cached)) - 1 if n_cached < 64 else ~u64(0)
		req_cached := needed_mask & all_cached_mask
		if (cached_entry.measured_mask & req_cached) == req_cached {
			return cached_entry.variances, cached_entry.has_explicit
		}
		existing_out = cached_entry.variances
		existing_mask = cached_entry.measured_mask
		any_explicit = cached_entry.has_explicit
	}

	// Fast path for built-in Array / ReadonlyArray (always covariant).
	_ensure_globals_cached(c)
	if sym_id == c.global_array_sym || sym_id == c.global_readonly_array_sym {
		arr_v, err := make([]ct.Variance_Flags, 1, arena.allocator(&c.arena))
		if err != nil {
			return nil, false
		}
		arr_v[0] = {.Covariant}
		_variance_cache_put(&c.variance_cache, sym_id, arr_v, u64(1), false)
		return arr_v, false
	}

	// Cycle protection on active variance stack.
	stack_len := len(c.variance_cache.stack)
	for existing, idx in c.variance_cache.stack {
		if existing == sym_id {
			// Mutual recursion cycle (`A -> B -> A`): mark active probe unreliable/unmeasurable
			// so relater falls back safely to structural comparison!
			if idx < stack_len - 1 {
				c.variance_cache.active_reliability |=
					u8(ct.Relation_Result.Reports_Unmeasurable) | u8(ct.Relation_Result.Reports_Unreliable)
			}
			return nil, false
		}
	}

	base_t := get_declared_type_of_symbol(c, sym_id)
	if base_t == ct.TYPE_NONE || base_t == ct.TYPE_ERROR {
		return nil, false
	}
	if ct.store_kind(&c.store, base_t) != .Object {
		return nil, false
	}
	base_obj := ct.store_object(&c.store, base_t)
	base_tparams := ct.object_type_params(&c.store, base_obj)
	if base_obj == nil || len(base_tparams) == 0 {
		return nil, false
	}

	n_params := len(base_tparams)
	all_mask := (u64(1) << uint(n_params)) - 1 if n_params < 64 else ~u64(0)
	req_mask := needed_mask & all_mask
	missing_mask := req_mask & ~existing_mask
	if missing_mask == 0 && len(existing_out) == n_params {
		return existing_out, any_explicit
	}

	tp_stack: [8]ct.Type_Id = ---
	tparams, tp_heap := _stack_or_heap_copy(base_tparams, tp_stack[:], c.heap_alloc)
	if len(tparams) != n_params {
		return nil, false
	}
	defer if tp_heap {
		delete(tparams, c.heap_alloc)
	}

	out := existing_out
	if len(out) != n_params {
		var_buf, out_err := make([]ct.Variance_Flags, n_params, arena.allocator(&c.arena))
		if out_err != nil {
			return nil, false
		}
		out = var_buf
		existing_mask = 0
		missing_mask = req_mask
	}

	_, _ = append(&c.variance_cache.stack, sym_id)
	defer _ = pop(&c.variance_cache.stack)

	// Strictly cap empirical variance probing nesting: never launch nested `_probe_subtype_isolated`
	// probes beyond stack depth 1 (`len(stack) >= 2`). Explicit `in`/`out` annotations are still honored.
	is_nested_probe := len(c.variance_cache.stack) >= 2

	args_stack: [8]ct.Type_Id = ---
	args_buf, ab_heap := _stack_or_heap_alloc(ct.Type_Id, args_stack[:], n_params, c.heap_alloc)
	if len(args_buf) != n_params {
		return nil, false
	}
	defer if ab_heap {
		delete(args_buf, c.heap_alloc)
	}

	shape_checked := false
	is_giant_shape := false
	newly_measured: u64 = 0
	hit_nested_cutoff := false

	for tp, i in tparams {
		bit := u64(1) << uint(i) if i < 64 else u64(0)
		if i < 64 && (missing_mask & bit) == 0 {
			continue
		}

		// 1. Honor explicit TS 4.7 `in`, `out`, `in out` variance annotations immediately (zero probing).
		ast_flags := _get_type_param_ast_flags(c, tp)
		if (.In in ast_flags) && (.Out in ast_flags) {
			out[i] = {.Covariant, .Contravariant}
			any_explicit = true
			newly_measured |= bit
			continue
		}
		if .Out in ast_flags {
			out[i] = {.Covariant}
			any_explicit = true
			newly_measured |= bit
			continue
		}
		if .In in ast_flags {
			out[i] = {.Contravariant}
			any_explicit = true
			newly_measured |= bit
			continue
		}

		// 2. Never run nested empirical probes (`len(stack) >= 2`): mark `.Unmeasurable` on the
		//    local return without poisoning the global cache for future top-level queries.
		if is_nested_probe {
			out[i] = {.Unmeasurable}
			hit_nested_cutoff = true
			continue
		}

		// 3. Skip empirical marker probing on giant fluent/overloaded shapes (`HonoBase`,
		//    `HandlerInterface`, `SelectQueryBuilder`), falling back cleanly to lazy structural checks.
		if !shape_checked {
			shape_checked = true
			ensure_object_members_resolved(c, base_t)
			base_obj_now := ct.store_object(&c.store, base_t)
			is_giant_shape = base_obj_now == nil ||
				len(ct.object_props(&c.store, base_obj_now)) > VARIANCE_MAX_PROPS ||
				len(ct.object_call_sigs(&c.store, base_obj_now)) > VARIANCE_MAX_CALL_SIGS ||
				len(ct.object_construct_sigs(&c.store, base_obj_now)) > VARIANCE_MAX_CONSTRUCT_SIGS
		}
		if is_giant_shape {
			out[i] = {.Unmeasurable}
			newly_measured |= bit
			continue
		}

		// 4. Empirical probing with tight per-probe relater & instantiation budgets.
		copy(args_buf, tparams)
		args_buf[i] = ct.TYPE_MARKER_SUPER
		ref_super, _ := ct.make_type_reference(&c.store, base_t, args_buf)

		args_buf[i] = ct.TYPE_MARKER_SUB
		ref_sub, _ := ct.make_type_reference(&c.store, base_t, args_buf)

		save_rel := c.variance_cache.active_reliability
		c.variance_cache.active_reliability = 0

		vf: ct.Variance_Flags
		is_cov, cov_exceeded := _probe_subtype_isolated(c, ref_sub, ref_super)
		if cov_exceeded {
			vf = {.Unmeasurable}
		} else {
			is_contra, contra_exceeded := _probe_subtype_isolated(c, ref_super, ref_sub)
			if contra_exceeded {
				vf = {.Unmeasurable}
			} else if is_cov && is_contra {
				// Distinguish Independent (unwitnessed) from Bivariant (e.g. method param)!
				args_buf[i] = ct.TYPE_MARKER_OTHER
				ref_other, _ := ct.make_type_reference(&c.store, base_t, args_buf)
				is_indep, other_exceeded := _probe_subtype_isolated(c, ref_other, ref_super)
				if other_exceeded {
					vf = {.Unmeasurable}
				} else if is_indep {
					vf = {.Independent}
				} else {
					vf = {} // Bivariant
				}
			} else if is_cov {
				vf = {.Covariant}
			} else if is_contra {
				vf = {.Contravariant}
			} else {
				// Neither Sub <: Super nor Super <: Sub -> Invariant!
				vf = {.Covariant, .Contravariant}
			}
		}

		if (c.variance_cache.active_reliability & u8(ct.Relation_Result.Reports_Unmeasurable)) != 0 {
			vf += {.Unmeasurable}
		}
		if (c.variance_cache.active_reliability & u8(ct.Relation_Result.Reports_Unreliable)) != 0 {
			vf += {.Unreliable}
		}
		c.variance_cache.active_reliability = save_rel
		out[i] = vf
		newly_measured |= bit
	}

	if hit_nested_cutoff {
		if newly_measured != 0 && existing_mask != 0 {
			_variance_cache_put(&c.variance_cache, sym_id, out, existing_mask | newly_measured, any_explicit)
		}
		return out, any_explicit
	}

	final_mask := (existing_mask | newly_measured) if n_params <= 64 else ~u64(0)
	_variance_cache_put(&c.variance_cache, sym_id, out, final_mask, any_explicit)
	return out, any_explicit
}

// Return true iff `id` is one of the 3 empirical variance marker singletons.
@(private = "package", require_results)
_is_variance_marker :: #force_inline proc "contextless" (id: ct.Type_Id) -> bool {
	return id == ct.TYPE_MARKER_SUPER || id == ct.TYPE_MARKER_SUB || id == ct.TYPE_MARKER_OTHER
}

// Return true iff `type_id` is a generic `Type_Reference` instantiated with any variance marker.
@(private = "package", require_results)
_is_variance_marker_ref :: proc "contextless" (c: ^Checker, type_id: ct.Type_Id) -> bool {
	obj := ct.store_object(&c.store, type_id)
	targs := ct.object_type_args(&c.store, obj)
	if obj == nil || len(targs) == 0 {
		return false
	}
	for a in targs {
		if _is_variance_marker(a) {
			return true
		}
	}
	return false
}

// Run a Subtype relation probe in a completely isolated `Relater_State` with tight relation
// and instantiation budgets so outer coinductive stacks, diagnostics, and relation caches
// are never polluted by `<marker:sub>`/`<marker:super>` probing.
@(private = "file", require_results)
_probe_subtype_isolated :: proc(c: ^Checker, src, tgt: ct.Type_Id) -> (ok: bool, exceeded: bool) {
	saved := c.relater
	saved_inst := c.instantiation_count
	saved_diags := c.diags
	c.diags = nil

	_relater_state_init(&c.relater, c.heap_alloc)
	c.relater.budget_limit = VARIANCE_PROBE_BUDGET_LIMIT
	c.relater.depth_limit = VARIANCE_PROBE_DEPTH_LIMIT
	c.relater.probe_inst_limit = saved_inst + VARIANCE_PROBE_INST_DELTA
	c.relater.probe_type_limit = len(c.store.headers) + VARIANCE_PROBE_TYPE_DELTA
	c.relater.probe_sig_limit = len(c.store.signatures) + VARIANCE_PROBE_SIG_DELTA

	res := is_type_subtype_of(c, src, tgt)

	hit_budget := _probe_budget_exceeded(c)

	_relater_state_destroy(&c.relater)
	c.relater = saved
	c.instantiation_count = saved_inst
	c.diags = saved_diags

	if hit_budget {
		return false, true
	}
	return res, false
}

// Validate explicit TS 4.7 `in` / `out` variance annotations on a generic interface or class
// by empirically probing structural subtyping with `TYPE_MARKER_SUB` / `TYPE_MARKER_SUPER`.
@(private = "package")
_check_explicit_variance_annotations :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	obj_id: ct.Type_Id,
) {
	if c == nil || c.diags == nil || obj_id == ct.TYPE_NONE {
		return
	}
	h := ct.store_header(&c.store, obj_id)
	if h == nil || h.kind != .Object || h.symbol == binder.SYMBOL_ID_NONE {
		return
	}
	obj := ct.store_object(&c.store, obj_id)
	obj_tparams := ct.object_type_params(&c.store, obj)
	if obj == nil || len(obj_tparams) == 0 {
		return
	}

	// Fast exit: 99.9% of generic interfaces have no strict `in` or `out` annotation.
	n_params := len(obj_tparams)
	has_checkable := false
	for tp in obj_tparams {
		f := _get_type_param_ast_flags(c, tp)
		if (.Out in f) != (.In in f) {
			has_checkable = true
			break
		}
	}
	if !has_checkable {
		return
	}

	sym_id := binder.get_canonical_symbol(c.pb, h.symbol)
	if sym_id == binder.SYMBOL_ID_NONE {
		return
	}
	for existing in c.variance_cache.stack {
		if existing == sym_id {
			return
		}
	}

	tp_stack: [8]ct.Type_Id = ---
	tparams, tp_heap := _stack_or_heap_copy(obj_tparams, tp_stack[:], c.heap_alloc)
	if len(tparams) != n_params {
		return
	}
	defer if tp_heap {
		delete(tparams, c.heap_alloc)
	}

	args_stack: [8]ct.Type_Id = ---
	args_buf, ab_heap := _stack_or_heap_alloc(ct.Type_Id, args_stack[:], n_params, c.heap_alloc)
	if len(args_buf) != n_params {
		return
	}
	defer if ab_heap {
		delete(args_buf, c.heap_alloc)
	}

	_, _ = append(&c.variance_cache.stack, sym_id)
	defer _ = pop(&c.variance_cache.stack)

	save_rel := c.variance_cache.active_reliability
	defer c.variance_cache.active_reliability = save_rel

	for tp, i in tparams {
		node, node_file := _get_type_param_ast_node(c, tp)
		if node == nil {
			continue
		}
		want_out := .Out in node.flags
		want_in := .In in node.flags
		if want_out == want_in {
			// Neither or `in out` (invariant is always valid).
			continue
		}

		err_file := node_file if node_file != binder.FILE_ID_NONE else file_id
		if err_file == binder.FILE_ID_NONE || _should_suppress_diags_for_file(c, err_file) {
			continue
		}

		copy(args_buf, tparams)
		args_buf[i] = ct.TYPE_MARKER_SUPER
		ref_super, _ := ct.make_type_reference(&c.store, obj_id, args_buf)
		args_buf[i] = ct.TYPE_MARKER_SUB
		ref_sub, _ := ct.make_type_reference(&c.store, obj_id, args_buf)

		c.variance_cache.active_reliability = 0
		if want_out {
			if ok_sub, exceeded := _probe_subtype_isolated(c, ref_sub, ref_super); !exceeded && !ok_sub {
				emit_diag(
					c,
					err_file,
					node.span,
					diag.DIAG_T_INVALID_TYPE_PARAM,
					"invalid_variance_annotation",
					"covariant",
					"contravariant",
				)
			}
		} else if want_in {
			if ok_sup, exceeded := _probe_subtype_isolated(c, ref_super, ref_sub); !exceeded && !ok_sup {
				emit_diag(
					c,
					err_file,
					node.span,
					diag.DIAG_T_INVALID_TYPE_PARAM,
					"invalid_variance_annotation",
					"contravariant",
					"covariant",
				)
			}
		}
	}
}

@(private = "file", require_results)
_get_type_param_ast_node :: proc(c: ^Checker, tp_id: ct.Type_Id) -> (^ast.Ts_Type_Parameter, binder.File_Id) {
	tp := ct.store_type_param(&c.store, tp_id)
	if tp == nil || tp.symbol == binder.SYMBOL_ID_NONE {
		return nil, binder.FILE_ID_NONE
	}
	sym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, tp.symbol))
	if sym == nil || !binder.symbol_has_decls(sym) {
		return nil, binder.FILE_ID_NONE
	}
	decl_it := binder.symbol_decl_iter(c.pb, sym)
	for ref in binder.symbol_decl_next(&decl_it) {
		f := binder.get_file(c.pb, ref.file)
		if f == nil || int(ref.node) >= len(f.nodes) {
			continue
		}
		if node, ok := f.nodes[ref.node].(^ast.Ts_Type_Parameter); ok && node != nil {
			return node, ref.file
		}
	}
	return nil, binder.FILE_ID_NONE
}

@(private = "file", require_results)
_get_type_param_ast_flags :: proc(c: ^Checker, tp_id: ct.Type_Id) -> ast.Ts_Type_Param_Flags {
	node, _ := _get_type_param_ast_node(c, tp_id)
	if node == nil {
		return {}
	}
	return node.flags
}

// =============================================================================
// Flat Open-Addressed Hash Table Helpers
// =============================================================================

@(private = "file", require_results)
_variance_slot :: #force_inline proc "contextless" (sym: binder.Symbol_Id, mask: u32) -> u32 {
	h := u32(sym) * VARIANCE_FIB_HASH_32
	return (h ~ (h >> 16)) & mask
}

@(private = "file", require_results)
_variance_cache_get_ptr :: proc "contextless" (
	vc: ^Variance_Cache,
	sym: binder.Symbol_Id,
) -> ^Variance_Cache_Entry {
	if vc == nil || len(vc.entries) == 0 || sym == binder.SYMBOL_ID_NONE {
		return nil
	}
	mask := vc.mask
	slot := _variance_slot(sym, mask)
	for {
		e := &vc.entries[slot]
		if e.sym == binder.SYMBOL_ID_NONE {
			return nil
		}
		if e.sym == sym {
			return e
		}
		slot = (slot + 1) & mask
	}
}

@(private = "file")
_variance_cache_put :: proc(
	vc: ^Variance_Cache,
	sym: binder.Symbol_Id,
	variances: []ct.Variance_Flags,
	measured_mask: u64,
	has_explicit: bool,
) {
	if vc == nil || sym == binder.SYMBOL_ID_NONE {
		return
	}
	if len(vc.entries) == 0 {
		if !_variance_cache_grow(vc, VARIANCE_CACHE_INIT_CAP) {
			return
		}
	} else if (u64(vc.count) + 1) * 10 > u64(len(vc.entries)) * 7 {
		if !_variance_cache_grow(vc, u32(len(vc.entries)) << 1) {
			return
		}
	}
	mask := vc.mask
	slot := _variance_slot(sym, mask)
	for {
		e := &vc.entries[slot]
		if e.sym == binder.SYMBOL_ID_NONE {
			e^ = Variance_Cache_Entry{
				sym           = sym,
				variances     = variances,
				measured_mask = measured_mask,
				has_explicit  = has_explicit,
			}
			vc.count += 1
			return
		}
		if e.sym == sym {
			e.variances = variances
			e.measured_mask = measured_mask
			e.has_explicit = has_explicit
			return
		}
		slot = (slot + 1) & mask
	}
}

@(private = "file", require_results)
_variance_cache_grow :: proc(vc: ^Variance_Cache, new_cap: u32) -> bool {
	new_entries, err := make([]Variance_Cache_Entry, int(new_cap), vc.alloc)
	if err != nil {
		return false
	}
	new_mask := new_cap - 1
	for e in vc.entries {
		if e.sym == binder.SYMBOL_ID_NONE {
			continue
		}
		slot := _variance_slot(e.sym, new_mask)
		for new_entries[slot].sym != binder.SYMBOL_ID_NONE {
			slot = (slot + 1) & new_mask
		}
		new_entries[slot] = e
	}
	if vc.entries != nil {
		delete(vc.entries, vc.alloc)
	}
	vc.entries = new_entries
	vc.mask = new_mask
	return true
}
