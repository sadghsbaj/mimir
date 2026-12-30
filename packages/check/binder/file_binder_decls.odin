#+vet explicit-allocators
package binder

import "base:intrinsics"
import "base:runtime"
import "mimir:ast"
import "mimir:diag"
import "mimir:str"
import "mimir:syntax"

// =============================================================================
// Declarations & Bindings
// =============================================================================

@(private = "package")
_bind_var_decl :: proc(b: ^File_Binder, d: ^ast.Variable_Declaration, parent_id: syntax.Node_Id) {
	if d == nil {
		return
	}
	_record_node(b, d.id, d, parent_id)
	is_exported := _should_export_current(b)
	b.export_next_decl = false
	b.export_next_type = false

	is_var := d.kind == .Var
	flags: Check_Symbol_Flags
	excludes: Check_Symbol_Flags
	container := b.block_container
	if is_var {
		flags = {.Function_Scoped_Variable}
		// TS2323: `export var` cannot be redeclared at top-level of a non-ambient external module.
		if is_exported && b.is_external_module && b.container_sym == b.module_symbol && !b.is_declaration_file && !b.in_ambient && !d.declare {
			excludes = SYMBOL_VALUE_MASK
		} else {
			excludes = SYMBOL_EXCLUDES_FUNCTION_SCOPED_VAR
		}
		container = b.var_container
	} else {
		flags = {.Block_Scoped_Variable}
		if d.kind == .Const || d.kind == .Using || d.kind == .Await_Using {
			flags += {.Const_Variable}
		}
		if !b.is_declaration_file && !b.in_ambient {
			if d.kind == .Using {
				b.has_using_decl = true
			} else if d.kind == .Await_Using {
				b.has_await_using_decl = true
			}
		}
		excludes = SYMBOL_EXCLUDES_BLOCK_SCOPED_VAR
	}
	if d.declare || b.in_ambient {
		flags += {.Ambient}
	}

	check_strict_decl := !(d.declare || b.in_ambient)
	check_var_hoist := is_var && !b.is_declaration_file && !b.in_ambient && !d.declare && b.block_container != b.var_container
	for &decl in d.declarations {
		_record_node(b, decl.id, &decl, d.id)
		_set_node_flow(b, decl.id, b.fb.current_flow)

		if bi, is_ident := decl.binding.(^ast.Binding_Ident); is_ident && bi != nil {
			_record_node(b, bi.id, bi, decl.id)
			if check_strict_decl {
				_check_strict_binding_name(b, bi.name, bi.span)
			}
			atom := _intern_copy(b, bi.name)
			if intrinsics.unlikely(check_var_hoist) {
				_check_var_hoist_block_conflict(b, atom, bi.name, bi.span)
			}
			sym_id := _declare_in_scope(b, container, atom, flags, excludes, decl.id, is_exported)
			_set_node_symbol(b, decl.id, sym_id)
			_set_node_symbol(b, bi.id, sym_id)
		} else {
			_bind_binding_pattern(b, decl.binding, decl.id, container, flags, excludes, is_exported, false, check_strict_decl)
		}

		_bind_type_annotation(b, decl.type_annotation, decl.id)
		if decl.init != nil {
			_bind_expr(b, decl.init, decl.id)
		}

		// Record assignment flow for initialized variables or for-in / for-of targets.
		if decl.init != nil || b.in_for_in_or_of {
			_bind_initialized_var_flow(b, &decl)
		}
	}
}

@(private = "file")
_bind_initialized_var_flow :: proc "contextless" (b: ^File_Binder, decl: ^ast.Variable_Declarator) {
	if b.is_declaration_file {
		return
	}
	if _, is_ident := decl.binding.(^ast.Binding_Ident); is_ident {
		b.fb.current_flow = flow_create_mutation(&b.fb, {.Assignment}, b.fb.current_flow, decl.id)
		return
	}
	_bind_pattern_assignment_flow(b, decl.binding)
}

@(private = "file")
_bind_pattern_assignment_flow :: proc "contextless" (b: ^File_Binder, pat: ast.Binding_Pattern) {
	if pat == nil {
		return
	}
	switch p in pat {
	case ^ast.Invalid_Binding:
	case ^ast.Binding_Ident:
		if p != nil {
			b.fb.current_flow = flow_create_mutation(&b.fb, {.Assignment}, b.fb.current_flow, p.id)
		}
	case ^ast.Assignment_Pattern:
		if p != nil {
			_bind_pattern_assignment_flow(b, p.left)
		}
	case ^ast.Object_Pattern:
		if p != nil {
			for &prop in p.properties {
				_bind_pattern_assignment_flow(b, prop.value)
			}
			if p.rest != nil {
				_bind_pattern_assignment_flow(b, p.rest.argument)
			}
		}
	case ^ast.Array_Pattern:
		if p != nil {
			for elem in p.elements {
				switch e in elem {
				case ^ast.Elision:
				case ast.Binding_Pattern:
					_bind_pattern_assignment_flow(b, e)
				}
			}
			if p.rest != nil {
				_bind_pattern_assignment_flow(b, p.rest.argument)
			}
		}
	}
}

@(private = "package")
_bind_binding_pattern :: proc(
	b: ^File_Binder,
	pat: ast.Binding_Pattern,
	parent_id: syntax.Node_Id,
	scope_container: syntax.Node_Id,
	flags: Check_Symbol_Flags,
	excludes: Check_Symbol_Flags,
	is_exported: bool,
	is_param: bool,
	check_strict: bool = false,
) {
	if pat == nil {
		return
	}
	switch p in pat {
	case ^ast.Invalid_Binding:
		if p != nil {
			_record_node(b, p.id, p, parent_id)
		}
	case ^ast.Binding_Ident:
		if p != nil {
			_record_node(b, p.id, p, parent_id)
			if check_strict {
				_check_strict_binding_name(b, p.name, p.span)
			}
			atom := _intern_copy(b, p.name)
			sym_id: Symbol_Id
			if is_param {
				tbl := _ensure_locals(b, scope_container)
				sym_id = _declare_in_table(b, tbl, SYMBOL_ID_NONE, atom, flags, excludes, p.id)
			} else {
				if intrinsics.unlikely((.Function_Scoped_Variable in flags) && !b.is_declaration_file && !b.in_ambient && b.block_container != b.var_container) {
					_check_var_hoist_block_conflict(b, atom, p.name, p.span)
				}
				sym_id = _declare_in_scope(b, scope_container, atom, flags, excludes, p.id, is_exported)
			}
			_set_node_symbol(b, p.id, sym_id)
		}
	case ^ast.Assignment_Pattern:
		if p != nil {
			_record_node(b, p.id, p, parent_id)
			_bind_binding_pattern(b, p.left, p.id, scope_container, flags, excludes, is_exported, is_param, check_strict)
			_bind_expr(b, p.right, p.id)
		}
	case ^ast.Object_Pattern:
		if p != nil {
			_record_node(b, p.id, p, parent_id)
			for &prop in p.properties {
				_record_node(b, prop.id, &prop, p.id)
				_bind_property_key(b, ast.binding_property_key(&prop), prop.id, prop.computed)
				_bind_binding_pattern(b, prop.value, prop.id, scope_container, flags, excludes, is_exported, is_param, check_strict)
			}
			if p.rest != nil {
				_record_node(b, p.rest.id, p.rest, p.id)
				_bind_binding_pattern(b, p.rest.argument, p.rest.id, scope_container, flags, excludes, is_exported, is_param, check_strict)
			}
		}
	case ^ast.Array_Pattern:
		if p != nil {
			_record_node(b, p.id, p, parent_id)
			for elem in p.elements {
				switch e in elem {
				case ^ast.Elision:
					if e != nil {
						_record_node(b, e.id, e, p.id)
					}
				case ast.Binding_Pattern:
					_bind_binding_pattern(b, e, p.id, scope_container, flags, excludes, is_exported, is_param, check_strict)
				}
			}
			if p.rest != nil {
				_record_node(b, p.rest.id, p.rest, p.id)
				_bind_binding_pattern(b, p.rest.argument, p.rest.id, scope_container, flags, excludes, is_exported, is_param, check_strict)
			}
		}
	}
}

@(private = "package")
_bind_function_decl :: proc(b: ^File_Binder, fn: ^ast.Function_Node, parent_id: syntax.Node_Id) {
	if fn == nil {
		return
	}
	save_scope := _push_scope(b, fn.id)
	_record_node(b, fn.id, fn, parent_id)
	is_exported := _should_export_current(b)
	b.export_next_decl = false
	b.export_next_type = false

	flags := Check_Symbol_Flags{.Function}
	is_ambient_fn := .Declare in fn.flags || b.in_ambient
	if is_ambient_fn {
		flags += {.Ambient}
	}
	has_impl := fn.body != nil
	if .Async in fn.flags && is_ambient_fn {
		_emit_binder_error(b, diag.DIAG_T_INVALID_MODIFIER, fn.span, "async_in_ambient", "async")
	}
	if .Generator in fn.flags {
		if is_ambient_fn {
			_emit_binder_error(b, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, fn.span, "generator_in_ambient", "*")
		} else if !has_impl {
			_emit_binder_error(b, diag.DIAG_T_UNEXPECTED_TS_SYNTAX, fn.span, "generator_overload", "*")
		} else if (.Async not_in fn.flags) && fn.return_type == nil && !b.is_declaration_file {
			b.has_untyped_sync_generator = true
		}
	}

	if fn.name != nil {
		_record_node(b, fn.name.id, fn.name, fn.id)
		if !(.Declare in fn.flags || b.in_ambient) {
			_check_strict_binding_name(b, fn.name.name, fn.name.span)
		}
		atom := _intern_copy(b, fn.name.name)
		sym_id := _declare_in_scope(
			b,
			b.block_container,
			atom,
			flags,
			SYMBOL_EXCLUDES_FUNCTION,
			fn.id,
			is_exported,
			true,
			has_impl,
		)
		_set_node_symbol(b, fn.id, sym_id)
		_set_node_symbol(b, fn.name.id, sym_id)
		if has_impl && !b.is_declaration_file && !b.in_ambient && (.Declare not_in fn.flags) && sym_id != SYMBOL_ID_NONE {
			_check_dup_function_impl(b, sym_id, fn.id, fn.name.span, fn.name.name)
		}
	}

	_bind_function_inner(b, fn, false)
	b.current_scope = save_scope
}

@(private = "package")
_bind_function_expr :: #force_no_inline proc(b: ^File_Binder, fn: ^ast.Function_Node, parent_id: syntax.Node_Id) {
	if fn == nil {
		return
	}
	save_scope := b.current_scope
	if fn.name != nil {
		// ECMA-262 §15.2.5: bind the function expression's own name in a dedicated
		// intermediate lexical scope wrapping the parameter/body scope so parameters
		// and body `let`/`const`/`var` cleanly shadow it without duplicate errors.
		_ = _push_scope(b, fn.name.id)
		_record_node(b, fn.name.id, fn.name, fn.id)
		if !b.in_ambient {
			_check_strict_binding_name(b, fn.name.name, fn.name.span)
		}
		name_tbl := _ensure_locals(b, fn.name.id)
		atom := _intern_copy(b, fn.name.name)
		sym_id := _declare_in_table(b, name_tbl, SYMBOL_ID_NONE, atom, {.Function}, SYMBOL_EXCLUDES_FUNCTION, fn.id)
		_set_node_symbol(b, fn.id, sym_id)
		_set_node_symbol(b, fn.name.id, sym_id)
	}
	_ = _push_scope(b, fn.id)
	_record_node(b, fn.id, fn, parent_id)
	if (.Generator in fn.flags) && (.Async not_in fn.flags) && fn.body != nil && fn.return_type == nil && !b.is_declaration_file && !b.in_ambient {
		b.has_untyped_sync_generator = true
	}
	_bind_function_inner(b, fn, true)
	b.current_scope = save_scope
}

@(private = "file")
_bind_function_inner :: proc(b: ^File_Binder, fn: ^ast.Function_Node, is_closure: bool) {
	save_var := b.var_container
	save_block := b.block_container
	save_fn_param := b.fn_param_container
	save_fn_body := b.fn_body_container
	save_cont_sym := b.container_sym
	save_exp_ctx := b.in_export_context
	save_ambient := b.in_ambient
	save_strict := b.in_strict
	save_jump_boundary := b.jump_boundary
	save_iter_depth := b.iter_depth
	save_switch_depth := b.switch_depth
	save_flow := b.fb.current_flow
	save_break := b.fb.break_target
	save_cont := b.fb.continue_target
	save_ret := b.fb.return_target
	save_exc := b.fb.exception_target
	save_labels_len := len(b.fb.active_labels)

	b.var_container = fn.id
	b.block_container = fn.id
	b.fn_param_container = syntax.NODE_ID_NONE
	b.fn_body_container = syntax.NODE_ID_NONE
	b.container_sym = SYMBOL_ID_NONE
	b.in_export_context = false
	if .Declare in fn.flags {
		b.in_ambient = true
	}
	has_fn_use_strict := fn.body != nil && _directives_have_use_strict(fn.body.directives)
	if has_fn_use_strict {
		b.in_strict = true
		if !b.is_declaration_file && !b.in_ambient {
			_check_use_strict_simple_params(b, fn.params)
		}
	}
	b.jump_boundary = len(b.label_stack)
	b.iter_depth = 0
	b.switch_depth = 0

	enclosing := save_flow if is_closure else FLOW_ID_NONE
	if !b.is_declaration_file {
		b.fb.current_flow = flow_create_start(&b.fb, fn.id, enclosing)
		b.fb.break_target = FLOW_ID_NONE
		b.fb.continue_target = FLOW_ID_NONE
		b.fb.return_target = FLOW_ID_NONE
		b.fb.exception_target = FLOW_ID_NONE
	}

	_bind_type_param_decl(b, fn.type_parameters, fn.id, fn.id)
	_bind_this_param(b, fn.this_param, fn.id)
	allow_pp := b.in_constructor && fn.body != nil && !b.in_ambient
	_bind_formal_params(b, fn.params, fn.id, fn.id, allow_pp, !b.in_ambient, fn.body != nil, fn.return_type)
	_bind_type_annotation(b, fn.return_type, fn.id)

	if fn.body != nil {
		// ECMA-262 / TS: Function body has a nested scope under parameter/return-type scope so
		// parameter initializers and return type annotations cannot resolve body declarations.
		save_body_scope := _push_scope(b, fn.body.id)
		_record_node(b, fn.body.id, fn.body, fn.id)
		b.var_container = fn.body.id
		b.block_container = fn.body.id
		b.fn_param_container = fn.id
		b.fn_body_container = fn.body.id
		for d in fn.body.directives {
			_bind_directive(b, d, fn.body.id)
		}
		_bind_stmt_list(b, fn.body.statements, fn.body.id)
		b.current_scope = save_body_scope
	}

	if !b.is_declaration_file {
		if len(b.fb.active_labels) != save_labels_len {
			(^runtime.Raw_Dynamic_Array)(&b.fb.active_labels).len = save_labels_len
		}
		b.fb.current_flow = save_flow
		b.fb.break_target = save_break
		b.fb.continue_target = save_cont
		b.fb.return_target = save_ret
		b.fb.exception_target = save_exc
	}
	b.var_container = save_var
	b.block_container = save_block
	b.fn_param_container = save_fn_param
	b.fn_body_container = save_fn_body
	b.container_sym = save_cont_sym
	b.in_export_context = save_exp_ctx
	b.in_ambient = save_ambient
	b.in_strict = save_strict
	b.jump_boundary = save_jump_boundary
	b.iter_depth = save_iter_depth
	b.switch_depth = save_switch_depth
}

