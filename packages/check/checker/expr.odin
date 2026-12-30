#+vet explicit-allocators
// Expression type-checking entry point, identifiers, templates, super/this/TDZ, and operators.
package checker

import "mimir:ast"
import "mimir:diag"
import sp "mimir:span"
import "mimir:str"
import "mimir:syntax"
import binder "mimir_check:binder"
import ct "mimir_check:types"

// =============================================================================
// Public Expression Type-Checking Entry Point
// =============================================================================

// Type-check `expr` in `file_id` under optional `contextual` target type, caching the
// resulting `ct.Type_Id` in `c.node_types[file_id][id]`.
@(require_results)
check_expr :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	expr: ast.Expr,
	contextual: ct.Type_Id = ct.TYPE_NONE,
) -> ct.Type_Id {
	if c == nil || expr == nil || c.oom || c.file_aborted || c.store.budget_exceeded {
		return ct.TYPE_ERROR
	}
	id := ast.expr_id(expr)
	// Return cached result when no new contextual type can alter the expression's type.
	// Note: expressions that emitted diagnostics are NOT cached, so speculative probe
	// rollbacks never suppress real diagnostics on subsequent passes!
	if !c.in_const_context {
		if contextual == ct.TYPE_NONE || !_expr_uses_contextual_type(expr) {
			if cached := _get_cached_node_type(c, file_id, id); cached != ct.TYPE_NONE {
				return cached
			}
		} else if call_e, is_call := expr.(^ast.Call_Expr); is_call && call_e != nil {
			if cached := _get_cached_node_type(c, file_id, id); cached != ct.TYPE_NONE {
				if _can_reuse_cached_call_expr(c, call_e, cached, contextual) {
					return cached
				}
			}
		}
	}

	// Reset per-expression instantiation budget on top-level entry ONLY (matching tsgo checkExpressionEx —
	// NEVER reset mid-instantiation or inside an active probe budget, nor on exit!).
	if c.instantiation_depth == 0 && c.relater.probe_inst_limit == 0 {
		c.instantiation_count = 0
		if c.overload_probe_depth == 0 {
			c.stmt_overload_probes = 0
		}
	}

	save_ctx := c.contextual_type
	save_const := c.in_const_context
	c.contextual_type = contextual
	if !save_const && c.store.has_const_type_param && contextual >= ct.TYPE_FIRST_DYNAMIC {
		if ch := ct.store_header(&c.store, contextual); ch != nil &&
			ch.kind != .Object && ch.kind != .Literal && ch.kind != .Template_Literal && ch.kind != .Intrinsic &&
			!((.Contains_Type_Variables_Computed in ch.object_flags) && (.Contains_Type_Variables not_in ch.object_flags)) &&
			_is_valid_const_assertion_arg(expr) &&
			could_contain_type_variables(c, contextual) &&
			_is_const_contextual_type(c, contextual, 0) {
			c.in_const_context = true
		}
	}
	defer {
		c.contextual_type = save_ctx
		c.in_const_context = save_const
	}

	diags_before := len(c.diags.items) if c.diags != nil else 0
	res := _check_expr_inner(c, file_id, expr, contextual)
	if res == ct.TYPE_NONE {
		res = ct.TYPE_ANY
	}
	if c.flow_state.eval_depth == 0 && ((c.diags != nil && len(c.diags.items) == diags_before) || (c.diags == nil && (!c.has_diag_bag || _should_suppress_diags_for_file(c, file_id)))) {
		_cache_node_type(c, file_id, id, res)
	}
	return res
}

@(private = "file", require_results)
_expr_uses_contextual_type :: proc "contextless" (expr: ast.Expr) -> bool {
	#partial switch e in expr {
	case ^ast.Paren_Expr, ^ast.Array_Expr, ^ast.Object_Expr, ^ast.Function_Node,
	     ^ast.Arrow_Function_Expr, ^ast.Template_Literal, ^ast.Call_Expr, ^ast.New_Expr,
	     ^ast.Logical_Expr, ^ast.Conditional_Expr, ^ast.Sequence_Expr,
	     ^ast.Await_Expr, ^ast.Yield_Expr,
	     ^ast.Ts_As_Expr, ^ast.Ts_Type_Assertion, ^ast.Ts_Non_Null_Expr:
		return true
	}
	return false
}

