#+vet explicit-allocators
package checker

import "core:mem"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import binder "mimir_check:binder"
import ct "mimir_check:types"

// =============================================================================
// Pure Structural & Explicit Variance Engine (Zero Marker Probing)
// =============================================================================

@(private = "file")
VARIANCE_CACHE_INIT_CAP :: u32(32)

@(private = "file")
VARIANCE_FIB_HASH_32 :: u32(2654435769)

@(private = "file")
VARIANCE_WALK_MAX_DEPTH :: 24

@(private = "file")
VARIANCE_WALK_MAX_VISITED :: 2048

// Cached variance vector for a generic interface, class, or type alias symbol.
// `sym == binder.SYMBOL_ID_NONE` marks an empty slot.
// `measured_mask` bit `i` == 1 iff type parameter `i` has been measured (for `i < 64`).
Variance_Cache_Entry :: struct {
	sym:           binder.Symbol_Id,
	variances:     []ct.Variance_Flags,
	measured_mask: u64,
	has_explicit:  bool,
}

// Per-checker variance table + active cycle-detection stack + interned `this`-arg view cache.
Variance_Cache :: struct {
	entries:            []Variance_Cache_Entry,
	count:              u32,
	mask:               u32,
	stack:              [dynamic]binder.Symbol_Id,
	active_reliability: u8,
	alloc:              mem.Allocator,
	this_arg_cache:     Steady_Pair_Map, // (type_id, this_arg) -> view Type_Id
}

@(private = "package")
_variance_cache_init :: proc(vc: ^Variance_Cache, allocator: mem.Allocator) {
	vc^ = {}
	vc.alloc = allocator
	vc.stack, _ = make([dynamic]binder.Symbol_Id, 0, 16, allocator)
	vc.this_arg_cache.alloc = allocator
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
	_steady_pair_map_destroy(&vc.this_arg_cache)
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
// Honors explicit TS 4.7 `in` / `out` / `in out` annotations immediately; otherwise computes
// exact structural variance via a pure read-only type-graph walk (zero marker instantiations,
// zero relater calls, O(shape size) even on 100-overload / 80-method generic classes).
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

	// Fast path for built-in covariant containers (Array, ReadonlyArray, Promise, PromiseLike).
	_ensure_globals_cached(c)
	if sym_id == c.global_array_sym ||
		sym_id == c.global_readonly_array_sym ||
		sym_id == c.global_promise_sym ||
		sym_id == c.global_promise_like_sym {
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
			// Mutual recursion cycle (`A -> B -> A`): mark active walk unmeasurable/unreliable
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
	base_h := ct.store_header(&c.store, base_t)
	if base_h == nil || base_h.kind != .Object {
		return nil, false
	}
	// Do not measure or cache incomplete symbols while their members are still being resolved.
	if .Members_Resolving in base_h.object_flags {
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

	members_ensured := false
	newly_measured: u64 = 0

	for tp, i in tparams {
		bit := u64(1) << uint(i) if i < 64 else u64(0)
		if i < 64 && (missing_mask & bit) == 0 {
			continue
		}

		// 1. Honor explicit TS 4.7 `in`, `out`, `in out` variance annotations immediately.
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

		// 2. Ensure declared members are resolved once before walking the structural graph.
		if !members_ensured {
			members_ensured = true
			ensure_object_members_resolved(c, base_t)
			if bh := ct.store_header(&c.store, base_t); bh == nil || (.Members_Resolving in bh.object_flags) {
				out[i] = {.Unmeasurable}
				continue
			}
		}

		// 3. Pure read-only structural type-graph walk for `tp` at parameter index `i`.
		save_rel := c.variance_cache.active_reliability
		c.variance_cache.active_reliability = 0

		acc := _measure_structural_variance_of_param(c, sym_id, base_t, tp, i)
		vf := _acc_to_variance_flags(acc)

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

	if newly_measured != 0 {
		final_mask := (existing_mask | newly_measured) if n_params <= 64 else ~u64(0)
		_variance_cache_put(&c.variance_cache, sym_id, out, final_mask, any_explicit)
	}
	return out, any_explicit
}

// Return true iff `id` is one of the 3 legacy variance marker singletons.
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

// Validate explicit TS 4.7 `in` / `out` variance annotations on a generic interface or class
// using the pure structural variance walker (zero marker instantiations, zero `<marker:sub>` leaks).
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

		c.variance_cache.active_reliability = 0
		acc := _measure_structural_variance_of_param(c, sym_id, obj_id, tp, i)
		if acc.unmeasurable {
			continue
		}

		if want_out && acc.seen_contra {
			emit_diag(
				c,
				err_file,
				node.span,
				diag.DIAG_T_INVALID_TYPE_PARAM,
				"invalid_variance_annotation",
				"covariant",
				"contravariant",
			)
		} else if want_in && acc.seen_cov {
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

// =============================================================================
// Pure Structural Variance Graph Walker
// =============================================================================

@(private = "file")
_Var_Polarity :: enum u8 {
	Covariant     = 0,
	Contravariant = 1,
	Bivariant     = 2,
	Invariant     = 3,
}

@(private = "file")
_Struct_Var_Acc :: struct {
	seen_cov:       bool,
	seen_contra:    bool,
	seen_bivariant: bool,
	unmeasurable:   bool,
	unreliable:     bool,
}

@(private = "file", require_results)
_var_flip :: #force_inline proc "contextless" (pol: _Var_Polarity) -> _Var_Polarity {
	switch pol {
	case .Covariant:
		return .Contravariant
	case .Contravariant:
		return .Covariant
	case .Bivariant:
		return .Bivariant
	case .Invariant:
		return .Invariant
	}
	return .Invariant
}

// Exact 4x4 polarity composition `compose(outer, inner)`:
//   - Covariant     ∘ X = X
//   - Contravariant ∘ Covariant = Contravariant, ∘ Contravariant = Covariant, ∘ Biv = Biv, ∘ Inv = Inv
//   - Bivariant     ∘ Invariant = Invariant, ∘ anything else = Bivariant
//   - Invariant     ∘ Bivariant = Bivariant, ∘ anything else = Invariant
@(private = "file", require_results)
_var_compose :: #force_inline proc "contextless" (outer: _Var_Polarity, inner_base: ct.Variance_Flags) -> _Var_Polarity {
	if inner_base == {.Covariant} {
		return outer
	}
	if inner_base == {.Contravariant} {
		return _var_flip(outer)
	}
	if inner_base == {.Covariant, .Contravariant} {
		return .Invariant
	}
	// Bivariant (`{}`): `F<Sub> <: F<Base>` AND `F<Base> <: F<Sub>`, so even inside Invariant
	// positions both directions reduce to `A <: B || B <: A` (Bivariant).
	return .Bivariant
}

@(private = "file")
_var_record :: #force_inline proc "contextless" (acc: ^_Struct_Var_Acc, pol: _Var_Polarity) {
	switch pol {
	case .Covariant:
		acc.seen_cov = true
	case .Contravariant:
		acc.seen_contra = true
	case .Bivariant:
		acc.seen_bivariant = true
	case .Invariant:
		acc.seen_cov = true
		acc.seen_contra = true
	}
}

@(private = "file", require_results)
_acc_to_variance_flags :: #force_inline proc "contextless" (acc: _Struct_Var_Acc) -> ct.Variance_Flags {
	vf: ct.Variance_Flags
	if acc.seen_cov && acc.seen_contra {
		vf = {.Covariant, .Contravariant}
	} else if acc.seen_cov {
		vf = {.Covariant}
	} else if acc.seen_contra {
		vf = {.Contravariant}
	} else if acc.seen_bivariant {
		vf = {} // Bivariant
	} else {
		vf = {.Independent}
	}
	if acc.unmeasurable {
		vf += {.Unmeasurable}
	}
	if acc.unreliable {
		vf += {.Unreliable}
	}
	return vf
}

