#+vet explicit-allocators
// Control-flow type narrowing (conditions, typeof, equality, discriminants, in, instanceof, predicates, switch, facts).
package checker

import "core:math"
import "mimir:ast"
import "mimir:str"
import "mimir:syntax"
import binder "mimir_check:binder"
import ct "mimir_check:types"

// Bitset of runtime JS facts used for typeof, nullish, and truthiness narrowing.
@(private = "file")
_Type_Fact :: enum u32 {
	Typeof_EQ_String,
	Typeof_EQ_Number,
	Typeof_EQ_BigInt,
	Typeof_EQ_Boolean,
	Typeof_EQ_Symbol,
	Typeof_EQ_Object,
	Typeof_EQ_Function,
	Typeof_EQ_Host_Object,
	Typeof_NE_String,
	Typeof_NE_Number,
	Typeof_NE_BigInt,
	Typeof_NE_Boolean,
	Typeof_NE_Symbol,
	Typeof_NE_Object,
	Typeof_NE_Function,
	Typeof_NE_Host_Object,
	EQ_Undefined,
	EQ_Null,
	EQ_Undefined_Or_Null,
	NE_Undefined,
	NE_Null,
	NE_Undefined_Or_Null,
	Truthy,
	Falsy,
}

@(private = "file")
_Type_Facts :: bit_set[_Type_Fact; u32]

@(private = "file")
_FACTS_ALL :: _Type_Facts{
	.Typeof_EQ_String, .Typeof_EQ_Number, .Typeof_EQ_BigInt, .Typeof_EQ_Boolean,
	.Typeof_EQ_Symbol, .Typeof_EQ_Object, .Typeof_EQ_Function, .Typeof_EQ_Host_Object,
	.Typeof_NE_String, .Typeof_NE_Number, .Typeof_NE_BigInt, .Typeof_NE_Boolean,
	.Typeof_NE_Symbol, .Typeof_NE_Object, .Typeof_NE_Function, .Typeof_NE_Host_Object,
	.EQ_Undefined, .EQ_Null, .EQ_Undefined_Or_Null,
	.NE_Undefined, .NE_Null, .NE_Undefined_Or_Null,
	.Truthy, .Falsy,
}

@(private = "file")
_FACTS_ALL_TYPEOF_NE :: _Type_Facts{
	.Typeof_NE_String, .Typeof_NE_Number, .Typeof_NE_BigInt, .Typeof_NE_Boolean,
	.Typeof_NE_Symbol, .Typeof_NE_Object, .Typeof_NE_Function, .Typeof_NE_Host_Object,
}

@(private = "file")
_FACTS_NON_NULLISH :: _Type_Facts{.NE_Undefined, .NE_Null, .NE_Undefined_Or_Null}

@(private = "file")
_FACTS_NULLISH_LOOSE :: _Type_Facts{.EQ_Undefined, .EQ_Null, .EQ_Undefined_Or_Null, .Falsy}

// =============================================================================
// Assertion & Never-Returning Calls (Flow_Flag.Call)
// =============================================================================

@(private = "package", require_results)
_get_type_at_flow_call :: proc(
	w: ^_Flow_Walk,
	fn: binder.Flow_Node,
) -> (res: Flow_Result, matched: bool) {
	c := w.c
	f := w.f
	if fn.node == syntax.NODE_ID_NONE || int(fn.node) >= len(f.nodes) {
		return {}, false
	}
	call, is_call := f.nodes[fn.node].(^ast.Call_Expr)
	if !is_call || call == nil {
		return {}, false
	}

	sig, has_sig := _get_call_effects_signature(c, w.file_id, call, is_flow_call = true)
	if !has_sig {
		return {}, false
	}

	// 1. Assertion predicates (`asserts x is T`, `asserts x`, `asserts this is T`).
	// TS2775: Assertions require the call target variable to have an explicit type annotation
	// (function declarations and explicitly typed variables/params qualify; unannotated `const f = (...) => ...` does not).
	if sig.predicate.kind == .Asserts_Identifier || sig.predicate.kind == .Asserts_This {
		if !_assertion_call_target_has_explicit_type(c, w.file_id, call.callee) {
			return {}, false
		}
		ant_res := _get_type_at_flow_node(w, binder.flow_node_antecedent(fn))
		if w.bailed || ant_res.type_id == ct.TYPE_NEVER || ant_res.type_id == ct.TYPE_SILENT_NEVER {
			return ant_res, true
		}
		narrowed := ant_res.type_id
		if sig.predicate.type_id != ct.TYPE_NONE {
			narrowed = _narrow_by_type_predicate(w, ant_res.type_id, sig.predicate, call, true)
		} else if sig.predicate.kind == .Asserts_Identifier {
			pidx := int(sig.predicate.param_index)
			if pidx >= 0 && pidx < len(call.arguments) {
				if arg_expr, ok := ast.argument_as_expr(call.arguments[pidx]); ok && arg_expr != nil {
					if _is_always_false_expr(arg_expr) {
						return Flow_Result{type_id = ct.TYPE_SILENT_NEVER}, true
					}
					narrowed = _narrow_type(w, ant_res.type_id, arg_expr, true)
				}
			}
		}
		return Flow_Result{type_id = narrowed, incomplete = ant_res.incomplete}, true
	}

	// 2. `never`-returning function call (e.g. `function fail(): never`) -> flow after call is unreachable!
	if .Never in ct.store_flags(&c.store, sig.return_type) {
		return Flow_Result{type_id = ct.TYPE_SILENT_NEVER}, true
	}

	return {}, false
}

// TS2775: Assertion call targets bound via `const`/`let`/`var` must carry an explicit type annotation.
@(private = "file", require_results)
_assertion_call_target_has_explicit_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	callee_expr: ast.Expr,
) -> bool {
	callee := ast.expr_without_parens(callee_expr)
	id, is_id := callee.(^ast.Ident_Ref)
	if !is_id || id == nil {
		return true
	}
	atom, in_pb := lookup_pb_atom(c, id.name)
	if !in_pb {
		return true
	}
	sym_id := binder.resolve_name(c.pb, file_id, id.id, atom, binder.SYMBOL_VALUE_MASK | {.Alias})
	if sym_id == binder.SYMBOL_ID_NONE {
		return true
	}
	if resolved, ok := _resolve_alias(c, sym_id); ok {
		sym_id = resolved
	}
	sym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, sym_id))
	if sym == nil || sym.value_declaration == binder.NODE_REF_NONE {
		return true
	}
	df := binder.get_file(c.pb, sym.value_declaration.file)
	if df == nil || int(sym.value_declaration.node) >= len(df.nodes) {
		return true
	}
	#partial switch n in df.nodes[sym.value_declaration.node] {
	case ^ast.Variable_Declarator:
		return n == nil || n.type_annotation != nil
	case ^ast.Binding_Ident:
		if int(sym.value_declaration.node) < len(df.parents) {
			par_id := df.parents[sym.value_declaration.node]
			if par_id != syntax.NODE_ID_NONE && int(par_id) < len(df.nodes) {
				if vd, is_vd := df.nodes[par_id].(^ast.Variable_Declarator); is_vd && vd != nil {
					return vd.type_annotation != nil
				}
			}
		}
	}
	return true
}

// =============================================================================
// Condition Narrowing (True_Condition / False_Condition)
// =============================================================================

@(private = "package", require_results)
_get_type_at_flow_condition :: proc(
	w: ^_Flow_Walk,
	fn: binder.Flow_Node,
) -> Flow_Result {
	ant_res := _get_type_at_flow_node(w, binder.flow_node_antecedent(fn))
	if w.bailed || ant_res.type_id == ct.TYPE_NEVER || ant_res.type_id == ct.TYPE_SILENT_NEVER {
		return ant_res
	}
	if fn.node == syntax.NODE_ID_NONE || int(fn.node) >= len(w.f.nodes) {
		return ant_res
	}
	expr, is_expr := _ast_node_to_expr(w.f.nodes[fn.node])
	if !is_expr || expr == nil {
		return ant_res
	}
	assume_true := .True_Condition in fn.flags
	narrowed := _narrow_type(w, ant_res.type_id, expr, assume_true)
	if narrowed == ct.TYPE_NEVER && ant_res.incomplete {
		narrowed = ct.TYPE_SILENT_NEVER
	}
	return Flow_Result{type_id = narrowed, incomplete = ant_res.incomplete}
}

@(private = "package", require_results)
_narrow_type :: proc(
	w: ^_Flow_Walk,
	t: ct.Type_Id,
	expr: ast.Expr,
	assume_true: bool,
) -> ct.Type_Id {
	if expr == nil || t == ct.TYPE_NEVER || t == ct.TYPE_SILENT_NEVER || t == ct.TYPE_ERROR {
		return t
	}

	// Nullish coalescing LHS (`x ?? fallback`, `x ??= fallback`) narrows by optionality (null/undefined), not truthiness!
	if _is_nullish_coalesce_lhs(w.f, expr) {
		return _narrow_by_optionality(w, t, expr, assume_true)
	}

	#partial switch e in expr {
	case ^ast.Paren_Expr:
		if e != nil {
			return _narrow_type(w, t, e.expression, assume_true)
		}
	case ^ast.Ts_Non_Null_Expr:
		if e != nil {
			return _narrow_type(w, t, e.expression, assume_true)
		}
	case ^ast.Ts_Satisfies_Expr:
		if e != nil {
			return _narrow_type(w, t, e.expression, assume_true)
		}
	case ^ast.Chain_Expr:
		if e != nil {
			return _narrow_by_chain_elem(w, t, e.expression, assume_true)
		}
	case ^ast.Sequence_Expr:
		if e != nil && len(e.expressions) > 0 {
			return _narrow_type(w, t, e.expressions[len(e.expressions) - 1], assume_true)
		}
	case ^ast.Unary_Expr:
		if e != nil && e.op == .Logical_Not {
			return _narrow_type(w, t, e.argument, !assume_true)
		}
	case ^ast.Logical_Expr:
		if e != nil {
			return _narrow_by_logical(w, t, e, assume_true)
		}
	case ^ast.Binary_Expr:
		if e != nil {
			return _narrow_by_binary(w, t, e, assume_true)
		}
	case ^ast.Private_In_Expr:
		if e != nil {
			return _narrow_by_private_in(w, t, e, assume_true)
		}
	case ^ast.Call_Expr:
		if e != nil {
			return _narrow_by_call(w, t, e, assume_true)
		}
	case ^ast.Assignment_Expr:
		if e != nil && (e.op == .Assign || syntax.assignment_op_is_logical(e.op)) {
			if left_expr, ok := _assign_target_to_expr(e.left); ok {
				t1 := _narrow_type(w, t, e.right, assume_true)
				return _narrow_by_truthiness(w, t1, left_expr, assume_true)
			}
		}
	case ^ast.Ident_Ref, ^ast.This_Expr, ^ast.Super_Expr, ^ast.Import_Meta, ^ast.New_Target,
	     ^ast.Static_Member_Expr, ^ast.Computed_Member_Expr, ^ast.Private_Field_Expr:
		return _narrow_by_truthiness(w, t, expr, assume_true)
	}
	return t
}

@(private = "file", require_results)
_narrow_by_chain_elem :: proc(
	w: ^_Flow_Walk,
	t: ct.Type_Id,
	elem: ast.Chain_Elem,
	assume_true: bool,
) -> ct.Type_Id {
	switch el in elem {
	case ^ast.Static_Member_Expr:
		return _narrow_by_truthiness(w, t, el, assume_true)
	case ^ast.Computed_Member_Expr:
		return _narrow_by_truthiness(w, t, el, assume_true)
	case ^ast.Private_Field_Expr:
		return _narrow_by_truthiness(w, t, el, assume_true)
	case ^ast.Call_Expr:
		return _narrow_by_call(w, t, el, assume_true)
	case ^ast.Ts_Non_Null_Expr:
		return _narrow_type(w, t, el, assume_true)
	}
	return t
}

@(private = "file", require_results)
_narrow_by_logical :: proc(
	w: ^_Flow_Walk,
	t: ct.Type_Id,
	e: ^ast.Logical_Expr,
	assume_true: bool,
) -> ct.Type_Id {
	switch e.op {
	case .And:
		if assume_true {
			t1 := _narrow_type(w, t, e.left, true)
			return _narrow_type(w, t1, e.right, true)
		}
		// !(a && b) => (!a) || (a && !b)
		t_left_false := _narrow_type(w, t, e.left, false)
		t_left_true := _narrow_type(w, t, e.left, true)
		t_right_false := _narrow_type(w, t_left_true, e.right, false)
		res, _ := ct.make_union2(&w.c.store, t_left_false, t_right_false)
		return res

	case .Or:
		if assume_true {
			// (a || b) => a || (!a && b)
			t_left_true := _narrow_type(w, t, e.left, true)
			t_left_false := _narrow_type(w, t, e.left, false)
			t_right_true := _narrow_type(w, t_left_false, e.right, true)
			res, _ := ct.make_union2(&w.c.store, t_left_true, t_right_true)
			return res
		}
		t1 := _narrow_type(w, t, e.left, false)
		return _narrow_type(w, t1, e.right, false)

	case .Coalesce:
		if assume_true {
			t_present := _narrow_by_optionality(w, t, e.left, true)
			t_absent := _narrow_by_optionality(w, t, e.left, false)
			t_right := _narrow_type(w, t_absent, e.right, true)
			res, _ := ct.make_union2(&w.c.store, t_present, t_right)
			return res
		}
		t_absent := _narrow_by_optionality(w, t, e.left, false)
		return _narrow_type(w, t_absent, e.right, false)
	}
	return t
}

@(private = "file", require_results)
_declared_type_is_union :: proc "contextless" (c: ^Checker, declared_t: ct.Type_Id) -> bool {
	dk := ct.store_kind(&c.store, declared_t)
	if dk == .Union {
		return true
	}
	if dk == .Substitution {
		if sub := ct.store_substitution(&c.store, declared_t); sub != nil {
			return ct.store_kind(&c.store, sub.base_type) == .Union
		}
	}
	return false
}

@(private = "file", require_results)
_narrow_by_optionality :: proc(
	w: ^_Flow_Walk,
	t: ct.Type_Id,
	expr: ast.Expr,
	assume_present: bool,
) -> ct.Type_Id {
	c := w.c
	if !c.opts.strict_null_checks {
		return t
	}
	facts := _Type_Facts{.NE_Undefined_Or_Null} if assume_present else _Type_Facts{.EQ_Undefined_Or_Null}
	cur_t := t
	if assume_present && _optional_chain_contains_target(c, w.file_id, expr, w.target) {
		cur_t = _get_adjusted_type_with_facts(c, cur_t, {.NE_Undefined_Or_Null})
	}
	et := _extract_flow_target_for_walk(w, expr)
	if !et.valid {
		return cur_t
	}
	if _flow_target_eq(w.target, et) {
		return _get_adjusted_type_with_facts(c, cur_t, facts)
	}
	if disc_len, ok := _discriminant_prop_slice(w.target, et); ok {
		return _narrow_by_discriminant_facts(c, cur_t, et.prop_chain[w.target.prop_len:disc_len], facts, _declared_type_is_union(c, w.declared_type))
	}
	return cur_t
}

@(private = "file", require_results)
_narrow_by_truthiness :: proc(
	w: ^_Flow_Walk,
	t: ct.Type_Id,
	expr: ast.Expr,
	assume_true: bool,
) -> ct.Type_Id {
	c := w.c
	facts := _Type_Facts{.Truthy} if assume_true else _Type_Facts{.Falsy}

	// Check optional chain root narrowing (e.g. `if (obj?.prop)` narrows `obj` to non-nullish).
	cur_t := t
	if c.opts.strict_null_checks && assume_true && _optional_chain_contains_target(c, w.file_id, expr, w.target, _node_parent_is_chain_expr(w.f, ast.expr_id(expr))) {
		cur_t = _get_adjusted_type_with_facts(c, cur_t, {.NE_Undefined_Or_Null})
	}

	et := _extract_flow_target_for_walk(w, expr)
	if !et.valid {
		return cur_t
	}
	if _flow_target_eq(w.target, et) {
		return _get_adjusted_type_with_facts(c, cur_t, facts)
	}

	// Discriminant truthiness (e.g. `if (r.ok)` on `{ ok: true, v: number } | { ok: false, e: string }`).
	if disc_len, ok := _discriminant_prop_slice(w.target, et); ok {
		return _narrow_by_discriminant_facts(c, cur_t, et.prop_chain[w.target.prop_len:disc_len], facts, _declared_type_is_union(c, w.declared_type))
	}

	// Check const alias to a condition expression up to MAX_CONST_ALIAS_DEPTH (2) levels
	// (e.g. `const isStr = typeof x === "string"; const ok = isStr && x.length > 0; if (ok)` / `if (!isStr)`).
	if w.alias_depth < MAX_CONST_ALIAS_DEPTH {
		if ir, is_ir := ast.expr_without_parens(expr).(^ast.Ident_Ref); is_ir && ir != nil {
			if vd, init_expr, has_init := _const_var_initializer(c, w.file_id, ir); has_init {
				if ast.expr_id(init_expr) != ir.id && _is_const_alias_valid_at_flow(w, vd) {
					w.alias_depth += 1
					narrowed := _narrow_type(w, cur_t, init_expr, assume_true)
					w.alias_depth -= 1
					return narrowed
				}
			}
		}
	}

	return cur_t
}

