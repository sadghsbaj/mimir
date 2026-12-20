#+vet explicit-allocators
package mimir_fmt

import "core:mem"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import fmt_astro "mimir_fmt:astro"
import fmt_css "mimir_fmt:css"
import fmt_html "mimir_fmt:html"
import ir "mimir_fmt:ir"
import fmt_js "mimir_fmt:js"
import fmt_json "mimir_fmt:json"
import fmt_md "mimir_fmt:md"
import fmt_svelte "mimir_fmt:svelte"
import fmt_toml "mimir_fmt:toml"
import fmt_xml "mimir_fmt:xml"
import fmt_yaml "mimir_fmt:yaml"
import config "../config"
import workspace "../workspace"

// Maximum recursion depth for embedded cross-language formatting (e.g. MD -> HTML -> JS).
MAX_EMBEDDED_DEPTH :: 4

@(private = "file")
_FORMATTABLE_KINDS :: bit_set[workspace.File_Kind; u32]{
	.JS,
	.MJS,
	.CJS,
	.JSX,
	.TS,
	.MTS,
	.CTS,
	.TSX,
	.D_TS,
	.Svelte,
	.Astro,
	.CSS,
	.HTML,
	.JSON,
	.JSONC,
	.YAML,
	.XML,
	.MD,
	.TOML,
}

@(private = "file")
_Embedded_Ctx :: struct {
	depth: int,
	alloc: mem.Allocator,
}

// Returns true iff `kind` is one of the 19 supported formatter dialects.
@(require_results)
is_formattable_kind :: proc "contextless" (kind: workspace.File_Kind) -> bool {
	return kind in _FORMATTABLE_KINDS
}

// Converts a validated `[fmt]` configuration section into normalized `ir.Format_Options`.
@(require_results)
options_from_config :: proc "contextless" (cfg: config.Fmt_Config) -> ir.Format_Options {
	raw := ir.Format_Options{
		line_width      = u16(clamp(cfg.line_width, 0, int(max(u16)))),
		indent_width    = u8(clamp(cfg.indent_width, 0, int(max(u8)))),
		indent_style    = _map_indent_style(cfg.indent_style),
		quotes          = _map_quote_style(cfg.quotes),
		semicolons      = _map_semicolon_style(cfg.semicolons),
		trailing_commas = _map_trailing_comma_style(cfg.trailing_commas),
		html_whitespace = _map_html_whitespace(cfg.html_whitespace),
	}
	return ir.normalize_format_options(raw)
}

// Evaluates `overrides` in declaration order against `/`-normalized `rel_path`,
// applying every set `has_*` field from matching `[overrides.fmt]` tables.
@(require_results)
apply_config_overrides :: proc "contextless" (
	base: ir.Format_Options,
	rel_path: string,
	overrides: []config.Override_Rule,
) -> ir.Format_Options {
	out := ir.normalize_format_options(base)
	if len(overrides) == 0 || len(rel_path) == 0 {
		return out
	}

	for rule in overrides {
		if !rule.has_fmt {
			continue
		}
		matched := false
		for pat in rule.files {
			if workspace.glob_match(pat, rel_path) {
				matched = true
				break
			}
		}
		if !matched {
			continue
		}

		ovr := rule.fmt
		if ovr.has_line_width {
			out.line_width = u16(clamp(ovr.line_width, 0, int(max(u16))))
		}
		if ovr.has_indent_width {
			out.indent_width = u8(clamp(ovr.indent_width, 0, int(max(u8))))
		}
		if ovr.has_indent_style {
			out.indent_style = _map_indent_style(ovr.indent_style)
		}
		if ovr.has_quotes {
			out.quotes = _map_quote_style(ovr.quotes)
		}
		if ovr.has_semicolons {
			out.semicolons = _map_semicolon_style(ovr.semicolons)
		}
		if ovr.has_trailing_commas {
			out.trailing_commas = _map_trailing_comma_style(ovr.trailing_commas)
		}
		if ovr.has_html_whitespace {
			out.html_whitespace = _map_html_whitespace(ovr.html_whitespace)
		}
	}

	return ir.normalize_format_options(out)
}

// Formats `src` according to `kind` and `opts`, wiring real depth-bounded embedded formatting
// for HTML, Svelte, Astro, and Markdown.
//
// Allocation contract:
// - If `out_arena != nil`, `res.output` is allocated in `out_arena`.
// - If `out_arena == nil`, `res.output` is allocated on `alloc` (caller owns it).
// - Returns `{ok = false}` and pushes `ir.DIAG_F_UNSUPPORTED_DIALECT` when `kind == .Unknown`.
@(require_results)
format_source :: proc(
	src: string,
	kind: workspace.File_Kind,
	opts: ir.Format_Options = ir.DEFAULT_FORMAT_OPTIONS,
	out_arena: ^arena.Arena = nil,
	diags: ^diag.Diag_Bag = nil,
	source_id: sp.Source_Id = sp.SOURCE_ID_NONE,
	alloc: mem.Allocator = context.allocator,
) -> ir.Format_Result {
	emb_ctx := _Embedded_Ctx{
		depth = 0,
		alloc = alloc,
	}
	hook := ir.Embedded_Hook{
		proc_     = _embedded_dispatch,
		user_data = &emb_ctx,
	}
	return _format_source_internal(src, kind, opts, hook, out_arena, diags, source_id, alloc)
}

