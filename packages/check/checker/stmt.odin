#+vet explicit-allocators
// Statement dispatch, variable/destructuring bindings, loops, switch fallthrough, and module checks.
package checker

import "core:strconv"
import "mimir:ast"
import "mimir:diag"
import sp "mimir:span"
import "mimir:str"
import "mimir:syntax"
import binder "mimir_check:binder"
import program "mimir_check:program"
import ct "mimir_check:types"

// =============================================================================
// Statement & Declaration Type-Checking
// =============================================================================

check_stmt :: proc(c: ^Checker, file_id: binder.File_Id, stmt: ast.Stmt) {
	if c == nil || stmt == nil || c.oom || c.file_aborted || c.store.budget_exceeded {
		return
	}
	// Reset per-statement instantiation budget & complexity emission gate on entry ONLY
	// (matching tsgo checkSourceElement — NEVER reset on exit!).
	c.instantiation_count = 0
	if c.overload_probe_depth == 0 {
		c.stmt_overload_probes = 0
	}
	c.complexity_limit_emitted = false

	// Check parameter initializer / binding pattern forward references (TS2373) for
	// arrow functions / function expressions whose bodies enter `check_stmt` directly.
	if c.diags != nil && !_should_suppress_diags_for_file(c, file_id) {
		_check_enclosing_fn_expr_param_refs_on_first_stmt(c, file_id, stmt)
	}

	switch s in stmt {
	case ^ast.Invalid_Stmt, ^ast.Empty_Stmt, ^ast.Debugger_Stmt, ^ast.Break_Stmt, ^ast.Continue_Stmt:
		// No type checking required; fall through so top-level post-checks run.

	case ^ast.Block_Stmt:
		if s == nil {
			return
		}
		_check_stmt_list(c, file_id, s.body)

	case ^ast.Expr_Stmt:
		if s != nil {
			_ = check_expr(c, file_id, s.expression)
		}

	case ^ast.Labeled_Stmt:
		if s != nil {
			check_stmt(c, file_id, s.body)
		}

	case ^ast.With_Stmt:
		if s != nil {
			// TS2410 / TS1101: The 'with' statement is not supported in TypeScript.
			emit_diag(c, file_id, s.span, diag.DIAG_T_INVALID_OPERATOR, "with_statement_not_supported", "non-with statement", "with")
			_ = check_expr(c, file_id, s.object)
			check_stmt(c, file_id, s.body)
		}

	case ^ast.Variable_Declaration:
		_check_variable_declaration(c, file_id, s)

	case ^ast.Function_Node:
		_check_function_declaration(c, file_id, s)

	case ^ast.Class_Node:
		check_class_node(c, file_id, s)

	case ^ast.Ts_Interface_Declaration:
		if s != nil {
			if sym_id := _node_symbol(c, file_id, s.id); sym_id != binder.SYMBOL_ID_NONE {
				canon := binder.get_canonical_symbol(c.pb, sym_id)
				prev_t := c.declared_types[canon] if canon != binder.SYMBOL_ID_NONE && int(canon) < len(c.declared_types) else ct.TYPE_NONE
				was_resolved := prev_t != ct.TYPE_NONE
				was_members_resolved := was_resolved && (.Members_Resolved in ct.store_object_flags(&c.store, prev_t))
				t := get_declared_type_of_symbol(c, sym_id)
				ensure_object_members_resolved(c, t)
				if c.diags != nil && !_should_suppress_diags_for_file(c, file_id) {
					if was_resolved && s.type_parameters != nil {
						_revalidate_cross_file_type_params(c, file_id, s.type_parameters)
					}
					if was_members_resolved {
						for ext in s.extends {
							if ext != nil {
								_ = _resolve_heritage_expr_as_type(c, file_id, ext.id, ext.expression, ext.type_arguments, sym_id, ext.span)
							}
						}
					}
				}
				_check_object_index_signature_compat(c, file_id, t, s.span)
				_check_extends_member_compat(c, file_id, t, s.span, false, sym_id)
			}
		}

	case ^ast.Ts_Type_Alias_Declaration:
		if s != nil {
			if sym_id := _node_symbol(c, file_id, s.id); sym_id != binder.SYMBOL_ID_NONE {
				canon := binder.get_canonical_symbol(c.pb, sym_id)
				was_resolved := canon != binder.SYMBOL_ID_NONE && int(canon) < len(c.declared_types) && c.declared_types[canon] != ct.TYPE_NONE
				_ = get_declared_type_of_symbol(c, sym_id)
				if c.diags != nil && !_should_suppress_diags_for_file(c, file_id) {
					if was_resolved {
						if s.type_parameters != nil {
							_revalidate_cross_file_type_params(c, file_id, s.type_parameters)
						}
						if s.type_annotation != nil {
							_check_branch_type_node(c, file_id, s.type_annotation)
						}
					} else if s.type_annotation != nil {
						_check_deferred_conditional_branches(c, file_id, s.type_annotation)
					}
				}
			}
		}

	case ^ast.Ts_Enum_Declaration:
		if s != nil {
			if c.opts.erasable_syntax_only && !s.declare && !_is_declaration_file(c, file_id) {
				emit_diag(c, file_id, s.span, diag.DIAG_T_NON_ERASABLE_SYNTAX, "erasable_syntax_only", "erasable syntax", "enum")
			}
			if sym_id := _node_symbol(c, file_id, s.id); sym_id != binder.SYMBOL_ID_NONE {
				_ = get_type_of_symbol(c, sym_id)
			}
		}

	case ^ast.Ts_Module_Declaration:
		_check_module_declaration(c, file_id, s)

	case ^ast.Ts_Import_Equals_Declaration:
		_check_import_equals_declaration(c, file_id, s)

	case ^ast.If_Stmt:
		if s != nil {
			_check_truthiness_expr(c, file_id, s.test)
			_check_uncalled_fn_in_condition(c, file_id, s.test, s.consequent, nil)
			if _, is_empty := s.consequent.(^ast.Empty_Stmt); is_empty {
				// TS1313: The body of an 'if' statement cannot be the empty statement.
				emit_diag(c, file_id, ast.stmt_span(s.consequent), diag.DIAG_T_INVALID_OPERATOR, "empty_if_body", "non-empty statement", ";")
			}
			check_stmt(c, file_id, s.consequent)
			check_stmt(c, file_id, s.alternate)
		}

	case ^ast.While_Stmt:
		if s != nil {
			_check_truthiness_expr(c, file_id, s.test, true)
			check_stmt(c, file_id, s.body)
		}

	case ^ast.Do_While_Stmt:
		if s != nil {
			check_stmt(c, file_id, s.body)
			_check_truthiness_expr(c, file_id, s.test)
		}

	case ^ast.For_Stmt:
		if s != nil {
			init_term := false
			switch init in s.init {
			case ^ast.Variable_Declaration:
				_check_variable_declaration(c, file_id, init)
			case ast.Expr:
				init_t := check_expr(c, file_id, init)
				if !c.opts.allow_unreachable_code && (init_t == ct.TYPE_NEVER || _expr_terminates_control_flow(c, file_id, init)) {
					init_term = true
				}
			}
			if s.test != nil {
				if init_term {
					emit_diag(c, file_id, ast.expr_span(s.test), diag.DIAG_T_UNREACHABLE_CODE, "unreachable_code")
				}
				_check_truthiness_expr(c, file_id, s.test)
			} else if init_term && s.body != nil && !_stmt_allowed_when_unreachable(s.body) {
				emit_diag(c, file_id, ast.stmt_span(s.body), diag.DIAG_T_UNREACHABLE_CODE, "unreachable_code")
			}
			if s.update != nil {
				_ = check_expr(c, file_id, s.update)
			}
			check_stmt(c, file_id, s.body)
		}

	case ^ast.For_In_Stmt:
		_check_for_in_stmt(c, file_id, s)

	case ^ast.For_Of_Stmt:
		_check_for_of_stmt(c, file_id, s)

	case ^ast.Switch_Stmt:
		if s != nil {
			disc_t := check_expr(c, file_id, s.discriminant)
			if const_disc_t := _eval_const_template_literal_type(c, file_id, s.discriminant); const_disc_t != ct.TYPE_NONE {
				disc_t = const_disc_t
			}
			for cs in s.cases {
				if cs == nil {
					continue
				}
				if cs.test != nil {
					ct_t := check_expr(c, file_id, cs.test, disc_t)
					if const_case_t := _eval_const_template_literal_type(c, file_id, cs.test); const_case_t != ct.TYPE_NONE {
						ct_t = const_case_t
					}
					if ct_t != ct.TYPE_NULL && ct_t != ct.TYPE_UNDEFINED &&
						!is_type_comparable_to(c, ct_t, disc_t) && !is_type_comparable_to(c, disc_t, ct_t) {
						decl_disc_t := _get_equality_declared_type(c, file_id, s.discriminant, disc_t)
						if decl_disc_t == disc_t ||
							(!is_type_comparable_to(c, ct_t, decl_disc_t) && !is_type_comparable_to(c, decl_disc_t, ct_t)) {
							emit_diag(c, file_id, ast.expr_span(cs.test), diag.DIAG_T_INVALID_OPERATOR, "switch_case_uncomparable", type_string(c, disc_t), type_string(c, ct_t))
						}
					} else if _, is_obj_lit := ast.expr_without_parens(cs.test).(^ast.Object_Expr); is_obj_lit {
						_check_switch_case_excess_props(c, file_id, ast.expr_span(cs.test), ct_t, disc_t)
					}
				}
				_check_stmt_list(c, file_id, cs.consequent)
			}
			if c.opts.no_fallthrough_cases_in_switch {
				_check_switch_fallthrough(c, file_id, s)
			}
		}

	case ^ast.Throw_Stmt:
		if s != nil {
			_ = check_expr(c, file_id, s.argument)
		}

	case ^ast.Try_Stmt:
		if s != nil {
			if s.block != nil {
				_check_stmt_list(c, file_id, s.block.body)
			}
			if s.handler != nil {
				if s.handler.param != nil {
					catch_t := ct.TYPE_UNKNOWN if c.opts.use_unknown_in_catch_variables else ct.TYPE_ANY
					if s.handler.param.type_annotation != nil {
						catch_t = get_type_from_type_annotation(c, file_id, s.handler.param.type_annotation)
						if catch_t != ct.TYPE_ANY && catch_t != ct.TYPE_UNKNOWN && catch_t != ct.TYPE_ERROR {
							emit_diag(
								c,
								file_id,
								ast.ts_type_span(s.handler.param.type_annotation),
								diag.DIAG_T_INVALID_TYPE_ANNOTATION,
								"catch_clause_type_annotation",
								"any or unknown",
								type_string(c, catch_t),
							)
						}
					}
					_bind_pattern_types(c, file_id, s.handler.param.pattern, catch_t, false, true)
				}
				if s.handler.body != nil {
					_check_stmt_list(c, file_id, s.handler.body.body)
				}
			}
			if s.finalizer != nil {
				_check_stmt_list(c, file_id, s.finalizer.body)
			}
		}

	case ^ast.Return_Stmt:
		_check_return_stmt(c, file_id, s)

	case ^ast.Import_Declaration:
		_check_import_declaration(c, file_id, s)

	case ^ast.Export_Declaration:
		if s != nil && s.declaration != nil {
			if cls, is_cls := s.declaration.(^ast.Class_Node); is_cls && cls != nil &&
				cls.name != nil && cls.name.name == "Object" &&
				(.Declare not_in cls.flags) && !_is_declaration_file(c, file_id) && _is_cjs_module_file(c, file_id) {
				emit_diag(c, file_id, cls.name.span, diag.DIAG_T_INVALID_IMPORT_EXPORT, "exported_class_named_object_cjs", "non-Object class name", "Object")
			}
			check_stmt(c, file_id, ast.decl_to_stmt(s.declaration))
		}

	case ^ast.Export_Named_Declaration:
		_check_export_named_declaration(c, file_id, s)

	case ^ast.Export_From_Declaration:
		_check_export_from_declaration(c, file_id, s)

	case ^ast.Export_Default_Declaration:
		if s != nil {
			switch d in s.declaration {
			case ^ast.Function_Node:
				_check_function_declaration(c, file_id, d)
			case ^ast.Class_Node:
				if d != nil && d.name != nil && d.name.name == "Object" &&
					(.Declare not_in d.flags) && !_is_declaration_file(c, file_id) && _is_cjs_module_file(c, file_id) {
					emit_diag(c, file_id, d.name.span, diag.DIAG_T_INVALID_IMPORT_EXPORT, "exported_class_named_object_cjs", "non-Object class name", "Object")
				}
				check_class_node(c, file_id, d)
			case ^ast.Ts_Interface_Declaration:
				if d != nil {
					if sym_id := _node_symbol(c, file_id, d.id); sym_id != binder.SYMBOL_ID_NONE {
						t := get_declared_type_of_symbol(c, sym_id)
						ensure_object_members_resolved(c, t)
						_check_object_index_signature_compat(c, file_id, t, d.span)
						_check_extends_member_compat(c, file_id, t, d.span, false, sym_id)
					}
				}
			case ast.Expr:
				_ = check_expr(c, file_id, d)
			}
		}

	case ^ast.Export_All_Declaration:
		if s != nil && s.with_clause != nil {
			_check_import_attributes_support(c, file_id, s.with_clause)
		}

	case ^ast.Ts_Export_Assignment:
		if s != nil {
			if c.opts.erasable_syntax_only && !_is_declaration_file(c, file_id) {
				emit_diag(c, file_id, s.span, diag.DIAG_T_NON_ERASABLE_SYNTAX, "erasable_syntax_only", "erasable syntax", "export =")
			}
			if !_is_declaration_file(c, file_id) && !_node_in_ambient_module(c, file_id, s.id) {
				is_esm_target := (c.opts.module == .ES2015 || c.opts.module == .ES2020 || c.opts.module == .ES2022) ||
					(c.opts.module == .ESNext && ((.Module in c.opts.present) || (.Target in c.opts.present))) ||
					((c.opts.module == .Node16 || c.opts.module == .NodeNext) && _file_is_esm_format(c, file_id))
				if is_esm_target {
					emit_diag(c, file_id, s.span, diag.DIAG_T_INVALID_IMPORT_EXPORT, "export_assignment_in_esm", "ES export", "export =")
				}
			}
			// In TS, `export = Ident` may reference a type, interface, or namespace (not only a value).
			skip_value_check := false
			if ir, is_ir := ast.expr_without_parens(s.expression).(^ast.Ident_Ref); is_ir && ir != nil {
				if atom, ok := lookup_pb_atom(c, ir.name); ok {
					sym_id := binder.resolve_name(c.pb, file_id, ir.id, atom, binder.SYMBOL_ALL_MASK)
					if sym_id != binder.SYMBOL_ID_NONE {
						sym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, sym_id))
						if sym != nil && (sym.flags & binder.SYMBOL_VALUE_MASK) == {} &&
							(sym.flags & (binder.SYMBOL_TYPE_MASK | {.Namespace_Module, .Value_Module, .Alias})) != {} {
							skip_value_check = true
						}
					}
				}
			}
			if !skip_value_check {
				_ = check_expr(c, file_id, s.expression)
			}
		}

	case ^ast.Ts_Namespace_Export_Declaration:
		_check_ts_namespace_export_declaration(c, file_id, s)
	}

	if (c.opts.no_unused_locals || c.opts.no_unused_parameters) && !c.in_non_arrow_fn && c.cur_class_sym == binder.SYMBOL_ID_NONE {
		if f := binder.get_file(c.pb, file_id); f != nil && f.program != nil && len(f.program.body) > 0 {
			if ast.stmt_id(stmt) == ast.stmt_id(f.program.body[len(f.program.body) - 1]) {
				_check_file_unused_bindings(c, file_id, f)
			}
		}
	}
}

@(private = "file")
_check_switch_case_excess_props :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	span: sp.Span,
	case_t, disc_t: ct.Type_Id,
) {
	if c.diags == nil || disc_t == ct.TYPE_NONE || disc_t == ct.TYPE_ANY || disc_t == ct.TYPE_UNKNOWN || disc_t == ct.TYPE_ERROR {
		return
	}
	dh := ct.store_header(&c.store, disc_t)
	if dh == nil || dh.kind != .Object {
		return
	}
	ensure_object_members_resolved(c, disc_t)
	dobj := ct.store_object(&c.store, disc_t)
	if dobj == nil || len(ct.object_props(&c.store, dobj)) == 0 {
		return
	}
	if _, has_str_idx := get_index_value_of_type(c, disc_t, ct.TYPE_STRING); has_str_idx {
		return
	}
	cobj := ct.store_object(&c.store, case_t)
	if cobj == nil {
		return
	}
	for cp in ct.object_props(&c.store, cobj) {
		if _, found := get_property_of_type(c, disc_t, cp.name); !found {
			emit_diag(c, file_id, span, diag.DIAG_T_EXCESS_PROPERTY, "excess_property", type_string(c, disc_t), prop_display_name(c, cp.name))
			return
		}
	}
}

@(private = "file")
_Syntactic_Truthy_Semantics :: enum u8 {
	None      = 0,
	Always    = 1,
	Never     = 2,
	Sometimes = 3,
}

@(private = "file", require_results)
_get_syntactic_truthy_semantics :: proc(c: ^Checker, file_id: binder.File_Id, expr: ast.Expr) -> _Syntactic_Truthy_Semantics {
	if expr == nil {
		return .Sometimes
	}
	cur := expr
	for cur != nil {
		prev := cur
		#partial switch e in cur {
		case ^ast.Paren_Expr:
			cur = e.expression if e != nil else nil
		case ^ast.Ts_As_Expr:
			cur = e.expression if e != nil else nil
		case ^ast.Ts_Satisfies_Expr:
			cur = e.expression if e != nil else nil
		case ^ast.Ts_Type_Assertion:
			cur = e.expression if e != nil else nil
		case ^ast.Ts_Non_Null_Expr:
			cur = e.expression if e != nil else nil
		}
		if cur == prev {
			break
		}
	}
	if cur == nil {
		return .Sometimes
	}
	#partial switch e in cur {
	case ^ast.Numeric_Literal:
		if e == nil {
			return .Sometimes
		}
		if e.raw == "0" || e.raw == "1" {
			return .Sometimes
		}
		return .Never if e.value == 0 else .Always
	case ^ast.Array_Expr, ^ast.Arrow_Function_Expr, ^ast.BigInt_Literal, ^ast.Class_Node,
	     ^ast.Function_Node, ^ast.Jsx_Element, ^ast.Jsx_Fragment, ^ast.Object_Expr, ^ast.RegExp_Literal:
		return .Always
	case ^ast.Null_Literal:
		return .Never
	case ^ast.Unary_Expr:
		if e != nil && e.op == .Void {
			return .Never
		}
	case ^ast.String_Literal:
		if e != nil {
			return .Always if len(e.value) > 0 else .Never
		}
	case ^ast.Template_Literal:
		if e != nil && len(e.expressions) == 0 && len(e.quasis) == 1 {
			return .Always if len(e.quasis[0].cooked) > 0 else .Never
		}
	case ^ast.Conditional_Expr:
		if e != nil {
			a := u8(_get_syntactic_truthy_semantics(c, file_id, e.consequent))
			b := u8(_get_syntactic_truthy_semantics(c, file_id, e.alternate))
			return _Syntactic_Truthy_Semantics(a | b)
		}
	case ^ast.Static_Member_Expr, ^ast.Computed_Member_Expr:
		// TS2845: Direct reference to a single literal enum member in a condition (`if (Nums.Zero)` / `Nums.One ? ...`).
		et := _get_cached_node_type(c, file_id, ast.expr_id(cur))
		if et != ct.TYPE_NONE && (.Enum_Literal in ct.store_flags(&c.store, et)) {
			if lit := ct.store_literal(&c.store, et); lit != nil {
				if lit.kind == .Number {
					return .Never if lit.num_val == 0 else .Always
				}
				if lit.kind == .String {
					return .Never if len(lit.raw_text) == 0 else .Always
				}
			}
		}
	case ^ast.Ident_Ref:
		if e != nil && e.name == "undefined" {
			if atom, ok := lookup_pb_atom(c, "undefined"); ok {
				sym := binder.resolve_name(c.pb, file_id, e.id, atom, binder.SYMBOL_VALUE_MASK)
				if sym == binder.SYMBOL_ID_NONE {
					return .Never
				}
				if s := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, sym)); s != nil && (.Ambient in s.flags) && s.parent == binder.SYMBOL_ID_NONE {
					return .Never
				}
			} else {
				return .Never
			}
		}
	}
	return .Sometimes
}

