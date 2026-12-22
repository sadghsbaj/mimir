#+vet explicit-allocators
package lint_js

import "core:fmt"
import "mimir:ast"
import "mimir:complexity"
import "mimir:diag"
import sp "mimir:span"
import lint_core "mimir_lint:core"

// Thresholds for 2-tier complexity rules (`complexity/max-cognitive`, `complexity/max-nesting`).
// Zero fields fall back to canonical defaults {15, 25, 4, 6}.
Complexity_Thresholds :: struct {
	cognitive_warn:  int,
	cognitive_error: int,
	nesting_warn:    int,
	nesting_error:   int,
}

@(private = "file")
_Resolved_Complexity :: struct {
	cog_warn:     int,
	cog_err:      int,
	nest_warn:    int,
	nest_err:     int,
	check_cog:    bool,
	check_nst:    bool,
	is_test_file: bool,
}

@(private = "file", require_results)
_is_test_file_path :: proc "contextless" (path: string) -> bool {
	if len(path) == 0 {
		return false
	}
	seg_start := 0
	for i := 0; i <= len(path); i += 1 {
		is_end := i == len(path)
		if is_end || path[i] == '/' || path[i] == '\\' {
			seg := path[seg_start:i]
			if !is_end {
				if seg == "__tests__" || seg == "tests" {
					return true
				}
			} else if len(seg) > 6 {
				// Match `*.test.*` or `*.spec.*` in basename.
				for j := 1; j + 6 <= len(seg); j += 1 {
					if seg[j] == '.' {
						if (seg[j:j + 6] == ".test." || seg[j:j + 6] == ".spec.") && j + 6 < len(seg) {
							return true
						}
					}
				}
			}
			seg_start = i + 1
		}
	}
	return false
}

// Run complexity/max-cognitive (X13501) and complexity/max-nesting (X13502) across prog.
@(private = "package")
_check_complexity :: proc(l: ^_Linter) {
	if l.stopped || l.is_dts || l.prog == nil {
		return
	}
	check_cog := .Complexity_Max_Cognitive in l.enabled
	check_nst := .Complexity_Max_Nesting in l.enabled
	if !check_cog && !check_nst {
		return
	}

	th := l.opts.complexity
	cw := th.cognitive_warn if th.cognitive_warn > 0 else 15
	ce := th.cognitive_error if th.cognitive_error > 0 else 25
	nw := th.nesting_warn if th.nesting_warn > 0 else 4
	ne := th.nesting_error if th.nesting_error > 0 else 6
	if ce < cw {
		ce = cw
	}
	if ne < nw {
		ne = nw
	}

	rc := _Resolved_Complexity{
		cog_warn     = cw,
		cog_err      = ce,
		nest_warn    = nw,
		nest_err     = ne,
		check_cog    = check_cog,
		check_nst    = check_nst,
		is_test_file = _is_test_file_path(l.sf.path if l.sf != nil else ""),
	}

	// 1. Top-level statements (Astro frontmatter, Svelte <script>, JS/TS module code).
	// `compute_program_top_level_metrics` stops at ALL callables so sibling functions never sum.
	if len(l.prog.body) > 0 {
		top_m := complexity.compute_program_top_level_metrics(l.prog)
		if (rc.check_cog && int(top_m.cognitive) >= rc.cog_warn) ||
		   (rc.check_nst && int(top_m.max_nesting) >= rc.nest_warn) {
			anchor := _first_control_flow_stmt_span(l.prog.body)
			_cx_report(l, &rc, top_m, anchor)
		}
	}

	// 2. Discover and check every separate callable unit & top-level callback exactly once.
	_cx_walk_stmts(l, &rc, l.prog.body, false, 0)
}

@(private = "file")
_cx_report :: proc(
	l: ^_Linter,
	rc: ^_Resolved_Complexity,
	m: complexity.Function_Metrics,
	anchor: sp.Span,
) {
	if l.stopped || !sp.is_valid(anchor) {
		return
	}

	if rc.check_cog {
		if diag_sev, should_emit := _cx_resolve_severity(
			l.opts.rules,
			.Complexity_Max_Cognitive,
			int(m.cognitive),
			rc.cog_warn,
			rc.cog_err,
		); should_emit {
			exp_buf: [64]u8 = ---
			got_buf: [24]u8 = ---
			exp_str: string
			if lint_core.rule_has_explicit_override(l.opts.rules, .Complexity_Max_Cognitive) {
				exp_str = fmt.bprintf(exp_buf[:], "cognitive complexity < %d", rc.cog_warn)
			} else {
				exp_str = fmt.bprintf(exp_buf[:], "cognitive complexity < %d (error >= %d)", rc.cog_warn, rc.cog_err)
			}
			got_str := fmt.bprintf(got_buf[:], "%d", m.cognitive)
			_emit_diag_with_severity(
				l,
				.Complexity_Max_Cognitive,
				diag_sev,
				anchor,
				expected = exp_str,
				found    = got_str,
				hint     = "extract helpers or use early returns to flatten control flow",
			)
		}
	}

	if rc.check_nst {
		if diag_sev, should_emit := _cx_resolve_severity(
			l.opts.rules,
			.Complexity_Max_Nesting,
			int(m.max_nesting),
			rc.nest_warn,
			rc.nest_err,
		); should_emit {
			exp_buf: [64]u8 = ---
			got_buf: [24]u8 = ---
			exp_str: string
			if lint_core.rule_has_explicit_override(l.opts.rules, .Complexity_Max_Nesting) {
				exp_str = fmt.bprintf(exp_buf[:], "nesting depth < %d", rc.nest_warn)
			} else {
				exp_str = fmt.bprintf(exp_buf[:], "max nesting < %d (error >= %d)", rc.nest_warn, rc.nest_err)
			}
			got_str := fmt.bprintf(got_buf[:], "%d", m.max_nesting)
			_emit_diag_with_severity(
				l,
				.Complexity_Max_Nesting,
				diag_sev,
				anchor,
				expected = exp_str,
				found    = got_str,
				hint     = "use guard clauses / early returns to reduce nesting depth",
			)
		}
	}
}

