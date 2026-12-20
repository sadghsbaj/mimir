#+vet explicit-allocators
package fmt_js

import "mimir:ast"
import sp "mimir:span"
import ir "mimir_fmt:ir"

// =============================================================================
// JSX Elements & Fragments
// =============================================================================

@(private = "package")
_emit_jsx_element :: proc "contextless" (f: ^Formatter, el: ^ast.Jsx_Element) {
	if el == nil || f.b.oom_hit {
		return
	}

	_emit_jsx_opening_element(f, &el.opening_element)
	if el.opening_element.self_closing || !el.has_closing {
		return
	}

	_emit_jsx_children(f, el.children, el.opening_element.span.end, el.closing_element.span.start)
	_emit_jsx_closing_element(f, &el.closing_element)
}

@(private = "package")
_emit_jsx_fragment :: proc "contextless" (f: ^Formatter, frag: ^ast.Jsx_Fragment) {
	if frag == nil || f.b.oom_hit {
		return
	}
	ir.doc_text(&f.b, "<>")
	_emit_jsx_children(f, frag.children, frag.opening_span.end, frag.closing_span.start)
	ir.doc_text(&f.b, "</>")
}

@(private = "file")
_emit_jsx_opening_element :: proc "contextless" (f: ^Formatter, open: ^ast.Jsx_Opening_Element) {
	g := ir.doc_group_begin(&f.b)
	ir.doc_text(&f.b, "<")
	_emit_jsx_element_name(f, open.name)
	if open.type_arguments != nil {
		_emit_ts_type_parameter_instantiation(f, open.type_arguments)
	}

	if len(open.attributes) > 0 {
		ind := ir.doc_indent_begin(&f.b)
		prev_end := ast.jsx_element_name_span(open.name).end
		if open.type_arguments != nil {
			prev_end = open.type_arguments.span.end
		}
		for &attr in open.attributes {
			ir.doc_line(&f.b)
			_, _, _ = _emit_comments_in_range(f, prev_end, attr.span.start, .Leading)
			_emit_jsx_attribute(f, &attr)
			prev_end = attr.span.end
		}
		ir.doc_indent_end(&f.b, ind)
		if open.self_closing {
			ir.doc_line(&f.b)
			ir.doc_text(&f.b, "/>")
		} else {
			ir.doc_softline(&f.b)
			ir.doc_text(&f.b, ">")
		}
	} else {
		if open.self_closing {
			ir.doc_text(&f.b, " />")
		} else {
			ir.doc_text(&f.b, ">")
		}
	}

	ir.doc_group_end(&f.b, g)
}

@(private = "file")
_emit_jsx_closing_element :: proc "contextless" (f: ^Formatter, close: ^ast.Jsx_Closing_Element) {
	ir.doc_text(&f.b, "</")
	_emit_jsx_element_name(f, close.name)
	ir.doc_text(&f.b, ">")
}

@(private = "file")
_emit_jsx_element_name :: proc "contextless" (f: ^Formatter, name: ast.Jsx_Element_Name) {
	switch n in name {
	case ast.Jsx_Identifier:
		ir.doc_text(&f.b, n.name)
	case ^ast.Ident_Ref:
		if n != nil {
			ir.doc_text(&f.b, n.name)
		}
	case ^ast.Jsx_Namespaced_Name:
		_emit_jsx_namespaced_name(f, n)
	case ^ast.Jsx_Member_Expression:
		_emit_jsx_member_expr(f, n)
	case ^ast.This_Expr:
		ir.doc_text(&f.b, "this")
	}
}

@(private = "file")
_emit_jsx_namespaced_name :: proc "contextless" (f: ^Formatter, ns: ^ast.Jsx_Namespaced_Name) {
	if ns == nil {
		return
	}
	ir.doc_text(&f.b, ns.namespace.name)
	ir.doc_text(&f.b, ":")
	ir.doc_text(&f.b, ns.name.name)
}

