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
import fmt_order "mimir_fmt:order"
import fmt_svelte "mimir_fmt:svelte"
import fmt_toml "mimir_fmt:toml"
import fmt_xml "mimir_fmt:xml"
import fmt_yaml "mimir_fmt:yaml"
import config "../config"
import json "../json"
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
	root:         ^_Embedded_Ctx,
	out_arena:    ^arena.Arena,
	css_order:    ^fmt_order.Css_Order_Config,
	import_order: ^fmt_js.Import_Order_Config,
	depth:        int,
	alloc:        mem.Allocator,
	scratch:      arena.Arena,
	has_scratch:  bool,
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

// Evaluates `overrides` in declaration order against `/`-normalized `rel_path`,
// returning the effective `css_order` and `import_order` config paths (empty string disables sorting).
@(require_results)
resolve_order_paths :: proc "contextless" (
	base: config.Fmt_Config,
	rel_path: string,
	overrides: []config.Override_Rule,
) -> (
	css_order_path: string,
	import_order_path: string,
) {
	css_order_path = base.css_order
	import_order_path = base.import_order
	if len(overrides) == 0 || len(rel_path) == 0 {
		return css_order_path, import_order_path
	}

	for rule in overrides {
		if !rule.has_fmt {
			continue
		}
		if !rule.fmt.has_css_order && !rule.fmt.has_import_order {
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
		if rule.fmt.has_css_order {
			css_order_path = rule.fmt.css_order
		}
		if rule.fmt.has_import_order {
			import_order_path = rule.fmt.import_order
		}
	}

	return css_order_path, import_order_path
}

// Formats `src` according to `kind` and `opts`, wiring real depth-bounded embedded formatting
// for HTML, Svelte, Astro, and Markdown.
//
// Allocation contract:
// - If `out_arena != nil`, `res.output` is allocated in `out_arena`.
// - If `out_arena == nil`, `res.output` is allocated on `alloc` (caller owns it).
// - If `scratch_arena != nil` and distinct from `out_arena` / `diags`, intermediate AST and Doc-IR
//   allocations reuse `scratch_arena` inside a `temp_begin`/`temp_end` rollback scope.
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
	scratch_arena: ^arena.Arena = nil,
	css_order: ^fmt_order.Css_Order_Config = nil,
	import_order: ^fmt_js.Import_Order_Config = nil,
) -> ir.Format_Result {
	emb_ctx := _Embedded_Ctx{
		css_order    = css_order,
		import_order = import_order,
		depth        = 0,
		alloc        = alloc,
	}
	emb_ctx.root = &emb_ctx
	defer if emb_ctx.has_scratch {
		arena.destroy(&emb_ctx.scratch)
	}
	hook := ir.Embedded_Hook{
		proc_     = _embedded_dispatch,
		user_data = &emb_ctx,
	}
	return _format_source_internal(src, kind, opts, hook, out_arena, diags, source_id, alloc, scratch_arena, css_order, import_order)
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
	scratch_arena: ^arena.Arena = nil,
	css_order: ^fmt_order.Css_Order_Config = nil,
	import_order: ^fmt_js.Import_Order_Config = nil,
) -> ir.Format_Result {
	kind := workspace.classify_path(path)
	return format_source(src, kind, opts, out_arena, diags, source_id, alloc, scratch_arena, css_order, import_order)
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
	scratch_arena: ^arena.Arena,
	css_order: ^fmt_order.Css_Order_Config,
	import_order: ^fmt_js.Import_Order_Config,
) -> ir.Format_Result {
	norm_opts := ir.normalize_format_options(opts)

	switch kind {
	case .JS, .MJS, .CJS, .JSX, .TS, .MTS, .CTS, .TSX, .D_TS:
		desc := _js_descriptor_for_kind(kind)
		return fmt_js.format_js(src, desc, norm_opts, out_arena, diags, source_id, alloc, scratch_arena, import_order)

	case .CSS:
		return fmt_css.format_css(src, norm_opts, out_arena, diags, source_id, alloc, scratch_arena, css_order)

	case .HTML:
		return fmt_html.format_html(src, norm_opts, hook, out_arena, diags, source_id, alloc, scratch_arena, css_order, import_order)

	case .Svelte:
		return fmt_svelte.format_svelte(src, norm_opts, hook, out_arena, diags, source_id, alloc, scratch_arena, css_order, import_order)

	case .Astro:
		return fmt_astro.format_astro(src, norm_opts, hook, out_arena, diags, source_id, alloc, scratch_arena, css_order, import_order)

	case .JSON:
		return fmt_json.format_json(
			src,
			norm_opts,
			is_jsonc      = false,
			out_arena     = out_arena,
			diags         = diags,
			source_id     = source_id,
			alloc         = alloc,
			scratch_arena = scratch_arena,
		)

	case .JSONC:
		return fmt_json.format_json(
			src,
			norm_opts,
			is_jsonc      = true,
			out_arena     = out_arena,
			diags         = diags,
			source_id     = source_id,
			alloc         = alloc,
			scratch_arena = scratch_arena,
		)

	case .TOML:
		return fmt_toml.format_toml(src, norm_opts, out_arena, diags, source_id, alloc, scratch_arena)

	case .YAML:
		return fmt_yaml.format_yaml(src, norm_opts, out_arena, diags, source_id, alloc, scratch_arena)

	case .XML:
		return fmt_xml.format_xml(src, norm_opts, out_arena, diags, source_id, alloc, scratch_arena)

	case .MD:
		return fmt_md.format_md(
			src,
			norm_opts,
			hook,
			out_arena,
			diags,
			source_id,
			alloc,
			batch_embedded = (hook.proc_ == _embedded_dispatch),
			scratch_arena  = scratch_arena,
		)

	case .Unknown:
		_emit_unsupported_dialect(diags, source_id)
		return ir.Format_Result{ok = false}
	}

	_emit_unsupported_dialect(diags, source_id)
	return ir.Format_Result{ok = false}
}

