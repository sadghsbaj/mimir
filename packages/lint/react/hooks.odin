#+vet explicit-allocators
package lint_react

import "mimir:ast"
import "mimir:str"
import "mimir:syntax"

// =============================================================================
// Single-Pass AST Traversal & Hooks / Component Rules:
// - X14801 react/rules-of-hooks
// - X14804 react/no-nested-component-definitions
// - X14807 react/no-set-state-in-render
// - X14809 react/no-set-state-in-effect
// - X14810 react/no-refs-during-render
// - X14813 react/no-unstable-default-props
// =============================================================================

@(private = "package")
_visit_stmts :: proc(l: ^_React_Linter, stmts: []ast.Stmt, track_early_exit: bool) {
	if l.stopped {
		return
	}
	frame := _cur_fn(l)
	for stmt in stmts {
		if l.stopped {
			return
		}
		_visit_stmt(l, stmt)
		if track_early_exit && frame != nil && frame.is_render_sync && !frame.seen_early_exit {
			_, is_block := stmt.(^ast.Block_Stmt)
			block_already_tracked := is_block &&
				frame.branch_depth == 0 &&
				frame.loop_depth == 0 &&
				frame.try_catch_depth == 0 &&
				frame.finally_depth == 0
			if !block_already_tracked && _stmt_may_exit_fn(stmt) {
				frame.seen_early_exit = true
			}
		}
	}
}

@(private = "package")
_visit_stmt :: proc(l: ^_React_Linter, stmt: ast.Stmt) {
	if l.stopped || stmt == nil || l.walk_depth >= MAX_REACT_WALK_DEPTH {
		return
	}
	l.walk_depth += 1
	defer l.walk_depth -= 1

	frame := _cur_fn(l)
	switch s in stmt {
	case ^ast.Invalid_Stmt, ^ast.Empty_Stmt, ^ast.Debugger_Stmt, ^ast.Continue_Stmt, ^ast.Break_Stmt:
	case ^ast.Import_Declaration, ^ast.Export_Named_Declaration, ^ast.Export_From_Declaration,
	     ^ast.Export_All_Declaration, ^ast.Ts_Type_Alias_Declaration, ^ast.Ts_Interface_Declaration,
	     ^ast.Ts_Namespace_Export_Declaration, ^ast.Ts_Import_Equals_Declaration:

	case ^ast.Block_Stmt:
		if s != nil {
			track := frame != nil &&
				frame.is_render_sync &&
				frame.branch_depth == 0 &&
				frame.loop_depth == 0 &&
				frame.try_catch_depth == 0 &&
				frame.finally_depth == 0
			_visit_stmts(l, s.body, track)
		}

	case ^ast.Expr_Stmt:
		if s != nil {
			// X14810 lazy-init exemption: ONLY standalone statement `ref.current ??= create();`
			// (never `return (ref.current ??= ...)` or `const v = (ref.current ??= ...)`).
			if (.Hooks in l.mode) && (.No_Refs_During_Render in l.enabled) && frame != nil && frame.is_render_sync {
				if assign, is_assign := _unwrap_expr(s.expression).(^ast.Assignment_Expr); is_assign && assign != nil && assign.op == .Logical_Nullish {
					bindings_frame := frame if frame.is_hook_host else _active_comp_frame(l)
					if _is_assign_target_ref_current(l, bindings_frame, assign.left) {
						frame.branch_depth += 1
						_visit_expr(l, assign.right)
						frame.branch_depth -= 1
						return
					}
				}
			}
			_visit_expr(l, s.expression)
		}

	case ^ast.Return_Stmt:
		if s != nil {
			_visit_expr(l, s.argument)
		}

	case ^ast.Throw_Stmt:
		if s != nil {
			_visit_expr(l, s.argument)
		}

	case ^ast.Labeled_Stmt:
		if s != nil {
			_visit_stmt(l, s.body)
		}

	case ^ast.With_Stmt:
		if s != nil {
			_visit_expr(l, s.object)
			_visit_stmt(l, s.body)
		}

	case ^ast.If_Stmt:
		if s == nil {
			return
		}
		// X14810 lazy-init exemption: `if (ref.current === null) { ref.current = ... }` / `if (!ref.current) { ref.current = ... }`.
		if (.Hooks in l.mode) && (.No_Refs_During_Render in l.enabled) && frame != nil && frame.is_render_sync {
			bindings_frame := frame if frame.is_hook_host else _active_comp_frame(l)
			if lazy_sym, lazy_name, is_lazy := _match_lazy_ref_init(l, bindings_frame, s); is_lazy {
				_visit_lazy_ref_if_stmt(l, frame, s, lazy_sym, lazy_name)
				return
			}
		}
		_visit_expr(l, s.test)
		if frame != nil {
			frame.branch_depth += 1
		}
		_visit_stmt(l, s.consequent)
		_visit_stmt(l, s.alternate)
		if frame != nil {
			frame.branch_depth -= 1
		}

	case ^ast.Switch_Stmt:
		if s == nil {
			return
		}
		_visit_expr(l, s.discriminant)
		if frame != nil {
			frame.branch_depth += 1
		}
		for sc in s.cases {
			if sc == nil {
				continue
			}
			_visit_expr(l, sc.test)
			_visit_stmts(l, sc.consequent, false)
		}
		if frame != nil {
			frame.branch_depth -= 1
		}

	case ^ast.While_Stmt:
		if s == nil {
			return
		}
		if frame != nil {
			frame.loop_depth += 1
		}
		_visit_expr(l, s.test)
		_visit_stmt(l, s.body)
		if frame != nil {
			frame.loop_depth -= 1
		}

	case ^ast.Do_While_Stmt:
		if s == nil {
			return
		}
		if frame != nil {
			frame.loop_depth += 1
		}
		_visit_stmt(l, s.body)
		_visit_expr(l, s.test)
		if frame != nil {
			frame.loop_depth -= 1
		}

	case ^ast.For_Stmt:
		if s == nil {
			return
		}
		if s.init != nil {
			switch init in s.init {
			case ^ast.Variable_Declaration:
				_visit_var_decl(l, init)
			case ast.Expr:
				_visit_expr(l, init)
			}
		}
		if frame != nil {
			frame.loop_depth += 1
		}
		_visit_expr(l, s.test)
		_visit_expr(l, s.update)
		_visit_stmt(l, s.body)
		if frame != nil {
			frame.loop_depth -= 1
		}

	case ^ast.For_In_Stmt:
		if s == nil {
			return
		}
		if s.left != nil {
			switch left in s.left {
			case ^ast.Variable_Declaration:
				_visit_var_decl(l, left)
			case ast.Assign_Target:
				_visit_assign_target(l, left)
			}
		}
		_visit_expr(l, s.right)
		if frame != nil {
			frame.loop_depth += 1
		}
		_visit_stmt(l, s.body)
		if frame != nil {
			frame.loop_depth -= 1
		}

	case ^ast.For_Of_Stmt:
		if s == nil {
			return
		}
		if s.left != nil {
			switch left in s.left {
			case ^ast.Variable_Declaration:
				_visit_var_decl(l, left)
			case ast.Assign_Target:
				_visit_assign_target(l, left)
			}
		}
		_visit_expr(l, s.right)
		if frame != nil {
			frame.loop_depth += 1
		}
		_visit_stmt(l, s.body)
		if frame != nil {
			frame.loop_depth -= 1
		}

	case ^ast.Try_Stmt:
		if s == nil {
			return
		}
		if frame != nil {
			frame.try_catch_depth += 1
		}
		if s.block != nil {
			_visit_stmts(l, s.block.body, false)
		}
		if s.handler != nil && s.handler.body != nil {
			if frame != nil {
				frame.branch_depth += 1
			}
			if s.handler.param != nil {
				_visit_binding_pattern(l, s.handler.param.pattern)
			}
			_visit_stmts(l, s.handler.body.body, false)
			if frame != nil {
				frame.branch_depth -= 1
			}
		}
		if frame != nil {
			frame.try_catch_depth -= 1
		}
		if s.finalizer != nil {
			if frame != nil {
				frame.finally_depth += 1
			}
			_visit_stmts(l, s.finalizer.body, false)
			if frame != nil {
				frame.finally_depth -= 1
			}
		}

	case ^ast.Variable_Declaration:
		_visit_var_decl(l, s)

	case ^ast.Function_Node:
		if s == nil || s.body == nil || (.Declare in s.flags) {
			return
		}
		name := s.name.name if s.name != nil else ""
		kind := _classify_named_fn(l, name, s.body.statements, nil)
		// X14804: nested PascalCase component definition inside enclosing component/hook.
		if (.No_Nested_Component_Definitions in l.enabled) && l.enclosing_comp_or_hook > 0 && kind == .Component && _is_component_name(name) {
			_emit_diag(
				l,
				.React_No_Nested_Component_Definitions,
				s.name.span if s.name != nil else s.span,
				expected = "top-level component definition",
				found    = name,
				hint     = "move component definition outside the enclosing component or hook to avoid remounting on every render",
			)
		}
		_visit_function_node(l, s, kind)

	case ^ast.Class_Node:
		_visit_class_node(l, s, s.name.name if (s != nil && s.name != nil) else "")

	case ^ast.Export_Declaration:
		if s == nil || s.export_kind == .Type {
			return
		}
		#partial switch d in s.declaration {
		case ^ast.Variable_Declaration:
			_visit_var_decl(l, d)
		case ^ast.Function_Node:
			_visit_stmt(l, d)
		case ^ast.Class_Node:
			_visit_stmt(l, d)
		case ^ast.Ts_Enum_Declaration:
			_visit_stmt(l, d)
		case ^ast.Ts_Module_Declaration:
			_visit_stmt(l, d)
		}

	case ^ast.Export_Default_Declaration:
		if s == nil {
			return
		}
		switch d in s.declaration {
		case ^ast.Function_Node:
			if d != nil && d.body != nil && (.Declare not_in d.flags) {
				name := d.name.name if d.name != nil else ""
				kind := _classify_named_fn(l, name, d.body.statements, nil)
				if kind == .Other && len(name) == 0 && _fn_body_is_component(l, d.body.statements, nil) {
					kind = .Component
				}
				_visit_function_node(l, d, kind)
			}
		case ^ast.Class_Node:
			_visit_class_node(l, d, d.name.name if (d != nil && d.name != nil) else "")
		case ^ast.Ts_Interface_Declaration:
		case ast.Expr:
			unwrapped := _unwrap_expr(d)
			if arrow, ok := unwrapped.(^ast.Arrow_Function_Expr); ok && arrow != nil {
				kind := _Fn_Context_Kind.Other
				if _arrow_body_is_component(l, arrow) {
					kind = .Component
				}
				_visit_arrow_expr(l, arrow, kind)
			} else {
				_visit_expr(l, d)
			}
		}

	case ^ast.Ts_Enum_Declaration:
		if s != nil && s.body != nil {
			for m in s.body.members {
				if m != nil && m.initializer != nil {
					_visit_expr(l, m.initializer)
				}
			}
		}

	case ^ast.Ts_Module_Declaration:
		if s != nil && !s.declare {
			if blk, ok := s.body.(^ast.Ts_Module_Block); ok && blk != nil {
				_visit_stmts(l, blk.body, false)
			}
		}

	case ^ast.Ts_Export_Assignment:
		if s != nil {
			_visit_expr(l, s.expression)
		}
	}
}

