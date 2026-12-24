#+vet explicit-allocators
package lint_js

import "mimir:ast"
import "mimir:diag"
import "mimir:semantic"
import sp "mimir:span"
import "mimir:syntax"

// =============================================================================
// Rule 25: `no-unused-vars` (X12001)
// =============================================================================

@(private = "package")
_check_unused_vars :: proc(l: ^_Linter) {
	if !(.No_Unused_Vars in l.enabled) || l.sem == nil || l.is_dts {
		return
	}
	sc := &l.sem.scoping
	total_scopes := semantic.scoping_scope_count(sc)
	scope_start := l.opts.scope_start
	if syntax.scope_id_is_none(scope_start) {
		scope_start = syntax.SCOPE_ID_ROOT
	}
	scope_end := l.opts.scope_end
	if scope_end == syntax.Scope_Id(0) || syntax.scope_id_is_none(scope_end) {
		scope_end = syntax.Scope_Id(total_scopes)
	}
	top_scope := scope_start

	sym_count := int(semantic.scoping_symbol_count(sc))
	for i in 0 ..< sym_count {
		sym_id := syntax.Symbol_Id(i)
		if i < len(l.exempt_symbols) && l.exempt_symbols[i] {
			continue
		}

		// Scope-range filter for shared semantic models (e.g. Svelte <script module> + <script>).
		scope_id := semantic.scoping_symbol_scope(sc, sym_id)
		if syntax.scope_id_is_none(scope_id) || scope_id < scope_start || scope_id >= scope_end {
			continue
		}

		name := semantic.scoping_symbol_name(sc, sym_id)
		if len(name) == 0 || name[0] == '_' {
			continue
		}

		flags := semantic.scoping_symbol_flags(sc, sym_id)
		// Skip ambient, host globals, enum members, and named function expressions.
		if (.Ambient in flags) || (.Host_Global in flags) || (.Enum_Member in flags) || (.Function_Expression in flags) {
			continue
		}

		// Top-level scope FP guards for embedded scripts (Svelte/Astro) and template_used_names.
		if scope_id == top_scope {
			if l.opts.is_embedded {
				continue
			}
			if _slice_contains_str(l.opts.template_used_names, name) {
				continue
			}
			// Astro frontmatter: `interface Props` / `type Props` is implicitly consumed by the Astro compiler.
			if l.opts.is_astro_frontmatter && name == "Props" {
				continue
			}
			// Svelte components: magic type interfaces (`$$Props`, `$$Events`, `$$Slots`, `$$Generic`)
			// and `$store` auto-subscriptions inside `<script>` (`$myStore` references `myStore`).
			if l.opts.is_svelte_component {
				if name == "$$Props" || name == "$$Events" || name == "$$Slots" || name == "$$Generic" {
					continue
				}
				if len(name) < 127 && name[0] != '$' {
					sub_buf: [128]u8 = ---
					sub_buf[0] = '$'
					copy(sub_buf[1:], name)
					if len(semantic.scoping_root_unresolved_str(sc, string(sub_buf[:len(name) + 1]))) > 0 {
						continue
					}
				}
			}
		}

		// Check resolved references: any Read, Type, Value_As_Type, or Namespace reference marks it used.
		refs := semantic.scoping_symbol_resolved_references(sc, sym_id)
		used := false
		for ref_id in refs {
			rf := semantic.scoping_reference_flags(sc, ref_id)
			if (.Read in rf) || (.Type in rf) || (.Value_As_Type in rf) || (.Namespace in rf) {
				used = true
				break
			}
		}
		if used {
			continue
		}

		sym_span := semantic.scoping_symbol_span(sc, sym_id)
		_emit_diag(
			l,
			.No_Unused_Vars,
			sym_span,
			expected = "used binding or _-prefixed identifier",
			found    = name,
			hint     = "binding is declared but never read",
		)
	}
}

// =============================================================================
// Rule 26: `no-debugger` (X12002)
// =============================================================================

@(private = "package")
_check_no_debugger :: proc(
	l: ^_Linter,
	stmt: ^ast.Debugger_Stmt,
	safe_to_remove: bool,
	prev_stmt: ast.Stmt,
) {
	if !(.No_Debugger in l.enabled) || stmt == nil {
		return
	}
	has_fix := safe_to_remove
	repl := ""
	if has_fix {
		local, ok := sp.unshift(stmt.span, l.prog_base)
		if !ok || !sp.is_valid(local) || uint(local.end) > uint(len(l.src)) {
			has_fix = false
		} else if _prev_stmt_needs_asi_guard(l, prev_stmt) {
			next_b, has_next := _next_non_trivia_byte(l.src, int(local.end))
			if has_next && _is_asi_continuation_byte(next_b) {
				repl = ";"
			}
		}
	}
	_emit_diag(
		l,
		.No_Debugger,
		stmt.span,
		found           = "debugger",
		hint            = "remove debugger statement before committing",
		has_fix         = has_fix,
		fix_span        = stmt.span,
		fix_replacement = repl,
		fix_safety      = .Safe,
	)
}

