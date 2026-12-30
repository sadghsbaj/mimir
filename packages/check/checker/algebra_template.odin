#+vet explicit-allocators
// Template literal and intrinsic string mapping evaluation, plus infer parameter discovery and matching.
package checker

import "core:mem"
import "core:strings"
import "core:unicode/utf8"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import sp "mimir:span"
import "mimir:str"
import binder "mimir_check:binder"
import ct "mimir_check:types"

@(private = "file", require_results)
_template_placeholder_base_constraint :: proc(c: ^Checker, ty: ct.Type_Id, depth: int, act: ^_Cond_Base_Active = nil) -> ct.Type_Id {
	if depth >= 8 || ty == ct.TYPE_NONE {
		return ct.TYPE_STRING
	}
	#partial switch ct.store_kind(&c.store, ty) {
	case .Indexed_Access:
		bt := get_indexed_access_base_constraint(c, ty, 0, act)
		if bt != ty && bt != ct.TYPE_NONE {
			return _template_placeholder_base_constraint(c, bt, depth + 1, act)
		}
		return ct.TYPE_STRING
	case .Conditional:
		bt: ct.Type_Id
		if act != nil {
			bt = _get_conditional_base_constraint_rec(c, ty, act, depth + 1)
		} else {
			bt = get_conditional_base_constraint(c, ty)
		}
		if bt != ty && bt != ct.TYPE_NONE {
			return _template_placeholder_base_constraint(c, bt, depth + 1, act)
		}
		return ct.TYPE_STRING
	case .Template_Literal:
		return get_template_literal_base_constraint(c, ty, act)
	case .String_Mapping:
		return get_string_mapping_base_constraint(c, ty)
	case .Index:
		if idx := ct.store_index_type(&c.store, ty); idx != nil && ct.store_kind(&c.store, idx.target) == .Mapped {
			if remapped := get_index_of_remapped_mapped_constraint(c, idx.target); remapped != ct.TYPE_NONE && remapped != ty {
				return remapped
			}
		}
		return _make_property_key_union(c)
	case .Intersection:
		if inter := ct.store_intersection(&c.store, ty); inter != nil && len(inter.types) > 0 {
			m_stack: [16]ct.Type_Id = ---
			members, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
			if len(members) == len(inter.types) {
				defer if m_heap {
					delete(members, c.heap_alloc)
				}
				changed := false
				for m, i in members {
					bm := _template_placeholder_base_constraint(c, m, depth + 1, act)
					if bm != m && bm != ct.TYPE_NONE {
						members[i] = bm
						changed = true
					}
				}
				if changed {
					res, _ := ct.make_intersection(&c.store, members)
					return res
				}
			}
		}
		return ty
	case .Union:
		if u := ct.store_union(&c.store, ty); u != nil && len(u.types) > 0 {
			m_stack: [16]ct.Type_Id = ---
			members, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
			if len(members) == len(u.types) {
				defer if m_heap {
					delete(members, c.heap_alloc)
				}
				changed := false
				for m, i in members {
					bm := _template_placeholder_base_constraint(c, m, depth + 1, act)
					if bm != m && bm != ct.TYPE_NONE {
						members[i] = bm
						changed = true
					}
				}
				if changed {
					res, _ := ct.make_union(&c.store, members)
					return res
				}
			}
		}
		return ty
	case .Type_Parameter, .Substitution:
		bt := get_base_constraint_type(c, ty)
		if bt != ty && bt != ct.TYPE_NONE {
			return _template_placeholder_base_constraint(c, bt, depth + 1, act)
		}
		return ct.TYPE_STRING
	}
	return ty
}

// Compute the base constraint of a deferred `Template_Literal` type by substituting each
// placeholder with its base constraint (coercing unconstrained / `unknown` / `any` to `string`).
// Example: `` `prefix_${T}` `` with `T extends "a" | "b"` -> `"prefix_a" | "prefix_b"`;
// `` `id_${T}` `` with `T extends number` -> `` `id_${number}` ``; otherwise `string`.
@(private = "package", require_results)
get_template_literal_base_constraint :: proc(c: ^Checker, tpl_id: ct.Type_Id, act_in: ^_Cond_Base_Active = nil) -> ct.Type_Id {
	act := act_in if act_in != nil else c.active_cond_base
	tpl := ct.store_template_literal(&c.store, tpl_id)
	if tpl == nil || len(tpl.texts) == 0 {
		return ct.TYPE_STRING
	}
	if len(tpl.types) == 0 {
		return tpl_id
	}
	if c.eval_depth >= MAX_EVAL_DEPTH {
		return ct.TYPE_STRING
	}
	c.eval_depth += 1
	defer c.eval_depth -= 1

	t_stack: [8]string = ---
	texts, t_heap := _stack_or_heap_copy(tpl.texts, t_stack[:], c.heap_alloc)
	ty_stack: [8]ct.Type_Id = ---
	types, ty_heap := _stack_or_heap_copy(tpl.types, ty_stack[:], c.heap_alloc)
	defer {
		if t_heap {
			delete(texts, c.heap_alloc)
		}
		if ty_heap {
			delete(types, c.heap_alloc)
		}
	}
	if len(texts) != len(tpl.texts) || len(types) != len(tpl.types) {
		return ct.TYPE_STRING
	}

	changed := false
	for ty, i in types {
		bt := _template_placeholder_base_constraint(c, ty, 0, act)
		if bt == ct.TYPE_NONE || bt == ct.TYPE_UNKNOWN || bt == ct.TYPE_ANY || bt == ct.TYPE_ERROR ||
			(bt == ct.TYPE_NEVER && act != nil && act.hit_cycle) {
			bt = ct.TYPE_STRING
		}
		if bt != ty {
			types[i] = bt
			changed = true
		}
	}
	if !changed {
		return ct.TYPE_STRING
	}
	res := eval_template_literal_type(c, texts, types)
	if res == ct.TYPE_ERROR || res == ct.TYPE_NONE {
		return ct.TYPE_STRING
	}
	return res
}

// Compute the base constraint of a deferred `String_Mapping` type (e.g. `Uppercase<T>` where
// `T extends "a" | "b"` -> `"A" | "B"`).
@(private = "package", require_results)
get_string_mapping_base_constraint :: proc(c: ^Checker, sm_id: ct.Type_Id) -> ct.Type_Id {
	sm := ct.store_string_mapping(&c.store, sm_id)
	if sm == nil {
		return ct.TYPE_STRING
	}
	if c.eval_depth >= MAX_EVAL_DEPTH {
		return ct.TYPE_STRING
	}
	sm_kind := sm.kind
	sm_target := sm.target
	c.eval_depth += 1
	defer c.eval_depth -= 1

	base_t := get_base_constraint_type(c, sm_target)
	if ct.store_kind(&c.store, sm_target) == .Template_Literal {
		base_t = get_template_literal_base_constraint(c, sm_target)
	} else if ct.store_kind(&c.store, sm_target) == .Indexed_Access {
		base_t = get_indexed_access_base_constraint(c, sm_target)
	}
	if base_t == ct.TYPE_NONE || base_t == ct.TYPE_UNKNOWN || base_t == ct.TYPE_ANY || base_t == ct.TYPE_ERROR {
		return ct.TYPE_STRING
	}
	if base_t == sm_target {
		return ct.TYPE_STRING
	}
	res := eval_string_mapping_type(c, sm_kind, base_t)
	if res == ct.TYPE_ERROR || res == ct.TYPE_NONE {
		return ct.TYPE_STRING
	}
	return res
}

// =============================================================================
// AST `infer` Parameter Discovery
// =============================================================================

@(private = "package")
_collect_infer_params_from_ast :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	tn: ast.Ts_Type,
	out: ^[dynamic]ct.Type_Id,
	in_readonly_tuple: bool = false,
) {
	if tn == nil {
		return
	}
	#partial switch n in tn {
	case ^ast.Ts_Infer_Type:
		if n != nil && n.type_parameter != nil {
			tp_id := _get_or_make_type_param(c, file_id, n.type_parameter)
			// Deduplicate same infer param symbol if referenced twice, validating TS2838
			// (multiple `infer U extends ...` declarations must have identical constraints).
			for existing in out^ {
				if existing == tp_id {
					if n.type_parameter.constraint != nil {
						second_con := get_type_from_type_node(c, file_id, n.type_parameter.constraint)
						existing_con := get_type_param_constraint(c, tp_id)
						if existing_con == ct.TYPE_NONE {
							if tpd := ct.store_type_param(&c.store, tp_id); tpd != nil {
								tpd.constraint = second_con
							}
						} else if c.diags != nil && !is_type_identical_to(c, existing_con, second_con) {
							emit_diag(
								c,
								file_id,
								n.type_parameter.span,
								diag.DIAG_T_INVALID_TYPE_PARAM,
								"infer_conflicting_constraints",
								type_string(c, existing_con),
								type_string(c, second_con),
							)
						}
					}
					return
				}
			}
			_, _ = append(out, tp_id)
		}
	case ^ast.Ts_Parenthesized_Type:
		if n != nil {
			_collect_infer_params_from_ast(c, file_id, n.type_annotation, out, in_readonly_tuple)
		}
	case ^ast.Ts_Array_Type:
		if n != nil {
			_collect_infer_params_from_ast(c, file_id, n.element_type, out)
		}
	case ^ast.Ts_Type_Operator:
		if n != nil {
			_collect_infer_params_from_ast(c, file_id, n.type_annotation, out, n.op == .Readonly)
		}
	case ^ast.Ts_Union_Type:
		if n != nil {
			for sub in n.types {
				_collect_infer_params_from_ast(c, file_id, sub, out)
			}
		}
	case ^ast.Ts_Intersection_Type:
		if n != nil {
			for sub in n.types {
				_collect_infer_params_from_ast(c, file_id, sub, out)
			}
		}
	case ^ast.Ts_Tuple_Type:
		if n != nil {
			for el in n.element_types {
				_collect_infer_from_tuple_elem(c, file_id, el, out, in_readonly_tuple)
			}
		}
	case ^ast.Ts_Named_Tuple_Member:
		if n != nil {
			_collect_infer_from_tuple_elem(c, file_id, n.element_type, out, in_readonly_tuple)
		}
	case ^ast.Ts_Type_Reference:
		if n != nil && n.type_arguments != nil {
			for arg in n.type_arguments.params {
				_collect_infer_params_from_ast(c, file_id, arg, out)
			}
		}
	case ^ast.Ts_Indexed_Access_Type:
		if n != nil {
			_collect_infer_params_from_ast(c, file_id, n.object_type, out)
			_collect_infer_params_from_ast(c, file_id, n.index_type, out)
		}
	case ^ast.Ts_Template_Literal_Type:
		if n != nil {
			for sub in n.types {
				unwrapped := _unwrap_paren_type_ast(sub)
				if inf, is_inf := unwrapped.(^ast.Ts_Infer_Type); is_inf && inf != nil && inf.type_parameter != nil {
					tp_id := _get_or_make_type_param(c, file_id, inf.type_parameter)
					// TS implied constraint: `infer U` in template literal defaults to `string` when unconstrained.
					if inf.type_parameter.constraint == nil {
						if tp := ct.store_type_param(&c.store, tp_id); tp != nil && tp.constraint == ct.TYPE_NONE {
							tp.constraint = ct.TYPE_STRING
						}
					}
					already := false
					for existing in out^ {
						if existing == tp_id {
							already = true
							break
						}
					}
					if !already {
						_, _ = append(out, tp_id)
					}
					continue
				}
				_collect_infer_params_from_ast(c, file_id, sub, out)
			}
		}
	case ^ast.Ts_Function_Type:
		if n != nil {
			if n.this_param != nil && n.this_param.type_annotation != nil {
				_collect_infer_params_from_ast(c, file_id, n.this_param.type_annotation, out)
			}
			_collect_infer_from_formal_params(c, file_id, n.params, out)
			if n.return_type != nil {
				_collect_infer_params_from_ast(c, file_id, n.return_type, out)
			}
		}
	case ^ast.Ts_Constructor_Type:
		if n != nil {
			_collect_infer_from_formal_params(c, file_id, n.params, out)
			if n.return_type != nil {
				_collect_infer_params_from_ast(c, file_id, n.return_type, out)
			}
		}
	case ^ast.Ts_Type_Literal:
		if n != nil {
			for m in n.members {
				switch s in m {
				case ^ast.Ts_Property_Signature:
					if s != nil && s.type_annotation != nil {
						_collect_infer_params_from_ast(c, file_id, s.type_annotation, out)
					}
				case ^ast.Ts_Method_Signature:
					if s != nil {
						if s.this_param != nil && s.this_param.type_annotation != nil {
							_collect_infer_params_from_ast(c, file_id, s.this_param.type_annotation, out)
						}
						_collect_infer_from_formal_params(c, file_id, s.params, out)
						if s.return_type != nil {
							_collect_infer_params_from_ast(c, file_id, s.return_type, out)
						}
					}
				case ^ast.Ts_Call_Signature_Declaration:
					if s != nil {
						if s.this_param != nil && s.this_param.type_annotation != nil {
							_collect_infer_params_from_ast(c, file_id, s.this_param.type_annotation, out)
						}
						_collect_infer_from_formal_params(c, file_id, s.params, out)
						if s.return_type != nil {
							_collect_infer_params_from_ast(c, file_id, s.return_type, out)
						}
					}
				case ^ast.Ts_Construct_Signature_Declaration:
					if s != nil {
						_collect_infer_from_formal_params(c, file_id, s.params, out)
						if s.return_type != nil {
							_collect_infer_params_from_ast(c, file_id, s.return_type, out)
						}
					}
				case ^ast.Ts_Index_Signature:
					if s != nil && s.type_annotation != nil {
						_collect_infer_params_from_ast(c, file_id, s.type_annotation, out)
					}
				}
			}
		}
	case ^ast.Ts_Mapped_Type:
		if n != nil && n.type_annotation != nil {
			_collect_infer_params_from_ast(c, file_id, n.type_annotation, out)
		}
	case ^ast.Ts_Type_Predicate:
		if n != nil && n.type_annotation != nil {
			_collect_infer_params_from_ast(c, file_id, n.type_annotation, out)
		}
	}
}

