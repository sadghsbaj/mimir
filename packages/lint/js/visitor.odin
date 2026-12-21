#+vet explicit-allocators
package lint_js

import "mimir:ast"
import "mimir:ecmascript"
import "mimir:regex"
import sp "mimir:span"

// =============================================================================
// Single-Pass Recursive AST Visitor
// =============================================================================

@(private = "package")
_visit_program :: proc(l: ^_Linter, prog: ^ast.Program) {
	if prog == nil || l.stopped {
		return
	}
	_check_duplicate_imports_in_stmts(l, prog.body)
	_check_unreachable_stmt_list(l, prog.body)
	prev_stmt: ast.Stmt = nil
	for stmt in prog.body {
		if l.stopped {
			return
		}
		l.in_stmt_list = true
		l.prev_list_stmt = prev_stmt
		_visit_stmt(l, stmt)
		prev_stmt = stmt
	}
	l.in_stmt_list = false
	l.prev_list_stmt = nil
}

@(private = "file")
_visit_stmt_list :: proc(l: ^_Linter, stmts: []ast.Stmt) {
	_check_unreachable_stmt_list(l, stmts)
	prev_stmt: ast.Stmt = nil
	for stmt in stmts {
		if l.stopped {
			return
		}
		l.in_stmt_list = true
		l.prev_list_stmt = prev_stmt
		_visit_stmt(l, stmt)
		prev_stmt = stmt
	}
	l.in_stmt_list = false
	l.prev_list_stmt = nil
}

