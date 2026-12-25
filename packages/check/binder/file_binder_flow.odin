#+vet explicit-allocators
package binder

import "base:intrinsics"
import "mimir:ast"
import "mimir:diag"
import "mimir:str"
import "mimir:syntax"

// =============================================================================
// Directives & Statements
// =============================================================================

@(private = "package")
_bind_directive :: proc "contextless" (b: ^File_Binder, d: ^ast.Directive, parent_id: syntax.Node_Id) {
	if d == nil {
		return
	}
	_record_node(b, d.id, d, parent_id)
	if d.expression != nil {
		_record_node(b, d.expression.id, d.expression, d.id)
	}
}

@(private = "package")
_bind_stmt_list :: proc(b: ^File_Binder, stmts: []ast.Stmt, parent_id: syntax.Node_Id) {
	if len(stmts) == 0 {
		return
	}
	check_overloads := !b.is_declaration_file && !b.in_ambient
	has_bodyless_fn := false
	has_export_assign := false
	for stmt in stmts {
		#partial switch s in stmt {
		case ^ast.Function_Node:
			if check_overloads && s != nil && s.body == nil && (.Declare not_in s.flags) {
				has_bodyless_fn = true
			}
		case ^ast.Export_Declaration:
			if check_overloads && s != nil {
				if f, ok := s.declaration.(^ast.Function_Node); ok && f != nil && f.body == nil && (.Declare not_in f.flags) {
					has_bodyless_fn = true
				}
			}
		case ^ast.Export_Default_Declaration:
			if check_overloads && s != nil {
				if f, ok := s.declaration.(^ast.Function_Node); ok && f != nil && f.body == nil && (.Declare not_in f.flags) {
					has_bodyless_fn = true
				}
			}
		case ^ast.Ts_Export_Assignment:
			if s != nil {
				has_export_assign = true
			}
		}
		_bind_stmt(b, stmt, parent_id)
	}
	if intrinsics.unlikely(has_bodyless_fn) {
		_check_stmt_list_overloads(b, stmts)
	}
	if intrinsics.unlikely(has_export_assign) {
		if parent_id == b.program.id || (int(parent_id) < len(b.nodes) && _is_ts_module_block_node(b.nodes[parent_id])) {
			_check_export_assignment_conflict(b, stmts)
		}
	}
}

@(private = "package")
_bind_stmt :: proc(b: ^File_Binder, stmt: ast.Stmt, parent_id: syntax.Node_Id) {
	if stmt == nil {
		return
	}
	switch s in stmt {
	case ^ast.Invalid_Stmt:
		if s != nil {
			_record_node(b, s.id, s, parent_id)
		}
	case ^ast.Block_Stmt:
		if b.in_ambient && !b.is_declaration_file && s != nil {
			_emit_binder_error(b, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, s.span, "statement_in_ambient_context")
		}
		_bind_block_stmt(b, s, parent_id, true)
	case ^ast.Empty_Stmt:
		if s != nil {
			_record_node(b, s.id, s, parent_id)
			if b.in_ambient && !b.is_declaration_file {
				_emit_binder_error(b, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, s.span, "statement_in_ambient_context")
			}
		}
	case ^ast.Expr_Stmt:
		if b.in_ambient && !b.is_declaration_file && s != nil {
			_emit_binder_error(b, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, s.span, "statement_in_ambient_context")
		}
		_bind_expr_stmt(b, s, parent_id)
	case ^ast.If_Stmt:
		if b.in_ambient && !b.is_declaration_file && s != nil {
			_emit_binder_error(b, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, s.span, "statement_in_ambient_context")
		}
		_bind_if_stmt(b, s, parent_id)
	case ^ast.Do_While_Stmt:
		if b.in_ambient && !b.is_declaration_file && s != nil {
			_emit_binder_error(b, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, s.span, "statement_in_ambient_context")
		}
		_bind_do_while_stmt(b, s, parent_id)
	case ^ast.While_Stmt:
		if b.in_ambient && !b.is_declaration_file && s != nil {
			_emit_binder_error(b, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, s.span, "statement_in_ambient_context")
		}
		_bind_while_stmt(b, s, parent_id)
	case ^ast.For_Stmt:
		if b.in_ambient && !b.is_declaration_file && s != nil {
			_emit_binder_error(b, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, s.span, "statement_in_ambient_context")
		}
		_bind_for_stmt(b, s, parent_id)
	case ^ast.For_In_Stmt:
		if b.in_ambient && !b.is_declaration_file && s != nil {
			_emit_binder_error(b, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, s.span, "statement_in_ambient_context")
		}
		_bind_for_in_stmt(b, s, parent_id)
	case ^ast.For_Of_Stmt:
		if b.in_ambient && !b.is_declaration_file && s != nil {
			_emit_binder_error(b, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, s.span, "statement_in_ambient_context")
		}
		_bind_for_of_stmt(b, s, parent_id)
	case ^ast.Continue_Stmt:
		if b.in_ambient && !b.is_declaration_file && s != nil {
			_emit_binder_error(b, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, s.span, "statement_in_ambient_context")
		}
		_bind_continue_stmt(b, s, parent_id)
	case ^ast.Break_Stmt:
		if b.in_ambient && !b.is_declaration_file && s != nil {
			_emit_binder_error(b, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, s.span, "statement_in_ambient_context")
		}
		_bind_break_stmt(b, s, parent_id)
	case ^ast.Return_Stmt:
		if b.in_ambient && !b.is_declaration_file && s != nil {
			_emit_binder_error(b, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, s.span, "statement_in_ambient_context")
		}
		_bind_return_stmt(b, s, parent_id)
	case ^ast.With_Stmt:
		if b.in_ambient && !b.is_declaration_file && s != nil {
			_emit_binder_error(b, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, s.span, "statement_in_ambient_context")
		}
		_bind_with_stmt(b, s, parent_id)
	case ^ast.Switch_Stmt:
		if b.in_ambient && !b.is_declaration_file && s != nil {
			_emit_binder_error(b, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, s.span, "statement_in_ambient_context")
		}
		_bind_switch_stmt(b, s, parent_id)
	case ^ast.Labeled_Stmt:
		if b.in_ambient && !b.is_declaration_file && s != nil {
			_emit_binder_error(b, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, s.span, "statement_in_ambient_context")
		}
		_bind_labeled_stmt(b, s, parent_id)
	case ^ast.Throw_Stmt:
		if b.in_ambient && !b.is_declaration_file && s != nil {
			_emit_binder_error(b, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, s.span, "statement_in_ambient_context")
		}
		_bind_throw_stmt(b, s, parent_id)
	case ^ast.Try_Stmt:
		if b.in_ambient && !b.is_declaration_file && s != nil {
			_emit_binder_error(b, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, s.span, "statement_in_ambient_context")
		}
		_bind_try_stmt(b, s, parent_id)
	case ^ast.Debugger_Stmt:
		if s != nil {
			_record_node(b, s.id, s, parent_id)
			if b.in_ambient && !b.is_declaration_file {
				_emit_binder_error(b, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, s.span, "statement_in_ambient_context")
			}
		}
	case ^ast.Variable_Declaration:
		_bind_var_decl(b, s, parent_id)
	case ^ast.Function_Node:
		_bind_function_decl(b, s, parent_id)
	case ^ast.Class_Node:
		_bind_class(b, s, parent_id, true)
	case ^ast.Ts_Enum_Declaration:
		_bind_enum_decl(b, s, parent_id)
	case ^ast.Ts_Type_Alias_Declaration:
		_bind_type_alias_decl(b, s, parent_id)
	case ^ast.Ts_Interface_Declaration:
		_bind_interface_decl(b, s, parent_id)
	case ^ast.Ts_Module_Declaration:
		_bind_module_decl(b, s, parent_id)
	case ^ast.Ts_Import_Equals_Declaration:
		_bind_import_equals_decl(b, s, parent_id)
	case ^ast.Import_Declaration:
		_bind_import_decl(b, s, parent_id)
	case ^ast.Export_Declaration:
		_bind_export_decl(b, s, parent_id)
	case ^ast.Export_Named_Declaration:
		_bind_export_named_decl(b, s, parent_id)
	case ^ast.Export_From_Declaration:
		_bind_export_from_decl(b, s, parent_id)
	case ^ast.Export_Default_Declaration:
		_bind_export_default_decl(b, s, parent_id)
	case ^ast.Export_All_Declaration:
		_bind_export_all_decl(b, s, parent_id)
	case ^ast.Ts_Export_Assignment:
		_bind_export_assignment(b, s, parent_id)
	case ^ast.Ts_Namespace_Export_Declaration:
		_bind_namespace_export_decl(b, s, parent_id)
	}
}

