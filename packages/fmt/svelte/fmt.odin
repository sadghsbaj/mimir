#+vet explicit-allocators
package fmt_svelte

import "base:intrinsics"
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
import html "../../html"
import svelte "../../svelte"

@(private = "file")
MAX_FMT_DEPTH :: u32(512)

@(private = "file")
INLINE_TOK_SCRATCH_CAP :: 128

@(private = "file")
Inline_Tok_Scratch :: struct {
	data: [^]Inline_Token,
	len:  int,
	cap:  int,
}

@(private = "file")
Formatter :: struct {
	b:                 ^ir.Doc_Builder,
	scratch:           ^arena.Arena,
	css_order:         ^fmt_order.Css_Order_Config,
	import_order:      ^fmt_js.Import_Order_Config,
	src:               string,
	opts:              ir.Format_Options,
	embedded:          ir.Embedded_Hook,
	tok_scratch:       Inline_Tok_Scratch,
	depth:             u32,
	indent_level:      u32,
	is_ts:             bool,
	at_line_start:     bool,
	standalone_inline: bool,
	depth_limit_hit:   bool,
}

@(private = "file")
Inline_Tok_Kind :: enum u8 {
	Word = 0,
	Element,
	Component,
	Svelte_Element,
	Slot_Element,
	Comment,
	Expression,
	Html_Tag,
	Const_Tag,
	Let_Tag,
	Render_Tag,
	Debug_Tag,
	If_Block,
	Each_Block,
	Await_Block,
	Key_Block,
	Snippet_Block,
	Bogus,
}

@(private = "file")
Inline_Token :: struct {
	word:                   string,
	tag_name:               string,
	node:                   svelte.Node,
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

@(private = "file")
Top_Section_Kind :: enum u8 {
	None = 0,
	Script,
	Style,
	Template,
}

// Formats a Svelte 5 Single File Component using `mimir_fmt:ir`, `mimir_fmt:html` whitespace
// sensitivity rules, and `packages/svelte`. Delegates `<script>`, `<style>`, and `{expr}` cleanly
// via `embedded` (`ir.Embedded_Hook`), falling back safely to verbatim preservation when nil or `!ok`.
// If `out_arena != nil`, allocates `res.output` in `out_arena`; otherwise allocates on `alloc`.
@(require_results)
format_svelte :: proc(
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
			reserve_size = max(uint(len(src)) * 32, 2 * 1024 * 1024),
			commit_size  = 64 * 1024,
		}); init_err != nil {
			emit_fmt_diag(diags, source_id, ir.DIAG_F_OOM, "fmt.oom", "failed to initialize Svelte formatter scratch arena")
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

	sf, sf_err := source.from_string(source_id, "<svelte>", src, source.Source_Descriptor{
		language    = .JavaScript,
		module_kind = .Module,
		host        = .Svelte,
		extension   = .Svelte,
		features    = {.Embedded_Script, .Svelte_Runes},
	})
	if sf_err != nil {
		emit_fmt_diag(diags, source_id, ir.DIAG_F_PARSE_ERROR, "fmt.source_too_large", "Svelte input exceeds maximum supported source length")
		return ir.Format_Result{
			ok                   = false,
			skipped_syntax_error = true,
		}
	}

	parse_bag: diag.Diag_Bag
	parse_bag_ptr: ^diag.Diag_Bag = nil
	if diags != nil {
		if bag_err := diag.bag_init(&parse_bag, {}, scratch_alloc); bag_err != .None {
			emit_fmt_diag(diags, source_id, ir.DIAG_F_OOM, "fmt.oom", "failed to initialize Svelte parse diagnostic bag")
			return ir.Format_Result{ok = false}
		}
		parse_bag_ptr = &parse_bag
	}

	// `parse_bag` is local and deep-cloned into `diags` before `active_scratch` is rolled back/destroyed.
	parse_scratch := (^arena.Arena)(rawptr(active_scratch))
	parse_res := svelte.parse(parse_scratch, &sf, parse_bag_ptr, svelte.SVELTE_OPTIONS_DEFAULT)
	if parse_res.oom_hit {
		if diags != nil && parse_bag_ptr != nil {
			_ = diag.bag_merge_cloned(diags, parse_bag_ptr)
		}
		emit_fmt_diag(diags, source_id, ir.DIAG_F_OOM, "fmt.oom", "arena exhausted while parsing Svelte document")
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

	initial_cap := u32(max(256, int(doc.node_count) * 8))
	b: ir.Doc_Builder
	if !ir.doc_builder_init(&b, active_scratch, initial_cap) {
		emit_fmt_diag(diags, source_id, ir.DIAG_F_OOM, "fmt.oom", "failed to initialize Doc-IR builder")
		return ir.Format_Result{ok = false}
	}

	tok_buf: [INLINE_TOK_SCRATCH_CAP]Inline_Token = ---
	f := Formatter{
		b            = &b,
		scratch      = active_scratch,
		css_order    = css_order,
		import_order = import_order,
		src          = src,
		opts         = eff_opts,
		embedded     = embedded,
		tok_scratch  = Inline_Tok_Scratch{
			data = raw_data(tok_buf[:]),
			len  = 0,
			cap  = INLINE_TOK_SCRATCH_CAP,
		},
		is_ts         = doc.is_ts,
		at_line_start = true,
	}
	emit_document(&f, doc)

	if f.depth_limit_hit {
		emit_fmt_diag(diags, source_id, ir.DIAG_F_DEPTH_LIMIT, "fmt.depth_limit", "Svelte nesting depth exceeded formatter limit")
		return ir.Format_Result{
			comments_in  = comments_in,
			comments_out = b.comment_count,
			ok           = false,
		}
	}
	if b.oom_hit {
		emit_fmt_diag(diags, source_id, ir.DIAG_F_OOM, "fmt.oom", "arena exhausted while building Svelte Doc-IR")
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
		emit_fmt_diag(diags, source_id, ir.DIAG_F_OOM, "fmt.oom", "failed to print Svelte Doc-IR")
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
// Top-Level SFC Document Ordering & Section Separation
// =============================================================================

@(private = "file")
emit_document :: proc(f: ^Formatter, doc: ^svelte.Document) {
	if doc == nil {
		return
	}

	ordered, ok := collect_top_level_nodes(f, doc)
	if !ok {
		f.b.oom_hit = true
		return
	}
	if len(ordered) == 0 {
		return
	}

	n := len(ordered)
	i := 0
	prev_section := Top_Section_Kind.None
	prev_span := sp.SPAN_NONE

	for i < n {
		if f.depth_limit_hit || f.b.oom_hit {
			return
		}

		// Skip whitespace-only text nodes between top-level sections.
		if is_ws_only_text(ordered[i]) {
			i += 1
			continue
		}

		// Check whether `ordered[i]` starts a `<script>` or `<style>` section
		// (possibly preceded by attached leading comments with no blank line between them).
		if blk_idx, has_blk := find_attached_top_block(f.src, ordered, i); has_blk {
			sec_kind: Top_Section_Kind = .Style
			if _, is_sc := ordered[blk_idx].(^svelte.Script_Block); is_sc {
				sec_kind = .Script
			}

			first_span := svelte.node_span(ordered[i])
			if prev_section != .None {
				// Always separate top-level `<script>`, template, and `<style>` with a blank line.
				ir.doc_empty_line(f.b)
			}

			ignore_blk := false
			last_c_span := sp.SPAN_NONE
			for ci := i; ci < blk_idx; ci += 1 {
				if is_ws_only_text(ordered[ci]) {
					continue
				}
				if cm, is_cm := ordered[ci].(^svelte.Comment); is_cm && cm != nil {
					if last_c_span != sp.SPAN_NONE {
						if ir.has_blank_line_between(f.src, last_c_span.end, cm.header.span.start) {
							ir.doc_empty_line(f.b)
						} else {
							ir.doc_hardline(f.b)
						}
					}
					emit_comment(f, cm)
					if ir.has_ignore_directive(cm.data) {
						ignore_blk = true
					}
					last_c_span = cm.header.span
				}
			}

			if last_c_span != sp.SPAN_NONE {
				ir.doc_hardline(f.b)
			}

			#partial switch blk in ordered[blk_idx] {
			case ^svelte.Script_Block:
				if ignore_blk {
					emit_verbatim_raw(f.b, span_slice(f.src, blk.header.span))
				} else {
					emit_script_block(f, blk)
				}
			case ^svelte.Style_Block:
				if ignore_blk {
					emit_verbatim_raw(f.b, span_slice(f.src, blk.header.span))
				} else {
					emit_style_block(f, blk)
				}
			}

			_ = first_span
			prev_section = sec_kind
			prev_span = svelte.node_span(ordered[blk_idx])
			i = blk_idx + 1
			continue
		}

		// Collect contiguous template run up to the next `<script>`/`<style>` (or comments attached to one).
		run_start := i
		run_end := i
		for run_end < n {
			if _, is_sc := ordered[run_end].(^svelte.Script_Block); is_sc {
				break
			}
			if _, is_st := ordered[run_end].(^svelte.Style_Block); is_st {
				break
			}
			if run_end > run_start {
				if _, is_cm := ordered[run_end].(^svelte.Comment); is_cm {
					if _, attached := find_attached_top_block(f.src, ordered, run_end); attached {
						break
					}
				}
			}
			run_end += 1
		}

		// Trim trailing whitespace-only text from the template run.
		trimmed_end := run_end
		for trimmed_end > run_start && is_ws_only_text(ordered[trimmed_end - 1]) {
			trimmed_end -= 1
		}

		if trimmed_end > run_start {
			if prev_section != .None {
				if prev_section == .Script || prev_section == .Style {
					ir.doc_empty_line(f.b)
				} else {
					cur_span := svelte.node_span(ordered[run_start])
					if ir.has_blank_line_between(f.src, prev_span.end, cur_span.start) {
						ir.doc_empty_line(f.b)
					} else {
						ir.doc_hardline(f.b)
					}
				}
			}

			emit_fragment_nodes(f, ordered[run_start:trimmed_end], leading_hardline = false)
			prev_section = .Template
			prev_span = svelte.node_span(ordered[trimmed_end - 1])
		}

		i = run_end
	}
}

@(private = "file", require_results)
collect_top_level_nodes :: proc(f: ^Formatter, doc: ^svelte.Document) -> (nodes: []svelte.Node, ok: bool) {
	extra_count := 0
	if doc.module_script != nil {
		extra_count += 1
	}
	if doc.instance_script != nil {
		extra_count += 1
	}
	extra_count += len(doc.extra_scripts)
	if doc.style != nil {
		extra_count += 1
	}
	extra_count += len(doc.extra_styles)

	total := len(doc.children) + extra_count
	if total == 0 {
		return nil, true
	}

	out, alloc_err := arena.alloc_slice(f.scratch, svelte.Node, total)
	if alloc_err != nil {
		return nil, false
	}

	idx := 0
	for child in doc.children {
		if svelte.node_header(child) != nil {
			out[idx] = child
			idx += 1
		}
	}
	if doc.module_script != nil {
		out[idx] = doc.module_script
		idx += 1
	}
	if doc.instance_script != nil {
		out[idx] = doc.instance_script
		idx += 1
	}
	for s in doc.extra_scripts {
		if s != nil {
			out[idx] = s
			idx += 1
		}
	}
	if doc.style != nil {
		out[idx] = doc.style
		idx += 1
	}
	for st in doc.extra_styles {
		if st != nil {
			out[idx] = st
			idx += 1
		}
	}

	// Insertion sort by `span.start` (nearly sorted already: O(N) on typical SFCs).
	for j := 1; j < idx; j += 1 {
		key := out[j]
		key_start := svelte.node_span(key).start
		k := j - 1
		for k >= 0 && svelte.node_span(out[k]).start > key_start {
			out[k + 1] = out[k]
			k -= 1
		}
		out[k + 1] = key
	}

	return out[:idx], true
}

// Returns `(blk_idx, true)` when `ordered[start]` is a top-level `<script>`/`<style>` block,
// or a chain of `<!-- ... -->` comments immediately preceding one with no blank line between them.
@(private = "file", require_results)
find_attached_top_block :: proc "contextless" (
	src: string,
	ordered: []svelte.Node,
	start: int,
) -> (
	blk_idx: int,
	ok: bool,
) {
	if start >= len(ordered) {
		return 0, false
	}
	if is_top_script_or_style(ordered[start]) {
		return start, true
	}
	if _, is_cm := ordered[start].(^svelte.Comment); !is_cm {
		return 0, false
	}

	cur := start
	prev_end := svelte.node_span(ordered[start]).end
	for cur + 1 < len(ordered) {
		cur += 1
		if is_ws_only_text(ordered[cur]) {
			continue
		}
		cur_span := svelte.node_span(ordered[cur])
		if ir.has_blank_line_between(src, prev_end, cur_span.start) {
			return 0, false
		}
		if is_top_script_or_style(ordered[cur]) {
			return cur, true
		}
		if _, is_cm := ordered[cur].(^svelte.Comment); is_cm {
			prev_end = cur_span.end
			continue
		}
		return 0, false
	}
	return 0, false
}

@(private = "file", require_results)
is_top_script_or_style :: #force_inline proc "contextless" (n: svelte.Node) -> bool {
	#partial switch _ in n {
	case ^svelte.Script_Block, ^svelte.Style_Block:
		return true
	}
	return false
}

// =============================================================================
// Top-Level `<script>` & `<style>` Emission
// =============================================================================

@(private = "file")
emit_script_block :: proc(f: ^Formatter, blk: ^svelte.Script_Block) {
	if blk == nil || f.b.oom_hit {
		return
	}
	is_self_closing := .Self_Closing in blk.header.flags
	emit_open_tag_items(f, "script", blk.attrs, self_closing = is_self_closing)
	if is_self_closing {
		return
	}

	raw_body := span_slice(f.src, blk.body_span)
	if fhtml.is_all_html_ws(raw_body) {
		emit_close_tag(f.b, "script")
		return
	}

	lang, should_format := detect_script_block_lang(blk)
	if should_format && _can_format_embedded(f, lang) {
		if emit_embedded_body(f, lang, raw_body) {
			emit_close_tag(f.b, "script")
			return
		}
	}

	emit_verbatim_raw(f.b, raw_body)
	emit_close_tag(f.b, "script")
}

@(private = "file")
emit_style_block :: proc(f: ^Formatter, blk: ^svelte.Style_Block) {
	if blk == nil || f.b.oom_hit {
		return
	}
	is_self_closing := .Self_Closing in blk.header.flags
	emit_open_tag_items(f, "style", blk.attrs, self_closing = is_self_closing)
	if is_self_closing {
		return
	}

	raw_body := span_slice(f.src, blk.body_span)
	if fhtml.is_all_html_ws(raw_body) {
		emit_close_tag(f.b, "style")
		return
	}

	is_plain_css := len(blk.lang) == 0 || html.ascii_eq_ignore_case(blk.lang, "css")
	if is_plain_css && _can_format_embedded(f, .CSS) {
		if emit_embedded_body(f, .CSS, raw_body) {
			emit_close_tag(f.b, "style")
			return
		}
	}

	emit_verbatim_raw(f.b, raw_body)
	emit_close_tag(f.b, "style")
}