@(private = "file")
_check_truthiness_expr :: proc(c: ^Checker, file_id: binder.File_Id, expr: ast.Expr, is_while: bool = false) {
	if expr == nil {
		return
	}
	t := check_expr(c, file_id, expr)
	if t == ct.TYPE_VOID {
		emit_diag(c, file_id, ast.expr_span(expr), diag.DIAG_T_INVALID_OPERATOR, "void_truthiness_test", "non-void expression", "void")
		return
	}
	if is_while {
		if _, is_null := ast.expr_without_parens(expr).(^ast.Null_Literal); is_null {
			return
		}
	}
	sem := _get_syntactic_truthy_semantics(c, file_id, expr)
	if sem == .Always {
		emit_diag(c, file_id, ast.expr_span(expr), diag.DIAG_T_INVALID_OPERATOR, "always_truthy_expression", "conditional expression", "always truthy")
	} else if sem == .Never {
		emit_diag(c, file_id, ast.expr_span(expr), diag.DIAG_T_INVALID_OPERATOR, "always_falsy_expression", "conditional expression", "always falsy")
	}
}

@(private = "package")
_check_stmt_list :: proc(c: ^Checker, file_id: binder.File_Id, stmts: []ast.Stmt) {
	if c.opts.allow_unreachable_code {
		for sub in stmts {
			check_stmt(c, file_id, sub)
		}
		return
	}
	terminated := false
	reported_unreachable := false
	for sub in stmts {
		if terminated && !reported_unreachable && !_stmt_allowed_when_unreachable(sub) {
			emit_diag(c, file_id, ast.stmt_span(sub), diag.DIAG_T_UNREACHABLE_CODE, "unreachable_code")
			reported_unreachable = true
		}
		check_stmt(c, file_id, sub)
		if !terminated && _stmt_terminates_switch_case(c, file_id, sub) {
			terminated = true
		}
	}
}

@(private = "file", require_results)
_stmt_allowed_when_unreachable :: proc(stmt: ast.Stmt) -> bool {
	if stmt == nil {
		return true
	}
	#partial switch s in stmt {
	case ^ast.Empty_Stmt, ^ast.Invalid_Stmt, ^ast.Ts_Interface_Declaration, ^ast.Ts_Type_Alias_Declaration:
		return true
	case ^ast.Function_Node:
		return true
	case ^ast.Variable_Declaration:
		if s != nil && s.kind == .Var {
			for &d in s.declarations {
				if d.init != nil {
					return false
				}
			}
			return true
		}
	}
	return false
}

// =============================================================================
// Variable Declarations & Destructuring Patterns
// =============================================================================

@(private = "file")
_check_variable_declaration :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	vd: ^ast.Variable_Declaration,
) {
	if vd == nil {
		return
	}
	is_const := vd.kind == .Const || vd.kind == .Using || vd.kind == .Await_Using
	is_using := vd.kind == .Using || vd.kind == .Await_Using
	if vd.kind == .Await_Using && !vd.declare && !_is_declaration_file(c, file_id) &&
		!c.in_async && !c.in_non_arrow_fn && c.cur_class_sym == binder.SYMBOL_ID_NONE &&
		c.opts.target < .ES2017 {
		emit_diag(c, file_id, vd.span, diag.DIAG_T_INVALID_IMPORT_EXPORT, "top_level_await_using_target", "target >= es2017", "top-level await using")
	}
	is_js := _is_js_file_id(c, file_id)
	jsdoc_vd_type := ct.TYPE_NONE
	if is_js && len(vd.declarations) == 1 && vd.declarations[0].type_annotation == nil {
		jsdoc_vd_type = _lookup_jsdoc_var_type(c, file_id, vd.span.start)
	}

	for &decl in vd.declarations {
		c.instantiation_count = 0
		c.complexity_limit_emitted = false
		if decl.definite && decl.type_annotation == nil && !vd.declare && !_is_declaration_file(c, file_id) {
			// TS1264: Declarations with definite assignment assertions must also have type annotations.
			emit_diag(c, file_id, decl.span, diag.DIAG_T_DEFINITE_ASSIGNMENT, "definite_assignment_needs_type_annotation", "type annotation", "!")
		}
		ann_t := get_type_from_type_annotation(c, file_id, decl.type_annotation)
		if ann_t == ct.TYPE_NONE && jsdoc_vd_type != ct.TYPE_NONE {
			ann_t = jsdoc_vd_type
		}
		var_t := ann_t

		if decl.init != nil {
			if c.diags != nil && !_should_suppress_diags_for_file(c, file_id) {
				#partial switch fn_init in ast.expr_without_parens(decl.init) {
				case ^ast.Arrow_Function_Expr:
					if fn_init != nil {
						_check_formal_params_order(c, file_id, fn_init.params)
						body_block, _ := fn_init.body.(^ast.Function_Body)
						_check_param_initializer_refs(c, file_id, fn_init.params, body_block)
					}
				case ^ast.Function_Node:
					if fn_init != nil {
						_check_formal_params_order(c, file_id, fn_init.params)
						_check_param_initializer_refs(c, file_id, fn_init.params, fn_init.body)
					}
				}
			}
			if ann_t == ct.TYPE_NONE && !c.in_const_context && _is_empty_array_literal(decl.init) {
				if _, is_bi := decl.binding.(^ast.Binding_Ident); is_bi {
					var_t = make_evolving_array_type(c)
					_cache_node_type(c, file_id, ast.expr_id(decl.init), var_t)
				} else if _, is_ap := decl.binding.(^ast.Array_Pattern); is_ap {
					// In TypeScript, destructuring `[]` with an array pattern (`let [a] = []`) treats `[]`
					// as a 0-length tuple `[]` so missing elements without defaults report TS2493.
					empty_tup, _ := ct.make_tuple_type(&c.store, nil, nil, nil, false)
					var_t = empty_tup
					_cache_node_type(c, file_id, ast.expr_id(decl.init), var_t)
				} else {
					init_t := check_expr(c, file_id, decl.init, ann_t)
					var_t = _strip_fresh_objects_only(c, init_t) if is_const else widen_fresh_type(c, init_t)
				}
			} else {
				ctx_t := ann_t
				if ctx_t == ct.TYPE_NONE && _pattern_has_array_pattern(decl.binding) {
					ctx_t = _synthesize_destructuring_tuple_hint(c, file_id, decl.binding)
				}
				expando_props: [dynamic; 16]ct.Prop_Info
				pre_sym := binder.SYMBOL_ID_NONE
				prev_sym_t := ct.TYPE_NONE
				has_pre_sym := false
				if vd.kind == .Const {
					if bi, is_bi := decl.binding.(^ast.Binding_Ident); is_bi && bi != nil && _is_expando_candidate_fn(c, decl.init, ann_t) {
						raw_sym := _node_symbol(c, file_id, decl.id)
						if raw_sym == binder.SYMBOL_ID_NONE {
							raw_sym = _node_symbol(c, file_id, bi.id)
						}
						if raw_sym != binder.SYMBOL_ID_NONE {
							canon := binder.get_canonical_symbol(c.pb, raw_sym)
							if int(canon) < len(c.symbol_types) {
								pre_sym = canon
								prev_sym_t = c.symbol_types[canon]
								has_pre_sym = true
								c.symbol_types[canon] = ann_t if ann_t != ct.TYPE_NONE else ct.TYPE_ANY
							}
						}
						_collect_expando_fn_props(c, file_id, vd, bi.name, ann_t, &expando_props)
						if has_pre_sym {
							if ann_t != ct.TYPE_NONE {
								c.symbol_types[pre_sym] = ann_t
							} else if len(expando_props) > 0 {
								c.symbol_types[pre_sym] = _make_prelim_expando_fn_type(c, file_id, decl.init, expando_props[:])
							} else {
								c.symbol_types[pre_sym] = prev_sym_t
								has_pre_sym = false
							}
						}
					}
				}
				// Pre-seed `const x = (expr) as T` symbol type before checking `expr` so self-references
				// inside `expr` see `T` instead of `any` (matching `tsgo`).
				if ann_t == ct.TYPE_NONE && !has_pre_sym {
					if bi, is_bi := decl.binding.(^ast.Binding_Ident); is_bi && bi != nil {
						assert_tn: ast.Ts_Type
						#partial switch ae in ast.expr_without_parens(decl.init) {
						case ^ast.Ts_As_Expr:
							if ae != nil && ae.type_annotation != nil && !is_const_type_reference(ae.type_annotation) {
								assert_tn = ae.type_annotation
							}
						case ^ast.Ts_Type_Assertion:
							if ae != nil && ae.type_annotation != nil && !is_const_type_reference(ae.type_annotation) {
								assert_tn = ae.type_annotation
							}
						}
						if assert_tn != nil {
							raw_sym := _node_symbol(c, file_id, decl.id)
							if raw_sym == binder.SYMBOL_ID_NONE {
								raw_sym = _node_symbol(c, file_id, bi.id)
							}
							if raw_sym != binder.SYMBOL_ID_NONE {
								canon := binder.get_canonical_symbol(c.pb, raw_sym)
								if int(canon) < len(c.symbol_types) {
									assert_t := get_type_from_type_node(c, file_id, assert_tn)
									if assert_t != ct.TYPE_NONE && assert_t != ct.TYPE_ERROR {
										pre_sym = canon
										prev_sym_t = c.symbol_types[canon]
										has_pre_sym = true
										c.symbol_types[canon] = assert_t if is_const else widen_fresh_type(c, assert_t)
									}
								}
							}
						}
					}
				}
				// Mark unannotated generic-call-initialized variable as resolving during initializer checking
				// so self-referencing generic call initializers (`const res1 = fn1(() => res1)`) report TS7022 under `noImplicitAny`.
				circ_sym := binder.SYMBOL_ID_NONE
				prev_circ_resolving := false
				if ann_t == ct.TYPE_NONE && c.opts.no_implicit_any && !has_pre_sym && !is_js && !vd.declare && !_is_declaration_file(c, file_id) {
					if bi, is_bi := decl.binding.(^ast.Binding_Ident); is_bi && bi != nil {
						if call_init, is_call_init := ast.expr_without_parens(decl.init).(^ast.Call_Expr); is_call_init && call_init != nil &&
							_call_init_callee_is_generic(c, file_id, call_init) {
							raw_csym := _node_symbol(c, file_id, decl.id)
							if raw_csym == binder.SYMBOL_ID_NONE {
								raw_csym = _node_symbol(c, file_id, bi.id)
							}
							if raw_csym != binder.SYMBOL_ID_NONE {
								cs := binder.get_canonical_symbol(c.pb, raw_csym)
								if int(cs) < len(c.resolving_value) {
									circ_sym = cs
									prev_circ_resolving = c.resolving_value[cs]
									c.resolving_value[cs] = true
								}
							}
						}
					}
				}
				init_t := check_expr(c, file_id, decl.init, ctx_t)
				if circ_sym != binder.SYMBOL_ID_NONE {
					c.resolving_value[circ_sym] = prev_circ_resolving
				}
				if has_pre_sym {
					c.symbol_types[pre_sym] = prev_sym_t
				}
				if ann_t != ct.TYPE_NONE {
					eff_init_t := init_t
					if len(expando_props) > 0 {
						eff_init_t = _combine_callable_with_expando_props(c, init_t, expando_props[:])
					}
					_ = check_type_assignable_to(c, eff_init_t, ann_t, file_id, decl.span)
					var_t = ann_t
				} else if is_const {
					if _maybe_refine_never_fn_init(c, file_id, decl.init, init_t) {
						var_t = init_t
					} else {
						var_t = _strip_fresh_objects_only(c, init_t)
					}
					if len(expando_props) > 0 {
						var_t = _combine_callable_with_expando_props(c, var_t, expando_props[:])
					}
				} else {
					_ = _maybe_refine_never_fn_init(c, file_id, decl.init, init_t)
					if !c.opts.strict_null_checks && c.opts.no_implicit_any && !is_js &&
						_pattern_has_array_pattern(decl.binding) && _tuple_has_nullish_widening(c, init_t) {
						_emit_widening_tuple_destr_diags(c, file_id, decl.binding, decl.init, init_t)
					}
					var_t = widen_fresh_type(c, init_t)
					if !c.opts.strict_null_checks {
						var_t = _widen_non_strict_nullish_containers(c, var_t)
						// TS7005 under `!strictNullChecks && noImplicitAny`: unannotated `var x = null`,
						// `var x1 = undefined`, `var a = []`, `var a = [null, undefined]` widen to `any` / `any[]`.
						if c.opts.no_implicit_any && !is_js && !vd.declare && !_is_declaration_file(c, file_id) && c.diags != nil {
							if bi, is_bi := decl.binding.(^ast.Binding_Ident); is_bi && bi != nil {
								widened_implicit_any := (init_t == ct.TYPE_NULL || init_t == ct.TYPE_UNDEFINED)
								if !widened_implicit_any && _is_nullish_or_empty_array_literal_init(decl.init) {
									if arr_el, _, is_arr := get_array_element_type(c, var_t); is_arr && arr_el == ct.TYPE_ANY {
										widened_implicit_any = true
									}
								}
								if widened_implicit_any {
									ev_sym := _node_symbol(c, file_id, decl.id)
									if ev_sym == binder.SYMBOL_ID_NONE {
										ev_sym = _node_symbol(c, file_id, bi.id)
									}
									is_evolved := ev_sym != binder.SYMBOL_ID_NONE && _is_symbol_mutated_in_file(c, file_id, binder.get_canonical_symbol(c.pb, ev_sym))
									if !is_evolved {
										emit_diag(c, file_id, bi.span, diag.DIAG_T_IMPLICIT_ANY, "implicit_any_var", "type annotation", type_string(c, var_t))
									}
								}
							}
						}
					} else if init_t == ct.TYPE_UNDEFINED || init_t == ct.TYPE_NULL {
						// Evolving `any` local (`let x = undefined; x = ...;`): allow subsequent
						// assignments of any type while CFA tracks the evolved type at read sites.
						if bi, is_bi := decl.binding.(^ast.Binding_Ident); is_bi && bi != nil {
							ev_sym := _node_symbol(c, file_id, decl.id)
							if ev_sym == binder.SYMBOL_ID_NONE {
								ev_sym = _node_symbol(c, file_id, bi.id)
							}
							if ev_sym != binder.SYMBOL_ID_NONE && _is_symbol_mutated_in_file(c, file_id, binder.get_canonical_symbol(c.pb, ev_sym)) {
								var_t = ct.TYPE_ANY
							}
						}
					}
				}
			}
			if is_using && !vd.declare && !_is_declaration_file(c, file_id) {
				_check_using_disposable(c, file_id, decl.span, var_t, vd.kind == .Await_Using)
			}
		} else if var_t == ct.TYPE_NONE {
			var_t = ct.TYPE_ANY
		}

		// Record binding symbol types (simple ident or destructuring pattern).
		if bi, is_bi := decl.binding.(^ast.Binding_Ident); is_bi && bi != nil {
			sym_id := _node_symbol(c, file_id, decl.id)
			if sym_id == binder.SYMBOL_ID_NONE {
				sym_id = _node_symbol(c, file_id, bi.id)
			}
			if sym_id != binder.SYMBOL_ID_NONE {
				canon_sym := binder.get_canonical_symbol(c.pb, sym_id)
				has_explicit_type_or_init := decl.type_annotation != nil || decl.init != nil
				effective_t := _record_and_check_var_redecl(c, file_id, vd.kind == .Var, canon_sym, decl.id, bi.span, var_t, has_explicit_type_or_init)
				var_t = effective_t
			}
			_cache_node_type(c, file_id, bi.id, var_t)
			_cache_node_type(c, file_id, decl.id, var_t)
		} else {
			init_is_fresh_lit := false
			if decl.init != nil {
				unw_init := ast.expr_without_parens(decl.init)
				#partial switch oe in unw_init {
				case ^ast.Object_Expr:
					init_is_fresh_lit = true
					// TS2353: Destructuring a fresh object literal (`var { x } = { x: 1, y: 2 }`)
					// rejects excess explicitly-written own properties when the pattern is non-empty and has no rest.
					if decl.type_annotation == nil && c.diags != nil && oe != nil {
						if op, is_op := decl.binding.(^ast.Object_Pattern); is_op && op != nil && len(op.properties) > 0 && op.rest == nil {
							_check_destructuring_object_literal_excess(c, file_id, op, oe)
						}
					}
				case ^ast.Array_Expr:
					init_is_fresh_lit = true
				}
			}
			src_flow_target: Flow_Target
			src_flow_id := binder.FLOW_ID_NONE
			if decl.init != nil && !init_is_fresh_lit {
				src_flow_target = _extract_flow_target(c, file_id, decl.init)
				if src_flow_target.valid {
					if f_bind := binder.get_file(c.pb, file_id); f_bind != nil {
						init_nid := ast.expr_id(decl.init)
						if init_nid != syntax.NODE_ID_NONE && int(init_nid) < len(f_bind.node_flow) {
							src_flow_id = f_bind.node_flow[init_nid]
						}
					}
				}
			}
			_bind_pattern_types(c, file_id, decl.binding, var_t, is_const, true, vd.kind == .Var, init_is_fresh_lit, decl.type_annotation != nil, src_flow_target, src_flow_id)
			_cache_node_type(c, file_id, decl.id, var_t)
		}
	}
}