// Exact 2-tier severity matrix:
// - sev == .Off                -> skip
// - !explicit: >= err_th -> .Error, >= warn_th -> .Warning
// - explicit && .Warning: >= warn_th -> .Warning (pinned; never auto-escalates)
// - explicit && .Error:   >= warn_th -> .Error
@(private = "file", require_results)
_cx_resolve_severity :: proc "contextless" (
	cfg: ^lint_core.Rule_Config,
	rule_id: lint_core.Rule_Id,
	val: int,
	warn_th: int,
	err_th: int,
) -> (diag.Severity, bool) {
	sev := lint_core.rule_severity(cfg, rule_id)
	if sev == .Off || val < warn_th {
		return .Warning, false
	}
	explicit := lint_core.rule_has_explicit_override(cfg, rule_id)
	if !explicit {
		if val >= err_th {
			return .Error, true
		}
		return .Warning, true
	}
	if sev == .Error {
		return .Error, true
	}
	return .Warning, true
}

@(private = "file", require_results)
_is_non_exec_header_stmt :: proc "contextless" (s: ast.Stmt) -> bool {
	#partial switch _ in s {
	case ^ast.Empty_Stmt,
	     ^ast.Import_Declaration,
	     ^ast.Ts_Import_Equals_Declaration,
	     ^ast.Ts_Type_Alias_Declaration,
	     ^ast.Ts_Interface_Declaration,
	     ^ast.Export_Named_Declaration,
	     ^ast.Export_From_Declaration,
	     ^ast.Export_All_Declaration,
	     ^ast.Ts_Namespace_Export_Declaration:
		return true
	}
	return false
}

@(private = "file", require_results)
_first_control_flow_stmt_span :: proc "contextless" (stmts: []ast.Stmt) -> sp.Span {
	// Pass 1: First control-flow statement.
	for s in stmts {
		#partial switch n in s {
		case ^ast.If_Stmt,
		     ^ast.For_Stmt,
		     ^ast.For_In_Stmt,
		     ^ast.For_Of_Stmt,
		     ^ast.While_Stmt,
		     ^ast.Do_While_Stmt,
		     ^ast.Switch_Stmt,
		     ^ast.Try_Stmt,
		     ^ast.With_Stmt:
			span := ast.stmt_span(s)
			if sp.is_valid(span) {
				return span
			}
		case ^ast.Labeled_Stmt:
			if n != nil {
				if sp.is_valid(n.span) {
					return n.span
				}
				span := ast.stmt_span(n.body)
				if sp.is_valid(span) {
					return span
				}
			}
		case ^ast.Block_Stmt:
			if n != nil {
				inner := _first_control_flow_stmt_span(n.body)
				if sp.is_valid(inner) {
					return inner
				}
			}
		}
	}
	// Pass 2: First non-import/non-type statement with non-zero expression-level complexity.
	for i in 0 ..< len(stmts) {
		s := stmts[i]
		if _is_non_exec_header_stmt(s) {
			continue
		}
		sm := complexity.compute_stmts_top_level_metrics(stmts[i:i + 1])
		if sm.cognitive > 0 || sm.max_nesting > 0 || sm.cyclomatic > 1 {
			span := ast.stmt_span(s)
			if sp.is_valid(span) {
				return span
			}
		}
	}
	// Pass 3: First non-import/non-type statement.
	for s in stmts {
		if _is_non_exec_header_stmt(s) {
			continue
		}
		span := ast.stmt_span(s)
		if sp.is_valid(span) {
			return span
		}
	}
	// Pass 4: First statement with a valid span.
	for s in stmts {
		span := ast.stmt_span(s)
		if sp.is_valid(span) {
			return span
		}
	}
	return sp.SPAN_NONE
}

@(private = "file", require_results)
_cx_anchor_span :: proc "contextless" (decl_span: sp.Span, name_span: sp.Span) -> sp.Span {
	if sp.is_valid(decl_span) && sp.is_valid(name_span) && decl_span.start <= name_span.end {
		return sp.from_bounds(decl_span.start, name_span.end)
	}
	if sp.is_valid(decl_span) {
		return decl_span
	}
	return name_span
}

@(private = "file", require_results)
_cx_format_private_name :: proc "contextless" (name: string, buf: []u8) -> string {
	if len(name) == 0 || len(name) + 1 > len(buf) {
		return ""
	}
	buf[0] = '#'
	copy(buf[1:1 + len(name)], name)
	return string(buf[:1 + len(name)])
}

@(private = "file", require_results)
_cx_property_key_name :: proc "contextless" (key: ast.Property_Key, buf: []u8) -> string {
	#partial switch k in key {
	case ^ast.Ident_Name:
		if k != nil {
			return k.name
		}
	case ^ast.Ident_Ref:
		if k != nil {
			return k.name
		}
	case ^ast.Private_Ident:
		if k != nil {
			return _cx_format_private_name(k.name, buf)
		}
	case ^ast.String_Literal:
		if k != nil {
			if s, ok := _string_lit_value(k); ok {
				return s
			}
		}
	}
	return ""
}

@(private = "file", require_results)
_cx_assign_target_info :: proc "contextless" (target: ast.Assign_Target, buf: []u8) -> (string, bool) {
	#partial switch t in target {
	case ^ast.Ident_Ref:
		if t != nil {
			return t.name, false
		}
	case ^ast.Static_Member_Expr:
		if t != nil {
			return t.property.name, true
		}
	case ^ast.Private_Field_Expr:
		if t != nil && t.field != nil {
			return _cx_format_private_name(t.field.name, buf), true
		}
	}
	return "", false
}

// Match BDD suite containers: describe / suite / context + .only/.skip/.concurrent/.sequential/.todo/.shuffle
// and .each(...)/.for(...)/.runIf(...)/.skipIf(...) / .each`...`.
@(private = "file", require_results)
_is_bdd_suite_callee :: proc "contextless" (callee: ast.Expr, depth: u32 = 0) -> bool {
	if callee == nil || depth >= 16 {
		return false
	}
	u := complexity.unwrap_expr(callee)
	#partial switch c in u {
	case ^ast.Ident_Ref:
		if c == nil {
			return false
		}
		return c.name == "describe" || c.name == "suite" || c.name == "context"
	case ^ast.Static_Member_Expr:
		if c == nil {
			return false
		}
		switch c.property.name {
		case "only", "skip", "concurrent", "sequential", "todo", "shuffle":
			return _is_bdd_suite_callee(c.object, depth + 1)
		}
	case ^ast.Call_Expr:
		if c == nil {
			return false
		}
		inner := complexity.unwrap_expr(c.callee)
		if sm, ok := inner.(^ast.Static_Member_Expr); ok && sm != nil {
			switch sm.property.name {
			case "each", "for", "runIf", "skipIf":
				return _is_bdd_suite_callee(sm.object, depth + 1)
			}
		}
	case ^ast.Tagged_Template_Expr:
		if c == nil {
			return false
		}
		inner := complexity.unwrap_expr(c.tag)
		if sm, ok := inner.(^ast.Static_Member_Expr); ok && sm != nil && sm.property.name == "each" {
			return _is_bdd_suite_callee(sm.object, depth + 1)
		}
	}
	return false
}

