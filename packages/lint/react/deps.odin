#+vet explicit-allocators
package lint_react

import "mimir:ast"
import "mimir:semantic"
import "mimir:syntax"

// =============================================================================
// X14808: react/exhaustive-deps
//
// Checks: useEffect, useLayoutEffect, useInsertionEffect, useMemo, useCallback,
// and useImperativeHandle (3rd arg) when a dependency array argument is present.
// =============================================================================

@(private = "package", require_results)
_is_deps_hook_api :: #force_inline proc "contextless" (api: _React_Api) -> bool {
	#partial switch api {
	case .Use_Effect, .Use_Layout_Effect, .Use_Insertion_Effect, .Use_Memo, .Use_Callback, .Use_Imperative_Handle:
		return true
	}
	return false
}

@(private = "file")
_Dep_Entry :: struct {
	sym_id: syntax.Symbol_Id,
	name:   string,
	path:   string, // "" for bare `x`, "a.b" for `x.a.b`
}

@(private = "file")
_Read_Entry :: struct {
	sym_id:  syntax.Symbol_Id,
	name:    string,
	path:    string,
	display: string, // "x" or "x.a.b"
}

@(private = "package")
_check_exhaustive_deps :: proc(
	l: ^_React_Linter,
	comp_frame: ^_Fn_Frame,
	call: ^ast.Call_Expr,
	api: _React_Api,
	hook_name: string,
) {
	cb_idx := 1 if api == .Use_Imperative_Handle else 0
	deps_idx := 2 if api == .Use_Imperative_Handle else 1

	// Skip when dependency array argument is omitted (intentional run-every-render).
	if len(call.arguments) <= deps_idx {
		return
	}

	cb_arg, cb_ok := ast.argument_as_expr(call.arguments[cb_idx])
	if !cb_ok {
		return
	}
	deps_arg_expr, deps_ok := ast.argument_as_expr(call.arguments[deps_idx])
	if !deps_ok {
		// Spread in call arguments itself (`useEffect(cb, ...args)`): non-array deps.
		_emit_diag(
			l,
			.React_Exhaustive_Deps,
			call.span,
			expected = "array literal dependency list",
			found    = hook_name,
			hint     = "pass an inline array literal as the dependency list so dependencies can be statically verified",
		)
		return
	}

	deps_unw := _unwrap_expr(deps_arg_expr)
	deps_arr, is_arr := deps_unw.(^ast.Array_Expr)
	if !is_arr || deps_arr == nil {
		_emit_diag(
			l,
			.React_Exhaustive_Deps,
			ast.expr_span(deps_arg_expr),
			expected = "array literal dependency list",
			found    = hook_name,
			hint     = "pass an inline array literal as the dependency list so dependencies can be statically verified",
		)
		return
	}

	listed_deps := make([dynamic]_Dep_Entry, 0, len(deps_arr.elements), l.work_alloc)
	has_spread := false

	for elem in deps_arr.elements {
		if sp_el, is_sp := elem.(^ast.Spread_Element); is_sp && sp_el != nil {
			has_spread = true
			_emit_diag(
				l,
				.React_Exhaustive_Deps,
				sp_el.span,
				expected = "explicit dependency items without spread",
				found    = "...",
				hint     = "list dependencies explicitly instead of spreading so exhaustive-deps can verify them",
			)
			continue
		}
		el_expr, ok := ast.array_elem_as_expr(elem)
		if !ok || el_expr == nil {
			continue
		}
		el_unw := _unwrap_expr(el_expr)

		// Flag `ref.current` in dependency array!
		if ref_id, is_ref_cur := _dep_is_ref_current(l, comp_frame, el_unw); is_ref_cur && ref_id != nil {
			_emit_diag(
				l,
				.React_Exhaustive_Deps,
				ast.expr_span(el_expr),
				expected = "reactive value (not mutable ref.current)",
				found    = ref_id.name,
				hint     = "mutable ref.current values are not reactive dependencies and do not trigger re-renders",
			)
			continue
		}

		// Flag `useEffectEvent` callback in dependency array!
		if id, is_id := el_unw.(^ast.Ident_Ref); is_id && id != nil {
			if bk, found := _lookup_tracked_binding(l, comp_frame, id); found && bk == .Effect_Event {
				_emit_diag(
					l,
					.React_Exhaustive_Deps,
					id.span,
					expected = "omit useEffectEvent callback from dependency array",
					found    = id.name,
					hint     = "React 19 useEffectEvent callbacks are non-reactive and must not be included in dependency arrays",
				)
				continue
			}
		}

		// Extract root symbol + static member path for matching.
		if root_ref, path, ok_chain := _extract_member_chain(l, el_unw); ok_chain && root_ref != nil {
			_, _ = append(&listed_deps, _Dep_Entry{
				sym_id = _resolve_ident_symbol(l, root_ref),
				name   = root_ref.name,
				path   = path,
			})
		}
	}

	if has_spread {
		return
	}

	// Only statically analyze inline arrow or function expressions for missing deps.
	cb_unw := _unwrap_expr(cb_arg)
	cb_scope := syntax.SCOPE_ID_NONE
	cb_params: ^ast.Formal_Parameters
	cb_stmts: []ast.Stmt
	cb_expr: ast.Expr

	#partial switch fn in cb_unw {
	case ^ast.Arrow_Function_Expr:
		if fn == nil {
			return
		}
		cb_scope = fn.scope_id
		cb_params = fn.params
		switch body in fn.body {
		case ^ast.Function_Body:
			if body != nil {
				cb_stmts = body.statements
			}
		case ast.Expr:
			cb_expr = body
		}
	case ^ast.Function_Node:
		if fn == nil || fn.body == nil {
			return
		}
		cb_scope = fn.scope_id
		cb_params = fn.params
		cb_stmts = fn.body.statements
	case:
		return
	}

	// Collect all reactive local reads inside the callback params & body (ignoring TS types & inner locals).
	reads := make([dynamic]_Read_Entry, 0, 8, l.work_alloc)
	_collect_reads_params(l, comp_frame, cb_scope, cb_params, &reads)
	if cb_expr != nil {
		_collect_reads_expr(l, comp_frame, cb_scope, cb_expr, &reads)
	} else {
		_collect_reads_stmts(l, comp_frame, cb_scope, cb_stmts, &reads)
	}

	if len(reads) == 0 {
		return
	}

	// Filter to unique missing dependencies preserving source order.
	missing := make([dynamic]string, 0, len(reads), l.work_alloc)
	for r in reads {
		if _read_satisfied_by_deps(l, r, listed_deps[:]) {
			continue
		}
		already := false
		for m in missing {
			if m == r.display {
				already = true
				break
			}
		}
		if !already {
			_, _ = append(&missing, r.display)
		}
	}

	if len(missing) > 0 {
		expected_str := _scratch_join(l, missing[:], ", ")
		_emit_diag(
			l,
			.React_Exhaustive_Deps,
			deps_arr.span,
			expected = expected_str,
			found    = hook_name,
			hint     = "include all reactive component/hook values referenced inside the callback in the dependency array",
		)
	}
}

