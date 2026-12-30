#+vet explicit-allocators
// Well-known types, property/index lookup, fresh type widening, polymorphic `this`, and globalThis helpers.
package checker

import "core:strconv"
import "mimir:ast"
import "mimir:str"
import binder "mimir_check:binder"
import ct "mimir_check:types"

// =============================================================================
// Well-Known Types (Array, Promise, Apparent Types, Property Lookup)
// =============================================================================

@(require_results)
make_array_type :: proc(c: ^Checker, elem: ct.Type_Id, is_readonly: bool) -> ct.Type_Id {
	_ensure_globals_cached(c)
	target_sym := c.global_readonly_array_sym if is_readonly else c.global_array_sym
	target_type := ct.TYPE_NONE
	if target_sym != binder.SYMBOL_ID_NONE {
		target_type = get_declared_type_of_symbol(c, target_sym)
	} else {
		// Synthetic fallback for `noLib` mode so `T[]` / `readonly T[]` still work cleanly!
		target_type = _get_or_create_fallback_array_target(c, is_readonly)
	}
	args := [1]ct.Type_Id{elem}
	ref, _ := ct.make_type_reference(&c.store, target_type, args[:])
	return ref
}

@(private = "package", require_results)
_get_or_create_fallback_array_target :: proc(c: ^Checker, is_readonly: bool) -> ct.Type_Id {
	if is_readonly && c.fallback_readonly_array_target != ct.TYPE_NONE {
		return c.fallback_readonly_array_target
	}
	if !is_readonly && c.fallback_array_target != ct.TYPE_NONE {
		return c.fallback_array_target
	}
	name := c.atom_readonly_array if is_readonly else c.atom_array
	tp, _ := ct.make_type_param(&c.store, binder.SYMBOL_ID_NONE, intern_str(c, "T"))
	obj_id, _ := ct.make_object_type(&c.store, {.Interface, .Is_Generic_Object_Type, .Members_Resolved, .Base_Types_Resolved}, binder.SYMBOL_ID_NONE, name)
	tps := [1]ct.Type_Id{tp}
	_ = ct.object_set_type_params(&c.store, obj_id, tps[:])
	props := [1]ct.Prop_Info{{
		name    = c.atom_length,
		type_id = ct.TYPE_NUMBER,
		flags   = {.Readonly} if is_readonly else {},
	}}
	idxs := [1]ct.Index_Info{{
		key_type    = ct.TYPE_NUMBER,
		value_type  = tp,
		is_readonly = is_readonly,
	}}
	_ = ct.object_freeze_members(&c.store, obj_id, props[:], nil, nil, idxs[:], nil)
	if is_readonly {
		c.fallback_readonly_array_target = obj_id
	} else {
		c.fallback_array_target = obj_id
	}
	return obj_id
}

@(require_results)
get_array_element_type :: proc(c: ^Checker, type_id: ct.Type_Id) -> (elem: ct.Type_Id, is_readonly: bool, ok: bool) {
	h := ct.store_header(&c.store, type_id)
	if h == nil || h.kind != .Object || (.Reference not_in h.object_flags) {
		return ct.TYPE_NONE, false, false
	}
	obj := ct.store_object(&c.store, type_id)
	targs := ct.object_type_args(&c.store, obj)
	if obj == nil || len(targs) != 1 {
		return ct.TYPE_NONE, false, false
	}
	_ensure_globals_cached(c)
	if (c.global_array_sym != binder.SYMBOL_ID_NONE && h.symbol == c.global_array_sym) ||
		(c.fallback_array_target != ct.TYPE_NONE && obj.target == c.fallback_array_target) {
		return targs[0], false, true
	}
	if (c.global_readonly_array_sym != binder.SYMBOL_ID_NONE && h.symbol == c.global_readonly_array_sym) ||
		(c.fallback_readonly_array_target != ct.TYPE_NONE && obj.target == c.fallback_readonly_array_target) {
		return targs[0], true, true
	}
	return ct.TYPE_NONE, false, false
}

@(require_results)
make_promise_type :: proc(c: ^Checker, inner: ct.Type_Id) -> ct.Type_Id {
	_ensure_globals_cached(c)
	if c.global_promise_sym == binder.SYMBOL_ID_NONE {
		return inner
	}
	target := get_declared_type_of_symbol(c, c.global_promise_sym)
	args := [1]ct.Type_Id{inner}
	ref, _ := ct.make_type_reference(&c.store, target, args[:])
	return ref
}

// Unwrap `Promise<T>` / `PromiseLike<T>` recursively (for `await` and `async` return checks).
@(require_results)
unwrap_awaited_type :: proc(c: ^Checker, type_id: ct.Type_Id, depth: int = 0) -> ct.Type_Id {
	if type_id == ct.TYPE_NONE || type_id == ct.TYPE_ANY || type_id == ct.TYPE_ERROR || depth >= 16 {
		return type_id
	}
	h := ct.store_header(&c.store, type_id)
	if h == nil {
		return type_id
	}
	if h.kind == .Union {
		u := ct.store_union(&c.store, type_id)
		if u == nil || len(u.types) == 0 {
			return type_id
		}
		parts_stack: [16]ct.Type_Id = ---
		parts, parts_heap := _stack_or_heap_copy(u.types, parts_stack[:], c.heap_alloc)
		defer if parts_heap {
			delete(parts, c.heap_alloc)
		}
		for m, i in parts {
			parts[i] = unwrap_awaited_type(c, m, depth + 1)
		}
		res, _ := ct.make_union(&c.store, parts)
		return res
	}
	if h.kind == .Object || h.kind == .Intersection {
		_ensure_globals_cached(c)
		if h.kind == .Object {
			obj := ct.store_object(&c.store, type_id)
			obj_targs := ct.object_type_args(&c.store, obj)
			if obj != nil && (.Reference in h.object_flags) && len(obj_targs) == 1 {
				if (c.global_promise_sym != binder.SYMBOL_ID_NONE && h.symbol == c.global_promise_sym) ||
					(c.global_promise_like_sym != binder.SYMBOL_ID_NONE && h.symbol == c.global_promise_like_sym) {
					return unwrap_awaited_type(c, obj_targs[0], depth + 1)
				}
			}
		}
		// Structural thenable fallback: `{ then(onfulfilled: (value: V) => any): any }`
		// (also covers `interface Sub<V> extends Promise<V>` and `Promise<V> & Extra`, where
		// `then` and its callback parameter are lazy instantiated anonymous objects).
		if prop, ok := get_property_of_type(c, type_id, c.atom_then); ok {
			if ct.store_kind(&c.store, prop.type_id) == .Object {
				ensure_object_members_resolved(c, prop.type_id)
			}
			if then_obj := ct.store_object(&c.store, prop.type_id); then_obj != nil {
				then_calls := ct.object_call_sigs(&c.store, then_obj)
				if len(then_calls) > 0 {
					if sig := ct.store_signature(&c.store, then_calls[0]); sig != nil && len(sig.params) > 0 {
						cb_t, _ := ct.get_non_nullable_type(&c.store, sig.params[0].type_id)
						if ct.store_kind(&c.store, cb_t) == .Object {
							ensure_object_members_resolved(c, cb_t)
						}
						if cb_obj := ct.store_object(&c.store, cb_t); cb_obj != nil {
							cb_calls := ct.object_call_sigs(&c.store, cb_obj)
							if len(cb_calls) > 0 {
								if cb_sig := ct.store_signature(&c.store, cb_calls[0]); cb_sig != nil && len(cb_sig.params) > 0 {
									return unwrap_awaited_type(c, cb_sig.params[0].type_id, depth + 1)
								}
							}
						}
					}
				}
			}
		}
	}
	return type_id
}

// Resolve the apparent base constraint of a deferred `.Conditional` type for property/index
// lookup, following TS/tsgo's `getApparentType` / `getConstraintOfConditionalType` rules.
@(private = "package", require_results)
_get_conditional_apparent_constraint :: proc(c: ^Checker, type_id: ct.Type_Id) -> ct.Type_Id {
	if type_id == ct.TYPE_NONE || c.eval_depth >= MAX_EVAL_DEPTH {
		return ct.TYPE_NONE
	}
	c.eval_depth += 1
	defer c.eval_depth -= 1

	bc := get_conditional_base_constraint(c, type_id)
	if bc != ct.TYPE_NONE && bc != type_id && bc != ct.TYPE_UNKNOWN && bc != ct.TYPE_NEVER && bc != ct.TYPE_ERROR && bc != ct.TYPE_ANY {
		return bc
	}

	// When the memoized base constraint collapsed to `any` (e.g. `InstanceType<T>` /
	// `ReturnType<F>` whose false branch is `any`, or `T extends X ? Obj : any`),
	// try distributive constraint substitution first and then 1-step `any`-branch elision,
	// caching any concrete result in `c.cond_base_constraint_memo` so repeated lookups are O(1).
	if bc == ct.TYPE_ANY {
		if cd := ct.store_conditional(&c.store, type_id); cd != nil {
			resolved := ct.TYPE_NONE
			if cd.is_distributive && len(cd.infer_params) > 0 {
				dist_c := get_constraint_of_distributive_conditional_type(c, type_id)
				if dist_c != ct.TYPE_NONE && dist_c != type_id && dist_c != ct.TYPE_UNKNOWN && dist_c != ct.TYPE_NEVER && dist_c != ct.TYPE_ERROR && dist_c != ct.TYPE_ANY {
					resolved = dist_c
				}
			}
			if resolved == ct.TYPE_NONE {
				f_t := get_conditional_false_type(c, type_id)
				t_t := get_conditional_true_type(c, type_id)
				if f_t == ct.TYPE_ANY && t_t != ct.TYPE_ANY && t_t != ct.TYPE_NONE && t_t != ct.TYPE_UNKNOWN && t_t != ct.TYPE_NEVER && t_t != ct.TYPE_ERROR && t_t != type_id {
					resolved = t_t
				} else if t_t == ct.TYPE_ANY && f_t != ct.TYPE_ANY && f_t != ct.TYPE_NONE && f_t != ct.TYPE_UNKNOWN && f_t != ct.TYPE_NEVER && f_t != ct.TYPE_ERROR && f_t != type_id {
					resolved = f_t
				}
			}
			if resolved != ct.TYPE_NONE {
				return resolved
			}
		}
	}
	return ct.TYPE_NONE
}

// Map primitive / type-parameter / conditional / tuple types to their apparent Object types for property lookup.
@(require_results)
get_apparent_type :: proc(c: ^Checker, type_id: ct.Type_Id, depth: int = 0) -> ct.Type_Id {
	if depth >= 16 {
		return type_id
	}
	h := ct.store_header(&c.store, type_id)
	if h == nil {
		return type_id
	}
	_ensure_globals_cached(c)

	if h.kind == .Type_Parameter {
		if con := get_type_param_constraint(c, type_id); con != ct.TYPE_NONE {
			return get_apparent_type(c, con, depth + 1)
		}
		return ct.TYPE_EMPTY_OBJECT
	}
	if h.kind == .Mapped {
		return resolve_mapped_type(c, type_id)
	}
	if h.kind == .Conditional {
		if bc := _get_conditional_apparent_constraint(c, type_id); bc != ct.TYPE_NONE && bc != type_id {
			return get_apparent_type(c, bc, depth + 1)
		}
		return type_id
	}
	if h.kind == .Substitution {
		if sub := ct.store_substitution(&c.store, type_id); sub != nil {
			return get_apparent_type(c, sub.base_type, depth + 1)
		}
	}

	f := h.flags
	if (f & ct.TYPE_FLAGS_STRING_LIKE) != {} && c.global_string_sym != binder.SYMBOL_ID_NONE {
		return get_declared_type_of_symbol(c, c.global_string_sym)
	}
	if (f & ct.TYPE_FLAGS_NUMBER_LIKE) != {} && c.global_number_sym != binder.SYMBOL_ID_NONE {
		return get_declared_type_of_symbol(c, c.global_number_sym)
	}
	if (f & ct.TYPE_FLAGS_BOOLEAN_LIKE) != {} && c.global_boolean_sym != binder.SYMBOL_ID_NONE {
		return get_declared_type_of_symbol(c, c.global_boolean_sym)
	}
	if (f & ct.TYPE_FLAGS_ES_SYMBOL_LIKE) != {} && c.global_symbol_sym != binder.SYMBOL_ID_NONE {
		return get_declared_type_of_symbol(c, c.global_symbol_sym)
	}
	if (f & ct.TYPE_FLAGS_BIGINT_LIKE) != {} && c.global_bigint_sym != binder.SYMBOL_ID_NONE {
		return get_declared_type_of_symbol(c, c.global_bigint_sym)
	}
	return type_id
}

// Lazily instantiate and cache a SINGLE property of a generic `Type_Reference` (e.g. `Array<T>.length`,
// `Promise<T>.then`, `Map<K, V>.get`) without eagerly materializing all 50+ sibling methods!
@(require_results)
get_instantiated_property_of_ref :: proc(
	c: ^Checker,
	ref_id: ct.Type_Id,
	prop_name: str.Atom,
) -> (ct.Prop_Info, bool) {
	if c == nil || ref_id == ct.TYPE_NONE || prop_name == str.ATOM_NONE {
		return {}, false
	}
	h := ct.store_header(&c.store, ref_id)
	if h == nil || h.kind != .Object || (.Reference not_in h.object_flags) {
		return {}, false
	}
	obj := ct.store_object(&c.store, ref_id)
	if obj == nil {
		return {}, false
	}

	// Fast O(1) hit if this property was already lazily materialized on `ref_id`.
	if cached, hit := ct.object_find_prop(&c.store, obj, prop_name); hit {
		return cached^, true
	}
	if .Members_Resolved in h.object_flags {
		return {}, false
	}

	target := obj.target
	if target == ct.TYPE_NONE {
		return {}, false
	}
	ensure_object_members_resolved(c, target)
	tobj := ct.store_object(&c.store, target)
	if tobj == nil {
		return {}, false
	}
	raw_ptr, found := ct.object_find_prop(&c.store, tobj, prop_name)
	if !found {
		return {}, false
	}
	raw_prop := raw_ptr^

	hits_before := c.instantiation_limit_hits
	mapper := _get_or_create_ref_mapper(c, ref_id, target)
	inst_prop := raw_prop
	if mapper != ct.MAPPER_ID_NONE {
		inst_prop.type_id = _rebind_instantiated_callable_tparams(c, instantiate_type(c, raw_prop.type_id, mapper), mapper)
		if raw_prop.write_type_id != ct.TYPE_NONE {
			inst_prop.write_type_id = instantiate_type(c, raw_prop.write_type_id, mapper)
		}
	}
	th_after := ct.store_header(&c.store, target)
	target_finalized := th_after != nil && (.Members_Resolved in th_after.object_flags) && (.Members_Resolving not_in th_after.object_flags)
	if target_finalized &&
		_can_cache_symbol_result(c, hits_before, inst_prop.type_id) &&
		(inst_prop.write_type_id == ct.TYPE_NONE || _can_cache_symbol_result(c, hits_before, inst_prop.write_type_id)) {
		_ = ct.object_add_prop(&c.store, ref_id, inst_prop)
	}
	return inst_prop, true
}