@(private = "file", require_results)
_call_has_context_sensitive_args :: proc "contextless" (e: ^ast.Call_Expr) -> bool {
	if e == nil {
		return false
	}
	for arg in e.arguments {
		if sub, ok := ast.argument_as_expr(arg); ok && _is_context_sensitive_expr(sub) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_contextual_wants_literal_kind :: proc(
	c: ^Checker,
	ctx: ct.Type_Id,
	want_flags: ct.Type_Flags,
	prim_flag: ct.Type_Flag,
	depth: int = 0,
) -> bool {
	if ctx == ct.TYPE_NONE || depth >= 6 {
		return false
	}
	f := ct.store_flags(&c.store, ctx)
	if (f & want_flags) != {} {
		return true
	}
	k := ct.store_kind(&c.store, ctx)
	#partial switch k {
	case .Type_Parameter:
		if con := get_type_param_constraint(c, ctx); con != ct.TYPE_NONE {
			if (ct.store_flags(&c.store, con) & ct.Type_Flags{prim_flag}) != {} {
				return true
			}
			return _contextual_wants_literal_kind(c, con, want_flags, prim_flag, depth + 1)
		}
	case .Union:
		if u := ct.store_union(&c.store, ctx); u != nil {
			for m in u.types {
				if _contextual_wants_literal_kind(c, m, want_flags, prim_flag, depth + 1) {
					return true
				}
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, ctx); inter != nil {
			for m in inter.types {
				if _contextual_wants_literal_kind(c, m, want_flags, prim_flag, depth + 1) {
					return true
				}
			}
		}
	case .Substitution:
		if sub := ct.store_substitution(&c.store, ctx); sub != nil {
			return _contextual_wants_literal_kind(c, sub.base_type, want_flags, prim_flag, depth + 1)
		}
	}
	return false
}

@(private = "file", require_results)
_can_reuse_cached_call_expr :: proc(
	c: ^Checker,
	call_e: ^ast.Call_Expr,
	cached, contextual: ct.Type_Id,
) -> bool {
	if call_e.type_arguments != nil && len(call_e.type_arguments.params) > 0 {
		return true
	}
	if contextual == ct.TYPE_ANY || contextual == ct.TYPE_UNKNOWN || contextual == ct.TYPE_ERROR {
		return true
	}
	if cached == ct.TYPE_ANY || cached == ct.TYPE_ERROR {
		return true
	}
	if (ct.store_flags(&c.store, cached) & ct.TYPE_FLAGS_UNIT) != {} && !_call_has_context_sensitive_args(call_e) {
		return true
	}
	switch cached {
	case ct.TYPE_NUMBER:
		return !_contextual_wants_literal_kind(c, contextual, {.Number_Literal, .Enum_Literal}, .Number)
	case ct.TYPE_STRING:
		return !_contextual_wants_literal_kind(c, contextual, {.String_Literal, .Template_Literal, .Enum_Literal}, .String)
	case ct.TYPE_BOOLEAN:
		return !_contextual_wants_literal_kind(c, contextual, {.Boolean_Literal}, .Boolean)
	case ct.TYPE_BIGINT:
		return !_contextual_wants_literal_kind(c, contextual, {.BigInt_Literal}, .BigInt)
	}
	return false
}

// Matches `tsgo`'s `isValidConstAssertionArgument`: only literal/compound/unary-literal
// expressions inherit a `<const T>` contextual const context (never calls, functions, etc.).
@(private = "package", require_results)
_is_valid_const_assertion_arg :: proc "contextless" (expr: ast.Expr) -> bool {
	if expr == nil {
		return false
	}
	#partial switch e in expr {
	case ^ast.String_Literal, ^ast.Numeric_Literal, ^ast.BigInt_Literal, ^ast.Boolean_Literal,
	     ^ast.Array_Expr, ^ast.Object_Expr, ^ast.Template_Literal:
		return true
	case ^ast.Paren_Expr:
		return e != nil && _is_valid_const_assertion_arg(e.expression)
	case ^ast.Unary_Expr:
		if e == nil {
			return false
		}
		if e.op == .Unary_Negation {
			inner := ast.expr_without_parens(e.argument)
			_, is_num := inner.(^ast.Numeric_Literal)
			_, is_bi := inner.(^ast.BigInt_Literal)
			return is_num || is_bi
		}
		if e.op == .Unary_Plus {
			_, is_num := ast.expr_without_parens(e.argument).(^ast.Numeric_Literal)
			return is_num
		}
	}
	return false
}

// Matches `tsgo`'s `isConstTypeVariable` for contextual `<const T>` activation on a sub-expression.
@(private = "file", require_results)
_is_const_contextual_type :: proc(c: ^Checker, id: ct.Type_Id, depth: int = 0) -> bool {
	if depth >= 5 || id < ct.TYPE_FIRST_DYNAMIC {
		return false
	}
	h := ct.store_header(&c.store, id)
	if h == nil {
		return false
	}
	#partial switch h.kind {
	case .Type_Parameter:
		tpd := ct.store_type_param(&c.store, id)
		return tpd != nil && tpd.is_const
	case .Union:
		if u := ct.store_union(&c.store, id); u != nil {
			for m in u.types {
				if _is_const_contextual_type(c, m, depth + 1) {
					return true
				}
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, id); inter != nil {
			for m in inter.types {
				if _is_const_contextual_type(c, m, depth + 1) {
					return true
				}
			}
		}
	case .Indexed_Access:
		if ia := ct.store_indexed_access(&c.store, id); ia != nil {
			return _is_const_contextual_type(c, ia.object_type, depth + 1)
		}
	case .Conditional:
		if base := get_base_constraint_type(c, id); base != ct.TYPE_NONE && base != id {
			return _is_const_contextual_type(c, base, depth + 1)
		}
	case .Substitution:
		if sub := ct.store_substitution(&c.store, id); sub != nil && !sub.is_no_infer {
			return _is_const_contextual_type(c, sub.base_type, depth + 1)
		}
	case .Mapped:
		if md := ct.store_mapped(&c.store, id); md != nil && md.name_type == ct.TYPE_NONE {
			if idx := ct.store_index_type(&c.store, md.constraint_type); idx != nil {
				tgt := instantiate_type(c, idx.target, md.mapper) if md.mapper != ct.MAPPER_ID_NONE else idx.target
				return _is_const_contextual_type(c, tgt, depth + 1)
			}
		}
	case .Tuple:
		if tup := ct.store_tuple(&c.store, id); tup != nil {
			for el, i in tup.elem_types {
				if i < len(tup.elem_flags) && (.Variadic in tup.elem_flags[i]) {
					if _is_const_contextual_type(c, el, depth + 1) {
						return true
					}
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
_check_expr_inner :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	expr: ast.Expr,
	contextual: ct.Type_Id,
) -> ct.Type_Id {
	switch e in expr {
	case ^ast.Invalid_Expr:
		return ct.TYPE_ERROR

	case ^ast.Boolean_Literal:
		if e == nil {
			return ct.TYPE_BOOLEAN
		}
		base := ct.TYPE_TRUE if e.value else ct.TYPE_FALSE
		if c.in_const_context {
			return base
		}
		fresh, _ := ct.make_fresh_literal(&c.store, base)
		return fresh

	case ^ast.Null_Literal:
		return ct.TYPE_NULL

	case ^ast.Numeric_Literal:
		if e == nil {
			return ct.TYPE_NUMBER
		}
		lit, _ := ct.make_number_literal(&c.store, e.value)
		if c.in_const_context {
			return lit
		}
		fresh, _ := ct.make_fresh_literal(&c.store, lit)
		return fresh

	case ^ast.BigInt_Literal:
		if e == nil {
			return ct.TYPE_BIGINT
		}
		atom := intern_str(c, e.value)
		lit, _ := ct.make_bigint_literal(&c.store, atom, e.value)
		if c.in_const_context {
			return lit
		}
		fresh, _ := ct.make_fresh_literal(&c.store, lit)
		return fresh

	case ^ast.String_Literal:
		if e == nil {
			return ct.TYPE_STRING
		}
		raw := string(e.value)
		atom := intern_str(c, raw)
		lit, _ := ct.make_string_literal(&c.store, atom, raw)
		if c.in_const_context {
			return lit
		}
		fresh, _ := ct.make_fresh_literal(&c.store, lit)
		return fresh

	case ^ast.RegExp_Literal:
		_ensure_globals_cached(c)
		if c.global_regexp_sym != binder.SYMBOL_ID_NONE {
			return get_declared_type_of_symbol(c, c.global_regexp_sym)
		}
		return ct.TYPE_NON_PRIMITIVE_OBJECT

	case ^ast.Template_Literal:
		return _check_template_literal(c, file_id, e, contextual)

	case ^ast.Tagged_Template_Expr:
		return _check_tagged_template(c, file_id, e)

	case ^ast.Ident_Ref:
		return _check_ident_ref(c, file_id, e)

	case ^ast.This_Expr:
		if c.diags != nil && e != nil {
			_check_this_invalid_location(c, file_id, e)
		}
		if c.cur_this_type != ct.TYPE_NONE {
			if param_this := _enclosing_param_init_explicit_this(c, file_id, e); param_this != ct.TYPE_NONE {
				return param_this
			}
			return get_flow_type_of_this(c, file_id, e, c.cur_this_type)
		}
		if e != nil && c.opts.no_implicit_this && (c.in_non_arrow_fn || _this_in_standalone_non_arrow_fn(c, file_id, e)) {
			emit_diag(
				c,
				file_id,
				e.span,
				diag.DIAG_T_IMPLICIT_THIS,
				"implicit_this",
				"explicit 'this' type annotation",
				"any",
				"'this' implicitly has type 'any' because it does not have a type annotation",
			)
		}
		// Top-level `this` (and top-level arrow `this`):
		// in an ES module, top-level `this` is `undefined`; in a script, `typeof globalThis`.
		if e != nil && !c.in_non_arrow_fn && !_this_in_standalone_non_arrow_fn(c, file_id, e) && _this_in_top_level_arrow(c, file_id, e) {
			f := binder.get_file(c.pb, file_id)
			if f == nil || !f.is_external_module {
				return get_global_this_type(c)
			}
			if !_is_cjs_module_file(c, file_id) {
				return ct.TYPE_UNDEFINED
			}
		}
		return ct.TYPE_ANY

	case ^ast.Super_Expr:
		return _check_super_expr(c, file_id, e)

	case ^ast.Paren_Expr:
		if e == nil {
			return ct.TYPE_ERROR
		}
		return check_expr(c, file_id, e.expression, contextual)

	case ^ast.Array_Expr:
		return _check_array_expr(c, file_id, e, contextual)

	case ^ast.Object_Expr:
		return _check_object_expr(c, file_id, e, contextual)

	case ^ast.Function_Node:
		return _check_function_expr(c, file_id, e, contextual)

	case ^ast.Arrow_Function_Expr:
		return _check_arrow_expr(c, file_id, e, contextual)

	case ^ast.Class_Node:
		return _check_class_expr(c, file_id, e)

	case ^ast.Static_Member_Expr:
		if e == nil {
			return ct.TYPE_ERROR
		}
		return _check_static_member(c, file_id, e, false)

	case ^ast.Computed_Member_Expr:
		if e == nil {
			return ct.TYPE_ERROR
		}
		return _check_computed_member(c, file_id, e, false)

	case ^ast.Private_Field_Expr:
		if e == nil {
			return ct.TYPE_ERROR
		}
		return _check_private_field(c, file_id, e, false)

	case ^ast.Chain_Expr:
		if e == nil {
			return ct.TYPE_ERROR
		}
		short := false
		res := _check_chain_elem(c, file_id, e.expression, &short)
		if short && c.opts.strict_null_checks && res != ct.TYPE_ANY && res != ct.TYPE_ERROR {
			res, _ = ct.make_union2(&c.store, res, ct.TYPE_UNDEFINED)
		}
		if res != ct.TYPE_ERROR && res != ct.TYPE_ANY {
			mem_expr: ast.Expr
			#partial switch ce in e.expression {
			case ^ast.Static_Member_Expr:
				mem_expr = ce
			case ^ast.Computed_Member_Expr:
				mem_expr = ce
			case ^ast.Private_Field_Expr:
				mem_expr = ce
			}
			if mem_expr != nil {
				prev_t := res
				res = get_flow_type_of_member(c, file_id, mem_expr, res)
				if res == ct.TYPE_NEVER && prev_t != ct.TYPE_NEVER {
					res = ct.TYPE_SILENT_NEVER
				}
			}
		}
		return res

	case ^ast.Call_Expr:
		if e == nil {
			return ct.TYPE_ERROR
		}
		return _check_call_expr(c, file_id, e, false, nil, contextual)

	case ^ast.New_Expr:
		if e == nil {
			return ct.TYPE_ERROR
		}
		return _check_new_expr(c, file_id, e)

	case ^ast.Unary_Expr:
		return _check_unary_expr(c, file_id, e)

	case ^ast.Update_Expr:
		return _check_update_expr(c, file_id, e)

	case ^ast.Binary_Expr:
		return _check_binary_expr(c, file_id, e)

	case ^ast.Private_In_Expr:
		if e != nil {
			_ = check_expr(c, file_id, e.right)
			_check_private_in_expr(c, file_id, e)
		}
		return ct.TYPE_BOOLEAN

	case ^ast.Logical_Expr:
		return _check_logical_expr(c, file_id, e, contextual)

	case ^ast.Conditional_Expr:
		return _check_conditional_expr(c, file_id, e, contextual)

	case ^ast.Assignment_Expr:
		return _check_assignment_expr(c, file_id, e)

	case ^ast.Sequence_Expr:
		if e == nil || len(e.expressions) == 0 {
			return ct.TYPE_UNDEFINED
		}
		last := ct.TYPE_UNDEFINED
		is_indirect := len(e.expressions) == 2 && _is_indirect_call_sequence(c, file_id, e)
		is_void_seq := false
		if u0, is_u0 := ast.expr_without_parens(e.expressions[0]).(^ast.Unary_Expr); is_u0 && u0 != nil && u0.op == .Void {
			is_void_seq = true
		}
		explicit_allow_unreachable := (.Allow_Unreachable_Code in c.opts.present) && c.opts.allow_unreachable_code
		for sub, i in e.expressions {
			ctx_t := contextual if i == len(e.expressions) - 1 else ct.TYPE_NONE
			last = check_expr(c, file_id, sub, ctx_t)
			if i < len(e.expressions) - 1 && !explicit_allow_unreachable && !is_void_seq && !(is_indirect && i == 0) {
				if _is_side_effect_free(sub) {
					emit_diag(c, file_id, ast.expr_span(sub), diag.DIAG_T_INVALID_OPERATOR, "comma_left_unused", "expression with side effects", "unused expression")
				}
			}
		}
		return last

	case ^ast.Await_Expr:
		if e == nil {
			return ct.TYPE_ERROR
		}
		arg_ctx := ct.TYPE_NONE
		if contextual != ct.TYPE_NONE {
			pl := _expr_make_promise_like_type(c, contextual)
			if pl == ct.TYPE_NONE {
				pl = make_promise_type(c, contextual)
			}
			arg_ctx, _ = ct.make_union2(&c.store, contextual, pl)
		}
		arg_t := check_expr(c, file_id, e.argument, arg_ctx)
		return unwrap_awaited_type(c, arg_t)

	case ^ast.Yield_Expr:
		yield_expected := ct.TYPE_NONE
		next_t := ct.TYPE_ANY
		if c.in_generator && c.cur_return_type != ct.TYPE_NONE {
			yield_expected = _unwrap_generator_type_arg_union(c, c.cur_return_type, 0, c.in_async)
			if nt := _unwrap_generator_type_arg_union(c, c.cur_return_type, 2, false); nt != ct.TYPE_NONE && nt != c.cur_return_type {
				next_t = nt
			}
		}
		if e != nil && e.argument != nil {
			if e.delegate {
				del_ctx := ct.TYPE_NONE
				if c.in_generator && c.cur_return_type != ct.TYPE_NONE &&
					yield_expected != ct.TYPE_NONE && yield_expected != c.cur_return_type {
					del_ret := contextual if contextual != ct.TYPE_NONE else ct.TYPE_ANY
					del_ctx = make_generator_type(c, yield_expected, del_ret, next_t, c.in_async)
				}
				arg_t := check_expr(c, file_id, e.argument, del_ctx)
				if arg_t == ct.TYPE_ANY || arg_t == ct.TYPE_ERROR {
					if c.in_generator && c.cur_inferred_yields != nil {
						_, _ = append(c.cur_inferred_yields, ct.TYPE_ANY)
					}
					return arg_t
				}
				del_elem := ct.TYPE_NONE
				is_iter := false
				if el, ok := get_iterable_element_type(c, arg_t); ok {
					del_elem = el
					is_iter = true
				} else if el2, ok2 := _get_symbol_iterator_element_type(c, arg_t, c.in_async); ok2 {
					del_elem = el2
					is_iter = true
				} else if un := _unwrap_generator_type_arg(c, arg_t, 0, c.in_async); un != arg_t && un != ct.TYPE_NONE {
					del_elem = un
					is_iter = true
				}
				if !is_iter {
					if c.in_generator && c.cur_inferred_yields != nil {
						_, _ = append(c.cur_inferred_yields, ct.TYPE_ANY)
					}
					emit_diag(c, file_id, ast.expr_span(e.argument), diag.DIAG_T_NOT_ITERABLE, "yield_star_not_iterable", "Iterable", type_string(c, arg_t))
					return ct.TYPE_ANY
				}
				if c.in_generator && c.cur_inferred_yields != nil {
					yt := unwrap_awaited_type(c, del_elem) if c.in_async else del_elem
					_, _ = append(c.cur_inferred_yields, yt)
				}
				_check_iterator_next_assignable(c, file_id, ast.expr_span(e.argument), arg_t, next_t, c.in_async)
				if yield_expected != ct.TYPE_NONE && yield_expected != ct.TYPE_ANY && yield_expected != ct.TYPE_ERROR && yield_expected != c.cur_return_type {
					check_t := unwrap_awaited_type(c, del_elem) if c.in_async else del_elem
					_ = check_type_assignable_to(c, check_t, yield_expected, file_id, ast.expr_span(e.argument))
				}
				if tr := _unwrap_generator_type_arg(c, arg_t, 1, c.in_async); tr != arg_t && tr != ct.TYPE_NONE {
					return tr
				}
				return ct.TYPE_ANY
			}
			arg_t := check_expr(c, file_id, e.argument, yield_expected)
			if c.in_generator && c.cur_inferred_yields != nil {
				yt := unwrap_awaited_type(c, arg_t) if c.in_async else arg_t
				_, _ = append(c.cur_inferred_yields, yt)
			}
			if yield_expected != ct.TYPE_NONE && yield_expected != ct.TYPE_ANY && yield_expected != ct.TYPE_ERROR && yield_expected != c.cur_return_type {
				check_t := unwrap_awaited_type(c, arg_t) if c.in_async else arg_t
				_ = check_type_assignable_to(c, check_t, yield_expected, file_id, ast.expr_span(e.argument))
			}
		} else if e != nil {
			if c.in_generator && c.cur_inferred_yields != nil {
				_, _ = append(c.cur_inferred_yields, ct.TYPE_UNDEFINED)
			}
			if yield_expected != ct.TYPE_NONE && yield_expected != ct.TYPE_ANY && yield_expected != ct.TYPE_ERROR && yield_expected != c.cur_return_type {
				_ = check_type_assignable_to(c, ct.TYPE_UNDEFINED, yield_expected, file_id, e.span)
			}
		}
		has_concrete_ctx := contextual != ct.TYPE_NONE && contextual != ct.TYPE_ANY && ct.store_kind(&c.store, contextual) != .Type_Parameter
		if e != nil && !e.delegate && c.opts.no_implicit_any && c.in_generator &&
			next_t == ct.TYPE_ANY && c.cur_return_type == ct.TYPE_NONE && !has_concrete_ctx &&
			_is_yield_value_consumed(c, file_id, e) {
			emit_diag(c, file_id, e.span, diag.DIAG_T_IMPLICIT_ANY, "yield_implicit_any", "contextual or return type annotation", "any")
		}
		return next_t

	case ^ast.Import_Meta:
		if e != nil && !_expr_is_declaration_file(c, file_id) && _is_cjs_module_file(c, file_id) {
			emit_diag(
				c,
				file_id,
				e.span,
				diag.DIAG_T_INVALID_IMPORT_EXPORT,
				"import_meta_in_cjs",
				"ECMAScript module",
				"import.meta",
				"The 'import.meta' meta-property is not allowed in files which will build into CommonJS output",
			)
		}
		_ensure_globals_cached(c)
		if c.global_import_meta_sym != binder.SYMBOL_ID_NONE {
			return get_declared_type_of_symbol(c, c.global_import_meta_sym)
		}
		return ct.TYPE_NON_PRIMITIVE_OBJECT

	case ^ast.New_Target:
		return _check_new_target_expr(c, file_id, e)

	case ^ast.Import_Expr:
		if e != nil {
			if c.opts.module == .ES2015 || c.opts.module == .None {
				emit_diag(
					c,
					file_id,
					e.span,
					diag.DIAG_T_INVALID_IMPORT_EXPORT,
					"dynamic_import_invalid_module",
					"es2020 | es2022 | esnext | commonjs | node16 | nodenext | preserve",
					"dynamic import()",
				)
			}
			if !c.opts.no_lib {
				_ensure_globals_cached(c)
				if c.global_object_sym != binder.SYMBOL_ID_NONE {
					has_promise_val := false
					if c.global_promise_sym != binder.SYMBOL_ID_NONE {
						if ps := binder.get_symbol(c.pb, c.global_promise_sym); ps != nil && (ps.flags & binder.SYMBOL_VALUE_MASK) != {} {
							has_promise_val = true
						}
					}
					if !has_promise_val {
						emit_diag(c, file_id, e.span, diag.DIAG_T_CANNOT_FIND_NAME, "cannot_find_global_promise", "global value", "Promise")
					}
				}
			}
			src_t := check_expr(c, file_id, e.source, ct.TYPE_STRING)
			if e.options != nil {
				_ = check_expr(c, file_id, e.options)
			}
			is_nullish_spec := src_t == ct.TYPE_NULL || src_t == ct.TYPE_UNDEFINED || src_t == ct.TYPE_VOID
			if src_t != ct.TYPE_ANY && src_t != ct.TYPE_ERROR && src_t != ct.TYPE_NEVER &&
				(is_nullish_spec || !is_type_assignable_to(c, src_t, ct.TYPE_STRING)) {
				emit_diag(c, file_id, ast.expr_span(e.source), diag.DIAG_T_ARG_NOT_ASSIGNABLE, "dynamic_import_specifier_not_string", "string", type_string(c, src_t))
			}
			ns_t := _resolve_dynamic_import_namespace(c, file_id, e.source)
			return make_promise_type(c, ns_t)
		}
		return make_promise_type(c, ct.TYPE_ANY)

	case ^ast.V8_Intrinsic_Expr:
		return ct.TYPE_ANY

	case ^ast.Host_Expr:
		return ct.TYPE_ANY

	case ^ast.Jsx_Element:
		return check_jsx_element(c, file_id, e)

	case ^ast.Jsx_Fragment:
		return check_jsx_fragment(c, file_id, e)

	case ^ast.Ts_As_Expr:
		if e == nil {
			return ct.TYPE_ERROR
		}
		return _check_type_assertion(c, file_id, e.expression, e.type_annotation, e.span, contextual)

	case ^ast.Ts_Type_Assertion:
		if e == nil {
			return ct.TYPE_ERROR
		}
		if c.opts.erasable_syntax_only && !_expr_is_declaration_file(c, file_id) {
			emit_diag(c, file_id, e.span, diag.DIAG_T_NON_ERASABLE_SYNTAX, "erasable_syntax_only", "erasable syntax", "angle-bracket type assertion")
		}
		return _check_type_assertion(c, file_id, e.expression, e.type_annotation, e.span, contextual)

	case ^ast.Ts_Satisfies_Expr:
		if e == nil {
			return ct.TYPE_ERROR
		}
		target_t := get_type_from_type_node(c, file_id, e.type_annotation)
		expr_t := check_expr(c, file_id, e.expression, target_t)
		_ = check_type_assignable_to(c, expr_t, target_t, file_id, e.span)
		return ct.get_regular_type(&c.store, expr_t)

	case ^ast.Ts_Non_Null_Expr:
		if e == nil {
			return ct.TYPE_ERROR
		}
		inner_t := check_expr(c, file_id, e.expression, contextual)
		return _get_non_null_assert_type(c, inner_t)

	case ^ast.Ts_Instantiation_Expr:
		if e == nil {
			return ct.TYPE_ERROR
		}
		return _check_instantiation_expr(c, file_id, e)
	}
	return ct.TYPE_ERROR
}

// =============================================================================
// Identifiers, Template Literals & Super
// =============================================================================

@(private = "package", require_results)
_check_ident_ref :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	ref: ^ast.Ident_Ref,
	narrow: bool = true,
) -> ct.Type_Id {
	if ref == nil {
		return ct.TYPE_ERROR
	}
	if ref.name == "undefined" {
		return ct.TYPE_UNDEFINED
	}
	if ref.name == "NaN" || ref.name == "Infinity" {
		return ct.TYPE_NUMBER
	}

	atom, in_pb := lookup_pb_atom(c, ref.name)
	if !in_pb {
		if ref.name == "globalThis" {
			return get_global_this_type(c)
		}
		if args_t, ok := _resolve_implicit_arguments_type(c, file_id, ref); ok {
			return args_t
		}
		emit_diag(c, file_id, ref.span, diag.DIAG_T_CANNOT_FIND_NAME, "cannot_find_name", "value", ref.name)
		return ct.TYPE_ERROR
	}

	ctx_node := _lazy_lib_resolve_context(c, file_id, ref.id)
	sym_id := binder.resolve_name(c.pb, file_id, ctx_node, atom, binder.SYMBOL_VALUE_MASK | {.Alias})
	if sym_id == binder.SYMBOL_ID_NONE {
		if args_t, ok := _resolve_implicit_arguments_type(c, file_id, ref); ok {
			return args_t
		}
		// Check if it exists as a type-only symbol!
		type_sym := binder.resolve_name(c.pb, file_id, ctx_node, atom, binder.SYMBOL_TYPE_MASK | {.Alias})
		if type_sym != binder.SYMBOL_ID_NONE {
			emit_diag(c, file_id, ref.span, diag.DIAG_T_TYPE_ONLY_VALUE, "type_only_as_value", "value", ref.name)
			return ct.TYPE_ERROR
		}
		if ref.name == "globalThis" {
			return get_global_this_type(c)
		}
		emit_diag(c, file_id, ref.span, diag.DIAG_T_CANNOT_FIND_NAME, "cannot_find_name", "value", ref.name)
		return ct.TYPE_ERROR
	}

	sym := binder.get_symbol(c.pb, sym_id)
	eff_sym := sym
	if sym != nil && .Alias in sym.flags {
		has_local_value := (sym.flags & binder.SYMBOL_VALUE_MASK) != {}
		if binder.symbol_is_type_only_alias(sym) {
			if !has_local_value {
				emit_diag(c, file_id, ref.span, diag.DIAG_T_TYPE_ONLY_VALUE, "type_only_import_as_value", "value", ref.name)
				return ct.TYPE_ERROR
			}
		} else if target_sym, ok := _resolve_alias(c, sym_id); ok {
			ts := binder.get_symbol(c.pb, target_sym)
			eff_sym = ts
			if ts != nil && (ts.flags & binder.SYMBOL_VALUE_MASK) == {} && !has_local_value {
				emit_diag(c, file_id, ref.span, diag.DIAG_T_TYPE_ONLY_VALUE, "type_only_as_value", "value", ref.name)
				return ct.TYPE_ERROR
			}
		}
	}

	is_local_export_alias := false
	if sym != nil && .Alias in sym.flags && binder.symbol_has_decls(sym) {
		sdecl := binder.symbol_first_decl(sym)
		if sdecl.file == file_id && sdecl.node != syntax.NODE_ID_NONE {
			if sf := binder.get_file(c.pb, file_id); sf != nil && int(sdecl.node) < len(sf.nodes) {
				if _, is_es := sf.nodes[sdecl.node].(^ast.Export_Specifier); is_es {
					is_local_export_alias = true
				}
			}
		}
	}
	if !is_local_export_alias && c.diags != nil && eff_sym != nil && (eff_sym.flags & {.Block_Scoped_Variable, .Class, .Regular_Enum, .Const_Enum}) != {} && !c.flow_state.in_typeof && binder.symbol_has_decls(eff_sym) && binder.symbol_first_decl(eff_sym).file == file_id {
		_check_ident_tdz(c, file_id, ref, eff_sym)
	}

	if eff_sym != nil && (.Const_Enum in eff_sym.flags) {
		if c.opts.isolated_modules && !_expr_is_declaration_file(c, file_id) && _is_ambient_const_enum(c, eff_sym) {
			emit_diag(
				c,
				file_id,
				ref.span,
				diag.DIAG_T_INVALID_ENUM,
				"isolated_modules_ambient_const_enum",
				"non-ambient enum",
				ref.name,
				"cannot access ambient const enum when 'isolatedModules' is enabled",
			)
		}
		if !_is_valid_const_enum_ref(c, file_id, ref) {
			emit_diag(
				c,
				file_id,
				ref.span,
				diag.DIAG_T_INVALID_ENUM,
				"const_enum_as_value",
				"property or index access",
				ref.name,
				"'const' enums can only be used in property or index access expressions",
			)
		}
	}

	// TS7022: Unannotated call-initialized variable referenced directly or indirectly in its own initializer under `noImplicitAny`.
	if c.opts.no_implicit_any && c.diags != nil && !c.flow_state.in_typeof && !_expr_is_declaration_file(c, file_id) {
		canon_ref := binder.get_canonical_symbol(c.pb, sym_id)
		if int(canon_ref) < len(c.resolving_value) && c.resolving_value[canon_ref] {
			if csym := binder.get_symbol(c.pb, canon_ref); csym != nil && (csym.flags & binder.SYMBOL_VARIABLE_MASK) != {} {
				f_cur := binder.get_file(c.pb, file_id)
				if f_cur == nil || (!_node_in_type_position(f_cur, ref.id) && !_node_in_object_literal_getter(f_cur, ref.id)) {
					dref := csym.value_declaration
					if df := binder.get_file(c.pb, dref.file); df != nil && dref.node != syntax.NODE_ID_NONE && int(dref.node) < len(df.nodes) {
						if vd_node, is_vd := df.nodes[dref.node].(^ast.Variable_Declarator); is_vd && vd_node != nil && vd_node.type_annotation == nil && vd_node.init != nil {
							in_void_cb := c.cur_return_type == ct.TYPE_VOID && f_cur != nil && dref.file == file_id &&
								_node_in_callback_inside_node(f_cur, ref.id, vd_node.id)
							if !in_void_cb {
								if call_init, is_call_init := ast.expr_without_parens(vd_node.init).(^ast.Call_Expr); is_call_init &&
									_call_init_callee_is_generic(c, dref.file, call_init) {
									emit_diag(c, file_id, ref.span, diag.DIAG_T_IMPLICIT_ANY, "circular_var_initializer_implicit_any", "type annotation", ref.name)
								}
							}
						}
					}
				}
			}
		}
	}

	declared_t := get_type_of_symbol(c, sym_id)
	if narrow && !c.flow_state.in_typeof {
		return get_flow_type_of_reference(c, file_id, ref.id, sym_id, declared_t)
	}
	return declared_t
}

// Matches `tsgo`'s `isTemplateLiteralContextualType` (distributed over unions/intersections).
@(private = "file", require_results)
_is_template_literal_contextual_type :: proc(c: ^Checker, ctx: ct.Type_Id, depth: int = 0) -> bool {
	if ctx == ct.TYPE_NONE || depth >= 6 {
		return false
	}
	f := ct.store_flags(&c.store, ctx)
	if (f & ct.Type_Flags{.String_Literal, .Template_Literal, .Index}) != {} {
		return true
	}
	k := ct.store_kind(&c.store, ctx)
	if k == .Union {
		if u := ct.store_union(&c.store, ctx); u != nil {
			for m in u.types {
				if _is_template_literal_contextual_type(c, m, depth + 1) {
					return true
				}
			}
		}
		return false
	}
	if k == .Intersection {
		if inter := ct.store_intersection(&c.store, ctx); inter != nil {
			for m in inter.types {
				if _is_template_literal_contextual_type(c, m, depth + 1) {
					return true
				}
			}
		}
		return false
	}
	if (f & ct.TYPE_FLAGS_INSTANTIABLE) != {} {
		base := get_base_constraint_type(c, ctx)
		if base != ct.TYPE_NONE && base != ctx && _contains_string_like(c, base) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_normalize_template_slot_type :: proc(c: ^Checker, t: ct.Type_Id) -> ct.Type_Id {
	if t == ct.TYPE_NONE || t == ct.TYPE_ERROR {
		return ct.TYPE_STRING
	}
	f := ct.store_flags(&c.store, t)
	allowed := ct.TYPE_FLAGS_STRING_LIKE | ct.TYPE_FLAGS_NUMBER_LIKE | ct.TYPE_FLAGS_BIGINT_LIKE |
		ct.TYPE_FLAGS_BOOLEAN_LIKE | ct.TYPE_FLAGS_NULLABLE | ct.Type_Flags{.Never, .Any} |
		ct.TYPE_FLAGS_INSTANTIABLE
	if (f & allowed) != {} {
		return ct.get_regular_type(&c.store, t)
	}
	if ct.store_kind(&c.store, t) == .Union {
		if u := ct.store_union(&c.store, t); u != nil && len(u.types) > 0 {
			for m in u.types {
				mf := ct.store_flags(&c.store, m)
				if (mf & allowed) == {} {
					return ct.TYPE_STRING
				}
			}
			return t
		}
	}
	return ct.TYPE_STRING
}

@(private = "package", require_results)
_check_template_literal :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Template_Literal,
	contextual: ct.Type_Id = ct.TYPE_NONE,
	is_index_context: bool = false,
) -> ct.Type_Id {
	if e == nil {
		return ct.TYPE_STRING
	}
	// No-substitution template literal (`` `foo` ``) behaves identically to a string literal (`tsgo`).
	if len(e.expressions) == 0 && len(e.quasis) > 0 {
		raw := string(e.quasis[0].cooked)
		atom := intern_str(c, raw)
		lit, _ := ct.make_string_literal(&c.store, atom, raw)
		if c.in_const_context {
			return lit
		}
		fresh, _ := ct.make_fresh_literal(&c.store, lit)
		return fresh
	}

	preserve_template := c.in_const_context || is_index_context || _is_template_literal_contextual_type(c, contextual, 0)
	if !preserve_template {
		for sub in e.expressions {
			st := check_expr(c, file_id, sub)
			if _is_symbol_like_for_string_coercion(c, st) {
				emit_diag(c, file_id, ast.expr_span(sub), diag.DIAG_T_INVALID_OPERATOR, "symbol_to_string_coercion", "stringable value", type_string(c, st))
			}
		}
		return ct.TYPE_STRING
	}

	et_stack: [16]ct.Type_Id = ---
	expr_types, et_heap := _stack_or_heap_alloc(ct.Type_Id, et_stack[:], len(e.expressions), c.heap_alloc)
	defer if et_heap {
		delete(expr_types, c.heap_alloc)
	}
	if len(expr_types) != len(e.expressions) {
		c.oom = true
		return ct.TYPE_STRING
	}
	for sub, i in e.expressions {
		t := check_expr(c, file_id, sub)
		if _is_symbol_like_for_string_coercion(c, t) {
			emit_diag(c, file_id, ast.expr_span(sub), diag.DIAG_T_INVALID_OPERATOR, "symbol_to_string_coercion", "stringable value", type_string(c, t))
		}
		expr_types[i] = _normalize_template_slot_type(c, t)
	}

	texts_stack: [16]string = ---
	texts, texts_heap := _stack_or_heap_alloc(string, texts_stack[:], len(e.quasis), c.heap_alloc)
	defer if texts_heap {
		delete(texts, c.heap_alloc)
	}
	if len(texts) != len(e.quasis) {
		c.oom = true
		return ct.TYPE_STRING
	}
	for &q, i in e.quasis {
		texts[i] = string(q.cooked)
	}
	return eval_template_literal_type(c, texts, expr_types)
}

@(private = "file", require_results)
_check_tagged_template :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Tagged_Template_Expr,
) -> ct.Type_Id {
	if e == nil {
		return ct.TYPE_ERROR
	}
	tag_t := check_expr(c, file_id, e.tag)
	effective_tag, _ := _unwrap_nullish_for_access(c, file_id, ast.expr_span(e.tag), tag_t, false)
	if effective_tag == ct.TYPE_ANY || effective_tag == ct.TYPE_ERROR {
		if e.quasi != nil {
			for sub in e.quasi.expressions {
				_ = check_expr(c, file_id, sub)
			}
		}
		return effective_tag
	}

	sig_buf: _Sig_Buf
	_collect_signatures_buf(c, effective_tag, false, &sig_buf)
	defer _sig_buf_destroy(&sig_buf)
	sigs := _sig_buf_slice(&sig_buf)
	if len(sigs) == 0 {
		if _is_untyped_function_type(c, effective_tag) {
			ctor_buf: _Sig_Buf
			_collect_signatures_buf(c, effective_tag, true, &ctor_buf)
			has_ctors := len(_sig_buf_slice(&ctor_buf)) > 0
			_sig_buf_destroy(&ctor_buf)
			if !has_ctors {
				if e.type_arguments != nil && len(e.type_arguments.params) > 0 {
					emit_diag(c, file_id, e.type_arguments.span, diag.DIAG_T_TYPE_ARG_COUNT, "untyped_call_type_args", "0 type arguments", "type arguments on untyped call")
				}
				if e.quasi != nil {
					for sub in e.quasi.expressions {
						_ = check_expr(c, file_id, sub)
					}
				}
				return ct.TYPE_ANY
			}
		}
		if e.quasi != nil {
			for sub in e.quasi.expressions {
				_ = check_expr(c, file_id, sub)
			}
		}
		emit_diag(c, file_id, e.span, diag.DIAG_T_NOT_CALLABLE, "not_callable", "callable", type_string(c, effective_tag))
		return ct.TYPE_ERROR
	}

	// Resolve `TemplateStringsArray` for synthetic argument 0 (fallback `ReadonlyArray<string>` under `noLib`).
	tpl_strings_t := ct.TYPE_NONE
	if tsa_sym := _lookup_global_symbol(c, "TemplateStringsArray"); tsa_sym != binder.SYMBOL_ID_NONE {
		tpl_strings_t = get_declared_type_of_symbol(c, tsa_sym)
	}
	if tpl_strings_t == ct.TYPE_NONE || tpl_strings_t == ct.TYPE_ERROR {
		tpl_strings_t = make_array_type(c, ct.TYPE_STRING, true)
	}

	expr_count := len(e.quasi.expressions) if e.quasi != nil else 0
	arg_stack: [16]ast.Argument = ---
	interp_args, args_heap := _stack_or_heap_alloc(ast.Argument, arg_stack[:], expr_count, c.heap_alloc)
	defer if args_heap {
		delete(interp_args, c.heap_alloc)
	}
	if e.quasi != nil {
		for sub, i in e.quasi.expressions {
			if i < len(interp_args) {
				interp_args[i] = ast.expr_to_argument(sub)
			}
		}
	}

	tag_this_t := ct.TYPE_NONE
	for sid in sigs {
		if sig := ct.store_signature(&c.store, sid); sig != nil && sig.this_param != ct.TYPE_NONE {
			tag_this_t = _extract_call_receiver_type(c, file_id, e.tag)
			break
		}
	}

	return resolve_call_overloads(c, file_id, e.span, sigs, e.type_arguments, interp_args, false, tpl_strings_t, tag_this_t)
}

@(private = "file", require_results)
_check_super_expr :: proc(c: ^Checker, file_id: binder.File_Id, e: ^ast.Super_Expr) -> ct.Type_Id {
	node_id := e.id if e != nil else syntax.NODE_ID_NONE
	span := e.span if e != nil else sp.Span{}

	if c.diags != nil && node_id != syntax.NODE_ID_NONE {
		if _node_in_class_computed_prop_name(c, file_id, node_id) {
			emit_diag(c, file_id, span, diag.DIAG_S_INVALID_SUPER, "super_in_computed_property_name", "non-computed-name context", "super")
		} else {
			_check_derived_ctor_before_super(c, file_id, node_id, span, true)
		}
	}

	in_obj_method, in_invalid_fn, is_static_ast, enclosing_cls := _super_enclosing_context(c, file_id, node_id)
	if in_obj_method {
		return ct.TYPE_ANY
	}
	if in_invalid_fn || c.cur_class_sym == binder.SYMBOL_ID_NONE {
		emit_diag(c, file_id, span, diag.DIAG_S_INVALID_SUPER, "super_only_in_derived_class", "derived class", "super")
		return ct.TYPE_ERROR
	}
	cls := enclosing_cls
	if cls == nil {
		cls = _class_node_for_symbol(c, c.cur_class_sym)
	}
	if cls != nil && cls.super_class == nil {
		emit_diag(c, file_id, span, diag.DIAG_S_INVALID_SUPER, "super_only_in_derived_class", "derived class", "super")
		return ct.TYPE_ERROR
	}

	ctor_t := get_type_of_symbol(c, c.cur_class_sym)
	is_static := is_static_ast || (c.cur_this_type != ct.TYPE_NONE && c.cur_this_type == ctor_t)

	inst := get_declared_type_of_symbol(c, c.cur_class_sym)
	ensure_object_members_resolved(c, inst)
	obj := ct.store_object(&c.store, inst)
	bases := ct.object_base_types(&c.store, obj)
	if len(bases) == 0 && (cls == nil || cls.super_class == nil) {
		emit_diag(c, file_id, span, diag.DIAG_S_INVALID_SUPER, "super_only_in_derived_class", "derived class", "super")
		return ct.TYPE_ERROR
	}

	if is_static {
		if len(bases) > 0 {
			base_h := ct.store_header(&c.store, bases[0])
			if base_h != nil && base_h.symbol != binder.SYMBOL_ID_NONE {
				return get_type_of_symbol(c, base_h.symbol)
			}
		}
		if cls != nil && cls.super_class != nil {
			super_expr_t := _get_cached_node_type(c, file_id, ast.expr_id(cls.super_class))
			if super_expr_t == ct.TYPE_NONE {
				super_expr_t = check_expr(c, file_id, cls.super_class)
			}
			if super_expr_t != ct.TYPE_NONE && super_expr_t != ct.TYPE_ERROR {
				return super_expr_t
			}
		}
		_ensure_globals_cached(c)
		if c.global_function_sym != binder.SYMBOL_ID_NONE {
			return get_declared_type_of_symbol(c, c.global_function_sym)
		}
		return ct.TYPE_ANY
	}

	if len(bases) > 0 {
		return bases[0]
	}
	return ct.TYPE_ANY
}

// =============================================================================
// Operators (Unary, Update, Binary, Logical, Conditional, Assignment)
// =============================================================================

@(private = "file", require_results)
_check_unary_expr :: proc(c: ^Checker, file_id: binder.File_Id, e: ^ast.Unary_Expr) -> ct.Type_Id {
	if e == nil {
		return ct.TYPE_ERROR
	}
	arg_t: ct.Type_Id
	if e.op == .Typeof {
		if _, is_ident := ast.expr_without_parens(e.argument).(^ast.Ident_Ref); is_ident {
			save_typeof := c.flow_state.in_typeof
			c.flow_state.in_typeof = true
			arg_t = check_expr(c, file_id, e.argument)
			c.flow_state.in_typeof = save_typeof
		} else {
			arg_t = check_expr(c, file_id, e.argument)
		}
	} else {
		arg_t = check_expr(c, file_id, e.argument)
	}
	switch e.op {
	case .Logical_Not:
		_check_expr_truthiness(c, file_id, e.argument, arg_t)
		return ct.TYPE_BOOLEAN
	case .Unary_Plus:
		if ct.type_contains_flag(&c.store, arg_t, ct.TYPE_FLAGS_BIGINT_LIKE) {
			emit_diag(
				c,
				file_id,
				e.span,
				diag.DIAG_T_INVALID_OPERATOR,
				"unary_plus_bigint",
				"number",
				type_string(c, arg_t),
				"operator '+' cannot be applied to type 'bigint'",
			)
		}
		if _, is_num_lit := ast.expr_without_parens(e.argument).(^ast.Numeric_Literal); is_num_lit {
			if lit := ct.store_literal(&c.store, arg_t); lit != nil && lit.kind == .Number {
				pos, _ := ct.make_number_literal(&c.store, lit.num_val)
				if c.in_const_context {
					return pos
				}
				fresh, _ := ct.make_fresh_literal(&c.store, pos)
				return fresh
			}
		}
		return ct.TYPE_NUMBER
	case .Unary_Negation:
		if (ct.store_flags(&c.store, arg_t) & ct.TYPE_FLAGS_BIGINT_LIKE) != {} {
			return ct.TYPE_BIGINT
		}
		if _, is_num_lit := ast.expr_without_parens(e.argument).(^ast.Numeric_Literal); is_num_lit {
			if lit := ct.store_literal(&c.store, arg_t); lit != nil && lit.kind == .Number {
				neg, _ := ct.make_number_literal(&c.store, -lit.num_val)
				if c.in_const_context {
					return neg
				}
				fresh, _ := ct.make_fresh_literal(&c.store, neg)
				return fresh
			}
		}
		return ct.TYPE_NUMBER
	case .Bitwise_Not:
		if (ct.store_flags(&c.store, arg_t) & ct.TYPE_FLAGS_BIGINT_LIKE) != {} {
			return ct.TYPE_BIGINT
		}
		return ct.TYPE_NUMBER
	case .Typeof:
		return ct.TYPE_STRING
	case .Void:
		return ct.TYPE_UNDEFINED
	case .Delete:
		_check_delete_operand(c, file_id, e)
		return ct.TYPE_BOOLEAN
	}
	return ct.TYPE_ANY
}

@(private = "file", require_results)
_check_update_expr :: proc(c: ^Checker, file_id: binder.File_Id, e: ^ast.Update_Expr) -> ct.Type_Id {
	if e == nil {
		return ct.TYPE_NUMBER
	}
	arg_t := _check_simple_assign_target(c, file_id, e.argument)
	if arg_t == ct.TYPE_ANY || arg_t == ct.TYPE_ERROR {
		return ct.TYPE_NUMBER
	}
	f := ct.store_flags(&c.store, arg_t)
	if (f & ct.TYPE_FLAGS_BIGINT_LIKE) != {} {
		return ct.TYPE_BIGINT
	}
	if (f & ct.TYPE_FLAGS_NUMBER_LIKE) != {} {
		return ct.TYPE_NUMBER
	}
	if _is_all_bigint_like(c, arg_t) {
		return ct.TYPE_BIGINT
	}
	if !_is_all_number_like(c, arg_t) {
		emit_diag(c, file_id, e.span, diag.DIAG_T_INVALID_OPERATOR, "invalid_update_operand", "number | bigint", type_string(c, arg_t))
	}
	return ct.TYPE_NUMBER
}

@(private = "file", require_results)
_check_binary_expr :: proc(c: ^Checker, file_id: binder.File_Id, e: ^ast.Binary_Expr) -> ct.Type_Id {
	if e == nil {
		return ct.TYPE_ERROR
	}
	save_const := c.in_const_context
	c.in_const_context = false
	defer c.in_const_context = save_const

	is_eq_op := e.op == .Equality || e.op == .Inequality || e.op == .Strict_Equality || e.op == .Strict_Inequality
	lt: ct.Type_Id
	if is_eq_op {
		if tpl, is_tpl := ast.expr_without_parens(e.left).(^ast.Template_Literal); is_tpl && tpl != nil && len(tpl.expressions) > 0 {
			lt = _check_template_literal(c, file_id, tpl, ct.TYPE_NONE, true)
			if c.flow_state.eval_depth == 0 {
				_cache_node_type(c, file_id, ast.expr_id(e.left), lt)
			}
		} else {
			lt = check_expr(c, file_id, e.left)
		}
	} else {
		lt = check_expr(c, file_id, e.left)
	}
	rt: ct.Type_Id
	if is_eq_op {
		if tpl, is_tpl := ast.expr_without_parens(e.right).(^ast.Template_Literal); is_tpl && tpl != nil && len(tpl.expressions) > 0 {
			rt = _check_template_literal(c, file_id, tpl, ct.TYPE_NONE, true)
			if c.flow_state.eval_depth == 0 {
				_cache_node_type(c, file_id, ast.expr_id(e.right), rt)
			}
		} else {
			rt = check_expr(c, file_id, e.right)
		}
	} else {
		rt = check_expr(c, file_id, e.right)
	}

	lf := ct.store_flags(&c.store, lt)
	rf := ct.store_flags(&c.store, rt)
	either_any_err := (lf & ct.Type_Flags{.Any, .Error_Flag}) != {} || (rf & ct.Type_Flags{.Any, .Error_Flag}) != {}

	switch e.op {
	case .Addition:
		if (lf & ct.TYPE_FLAGS_NUMBER_LIKE) != {} && (rf & ct.TYPE_FLAGS_NUMBER_LIKE) != {} {
			return ct.TYPE_NUMBER
		}
		if (lf & ct.TYPE_FLAGS_STRING_LIKE) != {} || (rf & ct.TYPE_FLAGS_STRING_LIKE) != {} {
			if _is_symbol_like_for_string_coercion(c, lt) || _is_symbol_like_for_string_coercion(c, rt) {
				emit_diag(c, file_id, e.span, diag.DIAG_T_INVALID_OPERATOR, "symbol_to_string_coercion", "stringable value", "symbol")
			}
			return ct.TYPE_STRING
		}
		if either_any_err {
			if _is_symbol_like_for_string_coercion(c, lt) || _is_symbol_like_for_string_coercion(c, rt) {
				emit_diag(c, file_id, e.span, diag.DIAG_T_INVALID_OPERATOR, "symbol_to_string_coercion", "non-symbol", "symbol")
			}
			return ct.TYPE_ANY
		}
		l_num := _is_all_number_like(c, lt)
		r_num := _is_all_number_like(c, rt)
		if l_num && r_num {
			return ct.TYPE_NUMBER
		}
		l_bi := _is_all_bigint_like(c, lt)
		r_bi := _is_all_bigint_like(c, rt)
		if l_bi && r_bi {
			return ct.TYPE_BIGINT
		}
		// Unions containing string + number (e.g. `(string | number) + string` already handled above).
		// Reject mixed `number` + `bigint` even inside unions when neither side is pure string-like!
		if (_contains_string_like(c, lt) || _contains_string_like(c, rt)) &&
			!((_contains_bigint_like(c, lt) || _contains_bigint_like(c, rt)) &&
			  (_contains_number_like(c, lt) || _contains_number_like(c, rt))) {
			if _is_symbol_like_for_string_coercion(c, lt) || _is_symbol_like_for_string_coercion(c, rt) {
				emit_diag(c, file_id, e.span, diag.DIAG_T_INVALID_OPERATOR, "symbol_to_string_coercion", "stringable value", "symbol")
			}
			return ct.TYPE_STRING
		}
		emit_diag(c, file_id, e.span, diag.DIAG_T_INVALID_OPERATOR, "invalid_plus_operands", type_string(c, lt), type_string(c, rt))
		return ct.TYPE_ANY

	case .Subtraction, .Multiplication, .Division, .Remainder, .Exponential,
	     .Shift_Left, .Shift_Right, .Shift_Right_Zero_Fill,
	     .Bitwise_Or, .Bitwise_Xor, .Bitwise_And:
		if (lf & ct.TYPE_FLAGS_NUMBER_LIKE) != {} && (rf & ct.TYPE_FLAGS_NUMBER_LIKE) != {} {
			return ct.TYPE_NUMBER
		}
		l_num := _is_all_number_like(c, lt)
		r_num := _is_all_number_like(c, rt)
		l_bi := _is_all_bigint_like(c, lt)
		r_bi := _is_all_bigint_like(c, rt)
		if l_bi && r_bi {
			if !l_num || !r_num {
				if e.op == .Shift_Right_Zero_Fill {
					emit_diag(c, file_id, e.span, diag.DIAG_T_INVALID_OPERATOR, "unsigned_shift_bigint", "number", "bigint")
				}
				if e.op == .Exponential && c.opts.target < .ES2016 {
					emit_diag(c, file_id, e.span, diag.DIAG_T_INVALID_OPERATOR, "bigint_exponentiation_target", "ES2016+", "bigint **")
				}
				return ct.TYPE_BIGINT
			}
			// Both sides are `any` / `error` / `never`: arithmetic evaluates to `number`.
			return ct.TYPE_NUMBER
		}
		if l_num && r_num {
			return ct.TYPE_NUMBER
		}
		// Reject mixing `number` and `bigint` (TS2365), e.g. `number % bigint` or `(number | bigint) % any`.
		if (l_num && r_bi) || (l_bi && r_num) {
			emit_diag(c, file_id, e.span, diag.DIAG_T_INVALID_OPERATOR, "invalid_arith_operands", type_string(c, lt), type_string(c, rt))
			return ct.TYPE_NUMBER
		}
		if !l_num && !l_bi {
			emit_diag(c, file_id, ast.expr_span(e.left), diag.DIAG_T_INVALID_OPERATOR, "invalid_arith_operand", "number", type_string(c, lt))
		}
		if !r_num && !r_bi {
			emit_diag(c, file_id, ast.expr_span(e.right), diag.DIAG_T_INVALID_OPERATOR, "invalid_arith_operand", "number", type_string(c, rt))
		}
		return ct.TYPE_NUMBER

	case .Less_Than, .Less_Equal_Than, .Greater_Than, .Greater_Equal_Than:
		if !either_any_err {
			if (c.opts.strict_null_checks && (ct.is_nullable_type(&c.store, lt) || ct.is_nullable_type(&c.store, rt))) ||
				(!c.opts.strict_null_checks && (_is_syntactic_null_or_undefined(c, file_id, e.left) || _is_syntactic_null_or_undefined(c, file_id, e.right))) {
				emit_diag(c, file_id, e.span, diag.DIAG_T_POSSIBLY_NULLISH, "relational_nullish")
			} else {
				// Match TypeScript `checkBinaryLikeExpression` (`checker.ts:40878-40893`):
				// `leftAssignableToNumber && rightAssignableToNumber || !leftAssignableToNumber && !rightAssignableToNumber && areTypesComparable(left, right)`.
				// Rejects mixed unions vs numbers like `(string | number) > 1` and `(number | Promise<number>) >= 0` (TS2365).
				// Under `strictNullChecks: false`, `undefined` and `null` are assignable to `number | bigint` and comparable to every type.
				if !c.opts.strict_null_checks && (lt == ct.TYPE_UNDEFINED || lt == ct.TYPE_NULL || rt == ct.TYPE_UNDEFINED || rt == ct.TYPE_NULL) {
					return ct.TYPE_BOOLEAN
				}
				lt_nn, _ := ct.get_non_nullable_type(&c.store, lt)
				rt_nn, _ := ct.get_non_nullable_type(&c.store, rt)
				lt_base := _base_type_of_literal_for_assertion(c, lt_nn if lt_nn != ct.TYPE_NEVER else lt)
				rt_base := _base_type_of_literal_for_assertion(c, rt_nn if rt_nn != ct.TYPE_NEVER else rt)
				l_num_bi := _is_all_number_or_bigint_like(c, lt_base)
				r_num_bi := _is_all_number_or_bigint_like(c, rt_base)
				rel_ok := (l_num_bi && r_num_bi) ||
					(!l_num_bi && !r_num_bi &&
						(is_type_comparable_to(c, lt_base, rt_base) ||
							is_type_comparable_to(c, rt_base, lt_base) ||
							is_type_assignable_to(c, lt_base, rt_base) ||
							is_type_assignable_to(c, rt_base, lt_base)))
				if !rel_ok {
					emit_diag(c, file_id, e.span, diag.DIAG_T_INVALID_OPERATOR, "invalid_relational_operands", type_string(c, lt), type_string(c, rt))
				}
			}
		}
		return ct.TYPE_BOOLEAN

	case .Equality, .Inequality, .Strict_Equality, .Strict_Inequality:
		// TS2845: Comparing with global `NaN` always returns `false` (for `==`/`===`) or `true` (for `!=`/`!==`).
		if c.diags != nil && (_is_global_nan_ref(c, file_id, e.left) || _is_global_nan_ref(c, file_id, e.right)) {
			emit_diag(c, file_id, e.span, diag.DIAG_T_INVALID_OPERATOR, "equality_with_nan", "Number.isNaN()", "NaN comparison")
			return ct.TYPE_BOOLEAN
		}
		if !either_any_err {
			// In TypeScript (`isTypeEqualityComparableTo`), comparing ANY type with `null` or
			// `undefined` using `==`/`!=`/`===`/`!==` is always allowed and never emits TS2367.
			comparing_nullish := (lf & ct.TYPE_FLAGS_NULLABLE) != {} || (rf & ct.TYPE_FLAGS_NULLABLE) != {}
			if !comparing_nullish {
				// TS2839: Comparing a fresh object or array literal by reference always returns false/true.
				if c.diags != nil && (_is_fresh_obj_or_arr_lit(e.left) || _is_fresh_obj_or_arr_lit(e.right)) {
					emit_diag(c, file_id, e.span, diag.DIAG_T_INVALID_OPERATOR, "object_literal_equality", "value comparison", "reference equality on literal")
					return ct.TYPE_BOOLEAN
				}
				if !is_type_comparable_to(c, lt, rt) && !is_type_comparable_to(c, rt, lt) &&
					!is_type_assignable_to(c, lt, rt) && !is_type_assignable_to(c, rt, lt) {
					emit_diag(
						c,
						file_id,
						e.span,
						diag.DIAG_T_INVALID_OPERATOR,
						"uncomparable_equality",
						type_string(c, lt),
						type_string(c, rt),
						"no overlap between compared types",
					)
				}
			}
		}
		return ct.TYPE_BOOLEAN

	case .In:
		// Check LHS and RHS independently so `any in t` STILL validates that `t` is assignable to `object`!
		if lt != ct.TYPE_ANY && lt != ct.TYPE_ERROR && lt != ct.TYPE_NEVER {
			key_ok := (lf & (ct.TYPE_FLAGS_STRING_LIKE | ct.TYPE_FLAGS_NUMBER_LIKE | ct.TYPE_FLAGS_ES_SYMBOL_LIKE | {.Type_Parameter, .Index})) != {}
			if !key_ok && !_is_valid_in_lhs_type(c, lt) {
				emit_diag(c, file_id, ast.expr_span(e.left), diag.DIAG_T_INVALID_OPERATOR, "invalid_in_lhs", "string | number | symbol", type_string(c, lt))
			}
		}
		if rt != ct.TYPE_ANY && rt != ct.TYPE_ERROR && rt != ct.TYPE_NEVER {
			// Match TypeScript `checkInExpression` (`checker.ts:40219`): RHS must be assignable to `object` (after stripping nullish when non-strict).
			eff_rt := rt
			if c.opts.strict_null_checks && ct.is_nullable_type(&c.store, rt) {
				emit_diag(c, file_id, ast.expr_span(e.right), diag.DIAG_T_POSSIBLY_NULLISH, "possibly_nullish", "non-nullish", type_string(c, rt))
				eff_rt, _ = ct.get_non_nullable_type(&c.store, rt)
			} else if !c.opts.strict_null_checks {
				if nn, _ := ct.get_non_nullable_type(&c.store, rt); nn != ct.TYPE_NEVER {
					eff_rt = nn
				}
			}
			if eff_rt == ct.TYPE_EMPTY_OBJECT && _get_equality_declared_type(c, file_id, e.right, eff_rt) == ct.TYPE_UNKNOWN {
				// TS2638: `{}` narrowed from `unknown` may represent a primitive value.
				emit_diag(c, file_id, ast.expr_span(e.right), diag.DIAG_T_INVALID_OPERATOR, "invalid_in_rhs", "object", "{}")
			} else if eff_rt != ct.TYPE_ANY && eff_rt != ct.TYPE_ERROR && eff_rt != ct.TYPE_NEVER &&
				!is_type_assignable_to(c, eff_rt, ct.TYPE_NON_PRIMITIVE_OBJECT) {
				emit_diag(c, file_id, ast.expr_span(e.right), diag.DIAG_T_INVALID_OPERATOR, "invalid_in_rhs", "object", type_string(c, eff_rt))
			}
		}
		return ct.TYPE_BOOLEAN

	case .Instanceof:
		if _, is_inst := ast.expr_without_parens(e.right).(^ast.Ts_Instantiation_Expr); is_inst {
			// TS2848: The right-hand side of an `instanceof` expression must not be an instantiation expression.
			emit_diag(c, file_id, ast.expr_span(e.right), diag.DIAG_T_INVALID_OPERATOR, "instanceof_instantiation_expr", "constructor", "instantiation expression")
			return ct.TYPE_BOOLEAN
		}
		if !either_any_err {
			if lt != ct.TYPE_ANY && lt != ct.TYPE_ERROR && lt != ct.TYPE_NEVER && _is_all_primitive_for_instanceof(c, lt) {
				emit_diag(c, file_id, ast.expr_span(e.left), diag.DIAG_T_INVALID_OPERATOR, "invalid_instanceof_lhs", "any | object | type parameter", type_string(c, lt))
			}
			if (rf & (ct.Type_Flags{.Object, .Non_Primitive, .Union, .Intersection, .Type_Parameter})) == {} {
				emit_diag(c, file_id, ast.expr_span(e.right), diag.DIAG_T_INVALID_OPERATOR, "invalid_instanceof_rhs", "constructor", type_string(c, rt))
			}
		}
		return ct.TYPE_BOOLEAN
	}
	return ct.TYPE_ANY
}

@(private = "package", require_results)
_get_equality_declared_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	expr: ast.Expr,
	fallback: ct.Type_Id,
) -> ct.Type_Id {
	cur := expr
	for {
		paren, is_paren := cur.(^ast.Paren_Expr)
		if !is_paren || paren == nil {
			break
		}
		cur = paren.expression
	}
	if ref, is_ref := cur.(^ast.Ident_Ref); is_ref && ref != nil {
		if atom, in_pb := lookup_pb_atom(c, ref.name); in_pb {
			if sym_id := binder.resolve_name(c.pb, file_id, ref.id, atom, binder.SYMBOL_VALUE_MASK | {.Alias}); sym_id != binder.SYMBOL_ID_NONE {
				decl_t := get_type_of_symbol(c, sym_id)
				if decl_t != ct.TYPE_NONE && decl_t != ct.TYPE_ERROR {
					return decl_t
				}
			}
		}
		return fallback
	}
	if mem, is_mem := cur.(^ast.Static_Member_Expr); is_mem && mem != nil {
		if atom, in_pb := lookup_pb_atom(c, mem.property.name); in_pb {
			obj_t := _get_cached_node_type(c, file_id, ast.expr_id(mem.object))
			if obj_t != ct.TYPE_NONE && obj_t != ct.TYPE_ERROR {
				decl_obj_t := _get_equality_declared_type(c, file_id, mem.object, obj_t)
				if prop, found := get_property_of_type(c, decl_obj_t, atom); found && prop.type_id != ct.TYPE_NONE {
					return prop.type_id
				}
			}
		}
	}
	return fallback
}

@(private = "file", require_results)
_is_all_number_like :: proc(c: ^Checker, id: ct.Type_Id, depth: int = 0) -> bool {
	if depth >= 8 {
		return false
	}
	f := ct.store_flags(&c.store, id)
	if (f & (ct.TYPE_FLAGS_NUMBER_LIKE | ct.Type_Flags{.Any, .Error_Flag, .Never})) != {} {
		return true
	}
	k := ct.store_kind(&c.store, id)
	if k == .Union {
		if u := ct.store_union(&c.store, id); u != nil {
			for m in u.types {
				if !_is_all_number_like(c, m, depth + 1) {
					return false
				}
			}
			return true
		}
	}
	if k == .Intersection {
		if inter := ct.store_intersection(&c.store, id); inter != nil {
			for m in inter.types {
				if _is_all_number_like(c, m, depth + 1) {
					return true
				}
			}
		}
	}
	if k == .Type_Parameter || k == .Indexed_Access || k == .Substitution {
		if base := get_base_constraint_type(c, id); base != ct.TYPE_NONE && base != id {
			return _is_all_number_like(c, base, depth + 1)
		}
	}
	return false
}

@(private = "file", require_results)
_is_all_bigint_like :: proc(c: ^Checker, id: ct.Type_Id, depth: int = 0) -> bool {
	if depth >= 8 {
		return false
	}
	f := ct.store_flags(&c.store, id)
	if (f & (ct.TYPE_FLAGS_BIGINT_LIKE | ct.Type_Flags{.Any, .Error_Flag, .Never})) != {} {
		return true
	}
	k := ct.store_kind(&c.store, id)
	if k == .Union {
		if u := ct.store_union(&c.store, id); u != nil {
			for m in u.types {
				if !_is_all_bigint_like(c, m, depth + 1) {
					return false
				}
			}
			return true
		}
	}
	if k == .Intersection {
		if inter := ct.store_intersection(&c.store, id); inter != nil {
			for m in inter.types {
				if _is_all_bigint_like(c, m, depth + 1) {
					return true
				}
			}
		}
	}
	if k == .Type_Parameter || k == .Indexed_Access || k == .Substitution {
		if base := get_base_constraint_type(c, id); base != ct.TYPE_NONE && base != id {
			return _is_all_bigint_like(c, base, depth + 1)
		}
	}
	return false
}

@(private = "file", require_results)
_is_all_number_or_bigint_like :: proc(c: ^Checker, id: ct.Type_Id, depth: int = 0) -> bool {
	if depth >= 8 {
		return false
	}
	f := ct.store_flags(&c.store, id)
	if (f & (ct.TYPE_FLAGS_NUMBER_LIKE | ct.TYPE_FLAGS_BIGINT_LIKE | ct.Type_Flags{.Any, .Error_Flag, .Never})) != {} {
		return true
	}
	k := ct.store_kind(&c.store, id)
	if k == .Union {
		if u := ct.store_union(&c.store, id); u != nil {
			for m in u.types {
				if !_is_all_number_or_bigint_like(c, m, depth + 1) {
					return false
				}
			}
			return true
		}
	}
	if k == .Intersection {
		if inter := ct.store_intersection(&c.store, id); inter != nil {
			for m in inter.types {
				if _is_all_number_or_bigint_like(c, m, depth + 1) {
					return true
				}
			}
		}
	}
	if k == .Type_Parameter || k == .Indexed_Access || k == .Substitution {
		if base := get_base_constraint_type(c, id); base != ct.TYPE_NONE && base != id {
			return _is_all_number_or_bigint_like(c, base, depth + 1)
		}
	}
	return false
}

@(private = "package", require_results)
_is_all_string_like :: proc(c: ^Checker, id: ct.Type_Id, depth: int = 0) -> bool {
	if depth >= 8 {
		return false
	}
	f := ct.store_flags(&c.store, id)
	if (f & (ct.TYPE_FLAGS_STRING_LIKE | ct.Type_Flags{.Never})) != {} {
		return true
	}
	k := ct.store_kind(&c.store, id)
	if k == .Union {
		if u := ct.store_union(&c.store, id); u != nil && len(u.types) > 0 {
			for m in u.types {
				if !_is_all_string_like(c, m, depth + 1) {
					return false
				}
			}
			return true
		}
	}
	if k == .Intersection {
		if inter := ct.store_intersection(&c.store, id); inter != nil {
			for m in inter.types {
				if _is_all_string_like(c, m, depth + 1) {
					return true
				}
			}
		}
	}
	if k == .Type_Parameter || k == .Indexed_Access || k == .Substitution {
		if base := get_base_constraint_type(c, id); base != ct.TYPE_NONE && base != id {
			return _is_all_string_like(c, base, depth + 1)
		}
	}
	return false
}

@(private = "file", require_results)
_contains_string_like :: proc(c: ^Checker, id: ct.Type_Id) -> bool {
	return ct.type_contains_flag(&c.store, id, ct.TYPE_FLAGS_STRING_LIKE)
}

@(private = "file", require_results)
_contains_number_like :: proc(c: ^Checker, id: ct.Type_Id) -> bool {
	return ct.type_contains_flag(&c.store, id, ct.TYPE_FLAGS_NUMBER_LIKE)
}

@(private = "file", require_results)
_contains_bigint_like :: proc(c: ^Checker, id: ct.Type_Id) -> bool {
	return ct.type_contains_flag(&c.store, id, ct.TYPE_FLAGS_BIGINT_LIKE)
}

@(private = "file", require_results)
_check_logical_expr :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Logical_Expr,
	contextual: ct.Type_Id,
) -> ct.Type_Id {
	if e == nil {
		return ct.TYPE_ERROR
	}
	lt := check_expr(c, file_id, e.left, contextual)
	if e.op == .And || e.op == .Or {
		_check_expr_truthiness(c, file_id, e.left, lt)
	}
	if e.op == .And && c.opts.strict_null_checks && c.diags != nil && !_logical_and_has_enclosing_cond_parent(c, file_id, e.id) {
		_check_uncalled_fn_in_condition(c, file_id, e, nil, nil, false)
	}
	rhs_ctx := contextual
	if (e.op == .Or || e.op == .Coalesce) && _expr_can_receive_logical_context(e.right) {
		use_lhs_ctx := rhs_ctx == ct.TYPE_NONE
		if !use_lhs_ctx {
			if fn_e, is_fn := ast.expr_without_parens(e.right).(^ast.Arrow_Function_Expr); is_fn && fn_e != nil {
				req_n := len(fn_e.params.items) if fn_e.params != nil else 0
				if _extract_contextual_call_sig(c, rhs_ctx, req_n) == ct.SIG_ID_NONE {
					use_lhs_ctx = true
				}
			}
		}
		if use_lhs_ctx && (e.op == .Coalesce || !ct.is_falsy_type(&c.store, lt)) {
			nn_l, _ := ct.get_non_nullable_type(&c.store, lt)
			nf := ct.store_flags(&c.store, nn_l)
			if nn_l != ct.TYPE_NONE && (nf & ct.Type_Flags{.Any, .Unknown, .Never, .Error_Flag}) == {} {
				rhs_ctx = nn_l
			}
		}
	}
	rt := check_expr(c, file_id, e.right, rhs_ctx)
	switch e.op {
	case .And:
		if ct.is_falsy_type(&c.store, lt) {
			return lt
		}
		// Match `tsgo` `checkBinaryLikeExpression`: under `strictNullChecks`, `lt && rt`
		// can short-circuit to any definitely-falsy part of `lt` (`false`, `0`, `""`, `0n`,
		// `null`, `undefined`, `void`, `any`, `unknown`) or evaluate to `rt`.
		if c.opts.strict_null_checks {
			falsy_l := _extract_definitely_falsy_types(c, lt)
			if falsy_l != ct.TYPE_NEVER {
				u, _ := ct.make_union2(&c.store, falsy_l, rt)
				return u
			}
		}
		return rt
	case .Or:
		if ct.is_falsy_type(&c.store, lt) {
			return rt
		}
		// Match `tsgo` `checkBinaryLikeExpression`: under `strictNullChecks`, if LHS can NEVER
		// be falsy (e.g. object types, non-empty literals, `true`), return `lt` directly without
		// unioning `rt`! Under `!strictNullChecks`, every type includes `null | undefined` (falsy),
		// so we always union with `rt` (`stringLiteralTypesAndLogicalOrExpressions01.ts`).
		// Otherwise remove strictly-falsy types (`false`, `0`, `""`, `0n`, `null`, `undefined`, `void`)
		// from `lt` before unioning with `rt` (e.g. `boolean || 2` -> `true | 2`).
		if c.opts.strict_null_checks && !_type_can_be_falsy(c, lt) {
			return lt
		}
		truthy_l := _remove_definitely_falsy_types(c, lt)
		if truthy_l == ct.TYPE_NEVER {
			return rt
		}
		u, _ := ct.make_union2(&c.store, truthy_l, rt)
		return u
	case .Coalesce:
		if c.diags != nil && _is_always_non_nullish_syntax(e.left) {
			emit_diag(c, file_id, e.span, diag.DIAG_T_INVALID_OPERATOR, "coalesce_left_never_nullish", "nullable expression", type_string(c, lt))
		}
		if c.opts.strict_null_checks && _is_instantiable_type(c, lt) {
			if !_type_can_be_nullish(c, lt) {
				return lt
			}
			nn_l := _get_non_nullable_coalesce_lhs(c, lt)
			if nn_l == ct.TYPE_NEVER {
				return rt
			}
			u, _ := ct.make_union2(&c.store, nn_l, rt)
			return u
		}
		nn_l, _ := ct.get_non_nullable_type(&c.store, lt)
		if nn_l == ct.TYPE_NEVER {
			return rt
		}
		if !ct.is_nullable_type(&c.store, lt) && (ct.store_flags(&c.store, lt) & ct.Type_Flags{.Any, .Unknown}) == {} {
			return lt
		}
		u, _ := ct.make_union2(&c.store, nn_l, rt)
		return u
	}
	return rt
}

@(private = "file", require_results)
_check_conditional_expr :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Conditional_Expr,
	contextual: ct.Type_Id,
) -> ct.Type_Id {
	if e == nil {
		return ct.TYPE_ERROR
	}
	test_t := check_expr(c, file_id, e.test)
	_check_expr_truthiness(c, file_id, e.test, test_t)
	_check_uncalled_fn_in_condition(c, file_id, e.test, nil, e.consequent)
	t1 := check_expr(c, file_id, e.consequent, contextual)
	t2 := check_expr(c, file_id, e.alternate, contextual)
	if t1 != t2 && t1 != ct.TYPE_NEVER && t2 != ct.TYPE_NEVER && t1 != ct.TYPE_ANY && t2 != ct.TYPE_ANY && t1 != ct.TYPE_ERROR && t2 != ct.TYPE_ERROR {
		// Match `tsgo` `checkConditionalExpression` (`UnionReductionSubtype`),
		// guarding against collapsing object literals into `{}` / weak types!
		if _can_subtype_reduce_union_pair(c, t1, t2) {
			return t2
		}
		if _can_subtype_reduce_union_pair(c, t2, t1) {
			return t1
		}
	}
	u, _ := ct.make_union2(&c.store, t1, t2)
	return u
}

