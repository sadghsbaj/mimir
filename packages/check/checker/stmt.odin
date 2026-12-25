#+vet explicit-allocators
package checker

import "core:strconv"
import "core:strings"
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
				t := get_declared_type_of_symbol(c, sym_id)
				ensure_object_members_resolved(c, t)
				_check_object_index_signature_compat(c, file_id, t, s.span)
				_check_extends_member_compat(c, file_id, t, s.span, false, sym_id)
			}
		}

	case ^ast.Ts_Type_Alias_Declaration:
		if s != nil {
			if sym_id := _node_symbol(c, file_id, s.id); sym_id != binder.SYMBOL_ID_NONE {
				_ = get_declared_type_of_symbol(c, sym_id)
				if c.diags != nil && !_should_suppress_diags_for_file(c, file_id) && s.type_annotation != nil {
					_check_deferred_conditional_branches(c, file_id, s.type_annotation)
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
			switch init in s.init {
			case ^ast.Variable_Declaration:
				_check_variable_declaration(c, file_id, init)
			case ast.Expr:
				_ = check_expr(c, file_id, init)
			}
			if s.test != nil {
				_check_truthiness_expr(c, file_id, s.test)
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
					_bind_pattern_types(c, file_id, s.handler.param.pattern, catch_t, false, false)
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

@(private = "file")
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
								c.symbol_types[canon] = ct.TYPE_ANY
							}
						}
						_collect_expando_fn_props(c, file_id, vd, bi.name, ann_t, &expando_props)
						if has_pre_sym {
							if len(expando_props) > 0 {
								c.symbol_types[pre_sym] = _make_prelim_expando_fn_type(c, file_id, decl.init, expando_props[:])
							} else {
								c.symbol_types[pre_sym] = prev_sym_t
								has_pre_sym = false
							}
						}
					}
				}
				init_t := check_expr(c, file_id, decl.init, ctx_t)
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
				#partial switch _ in ast.expr_without_parens(decl.init) {
				case ^ast.Object_Expr, ^ast.Array_Expr:
					init_is_fresh_lit = true
				}
			}
			_bind_pattern_types(c, file_id, decl.binding, var_t, is_const, true, vd.kind == .Var, init_is_fresh_lit, decl.type_annotation != nil)
			_cache_node_type(c, file_id, decl.id, var_t)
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
		if report_errors && c.opts.strict_null_checks && (ct.is_nullable_type(&c.store, src_type) || _type_contains_void(c, src_type)) {
			emit_diag(c, file_id, p.span, diag.DIAG_T_POSSIBLY_NULLISH, "destructure_nullish", "non-nullish object", type_string(c, src_type))
		}
		eff_src, _ := ct.get_non_nullable_type(&c.store, src_type)

		omitted_keys, _ := make([dynamic]str.Atom, 0, len(p.properties), c.heap_alloc)
		defer delete(omitted_keys)

		for &prop in p.properties {
			key_atom, key_ok := _property_key_atom(c, file_id, ast.binding_property_key(&prop), prop.computed)
			prop_t := ct.TYPE_ANY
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
			} else if prop.computed {
				if key_expr, is_kexpr := ast.property_key_as_expr(ast.binding_property_key(&prop)); is_kexpr && key_expr != nil {
					kt := _get_cached_node_type(c, file_id, ast.expr_id(key_expr))
					if kt == ct.TYPE_NONE {
						kt = check_expr(c, file_id, key_expr)
					}
					if idx_v, has_idx := get_index_value_of_type(c, eff_src, kt); has_idx {
						prop_t = _include_undefined_for_unchecked_index(c, idx_v)
					}
				}
			}
			_bind_pattern_types(c, file_id, prop.value, prop_t, is_const, report_errors, is_var_decl, false, has_type_ann)
		}

		if p.rest != nil {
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
		member_builder_push_prop_unique(c, p)
	}
	for ii in idx_snap {
		member_builder_add_index_info(c, mb_mark, ii, true)
	}
	member_builder_freeze(c, obj_id, mb_mark)
	return obj_id
}

// =============================================================================
// Function Declarations & Missing-Return Analysis
// =============================================================================

@(private = "file")
_check_function_declaration :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	fn: ^ast.Function_Node,
	ctor_class_sym: binder.Symbol_Id = binder.SYMBOL_ID_NONE,
	is_method: bool = false,
	is_getter: bool = false,
	contextual_setter_param: ct.Type_Id = ct.TYPE_NONE,
) {
	if fn == nil {
		return
	}
	save_ctor := c.in_constructor_of_class
	c.in_constructor_of_class = ctor_class_sym
	defer c.in_constructor_of_class = save_ctor
	// Resolve parameter and return type annotations (also validates overload signatures).
	if fn.type_parameters != nil {
		tps := _resolve_type_param_list(c, file_id, fn.type_parameters)
		delete(tps, c.heap_alloc)
	}
	jsdoc_params: [16]_Jsdoc_Param
	jsdoc_param_count := 0
	jsdoc_ret := ct.TYPE_NONE
	if _is_js_file_id(c, file_id) {
		jsdoc_param_count, jsdoc_ret = _lookup_jsdoc_fn_types(c, file_id, fn.span.start, jsdoc_params[:])
	}

	if fn.params != nil {
		if c.diags != nil && !_should_suppress_diags_for_file(c, file_id) {
			_check_formal_params_order(c, file_id, fn.params)
			if fn.body != nil {
				_check_param_initializer_refs(c, file_id, fn.params, fn.body)
			} else {
				_check_bodyless_sig_binding_pattern_renames(c, file_id, fn.params, fn.return_type)
			}
		}
		for &p, p_idx in fn.params.items {
			if fn.body == nil && p.initializer != nil {
				emit_diag(c, file_id, p.span, diag.DIAG_T_INVALID_PARAM_PROPERTY, "param_initializer_without_body", "implementation body", "parameter initializer")
			}
			pt := get_type_from_type_annotation(c, file_id, p.type_annotation)
			if pt == ct.TYPE_NONE && p_idx == 0 && contextual_setter_param != ct.TYPE_NONE {
				pt = contextual_setter_param
			}
			if pt == ct.TYPE_NONE && jsdoc_param_count > 0 {
				if pname, has_pn := _param_ident_name(p.pattern); has_pn {
					for ji in 0 ..< jsdoc_param_count {
						if jsdoc_params[ji].name == pname {
							pt = jsdoc_params[ji].type_id
							break
						}
					}
				}
			}
			param_init_t := ct.TYPE_NONE
			if pt == ct.TYPE_NONE {
				if p.initializer != nil {
					param_init_t = check_expr(c, file_id, p.initializer)
					pt = widen_fresh_type(c, param_init_t)
				} else {
					if fn.body != nil && c.opts.no_implicit_any {
						emit_diag(c, file_id, p.span, diag.DIAG_T_IMPLICIT_ANY, "implicit_any_param", "type annotation", "any")
					}
					pt = ct.TYPE_ANY
				}
			} else if p.initializer != nil {
				param_init_t = check_expr(c, file_id, p.initializer, pt)
				_ = check_type_assignable_to(c, param_init_t, pt, file_id, ast.expr_span(p.initializer))
			}
			sym_id := _node_symbol(c, file_id, p.id)
			sym_pt := pt
			if (.Optional in p.flags) && p.initializer == nil && c.opts.strict_null_checks {
				sym_pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
			} else if p.initializer != nil && c.opts.strict_null_checks && param_init_t != ct.TYPE_NONE &&
				!_type_includes_undefined(c, param_init_t) {
				sym_pt = _strip_undefined_from_type(c, sym_pt)
			}
			if sym_id != binder.SYMBOL_ID_NONE && int(sym_id) < len(c.symbol_types) {
				c.symbol_types[sym_id] = sym_pt
			} else {
				report_param_pat := fn.body != nil && !_is_declaration_file(c, file_id) && (p.type_annotation != nil || p.initializer != nil)
				allow_def_missing := p.initializer != nil
				pat_src_t := sym_pt
				if p.type_annotation == nil && p.initializer != nil &&
					(param_init_t == ct.TYPE_NULL || param_init_t == ct.TYPE_UNDEFINED) {
					pat_src_t = param_init_t
				}
				_bind_pattern_types(c, file_id, p.pattern, pat_src_t, false, report_param_pat, false, allow_def_missing, p.type_annotation != nil)
			}
			_cache_node_type(c, file_id, p.id, sym_pt)
		}
		if fn.params.rest != nil {
			rt := get_type_from_type_annotation(c, file_id, fn.params.rest.type_annotation)
			if rt == ct.TYPE_NONE {
				rt = make_array_type(c, ct.TYPE_ANY, false)
			}
			rsym := _node_symbol(c, file_id, fn.params.rest.id)
			if rsym != binder.SYMBOL_ID_NONE && int(rsym) < len(c.symbol_types) {
				c.symbol_types[rsym] = rt
			} else if fn.params.rest.rest != nil {
				_bind_pattern_types(c, file_id, fn.params.rest.rest.argument, rt, false, false)
			}
			_cache_node_type(c, file_id, fn.params.rest.id, rt)
		}
	}

	is_ambient_fn := (.Declare in fn.flags) || _is_declaration_file(c, file_id) || _node_in_ambient_module(c, file_id, fn.id)
	if (.Async in fn.flags) && is_ambient_fn {
		emit_diag(c, file_id, fn.span, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, "async_in_ambient_context", "non-async declaration", "async")
	}
	if (.Generator in fn.flags) && fn.body == nil {
		if is_ambient_fn {
			emit_diag(c, file_id, fn.span, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, "generator_in_ambient_context", "non-generator declaration", "generator")
		} else {
			emit_diag(c, file_id, fn.span, diag.DIAG_T_INVALID_MODIFIER, "generator_overload_not_allowed", "non-generator overload", "generator overload")
		}
	}

	explicit_ret := get_type_from_type_annotation(c, file_id, fn.return_type)
	if explicit_ret == ct.TYPE_NONE && jsdoc_ret != ct.TYPE_NONE {
		explicit_ret = jsdoc_ret
	}
	if fn.return_type != nil {
		if tp, is_pred := fn.return_type.(^ast.Ts_Type_Predicate); is_pred && tp != nil {
			_check_type_predicate_assignability(c, file_id, fn, tp)
			if tp.asserts {
				explicit_ret = ct.TYPE_VOID
			}
		} else if (.Generator in fn.flags) && fn.body != nil &&
			explicit_ret != ct.TYPE_NONE && explicit_ret != ct.TYPE_ERROR {
			if explicit_ret == ct.TYPE_VOID {
				emit_diag(c, file_id, ast.ts_type_span(fn.return_type), diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "generator_void_return", "Generator/Iterator", "void")
			} else if explicit_ret != ct.TYPE_ANY && explicit_ret != ct.TYPE_UNKNOWN {
				_check_generator_return_type_compat(c, file_id, ast.ts_type_span(fn.return_type), explicit_ret, .Async in fn.flags)
			}
		} else if (.Async in fn.flags) && (.Generator not_in fn.flags) &&
			explicit_ret != ct.TYPE_NONE && explicit_ret != ct.TYPE_ERROR {
			if !_is_valid_async_return_type(c, explicit_ret) {
				emit_diag(
					c,
					file_id,
					ast.ts_type_span(fn.return_type),
					diag.DIAG_T_ASYNC_RETURN_NOT_PROMISE,
					"async_return_not_promise",
					"Promise<T>",
					type_string(c, explicit_ret),
				)
			}
		}
	}
	if fn.body == nil {
		return
	}
	if !is_method && c.diags != nil && !_should_suppress_diags_for_file(c, file_id) {
		_check_function_overloads_compat(c, file_id, fn)
	}
	is_gen := .Generator in fn.flags
	if explicit_ret == ct.TYPE_NONE && is_gen {
		returns, _ := make([dynamic]ct.Type_Id, 0, 4, c.heap_alloc)
		defer delete(returns)
		_check_function_body(c, file_id, fn, explicit_ret, ctor_class_sym, is_method, &returns, is_getter)
		raw_ret := ct.TYPE_VOID
		if len(returns) > 0 {
			u, _ := ct.make_union(&c.store, returns[:])
			raw_ret = widen_fresh_type(c, u)
		}
		gen_t := _infer_generator_return_type(c, file_id, fn.body.statements, raw_ret, .Async in fn.flags, ct.TYPE_NONE)
		_patch_inferred_generator_symbol_return(c, file_id, fn, gen_t, is_method)
		return
	}
	_check_function_body(c, file_id, fn, explicit_ret, ctor_class_sym, is_method, nil, is_getter)
}

@(private = "file")
_patch_inferred_generator_symbol_return :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	fn: ^ast.Function_Node,
	gen_t: ct.Type_Id,
	is_method: bool,
) {
	if fn == nil || gen_t == ct.TYPE_NONE || gen_t == ct.TYPE_ERROR {
		return
	}
	sym_id := _node_symbol(c, file_id, fn.id)
	if sym_id == binder.SYMBOL_ID_NONE && is_method {
		f := binder.get_file(c.pb, file_id)
		if f != nil && int(fn.id) < len(f.parents) {
			par_id := f.parents[fn.id]
			if par_id != syntax.NODE_ID_NONE {
				sym_id = _node_symbol(c, file_id, par_id)
			}
		}
	}
	if sym_id == binder.SYMBOL_ID_NONE {
		return
	}
	fn_t := get_type_of_symbol(c, sym_id)
	obj := ct.store_object(&c.store, fn_t)
	if obj == nil {
		return
	}
	sigs := ct.object_call_sigs(&c.store, obj)
	for sid in sigs {
		sig := ct.store_signature(&c.store, sid)
		if sig != nil && sig.decl.file == file_id && (sig.decl.node == fn.id || len(sigs) == 1) {
			sig.return_type = gen_t
			break
		}
	}
}

@(private = "package")
_check_function_body :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	fn: ^ast.Function_Node,
	explicit_ret: ct.Type_Id,
	ctor_class_sym: binder.Symbol_Id = binder.SYMBOL_ID_NONE,
	preserve_this: bool = true,
	inferred_returns: ^[dynamic]ct.Type_Id = nil,
	is_getter: bool = false,
) {
	if fn == nil || fn.body == nil {
		return
	}
	is_async := .Async in fn.flags
	is_gen := .Generator in fn.flags

	save_ret := c.cur_return_type
	save_inf := c.cur_inferred_returns
	save_async := c.in_async
	save_gen := c.in_generator
	save_this := c.cur_this_type
	save_non_arrow := c.in_non_arrow_fn
	save_ctor := c.in_constructor_of_class
	save_field_init := c.in_class_field_init

	c.cur_return_type = explicit_ret
	c.cur_inferred_returns = inferred_returns
	c.in_async = is_async
	c.in_generator = is_gen
	c.in_non_arrow_fn = true
	c.in_constructor_of_class = ctor_class_sym
	c.in_class_field_init = false
	if fn.this_param != nil && fn.this_param.type_annotation != nil {
		c.cur_this_type = get_type_from_type_annotation(c, file_id, fn.this_param.type_annotation)
	} else if !preserve_this {
		c.cur_this_type = ct.TYPE_NONE
	}

	_check_stmt_list(c, file_id, fn.body.statements)

	c.cur_return_type = save_ret
	c.cur_inferred_returns = save_inf
	c.in_async = save_async
	c.in_generator = save_gen
	c.cur_this_type = save_this
	c.in_non_arrow_fn = save_non_arrow
	c.in_constructor_of_class = save_ctor
	c.in_class_field_init = save_field_init

	if is_getter || explicit_ret != ct.TYPE_NONE || c.opts.no_implicit_returns {
		_check_missing_return(c, file_id, fn.span, fn.body.statements, explicit_ret, is_async, is_gen, is_getter)
	}
}

@(private = "file")
_check_return_stmt :: proc(c: ^Checker, file_id: binder.File_Id, s: ^ast.Return_Stmt) {
	if s == nil {
		return
	}
	expected := c.cur_return_type
	if c.in_generator && expected != ct.TYPE_NONE {
		expected = _unwrap_generator_return_type(c, expected, c.in_async)
	} else if c.in_async && expected != ct.TYPE_NONE {
		expected = unwrap_awaited_type(c, expected)
	}

	if s.argument == nil {
		if c.cur_inferred_returns != nil {
			_, _ = append(c.cur_inferred_returns, ct.TYPE_UNDEFINED)
			return
		}
		if expected != ct.TYPE_NONE && !_return_allows_void(c, expected) {
			emit_assign_error(c, file_id, s.span, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, ct.TYPE_UNDEFINED, expected, "return_type_mismatch")
		}
		return
	}

	ctx_expected := expected
	if c.in_async && !c.in_generator && expected != ct.TYPE_NONE && expected != ct.TYPE_ANY && expected != ct.TYPE_ERROR &&
		_expr_can_use_promise_like_context(s.argument) {
		// In `async (): Promise<R>`, `return expr` has contextual type `R | PromiseLike<R>`
		// so `return new Promise((resolve) => ...)` infers `T = R` cleanly.
		if pl_t := _make_promise_like_type(c, expected); pl_t != ct.TYPE_NONE {
			ctx_expected, _ = ct.make_union2(&c.store, expected, pl_t)
		}
	}
	arg_t := check_expr(c, file_id, s.argument, ctx_expected)
	if c.cur_inferred_returns != nil {
		_, _ = append(c.cur_inferred_returns, arg_t)
		return
	}
	if expected == ct.TYPE_NONE && c.in_constructor_of_class != binder.SYMBOL_ID_NONE {
		ctor_inst_t := get_declared_type_of_symbol(c, c.in_constructor_of_class)
		if ctor_inst_t != ct.TYPE_NONE && ctor_inst_t != ct.TYPE_ERROR {
			_ = _check_assignable_with_obj_elaboration(c, file_id, s.argument, arg_t, ctor_inst_t, ast.expr_span(s.argument))
		}
		return
	}
	if expected != ct.TYPE_NONE {
		check_t := unwrap_awaited_type(c, arg_t) if c.in_async else arg_t
		if expected == ct.TYPE_VOID {
			// In TS, `return undefined` (and in `async` functions `return Promise<void | undefined>`)
			// is allowed in `void` functions; returning non-undefined/non-void is an error.
			af := ct.store_flags(&c.store, check_t)
			if (af & ct.Type_Flags{.Void, .Undefined, .Any, .Never, .Error_Flag}) == {} &&
				!is_type_assignable_to(c, check_t, expected) {
				emit_assign_error(c, file_id, ast.expr_span(s.argument), diag.DIAG_T_TYPE_NOT_ASSIGNABLE, check_t, expected, "return_type_mismatch")
			}
			return
		}
		_ = _check_assignable_with_obj_elaboration(c, file_id, s.argument, check_t, expected, ast.expr_span(s.argument))
	}
}

@(private = "file", require_results)
_expr_can_use_promise_like_context :: proc "contextless" (expr: ast.Expr) -> bool {
	if expr == nil {
		return false
	}
	#partial switch _ in expr {
	case ^ast.New_Expr,
	     ^ast.Call_Expr,
	     ^ast.Object_Expr,
	     ^ast.Paren_Expr,
	     ^ast.Conditional_Expr,
	     ^ast.Logical_Expr,
	     ^ast.Sequence_Expr,
	     ^ast.Await_Expr,
	     ^ast.Yield_Expr,
	     ^ast.Ts_As_Expr,
	     ^ast.Ts_Type_Assertion,
	     ^ast.Ts_Non_Null_Expr:
		return true
	}
	return false
}

@(private = "package", require_results)
_unwrap_generator_type_arg :: proc(
	c: ^Checker,
	ret_t: ct.Type_Id,
	arg_index: int,
	is_async: bool,
	depth: int = 0,
) -> ct.Type_Id {
	if ret_t == ct.TYPE_NONE || ret_t == ct.TYPE_ANY || ret_t == ct.TYPE_ERROR || depth >= 8 {
		return ret_t
	}
	h := ct.store_header(&c.store, ret_t)
	if h == nil {
		return ret_t
	}
	if h.kind == .Union {
		u := ct.store_union(&c.store, ret_t)
		if u == nil || len(u.types) == 0 {
			return ret_t
		}
		m_stack: [8]ct.Type_Id = ---
		members, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
		defer if m_heap {
			delete(members, c.heap_alloc)
		}
		out_stack: [8]ct.Type_Id = ---
		out, out_heap := _stack_or_heap_alloc(ct.Type_Id, out_stack[:], len(members), c.heap_alloc)
		defer if out_heap {
			delete(out, c.heap_alloc)
		}
		out_len := 0
		any_unwrapped := false
		for m in members {
			um := _unwrap_generator_type_arg(c, m, arg_index, is_async, depth + 1)
			if um != m {
				any_unwrapped = true
				if out_len < len(out) {
					out[out_len] = um
					out_len += 1
				}
			}
		}
		if any_unwrapped && out_len > 0 {
			res, _ := ct.make_union(&c.store, out[:out_len])
			return res
		}
		return ret_t
	}
	if h.kind != .Object {
		return ret_t
	}
	obj := ct.store_object(&c.store, ret_t)
	if obj == nil {
		return ret_t
	}
	if .Reference in h.object_flags {
		name := atom_str(c, obj.name)
		if name == "Generator" || name == "AsyncGenerator" ||
			name == "Iterator" || name == "AsyncIterator" ||
			name == "IterableIterator" || name == "AsyncIterableIterator" ||
			name == "Iterable" || name == "AsyncIterable" {
			targs := ct.object_type_args(&c.store, obj)
			if arg_index < len(targs) {
				tr := targs[arg_index]
				return unwrap_awaited_type(c, tr) if is_async else tr
			}
			return ct.TYPE_ANY
		}
	}
	ensure_object_members_resolved(c, ret_t)
	obj = ct.store_object(&c.store, ret_t)
	base_types := ct.object_base_types(&c.store, obj)
	if obj != nil && len(base_types) > 0 {
		bases_stack: [8]ct.Type_Id = ---
		bases, bases_heap := _stack_or_heap_copy(base_types, bases_stack[:], c.heap_alloc)
		defer if bases_heap {
			delete(bases, c.heap_alloc)
		}
		for bt in bases {
			unwrapped := _unwrap_generator_type_arg(c, bt, arg_index, is_async, depth + 1)
			if unwrapped != bt {
				return unwrapped
			}
		}
	}
	return ret_t
}