@(private = "package", require_results)
_get_or_create_ref_mapper :: proc(c: ^Checker, ref_id, target: ct.Type_Id) -> ct.Mapper_Id {
	obj := ct.store_object(&c.store, ref_id)
	if obj == nil {
		return ct.MAPPER_ID_NONE
	}
	if obj.mapper != ct.MAPPER_ID_NONE {
		return obj.mapper
	}
	tobj := ct.store_object(&c.store, target)
	if tobj == nil {
		return ct.MAPPER_ID_NONE
	}

	this_tps: [dynamic; 32]ct.Type_Id = ---
	this_tps_len := 0
	if _object_has_polymorphic_this(c, target) {
		this_tps = {}
		_collect_hierarchy_this_types_wide(c, target, &this_tps)
		this_tps_len = len(this_tps)
	}
	// Re-fetch `obj` and `tobj` because `_object_mentions_hierarchy_this` may have resolved
	// `target`'s members and grown `c.store.objects`!
	obj = ct.store_object(&c.store, ref_id)
	tobj = ct.store_object(&c.store, target)
	if obj == nil || tobj == nil {
		return ct.MAPPER_ID_NONE
	}
	if obj.mapper != ct.MAPPER_ID_NONE {
		return obj.mapper
	}
	// Never permanently cache a `this`-less mapper on `ref_id` while `target` is still
	// resolving members or deferred class method inferences (D-6).
	th := ct.store_header(&c.store, target)
	can_cache_mapper := th != nil && (.Members_Resolved in th.object_flags) && (.Members_Resolving not_in th.object_flags)

	t_tparams := ct.object_type_params(&c.store, tobj)
	o_targs := ct.object_type_args(&c.store, obj)
	n_tp := min(len(t_tparams), len(o_targs))
	total := n_tp + this_tps_len
	if total == 0 {
		return ct.MAPPER_ID_NONE
	}
	if total == 1 && n_tp == 1 {
		mapper, _ := ct.make_simple_mapper(&c.store, t_tparams[0], o_targs[0])
		if can_cache_mapper {
			ct.store_object(&c.store, ref_id).mapper = mapper
		}
		return mapper
	}

	tp_stack: [32]ct.Type_Id = ---
	args_stack: [32]ct.Type_Id = ---
	tp_copy, tp_heap := _stack_or_heap_alloc(ct.Type_Id, tp_stack[:], total, c.heap_alloc)
	args_copy, args_heap := _stack_or_heap_alloc(ct.Type_Id, args_stack[:], total, c.heap_alloc)
	if len(tp_copy) != total || len(args_copy) != total {
		if tp_heap {
			delete(tp_copy, c.heap_alloc)
		}
		if args_heap {
			delete(args_copy, c.heap_alloc)
		}
		return ct.MAPPER_ID_NONE
	}
	defer {
		if tp_heap {
			delete(tp_copy, c.heap_alloc)
		}
		if args_heap {
			delete(args_copy, c.heap_alloc)
		}
	}
	for i in 0 ..< n_tp {
		tp_copy[i] = t_tparams[i]
		args_copy[i] = o_targs[i]
	}
	// Honor explicit `this_type` substitution argument set by `get_type_with_this_argument`!
	if this_tps_len > 0 {
		this_arg := obj.this_type if obj.this_type != ct.TYPE_NONE else ref_id
		for i in 0 ..< this_tps_len {
			tp_copy[n_tp + i] = this_tps[i]
			args_copy[n_tp + i] = this_arg
		}
	}
	mapper, _ := ct.make_array_mapper(&c.store, tp_copy, args_copy)
	if can_cache_mapper {
		ct.store_object(&c.store, ref_id).mapper = mapper
	}
	return mapper
}

// Cached well-known `Object` and `Function` interface types (avoids repeated symbol
// resolution and `ensure_object_members_resolved` checks on every property miss).
@(private = "package", require_results)
_get_global_object_type :: #force_inline proc(c: ^Checker) -> ct.Type_Id {
	if c.global_object_type != ct.TYPE_NONE {
		return c.global_object_type
	}
	_ensure_globals_cached(c)
	if c.global_object_sym == binder.SYMBOL_ID_NONE {
		return ct.TYPE_NONE
	}
	obj_t := get_declared_type_of_symbol(c, c.global_object_sym)
	if obj_t != ct.TYPE_NONE && obj_t != ct.TYPE_ERROR {
		ensure_object_members_resolved(c, obj_t)
		if oh := ct.store_header(&c.store, obj_t); oh != nil && (.Members_Resolved in oh.object_flags) {
			c.global_object_type = obj_t
		}
	}
	return obj_t
}

@(private = "package", require_results)
_get_global_function_type :: #force_inline proc(c: ^Checker) -> ct.Type_Id {
	if c.global_function_type != ct.TYPE_NONE {
		return c.global_function_type
	}
	_ensure_globals_cached(c)
	if c.global_function_sym == binder.SYMBOL_ID_NONE {
		return ct.TYPE_NONE
	}
	fn_t := get_declared_type_of_symbol(c, c.global_function_sym)
	if fn_t != ct.TYPE_NONE && fn_t != ct.TYPE_ERROR {
		ensure_object_members_resolved(c, fn_t)
		if fh := ct.store_header(&c.store, fn_t); fh != nil && (.Members_Resolved in fh.object_flags) {
			c.global_function_type = fn_t
		}
	}
	return fn_t
}

// Compute the apparent element type of a tuple for `Array<Elem>` / `ReadonlyArray<Elem>`
// method lookup and `tuple[number]` indexing, preserving `T[number]` for variadic generic
// `Type_Parameter` elements `[...T]` instead of eagerly collapsing to `T`'s constraint.
@(private = "package", require_results)
_tuple_apparent_element_type :: proc(c: ^Checker, tuple_id: ct.Type_Id, depth: int = 0) -> ct.Type_Id {
	if depth >= 16 {
		return ct.TYPE_ANY
	}
	tup := ct.store_tuple(&c.store, tuple_id)
	if tup == nil || len(tup.elem_types) == 0 {
		return ct.TYPE_NEVER
	}
	has_variadic_tp := false
	for et, i in tup.elem_types {
		if (.Variadic in tup.elem_flags[i]) && ct.store_kind(&c.store, et) == .Type_Parameter {
			has_variadic_tp = true
			break
		}
	}
	if !has_variadic_tp {
		return _tuple_element_union(c, tuple_id)
	}
	elem_types := tup.elem_types
	elem_flags := tup.elem_flags
	elems_stack: [16]ct.Type_Id = ---
	elems, elems_heap := _stack_or_heap_alloc(ct.Type_Id, elems_stack[:], len(elem_types), c.heap_alloc)
	if len(elems) != len(elem_types) {
		return ct.TYPE_ANY
	}
	defer if elems_heap {
		delete(elems, c.heap_alloc)
	}
	for et, i in elem_types {
		ef := elem_flags[i]
		t := et
		if .Variadic in ef {
			if ct.store_kind(&c.store, et) == .Type_Parameter {
				t = eval_indexed_access_type(c, et, ct.TYPE_NUMBER)
			} else if arr_el, _, is_arr := get_array_element_type(c, et); is_arr {
				t = arr_el
			} else if ct.store_kind(&c.store, et) == .Tuple {
				t = _tuple_apparent_element_type(c, et, depth + 1)
			} else {
				t = _unwrap_tuple_rest_elem(c, et, ef, true)
			}
		} else if (.Optional in ef) && c.opts.strict_null_checks {
			t, _ = ct.make_union2(&c.store, t, ct.TYPE_UNDEFINED)
		}
		elems[i] = t
	}
	u, _ := ct.make_union(&c.store, elems)
	return u
}

// Look up property `prop_name` on any type (Object, Union, Intersection, Tuple, Primitive apparent type).
@(require_results)
get_property_of_type :: proc(
	c: ^Checker,
	type_id: ct.Type_Id,
	prop_name: str.Atom,
) -> (ct.Prop_Info, bool) {
	return _get_property_of_type_with_receiver(c, type_id, prop_name, type_id)
}

@(private = "file", require_results)
_get_instantiated_property_of_ref_with_receiver :: proc(
	c: ^Checker,
	ref_id: ct.Type_Id,
	prop_name: str.Atom,
	receiver_t: ct.Type_Id,
) -> (ct.Prop_Info, bool) {
	if receiver_t == ref_id {
		return get_instantiated_property_of_ref(c, ref_id, prop_name)
	}
	obj := ct.store_object(&c.store, ref_id)
	if obj == nil || obj.target == ct.TYPE_NONE {
		return get_instantiated_property_of_ref(c, ref_id, prop_name)
	}
	target := obj.target
	if !_object_has_polymorphic_this(c, target) {
		return get_instantiated_property_of_ref(c, ref_id, prop_name)
	}
	ensure_object_members_resolved(c, target)
	obj = ct.store_object(&c.store, ref_id)
	tobj := ct.store_object(&c.store, target)
	if obj == nil || tobj == nil {
		return {}, false
	}
	raw_ptr, found := ct.object_find_prop(&c.store, tobj, prop_name)
	if !found {
		return {}, false
	}
	raw_prop := raw_ptr^
	// O(1) fast exit when `raw_prop` has no free type variables (neither class/interface type
	// params nor polymorphic `this`) — avoids hierarchy walk, mapper allocation, and instantiation!
	if !_type_may_mention_free_this_type(c, raw_prop.type_id) &&
		(raw_prop.write_type_id == ct.TYPE_NONE || !_type_may_mention_free_this_type(c, raw_prop.write_type_id)) {
		return raw_prop, true
	}
	this_tps: [dynamic; 32]ct.Type_Id
	_collect_hierarchy_this_types_wide(c, target, &this_tps)
	t_tparams := ct.object_type_params(&c.store, tobj)
	o_targs := ct.object_type_args(&c.store, obj)
	n_tp := min(len(t_tparams), len(o_targs))
	total := n_tp + len(this_tps)
	if total == 0 {
		return raw_prop, true
	}
	tp_stack: [32]ct.Type_Id = ---
	args_stack: [32]ct.Type_Id = ---
	tp_copy, tp_heap := _stack_or_heap_alloc(ct.Type_Id, tp_stack[:], total, c.heap_alloc)
	args_copy, args_heap := _stack_or_heap_alloc(ct.Type_Id, args_stack[:], total, c.heap_alloc)
	defer {
		if tp_heap {
			delete(tp_copy, c.heap_alloc)
		}
		if args_heap {
			delete(args_copy, c.heap_alloc)
		}
	}
	if len(tp_copy) != total || len(args_copy) != total {
		return get_instantiated_property_of_ref(c, ref_id, prop_name)
	}
	for i in 0 ..< n_tp {
		tp_copy[i] = t_tparams[i]
		args_copy[i] = o_targs[i]
	}
	for i in 0 ..< len(this_tps) {
		tp_copy[n_tp + i] = this_tps[i]
		args_copy[n_tp + i] = receiver_t
	}
	mapper, _ := ct.make_array_mapper(&c.store, tp_copy, args_copy)
	inst_prop := raw_prop
	if mapper != ct.MAPPER_ID_NONE {
		inst_prop.type_id = _rebind_instantiated_callable_tparams(c, instantiate_type(c, raw_prop.type_id, mapper), mapper)
		if raw_prop.write_type_id != ct.TYPE_NONE {
			inst_prop.write_type_id = instantiate_type(c, raw_prop.write_type_id, mapper)
		}
	}
	return inst_prop, true
}

// Lazy on-demand single-property lookup for unmaterialized instantiated anonymous objects
// (matching `tsgo` `resolveAnonymousTypeMembers` without expanding unrelated sibling properties!).
@(private = "package", require_results)
get_instantiated_property_of_anon :: proc(
	c: ^Checker,
	anon_id: ct.Type_Id,
	prop_name: str.Atom,
) -> (ct.Prop_Info, bool) {
	if c == nil || anon_id == ct.TYPE_NONE || prop_name == str.ATOM_NONE {
		return {}, false
	}
	h := ct.store_header(&c.store, anon_id)
	if h == nil || h.kind != .Object || (.Instantiated not_in h.object_flags) || (.Reference in h.object_flags) {
		return {}, false
	}
	obj := ct.store_object(&c.store, anon_id)
	if obj == nil || obj.target == ct.TYPE_NONE || obj.mapper == ct.MAPPER_ID_NONE {
		return {}, false
	}
	if cached, hit := ct.object_find_prop(&c.store, obj, prop_name); hit {
		return cached^, true
	}
	if .Members_Resolved in h.object_flags {
		return {}, false
	}
	target := obj.target
	mapper := obj.mapper
	ensure_object_members_resolved(c, target)
	tobj := ct.store_object(&c.store, target)
	if tobj == nil {
		return {}, false
	}
	raw_ptr, found := ct.object_find_prop(&c.store, tobj, prop_name)
	if !found {
		return {}, false
	}
	raw_prop := raw_ptr^

	hits_before := c.instantiation_limit_hits
	inst_prop := raw_prop
	inst_prop.type_id = instantiate_type(c, raw_prop.type_id, mapper)
	if raw_prop.write_type_id != ct.TYPE_NONE {
		inst_prop.write_type_id = instantiate_type(c, raw_prop.write_type_id, mapper)
	}
	if _can_cache_symbol_result(c, hits_before, inst_prop.type_id) &&
		(inst_prop.write_type_id == ct.TYPE_NONE || _can_cache_symbol_result(c, hits_before, inst_prop.write_type_id)) {
		_ = ct.object_add_prop(&c.store, anon_id, inst_prop)
	}
	return inst_prop, true
}

@(private = "file", require_results)
_prop_lookup_hash :: #force_inline proc "contextless" (type_id: ct.Type_Id, prop_name: str.Atom, receiver_t: ct.Type_Id) -> u32 {
	return (u32(type_id) * 2654435761) ~ (u32(prop_name) * 2246822519) ~ (u32(receiver_t) * 3266489917)
}

@(private = "file")
_prop_lookup_cache_put :: #force_inline proc(
	c: ^Checker,
	slot: u32,
	type_id: ct.Type_Id,
	prop_name: str.Atom,
	receiver_t: ct.Type_Id,
	prop: ct.Prop_Info,
	found: bool,
) {
	if c.prop_lookup_cache == nil {
		buf, err := make([]Prop_Lookup_Entry, PROP_LOOKUP_CACHE_SIZE, c.heap_alloc)
		if err != nil {
			return
		}
		c.prop_lookup_cache = buf
	}
	c.prop_lookup_cache[slot] = Prop_Lookup_Entry{
		type_id    = type_id,
		prop_name  = prop_name,
		receiver_t = receiver_t,
		prop       = prop,
		found      = found,
	}
}