@(private = "file", require_results)
_check_assignment_expr :: proc(c: ^Checker, file_id: binder.File_Id, e: ^ast.Assignment_Expr) -> ct.Type_Id {
	if e == nil {
		return ct.TYPE_ERROR
	}
	save_const := c.in_const_context
	c.in_const_context = false
	defer c.in_const_context = save_const

	is_write_only := e.op == .Assign
	if is_write_only {
		#partial switch _ in e.left {
		case ^ast.Array_Assign_Target, ^ast.Object_Assign_Target:
			rhs_ctx := ct.TYPE_NONE
			// Provide tuple contextual typing ONLY for non-empty array literals (`[a, b] = [1, "x"]`),
			// keeping `[]` as `never[]` so `[a = 2] = []` doesn't spuriously trigger tuple OOB.
			if arr_r, is_arr_r := ast.expr_without_parens(e.right).(^ast.Array_Expr); is_arr_r && arr_r != nil && len(arr_r.elements) > 0 {
				rhs_ctx = _peek_destructuring_contextual_type(c, file_id, e.left)
			}
			rhs_t := check_expr(c, file_id, e.right, rhs_ctx)
			_check_destructuring_assign_target(c, file_id, e.left, rhs_t)
			return rhs_t
		}
	}
	is_logical_assign := syntax.assignment_op_is_logical(e.op)
	assign_obj_t := ct.TYPE_NONE
	lhs_write_t := ct.TYPE_NONE
	lhs_t := _check_assign_target(c, file_id, e.left, is_write_only || is_logical_assign, &assign_obj_t, &lhs_write_t)
	if lhs_write_t == ct.TYPE_NONE {
		lhs_write_t = lhs_t
	}
	rhs_ctx := lhs_write_t if (e.op == .Assign || is_logical_assign) else ct.TYPE_NONE
	rhs_t: ct.Type_Id
	if fn_rhs, is_fn_rhs := ast.expr_without_parens(e.right).(^ast.Function_Node);
		is_fn_rhs && fn_rhs != nil && (e.op == .Assign || is_logical_assign) && assign_obj_t != ct.TYPE_NONE {
		save_this := c.cur_this_type
		c.cur_this_type = assign_obj_t if assign_obj_t != ct.TYPE_ERROR else ct.TYPE_ANY
		rhs_t = _check_function_expr(c, file_id, fn_rhs, rhs_ctx, false, true)
		c.cur_this_type = save_this
		_cache_node_type(c, file_id, ast.expr_id(e.right), rhs_t)
	} else {
		rhs_t = check_expr(c, file_id, e.right, rhs_ctx)
	}

	if e.op == .Assign {
		if !is_type_assignable_to(c, rhs_t, lhs_write_t) &&
			_try_widen_literal_on_compound_like_assign(c, file_id, e.left, e.right, lhs_write_t, rhs_t) {
			return rhs_t
		}
		_ = _check_assignable_with_obj_elaboration(c, file_id, e.right, rhs_t, lhs_write_t, e.span)
		return rhs_t
	}

	// Compound assignment operators (`+=`, `-=`, etc.).
	if e.op == .Addition {
		if _is_all_string_like(c, lhs_t) {
			_ = check_type_assignable_to(c, ct.TYPE_STRING, lhs_write_t, file_id, e.span)
			return ct.TYPE_STRING
		}
		if _is_all_string_like(c, rhs_t) {
			_ = check_type_assignable_to(c, ct.TYPE_STRING, lhs_write_t, file_id, e.span)
			return ct.TYPE_STRING
		}
		if (ct.store_flags(&c.store, lhs_t) & ct.Type_Flags{.Any, .Error_Flag}) != {} ||
			(ct.store_flags(&c.store, rhs_t) & ct.Type_Flags{.Any, .Error_Flag}) != {} {
			return lhs_t
		}
		if _is_all_number_like(c, lhs_t) && _is_all_number_like(c, rhs_t) {
			if lhs_write_t != lhs_t {
				_ = check_type_assignable_to(c, ct.TYPE_NUMBER, lhs_write_t, file_id, e.span)
			}
			return ct.TYPE_NUMBER
		}
		if _is_all_bigint_like(c, lhs_t) && _is_all_bigint_like(c, rhs_t) {
			if lhs_write_t != lhs_t {
				_ = check_type_assignable_to(c, ct.TYPE_BIGINT, lhs_write_t, file_id, e.span)
			}
			return ct.TYPE_BIGINT
		}
		emit_diag(c, file_id, e.span, diag.DIAG_T_INVALID_OPERATOR, "invalid_compound_add", type_string(c, lhs_t), type_string(c, rhs_t))
		return lhs_t
	}
	if e.op == .Logical_Nullish {
		_ = check_type_assignable_to(c, rhs_t, lhs_t, file_id, e.span)
		if !ct.is_nullable_type(&c.store, lhs_t) &&
			(ct.store_flags(&c.store, lhs_t) & ct.Type_Flags{.Any, .Unknown}) == {} {
			return lhs_t
		}
		nn_l, _ := ct.get_non_nullable_type(&c.store, lhs_t)
		if nn_l == ct.TYPE_NEVER {
			return rhs_t
		}
		res, _ := ct.make_union2(&c.store, nn_l, rhs_t)
		return res
	}
	if e.op == .Logical_Or {
		_ = check_type_assignable_to(c, rhs_t, lhs_t, file_id, e.span)
		if ct.is_falsy_type(&c.store, lhs_t) {
			return rhs_t
		}
		if !_type_can_be_falsy(c, lhs_t) {
			return lhs_t
		}
		truthy_l := _remove_definitely_falsy_types(c, lhs_t)
		if truthy_l == ct.TYPE_NEVER {
			return rhs_t
		}
		res, _ := ct.make_union2(&c.store, truthy_l, rhs_t)
		return res
	}
	if e.op == .Logical_And {
		_ = check_type_assignable_to(c, rhs_t, lhs_t, file_id, e.span)
		if ct.is_falsy_type(&c.store, lhs_t) {
			return lhs_t
		}
		falsy_l := _extract_definitely_falsy_types(c, lhs_t)
		if falsy_l == ct.TYPE_NEVER {
			return rhs_t
		}
		res, _ := ct.make_union2(&c.store, falsy_l, rhs_t)
		return res
	}
	// Numeric compound assignment (`-=`, `*=`, `/=`, `%=`, etc.).
	l_num := _is_all_number_like(c, lhs_t)
	r_num := _is_all_number_like(c, rhs_t)
	l_bi := _is_all_bigint_like(c, lhs_t)
	r_bi := _is_all_bigint_like(c, rhs_t)
	if l_bi && r_bi {
		if (!l_num || !r_num) && e.op == .Shift_Right_Zero_Fill {
			emit_diag(c, file_id, e.span, diag.DIAG_T_INVALID_OPERATOR, "unsigned_shift_bigint", "number", "bigint")
		}
		return lhs_t
	}
	if !(l_num && r_num) {
		emit_diag(c, file_id, e.span, diag.DIAG_T_INVALID_OPERATOR, "invalid_compound_arith", type_string(c, lhs_t), type_string(c, rhs_t))
	}
	return lhs_t
}

