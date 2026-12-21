#+vet explicit-allocators
package lint_js

import "mimir:ast"
import "mimir:diag"
import "mimir:semantic"
import sp "mimir:span"
import "mimir:syntax"

// =============================================================================
// Astro JS/TS Rules:
// - `astro/no-deprecated-astro-glob`        (X14603) — removed Astro.glob()
// - `astro/no-deprecated-view-transitions`  (X14604) — deprecated ViewTransitions import (non-.astro files)
// - `astro/no-deprecated-zod-import`        (X14605) — deprecated z import from astro:content / astro:schema
// - `astro/no-deprecated-entry-render`      (X14606) — removed entry.render() on Content Collection entries
// =============================================================================

// -----------------------------------------------------------------------------
// Rule: `astro/no-deprecated-astro-glob` (X14603)
// -----------------------------------------------------------------------------

@(private = "package")
_check_astro_glob :: proc(l: ^_Linter, call: ^ast.Call_Expr) {
	if !(.Astro_No_Deprecated_Astro_Glob in l.enabled) || call == nil {
		return
	}
	callee := _unwrap_parens_and_chain(call.callee)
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

	if method != "glob" {
		return
	}

	ident, is_id := _unwrap_parens_and_chain(obj).(^ast.Ident_Ref)
	if !is_id || ident == nil || ident.name != "Astro" {
		return
	}

	// Precision guard: skip when `Astro` is locally bound/shadowed (ignoring .Host_Global).
	if _is_locally_shadowed_non_host_global(l, ident) {
		return
	}

	_emit_diag(
		l,
		.Astro_No_Deprecated_Astro_Glob,
		call.span,
		expected = "import.meta.glob() or Content Layer glob()",
		found    = "Astro.glob()",
		hint     = "Astro.glob() was removed in Astro 5; use import.meta.glob() or a Content Layer glob() loader in src/content.config.ts",
	)
}

// -----------------------------------------------------------------------------
// Rules on Import Declarations:
// - `astro/no-deprecated-view-transitions` (X14604) — non-.astro files only
// - `astro/no-deprecated-zod-import`       (X14605) — all JS/TS & .astro frontmatter
// -----------------------------------------------------------------------------

@(private = "package")
_check_astro_import :: proc(l: ^_Linter, imp: ^ast.Import_Declaration) {
	if imp == nil || imp.source == nil {
		return
	}
	check_vt := !l.opts.is_astro_frontmatter && (.Astro_No_Deprecated_View_Transitions in l.enabled)
	check_zod := .Astro_No_Deprecated_Zod_Import in l.enabled
	if !check_vt && !check_zod {
		return
	}

	mod_spec, ok := _string_lit_value(imp.source)
	if !ok {
		return
	}

	if check_vt && mod_spec == "astro:transitions" {
		_check_astro_view_transitions_js(l, imp)
	}
	if check_zod && (mod_spec == "astro:content" || mod_spec == "astro:schema") {
		_check_astro_zod_import(l, imp)
	}
}