@(private = "file", require_results)
_can_fallback_object_proto :: #force_inline proc "contextless" (c: ^Checker, m: ct.Type_Id) -> bool {
	mh := ct.store_header(&c.store, m)
	if mh == nil {
		return false
	}
	#partial switch mh.kind {
	case .Object:
		if mh.symbol != binder.SYMBOL_ID_NONE {
			if esym := binder.get_symbol(c.pb, mh.symbol); esym != nil && (.Const_Enum in esym.flags) {
				return false
			}
		}
		return true
	case .Mapped, .Intersection:
		return true
	}
	return false
}

@(private = "file", require_results)
_get_property_of_type_with_receiver :: proc(
	c: ^Checker,
	type_id: ct.Type_Id,
	prop_name: str.Atom,
	receiver_t: ct.Type_Id,
	skip_object_proto_fallback: bool = false,
) -> (ct.Prop_Info, bool) {
	if type_id == ct.TYPE_NONE || prop_name == str.ATOM_NONE {
		return {}, false
	}
	h := ct.store_header(&c.store, type_id)
	if h == nil {
		return {}, false
	}
	kind := h.kind
	sym := h.symbol
	obj_flags := h.object_flags

	// L1 direct-mapped cache for finalized `.Object` and `.Intersection` lookups (Perf-7).
	// Strictly bypassed while any object members, heritage merges, deferred types, or shells are active.
	can_cache_l1 := !skip_object_proto_fallback &&
		c.members_resolving_depth == 0 &&
		len(c.pending_heritage_merges) == 0 &&
		len(c.pending_deferred_types) == 0 &&
		c.unpopulated_inst_shells == 0 &&
		(kind == .Intersection || (kind == .Object && (.Members_Resolved in obj_flags) && (.Members_Resolving not_in obj_flags)))
	cache_slot := u32(0)
	hits_before := c.instantiation_limit_hits
	if can_cache_l1 {
		cache_slot = _prop_lookup_hash(type_id, prop_name, receiver_t) & PROP_LOOKUP_CACHE_MASK
		if c.prop_lookup_cache != nil {
			entry := c.prop_lookup_cache[cache_slot]
			if entry.type_id == type_id && entry.prop_name == prop_name && entry.receiver_t == receiver_t {
				return entry.prop, entry.found
			}
		}
	}

	switch kind {
	case .Object:
		// Re-bind polymorphic `this` on already-materialized generic `Type_Reference`s when accessed
		// through a wider/intersection receiver (e.g. `Mock<T> = MockInstance<T> & { (...args): any }`).
		if (.Reference in obj_flags) && (.Members_Resolved in obj_flags) && receiver_t != type_id {
			if p, ok := _get_instantiated_property_of_ref_with_receiver(c, type_id, prop_name, receiver_t); ok {
				if can_cache_l1 && c.instantiation_limit_hits == hits_before && !c.oom && !c.file_aborted && !c.store.budget_exceeded &&
					c.members_resolving_depth == 0 && len(c.pending_heritage_merges) == 0 && len(c.pending_deferred_types) == 0 && c.unpopulated_inst_shells == 0 {
					_prop_lookup_cache_put(c, cache_slot, type_id, prop_name, receiver_t, p, true)
				}
				return p, true
			}
		}
		// Lazy on-demand property lookup for generic `Type_Reference`s without materializing all members!
		if (.Reference in obj_flags) && (.Members_Resolved not_in obj_flags) {
			if p, ok := _get_instantiated_property_of_ref_with_receiver(c, type_id, prop_name, receiver_t); ok {
				return p, true
			}
			// Check if target has call/construct signatures for `Function` fallback without materializing `ref_id`.
			ref_obj := ct.store_object(&c.store, type_id)
			has_sigs := false
			if ref_obj != nil && ref_obj.target != ct.TYPE_NONE {
				target := ref_obj.target
				ensure_object_members_resolved(c, target)
				if tobj := ct.store_object(&c.store, target); tobj != nil {
					has_sigs = len(ct.object_call_sigs(&c.store, tobj)) > 0 || len(ct.object_construct_sigs(&c.store, tobj)) > 0
				}
			}
			if has_sigs {
				if fn_t := _get_global_function_type(c); fn_t != ct.TYPE_NONE && fn_t != ct.TYPE_ERROR && fn_t != type_id {
					if p, ok := _get_property_of_type_with_receiver(c, fn_t, prop_name, fn_t, skip_object_proto_fallback); ok {
						return p, true
					}
				}
			}
			if !skip_object_proto_fallback {
				if obj_t := _get_global_object_type(c); obj_t != ct.TYPE_NONE && obj_t != ct.TYPE_ERROR && obj_t != type_id {
					if base_o := ct.store_object(&c.store, obj_t); base_o != nil {
						if p, ok := ct.object_find_prop(&c.store, base_o, prop_name); ok {
							return p^, true
						}
					}
				}
			}
			return {}, false
		}
		// Lazy on-demand property lookup for unmaterialized instantiated anonymous objects!
		if (.Instantiated in obj_flags) && (.Reference not_in obj_flags) && (.Members_Resolved not_in obj_flags) {
			if anon_obj := ct.store_object(&c.store, type_id); anon_obj != nil && anon_obj.target != ct.TYPE_NONE && anon_obj.mapper != ct.MAPPER_ID_NONE {
				if p, ok := get_instantiated_property_of_anon(c, type_id, prop_name); ok {
					return p, true
				}
				has_sigs := false
				target := anon_obj.target
				ensure_object_members_resolved(c, target)
				if tobj := ct.store_object(&c.store, target); tobj != nil {
					has_sigs = len(ct.object_call_sigs(&c.store, tobj)) > 0 || len(ct.object_construct_sigs(&c.store, tobj)) > 0
				}
				if has_sigs {
					if fn_t := _get_global_function_type(c); fn_t != ct.TYPE_NONE && fn_t != ct.TYPE_ERROR && fn_t != type_id {
						if p, ok := _get_property_of_type_with_receiver(c, fn_t, prop_name, fn_t, skip_object_proto_fallback); ok {
							return p, true
						}
					}
				}
				if !skip_object_proto_fallback {
					if obj_t := _get_global_object_type(c); obj_t != ct.TYPE_NONE && obj_t != ct.TYPE_ERROR && obj_t != type_id {
						if base_o := ct.store_object(&c.store, obj_t); base_o != nil {
							if p, ok := ct.object_find_prop(&c.store, base_o, prop_name); ok {
								return p^, true
							}
						}
					}
				}
				return {}, false
			}
		}

		ensure_object_members_resolved(c, type_id)
		obj := ct.store_object(&c.store, type_id)
		if obj != nil {
			if (.Members_Resolving in ct.store_object_flags(&c.store, type_id)) && obj.members_id == ct.MEMBERS_ID_NONE {
				if live_prop, ok := member_builder_live_find_prop(c, type_id, prop_name); ok {
					prop := live_prop
					if (.Reference not_in obj_flags) && obj.this_type != ct.TYPE_NONE {
						prop = _instantiate_prop_this_types(c, prop, type_id, receiver_t)
					}
					return prop, true
				}
			}
			is_globalthis := obj.name == c.atom_globalthis && _is_global_this_symbol(c, sym)
			res_prop: ct.Prop_Info
			res_found := false
			if p, ok := ct.object_find_prop(&c.store, obj, prop_name); ok {
				prop := p^
				cur_flags := ct.store_object_flags(&c.store, type_id)
				if (.Reference not_in cur_flags) &&
					((.Polymorphic_This_Checked not_in cur_flags) || (.Has_Polymorphic_This in cur_flags)) &&
					(obj.this_type != ct.TYPE_NONE || len(ct.object_base_types(&c.store, obj)) > 0) {
					prop = _instantiate_prop_this_types(c, prop, type_id, receiver_t)
				}
				res_prop = prop
				res_found = true
			} else if is_globalthis {
				// O(1) lazy property resolution on `globalThis` object (avoids eagerly resolving all globals).
				if gp, gok := _lookup_global_this_property(c, prop_name); gok {
					return gp, true
				}
			}
			if !res_found {
				has_sigs := len(ct.object_call_sigs(&c.store, obj)) > 0 || len(ct.object_construct_sigs(&c.store, obj)) > 0
				// Fallback to global `Function` properties (call/apply/bind) for callables.
				if has_sigs {
					if fn_t := _get_global_function_type(c); fn_t != ct.TYPE_NONE && fn_t != ct.TYPE_ERROR && fn_t != type_id {
						if p, ok := _get_property_of_type_with_receiver(c, fn_t, prop_name, fn_t, skip_object_proto_fallback); ok {
							res_prop = p
							res_found = true
						}
					}
				}
			}
			if !res_found {
				// `const enum` objects are erased at runtime and must NOT inherit `Object.prototype` members.
				is_const_enum := false
				if sym != binder.SYMBOL_ID_NONE {
					if esym := binder.get_symbol(c.pb, sym); esym != nil && (.Const_Enum in esym.flags) {
						is_const_enum = true
					}
				}
				// Fallback to global `Object` prototype methods (toString/valueOf/hasOwnProperty).
				if !is_const_enum && !skip_object_proto_fallback {
					if obj_t := _get_global_object_type(c); obj_t != ct.TYPE_NONE && obj_t != ct.TYPE_ERROR && obj_t != type_id {
						if base_o := ct.store_object(&c.store, obj_t); base_o != nil {
							if p, ok := ct.object_find_prop(&c.store, base_o, prop_name); ok {
								res_prop = p^
								res_found = true
							}
						}
					}
				}
			}
			if can_cache_l1 && !is_globalthis &&
				c.instantiation_limit_hits == hits_before && !c.oom && !c.file_aborted && !c.store.budget_exceeded &&
				c.members_resolving_depth == 0 && len(c.pending_heritage_merges) == 0 && len(c.pending_deferred_types) == 0 && c.unpopulated_inst_shells == 0 {
				cur_f := ct.store_object_flags(&c.store, type_id)
				if (.Members_Resolved in cur_f) && (.Members_Resolving not_in cur_f) {
					_prop_lookup_cache_put(c, cache_slot, type_id, prop_name, receiver_t, res_prop, res_found)
				}
			}
			return res_prop, res_found
		}
		return {}, false

	case .Tuple:
		tup := ct.store_tuple(&c.store, type_id)
		if tup == nil {
			return {}, false
		}
		is_ro := tup.is_readonly
		if prop_name == c.atom_length {
			len_t := _tuple_length_type(c, type_id)
			return ct.Prop_Info{
				name    = c.atom_length,
				type_id = len_t,
				flags   = {.Readonly} if is_ro else {},
			}, true
		}
		if idx, ok := strconv.parse_int(atom_str(c, prop_name)); ok && idx >= 0 {
			if el, is_opt, el_ok := _tuple_elem_type_at_variadic(c, type_id, idx); el_ok {
				pf: ct.Prop_Flags
				if is_ro {
					pf += {.Readonly}
				}
				if is_opt {
					pf += {.Optional}
				}
				return ct.Prop_Info{name = prop_name, type_id = el, flags = pf}, true
			}
		}
		// Fallback to apparent Array<ElemUnion> / ReadonlyArray<ElemUnion> methods!
		arr_t := make_array_type(c, _tuple_apparent_element_type(c, type_id), is_ro)
		return get_property_of_type(c, arr_t, prop_name)

	case .Union:
		u := ct.store_union(&c.store, type_id)
		if u == nil || len(u.types) == 0 {
			return {}, false
		}
		members_stack: [32]ct.Type_Id = ---
		members_copy, members_heap := _stack_or_heap_copy(u.types, members_stack[:], c.heap_alloc)
		defer if members_heap {
			delete(members_copy, c.heap_alloc)
		}
		if len(members_copy) != len(u.types) {
			c.oom = true
			return {}, false
		}

		prop_stack: [32]ct.Type_Id = ---
		prop_types, prop_heap := _stack_or_heap_alloc(ct.Type_Id, prop_stack[:], len(members_copy) + 1, c.heap_alloc)
		defer if prop_heap {
			delete(prop_types, c.heap_alloc)
		}
		if len(prop_types) != len(members_copy) + 1 {
			c.oom = true
			return {}, false
		}
		any_opt := false
		any_ro := false
		found_explicit := false
		saw_empty_lit := false
		saw_non_fresh_empty_lit := false
		seen_prim_mask: u8 = 0
		prop_len := 0
		idx_key_type := ct.TYPE_NONE
		for m in members_copy {
			// Fast skip & dedup for primitive/unit literal unions (`"a" | "b" | ... | "z"`):
			// unit types with no properties fail immediately; repeated literals of the same
			// primitive family share the identical apparent prototype property!
			mf := ct.store_flags(&c.store, m)
			if !c.opts.strict_null_checks && (mf & ct.TYPE_FLAGS_NULLABLE) != {} {
				continue
			}
			prim_bit: u8 = 0
			if (mf & ct.Type_Flags{.Undefined, .Null, .Void, .Never, .Unknown, .Any, .Non_Primitive}) != {} {
				return {}, false
			}
			if (mf & ct.TYPE_FLAGS_STRING_LIKE) != {} {
				prim_bit = 1
			} else if (mf & ct.TYPE_FLAGS_NUMBER_LIKE) != {} {
				prim_bit = 2
			} else if (mf & ct.TYPE_FLAGS_BOOLEAN_LIKE) != {} {
				prim_bit = 4
			} else if (mf & ct.TYPE_FLAGS_ES_SYMBOL_LIKE) != {} {
				prim_bit = 8
			} else if (mf & ct.TYPE_FLAGS_BIGINT_LIKE) != {} {
				prim_bit = 16
			}
			if prim_bit != 0 && (seen_prim_mask & prim_bit) != 0 {
				continue
			}

			if p, ok := get_property_of_type(c, m, prop_name); ok {
				found_explicit = true
				if prim_bit != 0 {
					seen_prim_mask |= prim_bit
				}
				pt := p.type_id
				if .Optional in p.flags {
					any_opt = true
					if c.opts.strict_null_checks {
						pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
					}
				}
				if .Readonly in p.flags {
					any_ro = true
				}
				prop_types[prop_len] = pt
				prop_len += 1
				continue
			}

			// Fallback 1 (TS `getPropertyOfUnionOrIntersectionType`): check matching index signature!
			if idx_key_type == ct.TYPE_NONE {
				idx_key_type = _index_key_type_for_prop_name(c, prop_name)
			}
			if idx_val, has_idx := get_index_value_of_type(c, m, idx_key_type); has_idx {
				prop_types[prop_len] = idx_val
				prop_len += 1
				continue
			}

			// Fallback 2 (TS 3.5+ `isEmptyAnonymousObjectType`): an empty anonymous object literal `{}`
			// in a union (`const { signal } = maybeObj ?? {}` or `const opts = maybeAllOpt || {}`)
			// contributes `undefined` (optional) provided at least one other constituent declares `prop_name`.
			if is_empty, is_fresh := _is_empty_object_literal(c, m); is_empty {
				saw_empty_lit = true
				if !is_fresh {
					saw_non_fresh_empty_lit = true
				}
				continue
			}

			return {}, false
		}
		if !found_explicit {
			return {}, false
		}
		if saw_non_fresh_empty_lit {
			has_all_optional_obj := false
			for m in members_copy {
				if _object_all_props_optional(c, m) {
					has_all_optional_obj = true
					break
				}
			}
			if !has_all_optional_obj {
				return {}, false
			}
		}
		if saw_empty_lit {
			any_opt = true
			if c.opts.strict_null_checks {
				prop_types[prop_len] = ct.TYPE_UNDEFINED
				prop_len += 1
			}
		}
		res_t, _ := ct.make_union(&c.store, prop_types[:prop_len])
		pf: ct.Prop_Flags
		if any_opt {
			pf += {.Optional}
		}
		if any_ro {
			pf += {.Readonly}
		}
		return ct.Prop_Info{name = prop_name, type_id = res_t, flags = pf}, true

	case .Intersection:
		inter := ct.store_intersection(&c.store, type_id)
		if inter == nil || len(inter.types) == 0 {
			return {}, false
		}
		members_stack: [32]ct.Type_Id = ---
		members_copy, members_heap := _stack_or_heap_copy(inter.types, members_stack[:], c.heap_alloc)
		if len(members_copy) != len(inter.types) {
			if members_heap {
				delete(members_copy, c.heap_alloc)
			}
			c.oom = true
			return {}, false
		}
		defer if members_heap {
			delete(members_copy, c.heap_alloc)
		}

		found_stack: [32]ct.Type_Id = ---
		found_buf, found_heap := _stack_or_heap_alloc(ct.Type_Id, found_stack[:], len(members_copy), c.heap_alloc)
		if len(found_buf) != len(members_copy) {
			if found_heap {
				delete(found_buf, c.heap_alloc)
			}
			c.oom = true
			return {}, false
		}
		defer if found_heap {
			delete(found_buf, c.heap_alloc)
		}
		opt_stack: [32]bool = ---
		opt_buf, opt_heap := _stack_or_heap_alloc(bool, opt_stack[:], len(members_copy), c.heap_alloc)
		if len(opt_buf) != len(members_copy) {
			if opt_heap {
				delete(opt_buf, c.heap_alloc)
			}
			c.oom = true
			return {}, false
		}
		defer if opt_heap {
			delete(opt_buf, c.heap_alloc)
		}
		found_len := 0
		first_prop: ct.Prop_Info
		all_opt := true
		all_ro := true
		has_proto_eligible := false
		for m in members_copy {
			if !has_proto_eligible && _can_fallback_object_proto(c, m) {
				has_proto_eligible = true
			}
			if p, ok := _get_property_of_type_with_receiver(c, m, prop_name, receiver_t, true); ok {
				if found_len == 0 {
					first_prop = p
				}
				is_opt := .Optional in p.flags
				if !is_opt {
					all_opt = false
				}
				if .Readonly not_in p.flags {
					all_ro = false
				}
				if found_len < len(found_buf) && found_len < len(opt_buf) {
					found_buf[found_len] = p.type_id
					opt_buf[found_len] = is_opt
					found_len += 1
				}
			}
		}
		res_prop: ct.Prop_Info
		res_found := false
		if found_len == 0 {
			// When intersecting an instantiable type (e.g. `this['__outputType']` or `T`) with `{}`
			// (`NonNullable<...>`), consult the reduced intersection base constraint so
			// `(T | null | undefined) & {}` strips nullish constituents before property lookup!
			has_empty_obj := false
			has_instantiable := false
			for m in members_copy {
				mk := ct.store_kind(&c.store, m)
				if mk == .Indexed_Access || mk == .Type_Parameter || mk == .Substitution || mk == .Conditional {
					has_instantiable = true
				} else if _is_empty_non_nullish_object(c, m) {
					has_empty_obj = true
				}
			}
			if has_empty_obj && has_instantiable && c.eval_depth < MAX_EVAL_DEPTH {
				bc := get_base_constraint_type(c, type_id)
				if bc != ct.TYPE_NONE && bc != type_id {
					c.eval_depth += 1
					res_prop, res_found = _get_property_of_type_with_receiver(c, bc, prop_name, receiver_t, skip_object_proto_fallback)
					c.eval_depth -= 1
				}
			}
			// Single intersection-level `Object.prototype` fallback (replaces N redundant per-member misses).
			if !res_found && !skip_object_proto_fallback && has_proto_eligible {
				if obj_t := _get_global_object_type(c); obj_t != ct.TYPE_NONE && obj_t != ct.TYPE_ERROR {
					if base_o := ct.store_object(&c.store, obj_t); base_o != nil {
						if p, ok := ct.object_find_prop(&c.store, base_o, prop_name); ok {
							res_prop = p^
							res_found = true
						}
					}
				}
			}
		} else {
			if found_len >= 2 && c.opts.strict_null_checks {
				for fi in 0 ..< found_len {
					if opt_buf[fi] {
						found_buf[fi], _ = ct.make_union2(&c.store, found_buf[fi], ct.TYPE_UNDEFINED)
					}
				}
			}
			res_t, _ := ct.make_intersection(&c.store, found_buf[:found_len])
			pf := first_prop.flags - {.Optional, .Readonly}
			if all_opt {
				pf += {.Optional}
			}
			if all_ro {
				pf += {.Readonly}
			}
			res_prop = ct.Prop_Info{
				name    = prop_name,
				type_id = res_t,
				symbol  = first_prop.symbol,
				decl    = first_prop.decl,
				flags   = pf,
			}
			res_found = true
		}
		if can_cache_l1 &&
			c.instantiation_limit_hits == hits_before && !c.oom && !c.file_aborted && !c.store.budget_exceeded &&
			c.members_resolving_depth == 0 && len(c.pending_heritage_merges) == 0 && len(c.pending_deferred_types) == 0 && c.unpopulated_inst_shells == 0 {
			_prop_lookup_cache_put(c, cache_slot, type_id, prop_name, receiver_t, res_prop, res_found)
		}
		return res_prop, res_found

	case .Mapped:
		if md := ct.store_mapped(&c.store, type_id); md != nil && md.template_type == ct.TYPE_NONE && md.decl != binder.NODE_REF_NONE {
			_populate_deferred_mapped_template(c, md.decl.file, type_id, md.decl.node)
		}
		if p, found, handled, is_concrete := get_property_of_mapped_type(c, type_id, prop_name); handled {
			if found {
				return p, true
			}
			if is_concrete && !skip_object_proto_fallback {
				// Resolved mapped object still inherits global `Object` prototype members (toString/hasOwnProperty).
				if obj_t := _get_global_object_type(c); obj_t != ct.TYPE_NONE && obj_t != ct.TYPE_ERROR && obj_t != type_id {
					if base_o := ct.store_object(&c.store, obj_t); base_o != nil {
						if op, op_ok := ct.object_find_prop(&c.store, base_o, prop_name); op_ok {
							return op^, true
						}
					}
				}
			}
			return {}, false
		}
		resolved := resolve_mapped_type(c, type_id)
		if resolved != type_id {
			return _get_property_of_type_with_receiver(c, resolved, prop_name, receiver_t, skip_object_proto_fallback)
		}
		return {}, false

	case .Type_Parameter, .Substitution:
		// Polymorphic `this` type parameter, constrained type parameter (`U extends T extends A`),
		// or narrowed substitution type (`Rest` narrowed from `ZodTypeAny | null` -> `Substitution(Rest, ZodTypeAny)`):
		// resolve property on narrowed/base constraint with polymorphic `this` bound to `receiver_t`!
		if kind == .Substitution {
			if sub := ct.store_substitution(&c.store, type_id); sub != nil && !sub.is_no_infer {
				if sub.constraint != ct.TYPE_NONE && sub.constraint != ct.TYPE_UNKNOWN && sub.constraint != type_id {
					if p, ok := _get_property_of_type_with_receiver(c, sub.constraint, prop_name, receiver_t); ok {
						return p, true
					}
				}
			}
		}
		if con := get_base_constraint_type(c, type_id); con != ct.TYPE_NONE && con != type_id {
			if p, ok := _get_property_of_type_with_receiver(c, con, prop_name, receiver_t); ok {
				return p, true
			}
		}
		apparent := get_apparent_type(c, type_id)
		if apparent != type_id && apparent != ct.TYPE_NONE {
			return _get_property_of_type_with_receiver(c, apparent, prop_name, receiver_t)
		}
		return {}, false

	case .Intrinsic, .Literal, .Unique_Symbol, .Template_Literal, .String_Mapping:
		// Fast unit-type skip: null/undefined/void/never/unknown/any have no properties.
		if kind == .Intrinsic {
			if (h.flags & ct.Type_Flags{.Undefined, .Null, .Void, .Never, .Unknown, .Any}) != {} {
				return {}, false
			}
			// `object` (`TYPE_NON_PRIMITIVE_OBJECT`) inherits global `Object` prototype methods (toString/valueOf/hasOwnProperty).
			if .Non_Primitive in h.flags {
				if obj_t := _get_global_object_type(c); obj_t != ct.TYPE_NONE && obj_t != ct.TYPE_ERROR {
					if base_o := ct.store_object(&c.store, obj_t); base_o != nil {
						if op, op_ok := ct.object_find_prop(&c.store, base_o, prop_name); op_ok {
							return op^, true
						}
					}
				}
				return {}, false
			}
		}
		apparent := get_apparent_type(c, type_id)
		if apparent != type_id && apparent != ct.TYPE_NONE {
			return _get_property_of_type_with_receiver(c, apparent, prop_name, receiver_t)
		}
		return {}, false

	case .Conditional:
		if c.eval_depth < MAX_EVAL_DEPTH {
			if bc := _get_conditional_apparent_constraint(c, type_id); bc != ct.TYPE_NONE && bc != type_id {
				c.eval_depth += 1
				defer c.eval_depth -= 1
				return get_property_of_type(c, bc, prop_name)
			}
		}
		return {}, false

	case .Index:
		return {}, false

	case .Indexed_Access:
		if c.eval_depth < MAX_EVAL_DEPTH {
			if bc := get_base_constraint_type(c, type_id); bc != ct.TYPE_NONE && bc != type_id {
				c.eval_depth += 1
				defer c.eval_depth -= 1
				return _get_property_of_type_with_receiver(c, bc, prop_name, receiver_t)
			}
		}
		return {}, false
	}
	return {}, false
}