@(private = "file")
_cx_check_callable_expr :: proc(
	l: ^_Linter,
	rc: ^_Resolved_Complexity,
	u: ast.Expr,
	self_name: string,
	is_method: bool,
	anchor: sp.Span,
	depth: u32,
) {
	#partial switch n in u {
	case ^ast.Arrow_Function_Expr:
		if n == nil {
			return
		}
		eff_anchor := anchor
		if !sp.is_valid(eff_anchor) {
			eff_anchor = n.params.span if (n.params != nil && sp.is_valid(n.params.span)) else n.span
		}
		_cx_report(l, rc, complexity.compute_arrow_metrics(n, self_name, is_method), eff_anchor)
		_cx_walk_params(l, rc, n.params, true, depth + 1)
		switch b in n.body {
		case ^ast.Function_Body:
			if b != nil {
				_cx_walk_stmts(l, rc, b.statements, true, depth + 1)
			}
		case ast.Expr:
			_cx_walk_expr(l, rc, b, true, depth + 1)
		}
	case ^ast.Function_Node:
		if n == nil || n.body == nil {
			return
		}
		eff_name := self_name
		if len(eff_name) == 0 && n.name != nil {
			eff_name = n.name.name
		}
		eff_anchor := anchor
		if !sp.is_valid(eff_anchor) {
			if n.name != nil && sp.is_valid(n.name.span) {
				eff_anchor = n.name.span
			} else if n.params != nil && sp.is_valid(n.params.span) {
				eff_anchor = n.params.span
			} else {
				eff_anchor = n.span
			}
		}
		_cx_report(l, rc, complexity.compute_function_metrics(n, eff_name, is_method), eff_anchor)
		_cx_walk_params(l, rc, n.params, true, depth + 1)
		_cx_walk_stmts(l, rc, n.body.statements, true, depth + 1)
	}
}

@(private = "file")
_cx_walk_class :: proc(
	l: ^_Linter,
	rc: ^_Resolved_Complexity,
	cls: ^ast.Class_Node,
	inside_callable: bool,
	depth: u32,
) {
	if cls == nil || l.stopped || depth >= complexity.MAX_WALK_DEPTH {
		return
	}
	if .Declare in cls.flags {
		return
	}
	if cls.super_class != nil {
		_cx_walk_expr(l, rc, cls.super_class, inside_callable, depth + 1)
	}
	if cls.body == nil {
		return
	}
	for elem in cls.body.body {
		if l.stopped {
			return
		}
		switch m in elem {
		case ^ast.Method_Definition:
			if m == nil || m.value == nil || m.value.body == nil {
				continue
			}
			name_buf: [256]u8 = ---
			mname := _cx_property_key_name(m.key, name_buf[:])
			decl_span := m.span
			if len(m.decorators) > 0 && m.decorators[0] != nil && sp.is_valid(m.decorators[0].span) {
				if !sp.is_valid(decl_span) || m.decorators[0].span.start < decl_span.start {
					decl_span = sp.from_bounds(m.decorators[0].span.start, decl_span.end)
				}
			}
			anchor := _cx_anchor_span(decl_span, ast.property_key_span(m.key))
			_cx_report(l, rc, complexity.compute_function_metrics(m.value, mname, true), anchor)
			_cx_walk_params(l, rc, m.value.params, true, depth + 1)
			_cx_walk_stmts(l, rc, m.value.body.statements, true, depth + 1)

		case ^ast.Property_Definition:
			if m == nil || m.value == nil {
				continue
			}
			u := complexity.unwrap_expr(m.value)
			if complexity.is_callable_expr(u) {
				name_buf: [256]u8 = ---
				pname := _cx_property_key_name(m.key, name_buf[:])
				decl_span := m.span
				if len(m.decorators) > 0 && m.decorators[0] != nil && sp.is_valid(m.decorators[0].span) {
					if !sp.is_valid(decl_span) || m.decorators[0].span.start < decl_span.start {
						decl_span = sp.from_bounds(m.decorators[0].span.start, decl_span.end)
					}
				}
				anchor := _cx_anchor_span(decl_span, ast.property_key_span(m.key))
				_cx_check_callable_expr(l, rc, u, pname, true, anchor, depth + 1)
			} else {
				_cx_walk_expr(l, rc, m.value, false, depth + 1)
			}

		case ^ast.Accessor_Property:
			if m != nil && m.value != nil {
				_cx_walk_expr(l, rc, m.value, false, depth + 1)
			}

		case ^ast.Static_Block:
			if m == nil {
				continue
			}
			_cx_report(l, rc, complexity.compute_static_block_metrics(m), m.span)
			_cx_walk_stmts(l, rc, m.body, true, depth + 1)

		case ^ast.Ts_Index_Signature:
		}
	}
}

@(private = "file")
_cx_walk_params :: proc(
	l: ^_Linter,
	rc: ^_Resolved_Complexity,
	params: ^ast.Formal_Parameters,
	inside_callable: bool,
	depth: u32,
) {
	if params == nil || l.stopped || depth >= complexity.MAX_WALK_DEPTH {
		return
	}
	for &item in params.items {
		_cx_walk_pattern(l, rc, item.pattern, inside_callable, depth + 1)
		if item.initializer != nil {
			_cx_walk_expr(l, rc, item.initializer, inside_callable, depth + 1)
		}
	}
	if params.rest != nil && params.rest.rest != nil {
		_cx_walk_pattern(l, rc, params.rest.rest.argument, inside_callable, depth + 1)
	}
}