@(private = "file")
_collect_infer_from_tuple_elem :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	el: ast.Ts_Tuple_Elem,
	out: ^[dynamic]ct.Type_Id,
	in_readonly_tuple: bool = false,
) {
	if v, is_opt := el.(^ast.Ts_Optional_Type); is_opt {
		if v != nil {
			_collect_infer_params_from_ast(c, file_id, v.type_annotation, out)
		}
		return
	}
	if v, is_rest := el.(^ast.Ts_Rest_Type); is_rest {
		if v != nil {
			unwrapped := _unwrap_paren_type_ast(v.type_annotation)
			if named, is_named := unwrapped.(^ast.Ts_Named_Tuple_Member); is_named && named != nil {
				if ty, ty_ok := ast.ts_tuple_elem_as_type(named.element_type); ty_ok {
					unwrapped = _unwrap_paren_type_ast(ty)
				}
			}
			if inf, is_inf := unwrapped.(^ast.Ts_Infer_Type); is_inf && inf != nil && inf.type_parameter != nil {
				tp_id := _get_or_make_type_param(c, file_id, inf.type_parameter)
				// TS implied constraint: `...infer Tail` in tuple defaults to `unknown[]` (`tsgo` `checker.go:17235`).
				if inf.type_parameter.constraint == nil {
					if tp := ct.store_type_param(&c.store, tp_id); tp != nil && tp.constraint == ct.TYPE_NONE {
						implied := make_array_type(c, ct.TYPE_UNKNOWN, false)
						if tp_now := ct.store_type_param(&c.store, tp_id); tp_now != nil && tp_now.constraint == ct.TYPE_NONE {
							tp_now.constraint = implied
						}
					}
				}
				already := false
				for existing in out^ {
					if existing == tp_id {
						already = true
						break
					}
				}
				if !already {
					_, _ = append(out, tp_id)
				}
				return
			}
			_collect_infer_params_from_ast(c, file_id, v.type_annotation, out)
		}
		return
	}
	if named, is_named := el.(^ast.Ts_Named_Tuple_Member); is_named {
		if named != nil {
			_collect_infer_from_tuple_elem(c, file_id, named.element_type, out, in_readonly_tuple)
		}
		return
	}
	if ty, ok := ast.ts_tuple_elem_as_type(el); ok {
		_collect_infer_params_from_ast(c, file_id, ty, out, in_readonly_tuple)
	}
}

@(private = "file")
_collect_infer_from_formal_params :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	fp: ^ast.Formal_Parameters,
	out: ^[dynamic]ct.Type_Id,
) {
	if fp == nil {
		return
	}
	for &p in fp.items {
		if p.type_annotation != nil {
			_collect_infer_params_from_ast(c, file_id, p.type_annotation, out)
		}
	}
	if fp.rest != nil && fp.rest.type_annotation != nil {
		unwrapped := _unwrap_paren_type_ast(fp.rest.type_annotation)
		if inf, is_inf := unwrapped.(^ast.Ts_Infer_Type); is_inf && inf != nil && inf.type_parameter != nil {
			tp_id := _get_or_make_type_param(c, file_id, inf.type_parameter)
			if inf.type_parameter.constraint == nil {
				if tp := ct.store_type_param(&c.store, tp_id); tp != nil && tp.constraint == ct.TYPE_NONE {
					implied := make_array_type(c, ct.TYPE_UNKNOWN, false)
					if tp_now := ct.store_type_param(&c.store, tp_id); tp_now != nil && tp_now.constraint == ct.TYPE_NONE {
						tp_now.constraint = implied
					}
				}
			}
			already := false
			for existing in out^ {
				if existing == tp_id {
					already = true
					break
				}
			}
			if !already {
				_, _ = append(out, tp_id)
			}
		} else {
			_collect_infer_params_from_ast(c, file_id, fp.rest.type_annotation, out)
		}
	}
}

// =============================================================================
// Structural Pattern Matching for `infer U` (Co- & Contra-variant Candidates)
// =============================================================================

@(private = "package")
_Infer_Slot :: struct {
	covariant:     ct.Type_Id,
	contravariant: ct.Type_Id,
}