@(private = "file")
_check_astro_view_transitions_js :: proc(l: ^_Linter, imp: ^ast.Import_Declaration) {
	for spec in imp.specifiers {
		sp_item, is_named := spec.(^ast.Import_Specifier)
		if !is_named || sp_item == nil {
			continue
		}
		imp_name, imp_span, is_str_lit := _import_export_name_info(sp_item.imported)
		if imp_name != "ViewTransitions" {
			continue
		}

		// Case A (aliased): `import { ViewTransitions as VT } from "astro:transitions"` -> .Safe fix!
		// Case C (unaliased in standalone .ts/.js): emit diagnostic WITHOUT breaking fix.
		is_aliased := sp_item.local != nil && (sp_item.local.name != "ViewTransitions" || imp_span != sp_item.local.span)

		has_fix := false
		fix_span := sp.SPAN_NONE
		fix_repl := "ClientRouter"
		if is_aliased && sp.is_valid(imp_span) {
			if raw, r_ok := _src_slice(l, imp_span); r_ok {
				if !is_str_lit && raw == "ViewTransitions" {
					has_fix = true
					fix_span = imp_span
					fix_repl = "ClientRouter"
				} else if is_str_lit && len(raw) >= 2 && (raw[0] == '"' || raw[0] == '\'') && raw[len(raw) - 1] == raw[0] {
					has_fix = true
					fix_span = imp_span
					fix_repl = "\"ClientRouter\"" if raw[0] == '"' else "'ClientRouter'"
				}
			}
		}

		_emit_diag(
			l,
			.Astro_No_Deprecated_View_Transitions,
			sp_item.span,
			expected        = "ClientRouter",
			found           = "ViewTransitions",
			hint            = "ViewTransitions was renamed to ClientRouter in Astro 5; import { ClientRouter } from \"astro:transitions\" instead",
			has_fix         = has_fix,
			fix_span        = fix_span,
			fix_replacement = fix_repl,
			fix_safety      = .Safe,
		)
	}
}

@(private = "file")
_check_astro_zod_import :: proc(l: ^_Linter, imp: ^ast.Import_Declaration) {
	// Pre-count named specifiers, default specifier, and `z` specifiers in this import.
	named_count := 0
	z_count := 0
	def_spec: ^ast.Import_Default_Specifier = nil
	for spec in imp.specifiers {
		switch sp_item in spec {
		case ^ast.Import_Specifier:
			if sp_item != nil {
				named_count += 1
				imp_name, _, _ := _import_export_name_info(sp_item.imported)
				if imp_name == "z" {
					z_count += 1
				}
			}
		case ^ast.Import_Default_Specifier:
			def_spec = sp_item
		case ^ast.Import_Namespace_Specifier:
		}
	}
	if z_count == 0 {
		return
	}

	// Determine quote character on the module source literal.
	quote: u8 = '"'
	source_valid := false
	if raw_src, s_ok := _src_slice(l, imp.source.span); s_ok && len(raw_src) >= 2 {
		q := raw_src[0]
		if (q == '"' || q == '\'') && raw_src[len(raw_src) - 1] == q {
			quote = q
			source_valid = true
		}
	}

	for spec, idx in imp.specifiers {
		sp_item, is_named := spec.(^ast.Import_Specifier)
		if !is_named || sp_item == nil {
			continue
		}
		imp_name, _, _ := _import_export_name_info(sp_item.imported)
		if imp_name != "z" {
			continue
		}

		// Case 1: Solo specifier (`len(imp.specifiers) == 1`, no default/namespace import).
		// Replace the module specifier literal with `"astro/zod"` / `'astro/zod'` preserving quote style,
		// unless `"astro/zod"` is already imported or already scheduled to be introduced in this file.
		if len(imp.specifiers) == 1 {
			has_fix :=
				source_valid &&
				sp.is_valid(imp.source.span) &&
				!l.has_astro_zod_import &&
				!l.emitted_astro_zod_insert
			if has_fix {
				l.emitted_astro_zod_insert = true
			}
			repl := "\"astro/zod\"" if quote == '"' else "'astro/zod'"
			_emit_diag(
				l,
				.Astro_No_Deprecated_Zod_Import,
				sp_item.span,
				expected        = "import { z } from \"astro/zod\"",
				found           = "z",
				hint            = "importing z from astro:content or astro:schema is deprecated; import { z } from \"astro/zod\" instead",
				has_fix         = has_fix,
				fix_span        = imp.source.span,
				fix_replacement = repl,
				fix_safety      = .Safe,
			)
			return
		}

		// Case 2: Mixed import.
		// If `"astro/zod"` is already imported, or multiple `z` specifiers exist in the same import,
		// or we already scheduled an `astro/zod` insertion in this file, emit without a fix.
		if l.has_astro_zod_import || z_count > 1 || l.emitted_astro_zod_insert || !source_valid {
			_emit_diag(
				l,
				.Astro_No_Deprecated_Zod_Import,
				sp_item.span,
				expected = "import { z } from \"astro/zod\"",
				found    = "z",
				hint     = "importing z from astro:content or astro:schema is deprecated; import { z } from \"astro/zod\" instead",
			)
			continue
		}

		del_span, del_repl, del_ok := _compute_mixed_zod_removal_span(l, imp, idx, sp_item, named_count, def_spec)
		ins_text, ins_ok := _build_astro_zod_import_line(l, imp, sp_item, quote)
		if !del_ok || !ins_ok || !sp.is_valid(imp.span) || del_span.end > imp.span.end {
			_emit_diag(
				l,
				.Astro_No_Deprecated_Zod_Import,
				sp_item.span,
				expected = "import { z } from \"astro/zod\"",
				found    = "z",
				hint     = "importing z from astro:content or astro:schema is deprecated; import { z } from \"astro/zod\" instead",
			)
			continue
		}

		edits := [2]diag.Fix_Edit{
			{span = del_span, replacement = del_repl},
			{span = sp.empty_at(imp.span.end), replacement = ins_text},
		}
		l.emitted_astro_zod_insert = true
		_emit_diag_multi_fix(
			l,
			.Astro_No_Deprecated_Zod_Import,
			sp_item.span,
			edits[:],
			expected   = "import { z } from \"astro/zod\"",
			found      = "z",
			hint       = "importing z from astro:content or astro:schema is deprecated; import { z } from \"astro/zod\" instead",
			fix_safety = .Safe,
		)
	}
}