// =============================================================================
// Binary Operator Narrowing (`typeof`, `===`/`!==`/`==`/`!=`, `in`, `instanceof`)
// =============================================================================

@(private = "file", require_results)
_narrow_by_binary :: proc(
	w: ^_Flow_Walk,
	t: ct.Type_Id,
	e: ^ast.Binary_Expr,
	assume_true: bool,
) -> ct.Type_Id {
	c := w.c
	#partial switch e.op {
	case .Equality, .Inequality, .Strict_Equality, .Strict_Inequality:
		left := _unwrap_reference_candidate(e.left)
		right := _unwrap_reference_candidate(e.right)

		// 1. `typeof x === "string"` or `"string" === typeof x`
		if u, is_u := left.(^ast.Unary_Expr); is_u && u != nil && u.op == .Typeof {
			if lit_str, ok := _extract_string_literal_text(right); ok {
				return _narrow_by_typeof(w, t, u.argument, e.op, lit_str, assume_true)
			}
		}
		if u, is_u := right.(^ast.Unary_Expr); is_u && u != nil && u.op == .Typeof {
			if lit_str, ok := _extract_string_literal_text(left); ok {
				return _narrow_by_typeof(w, t, u.argument, e.op, lit_str, assume_true)
			}
		}

		// 2. Direct target equality: `x === val` or `val === x`
		left_target := _extract_flow_target_for_walk(w, left)
		if left_target.valid && _flow_target_eq(w.target, left_target) {
			val_t := _eval_flow_expr_type(c, w.file_id, right)
			return _narrow_type_by_equality_type(c, t, e.op, val_t, assume_true)
		}
		right_target := _extract_flow_target_for_walk(w, right)
		if right_target.valid && _flow_target_eq(w.target, right_target) {
			val_t := _eval_flow_expr_type(c, w.file_id, left)
			return _narrow_type_by_equality_type(c, t, e.op, val_t, assume_true)
		}

		// 2b. Optional-chain containment (`a?.b === "x"`, `a?.b === nonNullish`, or `a?.b !== undefined` narrows `a` non-nullish).
		cur_t := t
		if c.opts.strict_null_checks {
			if _optional_chain_contains_target(c, w.file_id, e.left, w.target) {
				val_t := _eval_flow_expr_type(c, w.file_id, right)
				if _optional_chain_eq_excludes_undefined(c, e.op, val_t, assume_true) {
					cur_t = _get_adjusted_type_with_facts(c, cur_t, {.NE_Undefined_Or_Null})
				}
			} else if _optional_chain_contains_target(c, w.file_id, e.right, w.target) {
				val_t := _eval_flow_expr_type(c, w.file_id, left)
				if _optional_chain_eq_excludes_undefined(c, e.op, val_t, assume_true) {
					cur_t = _get_adjusted_type_with_facts(c, cur_t, {.NE_Undefined_Or_Null})
				}
			}
		}

		// 3. Discriminated union equality: `action.kind === "add"` or `"add" === action.kind`
		if left_target.valid {
			if disc_len, ok := _discriminant_prop_slice(w.target, left_target); ok {
				val_t := _eval_flow_expr_type(c, w.file_id, right)
				return _narrow_by_discriminant_equality(c, cur_t, left_target.prop_chain[w.target.prop_len:disc_len], e.op, val_t, assume_true, _declared_type_is_union(c, w.declared_type))
			}
		}
		if right_target.valid {
			if disc_len, ok := _discriminant_prop_slice(w.target, right_target); ok {
				val_t := _eval_flow_expr_type(c, w.file_id, left)
				return _narrow_by_discriminant_equality(c, cur_t, right_target.prop_chain[w.target.prop_len:disc_len], e.op, val_t, assume_true, _declared_type_is_union(c, w.declared_type))
			}
		}

		// 4. Boolean comparison: `isFoo(x) === true`, `(typeof x === "string") === false`
		if bl, is_b := right.(^ast.Boolean_Literal); is_b && bl != nil {
			eff_eq := e.op == .Equality || e.op == .Strict_Equality
			eff_true := (assume_true == eff_eq) == bl.value
			return _narrow_type(w, cur_t, left, eff_true)
		}
		if bl, is_b := left.(^ast.Boolean_Literal); is_b && bl != nil {
			eff_eq := e.op == .Equality || e.op == .Strict_Equality
			eff_true := (assume_true == eff_eq) == bl.value
			return _narrow_type(w, cur_t, right, eff_true)
		}
		return cur_t

	case .In:
		return _narrow_by_in(w, t, e, assume_true)

	case .Instanceof:
		return _narrow_by_instanceof(w, t, e, assume_true)
	}
	return t
}

// =============================================================================
// `typeof` Narrowing
// =============================================================================

@(private = "file", require_results)
_narrow_by_typeof :: proc(
	w: ^_Flow_Walk,
	t: ct.Type_Id,
	operand: ast.Expr,
	op: syntax.Binary_Op,
	type_name: string,
	assume_true_in: bool,
) -> ct.Type_Id {
	assume_true := assume_true_in
	if op == .Inequality || op == .Strict_Inequality {
		assume_true = !assume_true
	}
	c := w.c
	cand := _unwrap_reference_candidate(operand)
	cur_t := t
	if c.opts.strict_null_checks && ((assume_true && type_name != "undefined") || (!assume_true && type_name == "undefined")) {
		if _optional_chain_contains_target(c, w.file_id, operand, w.target) {
			cur_t = _get_adjusted_type_with_facts(c, cur_t, {.NE_Undefined_Or_Null})
		}
	}
	et := _extract_flow_target_for_walk(w, cand)
	if !et.valid {
		return cur_t
	}
	if _flow_target_eq(w.target, et) {
		return _narrow_type_by_typeof_name(c, cur_t, type_name, assume_true)
	}
	if disc_len, ok := _discriminant_prop_slice(w.target, et); ok {
		return _narrow_by_discriminant_typeof(c, cur_t, et.prop_chain[w.target.prop_len:disc_len], type_name, assume_true, _declared_type_is_union(c, w.declared_type))
	}
	return cur_t
}

@(private = "file", require_results)
_typeof_ne_fact :: proc "contextless" (type_name: string) -> _Type_Facts {
	switch type_name {
	case "string":
		return {.Typeof_NE_String}
	case "number":
		return {.Typeof_NE_Number}
	case "bigint":
		return {.Typeof_NE_BigInt}
	case "boolean":
		return {.Typeof_NE_Boolean}
	case "symbol":
		return {.Typeof_NE_Symbol}
	case "undefined":
		return {.NE_Undefined}
	case "object":
		return {.Typeof_NE_Object}
	case "function":
		return {.Typeof_NE_Function}
	}
	return {.Typeof_NE_Host_Object}
}

@(private = "file", require_results)
_narrow_type_by_typeof_name :: proc(
	c: ^Checker,
	t: ct.Type_Id,
	type_name: string,
	assume_true: bool,
) -> ct.Type_Id {
	if !assume_true {
		return _get_adjusted_type_with_facts(c, t, _typeof_ne_fact(type_name))
	}
	switch type_name {
	case "string":
		return _narrow_by_type_facts_and_implied(c, t, ct.TYPE_STRING, {.Typeof_EQ_String})
	case "number":
		return _narrow_by_type_facts_and_implied(c, t, ct.TYPE_NUMBER, {.Typeof_EQ_Number})
	case "bigint":
		return _narrow_by_type_facts_and_implied(c, t, ct.TYPE_BIGINT, {.Typeof_EQ_BigInt})
	case "boolean":
		return _narrow_by_type_facts_and_implied(c, t, ct.TYPE_BOOLEAN, {.Typeof_EQ_Boolean})
	case "symbol":
		return _narrow_by_type_facts_and_implied(c, t, ct.TYPE_ES_SYMBOL, {.Typeof_EQ_Symbol})
	case "undefined":
		return _narrow_by_type_facts_and_implied(c, t, ct.TYPE_UNDEFINED, {.EQ_Undefined})
	case "object":
		if .Any in ct.store_flags(&c.store, t) {
			return t
		}
		obj_part := _narrow_by_type_facts_and_implied(c, t, ct.TYPE_NON_PRIMITIVE_OBJECT, {.Typeof_EQ_Object})
		if !c.opts.strict_null_checks {
			return obj_part
		}
		null_part := _narrow_by_type_facts_and_implied(c, t, ct.TYPE_NULL, {.EQ_Null})
		res, _ := ct.make_union2(&c.store, obj_part, null_part)
		return res
	case "function":
		if .Any in ct.store_flags(&c.store, t) {
			return t
		}
		fn_t := _get_global_function_type(c)
		return _narrow_by_type_facts_and_implied(c, t, fn_t, {.Typeof_EQ_Function})
	}
	return _narrow_by_type_facts_and_implied(c, t, ct.TYPE_NON_PRIMITIVE_OBJECT, {.Typeof_EQ_Host_Object})
}

@(private = "file", require_results)
_get_global_function_type :: proc(c: ^Checker) -> ct.Type_Id {
	_ensure_globals_cached(c)
	if c.global_function_sym != binder.SYMBOL_ID_NONE {
		return get_declared_type_of_symbol(c, c.global_function_sym)
	}
	return ct.TYPE_NON_PRIMITIVE_OBJECT
}

@(private = "file", require_results)
_narrow_by_type_facts_and_implied :: proc(
	c: ^Checker,
	t, implied_t: ct.Type_Id,
	facts: _Type_Facts,
) -> ct.Type_Id {
	if ct.store_kind(&c.store, t) == .Union {
		u := ct.store_union(&c.store, t)
		if u == nil || len(u.types) == 0 {
			return ct.TYPE_NEVER
		}
		snap_stack: [16]ct.Type_Id
		map_stack: [16]ct.Type_Id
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
		map_len := 0
		map_heap: [dynamic]ct.Type_Id
		use_map_heap := len(snap) > len(map_stack)
		if use_map_heap {
			map_heap, _ = make([dynamic]ct.Type_Id, 0, len(snap), c.heap_alloc)
		}
		defer if use_map_heap {
			delete(map_heap)
		}
		for m in snap {
			nm := _narrow_single_by_type_facts_and_implied(c, m, implied_t, facts)
			if nm != ct.TYPE_NEVER {
				if use_map_heap {
					_, _ = append(&map_heap, nm)
				} else {
					map_stack[map_len] = nm
					map_len += 1
				}
			}
		}
		res, _ := ct.make_union(&c.store, map_heap[:] if use_map_heap else map_stack[:map_len])
		return res
	}
	return _narrow_single_by_type_facts_and_implied(c, t, implied_t, facts)
}

@(private = "file", require_results)
_narrow_single_by_type_facts_and_implied :: proc(
	c: ^Checker,
	m, implied_t: ct.Type_Id,
	facts: _Type_Facts,
) -> ct.Type_Id {
	mf := ct.store_flags(&c.store, m)
	if .Never in mf {
		return ct.TYPE_NEVER
	}
	if .Any in mf || .Unknown in mf {
		return implied_t
	}
	// Special case: `typeof null === "object"`: `null` has Typeof_EQ_Object, NOT Non_Primitive;
	// handle `null` exclusively under `implied_t == TYPE_NULL` so we don't produce `null & object -> never`.
	if m == ct.TYPE_NULL {
		if implied_t == ct.TYPE_NULL {
			return ct.TYPE_NULL
		}
		return ct.TYPE_NEVER
	}
	// Deferred conditional / indexed-access type: narrow its base constraint and intersect back with `m`
	// (e.g. `typeof x === 'object'` on `T extends ... ? MyObj | string : MyObj` -> `m & MyObj`).
	mk := ct.store_kind(&c.store, m)
	if mk == .Conditional || mk == .Indexed_Access {
		bc := get_base_constraint_type(c, m)
		if bc != ct.TYPE_NONE && bc != m && bc != ct.TYPE_UNKNOWN && bc != ct.TYPE_ANY && bc != ct.TYPE_ERROR {
			nb := _narrow_by_type_facts_and_implied(c, bc, implied_t, facts)
			if nb == ct.TYPE_NEVER {
				return ct.TYPE_NEVER
			}
			if nb != bc {
				inter, _ := ct.make_intersection2(&c.store, m, nb)
				return inter
			}
			return m
		}
	}
	// Generic type parameter / substitution: narrow its base constraint (e.g. `typeof d === 'function'`
	// on `D extends Decoder<T> | ((v: any) => T)` -> `Substitution(D, (v: any) => T)`).
	if mk == .Type_Parameter || mk == .Substitution {
		base_tp := m
		if mk == .Substitution {
			if sub := ct.store_substitution(&c.store, m); sub != nil {
				if sub.is_no_infer {
					return _narrow_by_type_facts_and_implied(c, sub.base_type, implied_t, facts)
				}
				base_tp = sub.base_type
			}
		}
		bc := get_base_constraint_type(c, m)
		if bc != ct.TYPE_NONE && bc != m && bc != ct.TYPE_UNKNOWN && bc != ct.TYPE_ANY && bc != ct.TYPE_ERROR {
			nb := _narrow_by_type_facts_and_implied(c, bc, implied_t, facts)
			if nb == ct.TYPE_NEVER {
				return ct.TYPE_NEVER
			}
			if nb != bc {
				sub_t, _ := ct.make_substitution_type(&c.store, base_tp, nb, false)
				return sub_t
			}
			return m
		}
	}
	// If constituent is already a subtype of `implied_t` (e.g. `"hello" <: string`, `{ a: 1 } <: object`, `() => void <: Function`).
	// Note: `{}` is a SUPERTYPE of `object` (since `{}` allows primitives), so `typeof x === "object"` on `{}` must narrow to `object`!
	if !(implied_t == ct.TYPE_NON_PRIMITIVE_OBJECT && _is_empty_anonymous_object(c, m)) &&
		is_type_related_to(c, m, implied_t, .Strict_Subtype) {
		if _has_type_facts(c, m, facts) {
			return m
		}
		return ct.TYPE_NEVER
	}
	// For callable object types vs `Function`, check call/construct signatures directly when `noLib` or structural fn!
	if facts == {.Typeof_EQ_Function} && _is_function_object_type(c, m) {
		return m
	}
	// If `implied_t` is a subtype of `m` (e.g. `m` is `{}` or `unknown` or a supertype).
	// Under `!strictNullChecks`, `null`/`undefined` are subtypes of every type, so skip
	// this fallback for nullish `implied_t` to avoid turning `typeof x === "object"` into `null`.
	if ((implied_t != ct.TYPE_NULL && implied_t != ct.TYPE_UNDEFINED) || c.opts.strict_null_checks) &&
		is_type_subtype_of(c, implied_t, m) {
		return implied_t
	}
	if _has_type_facts(c, m, facts) {
		base_m := m
		if ct.store_kind(&c.store, m) == .Substitution {
			if sub := ct.store_substitution(&c.store, m); sub != nil && !sub.is_no_infer && sub.constraint != ct.TYPE_NONE {
				if is_type_subtype_of(c, implied_t, sub.constraint) {
					base_m = sub.base_type
				}
			}
		}
		inter, _ := ct.make_intersection2(&c.store, base_m, implied_t)
		return inter
	}
	return ct.TYPE_NEVER
}

@(private = "file", require_results)
_optional_chain_eq_excludes_undefined :: proc(
	c: ^Checker,
	op: syntax.Binary_Op,
	val_t: ct.Type_Id,
	assume_true: bool,
) -> bool {
	if _narrow_type_by_equality_type(c, ct.TYPE_UNDEFINED, op, val_t, assume_true) == ct.TYPE_NEVER {
		return true
	}
	if val_t == ct.TYPE_NONE || val_t == ct.TYPE_ERROR || (.Any in ct.store_flags(&c.store, val_t)) {
		return false
	}
	eff_eq := (op == .Equality || op == .Strict_Equality) == assume_true
	if !eff_eq {
		return false
	}
	if op == .Strict_Equality || op == .Strict_Inequality {
		return !_has_type_facts(c, val_t, {.EQ_Undefined})
	}
	return !_has_type_facts(c, val_t, {.EQ_Undefined_Or_Null})
}

// =============================================================================
// Equality Narrowing (`===`, `!==`, `==`, `!=`)
// =============================================================================

