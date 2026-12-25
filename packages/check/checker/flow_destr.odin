#+vet explicit-allocators
// Flow assignment narrowing, target extraction, mutated-symbol tables, destructured unions, evolving arrays, and inferred predicates.
package checker

import "core:mem"
import "core:slice"
import "mimir:arena"
import "mimir:ast"
import "mimir:str"
import "mimir:syntax"
import binder "mimir_check:binder"
import ct "mimir_check:types"

// =============================================================================
// Assignment & Initializer Narrowing (Flow_Flag.Assignment)
// =============================================================================

@(private = "package", require_results)
_get_type_at_flow_assignment :: proc(
	w: ^_Flow_Walk,
	flow_id: binder.Flow_Id,
	fn: binder.Flow_Node,
) -> (res: Flow_Result, matched: bool) {
	c := w.c
	f := w.f
	node_id := fn.node
	if node_id == syntax.NODE_ID_NONE || int(node_id) >= len(f.nodes) {
		return {}, false
	}

	node := f.nodes[node_id]
	#partial switch n in node {
	case ^ast.Variable_Declarator:
		if n == nil {
			return {}, false
		}
		if w.target.is_destr_pattern {
			// Stop walking a destructured pattern at the declarator that initialized it.
			if n.binding != nil && _binding_pattern_id(n.binding) == w.target.destr_pattern {
				return Flow_Result{type_id = w.declared_type}, true
			}
			return {}, false
		}
		decl_sym := _node_symbol(c, w.file_id, n.id)
		if decl_sym != binder.SYMBOL_ID_NONE {
			decl_sym = binder.get_canonical_symbol(c.pb, decl_sym)
		}
		if _flow_target_is_symbol(w.target) && w.target.base_sym == decl_sym {
			if w.is_evolving {
				return Flow_Result{type_id = _evolving_array_init_elem_type(c, w.file_id, n.init)}, true
			}
			if w.is_evolving_any {
				return Flow_Result{type_id = w.initial_type}, true
			}
			if w.target.prop_len > 0 {
				// Base variable initialized/rebound -> reset property narrowing to declared type.
				return Flow_Result{type_id = w.declared_type}, true
			}
			if n.init != nil && _type_can_be_assignment_narrowed(c, w.declared_type) {
				init_t := _eval_flow_expr_type(c, w.file_id, n.init)
				return Flow_Result{type_id = _get_assignment_reduced_type(c, w.declared_type, init_t)}, true
			}
			return Flow_Result{type_id = w.declared_type}, true
		}
		return {}, false

	case ^ast.Binding_Ident:
		if n == nil {
			return {}, false
		}
		if w.target.is_destr_pattern {
			if _node_is_descendant_of(f, n.id, w.target.destr_pattern) {
				return Flow_Result{type_id = w.declared_type}, true
			}
			return {}, false
		}
		bi_sym := _node_symbol(c, w.file_id, n.id)
		if bi_sym != binder.SYMBOL_ID_NONE {
			bi_sym = binder.get_canonical_symbol(c.pb, bi_sym)
		}
		if _flow_target_is_symbol(w.target) && (w.target.base_sym == bi_sym || _flow_target_uses_prop_sym(w.target, bi_sym)) {
			return Flow_Result{type_id = w.declared_type}, true
		}
		return {}, false

	case ^ast.Update_Expr:
		if n == nil {
			return {}, false
		}
		upd_target := _extract_simple_assign_flow_target(c, w.file_id, n.argument)
		if !upd_target.valid {
			return {}, false
		}
		if _flow_target_eq(w.target, upd_target) {
			ant := _get_type_at_flow_node(w, binder.flow_node_antecedent(fn))
			return Flow_Result{type_id = ct.widen_literal_type(&c.store, ant.type_id), incomplete = ant.incomplete}, true
		}
		if _flow_target_is_prefix(upd_target, w.target) ||
			(upd_target.prop_len == 0 && _flow_target_is_symbol(upd_target) && _flow_target_uses_prop_sym(w.target, upd_target.base_sym)) {
			return Flow_Result{type_id = w.declared_type}, true
		}
		return {}, false
	}

	// Expression assignment target (`Ident_Ref`, `Static_Member_Expr`, `Computed_Member_Expr`, `Private_Field_Expr`, `Ts_Non_Null_Expr`).
	expr, is_expr := _ast_node_to_expr(node)
	if !is_expr {
		return {}, false
	}
	lhs_target := _extract_flow_target(c, w.file_id, expr)
	if !lhs_target.valid {
		return {}, false
	}

	if _flow_target_eq(w.target, lhs_target) {
		if !is_flow_reachable(c, w.file_id, binder.flow_node_antecedent(fn)) {
			return Flow_Result{type_id = ct.TYPE_SILENT_NEVER}, true
		}
		par_id := f.parents[node_id]
		if par_id != syntax.NODE_ID_NONE && int(par_id) < len(f.nodes) {
			#partial switch par in f.nodes[par_id] {
			case ^ast.Unary_Expr:
				if par != nil && par.op == .Delete {
					if _type_can_be_assignment_narrowed(c, w.declared_type) {
						return Flow_Result{type_id = _get_assignment_reduced_type(c, w.declared_type, ct.TYPE_UNDEFINED)}, true
					}
					return Flow_Result{type_id = w.declared_type}, true
				}
			case ^ast.Assignment_Expr:
				if par != nil {
					if par.op == .Assign || syntax.assignment_op_is_logical(par.op) {
						if w.is_evolving {
							return Flow_Result{type_id = _evolving_array_init_elem_type(c, w.file_id, par.right)}, true
						}
						if w.is_evolving_any {
							rhs_t := widen_fresh_type(c, _eval_flow_expr_type(c, w.file_id, par.right))
							if rhs_t == ct.TYPE_NONE || rhs_t == ct.TYPE_ERROR {
								return Flow_Result{type_id = ct.TYPE_ANY}, true
							}
							return Flow_Result{type_id = rhs_t}, true
						}
						if _type_can_be_assignment_narrowed(c, w.declared_type) {
							save_inc := c.flow_state.eval_hit_incomplete
							c.flow_state.eval_hit_incomplete = false
							rhs_t := _eval_flow_expr_type(c, w.file_id, par.right)
							was_inc := c.flow_state.eval_hit_incomplete
							c.flow_state.eval_hit_incomplete = save_inc || was_inc
							if was_inc && (rhs_t == ct.TYPE_ERROR || rhs_t == ct.TYPE_NEVER || rhs_t == ct.TYPE_SILENT_NEVER) {
								return Flow_Result{type_id = ct.TYPE_SILENT_NEVER, incomplete = true}, true
							}
							return Flow_Result{type_id = _get_assignment_reduced_type(c, w.declared_type, rhs_t), incomplete = was_inc}, true
						}
						return Flow_Result{type_id = w.declared_type}, true
					}
					// Compound arithmetic/bitwise assignment (`+=`, `-=`, etc.).
					ant := _get_type_at_flow_node(w, binder.flow_node_antecedent(fn))
					return Flow_Result{type_id = ct.widen_literal_type(&c.store, ant.type_id), incomplete = ant.incomplete}, true
				}
			case ^ast.For_Of_Stmt:
				if par != nil && _type_can_be_assignment_narrowed(c, w.declared_type) {
					rt := _eval_flow_expr_type(c, w.file_id, par.right)
					elem_t := ct.TYPE_ANY
					if rt != ct.TYPE_NONE && rt != ct.TYPE_ANY && rt != ct.TYPE_ERROR {
						if el, ok := get_iterable_element_type(c, rt); ok {
							elem_t = unwrap_awaited_type(c, el) if par.await else el
						} else if el2, ok2 := _get_symbol_iterator_element_type(c, rt, par.await); ok2 {
							elem_t = unwrap_awaited_type(c, el2) if par.await else el2
						}
					}
					return Flow_Result{type_id = _get_assignment_reduced_type(c, w.declared_type, elem_t)}, true
				}
			case ^ast.For_In_Stmt:
				if par != nil && _type_can_be_assignment_narrowed(c, w.declared_type) {
					return Flow_Result{type_id = _get_assignment_reduced_type(c, w.declared_type, ct.TYPE_STRING)}, true
				}
			}
		}
		// Destructuring assignment (`[{ [(a = 1)]: b } = [9, a] as const] = []`) -> extract
		// assigned element/property type from enclosing pattern & RHS instead of resetting!
		if w.is_evolving_any || _type_can_be_assignment_narrowed(c, w.declared_type) {
			if destr_t, ok := _eval_destructuring_assign_target_type(w, node_id); ok {
				if w.is_evolving_any {
					wt := widen_fresh_type(c, destr_t)
					if wt == ct.TYPE_NONE || wt == ct.TYPE_ERROR {
						return Flow_Result{type_id = ct.TYPE_ANY}, true
					}
					return Flow_Result{type_id = wt}, true
				}
				return Flow_Result{type_id = _get_assignment_reduced_type(c, w.declared_type, destr_t)}, true
			}
		}
		// Fallback for unsupported destructuring or for-in / for-of target -> reset to declared type.
		_ = flow_id
		return Flow_Result{type_id = w.declared_type}, true
	}

	// Reassignment of a prefix object (e.g. `obj = newObj`) or dynamic index key (`k = other`)
	// invalidates narrowing of `obj.prop` / `obj[k]`.
	if _flow_target_is_prefix(lhs_target, w.target) ||
		(lhs_target.prop_len == 0 && _flow_target_is_symbol(lhs_target) && _flow_target_uses_prop_sym(w.target, lhs_target.base_sym)) {
		return Flow_Result{type_id = w.declared_type}, true
	}

	return {}, false
}

@(private = "file")
_Destr_Assign_Step_Kind :: enum u8 {
	Array_Elem,
	Array_Rest,
	Object_Prop_Ident,
	Object_Prop_Key,
	Default_Init,
}

@(private = "file")
_Destr_Assign_Step :: struct {
	kind:     _Destr_Assign_Step_Kind,
	index:    int,
	name:     string,
	key:      ast.Property_Key,
	computed: bool,
	init:     ast.Expr,
}