@(private = "package", require_results)
_check_assign_target :: proc(c: ^Checker, file_id: binder.File_Id, target: ast.Assign_Target, is_write_only: bool, out_obj_t: ^ct.Type_Id = nil, out_write_t: ^ct.Type_Id = nil) -> ct.Type_Id {
	switch t in target {
	case ^ast.Invalid_Expr:
		return ct.TYPE_ERROR
	case ^ast.Ident_Ref:
		return _check_assign_ident_ref(c, file_id, t, is_write_only, out_write_t)
	case ^ast.Static_Member_Expr:
		return _check_assign_static_member(c, file_id, t, is_write_only, out_obj_t, out_write_t)
	case ^ast.Computed_Member_Expr:
		return _check_assign_computed_member(c, file_id, t, is_write_only, out_obj_t, out_write_t)
	case ^ast.Private_Field_Expr:
		return _check_assign_private_field(c, file_id, t, is_write_only)
	case ^ast.Ts_As_Expr:
		return check_expr(c, file_id, t)
	case ^ast.Ts_Satisfies_Expr:
		return check_expr(c, file_id, t)
	case ^ast.Ts_Non_Null_Expr:
		if t != nil {
			_check_non_null_assign_const_readonly(c, file_id, t.expression)
		}
		return check_expr(c, file_id, t)
	case ^ast.Ts_Type_Assertion:
		return check_expr(c, file_id, t)
	case ^ast.Array_Assign_Target, ^ast.Object_Assign_Target:
		return ct.TYPE_ANY
	}
	return ct.TYPE_ERROR
}

@(private = "file", require_results)
_check_simple_assign_target :: proc(c: ^Checker, file_id: binder.File_Id, target: ast.Simple_Assign_Target) -> ct.Type_Id {
	switch t in target {
	case ^ast.Invalid_Expr:
		return ct.TYPE_ERROR
	case ^ast.Ident_Ref:
		return _check_assign_ident_ref(c, file_id, t, false)
	case ^ast.Static_Member_Expr:
		return _check_assign_static_member(c, file_id, t, false)
	case ^ast.Computed_Member_Expr:
		return _check_assign_computed_member(c, file_id, t, false)
	case ^ast.Private_Field_Expr:
		return _check_assign_private_field(c, file_id, t, false)
	case ^ast.Ts_As_Expr:
		return check_expr(c, file_id, t)
	case ^ast.Ts_Satisfies_Expr:
		return check_expr(c, file_id, t)
	case ^ast.Ts_Non_Null_Expr:
		if t != nil {
			_check_non_null_assign_const_readonly(c, file_id, t.expression)
		}
		return check_expr(c, file_id, t)
	case ^ast.Ts_Type_Assertion:
		return check_expr(c, file_id, t)
	}
	return ct.TYPE_ERROR
}

@(private = "file")
_check_non_null_assign_const_readonly :: proc(c: ^Checker, file_id: binder.File_Id, expr: ast.Expr) {
	cur := ast.expr_without_parens(expr)
	for {
		if nn, is_nn := cur.(^ast.Ts_Non_Null_Expr); is_nn && nn != nil {
			cur = ast.expr_without_parens(nn.expression)
			continue
		}
		break
	}
	if ref, is_ref := cur.(^ast.Ident_Ref); is_ref && ref != nil {
		if atom, ok := lookup_pb_atom(c, ref.name); ok {
			sym_id := binder.resolve_name(c.pb, file_id, ref.id, atom, binder.SYMBOL_VALUE_MASK | {.Alias})
			if sym := binder.get_symbol(c.pb, sym_id); sym != nil {
				if .Const_Variable in sym.flags {
					emit_diag(c, file_id, ref.span, diag.DIAG_T_READONLY_ASSIGN, "assign_to_const", "mutable variable", ref.name)
				} else if (.Function in sym.flags) && (sym.flags & {.Function_Scoped_Variable, .Block_Scoped_Variable, .Class, .Property}) == {} {
					emit_diag(c, file_id, ref.span, diag.DIAG_T_READONLY_ASSIGN, "assign_to_function", "mutable variable", ref.name)
				}
			}
		}
	}
}

@(private = "package", require_results)
_check_assign_ident_ref :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	ref: ^ast.Ident_Ref,
	is_write_only: bool,
	out_write_t: ^ct.Type_Id = nil,
) -> ct.Type_Id {
	t := _check_ident_ref(c, file_id, ref, !is_write_only)
	if ref == nil {
		return t
	}
	if atom, ok := lookup_pb_atom(c, ref.name); ok {
		sym_id := binder.resolve_name(c.pb, file_id, ref.id, atom, binder.SYMBOL_VALUE_MASK | {.Alias})
		if sym_id != binder.SYMBOL_ID_NONE && !is_write_only && out_write_t != nil {
			out_write_t^ = get_type_of_symbol(c, sym_id)
		}
		if sym := binder.get_symbol(c.pb, sym_id); sym != nil {
			if .Const_Variable in sym.flags {
				emit_diag(c, file_id, ref.span, diag.DIAG_T_READONLY_ASSIGN, "assign_to_const", "mutable variable", ref.name)
			} else if (.Function in sym.flags) && (sym.flags & {.Function_Scoped_Variable, .Block_Scoped_Variable, .Class, .Property}) == {} {
				emit_diag(c, file_id, ref.span, diag.DIAG_T_READONLY_ASSIGN, "assign_to_function", "mutable variable", ref.name)
			} else if (.Value_Module in sym.flags) && (sym.flags & {.Function_Scoped_Variable, .Block_Scoped_Variable, .Function, .Class, .Regular_Enum}) == {} {
				emit_diag(c, file_id, ref.span, diag.DIAG_T_READONLY_ASSIGN, "assign_to_namespace", "mutable variable", ref.name)
			}
		} else if ref.name == "undefined" {
			emit_diag(c, file_id, ref.span, diag.DIAG_T_READONLY_ASSIGN, "assign_to_readonly", "mutable variable", ref.name)
		}
	} else if ref.name == "undefined" {
		emit_diag(c, file_id, ref.span, diag.DIAG_T_READONLY_ASSIGN, "assign_to_readonly", "mutable variable", ref.name)
	}
	return t
}

// =============================================================================
// Conformance Expression Helpers (`noImplicitThis`, `delete`, TS2775, `unique symbol`)
// =============================================================================