@(private = "file")
_visit_stmt :: proc(l: ^_Linter, stmt: ast.Stmt) {
	if l.stopped {
		return
	}
	is_in_list := l.in_stmt_list
	prev_list_stmt := l.prev_list_stmt if is_in_list else nil
	l.in_stmt_list = false
	l.prev_list_stmt = nil
	switch s in stmt {
	case ^ast.Invalid_Stmt, ^ast.Empty_Stmt:
		return
	case ^ast.Block_Stmt:
		if s == nil {
			return
		}
		_check_no_empty_block(l, s)
		_visit_stmt_list(l, s.body)
	case ^ast.Expr_Stmt:
		if s == nil {
			return
		}
		prev := l.in_expr_stmt
		l.in_expr_stmt = true
		_visit_expr(l, s.expression, false)
		l.in_expr_stmt = prev
	case ^ast.If_Stmt:
		if s == nil {
			return
		}
		_check_constant_condition(l, s.test, false, nil)
		_check_cond_assign(l, s.test, false)
		_visit_expr(l, s.test, false)
		_visit_stmt(l, s.consequent)
		if s.alternate != nil {
			_visit_stmt(l, s.alternate)
		}
	case ^ast.While_Stmt:
		if s == nil {
			return
		}
		_check_constant_condition(l, s.test, true, s.body)
		_check_cond_assign(l, s.test, false)
		_visit_expr(l, s.test, false)
		pushed := _push_ctrl(l, _Control_Frame{kind = .Loop})
		_visit_stmt(l, s.body)
		_pop_ctrl(l, pushed)
	case ^ast.Do_While_Stmt:
		if s == nil {
			return
		}
		_check_constant_condition(l, s.test, true, s.body)
		_check_cond_assign(l, s.test, false)
		pushed := _push_ctrl(l, _Control_Frame{kind = .Loop})
		_visit_stmt(l, s.body)
		_pop_ctrl(l, pushed)
		_visit_expr(l, s.test, false)
	case ^ast.For_Stmt:
		if s == nil {
			return
		}
		switch init in s.init {
		case ^ast.Variable_Declaration:
			_visit_var_decl(l, init, false, false)
		case ast.Expr:
			_visit_expr(l, init, false)
		}
		if s.test != nil {
			_check_constant_condition(l, s.test, true, s.body)
			_check_cond_assign(l, s.test, false)
			_visit_expr(l, s.test, false)
		}
		if s.update != nil {
			_visit_expr(l, s.update, false)
		}
		pushed := _push_ctrl(l, _Control_Frame{kind = .Loop})
		_visit_stmt(l, s.body)
		_pop_ctrl(l, pushed)
	case ^ast.For_In_Stmt:
		if s == nil {
			return
		}
		switch left in s.left {
		case ^ast.Variable_Declaration:
			_visit_var_decl(l, left, true, false)
		case ast.Assign_Target:
			_visit_assign_target(l, left)
		}
		_visit_expr(l, s.right, false)
		pushed := _push_ctrl(l, _Control_Frame{kind = .Loop})
		_visit_stmt(l, s.body)
		_pop_ctrl(l, pushed)
	case ^ast.For_Of_Stmt:
		if s == nil {
			return
		}
		switch left in s.left {
		case ^ast.Variable_Declaration:
			_visit_var_decl(l, left, true, false)
		case ast.Assign_Target:
			_visit_assign_target(l, left)
		}
		_visit_expr(l, s.right, false)
		pushed := _push_ctrl(l, _Control_Frame{kind = .Loop})
		_visit_stmt(l, s.body)
		_pop_ctrl(l, pushed)
	case ^ast.Continue_Stmt:
		if s == nil {
			return
		}
		_mark_label_used(l, s.label)
		_check_unsafe_finally_break_or_continue(l, s.span, s.label, false)
	case ^ast.Break_Stmt:
		if s == nil {
			return
		}
		_mark_label_used(l, s.label)
		_check_unsafe_finally_break_or_continue(l, s.span, s.label, true)
	case ^ast.Return_Stmt:
		if s == nil {
			return
		}
		_check_unsafe_finally_return_or_throw(l, s.span, "return")
		if s.argument != nil {
			if l.in_async_fn {
				_check_useless_promise_resolve_reject(l, s.argument)
			}
			_visit_expr(l, s.argument, false)
		}
	case ^ast.Throw_Stmt:
		if s == nil {
			return
		}
		_check_unsafe_finally_return_or_throw(l, s.span, "throw")
		_check_throw_new_error(l, s)
		_visit_expr(l, s.argument, false)
	case ^ast.With_Stmt:
		if s == nil {
			return
		}
		_visit_expr(l, s.object, false)
		_visit_stmt(l, s.body)
	case ^ast.Switch_Stmt:
		if s == nil {
			return
		}
		_check_no_empty_switch(l, s)
		_check_switch_correctness(l, s)
		_visit_expr(l, s.discriminant, false)
		pushed := _push_ctrl(l, _Control_Frame{kind = .Switch})
		for c in s.cases {
			if c == nil || l.stopped {
				continue
			}
			if c.test != nil {
				_visit_expr(l, c.test, false)
			}
			_visit_stmt_list(l, c.consequent)
		}
		_pop_ctrl(l, pushed)
	case ^ast.Labeled_Stmt:
		if s == nil {
			return
		}
		pushed := false
		if s.label != nil {
			pushed = _push_ctrl(
				l,
				_Control_Frame{
					kind       = .Label,
					label_name = s.label.name,
					label_span = s.label.span,
					label_used = false,
				},
			)
		}
		_visit_stmt(l, s.body)
		_leave_label_check_unused(l, pushed)
	case ^ast.Try_Stmt:
		if s == nil {
			return
		}
		if s.block != nil {
			_check_no_empty_block(l, s.block)
			_visit_stmt_list(l, s.block.body)
		}
		if s.handler != nil {
			if s.handler.param != nil {
				_check_shadow_restricted_pattern(l, s.handler.param.pattern)
				_visit_binding_pattern(l, s.handler.param.pattern)
				if s.handler.param.type_annotation != nil {
					_visit_ts_type(l, s.handler.param.type_annotation)
				}
			}
			if s.handler.body != nil {
				_check_no_empty_block(l, s.handler.body)
				_visit_stmt_list(l, s.handler.body.body)
			}
		}
		if s.finalizer != nil {
			_check_no_empty_block(l, s.finalizer)
			pushed := _push_ctrl(l, _Control_Frame{kind = .Finally})
			_visit_stmt_list(l, s.finalizer.body)
			_pop_ctrl(l, pushed)
		}
	case ^ast.Debugger_Stmt:
		_check_no_debugger(l, s, is_in_list, prev_list_stmt)
	case ^ast.Variable_Declaration:
		_visit_var_decl(l, s, false, false)
	case ^ast.Function_Node:
		_visit_function(l, s)
	case ^ast.Class_Node:
		_visit_class(l, s)
	case ^ast.Ts_Enum_Declaration:
		if s == nil {
			return
		}
		if s.declare {
			l.ambient_depth += 1
		}
		if s.name != nil && (s.declare || l.ambient_depth > 0) {
			_mark_symbol_exempt(l, s.name.symbol_id)
		}
		if s.body != nil {
			for m in s.body.members {
				if m != nil && m.initializer != nil {
					_visit_expr(l, m.initializer, false)
				}
			}
		}
		if s.declare {
			l.ambient_depth -= 1
		}
	case ^ast.Ts_Type_Alias_Declaration:
		if s == nil {
			return
		}
		if s.declare {
			l.ambient_depth += 1
		}
		if s.name != nil && (s.declare || l.ambient_depth > 0) {
			_mark_symbol_exempt(l, s.name.symbol_id)
		}
		_mark_type_params_exempt(l, s.type_parameters)
		_visit_ts_type_params(l, s.type_parameters)
		_visit_ts_type(l, s.type_annotation)
		if s.declare {
			l.ambient_depth -= 1
		}
	case ^ast.Ts_Interface_Declaration:
		if s == nil {
			return
		}
		if s.declare {
			l.ambient_depth += 1
		}
		if s.name != nil && (s.declare || l.ambient_depth > 0) {
			_mark_symbol_exempt(l, s.name.symbol_id)
		}
		_mark_type_params_exempt(l, s.type_parameters)
		_visit_ts_type_params(l, s.type_parameters)
		for h in s.extends {
			if h != nil && h.type_arguments != nil {
				_visit_ts_type_args(l, h.type_arguments)
			}
		}
		if s.body != nil {
			for sig in s.body.body {
				_visit_ts_signature(l, sig)
			}
		}
		if s.declare {
			l.ambient_depth -= 1
		}
	case ^ast.Ts_Module_Declaration:
		if s == nil {
			return
		}
		if s.declare || s.kind == .Global {
			l.ambient_depth += 1
		}
		if id, ok := s.name.(^ast.Binding_Ident); ok && id != nil && l.ambient_depth > 0 {
			_mark_symbol_exempt(l, id.symbol_id)
		}
		switch body in s.body {
		case ^ast.Ts_Module_Declaration:
			_visit_stmt(l, body)
		case ^ast.Ts_Module_Block:
			if body != nil {
				_check_duplicate_imports_in_stmts(l, body.body)
				_visit_stmt_list(l, body.body)
			}
		}
		if s.declare || s.kind == .Global {
			l.ambient_depth -= 1
		}
	case ^ast.Ts_Import_Equals_Declaration:
		if s != nil {
			_check_shadow_restricted_ident(l, s.name)
			if ext, ok := s.module_reference.(^ast.Ts_External_Module_Reference); ok && ext != nil {
				_check_prefer_node_protocol_lit(l, ext.expression)
			}
		}
	case ^ast.Import_Declaration:
		if s == nil {
			return
		}
		_check_prefer_node_protocol_lit(l, s.source)
		_check_svelte_legacy_context(l, s)
		_check_astro_import(l, s)
		for spec in s.specifiers {
			switch sp_item in spec {
			case ^ast.Import_Specifier:
				if sp_item != nil {
					_check_shadow_restricted_ident(l, sp_item.local)
				}
			case ^ast.Import_Default_Specifier:
				if sp_item != nil {
					_check_shadow_restricted_ident(l, sp_item.local)
				}
			case ^ast.Import_Namespace_Specifier:
				if sp_item != nil {
					_check_shadow_restricted_ident(l, sp_item.local)
				}
			}
		}
	case ^ast.Export_Declaration:
		if s == nil {
			return
		}
		// Mark exported declaration symbols as exempt from `no-unused-vars`.
		_mark_decl_exempt(l, s.declaration)
		switch d in s.declaration {
		case ^ast.Variable_Declaration:
			_visit_var_decl(l, d, false, true)
		case ^ast.Function_Node:
			_visit_function(l, d)
		case ^ast.Class_Node:
			_visit_class(l, d)
		case ^ast.Ts_Enum_Declaration:
			_visit_stmt(l, d)
		case ^ast.Ts_Type_Alias_Declaration:
			_visit_stmt(l, d)
		case ^ast.Ts_Interface_Declaration:
			_visit_stmt(l, d)
		case ^ast.Ts_Module_Declaration:
			_visit_stmt(l, d)
		case ^ast.Ts_Import_Equals_Declaration:
			_visit_stmt(l, d)
		}
	case ^ast.Export_Named_Declaration:
		if s == nil {
			return
		}
		for spec in s.specifiers {
			if spec == nil {
				continue
			}
			if id, ok := spec.local.(^ast.Ident_Ref); ok {
				_check_no_undef(l, id, false)
			}
		}
	case ^ast.Export_From_Declaration:
		if s != nil {
			_check_prefer_node_protocol_lit(l, s.source)
		}
	case ^ast.Export_All_Declaration:
		if s != nil {
			_check_prefer_node_protocol_lit(l, s.source)
		}
	case ^ast.Ts_Namespace_Export_Declaration:
		return
	case ^ast.Export_Default_Declaration:
		if s == nil {
			return
		}
		switch d in s.declaration {
		case ^ast.Function_Node:
			if d != nil && d.name != nil {
				_mark_symbol_exempt(l, d.name.symbol_id)
			}
			_visit_function(l, d)
		case ^ast.Class_Node:
			if d != nil && d.name != nil {
				_mark_symbol_exempt(l, d.name.symbol_id)
			}
			_visit_class(l, d)
		case ^ast.Ts_Interface_Declaration:
			if d != nil && d.name != nil {
				_mark_symbol_exempt(l, d.name.symbol_id)
			}
			_visit_stmt(l, d)
		case ast.Expr:
			_visit_expr(l, d, false)
		}
	case ^ast.Ts_Export_Assignment:
		if s != nil {
			_visit_expr(l, s.expression, false)
		}
	}
}