@(private = "file", require_results)
_dep_is_ref_current :: proc(
	l: ^_React_Linter,
	comp_frame: ^_Fn_Frame,
	expr: ast.Expr,
) -> (^ast.Ident_Ref, bool) {
	// Check `ref.current`, `ref["current"]`, `ref.current.foo`, `ref["current"].foo`, etc.
	cur: ast.Expr = expr
	for cur != nil {
		c_unw := _unwrap_expr(cur)
		if ce, is_chain := c_unw.(^ast.Chain_Expr); is_chain && ce != nil {
			switch inner in ce.expression {
			case ^ast.Static_Member_Expr:
				c_unw = inner
			case ^ast.Computed_Member_Expr:
				c_unw = inner
			case ^ast.Call_Expr, ^ast.Private_Field_Expr, ^ast.Ts_Non_Null_Expr:
				return nil, false
			}
		}
		#partial switch m in c_unw {
		case ^ast.Static_Member_Expr:
			if m == nil {
				return nil, false
			}
			if m.property.name == "current" {
				if obj_ref, is_ref := _unwrap_expr(m.object).(^ast.Ident_Ref); is_ref && obj_ref != nil {
					if bk, found := _lookup_tracked_binding(l, comp_frame, obj_ref); found && bk == .Ref {
						return obj_ref, true
					}
				}
			}
			cur = m.object
		case ^ast.Computed_Member_Expr:
			if m == nil {
				return nil, false
			}
			if prop_str, is_str := _static_string_expr(m.expression); is_str && prop_str == "current" {
				if obj_ref, is_ref := _unwrap_expr(m.object).(^ast.Ident_Ref); is_ref && obj_ref != nil {
					if bk, found := _lookup_tracked_binding(l, comp_frame, obj_ref); found && bk == .Ref {
						return obj_ref, true
					}
				}
			}
			cur = m.object
		case:
			return nil, false
		}
	}
	return nil, false
}

// Extract `(root Ident_Ref, "prop1.prop2")` from a static member chain or bare `Ident_Ref`.
@(private = "file", require_results)
_extract_member_chain :: proc(
	l: ^_React_Linter,
	expr: ast.Expr,
) -> (
	root: ^ast.Ident_Ref,
	path: string,
	ok: bool,
) {
	unw := _unwrap_expr(expr)
	if id, is_id := unw.(^ast.Ident_Ref); is_id && id != nil {
		return id, "", true
	}

	props_rev: [16]string = ---
	props_len := 0
	cur := unw
	for cur != nil {
		c := _unwrap_expr(cur)
		if ce, is_chain := c.(^ast.Chain_Expr); is_chain && ce != nil {
			if inner_sm, is_inner := ce.expression.(^ast.Static_Member_Expr); is_inner {
				c = inner_sm
			} else {
				return nil, "", false
			}
		}
		#partial switch v in c {
		case ^ast.Static_Member_Expr:
			if v == nil || props_len >= len(props_rev) {
				return nil, "", false
			}
			#no_bounds_check props_rev[props_len] = v.property.name
			props_len += 1
			cur = v.object
		case ^ast.Ident_Ref:
			if v == nil {
				return nil, "", false
			}
			if props_len == 0 {
				return v, "", true
			}
			// Reverse segments and join with "."
			segs: [16]string = ---
			for i in 0 ..< props_len {
				#no_bounds_check segs[i] = props_rev[props_len - 1 - i]
			}
			return v, _scratch_join(l, segs[:props_len], "."), true
		case:
			return nil, "", false
		}
	}
	return nil, "", false
}

// Return true iff `read` is satisfied by any entry in `deps`.
// Accepts `obj` in deps when `obj.prop` (or `obj.a.b`) is read!
@(private = "file", require_results)
_read_satisfied_by_deps :: proc "contextless" (
	l: ^_React_Linter,
	read: _Read_Entry,
	deps: []_Dep_Entry,
) -> bool {
	for dep in deps {
		same_binding := false
		if l.sem != nil && !syntax.symbol_id_is_none(read.sym_id) && !syntax.symbol_id_is_none(dep.sym_id) {
			same_binding = read.sym_id == dep.sym_id
		} else {
			same_binding = read.name == dep.name
		}
		if !same_binding {
			continue
		}
		if len(dep.path) == 0 {
			// Bare `obj` in deps satisfies `obj`, `obj.prop`, `obj.a.b`.
			return true
		}
		if read.path == dep.path {
			return true
		}
		if len(read.path) > len(dep.path) &&
		   read.path[:len(dep.path)] == dep.path &&
		   read.path[len(dep.path)] == '.' {
			return true
		}
	}
	return false
}

