#+vet explicit-allocators
package examples

import "core:io"
import "core:strings"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import "mimir:lexer"
import "mimir:parser"
import "mimir:semantic"
import "mimir:source"
import sp "mimir:span"
import "mimir:syntax"
import css_parser "mimir_css:parser"
import css_semantic "mimir_css:semantic"
import css_syntax "mimir_css:syntax"

// Optional configuration for `analyze_svelte_component`; zero value {} preserves default behavior.
Svelte_Analyze_Options :: struct {
	css_semantic_opts: css_semantic.Css_Semantic_Options,
}

// Parsed & semantically analyzed `<style>` block inside a `.svelte` component.
Svelte_Style_Block :: struct {
	range: sp.Span,
	parse: css_parser.Parse_Result,
	sem:   css_semantic.Semantic_Result,
}

// Parsed inline `style="..."` attribute inside a `.svelte` template.
Svelte_Inline_Style :: struct {
	range: sp.Span,
	parse: css_parser.Parse_Result,
}

// Parsed & semantically analyzed embedded Svelte 5 component (JS/TS + `<style>` + inline `style=""`).
Svelte_Analysis :: struct {
	script_range:   sp.Span,
	script_parse:   parser.Parse_Result,
	template_exprs: []ast.Expr,
	sem:            semantic.Semantic_Result,
	state_sym:      syntax.Symbol_Id,
	derived_sym:    syntax.Symbol_Id,
	template_scope: syntax.Scope_Id,
	style_blocks:   []Svelte_Style_Block,
	inline_styles:  []Svelte_Inline_Style,
	has_errors:     bool,
}