// Small stack-backed open-addressed set of visited `(type_id, polarity)` pairs,
// spilling cleanly to heap only for very large generic graphs.
@(private = "file")
_VAR_VISITED_INLINE_CAP :: 32 // power of two (256 B inline)

@(private = "file")
_Var_Visited_Set :: struct {
	inline_keys: [_VAR_VISITED_INLINE_CAP]u64,
	heap_keys:   []u64,
	count:       u32,
	mask:        u32,
	alloc:       mem.Allocator,
}

@(private = "file")
_var_visited_init :: proc(vs: ^_Var_Visited_Set, alloc: mem.Allocator) {
	vs.inline_keys = {}
	vs.heap_keys = nil
	vs.count = 0
	vs.mask = _VAR_VISITED_INLINE_CAP - 1
	vs.alloc = alloc
}

@(private = "file")
_var_visited_destroy :: proc(vs: ^_Var_Visited_Set) {
	if vs.heap_keys != nil && vs.alloc.procedure != nil {
		delete(vs.heap_keys, vs.alloc)
		vs.heap_keys = nil
	}
}

@(private = "file", require_results)
_var_visited_enter :: proc(vs: ^_Var_Visited_Set, tid: ct.Type_Id, pol: _Var_Polarity) -> (entered: bool, overflow: bool) {
	key := (u64(tid) << 2) | u64(pol) | (u64(1) << 63) // non-zero sentinel bit
	keys := vs.heap_keys if vs.heap_keys != nil else vs.inline_keys[:]

	if (vs.count + 1) * 4 >= u32(len(keys)) * 3 {
		if len(keys) >= VARIANCE_WALK_MAX_VISITED {
			return false, true
		}
		new_cap := u32(len(keys)) * 2
		new_keys, err := make([]u64, int(new_cap), vs.alloc)
		if err != nil {
			return false, true
		}
		new_mask := new_cap - 1
		for k in keys {
			if k == 0 {
				continue
			}
			s := u32((k * 11400714819323198485) >> 32) & new_mask
			for new_keys[s] != 0 {
				s = (s + 1) & new_mask
			}
			new_keys[s] = k
		}
		if vs.heap_keys != nil {
			delete(vs.heap_keys, vs.alloc)
		}
		vs.heap_keys = new_keys
		vs.mask = new_mask
		keys = new_keys
	}

	mask := vs.mask
	slot := u32((key * 11400714819323198485) >> 32) & mask
	for {
		existing := keys[slot]
		if existing == 0 {
			keys[slot] = key
			vs.count += 1
			return true, false
		}
		if existing == key {
			return false, false
		}
		slot = (slot + 1) & mask
	}
}

@(private = "file")
_Struct_Var_Ctx :: struct {
	c:             ^Checker,
	root_sym:      binder.Symbol_Id,
	root_obj:      ct.Type_Id,
	root_this_tp:  ct.Type_Id,
	target_tp:     ct.Type_Id,
	param_idx:     int,
	visited:       _Var_Visited_Set,
	acc:           _Struct_Var_Acc,
}