// Return true iff `ref` resolves to a reactive local binding of `comp_frame` (not global, module-scope,
// inner callback local, or stable-exempt hook binding).
@(private = "file", require_results)
_is_reactive_local_ref :: proc "contextless" (
	l: ^_React_Linter,
	comp_frame: ^_Fn_Frame,
	cb_scope: syntax.Scope_Id,
	ref: ^ast.Ident_Ref,
) -> (
	syntax.Symbol_Id,
	bool,
) {
	if ref == nil || l.sem == nil || syntax.reference_id_is_none(ref.reference_id) {
		return syntax.SYMBOL_ID_NONE, false
	}
	sym_id := semantic.scoping_reference_symbol(&l.sem.scoping, ref.reference_id)
	// Unresolved global (`window`, `console`, `Math`, `fetch`, etc.) -> EXEMPT.
	if syntax.symbol_id_is_none(sym_id) {
		return syntax.SYMBOL_ID_NONE, false
	}
	// Self-reference of named component function expression -> EXEMPT.
	if !syntax.symbol_id_is_none(comp_frame.self_sym) && sym_id == comp_frame.self_sym {
		return sym_id, false
	}
	// Stable hook bindings (`useState` setter, `useReducer` dispatch, `useRef`, `useTransition` startTransition,
	// `useActionState` dispatch, `useEffectEvent` callback) -> EXEMPT.
	if _, is_tracked := _lookup_tracked_binding(l, comp_frame, ref); is_tracked {
		return sym_id, false
	}
	// Walk scope ancestry from symbol's declaration scope upward.
	decl_scope := semantic.scoping_symbol_scope(&l.sem.scoping, sym_id)
	// Module / root scope (all imports & top-level declarations) -> EXEMPT.
	if syntax.scope_id_is_none(decl_scope) || decl_scope == syntax.Scope_Id(0) {
		return sym_id, false
	}

	s := decl_scope
	for step := 0; step < 256 && !syntax.scope_id_is_none(s); step += 1 {
		if !syntax.scope_id_is_none(cb_scope) && s == cb_scope {
			// Declared inside the effect/memo/callback itself -> EXEMPT.
			return sym_id, false
		}
		if !syntax.scope_id_is_none(comp_frame.scope_id) && s == comp_frame.scope_id {
			// Declared in the enclosing component/hook -> REACTIVE!
			return sym_id, true
		}
		if s == syntax.Scope_Id(0) {
			return sym_id, false
		}
		s = semantic.scoping_scope_parent(&l.sem.scoping, s)
	}
	return sym_id, false
}

@(private = "file")
_record_read :: proc(
	l: ^_React_Linter,
	comp_frame: ^_Fn_Frame,
	cb_scope: syntax.Scope_Id,
	root_ref: ^ast.Ident_Ref,
	path: string,
	out: ^[dynamic]_Read_Entry,
) {
	sym_id, reactive := _is_reactive_local_ref(l, comp_frame, cb_scope, root_ref)
	if !reactive {
		return
	}
	display := root_ref.name
	if len(path) > 0 {
		parts := [2]string{root_ref.name, path}
		display = _scratch_join(l, parts[:], ".")
	}
	_, _ = append(out, _Read_Entry{
		sym_id  = sym_id,
		name    = root_ref.name,
		path    = path,
		display = display,
	})
}

// =============================================================================
// Runtime-Only Read Collector (Ignores All TS Type-Only Positions)
// =============================================================================

@(private = "file")
_collect_reads_stmts :: proc(
	l: ^_React_Linter,
	comp_frame: ^_Fn_Frame,
	cb_scope: syntax.Scope_Id,
	stmts: []ast.Stmt,
	out: ^[dynamic]_Read_Entry,
	depth: int = 0,
) {
	if depth >= MAX_REACT_WALK_DEPTH {
		return
	}
	for stmt in stmts {
		_collect_reads_stmt(l, comp_frame, cb_scope, stmt, out, depth + 1)
	}
}