@(private = "file", require_results)
_eval_destructuring_assign_target_type :: proc(
	w: ^_Flow_Walk,
	lhs_id: syntax.Node_Id,
) -> (ct.Type_Id, bool) {
	c := w.c
	f := w.f
	if lhs_id == syntax.NODE_ID_NONE || int(lhs_id) >= len(f.parents) {
		return ct.TYPE_NONE, false
	}

	steps: [16]_Destr_Assign_Step
	step_len := 0
	cur_id := lhs_id
	root_expr: ast.Expr
	root_for_of: ^ast.For_Of_Stmt

	for hop := 0; hop < 32; hop += 1 {
		if cur_id == syntax.NODE_ID_NONE || int(cur_id) >= len(f.parents) {
			return ct.TYPE_NONE, false
		}
		par_id := f.parents[cur_id]
		if par_id == syntax.NODE_ID_NONE || int(par_id) >= len(f.nodes) {
			return ct.TYPE_NONE, false
		}
		#partial switch par in f.nodes[par_id] {
		case ^ast.Assignment_Expr:
			if par == nil || par.op != .Assign {
				return ct.TYPE_NONE, false
			}
			root_expr = par.right
			hop = 32
		case ^ast.For_Of_Stmt:
			if par == nil {
				return ct.TYPE_NONE, false
			}
			root_for_of = par
			hop = 32
		case ^ast.Assign_Target_With_Default:
			if par == nil || step_len >= len(steps) {
				return ct.TYPE_NONE, false
			}
			steps[step_len] = _Destr_Assign_Step{kind = .Default_Init, init = par.init}
			step_len += 1
			cur_id = par_id
		case ^ast.Assign_Target_Rest:
			cur_id = par_id
		case ^ast.Array_Assign_Target:
			if par == nil || step_len >= len(steps) {
				return ct.TYPE_NONE, false
			}
			matched := false
			for elem, idx in par.elements {
				eid := syntax.NODE_ID_NONE
				switch el in elem {
				case ^ast.Elision:
					continue
				case ^ast.Assign_Target_With_Default:
					if el != nil {
						eid = el.id
					}
				case ast.Assign_Target:
					eid = ast.node_id(ast.assign_target_to_node(el))
				}
				if eid == cur_id {
					steps[step_len] = _Destr_Assign_Step{kind = .Array_Elem, index = idx}
					step_len += 1
					matched = true
					break
				}
			}
			if !matched {
				if par.rest != nil && (par.rest.id == cur_id || ast.node_id(ast.assign_target_to_node(par.rest.target)) == cur_id) {
					steps[step_len] = _Destr_Assign_Step{kind = .Array_Rest, index = len(par.elements)}
					step_len += 1
				} else {
					return ct.TYPE_NONE, false
				}
			}
			cur_id = par_id
		case ^ast.Assign_Target_Property_Ident:
			if par == nil || par.binding == nil || step_len >= len(steps) {
				return ct.TYPE_NONE, false
			}
			steps[step_len] = _Destr_Assign_Step{
				kind = .Object_Prop_Ident,
				name = par.binding.name,
				init = par.init,
			}
			step_len += 1
			cur_id = par_id
		case ^ast.Assign_Target_Property_Property:
			if par == nil || step_len >= len(steps) {
				return ct.TYPE_NONE, false
			}
			steps[step_len] = _Destr_Assign_Step{
				kind     = .Object_Prop_Key,
				key      = par.name,
				computed = par.computed,
			}
			step_len += 1
			cur_id = par_id
		case ^ast.Object_Assign_Target:
			if par == nil {
				return ct.TYPE_NONE, false
			}
			if par.rest != nil && (par.rest.id == cur_id || ast.node_id(ast.assign_target_to_node(par.rest.target)) == cur_id) {
				return ct.TYPE_NONE, false
			}
			cur_id = par_id
		case:
			return ct.TYPE_NONE, false
		}
	}

	if step_len == 0 {
		return ct.TYPE_NONE, false
	}

	cur_t := ct.TYPE_NONE
	if root_expr != nil {
		cur_t = _eval_flow_expr_type(c, w.file_id, root_expr)
	} else if root_for_of != nil {
		rt := _eval_flow_expr_type(c, w.file_id, root_for_of.right)
		if rt != ct.TYPE_NONE && rt != ct.TYPE_ANY && rt != ct.TYPE_ERROR {
			if el, ok := get_iterable_element_type(c, rt); ok {
				cur_t = unwrap_awaited_type(c, el) if root_for_of.await else el
			} else if el2, ok2 := _get_symbol_iterator_element_type(c, rt, root_for_of.await); ok2 {
				cur_t = unwrap_awaited_type(c, el2) if root_for_of.await else el2
			}
		}
	}
	if cur_t == ct.TYPE_NONE || cur_t == ct.TYPE_ERROR {
		return ct.TYPE_NONE, false
	}

	// Walk top-down from root RHS down to `lhs_id`.
	for i := step_len - 1; i >= 0; i -= 1 {
		step := steps[i]
		switch step.kind {
		case .Array_Elem:
			if i == step_len - 1 && root_expr != nil {
				if arr_lit, is_arr := ast.expr_without_parens(root_expr).(^ast.Array_Expr); is_arr && arr_lit != nil {
					has_spread := false
					for raw_el in arr_lit.elements {
						if _, is_sp := raw_el.(^ast.Spread_Element); is_sp {
							has_spread = true
							break
						}
					}
					if !has_spread {
						if step.index < len(arr_lit.elements) {
							if el_expr, ok := ast.array_elem_as_expr(arr_lit.elements[step.index]); ok && el_expr != nil {
								cur_t = _eval_flow_expr_type(c, w.file_id, el_expr)
							} else {
								cur_t = ct.TYPE_UNDEFINED
							}
						} else {
							cur_t = ct.TYPE_UNDEFINED
						}
						continue
					}
				}
			}
			cur_t = _destr_array_elem_type(c, cur_t, step.index)
		case .Array_Rest:
			if elem_t, ok := get_iterable_element_type(c, cur_t); ok {
				cur_t = make_array_type(c, elem_t, false)
			} else {
				return ct.TYPE_NONE, false
			}
		case .Default_Init:
			def_t := _eval_destr_expr_flow_aware(c, w.file_id, step.init)
			nn_cur := _get_adjusted_type_with_facts(c, cur_t, {.NE_Undefined})
			if cur_t == ct.TYPE_UNDEFINED || nn_cur == ct.TYPE_NEVER {
				cur_t = def_t
			} else if def_t != ct.TYPE_NONE && def_t != ct.TYPE_ERROR {
				cur_t, _ = ct.make_union2(&c.store, nn_cur, def_t)
			} else {
				cur_t = nn_cur
			}
		case .Object_Prop_Ident:
			prop_t := ct.TYPE_ANY
			if prop, ok := get_property_of_type(c, cur_t, intern_str(c, step.name)); ok {
				prop_t = prop.type_id
				if (.Optional in prop.flags) && c.opts.strict_null_checks {
					prop_t, _ = ct.make_union2(&c.store, prop_t, ct.TYPE_UNDEFINED)
				}
			} else {
				return ct.TYPE_NONE, false
			}
			cur_t = prop_t
			if step.init != nil {
				def_t := _eval_destr_expr_flow_aware(c, w.file_id, step.init)
				nn_cur := _get_adjusted_type_with_facts(c, cur_t, {.NE_Undefined})
				if cur_t == ct.TYPE_UNDEFINED || nn_cur == ct.TYPE_NEVER {
					cur_t = def_t
				} else if def_t != ct.TYPE_NONE && def_t != ct.TYPE_ERROR {
					cur_t, _ = ct.make_union2(&c.store, nn_cur, def_t)
				} else {
					cur_t = nn_cur
				}
			}
		case .Object_Prop_Key:
			if step.computed {
				if key_expr, ok := ast.property_key_as_expr(step.key); ok && key_expr != nil {
					kt := _eval_destr_expr_flow_aware(c, w.file_id, key_expr)
					if kt == ct.TYPE_NONE || kt == ct.TYPE_ERROR {
						return ct.TYPE_NONE, false
					}
					cur_t = get_indexed_access_type(c, cur_t, kt)
				} else {
					return ct.TYPE_NONE, false
				}
			} else {
				if key_atom, ok := _property_key_atom(c, w.file_id, step.key, false); ok {
					if prop, has_p := get_property_of_type(c, cur_t, key_atom); has_p {
						pt := prop.type_id
						if (.Optional in prop.flags) && c.opts.strict_null_checks {
							pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
						}
						cur_t = pt
					} else {
						return ct.TYPE_NONE, false
					}
				} else {
					return ct.TYPE_NONE, false
				}
			}
		}
		if cur_t == ct.TYPE_NONE || cur_t == ct.TYPE_ERROR {
			return ct.TYPE_NONE, false
		}
	}

	return cur_t, true
}

@(private = "file", require_results)
_destr_array_elem_type :: proc(c: ^Checker, t: ct.Type_Id, idx: int) -> ct.Type_Id {
	if t == ct.TYPE_NONE || t == ct.TYPE_ANY || t == ct.TYPE_ERROR {
		return t
	}
	if ct.store_kind(&c.store, t) == .Tuple {
		if tup := ct.store_tuple(&c.store, t); tup != nil {
			if te, _, ok := _tuple_elem_type_at_index(c, tup, idx); ok {
				return te
			}
			return ct.TYPE_UNDEFINED
		}
	}
	if ct.store_kind(&c.store, t) == .Union {
		if u := ct.store_union(&c.store, t); u != nil && len(u.types) > 0 {
			m_stack: [8]ct.Type_Id = ---
			m_snap, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
			defer if m_heap {
				delete(m_snap, c.heap_alloc)
			}
			r_stack: [8]ct.Type_Id = ---
			r_buf, r_heap := _stack_or_heap_alloc(ct.Type_Id, r_stack[:], len(m_snap), c.heap_alloc)
			defer if r_heap {
				delete(r_buf, c.heap_alloc)
			}
			rn := 0
			for m in m_snap {
				et := _destr_array_elem_type(c, m, idx)
				if et != ct.TYPE_NONE && rn < len(r_buf) {
					r_buf[rn] = et
					rn += 1
				}
			}
			if rn > 0 {
				res, _ := ct.make_union(&c.store, r_buf[:rn])
				return res
			}
		}
	}
	if el, ok := get_iterable_element_type(c, t); ok {
		return _include_undefined_for_unchecked_index(c, el)
	}
	return ct.TYPE_NONE
}

// Evaluate an expression inside a destructuring pattern (default init or computed key)
// honoring cached flow-narrowed types and falling back to full flow-aware `check_expr`.
@(private = "file", require_results)
_eval_destr_expr_flow_aware :: proc(c: ^Checker, file_id: binder.File_Id, expr: ast.Expr) -> ct.Type_Id {
	if expr == nil {
		return ct.TYPE_NONE
	}
	id := ast.expr_id(expr)
	if cached := _get_cached_node_type(c, file_id, id); cached != ct.TYPE_NONE {
		return cached
	}
	if c.flow_state.eval_depth >= MAX_FLOW_EVAL_DEPTH {
		return _eval_flow_expr_type(c, file_id, expr)
	}
	c.flow_state.eval_depth += 1
	save_diags := c.diags
	c.diags = nil
	res := check_expr(c, file_id, expr)
	c.diags = save_diags
	c.flow_state.eval_depth -= 1
	return res
}

@(private = "file", require_results)
_type_can_be_assignment_narrowed :: proc "contextless" (c: ^Checker, t: ct.Type_Id) -> bool {
	return ct.store_kind(&c.store, t) == .Union || t == ct.TYPE_BOOLEAN
}

// Keep constituents of `declared_t` to which at least one constituent of `assigned_t` is assignable.
@(private = "file", require_results)
_get_assignment_reduced_type :: proc(
	c: ^Checker,
	declared_t, assigned_t: ct.Type_Id,
) -> ct.Type_Id {
	if declared_t == assigned_t || assigned_t == ct.TYPE_NONE || assigned_t == ct.TYPE_ERROR {
		return declared_t
	}
	if assigned_t == ct.TYPE_NEVER || assigned_t == ct.TYPE_SILENT_NEVER {
		return ct.TYPE_NEVER
	}
	if assigned_t == ct.TYPE_ANY {
		return declared_t
	}

	// Expand `boolean` as `true | false` so `let b: boolean; b = true;` narrows to `true`.
	bool_members := [2]ct.Type_Id{ct.TYPE_TRUE, ct.TYPE_FALSE}
	members: []ct.Type_Id
	if declared_t == ct.TYPE_BOOLEAN {
		members = bool_members[:]
	} else if ct.store_kind(&c.store, declared_t) == .Union {
		u := ct.store_union(&c.store, declared_t)
		if u == nil || len(u.types) == 0 {
			return declared_t
		}
		members = u.types
	} else {
		return declared_t
	}

	// Stack-buffered snapshot for <= 16 union members (zero heap alloc on common unions!).
	snap_stack: [16]ct.Type_Id
	kept_stack: [16]ct.Type_Id
	snap: []ct.Type_Id
	snap_heap := false
	if len(members) <= len(snap_stack) {
		snap = snap_stack[:len(members)]
	} else {
		snap, _ = make([]ct.Type_Id, len(members), c.heap_alloc)
		snap_heap = true
	}
	defer if snap_heap {
		delete(snap, c.heap_alloc)
	}
	copy(snap, members)

	kept_len := 0
	kept_heap: [dynamic]ct.Type_Id
	use_kept_heap := len(snap) > len(kept_stack)
	if use_kept_heap {
		kept_heap, _ = make([dynamic]ct.Type_Id, 0, len(snap), c.heap_alloc)
	}
	defer if use_kept_heap {
		delete(kept_heap)
	}

	for m in snap {
		if _type_maybe_assignable_to(c, assigned_t, m) {
			if use_kept_heap {
				_, _ = append(&kept_heap, m)
			} else {
				kept_stack[kept_len] = m
				kept_len += 1
			}
		}
	}
	kept_slice := kept_heap[:] if use_kept_heap else kept_stack[:kept_len]
	if len(kept_slice) == 0 {
		return declared_t
	}
	reduced, _ := ct.make_union(&c.store, kept_slice)
	// Only narrow if the assigned type is actually assignable to the reduced union (avoids bad narrowing on type errors).
	if is_type_assignable_to(c, assigned_t, reduced) {
		if declared_t == ct.TYPE_BOOLEAN && (reduced == ct.TYPE_TRUE || reduced == ct.TYPE_FALSE) {
			if fresh_b, ferr := ct.make_fresh_literal(&c.store, reduced); ferr == nil {
				return fresh_b
			}
		}
		// Preserve non-nullish Substitution narrowing (`error = this.#selectError` where
		// `declared_t = TError | null` and `assigned_t = Substitution(TError, {})`)!
		if ct.store_kind(&c.store, assigned_t) == .Substitution {
			if sub := ct.store_substitution(&c.store, assigned_t); sub != nil && sub.base_type == reduced {
				return assigned_t
			}
		}
		return reduced
	}
	return declared_t
}

@(private = "file", require_results)
_type_maybe_assignable_to :: proc(c: ^Checker, source, target: ct.Type_Id) -> bool {
	if ct.store_kind(&c.store, source) != .Union {
		return is_type_assignable_to(c, source, target)
	}
	u := ct.store_union(&c.store, source)
	if u == nil {
		return false
	}
	snap_stack: [16]ct.Type_Id
	snap: []ct.Type_Id
	snap_heap := false
	if len(u.types) <= len(snap_stack) {
		snap = snap_stack[:len(u.types)]
	} else {
		snap, _ = make([]ct.Type_Id, len(u.types), c.heap_alloc)
		snap_heap = true
	}
	defer if snap_heap {
		delete(snap, c.heap_alloc)
	}
	copy(snap, u.types)
	for m in snap {
		if is_type_assignable_to(c, m, target) {
			return true
		}
	}
	return false
}

// =============================================================================
// Flow_Target Extraction, Comparison & Expression Evaluation Helpers
// =============================================================================

@(private = "package", require_results)
_intern_private_name :: proc(c: ^Checker, name: string) -> str.Atom {
	buf: [256]u8 = ---
	if len(name) + 1 <= len(buf) {
		buf[0] = '#'
		copy(buf[1:], name)
		return intern_str(c, string(buf[:len(name) + 1]))
	}
	heap_buf, err := make([]u8, len(name) + 1, c.heap_alloc)
	if err != nil {
		c.oom = true
		return str.ATOM_NONE
	}
	defer delete(heap_buf, c.heap_alloc)
	heap_buf[0] = '#'
	copy(heap_buf[1:], name)
	return intern_str(c, string(heap_buf))
}