@(private = "file", require_results)
detect_script_block_lang :: proc "contextless" (blk: ^svelte.Script_Block) -> (lang: ir.Embedded_Lang, ok: bool) {
	if blk == nil {
		return .JS, false
	}
	if blk.is_ts {
		return .TS, true
	}
	if len(blk.lang) == 0 ||
	   html.ascii_eq_ignore_case(blk.lang, "js") ||
	   html.ascii_eq_ignore_case(blk.lang, "javascript") {
		return .JS, true
	}
	return .JS, false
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

// Invokes `f.embedded.proc_` (or direct `fmt_css`/`fmt_js` when order configs are passed standalone)
// with indent-adjusted `line_width` and emits the formatted body cleanly indented inside the enclosing
// `<script>` / `<style>` tag. Returns `false` if formatting fails.
@(private = "file", require_results)
emit_embedded_body :: proc(f: ^Formatter, lang: ir.Embedded_Lang, raw_body: string) -> bool {
	if !_can_format_embedded(f, lang) {
		return false
	}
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
	trimmed := trim_trailing_newlines(formatted)
	if fhtml.is_all_html_ws(trimmed) {
		return true
	}

	ind := ir.doc_indent_begin(f.b)
	ir.doc_hardline(f.b)
	fhtml.emit_indented_embedded_lines(f.b, trimmed, lang)
	ir.doc_indent_end(f.b, ind)
	ir.doc_hardline(f.b)
	return true
}

// =============================================================================
// Fragment, Block-Child & Inline-Token Structural Emission
// =============================================================================

@(private = "file")
emit_fragment_nodes :: proc(f: ^Formatter, nodes: []svelte.Node, leading_hardline: bool) {
	if len(nodes) == 0 {
		return
	}

	switch classify_children_layout(f.src, nodes, .Block, f.opts.html_whitespace) {
	case .Ws_Only:
		return
	case .Pure_Block:
		emit_block_children(f, nodes, leading_hardline)
		return
	case .Inline_Mixed:
	}

	tok_base := f.tok_scratch.len
	defer f.tok_scratch.len = tok_base

	tokens, _, _, _, _, ok := collect_inline_tokens(f, nodes)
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
	if leading_hardline {
		ir.doc_hardline(f.b)
	}
	emit_inline_tokens(f, tokens, parent_in_prose = false)
}

@(private = "file")
emit_block_children :: proc(f: ^Formatter, children: []svelte.Node, leading_hardline: bool) {
	has_emitted := false
	prev_span := sp.SPAN_NONE
	ignore_next := false
	in_disable_line_row := false
	in_disable_next_line_row := false

	for child, ci in children {
		if f.depth_limit_hit || f.b.oom_hit {
			return
		}
		if is_ws_only_text(child) {
			continue
		}

		cur_span := svelte.node_span(child)
		cur_dir: ir.Lint_Directive_Kind = .None
		if cm, is_cm := child.(^svelte.Comment); is_cm && cm != nil {
			cur_dir = ir.classify_lint_directive(cm.data)
		}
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
				if is_ws_only_text(nc) {
					continue
				}
				nspan := svelte.node_span(nc)
				if ir.count_newlines_between(f.src, scan_end, nspan.start) > 0 {
					break
				}
				if ncm, is_ncm := nc.(^svelte.Comment); is_ncm && ncm != nil &&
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

		if cm, is_cm := child.(^svelte.Comment); is_cm && cm != nil {
			emit_comment(f, cm)
			if ir.has_ignore_directive(cm.data) {
				ignore_next = true
			}
			has_emitted = true
			prev_span = cur_span
			continue
		}

		if ignore_next {
			emit_verbatim_node(f, child)
			ignore_next = false
			has_emitted = true
			prev_span = cur_span
			continue
		}

		f.at_line_start = true
		f.standalone_inline = true
		emit_node_block_or_inline(f, child, allow_inline_block = false)
		f.at_line_start = false
		has_emitted = true
		prev_span = cur_span
	}
}

@(private = "file")
emit_node_block_or_inline :: proc(f: ^Formatter, node: svelte.Node, allow_inline_block: bool) {
	#partial switch n in node {
	case ^svelte.Element:
		if n != nil {
			emit_element(f, n)
		}
	case ^svelte.Component:
		if n != nil {
			emit_component(f, n)
		}
	case ^svelte.Svelte_Element:
		if n != nil {
			emit_svelte_element(f, n)
		}
	case ^svelte.Slot_Element:
		if n != nil {
			emit_slot_element(f, n)
		}
	case ^svelte.Comment:
		if n != nil {
			emit_comment(f, n)
		}
	case ^svelte.Expression_Tag:
		if n != nil {
			emit_expression_tag(f, n)
		}
	case ^svelte.Html_Tag:
		if n != nil {
			emit_html_tag(f, n)
		}
	case ^svelte.Const_Tag:
		if n != nil {
			emit_const_tag(f, n)
		}
	case ^svelte.Let_Tag:
		if n != nil {
			emit_let_tag(f, n)
		}
	case ^svelte.Render_Tag:
		if n != nil {
			emit_render_tag(f, n)
		}
	case ^svelte.Debug_Tag:
		if n != nil {
			emit_debug_tag(f, n)
		}
	case ^svelte.If_Block:
		if n != nil {
			emit_if_block(f, n, allow_inline = allow_inline_block)
		}
	case ^svelte.Each_Block:
		if n != nil {
			emit_each_block(f, n, allow_inline = allow_inline_block)
		}
	case ^svelte.Await_Block:
		if n != nil {
			emit_await_block(f, n)
		}
	case ^svelte.Key_Block:
		if n != nil {
			emit_key_block(f, n)
		}
	case ^svelte.Snippet_Block:
		if n != nil {
			emit_snippet_block(f, n)
		}
	case ^svelte.Script_Block:
		if n != nil {
			emit_script_block(f, n)
		}
	case ^svelte.Style_Block:
		if n != nil {
			emit_style_block(f, n)
		}
	case ^svelte.Bogus:
		if n != nil {
			emit_verbatim_raw(f.b, n.raw)
		}
	case ^svelte.Text:
		if n != nil {
			emit_verbatim_raw(f.b, n.raw)
		}
	}
}

// =============================================================================
// Elements, Components, `<svelte:*>`, `<slot>`
// =============================================================================