@(private = "file", require_results)
_unwrap_generator_return_type :: proc(
	c: ^Checker,
	ret_t: ct.Type_Id,
	is_async: bool,
	depth: int = 0,
) -> ct.Type_Id {
	return _unwrap_generator_type_arg(c, ret_t, 1, is_async, depth)
}

@(private = "package")
_Jsdoc_Param :: struct {
	name:    string,
	type_id: ct.Type_Id,
}

@(private = "package", require_results)
_is_js_file_id :: #force_inline proc "contextless" (c: ^Checker, file_id: binder.File_Id) -> bool {
	if c == nil || c.prog == nil || int(file_id) >= len(c.prog.files) {
		return false
	}
	meta := c.prog.files[file_id]
	return meta.user_data_host == .None && _is_plain_js_path(meta.path)
}

@(private = "package", require_results)
_param_ident_name :: proc "contextless" (pat: ast.Binding_Pattern) -> (string, bool) {
	#partial switch b in pat {
	case ^ast.Binding_Ident:
		if b != nil {
			return b.name, true
		}
	}
	return "", false
}

@(private = "file")
_Jsdoc_Template_Binding :: struct {
	name:    string,
	type_id: ct.Type_Id,
}

@(private = "file", require_results)
_jsdoc_is_ident_char :: #force_inline proc "contextless" (b: u8) -> bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '_' || b == '$'
}

@(private = "file", require_results)
_find_leading_jsdoc_body :: proc "contextless" (src: string, decl_start: u32) -> (string, bool) {
	pos := int(decl_start)
	if pos > len(src) {
		pos = len(src)
	}
	// Walk back over whitespace and optional `export` / `default` / `async` / `declare` modifiers.
	for _ in 0 ..< 5 {
		for pos > 0 && (src[pos - 1] == ' ' || src[pos - 1] == '\t' || src[pos - 1] == '\n' || src[pos - 1] == '\r') {
			pos -= 1
		}
		if pos >= 7 && src[pos - 7:pos] == "default" && (pos == 7 || !_jsdoc_is_ident_char(src[pos - 8])) {
			pos -= 7
			continue
		}
		if pos >= 7 && src[pos - 7:pos] == "declare" && (pos == 7 || !_jsdoc_is_ident_char(src[pos - 8])) {
			pos -= 7
			continue
		}
		if pos >= 6 && src[pos - 6:pos] == "export" && (pos == 6 || !_jsdoc_is_ident_char(src[pos - 7])) {
			pos -= 6
			continue
		}
		if pos >= 5 && src[pos - 5:pos] == "async" && (pos == 5 || !_jsdoc_is_ident_char(src[pos - 6])) {
			pos -= 5
			continue
		}
		break
	}
	for pos > 0 && (src[pos - 1] == ' ' || src[pos - 1] == '\t' || src[pos - 1] == '\n' || src[pos - 1] == '\r') {
		pos -= 1
	}
	if pos < 5 || src[pos - 2:pos] != "*/" {
		return "", false
	}
	open := pos - 2
	for open >= 3 {
		if src[open - 3:open] == "/**" {
			open -= 3
			break
		}
		if open >= 2 && src[open - 2:open] == "*/" {
			return "", false
		}
		open -= 1
	}
	if open + 3 > pos || src[open:open + 3] != "/**" {
		return "", false
	}
	return src[open + 3:pos - 2], true
}

@(private = "file", require_results)
_jsdoc_read_braced_type :: proc "contextless" (doc: string, start_idx: int) -> (type_raw: string, next_idx: int, ok: bool) {
	i := start_idx
	for i < len(doc) && (doc[i] == ' ' || doc[i] == '\t') {
		i += 1
	}
	if i >= len(doc) || doc[i] != '{' {
		return "", start_idx, false
	}
	depth := 0
	tstart := i + 1
	for i < len(doc) {
		if doc[i] == '{' {
			depth += 1
		} else if doc[i] == '}' {
			depth -= 1
			if depth == 0 {
				return doc[tstart:i], i + 1, true
			}
		}
		i += 1
	}
	return "", start_idx, false
}

@(private = "file", require_results)
_jsdoc_has_matching_outer_delims :: proc "contextless" (s: string, open_ch, close_ch: u8) -> bool {
	if len(s) < 2 || s[0] != open_ch || s[len(s) - 1] != close_ch {
		return false
	}
	depth := 0
	for i in 0 ..< len(s) {
		if s[i] == open_ch {
			depth += 1
		} else if s[i] == close_ch {
			depth -= 1
			if depth == 0 && i < len(s) - 1 {
				return false
			}
		}
	}
	return depth == 0
}

@(private = "file", require_results)
_jsdoc_find_top_level_byte :: proc "contextless" (s: string, needle: u8) -> int {
	brace, angle, paren, brack := 0, 0, 0, 0
	in_quote: u8 = 0
	for i in 0 ..< len(s) {
		ch := s[i]
		if in_quote != 0 {
			if ch == '\\' {
				continue
			}
			if ch == in_quote {
				in_quote = 0
			}
			continue
		}
		if ch == '\'' || ch == '"' {
			in_quote = ch
			continue
		}
		if brace == 0 && angle == 0 && paren == 0 && brack == 0 && ch == needle {
			return i
		}
		switch ch {
		case '{': brace += 1
		case '}': if brace > 0 { brace -= 1 }
		case '<': angle += 1
		case '>': if angle > 0 { angle -= 1 }
		case '(': paren += 1
		case ')': if paren > 0 { paren -= 1 }
		case '[': brack += 1
		case ']': if brack > 0 { brack -= 1 }
		}
	}
	return -1
}

@(private = "file", require_results)
_resolve_jsdoc_object_literal :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	inner: string,
	tparams: []_Jsdoc_Template_Binding,
	depth: int,
) -> ct.Type_Id {
	obj_id, err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	if err != nil {
		return ct.TYPE_NONE
	}
	pos := 0
	for pos < len(inner) {
		// Skip separators, whitespace, and leading JSDoc `*` stars.
		for pos < len(inner) && (inner[pos] == ' ' || inner[pos] == '\t' || inner[pos] == '\n' || inner[pos] == '\r' || inner[pos] == ',' || inner[pos] == ';' || inner[pos] == '*') {
			pos += 1
		}
		if pos >= len(inner) {
			break
		}
		// Find end of this member at nesting depth 0 (`,` or `;` or newline).
		brace, angle, paren, brack := 0, 0, 0, 0
		end := pos
		for end < len(inner) {
			ch := inner[end]
			if brace == 0 && angle == 0 && paren == 0 && brack == 0 && (ch == ',' || ch == ';') {
				break
			}
			switch ch {
			case '{': brace += 1
			case '}': if brace > 0 { brace -= 1 }
			case '<': angle += 1
			case '>': if angle > 0 { angle -= 1 }
			case '(': paren += 1
			case ')': if paren > 0 { paren -= 1 }
			case '[': brack += 1
			case ']': if brack > 0 { brack -= 1 }
			}
			end += 1
		}
		member := strings.trim_space(inner[pos:end])
		pos = end + 1
		if len(member) == 0 {
			continue
		}
		colon := _jsdoc_find_top_level_byte(member, ':')
		if colon < 0 {
			continue
		}
		lhs := strings.trim_space(member[:colon])
		rhs := strings.trim_space(member[colon + 1:])
		flags := ct.Prop_Flags{}
		if strings.has_prefix(lhs, "readonly ") {
			flags += {.Readonly}
			lhs = strings.trim_space(lhs[len("readonly "):])
		}
		if len(lhs) > 0 && lhs[len(lhs) - 1] == '?' {
			flags += {.Optional}
			lhs = strings.trim_space(lhs[:len(lhs) - 1])
		}
		if len(lhs) >= 2 && ((lhs[0] == '\'' && lhs[len(lhs) - 1] == '\'') || (lhs[0] == '"' && lhs[len(lhs) - 1] == '"')) {
			lhs = lhs[1:len(lhs) - 1]
		}
		if len(lhs) == 0 {
			continue
		}
		pt := _resolve_jsdoc_type_expr(c, file_id, rhs, tparams, depth + 1)
		if pt == ct.TYPE_NONE {
			pt = ct.TYPE_ANY
		}
		_ = ct.object_add_prop(&c.store, obj_id, ct.Prop_Info{
			name    = intern_str(c, lhs),
			type_id = pt,
			flags   = flags,
		})
	}
	return obj_id
}

// Scan `f.sf.text` for a JSDoc `@typedef {Type} Name` (or `@typedef {Object} Name` with `@property` tags).
@(private = "file", require_results)
_lookup_jsdoc_typedef :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	target_name: string,
	depth: int,
) -> ct.Type_Id {
	if depth >= 8 || len(target_name) == 0 {
		return ct.TYPE_NONE
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || f.sf == nil {
		return ct.TYPE_NONE
	}
	src := f.sf.text
	scan := 0
	for scan < len(src) {
		rel := strings.index(src[scan:], "@typedef")
		if rel < 0 {
			break
		}
		td_pos := scan + rel
		scan = td_pos + len("@typedef")
		// Ensure `@typedef` is followed by whitespace or `{`.
		if scan < len(src) && _jsdoc_is_ident_char(src[scan]) {
			continue
		}
		// Find enclosing JSDoc `*/` so we only inspect this comment block.
		close_rel := strings.index(src[scan:], "*/")
		if close_rel < 0 {
			break
		}
		block := src[scan:scan + close_rel]
		cur := 0
		type_raw, next_i, has_braced := _jsdoc_read_braced_type(block, cur)
		if has_braced {
			cur = next_i
		}
		for cur < len(block) && (block[cur] == ' ' || block[cur] == '\t') {
			cur += 1
		}
		nstart := cur
		for cur < len(block) && _jsdoc_is_ident_char(block[cur]) {
			cur += 1
		}
		td_name := block[nstart:cur]
		if td_name != target_name {
			continue
		}

		// Check whether this `@typedef` block defines `@property` / `@prop` tags.
		has_props := strings.contains(block[cur:], "@property") || strings.contains(block[cur:], "@prop")
		if has_props {
			obj_id, err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
			if err != nil {
				return ct.TYPE_NONE
			}
			pi := cur
			for pi < len(block) {
				if block[pi] != '@' {
					pi += 1
					continue
				}
				tstart := pi + 1
				tj := tstart
				for tj < len(block) && ((block[tj] >= 'a' && block[tj] <= 'z') || (block[tj] >= 'A' && block[tj] <= 'Z')) {
					tj += 1
				}
				ptag := block[tstart:tj]
				pi = tj
				if ptag != "property" && ptag != "prop" {
					continue
				}
				ptype_raw, pnext, p_ok := _jsdoc_read_braced_type(block, pi)
				if !p_ok {
					continue
				}
				pi = pnext
				for pi < len(block) && (block[pi] == ' ' || block[pi] == '\t') {
					pi += 1
				}
				pflags := ct.Prop_Flags{}
				if pi < len(block) && block[pi] == '[' {
					pflags += {.Optional}
					pi += 1
				}
				pn_start := pi
				for pi < len(block) && _jsdoc_is_ident_char(block[pi]) {
					pi += 1
				}
				pname := block[pn_start:pi]
				if len(pname) == 0 {
					continue
				}
				pt := _resolve_jsdoc_type_expr(c, file_id, ptype_raw, nil, depth + 1)
				if pt == ct.TYPE_NONE {
					pt = ct.TYPE_ANY
				}
				_ = ct.object_add_prop(&c.store, obj_id, ct.Prop_Info{
					name    = intern_str(c, pname),
					type_id = pt,
					flags   = pflags,
				})
			}
			return obj_id
		}

		if has_braced {
			return _resolve_jsdoc_type_expr(c, file_id, type_raw, nil, depth + 1)
		}
		return ct.TYPE_ANY
	}
	return ct.TYPE_NONE
}

@(private = "file", require_results)
_resolve_jsdoc_type_expr :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	raw: string,
	tparams: []_Jsdoc_Template_Binding = nil,
	depth: int = 0,
) -> ct.Type_Id {
	if depth >= 8 {
		return ct.TYPE_ANY
	}
	s := strings.trim_space(raw)
	if len(s) == 0 {
		return ct.TYPE_NONE
	}
	for _jsdoc_has_matching_outer_delims(s, '(', ')') {
		s = strings.trim_space(s[1:len(s) - 1])
	}
	if len(s) == 0 {
		return ct.TYPE_NONE
	}

	// Trailing `=` marks an optional Closure/JSDoc type (`number=` -> `number | undefined`).
	if s[len(s) - 1] == '=' {
		inner := _resolve_jsdoc_type_expr(c, file_id, s[:len(s) - 1], tparams, depth + 1)
		if inner != ct.TYPE_NONE {
			u, _ := ct.make_union2(&c.store, inner, ct.TYPE_UNDEFINED)
			return u
		}
		return ct.TYPE_NONE
	}
	// Leading `?` nullable / `!` non-null Closure modifiers.
	if s[0] == '?' && len(s) > 1 {
		inner := _resolve_jsdoc_type_expr(c, file_id, s[1:], tparams, depth + 1)
		if inner != ct.TYPE_NONE {
			u, _ := ct.make_union2(&c.store, inner, ct.TYPE_NULL)
			return u
		}
		return ct.TYPE_NONE
	}
	if s[0] == '!' && len(s) > 1 {
		return _resolve_jsdoc_type_expr(c, file_id, s[1:], tparams, depth + 1)
	}

	// Top-level union split `A | B`.
	if bar := _jsdoc_find_top_level_byte(s, '|'); bar >= 0 {
		parts: [16]ct.Type_Id
		n := 0
		rest := s
		for len(rest) > 0 && n < len(parts) {
			idx := _jsdoc_find_top_level_byte(rest, '|')
			seg := rest if idx < 0 else rest[:idx]
			rest = "" if idx < 0 else rest[idx + 1:]
			t := _resolve_jsdoc_type_expr(c, file_id, seg, tparams, depth + 1)
			if t == ct.TYPE_NONE {
				return ct.TYPE_NONE
			}
			parts[n] = t
			n += 1
		}
		if n > 0 {
			u, _ := ct.make_union(&c.store, parts[:n])
			return u
		}
	}

	// Top-level intersection split `A & B`.
	if amp := _jsdoc_find_top_level_byte(s, '&'); amp >= 0 {
		parts: [16]ct.Type_Id
		n := 0
		rest := s
		for len(rest) > 0 && n < len(parts) {
			idx := _jsdoc_find_top_level_byte(rest, '&')
			seg := rest if idx < 0 else rest[:idx]
			rest = "" if idx < 0 else rest[idx + 1:]
			t := _resolve_jsdoc_type_expr(c, file_id, seg, tparams, depth + 1)
			if t == ct.TYPE_NONE {
				return ct.TYPE_NONE
			}
			parts[n] = t
			n += 1
		}
		if n > 0 {
			inter, _ := ct.make_intersection(&c.store, parts[:n])
			return inter
		}
	}

	// Trailing array shorthand `T[]`.
	if strings.has_suffix(s, "[]") {
		elem := _resolve_jsdoc_type_expr(c, file_id, s[:len(s) - 2], tparams, depth + 1)
		if elem != ct.TYPE_NONE {
			return make_array_type(c, elem, false)
		}
	}

	// Inline object type literal `{ id: number, name: string }`.
	if _jsdoc_has_matching_outer_delims(s, '{', '}') {
		return _resolve_jsdoc_object_literal(c, file_id, s[1:len(s) - 1], tparams, depth + 1)
	}

	// String literal types `'foo'` / `"foo"`.
	if len(s) >= 2 && ((s[0] == '\'' && s[len(s) - 1] == '\'') || (s[0] == '"' && s[len(s) - 1] == '"')) {
		inner := s[1:len(s) - 1]
		lit, _ := ct.make_string_literal(&c.store, intern_str(c, inner), inner)
		return lit
	}

	// Generic type reference `Name<A, B>` (e.g. `Array<number>`, `Promise<string>`, `Record<string, number>`).
	if lt := strings.index_byte(s, '<'); lt > 0 && s[len(s) - 1] == '>' {
		base_name := strings.trim_space(s[:lt])
		args_raw := s[lt + 1:len(s) - 1]
		arg_ids: [8]ct.Type_Id
		arg_n := 0
		rest := args_raw
		for len(rest) > 0 && arg_n < len(arg_ids) {
			comma := _jsdoc_find_top_level_byte(rest, ',')
			seg := rest if comma < 0 else rest[:comma]
			rest = "" if comma < 0 else rest[comma + 1:]
			at := _resolve_jsdoc_type_expr(c, file_id, seg, tparams, depth + 1)
			if at == ct.TYPE_NONE {
				at = ct.TYPE_ANY
			}
			arg_ids[arg_n] = at
			arg_n += 1
		}
		if base_name == "Array" && arg_n == 1 {
			return make_array_type(c, arg_ids[0], false)
		}
		if base_name == "ReadonlyArray" && arg_n == 1 {
			return make_array_type(c, arg_ids[0], true)
		}
		if base_name == "Promise" && arg_n == 1 {
			return make_promise_type(c, arg_ids[0])
		}
		if atom, ok := lookup_pb_atom(c, base_name); ok {
			if sym_id, found := binder.symbol_table_pool_get(&c.pb.tables, c.pb.globals, atom); found {
				base_t := get_declared_type_of_symbol(c, sym_id)
				if base_t != ct.TYPE_NONE && arg_n > 0 {
					inst, _ := ct.make_type_reference(&c.store, base_t, arg_ids[:arg_n])
					return inst
				}
			}
		}
	}

	// Active `@template` type parameters on the enclosing JSDoc block.
	for tp in tparams {
		if tp.name == s {
			return tp.type_id
		}
	}

	switch s {
	case "string":
		return ct.TYPE_STRING
	case "number":
		return ct.TYPE_NUMBER
	case "boolean":
		return ct.TYPE_BOOLEAN
	case "bigint":
		return ct.TYPE_BIGINT
	case "symbol":
		return ct.TYPE_ES_SYMBOL
	case "void":
		return ct.TYPE_VOID
	case "undefined":
		return ct.TYPE_UNDEFINED
	case "null":
		return ct.TYPE_NULL
	case "any", "*", "?":
		return ct.TYPE_ANY
	case "unknown":
		return ct.TYPE_UNKNOWN
	case "never":
		return ct.TYPE_NEVER
	case "object", "Object":
		return ct.TYPE_NON_PRIMITIVE_OBJECT
	case "true":
		return ct.TYPE_TRUE
	case "false":
		return ct.TYPE_FALSE
	}

	if atom, ok := lookup_pb_atom(c, s); ok {
		if f := binder.get_file(c.pb, file_id); f != nil && f.program != nil {
			if local_sym := binder.resolve_name(c.pb, file_id, f.program.id, atom, binder.SYMBOL_TYPE_MASK | {.Class}); local_sym != binder.SYMBOL_ID_NONE {
				return get_declared_type_of_symbol(c, local_sym)
			}
		}
		if sym_id, found := binder.symbol_table_pool_get(&c.pb.tables, c.pb.globals, atom); found {
			return get_declared_type_of_symbol(c, sym_id)
		}
	}

	// File-local `@typedef` lookup.
	return _lookup_jsdoc_typedef(c, file_id, s, depth + 1)
}

// Parse leading JSDoc `/** @type {Type} */` immediately preceding a JS variable declaration.
@(private = "file", require_results)
_lookup_jsdoc_var_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	vd_start: u32,
) -> ct.Type_Id {
	f := binder.get_file(c.pb, file_id)
	if f == nil || f.sf == nil {
		return ct.TYPE_NONE
	}
	doc, has_doc := _find_leading_jsdoc_body(f.sf.text, vd_start)
	if !has_doc {
		return ct.TYPE_NONE
	}
	i := 0
	for i < len(doc) {
		if doc[i] != '@' {
			i += 1
			continue
		}
		tstart := i + 1
		j := tstart
		for j < len(doc) && ((doc[j] >= 'a' && doc[j] <= 'z') || (doc[j] >= 'A' && doc[j] <= 'Z')) {
			j += 1
		}
		tag := doc[tstart:j]
		i = j
		if tag != "type" {
			continue
		}
		if type_raw, next_i, ok := _jsdoc_read_braced_type(doc, i); ok {
			i = next_i
			return _resolve_jsdoc_type_expr(c, file_id, type_raw, nil, 0)
		}
	}
	return ct.TYPE_NONE
}