@(private = "package", require_results)
_call_init_callee_is_generic :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	call: ^ast.Call_Expr,
) -> bool {
	if call == nil || call.callee == nil || call.type_arguments != nil {
		return false
	}
	save_diags := c.diags
	c.diags = nil
	c.flow_state.eval_depth += 1
	callee_t := check_expr(c, file_id, call.callee)
	c.flow_state.eval_depth -= 1
	c.diags = save_diags
	if callee_t == ct.TYPE_NONE || callee_t == ct.TYPE_ANY || callee_t == ct.TYPE_ERROR {
		return false
	}
	sbuf: _Sig_Buf
	defer _sig_buf_destroy(&sbuf)
	_collect_signatures_buf(c, callee_t, false, &sbuf)
	for sid in _sig_buf_slice(&sbuf) {
		if sig := ct.store_signature(&c.store, sid); sig != nil && len(sig.type_params) > 0 {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_is_nullish_or_empty_array_literal_init :: proc "contextless" (init: ast.Expr) -> bool {
	if init == nil {
		return false
	}
	arr, is_arr := ast.expr_without_parens(init).(^ast.Array_Expr)
	if !is_arr || arr == nil {
		return false
	}
	if len(arr.elements) == 0 {
		return true
	}
	for raw in arr.elements {
		el, ok := ast.array_elem_as_expr(raw)
		if !ok || el == nil {
			return false
		}
		unw := ast.expr_without_parens(el)
		if _, is_null := unw.(^ast.Null_Literal); is_null {
			continue
		}
		if ir, is_ir := unw.(^ast.Ident_Ref); is_ir && ir != nil && ir.name == "undefined" {
			continue
		}
		return false
	}
	return true
}

@(private = "file")
_check_destructuring_object_literal_excess :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	pat: ^ast.Object_Pattern,
	obj: ^ast.Object_Expr,
) {
	if pat == nil || obj == nil || len(pat.properties) == 0 || pat.rest != nil {
		return
	}
	pat_keys_stack: [16]str.Atom = ---
	pat_keys_len := 0
	pat_keys_heap: [dynamic]str.Atom
	defer if pat_keys_heap.allocator.procedure != nil {
		delete(pat_keys_heap)
	}
	for &bp in pat.properties {
		ka, ok := _property_key_atom(c, file_id, ast.binding_property_key(&bp), bp.computed)
		if !ok {
			// Dynamic computed key in destructuring pattern — cannot reject excess properties.
			return
		}
		if pat_keys_heap.allocator.procedure != nil {
			_, _ = append(&pat_keys_heap, ka)
		} else if pat_keys_len < len(pat_keys_stack) {
			pat_keys_stack[pat_keys_len] = ka
			pat_keys_len += 1
		} else {
			pat_keys_heap, _ = make([dynamic]str.Atom, 0, len(pat_keys_stack) * 2, c.heap_alloc)
			for prev in pat_keys_stack {
				_, _ = append(&pat_keys_heap, prev)
			}
			_, _ = append(&pat_keys_heap, ka)
		}
	}
	pat_keys := pat_keys_heap[:] if pat_keys_heap.allocator.procedure != nil else pat_keys_stack[:pat_keys_len]

	for prop_kind in obj.properties {
		#partial switch pk in prop_kind {
		case ^ast.Object_Property:
			if pk == nil {
				continue
			}
			ka, ok := _property_key_atom(c, file_id, ast.object_property_key(pk), .Computed in pk.flags)
			if !ok {
				if .Computed in pk.flags {
					// Computed key `[k]` in fresh object literal is not a known destructured property (TS2353).
					emit_diag(c, file_id, pk.span, diag.DIAG_T_EXCESS_PROPERTY, "excess_property", "destructuring pattern", "[computed]")
				}
				continue
			}
			found := false
			for pka in pat_keys {
				if pka == ka {
					found = true
					break
				}
			}
			if !found {
				emit_diag(c, file_id, pk.span, diag.DIAG_T_EXCESS_PROPERTY, "excess_property", "destructuring pattern", prop_display_name(c, ka))
			}
		case ^ast.Object_Method_Property:
			if pk == nil {
				continue
			}
			ka, ok := _property_key_atom(c, file_id, pk.key, .Computed in pk.flags)
			if !ok {
				continue
			}
			found := false
			for pka in pat_keys {
				if pka == ka {
					found = true
					break
				}
			}
			if !found {
				emit_diag(c, file_id, pk.span, diag.DIAG_T_EXCESS_PROPERTY, "excess_property", "destructuring pattern", prop_display_name(c, ka))
			}
		}
	}
}

@(private = "package")
_bind_pattern_types :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	pat: ast.Binding_Pattern,
	src_type: ct.Type_Id,
	is_const: bool,
	report_errors: bool,
	is_var_decl: bool = false,
	allow_default_missing: bool = false,
	has_type_ann: bool = false,
	src_flow_target: Flow_Target = {},
	src_flow_id: binder.Flow_Id = binder.FLOW_ID_NONE,
) {
	if pat == nil {
		return
	}
	switch p in pat {
	case ^ast.Invalid_Binding:
		return

	case ^ast.Binding_Ident:
		if p == nil {
			return
		}
		t := _strip_fresh_objects_only(c, src_type) if is_const else widen_fresh_type(c, src_type)
		if sym_id := _node_symbol(c, file_id, p.id); sym_id != binder.SYMBOL_ID_NONE {
			canon_sym := binder.get_canonical_symbol(c.pb, sym_id)
			t = _record_and_check_var_redecl(c, file_id, is_var_decl, canon_sym, p.id, p.span, t, true)
		}
		_cache_node_type(c, file_id, p.id, t)

	case ^ast.Assignment_Pattern:
		if p == nil {
			return
		}
		// Destructuring defaults trigger ONLY on `undefined`, NEVER on `null` (matching JS/TS).
		nu_src := _strip_undefined_for_default(c, src_type)
		ctx_def := nu_src if (src_type != ct.TYPE_UNDEFINED && src_type != ct.TYPE_NONE && nu_src != ct.TYPE_NEVER) else ct.TYPE_NONE
		def_t := check_expr(c, file_id, p.right, ctx_def)
		if report_errors && has_type_ann && src_type != ct.TYPE_UNDEFINED && src_type != ct.TYPE_NONE &&
			src_type != ct.TYPE_ANY && src_type != ct.TYPE_ERROR && nu_src != ct.TYPE_NEVER {
			_ = check_type_assignable_to(c, def_t, nu_src, file_id, ast.expr_span(p.right))
		}
		eff_t := def_t
		if src_type != ct.TYPE_UNDEFINED && nu_src != ct.TYPE_NEVER {
			if src_type == ct.TYPE_ANY {
				eff_t = ct.TYPE_ANY
			} else if is_type_assignable_to(c, def_t, nu_src) {
				eff_t = nu_src
			} else {
				eff_t, _ = ct.make_union2(&c.store, nu_src, widen_fresh_type(c, def_t))
			}
		}
		_bind_pattern_types(c, file_id, p.left, eff_t, is_const, report_errors, is_var_decl, false, has_type_ann)

	case ^ast.Object_Pattern:
		if p == nil {
			return
		}
		eff_src, _ := ct.get_non_nullable_type(&c.store, src_type)
		is_rest_only_nullable_union := len(p.properties) == 0 && p.rest != nil && eff_src != ct.TYPE_NEVER
		if report_errors && c.opts.strict_null_checks && (ct.is_nullable_type(&c.store, src_type) || _type_contains_void(c, src_type)) && !is_rest_only_nullable_union {
			emit_diag(c, file_id, p.span, diag.DIAG_T_POSSIBLY_NULLISH, "destructure_nullish", "non-nullish object", type_string(c, src_type))
		}

		omitted_keys, _ := make([dynamic]str.Atom, 0, len(p.properties), c.heap_alloc)
		defer delete(omitted_keys)

		for &prop in p.properties {
			key_atom, key_ok := _property_key_atom(c, file_id, ast.binding_property_key(&prop), prop.computed)
			prop_t := ct.TYPE_ANY
			child_flow_target: Flow_Target
			if key_ok {
				_, _ = append(&omitted_keys, key_atom)
				if eff_src == ct.TYPE_ANY || eff_src == ct.TYPE_ERROR {
					prop_t = eff_src
				} else if pi, found := get_property_of_type(c, eff_src, key_atom); found {
					if report_errors && ((.Private in pi.flags) || (.Protected in pi.flags)) {
						_check_destructuring_prop_accessibility(c, file_id, prop.span, eff_src, pi, atom_str(c, key_atom))
					}
					prop_t = pi.type_id
					if (.Optional in pi.flags) && c.opts.strict_null_checks {
						prop_t, _ = ct.make_union2(&c.store, prop_t, ct.TYPE_UNDEFINED)
					}
				} else if _is_numeric_prop_name(atom_str(c, key_atom)) && _has_index_value_of_type(c, eff_src, ct.TYPE_NUMBER, &prop_t) {
					// Matched numeric index signature (e.g. `interface F { [idx: number]: boolean }; var { 1: c0 } = foo()`).
					prop_t = _include_undefined_for_unchecked_index(c, prop_t)
				} else if idx_v, has_idx := get_index_value_of_type(c, eff_src, ct.TYPE_STRING); has_idx {
					prop_t = _include_undefined_for_unchecked_index(c, idx_v)
				} else if _, has_default := prop.value.(^ast.Assignment_Pattern); has_default && (allow_default_missing || _object_allows_default_missing_prop(c, eff_src)) {
					// Destructuring a fresh/empty object literal with a default initializer (`const { a = 1 } = {}` or `{ a, b = a } = { a: 1 }`).
					prop_t = ct.TYPE_UNDEFINED
				} else if union_pt, ok_u := _lookup_prop_in_union_with_empty_obj(c, eff_src, key_atom); ok_u {
					prop_t = union_pt
				} else {
					if report_errors {
						emit_diag(c, file_id, prop.span, diag.DIAG_T_PROPERTY_NOT_EXIST, "property_not_exist", type_string(c, eff_src), atom_str(c, key_atom))
					}
					prop_t = ct.TYPE_ERROR
				}
				// Inherit control-flow narrowing on destructured object properties (`if (o.bar && o.nested.b) { const { bar, nested: { b } } = o; }`).
				if src_flow_target.valid && src_flow_id != binder.FLOW_ID_NONE && int(src_flow_target.prop_len) < MAX_FLOW_PROP_CHAIN {
					child_flow_target = src_flow_target
					child_flow_target.prop_chain[child_flow_target.prop_len] = key_atom
					child_flow_target.prop_syms[child_flow_target.prop_len] = binder.SYMBOL_ID_NONE
					child_flow_target.prop_len += 1
					if prop_t != ct.TYPE_ANY && prop_t != ct.TYPE_ERROR && prop_t != ct.TYPE_NONE {
						if f_bind := binder.get_file(c.pb, file_id); f_bind != nil {
							narrowed := _run_flow_walk(c, file_id, f_bind, src_flow_id, child_flow_target, prop_t)
							if narrowed != ct.TYPE_NONE && narrowed != ct.TYPE_ERROR && narrowed != ct.TYPE_SILENT_NEVER {
								prop_t = narrowed
							}
						}
					}
				}
			} else if prop.computed {
				if key_expr, is_kexpr := ast.property_key_as_expr(ast.binding_property_key(&prop)); is_kexpr && key_expr != nil {
					kt := _get_cached_node_type(c, file_id, ast.expr_id(key_expr))
					if kt == ct.TYPE_NONE {
						kt = check_expr(c, file_id, key_expr)
					}
					if idx_v, has_idx := get_index_value_of_type(c, eff_src, kt); has_idx {
						prop_t = _include_undefined_for_unchecked_index(c, idx_v)
					} else if arr_el, _, is_arr := get_array_element_type(c, eff_src); is_arr && (ct.store_flags(&c.store, kt) & ct.TYPE_FLAGS_NUMBER_LIKE) != {} {
						prop_t = _include_undefined_for_unchecked_index(c, arr_el)
					} else if report_errors && eff_src != ct.TYPE_ANY && eff_src != ct.TYPE_ERROR && kt != ct.TYPE_ANY && kt != ct.TYPE_ERROR {
						kf := ct.store_flags(&c.store, kt)
						if (kf & (ct.TYPE_FLAGS_STRING_LIKE | ct.TYPE_FLAGS_NUMBER_LIKE | ct.TYPE_FLAGS_ES_SYMBOL_LIKE)) != {} &&
							ct.store_kind(&c.store, kt) != .Union && ct.store_kind(&c.store, kt) != .Type_Parameter && ct.store_kind(&c.store, kt) != .Index {
							emit_diag(c, file_id, prop.span, diag.DIAG_T_INVALID_INDEX, "no_matching_index_signature", type_string(c, eff_src), type_string(c, kt))
							prop_t = ct.TYPE_ERROR
						}
					}
				}
			}
			_bind_pattern_types(c, file_id, prop.value, prop_t, is_const, report_errors, is_var_decl, false, has_type_ann, child_flow_target, src_flow_id)
		}

		if p.rest != nil {
			if report_errors && !_is_valid_object_rest_source(c, src_type) {
				emit_diag(c, file_id, p.rest.span, diag.DIAG_T_SPREAD_TYPE, "invalid_rest_type", "object type", type_string(c, src_type))
			}
			rest_t := _build_object_rest_type(c, eff_src, omitted_keys[:])
			_bind_pattern_types(c, file_id, p.rest.argument, rest_t, is_const, report_errors, is_var_decl, false, has_type_ann)
		}

	case ^ast.Array_Pattern:
		if p == nil {
			return
		}
		if report_errors && c.opts.strict_null_checks && ct.is_nullable_type(&c.store, src_type) {
			emit_diag(c, file_id, p.span, diag.DIAG_T_POSSIBLY_NULLISH, "destructure_nullish", "iterable", type_string(c, src_type))
		}
		eff_src, _ := ct.get_non_nullable_type(&c.store, src_type)
		iter_elem, is_iter := get_iterable_element_type(c, eff_src)
		if (!is_iter || eff_src == ct.TYPE_NEVER) && eff_src != ct.TYPE_ANY && eff_src != ct.TYPE_ERROR {
			if report_errors && (src_type == ct.TYPE_NULL || src_type == ct.TYPE_UNDEFINED || !is_iter) {
				emit_diag(c, file_id, p.span, diag.DIAG_T_NOT_ITERABLE, "destructure_not_iterable", "Iterable", type_string(c, src_type if eff_src == ct.TYPE_NEVER else eff_src))
			}
			iter_elem = ct.TYPE_ERROR
		}

		tup_src := _unwrap_destructure_tuple_source(c, eff_src)
		is_tup := ct.store_kind(&c.store, tup_src) == .Tuple
		is_union_with_tuple := _type_is_union_with_tuple(c, tup_src)
		for raw_el, idx in p.elements {
			switch el in raw_el {
			case ^ast.Elision:
				continue
			case ast.Binding_Pattern:
				el_t := iter_elem
				if is_tup {
					if cur_tup := ct.store_tuple(&c.store, tup_src); cur_tup != nil {
						if te, _, ok := _tuple_elem_type_at_index(c, cur_tup, idx); ok {
							el_t = te
						} else {
							_, has_def := el.(^ast.Assignment_Pattern)
							if report_errors && !(has_def && allow_default_missing) {
								emit_diag(c, file_id, ast.pattern_span(el), diag.DIAG_T_INVALID_INDEX, "tuple_destructure_oob", type_string(c, eff_src), "")
							}
							el_t = ct.TYPE_UNDEFINED
						}
					}
				} else if is_union_with_tuple {
					union_el, all_oob := _union_tuple_elem_type_at_index(c, tup_src, idx)
					if all_oob {
						_, has_def := el.(^ast.Assignment_Pattern)
						if report_errors && !(has_def && allow_default_missing) {
							emit_diag(c, file_id, ast.pattern_span(el), diag.DIAG_T_INVALID_INDEX, "tuple_destructure_oob", type_string(c, eff_src), "")
						}
						el_t = ct.TYPE_UNDEFINED
					} else {
						el_t = union_el
					}
				} else {
					el_t = _include_undefined_for_unchecked_index(c, iter_elem)
				}
				_bind_pattern_types(c, file_id, el, el_t, is_const, report_errors, is_var_decl, false, has_type_ann)
			}
		}

		if p.rest != nil {
			rest_t := _build_tuple_or_array_rest_type(c, eff_src, iter_elem, len(p.elements))
			_bind_pattern_types(c, file_id, p.rest.argument, rest_t, is_const, report_errors, is_var_decl, false, has_type_ann)
		}
	}
}

// TS2700: Rest types may only be created from object types.
@(private = "package", require_results)
_is_valid_object_rest_source :: proc(c: ^Checker, t: ct.Type_Id, depth: int = 0) -> bool {
	if depth >= 8 || t == ct.TYPE_NONE || t == ct.TYPE_ANY || t == ct.TYPE_ERROR || t == ct.TYPE_NEVER || t == ct.TYPE_SILENT_NEVER {
		return true
	}
	h := ct.store_header(&c.store, t)
	if h == nil {
		return true
	}
	if h.kind == .Union {
		u := ct.store_union(&c.store, t)
		if u == nil || len(u.types) == 0 {
			return true
		}
		has_non_nullish := false
		for m in u.types {
			mf := ct.store_flags(&c.store, m)
			if (mf & ct.TYPE_FLAGS_NULLABLE) != {} {
				continue
			}
			has_non_nullish = true
			if !_is_valid_object_rest_source(c, m, depth + 1) {
				return false
			}
		}
		return has_non_nullish
	}
	if h.kind == .Intersection {
		inter := ct.store_intersection(&c.store, t)
		if inter == nil || len(inter.types) == 0 {
			return true
		}
		for m in inter.types {
			if !_is_valid_object_rest_source(c, m, depth + 1) {
				return false
			}
		}
		return true
	}
	if h.kind == .Object || h.kind == .Tuple || (.Non_Primitive in h.flags) ||
		h.kind == .Type_Parameter || h.kind == .Indexed_Access || h.kind == .Index || h.kind == .Conditional || h.kind == .Mapped {
		return true
	}
	// Primitives, `null`, `undefined`, `void`, `unknown` are not valid object rest sources.
	return false
}

@(private = "package", require_results)
_include_undefined_for_unchecked_index :: proc(c: ^Checker, t: ct.Type_Id) -> ct.Type_Id {
	if !c.opts.no_unchecked_indexed_access || !c.opts.strict_null_checks {
		return t
	}
	if t == ct.TYPE_ANY || t == ct.TYPE_ERROR || t == ct.TYPE_NONE {
		return t
	}
	res, _ := ct.make_union2(&c.store, t, ct.TYPE_UNDEFINED)
	return res
}

@(private = "package", require_results)
_type_is_union_with_tuple :: proc(c: ^Checker, t: ct.Type_Id) -> bool {
	if ct.store_kind(&c.store, t) != .Union {
		return false
	}
	if u := ct.store_union(&c.store, t); u != nil {
		for m in u.types {
			if ct.store_kind(&c.store, m) == .Tuple {
				return true
			}
		}
	}
	return false
}

@(private = "package", require_results)
_unwrap_destructure_tuple_source :: proc(c: ^Checker, eff_src: ct.Type_Id) -> ct.Type_Id {
	k := ct.store_kind(&c.store, eff_src)
	if k == .Type_Parameter || k == .Substitution {
		if base := get_base_constraint_type(c, eff_src); base != ct.TYPE_NONE && base != eff_src {
			if ct.store_kind(&c.store, base) == .Tuple || _type_is_union_with_tuple(c, base) {
				return base
			}
		}
	}
	return eff_src
}

@(private = "package", require_results)
_union_tuple_elem_type_at_index :: proc(
	c: ^Checker,
	union_t: ct.Type_Id,
	idx: int,
) -> (ct.Type_Id, bool) {
	u := ct.store_union(&c.store, union_t)
	if u == nil || len(u.types) == 0 {
		return ct.TYPE_UNDEFINED, true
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
	parts_len := 0
	any_matched := false
	for m in u_copy {
		if ct.store_kind(&c.store, m) == .Tuple {
			if cur_tup := ct.store_tuple(&c.store, m); cur_tup != nil {
				if te, _, ok := _tuple_elem_type_at_index(c, cur_tup, idx); ok {
					if parts_len < len(parts) {
						parts[parts_len] = te
						parts_len += 1
					}
					any_matched = true
				} else if c.opts.strict_null_checks {
					if parts_len < len(parts) {
						parts[parts_len] = ct.TYPE_UNDEFINED
						parts_len += 1
					}
				}
			}
		} else if el, ok := get_iterable_element_type(c, m); ok {
			if parts_len < len(parts) {
				parts[parts_len] = _include_undefined_for_unchecked_index(c, el)
				parts_len += 1
			}
			any_matched = true
		}
	}
	if !any_matched || parts_len == 0 {
		return ct.TYPE_UNDEFINED, true
	}
	res, _ := ct.make_union(&c.store, parts[:parts_len])
	return res, false
}

@(private = "file", require_results)
_build_tuple_or_array_rest_type :: proc(
	c: ^Checker,
	eff_src: ct.Type_Id,
	iter_elem: ct.Type_Id,
	start_idx: int,
) -> ct.Type_Id {
	if eff_src == ct.TYPE_ANY || eff_src == ct.TYPE_ERROR {
		return eff_src
	}
	if ct.store_kind(&c.store, eff_src) == .Union {
		u := ct.store_union(&c.store, eff_src)
		if u != nil && len(u.types) > 0 {
			has_tup := false
			for m in u.types {
				if ct.store_kind(&c.store, m) == .Tuple {
					has_tup = true
					break
				}
			}
			if has_tup {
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
					m_iter, ok := get_iterable_element_type(c, m)
					if !ok {
						m_iter = iter_elem
					}
					parts[i] = _build_tuple_or_array_rest_type(c, m, m_iter, start_idx)
				}
				res, _ := ct.make_union(&c.store, parts)
				return res
			}
		}
		return make_array_type(c, iter_elem, false)
	}
	if ct.store_kind(&c.store, eff_src) != .Tuple {
		return make_array_type(c, iter_elem, false)
	}
	tup := ct.store_tuple(&c.store, eff_src)
	if tup == nil {
		return make_array_type(c, iter_elem, false)
	}
	// In JS/TS, destructuring rest (`const [a, ...rest] = roTup`) always allocates a fresh mutable tuple/array.
	n := len(tup.elem_types)

	// Check whether any `.Rest` or `.Variadic` element appears before `start_idx`.
	for i in 0 ..< min(start_idx, n) {
		ef := tup.elem_flags[i] if i < len(tup.elem_flags) else ct.Tuple_Elem_Flags{.Required}
		if .Rest in ef {
			if i == n - 1 {
				return make_array_type(c, tup.elem_types[i], false)
			}
			return make_array_type(c, iter_elem, false)
		}
		if .Variadic in ef {
			return make_array_type(c, iter_elem, false)
		}
	}

	if start_idx >= n {
		return eval_tuple_type(c, nil, nil, nil, false)
	}

	// Copy tail elements/flags/names out of `c.store.tuples` before `eval_tuple_type` mutates store.
	tail_len := n - start_idx
	elem_stack: [16]ct.Type_Id = ---
	flag_stack: [16]ct.Tuple_Elem_Flags = ---
	name_stack: [16]str.Atom = ---

	tail_elems, elems_heap := _stack_or_heap_copy(tup.elem_types[start_idx:n], elem_stack[:], c.heap_alloc)
	defer if elems_heap {
		delete(tail_elems, c.heap_alloc)
	}

	tail_flags: []ct.Tuple_Elem_Flags
	flags_heap := false
	if start_idx < len(tup.elem_flags) {
		end_f := min(n, len(tup.elem_flags))
		tail_flags, flags_heap = _stack_or_heap_copy(tup.elem_flags[start_idx:end_f], flag_stack[:], c.heap_alloc)
	}
	defer if flags_heap {
		delete(tail_flags, c.heap_alloc)
	}

	tail_names: []str.Atom
	names_heap := false
	if len(tup.elem_names) > start_idx {
		end_nm := min(n, len(tup.elem_names))
		tail_names, names_heap = _stack_or_heap_copy(tup.elem_names[start_idx:end_nm], name_stack[:], c.heap_alloc)
	}
	defer if names_heap {
		delete(tail_names, c.heap_alloc)
	}

	if len(tail_elems) != tail_len {
		return make_array_type(c, iter_elem, false)
	}
	return eval_tuple_type(c, tail_elems, tail_flags, tail_names, false)
}