@(private = "file")
_visit_var_decl :: proc(l: ^_React_Linter, decl: ^ast.Variable_Declaration) {
	if decl == nil || decl.declare {
		return
	}
	frame := _cur_fn(l)

	for &vd in decl.declarations {
		// X14813: Check `const { items = [] } = props` inside PascalCase components.
		if (.No_Unstable_Default_Props in l.enabled) && frame != nil && frame.kind == .Component {
			if obj_pat, is_obj := vd.binding.(^ast.Object_Pattern); is_obj && obj_pat != nil && vd.init != nil {
				if ref, is_ref := _unwrap_expr(vd.init).(^ast.Ident_Ref); is_ref && ref != nil {
					if _matches_props_param(l, frame, ref) {
						_check_object_pattern_unstable_defaults(l, obj_pat)
					}
				}
			}
		}

		_visit_binding_pattern(l, vd.binding)
		if vd.init == nil {
			continue
		}

		// Determine if this variable declarator defines a named component or custom hook.
		var_name := ""
		var_span := vd.span
		if id, ok := vd.binding.(^ast.Binding_Ident); ok && id != nil {
			var_name = id.name
			var_span = id.span
		}

		unwrapped := _unwrap_expr(vd.init)
		#partial switch init in unwrapped {
		case ^ast.Arrow_Function_Expr:
			if init == nil {
				continue
			}
			kind := _classify_named_arrow(l, var_name, init)
			if (.No_Nested_Component_Definitions in l.enabled) && l.enclosing_comp_or_hook > 0 && kind == .Component && _is_component_name(var_name) {
				_emit_diag(
					l,
					.React_No_Nested_Component_Definitions,
					var_span,
					expected = "top-level component definition",
					found    = var_name,
					hint     = "move component definition outside the enclosing component or hook to avoid remounting on every render",
				)
			}
			_visit_arrow_expr(l, init, kind)

		case ^ast.Function_Node:
			if init == nil {
				continue
			}
			eff_name := ""
			diag_span := var_span
			if _is_component_name(var_name) || _is_hook_name(var_name) {
				eff_name = var_name
			} else if init.name != nil && (_is_component_name(init.name.name) || _is_hook_name(init.name.name)) {
				eff_name = init.name.name
				diag_span = init.name.span
			} else if len(var_name) > 0 {
				eff_name = var_name
			} else if init.name != nil {
				eff_name = init.name.name
				diag_span = init.name.span
			}
			kind := _classify_named_fn(l, eff_name, init.body.statements if init.body != nil else nil, nil)
			if (.No_Nested_Component_Definitions in l.enabled) && l.enclosing_comp_or_hook > 0 && kind == .Component && _is_component_name(eff_name) {
				_emit_diag(
					l,
					.React_No_Nested_Component_Definitions,
					diag_span,
					expected = "top-level component definition",
					found    = eff_name,
					hint     = "move component definition outside the enclosing component or hook to avoid remounting on every render",
				)
			}
			_visit_function_node(l, init, kind)

		case ^ast.Class_Node:
			_visit_class_node(l, init, var_name)

		case:
			_visit_expr(l, vd.init)
		}
	}
}

@(private = "file")
_visit_class_node :: proc(l: ^_React_Linter, cls: ^ast.Class_Node, assigned_name: string) {
	if cls == nil || (.Declare in cls.flags) {
		return
	}
	cls_name := cls.name.name if cls.name != nil else assigned_name
	is_react_cls := _is_react_class_component(l, cls)

	// X14804: nested React class component definition inside component/hook.
	if (.No_Nested_Component_Definitions in l.enabled) && l.enclosing_comp_or_hook > 0 && is_react_cls {
		_emit_diag(
			l,
			.React_No_Nested_Component_Definitions,
			cls.name.span if cls.name != nil else cls.span,
			expected = "top-level component definition",
			found    = cls_name if len(cls_name) > 0 else "class component",
			hint     = "move component definition outside the enclosing component or hook to avoid remounting on every render",
		)
	}

	if cls.super_class != nil {
		_visit_expr(l, cls.super_class)
	}
	if cls.body == nil {
		return
	}
	for elem in cls.body.body {
		switch m in elem {
		case ^ast.Method_Definition:
			if m == nil {
				continue
			}
			if .Computed in m.flags && m.key != nil {
				if ke, ok := ast.property_key_as_expr(m.key); ok {
					_visit_expr(l, ke)
				}
			}
			if m.value == nil {
				continue
			}
			m_kind := _Fn_Context_Kind.Other
			if is_react_cls && !(.Static in m.flags) {
				if kn, ok := m.key.(^ast.Ident_Name); ok && kn != nil && kn.name == "render" {
					m_kind = .Class_Render
				}
			}
			_visit_function_node(l, m.value, m_kind)
		case ^ast.Property_Definition:
			if m != nil {
				if .Computed in m.flags && m.key != nil {
					if ke, ok := ast.property_key_as_expr(m.key); ok {
						_visit_expr(l, ke)
					}
				}
				if m.value != nil {
					_visit_expr(l, m.value)
				}
			}
		case ^ast.Accessor_Property:
			if m != nil {
				if .Computed in m.flags && m.key != nil {
					if ke, ok := ast.property_key_as_expr(m.key); ok {
						_visit_expr(l, ke)
					}
				}
				if m.value != nil {
					_visit_expr(l, m.value)
				}
			}
		case ^ast.Static_Block:
			if m != nil {
				if _push_fn_frame(l, _Fn_Frame{kind = .Other, scope_id = m.scope_id, self_sym = syntax.SYMBOL_ID_NONE, props_sym = syntax.SYMBOL_ID_NONE}) {
					_visit_stmts(l, m.body, false)
					_pop_fn_frame(l)
				}
			}
		case ^ast.Ts_Index_Signature:
		}
	}
}

@(private = "package")
_visit_function_node :: proc(l: ^_React_Linter, fn: ^ast.Function_Node, kind: _Fn_Context_Kind) {
	if fn == nil || fn.body == nil || (.Declare in fn.flags) {
		return
	}
	props_sym, props_name := _extract_props_ident(fn.params)
	self_sym := fn.name.symbol_id if (fn.name != nil && fn.kind == .Expression) else syntax.SYMBOL_ID_NONE

	// X14813: check parameter destructuring unstable defaults on PascalCase components ONLY.
	if (.No_Unstable_Default_Props in l.enabled) && kind == .Component {
		_check_params_unstable_defaults(l, fn.params)
	}

	if !_push_fn_frame(l, _Fn_Frame{
		kind       = kind,
		scope_id   = fn.scope_id,
		self_sym   = self_sym,
		props_sym  = props_sym,
		props_name = props_name,
	}) {
		return
	}
	defer _pop_fn_frame(l)

	if fn.params != nil {
		_visit_formal_parameters(l, fn.params)
	}

	// Prescan direct component/hook statements to register state setters, refs, dispatches, and effect events.
	if kind == .Component || kind == .Custom_Hook || kind == .Render_Hook {
		_prescan_hook_bindings_stmts(l, fn.body.statements)
	}

	_visit_stmts(l, fn.body.statements, true)
}

@(private = "package")
_visit_arrow_expr :: proc(l: ^_React_Linter, arrow: ^ast.Arrow_Function_Expr, kind: _Fn_Context_Kind) {
	if arrow == nil {
		return
	}
	props_sym, props_name := _extract_props_ident(arrow.params)

	// X14813: check parameter destructuring unstable defaults on PascalCase components ONLY.
	if (.No_Unstable_Default_Props in l.enabled) && kind == .Component {
		_check_params_unstable_defaults(l, arrow.params)
	}

	if !_push_fn_frame(l, _Fn_Frame{
		kind       = kind,
		scope_id   = arrow.scope_id,
		self_sym   = syntax.SYMBOL_ID_NONE,
		props_sym  = props_sym,
		props_name = props_name,
	}) {
		return
	}
	defer _pop_fn_frame(l)

	if arrow.params != nil {
		_visit_formal_parameters(l, arrow.params)
	}

	switch body in arrow.body {
	case ^ast.Function_Body:
		if body != nil {
			if kind == .Component || kind == .Custom_Hook || kind == .Render_Hook {
				_prescan_hook_bindings_stmts(l, body.statements)
			}
			_visit_stmts(l, body.statements, true)
		}
	case ast.Expr:
		_visit_expr(l, body)
	}
}

@(private = "file")
_visit_formal_parameters :: proc(l: ^_React_Linter, params: ^ast.Formal_Parameters) {
	if params == nil {
		return
	}
	for &item in params.items {
		_visit_binding_pattern(l, item.pattern)
		if item.initializer != nil {
			_visit_expr(l, item.initializer)
		}
	}
	if params.rest != nil && params.rest.rest != nil {
		_visit_binding_pattern(l, params.rest.rest.argument)
	}
}

@(private = "file")
_visit_binding_pattern :: proc(l: ^_React_Linter, pat: ast.Binding_Pattern) {
	if pat == nil || l.stopped || l.walk_depth >= MAX_REACT_WALK_DEPTH {
		return
	}
	l.walk_depth += 1
	defer l.walk_depth -= 1
	switch p in pat {
	case ^ast.Invalid_Binding, ^ast.Binding_Ident:
	case ^ast.Assignment_Pattern:
		if p != nil {
			_visit_binding_pattern(l, p.left)
			_visit_expr(l, p.right)
		}
	case ^ast.Object_Pattern:
		if p != nil {
			for &prop in p.properties {
				if prop.computed && prop.key != nil {
					if ke, ok := ast.property_key_as_expr(prop.key); ok {
						_visit_expr(l, ke)
					}
				}
				_visit_binding_pattern(l, prop.value)
			}
			if p.rest != nil {
				_visit_binding_pattern(l, p.rest.argument)
			}
		}
	case ^ast.Array_Pattern:
		if p != nil {
			for el in p.elements {
				if bp, ok := el.(ast.Binding_Pattern); ok {
					_visit_binding_pattern(l, bp)
				}
			}
			if p.rest != nil {
				_visit_binding_pattern(l, p.rest.argument)
			}
		}
	}
}