// Return true iff `prev_stmt` ended without an explicit semicolon and could ASI-fuse with a
// following `(`, `[`, `` ` ``, `+`, `-`, or `/` if an intervening `debugger` statement is removed.
@(private = "file", require_results)
_prev_stmt_needs_asi_guard :: proc "contextless" (l: ^_Linter, stmt: ast.Stmt) -> bool {
	if stmt == nil {
		return false
	}
	if raw, ok := _src_slice(l, ast.stmt_span(stmt)); ok && len(raw) > 0 && raw[len(raw) - 1] == ';' {
		return false
	}
	#partial switch s in stmt {
	case ^ast.Empty_Stmt, ^ast.Block_Stmt, ^ast.Function_Node, ^ast.Class_Node,
	     ^ast.Switch_Stmt, ^ast.Try_Stmt, ^ast.Ts_Interface_Declaration,
	     ^ast.Ts_Enum_Declaration, ^ast.Ts_Module_Declaration:
		return false
	case ^ast.If_Stmt:
		if s == nil {
			return false
		}
		if s.alternate != nil {
			return _prev_stmt_needs_asi_guard(l, s.alternate)
		}
		return _prev_stmt_needs_asi_guard(l, s.consequent)
	case ^ast.While_Stmt:
		return s != nil && _prev_stmt_needs_asi_guard(l, s.body)
	case ^ast.For_Stmt:
		return s != nil && _prev_stmt_needs_asi_guard(l, s.body)
	case ^ast.For_In_Stmt:
		return s != nil && _prev_stmt_needs_asi_guard(l, s.body)
	case ^ast.For_Of_Stmt:
		return s != nil && _prev_stmt_needs_asi_guard(l, s.body)
	case ^ast.With_Stmt:
		return s != nil && _prev_stmt_needs_asi_guard(l, s.body)
	case ^ast.Labeled_Stmt:
		return s != nil && _prev_stmt_needs_asi_guard(l, s.body)
	case ^ast.Export_Declaration:
		if s == nil {
			return false
		}
		#partial switch d in s.declaration {
		case ^ast.Function_Node, ^ast.Class_Node, ^ast.Ts_Interface_Declaration,
		     ^ast.Ts_Enum_Declaration, ^ast.Ts_Module_Declaration:
			return false
		}
		return true
	}
	return true
}

@(private = "file", require_results)
_is_asi_continuation_byte :: #force_inline proc "contextless" (b: u8) -> bool {
	switch b {
	case '(', '[', '`', '+', '-', '/':
		return true
	}
	return false
}

@(private = "file", require_results)
_is_js_ascii_ws :: #force_inline proc "contextless" (b: u8) -> bool {
	return b == ' ' || b == '\t' || b == '\r' || b == '\n' || b == '\v' || b == '\f'
}

@(private = "file", require_results)
_next_non_trivia_byte :: proc "contextless" (src: string, pos: int) -> (u8, bool) {
	n := len(src)
	i := max(pos, 0)
	for i < n {
		for i < n && _is_js_ascii_ws(src[i]) {
			i += 1
		}
		if i + 1 < n && src[i] == '/' {
			if src[i + 1] == '/' {
				i += 2
				for i < n && src[i] != '\n' && src[i] != '\r' {
					i += 1
				}
				continue
			}
			if src[i + 1] == '*' {
				i += 2
				for i + 1 < n && !(src[i] == '*' && src[i + 1] == '/') {
					i += 1
				}
				i = min(i + 2, n)
				continue
			}
		}
		break
	}
	if i >= n {
		return 0, false
	}
	return src[i], true
}

// =============================================================================
// Rule 27: `eqeqeq` (X12003)
// =============================================================================

@(private = "package")
_check_eqeqeq :: proc(l: ^_Linter, bin: ^ast.Binary_Expr) {
	if !(.Eqeqeq in l.enabled) || bin == nil {
		return
	}
	if bin.op != .Equality && bin.op != .Inequality {
		return
	}

	left_u := ast.expr_without_parens(bin.left)
	right_u := ast.expr_without_parens(bin.right)

	// FP GUARD: ALWAYS allow `x == null` / `x != null` / `null == x` / `null != x`.
	if _, l_null := left_u.(^ast.Null_Literal); l_null {
		return
	}
	if _, r_null := right_u.(^ast.Null_Literal); r_null {
		return
	}

	is_eq := bin.op == .Equality
	expected_op := "===" if is_eq else "!=="
	found_op := "==" if is_eq else "!="

	op_span, found_span := _find_binary_op_span(l, ast.expr_span(bin.left).end, ast.expr_span(bin.right).start, found_op)
	report_span := op_span if found_span else bin.span

	// Safe autofix when comparing `typeof x == "..."` or identical-type literals; otherwise Suggestion.
	safety: diag.Fix_Safety = .Suggestion
	if _is_typeof_expr(left_u) || _is_typeof_expr(right_u) || _same_primitive_literal_type(left_u, right_u) {
		safety = .Safe
	}

	_emit_diag(
		l,
		.Eqeqeq,
		report_span,
		expected        = expected_op,
		found           = found_op,
		hint            = "use strict equality operator",
		has_fix         = found_span,
		fix_span        = op_span,
		fix_replacement = expected_op,
		fix_safety      = safety,
	)
}

@(private = "file", require_results)
_is_typeof_expr :: #force_inline proc "contextless" (e: ast.Expr) -> bool {
	u, ok := e.(^ast.Unary_Expr)
	return ok && u != nil && u.op == .Typeof
}

@(private = "file", require_results)
_same_primitive_literal_type :: proc "contextless" (a, b: ast.Expr) -> bool {
	#partial switch _ in a {
	case ^ast.String_Literal:
		_, ok := b.(^ast.String_Literal)
		return ok
	case ^ast.Numeric_Literal:
		_, ok := b.(^ast.Numeric_Literal)
		return ok
	case ^ast.Boolean_Literal:
		_, ok := b.(^ast.Boolean_Literal)
		return ok
	case ^ast.BigInt_Literal:
		_, ok := b.(^ast.BigInt_Literal)
		return ok
	}
	return false
}

@(private = "file", require_results)
_find_binary_op_span :: proc "contextless" (
	l: ^_Linter,
	left_end: u32,
	right_start: u32,
	op: string,
) -> (sp.Span, bool) {
	if right_start < left_end || len(op) != 2 {
		return sp.SPAN_NONE, false
	}
	local, ok := sp.unshift(sp.from_bounds(left_end, right_start), l.prog_base)
	if !ok || !sp.is_valid(local) || uint(local.end) > uint(len(l.src)) {
		return sp.SPAN_NONE, false
	}
	region := l.src[local.start:local.end]
	n := len(region)
	i := 0
	for i + 1 < n {
		// Skip line/block comments between operands.
		if region[i] == '/' && region[i + 1] == '/' {
			i += 2
			for i < n && region[i] != '\n' && region[i] != '\r' {
				i += 1
			}
			continue
		}
		if region[i] == '/' && region[i + 1] == '*' {
			i += 2
			for i + 1 < n && !(region[i] == '*' && region[i + 1] == '/') {
				i += 1
			}
			if i + 1 < n {
				i += 2
			}
			continue
		}
		if region[i] == op[0] && region[i + 1] == op[1] {
			// Ensure not `===` or `!==`.
			if i + 2 < n && region[i + 2] == '=' {
				i += 3
				continue
			}
			s := left_end + u32(i)
			return sp.from_bounds(s, s + 2), true
		}
		i += 1
	}
	return sp.SPAN_NONE, false
}

