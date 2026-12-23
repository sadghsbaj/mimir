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

// Cached variance vector for a generic interface, class, or type alias symbol.
// `sym == binder.SYMBOL_ID_NONE` marks an empty slot.
Variance_Cache_Entry :: struct {
	sym:          binder.Symbol_Id,
	variances:    []ct.Variance_Flags,
	has_explicit: bool,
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
) -> []ct.Variance_Flags {
	vars, _ := _get_type_param_variances_ex(c, sym_id)
	return vars
}

@(private = "package", require_results)
_get_type_param_variances_ex :: proc(
	c: ^Checker,
	sym_id_in: binder.Symbol_Id,
) -> (variances: []ct.Variance_Flags, has_explicit: bool) {
	if c == nil || c.pb == nil || sym_id_in == binder.SYMBOL_ID_NONE {
		return nil, false
	}
	sym_id := binder.get_canonical_symbol(c.pb, sym_id_in)
	if sym_id == binder.SYMBOL_ID_NONE {
		return nil, false
	}

	// O(1) cache hit.
	if cached, exp, found := _variance_cache_get(&c.variance_cache, sym_id); found {
		return cached, exp
	}

	// Fast path for built-in Array / ReadonlyArray (always covariant).
	_ensure_globals_cached(c)
	if sym_id == c.global_array_sym || sym_id == c.global_readonly_array_sym {
		arr_v, err := make([]ct.Variance_Flags, 1, arena.allocator(&c.arena))
		if err != nil {
			return nil, false
		}
		arr_v[0] = {.Covariant}
		_variance_cache_put(&c.variance_cache, sym_id, arr_v, false)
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
	tp_stack: [8]ct.Type_Id = ---
	tparams, tp_heap := _stack_or_heap_copy(base_tparams, tp_stack[:], c.heap_alloc)
	if len(tparams) != n_params {
		return nil, false
	}
	defer if tp_heap {
		delete(tparams, c.heap_alloc)
	}

	out, out_err := make([]ct.Variance_Flags, n_params, arena.allocator(&c.arena))
	if out_err != nil {
		return nil, false
	}

	_, _ = append(&c.variance_cache.stack, sym_id)
	defer _ = pop(&c.variance_cache.stack)

	args_stack: [8]ct.Type_Id = ---
	args_buf, ab_heap := _stack_or_heap_alloc(ct.Type_Id, args_stack[:], n_params, c.heap_alloc)
	if len(args_buf) != n_params {
		return nil, false
	}
	defer if ab_heap {
		delete(args_buf, c.heap_alloc)
	}

	any_explicit := false
	for tp, i in tparams {
		// 1. Honor explicit TS 4.7 `in`, `out`, `in out` variance annotations immediately.
		ast_flags := _get_type_param_ast_flags(c, tp)
		if (.In in ast_flags) && (.Out in ast_flags) {
			out[i] = {.Covariant, .Contravariant}
			any_explicit = true
			continue
		}
		if .Out in ast_flags {
			out[i] = {.Covariant}
			any_explicit = true
			continue
		}
		if .In in ast_flags {
			out[i] = {.Contravariant}
			any_explicit = true
			continue
		}

		// 2. Empirical probing: instantiate Target<..., Marker, ...> and test Subtype relation!
		copy(args_buf, tparams)
		args_buf[i] = ct.TYPE_MARKER_SUPER
		ref_super, _ := ct.make_type_reference(&c.store, base_t, args_buf)

		args_buf[i] = ct.TYPE_MARKER_SUB
		ref_sub, _ := ct.make_type_reference(&c.store, base_t, args_buf)

		save_rel := c.variance_cache.active_reliability
		c.variance_cache.active_reliability = 0

		is_cov := _probe_subtype_isolated(c, ref_sub, ref_super)
		is_contra := _probe_subtype_isolated(c, ref_super, ref_sub)

		vf: ct.Variance_Flags
		if is_cov && is_contra {
			// Distinguish Independent (unwitnessed) from Bivariant (e.g. method param)!
			args_buf[i] = ct.TYPE_MARKER_OTHER
			ref_other, _ := ct.make_type_reference(&c.store, base_t, args_buf)
			if _probe_subtype_isolated(c, ref_other, ref_super) {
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

		if (c.variance_cache.active_reliability & u8(ct.Relation_Result.Reports_Unmeasurable)) != 0 {
			vf += {.Unmeasurable}
		}
		if (c.variance_cache.active_reliability & u8(ct.Relation_Result.Reports_Unreliable)) != 0 {
			vf += {.Unreliable}
		}
		c.variance_cache.active_reliability = save_rel
		out[i] = vf
	}

	_variance_cache_put(&c.variance_cache, sym_id, out, any_explicit)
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

// Run a Subtype relation probe in a completely isolated `Relater_State` so outer coinductive
// stacks and mismatch diagnostics are never polluted by variance probing.
@(private = "file", require_results)
_probe_subtype_isolated :: proc(c: ^Checker, src, tgt: ct.Type_Id) -> bool {
	saved := c.relater
	_relater_state_init(&c.relater, c.heap_alloc)
	res := is_type_subtype_of(c, src, tgt)
	_relater_state_destroy(&c.relater)
	c.relater = saved
	return res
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

		if want_out {
			if !_probe_subtype_isolated(c, ref_sub, ref_super) {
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
			if !_probe_subtype_isolated(c, ref_super, ref_sub) {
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
_variance_cache_get :: proc "contextless" (
	vc: ^Variance_Cache,
	sym: binder.Symbol_Id,
) -> ([]ct.Variance_Flags, bool, bool) {
	if vc == nil || len(vc.entries) == 0 || sym == binder.SYMBOL_ID_NONE {
		return nil, false, false
	}
	mask := vc.mask
	slot := _variance_slot(sym, mask)
	for {
		e := vc.entries[slot]
		if e.sym == binder.SYMBOL_ID_NONE {
			return nil, false, false
		}
		if e.sym == sym {
			return e.variances, e.has_explicit, true
		}
		slot = (slot + 1) & mask
	}
}

@(private = "file")
_variance_cache_put :: proc(
	vc: ^Variance_Cache,
	sym: binder.Symbol_Id,
	variances: []ct.Variance_Flags,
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
				sym          = sym,
				variances    = variances,
				has_explicit = has_explicit,
			}
			vc.count += 1
			return
		}
		if e.sym == sym {
			e.variances = variances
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