@(private = "file")
emit_element :: proc(f: ^Formatter, elem: ^svelte.Element) {
	if elem == nil || f.b.oom_hit {
		return
	}
	if f.depth >= MAX_FMT_DEPTH {
		f.depth_limit_hit = true
		return
	}
	f.depth += 1
	defer f.depth -= 1

	tag_out := elem.lower_tag_name if elem.namespace == .Html else elem.tag_name

	// 1. HTML5 void elements (`<br />`, `<img ... />`, `<input ... />`, `<meta ... />`, ...).
	if elem.namespace == .Html && (elem.tag_kind == .Void || fhtml.is_html_void_tag(elem.lower_tag_name)) {
		emit_open_tag_items(f, tag_out, elem.attrs, self_closing = true)
		return
	}

	// 2. Self-closing elements (SVG `<path ... />`, MathML, or explicit self-closing tag).
	if elem.tag_kind == .Self_Closing {
		emit_open_tag_items(f, tag_out, elem.attrs, self_closing = true)
		return
	}

	// 3. Nested raw `<script>` / `<style>` elements (e.g. inside `<svelte:head>`).
	if (elem.namespace == .Html || elem.namespace == .Svg) &&
	   (elem.lower_tag_name == "script" || elem.lower_tag_name == "style") {
		emit_nested_embedded_element(f, elem, tag_out)
		return
	}

	// 4. Preformatted HTML elements (`<pre>`, `<textarea>`, `<xmp>`, `<listing>`, `<plaintext>`):
	// NEVER reflow or re-indent inner content. HTML5 `<plaintext>` consumes all bytes to EOF
	// and has no closing tag.
	if elem.namespace == .Html && fhtml.classify_html_tag(elem.lower_tag_name) == .Preformatted {
		emit_open_tag_items(f, tag_out, elem.attrs, self_closing = false)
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

	mode := f.opts.html_whitespace
	e_sensitive := element_is_inner_ws_sensitive(elem, mode)
	is_block := element_is_outer_block(elem, mode)
	container: Container_Kind = .Block if is_block else .Inline
	parent_tag := elem.lower_tag_name if elem.namespace == .Html else ("span" if e_sensitive else "div")

	emit_container_tag(
		f,
		tag_out,
		parent_tag,
		elem.attrs,
		elem.children,
		container,
		e_sensitive,
		elem.header.span,
		elem.body_span,
	)
}

@(private = "file")
emit_component :: proc(f: ^Formatter, comp: ^svelte.Component) {
	if comp == nil || f.b.oom_hit {
		return
	}
	if f.depth >= MAX_FMT_DEPTH {
		f.depth_limit_hit = true
		return
	}
	f.depth += 1
	defer f.depth -= 1

	if comp.tag_kind == .Self_Closing {
		emit_open_tag_items(f, comp.name, comp.attrs, self_closing = true)
		return
	}

	mode := f.opts.html_whitespace
	e_sensitive := (mode != .Ignore)
	parent_tag := "div" if mode == .Ignore else "span"
	container: Container_Kind = .Block if mode == .Ignore else .Component
	emit_container_tag(
		f,
		comp.name,
		parent_tag,
		comp.attrs,
		comp.children,
		container,
		e_sensitive,
		comp.header.span,
		sp.SPAN_NONE,
	)
}

@(private = "file")
emit_svelte_element :: proc(f: ^Formatter, se: ^svelte.Svelte_Element) {
	if se == nil || f.b.oom_hit {
		return
	}
	if f.depth >= MAX_FMT_DEPTH {
		f.depth_limit_hit = true
		return
	}
	f.depth += 1
	defer f.depth -= 1

	if se.tag_kind == .Self_Closing {
		emit_open_tag_items(f, se.tag_name, se.attrs, self_closing = true)
		return
	}

	mode := f.opts.html_whitespace
	is_struct_block := is_structural_svelte_element(se.element_kind)
	e_sensitive: bool
	parent_tag: string
	container: Container_Kind
	if is_struct_block {
		e_sensitive = (mode == .Strict)
		parent_tag = "div"
		container = .Inline if mode == .Strict else .Block
	} else if se.element_kind == .Component || se.element_kind == .Self || se.element_kind == .Fragment {
		e_sensitive = (mode != .Ignore)
		parent_tag = "div" if mode == .Ignore else "span"
		container = .Block if mode == .Ignore else .Component
	} else {
		e_sensitive = fhtml.is_whitespace_sensitive_tag("span", mode)
		parent_tag = "span"
		container = .Block if mode == .Ignore else .Inline
	}

	emit_container_tag(
		f,
		se.tag_name,
		parent_tag,
		se.attrs,
		se.children,
		container,
		e_sensitive,
		se.header.span,
		sp.SPAN_NONE,
	)
}

@(private = "file")
emit_slot_element :: proc(f: ^Formatter, sl: ^svelte.Slot_Element) {
	if sl == nil || f.b.oom_hit {
		return
	}
	if f.depth >= MAX_FMT_DEPTH {
		f.depth_limit_hit = true
		return
	}
	f.depth += 1
	defer f.depth -= 1

	if sl.tag_kind == .Self_Closing {
		emit_open_tag_items(f, "slot", sl.attrs, self_closing = true)
		return
	}

	mode := f.opts.html_whitespace
	e_sensitive := (mode != .Ignore)
	parent_tag := "div" if mode == .Ignore else "span"
	container: Container_Kind = .Block if mode == .Ignore else .Component
	emit_container_tag(
		f,
		"slot",
		parent_tag,
		sl.attrs,
		sl.children,
		container,
		e_sensitive,
		sl.header.span,
		sp.SPAN_NONE,
	)
}

@(private = "file")
emit_container_tag :: proc(
	f: ^Formatter,
	tag_out: string,
	parent_tag: string,
	attrs: []svelte.Attr_Item,
	children: []svelte.Node,
	container: Container_Kind,
	e_sensitive: bool,
	elem_span: sp.Span,
	body_span: sp.Span,
) {
	line_start := f.at_line_start
	f.at_line_start = false
	my_standalone := f.standalone_inline
	defer f.standalone_inline = my_standalone

	// 1. Empty element (zero children).
	if len(children) == 0 {
		emit_open_tag_items(f, tag_out, attrs, self_closing = false, line_start = line_start, elem_span = elem_span, body_span = body_span)
		emit_close_tag(f.b, tag_out)
		return
	}

	mode := f.opts.html_whitespace

	// 1b. Fast path: single canonical text child on a block line that fits within `line_width`
	// (e.g. `<p class="empty">No matching nodes for panel 0.</p>`). Emits 1 Doc_Cmd with zero
	// groups/fills/fits() lookahead, guaranteed 100% byte-for-byte identical.
	if line_start && len(children) == 1 && body_span != sp.SPAN_NONE {
		if t, is_t := children[0].(^svelte.Text); is_t && t != nil {
			if try_emit_flat_single_text_element(f, tag_out, attrs, t.raw, elem_span, body_span) {
				return
			}
		}
	}

	// 2. Single-pass classification: whitespace-only vs pure block vs inline/mixed.
	layout := classify_children_layout(f.src, children, container, mode)
	if layout == .Ws_Only {
		emit_open_tag_items(f, tag_out, attrs, self_closing = false, line_start = line_start, elem_span = elem_span, body_span = body_span)
		if e_sensitive {
			ir.doc_space(f.b)
		}
		emit_close_tag(f.b, tag_out)
		return
	}

	// 3. Regime 1: Pure block / structural children.
	if layout == .Pure_Block {
		emit_open_tag_items(f, tag_out, attrs, self_closing = false, line_start = line_start, elem_span = elem_span, body_span = body_span)
		ind := ir.doc_indent_begin(f.b)
		f.indent_level += 1
		emit_block_children(f, children, leading_hardline = true)
		f.indent_level -= 1
		ir.doc_indent_end(f.b, ind)
		ir.doc_hardline(f.b)
		emit_close_tag(f.b, tag_out)
		return
	}

	// 4. Regime 2: Inline / mixed / whitespace-sensitive content with `doc_fill` & Bracket-Hugging.
	tok_base := f.tok_scratch.len
	defer f.tok_scratch.len = tok_base

	tokens, lead_ws, lead_nl, trail_ws, trail_nl, ok := collect_inline_tokens(f, children)
	if !ok {
		f.b.oom_hit = true
		return
	}
	if len(tokens) == 0 {
		emit_open_tag_items(f, tag_out, attrs, self_closing = false)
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
	if (has_block_child || (has_lint_dir && (lead_nl || trail_nl))) && !hug_open && !hug_close {
		eg = ir.doc_hard_group_begin(f.b)
	} else {
		eg = ir.doc_group_begin(f.b)
	}

	if hug_open {
		emit_open_tag_prefix(f.b, tag_out)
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
		ir.doc_softline(f.b)
		ir.doc_text(f.b, ">")

		emit_inline_tokens(f, tokens, child_parent_in_prose)

		if hug_close {
			emit_close_tag_prefix(f.b, tag_out)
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
		emit_open_tag_items(f, tag_out, attrs, self_closing = false, line_start = line_start, elem_span = elem_span, body_span = body_span)
		ind := ir.doc_indent_begin(f.b)
		f.indent_level += 1
		emit_edge_sep_cmd(f.b, open_sep)

		emit_inline_tokens(f, tokens, child_parent_in_prose)

		if hug_close {
			emit_close_tag_prefix(f.b, tag_out)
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

@(private = "file")
emit_nested_embedded_element :: proc(f: ^Formatter, elem: ^svelte.Element, tag_out: string) {
	raw_body := span_slice(f.src, elem.body_span)
	emit_open_tag_items(f, tag_out, elem.attrs, self_closing = false)

	if fhtml.is_all_html_ws(raw_body) {
		mark_subtree_comments(f.b, elem.children)
		emit_close_tag(f.b, tag_out)
		return
	}

	lang, should_format := detect_nested_embedded_lang(elem)
	if should_format && _can_format_embedded(f, lang) {
		if emit_embedded_body(f, lang, raw_body) {
			mark_subtree_comments(f.b, elem.children)
			emit_close_tag(f.b, tag_out)
			return
		}
	}

	emit_verbatim_raw(f.b, raw_body)
	mark_subtree_comments(f.b, elem.children)
	emit_close_tag(f.b, tag_out)
}

@(private = "file", require_results)
detect_nested_embedded_lang :: proc "contextless" (elem: ^svelte.Element) -> (lang: ir.Embedded_Lang, ok: bool) {
	if elem == nil {
		return .JS, false
	}
	if elem.lower_tag_name == "script" {
		if lang_attr, has_lang := svelte.attr_get(elem.attrs, "lang"); has_lang {
			if lv, has_lv := attr_static_raw(lang_attr); has_lv {
				trimmed := fhtml.trim_html_ws(lv)
				if html.ascii_eq_ignore_case(trimmed, "ts") || html.ascii_eq_ignore_case(trimmed, "typescript") {
					return .TS, true
				}
				if len(trimmed) > 0 && !html.ascii_eq_ignore_case(trimmed, "js") && !html.ascii_eq_ignore_case(trimmed, "javascript") {
					return .JS, false
				}
			}
		}
		if type_attr, has_type := svelte.attr_get(elem.attrs, "type"); has_type {
			if tv, has_tv := attr_static_raw(type_attr); has_tv {
				mime := fhtml.trim_html_ws(tv)
				if semi := index_byte(mime, ';'); semi >= 0 {
					mime = fhtml.trim_html_ws(mime[:semi])
				}
				if len(mime) > 0 {
					if html.ascii_eq_ignore_case(mime, "application/json") ||
					   html.ascii_eq_ignore_case(mime, "application/ld+json") ||
					   html.ascii_eq_ignore_case(mime, "importmap") {
						return .JSON, true
					}
					if html.ascii_eq_ignore_case(mime, "module") ||
					   html.ascii_eq_ignore_case(mime, "text/javascript") ||
					   html.ascii_eq_ignore_case(mime, "application/javascript") {
						return .JS, true
					}
					return .JS, false
				}
			}
		}
		return .JS, true
	}
	if elem.lower_tag_name == "style" {
		if lang_attr, has_lang := svelte.attr_get(elem.attrs, "lang"); has_lang {
			if lv, has_lv := attr_static_raw(lang_attr); has_lv {
				trimmed := fhtml.trim_html_ws(lv)
				if len(trimmed) > 0 && !html.ascii_eq_ignore_case(trimmed, "css") {
					return .CSS, false
				}
			}
		}
		return .CSS, true
	}
	return .JS, false
}

// =============================================================================
// Svelte 5 Control-Flow Blocks, Snippets & Special Tags
// =============================================================================

@(private = "file")
emit_if_block :: proc(f: ^Formatter, blk: ^svelte.If_Block, allow_inline: bool) {
	if blk == nil || f.b.oom_hit {
		return
	}
	if f.depth >= MAX_FMT_DEPTH {
		f.depth_limit_hit = true
		return
	}
	f.depth += 1
	defer f.depth -= 1

	if allow_inline && can_emit_inline_if_block(blk) {
		emit_if_block_inline(f, blk)
		return
	}

	emit_if_block_open_header(f, blk.header.span, blk.test_span)

	emit_block_branch_body(f, blk.consequent)

	cur := blk
	for cur.has_else {
		if len(cur.alternate) == 1 {
			if next_if, is_if := cur.alternate[0].(^svelte.If_Block); is_if && next_if != nil && next_if.is_else_if {
				ir.doc_hardline(f.b)
				ir.doc_text(f.b, "{:else if ")
				emit_formatted_expr_span(f, next_if.test_span)
				ir.doc_text(f.b, "}")
				emit_block_branch_body(f, next_if.consequent)
				cur = next_if
				continue
			}
		}

		ir.doc_hardline(f.b)
		ir.doc_text(f.b, "{:else}")
		emit_block_branch_body(f, cur.alternate)
		break
	}

	ir.doc_hardline(f.b)
	ir.doc_text(f.b, "{/if}")
}

@(private = "file")
emit_if_block_inline :: proc(f: ^Formatter, blk: ^svelte.If_Block) {
	ir.doc_text(f.b, "{#if ")
	emit_formatted_expr_span(f, blk.test_span)
	ir.doc_text(f.b, "}")
	emit_inline_branch_body(f, blk.consequent)

	cur := blk
	for cur.has_else {
		if len(cur.alternate) == 1 {
			if next_if, is_if := cur.alternate[0].(^svelte.If_Block); is_if && next_if != nil && next_if.is_else_if {
				ir.doc_text(f.b, "{:else if ")
				emit_formatted_expr_span(f, next_if.test_span)
				ir.doc_text(f.b, "}")
				emit_inline_branch_body(f, next_if.consequent)
				cur = next_if
				continue
			}
		}

		ir.doc_text(f.b, "{:else}")
		emit_inline_branch_body(f, cur.alternate)
		break
	}

	ir.doc_text(f.b, "{/if}")
}

@(private = "file")
emit_each_block :: proc(f: ^Formatter, blk: ^svelte.Each_Block, allow_inline: bool) {
	if blk == nil || f.b.oom_hit {
		return
	}
	if f.depth >= MAX_FMT_DEPTH {
		f.depth_limit_hit = true
		return
	}
	f.depth += 1
	defer f.depth -= 1

	inline_mode := allow_inline && can_emit_inline_each_block(blk)

	emit_each_block_open_header(f, blk)

	if inline_mode {
		emit_inline_branch_body(f, blk.body)
		if blk.has_fallback {
			ir.doc_text(f.b, "{:else}")
			emit_inline_branch_body(f, blk.fallback)
		}
		ir.doc_text(f.b, "{/each}")
		return
	}

	emit_block_branch_body(f, blk.body)
	if blk.has_fallback {
		ir.doc_hardline(f.b)
		ir.doc_text(f.b, "{:else}")
		emit_block_branch_body(f, blk.fallback)
	}
	ir.doc_hardline(f.b)
	ir.doc_text(f.b, "{/each}")
}

@(private = "file")
emit_await_block :: proc(f: ^Formatter, blk: ^svelte.Await_Block) {
	if blk == nil || f.b.oom_hit {
		return
	}
	if f.depth >= MAX_FMT_DEPTH {
		f.depth_limit_hit = true
		return
	}
	f.depth += 1
	defer f.depth -= 1

	val_raw := fhtml.trim_html_ws(span_slice(f.src, blk.value_span))
	err_raw := fhtml.trim_html_ws(span_slice(f.src, blk.error_span))

	switch blk.form {
	case .Pending_Only:
		ir.doc_text(f.b, "{#await ")
		emit_formatted_expr_span(f, blk.expr_span)
		ir.doc_text(f.b, "}")
		emit_block_branch_body(f, blk.pending)

	case .Full:
		ir.doc_text(f.b, "{#await ")
		emit_formatted_expr_span(f, blk.expr_span)
		ir.doc_text(f.b, "}")
		emit_block_branch_body(f, blk.pending)
		if blk.has_then {
			ir.doc_hardline(f.b)
			ir.doc_text(f.b, "{:then")
			if len(val_raw) > 0 {
				ir.doc_text(f.b, " ")
				emit_verbatim_or_text(f.b, val_raw)
			}
			ir.doc_text(f.b, "}")
			emit_block_branch_body(f, blk.then_body)
		}
		if blk.has_catch {
			ir.doc_hardline(f.b)
			ir.doc_text(f.b, "{:catch")
			if len(err_raw) > 0 {
				ir.doc_text(f.b, " ")
				emit_verbatim_or_text(f.b, err_raw)
			}
			ir.doc_text(f.b, "}")
			emit_block_branch_body(f, blk.catch_body)
		}

	case .Short_Then:
		ir.doc_text(f.b, "{#await ")
		emit_formatted_expr_span(f, blk.expr_span)
		ir.doc_text(f.b, " then")
		if len(val_raw) > 0 {
			ir.doc_text(f.b, " ")
			emit_verbatim_or_text(f.b, val_raw)
		}
		ir.doc_text(f.b, "}")
		emit_block_branch_body(f, blk.then_body)
		if blk.has_catch {
			ir.doc_hardline(f.b)
			ir.doc_text(f.b, "{:catch")
			if len(err_raw) > 0 {
				ir.doc_text(f.b, " ")
				emit_verbatim_or_text(f.b, err_raw)
			}
			ir.doc_text(f.b, "}")
			emit_block_branch_body(f, blk.catch_body)
		}

	case .Short_Catch:
		ir.doc_text(f.b, "{#await ")
		emit_formatted_expr_span(f, blk.expr_span)
		ir.doc_text(f.b, " catch")
		if len(err_raw) > 0 {
			ir.doc_text(f.b, " ")
			emit_verbatim_or_text(f.b, err_raw)
		}
		ir.doc_text(f.b, "}")
		emit_block_branch_body(f, blk.catch_body)
	}

	ir.doc_hardline(f.b)
	ir.doc_text(f.b, "{/await}")
}

@(private = "file")
emit_key_block :: proc(f: ^Formatter, blk: ^svelte.Key_Block) {
	if blk == nil || f.b.oom_hit {
		return
	}
	if f.depth >= MAX_FMT_DEPTH {
		f.depth_limit_hit = true
		return
	}
	f.depth += 1
	defer f.depth -= 1

	ir.doc_text(f.b, "{#key ")
	emit_formatted_expr_span(f, blk.expr_span)
	ir.doc_text(f.b, "}")
	emit_block_branch_body(f, blk.body)
	ir.doc_hardline(f.b)
	ir.doc_text(f.b, "{/key}")
}

@(private = "file")
emit_snippet_block :: proc(f: ^Formatter, blk: ^svelte.Snippet_Block) {
	if blk == nil || f.b.oom_hit {
		return
	}
	if f.depth >= MAX_FMT_DEPTH {
		f.depth_limit_hit = true
		return
	}
	f.depth += 1
	defer f.depth -= 1

	ir.doc_text(f.b, "{#snippet ")
	emit_snippet_header(f, blk)
	ir.doc_text(f.b, "}")
	emit_block_branch_body(f, blk.body)
	ir.doc_hardline(f.b)
	ir.doc_text(f.b, "{/snippet}")
}

@(private = "file")
emit_snippet_header :: proc(f: ^Formatter, blk: ^svelte.Snippet_Block) {
	tp_raw := fhtml.trim_html_ws(span_slice(f.src, blk.type_params.span)) if blk.type_params != nil else ""
	params_raw := fhtml.trim_html_ws(span_slice(f.src, blk.params.span)) if blk.params != nil else "()"

	if f.embedded.proc_ != nil && (len(tp_raw) > 0 || len(params_raw) > 2) {
		if formatted, ok := format_snippet_signature_via_hook(f, blk.name, tp_raw, params_raw); ok {
			fhtml.emit_indented_embedded_lines(f.b, formatted, .TS if f.is_ts else .JS)
			return
		}
	}

	ir.doc_text(f.b, blk.name)
	if len(tp_raw) > 0 {
		emit_verbatim_or_text(f.b, tp_raw)
	}
	if len(params_raw) > 0 {
		emit_verbatim_or_text(f.b, params_raw)
	}
}

@(private = "file")
emit_block_branch_body :: proc(f: ^Formatter, nodes: []svelte.Node) {
	if len(nodes) == 0 || all_children_are_html_ws(nodes) {
		return
	}
	ind := ir.doc_indent_begin(f.b)
	f.indent_level += 1
	emit_fragment_nodes(f, nodes, leading_hardline = true)
	f.indent_level -= 1
	ir.doc_indent_end(f.b, ind)
}

@(private = "file")
emit_inline_branch_body :: proc(f: ^Formatter, nodes: []svelte.Node) {
	if len(nodes) == 0 {
		return
	}
	tok_base := f.tok_scratch.len
	defer f.tok_scratch.len = tok_base

	tokens, lead_ws, _, trail_ws, _, ok := collect_inline_tokens(f, nodes)
	if !ok {
		f.b.oom_hit = true
		return
	}
	if len(tokens) == 0 {
		if lead_ws || trail_ws {
			ir.doc_space(f.b)
		}
		return
	}
	if lead_ws {
		ir.doc_space(f.b)
	}
	emit_inline_tokens(f, tokens, parent_in_prose = true)
	if trail_ws {
		ir.doc_space(f.b)
	}
}

@(private = "file")
emit_expression_tag :: proc(f: ^Formatter, et: ^svelte.Expression_Tag) {
	raw := extract_brace_inner(f.src, et.header.span, "", et.expr_span)
	formatted, from_hook := format_template_expr(f, raw)
	// Zero-copy single-Doc_Cmd fast path when `{expr}` is unchanged, single-line, and clean.
	if !from_hook && len(formatted) > 0 && formatted[0] != '/' && !contains_newline(formatted) && !contains_double_slash(formatted) {
		full := span_slice(f.src, et.header.span)
		if len(full) == len(formatted) + 2 && full[0] == '{' && full[len(full) - 1] == '}' &&
		   raw_data(formatted) == raw_data(full[1:]) {
			ir.doc_text(f.b, full)
			return
		}
	}
	emit_preformatted_expr_tag(f.b, formatted, from_hook)
}

@(private = "file")
emit_preformatted_expr_tag :: proc "contextless" (b: ^ir.Doc_Builder, formatted: string, from_hook: bool) {
	ir.doc_text(b, "{")
	needs_lead_space := len(formatted) > 0 && formatted[0] == '/'
	if needs_lead_space {
		ir.doc_text(b, " ")
	}
	emit_expr_content(b, formatted, from_hook)
	emit_expr_close_brace(b, formatted, needs_lead_space)
}

@(private = "file")
emit_expr_close_brace :: proc "contextless" (b: ^ir.Doc_Builder, content: string, trailing_space_if_inline: bool) {
	if ends_with_js_line_comment(content) {
		ir.doc_hardline(b)
		ir.doc_text(b, "}")
		return
	}
	if trailing_space_if_inline {
		ir.doc_text(b, " ")
	}
	ir.doc_text(b, "}")
}

@(private = "file")
emit_html_tag :: proc(f: ^Formatter, ht: ^svelte.Html_Tag) {
	raw := extract_brace_inner(f.src, ht.header.span, "@html", ht.expr_span)
	formatted, from_hook := format_template_expr(f, raw)
	ir.doc_text(f.b, "{@html ")
	emit_expr_content(f.b, formatted, from_hook)
	emit_expr_close_brace(f.b, formatted, false)
}

@(private = "file")
emit_const_tag :: proc(f: ^Formatter, ct: ^svelte.Const_Tag) {
	if ct.is_legacy_at_const {
		decl_raw := extract_brace_inner(f.src, ct.header.span, "@const", ct.decl_span)
		ir.doc_text(f.b, "{@const ")
		formatted, from_hook := format_decl_via_hook(f, decl_raw, "const ")
		emit_expr_content(f.b, formatted, from_hook)
		emit_expr_close_brace(f.b, formatted, false)
		return
	}

	decl_raw := extract_brace_inner(f.src, ct.header.span, "", ct.decl_span)
	ir.doc_text(f.b, "{")
	formatted, from_hook := format_decl_via_hook(f, decl_raw, "")
	emit_expr_content(f.b, formatted, from_hook)
	emit_expr_close_brace(f.b, formatted, false)
}

@(private = "file")
emit_let_tag :: proc(f: ^Formatter, lt: ^svelte.Let_Tag) {
	decl_raw := extract_brace_inner(f.src, lt.header.span, "", lt.decl_span)
	ir.doc_text(f.b, "{")
	formatted, from_hook := format_decl_via_hook(f, decl_raw, "")
	emit_expr_content(f.b, formatted, from_hook)
	emit_expr_close_brace(f.b, formatted, false)
}

@(private = "file")
emit_render_tag :: proc(f: ^Formatter, rt: ^svelte.Render_Tag) {
	raw := extract_brace_inner(f.src, rt.header.span, "@render", rt.expr_span)
	formatted, from_hook := format_template_expr(f, raw)
	ir.doc_text(f.b, "{@render ")
	emit_expr_content(f.b, formatted, from_hook)
	emit_expr_close_brace(f.b, formatted, false)
}

@(private = "file")
emit_debug_tag :: proc(f: ^Formatter, dt: ^svelte.Debug_Tag) {
	if len(dt.identifiers) == 0 {
		ir.doc_text(f.b, "{@debug}")
		return
	}
	ir.doc_text(f.b, "{@debug ")
	for id, i in dt.identifiers {
		if i > 0 {
			ir.doc_text(f.b, ", ")
		}
		ir.doc_text(f.b, id.name)
	}
	ir.doc_text(f.b, "}")
}

// =============================================================================
// Inline Token Normalization & `doc_fill` Emission
// =============================================================================

@(private = "file", require_results)
_tok_scratch_push :: #force_inline proc "contextless" (
	s: ^Inline_Tok_Scratch,
	a: ^arena.Arena,
	tok: Inline_Token,
) -> bool #no_bounds_check {
	n := s.len
	if intrinsics.likely(n < s.cap) {
		s.data[n] = tok
		s.len = n + 1
		return true
	}
	return _tok_scratch_push_grow(s, a, tok)
}

@(private = "file", cold, require_results)
_tok_scratch_push_grow :: #force_no_inline proc "contextless" (
	s: ^Inline_Tok_Scratch,
	a: ^arena.Arena,
	tok: Inline_Token,
) -> bool {
	if a == nil {
		return false
	}
	new_cap := max(s.cap * 2, INLINE_TOK_SCRATCH_CAP * 2)
	next_slice, err := arena.alloc_slice(a, Inline_Token, new_cap)
	if err != nil {
		return false
	}
	if s.len > 0 {
		copy(next_slice[:s.len], s.data[:s.len])
	}
	next_slice[s.len] = tok
	s.data = raw_data(next_slice)
	s.cap = new_cap
	s.len += 1
	return true
}

@(private = "file", require_results)
collect_inline_tokens :: proc(
	f: ^Formatter,
	children: []svelte.Node,
) -> (
	tokens: []Inline_Token,
	lead_ws: bool,
	lead_nl: bool,
	trail_ws: bool,
	trail_nl: bool,
	ok: bool,
) {
	mode := f.opts.html_whitespace
	base := f.tok_scratch.len
	s := &f.tok_scratch
	a := f.scratch

	// Single-pass collection into stack-backed scratch buffer (zero per-element arena allocs).
	pending_ws := false
	pending_nl_count: u32 = 0
	ignore_next := false
	saw_nonempty_text := false
	saw_any_nl := false

	for child in children {
		#partial switch n in child {
		case ^svelte.Text:
			if n == nil || len(n.raw) == 0 {
				continue
			}
			saw_nonempty_text = true
			if fhtml.is_all_html_ws(n.raw) {
				nl := count_newlines_in_str(n.raw)
				if nl >= 1 {
					saw_any_nl = true
				}
				if s.len == base {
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
				if s.len == base {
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
				if !_tok_scratch_push(s, a, Inline_Token{
					word           = w,
					tag_name       = "",
					span           = n.header.span,
					kind           = .Word,
					ws_before      = ws_b,
					newline_before = nl_b,
					blank_before   = bl_b,
				}) {
					return nil, false, false, false, false, false
				}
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

		case ^svelte.Element:
			if n == nil {
				continue
			}
			is_blk := element_is_outer_block(n, mode)
			tname := n.lower_tag_name if n.namespace == .Html else ("div" if is_blk else "span")
			if !_tok_scratch_push(s, a, Inline_Token{
				tag_name        = tname,
				node            = n,
				span            = n.header.span,
				kind            = .Element,
				ws_before       = pending_ws,
				newline_before  = pending_nl_count >= 1,
				blank_before    = pending_nl_count >= 2,
				is_outer_block  = is_blk,
				ignore_verbatim = ignore_next,
			}) {
				return nil, false, false, false, false, false
			}
			ignore_next = false
			pending_ws = false
			pending_nl_count = 0

		case ^svelte.Component:
			if n == nil {
				continue
			}
			is_blk := (mode == .Ignore)
			if !_tok_scratch_push(s, a, Inline_Token{
				tag_name        = "div" if is_blk else "span",
				node            = n,
				span            = n.header.span,
				kind            = .Component,
				ws_before       = pending_ws,
				newline_before  = pending_nl_count >= 1,
				blank_before    = pending_nl_count >= 2,
				is_outer_block  = is_blk,
				ignore_verbatim = ignore_next,
			}) {
				return nil, false, false, false, false, false
			}
			ignore_next = false
			pending_ws = false
			pending_nl_count = 0

		case ^svelte.Svelte_Element:
			if n == nil {
				continue
			}
			is_struct := is_structural_svelte_element(n.element_kind)
			is_blk := (is_struct && mode != .Strict) || (mode == .Ignore)
			if !_tok_scratch_push(s, a, Inline_Token{
				tag_name        = "div" if is_struct else "span",
				node            = n,
				span            = n.header.span,
				kind            = .Svelte_Element,
				ws_before       = pending_ws,
				newline_before  = pending_nl_count >= 1,
				blank_before    = pending_nl_count >= 2,
				is_outer_block  = is_blk,
				ignore_verbatim = ignore_next,
			}) {
				return nil, false, false, false, false, false
			}
			ignore_next = false
			pending_ws = false
			pending_nl_count = 0

		case ^svelte.Slot_Element:
			if n == nil {
				continue
			}
			is_blk := (mode == .Ignore)
			if !_tok_scratch_push(s, a, Inline_Token{
				tag_name        = "slot",
				node            = n,
				span            = n.header.span,
				kind            = .Slot_Element,
				ws_before       = pending_ws,
				newline_before  = pending_nl_count >= 1,
				blank_before    = pending_nl_count >= 2,
				is_outer_block  = is_blk,
				ignore_verbatim = ignore_next,
			}) {
				return nil, false, false, false, false, false
			}
			ignore_next = false
			pending_ws = false
			pending_nl_count = 0

		case ^svelte.Comment:
			if n == nil {
				continue
			}
			if !_tok_scratch_push(s, a, Inline_Token{
				tag_name       = "",
				node           = n,
				span           = n.header.span,
				kind           = .Comment,
				lint_directive = ir.classify_lint_directive(n.data),
				ws_before      = pending_ws,
				newline_before = pending_nl_count >= 1,
				blank_before   = pending_nl_count >= 2,
			}) {
				return nil, false, false, false, false, false
			}
			if ir.has_ignore_directive(n.data) {
				ignore_next = true
			}
			pending_ws = false
			pending_nl_count = 0

		case ^svelte.Expression_Tag:
			if n == nil {
				continue
			}
			if !_tok_scratch_push(s, a, Inline_Token{
				tag_name        = "",
				node            = n,
				span            = n.header.span,
				kind            = .Expression,
				ws_before       = pending_ws,
				newline_before  = pending_nl_count >= 1,
				blank_before    = pending_nl_count >= 2,
				ignore_verbatim = ignore_next,
			}) {
				return nil, false, false, false, false, false
			}
			ignore_next = false
			pending_ws = false
			pending_nl_count = 0

		case ^svelte.Html_Tag:
			if n == nil {
				continue
			}
			if !_tok_scratch_push(s, a, Inline_Token{
				tag_name        = "",
				node            = n,
				span            = n.header.span,
				kind            = .Html_Tag,
				ws_before       = pending_ws,
				newline_before  = pending_nl_count >= 1,
				blank_before    = pending_nl_count >= 2,
				ignore_verbatim = ignore_next,
			}) {
				return nil, false, false, false, false, false
			}
			ignore_next = false
			pending_ws = false
			pending_nl_count = 0

		case ^svelte.Const_Tag:
			if n == nil {
				continue
			}
			if !_tok_scratch_push(s, a, Inline_Token{
				tag_name        = "div",
				node            = n,
				span            = n.header.span,
				kind            = .Const_Tag,
				ws_before       = pending_ws,
				newline_before  = pending_nl_count >= 1,
				blank_before    = pending_nl_count >= 2,
				is_outer_block  = true,
				ignore_verbatim = ignore_next,
			}) {
				return nil, false, false, false, false, false
			}
			ignore_next = false
			pending_ws = false
			pending_nl_count = 0

		case ^svelte.Let_Tag:
			if n == nil {
				continue
			}
			if !_tok_scratch_push(s, a, Inline_Token{
				tag_name        = "div",
				node            = n,
				span            = n.header.span,
				kind            = .Let_Tag,
				ws_before       = pending_ws,
				newline_before  = pending_nl_count >= 1,
				blank_before    = pending_nl_count >= 2,
				is_outer_block  = true,
				ignore_verbatim = ignore_next,
			}) {
				return nil, false, false, false, false, false
			}
			ignore_next = false
			pending_ws = false
			pending_nl_count = 0

		case ^svelte.Render_Tag:
			if n == nil {
				continue
			}
			if !_tok_scratch_push(s, a, Inline_Token{
				tag_name        = "",
				node            = n,
				span            = n.header.span,
				kind            = .Render_Tag,
				ws_before       = pending_ws,
				newline_before  = pending_nl_count >= 1,
				blank_before    = pending_nl_count >= 2,
				ignore_verbatim = ignore_next,
			}) {
				return nil, false, false, false, false, false
			}
			ignore_next = false
			pending_ws = false
			pending_nl_count = 0

		case ^svelte.Debug_Tag:
			if n == nil {
				continue
			}
			if !_tok_scratch_push(s, a, Inline_Token{
				tag_name        = "div",
				node            = n,
				span            = n.header.span,
				kind            = .Debug_Tag,
				ws_before       = pending_ws,
				newline_before  = pending_nl_count >= 1,
				blank_before    = pending_nl_count >= 2,
				is_outer_block  = true,
				ignore_verbatim = ignore_next,
			}) {
				return nil, false, false, false, false, false
			}
			ignore_next = false
			pending_ws = false
			pending_nl_count = 0

		case ^svelte.If_Block:
			if n == nil {
				continue
			}
			is_inline_if := can_emit_inline_if_block(n)
			is_blk := !is_inline_if && mode != .Strict
			if !_tok_scratch_push(s, a, Inline_Token{
				tag_name        = "div" if is_blk else "",
				node            = n,
				span            = n.header.span,
				kind            = .If_Block,
				ws_before       = pending_ws,
				newline_before  = pending_nl_count >= 1,
				blank_before    = pending_nl_count >= 2,
				is_outer_block  = is_blk,
				ignore_verbatim = ignore_next,
			}) {
				return nil, false, false, false, false, false
			}
			ignore_next = false
			pending_ws = false
			pending_nl_count = 0

		case ^svelte.Each_Block:
			if n == nil {
				continue
			}
			is_inline_each := can_emit_inline_each_block(n)
			is_blk := !is_inline_each && mode != .Strict
			if !_tok_scratch_push(s, a, Inline_Token{
				tag_name        = "div" if is_blk else "",
				node            = n,
				span            = n.header.span,
				kind            = .Each_Block,
				ws_before       = pending_ws,
				newline_before  = pending_nl_count >= 1,
				blank_before    = pending_nl_count >= 2,
				is_outer_block  = is_blk,
				ignore_verbatim = ignore_next,
			}) {
				return nil, false, false, false, false, false
			}
			ignore_next = false
			pending_ws = false
			pending_nl_count = 0

		case ^svelte.Await_Block:
			if n == nil {
				continue
			}
			is_blk := (mode != .Strict)
			if !_tok_scratch_push(s, a, Inline_Token{
				tag_name        = "div" if is_blk else "",
				node            = n,
				span            = n.header.span,
				kind            = .Await_Block,
				ws_before       = pending_ws,
				newline_before  = pending_nl_count >= 1,
				blank_before    = pending_nl_count >= 2,
				is_outer_block  = is_blk,
				ignore_verbatim = ignore_next,
			}) {
				return nil, false, false, false, false, false
			}
			ignore_next = false
			pending_ws = false
			pending_nl_count = 0

		case ^svelte.Key_Block:
			if n == nil {
				continue
			}
			is_blk := (mode != .Strict)
			if !_tok_scratch_push(s, a, Inline_Token{
				tag_name        = "div" if is_blk else "",
				node            = n,
				span            = n.header.span,
				kind            = .Key_Block,
				ws_before       = pending_ws,
				newline_before  = pending_nl_count >= 1,
				blank_before    = pending_nl_count >= 2,
				is_outer_block  = is_blk,
				ignore_verbatim = ignore_next,
			}) {
				return nil, false, false, false, false, false
			}
			ignore_next = false
			pending_ws = false
			pending_nl_count = 0

		case ^svelte.Snippet_Block:
			if n == nil {
				continue
			}
			if !_tok_scratch_push(s, a, Inline_Token{
				tag_name        = "div",
				node            = n,
				span            = n.header.span,
				kind            = .Snippet_Block,
				ws_before       = pending_ws,
				newline_before  = pending_nl_count >= 1,
				blank_before    = pending_nl_count >= 2,
				is_outer_block  = true,
				ignore_verbatim = ignore_next,
			}) {
				return nil, false, false, false, false, false
			}
			ignore_next = false
			pending_ws = false
			pending_nl_count = 0

		case ^svelte.Bogus:
			if n == nil {
				continue
			}
			if !_tok_scratch_push(s, a, Inline_Token{
				tag_name        = "",
				node            = n,
				span            = n.header.span,
				kind            = .Bogus,
				ws_before       = pending_ws,
				newline_before  = pending_nl_count >= 1,
				blank_before    = pending_nl_count >= 2,
				ignore_verbatim = ignore_next,
			}) {
				return nil, false, false, false, false, false
			}
			ignore_next = false
			pending_ws = false
			pending_nl_count = 0
		}
	}

	if s.len == base {
		if saw_nonempty_text {
			return nil, true, saw_any_nl, true, saw_any_nl, true
		}
		return nil, false, false, false, false, true
	}

	trail_ws = pending_ws
	trail_nl = pending_nl_count >= 1
	res_tokens := s.data[base:s.len]
	mark_lint_directive_breaks(res_tokens)
	return res_tokens, lead_ws, lead_nl, trail_ws, trail_nl, true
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
is_component_tok :: #force_inline proc "contextless" (tok: ^Inline_Token) -> bool {
	if tok.kind == .Component {
		return true
	}
	if tok.kind == .Svelte_Element {
		if se, ok := tok.node.(^svelte.Svelte_Element); ok && se != nil {
			return se.element_kind == .Component || se.element_kind == .Self
		}
	}
	return false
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
				prev_comp := is_component_tok(prev)
				cur_comp := is_component_tok(cur)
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
	case .Word, .Expression, .Html_Tag, .Bogus:
		return true
	case .Element, .Component, .Svelte_Element, .Slot_Element, .Comment,
	     .Const_Tag, .Let_Tag, .Render_Tag, .Debug_Tag,
	     .If_Block, .Each_Block, .Await_Block, .Key_Block, .Snippet_Block:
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
			f.at_line_start = true
			f.standalone_inline = true
			emit_inline_token(f, &tokens[i])
			f.at_line_start = false
			i += 1
			continue
		}

		// Find contiguous inline run up to next outer block token, blank-line sibling break,
		// lint suppression directive boundary, or ignore-comment / render newline break.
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
			if tokens[run_end].kind == .Render_Tag && tokens[run_end].ws_before && tokens[run_end].newline_before &&
			   tokens[run_end - 1].kind == .Render_Tag {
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
	if tok.kind == .Word {
		ir.doc_text(f.b, tok.word)
		return
	}
	if tok.ignore_verbatim {
		emit_verbatim_node(f, tok.node)
		return
	}
	emit_node_block_or_inline(f, tok.node, allow_inline_block = !tok.is_outer_block)
}

// =============================================================================
// Tag Opening/Closing & Svelte Attributes, Directives, Spread, Attachments
// =============================================================================

@(private = "file")
emit_if_block_open_header :: proc(f: ^Formatter, header_span: sp.Span, test_span: sp.Span) #no_bounds_check {
	raw := fhtml.trim_html_ws(span_slice(f.src, test_span))
	formatted, from_hook := format_template_expr(f, raw)
	if !from_hook && len(formatted) > 0 && !contains_newline(formatted) &&
	   header_span != sp.SPAN_NONE && test_span != sp.SPAN_NONE &&
	   header_span.start + 5 == test_span.start &&
	   int(test_span.end) < len(f.src) && f.src[test_span.end] == '}' {
		hdr := f.src[header_span.start:test_span.end + 1]
		if len(hdr) == len(formatted) + 6 &&
		   raw_data(formatted) == raw_data(hdr[5:]) &&
		   hdr[:5] == "{#if " {
			ir.doc_text(f.b, hdr)
			return
		}
	}
	ir.doc_text(f.b, "{#if ")
	emit_expr_content(f.b, formatted, from_hook)
	ir.doc_text(f.b, "}")
}

@(private = "file")
emit_each_block_open_header :: proc(f: ^Formatter, blk: ^svelte.Each_Block) #no_bounds_check {
	expr_raw := fhtml.trim_html_ws(span_slice(f.src, blk.expr_span))
	expr_fmt, expr_from_hook := format_template_expr(f, expr_raw)

	key_fmt: string
	key_from_hook := false
	if blk.has_key {
		key_raw := strip_outer_parens_slice(fhtml.trim_html_ws(span_slice(f.src, blk.key_span)))
		key_fmt, key_from_hook = format_template_expr(f, key_raw)
	}

	// Fast path: emit entire canonical `{#each expr as binding, idx (key)}` as 1 zero-copy Doc_Cmd.
	if !expr_from_hook && !key_from_hook &&
	   len(expr_fmt) > 0 && !contains_newline(expr_fmt) && !contains_newline(key_fmt) &&
	   blk.header.span != sp.SPAN_NONE && blk.expr_span != sp.SPAN_NONE &&
	   blk.header.span.start + 7 == blk.expr_span.start {
		last_end := blk.expr_span.end
		if blk.has_key && blk.key_span != sp.SPAN_NONE {
			last_end = blk.key_span.end
		} else if blk.has_binding && blk.binding_span != sp.SPAN_NONE && !blk.has_index {
			last_end = blk.binding_span.end
		}
		if int(last_end) < len(f.src) && f.src[last_end] == '}' {
			hdr := f.src[blk.header.span.start:last_end + 1]
			if _each_header_is_canonical(hdr, expr_fmt, blk, key_fmt, f.src) {
				ir.doc_text(f.b, hdr)
				return
			}
		}
	}

	ir.doc_text(f.b, "{#each ")
	emit_expr_content(f.b, expr_fmt, expr_from_hook)
	if blk.has_binding {
		ir.doc_text(f.b, " as ")
		binding_raw := fhtml.trim_html_ws(span_slice(f.src, blk.binding_span))
		emit_verbatim_or_text(f.b, binding_raw)
	}
	if blk.has_index {
		ir.doc_text(f.b, ", ")
		ir.doc_text(f.b, blk.index_name)
	}
	if blk.has_key {
		ir.doc_text(f.b, " (")
		emit_expr_content(f.b, key_fmt, key_from_hook)
		ir.doc_text(f.b, ")")
	}
	ir.doc_text(f.b, "}")
}

@(private = "file", require_results)
_each_header_is_canonical :: proc "contextless" (
	hdr: string,
	expr_fmt: string,
	blk: ^svelte.Each_Block,
	key_fmt: string,
	src: string,
) -> bool #no_bounds_check {
	if !has_prefix(hdr, "{#each ") {
		return false
	}
	p := 7
	if p + len(expr_fmt) > len(hdr) || hdr[p:p + len(expr_fmt)] != expr_fmt {
		return false
	}
	p += len(expr_fmt)
	if blk.has_binding {
		binding_raw := fhtml.trim_html_ws(span_slice(src, blk.binding_span))
		if contains_newline(binding_raw) {
			return false
		}
		if p + 4 + len(binding_raw) > len(hdr) || hdr[p:p + 4] != " as " || hdr[p + 4:p + 4 + len(binding_raw)] != binding_raw {
			return false
		}
		p += 4 + len(binding_raw)
	}
	if blk.has_index {
		if p + 2 + len(blk.index_name) > len(hdr) || hdr[p:p + 2] != ", " || hdr[p + 2:p + 2 + len(blk.index_name)] != blk.index_name {
			return false
		}
		p += 2 + len(blk.index_name)
	}
	if blk.has_key {
		if p + 2 + len(key_fmt) + 1 > len(hdr) || hdr[p:p + 2] != " (" ||
		   hdr[p + 2:p + 2 + len(key_fmt)] != key_fmt || hdr[p + 2 + len(key_fmt)] != ')' {
			return false
		}
		p += 2 + len(key_fmt) + 1
	}
	return p + 1 == len(hdr) && hdr[p] == '}'
}

// Verifies whether `raw_open` in `f.src` is already byte-for-byte canonical for `<tag attrs>`
// (or `<tag attrs />`), with zero embedded formatting changes and zero line breaks.
@(private = "file", require_results)
_open_tag_is_canonical_slice :: proc "contextless" (
	f: ^Formatter,
	raw_open: string,
	tag_out: string,
	attrs: []svelte.Attr_Item,
	self_closing: bool,
	avail_width: int,
) -> bool #no_bounds_check {
	n := len(raw_open)
	if n == 0 || raw_open[0] != '<' || raw_open[n - 1] != '>' {
		return false
	}
	if n > avail_width {
		// Quick reject if byte length exceeds available columns (could only fit if multi-byte UTF-8).
		if int(ir.doc_width_utf8(raw_open)) > avail_width {
			return false
		}
	}
	p := 1
	if p + len(tag_out) > n || raw_open[p:p + len(tag_out)] != tag_out {
		return false
	}
	p += len(tag_out)

	for item in attrs {
		if p >= n || raw_open[p] != ' ' {
			return false
		}
		p += 1
		attr, is_attr := item.(^svelte.Attribute)
		if !is_attr || attr == nil {
			return false
		}
		a_raw := span_slice(f.src, attr.span)
		if len(a_raw) == 0 || p + len(a_raw) > n || raw_data(a_raw) != raw_data(raw_open[p:]) {
			return false
		}
		if attr.is_shorthand {
			if len(a_raw) != len(attr.name) + 2 || a_raw[0] != '{' || a_raw[len(a_raw) - 1] != '}' ||
			   raw_data(attr.name) != raw_data(a_raw[1:]) {
				return false
			}
		} else if !attr.has_value {
			if len(a_raw) != len(attr.name) || raw_data(attr.name) != raw_data(a_raw) {
				return false
			}
		} else if len(attr.parts) == 1 {
			switch pt in attr.parts[0] {
			case ^svelte.Text:
				if pt == nil || attr.quote != .Double {
					return false
				}
				val := pt.raw
				for i in 0 ..< len(val) {
					c := val[i]
					if c == '"' || c == '\n' || c == '\r' {
						return false
					}
				}
				nlen := len(attr.name)
				if len(a_raw) != nlen + len(val) + 3 ||
				   raw_data(attr.name) != raw_data(a_raw) ||
				   a_raw[nlen] != '=' || a_raw[nlen + 1] != '"' || a_raw[len(a_raw) - 1] != '"' ||
				   (len(val) > 0 && raw_data(val) != raw_data(a_raw[nlen + 2:])) {
					return false
				}
			case ^svelte.Expression_Tag:
				if pt == nil || attr.quote != .None {
					return false
				}
				nlen := len(attr.name)
				if len(a_raw) < nlen + 4 ||
				   raw_data(attr.name) != raw_data(a_raw) ||
				   a_raw[nlen] != '=' || a_raw[nlen + 1] != '{' || a_raw[len(a_raw) - 1] != '}' {
					return false
				}
				inner := a_raw[nlen + 2:len(a_raw) - 1]
				if f.embedded.proc_ != nil {
					if !is_canonical_simple_js_expr(inner, avail_width) {
						return false
					}
				} else {
					if len(inner) == 0 || inner[0] == '/' ||
					   fhtml.has_leading_html_ws(inner) || fhtml.has_trailing_html_ws(inner) ||
					   contains_newline(inner) || contains_double_slash(inner) {
						return false
					}
				}
			}
		} else {
			return false
		}
		p += len(a_raw)
	}

	if self_closing {
		return p + 3 == n && raw_open[p] == ' ' && raw_open[p + 1] == '/' && raw_open[p + 2] == '>'
	}
	return p + 1 == n && raw_open[p] == '>'
}

// Fast path for a block-line leaf element with a single canonical text child fitting on one line
// (e.g. `<p class="empty">No matching nodes for panel 0.</p>`). Emits 1 single Doc_Cmd!
@(private = "file", require_results)
try_emit_flat_single_text_element :: proc "contextless" (
	f: ^Formatter,
	tag_out: string,
	attrs: []svelte.Attr_Item,
	text_raw: string,
	elem_span: sp.Span,
	body_span: sp.Span,
) -> bool #no_bounds_check {
	if len(text_raw) == 0 || elem_span == sp.SPAN_NONE || body_span == sp.SPAN_NONE {
		return false
	}
	if elem_span.start >= body_span.start || body_span.end >= elem_span.end {
		return false
	}
	// Text must have no leading/trailing HTML whitespace, no control/tab/newline chars, and no repeated spaces.
	if fhtml.is_html_ws_byte(text_raw[0]) || fhtml.is_html_ws_byte(text_raw[len(text_raw) - 1]) {
		return false
	}
	prev_space := false
	for i in 0 ..< len(text_raw) {
		c := text_raw[i]
		if c == ' ' {
			if prev_space {
				return false
			}
			prev_space = true
		} else if c == '\n' || c == '\r' || c == '\t' || c == '\f' {
			return false
		} else {
			prev_space = false
		}
	}

	full := span_slice(f.src, elem_span)
	indent_cols := int(f.indent_level) * int(f.opts.indent_width)
	avail := int(f.opts.line_width) - indent_cols
	if avail <= 0 {
		return false
	}
	if len(full) > avail && int(ir.doc_width_utf8(full)) > avail {
		return false
	}

	open_len := int(body_span.start - elem_span.start)
	close_start := int(body_span.end - elem_span.start)
	if open_len <= 0 || close_start <= open_len || close_start > len(full) {
		return false
	}
	if close_start - open_len != len(text_raw) || raw_data(text_raw) != raw_data(full[open_len:]) {
		return false
	}
	close_raw := full[close_start:]
	if len(close_raw) != len(tag_out) + 3 || close_raw[0] != '<' || close_raw[1] != '/' ||
	   close_raw[len(close_raw) - 1] != '>' || close_raw[2:len(close_raw) - 1] != tag_out {
		return false
	}
	open_raw := full[:open_len]
	if !_open_tag_is_canonical_slice(f, open_raw, tag_out, attrs, self_closing = false, avail_width = avail) {
		return false
	}

	ir.doc_text(f.b, full)
	return true
}