@(private = "file", require_results)
_compute_mixed_zod_removal_span :: proc "contextless" (
	l: ^_Linter,
	imp: ^ast.Import_Declaration,
	spec_idx: int,
	sp_item: ^ast.Import_Specifier,
	named_count: int,
	def_spec: ^ast.Import_Default_Specifier,
) -> (del_span: sp.Span, del_repl: string, ok: bool) {
	if !sp.is_valid(sp_item.span) || !sp.is_valid(imp.span) {
		return sp.SPAN_NONE, "", false
	}
	local_spec, ok_s := sp.unshift(sp_item.span, l.prog_base)
	local_imp, ok_i := sp.unshift(imp.span, l.prog_base)
	if !ok_s || !ok_i || local_imp.end > u32(len(l.src)) || local_spec.end > local_imp.end {
		return sp.SPAN_NONE, "", false
	}

	// Subcase A: `import def, { z } from "astro:content"` -> remove `, { z }` cleanly.
	// If `}` is immediately followed by non-whitespace (`import def, { z }from ...`), emit `" "`
	// so `def` and `from` never fuse into `deffrom`!
	if named_count == 1 {
		if def_spec == nil || !sp.is_valid(def_spec.span) {
			return sp.SPAN_NONE, "", false
		}
		local_def, ok_d := sp.unshift(def_spec.span, l.prog_base)
		if !ok_d || local_def.end > local_spec.start {
			return sp.SPAN_NONE, "", false
		}
		// Find closing `}` after `z` inside `imp.span`.
		pos := local_spec.end
		rbrace := u32(0)
		found_rb := false
		for pos < local_imp.end {
			ch := l.src[pos]
			if ch == '}' {
				rbrace = pos
				found_rb = true
				break
			}
			if ch != ' ' && ch != '\t' && ch != '\n' && ch != '\r' && ch != ',' {
				return sp.SPAN_NONE, "", false
			}
			pos += 1
		}
		if !found_rb {
			return sp.SPAN_NONE, "", false
		}
		del_start := local_def.end
		del_end := rbrace + 1
		if _has_comment_in_range(l.src, del_start, del_end) {
			return sp.SPAN_NONE, "", false
		}
		repl := ""
		if del_end < local_imp.end {
			nxt := l.src[del_end]
			if nxt != ' ' && nxt != '\t' && nxt != '\n' && nxt != '\r' {
				repl = " "
			}
		}
		return sp.from_bounds(del_start + l.prog_base, del_end + l.prog_base), repl, true
	}

	// Subcase B: `named_count >= 2` -> find adjacent named specifier to remove specifier + comma cleanly.
	next_named: ^ast.Import_Specifier = nil
	for j := spec_idx + 1; j < len(imp.specifiers); j += 1 {
		if ns, is_ns := imp.specifiers[j].(^ast.Import_Specifier); is_ns && ns != nil {
			next_named = ns
			break
		}
	}
	if next_named != nil {
		local_next, ok_n := sp.unshift(next_named.span, l.prog_base)
		if !ok_n || local_next.start <= local_spec.end || local_next.start > local_imp.end {
			return sp.SPAN_NONE, "", false
		}
		if !_range_has_comma_only_ws(l.src, local_spec.end, local_next.start) {
			return sp.SPAN_NONE, "", false
		}
		if _has_comment_in_range(l.src, local_spec.start, local_next.start) {
			return sp.SPAN_NONE, "", false
		}
		return sp.from_bounds(local_spec.start + l.prog_base, local_next.start + l.prog_base), "", true
	}

	// `z` is the last named specifier: find previous named specifier and delete `[prev.end, spec.end)`.
	prev_named: ^ast.Import_Specifier = nil
	for j := spec_idx - 1; j >= 0; j -= 1 {
		if ps, is_ps := imp.specifiers[j].(^ast.Import_Specifier); is_ps && ps != nil {
			prev_named = ps
			break
		}
	}
	if prev_named == nil {
		return sp.SPAN_NONE, "", false
	}
	local_prev, ok_p := sp.unshift(prev_named.span, l.prog_base)
	if !ok_p || local_prev.end >= local_spec.start || local_spec.end > local_imp.end {
		return sp.SPAN_NONE, "", false
	}
	if !_range_has_comma_only_ws(l.src, local_prev.end, local_spec.start) {
		return sp.SPAN_NONE, "", false
	}
	if _has_comment_in_range(l.src, local_prev.end, local_spec.end) {
		return sp.SPAN_NONE, "", false
	}
	return sp.from_bounds(local_prev.end + l.prog_base, local_spec.end + l.prog_base), "", true
}