@(private = "file", require_results)
_build_object_rest_type :: proc(c: ^Checker, src_type: ct.Type_Id, omitted: []str.Atom, depth: int = 0) -> ct.Type_Id {
	if depth >= 6 {
		return src_type
	}
	sk := ct.store_kind(&c.store, src_type)
	if sk == .Mapped {
		if resolved := resolve_mapped_type(c, src_type); resolved != ct.TYPE_NONE && resolved != src_type {
			return _build_object_rest_type(c, resolved, omitted, depth + 1)
		}
		return src_type
	}
	if sk == .Union {
		u := ct.store_union(&c.store, src_type)
		if u == nil || len(u.types) == 0 {
			return src_type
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
			parts[i] = _build_object_rest_type(c, m, omitted, depth + 1)
		}
		res, _ := ct.make_union(&c.store, parts)
		return res
	}
	if sk == .Intersection {
		inter := ct.store_intersection(&c.store, src_type)
		if inter == nil || len(inter.types) == 0 {
			return src_type
		}
		m_stack: [16]ct.Type_Id = ---
		m_copy, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
		defer if m_heap {
			delete(m_copy, c.heap_alloc)
		}
		parts_stack: [16]ct.Type_Id = ---
		parts, parts_heap := _stack_or_heap_alloc(ct.Type_Id, parts_stack[:], len(m_copy), c.heap_alloc)
		defer if parts_heap {
			delete(parts, c.heap_alloc)
		}
		for m, i in m_copy {
			parts[i] = _build_object_rest_type(c, m, omitted, depth + 1)
		}
		res, _ := ct.make_intersection(&c.store, parts)
		return res
	}
	if sk != .Object {
		return src_type
	}
	ensure_object_members_resolved(c, src_type)
	sobj := ct.store_object(&c.store, src_type)
	if sobj == nil {
		return ct.TYPE_EMPTY_OBJECT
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

	obj_id, _ := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	mb_mark := member_builder_push(c)
	defer member_builder_pop(c, mb_mark)
	for p in props_snap {
		skip := false
		for om in omitted {
			if p.name == om {
				skip = true
				break
			}
		}
		if skip || (.Private in p.flags) || (.Protected in p.flags) {
			continue
		}
		// TS #23734: Object rest `{ ...rest }` creates mutable own data properties (removes `readonly` and accessors).
		rp := p
		if (.Get_Accessor in rp.flags) || (.Set_Accessor in rp.flags) {
			rp.write_type_id = ct.TYPE_NONE
		}
		rp.flags -= {.Readonly, .Get_Accessor, .Set_Accessor}
		member_builder_push_prop_unique(c, rp)
	}
	for ii in idx_snap {
		member_builder_add_index_info(c, mb_mark, ii, true)
	}
	member_builder_freeze(c, obj_id, mb_mark)
	return obj_id
}

// =============================================================================
// Switch Fallthrough (TS7029) & Derived Constructor `super()` (TS2377 / TS17009)
// =============================================================================

@(private = "file")
_check_switch_fallthrough :: proc(c: ^Checker, file_id: binder.File_Id, s: ^ast.Switch_Stmt) {
	if s == nil || len(s.cases) < 2 {
		return
	}
	for i in 0 ..< len(s.cases) - 1 {
		cs := s.cases[i]
		if cs == nil || len(cs.consequent) == 0 {
			continue
		}
		if !_stmt_list_terminates_switch_case(c, file_id, cs.consequent) {
			emit_diag(c, file_id, cs.span, diag.DIAG_T_FALLTHROUGH_CASE, "fallthrough_case")
		}
	}
}

@(private = "file", require_results)
_stmt_list_terminates_switch_case :: proc(c: ^Checker, file_id: binder.File_Id, stmts: []ast.Stmt) -> bool {
	for s in stmts {
		if _stmt_terminates_switch_case(c, file_id, s) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_stmt_terminates_switch_case :: proc(c: ^Checker, file_id: binder.File_Id, stmt: ast.Stmt) -> bool {
	if stmt == nil {
		return false
	}
	#partial switch s in stmt {
	case ^ast.Return_Stmt, ^ast.Throw_Stmt, ^ast.Break_Stmt, ^ast.Continue_Stmt:
		return true
	case ^ast.Block_Stmt:
		return s != nil && _stmt_list_terminates_switch_case(c, file_id, s.body)
	case ^ast.Labeled_Stmt:
		return s != nil && _stmt_terminates_switch_case(c, file_id, s.body)
	case ^ast.If_Stmt:
		if s == nil {
			return false
		}
		unwrapped := ast.expr_without_parens(s.test)
		if bl, is_b := unwrapped.(^ast.Boolean_Literal); is_b && bl != nil {
			if bl.value {
				return _stmt_terminates_switch_case(c, file_id, s.consequent)
			}
			return s.alternate != nil && _stmt_terminates_switch_case(c, file_id, s.alternate)
		}
		return s.alternate != nil &&
			_stmt_terminates_switch_case(c, file_id, s.consequent) &&
			_stmt_terminates_switch_case(c, file_id, s.alternate)
	case ^ast.Try_Stmt:
		if s == nil {
			return false
		}
		if s.finalizer != nil && _stmt_list_terminates_switch_case(c, file_id, s.finalizer.body) {
			return true
		}
		try_term := s.block != nil && _stmt_list_terminates_switch_case(c, file_id, s.block.body)
		catch_term := s.handler == nil || (s.handler.body != nil && _stmt_list_terminates_switch_case(c, file_id, s.handler.body.body))
		return try_term && catch_term
	}
	return stmt_terminates_with_flow(c, file_id, stmt)
}

// =============================================================================
// Namespace/Module Declarations & Loops (`for-in`, `for-of`)
// =============================================================================

@(private = "package", require_results)
_is_declaration_file :: proc "contextless" (c: ^Checker, file_id: binder.File_Id) -> bool {
	if c == nil || c.prog == nil || file_id == binder.FILE_ID_NONE || int(file_id) >= len(c.prog.files) {
		return false
	}
	return c.prog.files[file_id].is_declaration_file
}

@(private = "file")
_check_module_declaration :: proc(c: ^Checker, file_id: binder.File_Id, md: ^ast.Ts_Module_Declaration) {
	if md == nil {
		return
	}
	if c.opts.erasable_syntax_only && !md.declare && !_is_declaration_file(c, file_id) {
		// Skip ambient string modules (`declare module "foo"`), synthetic Astro `__mimir_sc*`
		// namespaces, and purely type-only namespaces (which TS 5.8 allows as erasable).
		name_str := ""
		name_span := md.span
		is_string_mod := false
		switch nm in md.name {
		case ^ast.Binding_Ident:
			if nm != nil {
				name_str = nm.name
				name_span = nm.span
			}
		case ^ast.Ident_Name:
			if nm != nil {
				name_str = nm.name
				name_span = nm.span
			}
		case ^ast.String_Literal:
			is_string_mod = true
		}
		is_astro_synthetic := len(name_str) >= 10 && name_str[:10] == "__mimir_sc"
		if !is_string_mod && !is_astro_synthetic && _module_decl_has_runtime_code(md) {
			emit_diag(c, file_id, name_span, diag.DIAG_T_NON_ERASABLE_SYNTAX, "erasable_syntax_only", "erasable syntax", "namespace")
		}
	}
	if md.body == nil {
		return
	}
	switch b in md.body {
	case ^ast.Ts_Module_Declaration:
		_check_module_declaration(c, file_id, b)
	case ^ast.Ts_Module_Block:
		if b != nil {
			_check_stmt_list(c, file_id, b.body)
		}
	}
}

@(private = "file", require_results)
_module_decl_has_runtime_code :: proc(md: ^ast.Ts_Module_Declaration) -> bool {
	if md == nil || md.declare || md.body == nil {
		return false
	}
	switch b in md.body {
	case ^ast.Ts_Module_Declaration:
		return _module_decl_has_runtime_code(b)
	case ^ast.Ts_Module_Block:
		if b == nil {
			return false
		}
		for st in b.body {
			if _stmt_has_runtime_code(st) {
				return true
			}
		}
	}
	return false
}

@(private = "file", require_results)
_stmt_has_runtime_code :: proc(stmt: ast.Stmt) -> bool {
	if stmt == nil {
		return false
	}
	#partial switch s in stmt {
	case ^ast.Empty_Stmt, ^ast.Invalid_Stmt, ^ast.Ts_Interface_Declaration, ^ast.Ts_Type_Alias_Declaration:
		return false
	case ^ast.Ts_Module_Declaration:
		return _module_decl_has_runtime_code(s)
	case ^ast.Ts_Enum_Declaration:
		return s != nil && !s.declare
	case ^ast.Function_Node:
		return s != nil && (.Declare not_in s.flags) && s.body != nil
	case ^ast.Class_Node:
		return s != nil && (.Declare not_in s.flags)
	case ^ast.Variable_Declaration:
		return s != nil && !s.declare
	case ^ast.Export_Declaration:
		return s != nil && s.export_kind != .Type && s.declaration != nil && _stmt_has_runtime_code(ast.decl_to_stmt(s.declaration))
	case ^ast.Import_Declaration:
		return s != nil && s.import_kind != .Type
	case ^ast.Export_Named_Declaration:
		return s != nil && s.export_kind != .Type
	case ^ast.Export_From_Declaration:
		return s != nil && s.export_kind != .Type
	case ^ast.Export_All_Declaration:
		return s != nil && s.export_kind != .Type
	case ^ast.Ts_Import_Equals_Declaration:
		return s != nil && s.import_kind != .Type
	}
	return true
}

@(private = "file")
_check_for_in_stmt :: proc(c: ^Checker, file_id: binder.File_Id, s: ^ast.For_In_Stmt) {
	if s == nil {
		return
	}
	// TS2491: The left-hand side of a `for..in` statement cannot be a destructuring pattern.
	// Also handle `for (var x in x)` where `x` is a fresh unannotated `var` declared by this loop:
	// seed `symbol_types[x] = any` temporarily so evaluating `s.right` does not prematurely resolve `x` to `string`.
	self_var_sym := binder.SYMBOL_ID_NONE
	switch l in s.left {
	case ^ast.Variable_Declaration:
		if l != nil {
			for &d in l.declarations {
				if d.type_annotation != nil {
					// TS2404: The left-hand side of a 'for...in' statement cannot use a type annotation.
					emit_diag(c, file_id, d.span, diag.DIAG_T_INVALID_OPERATOR, "for_in_type_annotation", "unannotated variable", "type annotation")
				}
				#partial switch b in d.binding {
				case ^ast.Object_Pattern, ^ast.Array_Pattern:
					emit_diag(c, file_id, d.span, diag.DIAG_T_INVALID_OPERATOR, "for_in_destructuring", "identifier", "destructuring pattern")
				case ^ast.Binding_Ident:
					if b != nil && l.kind == .Var && d.type_annotation == nil && d.init == nil {
						sym_id := _node_symbol(c, file_id, d.id)
						if sym_id == binder.SYMBOL_ID_NONE {
							sym_id = _node_symbol(c, file_id, b.id)
						}
						if sym_id != binder.SYMBOL_ID_NONE {
							canon := binder.get_canonical_symbol(c.pb, sym_id)
							if int(canon) < len(c.symbol_types) && c.symbol_types[canon] == ct.TYPE_NONE {
								if ir, is_ir := ast.expr_without_parens(s.right).(^ast.Ident_Ref); is_ir && ir != nil && ir.name == b.name {
									self_var_sym = canon
									c.symbol_types[canon] = ct.TYPE_ANY
								}
							}
						}
					}
				}
			}
		}
	case ast.Assign_Target:
		#partial switch t in l {
		case ^ast.Object_Assign_Target:
			if t != nil {
				emit_diag(c, file_id, t.span, diag.DIAG_T_INVALID_OPERATOR, "for_in_destructuring", "identifier", "destructuring pattern")
			}
		case ^ast.Array_Assign_Target:
			if t != nil {
				emit_diag(c, file_id, t.span, diag.DIAG_T_INVALID_OPERATOR, "for_in_destructuring", "identifier", "destructuring pattern")
			}
		}
	}

	rt := check_expr(c, file_id, s.right)
	if self_var_sym != binder.SYMBOL_ID_NONE && int(self_var_sym) < len(c.symbol_types) {
		c.symbol_types[self_var_sym] = ct.TYPE_NONE
	}
	rf := ct.store_flags(&c.store, rt)
	if (rf & (ct.Type_Flags{.Any, .Error_Flag, .Object, .Non_Primitive, .Union, .Intersection, .Type_Parameter, .Substitution})) == {} {
		emit_diag(c, file_id, ast.expr_span(s.right), diag.DIAG_T_INVALID_OPERATOR, "for_in_rhs_not_object", "object", type_string(c, rt))
	}

	key_t := _get_for_in_key_type(c, rt)
	switch l in s.left {
	case ^ast.Variable_Declaration:
		if l != nil {
			for &d in l.declarations {
				if bi, is_bi := d.binding.(^ast.Binding_Ident); is_bi && bi != nil {
					sym_id := _node_symbol(c, file_id, d.id)
					if sym_id == binder.SYMBOL_ID_NONE {
						sym_id = _node_symbol(c, file_id, bi.id)
					}
					t := ct.get_regular_type(&c.store, key_t) if l.kind == .Const else widen_fresh_type(c, key_t)
					if sym_id != binder.SYMBOL_ID_NONE {
						canon := binder.get_canonical_symbol(c.pb, sym_id)
						t = _record_and_check_var_redecl(c, file_id, l.kind == .Var, canon, d.id, bi.span, t, true)
					}
					_cache_node_type(c, file_id, bi.id, t)
					_cache_node_type(c, file_id, d.id, t)
				} else {
					_bind_pattern_types(c, file_id, d.binding, key_t, l.kind == .Const, true, l.kind == .Var)
				}
			}
		}
	case ast.Assign_Target:
		_ = _check_assign_target_stmt(c, file_id, l, key_t)
	}
	check_stmt(c, file_id, s.body)
}

@(private = "file")
_check_for_of_stmt :: proc(c: ^Checker, file_id: binder.File_Id, s: ^ast.For_Of_Stmt) {
	if s == nil {
		return
	}
	if l, is_vd := s.left.(^ast.Variable_Declaration); is_vd && l != nil && l.kind != .Var {
		_check_for_loop_tdz_and_shadowing(c, file_id, l, s.right, s.body)
	}
	elem_t := get_for_of_element_type(c, file_id, s)
	switch l in s.left {
	case ^ast.Variable_Declaration:
		if l != nil {
			for &d in l.declarations {
				if d.type_annotation != nil {
					// TS2483: The left-hand side of a 'for...of' statement cannot use a type annotation.
					emit_diag(c, file_id, d.span, diag.DIAG_T_INVALID_OPERATOR, "for_of_type_annotation", "unannotated variable", "type annotation")
				}
				if bi, is_bi := d.binding.(^ast.Binding_Ident); is_bi && bi != nil {
					sym_id := _node_symbol(c, file_id, d.id)
					if sym_id == binder.SYMBOL_ID_NONE {
						sym_id = _node_symbol(c, file_id, bi.id)
					}
					t := ct.get_regular_type(&c.store, elem_t) if l.kind == .Const else widen_fresh_type(c, elem_t)
					if !c.opts.strict_null_checks && (t == ct.TYPE_UNDEFINED || t == ct.TYPE_NULL) {
						t = ct.TYPE_ANY
					}
					if sym_id != binder.SYMBOL_ID_NONE {
						canon := binder.get_canonical_symbol(c.pb, sym_id)
						t = _record_and_check_var_redecl(c, file_id, l.kind == .Var, canon, d.id, bi.span, t, true)
					}
					_cache_node_type(c, file_id, bi.id, t)
					_cache_node_type(c, file_id, d.id, t)
				} else {
					_bind_pattern_types(c, file_id, d.binding, elem_t, l.kind == .Const, true, l.kind == .Var)
				}
			}
		}
	case ast.Assign_Target:
		_ = _check_assign_target_stmt(c, file_id, l, elem_t)
	}
	check_stmt(c, file_id, s.body)
}

@(private = "file", require_results)
_check_assign_target_stmt :: proc(c: ^Checker, file_id: binder.File_Id, target: ast.Assign_Target, val_t: ct.Type_Id) -> ct.Type_Id {
	#partial switch t in target {
	case ^ast.Ident_Ref:
		if t != nil {
			lhs_t := _check_ident_ref(c, file_id, t, false)
			_ = check_type_assignable_to(c, val_t, lhs_t, file_id, t.span)
			return lhs_t
		}
	case ^ast.Static_Member_Expr:
		if t != nil {
			lhs_t := check_expr(c, file_id, t)
			_ = check_type_assignable_to(c, val_t, lhs_t, file_id, t.span)
			return lhs_t
		}
	case ^ast.Computed_Member_Expr:
		if t != nil {
			lhs_t := check_expr(c, file_id, t)
			_ = check_type_assignable_to(c, val_t, lhs_t, file_id, t.span)
			return lhs_t
		}
	case ^ast.Private_Field_Expr:
		if t != nil {
			lhs_t := check_expr(c, file_id, t)
			_ = check_type_assignable_to(c, val_t, lhs_t, file_id, t.span)
			return lhs_t
		}
	case ^ast.Array_Assign_Target:
		if t != nil {
			if c.opts.strict_null_checks && ct.is_nullable_type(&c.store, val_t) {
				emit_diag(c, file_id, t.span, diag.DIAG_T_POSSIBLY_NULLISH, "destructure_nullish", "iterable", type_string(c, val_t))
			}
			eff_src, _ := ct.get_non_nullable_type(&c.store, val_t)
			if eff_src == ct.TYPE_NEVER && (val_t == ct.TYPE_UNDEFINED || val_t == ct.TYPE_NULL) {
				eff_src = val_t
			}
			iter_elem, is_iter := get_iterable_element_type(c, eff_src)
			if !is_iter && eff_src != ct.TYPE_ANY && eff_src != ct.TYPE_ERROR {
				emit_diag(c, file_id, t.span, diag.DIAG_T_NOT_ITERABLE, "destructure_not_iterable", "Iterable", type_string(c, eff_src))
				iter_elem = ct.TYPE_ERROR
			}
			tup_src := _unwrap_destructure_tuple_source(c, eff_src)
			is_tup := ct.store_kind(&c.store, tup_src) == .Tuple
			is_union_with_tuple := _type_is_union_with_tuple(c, tup_src)
			for raw_el, idx in t.elements {
				el_t := iter_elem
				if is_tup {
					if cur_tup := ct.store_tuple(&c.store, tup_src); cur_tup != nil {
						if te, _, ok := _tuple_elem_type_at_index(c, cur_tup, idx); ok {
							el_t = te
						} else {
							emit_diag(c, file_id, t.span, diag.DIAG_T_INVALID_INDEX, "tuple_destructure_oob", type_string(c, eff_src), "")
							el_t = ct.TYPE_UNDEFINED
						}
					}
				} else if is_union_with_tuple {
					union_el, all_oob := _union_tuple_elem_type_at_index(c, tup_src, idx)
					if all_oob {
						emit_diag(c, file_id, t.span, diag.DIAG_T_INVALID_INDEX, "tuple_destructure_oob", type_string(c, eff_src), "")
						el_t = ct.TYPE_UNDEFINED
					} else {
						el_t = union_el
					}
				} else {
					el_t = _include_undefined_for_unchecked_index(c, iter_elem)
				}
				switch el in raw_el {
				case ^ast.Elision:
					continue
				case ^ast.Assign_Target_With_Default:
					if el != nil {
						def_t := check_expr(c, file_id, el.init)
						nu_el := _strip_undefined_for_default(c, el_t)
						eff_el := def_t if (el_t == ct.TYPE_UNDEFINED || nu_el == ct.TYPE_NEVER) else nu_el
						if el_t != ct.TYPE_UNDEFINED && nu_el != ct.TYPE_NEVER && !is_type_assignable_to(c, def_t, nu_el) {
							eff_el, _ = ct.make_union2(&c.store, nu_el, widen_fresh_type(c, def_t))
						}
						_ = _check_assign_target_stmt(c, file_id, el.binding, eff_el)
					}
				case ast.Assign_Target:
					_ = _check_assign_target_stmt(c, file_id, el, el_t)
				}
			}
			if t.rest != nil {
				rest_t := _build_tuple_or_array_rest_type(c, eff_src, iter_elem, len(t.elements))
				_ = _check_assign_target_stmt(c, file_id, t.rest.target, rest_t)
			}
			return val_t
		}
	case ^ast.Object_Assign_Target:
		if t != nil {
			if c.opts.strict_null_checks && ct.is_nullable_type(&c.store, val_t) {
				emit_diag(c, file_id, t.span, diag.DIAG_T_POSSIBLY_NULLISH, "destructure_nullish", "non-nullish object", type_string(c, val_t))
			}
			eff_src, _ := ct.get_non_nullable_type(&c.store, val_t)
			if eff_src == ct.TYPE_NEVER && (val_t == ct.TYPE_UNDEFINED || val_t == ct.TYPE_NULL) {
				eff_src = val_t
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
					prop_t := _lookup_object_destr_prop(c, file_id, eff_src, key_atom, p.span, p.init != nil)
					if p.init != nil {
						def_t := check_expr(c, file_id, p.init)
						nu_pt := _strip_undefined_for_default(c, prop_t)
						if prop_t == ct.TYPE_UNDEFINED || nu_pt == ct.TYPE_NEVER {
							prop_t = def_t
						} else if !is_type_assignable_to(c, def_t, nu_pt) {
							prop_t, _ = ct.make_union2(&c.store, nu_pt, widen_fresh_type(c, def_t))
						} else {
							prop_t = nu_pt
						}
					}
					_ = _check_assign_target_stmt(c, file_id, p.binding, prop_t)
				case ^ast.Assign_Target_Property_Property:
					if p == nil {
						continue
					}
					key_atom, key_ok := _property_key_atom(c, file_id, p.name, p.computed)
					prop_t := ct.TYPE_ANY
					_, has_def := p.binding.(^ast.Assign_Target_With_Default)
					if key_ok {
						_, _ = append(&omitted_keys, key_atom)
						prop_t = _lookup_object_destr_prop(c, file_id, eff_src, key_atom, p.span, has_def)
					} else if p.computed {
						if key_expr, is_kexpr := ast.property_key_as_expr(p.name); is_kexpr && key_expr != nil {
							kt := _get_cached_node_type(c, file_id, ast.expr_id(key_expr))
							if kt == ct.TYPE_NONE {
								kt = check_expr(c, file_id, key_expr)
							}
							if idx_v, has_idx := get_index_value_of_type(c, eff_src, kt); has_idx {
								prop_t = _include_undefined_for_unchecked_index(c, idx_v)
							}
						}
					}
					switch b in p.binding {
					case ^ast.Assign_Target_With_Default:
						if b != nil {
							def_t := check_expr(c, file_id, b.init)
							nu_pt := _strip_undefined_for_default(c, prop_t)
							eff_pt := def_t if (prop_t == ct.TYPE_UNDEFINED || nu_pt == ct.TYPE_NEVER) else nu_pt
							if prop_t != ct.TYPE_UNDEFINED && nu_pt != ct.TYPE_NEVER && !is_type_assignable_to(c, def_t, nu_pt) {
								eff_pt, _ = ct.make_union2(&c.store, nu_pt, widen_fresh_type(c, def_t))
							}
							_ = _check_assign_target_stmt(c, file_id, b.binding, eff_pt)
						}
					case ast.Assign_Target:
						_ = _check_assign_target_stmt(c, file_id, b, prop_t)
					}
				}
			}
			if t.rest != nil {
				rest_t := _build_object_rest_type(c, eff_src, omitted_keys[:])
				_ = _check_assign_target_stmt(c, file_id, t.rest.target, rest_t)
			}
			return val_t
		}
	}
	return ct.TYPE_ANY
}