// =============================================================================
// Rule 28: `no-var` (X12004)
// =============================================================================

@(private = "package")
_check_no_var :: proc(l: ^_Linter, decl: ^ast.Variable_Declaration) {
	if !(.No_Var in l.enabled) || decl == nil || decl.kind != .Var {
		return
	}
	// FP GUARD: Allow `declare var` in ambient / .d.ts contexts.
	if decl.declare || l.ambient_depth > 0 || l.is_dts {
		return
	}

	kw_span := sp.from_bounds(decl.span.start, decl.span.start + 3)
	has_fix := false
	if kw_text, ok := _src_slice(l, kw_span); ok && kw_text == "var" {
		has_fix = true
	}

	_emit_diag(
		l,
		.No_Var,
		kw_span if has_fix else decl.span,
		expected        = "let or const",
		found           = "var",
		hint            = "use let or const instead of var",
		has_fix         = has_fix,
		fix_span        = kw_span,
		fix_replacement = "let",
		fix_safety      = .Suggestion,
	)
}

// =============================================================================
// Rule 29: `no-empty` (X12005)
// =============================================================================

@(private = "package")
_check_no_empty_block :: proc(l: ^_Linter, blk: ^ast.Block_Stmt) {
	if !(.No_Empty in l.enabled) || blk == nil || len(blk.body) > 0 {
		return
	}
	// FP GUARD: Allow empty blocks containing a comment (e.g. `catch (e) { /* ignore */ }`).
	if _span_contains_comment(l, blk.span) {
		return
	}
	_emit_diag(
		l,
		.No_Empty,
		blk.span,
		expected = "non-empty block or explanatory comment",
		found    = "{}",
		hint     = "empty block statement",
	)
}

@(private = "package")
_check_no_empty_switch :: proc(l: ^_Linter, sw: ^ast.Switch_Stmt) {
	if !(.No_Empty in l.enabled) || sw == nil || len(sw.cases) > 0 {
		return
	}
	if _span_contains_comment(l, sw.span) {
		return
	}
	_emit_diag(
		l,
		.No_Empty,
		sw.span,
		expected = "switch cases or explanatory comment",
		found    = "empty switch",
		hint     = "empty switch statement",
	)
}

@(private = "file", require_results)
_span_contains_comment :: proc "contextless" (l: ^_Linter, s: sp.Span) -> bool {
	local, ok := sp.unshift(s, l.prog_base)
	if !ok || !sp.is_valid(local) {
		return false
	}
	return _has_comment_in_range(l.src, local.start, local.end)
}

// =============================================================================
// Rule 30: `no-explicit-any` (X12006)
// =============================================================================

@(private = "package")
_check_no_explicit_any :: proc(l: ^_Linter, any_node: ^ast.Ts_Any_Keyword) {
	if !(.No_Explicit_Any in l.enabled) || any_node == nil {
		return
	}
	_emit_diag(
		l,
		.No_Explicit_Any,
		any_node.span,
		expected        = "unknown or concrete type",
		found           = "any",
		hint            = "avoid explicit any; prefer unknown or a specific type",
		has_fix         = true,
		fix_span        = any_node.span,
		fix_replacement = "unknown",
		fix_safety      = .Suggestion,
	)
}

// =============================================================================
// Rule 31: `no-unused-labels` (X12007)
// =============================================================================

@(private = "package")
_mark_label_used :: proc "contextless" (l: ^_Linter, label: ^ast.Label_Ident) {
	if l.label_depth == 0 || label == nil || len(label.name) == 0 {
		return
	}
	for i := l.ctrl_len - 1; i >= 0; i -= 1 {
		frame := &l.ctrl_stack[i]
		#partial switch frame.kind {
		case .Function_Sync, .Function_Async:
			return
		case .Label:
			if frame.label_name == label.name {
				frame.label_used = true
				return
			}
		}
	}
}

@(private = "package")
_leave_label_check_unused :: proc(l: ^_Linter, pushed: bool) {
	if !pushed || l.ctrl_len == 0 {
		return
	}
	frame := l.ctrl_stack[l.ctrl_len - 1]
	_pop_ctrl(l, true)
	if !(.No_Unused_Labels in l.enabled) || frame.label_used {
		return
	}
	// FP GUARD: Svelte 4 `$:` reactive label in embedded/component scripts.
	if (l.opts.is_embedded || l.opts.is_svelte_component) && frame.label_name == "$" {
		return
	}
	_emit_diag(
		l,
		.No_Unused_Labels,
		frame.label_span,
		found = frame.label_name,
		hint  = "label is declared but never referenced by break or continue",
	)
}

// =============================================================================
// Rule 32: `no-shadow-restricted-names` (X12008)
// =============================================================================

@(private = "package")
_check_shadow_restricted_ident :: proc(l: ^_Linter, ident: ^ast.Binding_Ident) {
	if !(.No_Shadow_Restricted_Names in l.enabled) || ident == nil {
		return
	}
	if l.ambient_depth > 0 || l.is_dts {
		return
	}
	if is_restricted_name(ident.name) {
		_emit_diag(
			l,
			.No_Shadow_Restricted_Names,
			ident.span,
			expected = "non-restricted identifier",
			found    = ident.name,
			hint     = "do not shadow restricted ECMAScript global name",
		)
	}
}