@(private = "package", require_results)
_extract_flow_target :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	expr: ast.Expr,
) -> Flow_Target {
	if expr == nil {
		return {}
	}
	// Fast reject expression kinds that can never produce a Flow_Target without touching target_cache.
	#partial switch _ in expr {
	case ^ast.Ident_Ref, ^ast.This_Expr, ^ast.Super_Expr, ^ast.Import_Meta, ^ast.New_Target,
	     ^ast.Assignment_Expr, ^ast.Static_Member_Expr, ^ast.Computed_Member_Expr,
	     ^ast.Private_Field_Expr, ^ast.Paren_Expr, ^ast.Ts_Non_Null_Expr, ^ast.Chain_Expr, ^ast.Sequence_Expr:
	case:
		return {}
	}
	node_id := ast.expr_id(expr)
	fs := &c.flow_state
	slot: u32
	nid_p1: u32
	if node_id != syntax.NODE_ID_NONE {
		nid_p1 = u32(node_id) + 1
		slot = u32(_flow_mix64((u64(file_id) << 32) | u64(node_id)) >> 32) & (FLOW_TARGET_CACHE_SLOTS - 1)
		if len(fs.target_cache) > 0 {
			entry := &fs.target_cache[slot]
			if entry.node_id_plus1 == nid_p1 && entry.file_id == file_id {
				return entry.target
			}
		}
	}

	res := _extract_flow_target_uncached(c, file_id, expr)

	if node_id != syntax.NODE_ID_NONE {
		if len(fs.target_cache) == 0 && fs.allocator.procedure != nil {
			cache, err := make([]Flow_Target_Cache_Entry, FLOW_TARGET_CACHE_SLOTS, fs.allocator)
			if err == nil {
				fs.target_cache = cache
			}
		}
		if len(fs.target_cache) > 0 {
			fs.target_cache[slot] = Flow_Target_Cache_Entry{
				file_id       = file_id,
				node_id_plus1 = nid_p1,
				target        = res,
			}
		}
	}
	return res
}

@(private = "file", require_results)
_extract_flow_target_uncached :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	expr: ast.Expr,
) -> Flow_Target {
	#partial switch e in expr {
	case ^ast.Paren_Expr:
		return _extract_flow_target(c, file_id, e.expression) if e != nil else {}
	case ^ast.Sequence_Expr:
		if e != nil && len(e.expressions) > 0 {
			return _extract_flow_target(c, file_id, e.expressions[len(e.expressions) - 1])
		}
		return {}
	case ^ast.Ts_Non_Null_Expr:
		return _extract_flow_target(c, file_id, e.expression) if e != nil else {}
	case ^ast.Chain_Expr:
		if e != nil {
			#partial switch ce in e.expression {
			case ^ast.Static_Member_Expr:
				return _extract_flow_target(c, file_id, ce)
			case ^ast.Computed_Member_Expr:
				return _extract_flow_target(c, file_id, ce)
			case ^ast.Private_Field_Expr:
				return _extract_flow_target(c, file_id, ce)
			}
		}
		return {}
	case ^ast.Ident_Ref:
		if e == nil {
			return {}
		}
		atom, in_pb := lookup_pb_atom(c, e.name)
		if !in_pb {
			return {}
		}
		sym_id := binder.resolve_name(c.pb, file_id, e.id, atom, binder.SYMBOL_VALUE_MASK | {.Alias})
		if sym_id == binder.SYMBOL_ID_NONE {
			return {}
		}
		return Flow_Target{
			base_sym = binder.get_canonical_symbol(c.pb, sym_id),
			valid    = true,
		}
	case ^ast.This_Expr:
		if e == nil {
			return {}
		}
		return Flow_Target{base_kind = .This, valid = true}
	case ^ast.Super_Expr:
		if e == nil {
			return {}
		}
		return Flow_Target{base_kind = .Super, valid = true}
	case ^ast.Import_Meta:
		if e == nil {
			return {}
		}
		return Flow_Target{base_kind = .Import_Meta, valid = true}
	case ^ast.New_Target:
		if e == nil {
			return {}
		}
		return Flow_Target{base_kind = .New_Target, valid = true}
	case ^ast.Assignment_Expr:
		if e != nil && (e.op == .Assign || syntax.assignment_op_is_logical(e.op)) {
			if le, ok := _assign_target_to_expr(e.left); ok {
				return _extract_flow_target(c, file_id, le)
			}
		}
		return {}
	case ^ast.Static_Member_Expr:
		if e == nil {
			return {}
		}
		base := _extract_flow_target(c, file_id, e.object)
		if !base.valid || int(base.prop_len) >= MAX_FLOW_PROP_CHAIN {
			return {}
		}
		base.prop_chain[base.prop_len] = intern_str(c, e.property.name)
		base.prop_len += 1
		return base
	case ^ast.Private_Field_Expr:
		if e == nil || e.field == nil {
			return {}
		}
		base := _extract_flow_target(c, file_id, e.object)
		if !base.valid || int(base.prop_len) >= MAX_FLOW_PROP_CHAIN {
			return {}
		}
		base.prop_chain[base.prop_len] = _intern_private_name(c, e.field.name)
		base.prop_len += 1
		return base
	case ^ast.Computed_Member_Expr:
		if e == nil {
			return {}
		}
		base := _extract_flow_target(c, file_id, e.object)
		if !base.valid || int(base.prop_len) >= MAX_FLOW_PROP_CHAIN {
			return {}
		}
		if prop_atom, ok := _computed_index_atom(c, e.expression); ok {
			base.prop_chain[base.prop_len] = prop_atom
			base.prop_syms[base.prop_len] = binder.SYMBOL_ID_NONE
			base.prop_len += 1
			return base
		}
		// Constant enum member or readonly const object property key (`m[E.A]` where `enum E { A, B }`).
		if sm, is_sm := ast.expr_without_parens(e.expression).(^ast.Static_Member_Expr); is_sm && sm != nil && !sm.optional {
			if obj_ir, is_ir := ast.expr_without_parens(sm.object).(^ast.Ident_Ref); is_ir && obj_ir != nil {
				if o_atom, in_pb := lookup_pb_atom(c, obj_ir.name); in_pb {
					o_sym := binder.resolve_name(c.pb, file_id, obj_ir.id, o_atom, binder.SYMBOL_VALUE_MASK | {.Alias})
					if o_sym != binder.SYMBOL_ID_NONE {
						canon_o := binder.get_canonical_symbol(c.pb, o_sym)
						if osym := binder.get_symbol(c.pb, canon_o); osym != nil {
							is_enum := (.Regular_Enum in osym.flags) || (.Const_Enum in osym.flags)
							is_const_obj := .Const_Variable in osym.flags
							if (is_enum || is_const_obj) && (int(canon_o) >= len(c.resolving_value) || !c.resolving_value[canon_o]) {
								obj_t := get_type_of_symbol(c, canon_o)
								if prop, has_p := get_property_of_type(c, obj_t, intern_str(c, sm.property.name)); has_p && (is_enum || (.Readonly in prop.flags)) {
									if ld := ct.store_literal(&c.store, prop.type_id); ld != nil && (ld.kind == .String || ld.kind == .Number) {
										base.prop_chain[base.prop_len] = ld.str_atom if ld.kind == .String else intern_str(c, ld.raw_text)
										base.prop_syms[base.prop_len] = binder.SYMBOL_ID_NONE
										base.prop_len += 1
										return base
									}
								}
							}
						}
					}
				}
			}
		}
		// TS 5.5 control-flow narrowing for constant indexed accesses `obj[k]` (including chained
		// accesses like `oldChild[DOM_STASH][2]` where `DOM_STASH` is a local or imported `const`).
		if ki, is_ki := ast.expr_without_parens(e.expression).(^ast.Ident_Ref); is_ki && ki != nil {
			if k_atom, in_pb := lookup_pb_atom(c, ki.name); in_pb {
				k_sym := binder.resolve_name(c.pb, file_id, ki.id, k_atom, binder.SYMBOL_VALUE_MASK | {.Alias})
				if _is_const_or_unmutated_param_sym(c, file_id, k_sym) {
					base.prop_chain[base.prop_len] = str.ATOM_NONE
					base.prop_syms[base.prop_len] = binder.get_canonical_symbol(c.pb, k_sym)
					base.prop_len += 1
					return base
				}
			}
		}
		return {}
	}
	return {}
}

@(private = "file", require_results)
_is_const_or_unmutated_param_sym :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	sym_id: binder.Symbol_Id,
) -> bool {
	if sym_id == binder.SYMBOL_ID_NONE {
		return false
	}
	canon := binder.get_canonical_symbol(c.pb, sym_id)
	sym := binder.get_symbol(c.pb, canon)
	if sym == nil {
		return false
	}
	if .Alias in sym.flags && binder.symbol_alias_kind(c.pb, sym) != .None {
		if target_sym, ok := _resolve_alias(c, canon); ok && target_sym != canon {
			if tsym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, target_sym)); tsym != nil {
				return .Const_Variable in tsym.flags
			}
		}
		return false
	}
	if .Const_Variable in sym.flags {
		return true
	}
	if (.Block_Scoped_Variable in sym.flags) || (.Function_Scoped_Variable in sym.flags) {
		if .Export_Value not_in sym.flags {
			return !_is_symbol_mutated_in_file(c, file_id, canon)
		}
	}
	is_param := false
	if binder.symbol_has_decls(sym) {
		ref := sym.first_decl
		if df := binder.get_file(c.pb, ref.file); df != nil && int(ref.node) < len(df.nodes) {
			if _, ok := df.nodes[ref.node].(^ast.Formal_Parameter); ok {
				is_param = true
			}
		}
	}
	if !is_param {
		return false
	}
	return !_is_symbol_mutated_in_file(c, file_id, canon)
}

@(private = "file", require_results)
_flow_target_uses_prop_sym :: proc "contextless" (t: Flow_Target, sym: binder.Symbol_Id) -> bool {
	if !t.valid || sym == binder.SYMBOL_ID_NONE || t.prop_len == 0 {
		return false
	}
	for i in 0 ..< int(t.prop_len) {
		if t.prop_syms[i] == sym {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_extract_simple_assign_flow_target :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	target: ast.Simple_Assign_Target,
) -> Flow_Target {
	#partial switch t in target {
	case ^ast.Ident_Ref:
		return _extract_flow_target(c, file_id, t)
	case ^ast.Static_Member_Expr:
		return _extract_flow_target(c, file_id, t)
	case ^ast.Computed_Member_Expr:
		return _extract_flow_target(c, file_id, t)
	case ^ast.Private_Field_Expr:
		return _extract_flow_target(c, file_id, t)
	case ^ast.Ts_Non_Null_Expr:
		return _extract_flow_target(c, file_id, t)
	}
	return {}
}

@(private = "file", require_results)
_computed_index_atom :: proc(c: ^Checker, expr: ast.Expr) -> (str.Atom, bool) {
	unwrapped := ast.expr_without_parens(expr)
	#partial switch e in unwrapped {
	case ^ast.String_Literal:
		if e != nil {
			return intern_str(c, string(e.value)), true
		}
	case ^ast.Numeric_Literal:
		if e != nil {
			lit_t, _ := ct.make_number_literal(&c.store, e.value)
			if ld := ct.store_literal(&c.store, lit_t); ld != nil {
				return intern_str(c, ld.raw_text), true
			}
		}
	case ^ast.Template_Literal:
		if e != nil && len(e.expressions) == 0 && len(e.quasis) == 1 {
			return intern_str(c, string(e.quasis[0].cooked)), true
		}
	}
	return str.ATOM_NONE, false
}

@(private = "package", require_results)
_flow_target_eq :: proc "contextless" (a, b: Flow_Target) -> bool {
	if !a.valid || !b.valid || a.base_kind != b.base_kind ||
		a.is_destr_pattern != b.is_destr_pattern ||
		a.destr_pattern != b.destr_pattern || a.base_sym != b.base_sym || a.prop_len != b.prop_len {
		return false
	}
	for i in 0 ..< int(a.prop_len) {
		if a.prop_chain[i] != b.prop_chain[i] || a.prop_syms[i] != b.prop_syms[i] {
			return false
		}
	}
	return true
}

// Return true iff `prefix` is a strict prefix of `full` (e.g. `obj` is a strict prefix of `obj.a.b`).
@(private = "file", require_results)
_flow_target_is_prefix :: proc "contextless" (prefix, full: Flow_Target) -> bool {
	if !prefix.valid || !full.valid || prefix.base_kind != full.base_kind ||
		prefix.is_destr_pattern != full.is_destr_pattern ||
		prefix.destr_pattern != full.destr_pattern || prefix.base_sym != full.base_sym {
		return false
	}
	if prefix.prop_len >= full.prop_len {
		return false
	}
	for i in 0 ..< int(prefix.prop_len) {
		if prefix.prop_chain[i] != full.prop_chain[i] || prefix.prop_syms[i] != full.prop_syms[i] {
			return false
		}
	}
	return true
}

@(private = "package", require_results)
_discriminant_prop_slice :: proc "contextless" (target, access: Flow_Target) -> (end_idx: u8, ok: bool) {
	// TypeScript narrows discriminated unions only on a single-level direct property
	// (`x.prop === lit` narrows `x`, `x.a.b === lit` narrows `x.a` but NOT outer `x`).
	if _flow_target_is_prefix(target, access) && access.prop_len == target.prop_len + 1 {
		if access.prop_syms[target.prop_len] != binder.SYMBOL_ID_NONE {
			return 0, false
		}
		return access.prop_len, true
	}
	return 0, false
}

@(private = "package", require_results)
_node_parent_is_chain_expr :: proc "contextless" (f: ^binder.File_Bind_Result, id: syntax.Node_Id) -> bool {
	if f == nil || id == syntax.NODE_ID_NONE || int(id) >= len(f.parents) {
		return false
	}
	par_id := f.parents[id]
	if par_id == syntax.NODE_ID_NONE || int(par_id) >= len(f.nodes) {
		return false
	}
	_, is_chain := f.nodes[par_id].(^ast.Chain_Expr)
	return is_chain
}