@(private = "file", require_results)
_make_awaited_for_of_elem_type :: proc(c: ^Checker, file_id: binder.File_Id, span: sp.Span, el: ct.Type_Id) -> ct.Type_Id {
	if el == ct.TYPE_NONE || el == ct.TYPE_ANY || el == ct.TYPE_ERROR {
		return el
	}
	if _is_instantiable_type(c, el) {
		if awaited_sym_id := _lookup_global_symbol(c, "Awaited"); awaited_sym_id != binder.SYMBOL_ID_NONE {
			if sym := binder.get_symbol(c.pb, awaited_sym_id); sym != nil && (.Type_Alias in sym.flags) {
				if decl_node, decl_file := _find_type_alias_decl(c, sym); decl_node != nil &&
					decl_node.type_parameters != nil && len(decl_node.type_parameters.params) == 1 {
					tp_stack: [4]ct.Type_Id = ---
					tparams, tp_heap := _resolve_type_param_list_buf(c, decl_file, decl_node.type_parameters, tp_stack[:])
					defer if tp_heap {
						delete(tparams, c.heap_alloc)
					}
					if len(tparams) == 1 {
						args := [1]ct.Type_Id{el}
						res := _instantiate_type_alias_body(c, sym.id, tparams, args[:], file_id, span)
						if res != ct.TYPE_NONE && res != ct.TYPE_ERROR {
							return res
						}
					}
				}
			}
		}
	}
	return unwrap_awaited_type(c, el)
}

@(private = "package", require_results)
get_for_of_element_type :: proc(c: ^Checker, file_id: binder.File_Id, s: ^ast.For_Of_Stmt) -> ct.Type_Id {
	_, is_arr_rhs := ast.expr_without_parens(s.right).(^ast.Array_Expr)
	if is_arr_rhs {
		c.in_array_literal_depth += 1
	}
	rt := check_expr(c, file_id, s.right)
	if is_arr_rhs {
		c.in_array_literal_depth -= 1
	}
	if rt == ct.TYPE_ANY || rt == ct.TYPE_ERROR {
		return rt
	}
	if el, ok := get_iterable_element_type(c, rt); ok {
		return _make_awaited_for_of_elem_type(c, file_id, ast.expr_span(s.right), el) if s.await else el
	}
	if s.await {
		if el, ok := _get_structural_iterator_element_type(c, rt, true); ok {
			return _make_awaited_for_of_elem_type(c, file_id, ast.expr_span(s.right), el)
		}
	}
	emit_diag(c, file_id, ast.expr_span(s.right), diag.DIAG_T_NOT_ITERABLE, "not_iterable", "Iterable", type_string(c, rt))
	return ct.TYPE_ERROR
}

// Extract iterated element type from Array<T>, ReadonlyArray<T>, Tuple, string, Iterable<T>, AsyncIterable<T>, Set<T>, Map<K, V>, etc.
@(require_results)
get_iterable_element_type :: proc(c: ^Checker, type_id: ct.Type_Id) -> (ct.Type_Id, bool) {
	if type_id == ct.TYPE_ANY || type_id == ct.TYPE_ERROR {
		return type_id, true
	}
	if elem, _, is_arr := get_array_element_type(c, type_id); is_arr {
		return elem, true
	}
	h := ct.store_header(&c.store, type_id)
	if h == nil {
		return ct.TYPE_NONE, false
	}
	if h.kind == .Type_Parameter || h.kind == .Substitution || h.kind == .Indexed_Access ||
		h.kind == .Conditional || h.kind == .Mapped {
		if h.kind == .Mapped {
			resolved := resolve_mapped_type(c, type_id)
			if resolved != type_id {
				return get_iterable_element_type(c, resolved)
			}
		}
		if base := get_base_constraint_type(c, type_id); base != ct.TYPE_NONE && base != type_id {
			if h.kind == .Type_Parameter && _is_array_or_tuple_constrained_type(c, base) {
				// Preserve `T[number]` for generic array/tuple-constrained type parameters
				// (`for (const x of options)` where `T extends [ZodTypeAny, ...ZodTypeAny[]]`).
				return get_indexed_access_type(c, type_id, ct.TYPE_NUMBER), true
			}
			return get_iterable_element_type(c, base)
		}
		if h.kind == .Conditional {
			if app := _get_conditional_apparent_constraint(c, type_id); app != ct.TYPE_NONE && app != type_id {
				if el, ok := get_iterable_element_type(c, app); ok {
					return el, true
				}
			}
			if c.eval_depth < MAX_EVAL_DEPTH {
				c.eval_depth += 1
				defer c.eval_depth -= 1
				tt := get_conditional_true_type(c, type_id)
				ft := get_conditional_false_type(c, type_id)
				parts: [2]ct.Type_Id
				n := 0
				ok_all := true
				branches := [2]ct.Type_Id{tt, ft}
				for br in branches {
					if br == ct.TYPE_NONE || br == ct.TYPE_NEVER || br == ct.TYPE_SILENT_NEVER {
						continue
					}
					if el, ok := get_iterable_element_type(c, br); ok {
						parts[n] = el
						n += 1
					} else {
						ok_all = false
						break
					}
				}
				if ok_all && n > 0 {
					res, _ := ct.make_union(&c.store, parts[:n])
					return res, true
				}
			}
		}
		return ct.TYPE_NONE, false
	}
	if h.kind == .Tuple {
		return _tuple_element_union(c, type_id), true
	}
	if (h.flags & ct.TYPE_FLAGS_STRING_LIKE) != {} {
		return ct.TYPE_STRING, true
	}
	if h.kind == .Union {
		u := ct.store_union(&c.store, type_id)
		if u == nil || len(u.types) == 0 {
			return ct.TYPE_NONE, false
		}
		elems, _ := make([]ct.Type_Id, len(u.types), c.heap_alloc)
		defer delete(elems, c.heap_alloc)
		for m, i in u.types {
			el, ok := get_iterable_element_type(c, m)
			if !ok {
				return ct.TYPE_NONE, false
			}
			elems[i] = el
		}
		res, _ := ct.make_union(&c.store, elems)
		return res, true
	}
	if h.kind == .Intersection {
		inter := ct.store_intersection(&c.store, type_id)
		if inter == nil || len(inter.types) == 0 {
			return ct.TYPE_NONE, false
		}
		m_stack: [8]ct.Type_Id = ---
		m_snap, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
		defer if m_heap {
			delete(m_snap, c.heap_alloc)
		}
		e_stack: [8]ct.Type_Id = ---
		elems, e_heap := _stack_or_heap_alloc(ct.Type_Id, e_stack[:], len(m_snap), c.heap_alloc)
		defer if e_heap {
			delete(elems, c.heap_alloc)
		}
		n := 0
		for m in m_snap {
			if el, ok := get_iterable_element_type(c, m); ok && n < len(elems) {
				elems[n] = el
				n += 1
			}
		}
		if n > 0 {
			res, _ := ct.make_intersection(&c.store, elems[:n])
			return res, true
		}
		return ct.TYPE_NONE, false
	}
	if h.kind == .Object {
		_ensure_globals_cached(c)
		obj := ct.store_object(&c.store, type_id)
		targs := ct.object_type_args(&c.store, obj)
		if obj != nil && (.Reference in h.object_flags) && len(targs) >= 1 {
			if (c.global_iterable_sym != binder.SYMBOL_ID_NONE && h.symbol == c.global_iterable_sym) ||
				(c.global_async_iterable_sym != binder.SYMBOL_ID_NONE && h.symbol == c.global_async_iterable_sym) {
				return targs[0], true
			}
			// Common ES built-in iterables: Set<T>, Map<K, V>, Generator<T>, IterableIterator<T>.
			sym_name := atom_str(c, obj.name)
			if sym_name == "Set" || sym_name == "ReadonlySet" || sym_name == "IterableIterator" ||
				sym_name == "AsyncIterableIterator" || sym_name == "Generator" || sym_name == "AsyncGenerator" {
				return targs[0], true
			}
			if (sym_name == "Map" || sym_name == "ReadonlyMap") && len(targs) == 2 {
				pair := [2]ct.Type_Id{targs[0], targs[1]}
				tup, _ := ct.make_tuple_type(&c.store, pair[:])
				return tup, true
			}
		}
		// Check base types for `extends Iterable<T>`.
		ensure_object_members_resolved(c, type_id)
		obj = ct.store_object(&c.store, type_id)
		if obj != nil {
			if base_types := ct.object_base_types(&c.store, obj); len(base_types) > 0 {
				bases_stack: [8]ct.Type_Id = ---
				bases, bases_heap := _stack_or_heap_copy(base_types, bases_stack[:], c.heap_alloc)
				defer if bases_heap {
					delete(bases, c.heap_alloc)
				}
				for bt in bases {
					if el, ok := get_iterable_element_type(c, bt); ok {
						return el, true
					}
				}
			}
		}
		// Fall back to structural `[Symbol.iterator]().next().value` check.
		if el, ok := _get_structural_iterator_element_type(c, type_id, false); ok {
			return el, true
		}
	}
	return ct.TYPE_NONE, false
}

// =============================================================================
// Import / Export Verification (`DIAG_T_MODULE_NO_EXPORT`)
// =============================================================================

@(private = "file")
_check_import_declaration :: proc(c: ^Checker, file_id: binder.File_Id, imp: ^ast.Import_Declaration) {
	if imp == nil || imp.source == nil {
		return
	}
	if imp.with_clause != nil {
		_check_import_attributes_support(c, file_id, imp.with_clause)
	}
	spec := string(imp.source.value)
	target_file, has_edge := binder.program_binder_get_module_edge(c.pb, file_id, spec)
	if has_edge && imp.import_kind != .Type && !_is_declaration_file(c, file_id) {
		_check_node_cjs_importing_esm(c, file_id, imp.span, target_file)
	}
	if len(imp.specifiers) == 0 {
		return
	}
	if has_edge {
		if tf := binder.get_file(c.pb, target_file); tf != nil && tf.module_symbol == binder.SYMBOL_ID_NONE && tf.export_assignment == binder.SYMBOL_ID_NONE {
			has_edge = false
		}
	}
	amb_mod := binder.get_ambient_module(c.pb, spec) if !has_edge else binder.SYMBOL_ID_NONE
	if !has_edge && amb_mod == binder.SYMBOL_ID_NONE && c.prog != nil {
		if _, matched_sym, ok := program.program_match_ambient_module(c.prog, spec); ok {
			amb_mod = matched_sym
		}
	}
	if !has_edge && amb_mod == binder.SYMBOL_ID_NONE {
		// Unresolved module diagnostic was already emitted by `program`.
		return
	}

	check_verbatim := c.opts.verbatim_module_syntax && imp.import_kind != .Type && !_is_declaration_file(c, file_id)
	for sp_item in imp.specifiers {
		switch s in sp_item {
		case ^ast.Import_Specifier:
			if s == nil {
				continue
			}
			exp_name := _module_export_name_str(s.imported)
			exp_sym := _verify_module_has_export(c, file_id, s.span, target_file, has_edge, amb_mod, spec, exp_name)
			if check_verbatim && s.import_kind != .Type && _is_type_only_export_symbol(c, exp_sym) {
				emit_diag(c, file_id, s.span, diag.DIAG_T_VERBATIM_TYPE_IMPORT, "verbatim_type_import", "import type", exp_name)
			}

		case ^ast.Import_Default_Specifier:
			if s == nil {
				continue
			}
			if c.opts.allow_synthetic_default_imports || c.opts.es_module_interop {
				if has_edge {
					tf := binder.get_file(c.pb, target_file)
					// Allow synthetic default import for `export =`, `.d.ts`, or CJS targets
					// (matching `tsgo` under `allowSyntheticDefaultImports` / `esModuleInterop` / `moduleResolution: "bundler"`).
					if tf != nil && (tf.export_assignment != binder.SYMBOL_ID_NONE ||
						_is_declaration_file(c, target_file) ||
						_is_cjs_module_file(c, target_file)) {
						continue
					}
				} else if amb_mod != binder.SYMBOL_ID_NONE {
					continue
				}
			}
			exp_sym := _verify_module_has_export(c, file_id, s.span, target_file, has_edge, amb_mod, spec, "default")
			if check_verbatim && _is_type_only_export_symbol(c, exp_sym) {
				local_name := s.local.name if s.local != nil else "default"
				emit_diag(c, file_id, s.span, diag.DIAG_T_VERBATIM_TYPE_IMPORT, "verbatim_type_import", "import type", local_name)
			}

		case ^ast.Import_Namespace_Specifier:
			continue
		}
	}
}

@(private = "file")
_check_export_named_declaration :: proc(c: ^Checker, file_id: binder.File_Id, exp: ^ast.Export_Named_Declaration) {
	if exp == nil {
		return
	}
	check_isolated := (c.opts.isolated_modules || c.opts.verbatim_module_syntax) &&
		exp.export_kind != .Type && !_is_declaration_file(c, file_id)
	for sp_item in exp.specifiers {
		if sp_item == nil {
			continue
		}
		local_name := _module_export_name_str(sp_item.local)
		// TS2661: Cannot export a built-in primitive keyword (`export { string }`, `export type { number }`).
		if _is_builtin_type_keyword_name(local_name) {
			emit_diag(c, file_id, sp_item.span, diag.DIAG_T_INVALID_IMPORT_EXPORT, "export_non_local_declaration", "local declaration", local_name)
			continue
		}
		if atom, ok := lookup_pb_atom(c, local_name); ok {
			sym := binder.resolve_name(c.pb, file_id, sp_item.id, atom, binder.SYMBOL_ALL_MASK)
			if sym != binder.SYMBOL_ID_NONE {
				canon_sym := binder.get_canonical_symbol(c.pb, sym)
				if !_symbol_has_decl_in_file(c, canon_sym, file_id) {
					emit_diag(c, file_id, sp_item.span, diag.DIAG_T_INVALID_IMPORT_EXPORT, "export_non_local_declaration", "local declaration", local_name)
					continue
				}
				if local_name == "Object" && exp.export_kind != .Type && sp_item.export_kind != .Type &&
					!_is_declaration_file(c, file_id) && _is_cjs_module_file(c, file_id) {
					if sym_obj := binder.get_symbol(c.pb, canon_sym); sym_obj != nil && (.Class in sym_obj.flags) {
						emit_diag(c, file_id, sp_item.span, diag.DIAG_T_INVALID_IMPORT_EXPORT, "exported_class_named_object_cjs", "non-Object class name", "Object")
					}
				}
				if check_isolated && sp_item.export_kind != .Type && _is_type_only_export_symbol(c, sym) {
					emit_diag(c, file_id, sp_item.span, diag.DIAG_T_VERBATIM_TYPE_IMPORT, "isolated_modules", "export type", local_name)
				}
				continue
			}
		}
		emit_diag(c, file_id, sp_item.span, diag.DIAG_T_CANNOT_FIND_NAME, "cannot_find_export_target", "declared symbol", local_name)
	}
}

@(private = "file")
_check_export_from_declaration :: proc(c: ^Checker, file_id: binder.File_Id, exp: ^ast.Export_From_Declaration) {
	if exp == nil || exp.source == nil {
		return
	}
	if exp.with_clause != nil {
		_check_import_attributes_support(c, file_id, exp.with_clause)
	}
	spec := string(exp.source.value)
	target_file, has_edge := binder.program_binder_get_module_edge(c.pb, file_id, spec)
	if has_edge {
		if tf := binder.get_file(c.pb, target_file); tf != nil && tf.module_symbol == binder.SYMBOL_ID_NONE && tf.export_assignment == binder.SYMBOL_ID_NONE {
			has_edge = false
		}
	}
	amb_mod := binder.get_ambient_module(c.pb, spec) if !has_edge else binder.SYMBOL_ID_NONE
	if !has_edge && amb_mod == binder.SYMBOL_ID_NONE && c.prog != nil {
		if _, matched_sym, ok := program.program_match_ambient_module(c.prog, spec); ok {
			amb_mod = matched_sym
		}
	}
	if !has_edge && amb_mod == binder.SYMBOL_ID_NONE {
		return
	}
	check_isolated := (c.opts.isolated_modules || c.opts.verbatim_module_syntax) &&
		exp.export_kind != .Type && !_is_declaration_file(c, file_id)
	for sp_item in exp.specifiers {
		if sp_item == nil {
			continue
		}
		exp_name := _module_export_name_str(sp_item.local)
		exp_sym := _verify_module_has_export(c, file_id, sp_item.span, target_file, has_edge, amb_mod, spec, exp_name)
		if check_isolated && sp_item.export_kind != .Type && _is_type_only_export_symbol(c, exp_sym) {
			emit_diag(c, file_id, sp_item.span, diag.DIAG_T_VERBATIM_TYPE_IMPORT, "isolated_modules", "export type", exp_name)
		}
	}
}

@(private = "file", require_results)
_is_type_only_export_symbol :: proc(c: ^Checker, sym_id_in: binder.Symbol_Id) -> bool {
	if sym_id_in == binder.SYMBOL_ID_NONE {
		return false
	}
	sym_id := binder.get_canonical_symbol(c.pb, sym_id_in)
	orig := binder.get_symbol(c.pb, sym_id)
	if orig == nil {
		return false
	}
	if binder.symbol_is_type_only_alias(orig) {
		return true
	}
	target_id := sym_id
	if .Alias in orig.flags && binder.symbol_alias_kind(c.pb, orig) != .None {
		if resolved, ok := _resolve_alias(c, sym_id); ok {
			target_id = binder.get_canonical_symbol(c.pb, resolved)
		} else {
			return false
		}
	}
	target := binder.get_symbol(c.pb, target_id)
	if target == nil {
		return false
	}
	if binder.symbol_is_type_only_alias(target) {
		return true
	}
	return (target.flags & binder.SYMBOL_VALUE_MASK) == {} &&
		(target.flags & binder.SYMBOL_TYPE_MASK) != {}
}

