#+vet explicit-allocators
package fmt_xml

import "core:mem"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import ir "mimir_fmt:ir"
import xml "../../xml"

@(private = "file")
MAX_FMT_DEPTH :: u32(512)

@(private = "file")
Formatter :: struct {
	b:               ^ir.Doc_Builder,
	src:             string,
	depth:           u32,
	depth_limit_hit: bool,
}

// Formats an XML 1.0 (+ Namespaces 1.0) document using `mimir_fmt:ir` and `packages/xml`.
// Semantic-safe: preserves XML declarations, PIs, DOCTYPEs, CDATA, comments, `xml:space="preserve"`,
// mixed content boundaries, raw attribute entity escapes, and `<!-- mimir-fmt-ignore -->` targets.
// If `out_arena != nil`, allocates `res.output` in `out_arena`; otherwise allocates on `alloc`.
@(require_results)
format_xml :: proc(
	src: string,
	opts: ir.Format_Options = ir.DEFAULT_FORMAT_OPTIONS,
	out_arena: ^arena.Arena = nil,
	diags: ^diag.Diag_Bag = nil,
	source_id: sp.Source_Id = sp.SOURCE_ID_NONE,
	alloc: mem.Allocator = context.allocator,
	scratch_arena: ^arena.Arena = nil,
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
			emit_fmt_diag(diags, source_id, ir.DIAG_F_OOM, "fmt.oom", "failed to initialize XML formatter scratch arena")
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

	sf, sf_err := source.from_string(source_id, "<xml>", src, {})
	if sf_err != nil {
		emit_fmt_diag(diags, source_id, ir.DIAG_F_PARSE_ERROR, "fmt.source_too_large", "XML input exceeds maximum supported source length")
		return ir.Format_Result{
			ok                   = false,
			skipped_syntax_error = true,
		}
	}

	parse_bag: diag.Diag_Bag
	parse_bag_ptr: ^diag.Diag_Bag = nil
	if diags != nil {
		if bag_err := diag.bag_init(&parse_bag, {}, scratch_alloc); bag_err != .None {
			emit_fmt_diag(diags, source_id, ir.DIAG_F_OOM, "fmt.oom", "failed to initialize XML parse diagnostic bag")
			return ir.Format_Result{ok = false}
		}
		parse_bag_ptr = &parse_bag
	}

	parse_res := xml.parse(active_scratch, &sf, parse_bag_ptr, xml.XML_OPTIONS_DEFAULT)
	if parse_res.oom_hit {
		if diags != nil && parse_bag_ptr != nil {
			_ = diag.bag_merge_cloned(diags, parse_bag_ptr)
		}
		emit_fmt_diag(diags, source_id, ir.DIAG_F_OOM, "fmt.oom", "arena exhausted while parsing XML")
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
		b   = &b,
		src = src,
	}
	emit_document(&f, doc)

	if f.depth_limit_hit {
		emit_fmt_diag(diags, source_id, ir.DIAG_F_DEPTH_LIMIT, "fmt.depth_limit", "XML nesting depth exceeded formatter limit")
		return ir.Format_Result{
			comments_in  = comments_in,
			comments_out = b.comment_count,
			ok           = false,
		}
	}
	if b.oom_hit {
		emit_fmt_diag(diags, source_id, ir.DIAG_F_OOM, "fmt.oom", "arena exhausted while building XML Doc-IR")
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
		emit_fmt_diag(diags, source_id, ir.DIAG_F_OOM, "fmt.oom", "failed to print XML Doc-IR")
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
// Document & Node Emission
// =============================================================================

@(private = "file")
emit_document :: proc(f: ^Formatter, doc: ^xml.Document) {
	has_emitted := false
	prev_span := sp.SPAN_NONE
	ignore_next := false

	for child in doc.children {
		if f.depth_limit_hit || f.b.oom_hit {
			return
		}
		if t, is_text := child.(^xml.Text); is_text && is_ignorable_ws_text(t) {
			continue
		}

		cur_span := xml.node_span(child)
		if has_emitted {
			if ir.has_blank_line_between(f.src, prev_span.end, cur_span.start) {
				ir.doc_empty_line(f.b)
			} else {
				ir.doc_hardline(f.b)
			}
		}

		#partial switch n in child {
		case ^xml.Xml_Decl:
			if n != nil {
				emit_verbatim_raw(f.b, span_slice(f.src, n.header.span))
				ignore_next = false
				has_emitted = true
				prev_span = cur_span
			}
		case ^xml.Doctype:
			if n != nil {
				emit_verbatim_raw(f.b, span_slice(f.src, n.header.span))
				ignore_next = false
				has_emitted = true
				prev_span = cur_span
			}
		case ^xml.Processing_Instruction:
			if n != nil {
				emit_verbatim_raw(f.b, span_slice(f.src, n.header.span))
				ignore_next = false
				has_emitted = true
				prev_span = cur_span
			}
		case ^xml.Comment:
			if n != nil {
				emit_comment(f, n)
				if ir.has_ignore_directive(n.data) {
					ignore_next = true
				}
				has_emitted = true
				prev_span = cur_span
			}
		case ^xml.Element:
			if n != nil {
				if ignore_next {
					emit_verbatim_element(f, n)
					ignore_next = false
				} else {
					emit_element(f, n)
				}
				has_emitted = true
				prev_span = cur_span
			}
		case ^xml.Cdata:
			if n != nil {
				emit_verbatim_raw(f.b, span_slice(f.src, n.header.span))
				ignore_next = false
				has_emitted = true
				prev_span = cur_span
			}
		case ^xml.Text:
			if n != nil {
				emit_verbatim_raw(f.b, n.raw)
				ignore_next = false
				has_emitted = true
				prev_span = cur_span
			}
		}
	}
}

@(private = "file")
emit_element :: proc(f: ^Formatter, elem: ^xml.Element) {
	if elem == nil || f.b.oom_hit {
		return
	}
	if f.depth >= MAX_FMT_DEPTH {
		f.depth_limit_hit = true
		return
	}
	f.depth += 1
	defer f.depth -= 1

	// Respect `xml:space="preserve"`: preserve descendant whitespace and content verbatim.
	if has_xml_space_preserve(elem) {
		body_raw := span_slice(f.src, elem.body_span)
		if len(elem.children) == 0 && len(body_raw) == 0 {
			emit_open_tag(f, elem, self_closing = true)
			return
		}
		emit_open_tag(f, elem, self_closing = false)
		emit_verbatim_raw(f.b, body_raw)
		mark_subtree_comments(f.b, elem.children)
		emit_close_tag(f.b, elem.qualified_name)
		return
	}

	if len(elem.children) == 0 {
		emit_open_tag(f, elem, self_closing = true)
		return
	}

	elem_count := 0
	comment_count := 0
	pi_count := 0
	cdata_count := 0
	non_ws_text_count := 0
	ws_text_count := 0
	ws_has_newline := false

	for child in elem.children {
		#partial switch n in child {
		case ^xml.Element:
			if n != nil {
				elem_count += 1
			}
		case ^xml.Comment:
			if n != nil {
				comment_count += 1
			}
		case ^xml.Processing_Instruction:
			if n != nil {
				pi_count += 1
			}
		case ^xml.Cdata:
			if n != nil {
				cdata_count += 1
			}
		case ^xml.Text:
			if n != nil {
				if is_ignorable_ws_text(n) {
					ws_text_count += 1
					if contains_newline(n.raw) {
						ws_has_newline = true
					}
				} else {
					non_ws_text_count += 1
				}
			}
		}
	}

	// Whitespace-only element body (no elements, comments, PIs, CDATA, or non-ws text).
	if elem_count == 0 && comment_count == 0 && pi_count == 0 && cdata_count == 0 && non_ws_text_count == 0 {
		if ws_has_newline {
			emit_open_tag(f, elem, self_closing = true)
			return
		}
		// Single-line meaningful whitespace (e.g. `<sep> </sep>`): preserve verbatim.
		emit_open_tag(f, elem, self_closing = false)
		for child in elem.children {
			if t, ok := child.(^xml.Text); ok && t != nil {
				emit_verbatim_raw(f.b, t.raw)
			}
		}
		emit_close_tag(f.b, elem.qualified_name)
		return
	}

	// Single text child (no elements, comments, PIs, or CDATA).
	if elem_count == 0 && comment_count == 0 && pi_count == 0 && cdata_count == 0 && non_ws_text_count == 1 && ws_text_count == 0 {
		emit_open_tag(f, elem, self_closing = false)
		if t, ok := elem.children[0].(^xml.Text); ok && t != nil {
			emit_verbatim_raw(f.b, t.raw)
		}
		emit_close_tag(f.b, elem.qualified_name)
		return
	}

	// Single CDATA child with no surrounding whitespace.
	if len(elem.children) == 1 && cdata_count == 1 {
		emit_open_tag(f, elem, self_closing = false)
		if cd, ok := elem.children[0].(^xml.Cdata); ok && cd != nil {
			emit_verbatim_raw(f.b, span_slice(f.src, cd.header.span))
		}
		emit_close_tag(f.b, elem.qualified_name)
		return
	}

	// Mixed content or inline CDATA: NEVER inject artificial whitespace/newlines around inline children.
	is_mixed := non_ws_text_count > 0 ||
		(cdata_count > 0 && elem_count > 0) ||
		(cdata_count > 0 && !ws_has_newline)

	if is_mixed {
		emit_open_tag(f, elem, self_closing = false)
		emit_mixed_children(f, elem.children)
		emit_close_tag(f.b, elem.qualified_name)
		return
	}

	// Pure element / comment / PI / block CDATA children: indent cleanly.
	emit_open_tag(f, elem, self_closing = false)
	ind := ir.doc_indent_begin(f.b)
	emit_block_children(f, elem.children)
	ir.doc_indent_end(f.b, ind)
	ir.doc_hardline(f.b)
	emit_close_tag(f.b, elem.qualified_name)
}

