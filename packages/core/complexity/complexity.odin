#+vet explicit-allocators
package complexity

import "mimir:ast"
import "mimir:syntax"

MAX_WALK_DEPTH :: 256

Function_Metrics :: struct {
	cognitive:   u32,
	cyclomatic:  u32,
	max_nesting: u32,
	param_count: u32,
}

@(private = "file")
_Logical_Op_State :: enum u8 {
	None     = 0,
	Or       = 1,
	And      = 2,
	Coalesce = 3,
}

@(private = "file")
_Walker :: struct {
	metrics:               Function_Metrics,
	cog_nesting:           u32,
	struct_nesting:        u32,
	self_name:             string,
	is_method:             bool,
	count_cyclomatic:      bool,
	stop_at_all_callables: bool,
}

// Compute complexity metrics for a Function_Node (declaration, expression, or method).
// Returns {0, 0, 0, param_count} when fn.body == nil (TS overload / declare / abstract).
@(require_results)
compute_function_metrics :: proc "contextless" (
	fn: ^ast.Function_Node,
	self_name: string = "",
	is_method: bool = false,
) -> Function_Metrics {
	if fn == nil {
		return {}
	}
	params := _count_params(fn.params)
	if fn.body == nil {
		return Function_Metrics{param_count = params}
	}

	resolved_name := self_name
	if len(resolved_name) == 0 && fn.name != nil {
		resolved_name = fn.name.name
	}

	w := _Walker{
		metrics          = Function_Metrics{cyclomatic = 1, param_count = params},
		self_name        = resolved_name,
		is_method        = is_method,
		count_cyclomatic = true,
	}
	_walk_params(&w, fn.params, 0)
	_walk_stmts(&w, fn.body.statements, 0)
	return w.metrics
}

// Compute complexity metrics for an Arrow_Function_Expr.
@(require_results)
compute_arrow_metrics :: proc "contextless" (
	arrow: ^ast.Arrow_Function_Expr,
	self_name: string = "",
	is_method: bool = false,
) -> Function_Metrics {
	if arrow == nil {
		return {}
	}
	w := _Walker{
		metrics          = Function_Metrics{cyclomatic = 1, param_count = _count_params(arrow.params)},
		self_name        = self_name,
		is_method        = is_method,
		count_cyclomatic = true,
	}
	_walk_params(&w, arrow.params, 0)
	switch b in arrow.body {
	case ^ast.Function_Body:
		if b != nil {
			_walk_stmts(&w, b.statements, 0)
		}
	case ast.Expr:
		_walk_expr(&w, b, 0)
	}
	return w.metrics
}

// Compute complexity metrics for a class Static_Block.
@(require_results)
compute_static_block_metrics :: proc "contextless" (sb: ^ast.Static_Block) -> Function_Metrics {
	if sb == nil {
		return {}
	}
	w := _Walker{
		metrics          = Function_Metrics{cyclomatic = 1},
		count_cyclomatic = true,
	}
	_walk_stmts(&w, sb.body, 0)
	return w.metrics
}

// Compute complexity metrics for top-level statements of a statement slice.
// Stops at ALL callables so sibling functions/callbacks never sum together.
@(require_results)
compute_stmts_top_level_metrics :: proc "contextless" (stmts: []ast.Stmt) -> Function_Metrics {
	if len(stmts) == 0 {
		return {}
	}
	w := _Walker{
		metrics               = Function_Metrics{cyclomatic = 1},
		count_cyclomatic      = true,
		stop_at_all_callables = true,
	}
	_walk_stmts(&w, stmts, 0)
	return w.metrics
}

// Compute complexity metrics for a single expression without descending into callables.
@(require_results)
compute_expr_top_level_metrics :: proc "contextless" (expr: ast.Expr) -> Function_Metrics {
	if expr == nil {
		return {}
	}
	w := _Walker{
		metrics               = Function_Metrics{cyclomatic = 1},
		count_cyclomatic      = true,
		stop_at_all_callables = true,
	}
	_walk_expr(&w, expr, 0)
	return w.metrics
}

// Compute complexity metrics for top-level statements of a Program.
// Stops at ALL callables so sibling top-level functions/callbacks never sum together.
@(require_results)
compute_program_top_level_metrics :: proc "contextless" (prog: ^ast.Program) -> Function_Metrics {
	if prog == nil || len(prog.body) == 0 {
		return {}
	}
	return compute_stmts_top_level_metrics(prog.body)
}

// Unwrap parentheses and TypeScript type-assertion wrappers around an expression.
@(require_results)
unwrap_expr :: proc "contextless" (e: ast.Expr) -> ast.Expr {
	cur := e
	for _ in 0 ..< MAX_WALK_DEPTH {
		#partial switch n in cur {
		case ^ast.Paren_Expr:
			if n == nil {
				return nil
			}
			cur = n.expression
		case ^ast.Ts_As_Expr:
			if n == nil {
				return nil
			}
			cur = n.expression
		case ^ast.Ts_Satisfies_Expr:
			if n == nil {
				return nil
			}
			cur = n.expression
		case ^ast.Ts_Type_Assertion:
			if n == nil {
				return nil
			}
			cur = n.expression
		case ^ast.Ts_Non_Null_Expr:
			if n == nil {
				return nil
			}
			cur = n.expression
		case ^ast.Ts_Instantiation_Expr:
			if n == nil {
				return nil
			}
			cur = n.expression
		case:
			return cur
		}
	}
	return cur
}