@(private = "file")
_collect_reads_stmt :: proc(
	l: ^_React_Linter,
	comp_frame: ^_Fn_Frame,
	cb_scope: syntax.Scope_Id,
	stmt: ast.Stmt,
	out: ^[dynamic]_Read_Entry,
	depth: int = 0,
) {
	if stmt == nil || depth >= MAX_REACT_WALK_DEPTH {
		return
	}
	switch s in stmt {
	case ^ast.Invalid_Stmt, ^ast.Empty_Stmt, ^ast.Debugger_Stmt, ^ast.Continue_Stmt, ^ast.Break_Stmt,
	     ^ast.Import_Declaration, ^ast.Export_Named_Declaration, ^ast.Export_From_Declaration,
	     ^ast.Export_All_Declaration, ^ast.Export_Declaration, ^ast.Export_Default_Declaration,
	     ^ast.Ts_Type_Alias_Declaration, ^ast.Ts_Interface_Declaration, ^ast.Ts_Module_Declaration,
	     ^ast.Ts_Enum_Declaration, ^ast.Ts_Import_Equals_Declaration, ^ast.Ts_Export_Assignment,
	     ^ast.Ts_Namespace_Export_Declaration:

	case ^ast.Block_Stmt:
		if s != nil {
			_collect_reads_stmts(l, comp_frame, cb_scope, s.body, out, depth + 1)
		}
	case ^ast.Expr_Stmt:
		if s != nil {
			_collect_reads_expr(l, comp_frame, cb_scope, s.expression, out, depth + 1)
		}
	case ^ast.Return_Stmt:
		if s != nil {
			_collect_reads_expr(l, comp_frame, cb_scope, s.argument, out, depth + 1)
		}
	case ^ast.Throw_Stmt:
		if s != nil {
			_collect_reads_expr(l, comp_frame, cb_scope, s.argument, out, depth + 1)
		}
	case ^ast.Labeled_Stmt:
		if s != nil {
			_collect_reads_stmt(l, comp_frame, cb_scope, s.body, out, depth + 1)
		}
	case ^ast.With_Stmt:
		if s != nil {
			_collect_reads_expr(l, comp_frame, cb_scope, s.object, out, depth + 1)
			_collect_reads_stmt(l, comp_frame, cb_scope, s.body, out, depth + 1)
		}
	case ^ast.If_Stmt:
		if s != nil {
			_collect_reads_expr(l, comp_frame, cb_scope, s.test, out, depth + 1)
			_collect_reads_stmt(l, comp_frame, cb_scope, s.consequent, out, depth + 1)
			_collect_reads_stmt(l, comp_frame, cb_scope, s.alternate, out, depth + 1)
		}
	case ^ast.Switch_Stmt:
		if s != nil {
			_collect_reads_expr(l, comp_frame, cb_scope, s.discriminant, out, depth + 1)
			for sc in s.cases {
				if sc != nil {
					_collect_reads_expr(l, comp_frame, cb_scope, sc.test, out, depth + 1)
					_collect_reads_stmts(l, comp_frame, cb_scope, sc.consequent, out, depth + 1)
				}
			}
		}
	case ^ast.While_Stmt:
		if s != nil {
			_collect_reads_expr(l, comp_frame, cb_scope, s.test, out, depth + 1)
			_collect_reads_stmt(l, comp_frame, cb_scope, s.body, out, depth + 1)
		}
	case ^ast.Do_While_Stmt:
		if s != nil {
			_collect_reads_stmt(l, comp_frame, cb_scope, s.body, out, depth + 1)
			_collect_reads_expr(l, comp_frame, cb_scope, s.test, out, depth + 1)
		}
	case ^ast.For_Stmt:
		if s != nil {
			if s.init != nil {
				switch init in s.init {
				case ^ast.Variable_Declaration:
					_collect_reads_stmt(l, comp_frame, cb_scope, init, out, depth + 1)
				case ast.Expr:
					_collect_reads_expr(l, comp_frame, cb_scope, init, out, depth + 1)
				}
			}
			_collect_reads_expr(l, comp_frame, cb_scope, s.test, out, depth + 1)
			_collect_reads_expr(l, comp_frame, cb_scope, s.update, out, depth + 1)
			_collect_reads_stmt(l, comp_frame, cb_scope, s.body, out, depth + 1)
		}
	case ^ast.For_In_Stmt:
		if s != nil {
			if s.left != nil {
				switch left in s.left {
				case ^ast.Variable_Declaration:
					_collect_reads_stmt(l, comp_frame, cb_scope, left, out, depth + 1)
				case ast.Assign_Target:
					_collect_reads_assign_target(l, comp_frame, cb_scope, left, out, depth + 1)
				}
			}
			_collect_reads_expr(l, comp_frame, cb_scope, s.right, out, depth + 1)
			_collect_reads_stmt(l, comp_frame, cb_scope, s.body, out, depth + 1)
		}
	case ^ast.For_Of_Stmt:
		if s != nil {
			if s.left != nil {
				switch left in s.left {
				case ^ast.Variable_Declaration:
					_collect_reads_stmt(l, comp_frame, cb_scope, left, out, depth + 1)
				case ast.Assign_Target:
					_collect_reads_assign_target(l, comp_frame, cb_scope, left, out, depth + 1)
				}
			}
			_collect_reads_expr(l, comp_frame, cb_scope, s.right, out, depth + 1)
			_collect_reads_stmt(l, comp_frame, cb_scope, s.body, out, depth + 1)
		}
	case ^ast.Try_Stmt:
		if s != nil {
			if s.block != nil {
				_collect_reads_stmts(l, comp_frame, cb_scope, s.block.body, out, depth + 1)
			}
			if s.handler != nil {
				if s.handler.param != nil {
					_collect_reads_pattern(l, comp_frame, cb_scope, s.handler.param.pattern, out, depth + 1)
				}
				if s.handler.body != nil {
					_collect_reads_stmts(l, comp_frame, cb_scope, s.handler.body.body, out, depth + 1)
				}
			}
			if s.finalizer != nil {
				_collect_reads_stmts(l, comp_frame, cb_scope, s.finalizer.body, out, depth + 1)
			}
		}
	case ^ast.Variable_Declaration:
		if s != nil {
			for &vd in s.declarations {
				_collect_reads_pattern(l, comp_frame, cb_scope, vd.binding, out, depth + 1)
				_collect_reads_expr(l, comp_frame, cb_scope, vd.init, out, depth + 1)
			}
		}
	case ^ast.Function_Node:
		if s != nil && s.body != nil {
			_collect_reads_params(l, comp_frame, cb_scope, s.params, out, depth + 1)
			_collect_reads_stmts(l, comp_frame, cb_scope, s.body.statements, out, depth + 1)
		}
	case ^ast.Class_Node:
		if s != nil {
			_collect_reads_expr(l, comp_frame, cb_scope, s.super_class, out, depth + 1)
			if s.body != nil {
				for el in s.body.body {
					switch m in el {
					case ^ast.Method_Definition:
						if m != nil {
							if .Computed in m.flags && m.key != nil {
								if ke, ok := ast.property_key_as_expr(m.key); ok {
									_collect_reads_expr(l, comp_frame, cb_scope, ke, out, depth + 1)
								}
							}
							if m.value != nil && m.value.body != nil {
								_collect_reads_params(l, comp_frame, cb_scope, m.value.params, out, depth + 1)
								_collect_reads_stmts(l, comp_frame, cb_scope, m.value.body.statements, out, depth + 1)
							}
						}
					case ^ast.Property_Definition:
						if m != nil {
							if .Computed in m.flags && m.key != nil {
								if ke, ok := ast.property_key_as_expr(m.key); ok {
									_collect_reads_expr(l, comp_frame, cb_scope, ke, out, depth + 1)
								}
							}
							_collect_reads_expr(l, comp_frame, cb_scope, m.value, out, depth + 1)
						}
					case ^ast.Accessor_Property:
						if m != nil {
							if .Computed in m.flags && m.key != nil {
								if ke, ok := ast.property_key_as_expr(m.key); ok {
									_collect_reads_expr(l, comp_frame, cb_scope, ke, out, depth + 1)
								}
							}
							_collect_reads_expr(l, comp_frame, cb_scope, m.value, out, depth + 1)
						}
					case ^ast.Static_Block:
						if m != nil {
							_collect_reads_stmts(l, comp_frame, cb_scope, m.body, out, depth + 1)
						}
					case ^ast.Ts_Index_Signature:
					}
				}
			}
		}
	}
}