// Look up an index signature value type matching `key_type` on `obj_t`.
@(require_results)
get_index_value_of_type :: proc(
	c: ^Checker,
	obj_t, key_type: ct.Type_Id,
	allow_string_fallback: bool = true,
) -> (ct.Type_Id, bool) {
	if obj_t == ct.TYPE_NONE || key_type == ct.TYPE_NONE {
		return ct.TYPE_NONE, false
	}
	h := ct.store_header(&c.store, obj_t)
	if h == nil {
		return ct.TYPE_NONE, false
	}

	if h.kind == .Mapped {
		if md := ct.store_mapped(&c.store, obj_t); md != nil && md.template_type == ct.TYPE_NONE && md.decl != binder.NODE_REF_NONE {
			_populate_deferred_mapped_template(c, md.decl.file, obj_t, md.decl.node)
		}
		if key_type == ct.TYPE_ANY {
			if vt, found, handled := get_index_value_of_mapped_type(c, obj_t, ct.TYPE_STRING); handled && found {
				return vt, true
			}
			if vt, found, handled := get_index_value_of_mapped_type(c, obj_t, ct.TYPE_NUMBER); handled && found {
				return vt, true
			}
			if vt, found, handled := get_index_value_of_mapped_type(c, obj_t, ct.TYPE_ES_SYMBOL); handled && found {
				return vt, true
			}
			if vt, found, handled := get_index_value_of_mapped_type(c, obj_t, ct.TYPE_ANY); handled {
				return vt, found
			}
		} else if allow_string_fallback {
			if vt, found, handled := get_index_value_of_mapped_type(c, obj_t, key_type); handled {
				return vt, found
			}
		}
		res := resolve_mapped_type(c, obj_t)
		if res != obj_t {
			return get_index_value_of_type(c, res, key_type, allow_string_fallback)
		}
		if !allow_string_fallback {
			// Preserve homomorphic array/tuple mapped types (e.g. `{ [I in keyof K]: F<K[I]> }`)
			// which legitimately expose an explicit numeric index signature.
			if md := ct.store_mapped(&c.store, obj_t); md != nil && ct.store_kind(&c.store, md.constraint_type) == .Index {
				if vt, found, handled := get_index_value_of_mapped_type(c, obj_t, key_type); handled {
					return vt, found
				}
			}
		}
		return ct.TYPE_NONE, false
	}
	if h.kind == .Union {
		u := ct.store_union(&c.store, obj_t)
		if u == nil || len(u.types) == 0 {
			return ct.TYPE_NONE, false
		}
		m_stack: [16]ct.Type_Id = ---
		members, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
		defer if m_heap {
			delete(members, c.heap_alloc)
		}
		if len(members) != len(u.types) {
			c.oom = true
			return ct.TYPE_NONE, false
		}
		v_stack: [16]ct.Type_Id = ---
		vals, v_heap := _stack_or_heap_alloc(ct.Type_Id, v_stack[:], len(members), c.heap_alloc)
		defer if v_heap {
			delete(vals, c.heap_alloc)
		}
		if len(vals) != len(members) {
			c.oom = true
			return ct.TYPE_NONE, false
		}
		val_len := 0
		for m in members {
			if m == ct.TYPE_NEVER {
				continue
			}
			vt, ok := get_index_value_of_type(c, m, key_type, allow_string_fallback)
			if !ok {
				return ct.TYPE_NONE, false
			}
			vals[val_len] = vt
			val_len += 1
		}
		if val_len == 0 {
			return ct.TYPE_NONE, false
		}
		res, _ := ct.make_union(&c.store, vals[:val_len])
		return res, true
	}
	if h.kind == .Intersection {
		inter := ct.store_intersection(&c.store, obj_t)
		if inter == nil || len(inter.types) == 0 {
			return ct.TYPE_NONE, false
		}
		m_stack: [16]ct.Type_Id = ---
		members, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
		defer if m_heap {
			delete(members, c.heap_alloc)
		}
		if len(members) != len(inter.types) {
			c.oom = true
			return ct.TYPE_NONE, false
		}
		v_stack: [16]ct.Type_Id = ---
		vals, v_heap := _stack_or_heap_alloc(ct.Type_Id, v_stack[:], len(members), c.heap_alloc)
		defer if v_heap {
			delete(vals, c.heap_alloc)
		}
		if len(vals) != len(members) {
			c.oom = true
			return ct.TYPE_NONE, false
		}
		is_num_key := (ct.store_flags(&c.store, key_type) & ct.TYPE_FLAGS_NUMBER_LIKE) != {}
		val_len := 0
		first_allow_fallback := allow_string_fallback && !is_num_key
		any_has_index_info := false
		for m in members {
			if vt, ok := get_index_value_of_type(c, m, key_type, first_allow_fallback); ok {
				vals[val_len] = vt
				val_len += 1
			} else if is_num_key && allow_string_fallback && !any_has_index_info {
				mh := ct.store_header(&c.store, m)
				if mh != nil && mh.kind == .Object {
					if mobj := ct.store_object(&c.store, m); mobj != nil {
						if (.Reference in mh.object_flags) && (.Members_Resolved not_in mh.object_flags) && mobj.target != ct.TYPE_NONE {
							if tobj := ct.store_object(&c.store, mobj.target); tobj != nil {
								is_live := (.Members_Resolving in ct.store_object_flags(&c.store, mobj.target)) && tobj.members_id == ct.MEMBERS_ID_NONE
								idxs := member_builder_live_index_infos(c, mobj.target) if is_live else ct.object_index_infos(&c.store, tobj)
								if len(idxs) > 0 {
									any_has_index_info = true
								}
							}
						} else {
							is_live := (.Members_Resolving in ct.store_object_flags(&c.store, m)) && mobj.members_id == ct.MEMBERS_ID_NONE
							idxs := member_builder_live_index_infos(c, m) if is_live else ct.object_index_infos(&c.store, mobj)
							if len(idxs) > 0 {
								any_has_index_info = true
							}
						}
					}
				} else {
					any_has_index_info = true
				}
			}
		}
		if val_len == 0 && any_has_index_info && is_num_key && allow_string_fallback {
			for m in members {
				if vt, ok := get_index_value_of_type(c, m, key_type, true); ok {
					vals[val_len] = vt
					val_len += 1
				}
			}
		}
		if val_len == 0 {
			return ct.TYPE_NONE, false
		}
		if val_len == 1 {
			return vals[0], true
		}
		res, _ := ct.make_intersection(&c.store, vals[:val_len])
		return res, true
	}
	if h.kind == .Conditional {
		if c.eval_depth < MAX_EVAL_DEPTH {
			if bc := _get_conditional_apparent_constraint(c, obj_t); bc != ct.TYPE_NONE && bc != obj_t {
				c.eval_depth += 1
				defer c.eval_depth -= 1
				return get_index_value_of_type(c, bc, key_type, allow_string_fallback)
			}
		}
		return ct.TYPE_NONE, false
	}
	if h.kind != .Object {
		apparent := get_apparent_type(c, obj_t)
		if apparent != obj_t && apparent != ct.TYPE_NONE {
			return get_index_value_of_type(c, apparent, key_type, allow_string_fallback)
		}
		return ct.TYPE_NONE, false
	}

	// Lazy index-signature lookup for unmaterialized generic `Type_Reference`s and lazy instantiated anonymous objects!
	if ((.Reference in h.object_flags) || (.Instantiated in h.object_flags)) && (.Members_Resolved not_in h.object_flags) {
		is_ref := .Reference in h.object_flags
		if ref_obj := ct.store_object(&c.store, obj_t); ref_obj != nil && ref_obj.target != ct.TYPE_NONE && (is_ref || ref_obj.mapper != ct.MAPPER_ID_NONE) {
			target := ref_obj.target
			anon_mapper := ref_obj.mapper
			ensure_object_members_resolved(c, target)
			if raw_val, ok := get_index_value_of_type(c, target, key_type, allow_string_fallback); ok {
				mapper := _get_or_create_ref_mapper(c, obj_t, target) if is_ref else anon_mapper
				if mapper != ct.MAPPER_ID_NONE {
					return instantiate_type(c, raw_val, mapper), true
				}
				return raw_val, true
			}
			return ct.TYPE_NONE, false
		}
	}

	ensure_object_members_resolved(c, obj_t)
	obj := ct.store_object(&c.store, obj_t)
	is_live_resolving := obj != nil && (.Members_Resolving in ct.store_object_flags(&c.store, obj_t)) && obj.members_id == ct.MEMBERS_ID_NONE
	obj_idxs := member_builder_live_index_infos(c, obj_t) if is_live_resolving else ct.object_index_infos(&c.store, obj)
	if obj == nil || len(obj_idxs) == 0 {
		return ct.TYPE_NONE, false
	}

	kf := ct.store_flags(&c.store, key_type)
	want_num := (kf & ct.TYPE_FLAGS_NUMBER_LIKE) != {}
	want_str := (kf & (ct.TYPE_FLAGS_STRING_LIKE | ct.Type_Flags{.Any})) != {}
	want_sym := (kf & ct.TYPE_FLAGS_ES_SYMBOL_LIKE) != {}

	if want_num {
		for ii in obj_idxs {
			if ii.key_type == ct.TYPE_NUMBER {
				return ii.value_type, true
			}
		}
		if allow_string_fallback {
			for ii in obj_idxs {
				if ii.key_type == ct.TYPE_STRING {
					return ii.value_type, true
				}
			}
		}
	}
	if want_str {
		for ii in obj_idxs {
			if ii.key_type == ct.TYPE_STRING {
				return ii.value_type, true
			}
		}
	}
	if want_sym {
		for ii in obj_idxs {
			if ii.key_type == ct.TYPE_ES_SYMBOL {
				return ii.value_type, true
			}
		}
	}
	// Exact / assignable index key fallback (e.g. template literal index sig).
	idx_count := len(obj_idxs)
	for i in 0 ..< idx_count {
		idx := member_builder_live_index_infos(c, obj_t)[i] if is_live_resolving else ct.object_index_infos(&c.store, ct.store_object(&c.store, obj_t))[i]
		if !allow_string_fallback && want_num && idx.key_type == ct.TYPE_STRING {
			continue
		}
		if is_type_assignable_to(c, key_type, idx.key_type) {
			return idx.value_type, true
		}
	}
	return ct.TYPE_NONE, false
}