@(private = "package", require_results)
_match_infer_pattern :: proc(
	c: ^Checker,
	source_in, target_in: ct.Type_Id,
	infer_params: []ct.Type_Id,
	slots: []_Infer_Slot,
	depth: int,
	contravariant: bool,
	hit_instantiable: ^bool = nil,
) -> bool {
	if depth >= 32 || source_in == ct.TYPE_NONE || target_in == ct.TYPE_NONE {
		if hit_instantiable != nil {
			hit_instantiable^ = true
		}
		return true
	}
	source := _unwrap_algebra_wrapper(c, source_in)
	target := _unwrap_algebra_wrapper(c, target_in)

	// 1. Direct match on an `infer` type parameter:
	//    - Covariant positions union candidates (`make_union2`).
	//    - Contravariant positions intersect candidates (`make_intersection2`, e.g. `UnionToIntersection<U>`).
	for ip, idx in infer_params {
		if target == ip {
			if contravariant {
				if slots[idx].contravariant == ct.TYPE_NONE {
					slots[idx].contravariant = source
				} else if slots[idx].contravariant != source {
					slots[idx].contravariant, _ = ct.make_intersection2(&c.store, slots[idx].contravariant, source)
				}
			} else {
				if slots[idx].covariant == ct.TYPE_NONE {
					slots[idx].covariant = source
				} else if slots[idx].covariant != source {
					slots[idx].covariant, _ = ct.make_union2(&c.store, slots[idx].covariant, source)
				}
			}
			return true
		}
	}

	// 1b. Identical non-infer source & target (e.g. default type args `any == any` in
	//     `Iterator<T, any, any>` vs `Iterator<infer V, any, any>`) always match!
	if source == target && !_type_mentions_any_param(c, target, infer_params, 0) {
		return true
	}

	sh := ct.store_header(&c.store, source)
	th := ct.store_header(&c.store, target)
	if sh == nil || th == nil {
		if hit_instantiable != nil {
			hit_instantiable^ = true
		}
		return true
	}

	// When tracking `hit_instantiable` (sound definitely-false detection on generic containers),
	// any instantiable non-container on `source` or non-infer instantiable on `target` makes
	// structural failure uncertain (e.g. `{ then: T }` vs `{ then(...): any }` MUST defer!).
	if hit_instantiable != nil {
		#partial switch sh.kind {
		case .Type_Parameter, .Indexed_Access, .Conditional, .Mapped, .Substitution, .Index, .Template_Literal, .String_Mapping:
			hit_instantiable^ = true
			return false
		case .Intrinsic:
			if source == ct.TYPE_ANY || source == ct.TYPE_UNKNOWN {
				hit_instantiable^ = true
				return false
			}
		}
		#partial switch th.kind {
		case .Type_Parameter, .Indexed_Access, .Conditional, .Mapped, .Substitution, .Index:
			hit_instantiable^ = true
			return false
		}
	}

	// 2. Intersection target: e.g. `object & { then(onfulfilled: infer F, ...args: infer _): any }`.
	if th.kind == .Intersection {
		inter := ct.store_intersection(&c.store, target)
		if inter == nil {
			return true
		}
		m_stack: [8]ct.Type_Id = ---
		m_copy, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
		if len(m_copy) != len(inter.types) {
			if m_heap {
				delete(m_copy, c.heap_alloc)
			}
			if hit_instantiable != nil {
				hit_instantiable^ = true
			}
			return false
		}
		defer if m_heap {
			delete(m_copy, c.heap_alloc)
		}
		for m in m_copy {
			if !_match_infer_pattern(c, source, m, infer_params, slots, depth + 1, contravariant, hit_instantiable) {
				return false
			}
		}
		return true
	}

	// 3. Union target: e.g. `(infer U) | undefined` or `string | Box<infer U>`.
	if th.kind == .Union {
		if hit_instantiable != nil {
			hit_instantiable^ = true
		}
		u := ct.store_union(&c.store, target)
		if u == nil {
			return true
		}
		m_stack: [8]ct.Type_Id = ---
		m_copy, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
		if len(m_copy) != len(u.types) {
			if m_heap {
				delete(m_copy, c.heap_alloc)
			}
			return false
		}
		defer if m_heap {
			delete(m_copy, c.heap_alloc)
		}

		// When source is also a union, filter out source constituents already satisfied by
		// non-infer target constituents (e.g. `{ a: number } | undefined` vs `{ a: infer V } | undefined`).
		eff_source := source
		if sh.kind == .Union {
			if su := ct.store_union(&c.store, source); su != nil && len(su.types) > 0 {
				su_stack: [16]ct.Type_Id = ---
				su_copy, su_heap := _stack_or_heap_copy(su.types, su_stack[:], c.heap_alloc)
				defer if su_heap {
					delete(su_copy, c.heap_alloc)
				}
				rem_stack: [16]ct.Type_Id = ---
				rem, rem_heap := _stack_or_heap_alloc(ct.Type_Id, rem_stack[:], len(su_copy), c.heap_alloc)
				defer if rem_heap {
					delete(rem, c.heap_alloc)
				}
				rem_len := 0
				for sm in su_copy {
					matched_non_infer := false
					for tm in m_copy {
						if !_type_mentions_any_param(c, tm, infer_params, 0) && is_type_assignable_to(c, sm, tm) {
							matched_non_infer = true
							break
						}
					}
					if !matched_non_infer {
						rem[rem_len] = sm
						rem_len += 1
					}
				}
				if rem_len > 0 && rem_len < len(su_copy) {
					eff_source, _ = ct.make_union(&c.store, rem[:rem_len])
				}
			}
		}

		for m in m_copy {
			if _type_mentions_any_param(c, m, infer_params, 0) {
				_ = _match_infer_pattern(c, eff_source, m, infer_params, slots, depth + 1, contravariant, hit_instantiable)
			}
		}
		return true
	}

	// 4. Union source against structured non-union target: distribute matching across every
	//    constituent so covariant positions union and contravariant positions intersect
	//    (handles `((k: A) => void) | ((k: B) => void)` -> `A & B` for any union arity).
	if sh.kind == .Union {
		su := ct.store_union(&c.store, source)
		if su == nil || len(su.types) == 0 {
			return false
		}
		s_stack: [16]ct.Type_Id = ---
		s_copy, s_heap := _stack_or_heap_copy(su.types, s_stack[:], c.heap_alloc)
		if len(s_copy) != len(su.types) {
			if s_heap {
				delete(s_copy, c.heap_alloc)
			}
			if hit_instantiable != nil {
				hit_instantiable^ = true
			}
			return false
		}
		defer if s_heap {
			delete(s_copy, c.heap_alloc)
		}
		for sm in s_copy {
			if !_match_infer_pattern(c, sm, target, infer_params, slots, depth + 1, contravariant, hit_instantiable) {
				return false
			}
		}
		return true
	}

	// 5. Template literal pattern matching: `` S extends `${infer Head}-${infer Tail}` ``!
	if th.kind == .Template_Literal {
		return _match_infer_template_literal(c, source, target, infer_params, slots, depth + 1, contravariant, hit_instantiable)
	}

	// 6. Tuple / variadic tuple pattern matching: `[infer First, ...infer Rest]`, `[...infer Init, infer Last]`!
	if th.kind == .Tuple {
		return _match_infer_tuple(c, source, target, infer_params, slots, depth + 1, contravariant, hit_instantiable)
	}

	// 7. Object / Function / Constructor / Generic Type_Reference pattern matching.
	if th.kind == .Object {
		return _match_infer_object(c, source, target, infer_params, slots, depth + 1, contravariant, hit_instantiable)
	}

	// 8. Deferred Mapped pattern matching (e.g. `{ [K in keyof T]: string extends K ? never : K }`
	//    against `{ [_ in keyof T]: infer U }` -> infers `U` from the mapped value template!).
	if th.kind == .Mapped && sh.kind == .Mapped {
		smd := _ensure_mapped_template_populated(c, source)
		tmd := _ensure_mapped_template_populated(c, target)
		if smd != nil && tmd != nil &&
			smd.name_type == ct.TYPE_NONE && tmd.name_type == ct.TYPE_NONE &&
			smd.constraint_type != ct.TYPE_NONE && tmd.constraint_type != ct.TYPE_NONE &&
			smd.template_type != ct.TYPE_NONE && tmd.template_type != ct.TYPE_NONE {
			s_con := smd.constraint_type
			t_con := tmd.constraint_type
			if s_con == t_con || is_type_assignable_to(c, s_con, t_con) {
				s_val := substitute_indexed_mapped_type(c, source, s_con)
				t_val := instantiate_type(c, tmd.template_type, tmd.mapper) if tmd.mapper != ct.MAPPER_ID_NONE else tmd.template_type
				if s_val != ct.TYPE_NONE && t_val != ct.TYPE_NONE {
					return _match_infer_pattern(c, s_val, t_val, infer_params, slots, depth + 1, contravariant, hit_instantiable)
				}
			}
		}
	}

	return true
}

@(private = "file", require_results)
_match_infer_template_literal :: proc(
	c: ^Checker,
	source, target: ct.Type_Id,
	infer_params: []ct.Type_Id,
	slots: []_Infer_Slot,
	depth: int,
	contravariant: bool,
	hit_instantiable: ^bool = nil,
) -> bool {
	if source == ct.TYPE_ANY && hit_instantiable == nil {
		return true
	}
	ttpl := ct.store_template_literal(&c.store, target)
	if ttpl == nil || len(ttpl.texts) == 0 {
		return false
	}
	t_texts, e1 := make([]string, len(ttpl.texts), c.heap_alloc)
	t_types, e2 := make([]ct.Type_Id, len(ttpl.types), c.heap_alloc)
	if e1 != nil || e2 != nil {
		delete(t_texts, c.heap_alloc)
		delete(t_types, c.heap_alloc)
		return false
	}
	defer {
		delete(t_texts, c.heap_alloc)
		delete(t_types, c.heap_alloc)
	}
	copy(t_texts, ttpl.texts)
	copy(t_types, ttpl.types)

	// Case A: Source is a concrete String_Literal!
	if lit := ct.store_literal(&c.store, source); lit != nil && lit.kind == .String {
		text := lit.raw_text
		prefix := t_texts[0]
		suffix := t_texts[len(t_texts) - 1]
		if !strings.has_prefix(text, prefix) || !strings.has_suffix(text, suffix) {
			return false
		}
		if len(text) < len(prefix) + len(suffix) {
			return false
		}

		pos := len(prefix)
		end := len(text) - len(suffix)
		n_holes := len(t_types)

		for i in 0 ..< n_holes {
			piece := ""
			if i == n_holes - 1 {
				piece = text[pos:end]
				pos = end
			} else {
				sep := t_texts[i + 1]
				if len(sep) > 0 {
					idx := strings.index(text[pos:end], sep)
					if idx < 0 {
						return false
					}
					piece = text[pos : pos + idx]
					pos += idx + len(sep)
				} else {
					// Adjacent placeholders (`${infer First}${infer Rest}`):
					// if concrete string literal, match it; else consume 1 UTF-8 codepoint (TS semantics!).
					if h_lit := ct.store_literal(&c.store, t_types[i]); h_lit != nil && h_lit.kind == .String {
						if !strings.has_prefix(text[pos:end], h_lit.raw_text) {
							return false
						}
						piece = h_lit.raw_text
						pos += len(h_lit.raw_text)
					} else {
						if pos >= end {
							return false
						}
						_, r_len := utf8.decode_rune_in_string(text[pos:end])
						if r_len <= 0 {
							r_len = 1
						}
						piece = text[pos : pos + r_len]
						pos += r_len
					}
				}
			}

			piece_t := _template_piece_to_type(c, piece, t_types[i], infer_params)
			if !_match_infer_pattern(c, piece_t, t_types[i], infer_params, slots, depth + 1, contravariant) {
				return false
			}
		}
		return pos == end
	}

	// Case B: Source is also a Template_Literal with matching spans!
	if ct.store_kind(&c.store, source) == .Template_Literal {
		stpl := ct.store_template_literal(&c.store, source)
		if stpl != nil && len(stpl.texts) == len(t_texts) && len(stpl.types) == len(t_types) {
			if !strings.has_prefix(stpl.texts[0], t_texts[0]) ||
				!strings.has_suffix(stpl.texts[len(stpl.texts) - 1], t_texts[len(t_texts) - 1]) {
				return false
			}
			for i in 1 ..< len(t_texts) - 1 {
				if stpl.texts[i] != t_texts[i] {
					return false
				}
			}
			s_types, st_err := make([]ct.Type_Id, len(stpl.types), c.heap_alloc)
			if st_err != nil {
				return false
			}
			defer delete(s_types, c.heap_alloc)
			copy(s_types, stpl.types)
			for i in 0 ..< len(t_types) {
				if !_match_infer_pattern(c, s_types[i], t_types[i], infer_params, slots, depth + 1, contravariant) {
					return false
				}
			}
			return true
		}
	}

	return false
}

// Convert a matched template literal substring into a string literal — OR, per TS 4.8,
// into a number/boolean/bigint literal when matching `infer U extends number/boolean/bigint`!
@(private = "file", require_results)
_template_piece_to_type :: proc(
	c: ^Checker,
	piece: string,
	hole: ct.Type_Id,
	infer_params: []ct.Type_Id,
) -> ct.Type_Id {
	is_infer := false
	for ip in infer_params {
		if ip == hole {
			is_infer = true
			break
		}
	}
	if is_infer {
		if tp := ct.store_type_param(&c.store, hole); tp != nil && tp.constraint != ct.TYPE_NONE {
			cf := ct.store_flags(&c.store, tp.constraint)
			if (cf & ct.TYPE_FLAGS_NUMBER_LIKE) != {} {
				if v, ok := _parse_ts_number_str(piece); ok {
					nl, _ := ct.make_number_literal(&c.store, v)
					return nl
				}
			} else if (cf & ct.TYPE_FLAGS_BOOLEAN_LIKE) != {} {
				if piece == "true" {
					return ct.TYPE_TRUE
				}
				if piece == "false" {
					return ct.TYPE_FALSE
				}
			} else if (cf & ct.TYPE_FLAGS_BIGINT_LIKE) != {} {
				if _is_ts_bigint_str(piece) {
					atom := intern_str(c, piece)
					bl, _ := ct.make_bigint_literal(&c.store, atom, piece)
					return bl
				}
			}
		}
	}
	atom := intern_str(c, piece)
	sl, _ := ct.make_string_literal(&c.store, atom, piece)
	return sl
}