@(private = "file")
_visit_assign_target :: proc(l: ^_React_Linter, target: ast.Assign_Target) {
	if target == nil || l.stopped || l.walk_depth >= MAX_REACT_WALK_DEPTH {
		return
	}
	l.walk_depth += 1
	defer l.walk_depth -= 1
	switch t in target {
	case ^ast.Invalid_Expr, ^ast.Ident_Ref:
	case ^ast.Static_Member_Expr:
		_visit_static_member_expr(l, t)
	case ^ast.Computed_Member_Expr:
		_visit_computed_member_expr(l, t)
	case ^ast.Private_Field_Expr:
		if t != nil {
			_visit_expr(l, t.object)
		}
	case ^ast.Ts_As_Expr:
		if t != nil {
			_visit_expr(l, t.expression)
		}
	case ^ast.Ts_Satisfies_Expr:
		if t != nil {
			_visit_expr(l, t.expression)
		}
	case ^ast.Ts_Non_Null_Expr:
		if t != nil {
			_visit_expr(l, t.expression)
		}
	case ^ast.Ts_Type_Assertion:
		if t != nil {
			_visit_expr(l, t.expression)
		}
	case ^ast.Array_Assign_Target:
		if t != nil {
			for el in t.elements {
				switch e in el {
				case ^ast.Elision:
				case ^ast.Assign_Target_With_Default:
					if e != nil {
						_visit_assign_target(l, e.binding)
						_visit_expr(l, e.init)
					}
				case ast.Assign_Target:
					_visit_assign_target(l, e)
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
					if p != nil && p.init != nil {
						_visit_expr(l, p.init)
					}
				case ^ast.Assign_Target_Property_Property:
					if p != nil {
						if p.computed && p.name != nil {
							if ke, ok := ast.property_key_as_expr(p.name); ok {
								_visit_expr(l, ke)
							}
						}
						switch b in p.binding {
						case ^ast.Assign_Target_With_Default:
							if b != nil {
								_visit_assign_target(l, b.binding)
								_visit_expr(l, b.init)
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

@(private = "package")
_visit_expr :: proc(l: ^_React_Linter, expr: ast.Expr) {
	if l.stopped || expr == nil || l.walk_depth >= MAX_REACT_WALK_DEPTH {
		return
	}
	l.walk_depth += 1
	defer l.walk_depth -= 1

	frame := _cur_fn(l)
	switch e in expr {
	case ^ast.Invalid_Expr, ^ast.Host_Expr, ^ast.Boolean_Literal, ^ast.Null_Literal,
	     ^ast.Numeric_Literal, ^ast.BigInt_Literal, ^ast.String_Literal, ^ast.RegExp_Literal,
	     ^ast.Ident_Ref, ^ast.This_Expr, ^ast.Super_Expr, ^ast.Import_Meta, ^ast.New_Target:

	case ^ast.Paren_Expr:
		if e != nil {
			_visit_expr(l, e.expression)
		}

	case ^ast.Ts_As_Expr:
		if e != nil {
			_visit_expr(l, e.expression)
		}

	case ^ast.Ts_Satisfies_Expr:
		if e != nil {
			_visit_expr(l, e.expression)
		}

	case ^ast.Ts_Type_Assertion:
		if e != nil {
			_visit_expr(l, e.expression)
		}

	case ^ast.Ts_Non_Null_Expr:
		if e != nil {
			_visit_expr(l, e.expression)
		}

	case ^ast.Ts_Instantiation_Expr:
		if e != nil {
			_visit_expr(l, e.expression)
		}

	case ^ast.Unary_Expr:
		if e != nil {
			_visit_expr(l, e.argument)
		}

	case ^ast.Await_Expr:
		if e != nil {
			_visit_expr(l, e.argument)
		}

	case ^ast.Yield_Expr:
		if e != nil {
			_visit_expr(l, e.argument)
		}

	case ^ast.Update_Expr:
		if e != nil {
			_visit_simple_assign_target(l, e.argument)
		}

	case ^ast.Binary_Expr:
		if e != nil {
			_visit_expr(l, e.left)
			_visit_expr(l, e.right)
		}

	case ^ast.Private_In_Expr:
		if e != nil {
			_visit_expr(l, e.right)
		}

	case ^ast.Logical_Expr:
		if e == nil {
			return
		}
		_visit_expr(l, e.left)
		if frame != nil {
			frame.branch_depth += 1
		}
		_visit_expr(l, e.right)
		if frame != nil {
			frame.branch_depth -= 1
		}

	case ^ast.Conditional_Expr:
		if e == nil {
			return
		}
		_visit_expr(l, e.test)
		if frame != nil {
			frame.branch_depth += 1
		}
		_visit_expr(l, e.consequent)
		_visit_expr(l, e.alternate)
		if frame != nil {
			frame.branch_depth -= 1
		}

	case ^ast.Assignment_Expr:
		if e != nil {
			_visit_assign_target(l, e.left)
			is_short_circuit := e.op == .Logical_And || e.op == .Logical_Or || e.op == .Logical_Nullish
			if is_short_circuit && frame != nil {
				frame.branch_depth += 1
			}
			_visit_expr(l, e.right)
			if is_short_circuit && frame != nil {
				frame.branch_depth -= 1
			}
		}

	case ^ast.Sequence_Expr:
		if e != nil {
			for sub in e.expressions {
				_visit_expr(l, sub)
			}
		}

	case ^ast.Template_Literal:
		if e != nil {
			for sub in e.expressions {
				_visit_expr(l, sub)
			}
		}

	case ^ast.Tagged_Template_Expr:
		if e != nil {
			_visit_expr(l, e.tag)
			if e.quasi != nil {
				for sub in e.quasi.expressions {
					_visit_expr(l, sub)
				}
			}
		}

	case ^ast.Static_Member_Expr:
		_visit_static_member_expr(l, e)

	case ^ast.Computed_Member_Expr:
		_visit_computed_member_expr(l, e)

	case ^ast.Private_Field_Expr:
		if e != nil {
			_visit_expr(l, e.object)
		}

	case ^ast.Chain_Expr:
		if e == nil {
			return
		}
		switch ce in e.expression {
		case ^ast.Call_Expr:
			_visit_call_expr(l, ce)
		case ^ast.Ts_Non_Null_Expr:
			if ce != nil {
				_visit_expr(l, ce.expression)
			}
		case ^ast.Static_Member_Expr:
			_visit_static_member_expr(l, ce)
		case ^ast.Computed_Member_Expr:
			_visit_computed_member_expr(l, ce)
		case ^ast.Private_Field_Expr:
			if ce != nil {
				_visit_expr(l, ce.object)
			}
		}

	case ^ast.Array_Expr:
		if e == nil {
			return
		}
		if (.JSX in l.mode) && (.Jsx_Key in l.enabled) {
			_check_jsx_array_expr(l, e)
		}
		for elem in e.elements {
			#partial switch el in elem {
			case ^ast.Elision:
			case ^ast.Spread_Element:
				if el != nil {
					_visit_expr(l, el.argument)
				}
			case:
				if sub, ok := ast.array_elem_as_expr(elem); ok {
					_visit_expr(l, sub)
				}
			}
		}

	case ^ast.Object_Expr:
		if e == nil {
			return
		}
		for prop in e.properties {
			switch p in prop {
			case ^ast.Spread_Element:
				if p != nil {
					_visit_expr(l, p.argument)
				}
			case ^ast.Object_Property:
				if p == nil {
					continue
				}
				if .Computed in p.flags && p.key != nil {
					if ke, ok := ast.property_key_as_expr(p.key); ok {
						_visit_expr(l, ke)
					}
				}
				prop_name := _object_prop_static_name(p)
				unwrapped_v := _unwrap_expr(p.value)
				if _is_component_name(prop_name) || _is_hook_name(prop_name) {
					if arrow, ok := unwrapped_v.(^ast.Arrow_Function_Expr); ok && arrow != nil {
						kind := _classify_named_arrow(l, prop_name, arrow)
						if (.No_Nested_Component_Definitions in l.enabled) && l.enclosing_comp_or_hook > 0 && kind == .Component && _is_component_name(prop_name) {
							_emit_diag(
								l,
								.React_No_Nested_Component_Definitions,
								p.span,
								expected = "top-level component definition",
								found    = prop_name,
								hint     = "move component definition outside the enclosing component or hook to avoid remounting on every render",
							)
						}
						_visit_arrow_expr(l, arrow, kind)
						continue
					}
					if fn, ok2 := unwrapped_v.(^ast.Function_Node); ok2 && fn != nil {
						kind := _classify_named_fn(l, prop_name, fn.body.statements if fn.body != nil else nil, nil)
						if (.No_Nested_Component_Definitions in l.enabled) && l.enclosing_comp_or_hook > 0 && kind == .Component && _is_component_name(prop_name) {
							_emit_diag(
								l,
								.React_No_Nested_Component_Definitions,
								p.span,
								expected = "top-level component definition",
								found    = prop_name,
								hint     = "move component definition outside the enclosing component or hook to avoid remounting on every render",
							)
						}
						_visit_function_node(l, fn, kind)
						continue
					}
				}
				_visit_expr(l, p.value)
			case ^ast.Object_Method_Property:
				if p == nil || p.value == nil {
					continue
				}
				if .Computed in p.flags && p.key != nil {
					if ke, ok := ast.property_key_as_expr(p.key); ok {
						_visit_expr(l, ke)
					}
				}
				m_name := ""
				if !(.Computed in p.flags) {
					if kn, ok := p.key.(^ast.Ident_Name); ok && kn != nil {
						m_name = kn.name
					}
				}
				kind := _Fn_Context_Kind.Other
				if _is_hook_name(m_name) {
					kind = .Custom_Hook
				} else if _is_component_name(m_name) && p.value.body != nil && _fn_body_is_component(l, p.value.body.statements, nil) {
					kind = .Component
				}
				if (.No_Nested_Component_Definitions in l.enabled) && l.enclosing_comp_or_hook > 0 && kind == .Component {
					_emit_diag(
						l,
						.React_No_Nested_Component_Definitions,
						p.span,
						expected = "top-level component definition",
						found    = m_name,
						hint     = "move component definition outside the enclosing component or hook to avoid remounting on every render",
					)
				}
				_visit_function_node(l, p.value, kind)
			}
		}

	case ^ast.Function_Node:
		if e != nil && e.body != nil {
			name := e.name.name if e.name != nil else ""
			kind := _classify_named_fn(l, name, e.body.statements, nil)
			if (.No_Nested_Component_Definitions in l.enabled) && l.enclosing_comp_or_hook > 0 && kind == .Component && _is_component_name(name) {
				_emit_diag(
					l,
					.React_No_Nested_Component_Definitions,
					e.name.span if e.name != nil else e.span,
					expected = "top-level component definition",
					found    = name,
					hint     = "move component definition outside the enclosing component or hook to avoid remounting on every render",
				)
			}
			_visit_function_node(l, e, kind)
		}

	case ^ast.Arrow_Function_Expr:
		_visit_arrow_expr(l, e, .Other)

	case ^ast.Class_Node:
		_visit_class_node(l, e, e.name.name if (e != nil && e.name != nil) else "")

	case ^ast.Call_Expr:
		_visit_call_expr(l, e)

	case ^ast.New_Expr:
		if e != nil {
			_visit_expr(l, e.callee)
			for arg in e.arguments {
				_visit_argument(l, arg)
			}
		}

	case ^ast.Import_Expr:
		if e != nil {
			_visit_expr(l, e.source)
			_visit_expr(l, e.options)
		}

	case ^ast.V8_Intrinsic_Expr:
		if e != nil {
			for arg in e.arguments {
				_visit_argument(l, arg)
			}
		}

	case ^ast.Jsx_Element:
		_visit_jsx_element(l, e)

	case ^ast.Jsx_Fragment:
		_visit_jsx_fragment(l, e)
	}
}

@(private = "file")
_visit_simple_assign_target :: proc(l: ^_React_Linter, target: ast.Simple_Assign_Target) {
	if target == nil {
		return
	}
	switch t in target {
	case ^ast.Invalid_Expr, ^ast.Ident_Ref:
	case ^ast.Static_Member_Expr:
		_visit_static_member_expr(l, t)
	case ^ast.Computed_Member_Expr:
		_visit_computed_member_expr(l, t)
	case ^ast.Private_Field_Expr:
		if t != nil {
			_visit_expr(l, t.object)
		}
	case ^ast.Ts_As_Expr:
		if t != nil {
			_visit_expr(l, t.expression)
		}
	case ^ast.Ts_Satisfies_Expr:
		if t != nil {
			_visit_expr(l, t.expression)
		}
	case ^ast.Ts_Non_Null_Expr:
		if t != nil {
			_visit_expr(l, t.expression)
		}
	case ^ast.Ts_Type_Assertion:
		if t != nil {
			_visit_expr(l, t.expression)
		}
	}
}

@(private = "package")
_visit_argument :: proc(l: ^_React_Linter, arg: ast.Argument) {
	if sp_el, ok := arg.(^ast.Spread_Element); ok {
		if sp_el != nil {
			_visit_expr(l, sp_el.argument)
		}
		return
	}
	if e, ok := ast.argument_as_expr(arg); ok {
		_visit_expr(l, e)
	}
}

// =============================================================================
// Call Expression Dispatch (Hooks, memo/forwardRef, renderHook, Effects, Iterators)
// =============================================================================

@(private = "file")
_visit_call_expr :: proc(l: ^_React_Linter, call: ^ast.Call_Expr) {
	if call == nil {
		return
	}
	frame := _cur_fn(l)
	api, is_hook, is_react_use, hook_name := _classify_call_callee(l, call.callee)

	// 1. X14801: react/rules-of-hooks
	if (.Hooks in l.mode) && (.Rules_Of_Hooks in l.enabled) && is_hook {
		_check_rules_of_hooks(l, frame, call, is_react_use, hook_name)
	}

	// 2. X14807: react/no-set-state-in-render (ONLY unconditional render body / useMemo callback: cf_depth == 0 && !seen_early_exit)
	if (.Hooks in l.mode) && (.No_Set_State_In_Render in l.enabled) && frame != nil && frame.is_render_sync {
		if frame.branch_depth == 0 && frame.loop_depth == 0 && !frame.seen_early_exit {
			if callee_id, ok := _unwrap_expr(call.callee).(^ast.Ident_Ref); ok && callee_id != nil {
				bindings_frame := frame if frame.is_hook_host else _active_comp_frame(l)
				if bk, found := _lookup_tracked_binding(l, bindings_frame, callee_id); found && bk == .State_Setter {
					_emit_diag(
						l,
						.React_No_Set_State_In_Render,
						call.span,
						expected = "state update inside an event handler, effect, or conditional guard",
						found    = callee_id.name,
						hint     = "calling setState unconditionally during render causes an infinite re-render loop",
					)
				}
			}
		}
	}

	// 3. X14804: Nested `memo(...)` / `forwardRef(...)` inside component/hook
	if (api == .Memo || api == .Forward_Ref) && len(call.arguments) >= 1 {
		// If `memo(forwardRef(...))`, let the inner `forwardRef` emit once OR emit on outer `memo` only:
		// check if arg 0 is `forwardRef(...)` so we emit a single diagnostic on the outer `memo(...)` call.
		inner_is_forward_ref := false
		if api == .Memo {
			if arg0, ok0 := ast.argument_as_expr(call.arguments[0]); ok0 {
				if inner_call, is_c := _unwrap_expr(arg0).(^ast.Call_Expr); is_c && inner_call != nil {
					inner_api, _, _, _ := _classify_call_callee(l, inner_call.callee)
					inner_is_forward_ref = inner_api == .Forward_Ref
				}
			}
		}
		if (.No_Nested_Component_Definitions in l.enabled) && l.enclosing_comp_or_hook > 0 {
			_emit_diag(
				l,
				.React_No_Nested_Component_Definitions,
				call.span,
				expected = "top-level component definition",
				found    = hook_name,
				hint     = "move memo/forwardRef component definition outside the enclosing component or hook",
			)
		}
		_visit_expr(l, call.callee)
		for arg, i in call.arguments {
			if i == 0 {
				if arg_expr, ok := ast.argument_as_expr(arg); ok {
					unw := _unwrap_expr(arg_expr)
					if arrow, is_a := unw.(^ast.Arrow_Function_Expr); is_a && arrow != nil {
						_visit_arrow_expr(l, arrow, .Component)
						continue
					}
					if fn, is_f := unw.(^ast.Function_Node); is_f && fn != nil {
						_visit_function_node(l, fn, .Component)
						continue
					}
					if inner_is_forward_ref {
						if inner_call, is_c := unw.(^ast.Call_Expr); is_c && inner_call != nil {
							_visit_expr(l, inner_call.callee)
							for iarg, j in inner_call.arguments {
								if j == 0 {
									if ie, iok := ast.argument_as_expr(iarg); iok {
										iu := _unwrap_expr(ie)
										if ia, isa := iu.(^ast.Arrow_Function_Expr); isa && ia != nil {
											_visit_arrow_expr(l, ia, .Component)
											continue
										}
										if ifn, isf := iu.(^ast.Function_Node); isf && ifn != nil {
											_visit_function_node(l, ifn, .Component)
											continue
										}
									}
								}
								_visit_argument(l, iarg)
							}
							continue
						}
					}
				}
			}
			_visit_argument(l, arg)
		}
		return
	}

	// 4. `renderHook(() => { ... })` test helper host
	if _is_render_hook_call(call) && len(call.arguments) >= 1 {
		_visit_expr(l, call.callee)
		for arg, i in call.arguments {
			if i == 0 {
				if arg_expr, ok := ast.argument_as_expr(arg); ok {
					unw := _unwrap_expr(arg_expr)
					if arrow, is_a := unw.(^ast.Arrow_Function_Expr); is_a && arrow != nil {
						_visit_arrow_expr(l, arrow, .Render_Hook)
						continue
					}
					if fn, is_f := unw.(^ast.Function_Node); is_f && fn != nil {
						_visit_function_node(l, fn, .Render_Hook)
						continue
					}
				}
			}
			_visit_argument(l, arg)
		}
		return
	}

	// 5. X14808 (`react/exhaustive-deps`), X14809 (`react/no-set-state-in-effect`), & sync `useMemo` callback
	if (.Hooks in l.mode) && frame != nil && frame.is_hook_host {
		if (.Exhaustive_Deps in l.enabled) && _is_deps_hook_api(api) {
			_check_exhaustive_deps(l, frame, call, api, hook_name)
		}
		// X14809: ONLY `useEffect` (NEVER `useLayoutEffect` or `useInsertionEffect`!).
		if (.No_Set_State_In_Effect in l.enabled) && api == .Use_Effect && len(call.arguments) >= 1 {
			if cb_expr, ok := ast.argument_as_expr(call.arguments[0]); ok {
				_check_set_state_in_effect(l, frame, _unwrap_expr(cb_expr))
			}
		}
		// `useMemo(() => ..., deps)` executes synchronously during render; visit its callback with
		// `.Memo_Callback` so X14810 (ref .current) and X14807 (unconditional setState) apply.
		if api == .Use_Memo && len(call.arguments) >= 1 {
			_visit_expr(l, call.callee)
			for arg, i in call.arguments {
				if i == 0 {
					if arg_expr, ok := ast.argument_as_expr(arg); ok {
						unw := _unwrap_expr(arg_expr)
						if arrow, is_a := unw.(^ast.Arrow_Function_Expr); is_a && arrow != nil {
							_visit_arrow_expr(l, arrow, .Memo_Callback)
							continue
						}
						if fn, is_f := unw.(^ast.Function_Node); is_f && fn != nil {
							_visit_function_node(l, fn, .Memo_Callback)
							continue
						}
					}
				}
				_visit_argument(l, arg)
			}
			return
		}
	}

	// 6. JSX iterator callbacks (`.map`, `.flatMap`, `Array.from(src, cb)`) -> X14802 & X14812
	if (.JSX in l.mode) && ((.Jsx_Key in l.enabled) || (.No_Array_Index_Key in l.enabled)) {
		if cb_arg_idx, is_iter := _match_iterator_call(call); is_iter && cb_arg_idx < len(call.arguments) {
			_visit_iterator_call(l, call, cb_arg_idx)
			return
		}
	}

	// Normal call traversal
	_visit_expr(l, call.callee)
	for arg in call.arguments {
		_visit_argument(l, arg)
	}
}

// =============================================================================
// X14801: react/rules-of-hooks
// =============================================================================

@(private = "file")
_check_rules_of_hooks :: proc(
	l: ^_React_Linter,
	frame: ^_Fn_Frame,
	call: ^ast.Call_Expr,
	is_react_use: bool,
	hook_name: string,
) {
	if frame == nil || !frame.is_hook_host {
		_emit_diag(
			l,
			.React_Rules_Of_Hooks,
			call.span,
			expected = "hook call inside a React function component or custom hook",
			found    = hook_name,
			hint     = "hooks may only be called inside React function components, custom hooks (use*), or renderHook callbacks",
		)
		return
	}

	// React 19 `use()` is ALLOWED in if/loops/early-returns, FORBIDDEN inside try/catch!
	if is_react_use {
		if frame.try_catch_depth > 0 {
			_emit_diag(
				l,
				.React_Rules_Of_Hooks,
				call.span,
				expected = "React use() call outside try/catch block",
				found    = hook_name,
				hint     = "React 19 use() cannot be called inside try/catch blocks; wrap with an ErrorBoundary instead",
			)
		}
		return
	}

	// Standard/custom `use[A-Z]*` hooks: forbidden inside branches, loops, try/catch/finally, or after early return.
	if frame.try_catch_depth > 0 || frame.finally_depth > 0 {
		_emit_diag(
			l,
			.React_Rules_Of_Hooks,
			call.span,
			expected = "top-level hook call outside try/catch/finally",
			found    = hook_name,
			hint     = "call hooks unconditionally at the top level of your component or custom hook",
		)
		return
	}
	if frame.branch_depth > 0 {
		_emit_diag(
			l,
			.React_Rules_Of_Hooks,
			call.span,
			expected = "unconditional top-level hook call",
			found    = hook_name,
			hint     = "do not call hooks inside conditionals, ternaries, or short-circuit expressions",
		)
		return
	}
	if frame.loop_depth > 0 {
		_emit_diag(
			l,
			.React_Rules_Of_Hooks,
			call.span,
			expected = "top-level hook call outside loops",
			found    = hook_name,
			hint     = "do not call hooks inside loops; extract a child component instead",
		)
		return
	}
	if frame.seen_early_exit {
		_emit_diag(
			l,
			.React_Rules_Of_Hooks,
			call.span,
			expected = "hook call before any conditional return or throw",
			found    = hook_name,
			hint     = "call all hooks before early returns so hook execution order stays identical across renders",
		)
	}
}

// =============================================================================
// X14809: react/no-set-state-in-effect
// =============================================================================

@(private = "file")
_check_set_state_in_effect :: proc(l: ^_React_Linter, comp_frame: ^_Fn_Frame, cb: ast.Expr) {
	if cb == nil {
		return
	}
	#partial switch f in cb {
	case ^ast.Arrow_Function_Expr:
		is_async := .Async in f.flags
		seen_await := false
		switch body in f.body {
		case ^ast.Function_Body:
			if body != nil {
				_scan_sync_effect_stmts(l, comp_frame, body.statements, is_async, &seen_await)
			}
		case ast.Expr:
			_scan_sync_effect_expr(l, comp_frame, body, is_async, &seen_await)
		}
	case ^ast.Function_Node:
		if f.body != nil {
			is_async := .Async in f.flags
			seen_await := false
			_scan_sync_effect_stmts(l, comp_frame, f.body.statements, is_async, &seen_await)
		}
	}
}

@(private = "file")
_scan_sync_effect_stmts :: proc(
	l: ^_React_Linter,
	comp_frame: ^_Fn_Frame,
	stmts: []ast.Stmt,
	is_async: bool,
	seen_await: ^bool,
	depth: int = 0,
) {
	if depth >= MAX_REACT_WALK_DEPTH {
		return
	}
	for stmt in stmts {
		if l.stopped || (is_async && seen_await^) {
			return
		}
		_scan_sync_effect_stmt(l, comp_frame, stmt, is_async, seen_await, depth + 1)
	}
}

@(private = "file")
_scan_sync_effect_stmt :: proc(
	l: ^_React_Linter,
	comp_frame: ^_Fn_Frame,
	stmt: ast.Stmt,
	is_async: bool,
	seen_await: ^bool,
	depth: int = 0,
) {
	if stmt == nil || l.stopped || (is_async && seen_await^) || depth >= MAX_REACT_WALK_DEPTH {
		return
	}
	#partial switch s in stmt {
	case ^ast.Block_Stmt:
		if s != nil {
			_scan_sync_effect_stmts(l, comp_frame, s.body, is_async, seen_await, depth + 1)
		}
	case ^ast.Expr_Stmt:
		if s != nil {
			_scan_sync_effect_expr(l, comp_frame, s.expression, is_async, seen_await, depth + 1)
		}
	case ^ast.Variable_Declaration:
		if s != nil {
			for &vd in s.declarations {
				if vd.init != nil {
					_scan_sync_effect_expr(l, comp_frame, vd.init, is_async, seen_await, depth + 1)
				}
			}
		}
	case ^ast.If_Stmt:
		if s != nil {
			_scan_sync_effect_expr(l, comp_frame, s.test, is_async, seen_await, depth + 1)
			_scan_sync_effect_stmt(l, comp_frame, s.consequent, is_async, seen_await, depth + 1)
			_scan_sync_effect_stmt(l, comp_frame, s.alternate, is_async, seen_await, depth + 1)
		}
	case ^ast.Switch_Stmt:
		if s != nil {
			_scan_sync_effect_expr(l, comp_frame, s.discriminant, is_async, seen_await, depth + 1)
			for sc in s.cases {
				if sc != nil {
					_scan_sync_effect_expr(l, comp_frame, sc.test, is_async, seen_await, depth + 1)
					_scan_sync_effect_stmts(l, comp_frame, sc.consequent, is_async, seen_await, depth + 1)
				}
			}
		}
	case ^ast.While_Stmt:
		if s != nil {
			_scan_sync_effect_expr(l, comp_frame, s.test, is_async, seen_await, depth + 1)
			_scan_sync_effect_stmt(l, comp_frame, s.body, is_async, seen_await, depth + 1)
		}
	case ^ast.Do_While_Stmt:
		if s != nil {
			_scan_sync_effect_stmt(l, comp_frame, s.body, is_async, seen_await, depth + 1)
			_scan_sync_effect_expr(l, comp_frame, s.test, is_async, seen_await, depth + 1)
		}
	case ^ast.For_Stmt:
		if s != nil {
			if s.init != nil {
				switch init in s.init {
				case ^ast.Variable_Declaration:
					_scan_sync_effect_stmt(l, comp_frame, init, is_async, seen_await, depth + 1)
				case ast.Expr:
					_scan_sync_effect_expr(l, comp_frame, init, is_async, seen_await, depth + 1)
				}
			}
			_scan_sync_effect_expr(l, comp_frame, s.test, is_async, seen_await, depth + 1)
			_scan_sync_effect_expr(l, comp_frame, s.update, is_async, seen_await, depth + 1)
			_scan_sync_effect_stmt(l, comp_frame, s.body, is_async, seen_await, depth + 1)
		}
	case ^ast.For_In_Stmt:
		if s != nil {
			_scan_sync_effect_expr(l, comp_frame, s.right, is_async, seen_await, depth + 1)
			_scan_sync_effect_stmt(l, comp_frame, s.body, is_async, seen_await, depth + 1)
		}
	case ^ast.For_Of_Stmt:
		if s != nil {
			_scan_sync_effect_expr(l, comp_frame, s.right, is_async, seen_await, depth + 1)
			if s.await {
				seen_await^ = true
				return
			}
			_scan_sync_effect_stmt(l, comp_frame, s.body, is_async, seen_await, depth + 1)
		}
	case ^ast.Try_Stmt:
		if s != nil {
			if s.block != nil {
				_scan_sync_effect_stmts(l, comp_frame, s.block.body, is_async, seen_await, depth + 1)
			}
			if s.handler != nil && s.handler.body != nil {
				_scan_sync_effect_stmts(l, comp_frame, s.handler.body.body, is_async, seen_await, depth + 1)
			}
			if s.finalizer != nil {
				_scan_sync_effect_stmts(l, comp_frame, s.finalizer.body, is_async, seen_await, depth + 1)
			}
		}
	case ^ast.Labeled_Stmt:
		if s != nil {
			_scan_sync_effect_stmt(l, comp_frame, s.body, is_async, seen_await, depth + 1)
		}
	case ^ast.Return_Stmt:
		// Cleanup `return () => { setState(...) }` is a nested function -> never descended into.
		// Still scan non-function expressions (e.g. `return setState(1)`).
		if s != nil {
			_scan_sync_effect_expr(l, comp_frame, s.argument, is_async, seen_await, depth + 1)
		}
	}
}

@(private = "file")
_scan_sync_effect_expr :: proc(
	l: ^_React_Linter,
	comp_frame: ^_Fn_Frame,
	expr: ast.Expr,
	is_async: bool,
	seen_await: ^bool,
	depth: int = 0,
) {
	if expr == nil || l.stopped || (is_async && seen_await^) || depth >= MAX_REACT_WALK_DEPTH {
		return
	}
	#partial switch e in expr {
	// NEVER descend into nested functions/arrows/classes (exempts .then/.catch/timers/listeners/observers/cleanup/async IIFE!).
	case ^ast.Arrow_Function_Expr, ^ast.Function_Node, ^ast.Class_Node:
		return

	case ^ast.Await_Expr:
		if e != nil {
			_scan_sync_effect_expr(l, comp_frame, e.argument, is_async, seen_await, depth + 1)
			seen_await^ = true
		}

	case ^ast.Call_Expr:
		if e == nil {
			return
		}
		if callee_id, ok := _unwrap_expr(e.callee).(^ast.Ident_Ref); ok && callee_id != nil {
			if bk, found := _lookup_tracked_binding(l, comp_frame, callee_id); found && bk == .State_Setter {
				_emit_diag(
					l,
					.React_No_Set_State_In_Effect,
					e.span,
					expected = "derived state during render or async/callback state update",
					found    = callee_id.name,
					hint     = "avoid calling setState synchronously inside useEffect; compute derived state during render or update from an event/async callback",
				)
			}
		}
		_scan_sync_effect_expr(l, comp_frame, e.callee, is_async, seen_await, depth + 1)
		for arg in e.arguments {
			if sp_el, ok := arg.(^ast.Spread_Element); ok {
				if sp_el != nil {
					_scan_sync_effect_expr(l, comp_frame, sp_el.argument, is_async, seen_await, depth + 1)
				}
			} else if sub, ok2 := ast.argument_as_expr(arg); ok2 {
				_scan_sync_effect_expr(l, comp_frame, sub, is_async, seen_await, depth + 1)
			}
		}

	case ^ast.Paren_Expr:
		if e != nil {
			_scan_sync_effect_expr(l, comp_frame, e.expression, is_async, seen_await, depth + 1)
		}
	case ^ast.Ts_As_Expr:
		if e != nil {
			_scan_sync_effect_expr(l, comp_frame, e.expression, is_async, seen_await, depth + 1)
		}
	case ^ast.Ts_Satisfies_Expr:
		if e != nil {
			_scan_sync_effect_expr(l, comp_frame, e.expression, is_async, seen_await, depth + 1)
		}
	case ^ast.Ts_Non_Null_Expr:
		if e != nil {
			_scan_sync_effect_expr(l, comp_frame, e.expression, is_async, seen_await, depth + 1)
		}
	case ^ast.Ts_Type_Assertion:
		if e != nil {
			_scan_sync_effect_expr(l, comp_frame, e.expression, is_async, seen_await, depth + 1)
		}
	case ^ast.Ts_Instantiation_Expr:
		if e != nil {
			_scan_sync_effect_expr(l, comp_frame, e.expression, is_async, seen_await, depth + 1)
		}
	case ^ast.Unary_Expr:
		if e != nil {
			_scan_sync_effect_expr(l, comp_frame, e.argument, is_async, seen_await, depth + 1)
		}
	case ^ast.Binary_Expr:
		if e != nil {
			_scan_sync_effect_expr(l, comp_frame, e.left, is_async, seen_await, depth + 1)
			_scan_sync_effect_expr(l, comp_frame, e.right, is_async, seen_await, depth + 1)
		}
	case ^ast.Logical_Expr:
		if e != nil {
			_scan_sync_effect_expr(l, comp_frame, e.left, is_async, seen_await, depth + 1)
			_scan_sync_effect_expr(l, comp_frame, e.right, is_async, seen_await, depth + 1)
		}
	case ^ast.Conditional_Expr:
		if e != nil {
			_scan_sync_effect_expr(l, comp_frame, e.test, is_async, seen_await, depth + 1)
			_scan_sync_effect_expr(l, comp_frame, e.consequent, is_async, seen_await, depth + 1)
			_scan_sync_effect_expr(l, comp_frame, e.alternate, is_async, seen_await, depth + 1)
		}
	case ^ast.Assignment_Expr:
		if e != nil {
			_scan_sync_effect_assign_target(l, comp_frame, e.left, is_async, seen_await, depth + 1)
			_scan_sync_effect_expr(l, comp_frame, e.right, is_async, seen_await, depth + 1)
		}
	case ^ast.Sequence_Expr:
		if e != nil {
			for sub in e.expressions {
				_scan_sync_effect_expr(l, comp_frame, sub, is_async, seen_await, depth + 1)
			}
		}
	case ^ast.Array_Expr:
		if e != nil {
			for el in e.elements {
				#partial switch item in el {
				case ^ast.Elision:
				case ^ast.Spread_Element:
					if item != nil {
						_scan_sync_effect_expr(l, comp_frame, item.argument, is_async, seen_await, depth + 1)
					}
				case:
					if sub, ok := ast.array_elem_as_expr(el); ok {
						_scan_sync_effect_expr(l, comp_frame, sub, is_async, seen_await, depth + 1)
					}
				}
			}
		}
	case ^ast.Object_Expr:
		if e != nil {
			for prop in e.properties {
				switch p in prop {
				case ^ast.Spread_Element:
					if p != nil {
						_scan_sync_effect_expr(l, comp_frame, p.argument, is_async, seen_await, depth + 1)
					}
				case ^ast.Object_Property:
					if p != nil {
						if .Computed in p.flags && p.key != nil {
							if ke, ok := ast.property_key_as_expr(p.key); ok {
								_scan_sync_effect_expr(l, comp_frame, ke, is_async, seen_await, depth + 1)
							}
						}
						_scan_sync_effect_expr(l, comp_frame, p.value, is_async, seen_await, depth + 1)
					}
				case ^ast.Object_Method_Property:
					if p != nil && (.Computed in p.flags) && p.key != nil {
						if ke, ok := ast.property_key_as_expr(p.key); ok {
							_scan_sync_effect_expr(l, comp_frame, ke, is_async, seen_await, depth + 1)
						}
					}
				}
			}
		}
	case ^ast.Template_Literal:
		if e != nil {
			for sub in e.expressions {
				_scan_sync_effect_expr(l, comp_frame, sub, is_async, seen_await, depth + 1)
			}
		}
	case ^ast.Tagged_Template_Expr:
		if e != nil {
			_scan_sync_effect_expr(l, comp_frame, e.tag, is_async, seen_await, depth + 1)
			if e.quasi != nil {
				for sub in e.quasi.expressions {
					_scan_sync_effect_expr(l, comp_frame, sub, is_async, seen_await, depth + 1)
				}
			}
		}
	case ^ast.Chain_Expr:
		if e != nil {
			switch ce in e.expression {
			case ^ast.Call_Expr:
				_scan_sync_effect_expr(l, comp_frame, ce, is_async, seen_await, depth + 1)
			case ^ast.Static_Member_Expr:
				if ce != nil {
					_scan_sync_effect_expr(l, comp_frame, ce.object, is_async, seen_await, depth + 1)
				}
			case ^ast.Computed_Member_Expr:
				if ce != nil {
					_scan_sync_effect_expr(l, comp_frame, ce.object, is_async, seen_await, depth + 1)
					_scan_sync_effect_expr(l, comp_frame, ce.expression, is_async, seen_await, depth + 1)
				}
			case ^ast.Private_Field_Expr:
				if ce != nil {
					_scan_sync_effect_expr(l, comp_frame, ce.object, is_async, seen_await, depth + 1)
				}
			case ^ast.Ts_Non_Null_Expr:
				if ce != nil {
					_scan_sync_effect_expr(l, comp_frame, ce.expression, is_async, seen_await, depth + 1)
				}
			}
		}
	case ^ast.Static_Member_Expr:
		if e != nil {
			_scan_sync_effect_expr(l, comp_frame, e.object, is_async, seen_await, depth + 1)
		}
	case ^ast.Computed_Member_Expr:
		if e != nil {
			_scan_sync_effect_expr(l, comp_frame, e.object, is_async, seen_await, depth + 1)
			_scan_sync_effect_expr(l, comp_frame, e.expression, is_async, seen_await, depth + 1)
		}
	case ^ast.New_Expr:
		if e != nil {
			_scan_sync_effect_expr(l, comp_frame, e.callee, is_async, seen_await, depth + 1)
			for arg in e.arguments {
				if sp_el, ok := arg.(^ast.Spread_Element); ok {
					if sp_el != nil {
						_scan_sync_effect_expr(l, comp_frame, sp_el.argument, is_async, seen_await, depth + 1)
					}
				} else if sub, ok2 := ast.argument_as_expr(arg); ok2 {
					_scan_sync_effect_expr(l, comp_frame, sub, is_async, seen_await, depth + 1)
				}
			}
		}
	}
}

@(private = "file")
_scan_sync_effect_assign_target :: proc(
	l: ^_React_Linter,
	comp_frame: ^_Fn_Frame,
	target: ast.Assign_Target,
	is_async: bool,
	seen_await: ^bool,
	depth: int = 0,
) {
	if target == nil || l.stopped || (is_async && seen_await^) || depth >= MAX_REACT_WALK_DEPTH {
		return
	}
	switch t in target {
	case ^ast.Invalid_Expr, ^ast.Ident_Ref:
	case ^ast.Static_Member_Expr:
		if t != nil {
			_scan_sync_effect_expr(l, comp_frame, t.object, is_async, seen_await, depth + 1)
		}
	case ^ast.Computed_Member_Expr:
		if t != nil {
			_scan_sync_effect_expr(l, comp_frame, t.object, is_async, seen_await, depth + 1)
			_scan_sync_effect_expr(l, comp_frame, t.expression, is_async, seen_await, depth + 1)
		}
	case ^ast.Private_Field_Expr:
		if t != nil {
			_scan_sync_effect_expr(l, comp_frame, t.object, is_async, seen_await, depth + 1)
		}
	case ^ast.Ts_As_Expr:
		if t != nil {
			_scan_sync_effect_expr(l, comp_frame, t.expression, is_async, seen_await, depth + 1)
		}
	case ^ast.Ts_Satisfies_Expr:
		if t != nil {
			_scan_sync_effect_expr(l, comp_frame, t.expression, is_async, seen_await, depth + 1)
		}
	case ^ast.Ts_Non_Null_Expr:
		if t != nil {
			_scan_sync_effect_expr(l, comp_frame, t.expression, is_async, seen_await, depth + 1)
		}
	case ^ast.Ts_Type_Assertion:
		if t != nil {
			_scan_sync_effect_expr(l, comp_frame, t.expression, is_async, seen_await, depth + 1)
		}
	case ^ast.Array_Assign_Target:
		if t != nil {
			for el in t.elements {
				switch e in el {
				case ^ast.Elision:
				case ^ast.Assign_Target_With_Default:
					if e != nil {
						_scan_sync_effect_assign_target(l, comp_frame, e.binding, is_async, seen_await, depth + 1)
						_scan_sync_effect_expr(l, comp_frame, e.init, is_async, seen_await, depth + 1)
					}
				case ast.Assign_Target:
					_scan_sync_effect_assign_target(l, comp_frame, e, is_async, seen_await, depth + 1)
				}
			}
			if t.rest != nil {
				_scan_sync_effect_assign_target(l, comp_frame, t.rest.target, is_async, seen_await, depth + 1)
			}
		}
	case ^ast.Object_Assign_Target:
		if t != nil {
			for prop in t.properties {
				switch p in prop {
				case ^ast.Assign_Target_Property_Ident:
					if p != nil && p.init != nil {
						_scan_sync_effect_expr(l, comp_frame, p.init, is_async, seen_await, depth + 1)
					}
				case ^ast.Assign_Target_Property_Property:
					if p != nil {
						if p.computed && p.name != nil {
							if ke, ok := ast.property_key_as_expr(p.name); ok {
								_scan_sync_effect_expr(l, comp_frame, ke, is_async, seen_await, depth + 1)
							}
						}
						switch b in p.binding {
						case ^ast.Assign_Target_With_Default:
							if b != nil {
								_scan_sync_effect_assign_target(l, comp_frame, b.binding, is_async, seen_await, depth + 1)
								_scan_sync_effect_expr(l, comp_frame, b.init, is_async, seen_await, depth + 1)
							}
						case ast.Assign_Target:
							_scan_sync_effect_assign_target(l, comp_frame, b, is_async, seen_await, depth + 1)
						}
					}
				}
			}
			if t.rest != nil {
				_scan_sync_effect_assign_target(l, comp_frame, t.rest.target, is_async, seen_await, depth + 1)
			}
		}
	}
}

// =============================================================================
// X14810: react/no-refs-during-render
// =============================================================================

@(private = "file")
_visit_static_member_expr :: proc(l: ^_React_Linter, mem_expr: ^ast.Static_Member_Expr) {
	if mem_expr == nil {
		return
	}
	if (.Hooks in l.mode) && (.No_Refs_During_Render in l.enabled) && mem_expr.property.name == "current" {
		frame := _cur_fn(l)
		if frame != nil && frame.is_render_sync {
			if obj_ref, ok := _unwrap_expr(mem_expr.object).(^ast.Ident_Ref); ok && obj_ref != nil {
				bindings_frame := frame if frame.is_hook_host else _active_comp_frame(l)
				if bk, found := _lookup_tracked_binding(l, bindings_frame, obj_ref); found && bk == .Ref {
					_emit_diag(
						l,
						.React_No_Refs_During_Render,
						mem_expr.span,
						expected = "ref.current access inside an event handler or effect",
						found    = obj_ref.name,
						hint     = "reading or writing ref.current during render breaks React render purity; move to an effect or event handler",
					)
				}
			}
		}
	}
	_visit_expr(l, mem_expr.object)
}

@(private = "file")
_visit_computed_member_expr :: proc(l: ^_React_Linter, mem_expr: ^ast.Computed_Member_Expr) {
	if mem_expr == nil {
		return
	}
	if (.Hooks in l.mode) && (.No_Refs_During_Render in l.enabled) {
		frame := _cur_fn(l)
		if frame != nil && frame.is_render_sync {
			if prop_str, is_str := _static_string_expr(mem_expr.expression); is_str && prop_str == "current" {
				if obj_ref, ok := _unwrap_expr(mem_expr.object).(^ast.Ident_Ref); ok && obj_ref != nil {
					bindings_frame := frame if frame.is_hook_host else _active_comp_frame(l)
					if bk, found := _lookup_tracked_binding(l, bindings_frame, obj_ref); found && bk == .Ref {
						_emit_diag(
							l,
							.React_No_Refs_During_Render,
							mem_expr.span,
							expected = "ref.current access inside an event handler or effect",
							found    = obj_ref.name,
							hint     = "reading or writing ref.current during render breaks React render purity; move to an effect or event handler",
						)
					}
				}
			}
		}
	}
	_visit_expr(l, mem_expr.object)
	_visit_expr(l, mem_expr.expression)
}

// Match ES2021+ lazy ref initialization target (`ref.current ??= ...` or `ref["current"] ??= ...`).
@(private = "file", require_results)
_is_assign_target_ref_current :: proc(
	l: ^_React_Linter,
	bindings_frame: ^_Fn_Frame,
	target: ast.Assign_Target,
) -> bool {
	if target == nil || bindings_frame == nil {
		return false
	}
	#partial switch t in target {
	case ^ast.Static_Member_Expr:
		if t != nil && t.property.name == "current" {
			if obj_ref, ok := _unwrap_expr(t.object).(^ast.Ident_Ref); ok && obj_ref != nil {
				if bk, found := _lookup_tracked_binding(l, bindings_frame, obj_ref); found && bk == .Ref {
					return true
				}
			}
		}
	case ^ast.Computed_Member_Expr:
		if t != nil {
			if prop_str, is_str := _static_string_expr(t.expression); is_str && prop_str == "current" {
				if obj_ref, ok := _unwrap_expr(t.object).(^ast.Ident_Ref); ok && obj_ref != nil {
					if bk, found := _lookup_tracked_binding(l, bindings_frame, obj_ref); found && bk == .Ref {
						return true
					}
				}
			}
		}
	}
	return false
}

// Match the official React lazy-init idiom:
// `if (ref.current === null) { ref.current = ... }`
// `if (ref.current == null) { ref.current = ... }`
// `if (ref.current === undefined) { ref.current = ... }`
// `if (!ref.current) { ref.current = ... }`
@(private = "file", require_results)
_match_lazy_ref_init :: proc(
	l: ^_React_Linter,
	frame: ^_Fn_Frame,
	if_stmt: ^ast.If_Stmt,
) -> (
	ref_sym: syntax.Symbol_Id,
	ref_name: string,
	ok: bool,
) {
	ref_id, is_guard := _extract_nullish_ref_guard(l, frame, if_stmt.test)
	if !is_guard || ref_id == nil {
		return syntax.SYMBOL_ID_NONE, "", false
	}
	target_sym := _resolve_ident_symbol(l, ref_id)
	target_name := ref_id.name
	if !_stmt_assigns_ref_current(l, if_stmt.consequent, target_sym, target_name) {
		return syntax.SYMBOL_ID_NONE, "", false
	}
	return target_sym, target_name, true
}

@(private = "file", require_results)
_extract_ref_current_ident :: proc(
	l: ^_React_Linter,
	frame: ^_Fn_Frame,
	expr: ast.Expr,
) -> (^ast.Ident_Ref, bool) {
	unw := _unwrap_expr(expr)
	if ce, is_chain := unw.(^ast.Chain_Expr); is_chain && ce != nil {
		if sm, is_sm := ce.expression.(^ast.Static_Member_Expr); is_sm {
			unw = sm
		}
	}
	sm, is_sm := unw.(^ast.Static_Member_Expr)
	if !is_sm || sm == nil || sm.property.name != "current" {
		return nil, false
	}
	obj_ref, is_ref := _unwrap_expr(sm.object).(^ast.Ident_Ref)
	if !is_ref || obj_ref == nil {
		return nil, false
	}
	if bk, found := _lookup_tracked_binding(l, frame, obj_ref); found && bk == .Ref {
		return obj_ref, true
	}
	return nil, false
}

@(private = "file", require_results)
_is_null_or_undefined_expr :: proc "contextless" (e: ast.Expr) -> bool {
	unw := _unwrap_expr(e)
	#partial switch v in unw {
	case ^ast.Null_Literal:
		return true
	case ^ast.Ident_Ref:
		return v != nil && v.name == "undefined"
	}
	return false
}

@(private = "file", require_results)
_extract_nullish_ref_guard :: proc(
	l: ^_React_Linter,
	frame: ^_Fn_Frame,
	test: ast.Expr,
) -> (^ast.Ident_Ref, bool) {
	unw := _unwrap_expr(test)
	#partial switch v in unw {
	case ^ast.Unary_Expr:
		if v != nil && v.op == .Logical_Not {
			return _extract_ref_current_ident(l, frame, v.argument)
		}
	case ^ast.Binary_Expr:
		if v != nil && (v.op == .Strict_Equality || v.op == .Equality) {
			if _is_null_or_undefined_expr(v.right) {
				return _extract_ref_current_ident(l, frame, v.left)
			}
			if _is_null_or_undefined_expr(v.left) {
				return _extract_ref_current_ident(l, frame, v.right)
			}
		}
	}
	return nil, false
}