@(private = "file")
_emit_jsx_member_expr :: proc "contextless" (f: ^Formatter, m: ^ast.Jsx_Member_Expression) {
	if m == nil {
		return
	}
	switch obj in m.object {
	case ^ast.Ident_Ref:
		if obj != nil {
			ir.doc_text(&f.b, obj.name)
		}
	case ^ast.Jsx_Member_Expression:
		_emit_jsx_member_expr(f, obj)
	case ^ast.This_Expr:
		ir.doc_text(&f.b, "this")
	}
	ir.doc_text(&f.b, ".")
	ir.doc_text(&f.b, m.property.name)
}

@(private = "file")
_emit_jsx_attribute :: proc "contextless" (f: ^Formatter, attr: ^ast.Jsx_Attribute_Item) {
	if attr.kind == .Spread {
		if attr.value.spread != nil {
			sp_node := attr.value.spread
			_ = _emit_leading_comments(f, rawptr(sp_node), sp_node.span.start)
			ir.doc_text(&f.b, "{...")
			_emit_expr_allow_assign(f, sp_node.argument)
			ir.doc_text(&f.b, "}")
			_ = _emit_trailing_comments(f, rawptr(sp_node))
		}
		return
	}

	if attr.is_namespaced {
		_emit_jsx_namespaced_name(f, attr.name.namespaced)
	} else {
		ir.doc_text(&f.b, attr.name.ident)
	}

	switch attr.kind {
	case .Boolean, .Spread:
		// No value.
	case .String:
		ir.doc_text(&f.b, "=")
		_emit_jsx_string_attr(f, attr.value_span)
	case .Expr:
		ir.doc_text(&f.b, "=")
		_emit_jsx_expr_container(f, attr.value.expr, attr.value_span)
	case .Element:
		ir.doc_text(&f.b, "=")
		_emit_jsx_element(f, attr.value.element)
	case .Fragment:
		ir.doc_text(&f.b, "=")
		_emit_jsx_fragment(f, attr.value.fragment)
	}
}

@(private = "file")
_emit_jsx_expr_container :: proc "contextless" (f: ^Formatter, expr: ast.Expr, container_span: sp.Span) {
	if expr == nil {
		// Empty JSX expression container `{}` or `{/* comment */}` (Prettier/Biome style: no extra spaces inside `{/* ... */}`).
		inner_start := container_span.start + 1
		inner_end := container_span.end - 1 if container_span.end > container_span.start else container_span.end
		if !_has_unemitted_comment_in_range(f, inner_start, inner_end) {
			ir.doc_text(&f.b, "{}")
			return
		}
		has_line_or_nl := false
		idx := _lower_bound_comment(f.comments, inner_start)
		for i := idx; i < len(f.comments); i += 1 {
			c := f.comments[i]
			if c.span.start >= inner_end {
				break
			}
			if c.span.end <= inner_end && !f.emitted_comments[i] {
				if c.kind == .Line || _has_newline_or_cr(_slice(f, c.span)) {
					has_line_or_nl = true
					break
				}
			}
		}
		if has_line_or_nl {
			ir.doc_text(&f.b, "{")
			ind := ir.doc_indent_begin(&f.b)
			ir.doc_hardline(&f.b)
			_emit_dangling_comment_lines(f, inner_start, inner_end)
			ir.doc_indent_end(&f.b, ind)
			ir.doc_hardline(&f.b)
			ir.doc_text(&f.b, "}")
		} else {
			ir.doc_text(&f.b, "{")
			first := true
			for i := idx; i < len(f.comments); i += 1 {
				c := f.comments[i]
				if c.span.start >= inner_end {
					break
				}
				if c.span.end <= inner_end && !f.emitted_comments[i] {
					if !first {
						ir.doc_space(&f.b)
					}
					_ = _emit_comment_idx(f, u32(i))
					first = false
				}
			}
			ir.doc_text(&f.b, "}")
		}
		return
	}
	expr_span := ast.expr_span(expr)
	close_pos := container_span.end - 1 if container_span.end > container_span.start else container_span.end
	has_line_c := _has_line_comment_in_range(f, container_span.start + 1, close_pos)
	if has_line_c {
		g := ir.doc_group_begin(&f.b)
		ir.doc_text(&f.b, "{")
		ind := ir.doc_indent_begin(&f.b)
		_, _, _ = _emit_comments_in_range(f, container_span.start + 1, expr_span.start, .Leading)
		_emit_expr_allow_assign(f, expr)
		if _has_unemitted_comment_in_range(f, expr_span.end, close_pos) {
			_, _, _ = _emit_comments_in_range(f, expr_span.end, close_pos, .Trailing)
		}
		ir.doc_indent_end(&f.b, ind)
		ir.doc_softline(&f.b)
		ir.doc_text(&f.b, "}")
		ir.doc_group_end(&f.b, g)
	} else {
		ir.doc_text(&f.b, "{")
		_, _, _ = _emit_comments_in_range(f, container_span.start + 1, expr_span.start, .Leading)
		_emit_expr_allow_assign(f, expr)
		if _has_unemitted_comment_in_range(f, expr_span.end, close_pos) {
			_, _, _ = _emit_comments_in_range(f, expr_span.end, close_pos, .Trailing)
		}
		ir.doc_text(&f.b, "}")
	}
}

