#+vet explicit-allocators
package regex

import sp "mimir:span"

// Flow control returned from `Visitor.enter_node`.
Walk_Control :: enum u8 {
	Continue      = 0,
	Skip_Children = 1,
	Stop          = 2,
}

// Compact 16-byte tagged union covering every concrete regex AST node.
Node :: union {
	^Pattern,
	^Disjunction,
	^Alternative,
	^Boundary_Assertion,
	^Look_Around_Assertion,
	^Quantifier,
	^Character,
	^Dot,
	^Character_Class_Escape,
	^Unicode_Property_Escape,
	^Character_Class,
	^Character_Class_Range,
	^Class_String_Disjunction,
	^Class_String,
	^Capturing_Group,
	^Ignore_Group,
	^Indexed_Reference,
	^Named_Reference,
}

#assert(size_of(Node) == 16 && align_of(Node) == 8)

// Return the source span of any regex AST `Node`, or `sp.SPAN_NONE` if nil.
@(require_results)
node_span :: #force_inline proc "contextless" (n: Node) -> sp.Span {
	switch v in n {
	case ^Pattern:
		return v.span if v != nil else sp.SPAN_NONE
	case ^Disjunction:
		return v.span if v != nil else sp.SPAN_NONE
	case ^Alternative:
		return v.span if v != nil else sp.SPAN_NONE
	case ^Boundary_Assertion:
		return v.span if v != nil else sp.SPAN_NONE
	case ^Look_Around_Assertion:
		return v.span if v != nil else sp.SPAN_NONE
	case ^Quantifier:
		return v.span if v != nil else sp.SPAN_NONE
	case ^Character:
		return v.span if v != nil else sp.SPAN_NONE
	case ^Dot:
		return v.span if v != nil else sp.SPAN_NONE
	case ^Character_Class_Escape:
		return v.span if v != nil else sp.SPAN_NONE
	case ^Unicode_Property_Escape:
		return v.span if v != nil else sp.SPAN_NONE
	case ^Character_Class:
		return v.span if v != nil else sp.SPAN_NONE
	case ^Character_Class_Range:
		return v.span if v != nil else sp.SPAN_NONE
	case ^Class_String_Disjunction:
		return v.span if v != nil else sp.SPAN_NONE
	case ^Class_String:
		return v.span if v != nil else sp.SPAN_NONE
	case ^Capturing_Group:
		return v.span if v != nil else sp.SPAN_NONE
	case ^Ignore_Group:
		return v.span if v != nil else sp.SPAN_NONE
	case ^Indexed_Reference:
		return v.span if v != nil else sp.SPAN_NONE
	case ^Named_Reference:
		return v.span if v != nil else sp.SPAN_NONE
	}
	return sp.SPAN_NONE
}

// Read-only regex AST visitor with pre-order `enter_node` and post-order `leave_node` hooks.
Visitor :: struct {
	user_data:  rawptr,
	enter_node: proc(v: ^Visitor, node: Node) -> Walk_Control,
	leave_node: proc(v: ^Visitor, node: Node),
}

// Traverse `p` in pre/post depth-first order invoking `v.enter_node` and `v.leave_node`.
walk_pattern :: proc(p: ^Pattern, v: ^Visitor) {
	if p == nil || v == nil {
		return
	}
	stopped := false
	_walk_pattern(p, v, &stopped)
}

@(private = "file")
_enter :: #force_inline proc(v: ^Visitor, node: Node, stopped: ^bool) -> Walk_Control {
	if stopped^ {
		return .Stop
	}
	if v.enter_node != nil {
		ctrl := v.enter_node(v, node)
		if ctrl == .Stop {
			stopped^ = true
		}
		return ctrl
	}
	return .Continue
}

@(private = "file")
_leave :: #force_inline proc(v: ^Visitor, node: Node, stopped: ^bool) {
	if !stopped^ && v.leave_node != nil {
		v.leave_node(v, node)
	}
}

@(private = "file")
_walk_pattern :: proc(p: ^Pattern, v: ^Visitor, stopped: ^bool) {
	ctrl := _enter(v, p, stopped)
	if ctrl == .Stop {
		return
	}
	if ctrl == .Continue {
		_walk_disjunction(&p.body, v, stopped)
	}
	_leave(v, p, stopped)
}

@(private = "file")
_walk_disjunction :: proc(d: ^Disjunction, v: ^Visitor, stopped: ^bool) {
	ctrl := _enter(v, d, stopped)
	if ctrl == .Stop {
		return
	}
	if ctrl == .Continue {
		for &alt in d.body {
			_walk_alternative(&alt, v, stopped)
			if stopped^ {
				return
			}
		}
	}
	_leave(v, d, stopped)
}

@(private = "file")
_walk_alternative :: proc(alt: ^Alternative, v: ^Visitor, stopped: ^bool) {
	ctrl := _enter(v, alt, stopped)
	if ctrl == .Stop {
		return
	}
	if ctrl == .Continue {
		for term in alt.body {
			_walk_term(term, v, stopped)
			if stopped^ {
				return
			}
		}
	}
	_leave(v, alt, stopped)
}