@(private = "file", require_results)
_range_has_comma_only_ws :: proc "contextless" (src: string, start, end: u32) -> bool {
	if end <= start || uint(end) > uint(len(src)) {
		return false
	}
	commas := 0
	for i := start; i < end; i += 1 {
		c := src[i]
		if c == ',' {
			commas += 1
		} else if c != ' ' && c != '\t' && c != '\n' && c != '\r' {
			return false
		}
	}
	return commas == 1
}

@(private = "file", require_results)
_build_astro_zod_import_line :: proc(
	l: ^_Linter,
	imp: ^ast.Import_Declaration,
	sp_item: ^ast.Import_Specifier,
	quote: u8,
) -> (string, bool) {
	local_imp, ok_i := sp.unshift(imp.span, l.prog_base)
	if !ok_i || local_imp.start > u32(len(l.src)) {
		return "", false
	}

	// Preserve leading horizontal indentation of the import statement's line.
	line_start := local_imp.start
	for line_start > 0 && l.src[line_start - 1] != '\n' && l.src[line_start - 1] != '\r' {
		line_start -= 1
	}
	indent_end := line_start
	for indent_end < local_imp.start && (l.src[indent_end] == ' ' || l.src[indent_end] == '\t') {
		indent_end += 1
	}
	indent := l.src[line_start:indent_end] if indent_end == local_imp.start else ""

	eol := _detect_astro_line_ending(l.src)
	is_type := imp.import_kind == .Type || sp_item.import_kind == .Type
	prefix := "import type { z" if is_type else "import { z"
	has_alias := sp_item.local != nil && sp_item.local.name != "z"
	alias_mid := " as " if has_alias else ""
	alias_name := sp_item.local.name if has_alias else ""
	suffix := " } from \"astro/zod\";" if quote == '"' else " } from 'astro/zod';"

	total := len(eol) + len(indent) + len(prefix) + len(alias_mid) + len(alias_name) + len(suffix)
	buf, err := non_zero_make([]u8, total, l.work_alloc)
	if err != nil {
		return "", false
	}
	pos := 0
	copy(buf[pos:], eol)
	pos += len(eol)
	if len(indent) > 0 {
		copy(buf[pos:], indent)
		pos += len(indent)
	}
	copy(buf[pos:], prefix)
	pos += len(prefix)
	if has_alias {
		copy(buf[pos:], alias_mid)
		pos += len(alias_mid)
		copy(buf[pos:], alias_name)
		pos += len(alias_name)
	}
	copy(buf[pos:], suffix)
	return string(buf), true
}