// =============================================================================
// JSX Children & Whitespace-Safe Layout
// =============================================================================

@(private = "file")
_emit_jsx_children :: proc "contextless" (
	f: ^Formatter,
	children: []ast.Jsx_Child,
	open_end: u32,
	close_start: u32,
) {
	_ = open_end
	_ = close_start
	if len(children) == 0 {
		return
	}

	// Classify children to decide between inline whitespace-sensitive layout vs multi-line indented layout.
	first_meaningful := -1
	last_meaningful := -1
	has_text := false
	has_only_trivia := false
	has_multiline_text := false

	for ch, i in children {
		if ch.kind == .Text {
			if ch.only_trivia {
				has_only_trivia = true
				continue
			}
			has_text = true
			if _has_newline_or_cr(ch.payload.text) {
				has_multiline_text = true
			}
		}
		if first_meaningful < 0 {
			first_meaningful = i
		}
		last_meaningful = i
	}

	if first_meaningful < 0 {
		// All children were pure whitespace trivia -> empty element `<Foo></Foo>`.
		return
	}

	// Pure non-text children (elements, fragments, expressions, spreads): safe to wrap freely with Wadler-Lindig!
	if !has_text {
		g := ir.doc_hard_group_begin(&f.b) if has_only_trivia else ir.doc_group_begin(&f.b)
		ind := ir.doc_indent_begin(&f.b)
		ir.doc_softline(&f.b)

		emitted_any := false
		pending_blank := false
		for i in first_meaningful ..= last_meaningful {
			ch := children[i]
			if ch.kind == .Text && ch.only_trivia {
				if ir.count_newlines_between(ch.payload.text, 0, u32(len(ch.payload.text))) >= 2 {
					pending_blank = true
				}
				continue
			}
			if emitted_any {
				if pending_blank {
					ir.doc_empty_line(&f.b)
				} else {
					ir.doc_softline(&f.b)
				}
				pending_blank = false
			}
			_emit_jsx_non_text_child(f, ch)
			emitted_any = true
		}

		ir.doc_indent_end(&f.b, ind)
		ir.doc_softline(&f.b)
		ir.doc_group_end(&f.b, g)
		return
	}

	// Single-line mixed text/inline children (e.g. `<div>Hello <b>world</b>!</div>`, `<span> </span>`):
	// emit inline with exact whitespace preservation so spaces are never lost or altered!
	if !has_only_trivia && !has_multiline_text {
		for i in first_meaningful ..= last_meaningful {
			ch := children[i]
			if ch.kind == .Text {
				ir.doc_text(&f.b, ch.payload.text)
			} else {
				_emit_jsx_non_text_child(f, ch)
			}
		}
		return
	}

	// Multi-line mixed content: break cleanly at `only_trivia` boundaries (preserving at most 1 blank line),
	// keep adjacent non-trivia siblings (like `Hello{" "}`) attached on the same line, and normalize
	// multi-line `.Text` nodes without losing significant leading/trailing spaces!
	ind := ir.doc_indent_begin(&f.b)
	ir.doc_hardline(&f.b)

	pending_break := false
	pending_blank := false
	emitted_any := false

	for i in first_meaningful ..= last_meaningful {
		ch := children[i]
		if ch.kind == .Text && ch.only_trivia {
			if emitted_any {
				pending_break = true
				if ir.count_newlines_between(ch.payload.text, 0, u32(len(ch.payload.text))) >= 2 {
					pending_blank = true
				}
			}
			continue
		}

		if emitted_any && pending_break {
			if pending_blank {
				ir.doc_empty_line(&f.b)
			} else {
				ir.doc_hardline(&f.b)
			}
			pending_break = false
			pending_blank = false
		}

		if ch.kind == .Text {
			_emit_jsx_text_normalized(f, ch.payload.text)
		} else {
			_emit_jsx_non_text_child(f, ch)
		}
		emitted_any = true
	}

	ir.doc_indent_end(&f.b, ind)
	ir.doc_hardline(&f.b)
}