// Returns true iff the unwrapped expression is a Function_Node or Arrow_Function_Expr.
@(require_results)
is_callable_expr :: proc "contextless" (e: ast.Expr) -> bool {
	if e == nil {
		return false
	}
	u := unwrap_expr(e)
	#partial switch n in u {
	case ^ast.Arrow_Function_Expr:
		return n != nil
	case ^ast.Function_Node:
		return n != nil
	}
	return false
}

// =============================================================================
// Internal Helpers
// =============================================================================

@(private = "file", require_results)
_count_params :: proc "contextless" (params: ^ast.Formal_Parameters) -> u32 {
	if params == nil {
		return 0
	}
	n := u32(len(params.items))
	if params.rest != nil {
		n += 1
	}
	return n
}

@(private = "file")
_record_nesting :: #force_inline proc "contextless" (w: ^_Walker, level: u32) {
	if level > w.metrics.max_nesting {
		w.metrics.max_nesting = level
	}
}

@(private = "file", require_results)
_logical_op_state :: #force_inline proc "contextless" (op: syntax.Logical_Op) -> _Logical_Op_State {
	switch op {
	case .Or:
		return .Or
	case .And:
		return .And
	case .Coalesce:
		return .Coalesce
	}
	return .None
}

@(private = "file", require_results)
_unwrap_callee :: proc "contextless" (e: ast.Expr) -> ast.Expr {
	cur := e
	for _ in 0 ..< MAX_WALK_DEPTH {
		#partial switch n in cur {
		case ^ast.Paren_Expr:
			if n == nil {
				return nil
			}
			cur = n.expression
		case ^ast.Chain_Expr:
			if n == nil {
				return nil
			}
			switch ce in n.expression {
			case ^ast.Call_Expr:
				cur = ce
			case ^ast.Ts_Non_Null_Expr:
				cur = ce
			case ^ast.Computed_Member_Expr:
				cur = ce
			case ^ast.Static_Member_Expr:
				cur = ce
			case ^ast.Private_Field_Expr:
				cur = ce
			case:
				return nil
			}
		case ^ast.Ts_Non_Null_Expr:
			if n == nil {
				return nil
			}
			cur = n.expression
		case ^ast.Ts_As_Expr:
			if n == nil {
				return nil
			}
			cur = n.expression
		case ^ast.Ts_Satisfies_Expr:
			if n == nil {
				return nil
			}
			cur = n.expression
		case ^ast.Ts_Type_Assertion:
			if n == nil {
				return nil
			}
			cur = n.expression
		case ^ast.Ts_Instantiation_Expr:
			if n == nil {
				return nil
			}
			cur = n.expression
		case:
			return cur
		}
	}
	return cur
}

@(private = "file", require_results)
_is_this_expr :: proc "contextless" (e: ast.Expr) -> bool {
	u := _unwrap_callee(e)
	if t, ok := u.(^ast.This_Expr); ok && t != nil {
		return true
	}
	return false
}

@(private = "file", require_results)
_is_recursive_call :: proc "contextless" (callee: ast.Expr, self_name: string, is_method: bool) -> bool {
	if len(self_name) == 0 || callee == nil {
		return false
	}
	u := _unwrap_callee(callee)
	#partial switch c in u {
	case ^ast.Ident_Ref:
		if !is_method && c != nil && self_name[0] != '#' && c.name == self_name {
			return true
		}
	case ^ast.Static_Member_Expr:
		if is_method && c != nil && self_name[0] != '#' && _is_this_expr(c.object) {
			if c.property.name == self_name {
				return true
			}
		}
	case ^ast.Private_Field_Expr:
		if is_method && c != nil && c.field != nil && self_name[0] == '#' && _is_this_expr(c.object) {
			if c.field.name == self_name[1:] {
				return true
			}
		}
	}
	return false
}

@(private = "file")
_walk_params :: proc "contextless" (w: ^_Walker, params: ^ast.Formal_Parameters, depth: u32) {
	if params == nil || depth >= MAX_WALK_DEPTH {
		return
	}
	for &item in params.items {
		_walk_pattern(w, item.pattern, depth + 1)
		if item.initializer != nil {
			_walk_expr(w, item.initializer, depth + 1)
		}
	}
	if params.rest != nil && params.rest.rest != nil {
		_walk_pattern(w, params.rest.rest.argument, depth + 1)
	}
}