@(private = "file")
_cx_walk_pattern :: proc(
	l: ^_Linter,
	rc: ^_Resolved_Complexity,
	pat: ast.Binding_Pattern,
	inside_callable: bool,
	depth: u32,
) {
	if pat == nil || l.stopped || depth >= complexity.MAX_WALK_DEPTH {
		return
	}
	switch p in pat {
	case ^ast.Invalid_Binding, ^ast.Binding_Ident:
	case ^ast.Assignment_Pattern:
		if p != nil {
			_cx_walk_pattern(l, rc, p.left, inside_callable, depth + 1)
			_cx_walk_expr(l, rc, p.right, inside_callable, depth + 1)
		}
	case ^ast.Object_Pattern:
		if p != nil {
			for &prop in p.properties {
				if prop.computed && prop.key != nil {
					if ke, ok := ast.property_key_as_expr(prop.key); ok {
						_cx_walk_expr(l, rc, ke, inside_callable, depth + 1)
					}
				}
				_cx_walk_pattern(l, rc, prop.value, inside_callable, depth + 1)
			}
			if p.rest != nil {
				_cx_walk_pattern(l, rc, p.rest.argument, inside_callable, depth + 1)
			}
		}
	case ^ast.Array_Pattern:
		if p != nil {
			for elem in p.elements {
				if bp, ok := elem.(ast.Binding_Pattern); ok {
					_cx_walk_pattern(l, rc, bp, inside_callable, depth + 1)
				}
			}
			if p.rest != nil {
				_cx_walk_pattern(l, rc, p.rest.argument, inside_callable, depth + 1)
			}
		}
	}
}

@(private = "file")
_cx_walk_assign_target :: proc(
	l: ^_Linter,
	rc: ^_Resolved_Complexity,
	target: ast.Assign_Target,
	inside_callable: bool,
	depth: u32,
) {
	if target == nil || l.stopped || depth >= complexity.MAX_WALK_DEPTH {
		return
	}
	switch t in target {
	case ^ast.Invalid_Expr, ^ast.Ident_Ref:
	case ^ast.Computed_Member_Expr:
		if t != nil {
			_cx_walk_expr(l, rc, t.object, inside_callable, depth + 1)
			_cx_walk_expr(l, rc, t.expression, inside_callable, depth + 1)
		}
	case ^ast.Static_Member_Expr:
		if t != nil {
			_cx_walk_expr(l, rc, t.object, inside_callable, depth + 1)
		}
	case ^ast.Private_Field_Expr:
		if t != nil {
			_cx_walk_expr(l, rc, t.object, inside_callable, depth + 1)
		}
	case ^ast.Ts_As_Expr:
		if t != nil {
			_cx_walk_expr(l, rc, t.expression, inside_callable, depth + 1)
		}
	case ^ast.Ts_Satisfies_Expr:
		if t != nil {
			_cx_walk_expr(l, rc, t.expression, inside_callable, depth + 1)
		}
	case ^ast.Ts_Non_Null_Expr:
		if t != nil {
			_cx_walk_expr(l, rc, t.expression, inside_callable, depth + 1)
		}
	case ^ast.Ts_Type_Assertion:
		if t != nil {
			_cx_walk_expr(l, rc, t.expression, inside_callable, depth + 1)
		}
	case ^ast.Array_Assign_Target:
		if t != nil {
			for elem in t.elements {
				switch e in elem {
				case ^ast.Elision:
				case ^ast.Assign_Target_With_Default:
					if e != nil {
						_cx_walk_assign_target(l, rc, e.binding, inside_callable, depth + 1)
						_cx_walk_expr(l, rc, e.init, inside_callable, depth + 1)
					}
				case ast.Assign_Target:
					_cx_walk_assign_target(l, rc, e, inside_callable, depth + 1)
				}
			}
			if t.rest != nil {
				_cx_walk_assign_target(l, rc, t.rest.target, inside_callable, depth + 1)
			}
		}
	case ^ast.Object_Assign_Target:
		if t != nil {
			for prop in t.properties {
				switch p in prop {
				case ^ast.Assign_Target_Property_Ident:
					if p != nil && p.init != nil {
						_cx_walk_expr(l, rc, p.init, inside_callable, depth + 1)
					}
				case ^ast.Assign_Target_Property_Property:
					if p != nil {
						if p.computed && p.name != nil {
							if ke, ok := ast.property_key_as_expr(p.name); ok {
								_cx_walk_expr(l, rc, ke, inside_callable, depth + 1)
							}
						}
						switch b in p.binding {
						case ^ast.Assign_Target_With_Default:
							if b != nil {
								_cx_walk_assign_target(l, rc, b.binding, inside_callable, depth + 1)
								_cx_walk_expr(l, rc, b.init, inside_callable, depth + 1)
							}
						case ast.Assign_Target:
							_cx_walk_assign_target(l, rc, b, inside_callable, depth + 1)
						}
					}
				}
			}
			if t.rest != nil {
				_cx_walk_assign_target(l, rc, t.rest.target, inside_callable, depth + 1)
			}
		}
	}
}

@(private = "file")
_cx_walk_stmts :: proc(
	l: ^_Linter,
	rc: ^_Resolved_Complexity,
	stmts: []ast.Stmt,
	inside_callable: bool,
	depth: u32,
) {
	if l.stopped || depth >= complexity.MAX_WALK_DEPTH {
		return
	}
	for s in stmts {
		if l.stopped {
			return
		}
		_cx_walk_stmt(l, rc, s, inside_callable, depth)
	}
}

