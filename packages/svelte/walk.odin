#+vet explicit-allocators
package mimir_svelte

import "core:mem"
import html "../html"

// Control flow returned by `Visitor.enter`.
Walk_Action :: enum u8 {
	Continue      = 0,
	Skip_Children = 1,
	Stop          = 2,
}

// Depth-guarded pre/post-order Svelte AST visitor.
Visitor :: struct {
	user_data: rawptr,
	enter:     proc(v: ^Visitor, node: Node, depth: u32) -> Walk_Action,
	leave:     proc(v: ^Visitor, node: Node, depth: u32),
	max_depth: u32, // 0 defaults to MAX_HARD_DEPTH (1024)
}

// Walk `doc` (including top-level scripts, styles, and template children) in pre/post-order.
walk_document :: proc(doc: ^Document, v: ^Visitor) {
	if doc == nil || v == nil {
		return
	}
	_ = walk_node(doc, v, 0)
}

@(private = "file")
_walk_slice :: proc(nodes: []Node, v: ^Visitor, depth: u32) -> bool {
	for child in nodes {
		if !walk_node(child, v, depth) {
			return false
		}
	}
	return true
}

@(private = "file")
_walk_attrs_attach_tags :: proc(attrs: []Attr_Item, v: ^Visitor, depth: u32) -> bool {
	for item in attrs {
		if att, ok := item.(^Attach_Tag); ok && att != nil {
			if !walk_node(att, v, depth) {
				return false
			}
		}
	}
	return true
}

// Walk a single Svelte AST node and its descendants with hard depth protection.
// Returns `false` if traversal was stopped early by `Walk_Action.Stop`.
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
		cont := true
		#partial switch n in node {
		case ^Document:
			if n != nil {
				if n.module_script != nil && cont {
					cont = walk_node(n.module_script, v, depth + 1)
				}
				if n.instance_script != nil && cont {
					cont = walk_node(n.instance_script, v, depth + 1)
				}
				for s in n.extra_scripts {
					if !cont {
						break
					}
					if s != nil {
						cont = walk_node(s, v, depth + 1)
					}
				}
				if n.style != nil && cont {
					cont = walk_node(n.style, v, depth + 1)
				}
				for st in n.extra_styles {
					if !cont {
						break
					}
					if st != nil {
						cont = walk_node(st, v, depth + 1)
					}
				}
				if cont {
					cont = _walk_slice(n.children, v, depth + 1)
				}
			}
		case ^Element:
			if n != nil {
				cont = _walk_attrs_attach_tags(n.attrs, v, depth + 1)
				if cont {
					cont = _walk_slice(n.children, v, depth + 1)
				}
			}
		case ^Component:
			if n != nil {
				cont = _walk_attrs_attach_tags(n.attrs, v, depth + 1)
				if cont {
					cont = _walk_slice(n.children, v, depth + 1)
				}
			}
		case ^Svelte_Element:
			if n != nil {
				cont = _walk_attrs_attach_tags(n.attrs, v, depth + 1)
				if cont {
					cont = _walk_slice(n.children, v, depth + 1)
				}
			}
		case ^Slot_Element:
			if n != nil {
				cont = _walk_attrs_attach_tags(n.attrs, v, depth + 1)
				if cont {
					cont = _walk_slice(n.children, v, depth + 1)
				}
			}
		case ^If_Block:
			if n != nil {
				cont = _walk_slice(n.consequent, v, depth + 1)
				if cont {
					cont = _walk_slice(n.alternate, v, depth + 1)
				}
			}
		case ^Each_Block:
			if n != nil {
				cont = _walk_slice(n.body, v, depth + 1)
				if cont {
					cont = _walk_slice(n.fallback, v, depth + 1)
				}
			}
		case ^Await_Block:
			if n != nil {
				cont = _walk_slice(n.pending, v, depth + 1)
				if cont {
					cont = _walk_slice(n.then_body, v, depth + 1)
				}
				if cont {
					cont = _walk_slice(n.catch_body, v, depth + 1)
				}
			}
		case ^Key_Block:
			if n != nil {
				cont = _walk_slice(n.body, v, depth + 1)
			}
		case ^Snippet_Block:
			if n != nil {
				cont = _walk_slice(n.body, v, depth + 1)
			}
		}

		if !cont {
			if v.leave != nil {
				v.leave(v, node, depth)
			}
			return false
		}
	}

	if v.leave != nil {
		v.leave(v, node, depth)
	}
	return true
}

// =============================================================================
// AI-Agent Query Helpers
// =============================================================================

// Return the first non-duplicate Attribute in `attrs` matching `name` (ASCII case-insensitive).
@(require_results)
attr_get :: proc "contextless" (attrs: []Attr_Item, name: string) -> (^Attribute, bool) {
	for item in attrs {
		a, ok := item.(^Attribute)
		if !ok || a == nil || a.is_duplicate {
			continue
		}
		if html.ascii_eq_ignore_case(a.lower_name, name) {
			return a, true
		}
	}
	return nil, false
}