@(private = "file", require_results)
_detect_astro_line_ending :: proc "contextless" (src: string) -> string {
	for i := 0; i < len(src); i += 1 {
		if src[i] == '\n' {
			if i > 0 && src[i - 1] == '\r' {
				return "\r\n"
			}
			return "\n"
		}
	}
	return "\n"
}

// -----------------------------------------------------------------------------
// Rule: `astro/no-deprecated-entry-render` (X14606)
// -----------------------------------------------------------------------------

@(private = "package")
_check_astro_entry_render :: proc(l: ^_Linter, call: ^ast.Call_Expr) {
	if !(.Astro_No_Deprecated_Entry_Render in l.enabled) || call == nil {
		return
	}

	// STRICT 0-FP GUARD 1: Must be a 0-argument call (`entry.render()`, never `renderer.render(scene, cam)`).
	if len(call.arguments) != 0 {
		return
	}

	// STRICT 0-FP GUARD 2: Activation guard.
	// - Standalone .ts/.js: ONLY activate when file imports from "astro:content".
	// - .astro frontmatter: activate when file imports from "astro:content" OR call is awaited / Promise.all / .then.
	if !l.has_astro_content_import {
		if !l.opts.is_astro_frontmatter {
			return
		}
		if l.astro_await_render_call != call && l.astro_promise_depth == 0 {
			return
		}
	}

	callee := _unwrap_parens_and_chain(call.callee)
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

	if method != "render" {
		return
	}

	// STRICT 0-FP GUARD 3: Never match `this.render()`, `super.render()`, or non-collection renderer names.
	obj_u := _unwrap_parens_and_chain(obj)
	#partial switch o in obj_u {
	case ^ast.This_Expr, ^ast.Super_Expr:
		return
	case ^ast.Ident_Ref:
		if o == nil || _is_non_collection_renderer_name(o.name) {
			return
		}
	case ^ast.Static_Member_Expr:
		if o != nil && _is_non_collection_renderer_name(o.property.name) {
			return
		}
	}

	_emit_diag(
		l,
		.Astro_No_Deprecated_Entry_Render,
		call.span,
		expected = "render(entry) from \"astro:content\"",
		found    = "entry.render()",
		hint     = "entry.render() was removed in Astro 5; use import { render } from \"astro:content\" and await render(entry)",
	)
}

// -----------------------------------------------------------------------------
// Shared Astro JS Helpers
// -----------------------------------------------------------------------------

@(private = "package", require_results)
_unwrap_direct_call_expr :: proc "contextless" (expr: ast.Expr) -> ^ast.Call_Expr {
	e := expr
	for e != nil {
		#partial switch v in e {
		case ^ast.Paren_Expr:
			e = v.expression if v != nil else nil
		case ^ast.Chain_Expr:
			if v == nil {
				return nil
			}
			#partial switch ce in v.expression {
			case ^ast.Call_Expr:
				return ce
			case ^ast.Ts_Non_Null_Expr:
				e = ce.expression if ce != nil else nil
			case:
				return nil
			}
		case ^ast.Ts_Non_Null_Expr:
			e = v.expression if v != nil else nil
		case ^ast.Ts_As_Expr:
			e = v.expression if v != nil else nil
		case ^ast.Ts_Satisfies_Expr:
			e = v.expression if v != nil else nil
		case ^ast.Call_Expr:
			return v
		case:
			return nil
		}
	}
	return nil
}