@(private = "file")
_bind_block_stmt :: proc(b: ^File_Binder, s: ^ast.Block_Stmt, parent_id: syntax.Node_Id, new_scope: bool) {
	if s == nil {
		return
	}
	if !new_scope {
		_record_node(b, s.id, s, parent_id)
		_bind_stmt_list(b, s.body, s.id)
		return
	}
	save_scope := _push_scope(b, s.id)
	_record_node(b, s.id, s, parent_id)
	save_block := b.block_container
	save_exp_ctx := b.in_export_context
	b.block_container = s.id
	b.in_export_context = false
	_bind_stmt_list(b, s.body, s.id)
	b.block_container = save_block
	b.in_export_context = save_exp_ctx
	b.current_scope = save_scope
}

@(private = "file")
_bind_expr_stmt :: proc(b: ^File_Binder, s: ^ast.Expr_Stmt, parent_id: syntax.Node_Id) {
	if s == nil {
		return
	}
	_record_node(b, s.id, s, parent_id)
	_bind_expr(b, s.expression, s.id)
	_maybe_bind_call_flow(b, s.expression)
}

@(private = "file")
_maybe_bind_call_flow :: #force_inline proc "contextless" (b: ^File_Binder, expr: ast.Expr) {
	if b.is_declaration_file {
		return
	}
	if call, ok := expr.(^ast.Call_Expr); ok && call != nil {
		if _, is_super := call.callee.(^ast.Super_Expr); !is_super && is_dotted_callee(call.callee) {
			b.fb.current_flow = flow_create_call(&b.fb, b.fb.current_flow, call.id)
		}
	}
}

@(private = "file")
_bind_if_stmt :: proc(b: ^File_Binder, s: ^ast.If_Stmt, parent_id: syntax.Node_Id) {
	if s == nil {
		return
	}
	_record_node(b, s.id, s, parent_id)
	if b.is_declaration_file || flow_is_unreachable(&b.fb, b.fb.current_flow) {
		_bind_expr(b, s.test, s.id)
		_bind_stmt(b, s.consequent, s.id)
		_bind_stmt(b, s.alternate, s.id)
		return
	}
	then_label := flow_create_branch_label(&b.fb)
	else_label := flow_create_branch_label(&b.fb)
	post_if_label := flow_create_branch_label(&b.fb)

	_bind_condition(b, s.test, s.id, then_label, else_label)

	b.fb.current_flow = flow_finish_label(&b.fb, then_label)
	_bind_stmt(b, s.consequent, s.id)
	flow_add_antecedent(&b.fb, post_if_label, b.fb.current_flow)

	b.fb.current_flow = flow_finish_label(&b.fb, else_label)
	_bind_stmt(b, s.alternate, s.id)
	flow_add_antecedent(&b.fb, post_if_label, b.fb.current_flow)

	b.fb.current_flow = flow_finish_label(&b.fb, post_if_label)
}

@(private = "file")
_bind_while_stmt :: #force_no_inline proc(b: ^File_Binder, s: ^ast.While_Stmt, parent_id: syntax.Node_Id) {
	if s == nil {
		return
	}
	_record_node(b, s.id, s, parent_id)
	if b.is_declaration_file || flow_is_unreachable(&b.fb, b.fb.current_flow) {
		_bind_expr(b, s.test, s.id)
		b.iter_depth += 1
		_bind_stmt(b, s.body, s.id)
		b.iter_depth -= 1
		return
	}
	pre_while := flow_create_loop_label(&b.fb)
	flow_set_labeled_continue_target(&b.fb, s.id, b.parents, b.nodes, pre_while)
	pre_body := flow_create_branch_label(&b.fb)
	post_while := flow_create_branch_label(&b.fb)

	flow_add_antecedent(&b.fb, pre_while, b.fb.current_flow)
	b.fb.current_flow = pre_while
	_bind_condition(b, s.test, s.id, pre_body, post_while)

	b.fb.current_flow = flow_finish_label(&b.fb, pre_body)
	save_break := b.fb.break_target
	save_cont := b.fb.continue_target
	b.fb.break_target = post_while
	b.fb.continue_target = pre_while
	b.iter_depth += 1
	_bind_stmt(b, s.body, s.id)
	b.iter_depth -= 1
	b.fb.break_target = save_break
	b.fb.continue_target = save_cont

	flow_add_antecedent(&b.fb, pre_while, b.fb.current_flow)
	b.fb.current_flow = flow_finish_label(&b.fb, post_while)
}

@(private = "file")
_bind_do_while_stmt :: #force_no_inline proc(b: ^File_Binder, s: ^ast.Do_While_Stmt, parent_id: syntax.Node_Id) {
	if s == nil {
		return
	}
	_record_node(b, s.id, s, parent_id)
	if b.is_declaration_file || flow_is_unreachable(&b.fb, b.fb.current_flow) {
		b.iter_depth += 1
		_bind_stmt(b, s.body, s.id)
		b.iter_depth -= 1
		_bind_expr(b, s.test, s.id)
		return
	}
	pre_do := flow_create_loop_label(&b.fb)
	pre_cond := flow_create_branch_label(&b.fb)
	flow_set_labeled_continue_target(&b.fb, s.id, b.parents, b.nodes, pre_cond)
	post_do := flow_create_branch_label(&b.fb)

	flow_add_antecedent(&b.fb, pre_do, b.fb.current_flow)
	b.fb.current_flow = pre_do

	save_break := b.fb.break_target
	save_cont := b.fb.continue_target
	b.fb.break_target = post_do
	b.fb.continue_target = pre_cond
	b.iter_depth += 1
	_bind_stmt(b, s.body, s.id)
	b.iter_depth -= 1
	b.fb.break_target = save_break
	b.fb.continue_target = save_cont

	flow_add_antecedent(&b.fb, pre_cond, b.fb.current_flow)
	b.fb.current_flow = flow_finish_label(&b.fb, pre_cond)
	_bind_condition(b, s.test, s.id, pre_do, post_do)
	b.fb.current_flow = flow_finish_label(&b.fb, post_do)
}

@(private = "file")
_bind_for_stmt :: #force_no_inline proc(b: ^File_Binder, s: ^ast.For_Stmt, parent_id: syntax.Node_Id) {
	if s == nil {
		return
	}
	save_scope := _push_scope(b, s.id)
	_record_node(b, s.id, s, parent_id)
	save_block := b.block_container
	save_exp_ctx := b.in_export_context
	b.block_container = s.id
	b.in_export_context = false
	defer {
		b.block_container = save_block
		b.in_export_context = save_exp_ctx
		b.current_scope = save_scope
	}

	switch init in s.init {
	case ^ast.Variable_Declaration:
		_bind_var_decl(b, init, s.id)
	case ast.Expr:
		_bind_expr(b, init, s.id)
	}

	if b.is_declaration_file || flow_is_unreachable(&b.fb, b.fb.current_flow) {
		_bind_expr(b, s.test, s.id)
		b.iter_depth += 1
		_bind_stmt(b, s.body, s.id)
		b.iter_depth -= 1
		_bind_expr(b, s.update, s.id)
		return
	}

	pre_loop := flow_create_loop_label(&b.fb)
	flow_set_labeled_continue_target(&b.fb, s.id, b.parents, b.nodes, pre_loop)
	pre_body := flow_create_branch_label(&b.fb)
	pre_update := flow_create_branch_label(&b.fb)
	post_loop := flow_create_branch_label(&b.fb)

	flow_add_antecedent(&b.fb, pre_loop, b.fb.current_flow)
	b.fb.current_flow = pre_loop
	_bind_condition(b, s.test, s.id, pre_body, post_loop)

	b.fb.current_flow = flow_finish_label(&b.fb, pre_body)
	save_break := b.fb.break_target
	save_cont := b.fb.continue_target
	b.fb.break_target = post_loop
	b.fb.continue_target = pre_update
	b.iter_depth += 1
	_bind_stmt(b, s.body, s.id)
	b.iter_depth -= 1
	b.fb.break_target = save_break
	b.fb.continue_target = save_cont

	flow_add_antecedent(&b.fb, pre_update, b.fb.current_flow)
	b.fb.current_flow = flow_finish_label(&b.fb, pre_update)
	_bind_expr(b, s.update, s.id)
	flow_add_antecedent(&b.fb, pre_loop, b.fb.current_flow)
	b.fb.current_flow = flow_finish_label(&b.fb, post_loop)
}