@(private = "file", require_results)
_match_infer_tuple :: proc(
	c: ^Checker,
	source, target: ct.Type_Id,
	infer_params: []ct.Type_Id,
	slots: []_Infer_Slot,
	depth: int,
	contravariant: bool,
	hit_instantiable: ^bool = nil,
) -> bool {
	if source == ct.TYPE_ANY && hit_instantiable == nil {
		return true
	}
	tt := ct.store_tuple(&c.store, target)
	if tt == nil {
		return false
	}
	t_len := len(tt.elem_types)
	t_elems, e1 := make([]ct.Type_Id, t_len, c.heap_alloc)
	t_flags, e2 := make([]ct.Tuple_Elem_Flags, t_len, c.heap_alloc)
	if e1 != nil || e2 != nil {
		delete(t_elems, c.heap_alloc)
		delete(t_flags, c.heap_alloc)
		if hit_instantiable != nil {
			hit_instantiable^ = true
		}
		return false
	}
	defer {
		delete(t_elems, c.heap_alloc)
		delete(t_flags, c.heap_alloc)
	}
	copy(t_elems, tt.elem_types)
	copy(t_flags, tt.elem_flags)

	// Locate rest / variadic element in target pattern if present.
	t_rest_idx := -1
	for i in 0 ..< t_len {
		if (.Rest in t_flags[i]) || (.Variadic in t_flags[i]) {
			t_rest_idx = i
			break
		}
	}

	// Source is an Array (e.g. `number[]` matching `[...infer R]` or `[...(infer E)[]]`).
	if s_arr_el, _, s_is_arr := get_array_element_type(c, source); s_is_arr {
		if t_len == 1 && t_rest_idx == 0 {
			if .Variadic in t_flags[0] {
				return _match_infer_pattern(c, source, t_elems[0], infer_params, slots, depth + 1, contravariant, hit_instantiable)
			}
			return _match_infer_pattern(c, s_arr_el, t_elems[0], infer_params, slots, depth + 1, contravariant, hit_instantiable)
		}
		return false
	}

	if ct.store_kind(&c.store, source) != .Tuple {
		return false
	}
	st := ct.store_tuple(&c.store, source)
	if st == nil {
		return false
	}
	s_len := len(st.elem_types)
	s_ro := st.is_readonly
	s_elems, se1 := make([]ct.Type_Id, s_len, c.heap_alloc)
	s_flags, se2 := make([]ct.Tuple_Elem_Flags, s_len, c.heap_alloc)
	s_names: []str.Atom
	if len(st.elem_names) > 0 {
		s_names, _ = make([]str.Atom, len(st.elem_names), c.heap_alloc)
		copy(s_names, st.elem_names)
	}
	if se1 != nil || se2 != nil {
		delete(s_elems, c.heap_alloc)
		delete(s_flags, c.heap_alloc)
		delete(s_names, c.heap_alloc)
		if hit_instantiable != nil {
			hit_instantiable^ = true
		}
		return false
	}
	defer {
		delete(s_elems, c.heap_alloc)
		delete(s_flags, c.heap_alloc)
		delete(s_names, c.heap_alloc)
	}
	copy(s_elems, st.elem_types)
	copy(s_flags, st.elem_flags)

	if hit_instantiable != nil {
		for ef in s_flags {
			if .Variadic in ef {
				hit_instantiable^ = true
				return false
			}
		}
	}

	// No rest/variadic in target pattern: fixed positional match.
	if t_rest_idx < 0 {
		if s_len > t_len {
			return false
		}
		for i in 0 ..< t_len {
			if i < s_len {
				if !_match_infer_pattern(c, s_elems[i], t_elems[i], infer_params, slots, depth + 1, contravariant, hit_instantiable) {
					return false
				}
			} else if .Optional not_in t_flags[i] {
				return false
			}
		}
		return true
	}

	// Target has rest/variadic at `t_rest_idx`: split into prefix `0..pre`, middle, suffix `suf`.
	pre := t_rest_idx
	suf := t_len - t_rest_idx - 1
	if s_len < pre + suf {
		return false
	}

	// Match leading prefix.
	for i in 0 ..< pre {
		if (.Rest in s_flags[i]) || (.Variadic in s_flags[i]) {
			return false
		}
		if !_match_infer_pattern(c, s_elems[i], t_elems[i], infer_params, slots, depth + 1, contravariant, hit_instantiable) {
			return false
		}
	}

	// Match trailing suffix.
	for j in 0 ..< suf {
		si := s_len - suf + j
		ti := t_rest_idx + 1 + j
		if (.Rest in s_flags[si]) || (.Variadic in s_flags[si]) {
			return false
		}
		if !_match_infer_pattern(c, s_elems[si], t_elems[ti], infer_params, slots, depth + 1, contravariant, hit_instantiable) {
			return false
		}
	}

	// Match middle slice `s_elems[pre ..< s_len - suf]`.
	mid_end := s_len - suf
	if .Variadic in t_flags[t_rest_idx] {
		mid_names := s_names[pre:mid_end] if len(s_names) >= mid_end else nil
		mid_tup := eval_tuple_type(c, s_elems[pre:mid_end], s_flags[pre:mid_end], mid_names, s_ro)
		return _match_infer_pattern(c, mid_tup, t_elems[t_rest_idx], infer_params, slots, depth + 1, contravariant, hit_instantiable)
	}

	// `.Rest` element (e.g. `...(infer E)[]`).
	if mid_end > pre {
		mid_u, _ := ct.make_union(&c.store, s_elems[pre:mid_end])
		return _match_infer_pattern(c, mid_u, t_elems[t_rest_idx], infer_params, slots, depth + 1, contravariant, hit_instantiable)
	}
	return _match_infer_pattern(c, ct.TYPE_NEVER, t_elems[t_rest_idx], infer_params, slots, depth + 1, contravariant, hit_instantiable)
}

