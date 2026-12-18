#+vet explicit-allocators
package mimir_xml

import "core:mem"
import "core:strings"

// Return the document's primary root `^Element` (in fragment mode, the first top-level element).
@(require_results)
doc_root_element :: #force_inline proc "contextless" (doc: ^Document) -> (^Element, bool) {
	if doc == nil || doc.root == nil {
		return nil, false
	}
	return doc.root, true
}

// Look up an attribute on `elem` by exact case-sensitive `qualified_name` (zero allocations).
@(require_results)
element_attr :: proc "contextless" (elem: ^Element, name: string) -> (^Attribute, bool) {
	if elem == nil || len(elem.attrs) == 0 || len(name) == 0 {
		return nil, false
	}
	for i in 0 ..< len(elem.attrs) {
		if elem.attrs[i].qualified_name == name {
			return &elem.attrs[i], true
		}
	}
	return nil, false
}

// Return the decoded value of attribute `name` on `elem` (zero allocations).
@(require_results)
element_attr_value :: proc "contextless" (elem: ^Element, name: string) -> (string, bool) {
	attr, ok := element_attr(elem, name)
	if !ok {
		return "", false
	}
	return attr.value, true
}

// Return true iff `elem` has an attribute with exact `qualified_name == name` (zero allocations).
@(require_results)
element_has_attr :: #force_inline proc "contextless" (elem: ^Element, name: string) -> bool {
	_, ok := element_attr(elem, name)
	return ok
}

// Look up an attribute on `elem` by resolved XML Namespace `(namespace_uri, local_name)` (zero allocations).
@(require_results)
element_attr_ns :: proc "contextless" (elem: ^Element, namespace_uri: string, local_name: string) -> (^Attribute, bool) {
	if elem == nil || len(elem.attrs) == 0 || len(local_name) == 0 {
		return nil, false
	}
	for i in 0 ..< len(elem.attrs) {
		a := &elem.attrs[i]
		if a.local_name == local_name && a.namespace_uri == namespace_uri {
			return a, true
		}
	}
	return nil, false
}

// Return the decoded value of attribute `(namespace_uri, local_name)` on `elem` (zero allocations).
@(require_results)
element_attr_value_ns :: proc "contextless" (elem: ^Element, namespace_uri: string, local_name: string) -> (string, bool) {
	attr, ok := element_attr_ns(elem, namespace_uri, local_name)
	if !ok {
		return "", false
	}
	return attr.value, true
}

// Return the first direct child `^Element` of `elem` matching exact case-sensitive `qualified_name` (zero allocations).
@(require_results)
element_first_child :: proc "contextless" (elem: ^Element, name: string) -> (^Element, bool) {
	if elem == nil || len(elem.children) == 0 || len(name) == 0 {
		return nil, false
	}
	for child in elem.children {
		if e, ok := child.(^Element); ok && e != nil {
			if e.qualified_name == name {
				return e, true
			}
		}
	}
	return nil, false
}

// Return the first direct child `^Element` of `elem` matching resolved `(namespace_uri, local_name)` (zero allocations).
@(require_results)
element_first_child_ns :: proc "contextless" (elem: ^Element, namespace_uri: string, local_name: string) -> (^Element, bool) {
	if elem == nil || len(elem.children) == 0 || len(local_name) == 0 {
		return nil, false
	}
	for child in elem.children {
		if e, ok := child.(^Element); ok && e != nil {
			if e.local_name == local_name && e.namespace_uri == namespace_uri {
				return e, true
			}
		}
	}
	return nil, false
}

// Return the direct text value of `elem` without allocating.
// Returns `(val, true)` for the first direct `^Text` or `^Cdata` child of `elem`, or `("", false)` if none exists.
// For elements containing multiple text/CDATA segments or nested descendants, use `extract_element_text`.
@(require_results)
element_text :: proc "contextless" (elem: ^Element) -> (string, bool) {
	if elem == nil || len(elem.children) == 0 {
		return "", false
	}
	for child in elem.children {
		#partial switch n in child {
		case ^Text:
			if n != nil {
				return n.value, true
			}
		case ^Cdata:
			if n != nil {
				return n.value, true
			}
		}
	}
	return "", false
}

// Extract concatenated text (including CDATA) of `elem` and all descendants in document order.
// Fast zero-allocation path when `elem` has zero or one text/CDATA segment total.
@(require_results)
extract_element_text :: proc(elem: ^Element, allocator: mem.Allocator) -> (text: string, err: mem.Allocator_Error) {
	if elem == nil || len(elem.children) == 0 {
		return "", .None
	}

	// Fast zero-copy check for single direct text/CDATA child (common leaf element case).
	if len(elem.children) == 1 {
		#partial switch n in elem.children[0] {
		case ^Text:
			return n.value if n != nil else "", .None
		case ^Cdata:
			return n.value if n != nil else "", .None
		}
	}

	// Count total text segments and bytes first to allocate once or zero-copy when count <= 1.
	Scan_Ctx :: struct {
		count:      int,
		total_len:  int,
		single_str: string,
	}

	scan_ctx := Scan_Ctx{}
	scan_v := Visitor{
		user_data = &scan_ctx,
		enter = proc(v: ^Visitor, node: Node, depth: u32) -> Walk_Action {
			_ = depth
			c := (^Scan_Ctx)(v.user_data)
			#partial switch n in node {
			case ^Text:
				if n != nil && len(n.value) > 0 {
					c.count += 1
					c.total_len += len(n.value)
					c.single_str = n.value
				}
			case ^Cdata:
				if n != nil && len(n.value) > 0 {
					c.count += 1
					c.total_len += len(n.value)
					c.single_str = n.value
				}
			}
			return .Continue
		},
	}
	_ = walk_node(elem, &scan_v, 0)

	if scan_ctx.count == 0 {
		return "", .None
	}
	if scan_ctx.count == 1 {
		return scan_ctx.single_str, .None
	}

	sb, make_err := strings.builder_make_len_cap(0, scan_ctx.total_len, allocator)
	if make_err != .None {
		return "", make_err
	}

	Write_Ctx :: struct {
		sb:  ^strings.Builder,
		err: mem.Allocator_Error,
	}

	write_ctx := Write_Ctx{sb = &sb}
	write_v := Visitor{
		user_data = &write_ctx,
		enter = proc(v: ^Visitor, node: Node, depth: u32) -> Walk_Action {
			_ = depth
			c := (^Write_Ctx)(v.user_data)
			#partial switch n in node {
			case ^Text:
				if n != nil && len(n.value) > 0 {
					if _, aerr := append(&c.sb.buf, ..transmute([]u8)n.value); aerr != .None {
						c.err = aerr
						return .Stop
					}
				}
			case ^Cdata:
				if n != nil && len(n.value) > 0 {
					if _, aerr := append(&c.sb.buf, ..transmute([]u8)n.value); aerr != .None {
						c.err = aerr
						return .Stop
					}
				}
			}
			return .Continue
		},
	}
	_ = walk_node(elem, &write_v, 0)
	if write_ctx.err != .None {
		strings.builder_destroy(&sb)
		return "", write_ctx.err
	}
	return strings.to_string(sb), .None
}