@(private = "package", require_results)
_optional_chain_contains_target :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	expr: ast.Expr,
	target: Flow_Target,
	in_chain: bool = false,
) -> bool {
	if expr == nil {
		return false
	}
	#partial switch e in expr {
	case ^ast.Paren_Expr:
		return _optional_chain_contains_target(c, file_id, e.expression, target, in_chain) if e != nil else false
	case ^ast.Ts_Non_Null_Expr:
		return _optional_chain_contains_target(c, file_id, e.expression, target, in_chain) if e != nil else false
	case ^ast.Chain_Expr:
		if e != nil {
			#partial switch ce in e.expression {
			case ^ast.Static_Member_Expr:
				return _optional_chain_contains_target(c, file_id, ce, target, true)
			case ^ast.Computed_Member_Expr:
				return _optional_chain_contains_target(c, file_id, ce, target, true)
			case ^ast.Private_Field_Expr:
				return _optional_chain_contains_target(c, file_id, ce, target, true)
			case ^ast.Call_Expr:
				return _optional_chain_contains_target(c, file_id, ce, target, true)
			}
		}
	case ^ast.Static_Member_Expr:
		if e != nil {
			if !in_chain && !e.optional {
				return false
			}
			if e.optional && _flow_target_eq(target, _extract_flow_target(c, file_id, e.object)) {
				return true
			}
			return _optional_chain_contains_target(c, file_id, e.object, target, true)
		}
	case ^ast.Computed_Member_Expr:
		if e != nil {
			if !in_chain && !e.optional {
				return false
			}
			if e.optional && _flow_target_eq(target, _extract_flow_target(c, file_id, e.object)) {
				return true
			}
			return _optional_chain_contains_target(c, file_id, e.object, target, true)
		}
	case ^ast.Private_Field_Expr:
		if e != nil {
			if !in_chain && !e.optional {
				return false
			}
			if e.optional && _flow_target_eq(target, _extract_flow_target(c, file_id, e.object)) {
				return true
			}
			return _optional_chain_contains_target(c, file_id, e.object, target, true)
		}
	case ^ast.Call_Expr:
		if e != nil {
			if !in_chain && !e.optional {
				return false
			}
			if e.optional && _flow_target_eq(target, _extract_flow_target(c, file_id, e.callee)) {
				return true
			}
			return _optional_chain_contains_target(c, file_id, e.callee, target, true)
		}
	}
	return false
}

// Safely evaluate the type of an expression during CFA without emitting duplicate diagnostics
// or polluting `node_types` for statements that haven't been checked yet.
@(private = "package", require_results)
_eval_flow_expr_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	expr: ast.Expr,
) -> ct.Type_Id {
	if expr == nil {
		return ct.TYPE_NONE
	}
	// Fast zero-side-effect path for literals, `undefined`, and simple identifiers.
	// Check syntactic literals BEFORE `_get_cached_node_type` so widened cached `string`/`number`
	// types (e.g. from no-substitution template literals `` `foo` ``) never mask exact literal types!
	unwrapped := ast.expr_without_parens(expr)
	#partial switch e in unwrapped {
	case ^ast.Null_Literal:
		return ct.TYPE_NULL
	case ^ast.Boolean_Literal:
		if e != nil {
			return ct.TYPE_TRUE if e.value else ct.TYPE_FALSE
		}
	case ^ast.Numeric_Literal:
		if e != nil {
			lit, _ := ct.make_number_literal(&c.store, e.value)
			return lit
		}
	case ^ast.String_Literal:
		if e != nil {
			raw := string(e.value)
			lit, _ := ct.make_string_literal(&c.store, intern_str(c, raw), raw)
			return lit
		}
	case ^ast.Template_Literal:
		if e != nil && len(e.quasis) > 0 {
			if len(e.expressions) == 0 && len(e.quasis) == 1 {
				raw := string(e.quasis[0].cooked)
				lit, _ := ct.make_string_literal(&c.store, intern_str(c, raw), raw)
				return lit
			}
			if len(e.expressions) > 0 && len(e.quasis) == len(e.expressions) + 1 {
				texts_stack: [8]string = ---
				types_stack: [8]ct.Type_Id = ---
				texts, t_heap := _stack_or_heap_alloc(string, texts_stack[:], len(e.quasis), c.heap_alloc)
				expr_types, e_heap := _stack_or_heap_alloc(ct.Type_Id, types_stack[:], len(e.expressions), c.heap_alloc)
				defer {
					if t_heap {
						delete(texts, c.heap_alloc)
					}
					if e_heap {
						delete(expr_types, c.heap_alloc)
					}
				}
				if len(texts) == len(e.quasis) && len(expr_types) == len(e.expressions) {
					ok_all := true
					for q, i in e.quasis {
						texts[i] = string(q.cooked)
					}
					for sub, i in e.expressions {
						et := _eval_flow_expr_type(c, file_id, sub)
						if et == ct.TYPE_NONE || et == ct.TYPE_ANY || et == ct.TYPE_ERROR {
							ok_all = false
							break
						}
						expr_types[i] = et
					}
					if ok_all {
						if tpl_t := eval_template_literal_type(c, texts, expr_types); tpl_t != ct.TYPE_NONE && tpl_t != ct.TYPE_ERROR {
							return tpl_t
						}
					}
				}
			}
		}
	case ^ast.BigInt_Literal:
		if e != nil {
			lit, _ := ct.make_bigint_literal(&c.store, intern_str(c, e.value), e.value)
			return lit
		}
	}

	id := ast.expr_id(expr)
	if cached := _get_cached_node_type(c, file_id, id); cached != ct.TYPE_NONE {
		return cached
	}

	#partial switch e in unwrapped {
	case ^ast.Ident_Ref:
		if e != nil {
			if e.name == "undefined" {
				return ct.TYPE_UNDEFINED
			}
			if e.name == "NaN" || e.name == "Infinity" {
				return ct.TYPE_NUMBER
			}
			if atom, ok := lookup_pb_atom(c, e.name); ok {
				sym_id := binder.resolve_name(c.pb, file_id, e.id, atom, binder.SYMBOL_VALUE_MASK | {.Alias})
				if sym_id != binder.SYMBOL_ID_NONE {
					return get_type_of_symbol(c, sym_id)
				}
			}
			return ct.TYPE_ANY
		}
	case ^ast.Static_Member_Expr:
		if e != nil && !e.optional {
			obj_t := _eval_flow_expr_type(c, file_id, e.object)
			if obj_t != ct.TYPE_NONE && obj_t != ct.TYPE_ANY && obj_t != ct.TYPE_ERROR {
				if prop, ok := get_property_of_type(c, obj_t, intern_str(c, e.property.name)); ok {
					pt := prop.type_id
					if (.Optional in prop.flags) && c.opts.strict_null_checks {
						pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
					}
					return pt
				}
			}
		}
	}

	if c.flow_state.eval_depth >= MAX_FLOW_EVAL_DEPTH {
		return ct.TYPE_ANY
	}
	c.flow_state.eval_depth += 1
	save_diags := c.diags
	c.diags = nil
	res := check_expr(c, file_id, expr)
	c.diags = save_diags
	c.flow_state.eval_depth -= 1
	return res
}

// Resolve the declared type of a dotted-name call target (`ident`, `a.b.c`, `this.a`, `super.a`)
// WITHOUT invoking `check_expr` or triggering CFA circularities. Matches TypeScript's
// `getTypeOfDottedName` for expression-statement `Flow_Call` nodes (assertions / `never` calls):
// arbitrary expressions such as `expect(x).toHaveBeenCalledTimes` or `createStore()(...)` return
// `TYPE_NONE` immediately in O(1) instead of re-entering CFA exponentially.
@(private = "file", require_results)
_eval_flow_dotted_name_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	expr: ast.Expr,
	depth: int = 0,
) -> ct.Type_Id {
	if expr == nil || depth >= 16 {
		return ct.TYPE_NONE
	}
	unwrapped := ast.expr_without_parens(expr)
	if unwrapped == nil {
		return ct.TYPE_NONE
	}
	#partial switch e in unwrapped {
	case ^ast.Ident_Ref:
		if e == nil {
			return ct.TYPE_NONE
		}
		if atom, ok := lookup_pb_atom(c, e.name); ok {
			sym_id := binder.resolve_name(c.pb, file_id, e.id, atom, binder.SYMBOL_VALUE_MASK | {.Alias})
			if sym_id != binder.SYMBOL_ID_NONE {
				return get_type_of_symbol(c, sym_id)
			}
		}
		return ct.TYPE_NONE
	case ^ast.This_Expr:
		return c.cur_this_type
	case ^ast.Super_Expr:
		if c.cur_class_sym != binder.SYMBOL_ID_NONE {
			cls_t := get_declared_type_of_symbol(c, c.cur_class_sym)
			if obj := ct.store_object(&c.store, cls_t); obj != nil {
				bases := ct.object_base_types(&c.store, obj)
				if len(bases) > 0 {
					return bases[0]
				}
			}
		}
		return ct.TYPE_NONE
	case ^ast.Static_Member_Expr:
		if e == nil || e.optional {
			return ct.TYPE_NONE
		}
		obj_t := _eval_flow_dotted_name_type(c, file_id, e.object, depth + 1)
		if obj_t == ct.TYPE_NONE || obj_t == ct.TYPE_ANY || obj_t == ct.TYPE_ERROR {
			return ct.TYPE_NONE
		}
		if prop, ok := get_property_of_type(c, obj_t, intern_str(c, e.property.name)); ok {
			return prop.type_id
		}
		return ct.TYPE_NONE
	case ^ast.Private_Field_Expr:
		if e == nil || e.optional || e.field == nil {
			return ct.TYPE_NONE
		}
		obj_t := _eval_flow_dotted_name_type(c, file_id, e.object, depth + 1)
		if obj_t == ct.TYPE_NONE || obj_t == ct.TYPE_ANY || obj_t == ct.TYPE_ERROR {
			return ct.TYPE_NONE
		}
		priv_buf: [128]u8 = ---
		priv_name: string
		if len(e.field.name) + 1 <= len(priv_buf) {
			priv_buf[0] = '#'
			copy(priv_buf[1:], e.field.name)
			priv_name = string(priv_buf[:len(e.field.name) + 1])
		} else {
			pb_str, _ := arena.alloc_concat(&c.arena, "#", e.field.name)
			priv_name = pb_str
		}
		if prop, ok := get_property_of_type(c, obj_t, intern_str(c, priv_name)); ok {
			return prop.type_id
		}
		return ct.TYPE_NONE
	}
	return ct.TYPE_NONE
}

