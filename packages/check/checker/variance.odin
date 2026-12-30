#+vet explicit-allocators
package checker

import "core:mem"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import "mimir:str"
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

// Per-parameter instantiation budget for speculative polymorphic-`this` lazy
// conditional/mapped branch expansion so large fluent builders never explode.
@(private = "file")
VARIANCE_POLY_THIS_INST_BUDGET :: 256

// Bounded empirical marker-probe fallback limits (ONLY for genuinely `.Unmeasurable`
// conditionals on small non-nested shapes like Hono `Context<E>`).
@(private = "file")
VARIANCE_PROBE_MAX_PROPS :: 48

@(private = "file")
VARIANCE_PROBE_MAX_CALL_SIGS :: 4

@(private = "file")
VARIANCE_PROBE_MAX_CONSTRUCT_SIGS :: 4

@(private = "file")
VARIANCE_PROBE_BUDGET_LIMIT :: 512

@(private = "file")
VARIANCE_PROBE_DEPTH_LIMIT :: 24

@(private = "file")
VARIANCE_PROBE_INST_DELTA :: 128

@(private = "file")
VARIANCE_PROBE_TYPE_DELTA :: 256

@(private = "file")
VARIANCE_PROBE_SIG_DELTA :: 128

// Cached variance vector for a generic interface, class, or type alias symbol.
// `sym == binder.SYMBOL_ID_NONE` marks an empty slot.
// `measured_mask` bit `i` == 1 iff type parameter `i` has been measured (for `i < 64`).
Variance_Cache_Entry :: struct {
	sym:           binder.Symbol_Id,
	variances:     []ct.Variance_Flags,
	measured_mask: u64,
	has_explicit:  bool,
}

// Origin of a generic type-alias instantiation (`Type_Id -> (alias_sym, args)`),
// enabling O(1) generic alias variance checks without touching `Type_Header` size.
Alias_Origin_Entry :: struct {
	type_id: ct.Type_Id,
	sym:     binder.Symbol_Id,
	args:    []ct.Type_Id, // arena-owned slice
}

Alias_Origin_Table :: struct {
	entries: []Alias_Origin_Entry,
	count:   u32,
	mask:    u32,
	alloc:   mem.Allocator,
}

// Per-checker variance table + active cycle-detection stack + interned `this`-arg view cache.
Variance_Cache :: struct {
	entries:                     []Variance_Cache_Entry,
	count:                       u32,
	mask:                        u32,
	stack:                       [dynamic]binder.Symbol_Id,
	provisional:                 [dynamic; 16]Variance_Cache_Entry,
	active_reliability:          u8,
	active_unmeasurable_by_cond: bool,
	active_cycle_min_depth:      int,
	alloc:                       mem.Allocator,
	this_arg_cache:              Steady_Pair_Map, // (type_id, this_arg) -> view Type_Id
	alias_origins:               Alias_Origin_Table,
}

@(private = "package")
_variance_cache_init :: proc(vc: ^Variance_Cache, allocator: mem.Allocator) {
	vc^ = {}
	vc.alloc = allocator
	vc.active_cycle_min_depth = max(int)
	vc.stack, _ = make([dynamic]binder.Symbol_Id, 0, 16, allocator)
	vc.this_arg_cache.alloc = allocator
	vc.alias_origins.alloc = allocator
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
	if vc.alias_origins.entries != nil && vc.alias_origins.alloc.procedure != nil {
		delete(vc.alias_origins.entries, vc.alias_origins.alloc)
	}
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

	// Silence diagnostics and isolate `relation_count` at root variance measurement so
	// internal type-graph inspection never emits spurious complexity errors (`T3156`)
	// or trips an outer relater budget.
	is_variance_root := len(c.variance_cache.stack) == 0
	saved_diags := c.diags
	saved_rel_count := c.relater.relation_count
	if is_variance_root {
		c.diags = nil
		c.relater.relation_count = 0
	}
	defer if is_variance_root {
		c.diags = saved_diags
		c.relater.relation_count = saved_rel_count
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
	} else if len(c.variance_cache.stack) > 0 {
		// Ephemeral hit for mutually recursive symbols already computed within the active root walk.
		for &pe in c.variance_cache.provisional {
			if pe.sym == sym_id {
				n_cached := len(pe.variances)
				all_cached_mask := (u64(1) << uint(n_cached)) - 1 if n_cached < 64 else ~u64(0)
				req_cached := needed_mask & all_cached_mask
				if (pe.measured_mask & req_cached) == req_cached {
					return pe.variances, pe.has_explicit
				}
				break
			}
		}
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
			// Mutual recursion cycle (`A -> B -> A`): match `tsgo` (`relater.go:1429-1431`) —
			// mark unreliable (NOT `.Unmeasurable`) and record ancestor cycle depth so O(1)
			// covariant variance fast-path can succeed, falling back structurally only on failure.
			if idx < stack_len - 1 {
				c.variance_cache.active_reliability |= u8(ct.Relation_Result.Reports_Unreliable)
				if idx < c.variance_cache.active_cycle_min_depth {
					c.variance_cache.active_cycle_min_depth = idx
				}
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

	my_stack_idx := len(c.variance_cache.stack)
	is_root_call := my_stack_idx == 0
	_, _ = append(&c.variance_cache.stack, sym_id)
	defer {
		_ = pop(&c.variance_cache.stack)
		if is_root_call {
			clear(&c.variance_cache.provisional)
		}
	}

	members_ensured := false
	newly_measured: u64 = 0
	hit_ancestor_cycle := false
	deferred_cond_probe := false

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
				out[i] = {.Covariant, .Contravariant, .Unreliable}
				continue
			}
		}

		// 3. Pure read-only structural type-graph walk for `tp` at parameter index `i`.
		save_rel := c.variance_cache.active_reliability
		save_cond_unm := c.variance_cache.active_unmeasurable_by_cond
		save_cycle_min := c.variance_cache.active_cycle_min_depth
		c.variance_cache.active_reliability = 0
		c.variance_cache.active_unmeasurable_by_cond = false
		c.variance_cache.active_cycle_min_depth = max(int)

		acc := _measure_structural_variance_of_param(c, sym_id, base_t, tp, i)
		vf := _acc_to_variance_flags(acc)

		if (c.variance_cache.active_reliability & u8(ct.Relation_Result.Reports_Unmeasurable)) != 0 {
			vf += {.Unmeasurable}
		}
		if (c.variance_cache.active_reliability & u8(ct.Relation_Result.Reports_Unreliable)) != 0 {
			vf += {.Unreliable}
		}
		cond_caused_unm := acc.unmeasurable_by_cond || c.variance_cache.active_unmeasurable_by_cond
		min_cycle_hit := min(acc.hit_cycle_min_depth, c.variance_cache.active_cycle_min_depth)

		// Pool P15g: when a structural walk traversed a deferred `.Conditional` (e.g. `IsAny<F>`
		// in an intersection/union wrapper) inside a recursive polarity-flipping cycle (either
		// direct contravariant self-recursion or mutual recursion flipping to invariant), mark
		// `.Unreliable` + `cond_caused_unm` so the bounded marker probe runs (matching `tsgo`).
		if acc.saw_deferred_cond &&
			(acc.has_contra_self_rec || (min_cycle_hit < max(int) && acc.seen_cov && acc.seen_contra)) {
			vf += {.Unreliable}
			cond_caused_unm = true
		}

		c.variance_cache.active_reliability = save_rel
		c.variance_cache.active_unmeasurable_by_cond = save_cond_unm || cond_caused_unm
		if min_cycle_hit < save_cycle_min {
			c.variance_cache.active_cycle_min_depth = min_cycle_hit
		} else {
			c.variance_cache.active_cycle_min_depth = save_cycle_min
		}

		// 4. Bounded empirical marker-probe fallback ONLY when structural walk produced
		//    `.Unreliable` specifically due to a `.Conditional` (e.g. `IsAny<E>` in Hono
		//    `Context<E>`), never nested (`stack_len == 1`, `probe_inst_limit == 0`), and
		//    strictly limited to small shapes (`<= 48` props, `<= 4` call/construct sigs).
		if (.Unmeasurable not_in vf) && (.Unreliable in vf) && cond_caused_unm {
			if base_now := ct.store_object(&c.store, base_t); base_now != nil &&
				len(ct.object_props(&c.store, base_now)) <= VARIANCE_PROBE_MAX_PROPS &&
				len(ct.object_call_sigs(&c.store, base_now)) <= VARIANCE_PROBE_MAX_CALL_SIGS &&
				len(ct.object_construct_sigs(&c.store, base_now)) <= VARIANCE_PROBE_MAX_CONSTRUCT_SIGS {
				if len(c.variance_cache.stack) == 1 && c.relater.probe_inst_limit == 0 {
					probe_vf := _measure_variance_via_marker_probe(c, base_t, tparams, i)
					if .Unmeasurable not_in probe_vf {
						vf = probe_vf
					}
				} else if len(c.variance_cache.stack) > 1 {
					deferred_cond_probe = true
				}
			}
		}

		if min_cycle_hit < my_stack_idx {
			hit_ancestor_cycle = true
		}

		out[i] = vf
		newly_measured |= bit
	}

	if newly_measured != 0 {
		final_mask := (existing_mask | newly_measured) if n_params <= 64 else ~u64(0)
		if !hit_ancestor_cycle && !deferred_cond_probe {
			_variance_cache_put(&c.variance_cache, sym_id, out, final_mask, any_explicit)
		} else if len(c.variance_cache.stack) > 1 {
			// Cache provisionally for the active root walk so repeated references to this
			// mutually recursive type inside the same walk hit O(1) without permanently
			// committing a result that depended on an unfinished ancestor!
			updated := false
			for &pe in c.variance_cache.provisional {
				if pe.sym == sym_id {
					pe.variances = out
					pe.measured_mask = final_mask
					pe.has_explicit = any_explicit
					updated = true
					break
				}
			}
			if !updated && len(c.variance_cache.provisional) < cap(c.variance_cache.provisional) {
				append(&c.variance_cache.provisional, Variance_Cache_Entry{
					sym           = sym_id,
					variances     = out,
					measured_mask = final_mask,
					has_explicit  = any_explicit,
				})
			}
		}
	}
	return out, any_explicit
}

// Run a Subtype relation probe in a completely isolated `Relater_State` with tight relation
// and instantiation budgets so outer coinductive stacks, diagnostics, and relation caches
// are never polluted by `<marker:sub>`/`<marker:super>` probing.
@(private = "file", require_results)
_probe_subtype_isolated :: proc(c: ^Checker, src, tgt: ct.Type_Id) -> (ok: bool, exceeded: bool) {
	saved := c.relater
	saved_inst := c.instantiation_count
	saved_hits := c.instantiation_limit_hits
	saved_diags := c.diags
	c.diags = nil

	_relater_state_init(&c.relater, c.heap_alloc)
	c.relater.budget_limit = VARIANCE_PROBE_BUDGET_LIMIT
	c.relater.depth_limit = VARIANCE_PROBE_DEPTH_LIMIT
	c.relater.probe_inst_limit = saved_inst + VARIANCE_PROBE_INST_DELTA
	c.relater.probe_type_limit = ct.store_type_count(&c.store) + VARIANCE_PROBE_TYPE_DELTA
	c.relater.probe_sig_limit = ct.store_sig_count(&c.store) + VARIANCE_PROBE_SIG_DELTA

	res := is_type_subtype_of(c, src, tgt)

	hit_budget := _probe_budget_exceeded(c)

	_relater_state_destroy(&c.relater)
	c.relater = saved
	c.instantiation_count = saved_inst
	c.instantiation_limit_hits = saved_hits
	c.diags = saved_diags

	if hit_budget {
		return false, true
	}
	return res, false
}

// Isolated assignability check for conditional base-constraint monotonicity (`base_chk <: ext`)
// that never perturbs an outer active `Relater_State`, `diags`, or relation caches.
@(private = "file", require_results)
_check_assignable_isolated :: proc(c: ^Checker, src, tgt: ct.Type_Id) -> bool {
	if src == tgt {
		return true
	}
	saved := c.relater
	saved_inst := c.instantiation_count
	saved_hits := c.instantiation_limit_hits
	saved_diags := c.diags
	saved_rel := c.variance_cache.active_reliability
	c.diags = nil

	_relater_state_init(&c.relater, c.heap_alloc)
	c.relater.budget_limit = VARIANCE_PROBE_BUDGET_LIMIT
	c.relater.depth_limit = VARIANCE_PROBE_DEPTH_LIMIT
	c.relater.probe_inst_limit = saved_inst + VARIANCE_PROBE_INST_DELTA
	c.relater.probe_type_limit = ct.store_type_count(&c.store) + VARIANCE_PROBE_TYPE_DELTA
	c.relater.probe_sig_limit = ct.store_sig_count(&c.store) + VARIANCE_PROBE_SIG_DELTA

	res := is_type_assignable_to(c, src, tgt)
	hit_budget := _probe_budget_exceeded(c)

	_relater_state_destroy(&c.relater)
	c.relater = saved
	c.instantiation_count = saved_inst
	c.instantiation_limit_hits = saved_hits
	c.diags = saved_diags
	c.variance_cache.active_reliability = saved_rel

	return !hit_budget && res
}