@(private = "package")
_check_shadow_restricted_pattern :: proc(l: ^_Linter, pat: ast.Binding_Pattern) {
	if !(.No_Shadow_Restricted_Names in l.enabled) || pat == nil || l.ambient_depth > 0 || l.is_dts {
		return
	}
	switch p in pat {
	case ^ast.Binding_Ident:
		_check_shadow_restricted_ident(l, p)
	case ^ast.Object_Pattern:
		if p != nil {
			for &prop in p.properties {
				_check_shadow_restricted_pattern(l, prop.value)
			}
			if p.rest != nil {
				_check_shadow_restricted_pattern(l, p.rest.argument)
			}
		}
	case ^ast.Array_Pattern:
		if p != nil {
			for elem in p.elements {
				if bp, ok := elem.(ast.Binding_Pattern); ok {
					_check_shadow_restricted_pattern(l, bp)
				}
			}
			if p.rest != nil {
				_check_shadow_restricted_pattern(l, p.rest.argument)
			}
		}
	case ^ast.Assignment_Pattern:
		if p != nil {
			_check_shadow_restricted_pattern(l, p.left)
		}
	case ^ast.Invalid_Binding:
	}
}

@(private = "package")
_check_shadow_restricted_params :: proc(l: ^_Linter, params: ^ast.Formal_Parameters) {
	if !(.No_Shadow_Restricted_Names in l.enabled) || params == nil || l.ambient_depth > 0 || l.is_dts {
		return
	}
	for &item in params.items {
		_check_shadow_restricted_pattern(l, item.pattern)
	}
	if params.rest != nil && params.rest.rest != nil {
		_check_shadow_restricted_pattern(l, params.rest.rest.argument)
	}
}

// =============================================================================
// Rule 33: `no-duplicate-imports` (X12009)
// =============================================================================

@(private = "file")
_Seen_Import :: struct {
	specifier:        string,
	seen_val_ns:      bool,
	seen_val_named:   bool,
	seen_val_default: bool,
	seen_val_side:    bool,
	seen_type_ns:     bool,
	seen_type_named:  bool,
	seen_type_default: bool,
}

@(private = "file", require_results)
_classify_import_shape :: proc "contextless" (imp: ^ast.Import_Declaration) -> (has_def, has_ns, has_named, is_side: bool) {
	if len(imp.specifiers) == 0 {
		return false, false, false, true
	}
	for spec in imp.specifiers {
		switch _ in spec {
		case ^ast.Import_Default_Specifier:
			has_def = true
		case ^ast.Import_Namespace_Specifier:
			has_ns = true
		case ^ast.Import_Specifier:
			has_named = true
		}
	}
	return
}

@(private = "package")
_check_duplicate_imports_in_stmts :: proc(l: ^_Linter, stmts: []ast.Stmt) {
	if !(.No_Duplicate_Imports in l.enabled) || len(stmts) < 2 {
		return
	}

	inline_seen: [16]_Seen_Import = ---
	inline_len := 0
	overflow_seen: [dynamic]_Seen_Import
	use_overflow := false

	for stmt in stmts {
		imp, ok := stmt.(^ast.Import_Declaration)
		if !ok || imp == nil || imp.source == nil {
			continue
		}
		mod_spec, s_ok := _string_lit_value(imp.source)
		if !s_ok {
			continue
		}
		is_type := imp.import_kind == .Type
		has_def, has_ns, has_named, is_side := _classify_import_shape(imp)

		seen_slice := overflow_seen[:] if use_overflow else inline_seen[:inline_len]
		found_idx := -1
		for entry, idx in seen_slice {
			if entry.specifier == mod_spec {
				found_idx = idx
				break
			}
		}

		if found_idx >= 0 {
			entry := &overflow_seen[found_idx] if use_overflow else &inline_seen[found_idx]
			// FP GUARDS:
			// 1. Allow one `import type` + one value `import` from the same module.
			// 2. Allow `import * as ns from "m"` + `import { a } from "m"` (cannot be merged in JS/TS syntax!).
			is_dupe := false
			if is_type {
				// Pure namespace vs pure named cannot be combined in TS syntax (`import type * as ns, { A }`).
				if has_ns && entry.seen_type_named && !entry.seen_type_ns && !has_def && !entry.seen_type_default {
					is_dupe = false
				} else if has_named && entry.seen_type_ns && !entry.seen_type_named && !has_def && !entry.seen_type_default {
					is_dupe = false
				} else if entry.seen_type_ns || entry.seen_type_named || entry.seen_type_default {
					is_dupe = true
				}
				entry.seen_type_ns = entry.seen_type_ns || has_ns
				entry.seen_type_named = entry.seen_type_named || has_named
				entry.seen_type_default = entry.seen_type_default || has_def
			} else {
				if has_ns && !has_def && entry.seen_val_named && !entry.seen_val_ns && !entry.seen_val_side {
					is_dupe = false
				} else if has_named && !has_def && entry.seen_val_ns && !entry.seen_val_named && !entry.seen_val_side {
					is_dupe = false
				} else if entry.seen_val_ns || entry.seen_val_named || entry.seen_val_default || entry.seen_val_side {
					is_dupe = true
				}
				entry.seen_val_ns = entry.seen_val_ns || has_ns
				entry.seen_val_named = entry.seen_val_named || has_named
				entry.seen_val_default = entry.seen_val_default || has_def
				entry.seen_val_side = entry.seen_val_side || is_side
			}
			if is_dupe {
				_emit_diag(
					l,
					.No_Duplicate_Imports,
					imp.span,
					expected = "merged import declaration",
					found    = mod_spec,
					hint     = "module is already imported in this file",
				)
			}
		} else {
			new_entry := _Seen_Import{
				specifier         = mod_spec,
				seen_val_ns       = !is_type && has_ns,
				seen_val_named    = !is_type && has_named,
				seen_val_default  = !is_type && has_def,
				seen_val_side     = !is_type && is_side,
				seen_type_ns      = is_type && has_ns,
				seen_type_named   = is_type && has_named,
				seen_type_default = is_type && has_def,
			}
			if !use_overflow {
				if inline_len < len(inline_seen) {
					#no_bounds_check inline_seen[inline_len] = new_entry
					inline_len += 1
				} else {
					overflow_seen = make([dynamic]_Seen_Import, inline_len, 32, l.work_alloc)
					copy(overflow_seen[:], inline_seen[:inline_len])
					_, _ = append(&overflow_seen, new_entry)
					use_overflow = true
				}
			} else {
				_, _ = append(&overflow_seen, new_entry)
			}
		}
	}
}