@(private = "file", require_results)
_narrow_type_by_equality_type :: proc(
	c: ^Checker,
	t: ct.Type_Id,
	op: syntax.Binary_Op,
	val_t: ct.Type_Id,
	assume_true_in: bool,
) -> ct.Type_Id {
	if .Any in ct.store_flags(&c.store, t) || val_t == ct.TYPE_NONE || val_t == ct.TYPE_ERROR {
		return t
	}
	assume_true := assume_true_in
	if op == .Inequality || op == .Strict_Inequality {
		assume_true = !assume_true
	}
	is_double := op == .Equality || op == .Inequality
	vf := ct.store_flags(&c.store, val_t)

	// Null / undefined comparison.
	if (vf & ct.TYPE_FLAGS_NULLABLE) != {} {
		if !c.opts.strict_null_checks {
			return t
		}
		facts: _Type_Facts
		if is_double {
			facts = {.EQ_Undefined_Or_Null} if assume_true else {.NE_Undefined_Or_Null}
		} else if .Null in vf {
			facts = {.EQ_Null} if assume_true else {.NE_Null}
		} else {
			facts = {.EQ_Undefined} if assume_true else {.NE_Undefined}
		}
		return _get_adjusted_type_with_facts(c, t, facts)
	}

	// Null | undefined union value on RHS (e.g. `declare const n: null | undefined`).
	if ct.store_kind(&c.store, val_t) == .Union && _is_all_nullable(c, val_t) {
		if !c.opts.strict_null_checks {
			return t
		}
		facts := _Type_Facts{.EQ_Undefined_Or_Null} if assume_true else _Type_Facts{.NE_Undefined_Or_Null}
		return _get_adjusted_type_with_facts(c, t, facts)
	}

	reg_val := ct.get_regular_type(&c.store, val_t)

	if assume_true {
		// Narrow `unknown` or `{}` to compared primitive/unit value under strict `===`.
		if !is_double && (t == ct.TYPE_UNKNOWN || _is_empty_anonymous_object(c, t)) {
			if (vf & (ct.TYPE_FLAGS_PRIMITIVE | {.Non_Primitive})) != {} || _is_empty_anonymous_object(c, reg_val) {
				return reg_val
			}
			if .Object in vf {
				return ct.TYPE_NON_PRIMITIVE_OBJECT
			}
		}
		return _filter_and_refine_equality_true(c, t, reg_val, is_double)
	}

	// `assume_true == false` (`!==` / `!=`): exclude unit types comparable to `val_t`.
	if ct.is_unit_type(&c.store, reg_val) {
		return _filter_equality_false(c, t, reg_val)
	}
	return t
}

@(private = "file", require_results)
_filter_and_refine_equality_true :: proc(
	c: ^Checker,
	t, val_t: ct.Type_Id,
	is_double: bool,
) -> ct.Type_Id {
	vf := ct.store_flags(&c.store, val_t)
	expand_bool := (vf & ct.TYPE_FLAGS_BOOLEAN_LIKE) != {}

	if t == ct.TYPE_BOOLEAN && expand_bool {
		return val_t if .Boolean_Literal in vf else ct.TYPE_BOOLEAN
	}
	if ct.store_kind(&c.store, t) == .Union {
		u := ct.store_union(&c.store, t)
		if u == nil {
			return ct.TYPE_NEVER
		}
		snap_stack: [16]ct.Type_Id
		kept_stack: [16]ct.Type_Id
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
			nm := _filter_and_refine_equality_true(c, m, val_t, is_double)
			if nm != ct.TYPE_NEVER {
				if use_kept_heap {
					_, _ = append(&kept_heap, nm)
				} else {
					kept_stack[kept_len] = nm
					kept_len += 1
				}
			}
		}
		res, _ := ct.make_union(&c.store, kept_heap[:] if use_kept_heap else kept_stack[:kept_len])
		return res
	}

	// Per-constituent narrowing of `unknown` or `{}` under strict `===` (e.g. `{} | null`
	// narrowed by `x === "open"` -> `"open"`, matching top-level `unknown`/`{}` semantics
	// while keeping `{}` disjoint from `null`/`undefined`).
	if !is_double && (t == ct.TYPE_UNKNOWN || _is_empty_anonymous_object(c, t)) {
		if (vf & ct.TYPE_FLAGS_NULLABLE) != {} {
			return val_t if t == ct.TYPE_UNKNOWN else ct.TYPE_NEVER
		}
		if (vf & (ct.TYPE_FLAGS_PRIMITIVE | {.Non_Primitive})) != {} || _is_empty_anonymous_object(c, val_t) {
			return val_t
		}
		if .Object in vf {
			return ct.TYPE_NON_PRIMITIVE_OBJECT
		}
	}

	// Single constituent check.
	comparable := is_type_comparable_to(c, t, val_t) || is_type_comparable_to(c, val_t, t) || _is_matching_string_enum_literal(c, t, val_t)
	if !comparable && is_double && _is_coercible_double_equals(c, t, val_t) {
		comparable = true
	}
	if !comparable {
		return ct.TYPE_NEVER
	}

	// Replace wide primitive with matching literal (`string` compared === `"ok"` -> `"ok"`).
	if !is_double {
		return _replace_primitive_with_literal(c, t, val_t)
	}
	return t
}

@(private = "file", require_results)
_is_matching_string_enum_literal :: proc "contextless" (c: ^Checker, a, b: ct.Type_Id) -> bool {
	af := ct.store_flags(&c.store, a)
	bf := ct.store_flags(&c.store, b)
	if !((.String_Literal in af) && (.String_Literal in bf)) {
		return false
	}
	a_enum := .Enum_Literal in af
	b_enum := .Enum_Literal in bf
	if a_enum == b_enum {
		return false
	}
	al := ct.store_literal(&c.store, a)
	bl := ct.store_literal(&c.store, b)
	return al != nil && bl != nil && al.kind == .String && bl.kind == .String && al.str_atom == bl.str_atom
}

@(private = "file", require_results)
_filter_equality_false :: proc(
	c: ^Checker,
	t, unit_val: ct.Type_Id,
) -> ct.Type_Id {
	if t == ct.TYPE_BOOLEAN {
		if unit_val == ct.TYPE_TRUE {
			return ct.TYPE_FALSE
		}
		if unit_val == ct.TYPE_FALSE {
			return ct.TYPE_TRUE
		}
		return t
	}
	if ct.store_kind(&c.store, t) == .Union {
		u := ct.store_union(&c.store, t)
		if u == nil {
			return t
		}
		snap_stack: [16]ct.Type_Id
		kept_stack: [16]ct.Type_Id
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
			nm := _filter_equality_false(c, m, unit_val)
			if nm != ct.TYPE_NEVER {
				if use_kept_heap {
					_, _ = append(&kept_heap, nm)
				} else {
					kept_stack[kept_len] = nm
					kept_len += 1
				}
			}
		}
		res, _ := ct.make_union(&c.store, kept_heap[:] if use_kept_heap else kept_stack[:kept_len])
		return res
	}
	if ct.is_unit_type(&c.store, t) && (is_type_comparable_to(c, t, unit_val) || is_type_comparable_to(c, unit_val, t) || _is_matching_string_enum_literal(c, t, unit_val)) {
		return ct.TYPE_NEVER
	}
	return t
}

@(private = "file", require_results)
_replace_primitive_with_literal :: proc(
	c: ^Checker,
	t, val_t: ct.Type_Id,
) -> ct.Type_Id {
	tf := ct.store_flags(&c.store, t)
	vf := ct.store_flags(&c.store, val_t)
	if .String in tf && (vf & ct.Type_Flags{.String_Literal, .Template_Literal, .String_Mapping}) != {} {
		return val_t
	}
	if .Number in tf && (.Number_Literal in vf || .Enum_Literal in vf) {
		return val_t
	}
	if .BigInt in tf && .BigInt_Literal in vf {
		return val_t
	}
	if .Boolean in tf && .Boolean_Literal in vf {
		return val_t
	}
	return t
}

@(private = "file", require_results)
_is_coercible_double_equals :: proc "contextless" (c: ^Checker, a, b: ct.Type_Id) -> bool {
	af := ct.store_flags(&c.store, a)
	bf := ct.store_flags(&c.store, b)
	m := ct.TYPE_FLAGS_STRING_LIKE | ct.TYPE_FLAGS_NUMBER_LIKE | ct.TYPE_FLAGS_BOOLEAN_LIKE
	return (af & m) != {} && (bf & m) != {}
}

// =============================================================================
// Discriminated Union Narrowing (Equality, Truthiness, typeof, Predicate, Switch)
// =============================================================================

@(private = "file", require_results)
_lookup_prop_chain_on_type :: proc(
	c: ^Checker,
	t: ct.Type_Id,
	props: []str.Atom,
) -> (ct.Type_Id, bool) {
	cur := t
	for prop_atom in props {
		if cur == ct.TYPE_NULL || cur == ct.TYPE_UNDEFINED {
			return ct.TYPE_UNDEFINED, false
		}
		if prop, ok := get_property_of_type(c, cur, prop_atom); ok {
			pt := prop.type_id
			if (.Optional in prop.flags) && c.opts.strict_null_checks {
				pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
			}
			cur = pt
			continue
		}
		if idx_t, has_idx := get_index_value_of_type(c, cur, ct.TYPE_STRING); has_idx {
			cur = idx_t
			continue
		}
		if _is_numeric_prop_atom(c, prop_atom) {
			if (ct.store_flags(&c.store, cur) & ct.TYPE_FLAGS_STRING_LIKE) != {} {
				cur = ct.TYPE_STRING
				continue
			}
			if idx_t, has_num := get_index_value_of_type(c, cur, ct.TYPE_NUMBER); has_num {
				cur = idx_t
				continue
			}
		}
		return ct.TYPE_UNDEFINED, false
	}
	return cur, true
}