@(private = "file")
emit_mixed_children :: proc(f: ^Formatter, children: []xml.Node) {
	ignore_next := false
	for child in children {
		if f.depth_limit_hit || f.b.oom_hit {
			return
		}
		#partial switch n in child {
		case ^xml.Text:
			if n != nil {
				emit_verbatim_raw(f.b, n.raw)
				if !is_ignorable_ws_text(n) {
					ignore_next = false
				}
			}
		case ^xml.Cdata:
			if n != nil {
				emit_verbatim_raw(f.b, span_slice(f.src, n.header.span))
				ignore_next = false
			}
		case ^xml.Comment:
			if n != nil {
				emit_comment(f, n)
				if ir.has_ignore_directive(n.data) {
					ignore_next = true
				}
			}
		case ^xml.Processing_Instruction:
			if n != nil {
				emit_verbatim_raw(f.b, span_slice(f.src, n.header.span))
				ignore_next = false
			}
		case ^xml.Element:
			if n != nil {
				if ignore_next {
					emit_verbatim_element(f, n)
					ignore_next = false
				} else {
					emit_element(f, n)
				}
			}
		}
	}
}

@(private = "file")
emit_block_children :: proc(f: ^Formatter, children: []xml.Node) {
	has_emitted := false
	prev_span := sp.SPAN_NONE
	ignore_next := false

	for child in children {
		if f.depth_limit_hit || f.b.oom_hit {
			return
		}
		if t, is_text := child.(^xml.Text); is_text && is_ignorable_ws_text(t) {
			continue
		}

		cur_span := xml.node_span(child)
		if !has_emitted {
			ir.doc_hardline(f.b)
		} else if ir.has_blank_line_between(f.src, prev_span.end, cur_span.start) {
			ir.doc_empty_line(f.b)
		} else {
			ir.doc_hardline(f.b)
		}

		#partial switch n in child {
		case ^xml.Element:
			if n != nil {
				if ignore_next {
					emit_verbatim_element(f, n)
					ignore_next = false
				} else {
					emit_element(f, n)
				}
				has_emitted = true
				prev_span = cur_span
			}
		case ^xml.Comment:
			if n != nil {
				emit_comment(f, n)
				if ir.has_ignore_directive(n.data) {
					ignore_next = true
				}
				has_emitted = true
				prev_span = cur_span
			}
		case ^xml.Processing_Instruction:
			if n != nil {
				emit_verbatim_raw(f.b, span_slice(f.src, n.header.span))
				ignore_next = false
				has_emitted = true
				prev_span = cur_span
			}
		case ^xml.Cdata:
			if n != nil {
				emit_verbatim_raw(f.b, span_slice(f.src, n.header.span))
				ignore_next = false
				has_emitted = true
				prev_span = cur_span
			}
		case ^xml.Text:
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
// Tag & Attribute Emission
// =============================================================================

@(private = "file")
emit_open_tag :: proc(f: ^Formatter, elem: ^xml.Element, self_closing: bool) {
	b := f.b
	ns_len := len(elem.namespaces)
	attr_len := len(elem.attrs)

	if ns_len == 0 && attr_len == 0 {
		ir.doc_text(b, "<")
		ir.doc_text(b, elem.qualified_name)
		if self_closing {
			ir.doc_text(b, " />")
		} else {
			ir.doc_text(b, ">")
		}
		return
	}

	g := ir.doc_group_begin(b)
	ir.doc_text(b, "<")
	ir.doc_text(b, elem.qualified_name)

	ind := ir.doc_indent_begin(b)
	ns_i := 0
	attr_i := 0
	for ns_i < ns_len || attr_i < attr_len {
		use_ns := false
		if ns_i < ns_len && attr_i < attr_len {
			use_ns = elem.namespaces[ns_i].span.start < elem.attrs[attr_i].span.start
		} else if ns_i < ns_len {
			use_ns = true
		}

		ir.doc_line(b)
		if use_ns {
			emit_ns_decl(f, &elem.namespaces[ns_i])
			ns_i += 1
		} else {
			emit_attr(f, &elem.attrs[attr_i])
			attr_i += 1
		}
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
emit_close_tag :: #force_inline proc "contextless" (b: ^ir.Doc_Builder, qualified_name: string) {
	ir.doc_text(b, "</")
	ir.doc_text(b, qualified_name)
	ir.doc_text(b, ">")
}

@(private = "file")
emit_attr :: proc "contextless" (f: ^Formatter, attr: ^xml.Attribute) {
	b := f.b
	ir.doc_text(b, attr.qualified_name)
	ir.doc_text(b, "=")
	emit_quoted_raw_value(b, attr.raw_value)
}

@(private = "file")
emit_ns_decl :: proc "contextless" (f: ^Formatter, decl: ^xml.Namespace_Decl) #no_bounds_check {
	b := f.b
	raw := span_slice(f.src, decl.span)

	eq_idx := -1
	for i in 0 ..< len(raw) {
		if raw[i] == '=' {
			eq_idx = i
			break
		}
	}
	if eq_idx > 0 {
		name := trim_trailing_xml_ws(raw[:eq_idx])
		q_start := -1
		for i := eq_idx + 1; i < len(raw); i += 1 {
			if raw[i] == '"' || raw[i] == '\'' {
				q_start = i
				break
			}
		}
		if q_start >= 0 && q_start + 1 < len(raw) && raw[len(raw) - 1] == raw[q_start] {
			raw_val := raw[q_start + 1:len(raw) - 1]
			ir.doc_text(b, name)
			ir.doc_text(b, "=")
			emit_quoted_raw_value(b, raw_val)
			return
		}
	}

	// Fallback if span is unavailable: emit reconstructed xmlns declaration.
	if len(decl.prefix) == 0 {
		ir.doc_text(b, "xmlns=")
	} else {
		ir.doc_text(b, "xmlns:")
		ir.doc_text(b, decl.prefix)
		ir.doc_text(b, "=")
	}
	emit_quoted_raw_value(b, decl.uri)
}

@(private = "file")
emit_quoted_raw_value :: proc "contextless" (b: ^ir.Doc_Builder, raw_val: string) {
	// Normalize to double quotes unless raw_val contains literal '"', preserving original raw entity escapes.
	quote := "'" if contains_byte(raw_val, '"') else "\""
	ir.doc_text(b, quote)
	if len(raw_val) > 0 {
		if contains_newline(raw_val) {
			ir.doc_verbatim(b, normalize_eol_arena(b, raw_val))
		} else {
			ir.doc_text(b, raw_val)
		}
	}
	ir.doc_text(b, quote)
}

@(private = "file")
emit_comment :: #force_inline proc "contextless" (f: ^Formatter, cm: ^xml.Comment) {
	ir.doc_comment_marker(f.b)
	emit_verbatim_raw(f.b, span_slice(f.src, cm.header.span))
}

@(private = "file")
emit_verbatim_element :: proc "contextless" (f: ^Formatter, elem: ^xml.Element) {
	emit_verbatim_raw(f.b, span_slice(f.src, elem.header.span))
	mark_subtree_comments(f.b, elem.children)
}

// Normalizes CRLF / bare CR to LF inside `b.a` (XML 1.0 §2.11 end-of-line handling).
// Zero-allocation fast path when `s` contains no '\r'.
@(private = "file", require_results)
normalize_eol_arena :: proc "contextless" (b: ^ir.Doc_Builder, s: string) -> string #no_bounds_check {
	if !contains_byte(s, '\r') || b.oom_hit || b.a == nil {
		return s
	}
	buf, err := arena.alloc_slice(b.a, u8, len(s))
	if err != nil {
		b.oom_hit = true
		return ""
	}
	bytes := transmute([]u8)s
	w := 0
	for i := 0; i < len(bytes); i += 1 {
		c := bytes[i]
		if c == '\r' {
			if i + 1 < len(bytes) && bytes[i + 1] == '\n' {
				continue
			}
			buf[w] = '\n'
			w += 1
		} else {
			buf[w] = c
			w += 1
		}
	}
	return string(buf[:w])
}