@(private = "file")
_verify_module_has_export :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	span: sp.Span,
	target_file: binder.File_Id,
	has_edge: bool,
	amb_mod: binder.Symbol_Id,
	spec: string,
	export_name: string,
) -> binder.Symbol_Id {
	atom, has_atom := lookup_pb_atom(c, export_name)
	if has_edge {
		tf := binder.get_file(c.pb, target_file)
		if tf == nil || !tf.is_external_module {
			return binder.SYMBOL_ID_NONE
		}
		if has_atom {
			sym, amb := binder.resolve_module_export(c.pb, target_file, atom, emit_diag = false)
			if amb {
				emit_diag(c, file_id, span, diag.DIAG_T_AMBIGUOUS_EXPORT_STAR, "ambiguous_export_star", found = export_name)
				return binder.SYMBOL_ID_NONE
			}
			if sym != binder.SYMBOL_ID_NONE {
				return sym
			}
		}
		// Under Node16/NodeNext, importing `default` from a CJS-format target file always succeeds (synthetic default).
		if export_name == "default" && (c.opts.module == .Node16 || c.opts.module == .NodeNext) && !_file_is_esm_format(c, target_file) {
			return binder.SYMBOL_ID_NONE
		}
		if export_name != "default" {
			prop_atom := atom if has_atom else intern_str(c, export_name)
			if _, eq_ok := _resolve_module_export_equals_property(c, target_file, binder.SYMBOL_ID_NONE, prop_atom); eq_ok {
				return binder.SYMBOL_ID_NONE
			}
		}
		emit_diag(c, file_id, span, diag.DIAG_T_MODULE_NO_EXPORT, "module_no_export", spec, export_name)
		return binder.SYMBOL_ID_NONE
	}
	if amb_mod != binder.SYMBOL_ID_NONE {
		canon_mod := binder.get_canonical_symbol(c.pb, amb_mod)
		mod := binder.get_symbol(c.pb, canon_mod)
		if mod != nil {
			if mod.exports != binder.SYMBOL_TABLE_ID_NONE && has_atom {
				if sym, found := binder.symbol_table_pool_get(&c.pb.tables, mod.exports, atom); found {
					return sym
				}
			}
			if export_name != "default" {
				prop_atom := atom if has_atom else intern_str(c, export_name)
				if _, eq_ok := _resolve_module_export_equals_property(c, binder.FILE_ID_NONE, canon_mod, prop_atom); eq_ok {
					return binder.SYMBOL_ID_NONE
				}
			}
			// Shorthand ambient module (`declare module "jquery";` with body == nil):
			// allows importing any named or default export without `module_no_export`.
			if _is_shorthand_ambient_module(c, mod) {
				return binder.SYMBOL_ID_NONE
			}
		}
		emit_diag(c, file_id, span, diag.DIAG_T_MODULE_NO_EXPORT, "module_no_export", spec, export_name)
	}
	return binder.SYMBOL_ID_NONE
}

@(private = "file", require_results)
_module_export_name_str :: proc "contextless" (n: ast.Module_Export_Name) -> string {
	switch v in n {
	case ^ast.Ident_Name:
		return v.name if v != nil else ""
	case ^ast.Ident_Ref:
		return v.name if v != nil else ""
	case ^ast.String_Literal:
		return string(v.value) if v != nil else ""
	}
	return ""
}

// TS2850 / TS2851: Verify `using` / `await using` resource implements `[Symbol.dispose]` / `[Symbol.asyncDispose]`.
@(private = "file")
_check_using_disposable :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	span: sp.Span,
	val_t: ct.Type_Id,
	is_async: bool,
) {
	if val_t == ct.TYPE_NONE || val_t == ct.TYPE_ANY || val_t == ct.TYPE_NEVER || val_t == ct.TYPE_ERROR {
		return
	}
	if val_t == ct.TYPE_NULL || val_t == ct.TYPE_UNDEFINED {
		return
	}

	parts: [4]ct.Type_Id
	n := 0
	if disp_atom, ok := lookup_pb_atom(c, "Disposable"); ok {
		if sym_id, found := binder.symbol_table_pool_get(&c.pb.tables, c.pb.globals, disp_atom); found {
			if disp_t := get_declared_type_of_symbol(c, sym_id); disp_t != ct.TYPE_NONE && disp_t != ct.TYPE_ERROR {
				parts[n] = disp_t
				n += 1
			}
		}
	}
	if is_async {
		if async_atom, ok := lookup_pb_atom(c, "AsyncDisposable"); ok {
			if sym_id, found := binder.symbol_table_pool_get(&c.pb.tables, c.pb.globals, async_atom); found {
				if async_t := get_declared_type_of_symbol(c, sym_id); async_t != ct.TYPE_NONE && async_t != ct.TYPE_ERROR {
					parts[n] = async_t
					n += 1
				}
			}
		}
	}
	if n == 0 {
		return
	}
	parts[n] = ct.TYPE_NULL
	n += 1
	parts[n] = ct.TYPE_UNDEFINED
	n += 1
	target_t, _ := ct.make_union(&c.store, parts[:n])
	_ = check_type_assignable_to(c, val_t, target_t, file_id, span)
}

// TS6133: Enforce `noUnusedLocals` and `noUnusedParameters` in a single O(N) pass over `f.nodes`.
// Never called when both options are false (zero default-path overhead).
@(private = "file")
_check_file_unused_bindings :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	f: ^binder.File_Bind_Result,
) {
	if c.diags == nil || _should_suppress_diags_for_file(c, file_id) || f.is_declaration_file {
		return
	}
	used_syms, err := make(map[binder.Symbol_Id]struct{}, 64, c.heap_alloc)
	if err != nil {
		return
	}
	defer delete(used_syms)

	mark_name_used :: proc(
		c: ^Checker,
		file_id: binder.File_Id,
		node_id: syntax.Node_Id,
		name: string,
		used_syms: ^map[binder.Symbol_Id]struct{},
	) {
		if len(name) == 0 {
			return
		}
		if atom, ok := lookup_pb_atom(c, name); ok {
			if sym_id := binder.resolve_name(c.pb, file_id, node_id, atom, binder.SYMBOL_ALL_MASK); sym_id != binder.SYMBOL_ID_NONE {
				used_syms^[binder.get_canonical_symbol(c.pb, sym_id)] = {}
			}
		}
	}

	// Pass 1: collect every canonical symbol referenced anywhere in the file.
	for node in f.nodes {
		#partial switch n in node {
		case ^ast.Ident_Ref:
			if n != nil {
				mark_name_used(c, file_id, n.id, n.name, &used_syms)
			}
		case ^ast.Ts_Type_Reference:
			if n != nil && n.qualified == nil {
				ref_id := n.ident.id if n.ident.id != syntax.NODE_ID_NONE else n.id
				mark_name_used(c, file_id, ref_id, n.ident.name, &used_syms)
			}
		case ^ast.Export_Named_Declaration:
			if n != nil {
				for sp_item in n.specifiers {
					if sp_item != nil {
						mark_name_used(c, file_id, sp_item.id, _module_export_name_str(sp_item.local), &used_syms)
					}
				}
			}
		}
	}

	check_pattern_unused :: proc(
		c: ^Checker,
		file_id: binder.File_Id,
		pat: ast.Binding_Pattern,
		used_syms: ^map[binder.Symbol_Id]struct{},
		tag: string,
		owner_node: syntax.Node_Id = syntax.NODE_ID_NONE,
	) {
		if pat == nil {
			return
		}
		switch p in pat {
		case ^ast.Invalid_Binding:
			return
		case ^ast.Binding_Ident:
			if p == nil || len(p.name) == 0 || p.name[0] == '_' {
				return
			}
			sym_id := _node_symbol(c, file_id, p.id)
			if sym_id == binder.SYMBOL_ID_NONE && owner_node != syntax.NODE_ID_NONE {
				sym_id = _node_symbol(c, file_id, owner_node)
			}
			if sym_id == binder.SYMBOL_ID_NONE {
				return
			}
			canon := binder.get_canonical_symbol(c.pb, sym_id)
			if sym := binder.get_symbol(c.pb, canon); sym != nil && (.Ambient in sym.flags) {
				return
			}
			if _, is_used := used_syms^[canon]; !is_used {
				emit_diag(c, file_id, p.span, diag.DIAG_T_UNUSED_BINDING, tag, "used binding", p.name)
			}
		case ^ast.Assignment_Pattern:
			if p != nil {
				check_pattern_unused(c, file_id, p.left, used_syms, tag, owner_node)
			}
		case ^ast.Object_Pattern:
			if p == nil {
				return
			}
			// Object rest destructuring (`const { omitted, ...rest } = obj`) intentionally ignores omitted keys.
			if p.rest != nil {
				check_pattern_unused(c, file_id, p.rest.argument, used_syms, tag)
				return
			}
			for &prop in p.properties {
				check_pattern_unused(c, file_id, prop.value, used_syms, tag)
			}
		case ^ast.Array_Pattern:
			if p == nil {
				return
			}
			for raw_el in p.elements {
				if el_pat, ok := raw_el.(ast.Binding_Pattern); ok {
					check_pattern_unused(c, file_id, el_pat, used_syms, tag)
				}
			}
			if p.rest != nil {
				check_pattern_unused(c, file_id, p.rest.argument, used_syms, tag)
			}
		}
	}

	check_params_unused :: proc(
		c: ^Checker,
		file_id: binder.File_Id,
		params: ^ast.Formal_Parameters,
		used_syms: ^map[binder.Symbol_Id]struct{},
	) {
		if params == nil {
			return
		}
		for &p in params.items {
			// Constructor parameter properties (`public x`, `readonly x`, `override x`) are class fields.
			if p.accessibility != .None || (.Readonly in p.flags) || (.Override in p.flags) {
				continue
			}
			check_pattern_unused(c, file_id, p.pattern, used_syms, "unused_param", p.id)
		}
		if params.rest != nil && params.rest.rest != nil {
			check_pattern_unused(c, file_id, params.rest.rest.argument, used_syms, "unused_param", params.rest.id)
		}
	}

	// Pass 2: verify every local declaration and formal parameter against `used_syms`.
	for node in f.nodes {
		#partial switch n in node {
		case ^ast.Variable_Declaration:
			if !c.opts.no_unused_locals || n == nil || n.declare || n.kind == .Using || n.kind == .Await_Using {
				continue
			}
			if int(n.id) < len(f.parents) {
				par_id := f.parents[n.id]
				if par_id != syntax.NODE_ID_NONE && int(par_id) < len(f.nodes) {
					#partial switch _ in f.nodes[par_id] {
					case ^ast.Export_Declaration:
						continue
					case ^ast.Program:
						if !f.is_external_module {
							continue
						}
					}
				}
			}
			for &d in n.declarations {
				check_pattern_unused(c, file_id, d.binding, &used_syms, "unused_local", d.id)
			}

		case ^ast.Import_Declaration:
			if !c.opts.no_unused_locals || n == nil {
				continue
			}
			for sp_item in n.specifiers {
				local: ^ast.Binding_Ident
				spec_id: syntax.Node_Id
				switch s in sp_item {
				case ^ast.Import_Specifier:
					if s != nil {
						local = s.local
						spec_id = s.id
					}
				case ^ast.Import_Default_Specifier:
					if s != nil {
						local = s.local
						spec_id = s.id
					}
				case ^ast.Import_Namespace_Specifier:
					if s != nil {
						local = s.local
						spec_id = s.id
					}
				}
				if local != nil {
					check_pattern_unused(c, file_id, local, &used_syms, "unused_import", spec_id)
				}
			}

		case ^ast.Function_Node:
			if n == nil || n.body == nil || (.Declare in n.flags) {
				continue
			}
			if c.opts.no_unused_locals && n.kind == .Declaration && n.name != nil {
				is_exported := false
				is_global_script := false
				if int(n.id) < len(f.parents) {
					par_id := f.parents[n.id]
					if par_id != syntax.NODE_ID_NONE && int(par_id) < len(f.nodes) {
						#partial switch _ in f.nodes[par_id] {
						case ^ast.Export_Declaration, ^ast.Export_Default_Declaration:
							is_exported = true
						case ^ast.Program:
							if !f.is_external_module {
								is_global_script = true
							}
						}
					}
				}
				if !is_exported && !is_global_script {
					check_pattern_unused(c, file_id, n.name, &used_syms, "unused_local", n.id)
				}
			}
			if c.opts.no_unused_parameters {
				check_params_unused(c, file_id, n.params, &used_syms)
			}

		case ^ast.Arrow_Function_Expr:
			if c.opts.no_unused_parameters && n != nil {
				check_params_unused(c, file_id, n.params, &used_syms)
			}
		}
	}
}

// =============================================================================
// Subsequent `var` Declaration Type Identity (TS2403)
// =============================================================================

@(private = "file", require_results)
_record_and_check_var_redecl :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	is_var_decl: bool,
	canon_sym: binder.Symbol_Id,
	decl_node: syntax.Node_Id,
	span: sp.Span,
	decl_t: ct.Type_Id,
	has_explicit_type_or_init: bool,
) -> ct.Type_Id {
	if canon_sym == binder.SYMBOL_ID_NONE || int(canon_sym) >= len(c.symbol_types) {
		return decl_t
	}
	if !is_var_decl {
		c.symbol_types[canon_sym] = decl_t
		return decl_t
	}
	sym := binder.get_symbol(c.pb, canon_sym)
	if sym == nil || !binder.symbol_has_multiple_decls(sym) {
		c.symbol_types[canon_sym] = decl_t
		return decl_t
	}

	// Find any previously established type for this merged `var` symbol:
	// either already cached in `c.symbol_types[canon_sym]`, or from an earlier/lib declaration.
	prev_t := c.symbol_types[canon_sym]
	if prev_t == ct.TYPE_NONE {
		// Check if another declaration (e.g., lib global `declare var Symbol: SymbolConstructor`
		// or a prior declaration in another file) establishes the canonical type.
		it := binder.symbol_decl_iter(c.pb, sym)
		for ref in binder.symbol_decl_next(&it) {
			if ref.file == file_id && ref.node == decl_node {
				continue
			}
			// Prefer lib / declaration-file / earlier-file declarations as the canonical prior type.
			if ref.file != file_id {
				other_t := _resolve_other_var_decl_type(c, ref)
				if other_t != ct.TYPE_NONE && other_t != ct.TYPE_ERROR {
					prev_t = other_t
					c.symbol_types[canon_sym] = prev_t
					break
				}
			}
		}
	}

	if prev_t == ct.TYPE_NONE {
		c.symbol_types[canon_sym] = decl_t
		return decl_t
	}

	// Bare `var x;` with neither type annotation nor initializer inherits the prior type cleanly.
	if !has_explicit_type_or_init {
		return prev_t
	}

	if prev_t != ct.TYPE_ERROR && decl_t != ct.TYPE_ERROR && prev_t != decl_t {
		if !is_type_identical_to(c, decl_t, prev_t) {
			emit_assign_error(c, file_id, span, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, decl_t, prev_t, "subsequent_var_decl")
		}
	}
	return prev_t
}

@(private = "file", require_results)
_resolve_other_var_decl_type :: proc(c: ^Checker, ref: binder.Node_Ref) -> ct.Type_Id {
	f := binder.get_file(c.pb, ref.file)
	if f == nil || ref.node == syntax.NODE_ID_NONE || int(ref.node) >= len(f.nodes) {
		return ct.TYPE_NONE
	}
	#partial switch n in f.nodes[ref.node] {
	case ^ast.Variable_Declarator:
		if n != nil && n.type_annotation != nil {
			return get_type_from_type_annotation(c, ref.file, n.type_annotation)
		}
	}
	return ct.TYPE_NONE
}

// =============================================================================
// Destructuring Helpers (Numeric Indexer, Default Fallback, Tuple Hints)
// =============================================================================

@(private = "file", require_results)
_has_index_value_of_type :: proc(c: ^Checker, obj_t, key_t: ct.Type_Id, out: ^ct.Type_Id) -> bool {
	if v, ok := get_index_value_of_type(c, obj_t, key_t); ok {
		out^ = v
		return true
	}
	return false
}

@(private = "file", require_results)
_object_allows_default_missing_prop :: proc(c: ^Checker, t: ct.Type_Id) -> bool {
	if t == ct.TYPE_NONE || t == ct.TYPE_ERROR {
		return false
	}
	if t == ct.TYPE_EMPTY_OBJECT {
		return true
	}
	h := ct.store_header(&c.store, t)
	if h == nil {
		return false
	}
	if h.kind == .Object {
		if .Fresh_Literal in h.object_flags {
			return true
		}
		if .Anonymous in h.object_flags {
			ensure_object_members_resolved(c, t)
			if obj := ct.store_object(&c.store, t); obj != nil {
				if len(ct.object_props(&c.store, obj)) == 0 &&
					len(ct.object_call_sigs(&c.store, obj)) == 0 &&
					len(ct.object_construct_sigs(&c.store, obj)) == 0 &&
					len(ct.object_index_infos(&c.store, obj)) == 0 {
					return true
				}
			}
		}
		return false
	}
	if h.kind == .Union {
		if u := ct.store_union(&c.store, t); u != nil && len(u.types) > 0 {
			for m in u.types {
				if _object_allows_default_missing_prop(c, m) {
					return true
				}
			}
		}
	}
	return false
}

// Handle destructuring a property from a union like `{ a?: number } | {}` (e.g. `yadda ?? {}`):
// if every constituent either has `key_atom` or is an empty object literal `{}`, the property type
// is the union of found property types plus `undefined`.
@(private = "file", require_results)
_lookup_prop_in_union_with_empty_obj :: proc(c: ^Checker, t: ct.Type_Id, key_atom: str.Atom) -> (ct.Type_Id, bool) {
	if ct.store_kind(&c.store, t) != .Union {
		return ct.TYPE_NONE, false
	}
	u := ct.store_union(&c.store, t)
	if u == nil || len(u.types) == 0 {
		return ct.TYPE_NONE, false
	}
	snap_stack: [16]ct.Type_Id = ---
	snap, snap_heap := _stack_or_heap_copy(u.types, snap_stack[:], c.heap_alloc)
	defer if snap_heap {
		delete(snap, c.heap_alloc)
	}
	parts_stack: [16]ct.Type_Id = ---
	parts, parts_heap := _stack_or_heap_alloc(ct.Type_Id, parts_stack[:], len(snap) + 1, c.heap_alloc)
	defer if parts_heap {
		delete(parts, c.heap_alloc)
	}
	found_any := false
	has_empty := false
	n := 0
	for m in snap {
		if pi, found := get_property_of_type(c, m, key_atom); found {
			found_any = true
			if n < len(parts) {
				parts[n] = pi.type_id
				n += 1
			}
			if (.Optional in pi.flags) && c.opts.strict_null_checks {
				has_empty = true
			}
		} else if _object_allows_default_missing_prop(c, m) {
			has_empty = true
		} else {
			return ct.TYPE_NONE, false
		}
	}
	if !found_any {
		return ct.TYPE_NONE, false
	}
	if has_empty && c.opts.strict_null_checks && n < len(parts) {
		parts[n] = ct.TYPE_UNDEFINED
		n += 1
	}
	res, _ := ct.make_union(&c.store, parts[:n])
	return res, true
}

@(private = "file", require_results)
_lookup_object_destr_prop :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	eff_src: ct.Type_Id,
	key_atom: str.Atom,
	span: sp.Span,
	has_default: bool,
) -> ct.Type_Id {
	if eff_src == ct.TYPE_ANY || eff_src == ct.TYPE_ERROR {
		return eff_src
	}
	if pi, found := get_property_of_type(c, eff_src, key_atom); found {
		pt := pi.type_id
		if (.Optional in pi.flags) && c.opts.strict_null_checks {
			pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
		}
		return pt
	}
	num_v := ct.TYPE_NONE
	if _is_numeric_prop_name(atom_str(c, key_atom)) && _has_index_value_of_type(c, eff_src, ct.TYPE_NUMBER, &num_v) {
		return _include_undefined_for_unchecked_index(c, num_v)
	}
	if idx_v, has_idx := get_index_value_of_type(c, eff_src, ct.TYPE_STRING); has_idx {
		return _include_undefined_for_unchecked_index(c, idx_v)
	}
	if has_default && _object_allows_default_missing_prop(c, eff_src) {
		return ct.TYPE_UNDEFINED
	}
	if union_pt, ok_u := _lookup_prop_in_union_with_empty_obj(c, eff_src, key_atom); ok_u {
		return union_pt
	}
	emit_diag(c, file_id, span, diag.DIAG_T_PROPERTY_NOT_EXIST, "property_not_exist", type_string(c, eff_src), atom_str(c, key_atom))
	return ct.TYPE_ERROR
}

@(private = "file", require_results)
_pattern_has_array_pattern :: proc "contextless" (pat: ast.Binding_Pattern) -> bool {
	if pat == nil {
		return false
	}
	#partial switch p in pat {
	case ^ast.Array_Pattern:
		return p != nil && len(p.elements) > 0
	case ^ast.Assignment_Pattern:
		return p != nil && _pattern_has_array_pattern(p.left)
	case ^ast.Object_Pattern:
		if p == nil {
			return false
		}
		for &prop in p.properties {
			if _pattern_has_array_pattern(prop.value) {
				return true
			}
		}
	}
	return false
}