@(private = "file")
_collect_reads_params :: proc(
	l: ^_React_Linter,
	comp_frame: ^_Fn_Frame,
	cb_scope: syntax.Scope_Id,
	params: ^ast.Formal_Parameters,
	out: ^[dynamic]_Read_Entry,
	depth: int = 0,
) {
	if params == nil || depth >= MAX_REACT_WALK_DEPTH {
		return
	}
	for &item in params.items {
		_collect_reads_pattern(l, comp_frame, cb_scope, item.pattern, out, depth + 1)
		_collect_reads_expr(l, comp_frame, cb_scope, item.initializer, out, depth + 1)
	}
	if params.rest != nil && params.rest.rest != nil {
		_collect_reads_pattern(l, comp_frame, cb_scope, params.rest.rest.argument, out, depth + 1)
	}
}

@(private = "file")
_collect_reads_pattern :: proc(
	l: ^_React_Linter,
	comp_frame: ^_Fn_Frame,
	cb_scope: syntax.Scope_Id,
	pat: ast.Binding_Pattern,
	out: ^[dynamic]_Read_Entry,
	depth: int = 0,
) {
	if pat == nil || depth >= MAX_REACT_WALK_DEPTH {
		return
	}
	switch p in pat {
	case ^ast.Invalid_Binding, ^ast.Binding_Ident:
	case ^ast.Assignment_Pattern:
		if p != nil {
			_collect_reads_pattern(l, comp_frame, cb_scope, p.left, out, depth + 1)
			_collect_reads_expr(l, comp_frame, cb_scope, p.right, out, depth + 1)
		}
	case ^ast.Object_Pattern:
		if p != nil {
			for &prop in p.properties {
				if prop.computed && prop.key != nil {
					if ke, ok := ast.property_key_as_expr(prop.key); ok {
						_collect_reads_expr(l, comp_frame, cb_scope, ke, out, depth + 1)
					}
				}
				_collect_reads_pattern(l, comp_frame, cb_scope, prop.value, out, depth + 1)
			}
			if p.rest != nil {
				_collect_reads_pattern(l, comp_frame, cb_scope, p.rest.argument, out, depth + 1)
			}
		}
	case ^ast.Array_Pattern:
		if p != nil {
			for el in p.elements {
				if bp, ok := el.(ast.Binding_Pattern); ok {
					_collect_reads_pattern(l, comp_frame, cb_scope, bp, out, depth + 1)
				}
			}
			if p.rest != nil {
				_collect_reads_pattern(l, comp_frame, cb_scope, p.rest.argument, out, depth + 1)
			}
		}
	}
}

@(private = "file")
_collect_reads_assign_target :: proc(
	l: ^_React_Linter,
	comp_frame: ^_Fn_Frame,
	cb_scope: syntax.Scope_Id,
	target: ast.Assign_Target,
	out: ^[dynamic]_Read_Entry,
	depth: int = 0,
) {
	if target == nil || depth >= MAX_REACT_WALK_DEPTH {
		return
	}
	switch t in target {
	case ^ast.Invalid_Expr:
	case ^ast.Ident_Ref:
		_record_read(l, comp_frame, cb_scope, t, "", out)
	case ^ast.Static_Member_Expr:
		_collect_reads_expr(l, comp_frame, cb_scope, t, out, depth + 1)
	case ^ast.Computed_Member_Expr:
		_collect_reads_expr(l, comp_frame, cb_scope, t, out, depth + 1)
	case ^ast.Private_Field_Expr:
		if t != nil {
			_collect_reads_expr(l, comp_frame, cb_scope, t.object, out, depth + 1)
		}
	case ^ast.Ts_As_Expr:
		if t != nil {
			_collect_reads_expr(l, comp_frame, cb_scope, t.expression, out, depth + 1)
		}
	case ^ast.Ts_Satisfies_Expr:
		if t != nil {
			_collect_reads_expr(l, comp_frame, cb_scope, t.expression, out, depth + 1)
		}
	case ^ast.Ts_Non_Null_Expr:
		if t != nil {
			_collect_reads_expr(l, comp_frame, cb_scope, t.expression, out, depth + 1)
		}
	case ^ast.Ts_Type_Assertion:
		if t != nil {
			_collect_reads_expr(l, comp_frame, cb_scope, t.expression, out, depth + 1)
		}
	case ^ast.Array_Assign_Target:
		if t != nil {
			for el in t.elements {
				switch e in el {
				case ^ast.Elision:
				case ^ast.Assign_Target_With_Default:
					if e != nil {
						_collect_reads_assign_target(l, comp_frame, cb_scope, e.binding, out, depth + 1)
						_collect_reads_expr(l, comp_frame, cb_scope, e.init, out, depth + 1)
					}
				case ast.Assign_Target:
					_collect_reads_assign_target(l, comp_frame, cb_scope, e, out, depth + 1)
				}
			}
			if t.rest != nil {
				_collect_reads_assign_target(l, comp_frame, cb_scope, t.rest.target, out, depth + 1)
			}
		}
	case ^ast.Object_Assign_Target:
		if t != nil {
			for prop in t.properties {
				switch p in prop {
				case ^ast.Assign_Target_Property_Ident:
					if p != nil {
						_record_read(l, comp_frame, cb_scope, p.binding, "", out)
						_collect_reads_expr(l, comp_frame, cb_scope, p.init, out, depth + 1)
					}
				case ^ast.Assign_Target_Property_Property:
					if p != nil {
						if p.computed && p.name != nil {
							if ke, ok := ast.property_key_as_expr(p.name); ok {
								_collect_reads_expr(l, comp_frame, cb_scope, ke, out, depth + 1)
							}
						}
						switch b in p.binding {
						case ^ast.Assign_Target_With_Default:
							if b != nil {
								_collect_reads_assign_target(l, comp_frame, cb_scope, b.binding, out, depth + 1)
								_collect_reads_expr(l, comp_frame, cb_scope, b.init, out, depth + 1)
							}
						case ast.Assign_Target:
							_collect_reads_assign_target(l, comp_frame, cb_scope, b, out, depth + 1)
						}
					}
				}
			}
			if t.rest != nil {
				_collect_reads_assign_target(l, comp_frame, cb_scope, t.rest.target, out, depth + 1)
			}
		}
	}
}

