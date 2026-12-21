#+vet explicit-allocators
package fmt_html

import "core:mem"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import fmt_css "mimir_fmt:css"
import ir "mimir_fmt:ir"
import fmt_js "mimir_fmt:js"
import fmt_order "mimir_fmt:order"
import html "../../html"

@(private = "file")
MAX_FMT_DEPTH :: u32(512)

@(private = "file")
Formatter :: struct {
	b:                 ^ir.Doc_Builder,
	scratch:           ^arena.Arena,
	css_order:         ^fmt_order.Css_Order_Config,
	import_order:      ^fmt_js.Import_Order_Config,
	src:               string,
	opts:              ir.Format_Options,
	embedded:          ir.Embedded_Hook,
	depth:             u32,
	indent_level:      u32,
	standalone_inline: bool,
	depth_limit_hit:   bool,
}

@(private = "file")
Inline_Tok_Kind :: enum u8 {
	Word = 0,
	Element,
	Comment,
	Doctype,
	Cdata,
	PI,
	Bogus,
	Interpolation,
}

@(private = "file")
Inline_Token :: struct {
	word:                   string,
	tag_name:               string,
	node:                   html.Node,
	span:                   sp.Span,
	kind:                   Inline_Tok_Kind,
	lint_directive:         ir.Lint_Directive_Kind,
	ws_before:              bool,
	blank_before:           bool,
	newline_before:         bool,
	is_outer_block:         bool,
	ignore_verbatim:        bool,
	force_break_before:     bool,
	keep_with_prev_on_line: bool,
}

// Formats an HTML5 document or fragment using `mimir_fmt:ir` and `packages/html`.
// Features Prettier/Biome-grade HTML whitespace sensitivity (`css` / `strict` / `ignore`),
// bracket-hugging tag wrapping, verbatim `<pre>`/`<textarea>`, embedded `<script>`/`<style>`
// delegation with indent-adjusted `line_width`, `<!-- mimir-fmt-ignore -->`, and a strict
// 100% comment preservation guard (`ir.DIAG_F_COMMENT_LOSS`).
// If `out_arena != nil`, allocates `res.output` in `out_arena`; otherwise allocates on `alloc`.
@(require_results)
format_html :: proc(
	src: string,
	opts: ir.Format_Options = ir.DEFAULT_FORMAT_OPTIONS,
	embedded: ir.Embedded_Hook = {},
	out_arena: ^arena.Arena = nil,
	diags: ^diag.Diag_Bag = nil,
	source_id: sp.Source_Id = sp.SOURCE_ID_NONE,
	alloc: mem.Allocator = context.allocator,
	scratch_arena: ^arena.Arena = nil,
	css_order: ^fmt_order.Css_Order_Config = nil,
	import_order: ^fmt_js.Import_Order_Config = nil,
) -> ir.Format_Result {
	if out_arena == nil && alloc.procedure == nil {
		return ir.Format_Result{ok = false}
	}

	eff_opts := ir.normalize_format_options(opts)

	local_scratch: arena.Arena
	active_scratch: ^arena.Arena
	tmp: arena.Temp
	use_ext_scratch := scratch_arena != nil &&
		scratch_arena != out_arena &&
		(diags == nil || diags.allocator.data != rawptr(scratch_arena)) &&
		(out_arena != nil || alloc.data != rawptr(scratch_arena))
	if use_ext_scratch {
		active_scratch = scratch_arena
		tmp = arena.temp_begin(active_scratch)
	} else {
		if init_err := arena.init(&local_scratch, arena.Arena_Options{
			mode         = .Growing_VM,
			reserve_size = 256 * 1024,
		}); init_err != nil {
			emit_fmt_diag(diags, source_id, ir.DIAG_F_OOM, "fmt.oom", "failed to initialize HTML formatter scratch arena")
			return ir.Format_Result{ok = false}
		}
		active_scratch = &local_scratch
	}
	defer if use_ext_scratch {
		arena.temp_end(tmp)
	} else {
		arena.destroy(&local_scratch)
	}

	scratch_alloc := arena.allocator(active_scratch)

	sf, sf_err := source.from_string(source_id, "<html>", src, {})
	if sf_err != nil {
		emit_fmt_diag(diags, source_id, ir.DIAG_F_PARSE_ERROR, "fmt.source_too_large", "HTML input exceeds maximum supported source length")
		return ir.Format_Result{
			ok                   = false,
			skipped_syntax_error = true,
		}
	}

	parse_bag: diag.Diag_Bag
	parse_bag_ptr: ^diag.Diag_Bag = nil
	if diags != nil {
		if bag_err := diag.bag_init(&parse_bag, {}, scratch_alloc); bag_err != .None {
			emit_fmt_diag(diags, source_id, ir.DIAG_F_OOM, "fmt.oom", "failed to initialize HTML parse diagnostic bag")
			return ir.Format_Result{ok = false}
		}
		parse_bag_ptr = &parse_bag
	}

	// `parse_bag` is local and deep-cloned into `diags` before `active_scratch` is rolled back/destroyed.
	parse_scratch := (^arena.Arena)(rawptr(active_scratch))
	parse_res := html.parse(parse_scratch, &sf, parse_bag_ptr, html.HTML_OPTIONS_DEFAULT)
	if parse_res.oom_hit {
		if diags != nil && parse_bag_ptr != nil {
			_ = diag.bag_merge_cloned(diags, parse_bag_ptr)
		}
		emit_fmt_diag(diags, source_id, ir.DIAG_F_OOM, "fmt.oom", "arena exhausted while parsing HTML")
		return ir.Format_Result{ok = false}
	}
	if parse_res.has_errors || parse_res.doc == nil {
		if diags != nil && parse_bag_ptr != nil {
			_ = diag.bag_merge_cloned(diags, parse_bag_ptr)
		}
		return ir.Format_Result{
			ok                   = false,
			skipped_syntax_error = true,
		}
	}

	doc := parse_res.doc
	comments_in := count_comments_in_nodes(doc.children)

	initial_cap := u32(max(256, int(doc.node_count) * 4))
	b: ir.Doc_Builder
	if !ir.doc_builder_init(&b, active_scratch, initial_cap) {
		emit_fmt_diag(diags, source_id, ir.DIAG_F_OOM, "fmt.oom", "failed to initialize Doc-IR builder")
		return ir.Format_Result{ok = false}
	}

	f := Formatter{
		b            = &b,
		scratch      = active_scratch,
		css_order    = css_order,
		import_order = import_order,
		src          = src,
		opts         = eff_opts,
		embedded     = embedded,
	}
	emit_document(&f, doc)

	if f.depth_limit_hit {
		emit_fmt_diag(diags, source_id, ir.DIAG_F_DEPTH_LIMIT, "fmt.depth_limit", "HTML nesting depth exceeded formatter limit")
		return ir.Format_Result{
			comments_in  = comments_in,
			comments_out = b.comment_count,
			ok           = false,
		}
	}
	if b.oom_hit {
		emit_fmt_diag(diags, source_id, ir.DIAG_F_OOM, "fmt.oom", "arena exhausted while building HTML Doc-IR")
		return ir.Format_Result{
			comments_in  = comments_in,
			comments_out = b.comment_count,
			ok           = false,
		}
	}

	comments_out := b.comment_count
	if !check_comment_preservation(comments_in, comments_out, diags, source_id) {
		return ir.Format_Result{
			comments_in  = comments_in,
			comments_out = comments_out,
			ok           = false,
		}
	}

	output, print_ok := ir.doc_print(&b, eff_opts, out_arena, alloc, active_scratch)
	if !print_ok {
		emit_fmt_diag(diags, source_id, ir.DIAG_F_OOM, "fmt.oom", "failed to print HTML Doc-IR")
		return ir.Format_Result{
			comments_in  = comments_in,
			comments_out = comments_out,
			ok           = false,
		}
	}

	return ir.Format_Result{
		output       = output,
		comments_in  = comments_in,
		comments_out = comments_out,
		changed      = output != src,
		ok           = true,
	}
}