@(private = "file")
_bind_for_in_stmt :: #force_no_inline proc(b: ^File_Binder, s: ^ast.For_In_Stmt, parent_id: syntax.Node_Id) {
	if s == nil {
		return
	}
	save_scope := _push_scope(b, s.id)
	_record_node(b, s.id, s, parent_id)
	_bind_for_in_or_of_common(b, s.id, s.left, s.right, s.body)
	b.current_scope = save_scope
}

@(private = "file")
_bind_for_of_stmt :: #force_no_inline proc(b: ^File_Binder, s: ^ast.For_Of_Stmt, parent_id: syntax.Node_Id) {
	if s == nil {
		return
	}
	save_scope := _push_scope(b, s.id)
	_record_node(b, s.id, s, parent_id)
	_bind_for_in_or_of_common(b, s.id, s.left, s.right, s.body)
	b.current_scope = save_scope
}

@(private = "file")
_bind_for_in_or_of_common :: #force_no_inline proc(
	b: ^File_Binder,
	stmt_id: syntax.Node_Id,
	left: ast.For_Left,
	right: ast.Expr,
	body: ast.Stmt,
) {
	save_block := b.block_container
	save_exp_ctx := b.in_export_context
	b.block_container = stmt_id
	b.in_export_context = false
	defer {
		b.block_container = save_block
		b.in_export_context = save_exp_ctx
	}

	_bind_expr(b, right, stmt_id)

	if b.is_declaration_file || flow_is_unreachable(&b.fb, b.fb.current_flow) {
		switch l in left {
		case ^ast.Variable_Declaration:
			save_for := b.in_for_in_or_of
			b.in_for_in_or_of = true
			_bind_var_decl(b, l, stmt_id)
			b.in_for_in_or_of = save_for
		case ast.Assign_Target:
			_check_assign_target_strict_eval(b, l)
			_bind_assign_target(b, l, stmt_id)
		}
		b.iter_depth += 1
		_bind_stmt(b, body, stmt_id)
		b.iter_depth -= 1
		return
	}

	pre_loop := flow_create_loop_label(&b.fb)
	flow_set_labeled_continue_target(&b.fb, stmt_id, b.parents, b.nodes, pre_loop)
	post_loop := flow_create_branch_label(&b.fb)

	flow_add_antecedent(&b.fb, pre_loop, b.fb.current_flow)
	b.fb.current_flow = pre_loop
	flow_add_antecedent(&b.fb, post_loop, b.fb.current_flow)

	switch l in left {
	case ^ast.Variable_Declaration:
		save_for := b.in_for_in_or_of
		b.in_for_in_or_of = true
		_bind_var_decl(b, l, stmt_id)
		b.in_for_in_or_of = save_for
	case ast.Assign_Target:
		_check_assign_target_strict_eval(b, l)
		_bind_assign_target(b, l, stmt_id)
		_bind_assign_target_flow(b, l)
	}

	save_break := b.fb.break_target
	save_cont := b.fb.continue_target
	b.fb.break_target = post_loop
	b.fb.continue_target = pre_loop
	b.iter_depth += 1
	_bind_stmt(b, body, stmt_id)
	b.iter_depth -= 1
	b.fb.break_target = save_break
	b.fb.continue_target = save_cont

	flow_add_antecedent(&b.fb, pre_loop, b.fb.current_flow)
	b.fb.current_flow = flow_finish_label(&b.fb, post_loop)
}

@(private = "file")
_bind_return_stmt :: proc(b: ^File_Binder, s: ^ast.Return_Stmt, parent_id: syntax.Node_Id) {
	if s == nil {
		return
	}
	_record_node(b, s.id, s, parent_id)
	_bind_expr(b, s.argument, s.id)
	if b.is_declaration_file {
		return
	}
	_set_node_flow(b, s.id, b.fb.current_flow)
	if b.fb.return_target != FLOW_ID_NONE {
		flow_add_antecedent(&b.fb, b.fb.return_target, b.fb.current_flow)
	}
	b.fb.current_flow = b.fb.unreachable_flow
	b.fb.has_flow_effects = true
}

@(private = "file")
_bind_throw_stmt :: proc(b: ^File_Binder, s: ^ast.Throw_Stmt, parent_id: syntax.Node_Id) {
	if s == nil {
		return
	}
	_record_node(b, s.id, s, parent_id)
	_bind_expr(b, s.argument, s.id)
	if b.is_declaration_file {
		return
	}
	_set_node_flow(b, s.id, b.fb.current_flow)
	b.fb.current_flow = b.fb.unreachable_flow
	b.fb.has_flow_effects = true
}

@(private = "file")
_bind_break_stmt :: proc(b: ^File_Binder, s: ^ast.Break_Stmt, parent_id: syntax.Node_Id) {
	if s == nil {
		return
	}
	_record_node(b, s.id, s, parent_id)
	if b.is_declaration_file {
		if s.label != nil {
			_record_node(b, s.label.id, s.label, s.id)
		}
		return
	}
	_set_node_flow(b, s.id, b.fb.current_flow)
	target := b.fb.break_target
	if s.label != nil {
		_record_node(b, s.label.id, s.label, s.id)
		_check_strict_reserved_word(b, s.label.name, s.label.span)
		if !b.in_ambient {
			_check_labeled_jump_target(b, s.label.name, s.label.span, false)
		}
		if active := flow_find_active_label(&b.fb, s.label.name); active != nil {
			active.referenced = true
			target = active.break_target
		} else {
			target = FLOW_ID_NONE
		}
	} else if !b.in_ambient && b.iter_depth == 0 && b.switch_depth == 0 {
		_emit_binder_error(b, diag.DIAG_S_INVALID_BREAK_CONTINUE, s.span, "invalid_break", "break")
	}
	if target != FLOW_ID_NONE {
		flow_add_antecedent(&b.fb, target, b.fb.current_flow)
		b.fb.current_flow = b.fb.unreachable_flow
		b.fb.has_flow_effects = true
	}
}

@(private = "file")
_bind_continue_stmt :: proc(b: ^File_Binder, s: ^ast.Continue_Stmt, parent_id: syntax.Node_Id) {
	if s == nil {
		return
	}
	_record_node(b, s.id, s, parent_id)
	if b.is_declaration_file {
		if s.label != nil {
			_record_node(b, s.label.id, s.label, s.id)
		}
		return
	}
	_set_node_flow(b, s.id, b.fb.current_flow)
	target := b.fb.continue_target
	if s.label != nil {
		_record_node(b, s.label.id, s.label, s.id)
		_check_strict_reserved_word(b, s.label.name, s.label.span)
		if !b.in_ambient {
			_check_labeled_jump_target(b, s.label.name, s.label.span, true)
		}
		if active := flow_find_active_label(&b.fb, s.label.name); active != nil {
			active.referenced = true
			target = active.continue_target
		} else {
			target = FLOW_ID_NONE
		}
	} else if !b.in_ambient && b.iter_depth == 0 {
		_emit_binder_error(b, diag.DIAG_S_INVALID_BREAK_CONTINUE, s.span, "invalid_continue", "continue")
	}
	if target != FLOW_ID_NONE {
		flow_add_antecedent(&b.fb, target, b.fb.current_flow)
		b.fb.current_flow = b.fb.unreachable_flow
		b.fb.has_flow_effects = true
	}
}

@(private = "file")
_bind_with_stmt :: #force_no_inline proc(b: ^File_Binder, s: ^ast.With_Stmt, parent_id: syntax.Node_Id) {
	if s == nil {
		return
	}
	if b.is_ts && !b.is_declaration_file && !b.in_ambient {
		_emit_binder_error(b, diag.DIAG_S_STRICT_MODE_ASSIGN, s.span, "with_statement_disallowed")
	}
	save_scope := _push_scope(b, s.id)
	_record_node(b, s.id, s, parent_id)
	_bind_expr(b, s.object, s.id)
	save_block := b.block_container
	b.block_container = s.id
	_bind_stmt(b, s.body, s.id)
	b.block_container = save_block
	b.current_scope = save_scope
}