@(private = "file")
_visit_var_decl :: proc(
	l: ^_Linter,
	decl: ^ast.Variable_Declaration,
	is_for_in_or_of: bool,
	is_exported: bool,
) {
	if decl == nil || l.stopped {
		return
	}
	if decl.declare {
		l.ambient_depth += 1
	}
	_check_no_var(l, decl)
	_check_prefer_const(l, decl, is_for_in_or_of, is_exported)
	_check_explicit_var_fn_return_type(l, decl, is_for_in_or_of)
	for &vd in decl.declarations {
		if l.ambient_depth > 0 {
			_mark_pattern_exempt(l, vd.binding)
		}
		_check_shadow_restricted_pattern(l, vd.binding)
		_visit_binding_pattern(l, vd.binding)
		if vd.type_annotation != nil {
			_visit_ts_type(l, vd.type_annotation)
		}
		if vd.init != nil {
			if id, ok := vd.binding.(^ast.Binding_Ident); ok && id != nil {
				_check_named_secret_assignment(l, id.name, vd.init)
			}
			_visit_expr(l, vd.init, false)
		}
	}
	if decl.declare {
		l.ambient_depth -= 1
	}
}

@(private = "file")
_visit_function :: proc(l: ^_Linter, fn: ^ast.Function_Node) {
	if fn == nil || l.stopped {
		return
	}
	is_ambient_or_overload := (.Declare in fn.flags) || fn.body == nil
	if is_ambient_or_overload {
		l.ambient_depth += 1
		if fn.name != nil && (.Declare in fn.flags) {
			_mark_symbol_exempt(l, fn.name.symbol_id)
		}
		_mark_params_exempt(l, fn.params)
		_mark_type_params_exempt(l, fn.type_parameters)
	}
	_check_shadow_restricted_ident(l, fn.name)
	_check_explicit_fn_decl_return_type(l, fn)
	_visit_ts_type_params(l, fn.type_parameters)
	if fn.this_param != nil && fn.this_param.type_annotation != nil {
		_visit_ts_type(l, fn.this_param.type_annotation)
	}
	_visit_formal_params(l, fn.params, is_ambient_or_overload)
	if fn.return_type != nil {
		_visit_ts_type(l, fn.return_type)
	}
	if fn.body != nil {
		kind: _Control_Kind = .Function_Async if (.Async in fn.flags) else .Function_Sync
		pushed := _push_ctrl(l, _Control_Frame{kind = kind})
		l.fn_depth += 1
		_visit_stmt_list(l, fn.body.statements)
		l.fn_depth -= 1
		_pop_ctrl(l, pushed)
	}
	if is_ambient_or_overload {
		l.ambient_depth -= 1
	}
}

@(private = "file")
_visit_arrow :: proc(l: ^_Linter, arrow: ^ast.Arrow_Function_Expr) {
	if arrow == nil || l.stopped {
		return
	}
	_visit_ts_type_params(l, arrow.type_parameters)
	_visit_formal_params(l, arrow.params, false)
	if arrow.return_type != nil {
		_visit_ts_type(l, arrow.return_type)
	}
	kind: _Control_Kind = .Function_Async if (.Async in arrow.flags) else .Function_Sync
	pushed := _push_ctrl(l, _Control_Frame{kind = kind})
	l.fn_depth += 1
	switch body in arrow.body {
	case ^ast.Function_Body:
		if body != nil {
			_visit_stmt_list(l, body.statements)
		}
	case ast.Expr:
		if l.in_async_fn {
			_check_useless_promise_resolve_reject(l, body)
		}
		_visit_expr(l, body, false)
	}
	l.fn_depth -= 1
	_pop_ctrl(l, pushed)
}

@(private = "file")
_visit_formal_params :: proc(l: ^_Linter, params: ^ast.Formal_Parameters, is_signature: bool) {
	if params == nil {
		return
	}
	if !is_signature {
		_check_shadow_restricted_params(l, params)
	}
	for &item in params.items {
		for dec in item.decorators {
			if dec != nil {
				_visit_expr(l, dec.expression, false)
			}
		}
		// Parameter properties (`constructor(public x: number)`) are class fields -> exempt from unused-vars.
		if item.accessibility != .None || (.Readonly in item.flags) || (.Override in item.flags) {
			_mark_pattern_exempt(l, item.pattern)
		}
		_visit_binding_pattern(l, item.pattern)
		if item.type_annotation != nil {
			_visit_ts_type(l, item.type_annotation)
		}
		if item.initializer != nil {
			_visit_expr(l, item.initializer, false)
		}
	}
	if params.rest != nil {
		for dec in params.rest.decorators {
			if dec != nil {
				_visit_expr(l, dec.expression, false)
			}
		}
		if params.rest.rest != nil {
			_visit_binding_pattern(l, params.rest.rest.argument)
		}
		if params.rest.type_annotation != nil {
			_visit_ts_type(l, params.rest.type_annotation)
		}
	}
}