@(private = "file")
_collect_reads_expr :: proc(
	l: ^_React_Linter,
	comp_frame: ^_Fn_Frame,
	cb_scope: syntax.Scope_Id,
	expr: ast.Expr,
	out: ^[dynamic]_Read_Entry,
	depth: int = 0,
) {
	if expr == nil || depth >= MAX_REACT_WALK_DEPTH {
		return
	}
	switch e in expr {
	case ^ast.Invalid_Expr, ^ast.Host_Expr, ^ast.Boolean_Literal, ^ast.Null_Literal,
	     ^ast.Numeric_Literal, ^ast.BigInt_Literal, ^ast.String_Literal, ^ast.RegExp_Literal,
	     ^ast.This_Expr, ^ast.Super_Expr, ^ast.Import_Meta, ^ast.New_Target:

	case ^ast.Ident_Ref:
		_record_read(l, comp_frame, cb_scope, e, "", out)

	case ^ast.Static_Member_Expr:
		if e == nil {
			return
		}
		// Record full static member chain (e.g. `props.id`, `user.profile.name`) so BOTH `props` and `props.id` satisfy it.
		if root_ref, path, ok := _extract_member_chain(l, e); ok && root_ref != nil {
			_record_read(l, comp_frame, cb_scope, root_ref, path, out)
			return
		}
		// Iteratively peel static member links down to the non-member root to avoid O(N^2) re-walks on deep chains.
		cur: ast.Expr = e.object
		for cur != nil {
			c := _unwrap_expr(cur)
			if sm, is_sm := c.(^ast.Static_Member_Expr); is_sm && sm != nil {
				cur = sm.object
				continue
			}
			if ce, is_ce := c.(^ast.Chain_Expr); is_ce && ce != nil {
				if inner_sm, is_inner_sm := ce.expression.(^ast.Static_Member_Expr); is_inner_sm && inner_sm != nil {
					cur = inner_sm.object
					continue
				}
			}
			_collect_reads_expr(l, comp_frame, cb_scope, c, out, depth + 1)
			return
		}

	case ^ast.Computed_Member_Expr:
		if e != nil {
			_collect_reads_expr(l, comp_frame, cb_scope, e.object, out, depth + 1)
			_collect_reads_expr(l, comp_frame, cb_scope, e.expression, out, depth + 1)
		}

	case ^ast.Private_Field_Expr:
		if e != nil {
			_collect_reads_expr(l, comp_frame, cb_scope, e.object, out, depth + 1)
		}

	case ^ast.Chain_Expr:
		if e == nil {
			return
		}
		if root_ref, path, ok := _extract_member_chain(l, e); ok && root_ref != nil {
			_record_read(l, comp_frame, cb_scope, root_ref, path, out)
			return
		}
		switch ce in e.expression {
		case ^ast.Call_Expr:
			_collect_reads_expr(l, comp_frame, cb_scope, ce, out, depth + 1)
		case ^ast.Ts_Non_Null_Expr:
			if ce != nil {
				_collect_reads_expr(l, comp_frame, cb_scope, ce.expression, out, depth + 1)
			}
		case ^ast.Static_Member_Expr:
			if ce != nil {
				cur: ast.Expr = ce.object
				for cur != nil {
					c := _unwrap_expr(cur)
					if sm, is_sm := c.(^ast.Static_Member_Expr); is_sm && sm != nil {
						cur = sm.object
						continue
					}
					if cce, is_cce := c.(^ast.Chain_Expr); is_cce && cce != nil {
						if inner_sm, is_inner_sm := cce.expression.(^ast.Static_Member_Expr); is_inner_sm && inner_sm != nil {
							cur = inner_sm.object
							continue
						}
					}
					_collect_reads_expr(l, comp_frame, cb_scope, c, out, depth + 1)
					return
				}
			}
		case ^ast.Computed_Member_Expr:
			_collect_reads_expr(l, comp_frame, cb_scope, ce, out, depth + 1)
		case ^ast.Private_Field_Expr:
			if ce != nil {
				_collect_reads_expr(l, comp_frame, cb_scope, ce.object, out, depth + 1)
			}
		}

	case ^ast.Paren_Expr:
		if e != nil {
			_collect_reads_expr(l, comp_frame, cb_scope, e.expression, out, depth + 1)
		}
	case ^ast.Ts_As_Expr:
		if e != nil {
			_collect_reads_expr(l, comp_frame, cb_scope, e.expression, out, depth + 1)
		}
	case ^ast.Ts_Satisfies_Expr:
		if e != nil {
			_collect_reads_expr(l, comp_frame, cb_scope, e.expression, out, depth + 1)
		}
	case ^ast.Ts_Type_Assertion:
		if e != nil {
			_collect_reads_expr(l, comp_frame, cb_scope, e.expression, out, depth + 1)
		}
	case ^ast.Ts_Non_Null_Expr:
		if e != nil {
			_collect_reads_expr(l, comp_frame, cb_scope, e.expression, out, depth + 1)
		}
	case ^ast.Ts_Instantiation_Expr:
		if e != nil {
			_collect_reads_expr(l, comp_frame, cb_scope, e.expression, out, depth + 1)
		}
	case ^ast.Unary_Expr:
		if e != nil {
			_collect_reads_expr(l, comp_frame, cb_scope, e.argument, out, depth + 1)
		}
	case ^ast.Await_Expr:
		if e != nil {
			_collect_reads_expr(l, comp_frame, cb_scope, e.argument, out, depth + 1)
		}
	case ^ast.Yield_Expr:
		if e != nil {
			_collect_reads_expr(l, comp_frame, cb_scope, e.argument, out, depth + 1)
		}
	case ^ast.Update_Expr:
		if e != nil {
			switch t in e.argument {
			case ^ast.Invalid_Expr:
			case ^ast.Ident_Ref:
				_record_read(l, comp_frame, cb_scope, t, "", out)
			case ^ast.Static_Member_Expr:
				_collect_reads_expr(l, comp_frame, cb_scope, t, out, depth + 1)
			case ^ast.Computed_Member_Expr:
				_collect_reads_expr(l, comp_frame, cb_scope, t, out, depth + 1)
			case ^ast.Private_Field_Expr:
				if t != nil {
					_collect_reads_expr(l, comp_frame, cb_scope, t.object, out, depth + 1)
				}
			case ^ast.Ts_As_Expr:
				if t != nil {
					_collect_reads_expr(l, comp_frame, cb_scope, t.expression, out, depth + 1)
				}
			case ^ast.Ts_Satisfies_Expr:
				if t != nil {
					_collect_reads_expr(l, comp_frame, cb_scope, t.expression, out, depth + 1)
				}
			case ^ast.Ts_Non_Null_Expr:
				if t != nil {
					_collect_reads_expr(l, comp_frame, cb_scope, t.expression, out, depth + 1)
				}
			case ^ast.Ts_Type_Assertion:
				if t != nil {
					_collect_reads_expr(l, comp_frame, cb_scope, t.expression, out, depth + 1)
				}
			}
		}
	case ^ast.Binary_Expr:
		if e != nil {
			_collect_reads_expr(l, comp_frame, cb_scope, e.left, out, depth + 1)
			_collect_reads_expr(l, comp_frame, cb_scope, e.right, out, depth + 1)
		}
	case ^ast.Private_In_Expr:
		if e != nil {
			_collect_reads_expr(l, comp_frame, cb_scope, e.right, out, depth + 1)
		}
	case ^ast.Logical_Expr:
		if e != nil {
			_collect_reads_expr(l, comp_frame, cb_scope, e.left, out, depth + 1)
			_collect_reads_expr(l, comp_frame, cb_scope, e.right, out, depth + 1)
		}
	case ^ast.Conditional_Expr:
		if e != nil {
			_collect_reads_expr(l, comp_frame, cb_scope, e.test, out, depth + 1)
			_collect_reads_expr(l, comp_frame, cb_scope, e.consequent, out, depth + 1)
			_collect_reads_expr(l, comp_frame, cb_scope, e.alternate, out, depth + 1)
		}
	case ^ast.Assignment_Expr:
		if e != nil {
			_collect_reads_assign_target(l, comp_frame, cb_scope, e.left, out, depth + 1)
			_collect_reads_expr(l, comp_frame, cb_scope, e.right, out, depth + 1)
		}
	case ^ast.Sequence_Expr:
		if e != nil {
			for sub in e.expressions {
				_collect_reads_expr(l, comp_frame, cb_scope, sub, out, depth + 1)
			}
		}
	case ^ast.Template_Literal:
		if e != nil {
			for sub in e.expressions {
				_collect_reads_expr(l, comp_frame, cb_scope, sub, out, depth + 1)
			}
		}
	case ^ast.Tagged_Template_Expr:
		if e != nil {
			_collect_reads_expr(l, comp_frame, cb_scope, e.tag, out, depth + 1)
			if e.quasi != nil {
				for sub in e.quasi.expressions {
					_collect_reads_expr(l, comp_frame, cb_scope, sub, out, depth + 1)
				}
			}
		}
	case ^ast.Call_Expr:
		if e == nil {
			return
		}
		_collect_reads_expr(l, comp_frame, cb_scope, e.callee, out, depth + 1)
		for arg in e.arguments {
			if sp_el, ok := arg.(^ast.Spread_Element); ok {
				if sp_el != nil {
					_collect_reads_expr(l, comp_frame, cb_scope, sp_el.argument, out, depth + 1)
				}
			} else if sub, ok2 := ast.argument_as_expr(arg); ok2 {
				_collect_reads_expr(l, comp_frame, cb_scope, sub, out, depth + 1)
			}
		}
	case ^ast.New_Expr:
		if e != nil {
			_collect_reads_expr(l, comp_frame, cb_scope, e.callee, out, depth + 1)
			for arg in e.arguments {
				if sp_el, ok := arg.(^ast.Spread_Element); ok {
					if sp_el != nil {
						_collect_reads_expr(l, comp_frame, cb_scope, sp_el.argument, out, depth + 1)
					}
				} else if sub, ok2 := ast.argument_as_expr(arg); ok2 {
					_collect_reads_expr(l, comp_frame, cb_scope, sub, out, depth + 1)
				}
			}
		}
	case ^ast.Array_Expr:
		if e != nil {
			for el in e.elements {
				if sp_el, ok := el.(^ast.Spread_Element); ok {
					if sp_el != nil {
						_collect_reads_expr(l, comp_frame, cb_scope, sp_el.argument, out, depth + 1)
					}
				} else if sub, ok2 := ast.array_elem_as_expr(el); ok2 {
					_collect_reads_expr(l, comp_frame, cb_scope, sub, out, depth + 1)
				}
			}
		}
	case ^ast.Object_Expr:
		if e != nil {
			for prop in e.properties {
				switch p in prop {
				case ^ast.Spread_Element:
					if p != nil {
						_collect_reads_expr(l, comp_frame, cb_scope, p.argument, out, depth + 1)
					}
				case ^ast.Object_Property:
					if p != nil {
						if .Computed in p.flags && p.key != nil {
							if ke, ok := ast.property_key_as_expr(p.key); ok {
								_collect_reads_expr(l, comp_frame, cb_scope, ke, out, depth + 1)
							}
						}
						_collect_reads_expr(l, comp_frame, cb_scope, p.value, out, depth + 1)
					}
				case ^ast.Object_Method_Property:
					if p != nil {
						if .Computed in p.flags && p.key != nil {
							if ke, ok := ast.property_key_as_expr(p.key); ok {
								_collect_reads_expr(l, comp_frame, cb_scope, ke, out, depth + 1)
							}
						}
						if p.value != nil && p.value.body != nil {
							_collect_reads_params(l, comp_frame, cb_scope, p.value.params, out, depth + 1)
							_collect_reads_stmts(l, comp_frame, cb_scope, p.value.body.statements, out, depth + 1)
						}
					}
				}
			}
		}
	case ^ast.Arrow_Function_Expr:
		if e != nil {
			_collect_reads_params(l, comp_frame, cb_scope, e.params, out, depth + 1)
			switch body in e.body {
			case ^ast.Function_Body:
				if body != nil {
					_collect_reads_stmts(l, comp_frame, cb_scope, body.statements, out, depth + 1)
				}
			case ast.Expr:
				_collect_reads_expr(l, comp_frame, cb_scope, body, out, depth + 1)
			}
		}
	case ^ast.Function_Node:
		if e != nil && e.body != nil {
			_collect_reads_params(l, comp_frame, cb_scope, e.params, out, depth + 1)
			_collect_reads_stmts(l, comp_frame, cb_scope, e.body.statements, out, depth + 1)
		}
	case ^ast.Class_Node:
		_collect_reads_stmt(l, comp_frame, cb_scope, e, out, depth + 1)
	case ^ast.Import_Expr:
		if e != nil {
			_collect_reads_expr(l, comp_frame, cb_scope, e.source, out, depth + 1)
			_collect_reads_expr(l, comp_frame, cb_scope, e.options, out, depth + 1)
		}
	case ^ast.V8_Intrinsic_Expr:
		if e != nil {
			for arg in e.arguments {
				if sub, ok := ast.argument_as_expr(arg); ok {
					_collect_reads_expr(l, comp_frame, cb_scope, sub, out, depth + 1)
				}
			}
		}
	case ^ast.Jsx_Element:
		_collect_reads_jsx_element(l, comp_frame, cb_scope, e, out, depth + 1)
	case ^ast.Jsx_Fragment:
		if e != nil {
			for &c in e.children {
				_collect_reads_jsx_child(l, comp_frame, cb_scope, &c, out, depth + 1)
			}
		}
	}
}