@(private = "file")
_walk_pattern :: proc "contextless" (w: ^_Walker, pat: ast.Binding_Pattern, depth: u32) {
	if pat == nil || depth >= MAX_WALK_DEPTH {
		return
	}
	switch p in pat {
	case ^ast.Invalid_Binding, ^ast.Binding_Ident:
	case ^ast.Assignment_Pattern:
		if p != nil {
			_walk_pattern(w, p.left, depth + 1)
			if p.right != nil {
				_walk_expr(w, p.right, depth + 1)
			}
		}
	case ^ast.Object_Pattern:
		if p != nil {
			for &prop in p.properties {
				if prop.computed && prop.key != nil {
					if ke, ok := ast.property_key_as_expr(prop.key); ok {
						_walk_expr(w, ke, depth + 1)
					}
				}
				_walk_pattern(w, prop.value, depth + 1)
			}
			if p.rest != nil {
				_walk_pattern(w, p.rest.argument, depth + 1)
			}
		}
	case ^ast.Array_Pattern:
		if p != nil {
			for elem in p.elements {
				switch e in elem {
				case ^ast.Elision:
				case ast.Binding_Pattern:
					_walk_pattern(w, e, depth + 1)
				}
			}
			if p.rest != nil {
				_walk_pattern(w, p.rest.argument, depth + 1)
			}
		}
	}
}

@(private = "file")
_walk_assign_target :: proc "contextless" (w: ^_Walker, target: ast.Assign_Target, depth: u32) {
	if target == nil || depth >= MAX_WALK_DEPTH {
		return
	}
	switch t in target {
	case ^ast.Invalid_Expr, ^ast.Ident_Ref:
	case ^ast.Computed_Member_Expr:
		if t != nil {
			_walk_expr(w, t.object, depth + 1)
			_walk_expr(w, t.expression, depth + 1)
		}
	case ^ast.Static_Member_Expr:
		if t != nil {
			_walk_expr(w, t.object, depth + 1)
		}
	case ^ast.Private_Field_Expr:
		if t != nil {
			_walk_expr(w, t.object, depth + 1)
		}
	case ^ast.Ts_As_Expr:
		if t != nil {
			_walk_expr(w, t.expression, depth + 1)
		}
	case ^ast.Ts_Satisfies_Expr:
		if t != nil {
			_walk_expr(w, t.expression, depth + 1)
		}
	case ^ast.Ts_Non_Null_Expr:
		if t != nil {
			_walk_expr(w, t.expression, depth + 1)
		}
	case ^ast.Ts_Type_Assertion:
		if t != nil {
			_walk_expr(w, t.expression, depth + 1)
		}
	case ^ast.Array_Assign_Target:
		if t != nil {
			for elem in t.elements {
				switch e in elem {
				case ^ast.Elision:
				case ^ast.Assign_Target_With_Default:
					if e != nil {
						_walk_assign_target(w, e.binding, depth + 1)
						_walk_expr(w, e.init, depth + 1)
					}
				case ast.Assign_Target:
					_walk_assign_target(w, e, depth + 1)
				}
			}
			if t.rest != nil {
				_walk_assign_target(w, t.rest.target, depth + 1)
			}
		}
	case ^ast.Object_Assign_Target:
		if t != nil {
			for prop in t.properties {
				switch p in prop {
				case ^ast.Assign_Target_Property_Ident:
					if p != nil && p.init != nil {
						_walk_expr(w, p.init, depth + 1)
					}
				case ^ast.Assign_Target_Property_Property:
					if p != nil {
						if p.computed && p.name != nil {
							if ke, ok := ast.property_key_as_expr(p.name); ok {
								_walk_expr(w, ke, depth + 1)
							}
						}
						switch b in p.binding {
						case ^ast.Assign_Target_With_Default:
							if b != nil {
								_walk_assign_target(w, b.binding, depth + 1)
								_walk_expr(w, b.init, depth + 1)
							}
						case ast.Assign_Target:
							_walk_assign_target(w, b, depth + 1)
						}
					}
				}
			}
			if t.rest != nil {
				_walk_assign_target(w, t.rest.target, depth + 1)
			}
		}
	}
}

@(private = "file")
_walk_simple_assign_target :: proc "contextless" (
	w: ^_Walker,
	target: ast.Simple_Assign_Target,
	depth: u32,
) {
	if target == nil || depth >= MAX_WALK_DEPTH {
		return
	}
	switch t in target {
	case ^ast.Invalid_Expr, ^ast.Ident_Ref:
	case ^ast.Computed_Member_Expr:
		if t != nil {
			_walk_expr(w, t.object, depth + 1)
			_walk_expr(w, t.expression, depth + 1)
		}
	case ^ast.Static_Member_Expr:
		if t != nil {
			_walk_expr(w, t.object, depth + 1)
		}
	case ^ast.Private_Field_Expr:
		if t != nil {
			_walk_expr(w, t.object, depth + 1)
		}
	case ^ast.Ts_As_Expr:
		if t != nil {
			_walk_expr(w, t.expression, depth + 1)
		}
	case ^ast.Ts_Satisfies_Expr:
		if t != nil {
			_walk_expr(w, t.expression, depth + 1)
		}
	case ^ast.Ts_Non_Null_Expr:
		if t != nil {
			_walk_expr(w, t.expression, depth + 1)
		}
	case ^ast.Ts_Type_Assertion:
		if t != nil {
			_walk_expr(w, t.expression, depth + 1)
		}
	}
}

