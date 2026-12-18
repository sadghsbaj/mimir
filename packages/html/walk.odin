#+vet explicit-allocators
package mimir_html

import "core:mem"
import sp "mimir:span"

// Control flow returned by `Visitor.enter`.
Walk_Action :: enum u8 {
	Continue      = 0,
	Skip_Children = 1,
	Stop          = 2,
}

// Depth-guarded pre/post-order AST visitor.
Visitor :: struct {
	user_data: rawptr,
	enter:     proc(v: ^Visitor, node: Node, depth: u32) -> Walk_Action,
	leave:     proc(v: ^Visitor, node: Node, depth: u32),
	max_depth: u32, // 0 defaults to MAX_HARD_DEPTH (1024)
}

// Walk `doc` in pre/post-order with hard depth protection.
walk_document :: proc(doc: ^Document, v: ^Visitor) {
	if doc == nil || v == nil {
		return
	}
	_ = walk_node(doc, v, 0)
}

// Walk a single HTML AST node and its descendants. Returns `false` if traversal was stopped early.
walk_node :: proc(node: Node, v: ^Visitor, depth: u32 = 0) -> bool {
	if node == nil || v == nil || node_header(node) == nil {
		return true
	}
	limit := min(v.max_depth, MAX_HARD_DEPTH) if v.max_depth > 0 else MAX_HARD_DEPTH
	if depth > limit {
		return true
	}

	action := Walk_Action.Continue
	if v.enter != nil {
		action = v.enter(v, node, depth)
	}
	if action == .Stop {
		if v.leave != nil {
			v.leave(v, node, depth)
		}
		return false
	}

	if action == .Continue {
		children: []Node
		#partial switch n in node {
		case ^Document:
			if n != nil {
				children = n.children
			}
		case ^Element:
			if n != nil {
				children = n.children
			}
		case ^Directive_Block:
			if n != nil {
				children = n.children
			}
		}

		for child in children {
			if !walk_node(child, v, depth + 1) {
				if v.leave != nil {
					v.leave(v, node, depth)
				}
				return false
			}
		}
	}

	if v.leave != nil {
		v.leave(v, node, depth)
	}
	return true
}

// =============================================================================
// Query & Embedded Language Handoff Helpers
// =============================================================================

// Return the first non-duplicate attribute on `elem` matching `name` (ASCII case-insensitive).
@(require_results)
attr_get :: proc "contextless" (elem: ^Element, name: string) -> (^Attribute, bool) {
	if elem == nil || len(elem.attrs) == 0 {
		return nil, false
	}
	for i in 0 ..< len(elem.attrs) {
		a := &elem.attrs[i]
		if a.is_duplicate {
			continue
		}
		if ascii_eq_ignore_case(a.lower_name, name) {
			return a, true
		}
	}
	return nil, false
}

// Return the decoded value of the first matching attribute on `elem`.
@(require_results)
attr_value :: proc "contextless" (elem: ^Element, name: string) -> (string, bool) {
	a, ok := attr_get(elem, name)
	if !ok {
		return "", false
	}
	return a.value, true
}

@(private = "file", require_results)
trim_ascii_ws :: proc "contextless" (s: string) -> string #no_bounds_check {
	lo := 0
	hi := len(s)
	for lo < hi && is_html_whitespace(s[lo]) {
		lo += 1
	}
	for hi > lo && is_html_whitespace(s[hi - 1]) {
		hi -= 1
	}
	return s[lo:hi]
}

@(private = "file", require_results)
index_byte_ascii :: proc "contextless" (s: string, target: u8) -> int #no_bounds_check {
	for i in 0 ..< len(s) {
		if s[i] == target {
			return i
		}
	}
	return -1
}

// Classify a `<script>` element's embedded script language/mode via its `type` and `lang` attributes.
@(require_results)
script_kind :: proc "contextless" (elem: ^Element) -> Script_Kind {
	if elem == nil || elem.lower_tag_name != "script" {
		return .None
	}
	if lang_attr, ok := attr_get(elem, "lang"); ok && lang_attr.has_value {
		lv := trim_ascii_ws(lang_attr.value)
		if ascii_eq_ignore_case(lv, "ts") || ascii_eq_ignore_case(lv, "typescript") {
			return .TypeScript
		}
	}
	type_attr, has_type := attr_get(elem, "type")
	if !has_type || !type_attr.has_value {
		return .Classic_Js
	}

	raw_tv := trim_ascii_ws(type_attr.value)
	if len(raw_tv) == 0 {
		return .Classic_Js
	}

	// Strip optional MIME parameters like `; charset=utf-8`.
	semi := index_byte_ascii(raw_tv, ';')
	mime := trim_ascii_ws(raw_tv[:semi]) if semi >= 0 else raw_tv

	if ascii_eq_ignore_case(mime, "module") {
		return .Module_Js
	}
	if ascii_eq_ignore_case(mime, "importmap") {
		return .Import_Map
	}
	if ascii_eq_ignore_case(mime, "application/json") || ascii_eq_ignore_case(mime, "application/ld+json") {
		return .Json
	}
	if len(mime) >= 5 && ascii_eq_ignore_case(mime[len(mime) - 5:], "+json") {
		return .Json
	}
	if ascii_eq_ignore_case(mime, "text/typescript") || ascii_eq_ignore_case(mime, "application/typescript") {
		return .TypeScript
	}
	if ascii_eq_ignore_case(mime, "text/javascript") ||
	   ascii_eq_ignore_case(mime, "application/javascript") ||
	   ascii_eq_ignore_case(mime, "application/ecmascript") ||
	   ascii_eq_ignore_case(mime, "text/ecmascript") ||
	   ascii_eq_ignore_case(mime, "text/jscript") ||
	   ascii_eq_ignore_case(mime, "application/x-javascript") ||
	   ascii_eq_ignore_case(mime, "application/x-ecmascript") ||
	   ascii_eq_ignore_case(mime, "text/javascript1.0") ||
	   ascii_eq_ignore_case(mime, "text/javascript1.1") ||
	   ascii_eq_ignore_case(mime, "text/javascript1.2") ||
	   ascii_eq_ignore_case(mime, "text/javascript1.3") ||
	   ascii_eq_ignore_case(mime, "text/javascript1.4") ||
	   ascii_eq_ignore_case(mime, "text/javascript1.5") ||
	   ascii_eq_ignore_case(mime, "text/livescript") ||
	   ascii_eq_ignore_case(mime, "text/x-ecmascript") ||
	   ascii_eq_ignore_case(mime, "text/x-javascript") {
		return .Classic_Js
	}
	return .Other
}