@(private = "file")
emit_open_tag_items :: proc(
	f: ^Formatter,
	tag_out: string,
	attrs: []svelte.Attr_Item,
	self_closing: bool,
	line_start: bool = false,
	elem_span: sp.Span = sp.SPAN_NONE,
	body_span: sp.Span = sp.SPAN_NONE,
) {
	b := f.b
	if len(attrs) == 0 {
		if !self_closing {
			if full := common_open_tag_full(tag_out); len(full) > 0 {
				ir.doc_text(b, full)
				return
			}
		}
		emit_open_tag_prefix(b, tag_out)
		if self_closing {
			ir.doc_text(b, " />")
		} else {
			ir.doc_text(b, ">")
		}
		return
	}

	// Fast path: block-line open tag already canonical in `f.src` and fitting within `line_width`.
	// Emits 1 zero-copy Doc_Cmd with zero doc_group/doc_indent/fits() overhead.
	if line_start && elem_span != sp.SPAN_NONE {
		open_end := elem_span.end if self_closing else body_span.start
		if open_end > elem_span.start && int(open_end) <= len(f.src) {
			indent_cols := int(f.indent_level) * int(f.opts.indent_width)
			avail := int(f.opts.line_width) - indent_cols
			if avail > 0 {
				raw_open := f.src[elem_span.start:open_end]
				if _open_tag_is_canonical_slice(f, raw_open, tag_out, attrs, self_closing, avail) {
					ir.doc_text(b, raw_open)
					return
				}
			}
		}
	}

	g := ir.doc_group_begin(b)
	emit_open_tag_prefix(b, tag_out)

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
emit_open_tag_prefix :: #force_inline proc "contextless" (b: ^ir.Doc_Builder, tag_out: string) {
	switch tag_out {
	case "div":     ir.doc_text(b, "<div");     return
	case "span":    ir.doc_text(b, "<span");    return
	case "p":       ir.doc_text(b, "<p");       return
	case "li":      ir.doc_text(b, "<li");      return
	case "ul":      ir.doc_text(b, "<ul");      return
	case "section": ir.doc_text(b, "<section"); return
	case "strong":  ir.doc_text(b, "<strong");  return
	case "a":       ir.doc_text(b, "<a");       return
	case "button":  ir.doc_text(b, "<button");  return
	case "input":   ir.doc_text(b, "<input");   return
	case "main":    ir.doc_text(b, "<main");    return
	case "h1":      ir.doc_text(b, "<h1");      return
	case "h2":      ir.doc_text(b, "<h2");      return
	case "h3":      ir.doc_text(b, "<h3");      return
	case "article": ir.doc_text(b, "<article"); return
	case "header":  ir.doc_text(b, "<header");  return
	case "footer":  ir.doc_text(b, "<footer");  return
	case "script":  ir.doc_text(b, "<script");  return
	case "style":   ir.doc_text(b, "<style");   return
	}
	ir.doc_text(b, "<")
	ir.doc_text(b, tag_out)
}