@(private = "file", require_results)
_synthesize_destructuring_tuple_hint :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	pat: ast.Binding_Pattern,
	depth: int = 0,
) -> ct.Type_Id {
	if pat == nil || depth >= 8 {
		return ct.TYPE_NONE
	}
	#partial switch p in pat {
	case ^ast.Assignment_Pattern:
		if p != nil {
			return _synthesize_destructuring_tuple_hint(c, file_id, p.left, depth + 1)
		}
	case ^ast.Array_Pattern:
		if p == nil || len(p.elements) == 0 {
			return ct.TYPE_NONE
		}
		total := len(p.elements) + (1 if p.rest != nil else 0)
		et_stack: [16]ct.Type_Id = ---
		ef_stack: [16]ct.Tuple_Elem_Flags = ---
		et_buf, et_heap := _stack_or_heap_alloc(ct.Type_Id, et_stack[:], total, c.heap_alloc)
		defer if et_heap {
			delete(et_buf, c.heap_alloc)
		}
		ef_buf, ef_heap := _stack_or_heap_alloc(ct.Tuple_Elem_Flags, ef_stack[:], total, c.heap_alloc)
		defer if ef_heap {
			delete(ef_buf, c.heap_alloc)
		}
		for raw_el, i in p.elements {
			sub_hint := ct.TYPE_UNKNOWN
			if el_pat, ok := raw_el.(ast.Binding_Pattern); ok && _pattern_has_array_pattern(el_pat) {
				if h := _synthesize_destructuring_tuple_hint(c, file_id, el_pat, depth + 1); h != ct.TYPE_NONE {
					sub_hint = h
				}
			}
			et_buf[i] = sub_hint
			ef_buf[i] = {.Required}
		}
		if p.rest != nil {
			et_buf[len(p.elements)] = ct.TYPE_UNKNOWN
			ef_buf[len(p.elements)] = {.Rest}
		}
		tup, _ := ct.make_tuple_type(&c.store, et_buf, ef_buf)
		return tup
	case ^ast.Object_Pattern:
		if p == nil || len(p.properties) == 0 {
			return ct.TYPE_NONE
		}
		obj_id, err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
		if err != nil {
			return ct.TYPE_NONE
		}
		mb_mark := member_builder_push(c)
		defer member_builder_pop(c, mb_mark)
		added := false
		for &prop in p.properties {
			if !_pattern_has_array_pattern(prop.value) {
				continue
			}
			key_atom, key_ok := _property_key_atom(c, file_id, ast.binding_property_key(&prop), prop.computed)
			if !key_ok {
				continue
			}
			sub_hint := _synthesize_destructuring_tuple_hint(c, file_id, prop.value, depth + 1)
			if sub_hint != ct.TYPE_NONE {
				member_builder_push_prop_unique(c, ct.Prop_Info{
					name    = key_atom,
					type_id = sub_hint,
				})
				added = true
			}
		}
		if !added {
			return ct.TYPE_NONE
		}
		member_builder_freeze(c, obj_id, mb_mark)
		return obj_id
	}
	return ct.TYPE_NONE
}

// =============================================================================
// `for..in` Key Type (`Extract<keyof T, string>`) & Structural Iterator Lookup
// =============================================================================

@(private = "file", require_results)
_get_for_in_key_type :: proc(c: ^Checker, rt: ct.Type_Id) -> ct.Type_Id {
	if rt == ct.TYPE_NONE || rt == ct.TYPE_ANY || rt == ct.TYPE_ERROR {
		return ct.TYPE_STRING
	}
	rk := ct.store_kind(&c.store, rt)
	if rk == .Type_Parameter || rk == .Indexed_Access || rk == .Mapped || rk == .Conditional || rk == .Substitution {
		keyof_t := get_index_type_of(c, rt)
		if keyof_t != ct.TYPE_NONE && keyof_t != ct.TYPE_ERROR && keyof_t != ct.TYPE_NEVER {
			// `Extract<keyof T, string>`: for a union, keep only string-assignable constituents;
			// for an instantiable key (`keyof T`, `K`), return `keyof_t` directly so `obj[k]`
			// preserves generic indexed access (`T[k]`) and `for (k in obj)` matches `k: keyof T` / `K`.
			if ct.store_kind(&c.store, keyof_t) == .Union {
				if u := ct.store_union(&c.store, keyof_t); u != nil && len(u.types) > 0 {
					u_stack: [16]ct.Type_Id = ---
					u_snap, u_heap := _stack_or_heap_copy(u.types, u_stack[:], c.heap_alloc)
					defer if u_heap {
						delete(u_snap, c.heap_alloc)
					}
					k_stack: [16]ct.Type_Id = ---
					k_buf, k_heap := _stack_or_heap_alloc(ct.Type_Id, k_stack[:], len(u_snap), c.heap_alloc)
					defer if k_heap {
						delete(k_buf, c.heap_alloc)
					}
					kn := 0
					for m in u_snap {
						if is_type_assignable_to(c, m, ct.TYPE_STRING) && kn < len(k_buf) {
							k_buf[kn] = m
							kn += 1
						}
					}
					if kn > 0 {
						res, _ := ct.make_union(&c.store, k_buf[:kn])
						return res
					}
					return ct.TYPE_STRING
				}
			}
			if is_type_assignable_to(c, keyof_t, ct.TYPE_STRING) {
				return keyof_t
			}
			if (ct.store_flags(&c.store, keyof_t) & ct.TYPE_FLAGS_INSTANTIABLE) != {} {
				inter, _ := ct.make_intersection2(&c.store, keyof_t, ct.TYPE_STRING)
				return inter
			}
		}
	}
	return ct.TYPE_STRING
}

// Structural `[Symbol.iterator]().next().value` element extraction.
@(private = "file", require_results)
_get_structural_iterator_element_type :: proc(
	c: ^Checker,
	type_id: ct.Type_Id,
	is_async: bool,
	depth: int = 0,
) -> (ct.Type_Id, bool) {
	if depth >= 4 || type_id == ct.TYPE_NONE || type_id == ct.TYPE_ANY || type_id == ct.TYPE_ERROR {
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
		if is_async {
			return _get_structural_iterator_element_type(c, type_id, false, depth + 1)
		}
		return ct.TYPE_NONE, false
	}
	if .Optional in iter_prop.flags {
		return ct.TYPE_NONE, false
	}
	if iter_prop.type_id == ct.TYPE_ANY {
		return ct.TYPE_ANY, true
	}

	sbuf: _Sig_Buf
	defer _sig_buf_destroy(&sbuf)
	_collect_signatures_buf(c, iter_prop.type_id, false, &sbuf)
	sigs := _sig_buf_slice(&sbuf)
	if len(sigs) == 0 {
		return ct.TYPE_NONE, false
	}
	sig: ^ct.Signature = nil
	for sid in sigs {
		cand := ct.store_signature(&c.store, sid)
		if cand != nil && cand.min_arg_count == 0 && cand.return_type != ct.TYPE_NONE {
			sig = cand
			break
		}
	}
	if sig == nil {
		return ct.TYPE_NONE, false
	}
	ret_t := sig.return_type
	if ret_t == ct.TYPE_ANY {
		return ct.TYPE_ANY, true
	}
	if el := _unwrap_generator_type_arg(c, ret_t, 0, is_async); el != ret_t && el != ct.TYPE_NONE {
		return el, true
	}

	// TS2767: If an iterator defines a non-undefined `return` property, it must be callable.
	if ret_prop, has_ret := get_property_of_type(c, ret_t, intern_str(c, "return")); has_ret {
		eff_ret := ret_prop.type_id
		if eff_ret != ct.TYPE_NONE && eff_ret != ct.TYPE_ANY && eff_ret != ct.TYPE_ERROR && eff_ret != ct.TYPE_UNDEFINED {
			if ct.store_kind(&c.store, eff_ret) == .Union {
				eff_ret, _ = ct.get_non_nullable_type(&c.store, eff_ret)
			}
			if eff_ret != ct.TYPE_NONE && eff_ret != ct.TYPE_ANY && eff_ret != ct.TYPE_ERROR && eff_ret != ct.TYPE_NEVER && eff_ret != ct.TYPE_UNDEFINED {
				rsbuf: _Sig_Buf
				_collect_signatures_buf(c, eff_ret, false, &rsbuf)
				has_ret_call := len(_sig_buf_slice(&rsbuf)) > 0
				_sig_buf_destroy(&rsbuf)
				if !has_ret_call {
					return ct.TYPE_NONE, false
				}
			}
		}
	}

	// Inspect `ret_t.next()` -> IteratorResult -> `.value`.
	next_prop, has_next := get_property_of_type(c, ret_t, intern_str(c, "next"))
	if !has_next {
		return ct.TYPE_NONE, false
	}
	if next_prop.type_id == ct.TYPE_ANY {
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
	if next_ret == ct.TYPE_ANY {
		return ct.TYPE_ANY, true
	}

	val_atom := intern_str(c, "value")
	done_atom := intern_str(c, "done")
	if ct.store_kind(&c.store, next_ret) == .Union {
		if u := ct.store_union(&c.store, next_ret); u != nil && len(u.types) > 0 {
			u_stack: [8]ct.Type_Id = ---
			u_snap, u_heap := _stack_or_heap_copy(u.types, u_stack[:], c.heap_alloc)
			defer if u_heap {
				delete(u_snap, c.heap_alloc)
			}
			v_stack: [8]ct.Type_Id = ---
			v_buf, v_heap := _stack_or_heap_alloc(ct.Type_Id, v_stack[:], len(u_snap), c.heap_alloc)
			defer if v_heap {
				delete(v_buf, c.heap_alloc)
			}
			vn := 0
			for m in u_snap {
				// Skip `IteratorReturnResult` branches where `done: true`.
				if dp, has_d := get_property_of_type(c, m, done_atom); has_d && dp.type_id == ct.TYPE_TRUE {
					continue
				}
				if vp, has_v := get_property_of_type(c, m, val_atom); has_v && vn < len(v_buf) {
					v_buf[vn] = vp.type_id
					vn += 1
				}
			}
			if vn > 0 {
				res, _ := ct.make_union(&c.store, v_buf[:vn])
				return res, true
			}
		}
	}
	if vp, has_v := get_property_of_type(c, next_ret, val_atom); has_v {
		return vp.type_id, true
	}
	// TS2490: The type returned by the `next()` method of an iterator must have a `value` property.
	return ct.TYPE_NONE, false
}

// =============================================================================
// Modules: Shorthand Ambient Modules, `import = A.B`, Node16/NodeNext Interop
// =============================================================================

@(private = "file", require_results)
_is_shorthand_ambient_module :: proc(c: ^Checker, mod: ^binder.Check_Symbol) -> bool {
	if mod == nil {
		return false
	}
	it := binder.symbol_decl_iter(c.pb, mod)
	for ref in binder.symbol_decl_next(&it) {
		f := binder.get_file(c.pb, ref.file)
		if f == nil || ref.node == syntax.NODE_ID_NONE || int(ref.node) >= len(f.nodes) {
			continue
		}
		if md, ok := f.nodes[ref.node].(^ast.Ts_Module_Declaration); ok && md != nil && md.body == nil {
			return true
		}
	}
	return false
}

@(private = "file")
_check_import_equals_declaration :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	s: ^ast.Ts_Import_Equals_Declaration,
) {
	if s == nil {
		return
	}
	if c.opts.erasable_syntax_only && s.import_kind != .Type && !_is_declaration_file(c, file_id) {
		emit_diag(c, file_id, s.span, diag.DIAG_T_NON_ERASABLE_SYNTAX, "erasable_syntax_only", "erasable syntax", "import =")
	}

	// TS2440: Check if `import X = ...` alias name is a reserved type keyword or conflicts with a local decl.
	if s.name != nil {
		if _is_builtin_type_keyword_name(s.name.name) {
			emit_diag(c, file_id, s.name.span, diag.DIAG_T_DUPLICATE_IDENTIFIER, "import_alias_reserved_name", "identifier", s.name.name)
		} else if alias_sym := _node_symbol(c, file_id, s.id); alias_sym != binder.SYMBOL_ID_NONE {
			canon_alias := binder.get_canonical_symbol(c.pb, alias_sym)
			if asym := binder.get_symbol(c.pb, canon_alias); asym != nil && binder.symbol_has_multiple_decls(asym) {
				// Any non-alias value/type/namespace declaration merged with an `import =` alias conflicts (TS2440).
				if (asym.flags & (binder.SYMBOL_VALUE_MASK | binder.SYMBOL_TYPE_MASK | {.Namespace_Module, .Value_Module})) != {} {
					emit_diag(c, file_id, s.name.span, diag.DIAG_T_DUPLICATE_IDENTIFIER, "import_decl_conflicts_with_local", "unique name", s.name.name)
				}
			}
		}
	}

	switch mr in s.module_reference {
	case ^ast.Ts_External_Module_Reference:
		if mr == nil {
			return
		}
		if mr.expression != nil {
			spec := string(mr.expression.value)
			if target_file, has_edge := binder.program_binder_get_module_edge(c.pb, file_id, spec); has_edge {
				// TS2306: `import foo = require("./script")` when target file is not an external module.
				if tf := binder.get_file(c.pb, target_file); tf != nil &&
					tf.module_symbol == binder.SYMBOL_ID_NONE && tf.export_assignment == binder.SYMBOL_ID_NONE {
					emit_diag(c, file_id, mr.expression.span, diag.DIAG_T_INVALID_IMPORT_EXPORT, "file_is_not_a_module", "external module", spec)
				}
				if !_is_declaration_file(c, file_id) && !_node_in_ambient_module(c, file_id, s.id) && s.import_kind != .Type {
					_check_node_cjs_importing_esm(c, file_id, s.span, target_file)
				}
			}
		}
		if !_is_declaration_file(c, file_id) && !_node_in_ambient_module(c, file_id, s.id) {
			is_esm_target := (c.opts.module == .ES2015 || c.opts.module == .ES2020 || c.opts.module == .ES2022) ||
				(c.opts.module == .ESNext && ((.Module in c.opts.present) || (.Target in c.opts.present)))
			if is_esm_target && s.import_kind != .Type {
				emit_diag(c, file_id, s.span, diag.DIAG_T_INVALID_IMPORT_EXPORT, "import_equals_in_esm", "ES import", "import = require")
			}
		}

	case ^ast.Ident_Ref:
		if mr == nil {
			return
		}
		target := _resolve_import_equals_entity(c, file_id, mr, s.import_kind == .Type)
		if target != binder.SYMBOL_ID_NONE {
			resolved := target
			if tsym := binder.get_symbol(c.pb, resolved); tsym != nil && (.Alias in tsym.flags) {
				if r, ok := _resolve_alias(c, resolved); ok {
					resolved = binder.get_canonical_symbol(c.pb, r)
				}
			}
			// TS2503 / TS2702 / TS2437: Bare `import x = Y` MUST target a namespace/module (not a plain var/class/enum/interface).
			if rsym := binder.get_symbol(c.pb, resolved); rsym != nil &&
				(rsym.flags & {.Namespace_Module, .Value_Module}) == {} &&
				!_is_shorthand_ambient_module(c, rsym) {
				emit_diag(c, file_id, mr.span, diag.DIAG_T_CANNOT_FIND_NAMESPACE, "import_equals_not_namespace", "namespace", mr.name)
			}
		}

	case ^ast.Ts_Qualified_Name:
		if mr == nil {
			return
		}
		_ = _resolve_import_equals_qualified(c, file_id, mr, s.import_kind == .Type)
	}
}

@(private = "file", require_results)
_resolve_import_equals_entity :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	ir: ^ast.Ident_Ref,
	is_type_only_import: bool,
) -> binder.Symbol_Id {
	if ir == nil {
		return binder.SYMBOL_ID_NONE
	}
	atom, has_atom := lookup_pb_atom(c, ir.name)
	if !has_atom {
		emit_diag(c, file_id, ir.span, diag.DIAG_T_CANNOT_FIND_NAMESPACE, "cannot_find_namespace", "namespace or symbol", ir.name)
		return binder.SYMBOL_ID_NONE
	}
	sym_id := binder.resolve_name(c.pb, file_id, ir.id, atom, binder.SYMBOL_ALL_MASK)
	if sym_id == binder.SYMBOL_ID_NONE {
		emit_diag(c, file_id, ir.span, diag.DIAG_T_CANNOT_FIND_NAMESPACE, "cannot_find_namespace", "namespace or symbol", ir.name)
		return binder.SYMBOL_ID_NONE
	}
	canon := binder.get_canonical_symbol(c.pb, sym_id)
	sym := binder.get_symbol(c.pb, canon)
	if sym != nil && !is_type_only_import && binder.symbol_is_type_only_alias(sym) {
		emit_diag(c, file_id, ir.span, diag.DIAG_T_TYPE_ONLY_VALUE, "import_equals_type_only", "value symbol", ir.name)
	}
	return canon
}

@(private = "file", require_results)
_resolve_import_equals_qualified :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	qn: ^ast.Ts_Qualified_Name,
	is_type_only_import: bool,
) -> binder.Symbol_Id {
	if qn == nil {
		return binder.SYMBOL_ID_NONE
	}
	// In TypeScript, `import x = globalThis.y` resolves `y` directly in the global scope
	// when `globalThis` is not shadowed by a local namespace/module.
	if lid, is_id := qn.left.(^ast.Ident_Ref); is_id && lid != nil && lid.name == "globalThis" {
		shadow_sym := binder.SYMBOL_ID_NONE
		if atom, has_atom := lookup_pb_atom(c, lid.name); has_atom {
			shadow_sym = binder.resolve_name(c.pb, file_id, lid.id, atom, binder.SYMBOL_NAMESPACE_MASK | {.Alias})
			if shadow_sym != binder.SYMBOL_ID_NONE && _is_global_this_symbol(c, shadow_sym) {
				shadow_sym = binder.SYMBOL_ID_NONE
			}
		}
		if shadow_sym == binder.SYMBOL_ID_NONE {
			right_name := qn.right.name
			if ratom, has_ratom := lookup_pb_atom(c, right_name); has_ratom {
				if g_sym, found := binder.symbol_table_pool_get(&c.pb.tables, c.pb.globals, ratom); found {
					canon := binder.get_canonical_symbol(c.pb, g_sym)
					if fs := binder.get_symbol(c.pb, canon); fs != nil && !is_type_only_import && binder.symbol_is_type_only_alias(fs) {
						emit_diag(c, file_id, qn.right.span, diag.DIAG_T_TYPE_ONLY_VALUE, "import_equals_type_only", "value symbol", right_name)
					}
					return canon
				}
			}
			emit_diag(c, file_id, qn.right.span, diag.DIAG_T_CANNOT_FIND_NAMESPACE, "cannot_find_namespace", "exported member", right_name)
			return binder.SYMBOL_ID_NONE
		}
	}
	left_sym := binder.SYMBOL_ID_NONE
	#partial switch l in qn.left {
	case ^ast.Ident_Ref:
		left_sym = _resolve_import_equals_entity(c, file_id, l, is_type_only_import)
	case ^ast.Ts_Qualified_Name:
		left_sym = _resolve_import_equals_qualified(c, file_id, l, is_type_only_import)
	}
	if left_sym == binder.SYMBOL_ID_NONE {
		return binder.SYMBOL_ID_NONE
	}

	// Dereference alias (e.g. `import * as b from './b'; import A = b.a.A;`).
	cur_sym := left_sym
	if sym := binder.get_symbol(c.pb, cur_sym); sym != nil && (.Alias in sym.flags) {
		if resolved, ok := _resolve_alias(c, cur_sym); ok {
			cur_sym = binder.get_canonical_symbol(c.pb, resolved)
		}
	}
	sym := binder.get_symbol(c.pb, cur_sym)
	if sym == nil {
		return binder.SYMBOL_ID_NONE
	}
	// If `sym` is a shorthand ambient module, any member lookup succeeds.
	if _is_shorthand_ambient_module(c, sym) {
		return binder.SYMBOL_ID_NONE
	}
	right_name := qn.right.name
	if atom, has_atom := lookup_pb_atom(c, right_name); has_atom {
		if sym.exports != binder.SYMBOL_TABLE_ID_NONE {
			if found_sym, ok := binder.symbol_table_pool_get(&c.pb.tables, sym.exports, atom); ok {
				canon := binder.get_canonical_symbol(c.pb, found_sym)
				if fs := binder.get_symbol(c.pb, canon); fs != nil && !is_type_only_import && binder.symbol_is_type_only_alias(fs) {
					emit_diag(c, file_id, qn.right.span, diag.DIAG_T_TYPE_ONLY_VALUE, "import_equals_type_only", "value symbol", right_name)
				}
				return canon
			}
		}
		if sym.members != binder.SYMBOL_TABLE_ID_NONE {
			if found_sym, ok := binder.symbol_table_pool_get(&c.pb.tables, sym.members, atom); ok {
				return binder.get_canonical_symbol(c.pb, found_sym)
			}
		}
	}
	emit_diag(c, file_id, qn.right.span, diag.DIAG_T_CANNOT_FIND_NAMESPACE, "cannot_find_namespace", "exported member", right_name)
	return binder.SYMBOL_ID_NONE
}