@(private = "file")
_bind_labeled_stmt :: #force_no_inline proc(b: ^File_Binder, s: ^ast.Labeled_Stmt, parent_id: syntax.Node_Id) {
	if s == nil {
		return
	}
	_record_node(b, s.id, s, parent_id)
	if b.is_declaration_file {
		if s.label != nil {
			_record_node(b, s.label.id, s.label, s.id)
		}
		_bind_stmt(b, s.body, s.id)
		return
	}
	post_label := flow_create_branch_label(&b.fb)
	label_name := ""
	label_atom := str.ATOM_EMPTY
	label_span := s.span
	if s.label != nil {
		_record_node(b, s.label.id, s.label, s.id)
		label_name = s.label.name
		label_span = s.label.span
		_check_strict_reserved_word(b, label_name, label_span)
		if !b.in_ambient {
			label_atom = _intern_copy(b, label_name)
			// TS1114: duplicate label in same jump boundary.
			for i := len(b.label_stack) - 1; i >= b.jump_boundary; i -= 1 {
				if b.label_stack[i].name == label_atom {
					_emit_binder_error(b, diag.DIAG_S_INVALID_LABEL, label_span, "duplicate_label", label_name)
					break
				}
			}
			// TS1344: a label is not allowed on declaration/variable statements.
			if _stmt_forbids_label(s.body, b.in_strict) {
				_emit_binder_error(b, diag.DIAG_S_INVALID_LABEL, label_span, "label_not_allowed", label_name)
			}
		}
	}
	pushed_label := false
	if !b.in_ambient && label_atom != str.ATOM_EMPTY && len(b.label_stack) < cap(b.label_stack) {
		append(&b.label_stack, Binder_Label_Entry{
			name         = label_atom,
			span         = label_span,
			is_iteration = _stmt_is_labeled_iteration(s.body),
		})
		pushed_label = true
	}
	flow_push_active_label(&b.fb, label_name, post_label)
	_bind_stmt(b, s.body, s.id)
	flow_pop_active_label(&b.fb)
	if pushed_label {
		_ = pop(&b.label_stack)
	}
	flow_add_antecedent(&b.fb, post_label, b.fb.current_flow)
	b.fb.current_flow = flow_finish_label(&b.fb, post_label)
}

@(private = "file")
_bind_switch_stmt :: #force_no_inline proc(b: ^File_Binder, s: ^ast.Switch_Stmt, parent_id: syntax.Node_Id) {
	if s == nil {
		return
	}
	save_scope := _push_scope(b, s.id)
	_record_node(b, s.id, s, parent_id)
	save_block := b.block_container
	save_exp_ctx := b.in_export_context
	b.block_container = s.id
	b.in_export_context = false
	defer {
		b.block_container = save_block
		b.in_export_context = save_exp_ctx
		b.current_scope = save_scope
	}

	if b.is_declaration_file {
		_bind_expr(b, s.discriminant, s.id)
		for c in s.cases {
			if c == nil {
				continue
			}
			_record_node(b, c.id, c, s.id)
			if c.test != nil {
				_bind_expr(b, c.test, c.id)
			}
			_bind_stmt_list(b, c.consequent, c.id)
		}
		return
	}

	post_switch := flow_create_branch_label(&b.fb)
	_bind_expr(b, s.discriminant, s.id)

	save_break := b.fb.break_target
	save_pre_switch := b.fb.pre_switch_case_flow
	b.fb.break_target = post_switch
	b.fb.pre_switch_case_flow = b.fb.current_flow
	b.switch_depth += 1
	defer b.switch_depth -= 1

	is_narrowing_switch := false
	if bl, is_b := ast.expr_without_parens(s.discriminant).(^ast.Boolean_Literal); is_b && bl != nil && bl.value {
		is_narrowing_switch = true
	} else if is_narrowing_expression(s.discriminant) {
		is_narrowing_switch = true
	}

	fallthrough_flow := b.fb.unreachable_flow
	has_default := false
	cases := s.cases
	for i := 0; i < len(cases); i += 1 {
		clause_start := i
		for i + 1 < len(cases) && cases[i] != nil && len(cases[i].consequent) == 0 {
			c := cases[i]
			if c.test == nil {
				has_default = true
			}
			_record_node(b, c.id, c, s.id)
			if c.test != nil {
				save_cur := b.fb.current_flow
				b.fb.current_flow = b.fb.pre_switch_case_flow
				_bind_expr(b, c.test, c.id)
				b.fb.current_flow = save_cur
			}
			i += 1
		}

		c := cases[i]
		if c == nil {
			continue
		}
		if c.test == nil {
			has_default = true
		}

		pre_case_label := flow_create_branch_label(&b.fb)
		pre_case_flow := b.fb.pre_switch_case_flow
		if is_narrowing_switch {
			pre_case_flow = flow_create_switch_clause(&b.fb, b.fb.pre_switch_case_flow, s.id, clause_start, i + 1)
		}
		flow_add_antecedent(&b.fb, pre_case_label, pre_case_flow)
		flow_add_antecedent(&b.fb, pre_case_label, fallthrough_flow)
		b.fb.current_flow = flow_finish_label(&b.fb, pre_case_label)

		_record_node(b, c.id, c, s.id)
		if c.test != nil {
			save_cur := b.fb.current_flow
			b.fb.current_flow = b.fb.pre_switch_case_flow
			_bind_expr(b, c.test, c.id)
			b.fb.current_flow = save_cur
		}
		_bind_stmt_list(b, c.consequent, c.id)
		fallthrough_flow = b.fb.current_flow
	}

	flow_add_antecedent(&b.fb, post_switch, b.fb.current_flow)
	if !has_default {
		empty_clause := flow_create_switch_clause(&b.fb, b.fb.pre_switch_case_flow, s.id, 0, 0)
		flow_add_antecedent(&b.fb, post_switch, empty_clause)
	}

	b.fb.break_target = save_break
	b.fb.pre_switch_case_flow = save_pre_switch
	b.fb.current_flow = flow_finish_label(&b.fb, post_switch)
}

@(private = "file")
_bind_try_stmt :: #force_no_inline proc(b: ^File_Binder, s: ^ast.Try_Stmt, parent_id: syntax.Node_Id) {
	if s == nil {
		return
	}
	_record_node(b, s.id, s, parent_id)
	if b.is_declaration_file {
		_bind_block_stmt(b, s.block, s.id, true)
		if s.handler != nil {
			_bind_catch_clause(b, s.handler, s.id)
		}
		if s.finalizer != nil {
			_bind_block_stmt(b, s.finalizer, s.id, true)
		}
		return
	}

	save_ret := b.fb.return_target
	save_exc := b.fb.exception_target
	normal_exit := flow_create_branch_label(&b.fb)
	return_label := flow_create_branch_label(&b.fb)
	exception_label := flow_create_branch_label(&b.fb)

	if s.finalizer != nil {
		b.fb.return_target = return_label
	}
	flow_add_antecedent(&b.fb, exception_label, b.fb.current_flow)
	b.fb.exception_target = exception_label

	_bind_block_stmt(b, s.block, s.id, true)
	flow_add_antecedent(&b.fb, normal_exit, b.fb.current_flow)

	if s.handler != nil {
		b.fb.current_flow = flow_finish_label(&b.fb, exception_label)
		exception_label = flow_create_branch_label(&b.fb)
		flow_add_antecedent(&b.fb, exception_label, b.fb.current_flow)
		b.fb.exception_target = exception_label
		_bind_catch_clause(b, s.handler, s.id)
		flow_add_antecedent(&b.fb, normal_exit, b.fb.current_flow)
	}

	b.fb.return_target = save_ret
	b.fb.exception_target = save_exc

	if s.finalizer != nil {
		finally_label := flow_create_branch_label(&b.fb)
		flow_copy_antecedents(&b.fb, finally_label, normal_exit)
		flow_copy_antecedents(&b.fb, finally_label, exception_label)
		flow_copy_antecedents(&b.fb, finally_label, return_label)
		b.fb.current_flow = finally_label

		_bind_block_stmt(b, s.finalizer, s.id, true)

		if flow_is_unreachable(&b.fb, b.fb.current_flow) {
			b.fb.current_flow = b.fb.unreachable_flow
		} else {
			if b.fb.return_target != FLOW_ID_NONE && b.fb.nodes[return_label].edge_count > 0 {
				red := flow_create_reduce_label(&b.fb, finally_label, return_label, b.fb.current_flow)
				flow_add_antecedent(&b.fb, b.fb.return_target, red)
			}
			if b.fb.exception_target != FLOW_ID_NONE && b.fb.nodes[exception_label].edge_count > 0 {
				red := flow_create_reduce_label(&b.fb, finally_label, exception_label, b.fb.current_flow)
				flow_add_antecedent(&b.fb, b.fb.exception_target, red)
			}
			if b.fb.nodes[normal_exit].edge_count > 0 {
				b.fb.current_flow = flow_create_reduce_label(&b.fb, finally_label, normal_exit, b.fb.current_flow)
			} else {
				b.fb.current_flow = b.fb.unreachable_flow
			}
		}
	} else {
		b.fb.current_flow = flow_finish_label(&b.fb, normal_exit)
	}
}

