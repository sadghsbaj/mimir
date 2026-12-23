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
	if c == nil || expr == nil {
		return ct.TYPE_ERROR
	}
	id := ast.expr_id(expr)
	// Return cached result when no new contextual type overrides it.
	if contextual == ct.TYPE_NONE && !c.in_const_context {
		if cached := _get_cached_node_type(c, file_id, id); cached != ct.TYPE_NONE {
			return cached
		}
	}

	// Reset per-expression instantiation budget on entry ONLY (matching tsgo checkExpressionEx —
	// NEVER reset on exit, which would zero an outer recursive expression's counter!).
	c.instantiation_count = 0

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

	res := _check_expr_inner(c, file_id, expr, contextual)
	if res == ct.TYPE_NONE {
		res = ct.TYPE_ANY
	}
	if c.flow_state.eval_depth == 0 {
		_cache_node_type(c, file_id, id, res)
	}
	return res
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
		return ct.TYPE_ANY

	case ^ast.Super_Expr:
		return _check_super_expr(c)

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
		for sub, i in e.expressions {
			ctx_t := contextual if i == len(e.expressions) - 1 else ct.TYPE_NONE
			last = check_expr(c, file_id, sub, ctx_t)
		}
		return last

	case ^ast.Await_Expr:
		if e == nil {
			return ct.TYPE_ERROR
		}
		arg_ctx := ct.TYPE_NONE
		if contextual != ct.TYPE_NONE {
			arg_ctx, _ = ct.make_union2(&c.store, contextual, make_promise_type(c, contextual))
		}
		arg_t := check_expr(c, file_id, e.argument, arg_ctx)
		return unwrap_awaited_type(c, arg_t)

	case ^ast.Yield_Expr:
		yield_expected := ct.TYPE_NONE
		next_t := ct.TYPE_ANY
		if c.in_generator && c.cur_return_type != ct.TYPE_NONE {
			yield_expected = _unwrap_generator_type_arg(c, c.cur_return_type, 0, c.in_async)
			if nt := _unwrap_generator_type_arg(c, c.cur_return_type, 2, false); nt != ct.TYPE_NONE && nt != c.cur_return_type {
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
		return next_t

	case ^ast.Import_Meta:
		return ct.TYPE_NON_PRIMITIVE_OBJECT

	case ^ast.New_Target:
		return ct.TYPE_ANY

	case ^ast.Import_Expr:
		if e != nil {
			_ = check_expr(c, file_id, e.source)
			if e.options != nil {
				_ = check_expr(c, file_id, e.options)
			}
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
		return _check_type_assertion(c, file_id, e.expression, e.type_annotation, e.span)

	case ^ast.Ts_Type_Assertion:
		if e == nil {
			return ct.TYPE_ERROR
		}
		if c.opts.erasable_syntax_only && !_expr_is_declaration_file(c, file_id) {
			emit_diag(c, file_id, e.span, diag.DIAG_T_NON_ERASABLE_SYNTAX, "erasable_syntax_only", "erasable syntax", "angle-bracket type assertion")
		}
		return _check_type_assertion(c, file_id, e.expression, e.type_annotation, e.span)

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
		nn, _ := ct.get_non_nullable_type(&c.store, inner_t)
		return nn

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
			return ct.TYPE_ANY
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
			return ct.TYPE_ANY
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
		if binder.symbol_is_type_only_alias(sym) {
			emit_diag(c, file_id, ref.span, diag.DIAG_T_TYPE_ONLY_VALUE, "type_only_import_as_value", "value", ref.name)
			return ct.TYPE_ERROR
		}
		if target_sym, ok := _resolve_alias(c, sym_id); ok {
			ts := binder.get_symbol(c.pb, target_sym)
			eff_sym = ts
			if ts != nil && (ts.flags & binder.SYMBOL_VALUE_MASK) == {} {
				emit_diag(c, file_id, ref.span, diag.DIAG_T_TYPE_ONLY_VALUE, "type_only_as_value", "value", ref.name)
				return ct.TYPE_ERROR
			}
		}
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

	return resolve_call_overloads(c, file_id, e.span, sigs, e.type_arguments, interp_args, false, tpl_strings_t)
}

@(private = "file", require_results)
_check_super_expr :: proc(c: ^Checker) -> ct.Type_Id {
	if c.cur_class_sym == binder.SYMBOL_ID_NONE {
		return ct.TYPE_ANY
	}
	inst := get_declared_type_of_symbol(c, c.cur_class_sym)
	ensure_object_members_resolved(c, inst)
	obj := ct.store_object(&c.store, inst)
	if bases := ct.object_base_types(&c.store, obj); len(bases) > 0 {
		// Return constructor type when called as `super(...)`, or base instance for `super.method()`.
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

	for prop_kind in e.properties {
		switch pk in prop_kind {
		case ^ast.Object_Property:
			if pk == nil {
				continue
			}
			key_atom, key_ok := _property_key_atom(c, file_id, ast.object_property_key(pk), .Computed in pk.flags)
			if !key_ok && (.Computed in pk.flags) {
				if key_expr, is_kexpr := ast.property_key_as_expr(ast.object_property_key(pk)); is_kexpr && key_expr != nil {
					kt := _get_cached_node_type(c, file_id, ast.expr_id(key_expr))
					if kt != ct.TYPE_NONE && ct.store_kind(&c.store, kt) == .Unique_Symbol {
						key_atom = _unique_symbol_key_atom(c, kt)
						key_ok = key_atom != str.ATOM_NONE
					}
				}
			}
			prop_ctx := _get_contextual_property_type(c, effective_ctx, key_atom) if key_ok else ct.TYPE_NONE
			raw_val_t: ct.Type_Id
			if fn_val, is_fn := ast.expr_without_parens(pk.value).(^ast.Function_Node); is_fn && fn_val != nil {
				// Function expressions assigned directly to an object literal property bind `this` to the object.
				if obj_method_this == ct.TYPE_NONE {
					obj_method_this = _resolve_obj_literal_method_this(c, ctx_this, effective_ctx)
				}
				save_prop_this := c.cur_this_type
				c.cur_this_type = obj_method_this
				raw_val_t = _check_function_expr(c, file_id, fn_val, prop_ctx, false, true)
				c.cur_this_type = save_prop_this
				_cache_node_type(c, file_id, ast.expr_id(pk.value), raw_val_t)
			} else {
				raw_val_t = check_expr(c, file_id, pk.value, prop_ctx)
			}
			reg_val_t := raw_val_t
			if c.in_const_context {
				reg_val_t = ct.get_regular_type(&c.store, raw_val_t)
			} else if !_context_prefers_literal(c, prop_ctx) {
				reg_val_t = widen_fresh_type(c, raw_val_t)
			} else {
				reg_val_t = ct.get_regular_type(&c.store, raw_val_t)
			}
			if !key_ok {
				continue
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
			key_atom, key_ok := _property_key_atom(c, file_id, pk.key, .Computed in pk.flags)
			prop_ctx := _get_contextual_property_type(c, effective_ctx, key_atom) if key_ok else ct.TYPE_NONE

			// Object literal methods/getters/setters bind `this` to `obj_method_this`.
			if obj_method_this == ct.TYPE_NONE {
				obj_method_this = _resolve_obj_literal_method_this(c, ctx_this, effective_ctx)
			}
			save_meth_this := c.cur_this_type
			c.cur_this_type = obj_method_this

			if pk.kind == .Get {
				ret_t := get_type_from_type_annotation(c, file_id, pk.value.return_type)
				if ret_t == ct.TYPE_NONE {
					if prop_ctx != ct.TYPE_NONE && pk.value.body != nil {
						getter_sig_id := _build_and_check_fn_like(
							c, file_id, pk.value.id, nil, pk.value.this_param, pk.value.params,
							nil, pk.value.body, nil, false, false, true, false, ct.SIG_ID_NONE, true,
						)
						if gsig := ct.store_signature(&c.store, getter_sig_id); gsig != nil {
							ret_t = gsig.return_type
						}
					} else {
						ret_t = _infer_function_body_return_type(c, file_id, pk.value.body, false, false)
						_check_function_body(c, file_id, pk.value, ret_t)
					}
				} else {
					_check_function_body(c, file_id, pk.value, ret_t)
				}
				c.cur_this_type = save_meth_this
				if key_ok {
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
				continue
			}

			fn_t := _check_function_expr(c, file_id, pk.value, prop_ctx, true, true)
			c.cur_this_type = save_meth_this
			if key_ok {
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
			}

		case ^ast.Spread_Element:
			if pk == nil {
				continue
			}
			has_spread = true
			spread_t := check_expr(c, file_id, pk.argument)
			sf := ct.store_flags(&c.store, spread_t)
			if (sf & (ct.Type_Flags{.Any, .Error_Flag, .Object, .Non_Primitive, .Intersection, .Union, .Type_Parameter})) == {} {
				emit_diag(c, file_id, pk.span, diag.DIAG_T_SPREAD_TYPE, "spread_must_be_object", "object", type_string(c, spread_t))
				continue
			}
			if spread_t == ct.TYPE_ANY {
				has_any_spread = true
				continue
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
	ctx_this, effective_ctx: ct.Type_Id,
) -> ct.Type_Id {
	if ctx_this != ct.TYPE_NONE {
		return ctx_this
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
		for p in props_snap {
			if (.Private in p.flags) || (.Protected in p.flags) {
				continue
			}
			np := p
			if c.in_const_context {
				np.flags += {.Readonly}
			}
			rel_idx := member_builder_add_prop(c, mark, np)
			if fresh_diffs != nil && _fresh_reg_diff_nonempty(fresh_diffs) {
				_fresh_reg_diff_record(fresh_diffs, rel_idx, np.type_id, c.heap_alloc)
			}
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
			_merge_spread_props(c, mark, fresh_diffs, m, generic_spreads)
		}
		return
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
		for p in props_snap {
			if (.Private in p.flags) || (.Protected in p.flags) {
				continue
			}
			np := p
			np.flags += {.Optional}
			if c.in_const_context {
				np.flags += {.Readonly}
			}
			// If an earlier property with the same name exists, union types and keep earlier requiredness!
			existing_slice := c.member_builder.props[mark.props_base:]
			merged_existing := false
			for &ep, rel_idx in existing_slice {
				if ep.name == np.name {
					combined_t, _ := ct.make_union2(&c.store, ep.type_id, np.type_id)
					ep.type_id = combined_t
					if fresh_diffs != nil && _fresh_reg_diff_nonempty(fresh_diffs) {
						_fresh_reg_diff_record(fresh_diffs, rel_idx, combined_t, c.heap_alloc)
					}
					merged_existing = true
					break
				}
			}
			if !merged_existing {
				rel_idx := member_builder_add_prop(c, mark, np)
				if fresh_diffs != nil && _fresh_reg_diff_nonempty(fresh_diffs) {
					_fresh_reg_diff_record(fresh_diffs, rel_idx, np.type_id, c.heap_alloc)
				}
			}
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
			_merge_optional_spread_props(c, mark, fresh_diffs, m)
		}
	}
}

@(private = "file", require_results)
_flush_object_spread_chunk :: proc(
	c: ^Checker,
	mark: Member_Builder_Mark,
	fresh_diffs: ^_Fresh_Reg_Diff_Buf,
	generic_spreads: ^[dynamic]ct.Type_Id,
) -> ct.Type_Id {
	has_props := len(c.member_builder.props) > mark.props_base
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
		member_builder_pop(c, mark)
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
		return left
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
		for p in props_snap {
			if (.Private in p.flags) || (.Protected in p.flags) {
				continue
			}
			np := p
			if c.in_const_context {
				np.flags += {.Readonly}
			}
			if .Optional in np.flags {
				existing := c.member_builder.props[mark.props_base:]
				merged := false
				for &ep in existing {
					if ep.name == np.name {
						combined_t, _ := ct.make_union2(&c.store, ep.type_id, np.type_id)
						ep.type_id = combined_t
						merged = true
						break
					}
				}
				if merged {
					continue
				}
			}
			_ = member_builder_add_prop(c, mark, np)
		}
		return
	}
	if rk == .Intersection {
		inter := ct.store_intersection(&c.store, right)
		if inter == nil {
			return
		}
		m_stack: [16]ct.Type_Id = ---
		members, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
		defer if m_heap {
			delete(members, c.heap_alloc)
		}
		for m in members {
			_merge_spread_right_over_left(c, mark, m)
		}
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
	ctx_tuple := _extract_contextual_tuple(c, contextual)
	want_tuple := c.in_const_context || ctx_tuple != ct.TYPE_NONE
	ctx_arr_elem := _extract_contextual_array_elem(c, contextual)

	elem_types, _ := make([dynamic]ct.Type_Id, 0, len(e.elements), c.heap_alloc)
	defer delete(elem_types)
	elem_flags, _ := make([dynamic]ct.Tuple_Elem_Flags, 0, len(e.elements), c.heap_alloc)
	defer delete(elem_flags)

	for raw_el, i in e.elements {
		elem_ctx := ctx_arr_elem
		if ctx_tuple != ct.TYPE_NONE {
			if tup := ct.store_tuple(&c.store, ctx_tuple); tup != nil {
				if ct_el, _, ok := _tuple_elem_type_at_index(c, tup, i); ok {
					elem_ctx = ct_el
				}
			}
		}

		if _, is_el := raw_el.(^ast.Elision); is_el {
			_, _ = append(&elem_types, ct.TYPE_UNDEFINED)
			_, _ = append(&elem_flags, ct.Tuple_Elem_Flags{.Required})
		} else if el, is_spread := raw_el.(^ast.Spread_Element); is_spread {
			if el == nil {
				continue
			}
			st := check_expr(c, file_id, el.argument)
			if arr_el, _, is_arr := get_array_element_type(c, st); is_arr {
				if want_tuple {
					_, _ = append(&elem_types, arr_el)
					_, _ = append(&elem_flags, ct.Tuple_Elem_Flags{.Rest})
				} else {
					_, _ = append(&elem_types, arr_el)
				}
			} else if ct.store_kind(&c.store, st) == .Tuple {
				if tup := ct.store_tuple(&c.store, st); tup != nil {
					tup_elems := tup.elem_types
					tup_flags := tup.elem_flags
					if want_tuple {
						for te, ti in tup_elems {
							_, _ = append(&elem_types, te)
							_, _ = append(&elem_flags, tup_flags[ti])
						}
					} else {
						for te, ti in tup_elems {
							tf := tup_flags[ti] if ti < len(tup_flags) else ct.Tuple_Elem_Flags{.Required}
							if .Variadic in tf {
								if iter_el, ok := get_iterable_element_type(c, te); ok {
									_, _ = append(&elem_types, iter_el)
								} else {
									_, _ = append(&elem_types, te)
								}
							} else {
								_, _ = append(&elem_types, te)
							}
						}
					}
				}
			} else if ct.store_kind(&c.store, st) == .Type_Parameter && _is_array_or_tuple_constrained(c, st) {
				if want_tuple {
					_, _ = append(&elem_types, st)
					_, _ = append(&elem_flags, ct.Tuple_Elem_Flags{.Variadic})
				} else if iter_el, ok := get_iterable_element_type(c, st); ok {
					_, _ = append(&elem_types, iter_el)
				} else {
					_, _ = append(&elem_types, ct.TYPE_UNKNOWN)
				}
			} else if iter_el, ok := get_iterable_element_type(c, st); ok {
				_, _ = append(&elem_types, iter_el)
				_, _ = append(&elem_flags, ct.Tuple_Elem_Flags{.Rest})
			} else if sym_iter_el, sym_ok := _get_symbol_iterator_element_type(c, st, false); sym_ok {
				_, _ = append(&elem_types, sym_iter_el)
				_, _ = append(&elem_flags, ct.Tuple_Elem_Flags{.Rest})
			} else {
				emit_diag(c, file_id, el.span, diag.DIAG_T_NOT_ITERABLE, "spread_not_iterable", "Iterable", type_string(c, st))
				_, _ = append(&elem_types, ct.TYPE_ANY)
				_, _ = append(&elem_flags, ct.Tuple_Elem_Flags{.Rest})
			}
		} else if el, is_expr := ast.array_elem_as_expr(raw_el); is_expr {
			et := check_expr(c, file_id, el, elem_ctx)
			if c.in_const_context {
				et = ct.get_regular_type(&c.store, et)
			} else if !_context_prefers_literal(c, elem_ctx) {
				et = widen_fresh_type(c, et)
			} else {
				et = ct.get_regular_type(&c.store, et)
			}
			_, _ = append(&elem_types, et)
			_, _ = append(&elem_flags, ct.Tuple_Elem_Flags{.Required})
		}
	}

	if want_tuple {
		is_ro := c.in_const_context
		return eval_tuple_type(c, elem_types[:], elem_flags[:], nil, is_ro)
	}

	if len(elem_types) == 0 {
		if ctx_arr_elem != ct.TYPE_NONE {
			return make_array_type(c, ctx_arr_elem, false)
		}
		return make_array_type(c, ct.TYPE_NEVER, false)
	}
	elem_union, _ := ct.make_union(&c.store, elem_types[:])
	return make_array_type(c, elem_union, false)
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
		if idx_v, ok := get_index_value_of_type(c, ctx, ct.TYPE_STRING); ok {
			return idx_v
		}
		return ct.TYPE_NONE
	}
	return ct.TYPE_NONE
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
_extract_contextual_tuple :: proc(c: ^Checker, ctx: ct.Type_Id, depth: int = 0) -> ct.Type_Id {
	if ctx == ct.TYPE_NONE || depth >= 4 {
		return ct.TYPE_NONE
	}
	k := ct.store_kind(&c.store, ctx)
	if k == .Tuple {
		return ctx
	}
	if k == .Type_Parameter {
		if con := get_type_param_constraint(c, ctx); con != ct.TYPE_NONE {
			return _extract_contextual_tuple(c, con, depth + 1)
		}
		return ct.TYPE_NONE
	}
	if k == .Union {
		if u := ct.store_union(&c.store, ctx); u != nil {
			for m in u.types {
				if ct.store_kind(&c.store, m) == .Tuple {
					return m
				}
			}
		}
	}
	return ct.TYPE_NONE
}

@(private = "file", require_results)
_extract_contextual_array_elem :: proc(c: ^Checker, ctx: ct.Type_Id, depth: int = 0) -> ct.Type_Id {
	if ctx == ct.TYPE_NONE || depth >= 4 {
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
		if u := ct.store_union(&c.store, ctx); u != nil {
			for m in u.types {
				if elem, _, ok := get_array_element_type(c, m); ok {
					return elem
				}
			}
		}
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
		nn, _ := ct.get_non_nullable_type(&c.store, inner)
		return nn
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
		nn, _ := ct.get_non_nullable_type(&c.store, inner)
		res = nn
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
	if effective_obj == ct.TYPE_NEVER {
		return ct.TYPE_UNDEFINED if (became_opt && chain_short == nil) else ct.TYPE_NEVER
	}

	prop_atom := intern_str(c, e.property.name)
	res_t := _lookup_property_access(c, file_id, e.property.span, effective_obj, prop_atom, e.property.name, false, e.id)
	if became_opt && chain_short == nil && c.opts.strict_null_checks {
		res_t, _ = ct.make_union2(&c.store, res_t, ct.TYPE_UNDEFINED)
	} else if !became_opt && (chain_short == nil || !chain_short^) && res_t != ct.TYPE_ERROR && res_t != ct.TYPE_ANY {
		res_t = get_flow_type_of_member(c, file_id, e, res_t)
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
	if effective_obj == ct.TYPE_ANY || effective_obj == ct.TYPE_ERROR {
		return effective_obj
	}

	b, _ := strings.builder_make(0, len(e.field.name) + 1, arena.allocator(&c.arena))
	strings.write_byte(&b, '#')
	strings.write_string(&b, e.field.name)
	priv_name := strings.to_string(b)
	prop_atom := intern_str(c, priv_name)

	res_t := _lookup_property_access(c, file_id, e.field.span, effective_obj, prop_atom, priv_name, true, e.id)
	if became_opt && chain_short == nil && c.opts.strict_null_checks {
		res_t, _ = ct.make_union2(&c.store, res_t, ct.TYPE_UNDEFINED)
	} else if !became_opt && (chain_short == nil || !chain_short^) && res_t != ct.TYPE_ERROR && res_t != ct.TYPE_ANY {
		res_t = get_flow_type_of_member(c, file_id, e, res_t)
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
	if idx_t == ct.TYPE_ANY || idx_t == ct.TYPE_ERROR {
		return ct.TYPE_ANY
	}

	res_t := _lookup_element_access(c, file_id, e.span, effective_obj, idx_t, e.expression, e.id)
	if became_opt && chain_short == nil && c.opts.strict_null_checks {
		res_t, _ = ct.make_union2(&c.store, res_t, ct.TYPE_UNDEFINED)
	} else if !became_opt && (chain_short == nil || !chain_short^) && res_t != ct.TYPE_ERROR && res_t != ct.TYPE_ANY {
		res_t = get_flow_type_of_member(c, file_id, e, res_t)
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
		emit_diag(c, file_id, span, diag.DIAG_T_POSSIBLY_NULLISH, "object_is_unknown", "object", "unknown")
		return ct.TYPE_ERROR, is_optional
	}
	if is_optional {
		// Optional chaining (`?.`, `?.()`, `?.[k]`) strips `undefined | null | void`
		// (matching tsgo: `void` is runtime-undefined for optional calls/accesses).
		if stripped, changed := _strip_nullish_and_void(c, obj_t); changed {
			return stripped, true
		}
		return obj_t, true
	}
	if c.opts.strict_null_checks && ct.is_nullable_type(&c.store, obj_t) {
		emit_diag(c, file_id, span, diag.DIAG_T_POSSIBLY_NULLISH, "possibly_nullish", "non-nullish", type_string(c, obj_t))
		nn, _ := ct.get_non_nullable_type(&c.store, obj_t)
		return nn, false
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
) -> ct.Type_Id {
	if prop, ok := get_property_of_type(c, obj_t, prop_atom); ok {
		_check_member_accessibility(c, file_id, span, obj_t, prop, prop_str, access_node)
		pt := prop.type_id
		if (.Optional in prop.flags) && c.opts.strict_null_checks {
			pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
		}
		return pt
	}

	// Fallback for deferred Indexed_Access (`N[A]` where `N extends { [K in A]: readonly Op[] }`),
	// narrowed Substitution (`T` narrowed from `ReadonlyArray<Op> | undefined` to `ReadonlyArray<Op>`),
	// and Conditional types whose base constraint resolves to a concrete object/array type.
	if obj_k := ct.store_kind(&c.store, obj_t); obj_k == .Indexed_Access || obj_k == .Conditional || obj_k == .Substitution {
		if resolved := _resolve_deferred_property_base(c, obj_t); resolved != ct.TYPE_NONE && resolved != obj_t {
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
		base := get_base_constraint_type(c, obj_t)
		if base != ct.TYPE_NONE && base != obj_t {
			return base
		}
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
	if obj_t == ct.TYPE_ANY || obj_t == ct.TYPE_ERROR || obj_t == ct.TYPE_NEVER {
		return obj_t, true
	}
	if idx_t == ct.TYPE_ERROR {
		return ct.TYPE_ERROR, true
	}
	// Indexing any type by `never` cleanly yields `never` without emitting `invalid_index_access`.
	if idx_t == ct.TYPE_NEVER {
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

	// 2. Tuple indexed by `number`.
	if ct.store_kind(&c.store, obj_t) == .Tuple && (ct.store_flags(&c.store, idx_t) & ct.TYPE_FLAGS_NUMBER_LIKE) != {} {
		el := _tuple_element_union(c, obj_t)
		if c.opts.no_unchecked_indexed_access && c.opts.strict_null_checks {
			el, _ = ct.make_union2(&c.store, el, ct.TYPE_UNDEFINED)
		}
		return el, true
	}

	// 3. Array / ReadonlyArray indexed by `number`.
	if arr_el, _, is_arr := get_array_element_type(c, obj_t); is_arr &&
		(ct.store_flags(&c.store, idx_t) & ct.TYPE_FLAGS_NUMBER_LIKE) != {} {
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

	// 5b. Branded primitive intersection key (`obj[k]` where `k: number & { __brand: true }`
	// or `k: "lazy" & { __brand: "lazy" }` or `k: symbol & { __brand: true }`): unwrap to the
	// primitive/literal/unique-symbol key constituent and retry lookup cleanly.
	if ct.store_kind(&c.store, idx_t) == .Intersection {
		if key_prim := _unwrap_branded_index_key(c, idx_t); key_prim != ct.TYPE_NONE && key_prim != idx_t {
			return _lookup_element_access_inner(c, file_id, span, obj_t, key_prim, idx_expr, access_node, report_errors)
		}
	}

	// 6. Generic `obj[k]` where `k: keyof T` or type param constrained to `keyof T`.
	if (ct.store_flags(&c.store, idx_t) & ct.TYPE_FLAGS_INSTANTIABLE) != {} {
		if _is_key_excluded_from_mapped_type(c, obj_t, idx_t) {
			if report_errors {
				emit_diag(c, file_id, span, diag.DIAG_T_INVALID_INDEX, "invalid_index_access", type_string(c, obj_t), type_string(c, idx_t))
			}
			return ct.TYPE_ERROR, false
		}
		return get_indexed_access_type(c, obj_t, idx_t), true
	}

	if report_errors {
		emit_diag(c, file_id, span, diag.DIAG_T_INVALID_INDEX, "invalid_index_access", type_string(c, obj_t), type_string(c, idx_t))
	}
	return ct.TYPE_ERROR, false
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
		if c.cur_class_sym != binder.SYMBOL_ID_NONE && binder.get_canonical_symbol(c.pb, c.cur_class_sym) == decl_class {
			return
		}
		if _node_has_enclosing_class(c, file_id, access_node, decl_class, false) {
			return
		}
		emit_diag(c, file_id, span, diag.DIAG_T_ACCESSIBILITY, "private_member_access", "accessible member", prop_str)
		return
	}
	if .Protected in prop.flags {
		if c.cur_class_sym != binder.SYMBOL_ID_NONE && _is_class_derived_from(c, c.cur_class_sym, decl_class) {
			return
		}
		if _node_has_enclosing_class(c, file_id, access_node, decl_class, true) {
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

	if _all_formal_params_annotated(formal_params) {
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
	if u32(n_args) < sig.min_arg_count {
		emit_diag(c, file_id, e.span, diag.DIAG_T_ARG_COUNT_MISMATCH, "arg_count_mismatch")
	} else if !sig.has_rest && n_args > len(sig.params) {
		emit_diag(c, file_id, e.span, diag.DIAG_T_ARG_COUNT_MISMATCH, "arg_count_mismatch")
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

	// Verify explicit `this: Foo` parameter compatibility against call receiver (or `void` for unbound calls).
	_check_call_this_context(c, file_id, e, sigs)

	// TS2775: Assertion function calls require every name in the call target to have an explicit type annotation.
	_check_assertion_call_explicit_type(c, file_id, e, sigs)

	ret_t := _resolve_call_against_signatures(c, file_id, e.span, sigs, e.type_arguments, e.arguments, false)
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
		for arg in e.arguments {
			_check_argument_expr(c, file_id, arg, ct.TYPE_NONE)
		}
		return ct.TYPE_VOID
	}
	inst := get_declared_type_of_symbol(c, c.cur_class_sym)
	ensure_object_members_resolved(c, inst)
	obj := ct.store_object(&c.store, inst)
	if bases := ct.object_base_types(&c.store, obj); len(bases) > 0 {
		base_h := ct.store_header(&c.store, bases[0])
		if base_h != nil && base_h.symbol != binder.SYMBOL_ID_NONE {
			base_ctor := get_type_of_symbol(c, base_h.symbol)
			sig_buf: _Sig_Buf
			_collect_signatures_buf(c, base_ctor, true, &sig_buf)
			defer _sig_buf_destroy(&sig_buf)
			sigs := _sig_buf_slice(&sig_buf)
			if len(sigs) > 0 {
				_ = _resolve_call_against_signatures(c, file_id, e.span, sigs, e.type_arguments, e.arguments, true)
				return ct.TYPE_VOID
			}
		}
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
	if effective_callee == ct.TYPE_ANY || effective_callee == ct.TYPE_ERROR {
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
) -> ct.Type_Id {
	return resolve_call_overloads(c, file_id, call_span, sigs, ta_node, args, is_construct)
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
		for m in inter_types {
			_collect_signatures_buf(c, m, construct, out)
		}
	case .Type_Parameter:
		if con := get_type_param_constraint(c, type_id); con != ct.TYPE_NONE {
			_collect_signatures_buf(c, con, construct, out)
		}
	}
}

// Check if two signatures have identical type parameters and parameter lists (ignoring return type),
// used by `_collect_union_signatures_buf` Pass 1 (`tsgo` `getUnionSignatures`).
@(private = "file", require_results)
_sigs_have_identical_params :: proc(c: ^Checker, a_id, b_id: ct.Sig_Id) -> bool {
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
	if len(a.type_params) != len(b.type_params) || len(a.params) != len(b.params) ||
		a.min_arg_count != b.min_arg_count || a.has_rest != b.has_rest {
		return false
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
	for i in 0 ..< len(a.params) {
		pa := a.params[i]
		pb := b.params[i]
		if pa.is_optional != pb.is_optional || pa.is_rest != pb.is_rest {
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
		// Verify constraints are compatible (identical under alignment).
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
		tparam_mappers[i] = m
	}

	// Snapshot `base_tparams` in case store grows while building union/intersection param types.
	tp_stack: [8]ct.Type_Id = ---
	tp_snap, tp_heap := _stack_or_heap_copy(base_tparams, tp_stack[:], c.heap_alloc)
	defer if tp_heap {
		delete(tp_snap, c.heap_alloc)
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

	// Pass 1: exact parameter-list matches across all constituents.
	found_any := false
	first_list := _sig_buf_slice(&lists[0])
	match_buf: [32]ct.Sig_Id
	for cand in first_list {
		match_buf[0] = cand
		all_matched := true
		for i in 1 ..< n {
			found_m := false
			for ms in _sig_buf_slice(&lists[i]) {
				if _sigs_have_identical_params(c, cand, ms) {
					match_buf[i] = ms
					found_m = true
					break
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

	// Pass 2: combine signatures when at most one constituent is overloaded (`tsgo`),
	// or fall back to combining each constituent's last (most general) signature.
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
		if c.opts.strict_null_checks {
			_check_delete_operand(c, file_id, e)
		}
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

	lt := check_expr(c, file_id, e.left)
	rt := check_expr(c, file_id, e.right)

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
			if c.opts.strict_null_checks && (ct.is_nullable_type(&c.store, lt) || ct.is_nullable_type(&c.store, rt)) {
				emit_diag(c, file_id, e.span, diag.DIAG_T_POSSIBLY_NULLISH, "relational_nullish")
			} else if !is_type_comparable_to(c, lt, rt) && !is_type_comparable_to(c, rt, lt) {
				// Allow number <-> bigint comparison in JS/TS (including `number | bigint`).
				num_bi := _is_all_number_or_bigint_like(c, lt) && _is_all_number_or_bigint_like(c, rt)
				if !num_bi {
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
			if !comparing_nullish && !is_type_comparable_to(c, lt, rt) && !is_type_comparable_to(c, rt, lt) {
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
		if !either_any_err {
			key_ok := (lf & (ct.TYPE_FLAGS_STRING_LIKE | ct.TYPE_FLAGS_NUMBER_LIKE | ct.TYPE_FLAGS_ES_SYMBOL_LIKE | {.Type_Parameter, .Index})) != {}
			if !key_ok && !_is_valid_in_lhs_type(c, lt) {
				emit_diag(c, file_id, ast.expr_span(e.left), diag.DIAG_T_INVALID_OPERATOR, "invalid_in_lhs", "string | number | symbol", type_string(c, lt))
			}
			if (rf & (ct.Type_Flags{.Object, .Non_Primitive, .Union, .Intersection, .Type_Parameter, .Unknown})) == {} {
				emit_diag(c, file_id, ast.expr_span(e.right), diag.DIAG_T_INVALID_OPERATOR, "invalid_in_rhs", "object", type_string(c, rt))
			}
		}
		return ct.TYPE_BOOLEAN

	case .Instanceof:
		if !either_any_err {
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
	rhs_ctx := contextual
	if rhs_ctx == ct.TYPE_NONE && (e.op == .Or || e.op == .Coalesce) && _expr_needs_contextual_type(e.right) {
		if e.op == .Coalesce || !ct.is_falsy_type(&c.store, lt) {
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
		return rt
	case .Or:
		if ct.is_falsy_type(&c.store, lt) {
			return rt
		}
		nn_l, _ := ct.get_non_nullable_type(&c.store, lt)
		u, _ := ct.make_union2(&c.store, nn_l, rt)
		return u
	case .Coalesce:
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
	_ = check_expr(c, file_id, e.test)
	t1 := check_expr(c, file_id, e.consequent, contextual)
	t2 := check_expr(c, file_id, e.alternate, contextual)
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
	is_logical_assign := syntax.assignment_op_is_logical(e.op)
	lhs_t := _check_assign_target(c, file_id, e.left, is_write_only || is_logical_assign)
	rhs_ctx := lhs_t if (e.op == .Assign || is_logical_assign) else ct.TYPE_NONE
	rhs_t := check_expr(c, file_id, e.right, rhs_ctx)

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
_check_assign_target :: proc(c: ^Checker, file_id: binder.File_Id, target: ast.Assign_Target, is_write_only: bool) -> ct.Type_Id {
	switch t in target {
	case ^ast.Invalid_Expr:
		return ct.TYPE_ERROR
	case ^ast.Ident_Ref:
		return _check_assign_ident_ref(c, file_id, t, is_write_only)
	case ^ast.Static_Member_Expr:
		return _check_assign_static_member(c, file_id, t)
	case ^ast.Computed_Member_Expr:
		return _check_assign_computed_member(c, file_id, t)
	case ^ast.Private_Field_Expr:
		return _check_assign_private_field(c, file_id, t)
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
		return _check_assign_static_member(c, file_id, t)
	case ^ast.Computed_Member_Expr:
		return _check_assign_computed_member(c, file_id, t)
	case ^ast.Private_Field_Expr:
		return _check_assign_private_field(c, file_id, t)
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
		if sym := binder.get_symbol(c.pb, sym_id); sym != nil && .Const_Variable in sym.flags {
			emit_diag(c, file_id, ref.span, diag.DIAG_T_READONLY_ASSIGN, "assign_to_const", "mutable variable", ref.name)
		}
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
_check_assign_static_member :: proc(c: ^Checker, file_id: binder.File_Id, e: ^ast.Static_Member_Expr) -> ct.Type_Id {
	if e == nil {
		return ct.TYPE_ERROR
	}
	obj_t := check_expr(c, file_id, e.object)
	effective_obj, _ := _unwrap_nullish_for_access(c, file_id, ast.expr_span(e.object), obj_t, false)
	if effective_obj == ct.TYPE_ANY || effective_obj == ct.TYPE_ERROR {
		return effective_obj
	}
	prop_atom := intern_str(c, e.property.name)
	if prop, ok := get_property_of_type(c, effective_obj, prop_atom); ok {
		_check_member_accessibility(c, file_id, e.property.span, effective_obj, prop, e.property.name, e.id)
		if (.Readonly in prop.flags) && !_can_assign_readonly_in_constructor(c, e.object, prop) {
			emit_diag(c, file_id, e.property.span, diag.DIAG_T_READONLY_ASSIGN, "readonly_property_assign", "writable property", e.property.name)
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
_check_assign_computed_member :: proc(c: ^Checker, file_id: binder.File_Id, e: ^ast.Computed_Member_Expr) -> ct.Type_Id {
	if e == nil {
		return ct.TYPE_ERROR
	}
	obj_t := check_expr(c, file_id, e.object)
	idx_t := check_expr(c, file_id, e.expression)
	effective_obj, _ := _unwrap_nullish_for_access(c, file_id, ast.expr_span(e.object), obj_t, false)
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
_check_assign_private_field :: proc(c: ^Checker, file_id: binder.File_Id, e: ^ast.Private_Field_Expr) -> ct.Type_Id {
	if e == nil || e.field == nil {
		return ct.TYPE_ERROR
	}
	obj_t := check_expr(c, file_id, e.object)
	effective_obj, _ := _unwrap_nullish_for_access(c, file_id, ast.expr_span(e.object), obj_t, false)
	if effective_obj == ct.TYPE_ANY || effective_obj == ct.TYPE_ERROR {
		return effective_obj
	}
	b, _ := strings.builder_make(0, len(e.field.name) + 1, arena.allocator(&c.arena))
	strings.write_byte(&b, '#')
	strings.write_string(&b, e.field.name)
	priv_name := strings.to_string(b)
	prop_atom := intern_str(c, priv_name)
	if prop, ok := get_property_of_type(c, effective_obj, prop_atom); ok {
		_check_member_accessibility(c, file_id, e.field.span, effective_obj, prop, priv_name, e.id)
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
	case ^ast.Call_Expr:
		if e == nil {
			return false
		}
		callee := ast.expr_without_parens(e.callee)
		_, is_arrow := callee.(^ast.Arrow_Function_Expr)
		_, is_fn := callee.(^ast.Function_Node)
		return is_arrow || is_fn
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
		if inter_sig, ok := _combine_union_or_inter_signatures(c, app_buf[:app_n], false); ok {
			return inter_sig
		}
		return app_buf[0]
	}
	return sigs[0]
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
			return csigs[0]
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
	return _filter_contextual_overloads(c, _sig_buf_slice(&sbuf), req_params)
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
			return csigs[0]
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
				if synth, ok := _combine_union_or_inter_signatures(c, sig_buf[:sig_n], true); ok {
					return synth
				}
				return sig_buf[0]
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
			if pt == ct.TYPE_NONE {
				if has_ctx_sig {
					if cpt, ok := _sig_param_type_at(c, &ctx_sig, i); ok {
						pt = cpt
					}
				}
				if pt == ct.TYPE_NONE && p.initializer != nil {
					pt = widen_fresh_type(c, check_expr(c, file_id, p.initializer))
				}
				if pt == ct.TYPE_NONE {
					if c.opts.no_implicit_any {
						emit_diag(c, file_id, p.span, diag.DIAG_T_IMPLICIT_ANY, "implicit_any_param", "type annotation", "any")
					}
					pt = ct.TYPE_ANY
				}
			} else if p.initializer != nil {
				init_t := check_expr(c, file_id, p.initializer, pt)
				_ = check_type_assignable_to(c, init_t, pt, file_id, ast.expr_span(p.initializer))
			}

			// Cache parameter symbol type so references inside the body immediately see the contextual type!
			sym_id := _node_symbol(c, file_id, p.id)
			sym_pt := pt
			if (.Optional in p.flags) && p.initializer == nil && c.opts.strict_null_checks {
				sym_pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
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
	if expected_ret == ct.TYPE_NONE && ctx_ret != ct.TYPE_NONE && ctx_ret != ct.TYPE_VOID {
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
			if expected_body != ct.TYPE_VOID {
				_ = check_type_assignable_to(c, expr_t, expected_body, file_id, ast.expr_span(body_expr))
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
				body_ctx := expected_ret
				if is_gen && body_ctx != ct.TYPE_NONE {
					body_ctx = _unwrap_generator_type_arg(c, body_ctx, 1, is_async)
				} else if is_async && body_ctx != ct.TYPE_NONE {
					body_ctx = unwrap_awaited_type(c, body_ctx)
				}
				if !_context_prefers_literal(c, body_ctx) {
					raw = widen_fresh_type(c, u)
				} else {
					raw = u
				}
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
		type_params   = tparams,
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
) -> ct.Type_Id {
	// Intercept `as const` / `<const>`!
	if is_const_type_reference(tn) {
		save_const := c.in_const_context
		c.in_const_context = true
		res := check_expr(c, file_id, expr)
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
		if (.Private in tp.flags) || (.Protected in tp.flags) || (.Private in sp_info.flags) || (.Protected in sp_info.flags) {
			if sp_info.symbol == binder.SYMBOL_ID_NONE || tp.symbol == binder.SYMBOL_ID_NONE ||
				binder.get_canonical_symbol(c.pb, sp_info.symbol) != binder.get_canonical_symbol(c.pb, tp.symbol) {
				return false
			}
		}
		has_common = true
		if !is_type_comparable_to(c, sp_info.type_id, tp.type_id) &&
			!is_type_comparable_to(c, tp.type_id, sp_info.type_id) {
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

@(private = "file")
_check_call_this_context :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Call_Expr,
	sigs: []ct.Sig_Id,
) {
	if len(sigs) == 0 || c.diags == nil {
		return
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
	if !any_has_this || !all_have_this {
		return
	}

	receiver_t := _extract_call_receiver_type(c, file_id, e.callee)
	first_this := ct.TYPE_NONE
	for sid in sigs {
		sig := ct.store_signature(&c.store, sid)
		if sig == nil || sig.this_param == ct.TYPE_NONE {
			return
		}
		if first_this == ct.TYPE_NONE {
			first_this = sig.this_param
		}
		if _is_receiver_compatible_with_this_param(c, receiver_t, sig.this_param) {
			return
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
	}
}

@(private = "file", require_results)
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

@(private = "file", require_results)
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

// TS2790: Under `strictNullChecks`, the operand of a `delete` operator must be optional.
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
	if (f & ct.Type_Flags{.Any, .Unknown, .Error_Flag, .Boolean, .String, .Number, .BigInt, .Type_Parameter, .Template_Literal, .String_Mapping}) != {} {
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
	if ct.is_falsy_type(&c.store, id) {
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
) -> (ct.Type_Id, bool) {
	if type_id == ct.TYPE_NONE || type_id == ct.TYPE_ANY || type_id == ct.TYPE_ERROR {
		return ct.TYPE_NONE, false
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
			return _get_symbol_iterator_element_type(c, type_id, false)
		}
		return ct.TYPE_NONE, false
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
	if el := _unwrap_generator_type_arg(c, ret_t, 0, is_async); el != ret_t && el != ct.TYPE_NONE {
		return el, true
	}
	if el, ok := get_iterable_element_type(c, ret_t); ok {
		return el, true
	}
	return ct.TYPE_ANY, true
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
	if len(entries) <= 1 || !has_class_ctr {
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

	for st in stmts {
		_collect_yielded_types_in_stmt(c, file_id, st, is_async, &yields)
	}

	yield_t := ct.TYPE_NEVER
	if len(yields) > 0 {
		u, _ := ct.make_union(&c.store, yields[:])
		yield_ctx := ct.TYPE_NONE
		if expected_ret != ct.TYPE_NONE {
			yield_ctx = _unwrap_generator_type_arg(c, expected_ret, 0, is_async)
		}
		if !_context_prefers_literal(c, yield_ctx) {
			yield_t = widen_fresh_type(c, u)
		} else {
			yield_t = u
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
) {
	if stmt == nil {
		return
	}
	#partial switch s in stmt {
	case ^ast.Block_Stmt:
		if s != nil {
			for sub in s.body {
				_collect_yielded_types_in_stmt(c, file_id, sub, is_async, yields)
			}
		}
	case ^ast.Expr_Stmt:
		if s != nil {
			_collect_yielded_types_in_expr(c, file_id, s.expression, is_async, yields)
		}
	case ^ast.Labeled_Stmt:
		if s != nil {
			_collect_yielded_types_in_stmt(c, file_id, s.body, is_async, yields)
		}
	case ^ast.With_Stmt:
		if s != nil {
			_collect_yielded_types_in_expr(c, file_id, s.object, is_async, yields)
			_collect_yielded_types_in_stmt(c, file_id, s.body, is_async, yields)
		}
	case ^ast.Variable_Declaration:
		if s != nil {
			for d in s.declarations {
				if d.init != nil {
					_collect_yielded_types_in_expr(c, file_id, d.init, is_async, yields)
				}
			}
		}
	case ^ast.If_Stmt:
		if s != nil {
			_collect_yielded_types_in_expr(c, file_id, s.test, is_async, yields)
			_collect_yielded_types_in_stmt(c, file_id, s.consequent, is_async, yields)
			_collect_yielded_types_in_stmt(c, file_id, s.alternate, is_async, yields)
		}
	case ^ast.While_Stmt:
		if s != nil {
			_collect_yielded_types_in_expr(c, file_id, s.test, is_async, yields)
			_collect_yielded_types_in_stmt(c, file_id, s.body, is_async, yields)
		}
	case ^ast.Do_While_Stmt:
		if s != nil {
			_collect_yielded_types_in_stmt(c, file_id, s.body, is_async, yields)
			_collect_yielded_types_in_expr(c, file_id, s.test, is_async, yields)
		}
	case ^ast.For_Stmt:
		if s != nil {
			switch init in s.init {
			case ^ast.Variable_Declaration:
				_collect_yielded_types_in_stmt(c, file_id, init, is_async, yields)
			case ast.Expr:
				_collect_yielded_types_in_expr(c, file_id, init, is_async, yields)
			}
			_collect_yielded_types_in_expr(c, file_id, s.test, is_async, yields)
			_collect_yielded_types_in_expr(c, file_id, s.update, is_async, yields)
			_collect_yielded_types_in_stmt(c, file_id, s.body, is_async, yields)
		}
	case ^ast.For_In_Stmt:
		if s != nil {
			_collect_yielded_types_in_expr(c, file_id, s.right, is_async, yields)
			_collect_yielded_types_in_stmt(c, file_id, s.body, is_async, yields)
		}
	case ^ast.For_Of_Stmt:
		if s != nil {
			_collect_yielded_types_in_expr(c, file_id, s.right, is_async, yields)
			_collect_yielded_types_in_stmt(c, file_id, s.body, is_async, yields)
		}
	case ^ast.Switch_Stmt:
		if s != nil {
			_collect_yielded_types_in_expr(c, file_id, s.discriminant, is_async, yields)
			for cs in s.cases {
				if cs == nil {
					continue
				}
				_collect_yielded_types_in_expr(c, file_id, cs.test, is_async, yields)
				for sub in cs.consequent {
					_collect_yielded_types_in_stmt(c, file_id, sub, is_async, yields)
				}
			}
		}
	case ^ast.Try_Stmt:
		if s != nil {
			if s.block != nil {
				for sub in s.block.body {
					_collect_yielded_types_in_stmt(c, file_id, sub, is_async, yields)
				}
			}
			if s.handler != nil && s.handler.body != nil {
				for sub in s.handler.body.body {
					_collect_yielded_types_in_stmt(c, file_id, sub, is_async, yields)
				}
			}
			if s.finalizer != nil {
				for sub in s.finalizer.body {
					_collect_yielded_types_in_stmt(c, file_id, sub, is_async, yields)
				}
			}
		}
	case ^ast.Return_Stmt:
		if s != nil {
			_collect_yielded_types_in_expr(c, file_id, s.argument, is_async, yields)
		}
	case ^ast.Throw_Stmt:
		if s != nil {
			_collect_yielded_types_in_expr(c, file_id, s.argument, is_async, yields)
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
			_, _ = append(yields, ct.TYPE_UNDEFINED)
			return
		}
		_collect_yielded_types_in_expr(c, file_id, e.argument, is_async, yields)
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