// Strip `.Fresh_Literal` from object literals (so `const obj = { a: 1 }` does not trigger
// excess-property checks when passed around) while PRESERVING `.Fresh_Literal` on primitive
// literals (so `const C = 123; let x = C;` widens `x` to `number`, matching TS `getWidenedLiteralType`).
@(private = "package", require_results)
_strip_fresh_objects_only :: proc(c: ^Checker, id: ct.Type_Id) -> ct.Type_Id {
	h := ct.store_header(&c.store, id)
	if h == nil {
		return id
	}
	if h.kind == .Object {
		if .Fresh_Literal in h.object_flags {
			return ct.get_regular_type(&c.store, id)
		}
		return id
	}
	if h.kind == .Union {
		u := ct.store_union(&c.store, id)
		if u == nil || len(u.types) == 0 {
			return id
		}
		has_fresh_lit := false
		has_fresh_obj := false
		for m in u.types {
			mh := ct.store_header(&c.store, m)
			if mh == nil || (.Fresh_Literal not_in mh.object_flags) {
				continue
			}
			if mh.kind == .Literal {
				has_fresh_lit = true
			} else if mh.kind == .Object {
				has_fresh_obj = true
			}
		}
		if !has_fresh_lit {
			return ct.get_regular_type(&c.store, id)
		}
		if !has_fresh_obj {
			return id
		}
		parts_stack: [16]ct.Type_Id = ---
		parts, parts_heap := _stack_or_heap_copy(u.types, parts_stack[:], c.heap_alloc)
		defer if parts_heap {
			delete(parts, c.heap_alloc)
		}
		for m, i in parts {
			mh := ct.store_header(&c.store, m)
			if mh != nil && mh.kind == .Object && (.Fresh_Literal in mh.object_flags) {
				parts[i] = ct.get_regular_type(&c.store, m)
			}
		}
		res, _ := ct.make_union(&c.store, parts)
		return res
	}
	return id
}

// Widen `.Unique_Symbol` (and `.Unique_Symbol` union constituents) to `symbol` for
// mutable bindings / expando property assignments when RHS is not a type assertion (P2).
@(private = "package", require_results)
widen_unique_symbols :: proc(c: ^Checker, id: ct.Type_Id) -> ct.Type_Id {
	if id < ct.TYPE_FIRST_DYNAMIC {
		return id
	}
	h := ct.store_header(&c.store, id)
	if h == nil {
		return id
	}
	if h.kind == .Unique_Symbol {
		return ct.TYPE_ES_SYMBOL
	}
	if h.kind == .Union {
		u := ct.store_union(&c.store, id)
		if u == nil || len(u.types) == 0 {
			return id
		}
		has_unique := false
		for m in u.types {
			if ct.store_kind(&c.store, m) == .Unique_Symbol {
				has_unique = true
				break
			}
		}
		if !has_unique {
			return id
		}
		parts_stack: [16]ct.Type_Id = ---
		parts, parts_heap := _stack_or_heap_copy(u.types, parts_stack[:], c.heap_alloc)
		defer if parts_heap {
			delete(parts, c.heap_alloc)
		}
		if len(parts) != len(u.types) {
			return id
		}
		for m, i in parts {
			if ct.store_kind(&c.store, m) == .Unique_Symbol {
				parts[i] = ct.TYPE_ES_SYMBOL
			}
		}
		res, _ := ct.make_union(&c.store, parts)
		return res
	}
	return id
}

@(private = "package", require_results)
_expr_is_type_assertion :: proc "contextless" (expr: ast.Expr) -> bool {
	if expr == nil {
		return false
	}
	#partial switch _ in ast.expr_without_parens(expr) {
	case ^ast.Ts_As_Expr, ^ast.Ts_Type_Assertion, ^ast.Ts_Satisfies_Expr:
		return true
	}
	return false
}

// Widen fresh literals (and unions of fresh literals) to their base primitives.
@(require_results)
widen_fresh_type :: proc(c: ^Checker, id: ct.Type_Id) -> ct.Type_Id {
	if !c.opts.strict_null_checks && (id == ct.TYPE_NULL || id == ct.TYPE_UNDEFINED) {
		return ct.TYPE_ANY
	}
	h := ct.store_header(&c.store, id)
	if h == nil {
		return id
	}
	if h.kind == .Literal {
		if .Enum_Literal in h.flags {
			if lit := ct.store_literal(&c.store, id); lit != nil && lit.enum_parent != binder.SYMBOL_ID_NONE {
				return get_declared_type_of_symbol(c, lit.enum_parent)
			}
		}
		return ct.widen_fresh_literal_type(&c.store, id)
	}
	if h.kind == .Object && (.Fresh_Literal in h.object_flags) {
		return ct.get_regular_type(&c.store, id)
	}
	if h.kind == .Tuple && !c.opts.strict_null_checks {
		if tup := ct.store_tuple(&c.store, id); tup != nil && len(tup.elem_types) > 0 {
			has_nullish := false
			for el in tup.elem_types {
				if el == ct.TYPE_NULL || el == ct.TYPE_UNDEFINED {
					has_nullish = true
					break
				}
			}
			if has_nullish {
				elems_stack: [8]ct.Type_Id = ---
				elems, elems_heap := _stack_or_heap_copy(tup.elem_types, elems_stack[:], c.heap_alloc)
				defer if elems_heap {
					delete(elems, c.heap_alloc)
				}
				if len(elems) == len(tup.elem_types) {
					for el, i in elems {
						if el == ct.TYPE_NULL || el == ct.TYPE_UNDEFINED {
							elems[i] = ct.TYPE_ANY
						}
					}
					res, err := ct.make_tuple_type(&c.store, elems, tup.elem_flags, tup.elem_names, tup.is_readonly)
					if err == nil {
						return res
					}
				}
			}
		}
	}
	if h.kind == .Union {
		u := ct.store_union(&c.store, id)
		if u == nil || len(u.types) == 0 {
			return id
		}
		changed := false
		parts_stack: [16]ct.Type_Id = ---
		parts, parts_heap := _stack_or_heap_copy(u.types, parts_stack[:], c.heap_alloc)
		defer if parts_heap {
			delete(parts, c.heap_alloc)
		}
		all_nullish := true
		for m in parts {
			if m != ct.TYPE_NULL && m != ct.TYPE_UNDEFINED {
				all_nullish = false
				break
			}
		}
		if !c.opts.strict_null_checks && all_nullish {
			return ct.TYPE_ANY
		}
		for m, i in parts {
			if !c.opts.strict_null_checks && (m == ct.TYPE_NULL || m == ct.TYPE_UNDEFINED) {
				continue
			}
			wm := widen_fresh_type(c, m)
			if wm != m {
				changed = true
			}
			parts[i] = wm
		}
		if !changed {
			return id
		}
		res, _ := ct.make_union(&c.store, parts)
		return res
	}
	return id
}

// Return true iff class `derived_sym` is the same as or inherits from `base_sym`.
@(private = "package", require_results)
_is_class_derived_from :: proc(c: ^Checker, derived_sym, base_sym: binder.Symbol_Id) -> bool {
	if derived_sym == binder.SYMBOL_ID_NONE || base_sym == binder.SYMBOL_ID_NONE {
		return false
	}
	d := binder.get_canonical_symbol(c.pb, derived_sym)
	b := binder.get_canonical_symbol(c.pb, base_sym)
	if d == b {
		return true
	}
	cur := d
	for _ in 0 ..< 32 {
		inst := get_declared_type_of_symbol(c, cur)
		ensure_object_members_resolved(c, inst)
		obj := ct.store_object(&c.store, inst)
		bases := ct.object_base_types(&c.store, obj)
		if obj == nil || len(bases) == 0 {
			return false
		}
		next_sym := binder.SYMBOL_ID_NONE
		for bt in bases {
			bh := ct.store_header(&c.store, bt)
			if bh != nil && bh.symbol != binder.SYMBOL_ID_NONE {
				bc := binder.get_canonical_symbol(c.pb, bh.symbol)
				if bc == b {
					return true
				}
				if next_sym == binder.SYMBOL_ID_NONE {
					next_sym = bc
				}
			}
		}
		if next_sym == binder.SYMBOL_ID_NONE || next_sym == cur {
			return false
		}
		cur = next_sym
	}
	return false
}

// =============================================================================
// Phase 4B: Polymorphic `this`, Evolving Arrays & Wildcard Ambient Helpers
// =============================================================================