@(private = "file")
_cx_walk_stmt :: proc(
	l: ^_Linter,
	rc: ^_Resolved_Complexity,
	stmt: ast.Stmt,
	inside_callable: bool,
	depth: u32,
	outer_decl_span: sp.Span = sp.SPAN_NONE,
) {
	if stmt == nil || l.stopped || depth >= complexity.MAX_WALK_DEPTH {
		return
	}
	switch s in stmt {
	case ^ast.Invalid_Stmt,
	     ^ast.Empty_Stmt,
	     ^ast.Continue_Stmt,
	     ^ast.Break_Stmt,
	     ^ast.Debugger_Stmt,
	     ^ast.Ts_Enum_Declaration,
	     ^ast.Ts_Type_Alias_Declaration,
	     ^ast.Ts_Interface_Declaration,
	     ^ast.Ts_Import_Equals_Declaration,
	     ^ast.Import_Declaration,
	     ^ast.Export_Named_Declaration,
	     ^ast.Export_From_Declaration,
	     ^ast.Export_All_Declaration,
	     ^ast.Ts_Namespace_Export_Declaration:

	case ^ast.Function_Node:
		if s == nil || s.body == nil {
			return
		}
		self_name := s.name.name if s.name != nil else ""
		name_span := s.name.span if (s.name != nil && sp.is_valid(s.name.span)) else sp.SPAN_NONE
		decl_span := outer_decl_span if sp.is_valid(outer_decl_span) else s.span
		anchor := _cx_anchor_span(decl_span, name_span)
		_cx_report(l, rc, complexity.compute_function_metrics(s, self_name, false), anchor)
		_cx_walk_params(l, rc, s.params, true, depth + 1)
		_cx_walk_stmts(l, rc, s.body.statements, true, depth + 1)

	case ^ast.Class_Node:
		_cx_walk_class(l, rc, s, inside_callable, depth + 1)

	case ^ast.Variable_Declaration:
		if s == nil || s.declare {
			return
		}
		for &d, idx in s.declarations {
			_cx_walk_pattern(l, rc, d.binding, inside_callable, depth + 1)
			if d.init == nil {
				continue
			}
			u := complexity.unwrap_expr(d.init)
			if complexity.is_callable_expr(u) {
				self_name := ""
				name_span := ast.pattern_span(d.binding)
				if bi, ok := d.binding.(^ast.Binding_Ident); ok && bi != nil {
					self_name = bi.name
					if sp.is_valid(bi.span) {
						name_span = bi.span
					}
				}
				decl_span := (outer_decl_span if sp.is_valid(outer_decl_span) else s.span) if idx == 0 else d.span
				anchor := _cx_anchor_span(decl_span, name_span)
				_cx_check_callable_expr(l, rc, u, self_name, false, anchor, depth + 1)
			} else {
				_cx_walk_expr(l, rc, d.init, inside_callable, depth + 1)
			}
		}

	case ^ast.Block_Stmt:
		if s != nil {
			_cx_walk_stmts(l, rc, s.body, inside_callable, depth + 1)
		}

	case ^ast.Expr_Stmt:
		if s != nil {
			_cx_walk_expr(l, rc, s.expression, inside_callable, depth + 1)
		}

	case ^ast.If_Stmt:
		cur := s
		for cur != nil {
			_cx_walk_expr(l, rc, cur.test, inside_callable, depth + 1)
			_cx_walk_stmt(l, rc, cur.consequent, inside_callable, depth + 1)
			if cur.alternate == nil {
				break
			}
			if next_if, is_if := cur.alternate.(^ast.If_Stmt); is_if {
				cur = next_if
			} else {
				_cx_walk_stmt(l, rc, cur.alternate, inside_callable, depth + 1)
				break
			}
		}

	case ^ast.Do_While_Stmt:
		if s != nil {
			_cx_walk_stmt(l, rc, s.body, inside_callable, depth + 1)
			_cx_walk_expr(l, rc, s.test, inside_callable, depth + 1)
		}

	case ^ast.While_Stmt:
		if s != nil {
			_cx_walk_expr(l, rc, s.test, inside_callable, depth + 1)
			_cx_walk_stmt(l, rc, s.body, inside_callable, depth + 1)
		}

	case ^ast.For_Stmt:
		if s != nil {
			switch init in s.init {
			case ^ast.Variable_Declaration:
				if init != nil {
					_cx_walk_stmt(l, rc, init, inside_callable, depth + 1)
				}
			case ast.Expr:
				_cx_walk_expr(l, rc, init, inside_callable, depth + 1)
			}
			_cx_walk_expr(l, rc, s.test, inside_callable, depth + 1)
			_cx_walk_expr(l, rc, s.update, inside_callable, depth + 1)
			_cx_walk_stmt(l, rc, s.body, inside_callable, depth + 1)
		}

	case ^ast.For_In_Stmt:
		if s != nil {
			switch left in s.left {
			case ^ast.Variable_Declaration:
				if left != nil {
					_cx_walk_stmt(l, rc, left, inside_callable, depth + 1)
				}
			case ast.Assign_Target:
				_cx_walk_assign_target(l, rc, left, inside_callable, depth + 1)
			}
			_cx_walk_expr(l, rc, s.right, inside_callable, depth + 1)
			_cx_walk_stmt(l, rc, s.body, inside_callable, depth + 1)
		}

	case ^ast.For_Of_Stmt:
		if s != nil {
			switch left in s.left {
			case ^ast.Variable_Declaration:
				if left != nil {
					_cx_walk_stmt(l, rc, left, inside_callable, depth + 1)
				}
			case ast.Assign_Target:
				_cx_walk_assign_target(l, rc, left, inside_callable, depth + 1)
			}
			_cx_walk_expr(l, rc, s.right, inside_callable, depth + 1)
			_cx_walk_stmt(l, rc, s.body, inside_callable, depth + 1)
		}

	case ^ast.Return_Stmt:
		if s != nil && s.argument != nil {
			_cx_walk_expr(l, rc, s.argument, inside_callable, depth + 1)
		}

	case ^ast.With_Stmt:
		if s != nil {
			_cx_walk_expr(l, rc, s.object, inside_callable, depth + 1)
			_cx_walk_stmt(l, rc, s.body, inside_callable, depth + 1)
		}

	case ^ast.Switch_Stmt:
		if s != nil {
			_cx_walk_expr(l, rc, s.discriminant, inside_callable, depth + 1)
			for c in s.cases {
				if c == nil {
					continue
				}
				_cx_walk_expr(l, rc, c.test, inside_callable, depth + 1)
				_cx_walk_stmts(l, rc, c.consequent, inside_callable, depth + 1)
			}
		}

	case ^ast.Labeled_Stmt:
		if s != nil {
			_cx_walk_stmt(l, rc, s.body, inside_callable, depth + 1)
		}

	case ^ast.Throw_Stmt:
		if s != nil {
			_cx_walk_expr(l, rc, s.argument, inside_callable, depth + 1)
		}

	case ^ast.Try_Stmt:
		if s != nil {
			if s.block != nil {
				_cx_walk_stmts(l, rc, s.block.body, inside_callable, depth + 1)
			}
			if s.handler != nil && s.handler.body != nil {
				_cx_walk_stmts(l, rc, s.handler.body.body, inside_callable, depth + 1)
			}
			if s.finalizer != nil {
				_cx_walk_stmts(l, rc, s.finalizer.body, inside_callable, depth + 1)
			}
		}

	case ^ast.Ts_Module_Declaration:
		if s != nil && !s.declare {
			if blk, ok := s.body.(^ast.Ts_Module_Block); ok && blk != nil {
				_cx_walk_stmts(l, rc, blk.body, inside_callable, depth + 1)
			}
		}

	case ^ast.Export_Declaration:
		if s != nil && s.declaration != nil {
			_cx_walk_stmt(l, rc, ast.decl_to_stmt(s.declaration), inside_callable, depth + 1, s.span)
		}

	case ^ast.Export_Default_Declaration:
		if s == nil {
			return
		}
		switch d in s.declaration {
		case ^ast.Function_Node:
			if d != nil && d.body != nil {
				self_name := d.name.name if d.name != nil else ""
				name_span := d.name.span if (d.name != nil && sp.is_valid(d.name.span)) else sp.SPAN_NONE
				anchor := _cx_anchor_span(s.span, name_span)
				_cx_report(l, rc, complexity.compute_function_metrics(d, self_name, false), anchor)
				_cx_walk_params(l, rc, d.params, true, depth + 1)
				_cx_walk_stmts(l, rc, d.body.statements, true, depth + 1)
			}
		case ^ast.Class_Node:
			_cx_walk_class(l, rc, d, inside_callable, depth + 1)
		case ^ast.Ts_Interface_Declaration:
		case ast.Expr:
			u := complexity.unwrap_expr(d)
			if complexity.is_callable_expr(u) {
				_cx_check_callable_expr(l, rc, u, "", false, s.span, depth + 1)
			} else {
				_cx_walk_expr(l, rc, d, inside_callable, depth + 1)
			}
		}

	case ^ast.Ts_Export_Assignment:
		if s == nil {
			return
		}
		u := complexity.unwrap_expr(s.expression)
		if complexity.is_callable_expr(u) {
			_cx_check_callable_expr(l, rc, u, "", false, s.span, depth + 1)
		} else {
			_cx_walk_expr(l, rc, s.expression, inside_callable, depth + 1)
		}
	}
}