// =============================================================================
// Document & Structural Emission
// =============================================================================

@(private = "file")
emit_document :: proc(f: ^Formatter, doc: ^html.Document) {
	if doc == nil || len(doc.children) == 0 {
		return
	}

	if can_use_pure_block_children(doc.children, .Html, f.opts.html_whitespace) {
		emit_block_children(f, doc.children, leading_hardline = false)
		return
	}

	tokens, _, _, _, _, ok := collect_inline_tokens(f, doc.children)
	if !ok {
		f.b.oom_hit = true
		return
	}
	if len(tokens) == 0 {
		return
	}
	emit_inline_tokens(f, tokens, parent_in_prose = false)
}

@(private = "file")
emit_block_children :: proc(f: ^Formatter, children: []html.Node, leading_hardline: bool) {
	has_emitted := false
	prev_span := sp.SPAN_NONE
	ignore_next := false
	in_disable_line_row := false
	in_disable_next_line_row := false

	for child, ci in children {
		if f.depth_limit_hit || f.b.oom_hit {
			return
		}
		if t, is_text := child.(^html.Text); is_text && (t == nil || is_all_html_ws(t.raw)) {
			continue
		}

		cur_span := html.node_span(child)
		cur_dir: ir.Lint_Directive_Kind = .None
		if cm, is_cm := child.(^html.Comment); is_cm && cm != nil {
			cur_dir = ir.classify_lint_directive(cm.data)
		}
		same_line_as_prev := has_emitted && ir.count_newlines_between(f.src, prev_span.end, cur_span.start) == 0
		if !same_line_as_prev {
			in_disable_line_row = false
			in_disable_next_line_row = false
		}

		// Also keep same-line siblings preceding a trailing `mimir-lint-disable-line` on that row.
		row_has_trailing_disable_line := false
		if same_line_as_prev && !in_disable_line_row && cur_dir != .Disable_Line {
			scan_end := cur_span.end
			for j := ci + 1; j < len(children); j += 1 {
				nc := children[j]
				if nt, is_t := nc.(^html.Text); is_t && (nt == nil || is_all_html_ws(nt.raw)) {
					continue
				}
				nspan := html.node_span(nc)
				if ir.count_newlines_between(f.src, scan_end, nspan.start) > 0 {
					break
				}
				if ncm, is_ncm := nc.(^html.Comment); is_ncm && ncm != nil &&
				   ir.classify_lint_directive(ncm.data) == .Disable_Line {
					row_has_trailing_disable_line = true
					break
				}
				scan_end = nspan.end
			}
		}

		keep_same_line := same_line_as_prev &&
			(cur_dir == .Disable_Line || in_disable_line_row || in_disable_next_line_row || row_has_trailing_disable_line)

		if !has_emitted {
			if leading_hardline {
				ir.doc_hardline(f.b)
			}
		} else if keep_same_line {
			ir.doc_space(f.b)
		} else if ir.has_blank_line_between(f.src, prev_span.end, cur_span.start) {
			ir.doc_empty_line(f.b)
		} else {
			ir.doc_hardline(f.b)
		}

		if cur_dir == .Disable_Line {
			in_disable_line_row = true
		} else if cur_dir == .Disable_Next_Line {
			in_disable_next_line_row = true
		}

		#partial switch n in child {
		case ^html.Doctype:
			if n != nil {
				emit_doctype(f, n)
				ignore_next = false
				has_emitted = true
				prev_span = cur_span
			}
		case ^html.Comment:
			if n != nil {
				emit_comment(f, n)
				if ir.has_ignore_directive(n.data) {
					ignore_next = true
				}
				has_emitted = true
				prev_span = cur_span
			}
		case ^html.Element:
			if n != nil {
				if ignore_next {
					emit_verbatim_element(f, n)
					ignore_next = false
				} else {
					f.standalone_inline = true
					emit_element(f, n)
				}
				has_emitted = true
				prev_span = cur_span
			}
		case ^html.Cdata:
			if n != nil {
				emit_verbatim_raw(f.b, span_slice(f.src, n.header.span))
				ignore_next = false
				has_emitted = true
				prev_span = cur_span
			}
		case ^html.Processing_Instruction:
			if n != nil {
				emit_verbatim_raw(f.b, span_slice(f.src, n.header.span))
				ignore_next = false
				has_emitted = true
				prev_span = cur_span
			}
		case ^html.Bogus:
			if n != nil {
				emit_verbatim_raw(f.b, n.raw)
				ignore_next = false
				has_emitted = true
				prev_span = cur_span
			}
		case ^html.Interpolation:
			if n != nil {
				emit_verbatim_raw(f.b, span_slice(f.src, n.header.span))
				ignore_next = false
				has_emitted = true
				prev_span = cur_span
			}
		case ^html.Text:
			if n != nil {
				emit_verbatim_raw(f.b, n.raw)
				ignore_next = false
				has_emitted = true
				prev_span = cur_span
			}
		}
	}
}

// =============================================================================
// Element Emission (Void, Verbatim, Embedded, Block, Inline + Bracket-Hugging)
// =============================================================================