// Create a fresh evolving array type (`Object_Flag.Evolving_Array`) backed by `Array<any>`.
// Mutation sites (`arr.push(...)`, `arr[0] = ...`) accept any element type, while read sites
// run CFA over `Flow_Flag.Array_Mutation` nodes to compute the evolved element union!
@(private = "package", require_results)
make_evolving_array_type :: proc(c: ^Checker) -> ct.Type_Id {
	_ensure_globals_cached(c)
	target_sym := c.global_array_sym
	target_type := ct.TYPE_NONE
	if target_sym != binder.SYMBOL_ID_NONE {
		target_type = get_declared_type_of_symbol(c, target_sym)
	} else {
		target_type = _get_or_create_fallback_array_target(c, false)
	}
	th := ct.store_header(&c.store, target_type)
	tobj := ct.store_object(&c.store, target_type)
	sym_id := th.symbol if th != nil else binder.SYMBOL_ID_NONE
	name := tobj.name if tobj != nil else c.atom_array

	obj_id, err := ct.make_object_type(&c.store, {.Reference, .Evolving_Array}, sym_id, name)
	if err != nil {
		return make_array_type(c, ct.TYPE_ANY, false)
	}
	ct.store_object(&c.store, obj_id).target = target_type
	single_arg := [1]ct.Type_Id{ct.TYPE_ANY}
	if a_err := ct.object_set_type_args(&c.store, obj_id, single_arg[:]); a_err != nil {
		return make_array_type(c, ct.TYPE_ANY, false)
	}
	_ = ct.object_set_evolving_element(&c.store, obj_id, ct.TYPE_AUTO)
	return obj_id
}

@(private = "package", require_results)
_is_empty_array_literal :: proc "contextless" (expr: ast.Expr) -> bool {
	if expr == nil {
		return false
	}
	arr, is_arr := ast.expr_without_parens(expr).(^ast.Array_Expr)
	return is_arr && arr != nil && len(arr.elements) == 0
}

// Collect `obj_id.this_type` and all inherited base `this_type`s into `out` (deduplicated).
// Note: for `.Reference` views created by `get_type_with_this_argument`, `obj.this_type` stores
// the replacement `thisArgument` rather than a declared polymorphic `this_type` parameter, so
// we only collect `obj.this_type` on non-Reference declarations.
@(private = "package")
_collect_hierarchy_this_types :: proc(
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
	if (.Reference not_in h.object_flags) && obj.this_type != ct.TYPE_NONE {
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
		_collect_hierarchy_this_types(c, obj.target, out, depth + 1)
	}
	for bt in ct.object_base_types(&c.store, obj) {
		_collect_hierarchy_this_types(c, bt, out, depth + 1)
	}
}

// Wide collector (`cap == 32`) for deep diamond class/interface hierarchies (e.g. Zod v4).
@(private = "package")
_collect_hierarchy_this_types_wide :: proc(
	c: ^Checker,
	obj_id: ct.Type_Id,
	out: ^[dynamic; 32]ct.Type_Id,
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
	if (.Reference not_in h.object_flags) && obj.this_type != ct.TYPE_NONE {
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
		_collect_hierarchy_this_types_wide(c, obj.target, out, depth + 1)
	}
	for bt in ct.object_base_types(&c.store, obj) {
		_collect_hierarchy_this_types_wide(c, bt, out, depth + 1)
	}
}

// Substitute any polymorphic `this_type` from `owner_obj_id`'s class/interface hierarchy with
// `receiver_t` on `prop` (fast zero-alloc skip when `prop` does not mention any `this_type`).
@(private = "file", require_results)
_instantiate_prop_this_types :: proc(
	c: ^Checker,
	prop: ct.Prop_Info,
	owner_obj_id: ct.Type_Id,
	receiver_t: ct.Type_Id,
) -> ct.Prop_Info {
	if prop.type_id < ct.TYPE_FIRST_DYNAMIC && prop.write_type_id < ct.TYPE_FIRST_DYNAMIC {
		return prop
	}
	// Fast 1-bit skip when `owner_obj_id` is already known to have NO polymorphic `this`!
	owner_flags := ct.store_object_flags(&c.store, owner_obj_id)
	if (.Polymorphic_This_Checked in owner_flags) && (.Has_Polymorphic_This not_in owner_flags) {
		return prop
	}
	// O(1)-cached skip: `this_type` is a Type_Parameter, so any property type without free
	// type variables (primitives, literals, string[], non-generic objects/methods) can NEVER
	// mention a hierarchy `this_type` — skip scanning `owner_obj_id` completely!
	// Also check generic method call/construct signature type-parameter constraints (`<T extends this>`).
	has_r_tv := _type_may_mention_free_this_type(c, prop.type_id)
	has_w_tv := prop.write_type_id != ct.TYPE_NONE && _type_may_mention_free_this_type(c, prop.write_type_id)
	if !has_r_tv && !has_w_tv {
		return prop
	}
	// Compute & cache `.Polymorphic_This_Checked` / `.Has_Polymorphic_This` on `owner_obj_id`
	// once so the 99.5% of interfaces/classes without polymorphic `this` skip in 1 bit forever!
	if (.Polymorphic_This_Checked not_in owner_flags) && !_object_mentions_hierarchy_this(c, owner_obj_id) {
		return prop
	}
	this_tps: [dynamic; 32]ct.Type_Id
	_collect_hierarchy_this_types_wide(c, owner_obj_id, &this_tps)
	if len(this_tps) == 0 {
		return prop
	}
	// If all hierarchy this_types already equal receiver_t, nothing to substitute!
	if len(this_tps) == 1 && this_tps[0] == receiver_t {
		return prop
	}
	needs_r := has_r_tv && _type_contains_any_target(c, prop.type_id, this_tps[:], 0)
	needs_w := has_w_tv && _type_contains_any_target(c, prop.write_type_id, this_tps[:], 0)
	if !needs_r && !needs_w {
		return prop
	}
	targets: [32]ct.Type_Id = ---
	for i in 0 ..< len(this_tps) {
		targets[i] = receiver_t
	}
	mapper, err := ct.make_array_mapper(&c.store, this_tps[:], targets[:len(this_tps)])
	if err != nil || mapper == ct.MAPPER_ID_NONE {
		return prop
	}
	out := prop
	if needs_r {
		if rh := ct.store_header(&c.store, prop.type_id); rh != nil {
			rh.object_flags += {.Contains_Type_Variables_Computed, .Contains_Type_Variables}
		}
		out.type_id = instantiate_type(c, prop.type_id, mapper)
	}
	if needs_w {
		if wh := ct.store_header(&c.store, prop.write_type_id); wh != nil {
			wh.object_flags += {.Contains_Type_Variables_Computed, .Contains_Type_Variables}
		}
		out.write_type_id = instantiate_type(c, prop.write_type_id, mapper)
	}
	return out
}