// =============================================================================
// Rule 34: `no-non-null-assertion` (X12010)
// =============================================================================

@(private = "package")
_check_no_non_null_assertion :: proc(l: ^_Linter, expr: ^ast.Ts_Non_Null_Expr) {
	if !(.No_Non_Null_Assertion in l.enabled) || expr == nil {
		return
	}
	_emit_diag(
		l,
		.No_Non_Null_Assertion,
		expr.span,
		expected = "explicit null narrowing or optional chaining",
		found    = "!",
		hint     = "avoid non-null assertion (!); narrow the value explicitly",
	)
}

// =============================================================================
// Rule 35: `prefer-const` (X12011)
// =============================================================================

@(private = "package")
_check_prefer_const :: proc(
	l: ^_Linter,
	decl: ^ast.Variable_Declaration,
	is_for_in_or_of: bool,
	is_exported: bool,
) {
	if !(.Prefer_Const in l.enabled) || decl == nil || decl.kind != .Let || l.sem == nil {
		return
	}
	// FP GUARD: Never flag ambient `declare let` or `.d.ts` declarations.
	if decl.declare || l.ambient_depth > 0 || l.is_dts {
		return
	}
	// FP GUARD: Svelte 4 `export let prop` in embedded/component scripts MUST stay `let`.
	if is_exported && (l.opts.is_embedded || l.opts.is_svelte_component) {
		return
	}
	if len(decl.declarations) == 0 {
		return
	}

	binding_count := 0
	for &vd in decl.declarations {
		// FP GUARD: Uninitialized `let x;` (outside for-in/for-of) cannot be `const`.
		if !is_for_in_or_of && vd.init == nil {
			return
		}
		// FP GUARD: Svelte 5 reactive rune declarations ($state, $props, $bindable, $derived) require `let`.
		if vd.init != nil && _is_svelte_rune_init(vd.init) {
			return
		}
		count, all_const_safe := _pattern_all_bindings_never_reassigned(l, vd.binding)
		if !all_const_safe {
			return
		}
		binding_count += count
	}

	if binding_count == 0 {
		return
	}

	kw_span := sp.from_bounds(decl.span.start, decl.span.start + 3)
	has_fix := false
	if kw_text, ok := _src_slice(l, kw_span); ok && kw_text == "let" {
		has_fix = true
	}

	_emit_diag(
		l,
		.Prefer_Const,
		kw_span if has_fix else decl.span,
		expected        = "const",
		found           = "let",
		hint            = "variable is never reassigned; use const instead of let",
		has_fix         = has_fix,
		fix_span        = kw_span,
		fix_replacement = "const",
		fix_safety      = .Safe,
	)
}

@(private = "file", require_results)
_is_svelte_rune_init :: proc "contextless" (expr: ast.Expr) -> bool {
	e := expr
	for e != nil {
		#partial switch v in e {
		case ^ast.Paren_Expr:
			e = v.expression if v != nil else nil
		case ^ast.Ts_As_Expr:
			e = v.expression if v != nil else nil
		case ^ast.Ts_Satisfies_Expr:
			e = v.expression if v != nil else nil
		case ^ast.Ts_Type_Assertion:
			e = v.expression if v != nil else nil
		case ^ast.Ts_Non_Null_Expr:
			e = v.expression if v != nil else nil
		case:
			call, is_call := e.(^ast.Call_Expr)
			if !is_call || call == nil {
				return false
			}
			callee := ast.expr_without_parens(call.callee)
			#partial switch c in callee {
			case ^ast.Ident_Ref:
				return c != nil && _is_svelte_rune_name(c.name)
			case ^ast.Static_Member_Expr:
				if c != nil {
					if obj, ok := ast.expr_without_parens(c.object).(^ast.Ident_Ref); ok && obj != nil {
						return _is_svelte_rune_name(obj.name)
					}
				}
			}
			return false
		}
	}
	return false
}

@(private = "file", require_results)
_is_svelte_rune_name :: #force_inline proc "contextless" (name: string) -> bool {
	switch name {
	case "$state", "$props", "$bindable", "$derived":
		return true
	}
	return false
}

// Return (binding_count, true) iff every Binding_Ident in `pat` has a valid symbol with 0 `.Write` references
// and no direct `eval` in its declaring scope.
@(private = "file", require_results)
_pattern_all_bindings_never_reassigned :: proc "contextless" (
	l: ^_Linter,
	pat: ast.Binding_Pattern,
) -> (
	count: int,
	safe: bool,
) {
	if pat == nil {
		return 0, true
	}
	switch p in pat {
	case ^ast.Invalid_Binding:
		return 0, false
	case ^ast.Binding_Ident:
		if p == nil || syntax.symbol_id_is_none(p.symbol_id) {
			return 0, false
		}
		sc := &l.sem.scoping
		scope_id := semantic.scoping_symbol_scope(sc, p.symbol_id)
		if !syntax.scope_id_is_none(scope_id) {
			if .Direct_Eval in semantic.scoping_scope_flags(sc, scope_id) {
				return 0, false
			}
			if len(l.opts.template_mutated_names) > 0 {
				top_scope := l.opts.scope_start
				if syntax.scope_id_is_none(top_scope) {
					top_scope = syntax.SCOPE_ID_ROOT
				}
				if scope_id == top_scope || scope_id == syntax.SCOPE_ID_ROOT {
					if _slice_contains_str(l.opts.template_mutated_names, p.name) {
						return 0, false
					}
				}
			}
		}
		refs := semantic.scoping_symbol_resolved_references(sc, p.symbol_id)
		for ref_id in refs {
			if .Write in semantic.scoping_reference_flags(sc, ref_id) {
				return 0, false
			}
		}
		return 1, true
	case ^ast.Object_Pattern:
		if p == nil {
			return 0, false
		}
		total := 0
		for &prop in p.properties {
			c, ok := _pattern_all_bindings_never_reassigned(l, prop.value)
			if !ok {
				return 0, false
			}
			total += c
		}
		if p.rest != nil {
			c, ok := _pattern_all_bindings_never_reassigned(l, p.rest.argument)
			if !ok {
				return 0, false
			}
			total += c
		}
		return total, true
	case ^ast.Array_Pattern:
		if p == nil {
			return 0, false
		}
		total := 0
		for elem in p.elements {
			if bp, ok := elem.(ast.Binding_Pattern); ok {
				c, b_ok := _pattern_all_bindings_never_reassigned(l, bp)
				if !b_ok {
					return 0, false
				}
				total += c
			}
		}
		if p.rest != nil {
			c, ok := _pattern_all_bindings_never_reassigned(l, p.rest.argument)
			if !ok {
				return 0, false
			}
			total += c
		}
		return total, true
	case ^ast.Assignment_Pattern:
		if p == nil {
			return 0, false
		}
		return _pattern_all_bindings_never_reassigned(l, p.left)
	}
	return 0, false
}

