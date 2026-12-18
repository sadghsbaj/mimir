#+vet explicit-allocators
package mimir_xml

// Control flow returned by `Visitor.enter`.
Walk_Action :: enum u8 {
	Continue      = 0,
	Skip_Children = 1,
	Stop          = 2,
}

// Depth-guarded pre/post-order XML AST visitor.
Visitor :: struct {
	user_data: rawptr,
	enter:     proc(v: ^Visitor, node: Node, depth: u32) -> Walk_Action,
	leave:     proc(v: ^Visitor, node: Node, depth: u32),
	max_depth: u32, // 0 defaults to MAX_HARD_DEPTH (1024); values > MAX_HARD_DEPTH are clamped.
}

// Walk `doc` in pre/post-order with hard depth protection (`MAX_HARD_DEPTH`).
walk_document :: proc(doc: ^Document, v: ^Visitor) {
	if doc == nil || v == nil {
		return
	}
	_ = walk_node(doc, v, 0)
}

// Walk a single XML AST node and its descendants. Returns `false` if traversal was stopped early.
walk_node :: proc(node: Node, v: ^Visitor, depth: u32 = 0) -> bool {
	if node == nil || v == nil {
		return true
	}
	limit := v.max_depth if (v.max_depth > 0 && v.max_depth <= MAX_HARD_DEPTH) else MAX_HARD_DEPTH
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