@(private = "package")
_bind_arrow_function :: #force_no_inline proc(b: ^File_Binder, fn: ^ast.Arrow_Function_Expr, parent_id: syntax.Node_Id) {
	if fn == nil {
		return
	}
	save_scope := _push_scope(b, fn.id)
	_record_node(b, fn.id, fn, parent_id)

	save_var := b.var_container
	save_block := b.block_container
	save_fn_param := b.fn_param_container
	save_fn_body := b.fn_body_container
	save_cont_sym := b.container_sym
	save_exp_ctx := b.in_export_context
	save_strict := b.in_strict
	save_jump_boundary := b.jump_boundary
	save_iter_depth := b.iter_depth
	save_switch_depth := b.switch_depth
	save_flow := b.fb.current_flow
	save_break := b.fb.break_target
	save_cont := b.fb.continue_target
	save_ret := b.fb.return_target
	save_exc := b.fb.exception_target
	save_labels_len := len(b.fb.active_labels)

	b.var_container = fn.id
	b.block_container = fn.id
	b.fn_param_container = syntax.NODE_ID_NONE
	b.fn_body_container = syntax.NODE_ID_NONE
	b.container_sym = SYMBOL_ID_NONE
	b.in_export_context = false
	if body_blk, is_blk := fn.body.(^ast.Function_Body); is_blk && body_blk != nil && _directives_have_use_strict(body_blk.directives) {
		b.in_strict = true
		if !b.is_declaration_file && !b.in_ambient {
			_check_use_strict_simple_params(b, fn.params)
		}
	}
	b.jump_boundary = len(b.label_stack)
	b.iter_depth = 0
	b.switch_depth = 0

	if !b.is_declaration_file {
		b.fb.current_flow = flow_create_start(&b.fb, fn.id, save_flow)
		b.fb.break_target = FLOW_ID_NONE
		b.fb.continue_target = FLOW_ID_NONE
		b.fb.return_target = FLOW_ID_NONE
		b.fb.exception_target = FLOW_ID_NONE
	}

	_bind_type_param_decl(b, fn.type_parameters, fn.id, fn.id)
	_bind_formal_params(b, fn.params, fn.id, fn.id, false, !b.in_ambient)
	_bind_type_annotation(b, fn.return_type, fn.id)

	switch body in fn.body {
	case ^ast.Function_Body:
		if body != nil {
			save_body_scope := _push_scope(b, body.id)
			_record_node(b, body.id, body, fn.id)
			b.var_container = body.id
			b.block_container = body.id
			b.fn_param_container = fn.id
			b.fn_body_container = body.id
			for d in body.directives {
				_bind_directive(b, d, body.id)
			}
			_bind_stmt_list(b, body.statements, body.id)
			b.current_scope = save_body_scope
		}
	case ast.Expr:
		_bind_expr(b, body, fn.id)
	}

	if !b.is_declaration_file {
		if len(b.fb.active_labels) != save_labels_len {
			(^runtime.Raw_Dynamic_Array)(&b.fb.active_labels).len = save_labels_len
		}
		b.fb.current_flow = save_flow
		b.fb.break_target = save_break
		b.fb.continue_target = save_cont
		b.fb.return_target = save_ret
		b.fb.exception_target = save_exc
	}
	b.var_container = save_var
	b.block_container = save_block
	b.fn_param_container = save_fn_param
	b.fn_body_container = save_fn_body
	b.container_sym = save_cont_sym
	b.in_export_context = save_exp_ctx
	b.in_strict = save_strict
	b.jump_boundary = save_jump_boundary
	b.iter_depth = save_iter_depth
	b.switch_depth = save_switch_depth
	b.current_scope = save_scope
}

@(private = "file")
_bind_this_param :: proc(b: ^File_Binder, tp: ^ast.Ts_This_Parameter, parent_id: syntax.Node_Id) {
	if tp == nil {
		return
	}
	_record_node(b, tp.id, tp, parent_id)
	_bind_type_annotation(b, tp.type_annotation, tp.id)
}

@(private = "file", require_results)
_ts_type_has_type_query :: proc "contextless" (ty: ast.Ts_Type, depth: int = 0) -> bool {
	if ty == nil {
		return false
	}
	if depth >= 32 {
		// Conservative fallback on deeply nested types: keep full param symbols.
		return true
	}
	switch t in ty {
	case ^ast.Invalid_Ts_Type,
		^ast.Ts_Any_Keyword,
		^ast.Ts_BigInt_Keyword,
		^ast.Ts_Boolean_Keyword,
		^ast.Ts_Intrinsic_Keyword,
		^ast.Ts_Never_Keyword,
		^ast.Ts_Null_Keyword,
		^ast.Ts_Number_Keyword,
		^ast.Ts_Object_Keyword,
		^ast.Ts_String_Keyword,
		^ast.Ts_Symbol_Keyword,
		^ast.Ts_This_Type,
		^ast.Ts_Undefined_Keyword,
		^ast.Ts_Unknown_Keyword,
		^ast.Ts_Void_Keyword,
		^ast.Jsdoc_Unknown_Type,
		^ast.Ts_Literal_Type:
		return false
	case ^ast.Ts_Type_Query:
		return t != nil
	case ^ast.Ts_Array_Type:
		return t != nil && _ts_type_has_type_query(t.element_type, depth + 1)
	case ^ast.Ts_Parenthesized_Type:
		return t != nil && _ts_type_has_type_query(t.type_annotation, depth + 1)
	case ^ast.Ts_Type_Operator:
		return t != nil && _ts_type_has_type_query(t.type_annotation, depth + 1)
	case ^ast.Ts_Type_Predicate:
		return t != nil && _ts_type_has_type_query(t.type_annotation, depth + 1)
	case ^ast.Jsdoc_Nullable_Type:
		return t != nil && _ts_type_has_type_query(t.type_annotation, depth + 1)
	case ^ast.Jsdoc_Non_Nullable_Type:
		return t != nil && _ts_type_has_type_query(t.type_annotation, depth + 1)
	case ^ast.Ts_Indexed_Access_Type:
		return t != nil && (_ts_type_has_type_query(t.object_type, depth + 1) || _ts_type_has_type_query(t.index_type, depth + 1))
	case ^ast.Ts_Conditional_Type:
		return t != nil && (
			_ts_type_has_type_query(t.check_type, depth + 1) ||
			_ts_type_has_type_query(t.extends_type, depth + 1) ||
			_ts_type_has_type_query(t.true_type, depth + 1) ||
			_ts_type_has_type_query(t.false_type, depth + 1)
		)
	case ^ast.Ts_Infer_Type:
		if t != nil && t.type_parameter != nil {
			return _ts_type_has_type_query(t.type_parameter.constraint, depth + 1) ||
				_ts_type_has_type_query(t.type_parameter.default_type, depth + 1)
		}
		return false
	case ^ast.Ts_Mapped_Type:
		if t == nil {
			return false
		}
		if t.type_parameter != nil {
			if _ts_type_has_type_query(t.type_parameter.constraint, depth + 1) ||
				_ts_type_has_type_query(t.type_parameter.default_type, depth + 1) {
				return true
			}
		}
		return _ts_type_has_type_query(t.name_type, depth + 1) || _ts_type_has_type_query(t.type_annotation, depth + 1)
	case ^ast.Ts_Union_Type:
		if t != nil {
			for sub in t.types {
				if _ts_type_has_type_query(sub, depth + 1) {
					return true
				}
			}
		}
		return false
	case ^ast.Ts_Intersection_Type:
		if t != nil {
			for sub in t.types {
				if _ts_type_has_type_query(sub, depth + 1) {
					return true
				}
			}
		}
		return false
	case ^ast.Ts_Template_Literal_Type:
		if t != nil {
			for sub in t.types {
				if _ts_type_has_type_query(sub, depth + 1) {
					return true
				}
			}
		}
		return false
	case ^ast.Ts_Tuple_Type:
		if t != nil {
			for elem in t.element_types {
				if _ts_tuple_elem_has_type_query(elem, depth + 1) {
					return true
				}
			}
		}
		return false
	case ^ast.Ts_Named_Tuple_Member:
		return t != nil && _ts_tuple_elem_has_type_query(t.element_type, depth + 1)
	case ^ast.Ts_Type_Reference:
		if t != nil && t.type_arguments != nil {
			for arg in t.type_arguments.params {
				if _ts_type_has_type_query(arg, depth + 1) {
					return true
				}
			}
		}
		return false
	case ^ast.Ts_Import_Type:
		if t != nil && t.type_arguments != nil {
			for arg in t.type_arguments.params {
				if _ts_type_has_type_query(arg, depth + 1) {
					return true
				}
			}
		}
		return false
	case ^ast.Ts_Function_Type:
		if t == nil {
			return false
		}
		if t.this_param != nil && _ts_type_has_type_query(t.this_param.type_annotation, depth + 1) {
			return true
		}
		return _ts_type_params_has_type_query(t.type_parameters, depth + 1) ||
			_formal_params_has_type_query(t.params, depth + 1) ||
			_ts_type_has_type_query(t.return_type, depth + 1)
	case ^ast.Ts_Constructor_Type:
		if t == nil {
			return false
		}
		return _ts_type_params_has_type_query(t.type_parameters, depth + 1) ||
			_formal_params_has_type_query(t.params, depth + 1) ||
			_ts_type_has_type_query(t.return_type, depth + 1)
	case ^ast.Ts_Type_Literal:
		if t != nil {
			for m in t.members {
				switch s in m {
				case ^ast.Ts_Property_Signature:
					if s != nil && _ts_type_has_type_query(s.type_annotation, depth + 1) {
						return true
					}
				case ^ast.Ts_Method_Signature:
					if s != nil {
						if (s.this_param != nil && _ts_type_has_type_query(s.this_param.type_annotation, depth + 1)) ||
							_ts_type_params_has_type_query(s.type_parameters, depth + 1) ||
							_formal_params_has_type_query(s.params, depth + 1) ||
							_ts_type_has_type_query(s.return_type, depth + 1) {
							return true
						}
					}
				case ^ast.Ts_Call_Signature_Declaration:
					if s != nil {
						if (s.this_param != nil && _ts_type_has_type_query(s.this_param.type_annotation, depth + 1)) ||
							_ts_type_params_has_type_query(s.type_parameters, depth + 1) ||
							_formal_params_has_type_query(s.params, depth + 1) ||
							_ts_type_has_type_query(s.return_type, depth + 1) {
							return true
						}
					}
				case ^ast.Ts_Construct_Signature_Declaration:
					if s != nil {
						if _ts_type_params_has_type_query(s.type_parameters, depth + 1) ||
							_formal_params_has_type_query(s.params, depth + 1) ||
							_ts_type_has_type_query(s.return_type, depth + 1) {
							return true
						}
					}
				case ^ast.Ts_Index_Signature:
					if s != nil {
						if _ts_type_has_type_query(s.type_annotation, depth + 1) {
							return true
						}
						for p in s.parameters {
							if p != nil && _ts_type_has_type_query(p.type_annotation, depth + 1) {
								return true
							}
						}
					}
				}
			}
		}
		return false
	}
	return false
}

@(private = "file", require_results)
_ts_tuple_elem_has_type_query :: proc "contextless" (elem: ast.Ts_Tuple_Elem, depth: int) -> bool {
	if e, is_opt := elem.(^ast.Ts_Optional_Type); is_opt {
		return e != nil && _ts_type_has_type_query(e.type_annotation, depth + 1)
	}
	if e, is_rest := elem.(^ast.Ts_Rest_Type); is_rest {
		return e != nil && _ts_type_has_type_query(e.type_annotation, depth + 1)
	}
	if ty, ok := ast.ts_tuple_elem_as_type(elem); ok {
		return _ts_type_has_type_query(ty, depth + 1)
	}
	return false
}