@(private = "file")
_cx_walk_expr :: proc(
	l: ^_Linter,
	rc: ^_Resolved_Complexity,
	expr: ast.Expr,
	inside_callable: bool,
	depth: u32,
) {
	if expr == nil || l.stopped || depth >= complexity.MAX_WALK_DEPTH {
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

	case ^ast.Arrow_Function_Expr:
		if e == nil {
			return
		}
		if !inside_callable {
			anchor := e.params.span if (e.params != nil && sp.is_valid(e.params.span)) else e.span
			_cx_report(l, rc, complexity.compute_arrow_metrics(e), anchor)
		}
		// Recurse with inside_callable = true to discover any nested separate callable units.
		_cx_walk_params(l, rc, e.params, true, depth + 1)
		switch b in e.body {
		case ^ast.Function_Body:
			if b != nil {
				_cx_walk_stmts(l, rc, b.statements, true, depth + 1)
			}
		case ast.Expr:
			_cx_walk_expr(l, rc, b, true, depth + 1)
		}

	case ^ast.Function_Node:
		if e == nil || e.body == nil {
			return
		}
		if !inside_callable {
			self_name := e.name.name if e.name != nil else ""
			anchor := e.name.span if (e.name != nil && sp.is_valid(e.name.span)) else (
				e.params.span if (e.params != nil && sp.is_valid(e.params.span)) else e.span
			)
			_cx_report(l, rc, complexity.compute_function_metrics(e, self_name, false), anchor)
		}
		_cx_walk_params(l, rc, e.params, true, depth + 1)
		_cx_walk_stmts(l, rc, e.body.statements, true, depth + 1)

	case ^ast.Class_Node:
		_cx_walk_class(l, rc, e, inside_callable, depth + 1)

	case ^ast.Assignment_Expr:
		if e == nil {
			return
		}
		_cx_walk_assign_target(l, rc, e.left, inside_callable, depth + 1)
		u := complexity.unwrap_expr(e.right)
		if complexity.is_callable_expr(u) {
			anchor := ast.assign_target_span(e.left)
			if !sp.is_valid(anchor) {
				anchor = e.span
			}
			name_buf: [256]u8 = ---
			sname, is_method := _cx_assign_target_info(e.left, name_buf[:])
			_cx_check_callable_expr(l, rc, u, sname, is_method, anchor, depth + 1)
		} else {
			_cx_walk_expr(l, rc, e.right, inside_callable, depth + 1)
		}

	case ^ast.Object_Expr:
		if e == nil {
			return
		}
		for prop in e.properties {
			switch p in prop {
			case ^ast.Object_Method_Property:
				if p == nil || p.value == nil || p.value.body == nil {
					continue
				}
				if .Computed in p.flags && p.key != nil {
					if ke, ok := ast.property_key_as_expr(p.key); ok {
						_cx_walk_expr(l, rc, ke, inside_callable, depth + 1)
					}
				}
				name_buf: [256]u8 = ---
				mname := _cx_property_key_name(p.key, name_buf[:])
				anchor := _cx_anchor_span(p.span, ast.property_key_span(p.key))
				_cx_report(l, rc, complexity.compute_function_metrics(p.value, mname, true), anchor)
				_cx_walk_params(l, rc, p.value.params, true, depth + 1)
				_cx_walk_stmts(l, rc, p.value.body.statements, true, depth + 1)

			case ^ast.Object_Property:
				if p == nil {
					continue
				}
				key := ast.object_property_key(p)
				if .Computed in p.flags && key != nil {
					if ke, ok := ast.property_key_as_expr(key); ok {
						_cx_walk_expr(l, rc, ke, inside_callable, depth + 1)
					}
				}
				u := complexity.unwrap_expr(p.value)
				if complexity.is_callable_expr(u) {
					name_buf: [256]u8 = ---
					pname := _cx_property_key_name(key, name_buf[:])
					anchor := _cx_anchor_span(p.span, ast.property_key_span(key))
					_cx_check_callable_expr(l, rc, u, pname, true, anchor, depth + 1)
				} else {
					_cx_walk_expr(l, rc, p.value, inside_callable, depth + 1)
				}

			case ^ast.Spread_Element:
				if p != nil {
					_cx_walk_expr(l, rc, p.argument, inside_callable, depth + 1)
				}
			}
		}

	case ^ast.Call_Expr:
		if e == nil {
			return
		}
		_cx_walk_call_expr(l, rc, e, inside_callable, depth)

	case ^ast.Chain_Expr:
		if e == nil {
			return
		}
		switch ce in e.expression {
		case ^ast.Call_Expr:
			if ce != nil {
				_cx_walk_call_expr(l, rc, ce, inside_callable, depth + 1)
			}
		case ^ast.Ts_Non_Null_Expr:
			if ce != nil {
				_cx_walk_expr(l, rc, ce.expression, inside_callable, depth + 1)
			}
		case ^ast.Computed_Member_Expr:
			if ce != nil {
				_cx_walk_expr(l, rc, ce.object, inside_callable, depth + 1)
				_cx_walk_expr(l, rc, ce.expression, inside_callable, depth + 1)
			}
		case ^ast.Static_Member_Expr:
			if ce != nil {
				_cx_walk_expr(l, rc, ce.object, inside_callable, depth + 1)
			}
		case ^ast.Private_Field_Expr:
			if ce != nil {
				_cx_walk_expr(l, rc, ce.object, inside_callable, depth + 1)
			}
		}

	case ^ast.Array_Expr:
		if e != nil {
			for elem in e.elements {
				if sp_el, is_sp := elem.(^ast.Spread_Element); is_sp {
					if sp_el != nil {
						_cx_walk_expr(l, rc, sp_el.argument, inside_callable, depth + 1)
					}
				} else if ae, ok := ast.array_elem_as_expr(elem); ok {
					_cx_walk_expr(l, rc, ae, inside_callable, depth + 1)
				}
			}
		}

	case ^ast.Template_Literal:
		if e != nil {
			for ex in e.expressions {
				_cx_walk_expr(l, rc, ex, inside_callable, depth + 1)
			}
		}

	case ^ast.Tagged_Template_Expr:
		if e != nil {
			_cx_walk_expr(l, rc, e.tag, inside_callable, depth + 1)
			if e.quasi != nil {
				for ex in e.quasi.expressions {
					_cx_walk_expr(l, rc, ex, inside_callable, depth + 1)
				}
			}
		}

	case ^ast.Computed_Member_Expr:
		if e != nil {
			_cx_walk_expr(l, rc, e.object, inside_callable, depth + 1)
			_cx_walk_expr(l, rc, e.expression, inside_callable, depth + 1)
		}

	case ^ast.Static_Member_Expr:
		if e != nil {
			_cx_walk_expr(l, rc, e.object, inside_callable, depth + 1)
		}

	case ^ast.Private_Field_Expr:
		if e != nil {
			_cx_walk_expr(l, rc, e.object, inside_callable, depth + 1)
		}

	case ^ast.New_Expr:
		if e != nil {
			_cx_walk_expr(l, rc, e.callee, inside_callable, depth + 1)
			_cx_walk_arguments(l, rc, e.arguments, inside_callable, depth + 1)
		}

	case ^ast.Update_Expr:
		if e != nil {
			switch t in e.argument {
			case ^ast.Invalid_Expr, ^ast.Ident_Ref:
			case ^ast.Computed_Member_Expr:
				if t != nil {
					_cx_walk_expr(l, rc, t.object, inside_callable, depth + 1)
					_cx_walk_expr(l, rc, t.expression, inside_callable, depth + 1)
				}
			case ^ast.Static_Member_Expr:
				if t != nil {
					_cx_walk_expr(l, rc, t.object, inside_callable, depth + 1)
				}
			case ^ast.Private_Field_Expr:
				if t != nil {
					_cx_walk_expr(l, rc, t.object, inside_callable, depth + 1)
				}
			case ^ast.Ts_As_Expr:
				if t != nil {
					_cx_walk_expr(l, rc, t.expression, inside_callable, depth + 1)
				}
			case ^ast.Ts_Satisfies_Expr:
				if t != nil {
					_cx_walk_expr(l, rc, t.expression, inside_callable, depth + 1)
				}
			case ^ast.Ts_Non_Null_Expr:
				if t != nil {
					_cx_walk_expr(l, rc, t.expression, inside_callable, depth + 1)
				}
			case ^ast.Ts_Type_Assertion:
				if t != nil {
					_cx_walk_expr(l, rc, t.expression, inside_callable, depth + 1)
				}
			}
		}

	case ^ast.Unary_Expr:
		if e != nil {
			_cx_walk_expr(l, rc, e.argument, inside_callable, depth + 1)
		}

	case ^ast.Binary_Expr:
		if e != nil {
			_cx_walk_expr(l, rc, e.left, inside_callable, depth + 1)
			_cx_walk_expr(l, rc, e.right, inside_callable, depth + 1)
		}

	case ^ast.Private_In_Expr:
		if e != nil {
			_cx_walk_expr(l, rc, e.right, inside_callable, depth + 1)
		}

	case ^ast.Logical_Expr:
		if e != nil {
			_cx_walk_expr(l, rc, e.left, inside_callable, depth + 1)
			_cx_walk_expr(l, rc, e.right, inside_callable, depth + 1)
		}

	case ^ast.Conditional_Expr:
		if e != nil {
			_cx_walk_expr(l, rc, e.test, inside_callable, depth + 1)
			_cx_walk_expr(l, rc, e.consequent, inside_callable, depth + 1)
			_cx_walk_expr(l, rc, e.alternate, inside_callable, depth + 1)
		}

	case ^ast.Sequence_Expr:
		if e != nil {
			for ex in e.expressions {
				_cx_walk_expr(l, rc, ex, inside_callable, depth + 1)
			}
		}

	case ^ast.Await_Expr:
		if e != nil {
			_cx_walk_expr(l, rc, e.argument, inside_callable, depth + 1)
		}

	case ^ast.Paren_Expr:
		if e != nil {
			_cx_walk_expr(l, rc, e.expression, inside_callable, depth + 1)
		}

	case ^ast.Yield_Expr:
		if e != nil {
			_cx_walk_expr(l, rc, e.argument, inside_callable, depth + 1)
		}

	case ^ast.Import_Expr:
		if e != nil {
			_cx_walk_expr(l, rc, e.source, inside_callable, depth + 1)
			_cx_walk_expr(l, rc, e.options, inside_callable, depth + 1)
		}

	case ^ast.V8_Intrinsic_Expr:
		if e != nil {
			_cx_walk_arguments(l, rc, e.arguments, inside_callable, depth + 1)
		}

	case ^ast.Ts_As_Expr:
		if e != nil {
			_cx_walk_expr(l, rc, e.expression, inside_callable, depth + 1)
		}

	case ^ast.Ts_Satisfies_Expr:
		if e != nil {
			_cx_walk_expr(l, rc, e.expression, inside_callable, depth + 1)
		}

	case ^ast.Ts_Type_Assertion:
		if e != nil {
			_cx_walk_expr(l, rc, e.expression, inside_callable, depth + 1)
		}

	case ^ast.Ts_Non_Null_Expr:
		if e != nil {
			_cx_walk_expr(l, rc, e.expression, inside_callable, depth + 1)
		}

	case ^ast.Ts_Instantiation_Expr:
		if e != nil {
			_cx_walk_expr(l, rc, e.expression, inside_callable, depth + 1)
		}

	case ^ast.Jsx_Element:
		if e != nil {
			_cx_walk_jsx_element(l, rc, e, inside_callable, depth + 1)
		}

	case ^ast.Jsx_Fragment:
		if e != nil {
			_cx_walk_jsx_children(l, rc, e.children, inside_callable, depth + 1)
		}
	}
}