// Emits raw text verbatim (normalizing CRLF/CR to LF per XML 1.0 §2.11), splitting at the first '\n'
// via `doc_literal_line` so preceding single-line open-tag groups measure only up to the first newline
// instead of forcing a break.
@(private = "file")
emit_verbatim_raw :: proc "contextless" (b: ^ir.Doc_Builder, raw_s: string) #no_bounds_check {
	if len(raw_s) == 0 {
		return
	}
	s := normalize_eol_arena(b, raw_s)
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
// Comment Guard & Classification Helpers
// =============================================================================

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
		"formatted XML comment count does not match input comment count",
	)
	return false
}

@(private = "file", require_results)
count_comments_in_nodes :: proc "contextless" (nodes: []xml.Node) -> u32 {
	total: u32 = 0
	for child in nodes {
		#partial switch n in child {
		case ^xml.Comment:
			if n != nil {
				total += 1
			}
		case ^xml.Element:
			if n != nil {
				total += count_comments_in_nodes(n.children)
			}
		}
	}
	return total
}

@(private = "file")
mark_subtree_comments :: proc "contextless" (b: ^ir.Doc_Builder, nodes: []xml.Node) {
	for child in nodes {
		#partial switch n in child {
		case ^xml.Comment:
			if n != nil {
				ir.doc_comment_marker(b)
			}
		case ^xml.Element:
			if n != nil {
				mark_subtree_comments(b, n.children)
			}
		}
	}
}

@(private = "file", require_results)
is_ignorable_ws_text :: #force_inline proc "contextless" (t: ^xml.Text) -> bool {
	return t != nil && (.Whitespace_Only in t.header.flags) && !t.has_entities
}

@(private = "file", require_results)
has_xml_space_preserve :: #force_inline proc "contextless" (elem: ^xml.Element) -> bool {
	val, ok := xml.element_attr_value(elem, "xml:space")
	return ok && val == "preserve"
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
trim_trailing_xml_ws :: proc "contextless" (s: string) -> string #no_bounds_check {
	end := len(s)
	for end > 0 {
		c := s[end - 1]
		if c != ' ' && c != '\t' && c != '\n' && c != '\r' {
			break
		}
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