// Parse a `.svelte` component in a single host `Source_File`, anchoring `<script>`, template `{expr}`,
// `<style>` blocks (`.Embedded_Style` + `.Svelte_Compat`), and inline `style="..."` attributes
// (`.Inline_Declarations` + `.Html_Quote_Entities`) in exact `.svelte` host byte offsets, and run
// JS/TS semantic analysis (Svelte 5 runes `$state`/`$derived`) + CSS semantic analysis.
@(require_results)
analyze_svelte_component :: proc(
	a: ^arena.Arena,
	host_sf: ^source.Source_File,
	bag: ^diag.Diag_Bag,
	opts: Svelte_Analyze_Options = {},
) -> Svelte_Analysis {
	alloc := arena.allocator(a)
	_ = source.line_index_ensure(host_sf, alloc)
	host_base := host_sf.desc.base_offset

	script_range, is_ts, has_script := _extract_script_section(host_sf.text, host_base)
	script_desc := _svelte_section_descriptor(is_ts, is_expr = false)
	expr_desc := _svelte_section_descriptor(is_ts, is_expr = true)

	// 1. Parse `<script>` section anchored directly in `host_sf` byte coordinates.
	script_res: parser.Parse_Result
	if has_script {
		script_res = parser.parse_section(a, host_sf, script_range, script_desc, bag)
	} else {
		script_res = parser.parse_section(a, host_sf, sp.SPAN_EMPTY, script_desc, bag)
	}

	// 2. Scan the SFC once to parse template `{expr}` interpolations, `<style>` blocks, and inline `style="..."` attrs.
	exprs := make([dynamic]ast.Expr, 0, 4, alloc)
	style_blocks := make([dynamic]Svelte_Style_Block, 0, 2, alloc)
	inline_styles := make([dynamic]Svelte_Inline_Style, 0, 4, alloc)
	tpl_has_errors := false
	css_has_errors := false

	embedded_css_opts := css_parser.Css_Parse_Options{
		source_opts = css_syntax.Css_Source_Options{
			embedding = .Embedded_Style,
			dialects  = {.Svelte_Compat},
		},
		host_stop_tag = "</style>",
	}
	inline_css_opts := css_parser.Css_Parse_Options{
		source_opts = css_syntax.Css_Source_Options{
			embedding = .Inline_Declarations,
			dialects  = {.Html_Quote_Entities},
		},
	}

	src := host_sf.text
	text_len := len(src)
	cursor := 0
	for cursor < text_len {
		// Skip HTML comments `<!-- ... -->`.
		if _starts_with_at(src, cursor, "<!--") {
			if end_rel := strings.index(src[cursor + 4:], "-->"); end_rel >= 0 {
				cursor = cursor + 4 + end_rel + 3
				continue
			}
			break
		}

		// Skip `<script ...>...</script>` (already parsed in step 1).
		if _match_open_tag_name(src, cursor, "script") {
			if body_start, body_end, after_close, ok := _extract_element_at(src, cursor, "</script>"); ok {
				_ = body_start
				_ = body_end
				cursor = after_close
				continue
			}
		}

		// Parse `<style ...>...</style>` via `mimir_css:parser.parse_section` + `mimir_css:semantic.analyze`.
		if _match_open_tag_name(src, cursor, "style") {
			if body_start, body_end, after_close, ok := _extract_element_at(src, cursor, "</style>"); ok {
				style_range := sp.from_bounds(host_base + u32(body_start), host_base + u32(body_end))
				css_parse := css_parser.parse_section(a, host_sf, style_range, bag, embedded_css_opts)
				css_sem: css_semantic.Semantic_Result
				if css_parse.sheet != nil && !css_parse.has_fatal_error {
					css_sem = css_semantic.analyze(a, css_parse.sheet, host_sf, bag, opts.css_semantic_opts)
				}
				if css_parse.has_errors || css_parse.has_fatal_error || css_sem.has_errors {
					css_has_errors = true
				}
				_, _ = append(&style_blocks, Svelte_Style_Block{
					range = style_range,
					parse = css_parse,
					sem   = css_sem,
				})
				cursor = after_close
				continue
			}
		}

		// Scan HTML start tag attributes for inline `style="..."` and dynamic `{expr}` attribute values.
		if src[cursor] == '<' && cursor + 1 < text_len && _is_tag_name_start(src[cursor + 1]) {
			cursor = _scan_start_tag(
				a,
				host_sf,
				host_base,
				cursor,
				expr_desc,
				inline_css_opts,
				bag,
				&exprs,
				&inline_styles,
				&tpl_has_errors,
				&css_has_errors,
			)
			continue
		}

		// Parse template text `{expr}` interpolation via `mimir:parser.parse_expression_until`.
		if src[cursor] == '{' {
			expr_start := host_base + u32(cursor + 1)
			expr_res := parser.parse_expression_until(
				a,
				host_sf,
				expr_start,
				lexer.Host_Stop_Set{.R_Curly},
				expr_desc,
				bag,
			)
			if expr_res.has_errors || expr_res.has_fatal_error {
				tpl_has_errors = true
			}
			if expr_res.expr != nil {
				_, _ = append(&exprs, expr_res.expr)
			}
			next_pos := int(expr_res.end_offset - host_base) if expr_res.end_offset >= host_base else cursor + 1
			if expr_res.stop_token == .Host_Stop && next_pos < text_len && src[next_pos] == '}' {
				next_pos += 1
			}
			cursor = max(next_pos, cursor + 1)
			continue
		}

		cursor += 1
	}

	// 3. JS/TS semantic analysis with Dialect_Hooks injecting `$state`/`$derived` and visiting template exprs.
	hook_state := _Svelte_Hook_State{
		template_exprs = exprs[:],
	}
	hooks := semantic.Dialect_Hooks{
		user_data     = &hook_state,
		on_enter_root = _svelte_on_enter_root,
		on_exit_root  = _svelte_on_exit_root,
	}

	sem_res := semantic.analyze(
		a,
		script_res.program,
		bag,
		semantic.Semantic_Options{
			dialect_hooks = &hooks,
		},
	)

	if bag != nil && len(bag.items) > 1 {
		diag.bag_sort(bag)
	}

	return Svelte_Analysis{
		script_range   = script_range,
		script_parse   = script_res,
		template_exprs = exprs[:],
		sem            = sem_res,
		state_sym      = hook_state.state_sym,
		derived_sym    = hook_state.derived_sym,
		template_scope = hook_state.template_scope,
		style_blocks   = style_blocks[:],
		inline_styles  = inline_styles[:],
		has_errors     = script_res.has_errors || tpl_has_errors || sem_res.has_errors || css_has_errors,
	}
}

// Format diagnostics against the host `.svelte` Source_File so all line:col coordinates match the SFC file.
@(require_results)
format_svelte_diagnostics :: proc(
	a: ^arena.Arena,
	bag: ^diag.Diag_Bag,
	host_sf: ^source.Source_File,
) -> (
	string,
	io.Error,
) {
	alloc := arena.allocator(a)
	_ = source.line_index_ensure(host_sf, alloc)
	sb: strings.Builder
	strings.builder_init(&sb, alloc)
	if err := diag.format_bag_compact(strings.to_writer(&sb), bag, host_sf); err != .None {
		return "", err
	}
	return strings.to_string(sb), .None
}

// --- Internal Svelte Host Helpers ---

@(private = "file")
_Svelte_Hook_State :: struct {
	template_exprs: []ast.Expr,
	state_sym:      syntax.Symbol_Id,
	derived_sym:    syntax.Symbol_Id,
	template_scope: syntax.Scope_Id,
}

