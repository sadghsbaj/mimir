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
	sym_count := int(semantic.scoping_symbol_count(sc))
	for i in 0 ..< sym_count {
		sym_id := syntax.Symbol_Id(i)
		if i < len(l.exempt_symbols) && l.exempt_symbols[i] {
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
		scope_id := semantic.scoping_symbol_scope(sc, sym_id)
		if scope_id == syntax.Scope_Id(0) {
			if l.opts.is_embedded {
				continue
			}
			if _slice_contains_str(l.opts.template_used_names, name) {
				continue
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
_check_no_debugger :: proc(l: ^_Linter, stmt: ^ast.Debugger_Stmt, safe_to_remove: bool) {
	if !(.No_Debugger in l.enabled) || stmt == nil {
		return
	}
	_emit_diag(
		l,
		.No_Debugger,
		stmt.span,
		found           = "debugger",
		hint            = "remove debugger statement before committing",
		has_fix         = safe_to_remove,
		fix_span        = stmt.span,
		fix_replacement = "",
		fix_safety      = .Safe,
	)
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
	// FP GUARD: Svelte 4 `$:` reactive label in embedded scripts.
	if l.opts.is_embedded && frame.label_name == "$" {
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
