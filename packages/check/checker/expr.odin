#+vet explicit-allocators
package checker

import "core:mem"
import "core:strings"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import sp "mimir:span"
import "mimir:str"
import "mimir:syntax"
import binder "mimir_check:binder"
import program "mimir_check:program"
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
	if c.flow_state.eval_depth == 0 && ((c.diags != nil && len(c.diags.items) == diags_before) || (c.diags == nil && (!c.has_diag_bag || file_id != c.cur_file))) {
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
		// Script top-level arrow capturing `this` (e.g. `var f = () => { this.name = x }`) has type `typeof globalThis`.
		if e != nil && !c.in_non_arrow_fn && !_this_in_standalone_non_arrow_fn(c, file_id, e) && _this_in_top_level_arrow(c, file_id, e) {
			f := binder.get_file(c.pb, file_id)
			if f == nil || !f.is_external_module {
				return get_global_this_type(c)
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
		explicit_allow_unreachable := (.Allow_Unreachable_Code in c.opts.present) && c.opts.allow_unreachable_code
		for sub, i in e.expressions {
			ctx_t := contextual if i == len(e.expressions) - 1 else ct.TYPE_NONE
			last = check_expr(c, file_id, sub, ctx_t)
			if i < len(e.expressions) - 1 && !explicit_allow_unreachable && !(is_indirect && i == 0) {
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
				arg_t := check_expr(c, file_id, e.argument)
				if arg_t == ct.TYPE_ANY || arg_t == ct.TYPE_ERROR {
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
					emit_diag(c, file_id, ast.expr_span(e.argument), diag.DIAG_T_NOT_ITERABLE, "yield_star_not_iterable", "Iterable", type_string(c, arg_t))
					return ct.TYPE_ANY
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
			if yield_expected != ct.TYPE_NONE && yield_expected != ct.TYPE_ANY && yield_expected != ct.TYPE_ERROR && yield_expected != c.cur_return_type {
				check_t := unwrap_awaited_type(c, arg_t) if c.in_async else arg_t
				_ = check_type_assignable_to(c, check_t, yield_expected, file_id, ast.expr_span(e.argument))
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

	sym_id := binder.resolve_name(c.pb, file_id, ref.id, atom, binder.SYMBOL_VALUE_MASK | {.Alias})
	if sym_id == binder.SYMBOL_ID_NONE {
		// Check if it exists as a type-only symbol!
		type_sym := binder.resolve_name(c.pb, file_id, ref.id, atom, binder.SYMBOL_TYPE_MASK | {.Alias})
		if type_sym != binder.SYMBOL_ID_NONE {
			emit_diag(c, file_id, ref.span, diag.DIAG_T_TYPE_ONLY_VALUE, "type_only_as_value", "value", ref.name)
			return ct.TYPE_ERROR
		}
		if ref.name == "globalThis" {
			return get_global_this_type(c)
		}
		if args_t, ok := _resolve_implicit_arguments_type(c, file_id, ref); ok {
			return args_t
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
	if !is_local_export_alias && c.diags != nil && eff_sym != nil && (eff_sym.flags & {.Block_Scoped_Variable, .Class}) != {} && !c.flow_state.in_typeof && binder.symbol_has_decls(eff_sym) && binder.symbol_first_decl(eff_sym).file == file_id {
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

@(private = "file", require_results)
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
			_ = check_expr(c, file_id, sub)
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
// Object & Array Literals (Contextual Typing, Spread, `as const`)
// =============================================================================

@(private = "file", require_results)
_check_object_expr :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Object_Expr,
	contextual: ct.Type_Id,
) -> ct.Type_Id {
	if e == nil {
		return ct.TYPE_EMPTY_OBJECT
	}
	if len(e.properties) == 0 {
		obj_id, _ := ct.make_object_type(&c.store, {.Anonymous, .Object_Literal, .Fresh_Literal, .Members_Resolved, .Base_Types_Resolved})
		reg_id, _ := ct.make_object_type(&c.store, {.Anonymous, .Object_Literal, .Members_Resolved, .Base_Types_Resolved})
		ct.store_object(&c.store, obj_id).regular_type = reg_id
		return obj_id
	}

	// Create both fresh literal object (for excess property checking) and regular counterpart.
	fresh_flags := ct.Object_Flags{.Anonymous, .Object_Literal, .Members_Resolved, .Base_Types_Resolved}
	if !c.in_const_context {
		fresh_flags += {.Fresh_Literal}
	}
	obj_id, err := ct.make_object_type(&c.store, fresh_flags)
	if err != nil {
		return ct.TYPE_ERROR
	}
	reg_id, _ := ct.make_object_type(&c.store, {.Anonymous, .Object_Literal, .Members_Resolved, .Base_Types_Resolved})

	mb_mark := member_builder_push(c)
	defer member_builder_pop(c, mb_mark)
	fresh_diffs: _Fresh_Reg_Diff_Buf
	defer _fresh_reg_diff_destroy(&fresh_diffs)

	effective_ctx := narrow_contextual_object_type(c, file_id, e, contextual)

	// Apply `ThisType<U>` contextual marker (e.g. `Methods & ThisType<State>`) to `c.cur_this_type`.
	// Compute `obj_method_this` lazily ONLY if the object literal actually contains a method,
	// getter, or direct function property (zero overhead on plain data object literals!).
	ctx_this := _extract_contextual_this_type(c, effective_ctx)
	if ctx_this == ct.TYPE_NONE && effective_ctx != contextual {
		ctx_this = _extract_contextual_this_type(c, contextual)
	}
	obj_method_this := ct.TYPE_NONE
	save_this := c.cur_this_type
	if ctx_this != ct.TYPE_NONE {
		c.cur_this_type = ctx_this
	}
	defer c.cur_this_type = save_this

	has_spread := false
	has_any_spread := false
	spread_acc := ct.TYPE_NONE
	generic_spreads: [dynamic]ct.Type_Id
	defer if generic_spreads.allocator.procedure != nil {
		delete(generic_spreads)
	}
	dyn_str_val_t := ct.TYPE_NONE
	dyn_num_val_t := ct.TYPE_NONE
	dyn_sym_val_t := ct.TYPE_NONE

	// Track own literal keys to detect TS1117 (duplicate property) and TS2783 (spread overwrites property).
	// Fast path: when `c.diags == nil`, skip all duplicate/overwrite tracking.
	// When `e.properties` has no `Spread_Element`, check duplicates directly against
	// `c.member_builder.props[mb_mark.props_base:]` in L1 without populating `own_keys_stack`!
	lit_has_spread := false
	if c.diags != nil {
		for prop_kind in e.properties {
			if _, is_sp := prop_kind.(^ast.Spread_Element); is_sp {
				lit_has_spread = true
				break
			}
		}
	}
	own_keys_stack: [16]_Obj_Own_Key = ---
	own_keys_len := 0
	own_keys_heap: [dynamic]_Obj_Own_Key
	defer if own_keys_heap.allocator.procedure != nil {
		delete(own_keys_heap)
	}
	own_keys_slice := proc(stack: []_Obj_Own_Key, slen: int, heap: ^[dynamic]_Obj_Own_Key) -> []_Obj_Own_Key {
		if heap.allocator.procedure != nil {
			return heap[:]
		}
		return stack[:slen]
	}

	for prop_kind in e.properties {
		switch pk in prop_kind {
		case ^ast.Object_Property:
			if pk == nil {
				continue
			}
			key_atom, key_ok := _object_lit_property_key_atom(c, file_id, ast.object_property_key(pk), .Computed in pk.flags)
			dyn_key_t := ct.TYPE_NONE
			if !key_ok && (.Computed in pk.flags) {
				if key_expr, is_kexpr := ast.property_key_as_expr(ast.object_property_key(pk)); is_kexpr && key_expr != nil {
					kt := _get_cached_node_type(c, file_id, ast.expr_id(key_expr))
					if kt != ct.TYPE_NONE && ct.store_kind(&c.store, kt) == .Unique_Symbol {
						key_atom = _unique_symbol_key_atom(c, kt)
						key_ok = key_atom != str.ATOM_NONE
					} else if kt != ct.TYPE_NONE {
						_check_computed_property_key_type(c, file_id, ast.expr_span(key_expr), kt)
						dyn_key_t = kt
					}
				}
			}
			prop_ctx := _get_contextual_property_type(c, effective_ctx, key_atom) if key_ok else (
				_get_contextual_computed_index_type(c, effective_ctx, dyn_key_t) if dyn_key_t != ct.TYPE_NONE else ct.TYPE_NONE
			)
			// Do not leak a constraint's element type (e.g. `$ZodCheck<never>[]` from naked `T` or
			// `T["_zod"]["def"]`) onto an empty `[]` literal inside an object literal!
			if prop_ctx != ct.TYPE_NONE && !c.in_const_context && effective_ctx != ct.TYPE_NONE {
				if arr_val, is_arr := ast.expr_without_parens(pk.value).(^ast.Array_Expr); is_arr && arr_val != nil && len(arr_val.elements) == 0 {
					ek := ct.store_kind(&c.store, effective_ctx)
					if ek == .Type_Parameter || ek == .Indexed_Access || ek == .Conditional || ek == .Substitution {
						prop_ctx = ct.TYPE_NONE
					}
				}
			}
			raw_val_t: ct.Type_Id
			if fn_val, is_fn := ast.expr_without_parens(pk.value).(^ast.Function_Node); is_fn && fn_val != nil {
				// Function expressions assigned directly to an object literal property bind `this` to the object.
				if obj_method_this == ct.TYPE_NONE {
					obj_method_this = _resolve_obj_literal_method_this(c, file_id, e, ctx_this, effective_ctx, mb_mark)
				}
				save_prop_this := c.cur_this_type
				c.cur_this_type = obj_method_this
				raw_val_t = _check_function_expr(c, file_id, fn_val, prop_ctx, false, true)
				c.cur_this_type = save_prop_this
				_cache_node_type(c, file_id, ast.expr_id(pk.value), raw_val_t)
			} else {
				raw_val_t = check_expr(c, file_id, pk.value, prop_ctx)
			}
			if !c.opts.strict_null_checks && c.opts.no_implicit_any && !c.in_const_context &&
				prop_ctx == ct.TYPE_NONE && !_is_js_file_id(c, file_id) && c.diags != nil &&
				(raw_val_t == ct.TYPE_NULL || raw_val_t == ct.TYPE_UNDEFINED) {
				emit_diag(c, file_id, pk.span, diag.DIAG_T_IMPLICIT_ANY, "implicit_any_object_prop", "type annotation", "any")
			}
			reg_val_t := raw_val_t
			if c.in_const_context {
				reg_val_t = ct.get_regular_type(&c.store, raw_val_t)
			} else if !_context_prefers_literal(c, prop_ctx) &&
				!(key_ok && _union_contextual_prop_prefers_literal(c, effective_ctx, key_atom)) {
				reg_val_t = _widen_for_mutable_prop(c, raw_val_t)
			} else {
				reg_val_t = ct.get_regular_type(&c.store, raw_val_t)
			}
			if !key_ok {
				if dyn_key_t != ct.TYPE_NONE {
					if _try_add_computed_literal_union_props(c, file_id, pk.id, mb_mark, &fresh_diffs, dyn_key_t, reg_val_t) {
						continue
					}
					_record_dyn_computed_value(c, dyn_key_t, reg_val_t, &dyn_str_val_t, &dyn_num_val_t, &dyn_sym_val_t)
				}
				continue
			}
			if c.diags != nil {
				if lit_has_spread {
					_check_and_record_obj_own_key(c, file_id, pk.span, key_atom, .Value, own_keys_stack[:], &own_keys_len, &own_keys_heap)
				} else {
					_check_obj_own_key_no_spread(c, file_id, pk.span, key_atom, .Value, c.member_builder.props[mb_mark.props_base:])
				}
			}
			// Keep `Fresh_Literal` on nested object literals for `obj_id` so deep
			// excess-property checks (e.g. `const x: Outer = { inner: { a: 1, bad: 2 } }`) fire,
			// while `reg_id` holds the non-fresh regular type for indirect assignments.
			fresh_val_t := reg_val_t
			if raw_h := ct.store_header(&c.store, raw_val_t); raw_h != nil &&
				raw_h.kind == .Object && (.Fresh_Literal in raw_h.object_flags) {
				fresh_val_t = raw_val_t
			}
			pf: ct.Prop_Flags
			if c.in_const_context {
				pf += {.Readonly}
			}
			fresh_pinfo := ct.Prop_Info{
				name    = key_atom,
				type_id = fresh_val_t,
				decl    = binder.Node_Ref{file = file_id, node = pk.id},
				flags   = pf,
			}
			rel_idx := member_builder_add_prop(c, mb_mark, fresh_pinfo)
			if fresh_val_t != reg_val_t || _fresh_reg_diff_nonempty(&fresh_diffs) {
				_fresh_reg_diff_record(&fresh_diffs, rel_idx, reg_val_t, c.heap_alloc)
			}

		case ^ast.Object_Method_Property:
			if pk == nil || pk.value == nil {
				continue
			}
			key_atom, key_ok := _object_lit_property_key_atom(c, file_id, pk.key, .Computed in pk.flags)
			dyn_key_t := ct.TYPE_NONE
			if !key_ok && (.Computed in pk.flags) {
				if key_expr, is_kexpr := ast.property_key_as_expr(pk.key); is_kexpr && key_expr != nil {
					kt := _get_cached_node_type(c, file_id, ast.expr_id(key_expr))
					if kt != ct.TYPE_NONE && ct.store_kind(&c.store, kt) == .Unique_Symbol {
						key_atom = _unique_symbol_key_atom(c, kt)
						key_ok = key_atom != str.ATOM_NONE
					} else if kt != ct.TYPE_NONE {
						_check_computed_property_key_type(c, file_id, ast.expr_span(key_expr), kt)
						dyn_key_t = kt
					}
				}
			}
			prop_ctx := _get_contextual_property_type(c, effective_ctx, key_atom) if key_ok else (
				_get_contextual_computed_index_type(c, effective_ctx, dyn_key_t) if dyn_key_t != ct.TYPE_NONE else ct.TYPE_NONE
			)

			// Object literal methods/getters/setters bind `this` to `obj_method_this`.
			if obj_method_this == ct.TYPE_NONE {
				obj_method_this = _resolve_obj_literal_method_this(c, file_id, e, ctx_this, effective_ctx, mb_mark)
			}
			save_meth_this := c.cur_this_type
			c.cur_this_type = obj_method_this

			if pk.kind == .Get {
				explicit_ret := get_type_from_type_annotation(c, file_id, pk.value.return_type)
				is_concrete_getter := pk.value.body != nil && !_expr_is_declaration_file(c, file_id)
				get_ctx := prop_ctx
				if get_ctx == ct.TYPE_NONE && explicit_ret == ct.TYPE_NONE && key_ok {
					get_ctx = _find_sibling_setter_param_type(c, file_id, e, key_atom)
				}
				ret_t := explicit_ret
				if ret_t == ct.TYPE_NONE {
					if get_ctx != ct.TYPE_NONE && pk.value.body != nil {
						getter_ctx_sig, _ := ct.store_add_signature(&c.store, ct.Signature{return_type = get_ctx})
						getter_sig_id := _build_and_check_fn_like(
							c, file_id, pk.value.id, nil, pk.value.this_param, pk.value.params,
							nil, pk.value.body, nil, false, false, true, false, getter_ctx_sig, true,
						)
						if gsig := ct.store_signature(&c.store, getter_sig_id); gsig != nil {
							ret_t = gsig.return_type
						}
						// TS2378: A 'get' accessor must return a value.
						if is_concrete_getter {
							_check_missing_return(c, file_id, pk.value.span, pk.value.body.statements, ct.TYPE_NONE, false, false, true)
						}
					} else {
						ret_t = _infer_function_body_return_type(c, file_id, pk.value.body, false, false)
						_check_function_body(c, file_id, pk.value, ret_t, is_getter = is_concrete_getter)
					}
				} else {
					_check_function_body(c, file_id, pk.value, ret_t, is_getter = is_concrete_getter)
				}
				c.cur_this_type = save_meth_this
				if key_ok {
					if c.diags != nil {
						if lit_has_spread {
							_check_and_record_obj_own_key(c, file_id, pk.span, key_atom, .Getter, own_keys_stack[:], &own_keys_len, &own_keys_heap)
						} else {
							_check_obj_own_key_no_spread(c, file_id, pk.span, key_atom, .Getter, c.member_builder.props[mb_mark.props_base:])
						}
					}
					existing := c.member_builder.props[mb_mark.props_base:]
					merged_setter := false
					for &ep in existing {
						if ep.name == key_atom && (.Set_Accessor in ep.flags) && (.Get_Accessor not_in ep.flags) {
							ep.type_id = ret_t
							ep.flags += {.Get_Accessor}
							ep.flags -= {.Readonly}
							merged_setter = true
							break
						}
					}
					if !merged_setter {
						pinfo := ct.Prop_Info{
							name    = key_atom,
							type_id = ret_t,
							decl    = binder.Node_Ref{file = file_id, node = pk.id},
							flags   = {.Get_Accessor, .Readonly},
						}
						rel_idx := member_builder_add_prop(c, mb_mark, pinfo)
						if _fresh_reg_diff_nonempty(&fresh_diffs) {
							_fresh_reg_diff_record(&fresh_diffs, rel_idx, ret_t, c.heap_alloc)
						}
					}
				} else if dyn_key_t != ct.TYPE_NONE {
					_record_dyn_computed_value(c, dyn_key_t, ret_t, &dyn_str_val_t, &dyn_num_val_t, &dyn_sym_val_t)
				}
				continue
			}

			if pk.kind == .Set {
				// Find matching prior getter (if any) to contextually type the setter parameter!
				getter_t := ct.TYPE_NONE
				existing_idx := -1
				if key_ok {
					existing := c.member_builder.props[mb_mark.props_base:]
					for &ep, ei in existing {
						if ep.name == key_atom && (.Get_Accessor in ep.flags) && (.Set_Accessor not_in ep.flags) {
							getter_t = ep.type_id
							existing_idx = ei
							break
						}
					}
					if getter_t == ct.TYPE_NONE && prop_ctx == ct.TYPE_NONE {
						getter_t = _find_sibling_getter_return_type(c, file_id, e, key_atom)
					}
				}
				set_ctx := prop_ctx if prop_ctx != ct.TYPE_NONE else getter_t
				set_t := ct.TYPE_ANY
				if pk.value.params != nil && len(pk.value.params.items) > 0 {
					p0 := &pk.value.params.items[0]
					ann_t := get_type_from_type_annotation(c, file_id, p0.type_annotation)
					if ann_t != ct.TYPE_NONE {
						set_t = ann_t
					} else if set_ctx != ct.TYPE_NONE {
						set_t = set_ctx
					} else if c.opts.no_implicit_any {
						emit_diag(c, file_id, p0.span, diag.DIAG_T_IMPLICIT_ANY, "implicit_any_param", "type annotation", "any")
					}
					sym_id := _node_symbol(c, file_id, p0.id)
					if sym_id != binder.SYMBOL_ID_NONE && int(sym_id) < len(c.symbol_types) {
						c.symbol_types[sym_id] = set_t
					} else {
						_bind_pattern_types(c, file_id, p0.pattern, set_t, false, false)
					}
					_cache_node_type(c, file_id, p0.id, set_t)
				}
				_check_function_body(c, file_id, pk.value, ct.TYPE_VOID)
				c.cur_this_type = save_meth_this
				if key_ok {
					if c.diags != nil {
						if lit_has_spread {
							_check_and_record_obj_own_key(c, file_id, pk.span, key_atom, .Setter, own_keys_stack[:], &own_keys_len, &own_keys_heap)
						} else {
							_check_obj_own_key_no_spread(c, file_id, pk.span, key_atom, .Setter, c.member_builder.props[mb_mark.props_base:])
						}
					}
					if existing_idx >= 0 {
						ep := &c.member_builder.props[mb_mark.props_base + existing_idx]
						ep.flags += {.Set_Accessor}
						ep.flags -= {.Readonly}
						if set_t != ep.type_id {
							ep.write_type_id = set_t
						}
					} else {
						pinfo := ct.Prop_Info{
							name          = key_atom,
							type_id       = set_t,
							write_type_id = set_t,
							decl          = binder.Node_Ref{file = file_id, node = pk.id},
							flags         = {.Set_Accessor},
						}
						rel_idx := member_builder_add_prop(c, mb_mark, pinfo)
						if _fresh_reg_diff_nonempty(&fresh_diffs) {
							_fresh_reg_diff_record(&fresh_diffs, rel_idx, set_t, c.heap_alloc)
						}
					}
				} else if dyn_key_t != ct.TYPE_NONE {
					_record_dyn_computed_value(c, dyn_key_t, set_t, &dyn_str_val_t, &dyn_num_val_t, &dyn_sym_val_t)
				}
				continue
			}

			fn_t := _check_function_expr(c, file_id, pk.value, prop_ctx, true, true)
			c.cur_this_type = save_meth_this
			if key_ok {
				if c.diags != nil {
					if lit_has_spread {
						_check_and_record_obj_own_key(c, file_id, pk.span, key_atom, .Value, own_keys_stack[:], &own_keys_len, &own_keys_heap)
					} else {
						_check_obj_own_key_no_spread(c, file_id, pk.span, key_atom, .Value, c.member_builder.props[mb_mark.props_base:])
					}
				}
				pf := ct.Prop_Flags{.Method}
				if c.in_const_context {
					pf += {.Readonly}
				}
				pinfo := ct.Prop_Info{
					name    = key_atom,
					type_id = fn_t,
					decl    = binder.Node_Ref{file = file_id, node = pk.id},
					flags   = pf,
				}
				rel_idx := member_builder_add_prop(c, mb_mark, pinfo)
				if _fresh_reg_diff_nonempty(&fresh_diffs) {
					_fresh_reg_diff_record(&fresh_diffs, rel_idx, fn_t, c.heap_alloc)
				}
			} else if dyn_key_t != ct.TYPE_NONE {
				_record_dyn_computed_value(c, dyn_key_t, fn_t, &dyn_str_val_t, &dyn_num_val_t, &dyn_sym_val_t)
			}

		case ^ast.Spread_Element:
			if pk == nil {
				continue
			}
			has_spread = true
			spread_ctx := ct.TYPE_NONE
			if effective_ctx != ct.TYPE_NONE {
				#partial switch _ in ast.expr_without_parens(pk.argument) {
				case ^ast.Object_Expr, ^ast.Conditional_Expr, ^ast.Logical_Expr:
					spread_ctx = effective_ctx
				}
			}
			spread_t := check_expr(c, file_id, pk.argument, spread_ctx)
			if !_is_valid_spread_type(c, spread_t) {
				emit_diag(c, file_id, pk.span, diag.DIAG_T_SPREAD_TYPE, "spread_must_be_object", "object", type_string(c, spread_t))
				continue
			}
			if spread_t == ct.TYPE_ANY {
				has_any_spread = true
				continue
			}
			// TS2783: Under `strictNullChecks`, detect own literal properties declared BEFORE this spread
			// that are unconditionally overwritten by it.
			if c.diags != nil && c.opts.strict_null_checks {
				cur_own := own_keys_slice(own_keys_stack[:], own_keys_len, &own_keys_heap)
				if len(cur_own) > 0 {
					_check_spread_overwrites_own_props(c, file_id, cur_own, spread_t)
				}
			}
			if ct.store_kind(&c.store, spread_t) == .Union {
				collapsed_t, collapsed_opt, can_collapse := _try_collapse_nullable_union_spread(c, spread_t)
				if can_collapse {
					if collapsed_t != ct.TYPE_NONE {
						if collapsed_opt {
							_merge_optional_spread_props(c, mb_mark, &fresh_diffs, collapsed_t)
						} else {
							_merge_spread_props(c, mb_mark, &fresh_diffs, collapsed_t, &generic_spreads)
						}
					}
					continue
				}
				// Multi-member union spread (`{ ...aOrB }`): flush accumulated chunk and left-fold!
				chunk := _flush_object_spread_chunk(c, mb_mark, &fresh_diffs, &generic_spreads)
				if chunk != ct.TYPE_NONE {
					spread_acc = _spread_combine_types(c, spread_acc, chunk, 0)
				}
				spread_acc = _spread_combine_types(c, spread_acc, spread_t, 0)
				continue
			}
			_merge_spread_props(c, mb_mark, &fresh_diffs, spread_t, &generic_spreads)
		}
	}

	if has_any_spread {
		return ct.TYPE_ANY
	}
	if spread_acc != ct.TYPE_NONE {
		tail := _flush_object_spread_chunk(c, mb_mark, &fresh_diffs, &generic_spreads)
		if tail != ct.TYPE_NONE {
			spread_acc = _spread_combine_types(c, spread_acc, tail, 0)
		}
		return spread_acc
	}

	if dyn_num_val_t != ct.TYPE_NONE {
		// Match TypeScript `getObjectLiteralIndexInfo(..., numberType)`:
		// include all numerically-named properties of the object literal in the numeric index signature.
		for ep in c.member_builder.props[mb_mark.props_base:] {
			if _is_numeric_prop_name(atom_str(c, ep.name)) {
				dyn_num_val_t, _ = ct.make_union2(&c.store, dyn_num_val_t, ct.get_regular_type(&c.store, ep.type_id))
			}
		}
		member_builder_add_index_info(c, mb_mark, ct.Index_Info{
			key_type    = ct.TYPE_NUMBER,
			value_type  = dyn_num_val_t,
			is_readonly = c.in_const_context,
		}, true)
	}
	if dyn_str_val_t != ct.TYPE_NONE {
		// Match TypeScript `getObjectLiteralIndexInfo(..., stringType)`:
		// include all own properties and numeric computed values in the string index signature.
		if dyn_num_val_t != ct.TYPE_NONE {
			dyn_str_val_t, _ = ct.make_union2(&c.store, dyn_str_val_t, dyn_num_val_t)
		}
		for ep in c.member_builder.props[mb_mark.props_base:] {
			dyn_str_val_t, _ = ct.make_union2(&c.store, dyn_str_val_t, ct.get_regular_type(&c.store, ep.type_id))
		}
		member_builder_add_index_info(c, mb_mark, ct.Index_Info{
			key_type    = ct.TYPE_STRING,
			value_type  = dyn_str_val_t,
			is_readonly = c.in_const_context,
		}, true)
	}
	if dyn_sym_val_t != ct.TYPE_NONE {
		member_builder_add_index_info(c, mb_mark, ct.Index_Info{
			key_type    = ct.TYPE_ES_SYMBOL,
			value_type  = dyn_sym_val_t,
			is_readonly = c.in_const_context,
		}, true)
	}

	member_builder_freeze(c, obj_id, mb_mark)
	_fresh_reg_diff_apply(c, mb_mark, &fresh_diffs)
	member_builder_freeze(c, reg_id, mb_mark)

	if has_spread {
		ct.store_header(&c.store, obj_id).object_flags += {.Contains_Spread}
		ct.store_header(&c.store, obj_id).object_flags -= {.Fresh_Literal}
	}
	ct.store_object(&c.store, obj_id).regular_type = reg_id
	if len(generic_spreads) > 0 {
		if obj_data := ct.store_object(&c.store, obj_id); obj_data != nil && (len(ct.object_props(&c.store, obj_data)) > 0 || len(ct.object_index_infos(&c.store, obj_data)) > 0) {
			_, _ = append(&generic_spreads, obj_id)
		}
		inter, _ := ct.make_intersection(&c.store, generic_spreads[:])
		return inter
	}
	return obj_id
}

@(private = "file", require_results)
_resolve_obj_literal_method_this :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Object_Expr,
	ctx_this, effective_ctx: ct.Type_Id,
	mb_mark: Member_Builder_Mark,
) -> ct.Type_Id {
	if ctx_this != ct.TYPE_NONE {
		return ctx_this
	}
	// Preserve an enclosing object literal's `ThisType<T>` marker on nested object literals
	// (e.g. `defineProps(p1, { bar: { get() { return this.x; } } })` where outer has `ThisType<Point>`).
	if c.cur_this_type != ct.TYPE_NONE && _is_inherited_contextual_this_type(c, file_id, e) {
		return c.cur_this_type
	}
	if effective_ctx != ct.TYPE_NONE {
		ek := ct.store_kind(&c.store, effective_ctx)
		if ek != .Type_Parameter && ek != .Substitution {
			if effective_ctx == ct.TYPE_UNKNOWN {
				return ct.TYPE_EMPTY_OBJECT
			}
			nn, _ := ct.get_non_nullable_type(&c.store, effective_ctx)
			if nn != ct.TYPE_NONE && nn != ct.TYPE_NEVER {
				return nn
			}
		}
	}
	// For uncontextually typed object literals without spreads or dynamic computed keys,
	// synthesize a self `this` type with all statically-known keys so `this.nonExistent` emits TS2339!
	if e != nil && len(e.properties) > 0 {
		for prop_kind in e.properties {
			switch pk in prop_kind {
			case ^ast.Spread_Element:
				return ct.TYPE_ANY
			case ^ast.Object_Property:
				if pk != nil && (.Computed in pk.flags) {
					return ct.TYPE_ANY
				}
			case ^ast.Object_Method_Property:
				if pk != nil && (.Computed in pk.flags) {
					return ct.TYPE_ANY
				}
			}
		}
		self_id, err := ct.make_object_type(&c.store, {.Anonymous, .Object_Literal, .Members_Resolved, .Base_Types_Resolved})
		if err != nil {
			return ct.TYPE_ANY
		}
		self_mark := member_builder_push(c)
		defer member_builder_pop(c, self_mark)
		for prop_kind in e.properties {
			key_atom := str.ATOM_NONE
			key_ok := false
			switch pk in prop_kind {
			case ^ast.Object_Property:
				if pk != nil {
					key_atom, key_ok = _object_lit_property_key_atom(c, file_id, ast.object_property_key(pk), false)
				}
			case ^ast.Object_Method_Property:
				if pk != nil {
					key_atom, key_ok = _object_lit_property_key_atom(c, file_id, pk.key, false)
				}
			case ^ast.Spread_Element:
				continue
			}
			if !key_ok || key_atom == str.ATOM_NONE {
				continue
			}
			prop_t := ct.TYPE_ANY
			for idx := mb_mark.props_base; idx < self_mark.props_base; idx += 1 {
				ap := c.member_builder.props[idx]
				if ap.name == key_atom {
					prop_t = ap.type_id
					break
				}
			}
			_ = member_builder_add_prop(c, self_mark, ct.Prop_Info{
				name    = key_atom,
				type_id = prop_t,
			})
		}
		member_builder_freeze(c, self_id, self_mark)
		return self_id
	}
	return ct.TYPE_ANY
}

@(private = "package")
_Fresh_Reg_Diff :: struct {
	rel_idx:  int,
	reg_type: ct.Type_Id,
}

@(private = "package")
_Fresh_Reg_Diff_Buf :: struct {
	inline_buf: [dynamic; 8]_Fresh_Reg_Diff,
	heap_buf:   [dynamic]_Fresh_Reg_Diff,
	on_heap:    bool,
}

@(private = "package", require_results)
_fresh_reg_diff_nonempty :: #force_inline proc "contextless" (b: ^_Fresh_Reg_Diff_Buf) -> bool {
	return len(b.heap_buf) > 0 if b.on_heap else len(b.inline_buf) > 0
}

@(private = "package")
_fresh_reg_diff_record :: proc(b: ^_Fresh_Reg_Diff_Buf, rel_idx: int, reg_type: ct.Type_Id, alloc: mem.Allocator) {
	item := _Fresh_Reg_Diff{rel_idx = rel_idx, reg_type = reg_type}
	if !b.on_heap {
		if len(b.inline_buf) < cap(b.inline_buf) {
			append(&b.inline_buf, item)
			return
		}
		hb, err := make([dynamic]_Fresh_Reg_Diff, len(b.inline_buf), 16, alloc)
		if err != nil {
			return
		}
		copy(hb[:], b.inline_buf[:])
		b.heap_buf = hb
		b.on_heap = true
	}
	_, _ = append(&b.heap_buf, item)
}

@(private = "package")
_fresh_reg_diff_apply :: proc "contextless" (c: ^Checker, mark: Member_Builder_Mark, b: ^_Fresh_Reg_Diff_Buf) {
	diffs := b.heap_buf[:] if b.on_heap else b.inline_buf[:]
	if len(diffs) == 0 {
		return
	}
	props := c.member_builder.props[mark.props_base:]
	for d in diffs {
		if d.rel_idx >= 0 && d.rel_idx < len(props) {
			props[d.rel_idx].type_id = d.reg_type
		}
	}
}

@(private = "package")
_fresh_reg_diff_destroy :: proc(b: ^_Fresh_Reg_Diff_Buf) {
	if b.on_heap {
		delete(b.heap_buf)
	}
	b^ = {}
}

@(private = "file", require_results)
_strip_undefined_type :: proc(c: ^Checker, id: ct.Type_Id) -> ct.Type_Id {
	if !c.opts.strict_null_checks || id == ct.TYPE_NONE {
		return id
	}
	if id == ct.TYPE_UNDEFINED {
		return ct.TYPE_NEVER
	}
	if ct.store_kind(&c.store, id) != .Union {
		return id
	}
	u := ct.store_union(&c.store, id)
	if u == nil || len(u.types) == 0 {
		return id
	}
	has_undef := false
	for m in u.types {
		if m == ct.TYPE_UNDEFINED {
			has_undef = true
			break
		}
	}
	if !has_undef {
		return id
	}
	rem_stack: [16]ct.Type_Id = ---
	rem_buf, rem_heap := _stack_or_heap_alloc(ct.Type_Id, rem_stack[:], len(u.types), c.heap_alloc)
	defer if rem_heap {
		delete(rem_buf, c.heap_alloc)
	}
	rem_n := 0
	for m in u.types {
		if m == ct.TYPE_UNDEFINED {
			continue
		}
		rem_buf[rem_n] = m
		rem_n += 1
	}
	if rem_n == 0 {
		return ct.TYPE_UNDEFINED
	}
	if rem_n == 1 {
		return rem_buf[0]
	}
	res, _ := ct.make_union(&c.store, rem_buf[:rem_n])
	return res
}

@(private = "file")
_merge_single_spread_prop :: proc(
	c: ^Checker,
	mark: Member_Builder_Mark,
	fresh_diffs: ^_Fresh_Reg_Diff_Buf,
	np_in: ct.Prop_Info,
) {
	np := np_in
	// Spreading copies enumerable data values (getters become writable data properties).
	if (.Get_Accessor in np.flags) || (.Set_Accessor in np.flags) {
		np.flags -= {.Get_Accessor, .Set_Accessor, .Readonly}
	}
	if c.in_const_context {
		np.flags += {.Readonly}
	}
	// TS object spread: spreading an `.Optional` property over an existing property merges
	// types (`prev | stripUndefined(np)`) and preserves requiredness if `prev` was required!
	if .Optional in np.flags {
		existing_slice := c.member_builder.props[mark.props_base:]
		for &ep, rel_idx in existing_slice {
			if ep.name == np.name {
				add_t := _strip_undefined_type(c, np.type_id) if (.Optional not_in ep.flags) else np.type_id
				combined_t, _ := ct.make_union2(&c.store, ep.type_id, add_t)
				ep.type_id = combined_t
				if fresh_diffs != nil && _fresh_reg_diff_nonempty(fresh_diffs) {
					_fresh_reg_diff_record(fresh_diffs, rel_idx, combined_t, c.heap_alloc)
				}
				return
			}
		}
	}
	rel_idx := member_builder_add_prop(c, mark, np)
	if fresh_diffs != nil && _fresh_reg_diff_nonempty(fresh_diffs) {
		_fresh_reg_diff_record(fresh_diffs, rel_idx, np.type_id, c.heap_alloc)
	}
}

@(private = "package")
_merge_spread_props :: proc(
	c: ^Checker,
	mark: Member_Builder_Mark,
	fresh_diffs: ^_Fresh_Reg_Diff_Buf,
	spread_t: ct.Type_Id,
	generic_spreads: ^[dynamic]ct.Type_Id = nil,
) {
	sk := ct.store_kind(&c.store, spread_t)
	if sk == .Object {
		ensure_object_members_resolved(c, spread_t)
		sobj := ct.store_object(&c.store, spread_t)
		if sobj == nil {
			return
		}
		props_stack: [16]ct.Prop_Info = ---
		props_snap, props_heap := _stack_or_heap_copy(ct.object_props(&c.store, sobj), props_stack[:], c.heap_alloc)
		defer if props_heap {
			delete(props_snap, c.heap_alloc)
		}
		idx_stack: [4]ct.Index_Info = ---
		idx_snap, idx_heap := _stack_or_heap_copy(ct.object_index_infos(&c.store, sobj), idx_stack[:], c.heap_alloc)
		defer if idx_heap {
			delete(idx_snap, c.heap_alloc)
		}
		is_class_inst := (.Is_Class_Instance in ct.store_object_flags(&c.store, spread_t))
		for p in props_snap {
			if (.Private in p.flags) || (.Protected in p.flags) {
				continue
			}
			if is_class_inst && (.Method in p.flags) {
				continue
			}
			_merge_single_spread_prop(c, mark, fresh_diffs, p)
		}
		for ii in idx_snap {
			ni := ii
			if c.in_const_context {
				ni.is_readonly = true
			}
			member_builder_add_index_info(c, mark, ni, true)
		}
		return
	}
	if sk == .Intersection {
		_merge_intersection_spread_props(c, mark, fresh_diffs, spread_t, false, generic_spreads)
		return
	}
	if sk == .Mapped {
		// Concrete mapped types (e.g. `Record<string, string>` or `Record<'a' | 'b', number>`):
		// materialize when concrete so index signatures & properties flow into the spread object!
		if !could_contain_type_variables(c, spread_t) {
			if resolved := resolve_mapped_type(c, spread_t); resolved != ct.TYPE_NONE && resolved != spread_t {
				_merge_spread_props(c, mark, fresh_diffs, resolved, generic_spreads)
				return
			}
		}
	}
	if generic_spreads != nil && (sk == .Type_Parameter || sk == .Substitution || sk == .Indexed_Access || sk == .Conditional || sk == .Mapped) {
		if generic_spreads.allocator.procedure == nil {
			generic_spreads^, _ = make([dynamic]ct.Type_Id, 0, 2, c.heap_alloc)
		}
		_, _ = append(generic_spreads, spread_t)
	}
}

@(private = "file", require_results)
_is_empty_spread_member :: proc(c: ^Checker, id: ct.Type_Id) -> bool {
	f := ct.store_flags(&c.store, id)
	if (f & (ct.TYPE_FLAGS_NULLABLE | ct.TYPE_FLAGS_BOOLEAN_LIKE | ct.TYPE_FLAGS_NUMBER_LIKE | ct.TYPE_FLAGS_STRING_LIKE | ct.TYPE_FLAGS_BIGINT_LIKE | ct.Type_Flags{.Void, .Never, .Non_Primitive})) != {} {
		return true
	}
	if ct.store_kind(&c.store, id) == .Object {
		ensure_object_members_resolved(c, id)
		if obj := ct.store_object(&c.store, id); obj != nil {
			return len(ct.object_props(&c.store, obj)) == 0 && len(ct.object_index_infos(&c.store, obj)) == 0
		}
	}
	return false
}

// Collapse `{ ...(cond && { a: 1 }) }` (`false | { a: 1 }`) or `{ ...maybeObj }` (`Obj | undefined | null | {}`)
// into a single optional spread without creating a union blowup (`tsgo` `tryMergeUnionOfObjectTypeAndEmptyObject`).
@(private = "file", require_results)
_try_collapse_nullable_union_spread :: proc(
	c: ^Checker,
	union_t: ct.Type_Id,
) -> (target: ct.Type_Id, make_optional: bool, ok: bool) {
	u := ct.store_union(&c.store, union_t)
	if u == nil || len(u.types) == 0 {
		return ct.TYPE_NONE, false, true
	}
	m_stack: [16]ct.Type_Id = ---
	members, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
	defer if m_heap {
		delete(members, c.heap_alloc)
	}
	non_empty := ct.TYPE_NONE
	saw_empty := false
	for m in members {
		if _is_empty_spread_member(c, m) {
			saw_empty = true
			continue
		}
		if non_empty != ct.TYPE_NONE {
			return ct.TYPE_NONE, false, false
		}
		mk := ct.store_kind(&c.store, m)
		if mk == .Mapped && !could_contain_type_variables(c, m) {
			if resolved := resolve_mapped_type(c, m); resolved != ct.TYPE_NONE && resolved != m {
				rk := ct.store_kind(&c.store, resolved)
				if rk == .Object || rk == .Intersection {
					non_empty = resolved
					continue
				}
			}
		}
		if mk != .Object && mk != .Intersection {
			return ct.TYPE_NONE, false, false
		}
		non_empty = m
	}
	return non_empty, saw_empty, true
}

@(private = "file")
_merge_optional_spread_props :: proc(
	c: ^Checker,
	mark: Member_Builder_Mark,
	fresh_diffs: ^_Fresh_Reg_Diff_Buf,
	spread_t: ct.Type_Id,
) {
	sk := ct.store_kind(&c.store, spread_t)
	if sk == .Object {
		ensure_object_members_resolved(c, spread_t)
		sobj := ct.store_object(&c.store, spread_t)
		if sobj == nil {
			return
		}
		props_stack: [16]ct.Prop_Info = ---
		props_snap, props_heap := _stack_or_heap_copy(ct.object_props(&c.store, sobj), props_stack[:], c.heap_alloc)
		defer if props_heap {
			delete(props_snap, c.heap_alloc)
		}
		idx_stack: [4]ct.Index_Info = ---
		idx_snap, idx_heap := _stack_or_heap_copy(ct.object_index_infos(&c.store, sobj), idx_stack[:], c.heap_alloc)
		defer if idx_heap {
			delete(idx_snap, c.heap_alloc)
		}
		is_class_inst := (.Is_Class_Instance in ct.store_object_flags(&c.store, spread_t))
		for p in props_snap {
			if (.Private in p.flags) || (.Protected in p.flags) {
				continue
			}
			if is_class_inst && (.Method in p.flags) {
				continue
			}
			np := p
			np.flags += {.Optional}
			_merge_single_spread_prop(c, mark, fresh_diffs, np)
		}
		for ii in idx_snap {
			ni := ii
			if c.in_const_context {
				ni.is_readonly = true
			}
			member_builder_add_index_info(c, mark, ni, true)
		}
		return
	}
	if sk == .Intersection {
		_merge_intersection_spread_props(c, mark, fresh_diffs, spread_t, true, nil)
	}
}

@(private = "file")
_collect_intersection_spread_members :: proc(
	c: ^Checker,
	spread_t: ct.Type_Id,
	props: ^[dynamic]ct.Prop_Info,
	indexes: ^[dynamic]ct.Index_Info,
	generic_spreads: ^[dynamic]ct.Type_Id,
	depth: int = 0,
) {
	if depth >= 6 || spread_t == ct.TYPE_NONE {
		return
	}
	sk := ct.store_kind(&c.store, spread_t)
	if sk == .Object {
		ensure_object_members_resolved(c, spread_t)
		sobj := ct.store_object(&c.store, spread_t)
		if sobj == nil {
			return
		}
		props_stack: [16]ct.Prop_Info = ---
		props_snap, props_heap := _stack_or_heap_copy(ct.object_props(&c.store, sobj), props_stack[:], c.heap_alloc)
		defer if props_heap {
			delete(props_snap, c.heap_alloc)
		}
		idx_stack: [4]ct.Index_Info = ---
		idx_snap, idx_heap := _stack_or_heap_copy(ct.object_index_infos(&c.store, sobj), idx_stack[:], c.heap_alloc)
		defer if idx_heap {
			delete(idx_snap, c.heap_alloc)
		}
		is_class_inst := (.Is_Class_Instance in ct.store_object_flags(&c.store, spread_t))
		for p in props_snap {
			if (.Private in p.flags) || (.Protected in p.flags) {
				continue
			}
			if is_class_inst && (.Method in p.flags) {
				continue
			}
			found_idx := -1
			for ep, idx in props^ {
				if ep.name == p.name {
					found_idx = idx
					break
				}
			}
			if found_idx >= 0 {
				ep := &props[found_idx]
				ep_opt := .Optional in ep.flags
				p_opt := .Optional in p.flags
				t1 := ep.type_id
				t2 := p.type_id
				if ep_opt && !p_opt {
					ep.flags -= {.Optional}
					t1 = _strip_undefined_type(c, t1)
				} else if !ep_opt && p_opt {
					t2 = _strip_undefined_type(c, t2)
				}
				inter_t, _ := ct.make_intersection2(&c.store, t1, t2)
				ep.type_id = inter_t
			} else {
				_, _ = append(props, p)
			}
		}
		for ii in idx_snap {
			_, _ = append(indexes, ii)
		}
		return
	}
	if sk == .Intersection {
		inter := ct.store_intersection(&c.store, spread_t)
		if inter == nil {
			return
		}
		m_stack: [16]ct.Type_Id = ---
		members, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
		defer if m_heap {
			delete(members, c.heap_alloc)
		}
		for m in members {
			_collect_intersection_spread_members(c, m, props, indexes, generic_spreads, depth + 1)
		}
		return
	}
	if sk == .Mapped {
		if !could_contain_type_variables(c, spread_t) {
			if resolved := resolve_mapped_type(c, spread_t); resolved != ct.TYPE_NONE && resolved != spread_t {
				_collect_intersection_spread_members(c, resolved, props, indexes, generic_spreads, depth + 1)
				return
			}
		}
	}
	if generic_spreads != nil && (sk == .Type_Parameter || sk == .Substitution || sk == .Indexed_Access || sk == .Conditional || sk == .Mapped) {
		if generic_spreads.allocator.procedure == nil {
			generic_spreads^, _ = make([dynamic]ct.Type_Id, 0, 2, c.heap_alloc)
		}
		_, _ = append(generic_spreads, spread_t)
	}
}

@(private = "file")
_merge_intersection_spread_props :: proc(
	c: ^Checker,
	mark: Member_Builder_Mark,
	fresh_diffs: ^_Fresh_Reg_Diff_Buf,
	spread_t: ct.Type_Id,
	make_optional: bool,
	generic_spreads: ^[dynamic]ct.Type_Id,
) {
	props, _ := make([dynamic]ct.Prop_Info, 0, 16, c.heap_alloc)
	defer delete(props)
	indexes, _ := make([dynamic]ct.Index_Info, 0, 4, c.heap_alloc)
	defer delete(indexes)
	_collect_intersection_spread_members(c, spread_t, &props, &indexes, generic_spreads)
	for p in props {
		np := p
		if make_optional {
			np.flags += {.Optional}
		}
		_merge_single_spread_prop(c, mark, fresh_diffs, np)
	}
	for ii in indexes {
		ni := ii
		if c.in_const_context {
			ni.is_readonly = true
		}
		member_builder_add_index_info(c, mark, ni, true)
	}
}

@(private = "file", require_results)
_flush_object_spread_chunk :: proc(
	c: ^Checker,
	mark: Member_Builder_Mark,
	fresh_diffs: ^_Fresh_Reg_Diff_Buf,
	generic_spreads: ^[dynamic]ct.Type_Id,
) -> ct.Type_Id {
	has_props := len(c.member_builder.props) > mark.props_base || len(c.member_builder.index_infos) > mark.indexes_base
	has_generics := generic_spreads != nil && len(generic_spreads^) > 0
	if !has_props && !has_generics {
		return ct.TYPE_NONE
	}
	chunk_t := ct.TYPE_NONE
	if has_props {
		_fresh_reg_diff_apply(c, mark, fresh_diffs)
		_fresh_reg_diff_destroy(fresh_diffs)
		chunk_obj, err := ct.make_object_type(&c.store, {.Anonymous, .Object_Literal, .Contains_Spread, .Members_Resolved, .Base_Types_Resolved})
		if err == nil {
			member_builder_freeze(c, chunk_obj, mark)
			chunk_t = chunk_obj
		}
		// P2-1: Reset the active frame's scratch slices WITHOUT popping `mb.frames[mark.frame_idx]`,
		// because `_check_object_expr` continues adding subsequent props under `mark` and owns `defer member_builder_pop`!
		member_builder_reset_frame(c, mark)
	}
	if has_generics {
		if chunk_t != ct.TYPE_NONE {
			_, _ = append(generic_spreads, chunk_t)
		}
		inter, _ := ct.make_intersection(&c.store, generic_spreads[:])
		clear(generic_spreads)
		return inter
	}
	return chunk_t
}

// Left-fold object spread combining `left` and `right`, distributing over unions
// (mirroring `tsgo`'s `getSpreadType` with a cross-product guard to prevent blowup).
@(private = "file", require_results)
_spread_combine_types :: proc(
	c: ^Checker,
	left, right: ct.Type_Id,
	depth: int,
) -> ct.Type_Id {
	if left == ct.TYPE_NONE {
		// Normalize single union/nullish spread so `{ ...maybeObj }` maps nullish/primitive
		// members to `{}` instead of leaking `undefined` out of an object literal!
		if right == ct.TYPE_NONE {
			return ct.TYPE_EMPTY_OBJECT
		}
		if _is_empty_spread_member(c, right) {
			return ct.TYPE_EMPTY_OBJECT
		}
		if ct.store_kind(&c.store, right) == .Union {
			return _spread_combine_types(c, ct.TYPE_EMPTY_OBJECT, right, depth)
		}
		return right
	}
	if right == ct.TYPE_NONE {
		return left
	}
	if left == ct.TYPE_ANY || right == ct.TYPE_ANY {
		return ct.TYPE_ANY
	}
	if left == ct.TYPE_NEVER {
		return right
	}
	if right == ct.TYPE_NEVER {
		return left
	}
	if depth >= 6 {
		inter, _ := ct.make_intersection(&c.store, []ct.Type_Id{left, right})
		return inter
	}
	lk := ct.store_kind(&c.store, left)
	rk := ct.store_kind(&c.store, right)
	if lk == .Union {
		if lu := ct.store_union(&c.store, left); lu != nil && len(lu.types) > 0 {
			r_len := 1
			if rk == .Union {
				if ru := ct.store_union(&c.store, right); ru != nil {
					r_len = len(ru.types)
				}
			}
			if len(lu.types) * r_len <= 64 {
				l_stack: [16]ct.Type_Id = ---
				l_copy, l_heap := _stack_or_heap_copy(lu.types, l_stack[:], c.heap_alloc)
				defer if l_heap {
					delete(l_copy, c.heap_alloc)
				}
				res_stack: [16]ct.Type_Id = ---
				res_buf, res_heap := _stack_or_heap_alloc(ct.Type_Id, res_stack[:], len(l_copy), c.heap_alloc)
				defer if res_heap {
					delete(res_buf, c.heap_alloc)
				}
				if len(res_buf) == len(l_copy) {
					for m, i in l_copy {
						res_buf[i] = _spread_combine_types(c, m, right, depth + 1)
					}
					u, _ := ct.make_union(&c.store, res_buf)
					return u
				}
			}
		}
	}
	if rk == .Union {
		if ru := ct.store_union(&c.store, right); ru != nil && len(ru.types) > 0 && len(ru.types) <= 64 {
			r_stack: [16]ct.Type_Id = ---
			r_copy, r_heap := _stack_or_heap_copy(ru.types, r_stack[:], c.heap_alloc)
			defer if r_heap {
				delete(r_copy, c.heap_alloc)
			}
			res_stack: [16]ct.Type_Id = ---
			res_buf, res_heap := _stack_or_heap_alloc(ct.Type_Id, res_stack[:], len(r_copy), c.heap_alloc)
			defer if res_heap {
				delete(res_buf, c.heap_alloc)
			}
			if len(res_buf) == len(r_copy) {
				for m, i in r_copy {
					res_buf[i] = _spread_combine_types(c, left, m, depth + 1)
				}
				u, _ := ct.make_union(&c.store, res_buf)
				return u
			}
		}
	}
	if _is_empty_spread_member(c, right) {
		return ct.TYPE_EMPTY_OBJECT if _is_empty_spread_member(c, left) else left
	}
	if _is_empty_spread_member(c, left) {
		return right
	}
	if lk == .Type_Parameter || lk == .Substitution || lk == .Indexed_Access || lk == .Conditional || lk == .Mapped ||
		rk == .Type_Parameter || rk == .Substitution || rk == .Indexed_Access || rk == .Conditional || rk == .Mapped {
		inter, _ := ct.make_intersection(&c.store, []ct.Type_Id{left, right})
		return inter
	}

	// Both `left` and `right` are concrete Object / Intersection types: merge right over left!
	out_obj, err := ct.make_object_type(&c.store, {.Anonymous, .Object_Literal, .Contains_Spread, .Members_Resolved, .Base_Types_Resolved})
	if err != nil {
		return left
	}
	mb_mark := member_builder_push(c)
	defer member_builder_pop(c, mb_mark)
	_merge_spread_props(c, mb_mark, nil, left, nil)
	_merge_spread_right_over_left(c, mb_mark, right)
	member_builder_freeze(c, out_obj, mb_mark)
	return out_obj
}

@(private = "file")
_merge_spread_right_over_left :: proc(
	c: ^Checker,
	mark: Member_Builder_Mark,
	right: ct.Type_Id,
) {
	rk := ct.store_kind(&c.store, right)
	if rk == .Object {
		ensure_object_members_resolved(c, right)
		robj := ct.store_object(&c.store, right)
		if robj == nil {
			return
		}
		props_stack: [16]ct.Prop_Info = ---
		props_snap, props_heap := _stack_or_heap_copy(ct.object_props(&c.store, robj), props_stack[:], c.heap_alloc)
		defer if props_heap {
			delete(props_snap, c.heap_alloc)
		}
		idx_stack: [4]ct.Index_Info = ---
		idx_snap, idx_heap := _stack_or_heap_copy(ct.object_index_infos(&c.store, robj), idx_stack[:], c.heap_alloc)
		defer if idx_heap {
			delete(idx_snap, c.heap_alloc)
		}
		for p in props_snap {
			if (.Private in p.flags) || (.Protected in p.flags) {
				continue
			}
			_merge_single_spread_prop(c, mark, nil, p)
		}
		for ii in idx_snap {
			ni := ii
			if c.in_const_context {
				ni.is_readonly = true
			}
			member_builder_add_index_info(c, mark, ni, true)
		}
		return
	}
	if rk == .Intersection {
		_merge_intersection_spread_props(c, mark, nil, right, false, nil)
	}
}

@(private = "file", require_results)
_check_array_expr :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Array_Expr,
	contextual: ct.Type_Id,
) -> ct.Type_Id {
	if e == nil {
		return make_array_type(c, ct.TYPE_NEVER, false)
	}

	// Check if contextual type expects a Tuple (or we are in `as const` context).
	c.in_array_literal_depth += 1
	defer c.in_array_literal_depth -= 1

	elem_count := len(e.elements)
	ctx_tuple, has_ctx_tuple := _extract_contextual_tuple(c, contextual, elem_count)
	want_tuple := c.in_const_context || has_ctx_tuple
	ctx_arr_elem := _extract_contextual_array_elem(c, contextual)

	// Fast stack-backed buffers for common array literals without spreads (zero heap alloc for <= 8 elems!).
	has_spread_el := false
	for raw_el in e.elements {
		if _, is_sp := raw_el.(^ast.Spread_Element); is_sp {
			has_spread_el = true
			break
		}
	}
	elem_types_stack: [8]ct.Type_Id = ---
	elem_flags_stack: [8]ct.Tuple_Elem_Flags = ---
	elem_types_dyn: [dynamic]ct.Type_Id
	elem_flags_dyn: [dynamic]ct.Tuple_Elem_Flags
	use_stack_elems := !has_spread_el && elem_count <= len(elem_types_stack)
	if !use_stack_elems {
		elem_types_dyn, _ = make([dynamic]ct.Type_Id, 0, elem_count, c.heap_alloc)
		elem_flags_dyn, _ = make([dynamic]ct.Tuple_Elem_Flags, 0, elem_count, c.heap_alloc)
	}
	defer if !use_stack_elems {
		delete(elem_types_dyn)
		delete(elem_flags_dyn)
	}
	stack_elem_len := 0
	stack_flag_len := 0

	for raw_el, i in e.elements {
		elem_ctx := ctx_arr_elem
		if has_ctx_tuple {
			if tup_el_ctx := _extract_contextual_tuple_elem(c, contextual, ctx_tuple, elem_count, i); tup_el_ctx != ct.TYPE_NONE {
				elem_ctx = tup_el_ctx
			}
		}

		if _, is_el := raw_el.(^ast.Elision); is_el {
			if use_stack_elems {
				elem_types_stack[stack_elem_len] = ct.TYPE_UNDEFINED
				stack_elem_len += 1
				elem_flags_stack[stack_flag_len] = ct.Tuple_Elem_Flags{.Required}
				stack_flag_len += 1
			} else {
				_, _ = append(&elem_types_dyn, ct.TYPE_UNDEFINED)
				_, _ = append(&elem_flags_dyn, ct.Tuple_Elem_Flags{.Required})
			}
		} else if el, is_spread := raw_el.(^ast.Spread_Element); is_spread {
			if el == nil {
				continue
			}
			st := check_expr(c, file_id, el.argument)
			if st == ct.TYPE_NEVER || st == ct.TYPE_SILENT_NEVER {
				continue
			}
			if arr_el, _, is_arr := get_array_element_type(c, st); is_arr {
				if want_tuple {
					_, _ = append(&elem_types_dyn, arr_el)
					_, _ = append(&elem_flags_dyn, ct.Tuple_Elem_Flags{.Rest})
				} else {
					_, _ = append(&elem_types_dyn, arr_el)
				}
			} else if ct.store_kind(&c.store, st) == .Tuple {
				if tup := ct.store_tuple(&c.store, st); tup != nil {
					tup_elems := tup.elem_types
					tup_flags := tup.elem_flags
					if want_tuple {
						for te, ti in tup_elems {
							_, _ = append(&elem_types_dyn, te)
							_, _ = append(&elem_flags_dyn, tup_flags[ti])
						}
					} else {
						for te, ti in tup_elems {
							tf := tup_flags[ti] if ti < len(tup_flags) else ct.Tuple_Elem_Flags{.Required}
							if .Variadic in tf {
								if iter_el, ok := get_iterable_element_type(c, te); ok {
									_, _ = append(&elem_types_dyn, iter_el)
								} else {
									_, _ = append(&elem_types_dyn, te)
								}
							} else {
								_, _ = append(&elem_types_dyn, te)
							}
						}
					}
				}
			} else if ct.store_kind(&c.store, st) == .Type_Parameter && _is_array_or_tuple_constrained(c, st) {
				if want_tuple {
					_, _ = append(&elem_types_dyn, st)
					_, _ = append(&elem_flags_dyn, ct.Tuple_Elem_Flags{.Variadic})
				} else if iter_el, ok := get_iterable_element_type(c, st); ok {
					_, _ = append(&elem_types_dyn, iter_el)
				} else {
					_, _ = append(&elem_types_dyn, ct.TYPE_UNKNOWN)
				}
			} else if iter_el, ok := get_iterable_element_type(c, st); ok {
				_check_iterator_next_assignable(c, file_id, el.span, st, ct.TYPE_UNDEFINED, false)
				_, _ = append(&elem_types_dyn, iter_el)
				_, _ = append(&elem_flags_dyn, ct.Tuple_Elem_Flags{.Rest})
			} else if sym_iter_el, sym_ok := _get_symbol_iterator_element_type(c, st, false); sym_ok {
				_check_iterator_next_assignable(c, file_id, el.span, st, ct.TYPE_UNDEFINED, false)
				_, _ = append(&elem_types_dyn, sym_iter_el)
				_, _ = append(&elem_flags_dyn, ct.Tuple_Elem_Flags{.Rest})
			} else {
				emit_diag(c, file_id, el.span, diag.DIAG_T_NOT_ITERABLE, "spread_not_iterable", "Iterable", type_string(c, st))
				_, _ = append(&elem_types_dyn, ct.TYPE_ANY)
				_, _ = append(&elem_flags_dyn, ct.Tuple_Elem_Flags{.Rest})
			}
		} else if el, is_expr := ast.array_elem_as_expr(raw_el); is_expr {
			raw_et := check_expr(c, file_id, el, elem_ctx)
			et := raw_et
			if c.in_const_context {
				et = ct.get_regular_type(&c.store, raw_et)
			} else if !_array_elem_context_prefers_literal(c, elem_ctx) {
				// Under `!strictNullChecks`, keep `null`/`undefined` unwidened inside array literals
				// until BCT completes at the outermost array literal (`arrayLiteralWidened.ts`).
				if !c.opts.strict_null_checks && (raw_et == ct.TYPE_NULL || raw_et == ct.TYPE_UNDEFINED) {
					et = raw_et
				} else {
					et = widen_fresh_type(c, raw_et)
				}
			} else {
				et = ct.get_regular_type(&c.store, raw_et)
			}
			// Preserve `.Fresh_Literal` on object-literal elements when contextually typed
			// so excess-property checking fires on array literals targeting arrays/numeric indexers!
			if elem_ctx != ct.TYPE_NONE && !c.in_const_context {
				if raw_h := ct.store_header(&c.store, raw_et); raw_h != nil &&
					raw_h.kind == .Object && (.Fresh_Literal in raw_h.object_flags) {
					et = raw_et
					// For numeric-index-only contextual objects (`{ [n: number]: { a; b } }`),
					// check excess properties directly on the fresh object-literal element
					// (`arrayLiterals.ts` TS2353) since index-signature relation skips `check_excess`.
					if !want_tuple && c.diags != nil {
						if _, _, ctx_is_arr := get_array_element_type(c, contextual); !ctx_is_arr &&
							ct.store_kind(&c.store, contextual) == .Object {
							if !is_type_assignable_to(c, raw_et, elem_ctx) &&
								is_type_assignable_to(c, ct.get_regular_type(&c.store, raw_et), elem_ctx) {
								_ = check_type_assignable_to(c, raw_et, elem_ctx, file_id, ast.expr_span(el), diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
							}
						}
					}
				}
			}
			if use_stack_elems {
				elem_types_stack[stack_elem_len] = et
				stack_elem_len += 1
				elem_flags_stack[stack_flag_len] = ct.Tuple_Elem_Flags{.Required}
				stack_flag_len += 1
			} else {
				_, _ = append(&elem_types_dyn, et)
				_, _ = append(&elem_flags_dyn, ct.Tuple_Elem_Flags{.Required})
			}
		}
	}

	elem_types := elem_types_stack[:stack_elem_len] if use_stack_elems else elem_types_dyn[:]
	elem_flags := elem_flags_stack[:stack_flag_len] if use_stack_elems else elem_flags_dyn[:]

	if want_tuple {
		is_ro := c.in_const_context && !_has_mutable_array_like_type(c, contextual)
		return eval_tuple_type(c, elem_types, elem_flags, nil, is_ro)
	}

	if len(elem_types) == 0 {
		// Empty `[]` against a union of >= 2 array types (`string[] | Promise<string[]>[]`)
		// stays `never[]` so it assigns cleanly to whichever union member is expected.
		if ctx_arr_elem != ct.TYPE_NONE && !_is_multi_array_union_context(c, contextual) {
			return make_array_type(c, ctx_arr_elem, false)
		}
		if !c.opts.strict_null_checks {
			if c.in_array_literal_depth == 1 {
				return make_array_type(c, ct.TYPE_ANY, false)
			}
			return make_array_type(c, ct.TYPE_UNDEFINED, false)
		}
		return make_array_type(c, ct.TYPE_NEVER, false)
	}
	res_arr: ct.Type_Id
	if len(elem_types) >= 2 {
		if bct := _get_best_common_type(c, elem_types); bct != ct.TYPE_NONE {
			res_arr = make_array_type(c, bct, false)
		} else {
			elem_union, _ := ct.make_union(&c.store, elem_types)
			res_arr = make_array_type(c, elem_union, false)
		}
	} else {
		elem_union, _ := ct.make_union(&c.store, elem_types)
		res_arr = make_array_type(c, elem_union, false)
	}
	if !c.opts.strict_null_checks && !c.in_const_context && c.in_array_literal_depth == 1 {
		res_arr = _widen_array_literal_nullish(c, res_arr, 0)
	}
	return res_arr
}

@(private = "file", require_results)
_widen_array_literal_nullish :: proc(c: ^Checker, id: ct.Type_Id, depth: int) -> ct.Type_Id {
	if depth >= 8 {
		return id
	}
	if id == ct.TYPE_NULL || id == ct.TYPE_UNDEFINED || id == ct.TYPE_NEVER {
		return ct.TYPE_ANY
	}
	if el, is_ro, is_arr := get_array_element_type(c, id); is_arr {
		wel := _widen_array_literal_nullish(c, el, depth + 1)
		if wel != el {
			return make_array_type(c, wel, is_ro)
		}
		return id
	}
	return id
}

@(private = "file", require_results)
_union_contextual_prop_prefers_literal :: proc(c: ^Checker, ctx: ct.Type_Id, prop: str.Atom) -> bool {
	if ctx == ct.TYPE_NONE || prop == str.ATOM_NONE || ct.store_kind(&c.store, ctx) != .Union {
		return false
	}
	u := ct.store_union(&c.store, ctx)
	if u == nil || len(u.types) < 2 {
		return false
	}
	u_stack: [16]ct.Type_Id = ---
	u_copy, u_heap := _stack_or_heap_copy(u.types, u_stack[:], c.heap_alloc)
	defer if u_heap {
		delete(u_copy, c.heap_alloc)
	}
	for m in u_copy {
		mf := ct.store_flags(&c.store, m)
		if (mf & (ct.TYPE_FLAGS_NULLABLE | ct.TYPE_FLAGS_PRIMITIVE)) != {} {
			continue
		}
		if pt := _get_contextual_property_type(c, m, prop, 1); pt != ct.TYPE_NONE && _context_prefers_literal(c, pt) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_expr_make_promise_like_type :: proc(c: ^Checker, elem_t: ct.Type_Id) -> ct.Type_Id {
	_ensure_globals_cached(c)
	if c.global_promise_like_sym == binder.SYMBOL_ID_NONE {
		return ct.TYPE_NONE
	}
	pl_decl := get_declared_type_of_symbol(c, c.global_promise_like_sym)
	if pl_decl == ct.TYPE_NONE || pl_decl == ct.TYPE_ERROR {
		return ct.TYPE_NONE
	}
	args := [1]ct.Type_Id{elem_t}
	ref, err := ct.make_type_reference(&c.store, pl_decl, args[:])
	if err != nil {
		return ct.TYPE_NONE
	}
	return ref
}

@(private = "file", require_results)
_get_non_null_assert_type :: proc(c: ^Checker, inner_t: ct.Type_Id) -> ct.Type_Id {
	if inner_t == ct.TYPE_NONE || inner_t == ct.TYPE_ERROR || inner_t == ct.TYPE_ANY {
		return inner_t
	}
	nn, _ := ct.get_non_nullable_type(&c.store, inner_t)
	if c.opts.strict_null_checks {
		k := ct.store_kind(&c.store, nn)
		if k == .Type_Parameter || k == .Indexed_Access || k == .Conditional || k == .Substitution {
			inter, _ := ct.make_intersection2(&c.store, nn, ct.TYPE_EMPTY_OBJECT)
			return inter
		}
	}
	return nn
}

@(private = "file", require_results)
_is_this_type_marker :: proc(c: ^Checker, id: ct.Type_Id) -> bool {
	h := ct.store_header(&c.store, id)
	if h == nil || h.kind != .Object || (.Reference not_in h.object_flags) {
		return false
	}
	obj := ct.store_object(&c.store, id)
	if obj == nil || len(ct.object_type_args(&c.store, obj)) != 1 {
		return false
	}
	_ensure_globals_cached(c)
	return (c.global_this_type_sym != binder.SYMBOL_ID_NONE && h.symbol == c.global_this_type_sym) ||
		obj.name == c.atom_this_type
}

@(private = "package", require_results)
_get_contextual_property_type :: proc(c: ^Checker, ctx: ct.Type_Id, prop: str.Atom, depth: int = 0) -> ct.Type_Id {
	if ctx == ct.TYPE_NONE || prop == str.ATOM_NONE || depth >= 8 {
		return ct.TYPE_NONE
	}
	h := ct.store_header(&c.store, ctx)
	if h == nil {
		return ct.TYPE_NONE
	}
	switch h.kind {
	case .Intrinsic, .Literal, .Unique_Symbol, .Template_Literal, .String_Mapping, .Index:
		return ct.TYPE_NONE
	case .Indexed_Access, .Conditional, .Substitution, .Type_Parameter:
		if resolved := _resolve_deferred_property_base(c, ctx); resolved != ct.TYPE_NONE && resolved != ctx {
			if r := _get_contextual_property_type(c, resolved, prop, depth + 1); r != ct.TYPE_NONE {
				return r
			}
		}
		if base := get_base_constraint_type(c, ctx); base != ct.TYPE_NONE && base != ctx && base != ct.TYPE_UNKNOWN {
			return _get_contextual_property_type(c, base, prop, depth + 1)
		}
		return ct.TYPE_NONE
	case .Mapped:
		if p, found, handled, is_concrete := get_property_of_mapped_type(c, ctx, prop); handled {
			if found {
				return p.type_id
			}
			if idx_v, idx_found, idx_handled := get_index_value_of_mapped_type(c, ctx, ct.TYPE_STRING); idx_handled {
				return idx_v if idx_found else ct.TYPE_NONE
			}
			if is_concrete {
				return ct.TYPE_NONE
			}
		} else if resolved := resolve_mapped_type(c, ctx); resolved != ct.TYPE_NONE && resolved != ctx {
			return _get_contextual_property_type(c, resolved, prop, depth + 1)
		}
		if base := get_base_constraint_type(c, ctx); base != ct.TYPE_NONE && base != ctx && base != ct.TYPE_UNKNOWN {
			return _get_contextual_property_type(c, base, prop, depth + 1)
		}
		return ct.TYPE_NONE
	case .Intersection:
		inter := ct.store_intersection(&c.store, ctx)
		if inter == nil || len(inter.types) == 0 {
			return ct.TYPE_NONE
		}
		m_stack: [16]ct.Type_Id = ---
		m_copy, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
		defer if m_heap {
			delete(m_copy, c.heap_alloc)
		}
		found_stack: [16]ct.Type_Id = ---
		found_buf, found_heap := _stack_or_heap_alloc(ct.Type_Id, found_stack[:], len(m_copy), c.heap_alloc)
		defer if found_heap {
			delete(found_buf, c.heap_alloc)
		}
		found_len := 0
		for m in m_copy {
			if _is_this_type_marker(c, m) {
				continue
			}
			if pt := _get_contextual_property_type(c, m, prop, depth + 1); pt != ct.TYPE_NONE {
				if found_len < len(found_buf) {
					found_buf[found_len] = pt
					found_len += 1
				}
			}
		}
		if found_len == 0 {
			return ct.TYPE_NONE
		}
		if found_len == 1 {
			return found_buf[0]
		}
		res, _ := ct.make_intersection(&c.store, found_buf[:found_len])
		return res
	case .Union:
		u := ct.store_union(&c.store, ctx)
		if u == nil || len(u.types) == 0 {
			return ct.TYPE_NONE
		}
		u_stack: [16]ct.Type_Id = ---
		u_copy, u_heap := _stack_or_heap_copy(u.types, u_stack[:], c.heap_alloc)
		defer if u_heap {
			delete(u_copy, c.heap_alloc)
		}
		found_stack: [16]ct.Type_Id = ---
		found_buf, found_heap := _stack_or_heap_alloc(ct.Type_Id, found_stack[:], len(u_copy), c.heap_alloc)
		defer if found_heap {
			delete(found_buf, c.heap_alloc)
		}
		found_len := 0
		for m in u_copy {
			mf := ct.store_flags(&c.store, m)
			if (mf & (ct.TYPE_FLAGS_NULLABLE | ct.TYPE_FLAGS_PRIMITIVE)) != {} {
				continue
			}
			if pt := _get_contextual_property_type(c, m, prop, depth + 1); pt != ct.TYPE_NONE {
				if found_len < len(found_buf) {
					found_buf[found_len] = pt
					found_len += 1
				}
			}
		}
		if found_len == 0 {
			return ct.TYPE_NONE
		}
		if found_len == 1 {
			return found_buf[0]
		}
		res, _ := ct.make_union(&c.store, found_buf[:found_len])
		return res
	case .Object, .Tuple:
		if p, ok := get_property_of_type(c, ctx, prop); ok {
			return p.type_id
		}
		if _is_numeric_prop_name(atom_str(c, prop)) {
			if idx_v, ok := get_index_value_of_type(c, ctx, ct.TYPE_NUMBER); ok {
				return idx_v
			}
		}
		if idx_v, ok := get_index_value_of_type(c, ctx, ct.TYPE_STRING); ok {
			return idx_v
		}
		return ct.TYPE_NONE
	}
	return ct.TYPE_NONE
}

@(private = "file", require_results)
_array_elem_context_prefers_literal :: proc(c: ^Checker, ctx: ct.Type_Id) -> bool {
	if ctx == ct.TYPE_NONE {
		return false
	}
	// An unconstrained non-`const` type parameter (e.g. `K`, `V` in `new Map([['a', 'b']])`)
	// must widen fresh literal elements inside mutable array/tuple literals!
	// A constrained type parameter (e.g. `C extends string`) still prefers literals.
	if ct.store_kind(&c.store, ctx) == .Type_Parameter {
		if tp := ct.store_type_param(&c.store, ctx); tp != nil && !tp.is_const {
			con := get_type_param_constraint(c, ctx)
			if con == ct.TYPE_NONE || con == ct.TYPE_UNKNOWN {
				return false
			}
			return true
		}
	}
	return _context_prefers_literal(c, ctx)
}

@(private = "package", require_results)
_context_prefers_literal :: proc(c: ^Checker, ctx: ct.Type_Id, depth: int = 0) -> bool {
	if ctx == ct.TYPE_NONE || depth >= 8 {
		return false
	}
	f := ct.store_flags(&c.store, ctx)
	if (f & (ct.TYPE_FLAGS_UNIT | ct.Type_Flags{.Type_Parameter, .Template_Literal, .Index})) != {} {
		return true
	}
	k := ct.store_kind(&c.store, ctx)
	if k == .Union {
		if u := ct.store_union(&c.store, ctx); u != nil {
			u_stack: [16]ct.Type_Id = ---
			u_copy, u_heap := _stack_or_heap_copy(u.types, u_stack[:], c.heap_alloc)
			defer if u_heap {
				delete(u_copy, c.heap_alloc)
			}
			for m in u_copy {
				if _context_prefers_literal(c, m, depth + 1) {
					return true
				}
			}
		}
	} else if k == .Intersection {
		if inter := ct.store_intersection(&c.store, ctx); inter != nil {
			m_stack: [16]ct.Type_Id = ---
			m_copy, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
			defer if m_heap {
				delete(m_copy, c.heap_alloc)
			}
			for m in m_copy {
				if _context_prefers_literal(c, m, depth + 1) {
					return true
				}
			}
		}
	} else if k == .Substitution {
		if sub := ct.store_substitution(&c.store, ctx); sub != nil {
			return _context_prefers_literal(c, sub.base_type, depth + 1)
		}
	} else if k == .Indexed_Access {
		if resolved := _resolve_deferred_property_base(c, ctx); resolved != ct.TYPE_NONE && resolved != ctx {
			if _context_prefers_literal(c, resolved, depth + 1) {
				return true
			}
		}
		if base := get_base_constraint_type(c, ctx); base != ct.TYPE_NONE && base != ctx && base != ct.TYPE_UNKNOWN {
			return _context_prefers_literal(c, base, depth + 1)
		}
	} else if k == .Mapped {
		if md := ct.store_mapped(&c.store, ctx); md != nil && md.resolved_object != ct.TYPE_NONE {
			return _context_prefers_literal(c, md.resolved_object, depth + 1)
		}
	} else if k == .Conditional {
		if _context_prefers_literal(c, get_conditional_true_type(c, ctx), depth + 1) ||
			_context_prefers_literal(c, get_conditional_false_type(c, ctx), depth + 1) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_is_array_or_tuple_type :: proc(c: ^Checker, id: ct.Type_Id, depth: int = 0) -> bool {
	if id == ct.TYPE_NONE || depth >= 8 {
		return false
	}
	if _, _, is_arr := get_array_element_type(c, id); is_arr {
		return true
	}
	k := ct.store_kind(&c.store, id)
	if k == .Tuple {
		return true
	}
	if k == .Union {
		if u := ct.store_union(&c.store, id); u != nil && len(u.types) > 0 {
			for m in u.types {
				if !_is_array_or_tuple_type(c, m, depth + 1) {
					return false
				}
			}
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_is_array_or_tuple_constrained :: proc(c: ^Checker, tp: ct.Type_Id) -> bool {
	base := get_base_constraint_type(c, tp)
	if base == ct.TYPE_NONE || base == tp {
		return false
	}
	return _is_array_or_tuple_type(c, base)
}

@(private = "file", require_results)
_tuple_accepts_arity :: proc(tup: ^ct.Tuple_Data, arity: int) -> bool {
	if tup == nil {
		return false
	}
	if arity < int(tup.min_length) {
		return false
	}
	if (.Rest in tup.combined_flags) || (.Variadic in tup.combined_flags) {
		return true
	}
	return arity <= len(tup.elem_types)
}

@(private = "file", require_results)
_extract_contextual_tuple :: proc(c: ^Checker, ctx: ct.Type_Id, elem_count: int = -1, depth: int = 0) -> (ct.Type_Id, bool) {
	if ctx == ct.TYPE_NONE || depth >= 4 {
		return ct.TYPE_NONE, false
	}
	k := ct.store_kind(&c.store, ctx)
	if k == .Tuple {
		return ctx, true
	}
	if k == .Type_Parameter {
		if con := get_type_param_constraint(c, ctx); con != ct.TYPE_NONE {
			return _extract_contextual_tuple(c, con, elem_count, depth + 1)
		}
		return ct.TYPE_NONE, false
	}
	if k == .Intersection {
		if inter := ct.store_intersection(&c.store, ctx); inter != nil {
			for m in inter.types {
				if ct.store_kind(&c.store, m) == .Tuple {
					// Return TYPE_NONE with `has_tuple = true` so element extraction intersects all tuple constituents.
					return ct.TYPE_NONE, true
				}
			}
		}
		return ct.TYPE_NONE, false
	}
	if k == .Union {
		if u := ct.store_union(&c.store, ctx); u != nil {
			first_tup := ct.TYPE_NONE
			compat_tup := ct.TYPE_NONE
			compat_count := 0
			for m in u.types {
				if ct.store_kind(&c.store, m) == .Tuple {
					if first_tup == ct.TYPE_NONE {
						first_tup = m
					}
					if elem_count >= 0 {
						if tup := ct.store_tuple(&c.store, m); _tuple_accepts_arity(tup, elem_count) {
							compat_tup = m
							compat_count += 1
						}
					}
				}
			}
			if compat_count == 1 {
				return compat_tup, true
			}
			if compat_count > 1 {
				// Multiple arity-compatible tuples in union: return TYPE_NONE with `has_tuple = true`
				// so `_extract_contextual_tuple_elem` unions their i-th element types!
				return ct.TYPE_NONE, true
			}
			if first_tup != ct.TYPE_NONE {
				return first_tup, true
			}
		}
	}
	return ct.TYPE_NONE, false
}

@(private = "file", require_results)
_extract_contextual_tuple_elem :: proc(
	c: ^Checker,
	ctx: ct.Type_Id,
	single_tuple: ct.Type_Id,
	elem_count: int,
	idx: int,
	depth: int = 0,
) -> ct.Type_Id {
	if single_tuple != ct.TYPE_NONE {
		if tup := ct.store_tuple(&c.store, single_tuple); tup != nil {
			if ct_el, _, ok := _tuple_elem_type_at_index(c, tup, idx); ok {
				return ct_el
			}
		}
		return ct.TYPE_NONE
	}
	if ctx == ct.TYPE_NONE || depth >= 4 {
		return ct.TYPE_NONE
	}
	k := ct.store_kind(&c.store, ctx)
	if k == .Type_Parameter {
		if con := get_type_param_constraint(c, ctx); con != ct.TYPE_NONE {
			return _extract_contextual_tuple_elem(c, con, ct.TYPE_NONE, elem_count, idx, depth + 1)
		}
		return ct.TYPE_NONE
	}
	if k == .Intersection {
		if inter := ct.store_intersection(&c.store, ctx); inter != nil {
			parts: [16]ct.Type_Id
			pn := 0
			for m in inter.types {
				if ct.store_kind(&c.store, m) == .Tuple {
					if tup := ct.store_tuple(&c.store, m); tup != nil {
						if ct_el, _, ok := _tuple_elem_type_at_index(c, tup, idx); ok && pn < len(parts) {
							parts[pn] = ct_el
							pn += 1
						}
					}
				}
			}
			if pn == 1 {
				return parts[0]
			}
			if pn > 1 {
				res, _ := ct.make_intersection(&c.store, parts[:pn])
				return res
			}
		}
		return ct.TYPE_NONE
	}
	if k == .Union {
		if u := ct.store_union(&c.store, ctx); u != nil {
			parts: [16]ct.Type_Id
			pn := 0
			for m in u.types {
				if ct.store_kind(&c.store, m) == .Tuple {
					if tup := ct.store_tuple(&c.store, m); tup != nil && (elem_count < 0 || _tuple_accepts_arity(tup, elem_count)) {
						if ct_el, _, ok := _tuple_elem_type_at_index(c, tup, idx); ok && pn < len(parts) {
							parts[pn] = ct_el
							pn += 1
						}
					}
				}
			}
			if pn == 1 {
				return parts[0]
			}
			if pn > 1 {
				res, _ := ct.make_union(&c.store, parts[:pn])
				return res
			}
		}
	}
	return ct.TYPE_NONE
}

@(private = "file", require_results)
_is_multi_array_union_context :: proc(c: ^Checker, ctx: ct.Type_Id) -> bool {
	if ctx == ct.TYPE_NONE || ct.store_kind(&c.store, ctx) != .Union {
		return false
	}
	u := ct.store_union(&c.store, ctx)
	if u == nil || len(u.types) < 2 {
		return false
	}
	arr_count := 0
	for m in u.types {
		if _, _, is_arr := get_array_element_type(c, m); is_arr {
			arr_count += 1
			if arr_count >= 2 {
				return true
			}
		}
	}
	return false
}

// TypeScript `getBestCommonType` subtype reduction for array literal elements.
@(private = "file", require_results)
_get_best_common_type :: proc(c: ^Checker, types: []ct.Type_Id) -> ct.Type_Id {
	if len(types) < 2 || len(types) > 32 {
		return ct.TYPE_NONE
	}
	best := ct.TYPE_NONE
	for cand in types {
		if cand == ct.TYPE_NONE || cand == ct.TYPE_ERROR {
			return ct.TYPE_NONE
		}
		if cand == ct.TYPE_ANY {
			return ct.TYPE_ANY
		}
		if cand == ct.TYPE_NEVER {
			continue
		}
		if !c.opts.strict_null_checks && (cand == ct.TYPE_NULL || cand == ct.TYPE_UNDEFINED) {
			continue
		}
		if _is_empty_or_weak_object_type(c, cand) {
			continue
		}
		all_sub := true
		for other in types {
			if other == cand || other == ct.TYPE_NEVER {
				continue
			}
			if !c.opts.strict_null_checks && (other == ct.TYPE_NULL || other == ct.TYPE_UNDEFINED) {
				continue
			}
			if !_can_subtype_reduce_union_pair(c, other, cand) {
				all_sub = false
				break
			}
		}
		if all_sub {
			best = cand
			break
		}
	}
	return best
}

@(private = "file", require_results)
_extract_contextual_array_elem :: proc(c: ^Checker, ctx: ct.Type_Id, depth: int = 0) -> ct.Type_Id {
	if ctx == ct.TYPE_NONE || depth >= 4 {
		return ct.TYPE_NONE
	}
	if (ct.store_flags(&c.store, ctx) & ct.TYPE_FLAGS_STRING_LIKE) != {} {
		return ct.TYPE_NONE
	}
	if elem, _, ok := get_array_element_type(c, ctx); ok {
		return elem
	}
	k := ct.store_kind(&c.store, ctx)
	if k == .Type_Parameter {
		if con := get_type_param_constraint(c, ctx); con != ct.TYPE_NONE {
			return _extract_contextual_array_elem(c, con, depth + 1)
		}
		return ct.TYPE_NONE
	}
	if k == .Union {
		u := ct.store_union(&c.store, ctx)
		if u == nil || len(u.types) == 0 {
			return ct.TYPE_NONE
		}
		m_stack: [16]ct.Type_Id = ---
		members, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
		defer if m_heap {
			delete(members, c.heap_alloc)
		}
		if len(members) != len(u.types) {
			return ct.TYPE_NONE
		}
		arr_stack: [16]ct.Type_Id = ---
		arr_elems, arr_heap := _stack_or_heap_alloc(ct.Type_Id, arr_stack[:], len(members), c.heap_alloc)
		defer if arr_heap {
			delete(arr_elems, c.heap_alloc)
		}
		idx_stack: [16]ct.Type_Id = ---
		idx_elems, idx_heap := _stack_or_heap_alloc(ct.Type_Id, idx_stack[:], len(members), c.heap_alloc)
		defer if idx_heap {
			delete(idx_elems, c.heap_alloc)
		}
		if len(arr_elems) != len(members) || len(idx_elems) != len(members) {
			return ct.TYPE_NONE
		}
		arr_n := 0
		idx_n := 0
		for m in members {
			if (ct.store_flags(&c.store, m) & ct.TYPE_FLAGS_STRING_LIKE) != {} {
				continue
			}
			if elem, _, is_arr := get_array_element_type(c, m); is_arr {
				if arr_n < len(arr_elems) {
					arr_elems[arr_n] = elem
					arr_n += 1
				}
			} else if iter_el, is_iter := get_iterable_element_type(c, m); is_iter {
				if arr_n < len(arr_elems) {
					arr_elems[arr_n] = iter_el
					arr_n += 1
				}
			} else if ct.store_kind(&c.store, m) == .Type_Parameter {
				if con := get_type_param_constraint(c, m); con != ct.TYPE_NONE {
					if sub := _extract_contextual_array_elem(c, con, depth + 1); sub != ct.TYPE_NONE {
						if arr_n < len(arr_elems) {
							arr_elems[arr_n] = sub
							arr_n += 1
						}
					}
				}
			} else if arr_n == 0 {
				if idx_v, has_idx := get_index_value_of_type(c, m, ct.TYPE_NUMBER); has_idx {
					if idx_n < len(idx_elems) {
						idx_elems[idx_n] = idx_v
						idx_n += 1
					}
				}
			}
		}
		if arr_n > 0 {
			if arr_n == 1 {
				return arr_elems[0]
			}
			res, _ := ct.make_union(&c.store, arr_elems[:arr_n])
			return res
		}
		if idx_n > 0 {
			if idx_n == 1 {
				return idx_elems[0]
			}
			res, _ := ct.make_union(&c.store, idx_elems[:idx_n])
			return res
		}
		return ct.TYPE_NONE
	}
	if iter_el, ok := get_iterable_element_type(c, ctx); ok {
		return iter_el
	}
	if idx_v, ok := get_index_value_of_type(c, ctx, ct.TYPE_NUMBER); ok {
		return idx_v
	}
	return ct.TYPE_NONE
}

// =============================================================================
// Member Access, Optional Chaining & Accessibility Checks
// =============================================================================

@(private = "file", require_results)
_check_chain_elem :: proc(c: ^Checker, file_id: binder.File_Id, elem: ast.Chain_Elem, chain_short: ^bool) -> ct.Type_Id {
	switch el in elem {
	case ^ast.Static_Member_Expr:
		return _check_static_member(c, file_id, el, true, chain_short)
	case ^ast.Computed_Member_Expr:
		return _check_computed_member(c, file_id, el, true, chain_short)
	case ^ast.Private_Field_Expr:
		return _check_private_field(c, file_id, el, true, chain_short)
	case ^ast.Call_Expr:
		return _check_call_expr(c, file_id, el, true, chain_short)
	case ^ast.Ts_Non_Null_Expr:
		if el == nil {
			return ct.TYPE_ERROR
		}
		inner := _check_chain_child(c, file_id, el.expression, chain_short)
		return _get_non_null_assert_type(c, inner)
	}
	return ct.TYPE_ERROR
}

@(private = "file", require_results)
_check_chain_child :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	expr: ast.Expr,
	chain_short: ^bool,
) -> ct.Type_Id {
	if expr == nil {
		return ct.TYPE_ERROR
	}
	res: ct.Type_Id
	#partial switch el in expr {
	case ^ast.Static_Member_Expr:
		res = _check_static_member(c, file_id, el, true, chain_short)
	case ^ast.Computed_Member_Expr:
		res = _check_computed_member(c, file_id, el, true, chain_short)
	case ^ast.Private_Field_Expr:
		res = _check_private_field(c, file_id, el, true, chain_short)
	case ^ast.Call_Expr:
		res = _check_call_expr(c, file_id, el, true, chain_short)
	case ^ast.Ts_Non_Null_Expr:
		inner := _check_chain_child(c, file_id, el.expression, chain_short)
		res = _get_non_null_assert_type(c, inner)
	case:
		// Anything else (including `Paren_Expr`, which explicitly breaks optional chain
		// short-circuiting per JS/TS spec!) evaluates via normal `check_expr`.
		return check_expr(c, file_id, expr)
	}
	if c.flow_state.eval_depth == 0 {
		_cache_node_type(c, file_id, ast.expr_id(expr), res)
	}
	return res
}

@(private = "file", require_results)
_check_static_member :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Static_Member_Expr,
	in_chain: bool,
	chain_short: ^bool = nil,
) -> ct.Type_Id {
	if e == nil {
		return ct.TYPE_ERROR
	}
	obj_t := _check_chain_child(c, file_id, e.object, chain_short) if in_chain else check_expr(c, file_id, e.object)
	is_opt := e.optional || (in_chain && chain_short == nil && _expr_is_optional_chain(e.object))

	effective_obj, became_opt := _unwrap_nullish_for_access(c, file_id, ast.expr_span(e.object), obj_t, is_opt)
	if became_opt && chain_short != nil {
		chain_short^ = true
	}
	return _finish_static_member_lookup(c, file_id, e, effective_obj, became_opt, chain_short)
}

@(private = "file", require_results)
_finish_static_member_lookup :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Static_Member_Expr,
	effective_obj: ct.Type_Id,
	became_opt: bool,
	chain_short: ^bool,
) -> ct.Type_Id {
	if effective_obj == ct.TYPE_ANY || effective_obj == ct.TYPE_ERROR {
		return effective_obj
	}
	if effective_obj == ct.TYPE_SILENT_NEVER || (effective_obj == ct.TYPE_NEVER && became_opt) {
		return ct.TYPE_UNDEFINED if (became_opt && chain_short == nil) else effective_obj
	}

	prop_atom := intern_str(c, e.property.name)
	is_super_obj := _is_super_expr(e.object)
	res_t := _lookup_property_access(c, file_id, e.property.span, effective_obj, prop_atom, e.property.name, false, e.id, is_super_obj)
	if res_t != ct.TYPE_ERROR {
		if _may_be_prop_used_before_init_receiver(c, e.object) {
			_check_property_used_before_init(c, file_id, e.id, e.property.span, e.object, effective_obj, prop_atom, e.property.name)
		}
		// TS2449: namespace-qualified class used before its declaration (e.g. `class D extends a.C` where `C` is declared later).
		if c.diags != nil && !_expr_is_declaration_file(c, file_id) {
			if rh := ct.store_header(&c.store, res_t); rh != nil && rh.kind == .Object && (.Is_Constructor_Type in rh.object_flags) && rh.symbol != binder.SYMBOL_ID_NONE {
				if csym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, rh.symbol)); csym != nil && (.Class in csym.flags) {
					_check_class_member_tdz(c, file_id, e.id, e.property.span, e.property.name, csym)
				}
			}
		}
	}
	if became_opt && chain_short == nil && c.opts.strict_null_checks {
		res_t, _ = ct.make_union2(&c.store, res_t, ct.TYPE_UNDEFINED)
	} else if !became_opt && (chain_short == nil || !chain_short^) && res_t != ct.TYPE_ERROR && res_t != ct.TYPE_ANY {
		prev_t := res_t
		res_t = get_flow_type_of_member(c, file_id, e, res_t)
		if res_t == ct.TYPE_NEVER && prev_t != ct.TYPE_NEVER {
			res_t = ct.TYPE_SILENT_NEVER
		}
	}
	return res_t
}

@(private = "file", require_results)
_check_private_field :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Private_Field_Expr,
	in_chain: bool,
	chain_short: ^bool = nil,
) -> ct.Type_Id {
	if e == nil || e.field == nil {
		return ct.TYPE_ERROR
	}
	obj_t := _check_chain_child(c, file_id, e.object, chain_short) if in_chain else check_expr(c, file_id, e.object)
	is_opt := e.optional || (in_chain && chain_short == nil && _expr_is_optional_chain(e.object))
	effective_obj, became_opt := _unwrap_nullish_for_access(c, file_id, ast.expr_span(e.object), obj_t, is_opt)
	if became_opt && chain_short != nil {
		chain_short^ = true
	}

	b, _ := strings.builder_make(0, len(e.field.name) + 1, arena.allocator(&c.arena))
	strings.write_byte(&b, '#')
	strings.write_string(&b, e.field.name)
	priv_name := strings.to_string(b)
	prop_atom := intern_str(c, priv_name)

	if c.cur_class_sym == binder.SYMBOL_ID_NONE && !_node_has_any_enclosing_class(c, file_id, e.id) {
		emit_diag(c, file_id, e.field.span, diag.DIAG_S_PRIVATE_NOT_IN_CLASS, "private_ident_outside_class", "class body", priv_name)
		return ct.TYPE_ERROR
	}

	if effective_obj == ct.TYPE_ANY || effective_obj == ct.TYPE_ERROR {
		return effective_obj
	}

	res_t := _lookup_property_access(c, file_id, e.field.span, effective_obj, prop_atom, priv_name, true, e.id)
	if res_t != ct.TYPE_ERROR && _may_be_prop_used_before_init_receiver(c, e.object) {
		_check_property_used_before_init(c, file_id, e.id, e.field.span, e.object, effective_obj, prop_atom, priv_name)
	}
	if became_opt && chain_short == nil && c.opts.strict_null_checks {
		res_t, _ = ct.make_union2(&c.store, res_t, ct.TYPE_UNDEFINED)
	} else if !became_opt && (chain_short == nil || !chain_short^) && res_t != ct.TYPE_ERROR && res_t != ct.TYPE_ANY {
		prev_t := res_t
		res_t = get_flow_type_of_member(c, file_id, e, res_t)
		if res_t == ct.TYPE_NEVER && prev_t != ct.TYPE_NEVER {
			res_t = ct.TYPE_SILENT_NEVER
		}
	}
	return res_t
}

@(private = "file", require_results)
_check_computed_member :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Computed_Member_Expr,
	in_chain: bool,
	chain_short: ^bool = nil,
) -> ct.Type_Id {
	if e == nil {
		return ct.TYPE_ERROR
	}
	obj_t := _check_chain_child(c, file_id, e.object, chain_short) if in_chain else check_expr(c, file_id, e.object)
	idx_t: ct.Type_Id
	if tpl, is_tpl := ast.expr_without_parens(e.expression).(^ast.Template_Literal); is_tpl && tpl != nil {
		idx_t = _check_template_literal(c, file_id, tpl, ct.TYPE_NONE, true)
		if c.flow_state.eval_depth == 0 {
			_cache_node_type(c, file_id, ast.expr_id(e.expression), idx_t)
		}
	} else {
		idx_t = check_expr(c, file_id, e.expression)
	}
	is_opt := e.optional || (in_chain && chain_short == nil && _expr_is_optional_chain(e.object))

	effective_obj, became_opt := _unwrap_nullish_for_access(c, file_id, ast.expr_span(e.object), obj_t, is_opt)
	if became_opt && chain_short != nil {
		chain_short^ = true
	}
	if effective_obj == ct.TYPE_ANY || effective_obj == ct.TYPE_ERROR {
		return effective_obj
	}
	// TS2476: A `const enum` member can only be accessed using a string literal (even when index is `any`).
	if _is_const_enum_object_type(c, effective_obj) && !_is_string_literal_like_expr(e.expression) {
		emit_diag(c, file_id, ast.expr_span(e.expression), diag.DIAG_T_INVALID_INDEX, "const_enum_non_literal_index", type_string(c, effective_obj), type_string(c, idx_t))
		return ct.TYPE_ERROR
	}
	if idx_t == ct.TYPE_ERROR {
		return ct.TYPE_ANY
	}

	res_t := _lookup_element_access(c, file_id, e.span, effective_obj, idx_t, e.expression, e.id)
	if became_opt && chain_short == nil && c.opts.strict_null_checks {
		res_t, _ = ct.make_union2(&c.store, res_t, ct.TYPE_UNDEFINED)
	} else if !became_opt && (chain_short == nil || !chain_short^) && res_t != ct.TYPE_ERROR && res_t != ct.TYPE_ANY {
		prev_t := res_t
		res_t = get_flow_type_of_member(c, file_id, e, res_t)
		if res_t == ct.TYPE_NEVER && prev_t != ct.TYPE_NEVER {
			res_t = ct.TYPE_SILENT_NEVER
		}
	}
	return res_t
}

@(private = "file", require_results)
_strip_nullish_and_void :: proc(c: ^Checker, id: ct.Type_Id) -> (ct.Type_Id, bool) {
	STRIP_MASK :: ct.TYPE_FLAGS_NULLABLE | ct.Type_Flags{.Void}
	h := ct.store_header(&c.store, id)
	if h == nil {
		return id, false
	}
	if (h.flags & STRIP_MASK) != {} {
		return ct.TYPE_NEVER, true
	}
	if h.kind == .Union {
		u := ct.store_union(&c.store, id)
		if u == nil || len(u.types) == 0 {
			return id, false
		}
		has_strip := false
		for m in u.types {
			if (ct.store_flags(&c.store, m) & STRIP_MASK) != {} {
				has_strip = true
				break
			}
		}
		if !has_strip {
			return id, false
		}
		rem_stack: [16]ct.Type_Id = ---
		rem_buf, rem_heap := _stack_or_heap_alloc(ct.Type_Id, rem_stack[:], len(u.types), c.heap_alloc)
		defer if rem_heap {
			delete(rem_buf, c.heap_alloc)
		}
		rem_len := 0
		for m in u.types {
			if (ct.store_flags(&c.store, m) & STRIP_MASK) != {} {
				continue
			}
			rem_buf[rem_len] = m
			rem_len += 1
		}
		if rem_len == 0 {
			return ct.TYPE_NEVER, true
		}
		if rem_len == 1 {
			return rem_buf[0], true
		}
		res, _ := ct.make_union(&c.store, rem_buf[:rem_len])
		return res, true
	}
	return id, false
}

@(private = "package", require_results)
_unwrap_nullish_for_access :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	span: sp.Span,
	obj_t: ct.Type_Id,
	is_optional: bool,
) -> (effective: ct.Type_Id, became_optional: bool) {
	if obj_t == ct.TYPE_ANY || obj_t == ct.TYPE_ERROR {
		return obj_t, is_optional
	}
	if obj_t == ct.TYPE_UNKNOWN {
		if !c.opts.strict_null_checks || is_optional {
			return ct.TYPE_EMPTY_OBJECT, is_optional
		}
		emit_diag(c, file_id, span, diag.DIAG_T_POSSIBLY_NULLISH, "object_is_unknown", "object", "unknown")
		return ct.TYPE_ERROR, is_optional
	}
	if is_optional {
		// Optional chaining (`?.`, `?.()`, `?.[k]`) strips `undefined | null | void`
		// (matching tsgo: `void` is runtime-undefined for optional calls/accesses).
		// When the LHS is provably non-nullish (`changed == false`), do NOT add `| undefined`!
		if stripped, changed := _strip_nullish_and_void(c, obj_t); changed {
			return stripped, true
		}
		return obj_t, false
	}
	if ct.is_nullable_type(&c.store, obj_t) {
		if c.opts.strict_null_checks {
			emit_diag(c, file_id, span, diag.DIAG_T_POSSIBLY_NULLISH, "possibly_nullish", "non-nullish", type_string(c, obj_t))
			nn, _ := ct.get_non_nullable_type(&c.store, obj_t)
			if nn == ct.TYPE_NEVER {
				return ct.TYPE_ERROR, false
			}
			return nn, false
		}
		// Under `strictNullChecks: false`, strip `null | undefined` constituents from unions
		// (e.g. `RegExpExecArray | null` -> `RegExpExecArray`) while preserving pure `null`/`undefined`.
		nn, _ := ct.get_non_nullable_type(&c.store, obj_t)
		if nn != ct.TYPE_NEVER {
			return nn, false
		}
	}
	return obj_t, false
}

@(private = "file", require_results)
_lookup_property_access :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	span: sp.Span,
	obj_t: ct.Type_Id,
	prop_atom: str.Atom,
	prop_str: string,
	is_private_syntax: bool,
	access_node: syntax.Node_Id = syntax.NODE_ID_NONE,
	is_super_obj: bool = false,
) -> ct.Type_Id {
	if is_super_obj {
		if super_prop, super_ok := _super_prop_with_derived_this(c, obj_t, prop_atom); super_ok {
			_check_member_accessibility(c, file_id, span, obj_t, super_prop, prop_str, access_node)
			if .Abstract in super_prop.flags {
				emit_diag(c, file_id, span, diag.DIAG_T_ABSTRACT_IN_CONCRETE, "abstract_member_super_access", "concrete member", prop_str)
			}
			_check_super_instance_field_access(c, file_id, span, obj_t, super_prop, prop_str)
			pt := super_prop.type_id
			if (.Optional in super_prop.flags) && c.opts.strict_null_checks {
				pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
			}
			return pt
		}
	}
	if prop, ok := get_property_of_type(c, obj_t, prop_atom); ok {
		_check_member_accessibility(c, file_id, span, obj_t, prop, prop_str, access_node)
		if is_super_obj && (.Abstract in prop.flags) {
			emit_diag(c, file_id, span, diag.DIAG_T_ABSTRACT_IN_CONCRETE, "abstract_member_super_access", "concrete member", prop_str)
		}
		if is_super_obj {
			_check_super_instance_field_access(c, file_id, span, obj_t, prop, prop_str)
		}
		if is_private_syntax && (.Set_Accessor in prop.flags) && (.Get_Accessor not_in prop.flags) {
			emit_diag(c, file_id, span, diag.DIAG_T_ACCESSIBILITY, "private_setter_no_getter", "readable private accessor", prop_str)
		}
		pt := prop.type_id
		if (.Optional in prop.flags) && c.opts.strict_null_checks {
			pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
		}
		return pt
	}

	// Fallback for deferred Indexed_Access (`N[A]` where `N extends { [K in A]: readonly Op[] }`),
	// Index (`keyof T` -> `string | number | symbol`),
	// narrowed Substitution (`T` narrowed from `ReadonlyArray<Op> | undefined` to `ReadonlyArray<Op>`),
	// and Conditional types whose base constraint resolves to a concrete object/array type.
	if obj_k := ct.store_kind(&c.store, obj_t); obj_k == .Indexed_Access || obj_k == .Index || obj_k == .Conditional || obj_k == .Substitution {
		if resolved := _resolve_deferred_property_base(c, obj_t); resolved != ct.TYPE_NONE && resolved != obj_t {
			if obj_k == .Indexed_Access && (resolved == ct.TYPE_ANY || resolved == ct.TYPE_ERROR) {
				return resolved
			}
			if prop, ok := get_property_of_type(c, resolved, prop_atom); ok {
				_check_member_accessibility(c, file_id, span, resolved, prop, prop_str, access_node)
				pt := prop.type_id
				if (.Optional in prop.flags) && c.opts.strict_null_checks {
					pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
				}
				return pt
			}
			if !is_private_syntax {
				if val_t, has_idx := get_index_value_of_type(c, resolved, ct.TYPE_STRING); has_idx {
					if c.opts.no_property_access_from_index_signature {
						emit_diag(c, file_id, span, diag.DIAG_T_PROPERTY_NOT_EXIST, "index_signature_dot_access", "bracket access", prop_str)
					}
					if c.opts.no_unchecked_indexed_access && c.opts.strict_null_checks {
						val_t, _ = ct.make_union2(&c.store, val_t, ct.TYPE_UNDEFINED)
					}
					return val_t
				}
			}
		}
	}

	// Fallback for non-primitive `object` (`v.toString()`, etc.) -> global `Object` interface.
	if !is_private_syntax && obj_t == ct.TYPE_NON_PRIMITIVE_OBJECT {
		_ensure_globals_cached(c)
		if c.global_object_sym != binder.SYMBOL_ID_NONE {
			obj_iface := get_declared_type_of_symbol(c, c.global_object_sym)
			if obj_iface != ct.TYPE_NONE && obj_iface != ct.TYPE_ERROR {
				if prop, ok := get_property_of_type(c, obj_iface, prop_atom); ok {
					pt := prop.type_id
					if (.Optional in prop.flags) && c.opts.strict_null_checks {
						pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
					}
					return pt
				}
			}
		}
	}

	// Fallback to string index signature.
	if !is_private_syntax {
		if val_t, has_idx := get_index_value_of_type(c, obj_t, ct.TYPE_STRING); has_idx {
			if c.opts.no_property_access_from_index_signature {
				emit_diag(c, file_id, span, diag.DIAG_T_PROPERTY_NOT_EXIST, "index_signature_dot_access", "bracket access", prop_str)
			}
			if c.opts.no_unchecked_indexed_access && c.opts.strict_null_checks {
				val_t, _ = ct.make_union2(&c.store, val_t, ct.TYPE_UNDEFINED)
			}
			return val_t
		}
	}

	emit_diag(
		c,
		file_id,
		span,
		diag.DIAG_T_PROPERTY_NOT_EXIST,
		"property_not_exist",
		type_string(c, obj_t),
		prop_str,
	)
	return ct.TYPE_ERROR
}

@(private = "file", require_results)
_resolve_deferred_property_base :: proc(c: ^Checker, obj_t: ct.Type_Id, depth: int = 0) -> ct.Type_Id {
	if depth >= 6 || obj_t == ct.TYPE_NONE {
		return ct.TYPE_NONE
	}
	#partial switch ct.store_kind(&c.store, obj_t) {
	case .Indexed_Access:
		if ia := ct.store_indexed_access(&c.store, obj_t); ia != nil {
			ia_obj := ia.object_type
			ia_idx := ia.index_type
			base_obj := get_base_constraint_type(c, ia_obj)
			if base_obj != ct.TYPE_NONE && base_obj != ia_obj {
				// First try indexing `base_obj` with the original `ia_idx` so mapped intersections
				// like `({ func: string } & { [K in A]: readonly Op[] })[A]` match `K in A` directly!
				if ct.store_kind(&c.store, base_obj) == .Intersection {
					if inter := ct.store_intersection(&c.store, base_obj); inter != nil && len(inter.types) > 0 {
						m_stack: [16]ct.Type_Id = ---
						m_copy, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
						defer if m_heap {
							delete(m_copy, c.heap_alloc)
						}
						r_stack: [16]ct.Type_Id = ---
						r_buf, r_heap := _stack_or_heap_alloc(ct.Type_Id, r_stack[:], len(m_copy), c.heap_alloc)
						defer if r_heap {
							delete(r_buf, c.heap_alloc)
						}
						r_len := 0
						for m in m_copy {
							ev := eval_indexed_access_type(c, m, ia_idx)
							if ev != ct.TYPE_NONE && ev != ct.TYPE_ERROR && ev != ct.TYPE_UNKNOWN &&
								ct.store_kind(&c.store, ev) != .Indexed_Access && r_len < len(r_buf) {
								r_buf[r_len] = ev
								r_len += 1
							}
						}
						if r_len == 1 {
							return r_buf[0]
						}
						if r_len > 1 {
							res, _ := ct.make_intersection(&c.store, r_buf[:r_len])
							return res
						}
					}
				}
				ev := eval_indexed_access_type(c, base_obj, ia_idx)
				if ev != ct.TYPE_NONE && ev != obj_t && ct.store_kind(&c.store, ev) != .Indexed_Access {
					return ev
				}
			}
		}
		if base_ia := get_indexed_access_base_constraint(c, obj_t); base_ia != ct.TYPE_NONE && base_ia != obj_t {
			return base_ia
		}
		base := get_base_constraint_type(c, obj_t)
		if base != ct.TYPE_NONE && base != obj_t {
			return base
		}
	case .Index:
		u, _ := ct.make_union(&c.store, []ct.Type_Id{ct.TYPE_STRING, ct.TYPE_NUMBER, ct.TYPE_ES_SYMBOL})
		return u
	case .Substitution:
		if sub := ct.store_substitution(&c.store, obj_t); sub != nil && !sub.is_no_infer {
			if sub.constraint != ct.TYPE_NONE && sub.constraint != ct.TYPE_UNKNOWN && sub.constraint != obj_t {
				return sub.constraint
			}
		}
	case .Conditional:
		ev := eval_conditional_type(c, obj_t)
		if ev != ct.TYPE_NONE && ev != obj_t {
			return ev
		}
		base := get_base_constraint_type(c, obj_t)
		if base != ct.TYPE_NONE && base != obj_t {
			return base
		}
	}
	return ct.TYPE_NONE
}

@(private = "file", require_results)
_is_empty_object_literal_type :: proc(c: ^Checker, id: ct.Type_Id) -> bool {
	h := ct.store_header(&c.store, id)
	if h == nil || h.kind != .Object || (.Object_Literal not_in h.object_flags) {
		return false
	}
	obj := ct.store_object(&c.store, id)
	if obj == nil {
		return false
	}
	return len(ct.object_props(&c.store, obj)) == 0 &&
		len(ct.object_call_sigs(&c.store, obj)) == 0 &&
		len(ct.object_construct_sigs(&c.store, obj)) == 0 &&
		len(ct.object_index_infos(&c.store, obj)) == 0
}

// Check if `idx_t` is provably excluded from a deferred mapped type `Omit<Obj, K>`
// (`{ [P in Exclude<keyof Obj, K>]: ... }`).
@(private = "file", require_results)
_is_key_excluded_from_mapped_type :: proc(c: ^Checker, obj_t, idx_t: ct.Type_Id) -> bool {
	if ct.store_kind(&c.store, obj_t) != .Mapped || idx_t == ct.TYPE_NEVER {
		return false
	}
	md := ct.store_mapped(&c.store, obj_t)
	if md == nil || md.name_type != ct.TYPE_NONE {
		return false
	}
	con := md.constraint_type
	if con == ct.TYPE_NONE || ct.store_kind(&c.store, con) != .Conditional {
		return false
	}
	cd := ct.store_conditional(&c.store, con)
	if cd == nil {
		return false
	}
	cd_copy := cd^
	true_t := get_conditional_true_type(c, con)
	false_t := get_conditional_false_type(c, con)
	if true_t != ct.TYPE_NEVER {
		return false
	}
	chk_t := instantiate_type(c, cd_copy.check_type, cd_copy.mapper) if cd_copy.mapper != ct.MAPPER_ID_NONE else cd_copy.check_type
	if false_t != chk_t {
		return false
	}
	ext_t := instantiate_type(c, cd_copy.extends_type, cd_copy.mapper) if cd_copy.mapper != ct.MAPPER_ID_NONE else cd_copy.extends_type
	if ext_t == ct.TYPE_NONE || ext_t == ct.TYPE_ANY || ext_t == ct.TYPE_UNKNOWN || ext_t == ct.TYPE_NEVER {
		return false
	}
	if is_type_assignable_to(c, idx_t, con) {
		return false
	}
	return is_type_assignable_to(c, idx_t, ext_t) || is_type_assignable_to(c, ext_t, idx_t)
}

@(private = "file", require_results)
_lookup_element_access :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	span: sp.Span,
	obj_t, idx_t: ct.Type_Id,
	idx_expr: ast.Expr = nil,
	access_node: syntax.Node_Id = syntax.NODE_ID_NONE,
) -> ct.Type_Id {
	res, _ := _lookup_element_access_inner(c, file_id, span, obj_t, idx_t, idx_expr, access_node, true)
	return res
}

@(private = "file", require_results)
_lookup_element_access_inner :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	span: sp.Span,
	obj_t, idx_t: ct.Type_Id,
	idx_expr: ast.Expr,
	access_node: syntax.Node_Id,
	report_errors: bool,
) -> (ct.Type_Id, bool) {
	if obj_t == ct.TYPE_ANY || obj_t == ct.TYPE_ERROR || obj_t == ct.TYPE_NEVER || obj_t == ct.TYPE_SILENT_NEVER {
		return obj_t, true
	}
	if idx_t == ct.TYPE_ERROR {
		return ct.TYPE_ERROR, true
	}
	// Indexing any type by `never` cleanly yields `never` without emitting `invalid_index_access`.
	if idx_t == ct.TYPE_NEVER || idx_t == ct.TYPE_SILENT_NEVER {
		return ct.TYPE_NEVER, true
	}

	// 0. Union object (`middleware[i]` where `middleware: A[] | B[]`, `([A] | [A, B])[1]`, or
	// `headers: Record<'Content-Type', Mime> | Record<string, string | string[]>`):
	// distribute element access across every union constituent. For non-negative integer literal
	// indexing over a union of tuples/arrays (`([A] | [A, B])[1]`), out-of-bounds tuple
	// constituents yield `undefined` cleanly as long as at least one constituent matches (`tsgo`).
	if ct.store_kind(&c.store, obj_t) == .Union {
		u := ct.store_union(&c.store, obj_t)
		if u != nil && len(u.types) > 0 {
			is_nonneg_int_idx := false
			if lit := ct.store_literal(&c.store, idx_t); lit != nil && lit.kind == .Number {
				iv := int(lit.num_val)
				if iv >= 0 && f64(iv) == lit.num_val {
					is_nonneg_int_idx = true
				}
			}
			u_stack: [16]ct.Type_Id = ---
			u_copy, u_heap := _stack_or_heap_copy(u.types, u_stack[:], c.heap_alloc)
			defer if u_heap {
				delete(u_copy, c.heap_alloc)
			}
			parts_stack: [16]ct.Type_Id = ---
			parts, parts_heap := _stack_or_heap_alloc(ct.Type_Id, parts_stack[:], len(u_copy), c.heap_alloc)
			defer if parts_heap {
				delete(parts, c.heap_alloc)
			}
			all_ok := true
			any_matched := false
			for m, i in u_copy {
				part, ok := _lookup_element_access_inner(c, file_id, span, m, idx_t, idx_expr, access_node, false)
				if ok {
					parts[i] = part
					any_matched = true
				} else if is_nonneg_int_idx && ct.store_kind(&c.store, m) == .Tuple {
					parts[i] = ct.TYPE_UNDEFINED if c.opts.strict_null_checks else ct.TYPE_NEVER
				} else if _is_empty_object_literal_type(c, m) {
					parts[i] = ct.TYPE_UNDEFINED if c.opts.strict_null_checks else ct.TYPE_NEVER
				} else {
					all_ok = false
					break
				}
			}
			if all_ok && any_matched {
				res, _ := ct.make_union(&c.store, parts)
				return res, true
			}
			if !c.opts.no_implicit_any && _is_valid_index_key_type(c, idx_t) {
				return ct.TYPE_ANY, true
			}
			if report_errors {
				emit_diag(c, file_id, span, diag.DIAG_T_INVALID_INDEX, "invalid_index_access", type_string(c, obj_t), type_string(c, idx_t))
			}
			return ct.TYPE_ERROR, false
		}
	}

	// 1. Literal string/number index -> exact property or tuple element lookup!
	if lit_ptr := ct.store_literal(&c.store, idx_t); lit_ptr != nil {
		lit := lit_ptr^
		if lit.kind == .Number && ct.store_kind(&c.store, obj_t) == .Tuple {
			tup := ct.store_tuple(&c.store, obj_t)
			idx := int(lit.num_val)
			if tup != nil && idx >= 0 && f64(idx) == lit.num_val {
				if el, _, ok := _tuple_elem_type_at_index(c, tup, idx); ok {
					return el, true
				}
				if report_errors {
					emit_diag(c, file_id, span, diag.DIAG_T_INVALID_INDEX, "tuple_index_out_of_bounds", type_string(c, obj_t), lit.raw_text)
				}
				return ct.TYPE_UNDEFINED, false
			}
		}
		prop_atom := lit.str_atom if lit.kind == .String else intern_str(c, lit.raw_text)
		if prop, ok := get_property_of_type(c, obj_t, prop_atom); ok {
			if report_errors {
				_check_member_accessibility(c, file_id, span, obj_t, prop, lit.raw_text, access_node)
			}
			pt := prop.type_id
			if (.Optional in prop.flags) && c.opts.strict_null_checks {
				pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
			}
			return pt, true
		}
	}

	// 1b. Unique symbol index (`obj[TAG]` where `const TAG: unique symbol = Symbol()`).
	if ct.store_kind(&c.store, idx_t) == .Unique_Symbol {
		sym_atom := _unique_symbol_prop_atom(c, file_id, idx_t, idx_expr)
		if sym_atom != str.ATOM_NONE {
			if prop, ok := get_property_of_type(c, obj_t, sym_atom); ok {
				if report_errors {
					_check_member_accessibility(c, file_id, span, obj_t, prop, atom_str(c, sym_atom), access_node)
				}
				pt := prop.type_id
				if (.Optional in prop.flags) && c.opts.strict_null_checks {
					pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
				}
				return pt, true
			}
		}
	}

	// 2. Tuple indexed by `number` or `any`.
	if ct.store_kind(&c.store, obj_t) == .Tuple &&
		(idx_t == ct.TYPE_ANY || (ct.store_flags(&c.store, idx_t) & ct.TYPE_FLAGS_NUMBER_LIKE) != {}) {
		el := _tuple_element_union(c, obj_t)
		if c.opts.no_unchecked_indexed_access && c.opts.strict_null_checks {
			el, _ = ct.make_union2(&c.store, el, ct.TYPE_UNDEFINED)
		}
		return el, true
	}

	// 3. Array / ReadonlyArray indexed by `number` or `any`.
	if arr_el, _, is_arr := get_array_element_type(c, obj_t); is_arr &&
		(idx_t == ct.TYPE_ANY || (ct.store_flags(&c.store, idx_t) & ct.TYPE_FLAGS_NUMBER_LIKE) != {}) {
		res := arr_el
		if c.opts.no_unchecked_indexed_access && c.opts.strict_null_checks {
			res, _ = ct.make_union2(&c.store, res, ct.TYPE_UNDEFINED)
		}
		return res, true
	}

	// 4. Union of literal keys (`obj[k]` where `k: "a" | "b"`).
	if ct.store_kind(&c.store, idx_t) == .Union {
		u := ct.store_union(&c.store, idx_t)
		if u != nil && len(u.types) > 0 {
			u_stack: [16]ct.Type_Id = ---
			u_copy, u_heap := _stack_or_heap_copy(u.types, u_stack[:], c.heap_alloc)
			defer if u_heap {
				delete(u_copy, c.heap_alloc)
			}
			parts_stack: [16]ct.Type_Id = ---
			parts, parts_heap := _stack_or_heap_alloc(ct.Type_Id, parts_stack[:], len(u_copy), c.heap_alloc)
			defer if parts_heap {
				delete(parts, c.heap_alloc)
			}
			all_ok := true
			for m, i in u_copy {
				part, ok := _lookup_element_access_inner(c, file_id, span, obj_t, m, nil, access_node, false)
				if !ok {
					all_ok = false
					break
				}
				parts[i] = part
			}
			if all_ok {
				res, _ := ct.make_union(&c.store, parts)
				return res, true
			}
			if !c.opts.no_implicit_any && _is_valid_index_key_type(c, idx_t) {
				return ct.TYPE_ANY, true
			}
			if report_errors {
				emit_diag(c, file_id, span, diag.DIAG_T_INVALID_INDEX, "invalid_index_access", type_string(c, obj_t), type_string(c, idx_t))
			}
			return ct.TYPE_ERROR, false
		}
	}

	// 5. Index signature lookup (`[k: string]: V`, `[i: number]: V`).
	// When `obj_t` is an uninstantiated generic Type_Parameter (e.g. `keys: T` where
	// `T extends readonly string[]`), preserve the generic indexed access `T[0]` instead
	// of collapsing early to `string` so it remains assignable to `T[number]`!
	if val_t, has_idx := get_index_value_of_type(c, obj_t, idx_t); has_idx {
		res := val_t
		if ct.store_kind(&c.store, obj_t) == .Type_Parameter {
			reg_idx := ct.get_regular_type(&c.store, idx_t)
			res = get_indexed_access_type(c, obj_t, reg_idx)
		}
		if c.opts.no_unchecked_indexed_access && c.opts.strict_null_checks {
			res, _ = ct.make_union2(&c.store, res, ct.TYPE_UNDEFINED)
		}
		return res, true
	}

	// 5a. Constrained Type_Parameter / Substitution indexed by `number` or key valid on its base
	// constraint (e.g. `T extends [ZodTypeAny, ...] | []` indexed by `number` -> `T[number]`!).
	if obj_k := ct.store_kind(&c.store, obj_t); obj_k == .Type_Parameter || obj_k == .Substitution {
		if base := get_base_constraint_type(c, obj_t); base != ct.TYPE_NONE && base != obj_t && base != ct.TYPE_UNKNOWN {
			if _, ok := _lookup_element_access_inner(c, file_id, span, base, idx_t, idx_expr, access_node, false); ok {
				reg_idx := ct.get_regular_type(&c.store, idx_t)
				res := get_indexed_access_type(c, obj_t, reg_idx)
				if c.opts.no_unchecked_indexed_access && c.opts.strict_null_checks {
					res, _ = ct.make_union2(&c.store, res, ct.TYPE_UNDEFINED)
				}
				return res, true
			}
		}
	}

	// 5b. Branded primitive intersection key (`obj[k]` where `k: number & { __brand: true }`
	// or `k: "lazy" & { __brand: "lazy" }` or `k: symbol & { __brand: true }`): unwrap to the
	// primitive/literal/unique-symbol key constituent and retry lookup cleanly.
	// Do NOT unwrap instantiable key intersections like `Extract<keyof T, string>` (`keyof T & string`)!
	if ct.store_kind(&c.store, idx_t) == .Intersection && !_intersection_has_instantiable_key(c, idx_t) {
		if key_prim := _unwrap_branded_index_key(c, idx_t); key_prim != ct.TYPE_NONE && key_prim != idx_t {
			return _lookup_element_access_inner(c, file_id, span, obj_t, key_prim, idx_expr, access_node, report_errors)
		}
	}

	// 6. Generic `obj[k]` where `k: keyof T`, `keyof T & string`, or type param constrained to `keyof T`.
	if (ct.store_flags(&c.store, idx_t) & ct.TYPE_FLAGS_INSTANTIABLE) != {} ||
		(ct.store_kind(&c.store, idx_t) == .Intersection && _intersection_has_instantiable_key(c, idx_t)) {
		if _is_key_excluded_from_mapped_type(c, obj_t, idx_t) {
			if !c.opts.no_implicit_any && _is_valid_index_key_type(c, idx_t) {
				return ct.TYPE_ANY, true
			}
			if report_errors {
				emit_diag(c, file_id, span, diag.DIAG_T_INVALID_INDEX, "invalid_index_access", type_string(c, obj_t), type_string(c, idx_t))
			}
			return ct.TYPE_ERROR, false
		}
		ia_res := get_indexed_access_type(c, obj_t, idx_t)
		if ct.store_kind(&c.store, ia_res) == .Indexed_Access {
			if !_check_indexed_access_index_type(c, ia_res) {
				if report_errors {
					emit_diag(c, file_id, span, diag.DIAG_T_INVALID_INDEX, "invalid_index_access", type_string(c, obj_t), type_string(c, idx_t))
				}
				return ct.TYPE_ERROR, false
			}
		}
		return ia_res, true
	}

	// 6b. Fresh object literal indexed by `string` or `number` (`({ _: '/', '-': '+' })[m]`):
	// matches `tsgo` (`checker.go:27255-27266`) — yields union of property values `| undefined`!
	if obj_h := ct.store_header(&c.store, obj_t); obj_h != nil && obj_h.kind == .Object &&
		(.Fresh_Literal in obj_h.object_flags) && (.Object_Literal in obj_h.object_flags) {
		idx_f := ct.store_flags(&c.store, idx_t)
		if (idx_f & (ct.TYPE_FLAGS_STRING_LIKE | ct.TYPE_FLAGS_NUMBER_LIKE)) != {} {
			if obj := ct.store_object(&c.store, obj_t); obj != nil {
				props := ct.object_props(&c.store, obj)
				if len(props) > 0 {
					vals_stack: [16]ct.Type_Id = ---
					needed := len(props) + 1
					vals, v_heap := _stack_or_heap_alloc(ct.Type_Id, vals_stack[:], needed, c.heap_alloc)
					if len(vals) != needed {
						if v_heap {
							delete(vals, c.heap_alloc)
						}
						c.oom = true
						return ct.TYPE_ERROR, false
					}
					defer if v_heap {
						delete(vals, c.heap_alloc)
					}
					vn := 0
					for p in props {
						if (idx_f & ct.TYPE_FLAGS_NUMBER_LIKE) != {} && !_is_numeric_prop_name(atom_str(c, p.name)) {
							continue
						}
						vals[vn] = ct.get_regular_type(&c.store, p.type_id)
						vn += 1
					}
					if vn > 0 {
						if c.opts.strict_null_checks {
							vals[vn] = ct.TYPE_UNDEFINED
							vn += 1
						}
						res, _ := ct.make_union(&c.store, vals[:vn])
						return res, true
					}
				}
			}
		}
	}

	// RC2: TS7053 (element implicitly has 'any' type for a valid string|number|symbol index key)
	// is ONLY emitted when `noImplicitAny` is enabled. Non-indexable key types (TS2538, e.g.
	// `boolean`, `object`, `{}`) always error regardless of `noImplicitAny`.
	if !c.opts.no_implicit_any && _is_valid_index_key_type(c, idx_t) {
		return ct.TYPE_ANY, true
	}

	if report_errors {
		emit_diag(c, file_id, span, diag.DIAG_T_INVALID_INDEX, "invalid_index_access", type_string(c, obj_t), type_string(c, idx_t))
	}
	return ct.TYPE_ERROR, false
}

@(private = "file", require_results)
_is_const_enum_object_type :: proc(c: ^Checker, t: ct.Type_Id) -> bool {
	h := ct.store_header(&c.store, t)
	if h == nil || h.kind != .Object || h.symbol == binder.SYMBOL_ID_NONE {
		return false
	}
	sym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, h.symbol))
	return sym != nil && (.Const_Enum in sym.flags)
}

@(private = "file", require_results)
_is_string_literal_like_expr :: proc(e: ast.Expr) -> bool {
	if e == nil {
		return false
	}
	inner := ast.expr_without_parens(e)
	#partial switch n in inner {
	case ^ast.String_Literal:
		return n != nil
	case ^ast.Template_Literal:
		return n != nil && len(n.expressions) == 0
	}
	return false
}

@(private = "file", require_results)
_is_applicable_number_index :: proc(c: ^Checker, t: ct.Type_Id) -> bool {
	if is_type_assignable_to(c, t, ct.TYPE_NUMBER) {
		return true
	}
	if ct.store_kind(&c.store, t) == .Template_Literal {
		if tl := ct.store_template_literal(&c.store, t); tl != nil && len(tl.types) == 1 && len(tl.texts) == 2 &&
			tl.texts[0] == "" && tl.texts[1] == "" && tl.types[0] == ct.TYPE_NUMBER {
			return true
		}
	}
	if lit := ct.store_literal(&c.store, t); lit != nil && lit.kind == .String {
		return _is_numeric_prop_name(atom_str(c, lit.str_atom))
	}
	return false
}

// Mirrors `tsgo` `checkIndexedAccessIndexType` (`checker.go:8310-8345`):
// validate that a deferred `obj_t[idx_t]` has `idx_t` assignable to `keyof obj_t`
// (or applicable to an explicit numeric index signature).
@(private = "file", require_results)
_check_indexed_access_index_type :: proc(c: ^Checker, ia_type: ct.Type_Id) -> bool {
	ia := ct.store_indexed_access(&c.store, ia_type)
	if ia == nil {
		return true
	}
	obj_t := ia.object_type
	idx_t := ia.index_type

	obj_keyof := ct.TYPE_NONE
	if ct.store_kind(&c.store, obj_t) == .Mapped {
		if md := ct.store_mapped(&c.store, obj_t); md != nil && md.name_type != ct.TYPE_NONE {
			data := md^
			con := data.constraint_type
			if con != ct.TYPE_NONE {
				key_m: ct.Mapper_Id
				if data.mapper != ct.MAPPER_ID_NONE {
					key_m, _ = ct.make_shadow_simple_mapper(&c.store, data.type_param, con)
					key_m, _ = ct.merge_mappers(&c.store, key_m, data.mapper)
				} else {
					key_m, _ = ct.make_simple_mapper(&c.store, data.type_param, con)
				}
				obj_keyof = instantiate_type(c, data.name_type, key_m)
			}
		}
	}
	if obj_keyof == ct.TYPE_NONE {
		obj_keyof = eval_keyof_type(c, obj_t)
	}

	num_idx_checked := false
	has_explicit_num_idx := false

	if ct.store_kind(&c.store, idx_t) == .Union {
		if u := ct.store_union(&c.store, idx_t); u != nil && len(u.types) > 0 {
			m_stack: [16]ct.Type_Id = ---
			members, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
			defer if m_heap {
				delete(members, c.heap_alloc)
			}
			if len(members) != len(u.types) {
				return true
			}
			for m in members {
				if !is_type_assignable_to(c, m, obj_keyof) {
					if !num_idx_checked {
						_, has_explicit_num_idx = get_index_value_of_type(c, obj_t, ct.TYPE_NUMBER, allow_string_fallback = false)
						num_idx_checked = true
					}
					if !(has_explicit_num_idx && _is_applicable_number_index(c, m)) {
						return false
					}
				}
			}
			return true
		}
	}
	if is_type_assignable_to(c, idx_t, obj_keyof) {
		return true
	}
	_, has_explicit_num_idx = get_index_value_of_type(c, obj_t, ct.TYPE_NUMBER, allow_string_fallback = false)
	return has_explicit_num_idx && _is_applicable_number_index(c, idx_t)
}

@(private = "file", require_results)
_intersection_has_instantiable_key :: proc(c: ^Checker, id: ct.Type_Id) -> bool {
	if inter := ct.store_intersection(&c.store, id); inter != nil {
		for m in inter.types {
			if (ct.store_flags(&c.store, m) & ct.TYPE_FLAGS_INSTANTIABLE) != {} {
				return true
			}
		}
	}
	return false
}

@(private = "file")
_check_member_accessibility :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	span: sp.Span,
	obj_t: ct.Type_Id,
	prop: ct.Prop_Info,
	prop_str: string,
	access_node: syntax.Node_Id = syntax.NODE_ID_NONE,
) {
	if (.Private not_in prop.flags) && (.Protected not_in prop.flags) {
		return
	}
	decl_class := binder.SYMBOL_ID_NONE
	if prop.symbol != binder.SYMBOL_ID_NONE {
		if ps := binder.get_symbol(c.pb, prop.symbol); ps != nil {
			decl_class = binder.get_canonical_symbol(c.pb, ps.parent)
		}
	}
	if decl_class == binder.SYMBOL_ID_NONE {
		if h := ct.store_header(&c.store, obj_t); h != nil && h.symbol != binder.SYMBOL_ID_NONE {
			decl_class = binder.get_canonical_symbol(c.pb, h.symbol)
		}
	}
	if decl_class == binder.SYMBOL_ID_NONE {
		return
	}

	if .Private in prop.flags {
		// ES `#private` identifiers are lexically scoped to the innermost enclosing class declaring `#name` (TS18014).
		if len(prop_str) > 1 && prop_str[0] == '#' && access_node != syntax.NODE_ID_NONE {
			lex_cls := _innermost_enclosing_class_declaring_private(c, file_id, access_node, prop_str[1:])
			if lex_cls != binder.SYMBOL_ID_NONE {
				if lex_cls == decl_class {
					return
				}
				emit_diag(c, file_id, span, diag.DIAG_T_ACCESSIBILITY, "private_member_access", "accessible member", prop_str)
				return
			}
		}
		if access_node != syntax.NODE_ID_NONE {
			if _node_has_enclosing_class(c, file_id, access_node, decl_class, false) {
				return
			}
		} else if c.cur_class_sym != binder.SYMBOL_ID_NONE && binder.get_canonical_symbol(c.pb, c.cur_class_sym) == decl_class {
			return
		}
		emit_diag(c, file_id, span, diag.DIAG_T_ACCESSIBILITY, "private_member_access", "accessible member", prop_str)
		return
	}
	if .Protected in prop.flags {
		if access_node != syntax.NODE_ID_NONE {
			if _node_has_enclosing_class(c, file_id, access_node, decl_class, true) {
				return
			}
		} else if c.cur_class_sym != binder.SYMBOL_ID_NONE && _is_class_derived_from(c, c.cur_class_sym, decl_class) {
			return
		}
		emit_diag(c, file_id, span, diag.DIAG_T_ACCESSIBILITY, "protected_member_access", "accessible member", prop_str)
	}
}

@(private = "file", require_results)
_expr_is_optional_chain :: proc "contextless" (expr: ast.Expr) -> bool {
	#partial switch e in expr {
	case ^ast.Static_Member_Expr:
		return e != nil && (e.optional || _expr_is_optional_chain(e.object))
	case ^ast.Computed_Member_Expr:
		return e != nil && (e.optional || _expr_is_optional_chain(e.object))
	case ^ast.Private_Field_Expr:
		return e != nil && (e.optional || _expr_is_optional_chain(e.object))
	case ^ast.Call_Expr:
		return e != nil && (e.optional || _expr_is_optional_chain(e.callee))
	case ^ast.Chain_Expr:
		return true
	}
	return false
}

// =============================================================================
// Call & New Expressions (Overloads, Generic Inference, Contextual Arguments)
// =============================================================================

@(private = "file", require_results)
_try_check_iife_call :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Call_Expr,
	contextual: ct.Type_Id,
) -> (ct.Type_Id, bool) {
	if e == nil || e.optional || e.type_arguments != nil {
		return ct.TYPE_NONE, false
	}
	callee := ast.expr_without_parens(e.callee)
	if callee == nil {
		return ct.TYPE_NONE, false
	}

	decl_node: syntax.Node_Id
	tparams: ^ast.Ts_Type_Parameter_Declaration
	this_param: ^ast.Ts_This_Parameter
	formal_params: ^ast.Formal_Parameters
	return_type: ast.Ts_Type
	body_block: ^ast.Function_Body
	body_expr: ast.Expr
	is_async := false
	is_gen := false
	is_arrow := false

	#partial switch fn in callee {
	case ^ast.Arrow_Function_Expr:
		if fn == nil || fn.type_parameters != nil || fn.params == nil {
			return ct.TYPE_NONE, false
		}
		decl_node = fn.id
		tparams = fn.type_parameters
		formal_params = fn.params
		return_type = fn.return_type
		switch b in fn.body {
		case ^ast.Function_Body:
			body_block = b
		case ast.Expr:
			body_expr = b
		}
		is_async = .Async in fn.flags
		is_arrow = true
	case ^ast.Function_Node:
		if fn == nil || fn.type_parameters != nil || fn.params == nil {
			return ct.TYPE_NONE, false
		}
		decl_node = fn.id
		tparams = fn.type_parameters
		this_param = fn.this_param
		formal_params = fn.params
		return_type = fn.return_type
		body_block = fn.body
		is_async = .Async in fn.flags
		is_gen = .Generator in fn.flags
	case:
		return ct.TYPE_NONE, false
	}

	if (contextual == ct.TYPE_NONE || return_type != nil) && _all_formal_params_annotated(formal_params) {
		return ct.TYPE_NONE, false
	}
	for arg in e.arguments {
		if _, is_spread := arg.(^ast.Spread_Element); is_spread {
			return ct.TYPE_NONE, false
		}
	}

	n_args := len(e.arguments)
	arg_stack: [8]ct.Type_Id = ---
	arg_types, arg_heap := _stack_or_heap_alloc(ct.Type_Id, arg_stack[:], n_args, c.heap_alloc)
	defer if arg_heap {
		delete(arg_types, c.heap_alloc)
	}
	ctx_param_stack: [8]ct.Param_Info = ---
	ctx_params, ctx_heap := _stack_or_heap_alloc(ct.Param_Info, ctx_param_stack[:], n_args, c.heap_alloc)
	defer if ctx_heap {
		delete(ctx_params, c.heap_alloc)
	}

	for arg, i in e.arguments {
		arg_expr, is_expr := ast.argument_as_expr(arg)
		if !is_expr || arg_expr == nil {
			arg_types[i] = ct.TYPE_ANY
			ctx_params[i] = ct.Param_Info{type_id = ct.TYPE_ANY}
			continue
		}
		ann_t := ct.TYPE_NONE
		if i < len(formal_params.items) && formal_params.items[i].type_annotation != nil {
			ann_t = get_type_from_type_annotation(c, file_id, formal_params.items[i].type_annotation)
		}
		at := check_expr(c, file_id, arg_expr, ann_t)
		arg_types[i] = at
		ctx_pt := ann_t if ann_t != ct.TYPE_NONE else widen_fresh_type(c, at)
		ctx_params[i] = ct.Param_Info{type_id = ctx_pt}
	}

	ctx_sig_id, _ := ct.store_add_signature(&c.store, ct.Signature{
		params      = ctx_params,
		return_type = contextual,
	})

	sig_id := _build_and_check_fn_like(
		c,
		file_id,
		decl_node,
		tparams,
		this_param,
		formal_params,
		return_type,
		body_block,
		body_expr,
		is_async,
		is_gen,
		false,
		is_arrow,
		ctx_sig_id,
	)

	obj_id, _ := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	sigs := [1]ct.Sig_Id{sig_id}
	_ = ct.object_freeze_members(&c.store, obj_id, nil, sigs[:])
	if c.flow_state.eval_depth == 0 {
		cur := e.callee
		for cur != nil {
			_cache_node_type(c, file_id, ast.expr_id(cur), obj_id)
			if pe, is_pe := cur.(^ast.Paren_Expr); is_pe && pe != nil {
				cur = pe.expression
			} else {
				break
			}
		}
	}

	sig_ptr := ct.store_signature(&c.store, sig_id)
	if sig_ptr == nil {
		return ct.TYPE_ERROR, true
	}
	sig := sig_ptr^
	// Per TS `isOptionalParameter`, untyped trailing parameters in an IIFE (index >= n_args)
	// without an explicit type annotation or `?` are treated as optional.
	eff_min_args: u32 = 0
	if formal_params != nil {
		for &p, i in formal_params.items {
			is_opt := (.Optional in p.flags) || (p.initializer != nil) || (p.type_annotation == nil && i >= n_args)
			if !is_opt {
				eff_min_args = u32(i + 1)
			}
		}
	}
	if u32(n_args) < eff_min_args {
		emit_diag(c, file_id, e.span, diag.DIAG_T_ARG_COUNT_MISMATCH, "arg_count_mismatch")
	} else if !sig.has_rest && n_args > len(sig.params) {
		excess_span := ast.argument_span(e.arguments[len(sig.params)]) if len(sig.params) < len(e.arguments) else e.span
		emit_diag(c, file_id, excess_span, diag.DIAG_T_ARG_COUNT_MISMATCH, "arg_count_mismatch")
	}
	for arg, i in e.arguments {
		if arg_expr, is_expr := ast.argument_as_expr(arg); is_expr && arg_expr != nil {
			if pt, ok := _sig_param_type_at(c, &sig, i); ok {
				_ = check_type_assignable_to(c, arg_types[i], pt, file_id, ast.expr_span(arg_expr), diag.DIAG_T_ARG_NOT_ASSIGNABLE)
			}
		}
	}
	return sig.return_type, true
}

@(private = "file", require_results)
_check_call_expr :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Call_Expr,
	in_chain: bool,
	chain_short: ^bool = nil,
	contextual: ct.Type_Id = ct.TYPE_NONE,
) -> ct.Type_Id {
	// `as const` / `<const T>` never propagates into nested call expressions (`tsgo` `isConstContext`).
	save_const := c.in_const_context
	c.in_const_context = false
	defer c.in_const_context = save_const

	// Special case: `super(...)` call inside a derived class constructor.
	if _, is_super := e.callee.(^ast.Super_Expr); is_super {
		return _check_super_call(c, file_id, e)
	}

	// Special case: Astro lowered component invocation `__mimir_astro_comp(Comp, { ... }, hasChildren?)`.
	if ident, is_ident := e.callee.(^ast.Ident_Ref); is_ident && ident != nil &&
		ident.name == "__mimir_astro_comp" && (len(e.arguments) == 2 || len(e.arguments) == 3) &&
		_is_ambient_astro_comp_call(c, file_id, ident) {
		return _check_astro_component_call(c, file_id, e)
	}

	// Special case: IIFE with unannotated parameters (`((x, y) => x + y)(1, 2)`).
	if !e.optional && e.type_arguments == nil {
		if iife_ret, handled := _try_check_iife_call(c, file_id, e, contextual); handled {
			return iife_ret
		}
	}

	callee_t := ct.TYPE_NONE
	have_callee := false
	// Special case: `fn.call(...)`, `fn.apply(...)`, `fn.bind(...)` on callable functions
	// (implements `strictBindCallApply` typing & avoids spurious `this: Function` mismatch!).
	// Evaluates `mem.object` ONCE and reuses the resolved member type on fallback to avoid
	// duplicate diagnostics and O(2^N) re-evaluation on chained `.bind()`/`.call()`/`.apply()`.
	if mem, is_mem := ast.expr_without_parens(e.callee).(^ast.Static_Member_Expr); is_mem && mem != nil &&
		(mem.property.name == "call" || mem.property.name == "apply" || mem.property.name == "bind") {
		_, is_direct_mem := e.callee.(^ast.Static_Member_Expr)
		mem_in_chain := in_chain && is_direct_mem
		mem_chain_short := chain_short if is_direct_mem else nil
		bca_ret, fallback_callee, handled := _try_check_fn_bind_call_apply(c, file_id, e, mem, mem_in_chain, mem_chain_short)
		if handled {
			return bca_ret
		}
		callee_t = fallback_callee
		have_callee = true
		if c.flow_state.eval_depth == 0 {
			cur := e.callee
			for cur != nil {
				_cache_node_type(c, file_id, ast.expr_id(cur), callee_t)
				if pe, is_pe := cur.(^ast.Paren_Expr); is_pe && pe != nil {
					cur = pe.expression
				} else {
					break
				}
			}
		}
	}

	if !have_callee {
		callee_t = _check_chain_child(c, file_id, e.callee, chain_short) if in_chain else check_expr(c, file_id, e.callee)
	}
	is_opt := e.optional || (in_chain && chain_short == nil && _expr_is_optional_chain(e.callee))
	effective_callee, became_opt := _unwrap_nullish_for_access(c, file_id, ast.expr_span(e.callee), callee_t, is_opt)
	if became_opt && chain_short != nil {
		chain_short^ = true
	}

	if effective_callee == ct.TYPE_ANY || effective_callee == ct.TYPE_ERROR {
		if effective_callee == ct.TYPE_ANY && e.type_arguments != nil && len(e.type_arguments.params) > 0 {
			emit_diag(c, file_id, e.type_arguments.span, diag.DIAG_T_TYPE_ARG_COUNT, "untyped_call_type_args", "0 type arguments", "type arguments on untyped call")
		}
		for arg in e.arguments {
			_check_argument_expr(c, file_id, arg, ct.TYPE_NONE)
		}
		return effective_callee
	}

	sig_buf: _Sig_Buf
	_collect_signatures_buf(c, effective_callee, false, &sig_buf)
	defer _sig_buf_destroy(&sig_buf)
	sigs := _sig_buf_slice(&sig_buf)
	if len(sigs) == 0 {
		// TS 1.0 spec 4.12: `Function` (and subtypes/intersections like `PGlite & Function`)
		// is untyped-callable (`(...args: any[]) => any`) when it has no call/construct signatures.
		if _is_untyped_function_type(c, effective_callee) {
			ctor_buf: _Sig_Buf
			_collect_signatures_buf(c, effective_callee, true, &ctor_buf)
			has_ctors := len(_sig_buf_slice(&ctor_buf)) > 0
			_sig_buf_destroy(&ctor_buf)
			if !has_ctors {
				if e.type_arguments != nil && len(e.type_arguments.params) > 0 {
					emit_diag(c, file_id, e.type_arguments.span, diag.DIAG_T_TYPE_ARG_COUNT, "untyped_call_type_args", "0 type arguments", "type arguments on untyped call")
				}
				for arg in e.arguments {
					_check_argument_expr(c, file_id, arg, ct.TYPE_NONE)
				}
				ret_t := ct.TYPE_ANY
				if became_opt && chain_short == nil && c.opts.strict_null_checks {
					ret_t, _ = ct.make_union2(&c.store, ret_t, ct.TYPE_UNDEFINED)
				}
				return ret_t
			}
		}
		for arg in e.arguments {
			_check_argument_expr(c, file_id, arg, ct.TYPE_NONE)
		}
		emit_diag(c, file_id, e.span, diag.DIAG_T_NOT_CALLABLE, "not_callable", "callable", type_string(c, effective_callee))
		return ct.TYPE_ERROR
	}

	// Verify explicit `this: Foo` parameter compatibility against call receiver (or `void` for unbound calls)
	// and extract `receiver_t` for generic `this: A` type-argument inference (e.g. `Array.prototype.flat`).
	receiver_t, this_ok := _check_call_this_context(c, file_id, e, sigs)

	// TS2775: Assertion function calls require every name in the call target to have an explicit type annotation.
	_check_assertion_call_explicit_type(c, file_id, e, sigs)

	ret_t := _resolve_call_against_signatures(c, file_id, e.span, sigs, e.type_arguments, e.arguments, false, receiver_t, this_ok)
	if ret_t == ct.TYPE_ES_SYMBOL && _is_symbol_constructor_call(e) {
		ret_t = _maybe_synthesize_unique_symbol_call(c, file_id, e)
	}
	if became_opt && chain_short == nil && c.opts.strict_null_checks {
		ret_t, _ = ct.make_union2(&c.store, ret_t, ct.TYPE_UNDEFINED)
	}
	return ret_t
}

@(private = "file", require_results)
_check_super_call :: proc(c: ^Checker, file_id: binder.File_Id, e: ^ast.Call_Expr) -> ct.Type_Id {
	if c.cur_class_sym == binder.SYMBOL_ID_NONE {
		emit_diag(c, file_id, e.span, diag.DIAG_S_INVALID_SUPER, "super_only_in_derived_class", "derived class constructor", "super()")
		for arg in e.arguments {
			_check_argument_expr(c, file_id, arg, ct.TYPE_NONE)
		}
		return ct.TYPE_VOID
	}
	cls := _class_node_for_symbol(c, c.cur_class_sym)
	if cls != nil && cls.super_class == nil {
		emit_diag(c, file_id, e.span, diag.DIAG_S_INVALID_SUPER, "super_only_in_derived_class", "derived class constructor", "super()")
		for arg in e.arguments {
			_check_argument_expr(c, file_id, arg, ct.TYPE_NONE)
		}
		return ct.TYPE_VOID
	}
	if cls != nil && cls.super_class != nil {
		if _, is_null_super := ast.expr_without_parens(cls.super_class).(^ast.Null_Literal); is_null_super {
			emit_diag(c, file_id, e.span, diag.DIAG_S_INVALID_SUPER, "super_call_extends_null", "non-null base class", "super()")
			for arg in e.arguments {
				_check_argument_expr(c, file_id, arg, ct.TYPE_NONE)
			}
			return ct.TYPE_VOID
		}
	}
	if c.in_constructor_of_class == binder.SYMBOL_ID_NONE {
		emit_diag(c, file_id, e.span, diag.DIAG_S_INVALID_SUPER, "super_call_outside_constructor", "derived class constructor", "super()")
		for arg in e.arguments {
			_check_argument_expr(c, file_id, arg, ct.TYPE_NONE)
		}
		return ct.TYPE_VOID
	}
	inst := get_declared_type_of_symbol(c, c.cur_class_sym)
	ensure_object_members_resolved(c, inst)
	obj := ct.store_object(&c.store, inst)
	bases := ct.object_base_types(&c.store, obj)
	base_targs: []ct.Type_Id = nil
	if len(bases) > 0 {
		if base_obj := ct.store_object(&c.store, bases[0]); base_obj != nil {
			base_targs = ct.object_type_args(&c.store, base_obj)
		}
	}

	// Prefer the actual `cls.super_class` expression type for construct signatures so mixin
	// classes (`class Mixed extends baseClass` where `baseClass: TBase extends Constructor<ApiItem>`)
	// use the mixin constructor signature (`new (...args: any[]) => ...`) instead of `typeof ApiItem`!
	sig_buf: _Sig_Buf
	defer _sig_buf_destroy(&sig_buf)
	if cls != nil && cls.super_class != nil {
		super_ctor_t := _get_cached_node_type(c, file_id, ast.expr_id(cls.super_class))
		if super_ctor_t == ct.TYPE_NONE {
			super_ctor_t = check_expr(c, file_id, cls.super_class)
		}
		if super_ctor_t != ct.TYPE_NONE && super_ctor_t != ct.TYPE_ANY && super_ctor_t != ct.TYPE_ERROR {
			_collect_signatures_buf(c, super_ctor_t, true, &sig_buf)
		}
	}
	if len(_sig_buf_slice(&sig_buf)) == 0 && len(bases) > 0 {
		base_h := ct.store_header(&c.store, bases[0])
		if base_h != nil && base_h.symbol != binder.SYMBOL_ID_NONE {
			base_ctor := get_type_of_symbol(c, base_h.symbol)
			_collect_signatures_buf(c, base_ctor, true, &sig_buf)
		}
	}
	sigs := _sig_buf_slice(&sig_buf)
	if len(sigs) > 0 {
		// RC18: Instantiate base class construct signatures with heritage type arguments
		// (`class D extends B<number, string>`) so `super(...)` preserves contextual typing!
		if len(base_targs) > 0 {
			inst_stack: [8]ct.Sig_Id = ---
			inst_sigs, inst_heap := _stack_or_heap_alloc(ct.Sig_Id, inst_stack[:], len(sigs), c.heap_alloc)
			defer if inst_heap {
				delete(inst_sigs, c.heap_alloc)
			}
			for sid, si in sigs {
				cur_sid := sid
				if sig := ct.store_signature(&c.store, sid); sig != nil && len(sig.type_params) > 0 {
					n_bind := min(len(sig.type_params), len(base_targs))
					mapper, m_err := ct.make_array_mapper(&c.store, sig.type_params[:n_bind], base_targs[:n_bind])
					if m_err == nil {
						cur_sid = instantiate_signature(c, sid, mapper, true)
					}
				}
				inst_sigs[si] = cur_sid
			}
			_ = _resolve_call_against_signatures(c, file_id, e.span, inst_sigs, e.type_arguments, e.arguments, true)
			return ct.TYPE_VOID
		}
		_ = _resolve_call_against_signatures(c, file_id, e.span, sigs, e.type_arguments, e.arguments, true)
		return ct.TYPE_VOID
	}
	for arg in e.arguments {
		_check_argument_expr(c, file_id, arg, ct.TYPE_NONE)
	}
	return ct.TYPE_VOID
}

@(private = "file", require_results)
_check_new_expr :: proc(c: ^Checker, file_id: binder.File_Id, e: ^ast.New_Expr) -> ct.Type_Id {
	save_const := c.in_const_context
	c.in_const_context = false
	defer c.in_const_context = save_const

	callee_t := check_expr(c, file_id, e.callee)
	effective_callee, _ := _unwrap_nullish_for_access(c, file_id, ast.expr_span(e.callee), callee_t, false)
	if ck := ct.store_kind(&c.store, effective_callee); ck == .Indexed_Access || ck == .Conditional || ck == .Substitution {
		if resolved := _resolve_deferred_property_base(c, effective_callee); resolved == ct.TYPE_ANY || resolved == ct.TYPE_ERROR {
			effective_callee = resolved
		}
	}
	if effective_callee == ct.TYPE_ANY || effective_callee == ct.TYPE_ERROR {
		if effective_callee == ct.TYPE_ANY && e.type_arguments != nil && len(e.type_arguments.params) > 0 {
			emit_diag(c, file_id, e.type_arguments.span, diag.DIAG_T_TYPE_ARG_COUNT, "untyped_call_type_args", "0 type arguments", "type arguments on untyped call")
		}
		for arg in e.arguments {
			_check_argument_expr(c, file_id, arg, ct.TYPE_NONE)
		}
		return effective_callee
	}

	sig_buf: _Sig_Buf
	_collect_signatures_buf(c, effective_callee, true, &sig_buf)
	defer _sig_buf_destroy(&sig_buf)
	sigs := _sig_buf_slice(&sig_buf)
	if len(sigs) == 0 {
		// RC12: TS `resolveNewExpression` falls back to call signatures when no construct signature exists.
		// A `void`-returning call signature (without `this: void`) is allowed as `any` when `noImplicitAny: false`,
		// and emits TS7009 when `noImplicitAny: true`. Non-void call signatures always error (TS2350).
		call_buf: _Sig_Buf
		_collect_signatures_buf(c, effective_callee, false, &call_buf)
		defer _sig_buf_destroy(&call_buf)
		call_sigs := _sig_buf_slice(&call_buf)
		if len(call_sigs) > 0 {
			ret_t := _resolve_call_against_signatures(c, file_id, e.span, call_sigs, e.type_arguments, e.arguments, false)
			if c.opts.no_implicit_any {
				emit_diag(c, file_id, e.span, diag.DIAG_T_NOT_CONSTRUCTABLE, "not_constructable", "constructor", type_string(c, effective_callee))
			} else {
				// Reject `new fn()` when resolved call signature returns non-void (TS2350) or has `this: void` (TS2679).
				has_void_this := false
				has_decl_sig := false
				for csid in call_sigs {
					if cs := ct.store_signature(&c.store, csid); cs != nil {
						if cs.this_param == ct.TYPE_VOID {
							has_void_this = true
						}
						if cs.decl != binder.NODE_REF_NONE {
							has_decl_sig = true
						}
					}
				}
				if has_void_this || (has_decl_sig && ret_t != ct.TYPE_VOID && ret_t != ct.TYPE_ERROR) {
					emit_diag(c, file_id, e.span, diag.DIAG_T_NOT_CONSTRUCTABLE, "not_constructable", "void function or constructor", type_string(c, effective_callee))
				}
			}
			return ct.TYPE_ANY
		}
		for arg in e.arguments {
			_check_argument_expr(c, file_id, arg, ct.TYPE_NONE)
		}
		emit_diag(c, file_id, e.span, diag.DIAG_T_NOT_CONSTRUCTABLE, "not_constructable", "constructor", type_string(c, effective_callee))
		return ct.TYPE_ERROR
	}

	// Reject `new AbstractClass()`.
	all_abstract := true
	for sid in sigs {
		if sig := ct.store_signature(&c.store, sid); sig != nil && !sig.is_abstract {
			all_abstract = false
			break
		}
	}
	if all_abstract {
		emit_diag(c, file_id, e.span, diag.DIAG_T_ABSTRACT_CLASS_NEW, "abstract_class_new", "concrete class", type_string(c, effective_callee))
	}

	// Reject `new Base()` when constructor is `private` (TS2673) or `protected` (TS2674).
	_check_constructor_accessibility(c, file_id, e.span, e.id, effective_callee, sigs)

	return _resolve_call_against_signatures(c, file_id, e.span, sigs, e.type_arguments, e.arguments, true)
}

@(private = "file", require_results)
_resolve_call_against_signatures :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	call_span: sp.Span,
	sigs: []ct.Sig_Id,
	ta_node: ^ast.Ts_Type_Parameter_Instantiation,
	args: []ast.Argument,
	is_construct: bool,
	this_arg_type: ct.Type_Id = ct.TYPE_NONE,
	check_this_in_overload: bool = true,
) -> ct.Type_Id {
	return resolve_call_overloads(c, file_id, call_span, sigs, ta_node, args, is_construct, ct.TYPE_NONE, this_arg_type, check_this_in_overload)
}

@(private = "package")
_check_argument_expr :: proc(c: ^Checker, file_id: binder.File_Id, arg: ast.Argument, ctx: ct.Type_Id) {
	if a, is_spread := arg.(^ast.Spread_Element); is_spread {
		if a != nil {
			_ = check_expr(c, file_id, a.argument)
		}
	} else if a, is_expr := ast.argument_as_expr(arg); is_expr {
		_ = check_expr(c, file_id, a, ctx)
	}
}

@(private = "package")
_Sig_Buf :: struct {
	inline_buf: [8]ct.Sig_Id,
	len:        int,
	heap:       [dynamic]ct.Sig_Id,
	is_heap:    bool,
}

@(private = "package", require_results)
_sig_buf_slice :: #force_inline proc "contextless" (b: ^_Sig_Buf) -> []ct.Sig_Id {
	if b.is_heap {
		return b.heap[:]
	}
	return b.inline_buf[:b.len]
}

@(private = "package")
_sig_buf_destroy :: #force_inline proc(b: ^_Sig_Buf) {
	if b.is_heap {
		delete(b.heap)
	}
}

@(private = "file")
_sig_buf_push :: proc(b: ^_Sig_Buf, sid: ct.Sig_Id, alloc: mem.Allocator) {
	if !b.is_heap {
		if b.len < len(b.inline_buf) {
			b.inline_buf[b.len] = sid
			b.len += 1
			return
		}
		b.heap, _ = make([dynamic]ct.Sig_Id, b.len, b.len * 2, alloc)
		copy(b.heap[:], b.inline_buf[:b.len])
		b.is_heap = true
	}
	_, _ = append(&b.heap, sid)
}

@(private = "package")
_collect_signatures_buf :: proc(
	c: ^Checker,
	type_id: ct.Type_Id,
	construct: bool,
	out: ^_Sig_Buf,
	depth: int = 0,
) {
	if depth >= 8 {
		return
	}
	h := ct.store_header(&c.store, type_id)
	if h == nil {
		return
	}
	#partial switch h.kind {
	case .Object:
		ensure_object_members_resolved(c, type_id)
		obj := ct.store_object(&c.store, type_id)
		if obj == nil {
			return
		}
		src := ct.object_construct_sigs(&c.store, obj) if construct else ct.object_call_sigs(&c.store, obj)
		for sid in src {
			_sig_buf_push(out, sid, c.heap_alloc)
		}
	case .Union:
		_collect_union_signatures_buf(c, type_id, construct, out)
	case .Intersection:
		inter := ct.store_intersection(&c.store, type_id)
		if inter == nil {
			return
		}
		inter_types := inter.types
		if construct && len(inter_types) > 1 {
			_collect_intersection_construct_sigs_buf(c, inter_types, out)
			return
		}
		before_n := len(_sig_buf_slice(out))
		has_non_null_marker := false
		for m in inter_types {
			if m == ct.TYPE_EMPTY_OBJECT {
				has_non_null_marker = true
			}
			_collect_signatures_buf(c, m, construct, out, depth + 1)
		}
		// Non-null assertion on instantiable type (`expr!` -> `T[K] & {}`): strip nullish from
		// each instantiable member's base constraint so `computes[key]!(this)` resolves its call sigs!
		if has_non_null_marker && len(_sig_buf_slice(out)) == before_n {
			m_stack: [8]ct.Type_Id = ---
			m_snap, m_heap := _stack_or_heap_copy(inter_types, m_stack[:], c.heap_alloc)
			defer if m_heap {
				delete(m_snap, c.heap_alloc)
			}
			for m in m_snap {
				if m == ct.TYPE_EMPTY_OBJECT {
					continue
				}
				if base := get_base_constraint_type(c, m); base != ct.TYPE_NONE && base != m && base != ct.TYPE_UNKNOWN {
					if nn, _ := ct.get_non_nullable_type(&c.store, base); nn != ct.TYPE_NONE && nn != ct.TYPE_NEVER && nn != base {
						_collect_signatures_buf(c, nn, construct, out, depth + 1)
					}
				}
			}
		}
	case .Type_Parameter:
		if con := get_type_param_constraint(c, type_id); con != ct.TYPE_NONE && con != type_id {
			_collect_signatures_buf(c, con, construct, out, depth + 1)
		}
	case .Indexed_Access, .Conditional, .Substitution, .Mapped:
		if resolved := _resolve_deferred_property_base(c, type_id); resolved != ct.TYPE_NONE && resolved != type_id {
			_collect_signatures_buf(c, resolved, construct, out, depth + 1)
			if len(_sig_buf_slice(out)) > 0 {
				return
			}
		}
		if base := get_base_constraint_type(c, type_id); base != ct.TYPE_NONE && base != type_id && base != ct.TYPE_UNKNOWN {
			_collect_signatures_buf(c, base, construct, out, depth + 1)
		}
	}
}

// Check if two signatures have identical type parameters and parameter lists (ignoring return type),
// used by `_collect_union_signatures_buf` Pass 1 (`tsgo` `getUnionSignatures`).
// When `allow_trailing_opt_diff` is true, permits differing trailing optional/rest parameters
// as long as required arity (`min_arg_count`) and all shared fixed parameters match identically
// (matching `tsgo` `unionTypeCallSignatures2.ts` and DOM `addEventListener` overloads).
@(private = "file", require_results)
_sigs_have_identical_params :: proc(c: ^Checker, a_id, b_id: ct.Sig_Id, allow_trailing_opt_diff: bool = false) -> bool {
	if a_id == b_id {
		return true
	}
	sa := ct.store_signature(&c.store, a_id)
	sb := ct.store_signature(&c.store, b_id)
	if sa == nil || sb == nil {
		return false
	}
	a := sa^
	b := sb^
	if len(a.type_params) != len(b.type_params) || a.min_arg_count != b.min_arg_count {
		return false
	}
	if !allow_trailing_opt_diff {
		if len(a.params) != len(b.params) || a.has_rest != b.has_rest {
			return false
		}
	}
	mapper := ct.MAPPER_ID_NONE
	if len(a.type_params) > 0 {
		m, m_err := ct.make_array_mapper(&c.store, b.type_params, a.type_params)
		if m_err != nil {
			return false
		}
		mapper = m
		for i in 0 ..< len(a.type_params) {
			ca := get_type_param_constraint(c, a.type_params[i])
			cb := get_type_param_constraint(c, b.type_params[i])
			if (ca == ct.TYPE_NONE) != (cb == ct.TYPE_NONE) {
				return false
			}
			if ca != ct.TYPE_NONE {
				cb_inst := instantiate_type(c, cb, mapper)
				if !is_type_identical_to(c, ca, cb_inst) {
					return false
				}
			}
		}
	}
	a_fixed := len(a.params) - (1 if (a.has_rest && len(a.params) > 0) else 0)
	b_fixed := len(b.params) - (1 if (b.has_rest && len(b.params) > 0) else 0)
	check_n := min(a_fixed, b_fixed) if allow_trailing_opt_diff else len(a.params)
	for i in 0 ..< check_n {
		pa := a.params[i]
		pb := b.params[i]
		if !allow_trailing_opt_diff && (pa.is_optional != pb.is_optional || pa.is_rest != pb.is_rest) {
			return false
		}
		pbt := instantiate_type(c, pb.type_id, mapper) if mapper != ct.MAPPER_ID_NONE else pb.type_id
		if !is_type_identical_to(c, pa.type_id, pbt) {
			return false
		}
	}
	return true
}

// Combine `sigs` into a single union (`is_union = true`, params intersected, returns unioned)
// or intersection (`is_union = false`, params unioned, returns intersected) signature,
// supporting compatible generic type parameters and padding missing trailing parameters of
// shorter signatures with `TYPE_UNKNOWN` (`tsgo` `combineUnionOrIntersectionMemberSignatures`).
@(private = "file", require_results)
_combine_union_or_inter_signatures :: proc(
	c: ^Checker,
	sigs: []ct.Sig_Id,
	is_union: bool,
) -> (ct.Sig_Id, bool) {
	n := len(sigs)
	if n == 0 || n > 32 {
		return ct.SIG_ID_NONE, false
	}
	if n == 1 {
		return sigs[0], true
	}

	// 1. Validate & align generic type parameters across all constituent signatures.
	base_tparams: []ct.Type_Id = nil
	tparam_mappers: [32]ct.Mapper_Id
	for sid, i in sigs {
		sig := ct.store_signature(&c.store, sid)
		if sig == nil {
			return ct.SIG_ID_NONE, false
		}
		if len(sig.type_params) == 0 {
			continue
		}
		if base_tparams == nil {
			base_tparams = sig.type_params
			continue
		}
		if len(sig.type_params) != len(base_tparams) {
			return ct.SIG_ID_NONE, false
		}
		m, m_err := ct.make_array_mapper(&c.store, sig.type_params, base_tparams)
		if m_err != nil {
			return ct.SIG_ID_NONE, false
		}
		// Verify constraints are compatible; for union call signatures with matching type-param
		// arity but distinct constraints (e.g. `SelectQueryBuilder<DB1>.select | SelectQueryBuilder<DB2>.select`),
		// allow alignment so parameter intersections synthesize a callable union signature!
		if !is_union {
			for ti in 0 ..< len(base_tparams) {
				ca := get_type_param_constraint(c, base_tparams[ti])
				cb := get_type_param_constraint(c, sig.type_params[ti])
				if (ca == ct.TYPE_NONE) != (cb == ct.TYPE_NONE) {
					return ct.SIG_ID_NONE, false
				}
				if ca != ct.TYPE_NONE {
					cb_inst := instantiate_type(c, cb, m)
					if !is_type_identical_to(c, ca, cb_inst) {
						return ct.SIG_ID_NONE, false
					}
				}
			}
		}
		tparam_mappers[i] = m
	}

	// Snapshot `base_tparams` in case store grows while building union/intersection param types.
	// For union signatures whose constituents have distinct type-parameter constraints, create
	// fresh type parameters with intersected constraints (`C1 & C2`)!
	tp_stack: [8]ct.Type_Id = ---
	tp_snap, tp_heap := _stack_or_heap_copy(base_tparams, tp_stack[:], c.heap_alloc)
	if len(tp_snap) != len(base_tparams) {
		if tp_heap {
			delete(tp_snap, c.heap_alloc)
		}
		c.oom = true
		return ct.SIG_ID_NONE, false
	}
	defer if tp_heap {
		delete(tp_snap, c.heap_alloc)
	}
	if is_union && len(tp_snap) > 0 {
		constraints_differ := false
		for ti in 0 ..< len(tp_snap) {
			ca := get_type_param_constraint(c, tp_snap[ti])
			for i in 0 ..< n {
				sig := ct.store_signature(&c.store, sigs[i])
				if sig == nil || ti >= len(sig.type_params) {
					continue
				}
				cb := get_type_param_constraint(c, sig.type_params[ti])
				cb_inst := instantiate_type(c, cb, tparam_mappers[i]) if (cb != ct.TYPE_NONE && tparam_mappers[i] != ct.MAPPER_ID_NONE) else cb
				if (ca == ct.TYPE_NONE) != (cb_inst == ct.TYPE_NONE) ||
					(ca != ct.TYPE_NONE && !is_type_identical_to(c, ca, cb_inst)) {
					constraints_differ = true
					break
				}
			}
			if constraints_differ {
				break
			}
		}
		if constraints_differ {
			orig_base, ob_err := make([]ct.Type_Id, len(tp_snap), c.heap_alloc)
			if ob_err != nil {
				c.oom = true
				return ct.SIG_ID_NONE, false
			}
			defer delete(orig_base, c.heap_alloc)
			copy(orig_base, tp_snap)
			for ti in 0 ..< len(tp_snap) {
				c_buf: [32]ct.Type_Id
				c_n := 0
				for i in 0 ..< n {
					sig := ct.store_signature(&c.store, sigs[i])
					if sig == nil || ti >= len(sig.type_params) {
						continue
					}
					cb := get_type_param_constraint(c, sig.type_params[ti])
					if cb != ct.TYPE_NONE {
						cb_inst := instantiate_type(c, cb, tparam_mappers[i]) if tparam_mappers[i] != ct.MAPPER_ID_NONE else cb
						if c_n < len(c_buf) {
							c_buf[c_n] = cb_inst
							c_n += 1
						}
					}
				}
				new_con := ct.TYPE_NONE
				if c_n == 1 {
					new_con = c_buf[0]
				} else if c_n > 1 {
					new_con, _ = ct.make_intersection(&c.store, c_buf[:c_n])
				}
				tpd := ct.store_type_param(&c.store, orig_base[ti])
				if tpd != nil {
					if cloned, c_err := ct.make_type_param(&c.store, tpd.symbol, tpd.name, new_con, tpd.default_type, tpd.is_this_type, tpd.is_const); c_err == nil {
						tp_snap[ti] = cloned
					}
				}
			}
			for i in 0 ..< n {
				sig := ct.store_signature(&c.store, sigs[i])
				if sig != nil && len(sig.type_params) == len(tp_snap) {
					if m, m_err := ct.make_array_mapper(&c.store, sig.type_params, tp_snap); m_err == nil {
						tparam_mappers[i] = m
					}
				}
			}
		}
	}

	ret_buf: [32]ct.Type_Id
	this_buf: [32]ct.Type_Id
	this_n := 0
	either_has_rest := false
	combined_min_args := u32(0)
	max_declared_fixed := 0
	for i in 0 ..< n {
		sig := ct.store_signature(&c.store, sigs[i])
		rt := sig.return_type
		if tparam_mappers[i] != ct.MAPPER_ID_NONE && rt != ct.TYPE_NONE {
			rt = instantiate_type(c, rt, tparam_mappers[i])
		}
		ret_buf[i] = rt
		if sig.this_param != ct.TYPE_NONE {
			tp := sig.this_param
			if tparam_mappers[i] != ct.MAPPER_ID_NONE {
				tp = instantiate_type(c, tp, tparam_mappers[i])
			}
			this_buf[this_n] = tp
			this_n += 1
		}
		if sig.min_arg_count > combined_min_args {
			combined_min_args = sig.min_arg_count
		}
		fixed_n := len(sig.params)
		if sig.has_rest && fixed_n > 0 {
			fixed_n -= 1
			either_has_rest = true
		}
		if fixed_n > max_declared_fixed {
			max_declared_fixed = fixed_n
		}
	}

	total_params := max_declared_fixed + (1 if either_has_rest else 0)
	params_stack: [8]ct.Param_Info = ---
	params: []ct.Param_Info
	params_heap := false
	if total_params > 0 {
		params, params_heap = _stack_or_heap_alloc(ct.Param_Info, params_stack[:], total_params, c.heap_alloc)
		if len(params) != total_params {
			return ct.SIG_ID_NONE, false
		}
	}
	defer if params_heap {
		delete(params, c.heap_alloc)
	}

	p_types_buf: [32]ct.Type_Id
	for pi in 0 ..< max_declared_fixed {
		pname := str.ATOM_NONE
		p_count := 0
		for i in 0 ..< n {
			sig := ct.store_signature(&c.store, sigs[i])
			fixed_n := len(sig.params) - (1 if (sig.has_rest && len(sig.params) > 0) else 0)
			pt := ct.TYPE_UNKNOWN
			if pi < fixed_n {
				p := sig.params[pi]
				if pname == str.ATOM_NONE {
					pname = p.name
				}
				pt = p.type_id
				if tparam_mappers[i] != ct.MAPPER_ID_NONE {
					pt = instantiate_type(c, pt, tparam_mappers[i])
				}
				if p.is_optional && c.opts.strict_null_checks {
					pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
				}
			} else if sig.has_rest && len(sig.params) > 0 {
				rest_t := sig.params[len(sig.params) - 1].type_id
				if tparam_mappers[i] != ct.MAPPER_ID_NONE {
					rest_t = instantiate_type(c, rest_t, tparam_mappers[i])
				}
				if el, _, is_arr := get_array_element_type(c, rest_t); is_arr {
					pt = el
				} else if ct.store_kind(&c.store, rest_t) == .Tuple {
					if tup := ct.store_tuple(&c.store, rest_t); tup != nil {
						if tup_el, _, ok := _tuple_elem_type_at_index(c, tup, pi - fixed_n); ok {
							pt = tup_el
						}
					}
				}
			} else if !is_union {
				// For intersected contextual signatures (`!is_union`), omit missing trailing params
				// rather than widening `T | unknown` -> `unknown` on shorter overloads.
				continue
			}
			p_types_buf[p_count] = pt
			p_count += 1
		}
		combined_pt := ct.TYPE_UNKNOWN
		if p_count == 1 {
			combined_pt = p_types_buf[0]
		} else if p_count > 1 {
			if is_union {
				combined_pt, _ = ct.make_intersection(&c.store, p_types_buf[:p_count])
			} else {
				combined_pt, _ = ct.make_union(&c.store, p_types_buf[:p_count])
			}
		}
		params[pi] = ct.Param_Info{
			name        = pname,
			type_id     = combined_pt,
			is_optional = u32(pi) >= combined_min_args,
		}
	}

	if either_has_rest {
		r_count := 0
		for i in 0 ..< n {
			sig := ct.store_signature(&c.store, sigs[i])
			el_t := ct.TYPE_UNKNOWN
			if sig.has_rest && len(sig.params) > 0 {
				rest_t := sig.params[len(sig.params) - 1].type_id
				if tparam_mappers[i] != ct.MAPPER_ID_NONE {
					rest_t = instantiate_type(c, rest_t, tparam_mappers[i])
				}
				if el, _, is_arr := get_array_element_type(c, rest_t); is_arr {
					el_t = el
				} else {
					el_t = ct.TYPE_ANY
				}
			} else if !is_union {
				continue
			}
			p_types_buf[r_count] = el_t
			r_count += 1
		}
		combined_el := ct.TYPE_UNKNOWN
		if r_count == 1 {
			combined_el = p_types_buf[0]
		} else if r_count > 1 {
			if is_union {
				combined_el, _ = ct.make_intersection(&c.store, p_types_buf[:r_count])
			} else {
				combined_el, _ = ct.make_union(&c.store, p_types_buf[:r_count])
			}
		}
		rest_arr := make_array_type(c, combined_el, false)
		params[max_declared_fixed] = ct.Param_Info{
			name    = intern_str(c, "args"),
			type_id = rest_arr,
			is_rest = true,
		}
	}

	combined_this := ct.TYPE_NONE
	if this_n == 1 {
		combined_this = this_buf[0]
	} else if this_n > 1 {
		if is_union {
			combined_this, _ = ct.make_intersection(&c.store, this_buf[:this_n])
		} else {
			combined_this, _ = ct.make_union(&c.store, this_buf[:this_n])
		}
	}

	combined_ret: ct.Type_Id
	if is_union {
		combined_ret, _ = ct.make_union(&c.store, ret_buf[:n])
	} else {
		// For intersected contextual signatures, intersect non-void return types; if disjoint
		// primitives collapse to `never`, avoid poisoning contextual return typing with `never`.
		all_same := true
		for i in 1 ..< n {
			if ret_buf[i] != ret_buf[0] {
				all_same = false
				break
			}
		}
		if all_same {
			combined_ret = ret_buf[0]
		} else {
			inter_ret, _ := ct.make_intersection(&c.store, ret_buf[:n])
			combined_ret = ct.TYPE_NONE if inter_ret == ct.TYPE_NEVER else inter_ret
		}
	}

	synth_sid, add_err := ct.store_add_signature(&c.store, ct.Signature{
		type_params   = tp_snap,
		params        = params,
		this_param    = combined_this,
		return_type   = combined_ret,
		min_arg_count = combined_min_args,
		has_rest      = either_has_rest,
	})
	if add_err != nil {
		return ct.SIG_ID_NONE, false
	}
	return synth_sid, true
}

// TS 3.3+ union-of-callables synthesis (`tsgo` `getUnionSignatures`):
// 1. Pass 1: find signatures whose parameter list & type parameters match identically across
//    every union constituent (e.g. `HTMLElement.addEventListener | SVGElement.addEventListener`).
// 2. Pass 2: if Pass 1 finds none, combine compatible signatures (including generic ones!)
//    intersecting parameters (with `TYPE_UNKNOWN` padding for shorter sigs) and unioning returns.
@(private = "file")
_collect_union_signatures_buf :: proc(
	c: ^Checker,
	union_type_id: ct.Type_Id,
	construct: bool,
	out: ^_Sig_Buf,
) {
	u := ct.store_union(&c.store, union_type_id)
	if u == nil || len(u.types) < 2 || len(u.types) > 32 {
		return
	}
	n := len(u.types)
	members_buf: [32]ct.Type_Id
	copy(members_buf[:n], u.types[:n])
	members := members_buf[:n]

	lists: [32]_Sig_Buf
	defer {
		for i in 0 ..< n {
			_sig_buf_destroy(&lists[i])
		}
	}

	idx_over_one := 0
	count_over_one := 0
	for m, i in members {
		_collect_signatures_buf(c, m, construct, &lists[i])
		if len(_sig_buf_slice(&lists[i])) == 0 {
			if !construct && _is_untyped_function_type(c, m) {
				cbuf: _Sig_Buf
				_collect_signatures_buf(c, m, true, &cbuf)
				has_ctors := len(_sig_buf_slice(&cbuf)) > 0
				_sig_buf_destroy(&cbuf)
				if !has_ctors {
					if untyped_sid := _make_untyped_function_call_sig(c); untyped_sid != ct.SIG_ID_NONE {
						_sig_buf_push(&lists[i], untyped_sid, c.heap_alloc)
						continue
					}
				}
			}
			return
		}
		if len(_sig_buf_slice(&lists[i])) > 1 {
			idx_over_one = i
			count_over_one += 1
		}
	}

	// Pass 1: exact parameter-list matches across all constituents, then Pass 1b allowing
	// differing trailing optional/rest parameters (e.g. `(x: number)` + `(x: number, s?: string)`
	// and DOM `addEventListener` overloads across element unions).
	found_any := false
	first_list := _sig_buf_slice(&lists[0])
	match_buf: [32]ct.Sig_Id
	for cand in first_list {
		match_buf[0] = cand
		all_matched := true
		for i in 1 ..< n {
			found_m := false
			for ms in _sig_buf_slice(&lists[i]) {
				if _sigs_have_identical_params(c, cand, ms, false) {
					match_buf[i] = ms
					found_m = true
					break
				}
			}
			if !found_m {
				for ms in _sig_buf_slice(&lists[i]) {
					if _sigs_have_identical_params(c, cand, ms, true) {
						match_buf[i] = ms
						found_m = true
						break
					}
				}
			}
			if !found_m {
				all_matched = false
				break
			}
		}
		if all_matched {
			if synth, ok := _combine_union_or_inter_signatures(c, match_buf[:n], true); ok {
				_sig_buf_push(out, synth, c.heap_alloc)
				found_any = true
			}
		}
	}
	if found_any {
		return
	}

	// Pass 2: combine signatures when at most one constituent is overloaded (`tsgo`).
	if count_over_one <= 1 {
		master := _sig_buf_slice(&lists[idx_over_one])
		for msig in master {
			for i in 0 ..< n {
				if i == idx_over_one {
					match_buf[i] = msig
				} else {
					match_buf[i] = _sig_buf_slice(&lists[i])[0]
				}
			}
			if synth, ok := _combine_union_or_inter_signatures(c, match_buf[:n], true); ok {
				_sig_buf_push(out, synth, c.heap_alloc)
			}
		}
		return
	}

	// Pass 2b: when all constituents have the same overload count, combine pairwise by index
	// (e.g. union of generic builders `SelectQueryBuilder<DB1> | SelectQueryBuilder<DB2>`!).
	same_count := true
	first_len := len(first_list)
	for i in 1 ..< n {
		if len(_sig_buf_slice(&lists[i])) != first_len {
			same_count = false
			break
		}
	}
	if same_count && first_len > 1 {
		any_pair := false
		for oi in 0 ..< first_len {
			for i in 0 ..< n {
				match_buf[i] = _sig_buf_slice(&lists[i])[oi]
			}
			if synth, ok := _combine_union_or_inter_signatures(c, match_buf[:n], true); ok {
				_sig_buf_push(out, synth, c.heap_alloc)
				any_pair = true
			}
		}
		if any_pair {
			return
		}
	}

	for i in 0 ..< n {
		ls := _sig_buf_slice(&lists[i])
		match_buf[i] = ls[len(ls) - 1]
	}
	if synth, ok := _combine_union_or_inter_signatures(c, match_buf[:n], true); ok {
		_sig_buf_push(out, synth, c.heap_alloc)
	}
}

@(private = "package", require_results)
_get_call_signatures :: proc(c: ^Checker, type_id: ct.Type_Id) -> []ct.Sig_Id {
	out, _ := make([dynamic]ct.Sig_Id, 0, 2, c.heap_alloc)
	_collect_signatures(c, type_id, false, &out)
	return out[:]
}

@(private = "package", require_results)
_get_construct_signatures :: proc(c: ^Checker, type_id: ct.Type_Id) -> []ct.Sig_Id {
	out, _ := make([dynamic]ct.Sig_Id, 0, 2, c.heap_alloc)
	_collect_signatures(c, type_id, true, &out)
	return out[:]
}

@(private = "file")
_collect_signatures :: proc(
	c: ^Checker,
	type_id: ct.Type_Id,
	construct: bool,
	out: ^[dynamic]ct.Sig_Id,
) {
	h := ct.store_header(&c.store, type_id)
	if h == nil {
		return
	}
	#partial switch h.kind {
	case .Object:
		ensure_object_members_resolved(c, type_id)
		obj := ct.store_object(&c.store, type_id)
		if obj == nil {
			return
		}
		src := ct.object_construct_sigs(&c.store, obj) if construct else ct.object_call_sigs(&c.store, obj)
		for sid in src {
			_, _ = append(out, sid)
		}
	case .Union:
		ubuf: _Sig_Buf
		defer _sig_buf_destroy(&ubuf)
		_collect_union_signatures_buf(c, type_id, construct, &ubuf)
		for sid in _sig_buf_slice(&ubuf) {
			_, _ = append(out, sid)
		}
	case .Intersection:
		inter := ct.store_intersection(&c.store, type_id)
		if inter == nil {
			return
		}
		if construct && len(inter.types) > 1 {
			buf: _Sig_Buf
			defer _sig_buf_destroy(&buf)
			_collect_intersection_construct_sigs_buf(c, inter.types, &buf)
			for sid in _sig_buf_slice(&buf) {
				_, _ = append(out, sid)
			}
			return
		}
		for m in inter.types {
			_collect_signatures(c, m, construct, out)
		}
	case .Type_Parameter:
		if con := get_type_param_constraint(c, type_id); con != ct.TYPE_NONE {
			_collect_signatures(c, con, construct, out)
		}
	}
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
			return ct.TYPE_STRING
		}
		if either_any_err {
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
		if !either_any_err {
			// In TypeScript (`isTypeEqualityComparableTo`), comparing ANY type with `null` or
			// `undefined` using `==`/`!=`/`===`/`!==` is always allowed and never emits TS2367.
			comparing_nullish := (lf & ct.TYPE_FLAGS_NULLABLE) != {} || (rf & ct.TYPE_FLAGS_NULLABLE) != {}
			if !comparing_nullish &&
				!is_type_comparable_to(c, lt, rt) && !is_type_comparable_to(c, rt, lt) &&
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
			if eff_rt != ct.TYPE_ANY && eff_rt != ct.TYPE_ERROR && eff_rt != ct.TYPE_NEVER &&
				!is_type_assignable_to(c, eff_rt, ct.TYPE_NON_PRIMITIVE_OBJECT) {
				emit_diag(c, file_id, ast.expr_span(e.right), diag.DIAG_T_INVALID_OPERATOR, "invalid_in_rhs", "object", type_string(c, eff_rt))
			}
		}
		return ct.TYPE_BOOLEAN

	case .Instanceof:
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

@(private = "file", require_results)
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
	lhs_t := _check_assign_target(c, file_id, e.left, is_write_only || is_logical_assign, &assign_obj_t)
	rhs_ctx := lhs_t if (e.op == .Assign || is_logical_assign) else ct.TYPE_NONE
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
		_ = check_type_assignable_to(c, rhs_t, lhs_t, file_id, e.span)
		return rhs_t
	}

	// Compound assignment operators (`+=`, `-=`, etc.).
	if e.op == .Addition {
		if _is_all_string_like(c, lhs_t) {
			return ct.TYPE_STRING
		}
		if _is_all_string_like(c, rhs_t) {
			_ = check_type_assignable_to(c, ct.TYPE_STRING, lhs_t, file_id, e.span)
			return ct.TYPE_STRING
		}
		if (ct.store_flags(&c.store, lhs_t) & ct.Type_Flags{.Any, .Error_Flag}) != {} ||
			(ct.store_flags(&c.store, rhs_t) & ct.Type_Flags{.Any, .Error_Flag}) != {} {
			return lhs_t
		}
		if _is_all_number_like(c, lhs_t) && _is_all_number_like(c, rhs_t) {
			return ct.TYPE_NUMBER
		}
		if _is_all_bigint_like(c, lhs_t) && _is_all_bigint_like(c, rhs_t) {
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

@(private = "file", require_results)
_check_assign_target :: proc(c: ^Checker, file_id: binder.File_Id, target: ast.Assign_Target, is_write_only: bool, out_obj_t: ^ct.Type_Id = nil) -> ct.Type_Id {
	switch t in target {
	case ^ast.Invalid_Expr:
		return ct.TYPE_ERROR
	case ^ast.Ident_Ref:
		return _check_assign_ident_ref(c, file_id, t, is_write_only)
	case ^ast.Static_Member_Expr:
		return _check_assign_static_member(c, file_id, t, is_write_only, out_obj_t)
	case ^ast.Computed_Member_Expr:
		return _check_assign_computed_member(c, file_id, t, out_obj_t)
	case ^ast.Private_Field_Expr:
		return _check_assign_private_field(c, file_id, t, is_write_only)
	case ^ast.Ts_As_Expr:
		return check_expr(c, file_id, t)
	case ^ast.Ts_Satisfies_Expr:
		return check_expr(c, file_id, t)
	case ^ast.Ts_Non_Null_Expr:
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
		return _check_assign_computed_member(c, file_id, t)
	case ^ast.Private_Field_Expr:
		return _check_assign_private_field(c, file_id, t, false)
	case ^ast.Ts_As_Expr:
		return check_expr(c, file_id, t)
	case ^ast.Ts_Satisfies_Expr:
		return check_expr(c, file_id, t)
	case ^ast.Ts_Non_Null_Expr:
		return check_expr(c, file_id, t)
	case ^ast.Ts_Type_Assertion:
		return check_expr(c, file_id, t)
	}
	return ct.TYPE_ERROR
}

@(private = "file", require_results)
_check_assign_ident_ref :: proc(c: ^Checker, file_id: binder.File_Id, ref: ^ast.Ident_Ref, is_write_only: bool) -> ct.Type_Id {
	t := _check_ident_ref(c, file_id, ref, !is_write_only)
	if ref == nil {
		return t
	}
	if atom, ok := lookup_pb_atom(c, ref.name); ok {
		sym_id := binder.resolve_name(c.pb, file_id, ref.id, atom, binder.SYMBOL_VALUE_MASK | {.Alias})
		if sym := binder.get_symbol(c.pb, sym_id); sym != nil {
			if .Const_Variable in sym.flags {
				emit_diag(c, file_id, ref.span, diag.DIAG_T_READONLY_ASSIGN, "assign_to_const", "mutable variable", ref.name)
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

@(private = "file", require_results)
_is_this_expr :: proc "contextless" (expr: ast.Expr) -> bool {
	cur := expr
	for {
		#partial switch n in cur {
		case ^ast.This_Expr:
			return n != nil
		case ^ast.Paren_Expr:
			if n == nil {
				return false
			}
			cur = n.expression
		case:
			return false
		}
	}
}

@(private = "file", require_results)
_can_assign_readonly_in_constructor :: proc(c: ^Checker, obj_expr: ast.Expr, prop: ct.Prop_Info) -> bool {
	if c.in_constructor_of_class == binder.SYMBOL_ID_NONE {
		return false
	}
	if !_is_this_expr(obj_expr) {
		return false
	}
	// Getter-only accessors (without a setter) are not writable even in a constructor.
	if (.Get_Accessor in prop.flags) && (.Set_Accessor not_in prop.flags) {
		return false
	}
	// Inherited readonly properties from a base class cannot be assigned in a subclass constructor (TS2540).
	if .Inherited in prop.flags {
		return false
	}
	// Verify the property belongs to the exact class whose constructor we are inside.
	if prop.symbol != binder.SYMBOL_ID_NONE {
		if ps := binder.get_symbol(c.pb, prop.symbol); ps != nil && ps.parent != binder.SYMBOL_ID_NONE {
			return binder.get_canonical_symbol(c.pb, ps.parent) == binder.get_canonical_symbol(c.pb, c.in_constructor_of_class)
		}
	}
	return true
}

@(private = "file", require_results)
_check_assign_static_member :: proc(c: ^Checker, file_id: binder.File_Id, e: ^ast.Static_Member_Expr, is_write_only: bool, out_obj_t: ^ct.Type_Id = nil) -> ct.Type_Id {
	if e == nil {
		return ct.TYPE_ERROR
	}
	obj_t := check_expr(c, file_id, e.object)
	effective_obj, _ := _unwrap_nullish_for_access(c, file_id, ast.expr_span(e.object), obj_t, false)
	if out_obj_t != nil {
		out_obj_t^ = effective_obj
	}
	if effective_obj == ct.TYPE_ANY || effective_obj == ct.TYPE_ERROR {
		if effective_obj == ct.TYPE_ANY && c.diags != nil {
			_check_global_this_readonly_assign(c, file_id, e)
		}
		return effective_obj
	}
	prop_atom := intern_str(c, e.property.name)
	if prop, ok := get_property_of_type(c, effective_obj, prop_atom); ok {
		_check_member_accessibility(c, file_id, e.property.span, effective_obj, prop, e.property.name, e.id)
		if _may_be_prop_used_before_init_receiver(c, e.object) {
			_check_property_used_before_init(c, file_id, e.id, e.property.span, e.object, effective_obj, prop_atom, e.property.name, is_write_only)
		}
		if (.Readonly in prop.flags) && !_can_assign_readonly_in_constructor(c, e.object, prop) {
			emit_diag(c, file_id, e.property.span, diag.DIAG_T_READONLY_ASSIGN, "readonly_property_assign", "writable property", e.property.name)
		}
		if prop.write_type_id != ct.TYPE_NONE && is_write_only {
			return prop.write_type_id
		}
		pt := prop.type_id
		if (.Optional in prop.flags) && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
			pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
		}
		if !is_write_only && pt != ct.TYPE_ERROR && pt != ct.TYPE_ANY {
			pt = get_flow_type_of_member(c, file_id, e, pt)
		}
		return pt
	}
	if val_t, has_idx := get_index_value_of_type(c, effective_obj, ct.TYPE_STRING); has_idx {
		if _is_index_readonly(c, effective_obj, ct.TYPE_STRING) {
			emit_diag(c, file_id, e.property.span, diag.DIAG_T_READONLY_ASSIGN, "readonly_index_assign", "writable index", e.property.name)
		}
		return val_t
	}
	emit_diag(c, file_id, e.property.span, diag.DIAG_T_PROPERTY_NOT_EXIST, "property_not_exist", type_string(c, effective_obj), e.property.name)
	return ct.TYPE_ERROR
}

@(private = "file", require_results)
_check_assign_computed_member :: proc(c: ^Checker, file_id: binder.File_Id, e: ^ast.Computed_Member_Expr, out_obj_t: ^ct.Type_Id = nil) -> ct.Type_Id {
	if e == nil {
		return ct.TYPE_ERROR
	}
	obj_t := check_expr(c, file_id, e.object)
	idx_t := check_expr(c, file_id, e.expression)
	effective_obj, _ := _unwrap_nullish_for_access(c, file_id, ast.expr_span(e.object), obj_t, false)
	if out_obj_t != nil {
		out_obj_t^ = effective_obj
	}
	if effective_obj == ct.TYPE_ANY || effective_obj == ct.TYPE_ERROR {
		return effective_obj
	}
	// Reject writes to `readonly T[]` or `readonly [...]`.
	if _, is_ro, is_arr := get_array_element_type(c, effective_obj); is_arr && is_ro {
		emit_diag(c, file_id, e.span, diag.DIAG_T_READONLY_ASSIGN, "readonly_array_assign", "mutable array", type_string(c, effective_obj))
	} else if tup := ct.store_tuple(&c.store, effective_obj); tup != nil && tup.is_readonly {
		emit_diag(c, file_id, e.span, diag.DIAG_T_READONLY_ASSIGN, "readonly_tuple_assign", "mutable tuple", type_string(c, effective_obj))
	} else if _is_index_readonly(c, effective_obj, idx_t) {
		emit_diag(c, file_id, e.span, diag.DIAG_T_READONLY_ASSIGN, "readonly_index_assign", "writable index", type_string(c, effective_obj))
	}
	return _lookup_element_access(c, file_id, e.span, effective_obj, idx_t, e.expression, e.id)
}

@(private = "file", require_results)
_check_assign_private_field :: proc(c: ^Checker, file_id: binder.File_Id, e: ^ast.Private_Field_Expr, is_write_only: bool) -> ct.Type_Id {
	if e == nil || e.field == nil {
		return ct.TYPE_ERROR
	}
	obj_t := check_expr(c, file_id, e.object)
	effective_obj, _ := _unwrap_nullish_for_access(c, file_id, ast.expr_span(e.object), obj_t, false)
	b, _ := strings.builder_make(0, len(e.field.name) + 1, arena.allocator(&c.arena))
	strings.write_byte(&b, '#')
	strings.write_string(&b, e.field.name)
	priv_name := strings.to_string(b)
	prop_atom := intern_str(c, priv_name)
	if c.cur_class_sym == binder.SYMBOL_ID_NONE && !_node_has_any_enclosing_class(c, file_id, e.id) {
		emit_diag(c, file_id, e.field.span, diag.DIAG_S_PRIVATE_NOT_IN_CLASS, "private_ident_outside_class", "class body", priv_name)
		return ct.TYPE_ERROR
	}
	if effective_obj == ct.TYPE_ANY || effective_obj == ct.TYPE_ERROR {
		return effective_obj
	}
	if prop, ok := get_property_of_type(c, effective_obj, prop_atom); ok {
		_check_member_accessibility(c, file_id, e.field.span, effective_obj, prop, priv_name, e.id)
		if _may_be_prop_used_before_init_receiver(c, e.object) {
			_check_property_used_before_init(c, file_id, e.id, e.field.span, e.object, effective_obj, prop_atom, priv_name, is_write_only)
		}
		if !is_write_only && (.Set_Accessor in prop.flags) && (.Get_Accessor not_in prop.flags) {
			emit_diag(c, file_id, e.field.span, diag.DIAG_T_ACCESSIBILITY, "private_setter_no_getter", "readable private accessor", priv_name)
		}
		if (.Readonly in prop.flags) && !_can_assign_readonly_in_constructor(c, e.object, prop) {
			emit_diag(c, file_id, e.field.span, diag.DIAG_T_READONLY_ASSIGN, "readonly_property_assign", "writable property", priv_name)
		}
		if prop.write_type_id != ct.TYPE_NONE {
			return prop.write_type_id
		}
		pt := prop.type_id
		if (.Optional in prop.flags) && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
			pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
		}
		return pt
	}
	emit_diag(c, file_id, e.field.span, diag.DIAG_T_PROPERTY_NOT_EXIST, "property_not_exist", type_string(c, effective_obj), priv_name)
	return ct.TYPE_ERROR
}

@(private = "file", require_results)
_is_index_readonly :: proc(c: ^Checker, obj_t, key_t: ct.Type_Id, depth: int = 0) -> bool {
	if obj_t == ct.TYPE_NONE || key_t == ct.TYPE_NONE || depth >= 8 {
		return false
	}
	h := ct.store_header(&c.store, obj_t)
	if h == nil {
		return false
	}
	if h.kind == .Mapped {
		if is_ro, handled := _is_mapped_index_readonly(c, obj_t, key_t); handled {
			return is_ro
		}
		res := resolve_mapped_type(c, obj_t)
		if res != obj_t && res != ct.TYPE_NONE {
			return _is_index_readonly(c, res, key_t, depth + 1)
		}
		if md := ct.store_mapped(&c.store, obj_t); md != nil && md.readonly_mod == .Add {
			return true
		}
		return false
	}
	if h.kind == .Intersection {
		if inter := ct.store_intersection(&c.store, obj_t); inter != nil {
			for m in inter.types {
				if _is_index_readonly(c, m, key_t, depth + 1) {
					return true
				}
			}
		}
		return false
	}
	if h.kind == .Union {
		if u := ct.store_union(&c.store, obj_t); u != nil {
			for m in u.types {
				if _is_index_readonly(c, m, key_t, depth + 1) {
					return true
				}
			}
		}
		return false
	}
	if h.kind != .Object {
		return false
	}
	if (.Reference in h.object_flags) && (.Members_Resolved not_in h.object_flags) {
		if ref_obj := ct.store_object(&c.store, obj_t); ref_obj != nil && ref_obj.target != ct.TYPE_NONE {
			return _is_index_readonly(c, ref_obj.target, key_t, depth + 1)
		}
	}
	ensure_object_members_resolved(c, obj_t)
	obj := ct.store_object(&c.store, obj_t)
	if obj == nil {
		return false
	}
	for idx in ct.object_index_infos(&c.store, obj) {
		if idx.key_type == key_t || (idx.key_type == ct.TYPE_STRING && (ct.store_flags(&c.store, key_t) & ct.TYPE_FLAGS_STRING_LIKE) != {}) ||
			(idx.key_type == ct.TYPE_NUMBER && (ct.store_flags(&c.store, key_t) & ct.TYPE_FLAGS_NUMBER_LIKE) != {}) {
			if idx.is_readonly {
				return true
			}
		}
	}
	return false
}

// =============================================================================
// Function, Arrow, Class Expressions & Type Assertions (`as`, `as const`, `satisfies`)
// =============================================================================

@(private = "file", require_results)
_count_required_formal_params :: proc "contextless" (formal_params: ^ast.Formal_Parameters) -> int {
	if formal_params == nil {
		return 0
	}
	count := 0
	for &p in formal_params.items {
		if (.Optional in p.flags) || p.initializer != nil {
			break
		}
		count += 1
	}
	return count
}

@(private = "file", require_results)
_all_formal_params_annotated :: proc "contextless" (params: ^ast.Formal_Parameters) -> bool {
	if params == nil {
		return true
	}
	for &p in params.items {
		if p.type_annotation == nil {
			return false
		}
	}
	if params.rest != nil && params.rest.type_annotation == nil {
		return false
	}
	return true
}

@(private = "file", require_results)
_expr_needs_contextual_type :: proc "contextless" (expr: ast.Expr, depth: int = 0) -> bool {
	if expr == nil || depth >= 12 {
		return true
	}
	#partial switch e in expr {
	case ^ast.String_Literal, ^ast.Numeric_Literal, ^ast.Boolean_Literal, ^ast.BigInt_Literal,
	     ^ast.Template_Literal, ^ast.Array_Expr, ^ast.Object_Expr, ^ast.Arrow_Function_Expr, ^ast.Function_Node:
		return true
	case ^ast.Unary_Expr:
		return e != nil && (e.op == .Unary_Negation || e.op == .Logical_Not)
	case ^ast.Paren_Expr:
		return e != nil && _expr_needs_contextual_type(e.expression, depth + 1)
	case ^ast.Ts_Non_Null_Expr:
		return e != nil && _expr_needs_contextual_type(e.expression, depth + 1)
	case ^ast.Await_Expr:
		return e != nil && _expr_needs_contextual_type(e.argument, depth + 1)
	case ^ast.Logical_Expr:
		return e != nil && (_expr_needs_contextual_type(e.left, depth + 1) || _expr_needs_contextual_type(e.right, depth + 1))
	case ^ast.Conditional_Expr:
		return e != nil && (_expr_needs_contextual_type(e.consequent, depth + 1) || _expr_needs_contextual_type(e.alternate, depth + 1))
	case ^ast.Sequence_Expr:
		return e != nil && len(e.expressions) > 0 && _expr_needs_contextual_type(e.expressions[len(e.expressions) - 1], depth + 1)
	case ^ast.New_Expr:
		return e != nil && (len(e.arguments) > 0 || e.type_arguments == nil || len(e.type_arguments.params) == 0)
	case ^ast.Call_Expr:
		if e == nil {
			return false
		}
		if len(e.arguments) == 0 && (e.type_arguments == nil || len(e.type_arguments.params) == 0) {
			return true
		}
		callee := ast.expr_without_parens(e.callee)
		_, is_arrow := callee.(^ast.Arrow_Function_Expr)
		_, is_fn := callee.(^ast.Function_Node)
		if is_arrow || is_fn {
			return true
		}
		for arg in e.arguments {
			if ae, ok := ast.argument_as_expr(arg); ok && ae != nil {
				if _expr_needs_contextual_type(ae, depth + 1) {
					return true
				}
			}
		}
		return false
	}
	return false
}

@(private = "file")
_scan_stmts_for_contextual_return :: proc "contextless" (
	stmts: []ast.Stmt,
	has_val_ret: ^bool,
	has_throw: ^bool,
	depth: int = 0,
) -> bool {
	if depth >= 16 {
		return true
	}
	for st in stmts {
		#partial switch s in st {
		case ^ast.Return_Stmt:
			if s != nil && s.argument != nil {
				has_val_ret^ = true
				if _expr_needs_contextual_type(s.argument) {
					return true
				}
			}
		case ^ast.Throw_Stmt:
			has_throw^ = true
		case ^ast.Block_Stmt:
			if s != nil && _scan_stmts_for_contextual_return(s.body, has_val_ret, has_throw, depth + 1) {
				return true
			}
		case ^ast.If_Stmt:
			if s != nil {
				con := [1]ast.Stmt{s.consequent}
				if _scan_stmts_for_contextual_return(con[:], has_val_ret, has_throw, depth + 1) {
					return true
				}
				if s.alternate != nil {
					alt := [1]ast.Stmt{s.alternate}
					if _scan_stmts_for_contextual_return(alt[:], has_val_ret, has_throw, depth + 1) {
						return true
					}
				}
			}
		case ^ast.Switch_Stmt:
			if s != nil {
				for &sc in s.cases {
					if _scan_stmts_for_contextual_return(sc.consequent, has_val_ret, has_throw, depth + 1) {
						return true
					}
				}
			}
		case ^ast.Try_Stmt:
			if s != nil {
				if s.block != nil && _scan_stmts_for_contextual_return(s.block.body, has_val_ret, has_throw, depth + 1) {
					return true
				}
				if s.handler != nil && s.handler.body != nil && _scan_stmts_for_contextual_return(s.handler.body.body, has_val_ret, has_throw, depth + 1) {
					return true
				}
				if s.finalizer != nil && _scan_stmts_for_contextual_return(s.finalizer.body, has_val_ret, has_throw, depth + 1) {
					return true
				}
			}
		case ^ast.For_Stmt:
			if s != nil {
				b := [1]ast.Stmt{s.body}
				if _scan_stmts_for_contextual_return(b[:], has_val_ret, has_throw, depth + 1) {
					return true
				}
			}
		case ^ast.For_In_Stmt:
			if s != nil {
				b := [1]ast.Stmt{s.body}
				if _scan_stmts_for_contextual_return(b[:], has_val_ret, has_throw, depth + 1) {
					return true
				}
			}
		case ^ast.For_Of_Stmt:
			if s != nil {
				b := [1]ast.Stmt{s.body}
				if _scan_stmts_for_contextual_return(b[:], has_val_ret, has_throw, depth + 1) {
					return true
				}
			}
		case ^ast.While_Stmt:
			if s != nil {
				b := [1]ast.Stmt{s.body}
				if _scan_stmts_for_contextual_return(b[:], has_val_ret, has_throw, depth + 1) {
					return true
				}
			}
		case ^ast.Do_While_Stmt:
			if s != nil {
				b := [1]ast.Stmt{s.body}
				if _scan_stmts_for_contextual_return(b[:], has_val_ret, has_throw, depth + 1) {
					return true
				}
			}
		case ^ast.Labeled_Stmt:
			if s != nil {
				b := [1]ast.Stmt{s.body}
				if _scan_stmts_for_contextual_return(b[:], has_val_ret, has_throw, depth + 1) {
					return true
				}
			}
		case ^ast.With_Stmt:
			if s != nil {
				b := [1]ast.Stmt{s.body}
				if _scan_stmts_for_contextual_return(b[:], has_val_ret, has_throw, depth + 1) {
					return true
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
_fn_needs_contextual_sig :: proc "contextless" (
	params: ^ast.Formal_Parameters,
	this_param: ^ast.Ts_This_Parameter,
	return_type: ast.Ts_Type,
	body_block: ^ast.Function_Body,
	body_expr: ast.Expr,
	is_arrow: bool,
	is_gen: bool,
) -> bool {
	if !_all_formal_params_annotated(params) {
		return true
	}
	if !is_arrow && this_param == nil && body_block != nil {
		return true
	}
	if return_type != nil {
		return false
	}
	if is_gen {
		return true
	}
	if body_expr != nil {
		return _expr_needs_contextual_type(body_expr)
	}
	if body_block != nil {
		has_val_ret := false
		has_throw := false
		if _scan_stmts_for_contextual_return(body_block.statements, &has_val_ret, &has_throw) {
			return true
		}
		// Preserve contextual `asserts` predicate propagation when body throws without returning a value.
		return has_throw && !has_val_ret
	}
	return false
}

@(private = "file", require_results)
_check_function_expr :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	fn: ^ast.Function_Node,
	contextual: ct.Type_Id,
	is_method: bool = false,
	has_object_this: bool = false,
) -> ct.Type_Id {
	if fn == nil {
		return ct.TYPE_ERROR
	}
	ctx_sig := ct.SIG_ID_NONE
	if contextual != ct.TYPE_NONE &&
		_fn_needs_contextual_sig(fn.params, fn.this_param, fn.return_type, fn.body, nil, false, .Generator in fn.flags) {
		ctx_sig = _extract_contextual_call_sig(c, contextual, _count_required_formal_params(fn.params))
	}
	sig_id := _build_and_check_fn_like(
		c,
		file_id,
		fn.id,
		fn.type_parameters,
		fn.this_param,
		fn.params,
		fn.return_type,
		fn.body,
		nil,
		.Async in fn.flags,
		.Generator in fn.flags,
		is_method,
		false,
		ctx_sig,
		has_object_this,
	)
	obj_id, _ := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	sigs := [1]ct.Sig_Id{sig_id}
	_ = ct.object_freeze_members(&c.store, obj_id, nil, sigs[:])
	return obj_id
}

@(private = "file", require_results)
_check_arrow_expr :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Arrow_Function_Expr,
	contextual: ct.Type_Id,
) -> ct.Type_Id {
	if e == nil {
		return ct.TYPE_ERROR
	}
	body_block: ^ast.Function_Body
	body_expr: ast.Expr
	switch b in e.body {
	case ^ast.Function_Body:
		body_block = b
	case ast.Expr:
		body_expr = b
	}
	ctx_sig := ct.SIG_ID_NONE
	if contextual != ct.TYPE_NONE &&
		_fn_needs_contextual_sig(e.params, nil, e.return_type, body_block, body_expr, true, false) {
		ctx_sig = _extract_contextual_call_sig(c, contextual, _count_required_formal_params(e.params))
	}
	sig_id := _build_and_check_fn_like(
		c,
		file_id,
		e.id,
		e.type_parameters,
		nil,
		e.params,
		e.return_type,
		body_block,
		body_expr,
		.Async in e.flags,
		false,
		false,
		true,
		ctx_sig,
	)
	obj_id, _ := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	sigs := [1]ct.Sig_Id{sig_id}
	_ = ct.object_freeze_members(&c.store, obj_id, nil, sigs[:])
	return obj_id
}

@(private = "file", require_results)
_filter_contextual_overloads :: proc(
	c: ^Checker,
	sigs: []ct.Sig_Id,
	req_params: int,
	from_intersection: bool = false,
) -> ct.Sig_Id {
	if len(sigs) == 0 {
		return ct.SIG_ID_NONE
	}
	if len(sigs) == 1 {
		return sigs[0]
	}
	// Filter overloads by arity (matching `tsgo`'s `getContextualCallSignature` + `getIntersectedSignatures`):
	// keep signatures whose parameter count (or rest) can accept `req_params`.
	app_buf: [32]ct.Sig_Id
	app_n := 0
	for sid in sigs {
		sig := ct.store_signature(&c.store, sid)
		if sig == nil {
			continue
		}
		if sig.has_rest || len(sig.params) >= req_params {
			if app_n < len(app_buf) {
				app_buf[app_n] = sid
				app_n += 1
			}
		}
	}
	if app_n == 1 {
		return app_buf[0]
	}
	if app_n > 1 {
		// For intersected callables (`((x: A) => R) & ((x: B) => R)` from union methods like `arr.some`),
		// ALWAYS combine into `(x: A | B) => R`!
		// For overloaded single objects, match `tsgo` `getIntersectedSignatures` (`checker.go:10403-10420`):
		// when `noImplicitAny` is enabled and all applicable overloads have identical type-parameter lists
		// (including generic overloads like `SSGParamsMiddleware` and disjoint param overloads like
		// `AddIndexNodeFactory.cloneWith`), synthesize the intersected contextual signature!
		if !from_intersection {
			if !c.opts.no_implicit_any {
				return ct.SIG_ID_NONE
			}
			if !_contextual_overloads_have_identical_tparams(c, app_buf[:app_n]) {
				return ct.SIG_ID_NONE
			}
		}
		if inter_sig, ok := _combine_union_or_inter_signatures(c, app_buf[:app_n], false); ok {
			return inter_sig
		}
		return app_buf[0]
	}
	return ct.SIG_ID_NONE
}

@(private = "file", require_results)
_contextual_overloads_have_identical_tparams :: proc(c: ^Checker, sigs: []ct.Sig_Id) -> bool {
	if len(sigs) <= 1 {
		return true
	}
	s0_ptr := ct.store_signature(&c.store, sigs[0])
	if s0_ptr == nil {
		return false
	}
	s0_tps := s0_ptr.type_params
	for i in 1 ..< len(sigs) {
		si_ptr := ct.store_signature(&c.store, sigs[i])
		if si_ptr == nil {
			return false
		}
		si_tps := si_ptr.type_params
		if len(s0_tps) != len(si_tps) {
			return false
		}
		if len(s0_tps) > 0 {
			m, m_err := ct.make_array_mapper(&c.store, si_tps, s0_tps)
			if m_err != nil {
				return false
			}
			for ti in 0 ..< len(s0_tps) {
				ca := get_type_param_constraint(c, s0_tps[ti])
				cb := get_type_param_constraint(c, si_tps[ti])
				if (ca == ct.TYPE_NONE) != (cb == ct.TYPE_NONE) {
					return false
				}
				if ca != ct.TYPE_NONE {
					cb_inst := instantiate_type(c, cb, m)
					if !is_type_identical_to(c, ca, cb_inst) {
						return false
					}
				}
			}
		}
	}
	return true
}

@(private = "file", require_results)
_pick_contextual_call_sig_from_type :: proc(
	c: ^Checker,
	t: ct.Type_Id,
	req_params: int,
) -> ct.Sig_Id {
	if h := ct.store_header(&c.store, t); h != nil && h.kind == .Object {
		if .Members_Resolved not_in h.object_flags {
			ensure_object_members_resolved(c, t)
		}
		obj := ct.store_object(&c.store, t)
		if obj == nil {
			return ct.SIG_ID_NONE
		}
		csigs := ct.object_call_sigs(&c.store, obj)
		if len(csigs) == 1 {
			if s0 := ct.store_signature(&c.store, csigs[0]); s0 != nil && (s0.has_rest || len(s0.params) >= req_params) {
				return csigs[0]
			}
			return ct.SIG_ID_NONE
		}
		if len(csigs) == 0 {
			return ct.SIG_ID_NONE
		}
		// Snapshot `csigs` only when >1 overloads exist since `_combine_union_or_inter_signatures` may grow store.
		s_stack: [32]ct.Sig_Id = ---
		s_copy, s_heap := _stack_or_heap_copy(csigs, s_stack[:], c.heap_alloc)
		defer if s_heap {
			delete(s_copy, c.heap_alloc)
		}
		return _filter_contextual_overloads(c, s_copy, req_params)
	}
	sbuf: _Sig_Buf
	defer _sig_buf_destroy(&sbuf)
	_collect_signatures_buf(c, t, false, &sbuf)
	is_inter := ct.store_kind(&c.store, t) == .Intersection
	return _filter_contextual_overloads(c, _sig_buf_slice(&sbuf), req_params, is_inter)
}

@(private = "file", require_results)
_extract_contextual_call_sig :: proc(
	c: ^Checker,
	contextual: ct.Type_Id,
	req_params: int = 0,
) -> ct.Sig_Id {
	if contextual == ct.TYPE_NONE {
		return ct.SIG_ID_NONE
	}
	h := ct.store_header(&c.store, contextual)
	if h == nil {
		return ct.SIG_ID_NONE
	}
	// O(1) single-call-signature fast path bypassing `_Sig_Buf` / `_collect_signatures_buf` for 95%+ of arrows.
	if h.kind == .Object {
		if .Members_Resolved not_in h.object_flags {
			ensure_object_members_resolved(c, contextual)
		}
		obj := ct.store_object(&c.store, contextual)
		if obj == nil {
			return ct.SIG_ID_NONE
		}
		csigs := ct.object_call_sigs(&c.store, obj)
		if len(csigs) == 1 {
			if s0 := ct.store_signature(&c.store, csigs[0]); s0 != nil && (s0.has_rest || len(s0.params) >= req_params) {
				return csigs[0]
			}
			return ct.SIG_ID_NONE
		}
		if len(csigs) == 0 {
			return ct.SIG_ID_NONE
		}
		s_stack: [32]ct.Sig_Id = ---
		s_copy, s_heap := _stack_or_heap_copy(csigs, s_stack[:], c.heap_alloc)
		defer if s_heap {
			delete(s_copy, c.heap_alloc)
		}
		return _filter_contextual_overloads(c, s_copy, req_params)
	}
	if h.kind == .Union {
		if u := ct.store_union(&c.store, contextual); u != nil && len(u.types) > 0 {
			m_stack: [16]ct.Type_Id = ---
			members, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
			defer if m_heap {
				delete(members, c.heap_alloc)
			}
			sig_buf: [32]ct.Sig_Id
			sig_n := 0
			for m in members {
				mf := ct.store_flags(&c.store, m)
				if (mf & (ct.TYPE_FLAGS_PRIMITIVE | ct.TYPE_FLAGS_NULLABLE)) != {} {
					continue
				}
				if ms := _pick_contextual_call_sig_from_type(c, m, req_params); ms != ct.SIG_ID_NONE {
					if sig_n < len(sig_buf) {
						sig_buf[sig_n] = ms
						sig_n += 1
					}
				}
			}
			if sig_n == 1 {
				return sig_buf[0]
			}
			if sig_n > 1 {
				// Match TypeScript `getContextualSignature` (`checker.ts:33239-33262`):
				// a contextual union signature exists ONLY when all constituent call signatures have
				// identical parameter lists (ignoring `this` and return types); otherwise NO contextual
				// signature can be extracted (`SIG_ID_NONE`).
				return _combine_contextual_union_signatures(c, sig_buf[:sig_n])
			}
		}
	}
	return _pick_contextual_call_sig_from_type(c, contextual, req_params)
}

// Extract the contextual type for an unannotated rest parameter starting at position `start_idx`
// (e.g. `check(...chks)` under `check(...checks: Check[]): this`, or `(...args) => ...` under `(a: string, b: number) => void`).
@(private = "file", require_results)
_extract_contextual_rest_param_type :: proc(
	c: ^Checker,
	ctx_sig: ^ct.Signature,
	start_idx: int,
) -> ct.Type_Id {
	if ctx_sig == nil || len(ctx_sig.params) == 0 {
		return ct.TYPE_NONE
	}
	n := len(ctx_sig.params)
	if ctx_sig.has_rest {
		rest_idx := n - 1
		rest_t := ctx_sig.params[rest_idx].type_id
		if start_idx == rest_idx {
			return rest_t
		}
		if start_idx > rest_idx {
			if el, is_ro, is_arr := get_array_element_type(c, rest_t); is_arr {
				return make_array_type(c, el, is_ro)
			}
			if ct.store_kind(&c.store, rest_t) == .Tuple {
				if tup := ct.store_tuple(&c.store, rest_t); tup != nil {
					skip := start_idx - rest_idx
					if skip < len(tup.elem_types) {
						return eval_tuple_type(c, tup.elem_types[skip:], tup.elem_flags[skip:], nil, tup.is_readonly)
					}
					if len(tup.elem_types) > 0 && (.Rest in tup.elem_flags[len(tup.elem_types) - 1]) {
						return make_array_type(c, tup.elem_types[len(tup.elem_types) - 1], tup.is_readonly)
					}
					return eval_tuple_type(c, nil, nil, nil, tup.is_readonly)
				}
			}
			return ct.TYPE_NONE
		}
	}
	if start_idx >= n {
		return eval_tuple_type(c, nil, nil, nil, false)
	}
	rem := n - start_idx
	elem_types, _ := make([dynamic]ct.Type_Id, 0, rem, c.heap_alloc)
	defer delete(elem_types)
	elem_flags, _ := make([dynamic]ct.Tuple_Elem_Flags, 0, rem, c.heap_alloc)
	defer delete(elem_flags)
	for i in start_idx ..< n {
		p := ctx_sig.params[i]
		if p.is_rest {
			if el, _, is_arr := get_array_element_type(c, p.type_id); is_arr {
				_, _ = append(&elem_types, el)
				_, _ = append(&elem_flags, ct.Tuple_Elem_Flags{.Rest})
			} else if ct.store_kind(&c.store, p.type_id) == .Tuple {
				if tup := ct.store_tuple(&c.store, p.type_id); tup != nil {
					for te, ti in tup.elem_types {
						_, _ = append(&elem_types, te)
						_, _ = append(&elem_flags, tup.elem_flags[ti] if ti < len(tup.elem_flags) else ct.Tuple_Elem_Flags{.Required})
					}
				}
			} else {
				_, _ = append(&elem_types, p.type_id)
				_, _ = append(&elem_flags, ct.Tuple_Elem_Flags{.Variadic})
			}
		} else {
			_, _ = append(&elem_types, p.type_id)
			_, _ = append(&elem_flags, ct.Tuple_Elem_Flags{.Optional} if p.is_optional else ct.Tuple_Elem_Flags{.Required})
		}
	}
	return eval_tuple_type(c, elem_types[:], elem_flags[:], nil, false)
}

@(private = "file", require_results)
_build_and_check_fn_like :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	decl_node: syntax.Node_Id,
	tparams_decl: ^ast.Ts_Type_Parameter_Declaration,
	this_param: ^ast.Ts_This_Parameter,
	formal_params: ^ast.Formal_Parameters,
	return_type_ann: ast.Ts_Type,
	body_block: ^ast.Function_Body,
	body_expr: ast.Expr,
	is_async: bool,
	is_gen: bool,
	is_method: bool,
	is_arrow: bool,
	ctx_sig_id: ct.Sig_Id,
	has_object_this: bool = false,
) -> ct.Sig_Id {
	save_ctor := c.in_constructor_of_class
	save_const := c.in_const_context
	c.in_constructor_of_class = binder.SYMBOL_ID_NONE
	c.in_const_context = false
	defer {
		c.in_constructor_of_class = save_ctor
		c.in_const_context = save_const
	}

	tp_stack: [8]ct.Type_Id = ---
	tparams, tp_heap := _resolve_type_param_list_buf(c, file_id, tparams_decl, tp_stack[:])
	defer if tp_heap {
		delete(tparams, c.heap_alloc)
	}

	ctx_sig: ct.Signature
	has_ctx_sig := false
	if ctx_sig_id != ct.SIG_ID_NONE {
		if s := ct.store_signature(&c.store, ctx_sig_id); s != nil {
			ctx_sig = s^
			has_ctx_sig = true
		}
	}
	// Match `tsgo` `assignContextualParameterTypes` (`checker.go:10439-10446`):
	// when a function/arrow/object-method expression has no explicit type parameters
	// and its contextual signature is generic, propagate `<A...>` onto the inferred signature!
	sig_tparams := tparams
	if len(sig_tparams) == 0 && has_ctx_sig && len(ctx_sig.type_params) > 0 {
		sig_tparams = ctx_sig.type_params
	}

	this_t := ct.TYPE_NONE
	if this_param != nil && this_param.type_annotation != nil {
		this_t = get_type_from_type_annotation(c, file_id, this_param.type_annotation)
	}

	total_params := 0
	if formal_params != nil {
		total_params = len(formal_params.items) + (1 if formal_params.rest != nil else 0)
	}
	params_stack: [8]ct.Param_Info = ---
	params_slice, params_heap := _stack_or_heap_alloc(ct.Param_Info, params_stack[:], total_params, c.heap_alloc)
	defer if params_heap {
		delete(params_slice, c.heap_alloc)
	}
	params_len := 0
	min_args: u32 = 0
	has_rest := false

	if formal_params != nil {
		for &p, i in formal_params.items {
			is_opt := (.Optional in p.flags) || (p.initializer != nil)
			if !is_opt {
				min_args += 1
			}
			pt := get_type_from_type_annotation(c, file_id, p.type_annotation)
			param_init_t := ct.TYPE_NONE
			if pt == ct.TYPE_NONE {
				if has_ctx_sig {
					if cpt, ok := _sig_param_type_at(c, &ctx_sig, i); ok {
						pt = cpt
						if p.initializer != nil {
							param_init_t = check_expr(c, file_id, p.initializer, pt)
						}
					}
				}
				if pt == ct.TYPE_NONE && p.initializer != nil {
					param_init_t = check_expr(c, file_id, p.initializer)
					pt = widen_fresh_type(c, param_init_t)
				}
				if pt == ct.TYPE_NONE {
					if c.opts.no_implicit_any {
						emit_diag(c, file_id, p.span, diag.DIAG_T_IMPLICIT_ANY, "implicit_any_param", "type annotation", "any")
					}
					pt = ct.TYPE_ANY
				}
			} else if p.initializer != nil {
				param_init_t = check_expr(c, file_id, p.initializer, pt)
				_ = check_type_assignable_to(c, param_init_t, pt, file_id, ast.expr_span(p.initializer))
			}

			// Cache parameter symbol type so references inside the body immediately see the contextual type!
			sym_id := _node_symbol(c, file_id, p.id)
			sym_pt := pt
			if (.Optional in p.flags) && p.initializer == nil && c.opts.strict_null_checks {
				sym_pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
			} else if p.initializer != nil && c.opts.strict_null_checks && param_init_t != ct.TYPE_NONE &&
				!_expr_type_includes_undefined(c, param_init_t) {
				sym_pt = _strip_undefined_type(c, sym_pt)
			}
			if sym_id != binder.SYMBOL_ID_NONE && int(sym_id) < len(c.symbol_types) {
				c.symbol_types[sym_id] = sym_pt
			} else {
				_bind_pattern_types(c, file_id, p.pattern, sym_pt, false, false)
			}
			_cache_node_type(c, file_id, p.id, sym_pt)

			pname := str.ATOM_NONE
			if bi, ok := p.pattern.(^ast.Binding_Ident); ok && bi != nil {
				pname = intern_str(c, bi.name)
			}
			if params_len < len(params_slice) {
				params_slice[params_len] = ct.Param_Info{
					name        = pname,
					type_id     = pt,
					symbol      = sym_id,
					is_optional = is_opt,
					is_rest     = false,
				}
				params_len += 1
			}
		}
		if formal_params.rest != nil {
			has_rest = true
			rt := get_type_from_type_annotation(c, file_id, formal_params.rest.type_annotation)
			if rt == ct.TYPE_NONE {
				if has_ctx_sig {
					rt = _extract_contextual_rest_param_type(c, &ctx_sig, len(formal_params.items))
				}
				if rt == ct.TYPE_NONE {
					rt = make_array_type(c, ct.TYPE_ANY, false)
				}
			}
			rsym := _node_symbol(c, file_id, formal_params.rest.id)
			if rsym != binder.SYMBOL_ID_NONE && int(rsym) < len(c.symbol_types) {
				c.symbol_types[rsym] = rt
			} else if formal_params.rest.rest != nil {
				_bind_pattern_types(c, file_id, formal_params.rest.rest.argument, rt, false, false)
			}
			_cache_node_type(c, file_id, formal_params.rest.id, rt)
			if params_len < len(params_slice) {
				params_slice[params_len] = ct.Param_Info{
					name    = str.ATOM_NONE,
					type_id = rt,
					symbol  = rsym,
					is_rest = true,
				}
				params_len += 1
			}
		}
	}
	params_view := params_slice[:params_len]

	explicit_ret := get_type_from_type_annotation(c, file_id, return_type_ann)
	pred: ct.Type_Predicate_Info
	if return_type_ann != nil {
		if tp, is_pred := return_type_ann.(^ast.Ts_Type_Predicate); is_pred && tp != nil {
			explicit_ret = ct.TYPE_VOID if tp.asserts else ct.TYPE_BOOLEAN
			pred.param_index = -1
			if tp.type_annotation != nil {
				pred.type_id = get_type_from_type_annotation(c, file_id, tp.type_annotation)
			}
			switch pn in tp.parameter_name {
			case ^ast.Ts_This_Type:
				pred.kind = .Asserts_This if tp.asserts else .This
			case ^ast.Ident_Name:
				pred.kind = .Asserts_Identifier if tp.asserts else .Identifier
				if pn != nil {
					pred.param_name = intern_str(c, pn.name)
					for p, idx in params_view {
						if p.name == pred.param_name {
							pred.param_index = i32(idx)
							break
						}
					}
				}
			}
		}
	}
	ctx_ret := ctx_sig.return_type if has_ctx_sig else ct.TYPE_NONE
	expected_ret := explicit_ret
	if expected_ret == ct.TYPE_NONE && ctx_ret != ct.TYPE_NONE && (ctx_ret != ct.TYPE_VOID || is_async) {
		expected_ret = ctx_ret
	}

	// Check body (expression arrow or block body).
	actual_ret := explicit_ret
	if body_expr != nil {
		body_ctx := expected_ret
		if is_async && body_ctx != ct.TYPE_NONE {
			body_ctx = unwrap_awaited_type(c, body_ctx)
		}
		save_async := c.in_async
		c.in_async = is_async
		expr_t := check_expr(c, file_id, body_expr, body_ctx)
		c.in_async = save_async

		if explicit_ret != ct.TYPE_NONE {
			expected_body := unwrap_awaited_type(c, explicit_ret) if is_async else explicit_ret
			check_t := unwrap_awaited_type(c, expr_t) if is_async else expr_t
			if expected_body != ct.TYPE_VOID {
				_ = check_type_assignable_to(c, check_t, expected_body, file_id, ast.expr_span(body_expr))
			}
			actual_ret = explicit_ret
		} else {
			if !_context_prefers_literal(c, body_ctx) {
				expr_t = widen_fresh_type(c, expr_t)
			}
			actual_ret = make_promise_type(c, unwrap_awaited_type(c, expr_t)) if is_async else expr_t
		}
	} else if body_block != nil {
		returns, _ := make([dynamic]ct.Type_Id, 0, 4, c.heap_alloc)
		defer delete(returns)

		save_ret := c.cur_return_type
		save_inf := c.cur_inferred_returns
		save_async := c.in_async
		save_gen := c.in_generator
		save_this := c.cur_this_type
		save_non_arrow := c.in_non_arrow_fn

		c.cur_return_type = expected_ret
		c.cur_inferred_returns = &returns if explicit_ret == ct.TYPE_NONE else nil
		c.in_async = is_async
		c.in_generator = is_gen
		if !is_arrow {
			c.in_non_arrow_fn = true
			if this_t != ct.TYPE_NONE {
				c.cur_this_type = this_t
			} else if has_ctx_sig && ctx_sig.this_param != ct.TYPE_NONE {
				c.cur_this_type = ctx_sig.this_param
			} else if is_method || has_object_this {
				if c.cur_this_type == ct.TYPE_NONE {
					c.cur_this_type = ct.TYPE_ANY
				}
			} else {
				c.cur_this_type = ct.TYPE_NONE
			}
		} else if this_t != ct.TYPE_NONE {
			c.cur_this_type = this_t
		}

		for st in body_block.statements {
			check_stmt(c, file_id, st)
		}

		c.cur_return_type = save_ret
		c.cur_inferred_returns = save_inf
		c.in_async = save_async
		c.in_generator = save_gen
		c.cur_this_type = save_this
		c.in_non_arrow_fn = save_non_arrow

		if explicit_ret != ct.TYPE_NONE {
			actual_ret = explicit_ret
			_check_missing_return(c, file_id, body_block.span, body_block.statements, explicit_ret, is_async, is_gen)
		} else {
			raw := ct.TYPE_VOID
			if len(returns) > 0 {
				u, _ := ct.make_union(&c.store, returns[:])
				if expected_ret == ct.TYPE_NONE && !c.opts.strict_null_checks && c.opts.no_implicit_any && !_is_js_file_id(c, file_id) && c.diags != nil && _tuple_has_nullish_widening(c, u) {
					emit_diag(c, file_id, body_block.span, diag.DIAG_T_IMPLICIT_ANY, "implicit_any_return", "type annotation", "")
				}
				body_ctx := expected_ret
				if is_gen && body_ctx != ct.TYPE_NONE {
					body_ctx = _unwrap_generator_type_arg_union(c, body_ctx, 1, is_async)
				} else if is_async && body_ctx != ct.TYPE_NONE {
					body_ctx = unwrap_awaited_type(c, body_ctx)
				}
				if !_context_prefers_literal(c, body_ctx) {
					raw = widen_fresh_type(c, u)
				} else {
					raw = u
				}
			} else if !is_gen && stmt_list_terminates_with_flow(c, file_id, body_block.statements) {
				raw = ct.TYPE_NEVER
			}
			if is_gen {
				actual_ret = _infer_generator_return_type(c, file_id, body_block.statements, raw, is_async, expected_ret)
			} else if is_async {
				actual_ret = make_promise_type(c, unwrap_awaited_type(c, raw))
			} else {
				actual_ret = raw
			}
		}
	} else if actual_ret == ct.TYPE_NONE {
		actual_ret = ct.TYPE_VOID
	}

	// Propagate contextual `asserts` type predicate onto unannotated void/never arrows/functions
	// (e.g. `const assertStr: (x: unknown) => asserts x is string = (x) => { if (...) throw ...; }`).
	if return_type_ann == nil && has_ctx_sig && pred.kind == .None &&
		(ctx_sig.predicate.kind == .Asserts_Identifier || ctx_sig.predicate.kind == .Asserts_This) &&
		(actual_ret == ct.TYPE_VOID || actual_ret == ct.TYPE_NEVER) {
		pred = ctx_sig.predicate
		if pred.kind == .Asserts_Identifier && pred.param_index >= 0 && int(pred.param_index) < len(params_view) {
			pred.param_name = params_view[pred.param_index].name
		}
	}

	// TS 5.5 inferred type predicates for unannotated arrow/function expressions returning
	// a single boolean narrowing expression (e.g. `items.filter(x => typeof x === "string")`).
	if return_type_ann == nil && !is_async && !is_gen && pred.kind == .None && len(params_view) > 0 {
		pred = infer_type_predicate_from_expr(c, file_id, params_view, body_expr, body_block, actual_ret)
	}

	sig_id, _ := ct.store_add_signature(&c.store, ct.Signature{
		type_params   = sig_tparams,
		params        = params_view,
		decl          = binder.Node_Ref{file = file_id, node = decl_node},
		predicate     = pred,
		this_param    = this_t,
		return_type   = actual_ret,
		min_arg_count = min_args,
		has_rest      = has_rest,
		is_method     = is_method,
	})
	return sig_id
}

@(private = "file", require_results)
_expr_type_includes_undefined :: proc(c: ^Checker, t: ct.Type_Id) -> bool {
	if t == ct.TYPE_UNDEFINED {
		return true
	}
	if ct.store_kind(&c.store, t) == .Union {
		if u := ct.store_union(&c.store, t); u != nil {
			for m in u.types {
				if m == ct.TYPE_UNDEFINED {
					return true
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
_get_target_elaboration_prop_type :: proc(c: ^Checker, target: ct.Type_Id, prop: str.Atom, depth: int = 0) -> ct.Type_Id {
	if target == ct.TYPE_NONE || prop == str.ATOM_NONE || depth >= 6 {
		return ct.TYPE_NONE
	}
	if ct.store_kind(&c.store, target) == .Union {
		u := ct.store_union(&c.store, target)
		if u == nil || len(u.types) == 0 {
			return ct.TYPE_NONE
		}
		u_stack: [16]ct.Type_Id = ---
		u_copy, u_heap := _stack_or_heap_copy(u.types, u_stack[:], c.heap_alloc)
		defer if u_heap {
			delete(u_copy, c.heap_alloc)
		}
		found_stack: [16]ct.Type_Id = ---
		found_buf, found_heap := _stack_or_heap_alloc(ct.Type_Id, found_stack[:], len(u_copy), c.heap_alloc)
		defer if found_heap {
			delete(found_buf, c.heap_alloc)
		}
		found_len := 0
		for m in u_copy {
			if pt := _get_target_elaboration_prop_type(c, m, prop, depth + 1); pt != ct.TYPE_NONE {
				if found_len < len(found_buf) {
					found_buf[found_len] = pt
					found_len += 1
				}
			}
		}
		if found_len == 0 {
			return ct.TYPE_NONE
		}
		if found_len == 1 {
			return found_buf[0]
		}
		res, _ := ct.make_union(&c.store, found_buf[:found_len])
		return res
	}
	if p, ok := get_property_of_type(c, target, prop); ok {
		pt := p.type_id
		if (.Optional in p.flags) && c.opts.strict_null_checks {
			pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
		}
		return pt
	}
	return _get_contextual_property_type(c, target, prop, depth + 1)
}

@(private = "package")
_check_assignable_with_obj_elaboration :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	expr: ast.Expr,
	source, target: ct.Type_Id,
	fallback_span: sp.Span,
	diag_code: diag.Diag_Code = diag.DIAG_T_TYPE_NOT_ASSIGNABLE,
) -> bool {
	if c == nil {
		return true
	}
	if _relate_entry(c, source, target, .Assignable, true) != .False {
		return true
	}
	m := c.relater.mismatch
	if !m.excess_prop && !m.missing_prop && !m.weak_type && expr != nil {
		if obj_e, is_obj := ast.expr_without_parens(expr).(^ast.Object_Expr); is_obj && obj_e != nil {
			emitted_any := false
			for prop in obj_e.properties {
				pk, is_pk := prop.(^ast.Object_Property)
				if !is_pk || pk == nil {
					continue
				}
				key_atom, key_ok := _property_key_atom(c, file_id, ast.object_property_key(pk), .Computed in pk.flags)
				if !key_ok {
					continue
				}
				sp_info, has_sp := get_property_of_type(c, source, key_atom)
				if !has_sp {
					continue
				}
				tp_t := _get_target_elaboration_prop_type(c, target, key_atom)
				if tp_t == ct.TYPE_NONE {
					continue
				}
				if !is_type_assignable_to(c, sp_info.type_id, tp_t) {
					_ = check_type_assignable_to(c, sp_info.type_id, tp_t, file_id, pk.span, diag_code)
					emitted_any = true
				}
			}
			if emitted_any {
				return false
			}
		}
	}
	_emit_assign_mismatch(c, source, target, m, file_id, fallback_span, diag_code)
	return false
}

@(private = "file", require_results)
_check_class_expr :: proc(c: ^Checker, file_id: binder.File_Id, cls: ^ast.Class_Node) -> ct.Type_Id {
	if cls == nil {
		return ct.TYPE_ERROR
	}
	check_class_node(c, file_id, cls)
	if sym := _node_symbol(c, file_id, cls.id); sym != binder.SYMBOL_ID_NONE {
		return get_type_of_symbol(c, sym)
	}
	return ct.TYPE_ANY
}

@(private = "file", require_results)
_check_type_assertion :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	expr: ast.Expr,
	tn: ast.Ts_Type,
	span: sp.Span,
	contextual: ct.Type_Id = ct.TYPE_NONE,
) -> ct.Type_Id {
	// Intercept `as const` / `<const>`!
	// Match TypeScript `getContextualType` (`checker.ts:32814`): pass outer `contextual` through
	// `as const` so `[1, 2, 3] as const satisfies unknown[]` knows its mutable array context!
	if is_const_type_reference(tn) {
		save_const := c.in_const_context
		c.in_const_context = true
		res := check_expr(c, file_id, expr, contextual)
		c.in_const_context = save_const
		return ct.get_regular_type(&c.store, res)
	}

	target_t := get_type_from_type_node(c, file_id, tn)
	tf := ct.store_flags(&c.store, target_t)
	ctx_t := ct.TYPE_NONE
	if (tf & ct.Type_Flags{.Any, .Unknown, .Never, .Error_Flag}) == {} && _expr_needs_contextual_type(expr) {
		ctx_t = target_t
	}
	expr_t := check_expr(c, file_id, expr, ctx_t)

	// Allow any assertion involving `any`, `unknown`, `never`, or `error`, OR when either direction overlaps!
	ef := ct.store_flags(&c.store, expr_t)
	permissive := (ef & ct.Type_Flags{.Any, .Unknown, .Never, .Error_Flag}) != {} ||
		(tf & ct.Type_Flags{.Any, .Unknown, .Never, .Error_Flag}) != {}
	if !permissive {
		if !_is_assertion_comparable(c, expr_t, target_t) {
			emit_assign_error(
				c,
				file_id,
				span,
				diag.DIAG_T_INVALID_ASSERTION,
				expr_t,
				target_t,
				"invalid_type_assertion",
				"conversion may be a mistake; convert to 'unknown' first if intentional",
			)
		}
	}
	return target_t
}

// Convert literal types to their base primitives for assertion comparability, matching
// TypeScript `checkAssertionDeferred` (`getBaseTypeOfLiteralType`).
@(private = "file", require_results)
_base_type_of_literal_for_assertion :: proc(c: ^Checker, id: ct.Type_Id, depth: int = 0) -> ct.Type_Id {
	if id == ct.TYPE_NONE || depth >= 8 {
		return id
	}
	f := ct.store_flags(&c.store, id)
	if (f & ct.Type_Flags{.String_Literal, .Template_Literal, .String_Mapping}) != {} {
		return ct.TYPE_STRING
	}
	if .Number_Literal in f {
		return ct.TYPE_NUMBER
	}
	if .BigInt_Literal in f {
		return ct.TYPE_BIGINT
	}
	if .Boolean_Literal in f {
		return ct.TYPE_BOOLEAN
	}
	if ct.store_kind(&c.store, id) == .Union {
		if u := ct.store_union(&c.store, id); u != nil && len(u.types) > 0 {
			u_stack: [16]ct.Type_Id = ---
			u_copy, u_heap := _stack_or_heap_copy(u.types, u_stack[:], c.heap_alloc)
			defer if u_heap {
				delete(u_copy, c.heap_alloc)
			}
			out_stack: [16]ct.Type_Id = ---
			out, out_heap := _stack_or_heap_alloc(ct.Type_Id, out_stack[:], len(u_copy), c.heap_alloc)
			defer if out_heap {
				delete(out, c.heap_alloc)
			}
			changed := false
			for m, i in u_copy {
				bm := _base_type_of_literal_for_assertion(c, m, depth + 1)
				out[i] = bm
				if bm != m {
					changed = true
				}
			}
			if changed {
				res, _ := ct.make_union(&c.store, out)
				return res
			}
		}
	}
	return id
}

@(private = "file", require_results)
_type_has_any_signatures :: proc(c: ^Checker, id: ct.Type_Id) -> bool {
	sbuf: _Sig_Buf
	_collect_signatures_buf(c, id, false, &sbuf)
	has_call := len(_sig_buf_slice(&sbuf)) > 0
	_sig_buf_destroy(&sbuf)
	if has_call {
		return true
	}
	cbuf: _Sig_Buf
	_collect_signatures_buf(c, id, true, &cbuf)
	has_ctor := len(_sig_buf_slice(&cbuf)) > 0
	_sig_buf_destroy(&cbuf)
	return has_ctor
}

@(private = "file", require_results)
_sigs_have_comparable_pair :: proc(c: ^Checker, src_sigs, tgt_sigs: []ct.Sig_Id) -> bool {
	s_stack: [8]ct.Sig_Id = ---
	t_stack: [8]ct.Sig_Id = ---
	s_copy, s_heap := _stack_or_heap_copy(src_sigs, s_stack[:], c.heap_alloc)
	defer if s_heap {
		delete(s_copy, c.heap_alloc)
	}
	t_copy, t_heap := _stack_or_heap_copy(tgt_sigs, t_stack[:], c.heap_alloc)
	defer if t_heap {
		delete(t_copy, c.heap_alloc)
	}
	for ts in t_copy {
		matched := false
		for ss in s_copy {
			if _relate_signatures(c, ss, ts, .Comparable) != .False ||
				_relate_signatures(c, ts, ss, .Comparable) != .False {
				matched = true
				break
			}
		}
		if !matched {
			return false
		}
	}
	return true
}

// TypeScript `comparableRelation` skips optional-vs-required mismatch on object properties
// (`propertyRelatedTo(..., skipOptional = true)` in `relater.go:4291`).
@(private = "file", require_results)
_is_object_comparable_skip_optional :: proc(c: ^Checker, source, target: ct.Type_Id, depth: int = 0) -> bool {
	if depth >= 6 || source == ct.TYPE_NONE || target == ct.TYPE_NONE {
		return false
	}
	if ct.store_kind(&c.store, source) == .Union {
		if u := ct.store_union(&c.store, source); u != nil {
			u_stack: [16]ct.Type_Id = ---
			u_copy, u_heap := _stack_or_heap_copy(u.types, u_stack[:], c.heap_alloc)
			defer if u_heap {
				delete(u_copy, c.heap_alloc)
			}
			for m in u_copy {
				if _is_object_comparable_skip_optional(c, m, target, depth + 1) {
					return true
				}
			}
		}
		return false
	}
	if ct.store_kind(&c.store, target) == .Union {
		if u := ct.store_union(&c.store, target); u != nil {
			u_stack: [16]ct.Type_Id = ---
			u_copy, u_heap := _stack_or_heap_copy(u.types, u_stack[:], c.heap_alloc)
			defer if u_heap {
				delete(u_copy, c.heap_alloc)
			}
			for m in u_copy {
				if _is_object_comparable_skip_optional(c, source, m, depth + 1) {
					return true
				}
			}
		}
		return false
	}
	if ct.store_kind(&c.store, source) != .Object || ct.store_kind(&c.store, target) != .Object {
		return false
	}
	ensure_object_members_resolved(c, source)
	ensure_object_members_resolved(c, target)
	tobj := ct.store_object(&c.store, target)
	sobj := ct.store_object(&c.store, source)
	if tobj == nil || sobj == nil || len(ct.object_props(&c.store, tobj)) == 0 {
		return false
	}
	if tcalls := ct.object_call_sigs(&c.store, tobj); len(tcalls) > 0 {
		scalls := ct.object_call_sigs(&c.store, sobj)
		if len(scalls) == 0 {
			return false
		}
		if !_sigs_have_comparable_pair(c, scalls, tcalls) {
			return false
		}
		tobj = ct.store_object(&c.store, target)
		sobj = ct.store_object(&c.store, source)
		if tobj == nil || sobj == nil {
			return false
		}
	}
	if tctors := ct.object_construct_sigs(&c.store, tobj); len(tctors) > 0 {
		sctors := ct.object_construct_sigs(&c.store, sobj)
		if len(sctors) == 0 {
			return false
		}
		if !_sigs_have_comparable_pair(c, sctors, tctors) {
			return false
		}
		tobj = ct.store_object(&c.store, target)
		sobj = ct.store_object(&c.store, source)
		if tobj == nil || sobj == nil {
			return false
		}
	}

	t_prop_count := len(ct.object_props(&c.store, tobj))
	has_required := false
	has_common := false
	for i in 0 ..< t_prop_count {
		tp := ct.object_props(&c.store, ct.store_object(&c.store, target))[i]
		if .Optional not_in tp.flags {
			has_required = true
		}
		sobj_cur := ct.store_object(&c.store, source)
		sp_ptr, found := ct.object_find_prop(&c.store, sobj_cur, tp.name)
		if !found {
			if .Optional in tp.flags {
				continue
			}
			if (.Private not_in tp.flags) && (.Protected not_in tp.flags) {
				if idx_val, has_idx := get_index_value_of_type(c, source, ct.TYPE_STRING); has_idx {
					if is_type_comparable_to(c, idx_val, tp.type_id) {
						has_common = true
						continue
					}
				}
			}
			return false
		}
		sp_info := sp_ptr^
		is_non_public := (.Private in tp.flags) || (.Protected in tp.flags) || (.Private in sp_info.flags) || (.Protected in sp_info.flags)
		if is_non_public {
			if sp_info.symbol == binder.SYMBOL_ID_NONE || tp.symbol == binder.SYMBOL_ID_NONE ||
				binder.get_canonical_symbol(c.pb, sp_info.symbol) != binder.get_canonical_symbol(c.pb, tp.symbol) {
				return false
			}
		}
		has_common = true
		sp_t := sp_info.type_id
		if (.Optional in sp_info.flags) && c.opts.strict_null_checks {
			sp_t, _ = ct.make_union2(&c.store, sp_t, ct.TYPE_UNDEFINED)
		}
		tp_t := tp.type_id
		if (.Optional in tp.flags) && c.opts.strict_null_checks {
			tp_t, _ = ct.make_union2(&c.store, tp_t, ct.TYPE_UNDEFINED)
		}
		if is_non_public {
			if !is_type_assignable_to(c, sp_t, tp_t) {
				return false
			}
		} else if !is_type_comparable_to(c, sp_t, tp_t) &&
			!is_type_comparable_to(c, tp_t, sp_t) {
			return false
		}
	}
	// Weak target type (all optional props, no sigs/index): require at least one common property.
	if !has_required && !has_common {
		return false
	}
	return true
}

@(private = "file", require_results)
_is_assertion_comparable :: proc(c: ^Checker, expr_t, target_t: ct.Type_Id) -> bool {
	base_expr := _base_type_of_literal_for_assertion(c, expr_t)
	reg_expr := ct.get_regular_type(&c.store, base_expr)
	if is_type_comparable_to(c, reg_expr, target_t) || is_type_comparable_to(c, target_t, reg_expr) {
		return true
	}
	// Global `Function` overlaps with any callable or constructable type (e.g. `fn as Context<T>`).
	if (_is_untyped_function_type(c, reg_expr) && _type_has_any_signatures(c, target_t)) ||
		(_is_untyped_function_type(c, target_t) && _type_has_any_signatures(c, reg_expr)) {
		return true
	}
	// Object comparability with `skipOptional = true` (matches TS `comparableRelation`).
	if _is_object_comparable_skip_optional(c, reg_expr, target_t) ||
		_is_object_comparable_skip_optional(c, target_t, reg_expr) {
		return true
	}
	return false
}

@(private = "file", require_results)
_check_instantiation_expr :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Ts_Instantiation_Expr,
) -> ct.Type_Id {
	base_t := check_expr(c, file_id, e.expression)
	if base_t == ct.TYPE_ANY || base_t == ct.TYPE_ERROR {
		return base_t
	}
	sbuf: _Sig_Buf
	defer _sig_buf_destroy(&sbuf)
	_collect_signatures_buf(c, base_t, false, &sbuf)
	is_ctor := false
	if len(_sig_buf_slice(&sbuf)) == 0 {
		_collect_signatures_buf(c, base_t, true, &sbuf)
		is_ctor = true
	}
	sigs := _sig_buf_slice(&sbuf)
	generic_sid := ct.SIG_ID_NONE
	for sid in sigs {
		if s := ct.store_signature(&c.store, sid); s != nil && len(s.type_params) > 0 {
			generic_sid = sid
			break
		}
	}
	if generic_sid == ct.SIG_ID_NONE {
		emit_diag(c, file_id, e.span, diag.DIAG_T_TYPE_ARG_COUNT, "type_not_generic", "0 type arguments", type_string(c, base_t))
		return ct.TYPE_ERROR
	}
	sig := ct.store_signature(&c.store, generic_sid)
	tp_stack: [8]ct.Type_Id = ---
	tparams, tp_heap := _stack_or_heap_copy(sig.type_params, tp_stack[:], c.heap_alloc)
	defer if tp_heap {
		delete(tparams, c.heap_alloc)
	}

	ta_stack: [8]ct.Type_Id = ---
	targs, ta_heap, ok := _resolve_and_check_type_args_buf(c, file_id, e.span, tparams, e.type_arguments, ta_stack[:])
	defer if ta_heap {
		delete(targs, c.heap_alloc)
	}
	if !ok {
		return ct.TYPE_ERROR
	}
	mapper, _ := ct.make_array_mapper(&c.store, tparams, targs)
	inst_sig := instantiate_signature(c, generic_sid, mapper, true)
	obj_id, _ := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	sigs_arr := [1]ct.Sig_Id{inst_sig}
	if is_ctor {
		_ = ct.object_freeze_members(&c.store, obj_id, nil, nil, sigs_arr[:])
	} else {
		_ = ct.object_freeze_members(&c.store, obj_id, nil, sigs_arr[:])
	}
	return obj_id
}

// =============================================================================
// Phase 4B: `ThisType<T>` Extraction & Explicit `this` Call Context Checking
// =============================================================================

// Extract the contextual `this` type `U` from any `ThisType<U>` marker embedded in `ctx`
// (including intersections like `{ m(): number } & ThisType<{ x: number }>` and unions).
@(private = "file", require_results)
_extract_contextual_this_type :: proc(c: ^Checker, ctx: ct.Type_Id, depth: int = 0) -> ct.Type_Id {
	if ctx == ct.TYPE_NONE || depth >= 8 {
		return ct.TYPE_NONE
	}
	h := ct.store_header(&c.store, ctx)
	if h == nil {
		return ct.TYPE_NONE
	}
	#partial switch h.kind {
	case .Object:
		if .Reference in h.object_flags {
			obj := ct.store_object(&c.store, ctx)
			targs := ct.object_type_args(&c.store, obj)
			if obj != nil && len(targs) == 1 {
				_ensure_globals_cached(c)
				if (c.global_this_type_sym != binder.SYMBOL_ID_NONE && h.symbol == c.global_this_type_sym) ||
					obj.name == c.atom_this_type {
					return targs[0]
				}
			}
		}
	case .Intersection:
		inter := ct.store_intersection(&c.store, ctx)
		if inter == nil || len(inter.types) == 0 {
			return ct.TYPE_NONE
		}
		found: [dynamic; 4]ct.Type_Id
		for m in inter.types {
			if u := _extract_contextual_this_type(c, m, depth + 1); u != ct.TYPE_NONE {
				if len(found) < cap(found) {
					append(&found, u)
				}
			}
		}
		if len(found) == 1 {
			return found[0]
		}
		if len(found) > 1 {
			res, _ := ct.make_intersection(&c.store, found[:])
			return res
		}
	case .Union:
		u := ct.store_union(&c.store, ctx)
		if u == nil || len(u.types) == 0 {
			return ct.TYPE_NONE
		}
		u_types := u.types
		found: [dynamic; 4]ct.Type_Id
		for m in u_types {
			if (ct.store_flags(&c.store, m) & ct.TYPE_FLAGS_NULLABLE) != {} {
				continue
			}
			if sub := _extract_contextual_this_type(c, m, depth + 1); sub != ct.TYPE_NONE {
				if len(found) < cap(found) {
					append(&found, sub)
				}
			}
		}
		if len(found) == 1 {
			return found[0]
		}
		if len(found) > 1 {
			res, _ := ct.make_union(&c.store, found[:])
			return res
		}
	}
	return ct.TYPE_NONE
}

@(private = "file", require_results)
_check_call_this_context :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Call_Expr,
	sigs: []ct.Sig_Id,
) -> (receiver_t: ct.Type_Id, this_ok: bool) {
	if len(sigs) == 0 {
		return ct.TYPE_NONE, true
	}
	any_has_this := false
	all_have_this := true
	for sid in sigs {
		sig := ct.store_signature(&c.store, sid)
		if sig != nil && sig.this_param != ct.TYPE_NONE {
			any_has_this = true
		} else {
			all_have_this = false
		}
	}
	if !any_has_this {
		return ct.TYPE_NONE, true
	}

	receiver_t = _extract_call_receiver_type(c, file_id, e.callee)
	if !all_have_this || c.diags == nil {
		return receiver_t, true
	}

	first_this := ct.TYPE_NONE
	for sid in sigs {
		sig := ct.store_signature(&c.store, sid)
		if sig == nil || sig.this_param == ct.TYPE_NONE {
			return receiver_t, true
		}
		eff_this := sig.this_param
		if len(sig.type_params) > 0 {
			// Erase method-local generic type parameters on `this: ReadonlyArray<T>` to their
			// constraint (or `unknown`) so uninstantiated `T` never causes false `this_context_mismatch`!
			tp_stack: [8]ct.Type_Id = ---
			dst_stack: [8]ct.Type_Id = ---
			tp_snap, tp_heap := _stack_or_heap_copy(sig.type_params, tp_stack[:], c.heap_alloc)
			dst_buf, dst_heap := _stack_or_heap_alloc(ct.Type_Id, dst_stack[:], len(tp_snap), c.heap_alloc)
			defer {
				if tp_heap { delete(tp_snap, c.heap_alloc) }
				if dst_heap { delete(dst_buf, c.heap_alloc) }
			}
			for tp, ti in tp_snap {
				con := get_type_param_constraint(c, tp)
				dst_buf[ti] = con if (con != ct.TYPE_NONE && con != tp) else ct.TYPE_UNKNOWN
			}
			if mapper, merr := ct.make_array_mapper(&c.store, tp_snap, dst_buf); merr == nil {
				eff_this = instantiate_type(c, eff_this, mapper)
			}
		}
		if first_this == ct.TYPE_NONE {
			first_this = eff_this
		}
		if _is_receiver_compatible_with_this_param(c, receiver_t, eff_this) {
			return receiver_t, true
		}
	}

	if first_this != ct.TYPE_NONE {
		emit_assign_error(
			c,
			file_id,
			e.span,
			diag.DIAG_T_THIS_CONTEXT,
			receiver_t,
			first_this,
			"this_context_mismatch",
			"the 'this' context of call is not assignable to signature's 'this' parameter",
		)
		return receiver_t, false
	}
	return receiver_t, true
}

@(private = "package", require_results)
_extract_call_receiver_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	callee: ast.Expr,
) -> ct.Type_Id {
	cur := callee
	for cur != nil {
		#partial switch e in cur {
		case ^ast.Paren_Expr:
			cur = e.expression if e != nil else nil
		case ^ast.Ts_Non_Null_Expr:
			cur = e.expression if e != nil else nil
		case ^ast.Chain_Expr:
			if e != nil {
				#partial switch ce in e.expression {
				case ^ast.Static_Member_Expr:
					cur = ce
				case ^ast.Computed_Member_Expr:
					cur = ce
				case ^ast.Private_Field_Expr:
					cur = ce
				case ^ast.Ts_Non_Null_Expr:
					cur = ce
				case:
					return ct.TYPE_VOID
				}
				continue
			}
			return ct.TYPE_VOID
		case ^ast.Static_Member_Expr:
			if e != nil {
				return _receiver_obj_type(c, file_id, e.object, e.optional)
			}
			return ct.TYPE_VOID
		case ^ast.Computed_Member_Expr:
			if e != nil {
				return _receiver_obj_type(c, file_id, e.object, e.optional)
			}
			return ct.TYPE_VOID
		case ^ast.Private_Field_Expr:
			if e != nil {
				return _receiver_obj_type(c, file_id, e.object, e.optional)
			}
			return ct.TYPE_VOID
		case:
			// Unbound function call (`fn(...)`, `const f = obj.m; f()`): `this` context is `void`.
			return ct.TYPE_VOID
		}
	}
	return ct.TYPE_VOID
}

@(private = "file", require_results)
_receiver_obj_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	obj_expr: ast.Expr,
	is_opt: bool,
) -> ct.Type_Id {
	if obj_expr == nil {
		return ct.TYPE_VOID
	}
	if _, is_super := ast.expr_without_parens(obj_expr).(^ast.Super_Expr); is_super {
		return c.cur_this_type if c.cur_this_type != ct.TYPE_NONE else ct.TYPE_ANY
	}
	t := _get_cached_node_type(c, file_id, ast.expr_id(obj_expr))
	if t == ct.TYPE_NONE {
		t = check_expr(c, file_id, obj_expr)
	}
	if is_opt && c.opts.strict_null_checks {
		nn, _ := ct.get_non_nullable_type(&c.store, t)
		return nn
	}
	return t
}

@(private = "package", require_results)
_is_receiver_compatible_with_this_param :: proc(
	c: ^Checker,
	receiver_t, this_param: ct.Type_Id,
) -> bool {
	if receiver_t == ct.TYPE_NONE || receiver_t == ct.TYPE_ANY || receiver_t == ct.TYPE_ERROR {
		return true
	}
	if this_param == ct.TYPE_NONE || this_param == ct.TYPE_ANY ||
		this_param == ct.TYPE_UNKNOWN || this_param == ct.TYPE_VOID {
		return true
	}
	if (ct.store_flags(&c.store, this_param) & ct.TYPE_FLAGS_INSTANTIABLE) != {} {
		if ct.store_kind(&c.store, this_param) == .Type_Parameter {
			if con := get_type_param_constraint(c, this_param); con != ct.TYPE_NONE {
				return is_type_assignable_to(c, receiver_t, con)
			}
		}
		return true
	}
	return is_type_assignable_to(c, receiver_t, this_param)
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
		if op == nil || !c.opts.strict_null_checks {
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
			if .Optional not_in prop.flags {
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
		if op == nil || !c.opts.strict_null_checks {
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
		if lit_ptr := ct.store_literal(&c.store, idx_t); lit_ptr != nil && lit_ptr.kind == .String {
			lit_atom := lit_ptr.str_atom
			lit_raw := lit_ptr.raw_text
			if prop, found := get_property_of_type(c, eff_obj, lit_atom); found {
				if .Optional not_in prop.flags {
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

// TS2775: Assertions require every name in the call target to be declared with an explicit type annotation.
@(private = "file")
_check_assertion_call_explicit_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Call_Expr,
	sigs: []ct.Sig_Id,
) {
	if c == nil || c.diags == nil || e == nil || len(sigs) == 0 {
		return
	}
	has_asserts := false
	for sid in sigs {
		if sig := ct.store_signature(&c.store, sid); sig != nil {
			if sig.predicate.kind == .Asserts_Identifier || sig.predicate.kind == .Asserts_This {
				has_asserts = true
				break
			}
		}
	}
	if !has_asserts {
		return
	}
	if !_callee_has_explicit_type_annotation(c, file_id, e.callee) {
		emit_diag(
			c,
			file_id,
			e.span,
			diag.DIAG_T_TYPE_PREDICATE_ASSIGN,
			"assertion_requires_explicit_type",
			"explicit type annotation",
			"inferred assertion function",
			"assertions require every name in the call target to be declared with an explicit type annotation",
		)
	}
}

@(private = "file", require_results)
_callee_has_explicit_type_annotation :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	callee: ast.Expr,
) -> bool {
	if callee == nil {
		return true
	}
	cur := ast.expr_without_parens(callee)
	#partial switch n in cur {
	case ^ast.Ts_Non_Null_Expr:
		return n == nil || _callee_has_explicit_type_annotation(c, file_id, n.expression)
	case ^ast.Static_Member_Expr:
		if n == nil {
			return true
		}
		return _callee_has_explicit_type_annotation(c, file_id, n.object)
	case ^ast.Ident_Ref:
		if n == nil {
			return true
		}
		atom, in_pb := lookup_pb_atom(c, n.name)
		if !in_pb {
			return true
		}
		sym_id := binder.resolve_name(c.pb, file_id, n.id, atom, binder.SYMBOL_VALUE_MASK | {.Alias})
		if sym_id == binder.SYMBOL_ID_NONE {
			return true
		}
		if resolved, r_ok := _resolve_alias(c, sym_id); r_ok {
			sym_id = resolved
		}
		sym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, sym_id))
		if sym == nil {
			return true
		}
		// Function declarations, classes, namespaces, enums, and methods are inherently explicitly declared.
		if (sym.flags & {.Function, .Class, .Method, .Value_Module, .Namespace_Module, .Regular_Enum, .Const_Enum}) != {} {
			return true
		}
		decl_ref := sym.value_declaration
		if decl_ref == binder.NODE_REF_NONE && binder.symbol_has_decls(sym) {
			decl_ref = sym.first_decl
		}
		if decl_ref == binder.NODE_REF_NONE {
			return true
		}
		df := binder.get_file(c.pb, decl_ref.file)
		if df == nil || int(decl_ref.node) >= len(df.nodes) {
			return true
		}
		#partial switch d in df.nodes[decl_ref.node] {
		case ^ast.Variable_Declarator:
			return d == nil || d.type_annotation != nil
		case ^ast.Formal_Parameter:
			return d == nil || d.type_annotation != nil
		case ^ast.Property_Definition:
			return d == nil || d.type_annotation != nil
		}
	}
	return true
}

@(private = "file", require_results)
_is_symbol_constructor_call :: proc "contextless" (e: ^ast.Call_Expr) -> bool {
	if e == nil || e.callee == nil {
		return false
	}
	callee := ast.expr_without_parens(e.callee)
	#partial switch n in callee {
	case ^ast.Ident_Ref:
		return n != nil && n.name == "Symbol"
	case ^ast.Static_Member_Expr:
		if n != nil && n.property.name == "for" {
			if obj, ok := ast.expr_without_parens(n.object).(^ast.Ident_Ref); ok && obj != nil {
				return obj.name == "Symbol"
			}
		}
	}
	return false
}

// Synthesize a `Unique_Symbol` type for `Symbol(...)` / `Symbol.for(...)` calls when:
//   1. Contextually typed by an explicit `unique symbol` annotation (`const TAG: unique symbol = Symbol('tag')`), OR
//   2. Directly initializing an unannotated `const` variable or `readonly` class property (`const TAG = Symbol('tag')`).
@(private = "file", require_results)
_maybe_synthesize_unique_symbol_call :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Call_Expr,
) -> ct.Type_Id {
	if c.contextual_type != ct.TYPE_NONE {
		if ct.store_kind(&c.store, c.contextual_type) == .Unique_Symbol {
			return c.contextual_type
		}
		return ct.TYPE_ES_SYMBOL
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || int(e.id) >= len(f.parents) {
		return ct.TYPE_ES_SYMBOL
	}
	par_id := f.parents[e.id]
	if par_id == syntax.NODE_ID_NONE || int(par_id) >= len(f.nodes) {
		return ct.TYPE_ES_SYMBOL
	}
	#partial switch par in f.nodes[par_id] {
	case ^ast.Variable_Declarator:
		if par != nil && par.kind == .Const && par.type_annotation == nil {
			sym_id := _node_symbol(c, file_id, par.id)
			name := str.ATOM_NONE
			if sym := binder.get_symbol(c.pb, sym_id); sym != nil {
				name = sym.name
			}
			if us, err := ct.make_unique_symbol(&c.store, name, sym_id); err == nil {
				return us
			}
		}
	case ^ast.Property_Definition:
		if par != nil && (.Readonly in par.flags) && par.type_annotation == nil {
			sym_id := _node_symbol(c, file_id, par.id)
			name := str.ATOM_NONE
			if sym := binder.get_symbol(c.pb, sym_id); sym != nil {
				name = sym.name
			}
			if us, err := ct.make_unique_symbol(&c.store, name, sym_id); err == nil {
				return us
			}
		}
	}
	return ct.TYPE_ES_SYMBOL
}

@(private = "file", require_results)
_unique_symbol_prop_atom :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	idx_t: ct.Type_Id,
	idx_expr: ast.Expr,
) -> str.Atom {
	// Canonical unique symbol property key atom (`\x00__sym#<type_id>`) — matches
	// `type_node.odin`, `symbols.odin`, `flow.odin`, and `algebra.odin` on both reads and writes!
	if ct.store_kind(&c.store, idx_t) == .Unique_Symbol {
		if atom := _unique_symbol_key_atom(c, idx_t); atom != str.ATOM_NONE {
			return atom
		}
	}
	if idx_expr != nil {
		#partial switch k in ast.expr_without_parens(idx_expr) {
		case ^ast.Ident_Ref:
			if atom, ok := _property_key_atom(c, file_id, k, true); ok && atom != str.ATOM_NONE {
				return atom
			}
		case ^ast.Static_Member_Expr:
			if atom, ok := _property_key_atom(c, file_id, k, true); ok && atom != str.ATOM_NONE {
				return atom
			}
		}
	}
	return str.ATOM_NONE
}

// =============================================================================
// Logical Assignment Truthy/Falsy Helpers & Untyped `Function` Callability
// =============================================================================

@(private = "file", require_results)
_type_can_be_falsy :: proc(c: ^Checker, id: ct.Type_Id, depth: int = 0) -> bool {
	if id == ct.TYPE_NONE || depth >= 8 {
		return true
	}
	if ct.is_falsy_type(&c.store, id) {
		return true
	}
	f := ct.store_flags(&c.store, id)
	if (f & ct.Type_Flags{.Any, .Unknown, .Error_Flag, .Void, .Boolean, .String, .Number, .BigInt, .Type_Parameter, .Template_Literal, .String_Mapping, .Conditional, .Indexed_Access, .Substitution}) != {} {
		return true
	}
	if ct.store_kind(&c.store, id) == .Union {
		if u := ct.store_union(&c.store, id); u != nil {
			for m in u.types {
				if _type_can_be_falsy(c, m, depth + 1) {
					return true
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
_remove_definitely_falsy_types :: proc(c: ^Checker, id: ct.Type_Id, depth: int = 0) -> ct.Type_Id {
	if id == ct.TYPE_NONE || depth >= 8 {
		return id
	}
	if id == ct.TYPE_VOID || ct.is_falsy_type(&c.store, id) {
		return ct.TYPE_NEVER
	}
	f := ct.store_flags(&c.store, id)
	if .Boolean in f {
		return ct.TYPE_TRUE
	}
	if ct.store_kind(&c.store, id) == .Union {
		if u := ct.store_union(&c.store, id); u != nil && len(u.types) > 0 {
			u_stack: [16]ct.Type_Id = ---
			u_copy, u_heap := _stack_or_heap_copy(u.types, u_stack[:], c.heap_alloc)
			defer if u_heap {
				delete(u_copy, c.heap_alloc)
			}
			kept_stack: [16]ct.Type_Id = ---
			kept, kept_heap := _stack_or_heap_alloc(ct.Type_Id, kept_stack[:], len(u_copy), c.heap_alloc)
			defer if kept_heap {
				delete(kept, c.heap_alloc)
			}
			n := 0
			for m in u_copy {
				tm := _remove_definitely_falsy_types(c, m, depth + 1)
				if tm != ct.TYPE_NEVER {
					kept[n] = tm
					n += 1
				}
			}
			if n == 0 {
				return ct.TYPE_NEVER
			}
			res, _ := ct.make_union(&c.store, kept[:n])
			return res
		}
	}
	return id
}

@(private = "file", require_results)
_extract_definitely_falsy_types :: proc(c: ^Checker, id: ct.Type_Id, depth: int = 0) -> ct.Type_Id {
	if id == ct.TYPE_NONE || depth >= 8 {
		return ct.TYPE_NEVER
	}
	if ct.is_falsy_type(&c.store, id) {
		return id
	}
	f := ct.store_flags(&c.store, id)
	if (f & ct.Type_Flags{.Any, .Unknown, .Error_Flag}) != {} {
		return id
	}
	if .Boolean in f {
		return ct.TYPE_FALSE
	}
	if .String in f {
		lit, _ := ct.make_string_literal(&c.store, intern_str(c, ""), "")
		return lit
	}
	if .Number in f {
		lit, _ := ct.make_number_literal(&c.store, 0)
		return lit
	}
	if .BigInt in f {
		lit, _ := ct.make_bigint_literal(&c.store, intern_str(c, "0"), "0")
		return lit
	}
	if ct.store_kind(&c.store, id) == .Union {
		if u := ct.store_union(&c.store, id); u != nil && len(u.types) > 0 {
			u_stack: [16]ct.Type_Id = ---
			u_copy, u_heap := _stack_or_heap_copy(u.types, u_stack[:], c.heap_alloc)
			defer if u_heap {
				delete(u_copy, c.heap_alloc)
			}
			kept_stack: [16]ct.Type_Id = ---
			kept, kept_heap := _stack_or_heap_alloc(ct.Type_Id, kept_stack[:], len(u_copy), c.heap_alloc)
			defer if kept_heap {
				delete(kept, c.heap_alloc)
			}
			n := 0
			for m in u_copy {
				fm := _extract_definitely_falsy_types(c, m, depth + 1)
				if fm != ct.TYPE_NEVER {
					kept[n] = fm
					n += 1
				}
			}
			if n == 0 {
				return ct.TYPE_NEVER
			}
			res, _ := ct.make_union(&c.store, kept[:n])
			return res
		}
	}
	return ct.TYPE_NEVER
}

@(private = "file", require_results)
_is_untyped_function_type :: proc(c: ^Checker, type_id: ct.Type_Id, depth: int = 0) -> bool {
	if type_id == ct.TYPE_NONE || depth >= 8 {
		return false
	}
	_ensure_globals_cached(c)
	if c.global_function_sym == binder.SYMBOL_ID_NONE {
		return false
	}
	h := ct.store_header(&c.store, type_id)
	if h == nil {
		return false
	}
	#partial switch h.kind {
	case .Object:
		fn_sym := binder.get_canonical_symbol(c.pb, c.global_function_sym)
		if h.symbol != binder.SYMBOL_ID_NONE && binder.get_canonical_symbol(c.pb, h.symbol) == fn_sym {
			return true
		}
		ensure_object_members_resolved(c, type_id)
		obj := ct.store_object(&c.store, type_id)
		if obj == nil || len(ct.object_call_sigs(&c.store, obj)) > 0 || len(ct.object_construct_sigs(&c.store, obj)) > 0 {
			return false
		}
		// Fast out for non-function objects before checking structural assignability to `Function`.
		if _, has_bind := get_property_of_type(c, type_id, intern_str(c, "bind")); !has_bind {
			return false
		}
		fn_t := get_declared_type_of_symbol(c, c.global_function_sym)
		return fn_t != ct.TYPE_NONE && is_type_assignable_to(c, type_id, fn_t)
	case .Intersection:
		if inter := ct.store_intersection(&c.store, type_id); inter != nil {
			i_stack: [8]ct.Type_Id = ---
			i_copy, i_heap := _stack_or_heap_copy(inter.types, i_stack[:], c.heap_alloc)
			defer if i_heap {
				delete(i_copy, c.heap_alloc)
			}
			for m in i_copy {
				if _is_untyped_function_type(c, m, depth + 1) {
					return true
				}
			}
		}
	case .Type_Parameter:
		if con := get_type_param_constraint(c, type_id); con != ct.TYPE_NONE {
			return _is_untyped_function_type(c, con, depth + 1)
		}
	}
	return false
}

@(private = "file", require_results)
_make_untyped_function_call_sig :: proc(c: ^Checker) -> ct.Sig_Id {
	params := [1]ct.Param_Info{{
		name    = intern_str(c, "args"),
		type_id = make_array_type(c, ct.TYPE_ANY, false),
		is_rest = true,
	}}
	sid, s_err := ct.store_add_signature(&c.store, ct.Signature{
		params        = params[:],
		return_type   = ct.TYPE_ANY,
		min_arg_count = 0,
		has_rest      = true,
	})
	if s_err != nil {
		return ct.SIG_ID_NONE
	}
	return sid
}

// =============================================================================
// Structural `[Symbol.iterator]` / `[Symbol.asyncIterator]` Element Extraction
// =============================================================================

@(private = "package", require_results)
_get_symbol_iterator_element_type :: proc(
	c: ^Checker,
	type_id: ct.Type_Id,
	is_async: bool,
	depth: int = 0,
) -> (ct.Type_Id, bool) {
	if type_id == ct.TYPE_NONE || type_id == ct.TYPE_ANY || type_id == ct.TYPE_ERROR || depth >= 6 {
		return ct.TYPE_NONE, false
	}
	if ct.store_kind(&c.store, type_id) == .Type_Parameter {
		if base := get_base_constraint_type(c, type_id); base != ct.TYPE_NONE && base != type_id {
			return _get_symbol_iterator_element_type(c, base, is_async, depth + 1)
		}
		return ct.TYPE_NONE, false
	}
	if ct.store_kind(&c.store, type_id) == .Union {
		u := ct.store_union(&c.store, type_id)
		if u == nil || len(u.types) == 0 {
			return ct.TYPE_NONE, false
		}
		u_stack: [16]ct.Type_Id = ---
		u_copy, u_heap := _stack_or_heap_copy(u.types, u_stack[:], c.heap_alloc)
		defer if u_heap {
			delete(u_copy, c.heap_alloc)
		}
		parts_stack: [16]ct.Type_Id = ---
		parts, parts_heap := _stack_or_heap_alloc(ct.Type_Id, parts_stack[:], len(u_copy), c.heap_alloc)
		defer if parts_heap {
			delete(parts, c.heap_alloc)
		}
		for m, i in u_copy {
			if el, ok := get_iterable_element_type(c, m); ok {
				parts[i] = el
			} else if el2, ok2 := _get_symbol_iterator_element_type(c, m, is_async, depth + 1); ok2 {
				parts[i] = el2
			} else {
				return ct.TYPE_NONE, false
			}
		}
		res, _ := ct.make_union(&c.store, parts)
		return res, true
	}
	_ensure_globals_cached(c)
	if c.global_symbol_sym == binder.SYMBOL_ID_NONE {
		return ct.TYPE_NONE, false
	}
	sym_ctor_t := get_type_of_symbol(c, c.global_symbol_sym)
	well_known_name := "asyncIterator" if is_async else "iterator"
	wk_prop, has_wk := get_property_of_type(c, sym_ctor_t, intern_str(c, well_known_name))
	if !has_wk || ct.store_kind(&c.store, wk_prop.type_id) != .Unique_Symbol {
		return ct.TYPE_NONE, false
	}
	iter_atom := _unique_symbol_key_atom(c, wk_prop.type_id)
	if iter_atom == str.ATOM_NONE {
		return ct.TYPE_NONE, false
	}
	iter_prop, has_iter := get_property_of_type(c, type_id, iter_atom)
	if !has_iter {
		// In `async function*`, `yield*` can also delegate to synchronous iterables (`[Symbol.iterator]`).
		if is_async {
			return _get_symbol_iterator_element_type(c, type_id, false, depth + 1)
		}
		return ct.TYPE_NONE, false
	}
	if (.Optional in iter_prop.flags) && c.opts.strict_null_checks {
		return ct.TYPE_NONE, false
	}
	if iter_prop.type_id == ct.TYPE_ANY || iter_prop.type_id == ct.TYPE_ERROR {
		return ct.TYPE_ANY, true
	}
	sbuf: _Sig_Buf
	defer _sig_buf_destroy(&sbuf)
	_collect_signatures_buf(c, iter_prop.type_id, false, &sbuf)
	sigs := _sig_buf_slice(&sbuf)
	if len(sigs) == 0 {
		return ct.TYPE_NONE, false
	}
	sig := ct.store_signature(&c.store, sigs[0])
	if sig == nil || sig.return_type == ct.TYPE_NONE {
		return ct.TYPE_NONE, false
	}
	ret_t := sig.return_type
	if ret_t == ct.TYPE_ANY || ret_t == ct.TYPE_ERROR {
		return ct.TYPE_ANY, true
	}
	if el := _unwrap_generator_type_arg(c, ret_t, 0, is_async); el != ret_t && el != ct.TYPE_NONE {
		return el, true
	}
	if el, ok := get_iterable_element_type(c, ret_t); ok {
		return el, true
	}
	// TS2767: If the iterator declares a `return` property, it must be callable (when non-undefined).
	if ret_prop, has_ret := get_property_of_type(c, ret_t, intern_str(c, "return")); has_ret {
		rp_t := _strip_undefined_type(c, ret_prop.type_id) if (.Optional in ret_prop.flags) else ret_prop.type_id
		if rp_t != ct.TYPE_ANY && rp_t != ct.TYPE_ERROR && rp_t != ct.TYPE_NEVER && rp_t != ct.TYPE_UNDEFINED {
			rsbuf: _Sig_Buf
			_collect_signatures_buf(c, rp_t, false, &rsbuf)
			has_ret_call := len(_sig_buf_slice(&rsbuf)) > 0
			_sig_buf_destroy(&rsbuf)
			if !has_ret_call {
				return ct.TYPE_NONE, false
			}
		}
	}
	// Structurally inspect `ret_t.next().value` for custom iterators!
	next_prop, has_next := get_property_of_type(c, ret_t, intern_str(c, "next"))
	if !has_next || ((.Optional in next_prop.flags) && c.opts.strict_null_checks) {
		return ct.TYPE_NONE, false
	}
	if next_prop.type_id == ct.TYPE_ANY || next_prop.type_id == ct.TYPE_ERROR {
		return ct.TYPE_ANY, true
	}
	nsbuf: _Sig_Buf
	defer _sig_buf_destroy(&nsbuf)
	_collect_signatures_buf(c, next_prop.type_id, false, &nsbuf)
	nsigs := _sig_buf_slice(&nsbuf)
	if len(nsigs) == 0 {
		return ct.TYPE_NONE, false
	}
	nsig := ct.store_signature(&c.store, nsigs[0])
	if nsig == nil || nsig.return_type == ct.TYPE_NONE {
		return ct.TYPE_NONE, false
	}
	next_ret := nsig.return_type
	if is_async {
		next_ret = unwrap_awaited_type(c, next_ret)
	}
	if next_ret == ct.TYPE_ANY || next_ret == ct.TYPE_ERROR {
		return ct.TYPE_ANY, true
	}
	return _extract_iterator_result_value_type(c, next_ret)
}

// =============================================================================
// Const Enum Value / Isolated Ambient Const Enum Checks
// =============================================================================

@(private = "file", require_results)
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
// Enclosing Class & Protected/Private Constructor Accessibility Checks
// =============================================================================

@(private = "file", require_results)
_node_has_enclosing_class :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	node_id: syntax.Node_Id,
	target_class: binder.Symbol_Id,
	allow_derived: bool,
) -> bool {
	if c == nil || c.pb == nil || node_id == syntax.NODE_ID_NONE || file_id == binder.FILE_ID_NONE || target_class == binder.SYMBOL_ID_NONE {
		return false
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || int(node_id) >= len(f.parents) {
		return false
	}
	cur := f.parents[node_id]
	for _ in 0 ..< 128 {
		if cur == syntax.NODE_ID_NONE || int(cur) >= len(f.nodes) {
			return false
		}
		if cls, ok := f.nodes[cur].(^ast.Class_Node); ok && cls != nil {
			cls_sym := _node_symbol(c, file_id, cls.id)
			if cls_sym != binder.SYMBOL_ID_NONE {
				canon := binder.get_canonical_symbol(c.pb, cls_sym)
				if canon == target_class {
					return true
				}
				if allow_derived && _is_class_derived_from(c, canon, target_class) {
					return true
				}
			}
		}
		if int(cur) >= len(f.parents) {
			return false
		}
		cur = f.parents[cur]
	}
	return false
}

@(private = "file")
_check_constructor_accessibility :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	span: sp.Span,
	new_node: syntax.Node_Id,
	callee_t: ct.Type_Id,
	sigs: []ct.Sig_Id,
) {
	if c == nil || c.diags == nil || len(sigs) == 0 {
		return
	}
	target_class := binder.SYMBOL_ID_NONE
	if h := ct.store_header(&c.store, callee_t); h != nil && h.symbol != binder.SYMBOL_ID_NONE {
		target_class = binder.get_canonical_symbol(c.pb, h.symbol)
	}

	restricted_acc := ast.Ts_Accessibility.None
	decl_class := binder.SYMBOL_ID_NONE

	for sid in sigs {
		sig := ct.store_signature(&c.store, sid)
		if sig == nil || sig.decl == binder.NODE_REF_NONE {
			return
		}
		df := binder.get_file(c.pb, sig.decl.file)
		if df == nil || int(sig.decl.node) >= len(df.nodes) {
			return
		}
		md, is_md := df.nodes[sig.decl.node].(^ast.Method_Definition)
		if !is_md || md == nil || md.kind != .Constructor {
			return
		}
		if md.accessibility != .Private && md.accessibility != .Protected {
			// At least one public construct signature exists.
			return
		}
		if restricted_acc == .None {
			restricted_acc = md.accessibility
			// Find owning Class_Node for the constructor declaration.
			if int(md.id) < len(df.parents) {
				cur := df.parents[md.id]
				for _ in 0 ..< 8 {
					if cur == syntax.NODE_ID_NONE || int(cur) >= len(df.nodes) {
						break
					}
					if cls, ok := df.nodes[cur].(^ast.Class_Node); ok && cls != nil {
						decl_class = _node_symbol(c, sig.decl.file, cls.id)
						break
					}
					if int(cur) >= len(df.parents) {
						break
					}
					cur = df.parents[cur]
				}
			}
		}
	}

	if restricted_acc == .None {
		return
	}
	if decl_class == binder.SYMBOL_ID_NONE {
		decl_class = target_class
	}
	if decl_class == binder.SYMBOL_ID_NONE {
		return
	}

	if restricted_acc == .Private {
		if c.cur_class_sym != binder.SYMBOL_ID_NONE && binder.get_canonical_symbol(c.pb, c.cur_class_sym) == decl_class {
			return
		}
		if _node_has_enclosing_class(c, file_id, new_node, decl_class, false) {
			return
		}
		emit_diag(
			c,
			file_id,
			span,
			diag.DIAG_T_ACCESSIBILITY,
			"private_constructor_access",
			"accessible constructor",
			type_string(c, callee_t),
			"constructor of class is private and only accessible within the class declaration",
		)
		return
	}

	// TS2674: Protected constructor is only constructable within the class declaration itself
	// (or within a subclass constructing that subclass itself, e.g. `new Sub()` inside `Sub`).
	allowed_class := target_class if target_class != binder.SYMBOL_ID_NONE else decl_class
	if c.cur_class_sym != binder.SYMBOL_ID_NONE && binder.get_canonical_symbol(c.pb, c.cur_class_sym) == allowed_class {
		return
	}
	if _node_has_enclosing_class(c, file_id, new_node, allowed_class, false) {
		return
	}
	emit_diag(
		c,
		file_id,
		span,
		diag.DIAG_T_ACCESSIBILITY,
		"protected_constructor_access",
		"accessible constructor",
		type_string(c, callee_t),
		"constructor of class is protected and only accessible within the class declaration",
	)
}

// =============================================================================
// Typed `Function.prototype.{call, apply, bind}` (`strictBindCallApply`)
// =============================================================================

@(private = "file", require_results)
_try_check_fn_bind_call_apply :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Call_Expr,
	mem: ^ast.Static_Member_Expr,
	in_chain: bool,
	chain_short: ^bool,
) -> (ret_t: ct.Type_Id, fallback_callee: ct.Type_Id, handled: bool) {
	recv_t := _check_chain_child(c, file_id, mem.object, chain_short) if in_chain else check_expr(c, file_id, mem.object)
	is_mem_opt := mem.optional || (in_chain && chain_short == nil && _expr_is_optional_chain(mem.object))
	eff_recv, mem_became_opt := _unwrap_nullish_for_access(c, file_id, ast.expr_span(mem.object), recv_t, is_mem_opt)
	if mem_became_opt && chain_short != nil {
		chain_short^ = true
	}
	if eff_recv == ct.TYPE_ANY || eff_recv == ct.TYPE_ERROR || eff_recv == ct.TYPE_NEVER {
		return ct.TYPE_NONE, _finish_static_member_lookup(c, file_id, mem, eff_recv, mem_became_opt, chain_short), false
	}

	// Respect explicit user-defined own properties named `call` / `apply` / `bind` (e.g. non-Function APIs).
	if ct.store_kind(&c.store, eff_recv) == .Object {
		ensure_object_members_resolved(c, eff_recv)
		if obj := ct.store_object(&c.store, eff_recv); obj != nil {
			if _, has_own := ct.object_find_prop(&c.store, obj, intern_str(c, mem.property.name)); has_own {
				return ct.TYPE_NONE, _finish_static_member_lookup(c, file_id, mem, eff_recv, mem_became_opt, chain_short), false
			}
		}
	}

	recv_buf: _Sig_Buf
	_collect_signatures_buf(c, eff_recv, false, &recv_buf)
	defer _sig_buf_destroy(&recv_buf)
	recv_sigs := _sig_buf_slice(&recv_buf)
	if len(recv_sigs) == 0 {
		return ct.TYPE_NONE, _finish_static_member_lookup(c, file_id, mem, eff_recv, mem_became_opt, chain_short), false
	}

	call_opt := e.optional || mem_became_opt
	if call_opt && chain_short != nil {
		chain_short^ = true
	}

	if !c.opts.strict_bind_call_apply {
		for arg in e.arguments {
			_check_argument_expr(c, file_id, arg, ct.TYPE_NONE)
		}
		ret := ct.TYPE_ANY
		if call_opt && chain_short == nil && c.opts.strict_null_checks {
			ret, _ = ct.make_union2(&c.store, ret, ct.TYPE_UNDEFINED)
		}
		return ret, ct.TYPE_NONE, true
	}

	method_name := mem.property.name
	synth_buf: _Sig_Buf
	defer _sig_buf_destroy(&synth_buf)

	has_spread_arg := false
	for arg in e.arguments {
		if _, is_sp := arg.(^ast.Spread_Element); is_sp {
			has_spread_arg = true
			break
		}
	}
	bound_count := max(len(e.arguments) - 1, 0)

	for sid in recv_sigs {
		orig_ptr := ct.store_signature(&c.store, sid)
		if orig_ptr == nil {
			continue
		}
		orig := orig_ptr^
		this_t := orig.this_param if orig.this_param != ct.TYPE_NONE else ct.TYPE_ANY
		this_optional := orig.this_param == ct.TYPE_NONE || orig.this_param == ct.TYPE_ANY ||
			orig.this_param == ct.TYPE_UNKNOWN || orig.this_param == ct.TYPE_VOID

		switch method_name {
		case "call":
			n_params := 1 + len(orig.params)
			p_stack: [8]ct.Param_Info = ---
			params, p_heap := _stack_or_heap_alloc(ct.Param_Info, p_stack[:], n_params, c.heap_alloc)
			if len(params) != n_params {
				continue
			}
			params[0] = ct.Param_Info{
				name        = intern_str(c, "thisArg"),
				type_id     = this_t,
				is_optional = this_optional && orig.min_arg_count == 0,
			}
			for p, pi in orig.params {
				params[1 + pi] = p
			}
			min_args := u32(0) if (this_optional && orig.min_arg_count == 0) else (1 + orig.min_arg_count)
			new_sid, s_err := ct.store_add_signature(&c.store, ct.Signature{
				type_params   = orig.type_params,
				params        = params,
				return_type   = orig.return_type,
				min_arg_count = min_args,
				has_rest      = orig.has_rest,
			})
			if p_heap {
				delete(params, c.heap_alloc)
			}
			if s_err == nil {
				_sig_buf_push(&synth_buf, new_sid, c.heap_alloc)
			}

		case "apply":
			args_tup := _build_params_tuple_type(c, &orig)
			// Match `CallableFunction.apply<T, A extends any[], R>(this: (this: T, ...args: A) => R, thisArg: T, args: A): R`:
			// `A` is constrained to mutable `any[]`, so a readonly tuple/array parameter list
			// (e.g. `Args extends readonly unknown[]` or `readonly number[]`) clamps to mutable `any[]`!
			if args_tup != ct.TYPE_ANY && args_tup != ct.TYPE_ERROR {
				any_arr := make_array_type(c, ct.TYPE_ANY, false)
				if !is_type_assignable_to(c, args_tup, any_arr) {
					args_tup = any_arr
				}
			}
			args_optional := orig.min_arg_count == 0
			params := [2]ct.Param_Info{
				{
					name        = intern_str(c, "thisArg"),
					type_id     = this_t,
					is_optional = this_optional && args_optional,
				},
				{
					name        = intern_str(c, "args"),
					type_id     = args_tup,
					is_optional = args_optional,
				},
			}
			min_args := u32(0)
			if !args_optional {
				min_args = 2
			} else if !this_optional {
				min_args = 1
			}
			new_sid, s_err := ct.store_add_signature(&c.store, ct.Signature{
				type_params   = orig.type_params,
				params        = params[:],
				return_type   = orig.return_type,
				min_arg_count = min_args,
			})
			if s_err == nil {
				_sig_buf_push(&synth_buf, new_sid, c.heap_alloc)
			}

		case "bind":
			// When binding ONLY `thisArg` (`bound_count == 0 && !has_spread_arg`) on an overloaded
			// callable (`len(recv_sigs) > 1`), preserve ALL overloads on the returned bound function
			// (matching TS `strictBindCallApply` — fixes `this.superRefine.bind(this)`, `.default.bind(this)`, `.catch.bind(this)`!).
			if len(recv_sigs) > 1 && !has_spread_arg && bound_count == 0 {
				bound_sigs, bs_err := make([dynamic]ct.Sig_Id, 0, len(recv_sigs), c.heap_alloc)
				if bs_err == nil {
					defer delete(bound_sigs)
					this_types, tt_err := make([dynamic]ct.Type_Id, 0, len(recv_sigs), c.heap_alloc)
					defer if tt_err == nil {
						delete(this_types)
					}
					all_this_opt := true
					for rsid in recv_sigs {
						rs_ptr := ct.store_signature(&c.store, rsid)
						if rs_ptr == nil {
							continue
						}
						rs := rs_ptr^
						if rs.this_param != ct.TYPE_NONE && rs.this_param != ct.TYPE_ANY && rs.this_param != ct.TYPE_UNKNOWN {
							all_this_opt = false
							if tt_err == nil {
								_, _ = append(&this_types, rs.this_param)
							}
						}
						if new_rsid, add_e := ct.store_add_signature(&c.store, ct.Signature{
							type_params   = rs.type_params,
							params        = rs.params,
							predicate     = rs.predicate,
							return_type   = rs.return_type,
							min_arg_count = rs.min_arg_count,
							has_rest      = rs.has_rest,
						}); add_e == nil {
							_, _ = append(&bound_sigs, new_rsid)
						}
					}
					if len(bound_sigs) > 0 {
						ret_fn_obj, ro_err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
						if ro_err == nil {
							_ = ct.object_freeze_members(&c.store, ret_fn_obj, nil, bound_sigs[:])
							bind_this_t := ct.TYPE_ANY
							if len(this_types) == 1 {
								bind_this_t = this_types[0]
							} else if len(this_types) > 1 {
								bind_this_t, _ = ct.make_intersection(&c.store, this_types[:])
							}
							bp := [1]ct.Param_Info{{
								name        = intern_str(c, "thisArg"),
								type_id     = bind_this_t,
								is_optional = all_this_opt,
							}}
							bind_min := u32(0) if all_this_opt else u32(1)
							if new_sid, s_err := ct.store_add_signature(&c.store, ct.Signature{
								params        = bp[:],
								return_type   = ret_fn_obj,
								min_arg_count = bind_min,
							}); s_err == nil {
								_sig_buf_push(&synth_buf, new_sid, c.heap_alloc)
								break
							}
						}
					}
				}
			}

			fixed_n := len(orig.params) - (1 if (orig.has_rest && len(orig.params) > 0) else 0)
			k := 0 if has_spread_arg else bound_count
			take_k := k if orig.has_rest else min(k, fixed_n)

			// Build returned bound function signature (with `this` stripped and first `take_k` args bound).
			rem_fixed := max(fixed_n - take_k, 0)
			rem_total := rem_fixed + (1 if orig.has_rest else 0)
			rp_stack: [8]ct.Param_Info = ---
			rem_params: []ct.Param_Info
			rem_heap := false
			if rem_total > 0 {
				rp, rp_h := _stack_or_heap_alloc(ct.Param_Info, rp_stack[:], rem_total, c.heap_alloc)
				if len(rp) != rem_total {
					continue
				}
				rem_heap = rp_h
				for i in 0 ..< rem_fixed {
					rp[i] = orig.params[take_k + i]
				}
				if orig.has_rest && len(orig.params) > 0 {
					rp[rem_fixed] = orig.params[len(orig.params) - 1]
				}
				rem_params = rp
			}
			rem_min := u32(max(int(orig.min_arg_count) - take_k, 0))
			ret_sig_id, rs_err := ct.store_add_signature(&c.store, ct.Signature{
				type_params   = orig.type_params if take_k == 0 else nil,
				params        = rem_params,
				predicate     = orig.predicate if take_k == 0 else ct.Type_Predicate_Info{},
				return_type   = orig.return_type,
				min_arg_count = rem_min,
				has_rest      = orig.has_rest,
			})
			if rem_heap {
				delete(rem_params, c.heap_alloc)
			}
			if rs_err != nil {
				continue
			}
			ret_fn_obj, ro_err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
			if ro_err != nil {
				continue
			}
			ret_sigs := [1]ct.Sig_Id{ret_sig_id}
			_ = ct.object_freeze_members(&c.store, ret_fn_obj, nil, ret_sigs[:])

			// Build `.bind(thisArg, arg0, ..., arg_{take_k-1})` call signature.
			bp_stack: [8]ct.Param_Info = ---
			bind_params, bp_heap := _stack_or_heap_alloc(ct.Param_Info, bp_stack[:], 1 + take_k, c.heap_alloc)
			if len(bind_params) != 1 + take_k {
				continue
			}
			bind_params[0] = ct.Param_Info{
				name        = intern_str(c, "thisArg"),
				type_id     = this_t,
				is_optional = this_optional && take_k == 0,
			}
			for i in 0 ..< take_k {
				if i < fixed_n {
					bind_params[1 + i] = orig.params[i]
				} else if pt, ok := _sig_param_type_at(c, &orig, i); ok {
					bind_params[1 + i] = ct.Param_Info{
						name    = str.ATOM_NONE,
						type_id = pt,
					}
				}
			}
			bind_min := u32(0) if (this_optional && take_k == 0) else u32(1 + take_k)
			new_sid, s_err := ct.store_add_signature(&c.store, ct.Signature{
				type_params   = orig.type_params if take_k > 0 else nil,
				params        = bind_params,
				return_type   = ret_fn_obj,
				min_arg_count = bind_min,
				has_rest      = has_spread_arg,
			})
			if bp_heap {
				delete(bind_params, c.heap_alloc)
			}
			if s_err == nil {
				_sig_buf_push(&synth_buf, new_sid, c.heap_alloc)
			}
		}
	}

	synth_sigs := _sig_buf_slice(&synth_buf)
	if len(synth_sigs) == 0 {
		return ct.TYPE_NONE, _finish_static_member_lookup(c, file_id, mem, eff_recv, mem_became_opt, chain_short), false
	}

	ret_t = _resolve_call_against_signatures(c, file_id, e.span, synth_sigs, e.type_arguments, e.arguments, false)
	if call_opt && chain_short == nil && c.opts.strict_null_checks {
		ret_t, _ = ct.make_union2(&c.store, ret_t, ct.TYPE_UNDEFINED)
	}
	return ret_t, ct.TYPE_NONE, true
}

@(private = "file", require_results)
_build_params_tuple_type :: proc(c: ^Checker, sig: ^ct.Signature) -> ct.Type_Id {
	n := len(sig.params)
	if n == 0 {
		tup, _ := ct.make_tuple_type(&c.store, nil)
		return tup
	}
	if n == 1 && sig.params[0].is_rest {
		return sig.params[0].type_id
	}
	elems_stack: [16]ct.Type_Id = ---
	flags_stack: [16]ct.Tuple_Elem_Flags = ---
	elems, e_heap := _stack_or_heap_alloc(ct.Type_Id, elems_stack[:], n, c.heap_alloc)
	flags, f_heap := _stack_or_heap_alloc(ct.Tuple_Elem_Flags, flags_stack[:], n, c.heap_alloc)
	defer {
		if e_heap {
			delete(elems, c.heap_alloc)
		}
		if f_heap {
			delete(flags, c.heap_alloc)
		}
	}
	for p, i in sig.params {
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
	return eval_tuple_type(c, elems, flags, nil, false)
}

// =============================================================================
// Mixin Intersection Construct Signature Filtering
// =============================================================================

// Collect construct signatures across an intersection of constructor types (e.g. stacked
// mixins `Activatable_Ctor & Tagged_Ctor & Entity_Ctor`). When a class constructor member
// (`Is_Constructor_Type`) produces a return type that is a strict subtype of another
// member's construct return type, the subsumed base constructor signature is omitted so
// `InstanceType<T>` and `new RichEntity(...)` preserve all stacked mixin layers!
@(private = "file")
_collect_intersection_construct_sigs_buf :: proc(
	c: ^Checker,
	members_in: []ct.Type_Id,
	out: ^_Sig_Buf,
) {
	m_stack: [16]ct.Type_Id = ---
	members, m_heap := _stack_or_heap_copy(members_in, m_stack[:], c.heap_alloc)
	defer if m_heap {
		delete(members, c.heap_alloc)
	}

	Entry :: struct {
		sid:          ct.Sig_Id,
		ret:          ct.Type_Id,
		is_class_ctr: bool,
	}
	entries_stack: [16]Entry = ---
	entries_dyn: [dynamic]Entry
	defer if entries_dyn.allocator.procedure != nil {
		delete(entries_dyn)
	}
	entry_count := 0
	has_class_ctr := false

	for m in members {
		mh := ct.store_header(&c.store, m)
		is_cls := mh != nil && mh.kind == .Object && (.Is_Constructor_Type in mh.object_flags)
		mbuf: _Sig_Buf
		_collect_signatures_buf(c, m, true, &mbuf)
		msigs := _sig_buf_slice(&mbuf)
		for sid in msigs {
			sig := ct.store_signature(&c.store, sid)
			ret := sig.return_type if sig != nil else ct.TYPE_NONE
			if is_cls {
				has_class_ctr = true
			}
			ent := Entry{sid = sid, ret = ret, is_class_ctr = is_cls}
			if entries_dyn.allocator.procedure == nil {
				if entry_count < len(entries_stack) {
					entries_stack[entry_count] = ent
					entry_count += 1
				} else {
					entries_dyn, _ = make([dynamic]Entry, entry_count, entry_count * 2, c.heap_alloc)
					copy(entries_dyn[:], entries_stack[:entry_count])
					_, _ = append(&entries_dyn, ent)
				}
			} else {
				_, _ = append(&entries_dyn, ent)
			}
		}
		_sig_buf_destroy(&mbuf)
	}

	entries := entries_dyn[:] if entries_dyn.allocator.procedure != nil else entries_stack[:entry_count]
	if len(entries) <= 1 {
		for ent in entries {
			_sig_buf_push(out, ent.sid, c.heap_alloc)
		}
		return
	}

	// TS 2.2+ Mixin constructor intersection synthesis (`tsgo` `getIntersectionConstructSignatures`):
	// Classify constructable constituents into mixin constructors (single construct signature
	// `new (...args: any[]) => R`) vs base constructors. If at least one mixin constructor is
	// present alongside other constructable members, synthesize construct signatures preserving
	// the non-mixin constructor's parameter lists while intersecting ALL constructable return types!
	mixin_rets: [dynamic]ct.Type_Id
	defer if mixin_rets.allocator.procedure != nil {
		delete(mixin_rets)
	}
	non_mixin_sids: [dynamic]ct.Sig_Id
	defer if non_mixin_sids.allocator.procedure != nil {
		delete(non_mixin_sids)
	}
	mixin_count := 0
	non_mixin_member_count := 0
	for m in members {
		mbuf: _Sig_Buf
		_collect_signatures_buf(c, m, true, &mbuf)
		msigs := _sig_buf_slice(&mbuf)
		if len(msigs) == 0 {
			_sig_buf_destroy(&mbuf)
			continue
		}
		if len(msigs) == 1 && _is_mixin_construct_signature(c, msigs[0]) {
			if sig := ct.store_signature(&c.store, msigs[0]); sig != nil && sig.return_type != ct.TYPE_NONE {
				if mixin_rets.allocator.procedure == nil {
					mixin_rets, _ = make([dynamic]ct.Type_Id, 0, 4, c.heap_alloc)
				}
				_, _ = append(&mixin_rets, sig.return_type)
				mixin_count += 1
			}
		} else {
			non_mixin_member_count += 1
			if non_mixin_sids.allocator.procedure == nil {
				non_mixin_sids, _ = make([dynamic]ct.Sig_Id, 0, len(msigs), c.heap_alloc)
			}
			for sid in msigs {
				_, _ = append(&non_mixin_sids, sid)
			}
		}
		_sig_buf_destroy(&mbuf)
	}

	if mixin_count > 0 && (non_mixin_member_count > 0 || mixin_count >= 2) {
		if non_mixin_member_count == 0 {
			// All constructable members are mixin constructors (e.g. `typeof M1 & typeof M2`):
			// synthesize `new (...args: any[]) => M1 & M2`!
			combined_ret, _ := ct.make_intersection(&c.store, mixin_rets[:])
			rest_param := [1]ct.Param_Info{{
				name    = intern_str(c, "args"),
				type_id = make_array_type(c, ct.TYPE_ANY, false),
				is_rest = true,
			}}
			if synth_sid, s_err := ct.store_add_signature(&c.store, ct.Signature{
				params        = rest_param[:],
				return_type   = combined_ret,
				min_arg_count = 0,
				has_rest      = true,
			}); s_err == nil {
				_sig_buf_push(out, synth_sid, c.heap_alloc)
				return
			}
		} else {
			// Mixin constructor(s) combined with concrete base constructor(s):
			// keep each base construct overload's params & type params, intersecting its return
			// type with every mixin's return type!
			for bsid in non_mixin_sids {
				bsig_ptr := ct.store_signature(&c.store, bsid)
				if bsig_ptr == nil {
					continue
				}
				bsig := bsig_ptr^
				ret_parts_stack: [16]ct.Type_Id = ---
				ret_parts, rp_heap := _stack_or_heap_alloc(ct.Type_Id, ret_parts_stack[:], len(mixin_rets) + 1, c.heap_alloc)
				if len(ret_parts) == len(mixin_rets) + 1 {
					for mr, i in mixin_rets {
						ret_parts[i] = mr
					}
					ret_parts[len(mixin_rets)] = bsig.return_type
					combined_ret, _ := ct.make_intersection(&c.store, ret_parts)
					if rp_heap {
						delete(ret_parts, c.heap_alloc)
					}
					if synth_sid, s_err := ct.store_add_signature(&c.store, ct.Signature{
						type_params   = bsig.type_params,
						params        = bsig.params,
						this_param    = bsig.this_param,
						predicate     = bsig.predicate,
						return_type   = combined_ret,
						min_arg_count = bsig.min_arg_count,
						has_rest      = bsig.has_rest,
					}); s_err == nil {
						_sig_buf_push(out, synth_sid, c.heap_alloc)
					}
				} else if rp_heap {
					delete(ret_parts, c.heap_alloc)
				}
			}
			if len(_sig_buf_slice(out)) > 0 {
				return
			}
		}
	}

	if !has_class_ctr {
		for ent in entries {
			_sig_buf_push(out, ent.sid, c.heap_alloc)
		}
		return
	}

	for ent, i in entries {
		subsumed := false
		if ent.ret != ct.TYPE_NONE && ent.ret != ct.TYPE_ANY && ent.ret != ct.TYPE_ERROR {
			for other, j in entries {
				if i == j || !other.is_class_ctr {
					continue
				}
				if other.ret == ct.TYPE_NONE || other.ret == ct.TYPE_ANY || other.ret == ct.TYPE_ERROR || other.ret == ent.ret {
					continue
				}
				if is_type_subtype_of(c, other.ret, ent.ret) && !is_type_subtype_of(c, ent.ret, other.ret) {
					subsumed = true
					break
				}
			}
		}
		if !subsumed {
			_sig_buf_push(out, ent.sid, c.heap_alloc)
		}
	}
}

// =============================================================================
// `#private in expr` Enclosing Class Validation (TS18013 / TS18014)
// =============================================================================

@(private = "file")
_check_private_in_expr :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Private_In_Expr,
) {
	if c == nil || c.diags == nil || e == nil || e.left == nil {
		return
	}
	b, _ := strings.builder_make(0, len(e.left.name) + 1, arena.allocator(&c.arena))
	strings.write_byte(&b, '#')
	strings.write_string(&b, e.left.name)
	priv_name := strings.to_string(b)
	priv_atom := intern_str(c, priv_name)

	if c.cur_class_sym != binder.SYMBOL_ID_NONE {
		if _class_declares_private_member(c, c.cur_class_sym, priv_atom) {
			return
		}
	}
	f := binder.get_file(c.pb, file_id)
	if f != nil && int(e.id) < len(f.parents) {
		cur := f.parents[e.id]
		for _ in 0 ..< 128 {
			if cur == syntax.NODE_ID_NONE || int(cur) >= len(f.nodes) {
				break
			}
			if cls, ok := f.nodes[cur].(^ast.Class_Node); ok && cls != nil {
				if cls_sym := _node_symbol(c, file_id, cls.id); cls_sym != binder.SYMBOL_ID_NONE {
					if _class_declares_private_member(c, cls_sym, priv_atom) {
						return
					}
				}
			}
			if int(cur) >= len(f.parents) {
				break
			}
			cur = f.parents[cur]
		}
	}

	emit_diag(
		c,
		file_id,
		e.left.span,
		diag.DIAG_T_ACCESSIBILITY,
		"private_in_outside_class",
		"enclosing class declaring private member",
		priv_name,
		"private identifiers are only allowed within class bodies declaring them",
	)
}

@(private = "file", require_results)
_class_declares_private_member :: proc(
	c: ^Checker,
	cls_sym: binder.Symbol_Id,
	priv_atom: str.Atom,
) -> bool {
	if cls_sym == binder.SYMBOL_ID_NONE || priv_atom == str.ATOM_NONE {
		return false
	}
	inst_t := get_declared_type_of_symbol(c, cls_sym)
	if _, found := get_property_of_type(c, inst_t, priv_atom); found {
		return true
	}
	ctor_t := get_type_of_symbol(c, cls_sym)
	if _, found := get_property_of_type(c, ctor_t, priv_atom); found {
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

// Unwrap a branded primitive intersection index key (e.g. `number & { __brand: true }`,
// `"lazy" & { __brand: "lazy" }`, `symbol & { __brand: true }`) to its underlying
// literal/unique-symbol/primitive key constituent.
@(private = "file", require_results)
_unwrap_branded_index_key :: proc(c: ^Checker, id: ct.Type_Id, depth: int = 0) -> ct.Type_Id {
	if depth >= 4 || id == ct.TYPE_NONE {
		return ct.TYPE_NONE
	}
	if ct.store_kind(&c.store, id) != .Intersection {
		return ct.TYPE_NONE
	}
	inter := ct.store_intersection(&c.store, id)
	if inter == nil || len(inter.types) == 0 {
		return ct.TYPE_NONE
	}
	KEY_MASK :: ct.TYPE_FLAGS_STRING_LIKE | ct.TYPE_FLAGS_NUMBER_LIKE | ct.TYPE_FLAGS_ES_SYMBOL_LIKE
	best_wide := ct.TYPE_NONE
	for m in inter.types {
		mf := ct.store_flags(&c.store, m)
		if (mf & KEY_MASK) != {} {
			mk := ct.store_kind(&c.store, m)
			if mk == .Literal || mk == .Unique_Symbol {
				return m
			}
			if best_wide == ct.TYPE_NONE {
				best_wide = m
			}
		} else if ct.store_kind(&c.store, m) == .Intersection {
			if sub := _unwrap_branded_index_key(c, m, depth + 1); sub != ct.TYPE_NONE {
				return sub
			}
		}
	}
	return best_wide
}

// Construct `AsyncGenerator<Y, R, N>` (fallback `AsyncIterable<Y>`) or
// `Generator<Y, R, N>` (fallback `Iterable<Y>`) from `c.pb.globals`.
@(private = "package", require_results)
make_generator_type :: proc(
	c: ^Checker,
	yield_t: ct.Type_Id,
	ret_t: ct.Type_Id,
	next_t: ct.Type_Id,
	is_async: bool,
) -> ct.Type_Id {
	primary_name := "AsyncGenerator" if is_async else "Generator"
	if atom, ok := lookup_pb_atom(c, primary_name); ok {
		if sym_id, found := binder.symbol_table_pool_get(&c.pb.tables, c.pb.globals, atom); found {
			if target := get_declared_type_of_symbol(c, sym_id); target != ct.TYPE_NONE && target != ct.TYPE_ERROR {
				args := [3]ct.Type_Id{yield_t, ret_t, next_t}
				if ref, err := ct.make_type_reference(&c.store, target, args[:]); err == nil && ref != ct.TYPE_NONE {
					return ref
				}
			}
		}
	}
	fallback_name := "AsyncIterable" if is_async else "Iterable"
	if atom, ok := lookup_pb_atom(c, fallback_name); ok {
		if sym_id, found := binder.symbol_table_pool_get(&c.pb.tables, c.pb.globals, atom); found {
			if target := get_declared_type_of_symbol(c, sym_id); target != ct.TYPE_NONE && target != ct.TYPE_ERROR {
				args := [1]ct.Type_Id{yield_t}
				if ref, err := ct.make_type_reference(&c.store, target, args[:]); err == nil && ref != ct.TYPE_NONE {
					return ref
				}
			}
		}
	}
	return ct.TYPE_ANY
}

// Infer `AsyncGenerator<Y, R, unknown>` or `Generator<Y, R, unknown>` for an unannotated
// generator / async generator body whose statements have already been type-checked.
@(private = "package", require_results)
_infer_generator_return_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	stmts: []ast.Stmt,
	raw_ret: ct.Type_Id,
	is_async: bool,
	expected_ret: ct.Type_Id,
) -> ct.Type_Id {
	yields, _ := make([dynamic]ct.Type_Id, 0, 4, c.heap_alloc)
	defer delete(yields)

	bare_yield_span: sp.Span
	has_bare_yield := false
	for st in stmts {
		_collect_yielded_types_in_stmt(c, file_id, st, is_async, &yields, &has_bare_yield, &bare_yield_span)
	}

	yield_t := ct.TYPE_NEVER
	if len(yields) > 0 {
		u, _ := ct.make_union(&c.store, yields[:])
		yield_ctx := ct.TYPE_NONE
		if expected_ret != ct.TYPE_NONE {
			yield_ctx = _unwrap_generator_type_arg_union(c, expected_ret, 0, is_async)
		}
		if !_context_prefers_literal(c, yield_ctx) {
			yield_t = widen_fresh_type(c, u)
		} else {
			yield_t = u
		}
		if !c.opts.strict_null_checks && yield_t == ct.TYPE_UNDEFINED {
			yield_t = ct.TYPE_ANY
		}
		if has_bare_yield && c.opts.no_implicit_any && !c.opts.strict_null_checks &&
			yield_t == ct.TYPE_ANY && !_is_js_file_id(c, file_id) && c.diags != nil {
			emit_diag(c, file_id, bare_yield_span, diag.DIAG_T_IMPLICIT_ANY, "implicit_any_yield", "return type annotation", "any")
		}
	}

	ret_t := unwrap_awaited_type(c, raw_ret) if is_async else raw_ret
	return make_generator_type(c, yield_t, ret_t, ct.TYPE_UNKNOWN, is_async)
}

@(private = "file")
_collect_yielded_types_in_stmt :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	stmt: ast.Stmt,
	is_async: bool,
	yields: ^[dynamic]ct.Type_Id,
	has_bare_yield: ^bool = nil,
	bare_yield_span: ^sp.Span = nil,
) {
	if stmt == nil {
		return
	}
	#partial switch s in stmt {
	case ^ast.Block_Stmt:
		if s != nil {
			for sub in s.body {
				_collect_yielded_types_in_stmt(c, file_id, sub, is_async, yields, has_bare_yield, bare_yield_span)
			}
		}
	case ^ast.Expr_Stmt:
		if s != nil {
			_collect_yielded_types_in_expr(c, file_id, s.expression, is_async, yields, has_bare_yield, bare_yield_span)
		}
	case ^ast.Labeled_Stmt:
		if s != nil {
			_collect_yielded_types_in_stmt(c, file_id, s.body, is_async, yields, has_bare_yield, bare_yield_span)
		}
	case ^ast.With_Stmt:
		if s != nil {
			_collect_yielded_types_in_expr(c, file_id, s.object, is_async, yields, has_bare_yield, bare_yield_span)
			_collect_yielded_types_in_stmt(c, file_id, s.body, is_async, yields, has_bare_yield, bare_yield_span)
		}
	case ^ast.Variable_Declaration:
		if s != nil {
			for d in s.declarations {
				if d.init != nil {
					_collect_yielded_types_in_expr(c, file_id, d.init, is_async, yields, has_bare_yield, bare_yield_span)
				}
			}
		}
	case ^ast.If_Stmt:
		if s != nil {
			_collect_yielded_types_in_expr(c, file_id, s.test, is_async, yields, has_bare_yield, bare_yield_span)
			_collect_yielded_types_in_stmt(c, file_id, s.consequent, is_async, yields, has_bare_yield, bare_yield_span)
			_collect_yielded_types_in_stmt(c, file_id, s.alternate, is_async, yields, has_bare_yield, bare_yield_span)
		}
	case ^ast.While_Stmt:
		if s != nil {
			_collect_yielded_types_in_expr(c, file_id, s.test, is_async, yields, has_bare_yield, bare_yield_span)
			_collect_yielded_types_in_stmt(c, file_id, s.body, is_async, yields, has_bare_yield, bare_yield_span)
		}
	case ^ast.Do_While_Stmt:
		if s != nil {
			_collect_yielded_types_in_stmt(c, file_id, s.body, is_async, yields, has_bare_yield, bare_yield_span)
			_collect_yielded_types_in_expr(c, file_id, s.test, is_async, yields, has_bare_yield, bare_yield_span)
		}
	case ^ast.For_Stmt:
		if s != nil {
			switch init in s.init {
			case ^ast.Variable_Declaration:
				_collect_yielded_types_in_stmt(c, file_id, init, is_async, yields, has_bare_yield, bare_yield_span)
			case ast.Expr:
				_collect_yielded_types_in_expr(c, file_id, init, is_async, yields, has_bare_yield, bare_yield_span)
			}
			_collect_yielded_types_in_expr(c, file_id, s.test, is_async, yields, has_bare_yield, bare_yield_span)
			_collect_yielded_types_in_expr(c, file_id, s.update, is_async, yields, has_bare_yield, bare_yield_span)
			_collect_yielded_types_in_stmt(c, file_id, s.body, is_async, yields, has_bare_yield, bare_yield_span)
		}
	case ^ast.For_In_Stmt:
		if s != nil {
			_collect_yielded_types_in_expr(c, file_id, s.right, is_async, yields, has_bare_yield, bare_yield_span)
			_collect_yielded_types_in_stmt(c, file_id, s.body, is_async, yields, has_bare_yield, bare_yield_span)
		}
	case ^ast.For_Of_Stmt:
		if s != nil {
			_collect_yielded_types_in_expr(c, file_id, s.right, is_async, yields, has_bare_yield, bare_yield_span)
			_collect_yielded_types_in_stmt(c, file_id, s.body, is_async, yields, has_bare_yield, bare_yield_span)
		}
	case ^ast.Switch_Stmt:
		if s != nil {
			_collect_yielded_types_in_expr(c, file_id, s.discriminant, is_async, yields, has_bare_yield, bare_yield_span)
			for cs in s.cases {
				if cs == nil {
					continue
				}
				_collect_yielded_types_in_expr(c, file_id, cs.test, is_async, yields, has_bare_yield, bare_yield_span)
				for sub in cs.consequent {
					_collect_yielded_types_in_stmt(c, file_id, sub, is_async, yields, has_bare_yield, bare_yield_span)
				}
			}
		}
	case ^ast.Try_Stmt:
		if s != nil {
			if s.block != nil {
				for sub in s.block.body {
					_collect_yielded_types_in_stmt(c, file_id, sub, is_async, yields, has_bare_yield, bare_yield_span)
				}
			}
			if s.handler != nil && s.handler.body != nil {
				for sub in s.handler.body.body {
					_collect_yielded_types_in_stmt(c, file_id, sub, is_async, yields, has_bare_yield, bare_yield_span)
				}
			}
			if s.finalizer != nil {
				for sub in s.finalizer.body {
					_collect_yielded_types_in_stmt(c, file_id, sub, is_async, yields, has_bare_yield, bare_yield_span)
				}
			}
		}
	case ^ast.Return_Stmt:
		if s != nil {
			_collect_yielded_types_in_expr(c, file_id, s.argument, is_async, yields, has_bare_yield, bare_yield_span)
		}
	case ^ast.Throw_Stmt:
		if s != nil {
			_collect_yielded_types_in_expr(c, file_id, s.argument, is_async, yields, has_bare_yield, bare_yield_span)
		}
	}
}

@(private = "file")
_collect_yielded_types_in_expr :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	expr: ast.Expr,
	is_async: bool,
	yields: ^[dynamic]ct.Type_Id,
	has_bare_yield: ^bool = nil,
	bare_yield_span: ^sp.Span = nil,
) {
	if expr == nil {
		return
	}
	#partial switch e in expr {
	case ^ast.Function_Node, ^ast.Arrow_Function_Expr, ^ast.Class_Node:
		// Do not descend into nested function/class boundaries.
		return

	case ^ast.Yield_Expr:
		if e == nil {
			return
		}
		if e.argument == nil {
			if has_bare_yield != nil && !has_bare_yield^ {
				has_bare_yield^ = true
				if bare_yield_span != nil {
					bare_yield_span^ = e.span
				}
			}
			_, _ = append(yields, ct.TYPE_UNDEFINED)
			return
		}
		_collect_yielded_types_in_expr(c, file_id, e.argument, is_async, yields, has_bare_yield, bare_yield_span)
		arg_t := _get_cached_node_type(c, file_id, ast.expr_id(e.argument))
		if arg_t == ct.TYPE_NONE {
			arg_t = check_expr(c, file_id, e.argument)
		}
		if e.delegate {
			del_elem := ct.TYPE_ANY
			if arg_t != ct.TYPE_ANY && arg_t != ct.TYPE_ERROR {
				if el, ok := get_iterable_element_type(c, arg_t); ok {
					del_elem = el
				} else if el2, ok2 := _get_symbol_iterator_element_type(c, arg_t, is_async); ok2 {
					del_elem = el2
				} else if un := _unwrap_generator_type_arg(c, arg_t, 0, is_async); un != arg_t && un != ct.TYPE_NONE {
					del_elem = un
				}
			}
			y_t := unwrap_awaited_type(c, del_elem) if is_async else del_elem
			_, _ = append(yields, y_t)
		} else {
			y_t := unwrap_awaited_type(c, arg_t) if is_async else arg_t
			_, _ = append(yields, y_t)
		}

	case ^ast.Paren_Expr:
		if e != nil {
			_collect_yielded_types_in_expr(c, file_id, e.expression, is_async, yields)
		}
	case ^ast.Await_Expr:
		if e != nil {
			_collect_yielded_types_in_expr(c, file_id, e.argument, is_async, yields)
		}
	case ^ast.Unary_Expr:
		if e != nil {
			_collect_yielded_types_in_expr(c, file_id, e.argument, is_async, yields)
		}
	case ^ast.Binary_Expr:
		if e != nil {
			_collect_yielded_types_in_expr(c, file_id, e.left, is_async, yields)
			_collect_yielded_types_in_expr(c, file_id, e.right, is_async, yields)
		}
	case ^ast.Logical_Expr:
		if e != nil {
			_collect_yielded_types_in_expr(c, file_id, e.left, is_async, yields)
			_collect_yielded_types_in_expr(c, file_id, e.right, is_async, yields)
		}
	case ^ast.Conditional_Expr:
		if e != nil {
			_collect_yielded_types_in_expr(c, file_id, e.test, is_async, yields)
			_collect_yielded_types_in_expr(c, file_id, e.consequent, is_async, yields)
			_collect_yielded_types_in_expr(c, file_id, e.alternate, is_async, yields)
		}
	case ^ast.Assignment_Expr:
		if e != nil {
			_collect_yielded_types_in_expr(c, file_id, e.right, is_async, yields)
		}
	case ^ast.Sequence_Expr:
		if e != nil {
			for sub in e.expressions {
				_collect_yielded_types_in_expr(c, file_id, sub, is_async, yields)
			}
		}
	case ^ast.Call_Expr:
		if e != nil {
			_collect_yielded_types_in_expr(c, file_id, e.callee, is_async, yields)
			for arg in e.arguments {
				if sp_el, is_sp := arg.(^ast.Spread_Element); is_sp && sp_el != nil {
					_collect_yielded_types_in_expr(c, file_id, sp_el.argument, is_async, yields)
				} else if ae, ok := ast.argument_as_expr(arg); ok {
					_collect_yielded_types_in_expr(c, file_id, ae, is_async, yields)
				}
			}
		}
	case ^ast.New_Expr:
		if e != nil {
			_collect_yielded_types_in_expr(c, file_id, e.callee, is_async, yields)
			for arg in e.arguments {
				if sp_el, is_sp := arg.(^ast.Spread_Element); is_sp && sp_el != nil {
					_collect_yielded_types_in_expr(c, file_id, sp_el.argument, is_async, yields)
				} else if ae, ok := ast.argument_as_expr(arg); ok {
					_collect_yielded_types_in_expr(c, file_id, ae, is_async, yields)
				}
			}
		}
	case ^ast.Array_Expr:
		if e != nil {
			for elem in e.elements {
				if sp_el, is_sp := elem.(^ast.Spread_Element); is_sp && sp_el != nil {
					_collect_yielded_types_in_expr(c, file_id, sp_el.argument, is_async, yields)
				} else if ae, ok := ast.array_elem_as_expr(elem); ok {
					_collect_yielded_types_in_expr(c, file_id, ae, is_async, yields)
				}
			}
		}
	case ^ast.Object_Expr:
		if e != nil {
			for prop in e.properties {
				#partial switch pr in prop {
				case ^ast.Object_Property:
					if pr != nil {
						_collect_yielded_types_in_expr(c, file_id, pr.value, is_async, yields)
					}
				case ^ast.Spread_Element:
					if pr != nil {
						_collect_yielded_types_in_expr(c, file_id, pr.argument, is_async, yields)
					}
				}
			}
		}
	case ^ast.Static_Member_Expr:
		if e != nil {
			_collect_yielded_types_in_expr(c, file_id, e.object, is_async, yields)
		}
	case ^ast.Computed_Member_Expr:
		if e != nil {
			_collect_yielded_types_in_expr(c, file_id, e.object, is_async, yields)
			_collect_yielded_types_in_expr(c, file_id, e.expression, is_async, yields)
		}
	case ^ast.Private_Field_Expr:
		if e != nil {
			_collect_yielded_types_in_expr(c, file_id, e.object, is_async, yields)
		}
	case ^ast.Chain_Expr:
		if e != nil {
			switch ce in e.expression {
			case ^ast.Static_Member_Expr:
				_collect_yielded_types_in_expr(c, file_id, ce, is_async, yields)
			case ^ast.Computed_Member_Expr:
				_collect_yielded_types_in_expr(c, file_id, ce, is_async, yields)
			case ^ast.Private_Field_Expr:
				_collect_yielded_types_in_expr(c, file_id, ce, is_async, yields)
			case ^ast.Call_Expr:
				_collect_yielded_types_in_expr(c, file_id, ce, is_async, yields)
			case ^ast.Ts_Non_Null_Expr:
				_collect_yielded_types_in_expr(c, file_id, ce, is_async, yields)
			}
		}
	case ^ast.Template_Literal:
		if e != nil {
			for sub in e.expressions {
				_collect_yielded_types_in_expr(c, file_id, sub, is_async, yields)
			}
		}
	case ^ast.Tagged_Template_Expr:
		if e != nil {
			_collect_yielded_types_in_expr(c, file_id, e.tag, is_async, yields)
			if e.quasi != nil {
				for sub in e.quasi.expressions {
					_collect_yielded_types_in_expr(c, file_id, sub, is_async, yields)
				}
			}
		}
	case ^ast.Ts_As_Expr:
		if e != nil {
			_collect_yielded_types_in_expr(c, file_id, e.expression, is_async, yields)
		}
	case ^ast.Ts_Type_Assertion:
		if e != nil {
			_collect_yielded_types_in_expr(c, file_id, e.expression, is_async, yields)
		}
	case ^ast.Ts_Satisfies_Expr:
		if e != nil {
			_collect_yielded_types_in_expr(c, file_id, e.expression, is_async, yields)
		}
	case ^ast.Ts_Non_Null_Expr:
		if e != nil {
			_collect_yielded_types_in_expr(c, file_id, e.expression, is_async, yields)
		}
	case ^ast.Ts_Instantiation_Expr:
		if e != nil {
			_collect_yielded_types_in_expr(c, file_id, e.expression, is_async, yields)
		}
	case ^ast.Import_Expr:
		if e != nil {
			_collect_yielded_types_in_expr(c, file_id, e.source, is_async, yields)
			_collect_yielded_types_in_expr(c, file_id, e.options, is_async, yields)
		}
	}
}

// =============================================================================
// W1 Conformance Helpers (Index Keys, Super, Object Literals, Spread,
// Truthiness, Comma, TDZ, Init-Order, Private Fields, Destructuring, Dynamic Import)
// =============================================================================

@(private = "file", require_results)
_is_valid_index_key_type :: proc(c: ^Checker, idx_t: ct.Type_Id, depth: int = 0) -> bool {
	if idx_t == ct.TYPE_NONE || depth >= 8 {
		return false
	}
	f := ct.store_flags(&c.store, idx_t)
	valid_mask := ct.TYPE_FLAGS_STRING_LIKE | ct.TYPE_FLAGS_NUMBER_LIKE | ct.TYPE_FLAGS_ES_SYMBOL_LIKE |
		ct.Type_Flags{.Any, .Never, .Error_Flag, .Index}
	if !c.opts.strict_null_checks {
		valid_mask += ct.TYPE_FLAGS_NULLABLE
	}
	if (f & valid_mask) != {} {
		return true
	}
	k := ct.store_kind(&c.store, idx_t)
	if k == .Union {
		if u := ct.store_union(&c.store, idx_t); u != nil && len(u.types) > 0 {
			for m in u.types {
				if !_is_valid_index_key_type(c, m, depth + 1) {
					return false
				}
			}
			return true
		}
	}
	if k == .Intersection {
		if inter := ct.store_intersection(&c.store, idx_t); inter != nil {
			for m in inter.types {
				if _is_valid_index_key_type(c, m, depth + 1) {
					return true
				}
			}
		}
	}
	if k == .Type_Parameter || k == .Indexed_Access || k == .Substitution || k == .Conditional {
		if base := get_base_constraint_type(c, idx_t); base != ct.TYPE_NONE && base != idx_t {
			return _is_valid_index_key_type(c, base, depth + 1)
		}
	}
	return false
}

@(private = "file", require_results)
_is_super_expr :: proc "contextless" (expr: ast.Expr) -> bool {
	if expr == nil {
		return false
	}
	_, ok := ast.expr_without_parens(expr).(^ast.Super_Expr)
	return ok
}

@(private = "file", require_results)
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

@(private = "file")
_Obj_Own_Key_Kind :: enum u8 {
	Value  = 0,
	Getter = 1,
	Setter = 2,
}

@(private = "file")
_Obj_Own_Key :: struct {
	name: str.Atom,
	span: sp.Span,
	kind: _Obj_Own_Key_Kind,
}

@(private = "file")
_check_and_record_obj_own_key :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	span: sp.Span,
	name: str.Atom,
	kind: _Obj_Own_Key_Kind,
	stack: []_Obj_Own_Key,
	slen: ^int,
	heap: ^[dynamic]_Obj_Own_Key,
) {
	if name == str.ATOM_NONE {
		return
	}
	existing := heap[:] if heap.allocator.procedure != nil else stack[:slen^]
	for item in existing {
		if item.name != name {
			continue
		}
		// Allow valid `get x()` + `set x(v)` accessor pair; reject all other duplicates (TS1117).
		is_valid_pair := (item.kind == .Getter && kind == .Setter) || (item.kind == .Setter && kind == .Getter)
		if !is_valid_pair {
			emit_diag(c, file_id, span, diag.DIAG_T_DUPLICATE_IDENTIFIER, "duplicate_property", "unique property name", atom_str(c, name))
			return
		}
	}
	entry := _Obj_Own_Key{name = name, span = span, kind = kind}
	if heap.allocator.procedure == nil {
		if slen^ < len(stack) {
			stack[slen^] = entry
			slen^ += 1
			return
		}
		hb, err := make([dynamic]_Obj_Own_Key, slen^, len(stack) * 2, c.heap_alloc)
		if err != nil {
			return
		}
		copy(hb[:], stack[:slen^])
		heap^ = hb
	}
	_, _ = append(heap, entry)
}

@(private = "file")
_check_spread_overwrites_own_props :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	own_keys: []_Obj_Own_Key,
	spread_t: ct.Type_Id,
	depth: int = 0,
) {
	if depth >= 4 || spread_t == ct.TYPE_NONE {
		return
	}
	sk := ct.store_kind(&c.store, spread_t)
	if sk == .Object {
		ensure_object_members_resolved(c, spread_t)
		sobj := ct.store_object(&c.store, spread_t)
		if sobj == nil {
			return
		}
		is_class_inst := (.Is_Class_Instance in ct.store_object_flags(&c.store, spread_t))
		for item in own_keys {
			if p, found := ct.object_find_prop(&c.store, sobj, item.name); found {
				if (.Optional in p.flags) || (.Private in p.flags) || (.Protected in p.flags) {
					continue
				}
				if is_class_inst && (.Method in p.flags) {
					continue
				}
				emit_diag(c, file_id, item.span, diag.DIAG_T_DUPLICATE_IDENTIFIER, "spread_overwrites_property", "non-overwritten property", atom_str(c, item.name))
			}
		}
		return
	}
	if sk == .Intersection {
		if inter := ct.store_intersection(&c.store, spread_t); inter != nil {
			for m in inter.types {
				_check_spread_overwrites_own_props(c, file_id, own_keys, m, depth + 1)
			}
		}
	}
}

@(private = "file")
_check_computed_property_key_type :: proc(c: ^Checker, file_id: binder.File_Id, span: sp.Span, key_t: ct.Type_Id) {
	if key_t == ct.TYPE_NONE || key_t == ct.TYPE_ANY || key_t == ct.TYPE_ERROR || key_t == ct.TYPE_NEVER {
		return
	}
	if !_is_valid_index_key_type(c, key_t) {
		emit_diag(c, file_id, span, diag.DIAG_T_INVALID_INDEX, "computed_property_key_invalid", "string | number | symbol", type_string(c, key_t))
	}
}

@(private = "file", require_results)
_get_contextual_computed_index_type :: proc(c: ^Checker, ctx: ct.Type_Id, key_t: ct.Type_Id) -> ct.Type_Id {
	if ctx == ct.TYPE_NONE || key_t == ct.TYPE_NONE {
		return ct.TYPE_NONE
	}
	if val_t, ok := get_index_value_of_type(c, ctx, key_t); ok {
		return val_t
	}
	if val_t, ok := get_index_value_of_type(c, ctx, ct.TYPE_STRING); ok {
		return val_t
	}
	return ct.TYPE_NONE
}

@(private = "file")
_record_dyn_computed_value :: proc(
	c: ^Checker,
	key_t, val_t: ct.Type_Id,
	str_acc, num_acc, sym_acc: ^ct.Type_Id,
) {
	kf := ct.store_flags(&c.store, key_t)
	target: ^ct.Type_Id
	if (kf & ct.TYPE_FLAGS_NUMBER_LIKE) != {} {
		target = num_acc
	} else if (kf & ct.TYPE_FLAGS_ES_SYMBOL_LIKE) != {} {
		target = sym_acc
	} else if (kf & (ct.TYPE_FLAGS_STRING_LIKE | ct.Type_Flags{.Any})) != {} || _is_valid_index_key_type(c, key_t) {
		target = str_acc
	} else {
		return
	}
	if target^ == ct.TYPE_NONE {
		target^ = val_t
	} else {
		target^, _ = ct.make_union2(&c.store, target^, val_t)
	}
}

@(private = "file", require_results)
_widen_for_mutable_prop :: proc(c: ^Checker, id: ct.Type_Id) -> ct.Type_Id {
	w := widen_fresh_type(c, id)
	if !c.opts.strict_null_checks && (w == ct.TYPE_NULL || w == ct.TYPE_UNDEFINED) {
		return ct.TYPE_ANY
	}
	return w
}

@(private = "file", require_results)
_is_valid_spread_type :: proc(c: ^Checker, id: ct.Type_Id, depth: int = 0) -> bool {
	if id == ct.TYPE_NONE || depth >= 8 {
		return false
	}
	if id == ct.TYPE_ANY || id == ct.TYPE_ERROR {
		return true
	}
	// Resolve base constraints for instantiable types, then remove definitely-falsy union members (`tsgo`).
	cur := id
	k := ct.store_kind(&c.store, cur)
	if k == .Union {
		u := ct.store_union(&c.store, cur)
		if u == nil || len(u.types) == 0 {
			return false
		}
		u_stack: [16]ct.Type_Id = ---
		u_copy, u_heap := _stack_or_heap_copy(u.types, u_stack[:], c.heap_alloc)
		defer if u_heap {
			delete(u_copy, c.heap_alloc)
		}
		has_non_falsy := false
		for m in u_copy {
			mc := _resolve_spread_constraint(c, m)
			if _is_definitely_falsy_for_spread(c, mc) {
				continue
			}
			has_non_falsy = true
			if !_is_valid_spread_type(c, mc, depth + 1) {
				return false
			}
		}
		return has_non_falsy
	}
	if k == .Intersection {
		inter := ct.store_intersection(&c.store, cur)
		if inter == nil || len(inter.types) == 0 {
			return false
		}
		m_stack: [16]ct.Type_Id = ---
		m_copy, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
		defer if m_heap {
			delete(m_copy, c.heap_alloc)
		}
		// Match `tsgo`: `T & undefined` is falsy/non-object and fails spread validation!
		for m in m_copy {
			if (ct.store_flags(&c.store, m) & ct.TYPE_FLAGS_NULLABLE) != {} {
				return false
			}
		}
		for m in m_copy {
			if _is_valid_spread_type(c, m, depth + 1) {
				return true
			}
		}
		return false
	}
	eff := _resolve_spread_constraint(c, cur)
	if eff != cur {
		return _is_valid_spread_type(c, eff, depth + 1)
	}
	f := ct.store_flags(&c.store, cur)
	// Unconstrained type parameters / instantiable non-primitives are valid spread types in TS 3.2+.
	return k == .Mapped || (f & ct.Type_Flags{.Any, .Error_Flag, .Object, .Non_Primitive, .Type_Parameter, .Indexed_Access, .Conditional, .Substitution}) != {}
}

@(private = "file", require_results)
_resolve_spread_constraint :: proc(c: ^Checker, id: ct.Type_Id) -> ct.Type_Id {
	k := ct.store_kind(&c.store, id)
	if k == .Type_Parameter || k == .Indexed_Access || k == .Conditional || k == .Substitution {
		if base := get_base_constraint_type(c, id); base != ct.TYPE_NONE && base != id && base != ct.TYPE_UNKNOWN {
			return base
		}
	}
	return id
}

@(private = "file", require_results)
_is_definitely_falsy_for_spread :: proc(c: ^Checker, id: ct.Type_Id) -> bool {
	if id == ct.TYPE_NULL || id == ct.TYPE_UNDEFINED || id == ct.TYPE_VOID || id == ct.TYPE_NEVER || id == ct.TYPE_FALSE {
		return true
	}
	if ct.store_kind(&c.store, id) == .Intersection {
		if inter := ct.store_intersection(&c.store, id); inter != nil {
			for m in inter.types {
				if (ct.store_flags(&c.store, m) & (ct.TYPE_FLAGS_NULLABLE | ct.Type_Flags{.Void, .Never})) != {} {
					return true
				}
			}
		}
	}
	if lit := ct.store_literal(&c.store, id); lit != nil {
		#partial switch lit.kind {
		case .String:
			return len(lit.raw_text) == 0
		case .Number:
			return lit.num_val == 0
		case .Boolean:
			return !lit.bool_val
		case .BigInt:
			return lit.raw_text == "0n" || lit.raw_text == "0"
		}
	}
	return false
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

// Return true for JS/TS indirect call idiom `(0, obj.fn)(...)` / `(0, eval)(...)` / `(0, obj.fn)` tagged template.
@(private = "file", require_results)
_is_indirect_call_sequence :: proc(c: ^Checker, file_id: binder.File_Id, e: ^ast.Sequence_Expr) -> bool {
	if c == nil || c.pb == nil || e == nil || len(e.expressions) != 2 || file_id == binder.FILE_ID_NONE {
		return false
	}
	num, is_num := e.expressions[0].(^ast.Numeric_Literal)
	if !is_num || num == nil || num.raw != "0" {
		return false
	}
	right_ok := false
	#partial switch r in e.expressions[1] {
	case ^ast.Static_Member_Expr, ^ast.Computed_Member_Expr, ^ast.Private_Field_Expr:
		right_ok = true
	case ^ast.Ident_Ref:
		right_ok = r != nil && r.name == "eval"
	}
	if !right_ok {
		return false
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || int(e.id) >= len(f.parents) {
		return false
	}
	par_id := f.parents[e.id]
	if par_id == syntax.NODE_ID_NONE || int(par_id) >= len(f.nodes) {
		return false
	}
	if _, is_paren := f.nodes[par_id].(^ast.Paren_Expr); !is_paren {
		return false
	}
	if int(par_id) >= len(f.parents) {
		return false
	}
	gp_id := f.parents[par_id]
	if gp_id == syntax.NODE_ID_NONE || int(gp_id) >= len(f.nodes) {
		return false
	}
	#partial switch gp in f.nodes[gp_id] {
	case ^ast.Call_Expr:
		return gp != nil && ast.expr_id(gp.callee) == par_id
	case ^ast.Tagged_Template_Expr:
		return gp != nil && ast.expr_id(gp.tag) == par_id
	}
	return false
}

@(private = "file", require_results)
_is_yield_value_consumed :: proc(c: ^Checker, file_id: binder.File_Id, e: ^ast.Yield_Expr) -> bool {
	if c == nil || c.pb == nil || e == nil || file_id == binder.FILE_ID_NONE {
		return false
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || int(e.id) >= len(f.parents) {
		return false
	}
	cur := e.id
	for _ in 0 ..< 16 {
		par_id := f.parents[cur]
		if par_id == syntax.NODE_ID_NONE || int(par_id) >= len(f.nodes) {
			return false
		}
		#partial switch par in f.nodes[par_id] {
		case ^ast.Paren_Expr:
			cur = par_id
			continue
		case ^ast.Expr_Stmt:
			return false
		case ^ast.Sequence_Expr:
			if par != nil && len(par.expressions) > 0 && ast.expr_id(par.expressions[len(par.expressions) - 1]) != cur {
				return false
			}
			cur = par_id
			continue
		case ^ast.Unary_Expr:
			if par != nil && par.op == .Void {
				return false
			}
			return true
		case:
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_resolve_dynamic_import_namespace :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	source_expr: ast.Expr,
) -> ct.Type_Id {
	if source_expr == nil {
		return ct.TYPE_ANY
	}
	str_lit, is_str := ast.expr_without_parens(source_expr).(^ast.String_Literal)
	if !is_str || str_lit == nil {
		return ct.TYPE_ANY
	}
	spec := string(str_lit.value)
	target_file, has_edge := binder.program_binder_get_module_edge(c.pb, file_id, spec)
	amb_mod := binder.SYMBOL_ID_NONE
	if has_edge {
		tf := binder.get_file(c.pb, target_file)
		if tf != nil {
			if tf.module_symbol != binder.SYMBOL_ID_NONE {
				ns_t := get_type_of_symbol(c, tf.module_symbol)
				return _ensure_dynamic_import_default_prop(c, tf.module_symbol, ns_t)
			}
			if tf.export_assignment != binder.SYMBOL_ID_NONE {
				return get_type_of_symbol(c, tf.export_assignment)
			}
		}
		amb_mod = binder.get_ambient_module(c.pb, spec)
	} else {
		amb_mod = binder.get_ambient_module(c.pb, spec)
		if amb_mod == binder.SYMBOL_ID_NONE && c.prog != nil {
			if _, matched_sym, ok := program.program_match_ambient_module(c.prog, spec); ok {
				amb_mod = matched_sym
			}
		}
	}
	if amb_mod != binder.SYMBOL_ID_NONE {
		if eq_atom, eq_ok := lookup_pb_atom(c, "export="); eq_ok {
			if mod := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, amb_mod)); mod != nil && mod.exports != binder.SYMBOL_TABLE_ID_NONE {
				if eq_sym, found := binder.symbol_table_pool_get(&c.pb.tables, mod.exports, eq_atom); found {
					return get_type_of_symbol(c, eq_sym)
				}
			}
		}
		return get_type_of_symbol(c, amb_mod)
	}
	return ct.TYPE_ANY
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
	case:
		return
	}

	// Single integer fast-path reject (FALSE for 99.9% of identifier lookups!).
	if ref.span.start >= decl_span.end {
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

	tag := "class_used_before_declaration" if (.Class in sym.flags) else "var_used_before_declaration"
	emit_diag(c, file_id, ref.span, diag.DIAG_T_DEFINITE_ASSIGNMENT, tag, "initialized declaration", ref.name)
}

// Fast-path TS2449 check for namespace-qualified class references (e.g. `class D extends a.C`)
// where `C` is a non-ambient class declared later in the same synchronous execution container.
@(private = "file")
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
_node_in_type_position :: proc "contextless" (f: ^binder.File_Bind_Result, node_id: syntax.Node_Id) -> bool {
	if f == nil || node_id == syntax.NODE_ID_NONE || int(node_id) >= len(f.parents) {
		return false
	}
	cur := f.parents[node_id]
	for _ in 0 ..< 32 {
		if cur == syntax.NODE_ID_NONE || int(cur) >= len(f.nodes) {
			return false
		}
		#partial switch _ in f.nodes[cur] {
		case ^ast.Ts_Type_Query, ^ast.Ts_Type_Reference, ^ast.Ts_Type_Literal, ^ast.Ts_Type_Alias_Declaration:
			return true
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
@(private = "file")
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
_node_has_any_enclosing_class :: proc "contextless" (c: ^Checker, file_id: binder.File_Id, node_id: syntax.Node_Id) -> bool {
	if c == nil || c.pb == nil || file_id == binder.FILE_ID_NONE || node_id == syntax.NODE_ID_NONE {
		return false
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || int(node_id) >= len(f.parents) {
		return false
	}
	cur := f.parents[node_id]
	for _ in 0 ..< 128 {
		if cur == syntax.NODE_ID_NONE || int(cur) >= len(f.nodes) {
			return false
		}
		if _, ok := f.nodes[cur].(^ast.Class_Node); ok {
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
_class_declares_private_name :: proc "contextless" (cls: ^ast.Class_Node, priv_name_no_hash: string) -> bool {
	if cls == nil || cls.body == nil {
		return false
	}
	for elem in cls.body.body {
		#partial switch el in elem {
		case ^ast.Property_Definition:
			if el != nil {
				if pi, ok := el.key.(^ast.Private_Ident); ok && pi != nil && pi.name == priv_name_no_hash {
					return true
				}
			}
		case ^ast.Accessor_Property:
			if el != nil {
				if pi, ok := el.key.(^ast.Private_Ident); ok && pi != nil && pi.name == priv_name_no_hash {
					return true
				}
			}
		case ^ast.Method_Definition:
			if el != nil {
				if pi, ok := el.key.(^ast.Private_Ident); ok && pi != nil && pi.name == priv_name_no_hash {
					return true
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
_innermost_enclosing_class_declaring_private :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	node_id: syntax.Node_Id,
	priv_name_no_hash: string,
) -> binder.Symbol_Id {
	if c == nil || c.pb == nil || file_id == binder.FILE_ID_NONE || node_id == syntax.NODE_ID_NONE {
		return binder.SYMBOL_ID_NONE
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || int(node_id) >= len(f.parents) {
		return binder.SYMBOL_ID_NONE
	}
	cur := f.parents[node_id]
	for _ in 0 ..< 128 {
		if cur == syntax.NODE_ID_NONE || int(cur) >= len(f.nodes) {
			return binder.SYMBOL_ID_NONE
		}
		if cls, ok := f.nodes[cur].(^ast.Class_Node); ok && cls != nil {
			if _class_declares_private_name(cls, priv_name_no_hash) {
				sym_id := _node_symbol(c, file_id, cls.id)
				if sym_id != binder.SYMBOL_ID_NONE {
					return binder.get_canonical_symbol(c.pb, sym_id)
				}
			}
		}
		if int(cur) >= len(f.parents) {
			return binder.SYMBOL_ID_NONE
		}
		cur = f.parents[cur]
	}
	return binder.SYMBOL_ID_NONE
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

// Side-effect-free peek of a destructuring assignment target to provide tuple contextual
// typing for RHS array literals (`[a, b] = [1, "x"]`) without double-evaluating expressions.
@(private = "file", require_results)
_peek_destructuring_contextual_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	target: ast.Assign_Target,
	depth: int = 0,
) -> ct.Type_Id {
	if target == nil || depth >= 4 {
		return ct.TYPE_NONE
	}
	#partial switch t in target {
	case ^ast.Ident_Ref:
		if t != nil {
			if atom, ok := lookup_pb_atom(c, t.name); ok {
				if sym_id := binder.resolve_name(c.pb, file_id, t.id, atom, binder.SYMBOL_VALUE_MASK | {.Alias}); sym_id != binder.SYMBOL_ID_NONE {
					dt := get_type_of_symbol(c, sym_id)
					if dt != ct.TYPE_NONE && dt != ct.TYPE_ERROR {
						return dt
					}
				}
			}
		}
		return ct.TYPE_ANY
	case ^ast.Array_Assign_Target:
		if t == nil {
			return ct.TYPE_NONE
		}
		n := len(t.elements) + (1 if t.rest != nil else 0)
		if n == 0 {
			return eval_tuple_type(c, nil, nil, nil, false)
		}
		et_stack: [8]ct.Type_Id = ---
		et_buf, et_heap := _stack_or_heap_alloc(ct.Type_Id, et_stack[:], n, c.heap_alloc)
		defer if et_heap {
			delete(et_buf, c.heap_alloc)
		}
		ef_stack: [8]ct.Tuple_Elem_Flags = ---
		ef_buf, ef_heap := _stack_or_heap_alloc(ct.Tuple_Elem_Flags, ef_stack[:], n, c.heap_alloc)
		defer if ef_heap {
			delete(ef_buf, c.heap_alloc)
		}
		for raw_el, i in t.elements {
			el_ctx := ct.TYPE_ANY
			switch el in raw_el {
			case ^ast.Elision:
				el_ctx = ct.TYPE_ANY
			case ^ast.Assign_Target_With_Default:
				if el != nil {
					if pt := _peek_destructuring_contextual_type(c, file_id, el.binding, depth + 1); pt != ct.TYPE_NONE {
						el_ctx = pt
					}
				}
			case ast.Assign_Target:
				if pt := _peek_destructuring_contextual_type(c, file_id, el, depth + 1); pt != ct.TYPE_NONE {
					el_ctx = pt
				}
			}
			et_buf[i] = el_ctx
			ef_buf[i] = {.Required}
		}
		if t.rest != nil {
			et_buf[len(t.elements)] = ct.TYPE_ANY
			ef_buf[len(t.elements)] = {.Rest}
		}
		return eval_tuple_type(c, et_buf, ef_buf, nil, false)
	}
	return ct.TYPE_NONE
}

@(private = "package")
_check_destructuring_assign_target :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	target: ast.Assign_Target,
	rhs_t: ct.Type_Id,
) {
	if target == nil {
		return
	}
	switch t in target {
	case ^ast.Invalid_Expr:
		return

	case ^ast.Array_Assign_Target:
		if t == nil {
			return
		}
		if c.opts.strict_null_checks && ct.is_nullable_type(&c.store, rhs_t) {
			emit_diag(c, file_id, t.span, diag.DIAG_T_POSSIBLY_NULLISH, "destructure_nullish", "iterable", type_string(c, rhs_t))
		}
		eff_rhs, _ := ct.get_non_nullable_type(&c.store, rhs_t)
		if !c.opts.strict_null_checks && eff_rhs == ct.TYPE_NEVER && rhs_t != ct.TYPE_NEVER {
			eff_rhs = rhs_t
		}
		iter_elem := ct.TYPE_ANY
		is_iter := false
		if eff_rhs == ct.TYPE_ANY || eff_rhs == ct.TYPE_ERROR || eff_rhs == ct.TYPE_NEVER || eff_rhs == ct.TYPE_SILENT_NEVER {
			iter_elem = eff_rhs
			is_iter = true
		} else if el, ok := get_iterable_element_type(c, eff_rhs); ok {
			iter_elem = el
			is_iter = true
		} else if el2, ok2 := _get_symbol_iterator_element_type(c, eff_rhs, false); ok2 {
			iter_elem = el2
			is_iter = true
		}
		if !is_iter {
			emit_diag(c, file_id, t.span, diag.DIAG_T_NOT_ITERABLE, "destructure_not_iterable", "Iterable", type_string(c, eff_rhs))
			iter_elem = ct.TYPE_ERROR
		} else {
			_check_iterator_next_assignable(c, file_id, t.span, eff_rhs, ct.TYPE_UNDEFINED, false)
		}

		tup_src := _unwrap_destructure_tuple_source(c, eff_rhs)
		is_tup := ct.store_kind(&c.store, tup_src) == .Tuple
		is_union_with_tuple := _type_is_union_with_tuple(c, tup_src)
		for raw_el, idx in t.elements {
			switch el in raw_el {
			case ^ast.Elision:
				continue
			case ^ast.Assign_Target_With_Default:
				if el == nil {
					continue
				}
				el_t := iter_elem
				if is_tup {
					if cur_tup := ct.store_tuple(&c.store, tup_src); cur_tup != nil {
						if te, _, ok := _tuple_elem_type_at_index(c, cur_tup, idx); ok {
							el_t = te
						} else {
							emit_diag(c, file_id, el.span, diag.DIAG_T_INVALID_INDEX, "tuple_destructure_oob", type_string(c, eff_rhs), "")
							el_t = ct.TYPE_UNDEFINED
						}
					}
				} else if is_union_with_tuple {
					union_el, all_oob := _union_tuple_elem_type_at_index(c, tup_src, idx)
					if all_oob {
						emit_diag(c, file_id, el.span, diag.DIAG_T_INVALID_INDEX, "tuple_destructure_oob", type_string(c, eff_rhs), "")
						el_t = ct.TYPE_UNDEFINED
					} else {
						el_t = union_el
					}
				} else {
					el_t = _include_undefined_for_unchecked_index(c, iter_elem)
				}
				def_t := check_expr(c, file_id, el.init)
				eff_el := _combine_destructure_default(c, el_t, def_t)
				_check_destructuring_assign_target(c, file_id, el.binding, eff_el)
			case ast.Assign_Target:
				el_t := iter_elem
				if is_tup {
					if cur_tup := ct.store_tuple(&c.store, tup_src); cur_tup != nil {
						if te, _, ok := _tuple_elem_type_at_index(c, cur_tup, idx); ok {
							el_t = te
						} else {
							emit_diag(c, file_id, ast.assign_target_span(el), diag.DIAG_T_INVALID_INDEX, "tuple_destructure_oob", type_string(c, eff_rhs), "")
							el_t = ct.TYPE_UNDEFINED
						}
					}
				} else if is_union_with_tuple {
					union_el, all_oob := _union_tuple_elem_type_at_index(c, tup_src, idx)
					if all_oob {
						emit_diag(c, file_id, ast.assign_target_span(el), diag.DIAG_T_INVALID_INDEX, "tuple_destructure_oob", type_string(c, eff_rhs), "")
						el_t = ct.TYPE_UNDEFINED
					} else {
						el_t = union_el
					}
				} else {
					el_t = _include_undefined_for_unchecked_index(c, iter_elem)
				}
				_check_destructuring_assign_target(c, file_id, el, el_t)
			}
		}

		if t.rest != nil {
			rest_t := _build_assign_tuple_or_array_rest_type(c, eff_rhs, iter_elem, len(t.elements))
			_check_destructuring_assign_target(c, file_id, t.rest.target, rest_t)
		}

	case ^ast.Object_Assign_Target:
		if t == nil {
			return
		}
		if c.opts.strict_null_checks && ct.is_nullable_type(&c.store, rhs_t) {
			emit_diag(c, file_id, t.span, diag.DIAG_T_POSSIBLY_NULLISH, "destructure_nullish", "non-nullish object", type_string(c, rhs_t))
		}
		eff_rhs, _ := ct.get_non_nullable_type(&c.store, rhs_t)
		if !c.opts.strict_null_checks && eff_rhs == ct.TYPE_NEVER && rhs_t != ct.TYPE_NEVER {
			eff_rhs = rhs_t
		}

		omitted_keys, _ := make([dynamic]str.Atom, 0, len(t.properties), c.heap_alloc)
		defer delete(omitted_keys)

		for prop in t.properties {
			switch p in prop {
			case ^ast.Assign_Target_Property_Ident:
				if p == nil || p.binding == nil {
					continue
				}
				key_atom := intern_str(c, p.binding.name)
				_, _ = append(&omitted_keys, key_atom)
				prop_t := _lookup_destructure_obj_prop(c, file_id, p.span, p.id, eff_rhs, key_atom, p.binding.name, p.init != nil)
				eff_prop_t := prop_t
				if p.init != nil {
					def_t := check_expr(c, file_id, p.init)
					eff_prop_t = _combine_destructure_default(c, prop_t, def_t)
				}
				lhs_t := _check_assign_ident_ref(c, file_id, p.binding, true)
				_ = check_type_assignable_to(c, eff_prop_t, lhs_t, file_id, p.span)

			case ^ast.Assign_Target_Property_Property:
				if p == nil {
					continue
				}
				key_atom, key_ok := _property_key_atom(c, file_id, p.name, p.computed)
				has_default := false
				if _, is_wd := p.binding.(^ast.Assign_Target_With_Default); is_wd {
					has_default = true
				}
				prop_t := ct.TYPE_ANY
				if key_ok {
					_, _ = append(&omitted_keys, key_atom)
					prop_t = _lookup_destructure_obj_prop(c, file_id, p.span, p.id, eff_rhs, key_atom, atom_str(c, key_atom), has_default)
				} else if p.computed {
					if key_expr, is_kexpr := ast.property_key_as_expr(p.name); is_kexpr && key_expr != nil {
						kt := _get_cached_node_type(c, file_id, ast.expr_id(key_expr))
						if kt == ct.TYPE_NONE {
							kt = check_expr(c, file_id, key_expr)
						}
						// TS2537 applies unconditionally in destructuring (even when `noImplicitAny: false`).
						save_nia := c.opts.no_implicit_any
						c.opts.no_implicit_any = true
						prop_t = _lookup_element_access(c, file_id, p.span, eff_rhs, kt, key_expr, p.id)
						c.opts.no_implicit_any = save_nia
					}
				}
				switch b in p.binding {
				case ^ast.Assign_Target_With_Default:
					if b != nil {
						def_t := check_expr(c, file_id, b.init)
						eff_prop_t := _combine_destructure_default(c, prop_t, def_t)
						_check_destructuring_assign_target(c, file_id, b.binding, eff_prop_t)
					}
				case ast.Assign_Target:
					_check_destructuring_assign_target(c, file_id, b, prop_t)
				}
			}
		}

		if t.rest != nil {
			rest_t := _build_assign_object_rest_type(c, eff_rhs, omitted_keys[:])
			_check_destructuring_assign_target(c, file_id, t.rest.target, rest_t)
		}

	case ^ast.Ident_Ref, ^ast.Static_Member_Expr, ^ast.Computed_Member_Expr,
	     ^ast.Private_Field_Expr, ^ast.Ts_As_Expr, ^ast.Ts_Satisfies_Expr,
	     ^ast.Ts_Non_Null_Expr, ^ast.Ts_Type_Assertion:
		lhs_t := _check_assign_target(c, file_id, target, true)
		_ = check_type_assignable_to(c, rhs_t, lhs_t, file_id, ast.assign_target_span(target))
	}
}

@(private = "file", require_results)
_combine_destructure_default :: proc(c: ^Checker, src_t, def_t: ct.Type_Id) -> ct.Type_Id {
	if src_t == ct.TYPE_ANY || src_t == ct.TYPE_ERROR {
		return src_t
	}
	if src_t == ct.TYPE_UNDEFINED {
		return def_t
	}
	nu_src := _strip_undefined_for_default(c, src_t)
	if nu_src == ct.TYPE_NEVER {
		return def_t
	}
	if is_type_assignable_to(c, def_t, nu_src) {
		return nu_src
	}
	res, _ := ct.make_union2(&c.store, nu_src, def_t)
	return res
}

@(private = "file", require_results)
_lookup_destructure_obj_prop :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	span: sp.Span,
	access_node: syntax.Node_Id,
	eff_rhs: ct.Type_Id,
	key_atom: str.Atom,
	key_str: string,
	has_default: bool,
) -> ct.Type_Id {
	if eff_rhs == ct.TYPE_ANY || eff_rhs == ct.TYPE_ERROR {
		return eff_rhs
	}
	if pi, found := get_property_of_type(c, eff_rhs, key_atom); found {
		_check_member_accessibility(c, file_id, span, eff_rhs, pi, key_str, access_node)
		pt := pi.type_id
		if (.Optional in pi.flags) && c.opts.strict_null_checks {
			pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
		}
		return pt
	}
	if _is_numeric_prop_name(key_str) {
		if idx_v, has_idx := get_index_value_of_type(c, eff_rhs, ct.TYPE_NUMBER); has_idx {
			return _include_undefined_for_unchecked_index(c, idx_v)
		}
	}
	if idx_v, has_idx := get_index_value_of_type(c, eff_rhs, ct.TYPE_STRING); has_idx {
		return _include_undefined_for_unchecked_index(c, idx_v)
	}
	if has_default {
		if h := ct.store_header(&c.store, eff_rhs); h != nil && h.kind == .Object && (.Object_Literal in h.object_flags) {
			return ct.TYPE_UNDEFINED
		}
	}
	emit_diag(c, file_id, span, diag.DIAG_T_PROPERTY_NOT_EXIST, "property_not_exist", type_string(c, eff_rhs), key_str)
	return ct.TYPE_ERROR
}

@(private = "file", require_results)
_object_lit_property_key_atom :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	key: ast.Property_Key,
	computed: bool,
) -> (str.Atom, bool) {
	if !computed {
		if num_lit, is_num := key.(^ast.Numeric_Literal); is_num && num_lit != nil {
			// Normalize numeric property keys (`1`, `1.0`, `1.`, `1.00` -> `"1"`) per JS/TS ToNumber semantics.
			lit_t, _ := ct.make_number_literal(&c.store, num_lit.value)
			if lit := ct.store_literal(&c.store, lit_t); lit != nil && len(lit.raw_text) > 0 {
				return intern_str(c, lit.raw_text), true
			}
		}
	}
	return _property_key_atom(c, file_id, key, computed)
}

@(private = "file", require_results)
_is_syntactic_null_or_undefined :: proc(c: ^Checker, file_id: binder.File_Id, expr: ast.Expr) -> bool {
	if expr == nil {
		return false
	}
	cur := ast.expr_without_parens(expr)
	#partial switch e in cur {
	case ^ast.Null_Literal:
		return true
	case ^ast.Ident_Ref:
		if e != nil && e.name == "undefined" {
			if atom, in_pb := lookup_pb_atom(c, e.name); !in_pb ||
				binder.resolve_name(c.pb, file_id, e.id, atom, binder.SYMBOL_VALUE_MASK | {.Alias}) == binder.SYMBOL_ID_NONE {
				return true
			}
		}
	}
	return false
}

// Ensures `export default <expr>` (which uses `.Export_Value` flag) is visible as `.default`
// on a dynamically imported module namespace object even before `SYMBOL_VALUE_MASK` includes `.Export_Value`.
@(private = "file", require_results)
_ensure_dynamic_import_default_prop :: proc(c: ^Checker, mod_sym_id: binder.Symbol_Id, ns_t: ct.Type_Id) -> ct.Type_Id {
	if ct.store_kind(&c.store, ns_t) != .Object {
		return ns_t
	}
	ensure_object_members_resolved(c, ns_t)
	ns_obj := ct.store_object(&c.store, ns_t)
	if ns_obj == nil {
		return ns_t
	}
	if _, has_def := ct.object_find_prop(&c.store, ns_obj, str.ATOM_DEFAULT); has_def {
		return ns_t
	}
	msym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, mod_sym_id))
	if msym == nil || msym.exports == binder.SYMBOL_TABLE_ID_NONE {
		return ns_t
	}
	def_sym_id, found_def := binder.symbol_table_pool_get(&c.pb.tables, msym.exports, str.ATOM_DEFAULT)
	if !found_def {
		return ns_t
	}
	def_sym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, def_sym_id))
	if def_sym == nil || (.Export_Value not_in def_sym.flags) {
		return ns_t
	}
	def_t := get_type_of_symbol(c, def_sym_id)
	out_id, err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	if err != nil {
		return ns_t
	}
	mb_mark := member_builder_push(c)
	defer member_builder_pop(c, mb_mark)
	for p in ct.object_props(&c.store, ns_obj) {
		_ = member_builder_add_prop(c, mb_mark, p)
	}
	_ = member_builder_add_prop(c, mb_mark, ct.Prop_Info{
		name    = str.ATOM_DEFAULT,
		type_id = def_t,
		symbol  = def_sym_id,
		flags   = {.Readonly},
	})
	member_builder_freeze(c, out_id, mb_mark)
	return out_id
}

@(private = "file", require_results)
_is_numeric_prop_name :: proc "contextless" (s: string) -> bool {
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
_build_assign_tuple_or_array_rest_type :: proc(
	c: ^Checker,
	eff_src: ct.Type_Id,
	iter_elem: ct.Type_Id,
	start_idx: int,
) -> ct.Type_Id {
	if ct.store_kind(&c.store, eff_src) != .Tuple {
		return make_array_type(c, iter_elem, false)
	}
	tup := ct.store_tuple(&c.store, eff_src)
	if tup == nil {
		return make_array_type(c, iter_elem, false)
	}
	if start_idx >= len(tup.elem_types) {
		for fl, i in tup.elem_flags {
			if .Rest in fl {
				return make_array_type(c, tup.elem_types[i], false)
			}
		}
		return eval_tuple_type(c, nil, nil, nil, false)
	}
	return eval_tuple_type(c, tup.elem_types[start_idx:], tup.elem_flags[start_idx:], nil, false)
}

@(private = "file", require_results)
_build_assign_object_rest_type :: proc(
	c: ^Checker,
	src_type: ct.Type_Id,
	omitted: []str.Atom,
) -> ct.Type_Id {
	if src_type == ct.TYPE_ANY || src_type == ct.TYPE_ERROR {
		return src_type
	}
	if ct.store_kind(&c.store, src_type) != .Object {
		return ct.TYPE_EMPTY_OBJECT
	}
	ensure_object_members_resolved(c, src_type)
	sobj := ct.store_object(&c.store, src_type)
	if sobj == nil {
		return ct.TYPE_EMPTY_OBJECT
	}
	out_id, err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	if err != nil {
		return ct.TYPE_EMPTY_OBJECT
	}
	mb_mark := member_builder_push(c)
	defer member_builder_pop(c, mb_mark)
	props_stack: [16]ct.Prop_Info = ---
	props_snap, props_heap := _stack_or_heap_copy(ct.object_props(&c.store, sobj), props_stack[:], c.heap_alloc)
	defer if props_heap {
		delete(props_snap, c.heap_alloc)
	}
	for p in props_snap {
		if (.Private in p.flags) || (.Protected in p.flags) {
			continue
		}
		is_omitted := false
		for ok_atom in omitted {
			if p.name == ok_atom {
				is_omitted = true
				break
			}
		}
		if !is_omitted {
			_ = member_builder_add_prop(c, mb_mark, p)
		}
	}
	member_builder_freeze(c, out_id, mb_mark)
	return out_id
}

// Extract `.value` element type from an IteratorResult<T, TReturn> (or union of YieldResult | ReturnResult).
@(private = "file", require_results)
_extract_iterator_result_value_type :: proc(c: ^Checker, res_t: ct.Type_Id) -> (ct.Type_Id, bool) {
	if res_t == ct.TYPE_NONE {
		return ct.TYPE_NONE, false
	}
	if res_t == ct.TYPE_ANY || res_t == ct.TYPE_ERROR {
		return ct.TYPE_ANY, true
	}
	val_atom := intern_str(c, "value")
	done_atom := intern_str(c, "done")
	if ct.store_kind(&c.store, res_t) == .Union {
		u := ct.store_union(&c.store, res_t)
		if u == nil || len(u.types) == 0 {
			return ct.TYPE_NONE, false
		}
		u_stack: [16]ct.Type_Id = ---
		u_copy, u_heap := _stack_or_heap_copy(u.types, u_stack[:], c.heap_alloc)
		defer if u_heap {
			delete(u_copy, c.heap_alloc)
		}
		vals_stack: [16]ct.Type_Id = ---
		vals, vals_heap := _stack_or_heap_alloc(ct.Type_Id, vals_stack[:], len(u_copy), c.heap_alloc)
		defer if vals_heap {
			delete(vals, c.heap_alloc)
		}
		vals_len := 0
		any_obj := false
		for m in u_copy {
			if m == ct.TYPE_ANY {
				return ct.TYPE_ANY, true
			}
			// Skip `IteratorReturnResult` (`{ done: true, value: TReturn }`) when collecting yielded values!
			if dp, has_done := get_property_of_type(c, m, done_atom); has_done {
				any_obj = true
				if dp.type_id == ct.TYPE_TRUE {
					continue
				}
			}
			if vp, has_val := get_property_of_type(c, m, val_atom); has_val {
				any_obj = true
				if vals_len < len(vals) {
					vals[vals_len] = vp.type_id
					vals_len += 1
				}
			}
		}
		if vals_len > 0 {
			out, _ := ct.make_union(&c.store, vals[:vals_len])
			return out, true
		}
		if any_obj {
			return ct.TYPE_ANY, true
		}
		return ct.TYPE_NONE, false
	}
	if vp, has_val := get_property_of_type(c, res_t, val_atom); has_val {
		return vp.type_id, true
	}
	if _, has_done := get_property_of_type(c, res_t, done_atom); has_done {
		return ct.TYPE_ANY, true
	}
	return ct.TYPE_NONE, false
}

// =============================================================================
// Wave-2 Fast-Path & Conformance Helpers
// =============================================================================

// Fast L1 duplicate-property check for object literals WITHOUT `...spread`, avoiding
// allocating or populating `own_keys_stack` / `own_keys_heap` entirely.
@(private = "file")
_check_obj_own_key_no_spread :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	span: sp.Span,
	name: str.Atom,
	kind: _Obj_Own_Key_Kind,
	existing: []ct.Prop_Info,
) {
	if name == str.ATOM_NONE || len(existing) == 0 {
		return
	}
	for ep in existing {
		if ep.name != name {
			continue
		}
		is_valid_pair := (kind == .Getter && (.Set_Accessor in ep.flags) && (.Get_Accessor not_in ep.flags)) ||
			(kind == .Setter && (.Get_Accessor in ep.flags) && (.Set_Accessor not_in ep.flags))
		if !is_valid_pair {
			emit_diag(c, file_id, span, diag.DIAG_T_DUPLICATE_IDENTIFIER, "duplicate_property", "unique property name", atom_str(c, name))
			return
		}
	}
}

// 1-nanosecond pre-filter for `_check_property_used_before_init` (TS2729):
// skips every non-`this` / non-current-class-ident member access without walking `f.parents`.
@(private = "file", require_results)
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

// Match TypeScript `someType(contextualType, isMutableArrayLikeType)` (`checker.ts:33399`):
// returns true iff `ctx` (or any union/constraint constituent) is a mutable `T[]` / `Array<T>`
// or mutable tuple (not `readonly T[]`, `ReadonlyArray<T>`, or `readonly [...]`).
@(private = "file", require_results)
_has_mutable_array_like_type :: proc(c: ^Checker, ctx: ct.Type_Id, depth: int = 0) -> bool {
	if ctx == ct.TYPE_NONE || depth >= 6 {
		return false
	}
	if _, is_ro, is_arr := get_array_element_type(c, ctx); is_arr {
		return !is_ro
	}
	k := ct.store_kind(&c.store, ctx)
	if k == .Tuple {
		if tup := ct.store_tuple(&c.store, ctx); tup != nil {
			return !tup.is_readonly
		}
		return false
	}
	if k == .Union {
		if u := ct.store_union(&c.store, ctx); u != nil {
			for m in u.types {
				if _has_mutable_array_like_type(c, m, depth + 1) {
					return true
				}
			}
		}
		return false
	}
	if k == .Intersection {
		if inter := ct.store_intersection(&c.store, ctx); inter != nil {
			for m in inter.types {
				if _has_mutable_array_like_type(c, m, depth + 1) {
					return true
				}
			}
		}
		return false
	}
	if k == .Type_Parameter {
		if con := get_type_param_constraint(c, ctx); con != ct.TYPE_NONE && con != ctx {
			return _has_mutable_array_like_type(c, con, depth + 1)
		}
	}
	return false
}

// Union-aware wrapper around `_unwrap_generator_type_arg` so contextual return types like
// `Generator<0, 0, 1> | AsyncGenerator<0, 0, 1>` unwrap matching sync/async generator type args!
@(private = "file", require_results)
_unwrap_generator_type_arg_union :: proc(
	c: ^Checker,
	ret_t: ct.Type_Id,
	arg_index: int,
	is_async: bool,
	depth: int = 0,
) -> ct.Type_Id {
	if ret_t == ct.TYPE_NONE || ret_t == ct.TYPE_ANY || ret_t == ct.TYPE_ERROR || depth >= 6 {
		return ret_t
	}
	if ct.store_kind(&c.store, ret_t) != .Union {
		return _unwrap_generator_type_arg(c, ret_t, arg_index, is_async)
	}
	u := ct.store_union(&c.store, ret_t)
	if u == nil || len(u.types) == 0 {
		return ret_t
	}
	u_stack: [16]ct.Type_Id = ---
	members, m_heap := _stack_or_heap_copy(u.types, u_stack[:], c.heap_alloc)
	defer if m_heap {
		delete(members, c.heap_alloc)
	}
	out_stack: [16]ct.Type_Id = ---
	out_buf, out_heap := _stack_or_heap_alloc(ct.Type_Id, out_stack[:], len(members), c.heap_alloc)
	defer if out_heap {
		delete(out_buf, c.heap_alloc)
	}
	out_n := 0
	for m in members {
		// Prefer members matching async vs sync generator when both exist in the union.
		if h := ct.store_header(&c.store, m); h != nil && h.kind == .Object && (.Reference in h.object_flags) {
			if obj := ct.store_object(&c.store, m); obj != nil {
				name := atom_str(c, obj.name)
				is_async_name := name == "AsyncGenerator" || name == "AsyncIterator" || name == "AsyncIterableIterator" || name == "AsyncIterable"
				is_sync_name := name == "Generator" || name == "Iterator" || name == "IterableIterator" || name == "Iterable"
				if (is_async && is_sync_name) || (!is_async && is_async_name) {
					continue
				}
			}
		}
		un := _unwrap_generator_type_arg(c, m, arg_index, is_async)
		if un != m && un != ct.TYPE_NONE && out_n < len(out_buf) {
			out_buf[out_n] = un
			out_n += 1
		}
	}
	if out_n == 0 {
		// Fallback: unwrap any generator member in the union regardless of async/sync name.
		for m in members {
			un := _unwrap_generator_type_arg(c, m, arg_index, is_async)
			if un != m && un != ct.TYPE_NONE && out_n < len(out_buf) {
				out_buf[out_n] = un
				out_n += 1
			}
		}
	}
	if out_n == 0 {
		return ret_t
	}
	if out_n == 1 {
		return out_buf[0]
	}
	res, _ := ct.make_union(&c.store, out_buf[:out_n])
	return res
}

// Match TypeScript `getContextualSignature` (`checker.ts:33239-33262`):
// combine contextual union call signatures ONLY when all have identical parameter lists
// (ignoring `this` and return types); return `SIG_ID_NONE` otherwise!
@(private = "file", require_results)
_combine_contextual_union_signatures :: proc(c: ^Checker, sigs: []ct.Sig_Id) -> ct.Sig_Id {
	if len(sigs) == 0 {
		return ct.SIG_ID_NONE
	}
	if len(sigs) == 1 {
		return sigs[0]
	}
	base_ptr := ct.store_signature(&c.store, sigs[0])
	if base_ptr == nil || len(base_ptr.type_params) > 0 {
		return ct.SIG_ID_NONE
	}
	base := base_ptr^
	ret_buf: [32]ct.Type_Id
	ret_n := 0
	if base.return_type != ct.TYPE_NONE {
		ret_buf[0] = base.return_type
		ret_n = 1
	}

	for sid in sigs[1:] {
		cur := ct.store_signature(&c.store, sid)
		if cur == nil || len(cur.type_params) > 0 {
			return ct.SIG_ID_NONE
		}
		if len(cur.params) != len(base.params) || cur.has_rest != base.has_rest || cur.min_arg_count != base.min_arg_count {
			return ct.SIG_ID_NONE
		}
		for i in 0 ..< len(base.params) {
			bp := base.params[i]
			cp := cur.params[i]
			if bp.is_optional != cp.is_optional || bp.is_rest != cp.is_rest {
				return ct.SIG_ID_NONE
			}
			if !is_type_identical_to(c, bp.type_id, cp.type_id) {
				return ct.SIG_ID_NONE
			}
		}
		if cur.return_type != ct.TYPE_NONE && ret_n < len(ret_buf) {
			ret_buf[ret_n] = cur.return_type
			ret_n += 1
		}
	}

	ret_t := ct.TYPE_VOID
	if ret_n == 1 {
		ret_t = ret_buf[0]
	} else if ret_n > 1 {
		ret_t, _ = ct.make_union(&c.store, ret_buf[:ret_n])
	}
	synth := base
	synth.return_type = ret_t
	synth.decl = binder.NODE_REF_NONE
	synth.target = ct.SIG_ID_NONE
	synth.mapper = ct.MAPPER_ID_NONE
	sid, err := ct.store_add_signature(&c.store, synth)
	if err != nil {
		return ct.SIG_ID_NONE
	}
	return sid
}

// Look up `prop_atom` on a `super` base object type while substituting the base class's
// polymorphic `this_type` with the derived class's `c.cur_this_type` (instead of collapsing
// `this` to `SomeBaseClass`, fixing `superPropertyAccessNoError.ts`!).
@(private = "file", require_results)
_super_prop_with_derived_this :: proc(
	c: ^Checker,
	obj_t: ct.Type_Id,
	prop_atom: str.Atom,
) -> (ct.Prop_Info, bool) {
	if c.cur_this_type == ct.TYPE_NONE || ct.store_kind(&c.store, obj_t) != .Object {
		return {}, false
	}
	h := ct.store_header(&c.store, obj_t)
	if h == nil {
		return {}, false
	}
	if .Reference in h.object_flags {
		ref_obj := ct.store_object(&c.store, obj_t)
		if ref_obj == nil || ref_obj.target == ct.TYPE_NONE {
			return {}, false
		}
		target := ref_obj.target
		ensure_object_members_resolved(c, target)
		tobj := ct.store_object(&c.store, target)
		if tobj == nil || tobj.this_type == ct.TYPE_NONE {
			return {}, false
		}
		raw_p, ok := ct.object_find_prop(&c.store, tobj, prop_atom)
		if !ok {
			return {}, false
		}
		prop := raw_p^
		tparams := ct.object_type_params(&c.store, tobj)
		targs := ct.object_type_args(&c.store, ref_obj)
		n := min(len(tparams), len(targs))
		src_stack: [16]ct.Type_Id = ---
		dst_stack: [16]ct.Type_Id = ---
		src_buf, src_heap := _stack_or_heap_alloc(ct.Type_Id, src_stack[:], n + 1, c.heap_alloc)
		dst_buf, dst_heap := _stack_or_heap_alloc(ct.Type_Id, dst_stack[:], n + 1, c.heap_alloc)
		defer {
			if src_heap { delete(src_buf, c.heap_alloc) }
			if dst_heap { delete(dst_buf, c.heap_alloc) }
		}
		for i in 0 ..< n {
			src_buf[i] = tparams[i]
			dst_buf[i] = targs[i]
		}
		src_buf[n] = tobj.this_type
		dst_buf[n] = c.cur_this_type
		if mapper, merr := ct.make_array_mapper(&c.store, src_buf[:n + 1], dst_buf[:n + 1]); merr == nil {
			prop.type_id = instantiate_type(c, prop.type_id, mapper)
			if prop.write_type_id != ct.TYPE_NONE {
				prop.write_type_id = instantiate_type(c, prop.write_type_id, mapper)
			}
		}
		return prop, true
	}

	ensure_object_members_resolved(c, obj_t)
	obj := ct.store_object(&c.store, obj_t)
	if obj == nil || obj.this_type == ct.TYPE_NONE {
		return {}, false
	}
	raw_p, ok := ct.object_find_prop(&c.store, obj, prop_atom)
	if !ok {
		return {}, false
	}
	prop := raw_p^
	src_one := [1]ct.Type_Id{obj.this_type}
	dst_one := [1]ct.Type_Id{c.cur_this_type}
	if mapper, merr := ct.make_array_mapper(&c.store, src_one[:], dst_one[:]); merr == nil {
		prop.type_id = instantiate_type(c, prop.type_id, mapper)
		if prop.write_type_id != ct.TYPE_NONE {
			prop.write_type_id = instantiate_type(c, prop.write_type_id, mapper)
		}
	}
	return prop, true
}

// TS2855 / TS2340: Instance class fields (not methods or accessors) defined by a parent class
// cannot be accessed via `super.x` (they live on the instance, not `Base.prototype`).
@(private = "file")
_check_super_instance_field_access :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	span: sp.Span,
	obj_t: ct.Type_Id,
	prop: ct.Prop_Info,
	prop_str: string,
) {
	if c.diags == nil || (.Is_Class_Instance not_in ct.store_object_flags(&c.store, obj_t)) {
		return
	}
	if (.Method in prop.flags) || (.Get_Accessor in prop.flags) || (.Set_Accessor in prop.flags) {
		return
	}
	if prop.decl.file == binder.FILE_ID_NONE || prop.decl.node == syntax.NODE_ID_NONE {
		return
	}
	df := binder.get_file(c.pb, prop.decl.file)
	if df == nil || int(prop.decl.node) >= len(df.nodes) {
		return
	}
	#partial switch dn in df.nodes[prop.decl.node] {
	case ^ast.Property_Definition:
		if dn != nil && (.Static not_in dn.flags) {
			emit_diag(c, file_id, span, diag.DIAG_S_INVALID_SUPER, "super_property_field_access", "method or accessor", prop_str)
		}
	case ^ast.Formal_Parameter:
		if dn != nil {
			emit_diag(c, file_id, span, diag.DIAG_S_INVALID_SUPER, "super_property_field_access", "method or accessor", prop_str)
		}
	}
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

@(private = "file", require_results)
_property_key_span :: proc "contextless" (key: ast.Property_Key) -> (sp.Span, bool) {
	if expr, ok := ast.property_key_as_expr(key); ok && expr != nil {
		return ast.expr_span(expr), true
	}
	return {}, false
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

// Returns true iff `c.cur_this_type` was inherited from an enclosing object literal's `ThisType<T>`
// marker (not from an enclosing class method or standalone function).
@(private = "file", require_results)
_is_inherited_contextual_this_type :: proc(c: ^Checker, file_id: binder.File_Id, e: ^ast.Object_Expr) -> bool {
	if c == nil || c.pb == nil || e == nil || c.cur_this_type == ct.TYPE_NONE {
		return false
	}
	if c.cur_class_sym != binder.SYMBOL_ID_NONE {
		inst := get_declared_type_of_symbol(c, c.cur_class_sym)
		ctor := get_type_of_symbol(c, c.cur_class_sym)
		if c.cur_this_type == inst || c.cur_this_type == ctor {
			return false
		}
		if obj := ct.store_object(&c.store, inst); obj != nil && obj.this_type == c.cur_this_type {
			return false
		}
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || int(e.id) >= len(f.parents) {
		return false
	}
	cur := f.parents[e.id]
	for _ in 0 ..< 32 {
		if cur == syntax.NODE_ID_NONE || int(cur) >= len(f.nodes) {
			return false
		}
		#partial switch _ in f.nodes[cur] {
		case ^ast.Object_Expr:
			return true
		case ^ast.Function_Node, ^ast.Arrow_Function_Expr, ^ast.Class_Node, ^ast.Program:
			return false
		}
		if int(cur) >= len(f.parents) {
			return false
		}
		cur = f.parents[cur]
	}
	return false
}

// TS2540 on `globalThis.globalThis = ...` and `globalThis.<const_global> = ...`.
@(private = "file")
_check_global_this_readonly_assign :: proc(c: ^Checker, file_id: binder.File_Id, e: ^ast.Static_Member_Expr) {
	ref, is_ref := ast.expr_without_parens(e.object).(^ast.Ident_Ref)
	if !is_ref || ref == nil || ref.name != "globalThis" {
		return
	}
	if e.property.name == "globalThis" {
		emit_diag(c, file_id, e.property.span, diag.DIAG_T_READONLY_ASSIGN, "readonly_property_assign", "writable property", e.property.name)
		return
	}
	if prop_atom, in_pb := lookup_pb_atom(c, e.property.name); in_pb {
		if gsym_id, ok := binder.symbol_table_pool_get(&c.pb.tables, c.pb.globals, prop_atom); ok {
			if gsym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, gsym_id)); gsym != nil && (.Const_Variable in gsym.flags) {
				emit_diag(c, file_id, e.property.span, diag.DIAG_T_READONLY_ASSIGN, "readonly_property_assign", "writable property", e.property.name)
			}
		}
	}
}

// Check if any ancestor class of `cls_sym` declares `prop_atom`.
@(private = "file", require_results)
_class_ancestor_has_prop :: proc(c: ^Checker, cls_sym: binder.Symbol_Id, prop_atom: str.Atom) -> bool {
	inst := get_declared_type_of_symbol(c, cls_sym)
	ensure_object_members_resolved(c, inst)
	obj := ct.store_object(&c.store, inst)
	if obj == nil {
		return false
	}
	for bt in ct.object_base_types(&c.store, obj) {
		if _, found := get_property_of_type(c, bt, prop_atom); found {
			return true
		}
	}
	return false
}

// Syntactic non-nullish literal check for TS2869 (`false ?? true`, `"" ?? x`, `{} ?? x`, etc.).
@(private = "file", require_results)
_is_always_non_nullish_syntax :: proc "contextless" (expr: ast.Expr) -> bool {
	if expr == nil {
		return false
	}
	cur := ast.expr_without_parens(expr)
	#partial switch _ in cur {
	case ^ast.Boolean_Literal, ^ast.Numeric_Literal, ^ast.BigInt_Literal, ^ast.String_Literal,
	     ^ast.RegExp_Literal, ^ast.Template_Literal, ^ast.Object_Expr, ^ast.Array_Expr,
	     ^ast.Function_Node, ^ast.Arrow_Function_Expr, ^ast.Class_Node:
		return true
	}
	return false
}

// =============================================================================
// Final Parity Helpers (Object Literal Accessors, Computed Literal Unions,
// Logical Truthiness, Subtype Reduction, Mixins, `new.target`, Iterator `TNext`)
// =============================================================================

// Emit optional properties for computed literal-union keys (`{ ...node, [prop]: val }`
// where `prop: 'withinGroup' | 'orderBy'`), matching `tsgo` instead of creating a
// conflicting `[x: string]` index signature.
@(private = "file", require_results)
_try_add_computed_literal_union_props :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	decl_node: syntax.Node_Id,
	mark: Member_Builder_Mark,
	fresh_diffs: ^_Fresh_Reg_Diff_Buf,
	dyn_key_t, val_t: ct.Type_Id,
) -> bool {
	if ct.store_kind(&c.store, dyn_key_t) != .Union {
		return false
	}
	u := ct.store_union(&c.store, dyn_key_t)
	if u == nil || len(u.types) == 0 || len(u.types) > 32 {
		return false
	}
	keys_buf: [32]str.Atom
	kn := 0
	for m in u.types {
		lit := ct.store_literal(&c.store, m)
		if lit == nil || (lit.kind != .String && lit.kind != .Number) {
			return false
		}
		ka := lit.str_atom if lit.kind == .String else intern_str(c, lit.raw_text)
		if ka == str.ATOM_NONE {
			return false
		}
		keys_buf[kn] = ka
		kn += 1
	}
	for ka in keys_buf[:kn] {
		pf := ct.Prop_Flags{.Optional}
		if c.in_const_context {
			pf += {.Readonly}
		}
		pinfo := ct.Prop_Info{
			name    = ka,
			type_id = val_t,
			decl    = binder.Node_Ref{file = file_id, node = decl_node},
			flags   = pf,
		}
		_merge_single_spread_prop(c, mark, fresh_diffs, pinfo)
	}
	return true
}

// Cross-contextualize an unannotated object-literal `get` accessor from a sibling `set`
// accessor's parameter type annotation (regardless of declaration order).
@(private = "file", require_results)
_find_sibling_setter_param_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Object_Expr,
	key_atom: str.Atom,
) -> ct.Type_Id {
	if e == nil || key_atom == str.ATOM_NONE {
		return ct.TYPE_NONE
	}
	for pk in e.properties {
		mp, is_mp := pk.(^ast.Object_Method_Property)
		if !is_mp || mp == nil || mp.kind != .Set || mp.value == nil || (.Computed in mp.flags) {
			continue
		}
		ka, ok := _object_lit_property_key_atom(c, file_id, mp.key, false)
		if !ok || ka != key_atom {
			continue
		}
		if mp.value.params != nil && len(mp.value.params.items) > 0 {
			p0 := &mp.value.params.items[0]
			if p0.type_annotation != nil {
				return get_type_from_type_annotation(c, file_id, p0.type_annotation)
			}
		}
	}
	return ct.TYPE_NONE
}

// Cross-contextualize an unannotated object-literal `set` accessor from a sibling `get`
// accessor declared AFTER the setter.
@(private = "file", require_results)
_find_sibling_getter_return_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Object_Expr,
	key_atom: str.Atom,
) -> ct.Type_Id {
	if e == nil || key_atom == str.ATOM_NONE {
		return ct.TYPE_NONE
	}
	for pk in e.properties {
		mp, is_mp := pk.(^ast.Object_Method_Property)
		if !is_mp || mp == nil || mp.kind != .Get || mp.value == nil || (.Computed in mp.flags) {
			continue
		}
		ka, ok := _object_lit_property_key_atom(c, file_id, mp.key, false)
		if !ok || ka != key_atom {
			continue
		}
		if mp.value.return_type != nil {
			if ann := get_type_from_type_annotation(c, file_id, mp.value.return_type); ann != ct.TYPE_NONE {
				return ann
			}
		}
		if mp.value.body != nil {
			save_diags := c.diags
			c.diags = nil
			c.flow_state.eval_depth += 1
			inferred := _infer_function_body_return_type(c, file_id, mp.value.body, false, false)
			c.flow_state.eval_depth -= 1
			c.diags = save_diags
			if inferred != ct.TYPE_NONE && inferred != ct.TYPE_ERROR {
				return inferred
			}
		}
	}
	return ct.TYPE_NONE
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

@(private = "file", require_results)
_is_empty_or_weak_object_type :: proc(c: ^Checker, id: ct.Type_Id) -> bool {
	h := ct.store_header(&c.store, id)
	if h == nil || h.kind != .Object {
		return false
	}
	if (.Reference in h.object_flags) || (.Class in h.object_flags) {
		return false
	}
	obj := ct.store_object(&c.store, id)
	if obj == nil {
		return false
	}
	if len(ct.object_call_sigs(&c.store, obj)) > 0 || len(ct.object_construct_sigs(&c.store, obj)) > 0 ||
		len(ct.object_index_infos(&c.store, obj)) > 0 {
		return false
	}
	props := ct.object_props(&c.store, obj)
	if len(props) == 0 {
		return true
	}
	for p in props {
		if .Optional not_in p.flags {
			return false
		}
	}
	return true
}

// Guarded subtype check for conditional / array `UnionReductionSubtype` & `getBestCommonType`:
// prevents collapsing `{ a: 1 } | {}` -> `{}` or `{ a: 1, b: 2 } | { a: 1 }` -> `{ a: 1 }`
// when both are anonymous object literals!
@(private = "file", require_results)
_can_subtype_reduce_union_pair :: proc(c: ^Checker, sub, sup: ct.Type_Id) -> bool {
	if sub == sup {
		return true
	}
	if sup == ct.TYPE_UNKNOWN || sup == ct.TYPE_ANY {
		return true
	}
	if _is_empty_or_weak_object_type(c, sup) {
		return false
	}
	sh := ct.store_header(&c.store, sub)
	th := ct.store_header(&c.store, sup)
	if sh != nil && th != nil && sh.kind == .Object && th.kind == .Object &&
		(.Object_Literal in sh.object_flags) && (.Object_Literal in th.object_flags) {
		// Do not collapse distinct anonymous object literals into a smaller supertype literal.
		return false
	}
	return is_type_subtype_of(c, sub, sup)
}

@(private = "file", require_results)
_is_mixin_construct_signature :: proc(c: ^Checker, sid: ct.Sig_Id) -> bool {
	sig := ct.store_signature(&c.store, sid)
	if sig == nil || len(sig.type_params) > 0 || !sig.has_rest || len(sig.params) != 1 {
		return false
	}
	rest_t := sig.params[0].type_id
	if rest_t == ct.TYPE_ANY {
		return true
	}
	if el, _, is_arr := get_array_element_type(c, rest_t); is_arr && el == ct.TYPE_ANY {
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

// Validate `TNext` compatibility when consuming a `Generator` / `AsyncGenerator` / `Iterator`
// via spread `[...g]`, array destructuring `[x] = g`, or `yield* g` (`TS2763..TS2766`).
@(private = "file")
_check_iterator_next_assignable :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	span: sp.Span,
	iter_t: ct.Type_Id,
	expected_next: ct.Type_Id,
	is_async: bool,
) {
	if !c.opts.strict_null_checks || iter_t == ct.TYPE_ANY || iter_t == ct.TYPE_ERROR ||
		expected_next == ct.TYPE_ANY || expected_next == ct.TYPE_ERROR || expected_next == ct.TYPE_NONE {
		return
	}
	tnext := _unwrap_generator_type_arg(c, iter_t, 2, is_async)
	if tnext == ct.TYPE_NONE || tnext == iter_t || tnext == ct.TYPE_ANY || tnext == ct.TYPE_UNKNOWN || tnext == ct.TYPE_ERROR {
		return
	}
	if !is_type_assignable_to(c, expected_next, tnext) {
		emit_assign_error(
			c,
			file_id,
			span,
			diag.DIAG_T_TYPE_NOT_ASSIGNABLE,
			expected_next,
			tnext,
			"iterator_next_not_assignable",
			"iterator 'next' parameter type is incompatible",
		)
	}
}