@(private = "file")
_svelte_on_enter_root :: proc(ctx: ^semantic.Dialect_Ctx, prog: ^ast.Program) {
	_ = prog
	st := (^_Svelte_Hook_State)(ctx.user_data)
	rune_flags := syntax.Symbol_Flags{.Function, .Host_Global, .Reactive_Binding}
	st.state_sym = semantic.dialect_declare_synthetic_symbol(ctx, "$state", sp.SPAN_EMPTY, rune_flags)
	st.derived_sym = semantic.dialect_declare_synthetic_symbol(ctx, "$derived", sp.SPAN_EMPTY, rune_flags)
}

@(private = "file")
_svelte_on_exit_root :: proc(ctx: ^semantic.Dialect_Ctx, prog: ^ast.Program) {
	st := (^_Svelte_Hook_State)(ctx.user_data)
	st.template_scope = semantic.dialect_push_scope(ctx, prog.id, {.Template_Scope})
	for expr in st.template_exprs {
		semantic.dialect_visit_extra_expr(ctx, expr)
	}
	semantic.dialect_pop_scope(ctx)
}

@(private = "file")
_svelte_section_descriptor :: proc "contextless" (is_ts: bool, is_expr: bool) -> source.Source_Descriptor {
	features := source.Syntax_Features{.Svelte_Runes}
	if is_expr {
		features += {.Embedded_Expression}
	} else {
		features += {.Embedded_Script}
	}
	if is_ts {
		features += {.TypeScript}
	}
	return source.Source_Descriptor{
		language    = .TypeScript if is_ts else .JavaScript,
		module_kind = .Module,
		host        = .Svelte,
		extension   = .Svelte,
		features    = features,
	}
}

@(private = "file")
_scan_start_tag :: proc(
	a: ^arena.Arena,
	host_sf: ^source.Source_File,
	host_base: u32,
	tag_start: int,
	expr_desc: source.Source_Descriptor,
	inline_css_opts: css_parser.Css_Parse_Options,
	bag: ^diag.Diag_Bag,
	exprs: ^[dynamic]ast.Expr,
	inline_styles: ^[dynamic]Svelte_Inline_Style,
	tpl_has_errors: ^bool,
	css_has_errors: ^bool,
) -> int {
	src := host_sf.text
	n := len(src)
	pos := tag_start + 1

	// Skip tag name.
	for pos < n && !_is_html_ws(src[pos]) && src[pos] != '>' && src[pos] != '/' {
		pos += 1
	}

	for pos < n {
		for pos < n && _is_html_ws(src[pos]) {
			pos += 1
		}
		if pos >= n {
			return n
		}
		if src[pos] == '>' {
			return pos + 1
		}
		if src[pos] == '/' {
			pos += 1
			if pos < n && src[pos] == '>' {
				return pos + 1
			}
			continue
		}

		// Bare shorthand `{prop}` inside a Svelte start tag.
		if src[pos] == '{' {
			expr_res := parser.parse_expression_until(
				a,
				host_sf,
				host_base + u32(pos + 1),
				lexer.Host_Stop_Set{.R_Curly},
				expr_desc,
				bag,
			)
			if expr_res.has_errors || expr_res.has_fatal_error {
				tpl_has_errors^ = true
			}
			if expr_res.expr != nil {
				_, _ = append(exprs, expr_res.expr)
			}
			next_pos := int(expr_res.end_offset - host_base) if expr_res.end_offset >= host_base else pos + 1
			if expr_res.stop_token == .Host_Stop && next_pos < n && src[next_pos] == '}' {
				next_pos += 1
			}
			pos = max(next_pos, pos + 1)
			continue
		}

		// Attribute name.
		attr_start := pos
		for pos < n && !_is_html_ws(src[pos]) && src[pos] != '=' && src[pos] != '>' && src[pos] != '/' {
			pos += 1
		}
		attr_name := src[attr_start:pos]
		for pos < n && _is_html_ws(src[pos]) {
			pos += 1
		}
		if pos >= n || src[pos] != '=' {
			continue
		}
		pos += 1 // consume '='
		for pos < n && _is_html_ws(src[pos]) {
			pos += 1
		}
		if pos >= n {
			return n
		}

		// Dynamic attribute `attr={expr}`.
		if src[pos] == '{' {
			expr_res := parser.parse_expression_until(
				a,
				host_sf,
				host_base + u32(pos + 1),
				lexer.Host_Stop_Set{.R_Curly},
				expr_desc,
				bag,
			)
			if expr_res.has_errors || expr_res.has_fatal_error {
				tpl_has_errors^ = true
			}
			if expr_res.expr != nil {
				_, _ = append(exprs, expr_res.expr)
			}
			next_pos := int(expr_res.end_offset - host_base) if expr_res.end_offset >= host_base else pos + 1
			if expr_res.stop_token == .Host_Stop && next_pos < n && src[next_pos] == '}' {
				next_pos += 1
			}
			pos = max(next_pos, pos + 1)
			continue
		}

		// Quoted attribute value `"..."` or `'...'`.
		if src[pos] == '"' || src[pos] == '\'' {
			quote := src[pos]
			val_start := pos + 1
			pos = val_start
			for pos < n && src[pos] != quote {
				pos += 1
			}
			val_end := pos
			if pos < n {
				pos += 1 // consume closing quote
			}

			if css_syntax.ascii_ieq(attr_name, "style") {
				attr_range := sp.from_bounds(host_base + u32(val_start), host_base + u32(val_end))
				inline_parse := css_parser.parse_section(a, host_sf, attr_range, bag, inline_css_opts)
				if inline_parse.has_errors || inline_parse.has_fatal_error {
					css_has_errors^ = true
				}
				_, _ = append(inline_styles, Svelte_Inline_Style{
					range = attr_range,
					parse = inline_parse,
				})
			}
			continue
		}

		// Unquoted attribute value.
		for pos < n && !_is_html_ws(src[pos]) && src[pos] != '>' {
			pos += 1
		}
	}

	return pos
}