// =============================================================================
// Rule 36: `no-console` (X12012)
// =============================================================================

@(private = "package")
_check_no_console :: proc(l: ^_Linter, call: ^ast.Call_Expr) {
	if !(.No_Console in l.enabled) || call == nil {
		return
	}
	callee := ast.expr_without_parens(call.callee)
	obj: ast.Expr = nil
	method := ""
	#partial switch c in callee {
	case ^ast.Static_Member_Expr:
		if c == nil {
			return
		}
		obj = c.object
		method = c.property.name
	case ^ast.Computed_Member_Expr:
		if c == nil {
			return
		}
		m, ok := _static_string_expr(c.expression)
		if !ok {
			return
		}
		obj = c.object
		method = m
	case:
		return
	}

	// FP GUARD: Allow `console.warn` and `console.error` by default.
	if !_is_disallowed_console_method(method) {
		return
	}

	obj_u := ast.expr_without_parens(obj)
	#partial switch o in obj_u {
	case ^ast.Ident_Ref:
		if o == nil || o.name != "console" {
			return
		}
		// FP GUARD: Skip locally shadowed `console` variable (ignoring synthetic host globals).
		if _is_locally_bound_ident(l, o) {
			return
		}
	case ^ast.Static_Member_Expr:
		if o == nil || o.property.name != "console" {
			return
		}
		base_id, is_id := ast.expr_without_parens(o.object).(^ast.Ident_Ref)
		if !is_id || base_id == nil || base_id.name != "globalThis" {
			return
		}
	case:
		return
	}

	_emit_diag(
		l,
		.No_Console,
		call.span,
		expected = "structured logger or console.warn/console.error",
		found    = method,
		hint     = "avoid debug console calls in production code (console.warn and console.error are allowed)",
	)
}

@(private = "file", require_results)
_is_disallowed_console_method :: #force_inline proc "contextless" (name: string) -> bool {
	switch name {
	case "log", "debug", "info", "trace", "dir", "table", "time", "timeEnd":
		return true
	}
	return false
}

// =============================================================================
// Rule 37: `explicit-function-return-type` (X12013)
// =============================================================================

@(private = "package")
_check_explicit_fn_decl_return_type :: proc(l: ^_Linter, fn: ^ast.Function_Node) {
	if !l.is_ts || !(.Explicit_Function_Return_Type in l.enabled) || fn == nil {
		return
	}
	if fn.kind != .Declaration || fn.name == nil || fn.return_type != nil {
		return
	}
	if l.is_dts || l.ambient_depth > 0 || (.Declare in fn.flags) || fn.body == nil {
		return
	}
	if _fn_body_is_exempt_return(fn.body) {
		return
	}
	_emit_diag(
		l,
		.Explicit_Function_Return_Type,
		fn.name.span,
		expected = "explicit return type annotation",
		found    = fn.name.name,
		hint     = "missing explicit return type on function declaration",
	)
}

@(private = "package")
_check_explicit_method_return_type :: proc(l: ^_Linter, method: ^ast.Method_Definition) {
	if !l.is_ts || !(.Explicit_Function_Return_Type in l.enabled) || method == nil || method.value == nil {
		return
	}
	// FP GUARD: `constructor` and `set` accessors cannot have return type annotations in TypeScript.
	if method.kind == .Constructor || method.kind == .Set {
		return
	}
	if l.is_dts || l.ambient_depth > 0 || (.Declare in method.flags) || (.Abstract in method.flags) {
		return
	}
	fn := method.value
	if fn.return_type != nil || fn.body == nil {
		return
	}
	if _fn_body_is_exempt_return(fn.body) {
		return
	}
	_emit_diag(
		l,
		.Explicit_Function_Return_Type,
		ast.property_key_span(method.key),
		expected = "explicit return type annotation",
		hint     = "missing explicit return type on class method",
	)
}