@(private = "file", require_results)
_measure_structural_variance_of_param :: proc(
	c: ^Checker,
	root_sym: binder.Symbol_Id,
	root_obj_id: ct.Type_Id,
	target_tp: ct.Type_Id,
	param_idx: int,
) -> _Struct_Var_Acc {
	obj := ct.store_object(&c.store, root_obj_id)
	if obj == nil {
		return _Struct_Var_Acc{unmeasurable = true}
	}

	ctx: _Struct_Var_Ctx
	ctx.c = c
	ctx.root_sym = root_sym
	ctx.root_obj = root_obj_id
	ctx.root_this_tp = obj.this_type
	ctx.target_tp = target_tp
	ctx.param_idx = param_idx
	_var_visited_init(&ctx.visited, c.heap_alloc)
	defer _var_visited_destroy(&ctx.visited)

	_walk_object_members_for_variance(&ctx, root_obj_id, .Covariant, 0)
	return ctx.acc
}

@(private = "file")
_walk_object_members_for_variance :: proc(
	ctx: ^_Struct_Var_Ctx,
	obj_id: ct.Type_Id,
	pol: _Var_Polarity,
	depth: int,
) {
	c := ctx.c
	obj := ct.store_object(&c.store, obj_id)
	if obj == nil {
		return
	}

	// Walk by index (re-fetching slice header each step because recursive `get_type_param_variances`
	// or `ensure_object_members_resolved` on nested types can grow `c.store.members`!).
	prop_count := len(ct.object_props(&c.store, obj))
	for i in 0 ..< prop_count {
		if ctx.acc.unmeasurable {
			return
		}
		p := ct.object_props(&c.store, ct.store_object(&c.store, obj_id))[i]
		_walk_type_for_variance(ctx, p.type_id, pol, depth + 1)
		if !ctx.acc.unmeasurable && p.write_type_id != ct.TYPE_NONE && p.write_type_id != p.type_id {
			_walk_type_for_variance(ctx, p.write_type_id, _var_flip(pol), depth + 1)
		}
	}

	call_count := len(ct.object_call_sigs(&c.store, ct.store_object(&c.store, obj_id)))
	for i in 0 ..< call_count {
		if ctx.acc.unmeasurable {
			return
		}
		sid := ct.object_call_sigs(&c.store, ct.store_object(&c.store, obj_id))[i]
		_walk_sig_for_variance(ctx, sid, pol, depth + 1)
	}

	ctor_count := len(ct.object_construct_sigs(&c.store, ct.store_object(&c.store, obj_id)))
	for i in 0 ..< ctor_count {
		if ctx.acc.unmeasurable {
			return
		}
		sid := ct.object_construct_sigs(&c.store, ct.store_object(&c.store, obj_id))[i]
		_walk_sig_for_variance(ctx, sid, pol, depth + 1)
	}

	idx_count := len(ct.object_index_infos(&c.store, ct.store_object(&c.store, obj_id)))
	for i in 0 ..< idx_count {
		if ctx.acc.unmeasurable {
			return
		}
		ii := ct.object_index_infos(&c.store, ct.store_object(&c.store, obj_id))[i]
		if ii.key_type != ct.TYPE_NONE && _type_mentions_target_tp(c, ii.key_type, ctx.target_tp, ct.MAPPER_ID_NONE, 0) {
			ctx.acc.unmeasurable = true
			return
		}
		_walk_type_for_variance(ctx, ii.value_type, pol, depth + 1)
	}
}

@(private = "file")
_walk_sig_for_variance :: proc(
	ctx: ^_Struct_Var_Ctx,
	sig_id: ct.Sig_Id,
	pol: _Var_Polarity,
	depth: int,
) {
	if sig_id == ct.SIG_ID_NONE || ctx.acc.unmeasurable {
		return
	}
	c := ctx.c
	sig := ct.store_signature(&c.store, sig_id)
	if sig == nil {
		return
	}

	// Copy signature header fields so recursive variance queries cannot invalidate pointers.
	is_method := sig.is_method
	this_param := sig.this_param
	ret_type := sig.return_type
	pred_type := sig.predicate.type_id
	param_count := len(sig.params)

	// Method signatures (and all functions when `!strictFunctionTypes`) check parameters bivariantly,
	// EXCEPT callback parameters (single-call-signature function types without type predicates),
	// which TypeScript relates contravariantly so `Promise<T>.then(cb: (v: T) => R)` is covariant
	// rather than bivariant (`tsgo` `relater.go:1581`)!
	use_bivariant_params := is_method || !c.opts.strict_function_types
	param_pol := _var_compose(pol, {}) if use_bivariant_params else _var_flip(pol)

	if this_param != ct.TYPE_NONE {
		_walk_type_for_variance(ctx, this_param, param_pol, depth + 1)
		if ctx.acc.unmeasurable {
			return
		}
	}

	for pi in 0 ..< param_count {
		pt := ct.store_signature(&c.store, sig_id).params[pi].type_id
		eff_pol := param_pol
		if use_bivariant_params && _is_callback_param_type(c, pt) {
			eff_pol = _var_flip(pol)
		}
		_walk_type_for_variance(ctx, pt, eff_pol, depth + 1)
		if ctx.acc.unmeasurable {
			return
		}
	}

	_walk_type_for_variance(ctx, ret_type, pol, depth + 1)
	if !ctx.acc.unmeasurable && pred_type != ct.TYPE_NONE {
		_walk_type_for_variance(ctx, pred_type, pol, depth + 1)
	}
}