@(private = "file", require_results)
common_open_tag_full :: #force_inline proc "contextless" (tag_out: string) -> string {
	switch tag_out {
	case "div":     return "<div>"
	case "span":    return "<span>"
	case "p":       return "<p>"
	case "li":      return "<li>"
	case "ul":      return "<ul>"
	case "section": return "<section>"
	case "strong":  return "<strong>"
	case "main":    return "<main>"
	case "h1":      return "<h1>"
	case "h2":      return "<h2>"
	case "h3":      return "<h3>"
	case "script":  return "<script>"
	case "style":   return "<style>"
	}
	return ""
}

@(private = "file")
emit_close_tag_prefix :: #force_inline proc "contextless" (b: ^ir.Doc_Builder, tag_out: string) {
	switch tag_out {
	case "div":     ir.doc_text(b, "</div");     return
	case "span":    ir.doc_text(b, "</span");    return
	case "p":       ir.doc_text(b, "</p");       return
	case "li":      ir.doc_text(b, "</li");      return
	case "ul":      ir.doc_text(b, "</ul");      return
	case "section": ir.doc_text(b, "</section"); return
	case "strong":  ir.doc_text(b, "</strong");  return
	case "a":       ir.doc_text(b, "</a");       return
	case "button":  ir.doc_text(b, "</button");  return
	case "h1":      ir.doc_text(b, "</h1");      return
	case "h2":      ir.doc_text(b, "</h2");      return
	case "h3":      ir.doc_text(b, "</h3");      return
	}
	ir.doc_text(b, "</")
	ir.doc_text(b, tag_out)
}