@(private = "package")
_check_explicit_var_fn_return_type :: proc(l: ^_Linter, decl: ^ast.Variable_Declaration, is_for_in_or_of: bool) {
	if !l.is_ts || !(.Explicit_Function_Return_Type in l.enabled) || decl == nil || is_for_in_or_of {
		return
	}
	// Only enforce on top-level / exported variable function declarations (never inline local helpers/callbacks).
	if l.fn_depth > 0 || l.is_dts || l.ambient_depth > 0 || decl.declare {
		return
	}
	for &vd in decl.declarations {
		// FP GUARD: Variable already has explicit type annotation (`const f: MyFn = (x) => x + 1`).
		if vd.type_annotation != nil || vd.init == nil {
			continue
		}
		id, is_id := vd.binding.(^ast.Binding_Ident)
		if !is_id || id == nil {
			continue
		}
		// FP GUARD: Unwrap ONLY Parens (NOT `satisfies` / `as` / IIFE `Call_Expr`).
		init_u := ast.expr_without_parens(vd.init)
		#partial switch fn in init_u {
		case ^ast.Arrow_Function_Expr:
			if fn == nil || fn.return_type != nil {
				continue
			}
			if _arrow_body_is_exempt_return(fn.body) {
				continue
			}
			_emit_diag(
				l,
				.Explicit_Function_Return_Type,
				id.span,
				expected = "explicit return type annotation",
				found    = id.name,
				hint     = "missing explicit return type on arrow function",
			)
		case ^ast.Function_Node:
			if fn == nil || fn.return_type != nil || fn.body == nil {
				continue
			}
			if _fn_body_is_exempt_return(fn.body) {
				continue
			}
			_emit_diag(
				l,
				.Explicit_Function_Return_Type,
				id.span,
				expected = "explicit return type annotation",
				found    = id.name,
				hint     = "missing explicit return type on function expression",
			)
		}
	}
}

@(private = "file", require_results)
_arrow_body_is_exempt_return :: proc "contextless" (body: ast.Arrow_Function_Body) -> bool {
	switch b in body {
	case ^ast.Function_Body:
		return _fn_body_is_exempt_return(b)
	case ast.Expr:
		return _expr_is_exempt_return(b)
	}
	return false
}

@(private = "file", require_results)
_fn_body_is_exempt_return :: proc "contextless" (body: ^ast.Function_Body) -> bool {
	if body == nil || len(body.statements) != 1 {
		return false
	}
	ret, ok := body.statements[0].(^ast.Return_Stmt)
	if !ok || ret == nil || ret.argument == nil {
		return false
	}
	return _expr_is_exempt_return(ret.argument)
}

@(private = "file", require_results)
_expr_is_exempt_return :: proc "contextless" (expr: ast.Expr) -> bool {
	u := ast.expr_without_parens(expr)
	// FP GUARD: Higher-order function returning an arrow or function expression directly.
	#partial switch v in u {
	case ^ast.Arrow_Function_Expr, ^ast.Function_Node:
		return v != nil
	case ^ast.Ts_As_Expr:
		// FP GUARD: Direct `as const` expression return (`() => ({ a: 1 } as const)`).
		if v != nil {
			if ref, is_ref := v.type_annotation.(^ast.Ts_Type_Reference); is_ref && ref != nil {
				return ref.qualified == nil && ref.type_arguments == nil && ref.ident.name == "const"
			}
		}
	}
	return false
}

// =============================================================================
// Rule 38: `prefer-node-protocol` (X12014)
// =============================================================================

@(private = "package")
_check_prefer_node_protocol_lit :: proc(l: ^_Linter, lit: ^ast.String_Literal) {
	if !(.Prefer_Node_Protocol in l.enabled) || lit == nil {
		return
	}
	spec, ok := _string_lit_value(lit)
	if !ok || !is_bare_node_builtin(spec) {
		return
	}
	_emit_prefer_node_protocol(l, spec, lit.span)
}

@(private = "package")
_check_prefer_node_protocol_expr :: proc(l: ^_Linter, expr: ast.Expr) {
	if !(.Prefer_Node_Protocol in l.enabled) || expr == nil {
		return
	}
	u := ast.expr_without_parens(expr)
	#partial switch v in u {
	case ^ast.String_Literal:
		_check_prefer_node_protocol_lit(l, v)
	case ^ast.Template_Literal:
		if v != nil && len(v.expressions) == 0 && len(v.quasis) == 1 {
			if spec, ok := _static_string_expr(u); ok && is_bare_node_builtin(spec) {
				_emit_prefer_node_protocol(l, spec, v.span)
			}
		}
	}
}

@(private = "package")
_check_prefer_node_protocol_require :: proc(l: ^_Linter, call: ^ast.Call_Expr) {
	if !(.Prefer_Node_Protocol in l.enabled) || call == nil || len(call.arguments) != 1 {
		return
	}
	callee, is_id := ast.expr_without_parens(call.callee).(^ast.Ident_Ref)
	if !is_id || callee == nil || callee.name != "require" {
		return
	}
	arg0, is_expr := ast.argument_as_expr(call.arguments[0])
	if !is_expr {
		return
	}
	_check_prefer_node_protocol_expr(l, arg0)
}

@(private = "file")
_emit_prefer_node_protocol :: proc(l: ^_Linter, spec: string, lit_span: sp.Span) {
	has_fix := false
	fix_span := sp.SPAN_NONE
	if sp.is_valid(lit_span) && lit_span.end >= lit_span.start + 2 {
		if raw, ok := _src_slice(l, lit_span); ok && len(raw) >= 2 {
			q := raw[0]
			if q == '"' || q == '\'' || q == '`' {
				has_fix = true
				fix_span = sp.empty_at(lit_span.start + 1)
			}
		}
	}

	expected_str := "node:<builtin>"
	if built, b_ok := _scratch_concat3(l, "node:", spec, ""); b_ok {
		expected_str = built
	}

	_emit_diag(
		l,
		.Prefer_Node_Protocol,
		lit_span,
		expected        = expected_str,
		found           = spec,
		hint            = "use the node: protocol prefix when importing Node.js built-in modules",
		has_fix         = has_fix,
		fix_span        = fix_span,
		fix_replacement = "node:",
		fix_safety      = .Safe,
	)
}

// =============================================================================
// Rule 39: `no-useless-promise-resolve-reject` (X12015)
// =============================================================================