// Classifies `path` via `workspace.classify_path` and dispatches to `format_source`.
@(require_results)
format_path :: proc(
	src: string,
	path: string,
	opts: ir.Format_Options = ir.DEFAULT_FORMAT_OPTIONS,
	out_arena: ^arena.Arena = nil,
	diags: ^diag.Diag_Bag = nil,
	source_id: sp.Source_Id = sp.SOURCE_ID_NONE,
	alloc: mem.Allocator = context.allocator,
) -> ir.Format_Result {
	kind := workspace.classify_path(path)
	return format_source(src, kind, opts, out_arena, diags, source_id, alloc)
}

// =============================================================================
// Internal Dispatch & Embedded Hook
// =============================================================================

@(private = "file", require_results)
_format_source_internal :: proc(
	src: string,
	kind: workspace.File_Kind,
	opts: ir.Format_Options,
	hook: ir.Embedded_Hook,
	out_arena: ^arena.Arena,
	diags: ^diag.Diag_Bag,
	source_id: sp.Source_Id,
	alloc: mem.Allocator,
) -> ir.Format_Result {
	norm_opts := ir.normalize_format_options(opts)

	switch kind {
	case .JS, .MJS, .CJS, .JSX, .TS, .MTS, .CTS, .TSX, .D_TS:
		desc := _js_descriptor_for_kind(kind)
		return fmt_js.format_js(src, desc, norm_opts, out_arena, diags, source_id, alloc)

	case .CSS:
		return fmt_css.format_css(src, norm_opts, out_arena, diags, source_id, alloc)

	case .HTML:
		return fmt_html.format_html(src, norm_opts, hook, out_arena, diags, source_id, alloc)

	case .Svelte:
		return fmt_svelte.format_svelte(src, norm_opts, hook, out_arena, diags, source_id, alloc)

	case .Astro:
		return fmt_astro.format_astro(src, norm_opts, hook, out_arena, diags, source_id, alloc)

	case .JSON:
		return fmt_json.format_json(src, norm_opts, is_jsonc = false, out_arena = out_arena, diags = diags, source_id = source_id, alloc = alloc)

	case .JSONC:
		return fmt_json.format_json(src, norm_opts, is_jsonc = true, out_arena = out_arena, diags = diags, source_id = source_id, alloc = alloc)

	case .TOML:
		return fmt_toml.format_toml(src, norm_opts, out_arena, diags, source_id, alloc)

	case .YAML:
		return fmt_yaml.format_yaml(src, norm_opts, out_arena, diags, source_id, alloc)

	case .XML:
		return fmt_xml.format_xml(src, norm_opts, out_arena, diags, source_id, alloc)

	case .MD:
		return fmt_md.format_md(src, norm_opts, hook, out_arena, diags, source_id, alloc)

	case .Unknown:
		_emit_unsupported_dialect(diags, source_id)
		return ir.Format_Result{ok = false}
	}

	_emit_unsupported_dialect(diags, source_id)
	return ir.Format_Result{ok = false}
}

@(private = "file")
_embedded_dispatch :: proc(
	user_data: rawptr,
	lang: ir.Embedded_Lang,
	src: string,
	opts: ir.Format_Options,
	a: ^arena.Arena,
) -> (
	formatted: string,
	ok: bool,
) {
	if user_data == nil || a == nil {
		return "", false
	}
	parent_ctx := (^_Embedded_Ctx)(user_data)
	if parent_ctx.depth >= MAX_EMBEDDED_DEPTH {
		return "", false
	}

	child_ctx := _Embedded_Ctx{
		depth = parent_ctx.depth + 1,
		alloc = parent_ctx.alloc,
	}
	child_hook := ir.Embedded_Hook{
		proc_     = _embedded_dispatch,
		user_data = &child_ctx,
	}

	kind := _file_kind_for_embedded_lang(lang)
	res := _format_source_internal(
		src,
		kind,
		opts,
		child_hook,
		out_arena = a,
		diags     = nil,
		source_id = sp.SOURCE_ID_NONE,
		alloc     = parent_ctx.alloc,
	)
	if !res.ok {
		return "", false
	}
	return res.output, true
}