@(private = "file")
_walk_type_for_variance :: proc(
	ctx: ^_Struct_Var_Ctx,
	tid: ct.Type_Id,
	pol: _Var_Polarity,
	depth: int,
) {
	if tid < ct.TYPE_FIRST_DYNAMIC || ctx.acc.unmeasurable {
		return
	}
	if tid == ctx.target_tp {
		_var_record(&ctx.acc, pol)
		return
	}
	c := ctx.c
	// Polymorphic `this` of the measured class/interface in contravariant/invariant position
	// flips variance on self-recursion (`interface Bad<T> { val: T; fn: (x: this) => void }`).
	if ctx.root_this_tp != ct.TYPE_NONE && tid == ctx.root_this_tp {
		if pol == .Contravariant || pol == .Invariant {
			ctx.acc.unmeasurable = true
		}
		return
	}
	if depth >= VARIANCE_WALK_MAX_DEPTH {
		if _type_mentions_target_tp(c, tid, ctx.target_tp, ct.MAPPER_ID_NONE, 0) {
			ctx.acc.unmeasurable = true
		}
		return
	}

	h := ct.store_header(&c.store, tid)
	if h == nil {
		return
	}
	kind := h.kind
	#partial switch kind {
	case .Intrinsic, .Literal, .Unique_Symbol, .Type_Parameter:
		return
	}

	// O(1) cached skip: concrete closed types without type variables can NEVER mention `target_tp`
	// or `root_this_tp`!
	if !could_contain_type_variables(c, tid) {
		return
	}

	entered, overflow := _var_visited_enter(&ctx.visited, tid, pol)
	if overflow {
		ctx.acc.unmeasurable = true
		return
	}
	if !entered {
		return
	}

	#partial switch kind {
	case .Union:
		u := ct.store_union(&c.store, tid)
		if u == nil {
			return
		}
		n := len(u.types)
		for i in 0 ..< n {
			m := ct.store_union(&c.store, tid).types[i]
			_walk_type_for_variance(ctx, m, pol, depth + 1)
			if ctx.acc.unmeasurable {
				return
			}
		}

	case .Intersection:
		inter := ct.store_intersection(&c.store, tid)
		if inter == nil {
			return
		}
		n := len(inter.types)
		for i in 0 ..< n {
			m := ct.store_intersection(&c.store, tid).types[i]
			_walk_type_for_variance(ctx, m, pol, depth + 1)
			if ctx.acc.unmeasurable {
				return
			}
		}

	case .Tuple:
		tup := ct.store_tuple(&c.store, tid)
		if tup == nil {
			return
		}
		n := len(tup.elem_types)
		for i in 0 ..< n {
			el := ct.store_tuple(&c.store, tid).elem_types[i]
			_walk_type_for_variance(ctx, el, pol, depth + 1)
			if ctx.acc.unmeasurable {
				return
			}
		}

	case .Object:
		obj_flags := h.object_flags
		obj := ct.store_object(&c.store, tid)
		if obj == nil {
			return
		}

		// Case A: Generic `Type_Reference` (`Box<T>`, `Array<T>`, `Self<T>`, `Map<K, V>`).
		if (.Reference in obj_flags) && obj.target != ct.TYPE_NONE {
			target_t := obj.target
			targs_raw := ct.object_type_args(&c.store, obj)
			if len(targs_raw) == 0 {
				return
			}
			targs_stack: [8]ct.Type_Id = ---
			targs, targs_heap := _stack_or_heap_copy(targs_raw, targs_stack[:], c.heap_alloc)
			if len(targs) != len(targs_raw) {
				ctx.acc.unmeasurable = true
				return
			}
			defer if targs_heap {
				delete(targs, c.heap_alloc)
			}

			th := ct.store_header(&c.store, target_t)
			target_sym := binder.get_canonical_symbol(c.pb, th.symbol) if (th != nil && th.symbol != binder.SYMBOL_ID_NONE) else binder.SYMBOL_ID_NONE

			// Fast path: built-in covariant containers (`Array<E>`, `ReadonlyArray<E>`, `Promise<E>`, `PromiseLike<E>`).
			if target_sym != binder.SYMBOL_ID_NONE &&
				(target_sym == c.global_array_sym ||
					target_sym == c.global_readonly_array_sym ||
					target_sym == c.global_promise_sym ||
					target_sym == c.global_promise_like_sym) {
				_walk_type_for_variance(ctx, targs[0], pol, depth + 1)
				return
			}

			// Subcase A1: Direct self-recursion (`Tree<T> { children: Tree<T>[] }`,
			// `SelectQueryBuilder<DB, TB, O & Extra>`).
			if target_sym != binder.SYMBOL_ID_NONE && target_sym == ctx.root_sym {
				for arg, j in targs {
					mentions_tp := arg == ctx.target_tp ||
						(could_contain_type_variables(c, arg) && _type_mentions_target_tp(c, arg, ctx.target_tp, ct.MAPPER_ID_NONE, 0))
					mentions_this := ctx.root_this_tp != ct.TYPE_NONE &&
						(arg == ctx.root_this_tp ||
							(could_contain_type_variables(c, arg) && _type_mentions_target_tp(c, arg, ctx.root_this_tp, ct.MAPPER_ID_NONE, 0)))
					if !mentions_tp && !mentions_this {
						continue
					}
					if mentions_this && (pol == .Contravariant || pol == .Invariant) {
						ctx.acc.unmeasurable = true
						return
					}
					if !mentions_tp {
						continue
					}
					// Only covariant same-position self-recursion is a variance-preserving fixed point.
					if j != ctx.param_idx || pol != .Covariant {
						ctx.acc.unmeasurable = true
						return
					}
					if arg == ctx.target_tp {
						// Pure identity self-recursion `Self<..., T, ...>` in covariant position.
						continue
					}
					// Compound covariant self-arg (e.g. `SelectQueryBuilder<DB, TB, O & Extra>`):
					// verify `arg` is purely covariant in `target_tp` (no contravariant flip!).
					sub_ctx: _Struct_Var_Ctx
					sub_ctx.c = c
					sub_ctx.root_sym = ctx.root_sym
					sub_ctx.root_obj = ctx.root_obj
					sub_ctx.root_this_tp = ctx.root_this_tp
					sub_ctx.target_tp = ctx.target_tp
					sub_ctx.param_idx = ctx.param_idx
					_var_visited_init(&sub_ctx.visited, c.heap_alloc)
					_walk_type_for_variance(&sub_ctx, arg, .Covariant, depth + 1)
					_var_visited_destroy(&sub_ctx.visited)
					if sub_ctx.acc.seen_contra || sub_ctx.acc.unmeasurable {
						ctx.acc.unmeasurable = true
						return
					}
				}
				return
			}

			// Subcase A2: External generic reference (`Foo<A0, A1, ...>`).
			// Only query `Foo`'s variances for argument positions that actually mention `target_tp`!
			needed_mask: u64 = 0
			any_over_64 := false
			for arg, j in targs {
				if arg == ctx.target_tp ||
					(could_contain_type_variables(c, arg) &&
						_type_mentions_target_tp(c, arg, ctx.target_tp, ct.MAPPER_ID_NONE, 0)) {
					if j < 64 {
						needed_mask |= (u64(1) << uint(j))
					} else {
						any_over_64 = true
					}
				}
			}
			if needed_mask == 0 && !any_over_64 {
				return
			}
			if any_over_64 {
				needed_mask = ~u64(0)
			}
			if target_sym == binder.SYMBOL_ID_NONE {
				ctx.acc.unmeasurable = true
				return
			}

			sub_vars, _ := _get_type_param_variances_ex(c, target_sym, needed_mask)
			if len(sub_vars) == 0 {
				// Mutual recursion cycle (`A -> B -> A`) or unresolvable target.
				ctx.acc.unmeasurable = true
				return
			}
			for arg, j in targs {
				if j < 64 && (needed_mask & (u64(1) << uint(j))) == 0 {
					continue
				}
				if j >= len(sub_vars) {
					ctx.acc.unmeasurable = true
					return
				}
				sv := sub_vars[j]
				if .Unmeasurable in sv {
					ctx.acc.unmeasurable = true
					return
				}
				if .Unreliable in sv {
					ctx.acc.unreliable = true
				}
				base_v := sv & VARIANCE_MASK_BASE
				if base_v == {.Independent} {
					continue
				}
				composed_pol := _var_compose(pol, base_v)
				_walk_type_for_variance(ctx, arg, composed_pol, depth + 1)
				if ctx.acc.unmeasurable {
					return
				}
			}
			return
		}

		// Case B: Uninstantiated nominal class/interface cannot introduce `target_tp` unless self.
		if (.Class in obj_flags) || (.Interface in obj_flags) {
			if tid == ctx.root_obj && (pol == .Contravariant || pol == .Invariant) {
				ctx.acc.unmeasurable = true
			}
			return
		}

		// Case C: Anonymous object / function type literal / method callable wrapper.
		ensure_object_members_resolved(c, tid)
		_walk_object_members_for_variance(ctx, tid, pol, depth)

	case .Index:
		// `keyof X` is contravariant in `X` (`Sub <: Base` => `keyof Base <: keyof Sub`).
		if idx := ct.store_index_type(&c.store, tid); idx != nil {
			_walk_type_for_variance(ctx, idx.target, _var_flip(pol), depth + 1)
		}

	case .Indexed_Access:
		if ia := ct.store_indexed_access(&c.store, tid); ia != nil {
			obj_t := ia.object_type
			idx_t := ia.index_type
			if _type_mentions_target_tp(c, idx_t, ctx.target_tp, ct.MAPPER_ID_NONE, 0) {
				ctx.acc.unmeasurable = true
				return
			}
			_walk_type_for_variance(ctx, obj_t, pol, depth + 1)
		}

	case .Conditional:
		cd_ptr := ct.store_conditional(&c.store, tid)
		if cd_ptr == nil {
			return
		}
		cd := cd_ptr^
		check_mentions := _type_mentions_target_tp(c, cd.check_type, ctx.target_tp, cd.mapper, 0)
		extends_mentions := _type_mentions_target_tp(c, cd.extends_type, ctx.target_tp, cd.mapper, 0)
		if check_mentions || extends_mentions {
			// Exact sound recognition for distributive `Exclude<T, U>` / `NonNullable<T>` / `noUndefined<T>`
			// (`T extends U ? never : T` where `U` does not mention `target_tp`): strictly monotone/covariant!
			if cd.is_distributive && check_mentions && !extends_mentions && _is_exclude_conditional(c, cd) {
				mapped_chk := _apply_mapper_if_tp(c, cd.check_type, cd.mapper)
				_walk_type_for_variance(ctx, mapped_chk, pol, depth + 1)
				return
			}
			ctx.acc.unmeasurable = true
			return
		}
		// `target_tp` does not appear in check/extends; check true/false branches (accounting for lazy AST branches).
		if cd.mapper == ct.MAPPER_ID_NONE {
			if cd.true_type != ct.TYPE_NONE && cd.false_type != ct.TYPE_NONE {
				_walk_type_for_variance(ctx, cd.true_type, pol, depth + 1)
				if !ctx.acc.unmeasurable {
					_walk_type_for_variance(ctx, cd.false_type, pol, depth + 1)
				}
			} else if _has_real_decl(cd.decl) && is_type_param_possibly_referenced(c, ctx.target_tp, cd.decl) {
				ctx.acc.unmeasurable = true
			}
		} else {
			if _mapper_targets_mention_tp(c, cd.mapper, ctx.target_tp, 0, nil) ||
				(cd.true_type != ct.TYPE_NONE && _type_mentions_target_tp(c, cd.true_type, ctx.target_tp, cd.mapper, 0)) ||
				(cd.false_type != ct.TYPE_NONE && _type_mentions_target_tp(c, cd.false_type, ctx.target_tp, cd.mapper, 0)) {
				ctx.acc.unmeasurable = true
			}
		}

	case .Mapped:
		md_ptr := ct.store_mapped(&c.store, tid)
		if md_ptr == nil {
			return
		}
		md := md_ptr^
		if md.name_type != ct.TYPE_NONE && _type_mentions_target_tp(c, md.name_type, ctx.target_tp, md.mapper, 0) {
			ctx.acc.unmeasurable = true
			return
		}
		con_mentions := _type_mentions_target_tp(c, md.constraint_type, ctx.target_tp, md.mapper, 0)
		if con_mentions {
			// Homomorphic `{ [P in keyof X]: ... }` without `as` key remapping is covariant in `X`
			// for the key set; walk `X` with `pol` and check `template_type` below.
			if md.name_type == ct.TYPE_NONE {
				if idx_t := ct.store_index_type(&c.store, md.constraint_type); idx_t != nil {
					mapped_idx_tgt := _apply_mapper_if_tp(c, idx_t.target, md.mapper)
					_walk_type_for_variance(ctx, mapped_idx_tgt, pol, depth + 1)
					if ctx.acc.unmeasurable {
						return
					}
				} else {
					ctx.acc.unmeasurable = true
					return
				}
			} else {
				ctx.acc.unmeasurable = true
				return
			}
		}
		if md.mapper == ct.MAPPER_ID_NONE {
			_walk_type_for_variance(ctx, md.template_type, pol, depth + 1)
		} else if _type_mentions_target_tp(c, md.template_type, ctx.target_tp, md.mapper, 0) {
			// Resolve simple `template_type` mapped directly (e.g. `T[P]` under `T -> target_tp` is covariant!).
			if ia := ct.store_indexed_access(&c.store, md.template_type); ia != nil && ia.index_type == md.type_param {
				mapped_obj := _apply_mapper_if_tp(c, ia.object_type, md.mapper)
				_walk_type_for_variance(ctx, mapped_obj, pol, depth + 1)
			} else {
				ctx.acc.unmeasurable = true
			}
		}

	case .Template_Literal:
		tpl := ct.store_template_literal(&c.store, tid)
		if tpl == nil {
			return
		}
		n := len(tpl.types)
		for i in 0 ..< n {
			et := ct.store_template_literal(&c.store, tid).types[i]
			_walk_type_for_variance(ctx, et, pol, depth + 1)
			if ctx.acc.unmeasurable {
				return
			}
		}

	case .String_Mapping:
		if sm := ct.store_string_mapping(&c.store, tid); sm != nil {
			_walk_type_for_variance(ctx, sm.target, pol, depth + 1)
		}

	case .Substitution:
		if sub := ct.store_substitution(&c.store, tid); sub != nil {
			base_t := sub.base_type
			con_t := sub.constraint
			_walk_type_for_variance(ctx, base_t, pol, depth + 1)
			if !ctx.acc.unmeasurable && con_t != ct.TYPE_NONE {
				_walk_type_for_variance(ctx, con_t, pol, depth + 1)
			}
		}
	}
}