@(private = "file", require_results)
_is_numeric_prop_atom :: proc(c: ^Checker, atom: str.Atom) -> bool {
	s := atom_str(c, atom)
	if len(s) == 0 {
		return false
	}
	for i in 0 ..< len(s) {
		if s[i] < '0' || s[i] > '9' {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_narrow_by_discriminant_equality :: proc(
	c: ^Checker,
	t: ct.Type_Id,
	props: []str.Atom,
	op: syntax.Binary_Op,
	val_t: ct.Type_Id,
	assume_true: bool,
	allow_single_never: bool,
	depth: int = 0,
) -> ct.Type_Id {
	if len(props) == 0 || depth >= 4 {
		return t
	}
	tk := ct.store_kind(&c.store, t)
	if tk == .Type_Parameter || tk == .Substitution || tk == .Conditional || tk == .Indexed_Access {
		base_tp := t
		if tk == .Substitution {
			if sub := ct.store_substitution(&c.store, t); sub != nil {
				base_tp = sub.base_type
			}
		}
		if con := get_base_constraint_type(c, t); con != ct.TYPE_NONE && con != t && ct.store_kind(&c.store, con) == .Union {
			narrowed_con := _narrow_by_discriminant_equality(c, con, props, op, val_t, assume_true, allow_single_never, depth + 1)
			if narrowed_con == ct.TYPE_NEVER {
				return ct.TYPE_NEVER
			}
			if narrowed_con != con {
				sub_t, _ := ct.make_substitution_type(&c.store, base_tp, narrowed_con, false)
				return sub_t
			}
		}
		return t
	}
	if tk != .Union {
		if allow_single_never && (tk == .Object || tk == .Intersection || tk == .Tuple) {
			if prop_t, found := _lookup_prop_chain_on_type(c, t, props); found {
				if _narrow_type_by_equality_type(c, prop_t, op, val_t, assume_true) == ct.TYPE_NEVER {
					return ct.TYPE_NEVER
				}
			}
		}
		return t
	}
	u := ct.store_union(&c.store, t)
	if u == nil {
		return t
	}
	snap_stack: [16]ct.Type_Id = ---
	snap, snap_heap := _stack_or_heap_copy(u.types, snap_stack[:], c.heap_alloc)
	defer if snap_heap {
		delete(snap, c.heap_alloc)
	}

	kept_stack: [16]ct.Type_Id = ---
	kept_buf, kept_heap := _stack_or_heap_alloc(ct.Type_Id, kept_stack[:], len(snap), c.heap_alloc)
	defer if kept_heap {
		delete(kept_buf, c.heap_alloc)
	}
	kept_len := 0
	for m in snap {
		// Non-optional discriminant access (`r.done === true`) never narrows away nullable
		// constituents (`null` / `undefined`); optional chains (`r?.done`) strip them beforehand.
		if (ct.store_flags(&c.store, m) & ct.TYPE_FLAGS_NULLABLE) != {} {
			if kept_len < len(kept_buf) {
				kept_buf[kept_len] = m
				kept_len += 1
			}
			continue
		}
		prop_t, found := _lookup_prop_chain_on_type(c, m, props)
		if !found {
			// If property does not exist on this constituent, treat as undefined for comparison.
			prop_t = ct.TYPE_UNDEFINED
		}
		narrowed := _narrow_type_by_equality_type(c, prop_t, op, val_t, assume_true)
		if narrowed != ct.TYPE_NEVER && kept_len < len(kept_buf) {
			kept_buf[kept_len] = m
			kept_len += 1
		}
	}
	res, _ := ct.make_union(&c.store, kept_buf[:kept_len])
	return res
}

@(private = "file", require_results)
_narrow_by_discriminant_facts :: proc(
	c: ^Checker,
	t: ct.Type_Id,
	props: []str.Atom,
	facts: _Type_Facts,
	allow_single_never: bool,
	depth: int = 0,
) -> ct.Type_Id {
	if len(props) == 0 || depth >= 4 {
		return t
	}
	tk := ct.store_kind(&c.store, t)
	if tk == .Type_Parameter || tk == .Substitution || tk == .Conditional || tk == .Indexed_Access {
		base_tp := t
		if tk == .Substitution {
			if sub := ct.store_substitution(&c.store, t); sub != nil {
				base_tp = sub.base_type
			}
		}
		if con := get_base_constraint_type(c, t); con != ct.TYPE_NONE && con != t && ct.store_kind(&c.store, con) == .Union {
			narrowed_con := _narrow_by_discriminant_facts(c, con, props, facts, allow_single_never, depth + 1)
			if narrowed_con == ct.TYPE_NEVER {
				return ct.TYPE_NEVER
			}
			if narrowed_con != con {
				sub_t, _ := ct.make_substitution_type(&c.store, base_tp, narrowed_con, false)
				return sub_t
			}
		}
		return t
	}
	if tk != .Union {
		if allow_single_never && (tk == .Object || tk == .Intersection || tk == .Tuple) {
			if prop_t, found := _lookup_prop_chain_on_type(c, t, props); found {
				if _get_adjusted_type_with_facts(c, prop_t, facts) == ct.TYPE_NEVER {
					return ct.TYPE_NEVER
				}
			}
		}
		return t
	}
	u := ct.store_union(&c.store, t)
	if u == nil {
		return t
	}
	snap_stack: [16]ct.Type_Id = ---
	snap, snap_heap := _stack_or_heap_copy(u.types, snap_stack[:], c.heap_alloc)
	defer if snap_heap {
		delete(snap, c.heap_alloc)
	}

	kept_stack: [16]ct.Type_Id = ---
	kept_buf, kept_heap := _stack_or_heap_alloc(ct.Type_Id, kept_stack[:], len(snap), c.heap_alloc)
	defer if kept_heap {
		delete(kept_buf, c.heap_alloc)
	}
	kept_len := 0
	for m in snap {
		// Non-optional discriminant truthiness (`if (r.done)`) preserves nullable constituents (`TS18047`).
		if (ct.store_flags(&c.store, m) & ct.TYPE_FLAGS_NULLABLE) != {} {
			if kept_len < len(kept_buf) {
				kept_buf[kept_len] = m
				kept_len += 1
			}
			continue
		}
		prop_t, found := _lookup_prop_chain_on_type(c, m, props)
		if !found {
			prop_t = ct.TYPE_UNDEFINED
		}
		narrowed := _get_adjusted_type_with_facts(c, prop_t, facts)
		if narrowed != ct.TYPE_NEVER && kept_len < len(kept_buf) {
			kept_buf[kept_len] = m
			kept_len += 1
		}
	}
	res, _ := ct.make_union(&c.store, kept_buf[:kept_len])
	return res
}

@(private = "file", require_results)
_narrow_by_discriminant_typeof :: proc(
	c: ^Checker,
	t: ct.Type_Id,
	props: []str.Atom,
	type_name: string,
	assume_true: bool,
	allow_single_never: bool,
	depth: int = 0,
) -> ct.Type_Id {
	if len(props) == 0 || depth >= 4 {
		return t
	}
	tk := ct.store_kind(&c.store, t)
	if tk == .Type_Parameter || tk == .Substitution || tk == .Conditional || tk == .Indexed_Access {
		base_tp := t
		if tk == .Substitution {
			if sub := ct.store_substitution(&c.store, t); sub != nil {
				base_tp = sub.base_type
			}
		}
		if con := get_base_constraint_type(c, t); con != ct.TYPE_NONE && con != t && ct.store_kind(&c.store, con) == .Union {
			narrowed_con := _narrow_by_discriminant_typeof(c, con, props, type_name, assume_true, allow_single_never, depth + 1)
			if narrowed_con == ct.TYPE_NEVER {
				return ct.TYPE_NEVER
			}
			if narrowed_con != con {
				sub_t, _ := ct.make_substitution_type(&c.store, base_tp, narrowed_con, false)
				return sub_t
			}
		}
		return t
	}
	if tk != .Union {
		if allow_single_never && (tk == .Object || tk == .Intersection || tk == .Tuple) {
			if prop_t, found := _lookup_prop_chain_on_type(c, t, props); found {
				if _narrow_type_by_typeof_name(c, prop_t, type_name, assume_true) == ct.TYPE_NEVER {
					return ct.TYPE_NEVER
				}
			}
		}
		return t
	}
	u := ct.store_union(&c.store, t)
	if u == nil {
		return t
	}
	snap_stack: [16]ct.Type_Id = ---
	snap, snap_heap := _stack_or_heap_copy(u.types, snap_stack[:], c.heap_alloc)
	defer if snap_heap {
		delete(snap, c.heap_alloc)
	}

	kept_stack: [16]ct.Type_Id = ---
	kept_buf, kept_heap := _stack_or_heap_alloc(ct.Type_Id, kept_stack[:], len(snap), c.heap_alloc)
	defer if kept_heap {
		delete(kept_buf, c.heap_alloc)
	}
	kept_len := 0
	for m in snap {
		if (ct.store_flags(&c.store, m) & ct.TYPE_FLAGS_NULLABLE) != {} {
			if kept_len < len(kept_buf) {
				kept_buf[kept_len] = m
				kept_len += 1
			}
			continue
		}
		prop_t, found := _lookup_prop_chain_on_type(c, m, props)
		if !found {
			prop_t = ct.TYPE_UNDEFINED
		}
		narrowed := _narrow_type_by_typeof_name(c, prop_t, type_name, assume_true)
		if narrowed != ct.TYPE_NEVER && kept_len < len(kept_buf) {
			kept_buf[kept_len] = m
			kept_len += 1
		}
	}
	res, _ := ct.make_union(&c.store, kept_buf[:kept_len])
	return res
}

// =============================================================================
// `in`, `#priv in`, `instanceof`, `Array.isArray`, and Type Predicate Narrowing
// =============================================================================

@(private = "file", require_results)
_narrow_by_in :: proc(
	w: ^_Flow_Walk,
	t: ct.Type_Id,
	e: ^ast.Binary_Expr,
	assume_true: bool,
) -> ct.Type_Id {
	c := w.c
	rhs := _unwrap_reference_candidate(e.right)
	rhs_target := _extract_flow_target(c, w.file_id, rhs)
	if !rhs_target.valid || !_flow_target_eq(w.target, rhs_target) {
		return t
	}

	// Fast syntactic path for `string` / no-substitution template literals BEFORE `_eval_flow_expr_type`,
	// because `check_expr` may have cached a widened `string` type for the literal node.
	prop_atom := str.ATOM_NONE
	key_t := ct.TYPE_NONE
	has_key := false
	if lit_str, is_lit := _extract_string_literal_text(e.left); is_lit {
		prop_atom = intern_str(c, lit_str)
		key_t = ct.TYPE_STRING
		has_key = true
	} else {
		left_t := _eval_flow_expr_type(c, w.file_id, e.left)
		prop_atom, key_t, has_key = _extract_in_key(c, left_t)
	}
	if !has_key {
		return t
	}

	is_known := _some_constituent_has_in_prop(c, t, prop_atom, key_t)
	if is_known {
		return _filter_constituents_by_in(c, t, prop_atom, key_t, assume_true)
	}

	// Unknown property in true branch (e.g. `"foo" in obj` where `obj: object` or `unknown`):
	// intersect with `{ foo: unknown }`.
	if assume_true {
		rec_obj, err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
		if err == nil {
			p := [1]ct.Prop_Info{{
				name    = prop_atom,
				type_id = ct.TYPE_UNKNOWN,
			}}
			_ = ct.object_freeze_members(&c.store, rec_obj, p[:])
			if t == ct.TYPE_UNKNOWN {
				return rec_obj
			}
			inter, _ := ct.make_intersection2(&c.store, t, rec_obj)
			return inter
		}
	}
	return t
}

@(private = "file", require_results)
_extract_in_key :: proc(c: ^Checker, left_t: ct.Type_Id) -> (atom: str.Atom, key_t: ct.Type_Id, ok: bool) {
	if lit := ct.store_literal(&c.store, left_t); lit != nil {
		if lit.kind == .String {
			return lit.str_atom, ct.TYPE_STRING, true
		}
		if lit.kind == .Number {
			return intern_str(c, lit.raw_text), ct.TYPE_NUMBER, true
		}
	}
	if ct.store_kind(&c.store, left_t) == .Unique_Symbol {
		return _unique_symbol_key_atom(c, left_t), ct.TYPE_ES_SYMBOL, true
	}
	return str.ATOM_NONE, ct.TYPE_NONE, false
}

@(private = "file", require_results)
_some_constituent_has_in_prop :: proc(
	c: ^Checker,
	t: ct.Type_Id,
	prop_atom: str.Atom,
	key_t: ct.Type_Id,
	depth: int = 0,
) -> bool {
	if depth >= 4 {
		return false
	}
	if ct.store_kind(&c.store, t) == .Union {
		u := ct.store_union(&c.store, t)
		if u == nil {
			return false
		}
		snap_stack: [16]ct.Type_Id = ---
		snap, snap_heap := _stack_or_heap_copy(u.types, snap_stack[:], c.heap_alloc)
		defer if snap_heap {
			delete(snap, c.heap_alloc)
		}
		for m in snap {
			if _constituent_has_in_prop_declared(c, m, prop_atom, key_t, depth) {
				return true
			}
		}
		return false
	}
	return _constituent_has_in_prop_declared(c, t, prop_atom, key_t, depth)
}

@(private = "file", require_results)
_constituent_has_in_prop_declared :: proc(
	c: ^Checker,
	m: ct.Type_Id,
	prop_atom: str.Atom,
	key_t: ct.Type_Id,
	depth: int = 0,
) -> bool {
	if depth >= 4 {
		return false
	}
	mf := ct.store_flags(&c.store, m)
	if (mf & (ct.TYPE_FLAGS_NULLABLE | ct.TYPE_FLAGS_PRIMITIVE | {.Never, .Unknown, .Non_Primitive})) != {} {
		return false
	}
	mk := ct.store_kind(&c.store, m)
	if mk == .Type_Parameter || mk == .Substitution {
		if con := get_base_constraint_type(c, m); con != ct.TYPE_NONE && con != m && con != ct.TYPE_UNKNOWN {
			return _some_constituent_has_in_prop(c, con, prop_atom, key_t, depth + 1)
		}
		return false
	}
	if _, ok := get_property_of_type(c, m, prop_atom); ok {
		return true
	}
	if _, has_idx := get_index_value_of_type(c, m, key_t); has_idx {
		return true
	}
	return false
}

@(private = "file", require_results)
_narrow_in_single_constituent :: proc(
	c: ^Checker,
	m: ct.Type_Id,
	prop_atom: str.Atom,
	key_t: ct.Type_Id,
	assume_true: bool,
	depth: int = 0,
) -> ct.Type_Id {
	if depth >= 4 {
		return m
	}
	mk := ct.store_kind(&c.store, m)
	if mk == .Type_Parameter || mk == .Substitution {
		base_tp := m
		if mk == .Substitution {
			if sub := ct.store_substitution(&c.store, m); sub != nil {
				base_tp = sub.base_type
			}
		}
		if con := get_base_constraint_type(c, m); con != ct.TYPE_NONE && con != m && con != ct.TYPE_UNKNOWN {
			if _some_constituent_has_in_prop(c, con, prop_atom, key_t, depth + 1) {
				narrowed_con := _filter_constituents_by_in(c, con, prop_atom, key_t, assume_true, depth + 1)
				if narrowed_con == ct.TYPE_NEVER {
					return ct.TYPE_NEVER
				}
				if narrowed_con != con {
					sub_t, _ := ct.make_substitution_type(&c.store, base_tp, narrowed_con, false)
					return sub_t
				}
				return m
			}
		}
	}
	if _is_in_presence_possible(c, m, prop_atom, key_t, assume_true) {
		// Under `exactOptionalPropertyTypes`, `"v" in prev` proves `v` is present and therefore
		// strips optionality from optional property `v?: T` so `prev.v` has declared type `T`
		// rather than `T | undefined` (`tsgo` `narrowTypeByInKeyword`).
		if assume_true && c.opts.exact_optional_property_types {
			if prop, ok := get_property_of_type(c, m, prop_atom); ok && (.Optional in prop.flags) && prop.type_id != ct.TYPE_NONE {
				req_obj, err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
				if err == nil {
					p := [1]ct.Prop_Info{{
						name    = prop_atom,
						type_id = prop.type_id,
						flags   = prop.flags & {.Readonly},
					}}
					_ = ct.object_freeze_members(&c.store, req_obj, p[:])
					inter, _ := ct.make_intersection2(&c.store, m, req_obj)
					return inter
				}
			}
		}
		return m
	}
	return ct.TYPE_NEVER
}

@(private = "file", require_results)
_filter_constituents_by_in :: proc(
	c: ^Checker,
	t: ct.Type_Id,
	prop_atom: str.Atom,
	key_t: ct.Type_Id,
	assume_true: bool,
	depth: int = 0,
) -> ct.Type_Id {
	if ct.store_kind(&c.store, t) == .Union {
		u := ct.store_union(&c.store, t)
		if u == nil {
			return ct.TYPE_NEVER
		}
		snap_stack: [16]ct.Type_Id = ---
		snap, snap_heap := _stack_or_heap_copy(u.types, snap_stack[:], c.heap_alloc)
		defer if snap_heap {
			delete(snap, c.heap_alloc)
		}
		kept_stack: [16]ct.Type_Id = ---
		kept_buf, kept_heap := _stack_or_heap_alloc(ct.Type_Id, kept_stack[:], len(snap), c.heap_alloc)
		defer if kept_heap {
			delete(kept_buf, c.heap_alloc)
		}
		kept_len := 0
		for m in snap {
			nm := _narrow_in_single_constituent(c, m, prop_atom, key_t, assume_true, depth)
			if nm != ct.TYPE_NEVER && kept_len < len(kept_buf) {
				kept_buf[kept_len] = nm
				kept_len += 1
			}
		}
		res, _ := ct.make_union(&c.store, kept_buf[:kept_len])
		return res
	}
	return _narrow_in_single_constituent(c, t, prop_atom, key_t, assume_true, depth)
}

@(private = "file", require_results)
_is_in_presence_possible :: proc(
	c: ^Checker,
	m: ct.Type_Id,
	prop_atom: str.Atom,
	key_t: ct.Type_Id,
	assume_true: bool,
) -> bool {
	mf := ct.store_flags(&c.store, m)
	if .Any in mf || .Unknown in mf || .Error_Flag in mf {
		return true
	}
	if (mf & ct.TYPE_FLAGS_NULLABLE) != {} {
		return !assume_true
	}
	if prop, ok := get_property_of_type(c, m, prop_atom); ok {
		if .Optional in prop.flags {
			return true
		}
		return assume_true
	}
	if _, has_idx := get_index_value_of_type(c, m, key_t); has_idx {
		return true
	}
	return !assume_true
}

@(private = "file", require_results)
_narrow_by_private_in :: proc(
	w: ^_Flow_Walk,
	t: ct.Type_Id,
	e: ^ast.Private_In_Expr,
	assume_true: bool,
) -> ct.Type_Id {
	c := w.c
	if e.left == nil {
		return t
	}
	rhs := _unwrap_reference_candidate(e.right)
	rhs_target := _extract_flow_target(c, w.file_id, rhs)
	if !rhs_target.valid || !_flow_target_eq(w.target, rhs_target) {
		return t
	}
	// Ergonomic brand check (`#priv in x`): resolve the enclosing class declaring `#priv`
	// and narrow `x` to that class's instance (or static constructor) brand type!
	if brand_t, has_brand := _resolve_enclosing_private_brand_type(c, w.file_id, w.f, e.id, e.left.name); has_brand {
		if assume_true {
			return _get_narrowed_type(c, t, brand_t, true, true)
		}
		return _get_narrowed_type(c, t, brand_t, false, true)
	}
	priv_atom := _intern_private_name(c, e.left.name)
	return _filter_constituents_by_in(c, t, priv_atom, ct.TYPE_STRING, assume_true)
}

@(private = "file", require_results)
_resolve_enclosing_private_brand_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	f: ^binder.File_Bind_Result,
	node_id: syntax.Node_Id,
	priv_name: string,
) -> (ct.Type_Id, bool) {
	if f != nil && node_id != syntax.NODE_ID_NONE && int(node_id) < len(f.parents) {
		cur := f.parents[node_id]
		for _ in 0 ..< 128 {
			if cur == syntax.NODE_ID_NONE || int(cur) >= len(f.nodes) {
				break
			}
			if cn, is_cls := f.nodes[cur].(^ast.Class_Node); is_cls && cn != nil && cn.body != nil {
				for elem in cn.body.body {
					is_static := false
					matched := false
					#partial switch el in elem {
					case ^ast.Property_Definition:
						if el != nil {
							if pi, ok := el.key.(^ast.Private_Ident); ok && pi != nil && pi.name == priv_name {
								matched = true
								is_static = .Static in el.flags
							}
						}
					case ^ast.Accessor_Property:
						if el != nil {
							if pi, ok := el.key.(^ast.Private_Ident); ok && pi != nil && pi.name == priv_name {
								matched = true
								is_static = .Static in el.flags
							}
						}
					case ^ast.Method_Definition:
						if el != nil {
							if pi, ok := el.key.(^ast.Private_Ident); ok && pi != nil && pi.name == priv_name {
								matched = true
								is_static = .Static in el.flags
							}
						}
					}
					if matched {
						cls_sym := _node_symbol(c, file_id, cn.id)
						if cls_sym != binder.SYMBOL_ID_NONE {
							brand_t := get_type_of_symbol(c, cls_sym) if is_static else get_declared_type_of_symbol(c, cls_sym)
							if brand_t != ct.TYPE_NONE && brand_t != ct.TYPE_ERROR {
								return brand_t, true
							}
						}
					}
				}
			}
			cur = f.parents[cur]
		}
	}
	if c.cur_class_sym != binder.SYMBOL_ID_NONE {
		inst_t := get_declared_type_of_symbol(c, c.cur_class_sym)
		if inst_t != ct.TYPE_NONE && inst_t != ct.TYPE_ERROR {
			return inst_t, true
		}
	}
	return ct.TYPE_NONE, false
}

@(private = "file", require_results)
_narrow_by_instanceof :: proc(
	w: ^_Flow_Walk,
	t: ct.Type_Id,
	e: ^ast.Binary_Expr,
	assume_true: bool,
) -> ct.Type_Id {
	c := w.c
	lhs := _unwrap_reference_candidate(e.left)
	lhs_target := _extract_flow_target(c, w.file_id, lhs)
	if !lhs_target.valid || !_flow_target_eq(w.target, lhs_target) {
		if assume_true && c.opts.strict_null_checks && _optional_chain_contains_target(c, w.file_id, e.left, w.target) {
			return _get_adjusted_type_with_facts(c, t, {.NE_Undefined_Or_Null})
		}
		return t
	}

	right_t := _eval_flow_expr_type(c, w.file_id, e.right)
	if right_t == ct.TYPE_NONE || right_t == ct.TYPE_ERROR || right_t == ct.TYPE_ANY {
		return t
	}
	inst_t := _get_instance_type_of_ctor(c, right_t)
	if inst_t == ct.TYPE_NONE || inst_t == ct.TYPE_ERROR {
		return t
	}
	// Do not narrow `any` to global `Object` or `Function`; in false branch don't exclude empty object.
	if !assume_true && _is_empty_anonymous_object(c, inst_t) {
		return t
	}
	cur_t := t
	if assume_true {
		// Primitive values (`string`, `number`, `boolean`, `symbol`, `bigint`, `null`, `undefined`, `void`)
		// are never `instanceof` any constructor at runtime.
		cur_t = _remove_primitives_for_instanceof(c, cur_t)
		if cur_t == ct.TYPE_NEVER {
			return ct.TYPE_NEVER
		}
	} else {
		// In the false branch of `x instanceof Array`, `ReadonlyArray<T>` and tuples are also
		// runtime `Array` instances and must be eliminated alongside mutable `Array<T>`.
		if _, _, inst_is_arr := get_array_element_type(c, inst_t); inst_is_arr {
			cur_t = _remove_arrays_for_instanceof_false(c, cur_t)
			if cur_t == ct.TYPE_NEVER {
				return ct.TYPE_NEVER
			}
		}
	}
	res := _get_narrowed_type(c, cur_t, inst_t, assume_true, true)
	if assume_true && res == ct.TYPE_NEVER && cur_t != ct.TYPE_NEVER {
		w.hard_never = true
	}
	return res
}

@(private = "file", require_results)
_remove_arrays_for_instanceof_false :: proc(c: ^Checker, t: ct.Type_Id) -> ct.Type_Id {
	if _, _, is_arr := get_array_element_type(c, t); is_arr || ct.store_kind(&c.store, t) == .Tuple {
		return ct.TYPE_NEVER
	}
	if ct.store_kind(&c.store, t) == .Union {
		u := ct.store_union(&c.store, t)
		if u == nil {
			return ct.TYPE_NEVER
		}
		has_arr := false
		for m in u.types {
			if _, _, is_arr := get_array_element_type(c, m); is_arr || ct.store_kind(&c.store, m) == .Tuple {
				has_arr = true
				break
			}
		}
		if !has_arr {
			return t
		}
		snap_stack: [16]ct.Type_Id = ---
		snap, snap_heap := _stack_or_heap_copy(u.types, snap_stack[:], c.heap_alloc)
		defer if snap_heap {
			delete(snap, c.heap_alloc)
		}
		out_stack: [16]ct.Type_Id = ---
		out, out_heap := _stack_or_heap_alloc(ct.Type_Id, out_stack[:], len(snap), c.heap_alloc)
		defer if out_heap {
			delete(out, c.heap_alloc)
		}
		n := 0
		for m in snap {
			if _, _, is_arr := get_array_element_type(c, m); is_arr || ct.store_kind(&c.store, m) == .Tuple {
				continue
			}
			out[n] = m
			n += 1
		}
		if n == 0 {
			return ct.TYPE_NEVER
		}
		if n == 1 {
			return out[0]
		}
		res, _ := ct.make_union(&c.store, out[:n])
		return res
	}
	return t
}

@(private = "file", require_results)
_is_primitive_for_instanceof :: proc "contextless" (c: ^Checker, t: ct.Type_Id) -> bool {
	f := ct.store_flags(&c.store, t)
	prim := ct.TYPE_FLAGS_STRING_LIKE |
		ct.TYPE_FLAGS_NUMBER_LIKE |
		ct.TYPE_FLAGS_BOOLEAN_LIKE |
		ct.TYPE_FLAGS_BIGINT_LIKE |
		ct.TYPE_FLAGS_ES_SYMBOL_LIKE |
		ct.Type_Flags{.Null, .Undefined, .Void}
	return (f & prim) != {}
}

@(private = "file", require_results)
_remove_primitives_for_instanceof :: proc(c: ^Checker, t: ct.Type_Id) -> ct.Type_Id {
	if _is_primitive_for_instanceof(c, t) {
		return ct.TYPE_NEVER
	}
	if ct.store_kind(&c.store, t) == .Union {
		u := ct.store_union(&c.store, t)
		if u == nil {
			return ct.TYPE_NEVER
		}
		has_prim := false
		for m in u.types {
			if _is_primitive_for_instanceof(c, m) {
				has_prim = true
				break
			}
		}
		if !has_prim {
			return t
		}
		snap_stack: [16]ct.Type_Id = ---
		snap, snap_heap := _stack_or_heap_copy(u.types, snap_stack[:], c.heap_alloc)
		defer if snap_heap {
			delete(snap, c.heap_alloc)
		}
		kept_stack: [16]ct.Type_Id = ---
		kept_buf, kept_heap := _stack_or_heap_alloc(ct.Type_Id, kept_stack[:], len(snap), c.heap_alloc)
		defer if kept_heap {
			delete(kept_buf, c.heap_alloc)
		}
		kept_len := 0
		for m in snap {
			if !_is_primitive_for_instanceof(c, m) && kept_len < len(kept_buf) {
				kept_buf[kept_len] = m
				kept_len += 1
			}
		}
		res, _ := ct.make_union(&c.store, kept_buf[:kept_len])
		return res
	}
	return t
}

@(private = "file", require_results)
_get_instance_type_of_ctor :: proc(c: ^Checker, ctor_t: ct.Type_Id) -> ct.Type_Id {
	sbuf: _Sig_Buf
	defer _sig_buf_destroy(&sbuf)
	_collect_signatures_buf(c, ctor_t, true, &sbuf)
	sigs := _sig_buf_slice(&sbuf)
	if len(sigs) > 0 {
		ret_stack: [16]ct.Type_Id = ---
		ret_buf, ret_heap := _stack_or_heap_alloc(ct.Type_Id, ret_stack[:], len(sigs), c.heap_alloc)
		defer if ret_heap {
			delete(ret_buf, c.heap_alloc)
		}
		ret_len := 0
		for sid in sigs {
			sig := ct.store_signature(&c.store, sid)
			if sig == nil || sig.return_type == ct.TYPE_NONE || ret_len >= len(ret_buf) {
				continue
			}
			ret_t := sig.return_type
			if len(sig.type_params) > 0 {
				tp_stack: [8]ct.Type_Id = ---
				tps, tp_heap := _stack_or_heap_copy(sig.type_params, tp_stack[:], c.heap_alloc)
				defer if tp_heap {
					delete(tps, c.heap_alloc)
				}
				any_stack: [8]ct.Type_Id = ---
				any_args, any_heap := _stack_or_heap_alloc(ct.Type_Id, any_stack[:], len(tps), c.heap_alloc)
				defer if any_heap {
					delete(any_args, c.heap_alloc)
				}
				if len(tps) > 0 && len(any_args) == len(tps) {
					for i in 0 ..< len(any_args) {
						any_args[i] = ct.TYPE_ANY
					}
					if mapper, m_err := ct.make_array_mapper(&c.store, tps, any_args); m_err == nil && mapper != ct.MAPPER_ID_NONE {
						wrapped_class := false
						if ct.store_kind(&c.store, ret_t) == .Object {
							rh := ct.store_header(&c.store, ret_t)
							if rh != nil && (.Class in rh.object_flags) && (.Reference not_in rh.object_flags) {
								if ro := ct.store_object(&c.store, ret_t); ro != nil {
									ro_tparams := ct.object_type_params(&c.store, ro)
									if len(ro_tparams) > 0 {
										if len(ro_tparams) == len(any_args) {
											ret_t, _ = ct.make_type_reference(&c.store, ret_t, any_args)
											wrapped_class = true
										} else {
											inst_args, ia_err := make([]ct.Type_Id, len(ro_tparams), c.heap_alloc)
											if ia_err == nil {
												defer delete(inst_args, c.heap_alloc)
												for tp, i in ro_tparams {
													inst_args[i] = instantiate_type(c, tp, mapper)
												}
												ret_t, _ = ct.make_type_reference(&c.store, ret_t, inst_args)
												wrapped_class = true
											}
										}
									}
								}
							}
						}
						if !wrapped_class {
							ret_t = instantiate_type(c, ret_t, mapper)
						}
					}
				}
			}
			ret_buf[ret_len] = ret_t
			ret_len += 1
		}
		if ret_len > 0 {
			u, _ := ct.make_union(&c.store, ret_buf[:ret_len])
			return u
		}
	}
	proto_atom := intern_str(c, "prototype")
	if prop, ok := get_property_of_type(c, ctor_t, proto_atom); ok && prop.type_id != ct.TYPE_ANY {
		return prop.type_id
	}
	return ct.TYPE_NONE
}

@(private = "file", require_results)
_narrow_by_call :: proc(
	w: ^_Flow_Walk,
	t: ct.Type_Id,
	call: ^ast.Call_Expr,
	assume_true: bool,
) -> ct.Type_Id {
	c := w.c
	cur_t := t
	if c.opts.strict_null_checks && assume_true && _optional_chain_contains_target(c, w.file_id, call, w.target, _node_parent_is_chain_expr(w.f, call.id)) {
		cur_t = _get_adjusted_type_with_facts(c, cur_t, {.NE_Undefined_Or_Null})
	}

	// 1. Special built-in `Array.isArray(x)` (supports `T[]`, `readonly T[]`, tuples, `unknown`, `noLib`, discriminants).
	if _is_array_is_array_call(call) && len(call.arguments) >= 1 {
		if arg_expr, ok := ast.argument_as_expr(call.arguments[0]); ok && arg_expr != nil {
			cand := _unwrap_reference_candidate(arg_expr)
			if c.opts.strict_null_checks && assume_true && _optional_chain_contains_target(c, w.file_id, arg_expr, w.target) {
				cur_t = _get_adjusted_type_with_facts(c, cur_t, {.NE_Undefined_Or_Null})
			}
			arg_target := _extract_flow_target_for_walk(w, cand)
			if arg_target.valid {
				if _flow_target_eq(w.target, arg_target) {
					return _narrow_by_array_is_array(c, cur_t, assume_true)
				}
				if disc_len, is_disc := _discriminant_prop_slice(w.target, arg_target); is_disc {
					return _narrow_by_discriminant_array(c, cur_t, arg_target.prop_chain[w.target.prop_len:disc_len], assume_true)
				}
			}
		}
	}

	// 2. User-defined type predicate calls (`isFoo(x)` or `obj.isFoo()`).
	sig, has_sig := _get_call_effects_signature(c, w.file_id, call, is_flow_call = true)
	if !has_sig {
		return cur_t
	}
	if sig.predicate.kind == .Identifier || sig.predicate.kind == .This {
		return _narrow_by_type_predicate(w, cur_t, sig.predicate, call, assume_true)
	}
	return cur_t
}

@(private = "file", require_results)
_is_array_is_array_call :: proc "contextless" (call: ^ast.Call_Expr) -> bool {
	if call == nil {
		return false
	}
	sm, is_sm := ast.expr_without_parens(call.callee).(^ast.Static_Member_Expr)
	if !is_sm || sm == nil || sm.property.name != "isArray" {
		return false
	}
	ir, is_ir := ast.expr_without_parens(sm.object).(^ast.Ident_Ref)
	return is_ir && ir != nil && ir.name == "Array"
}

@(private = "file", require_results)
_is_array_or_tuple_with_readonly :: proc(c: ^Checker, t: ct.Type_Id) -> (is_arr_or_tup: bool, is_readonly: bool) {
	if _, is_ro, is_arr := get_array_element_type(c, t); is_arr {
		return true, is_ro
	}
	if ct.store_kind(&c.store, t) == .Tuple {
		if tup := ct.store_tuple(&c.store, t); tup != nil {
			return true, tup.is_readonly
		}
	}
	return false, false
}

@(private = "file", require_results)
_narrow_by_array_is_array :: proc(
	c: ^Checker,
	t: ct.Type_Id,
	assume_true: bool,
	allow_obj_inter: bool = true,
) -> ct.Type_Id {
	if !assume_true {
		if ct.store_kind(&c.store, t) == .Union {
			u := ct.store_union(&c.store, t)
			if u == nil {
				return t
			}
			snap_stack: [16]ct.Type_Id = ---
			snap, snap_heap := _stack_or_heap_copy(u.types, snap_stack[:], c.heap_alloc)
			defer if snap_heap {
				delete(snap, c.heap_alloc)
			}
			kept_stack: [16]ct.Type_Id = ---
			kept_buf, kept_heap := _stack_or_heap_alloc(ct.Type_Id, kept_stack[:], len(snap), c.heap_alloc)
			defer if kept_heap {
				delete(kept_buf, c.heap_alloc)
			}
			kept_len := 0
			for m in snap {
				if !_is_array_or_tuple_type(c, m) && kept_len < len(kept_buf) {
					kept_buf[kept_len] = m
					kept_len += 1
				}
			}
			res, _ := ct.make_union(&c.store, kept_buf[:kept_len])
			return res
		}
		if is_at, is_ro := _is_array_or_tuple_with_readonly(c, t); is_at {
			return t if is_ro else ct.TYPE_NEVER
		}
		tk_f := ct.store_kind(&c.store, t)
		if tk_f == .Type_Parameter || tk_f == .Substitution {
			base_tp := t
			if tk_f == .Substitution {
				if sub := ct.store_substitution(&c.store, t); sub != nil {
					base_tp = sub.base_type
				}
			}
			if base := get_base_constraint_type(c, t); base != ct.TYPE_NONE && base != t && base != ct.TYPE_UNKNOWN {
				narrowed_base := _narrow_by_array_is_array(c, base, false)
				if narrowed_base == ct.TYPE_NEVER {
					return ct.TYPE_NEVER
				}
				if narrowed_base != base {
					sub_t, _ := ct.make_substitution_type(&c.store, base_tp, narrowed_base, false)
					return sub_t
				}
			}
		} else if tk_f == .Indexed_Access || tk_f == .Conditional {
			if base := get_base_constraint_type(c, t); base != ct.TYPE_NONE && base != t && base != ct.TYPE_UNKNOWN {
				narrowed_base := _narrow_by_array_is_array(c, base, false)
				if narrowed_base == ct.TYPE_NEVER {
					return ct.TYPE_NEVER
				}
				if narrowed_base != base {
					inter, _ := ct.make_intersection2(&c.store, t, narrowed_base)
					return inter
				}
			}
		}
		return t
	}

	// `assume_true == true`: keep mutable array/tuple constituents, narrow `readonly T[]`/`readonly [...]`
	// and `any`/`unknown`/`object`/`{}` to `any[]` (matching TS `Array.isArray(x): x is any[]`).
	tf := ct.store_flags(&c.store, t)
	if .Any in tf || .Unknown in tf {
		return make_array_type(c, ct.TYPE_ANY, false)
	}
	if ct.store_kind(&c.store, t) == .Union {
		u := ct.store_union(&c.store, t)
		if u == nil {
			return ct.TYPE_NEVER
		}
		snap_stack: [16]ct.Type_Id = ---
		snap, snap_heap := _stack_or_heap_copy(u.types, snap_stack[:], c.heap_alloc)
		defer if snap_heap {
			delete(snap, c.heap_alloc)
		}
		kept_stack: [16]ct.Type_Id = ---
		kept_buf, kept_heap := _stack_or_heap_alloc(ct.Type_Id, kept_stack[:], len(snap), c.heap_alloc)
		defer if kept_heap {
			delete(kept_buf, c.heap_alloc)
		}
		// Pass 1: strict array/tuple/supertype constituents (so `{ a: 1 } | string[]` narrows to `string[]`).
		kept_len := 0
		for m in snap {
			nm := _narrow_by_array_is_array(c, m, true, false)
			if nm != ct.TYPE_NEVER && kept_len < len(kept_buf) {
				kept_buf[kept_len] = nm
				kept_len += 1
			}
		}
		// Pass 2: if no member strictly matched and object-intersection fallback is enabled,
		// intersect non-primitive object members with `any[]` (e.g. `Record<string, unknown> | undefined` -> `Record<string, unknown> & any[]`).
		if kept_len == 0 && allow_obj_inter {
			for m in snap {
				nm := _narrow_by_array_is_array(c, m, true, true)
				if nm != ct.TYPE_NEVER && kept_len < len(kept_buf) {
					kept_buf[kept_len] = nm
					kept_len += 1
				}
			}
		}
		res, _ := ct.make_union(&c.store, kept_buf[:kept_len])
		return res
	}
	if is_at, is_ro := _is_array_or_tuple_with_readonly(c, t); is_at {
		return make_array_type(c, ct.TYPE_ANY, false) if is_ro else t
	}
	any_arr := make_array_type(c, ct.TYPE_ANY, false)
	tk_t := ct.store_kind(&c.store, t)
	if tk_t == .Type_Parameter || tk_t == .Substitution {
		base_tp := t
		if tk_t == .Substitution {
			if sub := ct.store_substitution(&c.store, t); sub != nil {
				base_tp = sub.base_type
			}
		}
		if base := get_base_constraint_type(c, t); base != ct.TYPE_NONE && base != t && base != ct.TYPE_UNKNOWN {
			narrowed_base := _narrow_by_array_is_array(c, base, true, allow_obj_inter)
			if narrowed_base == ct.TYPE_NEVER {
				return ct.TYPE_NEVER
			}
			if narrowed_base == base {
				return t
			}
			if !is_type_subtype_of(c, any_arr, base) {
				sub_t, _ := ct.make_substitution_type(&c.store, base_tp, narrowed_base, false)
				return sub_t
			}
		}
		inter, _ := ct.make_intersection2(&c.store, t, any_arr)
		return inter
	}
	if tk_t == .Indexed_Access || tk_t == .Conditional {
		if base := get_base_constraint_type(c, t); base != ct.TYPE_NONE && base != t && base != ct.TYPE_UNKNOWN {
			narrowed_base := _narrow_by_array_is_array(c, base, true, allow_obj_inter)
			if narrowed_base == ct.TYPE_NEVER {
				return ct.TYPE_NEVER
			}
			if narrowed_base == base {
				return t
			}
			inter, _ := ct.make_intersection2(&c.store, t, narrowed_base)
			return inter
		}
		inter, _ := ct.make_intersection2(&c.store, t, any_arr)
		return inter
	}
	if t == ct.TYPE_NON_PRIMITIVE_OBJECT || _is_empty_anonymous_object(c, t) || is_type_subtype_of(c, any_arr, t) {
		return any_arr
	}
	// Non-primitive object/intersection/mapped types (e.g. `Record<string, unknown>`) may still
	// be arrays at runtime: narrow to `t & any[]` (matching `tsgo` `narrowTypeByTypePredicate`),
	// while keeping primitives, `null`, `undefined`, and `void` as `never`.
	if allow_obj_inter && (tk_t == .Object || tk_t == .Intersection || tk_t == .Mapped) {
		inter, _ := ct.make_intersection2(&c.store, t, any_arr)
		return inter
	}
	return ct.TYPE_NEVER
}

@(private = "file", require_results)
_narrow_by_discriminant_array :: proc(
	c: ^Checker,
	t: ct.Type_Id,
	props: []str.Atom,
	assume_true: bool,
) -> ct.Type_Id {
	if ct.store_kind(&c.store, t) != .Union || len(props) == 0 {
		return t
	}
	u := ct.store_union(&c.store, t)
	if u == nil {
		return t
	}
	snap_stack: [16]ct.Type_Id = ---
	snap, snap_heap := _stack_or_heap_copy(u.types, snap_stack[:], c.heap_alloc)
	defer if snap_heap {
		delete(snap, c.heap_alloc)
	}
	kept_stack: [16]ct.Type_Id = ---
	kept_buf, kept_heap := _stack_or_heap_alloc(ct.Type_Id, kept_stack[:], len(snap), c.heap_alloc)
	defer if kept_heap {
		delete(kept_buf, c.heap_alloc)
	}
	kept_len := 0
	for m in snap {
		prop_t, found := _lookup_prop_chain_on_type(c, m, props)
		if !found {
			prop_t = ct.TYPE_UNDEFINED
		}
		if _narrow_by_array_is_array(c, prop_t, assume_true, false) != ct.TYPE_NEVER && kept_len < len(kept_buf) {
			kept_buf[kept_len] = m
			kept_len += 1
		}
	}
	if kept_len == 0 && assume_true {
		for m in snap {
			prop_t, found := _lookup_prop_chain_on_type(c, m, props)
			if !found {
				prop_t = ct.TYPE_UNDEFINED
			}
			if _narrow_by_array_is_array(c, prop_t, true, true) != ct.TYPE_NEVER && kept_len < len(kept_buf) {
				kept_buf[kept_len] = m
				kept_len += 1
			}
		}
	}
	res, _ := ct.make_union(&c.store, kept_buf[:kept_len])
	return res
}

@(private = "file", require_results)
_is_array_or_tuple_type :: proc(c: ^Checker, t: ct.Type_Id) -> bool {
	if ct.store_kind(&c.store, t) == .Tuple {
		return true
	}
	_, _, is_arr := get_array_element_type(c, t)
	return is_arr
}

@(private = "file", require_results)
_narrow_by_type_predicate :: proc(
	w: ^_Flow_Walk,
	t: ct.Type_Id,
	pred: ct.Type_Predicate_Info,
	call: ^ast.Call_Expr,
	assume_true: bool,
) -> ct.Type_Id {
	c := w.c
	if pred.type_id == ct.TYPE_NONE || pred.type_id == ct.TYPE_ERROR {
		return t
	}
	// Don't narrow from `any` if the predicate type is global `Object` or `Function` (matches `tsgo`).
	if (.Any in ct.store_flags(&c.store, t)) && (_is_global_object_interface(c, pred.type_id) || _is_global_function_interface(c, pred.type_id)) {
		return t
	}
	arg_expr: ast.Expr
	if pred.kind == .Identifier || pred.kind == .Asserts_Identifier {
		pidx := int(pred.param_index)
		if pidx < 0 || pidx >= len(call.arguments) {
			return t
		}
		ae, ok := ast.argument_as_expr(call.arguments[pidx])
		if !ok || ae == nil {
			return t
		}
		arg_expr = ae
	} else if pred.kind == .This || pred.kind == .Asserts_This {
		if sm, ok := ast.expr_without_parens(call.callee).(^ast.Static_Member_Expr); ok && sm != nil {
			arg_expr = sm.object
		} else {
			return t
		}
	} else {
		return t
	}

	cand := _unwrap_reference_candidate(arg_expr)
	cur_t := t
	arg_target := _extract_flow_target_for_walk(w, cand)
	if arg_target.valid && _flow_target_eq(w.target, arg_target) {
		return _get_narrowed_type(c, cur_t, pred.type_id, assume_true, false)
	}
	if c.opts.strict_null_checks && _optional_chain_contains_target(c, w.file_id, arg_expr, w.target) {
		if (assume_true && !_has_type_facts(c, pred.type_id, {.EQ_Undefined})) ||
			(!assume_true && _is_all_nullable(c, pred.type_id)) {
			cur_t = _get_adjusted_type_with_facts(c, cur_t, {.NE_Undefined_Or_Null})
		}
	}
	if !arg_target.valid {
		return cur_t
	}
	if disc_len, is_disc := _discriminant_prop_slice(w.target, arg_target); is_disc {
		props := arg_target.prop_chain[w.target.prop_len:disc_len]
		tk := ct.store_kind(&c.store, cur_t)
		if tk == .Union {
			u := ct.store_union(&c.store, cur_t)
			if u == nil {
				return cur_t
			}
			snap_stack: [16]ct.Type_Id = ---
			snap, snap_heap := _stack_or_heap_copy(u.types, snap_stack[:], c.heap_alloc)
			defer if snap_heap {
				delete(snap, c.heap_alloc)
			}
			kept_stack: [16]ct.Type_Id = ---
			kept_buf, kept_heap := _stack_or_heap_alloc(ct.Type_Id, kept_stack[:], len(snap), c.heap_alloc)
			defer if kept_heap {
				delete(kept_buf, c.heap_alloc)
			}
			kept_len := 0
			for m in snap {
				prop_t, found := _lookup_prop_chain_on_type(c, m, props)
				if !found {
					prop_t = ct.TYPE_UNDEFINED
				}
				if _get_narrowed_type(c, prop_t, pred.type_id, assume_true, false) != ct.TYPE_NEVER && kept_len < len(kept_buf) {
					kept_buf[kept_len] = m
					kept_len += 1
				}
			}
			res, _ := ct.make_union(&c.store, kept_buf[:kept_len])
			return res
		} else if _declared_type_is_union(c, w.declared_type) && (tk == .Object || tk == .Intersection || tk == .Tuple) {
			if prop_t, found := _lookup_prop_chain_on_type(c, cur_t, props); found {
				if _get_narrowed_type(c, prop_t, pred.type_id, assume_true, false) == ct.TYPE_NEVER {
					return ct.TYPE_NEVER
				}
			}
		}
	}
	return cur_t
}

// Narrow `t` by a predicate or `instanceof` candidate type `candidate`.
@(private = "file", require_results)
_get_narrowed_type :: proc(
	c: ^Checker,
	t, candidate: ct.Type_Id,
	assume_true: bool,
	check_derived: bool,
) -> ct.Type_Id {
	if !assume_true {
		if .Any in ct.store_flags(&c.store, t) {
			return t
		}
		if t == candidate {
			return ct.TYPE_NEVER
		}
		if ct.store_kind(&c.store, t) == .Union {
			u := ct.store_union(&c.store, t)
			if u == nil {
				return ct.TYPE_NEVER
			}
			snap_stack: [16]ct.Type_Id = ---
			snap, snap_heap := _stack_or_heap_copy(u.types, snap_stack[:], c.heap_alloc)
			defer if snap_heap {
				delete(snap, c.heap_alloc)
			}
			kept_stack: [16]ct.Type_Id = ---
			kept_buf, kept_heap := _stack_or_heap_alloc(ct.Type_Id, kept_stack[:], len(snap), c.heap_alloc)
			defer if kept_heap {
				delete(kept_buf, c.heap_alloc)
			}
			kept_len := 0
			for m in snap {
				nm := _get_narrowed_type(c, m, candidate, false, check_derived)
				if nm != ct.TYPE_NEVER && kept_len < len(kept_buf) {
					kept_buf[kept_len] = nm
					kept_len += 1
				}
			}
			res, _ := ct.make_union(&c.store, kept_buf[:kept_len])
			return res
		}
		if _is_excluded_in_false_branch(c, t, candidate, check_derived) {
			return ct.TYPE_NEVER
		}
		// Narrow constrained Type_Parameter / Substitution / Conditional in the false branch of
		// a type predicate by excluding `candidate` from its base constraint and intersecting back!
		tk := ct.store_kind(&c.store, t)
		if tk == .Type_Parameter || tk == .Substitution || tk == .Conditional {
			con := get_base_constraint_type(c, t)
			if con != ct.TYPE_NONE && con != t && con != ct.TYPE_UNKNOWN && con != ct.TYPE_ANY && con != ct.TYPE_ERROR {
				ncon := _get_narrowed_type(c, con, candidate, false, check_derived)
				if ncon == ct.TYPE_NEVER {
					return ct.TYPE_NEVER
				}
				if ncon != con {
					inter, _ := ct.make_intersection2(&c.store, t, ncon)
					return inter
				}
			}
		}
		return t
	}

	// `assume_true == true`
	tf := ct.store_flags(&c.store, t)
	if .Any in tf || .Unknown in tf {
		return candidate
	}
	if t == candidate {
		return candidate
	}
	if ct.store_kind(&c.store, t) == .Union {
		u := ct.store_union(&c.store, t)
		if u == nil {
			return ct.TYPE_NEVER
		}
		snap_stack: [16]ct.Type_Id = ---
		snap, snap_heap := _stack_or_heap_copy(u.types, snap_stack[:], c.heap_alloc)
		defer if snap_heap {
			delete(snap, c.heap_alloc)
		}
		kept_stack: [16]ct.Type_Id = ---
		kept_buf, kept_heap := _stack_or_heap_alloc(ct.Type_Id, kept_stack[:], len(snap), c.heap_alloc)
		defer if kept_heap {
			delete(kept_buf, c.heap_alloc)
		}
		kept_len := 0
		cand_is_empty_obj := _is_empty_anonymous_object(c, candidate) || candidate == ct.TYPE_NON_PRIMITIVE_OBJECT
		for m in snap {
			m_sub_cand := _is_type_derived_or_subtype(c, m, candidate, check_derived)
			cand_sub_m := _is_type_derived_or_subtype(c, candidate, m, check_derived)
			// Favor the asserted predicate type when narrowing an empty `{}` or `object` to a non-empty
			// weak/index/property object type (e.g. `object` narrowed by `is { id?: string }`, or
			// `{} | undefined` narrowed by `is Partial<User>` or `is Record<string, unknown>`).
			m_is_empty_or_non_prim := _is_empty_anonymous_object(c, m) || m == ct.TYPE_NON_PRIMITIVE_OBJECT
			if m_sub_cand && !(cand_sub_m && !cand_is_empty_obj && m_is_empty_or_non_prim) {
				if kept_len < len(kept_buf) {
					kept_buf[kept_len] = m
					kept_len += 1
				}
			} else if cand_sub_m {
				if kept_len < len(kept_buf) {
					kept_buf[kept_len] = candidate
					kept_len += 1
				}
			}
		}
		if kept_len > 0 {
			res, _ := ct.make_union(&c.store, kept_buf[:kept_len])
			return res
		}
	} else {
		t_sub_cand := _is_type_derived_or_subtype(c, t, candidate, check_derived)
		cand_sub_t := _is_type_derived_or_subtype(c, candidate, t, check_derived)
		t_is_empty_or_non_prim := _is_empty_anonymous_object(c, t) || t == ct.TYPE_NON_PRIMITIVE_OBJECT
		cand_is_empty_or_non_prim := _is_empty_anonymous_object(c, candidate) || candidate == ct.TYPE_NON_PRIMITIVE_OBJECT
		if t_sub_cand && !(cand_sub_t && !cand_is_empty_or_non_prim && t_is_empty_or_non_prim) {
			return t
		}
		if cand_sub_t {
			return candidate
		}
	}

	// Fallback: assignability or intersection.
	// Never replace a `Type_Parameter` with `candidate` via assignability (e.g.
	// `Record<any, any>` assignable to `T` via mapped-origin `any` value): preserve `T`
	// by falling through to `T & candidate` (matching `tsgo` `getNarrowedTypeWorker`).
	if ct.store_kind(&c.store, t) != .Type_Parameter && is_type_assignable_to(c, candidate, t) {
		return candidate
	}
	if is_type_assignable_to(c, t, candidate) {
		return t
	}
	if ct.store_kind(&c.store, t) == .Object {
		ensure_object_members_resolved(c, t)
	}
	if ct.store_kind(&c.store, candidate) == .Object {
		ensure_object_members_resolved(c, candidate)
	}
	inter, _ := ct.make_intersection2(&c.store, t, candidate)
	return inter
}

@(private = "file", require_results)
_is_excluded_in_false_branch :: proc(
	c: ^Checker,
	source, target: ct.Type_Id,
	check_derived: bool,
) -> bool {
	if source == target {
		return true
	}
	// Do NOT exclude `object` (`TYPE_NON_PRIMITIVE_OBJECT`) against a permissive-`any` index-signature
	// type such as `Record<PropertyKey, any>` (`{ [k: string]: any }`): `object` is only assignable
	// to such types via `any`, NOT a strict subtype!
	if .Non_Primitive in ct.store_flags(&c.store, source) {
		eff_t := target
		if ct.store_kind(&c.store, eff_t) == .Mapped && !could_contain_type_variables(c, eff_t) {
			if resolved := resolve_mapped_type(c, eff_t); resolved != ct.TYPE_NONE {
				eff_t = resolved
			}
		}
		if ct.store_kind(&c.store, eff_t) == .Object && !_is_global_object_interface(c, eff_t) {
			ensure_object_members_resolved(c, eff_t)
			if tobj := ct.store_object(&c.store, eff_t); tobj != nil &&
				(len(ct.object_index_infos(&c.store, tobj)) > 0 || len(ct.object_props(&c.store, tobj)) > 0 ||
					len(ct.object_call_sigs(&c.store, tobj)) > 0 || len(ct.object_construct_sigs(&c.store, tobj)) > 0) {
				return false
			}
		}
	}
	return _is_type_derived_or_subtype(c, source, target, check_derived)
}

@(private = "file", require_results)
_is_type_derived_or_subtype :: proc(
	c: ^Checker,
	source, target: ct.Type_Id,
	check_derived: bool,
) -> bool {
	if source == target {
		return true
	}
	if check_derived {
		if _is_primitive_for_instanceof(c, source) {
			return false
		}
		sh := ct.store_header(&c.store, source)
		if sh != nil && sh.kind == .Type_Parameter {
			if con := get_type_param_constraint(c, source); con != ct.TYPE_NONE && con != source {
				return _is_type_derived_or_subtype(c, con, target, true)
			}
		}
		// Unwrap `.Reference` shells (`ZodType<any, any, any>`) to their underlying class target
		// so nominal class hierarchy checks run instead of falling through to structural subtyping.
		src_cls := source
		if sh != nil && sh.kind == .Object && (.Reference in sh.object_flags) {
			if sobj := ct.store_object(&c.store, source); sobj != nil && sobj.target != ct.TYPE_NONE {
				src_cls = sobj.target
			}
		}
		th := ct.store_header(&c.store, target)
		tgt_cls := target
		if th != nil && th.kind == .Object && (.Reference in th.object_flags) {
			if tobj := ct.store_object(&c.store, target); tobj != nil && tobj.target != ct.TYPE_NONE {
				tgt_cls = tobj.target
			}
		}
		src_ch := ct.store_header(&c.store, src_cls)
		tgt_ch := ct.store_header(&c.store, tgt_cls)
		if src_ch != nil && tgt_ch != nil && tgt_ch.kind == .Object && (.Class in tgt_ch.object_flags) && tgt_ch.symbol != binder.SYMBOL_ID_NONE {
			if src_ch.kind == .Object && (.Class in src_ch.object_flags) && src_ch.symbol != binder.SYMBOL_ID_NONE {
				return _is_class_derived_from(c, src_ch.symbol, tgt_ch.symbol)
			}
			// Nominal check for `instanceof Class`: an anonymous object literal type `{ x: string }`
			// is NOT derived from `class E { x: string | undefined }` even if structurally assignable.
			if src_ch.kind == .Object && (.Anonymous in src_ch.object_flags) && src_ch.symbol == binder.SYMBOL_ID_NONE {
				return false
			}
		}
		if _is_global_object_interface(c, target) && sh != nil &&
			(sh.kind == .Object || sh.kind == .Tuple || (.Non_Primitive in sh.flags)) {
			return true
		}
	}
	// Any callable or constructable object type satisfies a `x is Function` type predicate,
	// whereas a non-callable object (even `{ [key: string]: any }`) is NEVER a `Function`!
	if !check_derived && _is_global_function_interface(c, target) {
		if _is_function_object_type(c, source) {
			return true
		}
		if sh := ct.store_header(&c.store, source); sh != nil && (sh.kind == .Object || sh.kind == .Intersection || sh.kind == .Tuple || sh.kind == .Mapped) {
			return false
		}
	}
	return is_type_subtype_of(c, source, target)
}

@(private = "file", require_results)
_is_global_object_interface :: proc(c: ^Checker, t: ct.Type_Id) -> bool {
	h := ct.store_header(&c.store, t)
	if h == nil || h.kind != .Object || h.symbol == binder.SYMBOL_ID_NONE {
		return false
	}
	_ensure_globals_cached(c)
	return c.global_object_sym != binder.SYMBOL_ID_NONE && h.symbol == c.global_object_sym
}

@(private = "file", require_results)
_is_global_function_interface :: proc(c: ^Checker, t: ct.Type_Id) -> bool {
	h := ct.store_header(&c.store, t)
	if h == nil || h.kind != .Object || h.symbol == binder.SYMBOL_ID_NONE {
		return false
	}
	_ensure_globals_cached(c)
	return c.global_function_sym != binder.SYMBOL_ID_NONE && h.symbol == c.global_function_sym
}

// =============================================================================
// Switch Clause Narrowing (Flow_Flag.Switch_Clause)
// =============================================================================

@(private = "package", require_results)
_get_type_at_switch_clause :: proc(
	w: ^_Flow_Walk,
	fn: binder.Flow_Node,
) -> Flow_Result {
	ant_res := _get_type_at_flow_node(w, binder.flow_node_antecedent(fn))
	if w.bailed || ant_res.type_id == ct.TYPE_NEVER || ant_res.type_id == ct.TYPE_SILENT_NEVER {
		return ant_res
	}
	if fn.node == syntax.NODE_ID_NONE || int(fn.node) >= len(w.f.nodes) {
		return ant_res
	}
	sw, is_sw := w.f.nodes[fn.node].(^ast.Switch_Stmt)
	if !is_sw || sw == nil {
		return ant_res
	}

	clause_start_u16, clause_end_u16 := binder.flow_switch_clause_range(fn)
	clause_start := int(clause_start_u16)
	clause_end := int(clause_end_u16)
	if clause_end > len(sw.cases) {
		clause_end = len(sw.cases)
	}
	if clause_start > clause_end {
		clause_start = clause_end
	}

	c := w.c
	t := ant_res.type_id
	disc := _unwrap_reference_candidate(sw.discriminant)

	// 1. `switch (true)`
	if bl, is_b := disc.(^ast.Boolean_Literal); is_b && bl != nil && bl.value {
		narrowed := _narrow_by_switch_on_true(w, t, sw, clause_start, clause_end)
		return Flow_Result{type_id = narrowed, incomplete = ant_res.incomplete}
	}

	// 2. `switch (typeof x)`
	if u, is_u := disc.(^ast.Unary_Expr); is_u && u != nil && u.op == .Typeof {
		op_target := _extract_flow_target_for_walk(w, _unwrap_reference_candidate(u.argument))
		if op_target.valid {
			if _flow_target_eq(w.target, op_target) {
				narrowed := _narrow_by_switch_typeof(c, t, sw, clause_start, clause_end)
				return Flow_Result{type_id = narrowed, incomplete = ant_res.incomplete}
			}
			if disc_len, is_disc := _discriminant_prop_slice(w.target, op_target); is_disc {
				narrowed := _narrow_by_discriminant_switch_typeof(c, t, op_target.prop_chain[w.target.prop_len:disc_len], sw, clause_start, clause_end)
				return Flow_Result{type_id = narrowed, incomplete = ant_res.incomplete}
			}
		}
		return ant_res
	}

	// 3. `switch (x)` or discriminated `switch (action.kind)` / destructured `switch (kind)`
	disc_target := _extract_flow_target_for_walk(w, disc)
	if !disc_target.valid {
		return ant_res
	}
	if _flow_target_eq(w.target, disc_target) {
		narrowed := _narrow_by_switch_discriminant(c, w.file_id, t, sw, clause_start, clause_end)
		return Flow_Result{type_id = narrowed, incomplete = ant_res.incomplete}
	}
	if disc_len, is_disc := _discriminant_prop_slice(w.target, disc_target); is_disc {
		narrowed := _narrow_by_discriminant_switch(c, w.file_id, t, disc_target.prop_chain[w.target.prop_len:disc_len], sw, clause_start, clause_end)
		return Flow_Result{type_id = narrowed, incomplete = ant_res.incomplete}
	}

	return ant_res
}

@(private = "file", require_results)
_narrow_by_switch_discriminant :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	t: ct.Type_Id,
	sw: ^ast.Switch_Stmt,
	clause_start, clause_end: int,
) -> ct.Type_Id {
	has_default := clause_start == clause_end
	clause_count := max(clause_end - clause_start, 0)
	case_stack: [16]ct.Type_Id = ---
	case_buf, case_heap := _stack_or_heap_alloc(ct.Type_Id, case_stack[:], clause_count, c.heap_alloc)
	defer if case_heap {
		delete(case_buf, c.heap_alloc)
	}
	case_len := 0

	for i in clause_start ..< clause_end {
		cs := sw.cases[i]
		if cs == nil {
			continue
		}
		if cs.test == nil {
			has_default = true
			continue
		}
		ct_t := _eval_flow_expr_type(c, file_id, cs.test)
		nt := _narrow_type_by_equality_type(c, t, .Strict_Equality, ct_t, true)
		if nt != ct.TYPE_NEVER && case_len < len(case_buf) {
			case_buf[case_len] = nt
			case_len += 1
		}
	}

	case_union := ct.TYPE_NEVER
	if case_len > 0 {
		case_union, _ = ct.make_union(&c.store, case_buf[:case_len])
	}
	if !has_default {
		return case_union
	}

	// Default (or implicit bypass): exclude all handled unit case types!
	default_t := t
	for cs in sw.cases {
		if cs == nil || cs.test == nil {
			continue
		}
		ct_t := _eval_flow_expr_type(c, file_id, cs.test)
		default_t = _narrow_type_by_equality_type(c, default_t, .Strict_Inequality, ct_t, true)
		if default_t == ct.TYPE_NEVER {
			break
		}
	}

	if case_union == ct.TYPE_NEVER {
		return default_t
	}
	if default_t == ct.TYPE_NEVER {
		return case_union
	}
	res, _ := ct.make_union2(&c.store, case_union, default_t)
	return res
}