// Fast check for whether `tid` could contain a free `this_type` — either directly via
// `could_contain_type_variables` OR inside a generic method's `sig.type_params` constraint/default
// (e.g. `check<TProp extends this>(prop: TProp): boolean`).
@(private = "file", require_results)
_type_may_mention_free_this_type :: proc(c: ^Checker, tid: ct.Type_Id) -> bool {
	if tid < ct.TYPE_FIRST_DYNAMIC {
		return false
	}
	if could_contain_type_variables(c, tid) {
		return true
	}
	h := ct.store_header(&c.store, tid)
	if h == nil || h.kind != .Object || (.Reference in h.object_flags) || (.Class in h.object_flags) || (.Interface in h.object_flags) {
		return false
	}
	obj := ct.store_object(&c.store, tid)
	if obj == nil {
		return false
	}
	for sid in ct.object_call_sigs(&c.store, obj) {
		if _sig_tparams_have_type_vars(c, sid) {
			return true
		}
	}
	for sid in ct.object_construct_sigs(&c.store, obj) {
		if _sig_tparams_have_type_vars(c, sid) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_sig_tparams_have_type_vars :: proc(c: ^Checker, sid: ct.Sig_Id) -> bool {
	sig := ct.store_signature(&c.store, sid)
	if sig == nil || len(sig.type_params) == 0 {
		return false
	}
	for tp_id in sig.type_params {
		if tp := ct.store_type_param(&c.store, tp_id); tp != nil {
			if (tp.constraint != ct.TYPE_NONE && could_contain_type_variables(c, tp.constraint)) ||
				(tp.default_type != ct.TYPE_NONE && could_contain_type_variables(c, tp.default_type)) {
				return true
			}
		}
	}
	return false
}

@(private = "file", require_results)
_mapper_targets_contain_any_target :: proc(
	c: ^Checker,
	mapper_id: ct.Mapper_Id,
	targets: []ct.Type_Id,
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
		return _type_contains_any_target(c, ct.Type_Id(m.b), targets, depth + 1, visited)
	case .Array:
		tgts := ct.store_type_list(&c.store, ct.Type_List_Id(m.b))
		for t in tgts {
			if _type_contains_any_target(c, t, targets, depth + 1, visited) {
				return true
			}
		}
		return false
	case .Merged, .Composite:
		return _mapper_targets_contain_any_target(c, ct.Mapper_Id(m.a), targets, depth + 1, visited) ||
			_mapper_targets_contain_any_target(c, ct.Mapper_Id(m.b), targets, depth + 1, visited)
	}
	return false
}

@(private = "file", require_results)
_type_contains_any_target :: proc(
	c: ^Checker,
	tid: ct.Type_Id,
	targets: []ct.Type_Id,
	depth: int,
	visited: ^_Type_Visit_Set = nil,
) -> bool {
	if tid < ct.TYPE_FIRST_DYNAMIC || depth >= 16 {
		return false
	}
	for t in targets {
		if tid == t {
			return true
		}
	}
	h := ct.store_header(&c.store, tid)
	if h == nil {
		return false
	}
	#partial switch h.kind {
	case .Intrinsic, .Literal, .Unique_Symbol, .Type_Parameter:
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
	#partial switch h.kind {
	case .Union:
		if u := ct.store_union(&c.store, tid); u != nil {
			for m in u.types {
				if _type_contains_any_target(c, m, targets, depth + 1, v) {
					return true
				}
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, tid); inter != nil {
			for m in inter.types {
				if _type_contains_any_target(c, m, targets, depth + 1, v) {
					return true
				}
			}
		}
	case .Tuple:
		if tup := ct.store_tuple(&c.store, tid); tup != nil {
			for el in tup.elem_types {
				if _type_contains_any_target(c, el, targets, depth + 1, v) {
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
				if _type_contains_any_target(c, a, targets, depth + 1, v) {
					return true
				}
			}
			return false
		}
		// Only inspect anonymous objects / callable method wrappers (not nominal classes/interfaces).
		if (.Class in h.object_flags) || (.Interface in h.object_flags) {
			return false
		}
		if (.Instantiated in h.object_flags) && (.Members_Resolved not_in h.object_flags) && obj.target != ct.TYPE_NONE {
			return _type_contains_any_target(c, obj.target, targets, depth + 1, v) ||
				_mapper_targets_contain_any_target(c, obj.mapper, targets, depth + 1, v)
		}
		for sid in ct.object_call_sigs(&c.store, obj) {
			if sig := ct.store_signature(&c.store, sid); sig != nil {
				for tp_id in sig.type_params {
					if tp := ct.store_type_param(&c.store, tp_id); tp != nil {
						if tp.constraint != ct.TYPE_NONE && _type_contains_any_target(c, tp.constraint, targets, depth + 1, v) {
							return true
						}
						if tp.default_type != ct.TYPE_NONE && _type_contains_any_target(c, tp.default_type, targets, depth + 1, v) {
							return true
						}
					}
				}
				if _type_contains_any_target(c, sig.return_type, targets, depth + 1, v) {
					return true
				}
				if sig.this_param != ct.TYPE_NONE && _type_contains_any_target(c, sig.this_param, targets, depth + 1, v) {
					return true
				}
				if sig.predicate.type_id != ct.TYPE_NONE && _type_contains_any_target(c, sig.predicate.type_id, targets, depth + 1, v) {
					return true
				}
				for p in sig.params {
					if _type_contains_any_target(c, p.type_id, targets, depth + 1, v) {
						return true
					}
				}
			}
		}
		for sid in ct.object_construct_sigs(&c.store, obj) {
			if sig := ct.store_signature(&c.store, sid); sig != nil {
				for tp_id in sig.type_params {
					if tp := ct.store_type_param(&c.store, tp_id); tp != nil {
						if tp.constraint != ct.TYPE_NONE && _type_contains_any_target(c, tp.constraint, targets, depth + 1, v) {
							return true
						}
						if tp.default_type != ct.TYPE_NONE && _type_contains_any_target(c, tp.default_type, targets, depth + 1, v) {
							return true
						}
					}
				}
				if _type_contains_any_target(c, sig.return_type, targets, depth + 1, v) {
					return true
				}
				for p in sig.params {
					if _type_contains_any_target(c, p.type_id, targets, depth + 1, v) {
						return true
					}
				}
			}
		}
		for p in ct.object_props(&c.store, obj) {
			if _type_contains_any_target(c, p.type_id, targets, depth + 1, v) {
				return true
			}
			if p.write_type_id != ct.TYPE_NONE && p.write_type_id != p.type_id &&
				_type_contains_any_target(c, p.write_type_id, targets, depth + 1, v) {
				return true
			}
		}
		for ii in ct.object_index_infos(&c.store, obj) {
			if _type_contains_any_target(c, ii.key_type, targets, depth + 1, v) ||
				_type_contains_any_target(c, ii.value_type, targets, depth + 1, v) {
				return true
			}
		}
	case .Index:
		if idx := ct.store_index_type(&c.store, tid); idx != nil {
			return _type_contains_any_target(c, idx.target, targets, depth + 1, v)
		}
	case .Indexed_Access:
		if ia := ct.store_indexed_access(&c.store, tid); ia != nil {
			return _type_contains_any_target(c, ia.object_type, targets, depth + 1, v) ||
				_type_contains_any_target(c, ia.index_type, targets, depth + 1, v)
		}
	case .Conditional:
		if cd := ct.store_conditional(&c.store, tid); cd != nil {
			if cd.mapper != ct.MAPPER_ID_NONE && _mapper_targets_contain_any_target(c, cd.mapper, targets, depth + 1, v) {
				return true
			}
			if _type_contains_any_target(c, cd.check_type, targets, depth + 1, v) ||
				_type_contains_any_target(c, cd.extends_type, targets, depth + 1, v) ||
				_type_contains_any_target(c, cd.true_type, targets, depth + 1, v) ||
				_type_contains_any_target(c, cd.false_type, targets, depth + 1, v) {
				return true
			}
			// Lazy AST branches (`true_type == TYPE_NONE || false_type == TYPE_NONE`): check
			// syntactically whether any target `this_type` is referenced inside `cd.decl`!
			if (cd.true_type == ct.TYPE_NONE || cd.false_type == ct.TYPE_NONE) && _has_real_decl(cd.decl) {
				for tgt in targets {
					if is_type_param_possibly_referenced(c, tgt, cd.decl) {
						return true
					}
				}
			}
			return false
		}
	case .Mapped:
		if md := ct.store_mapped(&c.store, tid); md != nil {
			if md.mapper != ct.MAPPER_ID_NONE && _mapper_targets_contain_any_target(c, md.mapper, targets, depth + 1, v) {
				return true
			}
			return _type_contains_any_target(c, md.constraint_type, targets, depth + 1, v) ||
				(md.name_type != ct.TYPE_NONE && _type_contains_any_target(c, md.name_type, targets, depth + 1, v)) ||
				_type_contains_any_target(c, md.template_type, targets, depth + 1, v)
		}
	case .Template_Literal:
		if tpl := ct.store_template_literal(&c.store, tid); tpl != nil {
			for et in tpl.types {
				if _type_contains_any_target(c, et, targets, depth + 1, v) {
					return true
				}
			}
		}
	case .String_Mapping:
		if sm := ct.store_string_mapping(&c.store, tid); sm != nil {
			return _type_contains_any_target(c, sm.target, targets, depth + 1, v)
		}
	case .Substitution:
		if sub := ct.store_substitution(&c.store, tid); sub != nil {
			return _type_contains_any_target(c, sub.base_type, targets, depth + 1, v) ||
				(sub.constraint != ct.TYPE_NONE && _type_contains_any_target(c, sub.constraint, targets, depth + 1, v))
		}
	}
	return false
}

// O(1) 1-bit hot-path test for whether nominal class/interface `target` mentions any
// polymorphic `this_type` from its hierarchy in its resolved members.
@(private = "package", require_results)
_object_has_polymorphic_this :: #force_inline proc(c: ^Checker, target: ct.Type_Id) -> bool {
	if target < ct.TYPE_FIRST_DYNAMIC {
		return false
	}
	flags := ct.store_object_flags(&c.store, target)
	if .Polymorphic_This_Checked in flags {
		return .Has_Polymorphic_This in flags
	}
	return _object_mentions_hierarchy_this(c, target)
}

// Fast cached check: returns true iff nominal class/interface `target` (whose members are resolved)
// mentions any polymorphic `this_type` from its hierarchy in any property, signature, or index info.
// Cached directly on `Type_Header.object_flags` (`.Polymorphic_This_Checked` / `.Has_Polymorphic_This`)
// so 99.5% of interfaces/classes short-circuit in a single bit test!
@(private = "file", require_results)
_object_mentions_hierarchy_this :: proc(c: ^Checker, target: ct.Type_Id) -> bool {
	if target < ct.TYPE_FIRST_DYNAMIC {
		return false
	}
	th := ct.store_header(&c.store, target)
	tobj := ct.store_object(&c.store, target)
	if th == nil || tobj == nil || th.kind != .Object {
		return false
	}
	if .Polymorphic_This_Checked in th.object_flags {
		return .Has_Polymorphic_This in th.object_flags
	}
	// Resolve `target`'s members if not currently mid-resolution so we can accurately cache
	// `false` for flat interfaces/classes (`Entity`, `User`) without creating spurious views!
	if (.Members_Resolved not_in th.object_flags) && (.Members_Resolving not_in th.object_flags) {
		ensure_object_members_resolved(c, target)
		th = ct.store_header(&c.store, target)
		tobj = ct.store_object(&c.store, target)
		if th == nil || tobj == nil {
			return false
		}
		if .Polymorphic_This_Checked in th.object_flags {
			return .Has_Polymorphic_This in th.object_flags
		}
	}
	if .Members_Resolved not_in th.object_flags {
		return tobj.this_type != ct.TYPE_NONE
	}
	// Quick pre-scan before zeroing `this_tps: [dynamic; 32]`: 99% of flat non-generic
	// interfaces/classes (`Entity`, `User`) have zero members containing any type variables!
	has_any_tv := false
	for p in ct.object_props(&c.store, tobj) {
		if _type_may_mention_free_this_type(c, p.type_id) ||
			(p.write_type_id != ct.TYPE_NONE && p.write_type_id != p.type_id && _type_may_mention_free_this_type(c, p.write_type_id)) {
			has_any_tv = true
			break
		}
	}
	if !has_any_tv {
		for sid in ct.object_call_sigs(&c.store, tobj) {
			if _sig_tparams_have_type_vars(c, sid) {
				has_any_tv = true
				break
			}
			if sig := ct.store_signature(&c.store, sid); sig != nil {
				if (sig.this_param != ct.TYPE_NONE && could_contain_type_variables(c, sig.this_param)) ||
					could_contain_type_variables(c, sig.return_type) ||
					(sig.predicate.type_id != ct.TYPE_NONE && could_contain_type_variables(c, sig.predicate.type_id)) {
					has_any_tv = true
					break
				}
				for prm in sig.params {
					if could_contain_type_variables(c, prm.type_id) {
						has_any_tv = true
						break
					}
				}
				if has_any_tv {
					break
				}
			}
		}
	}
	if !has_any_tv {
		for sid in ct.object_construct_sigs(&c.store, tobj) {
			if _sig_tparams_have_type_vars(c, sid) {
				has_any_tv = true
				break
			}
			if sig := ct.store_signature(&c.store, sid); sig != nil {
				if could_contain_type_variables(c, sig.return_type) {
					has_any_tv = true
					break
				}
				for prm in sig.params {
					if could_contain_type_variables(c, prm.type_id) {
						has_any_tv = true
						break
					}
				}
				if has_any_tv {
					break
				}
			}
		}
	}
	if !has_any_tv {
		for ii in ct.object_index_infos(&c.store, tobj) {
			if could_contain_type_variables(c, ii.key_type) || could_contain_type_variables(c, ii.value_type) {
				has_any_tv = true
				break
			}
		}
	}
	if !has_any_tv {
		if h_done := ct.store_header(&c.store, target); h_done != nil {
			h_done.object_flags += {.Polymorphic_This_Checked}
		}
		return false
	}

	this_tps: [dynamic; 32]ct.Type_Id
	_collect_hierarchy_this_types_wide(c, target, &this_tps)
	if len(this_tps) == 0 {
		if h_done := ct.store_header(&c.store, target); h_done != nil {
			h_done.object_flags += {.Polymorphic_This_Checked}
		}
		return false
	}
	tobj = ct.store_object(&c.store, target)
	if tobj == nil {
		return false
	}
	found := false
	for p in ct.object_props(&c.store, tobj) {
		if _type_may_mention_free_this_type(c, p.type_id) && _type_contains_any_target(c, p.type_id, this_tps[:], 0) {
			found = true
			break
		}
		if p.write_type_id != ct.TYPE_NONE && p.write_type_id != p.type_id &&
			_type_may_mention_free_this_type(c, p.write_type_id) &&
			_type_contains_any_target(c, p.write_type_id, this_tps[:], 0) {
			found = true
			break
		}
	}
	if !found {
		for sid in ct.object_call_sigs(&c.store, tobj) {
			if sig := ct.store_signature(&c.store, sid); sig != nil {
				for tp_id in sig.type_params {
					if tp := ct.store_type_param(&c.store, tp_id); tp != nil {
						if (tp.constraint != ct.TYPE_NONE && could_contain_type_variables(c, tp.constraint) && _type_contains_any_target(c, tp.constraint, this_tps[:], 0)) ||
							(tp.default_type != ct.TYPE_NONE && could_contain_type_variables(c, tp.default_type) && _type_contains_any_target(c, tp.default_type, this_tps[:], 0)) {
							found = true
							break
						}
					}
				}
				if found {
					break
				}
				if (sig.this_param != ct.TYPE_NONE && could_contain_type_variables(c, sig.this_param) && _type_contains_any_target(c, sig.this_param, this_tps[:], 0)) ||
					(could_contain_type_variables(c, sig.return_type) && _type_contains_any_target(c, sig.return_type, this_tps[:], 0)) ||
					(sig.predicate.type_id != ct.TYPE_NONE && could_contain_type_variables(c, sig.predicate.type_id) && _type_contains_any_target(c, sig.predicate.type_id, this_tps[:], 0)) {
					found = true
					break
				}
				for prm in sig.params {
					if could_contain_type_variables(c, prm.type_id) && _type_contains_any_target(c, prm.type_id, this_tps[:], 0) {
						found = true
						break
					}
				}
				if found {
					break
				}
			}
		}
	}
	if !found {
		for sid in ct.object_construct_sigs(&c.store, tobj) {
			if sig := ct.store_signature(&c.store, sid); sig != nil {
				for tp_id in sig.type_params {
					if tp := ct.store_type_param(&c.store, tp_id); tp != nil {
						if (tp.constraint != ct.TYPE_NONE && could_contain_type_variables(c, tp.constraint) && _type_contains_any_target(c, tp.constraint, this_tps[:], 0)) ||
							(tp.default_type != ct.TYPE_NONE && could_contain_type_variables(c, tp.default_type) && _type_contains_any_target(c, tp.default_type, this_tps[:], 0)) {
							found = true
							break
						}
					}
				}
				if found {
					break
				}
				if could_contain_type_variables(c, sig.return_type) && _type_contains_any_target(c, sig.return_type, this_tps[:], 0) {
					found = true
					break
				}
				for prm in sig.params {
					if could_contain_type_variables(c, prm.type_id) && _type_contains_any_target(c, prm.type_id, this_tps[:], 0) {
						found = true
						break
					}
				}
				if found {
					break
				}
			}
		}
	}
	if !found {
		for ii in ct.object_index_infos(&c.store, tobj) {
			if (could_contain_type_variables(c, ii.key_type) && _type_contains_any_target(c, ii.key_type, this_tps[:], 0)) ||
				(could_contain_type_variables(c, ii.value_type) && _type_contains_any_target(c, ii.value_type, this_tps[:], 0)) {
				found = true
				break
			}
		}
	}
	if h_done := ct.store_header(&c.store, target); h_done != nil {
		h_done.object_flags += {.Polymorphic_This_Checked}
		if found {
			h_done.object_flags += {.Has_Polymorphic_This}
		}
	}
	return found
}

// Mirror `tsgo`'s `getTypeWithThisArgument(t, thisArgument)`: produce a view of `type_id`
// (generic `Type_Reference`, class/interface, or intersection thereof) where polymorphic `this`
// parameters in `type_id`'s hierarchy are bound to `this_arg` instead of `type_id` itself.
// Used on generic type-argument constraint checks, default constraint checks, and `extends`/`implements`.
@(private = "package", require_results)
get_type_with_this_argument :: proc(
	c: ^Checker,
	type_id: ct.Type_Id,
	this_arg: ct.Type_Id,
	depth: int = 0,
) -> ct.Type_Id {
	if c == nil || type_id < ct.TYPE_FIRST_DYNAMIC || depth >= 8 {
		return type_id
	}
	h := ct.store_header(&c.store, type_id)
	if h == nil {
		return type_id
	}
	if h.kind == .Intersection {
		inter := ct.store_intersection(&c.store, type_id)
		if inter == nil || len(inter.types) == 0 {
			return type_id
		}
		m_stack: [8]ct.Type_Id = ---
		members, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
		if len(members) != len(inter.types) {
			return type_id
		}
		defer if m_heap {
			delete(members, c.heap_alloc)
		}
		changed := false
		for m, i in members {
			nm := get_type_with_this_argument(c, m, this_arg, depth + 1)
			if nm != m {
				members[i] = nm
				changed = true
			}
		}
		if !changed {
			return type_id
		}
		res, err := ct.make_intersection(&c.store, members)
		return res if err == nil else type_id
	}
	if h.kind != .Object {
		return type_id
	}
	obj := ct.store_object(&c.store, type_id)
	if obj == nil {
		return type_id
	}

	is_ref := .Reference in h.object_flags
	target := obj.target if (is_ref && obj.target != ct.TYPE_NONE) else type_id
	th := ct.store_header(&c.store, target)
	tobj := ct.store_object(&c.store, target)
	if th == nil || tobj == nil {
		return type_id
	}
	// Anonymous objects without a class/interface target have no polymorphic `this_type`.
	if !is_ref && (.Class not_in th.object_flags) && (.Interface not_in th.object_flags) {
		return type_id
	}

	// O(1)-cached skip: if `target` does not mention any polymorphic `this_type` in its
	// resolved members, substituting `thisArgument` is a guaranteed identity no-op!
	if !_object_has_polymorphic_this(c, target) {
		return type_id
	}
	// Re-fetch `obj`, `th`, `tobj` because `_object_mentions_hierarchy_this` may have resolved
	// `target`'s members and grown `c.store.headers` / `c.store.objects`!
	obj = ct.store_object(&c.store, type_id)
	th = ct.store_header(&c.store, target)
	tobj = ct.store_object(&c.store, target)
	if obj == nil || th == nil || tobj == nil {
		return type_id
	}

	eff_this := this_arg if this_arg != ct.TYPE_NONE else tobj.this_type
	if eff_this == ct.TYPE_NONE {
		return type_id
	}
	if cached_view, hit := _steady_pair_map_get(&c.variance_cache.this_arg_cache, u32(type_id), u32(eff_this)); hit {
		return cached_view
	}
	if is_ref {
		cur_this := obj.this_type if obj.this_type != ct.TYPE_NONE else type_id
		if cur_this == eff_this {
			return type_id
		}
		target_sym := th.symbol
		target_name := tobj.name
		targs_list := obj.type_args
		view_flags := ct.Object_Flags{.Reference}
		if targs_list != ct.TYPE_LIST_NONE {
			view_flags |= {.Instantiated}
		}
		view_id, v_err := ct.make_object_type(&c.store, view_flags, target_sym, target_name)
		if v_err != nil {
			return type_id
		}
		vobj := ct.store_object(&c.store, view_id)
		vobj.target = target
		vobj.type_args = targs_list
		vobj.this_type = eff_this
		if (.Base_Types_Resolved in ct.store_object_flags(&c.store, target)) ||
			(.Members_Resolved in ct.store_object_flags(&c.store, target)) {
			_ = _get_or_create_ref_mapper(c, view_id, target)
		}
		_steady_pair_map_put(&c.variance_cache.this_arg_cache, u32(type_id), u32(eff_this), view_id)
		return view_id
	}

	// Non-reference class/interface: if `eff_this` already matches its sole `this_type`, no-op.
	if tobj.this_type == eff_this && len(ct.object_base_types(&c.store, tobj)) == 0 {
		return type_id
	}
	target_sym := th.symbol
	target_name := tobj.name
	tparams_list := tobj.type_params
	view_flags := ct.Object_Flags{.Reference}
	if tparams_list != ct.TYPE_LIST_NONE {
		view_flags |= {.Instantiated}
	}
	view_id, v_err := ct.make_object_type(&c.store, view_flags, target_sym, target_name)
	if v_err != nil {
		return type_id
	}
	vobj := ct.store_object(&c.store, view_id)
	vobj.target = target
	vobj.type_args = tparams_list
	vobj.this_type = eff_this
	if (.Base_Types_Resolved in ct.store_object_flags(&c.store, target)) ||
		(.Members_Resolved in ct.store_object_flags(&c.store, target)) {
		_ = _get_or_create_ref_mapper(c, view_id, target)
	}
	_steady_pair_map_put(&c.variance_cache.this_arg_cache, u32(type_id), u32(eff_this), view_id)
	return view_id
}

// When checking `class C implements I` or `interface D extends B`, substitute `I`/`B`'s
// polymorphic `this` directly from its target declaration with `replacement_this` (WITHOUT
// prematurely baking `I`'s `this` to `I` itself first!).
@(private = "package", require_results)
_instantiate_interface_this_for_implements :: proc(
	c: ^Checker,
	iface_t: ct.Type_Id,
	replacement_this: ct.Type_Id,
) -> ct.Type_Id {
	if iface_t == ct.TYPE_NONE || replacement_this == ct.TYPE_NONE {
		return iface_t
	}
	return get_type_with_this_argument(c, iface_t, replacement_this)
}

// Returns `(is_empty, is_fresh)` iff `id` is an empty anonymous object literal `{}`
// (0 properties, 0 call/construct signatures, 0 index signatures) — strictly excluding
// nominal types and type-annotation `{}` (`TYPE_EMPTY_OBJECT`).
@(private = "file", require_results)
_is_empty_object_literal :: proc "contextless" (c: ^Checker, id: ct.Type_Id) -> (is_empty: bool, is_fresh: bool) {
	if id < ct.TYPE_FIRST_DYNAMIC {
		return false, false
	}
	h := ct.store_header(&c.store, id)
	if h == nil || h.kind != .Object {
		return false, false
	}
	if (.Anonymous not_in h.object_flags) || (.Object_Literal not_in h.object_flags) {
		return false, false
	}
	if (.Class in h.object_flags) || (.Interface in h.object_flags) || (.Reference in h.object_flags) {
		return false, false
	}
	obj := ct.store_object(&c.store, id)
	if obj == nil {
		return false, false
	}
	if len(ct.object_props(&c.store, obj)) != 0 ||
		len(ct.object_call_sigs(&c.store, obj)) != 0 ||
		len(ct.object_construct_sigs(&c.store, obj)) != 0 ||
		len(ct.object_index_infos(&c.store, obj)) != 0 {
		return false, false
	}
	return true, (.Fresh_Literal in h.object_flags)
}

// Returns true iff `id` is an object type (or mapped/intersection of object types) whose
// declared properties are ALL optional and has no call/construct signatures (so `{}` is a subtype).
@(private = "file", require_results)
_object_all_props_optional :: proc(c: ^Checker, id: ct.Type_Id) -> bool {
	if id < ct.TYPE_FIRST_DYNAMIC {
		return false
	}
	h := ct.store_header(&c.store, id)
	if h == nil {
		return false
	}
	if h.kind == .Mapped {
		res := resolve_mapped_type(c, id)
		if res != id {
			return _object_all_props_optional(c, res)
		}
		return false
	}
	if h.kind != .Object {
		return false
	}
	ensure_object_members_resolved(c, id)
	obj := ct.store_object(&c.store, id)
	if obj == nil {
		return false
	}
	if len(ct.object_call_sigs(&c.store, obj)) > 0 || len(ct.object_construct_sigs(&c.store, obj)) > 0 {
		return false
	}
	props := ct.object_props(&c.store, obj)
	if len(props) == 0 {
		return false
	}
	for p in props {
		if .Optional not_in p.flags {
			return false
		}
	}
	return true
}

// Rebind method-level generic type parameters whose constraint or default references an outer
// class/interface type parameter (e.g. `Array<T>.filter<S extends T>` instantiated at `T = string | number`
// produces `S' extends string | number` so generic call constraint validation succeeds!).
// Clones into a fresh anonymous object whenever any signature changes so shared generic method
// objects on base classes/interfaces are never mutated in place.
@(private = "package", require_results)
_rebind_instantiated_callable_tparams :: proc(
	c: ^Checker,
	type_id: ct.Type_Id,
	outer_mapper: ct.Mapper_Id,
) -> ct.Type_Id {
	if outer_mapper == ct.MAPPER_ID_NONE || type_id < ct.TYPE_FIRST_DYNAMIC {
		return type_id
	}
	h := ct.store_header(&c.store, type_id)
	if h == nil {
		return type_id
	}
	// Handle optional generic methods (`foo?: <T extends DB>(x: T) => void`, represented as `Callable | undefined`).
	if h.kind == .Union {
		u := ct.store_union(&c.store, type_id)
		if u == nil || len(u.types) == 0 {
			return type_id
		}
		m_stack: [8]ct.Type_Id = ---
		members, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
		defer if m_heap {
			delete(members, c.heap_alloc)
		}
		if len(members) != len(u.types) {
			return type_id
		}
		any_u_changed := false
		for m, i in members {
			nm := _rebind_instantiated_callable_tparams(c, m, outer_mapper)
			if nm != m {
				members[i] = nm
				any_u_changed = true
			}
		}
		if !any_u_changed {
			return type_id
		}
		res, err := ct.make_union(&c.store, members)
		return res if err == nil else type_id
	}
	if h.kind != .Object || (.Class in h.object_flags) || (.Interface in h.object_flags) || (.Reference in h.object_flags) {
		return type_id
	}
	obj := ct.store_object(&c.store, type_id)
	if obj == nil {
		return type_id
	}
	if (.Instantiated in h.object_flags) && (.Members_Resolved not_in h.object_flags) && obj.target != ct.TYPE_NONE {
		if _mapper_ends_with(c, obj.mapper, outer_mapper) {
			return type_id
		}
		target := obj.target
		ensure_object_members_resolved(c, target)
		tobj := ct.store_object(&c.store, target)
		if tobj == nil {
			return type_id
		}
		has_target_generic := false
		for sid in ct.object_call_sigs(&c.store, tobj) {
			if sig := ct.store_signature(&c.store, sid); sig != nil && len(sig.type_params) > 0 {
				has_target_generic = true
				break
			}
		}
		if !has_target_generic {
			for sid in ct.object_construct_sigs(&c.store, tobj) {
				if sig := ct.store_signature(&c.store, sid); sig != nil && len(sig.type_params) > 0 {
					has_target_generic = true
					break
				}
			}
		}
		if !has_target_generic {
			return type_id
		}
		ensure_object_members_resolved(c, type_id)
		obj = ct.store_object(&c.store, type_id)
		if obj == nil {
			return type_id
		}
	}
	obj_calls := ct.object_call_sigs(&c.store, obj)
	obj_ctors := ct.object_construct_sigs(&c.store, obj)
	if len(obj_calls) == 0 && len(obj_ctors) == 0 {
		return type_id
	}

	// Fast O(1) scan: skip completely when no signature has its own type parameters.
	has_generic_sig := false
	for sid in obj_calls {
		if sig := ct.store_signature(&c.store, sid); sig != nil && len(sig.type_params) > 0 {
			has_generic_sig = true
			break
		}
	}
	if !has_generic_sig {
		for sid in obj_ctors {
			if sig := ct.store_signature(&c.store, sid); sig != nil && len(sig.type_params) > 0 {
				has_generic_sig = true
				break
			}
		}
	}
	if !has_generic_sig {
		return type_id
	}

	call_n := len(obj_calls)
	ctor_n := len(obj_ctors)
	call_stack: [8]ct.Sig_Id = ---
	ctor_stack: [8]ct.Sig_Id = ---
	new_calls, calls_heap := _stack_or_heap_copy(obj_calls, call_stack[:], c.heap_alloc)
	new_ctors, ctors_heap := _stack_or_heap_copy(obj_ctors, ctor_stack[:], c.heap_alloc)
	defer {
		if calls_heap {
			delete(new_calls, c.heap_alloc)
		}
		if ctors_heap {
			delete(new_ctors, c.heap_alloc)
		}
	}
	if len(new_calls) != call_n || len(new_ctors) != ctor_n {
		return type_id
	}

	any_changed := false
	for sid, i in new_calls {
		rebound := _rebind_instantiated_sig_tparams(c, sid, outer_mapper)
		if rebound != sid {
			new_calls[i] = rebound
			any_changed = true
		}
	}
	for sid, i in new_ctors {
		rebound := _rebind_instantiated_sig_tparams(c, sid, outer_mapper)
		if rebound != sid {
			new_ctors[i] = rebound
			any_changed = true
		}
	}
	if !any_changed {
		return type_id
	}

	// Clone into a fresh anonymous callable object so shared method objects are never mutated in place!
	src_obj := ct.store_object(&c.store, type_id)
	props_stack: [8]ct.Prop_Info = ---
	idx_stack: [4]ct.Index_Info = ---
	props_snap, props_heap := _stack_or_heap_copy(ct.object_props(&c.store, src_obj), props_stack[:], c.heap_alloc)
	idx_snap, idx_heap := _stack_or_heap_copy(ct.object_index_infos(&c.store, src_obj), idx_stack[:], c.heap_alloc)
	defer {
		if props_heap {
			delete(props_snap, c.heap_alloc)
		}
		if idx_heap {
			delete(idx_snap, c.heap_alloc)
		}
	}

	new_obj_id, err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	if err != nil {
		return type_id
	}
	_ = ct.object_freeze_members(&c.store, new_obj_id, props_snap, new_calls, new_ctors, idx_snap)
	return new_obj_id
}

@(private = "package", require_results)
_rebind_instantiated_sig_tparams :: proc(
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
			// Re-fetch tpd after instantiate_type (store pools may have grown).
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
	// Substitute inter-parameter constraint/default references among `new_tps`.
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
_mapper_ends_with :: proc(c: ^Checker, mapper_id, tail: ct.Mapper_Id) -> bool {
	if mapper_id == tail {
		return true
	}
	cur := mapper_id
	for _ in 0 ..< 16 {
		if cur == ct.MAPPER_ID_NONE {
			return false
		}
		if cur == tail {
			return true
		}
		m := ct.store_mapper(&c.store, cur)
		if m == nil || m.kind != .Composite {
			return false
		}
		cur = ct.Mapper_Id(m.b)
	}
	return false
}

// =============================================================================
// Wave 2 Symbol, Class, Enum, GlobalThis & Signature Helpers
// =============================================================================

// Build (lazily, O(1)) the singleton `typeof globalThis` object type with a readonly `globalThis`
// self-reference; all other global properties are resolved on demand via `lookup_global_this_property`.
@(require_results)
get_global_this_type :: proc(c: ^Checker, sym_id: binder.Symbol_Id = binder.SYMBOL_ID_NONE) -> ct.Type_Id {
	if c.global_this_type_id != ct.TYPE_NONE {
		if sym_id != binder.SYMBOL_ID_NONE && int(sym_id) < len(c.symbol_types) && c.symbol_types[sym_id] == ct.TYPE_NONE {
			c.symbol_types[sym_id] = c.global_this_type_id
		}
		return c.global_this_type_id
	}
	if sym_id != binder.SYMBOL_ID_NONE && int(sym_id) < len(c.symbol_types) && c.symbol_types[sym_id] != ct.TYPE_NONE {
		c.global_this_type_id = c.symbol_types[sym_id]
		return c.global_this_type_id
	}
	obj_id, err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved}, sym_id, c.atom_globalthis)
	if err != nil {
		return ct.TYPE_ANY
	}
	self_prop := [1]ct.Prop_Info{{
		name    = c.atom_globalthis,
		type_id = obj_id,
		symbol  = sym_id,
		flags   = {.Readonly},
	}}
	_ = ct.object_freeze_members(&c.store, obj_id, self_prop[:], nil, nil, nil, nil)
	c.global_this_type_id = obj_id
	if sym_id != binder.SYMBOL_ID_NONE && int(sym_id) < len(c.symbol_types) {
		c.symbol_types[sym_id] = obj_id
	}
	return obj_id
}