@(private = "file")
_extract_script_section :: proc(src: string, host_base: u32) -> (range: sp.Span, is_ts: bool, found: bool) {
	open_idx := _find_open_tag(src, "script")
	if open_idx < 0 {
		return sp.SPAN_NONE, false, false
	}
	tag_end_rel := strings.index_byte(src[open_idx:], '>')
	if tag_end_rel < 0 {
		return sp.SPAN_NONE, false, false
	}
	open_tag := src[open_idx:open_idx + tag_end_rel + 1]
	is_ts = strings.contains(open_tag, `lang="ts"`) || strings.contains(open_tag, "lang='ts'")

	body_start := open_idx + tag_end_rel + 1
	close_rel := _index_ascii_ci(src[body_start:], "</script>")
	if close_rel < 0 {
		return sp.SPAN_NONE, is_ts, false
	}
	body_end := body_start + close_rel
	return sp.from_bounds(host_base + u32(body_start), host_base + u32(body_end)), is_ts, true
}

@(private = "file", require_results)
_extract_element_at :: proc(
	src: string,
	open_idx: int,
	close_tag: string,
) -> (
	body_start: int,
	body_end: int,
	after_close: int,
	ok: bool,
) {
	tag_end_rel := strings.index_byte(src[open_idx:], '>')
	if tag_end_rel < 0 {
		return 0, 0, 0, false
	}
	body_start = open_idx + tag_end_rel + 1
	close_rel := _index_ascii_ci(src[body_start:], close_tag)
	if close_rel < 0 {
		return 0, 0, 0, false
	}
	body_end = body_start + close_rel
	after_close = body_end + len(close_tag)
	return body_start, body_end, after_close, true
}

@(private = "file", require_results)
_find_open_tag :: proc "contextless" (src: string, tag: string) -> int {
	for i := 0; i < len(src); i += 1 {
		if _match_open_tag_name(src, i, tag) {
			return i
		}
	}
	return -1
}

@(private = "file", require_results)
_match_open_tag_name :: proc "contextless" (src: string, pos: int, tag: string) -> bool {
	if pos + 1 + len(tag) >= len(src) || src[pos] != '<' {
		return false
	}
	if !css_syntax.ascii_ieq(src[pos + 1:pos + 1 + len(tag)], tag) {
		return false
	}
	after := src[pos + 1 + len(tag)]
	return after == '>' || after == '/' || _is_html_ws(after)
}

@(private = "file", require_results)
_index_ascii_ci :: proc "contextless" (haystack: string, needle: string) -> int {
	if len(needle) == 0 || len(needle) > len(haystack) {
		return -1
	}
	limit := len(haystack) - len(needle)
	for i := 0; i <= limit; i += 1 {
		if css_syntax.ascii_ieq(haystack[i:i + len(needle)], needle) {
			return i
		}
	}
	return -1
}

@(private = "file", require_results)
_starts_with_at :: #force_inline proc "contextless" (src: string, pos: int, prefix: string) -> bool {
	return pos + len(prefix) <= len(src) && src[pos:pos + len(prefix)] == prefix
}

@(private = "file", require_results)
_is_html_ws :: #force_inline proc "contextless" (b: u8) -> bool {
	return b == ' ' || b == '\t' || b == '\r' || b == '\n'
}

@(private = "file", require_results)
_is_tag_name_start :: #force_inline proc "contextless" (b: u8) -> bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z')
}