@(private = "file", require_results)
_is_same_ref_ident :: proc "contextless" (
	l: ^_React_Linter,
	ref: ^ast.Ident_Ref,
	target_sym: syntax.Symbol_Id,
	target_name: string,
) -> bool {
	if ref == nil {
		return false
	}
	if l.sem != nil && !syntax.symbol_id_is_none(target_sym) {
		return _resolve_ident_symbol(l, ref) == target_sym
	}
	return ref.name == target_name
}

@(private = "file", require_results)
_is_assign_to_ref_current :: proc(
	l: ^_React_Linter,
	expr: ast.Expr,
	target_sym: syntax.Symbol_Id,
	target_name: string,
) -> (^ast.Assignment_Expr, bool) {
	assign, ok := _unwrap_expr(expr).(^ast.Assignment_Expr)
	if !ok || assign == nil || assign.op != .Assign {
		return nil, false
	}
	sm, is_sm := assign.left.(^ast.Static_Member_Expr)
	if !is_sm || sm == nil || sm.property.name != "current" {
		return nil, false
	}
	obj_ref, is_ref := _unwrap_expr(sm.object).(^ast.Ident_Ref)
	if !is_ref || !_is_same_ref_ident(l, obj_ref, target_sym, target_name) {
		return nil, false
	}
	return assign, true
}