@(private = "file")
emit_close_tag :: #force_inline proc "contextless" (b: ^ir.Doc_Builder, tag_out: string) {
	switch tag_out {
	case "div":     ir.doc_text(b, "</div>");     return
	case "span":    ir.doc_text(b, "</span>");    return
	case "p":       ir.doc_text(b, "</p>");       return
	case "li":      ir.doc_text(b, "</li>");      return
	case "ul":      ir.doc_text(b, "</ul>");      return
	case "section": ir.doc_text(b, "</section>"); return
	case "strong":  ir.doc_text(b, "</strong>");  return
	case "a":       ir.doc_text(b, "</a>");       return
	case "button":  ir.doc_text(b, "</button>");  return
	case "main":    ir.doc_text(b, "</main>");    return
	case "h1":      ir.doc_text(b, "</h1>");      return
	case "h2":      ir.doc_text(b, "</h2>");      return
	case "h3":      ir.doc_text(b, "</h3>");      return
	case "article": ir.doc_text(b, "</article>"); return
	case "header":  ir.doc_text(b, "</header>");  return
	case "footer":  ir.doc_text(b, "</footer>");  return
	case "script":  ir.doc_text(b, "</script>");  return
	case "style":   ir.doc_text(b, "</style>");   return
	}
	ir.doc_text(b, "</")
	ir.doc_text(b, tag_out)
	ir.doc_text(b, ">")
}

@(private = "file")
emit_attr_item :: proc(f: ^Formatter, item: svelte.Attr_Item) {
	switch a in item {
	case ^svelte.Attribute:
		if a != nil {
			emit_attribute(f, a)
		}
	case ^svelte.Directive:
		if a != nil {
			emit_directive(f, a)
		}
	case ^svelte.Spread_Attr:
		if a != nil {
			raw := extract_brace_inner(f.src, a.span, "...", a.expr_span)
			formatted, from_hook := format_template_expr(f, raw)
			ir.doc_text(f.b, "{...")
			emit_expr_content(f.b, formatted, from_hook)
			emit_expr_close_brace(f.b, formatted, false)
		}
	case ^svelte.Attach_Tag:
		if a != nil {
			raw := extract_brace_inner(f.src, a.header.span, "@attach", a.expr_span)
			formatted, from_hook := format_template_expr(f, raw)
			ir.doc_text(f.b, "{@attach ")
			emit_expr_content(f.b, formatted, from_hook)
			emit_expr_close_brace(f.b, formatted, false)
		}
	}
}

@(private = "file")
emit_attribute :: proc(f: ^Formatter, attr: ^svelte.Attribute) {
	b := f.b
	if attr.is_shorthand {
		raw := span_slice(f.src, attr.span)
		if len(raw) == len(attr.name) + 2 && raw[0] == '{' && raw[len(raw) - 1] == '}' &&
		   raw_data(attr.name) == raw_data(raw[1:]) {
			ir.doc_text(b, raw)
			return
		}
		ir.doc_text(b, "{")
		ir.doc_text(b, attr.name)
		ir.doc_text(b, "}")
		return
	}

	if !attr.has_value {
		ir.doc_text(b, attr.name)
		return
	}

	// Fast path 1: single static text value (`class="panel"`, `data-panel="0"`).
	// Zero arena allocations; emits 1 zero-copy Doc_Cmd when already canonical `name="val"`.
	if len(attr.parts) == 1 {
		if t, is_t := attr.parts[0].(^svelte.Text); is_t && t != nil {
			val := t.raw
			has_dbl := false
			has_sgl := false
			has_nl := false
			#no_bounds_check for i in 0 ..< len(val) {
				c := val[i]
				if c == '"' {
					has_dbl = true
				} else if c == '\'' {
					has_sgl = true
				} else if c == '\n' || c == '\r' {
					has_nl = true
				}
			}

			if !has_dbl && !has_nl && attr.quote == .Double {
				raw := span_slice(f.src, attr.span)
				nlen := len(attr.name)
				if len(raw) == nlen + len(val) + 3 &&
				   raw_data(attr.name) == raw_data(raw) &&
				   raw[nlen] == '=' && raw[nlen + 1] == '"' && raw[len(raw) - 1] == '"' &&
				   (len(val) == 0 || raw_data(val) == raw_data(raw[nlen + 2:])) {
					ir.doc_text(b, raw)
					return
				}
			}

			quote := "\""
			quote_byte: u8 = '"'
			if has_dbl && !has_sgl {
				quote = "'"
				quote_byte = '\''
			} else if has_dbl && has_sgl && attr.quote == .Single {
				quote = "'"
				quote_byte = '\''
			}

			ir.doc_text(b, attr.name)
			ir.doc_text(b, "=")
			ir.doc_text(b, quote)
			if len(val) > 0 {
				if (quote_byte == '"' && has_dbl) || (quote_byte == '\'' && has_sgl) {
					emit_attr_text_escaped(b, val, quote_byte)
				} else if has_nl {
					emit_verbatim_raw(b, val)
				} else {
					ir.doc_text(b, val)
				}
			}
			ir.doc_text(b, quote)
			return
		}

		// Fast path 2: unquoted single expression `attr={expr}`.
		if attr.quote == .None {
			if et, is_et := attr.parts[0].(^svelte.Expression_Tag); is_et && et != nil {
				raw_inner := extract_brace_inner(f.src, et.header.span, "", et.expr_span)
				formatted, from_hook := format_template_expr(f, raw_inner)
				if !from_hook && len(formatted) > 0 && formatted[0] != '/' &&
				   !contains_newline(formatted) && !contains_double_slash(formatted) {
					raw := span_slice(f.src, attr.span)
					nlen := len(attr.name)
					if len(raw) == nlen + len(formatted) + 3 &&
					   raw_data(attr.name) == raw_data(raw) &&
					   raw[nlen] == '=' && raw[nlen + 1] == '{' && raw[len(raw) - 1] == '}' &&
					   raw_data(formatted) == raw_data(raw[nlen + 2:]) {
						ir.doc_text(b, raw)
						return
					}
				}
				ir.doc_text(b, attr.name)
				ir.doc_text(b, "=")
				emit_preformatted_expr_tag(b, formatted, from_hook)
				return
			}
		}
	}

	ir.doc_text(b, attr.name)
	ir.doc_text(b, "=")
	emit_quoted_attr_parts(f, attr.parts, attr.quote)
}

@(private = "file")
Preformatted_Attr_Part :: struct {
	text:      string,
	from_hook: bool,
	is_expr:   bool,
}

@(private = "file")
emit_quoted_attr_parts :: proc(f: ^Formatter, parts: []svelte.Attribute_Part, orig_quote: svelte.Quote_Kind) {
	b := f.b

	// Pre-format all Expression_Tag parts BEFORE choosing outer quote delimiters so quote
	// normalization inside JS expressions (`'foo'` -> `"foo"`) never collides with outer quotes
	// or flips quote style on a second pass.
	prepared, alloc_err := arena.alloc_slice(f.scratch, Preformatted_Attr_Part, len(parts))
	if alloc_err != nil {
		f.b.oom_hit = true
		return
	}

	has_dbl := false
	has_sgl := false
	for part, i in parts {
		switch p in part {
		case ^svelte.Text:
			if p != nil {
				prepared[i] = Preformatted_Attr_Part{
					text    = p.raw,
					is_expr = false,
				}
				if contains_byte(p.raw, '"') {
					has_dbl = true
				}
				if contains_byte(p.raw, '\'') {
					has_sgl = true
				}
			}
		case ^svelte.Expression_Tag:
			if p != nil {
				raw := extract_brace_inner(f.src, p.header.span, "", p.expr_span)
				formatted, from_hook := format_template_expr(f, raw)
				prepared[i] = Preformatted_Attr_Part{
					text      = formatted,
					from_hook = from_hook,
					is_expr   = true,
				}
				if contains_byte(formatted, '"') {
					has_dbl = true
				}
				if contains_byte(formatted, '\'') {
					has_sgl = true
				}
			}
		}
	}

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
	for p in prepared {
		if p.is_expr {
			emit_preformatted_expr_tag(b, p.text, p.from_hook)
		} else if len(p.text) > 0 {
			if contains_byte(p.text, quote_byte) {
				emit_attr_text_escaped(b, p.text, quote_byte)
			} else if contains_newline(p.text) {
				emit_verbatim_raw(b, p.text)
			} else {
				ir.doc_text(b, p.text)
			}
		}
	}
	ir.doc_text(b, quote)
}

@(private = "file")
emit_attr_text_escaped :: proc "contextless" (b: ^ir.Doc_Builder, s: string, quote_byte: u8) #no_bounds_check {
	esc := "&quot;" if quote_byte == '"' else "&#39;"
	start := 0
	n := len(s)
	for i := 0; i < n; i += 1 {
		if s[i] == quote_byte {
			if i > start {
				seg := s[start:i]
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
		seg := s[start:n]
		if contains_newline(seg) {
			emit_verbatim_raw(b, seg)
		} else {
			ir.doc_text(b, seg)
		}
	}
}

@(private = "file")
emit_directive :: proc(f: ^Formatter, dir: ^svelte.Directive) {
	b := f.b
	ir.doc_text(b, directive_prefix(dir.kind))
	ir.doc_text(b, dir.name)
	for mod in dir.modifiers {
		ir.doc_text(b, "|")
		ir.doc_text(b, mod.name)
	}
	if !dir.has_value {
		return
	}

	ir.doc_text(b, "=")

	if dir.kind == .Style && len(dir.parts) > 0 {
		raw_val := span_slice(f.src, dir.expr_span)
		orig_q := svelte.Quote_Kind.Double
		if len(raw_val) > 0 && raw_val[0] == '\'' {
			orig_q = .Single
		}
		emit_quoted_attr_parts(f, dir.parts, orig_q)
		return
	}

	raw := extract_directive_expr_inner(f.src, dir.span, dir.expr_span)
	formatted, from_hook := format_template_expr(f, raw)
	ir.doc_text(b, "{")
	emit_expr_content(b, formatted, from_hook)
	emit_expr_close_brace(b, formatted, false)
}

@(private = "file", require_results)
directive_prefix :: proc "contextless" (kind: svelte.Directive_Kind) -> string {
	switch kind {
	case .On:         return "on:"
	case .Bind:       return "bind:"
	case .Class:      return "class:"
	case .Style:      return "style:"
	case .Use:        return "use:"
	case .Transition: return "transition:"
	case .In:         return "in:"
	case .Out:        return "out:"
	case .Animate:    return "animate:"
	case .Let:        return "let:"
	}
	return ""
}

// =============================================================================
// Embedded JS/TS Expression, Declaration & Snippet Header Delegation
// =============================================================================

@(private = "file")
emit_formatted_expr_span :: proc(f: ^Formatter, expr_span: sp.Span) {
	raw := fhtml.trim_html_ws(span_slice(f.src, expr_span))
	emit_formatted_expr_raw(f, raw)
}

@(private = "file")
emit_formatted_expr_raw :: proc(f: ^Formatter, raw: string) {
	formatted, from_hook := format_template_expr(f, raw)
	emit_expr_content(f.b, formatted, from_hook)
}

@(private = "file")
emit_expr_content :: proc "contextless" (b: ^ir.Doc_Builder, content: string, from_hook: bool) {
	if len(content) == 0 {
		return
	}
	if !contains_newline(content) {
		ir.doc_text(b, content)
		return
	}
	if from_hook {
		fhtml.emit_indented_embedded_lines(b, content, .JS)
	} else {
		emit_verbatim_raw(b, content)
	}
}

// Formats a Svelte template expression safely via `f.embedded` when present.
// Wraps non-trivial expressions in `(...)` so object literals `{ a: 1 }`, sequence expressions
// `get, set`, and function expressions parse unambiguously in full-program JS/TS formatters,
// strips a single trailing `;` and matching outer parens, and verifies balanced `{}`/`()`/`[]`.
@(private = "file", require_results)
format_template_expr :: proc(f: ^Formatter, raw: string) -> (out: string, from_hook: bool) {
	trimmed := fhtml.trim_html_ws(raw)
	if len(trimmed) == 0 || f.embedded.proc_ == nil {
		return trimmed, false
	}
	// Fast path: already-canonical simple JS expressions (`count`, `node.id`, `a?.b`,
	// `!active`, `42`, `visible.length > 0`) are guaranteed byte-for-byte identical under
	// `fmt_js`, avoiding per-expression embedded parser & arena creation overhead.
	sub_opts := sub_opts_for_indent(f)
	if is_canonical_simple_js_expr(trimmed, int(sub_opts.line_width)) {
		return trimmed, false
	}

	wrapped, wrap_ok := wrap_in_parens_arena(f.scratch, trimmed)
	if !wrap_ok {
		return trimmed, false
	}

	lang: ir.Embedded_Lang = .TS if f.is_ts else .JS
	formatted, ok := f.embedded.proc_(f.embedded.user_data, lang, wrapped, sub_opts, f.scratch)
	if !ok {
		return trimmed, false
	}

	cleaned := fhtml.trim_html_ws(formatted)
	cleaned = strip_trailing_stmt_semi_arena(f.scratch, cleaned)
	cleaned = fhtml.trim_html_ws(cleaned)
	if has_matching_outer_parens(cleaned) {
		cleaned = fhtml.trim_html_ws(cleaned[1:len(cleaned) - 1])
	}

	if len(cleaned) == 0 || !has_balanced_js_delims(cleaned) {
		return trimmed, false
	}
	return cleaned, true
}

// Formats a `{@const decl}` / `{const decl}` / `{let decl}` declaration via `f.embedded`.
// If `synthetic_prefix` is non-empty (e.g. `"const "` for `{@const x = 1}`), prepends it for
// valid JS/TS parsing and strips it back off afterward.
@(private = "file", require_results)
format_decl_via_hook :: proc(
	f: ^Formatter,
	decl_raw: string,
	synthetic_prefix: string,
) -> (
	out: string,
	from_hook: bool,
) {
	trimmed := fhtml.trim_html_ws(decl_raw)
	if len(trimmed) == 0 || f.embedded.proc_ == nil {
		return trimmed, false
	}

	input := trimmed
	if len(synthetic_prefix) > 0 {
		joined, ok := concat_2_arena(f.scratch, synthetic_prefix, trimmed)
		if !ok {
			return trimmed, false
		}
		input = joined
	}

	lang: ir.Embedded_Lang = .TS if f.is_ts else .JS
	sub_opts := sub_opts_for_indent(f)
	formatted, ok := f.embedded.proc_(f.embedded.user_data, lang, input, sub_opts, f.scratch)
	if !ok {
		return trimmed, false
	}

	cleaned := fhtml.trim_html_ws(formatted)
	cleaned = strip_trailing_stmt_semi_arena(f.scratch, cleaned)
	cleaned = fhtml.trim_html_ws(cleaned)

	if len(synthetic_prefix) > 0 {
		if !has_prefix(cleaned, synthetic_prefix) {
			return trimmed, false
		}
		cleaned = fhtml.trim_html_ws(cleaned[len(synthetic_prefix):])
	}

	if len(cleaned) == 0 || !has_balanced_js_delims(cleaned) {
		return trimmed, false
	}
	return cleaned, true
}

@(private = "file", require_results)
format_snippet_signature_via_hook :: proc(
	f: ^Formatter,
	name: string,
	tp_raw: string,
	params_raw: string,
) -> (
	out: string,
	ok: bool,
) {
	if f.embedded.proc_ == nil || len(name) == 0 {
		return "", false
	}
	prefix :: "function "
	suffix :: " {}"
	total := len(prefix) + len(name) + len(tp_raw) + len(params_raw) + len(suffix)
	buf, err := arena.alloc_slice(f.scratch, u8, total)
	if err != nil {
		return "", false
	}
	pos := 0
	copy(buf[pos:], prefix)
	pos += len(prefix)
	copy(buf[pos:], name)
	pos += len(name)
	copy(buf[pos:], tp_raw)
	pos += len(tp_raw)
	copy(buf[pos:], params_raw)
	pos += len(params_raw)
	copy(buf[pos:], suffix)

	lang: ir.Embedded_Lang = .TS if (f.is_ts || len(tp_raw) > 0 || contains_byte(params_raw, ':')) else .JS
	sub_opts := sub_opts_for_indent(f)
	formatted, fok := f.embedded.proc_(f.embedded.user_data, lang, string(buf), sub_opts, f.scratch)
	if !fok {
		return "", false
	}

	cleaned := fhtml.trim_html_ws(formatted)
	if !has_prefix(cleaned, prefix) {
		return "", false
	}
	cleaned = fhtml.trim_html_ws(cleaned[len(prefix):])
	// Strip trailing empty function body `{}` or `{\n}`.
	if len(cleaned) < 2 || cleaned[len(cleaned) - 1] != '}' {
		return "", false
	}
	end := len(cleaned) - 1
	for end > 0 && fhtml.is_html_ws_byte(cleaned[end - 1]) {
		end -= 1
	}
	if end == 0 || cleaned[end - 1] != '{' {
		return "", false
	}
	sig := fhtml.trim_html_ws(cleaned[:end - 1])
	if !has_prefix(sig, name) || !has_balanced_js_delims(sig) {
		return "", false
	}
	return sig, true
}

@(private = "file", require_results)
sub_opts_for_indent :: proc "contextless" (f: ^Formatter) -> ir.Format_Options {
	indent_cols := f.indent_level * u32(f.opts.indent_width)
	avail := i32(f.opts.line_width) - i32(indent_cols)
	sub_opts := f.opts
	sub_opts.line_width = u16(max(avail, i32(ir.MIN_LINE_WIDTH)))
	return sub_opts
}

@(private = "file", require_results)
wrap_in_parens_arena :: proc "contextless" (a: ^arena.Arena, s: string) -> (string, bool) {
	if a == nil {
		return "", false
	}
	has_line_comment := contains_substr(s, "//")
	extra := 4 if has_line_comment else 2
	buf, err := arena.alloc_slice(a, u8, len(s) + extra)
	if err != nil {
		return "", false
	}
	if has_line_comment {
		buf[0] = '('
		buf[1] = '\n'
		copy(buf[2:], s)
		buf[len(s) + 2] = '\n'
		buf[len(s) + 3] = ')'
	} else {
		buf[0] = '('
		copy(buf[1:], s)
		buf[len(s) + 1] = ')'
	}
	return string(buf), true
}

@(private = "file", require_results)
concat_2_arena :: proc "contextless" (a: ^arena.Arena, s1: string, s2: string) -> (string, bool) {
	if a == nil {
		return "", false
	}
	buf, err := arena.alloc_slice(a, u8, len(s1) + len(s2))
	if err != nil {
		return "", false
	}
	copy(buf[:len(s1)], s1)
	copy(buf[len(s1):], s2)
	return string(buf), true
}

// =============================================================================
// Comments, Ignore-Verbatim & Indented Embedded Line Emission
// =============================================================================

@(private = "file")
emit_comment :: #force_inline proc "contextless" (f: ^Formatter, cm: ^svelte.Comment) {
	ir.doc_comment_marker(f.b)
	emit_verbatim_raw(f.b, span_slice(f.src, cm.header.span))
}