// Collect all `^Component` nodes in document order (optionally filtered by exact `name` when non-empty).
@(require_results)
find_components :: proc(
	doc: ^Document,
	allocator: mem.Allocator,
	name := "",
) -> (comps: []^Component, err: mem.Allocator_Error) {
	if doc == nil {
		return nil, .None
	}

	Ctx :: struct {
		name:  string,
		out:   [dynamic]^Component,
		error: mem.Allocator_Error,
	}

	out, merr := make([dynamic]^Component, 0, 8, allocator)
	if merr != .None {
		return nil, merr
	}
	ctx := Ctx{name = name, out = out}

	v := Visitor{
		user_data = &ctx,
		enter = proc(v: ^Visitor, node: Node, depth: u32) -> Walk_Action {
			_ = depth
			c := (^Ctx)(v.user_data)
			if comp, ok := node.(^Component); ok && comp != nil {
				if len(c.name) == 0 || comp.name == c.name {
					if _, aerr := append(&c.out, comp); aerr != .None {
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

// A matched directive together with its owning AST node (`Element`, `Component`, `Svelte_Element`, or `Slot_Element`).
Directive_Match :: struct {
	owner:     Node,
	directive: ^Directive,
}

// Collect all `Directive` items in document order (optionally filtered by `kind`).
@(require_results)
find_directives :: proc(
	doc: ^Document,
	allocator: mem.Allocator,
	kind: Maybe(Directive_Kind) = nil,
) -> (matches: []Directive_Match, err: mem.Allocator_Error) {
	if doc == nil {
		return nil, .None
	}

	Ctx :: struct {
		filter: Maybe(Directive_Kind),
		out:    [dynamic]Directive_Match,
		error:  mem.Allocator_Error,
	}

	out, merr := make([dynamic]Directive_Match, 0, 8, allocator)
	if merr != .None {
		return nil, merr
	}
	ctx := Ctx{filter = kind, out = out}

	v := Visitor{
		user_data = &ctx,
		enter = proc(v: ^Visitor, node: Node, depth: u32) -> Walk_Action {
			_ = depth
			c := (^Ctx)(v.user_data)
			attrs: []Attr_Item
			#partial switch n in node {
			case ^Element:
				if n != nil { attrs = n.attrs }
			case ^Component:
				if n != nil { attrs = n.attrs }
			case ^Svelte_Element:
				if n != nil { attrs = n.attrs }
			case ^Slot_Element:
				if n != nil { attrs = n.attrs }
			}
			for item in attrs {
				d, ok := item.(^Directive)
				if !ok || d == nil {
					continue
				}
				if fk, has_filter := c.filter.?; has_filter && d.kind != fk {
					continue
				}
				if _, aerr := append(&c.out, Directive_Match{owner = node, directive = d}); aerr != .None {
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

// Collect all `^Snippet_Block` nodes in document order (optionally filtered by exact `name`).
@(require_results)
find_snippets :: proc(
	doc: ^Document,
	allocator: mem.Allocator,
	name := "",
) -> (snippets: []^Snippet_Block, err: mem.Allocator_Error) {
	if doc == nil {
		return nil, .None
	}

	Ctx :: struct {
		name:  string,
		out:   [dynamic]^Snippet_Block,
		error: mem.Allocator_Error,
	}

	out, merr := make([dynamic]^Snippet_Block, 0, 8, allocator)
	if merr != .None {
		return nil, merr
	}
	ctx := Ctx{name = name, out = out}

	v := Visitor{
		user_data = &ctx,
		enter = proc(v: ^Visitor, node: Node, depth: u32) -> Walk_Action {
			_ = depth
			c := (^Ctx)(v.user_data)
			if sn, ok := node.(^Snippet_Block); ok && sn != nil {
				if len(c.name) == 0 || sn.name == c.name {
					if _, aerr := append(&c.out, sn); aerr != .None {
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

// Collect all `^Element` nodes in document order (optionally filtered by ASCII case-insensitive `tag`).
@(require_results)
find_elements :: proc(
	doc: ^Document,
	allocator: mem.Allocator,
	tag := "",
) -> (elems: []^Element, err: mem.Allocator_Error) {
	if doc == nil {
		return nil, .None
	}

	Ctx :: struct {
		tag:   string,
		out:   [dynamic]^Element,
		error: mem.Allocator_Error,
	}

	out, merr := make([dynamic]^Element, 0, 8, allocator)
	if merr != .None {
		return nil, merr
	}
	ctx := Ctx{tag = tag, out = out}

	v := Visitor{
		user_data = &ctx,
		enter = proc(v: ^Visitor, node: Node, depth: u32) -> Walk_Action {
			_ = depth
			c := (^Ctx)(v.user_data)
			if e, ok := node.(^Element); ok && e != nil {
				if len(c.tag) == 0 || html.ascii_eq_ignore_case(e.lower_tag_name, c.tag) {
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