@(private = "file", require_results)
_ts_type_params_has_type_query :: proc "contextless" (tpd: ^ast.Ts_Type_Parameter_Declaration, depth: int) -> bool {
	if tpd == nil {
		return false
	}
	for &tp in tpd.params {
		if _ts_type_has_type_query(tp.constraint, depth + 1) || _ts_type_has_type_query(tp.default_type, depth + 1) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_formal_params_has_type_query :: proc "contextless" (params: ^ast.Formal_Parameters, depth: int) -> bool {
	if params == nil {
		return false
	}
	for &p in params.items {
		if _ts_type_has_type_query(p.type_annotation, depth + 1) {
			return true
		}
	}
	if params.rest != nil && _ts_type_has_type_query(params.rest.type_annotation, depth + 1) {
		return true
	}
	return false
}

@(private = "file", require_results)
_dts_sig_needs_param_syms :: proc "contextless" (
	b: ^File_Binder,
	params: ^ast.Formal_Parameters,
	return_type: ast.Ts_Type,
) -> bool {
	if params == nil {
		return false
	}
	for &p in params.items {
		if p.initializer != nil {
			return true
		}
	}
	if b.program != nil && .Ts_Type_Query not_in b.program.present_kinds {
		return false
	}
	return _formal_params_has_type_query(params, 0) || _ts_type_has_type_query(return_type, 0)
}

@(private = "file")
_bind_formal_params :: proc(
	b: ^File_Binder,
	params: ^ast.Formal_Parameters,
	parent_id: syntax.Node_Id,
	scope_container: syntax.Node_Id,
	allow_param_props: bool,
	check_strict_params: bool = false,
	allow_initializers: bool = true,
	return_type: ast.Ts_Type = nil,
) {
	if params == nil {
		return
	}
	_record_node(b, params.id, params, parent_id)
	// Perf Opt 2a: In ambient `.d.ts` bodyless signatures without `typeof param` or initializers,
	// skip allocating per-signature `Symbol_Table` containers and `Check_Symbol` entries for formal
	// parameters while still recording AST nodes and binding all type annotations cleanly.
	skip_param_syms := b.is_declaration_file && !allow_param_props && !allow_initializers && !_dts_sig_needs_param_syms(b, params, return_type)
	for &p in params.items {
		_record_node(b, p.id, &p, params.id)
		for dec in p.decorators {
			if !b.is_declaration_file && dec != nil {
				_emit_binder_error(b, diag.DIAG_T_INVALID_DECORATOR_TARGET, dec.span, "decorator_not_valid_here")
			}
			_bind_decorator(b, dec, p.id)
		}
		has_param_prop_mod := p.accessibility != .None || .Readonly in p.flags || .Override in p.flags
		if has_param_prop_mod && !allow_param_props && !b.is_declaration_file {
			_emit_binder_error(b, diag.DIAG_T_PARAM_PROP_NO_IMPL, p.span, "parameter_property_not_allowed")
		}
		param_flags := Check_Symbol_Flags{.Function_Scoped_Variable}
		if .Optional in p.flags {
			param_flags += {.Optional}
		}
		if bi, is_ident := p.pattern.(^ast.Binding_Ident); is_ident && bi != nil {
			_record_node(b, bi.id, bi, p.id)
			if !skip_param_syms {
				if check_strict_params {
					_check_strict_binding_name(b, bi.name, bi.span)
				}
				atom := _intern_copy(b, bi.name)
				tbl := _ensure_locals(b, scope_container)
				sym_id := _declare_in_table(b, tbl, SYMBOL_ID_NONE, atom, param_flags, SYMBOL_EXCLUDES_PARAMETER, p.id)
				_set_node_symbol(b, p.id, sym_id)
				_set_node_symbol(b, bi.id, sym_id)

				// Constructor parameter property: `constructor(public x: number)`
				is_param_prop := allow_param_props && has_param_prop_mod
				if is_param_prop && b.class_sym != SYMBOL_ID_NONE {
					prop_flags := Check_Symbol_Flags{.Property}
					prop_flags |= _accessibility_to_flag(p.accessibility)
					if .Readonly in p.flags {
						prop_flags += {.Readonly}
					}
					if .Optional in p.flags {
						prop_flags += {.Optional}
					}
					mem_tbl := _ensure_members(b, b.class_sym)
					_ = _declare_in_table(b, mem_tbl, b.class_sym, atom, prop_flags, SYMBOL_EXCLUDES_PROPERTY, p.id, true, false, .Class_Body)
				}
			}
		} else {
			if has_param_prop_mod && allow_param_props && !b.is_declaration_file {
				_emit_binder_error(b, diag.DIAG_T_PARAM_PROP_NO_IMPL, p.span, "parameter_property_destructuring")
			}
			_bind_binding_pattern(b, p.pattern, p.id, scope_container, param_flags, SYMBOL_EXCLUDES_PARAMETER, false, true, check_strict_params)
		}
		_bind_type_annotation(b, p.type_annotation, p.id)
		if p.initializer != nil {
			if !allow_initializers && !b.is_declaration_file {
				_emit_binder_error(b, diag.DIAG_T_UNEXPECTED_TS_SYNTAX, p.span, "param_initializer_in_signature")
			}
			_bind_expr(b, p.initializer, p.id)
		}
	}
	if params.rest != nil {
		r := params.rest
		_record_node(b, r.id, r, params.id)
		for dec in r.decorators {
			if !b.is_declaration_file && dec != nil {
				_emit_binder_error(b, diag.DIAG_T_INVALID_DECORATOR_TARGET, dec.span, "decorator_not_valid_here")
			}
			_bind_decorator(b, dec, r.id)
		}
		if r.rest != nil {
			_record_node(b, r.rest.id, r.rest, r.id)
			if skip_param_syms {
				if bi, is_ident := r.rest.argument.(^ast.Binding_Ident); is_ident && bi != nil {
					_record_node(b, bi.id, bi, r.rest.id)
				} else {
					_bind_binding_pattern(
						b,
						r.rest.argument,
						r.rest.id,
						scope_container,
						{.Function_Scoped_Variable},
						SYMBOL_EXCLUDES_PARAMETER,
						false,
						true,
						check_strict_params,
					)
				}
			} else {
				_bind_binding_pattern(
					b,
					r.rest.argument,
					r.rest.id,
					scope_container,
					{.Function_Scoped_Variable},
					SYMBOL_EXCLUDES_PARAMETER,
					false,
					true,
					check_strict_params,
				)
			}
		}
		_bind_type_annotation(b, r.type_annotation, r.id)
	}
}

@(private = "package")
_bind_class :: #force_no_inline proc(b: ^File_Binder, cls: ^ast.Class_Node, parent_id: syntax.Node_Id, is_decl: bool) {
	if cls == nil {
		return
	}
	save_scope := _push_scope(b, cls.id)
	defer b.current_scope = save_scope
	_record_node(b, cls.id, cls, parent_id)
	is_exported := is_decl && _should_export_current(b)
	if is_decl {
		b.export_next_decl = false
		b.export_next_type = false
	}

	for dec in cls.decorators {
		if !b.is_declaration_file && (.Declare in cls.flags || b.in_ambient) && dec != nil {
			_emit_binder_error(b, diag.DIAG_T_INVALID_DECORATOR_TARGET, dec.span, "decorator_not_valid_here")
		}
		_bind_decorator(b, dec, cls.id)
	}

	flags := Check_Symbol_Flags{.Class}
	if .Abstract in cls.flags {
		flags += {.Abstract}
	}
	if .Declare in cls.flags || b.in_ambient {
		flags += {.Ambient}
	}

	cls_sym: Symbol_Id
	if cls.name != nil {
		_record_node(b, cls.name.id, cls.name, cls.id)
		if !b.is_declaration_file {
			_check_predefined_type_name(b, cls.name.name, cls.name.span)
		}
		if !(.Declare in cls.flags || b.in_ambient) {
			_check_strict_binding_name(b, cls.name.name, cls.name.span)
		}
		atom := _intern_copy(b, cls.name.name)
		if is_decl {
			cls_sym = _declare_in_scope(b, b.block_container, atom, flags, SYMBOL_EXCLUDES_CLASS, cls.id, is_exported)
		} else {
			tbl := _ensure_locals(b, cls.id)
			cls_sym = _declare_in_table(b, tbl, SYMBOL_ID_NONE, atom, flags, SYMBOL_EXCLUDES_CLASS, cls.id)
		}
		_set_node_symbol(b, cls.id, cls_sym)
		_set_node_symbol(b, cls.name.id, cls_sym)
	} else {
		cls_sym = _new_symbol(b, str.ATOM_EMPTY, flags, SYMBOL_ID_NONE, Node_Ref{file = b.file_id, node = cls.id})
		_set_node_symbol(b, cls.id, cls_sym)
	}

	save_class := b.class_sym
	save_class_body := b.cur_class_body_id
	save_ambient := b.in_ambient
	save_exp_ctx := b.in_export_context
	save_strict := b.in_strict
	b.class_sym = cls_sym
	b.cur_class_body_id = cls.body.id if cls.body != nil else syntax.NODE_ID_NONE
	if .Declare in cls.flags {
		b.in_ambient = true
	}
	b.in_export_context = false
	b.in_strict = true

	_bind_type_param_decl(b, cls.type_parameters, cls.id, cls.id)
	if cls.super_class != nil {
		_bind_expr(b, cls.super_class, cls.id)
	}
	_bind_type_arg_instantiation(b, cls.super_type_arguments, cls.id)
	for impl in cls.implements {
		if impl == nil {
			continue
		}
		_record_node(b, impl.id, impl, cls.id)
		_bind_ts_type_name(b, impl.expression, impl.id)
		_bind_type_arg_instantiation(b, impl.type_arguments, impl.id)
	}

	if cls.body != nil {
		_record_node(b, cls.body.id, cls.body, cls.id)
		computed_count := 0
		has_bodyless_or_multi_ctor := false
		seen_ctor := false
		check_body := !b.is_declaration_file
		for elem in cls.body.body {
			if check_body {
				#partial switch el in elem {
				case ^ast.Method_Definition:
					if el != nil {
						if .Computed in el.flags {
							computed_count += 1
						}
						if el.kind == .Constructor {
							if seen_ctor || el.value == nil || el.value.body == nil {
								has_bodyless_or_multi_ctor = true
							}
							seen_ctor = true
						} else if el.value == nil || el.value.body == nil {
							has_bodyless_or_multi_ctor = true
						}
					}
				case ^ast.Property_Definition:
					if el != nil && (.Computed in el.flags) {
						computed_count += 1
					}
				case ^ast.Accessor_Property:
					if el != nil && (.Computed in el.flags) {
						computed_count += 1
					}
				}
			}
			_bind_class_element(b, elem, cls.body.id, cls_sym)
		}
		if check_body {
			if intrinsics.unlikely(has_bodyless_or_multi_ctor) && !b.in_ambient {
				_check_class_body_overloads(b, cls)
			}
			if intrinsics.unlikely(computed_count >= 2) {
				_check_class_computed_symbol_dups(b, cls.body.body)
			}
		}
	}

	b.class_sym = save_class
	b.cur_class_body_id = save_class_body
	b.in_ambient = save_ambient
	b.in_export_context = save_exp_ctx
	b.in_strict = save_strict
}

@(private = "file")
_bind_class_element :: proc(b: ^File_Binder, elem: ast.Class_Element, parent_id: syntax.Node_Id, cls_sym: Symbol_Id) {
	if elem == nil {
		return
	}
	switch el in elem {
	case ^ast.Static_Block:
		if el == nil {
			return
		}
		save_scope := _push_scope(b, el.id)
		_record_node(b, el.id, el, parent_id)
		save_var := b.var_container
		save_block := b.block_container
		save_cont_sym := b.container_sym
		save_jump_boundary := b.jump_boundary
		save_iter_depth := b.iter_depth
		save_switch_depth := b.switch_depth
		save_flow := b.fb.current_flow
		save_break := b.fb.break_target
		save_cont := b.fb.continue_target
		save_ret := b.fb.return_target
		save_exc := b.fb.exception_target

		b.var_container = el.id
		b.block_container = el.id
		b.container_sym = SYMBOL_ID_NONE
		b.jump_boundary = len(b.label_stack)
		b.iter_depth = 0
		b.switch_depth = 0
		if !b.is_declaration_file {
			b.fb.current_flow = flow_create_start(&b.fb, el.id)
			b.fb.break_target = FLOW_ID_NONE
			b.fb.continue_target = FLOW_ID_NONE
			b.fb.return_target = FLOW_ID_NONE
			b.fb.exception_target = FLOW_ID_NONE
		}

		_bind_stmt_list(b, el.body, el.id)

		if !b.is_declaration_file {
			b.fb.current_flow = save_flow
			b.fb.break_target = save_break
			b.fb.continue_target = save_cont
			b.fb.return_target = save_ret
			b.fb.exception_target = save_exc
		}
		b.var_container = save_var
		b.block_container = save_block
		b.container_sym = save_cont_sym
		b.jump_boundary = save_jump_boundary
		b.iter_depth = save_iter_depth
		b.switch_depth = save_switch_depth
		b.current_scope = save_scope

	case ^ast.Method_Definition:
		if el == nil {
			return
		}
		_record_node(b, el.id, el, parent_id)
		has_body := el.value != nil && el.value.body != nil
		if el.value != nil {
			is_amb_method := b.in_ambient || (.Declare in el.flags)
			if .Async in el.value.flags && is_amb_method {
				_emit_binder_error(b, diag.DIAG_T_INVALID_MODIFIER, el.span, "async_in_ambient", "async")
			}
			if .Generator in el.value.flags {
				if is_amb_method {
					_emit_binder_error(b, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, el.span, "generator_in_ambient", "*")
				} else if !has_body && (.Abstract not_in el.flags) {
					_emit_binder_error(b, diag.DIAG_T_UNEXPECTED_TS_SYNTAX, el.span, "generator_overload", "*")
				} else if has_body && (.Async not_in el.value.flags) && el.value.return_type == nil && !b.is_declaration_file {
					b.has_untyped_sync_generator = true
				}
			}
		}
		for dec in el.decorators {
			if !b.is_declaration_file && dec != nil {
				if !has_body || .Abstract in el.flags || .Declare in el.flags || b.in_ambient {
					tag := "decorator_not_valid_here" if (.Abstract in el.flags && (el.kind == .Get || el.kind == .Set)) else "decorator_requires_implementation"
					_emit_binder_error(b, diag.DIAG_T_INVALID_DECORATOR_TARGET, dec.span, tag)
				}
			}
			_bind_decorator(b, dec, el.id)
		}
		if !b.is_declaration_file && b.is_ts && (.Static in el.flags) {
			is_static_ctor := el.kind == .Constructor
			if !is_static_ctor && el.kind == .Method && (.Computed not_in el.flags) {
				if id, ok := el.key.(^ast.Ident_Name); ok && id != nil && id.name == "constructor" {
					is_static_ctor = true
				}
			}
			if is_static_ctor {
				_emit_binder_error(b, diag.DIAG_T_INVALID_MODIFIER, el.span, "static_constructor", "static")
			}
		}
		if !b.is_declaration_file && el.kind == .Set && el.value != nil && el.value.params != nil && len(el.value.params.items) > 0 {
			p0 := &el.value.params.items[0]
			if .Optional in p0.flags {
				_emit_binder_error(b, diag.DIAG_P_INVALID_GETTER_SETTER, p0.span, "setter_optional_param")
			}
			if p0.initializer != nil {
				_emit_binder_error(b, diag.DIAG_P_INVALID_GETTER_SETTER, p0.span, "setter_param_initializer")
			}
		}
		_bind_property_key(b, el.key, el.id, .Computed in el.flags)

		if el.kind != .Constructor && cls_sym != SYMBOL_ID_NONE {
			if name_atom, has_name := _property_key_atom(b, el.key, .Computed in el.flags); has_name {
				m_flags: Check_Symbol_Flags
				m_excludes: Check_Symbol_Flags
				#partial switch el.kind {
				case .Get:
					m_flags = {.Get_Accessor}
					m_excludes = SYMBOL_EXCLUDES_GET_ACCESSOR
				case .Set:
					m_flags = {.Set_Accessor}
					m_excludes = SYMBOL_EXCLUDES_SET_ACCESSOR
				case:
					m_flags = {.Method}
					m_excludes = SYMBOL_EXCLUDES_METHOD
				}
				m_flags |= _class_member_flags(el.flags, el.accessibility)
				if b.in_ambient {
					m_flags += {.Ambient}
				}
				is_static := .Static in el.flags
				tbl := _ensure_exports(b, cls_sym) if is_static else _ensure_members(b, cls_sym)
				if !b.is_declaration_file {
					if _, is_priv := el.key.(^ast.Private_Ident); is_priv {
						other_tbl := _ensure_members(b, cls_sym) if is_static else _ensure_exports(b, cls_sym)
						_check_same_class_private_cross_side(b, other_tbl, name_atom, el.id)
					}
				}
				sym_id := _declare_in_table(b, tbl, cls_sym, name_atom, m_flags, m_excludes, el.id, true, has_body, .Class_Body)
				_set_node_symbol(b, el.id, sym_id)
			}
		}

		if el.value != nil {
			save_val_scope := _push_scope(b, el.value.id)
			_record_node(b, el.value.id, el.value, el.id)
			save_ctor := b.in_constructor
			b.in_constructor = el.kind == .Constructor
			_bind_function_inner(b, el.value, false)
			b.in_constructor = save_ctor
			b.current_scope = save_val_scope
		}

	case ^ast.Property_Definition:
		if el == nil {
			return
		}
		_record_node(b, el.id, el, parent_id)
		for dec in el.decorators {
			if !b.is_declaration_file && dec != nil && (.Abstract in el.flags || .Declare in el.flags || b.in_ambient) {
				_emit_binder_error(b, diag.DIAG_T_INVALID_DECORATOR_TARGET, dec.span, "decorator_not_valid_here")
			}
			_bind_decorator(b, dec, el.id)
		}
		_bind_property_key(b, el.key, el.id, .Computed in el.flags)
		if cls_sym != SYMBOL_ID_NONE {
			if name_atom, has_name := _property_key_atom(b, el.key, .Computed in el.flags); has_name {
				p_flags := Check_Symbol_Flags{.Property} | _class_member_flags(el.flags, el.accessibility)
				if b.in_ambient {
					p_flags += {.Ambient}
				}
				is_static := .Static in el.flags
				tbl := _ensure_exports(b, cls_sym) if is_static else _ensure_members(b, cls_sym)
				if !b.is_declaration_file {
					if _, is_priv := el.key.(^ast.Private_Ident); is_priv {
						other_tbl := _ensure_members(b, cls_sym) if is_static else _ensure_exports(b, cls_sym)
						_check_same_class_private_cross_side(b, other_tbl, name_atom, el.id)
					}
				}
				sym_id := _declare_in_table(b, tbl, cls_sym, name_atom, p_flags, SYMBOL_EXCLUDES_PROPERTY, el.id, true, false, .Class_Body)
				_set_node_symbol(b, el.id, sym_id)
			}
		}
		_bind_type_annotation(b, el.type_annotation, el.id)
		if el.value != nil {
			_bind_expr(b, el.value, el.id)
		}

	case ^ast.Accessor_Property:
		if el == nil {
			return
		}
		_record_node(b, el.id, el, parent_id)
		for dec in el.decorators {
			if !b.is_declaration_file && dec != nil && (.Abstract in el.flags || .Declare in el.flags || b.in_ambient) {
				_emit_binder_error(b, diag.DIAG_T_INVALID_DECORATOR_TARGET, dec.span, "decorator_not_valid_here")
			}
			_bind_decorator(b, dec, el.id)
		}
		_bind_property_key(b, el.key, el.id, .Computed in el.flags)
		if cls_sym != SYMBOL_ID_NONE {
			if name_atom, has_name := _property_key_atom(b, el.key, .Computed in el.flags); has_name {
				p_flags := Check_Symbol_Flags{.Property, .Get_Accessor, .Set_Accessor} |
					_class_member_flags(el.flags, el.accessibility)
				if b.in_ambient {
					p_flags += {.Ambient}
				}
				is_static := .Static in el.flags
				tbl := _ensure_exports(b, cls_sym) if is_static else _ensure_members(b, cls_sym)
				if !b.is_declaration_file {
					if _, is_priv := el.key.(^ast.Private_Ident); is_priv {
						other_tbl := _ensure_members(b, cls_sym) if is_static else _ensure_exports(b, cls_sym)
						_check_same_class_private_cross_side(b, other_tbl, name_atom, el.id)
					}
				}
				sym_id := _declare_in_table(b, tbl, cls_sym, name_atom, p_flags, SYMBOL_EXCLUDES_PROPERTY, el.id, true, false, .Class_Body)
				_set_node_symbol(b, el.id, sym_id)
			}
		}
		_bind_type_annotation(b, el.type_annotation, el.id)
		if el.value != nil {
			_bind_expr(b, el.value, el.id)
		}

	case ^ast.Ts_Index_Signature:
		_bind_ts_index_signature(b, el, parent_id)
	}
}