// Parse leading JSDoc `@template`, `@param {Type} name`, and `@returns {Type}` immediately
// preceding `fn_start` in plain `.js` files (never called on `.ts`/`.tsx`/`.svelte`/`.astro`).
@(private = "package", require_results)
_lookup_jsdoc_fn_types :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	fn_start: u32,
	out_params: []_Jsdoc_Param,
) -> (
	param_count: int,
	ret_type: ct.Type_Id,
) {
	ret_type = ct.TYPE_NONE
	f := binder.get_file(c.pb, file_id)
	if f == nil || f.sf == nil {
		return 0, ct.TYPE_NONE
	}
	doc, has_doc := _find_leading_jsdoc_body(f.sf.text, fn_start)
	if !has_doc {
		return 0, ct.TYPE_NONE
	}

	// Pass 1: collect `@template [ {Constraint} ] T, U` type parameter declarations.
	tpl_buf: [8]_Jsdoc_Template_Binding
	tpl_count := 0
	{
		i := 0
		for i < len(doc) {
			if doc[i] != '@' {
				i += 1
				continue
			}
			tstart := i + 1
			j := tstart
			for j < len(doc) && ((doc[j] >= 'a' && doc[j] <= 'z') || (doc[j] >= 'A' && doc[j] <= 'Z')) {
				j += 1
			}
			tag := doc[tstart:j]
			i = j
			if tag != "template" {
				continue
			}
			constraint_t := ct.TYPE_NONE
			if c_raw, next_i, has_c := _jsdoc_read_braced_type(doc, i); has_c {
				i = next_i
				constraint_t = _resolve_jsdoc_type_expr(c, file_id, c_raw, tpl_buf[:tpl_count], 0)
			}
			// Read comma-separated template parameter identifiers up to end-of-line or next `@`.
			for i < len(doc) && doc[i] != '\n' && doc[i] != '\r' && doc[i] != '@' {
				for i < len(doc) && (doc[i] == ' ' || doc[i] == '\t' || doc[i] == ',') {
					i += 1
				}
				if i >= len(doc) || doc[i] == '\n' || doc[i] == '\r' || doc[i] == '@' {
					break
				}
				nstart := i
				for i < len(doc) && _jsdoc_is_ident_char(doc[i]) {
					i += 1
				}
				tp_name := doc[nstart:i]
				if len(tp_name) == 0 {
					break
				}
				if tpl_count < len(tpl_buf) {
					if tp_id, tp_err := ct.make_type_param(&c.store, binder.SYMBOL_ID_NONE, intern_str(c, tp_name), constraint_t, ct.TYPE_NONE, false, false); tp_err == nil {
						tpl_buf[tpl_count] = _Jsdoc_Template_Binding{name = tp_name, type_id = tp_id}
						tpl_count += 1
					}
				}
			}
		}
	}

	// If called immediately after `_build_signature_from_parts` for this JS function (e.g. from
	// `symbols.odin:_build_function_node_signature`), attach the `@template` type parameters
	// directly onto that signature so call-site generic inference works end-to-end.
	if tpl_count > 0 && ct.store_sig_count(&c.store) > 1 {
		last_sig := ct.store_signature(&c.store, ct.Sig_Id(ct.store_sig_count(&c.store) - 1))
		if last_sig != nil && len(last_sig.type_params) == 0 && last_sig.decl.file == file_id &&
			last_sig.decl.node != syntax.NODE_ID_NONE && int(last_sig.decl.node) < len(f.nodes) {
			if fn_node, is_fn := f.nodes[last_sig.decl.node].(^ast.Function_Node); is_fn && fn_node != nil && fn_node.span.start == fn_start {
				if tp_slice, alloc_err := make([]ct.Type_Id, tpl_count, c.store.arena_alloc); alloc_err == nil {
					for ti in 0 ..< tpl_count {
						tp_slice[ti] = tpl_buf[ti].type_id
					}
					last_sig.type_params = tp_slice
				}
			}
		}
	}

	// Pass 2: scan `@param {T} name` and `@returns {T}` / `@return {T}` tags.
	tparams := tpl_buf[:tpl_count]
	i := 0
	for i < len(doc) {
		if doc[i] != '@' {
			i += 1
			continue
		}
		tag_start := i + 1
		j := tag_start
		for j < len(doc) && ((doc[j] >= 'a' && doc[j] <= 'z') || (doc[j] >= 'A' && doc[j] <= 'Z')) {
			j += 1
		}
		tag := doc[tag_start:j]
		i = j
		if tag != "param" && tag != "returns" && tag != "return" {
			continue
		}
		type_raw, next_i, ok_braced := _jsdoc_read_braced_type(doc, i)
		if !ok_braced {
			continue
		}
		i = next_i
		resolved := _resolve_jsdoc_type_expr(c, file_id, type_raw, tparams, 0)
		if resolved == ct.TYPE_NONE {
			continue
		}
		if tag == "returns" || tag == "return" {
			ret_type = resolved
			continue
		}
		// `@param`: read identifier (or `[name]`).
		for i < len(doc) && (doc[i] == ' ' || doc[i] == '\t') {
			i += 1
		}
		if i < len(doc) && doc[i] == '[' {
			i += 1
		}
		nstart := i
		for i < len(doc) && _jsdoc_is_ident_char(doc[i]) {
			i += 1
		}
		pname := doc[nstart:i]
		if len(pname) > 0 && param_count < len(out_params) {
			out_params[param_count] = _Jsdoc_Param{name = pname, type_id = resolved}
			param_count += 1
		}
	}
	return param_count, ret_type
}

@(private = "package")
_check_missing_return :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	span: sp.Span,
	stmts: []ast.Stmt,
	return_type: ct.Type_Id,
	is_async: bool,
	is_gen: bool = false,
	is_getter: bool = false,
) {
	if is_getter {
		if !stmt_list_terminates_with_flow(c, file_id, stmts) {
			emit_diag(
				c,
				file_id,
				span,
				diag.DIAG_T_RETURN_MISSING,
				"getter_must_return",
				"return value",
				"implicit end of getter",
			)
		}
		return
	}
	eff_ret := return_type
	if is_gen && eff_ret != ct.TYPE_NONE {
		if gen_ret, found_gen := _try_unwrap_generator_type_arg(c, eff_ret, 1, is_async); found_gen {
			eff_ret = gen_ret
		} else {
			// Generator return types such as `{}`, `Object`, `Iterable<T>`, or `unknown` do not
			// constrain `TReturn` to a non-void value (matching tsgo `unwrapReturnType`).
			eff_ret = ct.TYPE_VOID
		}
	} else if is_async && eff_ret != ct.TYPE_NONE {
		eff_ret = unwrap_awaited_type(c, eff_ret)
	}
	needs_return := return_type != ct.TYPE_NONE && !_return_allows_void(c, eff_ret)
	if needs_return && !c.opts.strict_null_checks && !c.opts.no_implicit_returns {
		// Under `!strictNullChecks` (without `noImplicitReturns`), TS2355 only fires when a
		// function has zero explicit return statements; conditional returns do not trigger TS2366.
		if _stmts_have_any_return(stmts) {
			return
		}
	}
	if !needs_return && c.opts.no_implicit_returns {
		// TS7030: Not all code paths return a value.
		// Skip `: any`, `: void`, `: undefined`, `: error` (preserves Astro lowered `(): any {}`).
		ef := ct.store_flags(&c.store, eff_ret) if eff_ret != ct.TYPE_NONE else ct.Type_Flags{}
		if (ef & ct.Type_Flags{.Void, .Any, .Undefined, .Error_Flag}) == {} {
			if _stmts_have_value_return(stmts) {
				needs_return = true
			}
		}
	}
	if !needs_return {
		return
	}
	if !stmt_list_terminates_with_flow(c, file_id, stmts) {
		exp_str := type_string(c, return_type) if return_type != ct.TYPE_NONE else "return value"
		emit_diag(
			c,
			file_id,
			span,
			diag.DIAG_T_RETURN_MISSING,
			"return_missing",
			exp_str,
			"implicit end of function",
		)
	}
}

@(private = "file", require_results)
_stmts_have_value_return :: proc(stmts: []ast.Stmt) -> bool {
	for s in stmts {
		if _stmt_has_value_return(s) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_stmt_has_value_return :: proc(stmt: ast.Stmt) -> bool {
	if stmt == nil {
		return false
	}
	#partial switch s in stmt {
	case ^ast.Return_Stmt:
		return s != nil && s.argument != nil
	case ^ast.Block_Stmt:
		return s != nil && _stmts_have_value_return(s.body)
	case ^ast.If_Stmt:
		return s != nil && (_stmt_has_value_return(s.consequent) || _stmt_has_value_return(s.alternate))
	case ^ast.While_Stmt:
		return s != nil && _stmt_has_value_return(s.body)
	case ^ast.Do_While_Stmt:
		return s != nil && _stmt_has_value_return(s.body)
	case ^ast.For_Stmt:
		return s != nil && _stmt_has_value_return(s.body)
	case ^ast.For_In_Stmt:
		return s != nil && _stmt_has_value_return(s.body)
	case ^ast.For_Of_Stmt:
		return s != nil && _stmt_has_value_return(s.body)
	case ^ast.Labeled_Stmt:
		return s != nil && _stmt_has_value_return(s.body)
	case ^ast.With_Stmt:
		return s != nil && _stmt_has_value_return(s.body)
	case ^ast.Switch_Stmt:
		if s == nil {
			return false
		}
		for cs in s.cases {
			if cs != nil && _stmts_have_value_return(cs.consequent) {
				return true
			}
		}
	case ^ast.Try_Stmt:
		if s == nil {
			return false
		}
		if s.block != nil && _stmts_have_value_return(s.block.body) {
			return true
		}
		if s.handler != nil && s.handler.body != nil && _stmts_have_value_return(s.handler.body.body) {
			return true
		}
		if s.finalizer != nil && _stmts_have_value_return(s.finalizer.body) {
			return true
		}
	}
	return false
}

// TS2677: A type predicate's type must be assignable to its parameter's type.
@(private = "file")
_check_type_predicate_assignability :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	fn: ^ast.Function_Node,
	tp: ^ast.Ts_Type_Predicate,
) {
	if c.diags == nil || _should_suppress_diags_for_file(c, file_id) || tp == nil || tp.type_annotation == nil {
		return
	}
	pred_t := get_type_from_type_annotation(c, file_id, tp.type_annotation)
	if pred_t == ct.TYPE_NONE || pred_t == ct.TYPE_ERROR {
		return
	}

	param_t := ct.TYPE_NONE
	switch pn in tp.parameter_name {
	case ^ast.Ts_This_Type:
		// TypeScript deliberately skips TS2677 assignability checks for `this is X` and
		// `asserts this is X` (e.g. `hasValue(): this is { value: T }` on `class Box<T>`),
		// because narrowing intersects `this` with `X` at call sites.
		return
	case ^ast.Ident_Name:
		if pn != nil && fn.params != nil {
			for &p in fn.params.items {
				if bi, ok := p.pattern.(^ast.Binding_Ident); ok && bi != nil && bi.name == pn.name {
					if sym_id := _node_symbol(c, file_id, p.id); sym_id != binder.SYMBOL_ID_NONE && int(sym_id) < len(c.symbol_types) && c.symbol_types[sym_id] != ct.TYPE_NONE {
						param_t = c.symbol_types[sym_id]
					} else {
						param_t = get_type_from_type_annotation(c, file_id, p.type_annotation)
					}
					break
				}
			}
		}
	}
	if param_t == ct.TYPE_NONE || param_t == ct.TYPE_ERROR {
		return
	}
	if !is_type_assignable_to(c, pred_t, param_t) {
		emit_assign_error(c, file_id, tp.span, diag.DIAG_T_TYPE_PREDICATE_ASSIGN, pred_t, param_t, "type_predicate_not_assignable")
	}
}

// TS1064: The return type of an async function or method must be the global `Promise<T>` type.
@(private = "file", require_results)
_is_valid_async_return_type :: proc(c: ^Checker, t: ct.Type_Id, depth: int = 0) -> bool {
	if t == ct.TYPE_NONE || t == ct.TYPE_ERROR || depth >= 8 {
		return true
	}
	_ensure_globals_cached(c)
	if c.global_promise_sym == binder.SYMBOL_ID_NONE {
		return true
	}
	h := ct.store_header(&c.store, t)
	if h == nil {
		return true
	}
	#partial switch h.kind {
	case .Object:
		return h.symbol == c.global_promise_sym ||
			(c.global_promise_like_sym != binder.SYMBOL_ID_NONE && h.symbol == c.global_promise_like_sym)
	case .Type_Parameter:
		if con := get_type_param_constraint(c, t); con != ct.TYPE_NONE {
			return _is_valid_async_return_type(c, con, depth + 1)
		}
		return false
	case .Union:
		u := ct.store_union(&c.store, t)
		if u == nil || len(u.types) == 0 {
			return false
		}
		for m in u.types {
			if !_is_valid_async_return_type(c, m, depth + 1) {
				return false
			}
		}
		return true
	case .Intersection:
		inter := ct.store_intersection(&c.store, t)
		if inter == nil {
			return false
		}
		for m in inter.types {
			if _is_valid_async_return_type(c, m, depth + 1) {
				return true
			}
		}
		return false
	}
	return false
}

@(private = "file", require_results)
_erase_sig_type_params_to_any :: proc(c: ^Checker, sig_id: ct.Sig_Id) -> ct.Sig_Id {
	sig := ct.store_signature(&c.store, sig_id)
	if sig == nil || len(sig.type_params) == 0 {
		return sig_id
	}
	tp_stack: [8]ct.Type_Id = ---
	tps, tp_heap := _stack_or_heap_copy(sig.type_params, tp_stack[:], c.heap_alloc)
	defer if tp_heap {
		delete(tps, c.heap_alloc)
	}
	any_stack: [8]ct.Type_Id = ---
	anys, any_heap := _stack_or_heap_alloc(ct.Type_Id, any_stack[:], len(tps), c.heap_alloc)
	defer if any_heap {
		delete(anys, c.heap_alloc)
	}
	for i in 0 ..< len(anys) {
		anys[i] = ct.TYPE_ANY
	}
	mapper, m_err := ct.make_array_mapper(&c.store, tps, anys)
	if m_err != nil || mapper == ct.MAPPER_ID_NONE {
		return sig_id
	}
	return instantiate_signature(c, sig_id, mapper, true)
}

// TS2394: Verify every preceding overload signature is compatible with the implementation signature.
@(private = "file")
_check_function_overloads_compat :: proc(c: ^Checker, file_id: binder.File_Id, fn: ^ast.Function_Node) {
	fn_sym := _node_symbol(c, file_id, fn.id)
	if fn_sym == binder.SYMBOL_ID_NONE {
		return
	}
	canon_sym := binder.get_canonical_symbol(c.pb, fn_sym)
	sym := binder.get_symbol(c.pb, canon_sym)
	if sym == nil || !binder.symbol_has_multiple_decls(sym) {
		return
	}

	has_overloads := false
	it1 := binder.symbol_decl_iter(c.pb, sym)
	for ref in binder.symbol_decl_next(&it1) {
		f := binder.get_file(c.pb, ref.file)
		if f == nil || int(ref.node) >= len(f.nodes) {
			continue
		}
		if ov, ok := f.nodes[ref.node].(^ast.Function_Node); ok && ov != nil && ov.body == nil {
			has_overloads = true
			break
		}
	}
	if !has_overloads {
		return
	}

	impl_sig := _build_function_node_signature(c, file_id, fn, false)
	if _is_catchall_impl_sig(c, impl_sig) {
		return
	}
	erased_impl := ct.SIG_ID_NONE

	// Reuse pre-built overload signatures from the function symbol's call_sigs when available.
	fn_t := get_type_of_symbol(c, canon_sym)
	prebuilt_sigs: []ct.Sig_Id
	if fn_obj := ct.store_object(&c.store, fn_t); fn_obj != nil {
		prebuilt_sigs = ct.object_call_sigs(&c.store, fn_obj)
	}

	it2 := binder.symbol_decl_iter(c.pb, sym)
	for ref in binder.symbol_decl_next(&it2) {
		f := binder.get_file(c.pb, ref.file)
		if f == nil || int(ref.node) >= len(f.nodes) {
			continue
		}
		ov, ok := f.nodes[ref.node].(^ast.Function_Node)
		if !ok || ov == nil || ov.body != nil {
			continue
		}
		ov_sig := _find_prebuilt_sig_for_node(c, prebuilt_sigs, ref.file, ov.id)
		if ov_sig == ct.SIG_ID_NONE {
			ov_sig = _build_function_node_signature(c, ref.file, ov, false)
		}
		if !_is_impl_compatible_with_overload(c, impl_sig, ov_sig, false, false, &erased_impl) {
			err_span := ov.span if ref.file == file_id else fn.span
			emit_diag(c, file_id, err_span, diag.DIAG_T_OVERLOAD_INCOMPATIBLE, "overload_incompatible")
			break
		}
	}
}

@(private = "file", require_results)
_return_allows_void :: proc(c: ^Checker, t: ct.Type_Id) -> bool {
	if t == ct.TYPE_NONE {
		return true
	}
	f := ct.store_flags(&c.store, t)
	if (f & ct.Type_Flags{.Void, .Any, .Undefined, .Unknown, .Error_Flag}) != {} {
		return true
	}
	if ct.store_kind(&c.store, t) == .Union {
		if u := ct.store_union(&c.store, t); u != nil {
			for m in u.types {
				mf := ct.store_flags(&c.store, m)
				if (mf & ct.Type_Flags{.Void, .Undefined, .Any}) != {} {
					return true
				}
			}
		}
	}
	return false
}

// =============================================================================
// Class Declarations (Heritage, Implements, Abstract, Override, Member Bodies)
// =============================================================================