@(private = "file")
emit_element :: proc(f: ^Formatter, elem: ^html.Element) {
	if elem == nil || f.b.oom_hit {
		return
	}
	if f.depth >= MAX_FMT_DEPTH {
		f.depth_limit_hit = true
		return
	}
	f.depth += 1
	defer f.depth -= 1

	my_standalone := f.standalone_inline
	defer f.standalone_inline = my_standalone

	tag_out := element_tag_out(elem)

	// 1. HTML5 void elements (`<br />`, `<img ... />`, `<input ... />`, `<meta ... />`, ...).
	if elem.namespace == .Html && (elem.tag_kind == .Void || is_html_void_tag(elem.lower_tag_name)) {
		emit_open_tag(f, elem, tag_out, self_closing = true)
		return
	}

	// 2. Foreign self-closing elements (SVG `<path ... />`, MathML) -> keep `/>`.
	if elem.namespace != .Html && elem.tag_kind == .Self_Closing {
		emit_open_tag(f, elem, tag_out, self_closing = true)
		return
	}

	// 3. Embedded `<script>` and `<style>` elements (HTML or SVG).
	if (elem.namespace == .Html || elem.namespace == .Svg) &&
	   (elem.lower_tag_name == "script" || elem.lower_tag_name == "style") {
		emit_embedded_element(f, elem, tag_out)
		return
	}

	// 4. Preformatted HTML elements (`<pre>`, `<textarea>`, `<xmp>`, `<listing>`, `<plaintext>`):
	// NEVER reflow or re-indent inner content. HTML5 `<plaintext>` consumes all bytes to EOF
	// and has no closing tag.
	if elem.namespace == .Html && classify_html_tag(elem.lower_tag_name) == .Preformatted {
		emit_open_tag(f, elem, tag_out, self_closing = false)
		body_raw := span_slice(f.src, elem.body_span)
		if len(body_raw) > 0 {
			emit_verbatim_raw(f.b, body_raw)
		}
		mark_subtree_comments(f.b, elem.children)
		if elem.lower_tag_name != "plaintext" {
			emit_close_tag(f.b, tag_out)
		}
		return
	}

	// 5. Empty element (zero children).
	if len(elem.children) == 0 {
		emit_open_tag(f, elem, tag_out, self_closing = false)
		emit_close_tag(f.b, tag_out)
		return
	}

	mode := f.opts.html_whitespace
	e_sensitive := element_is_inner_ws_sensitive(elem, mode)

	// 6. Whitespace-only element body.
	if all_children_are_html_ws(elem.children) {
		emit_open_tag(f, elem, tag_out, self_closing = false)
		if e_sensitive {
			ir.doc_space(f.b)
		}
		emit_close_tag(f.b, tag_out)
		return
	}

	// 7. Regime 1: Pure block / structural children inside a non-ws-sensitive container.
	if !e_sensitive && can_use_pure_block_children(elem.children, elem.namespace, mode) {
		emit_open_tag(f, elem, tag_out, self_closing = false)
		ind := ir.doc_indent_begin(f.b)
		f.indent_level += 1
		emit_block_children(f, elem.children, leading_hardline = true)
		f.indent_level -= 1
		ir.doc_indent_end(f.b, ind)
		ir.doc_hardline(f.b)
		emit_close_tag(f.b, tag_out)
		return
	}

	// 8. Regime 2: Inline / mixed / whitespace-sensitive content with `doc_fill` & Bracket-Hugging.
	tokens, lead_ws, lead_nl, trail_ws, trail_nl, ok := collect_inline_tokens(f, elem.children)
	if !ok {
		f.b.oom_hit = true
		return
	}
	if len(tokens) == 0 {
		emit_open_tag(f, elem, tag_out, self_closing = false)
		if e_sensitive && (lead_ws || trail_ws) {
			ir.doc_space(f.b)
		}
		emit_close_tag(f.b, tag_out)
		return
	}

	first_tok := tokens[0]
	last_tok := tokens[len(tokens) - 1]

	has_block_child := false
	has_lint_dir := false
	for tok in tokens {
		if tok.is_outer_block {
			has_block_child = true
		}
		if tok.lint_directive != .None {
			has_lint_dir = true
		}
	}

	parent_tag := elem.lower_tag_name if elem.namespace == .Html else "div"
	if elem.namespace != .Html && e_sensitive {
		parent_tag = "span"
	}

	open_sep := classify_inner_edge_sep(
		parent_tag,
		e_sensitive,
		first_tok.tag_name,
		first_tok.is_outer_block,
		lead_ws,
		lead_nl,
		my_standalone,
		mode,
	)
	close_sep := classify_inner_edge_sep(
		parent_tag,
		e_sensitive,
		last_tok.tag_name,
		last_tok.is_outer_block,
		trail_ws,
		trail_nl,
		my_standalone,
		mode,
	)

	hug_open := open_sep == .Hug
	hug_close := close_sep == .Hug
	child_parent_in_prose := e_sensitive && !my_standalone

	eg: ir.Doc_Group
	if (has_block_child && !e_sensitive) || (has_lint_dir && (lead_nl || trail_nl) && !hug_open && !hug_close) {
		eg = ir.doc_hard_group_begin(f.b)
	} else {
		eg = ir.doc_group_begin(f.b)
	}

	if hug_open {
		ir.doc_text(f.b, "<")
		ir.doc_text(f.b, tag_out)
		ind := ir.doc_indent_begin(f.b)
		f.indent_level += 1
		if len(elem.attrs) > 0 {
			ag := ir.doc_group_begin(f.b)
			for i in 0 ..< len(elem.attrs) {
				ir.doc_line(f.b)
				emit_attr(f, &elem.attrs[i])
			}
			ir.doc_group_end(f.b, ag)
		}
		ir.doc_softline(f.b)
		ir.doc_text(f.b, ">")

		emit_inline_tokens(f, tokens, child_parent_in_prose)

		if hug_close {
			ir.doc_text(f.b, "</")
			ir.doc_text(f.b, tag_out)
			f.indent_level -= 1
			ir.doc_indent_end(f.b, ind)
			ir.doc_softline(f.b)
			ir.doc_text(f.b, ">")
		} else {
			f.indent_level -= 1
			ir.doc_indent_end(f.b, ind)
			emit_edge_sep_cmd(f.b, close_sep)
			emit_close_tag(f.b, tag_out)
		}
	} else {
		emit_open_tag(f, elem, tag_out, self_closing = false)
		ind := ir.doc_indent_begin(f.b)
		f.indent_level += 1
		emit_edge_sep_cmd(f.b, open_sep)

		emit_inline_tokens(f, tokens, child_parent_in_prose)

		if hug_close {
			ir.doc_text(f.b, "</")
			ir.doc_text(f.b, tag_out)
			f.indent_level -= 1
			ir.doc_indent_end(f.b, ind)
			ir.doc_softline(f.b)
			ir.doc_text(f.b, ">")
		} else {
			f.indent_level -= 1
			ir.doc_indent_end(f.b, ind)
			emit_edge_sep_cmd(f.b, close_sep)
			emit_close_tag(f.b, tag_out)
		}
	}

	ir.doc_group_end(f.b, eg)
}