@(private = "file")
_visit_class :: proc(l: ^_Linter, cls: ^ast.Class_Node) {
	if cls == nil || l.stopped {
		return
	}
	is_decl := .Declare in cls.flags
	if is_decl {
		l.ambient_depth += 1
		if cls.name != nil {
			_mark_symbol_exempt(l, cls.name.symbol_id)
		}
	}
	for dec in cls.decorators {
		if dec != nil {
			_visit_expr(l, dec.expression, false)
		}
	}
	_check_shadow_restricted_ident(l, cls.name)
	_visit_ts_type_params(l, cls.type_parameters)
	if cls.super_class != nil {
		_visit_expr(l, cls.super_class, false)
	}
	if cls.super_type_arguments != nil {
		_visit_ts_type_args(l, cls.super_type_arguments)
	}
	for impl in cls.implements {
		if impl != nil && impl.type_arguments != nil {
			_visit_ts_type_args(l, impl.type_arguments)
		}
	}
	if cls.body != nil {
		for elem in cls.body.body {
			switch el in elem {
			case ^ast.Static_Block:
				if el != nil {
					pushed := _push_ctrl(l, _Control_Frame{kind = .Function_Sync})
					_visit_stmt_list(l, el.body)
					_pop_ctrl(l, pushed)
				}
			case ^ast.Method_Definition:
				if el == nil {
					continue
				}
				for dec in el.decorators {
					if dec != nil {
						_visit_expr(l, dec.expression, false)
					}
				}
				if .Computed in el.flags {
					if k_expr, ok := ast.property_key_as_expr(el.key); ok {
						_visit_expr(l, k_expr, false)
					}
				}
				if el.value != nil {
					_check_explicit_method_return_type(l, el)
					if (.Abstract in el.flags) || el.value.body == nil {
						_mark_params_exempt(l, el.value.params)
						_mark_type_params_exempt(l, el.value.type_parameters)
					}
					_visit_function(l, el.value)
				}
			case ^ast.Property_Definition:
				if el == nil {
					continue
				}
				for dec in el.decorators {
					if dec != nil {
						_visit_expr(l, dec.expression, false)
					}
				}
				if .Computed in el.flags {
					if k_expr, ok := ast.property_key_as_expr(el.key); ok {
						_visit_expr(l, k_expr, false)
					}
				}
				if el.type_annotation != nil {
					_visit_ts_type(l, el.type_annotation)
				}
				if el.value != nil {
					if kn, ok := ecmascript.prop_name(el.key, .Computed in el.flags); ok {
						_check_named_secret_assignment(l, kn, el.value)
					}
					_visit_expr(l, el.value, false)
				}
			case ^ast.Accessor_Property:
				if el == nil {
					continue
				}
				for dec in el.decorators {
					if dec != nil {
						_visit_expr(l, dec.expression, false)
					}
				}
				if .Computed in el.flags {
					if k_expr, ok := ast.property_key_as_expr(el.key); ok {
						_visit_expr(l, k_expr, false)
					}
				}
				if el.type_annotation != nil {
					_visit_ts_type(l, el.type_annotation)
				}
				if el.value != nil {
					_visit_expr(l, el.value, false)
				}
			case ^ast.Ts_Index_Signature:
				if el != nil {
					for p in el.parameters {
						if p != nil && p.type_annotation != nil {
							_visit_ts_type(l, p.type_annotation)
						}
					}
					if el.type_annotation != nil {
						_visit_ts_type(l, el.type_annotation)
					}
				}
			}
		}
	}
	if is_decl {
		l.ambient_depth -= 1
	}
}

@(private = "file")
_visit_binding_pattern :: proc(l: ^_Linter, pat: ast.Binding_Pattern) {
	switch p in pat {
	case ^ast.Invalid_Binding, ^ast.Binding_Ident:
		return
	case ^ast.Object_Pattern:
		if p == nil {
			return
		}
		// FP GUARD (`no-unused-vars`): Rest siblings (`const { password, ...safe } = user;`) are exempt!
		has_rest := p.rest != nil
		for &prop in p.properties {
			if has_rest {
				_mark_pattern_exempt(l, prop.value)
			}
			if prop.computed {
				if k_expr, ok := ast.property_key_as_expr(ast.binding_property_key(&prop)); ok {
					_visit_expr(l, k_expr, false)
				}
			}
			_visit_binding_pattern(l, prop.value)
		}
		if p.rest != nil {
			_visit_binding_pattern(l, p.rest.argument)
		}
	case ^ast.Array_Pattern:
		if p == nil {
			return
		}
		for elem in p.elements {
			if bp, ok := elem.(ast.Binding_Pattern); ok {
				_visit_binding_pattern(l, bp)
			}
		}
		if p.rest != nil {
			_visit_binding_pattern(l, p.rest.argument)
		}
	case ^ast.Assignment_Pattern:
		if p == nil {
			return
		}
		_visit_binding_pattern(l, p.left)
		_visit_expr(l, p.right, false)
	}
}

@(private = "file")
_visit_assign_target :: proc(l: ^_Linter, target: ast.Assign_Target) {
	switch t in target {
	case ^ast.Invalid_Expr:
		return
	case ^ast.Ident_Ref:
		_check_no_undef(l, t, false)
	case ^ast.Computed_Member_Expr:
		if t != nil {
			_visit_expr(l, t.object, false)
			_visit_expr(l, t.expression, false)
		}
	case ^ast.Static_Member_Expr:
		if t != nil {
			_visit_expr(l, t.object, false)
		}
	case ^ast.Private_Field_Expr:
		if t != nil {
			_visit_expr(l, t.object, false)
		}
	case ^ast.Ts_As_Expr:
		if t != nil {
			_visit_expr(l, t.expression, false)
			_visit_ts_type(l, t.type_annotation)
		}
	case ^ast.Ts_Satisfies_Expr:
		if t != nil {
			_visit_expr(l, t.expression, false)
			_visit_ts_type(l, t.type_annotation)
		}
	case ^ast.Ts_Non_Null_Expr:
		if t != nil {
			_check_no_non_null_assertion(l, t)
			_visit_expr(l, t.expression, false)
		}
	case ^ast.Ts_Type_Assertion:
		if t != nil {
			_visit_ts_type(l, t.type_annotation)
			_visit_expr(l, t.expression, false)
		}
	case ^ast.Array_Assign_Target:
		if t != nil {
			for elem in t.elements {
				switch el in elem {
				case ^ast.Elision:
				case ^ast.Assign_Target_With_Default:
					if el != nil {
						_visit_assign_target(l, el.binding)
						_visit_expr(l, el.init, false)
					}
				case ast.Assign_Target:
					_visit_assign_target(l, el)
				}
			}
			if t.rest != nil {
				_visit_assign_target(l, t.rest.target)
			}
		}
	case ^ast.Object_Assign_Target:
		if t != nil {
			for prop in t.properties {
				switch p in prop {
				case ^ast.Assign_Target_Property_Ident:
					if p != nil {
						_check_no_undef(l, p.binding, false)
						if p.init != nil {
							_visit_expr(l, p.init, false)
						}
					}
				case ^ast.Assign_Target_Property_Property:
					if p != nil {
						if p.computed {
							if k_expr, ok := ast.property_key_as_expr(p.name); ok {
								_visit_expr(l, k_expr, false)
							}
						}
						switch b in p.binding {
						case ^ast.Assign_Target_With_Default:
							if b != nil {
								_visit_assign_target(l, b.binding)
								_visit_expr(l, b.init, false)
							}
						case ast.Assign_Target:
							_visit_assign_target(l, b)
						}
					}
				}
			}
			if t.rest != nil {
				_visit_assign_target(l, t.rest.target)
			}
		}
	}
}