// Recognize `T extends U ? never : T` (`Exclude`, `NonNullable`, `noUndefined`), handling
// both materialized branches and lazy `true_type == TYPE_NONE` / `false_type == TYPE_NONE` AST branches.
@(private = "file", require_results)
_is_exclude_conditional :: proc(c: ^Checker, cd: ct.Conditional_Data) -> bool {
	if cd.true_type != ct.TYPE_NONE && cd.false_type != ct.TYPE_NONE {
		return cd.true_type == ct.TYPE_NEVER && cd.false_type == cd.check_type
	}
	if !_has_real_decl(cd.decl) {
		return false
	}
	f := binder.get_file(c.pb, cd.decl.file)
	if f == nil || int(cd.decl.node) >= len(f.nodes) {
		return false
	}
	cn, is_cn := f.nodes[cd.decl.node].(^ast.Ts_Conditional_Type)
	if !is_cn || cn == nil || cn.true_type == nil || cn.false_type == nil {
		return false
	}
	t_node := cn.true_type
	for {
		if p, ok := t_node.(^ast.Ts_Parenthesized_Type); ok && p != nil && p.type_annotation != nil {
			t_node = p.type_annotation
			continue
		}
		break
	}
	if _, is_never := t_node.(^ast.Ts_Never_Keyword); !is_never {
		return false
	}
	c_node := cn.check_type
	for {
		if p, ok := c_node.(^ast.Ts_Parenthesized_Type); ok && p != nil && p.type_annotation != nil {
			c_node = p.type_annotation
			continue
		}
		break
	}
	f_node := cn.false_type
	for {
		if p, ok := f_node.(^ast.Ts_Parenthesized_Type); ok && p != nil && p.type_annotation != nil {
			f_node = p.type_annotation
			continue
		}
		break
	}
	c_ref, c_ok := c_node.(^ast.Ts_Type_Reference)
	f_ref, f_ok := f_node.(^ast.Ts_Type_Reference)
	return c_ok && f_ok && c_ref != nil && f_ref != nil &&
		c_ref.qualified == nil && f_ref.qualified == nil &&
		c_ref.type_arguments == nil && f_ref.type_arguments == nil &&
		c_ref.ident.name == f_ref.ident.name
}