@(private = "file")
_bind_catch_clause :: #force_no_inline proc(b: ^File_Binder, c: ^ast.Catch_Clause, parent_id: syntax.Node_Id) {
	if c == nil {
		return
	}
	save_scope := _push_scope(b, c.id)
	_record_node(b, c.id, c, parent_id)
	save_block := b.block_container
	save_exp_ctx := b.in_export_context
	b.block_container = c.id
	b.in_export_context = false
	defer {
		b.block_container = save_block
		b.in_export_context = save_exp_ctx
		b.current_scope = save_scope
	}

	if c.param != nil {
		_record_node(b, c.param.id, c.param, c.id)
		_bind_binding_pattern(
			b,
			c.param.pattern,
			c.param.id,
			c.id,
			{.Block_Scoped_Variable},
			SYMBOL_EXCLUDES_BLOCK_SCOPED_VAR,
			false,
			false,
			!b.in_ambient,
		)
		if !b.is_declaration_file && c.param.type_annotation != nil {
			#partial switch _ in c.param.type_annotation {
			case ^ast.Ts_Any_Keyword, ^ast.Ts_Unknown_Keyword:
			case:
				_emit_binder_error(b, diag.DIAG_T_INVALID_TYPE_ANNOTATION, ast.ts_type_span(c.param.type_annotation), "catch_var_type_annotation")
			}
		}
		_bind_type_annotation(b, c.param.type_annotation, c.param.id)
	}
	_bind_block_stmt(b, c.body, c.id, true)
}

// =============================================================================
// Expressions & Conditional Control Flow
// =============================================================================

@(private = "file")
_bind_condition :: proc(
	b: ^File_Binder,
	expr: ast.Expr,
	parent_id: syntax.Node_Id,
	true_target: Flow_Id,
	false_target: Flow_Id,
	in_nullish_lhs: bool = false,
) {
	if b.is_declaration_file {
		_bind_expr(b, expr, parent_id)
		return
	}
	if expr == nil {
		flow_add_antecedent(&b.fb, true_target, flow_create_condition(&b.fb, {.True_Condition}, b.fb.current_flow, nil))
		flow_add_antecedent(&b.fb, false_target, flow_create_condition(&b.fb, {.False_Condition}, b.fb.current_flow, nil))
		return
	}

	// Handle logical / `!` / parenthesized conditions directly for exact short-circuit polarity.
	#partial switch e in expr {
	case ^ast.Paren_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_bind_condition(b, e.expression, e.id, true_target, false_target, in_nullish_lhs)
			return
		}
	case ^ast.Unary_Expr:
		if e != nil && e.op == .Logical_Not {
			_record_node(b, e.id, e, parent_id)
			_bind_condition(b, e.argument, e.id, false_target, true_target, false)
			return
		}
	case ^ast.Logical_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_bind_logical_expr_branches(b, e, true_target, false_target)
			return
		}
	case ^ast.Assignment_Expr:
		if e != nil && syntax.assignment_op_is_logical(e.op) {
			_record_node(b, e.id, e, parent_id)
			_bind_logical_assign_branches(b, e, true_target, false_target)
			return
		}
	}

	save_true := b.fb.true_target
	save_false := b.fb.false_target
	b.fb.true_target = true_target
	b.fb.false_target = false_target
	_bind_expr(b, expr, parent_id)
	b.fb.true_target = save_true
	b.fb.false_target = save_false

	flow_add_antecedent(&b.fb, true_target, flow_create_condition(&b.fb, {.True_Condition}, b.fb.current_flow, expr, in_nullish_lhs))
	flow_add_antecedent(&b.fb, false_target, flow_create_condition(&b.fb, {.False_Condition}, b.fb.current_flow, expr, in_nullish_lhs))
}

@(private = "file")
_bind_logical_expr_branches :: proc(
	b: ^File_Binder,
	e: ^ast.Logical_Expr,
	true_target: Flow_Id,
	false_target: Flow_Id,
) {
	pre_right := flow_create_branch_label(&b.fb)
	switch e.op {
	case .And:
		_bind_condition(b, e.left, e.id, pre_right, false_target)
	case .Or:
		_bind_condition(b, e.left, e.id, true_target, pre_right)
	case .Coalesce:
		_bind_condition(b, e.left, e.id, true_target, pre_right, true)
	}
	b.fb.current_flow = flow_finish_label(&b.fb, pre_right)
	_bind_condition(b, e.right, e.id, true_target, false_target)
}

@(private = "file")
_bind_logical_assign_branches :: #force_no_inline proc(
	b: ^File_Binder,
	e: ^ast.Assignment_Expr,
	true_target: Flow_Id,
	false_target: Flow_Id,
) {
	_set_node_flow(b, e.id, b.fb.current_flow)
	pre_right := flow_create_branch_label(&b.fb)
	left_expr := _assign_target_as_expr(e.left)
	if e.op == .Logical_And {
		_bind_assign_target(b, e.left, e.id)
		flow_add_antecedent(&b.fb, pre_right, flow_create_condition(&b.fb, {.True_Condition}, b.fb.current_flow, left_expr))
		flow_add_antecedent(&b.fb, false_target, flow_create_condition(&b.fb, {.False_Condition}, b.fb.current_flow, left_expr))
	} else {
		is_nullish := e.op == .Logical_Nullish
		_bind_assign_target(b, e.left, e.id)
		flow_add_antecedent(&b.fb, true_target, flow_create_condition(&b.fb, {.True_Condition}, b.fb.current_flow, left_expr, is_nullish))
		flow_add_antecedent(&b.fb, pre_right, flow_create_condition(&b.fb, {.False_Condition}, b.fb.current_flow, left_expr, is_nullish))
	}
	b.fb.current_flow = flow_finish_label(&b.fb, pre_right)
	_bind_expr(b, e.right, e.id)
	_bind_assign_target_flow(b, e.left)
	flow_add_antecedent(&b.fb, true_target, flow_create_condition(&b.fb, {.True_Condition}, b.fb.current_flow, e))
	flow_add_antecedent(&b.fb, false_target, flow_create_condition(&b.fb, {.False_Condition}, b.fb.current_flow, e))
}

// =============================================================================
// JSX / TSX Binding (Records all 6 concrete JSX nodes + flows into expressions & children)
// =============================================================================

@(private = "file")
_bind_jsx_element :: #force_no_inline proc(b: ^File_Binder, e: ^ast.Jsx_Element, parent_id: syntax.Node_Id) {
	if e == nil {
		return
	}
	_record_node(b, e.id, e, parent_id)
	_set_node_flow(b, e.id, b.fb.current_flow)
	open := &e.opening_element
	_bind_jsx_element_name(b, open.name, e.id)
	_bind_type_arg_instantiation(b, open.type_arguments, e.id)
	for attr_item in open.attributes {
		if attr_item.kind == .Spread {
			sp_attr := attr_item.value.spread
			if sp_attr == nil {
				continue
			}
			_record_node(b, sp_attr.id, sp_attr, e.id)
			_bind_expr(b, sp_attr.argument, sp_attr.id)
			continue
		}
		if attr_item.is_namespaced && attr_item.name.namespaced != nil {
			_bind_jsx_namespaced_name(b, attr_item.name.namespaced, e.id)
		}
		switch attr_item.kind {
		case .Boolean, .String, .Spread:
		case .Expr:
			if attr_item.value.expr != nil {
				_bind_expr(b, attr_item.value.expr, e.id)
			}
		case .Element:
			_bind_jsx_element(b, attr_item.value.element, e.id)
		case .Fragment:
			_bind_jsx_fragment(b, attr_item.value.fragment, e.id)
		}
	}
	for ch in e.children {
		_bind_jsx_child(b, ch, e.id)
	}
	if e.has_closing {
		_bind_jsx_element_name(b, e.closing_element.name, e.id)
	}
}