@(private = "package", require_results)
_get_call_effects_signature :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	call: ^ast.Call_Expr,
	is_flow_call: bool = false,
) -> (sig: ct.Signature, ok: bool) {
	if call == nil {
		return {}, false
	}

	// Memoized lookup & cycle-breaking guard (mirrors tsgo's `signatureLinks.effectsSignature`).
	key := Flow_Call_Key{file_id = file_id, node_id = call.id, is_flow_call = is_flow_call}
	can_memo := call.id != syntax.NODE_ID_NONE && c.flow_state.allocator.procedure != nil
	if can_memo {
		if cached_sid, found := c.flow_state.call_effects_cache[key]; found {
			if cached_sid == ct.SIG_ID_NONE {
				return {}, false
			}
			if sp_cached := ct.store_signature(&c.store, cached_sid); sp_cached != nil {
				return sp_cached^, true
			}
			return {}, false
		}
		if c.flow_state.call_effects_cache.allocator.procedure == nil {
			c.flow_state.call_effects_cache = make(map[Flow_Call_Key]ct.Sig_Id, 32, c.flow_state.allocator)
		}
		// Insert `SIG_ID_NONE` sentinel before evaluating so any re-entrant CFA cycle breaks in O(1).
		c.flow_state.call_effects_cache[key] = ct.SIG_ID_NONE
	}

	callee_t: ct.Type_Id
	if is_flow_call {
		callee_t = _eval_flow_dotted_name_type(c, file_id, call.callee)
	} else {
		callee_t = _eval_flow_expr_type(c, file_id, call.callee)
	}

	// For non-Flow_Call condition predicates (e.g. `if (fn && fn(x))`), only retain a negative
	// memo entry if `callee_t` is concrete/non-nullable so a pre-narrowing check cannot poison
	// a later narrowed call check.
	keep_negative_memo := is_flow_call || (callee_t != ct.TYPE_NONE && callee_t != ct.TYPE_UNKNOWN && (ct.store_flags(&c.store, callee_t) & {.Null, .Undefined}) == {} && ct.store_kind(&c.store, callee_t) != .Union)
	resolved_sid := ct.SIG_ID_NONE
	defer if can_memo {
		if resolved_sid != ct.SIG_ID_NONE {
			c.flow_state.call_effects_cache[key] = resolved_sid
		} else if !keep_negative_memo {
			delete_key(&c.flow_state.call_effects_cache, key)
		}
	}

	if callee_t == ct.TYPE_NONE || callee_t == ct.TYPE_ANY || callee_t == ct.TYPE_ERROR {
		return {}, false
	}
	sbuf: _Sig_Buf
	defer _sig_buf_destroy(&sbuf)
	_collect_signatures_buf(c, callee_t, false, &sbuf)
	sigs := _sig_buf_slice(&sbuf)
	if len(sigs) == 0 {
		return {}, false
	}

	arg_count := len(call.arguments)
	is_overloaded := len(sigs) > 1
	for sid in sigs {
		sp_ptr := ct.store_signature(&c.store, sid)
		if sp_ptr == nil {
			continue
		}
		sp_val := sp_ptr^
		has_effect := sp_val.predicate.kind != .None || (.Never in ct.store_flags(&c.store, sp_val.return_type))
		if !has_effect {
			// If an earlier non-predicate overload matches an `any` argument (e.g. Lodash's
			// `<T extends { __lodashAnyHack: any }>(value: T): boolean` guard before predicate
			// overloads), TypeScript selects that overload and does NOT apply later predicates!
			if is_overloaded && arg_count == 1 && len(sp_val.params) == 1 && len(sp_val.type_params) > 0 {
				if arg0, ok0 := ast.argument_as_expr(call.arguments[0]); ok0 && arg0 != nil {
					if _eval_flow_expr_type(c, file_id, arg0) == ct.TYPE_ANY {
						return {}, false
					}
				}
			}
			continue
		}
		if arg_count >= int(sp_val.min_arg_count) && (sp_val.has_rest || arg_count <= len(sp_val.params)) {
			// Instantiate generic predicate signature using explicit or inferred type arguments.
			cand_sig := sp_val
			cand_sid := sid
			if len(sp_val.type_params) > 0 {
				tparams_stack: [8]ct.Type_Id = ---
				tparams_copy, tp_heap := _stack_or_heap_copy(sp_val.type_params, tparams_stack[:], c.heap_alloc)
				defer if tp_heap {
					delete(tparams_copy, c.heap_alloc)
				}
				if len(tparams_copy) != len(sp_val.type_params) {
					c.oom = true
					return {}, false
				}
				if call.type_arguments != nil {
					if len(call.type_arguments.params) != len(tparams_copy) {
						if is_overloaded {
							continue
						}
					} else {
						targs_stack: [8]ct.Type_Id = ---
						targs, ta_heap := _stack_or_heap_alloc(ct.Type_Id, targs_stack[:], len(tparams_copy), c.heap_alloc)
						defer if ta_heap {
							delete(targs, c.heap_alloc)
						}
						if len(targs) != len(tparams_copy) {
							c.oom = true
							return {}, false
						}
						for ta, i in call.type_arguments.params {
							targs[i] = get_type_from_type_node(c, file_id, ta)
						}
						mapper, _ := ct.make_array_mapper(&c.store, tparams_copy, targs)
						inst_sid := instantiate_signature(c, sid, mapper, true)
						if inst_sp := ct.store_signature(&c.store, inst_sid); inst_sp != nil {
							cand_sig = inst_sp^
							cand_sid = inst_sid
						}
					}
				} else if c.flow_state.eval_depth < MAX_FLOW_EVAL_DEPTH {
					c.flow_state.eval_depth += 1
					save_diags := c.diags
					c.diags = nil
					this_arg_t := _extract_call_receiver_type(c, file_id, call.callee) if sp_val.this_param != ct.TYPE_NONE else ct.TYPE_NONE
					inferred, inf_ok := infer_call_type_arguments(c, file_id, sid, tparams_copy, &sp_val, call.arguments, ct.TYPE_NONE, false, ct.TYPE_NONE, this_arg_t)
					c.diags = save_diags
					c.flow_state.eval_depth -= 1
					if inf_ok && len(inferred) == len(tparams_copy) {
						mapper, _ := ct.make_array_mapper(&c.store, tparams_copy, inferred)
						delete(inferred, c.heap_alloc)
						inst_sid := instantiate_signature(c, sid, mapper, true)
						if inst_sp := ct.store_signature(&c.store, inst_sid); inst_sp != nil {
							cand_sig = inst_sp^
							cand_sid = inst_sid
						}
					} else {
						if inferred != nil {
							delete(inferred, c.heap_alloc)
						}
						if is_overloaded {
							continue
						}
					}
				} else if is_overloaded {
					continue
				}
			}
			// When the callee is overloaded (e.g. `Array.prototype.every` predicate overload vs
			// boolean overload), verify that all call arguments actually satisfy this candidate's
			// parameter types (rejecting plain boolean callbacks against `x => x is S` params).
			if is_overloaded && !_validate_call_effects_args(c, file_id, cand_sig, call.arguments) {
				continue
			}
			resolved_sid = cand_sid
			return cand_sig, true
		}
	}
	return {}, false
}

@(private = "file", require_results)
_validate_call_effects_args :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	sig: ct.Signature,
	args: []ast.Argument,
) -> bool {
	if c.flow_state.eval_depth >= MAX_FLOW_EVAL_DEPTH {
		return false
	}
	c.flow_state.eval_depth += 1
	save_diags := c.diags
	c.diags = nil
	defer {
		c.diags = save_diags
		c.flow_state.eval_depth -= 1
	}

	for a, i in args {
		if _, is_spread := a.(^ast.Spread_Element); is_spread {
			return true
		}
		arg_expr, ok := ast.argument_as_expr(a)
		if !ok || arg_expr == nil {
			continue
		}
		param_t := ct.TYPE_NONE
		if sig.has_rest && len(sig.params) > 0 && i >= len(sig.params) - 1 {
			rest_t := sig.params[len(sig.params) - 1].type_id
			if elem_t, has_el := get_iterable_element_type(c, rest_t); has_el {
				param_t = elem_t
			} else {
				param_t = ct.TYPE_ANY
			}
		} else if i < len(sig.params) {
			p := sig.params[i]
			param_t = p.type_id
			if p.is_optional && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
				param_t, _ = ct.make_union2(&c.store, param_t, ct.TYPE_UNDEFINED)
			}
		}
		if param_t == ct.TYPE_NONE || param_t == ct.TYPE_ANY || param_t == ct.TYPE_UNKNOWN || param_t == ct.TYPE_ERROR {
			continue
		}
		arg_t := check_expr(c, file_id, arg_expr, param_t)
		if arg_t == ct.TYPE_NONE || arg_t == ct.TYPE_ERROR {
			continue
		}
		if !is_type_assignable_to(c, arg_t, param_t) {
			return false
		}
	}
	return true
}

@(private = "package", require_results)
_is_nullish_coalesce_lhs :: proc "contextless" (f: ^binder.File_Bind_Result, expr: ast.Expr) -> bool {
	id := ast.expr_id(expr)
	if id == syntax.NODE_ID_NONE || int(id) >= len(f.parents) {
		return false
	}
	par_id := f.parents[id]
	if par_id == syntax.NODE_ID_NONE || int(par_id) >= len(f.nodes) {
		return false
	}
	#partial switch par in f.nodes[par_id] {
	case ^ast.Logical_Expr:
		return par != nil && par.op == .Coalesce && ast.expr_id(par.left) == id
	case ^ast.Assignment_Expr:
		if par != nil && par.op == .Logical_Nullish {
			if le, ok := _assign_target_to_expr(par.left); ok {
				return ast.expr_id(le) == id
			}
		}
	}
	return false
}

@(private = "package", require_results)
_const_var_initializer :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	ref: ^ast.Ident_Ref,
) -> (^ast.Variable_Declarator, ast.Expr, bool) {
	atom, in_pb := lookup_pb_atom(c, ref.name)
	if !in_pb {
		return nil, nil, false
	}
	sym_id := binder.resolve_name(c.pb, file_id, ref.id, atom, binder.SYMBOL_VALUE_MASK)
	if sym_id == binder.SYMBOL_ID_NONE {
		return nil, nil, false
	}
	sym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, sym_id))
	if sym == nil || .Const_Variable not_in sym.flags || sym.value_declaration.file != file_id {
		return nil, nil, false
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || int(sym.value_declaration.node) >= len(f.nodes) {
		return nil, nil, false
	}
	if vd, ok := f.nodes[sym.value_declaration.node].(^ast.Variable_Declarator); ok && vd != nil && vd.type_annotation == nil && vd.init != nil {
		return vd, vd.init, true
	}
	return nil, nil, false
}

@(private = "package", require_results)
_enclosing_flow_container :: proc "contextless" (f: ^binder.File_Bind_Result, node_id: syntax.Node_Id) -> syntax.Node_Id {
	cur := node_id
	for _ in 0 ..< 256 {
		if cur == syntax.NODE_ID_NONE || int(cur) >= len(f.parents) {
			break
		}
		par := f.parents[cur]
		if par == syntax.NODE_ID_NONE || int(par) >= len(f.nodes) {
			return f.program.id if f.program != nil else syntax.NODE_ID_NONE
		}
		#partial switch _ in f.nodes[par] {
		case ^ast.Function_Node, ^ast.Arrow_Function_Expr, ^ast.Static_Block, ^ast.Program:
			return par
		}
		cur = par
	}
	return f.program.id if f.program != nil else syntax.NODE_ID_NONE
}

@(private = "package", require_results)
_unwrap_reference_candidate :: proc "contextless" (expr: ast.Expr) -> ast.Expr {
	cur := expr
	for cur != nil {
		#partial switch e in cur {
		case ^ast.Paren_Expr:
			cur = e.expression if e != nil else nil
		case ^ast.Assignment_Expr:
			if e != nil && (e.op == .Assign || syntax.assignment_op_is_logical(e.op)) {
				if le, ok := _assign_target_to_expr(e.left); ok {
					cur = le
					continue
				}
			}
			return cur
		case ^ast.Sequence_Expr:
			if e != nil && len(e.expressions) > 0 {
				cur = e.expressions[len(e.expressions) - 1]
				continue
			}
			return cur
		case:
			return cur
		}
	}
	return nil
}

@(private = "package", require_results)
_extract_string_literal_text :: proc "contextless" (expr: ast.Expr) -> (string, bool) {
	unwrapped := ast.expr_without_parens(expr)
	#partial switch e in unwrapped {
	case ^ast.String_Literal:
		if e != nil {
			return string(e.value), true
		}
	case ^ast.Template_Literal:
		if e != nil && len(e.expressions) == 0 && len(e.quasis) == 1 {
			return string(e.quasis[0].cooked), true
		}
	}
	return "", false
}

@(private = "package", require_results)
_is_always_false_expr :: proc "contextless" (expr: ast.Expr) -> bool {
	if expr == nil {
		return false
	}
	unwrapped := ast.expr_without_parens(expr)
	#partial switch e in unwrapped {
	case ^ast.Boolean_Literal:
		return e != nil && !e.value
	case ^ast.Logical_Expr:
		if e == nil {
			return false
		}
		if e.op == .And {
			return _is_always_false_expr(e.left) || _is_always_false_expr(e.right)
		}
		if e.op == .Or {
			return _is_always_false_expr(e.left) && _is_always_false_expr(e.right)
		}
	}
	return false
}

@(private = "package", require_results)
_assign_target_to_expr :: proc "contextless" (target: ast.Assign_Target) -> (ast.Expr, bool) {
	#partial switch t in target {
	case ^ast.Ident_Ref:
		return t, t != nil
	case ^ast.Static_Member_Expr:
		return t, t != nil
	case ^ast.Computed_Member_Expr:
		return t, t != nil
	case ^ast.Private_Field_Expr:
		return t, t != nil
	case ^ast.Ts_Non_Null_Expr:
		return t, t != nil
	case ^ast.Ts_As_Expr:
		return t, t != nil
	case ^ast.Ts_Satisfies_Expr:
		return t, t != nil
	case ^ast.Ts_Type_Assertion:
		return t, t != nil
	}
	return nil, false
}

@(private = "package", require_results)
_ast_node_to_expr :: proc "contextless" (n: ast.Ast_Node) -> (ast.Expr, bool) {
	#partial switch v in n {
	case ^ast.Boolean_Literal:
		return v, true
	case ^ast.Null_Literal:
		return v, true
	case ^ast.Numeric_Literal:
		return v, true
	case ^ast.BigInt_Literal:
		return v, true
	case ^ast.String_Literal:
		return v, true
	case ^ast.RegExp_Literal:
		return v, true
	case ^ast.Ident_Ref:
		return v, true
	case ^ast.This_Expr:
		return v, true
	case ^ast.Super_Expr:
		return v, true
	case ^ast.Import_Meta:
		return v, true
	case ^ast.New_Target:
		return v, true
	case ^ast.Template_Literal:
		return v, true
	case ^ast.Computed_Member_Expr:
		return v, true
	case ^ast.Static_Member_Expr:
		return v, true
	case ^ast.Private_Field_Expr:
		return v, true
	case ^ast.Call_Expr:
		return v, true
	case ^ast.New_Expr:
		return v, true
	case ^ast.Update_Expr:
		return v, true
	case ^ast.Unary_Expr:
		return v, true
	case ^ast.Binary_Expr:
		return v, true
	case ^ast.Private_In_Expr:
		return v, true
	case ^ast.Logical_Expr:
		return v, true
	case ^ast.Conditional_Expr:
		return v, true
	case ^ast.Assignment_Expr:
		return v, true
	case ^ast.Sequence_Expr:
		return v, true
	case ^ast.Await_Expr:
		return v, true
	case ^ast.Chain_Expr:
		return v, true
	case ^ast.Paren_Expr:
		return v, true
	case ^ast.Ts_As_Expr:
		return v, true
	case ^ast.Ts_Satisfies_Expr:
		return v, true
	case ^ast.Ts_Type_Assertion:
		return v, true
	case ^ast.Ts_Non_Null_Expr:
		return v, true
	}
	return nil, false
}