@(private = "file", require_results)
_is_callback_param_type :: proc(c: ^Checker, tid: ct.Type_Id) -> bool {
	if tid < ct.TYPE_FIRST_DYNAMIC {
		return false
	}
	non_null := tid
	if ct.store_kind(&c.store, tid) == .Union {
		u := ct.store_union(&c.store, tid)
		if u == nil {
			return false
		}
		found := ct.TYPE_NONE
		for m in u.types {
			if m == ct.TYPE_NULL || m == ct.TYPE_UNDEFINED {
				continue
			}
			if found != ct.TYPE_NONE {
				return false
			}
			found = m
		}
		if found == ct.TYPE_NONE {
			return false
		}
		non_null = found
	}
	h := ct.store_header(&c.store, non_null)
	if h == nil || h.kind != .Object || (.Class in h.object_flags) || (.Interface in h.object_flags) || (.Reference in h.object_flags) {
		return false
	}
	obj := ct.store_object(&c.store, non_null)
	if obj == nil {
		return false
	}
	calls := ct.object_call_sigs(&c.store, obj)
	if len(calls) != 1 || len(ct.object_props(&c.store, obj)) > 0 || len(ct.object_construct_sigs(&c.store, obj)) > 0 {
		return false
	}
	sig := ct.store_signature(&c.store, calls[0])
	return sig != nil && sig.predicate.kind == .None
}