@(private = "file")
_emit_jsx_non_text_child :: proc "contextless" (f: ^Formatter, ch: ast.Jsx_Child) {
	switch ch.kind {
	case .Text:
	case .Element:
		_emit_jsx_element(f, ch.payload.element)
	case .Fragment:
		_emit_jsx_fragment(f, ch.payload.fragment)
	case .Expression_Container:
		_emit_jsx_expr_container(f, ch.payload.expr, ch.span)
	case .Spread_Child:
		if ch.payload.spread != nil {
			ir.doc_text(&f.b, "{...")
			_emit_expr_allow_assign(f, ch.payload.spread.expression)
			ir.doc_text(&f.b, "}")
		}
	}
}

// Emits a multi-line JSX text node following ECMAScript/React JSX whitespace rules:
// - Single-line text: emitted verbatim (preserves spaces).
// - Multi-line text: strips pure-whitespace leading/trailing lines and indentation on interior lines
//   while preserving meaningful spaces before/after inline siblings.
@(private = "file")
_emit_jsx_text_normalized :: proc "contextless" (f: ^Formatter, text: string) {
	if !_has_newline_or_cr(text) {
		ir.doc_text(&f.b, text)
		return
	}

	bytes := transmute([]u8)text
	n := len(bytes)

	// Find non-empty lines while respecting JSX first/last line edge whitespace.
	line_start := 0
	line_idx := 0
	emitted_lines := 0

	for i := 0; i <= n; i += 1 {
		is_end := i == n
		is_nl := !is_end && (bytes[i] == '\n' || bytes[i] == '\r')
		if !is_end && !is_nl {
			continue
		}

		raw_line := text[line_start:i]
		is_first_line := line_idx == 0
		is_last_line := is_end

		// Compute trimmed line according to JSX text rules.
		trimmed: string
		if is_first_line {
			// Preserve leading horizontal ws if line has non-ws chars; trim trailing ws.
			trimmed = ir.trim_trailing_ws_line(raw_line)
			if len(_trim_horizontal_ws(trimmed)) == 0 {
				trimmed = ""
			}
		} else if is_last_line {
			// Trim leading ws; preserve trailing ws if line has non-ws chars.
			lo := 0
			for lo < len(raw_line) && (raw_line[lo] == ' ' || raw_line[lo] == '\t') {
				lo += 1
			}
			cand := raw_line[lo:]
			if len(_trim_horizontal_ws(cand)) == 0 {
				trimmed = ""
			} else {
				trimmed = cand
			}
		} else {
			trimmed = _trim_horizontal_ws(raw_line)
		}

		if len(trimmed) > 0 {
			if emitted_lines > 0 {
				ir.doc_hardline(&f.b)
			}
			ir.doc_text(&f.b, trimmed)
			emitted_lines += 1
		}

		if !is_end && bytes[i] == '\r' && i + 1 < n && bytes[i + 1] == '\n' {
			i += 1
		}
		line_start = i + 1
		line_idx += 1
	}
}