// Verify TS2411 / TS2413: every explicitly declared property on an interface or class
// must be assignable to every matching index signature (`string` or `number`), and a
// `number` index value type must be assignable to the `string` index value type when both exist.
@(private = "file")
_check_object_index_signature_compat :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	type_id: ct.Type_Id,
	fallback_span: sp.Span,
) {
	obj := ct.store_object(&c.store, type_id)
	obj_indexes := ct.object_index_infos(&c.store, obj)
	if obj == nil || len(obj_indexes) == 0 {
		return
	}

	idx_count := len(obj_indexes)
	prop_count := len(ct.object_props(&c.store, obj))

	// 1. If both string and number index signatures exist, number-index value must satisfy string-index value.
	str_idx_val := ct.TYPE_NONE
	for i in 0 ..< idx_count {
		ii := ct.object_index_infos(&c.store, ct.store_object(&c.store, type_id))[i]
		if ii.key_type == ct.TYPE_STRING {
			str_idx_val = ii.value_type
			break
		}
	}
	if str_idx_val != ct.TYPE_NONE {
		for i in 0 ..< idx_count {
			ii := ct.object_index_infos(&c.store, ct.store_object(&c.store, type_id))[i]
			if ii.key_type == ct.TYPE_NUMBER {
				if ii.decl.file == file_id || ii.decl.file == binder.FILE_ID_NONE {
					_ = check_type_assignable_to(c, ii.value_type, str_idx_val, file_id, fallback_span, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
				}
			}
		}
	}

	// 2. Check each explicit property against every matching index signature (`string`, `number`, `symbol`).
	for i in 0 ..< idx_count {
		ii := ct.object_index_infos(&c.store, ct.store_object(&c.store, type_id))[i]
		if ii.key_type != ct.TYPE_STRING && ii.key_type != ct.TYPE_NUMBER && ii.key_type != ct.TYPE_ES_SYMBOL {
			continue
		}
		for j in 0 ..< prop_count {
			p := ct.object_props(&c.store, ct.store_object(&c.store, type_id))[j]
			if p.decl.file != file_id && p.decl.file != binder.FILE_ID_NONE {
				continue
			}
			pname := atom_str(c, p.name)
			if len(pname) > 0 && pname[0] == '#' {
				continue
			}
			is_sym_key := _is_unique_symbol_key_str(pname)
			if ii.key_type == ct.TYPE_ES_SYMBOL {
				if !is_sym_key {
					continue
				}
			} else if ii.key_type == ct.TYPE_NUMBER {
				if is_sym_key || !_is_numeric_prop_name(pname) {
					continue
				}
			} else {
				// `string` index signature applies to string/numeric keys, NOT symbol keys.
				if is_sym_key {
					continue
				}
			}
			prop_t := p.type_id
			if (.Optional in p.flags) && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
				prop_t, _ = ct.make_union2(&c.store, prop_t, ct.TYPE_UNDEFINED)
			}
			err_span := _decl_span_or_fallback(c, p.decl, file_id, fallback_span)
			_ = check_type_assignable_to(c, prop_t, ii.value_type, file_id, err_span, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
		}
	}
}

@(private = "package")
check_class_node :: proc(c: ^Checker, file_id: binder.File_Id, cls: ^ast.Class_Node) {
	if cls == nil {
		return
	}
	if len(cls.decorators) > 0 && !_is_declaration_file(c, file_id) && (.Declare not_in cls.flags) {
		_check_es_class_decorators(c, file_id, cls.decorators)
	}
	cls_sym := _node_symbol(c, file_id, cls.id)
	inst_t := get_declared_type_of_symbol(c, cls_sym) if cls_sym != binder.SYMBOL_ID_NONE else ct.TYPE_ANY
	ensure_object_members_resolved(c, inst_t)
	ctor_t := get_type_of_symbol(c, cls_sym) if cls_sym != binder.SYMBOL_ID_NONE else ct.TYPE_ANY
	_check_object_index_signature_compat(c, file_id, inst_t, cls.span)
	if ctor_t != ct.TYPE_NONE && ctor_t != ct.TYPE_ANY && ctor_t != ct.TYPE_ERROR {
		ensure_object_members_resolved(c, ctor_t)
		_check_object_index_signature_compat(c, file_id, ctor_t, cls.span)
	}

	is_abstract_class := .Abstract in cls.flags
	inst_this_t := inst_t
	if inst_obj := ct.store_object(&c.store, inst_t); inst_obj != nil && inst_obj.this_type != ct.TYPE_NONE {
		inst_this_t = inst_obj.this_type
	}

	// 1. Validate `implements` clauses against instance type!
	for impl in cls.implements {
		if impl == nil {
			continue
		}
		iface_t := _resolve_implements_clause(c, file_id, impl)
		if iface_t != ct.TYPE_NONE && iface_t != ct.TYPE_ERROR {
			check_iface_t := _instantiate_interface_this_for_implements(c, iface_t, inst_this_t)
			_ = check_type_assignable_to(c, inst_t, check_iface_t, file_id, impl.span, diag.DIAG_T_CLASS_IMPLEMENTS)
		}
	}

	// 2. Validate abstract, override, and member-compatibility rules against base class.
	base_t := ct.TYPE_NONE
	if inst_obj := ct.store_object(&c.store, inst_t); inst_obj != nil {
		if ibases := ct.object_base_types(&c.store, inst_obj); len(ibases) > 0 {
			base_t = ibases[0]
			_check_extends_member_compat(c, file_id, inst_t, cls.span, true)
			_check_static_extends_compat(c, file_id, ctor_t, base_t, cls.span)
		}
	}

	if !is_abstract_class && base_t != ct.TYPE_NONE {
		// Concrete class must implement all inherited abstract members!
		// When `base_t` is an unresolved generic `.Reference`, inspect `target` directly
		// since `.Abstract` flags are invariant across type-argument instantiations.
		abs_base_t := base_t
		if bh := ct.store_header(&c.store, base_t); bh != nil && bh.kind == .Object &&
			(.Reference in bh.object_flags) && (.Members_Resolved not_in bh.object_flags) {
			if bobj := ct.store_object(&c.store, base_t); bobj != nil && bobj.target != ct.TYPE_NONE {
				abs_base_t = bobj.target
			}
		}
		ensure_object_members_resolved(c, abs_base_t)
		if bobj := ct.store_object(&c.store, abs_base_t); bobj != nil {
			inst_obj := ct.store_object(&c.store, inst_t)
			for bp in ct.object_props(&c.store, bobj) {
				if .Abstract not_in bp.flags {
					continue
				}
				if ip, ok := ct.object_find_prop(&c.store, inst_obj, bp.name); !ok || (.Abstract in ip.flags) {
					emit_diag(
						c,
						file_id,
						cls.span,
						diag.DIAG_T_ABSTRACT_CLASS_NEW,
						"missing_abstract_member",
						atom_str(c, bp.name),
						atom_str(c, binder.get_symbol(c.pb, cls_sym).name) if cls_sym != binder.SYMBOL_ID_NONE else "class",
						"non-abstract class does not implement inherited abstract member",
					)
				}
			}
		}
	}

	// 3. Check all class body elements with active class context (polymorphic `this` for instance members)!
	save_cls := c.cur_class_sym
	save_this := c.cur_this_type
	save_ctor := c.in_constructor_of_class
	save_field_init := c.in_class_field_init
	c.cur_class_sym = cls_sym
	c.cur_this_type = inst_this_t
	c.in_constructor_of_class = binder.SYMBOL_ID_NONE
	c.in_class_field_init = false
	defer {
		c.cur_class_sym = save_cls
		c.cur_this_type = save_this
		c.in_constructor_of_class = save_ctor
		c.in_class_field_init = save_field_init
	}

	if cls.body == nil {
		return
	}

	cls_is_ambient := (.Declare in cls.flags) || _is_declaration_file(c, file_id) || _node_in_ambient_module(c, file_id, cls.id)

	for elem, elem_idx in cls.body.body {
		c.instantiation_count = 0
		c.complexity_limit_emitted = false
		switch el in elem {
		case ^ast.Static_Block:
			if el != nil {
				c.cur_this_type = ctor_t
				c.in_class_field_init = true
				_check_stmt_list(c, file_id, el.body)
				c.in_class_field_init = false
				c.cur_this_type = inst_this_t
			}

		case ^ast.Ts_Index_Signature:
			continue

		case ^ast.Property_Definition:
			if el == nil {
				continue
			}
			if (.Abstract in el.flags) && !is_abstract_class {
				emit_diag(c, file_id, el.span, diag.DIAG_T_ABSTRACT_IN_CONCRETE, "abstract_member_in_concrete_class")
			}
			_check_override_flag(c, file_id, el.span, el.key, .Computed in el.flags, .Override in el.flags, .Static in el.flags, base_t, cls_is_ambient || (.Declare in el.flags), .Abstract in el.flags)

			c.cur_this_type = ctor_t if (.Static in el.flags) else inst_this_t
			if el.value != nil {
				c.in_class_field_init = true
				ann_t := get_type_from_type_annotation(c, file_id, el.type_annotation)
				val_t := check_expr(c, file_id, el.value, ann_t)
				if ann_t != ct.TYPE_NONE {
					_ = check_type_assignable_to(c, val_t, ann_t, file_id, el.span)
				}
				c.in_class_field_init = false
			}
			c.cur_this_type = inst_this_t

		case ^ast.Accessor_Property:
			if el == nil {
				continue
			}
			if (.Abstract in el.flags) && !is_abstract_class {
				emit_diag(c, file_id, el.span, diag.DIAG_T_ABSTRACT_IN_CONCRETE, "abstract_member_in_concrete_class")
			}
			_check_override_flag(c, file_id, el.span, el.key, .Computed in el.flags, .Override in el.flags, .Static in el.flags, base_t, cls_is_ambient || (.Declare in el.flags), .Abstract in el.flags)
			c.cur_this_type = ctor_t if (.Static in el.flags) else inst_this_t
			if el.value != nil {
				c.in_class_field_init = true
				ann_t := get_type_from_type_annotation(c, file_id, el.type_annotation)
				val_t := check_expr(c, file_id, el.value, ann_t)
				if ann_t != ct.TYPE_NONE {
					_ = check_type_assignable_to(c, val_t, ann_t, file_id, el.span)
				}
				c.in_class_field_init = false
			}
			c.cur_this_type = inst_this_t

		case ^ast.Method_Definition:
			if el == nil || el.value == nil {
				continue
			}
			if (.Abstract in el.flags) && !is_abstract_class {
				emit_diag(c, file_id, el.span, diag.DIAG_T_ABSTRACT_IN_CONCRETE, "abstract_member_in_concrete_class")
			}
			if cls_is_ambient {
				if .Async in el.value.flags {
					emit_diag(c, file_id, el.span, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, "async_in_ambient_context", "non-async method", "async")
				}
				if .Generator in el.value.flags {
					emit_diag(c, file_id, el.span, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, "generator_in_ambient_context", "non-generator method", "generator")
				}
			}
			if el.kind == .Constructor {
				if c.opts.erasable_syntax_only && (.Declare not_in cls.flags) && !_is_declaration_file(c, file_id) && el.value.params != nil {
					for &p in el.value.params.items {
						if p.accessibility != .None || (.Readonly in p.flags) || (.Override in p.flags) {
							emit_diag(c, file_id, p.span, diag.DIAG_T_NON_ERASABLE_SYNTAX, "erasable_syntax_only", "erasable syntax", "parameter property")
						}
					}
				}
				if cls.super_class != nil && (.Declare not_in cls.flags) && el.value.body != nil &&
					c.diags != nil && !_should_suppress_diags_for_file(c, file_id) {
					if _, is_null_super := ast.expr_without_parens(cls.super_class).(^ast.Null_Literal); !is_null_super {
						_check_derived_ctor_super(c, file_id, el.value)
					} else {
						_check_null_extends_ctor_no_super(c, file_id, el.value)
					}
				}
			} else {
				_check_override_flag(c, file_id, el.span, el.key, .Computed in el.flags, .Override in el.flags, .Static in el.flags, base_t, cls_is_ambient || (.Declare in el.flags), .Abstract in el.flags)
			}
			c.cur_this_type = ctor_t if (.Static in el.flags) else inst_this_t
			ctor_cls := cls_sym if el.kind == .Constructor else binder.SYMBOL_ID_NONE
			is_getter := el.kind == .Get && el.value.body != nil && (.Declare not_in cls.flags) && (.Abstract not_in el.flags) && !_is_declaration_file(c, file_id)
			setter_ctx_param := ct.TYPE_NONE
			if el.kind == .Set && el.value.params != nil && len(el.value.params.items) > 0 && el.value.params.items[0].type_annotation == nil {
				if key_atom, key_ok := _property_key_atom(c, file_id, el.key, .Computed in el.flags); key_ok {
					owner_t := ctor_t if (.Static in el.flags) else inst_t
					if prop, has_prop := get_property_of_type(c, owner_t, key_atom); has_prop && (.Get_Accessor in prop.flags) {
						if prop.write_type_id != ct.TYPE_NONE && prop.write_type_id != ct.TYPE_ANY {
							setter_ctx_param = prop.write_type_id
						} else if prop.type_id != ct.TYPE_NONE {
							setter_ctx_param = prop.type_id
						}
					}
				}
			}
			_check_function_declaration(c, file_id, el.value, ctor_cls, true, is_getter, setter_ctx_param)
			if elem_idx > 0 && el.value.body != nil && (.Declare not_in cls.flags) &&
				c.diags != nil && !_should_suppress_diags_for_file(c, file_id) {
				if prev_md, is_prev_md := cls.body.body[elem_idx - 1].(^ast.Method_Definition); is_prev_md &&
					prev_md != nil && prev_md.value != nil && prev_md.value.body == nil &&
					(.Abstract not_in prev_md.flags) && prev_md.kind == el.kind &&
					(.Static in prev_md.flags) == (.Static in el.flags) {
					_check_class_method_overloads_compat(c, file_id, cls, elem_idx, el, inst_t, ctor_t)
				}
			}
			c.cur_this_type = inst_this_t
		}
	}

	// 4. Verify `strictPropertyInitialization` on uninitialized instance fields.
	check_class_property_initialization(c, file_id, cls)
}

// TS2415 / TS2416 / TS2423 / TS2430 / TS2610 / TS2611 / TS2320: Verify each declared own member
// on a derived class or interface is compatible with any matching member on its base class/interfaces,
// and verify multiple bases of an interface do not conflict with each other.
// Performance guard: runs ONLY in `stmt.odin` and early-returns on suppressed/lib files!
@(private = "file")
_check_extends_member_compat :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	derived_t: ct.Type_Id,
	fallback_span: sp.Span,
	is_class_check: bool = false,
	iface_sym: binder.Symbol_Id = binder.SYMBOL_ID_NONE,
) {
	if c.diags == nil || _should_suppress_diags_for_file(c, file_id) {
		return
	}
	dobj := ct.store_object(&c.store, derived_t)
	dbases := ct.object_base_types(&c.store, dobj)
	dprops := ct.object_props(&c.store, dobj)
	if dobj == nil || len(dbases) == 0 {
		return
	}

	derived_this_t := dobj.this_type if dobj.this_type != ct.TYPE_NONE else derived_t

	bases_stack: [8]ct.Type_Id = ---
	bases, bases_heap := _stack_or_heap_copy(dbases, bases_stack[:], c.heap_alloc)
	defer if bases_heap {
		delete(bases, c.heap_alloc)
	}

	// TS2320: Interface extending multiple bases must not inherit conflicting members from distinct
	// `extends` heritage clauses (do NOT flag constituents of a single intersection type alias).
	if !is_class_check && len(bases) >= 2 && _interface_extends_clause_count(c, iface_sym) >= 2 {
		_check_interface_multi_base_conflicts(c, file_id, dobj, derived_this_t, bases, fallback_span)
	}

	// TS2415 / TS2430: Check derived index signatures against base index signatures.
	dindexes := ct.object_index_infos(&c.store, dobj)
	if len(dindexes) > 0 {
		idx_stack: [4]ct.Index_Info = ---
		idx_snap, idx_heap := _stack_or_heap_copy(dindexes, idx_stack[:], c.heap_alloc)
		defer if idx_heap {
			delete(idx_snap, c.heap_alloc)
		}
		for base_t in bases {
			if base_t == ct.TYPE_NONE || base_t == ct.TYPE_ERROR {
				continue
			}
			check_base_t := _instantiate_interface_this_for_implements(c, base_t, derived_this_t)
			for di in idx_snap {
				if base_val_t, has_bi := get_index_value_of_type(c, check_base_t, di.key_type); has_bi {
					if !is_type_assignable_to(c, di.value_type, base_val_t) {
						emit_assign_error(c, file_id, fallback_span, diag.DIAG_T_CLASS_IMPLEMENTS, di.value_type, base_val_t, "incompatible_index_override")
					}
				}
			}
		}
	}

	if len(dprops) == 0 {
		return
	}

	has_own_prop := false
	for dp in dprops {
		if .Inherited in dp.flags {
			continue
		}
		if dp.decl.file != file_id && dp.decl.file != binder.FILE_ID_NONE {
			continue
		}
		pname := atom_str(c, dp.name)
		if len(pname) > 0 && pname[0] == '#' {
			continue
		}
		has_own_prop = true
		break
	}
	if !has_own_prop {
		return
	}

	props_stack: [32]ct.Prop_Info = ---
	props, props_heap := _stack_or_heap_copy(dprops, props_stack[:], c.heap_alloc)
	defer if props_heap {
		delete(props, c.heap_alloc)
	}

	// A class can only have a single `extends` clause, so `len(bases) >= 2` means the base
	// was a flattened intersection mixin (e.g. `mixin(BaseClass)` -> `MixinClass & BaseClass`).
	if is_class_check && !_is_declaration_file(c, file_id) && len(bases) >= 2 {
		_check_intersection_base_accessor_compat_members(c, file_id, bases, props, fallback_span)
	}

	for base_t in bases {
		if base_t == ct.TYPE_NONE || base_t == ct.TYPE_ERROR {
			continue
		}
		if ct.store_kind(&c.store, base_t) == .Intersection {
			if is_class_check && !_is_declaration_file(c, file_id) {
				_check_intersection_base_accessor_compat(c, file_id, base_t, props, fallback_span)
			}
			continue
		}
		if ct.store_kind(&c.store, base_t) != .Object {
			continue
		}
		check_base_t := _instantiate_interface_this_for_implements(c, base_t, derived_this_t)
		base_flags := ct.store_object_flags(&c.store, check_base_t)
		is_lazy_ref := (.Reference in base_flags) && (.Members_Resolved not_in base_flags)
		if !is_lazy_ref {
			ensure_object_members_resolved(c, check_base_t)
		}

		for dp in props {
			if .Inherited in dp.flags {
				continue
			}
			if dp.decl.file != file_id && dp.decl.file != binder.FILE_ID_NONE {
				continue
			}
			// ES `#private` fields are per-class branded, not polymorphic overrides.
			pname := atom_str(c, dp.name)
			if len(pname) > 0 && pname[0] == '#' {
				continue
			}

			bp: ct.Prop_Info
			has_bp := false
			if is_lazy_ref {
				bp, has_bp = get_instantiated_property_of_ref(c, check_base_t, dp.name)
			} else {
				bobj := ct.store_object(&c.store, check_base_t)
				if bobj == nil {
					break
				}
				if bp_ptr, ok := ct.object_find_prop(&c.store, bobj, dp.name); ok && bp_ptr != nil {
					bp = bp_ptr^
					has_bp = true
				}
			}
			if !has_bp {
				continue
			}

			err_span := _decl_span_or_fallback(c, dp.decl, file_id, fallback_span)

			// TS2415: Base `private` member cannot be redeclared in a derived class/interface.
			if (.Private in bp.flags) && dp.decl != bp.decl {
				emit_diag(c, file_id, err_span, diag.DIAG_T_CLASS_IMPLEMENTS, "incompatible_override_private", "non-private base member", pname)
				continue
			}
			// Optional derived member cannot override required base member.
			if (.Optional in dp.flags) && (.Optional not_in bp.flags) {
				emit_diag(c, file_id, err_span, diag.DIAG_T_CLASS_IMPLEMENTS, "incompatible_override_optional", "required member", pname)
				continue
			}
			// Visibility cannot narrow (`public` -> `protected`/`private`, `protected` -> `private`).
			if ((.Public in bp.flags) && ((.Private in dp.flags) || (.Protected in dp.flags))) ||
				((.Protected in bp.flags) && (.Private in dp.flags)) {
				emit_diag(c, file_id, err_span, diag.DIAG_T_CLASS_IMPLEMENTS, "incompatible_override_visibility", "compatible visibility", pname)
				continue
			}

			// TS2610 / TS2611 / TS2423: Class member kind compatibility (accessor vs property vs method).
			// Only applies when the base member is declared on a concrete (non-ambient, non-interface) class.
			if is_class_check && dp.decl != bp.decl && !_is_declaration_file(c, file_id) && _prop_is_concrete_class_member(c, bp) {
				base_is_acc := _prop_is_accessor(c, bp)
				der_is_acc := _prop_is_accessor(c, dp)
				base_is_method := .Method in bp.flags
				der_is_method := .Method in dp.flags
				if base_is_acc && !der_is_acc && !der_is_method && (.Abstract not_in dp.flags) {
					emit_diag(c, file_id, err_span, diag.DIAG_T_CLASS_IMPLEMENTS, "property_overrides_accessor", "accessor", pname)
					continue
				}
				if !base_is_acc && !base_is_method && der_is_acc && (.Abstract not_in bp.flags) {
					emit_diag(c, file_id, err_span, diag.DIAG_T_CLASS_IMPLEMENTS, "accessor_overrides_property", "property", pname)
					continue
				}
				if base_is_method && der_is_acc {
					emit_diag(c, file_id, err_span, diag.DIAG_T_CLASS_IMPLEMENTS, "accessor_overrides_method", "method", pname)
					continue
				}
			}

			dp_t := dp.type_id
			if (.Optional in dp.flags) && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
				dp_t, _ = ct.make_union2(&c.store, dp_t, ct.TYPE_UNDEFINED)
			}
			bp_t := bp.type_id
			if (.Optional in bp.flags) && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
				bp_t, _ = ct.make_union2(&c.store, bp_t, ct.TYPE_UNDEFINED)
			}
			if !is_type_assignable_to(c, dp_t, bp_t) {
				emit_assign_error(c, file_id, err_span, diag.DIAG_T_CLASS_IMPLEMENTS, dp_t, bp_t, "incompatible_override")
			}
		}
	}
}

@(private = "file", require_results)
_decl_span_or_fallback :: proc(
	c: ^Checker,
	decl: binder.Node_Ref,
	file_id: binder.File_Id,
	fallback: sp.Span,
) -> sp.Span {
	if decl.file != file_id || decl.node == syntax.NODE_ID_NONE {
		return fallback
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || int(decl.node) >= len(f.nodes) {
		return fallback
	}
	#partial switch n in f.nodes[decl.node] {
	case ^ast.Method_Definition:
		return n.span if n != nil else fallback
	case ^ast.Property_Definition:
		return n.span if n != nil else fallback
	case ^ast.Accessor_Property:
		return n.span if n != nil else fallback
	case ^ast.Ts_Property_Signature:
		return n.span if n != nil else fallback
	case ^ast.Ts_Method_Signature:
		return n.span if n != nil else fallback
	}
	return fallback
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

@(private = "file")
_Derived_Ctor_Scan :: struct {
	c:                         ^Checker,
	file_id:                   binder.File_Id,
	found_super:               bool,
	has_object_return:         bool,
	emitted_this_before_super: bool,
}

@(private = "file")
_check_derived_ctor_super :: proc(c: ^Checker, file_id: binder.File_Id, ctor_fn: ^ast.Function_Node) {
	if ctor_fn == nil || ctor_fn.body == nil {
		return
	}
	scan := _Derived_Ctor_Scan{
		c       = c,
		file_id = file_id,
	}
	super_called := false
	_scan_ctor_stmts(&scan, ctor_fn.body.statements, &super_called)
	if !scan.found_super && !scan.has_object_return {
		emit_diag(c, file_id, ctor_fn.span, diag.DIAG_T_SUPER_CALL_REQUIRED, "missing_super_call", "super()", "derived constructor without super()")
	}
}

@(private = "file")
_scan_ctor_stmts :: proc(scan: ^_Derived_Ctor_Scan, stmts: []ast.Stmt, super_called: ^bool) {
	for s in stmts {
		_scan_ctor_stmt(scan, s, super_called)
	}
}

@(private = "file")
_scan_ctor_stmt :: proc(scan: ^_Derived_Ctor_Scan, stmt: ast.Stmt, super_called: ^bool) {
	if stmt == nil {
		return
	}
	#partial switch s in stmt {
	case ^ast.Block_Stmt:
		if s != nil {
			_scan_ctor_stmts(scan, s.body, super_called)
		}
	case ^ast.Expr_Stmt:
		if s != nil {
			_scan_ctor_expr(scan, s.expression, super_called)
		}
	case ^ast.Variable_Declaration:
		if s != nil {
			for &d in s.declarations {
				if d.init != nil {
					_scan_ctor_expr(scan, d.init, super_called)
				}
			}
		}
	case ^ast.Return_Stmt:
		if s != nil {
			if s.argument != nil {
				_scan_ctor_expr(scan, s.argument, super_called)
				scan.has_object_return = true
			}
		}
	case ^ast.Throw_Stmt:
		if s != nil {
			_scan_ctor_expr(scan, s.argument, super_called)
		}
	case ^ast.If_Stmt:
		if s != nil {
			_scan_ctor_expr(scan, s.test, super_called)
			c_called := super_called^
			_scan_ctor_stmt(scan, s.consequent, &c_called)
			a_called := super_called^
			if s.alternate != nil {
				_scan_ctor_stmt(scan, s.alternate, &a_called)
			}
			if c_called && a_called {
				super_called^ = true
			}
		}
	case ^ast.Try_Stmt:
		if s != nil {
			t_called := super_called^
			if s.block != nil {
				_scan_ctor_stmts(scan, s.block.body, &t_called)
			}
			c_called := super_called^
			if s.handler != nil && s.handler.body != nil {
				_scan_ctor_stmts(scan, s.handler.body.body, &c_called)
			}
			if t_called && (s.handler == nil || c_called) {
				super_called^ = true
			}
			if s.finalizer != nil {
				_scan_ctor_stmts(scan, s.finalizer.body, super_called)
			}
		}
	case ^ast.Switch_Stmt:
		if s != nil {
			_scan_ctor_expr(scan, s.discriminant, super_called)
			for cs in s.cases {
				if cs == nil {
					continue
				}
				if cs.test != nil {
					_scan_ctor_expr(scan, cs.test, super_called)
				}
				branch_called := super_called^
				_scan_ctor_stmts(scan, cs.consequent, &branch_called)
			}
		}
	case ^ast.While_Stmt:
		if s != nil {
			_scan_ctor_expr(scan, s.test, super_called)
			body_called := super_called^
			_scan_ctor_stmt(scan, s.body, &body_called)
		}
	case ^ast.Do_While_Stmt:
		if s != nil {
			body_called := super_called^
			_scan_ctor_stmt(scan, s.body, &body_called)
			_scan_ctor_expr(scan, s.test, &body_called)
		}
	case ^ast.For_Stmt:
		if s != nil {
			switch init in s.init {
			case ^ast.Variable_Declaration:
				_scan_ctor_stmt(scan, init, super_called)
			case ast.Expr:
				_scan_ctor_expr(scan, init, super_called)
			}
			if s.test != nil {
				_scan_ctor_expr(scan, s.test, super_called)
			}
			body_called := super_called^
			_scan_ctor_stmt(scan, s.body, &body_called)
			if s.update != nil {
				_scan_ctor_expr(scan, s.update, &body_called)
			}
		}
	case ^ast.For_In_Stmt:
		if s != nil {
			_scan_ctor_expr(scan, s.right, super_called)
			body_called := super_called^
			_scan_ctor_stmt(scan, s.body, &body_called)
		}
	case ^ast.For_Of_Stmt:
		if s != nil {
			_scan_ctor_expr(scan, s.right, super_called)
			body_called := super_called^
			_scan_ctor_stmt(scan, s.body, &body_called)
		}
	case ^ast.Labeled_Stmt:
		if s != nil {
			_scan_ctor_stmt(scan, s.body, super_called)
		}
	}
}