@(private = "file")
_walk_stmts :: proc "contextless" (w: ^_Walker, stmts: []ast.Stmt, depth: u32) {
	if depth >= MAX_WALK_DEPTH {
		return
	}
	for s in stmts {
		_walk_stmt(w, s, depth)
	}
}

@(private = "file")
_walk_stmt :: proc "contextless" (w: ^_Walker, stmt: ast.Stmt, depth: u32) {
	if stmt == nil || depth >= MAX_WALK_DEPTH {
		return
	}
	switch s in stmt {
	case ^ast.Invalid_Stmt,
	     ^ast.Empty_Stmt,
	     ^ast.Debugger_Stmt,
	     ^ast.Function_Node,
	     ^ast.Ts_Type_Alias_Declaration,
	     ^ast.Ts_Interface_Declaration,
	     ^ast.Ts_Import_Equals_Declaration,
	     ^ast.Import_Declaration,
	     ^ast.Export_Named_Declaration,
	     ^ast.Export_From_Declaration,
	     ^ast.Export_All_Declaration,
	     ^ast.Ts_Namespace_Export_Declaration:
		// Separate callable units (Function_Node) and type/module declarations stop here.

	case ^ast.Class_Node:
		// Nested Class_Node bodies are separate units; only super_class executes in enclosing scope.
		if s != nil && s.super_class != nil && !is_callable_expr(s.super_class) {
			_walk_expr(w, s.super_class, depth + 1)
		}

	case ^ast.Block_Stmt:
		if s != nil {
			_walk_stmts(w, s.body, depth + 1)
		}

	case ^ast.Expr_Stmt:
		if s != nil {
			_walk_expr(w, s.expression, depth + 1)
		}

	case ^ast.Variable_Declaration:
		if s != nil {
			for &d in s.declarations {
				_walk_pattern(w, d.binding, depth + 1)
				if d.init != nil && !is_callable_expr(d.init) {
					_walk_expr(w, d.init, depth + 1)
				}
			}
		}

	case ^ast.If_Stmt:
		if s == nil {
			return
		}
		// Initial `if`: structural (+1 + cog_nesting).
		w.metrics.cognitive += 1 + w.cog_nesting
		if w.count_cyclomatic {
			w.metrics.cyclomatic += 1
		}
		_walk_expr(w, s.test, depth + 1)

		saved_cog := w.cog_nesting
		saved_struct := w.struct_nesting
		w.cog_nesting = saved_cog + 1
		w.struct_nesting = saved_struct + 1
		_record_nesting(w, w.struct_nesting)
		_walk_stmt(w, s.consequent, depth + 1)
		w.cog_nesting = saved_cog
		w.struct_nesting = saved_struct

		// Iterative `else if` / `else` chain stays at saved_cog / saved_struct.
		alt := s.alternate
		for alt != nil {
			if else_if, is_if := alt.(^ast.If_Stmt); is_if {
				if else_if == nil {
					break
				}
				// Hybrid: +1, NO nesting penalty.
				w.metrics.cognitive += 1
				if w.count_cyclomatic {
					w.metrics.cyclomatic += 1
				}
				_walk_expr(w, else_if.test, depth + 1)

				w.cog_nesting = saved_cog + 1
				w.struct_nesting = saved_struct + 1
				_record_nesting(w, w.struct_nesting)
				_walk_stmt(w, else_if.consequent, depth + 1)
				w.cog_nesting = saved_cog
				w.struct_nesting = saved_struct

				alt = else_if.alternate
			} else {
				// Hybrid `else`: +1, NO nesting penalty.
				w.metrics.cognitive += 1
				w.cog_nesting = saved_cog + 1
				w.struct_nesting = saved_struct + 1
				_record_nesting(w, w.struct_nesting)
				_walk_stmt(w, alt, depth + 1)
				w.cog_nesting = saved_cog
				w.struct_nesting = saved_struct
				break
			}
		}

	case ^ast.Do_While_Stmt:
		if s == nil {
			return
		}
		w.metrics.cognitive += 1 + w.cog_nesting
		if w.count_cyclomatic {
			w.metrics.cyclomatic += 1
		}
		saved_cog := w.cog_nesting
		saved_struct := w.struct_nesting
		w.cog_nesting = saved_cog + 1
		w.struct_nesting = saved_struct + 1
		_record_nesting(w, w.struct_nesting)
		_walk_stmt(w, s.body, depth + 1)
		w.cog_nesting = saved_cog
		w.struct_nesting = saved_struct
		_walk_expr(w, s.test, depth + 1)

	case ^ast.While_Stmt:
		if s == nil {
			return
		}
		w.metrics.cognitive += 1 + w.cog_nesting
		if w.count_cyclomatic {
			w.metrics.cyclomatic += 1
		}
		_walk_expr(w, s.test, depth + 1)
		saved_cog := w.cog_nesting
		saved_struct := w.struct_nesting
		w.cog_nesting = saved_cog + 1
		w.struct_nesting = saved_struct + 1
		_record_nesting(w, w.struct_nesting)
		_walk_stmt(w, s.body, depth + 1)
		w.cog_nesting = saved_cog
		w.struct_nesting = saved_struct

	case ^ast.For_Stmt:
		if s == nil {
			return
		}
		w.metrics.cognitive += 1 + w.cog_nesting
		if w.count_cyclomatic {
			w.metrics.cyclomatic += 1
		}
		switch init in s.init {
		case ^ast.Variable_Declaration:
			if init != nil {
				_walk_stmt(w, init, depth + 1)
			}
		case ast.Expr:
			_walk_expr(w, init, depth + 1)
		}
		_walk_expr(w, s.test, depth + 1)
		_walk_expr(w, s.update, depth + 1)
		saved_cog := w.cog_nesting
		saved_struct := w.struct_nesting
		w.cog_nesting = saved_cog + 1
		w.struct_nesting = saved_struct + 1
		_record_nesting(w, w.struct_nesting)
		_walk_stmt(w, s.body, depth + 1)
		w.cog_nesting = saved_cog
		w.struct_nesting = saved_struct

	case ^ast.For_In_Stmt:
		if s == nil {
			return
		}
		w.metrics.cognitive += 1 + w.cog_nesting
		if w.count_cyclomatic {
			w.metrics.cyclomatic += 1
		}
		switch left in s.left {
		case ^ast.Variable_Declaration:
			if left != nil {
				_walk_stmt(w, left, depth + 1)
			}
		case ast.Assign_Target:
			_walk_assign_target(w, left, depth + 1)
		}
		_walk_expr(w, s.right, depth + 1)
		saved_cog := w.cog_nesting
		saved_struct := w.struct_nesting
		w.cog_nesting = saved_cog + 1
		w.struct_nesting = saved_struct + 1
		_record_nesting(w, w.struct_nesting)
		_walk_stmt(w, s.body, depth + 1)
		w.cog_nesting = saved_cog
		w.struct_nesting = saved_struct

	case ^ast.For_Of_Stmt:
		if s == nil {
			return
		}
		w.metrics.cognitive += 1 + w.cog_nesting
		if w.count_cyclomatic {
			w.metrics.cyclomatic += 1
		}
		switch left in s.left {
		case ^ast.Variable_Declaration:
			if left != nil {
				_walk_stmt(w, left, depth + 1)
			}
		case ast.Assign_Target:
			_walk_assign_target(w, left, depth + 1)
		}
		_walk_expr(w, s.right, depth + 1)
		saved_cog := w.cog_nesting
		saved_struct := w.struct_nesting
		w.cog_nesting = saved_cog + 1
		w.struct_nesting = saved_struct + 1
		_record_nesting(w, w.struct_nesting)
		_walk_stmt(w, s.body, depth + 1)
		w.cog_nesting = saved_cog
		w.struct_nesting = saved_struct

	case ^ast.Continue_Stmt:
		if s != nil && s.label != nil {
			w.metrics.cognitive += 1
		}

	case ^ast.Break_Stmt:
		if s != nil && s.label != nil {
			w.metrics.cognitive += 1
		}

	case ^ast.Return_Stmt:
		if s != nil && s.argument != nil {
			_walk_expr(w, s.argument, depth + 1)
		}

	case ^ast.With_Stmt:
		if s == nil {
			return
		}
		_walk_expr(w, s.object, depth + 1)
		saved_struct := w.struct_nesting
		w.struct_nesting = saved_struct + 1
		_record_nesting(w, w.struct_nesting)
		_walk_stmt(w, s.body, depth + 1)
		w.struct_nesting = saved_struct

	case ^ast.Switch_Stmt:
		if s == nil {
			return
		}
		// Whole switch = +1 + cog_nesting; flat cases = +0 cognitive, +1 cyclomatic per `case`.
		w.metrics.cognitive += 1 + w.cog_nesting
		_walk_expr(w, s.discriminant, depth + 1)

		saved_cog := w.cog_nesting
		saved_struct := w.struct_nesting
		if len(s.cases) > 0 {
			_record_nesting(w, saved_struct + 1)
		}
		for c in s.cases {
			if c == nil {
				continue
			}
			if c.test != nil {
				if w.count_cyclomatic {
					w.metrics.cyclomatic += 1
				}
				_walk_expr(w, c.test, depth + 1)
			}
			w.cog_nesting = saved_cog + 1
			w.struct_nesting = saved_struct + 1
			_walk_stmts(w, c.consequent, depth + 1)
			w.cog_nesting = saved_cog
			w.struct_nesting = saved_struct
		}

	case ^ast.Labeled_Stmt:
		if s != nil {
			_walk_stmt(w, s.body, depth + 1)
		}

	case ^ast.Throw_Stmt:
		if s != nil {
			_walk_expr(w, s.argument, depth + 1)
		}

	case ^ast.Try_Stmt:
		if s == nil {
			return
		}
		// `try` block: +0, no nesting bump.
		if s.block != nil {
			_walk_stmts(w, s.block.body, depth + 1)
		}
		// `catch` clause: structural +1 + cog_nesting, +1 cyclomatic, +1 nesting.
		if s.handler != nil {
			w.metrics.cognitive += 1 + w.cog_nesting
			if w.count_cyclomatic {
				w.metrics.cyclomatic += 1
			}
			saved_cog := w.cog_nesting
			saved_struct := w.struct_nesting
			w.cog_nesting = saved_cog + 1
			w.struct_nesting = saved_struct + 1
			_record_nesting(w, w.struct_nesting)
			if s.handler.param != nil {
				_walk_pattern(w, s.handler.param.pattern, depth + 1)
			}
			if s.handler.body != nil {
				_walk_stmts(w, s.handler.body.body, depth + 1)
			}
			w.cog_nesting = saved_cog
			w.struct_nesting = saved_struct
		}
		// `finally` block: +0, no nesting bump.
		if s.finalizer != nil {
			_walk_stmts(w, s.finalizer.body, depth + 1)
		}

	case ^ast.Ts_Enum_Declaration:
		if s != nil && !s.declare && s.body != nil {
			for m in s.body.members {
				if m != nil && m.initializer != nil {
					_walk_expr(w, m.initializer, depth + 1)
				}
			}
		}

	case ^ast.Ts_Module_Declaration:
		if s != nil && !s.declare {
			if blk, ok := s.body.(^ast.Ts_Module_Block); ok && blk != nil {
				_walk_stmts(w, blk.body, depth + 1)
			}
		}

	case ^ast.Export_Declaration:
		if s != nil && s.declaration != nil {
			_walk_stmt(w, ast.decl_to_stmt(s.declaration), depth + 1)
		}

	case ^ast.Export_Default_Declaration:
		if s == nil {
			return
		}
		switch d in s.declaration {
		case ^ast.Function_Node, ^ast.Class_Node, ^ast.Ts_Interface_Declaration:
			// Separate callable/class/type unit.
		case ast.Expr:
			if !is_callable_expr(d) {
				_walk_expr(w, d, depth + 1)
			}
		}

	case ^ast.Ts_Export_Assignment:
		if s != nil && !is_callable_expr(s.expression) {
			_walk_expr(w, s.expression, depth + 1)
		}
	}
}

