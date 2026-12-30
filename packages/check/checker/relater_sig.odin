#+vet explicit-allocators
// Signature relations, type-level relations, deferred homomorphic mapped types, and erased signatures.
package checker

import "core:mem"
import "core:strings"
import "mimir:ast"
import "mimir:str"
import "mimir:syntax"
import binder "mimir_check:binder"
import ct "mimir_check:types"

// =============================================================================
// Signature Relation (Contravariant params / Method Bivariance / Void Return)
// =============================================================================

// Return true iff `tsig` is a TypeScript "top signature": non-generic, no `this` param,
// no type predicate, single unbounded `any` rest parameter (`...args: any[]` / `...args: any`),
// and return type `any` or `unknown`. Every non-abstract signature (or matching abstract ctor)
// is assignable/subtype/comparable to a top signature!
@(private = "file", require_results)
_is_top_signature :: proc(c: ^Checker, tsig: ^ct.Signature) -> bool {
	if tsig == nil {
		return false
	}
	if len(tsig.type_params) != 0 || tsig.this_param != ct.TYPE_NONE || tsig.predicate.kind != .None {
		return false
	}
	if !tsig.has_rest || len(tsig.params) != 1 {
		return false
	}
	if tsig.return_type != ct.TYPE_ANY && tsig.return_type != ct.TYPE_UNKNOWN {
		return false
	}
	rest_t := tsig.params[0].type_id
	if rest_t == ct.TYPE_ANY {
		return true
	}
	if elem, _, is_arr := get_array_element_type(c, rest_t); is_arr {
		return elem == ct.TYPE_ANY
	}
	if ct.store_kind(&c.store, rest_t) == .Tuple {
		if tup := ct.store_tuple(&c.store, rest_t); tup != nil && len(tup.elem_types) == 1 && (.Rest in tup.elem_flags[0]) {
			return _rest_param_elem_type(c, rest_t) == ct.TYPE_ANY
		}
	}
	return false
}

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
		if _is_top_signature(c, tsig0) &&
			!(kind == .Strict_Subtype && tsig0.return_type == ct.TYPE_UNKNOWN && ssig0.return_type == ct.TYPE_ANY) {
			return .True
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
		if t_raw_ret == ct.TYPE_VOID && (kind == .Assignable || kind == .Comparable) {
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
		if t_ret == ct.TYPE_VOID && (kind == .Assignable || kind == .Comparable) {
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

	if kind != .Identity && _is_top_signature(c, &t) {
		if s.is_abstract && !t.is_abstract && kind != .Comparable {
			return .False
		}
		if !(kind == .Strict_Subtype && t.return_type == ct.TYPE_UNKNOWN && s.return_type == ct.TYPE_ANY) {
			return .True
		}
	}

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
			if !inst_ok && kind == .Comparable {
				if erased_id, erased_ok := _instantiate_erased_signature(c, src_sig_id); erased_ok {
					inst_s_id = erased_id
					inst_ok = true
				}
			}
			if inst_ok {
				if inst_s := ct.store_signature(&c.store, inst_s_id); inst_s != nil {
					res_inst := _relate_instantiated_signatures(c, inst_s^, t, kind)
					if res_inst != .False {
						return res_inst
					}
				}
			}
			// Pool X-8: For non-Identity generic-to-generic signatures where `t`'s type-parameter
			// constraints are widened supersets of `s`'s constraints (`s_con <: t_con`) and `t`'s
			// parameters carry an `any`-derived branch (e.g. `Enq<{}>.sendTo <: Enq<any>.sendTo`),
			// match `tsgo`'s `instantiateSignatureInContextOf` without spurious constraint clamping
			// while keeping strict constraint validation for non-`any` / concrete-target signatures.
			if kind != .Identity && kind != .Strict_Subtype && len(t.type_params) > 0 {
				if ssig_orig := ct.store_signature(&c.store, src_sig_id); ssig_orig != nil &&
					len(ssig_orig.type_params) == len(t.type_params) &&
					_sig_params_contain_any_deep(c, &t) &&
					_generic_target_constraints_subsume_source(c, src_sig_id, &t) {
					if inst_nc_id, nc_ok := instantiate_generic_sig_for_target(c, src_sig_id, &t, true, false); nc_ok {
						if inst_nc := ct.store_signature(&c.store, inst_nc_id); inst_nc != nil {
							return _relate_instantiated_signatures(c, inst_nc^, t, kind)
						}
					}
				}
			}
			return .False
		}
	}

	return _relate_instantiated_signatures(c, s, t, kind)
}

