#+vet explicit-allocators
package mimir_astro

import "core:mem"
import js_ast "mimir:ast"
import html "../html"

// Control flow returned by `Visitor.enter`.
Walk_Action :: enum u8 {
	Continue      = 0,
	Skip_Children = 1,
	Stop          = 2,
}

// Depth-guarded pre/post-order Astro AST visitor.
Visitor :: struct {
	user_data: rawptr,
	enter:     proc(v: ^Visitor, node: Node, depth: u32) -> Walk_Action,
	leave:     proc(v: ^Visitor, node: Node, depth: u32),
	max_depth: u32, // 0 defaults to MAX_HARD_DEPTH (1024)
}

// Walk `doc` (frontmatter and all template children, including nested `Host_Expr` markup) in pre/post-order.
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
_Host_Expr_Walk_Bridge :: struct {
	v:       ^Visitor,
	depth:   u32,
	stopped: bool,
}

// Zero-allocation walk of a JS/TS expression subtree to visit any embedded Astro `Host_Expr` nodes.
@(private = "file")
_walk_js_expr_for_host_nodes :: proc(expr: js_ast.Expr, v: ^Visitor, depth: u32) -> bool {
	if expr == nil {
		return true
	}
	// Fast path: bare Host_Expr without initializing Walk_Ctx.
	if he, is_host := expr.(^js_ast.Host_Expr); is_host {
		if child, ok := host_expr_to_node(he); ok {
			return walk_node(child, v, depth)
		}
		return true
	}
	// Fast path: common leaf literals / identifiers can never contain a Host_Expr.
	#partial switch _ in expr {
	case ^js_ast.Ident_Ref, ^js_ast.Boolean_Literal, ^js_ast.Null_Literal,
	     ^js_ast.Numeric_Literal, ^js_ast.String_Literal, ^js_ast.This_Expr:
		return true
	}

	bridge := _Host_Expr_Walk_Bridge{
		v     = v,
		depth = depth,
	}
	wctx: js_ast.Walk_Ctx
	wctx.user_data = &bridge

	js_v := js_ast.Visitor{
		kind_filter = {.Host_Expr},
		enter_node = proc(ctx: ^js_ast.Walk_Ctx, node: js_ast.Ast_Node) -> js_ast.Walk_Control {
			b := (^_Host_Expr_Walk_Bridge)(ctx.user_data)
			if he, ok := node.(^js_ast.Host_Expr); ok {
				if child, has_child := host_expr_to_node(he); has_child {
					if !walk_node(child, b.v, b.depth) {
						b.stopped = true
						return .Stop
					}
				}
			}
			return .Continue
		},
	}

	js_ast.walk_expr(expr, &js_v, &wctx)
	return !bridge.stopped
}

@(private = "file")
_walk_attrs_host_exprs :: proc(attrs: []Attr_Item, v: ^Visitor, depth: u32) -> bool {
	for item in attrs {
		switch it in item {
		case ^Attribute:
			if it != nil && it.expr != nil {
				if !_walk_js_expr_for_host_nodes(it.expr, v, depth) {
					return false
				}
			}
		case ^Directive:
			if it != nil && it.expr != nil {
				if !_walk_js_expr_for_host_nodes(it.expr, v, depth) {
					return false
				}
			}
		case ^Spread_Attribute:
			if it != nil && it.expr != nil {
				if !_walk_js_expr_for_host_nodes(it.expr, v, depth) {
					return false
				}
			}
		case ^Shorthand_Attribute:
			if it != nil && it.expr != nil {
				if !_walk_js_expr_for_host_nodes(it.expr, v, depth) {
					return false
				}
			}
		case ^Tag_Comment:
			// No embedded expressions.
		}
	}
	return true
}

// Walk a single Astro AST node and its descendants (including embedded `Host_Expr` markup)
// with hard depth protection. Returns `false` if stopped early by `Walk_Action.Stop`.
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
				if n.frontmatter != nil && cont {
					cont = walk_node(n.frontmatter, v, depth + 1)
				}
				if cont {
					cont = _walk_slice(n.children, v, depth + 1)
				}
			}
		case ^Element:
			if n != nil {
				cont = _walk_attrs_host_exprs(n.attrs, v, depth + 1)
				if cont {
					cont = _walk_slice(n.children, v, depth + 1)
				}
			}
		case ^Component:
			if n != nil {
				cont = _walk_attrs_host_exprs(n.attrs, v, depth + 1)
				if cont {
					cont = _walk_slice(n.children, v, depth + 1)
				}
			}
		case ^Fragment:
			if n != nil {
				cont = _walk_slice(n.children, v, depth + 1)
			}
		case ^Slot:
			if n != nil {
				cont = _walk_attrs_host_exprs(n.attrs, v, depth + 1)
				if cont {
					cont = _walk_slice(n.children, v, depth + 1)
				}
			}
		case ^Script_Block:
			if n != nil {
				cont = _walk_attrs_host_exprs(n.attrs, v, depth + 1)
			}
		case ^Style_Block:
			if n != nil {
				cont = _walk_attrs_host_exprs(n.attrs, v, depth + 1)
			}
		case ^Expression:
			if n != nil {
				if len(n.implicit_children) > 0 {
					cont = _walk_slice(n.implicit_children, v, depth + 1)
				}
				if cont && n.expr != nil {
					cont = _walk_js_expr_for_host_nodes(n.expr, v, depth + 1)
				}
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
		if html.ascii_eq_ignore_case(a.name_lower, name) {
			return a, true
		}
	}
	return nil, false
}

// Return the first non-duplicate Directive in `attrs` matching `prefix` (and optional `sub_name` when non-empty).
@(require_results)
directive_get :: proc "contextless" (
	attrs: []Attr_Item,
	prefix: Directive_Prefix,
	sub_name := "",
) -> (^Directive, bool) {
	for item in attrs {
		d, ok := item.(^Directive)
		if !ok || d == nil || d.is_duplicate {
			continue
		}
		if d.prefix != prefix {
			continue
		}
		if len(sub_name) > 0 && d.sub_name != sub_name {
			continue
		}
		return d, true
	}
	return nil, false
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
				if len(c.tag) == 0 || html.ascii_eq_ignore_case(e.name_lower, c.tag) {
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

// A matched directive together with its owning AST node (`Element`, `Component`, `Slot`, `Script_Block`, or `Style_Block`).
Directive_Match :: struct {
	owner:     Node,
	directive: ^Directive,
}

// Collect all `Directive` items in document order (optionally filtered by `prefix`).
@(require_results)
find_directives :: proc(
	doc: ^Document,
	allocator: mem.Allocator,
	prefix: Maybe(Directive_Prefix) = nil,
) -> (matches: []Directive_Match, err: mem.Allocator_Error) {
	if doc == nil {
		return nil, .None
	}

	Ctx :: struct {
		filter: Maybe(Directive_Prefix),
		out:    [dynamic]Directive_Match,
		error:  mem.Allocator_Error,
	}

	out, merr := make([dynamic]Directive_Match, 0, 8, allocator)
	if merr != .None {
		return nil, merr
	}
	ctx := Ctx{filter = prefix, out = out}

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
			case ^Slot:
				if n != nil { attrs = n.attrs }
			case ^Script_Block:
				if n != nil { attrs = n.attrs }
			case ^Style_Block:
				if n != nil { attrs = n.attrs }
			}
			for item in attrs {
				d, ok := item.(^Directive)
				if !ok || d == nil {
					continue
				}
				if fp, has_filter := c.filter.?; has_filter && d.prefix != fp {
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