@(private = "package")
_push_type_unique :: proc(
	stack_buf: ^[dynamic; 16]ct.Type_Id,
	heap_buf: ^[dynamic]ct.Type_Id,
	use_heap: ^bool,
	alloc: mem.Allocator,
	t: ct.Type_Id,
) {
	items := heap_buf[:] if use_heap^ else stack_buf[:]
	for existing in items {
		if existing == t {
			return
		}
	}
	if !use_heap^ {
		if len(stack_buf^) < cap(stack_buf^) {
			append(stack_buf, t)
			return
		}
		hb, _ := make([dynamic]ct.Type_Id, len(stack_buf^), 32, alloc)
		copy(hb[:], stack_buf[:])
		heap_buf^ = hb
		use_heap^ = true
	}
	_, _ = append(heap_buf, t)
}

// =============================================================================
// Phase 4B: Per-File Mutated-Symbols Compact Table (Lazy Closure & Alias Soundness)
// =============================================================================

@(private = "file")
_Mutated_Sym_Collector :: struct {
	stack_buf: [32]binder.Symbol_Id,
	len:       int,
	heap:      [dynamic]binder.Symbol_Id,
	is_heap:   bool,
	alloc:     mem.Allocator,
}

@(private = "file")
_mutated_collector_push :: proc(col: ^_Mutated_Sym_Collector, sym_id: binder.Symbol_Id) {
	if sym_id == binder.SYMBOL_ID_NONE {
		return
	}
	if !col.is_heap {
		for existing in col.stack_buf[:col.len] {
			if existing == sym_id {
				return
			}
		}
		if col.len < len(col.stack_buf) {
			col.stack_buf[col.len] = sym_id
			col.len += 1
			return
		}
		hb, err := make([dynamic]binder.Symbol_Id, col.len, 64, col.alloc)
		if err != nil {
			return
		}
		copy(hb[:], col.stack_buf[:col.len])
		col.heap = hb
		col.is_heap = true
	}
	_, _ = append(&col.heap, sym_id)
}

@(private = "package", require_results)
_is_symbol_mutated_in_file :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	sym_id: binder.Symbol_Id,
) -> bool {
	if c == nil || c.pb == nil || file_id == binder.FILE_ID_NONE || sym_id == binder.SYMBOL_ID_NONE {
		return true
	}
	canon := binder.get_canonical_symbol(c.pb, sym_id)
	// O(1) fast-exit for non-assignable / immutable declarations (avoids scanning file flow nodes).
	if sym := binder.get_symbol(c.pb, canon); sym != nil {
		if (sym.flags & {.Function, .Class, .Regular_Enum, .Const_Enum, .Value_Module, .Namespace_Module, .Alias, .Const_Variable}) != {} {
			return false
		}
	}
	fs := &c.flow_state
	if len(fs.mutated_by_file) == 0 && len(c.pb.files) > 0 {
		arr, err := make([]File_Mutated_Symbols, len(c.pb.files), arena.allocator(&c.arena))
		if err != nil {
			return true
		}
		fs.mutated_by_file = arr
	}
	if int(file_id) >= len(fs.mutated_by_file) {
		return true
	}
	entry := &fs.mutated_by_file[file_id]
	if !entry.computed {
		_compute_file_mutated_symbols(c, file_id, entry)
	}
	syms := entry.syms
	n := len(syms)
	if n == 0 {
		return false
	}
	if n <= 16 {
		for s in syms {
			if s == canon {
				return true
			}
		}
		return false
	}
	// Binary search on sorted unique Symbol_Ids when > 16 mutated symbols in a file.
	lo := 0
	hi := n - 1
	for lo <= hi {
		mid := int(uint(lo + hi) >> 1)
		v := syms[mid]
		if v == canon {
			return true
		}
		if v < canon {
			lo = mid + 1
		} else {
			hi = mid - 1
		}
	}
	return false
}

@(private = "file")
_compute_file_mutated_symbols :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	out: ^File_Mutated_Symbols,
) {
	out.computed = true
	f := binder.get_file(c.pb, file_id)
	if f == nil || len(c.pb.symbols) == 0 {
		return
	}

	col: _Mutated_Sym_Collector = ---
	col.len = 0
	col.is_heap = false
	col.alloc = c.heap_alloc
	defer if col.is_heap {
		delete(col.heap)
	}

	// Walk compact `.Assignment` Flow_Nodes instead of all AST nodes (~25x fewer nodes scanned).
	for fn in f.flow_nodes {
		if .Assignment not_in fn.flags {
			continue
		}
		nid := fn.node
		if nid == syntax.NODE_ID_NONE || int(nid) >= len(f.nodes) {
			continue
		}
		#partial switch n in f.nodes[nid] {
		case ^ast.Ident_Ref:
			_mark_ident_ref_mutated(c, file_id, n, &col)
		case ^ast.Ts_Non_Null_Expr:
			if n != nil {
				if ir, ok := ast.expr_without_parens(n.expression).(^ast.Ident_Ref); ok {
					_mark_ident_ref_mutated(c, file_id, ir, &col)
				}
			}
		case ^ast.Update_Expr:
			if n != nil {
				_mark_simple_assign_target_mutated(c, file_id, n.argument, &col)
			}
		case ^ast.Variable_Declarator:
			// Only `var` declarations can legally re-declare and mutate an earlier symbol.
			if n != nil && n.init != nil && int(n.id) < len(f.parents) {
				par_id := f.parents[n.id]
				if par_id != syntax.NODE_ID_NONE && int(par_id) < len(f.nodes) {
					if vd, is_vd := f.nodes[par_id].(^ast.Variable_Declaration); is_vd && vd != nil && vd.kind == .Var {
						if ds := _node_symbol(c, file_id, n.id); ds != binder.SYMBOL_ID_NONE {
							canon := binder.get_canonical_symbol(c.pb, ds)
							if sym := binder.get_symbol(c.pb, canon); sym != nil &&
								sym.value_declaration.file == file_id && sym.value_declaration.node != n.id {
								_mutated_collector_push(&col, canon)
							}
						}
					}
				}
			}
		case ^ast.Binding_Ident:
			// Destructured `var` re-declaration (e.g. `var { x } = obj` mutating an earlier `var x`).
			if n != nil {
				if ds := _node_symbol(c, file_id, n.id); ds != binder.SYMBOL_ID_NONE {
					canon := binder.get_canonical_symbol(c.pb, ds)
					if sym := binder.get_symbol(c.pb, canon); sym != nil &&
						sym.value_declaration.file == file_id && sym.value_declaration.node != n.id {
						cur_p := n.id
						for _ in 0 ..< 16 {
							if int(cur_p) >= len(f.parents) {
								break
							}
							par_id := f.parents[cur_p]
							if par_id == syntax.NODE_ID_NONE || int(par_id) >= len(f.nodes) {
								break
							}
							if vd, is_vd := f.nodes[par_id].(^ast.Variable_Declaration); is_vd {
								if vd != nil && vd.kind == .Var {
									_mutated_collector_push(&col, canon)
								}
								break
							}
							cur_p = par_id
						}
					}
				}
			}
		}
	}

	src := col.heap[:] if col.is_heap else col.stack_buf[:col.len]
	if len(src) == 0 {
		return
	}
	if col.is_heap {
		// Sort and deduplicate in O(m log m) before copying the compact unique slice into checker arena.
		slice.sort(src)
		w := 1
		for i in 1 ..< len(src) {
			if src[i] != src[w - 1] {
				src[w] = src[i]
				w += 1
			}
		}
		src = src[:w]
	} else if len(src) > 16 {
		slice.sort(src)
	}
	stored, err := non_zero_make([]binder.Symbol_Id, len(src), arena.allocator(&c.arena))
	if err != nil {
		return
	}
	copy(stored, src)
	out.syms = stored
}

@(private = "file")
_mark_ident_ref_mutated :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	ref: ^ast.Ident_Ref,
	col: ^_Mutated_Sym_Collector,
) {
	if ref == nil {
		return
	}
	if atom, ok := lookup_pb_atom(c, ref.name); ok {
		sym_id := binder.resolve_name(c.pb, file_id, ref.id, atom, binder.SYMBOL_VALUE_MASK | {.Alias})
		if sym_id != binder.SYMBOL_ID_NONE {
			_mutated_collector_push(col, binder.get_canonical_symbol(c.pb, sym_id))
		}
	}
}

@(private = "file")
_mark_simple_assign_target_mutated :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	target: ast.Simple_Assign_Target,
	col: ^_Mutated_Sym_Collector,
) {
	#partial switch t in target {
	case ^ast.Ident_Ref:
		_mark_ident_ref_mutated(c, file_id, t, col)
	case ^ast.Ts_Non_Null_Expr:
		if t != nil {
			if ir, ok := ast.expr_without_parens(t.expression).(^ast.Ident_Ref); ok {
				_mark_ident_ref_mutated(c, file_id, ir, col)
			}
		}
	case ^ast.Ts_As_Expr:
		if t != nil {
			if ir, ok := ast.expr_without_parens(t.expression).(^ast.Ident_Ref); ok {
				_mark_ident_ref_mutated(c, file_id, ir, col)
			}
		}
	case ^ast.Ts_Type_Assertion:
		if t != nil {
			if ir, ok := ast.expr_without_parens(t.expression).(^ast.Ident_Ref); ok {
				_mark_ident_ref_mutated(c, file_id, ir, col)
			}
		}
	}
}

// =============================================================================
// Phase 4B: Aliased `const` Condition Soundness Verification
// =============================================================================

// Ensure that expanding `const isStr = typeof x === "string";` at the active condition
// is sound: `w.target` must NOT have been reassigned between `vd`'s initializer and `w.cur_flow`.
@(private = "package", require_results)
_is_const_alias_valid_at_flow :: proc(w: ^_Flow_Walk, vd: ^ast.Variable_Declarator) -> bool {
	if vd == nil {
		return false
	}
	if w.target.is_destr_pattern {
		return true
	}
	if _flow_target_is_symbol(w.target) && w.target.prop_len == 0 {
		sym := binder.get_symbol(w.c.pb, w.target.base_sym)
		if sym != nil && .Const_Variable in sym.flags {
			return true
		}
		if !_is_symbol_mutated_in_file(w.c, w.file_id, w.target.base_sym) {
			return true
		}
		// Symbol IS mutated somewhere in the file: walk linear chain from `w.cur_flow` back to `vd`'s flow node
		// to verify no assignment to `w.target` intervened!
		f := w.f
		if w.cur_flow == binder.FLOW_ID_NONE || int(vd.id) >= len(f.node_flow) {
			return false
		}
		vd_flow := f.node_flow[vd.id]
		cur := w.cur_flow
		for _ in 0 ..< 64 {
			if cur == binder.FLOW_ID_NONE || int(cur) >= len(f.flow_nodes) {
				return false
			}
			if cur == vd_flow {
				return true
			}
			fn := f.flow_nodes[cur]
			if .Assignment in fn.flags {
				if fn.node == vd.id {
					return true
				}
				if _flow_assignment_targets_sym(w.c, w.file_id, f, fn.node, w.target.base_sym) {
					return false
				}
				cur = binder.flow_node_antecedent(fn)
				continue
			}
			if .Start in fn.flags || .Unreachable in fn.flags || .Loop_Label in fn.flags || .Branch_Label in fn.flags {
				return false
			}
			cur = binder.flow_node_antecedent(fn)
		}
		return false
	}
	// Match TypeScript's `isConstantReference`: const-alias narrowing for member targets
	// (`obj.prop`, `this.prop`) ONLY applies when the base is a constant reference (`this`,
	// `const`, or non-mutated local/param) AND every traversed property is `readonly`.
	if w.target.prop_len > 0 {
		cur_t := ct.TYPE_NONE
		if _flow_target_is_this(w.target) {
			cur_t = w.c.cur_this_type
		} else if _flow_target_is_symbol(w.target) {
			base_sym := binder.get_symbol(w.c.pb, w.target.base_sym)
			if base_sym == nil {
				return false
			}
			if (.Const_Variable not_in base_sym.flags) && _is_symbol_mutated_in_file(w.c, w.file_id, w.target.base_sym) {
				return false
			}
			cur_t = get_type_of_symbol(w.c, w.target.base_sym)
		} else {
			return false
		}
		if cur_t == ct.TYPE_NONE || cur_t == ct.TYPE_ANY || cur_t == ct.TYPE_ERROR {
			return false
		}
		for i in 0 ..< int(w.target.prop_len) {
			if w.target.prop_syms[i] != binder.SYMBOL_ID_NONE {
				return false
			}
			nn, _ := ct.get_non_nullable_type(&w.c.store, cur_t)
			prop, found := get_property_of_type(w.c, nn, w.target.prop_chain[i])
			if !found || (.Readonly not_in prop.flags) {
				return false
			}
			cur_t = prop.type_id
		}
		return true
	}
	return true
}

// =============================================================================
// Phase 4B: Destructured Discriminated Unions (`const { kind, val } = action`)
// =============================================================================

@(private = "file")
_Destructured_Binding :: struct {
	pattern_node: syntax.Node_Id,
	prop_atom:    str.Atom,
	source_union: ct.Type_Id,
}