@(private = "file", require_results)
_narrow_by_discriminant_switch :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	t: ct.Type_Id,
	props: []str.Atom,
	sw: ^ast.Switch_Stmt,
	clause_start, clause_end: int,
) -> ct.Type_Id {
	if ct.store_kind(&c.store, t) != .Union || len(props) == 0 {
		return t
	}
	u := ct.store_union(&c.store, t)
	if u == nil {
		return t
	}
	snap_stack: [16]ct.Type_Id = ---
	snap, snap_heap := _stack_or_heap_copy(u.types, snap_stack[:], c.heap_alloc)
	defer if snap_heap {
		delete(snap, c.heap_alloc)
	}

	kept_stack: [16]ct.Type_Id = ---
	kept_buf, kept_heap := _stack_or_heap_alloc(ct.Type_Id, kept_stack[:], len(snap), c.heap_alloc)
	defer if kept_heap {
		delete(kept_buf, c.heap_alloc)
	}
	kept_len := 0
	for m in snap {
		prop_t, found := _lookup_prop_chain_on_type(c, m, props)
		if !found {
			prop_t = ct.TYPE_UNDEFINED
		}
		if _narrow_by_switch_discriminant(c, file_id, prop_t, sw, clause_start, clause_end) != ct.TYPE_NEVER && kept_len < len(kept_buf) {
			kept_buf[kept_len] = m
			kept_len += 1
		}
	}
	res, _ := ct.make_union(&c.store, kept_buf[:kept_len])
	return res
}