@(private = "file")
_walk_term :: proc(t: Term, v: ^Visitor, stopped: ^bool) {
	switch node in t {
	case ^Boundary_Assertion:
		if node == nil {
			return
		}
		if _enter(v, node, stopped) == .Stop {
			return
		}
		_leave(v, node, stopped)

	case ^Look_Around_Assertion:
		if node == nil {
			return
		}
		ctrl := _enter(v, node, stopped)
		if ctrl == .Stop {
			return
		}
		if ctrl == .Continue {
			_walk_disjunction(&node.body, v, stopped)
		}
		_leave(v, node, stopped)

	case ^Quantifier:
		if node == nil {
			return
		}
		ctrl := _enter(v, node, stopped)
		if ctrl == .Stop {
			return
		}
		if ctrl == .Continue {
			_walk_term(node.body, v, stopped)
		}
		_leave(v, node, stopped)

	case ^Character:
		if node == nil {
			return
		}
		if _enter(v, node, stopped) == .Stop {
			return
		}
		_leave(v, node, stopped)

	case ^Dot:
		if node == nil {
			return
		}
		if _enter(v, node, stopped) == .Stop {
			return
		}
		_leave(v, node, stopped)

	case ^Character_Class_Escape:
		if node == nil {
			return
		}
		if _enter(v, node, stopped) == .Stop {
			return
		}
		_leave(v, node, stopped)

	case ^Unicode_Property_Escape:
		if node == nil {
			return
		}
		if _enter(v, node, stopped) == .Stop {
			return
		}
		_leave(v, node, stopped)

	case ^Character_Class:
		_walk_character_class(node, v, stopped)

	case ^Capturing_Group:
		if node == nil {
			return
		}
		ctrl := _enter(v, node, stopped)
		if ctrl == .Stop {
			return
		}
		if ctrl == .Continue {
			_walk_disjunction(&node.body, v, stopped)
		}
		_leave(v, node, stopped)

	case ^Ignore_Group:
		if node == nil {
			return
		}
		ctrl := _enter(v, node, stopped)
		if ctrl == .Stop {
			return
		}
		if ctrl == .Continue {
			_walk_disjunction(&node.body, v, stopped)
		}
		_leave(v, node, stopped)

	case ^Indexed_Reference:
		if node == nil {
			return
		}
		if _enter(v, node, stopped) == .Stop {
			return
		}
		_leave(v, node, stopped)

	case ^Named_Reference:
		if node == nil {
			return
		}
		if _enter(v, node, stopped) == .Stop {
			return
		}
		_leave(v, node, stopped)
	}
}

@(private = "file")
_walk_character_class :: proc(cc: ^Character_Class, v: ^Visitor, stopped: ^bool) {
	if cc == nil {
		return
	}
	ctrl := _enter(v, cc, stopped)
	if ctrl == .Stop {
		return
	}
	if ctrl == .Continue {
		for item in cc.body {
			_walk_class_content(item, v, stopped)
			if stopped^ {
				return
			}
		}
	}
	_leave(v, cc, stopped)
}

@(private = "file")
_walk_class_content :: proc(c: Class_Content, v: ^Visitor, stopped: ^bool) {
	switch node in c {
	case ^Character_Class_Range:
		if node == nil {
			return
		}
		ctrl := _enter(v, node, stopped)
		if ctrl == .Stop {
			return
		}
		if ctrl == .Continue {
			if _enter(v, &node.min, stopped) != .Stop {
				_leave(v, &node.min, stopped)
			}
			if stopped^ {
				return
			}
			if _enter(v, &node.max, stopped) != .Stop {
				_leave(v, &node.max, stopped)
			}
		}
		_leave(v, node, stopped)

	case ^Character_Class_Escape:
		if node == nil {
			return
		}
		if _enter(v, node, stopped) == .Stop {
			return
		}
		_leave(v, node, stopped)

	case ^Unicode_Property_Escape:
		if node == nil {
			return
		}
		if _enter(v, node, stopped) == .Stop {
			return
		}
		_leave(v, node, stopped)

	case ^Character:
		if node == nil {
			return
		}
		if _enter(v, node, stopped) == .Stop {
			return
		}
		_leave(v, node, stopped)

	case ^Character_Class:
		_walk_character_class(node, v, stopped)

	case ^Class_String_Disjunction:
		if node == nil {
			return
		}
		ctrl := _enter(v, node, stopped)
		if ctrl == .Stop {
			return
		}
		if ctrl == .Continue {
			for &cs in node.body {
				cs_ctrl := _enter(v, &cs, stopped)
				if cs_ctrl == .Stop {
					return
				}
				if cs_ctrl == .Continue {
					for &ch in cs.body {
						if _enter(v, &ch, stopped) == .Stop {
							return
						}
						_leave(v, &ch, stopped)
					}
				}
				_leave(v, &cs, stopped)
				if stopped^ {
					return
				}
			}
		}
		_leave(v, node, stopped)
	}
}