// Collect all `^Element` nodes matching `tag` (ASCII case-insensitive) in document order into `allocator`.
@(require_results)
query_elements_by_tag :: proc(
	doc: ^Document,
	tag: string,
	allocator: mem.Allocator,
) -> (elems: []^Element, err: mem.Allocator_Error) {
	if doc == nil || len(tag) == 0 {
		return nil, .None
	}

	Query_Ctx :: struct {
		tag:   string,
		out:   [dynamic]^Element,
		error: mem.Allocator_Error,
	}

	out, make_err := make([dynamic]^Element, 0, 8, allocator)
	if make_err != .None {
		return nil, make_err
	}

	ctx := Query_Ctx{
		tag = tag,
		out = out,
	}

	v := Visitor{
		user_data = &ctx,
		enter = proc(v: ^Visitor, node: Node, depth: u32) -> Walk_Action {
			_ = depth
			c := (^Query_Ctx)(v.user_data)
			if e, ok := node.(^Element); ok && e != nil {
				if ascii_eq_ignore_case(e.lower_tag_name, c.tag) {
					if _, aerr := append(&c.out, e); aerr != .None {
						c.error = aerr
						return .Stop
					}
				}
			}
			return .Continue
		},
	}

	walk_document(doc, &v)
	if ctx.error != .None {
		delete(ctx.out)
		return nil, ctx.error
	}
	if len(ctx.out) == 0 {
		delete(ctx.out)
		return nil, .None
	}
	return ctx.out[:], .None
}

// Classification for embedded polyglot sections inside an HTML document.
Embedded_Section_Kind :: enum u8 {
	Script       = 0,
	Style        = 1,
	Inline_Style = 2,
}

// Exact host-coordinate slice descriptor for handing embedded JS/TS/CSS/JSON off to downstream Mimir engines.
Embedded_Section :: struct {
	kind:        Embedded_Section_Kind,
	script_kind: Script_Kind,
	span:        sp.Span,
	element:     ^Element,
	attr:        ^Attribute,
}

// Collect all embedded `<script>` bodies, `<style>` bodies, and inline `style="..."` attribute spans
// in document order for zero-copy handoff to `mimir:parser.parse_section` / `mimir_css:parser.parse_section`.
@(require_results)
find_embedded_sections :: proc(
	doc: ^Document,
	allocator: mem.Allocator,
) -> (sections: []Embedded_Section, err: mem.Allocator_Error) {
	if doc == nil {
		return nil, .None
	}

	Sec_Ctx :: struct {
		out:   [dynamic]Embedded_Section,
		error: mem.Allocator_Error,
	}

	out, make_err := make([dynamic]Embedded_Section, 0, 8, allocator)
	if make_err != .None {
		return nil, make_err
	}

	ctx := Sec_Ctx{out = out}

	v := Visitor{
		user_data = &ctx,
		enter = proc(v: ^Visitor, node: Node, depth: u32) -> Walk_Action {
			_ = depth
			c := (^Sec_Ctx)(v.user_data)
			e, ok := node.(^Element)
			if !ok || e == nil {
				return .Continue
			}

			// Inline `style="..."` attribute on any element.
			if style_attr, has_style := attr_get(e, "style"); has_style && style_attr.has_value && !sp.is_empty(style_attr.value_span) {
				if _, aerr := append(&c.out, Embedded_Section{
					kind    = .Inline_Style,
					span    = style_attr.value_span,
					element = e,
					attr    = style_attr,
				}); aerr != .None {
					c.error = aerr
					return .Stop
				}
			}

			// `<script>` body section (HTML and SVG).
			if (e.namespace == .Html || e.namespace == .Svg) && e.lower_tag_name == "script" && sp.is_valid(e.body_span) && !sp.is_empty(e.body_span) {
				if _, aerr := append(&c.out, Embedded_Section{
					kind        = .Script,
					script_kind = script_kind(e),
					span        = e.body_span,
					element     = e,
				}); aerr != .None {
					c.error = aerr
					return .Stop
				}
			}

			// `<style>` body section (HTML and SVG).
			if (e.namespace == .Html || e.namespace == .Svg) && e.lower_tag_name == "style" && sp.is_valid(e.body_span) && !sp.is_empty(e.body_span) {
				if _, aerr := append(&c.out, Embedded_Section{
					kind    = .Style,
					span    = e.body_span,
					element = e,
				}); aerr != .None {
					c.error = aerr
					return .Stop
				}
			}

			return .Continue
		},
	}

	walk_document(doc, &v)
	if ctx.error != .None {
		delete(ctx.out)
		return nil, ctx.error
	}
	if len(ctx.out) == 0 {
		delete(ctx.out)
		return nil, .None
	}
	return ctx.out[:], .None
}