@(private = "file")
_visit_expr :: proc(l: ^_Linter, expr: ast.Expr, is_typeof_operand: bool) {
	if l.stopped || expr == nil {
		return
	}
	is_stmt_expr := l.in_expr_stmt
	l.in_expr_stmt = false

	switch e in expr {
	case ^ast.Invalid_Expr, ^ast.Host_Expr, ^ast.Boolean_Literal, ^ast.Null_Literal,
	     ^ast.Numeric_Literal, ^ast.BigInt_Literal, ^ast.This_Expr, ^ast.Super_Expr,
	     ^ast.Import_Meta, ^ast.New_Target:
		return
	case ^ast.Ident_Ref:
		_check_no_undef(l, e, is_typeof_operand)
		_check_svelte_legacy_slots_ident(l, e)
	case ^ast.String_Literal:
		if e != nil {
			if s, ok := _string_lit_value(e); ok {
				_ = _check_string_provider_secret(l, s, e.span)
			}
		}
	case ^ast.RegExp_Literal:
		if e != nil {
			_check_empty_char_class(l, e.pattern, e.span)
			_check_no_redos(l, e.pattern, transmute(regex.Flags)e.flags, e.span)
		}
	case ^ast.Array_Expr:
		if e == nil {
			return
		}
		for elem in e.elements {
			if sp_el, ok := elem.(^ast.Spread_Element); ok && sp_el != nil {
				_check_reduce_accumulating_spread(l, sp_el)
				_visit_expr(l, sp_el.argument, false)
			} else if ex, is_ex := ast.array_elem_as_expr(elem); is_ex {
				_visit_expr(l, ex, false)
			}
		}
	case ^ast.Object_Expr:
		if e == nil {
			return
		}
		_check_no_dupe_keys(l, e)
		for prop in e.properties {
			switch p in prop {
			case ^ast.Object_Property:
				if p == nil {
					continue
				}
				if .Computed in p.flags {
					if k_expr, ok := ast.property_key_as_expr(ast.object_property_key(p)); ok {
						_visit_expr(l, k_expr, false)
					}
				}
				if p.kind == .Init {
					if kn, ok := ecmascript.prop_name(ast.object_property_key(p), .Computed in p.flags); ok {
						_check_named_secret_assignment(l, kn, p.value)
					}
				}
				_visit_expr(l, p.value, false)
			case ^ast.Object_Method_Property:
				if p == nil {
					continue
				}
				if .Computed in p.flags {
					if k_expr, ok := ast.property_key_as_expr(p.key); ok {
						_visit_expr(l, k_expr, false)
					}
				}
				_visit_function(l, p.value)
			case ^ast.Spread_Element:
				if p != nil {
					_check_reduce_accumulating_spread(l, p)
					_visit_expr(l, p.argument, false)
				}
			}
		}
	case ^ast.Function_Node:
		_visit_function(l, e)
	case ^ast.Arrow_Function_Expr:
		_visit_arrow(l, e)
	case ^ast.Class_Node:
		_visit_class(l, e)
	case ^ast.Template_Literal:
		if e == nil {
			return
		}
		if len(e.expressions) == 0 {
			if s, ok := _static_string_expr(expr); ok {
				_ = _check_string_provider_secret(l, s, e.span)
			}
		} else {
			for &q in e.quasis {
				if len(q.raw) >= 12 {
					_ = _check_string_provider_secret(l, q.raw, q.span)
				}
			}
		}
		for sub in e.expressions {
			_visit_expr(l, sub, false)
		}
	case ^ast.Tagged_Template_Expr:
		if e == nil {
			return
		}
		_visit_expr(l, e.tag, false)
		if e.type_arguments != nil {
			_visit_ts_type_args(l, e.type_arguments)
		}
		if e.quasi != nil {
			_visit_expr(l, e.quasi, false)
		}
	case ^ast.Computed_Member_Expr:
		if e == nil {
			return
		}
		_visit_expr(l, e.object, false)
		_visit_expr(l, e.expression, false)
	case ^ast.Static_Member_Expr:
		if e == nil {
			return
		}
		_visit_expr(l, e.object, false)
	case ^ast.Private_Field_Expr:
		if e == nil {
			return
		}
		_visit_expr(l, e.object, false)
	case ^ast.Call_Expr:
		if e == nil {
			return
		}
		_check_security_call(l, e)
		_check_invalid_remove_event_listener(l, e)
		_check_no_console(l, e)
		_check_svelte_document_query(l, e)
		_check_astro_glob(l, e)
		_check_astro_entry_render(l, e)
		_check_prefer_node_protocol_require(l, e)
		if l.in_async_fn {
			_check_sync_fs_in_async(l, e)
		}
		if l.loop_depth > 0 {
			_check_regex_in_loop(l, e.callee, e.arguments, e.span)
		}
		_check_static_regexp_ctor_rules(l, e.callee, e.arguments, e.span)
		track_astro_render := l.opts.is_astro_frontmatter && (.Astro_No_Deprecated_Entry_Render in l.enabled)
		if track_astro_render {
			prev_await_call := l.astro_await_render_call
			if chained := _promise_chain_target_call(e.callee); chained != nil {
				l.astro_await_render_call = chained
			}
			_visit_expr(l, e.callee, false)
			l.astro_await_render_call = prev_await_call
		} else {
			_visit_expr(l, e.callee, false)
		}
		if e.type_arguments != nil {
			_visit_ts_type_args(l, e.type_arguments)
		}
		is_promise_comb := track_astro_render && _is_promise_combinator_callee(e.callee)
		if is_promise_comb {
			l.astro_promise_depth += 1
		}
		// Track `.reduce((acc, item) => ...)` accumulator name for `perf/no-accumulating-spread`.
		acc_name, is_reduce := _detect_reduce_acc_name(e)
		if is_reduce && (.Perf_No_Accumulating_Spread in l.enabled) && l.reduce_len < len(l.reduce_stack) {
			#no_bounds_check l.reduce_stack[l.reduce_len] = _Reduce_Frame{acc_name = acc_name, fn_depth = l.fn_depth}
			l.reduce_len += 1
			if arg0, ok0 := ast.argument_as_expr(e.arguments[0]); ok0 {
				_visit_expr(l, arg0, false)
			}
			l.reduce_len -= 1
			for arg in e.arguments[1:] {
				_visit_argument(l, arg)
			}
		} else {
			for arg in e.arguments {
				_visit_argument(l, arg)
			}
		}
		if is_promise_comb {
			l.astro_promise_depth -= 1
		}
	case ^ast.New_Expr:
		if e == nil {
			return
		}
		_check_async_promise_executor(l, e)
		_check_no_eval_new(l, e)
		if l.loop_depth > 0 {
			_check_regex_in_loop(l, e.callee, e.arguments, e.span)
		}
		_check_static_regexp_ctor_rules(l, e.callee, e.arguments, e.span)
		_visit_expr(l, e.callee, false)
		if e.type_arguments != nil {
			_visit_ts_type_args(l, e.type_arguments)
		}
		for arg in e.arguments {
			_visit_argument(l, arg)
		}
	case ^ast.Update_Expr:
		if e != nil {
			_visit_simple_assign_target(l, e.argument)
		}
	case ^ast.Unary_Expr:
		if e == nil {
			return
		}
		_check_no_delete(l, e, is_stmt_expr)
		// FP GUARD (`no-undef`): `typeof undeclared` (even `typeof (undeclared)`) is safe in JS.
		_visit_expr(l, e.argument, e.op == .Typeof)
	case ^ast.Binary_Expr:
		if e == nil {
			return
		}
		_check_binary_correctness(l, e)
		_check_eqeqeq(l, e)
		_visit_expr(l, e.left, false)
		_visit_expr(l, e.right, false)
	case ^ast.Private_In_Expr:
		if e != nil {
			_visit_expr(l, e.right, false)
		}
	case ^ast.Logical_Expr:
		if e == nil {
			return
		}
		_visit_expr(l, e.left, false)
		_visit_expr(l, e.right, false)
	case ^ast.Conditional_Expr:
		if e == nil {
			return
		}
		_check_constant_condition(l, e.test, false, nil)
		_check_cond_assign(l, e.test, true)
		_visit_expr(l, e.test, false)
		_visit_expr(l, e.consequent, false)
		_visit_expr(l, e.alternate, false)
	case ^ast.Assignment_Expr:
		if e == nil {
			return
		}
		_check_no_self_assign(l, e)
		_check_security_assignment(l, e)
		if l.loop_depth > 0 {
			_check_loop_accumulating_spread(l, e)
		}
		_visit_assign_target(l, e.left)
		_visit_expr(l, e.right, false)
	case ^ast.Sequence_Expr:
		if e != nil {
			for sub in e.expressions {
				_visit_expr(l, sub, false)
			}
		}
	case ^ast.Await_Expr:
		if e != nil {
			_check_await_in_loop(l, e)
			if l.opts.is_astro_frontmatter && (.Astro_No_Deprecated_Entry_Render in l.enabled) {
				prev_await_call := l.astro_await_render_call
				l.astro_await_render_call = _unwrap_direct_call_expr(e.argument)
				_visit_expr(l, e.argument, false)
				l.astro_await_render_call = prev_await_call
			} else {
				_visit_expr(l, e.argument, false)
			}
		}
	case ^ast.Chain_Expr:
		if e != nil {
			switch ce in e.expression {
			case ^ast.Call_Expr:
				_visit_expr(l, ce, false)
			case ^ast.Ts_Non_Null_Expr:
				_visit_expr(l, ce, false)
			case ^ast.Computed_Member_Expr:
				_visit_expr(l, ce, false)
			case ^ast.Static_Member_Expr:
				_visit_expr(l, ce, false)
			case ^ast.Private_Field_Expr:
				_visit_expr(l, ce, false)
			}
		}
	case ^ast.Paren_Expr:
		if e != nil {
			// Preserve is_typeof_operand through parentheses: `typeof (x)`.
			_visit_expr(l, e.expression, is_typeof_operand)
		}
	case ^ast.Yield_Expr:
		if e != nil && e.argument != nil {
			_visit_expr(l, e.argument, false)
		}
	case ^ast.Import_Expr:
		if e != nil {
			_check_prefer_node_protocol_expr(l, e.source)
			_visit_expr(l, e.source, false)
			if e.options != nil {
				_visit_expr(l, e.options, false)
			}
		}
	case ^ast.V8_Intrinsic_Expr:
		if e != nil {
			for arg in e.arguments {
				_visit_argument(l, arg)
			}
		}
	case ^ast.Ts_As_Expr:
		if e != nil {
			_visit_expr(l, e.expression, false)
			_visit_ts_type(l, e.type_annotation)
		}
	case ^ast.Ts_Satisfies_Expr:
		if e != nil {
			_visit_expr(l, e.expression, false)
			_visit_ts_type(l, e.type_annotation)
		}
	case ^ast.Ts_Type_Assertion:
		if e != nil {
			_visit_ts_type(l, e.type_annotation)
			_visit_expr(l, e.expression, false)
		}
	case ^ast.Ts_Non_Null_Expr:
		if e != nil {
			_check_no_non_null_assertion(l, e)
			_visit_expr(l, e.expression, false)
		}
	case ^ast.Ts_Instantiation_Expr:
		if e != nil {
			_visit_expr(l, e.expression, false)
			_visit_ts_type_args(l, e.type_arguments)
		}
	case ^ast.Jsx_Element:
		_visit_jsx_element(l, e)
	case ^ast.Jsx_Fragment:
		if e != nil {
			for &ch in e.children {
				_visit_jsx_child(l, &ch)
			}
		}
	}
}