@(private = "file")
_bind_decorator :: proc(b: ^File_Binder, dec: ^ast.Decorator, parent_id: syntax.Node_Id) {
	if dec == nil {
		return
	}
	_record_node(b, dec.id, dec, parent_id)
	_bind_expr(b, dec.expression, dec.id)
}

@(private = "package")
_bind_enum_decl :: #force_no_inline proc(b: ^File_Binder, decl: ^ast.Ts_Enum_Declaration, parent_id: syntax.Node_Id) {
	if decl == nil {
		return
	}
	_record_node(b, decl.id, decl, parent_id)
	is_exported := _should_export_current(b)
	b.export_next_decl = false
	b.export_next_type = false

	flags := Check_Symbol_Flags{.Const_Enum} if decl.is_const else Check_Symbol_Flags{.Regular_Enum}
	excludes := SYMBOL_EXCLUDES_CONST_ENUM if decl.is_const else SYMBOL_EXCLUDES_REGULAR_ENUM
	if decl.declare || b.in_ambient {
		flags += {.Ambient}
	}

	enum_sym: Symbol_Id
	if decl.name != nil {
		_record_node(b, decl.name.id, decl.name, decl.id)
		if !b.is_declaration_file {
			_check_predefined_type_name(b, decl.name.name, decl.name.span)
		}
		if !(decl.declare || b.in_ambient) {
			_check_strict_binding_name(b, decl.name.name, decl.name.span)
		}
		atom := _intern_copy(b, decl.name.name)
		enum_sym = _declare_in_scope(b, b.block_container, atom, flags, excludes, decl.id, is_exported)
		_set_node_symbol(b, decl.id, enum_sym)
		_set_node_symbol(b, decl.name.id, enum_sym)
	}

	if decl.body != nil {
		_record_node(b, decl.body.id, decl.body, decl.id)
		exp_tbl := _ensure_exports(b, enum_sym) if enum_sym != SYMBOL_ID_NONE else SYMBOL_TABLE_ID_NONE
		for m in decl.body.members {
			if m == nil {
				continue
			}
			_record_node(b, m.id, m, decl.body.id)
			name_atom, has_name := _bind_enum_member_name(b, m.name, m.id)
			if has_name && exp_tbl != SYMBOL_TABLE_ID_NONE {
				sym_id := _declare_in_table(b, exp_tbl, enum_sym, name_atom, {.Enum_Member}, SYMBOL_EXCLUDES_ENUM_MEMBER, m.id)
				_set_node_symbol(b, m.id, sym_id)
			}
			if m.initializer != nil {
				_bind_expr(b, m.initializer, m.id)
			}
		}
	}
}

@(private = "file")
_bind_enum_member_name :: proc(b: ^File_Binder, name: ast.Ts_Enum_Member_Name, parent_id: syntax.Node_Id) -> (str.Atom, bool) {
	switch n in name {
	case ^ast.Ident_Name:
		if n != nil {
			_record_node(b, n.id, n, parent_id)
			return _intern_copy(b, n.name), true
		}
	case ^ast.String_Literal:
		if n != nil {
			_record_node(b, n.id, n, parent_id)
			return _intern_copy(b, string(n.value)), true
		}
	case ^ast.Template_Literal:
		if n != nil {
			_bind_template_literal(b, n, parent_id)
			if len(n.expressions) == 0 && len(n.quasis) == 1 {
				return _intern_copy(b, string(n.quasis[0].cooked)), true
			}
		}
	}
	return str.ATOM_EMPTY, false
}

@(private = "package")
_bind_type_alias_decl :: proc(b: ^File_Binder, decl: ^ast.Ts_Type_Alias_Declaration, parent_id: syntax.Node_Id) {
	if decl == nil {
		return
	}
	save_scope := _push_scope(b, decl.id)
	defer b.current_scope = save_scope
	_record_node(b, decl.id, decl, parent_id)
	is_exported := _should_export_current(b)
	b.export_next_decl = false
	b.export_next_type = false

	flags := Check_Symbol_Flags{.Type_Alias}
	if decl.declare || b.in_ambient {
		flags += {.Ambient}
	}
	if decl.name != nil {
		_record_node(b, decl.name.id, decl.name, decl.id)
		if !b.is_declaration_file {
			_check_predefined_type_name(b, decl.name.name, decl.name.span)
		}
		atom := _intern_copy(b, decl.name.name)
		sym_id := _declare_in_scope(b, b.block_container, atom, flags, SYMBOL_EXCLUDES_TYPE_ALIAS, decl.id, is_exported, false)
		_set_node_symbol(b, decl.id, sym_id)
		_set_node_symbol(b, decl.name.id, sym_id)
	}
	_bind_type_param_decl(b, decl.type_parameters, decl.id, decl.id)
	_bind_ts_type(b, decl.type_annotation, decl.id)
}

@(private = "package")
_bind_interface_decl :: proc(b: ^File_Binder, decl: ^ast.Ts_Interface_Declaration, parent_id: syntax.Node_Id) {
	if decl == nil {
		return
	}
	save_scope := _push_scope(b, decl.id)
	defer b.current_scope = save_scope
	_record_node(b, decl.id, decl, parent_id)
	is_exported := _should_export_current(b)
	b.export_next_decl = false
	b.export_next_type = false

	flags := Check_Symbol_Flags{.Interface}
	if decl.declare || b.in_ambient {
		flags += {.Ambient}
	}

	iface_sym: Symbol_Id
	if decl.name != nil {
		_record_node(b, decl.name.id, decl.name, decl.id)
		if !b.is_declaration_file {
			_check_predefined_type_name(b, decl.name.name, decl.name.span)
		}
		atom := _intern_copy(b, decl.name.name)
		iface_sym = _declare_in_scope(b, b.block_container, atom, flags, SYMBOL_EXCLUDES_INTERFACE, decl.id, is_exported, false)
		_set_node_symbol(b, decl.id, iface_sym)
		_set_node_symbol(b, decl.name.id, iface_sym)
	}

	_bind_type_param_decl(b, decl.type_parameters, decl.id, decl.id)
	for ext in decl.extends {
		if ext == nil {
			continue
		}
		_record_node(b, ext.id, ext, decl.id)
		_bind_expr(b, ext.expression, ext.id)
		_bind_type_arg_instantiation(b, ext.type_arguments, ext.id)
	}

	if decl.body != nil {
		_record_node(b, decl.body.id, decl.body, decl.id)
		computed_count := 0
		check_computed := !b.is_declaration_file
		for sig in decl.body.body {
			if check_computed {
				#partial switch s in sig {
				case ^ast.Ts_Property_Signature:
					if s != nil && s.computed {
						computed_count += 1
					}
				case ^ast.Ts_Method_Signature:
					if s != nil && s.computed {
						computed_count += 1
					}
				}
			}
			_bind_ts_signature(b, sig, decl.body.id, iface_sym)
		}
		if intrinsics.unlikely(computed_count >= 2) {
			_check_sig_list_computed_symbol_dups(b, decl.body.body)
		}
	}
}

@(private = "file", require_results)
_is_relative_or_rooted_ambient_module_spec :: proc "contextless" (spec: string) -> bool {
	if len(spec) == 0 {
		return false
	}
	// Rooted POSIX/Windows paths (`/foo`, `\foo`).
	if spec[0] == '/' || spec[0] == '\\' {
		return true
	}
	// Relative paths (`./`, `.\`, `../`, `..\`, `.`, `..`).
	if spec[0] == '.' {
		if len(spec) == 1 {
			return true
		}
		if spec[1] == '/' || spec[1] == '\\' {
			return true
		}
		if spec[1] == '.' && (len(spec) == 2 || spec[2] == '/' || spec[2] == '\\') {
			return true
		}
	}
	// Windows drive-rooted paths (`C:/foo`, `b:/block`, `C:\foo`), while allowing URI schemes like `b:block` or `node:fs`.
	if len(spec) >= 3 && ((spec[0] >= 'A' && spec[0] <= 'Z') || (spec[0] >= 'a' && spec[0] <= 'z')) &&
		spec[1] == ':' && (spec[2] == '/' || spec[2] == '\\') {
		return true
	}
	return false
}

@(private = "package")
_bind_module_decl :: #force_no_inline proc(b: ^File_Binder, decl: ^ast.Ts_Module_Declaration, parent_id: syntax.Node_Id) {
	if decl == nil {
		return
	}
	save_scope := _push_scope(b, decl.id, true)
	defer b.current_scope = save_scope
	_record_node(b, decl.id, decl, parent_id)
	explicitly_exported := b.export_next_decl
	is_exported := _should_export_current(b)
	b.export_next_decl = false
	b.export_next_type = false

	// 1. `declare global { ... }`
	if decl.kind == .Global {
		if explicitly_exported && !b.is_declaration_file {
			_emit_binder_error(b, diag.DIAG_T_INVALID_NAMESPACE_CONTEXT, decl.span, "export_ambient_module")
		}
		// TS2670: Global augmentations outside ambient context require `declare`.
		if !b.in_ambient && !decl.declare {
			_emit_binder_error(b, diag.DIAG_T_INVALID_NAMESPACE_CONTEXT, decl.span, "global_augmentation_requires_declare")
		}
		// TS2669: `declare global` can only be directly nested in an external module or ambient external module.
		{
			eff_parent := parent_id
			if eff_parent != syntax.NODE_ID_NONE && int(eff_parent) < len(b.nodes) {
				if _, is_exp := b.nodes[eff_parent].(^ast.Export_Declaration); is_exp && int(eff_parent) < len(b.parents) {
					eff_parent = b.parents[eff_parent]
				}
			}
			valid_global_ctx := eff_parent == b.program.id && b.is_external_module
			if !valid_global_ctx && eff_parent != syntax.NODE_ID_NONE && int(eff_parent) < len(b.nodes) {
				if _, is_mb := b.nodes[eff_parent].(^ast.Ts_Module_Block); is_mb && int(eff_parent) < len(b.parents) {
					mod_id := b.parents[eff_parent]
					if mod_id != syntax.NODE_ID_NONE && int(mod_id) < len(b.nodes) {
						if pmod, is_mod := b.nodes[mod_id].(^ast.Ts_Module_Declaration); is_mod && pmod != nil {
							if _, is_str := pmod.name.(^ast.String_Literal); is_str {
								valid_global_ctx = true
							}
						}
					}
				}
			}
			if !valid_global_ctx {
				_emit_binder_error(b, diag.DIAG_T_INVALID_NAMESPACE_CONTEXT, decl.span, "global_augmentation_invalid_context")
			}
		}
		if n, ok := decl.name.(^ast.Ident_Name); ok && n != nil {
			_record_node(b, n.id, n, decl.id)
		}
		global_sym := _new_symbol(
			b,
			_intern_copy(b, "global"),
			{.Namespace_Module, .Ambient},
			SYMBOL_ID_NONE,
			Node_Ref{file = b.file_id, node = decl.id},
		)
		exp_tbl := _ensure_exports(b, global_sym)
		_set_node_symbol(b, decl.id, global_sym)
		if int(decl.id) < len(b.node_locals) {
			b.node_locals[decl.id] = exp_tbl
		}
		_lazy_append(b, &b.global_augmentations, global_sym)

		save_var := b.var_container
		save_block := b.block_container
		save_cont := b.container_sym
		save_amb := b.in_ambient
		save_exp_ctx := b.in_export_context
		b.var_container = decl.id
		b.block_container = decl.id
		b.container_sym = global_sym
		b.in_ambient = true
		b.in_export_context = true

		_bind_module_decl_body(b, decl.body, decl.id)

		b.var_container = save_var
		b.block_container = save_block
		b.container_sym = save_cont
		b.in_ambient = save_amb
		b.in_export_context = save_exp_ctx
		return
	}

	// 2. Ambient external module / module augmentation: `declare module "spec" { ... }`
	if lit, is_str := decl.name.(^ast.String_Literal); is_str && lit != nil {
		if !b.is_declaration_file {
			if explicitly_exported {
				_emit_binder_error(b, diag.DIAG_T_INVALID_NAMESPACE_CONTEXT, decl.span, "export_ambient_module")
			}
			_check_ambient_external_module_nesting(b, decl, parent_id)
		}
		_record_node(b, lit.id, lit, decl.id)
		if decl.attributes != nil {
			_bind_with_clause(b, decl.attributes, decl.id)
		}
		spec := string(lit.value)
		// TS2436: Ambient module declaration at top-level of a script cannot specify a relative/rooted module name.
		if !b.is_external_module && parent_id == b.program.id && _is_relative_or_rooted_ambient_module_spec(spec) {
			_emit_binder_error(b, diag.DIAG_T_INVALID_NAMESPACE_CONTEXT, lit.span, "ambient_module_relative_name", spec)
		}
		spec_atom := _intern_copy(b, spec)
		mod_flags := Check_Symbol_Flags{.Value_Module, .Ambient}
		if decl.body == nil {
			mod_flags += {.Shorthand_Ambient_Module}
		}
		mod_sym := _new_symbol(
			b,
			spec_atom,
			mod_flags,
			SYMBOL_ID_NONE,
			Node_Ref{file = b.file_id, node = decl.id},
		)
		if decl.body != nil {
			_ = _ensure_exports(b, mod_sym)
		}
		_set_node_symbol(b, decl.id, mod_sym)
		_lazy_append(b, &b.ambient_modules, Ambient_Module_Entry{
			specifier       = spec,
			symbol_id       = mod_sym,
			node_id         = decl.id,
			is_augmentation = b.is_external_module,
		})

		if decl.body != nil {
			save_var := b.var_container
			save_block := b.block_container
			save_cont := b.container_sym
			save_amb := b.in_ambient
			save_exp_ctx := b.in_export_context
			b.var_container = decl.id
			b.block_container = decl.id
			b.container_sym = mod_sym
			b.in_ambient = true
			has_exp_decl := false
			if mb, is_mb := decl.body.(^ast.Ts_Module_Block); is_mb && mb != nil {
				has_exp_decl = _stmts_have_export_decls(mb.body)
			}
			b.in_export_context = !has_exp_decl

			_bind_module_decl_body(b, decl.body, decl.id)

			b.var_container = save_var
			b.block_container = save_block
			b.container_sym = save_cont
			b.in_ambient = save_amb
			b.in_export_context = save_exp_ctx
		}
		return
	}

	// 3. Internal namespace: `namespace A { ... }` / `namespace A.B { ... }`
	// TS1540: TypeScript 6/7 deprecates using the `module` keyword for identifier namespaces.
	if decl.kind == .Module && !b.is_declaration_file {
		_emit_binder_error(b, diag.DIAG_T_INVALID_NAMESPACE, decl.span, "module_keyword_deprecated", "module")
	}
	instantiated := _is_namespace_instantiated(decl, b.nodes[:], b.parents[:], 0, true)
	flags := Check_Symbol_Flags{.Value_Module} if instantiated else Check_Symbol_Flags{.Namespace_Module}
	excludes := SYMBOL_EXCLUDES_VALUE_MODULE if instantiated else SYMBOL_EXCLUDES_NAMESPACE_MODULE
	if decl.declare || b.in_ambient {
		flags += {.Ambient}
	}

	ns_sym: Symbol_Id
	switch nm in decl.name {
	case ^ast.Binding_Ident:
		if nm != nil {
			_record_node(b, nm.id, nm, decl.id)
			if !(decl.declare || b.in_ambient) {
				_check_strict_binding_name(b, nm.name, nm.span)
			}
			atom := _intern_copy(b, nm.name)
			ns_sym = _declare_in_scope(b, b.block_container, atom, flags, excludes, decl.id, is_exported, instantiated)
			_set_node_symbol(b, decl.id, ns_sym)
			_set_node_symbol(b, nm.id, ns_sym)
		}
	case ^ast.Ident_Name:
		if nm != nil {
			_record_node(b, nm.id, nm, decl.id)
			if !(decl.declare || b.in_ambient) {
				_check_strict_binding_name(b, nm.name, nm.span)
			}
			atom := _intern_copy(b, nm.name)
			ns_sym = _declare_in_scope(b, b.block_container, atom, flags, excludes, decl.id, is_exported, instantiated)
			_set_node_symbol(b, decl.id, ns_sym)
			_set_node_symbol(b, nm.id, ns_sym)
		}
	case ^ast.String_Literal:
	}

	if ns_sym != SYMBOL_ID_NONE {
		_ = _ensure_exports(b, ns_sym)
	}

	save_var := b.var_container
	save_block := b.block_container
	save_cont := b.container_sym
	save_amb := b.in_ambient
	save_exp_ctx := b.in_export_context

	b.var_container = decl.id
	b.block_container = decl.id
	b.container_sym = ns_sym
	if decl.declare {
		b.in_ambient = true
	}

	if nested, is_nested := decl.body.(^ast.Ts_Module_Declaration); is_nested && nested != nil {
		// In `namespace A.B {}`, `B` is implicitly exported from `A`.
		b.in_export_context = true
		_bind_module_decl(b, nested, decl.id)
	} else {
		has_exp_decl := false
		if mb, is_mb := decl.body.(^ast.Ts_Module_Block); is_mb && mb != nil {
			has_exp_decl = _stmts_have_export_decls(mb.body)
		}
		b.in_export_context = b.in_ambient && !has_exp_decl
		_bind_module_decl_body(b, decl.body, decl.id)
		if !b.is_declaration_file && !b.in_ambient && ns_sym != SYMBOL_ID_NONE {
			_check_container_merged_export_spaces(b, decl.id, ns_sym)
		}
	}

	b.var_container = save_var
	b.block_container = save_block
	b.container_sym = save_cont
	b.in_ambient = save_amb
	b.in_export_context = save_exp_ctx
}