@(private = "file", require_results)
_apply_mapper_if_tp :: proc(c: ^Checker, tid: ct.Type_Id, mapper_id: ct.Mapper_Id) -> ct.Type_Id {
	if mapper_id == ct.MAPPER_ID_NONE || tid < ct.TYPE_FIRST_DYNAMIC {
		return tid
	}
	if ct.store_kind(&c.store, tid) == .Type_Parameter {
		return instantiate_type(c, tid, mapper_id)
	}
	return tid
}

// Fast read-only check whether `tid` (optionally interpreted under `mapper_id`) mentions `target_tp`.
@(private = "file", require_results)
_type_mentions_target_tp :: proc(
	c: ^Checker,
	tid: ct.Type_Id,
	target_tp: ct.Type_Id,
	mapper_id: ct.Mapper_Id,
	depth: int,
	visited: ^_Type_Visit_Set = nil,
) -> bool {
	if tid < ct.TYPE_FIRST_DYNAMIC || target_tp == ct.TYPE_NONE || depth >= 16 {
		return false
	}
	if tid == target_tp {
		if mapper_id == ct.MAPPER_ID_NONE {
			return true
		}
		mapped := instantiate_type(c, tid, mapper_id)
		return mapped == target_tp || (mapped != tid && _type_mentions_target_tp(c, mapped, target_tp, ct.MAPPER_ID_NONE, depth + 1, visited))
	}
	h := ct.store_header(&c.store, tid)
	if h == nil {
		return false
	}
	kind := h.kind
	if kind == .Type_Parameter {
		if mapper_id != ct.MAPPER_ID_NONE {
			mapped := instantiate_type(c, tid, mapper_id)
			if mapped != tid {
				return _type_mentions_target_tp(c, mapped, target_tp, ct.MAPPER_ID_NONE, depth + 1, visited)
			}
		}
		return false
	}
	#partial switch kind {
	case .Intrinsic, .Literal, .Unique_Symbol:
		return false
	}
	if !could_contain_type_variables(c, tid) {
		return false
	}

	local_v: _Type_Visit_Set = ---
	v := visited
	if v == nil {
		local_v.len = 0
		v = &local_v
	}
	if !_type_visit_enter(v, tid) {
		return false
	}

	#partial switch kind {
	case .Union:
		if u := ct.store_union(&c.store, tid); u != nil {
			for m in u.types {
				if _type_mentions_target_tp(c, m, target_tp, mapper_id, depth + 1, v) {
					return true
				}
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, tid); inter != nil {
			for m in inter.types {
				if _type_mentions_target_tp(c, m, target_tp, mapper_id, depth + 1, v) {
					return true
				}
			}
		}
	case .Tuple:
		if tup := ct.store_tuple(&c.store, tid); tup != nil {
			for el in tup.elem_types {
				if _type_mentions_target_tp(c, el, target_tp, mapper_id, depth + 1, v) {
					return true
				}
			}
		}
	case .Object:
		obj := ct.store_object(&c.store, tid)
		if obj == nil {
			return false
		}
		if .Reference in h.object_flags {
			for a in ct.object_type_args(&c.store, obj) {
				if _type_mentions_target_tp(c, a, target_tp, mapper_id, depth + 1, v) {
					return true
				}
			}
			return false
		}
		if (.Class in h.object_flags) || (.Interface in h.object_flags) {
			return false
		}
		for sid in ct.object_call_sigs(&c.store, obj) {
			if sig := ct.store_signature(&c.store, sid); sig != nil {
				if _type_mentions_target_tp(c, sig.return_type, target_tp, mapper_id, depth + 1, v) {
					return true
				}
				if sig.this_param != ct.TYPE_NONE && _type_mentions_target_tp(c, sig.this_param, target_tp, mapper_id, depth + 1, v) {
					return true
				}
				if sig.predicate.type_id != ct.TYPE_NONE && _type_mentions_target_tp(c, sig.predicate.type_id, target_tp, mapper_id, depth + 1, v) {
					return true
				}
				for p in sig.params {
					if _type_mentions_target_tp(c, p.type_id, target_tp, mapper_id, depth + 1, v) {
						return true
					}
				}
			}
		}
		for sid in ct.object_construct_sigs(&c.store, obj) {
			if sig := ct.store_signature(&c.store, sid); sig != nil {
				if _type_mentions_target_tp(c, sig.return_type, target_tp, mapper_id, depth + 1, v) {
					return true
				}
				for p in sig.params {
					if _type_mentions_target_tp(c, p.type_id, target_tp, mapper_id, depth + 1, v) {
						return true
					}
				}
			}
		}
		for p in ct.object_props(&c.store, obj) {
			if _type_mentions_target_tp(c, p.type_id, target_tp, mapper_id, depth + 1, v) {
				return true
			}
			if p.write_type_id != ct.TYPE_NONE && p.write_type_id != p.type_id &&
				_type_mentions_target_tp(c, p.write_type_id, target_tp, mapper_id, depth + 1, v) {
				return true
			}
		}
		for ii in ct.object_index_infos(&c.store, obj) {
			if _type_mentions_target_tp(c, ii.key_type, target_tp, mapper_id, depth + 1, v) ||
				_type_mentions_target_tp(c, ii.value_type, target_tp, mapper_id, depth + 1, v) {
				return true
			}
		}
	case .Index:
		if idx := ct.store_index_type(&c.store, tid); idx != nil {
			return _type_mentions_target_tp(c, idx.target, target_tp, mapper_id, depth + 1, v)
		}
	case .Indexed_Access:
		if ia := ct.store_indexed_access(&c.store, tid); ia != nil {
			return _type_mentions_target_tp(c, ia.object_type, target_tp, mapper_id, depth + 1, v) ||
				_type_mentions_target_tp(c, ia.index_type, target_tp, mapper_id, depth + 1, v)
		}
	case .Conditional:
		if cd := ct.store_conditional(&c.store, tid); cd != nil {
			inner_m := cd.mapper if mapper_id == ct.MAPPER_ID_NONE else mapper_id
			if cd.mapper != ct.MAPPER_ID_NONE && _mapper_targets_mention_tp(c, cd.mapper, target_tp, depth + 1, v) {
				return true
			}
			return _type_mentions_target_tp(c, cd.check_type, target_tp, inner_m, depth + 1, v) ||
				_type_mentions_target_tp(c, cd.extends_type, target_tp, inner_m, depth + 1, v) ||
				_type_mentions_target_tp(c, cd.true_type, target_tp, inner_m, depth + 1, v) ||
				_type_mentions_target_tp(c, cd.false_type, target_tp, inner_m, depth + 1, v)
		}
	case .Mapped:
		if md := ct.store_mapped(&c.store, tid); md != nil {
			inner_m := md.mapper if mapper_id == ct.MAPPER_ID_NONE else mapper_id
			if md.mapper != ct.MAPPER_ID_NONE && _mapper_targets_mention_tp(c, md.mapper, target_tp, depth + 1, v) {
				return true
			}
			return _type_mentions_target_tp(c, md.constraint_type, target_tp, inner_m, depth + 1, v) ||
				(md.name_type != ct.TYPE_NONE && _type_mentions_target_tp(c, md.name_type, target_tp, inner_m, depth + 1, v)) ||
				_type_mentions_target_tp(c, md.template_type, target_tp, inner_m, depth + 1, v)
		}
	case .Template_Literal:
		if tpl := ct.store_template_literal(&c.store, tid); tpl != nil {
			for et in tpl.types {
				if _type_mentions_target_tp(c, et, target_tp, mapper_id, depth + 1, v) {
					return true
				}
			}
		}
	case .String_Mapping:
		if sm := ct.store_string_mapping(&c.store, tid); sm != nil {
			return _type_mentions_target_tp(c, sm.target, target_tp, mapper_id, depth + 1, v)
		}
	case .Substitution:
		if sub := ct.store_substitution(&c.store, tid); sub != nil {
			return _type_mentions_target_tp(c, sub.base_type, target_tp, mapper_id, depth + 1, v) ||
				(sub.constraint != ct.TYPE_NONE && _type_mentions_target_tp(c, sub.constraint, target_tp, mapper_id, depth + 1, v))
		}
	}
	return false
}