@(private = "file")
_bind_jsx_fragment :: #force_no_inline proc(b: ^File_Binder, f: ^ast.Jsx_Fragment, parent_id: syntax.Node_Id) {
	if f == nil {
		return
	}
	_record_node(b, f.id, f, parent_id)
	_set_node_flow(b, f.id, b.fb.current_flow)
	for ch in f.children {
		_bind_jsx_child(b, ch, f.id)
	}
}

@(private = "file")
_bind_jsx_element_name :: proc "contextless" (b: ^File_Binder, name: ast.Jsx_Element_Name, parent_id: syntax.Node_Id) {
	switch n in name {
	case ast.Jsx_Identifier:
	case ^ast.Ident_Ref:
		if n != nil {
			_record_node(b, n.id, n, parent_id)
			_set_node_flow(b, n.id, b.fb.current_flow)
		}
	case ^ast.Jsx_Namespaced_Name:
		_bind_jsx_namespaced_name(b, n, parent_id)
	case ^ast.Jsx_Member_Expression:
		_bind_jsx_member_expression(b, n, parent_id)
	case ^ast.This_Expr:
		if n != nil {
			_record_node(b, n.id, n, parent_id)
			_set_node_flow(b, n.id, b.fb.current_flow)
		}
	}
}

@(private = "file")
_bind_jsx_namespaced_name :: proc "contextless" (b: ^File_Binder, ns: ^ast.Jsx_Namespaced_Name, parent_id: syntax.Node_Id) {
	if ns == nil {
		return
	}
	_record_node(b, ns.id, ns, parent_id)
}

@(private = "file")
_bind_jsx_member_expression :: proc "contextless" (b: ^File_Binder, mem: ^ast.Jsx_Member_Expression, parent_id: syntax.Node_Id) {
	if mem == nil {
		return
	}
	_record_node(b, mem.id, mem, parent_id)
	switch obj in mem.object {
	case ^ast.Ident_Ref:
		if obj != nil {
			_record_node(b, obj.id, obj, mem.id)
			_set_node_flow(b, obj.id, b.fb.current_flow)
		}
	case ^ast.Jsx_Member_Expression:
		_bind_jsx_member_expression(b, obj, mem.id)
	case ^ast.This_Expr:
		if obj != nil {
			_record_node(b, obj.id, obj, mem.id)
			_set_node_flow(b, obj.id, b.fb.current_flow)
		}
	}
	_set_node_flow(b, mem.id, b.fb.current_flow)
}

@(private = "file")
_bind_jsx_child :: proc(b: ^File_Binder, child: ast.Jsx_Child, parent_id: syntax.Node_Id) {
	switch child.kind {
	case .Text:
	case .Element:
		_bind_jsx_element(b, child.payload.element, parent_id)
	case .Fragment:
		_bind_jsx_fragment(b, child.payload.fragment, parent_id)
	case .Expression_Container:
		if child.payload.expr != nil {
			_bind_expr(b, child.payload.expr, parent_id)
		}
	case .Spread_Child:
		sc := child.payload.spread
		if sc != nil {
			_record_node(b, sc.id, sc, parent_id)
			_bind_expr(b, sc.expression, sc.id)
		}
	}
}