@(private = "file", require_results)
_stmt_assigns_ref_current :: proc(
	l: ^_React_Linter,
	stmt: ast.Stmt,
	target_sym: syntax.Symbol_Id,
	target_name: string,
) -> bool {
	if stmt == nil {
		return false
	}
	#partial switch s in stmt {
	case ^ast.Expr_Stmt:
		_, ok := _is_assign_to_ref_current(l, s.expression, target_sym, target_name)
		return ok
	case ^ast.Block_Stmt:
		if s == nil {
			return false
		}
		for sub in s.body {
			if es, is_es := sub.(^ast.Expr_Stmt); is_es && es != nil {
				if _, ok := _is_assign_to_ref_current(l, es.expression, target_sym, target_name); ok {
					return true
				}
			}
		}
	}
	return false
}

@(private = "file")
_visit_lazy_ref_if_stmt :: proc(
	l: ^_React_Linter,
	frame: ^_Fn_Frame,
	if_stmt: ^ast.If_Stmt,
	target_sym: syntax.Symbol_Id,
	target_name: string,
) {
	// Skip flagging `ref.current` in `if_stmt.test`, and skip flagging `ref.current = ...` LHS in consequent,
	// while still visiting RHS expressions and any other statements normally.
	frame.branch_depth += 1
	defer frame.branch_depth -= 1

	#partial switch c in if_stmt.consequent {
	case ^ast.Expr_Stmt:
		if assign, ok := _is_assign_to_ref_current(l, c.expression, target_sym, target_name); ok {
			_visit_expr(l, assign.right)
		} else {
			_visit_stmt(l, c)
		}
	case ^ast.Block_Stmt:
		if c != nil {
			for sub in c.body {
				if es, is_es := sub.(^ast.Expr_Stmt); is_es && es != nil {
					if assign, ok := _is_assign_to_ref_current(l, es.expression, target_sym, target_name); ok {
						_visit_expr(l, assign.right)
						continue
					}
				}
				_visit_stmt(l, sub)
			}
		}
	case:
		_visit_stmt(l, if_stmt.consequent)
	}

	_visit_stmt(l, if_stmt.alternate)
}