// Cold-path fallback for `noImplicitThis` when `c.cur_this_type == ct.TYPE_NONE` and
// `c.in_non_arrow_fn` is false (covers standalone function declarations and arrows nested
// inside standalone non-arrow functions, while NEVER triggering at module top-level,
// inside classes, or inside object literal methods/properties).
@(private = "file", require_results)
_this_in_standalone_non_arrow_fn :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.This_Expr,
) -> bool {
	if c == nil || c.pb == nil || e == nil || file_id == binder.FILE_ID_NONE {
		return false
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || int(e.id) >= len(f.parents) {
		return false
	}
	cur := f.parents[e.id]
	for _ in 0 ..< 128 {
		if cur == syntax.NODE_ID_NONE || int(cur) >= len(f.nodes) {
			return false
		}
		#partial switch n in f.nodes[cur] {
		case ^ast.Arrow_Function_Expr:
			// Arrow functions lexically inherit enclosing `this`.
		case ^ast.Function_Node:
			if n == nil || n.this_param != nil {
				return false
			}
			// Check whether this Function_Node is a class method or object literal method/property.
			if int(cur) < len(f.parents) {
				par_id := f.parents[cur]
				if par_id != syntax.NODE_ID_NONE && int(par_id) < len(f.nodes) {
					#partial switch _ in f.nodes[par_id] {
					case ^ast.Method_Definition, ^ast.Object_Method_Property, ^ast.Object_Property:
						return false
					}
				}
			}
			return true
		case ^ast.Class_Node, ^ast.Program:
			return false
		}
		if int(cur) >= len(f.parents) {
			return false
		}
		cur = f.parents[cur]
	}
	return false
}

// TS2703 / TS18011 / TS2790: Validate `delete` operand (property reference, non-private, optional under strictNullChecks).
@(private = "file")
_check_delete_operand :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Unary_Expr,
) {
	if e == nil || e.argument == nil {
		return
	}
	operand := ast.expr_without_parens(e.argument)
	#partial switch op in operand {
	case ^ast.Private_Field_Expr:
		emit_diag(
			c,
			file_id,
			e.span,
			diag.DIAG_S_INVALID_DELETE,
			"delete_private_field",
			"non-private property",
			"private identifier",
			"the operand of a 'delete' operator cannot be a private identifier",
		)
		return

	case ^ast.Static_Member_Expr:
		if op == nil {
			return
		}
		obj_t := _get_cached_node_type(c, file_id, ast.expr_id(op.object))
		if obj_t == ct.TYPE_NONE {
			return
		}
		eff_obj, _ := ct.get_non_nullable_type(&c.store, obj_t)
		if (ct.store_flags(&c.store, eff_obj) & ct.Type_Flags{.Any, .Unknown, .Error_Flag, .Never}) != {} {
			return
		}
		prop_atom := intern_str(c, op.property.name)
		if prop, found := get_property_of_type(c, eff_obj, prop_atom); found {
			if .Readonly in prop.flags {
				emit_diag(c, file_id, e.span, diag.DIAG_T_READONLY_ASSIGN, "delete_readonly_property", "writable property", op.property.name)
				return
			}
			if c.opts.strict_null_checks && (.Optional not_in prop.flags) {
				emit_diag(
					c,
					file_id,
					e.span,
					diag.DIAG_T_DELETE_NON_OPTIONAL,
					"delete_non_optional",
					"optional property",
					op.property.name,
					"the operand of a 'delete' operator must be optional",
				)
			}
		}

	case ^ast.Computed_Member_Expr:
		if op == nil {
			return
		}
		obj_t := _get_cached_node_type(c, file_id, ast.expr_id(op.object))
		idx_t := _get_cached_node_type(c, file_id, ast.expr_id(op.expression))
		if obj_t == ct.TYPE_NONE || idx_t == ct.TYPE_NONE {
			return
		}
		eff_obj, _ := ct.get_non_nullable_type(&c.store, obj_t)
		if (ct.store_flags(&c.store, eff_obj) & ct.Type_Flags{.Any, .Unknown, .Error_Flag, .Never}) != {} {
			return
		}
		if _is_index_readonly(c, eff_obj, idx_t) {
			emit_diag(c, file_id, e.span, diag.DIAG_T_READONLY_ASSIGN, "delete_readonly_index", "writable index", type_string(c, eff_obj))
			return
		}
		if lit_ptr := ct.store_literal(&c.store, idx_t); lit_ptr != nil && lit_ptr.kind == .String {
			lit_atom := lit_ptr.str_atom
			lit_raw := lit_ptr.raw_text
			if prop, found := get_property_of_type(c, eff_obj, lit_atom); found {
				if .Readonly in prop.flags {
					emit_diag(c, file_id, e.span, diag.DIAG_T_READONLY_ASSIGN, "delete_readonly_property", "writable property", lit_raw)
					return
				}
				if c.opts.strict_null_checks && (.Optional not_in prop.flags) {
					emit_diag(
						c,
						file_id,
						e.span,
						diag.DIAG_T_DELETE_NON_OPTIONAL,
						"delete_non_optional",
						"optional property",
						lit_raw,
						"the operand of a 'delete' operator must be optional",
					)
				}
			}
		}

	case:
		emit_diag(
			c,
			file_id,
			e.span,
			diag.DIAG_S_INVALID_DELETE,
			"invalid_delete_operand",
			"property reference",
			"non-property expression",
			"the operand of a 'delete' operator must be a property reference",
		)
	}
}

// =============================================================================
// Const Enum Value / Isolated Ambient Const Enum Checks
// =============================================================================

@(private = "package", require_results)
_expr_is_declaration_file :: proc "contextless" (c: ^Checker, file_id: binder.File_Id) -> bool {
	if c == nil || c.prog == nil || file_id == binder.FILE_ID_NONE || int(file_id) >= len(c.prog.files) {
		return false
	}
	return c.prog.files[file_id].is_declaration_file
}

@(private = "file", require_results)
_is_ambient_const_enum :: proc(c: ^Checker, sym: ^binder.Check_Symbol) -> bool {
	if sym == nil {
		return false
	}
	decl_it := binder.symbol_decl_iter(c.pb, sym)
	for ref in binder.symbol_decl_next(&decl_it) {
		if _expr_is_declaration_file(c, ref.file) {
			return true
		}
		f := binder.get_file(c.pb, ref.file)
		if f != nil && int(ref.node) < len(f.nodes) {
			if ed, ok := f.nodes[ref.node].(^ast.Ts_Enum_Declaration); ok && ed != nil && ed.declare {
				return true
			}
		}
	}
	return false
}

@(private = "file", require_results)
_is_valid_const_enum_ref :: proc(c: ^Checker, file_id: binder.File_Id, ref: ^ast.Ident_Ref) -> bool {
	if c == nil || c.pb == nil || ref == nil || file_id == binder.FILE_ID_NONE {
		return true
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || int(ref.id) >= len(f.parents) {
		return true
	}
	cur_id := ref.id
	par_id := f.parents[cur_id]
	for _ in 0 ..< 32 {
		if par_id == syntax.NODE_ID_NONE || int(par_id) >= len(f.nodes) {
			return false
		}
		if pe, is_pe := f.nodes[par_id].(^ast.Paren_Expr); is_pe && pe != nil {
			cur_id = par_id
			if int(cur_id) >= len(f.parents) {
				return false
			}
			par_id = f.parents[cur_id]
			continue
		}
		break
	}
	#partial switch par in f.nodes[par_id] {
	case ^ast.Static_Member_Expr:
		return par != nil && ast.expr_id(par.object) == cur_id
	case ^ast.Computed_Member_Expr:
		return par != nil && ast.expr_id(par.object) == cur_id
	case ^ast.Export_Default_Declaration, ^ast.Ts_Export_Assignment:
		return true
	}
	return false
}

// =============================================================================
// Implicit `arguments`, Branded Primitive Intersections, & Generator Inference
// =============================================================================

// Return true iff `node_id` is lexically inside a non-arrow `Function_Node`
// (passing through lexically transparent `Arrow_Function_Expr`s, and stopping at
// class field initializers, static blocks, and module top-level).
@(private = "file", require_results)
_node_in_non_arrow_fn :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	node_id: syntax.Node_Id,
) -> bool {
	if c == nil || c.pb == nil || file_id == binder.FILE_ID_NONE {
		return false
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || node_id == syntax.NODE_ID_NONE || int(node_id) >= len(f.parents) {
		return c.in_non_arrow_fn
	}
	cur := f.parents[node_id]
	for _ in 0 ..< 256 {
		if cur == syntax.NODE_ID_NONE || int(cur) >= len(f.nodes) {
			return false
		}
		#partial switch _ in f.nodes[cur] {
		case ^ast.Function_Node:
			return true
		case ^ast.Arrow_Function_Expr:
			// Arrow functions inherit enclosing `arguments` from an outer non-arrow function.
		case ^ast.Static_Block, ^ast.Property_Definition, ^ast.Accessor_Property, ^ast.Program:
			return false
		}
		if int(cur) >= len(f.parents) {
			return false
		}
		cur = f.parents[cur]
	}
	return false
}

// Resolve implicit `arguments: IArguments` inside non-arrow functions (and nested arrows).
@(private = "file", require_results)
_resolve_implicit_arguments_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	ref: ^ast.Ident_Ref,
) -> (ct.Type_Id, bool) {
	if ref == nil || ref.name != "arguments" {
		return ct.TYPE_NONE, false
	}
	if !_node_in_non_arrow_fn(c, file_id, ref.id) {
		return ct.TYPE_NONE, false
	}
	if iargs_atom, ok := lookup_pb_atom(c, "IArguments"); ok {
		if sym_id, found := binder.symbol_table_pool_get(&c.pb.tables, c.pb.globals, iargs_atom); found {
			if t := get_declared_type_of_symbol(c, sym_id); t != ct.TYPE_NONE && t != ct.TYPE_ERROR {
				return t, true
			}
		}
	}
	// Fallback when `noLib` omits `IArguments`: prefer `ArrayLike<any>`, else `any[]`.
	if al_atom, ok := lookup_pb_atom(c, "ArrayLike"); ok {
		if sym_id, found := binder.symbol_table_pool_get(&c.pb.tables, c.pb.globals, al_atom); found {
			if base_t := get_declared_type_of_symbol(c, sym_id); base_t != ct.TYPE_NONE && base_t != ct.TYPE_ERROR {
				args := [1]ct.Type_Id{ct.TYPE_ANY}
				if inst, err := ct.make_type_reference(&c.store, base_t, args[:]); err == nil && inst != ct.TYPE_NONE {
					return inst, true
				}
			}
		}
	}
	return make_array_type(c, ct.TYPE_ANY, false), true
}

// Valid LHS types for the `in` operator: `string | number | symbol`, type parameters,
// `keyof`, unions, and branded primitive intersections (e.g. `"lazy" & { __brand: "lazy" }`).
@(private = "file", require_results)
_is_valid_in_lhs_type :: proc(c: ^Checker, id: ct.Type_Id, depth: int = 0) -> bool {
	if depth >= 8 || id == ct.TYPE_NONE {
		return false
	}
	f := ct.store_flags(&c.store, id)
	if (f & (ct.TYPE_FLAGS_STRING_LIKE | ct.TYPE_FLAGS_NUMBER_LIKE | ct.TYPE_FLAGS_ES_SYMBOL_LIKE |
		{.Any, .Error_Flag, .Never, .Type_Parameter, .Index})) != {} {
		return true
	}
	#partial switch ct.store_kind(&c.store, id) {
	case .Union:
		return true
	case .Intersection:
		if inter := ct.store_intersection(&c.store, id); inter != nil {
			for m in inter.types {
				if _is_valid_in_lhs_type(c, m, depth + 1) {
					return true
				}
			}
		}
	case .Substitution, .Conditional, .Indexed_Access:
		if base := get_base_constraint_type(c, id); base != ct.TYPE_NONE && base != id {
			return _is_valid_in_lhs_type(c, base, depth + 1)
		}
	}
	return false
}

@(private = "package", require_results)
_is_super_expr :: proc "contextless" (expr: ast.Expr) -> bool {
	if expr == nil {
		return false
	}
	_, ok := ast.expr_without_parens(expr).(^ast.Super_Expr)
	return ok
}

@(private = "package", require_results)
_class_node_for_symbol :: proc(c: ^Checker, sym_id: binder.Symbol_Id) -> ^ast.Class_Node {
	if sym_id == binder.SYMBOL_ID_NONE {
		return nil
	}
	sym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, sym_id))
	if sym == nil || !binder.symbol_has_decls(sym) {
		return nil
	}
	it := binder.symbol_decl_iter(c.pb, sym)
	for ref in binder.symbol_decl_next(&it) {
		f := binder.get_file(c.pb, ref.file)
		if f == nil || int(ref.node) >= len(f.nodes) {
			continue
		}
		if cls, ok := f.nodes[ref.node].(^ast.Class_Node); ok && cls != nil {
			return cls
		}
	}
	return nil
}

@(private = "file", require_results)
_super_enclosing_context :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	node_id: syntax.Node_Id,
) -> (in_obj_method: bool, in_invalid_fn: bool, is_static: bool, cls: ^ast.Class_Node) {
	if c == nil || c.pb == nil || file_id == binder.FILE_ID_NONE || node_id == syntax.NODE_ID_NONE {
		return false, false, false, nil
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || int(node_id) >= len(f.parents) {
		return false, false, false, nil
	}
	cur := f.parents[node_id]
	for _ in 0 ..< 128 {
		if cur == syntax.NODE_ID_NONE || int(cur) >= len(f.nodes) {
			break
		}
		#partial switch n in f.nodes[cur] {
		case ^ast.Object_Method_Property:
			return true, false, false, nil
		case ^ast.Arrow_Function_Expr:
			// Arrow functions inherit enclosing `super` context lexically.
		case ^ast.Function_Node:
			// Regular function is ONLY valid for `super` if it is a class Method_Definition
			// or Object_Method_Property.
			par_id := f.parents[cur] if int(cur) < len(f.parents) else syntax.NODE_ID_NONE
			if par_id != syntax.NODE_ID_NONE && int(par_id) < len(f.nodes) {
				#partial switch pn in f.nodes[par_id] {
				case ^ast.Method_Definition:
					if pn != nil && (.Static in pn.flags) {
						is_static = true
					}
				case ^ast.Object_Method_Property:
					return true, false, false, nil
				case:
					return false, true, false, nil
				}
			} else {
				return false, true, false, nil
			}
		case ^ast.Static_Block:
			is_static = true
		case ^ast.Property_Definition:
			if n != nil && (.Static in n.flags) {
				is_static = true
			}
		case ^ast.Accessor_Property:
			if n != nil && (.Static in n.flags) {
				is_static = true
			}
		case ^ast.Method_Definition:
			if n != nil && (.Static in n.flags) {
				is_static = true
			}
		case ^ast.Class_Node:
			return false, false, is_static, n
		case ^ast.Program:
			return false, false, false, nil
		}
		if int(cur) >= len(f.parents) {
			break
		}
		cur = f.parents[cur]
	}
	return false, false, is_static, nil
}

@(private = "file", require_results)
_is_side_effect_free :: proc(expr: ast.Expr) -> bool {
	if expr == nil {
		return false
	}
	cur := ast.expr_without_parens(expr)
	#partial switch e in cur {
	case ^ast.Ident_Ref, ^ast.String_Literal, ^ast.RegExp_Literal, ^ast.Numeric_Literal,
	     ^ast.BigInt_Literal, ^ast.Boolean_Literal, ^ast.Null_Literal, ^ast.This_Expr,
	     ^ast.Function_Node, ^ast.Class_Node, ^ast.Arrow_Function_Expr,
	     ^ast.Array_Expr, ^ast.Object_Expr, ^ast.Ts_Non_Null_Expr,
	     ^ast.Jsx_Element, ^ast.Jsx_Fragment:
		return true
	case ^ast.Template_Literal:
		if e == nil {
			return true
		}
		for sub in e.expressions {
			if !_is_side_effect_free(sub) {
				return false
			}
		}
		return true
	case ^ast.Conditional_Expr:
		if e == nil {
			return false
		}
		return _is_side_effect_free(e.test) && _is_side_effect_free(e.consequent) && _is_side_effect_free(e.alternate)
	case ^ast.Binary_Expr:
		if e == nil {
			return false
		}
		return _is_side_effect_free(e.left) && _is_side_effect_free(e.right)
	case ^ast.Logical_Expr:
		if e == nil {
			return false
		}
		return _is_side_effect_free(e.left) && _is_side_effect_free(e.right)
	case ^ast.Unary_Expr:
		if e == nil {
			return false
		}
		#partial switch e.op {
		case .Typeof, .Logical_Not, .Unary_Plus, .Unary_Negation, .Bitwise_Not:
			return true
		}
	case ^ast.Ts_As_Expr:
		return e != nil && _is_side_effect_free(e.expression)
	case ^ast.Ts_Type_Assertion:
		return e != nil && _is_side_effect_free(e.expression)
	case ^ast.Ts_Satisfies_Expr:
		return e != nil && _is_side_effect_free(e.expression)
	}
	return false
}

// Fast-path TDZ validation (TS2448 / TS2449) for block-scoped `let`/`const` and `class` declarations.
@(private = "file")
_check_ident_tdz :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	ref: ^ast.Ident_Ref,
	sym: ^binder.Check_Symbol,
) {
	if c == nil || c.pb == nil || ref == nil || sym == nil || _expr_is_declaration_file(c, file_id) {
		return
	}
	decl_ref := binder.symbol_first_decl(sym)
	if decl_ref.file != file_id || decl_ref.node == syntax.NODE_ID_NONE {
		return
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || int(decl_ref.node) >= len(f.nodes) || int(ref.id) >= len(f.parents) {
		return
	}
	decl_node := f.nodes[decl_ref.node]
	decl_span: sp.Span
	#partial switch dn in decl_node {
	case ^ast.Variable_Declarator:
		if dn == nil || ref.span.start >= dn.span.end {
			return
		}
		// Skip ambient `declare let/const` declarations.
		if int(dn.id) < len(f.parents) {
			vpar := f.parents[dn.id]
			if vpar != syntax.NODE_ID_NONE && int(vpar) < len(f.nodes) {
				if vd, is_vd := f.nodes[vpar].(^ast.Variable_Declaration); is_vd && vd != nil && vd.declare {
					return
				}
			}
		}
		decl_span = dn.span
	case ^ast.Binding_Ident:
		if dn == nil {
			return
		}
		decl_span = dn.span
		// For destructured bindings (`let [{ ...a }, b = a] = ...`), a reference AFTER `a`'s own
		// Binding_Ident inside a sibling pattern element is VALID; only references BEFORE `a` or
		// inside the RHS initializer (`vd.init`) are in TDZ!
		vd_init_span: sp.Span
		has_vd_init := false
		cur := dn.id
		parent_walk: for _ in 0 ..< 12 {
			if int(cur) >= len(f.parents) {
				break
			}
			pid := f.parents[cur]
			if pid == syntax.NODE_ID_NONE || int(pid) >= len(f.nodes) {
				break
			}
			#partial switch pn in f.nodes[pid] {
			case ^ast.Variable_Declarator:
				if pn != nil {
					if int(pn.id) < len(f.parents) {
						vpar := f.parents[pn.id]
						if vpar != syntax.NODE_ID_NONE && int(vpar) < len(f.nodes) {
							if vd, is_vd := f.nodes[vpar].(^ast.Variable_Declaration); is_vd && vd != nil && vd.declare {
								return
							}
						}
					}
					if pn.init != nil {
						vd_init_span = ast.expr_span(pn.init)
						has_vd_init = true
					}
				}
				break parent_walk
			case ^ast.Formal_Parameter, ^ast.Catch_Clause, ^ast.Function_Node, ^ast.Arrow_Function_Expr:
				return
			}
			cur = pid
		}
		in_init := has_vd_init && ref.span.start >= vd_init_span.start && ref.span.end <= vd_init_span.end
		if !in_init && ref.span.start >= decl_span.end {
			return
		}
		if in_init {
			decl_span.end = vd_init_span.end
		}
	case ^ast.Class_Node:
		if dn == nil || ref.span.start >= dn.span.end || (.Declare in dn.flags) {
			return
		}
		// Class heritage `extends C` and computed property names `[C.x]` are evaluated before
		// class initialization finishes, while body methods/static blocks/fields are deferred.
		decl_span = dn.span
	case ^ast.Ts_Enum_Declaration:
		// TS2450: Block-scoped `enum` and `const enum` cannot be referenced before their declaration.
		if dn == nil || ref.span.start >= dn.span.start || dn.declare {
			return
		}
		decl_span = dn.span
	case:
		return
	}

	// Single integer fast-path reject (FALSE for 99.9% of identifier lookups!).
	if ref.span.start >= decl_span.end {
		return
	}
	// A `switch (x) { case 1: let x; }` discriminant evaluates in the outer scope before entering
	// the switch block, so `let x` inside a `case` clause is NOT a TDZ violation for `switch (x)`.
	if _is_switch_discriminant_vs_case_decl(f, ref.id, decl_ref.node) {
		return
	}

	// Verify `ref` and `decl` share the same synchronous execution container (no intervening
	// function/arrow/method/instance-field/type-node boundary).
	ref_exec_container := _immediate_exec_container(f, ref.id)
	decl_exec_container := _immediate_exec_container(f, decl_ref.node)
	if ref_exec_container != decl_exec_container {
		return
	}
	// Inside a class declaration's own body, the class name IS accessible in static fields/blocks,
	// EXCEPT inside computed property names (`get [C.x]() {}`) which evaluate during class creation (TS2449)!
	if cls_dn, is_cls := decl_node.(^ast.Class_Node); is_cls && cls_dn != nil {
		if cls_dn.body != nil && ref.span.start >= cls_dn.body.span.start && ref.span.end <= cls_dn.body.span.end {
			if !_node_in_class_computed_prop_name(c, file_id, ref.id) {
				return
			}
		}
	}
	// Skip if `ref` is inside a type position (`typeof x`, type annotation, etc.).
	if _node_in_type_position(f, ref.id) {
		return
	}

	tag := "var_used_before_declaration"
	if .Class in sym.flags {
		tag = "class_used_before_declaration"
	} else if (.Regular_Enum in sym.flags) || (.Const_Enum in sym.flags) {
		tag = "enum_used_before_declaration"
	}
	emit_diag(c, file_id, ref.span, diag.DIAG_T_DEFINITE_ASSIGNMENT, tag, "initialized declaration", ref.name)
}