@(private = "package")
_check_useless_promise_resolve_reject :: proc(l: ^_Linter, expr: ast.Expr) {
	if !(.No_Useless_Promise_Resolve_Reject in l.enabled) || !l.in_async_fn || expr == nil {
		return
	}
	call, ok := ast.expr_without_parens(expr).(^ast.Call_Expr)
	if !ok || call == nil || call.optional {
		return
	}
	sm, is_sm := ast.expr_without_parens(call.callee).(^ast.Static_Member_Expr)
	if !is_sm || sm == nil || sm.optional {
		return
	}
	obj, is_id := ast.expr_without_parens(sm.object).(^ast.Ident_Ref)
	if !is_id || obj == nil || obj.name != "Promise" {
		return
	}

	if sm.property.name == "resolve" {
		_emit_diag(
			l,
			.No_Useless_Promise_Resolve_Reject,
			call.span,
			expected = "direct return value",
			found    = "Promise.resolve()",
			hint     = "async functions wrap return values in a Promise automatically; return the value directly",
		)
	} else if sm.property.name == "reject" {
		_emit_diag(
			l,
			.No_Useless_Promise_Resolve_Reject,
			call.span,
			expected = "throw expression",
			found    = "Promise.reject()",
			hint     = "async functions reject automatically when throwing; throw the error directly",
		)
	}
}

// =============================================================================
// Svelte 5 JS/TS Rules:
// - `svelte/no-legacy-context` (X14406) — getContext/setContext/hasContext from "svelte"
// - `svelte/no-document-query` (X14407) — document.querySelector*/getElement(s)By* in .svelte components
// - `svelte/no-legacy-slots`   (X14414) — $$slots reference in .svelte component scripts
// =============================================================================

@(private = "package")
_check_svelte_legacy_context :: proc(l: ^_Linter, imp: ^ast.Import_Declaration) {
	if !(.Svelte_No_Legacy_Context in l.enabled) || imp == nil || imp.source == nil {
		return
	}
	if imp.import_kind == .Type {
		return
	}
	mod_spec, ok := _string_lit_value(imp.source)
	if !ok || mod_spec != "svelte" {
		return
	}
	for spec in imp.specifiers {
		sp_item, is_named := spec.(^ast.Import_Specifier)
		if !is_named || sp_item == nil || sp_item.import_kind == .Type {
			continue
		}
		imported_name := ""
		switch im in sp_item.imported {
		case ^ast.Ident_Name:
			if im != nil {
				imported_name = im.name
			}
		case ^ast.Ident_Ref:
			if im != nil {
				imported_name = im.name
			}
		case ^ast.String_Literal:
			if s, s_ok := _string_lit_value(im); s_ok {
				imported_name = s
			}
		}
		switch imported_name {
		case "getContext", "setContext", "hasContext":
			_emit_diag(
				l,
				.Svelte_No_Legacy_Context,
				sp_item.span,
				expected = "createContext",
				found    = imported_name,
				hint     = "use type-safe createContext() from 'svelte' instead of legacy getContext/setContext/hasContext",
			)
		}
	}
}

@(private = "package")
_check_svelte_document_query :: proc(l: ^_Linter, call: ^ast.Call_Expr) {
	if !l.opts.is_svelte_component || !(.Svelte_No_Document_Query in l.enabled) || call == nil {
		return
	}
	callee := ast.expr_without_parens(call.callee)
	obj: ast.Expr = nil
	method := ""
	#partial switch c in callee {
	case ^ast.Static_Member_Expr:
		if c == nil {
			return
		}
		obj = c.object
		method = c.property.name
	case ^ast.Computed_Member_Expr:
		if c == nil {
			return
		}
		m, ok := _static_string_expr(c.expression)
		if !ok {
			return
		}
		obj = c.object
		method = m
	case:
		return
	}

	found_label, is_dom_query := _svelte_document_query_label(method)
	if !is_dom_query {
		return
	}

	obj_u := ast.expr_without_parens(obj)
	#partial switch o in obj_u {
	case ^ast.Ident_Ref:
		if o == nil || o.name != "document" {
			return
		}
		if _is_locally_bound_ident(l, o) {
			return
		}
	case ^ast.Static_Member_Expr:
		if o == nil || o.property.name != "document" {
			return
		}
		base_id, is_id := ast.expr_without_parens(o.object).(^ast.Ident_Ref)
		if !is_id || base_id == nil || (base_id.name != "window" && base_id.name != "globalThis") {
			return
		}
		if _is_locally_bound_ident(l, base_id) {
			return
		}
	case:
		return
	}

	_emit_diag(
		l,
		.Svelte_No_Document_Query,
		call.span,
		expected = "bind:this or {@attach ...}",
		found    = found_label,
		hint     = "avoid direct document DOM queries in Svelte components; use bind:this, {@attach ...}, or element parameters",
	)
}

@(private = "package")
_check_svelte_legacy_slots_ident :: proc(l: ^_Linter, ident: ^ast.Ident_Ref) {
	if !l.opts.is_svelte_component || !(.Svelte_No_Legacy_Slots in l.enabled) || ident == nil {
		return
	}
	if ident.name != "$$slots" {
		return
	}
	if _is_locally_bound_ident(l, ident) {
		return
	}
	_emit_diag(
		l,
		.Svelte_No_Legacy_Slots,
		ident.span,
		expected = "snippet props via $props()",
		found    = "$$slots",
		hint     = "replace legacy $$slots with optional snippet props from $props()",
	)
}

@(private = "package", require_results)
_is_locally_bound_ident :: #force_inline proc "contextless" (l: ^_Linter, ident: ^ast.Ident_Ref) -> bool {
	if l.sem == nil || ident == nil || syntax.reference_id_is_none(ident.reference_id) {
		return false
	}
	sym_id := semantic.scoping_reference_symbol(&l.sem.scoping, ident.reference_id)
	if syntax.symbol_id_is_none(sym_id) {
		return false
	}
	return .Host_Global not_in semantic.scoping_symbol_flags(&l.sem.scoping, sym_id)
}

@(private = "file", require_results)
_svelte_document_query_label :: #force_inline proc "contextless" (method: string) -> (string, bool) {
	switch method {
	case "querySelector":
		return "document.querySelector", true
	case "querySelectorAll":
		return "document.querySelectorAll", true
	case "getElementById":
		return "document.getElementById", true
	case "getElementsByClassName":
		return "document.getElementsByClassName", true
	case "getElementsByTagName":
		return "document.getElementsByTagName", true
	}
	return "", false
}
