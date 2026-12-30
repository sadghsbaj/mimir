#+vet explicit-allocators
// Structural object, tuple, and intersection relations, excess-property, weak-type, and brand checks.
package checker

import "core:strings"
import "mimir:arena"
import "mimir:str"
import binder "mimir_check:binder"
import ct "mimir_check:types"

// =============================================================================
// Object vs Object Structural & Coinductive Relation
// =============================================================================

@(private = "package", require_results)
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
					saved_var_maybe := len(c.relater.maybe_keys)
					saved_var_unreliable := c.relater.had_unreliable_cutoff
					c.relater.had_unreliable_cutoff = false
					_relater_push_pair(c, source, target)
					var_res, decided := _relate_same_target_via_variance(c, s_vargs, t_vargs, var_target, kind)
					_relater_pop_pair(c)
					if decided {
						branch_unreliable := c.relater.had_unreliable_cutoff
						was_maybe := var_res == .Maybe
						if was_maybe {
							c.relater.had_unreliable_cutoff = saved_var_unreliable || branch_unreliable
						} else {
							c.relater.had_unreliable_cutoff = false if is_root else saved_var_unreliable
						}
						unreliable := c.relater.had_unreliable_cutoff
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
					if len(c.relater.maybe_keys) > saved_var_maybe {
						resize(&c.relater.maybe_keys, saved_var_maybe)
					}
					c.relater.had_unreliable_cutoff = saved_var_unreliable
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

	// Push active coinductive pair onto stack (scoping `had_unreliable_cutoff` per branch
	// so proven definite `.True`/`.False` relations still cache without leaking sibling cutoffs).
	is_root := _is_relater_root(&c.relater)
	saved_unreliable := c.relater.had_unreliable_cutoff
	c.relater.had_unreliable_cutoff = false
	_relater_push_pair(c, source, target)
	defer _relater_pop_pair(c)

	result := _relate_object_members(c, source, target, kind, check_excess, s_owner, s_lazy, t_owner, t_lazy, source_is_primitive)

	// For Identity, require symmetry in member count/direction.
	if kind == .Identity && result != .False {
		rev := _relate_object_members(c, target, source, .Identity, false, t_owner, t_lazy, s_owner, s_lazy, false)
		result = ct.ternary_and(result, rev)
	}
	branch_unreliable := c.relater.had_unreliable_cutoff

	// Record / promote in 8-byte bit-packed relation cache (never cache while any object
	// is mid-resolution, or if depth/budget limits fired during this relation check).
	if result == .Maybe {
		c.relater.had_unreliable_cutoff = saved_unreliable || branch_unreliable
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
	} else {
		c.relater.had_unreliable_cutoff = saved_unreliable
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
			// Match `tsgo` `relater.go:4615-4620`: `valueType == any` grants implicit indexability
			// ONLY when target has a string index signature (`Record<string, any>`), NEVER for
			// numeric-only `ArrayLike<any>` (`functionAssignabilityWithArrayLike01.ts`).
			target_has_str_idx := t_idx.key_type == ct.TYPE_STRING
			if !target_has_str_idx && t_idx.value_type == ct.TYPE_ANY {
				_, target_has_str_idx = _find_index_value_type(&c.store, ct.store_object(&c.store, t_owner), ct.TYPE_STRING)
			}
			is_implicit_indexable := !source_is_primitive && (((!has_sigs) && ((.Anonymous in s_obj_flags) || (.Object_Literal in s_obj_flags))) || (t_idx.value_type == ct.TYPE_ANY && target_has_str_idx && kind != .Strict_Subtype))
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
				// Match `tsgo` `relater.go:4681-4689` (`membersRelatedToIndexInfo`):
				// for an optional property against a non-`number` index signature (without `exactOptionalPropertyTypes`),
				// strip `undefined` unless the declared property type itself is `undefined`!
				if (.Optional in sp_info.flags) && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
					if t_idx.key_type == ct.TYPE_NUMBER {
						prop_val_t, _ = ct.make_union2(&c.store, prop_val_t, ct.TYPE_UNDEFINED)
					} else if prop_val_t != ct.TYPE_UNDEFINED {
						stripped := _strip_undefined(c, prop_val_t)
						if stripped != ct.TYPE_NEVER {
							prop_val_t = stripped
						}
					}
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
// Tuple & Intersection Source Relations
// =============================================================================

@(private = "package", require_results)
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
		n_elems := len(st.elem_types)
		for i in 0 ..< n_elems {
			st_now := ct.store_tuple(&c.store, source)
			tt_now := ct.store_tuple(&c.store, target)
			if st_now.elem_flags[i] != tt_now.elem_flags[i] {
				return .False
			}
			se := st_now.elem_types[i]
			te := tt_now.elem_types[i]
			if (.Optional in st_now.elem_flags[i]) && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
				se, _ = ct.make_union2(&c.store, se, ct.TYPE_UNDEFINED)
				te, _ = ct.make_union2(&c.store, te, ct.TYPE_UNDEFINED)
			}
			if _relate_types(c, se, te, .Identity, false) == .False {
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

@(private = "package", require_results)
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

@(private = "package")
_Tuple_Union_Visit :: struct {
	ids:    [16]ct.Type_Id,
	len:    int,
	visits: int,
}

@(private = "file", require_results)
_extract_variadic_elem_type :: proc(
	c: ^Checker,
	ty: ct.Type_Id,
	depth: int = 0,
	visited: ^_Tuple_Union_Visit = nil,
) -> (ct.Type_Id, bool) {
	if ty == ct.TYPE_NONE || c.eval_depth >= MAX_EVAL_DEPTH {
		return ct.TYPE_NONE, false
	}
	if visited != nil {
		for i in 0 ..< visited.len {
			if visited.ids[i] == ty {
				return ct.TYPE_NEVER, true
			}
		}
	}
	if depth >= 8 {
		return ct.TYPE_NONE, false
	}
	local_visited: _Tuple_Union_Visit
	v := visited
	if v == nil {
		v = &local_visited
	}
	if arr_el, _, is_arr := get_array_element_type(c, ty); is_arr {
		return arr_el, true
	}
	k := ct.store_kind(&c.store, ty)
	if k == .Tuple {
		c.eval_depth += 1
		defer c.eval_depth -= 1
		return _tuple_element_union(c, ty, depth, v), true
	}
	if k == .Union {
		u := ct.store_union(&c.store, ty)
		if u == nil || len(u.types) == 0 {
			return ct.TYPE_NONE, false
		}
		if v.len >= len(v.ids) || v.visits >= 64 {
			return ct.TYPE_NEVER, true
		}
		prev_len := v.len
		v.ids[prev_len] = ty
		v.len = prev_len + 1
		v.visits += 1
		defer v.len = prev_len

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
			el, ok := _extract_variadic_elem_type(c, m, depth + 1, v)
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
			if el, ok := _extract_variadic_elem_type(c, m, depth + 1, v); ok {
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

@(private = "package", require_results)
_unwrap_tuple_rest_elem :: proc(
	c: ^Checker,
	et: ct.Type_Id,
	ef: ct.Tuple_Elem_Flags,
	unwrap_tparam: bool,
	depth: int = 0,
	visited: ^_Tuple_Union_Visit = nil,
) -> ct.Type_Id {
	if .Variadic in ef {
		if el, ok := _extract_variadic_elem_type(c, et, depth, visited); ok {
			return el
		}
		if unwrap_tparam {
			if con := get_base_constraint_type(c, et); con != ct.TYPE_NONE && con != et {
				if el, ok := _extract_variadic_elem_type(c, con, depth, visited); ok {
					return el
				}
			}
		}
	}
	return et
}

@(private = "package", require_results)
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
_tuple_element_union :: proc(
	c: ^Checker,
	tuple_id: ct.Type_Id,
	depth: int = 0,
	visited: ^_Tuple_Union_Visit = nil,
) -> ct.Type_Id {
	if depth >= 8 || tuple_id == ct.TYPE_NONE {
		return ct.TYPE_NEVER
	}
	local_visited: _Tuple_Union_Visit
	v := visited
	if v == nil {
		v = &local_visited
	} else {
		if v.visits >= 64 || v.len >= len(v.ids) {
			return ct.TYPE_NEVER
		}
		for i in 0 ..< v.len {
			if v.ids[i] == tuple_id {
				return ct.TYPE_NEVER
			}
		}
	}
	tup := ct.store_tuple(&c.store, tuple_id)
	if tup == nil || len(tup.elem_types) == 0 {
		return ct.TYPE_NEVER
	}
	prev_len := v.len
	v.ids[prev_len] = tuple_id
	v.len = prev_len + 1
	v.visits += 1
	defer v.len = prev_len

	// Copy arena-backed slice headers before calling helpers that may grow `c.store.tuples`.
	elem_types := tup.elem_types
	elem_flags := tup.elem_flags
	e_stack: [16]ct.Type_Id = ---
	elems, e_heap := _stack_or_heap_alloc(ct.Type_Id, e_stack[:], len(elem_types), c.heap_alloc)
	if len(elems) != len(elem_types) {
		return ct.TYPE_ANY
	}
	defer if e_heap {
		delete(elems, c.heap_alloc)
	}
	for et, i in elem_types {
		ef := elem_flags[i]
		t := et
		if .Variadic in ef {
			t = _unwrap_tuple_rest_elem(c, t, ef, true, depth + 1, v)
		} else if .Optional in ef && c.opts.strict_null_checks {
			t, _ = ct.make_union2(&c.store, t, ct.TYPE_UNDEFINED)
		}
		elems[i] = t
	}
	u, _ := ct.make_union(&c.store, elems)
	return u
}

@(private = "package", require_results)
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

@(private = "package", require_results)
_relate_intersection_source_to_object :: proc(
	c: ^Checker,
	source: ct.Type_Id,
	members: []ct.Type_Id,
	target: ct.Type_Id,
	kind: Relation_Kind,
	in_target_intersection: bool = false,
) -> ct.Ternary {
	ensure_object_members_resolved(c, target)
	tobj := ct.store_object(&c.store, target)
	if tobj == nil {
		return .False
	}
	if len(ct.object_props(&c.store, tobj)) == 0 && len(ct.object_call_sigs(&c.store, tobj)) == 0 &&
		len(ct.object_construct_sigs(&c.store, tobj)) == 0 && len(ct.object_index_infos(&c.store, tobj)) == 0 {
		// Under `strictNullChecks`, if we reached `_relate_intersection_source_to_object` for an
		// empty object `{}` target, NO single constituent passed `m <: {}` (e.g. `U & null`,
		// `U & undefined`, or `U & V` with unconstrained type parameters). Do NOT blindly return `.True`!
		if c.opts.strict_null_checks && kind != .Comparable {
			return .False
		}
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

	// Weak-type detection for intersection sources against weak object targets (e.g.
	// `StepActorLogic = Omit<ActorLogic, 'transition'> & { id?: string; transition: ... }`
	// against `SendableEventCarrier = { readonly '~sendableEvent'?: E }`):
	// if no opaque/generic constituent exists, at least one constituent has non-exempt
	// properties, and NO constituent shares a common property with `tobj`, reject!
	if !in_target_intersection && kind != .Comparable && kind != .Identity &&
		_is_weak_object_type(&c.store, ct.store_object(&c.store, target)) {
		has_any_non_exempt := false
		has_common := false
		has_opaque_member := false
		for m_raw in m_copy {
			m := m_raw
			if ct.store_kind(&c.store, m) == .Mapped {
				if resolved := resolve_mapped_type(c, m); resolved != m && resolved != ct.TYPE_NONE {
					m = resolved
				} else {
					has_opaque_member = true
					break
				}
			}
			mk := ct.store_kind(&c.store, m)
			if mk == .Type_Parameter || mk == .Conditional || mk == .Indexed_Access || mk == .Substitution {
				has_opaque_member = true
				break
			}
			if mk != .Object {
				continue
			}
			m_owner, _ := _obj_shape_owner(c, m)
			mobj := ct.store_object(&c.store, m_owner)
			tobj_now := ct.store_object(&c.store, target)
			if mobj == nil || tobj_now == nil {
				continue
			}
			if _has_non_exempt_props_for_weak_check(c, m, mobj) {
				has_any_non_exempt = true
			}
			if _has_common_properties(&c.store, mobj, tobj_now) ||
				(is_global_this_type(c, m) && _global_this_has_common_property(c, tobj_now)) {
				has_common = true
				break
			}
		}
		if !has_opaque_member && has_any_non_exempt && !has_common {
			if c.relater.report_errors {
				c.relater.mismatch = Mismatch_Info{
					has_mismatch = true,
					source       = source,
					target       = target,
					weak_type    = true,
				}
			}
			if is_root {
				clear(&c.relater.maybe_keys)
				c.relater.had_unreliable_cutoff = false
			}
			return .False
		}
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

	// Check target index signatures against the intersection constituents & merged properties:
	// Either (a) at least one constituent has an explicit compatible index signature for `t_idx`,
	// OR (b) target has string index signature with value `any` (and no primitive constituent),
	// OR (c) ALL constituents are implicitly indexable (anonymous/object-literal/mapped without
	//        call/construct signatures, no interfaces/classes/primitives) AND every merged property
	//        matching `t_idx.key_type` satisfies `t_idx.value_type`!
	t_idx_count := len(ct.object_index_infos(&c.store, ct.store_object(&c.store, target)))
	if t_idx_count > 0 {
		target_has_str_idx := false
		for ti in 0 ..< t_idx_count {
			if ct.object_index_infos(&c.store, ct.store_object(&c.store, target))[ti].key_type == ct.TYPE_STRING {
				target_has_str_idx = true
				break
			}
		}

		all_implicit_indexable := true
		any_primitive := false
		has_non_prim_tp := false
		has_anon_str_idx := false
		for m_raw in m_copy {
			m := m_raw
			mf := ct.store_flags(&c.store, m)
			if (mf & ct.TYPE_FLAGS_PRIMITIVE) != {} {
				any_primitive = true
				all_implicit_indexable = false
				break
			}
			mk := ct.store_kind(&c.store, m)
			if mk == .Mapped {
				if resolved := resolve_mapped_type(c, m); resolved != m && resolved != ct.TYPE_NONE {
					m = resolved
					mk = ct.store_kind(&c.store, m)
				} else {
					// Deferred mapped types are implicitly indexable (verified below via `_relate_deferred_mapped_to_object_index`).
					continue
				}
			}
			if mk == .Type_Parameter {
				// Pool P15c: `T extends object` has base constraint `object` (`.Non_Primitive`), which
				// disappears in `object & { [x: string]: ... }` -> transparent for implicit indexability
				// when the intersection also has an implicitly-indexable anonymous string-indexed object.
				base_m := get_base_constraint_type(c, m)
				if base_m != ct.TYPE_NONE && (.Non_Primitive in ct.store_flags(&c.store, base_m)) {
					has_non_prim_tp = true
					continue
				}
				all_implicit_indexable = false
				continue
			}
			if .Non_Primitive in mf {
				has_non_prim_tp = true
				continue
			}
			if mk != .Object {
				all_implicit_indexable = false
				continue
			}
			m_owner, _ := _obj_shape_owner(c, m)
			mobj := ct.store_object(&c.store, m_owner)
			mflags := ct.store_object_flags(&c.store, m)
			if mobj == nil {
				all_implicit_indexable = false
				continue
			}
			m_has_sigs := len(ct.object_call_sigs(&c.store, mobj)) > 0 || len(ct.object_construct_sigs(&c.store, mobj)) > 0
			m_implicit := !m_has_sigs && ((.Anonymous in mflags) || (.Object_Literal in mflags))
			if !m_implicit {
				all_implicit_indexable = false
			} else if _, has_str := _find_index_value_type(&c.store, mobj, ct.TYPE_STRING); has_str {
				has_anon_str_idx = true
			}
		}
		if has_non_prim_tp && !has_anon_str_idx {
			all_implicit_indexable = false
		}

		for i in 0 ..< t_idx_count {
			t_idx := ct.object_index_infos(&c.store, ct.store_object(&c.store, target))[i]

			// (a) Explicit compatible index signature on at least one constituent.
			explicit_res := ct.Ternary.False
			has_explicit := false
			for m in m_copy {
				if s_val, found_idx := _find_constituent_explicit_index_value(c, m, t_idx.key_type, 0); found_idx {
					r := _relate_types(c, s_val, t_idx.value_type, kind, false)
					if r != .False {
						has_explicit = true
						explicit_res = ct.ternary_or(explicit_res, r)
						if explicit_res == .True {
							break
						}
					}
				}
			}
			if has_explicit {
				result = ct.ternary_and(result, explicit_res)
				continue
			}

			// (b) Permissive `{ [k: string]: any }` target accepts non-primitive intersections (except Strict_Subtype).
			if !any_primitive && t_idx.value_type == ct.TYPE_ANY && target_has_str_idx && kind != .Strict_Subtype {
				continue
			}

			// (c) Implicit indexability requires ALL constituents to be implicitly indexable.
			if !all_implicit_indexable {
				return .False
			}

			// Check any deferred `.Mapped` constituent against `target` index signature.
			// Pool X-4: when `m` has `optional_mod == .Add` and `t_idx.key_type != number`, if
			// another constituent `m2` is a non-optional `.Mapped` covering the same or superset
			// key constraint (`V & (V | undefined) == V`), strip `optional_mod == .Add`'s `| undefined`!
			for m, m_idx in m_copy {
				if ct.store_kind(&c.store, m) == .Mapped {
					resolved := resolve_mapped_type(c, m)
					if resolved == m || resolved == ct.TYPE_NONE {
						strip_opt := false
						if t_idx.key_type != ct.TYPE_NUMBER {
							if mmd := ct.store_mapped(&c.store, m); mmd != nil && mmd.optional_mod == .Add && mmd.name_type == ct.TYPE_NONE {
								m_con := instantiate_type(c, mmd.constraint_type, mmd.mapper)
								if m_con != ct.TYPE_NONE {
									for m2, m2_idx in m_copy {
										if m2_idx == m_idx || ct.store_kind(&c.store, m2) != .Mapped {
											continue
										}
										m2_res := resolve_mapped_type(c, m2)
										if m2_res != m2 && m2_res != ct.TYPE_NONE {
											continue
										}
										if m2md := ct.store_mapped(&c.store, m2); m2md != nil && m2md.optional_mod != .Add && m2md.name_type == ct.TYPE_NONE {
											m2_con := instantiate_type(c, m2md.constraint_type, m2md.mapper)
											if m2_con != ct.TYPE_NONE &&
												(m_con == m2_con || _relate_types(c, m_con, m2_con, .Assignable, false) != .False) {
												strip_opt = true
												break
											}
										}
									}
								}
							}
						}
						mr := _relate_deferred_mapped_to_object_index(c, m, target, kind, strip_add_optional = strip_opt)
						if mr == .False {
							return .False
						}
						result = ct.ternary_and(result, mr)
					}
				}
			}

			if t_idx.value_type == ct.TYPE_ANY && kind != .Identity {
				continue
			}

			// Check every merged property across all object constituents matching `t_idx.key_type`.
			t_idx_flags := ct.store_flags(&c.store, t_idx.key_type)
			seen_stack: [32]str.Atom = ---
			seen_len := 0
			seen_heap: [dynamic]str.Atom
			seen_use_heap := false
			defer if seen_use_heap {
				delete(seen_heap)
			}

			for m_raw in m_copy {
				m := m_raw
				if ct.store_kind(&c.store, m) == .Mapped {
					if resolved := resolve_mapped_type(c, m); resolved != m && resolved != ct.TYPE_NONE {
						m = resolved
					}
				}
				if ct.store_kind(&c.store, m) != .Object {
					continue
				}
				m_owner, _ := _obj_shape_owner(c, m)
				mobj := ct.store_object(&c.store, m_owner)
				if mobj == nil {
					continue
				}
				m_prop_count := len(ct.object_props(&c.store, mobj))
				for pi in 0 ..< m_prop_count {
					if _relater_should_abort(c) {
						c.relater.had_unreliable_cutoff = true
						return .Maybe
					}
					mp := ct.object_props(&c.store, ct.store_object(&c.store, m_owner))[pi]
					already_seen := false
					seen_slice := seen_heap[:] if seen_use_heap else seen_stack[:seen_len]
					for sa in seen_slice {
						if sa == mp.name {
							already_seen = true
							break
						}
					}
					if already_seen {
						continue
					}
					if !seen_use_heap {
						if seen_len < len(seen_stack) {
							seen_stack[seen_len] = mp.name
							seen_len += 1
						} else {
							seen_heap, _ = make([dynamic]str.Atom, 0, 64, c.heap_alloc)
							for si in 0 ..< seen_len {
								_, _ = append(&seen_heap, seen_stack[si])
							}
							_, _ = append(&seen_heap, mp.name)
							seen_use_heap = true
						}
					} else {
						_, _ = append(&seen_heap, mp.name)
					}

					prop_str := atom_str(c, mp.name)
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

					sp_info, found := get_property_of_type(c, source, mp.name)
					if !found {
						continue
					}
					prop_val_t := sp_info.type_id
					if (.Optional in sp_info.flags) && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
						if t_idx.key_type == ct.TYPE_NUMBER {
							prop_val_t, _ = ct.make_union2(&c.store, prop_val_t, ct.TYPE_UNDEFINED)
						} else if prop_val_t != ct.TYPE_UNDEFINED {
							stripped := _strip_undefined(c, prop_val_t)
							if stripped != ct.TYPE_NEVER {
								prop_val_t = stripped
							}
						}
					}
					r := _relate_types(c, prop_val_t, t_idx.value_type, kind, false)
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
	}

	return result
}

@(private = "package", require_results)
_find_constituent_explicit_index_value :: proc(
	c: ^Checker,
	m_in: ct.Type_Id,
	key_type: ct.Type_Id,
	depth: int = 0,
) -> (ct.Type_Id, bool) {
	if depth >= 4 || m_in == ct.TYPE_NONE {
		return ct.TYPE_NONE, false
	}
	m := m_in
	mk := ct.store_kind(&c.store, m)
	if mk == .Mapped {
		if resolved := resolve_mapped_type(c, m); resolved != m && resolved != ct.TYPE_NONE {
			return _find_constituent_explicit_index_value(c, resolved, key_type, depth + 1)
		}
		return ct.TYPE_NONE, false
	}
	if mk == .Type_Parameter || mk == .Substitution || mk == .Conditional {
		con := get_base_constraint_type(c, m)
		if con != ct.TYPE_NONE && con != m && con != ct.TYPE_UNKNOWN && con != ct.TYPE_ANY && con != ct.TYPE_ERROR {
			return _find_constituent_explicit_index_value(c, con, key_type, depth + 1)
		}
		return ct.TYPE_NONE, false
	}
	if mk == .Tuple {
		if key_type == ct.TYPE_NUMBER {
			return _tuple_element_union(c, m), true
		}
		return ct.TYPE_NONE, false
	}
	if (ct.store_flags(&c.store, m) & ct.TYPE_FLAGS_STRING_LIKE) != {} {
		if key_type == ct.TYPE_NUMBER {
			return ct.TYPE_STRING, true
		}
		return ct.TYPE_NONE, false
	}
	if mk != .Object {
		return ct.TYPE_NONE, false
	}
	m_owner, m_lazy := _obj_shape_owner(c, m)
	mobj := ct.store_object(&c.store, m_owner)
	if mobj == nil {
		return ct.TYPE_NONE, false
	}
	m_idxs := ct.object_index_infos(&c.store, mobj)
	if len(m_idxs) == 0 {
		return ct.TYPE_NONE, false
	}
	m_ref_mapper := _build_base_ref_mapper(c, m, m_owner) if m_lazy else ct.MAPPER_ID_NONE
	fallback_str := ct.TYPE_NONE
	has_fallback_str := false
	for j in 0 ..< len(m_idxs) {
		ii := ct.object_index_infos(&c.store, ct.store_object(&c.store, m_owner))[j]
		if m_lazy && m_ref_mapper != ct.MAPPER_ID_NONE {
			ii.key_type = instantiate_type(c, ii.key_type, m_ref_mapper)
			ii.value_type = instantiate_type(c, ii.value_type, m_ref_mapper)
		}
		if ii.key_type == key_type {
			return ii.value_type, true
		}
		if !has_fallback_str && ii.key_type == ct.TYPE_STRING &&
			(key_type == ct.TYPE_NUMBER || ct.store_kind(&c.store, key_type) == .Template_Literal) {
			fallback_str = ii.value_type
			has_fallback_str = true
		}
	}
	if has_fallback_str {
		return fallback_str, true
	}
	return ct.TYPE_NONE, false
}

// Return true iff constituent `m` has an explicit compatible index signature for EVERY index info
// on `target` (used to guard the intersection single-member shortcut in `relater.odin`).
@(private = "package", require_results)
_constituent_has_explicit_index_sigs_for_target :: proc(
	c: ^Checker,
	m: ct.Type_Id,
	target: ct.Type_Id,
	kind: Relation_Kind,
) -> bool {
	t_owner, t_lazy := _obj_shape_owner(c, target)
	tobj := ct.store_object(&c.store, t_owner)
	if tobj == nil {
		return false
	}
	t_idx_count := len(ct.object_index_infos(&c.store, tobj))
	if t_idx_count == 0 {
		return true
	}
	t_ref_mapper := _build_base_ref_mapper(c, target, t_owner) if t_lazy else ct.MAPPER_ID_NONE
	for i in 0 ..< t_idx_count {
		t_idx := ct.object_index_infos(&c.store, ct.store_object(&c.store, t_owner))[i]
		if t_lazy && t_ref_mapper != ct.MAPPER_ID_NONE {
			t_idx.key_type = instantiate_type(c, t_idx.key_type, t_ref_mapper)
			t_idx.value_type = instantiate_type(c, t_idx.value_type, t_ref_mapper)
		}
		s_val, ok := _find_constituent_explicit_index_value(c, m, t_idx.key_type, 0)
		if !ok {
			return false
		}
		if _relate_types(c, s_val, t_idx.value_type, kind, false) == .False {
			return false
		}
	}
	return true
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
	// Empty object target `{}` (or global `Object`) accepts anything EXCEPT fresh JSX attributes (matches TS/tsgo).
	if !is_jsx_attrs && ((len(ct.object_props(&c.store, tobj)) == 0 && len(ct.object_call_sigs(&c.store, tobj)) == 0 &&
		len(ct.object_construct_sigs(&c.store, tobj)) == 0 && len(t_idxs) == 0) || _is_global_object_type(c, target)) {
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
			if !is_jsx_attrs && ((len(ct.object_props(&c.store, tobj)) == 0 && len(ct.object_call_sigs(&c.store, tobj)) == 0 &&
				len(ct.object_construct_sigs(&c.store, tobj)) == 0 && len(ct.object_index_infos(&c.store, tobj)) == 0) || _is_global_object_type(c, tm)) {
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
	case .Conditional:
		t_br := get_conditional_true_type(c, tm)
		if t_br != ct.TYPE_NONE && t_br != tm && _target_member_has_prop(c, t_br, prop_name, depth + 1) {
			return true
		}
		f_br := get_conditional_false_type(c, tm)
		if f_br != ct.TYPE_NONE && f_br != tm && _target_member_has_prop(c, f_br, prop_name, depth + 1) {
			return true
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
@(private = "package", require_results)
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

@(private = "package", require_results)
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

@(private = "package", require_results)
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

@(private = "package", require_results)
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

@(private = "package", require_results)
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
@(private = "package", require_results)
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

@(private = "package", require_results)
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

@(private = "package", require_results)
_fmt_arena_pair :: proc(c: ^Checker, prefix, value: string) -> string {
	b, err := strings.builder_make(0, len(prefix) + len(value), arena.allocator(&c.arena))
	if err != nil {
		return prefix
	}
	strings.write_string(&b, prefix)
	strings.write_string(&b, value)
	return strings.to_string(b)
}