@(private = "file")
_scan_ctor_expr :: proc(scan: ^_Derived_Ctor_Scan, expr: ast.Expr, super_called: ^bool) {
	if expr == nil {
		return
	}
	#partial switch e in expr {
	// Never descend into nested function/class scopes (their `this` is deferred or bound to inner scope).
	case ^ast.Function_Node, ^ast.Arrow_Function_Expr, ^ast.Class_Node:
		return
	case ^ast.This_Expr:
		if e != nil && !super_called^ && !scan.emitted_this_before_super {
			emit_diag(scan.c, scan.file_id, e.span, diag.DIAG_T_SUPER_CALL_REQUIRED, "this_before_super", "super()", "this")
			scan.emitted_this_before_super = true
		}
	case ^ast.Call_Expr:
		if e == nil {
			return
		}
		if _, is_super := ast.expr_without_parens(e.callee).(^ast.Super_Expr); is_super {
			// Evaluate `super(...)` arguments BEFORE `super()` completes (so `super(this.y)` is flagged!).
			for arg in e.arguments {
				if sp_el, is_sp := arg.(^ast.Spread_Element); is_sp && sp_el != nil {
					_scan_ctor_expr(scan, sp_el.argument, super_called)
				} else if ae, ok := ast.argument_as_expr(arg); ok {
					_scan_ctor_expr(scan, ae, super_called)
				}
			}
			scan.found_super = true
			super_called^ = true
			return
		}
		_scan_ctor_expr(scan, e.callee, super_called)
		for arg in e.arguments {
			if sp_el, is_sp := arg.(^ast.Spread_Element); is_sp && sp_el != nil {
				_scan_ctor_expr(scan, sp_el.argument, super_called)
			} else if ae, ok := ast.argument_as_expr(arg); ok {
				_scan_ctor_expr(scan, ae, super_called)
			}
		}
	case ^ast.New_Expr:
		if e != nil {
			_scan_ctor_expr(scan, e.callee, super_called)
			for arg in e.arguments {
				if sp_el, is_sp := arg.(^ast.Spread_Element); is_sp && sp_el != nil {
					_scan_ctor_expr(scan, sp_el.argument, super_called)
				} else if ae, ok := ast.argument_as_expr(arg); ok {
					_scan_ctor_expr(scan, ae, super_called)
				}
			}
		}
	case ^ast.Assignment_Expr:
		if e != nil {
			#partial switch l in e.left {
			case ^ast.Computed_Member_Expr:
				_scan_ctor_expr(scan, l, super_called)
			case ^ast.Static_Member_Expr:
				_scan_ctor_expr(scan, l, super_called)
			case ^ast.Private_Field_Expr:
				_scan_ctor_expr(scan, l, super_called)
			case ^ast.Ts_As_Expr:
				_scan_ctor_expr(scan, l, super_called)
			case ^ast.Ts_Satisfies_Expr:
				_scan_ctor_expr(scan, l, super_called)
			case ^ast.Ts_Non_Null_Expr:
				_scan_ctor_expr(scan, l, super_called)
			case ^ast.Ts_Type_Assertion:
				_scan_ctor_expr(scan, l, super_called)
			}
			_scan_ctor_expr(scan, e.right, super_called)
		}
	case ^ast.Binary_Expr:
		if e != nil {
			_scan_ctor_expr(scan, e.left, super_called)
			_scan_ctor_expr(scan, e.right, super_called)
		}
	case ^ast.Logical_Expr:
		if e != nil {
			_scan_ctor_expr(scan, e.left, super_called)
			rhs_called := super_called^
			_scan_ctor_expr(scan, e.right, &rhs_called)
		}
	case ^ast.Conditional_Expr:
		if e != nil {
			_scan_ctor_expr(scan, e.test, super_called)
			c_called := super_called^
			_scan_ctor_expr(scan, e.consequent, &c_called)
			a_called := super_called^
			_scan_ctor_expr(scan, e.alternate, &a_called)
			if c_called && a_called {
				super_called^ = true
			}
		}
	case ^ast.Sequence_Expr:
		if e != nil {
			for sub in e.expressions {
				_scan_ctor_expr(scan, sub, super_called)
			}
		}
	case ^ast.Unary_Expr:
		if e != nil {
			_scan_ctor_expr(scan, e.argument, super_called)
		}
	case ^ast.Update_Expr:
		if e != nil {
			#partial switch a in e.argument {
			case ^ast.Static_Member_Expr:
				_scan_ctor_expr(scan, a, super_called)
			case ^ast.Computed_Member_Expr:
				_scan_ctor_expr(scan, a, super_called)
			case ^ast.Private_Field_Expr:
				_scan_ctor_expr(scan, a, super_called)
			case ^ast.Ts_Non_Null_Expr:
				_scan_ctor_expr(scan, a, super_called)
			}
		}
	case ^ast.Static_Member_Expr:
		if e != nil {
			_scan_ctor_expr(scan, e.object, super_called)
		}
	case ^ast.Computed_Member_Expr:
		if e != nil {
			_scan_ctor_expr(scan, e.object, super_called)
			_scan_ctor_expr(scan, e.expression, super_called)
		}
	case ^ast.Private_Field_Expr:
		if e != nil {
			_scan_ctor_expr(scan, e.object, super_called)
		}
	case ^ast.Chain_Expr:
		if e != nil {
			switch ce in e.expression {
			case ^ast.Call_Expr:
				_scan_ctor_expr(scan, ce, super_called)
			case ^ast.Ts_Non_Null_Expr:
				_scan_ctor_expr(scan, ce, super_called)
			case ^ast.Computed_Member_Expr:
				_scan_ctor_expr(scan, ce, super_called)
			case ^ast.Static_Member_Expr:
				_scan_ctor_expr(scan, ce, super_called)
			case ^ast.Private_Field_Expr:
				_scan_ctor_expr(scan, ce, super_called)
			}
		}
	case ^ast.Paren_Expr:
		if e != nil {
			_scan_ctor_expr(scan, e.expression, super_called)
		}
	case ^ast.Ts_As_Expr:
		if e != nil {
			_scan_ctor_expr(scan, e.expression, super_called)
		}
	case ^ast.Ts_Satisfies_Expr:
		if e != nil {
			_scan_ctor_expr(scan, e.expression, super_called)
		}
	case ^ast.Ts_Type_Assertion:
		if e != nil {
			_scan_ctor_expr(scan, e.expression, super_called)
		}
	case ^ast.Ts_Non_Null_Expr:
		if e != nil {
			_scan_ctor_expr(scan, e.expression, super_called)
		}
	case ^ast.Array_Expr:
		if e != nil {
			for el in e.elements {
				if sp_el, is_sp := el.(^ast.Spread_Element); is_sp && sp_el != nil {
					_scan_ctor_expr(scan, sp_el.argument, super_called)
				} else if ae, ok := ast.array_elem_as_expr(el); ok {
					_scan_ctor_expr(scan, ae, super_called)
				}
			}
		}
	case ^ast.Object_Expr:
		if e != nil {
			for prop in e.properties {
				#partial switch p in prop {
				case ^ast.Object_Property:
					if p != nil {
						_scan_ctor_expr(scan, p.value, super_called)
					}
				case ^ast.Spread_Element:
					if p != nil {
						_scan_ctor_expr(scan, p.argument, super_called)
					}
				}
			}
		}
	case ^ast.Template_Literal:
		if e != nil {
			for sub in e.expressions {
				_scan_ctor_expr(scan, sub, super_called)
			}
		}
	case ^ast.Tagged_Template_Expr:
		if e != nil {
			_scan_ctor_expr(scan, e.tag, super_called)
			if e.quasi != nil {
				for sub in e.quasi.expressions {
					_scan_ctor_expr(scan, sub, super_called)
				}
			}
		}
	case ^ast.Await_Expr:
		if e != nil {
			_scan_ctor_expr(scan, e.argument, super_called)
		}
	}
}

@(private = "file", require_results)
_resolve_implements_clause :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	impl: ^ast.Ts_Class_Implements,
) -> ct.Type_Id {
	sym_id, ok := _resolve_type_name(c, file_id, impl.id, impl.expression)
	if !ok || sym_id == binder.SYMBOL_ID_NONE {
		emit_diag(c, file_id, impl.span, diag.DIAG_T_CANNOT_FIND_NAME, "cannot_find_implements_target")
		return ct.TYPE_ERROR
	}
	if resolved, r_ok := _resolve_alias(c, sym_id); r_ok {
		sym_id = resolved
	}
	if sym := binder.get_symbol(c.pb, sym_id); sym != nil && (.Type_Alias in sym.flags) {
		return _instantiate_type_alias_with_args(c, file_id, sym, impl.span, impl.type_arguments)
	}
	base_t := get_declared_type_of_symbol(c, sym_id)
	if base_obj := ct.store_object(&c.store, base_t); base_obj != nil {
		base_tparams := ct.object_type_params(&c.store, base_obj)
		if len(base_tparams) > 0 {
			tp_copy, _ := make([]ct.Type_Id, len(base_tparams), c.heap_alloc)
			defer delete(tp_copy, c.heap_alloc)
			copy(tp_copy, base_tparams)
			args, ta_ok := _resolve_and_check_type_args(c, file_id, impl.span, tp_copy, impl.type_arguments)
			defer delete(args, c.heap_alloc)
			if !ta_ok {
				return ct.TYPE_ERROR
			}
			inst, _ := ct.make_type_reference(&c.store, base_t, args)
			return inst
		}
	}
	return base_t
}

@(private = "file")
_check_override_flag :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	span: sp.Span,
	key: ast.Property_Key,
	computed: bool,
	has_override: bool,
	is_static: bool,
	base_t: ct.Type_Id,
	is_ambient_member: bool = false,
	is_abstract_member: bool = false,
) {
	if !has_override && !c.opts.no_implicit_override {
		return
	}
	key_atom, key_ok := _property_key_atom(c, file_id, key, computed)
	if !key_ok {
		// TS4127: `override` cannot be used on a member whose computed name is dynamic.
		if has_override {
			emit_diag(c, file_id, span, diag.DIAG_T_OVERRIDE_ERROR, "override_dynamic_name", "static property name", "dynamic computed property name")
		}
		return
	}
	if is_static {
		return
	}
	exists_on_base := false
	base_is_abstract := false
	if base_t != ct.TYPE_NONE {
		lookup_t := base_t
		if bh := ct.store_header(&c.store, base_t); bh != nil && bh.kind == .Object &&
			(.Reference in bh.object_flags) && (.Members_Resolved not_in bh.object_flags) {
			if bobj := ct.store_object(&c.store, base_t); bobj != nil && bobj.target != ct.TYPE_NONE {
				lookup_t = bobj.target
			}
		}
		ensure_object_members_resolved(c, lookup_t)
		if bobj := ct.store_object(&c.store, lookup_t); bobj != nil {
			if bp, found := ct.object_find_prop(&c.store, bobj, key_atom); found && bp != nil {
				exists_on_base = true
				base_is_abstract = .Abstract in bp.flags
			} else {
				_ensure_globals_cached(c)
				if c.global_object_sym != binder.SYMBOL_ID_NONE {
					// Every class extending a non-null base implicitly inherits `Object.prototype`
					// members (`toString`, `valueOf`, `hasOwnProperty`, etc.), even when the base
					// interface (e.g. `interface Error` in `lib.es5.d.ts`) omits `extends Object`.
					obj_t := get_declared_type_of_symbol(c, c.global_object_sym)
					ensure_object_members_resolved(c, obj_t)
					if gobj := ct.store_object(&c.store, obj_t); gobj != nil {
						if gbp, gfound := ct.object_find_prop(&c.store, gobj, key_atom); gfound && gbp != nil {
							exists_on_base = true
						}
					}
				}
			}
		}
	}
	if has_override && !exists_on_base {
		emit_diag(c, file_id, span, diag.DIAG_T_OVERRIDE_ERROR, "override_without_base_member", "base class member", atom_str(c, key_atom))
	} else if !has_override && exists_on_base && (!base_is_abstract || is_abstract_member) && !is_ambient_member && c.opts.no_implicit_override {
		emit_diag(c, file_id, span, diag.DIAG_T_OVERRIDE_ERROR, "missing_override_modifier", "override modifier", atom_str(c, key_atom))
	}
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
		return unwrap_awaited_type(c, el) if s.await else el
	}
	if s.await {
		if el, ok := _get_structural_iterator_element_type(c, rt, true); ok {
			return unwrap_awaited_type(c, el)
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

// =============================================================================
// Parameter Ordering (TS1016), `using` Disposability (TS2850), & Unused Bindings (TS6133)
// =============================================================================

// TS1016: A required parameter cannot follow an optional parameter.
@(private = "file")
_check_formal_params_order :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	params: ^ast.Formal_Parameters,
) {
	if params == nil || len(params.items) < 2 {
		return
	}
	seen_optional := false
	for &p in params.items {
		if .Optional in p.flags {
			seen_optional = true
		} else if p.initializer != nil {
			// Parameters with default initializers are optional in TypeScript and may follow `?` params
			// or precede required params without triggering TS1016.
		} else if seen_optional {
			emit_diag(
				c,
				file_id,
				p.span,
				diag.DIAG_T_INVALID_OPTIONAL_OR_DEFINITE,
				"required_after_optional",
				"optional parameter",
				"required parameter",
			)
			return
		}
	}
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
// Parameter Initializer Self/Forward Reference Checks (TS2372 / TS2373)
// =============================================================================

_Param_Ref_Ctx :: struct {
	own_syms:       []binder.Symbol_Id,
	bound_so_far:   ^[dynamic; 16]binder.Symbol_Id,
	later_syms:     []binder.Symbol_Id,
	earlier_names:  []string,
	body_var_names: []string,
}

@(private = "file")
_check_enclosing_fn_expr_param_refs_on_first_stmt :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	stmt: ast.Stmt,
) {
	f := binder.get_file(c.pb, file_id)
	if f == nil {
		return
	}
	sid := ast.stmt_id(stmt)
	if sid == syntax.NODE_ID_NONE || int(sid) >= len(f.parents) {
		return
	}
	par_id := f.parents[sid]
	if par_id == syntax.NODE_ID_NONE || int(par_id) >= len(f.nodes) {
		return
	}
	fb, is_fb := f.nodes[par_id].(^ast.Function_Body)
	if !is_fb || fb == nil || len(fb.statements) == 0 || ast.stmt_id(fb.statements[0]) != sid {
		return
	}
	if int(par_id) >= len(f.parents) {
		return
	}
	gp_id := f.parents[par_id]
	if gp_id == syntax.NODE_ID_NONE || int(gp_id) >= len(f.nodes) {
		return
	}
	#partial switch fn in f.nodes[gp_id] {
	case ^ast.Arrow_Function_Expr:
		if fn != nil && fn.params != nil {
			if int(gp_id) < len(f.parents) {
				if _, is_vd := f.nodes[f.parents[gp_id]].(^ast.Variable_Declarator); is_vd {
					return
				}
			}
			_check_param_initializer_refs(c, file_id, fn.params, fb)
		}
	}
}

@(private = "file")
_check_param_initializer_refs :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	params: ^ast.Formal_Parameters,
	body: ^ast.Function_Body = nil,
) {
	if params == nil || len(params.items) == 0 {
		return
	}
	// Fast path: skip if no parameter has an initializer or a binding pattern (0 cost on 95%+ functions).
	has_init_or_pat := false
	for &p in params.items {
		if p.initializer != nil {
			has_init_or_pat = true
			break
		}
		if p.pattern != nil {
			if _, is_bi := p.pattern.(^ast.Binding_Ident); !is_bi {
				has_init_or_pat = true
				break
			}
		}
	}
	if !has_init_or_pat {
		return
	}

	own_syms: [dynamic; 16]binder.Symbol_Id
	bound_so_far: [dynamic; 16]binder.Symbol_Id
	later_syms: [dynamic; 32]binder.Symbol_Id
	earlier_names: [dynamic; 16]string
	body_var_names: [dynamic; 16]string
	// Body-hoisted `var` collisions in parameter initializers (TS2373) only apply when
	// downleveling parameter initializers to pre-ES2020 targets.
	if body != nil && c.opts.target < .ES2020 {
		_collect_body_hoisted_var_names(body.statements, &body_var_names)
	}

	for &p, idx in params.items {
		_, is_simple_bi := p.pattern.(^ast.Binding_Ident)
		if p.initializer == nil && is_simple_bi {
			_collect_pattern_ident_names(p.pattern, &earlier_names)
			continue
		}
		clear(&own_syms)
		clear(&bound_so_far)
		clear(&later_syms)
		_collect_param_binding_syms(c, file_id, p.pattern, p.id, &own_syms)
		for j in idx + 1 ..< len(params.items) {
			_collect_param_binding_syms(c, file_id, params.items[j].pattern, params.items[j].id, &later_syms)
		}
		if params.rest != nil && params.rest.rest != nil {
			_collect_param_binding_syms(c, file_id, params.rest.rest.argument, params.rest.id, &later_syms)
		}
		if len(own_syms) > 0 || len(later_syms) > 0 || len(body_var_names) > 0 {
			ctx := _Param_Ref_Ctx{
				own_syms       = own_syms[:],
				bound_so_far   = &bound_so_far,
				later_syms     = later_syms[:],
				earlier_names  = earlier_names[:],
				body_var_names = body_var_names[:],
			}
			if p.initializer != nil {
				_scan_param_init_expr(c, file_id, p.initializer, &ctx)
			}
			if !is_simple_bi {
				_scan_param_pattern_exprs(c, file_id, p.pattern, &ctx)
			}
		}
		_collect_pattern_ident_names(p.pattern, &earlier_names)
	}
}

@(private = "file")
_collect_body_hoisted_var_names :: proc(stmts: []ast.Stmt, out: ^[dynamic; $N]string) {
	for s in stmts {
		_collect_stmt_hoisted_var_names(s, out)
	}
}

@(private = "file")
_collect_stmt_hoisted_var_names :: proc(stmt: ast.Stmt, out: ^[dynamic; $N]string) {
	if stmt == nil || len(out^) >= cap(out^) {
		return
	}
	#partial switch s in stmt {
	case ^ast.Variable_Declaration:
		if s != nil && s.kind == .Var {
			for &d in s.declarations {
				_collect_pattern_ident_names(d.binding, out)
			}
		}
	case ^ast.Block_Stmt:
		if s != nil {
			_collect_body_hoisted_var_names(s.body, out)
		}
	case ^ast.If_Stmt:
		if s != nil {
			_collect_stmt_hoisted_var_names(s.consequent, out)
			_collect_stmt_hoisted_var_names(s.alternate, out)
		}
	case ^ast.For_Stmt:
		if s != nil {
			if vd, ok := s.init.(^ast.Variable_Declaration); ok {
				_collect_stmt_hoisted_var_names(vd, out)
			}
			_collect_stmt_hoisted_var_names(s.body, out)
		}
	case ^ast.For_In_Stmt:
		if s != nil {
			if vd, ok := s.left.(^ast.Variable_Declaration); ok {
				_collect_stmt_hoisted_var_names(vd, out)
			}
			_collect_stmt_hoisted_var_names(s.body, out)
		}
	case ^ast.For_Of_Stmt:
		if s != nil {
			if vd, ok := s.left.(^ast.Variable_Declaration); ok {
				_collect_stmt_hoisted_var_names(vd, out)
			}
			_collect_stmt_hoisted_var_names(s.body, out)
		}
	case ^ast.While_Stmt:
		if s != nil {
			_collect_stmt_hoisted_var_names(s.body, out)
		}
	case ^ast.Do_While_Stmt:
		if s != nil {
			_collect_stmt_hoisted_var_names(s.body, out)
		}
	case ^ast.Switch_Stmt:
		if s != nil {
			for cs in s.cases {
				if cs != nil {
					_collect_body_hoisted_var_names(cs.consequent, out)
				}
			}
		}
	case ^ast.Try_Stmt:
		if s != nil {
			if s.block != nil {
				_collect_body_hoisted_var_names(s.block.body, out)
			}
			if s.handler != nil && s.handler.body != nil {
				_collect_body_hoisted_var_names(s.handler.body.body, out)
			}
			if s.finalizer != nil {
				_collect_body_hoisted_var_names(s.finalizer.body, out)
			}
		}
	case ^ast.Labeled_Stmt:
		if s != nil {
			_collect_stmt_hoisted_var_names(s.body, out)
		}
	}
}