@(private = "file", require_results)
_file_kind_for_embedded_lang :: proc "contextless" (lang: ir.Embedded_Lang) -> workspace.File_Kind {
	switch lang {
	case .JS:
		return .JS
	case .TS:
		return .TS
	case .JSX:
		return .JSX
	case .TSX:
		return .TSX
	case .CSS:
		return .CSS
	case .HTML:
		return .HTML
	case .JSON:
		return .JSON
	case .JSONC:
		return .JSONC
	case .TOML:
		return .TOML
	case .YAML:
		return .YAML
	case .XML:
		return .XML
	case .MD:
		return .MD
	case .Svelte:
		return .Svelte
	case .Astro:
		return .Astro
	}
	return .Unknown
}

@(private = "file", require_results)
_js_descriptor_for_kind :: proc "contextless" (kind: workspace.File_Kind) -> source.Source_Descriptor {
	#partial switch kind {
	case .JS:
		return source.Source_Descriptor{
			language    = .JavaScript,
			module_kind = .Module,
			host        = .None,
			extension   = .JS,
			features    = {},
		}
	case .MJS:
		return source.Source_Descriptor{
			language    = .JavaScript,
			module_kind = .Module,
			host        = .None,
			extension   = .MJS,
			features    = {},
		}
	case .CJS:
		return source.Source_Descriptor{
			language    = .JavaScript,
			module_kind = .Script,
			host        = .None,
			extension   = .CJS,
			features    = {},
		}
	case .JSX:
		return source.Source_Descriptor{
			language    = .JavaScript,
			module_kind = .Module,
			host        = .JSX,
			extension   = .JSX,
			features    = {.JSX},
		}
	case .TS:
		return source.Source_Descriptor{
			language    = .TypeScript,
			module_kind = .Module,
			host        = .None,
			extension   = .TS,
			features    = {.TypeScript},
		}
	case .MTS:
		return source.Source_Descriptor{
			language    = .TypeScript,
			module_kind = .Module,
			host        = .None,
			extension   = .MTS,
			features    = {.TypeScript},
		}
	case .CTS:
		return source.Source_Descriptor{
			language    = .TypeScript,
			module_kind = .Script,
			host        = .None,
			extension   = .CTS,
			features    = {.TypeScript},
		}
	case .TSX:
		return source.Source_Descriptor{
			language    = .TypeScript,
			module_kind = .Module,
			host        = .JSX,
			extension   = .TSX,
			features    = {.TypeScript, .JSX},
		}
	case .D_TS:
		return source.Source_Descriptor{
			language    = .TypeScript_Definition,
			module_kind = .Module,
			host        = .None,
			extension   = .TS,
			features    = {.TypeScript, .TypeScript_Definition},
		}
	}
	return source.descriptor_js(.Module)
}

@(private = "file")
_emit_unsupported_dialect :: proc(diags: ^diag.Diag_Bag, source_id: sp.Source_Id) {
	if diags == nil {
		return
	}
	diag.bag_push(diags, diag.Diagnostic{
		span      = sp.SPAN_EMPTY,
		source_id = source_id,
		code      = ir.DIAG_F_UNSUPPORTED_DIALECT,
		severity  = .Error,
		tag       = "fmt.unsupported_dialect",
		hint      = "unsupported file dialect for formatter",
	})
}

@(private = "file", require_results)
_map_indent_style :: #force_inline proc "contextless" (s: config.Fmt_Indent_Style) -> ir.Indent_Style {
	switch s {
	case .Space:
		return .Space
	case .Tab:
		return .Tab
	}
	return .Space
}

@(private = "file", require_results)
_map_quote_style :: #force_inline proc "contextless" (q: config.Fmt_Quote_Style) -> ir.Quote_Style {
	switch q {
	case .Double:
		return .Double
	case .Single:
		return .Single
	}
	return .Double
}

@(private = "file", require_results)
_map_semicolon_style :: #force_inline proc "contextless" (s: config.Fmt_Semicolon_Style) -> ir.Semicolon_Style {
	switch s {
	case .Always:
		return .Always
	case .As_Needed:
		return .As_Needed
	}
	return .Always
}

@(private = "file", require_results)
_map_trailing_comma_style :: #force_inline proc "contextless" (tc: config.Fmt_Trailing_Comma_Style) -> ir.Trailing_Comma_Style {
	switch tc {
	case .All:
		return .All
	case .None:
		return .None
	}
	return .All
}

@(private = "file", require_results)
_map_html_whitespace :: #force_inline proc "contextless" (m: config.Fmt_Html_Whitespace) -> ir.Html_Whitespace_Mode {
	switch m {
	case .Css:
		return .Css
	case .Strict:
		return .Strict
	case .Ignore:
		return .Ignore
	}
	return .Css
}