// =============================================================================
// X14813: react/no-unstable-default-props
// =============================================================================

@(private = "file")
_check_params_unstable_defaults :: proc(l: ^_React_Linter, params: ^ast.Formal_Parameters) {
	if params == nil || len(params.items) == 0 {
		return
	}
	// Only inspect parameter 0 (props object destructuring); do NOT flag outer `= {}` fallback on props itself.
	if obj_pat, ok := params.items[0].pattern.(^ast.Object_Pattern); ok && obj_pat != nil {
		_check_object_pattern_unstable_defaults(l, obj_pat)
	}
}

@(private = "file")
_check_object_pattern_unstable_defaults :: proc(l: ^_React_Linter, obj_pat: ^ast.Object_Pattern, depth: int = 0) {
	if obj_pat == nil || depth >= MAX_REACT_WALK_DEPTH {
		return
	}
	for &prop in obj_pat.properties {
		_check_binding_pattern_unstable_defaults(l, prop.value, depth + 1)
	}
}

@(private = "file")
_check_binding_pattern_unstable_defaults :: proc(l: ^_React_Linter, pat: ast.Binding_Pattern, depth: int = 0) {
	if pat == nil || depth >= MAX_REACT_WALK_DEPTH {
		return
	}
	#partial switch p in pat {
	case ^ast.Assignment_Pattern:
		if p == nil {
			return
		}
		if kind_label, unstable := _classify_unstable_default_expr(p.right); unstable {
			_emit_diag(
				l,
				.React_No_Unstable_Default_Props,
				ast.expr_span(p.right),
				expected = "module-scope constant or primitive default value",
				found    = kind_label,
				hint     = "hoist default objects, arrays, functions, or instances outside the component so references stay stable across renders",
			)
		}
		_check_binding_pattern_unstable_defaults(l, p.left, depth + 1)
	case ^ast.Object_Pattern:
		_check_object_pattern_unstable_defaults(l, p, depth + 1)
	case ^ast.Array_Pattern:
		if p != nil {
			for el in p.elements {
				if bp, ok := el.(ast.Binding_Pattern); ok {
					_check_binding_pattern_unstable_defaults(l, bp, depth + 1)
				}
			}
		}
	}
}