@(private = "file", require_results)
_narrow_by_switch_typeof :: proc(
	c: ^Checker,
	t: ct.Type_Id,
	sw: ^ast.Switch_Stmt,
	clause_start, clause_end: int,
) -> ct.Type_Id {
	has_default := clause_start == clause_end
	clause_count := max(clause_end - clause_start, 0)
	parts_stack: [16]ct.Type_Id = ---
	parts_buf, parts_heap := _stack_or_heap_alloc(ct.Type_Id, parts_stack[:], clause_count, c.heap_alloc)
	defer if parts_heap {
		delete(parts_buf, c.heap_alloc)
	}
	parts_len := 0

	// Subtract earlier switch cases (`0 ..< clause_start`) so duplicate or shadowed cases narrow to `never`!
	rem_t := t
	for j in 0 ..< clause_start {
		prev_cs := sw.cases[j]
		if prev_cs == nil || prev_cs.test == nil {
			continue
		}
		if prev_str, ok := _extract_string_literal_text(prev_cs.test); ok {
			rem_t = _narrow_type_by_typeof_name(c, rem_t, prev_str, false)
		}
	}

	for i in clause_start ..< clause_end {
		cs := sw.cases[i]
		if cs == nil {
			continue
		}
		if cs.test == nil {
			has_default = true
			continue
		}
		if lit_str, ok := _extract_string_literal_text(cs.test); ok {
			nt := _narrow_type_by_typeof_name(c, rem_t, lit_str, true)
			if nt != ct.TYPE_NEVER && parts_len < len(parts_buf) {
				parts_buf[parts_len] = nt
				parts_len += 1
			}
		} else {
			return t
		}
	}

	case_union := ct.TYPE_NEVER
	if parts_len > 0 {
		case_union, _ = ct.make_union(&c.store, parts_buf[:parts_len])
	}
	if !has_default {
		return case_union
	}

	default_t := t
	for cs in sw.cases {
		if cs == nil || cs.test == nil {
			continue
		}
		if lit_str, ok := _extract_string_literal_text(cs.test); ok {
			default_t = _narrow_type_by_typeof_name(c, default_t, lit_str, false)
		}
	}
	if case_union == ct.TYPE_NEVER {
		return default_t
	}
	if default_t == ct.TYPE_NEVER {
		return case_union
	}
	res, _ := ct.make_union2(&c.store, case_union, default_t)
	return res
}