// Fast-path TS2449 check for namespace-qualified class references (e.g. `class D extends a.C`)
// where `C` is a non-ambient class declared later in the same synchronous execution container.
@(private = "package")
_check_class_member_tdz :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	node_id: syntax.Node_Id,
	span: sp.Span,
	name: string,
	sym: ^binder.Check_Symbol,
) {
	decl_ref := binder.symbol_first_decl(sym)
	if decl_ref.file != file_id || decl_ref.node == syntax.NODE_ID_NONE {
		return
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || int(decl_ref.node) >= len(f.nodes) || int(node_id) >= len(f.parents) {
		return
	}
	cls_dn, is_cls := f.nodes[decl_ref.node].(^ast.Class_Node)
	if !is_cls || cls_dn == nil || (.Declare in cls_dn.flags) || span.start >= cls_dn.span.end {
		return
	}
	if _immediate_exec_container(f, node_id) != _immediate_exec_container(f, decl_ref.node) {
		return
	}
	if cls_dn.body != nil && span.start >= cls_dn.body.span.start && span.end <= cls_dn.body.span.end {
		if !_node_in_class_computed_prop_name(c, file_id, node_id) {
			return
		}
	}
	if _node_in_type_position(f, node_id) {
		return
	}
	emit_diag(c, file_id, span, diag.DIAG_T_DEFINITE_ASSIGNMENT, "class_used_before_declaration", "initialized declaration", name)
}

@(private = "file", require_results)
_immediate_exec_container :: proc "contextless" (f: ^binder.File_Bind_Result, node_id: syntax.Node_Id) -> syntax.Node_Id {
	if f == nil || node_id == syntax.NODE_ID_NONE || int(node_id) >= len(f.parents) {
		return syntax.NODE_ID_NONE
	}
	cur := f.parents[node_id]
	for _ in 0 ..< 128 {
		if cur == syntax.NODE_ID_NONE || int(cur) >= len(f.nodes) {
			return syntax.NODE_ID_NONE
		}
		#partial switch n in f.nodes[cur] {
		case ^ast.Function_Node, ^ast.Arrow_Function_Expr, ^ast.Program:
			return cur
		case ^ast.Property_Definition:
			// Static field initializers execute synchronously with the enclosing class; instance fields are deferred.
			if n != nil && (.Static not_in n.flags) {
				return cur
			}
		case ^ast.Accessor_Property:
			if n != nil && (.Static not_in n.flags) {
				return cur
			}
		}
		if int(cur) >= len(f.parents) {
			return syntax.NODE_ID_NONE
		}
		cur = f.parents[cur]
	}
	return syntax.NODE_ID_NONE
}

@(private = "file", require_results)
_is_switch_discriminant_vs_case_decl :: proc "contextless" (
	f: ^binder.File_Bind_Result,
	ref_id: syntax.Node_Id,
	decl_id: syntax.Node_Id,
) -> bool {
	if f == nil || ref_id == syntax.NODE_ID_NONE || decl_id == syntax.NODE_ID_NONE {
		return false
	}
	cur := ref_id
	for _ in 0 ..< 32 {
		if cur == syntax.NODE_ID_NONE || int(cur) >= len(f.parents) {
			return false
		}
		pid := f.parents[cur]
		if pid == syntax.NODE_ID_NONE || int(pid) >= len(f.nodes) {
			return false
		}
		if sw, is_sw := f.nodes[pid].(^ast.Switch_Stmt); is_sw && sw != nil && sw.discriminant != nil {
			if ast.expr_id(sw.discriminant) == cur {
				// Confirm `decl_id` is inside this same `Switch_Stmt` (in a `case` clause).
				dcur := decl_id
				for _ in 0 ..< 32 {
					if dcur == syntax.NODE_ID_NONE || int(dcur) >= len(f.parents) {
						return false
					}
					dp := f.parents[dcur]
					if dp == pid {
						return true
					}
					dcur = dp
				}
				return false
			}
		}
		#partial switch _ in f.nodes[pid] {
		case ^ast.Function_Node, ^ast.Arrow_Function_Expr, ^ast.Block_Stmt, ^ast.Program:
			return false
		}
		cur = pid
	}
	return false
}

@(private = "file", require_results)
_node_in_type_position :: proc "contextless" (f: ^binder.File_Bind_Result, node_id: syntax.Node_Id) -> bool {
	if f == nil || node_id == syntax.NODE_ID_NONE || int(node_id) >= len(f.parents) {
		return false
	}
	cur := f.parents[node_id]
	for _ in 0 ..< 32 {
		if cur == syntax.NODE_ID_NONE || int(cur) >= len(f.nodes) {
			return false
		}
		#partial switch n in f.nodes[cur] {
		case ^ast.Ts_Type_Query,
		     ^ast.Ts_Type_Reference,
		     ^ast.Ts_Type_Literal,
		     ^ast.Ts_Type_Alias_Declaration,
		     ^ast.Ts_Interface_Declaration,
		     ^ast.Ts_Property_Signature,
		     ^ast.Ts_Method_Signature,
		     ^ast.Ts_Call_Signature_Declaration,
		     ^ast.Ts_Construct_Signature_Declaration,
		     ^ast.Ts_Index_Signature:
			return true
		case ^ast.Class_Node:
			if n != nil && (.Declare in n.flags) {
				return true
			}
		case ^ast.Program, ^ast.Function_Body, ^ast.Block_Stmt:
			return false
		}
		if int(cur) >= len(f.parents) {
			return false
		}
		cur = f.parents[cur]
	}
	return false
}

// TS2729: Property 'x' is used before its initialization (inside class field initializers & static blocks).
@(private = "package")
_check_property_used_before_init :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	access_node: syntax.Node_Id,
	prop_span: sp.Span,
	obj_expr: ast.Expr,
	effective_obj: ct.Type_Id,
	prop_atom: str.Atom,
	prop_str: string,
	is_write_only: bool = false,
) {
	if c == nil || c.pb == nil || access_node == syntax.NODE_ID_NONE {
		return
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || int(access_node) >= len(f.parents) {
		return
	}

	// Walk parents to verify we are directly inside a class field initializer or static block
	// (NOT inside a deferred arrow/function/method body or nested class!).
	init_elem_span: sp.Span
	init_is_static := false
	found_init := false
	owner_cls_id := syntax.NODE_ID_NONE
	owner_cls_sym := binder.SYMBOL_ID_NONE

	cur := f.parents[access_node]
	for _ in 0 ..< 64 {
		if cur == syntax.NODE_ID_NONE || int(cur) >= len(f.nodes) {
			return
		}
		#partial switch n in f.nodes[cur] {
		case ^ast.Arrow_Function_Expr, ^ast.Function_Node, ^ast.Method_Definition:
			return
		case ^ast.Property_Definition:
			if n != nil && !found_init {
				init_elem_span = n.span
				init_is_static = .Static in n.flags
				found_init = true
			}
		case ^ast.Accessor_Property:
			if n != nil && !found_init {
				init_elem_span = n.span
				init_is_static = .Static in n.flags
				found_init = true
			}
		case ^ast.Static_Block:
			if n != nil && !found_init {
				init_elem_span = n.span
				init_is_static = true
				found_init = true
			}
		case ^ast.Class_Node:
			if !found_init || n == nil {
				return
			}
			cls_sym := _node_symbol(c, file_id, n.id)
			if cls_sym == binder.SYMBOL_ID_NONE {
				return
			}
			owner_cls_id = n.id
			owner_cls_sym = binder.get_canonical_symbol(c.pb, cls_sym)
			break
		}
		if owner_cls_id != syntax.NODE_ID_NONE {
			break
		}
		if int(cur) >= len(f.parents) {
			return
		}
		cur = f.parents[cur]
	}
	if !found_init || owner_cls_id == syntax.NODE_ID_NONE || owner_cls_sym == binder.SYMBOL_ID_NONE {
		return
	}

	// Receiver must be `this` or an identifier resolving to `owner_cls_sym`!
	is_this := _is_this_expr(obj_expr)
	is_cur_cls_ident := false
	if !is_this {
		if ref, is_ref := ast.expr_without_parens(obj_expr).(^ast.Ident_Ref); is_ref && ref != nil {
			if atom, in_pb := lookup_pb_atom(c, ref.name); in_pb {
				sym_id := binder.resolve_name(c.pb, file_id, ref.id, atom, binder.SYMBOL_VALUE_MASK | {.Alias})
				if sym_id != binder.SYMBOL_ID_NONE &&
					binder.get_canonical_symbol(c.pb, sym_id) == owner_cls_sym {
					is_cur_cls_ident = true
				}
			}
		}
	}
	if !is_this && !is_cur_cls_ident {
		return
	}
	// Instance field referencing `C.staticField` is legal (static fields initialize before instance construction).
	if !init_is_static && is_cur_cls_ident {
		return
	}

	prop, has_prop := get_property_of_type(c, effective_obj, prop_atom)
	if !has_prop || prop.decl.file != file_id || prop.decl.node == syntax.NODE_ID_NONE || int(prop.decl.node) >= len(f.nodes) {
		return
	}
	if .Inherited in prop.flags {
		return
	}
	// Verify declared property is an own field/accessor (or ES2022 parameter property) of the SAME class,
	// declared at or after the current initializer!
	prop_decl := f.nodes[prop.decl.node]
	#partial switch pd in prop_decl {
	case ^ast.Property_Definition:
		if pd == nil || (.Declare in pd.flags) || (.Abstract in pd.flags) || (.Optional in pd.flags) {
			return
		}
		if (.Static in pd.flags) != init_is_static {
			return
		}
		// Match TypeScript `checker.ts:3009, 35096`: report TS2729 when the property is declared at or
		// after the current initializer, OR when declared earlier without an initializer or `!` assertion
		// (for `useDefineForClassFields` / ES2022+, or when not inherited from an ancestor class).
		uninit_redecl := !is_write_only && !init_is_static && is_this && pd.value == nil && (.Definite not_in pd.flags) &&
			(c.opts.target >= .ES2022 || !_class_ancestor_has_prop(c, owner_cls_sym, prop_atom))
		if pd.span.start >= init_elem_span.start || uninit_redecl {
			emit_diag(c, file_id, prop_span, diag.DIAG_T_DEFINITE_ASSIGNMENT, "property_used_before_init", "initialized property", prop_str)
		}
	case ^ast.Accessor_Property:
		if pd == nil || (.Declare in pd.flags) || (.Abstract in pd.flags) {
			return
		}
		if (.Static in pd.flags) != init_is_static {
			return
		}
		if pd.span.start >= init_elem_span.start {
			emit_diag(c, file_id, prop_span, diag.DIAG_T_DEFINITE_ASSIGNMENT, "property_used_before_init", "initialized property", prop_str)
		}
	case ^ast.Formal_Parameter:
		// Under ES2022+ (`useDefineForClassFields`), instance field initializers run BEFORE constructor
		// parameter properties are assigned!
		if !init_is_static && c.opts.target >= .ES2022 {
			emit_diag(c, file_id, prop_span, diag.DIAG_T_DEFINITE_ASSIGNMENT, "property_used_before_init", "initialized property", prop_str)
		}
	}
}

@(private = "file", require_results)
_is_all_primitive_for_instanceof :: proc(c: ^Checker, id: ct.Type_Id, depth: int = 0) -> bool {
	if id == ct.TYPE_NONE || depth >= 8 {
		return false
	}
	f := ct.store_flags(&c.store, id)
	PRIM_MASK :: ct.TYPE_FLAGS_STRING_LIKE | ct.TYPE_FLAGS_NUMBER_LIKE | ct.TYPE_FLAGS_BOOLEAN_LIKE |
		ct.TYPE_FLAGS_BIGINT_LIKE | ct.TYPE_FLAGS_ES_SYMBOL_LIKE | ct.TYPE_FLAGS_NULLABLE | ct.Type_Flags{.Void}
	if (f & PRIM_MASK) != {} {
		return true
	}
	if ct.store_kind(&c.store, id) == .Union {
		if u := ct.store_union(&c.store, id); u != nil && len(u.types) > 0 {
			for m in u.types {
				if !_is_all_primitive_for_instanceof(c, m, depth + 1) {
					return false
				}
			}
			return true
		}
	}
	return false
}

@(private = "file")
_Predicate_Semantics :: enum u8 {
	None      = 0,
	Always    = 1,
	Never     = 2,
	Sometimes = 3,
}

@(private = "file", require_results)
_skip_outer_exprs_for_truthy :: proc "contextless" (expr: ast.Expr) -> ast.Expr {
	cur := expr
	for cur != nil {
		#partial switch e in cur {
		case ^ast.Paren_Expr:
			cur = e.expression
		case ^ast.Ts_Non_Null_Expr:
			cur = e.expression
		case ^ast.Ts_Satisfies_Expr:
			cur = e.expression
		case:
			return cur
		}
	}
	return nil
}

@(private = "file", require_results)
_get_syntactic_truthy_semantics :: proc(c: ^Checker, file_id: binder.File_Id, expr: ast.Expr, depth: int = 0) -> _Predicate_Semantics {
	if expr == nil || depth >= 16 {
		return .Sometimes
	}
	cur := _skip_outer_exprs_for_truthy(expr)
	if cur == nil {
		return .Sometimes
	}
	#partial switch e in cur {
	case ^ast.Numeric_Literal:
		if e.raw == "0" || e.raw == "1" {
			return .Sometimes
		}
		return .Always
	case ^ast.BigInt_Literal:
		if e.raw == "0n" {
			return .Sometimes
		}
		return .Always
	case ^ast.Array_Expr, ^ast.Arrow_Function_Expr, ^ast.Class_Node, ^ast.Function_Node,
	     ^ast.Jsx_Element, ^ast.Jsx_Fragment, ^ast.Object_Expr, ^ast.RegExp_Literal:
		return .Always
	case ^ast.Null_Literal:
		return .Never
	case ^ast.Unary_Expr:
		if e.op == .Void {
			return .Never
		}
	case ^ast.String_Literal:
		return .Always if len(e.value) != 0 else .Never
	case ^ast.Template_Literal:
		if len(e.expressions) == 0 && len(e.quasis) > 0 {
			return .Always if len(e.quasis[0].cooked) != 0 else .Never
		}
	case ^ast.Conditional_Expr:
		s1 := _get_syntactic_truthy_semantics(c, file_id, e.consequent, depth + 1)
		s2 := _get_syntactic_truthy_semantics(c, file_id, e.alternate, depth + 1)
		return _Predicate_Semantics(u8(s1) | u8(s2))
	case ^ast.Ident_Ref:
		if e.name == "undefined" {
			if atom, in_pb := lookup_pb_atom(c, e.name); !in_pb ||
				binder.resolve_name(c.pb, file_id, e.id, atom, binder.SYMBOL_VALUE_MASK | {.Alias}) == binder.SYMBOL_ID_NONE {
				return .Never
			}
		}
	}
	return .Sometimes
}

@(private = "file", require_results)
_node_in_callback_inside_node :: proc "contextless" (
	f: ^binder.File_Bind_Result,
	node_id: syntax.Node_Id,
	ancestor_id: syntax.Node_Id,
) -> bool {
	if f == nil || node_id == syntax.NODE_ID_NONE || ancestor_id == syntax.NODE_ID_NONE || int(node_id) >= len(f.parents) {
		return false
	}
	saw_cb := false
	cur := f.parents[node_id]
	for _ in 0 ..< 128 {
		if cur == syntax.NODE_ID_NONE || int(cur) >= len(f.nodes) {
			return false
		}
		if cur == ancestor_id {
			return saw_cb
		}
		#partial switch _ in f.nodes[cur] {
		case ^ast.Arrow_Function_Expr, ^ast.Function_Node:
			saw_cb = true
		}
		if int(cur) >= len(f.parents) {
			return false
		}
		cur = f.parents[cur]
	}
	return false
}

@(private = "file", require_results)
_type_can_be_nullish :: proc(c: ^Checker, t: ct.Type_Id, depth: int = 0) -> bool {
	if t == ct.TYPE_NONE || depth >= 6 {
		return false
	}
	if t == ct.TYPE_ANY || t == ct.TYPE_UNKNOWN || ct.is_nullable_type(&c.store, t) {
		return true
	}
	tk := ct.store_kind(&c.store, t)
	if tk == .Union {
		if u := ct.store_union(&c.store, t); u != nil {
			for m in u.types {
				if _type_can_be_nullish(c, m, depth + 1) {
					return true
				}
			}
		}
		return false
	}
	if tk == .Intersection {
		if inter := ct.store_intersection(&c.store, t); inter != nil && len(inter.types) > 0 {
			for m in inter.types {
				if !_type_can_be_nullish(c, m, depth + 1) {
					return false
				}
			}
			return true
		}
		return false
	}
	if tk == .Type_Parameter || tk == .Substitution || tk == .Indexed_Access || tk == .Conditional {
		base := get_base_constraint_type(c, t)
		if base == ct.TYPE_NONE || base == t || base == ct.TYPE_UNKNOWN || base == ct.TYPE_ANY {
			return true
		}
		return _type_can_be_nullish(c, base, depth + 1)
	}
	return false
}

@(private = "file", require_results)
_get_non_nullable_coalesce_lhs :: proc(c: ^Checker, t: ct.Type_Id, depth: int = 0) -> ct.Type_Id {
	if t == ct.TYPE_NONE || depth >= 6 {
		return t
	}
	if (ct.store_flags(&c.store, t) & ct.TYPE_FLAGS_NULLABLE) != {} {
		return ct.TYPE_NEVER
	}
	if t == ct.TYPE_UNKNOWN {
		return ct.TYPE_EMPTY_OBJECT
	}
	tk := ct.store_kind(&c.store, t)
	if tk == .Union {
		u := ct.store_union(&c.store, t)
		if u == nil || len(u.types) == 0 {
			return ct.TYPE_NEVER
		}
		m_stack: [16]ct.Type_Id = ---
		members, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
		defer if m_heap {
			delete(members, c.heap_alloc)
		}
		out_stack: [16]ct.Type_Id = ---
		out_buf, out_heap := _stack_or_heap_alloc(ct.Type_Id, out_stack[:], len(members), c.heap_alloc)
		defer if out_heap {
			delete(out_buf, c.heap_alloc)
		}
		out_len := 0
		for m in members {
			nm := _get_non_nullable_coalesce_lhs(c, m, depth + 1)
			if nm != ct.TYPE_NEVER && out_len < len(out_buf) {
				out_buf[out_len] = nm
				out_len += 1
			}
		}
		res, _ := ct.make_union(&c.store, out_buf[:out_len])
		return res
	}
	if tk == .Type_Parameter || tk == .Substitution || tk == .Indexed_Access || tk == .Conditional {
		if !_type_can_be_nullish(c, t) {
			return t
		}
		if base := get_base_constraint_type(c, t); base != ct.TYPE_NONE && base != t && base != ct.TYPE_UNKNOWN && base != ct.TYPE_ANY {
			if nn_base, _ := ct.get_non_nullable_type(&c.store, base); nn_base == ct.TYPE_NEVER {
				return ct.TYPE_NEVER
			}
		}
		inter, _ := ct.make_intersection2(&c.store, t, ct.TYPE_EMPTY_OBJECT)
		return inter
	}
	nn, _ := ct.get_non_nullable_type(&c.store, t)
	return nn
}

@(private = "file", require_results)
_node_in_object_literal_getter :: proc "contextless" (f: ^binder.File_Bind_Result, node_id: syntax.Node_Id) -> bool {
	if f == nil || node_id == syntax.NODE_ID_NONE || int(node_id) >= len(f.parents) {
		return false
	}
	cur := f.parents[node_id]
	for _ in 0 ..< 64 {
		if cur == syntax.NODE_ID_NONE || int(cur) >= len(f.nodes) {
			return false
		}
		if mp, is_mp := f.nodes[cur].(^ast.Object_Method_Property); is_mp && mp != nil && mp.kind == .Get {
			return true
		}
		if int(cur) >= len(f.parents) {
			return false
		}
		cur = f.parents[cur]
	}
	return false
}

@(private = "file", require_results)
_enclosing_param_init_explicit_this :: proc(c: ^Checker, file_id: binder.File_Id, e: ^ast.This_Expr) -> ct.Type_Id {
	if c == nil || c.pb == nil || e == nil || file_id == binder.FILE_ID_NONE {
		return ct.TYPE_NONE
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || int(e.id) >= len(f.parents) {
		return ct.TYPE_NONE
	}
	in_param := false
	cur := f.parents[e.id]
	for _ in 0 ..< 64 {
		if cur == syntax.NODE_ID_NONE || int(cur) >= len(f.nodes) {
			return ct.TYPE_NONE
		}
		#partial switch n in f.nodes[cur] {
		case ^ast.Formal_Parameter:
			in_param = true
		case ^ast.Function_Node:
			if in_param && n != nil && n.this_param != nil && n.this_param.type_annotation != nil {
				return get_type_from_type_annotation(c, file_id, n.this_param.type_annotation)
			}
			return ct.TYPE_NONE
		case ^ast.Arrow_Function_Expr, ^ast.Class_Node, ^ast.Program:
			return ct.TYPE_NONE
		}
		if int(cur) >= len(f.parents) {
			return ct.TYPE_NONE
		}
		cur = f.parents[cur]
	}
	return ct.TYPE_NONE
}