@(private = "file", require_results)
_match_infer_object :: proc(
	c: ^Checker,
	source, target: ct.Type_Id,
	infer_params: []ct.Type_Id,
	slots: []_Infer_Slot,
	depth: int,
	contravariant: bool,
	hit_instantiable: ^bool = nil,
) -> bool {
	if source == ct.TYPE_ANY && hit_instantiable == nil {
		return true
	}
	sh := ct.store_header(&c.store, source)
	th := ct.store_header(&c.store, target)
	if sh == nil || th == nil {
		return false
	}
	s_kind := sh.kind
	s_sym := sh.symbol
	t_obj_flags := th.object_flags
	t_sym := th.symbol

	// 1. Generic Type_Reference matching (`Promise<number>` vs `Promise<infer V>`, `Map<K, V>` vs `Map<infer K, infer V>`,
	// `Array<string>` vs `Array<infer E>`, `Tuple` vs `Array<infer E>`).
	if (.Reference in t_obj_flags) {
		tobj := ct.store_object(&c.store, target)
		t_type_args := ct.object_type_args(&c.store, tobj)
		if tobj != nil && len(t_type_args) > 0 {
			// Tuple vs Array<infer E> / ReadonlyArray<infer E>.
			if t_arr_el, _, t_is_arr := get_array_element_type(c, target); t_is_arr {
				if s_kind == .Tuple {
					return _match_infer_pattern(c, _tuple_element_union(c, source), t_arr_el, infer_params, slots, depth + 1, contravariant, hit_instantiable)
				}
				if s_arr_el, _, s_is_arr := get_array_element_type(c, source); s_is_arr {
					return _match_infer_pattern(c, s_arr_el, t_arr_el, infer_params, slots, depth + 1, contravariant, hit_instantiable)
				}
			}

			// Direct same-target or same-symbol Type_Reference match.
			if s_kind == .Object {
				sobj := ct.store_object(&c.store, source)
				s_type_args := ct.object_type_args(&c.store, sobj)
				if sobj != nil && len(s_type_args) == len(t_type_args) &&
					((sobj.target != ct.TYPE_NONE && sobj.target == tobj.target) ||
						(s_sym != binder.SYMBOL_ID_NONE && s_sym == t_sym)) {
					s_args, sa_err := make([]ct.Type_Id, len(s_type_args), c.heap_alloc)
					t_args, ta_err := make([]ct.Type_Id, len(t_type_args), c.heap_alloc)
					if sa_err == nil && ta_err == nil {
						copy(s_args, s_type_args)
						copy(t_args, t_type_args)
						ok := true
						for i in 0 ..< len(s_args) {
							if !_match_infer_pattern(c, s_args[i], t_args[i], infer_params, slots, depth + 1, contravariant, hit_instantiable) {
								ok = false
								break
							}
						}
						delete(s_args, c.heap_alloc)
						delete(t_args, c.heap_alloc)
						return ok
					}
					delete(s_args, c.heap_alloc)
					delete(t_args, c.heap_alloc)
				}
			}

			// Check base types of `source` (e.g. `RegExpMatchArray extends Array<string>` vs `Array<infer E>`).
			// For unmaterialized lazy generic `Type_Reference`s (e.g. Kysely `SelectQueryBuilder<DB, TB, O>`),
			// inspect `sobj.target`'s base types first so we NEVER eagerly materialize 80+ methods!
			if s_kind == .Object && t_sym != binder.SYMBOL_ID_NONE {
				sh_now := ct.store_header(&c.store, source)
				if sh_now != nil && (.Reference in sh_now.object_flags) && (.Members_Resolved not_in sh_now.object_flags) {
					if sobj_ref := ct.store_object(&c.store, source); sobj_ref != nil && sobj_ref.target != ct.TYPE_NONE {
						ref_tgt := sobj_ref.target
						ensure_object_members_resolved(c, ref_tgt)
						if tgt_obj := ct.store_object(&c.store, ref_tgt); tgt_obj != nil {
							matched_base := ct.TYPE_NONE
							for b in ct.object_base_types(&c.store, tgt_obj) {
								if bh := ct.store_header(&c.store, b); bh != nil && bh.symbol == t_sym {
									matched_base = b
									break
								}
							}
							if matched_base != ct.TYPE_NONE {
								ref_m := _get_or_create_ref_mapper(c, source, ref_tgt)
								inst_base := instantiate_type(c, matched_base, ref_m) if ref_m != ct.MAPPER_ID_NONE else matched_base
								return _match_infer_object(c, inst_base, target, infer_params, slots, depth + 1, contravariant, hit_instantiable)
							}
						}
					}
				} else {
					ensure_object_members_resolved(c, source)
					if sobj_now := ct.store_object(&c.store, source); sobj_now != nil {
						s_bases := ct.object_base_types(&c.store, sobj_now)
						if len(s_bases) > 0 {
							bases, b_err := make([]ct.Type_Id, len(s_bases), c.heap_alloc)
							if b_err == nil {
								copy(bases, s_bases)
								for b in bases {
									bh := ct.store_header(&c.store, b)
									if bh != nil && bh.symbol == t_sym {
										ok := _match_infer_object(c, b, target, infer_params, slots, depth + 1, contravariant, hit_instantiable)
										delete(bases, c.heap_alloc)
										return ok
									}
								}
								delete(bases, c.heap_alloc)
							}
						}
					}
				}
			}
		}
	}

	ensure_object_members_resolved(c, target)
	tobj := ct.store_object(&c.store, target)
	if tobj == nil {
		return false
	}

	// 2. Call signatures: `(...args: infer P) => infer R`!
	if len(ct.object_call_sigs(&c.store, tobj)) > 0 {
		// Fast lazy check: an unmaterialized generic `Type_Reference` whose target interface/class
		// has zero call signatures cannot match a callable pattern (avoids eagerly materializing
		// 80+ method interfaces like `SelectQueryBuilder<DB, TB, O>`!).
		if s_kind == .Object {
			if sh_now := ct.store_header(&c.store, source); sh_now != nil &&
				(.Reference in sh_now.object_flags) && (.Members_Resolved not_in sh_now.object_flags) {
				if sobj_ref := ct.store_object(&c.store, source); sobj_ref != nil && sobj_ref.target != ct.TYPE_NONE {
					ref_tgt := sobj_ref.target
					ensure_object_members_resolved(c, ref_tgt)
					if tgt_obj := ct.store_object(&c.store, ref_tgt); tgt_obj != nil && len(ct.object_call_sigs(&c.store, tgt_obj)) == 0 {
						return false
					}
				}
			}
		}
		sbuf: _Sig_Buf
		defer _sig_buf_destroy(&sbuf)
		_collect_signatures_buf(c, source, false, &sbuf)
		s_sigs := _sig_buf_slice(&sbuf)
		if len(s_sigs) == 0 {
			return false
		}
		// Match target call signatures against source's trailing overload signatures pairwise
		// (matching TS `inferFromSignatures`: 1 target sig matches the LAST source overload;
		// N target sigs match the last N source overloads in order, e.g. Zustand `StoreDevtools`).
		t_sigs_raw := ct.object_call_sigs(&c.store, ct.store_object(&c.store, target))
		t_sigs_stack: [8]ct.Sig_Id = ---
		t_sigs, t_sigs_heap := _stack_or_heap_copy(t_sigs_raw, t_sigs_stack[:], c.heap_alloc)
		defer if t_sigs_heap {
			delete(t_sigs, c.heap_alloc)
		}
		if len(t_sigs) != len(t_sigs_raw) {
			return false
		}
		s_count := len(s_sigs)
		t_count := len(t_sigs)
		for ti in 0 ..< t_count {
			si := (s_count - t_count + ti) if s_count >= t_count else (0 if ti < t_count - s_count else ti - (t_count - s_count))
			if !_match_infer_signature(c, s_sigs[si], t_sigs[ti], infer_params, slots, depth + 1, contravariant, hit_instantiable) {
				return false
			}
		}
	}

	// 3. Construct signatures: `abstract new (...args: infer P) => infer R`!
	if len(ct.object_construct_sigs(&c.store, ct.store_object(&c.store, target))) > 0 {
		if s_kind == .Object {
			if sh_now := ct.store_header(&c.store, source); sh_now != nil &&
				(.Reference in sh_now.object_flags) && (.Members_Resolved not_in sh_now.object_flags) {
				if sobj_ref := ct.store_object(&c.store, source); sobj_ref != nil && sobj_ref.target != ct.TYPE_NONE {
					ref_tgt := sobj_ref.target
					ensure_object_members_resolved(c, ref_tgt)
					if tgt_obj := ct.store_object(&c.store, ref_tgt); tgt_obj != nil && len(ct.object_construct_sigs(&c.store, tgt_obj)) == 0 {
						return false
					}
				}
			}
		}
		sbuf: _Sig_Buf
		defer _sig_buf_destroy(&sbuf)
		_collect_signatures_buf(c, source, true, &sbuf)
		s_sigs := _sig_buf_slice(&sbuf)
		if len(s_sigs) == 0 {
			return false
		}
		t_sigs_raw := ct.object_construct_sigs(&c.store, ct.store_object(&c.store, target))
		t_sigs_stack: [8]ct.Sig_Id = ---
		t_sigs, t_sigs_heap := _stack_or_heap_copy(t_sigs_raw, t_sigs_stack[:], c.heap_alloc)
		defer if t_sigs_heap {
			delete(t_sigs, c.heap_alloc)
		}
		if len(t_sigs) != len(t_sigs_raw) {
			return false
		}
		s_count := len(s_sigs)
		t_count := len(t_sigs)
		for ti in 0 ..< t_count {
			si := (s_count - t_count + ti) if s_count >= t_count else (0 if ti < t_count - s_count else ti - (t_count - s_count))
			if !_match_infer_signature(c, s_sigs[si], t_sigs[ti], infer_params, slots, depth + 1, contravariant, hit_instantiable) {
				return false
			}
		}
	}

	// 4. Structural properties: `T extends { prop: infer V }` & `Promise<T> extends PromiseLike<infer V>`!
	t_prop_count := len(ct.object_props(&c.store, ct.store_object(&c.store, target)))
	for i in 0 ..< t_prop_count {
		tp := ct.object_props(&c.store, ct.store_object(&c.store, target))[i]
		sp, found := get_property_of_type(c, source, tp.name)
		if !found {
			if .Optional in tp.flags {
				continue
			}
			if hit_instantiable != nil {
				if iv, has_idx := get_index_value_of_type(c, source, ct.TYPE_STRING); has_idx {
					if iv == ct.TYPE_ANY || _is_instantiable_type(c, iv) {
						hit_instantiable^ = true
					}
				}
			}
			return false
		}
		sp_t, tp_t := _normalize_infer_prop_types(c, sp, tp)
		if !_match_infer_pattern(c, sp_t, tp_t, infer_params, slots, depth + 1, contravariant, hit_instantiable) {
			return false
		}
	}

	// 5. Index signatures: `T extends { [k: string]: infer V }`!
	t_idx_count := len(ct.object_index_infos(&c.store, ct.store_object(&c.store, target)))
	for i in 0 ..< t_idx_count {
		t_idx := ct.object_index_infos(&c.store, ct.store_object(&c.store, target))[i]
		if s_val, has_idx := get_index_value_of_type(c, source, t_idx.key_type); has_idx {
			if !_match_infer_pattern(c, s_val, t_idx.value_type, infer_params, slots, depth + 1, contravariant, hit_instantiable) {
				return false
			}
		} else if s_kind == .Object {
			// Anonymous object literal props against index sig value type.
			ensure_object_members_resolved(c, source)
			sobj := ct.store_object(&c.store, source)
			s_props := ct.object_props(&c.store, sobj)
			if sobj != nil && len(s_props) > 0 {
				vals, v_err := make([]ct.Type_Id, len(s_props), c.heap_alloc)
				if v_err == nil {
					for p, pi in s_props {
						vals[pi] = p.type_id
					}
					u, _ := ct.make_union(&c.store, vals)
					delete(vals, c.heap_alloc)
					if !_match_infer_pattern(c, u, t_idx.value_type, infer_params, slots, depth + 1, contravariant, hit_instantiable) {
						return false
					}
				}
			}
		}
	}

	return true
}

// Symmetric optional property normalization for conditional `infer` matching:
// when target property `tp` is optional (under `strictNullChecks && !exactOptionalPropertyTypes`):
// - if source `sp` is also optional (e.g. from `Omit`/`Partial` where `sp.type_id` already
//   absorbed `| undefined`), strip `undefined` from `sp_t` when non-empty so `{ p?: infer U }`
//   captures `T` and `{ p?: Fn }` matches cleanly (preserving `.Object` target for overload matching);
//   if `sp_t` is strictly `undefined`, union `tp_t` with `undefined`.
// - if source `sp` is required (e.g. `{ p: Fn | undefined }`), union `tp_t` with `undefined`.
@(private = "package", require_results)
_normalize_infer_prop_types :: proc(
	c: ^Checker,
	sp, tp: ct.Prop_Info,
) -> (sp_t, tp_t: ct.Type_Id) {
	sp_t = sp.type_id
	tp_t = tp.type_id
	if (.Optional in tp.flags) && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
		if .Optional in sp.flags {
			stripped := _strip_undefined(c, sp_t)
			if stripped != ct.TYPE_NEVER {
				sp_t = stripped
			} else if tp_t != ct.TYPE_NONE {
				tp_t, _ = ct.make_union2(&c.store, tp_t, ct.TYPE_UNDEFINED)
			}
		} else if tp_t != ct.TYPE_NONE {
			tp_t, _ = ct.make_union2(&c.store, tp_t, ct.TYPE_UNDEFINED)
		}
	}
	return sp_t, tp_t
}

@(private = "file", require_results)
_match_infer_signature :: proc(
	c: ^Checker,
	s_sig_id, t_sig_id: ct.Sig_Id,
	infer_params: []ct.Type_Id,
	slots: []_Infer_Slot,
	depth: int,
	contravariant: bool,
	hit_instantiable: ^bool = nil,
) -> bool {
	ssig := ct.store_signature(&c.store, s_sig_id)
	tsig := ct.store_signature(&c.store, t_sig_id)
	if ssig == nil || tsig == nil {
		return false
	}
	// When matching a generic source signature `<T extends C>(...) => R` against a non-generic
	// conditional `infer` target `(...args: infer A) => infer R`, erase source type parameters
	// to their constraints (or `unknown` if unconstrained) so unbound `T` never leaks!
	if len(ssig.type_params) > 0 && len(tsig.type_params) == 0 {
		tp_stack: [8]ct.Type_Id = ---
		tps, tp_heap := _stack_or_heap_copy(ssig.type_params, tp_stack[:], c.heap_alloc)
		defer if tp_heap {
			delete(tps, c.heap_alloc)
		}
		if len(tps) == len(ssig.type_params) {
			val_stack: [8]ct.Type_Id = ---
			vals, val_heap := _stack_or_heap_alloc(ct.Type_Id, val_stack[:], len(tps), c.heap_alloc)
			defer if val_heap {
				delete(vals, c.heap_alloc)
			}
			if len(vals) == len(tps) {
				for tp, i in tps {
					con := get_type_param_constraint(c, tp)
					if con != ct.TYPE_NONE && con != ct.TYPE_ERROR && con != tp {
						if i > 0 {
							prev_m, _ := ct.make_array_mapper(&c.store, tps[:i], vals[:i])
							con = instantiate_type(c, con, prev_m)
						}
						vals[i] = con
					} else {
						vals[i] = ct.TYPE_UNKNOWN
					}
				}
				erase_m, _ := ct.make_array_mapper(&c.store, tps, vals)
				erased_s := instantiate_signature(c, s_sig_id, erase_m, true)
				if esig := ct.store_signature(&c.store, erased_s); esig != nil {
					ssig = esig
				}
				tsig = ct.store_signature(&c.store, t_sig_id)
				if tsig == nil {
					return false
				}
			}
		}
	}
	s := ssig^
	t := tsig^
	param_contra := !contravariant

	// Structural type-predicate mismatch is independent of free type parameters in `s`:
	// check BEFORE matching parameters so `hit_instantiable` is not dirtied on e.g.
	// `(x: In) => boolean` vs `(x: any, ...rest: any) => x is infer U`.
	if t.predicate.kind != .None && s.predicate.kind != t.predicate.kind {
		return false
	}

	// Match `this` parameter if target specifies one (e.g. `ThisParameterType<T>`).
	if t.this_param != ct.TYPE_NONE {
		s_this := s.this_param if s.this_param != ct.TYPE_NONE else ct.TYPE_UNKNOWN
		if !_match_infer_pattern(c, s_this, t.this_param, infer_params, slots, depth + 1, param_contra, hit_instantiable) {
			return false
		}
	}

	t_fixed := len(t.params) - (1 if t.has_rest else 0)

	// Match leading fixed positional parameters (contravariant position).
	for i in 0 ..< t_fixed {
		tp_t, t_ok := _sig_param_type_at(c, &t, i)
		if !t_ok {
			tp_t = t.params[i].type_id
		}
		if i < len(s.params) {
			sp_t, ok := _sig_param_type_at(c, &s, i)
			if ok {
				if !_match_infer_pattern(c, sp_t, tp_t, infer_params, slots, depth + 1, param_contra, hit_instantiable) {
					return false
				}
			}
		} else if s.has_rest {
			sp_t, ok := _sig_param_type_at(c, &s, i)
			if ok {
				if !_match_infer_pattern(c, sp_t, tp_t, infer_params, slots, depth + 1, param_contra, hit_instantiable) {
					return false
				}
			}
		} else if !t.params[i].is_optional {
			// Source has fewer params (valid in JS/TS for `(x: T) => void` vs `() => void`, infer `never` or `unknown`).
			if _type_mentions_any_param(c, t.params[i].type_id, infer_params, 0) {
				return false
			}
		}
	}

	// Match target rest parameter (`...args: infer P`) as a Tuple of source's remaining params (contravariant).
	if t.has_rest && len(t.params) > 0 {
		t_rest_type := t.params[len(t.params) - 1].type_id
		rem_tuple := _build_params_tuple(c, &s, t_fixed)
		if !_match_infer_pattern(c, rem_tuple, t_rest_type, infer_params, slots, depth + 1, param_contra, hit_instantiable) {
			return false
		}
	}

	// Match type predicate (`(arg: any) => arg is infer R` / `asserts arg is infer R`).
	if t.predicate.kind != .None {
		if s.predicate.kind != t.predicate.kind {
			return false
		}
		if t.predicate.type_id != ct.TYPE_NONE {
			if s.predicate.type_id == ct.TYPE_NONE {
				return false
			}
			if !_match_infer_pattern(c, s.predicate.type_id, t.predicate.type_id, infer_params, slots, depth + 1, contravariant, hit_instantiable) {
				return false
			}
		}
	}

	// Match return type (`infer R`, covariant position).
	if !_match_infer_pattern(c, s.return_type, t.return_type, infer_params, slots, depth + 1, contravariant, hit_instantiable) {
		return false
	}

	return true
}