// Bounded empirical marker-probe fallback (`TYPE_MARKER_SUB` / `TYPE_MARKER_SUPER` / `TYPE_MARKER_OTHER`)
// invoked strictly for small non-nested generics whose structural walk hit an unmeasurable `.Conditional`.
@(private = "file", require_results)
_measure_variance_via_marker_probe :: proc(
	c: ^Checker,
	base_t: ct.Type_Id,
	tparams: []ct.Type_Id,
	param_idx: int,
) -> ct.Variance_Flags {
	n_params := len(tparams)
	args_stack: [8]ct.Type_Id = ---
	args_buf, ab_heap := _stack_or_heap_alloc(ct.Type_Id, args_stack[:], n_params, c.heap_alloc)
	if len(args_buf) != n_params {
		return {.Unmeasurable}
	}
	defer if ab_heap {
		delete(args_buf, c.heap_alloc)
	}

	copy(args_buf, tparams)
	args_buf[param_idx] = ct.TYPE_MARKER_SUPER
	ref_super, _ := ct.make_type_reference(&c.store, base_t, args_buf)

	args_buf[param_idx] = ct.TYPE_MARKER_SUB
	ref_sub, _ := ct.make_type_reference(&c.store, base_t, args_buf)

	save_rel := c.variance_cache.active_reliability
	c.variance_cache.active_reliability = 0
	defer c.variance_cache.active_reliability = save_rel

	vf: ct.Variance_Flags
	is_cov, cov_exceeded := _probe_subtype_isolated(c, ref_sub, ref_super)
	if cov_exceeded {
		return {.Unmeasurable}
	}
	is_contra, contra_exceeded := _probe_subtype_isolated(c, ref_super, ref_sub)
	if contra_exceeded {
		return {.Unmeasurable}
	}

	if is_cov && is_contra {
		args_buf[param_idx] = ct.TYPE_MARKER_OTHER
		ref_other, _ := ct.make_type_reference(&c.store, base_t, args_buf)
		is_indep, other_exceeded := _probe_subtype_isolated(c, ref_other, ref_super)
		if other_exceeded {
			return {.Unmeasurable}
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

	if (c.variance_cache.active_reliability & u8(ct.Relation_Result.Reports_Unmeasurable)) != 0 {
		vf += {.Unmeasurable}
	}
	// `Reports_Unreliable` is set only by `.Maybe` cutoffs (which can only turn `false` into `true`).
	// When both `is_cov` and `is_contra` genuinely returned `false` (Invariant), no cutoff could
	// have inflated the variance measurement!
	if (is_cov || is_contra) &&
		(c.variance_cache.active_reliability & u8(ct.Relation_Result.Reports_Unreliable)) != 0 {
		vf += {.Unreliable}
	}
	return vf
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
		acc := _measure_structural_variance_of_param(c, sym_id, obj_id, tp, i, strict_self_rec = true)
		if acc.unmeasurable || acc.unreliable {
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
	seen_cov:             bool,
	seen_contra:          bool,
	seen_bivariant:       bool,
	has_contra_self_rec:  bool,
	saw_deferred_cond:    bool,
	unmeasurable:         bool,
	unmeasurable_by_cond: bool,
	unreliable:           bool,
	hit_cycle_min_depth:  int,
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
_acc_saturated_invariant :: #force_inline proc "contextless" (acc: _Struct_Var_Acc) -> bool {
	return acc.unmeasurable || (acc.seen_cov && acc.seen_contra && acc.unreliable)
}

@(private = "file", require_results)
_acc_to_variance_flags :: #force_inline proc "contextless" (acc: _Struct_Var_Acc) -> ct.Variance_Flags {
	seen_cov := acc.seen_cov
	seen_contra := acc.seen_contra
	// Exact fixed point for contravariant/invariant same-position self-recursion
	// (`V(G) = V_other(G) U flip(V(G))`, e.g. `Context<E>` with `errorHandler: (err, c: Context<E>) => ...`):
	// any covariant or contravariant witness flips to Invariant; Independent/Bivariant stay unchanged.
	if acc.has_contra_self_rec && (seen_cov || seen_contra) {
		seen_cov = true
		seen_contra = true
	}
	vf: ct.Variance_Flags
	if seen_cov && seen_contra {
		vf = {.Covariant, .Contravariant}
	} else if seen_cov {
		vf = {.Covariant}
	} else if seen_contra {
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
	c:                  ^Checker,
	root_sym:           binder.Symbol_Id,
	root_obj:           ct.Type_Id,
	root_this_tp:       ct.Type_Id,
	root_has_poly_this: bool,
	target_tp:          ct.Type_Id,
	param_idx:          int,
	strict_self_rec:    bool,
	inst_start:         int,
	visited:            _Var_Visited_Set,
	acc:                _Struct_Var_Acc,
	active_cond_decls:  [8]binder.Node_Ref,
	active_cond_len:    int,
}

@(private = "file", require_results)
_can_expand_poly_this :: #force_inline proc "contextless" (ctx: ^_Struct_Var_Ctx, depth: int) -> bool {
	return ctx.root_has_poly_this &&
		depth <= 3 &&
		!_acc_saturated_invariant(ctx.acc) &&
		(ctx.c.instantiation_count - ctx.inst_start) < VARIANCE_POLY_THIS_INST_BUDGET
}

@(private = "file", require_results)
_ctx_mentions_target_tp_ex :: #force_inline proc(
	ctx: ^_Struct_Var_Ctx,
	tid: ct.Type_Id,
	mapper_id: ct.Mapper_Id = ct.MAPPER_ID_NONE,
) -> (found: bool, hit_depth: bool) {
	if ctx.root_has_poly_this {
		found = _type_mentions_target_tp(ctx.c, tid, ctx.target_tp, mapper_id, 0, nil, nil, ctx.root_this_tp, ctx.root_obj, &hit_depth)
	} else {
		found = _type_mentions_target_tp(ctx.c, tid, ctx.target_tp, mapper_id, 0, nil, nil, ct.TYPE_NONE, ct.TYPE_NONE, &hit_depth)
	}
	return found, hit_depth
}

@(private = "file", require_results)
_ctx_mentions_target_tp :: #force_inline proc(
	ctx: ^_Struct_Var_Ctx,
	tid: ct.Type_Id,
	mapper_id: ct.Mapper_Id = ct.MAPPER_ID_NONE,
) -> bool {
	found, _ := _ctx_mentions_target_tp_ex(ctx, tid, mapper_id)
	return found
}