@(private = "file", require_results)
_classify_unstable_default_expr :: proc "contextless" (expr: ast.Expr) -> (string, bool) {
	unw := _unwrap_expr(expr)
	#partial switch e in unw {
	case ^ast.Object_Expr:
		return "object literal", true
	case ^ast.Array_Expr:
		return "array literal", true
	case ^ast.Arrow_Function_Expr:
		return "arrow function", true
	case ^ast.Function_Node:
		return "function expression", true
	case ^ast.RegExp_Literal:
		return "RegExp literal", true
	case ^ast.New_Expr:
		if e != nil {
			if id, ok := _unwrap_expr(e.callee).(^ast.Ident_Ref); ok && id != nil {
				switch id.name {
				case "Map", "Set", "Date", "RegExp", "WeakMap", "WeakSet", "Object", "Array":
					return id.name, true
				}
			}
		}
	}
	return "", false
}

// =============================================================================
// Per-Component Hook Binding Prescan & Component Classification Helpers
// =============================================================================

@(private = "file")
_prescan_hook_bindings_stmts :: proc(l: ^_React_Linter, stmts: []ast.Stmt, depth: int = 0) {
	if depth >= MAX_REACT_WALK_DEPTH {
		return
	}
	for stmt in stmts {
		_prescan_hook_bindings_stmt(l, stmt, depth + 1)
	}
}

@(private = "file")
_prescan_hook_bindings_stmt :: proc(l: ^_React_Linter, stmt: ast.Stmt, depth: int = 0) {
	if stmt == nil || depth >= MAX_REACT_WALK_DEPTH {
		return
	}
	#partial switch s in stmt {
	case ^ast.Variable_Declaration:
		if s == nil {
			return
		}
		for &vd in s.declarations {
			if vd.init == nil {
				continue
			}
			call, is_call := _unwrap_expr(vd.init).(^ast.Call_Expr)
			if !is_call || call == nil {
				continue
			}
			api, _, _, _ := _classify_call_callee(l, call.callee)
			#partial switch api {
			case .Use_State, .Use_Reducer:
				_record_array_elem_binding(l, vd.binding, 1, .State_Setter)
			case .Use_Transition, .Use_Action_State, .Use_Optimistic:
				_record_array_elem_binding(l, vd.binding, 1, .Stable_Dispatch)
			case .Use_Ref, .Create_Ref:
				if id, ok := vd.binding.(^ast.Binding_Ident); ok && id != nil {
					_, _ = append(&l.tracked_bindings, _Tracked_Binding{
						sym_id = id.symbol_id,
						name   = id.name,
						kind   = .Ref,
					})
				}
			case .Use_Effect_Event:
				if id, ok := vd.binding.(^ast.Binding_Ident); ok && id != nil {
					_, _ = append(&l.tracked_bindings, _Tracked_Binding{
						sym_id = id.symbol_id,
						name   = id.name,
						kind   = .Effect_Event,
					})
				}
			}
		}
	case ^ast.Block_Stmt:
		if s != nil {
			_prescan_hook_bindings_stmts(l, s.body, depth + 1)
		}
	case ^ast.If_Stmt:
		if s != nil {
			_prescan_hook_bindings_stmt(l, s.consequent, depth + 1)
			_prescan_hook_bindings_stmt(l, s.alternate, depth + 1)
		}
	case ^ast.Try_Stmt:
		if s != nil {
			if s.block != nil {
				_prescan_hook_bindings_stmts(l, s.block.body, depth + 1)
			}
			if s.handler != nil && s.handler.body != nil {
				_prescan_hook_bindings_stmts(l, s.handler.body.body, depth + 1)
			}
			if s.finalizer != nil {
				_prescan_hook_bindings_stmts(l, s.finalizer.body, depth + 1)
			}
		}
	}
}

@(private = "file")
_record_array_elem_binding :: proc(
	l: ^_React_Linter,
	pat: ast.Binding_Pattern,
	index: int,
	kind: _Tracked_Binding_Kind,
) {
	arr, ok := pat.(^ast.Array_Pattern)
	if !ok || arr == nil || index >= len(arr.elements) {
		return
	}
	elem_bp, is_bp := arr.elements[index].(ast.Binding_Pattern)
	if !is_bp || elem_bp == nil {
		return
	}
	if ap, is_ap := elem_bp.(^ast.Assignment_Pattern); is_ap && ap != nil {
		elem_bp = ap.left
	}
	if id, is_id := elem_bp.(^ast.Binding_Ident); is_id && id != nil {
		_, _ = append(&l.tracked_bindings, _Tracked_Binding{
			sym_id = id.symbol_id,
			name   = id.name,
			kind   = kind,
		})
	}
}

@(private = "file", require_results)
_classify_named_fn :: proc(
	l: ^_React_Linter,
	name: string,
	stmts: []ast.Stmt,
	expr: ast.Expr,
) -> _Fn_Context_Kind {
	if _is_hook_name(name) {
		return .Custom_Hook
	}
	if _is_component_name(name) && _fn_body_is_component(l, stmts, expr) {
		return .Component
	}
	return .Other
}

@(private = "file", require_results)
_classify_named_arrow :: proc(
	l: ^_React_Linter,
	name: string,
	arrow: ^ast.Arrow_Function_Expr,
) -> _Fn_Context_Kind {
	if _is_hook_name(name) {
		return .Custom_Hook
	}
	if _is_component_name(name) && _arrow_body_is_component(l, arrow) {
		return .Component
	}
	return .Other
}

@(private = "file", require_results)
_extract_props_ident :: proc "contextless" (
	params: ^ast.Formal_Parameters,
) -> (
	syntax.Symbol_Id,
	string,
) {
	if params == nil || len(params.items) == 0 {
		return syntax.SYMBOL_ID_NONE, ""
	}
	pat := params.items[0].pattern
	if ap, is_ap := pat.(^ast.Assignment_Pattern); is_ap && ap != nil {
		pat = ap.left
	}
	if id, ok := pat.(^ast.Binding_Ident); ok && id != nil {
		return id.symbol_id, id.name
	}
	return syntax.SYMBOL_ID_NONE, ""
}

@(private = "file", require_results)
_matches_props_param :: proc "contextless" (
	l: ^_React_Linter,
	frame: ^_Fn_Frame,
	ref: ^ast.Ident_Ref,
) -> bool {
	if frame == nil || ref == nil || len(frame.props_name) == 0 {
		return false
	}
	if l.sem != nil && !syntax.symbol_id_is_none(frame.props_sym) {
		return _resolve_ident_symbol(l, ref) == frame.props_sym
	}
	return ref.name == frame.props_name
}

@(private = "file", require_results)
_object_prop_static_name :: proc "contextless" (p: ^ast.Object_Property) -> string {
	if p == nil || (.Computed in p.flags) {
		return ""
	}
	if p.key == nil {
		return p.ident_key.name
	}
	if kn, ok := p.key.(^ast.Ident_Name); ok && kn != nil {
		return kn.name
	}
	return ""
}

@(private = "file", require_results)
_is_render_hook_call :: proc "contextless" (call: ^ast.Call_Expr) -> bool {
	if call == nil {
		return false
	}
	unw := _unwrap_expr(call.callee)
	#partial switch c in unw {
	case ^ast.Ident_Ref:
		return c != nil && c.name == "renderHook"
	case ^ast.Static_Member_Expr:
		return c != nil && c.property.name == "renderHook"
	}
	return false
}

@(private = "file", require_results)
_is_react_class_component :: proc(l: ^_React_Linter, cls: ^ast.Class_Node) -> bool {
	if cls == nil {
		return false
	}
	if cls.super_class != nil {
		unw := _unwrap_expr(cls.super_class)
		#partial switch s in unw {
		case ^ast.Ident_Ref:
			if s != nil && (s.name == "Component" || s.name == "PureComponent") {
				return true
			}
		case ^ast.Static_Member_Expr:
			if s != nil && (s.property.name == "Component" || s.property.name == "PureComponent") {
				return true
			}
		}
	}
	if cls.body != nil {
		for elem in cls.body.body {
			if m, ok := elem.(^ast.Method_Definition); ok && m != nil && m.value != nil && m.value.body != nil {
				if kn, is_kn := m.key.(^ast.Ident_Name); is_kn && kn != nil && kn.name == "render" {
					if _fn_body_is_component(l, m.value.body.statements, nil) {
						return true
					}
				}
			}
		}
	}
	return false
}

// Return true iff a function body returns JSX or directly invokes React hooks (without crossing nested functions).
@(private = "file", require_results)
_arrow_body_is_component :: proc(l: ^_React_Linter, arrow: ^ast.Arrow_Function_Expr) -> bool {
	if arrow == nil {
		return false
	}
	switch body in arrow.body {
	case ^ast.Function_Body:
		return body != nil && _fn_body_is_component(l, body.statements, nil)
	case ast.Expr:
		return _fn_body_is_component(l, nil, body)
	}
	return false
}

@(private = "file")
_Body_Signals :: struct {
	has_direct_jsx:   bool,
	has_value_return: bool,
}