// Convert signature parameters starting at `start_idx` into a Tuple type (for `Parameters<F>` / `ConstructorParameters<C>`
// and partial prefix matching like `T extends (c: HTMLElement, ...args: infer P) => infer R`).
@(private = "file", require_results)
_build_params_tuple :: proc(c: ^Checker, sig: ^ct.Signature, start_idx: int) -> ct.Type_Id {
	// If `start_idx` falls at or inside a trailing rest parameter (e.g. `(...args: [HTMLElement, Matcher, Opts?]) => T`
	// with `start_idx == 1`, or `(...args: string[]) => void` with `start_idx == 1`), slice into that rest parameter!
	if sig.has_rest && len(sig.params) > 0 && start_idx >= len(sig.params) - 1 {
		rest_offset := start_idx - (len(sig.params) - 1)
		rest_t := sig.params[len(sig.params) - 1].type_id
		rest_u := _unwrap_algebra_wrapper(c, rest_t)
		if rest_u == ct.TYPE_ANY {
			return make_array_type(c, ct.TYPE_ANY, false)
		}
		if rest_offset == 0 {
			return rest_t
		}
		if ct.store_kind(&c.store, rest_u) == .Tuple {
			if tup := ct.store_tuple(&c.store, rest_u); tup != nil {
				n := len(tup.elem_types)
				slice_start := n
				for i in 0 ..< n {
					ef := tup.elem_flags[i] if i < len(tup.elem_flags) else ct.Tuple_Elem_Flags{.Required}
					if (.Rest in ef) || (.Variadic in ef) {
						slice_start = i
						break
					}
					if i == rest_offset {
						slice_start = i
						break
					}
				}
				if slice_start >= n {
					empty, _ := ct.make_tuple_type(&c.store, nil, nil, nil, tup.is_readonly)
					return empty
				}
				rem_n := n - slice_start
				e_stack: [8]ct.Type_Id = ---
				f_stack: [8]ct.Tuple_Elem_Flags = ---
				n_stack: [8]str.Atom = ---
				re, re_heap := _stack_or_heap_copy(tup.elem_types[slice_start:], e_stack[:], c.heap_alloc)
				rf, rf_heap := _stack_or_heap_copy(tup.elem_flags[slice_start:], f_stack[:], c.heap_alloc)
				rn: []str.Atom
				rn_heap := false
				if len(tup.elem_names) >= n {
					rn, rn_heap = _stack_or_heap_copy(tup.elem_names[slice_start:n], n_stack[:], c.heap_alloc)
				}
				is_ro := tup.is_readonly
				defer {
					if re_heap {
						delete(re, c.heap_alloc)
					}
					if rf_heap {
						delete(rf, c.heap_alloc)
					}
					if rn_heap {
						delete(rn, c.heap_alloc)
					}
				}
				if len(re) == rem_n && len(rf) == rem_n {
					return eval_tuple_type(c, re, rf, rn, is_ro)
				}
			}
		}
		if _, _, is_arr := get_array_element_type(c, rest_u); is_arr {
			return rest_u
		}
		empty, _ := ct.make_tuple_type(&c.store, nil, nil, nil, false)
		return empty
	}
	if start_idx >= len(sig.params) {
		empty, _ := ct.make_tuple_type(&c.store, nil, nil, nil, false)
		return empty
	}

	rem := sig.params[start_idx:]
	elems, e1 := make([]ct.Type_Id, len(rem), c.heap_alloc)
	flags, e2 := make([]ct.Tuple_Elem_Flags, len(rem), c.heap_alloc)
	names, e3 := make([]str.Atom, len(rem), c.heap_alloc)
	if e1 != nil || e2 != nil || e3 != nil {
		delete(elems, c.heap_alloc)
		delete(flags, c.heap_alloc)
		delete(names, c.heap_alloc)
		return ct.TYPE_ERROR
	}
	defer {
		delete(elems, c.heap_alloc)
		delete(flags, c.heap_alloc)
		delete(names, c.heap_alloc)
	}

	has_names := false
	for p, i in rem {
		names[i] = p.name
		if p.name != str.ATOM_NONE {
			has_names = true
		}
		if p.is_rest {
			if arr_el, _, is_arr := get_array_element_type(c, p.type_id); is_arr {
				elems[i] = arr_el
				flags[i] = {.Rest}
			} else {
				elems[i] = p.type_id
				flags[i] = {.Variadic}
			}
		} else if p.is_optional {
			elems[i] = p.type_id
			flags[i] = {.Optional}
		} else {
			elems[i] = p.type_id
			flags[i] = {.Required}
		}
	}
	names_arg := names if has_names else nil
	return eval_tuple_type(c, elems, flags, names_arg, false)
}

@(private = "file", require_results)
_mentions_cache_slot :: #force_inline proc "contextless" (id: ct.Type_Id, params: []ct.Type_Id) -> u32 {
	h := u64(id) * 11400714819323198485
	for p in params {
		h = (h ~ u64(p)) * 1099511628211
	}
	return u32(h >> 32) & MENTIONS_CACHE_MASK
}

@(private = "file", require_results)
_mapper_targets_mention_any_param :: proc(
	c: ^Checker,
	mapper_id: ct.Mapper_Id,
	params: []ct.Type_Id,
	depth: int,
	visited: ^_Type_Visit_Set,
	saw_unresolved: ^bool,
) -> bool {
	if mapper_id == ct.MAPPER_ID_NONE || depth >= 12 {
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
		return _type_mentions_any_param(c, ct.Type_Id(m.b), params, depth + 1, visited, saw_unresolved)
	case .Array:
		for tgt in ct.store_type_list(&c.store, ct.Type_List_Id(m.b)) {
			if _type_mentions_any_param(c, tgt, params, depth + 1, visited, saw_unresolved) {
				return true
			}
		}
		return false
	case .Composite, .Merged:
		return _mapper_targets_mention_any_param(c, ct.Mapper_Id(m.a), params, depth + 1, visited, saw_unresolved) ||
			_mapper_targets_mention_any_param(c, ct.Mapper_Id(m.b), params, depth + 1, visited, saw_unresolved)
	}
	return false
}