// Check static `new RegExp("...", "...")` / `RegExp("...")` for empty char class & ReDoS.
@(private = "file")
_check_static_regexp_ctor_rules :: proc(l: ^_Linter, callee: ast.Expr, args: []ast.Argument, span: sp.Span) {
	if !((.No_Empty_Character_Class in l.enabled) || (.Security_No_Redos in l.enabled)) {
		return
	}
	if len(args) == 0 || !_is_regexp_callee(callee) {
		return
	}
	arg0, ok0 := ast.argument_as_expr(args[0])
	if !ok0 {
		return
	}
	pat, is_str := _static_string_expr(arg0)
	if !is_str {
		return
	}
	rx_flags: regex.Flags
	if len(args) >= 2 {
		if arg1, ok1 := ast.argument_as_expr(args[1]); ok1 {
			if f_str, is_f := _static_string_expr(arg1); is_f {
				for i in 0 ..< len(f_str) {
					switch f_str[i] {
					case 'g':
						rx_flags += {.Global}
					case 'i':
						rx_flags += {.Ignore_Case}
					case 'm':
						rx_flags += {.Multiline}
					case 's':
						rx_flags += {.Dot_All}
					case 'u':
						rx_flags += {.Unicode}
					case 'y':
						rx_flags += {.Sticky}
					case 'd':
						rx_flags += {.Has_Indices}
					case 'v':
						rx_flags += {.Unicode_Sets}
					}
				}
			}
		}
	}
	_check_empty_char_class(l, pat, span)
	_check_no_redos(l, pat, rx_flags, span)
}