@(private = "file")
emit_edge_sep_cmd :: #force_inline proc "contextless" (b: ^ir.Doc_Builder, sep: Inner_Edge_Sep) {
	switch sep {
	case .Hug, .Softline:
		ir.doc_softline(b)
	case .Line:
		ir.doc_line(b)
	case .Hard_Space:
		ir.doc_space(b)
	}
}

// =============================================================================
// Embedded `<script>` & `<style>` Delegation
// =============================================================================

@(private = "file")
emit_embedded_element :: proc(f: ^Formatter, elem: ^html.Element, tag_out: string) {
	raw_body := span_slice(f.src, elem.body_span)
	emit_open_tag(f, elem, tag_out, self_closing = false)

	// Empty or whitespace-only `<script>`/`<style>` (e.g. `<script src="app.js"></script>`).
	if is_all_html_ws(raw_body) {
		mark_subtree_comments(f.b, elem.children)
		emit_close_tag(f.b, tag_out)
		return
	}

	lang, should_format := detect_embedded_lang(elem)
	if should_format && _can_format_embedded(f, lang) {
		body_indent := f.indent_level + 1
		indent_cols := body_indent * u32(f.opts.indent_width)
		avail := i32(f.opts.line_width) - i32(indent_cols)
		sub_opts := f.opts
		sub_opts.line_width = u16(max(avail, i32(ir.MIN_LINE_WIDTH)))

		formatted, ok := _invoke_embedded(f, lang, raw_body, sub_opts)
		if ok {
			trimmed := trim_trailing_newlines(formatted)
			if is_all_html_ws(trimmed) {
				mark_subtree_comments(f.b, elem.children)
				emit_close_tag(f.b, tag_out)
				return
			}

			ind := ir.doc_indent_begin(f.b)
			ir.doc_hardline(f.b)
			emit_indented_embedded_lines(f.b, trimmed, lang)
			ir.doc_indent_end(f.b, ind)
			ir.doc_hardline(f.b)
			mark_subtree_comments(f.b, elem.children)
			emit_close_tag(f.b, tag_out)
			return
		}
	}

	// Fallback: preserve raw body verbatim without data loss.
	emit_verbatim_raw(f.b, raw_body)
	mark_subtree_comments(f.b, elem.children)
	emit_close_tag(f.b, tag_out)
}

@(private = "file", require_results)
_can_format_embedded :: proc "contextless" (f: ^Formatter, lang: ir.Embedded_Lang) -> bool {
	if f.embedded.proc_ != nil {
		return true
	}
	if lang == .CSS && f.css_order != nil {
		return true
	}
	if (lang == .JS || lang == .TS || lang == .JSX || lang == .TSX) && f.import_order != nil {
		return true
	}
	return false
}

@(private = "file", require_results)
_invoke_embedded :: proc(
	f: ^Formatter,
	lang: ir.Embedded_Lang,
	raw_body: string,
	sub_opts: ir.Format_Options,
) -> (
	formatted: string,
	ok: bool,
) {
	if f.embedded.proc_ != nil {
		return f.embedded.proc_(f.embedded.user_data, lang, raw_body, sub_opts, f.scratch)
	}
	if lang == .CSS && f.css_order != nil {
		res := fmt_css.format_css(
			raw_body,
			sub_opts,
			out_arena = f.scratch,
			alloc     = arena.allocator(f.scratch),
			css_order = f.css_order,
		)
		return res.output, res.ok
	}
	if f.import_order != nil {
		desc: source.Source_Descriptor
		#partial switch lang {
		case .JS:
			desc = source.Source_Descriptor{language = .JavaScript, module_kind = .Module, extension = .JS}
		case .TS:
			desc = source.Source_Descriptor{language = .TypeScript, module_kind = .Module, extension = .TS, features = {.TypeScript}}
		case .JSX:
			desc = source.Source_Descriptor{language = .JavaScript, module_kind = .Module, host = .JSX, extension = .JSX, features = {.JSX}}
		case .TSX:
			desc = source.Source_Descriptor{language = .TypeScript, module_kind = .Module, host = .JSX, extension = .TSX, features = {.TypeScript, .JSX}}
		case:
			return "", false
		}
		res := fmt_js.format_js(
			raw_body,
			desc,
			sub_opts,
			out_arena    = f.scratch,
			alloc        = arena.allocator(f.scratch),
			import_order = f.import_order,
		)
		return res.output, res.ok
	}
	return "", false
}

@(private = "file", require_results)
detect_embedded_lang :: proc "contextless" (elem: ^html.Element) -> (lang: ir.Embedded_Lang, ok: bool) {
	if elem == nil {
		return .JS, false
	}
	if elem.lower_tag_name == "script" {
		switch html.script_kind(elem) {
		case .Classic_Js, .Module_Js:
			return .JS, true
		case .TypeScript:
			return .TS, true
		case .Json, .Import_Map:
			return .JSON, true
		case .None, .Other:
			return .JS, false
		}
		return .JS, false
	}
	if elem.lower_tag_name == "style" {
		if lang_attr, has_lang := html.attr_get(elem, "lang"); has_lang && lang_attr.has_value {
			lv := trim_html_ws(lang_attr.value)
			if len(lv) > 0 && !html.ascii_eq_ignore_case(lv, "css") {
				return .CSS, false
			}
		}
		if type_attr, has_type := html.attr_get(elem, "type"); has_type && type_attr.has_value {
			tv := trim_html_ws(type_attr.value)
			if len(tv) > 0 {
				semi := index_byte(tv, ';')
				mime := trim_html_ws(tv[:semi]) if semi >= 0 else tv
				if !html.ascii_eq_ignore_case(mime, "text/css") {
					return .CSS, false
				}
			}
		}
		return .CSS, true
	}
	return .JS, false
}

// =============================================================================
// Inline Token Normalization & `doc_fill` Emission
// =============================================================================