@(private = "file")
_walk_expr :: proc "contextless" (w: ^_Walker, expr: ast.Expr, depth: u32) {
	last_op := _Logical_Op_State.None
	_walk_expr_logical(w, expr, &last_op, depth)
}

@(private = "file")
_walk_expr_logical :: proc "contextless" (
	w: ^_Walker,
	expr: ast.Expr,
	last_op: ^_Logical_Op_State,
	depth: u32,
) {
	if expr == nil || depth >= MAX_WALK_DEPTH {
		return
	}
	switch e in expr {
	case ^ast.Invalid_Expr,
	     ^ast.Host_Expr,
	     ^ast.Boolean_Literal,
	     ^ast.Null_Literal,
	     ^ast.Numeric_Literal,
	     ^ast.BigInt_Literal,
	     ^ast.String_Literal,
	     ^ast.RegExp_Literal,
	     ^ast.Ident_Ref,
	     ^ast.This_Expr,
	     ^ast.Super_Expr,
	     ^ast.Import_Meta,
	     ^ast.New_Target:

	case ^ast.Logical_Expr:
		if e == nil {
			return
		}
		if w.count_cyclomatic {
			w.metrics.cyclomatic += 1
		}
		// In-order traversal: left -> op -> right with shared mutable last_op.
		_walk_expr_logical(w, e.left, last_op, depth + 1)
		op_state := _logical_op_state(e.op)
		if last_op^ != op_state {
			w.metrics.cognitive += 1
			last_op^ = op_state
		}
		_walk_expr_logical(w, e.right, last_op, depth + 1)

	case ^ast.Paren_Expr:
		if e != nil {
			// Unwrap parentheses inside logical operator chains without resetting last_op.
			_walk_expr_logical(w, e.expression, last_op, depth + 1)
		}

	case ^ast.Conditional_Expr:
		if e == nil {
			return
		}
		// Structural (+1 + cog_nesting); ternary increments cognitive nesting ONLY, NOT max_nesting!
		w.metrics.cognitive += 1 + w.cog_nesting
		if w.count_cyclomatic {
			w.metrics.cyclomatic += 1
		}
		_walk_expr(w, e.test, depth + 1)
		saved_cog := w.cog_nesting
		w.cog_nesting = saved_cog + 1
		_walk_expr(w, e.consequent, depth + 1)
		_walk_expr(w, e.alternate, depth + 1)
		w.cog_nesting = saved_cog

	case ^ast.Assignment_Expr:
		if e == nil {
			return
		}
		if syntax.assignment_op_is_logical(e.op) {
			w.metrics.cognitive += 1
			if w.count_cyclomatic {
				w.metrics.cyclomatic += 1
			}
		}
		_walk_assign_target(w, e.left, depth + 1)
		// Callable RHS (`exports.foo = () => {}`) is a separate callable unit: STOP.
		if !is_callable_expr(e.right) {
			_walk_expr(w, e.right, depth + 1)
		}

	case ^ast.Call_Expr:
		if e == nil {
			return
		}
		_walk_call_expr(w, e, depth)

	case ^ast.Chain_Expr:
		if e == nil {
			return
		}
		switch ce in e.expression {
		case ^ast.Call_Expr:
			if ce != nil {
				_walk_call_expr(w, ce, depth + 1)
			}
		case ^ast.Ts_Non_Null_Expr:
			if ce != nil {
				_walk_expr(w, ce.expression, depth + 1)
			}
		case ^ast.Computed_Member_Expr:
			if ce != nil {
				_walk_expr(w, ce.object, depth + 1)
				_walk_expr(w, ce.expression, depth + 1)
			}
		case ^ast.Static_Member_Expr:
			if ce != nil {
				_walk_expr(w, ce.object, depth + 1)
			}
		case ^ast.Private_Field_Expr:
			if ce != nil {
				_walk_expr(w, ce.object, depth + 1)
			}
		}

	case ^ast.Arrow_Function_Expr:
		if e == nil || w.stop_at_all_callables {
			return
		}
		// Inline anonymous callback: +0 base cognitive, +1 nesting, NO cyclomatic descent.
		saved_cog := w.cog_nesting
		saved_struct := w.struct_nesting
		saved_cyc := w.count_cyclomatic
		w.cog_nesting = saved_cog + 1
		w.struct_nesting = saved_struct + 1
		w.count_cyclomatic = false
		_walk_params(w, e.params, depth + 1)
		switch b in e.body {
		case ^ast.Function_Body:
			// Block-bodied inline callback increments & updates max_nesting.
			_record_nesting(w, w.struct_nesting)
			if b != nil {
				_walk_stmts(w, b.statements, depth + 1)
			}
		case ast.Expr:
			// Expression-bodied inline arrow increments internal nesting WITHOUT updating max_nesting itself.
			_walk_expr(w, b, depth + 1)
		}
		w.cog_nesting = saved_cog
		w.struct_nesting = saved_struct
		w.count_cyclomatic = saved_cyc

	case ^ast.Function_Node:
		if e == nil || e.body == nil || w.stop_at_all_callables {
			return
		}
		// Inline function expression callback: +0 base cognitive, +1 nesting, NO cyclomatic descent.
		saved_cog := w.cog_nesting
		saved_struct := w.struct_nesting
		saved_cyc := w.count_cyclomatic
		saved_is_method := w.is_method
		w.cog_nesting = saved_cog + 1
		w.struct_nesting = saved_struct + 1
		w.count_cyclomatic = false
		w.is_method = false
		_record_nesting(w, w.struct_nesting)
		_walk_params(w, e.params, depth + 1)
		_walk_stmts(w, e.body.statements, depth + 1)
		w.cog_nesting = saved_cog
		w.struct_nesting = saved_struct
		w.count_cyclomatic = saved_cyc
		w.is_method = saved_is_method

	case ^ast.Class_Node:
		if e != nil && e.super_class != nil && !is_callable_expr(e.super_class) {
			_walk_expr(w, e.super_class, depth + 1)
		}

	case ^ast.Object_Expr:
		if e == nil {
			return
		}
		for prop in e.properties {
			switch p in prop {
			case ^ast.Object_Method_Property:
				// Separate callable unit: STOP on value; walk computed key only.
				if p != nil && .Computed in p.flags && p.key != nil {
					if ke, ok := ast.property_key_as_expr(p.key); ok {
						_walk_expr(w, ke, depth + 1)
					}
				}
			case ^ast.Object_Property:
				if p != nil {
					if .Computed in p.flags && p.key != nil {
						if ke, ok := ast.property_key_as_expr(p.key); ok {
							_walk_expr(w, ke, depth + 1)
						}
					}
					// Callable Object_Property is a separate callable unit: STOP.
					if !is_callable_expr(p.value) {
						_walk_expr(w, p.value, depth + 1)
					}
				}
			case ^ast.Spread_Element:
				if p != nil {
					_walk_expr(w, p.argument, depth + 1)
				}
			}
		}

	case ^ast.Array_Expr:
		if e == nil {
			return
		}
		for elem in e.elements {
			if sp, is_sp := elem.(^ast.Spread_Element); is_sp {
				if sp != nil {
					_walk_expr(w, sp.argument, depth + 1)
				}
			} else if ae, ok := ast.array_elem_as_expr(elem); ok {
				_walk_expr(w, ae, depth + 1)
			}
		}

	case ^ast.Template_Literal:
		if e != nil {
			for ex in e.expressions {
				_walk_expr(w, ex, depth + 1)
			}
		}

	case ^ast.Tagged_Template_Expr:
		if e != nil {
			_walk_expr(w, e.tag, depth + 1)
			if e.quasi != nil {
				for ex in e.quasi.expressions {
					_walk_expr(w, ex, depth + 1)
				}
			}
		}

	case ^ast.Computed_Member_Expr:
		if e != nil {
			_walk_expr(w, e.object, depth + 1)
			_walk_expr(w, e.expression, depth + 1)
		}

	case ^ast.Static_Member_Expr:
		if e != nil {
			_walk_expr(w, e.object, depth + 1)
		}

	case ^ast.Private_Field_Expr:
		if e != nil {
			_walk_expr(w, e.object, depth + 1)
		}

	case ^ast.New_Expr:
		if e != nil {
			_walk_expr(w, e.callee, depth + 1)
			_walk_arguments(w, e.arguments, depth + 1)
		}

	case ^ast.Update_Expr:
		if e != nil {
			_walk_simple_assign_target(w, e.argument, depth + 1)
		}

	case ^ast.Unary_Expr:
		if e != nil {
			// Resets logical operator chain (e.g. `!(a && b)` starts fresh).
			_walk_expr(w, e.argument, depth + 1)
		}

	case ^ast.Binary_Expr:
		if e != nil {
			_walk_expr(w, e.left, depth + 1)
			_walk_expr(w, e.right, depth + 1)
		}

	case ^ast.Private_In_Expr:
		if e != nil {
			_walk_expr(w, e.right, depth + 1)
		}

	case ^ast.Sequence_Expr:
		if e != nil {
			for ex in e.expressions {
				_walk_expr(w, ex, depth + 1)
			}
		}

	case ^ast.Await_Expr:
		if e != nil {
			_walk_expr(w, e.argument, depth + 1)
		}

	case ^ast.Yield_Expr:
		if e != nil {
			_walk_expr(w, e.argument, depth + 1)
		}

	case ^ast.Import_Expr:
		if e != nil {
			_walk_expr(w, e.source, depth + 1)
			_walk_expr(w, e.options, depth + 1)
		}

	case ^ast.V8_Intrinsic_Expr:
		if e != nil {
			_walk_arguments(w, e.arguments, depth + 1)
		}

	case ^ast.Ts_As_Expr:
		if e != nil {
			_walk_expr_logical(w, e.expression, last_op, depth + 1)
		}

	case ^ast.Ts_Satisfies_Expr:
		if e != nil {
			_walk_expr_logical(w, e.expression, last_op, depth + 1)
		}

	case ^ast.Ts_Type_Assertion:
		if e != nil {
			_walk_expr_logical(w, e.expression, last_op, depth + 1)
		}

	case ^ast.Ts_Non_Null_Expr:
		if e != nil {
			_walk_expr_logical(w, e.expression, last_op, depth + 1)
		}

	case ^ast.Ts_Instantiation_Expr:
		if e != nil {
			_walk_expr(w, e.expression, depth + 1)
		}

	case ^ast.Jsx_Element:
		if e != nil {
			_walk_jsx_element(w, e, depth + 1)
		}

	case ^ast.Jsx_Fragment:
		if e != nil {
			_walk_jsx_children(w, e.children, depth + 1)
		}
	}
}