@(private = "file", require_results)
_narrow_by_discriminant_switch_typeof :: proc(
	c: ^Checker,
	t: ct.Type_Id,
	props: []str.Atom,
	sw: ^ast.Switch_Stmt,
	clause_start, clause_end: int,
) -> ct.Type_Id {
	if ct.store_kind(&c.store, t) != .Union || len(props) == 0 {
		return t
	}
	u := ct.store_union(&c.store, t)
	if u == nil {
		return t
	}
	snap_stack: [16]ct.Type_Id = ---
	snap, snap_heap := _stack_or_heap_copy(u.types, snap_stack[:], c.heap_alloc)
	defer if snap_heap {
		delete(snap, c.heap_alloc)
	}
	kept_stack: [16]ct.Type_Id = ---
	kept_buf, kept_heap := _stack_or_heap_alloc(ct.Type_Id, kept_stack[:], len(snap), c.heap_alloc)
	defer if kept_heap {
		delete(kept_buf, c.heap_alloc)
	}
	kept_len := 0
	for m in snap {
		prop_t, found := _lookup_prop_chain_on_type(c, m, props)
		if !found {
			prop_t = ct.TYPE_UNDEFINED
		}
		if _narrow_by_switch_typeof(c, prop_t, sw, clause_start, clause_end) != ct.TYPE_NEVER && kept_len < len(kept_buf) {
			kept_buf[kept_len] = m
			kept_len += 1
		}
	}
	res, _ := ct.make_union(&c.store, kept_buf[:kept_len])
	return res
}

@(private = "file", require_results)
_narrow_by_switch_on_true :: proc(
	w: ^_Flow_Walk,
	t: ct.Type_Id,
	sw: ^ast.Switch_Stmt,
	clause_start, clause_end: int,
) -> ct.Type_Id {
	has_default := clause_start == clause_end
	cur := t
	for i in 0 ..< clause_start {
		if cs := sw.cases[i]; cs != nil && cs.test != nil {
			cur = _narrow_type(w, cur, cs.test, false)
		}
	}
	for i in clause_start ..< clause_end {
		if cs := sw.cases[i]; cs != nil && cs.test == nil {
			has_default = true
		}
	}
	if has_default {
		for i in clause_end ..< len(sw.cases) {
			if cs := sw.cases[i]; cs != nil && cs.test != nil {
				cur = _narrow_type(w, cur, cs.test, false)
			}
		}
		return cur
	}
	clause_count := max(clause_end - clause_start, 0)
	parts_stack: [16]ct.Type_Id = ---
	parts_buf, parts_heap := _stack_or_heap_alloc(ct.Type_Id, parts_stack[:], clause_count, w.c.heap_alloc)
	defer if parts_heap {
		delete(parts_buf, w.c.heap_alloc)
	}
	parts_len := 0
	for i in clause_start ..< clause_end {
		if cs := sw.cases[i]; cs != nil && cs.test != nil {
			nt := _narrow_type(w, cur, cs.test, true)
			if nt != ct.TYPE_NEVER && parts_len < len(parts_buf) {
				parts_buf[parts_len] = nt
				parts_len += 1
			}
		}
	}
	res, _ := ct.make_union(&w.c.store, parts_buf[:parts_len])
	return res
}

// Return true iff `sw` exhaustively covers all possible values of its discriminant.
@(private = "package", require_results)
_is_exhaustive_switch :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	sw: ^ast.Switch_Stmt,
) -> bool {
	if sw == nil || len(sw.cases) == 0 {
		return false
	}
	for cs in sw.cases {
		if cs != nil && cs.test == nil {
			return true
		}
	}
	disc := _unwrap_reference_candidate(sw.discriminant)

	// `switch (typeof x)` exhaustive check.
	if u, is_u := disc.(^ast.Unary_Expr); is_u && u != nil && u.op == .Typeof {
		op_t := _eval_flow_expr_type(c, file_id, u.argument)
		if op_t == ct.TYPE_NONE || op_t == ct.TYPE_ANY || op_t == ct.TYPE_ERROR {
			return false
		}
		seen_typeof_mask: u8 = 0
		rem := op_t
		for cs in sw.cases {
			if cs == nil || cs.test == nil {
				continue
			}
			lit_str, ok := _extract_string_literal_text(cs.test)
			if !ok {
				return false
			}
			switch lit_str {
			case "string":
				seen_typeof_mask |= 1 << 0
			case "number":
				seen_typeof_mask |= 1 << 1
			case "bigint":
				seen_typeof_mask |= 1 << 2
			case "boolean":
				seen_typeof_mask |= 1 << 3
			case "symbol":
				seen_typeof_mask |= 1 << 4
			case "undefined":
				seen_typeof_mask |= 1 << 5
			case "object":
				seen_typeof_mask |= 1 << 6
			case "function":
				seen_typeof_mask |= 1 << 7
			}
			rem = _narrow_type_by_typeof_name(c, rem, lit_str, false)
		}
		if seen_typeof_mask == 0xFF {
			return true
		}
		return rem == ct.TYPE_NEVER
	}

	disc_t := _eval_flow_expr_type(c, file_id, disc)
	if disc_t == ct.TYPE_NONE || disc_t == ct.TYPE_ANY || disc_t == ct.TYPE_UNKNOWN || disc_t == ct.TYPE_ERROR {
		return false
	}
	if !_is_finite_unit_type(c, disc_t) {
		return false
	}
	rem := disc_t
	for cs in sw.cases {
		if cs == nil || cs.test == nil {
			continue
		}
		ct_t := _eval_flow_expr_type(c, file_id, cs.test)
		if !ct.is_unit_type(&c.store, ct_t) {
			return false
		}
		rem = _narrow_type_by_equality_type(c, rem, .Strict_Inequality, ct_t, true)
	}
	return rem == ct.TYPE_NEVER
}

@(private = "file", require_results)
_is_finite_unit_type :: proc(c: ^Checker, t: ct.Type_Id) -> bool {
	if t == ct.TYPE_BOOLEAN || ct.is_unit_type(&c.store, t) {
		return true
	}
	if ct.store_kind(&c.store, t) == .Union {
		u := ct.store_union(&c.store, t)
		if u == nil || len(u.types) == 0 {
			return false
		}
		for m in u.types {
			if m != ct.TYPE_BOOLEAN && !ct.is_unit_type(&c.store, m) {
				return false
			}
		}
		return true
	}
	return false
}