@(private = "file", require_results)
collect_inline_tokens :: proc(
	f: ^Formatter,
	children: []html.Node,
) -> (
	tokens: []Inline_Token,
	lead_ws: bool,
	lead_nl: bool,
	trail_ws: bool,
	trail_nl: bool,
	ok: bool,
) {
	mode := f.opts.html_whitespace

	// Pass 1: exact token count for single arena allocation.
	tok_count := 0
	for child in children {
		#partial switch n in child {
		case ^html.Text:
			if n == nil || is_all_html_ws(n.raw) {
				continue
			}
			pos := 0
			for {
				_, next_pos, found := next_inline_word(n.raw, pos)
				if !found {
					break
				}
				tok_count += 1
				pos = next_pos
			}
		case ^html.Element, ^html.Comment, ^html.Doctype, ^html.Cdata,
		     ^html.Processing_Instruction, ^html.Bogus, ^html.Interpolation:
			if html.node_header(child) != nil {
				tok_count += 1
			}
		}
	}

	if tok_count == 0 {
		saw_ws := false
		saw_nl := false
		for child in children {
			if t, is_t := child.(^html.Text); is_t && t != nil && len(t.raw) > 0 {
				saw_ws = true
				if count_newlines_in_str(t.raw) >= 1 {
					saw_nl = true
				}
			}
		}
		return nil, saw_ws, saw_nl, saw_ws, saw_nl, true
	}

	out, alloc_err := arena.alloc_slice(f.scratch, Inline_Token, tok_count)
	if alloc_err != nil {
		return nil, false, false, false, false, false
	}

	// Pass 2: populate normalized tokens and whitespace boundary metadata.
	idx := 0
	pending_ws := false
	pending_nl_count: u32 = 0
	ignore_next := false

	for child in children {
		#partial switch n in child {
		case ^html.Text:
			if n == nil || len(n.raw) == 0 {
				continue
			}
			if is_all_html_ws(n.raw) {
				nl := count_newlines_in_str(n.raw)
				if idx == 0 {
					lead_ws = true
					if nl >= 1 {
						lead_nl = true
					}
				}
				pending_ws = true
				pending_nl_count += nl
				continue
			}

			if has_leading_html_ws(n.raw) {
				lead_end := 0
				for lead_end < len(n.raw) && is_html_ws_byte(n.raw[lead_end]) {
					lead_end += 1
				}
				nl := count_newlines_in_str(n.raw[:lead_end])
				if idx == 0 {
					lead_ws = true
					if nl >= 1 {
						lead_nl = true
					}
				}
				pending_ws = true
				pending_nl_count += nl
			}

			pos := 0
			word_in_text := 0
			for {
				w, next_pos, found := next_inline_word(n.raw, pos)
				if !found {
					break
				}
				ws_b := pending_ws if word_in_text == 0 else true
				nl_b := (pending_nl_count >= 1) if word_in_text == 0 else false
				bl_b := (pending_nl_count >= 2) if word_in_text == 0 else false
				out[idx] = Inline_Token{
					word           = w,
					tag_name       = "",
					span           = n.header.span,
					kind           = .Word,
					ws_before      = ws_b,
					newline_before = nl_b,
					blank_before   = bl_b,
				}
				idx += 1
				word_in_text += 1
				pos = next_pos
			}

			ignore_next = false
			pending_ws = false
			pending_nl_count = 0

			if has_trailing_html_ws(n.raw) {
				pending_ws = true
				trail_start := len(n.raw)
				for trail_start > 0 && is_html_ws_byte(n.raw[trail_start - 1]) {
					trail_start -= 1
				}
				pending_nl_count = count_newlines_in_str(n.raw[trail_start:])
			}

		case ^html.Element:
			if n == nil {
				continue
			}
			is_blk := element_is_outer_block(n, mode)
			tname := n.lower_tag_name if n.namespace == .Html else ("div" if is_blk else "span")
			out[idx] = Inline_Token{
				tag_name        = tname,
				node            = n,
				span            = n.header.span,
				kind            = .Element,
				ws_before       = pending_ws,
				newline_before  = pending_nl_count >= 1,
				blank_before    = pending_nl_count >= 2,
				is_outer_block  = is_blk,
				ignore_verbatim = ignore_next,
			}
			idx += 1
			ignore_next = false
			pending_ws = false
			pending_nl_count = 0

		case ^html.Comment:
			if n == nil {
				continue
			}
			out[idx] = Inline_Token{
				tag_name       = "",
				node           = n,
				span           = n.header.span,
				kind           = .Comment,
				lint_directive = ir.classify_lint_directive(n.data),
				ws_before      = pending_ws,
				newline_before = pending_nl_count >= 1,
				blank_before   = pending_nl_count >= 2,
			}
			idx += 1
			if ir.has_ignore_directive(n.data) {
				ignore_next = true
			}
			pending_ws = false
			pending_nl_count = 0

		case ^html.Doctype:
			if n == nil {
				continue
			}
			out[idx] = Inline_Token{
				tag_name       = "div",
				node           = n,
				span           = n.header.span,
				kind           = .Doctype,
				ws_before      = pending_ws,
				newline_before = pending_nl_count >= 1,
				blank_before   = pending_nl_count >= 2,
				is_outer_block = mode != .Strict,
			}
			idx += 1
			ignore_next = false
			pending_ws = false
			pending_nl_count = 0

		case ^html.Cdata:
			if n == nil {
				continue
			}
			out[idx] = Inline_Token{
				tag_name       = "",
				node           = n,
				span           = n.header.span,
				kind           = .Cdata,
				ws_before      = pending_ws,
				newline_before = pending_nl_count >= 1,
				blank_before   = pending_nl_count >= 2,
			}
			idx += 1
			ignore_next = false
			pending_ws = false
			pending_nl_count = 0

		case ^html.Processing_Instruction:
			if n == nil {
				continue
			}
			out[idx] = Inline_Token{
				tag_name       = "",
				node           = n,
				span           = n.header.span,
				kind           = .PI,
				ws_before      = pending_ws,
				newline_before = pending_nl_count >= 1,
				blank_before   = pending_nl_count >= 2,
			}
			idx += 1
			ignore_next = false
			pending_ws = false
			pending_nl_count = 0

		case ^html.Bogus:
			if n == nil {
				continue
			}
			out[idx] = Inline_Token{
				tag_name       = "",
				node           = n,
				span           = n.header.span,
				kind           = .Bogus,
				ws_before      = pending_ws,
				newline_before = pending_nl_count >= 1,
				blank_before   = pending_nl_count >= 2,
			}
			idx += 1
			ignore_next = false
			pending_ws = false
			pending_nl_count = 0

		case ^html.Interpolation:
			if n == nil {
				continue
			}
			out[idx] = Inline_Token{
				tag_name       = "",
				node           = n,
				span           = n.header.span,
				kind           = .Interpolation,
				ws_before      = pending_ws,
				newline_before = pending_nl_count >= 1,
				blank_before   = pending_nl_count >= 2,
			}
			idx += 1
			ignore_next = false
			pending_ws = false
			pending_nl_count = 0
		}
	}

	trail_ws = pending_ws
	trail_nl = pending_nl_count >= 1
	mark_lint_directive_breaks(out[:idx])
	return out[:idx], lead_ws, lead_nl, trail_ws, trail_nl, true
}