@(private = "file", require_results)
_measure_structural_variance_of_param :: proc(
	c: ^Checker,
	root_sym: binder.Symbol_Id,
	root_obj_id: ct.Type_Id,
	target_tp: ct.Type_Id,
	param_idx: int,
	strict_self_rec: bool = false,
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
	ctx.root_has_poly_this = ctx.root_this_tp != ct.TYPE_NONE && _object_has_polymorphic_this(c, root_obj_id)
	ctx.target_tp = target_tp
	ctx.param_idx = param_idx
	ctx.strict_self_rec = strict_self_rec
	ctx.inst_start = c.instantiation_count
	ctx.acc.hit_cycle_min_depth = max(int)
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
		if _acc_saturated_invariant(ctx.acc) {
			return
		}
		// Pool P3-K: TypeScript `propertyRelatedTo` checks only read-type `p.type_id`, never setter `write_type_id`.
		p := ct.object_props(&c.store, ct.store_object(&c.store, obj_id))[i]
		_walk_type_for_variance(ctx, p.type_id, pol, depth + 1)
	}

	call_count := len(ct.object_call_sigs(&c.store, ct.store_object(&c.store, obj_id)))
	for i in 0 ..< call_count {
		if _acc_saturated_invariant(ctx.acc) {
			return
		}
		sid := ct.object_call_sigs(&c.store, ct.store_object(&c.store, obj_id))[i]
		_walk_sig_for_variance(ctx, sid, pol, depth + 1)
	}

	ctor_count := len(ct.object_construct_sigs(&c.store, ct.store_object(&c.store, obj_id)))
	for i in 0 ..< ctor_count {
		if _acc_saturated_invariant(ctx.acc) {
			return
		}
		sid := ct.object_construct_sigs(&c.store, ct.store_object(&c.store, obj_id))[i]
		_walk_sig_for_variance(ctx, sid, pol, depth + 1)
	}

	idx_count := len(ct.object_index_infos(&c.store, ct.store_object(&c.store, obj_id)))
	for i in 0 ..< idx_count {
		if _acc_saturated_invariant(ctx.acc) {
			return
		}
		ii := ct.object_index_infos(&c.store, ct.store_object(&c.store, obj_id))[i]
		if ii.key_type != ct.TYPE_NONE && _ctx_mentions_target_tp(ctx, ii.key_type) {
			ctx.acc.seen_cov = true
			ctx.acc.seen_contra = true
			ctx.acc.unreliable = true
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
	bivariant_callback: bool = false,
) {
	if sig_id == ct.SIG_ID_NONE || _acc_saturated_invariant(ctx.acc) {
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

	// If any generic signature type parameter's constraint mentions `target_tp`
	// (e.g. `interface Set<E> { <Key extends keyof E['Variables']>(key: Key, val: E['Variables'][Key]): void }`),
	// signature erasure on multi-overload interfaces can make unrelated instantiations
	// structurally compatible — mark `.Unreliable` so variance fast-path falls back structurally on failure.
	tp_count := len(sig.type_params)
	for ti in 0 ..< tp_count {
		stp := ct.store_signature(&c.store, sig_id).type_params[ti]
		if con := get_type_param_constraint(c, stp); con != ct.TYPE_NONE {
			if _ctx_mentions_target_tp(ctx, con) {
				ctx.acc.unreliable = true
				break
			}
		}
	}

	// Match `tsgo` `relater.go:1522-1526`: a non-array rest parameter (tuple, conditional,
	// union, type parameter, etc.) whose type mentions `target_tp` can alter signature arity
	// across instantiations, so structural variance is unreliable and must fall back on failure.
	if !ctx.acc.unreliable && param_count > 0 {
		last_p := ct.store_signature(&c.store, sig_id).params[param_count - 1]
		if last_p.is_rest && last_p.type_id != ct.TYPE_NONE {
			_, _, is_plain_arr := get_array_element_type(c, last_p.type_id)
			if !is_plain_arr && _ctx_mentions_target_tp(ctx, last_p.type_id) {
				ctx.acc.unreliable = true
			}
		}
	}

	// Method signatures (and all functions when `!strictFunctionTypes`) check parameters bivariantly,
	// EXCEPT callback parameters (single-call-signature function types without type predicates),
	// which TypeScript relates under `SignatureCheckModeBivariantCallback` (`tsgo` `relater.go:1601, 1638-1645`):
	//   - callback parameters are checked strictly covariantly (`_var_flip(_var_flip(pol)) == pol`), so
	//     `Promise<T>.then(cb: (v: T) => R)` stays covariant in `T`;
	//   - callback return types (and predicates) are checked bivariantly (`_var_compose(pol, {})`), so
	//     `interface Foo<T> { add(cb: () => T): void }` stays covariant in `T` rather than invariant!
	use_bivariant_params := !bivariant_callback && (is_method || !c.opts.strict_function_types)
	param_pol := _var_compose(pol, {}) if use_bivariant_params else _var_flip(pol)
	ret_pol := _var_compose(pol, {}) if bivariant_callback else pol

	if this_param != ct.TYPE_NONE {
		_walk_type_for_variance(ctx, this_param, param_pol, depth + 1)
		if _acc_saturated_invariant(ctx.acc) {
			return
		}
	}

	for pi in 0 ..< param_count {
		pt := ct.store_signature(&c.store, sig_id).params[pi].type_id
		if use_bivariant_params {
			if cb_sig, is_cb := _get_callback_param_sig(c, pt); is_cb {
				_walk_sig_for_variance(ctx, cb_sig, _var_flip(pol), depth + 1, bivariant_callback = true)
				if _acc_saturated_invariant(ctx.acc) {
					return
				}
				continue
			}
		}
		_walk_type_for_variance(ctx, pt, param_pol, depth + 1)
		if _acc_saturated_invariant(ctx.acc) {
			return
		}
	}

	_walk_type_for_variance(ctx, ret_type, ret_pol, depth + 1)
	if !_acc_saturated_invariant(ctx.acc) && pred_type != ct.TYPE_NONE {
		_walk_type_for_variance(ctx, pred_type, ret_pol, depth + 1)
	}
}

@(private = "file")
_walk_type_for_variance :: proc(
	ctx: ^_Struct_Var_Ctx,
	tid: ct.Type_Id,
	pol: _Var_Polarity,
	depth: int,
) {
	if tid < ct.TYPE_FIRST_DYNAMIC || _acc_saturated_invariant(ctx.acc) {
		return
	}
	if tid == ctx.target_tp {
		_var_record(&ctx.acc, pol)
		return
	}
	c := ctx.c
	// Polymorphic `this` of the measured class/interface in contravariant/invariant position
	// flips variance on self-recursion (`interface Bad<T> { val: T; fn: (x: this) => void }`).
	// Per `tsgo` `relater.go:1960`, `.Unmeasurable` is reserved strictly for `-?` mapped types;
	// contravariant `this` and depth/visited cutoffs yield `Invariant | Unreliable` so
	// `Foo<T...> <: Foo<any...>` resolves in O(1) while differing concrete args still fall back.
	if ctx.root_this_tp != ct.TYPE_NONE && tid == ctx.root_this_tp {
		if pol == .Contravariant || pol == .Invariant {
			ctx.acc.seen_cov = true
			ctx.acc.seen_contra = true
			ctx.acc.unreliable = true
		}
		return
	}
	if depth >= VARIANCE_WALK_MAX_DEPTH {
		found, hit_depth := _ctx_mentions_target_tp_ex(ctx, tid)
		if found || hit_depth {
			ctx.acc.seen_cov = true
			ctx.acc.seen_contra = true
			ctx.acc.unreliable = true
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
		ctx.acc.seen_cov = true
		ctx.acc.seen_contra = true
		ctx.acc.unreliable = true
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
			if _acc_saturated_invariant(ctx.acc) {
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
			if _acc_saturated_invariant(ctx.acc) {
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
			if _acc_saturated_invariant(ctx.acc) {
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
				if !ctx.strict_self_rec {
					// Match `tsgo` (`relater.go:3854-3869`): during `getVariances`, non-marker
					// recursive references to `Self<...>` return `TernaryUnknown` without setting
					// `seen_contra`. Only exact same-slot `arg == ctx.target_tp && j == ctx.param_idx`
					// matches `c.markerTypes` (`Self<..., MarkerSub, ...>`), flipping variance when
					// in contravariant/invariant polarity.
					if ctx.param_idx < len(targs) && targs[ctx.param_idx] == ctx.target_tp {
						if pol == .Contravariant || pol == .Invariant {
							ctx.acc.has_contra_self_rec = true
						}
					}
					return
				}
				for arg, j in targs {
					mentions_tp := arg == ctx.target_tp ||
						(could_contain_type_variables(c, arg) && _ctx_mentions_target_tp(ctx, arg))
					mentions_this := ctx.root_this_tp != ct.TYPE_NONE &&
						(arg == ctx.root_this_tp ||
							(could_contain_type_variables(c, arg) && _type_mentions_target_tp(c, arg, ctx.root_this_tp, ct.MAPPER_ID_NONE, 0)))
					if !mentions_tp && !mentions_this {
						continue
					}
					if mentions_this && (pol == .Contravariant || pol == .Invariant) {
						ctx.acc.seen_cov = true
						ctx.acc.seen_contra = true
						ctx.acc.unreliable = true
						continue
					}
					if !mentions_tp {
						continue
					}
					if j != ctx.param_idx {
						ctx.acc.seen_cov = true
						ctx.acc.seen_contra = true
						ctx.acc.unreliable = true
						continue
					}
					if arg == ctx.target_tp {
						// Pure identity self-recursion `Self<..., T, ...>`:
						// - Covariant/Bivariant: variance-preserving fixed point.
						// - Contravariant/Invariant: exact fixed point `V = V_other U flip(V)`.
						if pol == .Contravariant || pol == .Invariant {
							ctx.acc.has_contra_self_rec = true
						}
						continue
					}
					if pol != .Covariant {
						ctx.acc.seen_cov = true
						ctx.acc.seen_contra = true
						ctx.acc.unreliable = true
						continue
					}
					// Compound covariant self-arg (e.g. `SelectQueryBuilder<DB, TB, O & Extra>`,
					// `QueryCreator<ShadowTableWith<DB, ...>>`):
					// verify `arg` is purely covariant in `target_tp` (no contravariant flip!).
					sub_ctx: _Struct_Var_Ctx
					sub_ctx.c = c
					sub_ctx.root_sym = ctx.root_sym
					sub_ctx.root_obj = ctx.root_obj
					sub_ctx.root_this_tp = ctx.root_this_tp
					sub_ctx.root_has_poly_this = ctx.root_has_poly_this
					sub_ctx.target_tp = ctx.target_tp
					sub_ctx.param_idx = ctx.param_idx
					sub_ctx.strict_self_rec = ctx.strict_self_rec
					sub_ctx.inst_start = ctx.inst_start
					sub_ctx.acc.hit_cycle_min_depth = max(int)
					_var_visited_init(&sub_ctx.visited, c.heap_alloc)
					_walk_type_for_variance(&sub_ctx, arg, .Covariant, depth + 1)
					_var_visited_destroy(&sub_ctx.visited)
					if sub_ctx.acc.unmeasurable {
						ctx.acc.seen_cov = true
						ctx.acc.seen_contra = true
						ctx.acc.unreliable = true
						if sub_ctx.acc.unmeasurable_by_cond {
							ctx.acc.unmeasurable_by_cond = true
						}
						continue
					}
					if sub_ctx.acc.seen_contra {
						ctx.acc.seen_cov = true
						ctx.acc.seen_contra = true
					}
					if sub_ctx.acc.unreliable {
						ctx.acc.seen_cov = true
						ctx.acc.seen_contra = true
						ctx.acc.unreliable = true
						if sub_ctx.acc.unmeasurable_by_cond {
							ctx.acc.unmeasurable_by_cond = true
						}
					}
					if sub_ctx.acc.hit_cycle_min_depth < ctx.acc.hit_cycle_min_depth {
						ctx.acc.hit_cycle_min_depth = sub_ctx.acc.hit_cycle_min_depth
					}
				}
				return
			}

			// Subcase A2: External generic reference (`Foo<A0, A1, ...>`).
			// Only query `Foo`'s variances for argument positions that actually mention `target_tp`!
			needed_mask: u64 = 0
			any_over_64 := false
			for arg, j in targs {
				mentions := arg == ctx.target_tp
				if !mentions && could_contain_type_variables(c, arg) {
					found, hit_depth := _ctx_mentions_target_tp_ex(ctx, arg)
					mentions = found || (hit_depth && ct.store_kind(&c.store, arg) == .Object && (.Reference in ct.store_object_flags(&c.store, arg)))
				}
				if mentions {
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
				ctx.acc.seen_cov = true
				ctx.acc.seen_contra = true
				ctx.acc.unreliable = true
				return
			}

			// Mutual recursion cycle (`A -> B -> A`, e.g. `ZodOptional <-> ZodType`,
			// `SelectQueryBuilder <-> ExpressionBuilder`): match `tsgo` (`relater.go:1429-1431`) —
			// treat cycle parameters as `.Covariant + .Unreliable` and continue walking args
			// instead of poisoning with `.Unmeasurable`!
			cycle_idx := -1
			for active_sym, s_idx in c.variance_cache.stack {
				if active_sym == target_sym {
					cycle_idx = s_idx
					break
				}
			}
			if cycle_idx >= 0 {
				ctx.acc.unreliable = true
				if cycle_idx < ctx.acc.hit_cycle_min_depth {
					ctx.acc.hit_cycle_min_depth = cycle_idx
				}
				for arg, j in targs {
					if j < 64 && (needed_mask & (u64(1) << uint(j))) == 0 {
						continue
					}
					_walk_type_for_variance(ctx, arg, pol, depth + 1)
					if _acc_saturated_invariant(ctx.acc) {
						return
					}
				}
				return
			}

			sub_vars, _ := _get_type_param_variances_ex(c, target_sym, needed_mask)
			if len(sub_vars) == 0 {
				// Unresolvable target (e.g. `Members_Resolving` or non-object): yield
				// `Invariant | Unreliable` (NOT `.Unmeasurable`) per `tsgo` `relater.go:1960`.
				ctx.acc.seen_cov = true
				ctx.acc.seen_contra = true
				ctx.acc.unreliable = true
				return
			}
			for arg, j in targs {
				if j < 64 && (needed_mask & (u64(1) << uint(j))) == 0 {
					continue
				}
				if j >= len(sub_vars) {
					ctx.acc.seen_cov = true
					ctx.acc.seen_contra = true
					ctx.acc.unreliable = true
					return
				}
				sv := sub_vars[j]
				if .Unmeasurable in sv {
					// Nested `.Unmeasurable` degrades to `Invariant | Unreliable` on outer types
					// (direct `-?` mapped types still produce `.Unmeasurable` on their owning type).
					ctx.acc.seen_cov = true
					ctx.acc.seen_contra = true
					ctx.acc.unreliable = true
					if c.variance_cache.active_unmeasurable_by_cond {
						ctx.acc.unmeasurable_by_cond = true
					}
					return
				}
				if .Unreliable in sv {
					ctx.acc.unreliable = true
					if c.variance_cache.active_unmeasurable_by_cond {
						ctx.acc.unmeasurable_by_cond = true
					}
				}
				base_v := sv & VARIANCE_MASK_BASE
				if base_v == {.Independent} {
					continue
				}
				composed_pol := _var_compose(pol, base_v)
				_walk_type_for_variance(ctx, arg, composed_pol, depth + 1)
				if _acc_saturated_invariant(ctx.acc) {
					return
				}
			}
			return
		}

		// Case B: Uninstantiated nominal class/interface cannot introduce `target_tp` unless self.
		if (.Class in obj_flags) || (.Interface in obj_flags) {
			if tid == ctx.root_obj && (pol == .Contravariant || pol == .Invariant) {
				ctx.acc.seen_cov = true
				ctx.acc.seen_contra = true
				ctx.acc.unreliable = true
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
			if ctx.root_has_poly_this {
				if resolved_t, ok := _resolve_this_indexed_access(c, tid, ct.MAPPER_ID_NONE, ctx.root_this_tp, ctx.root_obj, 0); ok && resolved_t != tid {
					if (pol == .Contravariant || pol == .Invariant) && _ctx_mentions_target_tp(ctx, resolved_t) {
						ctx.acc.unreliable = true
					}
					_walk_type_for_variance(ctx, resolved_t, pol, depth + 1)
					return
				}
			}
			if _ctx_mentions_target_tp(ctx, idx_t) {
				ctx.acc.seen_cov = true
				ctx.acc.seen_contra = true
				ctx.acc.unreliable = true
				return
			}
			// Indexed access `T["k"]` in a contravariant/invariant position (e.g.
			// `$ZodPipeDef<A, B>.transform?: (v: A["_zod"]["output"]) => ...`) is a projection:
			// `Sub <: Base` can still satisfy `Base["k"] <: Sub["k"]` structurally when `Sub["k"] == Base["k"]`,
			// so mark `.Unreliable` so variance fast-path failure falls back to structural comparison.
			if (pol == .Contravariant || pol == .Invariant) && _ctx_mentions_target_tp(ctx, obj_t) {
				ctx.acc.unreliable = true
			}
			_walk_type_for_variance(ctx, obj_t, pol, depth + 1)
		}

	case .Conditional:
		cd_ptr := ct.store_conditional(&c.store, tid)
		if cd_ptr == nil {
			return
		}
		cd := cd_ptr^

		// When a deferred conditional inspects a polymorphic-`this` indexed access
		// (e.g. `ReturnType<this['prepare']>` -> `this['prepare'] extends (...args: any) => infer R ? R : any`),
		// substituting `this -> root_obj` resolves the indexed access to the declared member type and lets
		// TypeScript evaluate the conditional (including `infer` bindings) just as `tsgo`'s marker instantiation does.
		if _can_expand_poly_this(ctx, depth) {
			chk_raw := cd.check_type
			ia_mapper := cd.mapper
			if cd.mapper != ct.MAPPER_ID_NONE && ct.store_kind(&c.store, chk_raw) == .Type_Parameter {
				if mapped_chk, ok := ct.mapper_lookup(&c.store, cd.mapper, chk_raw); ok && mapped_chk != ct.TYPE_NONE {
					chk_raw = mapped_chk
					ia_mapper = ct.MAPPER_ID_NONE
				}
			}
			if ct.store_kind(&c.store, chk_raw) == .Indexed_Access {
				if resolved_chk, ok := _resolve_this_indexed_access(c, chk_raw, ia_mapper, ctx.root_this_tp, ctx.root_obj, 0);
					ok && resolved_chk != chk_raw && resolved_chk != ct.TYPE_NONE && resolved_chk != ct.TYPE_ERROR {
					in_active_cond := false
					if _has_real_decl(cd.decl) {
						for ci in 0 ..< ctx.active_cond_len {
							if ctx.active_cond_decls[ci] == cd.decl {
								in_active_cond = true
								break
							}
						}
					}
					if !in_active_cond {
						if this_m, m_err := ct.make_simple_mapper(&c.store, ctx.root_this_tp, ctx.root_obj);
							m_err == nil && this_m != ct.MAPPER_ID_NONE {
							resolved_cond := instantiate_type(c, tid, this_m)
							if resolved_cond != ct.TYPE_NONE && resolved_cond != ct.TYPE_ERROR && resolved_cond != tid {
								saved_cond_len := ctx.active_cond_len
								if _has_real_decl(cd.decl) && ctx.active_cond_len < len(ctx.active_cond_decls) {
									ctx.active_cond_decls[ctx.active_cond_len] = cd.decl
									ctx.active_cond_len += 1
								}
								if (pol == .Contravariant || pol == .Invariant) && _ctx_mentions_target_tp(ctx, resolved_cond) {
									ctx.acc.unreliable = true
								}
								_walk_type_for_variance(ctx, resolved_cond, pol, depth + 1)
								ctx.active_cond_len = saved_cond_len
								return
							}
						}
					}
				}
			}
		}

		ctx.acc.saw_deferred_cond = true
		check_mentions := _ctx_mentions_target_tp(ctx, cd.check_type, cd.mapper)
		extends_mentions := _ctx_mentions_target_tp(ctx, cd.extends_type, cd.mapper)
		if check_mentions || extends_mentions {
			// Coinductive fixed-point guard for self-recursive conditional type aliases
			// (e.g. `recursiveZodFormattedError<T>` expanding `{ [K in keyof T]?: ZodFormattedError<T[K]> }`).
			if _has_real_decl(cd.decl) {
				for ci in 0 ..< ctx.active_cond_len {
					if ctx.active_cond_decls[ci] == cd.decl {
						if !extends_mentions && len(cd.infer_params) == 0 && pol == .Covariant {
							inst_check := instantiate_type(c, cd.check_type, cd.mapper) if cd.mapper != ct.MAPPER_ID_NONE else cd.check_type
							if _is_cond_false_top_type(c, tid, cd) && _is_type_covariant_in_tp(c, ctx, inst_check, depth + 1) {
								_var_record(&ctx.acc, pol)
								ctx.acc.unreliable = true
								return
							}
						}
						ctx.acc.seen_cov = true
						ctx.acc.seen_contra = true
						ctx.acc.unreliable = true
						ctx.acc.unmeasurable_by_cond = true
						return
					}
				}
			}
			saved_cond_len := ctx.active_cond_len
			if _has_real_decl(cd.decl) && ctx.active_cond_len < len(ctx.active_cond_decls) {
				ctx.active_cond_decls[ctx.active_cond_len] = cd.decl
				ctx.active_cond_len += 1
			}
			defer ctx.active_cond_len = saved_cond_len

			// 1. Exact sound recognition for distributive `Exclude<T, U>` / `NonNullable<T>` / `noUndefined<T>`
			// (`T extends U ? never : T` where `U` does not mention `target_tp`): strictly monotone/covariant!
			if cd.is_distributive && check_mentions && !extends_mentions && _is_exclude_conditional(c, cd) {
				mapped_chk := _apply_mapper_if_tp(c, cd.check_type, cd.mapper)
				_walk_type_for_variance(ctx, mapped_chk, pol, depth + 1)
				return
			}

			// 2. General TypeScript monotone / wrapper-tuple conditionals (`Ext` does not mention `target_tp`,
			//    no `infer` bindings):
			//    (a) `[X] extends [unknown | any] ? True : False` (e.g. `DrainOuterGeneric<T>`) or
			//        non-distributive `X extends unknown | any ? True : False`: always true -> walk `True` with `pol`.
			//    (b) `Check extends Ext ? True : False` where `get_base_constraint_type(Check)` is assignable
			//        to `Ext` (always true under constraint): walk `True` with `pol`.
			//    (c) `Check extends Ext ? True : unknown | any` where `Check` is covariant in `target_tp`
			//        (e.g. `T extends { _zod: { output: any } } ? T["_zod"]["output"] : unknown`):
			//        boundary is monotone (`True(S) <: unknown/any`) -> record `pol` and walk `True` with `pol`.
			if !extends_mentions && len(cd.infer_params) == 0 {
				inst_check := instantiate_type(c, cd.check_type, cd.mapper) if cd.mapper != ct.MAPPER_ID_NONE else cd.check_type
				inst_ext := instantiate_type(c, cd.extends_type, cd.mapper) if cd.mapper != ct.MAPPER_ID_NONE else cd.extends_type

				if _is_always_true_conditional_ext(c, inst_check, inst_ext, cd.is_distributive) {
					true_t := _resolve_cond_branch_silent(c, tid, true)
					if true_t != ct.TYPE_NONE {
						if cd.is_distributive {
							ctx.acc.unreliable = true
						}
						_walk_type_for_variance(ctx, true_t, pol, depth + 1)
						return
					}
				}

				// O(1) homomorphic tuple/array mapped check (`AssertArray<{ [k in keyof T]: ... }>`
				// where `T extends Tuple | Array` and `inst_ext` is `any[]` / `readonly unknown[]`).
				if ct.store_kind(&c.store, inst_check) == .Mapped {
					if arr_el, arr_ro, is_arr := get_array_element_type(c, inst_ext); is_arr && (arr_el == ct.TYPE_ANY || arr_el == ct.TYPE_UNKNOWN) {
						if hm_src, _, hm_ok := _get_homomorphic_mapped_source(c, inst_check); hm_ok {
							if is_at, at_ro := _is_array_or_tuple_base_for_mapped(c, hm_src); is_at && (arr_ro || !at_ro) {
								if hmd := ct.store_mapped(&c.store, inst_check); hmd != nil && (arr_ro || hmd.readonly_mod != .Add) {
									true_t := _resolve_cond_branch_silent(c, tid, true)
									if true_t != ct.TYPE_NONE {
										_walk_type_for_variance(ctx, true_t, pol, depth + 1)
										return
									}
								}
							}
						}
					}
				}

				base_chk := get_base_constraint_type(c, inst_check)
				if base_chk != ct.TYPE_NONE &&
					base_chk != ct.TYPE_UNKNOWN &&
					base_chk != ct.TYPE_ANY &&
					base_chk != ct.TYPE_ERROR &&
					base_chk != inst_check &&
					_check_assignable_isolated(c, base_chk, inst_ext) {
					true_t := _resolve_cond_branch_silent(c, tid, true)
					if true_t != ct.TYPE_NONE {
						_walk_type_for_variance(ctx, true_t, pol, depth + 1)
						return
					}
				}

				// Compute `(is_cov, is_monotone)` for `inst_check` at most ONCE across rules (c), (d), (f)
				// to prevent exponential branching on nested `check_type` conditionals.
				check_var_done := false
				check_is_cov := false
				check_is_monotone := false

				if _is_cond_false_top_type(c, tid, cd) {
					if !check_var_done {
						check_is_cov, check_is_monotone = _measure_check_variance_in_tp(c, ctx, inst_check, depth + 1)
						check_var_done = true
					}
					if check_is_cov {
						true_t := _resolve_cond_branch_silent(c, tid, true)
						if true_t != ct.TYPE_NONE {
							_var_record(&ctx.acc, pol)
							_walk_type_for_variance(ctx, true_t, pol, depth + 1)
							return
						}
					}
				}

				// (d) Distributive nullable-partitioned conditional (`T extends E ? True(T) : False`,
				//     e.g. `OutputTypeOfTupleWithRest<T, Rest>` where `Rest extends ZodTypeAny | null`):
				//     when `strictNullChecks` is on, `base_chk` is a union containing `null`/`undefined`,
				//     `non_null(base_chk) <: E`, `E` does NOT include `null`/`undefined`, and `False` does
				//     NOT mention `target_tp`, branch membership is partitioned cleanly by nullability so
				//     variance equals `True(T)`'s variance!
				if cd.is_distributive && c.opts.strict_null_checks &&
					base_chk != ct.TYPE_NONE && ct.store_kind(&c.store, base_chk) == .Union &&
					!_type_accepts_nullish(c, inst_ext) {
					if !check_var_done {
						check_is_cov, check_is_monotone = _measure_check_variance_in_tp(c, ctx, inst_check, depth + 1)
						check_var_done = true
					}
					if check_is_cov {
						non_null_base, had_null := _strip_nullish_from_union(c, base_chk)
						if had_null && non_null_base != ct.TYPE_NONE && non_null_base != ct.TYPE_NEVER &&
							_check_assignable_isolated(c, non_null_base, inst_ext) {
							false_t := _resolve_cond_branch_silent(c, tid, false)
							if false_t != ct.TYPE_NONE && !_ctx_mentions_target_tp(ctx, false_t) {
								true_t := _resolve_cond_branch_silent(c, tid, true)
								if true_t != ct.TYPE_NONE {
									_var_record(&ctx.acc, pol)
									_walk_type_for_variance(ctx, true_t, pol, depth + 1)
									return
								}
							}
						}
					}
				}

				// (e) Non-distributive `[X] extends [never] ? Fallback : Body(X)` guard (e.g. TanStack
				//     Query `QueryFunctionContext<TKey, TPageParam = never>`): when `Fallback` does NOT
				//     mention `target_tp` and `Body(X)` DOES mention `target_tp`, walk `Body(X)` with
				//     `.Unreliable` (matching `tsgo` alias variance without marker probing).
				if !cd.is_distributive && _is_never_guard_conditional(c, inst_check, inst_ext) {
					if _walk_never_guard_conditional(ctx, tid, pol, depth) {
						return
					}
				}

				// (f) General `tsgo` conditional check rule (`relater.go:3763-3776`): when `Ext` does not
				//     mention `target_tp` and there are no `infer` params, `Check(S) <: Check(T) ||
				//     Check(T) <: Check(S)` holds whenever `Check` is monotone (not invariant) in
				//     `target_tp`; record `.Bivariant` for `Check` and walk both branches at `pol`.
				//     When both branches are identical (`true_t == false_t`), the conditional is
				//     independent of `Check` (matching `tsgo`'s `markerOtherType` check).
				if check_mentions {
					if !check_var_done {
						check_is_cov, check_is_monotone = _measure_check_variance_in_tp(c, ctx, inst_check, depth + 1)
						check_var_done = true
					}
					if check_is_monotone {
						true_t := _resolve_cond_branch_silent(c, tid, true)
						false_t := _resolve_cond_branch_silent(c, tid, false)
						if true_t != ct.TYPE_NONE && false_t != ct.TYPE_NONE {
							if true_t == false_t {
								_walk_type_for_variance(ctx, true_t, pol, depth + 1)
							} else {
								_var_record(&ctx.acc, .Bivariant)
								_walk_type_for_variance(ctx, true_t, pol, depth + 1)
								if !_acc_saturated_invariant(ctx.acc) {
									_walk_type_for_variance(ctx, false_t, pol, depth + 1)
								}
							}
							return
						}
					}
				}
			}

			// Exact `tsgo` conditional extends rule: when `target_tp` appears in `extends_type`
			// of a non-`infer` deferred conditional (e.g. `Assume<T, U>` where `U` is not top
			// `any`/`unknown`), `tsgo` relates `extends_type` with `.Identity` without setting
			// `VarianceFlagsUnreliable`, yielding strict `Invariant` (`{.Covariant, .Contravariant}`)!
			if extends_mentions && len(cd.infer_params) == 0 {
				inst_ext := instantiate_type(c, cd.extends_type, cd.mapper) if cd.mapper != ct.MAPPER_ID_NONE else cd.extends_type
				if inst_ext != ct.TYPE_ANY && inst_ext != ct.TYPE_UNKNOWN {
					ctx.acc.seen_cov = true
					ctx.acc.seen_contra = true
					return
				}
			}

			ctx.acc.seen_cov = true
			ctx.acc.seen_contra = true
			ctx.acc.unreliable = true
			ctx.acc.unmeasurable_by_cond = true
			return
		}
		// `target_tp` does not appear in check/extends; walk true/false branches (resolving lazy branches only if needed).
		if cd.mapper == ct.MAPPER_ID_NONE {
			if cd.true_type != ct.TYPE_NONE && cd.false_type != ct.TYPE_NONE {
				_walk_type_for_variance(ctx, cd.true_type, pol, depth + 1)
				if !_acc_saturated_invariant(ctx.acc) {
					_walk_type_for_variance(ctx, cd.false_type, pol, depth + 1)
				}
			} else if _has_real_decl(cd.decl) {
				refs_tp := is_type_param_possibly_referenced(c, ctx.target_tp, cd.decl)
				refs_this := !refs_tp &&
					_can_expand_poly_this(ctx, depth) &&
					is_type_param_possibly_referenced(c, ctx.root_this_tp, cd.decl)
				if refs_tp || refs_this {
					in_active_cond := false
					for ci in 0 ..< ctx.active_cond_len {
						if ctx.active_cond_decls[ci] == cd.decl {
							in_active_cond = true
							break
						}
					}
					if in_active_cond {
						if refs_tp {
							ctx.acc.seen_cov = true
							ctx.acc.seen_contra = true
							ctx.acc.unreliable = true
							ctx.acc.unmeasurable_by_cond = true
						}
						return
					}
					saved_cond_len := ctx.active_cond_len
					if ctx.active_cond_len < len(ctx.active_cond_decls) {
						ctx.active_cond_decls[ctx.active_cond_len] = cd.decl
						ctx.active_cond_len += 1
					}
					defer ctx.active_cond_len = saved_cond_len

					true_t := _resolve_cond_branch_silent(c, tid, true)
					false_t := _resolve_cond_branch_silent(c, tid, false)
					if true_t != ct.TYPE_NONE && false_t != ct.TYPE_NONE {
						_walk_type_for_variance(ctx, true_t, pol, depth + 1)
						if !_acc_saturated_invariant(ctx.acc) {
							_walk_type_for_variance(ctx, false_t, pol, depth + 1)
						}
					} else if refs_tp {
						ctx.acc.seen_cov = true
						ctx.acc.seen_contra = true
						ctx.acc.unreliable = true
						ctx.acc.unmeasurable_by_cond = true
					}
				}
			}
		} else {
			r_this := ctx.root_this_tp if ctx.root_has_poly_this else ct.TYPE_NONE
			r_obj := ctx.root_obj if ctx.root_has_poly_this else ct.TYPE_NONE
			cond_mentions_tp := _mapper_targets_mention_tp(c, cd.mapper, ctx.target_tp, 0, nil, nil, r_this, r_obj) ||
				(cd.true_type != ct.TYPE_NONE && _ctx_mentions_target_tp(ctx, cd.true_type, cd.mapper)) ||
				(cd.false_type != ct.TYPE_NONE && _ctx_mentions_target_tp(ctx, cd.false_type, cd.mapper))
			// Polymorphic `this` bound through `cd.mapper` (e.g. `UpdateWithout<this, ...>`):
			// resolve and walk branches (bounded to `depth <= 3` and instantiation budget)
			// so `this["_"]["queryResult"]` inside the branch resolves to `target_tp`!
			cond_has_poly_this := !cond_mentions_tp &&
				_can_expand_poly_this(ctx, depth) &&
				_mapper_targets_mention_tp(c, cd.mapper, ctx.root_this_tp, 0, nil)
			if cond_mentions_tp || cond_has_poly_this {
				in_active_cond := false
				if _has_real_decl(cd.decl) {
					for ci in 0 ..< ctx.active_cond_len {
						if ctx.active_cond_decls[ci] == cd.decl {
							in_active_cond = true
							break
						}
					}
				}
				if in_active_cond {
					if cond_mentions_tp {
						ctx.acc.seen_cov = true
						ctx.acc.seen_contra = true
						ctx.acc.unreliable = true
						ctx.acc.unmeasurable_by_cond = true
					}
					return
				}
				saved_cond_len := ctx.active_cond_len
				if _has_real_decl(cd.decl) && ctx.active_cond_len < len(ctx.active_cond_decls) {
					ctx.active_cond_decls[ctx.active_cond_len] = cd.decl
					ctx.active_cond_len += 1
				}
				defer ctx.active_cond_len = saved_cond_len

				true_t := _resolve_cond_branch_silent(c, tid, true)
				false_t := _resolve_cond_branch_silent(c, tid, false)
				if true_t != ct.TYPE_NONE && false_t != ct.TYPE_NONE {
					_walk_type_for_variance(ctx, true_t, pol, depth + 1)
					if !_acc_saturated_invariant(ctx.acc) {
						_walk_type_for_variance(ctx, false_t, pol, depth + 1)
					}
				} else if cond_mentions_tp {
					ctx.acc.seen_cov = true
					ctx.acc.seen_contra = true
					ctx.acc.unreliable = true
					ctx.acc.unmeasurable_by_cond = true
				}
			}
		}

	case .Mapped:
		md_ptr := ct.store_mapped(&c.store, tid)
		if md_ptr == nil {
			return
		}
		md := md_ptr^
		name_mentions := md.name_type != ct.TYPE_NONE && _ctx_mentions_target_tp(ctx, md.name_type, md.mapper)
		con_mentions := _ctx_mentions_target_tp(ctx, md.constraint_type, md.mapper)
		// Exact `tsgo` (`relater.go:4010`): `-?` mapped types (`Required<T>`) are the ONLY
		// mapped types that set `.Unmeasurable`; non-`-?` mapped types fall back to `Invariant | Unreliable`.
		if md.optional_mod == .Remove && (con_mentions || name_mentions) {
			ctx.acc.unmeasurable = true
			return
		}
		if name_mentions {
			ctx.acc.seen_cov = true
			ctx.acc.seen_contra = true
			ctx.acc.unreliable = true
			return
		}
		hom_array_base := false
		if con_mentions {
			// Homomorphic `{ [P in keyof X]: ... }` without `as` key remapping is covariant in `X`
			// for the key set; optional conditional-keyof mapped types (e.g. `{ [P in allKeys<T>]?: U[] }`)
			// walk the key-domain conditional contravariantly (`_var_flip(pol)`) with `.Unreliable`;
			// other non-`keyof` mapped key domains stay `Invariant | Unreliable`.
			if md.name_type == ct.TYPE_NONE {
				if idx_t := ct.store_index_type(&c.store, md.constraint_type); idx_t != nil {
					mapped_idx_tgt := _apply_mapper_if_tp(c, idx_t.target, md.mapper)
					hom_array_base, _ = _is_array_or_tuple_base_for_mapped(c, mapped_idx_tgt)
					_walk_type_for_variance(ctx, mapped_idx_tgt, pol, depth + 1)
					if _acc_saturated_invariant(ctx.acc) {
						return
					}
				} else if md.optional_mod == .Add && ct.store_kind(&c.store, md.constraint_type) == .Conditional {
					ctx.acc.unreliable = true
					con_t := instantiate_type(c, md.constraint_type, md.mapper) if md.mapper != ct.MAPPER_ID_NONE else md.constraint_type
					_walk_type_for_variance(ctx, con_t, _var_flip(pol), depth + 1)
					if _acc_saturated_invariant(ctx.acc) {
						return
					}
				} else {
					ctx.acc.seen_cov = true
					ctx.acc.seen_contra = true
					ctx.acc.unreliable = true
					return
				}
			} else {
				ctx.acc.seen_cov = true
				ctx.acc.seen_contra = true
				ctx.acc.unreliable = true
				return
			}
		}
		// Homomorphic mapped types over arrays/tuples (`{ [k in keyof T]: Template(T[k]) }`) only apply
		// `Template` to numeric element keys (`T[number]`), NOT array method names — substitute
		// `md.type_param -> number` so inner conditionals like `T[k] extends ZodTypeAny ? T[k]["_output"] : never`
		// see `base(T[number]) = ZodTypeAny`!
		if hom_array_base && md.type_param != ct.TYPE_NONE && depth < VARIANCE_WALK_MAX_DEPTH - 2 {
			num_m, nm_err := ct.make_simple_mapper(&c.store, md.type_param, ct.TYPE_NUMBER)
			if nm_err == nil && num_m != ct.MAPPER_ID_NONE {
				eff_m := num_m
				if md.mapper != ct.MAPPER_ID_NONE {
					if merged, m_err := ct.merge_mappers(&c.store, num_m, md.mapper); m_err == nil && merged != ct.MAPPER_ID_NONE {
						eff_m = merged
					}
				}
				saved_diags := c.diags
				c.diags = nil
				inst_tmpl := instantiate_type(c, md.template_type, eff_m)
				c.diags = saved_diags
				if inst_tmpl != ct.TYPE_NONE {
					_walk_type_for_variance(ctx, inst_tmpl, pol, depth + 1)
					return
				}
			}
		}
		if md.template_type == ct.TYPE_NONE && depth < VARIANCE_WALK_MAX_DEPTH - 2 {
			r_this := ctx.root_this_tp if ctx.root_has_poly_this else ct.TYPE_NONE
			r_obj := ctx.root_obj if ctx.root_has_poly_this else ct.TYPE_NONE
			need_pop := md.mapper == ct.MAPPER_ID_NONE ||
				_mapper_targets_mention_tp(c, md.mapper, ctx.target_tp, 0, nil, nil, r_this, r_obj) ||
				(_can_expand_poly_this(ctx, depth) && _mapper_targets_mention_tp(c, md.mapper, ctx.root_this_tp, 0, nil))
			if need_pop {
				saved_diags := c.diags
				c.diags = nil
				if pop_md := _ensure_mapped_template_populated(c, tid); pop_md != nil {
					md = pop_md^
				}
				c.diags = saved_diags
			}
		}
		if md.template_type != ct.TYPE_NONE {
			if md.mapper == ct.MAPPER_ID_NONE {
				_walk_type_for_variance(ctx, md.template_type, pol, depth + 1)
			} else {
				tmpl_mentions_tp := _ctx_mentions_target_tp(ctx, md.template_type, md.mapper)
				mapper_has_poly_this := !tmpl_mentions_tp &&
					_can_expand_poly_this(ctx, depth) &&
					_mapper_targets_mention_tp(c, md.mapper, ctx.root_this_tp, 0, nil)
				if tmpl_mentions_tp || mapper_has_poly_this {
					// Resolve simple `template_type` mapped directly (e.g. `T[P]` under `T -> target_tp` is covariant!),
					// or instantiate mapped templates (e.g. `ZodFormattedError<T[K]>`, `OutputTypeOfTuple<T>`)
					// silently under `md.mapper` so monotone/recursive templates measure exact variance.
					if ia := ct.store_indexed_access(&c.store, md.template_type); ia != nil && ia.index_type == md.type_param {
						mapped_obj := _apply_mapper_if_tp(c, ia.object_type, md.mapper)
						_walk_type_for_variance(ctx, mapped_obj, pol, depth + 1)
					} else if depth < VARIANCE_WALK_MAX_DEPTH - 2 {
						saved_diags := c.diags
						c.diags = nil
						inst_tmpl := instantiate_type(c, md.template_type, md.mapper)
						c.diags = saved_diags
						if inst_tmpl != ct.TYPE_NONE && inst_tmpl != md.template_type {
							_walk_type_for_variance(ctx, inst_tmpl, pol, depth + 1)
						} else if tmpl_mentions_tp {
							ctx.acc.seen_cov = true
							ctx.acc.seen_contra = true
							ctx.acc.unreliable = true
						}
					} else if tmpl_mentions_tp {
						ctx.acc.seen_cov = true
						ctx.acc.seen_contra = true
						ctx.acc.unreliable = true
					}
				}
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
			if _acc_saturated_invariant(ctx.acc) {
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
			if !_acc_saturated_invariant(ctx.acc) && con_t != ct.TYPE_NONE {
				_walk_type_for_variance(ctx, con_t, pol, depth + 1)
			}
		}
	}
}

// Recognize `T extends U ? never : T` (`Exclude`, `NonNullable`, `noUndefined`), handling
// both materialized branches and lazy `true_type == TYPE_NONE` / `false_type == TYPE_NONE` AST branches.
@(private = "package", require_results)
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

// Recognize unconditionally true non-distributive conditional heads:
//   - Wrapper tuple `[X] extends [unknown]` / `[X] extends [any]` (e.g. `DrainOuterGeneric<T>`)
//   - Non-distributive `X extends unknown` / `X extends any`
@(private = "file", require_results)
_is_always_true_conditional_ext :: proc(
	c: ^Checker,
	inst_check, inst_ext: ct.Type_Id,
	is_distributive: bool,
) -> bool {
	if inst_ext == ct.TYPE_UNKNOWN || inst_ext == ct.TYPE_ANY {
		return true
	}
	if !is_distributive && ct.store_kind(&c.store, inst_check) == .Tuple && ct.store_kind(&c.store, inst_ext) == .Tuple {
		chk_tup := ct.store_tuple(&c.store, inst_check)
		ext_tup := ct.store_tuple(&c.store, inst_ext)
		if chk_tup != nil && ext_tup != nil && len(chk_tup.elem_types) == 1 && len(ext_tup.elem_types) == 1 {
			chk_flags := chk_tup.elem_flags[0] if len(chk_tup.elem_flags) == 1 else ct.Tuple_Elem_Flags{}
			ext_flags := ext_tup.elem_flags[0] if len(ext_tup.elem_flags) == 1 else ct.Tuple_Elem_Flags{}
			if chk_flags == {} && ext_flags == {} {
				ext_el := ext_tup.elem_types[0]
				return ext_el == ct.TYPE_UNKNOWN || ext_el == ct.TYPE_ANY
			}
		}
	}
	return false
}

// Recognize non-distributive `[X] extends [never]` guard tuple heads.
@(private = "file", require_results)
_is_never_guard_conditional :: proc(
	c: ^Checker,
	inst_check, inst_ext: ct.Type_Id,
) -> bool {
	if ct.store_kind(&c.store, inst_check) != .Tuple || ct.store_kind(&c.store, inst_ext) != .Tuple {
		return false
	}
	chk_tup := ct.store_tuple(&c.store, inst_check)
	ext_tup := ct.store_tuple(&c.store, inst_ext)
	if chk_tup == nil || ext_tup == nil || len(chk_tup.elem_types) != 1 || len(ext_tup.elem_types) != 1 {
		return false
	}
	chk_flags := chk_tup.elem_flags[0] if len(chk_tup.elem_flags) == 1 else ct.Tuple_Elem_Flags{}
	ext_flags := ext_tup.elem_flags[0] if len(ext_tup.elem_flags) == 1 else ct.Tuple_Elem_Flags{}
	return (chk_flags & {.Optional, .Rest, .Variadic}) == {} &&
		(ext_flags & {.Optional, .Rest, .Variadic}) == {} &&
		ext_tup.elem_types[0] == ct.TYPE_NEVER
}

// Cold helper for non-distributive `[X] extends [never] ? Fallback : Body(X)` guards so
// `_walk_type_for_variance` does not allocate/zero two `_Struct_Var_Ctx` structs on its hot stack frame.
@(private = "file", require_results)
_walk_never_guard_conditional :: proc(
	ctx: ^_Struct_Var_Ctx,
	tid: ct.Type_Id,
	pol: _Var_Polarity,
	depth: int,
) -> bool {
	c := ctx.c
	true_t := _resolve_cond_branch_silent(c, tid, true)
	false_t := _resolve_cond_branch_silent(c, tid, false)
	if true_t == ct.TYPE_NONE || false_t == ct.TYPE_NONE {
		return false
	}

	sub_ctx: _Struct_Var_Ctx
	sub_ctx.c = c
	sub_ctx.root_sym = ctx.root_sym
	sub_ctx.root_obj = ctx.root_obj
	sub_ctx.root_this_tp = ctx.root_this_tp
	sub_ctx.root_has_poly_this = ctx.root_has_poly_this
	sub_ctx.target_tp = ctx.target_tp
	sub_ctx.param_idx = ctx.param_idx
	sub_ctx.inst_start = ctx.inst_start
	sub_ctx.acc.hit_cycle_min_depth = max(int)
	_var_visited_init(&sub_ctx.visited, c.heap_alloc)
	defer _var_visited_destroy(&sub_ctx.visited)

	_walk_type_for_variance(&sub_ctx, true_t, pol, depth + 1)
	if sub_ctx.acc.seen_cov || sub_ctx.acc.seen_contra ||
		sub_ctx.acc.seen_bivariant || sub_ctx.acc.unmeasurable || sub_ctx.acc.unreliable {
		return false
	}

	_var_visited_destroy(&sub_ctx.visited)
	sub_ctx.acc = _Struct_Var_Acc{hit_cycle_min_depth = max(int)}
	_var_visited_init(&sub_ctx.visited, c.heap_alloc)
	_walk_type_for_variance(&sub_ctx, false_t, pol, depth + 1)

	false_uses_tp := sub_ctx.acc.seen_cov || sub_ctx.acc.seen_contra || sub_ctx.acc.seen_bivariant
	if !false_uses_tp || sub_ctx.acc.unmeasurable {
		return false
	}
	ctx.acc.seen_cov = ctx.acc.seen_cov || sub_ctx.acc.seen_cov
	ctx.acc.seen_contra = ctx.acc.seen_contra || sub_ctx.acc.seen_contra
	ctx.acc.seen_bivariant = ctx.acc.seen_bivariant || sub_ctx.acc.seen_bivariant
	ctx.acc.has_contra_self_rec = ctx.acc.has_contra_self_rec || sub_ctx.acc.has_contra_self_rec
	ctx.acc.unreliable = true
	if sub_ctx.acc.hit_cycle_min_depth < ctx.acc.hit_cycle_min_depth {
		ctx.acc.hit_cycle_min_depth = sub_ctx.acc.hit_cycle_min_depth
	}
	return true
}

// Resolve a conditional branch silently (no speculative diagnostics emitted during variance walk).
@(private = "file", require_results)
_resolve_cond_branch_silent :: proc(c: ^Checker, cond_id: ct.Type_Id, is_true: bool) -> ct.Type_Id {
	saved_diags := c.diags
	c.diags = nil
	res := get_conditional_true_type(c, cond_id) if is_true else get_conditional_false_type(c, cond_id)
	c.diags = saved_diags
	return res
}

// Check whether a conditional's false branch is top type (`unknown` or `any`) — including chained
// nested conditionals ending in `unknown`/`any` (e.g. `ZodFormattedError<T>`) — without forcing
// full resolution when unnecessary.
@(private = "file", require_results)
_is_cond_false_top_type :: proc(c: ^Checker, cond_id: ct.Type_Id, cd: ct.Conditional_Data, depth: int = 0) -> bool {
	if depth >= 4 {
		return false
	}
	if cd.false_type != ct.TYPE_NONE {
		ft := _apply_mapper_if_tp(c, cd.false_type, cd.mapper)
		if ft == ct.TYPE_UNKNOWN || ft == ct.TYPE_ANY {
			return true
		}
		if ct.store_kind(&c.store, ft) == .Conditional {
			if sub_cd := ct.store_conditional(&c.store, ft); sub_cd != nil {
				return _is_cond_false_top_type(c, ft, sub_cd^, depth + 1)
			}
		}
		return false
	}
	if _has_real_decl(cd.decl) {
		f := binder.get_file(c.pb, cd.decl.file)
		if f != nil && int(cd.decl.node) < len(f.nodes) {
			if cn, is_cn := f.nodes[cd.decl.node].(^ast.Ts_Conditional_Type); is_cn && cn != nil && cn.false_type != nil {
				fn := cn.false_type
				for step := 0; step < 8; step += 1 {
					if p, ok := fn.(^ast.Ts_Parenthesized_Type); ok && p != nil && p.type_annotation != nil {
						fn = p.type_annotation
						continue
					}
					if sub_cn, ok := fn.(^ast.Ts_Conditional_Type); ok && sub_cn != nil && sub_cn.false_type != nil {
						fn = sub_cn.false_type
						continue
					}
					break
				}
				if _, is_unk := fn.(^ast.Ts_Unknown_Keyword); is_unk {
					return true
				}
				if _, is_any := fn.(^ast.Ts_Any_Keyword); is_any {
					return true
				}
			}
		}
	}
	ft := _resolve_cond_branch_silent(c, cond_id, false)
	if ft == ct.TYPE_UNKNOWN || ft == ct.TYPE_ANY {
		return true
	}
	if ct.store_kind(&c.store, ft) == .Conditional {
		if sub_cd := ct.store_conditional(&c.store, ft); sub_cd != nil {
			return _is_cond_false_top_type(c, ft, sub_cd^, depth + 1)
		}
	}
	return false
}

// Measure both pure covariance and monotonicity of `tid` in `ctx.target_tp` in a single sub-walk.
@(private = "file", require_results)
_measure_check_variance_in_tp :: proc(
	c: ^Checker,
	ctx: ^_Struct_Var_Ctx,
	tid: ct.Type_Id,
	depth: int,
) -> (is_cov: bool, is_monotone: bool) {
	if tid == ctx.target_tp {
		return true, true
	}
	sub_ctx: _Struct_Var_Ctx
	sub_ctx.c = c
	sub_ctx.root_sym = ctx.root_sym
	sub_ctx.root_obj = ctx.root_obj
	sub_ctx.root_this_tp = ctx.root_this_tp
	sub_ctx.root_has_poly_this = ctx.root_has_poly_this
	sub_ctx.target_tp = ctx.target_tp
	sub_ctx.param_idx = ctx.param_idx
	sub_ctx.strict_self_rec = ctx.strict_self_rec
	sub_ctx.inst_start = ctx.inst_start
	sub_ctx.active_cond_decls = ctx.active_cond_decls
	sub_ctx.active_cond_len = ctx.active_cond_len
	sub_ctx.acc.hit_cycle_min_depth = max(int)
	_var_visited_init(&sub_ctx.visited, c.heap_alloc)
	_walk_type_for_variance(&sub_ctx, tid, .Covariant, depth)
	_var_visited_destroy(&sub_ctx.visited)
	if sub_ctx.acc.unmeasurable {
		return false, false
	}
	is_cov = !sub_ctx.acc.seen_contra
	seen_cov := sub_ctx.acc.seen_cov
	seen_contra := sub_ctx.acc.seen_contra
	if sub_ctx.acc.has_contra_self_rec && (seen_cov || seen_contra) {
		seen_cov = true
		seen_contra = true
	}
	is_monotone = !(seen_cov && seen_contra)
	return is_cov, is_monotone
}

// Verify `tid` is purely covariant (never contravariant or unmeasurable) in `ctx.target_tp`.
@(private = "file", require_results)
_is_type_covariant_in_tp :: proc(
	c: ^Checker,
	ctx: ^_Struct_Var_Ctx,
	tid: ct.Type_Id,
	depth: int,
) -> bool {
	is_cov, _ := _measure_check_variance_in_tp(c, ctx, tid, depth)
	return is_cov
}

@(private = "file", require_results)
_type_accepts_nullish :: proc "contextless" (c: ^Checker, tid: ct.Type_Id) -> bool {
	if tid == ct.TYPE_NONE {
		return false
	}
	f := ct.store_flags(&c.store, tid)
	if (f & (ct.TYPE_FLAGS_NULLABLE | ct.Type_Flags{.Any, .Unknown, .Void})) != {} {
		return true
	}
	if ct.store_kind(&c.store, tid) == .Union {
		if u := ct.store_union(&c.store, tid); u != nil {
			for m in u.types {
				mf := ct.store_flags(&c.store, m)
				if (mf & (ct.TYPE_FLAGS_NULLABLE | ct.Type_Flags{.Any, .Unknown, .Void})) != {} {
					return true
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
_strip_nullish_from_union :: proc(c: ^Checker, tid: ct.Type_Id) -> (non_null: ct.Type_Id, had_null: bool) {
	u := ct.store_union(&c.store, tid)
	if u == nil || len(u.types) == 0 {
		return ct.TYPE_NONE, false
	}
	m_stack: [16]ct.Type_Id = ---
	kept_n := 0
	if len(u.types) > len(m_stack) {
		return ct.TYPE_NONE, false
	}
	for m in u.types {
		if m == ct.TYPE_NULL || m == ct.TYPE_UNDEFINED {
			had_null = true
			continue
		}
		m_stack[kept_n] = m
		kept_n += 1
	}
	if !had_null || kept_n == 0 {
		return ct.TYPE_NONE, had_null
	}
	if kept_n == 1 {
		return m_stack[0], true
	}
	res, err := ct.make_union(&c.store, m_stack[:kept_n])
	if err != nil {
		return ct.TYPE_NONE, false
	}
	return res, true
}

@(private = "file", require_results)
_get_callback_param_sig :: proc(c: ^Checker, tid: ct.Type_Id) -> (ct.Sig_Id, bool) {
	if tid < ct.TYPE_FIRST_DYNAMIC {
		return ct.SIG_ID_NONE, false
	}
	non_null := tid
	if ct.store_kind(&c.store, tid) == .Union {
		u := ct.store_union(&c.store, tid)
		if u == nil {
			return ct.SIG_ID_NONE, false
		}
		found := ct.TYPE_NONE
		for m in u.types {
			if m == ct.TYPE_NULL || m == ct.TYPE_UNDEFINED {
				continue
			}
			if found != ct.TYPE_NONE {
				return ct.SIG_ID_NONE, false
			}
			found = m
		}
		if found == ct.TYPE_NONE {
			return ct.SIG_ID_NONE, false
		}
		non_null = found
	}
	h := ct.store_header(&c.store, non_null)
	if h == nil || h.kind != .Object || (.Class in h.object_flags) || (.Interface in h.object_flags) || (.Reference in h.object_flags) {
		return ct.SIG_ID_NONE, false
	}
	obj := ct.store_object(&c.store, non_null)
	if obj == nil {
		return ct.SIG_ID_NONE, false
	}
	if (.Instantiated in h.object_flags) && (.Members_Resolved not_in h.object_flags) && obj.target != ct.TYPE_NONE {
		target := obj.target
		ensure_object_members_resolved(c, target)
		if tobj := ct.store_object(&c.store, target); tobj == nil ||
			len(ct.object_call_sigs(&c.store, tobj)) != 1 ||
			len(ct.object_props(&c.store, tobj)) > 0 ||
			len(ct.object_construct_sigs(&c.store, tobj)) > 0 {
			return ct.SIG_ID_NONE, false
		}
		ensure_object_members_resolved(c, non_null)
		obj = ct.store_object(&c.store, non_null)
		if obj == nil {
			return ct.SIG_ID_NONE, false
		}
	}
	calls := ct.object_call_sigs(&c.store, obj)
	if len(calls) != 1 || len(ct.object_props(&c.store, obj)) > 0 || len(ct.object_construct_sigs(&c.store, obj)) > 0 {
		return ct.SIG_ID_NONE, false
	}
	sig := ct.store_signature(&c.store, calls[0])
	if sig == nil || sig.predicate.kind != .None {
		return ct.SIG_ID_NONE, false
	}
	return calls[0], true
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
// Memoizes `(tid, target_tp) -> TYPE_TRUE / TYPE_FALSE` in `c.mentions_tp_memo` when
// `mapper_id == MAPPER_ID_NONE` and no cycle/depth cutoff or in-progress member resolution occurred.
// Resolve a concrete property on `obj_tid` during polymorphic-`this` variance inspection
// (never invokes variance measurement or relation queries; cycle-bounded by `depth`).
@(private = "file", require_results)
_lookup_prop_for_this_variance :: proc(
	c: ^Checker,
	obj_tid: ct.Type_Id,
	prop_atom: str.Atom,
	root_obj: ct.Type_Id,
	depth: int,
) -> (ct.Type_Id, bool) {
	if obj_tid == ct.TYPE_NONE || depth >= 8 {
		return ct.TYPE_NONE, false
	}
	h := ct.store_header(&c.store, obj_tid)
	if h == nil {
		return ct.TYPE_NONE, false
	}
	#partial switch h.kind {
	case .Object:
		obj := ct.store_object(&c.store, obj_tid)
		if obj == nil {
			return ct.TYPE_NONE, false
		}
		if obj_tid == root_obj {
			if p, ok := ct.object_find_prop(&c.store, obj, prop_atom); ok && p.type_id != ct.TYPE_NONE {
				return p.type_id, true
			}
			return ct.TYPE_NONE, false
		}
		if (.Reference in h.object_flags) && obj.target != ct.TYPE_NONE {
			if p, ok := get_instantiated_property_of_ref(c, obj_tid, prop_atom); ok && p.type_id != ct.TYPE_NONE {
				return p.type_id, true
			}
			return ct.TYPE_NONE, false
		}
		if (.Instantiated in h.object_flags) && (.Members_Resolved not_in h.object_flags) {
			if p, ok := get_property_of_type(c, obj_tid, prop_atom); ok && p.type_id != ct.TYPE_NONE {
				return p.type_id, true
			}
			return ct.TYPE_NONE, false
		}
		if .Members_Resolved not_in h.object_flags {
			if .Members_Resolving in h.object_flags {
				return ct.TYPE_NONE, false
			}
			ensure_object_members_resolved(c, obj_tid)
			obj = ct.store_object(&c.store, obj_tid)
			if obj == nil {
				return ct.TYPE_NONE, false
			}
		}
		if p, ok := ct.object_find_prop(&c.store, obj, prop_atom); ok && p.type_id != ct.TYPE_NONE {
			return p.type_id, true
		}
		return ct.TYPE_NONE, false
	case .Intersection:
		inter := ct.store_intersection(&c.store, obj_tid)
		if inter == nil || len(inter.types) == 0 {
			return ct.TYPE_NONE, false
		}
		n := len(inter.types)
		found_stack: [8]ct.Type_Id = ---
		found_n := 0
		for i in 0 ..< n {
			m := ct.store_intersection(&c.store, obj_tid).types[i]
			if pt, ok := _lookup_prop_for_this_variance(c, m, prop_atom, root_obj, depth + 1); ok {
				if found_n < len(found_stack) {
					found_stack[found_n] = pt
					found_n += 1
				}
			}
		}
		if found_n == 0 {
			return ct.TYPE_NONE, false
		}
		if found_n == 1 {
			return found_stack[0], true
		}
		res, err := ct.make_intersection(&c.store, found_stack[:found_n])
		if err != nil {
			return found_stack[0], true
		}
		return res, true
	}
	return ct.TYPE_NONE, false
}

// Resolve a concrete-key indexed access chain rooted at `root_this_tp` (e.g. `this['_']['queryResult']`)
// against `root_obj`'s declared members so variance measurement sees type parameters flowing through
// `this['_'][...]`.
@(private = "file", require_results)
_resolve_this_indexed_access :: proc(
	c: ^Checker,
	ia_tid: ct.Type_Id,
	mapper_id: ct.Mapper_Id,
	root_this_tp: ct.Type_Id,
	root_obj: ct.Type_Id,
	depth: int = 0,
) -> (ct.Type_Id, bool) {
	if root_this_tp == ct.TYPE_NONE || root_obj == ct.TYPE_NONE || depth >= 8 {
		return ct.TYPE_NONE, false
	}
	ia := ct.store_indexed_access(&c.store, ia_tid)
	if ia == nil {
		return ct.TYPE_NONE, false
	}
	obj_t := ia.object_type
	idx_t := ia.index_type
	if mapper_id != ct.MAPPER_ID_NONE {
		if ct.store_kind(&c.store, obj_t) == .Type_Parameter {
			obj_t = instantiate_type(c, obj_t, mapper_id)
		}
		if ct.store_kind(&c.store, idx_t) == .Type_Parameter {
			idx_t = instantiate_type(c, idx_t, mapper_id)
		}
	}
	prop_atom, is_concrete := _concrete_prop_atom_from_key(c, idx_t)
	if !is_concrete {
		return ct.TYPE_NONE, false
	}
	resolved_obj := ct.TYPE_NONE
	if obj_t == root_this_tp {
		resolved_obj = root_obj
	} else if ct.store_kind(&c.store, obj_t) == .Indexed_Access {
		sub_obj, ok := _resolve_this_indexed_access(c, obj_t, mapper_id, root_this_tp, root_obj, depth + 1)
		if !ok {
			return ct.TYPE_NONE, false
		}
		resolved_obj = sub_obj
	} else {
		return ct.TYPE_NONE, false
	}
	if resolved_obj == ct.TYPE_NONE || resolved_obj == ct.TYPE_ERROR || resolved_obj == ct.TYPE_ANY || resolved_obj == ct.TYPE_UNKNOWN {
		return ct.TYPE_NONE, false
	}
	return _lookup_prop_for_this_variance(c, resolved_obj, prop_atom, root_obj, 0)
}

@(private = "file", require_results)
_mapper_binds_tp :: proc "contextless" (
	s: ^ct.Type_Store,
	mapper_id: ct.Mapper_Id,
	tp_id: ct.Type_Id,
	depth: int,
) -> bool {
	if mapper_id == ct.MAPPER_ID_NONE || depth >= 32 {
		return false
	}
	m_ptr := ct.store_mapper(s, mapper_id)
	if m_ptr == nil {
		return false
	}
	m := m_ptr^
	switch m.kind {
	case .Identity:
		return false
	case .Simple:
		return tp_id == ct.Type_Id(m.a)
	case .Array:
		srcs := ct.store_type_list(s, ct.Type_List_Id(m.a))
		for src in srcs {
			if src == tp_id {
				return true
			}
		}
		return false
	case .Merged, .Composite:
		return _mapper_binds_tp(s, ct.Mapper_Id(m.a), tp_id, depth + 1) ||
			_mapper_binds_tp(s, ct.Mapper_Id(m.b), tp_id, depth + 1)
	}
	return false
}

// Pure read-only check for whether type parameter `tp_id`, when viewed through `mapper_id`,
// mentions `target_tp` — zero `instantiate_type` calls when walking `.Simple`/`.Array`/`.Composite`/`.Merged`
// mappers (including polymorphic-`this` mappers).
// Returns `(mentions, bound)` where `bound` is true iff `mapper_id` explicitly binds `tp_id`.
@(private = "package", require_results)
_tp_under_mapper_mentions_target_tp :: proc(
	c: ^Checker,
	tp_id: ct.Type_Id,
	target_tp: ct.Type_Id,
	mapper_id: ct.Mapper_Id,
	depth: int,
	visited: ^_Type_Visit_Set,
	cutoff: ^bool,
	root_this_tp: ct.Type_Id,
	root_obj: ct.Type_Id,
	depth_cutoff: ^bool,
	mapper_depth: int = 0,
	outer_mapper: ct.Mapper_Id = ct.MAPPER_ID_NONE,
) -> (mentions: bool, bound: bool) {
	if mapper_id == ct.MAPPER_ID_NONE || mapper_depth >= 32 {
		if mapper_depth >= 32 {
			if cutoff != nil {
				cutoff^ = true
			}
			if depth_cutoff != nil {
				depth_cutoff^ = true
			}
		}
		return false, false
	}
	m_ptr := ct.store_mapper(&c.store, mapper_id)
	if m_ptr == nil {
		return false, false
	}
	m := m_ptr^
	switch m.kind {
	case .Identity:
		return false, false

	case .Simple:
		if tp_id != ct.Type_Id(m.a) {
			return false, false
		}
		tgt := ct.Type_Id(m.b)
		if tgt < ct.TYPE_FIRST_DYNAMIC {
			return false, true
		}
		if outer_mapper != ct.MAPPER_ID_NONE {
			return _type_mentions_target_tp(c, tgt, target_tp, outer_mapper, depth + 1, visited, cutoff, root_this_tp, root_obj, depth_cutoff), true
		}
		if tgt == target_tp {
			return true, true
		}
		if tgt == tp_id {
			return false, true
		}
		return _type_mentions_target_tp(c, tgt, target_tp, ct.MAPPER_ID_NONE, depth + 1, visited, cutoff, root_this_tp, root_obj, depth_cutoff), true

	case .Array:
		srcs := ct.store_type_list(&c.store, ct.Type_List_Id(m.a))
		for src, idx in srcs {
			if src == tp_id {
				tgts := ct.store_type_list(&c.store, ct.Type_List_Id(m.b))
				tgt := tgts[idx] if idx < len(tgts) else ct.TYPE_ANY
				if tgt < ct.TYPE_FIRST_DYNAMIC {
					return false, true
				}
				if outer_mapper != ct.MAPPER_ID_NONE {
					return _type_mentions_target_tp(c, tgt, target_tp, outer_mapper, depth + 1, visited, cutoff, root_this_tp, root_obj, depth_cutoff), true
				}
				if tgt == target_tp {
					return true, true
				}
				if tgt == tp_id {
					return false, true
				}
				return _type_mentions_target_tp(c, tgt, target_tp, ct.MAPPER_ID_NONE, depth + 1, visited, cutoff, root_this_tp, root_obj, depth_cutoff), true
			}
		}
		return false, false

	case .Merged:
		m1, m2 := ct.Mapper_Id(m.a), ct.Mapper_Id(m.b)
		if mentions1, bound1 := _tp_under_mapper_mentions_target_tp(
			c, tp_id, target_tp, m1, depth, visited, cutoff, root_this_tp, root_obj, depth_cutoff, mapper_depth + 1, outer_mapper,
		); bound1 {
			return mentions1, true
		}
		return _tp_under_mapper_mentions_target_tp(
			c, tp_id, target_tp, m2, depth, visited, cutoff, root_this_tp, root_obj, depth_cutoff, mapper_depth + 1, outer_mapper,
		)

	case .Composite:
		m1, m2 := ct.Mapper_Id(m.a), ct.Mapper_Id(m.b)
		if _mapper_binds_tp(&c.store, m1, tp_id, 0) {
			next_outer := m2
			if outer_mapper != ct.MAPPER_ID_NONE {
				next_outer = outer_mapper if m2 == ct.MAPPER_ID_NONE else next_outer
				if m2 != ct.MAPPER_ID_NONE {
					next_outer, _ = ct.combine_mappers(&c.store, m2, outer_mapper)
				}
			}
			if mentions1, bound1 := _tp_under_mapper_mentions_target_tp(
				c, tp_id, target_tp, m1, depth, visited, cutoff, root_this_tp, root_obj, depth_cutoff, mapper_depth + 1, next_outer,
			); bound1 {
				return mentions1, true
			}
		}
		return _tp_under_mapper_mentions_target_tp(
			c, tp_id, target_tp, m2, depth, visited, cutoff, root_this_tp, root_obj, depth_cutoff, mapper_depth + 1, outer_mapper,
		)
	}
	return false, false
}

@(private = "file", require_results)
_type_mentions_target_tp :: proc(
	c: ^Checker,
	tid: ct.Type_Id,
	target_tp: ct.Type_Id,
	mapper_id: ct.Mapper_Id,
	depth: int,
	visited: ^_Type_Visit_Set = nil,
	cutoff: ^bool = nil,
	root_this_tp: ct.Type_Id = ct.TYPE_NONE,
	root_obj: ct.Type_Id = ct.TYPE_NONE,
	depth_cutoff: ^bool = nil,
) -> bool {
	if tid < ct.TYPE_FIRST_DYNAMIC || target_tp == ct.TYPE_NONE {
		return false
	}
	if depth >= 16 {
		if cutoff != nil {
			cutoff^ = true
		}
		if depth_cutoff != nil {
			depth_cutoff^ = true
		}
		return false
	}
	if tid == target_tp {
		if mapper_id == ct.MAPPER_ID_NONE {
			return true
		}
		mentions, bound := _tp_under_mapper_mentions_target_tp(c, tid, target_tp, mapper_id, depth, visited, cutoff, root_this_tp, root_obj, depth_cutoff)
		return mentions if bound else true
	}
	h := ct.store_header(&c.store, tid)
	if h == nil {
		return false
	}
	kind := h.kind
	if kind == .Type_Parameter {
		if mapper_id != ct.MAPPER_ID_NONE {
			mentions, _ := _tp_under_mapper_mentions_target_tp(c, tid, target_tp, mapper_id, depth, visited, cutoff, root_this_tp, root_obj, depth_cutoff)
			return mentions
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

	// Only consult/populate `c.mentions_tp_memo` when `root_this_tp == ct.TYPE_NONE` (so results
	// that depend on resolving `this['...']` on `root_obj` never poison or read stale cache entries).
	use_memo := mapper_id == ct.MAPPER_ID_NONE && root_this_tp == ct.TYPE_NONE
	if use_memo {
		if cached, hit := _steady_pair_map_get(&c.mentions_tp_memo, u32(tid), u32(target_tp)); hit {
			return cached == ct.TYPE_TRUE
		}
	}

	local_v: _Type_Visit_Set = ---
	v := visited
	if v == nil {
		local_v.len = 0
		v = &local_v
	}
	if !_type_visit_enter(v, tid) {
		if cutoff != nil {
			cutoff^ = true
		}
		return false
	}

	sub_cutoff := false
	child_cut := &sub_cutoff if use_memo else cutoff
	res := false

	#partial switch kind {
	case .Union:
		if u := ct.store_union(&c.store, tid); u != nil {
			n := len(u.types)
			for i in 0 ..< n {
				m := ct.store_union(&c.store, tid).types[i]
				if _type_mentions_target_tp(c, m, target_tp, mapper_id, depth + 1, v, child_cut, root_this_tp, root_obj, depth_cutoff) {
					res = true
					break
				}
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, tid); inter != nil {
			n := len(inter.types)
			for i in 0 ..< n {
				m := ct.store_intersection(&c.store, tid).types[i]
				if _type_mentions_target_tp(c, m, target_tp, mapper_id, depth + 1, v, child_cut, root_this_tp, root_obj, depth_cutoff) {
					res = true
					break
				}
			}
		}
	case .Tuple:
		if tup := ct.store_tuple(&c.store, tid); tup != nil {
			n := len(tup.elem_types)
			for i in 0 ..< n {
				el := ct.store_tuple(&c.store, tid).elem_types[i]
				if _type_mentions_target_tp(c, el, target_tp, mapper_id, depth + 1, v, child_cut, root_this_tp, root_obj, depth_cutoff) {
					res = true
					break
				}
			}
		}
	case .Object:
		obj_flags := h.object_flags
		obj := ct.store_object(&c.store, tid)
		if obj != nil {
			if .Reference in obj_flags {
				n_args := len(ct.object_type_args(&c.store, obj))
				for i in 0 ..< n_args {
					a := ct.object_type_args(&c.store, ct.store_object(&c.store, tid))[i]
					if _type_mentions_target_tp(c, a, target_tp, mapper_id, depth + 1, v, child_cut, root_this_tp, root_obj, depth_cutoff) {
						res = true
						break
					}
				}
			} else if (.Class in obj_flags) || (.Interface in obj_flags) {
				// Nominal uninstantiated class/interface does not mention outer type params.
			} else if (.Instantiated in obj_flags) && (.Members_Resolved not_in obj_flags) &&
				obj.target != ct.TYPE_NONE && obj.mapper != ct.MAPPER_ID_NONE {
				obj_target := obj.target
				next_m := obj.mapper
				if mapper_id != ct.MAPPER_ID_NONE {
					next_m, _ = ct.combine_mappers(&c.store, next_m, mapper_id)
				}
				res = _type_mentions_target_tp(c, obj_target, target_tp, next_m, depth + 1, v, child_cut, root_this_tp, root_obj, depth_cutoff)
			} else {
				if .Members_Resolved not_in obj_flags {
					if child_cut != nil {
						child_cut^ = true
					}
				}
				n_calls := len(ct.object_call_sigs(&c.store, obj))
				for ci in 0 ..< n_calls {
					sid := ct.object_call_sigs(&c.store, ct.store_object(&c.store, tid))[ci]
					if sig := ct.store_signature(&c.store, sid); sig != nil {
						s_ret := sig.return_type
						s_this := sig.this_param
						s_pred := sig.predicate.type_id
						n_params := len(sig.params)
						if _type_mentions_target_tp(c, s_ret, target_tp, mapper_id, depth + 1, v, child_cut, root_this_tp, root_obj, depth_cutoff) {
							res = true
							break
						}
						if s_this != ct.TYPE_NONE && _type_mentions_target_tp(c, s_this, target_tp, mapper_id, depth + 1, v, child_cut, root_this_tp, root_obj, depth_cutoff) {
							res = true
							break
						}
						if s_pred != ct.TYPE_NONE && _type_mentions_target_tp(c, s_pred, target_tp, mapper_id, depth + 1, v, child_cut, root_this_tp, root_obj, depth_cutoff) {
							res = true
							break
						}
						for pi in 0 ..< n_params {
							pt := ct.store_signature(&c.store, sid).params[pi].type_id
							if _type_mentions_target_tp(c, pt, target_tp, mapper_id, depth + 1, v, child_cut, root_this_tp, root_obj, depth_cutoff) {
								res = true
								break
							}
						}
						if res {
							break
						}
					}
				}
				if !res {
					n_ctors := len(ct.object_construct_sigs(&c.store, ct.store_object(&c.store, tid)))
					for ci in 0 ..< n_ctors {
						sid := ct.object_construct_sigs(&c.store, ct.store_object(&c.store, tid))[ci]
						if sig := ct.store_signature(&c.store, sid); sig != nil {
							s_ret := sig.return_type
							n_params := len(sig.params)
							if _type_mentions_target_tp(c, s_ret, target_tp, mapper_id, depth + 1, v, child_cut, root_this_tp, root_obj, depth_cutoff) {
								res = true
								break
							}
							for pi in 0 ..< n_params {
								pt := ct.store_signature(&c.store, sid).params[pi].type_id
								if _type_mentions_target_tp(c, pt, target_tp, mapper_id, depth + 1, v, child_cut, root_this_tp, root_obj, depth_cutoff) {
									res = true
									break
								}
							}
							if res {
								break
							}
						}
					}
				}
				if !res {
					n_props := len(ct.object_props(&c.store, ct.store_object(&c.store, tid)))
					for pi in 0 ..< n_props {
						pt := ct.object_props(&c.store, ct.store_object(&c.store, tid))[pi].type_id
						if _type_mentions_target_tp(c, pt, target_tp, mapper_id, depth + 1, v, child_cut, root_this_tp, root_obj, depth_cutoff) {
							res = true
							break
						}
					}
				}
				if !res {
					n_idxs := len(ct.object_index_infos(&c.store, ct.store_object(&c.store, tid)))
					for ii_i in 0 ..< n_idxs {
						ii := ct.object_index_infos(&c.store, ct.store_object(&c.store, tid))[ii_i]
						if _type_mentions_target_tp(c, ii.key_type, target_tp, mapper_id, depth + 1, v, child_cut, root_this_tp, root_obj, depth_cutoff) ||
							_type_mentions_target_tp(c, ii.value_type, target_tp, mapper_id, depth + 1, v, child_cut, root_this_tp, root_obj, depth_cutoff) {
							res = true
							break
						}
					}
				}
			}
		}
	case .Index:
		if idx := ct.store_index_type(&c.store, tid); idx != nil {
			res = _type_mentions_target_tp(c, idx.target, target_tp, mapper_id, depth + 1, v, child_cut, root_this_tp, root_obj, depth_cutoff)
		}
	case .Indexed_Access:
		if ia := ct.store_indexed_access(&c.store, tid); ia != nil {
			ia_obj := ia.object_type
			ia_idx := ia.index_type
			if root_this_tp != ct.TYPE_NONE && root_obj != ct.TYPE_NONE {
				if resolved_t, ok := _resolve_this_indexed_access(c, tid, mapper_id, root_this_tp, root_obj, 0); ok && resolved_t != tid {
					res = _type_mentions_target_tp(c, resolved_t, target_tp, ct.MAPPER_ID_NONE, depth + 1, v, child_cut, root_this_tp, root_obj, depth_cutoff)
					break
				}
			}
			res = _type_mentions_target_tp(c, ia_obj, target_tp, mapper_id, depth + 1, v, child_cut, root_this_tp, root_obj, depth_cutoff) ||
				_type_mentions_target_tp(c, ia_idx, target_tp, mapper_id, depth + 1, v, child_cut, root_this_tp, root_obj, depth_cutoff)
		}
	case .Conditional:
		if cd_ptr := ct.store_conditional(&c.store, tid); cd_ptr != nil {
			cd := cd_ptr^
			inner_m := cd.mapper
			if mapper_id != ct.MAPPER_ID_NONE {
				inner_m, _ = ct.combine_mappers(&c.store, inner_m, mapper_id)
			}
			if cd.mapper != ct.MAPPER_ID_NONE && _mapper_targets_mention_tp(c, cd.mapper, target_tp, depth + 1, v, child_cut, root_this_tp, root_obj, depth_cutoff, mapper_id) {
				res = true
			} else {
				res = _type_mentions_target_tp(c, cd.check_type, target_tp, inner_m, depth + 1, v, child_cut, root_this_tp, root_obj, depth_cutoff) ||
					_type_mentions_target_tp(c, cd.extends_type, target_tp, inner_m, depth + 1, v, child_cut, root_this_tp, root_obj, depth_cutoff) ||
					_type_mentions_target_tp(c, cd.true_type, target_tp, inner_m, depth + 1, v, child_cut, root_this_tp, root_obj, depth_cutoff) ||
					_type_mentions_target_tp(c, cd.false_type, target_tp, inner_m, depth + 1, v, child_cut, root_this_tp, root_obj, depth_cutoff)
			}
		}
	case .Mapped:
		if md_ptr := ct.store_mapped(&c.store, tid); md_ptr != nil {
			md := md_ptr^
			inner_m := md.mapper
			if mapper_id != ct.MAPPER_ID_NONE {
				inner_m, _ = ct.combine_mappers(&c.store, inner_m, mapper_id)
			}
			if md.mapper != ct.MAPPER_ID_NONE && _mapper_targets_mention_tp(c, md.mapper, target_tp, depth + 1, v, child_cut, root_this_tp, root_obj, depth_cutoff, mapper_id) {
				res = true
			} else {
				res = _type_mentions_target_tp(c, md.constraint_type, target_tp, inner_m, depth + 1, v, child_cut, root_this_tp, root_obj, depth_cutoff) ||
					(md.name_type != ct.TYPE_NONE && _type_mentions_target_tp(c, md.name_type, target_tp, inner_m, depth + 1, v, child_cut, root_this_tp, root_obj, depth_cutoff)) ||
					_type_mentions_target_tp(c, md.template_type, target_tp, inner_m, depth + 1, v, child_cut, root_this_tp, root_obj, depth_cutoff)
			}
		}
	case .Template_Literal:
		if tpl := ct.store_template_literal(&c.store, tid); tpl != nil {
			n := len(tpl.types)
			for i in 0 ..< n {
				et := ct.store_template_literal(&c.store, tid).types[i]
				if _type_mentions_target_tp(c, et, target_tp, mapper_id, depth + 1, v, child_cut, root_this_tp, root_obj, depth_cutoff) {
					res = true
					break
				}
			}
		}
	case .String_Mapping:
		if sm := ct.store_string_mapping(&c.store, tid); sm != nil {
			res = _type_mentions_target_tp(c, sm.target, target_tp, mapper_id, depth + 1, v, child_cut, root_this_tp, root_obj, depth_cutoff)
		}
	case .Substitution:
		if sub := ct.store_substitution(&c.store, tid); sub != nil {
			sub_base := sub.base_type
			sub_con := sub.constraint
			res = _type_mentions_target_tp(c, sub_base, target_tp, mapper_id, depth + 1, v, child_cut, root_this_tp, root_obj, depth_cutoff) ||
				(sub_con != ct.TYPE_NONE && _type_mentions_target_tp(c, sub_con, target_tp, mapper_id, depth + 1, v, child_cut, root_this_tp, root_obj, depth_cutoff))
		}
	}

	if sub_cutoff && cutoff != nil {
		cutoff^ = true
	}
	if use_memo && c.members_resolving_depth == 0 {
		if res {
			_steady_pair_map_put(&c.mentions_tp_memo, u32(tid), u32(target_tp), ct.TYPE_TRUE)
		} else if !sub_cutoff {
			_steady_pair_map_put(&c.mentions_tp_memo, u32(tid), u32(target_tp), ct.TYPE_FALSE)
		}
	}
	return res
}

@(private = "file", require_results)
_mapper_targets_mention_tp :: proc(
	c: ^Checker,
	mapper_id: ct.Mapper_Id,
	target_tp: ct.Type_Id,
	depth: int,
	visited: ^_Type_Visit_Set,
	cutoff: ^bool = nil,
	root_this_tp: ct.Type_Id = ct.TYPE_NONE,
	root_obj: ct.Type_Id = ct.TYPE_NONE,
	depth_cutoff: ^bool = nil,
	outer_mapper: ct.Mapper_Id = ct.MAPPER_ID_NONE,
) -> bool {
	if mapper_id == ct.MAPPER_ID_NONE {
		return false
	}
	if depth >= 16 {
		if cutoff != nil {
			cutoff^ = true
		}
		if depth_cutoff != nil {
			depth_cutoff^ = true
		}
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
		return _type_mentions_target_tp(c, ct.Type_Id(m.b), target_tp, outer_mapper, depth + 1, visited, cutoff, root_this_tp, root_obj, depth_cutoff)
	case .Array:
		tgts := ct.store_type_list(&c.store, ct.Type_List_Id(m.b))
		n := len(tgts)
		for i in 0 ..< n {
			t := ct.store_type_list(&c.store, ct.Type_List_Id(m.b))[i]
			if _type_mentions_target_tp(c, t, target_tp, outer_mapper, depth + 1, visited, cutoff, root_this_tp, root_obj, depth_cutoff) {
				return true
			}
		}
		return false
	case .Merged:
		return _mapper_targets_mention_tp(c, ct.Mapper_Id(m.a), target_tp, depth + 1, visited, cutoff, root_this_tp, root_obj, depth_cutoff, outer_mapper) ||
			_mapper_targets_mention_tp(c, ct.Mapper_Id(m.b), target_tp, depth + 1, visited, cutoff, root_this_tp, root_obj, depth_cutoff, outer_mapper)
	case .Composite:
		m1, m2 := ct.Mapper_Id(m.a), ct.Mapper_Id(m.b)
		next_outer := m2
		if outer_mapper != ct.MAPPER_ID_NONE {
			next_outer, _ = ct.combine_mappers(&c.store, m2, outer_mapper)
		}
		return _mapper_targets_mention_tp(c, m1, target_tp, depth + 1, visited, cutoff, root_this_tp, root_obj, depth_cutoff, next_outer) ||
			_mapper_targets_mention_tp(c, m2, target_tp, depth + 1, visited, cutoff, root_this_tp, root_obj, depth_cutoff, outer_mapper)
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

// =============================================================================
// Generic Type-Alias Origin Table & Variance Measurement
// =============================================================================

@(private = "file")
ALIAS_ORIGIN_INIT_CAP :: u32(64)

@(private = "file", require_results)
_alias_origin_slot :: #force_inline proc "contextless" (tid: ct.Type_Id, mask: u32) -> u32 {
	h := u32(tid) * VARIANCE_FIB_HASH_32
	return (h ~ (h >> 16)) & mask
}

@(private = "package", require_results)
_alias_origin_get :: proc "contextless" (
	vc: ^Variance_Cache,
	tid: ct.Type_Id,
) -> (sym: binder.Symbol_Id, args: []ct.Type_Id, ok: bool) {
	if vc == nil || len(vc.alias_origins.entries) == 0 || tid < ct.TYPE_FIRST_DYNAMIC {
		return binder.SYMBOL_ID_NONE, nil, false
	}
	tbl := &vc.alias_origins
	mask := tbl.mask
	slot := _alias_origin_slot(tid, mask)
	for {
		e := &tbl.entries[slot]
		if e.type_id == ct.TYPE_NONE {
			return binder.SYMBOL_ID_NONE, nil, false
		}
		if e.type_id == tid {
			return e.sym, e.args, true
		}
		slot = (slot + 1) & mask
	}
}

@(private = "file", require_results)
_alias_origin_grow :: proc(tbl: ^Alias_Origin_Table, new_cap: u32) -> bool {
	new_entries, err := make([]Alias_Origin_Entry, int(new_cap), tbl.alloc)
	if err != nil {
		return false
	}
	new_mask := new_cap - 1
	for e in tbl.entries {
		if e.type_id == ct.TYPE_NONE {
			continue
		}
		slot := _alias_origin_slot(e.type_id, new_mask)
		for new_entries[slot].type_id != ct.TYPE_NONE {
			slot = (slot + 1) & new_mask
		}
		new_entries[slot] = e
	}
	if tbl.entries != nil {
		delete(tbl.entries, tbl.alloc)
	}
	tbl.entries = new_entries
	tbl.mask = new_mask
	return true
}

@(private = "package")
_record_alias_origin :: proc(
	c: ^Checker,
	res: ct.Type_Id,
	sym_id: binder.Symbol_Id,
	args: []ct.Type_Id,
) {
	if c == nil || res < ct.TYPE_FIRST_DYNAMIC || sym_id == binder.SYMBOL_ID_NONE || len(args) == 0 {
		return
	}
	if c.relater.probe_inst_limit > 0 {
		return
	}
	for a in args {
		if _is_variance_marker(a) {
			return
		}
	}
	// Only tag top-level/module/namespace generic aliases whose instantiation depends solely on `args`.
	can_sym := binder.get_canonical_symbol(c.pb, sym_id)
	sym := binder.get_symbol(c.pb, can_sym)
	if sym == nil || (.Type_Alias not_in sym.flags) {
		return
	}
	if sym.parent != binder.SYMBOL_ID_NONE {
		psym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, sym.parent))
		if psym == nil || (psym.flags & {.Value_Module, .Namespace_Module}) == {} {
			return
		}
	}
	h := ct.store_header(&c.store, res)
	if h == nil || h.symbol != binder.SYMBOL_ID_NONE || (.Reference in h.object_flags) {
		return
	}
	// Never tag structurally interned compound singletons (`.Tuple`, `.Union`, `.Intersection`),
	// which can alias unrelated types across files!
	#partial switch h.kind {
	case .Object, .Mapped, .Conditional:
	case:
		return
	}

	tbl := &c.variance_cache.alias_origins
	if len(tbl.entries) == 0 {
		if !_alias_origin_grow(tbl, ALIAS_ORIGIN_INIT_CAP) {
			return
		}
	} else if (u64(tbl.count) + 1) * 10 > u64(len(tbl.entries)) * 7 {
		if !_alias_origin_grow(tbl, u32(len(tbl.entries)) << 1) {
			return
		}
	}
	mask := tbl.mask
	slot := _alias_origin_slot(res, mask)
	for {
		e := &tbl.entries[slot]
		if e.type_id == res {
			return // First-writer wins: never overwrite existing origin.
		}
		if e.type_id == ct.TYPE_NONE {
			args_copy, err := make([]ct.Type_Id, len(args), arena.allocator(&c.arena))
			if err != nil {
				return
			}
			copy(args_copy, args)
			e^ = Alias_Origin_Entry{
				type_id = res,
				sym     = can_sym,
				args    = args_copy,
			}
			tbl.count += 1
			return
		}
		slot = (slot + 1) & mask
	}
}

// Measure (and cache) variance flags for type parameters of a generic `Type_Alias` symbol
// using explicit `in`/`out` annotations or the pure read-only structural variance walker
// on the uninstantiated alias body (zero marker probing, zero live `Relater_State` mutation).
@(private = "package", require_results)
_get_alias_type_param_variances_ex :: proc(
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

	// Never run nested inside another variance walk or probe.
	if len(c.variance_cache.stack) > 0 || c.relater.probe_inst_limit > 0 {
		return nil, false
	}

	sym := binder.get_symbol(c.pb, sym_id)
	if sym == nil || (.Type_Alias not_in sym.flags) {
		return nil, false
	}
	decl_node, decl_file := _find_type_alias_decl(c, sym)
	if decl_node == nil || decl_node.type_parameters == nil || len(decl_node.type_parameters.params) == 0 {
		return nil, false
	}

	body_t := get_declared_type_of_symbol(c, sym_id)
	if body_t == ct.TYPE_NONE || body_t == ct.TYPE_ERROR {
		return nil, false
	}

	tp_stack: [8]ct.Type_Id = ---
	tparams, tp_heap := _resolve_type_param_list_buf(c, decl_file, decl_node.type_parameters, tp_stack[:])
	if len(tparams) == 0 {
		return nil, false
	}
	defer if tp_heap {
		delete(tparams, c.heap_alloc)
	}

	n_params := len(tparams)
	all_mask := (u64(1) << uint(n_params)) - 1 if n_params < 64 else ~u64(0)
	req_mask := needed_mask & all_mask
	missing_mask := req_mask & ~existing_mask
	if missing_mask == 0 && len(existing_out) == n_params {
		return existing_out, any_explicit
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

	newly_measured: u64 = 0
	for tp, i in tparams {
		bit := u64(1) << uint(i) if i < 64 else u64(0)
		if i < 64 && (missing_mask & bit) == 0 {
			continue
		}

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

		save_rel := c.variance_cache.active_reliability
		save_cond_unm := c.variance_cache.active_unmeasurable_by_cond
		save_cycle_min := c.variance_cache.active_cycle_min_depth
		c.variance_cache.active_reliability = 0
		c.variance_cache.active_unmeasurable_by_cond = false
		c.variance_cache.active_cycle_min_depth = max(int)

		acc := _measure_alias_structural_variance_of_param(c, sym_id, body_t, tp, i)
		vf := _acc_to_variance_flags(acc)

		if (c.variance_cache.active_reliability & u8(ct.Relation_Result.Reports_Unmeasurable)) != 0 {
			vf += {.Unmeasurable}
		}
		if (c.variance_cache.active_reliability & u8(ct.Relation_Result.Reports_Unreliable)) != 0 {
			vf += {.Unreliable}
		}

		c.variance_cache.active_reliability = save_rel
		c.variance_cache.active_unmeasurable_by_cond = save_cond_unm
		c.variance_cache.active_cycle_min_depth = save_cycle_min

		out[i] = vf
		newly_measured |= bit
	}

	if newly_measured != 0 {
		final_mask := (existing_mask | newly_measured) if n_params <= 64 else ~u64(0)
		_variance_cache_put(&c.variance_cache, sym_id, out, final_mask, any_explicit)
	}
	return out, any_explicit
}

@(private = "file", require_results)
_measure_alias_structural_variance_of_param :: proc(
	c: ^Checker,
	root_sym: binder.Symbol_Id,
	body_t: ct.Type_Id,
	target_tp: ct.Type_Id,
	param_idx: int,
) -> _Struct_Var_Acc {
	if body_t == ct.TYPE_NONE || body_t == ct.TYPE_ERROR {
		return _Struct_Var_Acc{unmeasurable = true}
	}
	ctx: _Struct_Var_Ctx
	ctx.c = c
	ctx.root_sym = root_sym
	ctx.root_obj = ct.TYPE_NONE
	ctx.root_this_tp = ct.TYPE_NONE
	ctx.target_tp = target_tp
	ctx.param_idx = param_idx
	ctx.inst_start = c.instantiation_count
	ctx.acc.hit_cycle_min_depth = max(int)
	_var_visited_init(&ctx.visited, c.heap_alloc)
	defer _var_visited_destroy(&ctx.visited)

	_walk_type_for_variance(&ctx, body_t, .Covariant, 0)
	return ctx.acc
}
