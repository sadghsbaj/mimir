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

// Parsed & semantically analyzed embedded Svelte 5 component.
Svelte_Analysis :: struct {
	script_range:   sp.Span,
	script_parse:   parser.Parse_Result,
	template_exprs: []ast.Expr,
	sem:            semantic.Semantic_Result,
	state_sym:      syntax.Symbol_Id,
	derived_sym:    syntax.Symbol_Id,
	template_scope: syntax.Scope_Id,
	has_errors:     bool,
}

// Parse a `.svelte` component in a single host `Source_File`, anchoring both `<script>` and
// template `{expr}` spans in exact `.svelte` host byte offsets, and run semantic analysis with
// Svelte 5 rune synthetic globals (`$state`, `$derived`) + template expression resolution.
@(require_results)
analyze_svelte_component :: proc(
	a: ^arena.Arena,
	host_sf: ^source.Source_File,
	bag: ^diag.Diag_Bag,
) -> Svelte_Analysis {
	alloc := arena.allocator(a)
	_ = source.line_index_ensure(host_sf, alloc)

	script_range, is_ts, has_script := _extract_script_section(host_sf.text)
	script_desc := _svelte_section_descriptor(is_ts, is_expr = false)
	expr_desc := _svelte_section_descriptor(is_ts, is_expr = true)

	// 1. Parse <script> section anchored directly in host_sf byte coordinates.
	script_res: parser.Parse_Result
	if has_script {
		script_res = parser.parse_section(a, host_sf, script_range, script_desc, bag)
	} else {
		script_res = parser.parse_section(a, host_sf, sp.SPAN_EMPTY, script_desc, bag)
	}

	// 2. Scan template markup outside <script> and parse `{expr}` interpolations via parse_expression_until.
	exprs := make([dynamic]ast.Expr, 0, 4, alloc)
	tpl_has_errors := false

	scan_start := script_range.end if has_script else u32(0)
	if has_script {
		// Advance past `</script>`.
		close_tag := "</script>"
		if idx := strings.index(host_sf.text[scan_start:], close_tag); idx >= 0 {
			scan_start += u32(idx + len(close_tag))
		}
	}

	cursor := int(scan_start)
	text_len := len(host_sf.text)
	for cursor < text_len {
		if host_sf.text[cursor] != '{' {
			cursor += 1
			continue
		}
		expr_start := u32(cursor + 1)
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
		// Resume right after the stopping `}` token.
		next_pos := int(expr_res.end_offset)
		if expr_res.stop_token == .Host_Stop && next_pos < text_len && host_sf.text[next_pos] == '}' {
			next_pos += 1
		}
		cursor = max(next_pos, cursor + 1)
	}

	// 3. Semantic analysis with Dialect_Hooks injecting `$state`/`$derived` and visiting template exprs.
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

	return Svelte_Analysis{
		script_range   = script_range,
		script_parse   = script_res,
		template_exprs = exprs[:],
		sem            = sem_res,
		state_sym      = hook_state.state_sym,
		derived_sym    = hook_state.derived_sym,
		template_scope = hook_state.template_scope,
		has_errors     = script_res.has_errors || tpl_has_errors || sem_res.has_errors,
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
_extract_script_section :: proc(src: string) -> (range: sp.Span, is_ts: bool, found: bool) {
	open_idx := strings.index(src, "<script")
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
	close_rel := strings.index(src[body_start:], "</script>")
	if close_rel < 0 {
		return sp.SPAN_NONE, is_ts, false
	}
	body_end := body_start + close_rel
	return sp.from_bounds(u32(body_start), u32(body_end)), is_ts, true
}