@(private = "file")
_cx_walk_call_expr :: proc(
	l: ^_Linter,
	rc: ^_Resolved_Complexity,
	call: ^ast.Call_Expr,
	inside_callable: bool,
	depth: u32,
) {
	if !inside_callable && rc.is_test_file && _is_bdd_suite_callee(call.callee) {
		// BDD suite transparent container guard (test files only): measure direct suite-body
		// control flow with `stop_at_all_callables` so bloated setup is caught while inner
		// `it`/`test` blocks and nested `describe` suites run independently at nesting = 0.
		_cx_walk_expr(l, rc, call.callee, false, depth + 1)
		for arg in call.arguments {
			if sp_el, is_sp := arg.(^ast.Spread_Element); is_sp {
				if sp_el != nil {
					_cx_walk_expr(l, rc, sp_el.argument, false, depth + 1)
				}
				continue
			}
			ae, ok := ast.argument_as_expr(arg)
			if !ok {
				continue
			}
			u := complexity.unwrap_expr(ae)
			#partial switch cb in u {
			case ^ast.Arrow_Function_Expr:
				if cb != nil {
					switch b in cb.body {
					case ^ast.Function_Body:
						if b != nil {
							suite_m := complexity.compute_stmts_top_level_metrics(b.statements)
							if (rc.check_cog && int(suite_m.cognitive) >= rc.cog_warn) ||
							   (rc.check_nst && int(suite_m.max_nesting) >= rc.nest_warn) {
								anchor := _first_control_flow_stmt_span(b.statements)
								if !sp.is_valid(anchor) {
									anchor = cb.span
								}
								_cx_report(l, rc, suite_m, anchor)
							}
							_cx_walk_stmts(l, rc, b.statements, false, depth + 1)
						}
					case ast.Expr:
						suite_m := complexity.compute_expr_top_level_metrics(b)
						if (rc.check_cog && int(suite_m.cognitive) >= rc.cog_warn) ||
						   (rc.check_nst && int(suite_m.max_nesting) >= rc.nest_warn) {
							anchor := ast.expr_span(b)
							if !sp.is_valid(anchor) {
								anchor = cb.span
							}
							_cx_report(l, rc, suite_m, anchor)
						}
						_cx_walk_expr(l, rc, b, false, depth + 1)
					}
				}
			case ^ast.Function_Node:
				if cb != nil && cb.body != nil {
					suite_m := complexity.compute_stmts_top_level_metrics(cb.body.statements)
					if (rc.check_cog && int(suite_m.cognitive) >= rc.cog_warn) ||
					   (rc.check_nst && int(suite_m.max_nesting) >= rc.nest_warn) {
						anchor := _first_control_flow_stmt_span(cb.body.statements)
						if !sp.is_valid(anchor) {
							anchor = cb.span
						}
						_cx_report(l, rc, suite_m, anchor)
					}
					_cx_walk_stmts(l, rc, cb.body.statements, false, depth + 1)
				}
			case:
				_cx_walk_expr(l, rc, ae, false, depth + 1)
			}
		}
		return
	}

	_cx_walk_expr(l, rc, call.callee, inside_callable, depth + 1)
	_cx_walk_arguments(l, rc, call.arguments, inside_callable, depth + 1)
}