@(private = "file")
_bind_module_decl_body :: proc(b: ^File_Binder, body: ast.Ts_Module_Decl_Body, parent_id: syntax.Node_Id) {
	switch bd in body {
	case ^ast.Ts_Module_Declaration:
		_bind_module_decl(b, bd, parent_id)
	case ^ast.Ts_Module_Block:
		if bd != nil {
			_record_node(b, bd.id, bd, parent_id)
			save_strict := b.in_strict
			save_jump_boundary := b.jump_boundary
			save_iter_depth := b.iter_depth
			save_switch_depth := b.switch_depth
			if _directives_have_use_strict(bd.directives) {
				b.in_strict = true
			}
			b.jump_boundary = len(b.label_stack)
			b.iter_depth = 0
			b.switch_depth = 0
			for d in bd.directives {
				_bind_directive(b, d, bd.id)
			}
			_bind_stmt_list(b, bd.body, bd.id)
			b.in_strict = save_strict
			b.jump_boundary = save_jump_boundary
			b.iter_depth = save_iter_depth
			b.switch_depth = save_switch_depth
		}
	}
}

@(private = "package", require_results)
_is_namespace_instantiated :: proc "contextless" (
	decl: ^ast.Ts_Module_Declaration,
	nodes: []ast.Ast_Node = nil,
	parents: []syntax.Node_Id = nil,
	depth: int = 0,
	include_const_enum: bool = false,
) -> bool {
	if decl == nil || decl.body == nil || depth >= 16 {
		return false
	}
	switch bd in decl.body {
	case ^ast.Ts_Module_Declaration:
		return _is_namespace_instantiated(bd, nodes, parents, depth + 1, include_const_enum)
	case ^ast.Ts_Module_Block:
		if bd == nil {
			return false
		}
		for stmt in bd.body {
			if _stmt_instantiates_namespace(stmt, bd.body, decl.id, nodes, parents, depth + 1, include_const_enum) {
				return true
			}
		}
	}
	return false
}

@(private = "file", require_results)
_stmt_declares_name :: proc "contextless" (stmt: ast.Stmt, target_name: string) -> (matched_stmt: ast.Stmt, ok: bool) {
	if stmt == nil || len(target_name) == 0 {
		return nil, false
	}
	#partial switch s in stmt {
	case ^ast.Export_Declaration:
		if s != nil && s.declaration != nil {
			return _stmt_declares_name(ast.decl_to_stmt(s.declaration), target_name)
		}
	case ^ast.Ts_Interface_Declaration:
		if s != nil && s.name != nil && s.name.name == target_name {
			return stmt, true
		}
	case ^ast.Ts_Type_Alias_Declaration:
		if s != nil && s.name != nil && s.name.name == target_name {
			return stmt, true
		}
	case ^ast.Ts_Enum_Declaration:
		if s != nil && s.name != nil && s.name.name == target_name {
			return stmt, true
		}
	case ^ast.Ts_Module_Declaration:
		if s != nil {
			switch nm in s.name {
			case ^ast.Binding_Ident:
				if nm != nil && nm.name == target_name {
					return stmt, true
				}
			case ^ast.Ident_Name:
				if nm != nil && nm.name == target_name {
					return stmt, true
				}
			case ^ast.String_Literal:
			}
		}
	case ^ast.Class_Node:
		if s != nil && s.name != nil && s.name.name == target_name {
			return stmt, true
		}
	case ^ast.Function_Node:
		if s != nil && s.name != nil && s.name.name == target_name {
			return stmt, true
		}
	case ^ast.Variable_Declaration:
		if s != nil {
			for &d in s.declarations {
				if bi, is_bi := d.binding.(^ast.Binding_Ident); is_bi && bi != nil && bi.name == target_name {
					return stmt, true
				}
			}
		}
	case ^ast.Ts_Import_Equals_Declaration:
		if s != nil && s.name != nil && s.name.name == target_name {
			return stmt, true
		}
	case ^ast.Import_Declaration:
		if s != nil {
			for sp_node in s.specifiers {
				switch sp_n in sp_node {
				case ^ast.Import_Specifier:
					if sp_n != nil && sp_n.local != nil && sp_n.local.name == target_name {
						return stmt, true
					}
				case ^ast.Import_Default_Specifier:
					if sp_n != nil && sp_n.local != nil && sp_n.local.name == target_name {
						return stmt, true
					}
				case ^ast.Import_Namespace_Specifier:
					if sp_n != nil && sp_n.local != nil && sp_n.local.name == target_name {
						return stmt, true
					}
				}
			}
		}
	}
	return nil, false
}

// Match TypeScript's `getModuleInstanceStateForAliasTarget`: an `export { X }` inside a
// namespace instantiates the namespace ONLY if `X` targets an instantiated declaration in
// the current block or an enclosing block/module/program (pure type-only exports like
// `namespace process { export { ProcessEventMap }; }` leave the namespace uninstantiated).
@(private = "file", require_results)
_export_specifier_instantiates_namespace :: proc "contextless" (
	local_name: string,
	block_stmts: []ast.Stmt,
	scope_node_id: syntax.Node_Id,
	nodes: []ast.Ast_Node,
	parents: []syntax.Node_Id,
	depth: int,
) -> bool {
	if len(local_name) == 0 || depth >= 16 {
		return true
	}
	found_in_block := false
	for st in block_stmts {
		if matched, ok := _stmt_declares_name(st, local_name); ok {
			found_in_block = true
			if _, is_ie := matched.(^ast.Ts_Import_Equals_Declaration); is_ie {
				return true
			}
			if _, is_imp := matched.(^ast.Import_Declaration); is_imp {
				return true
			}
			if _stmt_instantiates_namespace(matched, block_stmts, scope_node_id, nodes, parents, depth + 1) {
				return true
			}
		}
	}
	if found_in_block {
		return false
	}

	if len(nodes) == 0 || len(parents) == 0 || scope_node_id == syntax.NODE_ID_NONE {
		return true
	}
	cur := scope_node_id
	for steps := 0; cur != syntax.NODE_ID_NONE && int(cur) < len(parents) && steps < 64; steps += 1 {
		parent_id := parents[cur]
		if parent_id == syntax.NODE_ID_NONE || parent_id == cur || int(parent_id) >= len(nodes) {
			break
		}
		cur = parent_id
		container_stmts: []ast.Stmt
		#partial switch cn in nodes[cur] {
		case ^ast.Ts_Module_Block:
			if cn != nil {
				container_stmts = cn.body
			}
		case ^ast.Block_Stmt:
			if cn != nil {
				container_stmts = cn.body
			}
		case ^ast.Program:
			if cn != nil {
				container_stmts = cn.body
			}
		}
		if len(container_stmts) == 0 {
			continue
		}
		found_here := false
		for st in container_stmts {
			if matched, ok := _stmt_declares_name(st, local_name); ok {
				found_here = true
				if _, is_ie := matched.(^ast.Ts_Import_Equals_Declaration); is_ie {
					return true
				}
				if _, is_imp := matched.(^ast.Import_Declaration); is_imp {
					return true
				}
				if _stmt_instantiates_namespace(matched, container_stmts, cur, nodes, parents, depth + 1) {
					return true
				}
			}
		}
		if found_here {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_stmt_instantiates_namespace :: proc "contextless" (
	stmt: ast.Stmt,
	block_stmts: []ast.Stmt,
	scope_node_id: syntax.Node_Id,
	nodes: []ast.Ast_Node,
	parents: []syntax.Node_Id,
	depth: int,
	include_const_enum: bool = false,
) -> bool {
	if stmt == nil || depth >= 16 {
		return false
	}
	#partial switch s in stmt {
	case ^ast.Ts_Interface_Declaration, ^ast.Ts_Type_Alias_Declaration, ^ast.Empty_Stmt, ^ast.Import_Declaration:
		return false
	case ^ast.Ts_Enum_Declaration:
		return s != nil && (include_const_enum || !s.is_const)
	case ^ast.Ts_Module_Declaration:
		return _is_namespace_instantiated(s, nodes, parents, depth + 1, include_const_enum)
	case ^ast.Export_Declaration:
		if s == nil || s.export_kind == .Type {
			return false
		}
		if ie, is_ie := s.declaration.(^ast.Ts_Import_Equals_Declaration); is_ie {
			return ie != nil && ie.import_kind != .Type
		}
		return _stmt_instantiates_namespace(ast.decl_to_stmt(s.declaration), block_stmts, scope_node_id, nodes, parents, depth + 1, include_const_enum)
	case ^ast.Export_Named_Declaration:
		if s == nil || s.export_kind == .Type {
			return false
		}
		for sp_node in s.specifiers {
			if sp_node == nil || sp_node.export_kind == .Type {
				continue
			}
			local_name := ""
			switch ln in sp_node.local {
			case ^ast.Ident_Name:
				if ln != nil {
					local_name = ln.name
				}
			case ^ast.Ident_Ref:
				if ln != nil {
					local_name = ln.name
				}
			case ^ast.String_Literal:
				return true
			}
			if _export_specifier_instantiates_namespace(local_name, block_stmts, scope_node_id, nodes, parents, depth + 1) {
				return true
			}
		}
		return false
	case ^ast.Ts_Import_Equals_Declaration:
		// Non-exported `import x = A.B;` does not instantiate a namespace (TS `getModuleInstanceStateWorker`).
		return false
	}
	return true
}

// =============================================================================
// ES Modules & TypeScript Import / Export Declarations
// =============================================================================

@(private = "package")
_bind_import_decl :: proc(b: ^File_Binder, decl: ^ast.Import_Declaration, parent_id: syntax.Node_Id) {
	if decl == nil {
		return
	}
	_record_node(b, decl.id, decl, parent_id)
	spec := ""
	if decl.source != nil {
		_record_node(b, decl.source.id, decl.source, decl.id)
		spec = string(decl.source.value)
	}
	if decl.with_clause != nil {
		_bind_with_clause(b, decl.with_clause, decl.id)
	}

	decl_type_only := decl.import_kind == .Type
	tbl := _ensure_locals(b, b.var_container)

	for sp_item in decl.specifiers {
		switch s in sp_item {
		case ^ast.Import_Specifier:
			if s == nil {
				continue
			}
			_record_node(b, s.id, s, decl.id)
			imp_atom := _bind_module_export_name(b, s.imported, s.id)
			if s.local != nil {
				_record_node(b, s.local.id, s.local, s.id)
				_check_strict_binding_name(b, s.local.name, s.local.span)
				local_atom := _intern_copy(b, s.local.name)
				sym_id := _declare_in_table(b, tbl, SYMBOL_ID_NONE, local_atom, {.Alias}, SYMBOL_EXCLUDES_ALIAS, s.id)
				if err := _pb_symbol_set_alias(b.pb, sym_id, Alias_Info{
					file         = b.file_id,
					specifier    = spec,
					export_name  = imp_atom,
					kind         = .Named_Import,
					is_type_only = decl_type_only || s.import_kind == .Type,
				}); err != nil {
					b.oom = true
				}
				_set_node_symbol(b, s.id, sym_id)
				_set_node_symbol(b, s.local.id, sym_id)
			}

		case ^ast.Import_Default_Specifier:
			if s == nil {
				continue
			}
			_record_node(b, s.id, s, decl.id)
			if s.local != nil {
				_record_node(b, s.local.id, s.local, s.id)
				_check_strict_binding_name(b, s.local.name, s.local.span)
				local_atom := _intern_copy(b, s.local.name)
				sym_id := _declare_in_table(b, tbl, SYMBOL_ID_NONE, local_atom, {.Alias}, SYMBOL_EXCLUDES_ALIAS, s.id)
				if err := _pb_symbol_set_alias(b.pb, sym_id, Alias_Info{
					file         = b.file_id,
					specifier    = spec,
					export_name  = str.ATOM_DEFAULT,
					kind         = .Default_Import,
					is_type_only = decl_type_only,
				}); err != nil {
					b.oom = true
				}
				_set_node_symbol(b, s.id, sym_id)
				_set_node_symbol(b, s.local.id, sym_id)
			}

		case ^ast.Import_Namespace_Specifier:
			if s == nil {
				continue
			}
			_record_node(b, s.id, s, decl.id)
			if s.local != nil {
				_record_node(b, s.local.id, s.local, s.id)
				_check_strict_binding_name(b, s.local.name, s.local.span)
				local_atom := _intern_copy(b, s.local.name)
				sym_id := _declare_in_table(b, tbl, SYMBOL_ID_NONE, local_atom, {.Alias}, SYMBOL_EXCLUDES_ALIAS, s.id)
				if err := _pb_symbol_set_alias(b.pb, sym_id, Alias_Info{
					file         = b.file_id,
					specifier    = spec,
					export_name  = str.ATOM_NONE,
					kind         = .Namespace_Import,
					is_type_only = decl_type_only,
				}); err != nil {
					b.oom = true
				}
				_set_node_symbol(b, s.id, sym_id)
				_set_node_symbol(b, s.local.id, sym_id)
			}
		}
	}
}

@(private = "package")
_bind_import_equals_decl :: #force_no_inline proc(b: ^File_Binder, decl: ^ast.Ts_Import_Equals_Declaration, parent_id: syntax.Node_Id) {
	if decl == nil {
		return
	}
	_record_node(b, decl.id, decl, parent_id)
	is_exported := _should_export_current(b)
	b.export_next_decl = false
	b.export_next_type = false

	alias_kind := Alias_Kind.Entity_Import_Equals
	spec := ""
	switch mr in decl.module_reference {
	case ^ast.Ident_Ref:
		if mr != nil {
			_record_node(b, mr.id, mr, decl.id)
		}
	case ^ast.Ts_Qualified_Name:
		_bind_ts_qualified_name(b, mr, decl.id)
	case ^ast.Ts_External_Module_Reference:
		if mr != nil {
			_record_node(b, mr.id, mr, decl.id)
			alias_kind = .Require_Import
			if mr.expression != nil {
				_record_node(b, mr.expression.id, mr.expression, mr.id)
				spec = string(mr.expression.value)
			}
		}
	}

	if decl.name != nil {
		_record_node(b, decl.name.id, decl.name, decl.id)
		_check_strict_binding_name(b, decl.name.name, decl.name.span)
		atom := _intern_copy(b, decl.name.name)
		sym_id := _declare_in_scope(b, b.var_container, atom, {.Alias}, SYMBOL_EXCLUDES_ALIAS, decl.id, is_exported)
		if err := _pb_symbol_set_alias(b.pb, sym_id, Alias_Info{
			file         = b.file_id,
			specifier    = spec,
			export_name  = str.ATOM_NONE,
			kind         = alias_kind,
			is_type_only = decl.import_kind == .Type,
		}); err != nil {
			b.oom = true
		}
		_set_node_symbol(b, decl.id, sym_id)
		_set_node_symbol(b, decl.name.id, sym_id)
	}
}