@(private = "file", require_results)
_mapper_targets_mention_tp :: proc(
	c: ^Checker,
	mapper_id: ct.Mapper_Id,
	target_tp: ct.Type_Id,
	depth: int,
	visited: ^_Type_Visit_Set,
) -> bool {
	if mapper_id == ct.MAPPER_ID_NONE || depth >= 16 {
		return false
	}
	m_ptr := ct.store_mapper(&c.store, mapper_id)
	if m_ptr == nil {
		return false
	}
	m := m_ptr^
	switch m.kind {
	case .Identity:
		return false
	case .Simple:
		return _type_mentions_target_tp(c, ct.Type_Id(m.b), target_tp, ct.MAPPER_ID_NONE, depth + 1, visited)
	case .Array:
		tgts := ct.store_type_list(&c.store, ct.Type_List_Id(m.b))
		for t in tgts {
			if _type_mentions_target_tp(c, t, target_tp, ct.MAPPER_ID_NONE, depth + 1, visited) {
				return true
			}
		}
		return false
	case .Merged, .Composite:
		return _mapper_targets_mention_tp(c, ct.Mapper_Id(m.a), target_tp, depth + 1, visited) ||
			_mapper_targets_mention_tp(c, ct.Mapper_Id(m.b), target_tp, depth + 1, visited)
	}
	return false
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