@(private = "file")
mark_lint_directive_breaks :: proc "contextless" (tokens: []Inline_Token) {
	pending_next_line := false
	in_suppressed_line := false
	in_disable_line_row := false
	pending_range_after := false

	for i in 0 ..< len(tokens) {
		tok := &tokens[i]
		dir := tok.lint_directive

		if pending_next_line {
			if tok.newline_before {
				tok.force_break_before = true
				pending_next_line = false
				if dir != .Disable_Next_Line {
					in_suppressed_line = true
				}
			} else {
				tok.keep_with_prev_on_line = true
			}
		} else if pending_range_after {
			if tok.newline_before {
				tok.force_break_before = true
				pending_range_after = false
			}
		} else if in_disable_line_row {
			if tok.newline_before {
				tok.force_break_before = true
				in_disable_line_row = false
				in_suppressed_line = false
			} else {
				tok.keep_with_prev_on_line = true
			}
		} else if in_suppressed_line {
			if tok.newline_before {
				tok.force_break_before = true
				in_suppressed_line = false
			}
		}

		switch dir {
		case .None:
		case .Disable_Next_Line:
			if i > 0 && tok.newline_before {
				tok.force_break_before = true
			}
			pending_next_line = true
			in_suppressed_line = false
			in_disable_line_row = false
		case .Disable_Line:
			row_start := i
			for row_start > 0 && !tokens[row_start].newline_before {
				row_start -= 1
			}
			if row_start > 0 && tokens[row_start].newline_before {
				tokens[row_start].force_break_before = true
			}
			for k in row_start + 1 ..= i {
				tokens[k].keep_with_prev_on_line = true
			}
			in_disable_line_row = true
			in_suppressed_line = true
		case .Range_Or_File:
			if i > 0 && tok.newline_before {
				tok.force_break_before = true
			}
			pending_range_after = true
		}
	}
}

@(private = "file", require_results)
is_inline_prose_tok :: #force_inline proc "contextless" (kind: Inline_Tok_Kind) -> bool {
	switch kind {
	case .Word, .Cdata, .Bogus, .Interpolation:
		return true
	case .Element, .Comment, .Doctype, .PI:
		return false
	}
	return false
}

@(private = "file", require_results)
token_is_standalone_inline :: proc "contextless" (tokens: []Inline_Token, idx: int) -> bool {
	if idx > 0 {
		left := &tokens[idx - 1]
		if !left.is_outer_block && !tokens[idx].force_break_before {
			if is_inline_prose_tok(left.kind) || !tokens[idx].newline_before {
				return false
			}
		}
	}
	if idx + 1 < len(tokens) {
		right := &tokens[idx + 1]
		if !right.is_outer_block && !right.force_break_before {
			if is_inline_prose_tok(right.kind) || !right.newline_before {
				return false
			}
		}
	}
	return true
}

@(private = "file")
emit_inline_tokens :: proc(f: ^Formatter, tokens: []Inline_Token, parent_in_prose: bool) {
	n := len(tokens)
	i := 0
	for i < n {
		if f.depth_limit_hit || f.b.oom_hit {
			return
		}

		if tokens[i].is_outer_block {
			if i > 0 {
				if tokens[i].keep_with_prev_on_line {
					if tokens[i].ws_before {
						ir.doc_space(f.b)
					}
				} else if tokens[i].blank_before {
					ir.doc_empty_line(f.b)
				} else {
					ir.doc_hardline(f.b)
				}
			}
			f.standalone_inline = true
			emit_inline_token(f, &tokens[i])
			i += 1
			continue
		}

		// Find contiguous inline run up to next outer block token, blank-line sibling break,
		// lint suppression directive boundary, or ignore-comment newline break.
		run_start := i
		run_end := i + 1
		for run_end < n && !tokens[run_end].is_outer_block {
			if tokens[run_end].force_break_before && (tokens[run_end].ws_before || f.opts.html_whitespace == .Ignore) {
				break
			}
			if tokens[run_end].ignore_verbatim && tokens[run_end].ws_before && tokens[run_end].newline_before {
				break
			}
			if tokens[run_end].blank_before && tokens[run_end].kind != .Word && tokens[run_end - 1].kind != .Word {
				break
			}
			run_end += 1
		}

		if run_start > 0 {
			if tokens[run_start].keep_with_prev_on_line {
				if tokens[run_start].ws_before {
					ir.doc_space(f.b)
				}
			} else if tokens[run_start].blank_before {
				ir.doc_empty_line(f.b)
			} else {
				ir.doc_hardline(f.b)
			}
		}

		emit_inline_run_fill(f, tokens, run_start, run_end, parent_in_prose)
		i = run_end
	}
}

@(private = "file")
emit_inline_run_fill :: proc(
	f: ^Formatter,
	tokens: []Inline_Token,
	run_start: int,
	run_end: int,
	parent_in_prose: bool,
) {
	run := tokens[run_start:run_end]
	m := len(run)
	if m == 0 {
		return
	}
	mode := f.opts.html_whitespace

	// Single token fast path (no fill wrapper overhead needed).
	if m == 1 {
		f.standalone_inline = !parent_in_prose && token_is_standalone_inline(tokens, run_start)
		emit_inline_token(f, &run[0])
		return
	}

	fm := ir.doc_fill_begin(f.b)
	j := 0
	item_idx := 0
	for j < m {
		if f.depth_limit_hit || f.b.oom_hit {
			break
		}

		// Separator item between consecutive glued fill items.
		if item_idx > 0 {
			sep := ir.doc_fill_item_begin(f.b)
			if run[j].keep_with_prev_on_line {
				if run[j].ws_before {
					ir.doc_space(f.b)
				}
			} else if run[j].ws_before {
				ir.doc_line(f.b)
			} else {
				ir.doc_softline(f.b)
			}
			ir.doc_fill_item_end(f.b, sep)
		}

		// Glue all adjacent tokens separated by a dangling whitespace-sensitive boundary.
		k := j + 1
		for k < m {
			left := &run[k - 1]
			right := &run[k]
			if !is_dangling_ws_sensitive_boundary(left.tag_name, right.tag_name, right.ws_before, mode) {
				break
			}
			k += 1
		}

		ci := ir.doc_fill_item_begin(f.b)
		for t_idx in j ..< k {
			f.standalone_inline = !parent_in_prose && token_is_standalone_inline(tokens, run_start + t_idx)
			emit_inline_token(f, &run[t_idx])
		}
		ir.doc_fill_item_end(f.b, ci)

		item_idx += 1
		j = k
	}
	ir.doc_fill_end(f.b, fm)
}