@(private = "package", require_results)
_type_mentions_any_param :: proc(
	c: ^Checker,
	id: ct.Type_Id,
	params: []ct.Type_Id,
	depth: int,
	visited: ^_Type_Visit_Set = nil,
	saw_unresolved: ^bool = nil,
) -> bool {
	if depth >= 12 || id < ct.TYPE_FIRST_DYNAMIC {
		return false
	}
	for p in params {
		if id == p {
			return true
		}
	}
	if !could_contain_type_variables(c, id) {
		return false
	}

	use_cache := depth == 0 && visited == nil && len(params) >= 1 && len(params) <= 4
	cache_slot := u32(0)
	if use_cache {
		cache_slot = _mentions_cache_slot(id, params)
		if c.mentions_cache != nil {
			entry := c.mentions_cache[cache_slot]
			if entry.type_id == id && int(entry.params_len) == len(params) {
				matched := true
				for i in 0 ..< len(params) {
					if entry.params[i] != params[i] {
						matched = false
						break
					}
				}
				if matched {
					return entry.result != 0
				}
			}
		}
	}

	local_v: _Type_Visit_Set = ---
	v := visited
	if v == nil {
		local_v.len = 0
		v = &local_v
	}
	if !_type_visit_enter(v, id) {
		return false
	}

	local_unresolved := false
	unres_ptr := saw_unresolved if saw_unresolved != nil else &local_unresolved

	res := false
	h := ct.store_header(&c.store, id)
	if h != nil {
		#partial switch h.kind {
		case .Union:
			if u := ct.store_union(&c.store, id); u != nil {
				for m in u.types {
					if _type_mentions_any_param(c, m, params, depth + 1, v, unres_ptr) {
						res = true
						break
					}
				}
			}
		case .Intersection:
			if inter := ct.store_intersection(&c.store, id); inter != nil {
				for m in inter.types {
					if _type_mentions_any_param(c, m, params, depth + 1, v, unres_ptr) {
						res = true
						break
					}
				}
			}
		case .Tuple:
			if tup := ct.store_tuple(&c.store, id); tup != nil {
				for e in tup.elem_types {
					if _type_mentions_any_param(c, e, params, depth + 1, v, unres_ptr) {
						res = true
						break
					}
				}
			}
		case .Template_Literal:
			if tpl := ct.store_template_literal(&c.store, id); tpl != nil {
				for t in tpl.types {
					if _type_mentions_any_param(c, t, params, depth + 1, v, unres_ptr) {
						res = true
						break
					}
				}
			}
		case .Index:
			if idx := ct.store_index_type(&c.store, id); idx != nil {
				res = _type_mentions_any_param(c, idx.target, params, depth + 1, v, unres_ptr)
			}
		case .Indexed_Access:
			if ia := ct.store_indexed_access(&c.store, id); ia != nil {
				res = _type_mentions_any_param(c, ia.object_type, params, depth + 1, v, unres_ptr) ||
					_type_mentions_any_param(c, ia.index_type, params, depth + 1, v, unres_ptr)
			}
		case .String_Mapping:
			if sm := ct.store_string_mapping(&c.store, id); sm != nil {
				res = _type_mentions_any_param(c, sm.target, params, depth + 1, v, unres_ptr)
			}
		case .Substitution:
			if sub := ct.store_substitution(&c.store, id); sub != nil {
				res = _type_mentions_any_param(c, sub.base_type, params, depth + 1, v, unres_ptr) ||
					_type_mentions_any_param(c, sub.constraint, params, depth + 1, v, unres_ptr)
			}
		case .Mapped:
			if md := ct.store_mapped(&c.store, id); md != nil {
				res = _type_mentions_any_param(c, md.constraint_type, params, depth + 1, v, unres_ptr) ||
					_type_mentions_any_param(c, md.name_type, params, depth + 1, v, unres_ptr) ||
					_type_mentions_any_param(c, md.template_type, params, depth + 1, v, unres_ptr)
			}
		case .Conditional:
			if cd := ct.store_conditional(&c.store, id); cd != nil {
				res = _type_mentions_any_param(c, cd.check_type, params, depth + 1, v, unres_ptr) ||
					_type_mentions_any_param(c, cd.extends_type, params, depth + 1, v, unres_ptr) ||
					_type_mentions_any_param(c, cd.true_type, params, depth + 1, v, unres_ptr) ||
					_type_mentions_any_param(c, cd.false_type, params, depth + 1, v, unres_ptr)
			}
		case .Object:
			if obj := ct.store_object(&c.store, id); obj != nil {
				for a in ct.object_type_args(&c.store, obj) {
					if _type_mentions_any_param(c, a, params, depth + 1, v, unres_ptr) {
						res = true
						break
					}
				}
				if !res && (.Reference not_in h.object_flags) {
					if .Members_Resolved not_in h.object_flags {
						unres_ptr^ = true
						if (.Instantiated in h.object_flags) && obj.target != ct.TYPE_NONE {
							res = _type_mentions_any_param(c, obj.target, params, depth + 1, v, unres_ptr) ||
								_mapper_targets_mention_any_param(c, obj.mapper, params, depth + 1, v, unres_ptr)
						}
					}
					if !res {
						for prop in ct.object_props(&c.store, obj) {
							if _type_mentions_any_param(c, prop.type_id, params, depth + 1, v, unres_ptr) {
								res = true
								break
							}
						}
					}
					if !res {
						outer_sigs: for sid in ct.object_call_sigs(&c.store, obj) {
							if sig := ct.store_signature(&c.store, sid); sig != nil {
								if _type_mentions_any_param(c, sig.return_type, params, depth + 1, v, unres_ptr) {
									res = true
									break outer_sigs
								}
								for prm in sig.params {
									if _type_mentions_any_param(c, prm.type_id, params, depth + 1, v, unres_ptr) {
										res = true
										break outer_sigs
									}
								}
							}
						}
					}
				}
			}
		}
	}

	if use_cache && (res || (!local_unresolved && c.members_resolving_depth == 0 && c.unpopulated_inst_shells == 0 && len(c.pending_deferred_types) == 0)) {
		if c.mentions_cache == nil {
			mc, mc_err := make([]Mentions_Param_Entry, MENTIONS_CACHE_SIZE, c.heap_alloc)
			if mc_err == nil {
				c.mentions_cache = mc
			}
		}
		if c.mentions_cache != nil {
			entry := Mentions_Param_Entry{
				type_id    = id,
				params_len = u8(len(params)),
				result     = 1 if res else 0,
			}
			for i in 0 ..< len(params) {
				entry.params[i] = params[i]
			}
			c.mentions_cache[cache_slot] = entry
		}
	}
	return res
}

// =============================================================================
// Template Literal & Intrinsic String Mapping Evaluation
// =============================================================================

// Evaluate a template literal type: flatten nested templates and literals,
// distribute unions/booleans with `TEMPLATE_CROSS_PRODUCT_CAP` (100,000) guard.
@(require_results)
eval_template_literal_type :: proc(
	c: ^Checker,
	texts: []string,
	types: []ct.Type_Id,
	span: sp.Span = {},
) -> ct.Type_Id {
	if len(texts) == 0 {
		return ct.TYPE_STRING
	}
	if !_bump_instantiation_budget(c, span) {
		return ct.TYPE_ERROR
	}
	if len(types) == 0 {
		atom := intern_str(c, texts[0])
		lit, _ := ct.make_string_literal(&c.store, atom, texts[0])
		return lit
	}

	// Unwrap wrappers and check for `never` / `error` + compute cartesian cross-product size!
	unwrapped, u_err := make([]ct.Type_Id, len(types), c.heap_alloc)
	if u_err != nil {
		return ct.TYPE_ERROR
	}
	defer delete(unwrapped, c.heap_alloc)

	product := u64(1)
	for t, i in types {
		ut := _unwrap_algebra_wrapper(c, t)
		if ut == ct.TYPE_NEVER {
			return ct.TYPE_NEVER
		}
		if ut == ct.TYPE_ERROR {
			return ct.TYPE_ERROR
		}
		unwrapped[i] = ut

		card := u64(1)
		if ct.store_kind(&c.store, ut) == .Union {
			if u := ct.store_union(&c.store, ut); u != nil && len(u.types) > 0 {
				card = u64(len(u.types))
			}
		} else if ut == ct.TYPE_BOOLEAN {
			card = 2
		}

		if card > 1 {
			if product >= (u64(TEMPLATE_CROSS_PRODUCT_CAP) + card - 1) / card {
				emit_diag(
					c,
					c.cur_file,
					span,
					diag.DIAG_T_TYPE_COMPLEXITY_LIMIT,
					"template_cross_product_limit",
					"",
					"",
					"template literal union expansion exceeds complexity limit (100,000)",
				)
				return ct.TYPE_ERROR
			}
			product *= card
		}
	}

	// Fast path: single combination (no unions or booleans).
	if product <= 1 {
		return _eval_single_template_literal(c, texts, unwrapped, span)
	}

	// Snapshot per-slot option slices so store growth cannot invalidate pointers.
	n_slots := len(unwrapped)
	slot_opts, so_err := make([][]ct.Type_Id, n_slots, c.heap_alloc)
	if so_err != nil {
		return ct.TYPE_ERROR
	}
	defer {
		for sl in slot_opts {
			delete(sl, c.heap_alloc)
		}
		delete(slot_opts, c.heap_alloc)
	}

	for ut, i in unwrapped {
		if ct.store_kind(&c.store, ut) == .Union {
			u := ct.store_union(&c.store, ut)
			sl, _ := make([]ct.Type_Id, len(u.types), c.heap_alloc)
			copy(sl, u.types)
			slot_opts[i] = sl
		} else if ut == ct.TYPE_BOOLEAN {
			sl, _ := make([]ct.Type_Id, 2, c.heap_alloc)
			sl[0] = ct.TYPE_TRUE
			sl[1] = ct.TYPE_FALSE
			slot_opts[i] = sl
		} else {
			sl, _ := make([]ct.Type_Id, 1, c.heap_alloc)
			sl[0] = ut
			slot_opts[i] = sl
		}
	}

	indices, idx_err := make([]int, n_slots, c.heap_alloc)
	combo, cb_err := make([]ct.Type_Id, n_slots, c.heap_alloc)
	results, res_err := make([]ct.Type_Id, int(product), c.heap_alloc)
	if idx_err != nil || cb_err != nil || res_err != nil {
		delete(indices, c.heap_alloc)
		delete(combo, c.heap_alloc)
		delete(results, c.heap_alloc)
		return ct.TYPE_ERROR
	}
	defer {
		delete(indices, c.heap_alloc)
		delete(combo, c.heap_alloc)
		delete(results, c.heap_alloc)
	}

	cumulative_bytes := 0
	for out_i in 0 ..< int(product) {
		if (out_i & 63) == 0 && !_bump_instantiation_budget(c, span) {
			return ct.TYPE_ERROR
		}
		for s in 0 ..< n_slots {
			combo[s] = slot_opts[s][indices[s]]
		}
		res_i := _eval_single_template_literal(c, texts, combo, span)
		if res_i == ct.TYPE_ERROR {
			return ct.TYPE_ERROR
		}
		if lit := ct.store_literal(&c.store, res_i); lit != nil {
			cumulative_bytes += len(lit.raw_text)
		} else if tpl := ct.store_template_literal(&c.store, res_i); tpl != nil {
			for seg in tpl.texts {
				cumulative_bytes += len(seg)
			}
		}
		if cumulative_bytes > MAX_TEMPLATE_EXPANSION_BYTES {
			emit_diag(
				c,
				c.cur_file,
				span,
				diag.DIAG_T_TYPE_COMPLEXITY_LIMIT,
				"template_expansion_bytes_limit",
				"",
				"",
				"template literal union expansion exceeds byte limit",
			)
			return ct.TYPE_ERROR
		}
		results[out_i] = res_i

		// Increment mixed-radix odometer from right to left.
		for s := n_slots - 1; s >= 0; s -= 1 {
			indices[s] += 1
			if indices[s] < len(slot_opts[s]) {
				break
			}
			indices[s] = 0
		}
	}

	u_res, _ := ct.make_union(&c.store, results)
	return u_res
}