@(private = "package", require_results)
_is_cjs_module_file :: proc(c: ^Checker, file_id: binder.File_Id) -> bool {
	if c.opts.module == .CommonJS {
		return true
	}
	if c.opts.module == .Node16 || c.opts.module == .NodeNext {
		return !_file_is_esm_format(c, file_id)
	}
	return false
}

@(private = "package", require_results)
_node_in_ambient_module :: proc "contextless" (c: ^Checker, file_id: binder.File_Id, node_id: syntax.Node_Id) -> bool {
	f := binder.get_file(c.pb, file_id)
	if f == nil || node_id == syntax.NODE_ID_NONE || int(node_id) >= len(f.parents) {
		return false
	}
	cur := f.parents[node_id]
	for _ in 0 ..< 64 {
		if cur == syntax.NODE_ID_NONE || int(cur) >= len(f.nodes) {
			return false
		}
		if md, ok := f.nodes[cur].(^ast.Ts_Module_Declaration); ok && md != nil && md.declare {
			return true
		}
		if int(cur) >= len(f.parents) {
			return false
		}
		cur = f.parents[cur]
	}
	return false
}

@(private = "file")
_check_import_attributes_support :: proc(c: ^Checker, file_id: binder.File_Id, with_clause: ^ast.With_Clause) {
	if with_clause == nil || _is_declaration_file(c, file_id) {
		return
	}
	supported := c.opts.module == .ESNext || c.opts.module == .Preserve ||
		(c.opts.module == .NodeNext && _file_is_esm_format(c, file_id))
	if !supported {
		emit_diag(c, file_id, with_clause.span, diag.DIAG_T_INVALID_IMPORT_EXPORT, "import_attributes_unsupported", "ESM with esnext/nodenext/preserve", "import attributes")
		return
	}
	// TS2322: Check `with { key: "val" }` attributes against global `interface ImportAttributes`.
	if len(with_clause.with_entries) == 0 || c.diags == nil {
		return
	}
	ia_atom, has_ia := lookup_pb_atom(c, "ImportAttributes")
	if !has_ia {
		return
	}
	ia_sym, found_ia := binder.symbol_table_pool_get(&c.pb.tables, c.pb.globals, ia_atom)
	if !found_ia {
		return
	}
	ia_type := get_declared_type_of_symbol(c, ia_sym)
	if ia_type == ct.TYPE_NONE || ia_type == ct.TYPE_ERROR || ia_type == ct.TYPE_ANY {
		return
	}
	ensure_object_members_resolved(c, ia_type)
	ia_obj := ct.store_object(&c.store, ia_type)
	if ia_obj == nil || len(ct.object_props(&c.store, ia_obj)) == 0 {
		return
	}
	for attr in with_clause.with_entries {
		if attr == nil || attr.value == nil {
			continue
		}
		key_str := ""
		switch k in attr.key {
		case ^ast.Ident_Name:
			if k != nil {
				key_str = k.name
			}
		case ^ast.String_Literal:
			if k != nil {
				key_str = string(k.value)
			}
		}
		if len(key_str) == 0 {
			continue
		}
		prop, ok := ct.object_find_prop(&c.store, ia_obj, intern_str(c, key_str))
		if !ok || prop == nil {
			continue
		}
		val_str := string(attr.value.value)
		val_t, _ := ct.make_string_literal(&c.store, intern_str(c, val_str), val_str)
		_ = check_type_assignable_to(c, val_t, prop.type_id, file_id, attr.value.span)
	}
}

// TS1479: Under `--module node16`, a CJS file cannot statically import an ESM file.
// Under `--module nodenext`, Node 22+ `require(esm)` allows static imports of ESM from CJS.
@(private = "file")
_check_node_cjs_importing_esm :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	span: sp.Span,
	target_file: binder.File_Id,
) {
	if c.opts.module != .Node16 {
		return
	}
	if _file_is_esm_format(c, file_id) {
		return
	}
	if _file_is_esm_format(c, target_file) {
		emit_diag(c, file_id, span, diag.DIAG_T_INVALID_IMPORT_EXPORT, "cjs_cannot_import_esm", "dynamic import()", "static import of ESM from CJS")
	}
}

// Determine whether `file_id` is in ESM format (zero-I/O cached lookup on `Program`).
@(private = "file", require_results)
_file_is_esm_format :: #force_inline proc "contextless" (c: ^Checker, file_id: binder.File_Id) -> bool {
	if c == nil || c.prog == nil {
		return false
	}
	return program.program_file_is_esm_format(c.prog, file_id)
}

// =============================================================================
// W2 Conformance Helpers (Generators, Templates, Non-Strict Widening, Loops, Mixins)
// =============================================================================

// Evaluate constant template literals (e.g. `` `abc${0}abc` `` -> `"abc0abc"`) for switch/case TS2678.
@(private = "file", require_results)
_eval_const_template_literal_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	expr: ast.Expr,
) -> ct.Type_Id {
	tl, is_tl := ast.expr_without_parens(expr).(^ast.Template_Literal)
	if !is_tl || tl == nil || len(tl.quasis) == 0 {
		return ct.TYPE_NONE
	}
	if len(tl.expressions) == 0 {
		txt := string(tl.quasis[0].cooked)
		lit_t, _ := ct.make_string_literal(&c.store, intern_str(c, txt), txt)
		return lit_t
	}
	base_len := len(c.template_str_buf)
	defer resize(&c.template_str_buf, base_len)
	for i in 0 ..< len(tl.quasis) {
		_, _ = append(&c.template_str_buf, ..transmute([]u8)string(tl.quasis[i].cooked))
		if i < len(tl.expressions) {
			et := _get_cached_node_type(c, file_id, ast.expr_id(tl.expressions[i]))
			if et == ct.TYPE_NONE {
				et = check_expr(c, file_id, tl.expressions[i])
			}
			eh := ct.store_header(&c.store, et)
			if eh == nil {
				return ct.TYPE_NONE
			}
			if eh.kind == .Literal {
				if ld := ct.store_literal(&c.store, et); ld != nil {
					if .String_Literal in eh.flags {
						sv := atom_str(c, ld.str_atom)
						_, _ = append(&c.template_str_buf, ..transmute([]u8)sv)
					} else if .Number_Literal in eh.flags {
						num_buf: [64]u8 = ---
						num_s := strconv.write_float(num_buf[:], ld.num_val, 'g', -1, 64)
						_, _ = append(&c.template_str_buf, ..transmute([]u8)num_s)
					} else if .Boolean_Literal in eh.flags {
						bs := "true" if et == ct.TYPE_TRUE else "false"
						_, _ = append(&c.template_str_buf, ..transmute([]u8)bs)
					} else {
						return ct.TYPE_NONE
					}
					continue
				}
			} else if et == ct.TYPE_NULL {
				_, _ = append(&c.template_str_buf, ..transmute([]u8)string("null"))
				continue
			} else if et == ct.TYPE_UNDEFINED {
				_, _ = append(&c.template_str_buf, ..transmute([]u8)string("undefined"))
				continue
			}
			return ct.TYPE_NONE
		}
	}
	full_str := string(c.template_str_buf[base_len:])
	full_atom := intern_str(c, full_str)
	lit_t, _ := ct.make_string_literal(&c.store, full_atom, atom_str(c, full_atom))
	return lit_t
}

// Under `!strictNullChecks`, mutable `var`/`let` array literals of `null`/`undefined` widen to `any[]`
// recursively (`[,,]` -> `any[]`, `[[undefined]]` -> `any[][]`).
@(private = "file", require_results)
_widen_non_strict_nullish_containers :: proc(c: ^Checker, id: ct.Type_Id, depth: int = 0) -> ct.Type_Id {
	if depth >= 6 || id == ct.TYPE_NONE || id == ct.TYPE_ANY || id == ct.TYPE_ERROR {
		return id
	}
	if id == ct.TYPE_NULL || id == ct.TYPE_UNDEFINED || id == ct.TYPE_NEVER {
		return ct.TYPE_ANY
	}
	h := ct.store_header(&c.store, id)
	if h == nil || h.kind != .Object || (.Reference not_in h.object_flags) {
		return id
	}
	_ensure_globals_cached(c)
	if h.symbol != c.global_array_sym && h.symbol != c.global_readonly_array_sym {
		return id
	}
	obj := ct.store_object(&c.store, id)
	if obj == nil {
		return id
	}
	targs := ct.object_type_args(&c.store, obj)
	if len(targs) != 1 {
		return id
	}
	elem := targs[0]
	welem := _widen_non_strict_nullish_containers(c, elem, depth + 1)
	if welem == elem {
		return id
	}
	return make_array_type(c, welem, h.symbol == c.global_readonly_array_sym)
}

// TS1314..TS1319 / UMD `export as namespace` validation:
// - Not allowed in implementation files (non-`.d.ts`)
// - Must appear at top level of a file (not inside ambient modules or namespaces)
// - Only valid in an external module file (must have another import/export statement)
@(private = "file")
_check_ts_namespace_export_declaration :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	s: ^ast.Ts_Namespace_Export_Declaration,
) {
	if s == nil {
		return
	}
	if !_is_declaration_file(c, file_id) {
		emit_diag(c, file_id, s.span, diag.DIAG_T_INVALID_IMPORT_EXPORT, "umd_export_in_impl_file", "declaration file (.d.ts)", "export as namespace")
		return
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || f.program == nil {
		return
	}
	if s.id != syntax.NODE_ID_NONE && int(s.id) < len(f.parents) {
		par_id := f.parents[s.id]
		if par_id != syntax.NODE_ID_NONE && int(par_id) < len(f.nodes) {
			if _, is_prog := f.nodes[par_id].(^ast.Program); !is_prog {
				emit_diag(c, file_id, s.span, diag.DIAG_T_INVALID_IMPORT_EXPORT, "umd_export_not_top_level", "top-level declaration", "export as namespace")
				return
			}
		}
	}
	has_other_module_syntax := false
	for st in f.program.body {
		#partial switch m in st {
		case ^ast.Import_Declaration,
		     ^ast.Export_Declaration,
		     ^ast.Export_Named_Declaration,
		     ^ast.Export_From_Declaration,
		     ^ast.Export_Default_Declaration,
		     ^ast.Export_All_Declaration,
		     ^ast.Ts_Export_Assignment:
			has_other_module_syntax = true
		case ^ast.Ts_Import_Equals_Declaration:
			if m != nil {
				if _, is_ext := m.module_reference.(^ast.Ts_External_Module_Reference); is_ext {
					has_other_module_syntax = true
				}
			}
		}
		if has_other_module_syntax {
			break
		}
	}
	if !has_other_module_syntax {
		emit_diag(c, file_id, s.span, diag.DIAG_T_INVALID_IMPORT_EXPORT, "umd_export_in_script", "external module", "export as namespace")
	}
}

// TS2448 / TS2481: Check `for (let/const/using v of expr) { body }` for TDZ self-reference
// in `expr` and `var v` shadowing in `body`.
@(private = "file")
_check_for_loop_tdz_and_shadowing :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	vd: ^ast.Variable_Declaration,
	rhs: ast.Expr,
	body: ast.Stmt,
) {
	if c.diags == nil || _should_suppress_diags_for_file(c, file_id) || vd == nil {
		return
	}
	loop_syms: [dynamic; 8]binder.Symbol_Id
	loop_names: [dynamic; 8]string
	for &d in vd.declarations {
		_collect_param_binding_syms(c, file_id, d.binding, d.id, &loop_syms)
		_collect_pattern_ident_names(d.binding, &loop_names)
	}
	if len(loop_syms) > 0 && rhs != nil {
		_scan_for_rhs_tdz(c, file_id, rhs, loop_syms[:])
	}
	if len(loop_names) > 0 && body != nil {
		body_vars: [dynamic; 16]string
		_collect_stmt_hoisted_var_names(body, &body_vars)
		for bv in body_vars {
			for ln in loop_names {
				if bv == ln {
					emit_diag(c, file_id, vd.span, diag.DIAG_T_DUPLICATE_IDENTIFIER, "var_shadows_loop_let", "distinct name", bv)
					return
				}
			}
		}
	}
}

@(private = "file")
_scan_for_rhs_tdz :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	expr: ast.Expr,
	loop_syms: []binder.Symbol_Id,
) {
	if expr == nil {
		return
	}
	#partial switch e in expr {
	case ^ast.Ident_Ref:
		if e == nil {
			return
		}
		if atom, ok := lookup_pb_atom(c, e.name); ok {
			sym_id := binder.resolve_name(c.pb, file_id, e.id, atom, binder.SYMBOL_VALUE_MASK | {.Alias})
			if sym_id != binder.SYMBOL_ID_NONE {
				canon := binder.get_canonical_symbol(c.pb, sym_id)
				for ls in loop_syms {
					if ls == canon {
						emit_diag(c, file_id, e.span, diag.DIAG_T_DEFINITE_ASSIGNMENT, "used_before_declaration", "declared variable", e.name, "block-scoped variable used before its declaration")
						return
					}
				}
			}
		}
	case ^ast.Function_Node, ^ast.Arrow_Function_Expr, ^ast.Class_Node:
		return
	case ^ast.Paren_Expr:
		if e != nil {
			_scan_for_rhs_tdz(c, file_id, e.expression, loop_syms)
		}
	case ^ast.Array_Expr:
		if e != nil {
			for el in e.elements {
				if ae, ok := ast.array_elem_as_expr(el); ok {
					_scan_for_rhs_tdz(c, file_id, ae, loop_syms)
				} else if sp_el, is_sp := el.(^ast.Spread_Element); is_sp && sp_el != nil {
					_scan_for_rhs_tdz(c, file_id, sp_el.argument, loop_syms)
				}
			}
		}
	case ^ast.Call_Expr:
		if e != nil {
			_scan_for_rhs_tdz(c, file_id, e.callee, loop_syms)
			for arg in e.arguments {
				if ae, ok := ast.argument_as_expr(arg); ok {
					_scan_for_rhs_tdz(c, file_id, ae, loop_syms)
				}
			}
		}
	case ^ast.Static_Member_Expr:
		if e != nil {
			_scan_for_rhs_tdz(c, file_id, e.object, loop_syms)
		}
	case ^ast.Computed_Member_Expr:
		if e != nil {
			_scan_for_rhs_tdz(c, file_id, e.object, loop_syms)
			_scan_for_rhs_tdz(c, file_id, e.expression, loop_syms)
		}
	case ^ast.Binary_Expr:
		if e != nil {
			_scan_for_rhs_tdz(c, file_id, e.left, loop_syms)
			_scan_for_rhs_tdz(c, file_id, e.right, loop_syms)
		}
	case ^ast.Logical_Expr:
		if e != nil {
			_scan_for_rhs_tdz(c, file_id, e.left, loop_syms)
			_scan_for_rhs_tdz(c, file_id, e.right, loop_syms)
		}
	case ^ast.Conditional_Expr:
		if e != nil {
			_scan_for_rhs_tdz(c, file_id, e.test, loop_syms)
			_scan_for_rhs_tdz(c, file_id, e.consequent, loop_syms)
			_scan_for_rhs_tdz(c, file_id, e.alternate, loop_syms)
		}
	case ^ast.Await_Expr:
		if e != nil {
			_scan_for_rhs_tdz(c, file_id, e.argument, loop_syms)
		}
	case ^ast.Ts_As_Expr:
		if e != nil {
			_scan_for_rhs_tdz(c, file_id, e.expression, loop_syms)
		}
	case ^ast.Ts_Non_Null_Expr:
		if e != nil {
			_scan_for_rhs_tdz(c, file_id, e.expression, loop_syms)
		}
	}
}

@(private = "file", require_results)
_arr_elem_is_nullish_lit :: proc(arr: ^ast.Array_Expr, idx: int) -> bool {
	if arr == nil || idx < 0 || idx >= len(arr.elements) {
		return false
	}
	ae, ok := ast.array_elem_as_expr(arr.elements[idx])
	if !ok || ae == nil {
		return false
	}
	#partial switch e in ast.expr_without_parens(ae) {
	case ^ast.Null_Literal:
		return true
	case ^ast.Ident_Ref:
		return e != nil && e.name == "undefined"
	}
	return false
}

@(private = "file")
_emit_widening_tuple_destr_diags :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	pat: ast.Binding_Pattern,
	init_expr: ast.Expr,
	init_t: ct.Type_Id,
) {
	if c.diags == nil || pat == nil {
		return
	}
	ap, is_ap := pat.(^ast.Array_Pattern)
	if !is_ap || ap == nil {
		return
	}
	tup := ct.store_tuple(&c.store, init_t)
	if tup == nil {
		return
	}
	arr, _ := ast.expr_without_parens(init_expr).(^ast.Array_Expr)
	for raw_el, idx in ap.elements {
		el_pat, is_pat := raw_el.(ast.Binding_Pattern)
		if !is_pat || el_pat == nil || idx >= len(tup.elem_types) {
			continue
		}
		el_t := tup.elem_types[idx]
		if el_t == ct.TYPE_NULL || el_t == ct.TYPE_UNDEFINED || (el_t == ct.TYPE_ANY && _arr_elem_is_nullish_lit(arr, idx)) {
			name := ""
			if bi, is_bi := el_pat.(^ast.Binding_Ident); is_bi && bi != nil {
				name = bi.name
			}
			emit_diag(c, file_id, ast.pattern_span(el_pat), diag.DIAG_T_IMPLICIT_ANY, "implicit_any_binding", "type annotation", name)
		}
	}
}

@(private = "file")
_check_destructuring_prop_accessibility :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	span: sp.Span,
	obj_t: ct.Type_Id,
	prop: ct.Prop_Info,
	prop_str: string,
) {
	if c.diags == nil {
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
		if c.cur_class_sym == binder.SYMBOL_ID_NONE || binder.get_canonical_symbol(c.pb, c.cur_class_sym) != decl_class {
			emit_diag(c, file_id, span, diag.DIAG_T_ACCESSIBILITY, "private_member_access", "accessible member", prop_str)
		}
		return
	}
	if .Protected in prop.flags {
		if c.cur_class_sym == binder.SYMBOL_ID_NONE || !_is_class_derived_from(c, binder.get_canonical_symbol(c.pb, c.cur_class_sym), decl_class) {
			emit_diag(c, file_id, span, diag.DIAG_T_ACCESSIBILITY, "protected_member_access", "accessible member", prop_str)
		}
	}
}

@(private = "file", require_results)
_is_array_or_tuple_constrained_type :: proc(c: ^Checker, t: ct.Type_Id) -> bool {
	if ct.store_kind(&c.store, t) == .Tuple {
		return true
	}
	if _, _, is_arr := get_array_element_type(c, t); is_arr {
		return true
	}
	if ct.store_kind(&c.store, t) == .Union {
		if u := ct.store_union(&c.store, t); u != nil && len(u.types) > 0 {
			for m in u.types {
				if !_is_array_or_tuple_constrained_type(c, m) {
					return false
				}
			}
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_symbol_has_decl_in_file :: proc(c: ^Checker, sym_id: binder.Symbol_Id, file_id: binder.File_Id) -> bool {
	sym := binder.get_symbol(c.pb, sym_id)
	if sym == nil {
		return false
	}
	it := binder.symbol_decl_iter(c.pb, sym)
	for ref in binder.symbol_decl_next(&it) {
		if ref.file == file_id {
			return true
		}
	}
	return false
}

// Re-validate declaration-site type-parameter constraints and defaults when a type alias or
// interface was already resolved cross-file (`file_id != c.cur_file`), ensuring 100% thread-order
// determinism regardless of which worker resolved the symbol first.
@(private = "file")
_revalidate_cross_file_type_params :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	tp_decl: ^ast.Ts_Type_Parameter_Declaration,
) {
	if c == nil || c.diags == nil || tp_decl == nil {
		return
	}
	for &tp in tp_decl.params {
		if tp.constraint != nil {
			_check_branch_type_node(c, file_id, tp.constraint)
		}
		if tp.default_type != nil {
			_check_branch_type_node(c, file_id, tp.default_type)
		}
		if tp.constraint != nil && tp.default_type != nil && tp.name != nil {
			if tp_sym := _node_symbol(c, file_id, tp.name.id); tp_sym != binder.SYMBOL_ID_NONE {
				canon := binder.get_canonical_symbol(c.pb, tp_sym)
				if canon != binder.SYMBOL_ID_NONE && int(canon) < len(c.declared_types) {
					tp_id := c.declared_types[canon]
					if tp_id != ct.TYPE_NONE && tp_id != ct.TYPE_ERROR {
						_check_type_param_default_constraint(c, file_id, &tp, tp_id)
					}
				}
			}
		}
	}
}