@(private = "file")
_collect_pattern_ident_names :: proc(pat: ast.Binding_Pattern, out: ^[dynamic; $N]string) {
	if pat == nil || len(out^) >= cap(out^) {
		return
	}
	switch p in pat {
	case ^ast.Invalid_Binding:
		return
	case ^ast.Binding_Ident:
		if p != nil && len(out^) < cap(out^) {
			append(out, p.name)
		}
	case ^ast.Assignment_Pattern:
		if p != nil {
			_collect_pattern_ident_names(p.left, out)
		}
	case ^ast.Object_Pattern:
		if p != nil {
			for &prop in p.properties {
				_collect_pattern_ident_names(prop.value, out)
			}
			if p.rest != nil {
				_collect_pattern_ident_names(p.rest.argument, out)
			}
		}
	case ^ast.Array_Pattern:
		if p != nil {
			for raw_el in p.elements {
				if el_pat, ok := raw_el.(ast.Binding_Pattern); ok {
					_collect_pattern_ident_names(el_pat, out)
				}
			}
			if p.rest != nil {
				_collect_pattern_ident_names(p.rest.argument, out)
			}
		}
	}
}

@(private = "file")
_scan_param_pattern_exprs :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	pat: ast.Binding_Pattern,
	ctx: ^_Param_Ref_Ctx,
) {
	if pat == nil {
		return
	}
	switch p in pat {
	case ^ast.Invalid_Binding:
		return
	case ^ast.Binding_Ident:
		if p != nil && ctx.bound_so_far != nil && len(ctx.bound_so_far^) < cap(ctx.bound_so_far^) {
			if sym_id := _node_symbol(c, file_id, p.id); sym_id != binder.SYMBOL_ID_NONE {
				append(ctx.bound_so_far, binder.get_canonical_symbol(c.pb, sym_id))
			}
		}
		return
	case ^ast.Assignment_Pattern:
		if p != nil {
			// Evaluate default initializer BEFORE recording left-hand bindings so `{ a = a }`
			// is flagged while `{ a = 0, b = a }` allows referencing `a` in `b`'s initializer.
			_scan_param_init_expr(c, file_id, p.right, ctx)
			_scan_param_pattern_exprs(c, file_id, p.left, ctx)
		}
	case ^ast.Object_Pattern:
		if p != nil {
			for &prop in p.properties {
				if prop.computed {
					if ke, ok := ast.property_key_as_expr(ast.binding_property_key(&prop)); ok {
						_scan_param_init_expr(c, file_id, ke, ctx)
					}
				}
				_scan_param_pattern_exprs(c, file_id, prop.value, ctx)
			}
			if p.rest != nil {
				_scan_param_pattern_exprs(c, file_id, p.rest.argument, ctx)
			}
		}
	case ^ast.Array_Pattern:
		if p != nil {
			for raw_el in p.elements {
				if el_pat, ok := raw_el.(ast.Binding_Pattern); ok {
					_scan_param_pattern_exprs(c, file_id, el_pat, ctx)
				}
			}
			if p.rest != nil {
				_scan_param_pattern_exprs(c, file_id, p.rest.argument, ctx)
			}
		}
	}
}

@(private = "file")
_collect_param_binding_syms :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	pat: ast.Binding_Pattern,
	owner_node: syntax.Node_Id,
	out: ^[dynamic; $N]binder.Symbol_Id,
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
		sym_id := _node_symbol(c, file_id, p.id)
		if sym_id == binder.SYMBOL_ID_NONE && owner_node != syntax.NODE_ID_NONE {
			sym_id = _node_symbol(c, file_id, owner_node)
		}
		if sym_id != binder.SYMBOL_ID_NONE && len(out^) < cap(out^) {
			append(out, binder.get_canonical_symbol(c.pb, sym_id))
		}
	case ^ast.Assignment_Pattern:
		if p != nil {
			_collect_param_binding_syms(c, file_id, p.left, owner_node, out)
		}
	case ^ast.Object_Pattern:
		if p == nil {
			return
		}
		for &prop in p.properties {
			_collect_param_binding_syms(c, file_id, prop.value, syntax.NODE_ID_NONE, out)
		}
		if p.rest != nil {
			_collect_param_binding_syms(c, file_id, p.rest.argument, syntax.NODE_ID_NONE, out)
		}
	case ^ast.Array_Pattern:
		if p == nil {
			return
		}
		for raw_el in p.elements {
			if el_pat, ok := raw_el.(ast.Binding_Pattern); ok {
				_collect_param_binding_syms(c, file_id, el_pat, syntax.NODE_ID_NONE, out)
			}
		}
		if p.rest != nil {
			_collect_param_binding_syms(c, file_id, p.rest.argument, syntax.NODE_ID_NONE, out)
		}
	}
}

@(private = "file")
_scan_param_init_expr :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	expr: ast.Expr,
	ctx: ^_Param_Ref_Ctx,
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
				if ctx.bound_so_far != nil {
					for s in ctx.bound_so_far^ {
						if s == canon {
							return
						}
					}
				}
				for s in ctx.own_syms {
					if s == canon {
						emit_diag(c, file_id, e.span, diag.DIAG_T_DEFINITE_ASSIGNMENT, "param_self_reference", "initialized value", e.name)
						return
					}
				}
				for s in ctx.later_syms {
					if s == canon {
						emit_diag(c, file_id, e.span, diag.DIAG_T_DEFINITE_ASSIGNMENT, "param_forward_reference", "earlier parameter", e.name)
						return
					}
				}
			}
		}
		if len(ctx.body_var_names) > 0 {
			is_earlier := false
			for en in ctx.earlier_names {
				if en == e.name {
					is_earlier = true
					break
				}
			}
			if !is_earlier {
				for bn in ctx.body_var_names {
					if bn == e.name {
						emit_diag(c, file_id, e.span, diag.DIAG_T_DEFINITE_ASSIGNMENT, "param_forward_reference", "earlier parameter", e.name)
						return
					}
				}
			}
		}
	case ^ast.Function_Node, ^ast.Arrow_Function_Expr:
		// Nested function/arrow bodies execute lazily (deferred); references inside them are valid.
		return
	case ^ast.Class_Node:
		if e == nil {
			return
		}
		_scan_param_init_expr(c, file_id, e.super_class, ctx)
		if e.body != nil {
			for elem in e.body.body {
				#partial switch el in elem {
				case ^ast.Property_Definition:
					if el != nil {
						if .Computed in el.flags {
							if ke, ok := ast.property_key_as_expr(el.key); ok {
								_scan_param_init_expr(c, file_id, ke, ctx)
							}
						}
						if (.Static in el.flags) && el.value != nil {
							_scan_param_init_expr(c, file_id, el.value, ctx)
						}
					}
				case ^ast.Accessor_Property:
					if el != nil {
						if .Computed in el.flags {
							if ke, ok := ast.property_key_as_expr(el.key); ok {
								_scan_param_init_expr(c, file_id, ke, ctx)
							}
						}
						if (.Static in el.flags) && el.value != nil {
							_scan_param_init_expr(c, file_id, el.value, ctx)
						}
					}
				case ^ast.Method_Definition:
					if el != nil && (.Computed in el.flags) {
						if ke, ok := ast.property_key_as_expr(el.key); ok {
							_scan_param_init_expr(c, file_id, ke, ctx)
						}
					}
				}
			}
		}
	case ^ast.Paren_Expr:
		if e != nil {
			_scan_param_init_expr(c, file_id, e.expression, ctx)
		}
	case ^ast.Unary_Expr:
		if e != nil {
			_scan_param_init_expr(c, file_id, e.argument, ctx)
		}
	case ^ast.Update_Expr:
		if e != nil {
			if se, ok := _simple_assign_target_as_expr(e.argument); ok {
				_scan_param_init_expr(c, file_id, se, ctx)
			}
		}
	case ^ast.Binary_Expr:
		if e != nil {
			_scan_param_init_expr(c, file_id, e.left, ctx)
			_scan_param_init_expr(c, file_id, e.right, ctx)
		}
	case ^ast.Logical_Expr:
		if e != nil {
			_scan_param_init_expr(c, file_id, e.left, ctx)
			_scan_param_init_expr(c, file_id, e.right, ctx)
		}
	case ^ast.Conditional_Expr:
		if e != nil {
			_scan_param_init_expr(c, file_id, e.test, ctx)
			_scan_param_init_expr(c, file_id, e.consequent, ctx)
			_scan_param_init_expr(c, file_id, e.alternate, ctx)
		}
	case ^ast.Assignment_Expr:
		if e != nil {
			_scan_param_init_expr(c, file_id, e.right, ctx)
		}
	case ^ast.Sequence_Expr:
		if e != nil {
			for sub in e.expressions {
				_scan_param_init_expr(c, file_id, sub, ctx)
			}
		}
	case ^ast.Static_Member_Expr:
		if e != nil {
			_scan_param_init_expr(c, file_id, e.object, ctx)
		}
	case ^ast.Computed_Member_Expr:
		if e != nil {
			_scan_param_init_expr(c, file_id, e.object, ctx)
			_scan_param_init_expr(c, file_id, e.expression, ctx)
		}
	case ^ast.Private_Field_Expr:
		if e != nil {
			_scan_param_init_expr(c, file_id, e.object, ctx)
		}
	case ^ast.Chain_Expr:
		if e != nil {
			switch ce in e.expression {
			case ^ast.Static_Member_Expr:
				_scan_param_init_expr(c, file_id, ce, ctx)
			case ^ast.Computed_Member_Expr:
				_scan_param_init_expr(c, file_id, ce, ctx)
			case ^ast.Private_Field_Expr:
				_scan_param_init_expr(c, file_id, ce, ctx)
			case ^ast.Call_Expr:
				_scan_param_init_expr(c, file_id, ce, ctx)
			case ^ast.Ts_Non_Null_Expr:
				_scan_param_init_expr(c, file_id, ce, ctx)
			}
		}
	case ^ast.Call_Expr:
		if e != nil {
			_scan_param_init_expr(c, file_id, e.callee, ctx)
			for arg in e.arguments {
				if ae, ok := ast.argument_as_expr(arg); ok {
					_scan_param_init_expr(c, file_id, ae, ctx)
				} else if sp_arg, is_sp := arg.(^ast.Spread_Element); is_sp && sp_arg != nil {
					_scan_param_init_expr(c, file_id, sp_arg.argument, ctx)
				}
			}
		}
	case ^ast.New_Expr:
		if e != nil {
			_scan_param_init_expr(c, file_id, e.callee, ctx)
			for arg in e.arguments {
				if ae, ok := ast.argument_as_expr(arg); ok {
					_scan_param_init_expr(c, file_id, ae, ctx)
				} else if sp_arg, is_sp := arg.(^ast.Spread_Element); is_sp && sp_arg != nil {
					_scan_param_init_expr(c, file_id, sp_arg.argument, ctx)
				}
			}
		}
	case ^ast.Array_Expr:
		if e != nil {
			for raw_el in e.elements {
				if ae, ok := ast.array_elem_as_expr(raw_el); ok {
					_scan_param_init_expr(c, file_id, ae, ctx)
				} else if sp_el, is_sp := raw_el.(^ast.Spread_Element); is_sp && sp_el != nil {
					_scan_param_init_expr(c, file_id, sp_el.argument, ctx)
				}
			}
		}
	case ^ast.Object_Expr:
		if e != nil {
			for prop in e.properties {
				#partial switch pr in prop {
				case ^ast.Object_Property:
					if pr != nil {
						if .Computed in pr.flags {
							if ke, ok := ast.property_key_as_expr(pr.key); ok {
								_scan_param_init_expr(c, file_id, ke, ctx)
							}
						}
						_scan_param_init_expr(c, file_id, pr.value, ctx)
					}
				case ^ast.Object_Method_Property:
					if pr != nil && (.Computed in pr.flags) {
						if ke, ok := ast.property_key_as_expr(pr.key); ok {
							_scan_param_init_expr(c, file_id, ke, ctx)
						}
					}
				case ^ast.Spread_Element:
					if pr != nil {
						_scan_param_init_expr(c, file_id, pr.argument, ctx)
					}
				}
			}
		}
	case ^ast.Template_Literal:
		if e != nil {
			for sub in e.expressions {
				_scan_param_init_expr(c, file_id, sub, ctx)
			}
		}
	case ^ast.Tagged_Template_Expr:
		if e != nil {
			_scan_param_init_expr(c, file_id, e.tag, ctx)
			if e.quasi != nil {
				for sub in e.quasi.expressions {
					_scan_param_init_expr(c, file_id, sub, ctx)
				}
			}
		}
	case ^ast.Await_Expr:
		if e != nil {
			_scan_param_init_expr(c, file_id, e.argument, ctx)
		}
	case ^ast.Yield_Expr:
		if e != nil {
			_scan_param_init_expr(c, file_id, e.argument, ctx)
		}
	case ^ast.Ts_As_Expr:
		if e != nil {
			_scan_param_init_expr(c, file_id, e.expression, ctx)
		}
	case ^ast.Ts_Satisfies_Expr:
		if e != nil {
			_scan_param_init_expr(c, file_id, e.expression, ctx)
		}
	case ^ast.Ts_Type_Assertion:
		if e != nil {
			_scan_param_init_expr(c, file_id, e.expression, ctx)
		}
	case ^ast.Ts_Non_Null_Expr:
		if e != nil {
			_scan_param_init_expr(c, file_id, e.expression, ctx)
		}
	}
}

@(private = "file", require_results)
_simple_assign_target_as_expr :: proc "contextless" (target: ast.Simple_Assign_Target) -> (ast.Expr, bool) {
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
	}
	return nil, false
}

// =============================================================================
// Class/Function Overload Compat (TS2394), Static & Multi-Base Compat
// =============================================================================

@(private = "file", require_results)
_is_any_rest_type :: proc "contextless" (c: ^Checker, t: ct.Type_Id) -> bool {
	if t == ct.TYPE_ANY {
		return true
	}
	if ct.store_kind(&c.store, t) == .Object {
		if obj := ct.store_object(&c.store, t); obj != nil {
			targs := ct.object_type_args(&c.store, obj)
			if len(targs) == 1 && targs[0] == ct.TYPE_ANY {
				return true
			}
		}
	}
	return false
}

