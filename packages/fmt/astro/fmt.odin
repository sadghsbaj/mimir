#+vet explicit-allocators
package fmt_astro

import "core:mem"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import fmt_css "mimir_fmt:css"
import fhtml "mimir_fmt:html"
import ir "mimir_fmt:ir"
import fmt_js "mimir_fmt:js"
import fmt_order "mimir_fmt:order"
import astro "../../astro"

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
	Component,
	Fragment,
	Slot,
	Script_Block,
	Style_Block,
	Expression,
	Comment,
	Doctype,
	Bogus,
}

@(private = "file")
Inline_Token :: struct {
	word:                   string,
	tag_name:               string,
	node:                   astro.Node,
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

// Formats an Astro component (`.astro`) using `mimir_fmt:ir`, `mimir_fmt:html` whitespace
// sensitivity rules, and `packages/astro`.
// Delegates frontmatter (`--- ... ---`), `<script>`, and `<style>` cleanly via `embedded`,
// preserves `<pre>`, `<textarea>`, `is:raw`, and `<!-- mimir-fmt-ignore -->` subtrees verbatim,
// and enforces a strict 100% HTML comment preservation guard (`ir.DIAG_F_COMMENT_LOSS`).
// If `out_arena != nil`, allocates `res.output` in `out_arena`; otherwise allocates on `alloc`.
@(require_results)
format_astro :: proc(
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
			emit_fmt_diag(diags, source_id, ir.DIAG_F_OOM, "fmt.oom", "failed to initialize Astro formatter scratch arena")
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

	desc := source.Source_Descriptor{
		language    = .TypeScript,
		module_kind = .Module,
		host        = .Astro,
		extension   = .Astro,
		features    = {.TypeScript, .Embedded_Script},
	}
	sf, sf_err := source.from_string(source_id, "<astro>", src, desc)
	if sf_err != nil {
		emit_fmt_diag(diags, source_id, ir.DIAG_F_PARSE_ERROR, "fmt.source_too_large", "Astro input exceeds maximum supported source length")
		return ir.Format_Result{
			ok                   = false,
			skipped_syntax_error = true,
		}
	}

	parse_bag: diag.Diag_Bag
	parse_bag_ptr: ^diag.Diag_Bag = nil
	if diags != nil {
		if bag_err := diag.bag_init(&parse_bag, {}, scratch_alloc); bag_err != .None {
			emit_fmt_diag(diags, source_id, ir.DIAG_F_OOM, "fmt.oom", "failed to initialize Astro parse diagnostic bag")
			return ir.Format_Result{ok = false}
		}
		parse_bag_ptr = &parse_bag
	}

	// `parse_bag` is local and deep-cloned into `diags` before `active_scratch` is rolled back/destroyed.
	parse_scratch := (^arena.Arena)(rawptr(active_scratch))
	parse_res := astro.parse(parse_scratch, &sf, parse_bag_ptr, astro.ASTRO_OPTIONS_DEFAULT)
	if parse_res.oom_hit {
		if diags != nil && parse_bag_ptr != nil {
			_ = diag.bag_merge_cloned(diags, parse_bag_ptr)
		}
		emit_fmt_diag(diags, source_id, ir.DIAG_F_OOM, "fmt.oom", "arena exhausted while parsing Astro")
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
	comments_in := count_comments_in_node(doc)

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
		emit_fmt_diag(diags, source_id, ir.DIAG_F_DEPTH_LIMIT, "fmt.depth_limit", "Astro nesting depth exceeded formatter limit")
		return ir.Format_Result{
			comments_in  = comments_in,
			comments_out = b.comment_count,
			ok           = false,
		}
	}
	if b.oom_hit {
		emit_fmt_diag(diags, source_id, ir.DIAG_F_OOM, "fmt.oom", "arena exhausted while building Astro Doc-IR")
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
		emit_fmt_diag(diags, source_id, ir.DIAG_F_OOM, "fmt.oom", "failed to print Astro Doc-IR")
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
// Document & Frontmatter Emission
// =============================================================================

@(private = "file")
emit_document :: proc(f: ^Formatter, doc: ^astro.Document) {
	if doc == nil {
		return
	}

	fm := doc.frontmatter
	if fm == nil {
		emit_template_root_children(f, doc.children)
		return
	}

	// Split `doc.children` into comments/ws appearing before `---` and template children after `---`.
	split_idx := 0
	for split_idx < len(doc.children) {
		cspan := astro.node_span(doc.children[split_idx])
		if cspan != sp.SPAN_NONE && cspan.end <= fm.header.span.start {
			split_idx += 1
		} else {
			break
		}
	}
	pre_fm := doc.children[:split_idx]
	post_fm := doc.children[split_idx:]

	has_pre := has_non_ws_child(pre_fm)
	ignore_fm := false
	if has_pre {
		ignore_fm = emit_block_children(f, pre_fm, leading_hardline = false)
		ir.doc_hardline(f.b)
	}

	if ignore_fm {
		emit_verbatim_raw(f.b, span_slice(f.src, fm.header.span))
	} else {
		emit_frontmatter(f, fm)
	}

	if has_non_ws_child(post_fm) {
		ir.doc_empty_line(f.b)
		emit_template_root_children(f, post_fm)
	}
}

@(private = "file")
emit_template_root_children :: proc(f: ^Formatter, children: []astro.Node) {
	if len(children) == 0 || !has_non_ws_child(children) {
		return
	}
	if can_use_pure_block_children(f.src, children, container = .Block, is_doc_root = true, mode = f.opts.html_whitespace) {
		_ = emit_block_children(f, children, leading_hardline = false)
		return
	}

	tokens, _, _, _, _, ok := collect_inline_tokens(f, children)
	if !ok {
		f.b.oom_hit = true
		return
	}
	if len(tokens) == 0 {
		return
	}
	if f.opts.html_whitespace != .Strict {
		mark_component_breaks(tokens)
	}
	emit_inline_tokens(f, tokens, parent_in_prose = false)
}

@(private = "file")
emit_frontmatter :: proc(f: ^Formatter, fm: ^astro.Frontmatter) {
	b := f.b
	if fhtml.is_all_html_ws(fm.raw) {
		ir.doc_text(b, "---")
		ir.doc_hardline(b)
		ir.doc_text(b, "---")
		return
	}

	if f.embedded.proc_ != nil || f.import_order != nil {
		formatted: string
		ok: bool
		if f.embedded.proc_ != nil {
			formatted, ok = f.embedded.proc_(f.embedded.user_data, .TSX, fm.raw, f.opts, f.scratch)
		} else {
			tsx_desc := source.Source_Descriptor{
				language    = .TypeScript,
				module_kind = .Module,
				host        = .JSX,
				extension   = .TSX,
				features    = {.TypeScript, .JSX},
			}
			res := fmt_js.format_js(
				fm.raw,
				tsx_desc,
				f.opts,
				out_arena    = f.scratch,
				alloc        = arena.allocator(f.scratch),
				import_order = f.import_order,
			)
			formatted, ok = res.output, res.ok
		}
		if ok {
			trimmed := trim_edge_blank_lines(formatted)
			ir.doc_text(b, "---")
			ir.doc_hardline(b)
			if !fhtml.is_all_html_ws(trimmed) {
				fhtml.emit_indented_embedded_lines(b, trimmed, .TSX)
				ir.doc_hardline(b)
			}
			ir.doc_text(b, "---")
			return
		}
	}

	// Fallback: preserve frontmatter body verbatim without data loss.
	raw_trimmed := trim_edge_blank_lines(fm.raw)
	ir.doc_text(b, "---")
	ir.doc_hardline(b)
	if !fhtml.is_all_html_ws(raw_trimmed) {
		fhtml.emit_indented_embedded_lines(b, raw_trimmed, .TSX)
		ir.doc_hardline(b)
	}
	ir.doc_text(b, "---")
}

// =============================================================================
// Block Children Emission
// =============================================================================

@(private = "file", require_results)
astro_node_lint_directive :: proc "contextless" (node: astro.Node) -> ir.Lint_Directive_Kind {
	if cm, is_cm := node.(^astro.Comment); is_cm && cm != nil {
		return ir.classify_lint_directive(cm.raw)
	}
	if ex, is_ex := node.(^astro.Expression); is_ex && ex != nil {
		if ex.is_comment_only {
			return ir.classify_lint_directive(ex.raw)
		}
		if len(ex.implicit_children) == 1 {
			if cm, is_cm := ex.implicit_children[0].(^astro.Comment); is_cm && cm != nil {
				return ir.classify_lint_directive(cm.raw)
			}
		}
	}
	return .None
}

@(private = "file")
emit_block_children :: proc(f: ^Formatter, children: []astro.Node, leading_hardline: bool) -> (trailing_ignore: bool) {
	has_emitted := false
	prev_span := sp.SPAN_NONE
	ignore_next := false
	in_disable_line_row := false
	in_disable_next_line_row := false

	for child, ci in children {
		if f.depth_limit_hit || f.b.oom_hit {
			return false
		}
		if t, is_text := child.(^astro.Text); is_text && (t == nil || fhtml.is_all_html_ws(t.raw)) {
			continue
		}

		cur_span := astro.node_span(child)
		cur_dir := astro_node_lint_directive(child)
		same_line_as_prev := has_emitted && ir.count_newlines_between(f.src, prev_span.end, cur_span.start) == 0
		if !same_line_as_prev {
			in_disable_line_row = false
			in_disable_next_line_row = false
		}

		row_has_trailing_disable_line := false
		if same_line_as_prev && !in_disable_line_row && cur_dir != .Disable_Line {
			scan_end := cur_span.end
			for j := ci + 1; j < len(children); j += 1 {
				nc := children[j]
				if nt, is_t := nc.(^astro.Text); is_t && (nt == nil || fhtml.is_all_html_ws(nt.raw)) {
					continue
				}
				nspan := astro.node_span(nc)
				if ir.count_newlines_between(f.src, scan_end, nspan.start) > 0 {
					break
				}
				if astro_node_lint_directive(nc) == .Disable_Line {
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
		case ^astro.Doctype:
			if n != nil {
				emit_doctype(f, n)
				ignore_next = false
				has_emitted = true
				prev_span = cur_span
			}
		case ^astro.Comment:
			if n != nil {
				emit_comment(f, n)
				if ir.has_ignore_directive(n.raw) {
					ignore_next = true
				}
				has_emitted = true
				prev_span = cur_span
			}
		case ^astro.Element:
			if n != nil {
				if ignore_next {
					emit_verbatim_node(f, n)
					ignore_next = false
				} else {
					f.standalone_inline = true
					emit_element(f, n)
				}
				has_emitted = true
				prev_span = cur_span
			}
		case ^astro.Component:
			if n != nil {
				if ignore_next {
					emit_verbatim_node(f, n)
					ignore_next = false
				} else {
					f.standalone_inline = true
					emit_component(f, n)
				}
				has_emitted = true
				prev_span = cur_span
			}
		case ^astro.Fragment:
			if n != nil {
				if ignore_next {
					emit_verbatim_node(f, n)
					ignore_next = false
				} else {
					f.standalone_inline = true
					emit_fragment(f, n)
				}
				has_emitted = true
				prev_span = cur_span
			}
		case ^astro.Slot:
			if n != nil {
				if ignore_next {
					emit_verbatim_node(f, n)
					ignore_next = false
				} else {
					f.standalone_inline = true
					emit_slot(f, n)
				}
				has_emitted = true
				prev_span = cur_span
			}
		case ^astro.Script_Block:
			if n != nil {
				if ignore_next {
					emit_verbatim_node(f, n)
					ignore_next = false
				} else {
					emit_script_block(f, n)
				}
				has_emitted = true
				prev_span = cur_span
			}
		case ^astro.Style_Block:
			if n != nil {
				if ignore_next {
					emit_verbatim_node(f, n)
					ignore_next = false
				} else {
					emit_style_block(f, n)
				}
				has_emitted = true
				prev_span = cur_span
			}
		case ^astro.Expression:
			if n != nil {
				if ignore_next {
					emit_verbatim_node(f, n)
					ignore_next = false
				} else {
					emit_expression(f, n)
				}
				has_emitted = true
				prev_span = cur_span
			}
		case ^astro.Bogus:
			if n != nil {
				emit_verbatim_raw(f.b, n.raw)
				ignore_next = false
				has_emitted = true
				prev_span = cur_span
			}
		case ^astro.Text:
			if n != nil {
				emit_verbatim_raw(f.b, n.raw)
				ignore_next = false
				has_emitted = true
				prev_span = cur_span
			}
		}
	}

	return ignore_next
}

// =============================================================================
// Element, Component, Fragment & Slot Emission
// =============================================================================

@(private = "file")
emit_element :: proc(f: ^Formatter, elem: ^astro.Element) {
	if elem == nil || f.b.oom_hit {
		return
	}
	if f.depth >= MAX_FMT_DEPTH {
		f.depth_limit_hit = true
		return
	}
	f.depth += 1
	defer f.depth -= 1

	tag_out := elem.name_lower if elem.ns == .HTML else elem.name

	// 1. Self-closing elements (void HTML with `/>`, SVG `<path />`, Astro `<div />`).
	if elem.is_self_closing {
		emit_open_tag(f, tag_out, elem.attrs, self_closing = true)
		return
	}

	// 2. HTML5 / Astro void elements (`<br />`, `<img ... />`, `<input ... />`, `<meta ... />`, ...).
	if elem.ns == .HTML && (elem.is_void || fhtml.is_html_void_tag(elem.name_lower)) {
		emit_open_tag(f, tag_out, elem.attrs, self_closing = true)
		return
	}

	// 3. `is:raw` elements AND preformatted / raw HTML elements (`<pre>`, `<textarea>`, `<iframe>`, etc.):
	// Preserve inner content 100% verbatim.
	is_pre := elem.ns == .HTML && fhtml.classify_html_tag(elem.name_lower) == .Preformatted
	if elem.is_raw || is_pre {
		if elem.close_span == sp.SPAN_NONE {
			emit_verbatim_node(f, elem)
			return
		}
		emit_open_tag(f, tag_out, elem.attrs, self_closing = false)
		body_raw := span_slice(f.src, sp.from_bounds(elem.open_span.end, elem.close_span.start))
		if len(body_raw) > 0 {
			emit_verbatim_raw(f.b, body_raw)
		}
		mark_comments_in_nodes(f.b, elem.children)
		emit_close_tag(f.b, tag_out)
		return
	}

	mode := f.opts.html_whitespace
	parent_tag := elem.name_lower if elem.ns == .HTML else "div"
	e_sensitive := element_is_inner_ws_sensitive(elem, mode)
	if elem.ns != .HTML && e_sensitive {
		parent_tag = "span"
	}
	is_block := element_is_outer_block(elem, mode)
	container: Container_Kind = .Block if is_block else .Inline

	emit_container_with_children(
		f,
		tag_out,
		elem.attrs,
		elem.children,
		parent_tag = parent_tag,
		e_sensitive = e_sensitive,
		container = container,
	)
}

@(private = "file")
emit_component :: proc(f: ^Formatter, comp: ^astro.Component) {
	if comp == nil || f.b.oom_hit {
		return
	}
	if f.depth >= MAX_FMT_DEPTH {
		f.depth_limit_hit = true
		return
	}
	f.depth += 1
	defer f.depth -= 1

	if comp.is_self_closing {
		emit_open_tag(f, comp.name, comp.attrs, self_closing = true)
		return
	}

	if comp.is_raw {
		if comp.close_span == sp.SPAN_NONE {
			emit_verbatim_node(f, comp)
			return
		}
		emit_open_tag(f, comp.name, comp.attrs, self_closing = false)
		body_raw := span_slice(f.src, sp.from_bounds(comp.open_span.end, comp.close_span.start))
		if len(body_raw) > 0 {
			emit_verbatim_raw(f.b, body_raw)
		}
		mark_comments_in_nodes(f.b, comp.children)
		emit_close_tag(f.b, comp.name)
		return
	}

	mode := f.opts.html_whitespace
	e_sensitive := mode != .Ignore
	container: Container_Kind = .Block if mode == .Ignore else .Component
	emit_container_with_children(
		f,
		comp.name,
		comp.attrs,
		comp.children,
		parent_tag = "span",
		e_sensitive = e_sensitive,
		container = container,
	)
}

@(private = "file")
emit_slot :: proc(f: ^Formatter, sl: ^astro.Slot) {
	if sl == nil || f.b.oom_hit {
		return
	}
	if f.depth >= MAX_FMT_DEPTH {
		f.depth_limit_hit = true
		return
	}
	f.depth += 1
	defer f.depth -= 1

	if sl.is_self_closing {
		emit_open_tag(f, "slot", sl.attrs, self_closing = true)
		return
	}

	mode := f.opts.html_whitespace
	e_sensitive := mode != .Ignore
	container: Container_Kind = .Block if mode == .Ignore else .Component
	emit_container_with_children(
		f,
		"slot",
		sl.attrs,
		sl.children,
		parent_tag = "span",
		e_sensitive = e_sensitive,
		container = container,
	)
}

@(private = "file")
emit_fragment :: proc(f: ^Formatter, frag: ^astro.Fragment) {
	if frag == nil || f.b.oom_hit {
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

	if len(frag.children) == 0 {
		ir.doc_text(f.b, "<></>")
		return
	}

	mode := f.opts.html_whitespace
	e_sensitive := mode != .Ignore
	container: Container_Kind = .Block if mode == .Ignore else .Component

	if all_children_are_html_ws(frag.children) {
		ir.doc_text(f.b, "<>")
		if e_sensitive {
			ir.doc_space(f.b)
		}
		ir.doc_text(f.b, "</>")
		return
	}

	if can_use_pure_block_children(f.src, frag.children, container = container, is_doc_root = false, mode = mode) {
		ir.doc_text(f.b, "<>")
		ind := ir.doc_indent_begin(f.b)
		f.indent_level += 1
		_ = emit_block_children(f, frag.children, leading_hardline = true)
		f.indent_level -= 1
		ir.doc_indent_end(f.b, ind)
		ir.doc_hardline(f.b)
		ir.doc_text(f.b, "</>")
		return
	}

	tokens, lead_ws, lead_nl, trail_ws, trail_nl, ok := collect_inline_tokens(f, frag.children)
	if !ok {
		f.b.oom_hit = true
		return
	}
	if len(tokens) == 0 {
		ir.doc_text(f.b, "<>")
		if e_sensitive && (lead_ws || trail_ws) {
			ir.doc_space(f.b)
		}
		ir.doc_text(f.b, "</>")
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

	open_sep := fhtml.classify_inner_edge_sep(
		"span",
		e_sensitive,
		first_tok.tag_name,
		first_tok.is_outer_block,
		lead_ws,
		lead_nl,
		my_standalone,
		mode,
	)
	close_sep := fhtml.classify_inner_edge_sep(
		"span",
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

	if mode != .Strict && (container == .Block || (container == .Component && !hug_open && !hug_close && lead_nl && trail_nl)) {
		mark_component_breaks(tokens)
	}

	eg: ir.Doc_Group
	if (has_block_child || (has_lint_dir && (lead_nl || trail_nl))) && !hug_open && !hug_close {
		eg = ir.doc_hard_group_begin(f.b)
	} else {
		eg = ir.doc_group_begin(f.b)
	}

	ir.doc_text(f.b, "<>")
	ind := ir.doc_indent_begin(f.b)
	f.indent_level += 1
	if !hug_open {
		emit_edge_sep_cmd(f.b, open_sep)
	}

	emit_inline_tokens(f, tokens, child_parent_in_prose)

	f.indent_level -= 1
	ir.doc_indent_end(f.b, ind)
	if !hug_close {
		emit_edge_sep_cmd(f.b, close_sep)
	}
	ir.doc_text(f.b, "</>")
	ir.doc_group_end(f.b, eg)
}

@(private = "file")
emit_container_with_children :: proc(
	f: ^Formatter,
	tag_out: string,
	attrs: []astro.Attr_Item,
	children: []astro.Node,
	parent_tag: string,
	e_sensitive: bool,
	container: Container_Kind,
) {
	my_standalone := f.standalone_inline
	defer f.standalone_inline = my_standalone

	// 1. Empty element (zero children).
	if len(children) == 0 {
		emit_open_tag(f, tag_out, attrs, self_closing = false)
		emit_close_tag(f.b, tag_out)
		return
	}

	// 2. Whitespace-only body.
	if all_children_are_html_ws(children) {
		emit_open_tag(f, tag_out, attrs, self_closing = false)
		if e_sensitive {
			ir.doc_space(f.b)
		}
		emit_close_tag(f.b, tag_out)
		return
	}

	mode := f.opts.html_whitespace

	// 3. Regime 1: Pure block / structural children.
	if can_use_pure_block_children(f.src, children, container = container, is_doc_root = false, mode = mode) {
		emit_open_tag(f, tag_out, attrs, self_closing = false)
		ind := ir.doc_indent_begin(f.b)
		f.indent_level += 1
		_ = emit_block_children(f, children, leading_hardline = true)
		f.indent_level -= 1
		ir.doc_indent_end(f.b, ind)
		ir.doc_hardline(f.b)
		emit_close_tag(f.b, tag_out)
		return
	}

	// 4. Regime 2: Inline / mixed / whitespace-sensitive content with `doc_fill` & Bracket-Hugging.
	tokens, lead_ws, lead_nl, trail_ws, trail_nl, ok := collect_inline_tokens(f, children)
	if !ok {
		f.b.oom_hit = true
		return
	}
	if len(tokens) == 0 {
		emit_open_tag(f, tag_out, attrs, self_closing = false)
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

	open_sep := fhtml.classify_inner_edge_sep(
		parent_tag,
		e_sensitive,
		first_tok.tag_name,
		first_tok.is_outer_block,
		lead_ws,
		lead_nl,
		my_standalone,
		mode,
	)
	close_sep := fhtml.classify_inner_edge_sep(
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

	if mode != .Strict && (container == .Block || (container == .Component && !hug_open && !hug_close && lead_nl && trail_nl)) {
		mark_component_breaks(tokens)
	}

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
		if len(attrs) > 0 {
			ag := ir.doc_group_begin(f.b)
			for item in attrs {
				ir.doc_line(f.b)
				emit_attr_item(f, item)
			}
			ir.doc_group_end(f.b, ag)
		}
		if last_attr_is_line_tag_comment(attrs) {
			ir.doc_hardline(f.b)
		} else {
			ir.doc_softline(f.b)
		}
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
		emit_open_tag(f, tag_out, attrs, self_closing = false)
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
emit_edge_sep_cmd :: #force_inline proc "contextless" (b: ^ir.Doc_Builder, sep: fhtml.Inner_Edge_Sep) {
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
emit_script_block :: proc(f: ^Formatter, blk: ^astro.Script_Block) {
	if blk == nil || f.b.oom_hit {
		return
	}
	if .Self_Closing in blk.header.flags {
		emit_open_tag(f, "script", blk.attrs, self_closing = true)
		return
	}

	emit_open_tag(f, "script", blk.attrs, self_closing = false)
	if fhtml.is_all_html_ws(blk.raw) {
		emit_close_tag(f.b, "script")
		return
	}

	lang, should_format := detect_script_lang(blk)
	if should_format && _can_format_embedded(f, lang) {
		if emit_embedded_body(f, lang, blk.raw, "script") {
			return
		}
	}

	emit_verbatim_raw(f.b, blk.raw)
	emit_close_tag(f.b, "script")
}

@(private = "file")
emit_style_block :: proc(f: ^Formatter, blk: ^astro.Style_Block) {
	if blk == nil || f.b.oom_hit {
		return
	}
	if .Self_Closing in blk.header.flags {
		emit_open_tag(f, "style", blk.attrs, self_closing = true)
		return
	}

	emit_open_tag(f, "style", blk.attrs, self_closing = false)
	if fhtml.is_all_html_ws(blk.raw) {
		emit_close_tag(f.b, "style")
		return
	}

	if should_format_style_block(blk) && _can_format_embedded(f, .CSS) {
		if emit_embedded_body(f, .CSS, blk.raw, "style") {
			return
		}
	}

	emit_verbatim_raw(f.b, blk.raw)
	emit_close_tag(f.b, "style")
}

@(private = "file", require_results)
_can_format_embedded :: proc "contextless" (f: ^Formatter, lang: ir.Embedded_Lang) -> bool {
	if f.embedded.proc_ != nil {
		return true
	}
	if lang == .CSS && f.css_order != nil {
		return true
	}
	if (lang == .JS || lang == .TS) && f.import_order != nil {
		return true
	}
	return false
}

@(private = "file", require_results)
emit_embedded_body :: proc(
	f: ^Formatter,
	lang: ir.Embedded_Lang,
	raw_body: string,
	close_tag: string,
) -> bool {
	body_indent := f.indent_level + 1
	indent_cols := body_indent * u32(f.opts.indent_width)
	avail := i32(f.opts.line_width) - i32(indent_cols)
	sub_opts := f.opts
	sub_opts.line_width = u16(max(avail, i32(ir.MIN_LINE_WIDTH)))

	formatted: string
	ok: bool
	if f.embedded.proc_ != nil {
		formatted, ok = f.embedded.proc_(f.embedded.user_data, lang, raw_body, sub_opts, f.scratch)
	} else if lang == .CSS && f.css_order != nil {
		res := fmt_css.format_css(
			raw_body,
			sub_opts,
			out_arena = f.scratch,
			alloc     = arena.allocator(f.scratch),
			css_order = f.css_order,
		)
		formatted, ok = res.output, res.ok
	} else if (lang == .JS || lang == .TS) && f.import_order != nil {
		desc := source.Source_Descriptor{
			language    = .TypeScript if lang == .TS else .JavaScript,
			module_kind = .Module,
			extension   = .TS if lang == .TS else .JS,
			features    = {.TypeScript} if lang == .TS else {},
		}
		res := fmt_js.format_js(
			raw_body,
			desc,
			sub_opts,
			out_arena    = f.scratch,
			alloc        = arena.allocator(f.scratch),
			import_order = f.import_order,
		)
		formatted, ok = res.output, res.ok
	}
	if !ok {
		return false
	}

	trimmed := trim_edge_blank_lines(formatted)
	if fhtml.is_all_html_ws(trimmed) {
		emit_close_tag(f.b, close_tag)
		return true
	}

	ind := ir.doc_indent_begin(f.b)
	ir.doc_hardline(f.b)
	fhtml.emit_indented_embedded_lines(f.b, trimmed, lang)
	ir.doc_indent_end(f.b, ind)
	ir.doc_hardline(f.b)
	emit_close_tag(f.b, close_tag)
	return true
}

@(private = "file", require_results)
detect_script_lang :: proc "contextless" (blk: ^astro.Script_Block) -> (lang: ir.Embedded_Lang, ok: bool) {
	if blk == nil {
		return .JS, false
	}
	switch blk.script_kind {
	case .Raw, .Unknown:
		return .JS, false
	case .Json:
		return .JSON, true
	case .Processed_Module:
		return .TS, true
	case .Module_JS:
		if blk.is_inline_explicit {
			return .JS, true
		}
		return .TS, true
	case .Inline_JS:
		if blk.is_inline_explicit {
			return .JS, true
		}
		if blk.has_define_vars {
			return .TS, true
		}
		return .JS, true
	}
	return .JS, false
}

@(private = "file", require_results)
should_format_style_block :: proc "contextless" (blk: ^astro.Style_Block) -> bool {
	if blk == nil || blk.lang_is_dynamic {
		return false
	}
	if _, has_raw := astro.directive_get(blk.attrs, .Is_Raw); has_raw {
		return false
	}
	if len(blk.lang) > 0 && !ascii_eq_ignore_case(blk.lang, "css") {
		return false
	}
	if type_attr, has_type := astro.attr_get(blk.attrs, "type"); has_type {
		if type_attr.value_kind != .Quoted && type_attr.value_kind != .Unquoted {
			return false
		}
		tv := fhtml.trim_html_ws(type_attr.decoded_value)
		if len(tv) > 0 {
			semi := index_byte(tv, ';')
			mime := fhtml.trim_html_ws(tv[:semi]) if semi >= 0 else tv
			if !ascii_eq_ignore_case(mime, "text/css") {
				return false
			}
		}
	}
	return true
}

@(private = "file", require_results)
last_attr_is_line_tag_comment :: proc "contextless" (attrs: []astro.Attr_Item) -> bool {
	if len(attrs) == 0 {
		return false
	}
	if tc, ok := attrs[len(attrs) - 1].(^astro.Tag_Comment); ok && tc != nil && tc.is_line {
		return true
	}
	return false
}

// =============================================================================
// Inline Token Normalization & `doc_fill` Emission
// =============================================================================

@(private = "file", require_results)
collect_inline_tokens :: proc(
	f: ^Formatter,
	children: []astro.Node,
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
		case ^astro.Text:
			if n == nil || fhtml.is_all_html_ws(n.raw) {
				continue
			}
			pos := 0
			for {
				_, next_pos, found := fhtml.next_inline_word(n.raw, pos)
				if !found {
					break
				}
				tok_count += 1
				pos = next_pos
			}
		case ^astro.Element, ^astro.Component, ^astro.Fragment, ^astro.Slot,
		     ^astro.Script_Block, ^astro.Style_Block, ^astro.Expression,
		     ^astro.Comment, ^astro.Doctype, ^astro.Bogus:
			if astro.node_header(child) != nil {
				tok_count += 1
			}
		}
	}

	if tok_count == 0 {
		saw_ws := false
		saw_nl := false
		for child in children {
			if t, is_t := child.(^astro.Text); is_t && t != nil && len(t.raw) > 0 {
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
		case ^astro.Text:
			if n == nil || len(n.raw) == 0 {
				continue
			}
			if fhtml.is_all_html_ws(n.raw) {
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

			if fhtml.has_leading_html_ws(n.raw) {
				lead_end := 0
				for lead_end < len(n.raw) && fhtml.is_html_ws_byte(n.raw[lead_end]) {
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
				w, next_pos, found := fhtml.next_inline_word(n.raw, pos)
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

			if fhtml.has_trailing_html_ws(n.raw) {
				pending_ws = true
				trail_start := len(n.raw)
				for trail_start > 0 && fhtml.is_html_ws_byte(n.raw[trail_start - 1]) {
					trail_start -= 1
				}
				pending_nl_count = count_newlines_in_str(n.raw[trail_start:])
			}

		case ^astro.Element:
			if n == nil {
				continue
			}
			is_blk := element_is_outer_block(n, mode)
			tname := n.name_lower if n.ns == .HTML else ("div" if is_blk else "span")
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

		case ^astro.Component:
			if n == nil {
				continue
			}
			is_blk := mode == .Ignore
			out[idx] = Inline_Token{
				tag_name        = "div" if is_blk else "span",
				node            = n,
				span            = n.header.span,
				kind            = .Component,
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

		case ^astro.Fragment:
			if n == nil {
				continue
			}
			is_blk := mode == .Ignore
			out[idx] = Inline_Token{
				tag_name        = "div" if is_blk else "span",
				node            = n,
				span            = n.header.span,
				kind            = .Fragment,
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

		case ^astro.Slot:
			if n == nil {
				continue
			}
			is_blk := mode == .Ignore
			out[idx] = Inline_Token{
				tag_name        = "div" if is_blk else "span",
				node            = n,
				span            = n.header.span,
				kind            = .Slot,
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

		case ^astro.Script_Block:
			if n == nil {
				continue
			}
			is_blk := mode != .Strict
			out[idx] = Inline_Token{
				tag_name        = "script",
				node            = n,
				span            = n.header.span,
				kind            = .Script_Block,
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

		case ^astro.Style_Block:
			if n == nil {
				continue
			}
			is_blk := mode != .Strict
			out[idx] = Inline_Token{
				tag_name        = "style",
				node            = n,
				span            = n.header.span,
				kind            = .Style_Block,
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

		case ^astro.Expression:
			if n == nil {
				continue
			}
			expr_lint_dir: ir.Lint_Directive_Kind = .None
			if n.is_comment_only {
				expr_lint_dir = ir.classify_lint_directive(n.raw)
			} else if len(n.implicit_children) == 1 {
				if cm, is_cm := n.implicit_children[0].(^astro.Comment); is_cm && cm != nil {
					expr_lint_dir = ir.classify_lint_directive(cm.raw)
				}
			}
			out[idx] = Inline_Token{
				tag_name        = "",
				node            = n,
				span            = n.header.span,
				kind            = .Expression,
				lint_directive  = expr_lint_dir,
				ws_before       = pending_ws,
				newline_before  = pending_nl_count >= 1,
				blank_before    = pending_nl_count >= 2,
				ignore_verbatim = ignore_next,
			}
			idx += 1
			ignore_next = false
			pending_ws = false
			pending_nl_count = 0

		case ^astro.Comment:
			if n == nil {
				continue
			}
			out[idx] = Inline_Token{
				tag_name       = "",
				node           = n,
				span           = n.header.span,
				kind           = .Comment,
				lint_directive = ir.classify_lint_directive(n.raw),
				ws_before      = pending_ws,
				newline_before = pending_nl_count >= 1,
				blank_before   = pending_nl_count >= 2,
			}
			idx += 1
			if ir.has_ignore_directive(n.raw) {
				ignore_next = true
			}
			pending_ws = false
			pending_nl_count = 0

		case ^astro.Doctype:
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

		case ^astro.Bogus:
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

// Marks sibling line breaks around components in non-prose inline segments of block containers:
// - Adjacent components separated by any HTML whitespace (`<A /> <B />` or `<A />\n<B />`) ALWAYS break.
// - A component separated by a newline from a non-prose sibling preserves the line break.
// Never invents whitespace (`ws_before == false`), never breaks prose runs containing `Word` tokens,
// and respects lint-directive `keep_with_prev_on_line` rows.
@(private = "file")
mark_component_breaks :: proc "contextless" (tokens: []Inline_Token) {
	n := len(tokens)
	i := 0
	for i < n {
		if tokens[i].is_outer_block {
			i += 1
			continue
		}

		seg_start := i
		seg_end := i + 1
		has_word := tokens[i].kind == .Word
		for seg_end < n && !tokens[seg_end].is_outer_block {
			if tokens[seg_end].blank_before && tokens[seg_end].kind != .Word && tokens[seg_end - 1].kind != .Word {
				break
			}
			if tokens[seg_end].kind == .Word {
				has_word = true
			}
			seg_end += 1
		}

		if !has_word && seg_end - seg_start >= 2 {
			for k in seg_start + 1 ..< seg_end {
				cur := &tokens[k]
				prev := &tokens[k - 1]
				if cur.keep_with_prev_on_line || !cur.ws_before {
					continue
				}
				prev_comp := prev.kind == .Component
				cur_comp := cur.kind == .Component
				if prev_comp && cur_comp {
					cur.force_break_before = true
				} else if (prev_comp || cur_comp) && cur.newline_before {
					cur.force_break_before = true
				}
			}
		}

		i = seg_end
	}
}

@(private = "file", require_results)
is_inline_prose_tok :: #force_inline proc "contextless" (kind: Inline_Tok_Kind) -> bool {
	switch kind {
	case .Word, .Expression, .Bogus:
		return true
	case .Element, .Component, .Fragment, .Slot, .Script_Block, .Style_Block, .Comment, .Doctype:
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

	// Single token fast path.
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

		// Glue adjacent tokens across dangling whitespace-sensitive boundaries.
		k := j + 1
		for k < m {
			left := &run[k - 1]
			right := &run[k]
			if !fhtml.is_dangling_ws_sensitive_boundary(left.tag_name, right.tag_name, right.ws_before, mode) {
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
		if elem, ok := tok.node.(^astro.Element); ok && elem != nil {
			if tok.ignore_verbatim {
				emit_verbatim_node(f, elem)
			} else {
				emit_element(f, elem)
			}
		}
	case .Component:
		if comp, ok := tok.node.(^astro.Component); ok && comp != nil {
			if tok.ignore_verbatim {
				emit_verbatim_node(f, comp)
			} else {
				emit_component(f, comp)
			}
		}
	case .Fragment:
		if frag, ok := tok.node.(^astro.Fragment); ok && frag != nil {
			if tok.ignore_verbatim {
				emit_verbatim_node(f, frag)
			} else {
				emit_fragment(f, frag)
			}
		}
	case .Slot:
		if sl, ok := tok.node.(^astro.Slot); ok && sl != nil {
			if tok.ignore_verbatim {
				emit_verbatim_node(f, sl)
			} else {
				emit_slot(f, sl)
			}
		}
	case .Script_Block:
		if sb, ok := tok.node.(^astro.Script_Block); ok && sb != nil {
			if tok.ignore_verbatim {
				emit_verbatim_node(f, sb)
			} else {
				emit_script_block(f, sb)
			}
		}
	case .Style_Block:
		if stb, ok := tok.node.(^astro.Style_Block); ok && stb != nil {
			if tok.ignore_verbatim {
				emit_verbatim_node(f, stb)
			} else {
				emit_style_block(f, stb)
			}
		}
	case .Expression:
		if ex, ok := tok.node.(^astro.Expression); ok && ex != nil {
			if tok.ignore_verbatim {
				emit_verbatim_node(f, ex)
			} else {
				emit_expression(f, ex)
			}
		}
	case .Comment:
		if cm, ok := tok.node.(^astro.Comment); ok && cm != nil {
			emit_comment(f, cm)
		}
	case .Doctype:
		if dt, ok := tok.node.(^astro.Doctype); ok && dt != nil {
			emit_doctype(f, dt)
		}
	case .Bogus:
		if bg, ok := tok.node.(^astro.Bogus); ok && bg != nil {
			emit_verbatim_raw(f.b, bg.raw)
		}
	}
}

// =============================================================================
// Tag, Attribute, Directive, Expression, DOCTYPE & Comment Emission
// =============================================================================

@(private = "file")
emit_open_tag :: proc(f: ^Formatter, tag_out: string, attrs: []astro.Attr_Item, self_closing: bool) {
	b := f.b
	if len(attrs) == 0 {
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
	for item in attrs {
		ir.doc_line(b)
		emit_attr_item(f, item)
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
emit_attr_item :: proc(f: ^Formatter, item: astro.Attr_Item) {
	b := f.b
	switch it in item {
	case ^astro.Attribute:
		if it == nil {
			return
		}
		ir.doc_text(b, it.name)
		emit_attr_value(f, it.value_kind, it.raw_value, it.quote)
		if it.expr != nil {
			mark_comments_in_attr_item(f.b, item)
		}

	case ^astro.Directive:
		if it == nil {
			return
		}
		ir.doc_text(b, it.full_name)
		emit_attr_value(f, it.value_kind, it.raw_value, it.quote)
		if it.expr != nil {
			mark_comments_in_attr_item(f.b, item)
		}

	case ^astro.Spread_Attribute:
		if it == nil {
			return
		}
		raw_full := span_slice(f.src, it.span)
		if len(raw_full) >= 5 && raw_full[0] == '{' && raw_full[len(raw_full) - 1] == '}' &&
		   !contains_newline(raw_full) && !contains_str(raw_full, "/*") && !contains_str(raw_full, "//") {
			inner := fhtml.trim_html_ws(raw_full[1:len(raw_full) - 1])
			if len(inner) >= 3 && inner[0] == '.' && inner[1] == '.' && inner[2] == '.' {
				expr_part := fhtml.trim_html_ws(inner[3:])
				ir.doc_text(b, "{...")
				ir.doc_text(b, expr_part)
				ir.doc_text(b, "}")
			} else {
				ir.doc_text(b, raw_full)
			}
		} else {
			emit_verbatim_raw(b, raw_full)
		}
		if it.expr != nil {
			mark_comments_in_attr_item(f.b, item)
		}

	case ^astro.Shorthand_Attribute:
		if it == nil {
			return
		}
		raw_full := span_slice(f.src, it.span)
		if !contains_newline(raw_full) && !contains_str(raw_full, "/*") && !contains_str(raw_full, "//") {
			ir.doc_text(b, "{")
			ir.doc_text(b, it.name)
			ir.doc_text(b, "}")
		} else {
			emit_verbatim_raw(b, raw_full)
		}

	case ^astro.Tag_Comment:
		if it == nil {
			return
		}
		raw_full := span_slice(f.src, it.span)
		emit_verbatim_raw(b, raw_full)
		// Bare `//` tag comment MUST force the enclosing opening-tag group to break so the
		// next attribute or `>` is never swallowed into the line comment.
		if it.is_line && len(raw_full) > 0 && raw_full[0] == '/' {
			ir.doc_expand_parent(b)
		}
	}
}

@(private = "file")
emit_attr_value :: proc "contextless" (f: ^Formatter, kind: astro.Attr_Value_Kind, raw_val: string, quote: u8) {
	b := f.b
	switch kind {
	case .Boolean:
		return
	case .Quoted:
		ir.doc_text(b, "=")
		emit_quoted_attr_value(b, raw_val, quote)
	case .Unquoted:
		ir.doc_text(b, "=")
		emit_quoted_attr_value(b, raw_val, '"')
	case .Expression:
		ir.doc_text(b, "={")
		if contains_newline(raw_val) {
			emit_verbatim_raw(b, raw_val)
		} else {
			ir.doc_text(b, fhtml.trim_html_ws(raw_val))
		}
		ir.doc_text(b, "}")
	case .Template_Literal:
		// `raw_val` already includes surrounding backticks `` `...` ``.
		ir.doc_text(b, "=")
		if contains_newline(raw_val) {
			emit_verbatim_raw(b, raw_val)
		} else {
			ir.doc_text(b, raw_val)
		}
	}
}

@(private = "file")
emit_quoted_attr_value :: proc "contextless" (b: ^ir.Doc_Builder, raw_val: string, orig_quote: u8) {
	has_dbl := contains_byte(raw_val, '"')
	has_sgl := contains_byte(raw_val, '\'')

	quote := "\""
	quote_byte: u8 = '"'
	if has_dbl && !has_sgl {
		quote = "'"
		quote_byte = '\''
	} else if has_dbl && has_sgl && orig_quote == '\'' {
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
emit_expression :: proc(f: ^Formatter, expr: ^astro.Expression) {
	if expr == nil {
		return
	}
	b := f.b
	if expr.is_empty {
		ir.doc_text(b, "{}")
		return
	}

	// Preserve implicit markup/comment expressions (`{<!-- c -->}`) and multiline expressions verbatim.
	if len(expr.implicit_children) > 0 || expr.is_comment_only || contains_newline(expr.raw) {
		emit_verbatim_raw(b, span_slice(f.src, expr.header.span))
		mark_comments_in_node(b, expr)
		return
	}

	trimmed := fhtml.trim_html_ws(expr.raw)
	ir.doc_text(b, "{")
	ir.doc_text(b, trimmed)
	ir.doc_text(b, "}")
	mark_comments_in_node(b, expr)
}

@(private = "file")
emit_doctype :: proc "contextless" (f: ^Formatter, dt: ^astro.Doctype) {
	if ascii_eq_ignore_case(dt.name, "html") && is_simple_html5_doctype(dt.raw) {
		ir.doc_text(f.b, "<!DOCTYPE html>")
		return
	}
	emit_verbatim_raw(f.b, dt.raw)
}

@(private = "file")
emit_comment :: #force_inline proc "contextless" (f: ^Formatter, cm: ^astro.Comment) {
	ir.doc_comment_marker(f.b)
	emit_verbatim_raw(f.b, span_slice(f.src, cm.header.span))
}

@(private = "file")
emit_verbatim_node :: proc(f: ^Formatter, node: astro.Node) {
	emit_verbatim_raw(f.b, span_slice(f.src, astro.node_span(node)))
	mark_comments_in_node(f.b, node)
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
// Classification, Pure-Block Decision, Comment Guard & Utilities
// =============================================================================

@(private = "file", require_results)
element_is_inner_ws_sensitive :: proc "contextless" (elem: ^astro.Element, mode: ir.Html_Whitespace_Mode) -> bool {
	if elem.ns != .HTML {
		if mode == .Strict {
			return true
		}
		if mode == .Ignore {
			return false
		}
		if elem.ns == .SVG && (elem.name_lower == "text" || elem.name_lower == "tspan") {
			return true
		}
		return false
	}
	return fhtml.is_whitespace_sensitive_tag(elem.name_lower, mode)
}

@(private = "file", require_results)
element_is_outer_block :: proc "contextless" (elem: ^astro.Element, mode: ir.Html_Whitespace_Mode) -> bool {
	if elem.ns != .HTML {
		if mode == .Strict {
			return false
		}
		if mode == .Ignore {
			return true
		}
		if elem.ns == .SVG && (elem.name_lower == "tspan" || elem.name_lower == "textpath") {
			return false
		}
		return true
	}
	return fhtml.is_outer_block_tag(elem.name_lower, mode)
}

@(private = "file")
Container_Kind :: enum u8 {
	Block = 0,
	Component,
	Inline,
}

@(private = "file", require_results)
has_html_ws_between :: proc "contextless" (src: string, start_off: u32, end_off: u32) -> bool #no_bounds_check {
	if start_off >= end_off || int(end_off) > len(src) {
		return false
	}
	for i in int(start_off) ..< int(end_off) {
		if fhtml.is_html_ws_byte(src[i]) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
can_use_pure_block_children :: proc "contextless" (
	src: string,
	children: []astro.Node,
	container: Container_Kind,
	is_doc_root: bool,
	mode: ir.Html_Whitespace_Mode,
) -> bool {
	if mode == .Strict {
		if !is_doc_root {
			return false
		}
		has_non_ws := false
		for child in children {
			#partial switch n in child {
			case ^astro.Text:
				if n != nil && !fhtml.is_all_html_ws(n.raw) {
					return false
				}
			case ^astro.Element:
				if n == nil || (n.name_lower != "html" && n.name_lower != "head" && n.name_lower != "body") {
					return false
				}
				has_non_ws = true
			case ^astro.Doctype, ^astro.Comment, ^astro.Script_Block, ^astro.Style_Block:
				has_non_ws = true
			case:
				return false
			}
		}
		return has_non_ws
	}

	has_non_ws := false
	first_non_ws_idx := -1
	last_non_ws_idx := -1
	for child, i in children {
		if t, is_t := child.(^astro.Text); is_t && (t == nil || fhtml.is_all_html_ws(t.raw)) {
			continue
		}
		if first_non_ws_idx < 0 {
			first_non_ws_idx = i
		}
		last_non_ws_idx = i
	}
	if first_non_ws_idx < 0 {
		return false
	}

	lead_ws := false
	if first_non_ws_idx > 0 {
		if t, is_t := children[0].(^astro.Text); is_t && t != nil && len(t.raw) > 0 {
			lead_ws = true
		}
	}
	trail_ws := false
	if last_non_ws_idx + 1 < len(children) {
		if t, is_t := children[len(children) - 1].(^astro.Text); is_t && t != nil && len(t.raw) > 0 {
			trail_ws = true
		}
	}

	prev_non_ws_is_block := true
	prev_is_comment := false
	prev_span := sp.SPAN_NONE

	for child, i in children {
		if t, is_t := child.(^astro.Text); is_t {
			if t != nil && !fhtml.is_all_html_ws(t.raw) {
				return false
			}
			continue
		}

		cur_is_block := false
		cur_is_structural := false
		cur_is_comment := false
		#partial switch n in child {
		case ^astro.Element:
			if n == nil {
				continue
			}
			cur_is_block = element_is_outer_block(n, mode)
			cur_is_structural = cur_is_block
		case ^astro.Doctype, ^astro.Script_Block, ^astro.Style_Block:
			cur_is_block = true
			cur_is_structural = true
		case ^astro.Comment:
			cur_is_comment = true
			cur_is_block = prev_non_ws_is_block
			cur_is_structural = true
		case ^astro.Component, ^astro.Fragment, ^astro.Slot:
			cur_is_block = mode == .Ignore
			cur_is_structural = true
		case:
			// `Expression`, `Bogus` stay in inline/fill regime so inline whitespace is preserved.
			return false
		}

		if !cur_is_structural {
			return false
		}

		// Inline / inline-block HTML elements (`<span>`, `<button>`, etc.) never stack components
		// as pure block children in `.Css` mode.
		if mode == .Css && container == .Inline && !cur_is_block {
			return false
		}

		// If the parent is a component/fragment/slot (e.g. `<Layout>`, `<>`, `<slot>`) in `.Css` mode,
		// avoid introducing edge whitespace next to non-block children where none existed in source.
		if mode == .Css && container == .Component && !cur_is_block {
			if i == first_non_ws_idx && !lead_ws {
				return false
			}
			if i == last_non_ws_idx && !trail_ws {
				return false
			}
		}

		cur_span := astro.node_span(child)

		// Between two adjacent non-block structural nodes (or comments adjacent to them) in `.Css` mode,
		// require existing HTML whitespace in source so `<Card /><Card />` or `<Card /><!-- c --><Card />`
		// never gains browser-visible whitespace, while `<Card /> <Card />` and `<Card />\n<Card />`
		// stack cleanly on separate lines.
		if has_non_ws && mode == .Css && ((!prev_non_ws_is_block && (!cur_is_block || cur_is_comment)) || (prev_is_comment && !cur_is_block)) {
			if !has_html_ws_between(src, prev_span.end, cur_span.start) {
				return false
			}
		}

		has_non_ws = true
		if !cur_is_comment {
			prev_non_ws_is_block = cur_is_block
		}
		prev_is_comment = cur_is_comment
		prev_span = cur_span
	}

	return has_non_ws
}

@(private = "file", require_results)
has_non_ws_child :: proc "contextless" (children: []astro.Node) -> bool {
	for child in children {
		t, is_t := child.(^astro.Text)
		if !is_t {
			if astro.node_header(child) != nil {
				return true
			}
			continue
		}
		if t != nil && !fhtml.is_all_html_ws(t.raw) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
all_children_are_html_ws :: proc "contextless" (children: []astro.Node) -> bool {
	for child in children {
		t, is_t := child.(^astro.Text)
		if !is_t || t == nil || !fhtml.is_all_html_ws(t.raw) {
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
		"formatted Astro comment count does not match input comment count",
	)
	return false
}

@(private = "file", require_results)
count_comments_in_node :: proc(node: astro.Node) -> u32 {
	if node == nil || astro.node_header(node) == nil {
		return 0
	}
	count: u32 = 0
	v := astro.Visitor{
		user_data = &count,
		enter = proc(v: ^astro.Visitor, n: astro.Node, depth: u32) -> astro.Walk_Action {
			_ = depth
			if cm, ok := n.(^astro.Comment); ok && cm != nil {
				c := (^u32)(v.user_data)
				c^ += 1
			}
			return .Continue
		},
	}
	_ = astro.walk_node(node, &v)
	return count
}

@(private = "file")
mark_comments_in_node :: proc(b: ^ir.Doc_Builder, node: astro.Node) {
	n := count_comments_in_node(node)
	for _ in 0 ..< n {
		ir.doc_comment_marker(b)
	}
}

@(private = "file")
mark_comments_in_nodes :: proc(b: ^ir.Doc_Builder, nodes: []astro.Node) {
	for child in nodes {
		mark_comments_in_node(b, child)
	}
}

@(private = "file")
mark_comments_in_attr_item :: proc(b: ^ir.Doc_Builder, item: astro.Attr_Item) {
	// Wrap single attr item in a tiny dummy node to reuse `astro.walk_node` for any Host_Expr comments.
	arr := [1]astro.Attr_Item{item}
	dummy := astro.Element{
		header = astro.Node_Header{kind = .Element},
		attrs  = arr[:],
	}
	mark_comments_in_node(b, &dummy)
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
contains_str :: proc "contextless" (s, needle: string) -> bool #no_bounds_check {
	n := len(s)
	m := len(needle)
	if m == 0 {
		return true
	}
	if n < m {
		return false
	}
	limit := n - m
	first := needle[0]
	for i := 0; i <= limit; i += 1 {
		if s[i] != first {
			continue
		}
		matched := true
		for j in 1 ..< m {
			if s[i + j] != needle[j] {
				matched = false
				break
			}
		}
		if matched {
			return true
		}
	}
	return false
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

// Strips leading and trailing blank lines (preserving indentation of the first non-blank line).
@(private = "file", require_results)
trim_edge_blank_lines :: proc "contextless" (s: string) -> string #no_bounds_check {
	n := len(s)
	start := 0
	for start < n {
		line_end := start
		for line_end < n && (s[line_end] == ' ' || s[line_end] == '\t' || s[line_end] == '\r') {
			line_end += 1
		}
		if line_end < n && s[line_end] == '\n' {
			start = line_end + 1
			continue
		}
		if line_end == n {
			return ""
		}
		break
	}

	end := n
	for end > start {
		c := s[end - 1]
		if c == '\n' || c == '\r' {
			end -= 1
			continue
		}
		// Strip a trailing whitespace-only line after the last newline.
		scan := end
		for scan > start && (s[scan - 1] == ' ' || s[scan - 1] == '\t') {
			scan -= 1
		}
		if scan > start && (s[scan - 1] == '\n' || s[scan - 1] == '\r') {
			end = scan - 1
			continue
		}
		break
	}
	return s[start:end]
}

@(private = "file", require_results)
ascii_eq_ignore_case :: proc "contextless" (a, b: string) -> bool #no_bounds_check {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		ca := a[i]
		cb := b[i]
		if ca >= 'A' && ca <= 'Z' {
			ca += 'a' - 'A'
		}
		if cb >= 'A' && cb <= 'Z' {
			cb += 'a' - 'A'
		}
		if ca != cb {
			return false
		}
	}
	return true
}

// Returns true iff `raw` is a simple `<!DOCTYPE html>` (no PUBLIC/SYSTEM/extra tokens).
@(private = "file", require_results)
is_simple_html5_doctype :: proc "contextless" (raw: string) -> bool #no_bounds_check {
	n := len(raw)
	if n < 15 || raw[0] != '<' || raw[1] != '!' || raw[n - 1] != '>' {
		return false
	}
	// Skip `<!doctype`
	i := 9
	for i < n - 1 && fhtml.is_html_ws_byte(raw[i]) {
		i += 1
	}
	// Expect `html`
	if i + 4 > n - 1 || !ascii_eq_ignore_case(raw[i:i + 4], "html") {
		return false
	}
	i += 4
	for i < n - 1 {
		if !fhtml.is_html_ws_byte(raw[i]) {
			return false
		}
		i += 1
	}
	return true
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