@(private = "package", require_results)
_eval_single_template_literal :: proc(
	c: ^Checker,
	texts: []string,
	types: []ct.Type_Id,
	span: sp.Span = {},
) -> ct.Type_Id {
	Text_Span :: struct {
		off: int,
		len: int,
	}

	// Re-entrant scratch save/restore on `c.template_str_buf` (backed by `c.heap_alloc`):
	// zero bump-arena allocation during assembly; interners clone only on miss.
	base := len(c.template_str_buf)
	defer resize(&c.template_str_buf, base)

	spans_stack: [16]Text_Span = ---
	spans_len := 0
	spans_heap: [dynamic]Text_Span
	defer if spans_heap.allocator.procedure != nil {
		delete(spans_heap)
	}

	types_stack: [16]ct.Type_Id = ---
	types_len := 0
	types_heap: [dynamic]ct.Type_Id
	defer if types_heap.allocator.procedure != nil {
		delete(types_heap)
	}

	push_span :: #force_inline proc(
		sp_val: Text_Span,
		stack: ^[16]Text_Span,
		slen: ^int,
		heap: ^[dynamic]Text_Span,
		alloc: mem.Allocator,
	) {
		if heap.allocator.procedure == nil {
			if slen^ < len(stack) {
				stack[slen^] = sp_val
				slen^ += 1
				return
			}
			heap^, _ = make([dynamic]Text_Span, 0, 32, alloc)
			_, _ = append(heap, ..stack[:slen^])
		}
		_, _ = append(heap, sp_val)
	}

	push_type :: #force_inline proc(
		t_val: ct.Type_Id,
		stack: ^[16]ct.Type_Id,
		tlen: ^int,
		heap: ^[dynamic]ct.Type_Id,
		alloc: mem.Allocator,
	) {
		if heap.allocator.procedure == nil {
			if tlen^ < len(stack) {
				stack[tlen^] = t_val
				tlen^ += 1
				return
			}
			heap^, _ = make([dynamic]ct.Type_Id, 0, 32, alloc)
			_, _ = append(heap, ..stack[:tlen^])
		}
		_, _ = append(heap, t_val)
	}

	append_bounded :: #force_inline proc(c: ^Checker, base: int, s: string, span: sp.Span) -> bool {
		if (len(c.template_str_buf) - base) + len(s) > MAX_TEMPLATE_STRING_BYTES {
			_emit_complexity_limit_once(c, span, "template_string_byte_limit")
			return false
		}
		_, _ = append_string(&c.template_str_buf, s)
		return true
	}

	chunk_start := len(c.template_str_buf)
	if !append_bounded(c, base, texts[0], span) {
		return ct.TYPE_ERROR
	}

	for i in 0 ..< len(types) {
		t := types[i]
		if lit_str, is_const := _template_const_text(c, t); is_const {
			if !append_bounded(c, base, lit_str, span) {
				return ct.TYPE_ERROR
			}
		} else if ct.store_kind(&c.store, t) == .Template_Literal {
			// Splice nested template literal directly!
			sub := ct.store_template_literal(&c.store, t)
			if sub != nil && len(sub.texts) > 0 {
				if !append_bounded(c, base, sub.texts[0], span) {
					return ct.TYPE_ERROR
				}
				for si in 0 ..< len(sub.types) {
					cur_types_n := len(types_heap) if types_heap.allocator.procedure != nil else types_len
					if cur_types_n >= MAX_TEMPLATE_LITERAL_PLACEHOLDERS {
						_emit_complexity_limit_once(c, span, "template_placeholder_limit")
						return ct.TYPE_ERROR
					}
					push_span(Text_Span{off = chunk_start, len = len(c.template_str_buf) - chunk_start}, &spans_stack, &spans_len, &spans_heap, c.heap_alloc)
					push_type(sub.types[si], &types_stack, &types_len, &types_heap, c.heap_alloc)
					chunk_start = len(c.template_str_buf)
					if si + 1 < len(sub.texts) {
						if !append_bounded(c, base, sub.texts[si + 1], span) {
							return ct.TYPE_ERROR
						}
					}
				}
			}
		} else {
			// Collapse adjacent `${string}${string}` with empty separator.
			cur_types_n := len(types_heap) if types_heap.allocator.procedure != nil else types_len
			last_type := ct.TYPE_NONE
			if cur_types_n > 0 {
				last_type = types_heap[cur_types_n - 1] if types_heap.allocator.procedure != nil else types_stack[cur_types_n - 1]
			}
			if cur_types_n > 0 && last_type == ct.TYPE_STRING &&
				t == ct.TYPE_STRING && len(c.template_str_buf) == chunk_start {
				// Already covered by previous `${string}`.
			} else {
				if cur_types_n >= MAX_TEMPLATE_LITERAL_PLACEHOLDERS {
					_emit_complexity_limit_once(c, span, "template_placeholder_limit")
					return ct.TYPE_ERROR
				}
				push_span(Text_Span{off = chunk_start, len = len(c.template_str_buf) - chunk_start}, &spans_stack, &spans_len, &spans_heap, c.heap_alloc)
				push_type(t, &types_stack, &types_len, &types_heap, c.heap_alloc)
				chunk_start = len(c.template_str_buf)
			}
		}

		if i + 1 < len(texts) {
			if !append_bounded(c, base, texts[i + 1], span) {
				return ct.TYPE_ERROR
			}
		}
	}
	push_span(Text_Span{off = chunk_start, len = len(c.template_str_buf) - chunk_start}, &spans_stack, &spans_len, &spans_heap, c.heap_alloc)

	text_spans := spans_heap[:] if spans_heap.allocator.procedure != nil else spans_stack[:spans_len]
	flat_types := types_heap[:] if types_heap.allocator.procedure != nil else types_stack[:types_len]

	// All placeholders were concrete -> collapse to a single String_Literal!
	if len(flat_types) == 0 {
		sp0 := text_spans[0]
		s := string(c.template_str_buf[sp0.off : sp0.off + sp0.len])
		atom := intern_str(c, s)
		lit, _ := ct.make_string_literal(&c.store, atom, s)
		return lit
	}

	// Single placeholder with empty surrounding texts (`${T}`): simplify if string-like!
	if len(flat_types) == 1 && text_spans[0].len == 0 && text_spans[1].len == 0 {
		only := flat_types[0]
		of := ct.store_flags(&c.store, only)
		if (.String in of) || (.Template_Literal in of) || (.String_Mapping in of) || (.String_Literal in of) {
			return only
		}
		if only == ct.TYPE_ANY {
			return ct.TYPE_STRING
		}
	}

	texts_stack: [16]string = ---
	flat_texts, texts_on_heap := _stack_or_heap_alloc(string, texts_stack[:], len(text_spans), c.heap_alloc)
	defer if texts_on_heap {
		delete(flat_texts, c.heap_alloc)
	}
	if len(flat_texts) != len(text_spans) {
		return ct.TYPE_ERROR
	}
	for sp_i, i in text_spans {
		flat_texts[i] = string(c.template_str_buf[sp_i.off : sp_i.off + sp_i.len])
	}

	res, _ := ct.make_template_literal_type(&c.store, flat_texts, flat_types)
	return res
}

@(private = "file", require_results)
_template_const_text :: proc(c: ^Checker, t: ct.Type_Id) -> (string, bool) {
	h := ct.store_header(&c.store, t)
	if h == nil {
		return "", false
	}
	if h.kind == .Literal {
		lit := ct.store_literal(&c.store, t)
		if lit == nil {
			return "", false
		}
		switch lit.kind {
		case .String, .Number:
			return lit.raw_text, true
		case .BigInt:
			raw := lit.raw_text
			if len(raw) > 0 && raw[len(raw) - 1] == 'n' {
				return raw[:len(raw) - 1], true
			}
			return raw, true
		case .Boolean:
			return ("true" if lit.bool_val else "false"), true
		}
	}
	if .Null in h.flags {
		return "null", true
	}
	if .Undefined in h.flags {
		return "undefined", true
	}
	return "", false
}

// Evaluate `Uppercase<T>`, `Lowercase<T>`, `Capitalize<T>`, `Uncapitalize<T>`,
// distributing over unions AND template literals!
@(require_results)
eval_string_mapping_type :: proc(
	c: ^Checker,
	kind: ct.String_Mapping_Kind,
	target_in: ct.Type_Id,
) -> ct.Type_Id {
	target := _unwrap_algebra_wrapper(c, target_in)
	h := ct.store_header(&c.store, target)
	if h == nil {
		return ct.TYPE_STRING
	}

	if .Never in h.flags {
		return ct.TYPE_NEVER
	}

	// Distribute over unions.
	if h.kind == .Union {
		u := ct.store_union(&c.store, target)
		if u == nil || len(u.types) == 0 {
			return ct.TYPE_NEVER
		}
		u_copy, u_err := make([]ct.Type_Id, len(u.types), c.heap_alloc)
		if u_err != nil {
			return ct.TYPE_ERROR
		}
		defer delete(u_copy, c.heap_alloc)
		copy(u_copy, u.types)

		mapped, m_err := make([]ct.Type_Id, len(u_copy), c.heap_alloc)
		if m_err != nil {
			return ct.TYPE_ERROR
		}
		defer delete(mapped, c.heap_alloc)
		for m, i in u_copy {
			mapped[i] = eval_string_mapping_type(c, kind, m)
		}
		res, _ := ct.make_union(&c.store, mapped)
		return res
	}

	// Concrete string literal transformation.
	if h.kind == .Literal {
		if lit := ct.store_literal(&c.store, target); lit != nil && lit.kind == .String {
			transformed := transform_string_by_mapping(c, kind, lit.raw_text)
			atom := intern_str(c, transformed)
			res, _ := ct.make_string_literal(&c.store, atom, transformed)
			return res
		}
	}

	// Template literal distribution: e.g. `Capitalize<`hello_${string}`>` -> `` `Hello_${string}` ``!
	if h.kind == .Template_Literal {
		tpl := ct.store_template_literal(&c.store, target)
		if tpl != nil && len(tpl.texts) > 0 {
			new_texts, e1 := make([]string, len(tpl.texts), c.heap_alloc)
			new_types, e2 := make([]ct.Type_Id, len(tpl.types), c.heap_alloc)
			if e1 != nil || e2 != nil {
				delete(new_texts, c.heap_alloc)
				delete(new_types, c.heap_alloc)
				return target
			}
			defer {
				delete(new_texts, c.heap_alloc)
				delete(new_types, c.heap_alloc)
			}
			copy(new_texts, tpl.texts)
			copy(new_types, tpl.types)

			switch kind {
			case .Uppercase, .Lowercase:
				for t, i in new_texts {
					new_texts[i] = transform_string_by_mapping(c, kind, t)
				}
				for ty, i in new_types {
					tf := ct.store_flags(&c.store, ty)
					if (tf & (ct.TYPE_FLAGS_NUMBER_LIKE | ct.TYPE_FLAGS_BIGINT_LIKE)) == {} {
						new_types[i] = eval_string_mapping_type(c, kind, ty)
					}
				}
			case .Capitalize, .Uncapitalize:
				if len(new_texts[0]) > 0 {
					new_texts[0] = transform_string_by_mapping(c, kind, new_texts[0])
				} else if len(new_types) > 0 {
					new_types[0] = eval_string_mapping_type(c, kind, new_types[0])
				}
			}
			return eval_template_literal_type(c, new_texts, new_types)
		}
	}

	// Nested String_Mapping simplification (`Uppercase<Lowercase<T>>` -> `Uppercase<T>`).
	if h.kind == .String_Mapping {
		if inner := ct.store_string_mapping(&c.store, target); inner != nil {
			if inner.kind == kind {
				return target
			}
			if kind == .Uppercase || kind == .Lowercase {
				return eval_string_mapping_type(c, kind, inner.target)
			}
		}
	}

	res, _ := ct.make_string_mapping_type(&c.store, kind, target)
	return res
}

@(private = "package", require_results)
transform_string_by_mapping :: proc(c: ^Checker, kind: ct.String_Mapping_Kind, s: string) -> string {
	if len(s) == 0 {
		return s
	}
	buf, err := make([]u8, len(s), arena.allocator(&c.arena))
	if err != nil {
		return s
	}
	copy(buf, s)
	switch kind {
	case .Uppercase:
		for i in 0 ..< len(buf) {
			if buf[i] >= 'a' && buf[i] <= 'z' {
				buf[i] -= 'a' - 'A'
			}
		}
	case .Lowercase:
		for i in 0 ..< len(buf) {
			if buf[i] >= 'A' && buf[i] <= 'Z' {
				buf[i] += 'a' - 'A'
			}
		}
	case .Capitalize:
		if buf[0] >= 'a' && buf[0] <= 'z' {
			buf[0] -= 'a' - 'A'
		}
	case .Uncapitalize:
		if buf[0] >= 'A' && buf[0] <= 'Z' {
			buf[0] += 'a' - 'A'
		}
	}
	return string(buf)
}