@(private = "file", require_results)
_type_has_any_deep :: proc(c: ^Checker, id: ct.Type_Id, depth: int) -> bool {
	if depth >= 10 || id == ct.TYPE_NONE {
		return false
	}
	if id == ct.TYPE_ANY {
		return true
	}
	h := ct.store_header(&c.store, id)
	if h == nil {
		return false
	}
	if .Any in h.flags {
		return true
	}
	#partial switch h.kind {
	case .Union:
		if u := ct.store_union(&c.store, id); u != nil {
			for m in u.types {
				if _type_has_any_deep(c, m, depth + 1) {
					return true
				}
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, id); inter != nil {
			for m in inter.types {
				if _type_has_any_deep(c, m, depth + 1) {
					return true
				}
			}
		}
	case .Tuple:
		if tup := ct.store_tuple(&c.store, id); tup != nil {
			for el in tup.elem_types {
				if _type_has_any_deep(c, el, depth + 1) {
					return true
				}
			}
		}
	case .Conditional:
		if cd := ct.store_conditional(&c.store, id); cd != nil {
			if (cd.mapper != ct.MAPPER_ID_NONE && _mapper_has_any_deep(c, cd.mapper, depth + 1)) ||
				_type_has_any_deep(c, cd.check_type, depth + 1) ||
				_type_has_any_deep(c, cd.extends_type, depth + 1) ||
				_type_has_any_deep(c, cd.true_type, depth + 1) ||
				_type_has_any_deep(c, cd.false_type, depth + 1) {
				return true
			}
		}
	case .Index:
		if idx := ct.store_index_type(&c.store, id); idx != nil {
			return _type_has_any_deep(c, idx.target, depth + 1)
		}
	case .Indexed_Access:
		if ia := ct.store_indexed_access(&c.store, id); ia != nil {
			if _type_has_any_deep(c, ia.object_type, depth + 1) ||
				_type_has_any_deep(c, ia.index_type, depth + 1) {
				return true
			}
		}
	case .Substitution:
		if sub := ct.store_substitution(&c.store, id); sub != nil {
			return _type_has_any_deep(c, sub.base_type, depth + 1) ||
				(sub.constraint != ct.TYPE_NONE && _type_has_any_deep(c, sub.constraint, depth + 1))
		}
	case .Mapped:
		if md := ct.store_mapped(&c.store, id); md != nil {
			if md.resolved_object != ct.TYPE_NONE {
				return _type_has_any_deep(c, md.resolved_object, depth + 1)
			}
			if (md.mapper != ct.MAPPER_ID_NONE && _mapper_has_any_deep(c, md.mapper, depth + 1)) ||
				_type_has_any_deep(c, md.template_type, depth + 1) ||
				_type_has_any_deep(c, md.constraint_type, depth + 1) {
				return true
			}
		}
	case .Object:
		if obj := ct.store_object(&c.store, id); obj != nil {
			for a in ct.object_type_args(&c.store, obj) {
				if _type_has_any_deep(c, a, depth + 1) {
					return true
				}
			}
			if .Members_Resolved in h.object_flags {
				for p in ct.object_props(&c.store, obj) {
					if _type_has_any_deep(c, p.type_id, depth + 1) {
						return true
					}
				}
				for ii in ct.object_index_infos(&c.store, obj) {
					if _type_has_any_deep(c, ii.value_type, depth + 1) {
						return true
					}
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
_mapper_has_any_deep :: proc(c: ^Checker, mapper_id: ct.Mapper_Id, depth: int) -> bool {
	if mapper_id == ct.MAPPER_ID_NONE || depth >= 10 {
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
		return _type_has_any_deep(c, ct.Type_Id(m.b), depth + 1)
	case .Array:
		for t in ct.store_type_list(&c.store, ct.Type_List_Id(m.b)) {
			if _type_has_any_deep(c, t, depth + 1) {
				return true
			}
		}
		return false
	case .Merged, .Composite:
		return _mapper_has_any_deep(c, ct.Mapper_Id(m.a), depth + 1) ||
			_mapper_has_any_deep(c, ct.Mapper_Id(m.b), depth + 1)
	}
	return false
}

@(private = "file", require_results)
_sig_params_contain_any_deep :: proc(c: ^Checker, sig: ^ct.Signature) -> bool {
	if sig == nil {
		return false
	}
	if sig.this_param != ct.TYPE_NONE && _type_has_any_deep(c, sig.this_param, 0) {
		return true
	}
	for p in sig.params {
		if _type_has_any_deep(c, p.type_id, 0) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_generic_target_constraints_subsume_source :: proc(c: ^Checker, src_sig_id: ct.Sig_Id, t: ^ct.Signature) -> bool {
	ssig := ct.store_signature(&c.store, src_sig_id)
	if ssig == nil || t == nil || len(ssig.type_params) != len(t.type_params) || len(t.type_params) == 0 {
		return false
	}
	s_tp_stack: [8]ct.Type_Id = ---
	t_tp_stack: [8]ct.Type_Id = ---
	s_tps, s_heap := _stack_or_heap_copy(ssig.type_params, s_tp_stack[:], c.heap_alloc)
	t_tps, t_heap := _stack_or_heap_copy(t.type_params, t_tp_stack[:], c.heap_alloc)
	defer {
		if s_heap {
			delete(s_tps, c.heap_alloc)
		}
		if t_heap {
			delete(t_tps, c.heap_alloc)
		}
	}
	if len(s_tps) != len(t_tps) {
		return false
	}
	mapper, m_err := ct.make_array_mapper(&c.store, s_tps, t_tps)
	if m_err != nil || mapper == ct.MAPPER_ID_NONE {
		return false
	}
	for i in 0 ..< len(s_tps) {
		s_con := get_type_param_constraint(c, s_tps[i])
		if s_con == ct.TYPE_NONE {
			continue
		}
		t_con := get_type_param_constraint(c, t_tps[i])
		if t_con == ct.TYPE_NONE {
			return false
		}
		inst_s_con := instantiate_type(c, s_con, mapper)
		if !is_type_assignable_to(c, inst_s_con, t_con) {
			return false
		}
	}
	return true
}

// Exact `tsgo` (`relater.go:1891-1914`): returns the effective non-array rest type
// for `sig` (generic type parameter, union of tuples, variadic tuple tail, etc.), or
// `TYPE_NONE` when `sig` has no rest param, has an `Array`/`ReadonlyArray`/`any`/`error`
// rest param, or has a pure fixed/optional tuple rest param.
// Also returns `fixed_param_count`: the number of fixed leading parameters before the
// non-array rest slice.
@(private = "file", require_results)
_relater_get_non_array_rest_type :: proc(c: ^Checker, sig: ^ct.Signature) -> (rest_t: ct.Type_Id, fixed_param_count: int) {
	if !sig.has_rest || len(sig.params) == 0 {
		return ct.TYPE_NONE, len(sig.params)
	}
	raw_rest := sig.params[len(sig.params) - 1].type_id
	if raw_rest == ct.TYPE_NONE || raw_rest == ct.TYPE_ANY || raw_rest == ct.TYPE_ERROR {
		return ct.TYPE_NONE, len(sig.params) - 1
	}
	if _, _, is_arr := get_array_element_type(c, raw_rest); is_arr {
		return ct.TYPE_NONE, len(sig.params) - 1
	}
	// A union containing `any[]` / `readonly any[]` (e.g. `any[] | [any]` from Vitest `TestEachFunction`)
	// is an unbounded `any[]` rest parameter, not a constrained non-array tuple rest.
	if ct.store_kind(&c.store, raw_rest) == .Union {
		if u := ct.store_union(&c.store, raw_rest); u != nil {
			for m in u.types {
				if el, _, is_arr := get_array_element_type(c, m); is_arr && el == ct.TYPE_ANY {
					return ct.TYPE_NONE, len(sig.params) - 1
				}
			}
		}
	}
	if ct.store_kind(&c.store, raw_rest) == .Tuple {
		tup := ct.store_tuple(&c.store, raw_rest)
		if tup == nil || ((.Rest not_in tup.combined_flags) && (.Variadic not_in tup.combined_flags)) {
			return ct.TYPE_NONE, len(sig.params) - 1
		}
		fixed_len := int(tup.fixed_length)
		if fixed_len >= len(tup.elem_types) {
			return ct.TYPE_NONE, len(sig.params) - 1
		}
		tail_elems := tup.elem_types[fixed_len:]
		tail_flags := tup.elem_flags[fixed_len:]
		if len(tail_elems) == 1 && (.Rest in tail_flags[0]) {
			return ct.TYPE_NONE, len(sig.params) - 1 + fixed_len
		}
		te_stack: [16]ct.Type_Id = ---
		tf_stack: [16]ct.Tuple_Elem_Flags = ---
		te_snap, te_heap := _stack_or_heap_copy(tail_elems, te_stack[:], c.heap_alloc)
		tf_snap, tf_heap := _stack_or_heap_copy(tail_flags, tf_stack[:], c.heap_alloc)
		defer {
			if te_heap {
				delete(te_snap, c.heap_alloc)
			}
			if tf_heap {
				delete(tf_snap, c.heap_alloc)
			}
		}
		if len(te_snap) != len(tail_elems) || len(tf_snap) != len(tail_flags) {
			return ct.TYPE_NONE, len(sig.params) - 1
		}
		tail_t, err := ct.make_tuple_type(&c.store, te_snap, tf_snap, nil, tup.is_readonly)
		if err != nil {
			return ct.TYPE_NONE, len(sig.params) - 1
		}
		return tail_t, len(sig.params) - 1 + fixed_len
	}
	return raw_rest, len(sig.params) - 1
}

// Synthesize the parameter tail tuple of `sig` starting at `start_idx` for non-array rest
// tuple comparison in `_relate_instantiated_sig_params`.
@(private = "file", require_results)
_build_sig_param_tail_tuple :: proc(
	c: ^Checker,
	sig: ^ct.Signature,
	start_idx: int,
	non_arr_rest: ct.Type_Id,
	non_arr_fixed: int,
	fixed_total: int,
	unbounded: bool,
	is_readonly: bool,
) -> ct.Type_Id {
	if non_arr_rest != ct.TYPE_NONE && start_idx == non_arr_fixed {
		return non_arr_rest
	}
	limit := non_arr_fixed if non_arr_rest != ct.TYPE_NONE else fixed_total
	fixed_before_rest := len(sig.params) - (1 if sig.has_rest else 0)
	elem_cap := max(limit - start_idx, 0) + 1
	elems_stack: [16]ct.Type_Id = ---
	flags_stack: [16]ct.Tuple_Elem_Flags = ---
	elems: []ct.Type_Id
	flags: []ct.Tuple_Elem_Flags
	use_heap := false
	if elem_cap <= len(elems_stack) {
		elems = elems_stack[:elem_cap]
		flags = flags_stack[:elem_cap]
	} else {
		e_buf, e_err := make([]ct.Type_Id, elem_cap, c.heap_alloc)
		f_buf, f_err := make([]ct.Tuple_Elem_Flags, elem_cap, c.heap_alloc)
		if e_err != nil || f_err != nil {
			if e_buf != nil {
				delete(e_buf, c.heap_alloc)
			}
			if f_buf != nil {
				delete(f_buf, c.heap_alloc)
			}
			return ct.TYPE_NONE
		}
		elems = e_buf
		flags = f_buf
		use_heap = true
	}
	defer if use_heap {
		delete(elems, c.heap_alloc)
		delete(flags, c.heap_alloc)
	}

	n := 0
	for i := start_idx; i < limit; i += 1 {
		el_t := ct.TYPE_NONE
		is_opt := false
		if i < fixed_before_rest {
			p := sig.params[i]
			el_t = p.type_id
			is_opt = p.is_optional
		} else if sig.has_rest && len(sig.params) > 0 {
			rest_t := sig.params[len(sig.params) - 1].type_id
			if ct.store_kind(&c.store, rest_t) == .Tuple {
				el, opt, ok := _tuple_elem_type_at_variadic(c, rest_t, i - fixed_before_rest)
				if !ok {
					break
				}
				el_t = el
				is_opt = opt
			} else {
				el, ok := _sig_param_type_at(c, sig, i)
				if !ok {
					break
				}
				el_t = el
			}
		} else {
			break
		}
		if el_t == ct.TYPE_NONE {
			break
		}
		elems[n] = el_t
		flags[n] = {.Optional} if is_opt else {.Required}
		n += 1
	}
	if non_arr_rest != ct.TYPE_NONE {
		elems[n] = non_arr_rest
		flags[n] = {.Variadic}
		n += 1
	} else if unbounded && len(sig.params) > 0 {
		elems[n] = _rest_param_elem_type(c, sig.params[len(sig.params) - 1].type_id)
		flags[n] = {.Rest}
		n += 1
	}
	tup_t, err := ct.make_tuple_type(&c.store, elems[:n], flags[:n], nil, is_readonly)
	if err != nil {
		return ct.TYPE_NONE
	}
	return tup_t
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

	// Pool P11: Exact `tsgo` non-array rest tuple check (`relater.go:1886-1935`):
	// when either signature has a non-array rest parameter (generic `...args: P`, union of tuples,
	// variadic tuple tail), compare fixed leading params positionally and relate the remaining
	// tail as a tuple against the non-array rest type instead of erasing `P` to its constraint!
	s_non_arr_rest, s_non_arr_fixed := _relater_get_non_array_rest_type(c, s)
	t_non_arr_rest, t_non_arr_fixed := _relater_get_non_array_rest_type(c, t)
	if s_non_arr_rest != ct.TYPE_NONE || t_non_arr_rest != ct.TYPE_NONE {
		s_lead := s_non_arr_fixed if s_non_arr_rest != ct.TYPE_NONE else s_fixed_total
		t_lead := t_non_arr_fixed if t_non_arr_rest != ct.TYPE_NONE else t_fixed_total
		shared_fixed := min(s_lead, t_lead)
		for i in 0 ..< shared_fixed {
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
		if s_non_arr_rest != ct.TYPE_NONE && (t_non_arr_rest == ct.TYPE_NONE || s_non_arr_fixed <= t_non_arr_fixed) {
			// Match `tsgo` `getRestOrAnyTypeAtPosition` (`relater.go:1819-1827`): when `s` has a
			// non-array rest param at index 0 (e.g. `(...args: Parameters<F>) => R`) and `t` is
			// `(...args: any[]) => R`, `t`'s rest type simplifies to `any` rather than `any[]`
			// (while `(...args: unknown[]) => R` and `(x: number, ...args: any[]) => R` still check
			// their tuple tail against `s_non_arr_rest`!).
			if t_non_arr_rest == ct.TYPE_NONE && s_non_arr_fixed == 0 && t_fixed_total == 0 && t_unbounded &&
				t.has_rest && len(t.params) > 0 &&
				_rest_param_elem_type(c, t.params[len(t.params) - 1].type_id) == ct.TYPE_ANY {
				r := _relate_param_types(c, s_non_arr_rest, ct.TYPE_ANY, kind, contravariant)
				if r == .False {
					return .False
				}
				return ct.ternary_and(result, r)
			}
			t_tail := _build_sig_param_tail_tuple(c, t, s_non_arr_fixed, t_non_arr_rest, t_non_arr_fixed, t_fixed_total, t_unbounded, false)
			if t_tail == ct.TYPE_NONE {
				return .False
			}
			r := _relate_param_types(c, s_non_arr_rest, t_tail, kind, contravariant)
			if r == .False {
				return .False
			}
			return ct.ternary_and(result, r)
		}
		// `t` has a non-array rest at `t_non_arr_fixed` (and either `s` has no non-array rest,
		// or `s_non_arr_fixed > t_non_arr_fixed`). Fewer params in `s` is always allowed when
		// `s` has no extra params past `t_non_arr_fixed`!
		if s_non_arr_rest != ct.TYPE_NONE || s_unbounded || s_fixed_total > t_non_arr_fixed {
			s_tail := _build_sig_param_tail_tuple(c, s, t_non_arr_fixed, s_non_arr_rest, s_non_arr_fixed, s_fixed_total, s_unbounded, true)
			if s_tail == ct.TYPE_NONE {
				return .False
			}
			r := _relate_param_types(c, s_tail, t_non_arr_rest, kind, contravariant)
			if r == .False {
				return .False
			}
			return ct.ternary_and(result, r)
		}
		return result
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

	// Return type check: `void` target return type accepts ANY source return type in Assignable & Comparable!
	if t.return_type == ct.TYPE_VOID && (kind == .Assignable || kind == .Comparable) {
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
	r2 := _relate_types(c, src_param, tgt_param, kind, false)
	if r2 != .False {
		return r2
	}
	// Exact `tsgo` `SignatureCheckModeBivariantCallback` (`relater.go:1601-1645`):
	// when relating two single-call-signature callback parameters of a method (e.g. `Array.reduce`),
	// callback params relate covariantly (`src_cb_param <: tgt_cb_param`) and callback return types
	// relate bivariantly (`src_cb_ret <: tgt_cb_ret || tgt_cb_ret <: src_cb_ret`).
	if len(c.relater.maybe_keys) > saved_maybe {
		resize(&c.relater.maybe_keys, saved_maybe)
	}
	c.relater.had_unreliable_cutoff = saved_unreliable
	if r_cb := _relate_bivariant_callback_params(c, src_param, tgt_param, kind); r_cb != .False {
		return r_cb
	}
	return .False
}

@(private = "file", require_results)
_get_single_call_sig_of_object :: proc(c: ^Checker, t: ct.Type_Id) -> (ct.Sig_Id, bool) {
	if t == ct.TYPE_NONE || ct.store_kind(&c.store, t) != .Object {
		return ct.SIG_ID_NONE, false
	}
	ensure_object_members_resolved(c, t)
	obj := ct.store_object(&c.store, t)
	if obj == nil {
		return ct.SIG_ID_NONE, false
	}
	calls := ct.object_call_sigs(&c.store, obj)
	if len(calls) != 1 || len(ct.object_props(&c.store, obj)) != 0 ||
		len(ct.object_construct_sigs(&c.store, obj)) != 0 || len(ct.object_index_infos(&c.store, obj)) != 0 {
		return ct.SIG_ID_NONE, false
	}
	return calls[0], true
}

@(private = "file", require_results)
_relate_bivariant_callback_params :: proc(
	c: ^Checker,
	src_param, tgt_param: ct.Type_Id,
	kind: Relation_Kind,
) -> ct.Ternary {
	s_sid, s_ok := _get_single_call_sig_of_object(c, src_param)
	t_sid, t_ok := _get_single_call_sig_of_object(c, tgt_param)
	if !s_ok || !t_ok {
		return .False
	}
	ssig := ct.store_signature(&c.store, s_sid)
	tsig := ct.store_signature(&c.store, t_sid)
	if ssig == nil || tsig == nil || len(ssig.type_params) > 0 || len(tsig.type_params) > 0 {
		return .False
	}
	if ssig.predicate.kind != .None || tsig.predicate.kind != .None {
		return .False
	}
	s := ssig^
	t := tsig^
	// Compare `targetSig` against `sourceSig` (flipped, matching `relater.go:1601`):
	// - Arity: `t` cannot require more params than `s` provides.
	t_min, t_fixed, t_unb := _sig_effective_arity(c, &t)
	_, s_fixed, s_unb := _sig_effective_arity(c, &s)
	if !s_unb && t_min > s_fixed {
		return .False
	}
	// - Callback parameters: `s_p <: t_p` (contravariant in `t -> s` = covariant in outer method!).
	result := ct.Ternary.True
	check_len := max(t_fixed, s_fixed)
	if !t_unb {
		check_len = min(check_len, t_fixed)
	}
	for i in 0 ..< check_len {
		tp_t, tok := _sig_param_type_at(c, &t, i)
		sp_t, sok := _sig_param_type_at(c, &s, i)
		if !tok || !sok {
			break
		}
		r := _relate_types(c, sp_t, tp_t, kind, false)
		if r == .False {
			return .False
		}
		result = ct.ternary_and(result, r)
	}
	if t_unb && s_unb && len(t.params) > 0 && len(s.params) > 0 {
		t_rest := _rest_param_elem_type(c, t.params[len(t.params) - 1].type_id)
		s_rest := _rest_param_elem_type(c, s.params[len(s.params) - 1].type_id)
		r := _relate_types(c, s_rest, t_rest, kind, false)
		if r == .False {
			return .False
		}
		result = ct.ternary_and(result, r)
	}
	// - Callback return type: bivariant (`t.return_type <: s.return_type` OR `s.return_type <: t.return_type`).
	if s.return_type == ct.TYPE_VOID && (kind == .Assignable || kind == .Comparable) {
		return result
	}
	saved_m := len(c.relater.maybe_keys)
	saved_u := c.relater.had_unreliable_cutoff
	rr := _relate_types(c, t.return_type, s.return_type, kind, false)
	if rr == .False {
		if len(c.relater.maybe_keys) > saved_m {
			resize(&c.relater.maybe_keys, saved_m)
		}
		c.relater.had_unreliable_cutoff = saved_u
		rr = _relate_types(c, s.return_type, t.return_type, kind, false)
	}
	if rr == .False {
		return .False
	}
	return ct.ternary_and(result, rr)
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
	if rest_type == ct.TYPE_NEVER {
		return ct.TYPE_NEVER
	}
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
// Type-Level Relations (Template Literals, String Mappings, Mapped, Conditional, Index)
// =============================================================================

@(private = "package", require_results)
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
		saved_unreliable := c.relater.had_unreliable_cutoff
		c.relater.had_unreliable_cutoff = false
		_, _ = append(&c.relater.active_deferred, key)
		_relater_push_pair(c, source, target)
		res := _relate_type_level_deferred(c, source, target, sk, tk, kind, check_excess, in_target_intersection)
		_relater_pop_pair(c)
		_ = pop(&c.relater.active_deferred)
		branch_unreliable := c.relater.had_unreliable_cutoff

		if res == .Maybe {
			c.relater.had_unreliable_cutoff = saved_unreliable || branch_unreliable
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
		} else {
			c.relater.had_unreliable_cutoff = saved_unreliable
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
	// Unilateral mapped nesting cutoff: if we reach 6 levels of nesting for the same
	// mapped type on either source or target, assume it is an infinitely expanding
	// recursive mapped type and bail out with `.Maybe`.
	if sk == .Mapped && is_deeply_nested_type(c, source, c.relater.source_stack[:], 6, _relater_source_keys(&c.relater)) {
		c.relater.had_unreliable_cutoff = true
		c.variance_cache.active_reliability |= u8(ct.Relation_Result.Reports_Unreliable)
		return .Maybe
	}
	if tk == .Mapped && is_deeply_nested_type(c, target, c.relater.target_stack[:], 6, _relater_target_keys(&c.relater)) {
		c.relater.had_unreliable_cutoff = true
		c.variance_cache.active_reliability |= u8(ct.Relation_Result.Reports_Unreliable)
		return .Maybe
	}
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
					// Pool P3-J: General homomorphic mapped source `{ [P in keyof S]: Template(P) } <: target`
					// holds whenever `S <: target` AND `Template(P) <: target[P]` (or `S[P]`),
					// covering `Unwrap<T & Record<any, any>> <: T` and `{ [P in keyof S]: any } <: T`!
					if hom_src == ct.TYPE_NONE && s_md.template_type != ct.TYPE_NONE && s_md.type_param != ct.TYPE_NONE {
						if s_src, _, s_ok := _get_homomorphic_mapped_source(c, source); s_ok &&
							s_src != source && s_src != ct.TYPE_NONE {
							s_tmpl := instantiate_type(c, s_md.template_type, s_md.mapper)
							if s_tmpl != ct.TYPE_NONE && s_tmpl != ct.TYPE_ERROR {
								saved_maybe := len(c.relater.maybe_keys)
								saved_unreliable := c.relater.had_unreliable_cutoff
								if r_src := _relate_types(c, s_src, target, kind, false); r_src != .False {
									r_tmpl := ct.Ternary.False
									if s_tmpl == ct.TYPE_ANY || s_tmpl == ct.TYPE_NEVER {
										r_tmpl = .True
									} else {
										t_prop := eval_indexed_access_type(c, target, s_md.type_param)
										if t_prop != ct.TYPE_NONE && t_prop != ct.TYPE_ERROR {
											r_tmpl = _relate_types(c, s_tmpl, t_prop, kind, false)
										}
										if r_tmpl == .False && s_src != target {
											s_prop := eval_indexed_access_type(c, s_src, s_md.type_param)
											if s_prop != ct.TYPE_NONE && s_prop != ct.TYPE_ERROR && s_prop != ct.TYPE_ANY {
												r_tmpl = _relate_types(c, s_tmpl, s_prop, kind, false)
											}
										}
									}
									if r_tmpl != .False {
										return ct.ternary_and(r_src, r_tmpl)
									}
								}
								if len(c.relater.maybe_keys) > saved_maybe {
									resize(&c.relater.maybe_keys, saved_maybe)
								}
								c.relater.had_unreliable_cutoff = saved_unreliable
							}
						}
					}
					// Pool P5 (Part A): General non-optional, non-remapped mapped source `{ [P in K]: V }`
					// assigned to a generic/instantiable target (e.g. `Record<keyof T, never> <: T`):
					// holds when `keyof target <: K` AND `V <: target[P]`!
					if tk == .Type_Parameter || tk == .Indexed_Access || tk == .Conditional || tk == .Substitution {
						saved_maybe := len(c.relater.maybe_keys)
						saved_unreliable := c.relater.had_unreliable_cutoff
						if r := _relate_mapped_origin_to_generic_target(c, source, target, kind); r != .False {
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
		base_mapped := _eval_homomorphic_mapped_base_constraint(c, source, target)
		if base_mapped != ct.TYPE_NONE && base_mapped != source {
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
		// Cluster X-C: General mapped base constraint (`get_mapped_base_constraint`), e.g. when a
		// deferred mapped type reduces to a non-`.Mapped` base object/record/union constraint.
		// Soundness: skip `optional_mod == .Remove` (`-?`) because `Required<P>` is NOT covariant
		// in `P`'s base constraint (`Required<{}>` is not assignable to `Required<Partial<Base>>`).
		if kind != .Identity {
			if smd_bc := ct.store_mapped(&c.store, source); smd_bc != nil && smd_bc.optional_mod != .Remove {
				if base_m := get_mapped_base_constraint(c, source); base_m != source && base_m != base_mapped &&
					base_m != ct.TYPE_NONE && base_m != ct.TYPE_ERROR && base_m != ct.TYPE_UNKNOWN &&
					ct.store_kind(&c.store, base_m) != .Mapped {
					saved_maybe := len(c.relater.maybe_keys)
					saved_unreliable := c.relater.had_unreliable_cutoff
					if r := _relate_types(c, base_m, target, kind, false, in_target_intersection = in_target_intersection); r != .False {
						return r
					}
					if len(c.relater.maybe_keys) > saved_maybe {
						resize(&c.relater.maybe_keys, saved_maybe)
					}
					c.relater.had_unreliable_cutoff = saved_unreliable
				}
			}
		}
		// Homomorphic mapped type over an intersection (`Required<Update<Base, P>> <: Base`,
		// `Required<Update<T, { a: "hi" }>> <: Base`, etc.) where `optional_mod != .Add`.
		if kind != .Identity && tk == .Object {
			saved_maybe := len(c.relater.maybe_keys)
			saved_unreliable := c.relater.had_unreliable_cutoff
			if r := _relate_homomorphic_mapped_intersection_to_object(c, source, target, kind); r != .False {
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
			// Pool P4: Deferred generic mapped source <: all-optional weak object target (e.g.
			// `Partial<S<F>> <: { x?: number; y?: string }` or `{ [K in keyof S<F>]-?: any } <: { x?: any; y?: any }`).
			// Generic/deferred mapped sources are exempt from weak-type rejection (`!isGenericObjectType` in `tsgo`):
			// verify every target property known on `source` has a compatible value type.
			if r := _relate_deferred_mapped_to_all_optional_object(c, source, target, kind); r != .False {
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
				keys_remapped := t_md.name_type != ct.TYPE_NONE
				t_tmpl := instantiate_type(c, t_md.template_type, t_md.mapper)
				// 1. Direct identity `{ [P in Q]: S[P] }` (without key remapping or `-?`).
				if t_md.optional_mod != .Remove && !keys_remapped && ct.store_kind(&c.store, t_tmpl) == .Indexed_Access {
					if tia := ct.store_indexed_access(&c.store, t_tmpl); tia != nil &&
						tia.object_type == source && tia.index_type == t_md.type_param {
						return .True
					}
				}
				t_con_inst := instantiate_type(c, t_md.constraint_type, t_md.mapper)
				t_keys_eff := instantiate_type(c, t_md.name_type, t_md.mapper) if keys_remapped else t_con_inst
				// Cluster X-D: A mapped type over a `never`-constrained key domain can only ever
				// instantiate to `{}` — relate `source` directly to `ct.TYPE_EMPTY_OBJECT`!
				if t_con_inst == ct.TYPE_NEVER || t_keys_eff == ct.TYPE_NEVER ||
					(t_keys_eff != ct.TYPE_NONE && get_base_constraint_type(c, t_keys_eff) == ct.TYPE_NEVER) ||
					(t_con_inst != ct.TYPE_NONE && t_con_inst != t_keys_eff && get_base_constraint_type(c, t_con_inst) == ct.TYPE_NEVER) {
					return _relate_types(c, source, ct.TYPE_EMPTY_OBJECT, kind, false, in_target_intersection = in_target_intersection)
				}
				if t_md.optional_mod != .Remove {
					// 2 & 3. Non-mapped source against deferred mapped target.
					if sk != .Mapped {
						t_keys := t_keys_eff
						include_opt := t_md.optional_mod == .Add
						keys_ok := include_opt
						if !keys_ok {
							if !keys_remapped {
								if tidx := ct.store_index_type(&c.store, t_keys); tidx != nil && tidx.target == source {
									keys_ok = true
								}
							}
							if !keys_ok {
								// Pool P5 (Part B): A concrete `.Object` whose matching keys come ONLY
								// from an index signature (e.g. `{ [x: string]: T }` from `{ [k]: v }`)
								// MUST NOT satisfy a non-optional generic mapped target (`Record<K, T>`),
								// unless `source` originated from a materialized mapped type (e.g. `Record<string, T>`).
								src_keys := ct.TYPE_NONE
								skip_index_sig_keys := false
								if sk == .Object {
									if orig_m, has_orig := _steady_type_map_get(&c.mapped_homomorphic_src, source); !has_orig || orig_m == ct.TYPE_NONE {
										s_owner, _ := _obj_shape_owner(c, source)
										if sobj := ct.store_object(&c.store, s_owner); sobj != nil && len(ct.object_index_infos(&c.store, sobj)) > 0 {
											skip_index_sig_keys = true
											s_props := ct.object_props(&c.store, sobj)
											if len(s_props) > 0 {
												k_stack: [16]ct.Type_Id = ---
												k_buf, k_heap := _stack_or_heap_alloc(ct.Type_Id, k_stack[:], len(s_props), c.heap_alloc)
												defer if k_heap {
													delete(k_buf, c.heap_alloc)
												}
												kn := 0
												for sp_i in s_props {
													if .Optional in sp_i.flags {
														continue
													}
													pstr := atom_str(c, sp_i.name)
													if sym_t, is_sym := _unique_symbol_type_from_key_str(pstr); is_sym {
														k_buf[kn] = sym_t
														kn += 1
													} else if lit_t, l_err := ct.make_string_literal(&c.store, sp_i.name, pstr); l_err == nil && lit_t != ct.TYPE_NONE {
														k_buf[kn] = lit_t
														kn += 1
													}
												}
												if kn > 0 {
													src_keys, _ = ct.make_union(&c.store, k_buf[:kn])
												}
											}
										}
									}
								}
								if !skip_index_sig_keys {
									src_keys = eval_keyof_type(c, source)
								}
								if src_keys != ct.TYPE_NONE && _relate_types(c, t_keys, src_keys, kind, false) != .False {
									keys_ok = true
								}
							}
						}
						if keys_ok {
							non_null_tmpl := _strip_nullable_for_mapped_tmpl(c, t_tmpl)
							matched_ia_param := false
							if !keys_remapped && ct.store_kind(&c.store, non_null_tmpl) == .Indexed_Access {
								if tia := ct.store_indexed_access(&c.store, non_null_tmpl); tia != nil && tia.index_type == t_md.type_param {
									matched_ia_param = true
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
							}
							if !matched_ia_param {
								if t_tmpl == ct.TYPE_UNKNOWN || t_tmpl == ct.TYPE_ANY {
									return .True
								}
								if !keys_remapped && t_md.type_param != ct.TYPE_NONE {
									eff_p := t_md.type_param
									if t_keys != ct.TYPE_NONE && t_keys != get_type_param_constraint(c, t_md.type_param) {
										if sub_p, sub_err := ct.make_substitution_type(&c.store, t_md.type_param, t_keys, false); sub_err == nil && sub_p != ct.TYPE_NONE {
											eff_p = sub_p
										}
									}
									if ia_t, ia_err := ct.make_indexed_access_type(&c.store, source, eff_p); ia_err == nil && ia_t != ct.TYPE_NONE {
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
		// Empty or partial-matching concrete object assignable to optional mapped types
		// (e.g. `{}` <: `Partial<T>`, `{ base: ["err"] }` <: `{ readonly [K in keyof D | "base"]?: string[] }`).
		if kind == .Assignable && sk == .Object {
			if tmd := ct.store_mapped(&c.store, target); tmd != nil && tmd.optional_mod == .Add {
				t_md := tmd^
				ensure_object_members_resolved(c, source)
				if sobj := ct.store_object(&c.store, source); sobj != nil {
					s_props := ct.object_props(&c.store, sobj)
					s_calls := ct.object_call_sigs(&c.store, sobj)
					s_ctors := ct.object_construct_sigs(&c.store, sobj)
					s_idxs := ct.object_index_infos(&c.store, sobj)
					if len(s_props) == 0 && len(s_calls) == 0 && len(s_ctors) == 0 && len(s_idxs) == 0 {
						return .True
					}
					if len(s_props) > 0 && len(s_calls) == 0 && len(s_ctors) == 0 && len(s_idxs) == 0 &&
						t_md.name_type == ct.TYPE_NONE && t_md.constraint_type != ct.TYPE_NONE {
						p_stack: [16]ct.Prop_Info = ---
						p_copy, p_heap := _stack_or_heap_copy(s_props, p_stack[:], c.heap_alloc)
						defer if p_heap {
							delete(p_copy, c.heap_alloc)
						}
						if len(p_copy) == len(s_props) {
							t_con := t_md.constraint_type
							all_ok := true
							for sp_info in p_copy {
								pname := atom_str(c, sp_info.name)
								k_lit, k_err := ct.make_string_literal(&c.store, sp_info.name, pname)
								if k_err != nil || k_lit == ct.TYPE_NONE || !is_type_assignable_to(c, k_lit, t_con) {
									all_ok = false
									break
								}
								prop_tgt := substitute_indexed_mapped_type(c, target, k_lit)
								if prop_tgt == ct.TYPE_NONE {
									all_ok = false
									break
								}
								sp_t := sp_info.type_id
								if .Optional in sp_info.flags && c.opts.strict_null_checks {
									sp_t, _ = ct.make_union2(&c.store, sp_t, ct.TYPE_UNDEFINED)
								}
								if _relate_types(c, sp_t, prop_tgt, kind, false) == .False {
									all_ok = false
									break
								}
							}
							if all_ok {
								return .True
							}
						}
					}
				}
			}
		}
	}

	// 5. Conditional types: try evaluating, structural deferred comparison, or base constraint (`true | false`)!
	// Unilateral conditional nesting cutoff: if we reach 6 levels of nesting for the same
	// conditional type on either source or target, assume it is an infinitely expanding
	// recursive conditional type and bail out with `.Maybe`.
	if sk == .Conditional && is_deeply_nested_type(c, source, c.relater.source_stack[:], 6, _relater_source_keys(&c.relater)) {
		c.relater.had_unreliable_cutoff = true
		c.variance_cache.active_reliability |= u8(ct.Relation_Result.Reports_Unreliable)
		return .Maybe
	}
	if tk == .Conditional && is_deeply_nested_type(c, target, c.relater.target_stack[:], 6, _relater_target_keys(&c.relater)) {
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
		if simp := get_simplified_conditional_type(c, source); simp != source && simp != ct.TYPE_NONE {
			saved_maybe := len(c.relater.maybe_keys)
			saved_unreliable := c.relater.had_unreliable_cutoff
			if r := _relate_types(c, simp, target, kind, false, in_target_intersection = in_target_intersection); r != .False {
				return r
			}
			if len(c.relater.maybe_keys) > saved_maybe {
				resize(&c.relater.maybe_keys, saved_maybe)
			}
			c.relater.had_unreliable_cutoff = saved_unreliable
		}
		// 5a. O(1)-cached resolved base constraint (distributive conditional constraint +
		//     recursive nested conditional reduction with least-fixed-point cycle guard!).
		//     When `tk == .Conditional` and `base_c == TYPE_UNKNOWN`, still relate `unknown`
		//     against `target` so `unknown <: unknown && unknown <: unknown` succeeds in O(1).
		base_c := get_conditional_base_constraint(c, source)
		if base_c != source && base_c != ct.TYPE_NONE && (base_c != ct.TYPE_UNKNOWN || tk == .Conditional) {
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
			if base_c != ct.TYPE_UNKNOWN {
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
		// 5c. Distributive `Exclude<X, E>` (`X extends E ? never : X`) with a concrete/non-instantiable
		//     exclusion `E` (e.g. `Exclude<TP[K], undefined>` where `base(TP[K]) = Logic | undefined`):
		//     soundly filter out union members of `base(X)` assignable to `E` (`Logic | undefined -> Logic`).
		if kind != .Identity && kind != .Comparable && !cond_has_infer {
			saved_maybe := len(c.relater.maybe_keys)
			saved_unreliable := c.relater.had_unreliable_cutoff
			if r_excl := _relate_distributive_exclude_conditional(c, source, target, kind, in_target_intersection); r_excl != .False {
				return r_excl
			}
			if len(c.relater.maybe_keys) > saved_maybe {
				resize(&c.relater.maybe_keys, saved_maybe)
			}
			c.relater.had_unreliable_cutoff = saved_unreliable
		}
		// 5d. General branch-by-branch fallback for deferred conditionals without `infer` params:
		//     if BOTH the narrowed true branch AND false branch independently relate to `target`
		//     (e.g. `K extends keyof TP ? ({} extends Pick<TP, K> ? TD[K] | Exclude<TP[K], undefined> : Exclude<TP[K], undefined>) : TD[K]`
		//     against `Logic`), then the conditional soundly relates to `target`!
		//     Cycle protection is already active via `_relate_type_level`'s `active_deferred`/`source_stack`.
		if kind != .Identity && kind != .Comparable && !cond_has_infer && len(c.relater.source_stack) < 6 {
			saved_maybe := len(c.relater.maybe_keys)
			saved_unreliable := c.relater.had_unreliable_cutoff
			t_br := get_conditional_true_type(c, source)
			if t_br != ct.TYPE_NONE && t_br != source {
				c.relater.had_unreliable_cutoff = false
				rt := _relate_types(c, t_br, target, kind, false, in_target_intersection = in_target_intersection)
				rt_unreliable := c.relater.had_unreliable_cutoff
				if rt != .False && !rt_unreliable && len(c.relater.source_stack) < 6 {
					f_br := get_conditional_false_type(c, source)
					if f_br != ct.TYPE_NONE && f_br != source {
						rf := _relate_types(c, f_br, target, kind, false, in_target_intersection = in_target_intersection)
						if rf != .False {
							c.relater.had_unreliable_cutoff = saved_unreliable || c.relater.had_unreliable_cutoff
							return ct.ternary_and(rt, rf)
						}
					}
				}
			}
			if len(c.relater.maybe_keys) > saved_maybe {
				resize(&c.relater.maybe_keys, saved_maybe)
			}
			c.relater.had_unreliable_cutoff = saved_unreliable
		}
	}
	if tk == .Conditional {
		resolved := eval_conditional_type(c, target)
		if resolved != target && resolved != ct.TYPE_NONE {
			return _relate_types(c, source, resolved, kind, check_excess, in_target_intersection = in_target_intersection)
		}
		if simp := get_simplified_conditional_type(c, target); simp != target && simp != ct.TYPE_NONE {
			saved_maybe := len(c.relater.maybe_keys)
			saved_unreliable := c.relater.had_unreliable_cutoff
			if r := _relate_types(c, source, simp, kind, check_excess, in_target_intersection = in_target_intersection); r != .False {
				return r
			}
			if len(c.relater.maybe_keys) > saved_maybe {
				resize(&c.relater.maybe_keys, saved_maybe)
			}
			c.relater.had_unreliable_cutoff = saved_unreliable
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
			// Instantiate `t_false` lazily ONLY if `t_true` succeeds, skip when `source` is an instantiation
			// of the same conditional declaration, and guard recursive/deep `infer`-bearing targets
			// (e.g. `ts-pattern` `InvertPattern`) while preserving non-recursive `infer` targets
			// (e.g. `kysely` `ExtractRow<N>`, `radashi` `MappedOutput<TMapping, TInput>`).
			tc := ct.store_conditional(&c.store, target)
			same_cond_decl := false
			if sk == .Conditional && tc != nil && tc.decl != binder.NODE_REF_NONE {
				if sc := ct.store_conditional(&c.store, source); sc != nil && sc.decl == tc.decl {
					same_cond_decl = true
				}
			}
			skip_infer_target := false
			if tc != nil && len(tc.infer_params) > 0 {
				if len(c.relater.target_stack) >= 4 {
					skip_infer_target = true
				} else if tc.decl != binder.NODE_REF_NONE {
					// Walk past trailing identical `target` frames (from source-side reductions
					// such as Step 5a that kept `target` unchanged), then check if `tc.decl`
					// already appears earlier on `target_stack` (recursive conditional with `infer`).
					end_idx := len(c.relater.target_stack)
					for end_idx > 0 && c.relater.target_stack[end_idx - 1] == target {
						end_idx -= 1
					}
					for ti in 0 ..< end_idx {
						prev_t := c.relater.target_stack[ti]
						if ct.store_kind(&c.store, prev_t) == .Conditional {
							if pcd := ct.store_conditional(&c.store, prev_t); pcd != nil && pcd.decl == tc.decl {
								skip_infer_target = true
								break
							}
						}
					}
				}
			}
			if tc != nil && !same_cond_decl && !skip_infer_target {
				t_true := get_conditional_true_type(c, target)
				if t_true != ct.TYPE_NONE && t_true != target {
					rt := _relate_types(c, source, t_true, kind, false, in_target_intersection = in_target_intersection)
					if rt != .False {
						// Exact `tsgo` `relater.go:3585-3597` `skipFalse` for non-distributive `target`
						// conditionals without `infer` params: skip the unreachable false branch when
						// `extends` is `unknown`/`any`, or when `extends` is `never`/`[never]` and
						// `check <: extends` holds via strict subtype with no unreliable cutoff.
						if tc_sf := ct.store_conditional(&c.store, target); tc_sf != nil && !tc_sf.is_distributive && len(tc_sf.infer_params) == 0 {
							sf_data := tc_sf^
							sf_ext := instantiate_type(c, sf_data.extends_type, sf_data.mapper)
							if sf_ext == ct.TYPE_UNKNOWN || sf_ext == ct.TYPE_ANY {
								return rt
							}
							ext_is_never := sf_ext == ct.TYPE_NEVER
							if !ext_is_never && ct.store_kind(&c.store, sf_ext) == .Tuple {
								if tup := ct.store_tuple(&c.store, sf_ext); tup != nil &&
									len(tup.elem_types) == 1 && len(tup.elem_flags) == 1 &&
									(tup.elem_flags[0] & {.Optional, .Rest, .Variadic}) == {} &&
									tup.elem_types[0] == ct.TYPE_NEVER {
									ext_is_never = true
								}
							}
							if ext_is_never {
								sf_chk := instantiate_type(c, sf_data.check_type, sf_data.mapper)
								if sf_chk != ct.TYPE_NONE && sf_chk != ct.TYPE_ERROR {
									saved_maybe := len(c.relater.maybe_keys)
									saved_unreliable := c.relater.had_unreliable_cutoff
									c.relater.had_unreliable_cutoff = false
									chk_sub := _relate_types(c, sf_chk, sf_ext, .Strict_Subtype, false)
									hit_unreliable := c.relater.had_unreliable_cutoff
									if len(c.relater.maybe_keys) > saved_maybe {
										resize(&c.relater.maybe_keys, saved_maybe)
									}
									c.relater.had_unreliable_cutoff = saved_unreliable
									if chk_sub == .True && !hit_unreliable {
										return rt
									}
								}
							}
						}
						t_false := get_conditional_false_type(c, target)
						if t_false != ct.TYPE_NONE && t_false != target {
							rf := _relate_types(c, source, t_false, kind, false, in_target_intersection = in_target_intersection)
							if rf != .False {
								return ct.ternary_and(rt, rf)
							}
						}
						// Exact `tsgo` distributive conditional target rule (`relater.go:3583-3595, 5024`):
						// only accept when `extends_type` is `any` or `unknown` (e.g. `DistributiveNoInfer<TData>`
						// = `TData extends unknown ? NoInfer<TData> : never`), NOT arbitrary `base(C) <: E`.
						if tc2 := ct.store_conditional(&c.store, target); tc2 != nil && tc2.is_distributive && len(tc2.infer_params) == 0 {
							t_data := tc2^
							t_check := instantiate_type(c, t_data.check_type, t_data.mapper)
							t_ext := instantiate_type(c, t_data.extends_type, t_data.mapper)
							ext_flags := ct.store_flags(&c.store, t_ext)
							check_fits_ext := (ext_flags & ct.Type_Flags{.Any, .Unknown}) != {}
							// Pool P9c: do NOT short-circuit `T extends unknown ? Unresolved<T> : never`
							// (`t_true == TYPE_ERROR`) to `.True` for non-error/non-any sources!
							if check_fits_ext && t_check != ct.TYPE_NONE &&
								!(t_true == ct.TYPE_ERROR && source != ct.TYPE_ERROR && source != ct.TYPE_ANY) {
								if rc := _relate_types(c, source, t_check, kind, false); rc != .False {
									return ct.ternary_and(rc, rt)
								}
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
		if is_deeply_nested_type(c, target, c.relater.target_stack[:], 6, _relater_target_keys(&c.relater)) {
			c.relater.had_unreliable_cutoff = true
			c.variance_cache.active_reliability |= u8(ct.Relation_Result.Reports_Unreliable)
			return .Maybe
		}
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
			if ti_k == .Conditional && is_deeply_nested_type(c, ti_target, c.relater.target_stack[:], 6, _relater_target_keys(&c.relater)) {
				c.relater.had_unreliable_cutoff = true
				c.variance_cache.active_reliability |= u8(ct.Relation_Result.Reports_Unreliable)
				return .Maybe
			}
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
				if imm_keys != ct.TYPE_NONE && imm_keys != ct.TYPE_NEVER && imm_keys != ct.TYPE_ERROR && imm_keys != target {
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
					if base_keys != ct.TYPE_NONE && base_keys != ct.TYPE_NEVER && base_keys != ct.TYPE_ERROR && base_keys != target {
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
	if sk == .Indexed_Access && is_deeply_nested_type(c, source, c.relater.source_stack[:], 6, _relater_source_keys(&c.relater)) {
		c.relater.had_unreliable_cutoff = true
		c.variance_cache.active_reliability |= u8(ct.Relation_Result.Reports_Unreliable)
		return .Maybe
	}
	if tk == .Indexed_Access && is_deeply_nested_type(c, target, c.relater.target_stack[:], 6, _relater_target_keys(&c.relater)) {
		c.relater.had_unreliable_cutoff = true
		c.variance_cache.active_reliability |= u8(ct.Relation_Result.Reports_Unreliable)
		return .Maybe
	}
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
		has_usable_base := base_ia != source && base_ia != ct.TYPE_NONE && base_ia != ct.TYPE_UNKNOWN
		if has_usable_base {
			if r := _relate_types(c, base_ia, target, kind, false); r != .False {
				return r
			}
			if base_with_this := get_type_with_this_argument(c, base_ia, source); base_with_this != base_ia {
				if r := _relate_types(c, base_with_this, target, kind, false); r != .False {
					return r
				}
			}
		}
		if sia := ct.store_indexed_access(&c.store, source); sia != nil && ct.store_kind(&c.store, sia.object_type) == .Mapped {
			s_obj := sia.object_type
			s_idx := sia.index_type
			// One-step mapped template substitution (`{ [P in K]: F<P> }[I]` -> `F<I>`):
			// `base_ia` aggressively widens `F<I>` (e.g. conditionals / nested indexed accesses),
			// so relate the un-reduced one-step template substitution against `target` first.
			if md := _ensure_mapped_template_populated(c, s_obj); md != nil &&
				md.name_type == ct.TYPE_NONE && md.template_type != ct.TYPE_NONE {
				con := md.constraint_type
				if con != ct.TYPE_NONE && _index_assignable_to_mapped_constraint(c, s_idx, con) {
					if sub := substitute_indexed_mapped_type(c, s_obj, s_idx); sub != ct.TYPE_NONE && sub != source && sub != base_ia {
						saved_maybe := len(c.relater.maybe_keys)
						saved_unreliable := c.relater.had_unreliable_cutoff
						if r := _relate_types(c, sub, target, kind, false); r != .False {
							return r
						}
						if len(c.relater.maybe_keys) > saved_maybe {
							resize(&c.relater.maybe_keys, saved_maybe)
						}
						c.relater.had_unreliable_cutoff = saved_unreliable
					}
				}
			}
			// Distributive mapped indexed access fallback (`Funcs[K] <: Funcs[keyof ArgMap]`):
			// when `source` is `{ [P in ConcreteK]: F<P> }[K]`, also check `Funcs[base_constraint(K)]`!
			if has_usable_base {
				base_idx := get_base_constraint_type(c, s_idx)
				if base_idx != ct.TYPE_NONE && base_idx != s_idx && base_idx != ct.TYPE_UNKNOWN {
					expanded := eval_indexed_access_type(c, s_obj, base_idx)
					if expanded != source && expanded != base_ia && expanded != ct.TYPE_NONE && expanded != ct.TYPE_ERROR {
						return _relate_types(c, expanded, target, kind, false)
					}
				}
			}
		}
		if has_usable_base {
			return .False
		}
	}
	if tk == .Indexed_Access && kind != .Identity {
		// Exact `tsgo` rule (`relater.go:3492`): only unwrap target `T["k"]` to its base-constraint
		// property in Assignable/Comparable (NEVER in Subtype/Strict_Subtype, so narrowing `typeof x === "function"`
		// on `Inner["_input"]` keeps `Inner["_input"] & Function` instead of replacing with bare `Function`!).
		if kind == .Assignable || kind == .Comparable {
			// Do NOT simplify a generic intersection indexed access `(S & State<T>)["a"]`
			// on the target/writing side when a non-trivial intersection contains a type parameter
			// `S` (since `S` may narrow `"a"` on instantiation, e.g. `Pick<S & State<T>, "a">`).
			skip_target_ia_unwrap := false
			if tia := ct.store_indexed_access(&c.store, target); tia != nil && ct.store_kind(&c.store, tia.object_type) == .Intersection {
				if inter := ct.store_intersection(&c.store, tia.object_type); inter != nil && len(inter.types) > 1 {
					has_unconstrained_tp := false
					non_empty := 0
					for m in inter.types {
						if m != ct.TYPE_EMPTY_OBJECT {
							non_empty += 1
						}
						if ct.store_kind(&c.store, m) == .Type_Parameter && get_type_param_constraint(c, m) == ct.TYPE_NONE {
							has_unconstrained_tp = true
						}
					}
					if has_unconstrained_tp && non_empty >= 2 {
						skip_target_ia_unwrap = true
					}
				}
			}
			if !skip_target_ia_unwrap {
				if prop_t, ok := get_concrete_key_property_of_indexed_access(c, target); ok && prop_t != target {
					return _relate_types(c, source, prop_t, kind, check_excess)
				}
				if prop_t, ok := _unwrap_concrete_key_ia_fallback(c, target, 0); ok && prop_t != target {
					return _relate_types(c, source, prop_t, kind, check_excess)
				}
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
		// Deferred `Obj[K]` where `K` has a finite concrete union base constraint (`K extends "a" | "b"`):
		// writing to `Obj[K]` is valid when `source` is assignable to EVERY `Obj[k_i]` (intersection of property types),
		// e.g. `({ a: string } & { b: string })[K]` <- `string`, `{ first?: A[]; second?: B[] }[T]` <- `never[]`.
		if kind == .Assignable {
			if tia := ct.store_indexed_access(&c.store, target); tia != nil {
				t_obj := tia.object_type
				t_idx := tia.index_type
				t_idx_k := ct.store_kind(&c.store, t_idx)
				if t_idx_k == .Type_Parameter || t_idx_k == .Substitution || t_idx_k == .Index {
					base_idx := get_base_constraint_type(c, t_idx)
					if base_idx != ct.TYPE_NONE && base_idx != t_idx && ct.store_kind(&c.store, base_idx) == .Union {
						if bu := ct.store_union(&c.store, base_idx); bu != nil && len(bu.types) > 0 && len(bu.types) <= 32 {
							bm_stack: [32]ct.Type_Id = ---
							bm_copy := bm_stack[:len(bu.types)]
							copy(bm_copy, bu.types)
							all_concrete := true
							for bm in bm_copy {
								if _is_instantiable_type(c, bm) {
									all_concrete = false
									break
								}
							}
							if all_concrete {
								all_ok := true
								any_resolved := false
								for bm in bm_copy {
									prop_t := eval_indexed_access_type(c, t_obj, bm)
									if prop_t == ct.TYPE_NONE || prop_t == ct.TYPE_ERROR || prop_t == target {
										all_ok = false
										break
									}
									any_resolved = true
									if _relate_types(c, source, prop_t, kind, false, in_target_intersection = in_target_intersection) == .False {
										all_ok = false
										break
									}
								}
								if all_ok && any_resolved {
									return .True
								}
							}
						}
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

@(private = "package", require_results)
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

@(private = "package", require_results)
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
	//    CRITICAL SOUNDNESS: when `optional_mod == .Remove` (`Required<P>`), NEVER let `-?` turn
	//    optional properties of `base_src` into required properties (`P extends Partial<Base>` could
	//    be instantiated as `{}`, where `Required<{}> = {}` is NOT assignable to `Base`!).
	if s_kind == .Type_Parameter {
		base_src := get_base_constraint_type(c, s_src)
		if base_src == s_src || base_src == ct.TYPE_NONE || base_src == ct.TYPE_ERROR || base_src == ct.TYPE_UNKNOWN {
			return ct.TYPE_NONE
		}
		mapped_for_base := mapped_id
		if smd_base := ct.store_mapped(&c.store, mapped_id); smd_base != nil && smd_base.optional_mod == .Remove {
			md_copy := smd_base^
			md_copy.optional_mod = .None
			md_copy.resolved_object = ct.TYPE_NONE
			if m_id, m_err := ct.make_mapped_type(&c.store, md_copy); m_err == nil && m_id != ct.TYPE_NONE {
				mapped_for_base = m_id
			} else {
				return ct.TYPE_NONE
			}
		}
		sm, _ := ct.make_simple_mapper(&c.store, s_src, base_src)
		inst := instantiate_type(c, mapped_for_base, sm)
		if inst != ct.TYPE_NONE && inst != mapped_id && inst != mapped_for_base {
			res := resolve_mapped_type(c, inst)
			if res != ct.TYPE_NONE && res != mapped_id && ct.store_kind(&c.store, res) != .Mapped {
				return res
			}
			if is_arr_base, orig_ro := _is_array_or_tuple_base_for_mapped(c, base_src); is_arr_base {
				return _make_homomorphic_mapped_array_base(c, mapped_for_base, s_src, orig_target, base_src, orig_ro)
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
_mapped_key_bound :: proc(c: ^Checker, t_in: ct.Type_Id) -> ct.Type_Id {
	t := t_in
	if ct.store_kind(&c.store, t) == .Conditional {
		t = eval_conditional_type(c, t)
	}
	if t == ct.TYPE_NONE || t == ct.TYPE_ERROR {
		return t
	}
	if !could_contain_type_variables(c, t) {
		return t
	}
	bc := get_base_constraint_type(c, t)
	if bc != ct.TYPE_NONE && bc != ct.TYPE_ERROR && bc != ct.TYPE_UNKNOWN {
		return bc
	}
	return t
}

@(private = "package", require_results)
_relate_mapped_origin_to_generic_target :: proc(
	c: ^Checker,
	mapped_id, target: ct.Type_Id,
	kind: Relation_Kind,
) -> ct.Ternary {
	smd := ct.store_mapped(&c.store, mapped_id)
	if smd == nil {
		return .False
	}
	s_md := smd^
	if s_md.name_type != ct.TYPE_NONE || s_md.optional_mod == .Add ||
		(kind == .Strict_Subtype && s_md.readonly_mod == .Add) {
		return .False
	}
	if ct.store_kind(&c.store, target) == .Type_Parameter {
		if t_con := get_type_param_constraint(c, target); t_con != ct.TYPE_NONE &&
			(ct.store_flags(&c.store, t_con) & (ct.TYPE_FLAGS_PRIMITIVE | ct.TYPE_FLAGS_NULLABLE | ct.Type_Flags{.Void})) != {} {
			return .False
		}
	}
	s_con := instantiate_type(c, s_md.constraint_type, s_md.mapper)
	s_tmpl := instantiate_type(c, s_md.template_type, s_md.mapper)
	if s_con == ct.TYPE_NONE || s_con == ct.TYPE_ERROR || s_tmpl == ct.TYPE_NONE || s_tmpl == ct.TYPE_ERROR {
		return .False
	}
	keys_ok := false
	if sidx := ct.store_index_type(&c.store, s_con); sidx != nil && sidx.target == target {
		keys_ok = true
	}
	if !keys_ok {
		t_keys := eval_keyof_type(c, target)
		if t_keys != ct.TYPE_NONE && _relate_types(c, t_keys, s_con, kind, false) != .False {
			keys_ok = true
		}
	}
	if !keys_ok {
		return .False
	}
	if s_tmpl == ct.TYPE_ANY || s_tmpl == ct.TYPE_NEVER {
		return .True
	}
	if s_md.type_param != ct.TYPE_NONE {
		t_prop := eval_indexed_access_type(c, target, s_md.type_param)
		if t_prop != ct.TYPE_NONE && t_prop != ct.TYPE_ERROR {
			return _relate_types(c, s_tmpl, t_prop, kind, false)
		}
	}
	return .False
}

// Pool P4: Deferred generic mapped source <: all-optional weak object target (0 call/construct/index sigs,
// all properties optional). Generic mapped sources skip weak-type rejection (`!isGenericObjectType` in `tsgo`),
// succeeding when every property of `target` known on `source` has a compatible value type.
@(private = "file", require_results)
_relate_deferred_mapped_to_all_optional_object :: proc(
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
	if len(ct.object_call_sigs(&c.store, tobj)) > 0 ||
		len(ct.object_construct_sigs(&c.store, tobj)) > 0 ||
		len(ct.object_index_infos(&c.store, tobj)) > 0 {
		return .False
	}
	t_prop_count := len(ct.object_props(&c.store, tobj))
	if t_prop_count == 0 {
		return .True
	}
	for i in 0 ..< t_prop_count {
		if .Optional not_in ct.object_props(&c.store, ct.store_object(&c.store, t_owner))[i].flags {
			return .False
		}
	}

	s_con_base := ct.TYPE_NONE
	s_const_tmpl := ct.TYPE_NONE
	if s_md.name_type == ct.TYPE_NONE && s_md.template_type != ct.TYPE_NONE {
		s_tmpl_inst := instantiate_type(c, s_md.template_type, s_md.mapper)
		if s_tmpl_inst != ct.TYPE_NONE && s_tmpl_inst != ct.TYPE_ERROR &&
			(s_md.type_param == ct.TYPE_NONE || !_type_mentions_param_simple(c, s_tmpl_inst, s_md.type_param, 0)) {
			s_const_tmpl = s_tmpl_inst
			if s_md.optional_mod == .Add && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
				s_const_tmpl, _ = ct.make_union2(&c.store, s_const_tmpl, ct.TYPE_UNDEFINED)
			}
			s_con_inst := instantiate_type(c, s_md.constraint_type, s_md.mapper)
			s_con_base = get_base_constraint_type(c, s_con_inst)
			if s_con_base == ct.TYPE_NONE || s_con_base == ct.TYPE_UNKNOWN || s_con_base == ct.TYPE_ERROR {
				s_con_base = s_con_inst
			}
		}
	}

	overall := ct.Ternary.True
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
		if sp_info, found := get_property_of_type(c, source, tp.name); found {
			s_pt := sp_info.type_id
			if (.Optional in sp_info.flags) && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
				s_pt, _ = ct.make_union2(&c.store, s_pt, ct.TYPE_UNDEFINED)
			}
			r := _relate_types(c, s_pt, t_pt, kind, false)
			if r == .False {
				return .False
			}
			overall = ct.ternary_and(overall, r)
		} else if s_const_tmpl != ct.TYPE_NONE && s_con_base != ct.TYPE_NONE {
			k_str := atom_str(c, tp.name)
			k_lit := ct.TYPE_NONE
			if sym_t, is_sym := _unique_symbol_type_from_key_str(k_str); is_sym {
				k_lit = sym_t
			} else {
				k_lit, _ = ct.make_string_literal(&c.store, tp.name, k_str)
			}
			if k_lit != ct.TYPE_NONE && is_type_assignable_to(c, k_lit, s_con_base) {
				r := _relate_types(c, s_const_tmpl, t_pt, kind, false)
				if r == .False {
					return .False
				}
				overall = ct.ternary_and(overall, r)
			}
		}
	}
	return overall
}

@(private = "file", require_results)
_type_mentions_param_simple :: proc(c: ^Checker, tid, tp: ct.Type_Id, depth: int) -> bool {
	if tid == tp {
		return true
	}
	if depth >= 8 || tid < ct.TYPE_FIRST_DYNAMIC || !could_contain_type_variables(c, tid) {
		return false
	}
	#partial switch ct.store_kind(&c.store, tid) {
	case .Union:
		if u := ct.store_union(&c.store, tid); u != nil {
			for m in u.types {
				if _type_mentions_param_simple(c, m, tp, depth + 1) {
					return true
				}
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, tid); inter != nil {
			for m in inter.types {
				if _type_mentions_param_simple(c, m, tp, depth + 1) {
					return true
				}
			}
		}
	case .Indexed_Access:
		if ia := ct.store_indexed_access(&c.store, tid); ia != nil {
			return _type_mentions_param_simple(c, ia.object_type, tp, depth + 1) ||
				_type_mentions_param_simple(c, ia.index_type, tp, depth + 1)
		}
	case .Conditional:
		if cd := ct.store_conditional(&c.store, tid); cd != nil {
			return _type_mentions_param_simple(c, cd.check_type, tp, depth + 1) ||
				_type_mentions_param_simple(c, cd.extends_type, tp, depth + 1) ||
				_type_mentions_param_simple(c, cd.true_type, tp, depth + 1) ||
				_type_mentions_param_simple(c, cd.false_type, tp, depth + 1)
		}
	case .Mapped:
		if md := ct.store_mapped(&c.store, tid); md != nil {
			return _type_mentions_param_simple(c, md.constraint_type, tp, depth + 1) ||
				_type_mentions_param_simple(c, md.template_type, tp, depth + 1)
		}
	case .Tuple:
		if tup := ct.store_tuple(&c.store, tid); tup != nil {
			for el in tup.elem_types {
				if _type_mentions_param_simple(c, el, tp, depth + 1) {
					return true
				}
			}
		}
	case .Substitution:
		if sub := ct.store_substitution(&c.store, tid); sub != nil {
			return _type_mentions_param_simple(c, sub.base_type, tp, depth + 1) ||
				_type_mentions_param_simple(c, sub.constraint, tp, depth + 1)
		}
	case .Object:
		if obj := ct.store_object(&c.store, tid); obj != nil {
			for a in ct.object_type_args(&c.store, obj) {
				if _type_mentions_param_simple(c, a, tp, depth + 1) {
					return true
				}
			}
		}
	}
	return false
}

@(private = "package", require_results)
_relate_deferred_mapped_to_object_index :: proc(
	c: ^Checker,
	source, target: ct.Type_Id,
	kind: Relation_Kind,
	strip_add_optional: bool = false,
) -> ct.Ternary {
	if is_deeply_nested_type(c, source, c.relater.source_stack[:], 4, _relater_source_keys(&c.relater)) {
		c.relater.had_unreliable_cutoff = true
		c.variance_cache.active_reliability |= u8(ct.Relation_Result.Reports_Unreliable)
		return .Maybe
	}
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

	// Compute source's instantiated constraint `C` and its base constraint `base(C)`.
	s_con_inst := instantiate_type(c, s_md.constraint_type, s_md.mapper)
	s_con_base := get_base_constraint_type(c, s_con_inst)
	if s_con_base == ct.TYPE_NONE || s_con_base == ct.TYPE_ERROR || s_con_base == ct.TYPE_UNKNOWN {
		s_con_base = s_con_inst
	}

	// Preserve `s_md.type_param` with its instantiated constraint (`Substitution(K, s_con_inst)`)
	// so conditional templates like `ProvidedSourceMap`:
	//   `{ [K in keyof TDeclared]: K extends keyof TProvided ? TProvided[K] : TDeclared[K] }`
	// narrow `K` to `Substitution(K, keyof TDeclared & keyof TProvided)` in the true branch while
	// keeping `keyof TDeclared` in the false branch!
	raw_mapper := s_md.mapper
	if s_md.type_param != ct.TYPE_NONE && s_con_inst != ct.TYPE_NONE &&
		s_con_inst != ct.TYPE_ERROR && s_con_inst != ct.TYPE_UNKNOWN &&
		s_con_inst != get_type_param_constraint(c, s_md.type_param) {
		if sub_k, sk_err := ct.make_substitution_type(&c.store, s_md.type_param, s_con_inst, false); sk_err == nil && sub_k != ct.TYPE_NONE {
			if pm_raw, pm_err := ct.make_simple_mapper(&c.store, s_md.type_param, sub_k); pm_err == nil && pm_raw != ct.MAPPER_ID_NONE {
				raw_mapper, _ = ct.merge_mappers(&c.store, pm_raw, raw_mapper)
			}
		}
	}
	s_val_raw := instantiate_type(c, s_md.template_type, raw_mapper)
	add_opt_undef := s_md.optional_mod == .Add && c.opts.strict_null_checks && !strip_add_optional
	if add_opt_undef {
		s_val_raw, _ = ct.make_union2(&c.store, s_val_raw, ct.TYPE_UNDEFINED)
	}
	s_val_raw_orig := s_val_raw
	if raw_mapper != s_md.mapper {
		s_val_raw_orig = instantiate_type(c, s_md.template_type, s_md.mapper)
		if add_opt_undef {
			s_val_raw_orig, _ = ct.make_union2(&c.store, s_val_raw_orig, ct.TYPE_UNDEFINED)
		}
	}

	val_mapper := s_md.mapper
	if s_md.type_param != ct.TYPE_NONE && s_con_base != ct.TYPE_NONE {
		if pm, err := ct.make_simple_mapper(&c.store, s_md.type_param, s_con_base); err == nil && pm != ct.MAPPER_ID_NONE {
			val_mapper, _ = ct.merge_mappers(&c.store, pm, val_mapper)
		}
	}
	s_val := instantiate_type(c, s_md.template_type, val_mapper)
	if add_opt_undef {
		s_val, _ = ct.make_union2(&c.store, s_val, ct.TYPE_UNDEFINED)
	}
	s_val_inst := ct.TYPE_NONE
	s_val_inst_computed := false
	s_val_narrowed := ct.TYPE_NONE

	// Support key-remapped `as` clauses (`s_md.name_type != TYPE_NONE`), including conditional
	// key filters such as `K extends Filter ? OutKey : never` or `T[K] extends V ? K : never`!
	s_key_base := s_con_base
	s_key_alt := ct.TYPE_NONE
	if s_md.name_type != ct.TYPE_NONE {
		s_name := instantiate_type(c, s_md.name_type, val_mapper)
		s_key_base = _mapped_key_bound(c, s_name)

		s_name_raw := instantiate_type(c, s_md.name_type, raw_mapper)
		if ct.store_kind(&c.store, s_name_raw) == .Conditional {
			if ncd := ct.store_conditional(&c.store, s_name_raw); ncd != nil {
				n_check := instantiate_type(c, ncd.check_type, ncd.mapper)
				n_ext := instantiate_type(c, ncd.extends_type, ncd.mapper)
				n_true := get_conditional_true_type(c, s_name_raw)
				n_false := get_conditional_false_type(c, s_name_raw)
				if n_false == ct.TYPE_NEVER {
					if n_true != ct.TYPE_NONE && n_true != ct.TYPE_ERROR {
						s_key_alt = _mapped_key_bound(c, n_true)
					}
					// Subcase 1: `K extends Filter ? OutKey : never` -> narrow `K` to `Substitution(K, C & Filter)`.
					check_is_k := s_md.type_param != ct.TYPE_NONE && (n_check == s_md.type_param ||
						(ct.store_kind(&c.store, n_check) == .Substitution &&
							ct.store_substitution(&c.store, n_check) != nil &&
							ct.store_substitution(&c.store, n_check).base_type == s_md.type_param))
					if check_is_k && n_ext != ct.TYPE_NONE && n_ext != ct.TYPE_ERROR && n_ext != ct.TYPE_UNKNOWN {
						// Compute concrete output key bound by substituting `K -> n_ext` into `s_md.name_type`
						// and evaluating the conditional (`K extends string ? `col_${K}` : never` -> `` `col_${string}` ``!).
						if ext_m, em_err := ct.make_simple_mapper(&c.store, s_md.type_param, n_ext); em_err == nil && ext_m != ct.MAPPER_ID_NONE {
							ext_full, _ := ct.merge_mappers(&c.store, ext_m, s_md.mapper)
							ext_name := instantiate_type(c, s_md.name_type, ext_full)
							if ext_name != ct.TYPE_NONE && ext_name != ct.TYPE_ERROR {
								s_key_alt = _mapped_key_bound(c, ext_name)
							}
						}
						narrowed_k_con := n_ext
						if s_con_inst != ct.TYPE_NONE && s_con_inst != ct.TYPE_ERROR && s_con_inst != ct.TYPE_UNKNOWN {
							narrowed_k_con, _ = ct.make_intersection2(&c.store, s_con_inst, n_ext)
						}
						if sub_nk, nk_err := ct.make_substitution_type(&c.store, s_md.type_param, narrowed_k_con, false); nk_err == nil && sub_nk != ct.TYPE_NONE {
							if nk_m, nm_err := ct.make_simple_mapper(&c.store, s_md.type_param, sub_nk); nm_err == nil && nk_m != ct.MAPPER_ID_NONE {
								nk_full, _ := ct.merge_mappers(&c.store, nk_m, s_md.mapper)
								s_val_narrowed = instantiate_type(c, s_md.template_type, nk_full)
								if add_opt_undef {
									s_val_narrowed, _ = ct.make_union2(&c.store, s_val_narrowed, ct.TYPE_UNDEFINED)
								}
							}
						}
					} else if n_ext != ct.TYPE_NONE && n_ext != ct.TYPE_ERROR && n_ext != ct.TYPE_UNKNOWN {
						// Subcase 2: `T[K] extends V ? K : never` with template `T[K]` -> value is narrowed to `T[K] & V`!
						base_tmpl := instantiate_type(c, s_md.template_type, raw_mapper)
						if n_check == base_tmpl || is_type_identical_to(c, n_check, base_tmpl) {
							if sub_v, sv_err := ct.make_substitution_type(&c.store, base_tmpl, n_ext, false); sv_err == nil && sub_v != ct.TYPE_NONE {
								s_val_narrowed = sub_v
								if add_opt_undef {
									s_val_narrowed, _ = ct.make_union2(&c.store, s_val_narrowed, ct.TYPE_UNDEFINED)
								}
							}
						}
					}
				} else if n_true == ct.TYPE_NEVER && n_false != ct.TYPE_NONE && n_false != ct.TYPE_ERROR {
					s_key_alt = _mapped_key_bound(c, n_false)
				}
			}
		} else if s_name_raw != ct.TYPE_NONE && s_name_raw != s_name {
			s_key_alt = _mapped_key_bound(c, s_name_raw)
		}
		// Sound upper bound for key remapping over generic `keyof T`: every key in `keyof T` is a
		// subtype of `string | number | symbol`, so substituting `P -> string | number | symbol` into
		// `s_md.name_type` (e.g. `K extends string ? `col_${K}` : never` -> `` `col_${string}` ``,
		// or `` `col_${K & string}` `` -> `` `col_${string}` ``) yields a concrete output key upper bound!
		if s_md.type_param != ct.TYPE_NONE && ct.store_kind(&c.store, s_con_base) == .Index {
			if pkey_u, pk_err := ct.make_union(&c.store, []ct.Type_Id{ct.TYPE_STRING, ct.TYPE_NUMBER, ct.TYPE_ES_SYMBOL}); pk_err == nil {
				if pkm, pkm_err := ct.make_simple_mapper(&c.store, s_md.type_param, pkey_u); pkm_err == nil && pkm != ct.MAPPER_ID_NONE {
					pk_full, _ := ct.merge_mappers(&c.store, pkm, s_md.mapper)
					pk_name := instantiate_type(c, s_md.name_type, pk_full)
					if pk_name != ct.TYPE_NONE && pk_name != ct.TYPE_ERROR {
						s_key_alt = _mapped_key_bound(c, pk_name)
					}
				}
			}
		}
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
					(_relate_types(c, s_key_base, ct.TYPE_STRING, kind, false) != .False) ||
					(s_key_alt != ct.TYPE_NONE && ((_relate_types(c, s_key_alt, ct.TYPE_NUMBER, kind, false) != .False) ||
						(_relate_types(c, s_key_alt, ct.TYPE_STRING, kind, false) != .False)))
			} else {
				key_ok = (_relate_types(c, s_key_base, t_idx.key_type, kind, false) != .False) ||
					(s_key_alt != ct.TYPE_NONE && _relate_types(c, s_key_alt, t_idx.key_type, kind, false) != .False)
			}
			if !key_ok {
				return .False
			}
		}

		vr := ct.Ternary.False
		if s_val_narrowed != ct.TYPE_NONE {
			vr = _relate_types(c, s_val_narrowed, t_idx.value_type, kind, false)
		}
		if vr == .False {
			vr = _relate_types(c, s_val_raw, t_idx.value_type, kind, false)
		}
		if vr == .False && s_val_raw_orig != s_val_raw {
			vr = _relate_types(c, s_val_raw_orig, t_idx.value_type, kind, false)
		}
		if vr == .False && s_val != s_val_raw && s_val != s_val_raw_orig {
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
				if add_opt_undef {
					s_val_inst, _ = ct.make_union2(&c.store, s_val_inst, ct.TYPE_UNDEFINED)
				}
			}
			if s_val_inst != ct.TYPE_NONE && s_val_inst != s_val && s_val_inst != s_val_raw && s_val_inst != s_val_raw_orig {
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
		pr := ct.Ternary.False
		if s_val_narrowed != ct.TYPE_NONE {
			pr = _relate_types(c, s_val_narrowed, t_pt, kind, false)
		}
		if pr == .False {
			pr = _relate_types(c, s_val_raw, t_pt, kind, false)
		}
		if pr == .False && s_val_raw_orig != s_val_raw {
			pr = _relate_types(c, s_val_raw_orig, t_pt, kind, false)
		}
		if pr == .False && s_val != s_val_raw && s_val != s_val_raw_orig {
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
@(private = "package", require_results)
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
@(private = "package", require_results)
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
	if t_mapper == ct.MAPPER_ID_NONE && kind != .Identity && _is_top_signature(c, tsig0) {
		top_ok := true
		if kind == .Strict_Subtype && tsig0.return_type == ct.TYPE_UNKNOWN {
			s_ret := ssig0.return_type
			if s_mapper != ct.MAPPER_ID_NONE && s_ret >= ct.TYPE_FIRST_DYNAMIC && could_contain_type_variables(c, s_ret) {
				s_ret = instantiate_type(c, s_ret, s_mapper)
				// Re-fetch `tsig0` in case `instantiate_type` grew `c.store.signatures`.
				tsig0 = ct.store_signature(&c.store, raw_tsig)
				if tsig0 == nil {
					return .False
				}
			}
			if s_ret == ct.TYPE_ANY {
				top_ok = false
			}
		}
		if top_ok {
			return .True
		}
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
	if t_raw_ret == ct.TYPE_VOID && (kind == .Assignable || kind == .Comparable) {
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

	if t_ret == ct.TYPE_VOID && (kind == .Assignable || kind == .Comparable) {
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
@(private = "package", require_results)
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
@(private = "package", require_results)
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
@(private = "package", require_results)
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
@(private = "package", require_results)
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
@(private = "package", require_results)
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
@(private = "package", require_results)
_mappers_structurally_equal :: #force_inline proc "contextless" (
	_c: ^Checker,
	m1, m2: ct.Mapper_Id,
	_depth: int,
) -> bool {
	return m1 == m2
}

// =============================================================================
// Pool D2: Homomorphic Mapped Types Over Intersections (`Required<Update<...>>`)
// =============================================================================

@(private = "file")
_Hom_Inter_Omit_Info :: struct {
	is_omit:        bool,
	x_type:         ct.Type_Id,
	omit_keys:      ct.Type_Id,
	complement_idx: int,
}

@(private = "file", require_results)
_hom_inter_lookup_prop_or_index :: proc(
	c: ^Checker,
	obj_t: ct.Type_Id,
	k_atom: str.Atom,
	k_lit: ct.Type_Id,
) -> (prop_t: ct.Type_Id, is_opt: bool, found: bool) {
	if p, ok := get_property_of_type(c, obj_t, k_atom); ok {
		return p.type_id, .Optional in p.flags, true
	}
	if ct.store_kind(&c.store, obj_t) == .Object {
		if idx_val, has_str := get_index_value_of_type(c, obj_t, ct.TYPE_STRING); has_str {
			return idx_val, false, true
		}
		if k_lit != ct.TYPE_NONE {
			if idx_val, has_k := get_index_value_of_type(c, obj_t, k_lit); has_k {
				return idx_val, false, true
			}
		}
	}
	return ct.TYPE_NONE, false, false
}

@(private = "file", require_results)
_hom_inter_lookup_base_prop :: proc(
	c: ^Checker,
	ty: ct.Type_Id,
	k_atom: str.Atom,
	k_lit: ct.Type_Id,
	depth: int = 0,
) -> (prop_t: ct.Type_Id, is_opt: bool, found: bool, ok: bool) {
	if depth >= 6 || ty == ct.TYPE_NONE || ty == ct.TYPE_UNKNOWN || ty == ct.TYPE_ERROR {
		return ct.TYPE_NONE, false, false, false
	}
	tk := ct.store_kind(&c.store, ty)
	#partial switch tk {
	case .Object:
		pt, p_opt, p_found := _hom_inter_lookup_prop_or_index(c, ty, k_atom, k_lit)
		return pt, p_opt, p_found, true
	case .Type_Parameter:
		base_t := get_base_constraint_type(c, ty)
		if base_t == ct.TYPE_NONE || base_t == ct.TYPE_UNKNOWN || base_t == ty {
			return ct.TYPE_NONE, false, false, false
		}
		return _hom_inter_lookup_base_prop(c, base_t, k_atom, k_lit, depth + 1)
	case .Conditional:
		if ev := eval_conditional_type(c, ty); ev != ty && ev != ct.TYPE_NONE {
			return _hom_inter_lookup_base_prop(c, ev, k_atom, k_lit, depth + 1)
		}
		base_t := get_base_constraint_type(c, ty)
		if base_t == ct.TYPE_NONE || base_t == ct.TYPE_UNKNOWN || base_t == ty {
			return ct.TYPE_NONE, false, false, false
		}
		return _hom_inter_lookup_base_prop(c, base_t, k_atom, k_lit, depth + 1)
	case .Mapped:
		if res := resolve_mapped_type(c, ty); res != ty && res != ct.TYPE_NONE {
			return _hom_inter_lookup_base_prop(c, res, k_atom, k_lit, depth + 1)
		}
		if p, p_ok := get_property_of_type(c, ty, k_atom); p_ok {
			return p.type_id, .Optional in p.flags, true, true
		}
		if md := ct.store_mapped(&c.store, ty); md != nil && md.name_type == ct.TYPE_NONE {
			m_con := instantiate_type(c, md.constraint_type, md.mapper)
			if m_con != ct.TYPE_NONE && k_lit != ct.TYPE_NONE {
				m_con_base := get_base_constraint_type(c, m_con)
				if m_con_base == ct.TYPE_NONE || m_con_base == ct.TYPE_UNKNOWN || m_con_base == ct.TYPE_ERROR {
					m_con_base = m_con
				}
				if m_con_base == ct.TYPE_NEVER {
					return ct.TYPE_NONE, false, false, true
				}
				if !could_contain_type_variables(c, m_con_base) {
					if !is_type_assignable_to(c, k_lit, m_con_base) {
						// Key `k_lit` is provably outside this mapped type's key domain.
						return ct.TYPE_NONE, false, false, true
					}
					if sub_t := substitute_indexed_mapped_type(c, ty, k_lit); sub_t != ct.TYPE_NONE && sub_t != ct.TYPE_ERROR {
						// If `m_con` is instantiable (e.g. `Extract<'rejections', keyof A>`), key presence is optional.
						m_opt := md.optional_mod == .Add || could_contain_type_variables(c, m_con)
						return sub_t, m_opt, true, true
					}
				}
			}
		}
		return ct.TYPE_NONE, false, false, false
	case .Union:
		u := ct.store_union(&c.store, ty)
		if u == nil || len(u.types) == 0 {
			return ct.TYPE_NONE, false, false, false
		}
		u_stack: [16]ct.Type_Id = ---
		u_snap, u_heap := _stack_or_heap_copy(u.types, u_stack[:], c.heap_alloc)
		if len(u_snap) != len(u.types) {
			return ct.TYPE_NONE, false, false, false
		}
		defer if u_heap {
			delete(u_snap, c.heap_alloc)
		}
		acc_t := ct.TYPE_NONE
		acc_opt := false
		any_found := false
		for um in u_snap {
			pt, p_opt, p_found, um_ok := _hom_inter_lookup_base_prop(c, um, k_atom, k_lit, depth + 1)
			if !um_ok {
				return ct.TYPE_NONE, false, false, false
			}
			if !p_found {
				acc_opt = true
				continue
			}
			any_found = true
			if p_opt {
				acc_opt = true
			}
			if acc_t == ct.TYPE_NONE {
				acc_t = pt
			} else if acc_t != pt {
				acc_t, _ = ct.make_union2(&c.store, acc_t, pt)
			}
		}
		return acc_t, acc_opt, any_found, true
	case .Intersection:
		inter := ct.store_intersection(&c.store, ty)
		if inter == nil || len(inter.types) == 0 {
			return ct.TYPE_NONE, false, false, false
		}
		i_stack: [16]ct.Type_Id = ---
		i_snap, i_heap := _stack_or_heap_copy(inter.types, i_stack[:], c.heap_alloc)
		if len(i_snap) != len(inter.types) {
			return ct.TYPE_NONE, false, false, false
		}
		defer if i_heap {
			delete(i_snap, c.heap_alloc)
		}
		acc_t := ct.TYPE_NONE
		acc_req := false
		any_found := false
		for im in i_snap {
			pt, p_opt, p_found, im_ok := _hom_inter_lookup_base_prop(c, im, k_atom, k_lit, depth + 1)
			if !im_ok {
				continue
			}
			if !p_found {
				continue
			}
			any_found = true
			if !p_opt {
				acc_req = true
			}
			if acc_t == ct.TYPE_NONE {
				acc_t = pt
			} else if acc_t != pt {
				acc_t, _ = ct.make_intersection2(&c.store, acc_t, pt)
			}
		}
		return acc_t, !acc_req, any_found, any_found
	}
	return ct.TYPE_NONE, false, false, false
}

// Relate a deferred homomorphic mapped type `source = { [K in keyof S](-?): S[K] }` where `S`
// is an `.Intersection` (`A & B`, e.g. `Required<Update<Base, P>>` or `Required<Update<T, { a: "hi" }>>`)
// against a concrete `.Object` target.
@(private = "file", require_results)
_relate_homomorphic_mapped_intersection_to_object :: proc(
	c: ^Checker,
	source, target: ct.Type_Id,
	kind: Relation_Kind,
) -> ct.Ternary {
	smd := ct.store_mapped(&c.store, source)
	if smd == nil {
		return .False
	}
	s_md := smd^
	if s_md.name_type != ct.TYPE_NONE || s_md.optional_mod == .Add ||
		(kind == .Strict_Subtype && s_md.readonly_mod == .Add) {
		return .False
	}
	// Locate the homomorphic intersection source `S` either via `_get_homomorphic_mapped_source`
	// (when `constraint_type` is still `.Index(S)`) OR via identity template `S[P]` when `keyof (A & B)`
	// was eagerly evaluated to a union `keyof A | keyof B` (e.g. `Required<Update<Base, P>>`).
	s_src := ct.TYPE_NONE
	if hm_src, hm_orig, hm_ok := _get_homomorphic_mapped_source(c, source); hm_ok &&
		hm_src != ct.TYPE_NONE && ct.store_kind(&c.store, hm_src) == .Intersection &&
		_is_identity_homomorphic_template(c, s_md, hm_src, hm_orig) {
		s_src = hm_src
	} else if s_md.template_type != ct.TYPE_NONE {
		s_tmpl := instantiate_type(c, s_md.template_type, s_md.mapper)
		if ct.store_kind(&c.store, s_tmpl) == .Indexed_Access {
			if sia := ct.store_indexed_access(&c.store, s_tmpl); sia != nil &&
				sia.index_type == s_md.type_param &&
				ct.store_kind(&c.store, sia.object_type) == .Intersection {
				s_obj := sia.object_type
				s_con := instantiate_type(c, s_md.constraint_type, s_md.mapper)
				obj_keys := eval_keyof_type(c, s_obj)
				if s_con == obj_keys ||
					_mapped_keys_cover_object(c, s_con, s_obj) ||
					(obj_keys != ct.TYPE_NONE && _relate_types(c, obj_keys, s_con, .Assignable, false) == .True) {
					s_src = s_obj
				}
			}
		}
	}
	if s_src == ct.TYPE_NONE || ct.store_kind(&c.store, s_src) != .Intersection {
		return .False
	}

	inter := ct.store_intersection(&c.store, s_src)
	if inter == nil || len(inter.types) < 2 {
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

	t_owner, t_lazy := _obj_shape_owner(c, target)
	tobj := ct.store_object(&c.store, t_owner)
	if tobj == nil {
		return .False
	}
	if len(ct.object_call_sigs(&c.store, tobj)) > 0 ||
		len(ct.object_construct_sigs(&c.store, tobj)) > 0 ||
		len(ct.object_index_infos(&c.store, tobj)) > 0 {
		return .False
	}
	t_prop_count := len(ct.object_props(&c.store, tobj))
	if t_prop_count == 0 {
		return .True
	}

	n_mem := len(members)
	omit_stack: [16]_Hom_Inter_Omit_Info
	omit_infos: []_Hom_Inter_Omit_Info
	omit_heap := false
	if n_mem <= len(omit_stack) {
		omit_infos = omit_stack[:n_mem]
	} else {
		ob, o_err := make([]_Hom_Inter_Omit_Info, n_mem, c.heap_alloc)
		if o_err != nil {
			return .False
		}
		omit_infos = ob
		omit_heap = true
	}
	defer if omit_heap {
		delete(omit_infos, c.heap_alloc)
	}

	for m, mi in members {
		omit_infos[mi].complement_idx = -1
		if ct.store_kind(&c.store, m) != .Mapped {
			continue
		}
		m_md_ptr := ct.store_mapped(&c.store, m)
		if m_md_ptr == nil {
			continue
		}
		m_md := m_md_ptr^
		if m_md.resolved_object != ct.TYPE_NONE || m_md.name_type != ct.TYPE_NONE || m_md.optional_mod == .Add {
			continue
		}
		m_tmpl := instantiate_type(c, m_md.template_type, m_md.mapper)
		if ct.store_kind(&c.store, m_tmpl) != .Indexed_Access {
			continue
		}
		mia := ct.store_indexed_access(&c.store, m_tmpl)
		if mia == nil || mia.index_type != m_md.type_param {
			continue
		}
		x_type := mia.object_type
		if x_type == ct.TYPE_NONE || x_type == ct.TYPE_ANY || x_type == ct.TYPE_NEVER || x_type == ct.TYPE_UNKNOWN {
			continue
		}
		m_con := instantiate_type(c, m_md.constraint_type, m_md.mapper)
		base_keys, omit_keys, is_excl := _unwrap_exclude_key_type(c, m_con)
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

		comp_idx := -1
		if oidx := ct.store_index_type(&c.store, omit_keys); oidx != nil {
			for other, oi in members {
				if oi != mi && other == oidx.target {
					comp_idx = oi
					break
				}
			}
		}
		if comp_idx < 0 && !could_contain_type_variables(c, omit_keys) {
			key_lits: [32]ct.Type_Id = ---
			key_atoms: [32]str.Atom = ---
			if n_k, k_ok := _extract_literal_omit_keys(c, omit_keys, key_lits[:], key_atoms[:]); k_ok && n_k > 0 {
				for other, oi in members {
					if oi == mi {
						continue
					}
					ok_kind := ct.store_kind(&c.store, other)
					if ok_kind != .Object && ok_kind != .Conditional && ok_kind != .Mapped {
						continue
					}
					all_present := true
					for ki in 0 ..< n_k {
						if ok_kind == .Object {
							if _, has_p := get_property_of_type(c, other, key_atoms[ki]); !has_p {
								all_present = false
								break
							}
						} else {
							_, _, p_found, p_ok := _hom_inter_lookup_base_prop(c, other, key_atoms[ki], key_lits[ki], 0)
							if !p_ok || !p_found {
								all_present = false
								break
							}
						}
					}
					if all_present {
						comp_idx = oi
						break
					}
				}
			}
		}

		omit_infos[mi] = _Hom_Inter_Omit_Info{
			is_omit        = true,
			x_type         = x_type,
			omit_keys      = omit_keys,
			complement_idx = comp_idx,
		}
	}

	is_remove_opt := s_md.optional_mod == .Remove
	overall := ct.Ternary.True

	for pi in 0 ..< t_prop_count {
		tp := ct.object_props(&c.store, ct.store_object(&c.store, t_owner))[pi]
		if t_lazy {
			if inst_tp, ok := get_instantiated_property_of_ref(c, target, tp.name); ok {
				tp = inst_tp
			}
		}
		k_atom := tp.name
		t_opt := .Optional in tp.flags
		t_prop_t := tp.type_id
		if t_opt && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
			t_prop_t, _ = ct.make_union2(&c.store, t_prop_t, ct.TYPE_UNDEFINED)
		}

		k_str := atom_str(c, k_atom)
		k_lit := ct.TYPE_NONE
		if sym_t, is_sym := _unique_symbol_type_from_key_str(k_str); is_sym {
			k_lit = sym_t
		} else {
			k_lit, _ = ct.make_string_literal(&c.store, k_atom, k_str)
		}

		uncond_guaranteed := false
		uncond_req := false
		uncond_t := ct.TYPE_NONE
		complement_guaranteed := false

		for m, mi in members {
			if omit_infos[mi].is_omit {
				if omit_infos[mi].complement_idx >= 0 {
					x_t := omit_infos[mi].x_type
					x_check := x_t
					x_is_tp := ct.store_kind(&c.store, x_t) == .Type_Parameter
					if x_is_tp {
						x_check = get_base_constraint_type(c, x_t)
					}
					if x_check != ct.TYPE_NONE && x_check != ct.TYPE_UNKNOWN {
						if _, x_opt, x_found := _hom_inter_lookup_prop_or_index(c, x_check, k_atom, k_lit); x_found {
							if x_is_tp {
								if !x_opt {
									complement_guaranteed = true
								}
							} else if !x_opt || is_remove_opt {
								complement_guaranteed = true
							}
						}
					}
				}
				continue
			}
			mk := ct.store_kind(&c.store, m)
			if mk == .Object {
				if pt, p_opt, p_found := _hom_inter_lookup_prop_or_index(c, m, k_atom, k_lit); p_found {
					eff_opt := p_opt
					eff_t := pt
					if is_remove_opt {
						if p_opt && c.opts.strict_null_checks {
							eff_t = _strip_undefined(c, eff_t)
						}
						eff_opt = false
					} else if eff_opt && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
						eff_t, _ = ct.make_union2(&c.store, eff_t, ct.TYPE_UNDEFINED)
					}
					if !eff_opt || is_remove_opt {
						uncond_guaranteed = true
						if !eff_opt {
							uncond_req = true
						}
						if uncond_t == ct.TYPE_NONE {
							uncond_t = eff_t
						} else if uncond_t != eff_t {
							uncond_t, _ = ct.make_intersection2(&c.store, uncond_t, eff_t)
						}
					}
				}
			} else if mk == .Type_Parameter {
				base_m := get_base_constraint_type(c, m)
				if base_m != ct.TYPE_NONE && base_m != ct.TYPE_UNKNOWN && base_m != m {
					if pt, p_opt, p_found := _hom_inter_lookup_prop_or_index(c, base_m, k_atom, k_lit); p_found && !p_opt {
						uncond_guaranteed = true
						uncond_req = true
						if uncond_t == ct.TYPE_NONE {
							uncond_t = pt
						} else if uncond_t != pt {
							uncond_t, _ = ct.make_intersection2(&c.store, uncond_t, pt)
						}
					}
				}
			} else if mk == .Conditional || mk == .Mapped {
				if pt, p_opt, p_found, p_ok := _hom_inter_lookup_base_prop(c, m, k_atom, k_lit, 0); p_ok && p_found {
					eff_opt := p_opt
					eff_t := pt
					if is_remove_opt {
						if p_opt && c.opts.strict_null_checks {
							eff_t = _strip_undefined(c, eff_t)
						}
						eff_opt = false
					} else if eff_opt && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
						eff_t, _ = ct.make_union2(&c.store, eff_t, ct.TYPE_UNDEFINED)
					}
					if !eff_opt || is_remove_opt {
						uncond_guaranteed = true
						if !eff_opt {
							uncond_req = true
						}
						if uncond_t == ct.TYPE_NONE {
							uncond_t = eff_t
						} else if uncond_t != eff_t {
							uncond_t, _ = ct.make_intersection2(&c.store, uncond_t, eff_t)
						}
					}
				}
			}
		}

		if !t_opt && !uncond_guaranteed && !complement_guaranteed {
			return .False
		}

		if uncond_guaranteed && (t_opt || uncond_req) && uncond_t != ct.TYPE_NONE {
			if ur := _relate_types(c, uncond_t, t_prop_t, kind, false); ur != .False {
				overall = ct.ternary_and(overall, ur)
				continue
			}
		}

		any_contrib := false
		for m, mi in members {
			if omit_infos[mi].is_omit {
				if k_lit != ct.TYPE_NONE && !could_contain_type_variables(c, omit_infos[mi].omit_keys) &&
					_relate_types(c, k_lit, omit_infos[mi].omit_keys, .Assignable, false) == .True {
					continue
				}
				x_t := omit_infos[mi].x_type
				x_check := x_t
				x_is_tp := ct.store_kind(&c.store, x_t) == .Type_Parameter
				if x_is_tp {
					x_check = get_base_constraint_type(c, x_t)
				}
				if x_check == ct.TYPE_NONE || x_check == ct.TYPE_UNKNOWN {
					return .False
				}
				pt, p_opt, p_found := _hom_inter_lookup_prop_or_index(c, x_check, k_atom, k_lit)
				if !p_found && !x_is_tp && could_contain_type_variables(c, x_check) {
					if xb := get_base_constraint_type(c, x_check); xb != ct.TYPE_NONE && xb != ct.TYPE_UNKNOWN && xb != x_check {
						pt, p_opt, p_found = _hom_inter_lookup_prop_or_index(c, xb, k_atom, k_lit)
					}
				}
				if !p_found {
					if x_is_tp {
						return .False
					}
					continue
				}
				eff_opt := p_opt
				eff_t := pt
				if is_remove_opt {
					if p_opt && c.opts.strict_null_checks {
						eff_t = _strip_undefined(c, eff_t)
					}
					eff_opt = false
				} else if eff_opt && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
					eff_t, _ = ct.make_union2(&c.store, eff_t, ct.TYPE_UNDEFINED)
				}
				if !t_opt && eff_opt {
					return .False
				}
				cr := _relate_types(c, eff_t, t_prop_t, kind, false)
				if cr == .False {
					return .False
				}
				overall = ct.ternary_and(overall, cr)
				any_contrib = true
				continue
			}

			mk := ct.store_kind(&c.store, m)
			if mk == .Object {
				pt, p_opt, p_found := _hom_inter_lookup_prop_or_index(c, m, k_atom, k_lit)
				if !p_found {
					continue
				}
				eff_opt := p_opt
				eff_t := pt
				if is_remove_opt {
					if p_opt && c.opts.strict_null_checks {
						eff_t = _strip_undefined(c, eff_t)
					}
					eff_opt = false
				} else if eff_opt && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
					eff_t, _ = ct.make_union2(&c.store, eff_t, ct.TYPE_UNDEFINED)
				}
				if !t_opt && eff_opt {
					return .False
				}
				cr := _relate_types(c, eff_t, t_prop_t, kind, false)
				if cr == .False {
					return .False
				}
				overall = ct.ternary_and(overall, cr)
				any_contrib = true
			} else if mk == .Type_Parameter {
				base_m := get_base_constraint_type(c, m)
				if base_m == ct.TYPE_NONE || base_m == ct.TYPE_UNKNOWN || base_m == m {
					return .False
				}
				pt, p_opt, p_found := _hom_inter_lookup_prop_or_index(c, base_m, k_atom, k_lit)
				if !p_found {
					return .False
				}
				eff_opt := p_opt
				eff_t := pt
				if is_remove_opt {
					if p_opt && c.opts.strict_null_checks {
						eff_t = _strip_undefined(c, eff_t)
					}
					eff_opt = false
				} else if eff_opt && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
					eff_t, _ = ct.make_union2(&c.store, eff_t, ct.TYPE_UNDEFINED)
				}
				if !t_opt && eff_opt {
					return .False
				}
				cr := _relate_types(c, eff_t, t_prop_t, kind, false)
				if cr == .False {
					return .False
				}
				overall = ct.ternary_and(overall, cr)
				any_contrib = true
			} else if mk == .Conditional || mk == .Mapped {
				pt, p_opt, p_found, p_ok := _hom_inter_lookup_base_prop(c, m, k_atom, k_lit, 0)
				if !p_ok {
					return .False
				}
				if !p_found {
					continue
				}
				eff_opt := p_opt
				eff_t := pt
				if is_remove_opt {
					if p_opt && c.opts.strict_null_checks {
						eff_t = _strip_undefined(c, eff_t)
					}
					eff_opt = false
				} else if eff_opt && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
					eff_t, _ = ct.make_union2(&c.store, eff_t, ct.TYPE_UNDEFINED)
				}
				if !t_opt && eff_opt {
					return .False
				}
				cr := _relate_types(c, eff_t, t_prop_t, kind, false)
				if cr == .False {
					return .False
				}
				overall = ct.ternary_and(overall, cr)
				any_contrib = true
			} else {
				return .False
			}
		}

		if !t_opt && !any_contrib {
			return .False
		}
	}

	return overall
}

// =============================================================================
// Pool P3b: Distributive `Exclude<X, E>` Base-Constraint Exclusion
// =============================================================================

@(private = "file", require_results)
_resolve_exclude_check_base :: proc(c: ^Checker, inst_check: ct.Type_Id) -> ct.Type_Id {
	base_x := get_base_constraint_type(c, inst_check)
	if base_x != ct.TYPE_NONE && base_x != ct.TYPE_UNKNOWN && base_x != inst_check {
		return base_x
	}
	if ct.store_kind(&c.store, inst_check) == .Indexed_Access {
		if ia := ct.store_indexed_access(&c.store, inst_check); ia != nil {
			ia_obj := ia.object_type
			ia_idx := ia.index_type
			base_obj := get_base_constraint_type(c, ia_obj)
			if base_obj != ct.TYPE_NONE && ct.store_kind(&c.store, base_obj) == .Mapped {
				if md := ct.store_mapped(&c.store, base_obj); md != nil && md.name_type == ct.TYPE_NONE {
					m_con := instantiate_type(c, md.constraint_type, md.mapper) if md.mapper != ct.MAPPER_ID_NONE else md.constraint_type
					if m_con != ct.TYPE_NONE && is_type_assignable_to(c, ia_idx, m_con) {
						if sub := substitute_indexed_mapped_type(c, base_obj, ia_idx); sub != ct.TYPE_NONE && sub != inst_check {
							return sub
						}
					}
				}
			}
		}
	}
	return base_x
}

@(private = "file", require_results)
_relate_distributive_exclude_conditional :: proc(
	c: ^Checker,
	source, target: ct.Type_Id,
	kind: Relation_Kind,
	in_target_intersection: bool,
) -> ct.Ternary {
	cd_ptr := ct.store_conditional(&c.store, source)
	if cd_ptr == nil {
		return .False
	}
	cd := cd_ptr^
	if !cd.is_distributive || len(cd.infer_params) > 0 || !_is_exclude_conditional(c, cd) {
		return .False
	}
	inst_check := instantiate_type(c, cd.check_type, cd.mapper) if cd.mapper != ct.MAPPER_ID_NONE else cd.check_type
	inst_ext := instantiate_type(c, cd.extends_type, cd.mapper) if cd.mapper != ct.MAPPER_ID_NONE else cd.extends_type
	if inst_check == ct.TYPE_NONE || inst_ext == ct.TYPE_NONE || inst_ext == ct.TYPE_ERROR ||
		inst_ext == ct.TYPE_ANY || inst_ext == ct.TYPE_UNKNOWN || could_contain_type_variables(c, inst_ext) {
		return .False
	}

	base_x := _resolve_exclude_check_base(c, inst_check)
	if base_x == ct.TYPE_NONE || base_x == ct.TYPE_UNKNOWN || base_x == ct.TYPE_ANY || base_x == ct.TYPE_ERROR {
		return .False
	}

	if ct.store_kind(&c.store, base_x) == .Union {
		u := ct.store_union(&c.store, base_x)
		if u == nil || len(u.types) < 2 {
			return .False
		}
		m_stack: [16]ct.Type_Id = ---
		members, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
		if len(members) != len(u.types) {
			return .False
		}
		defer if m_heap {
			delete(members, c.heap_alloc)
		}
		k_stack: [16]ct.Type_Id = ---
		kept, k_heap := _stack_or_heap_alloc(ct.Type_Id, k_stack[:], len(members), c.heap_alloc)
		if len(kept) != len(members) {
			return .False
		}
		defer if k_heap {
			delete(kept, c.heap_alloc)
		}
		kept_len := 0
		for m in members {
			if !is_type_assignable_to(c, m, inst_ext) {
				kept[kept_len] = m
				kept_len += 1
			}
		}
		if kept_len == len(members) {
			return .False
		}
		filtered: ct.Type_Id
		if kept_len == 0 {
			filtered = ct.TYPE_NEVER
		} else {
			filtered, _ = ct.make_union(&c.store, kept[:kept_len])
		}
		if filtered == ct.TYPE_NONE || filtered == source {
			return .False
		}
		return _relate_types(c, filtered, target, kind, false, in_target_intersection = in_target_intersection)
	}

	if is_type_assignable_to(c, base_x, inst_ext) {
		return .True
	}
	return .False
}