@(private = "package")
_bind_export_decl :: proc(b: ^File_Binder, decl: ^ast.Export_Declaration, parent_id: syntax.Node_Id) {
	if decl == nil {
		return
	}
	_record_node(b, decl.id, decl, parent_id)
	b.export_next_decl = true
	b.export_next_type = decl.export_kind == .Type
	_bind_stmt(b, ast.decl_to_stmt(decl.declaration), decl.id)
	b.export_next_decl = false
	b.export_next_type = false
}

@(private = "file", require_results)
_enclosing_internal_namespace :: proc "contextless" (b: ^File_Binder, parent_id: syntax.Node_Id) -> (in_ns: bool, is_ambient_ns: bool) {
	if parent_id == syntax.NODE_ID_NONE || int(parent_id) >= len(b.nodes) {
		return false, false
	}
	if _, is_mb := b.nodes[parent_id].(^ast.Ts_Module_Block); !is_mb {
		return false, false
	}
	if int(parent_id) >= len(b.parents) {
		return false, false
	}
	mod_id := b.parents[parent_id]
	if mod_id == syntax.NODE_ID_NONE || int(mod_id) >= len(b.nodes) {
		return false, false
	}
	md, is_md := b.nodes[mod_id].(^ast.Ts_Module_Declaration)
	if !is_md || md == nil || md.kind == .Global {
		return false, false
	}
	if _, is_str := md.name.(^ast.String_Literal); is_str {
		return false, false
	}
	return true, b.in_ambient || md.declare
}

@(private = "package")
_bind_export_named_decl :: #force_no_inline proc(b: ^File_Binder, decl: ^ast.Export_Named_Declaration, parent_id: syntax.Node_Id) {
	if decl == nil {
		return
	}
	_record_node(b, decl.id, decl, parent_id)
	if in_ns, is_amb_ns := _enclosing_internal_namespace(b, parent_id); in_ns && !is_amb_ns {
		_emit_binder_error(b, diag.DIAG_T_INVALID_IMPORT_EXPORT, decl.span, "export_decl_in_namespace")
	}
	decl_type_only := decl.export_kind == .Type
	exp_tbl := _ensure_exports(b, b.container_sym) if b.container_sym != SYMBOL_ID_NONE else SYMBOL_TABLE_ID_NONE

	for sp_item in decl.specifiers {
		if sp_item == nil {
			continue
		}
		_record_node(b, sp_item.id, sp_item, decl.id)
		local_atom := _bind_module_export_name(b, sp_item.local, sp_item.id)
		exp_atom := _bind_module_export_name(b, sp_item.exported, sp_item.id)
		if exp_atom == str.ATOM_EMPTY {
			exp_atom = local_atom
		}
		if exp_tbl != SYMBOL_TABLE_ID_NONE && exp_atom != str.ATOM_EMPTY {
			sym_id := _declare_in_table(b, exp_tbl, b.container_sym, exp_atom, {.Alias}, SYMBOL_EXCLUDES_ALIAS, sp_item.id)
			if err := _pb_symbol_set_alias(b.pb, sym_id, Alias_Info{
				file         = b.file_id,
				specifier    = "",
				export_name  = local_atom,
				kind         = .Local_Export,
				is_type_only = decl_type_only || sp_item.export_kind == .Type,
			}); err != nil {
				b.oom = true
			}
			_set_node_symbol(b, sp_item.id, sym_id)
		}
	}
}

@(private = "package")
_bind_export_from_decl :: #force_no_inline proc(b: ^File_Binder, decl: ^ast.Export_From_Declaration, parent_id: syntax.Node_Id) {
	if decl == nil {
		return
	}
	_record_node(b, decl.id, decl, parent_id)
	if in_ns, _ := _enclosing_internal_namespace(b, parent_id); in_ns {
		_emit_binder_error(b, diag.DIAG_T_INVALID_IMPORT_EXPORT, decl.span, "export_decl_in_namespace")
	}
	spec := ""
	if decl.source != nil {
		_record_node(b, decl.source.id, decl.source, decl.id)
		spec = string(decl.source.value)
	}
	if decl.with_clause != nil {
		_bind_with_clause(b, decl.with_clause, decl.id)
	}
	decl_type_only := decl.export_kind == .Type
	exp_tbl := _ensure_exports(b, b.container_sym) if b.container_sym != SYMBOL_ID_NONE else SYMBOL_TABLE_ID_NONE

	for sp_item in decl.specifiers {
		if sp_item == nil {
			continue
		}
		_record_node(b, sp_item.id, sp_item, decl.id)
		imp_atom := _bind_module_export_name(b, sp_item.local, sp_item.id)
		exp_atom := _bind_module_export_name(b, sp_item.exported, sp_item.id)
		if exp_atom == str.ATOM_EMPTY {
			exp_atom = imp_atom
		}
		if exp_tbl != SYMBOL_TABLE_ID_NONE && exp_atom != str.ATOM_EMPTY {
			sym_id := _declare_in_table(b, exp_tbl, b.container_sym, exp_atom, {.Alias}, SYMBOL_EXCLUDES_ALIAS, sp_item.id)
			if err := _pb_symbol_set_alias(b.pb, sym_id, Alias_Info{
				file         = b.file_id,
				specifier    = spec,
				export_name  = imp_atom,
				kind         = .Re_Export,
				is_type_only = decl_type_only || sp_item.export_kind == .Type,
			}); err != nil {
				b.oom = true
			}
			_set_node_symbol(b, sp_item.id, sym_id)
		}
	}
}

@(private = "file", require_results)
_is_entity_name_expr :: proc "contextless" (expr: ast.Expr) -> bool {
	cur := ast.expr_without_parens(expr)
	for steps := 0; steps < 32; steps += 1 {
		#partial switch e in cur {
		case ^ast.Ident_Ref:
			return e != nil
		case ^ast.Static_Member_Expr:
			if e == nil || e.optional {
				return false
			}
			cur = ast.expr_without_parens(e.object)
		case:
			return false
		}
	}
	return false
}

@(private = "package")
_bind_export_default_decl :: #force_no_inline proc(b: ^File_Binder, decl: ^ast.Export_Default_Declaration, parent_id: syntax.Node_Id) {
	if decl == nil {
		return
	}
	_record_node(b, decl.id, decl, parent_id)
	if in_ns, _ := _enclosing_internal_namespace(b, parent_id); in_ns {
		_emit_binder_error(b, diag.DIAG_T_INVALID_IMPORT_EXPORT, decl.span, "export_decl_in_namespace")
	}
	exp_tbl := _ensure_exports(b, b.container_sym) if b.container_sym != SYMBOL_ID_NONE else SYMBOL_TABLE_ID_NONE

	switch d in decl.declaration {
	case ^ast.Function_Node:
		if d == nil {
			return
		}
		if d.name != nil {
			b.export_next_decl = false
			_bind_function_decl(b, d, decl.id)
			local_sym := b.node_symbol[d.id] if int(d.id) < len(b.node_symbol) else SYMBOL_ID_NONE
			if exp_tbl != SYMBOL_TABLE_ID_NONE && local_sym != SYMBOL_ID_NONE {
				_register_default_export_sym(b, exp_tbl, local_sym, decl.span, d.body != nil)
			}
		} else {
			save_fn_scope := _push_scope(b, d.id)
			_record_node(b, d.id, d, decl.id)
			if exp_tbl != SYMBOL_TABLE_ID_NONE {
				sym_id := _declare_in_table(b, exp_tbl, b.container_sym, str.ATOM_DEFAULT, {.Function}, SYMBOL_EXCLUDES_FUNCTION, d.id)
				_set_node_symbol(b, d.id, sym_id)
				_set_node_symbol(b, decl.id, sym_id)
				if d.body != nil && !b.is_declaration_file && !b.in_ambient && (.Declare not_in d.flags) && sym_id != SYMBOL_ID_NONE {
					_check_dup_function_impl(b, sym_id, d.id, d.span, "default")
				}
			}
			_bind_function_inner(b, d, false)
			b.current_scope = save_fn_scope
		}

	case ^ast.Class_Node:
		if d == nil {
			return
		}
		if d.name != nil {
			b.export_next_decl = false
			_bind_class(b, d, decl.id, true)
			local_sym := b.node_symbol[d.id] if int(d.id) < len(b.node_symbol) else SYMBOL_ID_NONE
			if exp_tbl != SYMBOL_TABLE_ID_NONE && local_sym != SYMBOL_ID_NONE {
				_register_default_export_sym(b, exp_tbl, local_sym, decl.span, true)
			}
		} else {
			_bind_class(b, d, decl.id, false)
			cls_sym := b.node_symbol[d.id] if int(d.id) < len(b.node_symbol) else SYMBOL_ID_NONE
			if exp_tbl != SYMBOL_TABLE_ID_NONE && cls_sym != SYMBOL_ID_NONE {
				_register_default_export_sym(b, exp_tbl, cls_sym, decl.span, true)
			}
		}

	case ^ast.Ts_Interface_Declaration:
		if d == nil {
			return
		}
		b.export_next_decl = false
		_bind_interface_decl(b, d, decl.id)
		local_sym := b.node_symbol[d.id] if int(d.id) < len(b.node_symbol) else SYMBOL_ID_NONE
		if exp_tbl != SYMBOL_TABLE_ID_NONE && local_sym != SYMBOL_ID_NONE {
			_register_default_export_sym(b, exp_tbl, local_sym, decl.span, false)
		}

	case ast.Expr:
		_bind_expr(b, d, decl.id)
		if exp_tbl != SYMBOL_TABLE_ID_NONE {
			if prev_id, has_prev := symbol_table_pool_get(&b.pb.tables, exp_tbl, str.ATOM_DEFAULT); has_prev && !b.is_declaration_file {
				prev_sym := get_symbol(b.pb, prev_id)
				if prev_sym == nil || ((prev_sym.flags & (SYMBOL_VALUE_MASK | {.Export_Value, .Alias})) != {}) {
					_emit_binder_error(b, diag.DIAG_S_DUPLICATE_EXPORT, decl.span, "multiple_default_exports", "default")
				}
			}
			unwrapped := ast.expr_without_parens(d)
			if ir, is_ident := unwrapped.(^ast.Ident_Ref); is_ident && ir != nil {
				sym_id := _declare_in_table(b, exp_tbl, b.container_sym, str.ATOM_DEFAULT, {.Alias}, SYMBOL_EXCLUDES_ALIAS, decl.id)
				if err := _pb_symbol_set_alias(b.pb, sym_id, Alias_Info{
					file        = b.file_id,
					specifier   = "",
					export_name = _intern_copy(b, ir.name),
					kind        = .Default_Export_Ident,
				}); err != nil {
					b.oom = true
				}
				_set_node_symbol(b, decl.id, sym_id)
			} else if _is_entity_name_expr(unwrapped) {
				sym_id := _declare_in_table(b, exp_tbl, b.container_sym, str.ATOM_DEFAULT, {.Alias}, SYMBOL_EXCLUDES_ALIAS, decl.id)
				if err := _pb_symbol_set_alias(b.pb, sym_id, Alias_Info{
					file        = b.file_id,
					specifier   = "",
					export_name = str.ATOM_NONE,
					kind        = .Default_Export_Ident,
				}); err != nil {
					b.oom = true
				}
				_set_node_symbol(b, decl.id, sym_id)
			} else {
				sym_id := _declare_in_table(b, exp_tbl, b.container_sym, str.ATOM_DEFAULT, {.Export_Value}, {.Export_Value}, decl.id)
				_set_node_symbol(b, decl.id, sym_id)
			}
		}
	}
}

@(private = "package")
_bind_export_all_decl :: #force_no_inline proc(b: ^File_Binder, decl: ^ast.Export_All_Declaration, parent_id: syntax.Node_Id) {
	if decl == nil {
		return
	}
	_record_node(b, decl.id, decl, parent_id)
	if in_ns, _ := _enclosing_internal_namespace(b, parent_id); in_ns {
		_emit_binder_error(b, diag.DIAG_T_INVALID_IMPORT_EXPORT, decl.span, "export_decl_in_namespace")
	}
	spec := ""
	if decl.source != nil {
		_record_node(b, decl.source.id, decl.source, decl.id)
		spec = string(decl.source.value)
	}
	if decl.with_clause != nil {
		_bind_with_clause(b, decl.with_clause, decl.id)
	}

	if decl.exported != nil {
		// `export * as ns from "spec"` — exports `ns` externally WITHOUT introducing `ns` into local scope.
		exp_atom := _bind_module_export_name(b, decl.exported, decl.id)
		exp_tbl := _ensure_exports(b, b.container_sym) if b.container_sym != SYMBOL_ID_NONE else SYMBOL_TABLE_ID_NONE
		if exp_tbl != SYMBOL_TABLE_ID_NONE && exp_atom != str.ATOM_EMPTY {
			// Pass `SYMBOL_ID_NONE` as parent and ensure `len(b.star_exports) > 0` so `resolve_name`
			// filters this namespace re-export out of the file's own lexical scope while keeping it
			// exported in `module_symbol.exports` for external importers.
			sym_id := _declare_in_table(b, exp_tbl, SYMBOL_ID_NONE, exp_atom, {.Alias}, SYMBOL_EXCLUDES_ALIAS, decl.id)
			if err := _pb_symbol_set_alias(b.pb, sym_id, Alias_Info{
				file         = b.file_id,
				specifier    = spec,
				export_name  = str.ATOM_NONE,
				kind         = .Namespace_Export,
				is_type_only = decl.export_kind == .Type,
			}); err != nil {
				b.oom = true
			}
			if len(b.star_exports) == 0 && b.container_sym == b.module_symbol {
				_lazy_append(b, &b.star_exports, Star_Export_Entry{
					specifier    = "",
					is_type_only = true,
				})
			}
			_set_node_symbol(b, decl.id, sym_id)
		}
	} else {
		// `export * from "spec"`
		owner := SYMBOL_ID_NONE
		if b.container_sym != SYMBOL_ID_NONE && b.container_sym != b.module_symbol {
			owner = b.container_sym
		}
		is_type_only_star := decl.export_kind == .Type
		if is_type_only_star {
			b.pb.has_type_only_aliases = true
		}
		_lazy_append(b, &b.star_exports, Star_Export_Entry{
			specifier    = spec,
			span         = decl.span,
			node_id      = decl.id,
			owner_sym    = owner,
			is_type_only = is_type_only_star,
		})
	}
}