@(private = "file")
emit_verbatim_node :: proc "contextless" (f: ^Formatter, node: svelte.Node) {
	span := svelte.node_span(node)
	emit_verbatim_raw(f.b, span_slice(f.src, span))
	mark_subtree_comments_node(f.b, node)
}

@(private = "file")
emit_verbatim_or_text :: #force_inline proc "contextless" (b: ^ir.Doc_Builder, s: string) {
	if len(s) == 0 {
		return
	}
	if contains_newline(s) {
		emit_verbatim_raw(b, s)
	} else {
		ir.doc_text(b, s)
	}
}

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
// Classification, Inline-Block Heuristics & Comment Guard
// =============================================================================

@(private = "file", require_results)
is_structural_svelte_element :: proc "contextless" (kind: svelte.Svelte_Element_Kind) -> bool {
	switch kind {
	case .Head, .Window, .Document, .Body, .Options, .Boundary:
		return true
	case .Unknown, .Element, .Component, .Fragment, .Self:
		return false
	}
	return false
}

@(private = "file", require_results)
element_is_inner_ws_sensitive :: proc "contextless" (elem: ^svelte.Element, mode: ir.Html_Whitespace_Mode) -> bool {
	if elem.namespace != .Html {
		if mode == .Strict {
			return true
		}
		if mode == .Ignore {
			return false
		}
		if elem.namespace == .Svg && (elem.lower_tag_name == "text" || elem.lower_tag_name == "tspan") {
			return true
		}
		return false
	}
	return fhtml.is_whitespace_sensitive_tag(elem.lower_tag_name, mode)
}

@(private = "file", require_results)
element_is_outer_block :: proc "contextless" (elem: ^svelte.Element, mode: ir.Html_Whitespace_Mode) -> bool {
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
	return fhtml.is_outer_block_tag(elem.lower_tag_name, mode)
}

// Returns true iff an `{#if}` block is a tight inline prose conditional such as
// `<p>You have {n} {#if n === 1}item{:else}items{/if}.</p>` where inserting newlines inside
// branches would introduce browser-visible whitespace.
@(private = "file", require_results)
can_emit_inline_if_block :: proc "contextless" (blk: ^svelte.If_Block) -> bool {
	if blk == nil {
		return false
	}
	if !branch_is_tight_inline(blk.consequent) {
		return false
	}
	cur := blk
	for cur.has_else {
		if len(cur.alternate) == 1 {
			if next_if, is_if := cur.alternate[0].(^svelte.If_Block); is_if && next_if != nil && next_if.is_else_if {
				if !branch_is_tight_inline(next_if.consequent) {
					return false
				}
				cur = next_if
				continue
			}
		}
		if !branch_is_tight_inline(cur.alternate) {
			return false
		}
		break
	}
	return true
}

@(private = "file", require_results)
can_emit_inline_each_block :: proc "contextless" (blk: ^svelte.Each_Block) -> bool {
	if blk == nil {
		return false
	}
	if !branch_is_tight_inline(blk.body) {
		return false
	}
	if blk.has_fallback && !branch_is_tight_inline(blk.fallback) {
		return false
	}
	return true
}

@(private = "file", require_results)
branch_is_tight_inline :: proc "contextless" (nodes: []svelte.Node) -> bool {
	if len(nodes) == 0 {
		return false
	}
	// If the branch starts or ends with a newline in source, treat it as a normal multiline block.
	if first_t, is_t := nodes[0].(^svelte.Text); is_t && first_t != nil {
		if contains_newline(first_t.raw) {
			return false
		}
	}
	if last_t, is_t := nodes[len(nodes) - 1].(^svelte.Text); is_t && last_t != nil {
		if contains_newline(last_t.raw) {
			return false
		}
	}

	has_non_ws := false
	for child in nodes {
		#partial switch n in child {
		case ^svelte.Text:
			if n == nil {
				continue
			}
			if contains_newline(n.raw) {
				return false
			}
			if !fhtml.is_all_html_ws(n.raw) {
				has_non_ws = true
			}
		case ^svelte.Expression_Tag, ^svelte.Html_Tag, ^svelte.Render_Tag:
			has_non_ws = true
		case ^svelte.Element:
			if n == nil || fhtml.is_outer_block_tag(n.lower_tag_name, .Css) {
				return false
			}
			has_non_ws = true
		case:
			// Comments, nested control-flow blocks, components, declarations -> multiline block.
			return false
		}
	}
	return has_non_ws
}

@(private = "file")
Container_Kind :: enum u8 {
	Block = 0,
	Component,
	Inline,
}

@(private = "file")
Children_Layout :: enum u8 {
	Ws_Only = 0,
	Pure_Block,
	Inline_Mixed,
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
classify_children_layout :: proc "contextless" (
	src: string,
	children: []svelte.Node,
	container: Container_Kind,
	mode: ir.Html_Whitespace_Mode,
) -> Children_Layout {
	first_non_ws_idx := -1
	last_non_ws_idx := -1
	for child, i in children {
		if t, is_t := child.(^svelte.Text); is_t {
			if t != nil && !fhtml.is_all_html_ws(t.raw) {
				return .Inline_Mixed
			}
			continue
		}
		if svelte.node_header(child) == nil {
			continue
		}
		if first_non_ws_idx < 0 {
			first_non_ws_idx = i
		}
		last_non_ws_idx = i
	}
	if first_non_ws_idx < 0 {
		return .Ws_Only
	}
	if mode == .Strict {
		return .Inline_Mixed
	}

	lead_ws := false
	if first_non_ws_idx > 0 {
		if t, is_t := children[0].(^svelte.Text); is_t && t != nil && len(t.raw) > 0 {
			lead_ws = true
		}
	}
	trail_ws := false
	if last_non_ws_idx + 1 < len(children) {
		if t, is_t := children[len(children) - 1].(^svelte.Text); is_t && t != nil && len(t.raw) > 0 {
			trail_ws = true
		}
	}

	has_non_ws := false
	prev_non_ws_is_block := true
	prev_is_comment := false
	prev_span := sp.SPAN_NONE

	for child, i in children {
		if is_ws_only_text(child) {
			continue
		}

		cur_is_block := false
		cur_is_structural := false
		cur_is_comment := false
		#partial switch n in child {
		case ^svelte.Element:
			if n == nil {
				continue
			}
			cur_is_block = element_is_outer_block(n, mode)
			cur_is_structural = cur_is_block
		case ^svelte.Svelte_Element:
			if n == nil {
				continue
			}
			if is_structural_svelte_element(n.element_kind) {
				cur_is_block = true
				cur_is_structural = true
			} else if n.element_kind == .Component || n.element_kind == .Self || n.element_kind == .Fragment {
				cur_is_block = (mode == .Ignore)
				cur_is_structural = true
			} else {
				cur_is_block = (mode == .Ignore)
				cur_is_structural = (mode == .Ignore)
			}
		case ^svelte.Component, ^svelte.Slot_Element:
			if svelte.node_header(child) == nil {
				continue
			}
			cur_is_block = (mode == .Ignore)
			cur_is_structural = true
		case ^svelte.Comment:
			if n == nil {
				continue
			}
			cur_is_comment = true
			cur_is_block = prev_non_ws_is_block
			cur_is_structural = true
		case ^svelte.Const_Tag, ^svelte.Let_Tag, ^svelte.Debug_Tag,
		     ^svelte.Await_Block, ^svelte.Key_Block, ^svelte.Snippet_Block,
		     ^svelte.Script_Block, ^svelte.Style_Block:
			if svelte.node_header(child) == nil {
				continue
			}
			cur_is_block = true
			cur_is_structural = true
		case ^svelte.If_Block:
			if n == nil {
				continue
			}
			if can_emit_inline_if_block(n) {
				return .Inline_Mixed
			}
			cur_is_block = true
			cur_is_structural = true
		case ^svelte.Each_Block:
			if n == nil {
				continue
			}
			if can_emit_inline_each_block(n) {
				return .Inline_Mixed
			}
			cur_is_block = true
			cur_is_structural = true
		case:
			return .Inline_Mixed
		}

		if !cur_is_structural {
			return .Inline_Mixed
		}

		// Inline / inline-block HTML elements (`<span>`, `<button>`, etc.) never stack components
		// as pure block children in `.Css` mode.
		if mode == .Css && container == .Inline && !cur_is_block {
			return .Inline_Mixed
		}

		// Component / slot containers in `.Css` mode avoid introducing edge whitespace next to
		// non-block children where none existed in source.
		if mode == .Css && container == .Component && !cur_is_block {
			if i == first_non_ws_idx && !lead_ws {
				return .Inline_Mixed
			}
			if i == last_non_ws_idx && !trail_ws {
				return .Inline_Mixed
			}
		}

		cur_span := svelte.node_span(child)

		// Between two adjacent non-block structural nodes (or comments adjacent to them) in `.Css` mode,
		// require existing HTML whitespace in source so `<A /><B />` or `<A /><!-- c --><B />` never
		// gains browser-visible whitespace, while `<A /> <B />` and `<A />\n<B />` stack cleanly.
		if has_non_ws && mode == .Css && ((!prev_non_ws_is_block && (!cur_is_block || cur_is_comment)) || (prev_is_comment && !cur_is_block)) {
			if !has_html_ws_between(src, prev_span.end, cur_span.start) {
				return .Inline_Mixed
			}
		}

		has_non_ws = true
		if !cur_is_comment {
			prev_non_ws_is_block = cur_is_block
		}
		prev_is_comment = cur_is_comment
		prev_span = cur_span
	}

	return .Pure_Block if has_non_ws else .Ws_Only
}

@(private = "file", require_results)
is_ws_only_text :: #force_inline proc "contextless" (node: svelte.Node) -> bool {
	t, is_t := node.(^svelte.Text)
	return is_t && (t == nil || fhtml.is_all_html_ws(t.raw))
}