@(private = "package", require_results)
_get_destructured_binding_info :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	f: ^binder.File_Bind_Result,
	sym_id: binder.Symbol_Id,
) -> (_Destructured_Binding, bool) {
	sym := binder.get_symbol(c.pb, sym_id)
	if sym == nil || sym.value_declaration.file != file_id {
		return {}, false
	}
	bi_id := sym.value_declaration.node
	if bi_id == syntax.NODE_ID_NONE || int(bi_id) >= len(f.nodes) || int(bi_id) >= len(f.parents) {
		return {}, false
	}
	if _, is_bi := f.nodes[bi_id].(^ast.Binding_Ident); !is_bi {
		return {}, false
	}

	par_id := f.parents[bi_id]
	if par_id == syntax.NODE_ID_NONE || int(par_id) >= len(f.nodes) {
		return {}, false
	}

	pat_node_id := syntax.NODE_ID_NONE
	prop_atom := str.ATOM_NONE

	#partial switch par in f.nodes[par_id] {
	case ^ast.Binding_Property:
		if par == nil || int(par_id) >= len(f.parents) {
			return {}, false
		}
		gp_id := f.parents[par_id]
		if gp_id == syntax.NODE_ID_NONE || int(gp_id) >= len(f.nodes) {
			return {}, false
		}
		if _, is_op := f.nodes[gp_id].(^ast.Object_Pattern); !is_op {
			return {}, false
		}
		ka := str.ATOM_NONE
		kok := false
		if par.computed {
			if c.flow_state.eval_depth >= 4 {
				return {}, false
			}
			c.flow_state.eval_depth += 1
			save_diags := c.diags
			c.diags = nil
			ka, kok = _property_key_atom(c, file_id, ast.binding_property_key(par), true)
			c.diags = save_diags
			c.flow_state.eval_depth -= 1
		} else {
			ka, kok = _property_key_atom(c, file_id, ast.binding_property_key(par), false)
		}
		if !kok {
			return {}, false
		}
		pat_node_id = gp_id
		prop_atom = ka

	case ^ast.Array_Pattern:
		if par == nil {
			return {}, false
		}
		elem_idx := -1
		for raw_el, idx in par.elements {
			if el_pat, ok := raw_el.(ast.Binding_Pattern); ok && el_pat != nil && _binding_pattern_id(el_pat) == bi_id {
				elem_idx = idx
				break
			}
		}
		if elem_idx < 0 {
			return {}, false
		}
		idx_lit, _ := ct.make_number_literal(&c.store, f64(elem_idx))
		ld := ct.store_literal(&c.store, idx_lit)
		if ld == nil {
			return {}, false
		}
		pat_node_id = par_id
		prop_atom = intern_str(c, ld.raw_text)
	}

	if pat_node_id == syntax.NODE_ID_NONE || int(pat_node_id) >= len(f.parents) {
		return {}, false
	}
	// Only immutable destructured bindings (const or never-reassigned) can participate in union discrimination.
	if .Const_Variable not_in sym.flags && _is_symbol_mutated_in_file(c, file_id, sym_id) {
		return {}, false
	}

	// Find the enclosing Variable_Declarator or Formal_Parameter and get its union source type.
	owner_id := f.parents[pat_node_id]
	if owner_id == syntax.NODE_ID_NONE || int(owner_id) >= len(f.nodes) {
		return {}, false
	}
	src_t := ct.TYPE_NONE
	#partial switch own in f.nodes[owner_id] {
	case ^ast.Variable_Declarator:
		if own != nil {
			src_t = _get_cached_node_type(c, file_id, own.id)
			if src_t == ct.TYPE_NONE {
				if own.type_annotation != nil {
					src_t = get_type_from_type_annotation(c, file_id, own.type_annotation)
				} else if own.init != nil {
					src_t = _eval_flow_expr_type(c, file_id, own.init)
				}
			}
		}
	case ^ast.Formal_Parameter:
		if own != nil {
			src_t = _get_cached_node_type(c, file_id, own.id)
			if src_t == ct.TYPE_NONE && own.type_annotation != nil {
				src_t = get_type_from_type_annotation(c, file_id, own.type_annotation)
			}
		}
	}

	if src_t == ct.TYPE_NONE || src_t == ct.TYPE_ANY || src_t == ct.TYPE_ERROR {
		return {}, false
	}
	nn_src, _ := ct.get_non_nullable_type(&c.store, src_t)
	if ct.store_kind(&c.store, nn_src) != .Union {
		return {}, false
	}
	return _Destructured_Binding{
		pattern_node = pat_node_id,
		prop_atom    = prop_atom,
		source_union = nn_src,
	}, true
}

// Extract a Flow_Target for `expr` within walk `w`.
//   1. When `w.target` is a destructured union pattern (`const { kind, val } = action`), rewrites
//      any immutable sibling binding reference `kind` (or `kind.sub`) into `<pattern>.kind(.sub)`.
//   2. When `w.target` is a base object (`e`), rewrites immutable aliased/destructured property
//      bindings (`const { kind } = e` or `const k = e.kind`) into `e.kind(.sub)` so ALL
//      discriminant narrowers (`===`, `!==`, `typeof`, truthiness, `switch`, `Array.isArray`,
//      type predicates) narrow `e` uniformly!
@(private = "package", require_results)
_extract_flow_target_for_walk :: proc(w: ^_Flow_Walk, expr: ast.Expr) -> Flow_Target {
	et := _extract_flow_target(w.c, w.file_id, expr)
	if !et.valid || et.base_kind != .Symbol {
		return et
	}
	if int(et.prop_len) >= MAX_FLOW_PROP_CHAIN {
		return et
	}
	if w.target.is_destr_pattern {
		if sib_prop, is_sib := _lookup_sibling_destr_prop(w.c, w.file_id, w.f, et.base_sym, w.target.destr_pattern); is_sib {
			mapped := Flow_Target{
				destr_pattern    = w.target.destr_pattern,
				is_destr_pattern = true,
				prop_len         = et.prop_len + 1,
				valid            = true,
			}
			mapped.prop_chain[0] = sib_prop
			for i in 0 ..< int(et.prop_len) {
				mapped.prop_chain[i + 1] = et.prop_chain[i]
				mapped.prop_syms[i + 1] = et.prop_syms[i]
			}
			return mapped
		}
		return et
	}
	if _flow_target_is_this(w.target) || (_flow_target_is_symbol(w.target) && et.base_sym != w.target.base_sym) {
		if prefix, prefix_len, ok := _lookup_aliased_base_prop_chain(w.c, w.file_id, w.f, et.base_sym, w.target); ok {
			if prefix_len + int(et.prop_len) <= MAX_FLOW_PROP_CHAIN {
				mapped := Flow_Target{
					base_sym  = w.target.base_sym,
					base_kind = w.target.base_kind,
					prop_len  = u8(prefix_len) + et.prop_len,
					valid     = true,
				}
				for i in 0 ..< prefix_len {
					mapped.prop_chain[i] = prefix[i]
				}
				for i in 0 ..< int(et.prop_len) {
					mapped.prop_chain[prefix_len + i] = et.prop_chain[i]
					mapped.prop_syms[prefix_len + i] = et.prop_syms[i]
				}
				return mapped
			}
		}
	}
	return et
}