@(private = "package")
_bind_export_assignment :: #force_no_inline proc(b: ^File_Binder, decl: ^ast.Ts_Export_Assignment, parent_id: syntax.Node_Id) {
	if decl == nil {
		return
	}
	_record_node(b, decl.id, decl, parent_id)
	_bind_expr(b, decl.expression, decl.id)

	exp_eq_atom := _intern_copy(b, "export=")
	exp_tbl := _ensure_exports(b, b.container_sym) if b.container_sym != SYMBOL_ID_NONE else SYMBOL_TABLE_ID_NONE
	unwrapped := ast.expr_without_parens(decl.expression)
	sym_id: Symbol_Id
	if cls, is_cls := unwrapped.(^ast.Class_Node); is_cls && cls != nil && int(cls.id) < len(b.node_symbol) && b.node_symbol[cls.id] != SYMBOL_ID_NONE {
		// `export = class { ... }`: bind the export= slot directly to the class symbol so
		// `import C = require(...)` has both constructor value and instance type meanings.
		sym_id = b.node_symbol[cls.id]
		if exp_tbl != SYMBOL_TABLE_ID_NONE {
			_ = symbol_table_pool_set(&b.pb.tables, exp_tbl, exp_eq_atom, sym_id)
		}
	} else if ir, is_ident := unwrapped.(^ast.Ident_Ref); is_ident && ir != nil {
		if exp_tbl != SYMBOL_TABLE_ID_NONE {
			sym_id = _declare_in_table(b, exp_tbl, b.container_sym, exp_eq_atom, {.Alias}, SYMBOL_EXCLUDES_ALIAS, decl.id)
		} else {
			sym_id = _new_symbol(b, exp_eq_atom, {.Alias}, b.container_sym, Node_Ref{file = b.file_id, node = decl.id})
		}
		if err := _pb_symbol_set_alias(b.pb, sym_id, Alias_Info{
			file        = b.file_id,
			specifier   = "",
			export_name = _intern_copy(b, ir.name),
			kind        = .Export_Assignment,
		}); err != nil {
			b.oom = true
		}
	} else if _is_entity_name_expr(unwrapped) {
		if exp_tbl != SYMBOL_TABLE_ID_NONE {
			sym_id = _declare_in_table(b, exp_tbl, b.container_sym, exp_eq_atom, {.Alias}, SYMBOL_EXCLUDES_ALIAS, decl.id)
		} else {
			sym_id = _new_symbol(b, exp_eq_atom, {.Alias}, b.container_sym, Node_Ref{file = b.file_id, node = decl.id})
		}
		if err := _pb_symbol_set_alias(b.pb, sym_id, Alias_Info{
			file        = b.file_id,
			specifier   = "",
			export_name = str.ATOM_NONE,
			kind        = .Export_Assignment,
		}); err != nil {
			b.oom = true
		}
	} else {
		if exp_tbl != SYMBOL_TABLE_ID_NONE {
			sym_id = _declare_in_table(b, exp_tbl, b.container_sym, exp_eq_atom, {.Export_Value}, {.Export_Value}, decl.id)
		} else {
			sym_id = _new_symbol(b, exp_eq_atom, {.Export_Value}, b.container_sym, Node_Ref{file = b.file_id, node = decl.id})
		}
	}
	// Only record top-level file `export =` on `b.export_assignment` (NOT `export =` inside
	// ambient `declare module "..." { export = foo; }` blocks, which live in the module's exports table).
	if b.container_sym == SYMBOL_ID_NONE || b.container_sym == b.module_symbol {
		b.export_assignment = sym_id
	}
	_set_node_symbol(b, decl.id, sym_id)
}

@(private = "package")
_bind_namespace_export_decl :: #force_no_inline proc(b: ^File_Binder, decl: ^ast.Ts_Namespace_Export_Declaration, parent_id: syntax.Node_Id) {
	if decl == nil {
		return
	}
	_record_node(b, decl.id, decl, parent_id)
	if decl.name != nil {
		_record_node(b, decl.name.id, decl.name, decl.id)
		name_atom := _intern_copy(b, decl.name.name)
		_lazy_append(b, &b.umd_exports, Umd_Global_Export{
			name    = name_atom,
			node_id = decl.id,
		})
	}
}

@(private = "file")
_bind_with_clause :: proc "contextless" (b: ^File_Binder, wc: ^ast.With_Clause, parent_id: syntax.Node_Id) {
	if wc == nil {
		return
	}
	_record_node(b, wc.id, wc, parent_id)
	for entry in wc.with_entries {
		if entry == nil {
			continue
		}
		_record_node(b, entry.id, entry, wc.id)
		switch k in entry.key {
		case ^ast.Ident_Name:
			if k != nil {
				_record_node(b, k.id, k, entry.id)
			}
		case ^ast.String_Literal:
			if k != nil {
				_record_node(b, k.id, k, entry.id)
			}
		}
		if entry.value != nil {
			_record_node(b, entry.value.id, entry.value, entry.id)
		}
	}
}

@(private = "file")
_bind_module_export_name :: proc(b: ^File_Binder, name: ast.Module_Export_Name, parent_id: syntax.Node_Id) -> str.Atom {
	switch n in name {
	case ^ast.Ident_Name:
		if n != nil {
			_record_node(b, n.id, n, parent_id)
			return _intern_copy(b, n.name)
		}
	case ^ast.Ident_Ref:
		if n != nil {
			_record_node(b, n.id, n, parent_id)
			return _intern_copy(b, n.name)
		}
	case ^ast.String_Literal:
		if n != nil {
			_record_node(b, n.id, n, parent_id)
			return _intern_copy(b, string(n.value))
		}
	}
	return str.ATOM_EMPTY
}

// =============================================================================
// TypeScript Types & Signatures
// =============================================================================

@(private = "package")
_bind_type_annotation :: #force_inline proc(b: ^File_Binder, ta: ast.Ts_Type, parent_id: syntax.Node_Id) {
	if ta == nil {
		return
	}
	_bind_ts_type(b, ta, parent_id)
}

@(private = "file")
_bind_type_param_decl :: proc(
	b: ^File_Binder,
	tpd: ^ast.Ts_Type_Parameter_Declaration,
	parent_id: syntax.Node_Id,
	scope_container: syntax.Node_Id,
) {
	if tpd == nil {
		return
	}
	_record_node(b, tpd.id, tpd, parent_id)
	tbl := _ensure_locals(b, scope_container)
	for &tp, i in tpd.params {
		_record_node(b, tp.id, &tp, tpd.id)
		if tp.name != nil {
			_record_node(b, tp.name.id, tp.name, tp.id)
			if !b.is_declaration_file {
				for j in 0 ..< i {
					prev_tp := &tpd.params[j]
					if prev_tp.name != nil && prev_tp.name.name == tp.name.name {
						_emit_binder_error(b, diag.DIAG_T_DUPLICATE_IDENTIFIER, tp.name.span, "duplicate_identifier", tp.name.name)
						break
					}
				}
			}
			atom := _intern_copy(b, tp.name.name)
			sym_id := _declare_in_table(b, tbl, SYMBOL_ID_NONE, atom, {.Type_Parameter}, SYMBOL_EXCLUDES_TYPE_PARAMETER, tp.id, false)
			_set_node_symbol(b, tp.id, sym_id)
			_set_node_symbol(b, tp.name.id, sym_id)
		}
		_bind_ts_type(b, tp.constraint, tp.id)
		_bind_ts_type(b, tp.default_type, tp.id)
	}
}

@(private = "package")
_bind_type_arg_instantiation :: proc(b: ^File_Binder, inst: ^ast.Ts_Type_Parameter_Instantiation, parent_id: syntax.Node_Id) {
	if inst == nil {
		return
	}
	_record_node(b, inst.id, inst, parent_id)
	for t in inst.params {
		_bind_ts_type(b, t, inst.id)
	}
}

@(private = "file")
_bind_ts_signature :: proc(b: ^File_Binder, sig: ast.Ts_Signature, parent_id: syntax.Node_Id, owner_sym: Symbol_Id) {
	if sig == nil {
		return
	}
	switch s in sig {
	case ^ast.Ts_Property_Signature:
		if s == nil {
			return
		}
		_record_node(b, s.id, s, parent_id)
		skey := ast.ts_property_signature_key(s)
		if priv, is_priv := skey.(^ast.Private_Ident); is_priv && priv != nil && !b.is_declaration_file {
			_emit_binder_error(b, diag.DIAG_S_PRIVATE_NOT_IN_CLASS, priv.span, "private_not_in_class", priv.name)
		}
		_bind_property_key(b, skey, s.id, s.computed)
		if owner_sym != SYMBOL_ID_NONE {
			if name_atom, has_name := _property_key_atom(b, skey, s.computed); has_name {
				flags := Check_Symbol_Flags{.Property}
				if s.optional {
					flags += {.Optional}
				}
				if s.readonly {
					flags += {.Readonly}
				}
				mem_tbl := _ensure_members(b, owner_sym)
				sym_id := _declare_in_table(b, mem_tbl, owner_sym, name_atom, flags, SYMBOL_EXCLUDES_PROPERTY, s.id, true, false, .Type_Body, parent_id)
				_set_node_symbol(b, s.id, sym_id)
			}
		}
		_bind_type_annotation(b, s.type_annotation, s.id)

	case ^ast.Ts_Method_Signature:
		if s == nil {
			return
		}
		save_scope := _push_scope(b, s.id)
		_record_node(b, s.id, s, parent_id)
		if priv, is_priv := s.key.(^ast.Private_Ident); is_priv && priv != nil && !b.is_declaration_file {
			_emit_binder_error(b, diag.DIAG_S_PRIVATE_NOT_IN_CLASS, priv.span, "private_not_in_class", priv.name)
		}
		_bind_property_key(b, s.key, s.id, s.computed)
		if owner_sym != SYMBOL_ID_NONE {
			if name_atom, has_name := _property_key_atom(b, s.key, s.computed); has_name {
				flags: Check_Symbol_Flags
				excludes: Check_Symbol_Flags
				switch s.kind {
				case .Method:
					flags = {.Method}
					excludes = SYMBOL_EXCLUDES_METHOD
				case .Get:
					flags = {.Get_Accessor}
					excludes = SYMBOL_EXCLUDES_GET_ACCESSOR
				case .Set:
					flags = {.Set_Accessor}
					excludes = SYMBOL_EXCLUDES_SET_ACCESSOR
				}
				if s.optional {
					flags += {.Optional}
				}
				mem_tbl := _ensure_members(b, owner_sym)
				sym_id := _declare_in_table(b, mem_tbl, owner_sym, name_atom, flags, excludes, s.id, true, false, .Type_Body, parent_id)
				_set_node_symbol(b, s.id, sym_id)
			}
		}
		_bind_type_param_decl(b, s.type_parameters, s.id, s.id)
		_bind_this_param(b, s.this_param, s.id)
		_bind_formal_params(b, s.params, s.id, s.id, false, !b.in_ambient, false, s.return_type)
		_bind_type_annotation(b, s.return_type, s.id)
		b.current_scope = save_scope

	case ^ast.Ts_Call_Signature_Declaration:
		if s == nil {
			return
		}
		save_scope := _push_scope(b, s.id)
		_record_node(b, s.id, s, parent_id)
		_bind_type_param_decl(b, s.type_parameters, s.id, s.id)
		_bind_this_param(b, s.this_param, s.id)
		_bind_formal_params(b, s.params, s.id, s.id, false, !b.in_ambient, false, s.return_type)
		_bind_type_annotation(b, s.return_type, s.id)
		b.current_scope = save_scope

	case ^ast.Ts_Construct_Signature_Declaration:
		if s == nil {
			return
		}
		save_scope := _push_scope(b, s.id)
		_record_node(b, s.id, s, parent_id)
		_bind_type_param_decl(b, s.type_parameters, s.id, s.id)
		_bind_formal_params(b, s.params, s.id, s.id, false, !b.in_ambient, false, s.return_type)
		_bind_type_annotation(b, s.return_type, s.id)
		b.current_scope = save_scope

	case ^ast.Ts_Index_Signature:
		_bind_ts_index_signature(b, s, parent_id)
	}
}

@(private = "file")
_bind_ts_index_signature :: proc(b: ^File_Binder, s: ^ast.Ts_Index_Signature, parent_id: syntax.Node_Id) {
	if s == nil {
		return
	}
	_record_node(b, s.id, s, parent_id)
	for p in s.parameters {
		if p == nil {
			continue
		}
		_record_node(b, p.id, p, s.id)
		_bind_type_annotation(b, p.type_annotation, p.id)
	}
	_bind_type_annotation(b, s.type_annotation, s.id)
}