@(private = "file", require_results)
_is_symbol_like_for_string_coercion :: proc(c: ^Checker, t: ct.Type_Id, depth: int = 0) -> bool {
	if depth >= 6 || t == ct.TYPE_NONE || t == ct.TYPE_ANY || t == ct.TYPE_ERROR || t == ct.TYPE_NEVER {
		return false
	}
	f := ct.store_flags(&c.store, t)
	if (f & ct.TYPE_FLAGS_ES_SYMBOL_LIKE) != {} {
		return true
	}
	if ct.store_kind(&c.store, t) == .Union {
		if u := ct.store_union(&c.store, t); u != nil {
			for m in u.types {
				if _is_symbol_like_for_string_coercion(c, m, depth + 1) {
					return true
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
_is_global_nan_ref :: proc(c: ^Checker, file_id: binder.File_Id, expr: ast.Expr) -> bool {
	ref, is_ref := ast.expr_without_parens(expr).(^ast.Ident_Ref)
	if !is_ref || ref == nil || ref.name != "NaN" {
		return false
	}
	if atom, ok := lookup_pb_atom(c, "NaN"); ok {
		sym_id := binder.resolve_name(c.pb, file_id, ref.id, atom, binder.SYMBOL_VALUE_MASK | {.Alias})
		if sym_id == binder.SYMBOL_ID_NONE {
			return true
		}
		canon := binder.get_canonical_symbol(c.pb, sym_id)
		if sym := binder.get_symbol(c.pb, canon); sym != nil {
			return (.Ambient in sym.flags) && sym.parent == binder.SYMBOL_ID_NONE
		}
	}
	return true
}

@(private = "file", require_results)
_is_fresh_obj_or_arr_lit :: proc "contextless" (expr: ast.Expr) -> bool {
	#partial switch e in ast.expr_without_parens(expr) {
	case ^ast.Object_Expr, ^ast.Array_Expr:
		return e != nil
	}
	return false
}

// TS1345 / TS2872 / TS2873: Validate boolean condition truthiness (void, always-truthy, always-falsy).
@(private = "package")
_check_expr_truthiness :: proc(c: ^Checker, file_id: binder.File_Id, expr: ast.Expr, t: ct.Type_Id) {
	if expr == nil {
		return
	}
	if t == ct.TYPE_VOID {
		emit_diag(c, file_id, ast.expr_span(expr), diag.DIAG_T_INVALID_OPERATOR, "void_truthiness_test", "non-void expression", "void")
		return
	}
	sem := _get_syntactic_truthy_semantics(c, file_id, expr)
	if sem == .Always {
		emit_diag(c, file_id, ast.expr_span(expr), diag.DIAG_T_INVALID_OPERATOR, "always_truthy", "boolean condition", "always truthy expression")
	} else if sem == .Never {
		emit_diag(c, file_id, ast.expr_span(expr), diag.DIAG_T_INVALID_OPERATOR, "always_falsy", "boolean condition", "always falsy expression")
	}
}

// 1-nanosecond pre-filter for `_check_property_used_before_init` (TS2729):
// skips every non-`this` / non-current-class-ident member access without walking `f.parents`.
@(private = "package", require_results)
_may_be_prop_used_before_init_receiver :: #force_inline proc "contextless" (c: ^Checker, obj_expr: ast.Expr) -> bool {
	if c.diags == nil || c.in_non_arrow_fn || c.cur_class_sym == binder.SYMBOL_ID_NONE {
		return false
	}
	if !c.in_class_field_init && c.members_resolving_depth == 0 &&
		(int(c.cur_class_sym) >= len(c.resolving_value) || !c.resolving_value[c.cur_class_sym]) {
		return false
	}
	inner := ast.expr_without_parens(obj_expr)
	if _, is_this := inner.(^ast.This_Expr); is_this {
		return true
	}
	if ref, is_ref := inner.(^ast.Ident_Ref); is_ref && ref != nil {
		if cls_sym := binder.get_symbol(c.pb, c.cur_class_sym); cls_sym != nil && ref.name == atom_str(c, cls_sym.name) {
			return true
		}
	}
	return false
}

// Returns true iff `node_id` lies inside a computed property name of a class member
// (e.g. `class C { [this.x]() {} }` or `class C { [super.x]() {} }` or `class C { get [C.x]() {} }`).
@(private = "file", require_results)
_node_in_class_computed_prop_name :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	node_id: syntax.Node_Id,
) -> bool {
	if c == nil || c.pb == nil || file_id == binder.FILE_ID_NONE || node_id == syntax.NODE_ID_NONE {
		return false
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || int(node_id) >= len(f.nodes) || int(node_id) >= len(f.parents) {
		return false
	}
	node_span := ast.node_span(f.nodes[node_id])
	cur := f.parents[node_id]
	for _ in 0 ..< 64 {
		if cur == syntax.NODE_ID_NONE || int(cur) >= len(f.nodes) {
			return false
		}
		#partial switch n in f.nodes[cur] {
		case ^ast.Function_Node, ^ast.Arrow_Function_Expr, ^ast.Static_Block, ^ast.Program:
			return false
		case ^ast.Method_Definition:
			if n != nil && (.Computed in n.flags) {
				if ks, ok := _property_key_span(n.key); ok && node_span.start >= ks.start && node_span.end <= ks.end {
					return true
				}
			}
			return false
		case ^ast.Property_Definition:
			if n != nil && (.Computed in n.flags) {
				if ks, ok := _property_key_span(n.key); ok && node_span.start >= ks.start && node_span.end <= ks.end {
					return true
				}
			}
			return false
		case ^ast.Accessor_Property:
			if n != nil && (.Computed in n.flags) {
				if ks, ok := _property_key_span(n.key); ok && node_span.start >= ks.start && node_span.end <= ks.end {
					return true
				}
			}
			return false
		}
		if int(cur) >= len(f.parents) {
			return false
		}
		cur = f.parents[cur]
	}
	return false
}

// Validate `this` location per TypeScript `checkThisExpression` (`checker.ts:31438-31465`):
// - TS2465: `'this'` cannot be referenced in a computed property name of a class member.
// - TS2331: `'this'` cannot be referenced in a module or namespace body.
// - TS17009: `'super'` must be called before accessing `'this'` in the constructor of a derived class.
@(private = "file")
_check_this_invalid_location :: proc(c: ^Checker, file_id: binder.File_Id, e: ^ast.This_Expr) {
	if c == nil || c.pb == nil || e == nil || c.flow_state.in_typeof {
		return
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || int(e.id) >= len(f.parents) {
		return
	}
	if _node_in_type_position(f, e.id) {
		return
	}
	passed_arrow := false
	cur := f.parents[e.id]
	for _ in 0 ..< 64 {
		if cur == syntax.NODE_ID_NONE || int(cur) >= len(f.nodes) {
			return
		}
		#partial switch n in f.nodes[cur] {
		case ^ast.Arrow_Function_Expr:
			passed_arrow = true
		case ^ast.Function_Node:
			// Check if this function is a derived class constructor.
			if !passed_arrow && int(cur) < len(f.parents) {
				pid := f.parents[cur]
				if pid != syntax.NODE_ID_NONE && int(pid) < len(f.nodes) {
					if md, is_md := f.nodes[pid].(^ast.Method_Definition); is_md && md != nil && md.kind == .Constructor {
						_check_derived_ctor_before_super(c, file_id, e.id, e.span, false)
					}
				}
			}
			return
		case ^ast.Method_Definition:
			if n != nil && (.Computed in n.flags) {
				if ks, ok := _property_key_span(n.key); ok && e.span.start >= ks.start && e.span.end <= ks.end {
					emit_diag(c, file_id, e.span, diag.DIAG_T_INVALID_THIS_PARAM, "this_in_computed_property_name", "non-computed-name context", "this")
					return
				}
			}
			if !passed_arrow && n != nil && n.kind == .Constructor {
				_check_derived_ctor_before_super(c, file_id, e.id, e.span, false)
			}
			return
		case ^ast.Property_Definition:
			if n != nil && (.Computed in n.flags) {
				if ks, ok := _property_key_span(n.key); ok && e.span.start >= ks.start && e.span.end <= ks.end {
					emit_diag(c, file_id, e.span, diag.DIAG_T_INVALID_THIS_PARAM, "this_in_computed_property_name", "non-computed-name context", "this")
					return
				}
			}
			return
		case ^ast.Accessor_Property:
			if n != nil && (.Computed in n.flags) {
				if ks, ok := _property_key_span(n.key); ok && e.span.start >= ks.start && e.span.end <= ks.end {
					emit_diag(c, file_id, e.span, diag.DIAG_T_INVALID_THIS_PARAM, "this_in_computed_property_name", "non-computed-name context", "this")
					return
				}
			}
			return
		case ^ast.Static_Block:
			return
		case ^ast.Class_Node:
			if n != nil && n.body != nil && e.span.start >= n.body.span.start && e.span.end <= n.body.span.end {
				return
			}
		case ^ast.Ts_Module_Declaration:
			emit_diag(c, file_id, e.span, diag.DIAG_T_INVALID_THIS_PARAM, "this_in_module_body", "non-namespace context", "this")
			return
		case ^ast.Program:
			return
		}
		if int(cur) >= len(f.parents) {
			return
		}
		cur = f.parents[cur]
	}
}

// TS17009 / TS17011: `'super'` must be called before accessing `'this'` or a property of `'super'`
// in the constructor of a derived class (including parameter initializers and `super(...)` args).
@(private = "file")
_check_derived_ctor_before_super :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	node_id: syntax.Node_Id,
	span: sp.Span,
	is_super_prop: bool,
) {
	if c == nil || c.pb == nil || node_id == syntax.NODE_ID_NONE || c.flow_state.in_typeof {
		return
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || int(node_id) >= len(f.parents) || _node_in_type_position(f, node_id) {
		return
	}

	in_param_init := false
	in_super_call_arg := false
	ctor_md: ^ast.Method_Definition = nil
	owner_cls: ^ast.Class_Node = nil

	prev := node_id
	cur := f.parents[node_id]
	for _ in 0 ..< 64 {
		if cur == syntax.NODE_ID_NONE || int(cur) >= len(f.nodes) {
			return
		}
		#partial switch n in f.nodes[cur] {
		case ^ast.Arrow_Function_Expr:
			return
		case ^ast.Function_Node:
			// Only continue if this Function_Node is directly a constructor Method_Definition's value.
			if int(cur) >= len(f.parents) {
				return
			}
			pid := f.parents[cur]
			if pid == syntax.NODE_ID_NONE || int(pid) >= len(f.nodes) {
				return
			}
			if md, is_md := f.nodes[pid].(^ast.Method_Definition); !is_md || md == nil || md.kind != .Constructor {
				return
			}
		case ^ast.Formal_Parameter, ^ast.Formal_Parameters:
			in_param_init = true
		case ^ast.Call_Expr:
			if n != nil {
				if _, is_sup := n.callee.(^ast.Super_Expr); is_sup && ast.expr_id(n.callee) != prev {
					in_super_call_arg = true
				}
			}
		case ^ast.Method_Definition:
			if n == nil || n.kind != .Constructor {
				return
			}
			ctor_md = n
		case ^ast.Class_Node:
			if ctor_md == nil || n == nil {
				return
			}
			owner_cls = n
			break
		case ^ast.Property_Definition, ^ast.Accessor_Property, ^ast.Static_Block, ^ast.Program:
			return
		}
		if owner_cls != nil {
			break
		}
		prev = cur
		if int(cur) >= len(f.parents) {
			return
		}
		cur = f.parents[cur]
	}

	if ctor_md == nil || owner_cls == nil || owner_cls.super_class == nil {
		return
	}
	// `class C extends null` cannot call `super()` (TS17005); do not emit TS17009 there.
	if _, is_null := ast.expr_without_parens(owner_cls.super_class).(^ast.Null_Literal); is_null {
		return
	}

	tag := "super_prop_before_super_call" if is_super_prop else "this_before_super_call"
	if in_param_init || in_super_call_arg {
		emit_diag(c, file_id, span, diag.DIAG_S_INVALID_SUPER, tag, "super() call first", "super" if is_super_prop else "this")
		return
	}
	if ctor_md.value != nil && ctor_md.value.body != nil {
		if !_body_has_super_call_before(ctor_md.value.body.statements, span.start) {
			emit_diag(c, file_id, span, diag.DIAG_S_INVALID_SUPER, tag, "super() call first", "super" if is_super_prop else "this")
		}
	}
}

@(private = "file", require_results)
_body_has_super_call_before :: proc "contextless" (stmts: []ast.Stmt, target_pos: u32) -> bool {
	for s in stmts {
		if _stmt_has_super_call_before(s, target_pos) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_stmt_has_super_call_before :: proc "contextless" (stmt: ast.Stmt, target_pos: u32) -> bool {
	if stmt == nil {
		return false
	}
	#partial switch s in stmt {
	case ^ast.Expr_Stmt:
		return s != nil && s.span.start < target_pos && _expr_has_super_call_before(s.expression, target_pos)
	case ^ast.Block_Stmt:
		return s != nil && s.span.start < target_pos && _body_has_super_call_before(s.body, target_pos)
	case ^ast.If_Stmt:
		if s == nil || s.span.start >= target_pos { return false }
		return _expr_has_super_call_before(s.test, target_pos) ||
			_stmt_has_super_call_before(s.consequent, target_pos) ||
			_stmt_has_super_call_before(s.alternate, target_pos)
	case ^ast.Variable_Declaration:
		if s == nil || s.span.start >= target_pos { return false }
		for d in s.declarations {
			if d.init != nil && _expr_has_super_call_before(d.init, target_pos) {
				return true
			}
		}
	case ^ast.Try_Stmt:
		if s == nil || s.span.start >= target_pos { return false }
		if s.block != nil && _body_has_super_call_before(s.block.body, target_pos) { return true }
		if s.handler != nil && s.handler.body != nil && _body_has_super_call_before(s.handler.body.body, target_pos) { return true }
		if s.finalizer != nil && _body_has_super_call_before(s.finalizer.body, target_pos) { return true }
	case ^ast.Switch_Stmt:
		if s == nil || s.span.start >= target_pos { return false }
		if _expr_has_super_call_before(s.discriminant, target_pos) { return true }
		for sc in s.cases {
			if _body_has_super_call_before(sc.consequent, target_pos) { return true }
		}
	case ^ast.While_Stmt:
		return s != nil && s.span.start < target_pos && (_expr_has_super_call_before(s.test, target_pos) || _stmt_has_super_call_before(s.body, target_pos))
	case ^ast.Do_While_Stmt:
		return s != nil && s.span.start < target_pos && (_stmt_has_super_call_before(s.body, target_pos) || _expr_has_super_call_before(s.test, target_pos))
	case ^ast.For_Stmt:
		return s != nil && s.span.start < target_pos && _stmt_has_super_call_before(s.body, target_pos)
	case ^ast.For_In_Stmt:
		return s != nil && s.span.start < target_pos && _stmt_has_super_call_before(s.body, target_pos)
	case ^ast.For_Of_Stmt:
		return s != nil && s.span.start < target_pos && _stmt_has_super_call_before(s.body, target_pos)
	case ^ast.Labeled_Stmt:
		return s != nil && s.span.start < target_pos && _stmt_has_super_call_before(s.body, target_pos)
	case ^ast.Return_Stmt:
		return s != nil && s.span.start < target_pos && _expr_has_super_call_before(s.argument, target_pos)
	}
	return false
}

@(private = "file", require_results)
_expr_has_super_call_before :: proc "contextless" (expr: ast.Expr, target_pos: u32) -> bool {
	if expr == nil {
		return false
	}
	#partial switch e in expr {
	case ^ast.Call_Expr:
		if e == nil || e.span.start >= target_pos {
			return false
		}
		if _, is_sup := e.callee.(^ast.Super_Expr); is_sup && e.span.end <= target_pos {
			return true
		}
		if _expr_has_super_call_before(e.callee, target_pos) {
			return true
		}
		for a in e.arguments {
			if ae, ok := ast.argument_as_expr(a); ok && _expr_has_super_call_before(ae, target_pos) {
				return true
			}
		}
	case ^ast.Paren_Expr:
		return e != nil && _expr_has_super_call_before(e.expression, target_pos)
	case ^ast.Sequence_Expr:
		if e == nil { return false }
		for sub in e.expressions {
			if _expr_has_super_call_before(sub, target_pos) {
				return true
			}
		}
	case ^ast.Logical_Expr:
		return e != nil && (_expr_has_super_call_before(e.left, target_pos) || _expr_has_super_call_before(e.right, target_pos))
	case ^ast.Conditional_Expr:
		return e != nil && (_expr_has_super_call_before(e.test, target_pos) || _expr_has_super_call_before(e.consequent, target_pos) || _expr_has_super_call_before(e.alternate, target_pos))
	case ^ast.Binary_Expr:
		return e != nil && (_expr_has_super_call_before(e.left, target_pos) || _expr_has_super_call_before(e.right, target_pos))
	case ^ast.Assignment_Expr:
		return e != nil && _expr_has_super_call_before(e.right, target_pos)
	case ^ast.Unary_Expr:
		return e != nil && _expr_has_super_call_before(e.argument, target_pos)
	case ^ast.Await_Expr:
		return e != nil && _expr_has_super_call_before(e.argument, target_pos)
	case ^ast.Object_Expr:
		if e == nil || e.span.start >= target_pos { return false }
		for prop_kind in e.properties {
			switch pk in prop_kind {
			case ^ast.Object_Property:
				if pk != nil {
					if (.Computed in pk.flags) {
						if ke, ok := ast.property_key_as_expr(ast.object_property_key(pk)); ok && _expr_has_super_call_before(ke, target_pos) {
							return true
						}
					}
					if _expr_has_super_call_before(pk.value, target_pos) {
						return true
					}
				}
			case ^ast.Spread_Element:
				if pk != nil && _expr_has_super_call_before(pk.argument, target_pos) {
					return true
				}
			case ^ast.Object_Method_Property:
				if pk != nil && (.Computed in pk.flags) {
					if ke, ok := ast.property_key_as_expr(pk.key); ok && _expr_has_super_call_before(ke, target_pos) {
						return true
					}
				}
			}
		}
	case ^ast.Array_Expr:
		if e == nil || e.span.start >= target_pos { return false }
		for raw_el in e.elements {
			if el, is_sp := raw_el.(^ast.Spread_Element); is_sp && el != nil {
				if _expr_has_super_call_before(el.argument, target_pos) {
					return true
				}
			} else if el, is_ex := ast.array_elem_as_expr(raw_el); is_ex {
				if _expr_has_super_call_before(el, target_pos) {
					return true
				}
			}
		}
	case ^ast.Template_Literal:
		if e == nil || e.span.start >= target_pos { return false }
		for sub in e.expressions {
			if _expr_has_super_call_before(sub, target_pos) {
				return true
			}
		}
	}
	return false
}

@(private = "file", require_results)
_expr_can_receive_logical_context :: proc "contextless" (expr: ast.Expr) -> bool {
	if _expr_needs_contextual_type(expr) {
		return true
	}
	if expr == nil {
		return false
	}
	#partial switch _ in ast.expr_without_parens(expr) {
	case ^ast.Call_Expr, ^ast.New_Expr:
		return true
	}
	return false
}

// Type `new.target` from its enclosing non-arrow `Function_Node` or `Class_Node`
// (matching TS `checkMetaProperty` for `new.target`).
@(private = "file", require_results)
_check_new_target_expr :: proc(c: ^Checker, file_id: binder.File_Id, e: ^ast.New_Target) -> ct.Type_Id {
	if e == nil || c.pb == nil {
		return ct.TYPE_ANY
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || int(e.id) >= len(f.parents) {
		return ct.TYPE_ANY
	}
	cur := f.parents[e.id]
	for _ in 0 ..< 128 {
		if cur == syntax.NODE_ID_NONE || int(cur) >= len(f.nodes) {
			break
		}
		#partial switch node in f.nodes[cur] {
		case ^ast.Class_Node:
			if node != nil {
				if sym := _node_symbol(c, file_id, node.id); sym != binder.SYMBOL_ID_NONE {
					return get_type_of_symbol(c, sym)
				}
			}
			return ct.TYPE_ANY
		case ^ast.Method_Definition:
			if node != nil && node.kind == .Constructor {
				// Keep walking up to the enclosing Class_Node.
			} else if node != nil {
				if int(cur) < len(f.parents) {
					par_id := f.parents[cur]
					if par_id != syntax.NODE_ID_NONE && int(par_id) < len(f.nodes) {
						if cls, is_cls := f.nodes[par_id].(^ast.Class_Node); is_cls && cls != nil {
							if sym := _node_symbol(c, file_id, cls.id); sym != binder.SYMBOL_ID_NONE {
								ctor_t := get_type_of_symbol(c, sym)
								if c.opts.strict_null_checks {
									u, _ := ct.make_union2(&c.store, ctor_t, ct.TYPE_UNDEFINED)
									return u
								}
								return ctor_t
							}
						}
					}
				}
				return ct.TYPE_UNDEFINED if c.opts.strict_null_checks else ct.TYPE_ANY
			}
		case ^ast.Function_Node:
			if node != nil {
				// Skip function node inside a Method_Definition (handled by the Method_Definition case above).
				if int(cur) < len(f.parents) {
					par_id := f.parents[cur]
					if par_id != syntax.NODE_ID_NONE && int(par_id) < len(f.nodes) {
						if _, is_md := f.nodes[par_id].(^ast.Method_Definition); is_md {
							cur = par_id
							continue
						}
					}
				}
				if sym := _node_symbol(c, file_id, node.id); sym != binder.SYMBOL_ID_NONE {
					fn_t := get_type_of_symbol(c, sym)
					if fn_t != ct.TYPE_NONE && fn_t != ct.TYPE_ERROR {
						return fn_t
					}
				}
				return ct.TYPE_ANY
			}
		}
		if int(cur) >= len(f.parents) {
			break
		}
		cur = f.parents[cur]
	}
	return ct.TYPE_ANY
}

// True iff `e` (`this`) is lexically inside an `Arrow_Function_Expr` at script top level
// (not inside any non-arrow function or class body).
@(private = "file", require_results)
_this_in_top_level_arrow :: proc(c: ^Checker, file_id: binder.File_Id, e: ^ast.This_Expr) -> bool {
	if e == nil || c.pb == nil {
		return false
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || int(e.id) >= len(f.parents) {
		return false
	}
	cur := f.parents[e.id]
	saw_arrow := false
	for _ in 0 ..< 128 {
		if cur == syntax.NODE_ID_NONE || int(cur) >= len(f.nodes) {
			break
		}
		#partial switch _ in f.nodes[cur] {
		case ^ast.Arrow_Function_Expr:
			saw_arrow = true
		case ^ast.Function_Node, ^ast.Class_Node, ^ast.Object_Method_Property:
			return false
		}
		if int(cur) >= len(f.parents) {
			break
		}
		cur = f.parents[cur]
	}
	return saw_arrow
}

// =============================================================================
// TS2774: Uncalled Function in Truthiness Condition (`if (obj.fn)` without `obj.fn()`)
// =============================================================================

@(private = "file", require_results)
_logical_and_has_enclosing_cond_parent :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	node_id: syntax.Node_Id,
) -> bool {
	if c == nil || c.pb == nil || node_id == syntax.NODE_ID_NONE {
		return false
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || int(node_id) >= len(f.parents) {
		return false
	}
	cur := node_id
	for _ in 0 ..< 32 {
		if int(cur) >= len(f.parents) {
			return false
		}
		pid := f.parents[cur]
		if pid == syntax.NODE_ID_NONE || int(pid) >= len(f.nodes) {
			return false
		}
		#partial switch pn in f.nodes[pid] {
		case ^ast.Paren_Expr:
			cur = pid
		case ^ast.Logical_Expr:
			if pn != nil && pn.op == .And && ast.expr_id(pn.left) == cur {
				return true
			}
			// Inside `||` or `??` or RHS of `&&`: continue up to check if enclosed by `if`/`?:` test.
			cur = pid
		case ^ast.If_Stmt:
			return pn != nil && ast.expr_id(pn.test) == cur
		case ^ast.Conditional_Expr:
			return pn != nil && ast.expr_id(pn.test) == cur
		case:
			return false
		}
	}
	return false
}

@(private = "file", require_results)
_type_is_known_truthy_callable :: proc(c: ^Checker, t: ct.Type_Id, depth: int = 0) -> bool {
	if depth >= 4 || t == ct.TYPE_NONE || t == ct.TYPE_ANY || t == ct.TYPE_UNKNOWN || t == ct.TYPE_NEVER || t == ct.TYPE_SILENT_NEVER || t == ct.TYPE_ERROR {
		return false
	}
	if ct.is_nullable_type(&c.store, t) || ct.is_falsy_type(&c.store, t) {
		return false
	}
	tk := ct.store_kind(&c.store, t)
	if tk == .Union {
		u := ct.store_union(&c.store, t)
		if u == nil || len(u.types) == 0 {
			return false
		}
		for m in u.types {
			if !_type_is_known_truthy_callable(c, m, depth + 1) {
				return false
			}
		}
		return true
	}
	if tk == .Type_Parameter {
		return false
	}
	call_buf: _Sig_Buf
	defer _sig_buf_destroy(&call_buf)
	_collect_signatures_buf(c, t, false, &call_buf)
	if len(_sig_buf_slice(&call_buf)) == 0 {
		return false
	}
	ctor_buf: _Sig_Buf
	defer _sig_buf_destroy(&ctor_buf)
	_collect_signatures_buf(c, t, true, &ctor_buf)
	if len(_sig_buf_slice(&ctor_buf)) > 0 {
		return false
	}
	return true
}