// Selects a reusable scratch arena guaranteed distinct from `out_a` for embedded formatting.
// At depth 1, uses `root_ctx.scratch`; at depth >= 2 when `out_a == &root_ctx.scratch`,
// ping-pongs safely onto `parent_ctx.out_arena` (the grandparent's paused scratch arena).
@(private = "file", require_results)
_pick_embedded_scratch :: proc(
	root_ctx: ^_Embedded_Ctx,
	parent_ctx: ^_Embedded_Ctx,
	out_a: ^arena.Arena,
) -> ^arena.Arena {
	if root_ctx == nil {
		return nil
	}
	if &root_ctx.scratch != out_a {
		if !root_ctx.has_scratch {
			if init_err := arena.init(&root_ctx.scratch, arena.Arena_Options{
				mode         = .Growing_VM,
				reserve_size = 4 * mem.Megabyte,
				commit_size  = 64 * mem.Kilobyte,
			}); init_err != nil {
				return nil
			}
			root_ctx.has_scratch = true
		}
		return &root_ctx.scratch
	}
	if parent_ctx != nil && parent_ctx.depth >= 1 && parent_ctx.out_arena != nil && parent_ctx.out_arena != out_a {
		return parent_ctx.out_arena
	}
	return nil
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

	root_ctx := parent_ctx.root if parent_ctx.root != nil else parent_ctx
	child_scratch := _pick_embedded_scratch(root_ctx, parent_ctx, a)

	// Fast arena-reusing path for embedded strict JSON (eliminates per-block VM syscalls).
	if lang == .JSON && len(src) <= 64 * 1024 && child_scratch != nil {
		if out, handled, json_ok := _try_format_embedded_json(child_scratch, src, opts, a); handled {
			return out, json_ok
		}
	}

	child_ctx := _Embedded_Ctx{
		root         = root_ctx,
		out_arena    = a,
		css_order    = parent_ctx.css_order,
		import_order = parent_ctx.import_order,
		depth        = parent_ctx.depth + 1,
		alloc        = parent_ctx.alloc,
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
		out_arena     = a,
		diags         = nil,
		source_id     = sp.SOURCE_ID_NONE,
		alloc         = parent_ctx.alloc,
		scratch_arena = child_scratch,
		css_order     = parent_ctx.css_order,
		import_order  = parent_ctx.import_order,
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

// =============================================================================
// Reusable-Arena Fast Path for Embedded Strict JSON
// =============================================================================

@(private = "file", require_results)
_try_format_embedded_json :: proc(
	emb_scratch: ^arena.Arena,
	src: string,
	opts: ir.Format_Options,
	out_arena: ^arena.Arena,
) -> (
	output: string,
	handled: bool,
	ok: bool,
) {
	if emb_scratch == nil || out_arena == nil || emb_scratch == out_arena {
		return "", false, false
	}
	tmp := arena.temp_begin(emb_scratch)
	defer arena.temp_end(tmp)

	sf, sf_err := source.from_string(sp.SOURCE_ID_NONE, "<json>", src, {})
	if sf_err != nil {
		return "", true, false
	}

	parse_opts := json.Parse_Options{
		allow_comments        = false,
		allow_trailing_commas = false,
		retain_comments       = false,
		max_depth             = json.MAX_ALLOWED_DEPTH,
	}
	parse_res := json.parse(emb_scratch, &sf, nil, parse_opts)
	if parse_res.oom_hit {
		return "", false, false
	}
	if parse_res.has_errors || parse_res.doc == nil || !parse_res.doc.has_root {
		return "", true, false
	}

	norm_opts := ir.normalize_format_options(opts)

	// Direct flat single-line fast path: avoids 9+ KiB Doc_Builder + ir.doc_print stack setup
	// when the entire JSON value has no blank lines and fits within `norm_opts.line_width`.
	if flat_bytes, flat_ok := _measure_flat_strict_json(src, &parse_res.doc.root, int(norm_opts.line_width)); flat_ok {
		buf, b_err := arena.alloc_slice(out_arena, u8, flat_bytes + 1)
		if b_err == nil {
			pos := 0
			_write_flat_strict_json(buf, &pos, src, &parse_res.doc.root)
			buf[pos] = '\n'
			pos += 1
			return string(buf[:pos]), true, true
		}
		return "", false, false
	}

	b: ir.Doc_Builder
	est_cap := max(ir.DOC_DEFAULT_CAP, u32(min(len(src) / 2 + 32, 65536)))
	if !ir.doc_builder_init(&b, emb_scratch, est_cap) {
		return "", false, false
	}

	_emit_strict_json_value(&b, src, &parse_res.doc.root)
	if b.oom_hit {
		return "", false, false
	}

	out, print_ok := ir.doc_print(&b, norm_opts, out_arena, arena.allocator(emb_scratch), emb_scratch)
	if !print_ok {
		return "", false, false
	}
	return out, true, true
}

// Measures byte length and column width of `v` printed flat on one line; returns `ok = false`
// if any blank line exists between elements/members or if total display columns exceed `max_cols`.
@(private = "file", require_results)
_measure_flat_strict_json :: proc "contextless" (
	src: string,
	v: ^json.Value,
	max_cols: int,
) -> (
	bytes: int,
	ok: bool,
) {
	b, cols, fits := _measure_flat_json_rec(src, v, max_cols)
	if !fits || cols > max_cols {
		return 0, false
	}
	return b, true
}

@(private = "file", require_results)
_measure_flat_json_rec :: proc "contextless" (
	src: string,
	v: ^json.Value,
	rem_cols: int,
) -> (
	bytes: int,
	cols: int,
	ok: bool,
) {
	if rem_cols < 0 {
		return 0, 0, false
	}
	switch v.kind {
	case .Null, .Bool, .Int, .Float:
		raw := _json_span_slice(src, v.span)
		n := len(raw)
		if n > rem_cols {
			return 0, 0, false
		}
		return n, n, true
	case .String:
		raw := _json_span_slice(src, v.span)
		w := int(ir.doc_width_utf8(raw))
		if w > rem_cols {
			return 0, 0, false
		}
		return len(raw), w, true
	case .Array:
		elems, _ := json.value_array(v)
		count := len(elems)
		if count == 0 {
			return 2, 2, 2 <= rem_cols
		}
		tb := 2
		tc := 2
		if tc > rem_cols {
			return 0, 0, false
		}
		for i in 0 ..< count {
			if i > 0 {
				if ir.has_blank_line_between(src, elems[i - 1].span.end, elems[i].span.start) {
					return 0, 0, false
				}
				tb += 2
				tc += 2
				if tc > rem_cols {
					return 0, 0, false
				}
			}
			eb, ec, eok := _measure_flat_json_rec(src, &elems[i], rem_cols - tc)
			if !eok {
				return 0, 0, false
			}
			tb += eb
			tc += ec
		}
		return tb, tc, tc <= rem_cols
	case .Object:
		obj, o_ok := json.value_object(v)
		if !o_ok || obj == nil || len(obj.members) == 0 {
			return 2, 2, 2 <= rem_cols
		}
		members := obj.members
		count := len(members)
		tb := 4 // "{ " + " }"
		tc := 4
		if tc > rem_cols {
			return 0, 0, false
		}
		for i in 0 ..< count {
			m := &members[i]
			if i > 0 {
				if ir.has_blank_line_between(src, members[i - 1].span.end, m.key_span.start) {
					return 0, 0, false
				}
				tb += 2
				tc += 2
				if tc > rem_cols {
					return 0, 0, false
				}
			}
			kraw := _json_span_slice(src, m.key_span)
			kw := int(ir.doc_width_utf8(kraw))
			tb += len(kraw) + 2 // key + ": "
			tc += kw + 2
			if tc > rem_cols {
				return 0, 0, false
			}
			vb, vc, vok := _measure_flat_json_rec(src, &m.value, rem_cols - tc)
			if !vok {
				return 0, 0, false
			}
			tb += vb
			tc += vc
		}
		return tb, tc, tc <= rem_cols
	}
	return 0, 0, false
}

@(private = "file")
_write_flat_strict_json :: proc "contextless" (
	buf: []u8,
	pos: ^int,
	src: string,
	v: ^json.Value,
) #no_bounds_check {
	switch v.kind {
	case .Null, .Bool, .Int, .Float, .String:
		raw := _json_span_slice(src, v.span)
		copy(buf[pos^:], raw)
		pos^ += len(raw)
	case .Array:
		elems, _ := json.value_array(v)
		count := len(elems)
		if count == 0 {
			buf[pos^] = '['
			buf[pos^ + 1] = ']'
			pos^ += 2
			return
		}
		buf[pos^] = '['
		pos^ += 1
		for i in 0 ..< count {
			if i > 0 {
				buf[pos^] = ','
				buf[pos^ + 1] = ' '
				pos^ += 2
			}
			_write_flat_strict_json(buf, pos, src, &elems[i])
		}
		buf[pos^] = ']'
		pos^ += 1
	case .Object:
		obj, ok := json.value_object(v)
		if !ok || obj == nil || len(obj.members) == 0 {
			buf[pos^] = '{'
			buf[pos^ + 1] = '}'
			pos^ += 2
			return
		}
		members := obj.members
		count := len(members)
		buf[pos^] = '{'
		buf[pos^ + 1] = ' '
		pos^ += 2
		for i in 0 ..< count {
			if i > 0 {
				buf[pos^] = ','
				buf[pos^ + 1] = ' '
				pos^ += 2
			}
			m := &members[i]
			kraw := _json_span_slice(src, m.key_span)
			copy(buf[pos^:], kraw)
			pos^ += len(kraw)
			buf[pos^] = ':'
			buf[pos^ + 1] = ' '
			pos^ += 2
			_write_flat_strict_json(buf, pos, src, &m.value)
		}
		buf[pos^] = ' '
		buf[pos^ + 1] = '}'
		pos^ += 2
	}
}

@(private = "file")
_emit_strict_json_value :: proc "contextless" (b: ^ir.Doc_Builder, src: string, v: ^json.Value) {
	if b.oom_hit {
		return
	}
	switch v.kind {
	case .Null, .Bool, .Int, .Float, .String:
		ir.doc_text(b, _json_span_slice(src, v.span))
	case .Array:
		elems, _ := json.value_array(v)
		count := len(elems)
		if count == 0 {
			ir.doc_text(b, "[]")
			return
		}
		g := ir.doc_group_begin(b)
		ir.doc_text(b, "[")
		ind := ir.doc_indent_begin(b)
		ir.doc_softline(b)
		for i in 0 ..< count {
			_emit_strict_json_value(b, src, &elems[i])
			if i + 1 < count {
				ir.doc_text(b, ",")
				if ir.has_blank_line_between(src, elems[i].span.end, elems[i + 1].span.start) {
					ir.doc_empty_line(b)
				} else {
					ir.doc_line(b)
				}
			}
		}
		ir.doc_indent_end(b, ind)
		ir.doc_softline(b)
		ir.doc_text(b, "]")
		ir.doc_group_end(b, g)
	case .Object:
		obj, ok := json.value_object(v)
		if !ok || obj == nil || len(obj.members) == 0 {
			ir.doc_text(b, "{}")
			return
		}
		members := obj.members
		count := len(members)
		g := ir.doc_group_begin(b)
		ir.doc_text(b, "{")
		ind := ir.doc_indent_begin(b)
		ir.doc_line(b)
		for i in 0 ..< count {
			m := &members[i]
			ir.doc_text(b, _json_span_slice(src, m.key_span))
			ir.doc_text(b, ": ")
			_emit_strict_json_value(b, src, &m.value)
			if i + 1 < count {
				ir.doc_text(b, ",")
				if ir.has_blank_line_between(src, m.span.end, members[i + 1].key_span.start) {
					ir.doc_empty_line(b)
				} else {
					ir.doc_line(b)
				}
			}
		}
		ir.doc_indent_end(b, ind)
		ir.doc_line(b)
		ir.doc_text(b, "}")
		ir.doc_group_end(b, g)
	}
}

@(private = "file", require_results)
_json_span_slice :: #force_inline proc "contextless" (src: string, s: sp.Span) -> string {
	if s.start > s.end || int(s.end) > len(src) {
		return ""
	}
	return src[s.start:s.end]
}