@(private = "file")
_cx_walk_arguments :: proc(
	l: ^_Linter,
	rc: ^_Resolved_Complexity,
	args: []ast.Argument,
	inside_callable: bool,
	depth: u32,
) {
	if l.stopped || depth >= complexity.MAX_WALK_DEPTH {
		return
	}
	for arg in args {
		if sp_el, is_sp := arg.(^ast.Spread_Element); is_sp {
			if sp_el != nil {
				_cx_walk_expr(l, rc, sp_el.argument, inside_callable, depth + 1)
			}
		} else if ae, ok := ast.argument_as_expr(arg); ok {
			_cx_walk_expr(l, rc, ae, inside_callable, depth + 1)
		}
	}
}

@(private = "file")
_cx_walk_jsx_element :: proc(
	l: ^_Linter,
	rc: ^_Resolved_Complexity,
	el: ^ast.Jsx_Element,
	inside_callable: bool,
	depth: u32,
) {
	if el == nil || l.stopped || depth >= complexity.MAX_WALK_DEPTH {
		return
	}
	for &attr in el.opening_element.attributes {
		switch attr.kind {
		case .Boolean, .String:
		case .Expr:
			if attr.value.expr != nil {
				_cx_walk_expr(l, rc, attr.value.expr, inside_callable, depth + 1)
			}
		case .Element:
			_cx_walk_jsx_element(l, rc, attr.value.element, inside_callable, depth + 1)
		case .Fragment:
			if attr.value.fragment != nil {
				_cx_walk_jsx_children(l, rc, attr.value.fragment.children, inside_callable, depth + 1)
			}
		case .Spread:
			if attr.value.spread != nil {
				_cx_walk_expr(l, rc, attr.value.spread.argument, inside_callable, depth + 1)
			}
		}
	}
	_cx_walk_jsx_children(l, rc, el.children, inside_callable, depth + 1)
}

@(private = "file")
_cx_walk_jsx_children :: proc(
	l: ^_Linter,
	rc: ^_Resolved_Complexity,
	children: []ast.Jsx_Child,
	inside_callable: bool,
	depth: u32,
) {
	if l.stopped || depth >= complexity.MAX_WALK_DEPTH {
		return
	}
	for &child in children {
		switch child.kind {
		case .Text:
		case .Element:
			_cx_walk_jsx_element(l, rc, child.payload.element, inside_callable, depth + 1)
		case .Fragment:
			if child.payload.fragment != nil {
				_cx_walk_jsx_children(l, rc, child.payload.fragment.children, inside_callable, depth + 1)
			}
		case .Expression_Container:
			if child.payload.expr != nil {
				_cx_walk_expr(l, rc, child.payload.expr, inside_callable, depth + 1)
			}
		case .Spread_Child:
			if child.payload.spread != nil {
				_cx_walk_expr(l, rc, child.payload.spread.expression, inside_callable, depth + 1)
			}
		}
	}
}