@(private = "file")
_collect_reads_jsx_element :: proc(
	l: ^_React_Linter,
	comp_frame: ^_Fn_Frame,
	cb_scope: syntax.Scope_Id,
	el: ^ast.Jsx_Element,
	out: ^[dynamic]_Read_Entry,
	depth: int = 0,
) {
	if el == nil || depth >= MAX_REACT_WALK_DEPTH {
		return
	}
	#partial switch n in el.opening_element.name {
	case ^ast.Ident_Ref:
		_record_read(l, comp_frame, cb_scope, n, "", out)
	case ^ast.Jsx_Member_Expression:
		_collect_reads_jsx_member_obj(l, comp_frame, cb_scope, n, out, depth + 1)
	}
	for &attr in el.opening_element.attributes {
		switch attr.kind {
		case .Boolean, .String:
		case .Expr:
			_collect_reads_expr(l, comp_frame, cb_scope, attr.value.expr, out, depth + 1)
		case .Element:
			_collect_reads_jsx_element(l, comp_frame, cb_scope, attr.value.element, out, depth + 1)
		case .Fragment:
			if attr.value.fragment != nil {
				for &c in attr.value.fragment.children {
					_collect_reads_jsx_child(l, comp_frame, cb_scope, &c, out, depth + 1)
				}
			}
		case .Spread:
			if attr.value.spread != nil {
				_collect_reads_expr(l, comp_frame, cb_scope, attr.value.spread.argument, out, depth + 1)
			}
		}
	}
	for &c in el.children {
		_collect_reads_jsx_child(l, comp_frame, cb_scope, &c, out, depth + 1)
	}
}