@(private = "package")
_bind_expr :: proc(b: ^File_Binder, expr: ast.Expr, parent_id: syntax.Node_Id) {
	if expr == nil {
		return
	}
	switch e in expr {
	case ^ast.Invalid_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
		}
	case ^ast.Host_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
		}
	case ^ast.Jsx_Element:
		_bind_jsx_element(b, e, parent_id)
	case ^ast.Jsx_Fragment:
		_bind_jsx_fragment(b, e, parent_id)
	case ^ast.Boolean_Literal:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
		}
	case ^ast.Null_Literal:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
		}
	case ^ast.Numeric_Literal:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			if (b.is_ts || b.in_strict) && !b.is_declaration_file {
				_check_numeric_literal_strict(b, e)
			}
		}
	case ^ast.BigInt_Literal:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
		}
	case ^ast.String_Literal:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
		}
	case ^ast.RegExp_Literal:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
		}
	case ^ast.Ident_Ref:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_set_node_flow(b, e.id, b.fb.current_flow)
			_check_strict_reserved_word(b, e.name, e.span)
		}
	case ^ast.This_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_set_node_flow(b, e.id, b.fb.current_flow)
		}
	case ^ast.Super_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_set_node_flow(b, e.id, b.fb.current_flow)
		}
	case ^ast.Import_Meta:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_set_node_flow(b, e.id, b.fb.current_flow)
		}
	case ^ast.New_Target:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_set_node_flow(b, e.id, b.fb.current_flow)
		}
	case ^ast.Array_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			for elem in e.elements {
				if el, is_spread := elem.(^ast.Spread_Element); is_spread {
					if el != nil {
						_record_node(b, el.id, el, e.id)
						_bind_expr(b, el.argument, el.id)
					}
				} else if el, is_el := elem.(^ast.Elision); is_el {
					if el != nil {
						_record_node(b, el.id, el, e.id)
					}
				} else if el, is_expr := ast.array_elem_as_expr(elem); is_expr {
					_bind_expr(b, el, e.id)
				}
			}
		}
	case ^ast.Object_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			for prop in e.properties {
				switch pr in prop {
				case ^ast.Object_Property:
					if pr != nil {
						_record_node(b, pr.id, pr, e.id)
						_bind_property_key(b, ast.object_property_key(pr), pr.id, .Computed in pr.flags)
						_bind_expr(b, pr.value, pr.id)
					}
				case ^ast.Object_Method_Property:
					if pr != nil {
						_record_node(b, pr.id, pr, e.id)
						if !b.is_declaration_file && pr.kind == .Set && pr.value != nil && pr.value.params != nil && len(pr.value.params.items) > 0 {
							p0 := &pr.value.params.items[0]
							if .Optional in p0.flags {
								_emit_binder_error(b, diag.DIAG_P_INVALID_GETTER_SETTER, p0.span, "setter_optional_param")
							}
							if p0.initializer != nil {
								_emit_binder_error(b, diag.DIAG_P_INVALID_GETTER_SETTER, p0.span, "setter_param_initializer")
							}
						}
						_bind_property_key(b, pr.key, pr.id, .Computed in pr.flags)
						_bind_function_expr(b, pr.value, pr.id)
					}
				case ^ast.Spread_Element:
					if pr != nil {
						_record_node(b, pr.id, pr, e.id)
						_bind_expr(b, pr.argument, pr.id)
					}
				}
			}
		}
	case ^ast.Function_Node:
		_bind_function_expr(b, e, parent_id)
	case ^ast.Arrow_Function_Expr:
		_bind_arrow_function(b, e, parent_id)
	case ^ast.Class_Node:
		_bind_class(b, e, parent_id, false)
	case ^ast.Template_Literal:
		_bind_template_literal(b, e, parent_id)
	case ^ast.Tagged_Template_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_bind_expr(b, e.tag, e.id)
			_bind_type_arg_instantiation(b, e.type_arguments, e.id)
			_bind_template_literal(b, e.quasi, e.id)
		}
	case ^ast.Computed_Member_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_bind_expr(b, e.object, e.id)
			_bind_expr(b, e.expression, e.id)
			_set_node_flow(b, e.id, b.fb.current_flow)
		}
	case ^ast.Static_Member_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_bind_expr(b, e.object, e.id)
			_record_node(b, e.property.id, &e.property, e.id)
			_set_node_flow(b, e.id, b.fb.current_flow)
		}
	case ^ast.Private_Field_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_bind_expr(b, e.object, e.id)
			if e.field != nil {
				_record_node(b, e.field.id, e.field, e.id)
				if b.class_sym == SYMBOL_ID_NONE && !b.is_declaration_file {
					_emit_binder_error(b, diag.DIAG_S_PRIVATE_NOT_IN_CLASS, e.field.span, "private_not_in_class", e.field.name)
				}
			}
			_set_node_flow(b, e.id, b.fb.current_flow)
		}
	case ^ast.Call_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_bind_expr(b, e.callee, e.id)
			_bind_type_arg_instantiation(b, e.type_arguments, e.id)
			_bind_arguments(b, e.arguments, e.id)
			_set_node_flow(b, e.id, b.fb.current_flow)
			if !b.is_declaration_file && is_array_mutation_call(e) {
				b.fb.current_flow = flow_create_mutation(&b.fb, {.Array_Mutation}, b.fb.current_flow, e.id)
			}
		}
	case ^ast.New_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_bind_expr(b, e.callee, e.id)
			_bind_type_arg_instantiation(b, e.type_arguments, e.id)
			_bind_arguments(b, e.arguments, e.id)
			_set_node_flow(b, e.id, b.fb.current_flow)
		}
	case ^ast.Update_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_check_simple_assign_target_strict_eval(b, e.argument)
			_bind_simple_assign_target(b, e.argument, e.id)
			_set_node_flow(b, e.id, b.fb.current_flow)
			if !b.is_declaration_file && is_narrowable_simple_target(e.argument) {
				b.fb.current_flow = flow_create_mutation(&b.fb, {.Assignment}, b.fb.current_flow, e.id)
			}
		}
	case ^ast.Unary_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_bind_expr(b, e.argument, e.id)
			if !b.is_declaration_file && e.op == .Delete {
				if sm, is_sm := e.argument.(^ast.Static_Member_Expr); is_sm && sm != nil && is_narrowable_reference(sm) {
					b.fb.current_flow = flow_create_mutation(&b.fb, {.Assignment}, b.fb.current_flow, sm.id)
				} else if cm, is_cm := e.argument.(^ast.Computed_Member_Expr); is_cm && cm != nil && is_narrowable_reference(cm) {
					b.fb.current_flow = flow_create_mutation(&b.fb, {.Assignment}, b.fb.current_flow, cm.id)
				}
			}
		}
	case ^ast.Binary_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_bind_expr(b, e.left, e.id)
			_bind_expr(b, e.right, e.id)
		}
	case ^ast.Private_In_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			if e.left != nil {
				_record_node(b, e.left.id, e.left, e.id)
				if b.class_sym == SYMBOL_ID_NONE && !b.is_declaration_file {
					_emit_binder_error(b, diag.DIAG_S_PRIVATE_NOT_IN_CLASS, e.left.span, "private_not_in_class", e.left.name)
				}
			}
			_bind_expr(b, e.right, e.id)
		}
	case ^ast.Logical_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			if b.is_declaration_file {
				_bind_expr(b, e.left, e.id)
				_bind_expr(b, e.right, e.id)
			} else {
				post_label := flow_create_branch_label(&b.fb)
				save_flow := b.fb.current_flow
				save_effects := b.fb.has_flow_effects
				b.fb.has_flow_effects = false
				_bind_logical_expr_branches(b, e, post_label, post_label)
				if b.fb.has_flow_effects {
					b.fb.current_flow = flow_finish_label(&b.fb, post_label)
				} else {
					b.fb.current_flow = save_flow
				}
				b.fb.has_flow_effects = b.fb.has_flow_effects || save_effects
			}
		}
	case ^ast.Conditional_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			if b.is_declaration_file {
				_bind_expr(b, e.test, e.id)
				_bind_expr(b, e.consequent, e.id)
				_bind_expr(b, e.alternate, e.id)
			} else {
				true_label := flow_create_branch_label(&b.fb)
				false_label := flow_create_branch_label(&b.fb)
				post_label := flow_create_branch_label(&b.fb)
				save_flow := b.fb.current_flow
				save_effects := b.fb.has_flow_effects
				b.fb.has_flow_effects = false

				_bind_condition(b, e.test, e.id, true_label, false_label)
				b.fb.current_flow = flow_finish_label(&b.fb, true_label)
				_bind_expr(b, e.consequent, e.id)
				flow_add_antecedent(&b.fb, post_label, b.fb.current_flow)

				b.fb.current_flow = flow_finish_label(&b.fb, false_label)
				_bind_expr(b, e.alternate, e.id)
				flow_add_antecedent(&b.fb, post_label, b.fb.current_flow)

				if b.fb.has_flow_effects {
					b.fb.current_flow = flow_finish_label(&b.fb, post_label)
				} else {
					b.fb.current_flow = save_flow
				}
				b.fb.has_flow_effects = b.fb.has_flow_effects || save_effects
			}
		}
	case ^ast.Assignment_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_check_assign_target_strict_eval(b, e.left)
			if b.is_declaration_file {
				_bind_assign_target(b, e.left, e.id)
				_bind_expr(b, e.right, e.id)
			} else if syntax.assignment_op_is_logical(e.op) {
				post_label := flow_create_branch_label(&b.fb)
				save_flow := b.fb.current_flow
				save_effects := b.fb.has_flow_effects
				b.fb.has_flow_effects = false
				_bind_logical_assign_branches(b, e, post_label, post_label)
				if b.fb.has_flow_effects {
					b.fb.current_flow = flow_finish_label(&b.fb, post_label)
				} else {
					b.fb.current_flow = save_flow
				}
				b.fb.has_flow_effects = b.fb.has_flow_effects || save_effects
			} else {
				_set_node_flow(b, e.id, b.fb.current_flow)
				_bind_assign_target(b, e.left, e.id)
				_bind_expr(b, e.right, e.id)
				_bind_assign_target_flow(b, e.left)
				if is_array_mutation_assign(e) {
					b.fb.current_flow = flow_create_mutation(&b.fb, {.Array_Mutation}, b.fb.current_flow, e.id)
				}
			}
		}
	case ^ast.Sequence_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			for sub in e.expressions {
				_bind_expr(b, sub, e.id)
				_maybe_bind_call_flow(b, sub)
			}
		}
	case ^ast.Await_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_bind_expr(b, e.argument, e.id)
			_set_node_flow(b, e.id, b.fb.current_flow)
		}
	case ^ast.Chain_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_bind_chain_elem(b, e.expression, e.id)
		}
	case ^ast.Paren_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_bind_expr(b, e.expression, e.id)
		}
	case ^ast.Yield_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_bind_expr(b, e.argument, e.id)
			_set_node_flow(b, e.id, b.fb.current_flow)
		}
	case ^ast.Import_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_bind_expr(b, e.source, e.id)
			_bind_expr(b, e.options, e.id)
		}
	case ^ast.V8_Intrinsic_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			if e.name != nil {
				_record_node(b, e.name.id, e.name, e.id)
			}
			_bind_arguments(b, e.arguments, e.id)
		}
	case ^ast.Ts_As_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_bind_expr(b, e.expression, e.id)
			// Handles `expr as const` cleanly without emitting bogus errors.
			_bind_ts_type(b, e.type_annotation, e.id)
		}
	case ^ast.Ts_Satisfies_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_bind_expr(b, e.expression, e.id)
			_bind_ts_type(b, e.type_annotation, e.id)
		}
	case ^ast.Ts_Type_Assertion:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			// Handles `<const>expr` cleanly without emitting bogus errors.
			_bind_ts_type(b, e.type_annotation, e.id)
			_bind_expr(b, e.expression, e.id)
		}
	case ^ast.Ts_Non_Null_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_bind_expr(b, e.expression, e.id)
		}
	case ^ast.Ts_Instantiation_Expr:
		if e != nil {
			_record_node(b, e.id, e, parent_id)
			_bind_expr(b, e.expression, e.id)
			_bind_type_arg_instantiation(b, e.type_arguments, e.id)
		}
	}
}

@(private = "package")
_bind_template_literal :: proc(b: ^File_Binder, tl: ^ast.Template_Literal, parent_id: syntax.Node_Id) {
	if tl == nil {
		return
	}
	_record_node(b, tl.id, tl, parent_id)
	for &q in tl.quasis {
		_record_node(b, q.id, &q, tl.id)
	}
	for ex in tl.expressions {
		_bind_expr(b, ex, tl.id)
	}
}

@(private = "file")
_bind_arguments :: proc(b: ^File_Binder, args: []ast.Argument, parent_id: syntax.Node_Id) {
	for arg in args {
		if a, is_spread := arg.(^ast.Spread_Element); is_spread {
			if a != nil {
				_record_node(b, a.id, a, parent_id)
				_bind_expr(b, a.argument, a.id)
			}
		} else if a, is_expr := ast.argument_as_expr(arg); is_expr {
			_bind_expr(b, a, parent_id)
		}
	}
}