@(private = "file", require_results)
_is_react_element_factory_call :: proc "contextless" (l: ^_React_Linter, call: ^ast.Call_Expr) -> bool {
	if call == nil {
		return false
	}
	callee := _unwrap_expr(call.callee)
	#partial switch c in callee {
	case ^ast.Ident_Ref:
		if c != nil {
			switch c.name {
			case "createElement", "cloneElement", "createPortal":
				return true
			}
		}
	case ^ast.Static_Member_Expr:
		if c != nil {
			switch c.property.name {
			case "createElement", "cloneElement":
				if obj, ok := _unwrap_expr(c.object).(^ast.Ident_Ref); ok && _is_react_namespace_ref(l, obj) {
					return true
				}
			case "createPortal":
				if obj, ok := _unwrap_expr(c.object).(^ast.Ident_Ref); ok && obj != nil {
					if _is_react_namespace_ref(l, obj) || obj.name == "ReactDOM" || obj.name == "ReactDom" {
						return true
					}
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
_fn_body_is_component :: proc(l: ^_React_Linter, stmts: []ast.Stmt, concise_expr: ast.Expr) -> bool {
	sig: _Body_Signals
	if concise_expr != nil {
		if _expr_returns_jsx_or_calls_hook(l, concise_expr, true, &sig, 0) {
			return true
		}
		return sig.has_direct_jsx
	}
	for stmt in stmts {
		if _stmt_returns_jsx_or_calls_hook(l, stmt, &sig, 0) {
			return true
		}
	}
	return sig.has_direct_jsx && sig.has_value_return
}

@(private = "file", require_results)
_stmt_returns_jsx_or_calls_hook :: proc(
	l: ^_React_Linter,
	stmt: ast.Stmt,
	sig: ^_Body_Signals,
	depth: int = 0,
) -> bool {
	if stmt == nil || depth >= MAX_REACT_WALK_DEPTH {
		return false
	}
	#partial switch s in stmt {
	case ^ast.Return_Stmt:
		if s != nil && s.argument != nil {
			sig.has_value_return = true
			return _expr_returns_jsx_or_calls_hook(l, s.argument, true, sig, depth + 1)
		}
	case ^ast.Expr_Stmt:
		return s != nil && _expr_returns_jsx_or_calls_hook(l, s.expression, false, sig, depth + 1)
	case ^ast.Variable_Declaration:
		if s != nil {
			for &vd in s.declarations {
				if vd.init != nil && _expr_returns_jsx_or_calls_hook(l, vd.init, false, sig, depth + 1) {
					return true
				}
			}
		}
	case ^ast.Block_Stmt:
		if s != nil {
			for sub in s.body {
				if _stmt_returns_jsx_or_calls_hook(l, sub, sig, depth + 1) {
					return true
				}
			}
		}
	case ^ast.If_Stmt:
		if s != nil {
			return _expr_returns_jsx_or_calls_hook(l, s.test, false, sig, depth + 1) ||
				_stmt_returns_jsx_or_calls_hook(l, s.consequent, sig, depth + 1) ||
				_stmt_returns_jsx_or_calls_hook(l, s.alternate, sig, depth + 1)
		}
	case ^ast.Switch_Stmt:
		if s != nil {
			for sc in s.cases {
				if sc != nil {
					for sub in sc.consequent {
						if _stmt_returns_jsx_or_calls_hook(l, sub, sig, depth + 1) {
							return true
						}
					}
				}
			}
		}
	case ^ast.Try_Stmt:
		if s != nil {
			if s.block != nil {
				for sub in s.block.body {
					if _stmt_returns_jsx_or_calls_hook(l, sub, sig, depth + 1) {
						return true
					}
				}
			}
			if s.handler != nil && s.handler.body != nil {
				for sub in s.handler.body.body {
					if _stmt_returns_jsx_or_calls_hook(l, sub, sig, depth + 1) {
						return true
					}
				}
			}
			if s.finalizer != nil {
				for sub in s.finalizer.body {
					if _stmt_returns_jsx_or_calls_hook(l, sub, sig, depth + 1) {
						return true
					}
				}
			}
		}
	case ^ast.For_Stmt:
		return s != nil && _stmt_returns_jsx_or_calls_hook(l, s.body, sig, depth + 1)
	case ^ast.For_In_Stmt:
		return s != nil && _stmt_returns_jsx_or_calls_hook(l, s.body, sig, depth + 1)
	case ^ast.For_Of_Stmt:
		return s != nil && _stmt_returns_jsx_or_calls_hook(l, s.body, sig, depth + 1)
	case ^ast.While_Stmt:
		return s != nil && _stmt_returns_jsx_or_calls_hook(l, s.body, sig, depth + 1)
	case ^ast.Do_While_Stmt:
		return s != nil && _stmt_returns_jsx_or_calls_hook(l, s.body, sig, depth + 1)
	case ^ast.Labeled_Stmt:
		return s != nil && _stmt_returns_jsx_or_calls_hook(l, s.body, sig, depth + 1)
	}
	return false
}

@(private = "file", require_results)
_expr_returns_jsx_or_calls_hook :: proc(
	l: ^_React_Linter,
	expr: ast.Expr,
	in_return: bool,
	sig: ^_Body_Signals,
	depth: int = 0,
) -> bool {
	if expr == nil || depth >= MAX_REACT_WALK_DEPTH {
		return false
	}
	unw := _unwrap_expr(expr)
	#partial switch e in unw {
	case ^ast.Jsx_Element, ^ast.Jsx_Fragment:
		sig.has_direct_jsx = true
		return in_return
	case ^ast.Call_Expr:
		if e == nil {
			return false
		}
		_, is_hook, _, _ := _classify_call_callee(l, e.callee)
		if is_hook {
			return true
		}
		if _is_react_element_factory_call(l, e) {
			sig.has_direct_jsx = true
			if in_return {
				return true
			}
		}
		if _expr_returns_jsx_or_calls_hook(l, e.callee, false, sig, depth + 1) {
			return true
		}
		for arg in e.arguments {
			if sp_el, is_sp := arg.(^ast.Spread_Element); is_sp {
				if sp_el != nil && _expr_returns_jsx_or_calls_hook(l, sp_el.argument, false, sig, depth + 1) {
					return true
				}
			} else if sub, ok := ast.argument_as_expr(arg); ok {
				if _expr_returns_jsx_or_calls_hook(l, sub, false, sig, depth + 1) {
					return true
				}
			}
		}
	case ^ast.Conditional_Expr:
		if e != nil {
			return _expr_returns_jsx_or_calls_hook(l, e.test, false, sig, depth + 1) ||
				_expr_returns_jsx_or_calls_hook(l, e.consequent, in_return, sig, depth + 1) ||
				_expr_returns_jsx_or_calls_hook(l, e.alternate, in_return, sig, depth + 1)
		}
	case ^ast.Logical_Expr:
		if e != nil {
			return _expr_returns_jsx_or_calls_hook(l, e.left, in_return, sig, depth + 1) ||
				_expr_returns_jsx_or_calls_hook(l, e.right, in_return, sig, depth + 1)
		}
	case ^ast.Static_Member_Expr:
		return e != nil && _expr_returns_jsx_or_calls_hook(l, e.object, false, sig, depth + 1)
	case ^ast.Computed_Member_Expr:
		return e != nil && (_expr_returns_jsx_or_calls_hook(l, e.object, false, sig, depth + 1) || _expr_returns_jsx_or_calls_hook(l, e.expression, false, sig, depth + 1))
	case ^ast.Unary_Expr:
		return e != nil && _expr_returns_jsx_or_calls_hook(l, e.argument, false, sig, depth + 1)
	case ^ast.Binary_Expr:
		return e != nil && (_expr_returns_jsx_or_calls_hook(l, e.left, false, sig, depth + 1) || _expr_returns_jsx_or_calls_hook(l, e.right, false, sig, depth + 1))
	case ^ast.Assignment_Expr:
		return e != nil && _expr_returns_jsx_or_calls_hook(l, e.right, false, sig, depth + 1)
	case ^ast.Chain_Expr:
		if e != nil {
			switch ce in e.expression {
			case ^ast.Call_Expr:
				return _expr_returns_jsx_or_calls_hook(l, ce, in_return, sig, depth + 1)
			case ^ast.Static_Member_Expr:
				return ce != nil && _expr_returns_jsx_or_calls_hook(l, ce.object, false, sig, depth + 1)
			case ^ast.Computed_Member_Expr:
				return ce != nil && (_expr_returns_jsx_or_calls_hook(l, ce.object, false, sig, depth + 1) || _expr_returns_jsx_or_calls_hook(l, ce.expression, false, sig, depth + 1))
			case ^ast.Private_Field_Expr:
				return ce != nil && _expr_returns_jsx_or_calls_hook(l, ce.object, false, sig, depth + 1)
			case ^ast.Ts_Non_Null_Expr:
				return ce != nil && _expr_returns_jsx_or_calls_hook(l, ce.expression, false, sig, depth + 1)
			}
		}
	case ^ast.Array_Expr:
		if e != nil {
			for el in e.elements {
				if sp_el, is_sp := el.(^ast.Spread_Element); is_sp {
					if sp_el != nil && _expr_returns_jsx_or_calls_hook(l, sp_el.argument, false, sig, depth + 1) {
						return true
					}
				} else if sub, ok := ast.array_elem_as_expr(el); ok {
					if _expr_returns_jsx_or_calls_hook(l, sub, in_return, sig, depth + 1) {
						return true
					}
				}
			}
		}
	case ^ast.Object_Expr:
		if e != nil {
			for prop in e.properties {
				switch p in prop {
				case ^ast.Spread_Element:
					if p != nil && _expr_returns_jsx_or_calls_hook(l, p.argument, false, sig, depth + 1) {
						return true
					}
				case ^ast.Object_Property:
					if p != nil {
						if .Computed in p.flags && p.key != nil {
							if ke, ok := ast.property_key_as_expr(p.key); ok {
								if _expr_returns_jsx_or_calls_hook(l, ke, false, sig, depth + 1) {
									return true
								}
							}
						}
						if _expr_returns_jsx_or_calls_hook(l, p.value, false, sig, depth + 1) {
							return true
						}
					}
				case ^ast.Object_Method_Property:
					if p != nil && (.Computed in p.flags) && p.key != nil {
						if ke, ok := ast.property_key_as_expr(p.key); ok {
							if _expr_returns_jsx_or_calls_hook(l, ke, false, sig, depth + 1) {
								return true
							}
						}
					}
				}
			}
		}
	case ^ast.Sequence_Expr:
		if e != nil && len(e.expressions) > 0 {
			return _expr_returns_jsx_or_calls_hook(l, e.expressions[len(e.expressions) - 1], in_return, sig, depth + 1)
		}
	}
	return false
}

// Return true iff `stmt` contains a `return` or uncaught `throw` belonging to the current function (never crossing nested functions).
@(private = "file", require_results)
_stmt_may_exit_fn :: proc(stmt: ast.Stmt, throws_caught: bool = false, depth: int = 0) -> bool {
	if stmt == nil || depth >= MAX_REACT_WALK_DEPTH {
		return false
	}
	#partial switch s in stmt {
	case ^ast.Return_Stmt:
		return true
	case ^ast.Throw_Stmt:
		return !throws_caught
	case ^ast.Block_Stmt:
		if s != nil {
			for sub in s.body {
				if _stmt_may_exit_fn(sub, throws_caught, depth + 1) {
					return true
				}
			}
		}
	case ^ast.If_Stmt:
		if s != nil {
			return _stmt_may_exit_fn(s.consequent, throws_caught, depth + 1) ||
				_stmt_may_exit_fn(s.alternate, throws_caught, depth + 1)
		}
	case ^ast.Switch_Stmt:
		if s != nil {
			for sc in s.cases {
				if sc != nil {
					for sub in sc.consequent {
						if _stmt_may_exit_fn(sub, throws_caught, depth + 1) {
							return true
						}
					}
				}
			}
		}
	case ^ast.Try_Stmt:
		if s != nil {
			block_throws_caught := throws_caught || (s.handler != nil)
			if s.block != nil && _stmts_may_exit_fn(s.block.body, block_throws_caught, depth + 1) {
				return true
			}
			if s.handler != nil && s.handler.body != nil && _stmts_may_exit_fn(s.handler.body.body, throws_caught, depth + 1) {
				return true
			}
			if s.finalizer != nil && _stmts_may_exit_fn(s.finalizer.body, throws_caught, depth + 1) {
				return true
			}
		}
	case ^ast.For_Stmt:
		return s != nil && _stmt_may_exit_fn(s.body, throws_caught, depth + 1)
	case ^ast.For_In_Stmt:
		return s != nil && _stmt_may_exit_fn(s.body, throws_caught, depth + 1)
	case ^ast.For_Of_Stmt:
		return s != nil && _stmt_may_exit_fn(s.body, throws_caught, depth + 1)
	case ^ast.While_Stmt:
		return s != nil && _stmt_may_exit_fn(s.body, throws_caught, depth + 1)
	case ^ast.Do_While_Stmt:
		return s != nil && _stmt_may_exit_fn(s.body, throws_caught, depth + 1)
	case ^ast.Labeled_Stmt:
		return s != nil && _stmt_may_exit_fn(s.body, throws_caught, depth + 1)
	case ^ast.With_Stmt:
		return s != nil && _stmt_may_exit_fn(s.body, throws_caught, depth + 1)
	}
	return false
}

@(private = "file", require_results)
_stmts_may_exit_fn :: proc(stmts: []ast.Stmt, throws_caught: bool = false, depth: int = 0) -> bool {
	if depth >= MAX_REACT_WALK_DEPTH {
		return false
	}
	for sub in stmts {
		if _stmt_may_exit_fn(sub, throws_caught, depth + 1) {
			return true
		}
	}
	return false
}

// Helper for static string literal extraction used by computed member checks.
@(private = "package", require_results)
_static_string_expr :: proc "contextless" (e: ast.Expr) -> (string, bool) {
	unw := _unwrap_expr(e)
	#partial switch v in unw {
	case ^ast.String_Literal:
		return _string_lit_value(v)
	case ^ast.Template_Literal:
		if v == nil || len(v.expressions) != 0 || len(v.quasis) != 1 {
			return "", false
		}
		q := &v.quasis[0]
		if .Cooked_Invalid in q.flags || .Has_Lone_Surrogate in q.flags {
			return "", false
		}
		return str.js_str_as_utf8(q.cooked)
	}
	return "", false
}