@(private = "file", require_results)
_sig_all_params_are_any :: proc "contextless" (c: ^Checker, s: ct.Signature) -> bool {
	for p, i in s.params {
		if s.has_rest && i == len(s.params) - 1 {
			if !_is_any_rest_type(c, p.type_id) {
				return false
			}
		} else if p.type_id != ct.TYPE_ANY && p.type_id != ct.TYPE_NONE {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_is_catchall_impl_sig :: proc "contextless" (c: ^Checker, sig_id: ct.Sig_Id) -> bool {
	s := ct.store_signature(&c.store, sig_id)
	if s == nil || len(s.type_params) != 0 || s.min_arg_count != 0 {
		return false
	}
	if s.this_param != ct.TYPE_NONE && s.this_param != ct.TYPE_ANY {
		return false
	}
	if s.return_type != ct.TYPE_ANY && s.return_type != ct.TYPE_NONE {
		return false
	}
	return _sig_all_params_are_any(c, s^)
}

@(private = "file", require_results)
_find_prebuilt_sig_for_node :: proc "contextless" (
	c: ^Checker,
	sigs: []ct.Sig_Id,
	file_id: binder.File_Id,
	node_id: syntax.Node_Id,
) -> ct.Sig_Id {
	for sid in sigs {
		if s := ct.store_signature(&c.store, sid); s != nil {
			if s.decl.file == file_id && s.decl.node == node_id {
				return sid
			}
		}
	}
	return ct.SIG_ID_NONE
}

@(private = "file", require_results)
_sig_param_type_at :: proc(c: ^Checker, s: ct.Signature, idx: int) -> ct.Type_Id {
	if len(s.params) == 0 {
		return ct.TYPE_NONE
	}
	if s.has_rest && idx >= len(s.params) - 1 {
		rest_t := s.params[len(s.params) - 1].type_id
		if rest_t == ct.TYPE_ANY || rest_t == ct.TYPE_ERROR {
			return rest_t
		}
		if ct.store_kind(&c.store, rest_t) == .Tuple {
			if tup := ct.store_tuple(&c.store, rest_t); tup != nil {
				if te, _, ok := _tuple_elem_type_at_index(c, tup, idx - (len(s.params) - 1)); ok {
					return te
				}
			}
			return ct.TYPE_NONE
		}
		if elem_t, ok := get_iterable_element_type(c, rest_t); ok {
			return elem_t
		}
		return ct.TYPE_ANY
	}
	if idx >= len(s.params) {
		return ct.TYPE_NONE
	}
	p := s.params[idx]
	pt := p.type_id
	if p.is_optional && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
		pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
	}
	return pt
}

@(private = "file", require_results)
_overload_return_compatible :: proc(
	c: ^Checker,
	s_ret, t_ret: ct.Type_Id,
	allow_reverse_return: bool = true,
) -> bool {
	if s_ret == ct.TYPE_NONE || t_ret == ct.TYPE_NONE ||
		t_ret == ct.TYPE_VOID || t_ret == ct.TYPE_ANY || s_ret == ct.TYPE_ANY || s_ret == t_ret {
		return true
	}
	if is_type_assignable_to(c, s_ret, t_ret) {
		return true
	}
	if !allow_reverse_return {
		return false
	}
	if is_type_assignable_to(c, t_ret, s_ret) {
		return true
	}
	// Same-symbol generic references (e.g. `ZodTuple<any, null>` vs `ZodTuple<$ZodType[], $ZodType | null>`,
	// `ZodFunction<ZodTuple<any, null>, Out>` vs `ZodFunction<$ZodFunctionIn, Out>`): allow bidirectional
	// comparability when invariant wrapper properties fail strict one-way assignability.
	sh := ct.store_header(&c.store, s_ret)
	th := ct.store_header(&c.store, t_ret)
	if sh != nil && th != nil && sh.kind == .Object && th.kind == .Object &&
		sh.symbol != binder.SYMBOL_ID_NONE && sh.symbol == th.symbol {
		if is_type_comparable_to(c, s_ret, t_ret) || is_type_comparable_to(c, t_ret, s_ret) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_check_sig_compat_pair :: proc(
	c: ^Checker,
	s: ct.Signature,
	t: ct.Signature,
	is_method_or_ctor: bool,
	is_ctor: bool,
	s_all_params_any: bool,
	allow_reverse_return: bool = true,
) -> bool {
	// 1. O(1) arity check: implementation cannot require more arguments than overload accepts.
	if !t.has_rest && int(s.min_arg_count) > len(t.params) {
		return false
	}

	// 2. O(1) fast path when impl accepts `any` for every param and has compatible/matching return.
	if s_all_params_any && (s.this_param == ct.TYPE_NONE || s.this_param == ct.TYPE_ANY) {
		if is_ctor || s.return_type == ct.TYPE_ANY || s.return_type == ct.TYPE_NONE ||
			t.return_type == ct.TYPE_VOID || t.return_type == ct.TYPE_ANY || t.return_type == ct.TYPE_NONE ||
			s.return_type == t.return_type {
			return true
		}
		return _overload_return_compatible(c, s.return_type, t.return_type, allow_reverse_return)
	}

	// 3. Return type compatibility (either direction, or target is `void`).
	if !is_ctor && !_overload_return_compatible(c, s.return_type, t.return_type, allow_reverse_return) {
		return false
	}

	strict_var := c.opts.strict_function_types && !is_method_or_ctor

	// 4. `this` parameter compatibility.
	if s.this_param != ct.TYPE_NONE && s.this_param != ct.TYPE_VOID && t.this_param != ct.TYPE_NONE {
		this_ok := is_type_assignable_to(c, t.this_param, s.this_param)
		if !this_ok && !strict_var {
			this_ok = is_type_assignable_to(c, s.this_param, t.this_param)
		}
		if !this_ok {
			return false
		}
	}

	// 5. Parameter-by-parameter assignability (ignoring return types).
	// Overload-vs-implementation compatibility relates parameters bivariantly (matching TS).
	param_count := max(len(s.params), len(t.params))
	for i in 0 ..< param_count {
		sp_t := _sig_param_type_at(c, s, i)
		if sp_t == ct.TYPE_NONE || sp_t == ct.TYPE_ANY {
			continue
		}
		tp_t := _sig_param_type_at(c, t, i)
		if tp_t == ct.TYPE_NONE || tp_t == ct.TYPE_ANY || sp_t == tp_t {
			continue
		}
		if !is_type_assignable_to(c, tp_t, sp_t) && !is_type_assignable_to(c, sp_t, tp_t) {
			return false
		}
	}
	return true
}

// Match tsgo `isImplementationCompatibleWithOverload(implementation, overload)` lazily:
// check raw/alpha-renamed signatures first in O(1)/zero-instantiation, and ONLY erase
// generic type parameters to `any` when the raw check fails (avoids catastrophic generic
// signature instantiation on Kysely's query-builder overloads!).
@(private = "file", require_results)
_is_impl_compatible_with_overload :: proc(
	c: ^Checker,
	impl_sig_id: ct.Sig_Id,
	ov_sig_id: ct.Sig_Id,
	is_method_or_ctor: bool,
	is_ctor: bool,
	erased_impl_cache: ^ct.Sig_Id,
) -> bool {
	s_ptr := ct.store_signature(&c.store, impl_sig_id)
	t_ptr := ct.store_signature(&c.store, ov_sig_id)
	if s_ptr == nil || t_ptr == nil {
		return true
	}
	s_raw := s_ptr^
	t_raw := t_ptr^

	// Fast O(1) arity failure before any instantiation or erasure.
	if !t_raw.has_rest && int(s_raw.min_arg_count) > len(t_raw.params) {
		return false
	}

	s_all_any := _sig_all_params_are_any(c, s_raw)
	if len(s_raw.type_params) == 0 {
		// Try raw overload first — avoids calling `instantiate_signature` on 99% of overloads!
		// When `t_raw` is generic, only accept sound forward return assignability (`s_ret -> t_ret`)
		// on the un-erased signature; reverse return assignability (`t_ret -> s_ret`) MUST run on
		// the erased overload (`T -> any`) so constrained `Omit<T, K> & { cfg: undefined }` does not
		// falsely match a wider implementation return (`Omit<Base, K> & { cfg: number | undefined }`).
		if _check_sig_compat_pair(c, s_raw, t_raw, is_method_or_ctor, is_ctor, s_all_any, len(t_raw.type_params) == 0) {
			return true
		}
		if len(t_raw.type_params) == 0 {
			return false
		}
		erased_ov_id := _erase_sig_type_params_to_any(c, ov_sig_id)
		et_ptr := ct.store_signature(&c.store, erased_ov_id)
		if et_ptr == nil {
			return true
		}
		return _check_sig_compat_pair(c, s_raw, et_ptr^, is_method_or_ctor, is_ctor, s_all_any, true)
	}

	// Generic implementation signature (e.g. Kysely `selectNoFrom<SE>(...): SelectQueryBuilder<...>`):
	// try alpha-renamed signature comparison FIRST before erasing `SE -> any` so identical
	// generic return types match in O(1) without instantiating `SelectQueryBuilder<..., any>`!
	if _relate_signatures(c, impl_sig_id, ov_sig_id, .Comparable) != .False {
		return true
	}

	// Fallback to tsgo erased-to-`any` comparison (handles `void` return & `recursiveTypesUsedAsFunctionParameters`).
	if erased_impl_cache^ == ct.SIG_ID_NONE {
		erased_impl_cache^ = _erase_sig_type_params_to_any(c, impl_sig_id)
	}
	erased_ov_id := _erase_sig_type_params_to_any(c, ov_sig_id)
	es_ptr := ct.store_signature(&c.store, erased_impl_cache^)
	et_ptr := ct.store_signature(&c.store, erased_ov_id)
	if es_ptr == nil || et_ptr == nil {
		return true
	}
	es := es_ptr^
	return _check_sig_compat_pair(c, es, et_ptr^, is_method_or_ctor, is_ctor, _sig_all_params_are_any(c, es))
}

// TS2394: Verify every immediately preceding matching overload signature on a class method
// or constructor is compatible with its implementation signature.
@(private = "file")
_check_class_method_overloads_compat :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	cls: ^ast.Class_Node,
	impl_idx: int,
	impl_el: ^ast.Method_Definition,
	inst_t: ct.Type_Id,
	ctor_t: ct.Type_Id,
) {
	if cls == nil || cls.body == nil || impl_el == nil || impl_el.value == nil || impl_idx <= 0 {
		return
	}
	impl_is_ctor := impl_el.kind == .Constructor
	impl_static := .Static in impl_el.flags
	impl_key := str.ATOM_NONE
	if !impl_is_ctor {
		ka, kok := _property_key_atom(c, file_id, impl_el.key, .Computed in impl_el.flags)
		if !kok {
			return
		}
		impl_key = ka
	}

	impl_sig := ct.SIG_ID_NONE
	erased_impl := ct.SIG_ID_NONE
	prebuilt_sigs: []ct.Sig_Id
	prebuilt_loaded := false

	// Scan adjacently backwards to find the start of immediately preceding overload signatures (O(K)),
	// then check in declaration order and break on the first TS2394 (matching `tsgo` `checker.go:3702`).
	first_ov := impl_idx
	for j := impl_idx - 1; j >= 0; j -= 1 {
		ov_el, is_md := cls.body.body[j].(^ast.Method_Definition)
		if !is_md || ov_el == nil || ov_el.value == nil || ov_el.value.body != nil {
			break
		}
		if (.Abstract in ov_el.flags) || ov_el.kind != impl_el.kind || (.Static in ov_el.flags) != impl_static {
			break
		}
		if !impl_is_ctor {
			ka, kok := _property_key_atom(c, file_id, ov_el.key, .Computed in ov_el.flags)
			if !kok || ka != impl_key {
				break
			}
		}
		first_ov = j
	}
	if first_ov == impl_idx {
		return
	}

	for j in first_ov ..< impl_idx {
		ov_el := cls.body.body[j].(^ast.Method_Definition)
		if impl_sig == ct.SIG_ID_NONE {
			impl_sig = _build_function_node_signature(c, file_id, impl_el.value, impl_is_ctor)
			if _is_catchall_impl_sig(c, impl_sig) {
				return
			}
		}
		if !prebuilt_loaded {
			prebuilt_loaded = true
			if impl_is_ctor {
				if cobj := ct.store_object(&c.store, ctor_t); cobj != nil {
					prebuilt_sigs = ct.object_construct_sigs(&c.store, cobj)
				}
			} else {
				owner_t := ctor_t if impl_static else inst_t
				if oobj := ct.store_object(&c.store, owner_t); oobj != nil {
					if mp, ok := ct.object_find_prop(&c.store, oobj, impl_key); ok && mp != nil {
						if mobj := ct.store_object(&c.store, mp.type_id); mobj != nil {
							prebuilt_sigs = ct.object_call_sigs(&c.store, mobj)
						}
					}
				}
			}
		}
		ov_sig := _find_prebuilt_sig_for_node(c, prebuilt_sigs, file_id, ov_el.value.id)
		if ov_sig == ct.SIG_ID_NONE {
			ov_sig = _build_function_node_signature(c, file_id, ov_el.value, impl_is_ctor)
		}
		if !_is_impl_compatible_with_overload(c, impl_sig, ov_sig, true, impl_is_ctor, &erased_impl) {
			emit_diag(c, file_id, ov_el.span, diag.DIAG_T_OVERLOAD_INCOMPATIBLE, "overload_incompatible")
			break
		}
	}
}

@(private = "file", require_results)
_prop_is_concrete_class_member :: proc(c: ^Checker, p: ct.Prop_Info) -> bool {
	if p.decl.file == binder.FILE_ID_NONE || p.decl.node == syntax.NODE_ID_NONE {
		return false
	}
	if _is_declaration_file(c, p.decl.file) {
		return false
	}
	f := binder.get_file(c.pb, p.decl.file)
	if f == nil || int(p.decl.node) >= len(f.nodes) {
		return false
	}
	#partial switch n in f.nodes[p.decl.node] {
	case ^ast.Property_Definition:
		return n != nil && (.Declare not_in n.flags)
	case ^ast.Accessor_Property:
		return n != nil && (.Declare not_in n.flags)
	case ^ast.Method_Definition:
		return n != nil
	case ^ast.Formal_Parameter:
		return n != nil
	}
	return false
}

@(private = "file", require_results)
_prop_is_accessor :: proc(c: ^Checker, p: ct.Prop_Info) -> bool {
	if (.Get_Accessor in p.flags) || (.Set_Accessor in p.flags) {
		return true
	}
	if p.decl.file != binder.FILE_ID_NONE && p.decl.node != syntax.NODE_ID_NONE {
		if f := binder.get_file(c.pb, p.decl.file); f != nil && int(p.decl.node) < len(f.nodes) {
			if _, is_acc := f.nodes[p.decl.node].(^ast.Accessor_Property); is_acc {
				return true
			}
		}
	}
	return false
}

// TS2417: Verify derived class static side is compatible with base class static side.
@(private = "file")
_check_static_extends_compat :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	derived_ctor_t: ct.Type_Id,
	base_inst_t: ct.Type_Id,
	fallback_span: sp.Span,
) {
	if c.diags == nil || _should_suppress_diags_for_file(c, file_id) {
		return
	}
	if derived_ctor_t == ct.TYPE_NONE || derived_ctor_t == ct.TYPE_ANY || derived_ctor_t == ct.TYPE_ERROR {
		return
	}
	bh := ct.store_header(&c.store, base_inst_t)
	if bh == nil || bh.symbol == binder.SYMBOL_ID_NONE {
		return
	}
	base_ctor_t := get_type_of_symbol(c, bh.symbol)
	if base_ctor_t == ct.TYPE_NONE || base_ctor_t == ct.TYPE_ANY || base_ctor_t == ct.TYPE_ERROR || base_ctor_t == derived_ctor_t {
		return
	}
	ensure_object_members_resolved(c, derived_ctor_t)
	dobj := ct.store_object(&c.store, derived_ctor_t)
	if dobj == nil {
		return
	}
	dprops := ct.object_props(&c.store, dobj)
	if len(dprops) == 0 || (len(dprops) == 1 && atom_str(c, dprops[0].name) == "prototype") {
		return
	}
	ensure_object_members_resolved(c, base_ctor_t)
	bobj := ct.store_object(&c.store, base_ctor_t)
	if bobj == nil {
		return
	}
	props_stack: [32]ct.Prop_Info = ---
	props, props_heap := _stack_or_heap_copy(dprops, props_stack[:], c.heap_alloc)
	defer if props_heap {
		delete(props, c.heap_alloc)
	}

	for dp in props {
		if .Inherited in dp.flags {
			continue
		}
		if dp.decl.file != file_id && dp.decl.file != binder.FILE_ID_NONE {
			continue
		}
		pname := atom_str(c, dp.name)
		if len(pname) == 0 || pname[0] == '#' || pname == "prototype" {
			continue
		}
		bobj_cur := ct.store_object(&c.store, base_ctor_t)
		bp_ptr, ok := ct.object_find_prop(&c.store, bobj_cur, dp.name)
		if !ok || bp_ptr == nil {
			continue
		}
		bp := bp_ptr^
		if dp.decl == bp.decl {
			continue
		}
		err_span := _decl_span_or_fallback(c, dp.decl, file_id, fallback_span)
		if .Private in bp.flags {
			emit_diag(c, file_id, err_span, diag.DIAG_T_CLASS_IMPLEMENTS, "incompatible_static_override_private", "non-private static base member", pname)
			continue
		}
		if ((.Public in bp.flags) && ((.Private in dp.flags) || (.Protected in dp.flags))) ||
			((.Protected in bp.flags) && (.Private in dp.flags)) {
			emit_diag(c, file_id, err_span, diag.DIAG_T_CLASS_IMPLEMENTS, "incompatible_static_override_visibility", "compatible static visibility", pname)
			continue
		}
		if (.Optional in dp.flags) && (.Optional not_in bp.flags) {
			emit_diag(c, file_id, err_span, diag.DIAG_T_CLASS_IMPLEMENTS, "incompatible_static_override_optional", "required static member", pname)
			continue
		}
		dp_t := dp.type_id
		if (.Optional in dp.flags) && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
			dp_t, _ = ct.make_union2(&c.store, dp_t, ct.TYPE_UNDEFINED)
		}
		bp_t := bp.type_id
		if (.Optional in bp.flags) && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
			bp_t, _ = ct.make_union2(&c.store, bp_t, ct.TYPE_UNDEFINED)
		}
		if !is_type_assignable_to(c, dp_t, bp_t) {
			emit_assign_error(c, file_id, err_span, diag.DIAG_T_CLASS_IMPLEMENTS, dp_t, bp_t, "incompatible_static_override")
		}
	}
}

// TS2320: Interface extending multiple bases cannot simultaneously inherit conflicting members
// from distinct bases (unless explicitly redeclared on the derived interface itself).
// Performance: checks overlapping property names on uninstantiated `_obj_shape_owner` first
// and lazily instantiates ONLY shared properties via `get_instantiated_property_of_ref`!
@(private = "file")
_check_interface_multi_base_conflicts :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	dobj: ^ct.Object_Type_Data,
	derived_this_t: ct.Type_Id,
	bases: []ct.Type_Id,
	fallback_span: sp.Span,
) {
	if len(bases) < 2 {
		return
	}
	_Base_Shape :: struct {
		base_t:     ct.Type_Id,
		owner_t:    ct.Type_Id,
		is_lazy:    bool,
		this_bound: ct.Type_Id,
	}
	shapes_stack: [8]_Base_Shape = ---
	shapes, shapes_heap := _stack_or_heap_alloc(_Base_Shape, shapes_stack[:], len(bases), c.heap_alloc)
	defer if shapes_heap {
		delete(shapes, c.heap_alloc)
	}
	for bt, i in bases {
		if bt == ct.TYPE_NONE || bt == ct.TYPE_ERROR || ct.store_kind(&c.store, bt) != .Object {
			shapes[i] = {}
			continue
		}
		owner, is_lazy := _obj_shape_owner(c, bt)
		if owner == ct.TYPE_NONE {
			shapes[i] = {}
			continue
		}
		if !is_lazy {
			ensure_object_members_resolved(c, owner)
		}
		shapes[i] = _Base_Shape{
			base_t     = bt,
			owner_t    = owner,
			is_lazy    = is_lazy,
			this_bound = ct.TYPE_NONE,
		}
	}

	for i in 0 ..< len(shapes) {
		if shapes[i].owner_t == ct.TYPE_NONE {
			continue
		}
		owner1 := ct.store_object(&c.store, shapes[i].owner_t)
		if owner1 == nil {
			continue
		}
		p1_slice := ct.object_props(&c.store, owner1)
		if len(p1_slice) == 0 {
			continue
		}
		p1_stack: [32]ct.Prop_Info = ---
		p1_snap, p1_heap := _stack_or_heap_copy(p1_slice, p1_stack[:], c.heap_alloc)
		defer if p1_heap {
			delete(p1_snap, c.heap_alloc)
		}

		for j in i + 1 ..< len(shapes) {
			if shapes[j].owner_t == ct.TYPE_NONE || shapes[j].base_t == shapes[i].base_t {
				continue
			}
			for p1_shape in p1_snap {
				// Skip if the derived interface itself explicitly declares this property.
				if dp_ptr, has_own := ct.object_find_prop(&c.store, dobj, p1_shape.name); has_own && dp_ptr != nil && (.Inherited not_in dp_ptr.flags) {
					continue
				}
				// Fast uninstantiated shape check on base j before touching any instantiation!
				owner2 := ct.store_object(&c.store, shapes[j].owner_t)
				if owner2 == nil {
					break
				}
				p2_shape_ptr, found2 := ct.object_find_prop(&c.store, owner2, p1_shape.name)
				if !found2 || p2_shape_ptr == nil {
					continue
				}
				if p1_shape.decl == p2_shape_ptr.decl && p1_shape.type_id == p2_shape_ptr.type_id &&
					!could_contain_type_variables(c, p1_shape.type_id) {
					continue
				}
				// Overlapping property found — lazily instantiate ONLY this property on base i & base j!
				if shapes[i].this_bound == ct.TYPE_NONE {
					shapes[i].this_bound = _instantiate_interface_this_for_implements(c, shapes[i].base_t, derived_this_t)
				}
				if shapes[j].this_bound == ct.TYPE_NONE {
					shapes[j].this_bound = _instantiate_interface_this_for_implements(c, shapes[j].base_t, derived_this_t)
				}
				p1, ok1 := _lookup_base_prop_lazy(c, shapes[i].this_bound, p1_shape.name)
				p2, ok2 := _lookup_base_prop_lazy(c, shapes[j].this_bound, p1_shape.name)
				if !ok1 || !ok2 {
					continue
				}
				if p1.decl == p2.decl && p1.type_id == p2.type_id {
					continue
				}
				// Distinct private/protected declarations conflict across bases.
				if ((.Private in p1.flags) || (.Private in p2.flags)) && p1.decl != p2.decl {
					emit_diag(c, file_id, fallback_span, diag.DIAG_T_CLASS_IMPLEMENTS, "interface_base_conflict", "compatible base member", atom_str(c, p1.name))
					return
				}
				t1 := p1.type_id
				if (.Optional in p1.flags) && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
					t1, _ = ct.make_union2(&c.store, t1, ct.TYPE_UNDEFINED)
				}
				t2 := p2.type_id
				if (.Optional in p2.flags) && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
					t2, _ = ct.make_union2(&c.store, t2, ct.TYPE_UNDEFINED)
				}
				if !is_type_identical_to(c, t1, t2) &&
					!(is_type_assignable_to(c, t1, t2) && is_type_assignable_to(c, t2, t1)) {
					emit_assign_error(c, file_id, fallback_span, diag.DIAG_T_CLASS_IMPLEMENTS, t1, t2, "interface_base_conflict")
					return
				}
			}
		}
	}
}

@(private = "file", require_results)
_interface_extends_clause_count :: proc(c: ^Checker, iface_sym: binder.Symbol_Id) -> int {
	if iface_sym == binder.SYMBOL_ID_NONE {
		return 2
	}
	sym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, iface_sym))
	if sym == nil {
		return 2
	}
	count := 0
	it := binder.symbol_decl_iter(c.pb, sym)
	for dref in binder.symbol_decl_next(&it) {
		f := binder.get_file(c.pb, dref.file)
		if f == nil || dref.node == syntax.NODE_ID_NONE || int(dref.node) >= len(f.nodes) {
			continue
		}
		if iface, is_if := f.nodes[dref.node].(^ast.Ts_Interface_Declaration); is_if && iface != nil {
			count += len(iface.extends)
		}
	}
	return count
}