@(private = "file")
_visit_argument :: proc(l: ^_Linter, arg: ast.Argument) {
	if sp_el, ok := arg.(^ast.Spread_Element); ok && sp_el != nil {
		_visit_expr(l, sp_el.argument, false)
	} else if ex, is_ex := ast.argument_as_expr(arg); is_ex {
		_visit_expr(l, ex, false)
	}
}

@(private = "file")
_visit_simple_assign_target :: proc(l: ^_Linter, target: ast.Simple_Assign_Target) {
	switch t in target {
	case ^ast.Invalid_Expr:
		return
	case ^ast.Ident_Ref:
		_check_no_undef(l, t, false)
	case ^ast.Computed_Member_Expr:
		if t != nil {
			_visit_expr(l, t.object, false)
			_visit_expr(l, t.expression, false)
		}
	case ^ast.Static_Member_Expr:
		if t != nil {
			_visit_expr(l, t.object, false)
		}
	case ^ast.Private_Field_Expr:
		if t != nil {
			_visit_expr(l, t.object, false)
		}
	case ^ast.Ts_As_Expr:
		if t != nil {
			_visit_expr(l, t.expression, false)
			_visit_ts_type(l, t.type_annotation)
		}
	case ^ast.Ts_Satisfies_Expr:
		if t != nil {
			_visit_expr(l, t.expression, false)
			_visit_ts_type(l, t.type_annotation)
		}
	case ^ast.Ts_Non_Null_Expr:
		if t != nil {
			_check_no_non_null_assertion(l, t)
			_visit_expr(l, t.expression, false)
		}
	case ^ast.Ts_Type_Assertion:
		if t != nil {
			_visit_ts_type(l, t.type_annotation)
			_visit_expr(l, t.expression, false)
		}
	}
}

// =============================================================================
// JSX Visitor
// =============================================================================

@(private = "file")
_visit_jsx_element :: proc(l: ^_Linter, el: ^ast.Jsx_Element) {
	if el == nil || l.stopped {
		return
	}
	_check_jsx_security(l, &el.opening_element)
	_visit_jsx_element_name(l, el.opening_element.name)
	if el.opening_element.type_arguments != nil {
		_visit_ts_type_args(l, el.opening_element.type_arguments)
	}
	for &attr in el.opening_element.attributes {
		switch attr.kind {
		case .Boolean, .String:
		case .Expr:
			if attr.value.expr != nil {
				_visit_expr(l, attr.value.expr, false)
			}
		case .Element:
			_visit_jsx_element(l, attr.value.element)
		case .Fragment:
			if attr.value.fragment != nil {
				for &ch in attr.value.fragment.children {
					_visit_jsx_child(l, &ch)
				}
			}
		case .Spread:
			if attr.value.spread != nil {
				_visit_expr(l, attr.value.spread.argument, false)
			}
		}
	}
	for &ch in el.children {
		_visit_jsx_child(l, &ch)
	}
}

@(private = "file")
_visit_jsx_element_name :: proc(l: ^_Linter, name: ast.Jsx_Element_Name) {
	switch n in name {
	case ast.Jsx_Identifier, ^ast.Jsx_Namespaced_Name, ^ast.This_Expr:
		return
	case ^ast.Ident_Ref:
		_check_no_undef(l, n, false)
	case ^ast.Jsx_Member_Expression:
		cur := n
		for cur != nil {
			switch obj in cur.object {
			case ^ast.Ident_Ref:
				_check_no_undef(l, obj, false)
				return
			case ^ast.Jsx_Member_Expression:
				cur = obj
			case ^ast.This_Expr:
				return
			}
		}
	}
}

@(private = "file")
_visit_jsx_child :: proc(l: ^_Linter, ch: ^ast.Jsx_Child) {
	switch ch.kind {
	case .Text:
		return
	case .Element:
		_visit_jsx_element(l, ch.payload.element)
	case .Fragment:
		if ch.payload.fragment != nil {
			for &c in ch.payload.fragment.children {
				_visit_jsx_child(l, &c)
			}
		}
	case .Expression_Container:
		if ch.payload.expr != nil {
			_visit_expr(l, ch.payload.expr, false)
		}
	case .Spread_Child:
		if ch.payload.spread != nil {
			_visit_expr(l, ch.payload.spread.expression, false)
		}
	}
}

// =============================================================================
// TypeScript Type Visitor (checks `no-explicit-any` + exempts signature params)
// =============================================================================

@(private = "file")
_visit_ts_type_params :: proc(l: ^_Linter, tp: ^ast.Ts_Type_Parameter_Declaration) {
	if tp == nil {
		return
	}
	for &p in tp.params {
		if p.constraint != nil {
			_visit_ts_type(l, p.constraint)
		}
		if p.default_type != nil {
			_visit_ts_type(l, p.default_type)
		}
	}
}

@(private = "file")
_visit_ts_type_args :: proc(l: ^_Linter, ta: ^ast.Ts_Type_Parameter_Instantiation) {
	if ta == nil {
		return
	}
	for t in ta.params {
		_visit_ts_type(l, t)
	}
}

@(private = "file")
_visit_ts_signature :: proc(l: ^_Linter, sig: ast.Ts_Signature) {
	switch s in sig {
	case ^ast.Ts_Property_Signature:
		if s != nil && s.type_annotation != nil {
			_visit_ts_type(l, s.type_annotation)
		}
	case ^ast.Ts_Index_Signature:
		if s != nil {
			for p in s.parameters {
				if p != nil && p.type_annotation != nil {
					_visit_ts_type(l, p.type_annotation)
				}
			}
			if s.type_annotation != nil {
				_visit_ts_type(l, s.type_annotation)
			}
		}
	case ^ast.Ts_Call_Signature_Declaration:
		if s != nil {
			_mark_type_params_exempt(l, s.type_parameters)
			_mark_params_exempt(l, s.params)
			_visit_ts_type_params(l, s.type_parameters)
			if s.this_param != nil && s.this_param.type_annotation != nil {
				_visit_ts_type(l, s.this_param.type_annotation)
			}
			_visit_formal_params(l, s.params, true)
			if s.return_type != nil {
				_visit_ts_type(l, s.return_type)
			}
		}
	case ^ast.Ts_Method_Signature:
		if s != nil {
			_mark_type_params_exempt(l, s.type_parameters)
			_mark_params_exempt(l, s.params)
			_visit_ts_type_params(l, s.type_parameters)
			if s.this_param != nil && s.this_param.type_annotation != nil {
				_visit_ts_type(l, s.this_param.type_annotation)
			}
			_visit_formal_params(l, s.params, true)
			if s.return_type != nil {
				_visit_ts_type(l, s.return_type)
			}
		}
	case ^ast.Ts_Construct_Signature_Declaration:
		if s != nil {
			_mark_type_params_exempt(l, s.type_parameters)
			_mark_params_exempt(l, s.params)
			_visit_ts_type_params(l, s.type_parameters)
			_visit_formal_params(l, s.params, true)
			if s.return_type != nil {
				_visit_ts_type(l, s.return_type)
			}
		}
	}
}