@(private = "file", require_results)
_expr_matches_tested_callable :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	cand: ast.Expr,
	target: ast.Expr,
	target_root_sym: binder.Symbol_Id,
) -> bool {
	if cand == nil || target == nil {
		return false
	}
	ca := ast.expr_without_parens(cand)
	ta := ast.expr_without_parens(target)
	#partial switch tn in ta {
	case ^ast.Ident_Ref:
		cn, ok := ca.(^ast.Ident_Ref)
		if !ok || cn == nil || tn == nil || cn.name != tn.name {
			return false
		}
		if target_root_sym != binder.SYMBOL_ID_NONE {
			if atom, in_pb := lookup_pb_atom(c, cn.name); in_pb {
				csym := binder.resolve_name(c.pb, file_id, cn.id, atom, binder.SYMBOL_VALUE_MASK | {.Alias})
				return csym != binder.SYMBOL_ID_NONE && binder.get_canonical_symbol(c.pb, csym) == target_root_sym
			}
			return false
		}
		return true
	case ^ast.This_Expr:
		_, ok := ca.(^ast.This_Expr)
		return ok
	case ^ast.Static_Member_Expr:
		cn, ok := ca.(^ast.Static_Member_Expr)
		if !ok || cn == nil || tn == nil || cn.property.name != tn.property.name {
			return false
		}
		return _expr_matches_tested_callable(c, file_id, cn.object, tn.object, target_root_sym)
	case ^ast.Private_Field_Expr:
		cn, ok := ca.(^ast.Private_Field_Expr)
		if !ok || cn == nil || tn == nil || cn.field == nil || tn.field == nil || cn.field.name != tn.field.name {
			return false
		}
		return _expr_matches_tested_callable(c, file_id, cn.object, tn.object, target_root_sym)
	case ^ast.Call_Expr:
		cn, ok := ca.(^ast.Call_Expr)
		if !ok || cn == nil || tn == nil || len(cn.arguments) != len(tn.arguments) {
			return false
		}
		return _expr_matches_tested_callable(c, file_id, cn.callee, tn.callee, target_root_sym)
	}
	return false
}

@(private = "file", require_results)
_resolve_callable_expr_root_sym :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	expr: ast.Expr,
) -> binder.Symbol_Id {
	cur := ast.expr_without_parens(expr)
	for _ in 0 ..< 16 {
		if cur == nil {
			return binder.SYMBOL_ID_NONE
		}
		#partial switch n in cur {
		case ^ast.Ident_Ref:
			if n == nil {
				return binder.SYMBOL_ID_NONE
			}
			if atom, in_pb := lookup_pb_atom(c, n.name); in_pb {
				sid := binder.resolve_name(c.pb, file_id, n.id, atom, binder.SYMBOL_VALUE_MASK | {.Alias})
				if sid != binder.SYMBOL_ID_NONE {
					return binder.get_canonical_symbol(c.pb, sid)
				}
			}
			return binder.SYMBOL_ID_NONE
		case ^ast.Static_Member_Expr:
			cur = ast.expr_without_parens(n.object)
		case ^ast.Private_Field_Expr:
			cur = ast.expr_without_parens(n.object)
		case ^ast.Call_Expr:
			cur = ast.expr_without_parens(n.callee)
		case:
			return binder.SYMBOL_ID_NONE
		}
	}
	return binder.SYMBOL_ID_NONE
}

@(private = "file", require_results)
_expr_contains_callable_ref :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	node: ast.Expr,
	target: ast.Expr,
	target_root_sym: binder.Symbol_Id,
	depth: int = 0,
) -> bool {
	if node == nil || depth >= 64 {
		return false
	}
	if _expr_matches_tested_callable(c, file_id, node, target, target_root_sym) {
		return true
	}
	#partial switch e in node {
	case ^ast.Paren_Expr:
		return e != nil && _expr_contains_callable_ref(c, file_id, e.expression, target, target_root_sym, depth + 1)
	case ^ast.Ts_As_Expr:
		return e != nil && _expr_contains_callable_ref(c, file_id, e.expression, target, target_root_sym, depth + 1)
	case ^ast.Ts_Type_Assertion:
		return e != nil && _expr_contains_callable_ref(c, file_id, e.expression, target, target_root_sym, depth + 1)
	case ^ast.Ts_Satisfies_Expr:
		return e != nil && _expr_contains_callable_ref(c, file_id, e.expression, target, target_root_sym, depth + 1)
	case ^ast.Ts_Non_Null_Expr:
		return e != nil && _expr_contains_callable_ref(c, file_id, e.expression, target, target_root_sym, depth + 1)
	case ^ast.Chain_Expr:
		if e != nil {
			switch ce in e.expression {
			case ^ast.Call_Expr:
				return _expr_contains_callable_ref(c, file_id, ce, target, target_root_sym, depth + 1)
			case ^ast.Static_Member_Expr:
				return _expr_contains_callable_ref(c, file_id, ce, target, target_root_sym, depth + 1)
			case ^ast.Computed_Member_Expr:
				return _expr_contains_callable_ref(c, file_id, ce, target, target_root_sym, depth + 1)
			case ^ast.Private_Field_Expr:
				return _expr_contains_callable_ref(c, file_id, ce, target, target_root_sym, depth + 1)
			case ^ast.Ts_Non_Null_Expr:
				return _expr_contains_callable_ref(c, file_id, ce, target, target_root_sym, depth + 1)
			}
		}
	case ^ast.Static_Member_Expr:
		return e != nil && _expr_contains_callable_ref(c, file_id, e.object, target, target_root_sym, depth + 1)
	case ^ast.Private_Field_Expr:
		return e != nil && _expr_contains_callable_ref(c, file_id, e.object, target, target_root_sym, depth + 1)
	case ^ast.Computed_Member_Expr:
		return e != nil && (_expr_contains_callable_ref(c, file_id, e.object, target, target_root_sym, depth + 1) ||
			_expr_contains_callable_ref(c, file_id, e.expression, target, target_root_sym, depth + 1))
	case ^ast.Call_Expr:
		if e == nil {
			return false
		}
		if _expr_contains_callable_ref(c, file_id, e.callee, target, target_root_sym, depth + 1) {
			return true
		}
		for arg in e.arguments {
			if ae, ok := ast.argument_as_expr(arg); ok {
				if _expr_contains_callable_ref(c, file_id, ae, target, target_root_sym, depth + 1) {
					return true
				}
			} else if sp_el, is_sp := arg.(^ast.Spread_Element); is_sp && sp_el != nil {
				if _expr_contains_callable_ref(c, file_id, sp_el.argument, target, target_root_sym, depth + 1) {
					return true
				}
			}
		}
	case ^ast.New_Expr:
		if e == nil {
			return false
		}
		if _expr_contains_callable_ref(c, file_id, e.callee, target, target_root_sym, depth + 1) {
			return true
		}
		for arg in e.arguments {
			if ae, ok := ast.argument_as_expr(arg); ok && _expr_contains_callable_ref(c, file_id, ae, target, target_root_sym, depth + 1) {
				return true
			}
		}
	case ^ast.Unary_Expr:
		return e != nil && _expr_contains_callable_ref(c, file_id, e.argument, target, target_root_sym, depth + 1)
	case ^ast.Await_Expr:
		return e != nil && _expr_contains_callable_ref(c, file_id, e.argument, target, target_root_sym, depth + 1)
	case ^ast.Binary_Expr:
		return e != nil && (_expr_contains_callable_ref(c, file_id, e.left, target, target_root_sym, depth + 1) ||
			_expr_contains_callable_ref(c, file_id, e.right, target, target_root_sym, depth + 1))
	case ^ast.Logical_Expr:
		return e != nil && (_expr_contains_callable_ref(c, file_id, e.left, target, target_root_sym, depth + 1) ||
			_expr_contains_callable_ref(c, file_id, e.right, target, target_root_sym, depth + 1))
	case ^ast.Conditional_Expr:
		return e != nil && (_expr_contains_callable_ref(c, file_id, e.test, target, target_root_sym, depth + 1) ||
			_expr_contains_callable_ref(c, file_id, e.consequent, target, target_root_sym, depth + 1) ||
			_expr_contains_callable_ref(c, file_id, e.alternate, target, target_root_sym, depth + 1))
	case ^ast.Assignment_Expr:
		return e != nil && _expr_contains_callable_ref(c, file_id, e.right, target, target_root_sym, depth + 1)
	case ^ast.Sequence_Expr:
		if e != nil {
			for sub in e.expressions {
				if _expr_contains_callable_ref(c, file_id, sub, target, target_root_sym, depth + 1) {
					return true
				}
			}
		}
	case ^ast.Array_Expr:
		if e != nil {
			for raw in e.elements {
				if el, ok := ast.array_elem_as_expr(raw); ok && _expr_contains_callable_ref(c, file_id, el, target, target_root_sym, depth + 1) {
					return true
				} else if sp_el, is_sp := raw.(^ast.Spread_Element); is_sp && sp_el != nil &&
					_expr_contains_callable_ref(c, file_id, sp_el.argument, target, target_root_sym, depth + 1) {
					return true
				}
			}
		}
	case ^ast.Object_Expr:
		if e != nil {
			for p in e.properties {
				#partial switch pk in p {
				case ^ast.Object_Property:
					if pk != nil && _expr_contains_callable_ref(c, file_id, pk.value, target, target_root_sym, depth + 1) {
						return true
					}
				case ^ast.Object_Method_Property:
					if pk != nil && pk.value != nil && pk.value.body != nil {
						for st in pk.value.body.statements {
							if _stmt_contains_callable_ref(c, file_id, st, target, target_root_sym, depth + 1) {
								return true
							}
						}
					}
				case ^ast.Spread_Element:
					if pk != nil && _expr_contains_callable_ref(c, file_id, pk.argument, target, target_root_sym, depth + 1) {
						return true
					}
				}
			}
		}
	case ^ast.Arrow_Function_Expr:
		if e != nil {
			switch b in e.body {
			case ^ast.Function_Body:
				if b != nil {
					for st in b.statements {
						if _stmt_contains_callable_ref(c, file_id, st, target, target_root_sym, depth + 1) {
							return true
						}
					}
				}
			case ast.Expr:
				return _expr_contains_callable_ref(c, file_id, b, target, target_root_sym, depth + 1)
			}
		}
	case ^ast.Function_Node:
		if e != nil && e.body != nil {
			for st in e.body.statements {
				if _stmt_contains_callable_ref(c, file_id, st, target, target_root_sym, depth + 1) {
					return true
				}
			}
		}
	case ^ast.Template_Literal:
		if e != nil {
			for sub in e.expressions {
				if _expr_contains_callable_ref(c, file_id, sub, target, target_root_sym, depth + 1) {
					return true
				}
			}
		}
	case ^ast.Tagged_Template_Expr:
		if e != nil {
			if _expr_contains_callable_ref(c, file_id, e.tag, target, target_root_sym, depth + 1) {
				return true
			}
			if e.quasi != nil {
				for sub in e.quasi.expressions {
					if _expr_contains_callable_ref(c, file_id, sub, target, target_root_sym, depth + 1) {
						return true
					}
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
_stmt_contains_callable_ref :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	stmt: ast.Stmt,
	target: ast.Expr,
	target_root_sym: binder.Symbol_Id,
	depth: int = 0,
) -> bool {
	if stmt == nil || depth >= 64 {
		return false
	}
	#partial switch s in stmt {
	case ^ast.Block_Stmt:
		if s != nil {
			for sub in s.body {
				if _stmt_contains_callable_ref(c, file_id, sub, target, target_root_sym, depth + 1) {
					return true
				}
			}
		}
	case ^ast.Expr_Stmt:
		return s != nil && _expr_contains_callable_ref(c, file_id, s.expression, target, target_root_sym, depth + 1)
	case ^ast.Return_Stmt:
		return s != nil && _expr_contains_callable_ref(c, file_id, s.argument, target, target_root_sym, depth + 1)
	case ^ast.Throw_Stmt:
		return s != nil && _expr_contains_callable_ref(c, file_id, s.argument, target, target_root_sym, depth + 1)
	case ^ast.Variable_Declaration:
		if s != nil {
			for &d in s.declarations {
				if _expr_contains_callable_ref(c, file_id, d.init, target, target_root_sym, depth + 1) {
					return true
				}
			}
		}
	case ^ast.If_Stmt:
		return s != nil && (_expr_contains_callable_ref(c, file_id, s.test, target, target_root_sym, depth + 1) ||
			_stmt_contains_callable_ref(c, file_id, s.consequent, target, target_root_sym, depth + 1) ||
			_stmt_contains_callable_ref(c, file_id, s.alternate, target, target_root_sym, depth + 1))
	case ^ast.While_Stmt:
		return s != nil && (_expr_contains_callable_ref(c, file_id, s.test, target, target_root_sym, depth + 1) ||
			_stmt_contains_callable_ref(c, file_id, s.body, target, target_root_sym, depth + 1))
	case ^ast.Do_While_Stmt:
		return s != nil && (_stmt_contains_callable_ref(c, file_id, s.body, target, target_root_sym, depth + 1) ||
			_expr_contains_callable_ref(c, file_id, s.test, target, target_root_sym, depth + 1))
	case ^ast.For_Stmt:
		if s != nil {
			if _expr_contains_callable_ref(c, file_id, s.test, target, target_root_sym, depth + 1) ||
				_expr_contains_callable_ref(c, file_id, s.update, target, target_root_sym, depth + 1) ||
				_stmt_contains_callable_ref(c, file_id, s.body, target, target_root_sym, depth + 1) {
				return true
			}
		}
	case ^ast.For_In_Stmt:
		return s != nil && (_expr_contains_callable_ref(c, file_id, s.right, target, target_root_sym, depth + 1) ||
			_stmt_contains_callable_ref(c, file_id, s.body, target, target_root_sym, depth + 1))
	case ^ast.For_Of_Stmt:
		return s != nil && (_expr_contains_callable_ref(c, file_id, s.right, target, target_root_sym, depth + 1) ||
			_stmt_contains_callable_ref(c, file_id, s.body, target, target_root_sym, depth + 1))
	case ^ast.Try_Stmt:
		if s != nil {
			if s.block != nil && _stmt_contains_callable_ref(c, file_id, s.block, target, target_root_sym, depth + 1) {
				return true
			}
			if s.handler != nil && s.handler.body != nil && _stmt_contains_callable_ref(c, file_id, s.handler.body, target, target_root_sym, depth + 1) {
				return true
			}
			if s.finalizer != nil && _stmt_contains_callable_ref(c, file_id, s.finalizer, target, target_root_sym, depth + 1) {
				return true
			}
		}
	case ^ast.Switch_Stmt:
		if s != nil {
			if _expr_contains_callable_ref(c, file_id, s.discriminant, target, target_root_sym, depth + 1) {
				return true
			}
			for cs in s.cases {
				if cs != nil {
					for sub in cs.consequent {
						if _stmt_contains_callable_ref(c, file_id, sub, target, target_root_sym, depth + 1) {
							return true
						}
					}
				}
			}
		}
	case ^ast.Labeled_Stmt:
		return s != nil && _stmt_contains_callable_ref(c, file_id, s.body, target, target_root_sym, depth + 1)
	case ^ast.Function_Node:
		if s != nil && s.body != nil {
			for sub in s.body.statements {
				if _stmt_contains_callable_ref(c, file_id, sub, target, target_root_sym, depth + 1) {
					return true
				}
			}
		}
	}
	return false
}

// TS2774: Condition always truthy because non-nullable callable expression wasn't called.
@(private = "package")
_check_uncalled_fn_in_condition :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	cond: ast.Expr,
	stmt_body: ast.Stmt,
	expr_body: ast.Expr,
	is_cond_root: bool = true,
	extra_expr1: ast.Expr = nil,
	extra_expr2: ast.Expr = nil,
) {
	if c == nil || c.diags == nil || !c.opts.strict_null_checks || cond == nil {
		return
	}
	inner := ast.expr_without_parens(cond)
	if inner == nil {
		return
	}
	if le, is_log := inner.(^ast.Logical_Expr); is_log && le != nil {
		if le.op == .And {
			_check_uncalled_fn_in_condition(c, file_id, le.left, stmt_body, expr_body, true, le.right, extra_expr1)
			if is_cond_root {
				_check_uncalled_fn_in_condition(c, file_id, le.right, stmt_body, expr_body, true, extra_expr1, extra_expr2)
			}
			return
		}
		if is_cond_root && (le.op == .Or || le.op == .Coalesce) {
			_check_uncalled_fn_in_condition(c, file_id, le.left, stmt_body, expr_body, true, extra_expr1, extra_expr2)
			_check_uncalled_fn_in_condition(c, file_id, le.right, stmt_body, expr_body, true, extra_expr1, extra_expr2)
			return
		}
		return
	}
	// Only inspect identifiers and member accesses (`fn`, `obj.fn`, `this.#fn`).
	#partial switch m in inner {
	case ^ast.Ident_Ref:
	case ^ast.Static_Member_Expr:
		if m != nil && _member_base_has_type_assertion(m.object) {
			return
		}
	case ^ast.Private_Field_Expr:
		if m != nil && _member_base_has_type_assertion(m.object) {
			return
		}
	case:
		return
	}
	t := _get_cached_node_type(c, file_id, ast.expr_id(inner))
	if t == ct.TYPE_NONE {
		t = _get_cached_node_type(c, file_id, ast.expr_id(cond))
	}
	if !_type_is_known_truthy_callable(c, t) {
		return
	}
	root_sym := _resolve_callable_expr_root_sym(c, file_id, inner)
	if (stmt_body != nil && _stmt_contains_callable_ref(c, file_id, stmt_body, inner, root_sym)) ||
		(expr_body != nil && _expr_contains_callable_ref(c, file_id, expr_body, inner, root_sym)) ||
		(extra_expr1 != nil && _expr_contains_callable_ref(c, file_id, extra_expr1, inner, root_sym)) ||
		(extra_expr2 != nil && _expr_contains_callable_ref(c, file_id, extra_expr2, inner, root_sym)) {
		return
	}
	emit_diag(c, file_id, ast.expr_span(inner), diag.DIAG_T_INVALID_OPERATOR, "always_truthy_function", "called function or boolean condition", type_string(c, t))
}

@(private = "file", require_results)
_member_base_has_type_assertion :: proc "contextless" (expr: ast.Expr) -> bool {
	cur := ast.expr_without_parens(expr)
	for _ in 0 ..< 16 {
		if cur == nil {
			return false
		}
		#partial switch n in cur {
		case ^ast.Ts_As_Expr, ^ast.Ts_Type_Assertion:
			return true
		case ^ast.Static_Member_Expr:
			cur = ast.expr_without_parens(n.object)
		case ^ast.Private_Field_Expr:
			cur = ast.expr_without_parens(n.object)
		case ^ast.Computed_Member_Expr:
			cur = ast.expr_without_parens(n.object)
		case:
			return false
		}
	}
	return false
}

// TS PR #13865: When an unannotated mutable variable (`let x = literalConst`) is assigned a
// compound-like binary expression referencing itself (`x = x + "bar"`, `t1 = t1 - 42`), widen
// its literal type to the corresponding primitive type (`""` -> `string`, `0` -> `number`).
@(private = "file", require_results)
_try_widen_literal_on_compound_like_assign :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	lhs: ast.Assign_Target,
	rhs: ast.Expr,
	lhs_t: ct.Type_Id,
	rhs_t: ct.Type_Id,
) -> bool {
	ir, is_ir := lhs.(^ast.Ident_Ref)
	if !is_ir || ir == nil || rhs == nil {
		return false
	}
	bin, is_bin := ast.expr_without_parens(rhs).(^ast.Binary_Expr)
	if !is_bin || bin == nil {
		return false
	}
	atom, in_pb := lookup_pb_atom(c, ir.name)
	if !in_pb {
		return false
	}
	sid := binder.resolve_name(c.pb, file_id, ir.id, atom, binder.SYMBOL_VALUE_MASK | {.Alias})
	if sid == binder.SYMBOL_ID_NONE {
		return false
	}
	canon := binder.get_canonical_symbol(c.pb, sid)
	sym := binder.get_symbol(c.pb, canon)
	if sym == nil || (.Const_Variable in sym.flags) || (sym.flags & binder.SYMBOL_VARIABLE_MASK) == {} {
		return false
	}
	if sym.value_declaration.file != file_id || sym.value_declaration.node == syntax.NODE_ID_NONE {
		return false
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || int(sym.value_declaration.node) >= len(f.nodes) {
		return false
	}
	vd, is_vd := f.nodes[sym.value_declaration.node].(^ast.Variable_Declarator)
	if !is_vd || vd == nil || vd.type_annotation != nil {
		return false
	}
	// Verify `bin.left` or `bin.right` references this exact variable (`x = x + ...` or `x = ... + x`).
	refs_self := false
	for side in ([2]ast.Expr{bin.left, bin.right}) {
		if sir, ok := ast.expr_without_parens(side).(^ast.Ident_Ref); ok && sir != nil && sir.name == ir.name {
			if s_sid := binder.resolve_name(c.pb, file_id, sir.id, atom, binder.SYMBOL_VALUE_MASK | {.Alias}); s_sid != binder.SYMBOL_ID_NONE &&
				binder.get_canonical_symbol(c.pb, s_sid) == canon {
				refs_self = true
				break
			}
		}
	}
	if !refs_self {
		return false
	}
	// Widen literal/union-of-literal type to its base primitive(s).
	widened := _widen_non_fresh_literals_to_primitives(c, lhs_t)
	if widened == lhs_t || !is_type_assignable_to(c, rhs_t, widened) {
		return false
	}
	if int(canon) < len(c.symbol_types) {
		c.symbol_types[canon] = widened
	}
	return true
}

@(private = "file", require_results)
_widen_single_literal_to_primitive :: proc "contextless" (c: ^Checker, t: ct.Type_Id) -> ct.Type_Id {
	if lit := ct.store_literal(&c.store, t); lit != nil {
		switch lit.kind {
		case .String:
			return ct.TYPE_STRING
		case .Number:
			return ct.TYPE_NUMBER
		case .Boolean:
			return ct.TYPE_BOOLEAN
		case .BigInt:
			return ct.TYPE_BIGINT
		}
	}
	return t
}

@(private = "package", require_results)
_widen_non_fresh_literals_to_primitives :: proc(c: ^Checker, t: ct.Type_Id) -> ct.Type_Id {
	k := ct.store_kind(&c.store, t)
	if k == .Literal {
		return _widen_single_literal_to_primitive(c, t)
	}
	if k == .Union {
		u := ct.store_union(&c.store, t)
		if u == nil || len(u.types) == 0 {
			return t
		}
		changed := false
		parts_stack: [16]ct.Type_Id = ---
		parts, heap := _stack_or_heap_alloc(ct.Type_Id, parts_stack[:], len(u.types), c.heap_alloc)
		defer if heap {
			delete(parts, c.heap_alloc)
		}
		for m, i in u.types {
			wm := _widen_single_literal_to_primitive(c, m) if ct.store_kind(&c.store, m) == .Literal else m
			if wm != m {
				changed = true
			}
			parts[i] = wm
		}
		if !changed {
			return t
		}
		res, _ := ct.make_union(&c.store, parts)
		return res
	}
	return t
}