@(private = "file")
emit_inline_token :: proc(f: ^Formatter, tok: ^Inline_Token) {
	switch tok.kind {
	case .Word:
		ir.doc_text(f.b, tok.word)
	case .Element:
		if elem, ok := tok.node.(^html.Element); ok && elem != nil {
			if tok.ignore_verbatim {
				emit_verbatim_element(f, elem)
			} else {
				emit_element(f, elem)
			}
		}
	case .Comment:
		if cm, ok := tok.node.(^html.Comment); ok && cm != nil {
			emit_comment(f, cm)
		}
	case .Doctype:
		if dt, ok := tok.node.(^html.Doctype); ok && dt != nil {
			emit_doctype(f, dt)
		}
	case .Cdata:
		if cd, ok := tok.node.(^html.Cdata); ok && cd != nil {
			emit_verbatim_raw(f.b, span_slice(f.src, cd.header.span))
		}
	case .PI:
		if pi, ok := tok.node.(^html.Processing_Instruction); ok && pi != nil {
			emit_verbatim_raw(f.b, span_slice(f.src, pi.header.span))
		}
	case .Bogus:
		if bg, ok := tok.node.(^html.Bogus); ok && bg != nil {
			emit_verbatim_raw(f.b, bg.raw)
		}
	case .Interpolation:
		if interp, ok := tok.node.(^html.Interpolation); ok && interp != nil {
			emit_verbatim_raw(f.b, span_slice(f.src, interp.header.span))
		}
	}
}

// =============================================================================
// Tag, Attribute, DOCTYPE & Comment Emission
// =============================================================================

@(private = "file")
emit_open_tag :: proc "contextless" (f: ^Formatter, elem: ^html.Element, tag_out: string, self_closing: bool) {
	b := f.b
	if len(elem.attrs) == 0 {
		ir.doc_text(b, "<")
		ir.doc_text(b, tag_out)
		if self_closing {
			ir.doc_text(b, " />")
		} else {
			ir.doc_text(b, ">")
		}
		return
	}

	g := ir.doc_group_begin(b)
	ir.doc_text(b, "<")
	ir.doc_text(b, tag_out)

	ind := ir.doc_indent_begin(b)
	for i in 0 ..< len(elem.attrs) {
		ir.doc_line(b)
		emit_attr(f, &elem.attrs[i])
	}
	ir.doc_indent_end(b, ind)

	if self_closing {
		ir.doc_line(b)
		ir.doc_text(b, "/>")
	} else {
		ir.doc_softline(b)
		ir.doc_text(b, ">")
	}
	ir.doc_group_end(b, g)
}

@(private = "file")
emit_close_tag :: #force_inline proc "contextless" (b: ^ir.Doc_Builder, tag_out: string) {
	ir.doc_text(b, "</")
	ir.doc_text(b, tag_out)
	ir.doc_text(b, ">")
}

@(private = "file")
emit_attr :: proc "contextless" (f: ^Formatter, attr: ^html.Attribute) {
	b := f.b
	ir.doc_text(b, attr.name)
	if !attr.has_value {
		return
	}
	ir.doc_text(b, "=")
	emit_quoted_attr_value(b, attr.raw_value, attr.quote)
}

@(private = "file")
emit_quoted_attr_value :: proc "contextless" (b: ^ir.Doc_Builder, raw_val: string, orig_quote: html.Quote_Kind) {
	has_dbl := contains_byte(raw_val, '"')
	has_sgl := contains_byte(raw_val, '\'')

	quote := "\""
	quote_byte: u8 = '"'
	if has_dbl && !has_sgl {
		quote = "'"
		quote_byte = '\''
	} else if has_dbl && has_sgl && orig_quote == .Single {
		quote = "'"
		quote_byte = '\''
	}

	ir.doc_text(b, quote)
	if len(raw_val) > 0 {
		needs_escape := (quote_byte == '"' && has_dbl) || (quote_byte == '\'' && has_sgl)
		if needs_escape {
			emit_attr_value_escaped(b, raw_val, quote_byte)
		} else if contains_newline(raw_val) {
			emit_verbatim_raw(b, raw_val)
		} else {
			ir.doc_text(b, raw_val)
		}
	}
	ir.doc_text(b, quote)
}

@(private = "file")
emit_attr_value_escaped :: proc "contextless" (b: ^ir.Doc_Builder, raw_val: string, quote_byte: u8) #no_bounds_check {
	esc := "&quot;" if quote_byte == '"' else "&#39;"
	start := 0
	n := len(raw_val)
	for i := 0; i < n; i += 1 {
		if raw_val[i] == quote_byte {
			if i > start {
				seg := raw_val[start:i]
				if contains_newline(seg) {
					emit_verbatim_raw(b, seg)
				} else {
					ir.doc_text(b, seg)
				}
			}
			ir.doc_text(b, esc)
			start = i + 1
		}
	}
	if start < n {
		seg := raw_val[start:n]
		if contains_newline(seg) {
			emit_verbatim_raw(b, seg)
		} else {
			ir.doc_text(b, seg)
		}
	}
}

@(private = "file")
emit_doctype :: proc "contextless" (f: ^Formatter, dt: ^html.Doctype) {
	if dt.has_name &&
	   html.ascii_eq_ignore_case(dt.name, "html") &&
	   !dt.has_public_id &&
	   !dt.has_system_id &&
	   !dt.force_quirks {
		ir.doc_text(f.b, "<!DOCTYPE html>")
		return
	}
	emit_verbatim_raw(f.b, span_slice(f.src, dt.header.span))
}

@(private = "file")
emit_comment :: #force_inline proc "contextless" (f: ^Formatter, cm: ^html.Comment) {
	ir.doc_comment_marker(f.b)
	emit_verbatim_raw(f.b, span_slice(f.src, cm.header.span))
}

@(private = "file")
emit_verbatim_element :: proc "contextless" (f: ^Formatter, elem: ^html.Element) {
	emit_verbatim_raw(f.b, span_slice(f.src, elem.header.span))
	mark_subtree_comments(f.b, elem.children)
}

// Emits raw text verbatim, splitting at the first '\n' via `doc_literal_line` so preceding
// single-line open-tag groups measure only up to the first newline instead of forcing a break.
@(private = "file")
emit_verbatim_raw :: proc "contextless" (b: ^ir.Doc_Builder, s: string) #no_bounds_check {
	if len(s) == 0 {
		return
	}
	first_nl := -1
	for i in 0 ..< len(s) {
		if s[i] == '\n' {
			first_nl = i
			break
		}
	}
	if first_nl < 0 {
		ir.doc_verbatim(b, s)
		return
	}
	if first_nl > 0 {
		ir.doc_verbatim(b, s[:first_nl])
	}
	ir.doc_literal_line(b)
	if first_nl + 1 < len(s) {
		ir.doc_verbatim(b, s[first_nl + 1:])
	}
}

// =============================================================================
// Classification, Comment Guard & Utilities
// =============================================================================