@(private = "file")
_visit_ts_type :: proc(l: ^_Linter, t: ast.Ts_Type) {
	if l.stopped || t == nil {
		return
	}
	// Fast-skip when neither `no-explicit-any` nor `no-unused-vars` (which needs signature param exemptions) is active.
	if !((.No_Explicit_Any in l.enabled) || (.No_Unused_Vars in l.enabled)) {
		return
	}

	l.type_ctx_depth += 1
	defer l.type_ctx_depth -= 1

	switch ty in t {
	case ^ast.Invalid_Ts_Type,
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
	     ^ast.Ts_Literal_Type,
	     ^ast.Jsdoc_Unknown_Type:
		return
	case ^ast.Ts_Any_Keyword:
		_check_no_explicit_any(l, ty)
	case ^ast.Ts_Array_Type:
		if ty != nil {
			_visit_ts_type(l, ty.element_type)
		}
	case ^ast.Ts_Conditional_Type:
		if ty != nil {
			_visit_ts_type(l, ty.check_type)
			_visit_ts_type(l, ty.extends_type)
			_visit_ts_type(l, ty.true_type)
			_visit_ts_type(l, ty.false_type)
		}
	case ^ast.Ts_Constructor_Type:
		if ty != nil {
			_mark_type_params_exempt(l, ty.type_parameters)
			_mark_params_exempt(l, ty.params)
			_visit_ts_type_params(l, ty.type_parameters)
			_visit_formal_params(l, ty.params, true)
			_visit_ts_type(l, ty.return_type)
		}
	case ^ast.Ts_Function_Type:
		if ty != nil {
			_mark_type_params_exempt(l, ty.type_parameters)
			_mark_params_exempt(l, ty.params)
			_visit_ts_type_params(l, ty.type_parameters)
			if ty.this_param != nil && ty.this_param.type_annotation != nil {
				_visit_ts_type(l, ty.this_param.type_annotation)
			}
			_visit_formal_params(l, ty.params, true)
			_visit_ts_type(l, ty.return_type)
		}
	case ^ast.Ts_Import_Type:
		if ty != nil && ty.type_arguments != nil {
			_visit_ts_type_args(l, ty.type_arguments)
		}
	case ^ast.Ts_Indexed_Access_Type:
		if ty != nil {
			_visit_ts_type(l, ty.object_type)
			_visit_ts_type(l, ty.index_type)
		}
	case ^ast.Ts_Infer_Type:
		if ty != nil && ty.type_parameter != nil {
			if ty.type_parameter.name != nil {
				_mark_symbol_exempt(l, ty.type_parameter.name.symbol_id)
			}
			if ty.type_parameter.constraint != nil {
				_visit_ts_type(l, ty.type_parameter.constraint)
			}
		}
	case ^ast.Ts_Intersection_Type:
		if ty != nil {
			for member in ty.types {
				_visit_ts_type(l, member)
			}
		}
	case ^ast.Ts_Mapped_Type:
		if ty != nil {
			if ty.type_parameter != nil {
				if ty.type_parameter.name != nil {
					_mark_symbol_exempt(l, ty.type_parameter.name.symbol_id)
				}
				if ty.type_parameter.constraint != nil {
					_visit_ts_type(l, ty.type_parameter.constraint)
				}
				if ty.type_parameter.default_type != nil {
					_visit_ts_type(l, ty.type_parameter.default_type)
				}
			}
			if ty.name_type != nil {
				_visit_ts_type(l, ty.name_type)
			}
			if ty.type_annotation != nil {
				_visit_ts_type(l, ty.type_annotation)
			}
		}
	case ^ast.Ts_Named_Tuple_Member:
		if ty != nil {
			_visit_ts_tuple_elem(l, ty.element_type)
		}
	case ^ast.Ts_Parenthesized_Type:
		if ty != nil {
			_visit_ts_type(l, ty.type_annotation)
		}
	case ^ast.Ts_Template_Literal_Type:
		if ty != nil {
			for sub in ty.types {
				_visit_ts_type(l, sub)
			}
		}
	case ^ast.Ts_Tuple_Type:
		if ty != nil {
			for elem in ty.element_types {
				_visit_ts_tuple_elem(l, elem)
			}
		}
	case ^ast.Ts_Type_Literal:
		if ty != nil {
			for sig in ty.members {
				_visit_ts_signature(l, sig)
			}
		}
	case ^ast.Ts_Type_Operator:
		if ty != nil {
			_visit_ts_type(l, ty.type_annotation)
		}
	case ^ast.Ts_Type_Predicate:
		if ty != nil && ty.type_annotation != nil {
			_visit_ts_type(l, ty.type_annotation)
		}
	case ^ast.Ts_Type_Query:
		if ty != nil && ty.type_arguments != nil {
			_visit_ts_type_args(l, ty.type_arguments)
		}
	case ^ast.Ts_Type_Reference:
		if ty != nil && ty.type_arguments != nil {
			_visit_ts_type_args(l, ty.type_arguments)
		}
	case ^ast.Ts_Union_Type:
		if ty != nil {
			for member in ty.types {
				_visit_ts_type(l, member)
			}
		}
	case ^ast.Jsdoc_Nullable_Type:
		if ty != nil {
			_visit_ts_type(l, ty.type_annotation)
		}
	case ^ast.Jsdoc_Non_Nullable_Type:
		if ty != nil {
			_visit_ts_type(l, ty.type_annotation)
		}
	}
}

@(private = "file")
_visit_ts_tuple_elem :: proc(l: ^_Linter, elem: ast.Ts_Tuple_Elem) {
	if opt, ok := elem.(^ast.Ts_Optional_Type); ok && opt != nil {
		_visit_ts_type(l, opt.type_annotation)
	} else if rest, ok2 := elem.(^ast.Ts_Rest_Type); ok2 && rest != nil {
		_visit_ts_type(l, rest.type_annotation)
	} else if inner, ok3 := ast.ts_tuple_elem_as_type(elem); ok3 {
		_visit_ts_type(l, inner)
	}
}