@(private = "file", require_results)
_alias_init_matches_target_prefix :: proc "contextless" (target, init_t: Flow_Target) -> bool {
	if !init_t.valid || init_t.is_destr_pattern {
		return false
	}
	if target.base_kind != init_t.base_kind {
		return false
	}
	if target.base_kind == .Symbol && target.base_sym != init_t.base_sym {
		return false
	}
	if init_t.prop_len <= target.prop_len {
		return false
	}
	for i in 0 ..< int(target.prop_len) {
		if target.prop_chain[i] != init_t.prop_chain[i] || target.prop_syms[i] != init_t.prop_syms[i] {
			return false
		}
	}
	for i in int(target.prop_len) ..< int(init_t.prop_len) {
		if init_t.prop_syms[i] != binder.SYMBOL_ID_NONE {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_alias_init_matches_target_eq_or_prefix :: proc "contextless" (target, init_t: Flow_Target) -> bool {
	if !init_t.valid || init_t.is_destr_pattern {
		return false
	}
	if target.base_kind != init_t.base_kind {
		return false
	}
	if target.base_kind == .Symbol && target.base_sym != init_t.base_sym {
		return false
	}
	if init_t.prop_len < target.prop_len {
		return false
	}
	for i in 0 ..< int(target.prop_len) {
		if target.prop_chain[i] != init_t.prop_chain[i] || target.prop_syms[i] != init_t.prop_syms[i] {
			return false
		}
	}
	for i in int(target.prop_len) ..< int(init_t.prop_len) {
		if init_t.prop_syms[i] != binder.SYMBOL_ID_NONE {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_lookup_aliased_base_prop_chain :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	f: ^binder.File_Bind_Result,
	alias_sym: binder.Symbol_Id,
	target: Flow_Target,
) -> (chain: [MAX_FLOW_PROP_CHAIN]str.Atom, chain_len: int, ok: bool) {
	if alias_sym == binder.SYMBOL_ID_NONE || (!_flow_target_is_this(target) && !_flow_target_is_symbol(target)) {
		return {}, 0, false
	}
	sym := binder.get_symbol(c.pb, alias_sym)
	if sym == nil || sym.value_declaration.file != file_id {
		return {}, 0, false
	}
	bi_id := sym.value_declaration.node
	if bi_id == syntax.NODE_ID_NONE || int(bi_id) >= len(f.nodes) || int(bi_id) >= len(f.parents) {
		return {}, 0, false
	}
	// Check AST alias shape BEFORE running per-file mutation checks (rejects 99%+ of non-alias refs in O(1)!).
	matched := false
	// Simple `const k = e.kind` (or `const k = (((this).test).type)`): `value_declaration.node` may be
	// the `Variable_Declarator` itself or its `Binding_Ident` child.
	if vd, is_vd := f.nodes[bi_id].(^ast.Variable_Declarator); is_vd && vd != nil && vd.init != nil {
		init_t := _extract_flow_target(c, file_id, vd.init)
		if _alias_init_matches_target_prefix(target, init_t) {
			chain = init_t.prop_chain
			chain_len = int(init_t.prop_len)
			matched = true
		}
	}
	if !matched {
		par_id := f.parents[bi_id]
		if par_id == syntax.NODE_ID_NONE || int(par_id) >= len(f.nodes) {
			return {}, 0, false
		}
		#partial switch par in f.nodes[par_id] {
		case ^ast.Variable_Declarator:
			// `const k = e.kind` (or `const k = e.meta.kind`)
			if par != nil && par.init != nil {
				init_t := _extract_flow_target(c, file_id, par.init)
				if _alias_init_matches_target_prefix(target, init_t) {
					chain = init_t.prop_chain
					chain_len = int(init_t.prop_len)
					matched = true
				}
			}
		case ^ast.Binding_Property:
			// `const { kind } = e` (or `const { type: _t1 } = (((this).test))`)
			if par != nil && int(par_id) < len(f.parents) {
				gp_id := f.parents[par_id]
				if gp_id != syntax.NODE_ID_NONE && int(gp_id) < len(f.nodes) && int(gp_id) < len(f.parents) {
					if _, is_op := f.nodes[gp_id].(^ast.Object_Pattern); is_op {
						owner_id := f.parents[gp_id]
						if owner_id != syntax.NODE_ID_NONE && int(owner_id) < len(f.nodes) {
							if vd, is_vd := f.nodes[owner_id].(^ast.Variable_Declarator); is_vd && vd != nil && vd.init != nil {
								init_t := _extract_flow_target(c, file_id, vd.init)
								if _alias_init_matches_target_eq_or_prefix(target, init_t) && int(init_t.prop_len) < MAX_FLOW_PROP_CHAIN {
									if prop_atom, kok := _property_key_atom(c, file_id, ast.binding_property_key(par), par.computed); kok {
										chain = init_t.prop_chain
										chain[init_t.prop_len] = prop_atom
										chain_len = int(init_t.prop_len) + 1
										matched = true
									}
								}
							}
						}
					}
				}
			}
		case ^ast.Array_Pattern:
			// `const [tag] = e`
			if par != nil && int(par_id) < len(f.parents) {
				owner_id := f.parents[par_id]
				if owner_id != syntax.NODE_ID_NONE && int(owner_id) < len(f.nodes) {
					if vd, is_vd := f.nodes[owner_id].(^ast.Variable_Declarator); is_vd && vd != nil && vd.init != nil {
						init_t := _extract_flow_target(c, file_id, vd.init)
						if _alias_init_matches_target_eq_or_prefix(target, init_t) && int(init_t.prop_len) < MAX_FLOW_PROP_CHAIN {
							for raw_el, idx in par.elements {
								if el_pat, is_p := raw_el.(ast.Binding_Pattern); is_p && el_pat != nil && _binding_pattern_id(el_pat) == bi_id {
									idx_lit, _ := ct.make_number_literal(&c.store, f64(idx))
									if ld := ct.store_literal(&c.store, idx_lit); ld != nil {
										chain = init_t.prop_chain
										chain[init_t.prop_len] = intern_str(c, ld.raw_text)
										chain_len = int(init_t.prop_len) + 1
										matched = true
										break
									}
								}
							}
						}
					}
				}
			}
		}
	}
	if !matched {
		return {}, 0, false
	}
	// TypeScript aliased discriminant narrowing requires a `const` alias binding (never `let`/`var`)
	// and an unmutated base object in this file.
	if .Const_Variable not_in sym.flags {
		return {}, 0, false
	}
	if _flow_target_is_symbol(target) && _is_symbol_mutated_in_file(c, file_id, target.base_sym) {
		return {}, 0, false
	}
	return chain, chain_len, true
}

@(private = "file", require_results)
_lookup_sibling_destr_prop :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	f: ^binder.File_Bind_Result,
	sym_id: binder.Symbol_Id,
	pattern_node: syntax.Node_Id,
) -> (str.Atom, bool) {
	if sym_id == binder.SYMBOL_ID_NONE || pattern_node == syntax.NODE_ID_NONE {
		return str.ATOM_NONE, false
	}
	sym := binder.get_symbol(c.pb, sym_id)
	if sym == nil || sym.value_declaration.file != file_id {
		return str.ATOM_NONE, false
	}
	bi_id := sym.value_declaration.node
	if bi_id == syntax.NODE_ID_NONE || int(bi_id) >= len(f.parents) {
		return str.ATOM_NONE, false
	}
	par_id := f.parents[bi_id]
	if par_id == syntax.NODE_ID_NONE || int(par_id) >= len(f.nodes) {
		return str.ATOM_NONE, false
	}
	#partial switch par in f.nodes[par_id] {
	case ^ast.Binding_Property:
		if par != nil && int(par_id) < len(f.parents) && f.parents[par_id] == pattern_node {
			if .Const_Variable not_in sym.flags && _is_symbol_mutated_in_file(c, file_id, sym_id) {
				return str.ATOM_NONE, false
			}
			return _property_key_atom(c, file_id, ast.binding_property_key(par), par.computed)
		}
	case ^ast.Array_Pattern:
		if par != nil && par_id == pattern_node {
			if .Const_Variable not_in sym.flags && _is_symbol_mutated_in_file(c, file_id, sym_id) {
				return str.ATOM_NONE, false
			}
			for raw_el, idx in par.elements {
				if el_pat, ok := raw_el.(ast.Binding_Pattern); ok && el_pat != nil && _binding_pattern_id(el_pat) == bi_id {
					idx_lit, _ := ct.make_number_literal(&c.store, f64(idx))
					if ld := ct.store_literal(&c.store, idx_lit); ld != nil {
						return intern_str(c, ld.raw_text), true
					}
				}
			}
		}
	}
	return str.ATOM_NONE, false
}

@(private = "package", require_results)
_project_destructured_prop :: proc(
	c: ^Checker,
	union_t: ct.Type_Id,
	prop_atom: str.Atom,
) -> (ct.Type_Id, bool) {
	if prop, ok := get_property_of_type(c, union_t, prop_atom); ok {
		pt := prop.type_id
		if (.Optional in prop.flags) && c.opts.strict_null_checks {
			pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
		}
		return pt, true
	}
	return ct.TYPE_NONE, false
}

// =============================================================================
// Phase 4B: Evolving `any[]` Arrays (`const a = []; a.push(1); a.push("x");`)
// =============================================================================

// Return true iff `ident_node_id` is the direct receiver of an evolving array mutation
// (`arr.push(...)`, `arr.unshift(...)`, or `arr[i] = val`), where `arr` must stay `any[]`.
@(private = "package", require_results)
_is_evolving_array_mutation_target :: proc "contextless" (
	f: ^binder.File_Bind_Result,
	ident_node_id: syntax.Node_Id,
) -> bool {
	if f == nil || ident_node_id == syntax.NODE_ID_NONE || int(ident_node_id) >= len(f.parents) {
		return false
	}
	par_id := f.parents[ident_node_id]
	if par_id == syntax.NODE_ID_NONE || int(par_id) >= len(f.nodes) || int(par_id) >= len(f.parents) {
		return false
	}
	gp_id := f.parents[par_id]
	if gp_id == syntax.NODE_ID_NONE || int(gp_id) >= len(f.nodes) {
		return false
	}
	#partial switch par in f.nodes[par_id] {
	case ^ast.Static_Member_Expr:
		if par != nil && ast.expr_id(par.object) == ident_node_id {
			pname := par.property.name
			if pname == "push" || pname == "unshift" {
				if call, is_call := f.nodes[gp_id].(^ast.Call_Expr); is_call && call != nil {
					return ast.expr_id(call.callee) == par_id
				}
			}
		}
	case ^ast.Computed_Member_Expr:
		if par != nil && ast.expr_id(par.object) == ident_node_id {
			if assign, is_as := f.nodes[gp_id].(^ast.Assignment_Expr); is_as && assign != nil && assign.op == .Assign {
				if le, ok := _assign_target_to_expr(assign.left); ok {
					return ast.expr_id(le) == par_id
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
_evolving_array_init_elem_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	init: ast.Expr,
) -> ct.Type_Id {
	if init == nil {
		return ct.TYPE_NEVER
	}
	unwrapped := ast.expr_without_parens(init)
	if arr, is_arr := unwrapped.(^ast.Array_Expr); is_arr && arr != nil && len(arr.elements) == 0 {
		return ct.TYPE_NEVER
	}
	t := _eval_flow_expr_type(c, file_id, init)
	if elem, _, ok := get_array_element_type(c, t); ok {
		return elem
	}
	return ct.TYPE_ANY
}

@(private = "package", require_results)
_get_type_at_array_mutation :: proc(
	w: ^_Flow_Walk,
	fn: binder.Flow_Node,
) -> (res: Flow_Result, matched: bool) {
	c := w.c
	f := w.f
	if fn.node == syntax.NODE_ID_NONE || int(fn.node) >= len(f.nodes) {
		return {}, false
	}
	#partial switch n in f.nodes[fn.node] {
	case ^ast.Call_Expr:
		if n == nil {
			return {}, false
		}
		sm, is_sm := ast.expr_without_parens(n.callee).(^ast.Static_Member_Expr)
		if !is_sm || sm == nil {
			return {}, false
		}
		obj_target := _extract_flow_target(c, w.file_id, sm.object)
		if !obj_target.valid || !_flow_target_eq(w.target, obj_target) {
			return {}, false
		}
		ant := _get_type_at_flow_node(w, binder.flow_node_antecedent(fn))
		if w.bailed {
			return Flow_Result{type_id = ct.TYPE_ANY}, true
		}
		accum := ant.type_id
		if accum == ct.TYPE_SILENT_NEVER {
			accum = ct.TYPE_NEVER
		}
		for arg in n.arguments {
			arg_elem := ct.TYPE_NONE
			if a, is_spread := arg.(^ast.Spread_Element); is_spread {
				if a != nil {
					st := _eval_flow_expr_type(c, w.file_id, a.argument)
					if el, _, is_a := get_array_element_type(c, st); is_a {
						arg_elem = el
					} else if el2, is_it := get_iterable_element_type(c, st); is_it {
						arg_elem = el2
					}
				}
			} else if a, is_expr := ast.argument_as_expr(arg); is_expr {
				if a != nil {
					arg_elem = widen_fresh_type(c, _eval_flow_expr_type(c, w.file_id, a))
				}
			}
			if arg_elem == ct.TYPE_NONE || arg_elem == ct.TYPE_NEVER || arg_elem == ct.TYPE_SILENT_NEVER {
				continue
			}
			if accum == ct.TYPE_NEVER {
				accum = arg_elem
			} else if accum != arg_elem {
				accum, _ = ct.make_union2(&c.store, accum, arg_elem)
			}
		}
		return Flow_Result{type_id = accum, incomplete = ant.incomplete}, true

	case ^ast.Assignment_Expr:
		if n == nil || n.op != .Assign {
			return {}, false
		}
		cm, is_cm := n.left.(^ast.Computed_Member_Expr)
		if !is_cm || cm == nil {
			return {}, false
		}
		obj_target := _extract_flow_target(c, w.file_id, cm.object)
		if !obj_target.valid || !_flow_target_eq(w.target, obj_target) {
			return {}, false
		}
		ant := _get_type_at_flow_node(w, binder.flow_node_antecedent(fn))
		if w.bailed {
			return Flow_Result{type_id = ct.TYPE_ANY}, true
		}
		accum := ant.type_id
		if accum == ct.TYPE_SILENT_NEVER {
			accum = ct.TYPE_NEVER
		}
		rhs_t := widen_fresh_type(c, _eval_flow_expr_type(c, w.file_id, n.right))
		if rhs_t != ct.TYPE_NONE && rhs_t != ct.TYPE_NEVER && rhs_t != ct.TYPE_SILENT_NEVER {
			if accum == ct.TYPE_NEVER {
				accum = rhs_t
			} else if accum != rhs_t {
				accum, _ = ct.make_union2(&c.store, accum, rhs_t)
			}
		}
		return Flow_Result{type_id = accum, incomplete = ant.incomplete}, true
	}
	return {}, false
}

// =============================================================================
// Phase 4B: TS 5.5 Inferred Type Predicates
// =============================================================================

// Infer a sound TS 5.5 `param is T` type predicate for an unannotated function/arrow returning
// a single boolean narrowing expression (e.g. `x => typeof x === "string"`, `x => x !== null`).
@(private = "package", require_results)
infer_type_predicate_from_expr :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	params: []ct.Param_Info,
	body_expr: ast.Expr,
	body_block: ^ast.Function_Body,
	actual_ret: ct.Type_Id,
) -> ct.Type_Predicate_Info {
	if c == nil || c.pb == nil || len(params) == 0 {
		return {}
	}
	// Only infer predicates for functions returning a boolean value (not e.g. `x => x`).
	if (ct.store_flags(&c.store, actual_ret) & ct.TYPE_FLAGS_BOOLEAN_LIKE) == {} {
		return {}
	}

	ret_expr: ast.Expr
	if body_expr != nil {
		ret_expr = body_expr
	} else if body_block != nil && len(body_block.statements) == 1 {
		if rs, is_rs := body_block.statements[0].(^ast.Return_Stmt); is_rs && rs != nil && rs.argument != nil {
			ret_expr = rs.argument
		}
	}
	if ret_expr == nil {
		return {}
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil {
		return {}
	}

	for p, idx in params {
		if p.is_rest || p.symbol == binder.SYMBOL_ID_NONE || p.name == str.ATOM_NONE {
			continue
		}
		param_t := p.type_id
		if param_t == ct.TYPE_NONE || param_t == ct.TYPE_ERROR || param_t == ct.TYPE_NEVER {
			continue
		}
		canon_sym := binder.get_canonical_symbol(c.pb, p.symbol)

		w := _Flow_Walk{
			c             = c,
			file_id       = file_id,
			f             = f,
			target        = Flow_Target{base_sym = canon_sym, valid = true},
			declared_type = param_t,
			initial_type  = param_t,
		}
		narrowed_true := _narrow_type(&w, param_t, ret_expr, true)
		if narrowed_true == ct.TYPE_NONE || narrowed_true == ct.TYPE_NEVER ||
			narrowed_true == ct.TYPE_SILENT_NEVER || narrowed_true == ct.TYPE_ERROR ||
			narrowed_true == param_t {
			continue
		}
		narrowed_true = ct.get_regular_type(&c.store, narrowed_true)
		if narrowed_true == param_t {
			continue
		}

		// Must be strictly narrower than the parameter's declared type.
		if is_type_assignable_to(c, param_t, narrowed_true) {
			continue
		}

		// Check parameter mutation AFTER narrowing succeeds so plain non-narrowing arrows
		// (e.g. `score => score < 0`) never trigger `_compute_file_mutated_symbols`.
		if _is_symbol_mutated_in_file(c, file_id, canon_sym) {
			continue
		}

		if param_t == ct.TYPE_UNKNOWN || param_t == ct.TYPE_ANY {
			if narrowed_true == ct.TYPE_UNKNOWN || narrowed_true == ct.TYPE_ANY {
				continue
			}
			if !_expr_is_pure_type_guard(ret_expr) {
				continue
			}
		} else {
			if !is_type_assignable_to(c, narrowed_true, param_t) {
				continue
			}
			// TS 5.5 soundness: false branch must not overlap the narrowed true type
			// (rejects e.g. `x => x !== null && x.length > 0` on `string | null` where `""` returns false!).
			narrowed_false := _narrow_type(&w, param_t, ret_expr, false)
			if narrowed_false != ct.TYPE_NEVER && narrowed_false != ct.TYPE_SILENT_NEVER &&
				is_type_assignable_to(c, narrowed_true, narrowed_false) {
				continue
			}
		}

		return ct.Type_Predicate_Info{
			param_index = i32(idx),
			param_name  = p.name,
			type_id     = narrowed_true,
			kind        = .Identifier,
		}
	}
	return {}
}

@(private = "file", require_results)
_expr_is_pure_type_guard :: proc(expr: ast.Expr) -> bool {
	if expr == nil {
		return false
	}
	#partial switch e in ast.expr_without_parens(expr) {
	case ^ast.Unary_Expr:
		return e != nil && e.op == .Logical_Not && _expr_is_pure_type_guard(e.argument)
	case ^ast.Logical_Expr:
		return e != nil && (e.op == .And || e.op == .Or) &&
			_expr_is_pure_type_guard(e.left) && _expr_is_pure_type_guard(e.right)
	case ^ast.Binary_Expr:
		if e == nil {
			return false
		}
		#partial switch e.op {
		case .Equality, .Inequality, .Strict_Equality, .Strict_Inequality, .Instanceof, .In:
			return true
		}
	case ^ast.Private_In_Expr:
		return e != nil
	case ^ast.Call_Expr:
		return e != nil
	}
	return false
}

@(private = "file", require_results)
_binding_pattern_id :: proc "contextless" (pat: ast.Binding_Pattern) -> syntax.Node_Id {
	switch p in pat {
	case ^ast.Invalid_Binding:
		return p.id if p != nil else syntax.NODE_ID_NONE
	case ^ast.Binding_Ident:
		return p.id if p != nil else syntax.NODE_ID_NONE
	case ^ast.Object_Pattern:
		return p.id if p != nil else syntax.NODE_ID_NONE
	case ^ast.Array_Pattern:
		return p.id if p != nil else syntax.NODE_ID_NONE
	case ^ast.Assignment_Pattern:
		return p.id if p != nil else syntax.NODE_ID_NONE
	}
	return syntax.NODE_ID_NONE
}