@(private = "file")
_collect_reads_jsx_member_obj :: proc(
	l: ^_React_Linter,
	comp_frame: ^_Fn_Frame,
	cb_scope: syntax.Scope_Id,
	m: ^ast.Jsx_Member_Expression,
	out: ^[dynamic]_Read_Entry,
	depth: int = 0,
) {
	if m == nil || depth >= MAX_REACT_WALK_DEPTH {
		return
	}
	switch obj in m.object {
	case ^ast.Ident_Ref:
		_record_read(l, comp_frame, cb_scope, obj, "", out)
	case ^ast.Jsx_Member_Expression:
		_collect_reads_jsx_member_obj(l, comp_frame, cb_scope, obj, out, depth + 1)
	case ^ast.This_Expr:
	}
}

@(private = "file")
_collect_reads_jsx_child :: proc(
	l: ^_React_Linter,
	comp_frame: ^_Fn_Frame,
	cb_scope: syntax.Scope_Id,
	c: ^ast.Jsx_Child,
	out: ^[dynamic]_Read_Entry,
	depth: int = 0,
) {
	if depth >= MAX_REACT_WALK_DEPTH {
		return
	}
	switch c.kind {
	case .Text:
	case .Element:
		_collect_reads_jsx_element(l, comp_frame, cb_scope, c.payload.element, out, depth + 1)
	case .Fragment:
		if c.payload.fragment != nil {
			for &sub in c.payload.fragment.children {
				_collect_reads_jsx_child(l, comp_frame, cb_scope, &sub, out, depth + 1)
			}
		}
	case .Expression_Container:
		if c.payload.expr != nil {
			_collect_reads_expr(l, comp_frame, cb_scope, c.payload.expr, out, depth + 1)
		}
	case .Spread_Child:
		if c.payload.spread != nil {
			_collect_reads_expr(l, comp_frame, cb_scope, c.payload.spread.expression, out, depth + 1)
		}
	}
}