@(private = "file")
_walk_call_expr :: proc "contextless" (w: ^_Walker, call: ^ast.Call_Expr, depth: u32) {
	if _is_recursive_call(call.callee, w.self_name, w.is_method) {
		w.metrics.cognitive += 1
	}
	_walk_expr(w, call.callee, depth + 1)
	_walk_arguments(w, call.arguments, depth + 1)
}

@(private = "file")
_walk_arguments :: proc "contextless" (w: ^_Walker, args: []ast.Argument, depth: u32) {
	if depth >= MAX_WALK_DEPTH {
		return
	}
	for arg in args {
		if sp, is_sp := arg.(^ast.Spread_Element); is_sp {
			if sp != nil {
				_walk_expr(w, sp.argument, depth + 1)
			}
		} else if ae, ok := ast.argument_as_expr(arg); ok {
			_walk_expr(w, ae, depth + 1)
		}
	}
}

@(private = "file")
_walk_jsx_element :: proc "contextless" (w: ^_Walker, el: ^ast.Jsx_Element, depth: u32) {
	if el == nil || depth >= MAX_WALK_DEPTH {
		return
	}
	for &attr in el.opening_element.attributes {
		switch attr.kind {
		case .Boolean, .String:
		case .Expr:
			if attr.value.expr != nil {
				_walk_expr(w, attr.value.expr, depth + 1)
			}
		case .Element:
			_walk_jsx_element(w, attr.value.element, depth + 1)
		case .Fragment:
			if attr.value.fragment != nil {
				_walk_jsx_children(w, attr.value.fragment.children, depth + 1)
			}
		case .Spread:
			if attr.value.spread != nil {
				_walk_expr(w, attr.value.spread.argument, depth + 1)
			}
		}
	}
	_walk_jsx_children(w, el.children, depth + 1)
}

@(private = "file")
_walk_jsx_children :: proc "contextless" (w: ^_Walker, children: []ast.Jsx_Child, depth: u32) {
	if depth >= MAX_WALK_DEPTH {
		return
	}
	for &child in children {
		switch child.kind {
		case .Text:
		case .Element:
			_walk_jsx_element(w, child.payload.element, depth + 1)
		case .Fragment:
			if child.payload.fragment != nil {
				_walk_jsx_children(w, child.payload.fragment.children, depth + 1)
			}
		case .Expression_Container:
			if child.payload.expr != nil {
				_walk_expr(w, child.payload.expr, depth + 1)
			}
		case .Spread_Child:
			if child.payload.spread != nil {
				_walk_expr(w, child.payload.spread.expression, depth + 1)
			}
		}
	}
}