@(private = "package", require_results)
_is_promise_combinator_callee :: proc "contextless" (callee: ast.Expr) -> bool {
	sm, ok := ast.expr_without_parens(callee).(^ast.Static_Member_Expr)
	if !ok || sm == nil {
		return false
	}
	obj, is_id := ast.expr_without_parens(sm.object).(^ast.Ident_Ref)
	if !is_id || obj == nil || obj.name != "Promise" {
		return false
	}
	switch sm.property.name {
	case "all", "allSettled", "race", "any":
		return true
	}
	return false
}

@(private = "package", require_results)
_promise_chain_target_call :: proc "contextless" (callee: ast.Expr) -> ^ast.Call_Expr {
	sm, ok := ast.expr_without_parens(callee).(^ast.Static_Member_Expr)
	if !ok || sm == nil {
		return nil
	}
	switch sm.property.name {
	case "then", "catch", "finally":
		return _unwrap_direct_call_expr(sm.object)
	}
	return nil
}

@(private = "file", require_results)
_unwrap_parens_and_chain :: proc "contextless" (expr: ast.Expr) -> ast.Expr {
	e := expr
	for e != nil {
		#partial switch v in e {
		case ^ast.Paren_Expr:
			e = v.expression if v != nil else nil
		case ^ast.Chain_Expr:
			if v == nil {
				return nil
			}
			switch ce in v.expression {
			case ^ast.Call_Expr:
				e = ce
			case ^ast.Ts_Non_Null_Expr:
				e = ce
			case ^ast.Computed_Member_Expr:
				e = ce
			case ^ast.Static_Member_Expr:
				e = ce
			case ^ast.Private_Field_Expr:
				e = ce
			}
		case ^ast.Ts_Non_Null_Expr:
			e = v.expression if v != nil else nil
		case:
			return e
		}
	}
	return nil
}

@(private = "file", require_results)
_is_locally_shadowed_non_host_global :: #force_inline proc "contextless" (
	l: ^_Linter,
	ident: ^ast.Ident_Ref,
) -> bool {
	if l.sem == nil || ident == nil || syntax.reference_id_is_none(ident.reference_id) {
		return false
	}
	sym_id := semantic.scoping_reference_symbol(&l.sem.scoping, ident.reference_id)
	if syntax.symbol_id_is_none(sym_id) {
		return false
	}
	flags := semantic.scoping_symbol_flags(&l.sem.scoping, sym_id)
	return !(.Host_Global in flags)
}

@(private = "file", require_results)
_import_export_name_info :: proc "contextless" (
	n: ast.Module_Export_Name,
) -> (name: string, span: sp.Span, is_str_lit: bool) {
	switch v in n {
	case ^ast.Ident_Name:
		if v != nil {
			return v.name, v.span, false
		}
	case ^ast.Ident_Ref:
		if v != nil {
			return v.name, v.span, false
		}
	case ^ast.String_Literal:
		if v != nil {
			if s, ok := _string_lit_value(v); ok {
				return s, v.span, true
			}
		}
	}
	return "", sp.SPAN_NONE, false
}

@(private = "file", require_results)
_is_non_collection_renderer_name :: proc "contextless" (name: string) -> bool {
	n := len(name)
	if n < 3 || n > 9 {
		return false
	}
	// Case-insensitive match against known non-collection renderer identifiers.
	buf: [9]u8 = ---
	for i in 0 ..< n {
		buf[i] = _ascii_lower_byte(name[i])
	}
	lower := string(buf[:n])
	switch lower {
	case "renderer", "canvas", "app", "root", "chart", "editor", "engine", "server", "view", "component":
		return true
	}
	return false
}