@(private = "package", require_results)
is_global_this_type :: #force_inline proc "contextless" (c: ^Checker, type_id: ct.Type_Id) -> bool {
	return type_id != ct.TYPE_NONE && type_id == c.global_this_type_id
}

@(private = "package", require_results)
_is_global_this_symbol :: proc(c: ^Checker, sym_id: binder.Symbol_Id) -> bool {
	if sym_id == binder.SYMBOL_ID_NONE {
		return true
	}
	sym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, sym_id))
	return sym != nil && sym.name == c.atom_globalthis && sym.parent == binder.SYMBOL_ID_NONE && (.Ambient in sym.flags)
}

@(private = "package", require_results)
lookup_global_this_property :: proc(c: ^Checker, prop_name: str.Atom) -> (ct.Prop_Info, bool) {
	return _lookup_global_this_property(c, prop_name)
}

@(private = "file", require_results)
_lookup_global_this_property :: proc(c: ^Checker, prop_name: str.Atom) -> (ct.Prop_Info, bool) {
	pb_atom, ok := lookup_pb_atom(c, atom_str(c, prop_name))
	if !ok {
		return {}, false
	}
	gsym_id, found := binder.symbol_table_pool_get(&c.pb.tables, c.pb.globals, pb_atom)
	if !found {
		return {}, false
	}
	canon := binder.get_canonical_symbol(c.pb, gsym_id)
	gsym := binder.get_symbol(c.pb, canon)
	if gsym == nil || (gsym.flags & binder.SYMBOL_VALUE_MASK) == {} {
		return {}, false
	}
	// ES2019: top-level `let` bindings (`Block_Scoped_Variable` without `Const_Variable`) do NOT create properties on `globalThis`.
	// Note: top-level `const` bindings are kept readonly here to preserve existing `test_handoff_globalthis_*` & `test_w2_globalthis_*` expectations.
	if (.Block_Scoped_Variable in gsym.flags) && (.Const_Variable not_in gsym.flags) &&
		((gsym.flags & (binder.SYMBOL_VALUE_MASK - {.Block_Scoped_Variable, .Const_Variable})) == {}) {
		return {}, false
	}
	gt := get_type_of_symbol(c, canon)
	is_readonly := (.Const_Variable in gsym.flags) || (.Readonly in gsym.flags) || ((gsym.flags & binder.SYMBOL_VARIABLE_MASK) == {})
	pflags: ct.Prop_Flags = {.Readonly} if is_readonly else {}
	return ct.Prop_Info{
		name    = prop_name,
		type_id = gt,
		symbol  = canon,
		flags   = pflags,
	}, true
}

@(private = "package", require_results)
_tuple_has_nullish_widening :: proc(c: ^Checker, id: ct.Type_Id) -> bool {
	h := ct.store_header(&c.store, id)
	if h == nil {
		return false
	}
	if h.kind == .Tuple {
		if tup := ct.store_tuple(&c.store, id); tup != nil {
			for el in tup.elem_types {
				if el == ct.TYPE_ANY || el == ct.TYPE_NULL || el == ct.TYPE_UNDEFINED {
					return true
				}
			}
		}
		return false
	}
	if h.kind == .Union {
		if u := ct.store_union(&c.store, id); u != nil {
			for m in u.types {
				if _tuple_has_nullish_widening(c, m) {
					return true
				}
			}
		}
	}
	return false
}