@(private = "package")
_bind_ts_type :: proc(b: ^File_Binder, ty: ast.Ts_Type, parent_id: syntax.Node_Id) {
	if ty == nil {
		return
	}
	switch t in ty {
	case ^ast.Invalid_Ts_Type:
		if t != nil { _record_node(b, t.id, t, parent_id) }
	case ^ast.Ts_Any_Keyword:
		if t != nil { _record_node(b, t.id, t, parent_id) }
	case ^ast.Ts_BigInt_Keyword:
		if t != nil { _record_node(b, t.id, t, parent_id) }
	case ^ast.Ts_Boolean_Keyword:
		if t != nil { _record_node(b, t.id, t, parent_id) }
	case ^ast.Ts_Intrinsic_Keyword:
		if t != nil { _record_node(b, t.id, t, parent_id) }
	case ^ast.Ts_Never_Keyword:
		if t != nil { _record_node(b, t.id, t, parent_id) }
	case ^ast.Ts_Null_Keyword:
		if t != nil { _record_node(b, t.id, t, parent_id) }
	case ^ast.Ts_Number_Keyword:
		if t != nil { _record_node(b, t.id, t, parent_id) }
	case ^ast.Ts_Object_Keyword:
		if t != nil { _record_node(b, t.id, t, parent_id) }
	case ^ast.Ts_String_Keyword:
		if t != nil { _record_node(b, t.id, t, parent_id) }
	case ^ast.Ts_Symbol_Keyword:
		if t != nil { _record_node(b, t.id, t, parent_id) }
	case ^ast.Ts_This_Type:
		if t != nil { _record_node(b, t.id, t, parent_id) }
	case ^ast.Ts_Undefined_Keyword:
		if t != nil { _record_node(b, t.id, t, parent_id) }
	case ^ast.Ts_Unknown_Keyword:
		if t != nil { _record_node(b, t.id, t, parent_id) }
	case ^ast.Ts_Void_Keyword:
		if t != nil { _record_node(b, t.id, t, parent_id) }
	case ^ast.Jsdoc_Unknown_Type:
		if t != nil {
			_record_node(b, t.id, t, parent_id)
			if b.is_ts && !b.is_declaration_file {
				_emit_binder_error(b, diag.DIAG_T_JSDOC_TYPE_SYNTAX, t.span, "jsdoc_type_in_ts")
			}
		}

	case ^ast.Ts_Array_Type:
		if t != nil {
			_record_node(b, t.id, t, parent_id)
			_bind_ts_type(b, t.element_type, t.id)
		}
	case ^ast.Ts_Conditional_Type:
		if t != nil {
			// TS spec: `infer` type parameters declared inside `extends_type` are in scope
			// ONLY within `extends_type` and `true_type` — NEVER in `check_type` or `false_type`.
			_record_node(b, t.id, t, parent_id)
			_bind_ts_type(b, t.check_type, t.id)
			save_scope := _push_scope(b, t.id)
			save_cond := b.conditional_node
			b.conditional_node = t.id
			_bind_ts_type(b, t.extends_type, t.id)
			b.conditional_node = save_cond
			_bind_ts_type(b, t.true_type, t.id)
			b.current_scope = save_scope
			_bind_ts_type(b, t.false_type, t.id)
		}
	case ^ast.Ts_Constructor_Type:
		if t != nil {
			save_scope := _push_scope(b, t.id)
			_record_node(b, t.id, t, parent_id)
			_bind_type_param_decl(b, t.type_parameters, t.id, t.id)
			_bind_formal_params(b, t.params, t.id, t.id, false, !b.in_ambient, false, t.return_type)
			_bind_type_annotation(b, t.return_type, t.id)
			b.current_scope = save_scope
		}
	case ^ast.Ts_Function_Type:
		if t != nil {
			save_scope := _push_scope(b, t.id)
			_record_node(b, t.id, t, parent_id)
			_bind_type_param_decl(b, t.type_parameters, t.id, t.id)
			_bind_this_param(b, t.this_param, t.id)
			_bind_formal_params(b, t.params, t.id, t.id, false, !b.in_ambient, false, t.return_type)
			_bind_type_annotation(b, t.return_type, t.id)
			b.current_scope = save_scope
		}
	case ^ast.Ts_Import_Type:
		if t != nil {
			_record_node(b, t.id, t, parent_id)
			if t.source != nil {
				_record_node(b, t.source.id, t.source, t.id)
			}
			if t.options != nil {
				_bind_expr(b, t.options, t.id)
			}
			_bind_import_type_qualifier(b, t.qualifier, t.id)
			_bind_type_arg_instantiation(b, t.type_arguments, t.id)
		}
	case ^ast.Ts_Indexed_Access_Type:
		if t != nil {
			_record_node(b, t.id, t, parent_id)
			_bind_ts_type(b, t.object_type, t.id)
			_bind_ts_type(b, t.index_type, t.id)
		}
	case ^ast.Ts_Infer_Type:
		if t != nil {
			_record_node(b, t.id, t, parent_id)
			if t.type_parameter != nil {
				tp := t.type_parameter
				_record_node(b, tp.id, tp, t.id)
				if tp.name != nil {
					_record_node(b, tp.name.id, tp.name, tp.id)
					if b.conditional_node != syntax.NODE_ID_NONE {
						tbl := _ensure_locals(b, b.conditional_node)
						atom := _intern_copy(b, tp.name.name)
						sym_id := _declare_in_table(b, tbl, SYMBOL_ID_NONE, atom, {.Type_Parameter}, SYMBOL_EXCLUDES_TYPE_PARAMETER, tp.id, false)
						_set_node_symbol(b, tp.id, sym_id)
						_set_node_symbol(b, tp.name.id, sym_id)
					}
				}
				_bind_ts_type(b, tp.constraint, tp.id)
				_bind_ts_type(b, tp.default_type, tp.id)
			}
		}
	case ^ast.Ts_Intersection_Type:
		if t != nil {
			_record_node(b, t.id, t, parent_id)
			for sub in t.types {
				_bind_ts_type(b, sub, t.id)
			}
		}
	case ^ast.Ts_Literal_Type:
		if t != nil {
			_record_node(b, t.id, t, parent_id)
			switch lit in t.literal {
			case ^ast.Boolean_Literal:
				_bind_expr(b, lit, t.id)
			case ^ast.Numeric_Literal:
				_bind_expr(b, lit, t.id)
			case ^ast.BigInt_Literal:
				_bind_expr(b, lit, t.id)
			case ^ast.String_Literal:
				_bind_expr(b, lit, t.id)
			case ^ast.Template_Literal:
				_bind_template_literal(b, lit, t.id)
			case ^ast.Unary_Expr:
				_bind_expr(b, lit, t.id)
			}
		}
	case ^ast.Ts_Mapped_Type:
		if t != nil {
			save_scope := _push_scope(b, t.id)
			_record_node(b, t.id, t, parent_id)
			if t.type_parameter != nil {
				tp := t.type_parameter
				_record_node(b, tp.id, tp, t.id)
				if tp.name != nil {
					_record_node(b, tp.name.id, tp.name, tp.id)
					tbl := _ensure_locals(b, t.id)
					atom := _intern_copy(b, tp.name.name)
					sym_id := _declare_in_table(b, tbl, SYMBOL_ID_NONE, atom, {.Type_Parameter}, SYMBOL_EXCLUDES_TYPE_PARAMETER, tp.id, false)
					_set_node_symbol(b, tp.id, sym_id)
					_set_node_symbol(b, tp.name.id, sym_id)
				}
				_bind_ts_type(b, tp.constraint, tp.id)
				_bind_ts_type(b, tp.default_type, tp.id)
			}
			_bind_ts_type(b, t.name_type, t.id)
			_bind_ts_type(b, t.type_annotation, t.id)
			b.current_scope = save_scope
		}
	case ^ast.Ts_Named_Tuple_Member:
		if t != nil {
			_record_node(b, t.id, t, parent_id)
			if t.label != nil {
				_record_node(b, t.label.id, t.label, t.id)
			}
			_bind_ts_tuple_elem(b, t.element_type, t.id)
		}
	case ^ast.Ts_Parenthesized_Type:
		if t != nil {
			_record_node(b, t.id, t, parent_id)
			_bind_ts_type(b, t.type_annotation, t.id)
		}
	case ^ast.Ts_Template_Literal_Type:
		if t != nil {
			_record_node(b, t.id, t, parent_id)
			for &q in t.quasis {
				_record_node(b, q.id, &q, t.id)
			}
			for sub in t.types {
				_bind_ts_type(b, sub, t.id)
			}
		}
	case ^ast.Ts_Tuple_Type:
		if t != nil {
			_record_node(b, t.id, t, parent_id)
			for elem in t.element_types {
				_bind_ts_tuple_elem(b, elem, t.id)
			}
		}
	case ^ast.Ts_Type_Literal:
		if t != nil {
			_record_node(b, t.id, t, parent_id)
			tl_sym := _new_symbol(b, str.ATOM_EMPTY, {.Type_Literal}, SYMBOL_ID_NONE, Node_Ref{file = b.file_id, node = t.id}, false)
			_set_node_symbol(b, t.id, tl_sym)
			computed_count := 0
			check_computed := !b.is_declaration_file
			for m in t.members {
				if check_computed {
					#partial switch ms in m {
					case ^ast.Ts_Property_Signature:
						if ms != nil && ms.computed {
							computed_count += 1
						}
					case ^ast.Ts_Method_Signature:
						if ms != nil && ms.computed {
							computed_count += 1
						}
					}
				}
				_bind_ts_signature(b, m, t.id, tl_sym)
			}
			if intrinsics.unlikely(computed_count >= 2) {
				_check_sig_list_computed_symbol_dups(b, t.members)
			}
		}
	case ^ast.Ts_Type_Operator:
		if t != nil {
			_record_node(b, t.id, t, parent_id)
			_bind_ts_type(b, t.type_annotation, t.id)
		}
	case ^ast.Ts_Type_Predicate:
		if t != nil {
			_record_node(b, t.id, t, parent_id)
			if !b.is_declaration_file && !_is_valid_type_predicate_position(b, parent_id, t) {
				_emit_binder_error(b, diag.DIAG_T_TYPE_PREDICATE_POSITION, t.span, "type_predicate_position")
			}
			switch pn in t.parameter_name {
			case ^ast.Ident_Name:
				if pn != nil {
					_record_node(b, pn.id, pn, t.id)
				}
			case ^ast.Ts_This_Type:
				if pn != nil {
					_record_node(b, pn.id, pn, t.id)
				}
			}
			_bind_type_annotation(b, t.type_annotation, t.id)
		}
	case ^ast.Ts_Type_Query:
		if t != nil {
			_record_node(b, t.id, t, parent_id)
			save_tq := b.in_type_query
			b.in_type_query = true
			switch en in t.expr_name {
			case ^ast.Ident_Ref:
				if en != nil {
					_record_node(b, en.id, en, t.id)
					_set_node_flow(b, en.id, b.fb.current_flow)
				}
			case ^ast.Ts_Qualified_Name:
				_bind_ts_qualified_name(b, en, t.id)
			case ^ast.This_Expr:
				if en != nil {
					_record_node(b, en.id, en, t.id)
					_set_node_flow(b, en.id, b.fb.current_flow)
				}
			case ^ast.Ts_Import_Type:
				_bind_ts_type(b, en, t.id)
			}
			b.in_type_query = save_tq
			_bind_type_arg_instantiation(b, t.type_arguments, t.id)
		}
	case ^ast.Ts_Type_Reference:
		if t != nil {
			_record_node(b, t.id, t, parent_id)
			_bind_ts_type_name(b, ast.ts_type_ref_name(t), t.id)
			_bind_type_arg_instantiation(b, t.type_arguments, t.id)
		}
	case ^ast.Ts_Union_Type:
		if t != nil {
			_record_node(b, t.id, t, parent_id)
			for sub in t.types {
				_bind_ts_type(b, sub, t.id)
			}
		}
	case ^ast.Jsdoc_Nullable_Type:
		if t != nil {
			_record_node(b, t.id, t, parent_id)
			if b.is_ts && !b.is_declaration_file {
				_emit_binder_error(b, diag.DIAG_T_JSDOC_TYPE_SYNTAX, t.span, "jsdoc_type_in_ts")
			}
			_bind_ts_type(b, t.type_annotation, t.id)
		}
	case ^ast.Jsdoc_Non_Nullable_Type:
		if t != nil {
			_record_node(b, t.id, t, parent_id)
			if b.is_ts && !b.is_declaration_file {
				_emit_binder_error(b, diag.DIAG_T_JSDOC_TYPE_SYNTAX, t.span, "jsdoc_type_in_ts")
			}
			_bind_ts_type(b, t.type_annotation, t.id)
		}
	}
}

@(private = "file")
_bind_ts_tuple_elem :: proc(b: ^File_Binder, elem: ast.Ts_Tuple_Elem, parent_id: syntax.Node_Id) {
	if e, is_opt := elem.(^ast.Ts_Optional_Type); is_opt {
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_bind_ts_type(b, e.type_annotation, e.id)
		}
		return
	}
	if e, is_rest := elem.(^ast.Ts_Rest_Type); is_rest {
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_bind_ts_type(b, e.type_annotation, e.id)
		}
		return
	}
	if ty, ok := ast.ts_tuple_elem_as_type(elem); ok {
		_bind_ts_type(b, ty, parent_id)
	}
}

@(private = "file")
_bind_ts_type_name :: proc "contextless" (b: ^File_Binder, tn: ast.Ts_Type_Name, parent_id: syntax.Node_Id) {
	switch n in tn {
	case ^ast.Ident_Ref:
		if n != nil {
			_record_node(b, n.id, n, parent_id)
			if b.in_type_query {
				_set_node_flow(b, n.id, b.fb.current_flow)
			}
		}
	case ^ast.Ts_Qualified_Name:
		_bind_ts_qualified_name(b, n, parent_id)
	case ^ast.This_Expr:
		if n != nil {
			_record_node(b, n.id, n, parent_id)
			if b.in_type_query {
				_set_node_flow(b, n.id, b.fb.current_flow)
			}
		}
	}
}

@(private = "file")
_bind_ts_qualified_name :: proc "contextless" (b: ^File_Binder, qn: ^ast.Ts_Qualified_Name, parent_id: syntax.Node_Id) {
	if qn == nil {
		return
	}
	_record_node(b, qn.id, qn, parent_id)
	if b.in_type_query {
		_set_node_flow(b, qn.id, b.fb.current_flow)
	}
	_bind_ts_type_name(b, qn.left, qn.id)
	if qn.right != nil {
		_record_node(b, qn.right.id, qn.right, qn.id)
	}
}

@(private = "file")
_bind_import_type_qualifier :: proc "contextless" (b: ^File_Binder, q: ast.Ts_Import_Type_Qualifier, parent_id: syntax.Node_Id) {
	switch v in q {
	case ^ast.Ident_Name:
		if v != nil {
			_record_node(b, v.id, v, parent_id)
		}
	case ^ast.Ts_Import_Type_Qualified_Name:
		if v != nil {
			_record_node(b, v.id, v, parent_id)
			_bind_import_type_qualifier(b, v.left, v.id)
			if v.right != nil {
				_record_node(b, v.right.id, v.right, v.id)
			}
		}
	}
}

// =============================================================================
// Property Keys & Class Modifier Helpers
// =============================================================================

@(private = "package")
_bind_property_key :: proc(b: ^File_Binder, key: ast.Property_Key, parent_id: syntax.Node_Id, computed: bool) {
	_ = computed
	if k, is_id := key.(^ast.Ident_Name); is_id {
		if k != nil {
			_record_node(b, k.id, k, parent_id)
		}
		return
	}
	if k, is_priv := key.(^ast.Private_Ident); is_priv {
		if k != nil {
			_record_node(b, k.id, k, parent_id)
		}
		return
	}
	if expr, ok := ast.property_key_as_expr(key); ok {
		_bind_expr(b, expr, parent_id)
	}
}

@(private = "package", require_results)
_property_key_atom :: proc(b: ^File_Binder, key: ast.Property_Key, computed: bool) -> (str.Atom, bool) {
	if k, is_id := key.(^ast.Ident_Name); is_id {
		if k != nil && !computed {
			return _intern_copy(b, k.name), true
		}
		return str.ATOM_EMPTY, false
	}
	if k, is_priv := key.(^ast.Private_Ident); is_priv {
		if k != nil && !computed {
			return _intern_private(b, k.name), true
		}
		return str.ATOM_EMPTY, false
	}
	if expr, ok := ast.property_key_as_expr(key); ok {
		unwrapped := ast.expr_without_parens(expr)
		#partial switch e in unwrapped {
		case ^ast.String_Literal:
			if e != nil {
				return _intern_copy(b, string(e.value)), true
			}
		case ^ast.Numeric_Literal:
			if e != nil {
				return _intern_numeric_key(b, e), true
			}
		case ^ast.Template_Literal:
			if e != nil && len(e.expressions) == 0 && len(e.quasis) == 1 {
				return _intern_copy(b, string(e.quasis[0].cooked)), true
			}
		}
	}
	return str.ATOM_EMPTY, false
}

@(private = "package", require_results)
_accessibility_to_flag :: proc "contextless" (acc: ast.Ts_Accessibility) -> Check_Symbol_Flags {
	switch acc {
	case .None:
		return {}
	case .Public:
		return {.Public}
	case .Protected:
		return {.Protected}
	case .Private:
		return {.Private}
	}
	return {}
}

@(private = "package", require_results)
_class_member_flags :: proc "contextless" (cmf: ast.Class_Member_Flags, acc: ast.Ts_Accessibility) -> Check_Symbol_Flags {
	f := _accessibility_to_flag(acc)
	if .Static in cmf {
		f += {.Static}
	}
	if .Optional in cmf {
		f += {.Optional}
	}
	if .Readonly in cmf {
		f += {.Readonly}
	}
	if .Abstract in cmf {
		f += {.Abstract}
	}
	if .Declare in cmf {
		f += {.Ambient}
	}
	return f
}