@(private = "file", require_results)
all_children_are_html_ws :: proc "contextless" (children: []svelte.Node) -> bool {
	for child in children {
		if !is_ws_only_text(child) {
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
		"formatted Svelte comment count does not match input comment count",
	)
	return false
}

@(private = "file", require_results)
count_comments_in_nodes :: proc "contextless" (nodes: []svelte.Node) -> u32 {
	total: u32 = 0
	for child in nodes {
		total += count_comments_in_node(child)
	}
	return total
}

@(private = "file", require_results)
count_comments_in_node :: proc "contextless" (node: svelte.Node) -> u32 {
	#partial switch n in node {
	case ^svelte.Comment:
		return 1 if n != nil else 0
	case ^svelte.Element:
		return count_comments_in_nodes(n.children) if n != nil else 0
	case ^svelte.Component:
		return count_comments_in_nodes(n.children) if n != nil else 0
	case ^svelte.Svelte_Element:
		return count_comments_in_nodes(n.children) if n != nil else 0
	case ^svelte.Slot_Element:
		return count_comments_in_nodes(n.children) if n != nil else 0
	case ^svelte.If_Block:
		if n == nil {
			return 0
		}
		return count_comments_in_nodes(n.consequent) + count_comments_in_nodes(n.alternate)
	case ^svelte.Each_Block:
		if n == nil {
			return 0
		}
		return count_comments_in_nodes(n.body) + count_comments_in_nodes(n.fallback)
	case ^svelte.Await_Block:
		if n == nil {
			return 0
		}
		return count_comments_in_nodes(n.pending) +
			count_comments_in_nodes(n.then_body) +
			count_comments_in_nodes(n.catch_body)
	case ^svelte.Key_Block:
		return count_comments_in_nodes(n.body) if n != nil else 0
	case ^svelte.Snippet_Block:
		return count_comments_in_nodes(n.body) if n != nil else 0
	}
	return 0
}

@(private = "file")
mark_subtree_comments :: proc "contextless" (b: ^ir.Doc_Builder, nodes: []svelte.Node) {
	for child in nodes {
		mark_subtree_comments_node(b, child)
	}
}

@(private = "file")
mark_subtree_comments_node :: proc "contextless" (b: ^ir.Doc_Builder, node: svelte.Node) {
	#partial switch n in node {
	case ^svelte.Comment:
		if n != nil {
			ir.doc_comment_marker(b)
		}
	case ^svelte.Element:
		if n != nil {
			mark_subtree_comments(b, n.children)
		}
	case ^svelte.Component:
		if n != nil {
			mark_subtree_comments(b, n.children)
		}
	case ^svelte.Svelte_Element:
		if n != nil {
			mark_subtree_comments(b, n.children)
		}
	case ^svelte.Slot_Element:
		if n != nil {
			mark_subtree_comments(b, n.children)
		}
	case ^svelte.If_Block:
		if n != nil {
			mark_subtree_comments(b, n.consequent)
			mark_subtree_comments(b, n.alternate)
		}
	case ^svelte.Each_Block:
		if n != nil {
			mark_subtree_comments(b, n.body)
			mark_subtree_comments(b, n.fallback)
		}
	case ^svelte.Await_Block:
		if n != nil {
			mark_subtree_comments(b, n.pending)
			mark_subtree_comments(b, n.then_body)
			mark_subtree_comments(b, n.catch_body)
		}
	case ^svelte.Key_Block:
		if n != nil {
			mark_subtree_comments(b, n.body)
		}
	case ^svelte.Snippet_Block:
		if n != nil {
			mark_subtree_comments(b, n.body)
		}
	}
}

// =============================================================================
// Low-Level String, JS-Delimiter & Span Utilities
// =============================================================================

@(private = "file", require_results)
attr_static_raw :: proc "contextless" (attr: ^svelte.Attribute) -> (string, bool) {
	if attr == nil || !attr.has_value || len(attr.parts) != 1 {
		return "", false
	}
	t, is_t := attr.parts[0].(^svelte.Text)
	if !is_t || t == nil {
		return "", false
	}
	return t.raw, true
}

@(private = "file", require_results)
span_slice :: #force_inline proc "contextless" (src: string, s: sp.Span) -> string {
	if s == sp.SPAN_NONE || s.start > s.end || int(s.end) > len(src) {
		return ""
	}
	return src[s.start:s.end]
}

@(private = "file", require_results)
_is_js_ident_start :: #force_inline proc "contextless" (c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_' || c == '$'
}

@(private = "file", require_results)
_is_js_ident_part :: #force_inline proc "contextless" (c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '$'
}

// Consumes a simple canonical JS atom starting at `pos`:
// - Bare identifier or static/optional member chain (`count`, `node.id`, `a?.b`, `this.#x`)
// - Simple logical negation on ident/member (`!active`, `!node.disabled`)
// - Plain unsigned decimal integer (`0`, `42`)
@(private = "file", require_results)
_scan_simple_js_atom :: proc "contextless" (s: string, pos: int) -> (end: int, ok: bool) #no_bounds_check {
	n := len(s)
	if pos >= n {
		return pos, false
	}
	i := pos
	c0 := s[i]

	// Plain unsigned decimal integer (`0` or `[1-9][0-9]*`).
	if c0 >= '0' && c0 <= '9' {
		if c0 == '0' {
			if i + 1 < n && s[i + 1] >= '0' && s[i + 1] <= '9' {
				return pos, false
			}
			return i + 1, true
		}
		i += 1
		for i < n && s[i] >= '0' && s[i] <= '9' {
			i += 1
		}
		return i, true
	}

	// Optional single unary `!` before ident/member chain.
	if c0 == '!' {
		i += 1
		if i >= n || !_is_js_ident_start(s[i]) {
			return pos, false
		}
	} else if !_is_js_ident_start(c0) {
		return pos, false
	}

	// Leading identifier segment.
	i += 1
	for i < n && _is_js_ident_part(s[i]) {
		i += 1
	}

	// Zero or more `.ident`, `?.ident`, or `.#ident` member accesses.
	for i < n {
		if s[i] == '.' {
			i += 1
			if i < n && s[i] == '#' {
				i += 1
			}
			if i >= n || !_is_js_ident_start(s[i]) {
				return pos, false
			}
			i += 1
			for i < n && _is_js_ident_part(s[i]) {
				i += 1
			}
		} else if s[i] == '?' && i + 1 < n && s[i + 1] == '.' {
			i += 2
			if i < n && s[i] == '#' {
				i += 1
			}
			if i >= n || !_is_js_ident_start(s[i]) {
				return pos, false
			}
			i += 1
			for i < n && _is_js_ident_part(s[i]) {
				i += 1
			}
		} else {
			break
		}
	}
	return i, true
}

// Consumes one canonical binary/comparison/logical symbol operator at `pos`.
@(private = "file", require_results)
_scan_simple_js_binop :: proc "contextless" (s: string, pos: int) -> (end: int, ok: bool) #no_bounds_check {
	n := len(s)
	if pos >= n {
		return pos, false
	}
	c0 := s[pos]
	c1 := s[pos + 1] if pos + 1 < n else u8(0)
	c2 := s[pos + 2] if pos + 2 < n else u8(0)

	switch c0 {
	case '=':
		if c1 == '=' {
			if c2 == '=' {
				return pos + 3, true
			}
			return pos + 2, true
		}
	case '!':
		if c1 == '=' {
			if c2 == '=' {
				return pos + 3, true
			}
			return pos + 2, true
		}
	case '<', '>':
		if c1 == '=' {
			return pos + 2, true
		}
		return pos + 1, true
	case '+', '-', '*', '/', '%':
		return pos + 1, true
	case '&':
		if c1 == '&' {
			return pos + 2, true
		}
	case '|':
		if c1 == '|' {
			return pos + 2, true
		}
	case '?':
		if c1 == '?' {
			return pos + 2, true
		}
	}
	return pos, false
}

// Returns true iff `s` is guaranteed to format byte-for-byte identically under `fmt_js`.
@(private = "file", require_results)
is_canonical_simple_js_expr :: proc "contextless" (s: string, avail_line_width: int) -> bool #no_bounds_check {
	n := len(s)
	if n == 0 {
		return false
	}
	end1, ok1 := _scan_simple_js_atom(s, 0)
	if !ok1 {
		return false
	}
	if end1 == n {
		return true
	}

	// Single canonical `<atom> <op> <atom>` fitting comfortably on one line (`(s);` <= avail).
	if n + 4 > avail_line_width || s[end1] != ' ' {
		return false
	}
	op_end, op_ok := _scan_simple_js_binop(s, end1 + 1)
	if !op_ok || op_end >= n || s[op_end] != ' ' {
		return false
	}
	end2, ok2 := _scan_simple_js_atom(s, op_end + 1)
	return ok2 && end2 == n
}

// Extracts the full raw inner JS slice from a `{ ... }` tag span (optionally stripping a leading
// tag keyword like `@const`, `@html`, `@render`, `@attach`, or `...`), preserving leading/trailing
// JS comments that fall outside the AST node's `expr_span` / `decl_span`.
@(private = "file", require_results)
extract_brace_inner :: proc "contextless" (
	src: string,
	header_span: sp.Span,
	tag_prefix: string,
	fallback_span: sp.Span,
) -> string #no_bounds_check {
	full := span_slice(src, header_span)
	if len(full) >= 2 && full[0] == '{' && full[len(full) - 1] == '}' {
		inner := fhtml.trim_html_ws(full[1:len(full) - 1])
		if len(tag_prefix) > 0 {
			if has_prefix(inner, tag_prefix) {
				return fhtml.trim_html_ws(inner[len(tag_prefix):])
			}
		} else {
			return inner
		}
	}
	return fhtml.trim_html_ws(span_slice(src, fallback_span))
}

@(private = "file", require_results)
extract_directive_expr_inner :: proc "contextless" (
	src: string,
	header_span: sp.Span,
	fallback_span: sp.Span,
) -> string #no_bounds_check {
	full := span_slice(src, header_span)
	if eq := index_byte(full, '='); eq >= 0 && eq + 1 < len(full) {
		val := fhtml.trim_html_ws(full[eq + 1:])
		if len(val) >= 2 && val[0] == '{' && val[len(val) - 1] == '}' {
			return fhtml.trim_html_ws(val[1:len(val) - 1])
		}
	}
	return fhtml.trim_html_ws(span_slice(src, fallback_span))
}

// Strips a single top-level trailing statement `;` even when followed by trailing JS comments
// (e.g. `"const x = a; /* c */"` -> `"const x = a /* c */"`, `"42; // b"` -> `"42 // b"`).
@(private = "package", require_results)
strip_trailing_stmt_semi_arena :: proc "contextless" (a: ^arena.Arena, s: string) -> string #no_bounds_check {
	n := len(s)
	if n == 0 {
		return s
	}
	if s[n - 1] == ';' {
		return s[:n - 1]
	}
	if !contains_byte(s, ';') {
		return s
	}
	return _strip_trailing_stmt_semi_slow(a, s)
}

@(private = "file", cold, require_results)
_strip_trailing_stmt_semi_slow :: #force_no_inline proc "contextless" (a: ^arena.Arena, s: string) -> string #no_bounds_check {
	n := len(s)
	st := fhtml.js_lex_init()
	last_top_semi := -1
	depth := 0
	pos := 0
	for {
		k, tok_pos, next := fhtml.js_lex_next(&st, s, pos)
		if k == .EOF {
			break
		}
		pos = next
		if k == .Punct {
			c := s[tok_pos]
			if c == ';' && depth == 0 && st.tpl_depth == 0 {
				last_top_semi = tok_pos
				continue
			}
			last_top_semi = -1
			if c == '(' || c == '[' || c == '{' {
				depth += 1
			} else if c == ')' || c == ']' || c == '}' {
				if depth > 0 {
					depth -= 1
				}
			}
		} else {
			last_top_semi = -1
		}
	}

	if last_top_semi < 0 || a == nil {
		return s
	}
	buf, err := arena.alloc_slice(a, u8, n - 1)
	if err != nil {
		return s
	}
	copy(buf[:last_top_semi], s[:last_top_semi])
	copy(buf[last_top_semi:], s[last_top_semi + 1:])
	return string(buf)
}

@(private = "file", require_results)
contains_double_slash :: #force_inline proc "contextless" (s: string) -> bool #no_bounds_check {
	n := len(s)
	for i := 0; i + 1 < n; i += 1 {
		if s[i] == '/' && s[i + 1] == '/' {
			return true
		}
	}
	return false
}

// Returns true iff `s` ends inside an unclosed JS `//` single-line comment (so a closing `}`
// on the same line would be swallowed by the comment).
@(private = "package", require_results)
ends_with_js_line_comment :: #force_inline proc "contextless" (s: string) -> bool #no_bounds_check {
	if !contains_double_slash(s) {
		return false
	}
	return _ends_with_js_line_comment_slow(s)
}

@(private = "file", cold, require_results)
_ends_with_js_line_comment_slow :: #force_no_inline proc "contextless" (s: string) -> bool #no_bounds_check {
	st := fhtml.js_lex_init()
	pos := 0
	for {
		k, _, next := fhtml.js_lex_next(&st, s, pos)
		if k == .EOF {
			break
		}
		pos = next
	}
	return st.in_line_comment
}

@(private = "file", require_results)
strip_outer_parens_slice :: proc "contextless" (s: string) -> string #no_bounds_check {
	if len(s) >= 2 && s[0] == '(' && s[len(s) - 1] == ')' {
		return fhtml.trim_html_ws(s[1:len(s) - 1])
	}
	return s
}

// Returns true iff `s` starts with '(' and ends with the exact matching ')' at `len(s) - 1`,
// skipping JS string literals, template literals, regex literals, and comments.
@(private = "package", require_results)
has_matching_outer_parens :: proc "contextless" (s: string) -> bool #no_bounds_check {
	n := len(s)
	if n < 2 || s[0] != '(' || s[n - 1] != ')' {
		return false
	}
	st := fhtml.js_lex_init()
	depth := 0
	pos := 0
	for {
		k, tok_pos, next := fhtml.js_lex_next(&st, s, pos)
		if k == .EOF {
			break
		}
		pos = next
		if k == .Punct {
			c := s[tok_pos]
			if c == '(' {
				depth += 1
			} else if c == ')' {
				depth -= 1
				if depth == 0 {
					return tok_pos == n - 1
				}
				if depth < 0 {
					return false
				}
			}
		}
	}
	return false
}

// Verifies balanced `{}` / `()` / `[]` delimiters in JS/TS snippet `s`
// (respecting strings, template literals, regex literals, and comments).
@(private = "package", require_results)
has_balanced_js_delims :: proc "contextless" (s: string) -> bool #no_bounds_check {
	st := fhtml.js_lex_init()
	braces := 0
	parens := 0
	brackets := 0
	pos := 0
	for {
		k, tok_pos, next := fhtml.js_lex_next(&st, s, pos)
		if k == .EOF {
			break
		}
		pos = next
		if k == .Punct {
			switch s[tok_pos] {
			case '{':
				braces += 1
			case '}':
				braces -= 1
				if braces < 0 {
					return false
				}
			case '(':
				parens += 1
			case ')':
				parens -= 1
				if parens < 0 {
					return false
				}
			case '[':
				brackets += 1
			case ']':
				brackets -= 1
				if brackets < 0 {
					return false
				}
			}
		}
	}
	return braces == 0 && parens == 0 && brackets == 0 &&
		st.quote == 0 && !st.in_block_comment && !st.in_regex && !st.in_tpl_text && st.tpl_depth == 0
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
has_prefix :: proc "contextless" (s: string, prefix: string) -> bool #no_bounds_check {
	if len(s) < len(prefix) {
		return false
	}
	for i in 0 ..< len(prefix) {
		if s[i] != prefix[i] {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
contains_substr :: proc "contextless" (s: string, sub: string) -> bool #no_bounds_check {
	n := len(s)
	m := len(sub)
	if m == 0 {
		return true
	}
	if n < m {
		return false
	}
	limit := n - m
	for i := 0; i <= limit; i += 1 {
		if s[i] != sub[0] {
			continue
		}
		matched := true
		for j in 1 ..< m {
			if s[i + j] != sub[j] {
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