@(private = "file", require_results)
_lookup_base_prop_lazy :: proc(c: ^Checker, base_t: ct.Type_Id, prop_name: str.Atom) -> (ct.Prop_Info, bool) {
	bf := ct.store_object_flags(&c.store, base_t)
	if (.Reference in bf) && (.Members_Resolved not_in bf) {
		return get_instantiated_property_of_ref(c, base_t, prop_name)
	}
	ensure_object_members_resolved(c, base_t)
	if obj := ct.store_object(&c.store, base_t); obj != nil {
		if p, ok := ct.object_find_prop(&c.store, obj, prop_name); ok && p != nil {
			return p^, true
		}
	}
	return {}, false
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
	sig := ct.store_signature(&c.store, sigs[0])
	if sig == nil || sig.return_type == ct.TYPE_NONE {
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

@(private = "file", require_results)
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

@(private = "file", require_results)
_try_unwrap_generator_type_arg :: proc(
	c: ^Checker,
	ret_t: ct.Type_Id,
	arg_index: int,
	is_async: bool,
	depth: int = 0,
) -> (ct.Type_Id, bool) {
	if ret_t == ct.TYPE_NONE || ret_t == ct.TYPE_ANY || ret_t == ct.TYPE_ERROR || depth >= 8 {
		return ct.TYPE_ANY, false
	}
	h := ct.store_header(&c.store, ret_t)
	if h == nil || h.kind != .Object {
		return ct.TYPE_NONE, false
	}
	obj := ct.store_object(&c.store, ret_t)
	if obj == nil {
		return ct.TYPE_NONE, false
	}
	if .Reference in h.object_flags {
		name := atom_str(c, obj.name)
		if name == "Generator" || name == "AsyncGenerator" ||
			name == "Iterator" || name == "AsyncIterator" ||
			name == "IterableIterator" || name == "AsyncIterableIterator" ||
			name == "Iterable" || name == "AsyncIterable" {
			targs := ct.object_type_args(&c.store, obj)
			if arg_index < len(targs) {
				tr := targs[arg_index]
				// For AsyncGenerator<TYield, TReturn, TNext>, TYield (0) and TReturn (1) are awaited
				// by the async generator protocol, whereas TNext (2) is passed directly into `.next(...)`.
				return unwrap_awaited_type(c, tr) if (is_async && arg_index != 2) else tr, true
			}
			return ct.TYPE_ANY, true
		}
	}
	ensure_object_members_resolved(c, ret_t)
	obj = ct.store_object(&c.store, ret_t)
	base_types := ct.object_base_types(&c.store, obj)
	if obj != nil && len(base_types) > 0 {
		bases_stack: [8]ct.Type_Id = ---
		bases, bases_heap := _stack_or_heap_copy(base_types, bases_stack[:], c.heap_alloc)
		defer if bases_heap {
			delete(bases, c.heap_alloc)
		}
		for bt in bases {
			if unwrapped, ok := _try_unwrap_generator_type_arg(c, bt, arg_index, is_async, depth + 1); ok {
				return unwrapped, true
			}
		}
	}
	return ct.TYPE_NONE, false
}

// TS2322 / TS2741: Verify that a generator instantiation `Generator<Y, R, N>` is assignable
// to the generator function's explicit return type annotation (matching tsgo).
@(private = "file")
_check_generator_return_type_compat :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	span: sp.Span,
	explicit_ret: ct.Type_Id,
	is_async: bool,
) {
	yield_t, has_y := _try_unwrap_generator_type_arg(c, explicit_ret, 0, is_async)
	if !has_y {
		yield_t = ct.TYPE_ANY
	}
	ret_t, has_r := _try_unwrap_generator_type_arg(c, explicit_ret, 1, is_async)
	if !has_r {
		ret_t = yield_t
	}
	next_t, has_n := _try_unwrap_generator_type_arg(c, explicit_ret, 2, is_async)
	if !has_n {
		next_t = ct.TYPE_UNKNOWN
	}
	gen_inst := ct.TYPE_NONE
	primary_name := "AsyncGenerator" if is_async else "Generator"
	has_primary := false
	if atom, ok := lookup_pb_atom(c, primary_name); ok {
		if _, found := binder.symbol_table_pool_get(&c.pb.tables, c.pb.globals, atom); found {
			has_primary = true
		}
	}
	if has_primary {
		gen_inst = make_generator_type(c, yield_t, ret_t, next_t, is_async)
	} else {
		iter_name := "AsyncIterableIterator" if is_async else "IterableIterator"
		if atom, ok := lookup_pb_atom(c, iter_name); ok {
			if sym_id, found := binder.symbol_table_pool_get(&c.pb.tables, c.pb.globals, atom); found {
				if target := get_declared_type_of_symbol(c, sym_id); target != ct.TYPE_NONE && target != ct.TYPE_ERROR {
					args := [1]ct.Type_Id{yield_t}
					if ref, err := ct.make_type_reference(&c.store, target, args[:]); err == nil && ref != ct.TYPE_NONE {
						gen_inst = ref
					}
				}
			}
		}
		if gen_inst == ct.TYPE_NONE {
			gen_inst = make_generator_type(c, yield_t, ret_t, next_t, is_async)
		}
	}
	if gen_inst == ct.TYPE_ANY || gen_inst == ct.TYPE_NONE || gen_inst == ct.TYPE_ERROR {
		return
	}
	_ = check_type_assignable_to(c, gen_inst, explicit_ret, file_id, span)
}

@(private = "file", require_results)
_stmts_have_any_return :: proc(stmts: []ast.Stmt) -> bool {
	for s in stmts {
		if _stmt_has_any_return(s) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_stmt_has_any_return :: proc(stmt: ast.Stmt) -> bool {
	if stmt == nil {
		return false
	}
	#partial switch s in stmt {
	case ^ast.Return_Stmt:
		return s != nil
	case ^ast.Block_Stmt:
		return s != nil && _stmts_have_any_return(s.body)
	case ^ast.If_Stmt:
		return s != nil && (_stmt_has_any_return(s.consequent) || _stmt_has_any_return(s.alternate))
	case ^ast.While_Stmt:
		return s != nil && _stmt_has_any_return(s.body)
	case ^ast.Do_While_Stmt:
		return s != nil && _stmt_has_any_return(s.body)
	case ^ast.For_Stmt:
		return s != nil && _stmt_has_any_return(s.body)
	case ^ast.For_In_Stmt:
		return s != nil && _stmt_has_any_return(s.body)
	case ^ast.For_Of_Stmt:
		return s != nil && _stmt_has_any_return(s.body)
	case ^ast.Labeled_Stmt:
		return s != nil && _stmt_has_any_return(s.body)
	case ^ast.With_Stmt:
		return s != nil && _stmt_has_any_return(s.body)
	case ^ast.Switch_Stmt:
		if s == nil {
			return false
		}
		for cs in s.cases {
			if cs != nil && _stmts_have_any_return(cs.consequent) {
				return true
			}
		}
	case ^ast.Try_Stmt:
		if s == nil {
			return false
		}
		if s.block != nil && _stmts_have_any_return(s.block.body) {
			return true
		}
		if s.handler != nil && s.handler.body != nil && _stmts_have_any_return(s.handler.body.body) {
			return true
		}
		if s.finalizer != nil && _stmts_have_any_return(s.finalizer.body) {
			return true
		}
	}
	return false
}

// TS17005: A constructor cannot contain a `super()` call when its class extends `null`.
@(private = "file")
_check_null_extends_ctor_no_super :: proc(c: ^Checker, file_id: binder.File_Id, ctor_fn: ^ast.Function_Node) {
	if ctor_fn == nil || ctor_fn.body == nil {
		return
	}
	scan := _Derived_Ctor_Scan{
		c                         = c,
		file_id                   = file_id,
		emitted_this_before_super = true, // suppress this-before-super inside null-extending scan
	}
	super_called := false
	_scan_ctor_stmts(&scan, ctor_fn.body.statements, &super_called)
	if scan.found_super {
		emit_diag(c, file_id, ctor_fn.span, diag.DIAG_T_SUPER_CALL_REQUIRED, "super_call_in_null_extends", "no super() call", "super() in class extending null")
	}
}

// TS2611: Class overriding a member of an intersection (mixin) base class as an accessor when
// the base intersection synthesizes a property (either a concrete property on one member or a
// merged property declared on 2+ members of the intersection).
@(private = "file")
_check_intersection_base_accessor_compat :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	base_inter_t: ct.Type_Id,
	props: []ct.Prop_Info,
	fallback_span: sp.Span,
) {
	inter := ct.store_intersection(&c.store, base_inter_t)
	if inter == nil || len(inter.types) == 0 {
		return
	}
	m_stack: [8]ct.Type_Id = ---
	members, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
	defer if m_heap {
		delete(members, c.heap_alloc)
	}
	_check_intersection_base_accessor_compat_members(c, file_id, members, props, fallback_span)
}

@(private = "file")
_check_intersection_base_accessor_compat_members :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	members: []ct.Type_Id,
	props: []ct.Prop_Info,
	fallback_span: sp.Span,
) {
	for dp in props {
		if .Inherited in dp.flags {
			continue
		}
		if dp.decl.file != file_id && dp.decl.file != binder.FILE_ID_NONE {
			continue
		}
		der_is_acc := _prop_is_accessor(c, dp)
		der_is_method := .Method in dp.flags
		hit_count := 0
		has_concrete_prop := false
		has_abstract_or_interface := false
		// Bitwise intersection of constituent accessor kinds (`{.Get_Accessor, .Set_Accessor}`):
		// matching TS `createUnionOrIntersectionProperty`, an intersection of `get` + `get` stays
		// an accessor, whereas `get` + `set` intersects to `{}` and synthesizes a property (TS2611)!
		common_acc_mask := ct.Prop_Flags{.Get_Accessor, .Set_Accessor}
		for m in members {
			if ct.store_kind(&c.store, m) != .Object {
				continue
			}
			ensure_object_members_resolved(c, m)
			mobj := ct.store_object(&c.store, m)
			if mobj == nil {
				continue
			}
			bp_ptr, ok := ct.object_find_prop(&c.store, mobj, dp.name)
			if !ok || bp_ptr == nil || dp.decl == bp_ptr.decl {
				continue
			}
			hit_count += 1
			bp := bp_ptr^
			if (.Abstract in bp.flags) || !_prop_is_concrete_class_member(c, bp) {
				has_abstract_or_interface = true
				break
			}
			if _prop_is_accessor(c, bp) {
				bp_acc := bp.flags & {.Get_Accessor, .Set_Accessor}
				// ES `accessor x = ...` declarations act as both getter and setter.
				if bp_acc == {} {
					bp_acc = {.Get_Accessor, .Set_Accessor}
				}
				common_acc_mask &= bp_acc
			} else if .Method not_in bp.flags {
				has_concrete_prop = true
				common_acc_mask = {}
			} else {
				common_acc_mask = {}
			}
		}
		if hit_count == 0 || has_abstract_or_interface {
			continue
		}
		base_is_accessor := !has_concrete_prop && common_acc_mask != {}
		base_is_property := has_concrete_prop || (hit_count >= 2 && common_acc_mask == {})
		if der_is_acc {
			if base_is_property {
				err_span := _decl_span_or_fallback(c, dp.decl, file_id, fallback_span)
				emit_diag(c, file_id, err_span, diag.DIAG_T_CLASS_IMPLEMENTS, "accessor_overrides_property", "property", atom_str(c, dp.name))
			}
		} else if !der_is_method && (.Abstract not_in dp.flags) && base_is_accessor {
			err_span := _decl_span_or_fallback(c, dp.decl, file_id, fallback_span)
			emit_diag(c, file_id, err_span, diag.DIAG_T_CLASS_IMPLEMENTS, "property_overrides_accessor", "accessor", atom_str(c, dp.name))
		}
	}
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

// =============================================================================
// Final Parity Helpers (Expando Functions, Default-Init Params, Async PromiseLike,
// Destructuring Accessibility/Void/Widening, ES Class Decorators, Export/Iterable)
// =============================================================================

@(private = "file", require_results)
_is_expando_candidate_fn :: proc(c: ^Checker, init_expr: ast.Expr, ann_t: ct.Type_Id) -> bool {
	if init_expr == nil {
		return false
	}
	unw := ast.expr_without_parens(init_expr)
	is_fn_lit := false
	#partial switch _ in unw {
	case ^ast.Arrow_Function_Expr, ^ast.Function_Node:
		is_fn_lit = true
	}
	if !is_fn_lit {
		return false
	}
	// If explicitly annotated as a callable object with zero properties, do NOT allow expando augmentation.
	if ann_t != ct.TYPE_NONE && ct.store_kind(&c.store, ann_t) == .Object {
		ensure_object_members_resolved(c, ann_t)
		if aobj := ct.store_object(&c.store, ann_t); aobj != nil && len(ct.object_props(&c.store, aobj)) == 0 {
			return false
		}
	}
	return true
}

@(private = "file")
_collect_expando_fn_props :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	vd: ^ast.Variable_Declaration,
	var_name: string,
	ann_t: ct.Type_Id,
	expando_props: ^[dynamic; 16]ct.Prop_Info,
) {
	f := binder.get_file(c.pb, file_id)
	if f == nil || vd.id == syntax.NODE_ID_NONE || int(vd.id) >= len(f.parents) {
		return
	}
	par_id := f.parents[vd.id]
	if par_id == syntax.NODE_ID_NONE || int(par_id) >= len(f.nodes) {
		return
	}
	sib_stmts: []ast.Stmt
	#partial switch par in f.nodes[par_id] {
	case ^ast.Block_Stmt:
		if par != nil {
			sib_stmts = par.body
		}
	case ^ast.Function_Body:
		if par != nil {
			sib_stmts = par.statements
		}
	case ^ast.Program:
		if par != nil {
			sib_stmts = par.body
		}
	case ^ast.Switch_Case:
		if par != nil {
			sib_stmts = par.consequent
		}
	}
	if len(sib_stmts) < 2 {
		return
	}
	my_idx := -1
	for st, idx in sib_stmts {
		if ast.stmt_id(st) == vd.id {
			my_idx = idx
			break
		}
	}
	if my_idx < 0 || my_idx + 1 >= len(sib_stmts) {
		return
	}

	stmt_loop: for i in my_idx + 1 ..< len(sib_stmts) {
		#partial switch _ in sib_stmts[i] {
		case ^ast.Return_Stmt, ^ast.Throw_Stmt:
			break stmt_loop
		}
		es, is_es := sib_stmts[i].(^ast.Expr_Stmt)
		if !is_es || es == nil {
			continue
		}
		ae, is_ae := ast.expr_without_parens(es.expression).(^ast.Assignment_Expr)
		if !is_ae || ae == nil || ae.op != .Assign {
			continue
		}
		prop_name := ""
		obj_ir: ^ast.Ident_Ref
		#partial switch lhs in ae.left {
		case ^ast.Static_Member_Expr:
			if lhs != nil && !lhs.optional {
				if ir, ok := ast.expr_without_parens(lhs.object).(^ast.Ident_Ref); ok {
					obj_ir = ir
					prop_name = lhs.property.name
				}
			}
		case ^ast.Computed_Member_Expr:
			if lhs != nil && !lhs.optional {
				if ir, ok := ast.expr_without_parens(lhs.object).(^ast.Ident_Ref); ok {
					if sl, is_sl := ast.expr_without_parens(lhs.expression).(^ast.String_Literal); is_sl && sl != nil {
						obj_ir = ir
						prop_name = string(sl.value)
					}
				}
			}
		}
		if obj_ir == nil || obj_ir.name != var_name || len(prop_name) == 0 {
			continue
		}
		prop_atom := intern_str(c, prop_name)
		prop_ctx := ct.TYPE_NONE
		if ann_t != ct.TYPE_NONE {
			if ap, found := get_property_of_type(c, ann_t, prop_atom); found {
				prop_ctx = ap.type_id
			}
		}
		save_diags := c.diags
		c.diags = nil
		c.flow_state.eval_depth += 1
		rhs_t := check_expr(c, file_id, ae.right, prop_ctx)
		c.flow_state.eval_depth -= 1
		c.diags = save_diags
		if prop_ctx == ct.TYPE_NONE {
			rhs_t = widen_fresh_type(c, rhs_t)
		}
		replaced := false
		for &ep in expando_props {
			if ep.name == prop_atom {
				ep.type_id = rhs_t
				replaced = true
				break
			}
		}
		if !replaced && len(expando_props) < cap(expando_props) {
			append(expando_props, ct.Prop_Info{
				name    = prop_atom,
				type_id = rhs_t,
			})
		}
	}
}

@(private = "file", require_results)
_make_prelim_expando_fn_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	init_expr: ast.Expr,
	expando_props: []ct.Prop_Info,
) -> ct.Type_Id {
	prelim_id, err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	if err != nil {
		return ct.TYPE_ANY
	}
	mb := member_builder_push(c)
	defer member_builder_pop(c, mb)
	unw := ast.expr_without_parens(init_expr)
	#partial switch fn in unw {
	case ^ast.Function_Node:
		if fn != nil {
			sig_id := _build_signature_from_parts(c, file_id, fn.id, fn.type_parameters, fn.this_param, fn.params, fn.return_type, false, false)
			if sig := ct.store_signature(&c.store, sig_id); sig != nil && fn.return_type == nil {
				sig.return_type = ct.TYPE_ANY
			}
			member_builder_add_call_sig(c, mb, sig_id)
		}
	case ^ast.Arrow_Function_Expr:
		if fn != nil {
			sig_id := _build_signature_from_parts(c, file_id, fn.id, fn.type_parameters, nil, fn.params, fn.return_type, false, false)
			if sig := ct.store_signature(&c.store, sig_id); sig != nil && fn.return_type == nil {
				sig.return_type = ct.TYPE_ANY
			}
			member_builder_add_call_sig(c, mb, sig_id)
		}
	}
	for ep in expando_props {
		member_builder_add_prop(c, mb, ep)
	}
	member_builder_freeze(c, prelim_id, mb)
	return prelim_id
}

@(private = "file", require_results)
_combine_callable_with_expando_props :: proc(
	c: ^Checker,
	init_t: ct.Type_Id,
	expando_props: []ct.Prop_Info,
) -> ct.Type_Id {
	if init_t == ct.TYPE_NONE || init_t == ct.TYPE_ERROR || init_t == ct.TYPE_ANY || len(expando_props) == 0 {
		return init_t
	}
	if ct.store_kind(&c.store, init_t) != .Object {
		return init_t
	}
	init_obj := ct.store_object(&c.store, init_t)
	if init_obj == nil || len(ct.object_call_sigs(&c.store, init_obj)) == 0 {
		return init_t
	}
	// Construct combined callable+expando-properties anonymous object.
	comb_id, err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	if err != nil {
		return init_t
	}
	init_obj = ct.store_object(&c.store, init_t)
	if init_obj == nil {
		return init_t
	}
	mb := member_builder_push(c)
	defer member_builder_pop(c, mb)
	for sig_id in ct.object_call_sigs(&c.store, init_obj) {
		member_builder_add_call_sig(c, mb, sig_id)
	}
	for sig_id in ct.object_construct_sigs(&c.store, init_obj) {
		member_builder_add_construct_sig(c, mb, sig_id)
	}
	for p in ct.object_props(&c.store, init_obj) {
		member_builder_add_prop(c, mb, p)
	}
	for ep in expando_props {
		member_builder_add_prop(c, mb, ep)
	}
	member_builder_freeze(c, comb_id, mb)
	return comb_id
}

@(private = "file")
_maybe_refine_never_fn_init :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	init_expr: ast.Expr,
	init_t: ct.Type_Id,
) -> bool {
	if init_expr == nil || ct.store_kind(&c.store, init_t) != .Object {
		return false
	}
	body: ^ast.Function_Body
	is_async := false
	is_gen := false
	has_ret_ann := false
	#partial switch fn in ast.expr_without_parens(init_expr) {
	case ^ast.Arrow_Function_Expr:
		if fn == nil {
			return false
		}
		has_ret_ann = fn.return_type != nil
		is_async = .Async in fn.flags
		body, _ = fn.body.(^ast.Function_Body)
	case ^ast.Function_Node:
		if fn == nil {
			return false
		}
		has_ret_ann = fn.return_type != nil
		is_async = .Async in fn.flags
		is_gen = .Generator in fn.flags
		body = fn.body
	case:
		return false
	}
	if has_ret_ann || is_gen || body == nil || len(body.statements) == 0 {
		return false
	}
	if _stmts_have_any_return(body.statements) {
		return false
	}
	if !stmt_list_terminates_with_flow(c, file_id, body.statements) {
		return false
	}
	obj := ct.store_object(&c.store, init_t)
	if obj == nil {
		return false
	}
	sigs := ct.object_call_sigs(&c.store, obj)
	if len(sigs) != 1 {
		return false
	}
	if sig := ct.store_signature(&c.store, sigs[0]); sig != nil {
		never_ret := make_promise_type(c, ct.TYPE_NEVER) if is_async else ct.TYPE_NEVER
		if sig.return_type == ct.TYPE_VOID || (is_async && unwrap_awaited_type(c, sig.return_type) == ct.TYPE_VOID) {
			sig.return_type = never_ret
			return true
		}
	}
	return false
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

@(private = "file", require_results)
_type_contains_void :: proc(c: ^Checker, t: ct.Type_Id) -> bool {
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
_type_includes_undefined :: proc(c: ^Checker, t: ct.Type_Id) -> bool {
	if t == ct.TYPE_UNDEFINED || t == ct.TYPE_VOID || t == ct.TYPE_ANY || t == ct.TYPE_UNKNOWN {
		return true
	}
	if ct.store_kind(&c.store, t) == .Union {
		if u := ct.store_union(&c.store, t); u != nil {
			for m in u.types {
				if m == ct.TYPE_UNDEFINED || m == ct.TYPE_VOID {
					return true
				}
			}
		}
	}
	return false
}

@(private = "package", require_results)
_strip_undefined_for_default :: proc(c: ^Checker, t: ct.Type_Id) -> ct.Type_Id {
	if t == ct.TYPE_UNDEFINED {
		return ct.TYPE_NEVER
	}
	if ct.store_kind(&c.store, t) != .Union {
		return t
	}
	u := ct.store_union(&c.store, t)
	if u == nil || len(u.types) == 0 {
		return t
	}
	has_undef := false
	for m in u.types {
		if m == ct.TYPE_UNDEFINED {
			has_undef = true
			break
		}
	}
	if !has_undef {
		return t
	}
	kept_stack: [16]ct.Type_Id = ---
	kept, kept_heap := _stack_or_heap_alloc(ct.Type_Id, kept_stack[:], len(u.types), c.heap_alloc)
	defer if kept_heap {
		delete(kept, c.heap_alloc)
	}
	n := 0
	for m in u.types {
		if m != ct.TYPE_UNDEFINED && n < len(kept) {
			kept[n] = m
			n += 1
		}
	}
	if n == 0 {
		return ct.TYPE_NEVER
	}
	res, _ := ct.make_union(&c.store, kept[:n])
	return res
}

@(private = "file", require_results)
_strip_undefined_from_type :: proc(c: ^Checker, t: ct.Type_Id) -> ct.Type_Id {
	if t == ct.TYPE_UNDEFINED {
		return ct.TYPE_UNDEFINED
	}
	if ct.store_kind(&c.store, t) != .Union {
		return t
	}
	u := ct.store_union(&c.store, t)
	if u == nil || len(u.types) == 0 {
		return t
	}
	has_undef := false
	for m in u.types {
		if m == ct.TYPE_UNDEFINED {
			has_undef = true
			break
		}
	}
	if !has_undef {
		return t
	}
	kept_stack: [16]ct.Type_Id = ---
	kept, kept_heap := _stack_or_heap_alloc(ct.Type_Id, kept_stack[:], len(u.types), c.heap_alloc)
	defer if kept_heap {
		delete(kept, c.heap_alloc)
	}
	n := 0
	for m in u.types {
		if m != ct.TYPE_UNDEFINED && n < len(kept) {
			kept[n] = m
			n += 1
		}
	}
	if n == 0 {
		return t
	}
	res, _ := ct.make_union(&c.store, kept[:n])
	return res
}

@(private = "file", require_results)
_make_promise_like_type :: proc(c: ^Checker, elem_t: ct.Type_Id) -> ct.Type_Id {
	_ensure_globals_cached(c)
	if c.global_promise_like_sym == binder.SYMBOL_ID_NONE {
		return ct.TYPE_NONE
	}
	pl_decl := get_declared_type_of_symbol(c, c.global_promise_like_sym)
	if pl_decl == ct.TYPE_NONE || pl_decl == ct.TYPE_ERROR {
		return ct.TYPE_NONE
	}
	args := [1]ct.Type_Id{elem_t}
	ref, _ := ct.make_type_reference(&c.store, pl_decl, args[:])
	return ref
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
_is_builtin_type_keyword_name :: proc "contextless" (name: string) -> bool {
	switch name {
	case "string", "number", "boolean", "symbol", "bigint", "void", "never", "unknown", "any", "object", "undefined", "null":
		return true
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

@(private = "file")
_check_es_class_decorators :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	decorators: []^ast.Decorator,
) {
	for dec in decorators {
		if dec == nil || dec.expression == nil {
			continue
		}
		dec_t := check_expr(c, file_id, dec.expression)
		if dec_t == ct.TYPE_NONE || dec_t == ct.TYPE_ANY || dec_t == ct.TYPE_ERROR {
			continue
		}
		sbuf: _Sig_Buf
		defer _sig_buf_destroy(&sbuf)
		_collect_signatures_buf(c, dec_t, false, &sbuf)
		sigs := _sig_buf_slice(&sbuf)
		if len(sigs) == 0 {
			continue
		}
		// Stage-3 ES class decorators receive 2 arguments: `(value, context)`.
		// Reject decorators whose every signature requires > 2 arguments (TS1238).
		any_accepts_two := false
		for sid in sigs {
			if sp := ct.store_signature(&c.store, sid); sp != nil {
				if sp.min_arg_count <= 2 {
					any_accepts_two = true
					break
				}
			}
		}
		if !any_accepts_two {
			emit_diag(c, file_id, dec.span, diag.DIAG_T_ARG_COUNT_MISMATCH, "decorator_arg_count", "at most 2 parameters", "3+ required parameters")
		}
	}
}