@(private = "file")
_bind_chain_elem :: proc(b: ^File_Binder, elem: ast.Chain_Elem, parent_id: syntax.Node_Id) {
	switch c in elem {
	case ^ast.Call_Expr:
		_bind_expr(b, c, parent_id)
	case ^ast.Ts_Non_Null_Expr:
		_bind_expr(b, c, parent_id)
	case ^ast.Computed_Member_Expr:
		_bind_expr(b, c, parent_id)
	case ^ast.Static_Member_Expr:
		_bind_expr(b, c, parent_id)
	case ^ast.Private_Field_Expr:
		_bind_expr(b, c, parent_id)
	}
}

@(private = "file")
_bind_assign_target :: proc(b: ^File_Binder, target: ast.Assign_Target, parent_id: syntax.Node_Id) {
	if target == nil {
		return
	}
	switch t in target {
	case ^ast.Invalid_Expr:
		_bind_expr(b, t, parent_id)
	case ^ast.Ident_Ref:
		_bind_expr(b, t, parent_id)
	case ^ast.Computed_Member_Expr:
		_bind_expr(b, t, parent_id)
	case ^ast.Static_Member_Expr:
		_bind_expr(b, t, parent_id)
	case ^ast.Private_Field_Expr:
		_bind_expr(b, t, parent_id)
	case ^ast.Ts_As_Expr:
		_bind_expr(b, t, parent_id)
	case ^ast.Ts_Satisfies_Expr:
		_bind_expr(b, t, parent_id)
	case ^ast.Ts_Non_Null_Expr:
		_bind_expr(b, t, parent_id)
	case ^ast.Ts_Type_Assertion:
		_bind_expr(b, t, parent_id)
	case ^ast.Array_Assign_Target:
		if t != nil {
			_record_node(b, t.id, t, parent_id)
			for elem in t.elements {
				switch el in elem {
				case ^ast.Elision:
					if el != nil {
						_record_node(b, el.id, el, t.id)
					}
				case ^ast.Assign_Target_With_Default:
					if el != nil {
						_record_node(b, el.id, el, t.id)
						// JS/TS evaluation order: default initializer runs before destructuring into target.
						_bind_expr(b, el.init, el.id)
						_bind_assign_target(b, el.binding, el.id)
					}
				case ast.Assign_Target:
					_bind_assign_target(b, el, t.id)
				}
			}
			if t.rest != nil {
				_record_node(b, t.rest.id, t.rest, t.id)
				_bind_assign_target(b, t.rest.target, t.rest.id)
			}
		}
	case ^ast.Object_Assign_Target:
		if t != nil {
			_record_node(b, t.id, t, parent_id)
			for prop in t.properties {
				switch pr in prop {
				case ^ast.Assign_Target_Property_Ident:
					if pr != nil {
						_record_node(b, pr.id, pr, t.id)
						_bind_expr(b, pr.init, pr.id)
						_bind_expr(b, pr.binding, pr.id)
					}
				case ^ast.Assign_Target_Property_Property:
					if pr != nil {
						_record_node(b, pr.id, pr, t.id)
						_bind_property_key(b, pr.name, pr.id, pr.computed)
						switch mb in pr.binding {
						case ^ast.Assign_Target_With_Default:
							if mb != nil {
								_record_node(b, mb.id, mb, pr.id)
								_bind_expr(b, mb.init, mb.id)
								_bind_assign_target(b, mb.binding, mb.id)
							}
						case ast.Assign_Target:
							_bind_assign_target(b, mb, pr.id)
						}
					}
				}
			}
			if t.rest != nil {
				_record_node(b, t.rest.id, t.rest, t.id)
				_bind_assign_target(b, t.rest.target, t.rest.id)
			}
		}
	}
}

@(private = "file")
_bind_simple_assign_target :: proc(b: ^File_Binder, target: ast.Simple_Assign_Target, parent_id: syntax.Node_Id) {
	if target == nil {
		return
	}
	switch t in target {
	case ^ast.Invalid_Expr:
		_bind_expr(b, t, parent_id)
	case ^ast.Ident_Ref:
		_bind_expr(b, t, parent_id)
	case ^ast.Computed_Member_Expr:
		_bind_expr(b, t, parent_id)
	case ^ast.Static_Member_Expr:
		_bind_expr(b, t, parent_id)
	case ^ast.Private_Field_Expr:
		_bind_expr(b, t, parent_id)
	case ^ast.Ts_As_Expr:
		_bind_expr(b, t, parent_id)
	case ^ast.Ts_Satisfies_Expr:
		_bind_expr(b, t, parent_id)
	case ^ast.Ts_Non_Null_Expr:
		_bind_expr(b, t, parent_id)
	case ^ast.Ts_Type_Assertion:
		_bind_expr(b, t, parent_id)
	}
}

@(private = "file")
_bind_assign_target_flow :: proc "contextless" (b: ^File_Binder, target: ast.Assign_Target) {
	if b.is_declaration_file || target == nil {
		return
	}
	switch t in target {
	case ^ast.Invalid_Expr, ^ast.Ts_As_Expr, ^ast.Ts_Satisfies_Expr, ^ast.Ts_Type_Assertion:
	case ^ast.Ident_Ref:
		if t != nil {
			b.fb.current_flow = flow_create_mutation(&b.fb, {.Assignment}, b.fb.current_flow, t.id)
		}
	case ^ast.Static_Member_Expr:
		if t != nil && is_narrowable_reference(t) {
			b.fb.current_flow = flow_create_mutation(&b.fb, {.Assignment}, b.fb.current_flow, t.id)
		}
	case ^ast.Computed_Member_Expr:
		if t != nil && is_narrowable_reference(t) {
			b.fb.current_flow = flow_create_mutation(&b.fb, {.Assignment}, b.fb.current_flow, t.id)
		}
	case ^ast.Private_Field_Expr:
		if t != nil && is_narrowable_reference(t) {
			b.fb.current_flow = flow_create_mutation(&b.fb, {.Assignment}, b.fb.current_flow, t.id)
		}
	case ^ast.Ts_Non_Null_Expr:
		if t != nil && is_narrowable_reference(t) {
			b.fb.current_flow = flow_create_mutation(&b.fb, {.Assignment}, b.fb.current_flow, t.id)
		}
	case ^ast.Array_Assign_Target:
		if t != nil {
			for elem in t.elements {
				switch el in elem {
				case ^ast.Elision:
				case ^ast.Assign_Target_With_Default:
					if el != nil {
						_bind_assign_target_flow(b, el.binding)
					}
				case ast.Assign_Target:
					_bind_assign_target_flow(b, el)
				}
			}
			if t.rest != nil {
				_bind_assign_target_flow(b, t.rest.target)
			}
		}
	case ^ast.Object_Assign_Target:
		if t != nil {
			for prop in t.properties {
				switch pr in prop {
				case ^ast.Assign_Target_Property_Ident:
					if pr != nil && pr.binding != nil {
						b.fb.current_flow = flow_create_mutation(&b.fb, {.Assignment}, b.fb.current_flow, pr.binding.id)
					}
				case ^ast.Assign_Target_Property_Property:
					if pr != nil {
						switch mb in pr.binding {
						case ^ast.Assign_Target_With_Default:
							if mb != nil {
								_bind_assign_target_flow(b, mb.binding)
							}
						case ast.Assign_Target:
							_bind_assign_target_flow(b, mb)
						}
					}
				}
			}
			if t.rest != nil {
				_bind_assign_target_flow(b, t.rest.target)
			}
		}
	}
}

@(private = "file", require_results)
_assign_target_as_expr :: proc "contextless" (target: ast.Assign_Target) -> ast.Expr {
	#partial switch t in target {
	case ^ast.Ident_Ref:
		return t
	case ^ast.Computed_Member_Expr:
		return t
	case ^ast.Static_Member_Expr:
		return t
	case ^ast.Private_Field_Expr:
		return t
	case ^ast.Ts_As_Expr:
		return t
	case ^ast.Ts_Satisfies_Expr:
		return t
	case ^ast.Ts_Non_Null_Expr:
		return t
	case ^ast.Ts_Type_Assertion:
		return t
	}
	return nil
}