// =============================================================================
// Type Facts Computation
// =============================================================================

@(private = "package", require_results)
_get_adjusted_type_with_facts :: proc(
	c: ^Checker,
	t: ct.Type_Id,
	facts: _Type_Facts,
) -> ct.Type_Id {
	if t == ct.TYPE_UNKNOWN && c.opts.strict_null_checks {
		// Expand `unknown` -> `{} | null | undefined`, filter, and recombine if all 3 remain.
		parts := [3]ct.Type_Id{ct.TYPE_EMPTY_OBJECT, ct.TYPE_NULL, ct.TYPE_UNDEFINED}
		kept: [dynamic; 3]ct.Type_Id
		for p in parts {
			if _has_type_facts(c, p, facts) {
				append(&kept, p)
			}
		}
		if len(kept) == 3 {
			return ct.TYPE_UNKNOWN
		}
		res, _ := ct.make_union(&c.store, kept[:])
		return res
	}
	if t == ct.TYPE_BOOLEAN {
		has_t := _has_type_facts(c, ct.TYPE_TRUE, facts)
		has_f := _has_type_facts(c, ct.TYPE_FALSE, facts)
		if has_t && has_f {
			return ct.TYPE_BOOLEAN
		}
		if has_t {
			return ct.TYPE_TRUE
		}
		if has_f {
			return ct.TYPE_FALSE
		}
		return ct.TYPE_NEVER
	}
	if ct.store_kind(&c.store, t) == .Union {
		u := ct.store_union(&c.store, t)
		if u == nil {
			return ct.TYPE_NEVER
		}
		snap_stack: [16]ct.Type_Id = ---
		snap, snap_heap := _stack_or_heap_copy(u.types, snap_stack[:], c.heap_alloc)
		defer if snap_heap {
			delete(snap, c.heap_alloc)
		}
		kept_stack: [16]ct.Type_Id = ---
		kept_buf, kept_heap := _stack_or_heap_alloc(ct.Type_Id, kept_stack[:], len(snap), c.heap_alloc)
		defer if kept_heap {
			delete(kept_buf, c.heap_alloc)
		}
		kept_len := 0
		for m in snap {
			nm := _get_adjusted_type_with_facts(c, m, facts)
			if nm != ct.TYPE_NEVER && kept_len < len(kept_buf) {
				kept_buf[kept_len] = nm
				kept_len += 1
			}
		}
		res, _ := ct.make_union(&c.store, kept_buf[:kept_len])
		return res
	}
	tk := ct.store_kind(&c.store, t)
	if tk == .Index {
		key_con, _ := ct.make_union(&c.store, []ct.Type_Id{ct.TYPE_STRING, ct.TYPE_NUMBER, ct.TYPE_ES_SYMBOL})
		narrowed_con := _get_adjusted_type_with_facts(c, key_con, facts)
		if narrowed_con == ct.TYPE_NEVER {
			return ct.TYPE_NEVER
		}
		if narrowed_con != key_con {
			sub_t, _ := ct.make_substitution_type(&c.store, t, narrowed_con, false)
			return sub_t
		}
		return t
	}
	if tk == .Conditional {
		bc := get_base_constraint_type(c, t)
		if bc != ct.TYPE_NONE && bc != t && bc != ct.TYPE_UNKNOWN && bc != ct.TYPE_ANY && bc != ct.TYPE_ERROR {
			nb := _get_adjusted_type_with_facts(c, bc, facts)
			if nb == ct.TYPE_NEVER {
				return ct.TYPE_NEVER
			}
			if nb != bc {
				inter, _ := ct.make_intersection2(&c.store, t, nb)
				return inter
			}
			return t
		}
	}
	if tk == .Type_Parameter || tk == .Substitution || tk == .Indexed_Access {
		base_tp := t
		if tk == .Substitution {
			if sub := ct.store_substitution(&c.store, t); sub != nil {
				base_tp = sub.base_type
			}
		}
		con := get_base_constraint_type(c, t)
		if con != ct.TYPE_NONE && con != t && con != ct.TYPE_UNKNOWN {
			narrowed_con := _get_adjusted_type_with_facts(c, con, facts)
			if narrowed_con == ct.TYPE_NEVER {
				return ct.TYPE_NEVER
			}
			if narrowed_con != con {
				sub_t, _ := ct.make_substitution_type(&c.store, base_tp, narrowed_con, false)
				return sub_t
			}
			return t
		}
		if (tk == .Type_Parameter || tk == .Substitution) && c.opts.strict_null_checks {
			narrowed_unk := _get_adjusted_type_with_facts(c, ct.TYPE_UNKNOWN, facts)
			if narrowed_unk != ct.TYPE_UNKNOWN && narrowed_unk != ct.TYPE_NEVER {
				// For `!= null` / truthiness (`narrowed_unk == {}`), preserve `.Substitution(T, {})`
				// so `for..in` over narrowed `T | null | undefined` keeps generic `keyof T` indexing
				// while `relater` still treats `Substitution(T, {}) <: T & {}` (`NonNullable<T>`).
				// For `!== undefined` (`{} | null`) and `!== null` (`{} | undefined`), intersect
				// directly (`U & ({} | null)`) so union distribution and assignability match `tsgo`!
				if narrowed_unk == ct.TYPE_EMPTY_OBJECT {
					sub_t, _ := ct.make_substitution_type(&c.store, base_tp, narrowed_unk, false)
					return sub_t
				}
				inter, _ := ct.make_intersection2(&c.store, base_tp, narrowed_unk)
				return inter
			}
		}
	}
	if _has_type_facts(c, t, facts) {
		return t
	}
	return ct.TYPE_NEVER
}

@(private = "file", require_results)
_has_type_facts :: proc(c: ^Checker, t: ct.Type_Id, mask: _Type_Facts) -> bool {
	return (_get_type_facts(c, t) & mask) != {}
}

@(private = "file", require_results)
_get_type_facts :: proc(c: ^Checker, t_in: ct.Type_Id) -> _Type_Facts {
	t := t_in
	h := ct.store_header(&c.store, t)
	if h == nil {
		return _FACTS_ALL
	}
	strict := c.opts.strict_null_checks

	if h.kind == .Index {
		key_con, _ := ct.make_union(&c.store, []ct.Type_Id{ct.TYPE_STRING, ct.TYPE_NUMBER, ct.TYPE_ES_SYMBOL})
		return _get_type_facts(c, key_con)
	}
	if h.kind == .Type_Parameter {
		if con := get_type_param_constraint(c, t); con != ct.TYPE_NONE {
			return _get_type_facts(c, con)
		}
		return _FACTS_ALL
	}
	if h.kind == .Substitution {
		if sub := ct.store_substitution(&c.store, t); sub != nil {
			if sub.constraint != ct.TYPE_NONE && sub.constraint != ct.TYPE_UNKNOWN {
				return _get_type_facts(c, sub.constraint)
			}
			return _get_type_facts(c, sub.base_type)
		}
		return _FACTS_ALL
	}
	if h.kind == .Intersection {
		inter := ct.store_intersection(&c.store, t)
		if inter == nil || len(inter.types) == 0 {
			return _FACTS_ALL
		}
		has_prim := ct.type_contains_flag(&c.store, t, ct.TYPE_FLAGS_PRIMITIVE)
		snap_stack: [16]ct.Type_Id = ---
		snap, snap_heap := _stack_or_heap_copy(inter.types, snap_stack[:], c.heap_alloc)
		defer if snap_heap {
			delete(snap, c.heap_alloc)
		}
		anded := _FACTS_ALL
		for m in snap {
			if has_prim && (.Object in ct.store_flags(&c.store, m)) {
				continue
			}
			anded &= _get_type_facts(c, m)
		}
		return anded
	}
	if h.kind == .Union {
		u := ct.store_union(&c.store, t)
		if u == nil {
			return {}
		}
		snap_stack: [16]ct.Type_Id = ---
		snap, snap_heap := _stack_or_heap_copy(u.types, snap_stack[:], c.heap_alloc)
		defer if snap_heap {
			delete(snap, c.heap_alloc)
		}
		ored: _Type_Facts
		for m in snap {
			ored |= _get_type_facts(c, m)
		}
		return ored
	}

	f := h.flags
	if .Never in f {
		return {}
	}
	if .Any in f || .Unknown in f || .Error_Flag in f {
		return _FACTS_ALL
	}
	if .Undefined in f || .Void in f {
		return _FACTS_ALL_TYPEOF_NE | {.EQ_Undefined, .EQ_Undefined_Or_Null, .NE_Null, .Falsy}
	}
	if .Null in f {
		// In JS, `typeof null === "object"`, so `null` has Typeof_EQ_Object and LACKS Typeof_NE_Object!
		return (_FACTS_ALL_TYPEOF_NE - {.Typeof_NE_Object}) | {.Typeof_EQ_Object, .EQ_Null, .EQ_Undefined_Or_Null, .NE_Undefined, .Falsy}
	}
	if .String in f || .String_Mapping in f {
		base := (_FACTS_ALL_TYPEOF_NE - {.Typeof_NE_String}) | {.Typeof_EQ_String} | _FACTS_NON_NULLISH
		return (base | {.Truthy, .Falsy}) if strict else (base | _FACTS_NULLISH_LOOSE | {.Truthy})
	}
	if .String_Literal in f || .Template_Literal in f {
		base := (_FACTS_ALL_TYPEOF_NE - {.Typeof_NE_String}) | {.Typeof_EQ_String} | _FACTS_NON_NULLISH
		is_empty := false
		if lit := ct.store_literal(&c.store, t); lit != nil {
			is_empty = len(lit.raw_text) == 0
		}
		if is_empty {
			return (base | {.Falsy}) if strict else (base | _FACTS_NULLISH_LOOSE)
		}
		return (base | {.Truthy}) if strict else (base | _FACTS_NULLISH_LOOSE | {.Truthy})
	}
	if .Number in f || .Enum in f {
		base := (_FACTS_ALL_TYPEOF_NE - {.Typeof_NE_Number}) | {.Typeof_EQ_Number} | _FACTS_NON_NULLISH
		return (base | {.Truthy, .Falsy}) if strict else (base | _FACTS_NULLISH_LOOSE | {.Truthy})
	}
	if .Number_Literal in f {
		base := (_FACTS_ALL_TYPEOF_NE - {.Typeof_NE_Number}) | {.Typeof_EQ_Number} | _FACTS_NON_NULLISH
		is_zero := false
		if lit := ct.store_literal(&c.store, t); lit != nil {
			is_zero = lit.num_val == 0 || math.is_nan(lit.num_val)
		}
		if is_zero {
			return (base | {.Falsy}) if strict else (base | _FACTS_NULLISH_LOOSE)
		}
		return (base | {.Truthy}) if strict else (base | _FACTS_NULLISH_LOOSE | {.Truthy})
	}
	if .BigInt in f {
		base := (_FACTS_ALL_TYPEOF_NE - {.Typeof_NE_BigInt}) | {.Typeof_EQ_BigInt} | _FACTS_NON_NULLISH
		return (base | {.Truthy, .Falsy}) if strict else (base | _FACTS_NULLISH_LOOSE | {.Truthy})
	}
	if .BigInt_Literal in f {
		base := (_FACTS_ALL_TYPEOF_NE - {.Typeof_NE_BigInt}) | {.Typeof_EQ_BigInt} | _FACTS_NON_NULLISH
		is_zero := false
		if lit := ct.store_literal(&c.store, t); lit != nil {
			is_zero = lit.raw_text == "0" || lit.raw_text == "-0"
		}
		if is_zero {
			return (base | {.Falsy}) if strict else (base | _FACTS_NULLISH_LOOSE)
		}
		return (base | {.Truthy}) if strict else (base | _FACTS_NULLISH_LOOSE | {.Truthy})
	}
	if .Boolean in f {
		base := (_FACTS_ALL_TYPEOF_NE - {.Typeof_NE_Boolean}) | {.Typeof_EQ_Boolean} | _FACTS_NON_NULLISH
		return (base | {.Truthy, .Falsy}) if strict else (base | _FACTS_NULLISH_LOOSE | {.Truthy})
	}
	if .Boolean_Literal in f {
		base := (_FACTS_ALL_TYPEOF_NE - {.Typeof_NE_Boolean}) | {.Typeof_EQ_Boolean} | _FACTS_NON_NULLISH
		is_true := t == ct.TYPE_TRUE
		if lit := ct.store_literal(&c.store, t); lit != nil {
			is_true = lit.bool_val
		}
		if is_true {
			return (base | {.Truthy}) if strict else (base | _FACTS_NULLISH_LOOSE | {.Truthy})
		}
		return (base | {.Falsy}) if strict else (base | _FACTS_NULLISH_LOOSE)
	}
	if (f & ct.TYPE_FLAGS_ES_SYMBOL_LIKE) != {} {
		base := (_FACTS_ALL_TYPEOF_NE - {.Typeof_NE_Symbol}) | {.Typeof_EQ_Symbol} | _FACTS_NON_NULLISH | {.Truthy}
		return base if strict else (base | _FACTS_NULLISH_LOOSE)
	}
	if .Non_Primitive in f {
		base := (_FACTS_ALL_TYPEOF_NE - {.Typeof_NE_Object, .Typeof_NE_Host_Object}) | {.Typeof_EQ_Object, .Typeof_EQ_Host_Object} | _FACTS_NON_NULLISH | {.Truthy}
		return base if strict else (base | _FACTS_NULLISH_LOOSE)
	}
	if .Object in f {
		if _is_empty_anonymous_object(c, t) {
			return (_FACTS_ALL - {.EQ_Undefined, .EQ_Null, .EQ_Undefined_Or_Null}) if strict else _FACTS_ALL
		}
		if _is_function_object_type(c, t) {
			base := (_FACTS_ALL_TYPEOF_NE - {.Typeof_NE_Function, .Typeof_NE_Host_Object}) | {.Typeof_EQ_Function, .Typeof_EQ_Host_Object} | _FACTS_NON_NULLISH | {.Truthy}
			return base if strict else (base | _FACTS_NULLISH_LOOSE)
		}
		base := (_FACTS_ALL_TYPEOF_NE - {.Typeof_NE_Object, .Typeof_NE_Host_Object}) | {.Typeof_EQ_Object, .Typeof_EQ_Host_Object} | _FACTS_NON_NULLISH | {.Truthy}
		return base if strict else (base | _FACTS_NULLISH_LOOSE)
	}
	return _FACTS_ALL
}

@(private = "file", require_results)
_is_empty_anonymous_object :: proc(c: ^Checker, t: ct.Type_Id) -> bool {
	if t == ct.TYPE_EMPTY_OBJECT {
		return true
	}
	h := ct.store_header(&c.store, t)
	if h == nil || h.kind != .Object || .Anonymous not_in h.object_flags {
		return false
	}
	ensure_object_members_resolved(c, t)
	obj := ct.store_object(&c.store, t)
	if obj == nil {
		return false
	}
	return len(ct.object_props(&c.store, obj)) == 0 && len(ct.object_call_sigs(&c.store, obj)) == 0 && len(ct.object_construct_sigs(&c.store, obj)) == 0 && len(ct.object_index_infos(&c.store, obj)) == 0
}

@(private = "file", require_results)
_is_function_object_type :: proc(c: ^Checker, t: ct.Type_Id) -> bool {
	h := ct.store_header(&c.store, t)
	if h == nil {
		return false
	}
	if h.kind == .Intersection {
		if inter := ct.store_intersection(&c.store, t); inter != nil {
			for m in inter.types {
				if _is_function_object_type(c, m) {
					return true
				}
			}
		}
		return false
	}
	if h.kind != .Object {
		return false
	}
	_ensure_globals_cached(c)
	if c.global_function_sym != binder.SYMBOL_ID_NONE && h.symbol == c.global_function_sym {
		return true
	}
	ensure_object_members_resolved(c, t)
	obj := ct.store_object(&c.store, t)
	if obj == nil {
		return false
	}
	return len(ct.object_call_sigs(&c.store, obj)) > 0 || len(ct.object_construct_sigs(&c.store, obj)) > 0
}

@(private = "file", require_results)
_is_all_nullable :: proc "contextless" (c: ^Checker, t: ct.Type_Id) -> bool {
	if (ct.store_flags(&c.store, t) & ct.TYPE_FLAGS_NULLABLE) != {} {
		return true
	}
	if ct.store_kind(&c.store, t) == .Union {
		u := ct.store_union(&c.store, t)
		if u == nil || len(u.types) == 0 {
			return false
		}
		for m in u.types {
			if (ct.store_flags(&c.store, m) & ct.TYPE_FLAGS_NULLABLE) == {} {
				return false
			}
		}
		return true
	}
	return false
}