@(private = "file", require_results)
element_tag_out :: #force_inline proc "contextless" (elem: ^html.Element) -> string {
	if elem.namespace == .Html {
		return elem.lower_tag_name
	}
	return elem.tag_name
}

@(private = "file", require_results)
element_is_inner_ws_sensitive :: proc "contextless" (elem: ^html.Element, mode: ir.Html_Whitespace_Mode) -> bool {
	if elem.namespace != .Html {
		if mode == .Strict {
			return true
		}
		if mode == .Ignore {
			return false
		}
		// SVG `<text>` and `<tspan>` contain visible inline typography; structural SVG containers do not.
		if elem.namespace == .Svg && (elem.lower_tag_name == "text" || elem.lower_tag_name == "tspan") {
			return true
		}
		return false
	}
	return is_whitespace_sensitive_tag(elem.lower_tag_name, mode)
}

@(private = "file", require_results)
element_is_outer_block :: proc "contextless" (elem: ^html.Element, mode: ir.Html_Whitespace_Mode) -> bool {
	if elem.namespace != .Html {
		if mode == .Strict {
			return false
		}
		if mode == .Ignore {
			return true
		}
		if elem.namespace == .Svg && (elem.lower_tag_name == "tspan" || elem.lower_tag_name == "textpath") {
			return false
		}
		return true
	}
	return is_outer_block_tag(elem.lower_tag_name, mode)
}

@(private = "file", require_results)
can_use_pure_block_children :: proc "contextless" (
	children: []html.Node,
	parent_ns: html.Namespace,
	mode: ir.Html_Whitespace_Mode,
) -> bool {
	if mode == .Strict {
		// In strict mode, even block containers must respect original whitespace presence/absence,
		// EXCEPT at the document root when all top-level nodes are DOCTYPE/comments/<html>.
		if parent_ns == .Html {
			for child in children {
				#partial switch n in child {
				case ^html.Text:
					if n != nil && !is_all_html_ws(n.raw) {
						return false
					}
				case ^html.Element:
					if n == nil || (n.lower_tag_name != "html" && n.lower_tag_name != "head" && n.lower_tag_name != "body") {
						return false
					}
				case ^html.Doctype, ^html.Comment:
					// Allowed in document prolog.
				case:
					return false
				}
			}
			return true
		}
		return false
	}

	has_non_ws := false
	for child in children {
		#partial switch n in child {
		case ^html.Text:
			if n != nil && !is_all_html_ws(n.raw) {
				return false
			}
		case ^html.Element:
			if n == nil {
				continue
			}
			if !element_is_outer_block(n, mode) {
				return false
			}
			has_non_ws = true
		case ^html.Doctype, ^html.Comment, ^html.Processing_Instruction:
			has_non_ws = true
		case ^html.Cdata, ^html.Bogus, ^html.Interpolation:
			return false
		}
	}
	return has_non_ws
}

@(private = "file", require_results)
all_children_are_html_ws :: proc "contextless" (children: []html.Node) -> bool {
	for child in children {
		t, is_t := child.(^html.Text)
		if !is_t || t == nil || !is_all_html_ws(t.raw) {
			return false
		}
	}
	return true
}

@(private = "package", require_results)
check_comment_preservation :: proc(
	comments_in: u32,
	comments_out: u32,
	diags: ^diag.Diag_Bag,
	source_id: sp.Source_Id,
) -> bool {
	if comments_in == comments_out {
		return true
	}
	emit_fmt_diag(
		diags,
		source_id,
		ir.DIAG_F_COMMENT_LOSS,
		"fmt.comment_loss",
		"formatted HTML comment count does not match input comment count",
	)
	return false
}

@(private = "file", require_results)
count_comments_in_nodes :: proc "contextless" (nodes: []html.Node) -> u32 {
	total: u32 = 0
	for child in nodes {
		#partial switch n in child {
		case ^html.Comment:
			if n != nil {
				total += 1
			}
		case ^html.Element:
			if n != nil {
				total += count_comments_in_nodes(n.children)
			}
		case ^html.Directive_Block:
			if n != nil {
				total += count_comments_in_nodes(n.children)
			}
		}
	}
	return total
}

@(private = "file")
mark_subtree_comments :: proc "contextless" (b: ^ir.Doc_Builder, nodes: []html.Node) {
	for child in nodes {
		#partial switch n in child {
		case ^html.Comment:
			if n != nil {
				ir.doc_comment_marker(b)
			}
		case ^html.Element:
			if n != nil {
				mark_subtree_comments(b, n.children)
			}
		case ^html.Directive_Block:
			if n != nil {
				mark_subtree_comments(b, n.children)
			}
		}
	}
}

@(private = "file", require_results)
span_slice :: #force_inline proc "contextless" (src: string, s: sp.Span) -> string {
	if s == sp.SPAN_NONE || s.start > s.end || int(s.end) > len(src) {
		return ""
	}
	return src[s.start:s.end]
}

@(private = "file", require_results)
contains_byte :: proc "contextless" (s: string, needle: u8) -> bool #no_bounds_check {
	for i in 0 ..< len(s) {
		if s[i] == needle {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
index_byte :: proc "contextless" (s: string, needle: u8) -> int #no_bounds_check {
	for i in 0 ..< len(s) {
		if s[i] == needle {
			return i
		}
	}
	return -1
}

@(private = "file", require_results)
contains_newline :: proc "contextless" (s: string) -> bool #no_bounds_check {
	for i in 0 ..< len(s) {
		c := s[i]
		if c == '\n' || c == '\r' {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
count_newlines_in_str :: proc "contextless" (s: string) -> u32 #no_bounds_check {
	count: u32 = 0
	n := len(s)
	for i := 0; i < n; i += 1 {
		c := s[i]
		if c == '\n' {
			count += 1
		} else if c == '\r' {
			if i + 1 >= n || s[i + 1] != '\n' {
				count += 1
			}
		}
	}
	return count
}

@(private = "file", require_results)
trim_trailing_newlines :: proc "contextless" (s: string) -> string #no_bounds_check {
	end := len(s)
	for end > 0 && (s[end - 1] == '\n' || s[end - 1] == '\r') {
		end -= 1
	}
	return s[:end]
}

@(private = "file")
emit_fmt_diag :: proc(
	diags: ^diag.Diag_Bag,
	source_id: sp.Source_Id,
	code: diag.Diag_Code,
	tag: string,
	hint: string,
) {
	if diags == nil {
		return
	}
	diag.bag_push(diags, diag.Diagnostic{
		span      = sp.SPAN_EMPTY,
		source_id = source_id,
		code      = code,
		severity  = .Error,
		tag       = tag,
		hint      = hint,
	})
}
