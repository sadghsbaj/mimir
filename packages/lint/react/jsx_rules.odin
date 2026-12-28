#+vet explicit-allocators
package lint_react

import "mimir:ast"
import sp "mimir:span"
import "mimir:str"

// =============================================================================
// JSX AST Rules:
// - X14802 react/jsx-key
// - X14803 react/jsx-no-duplicate-props
// - X14805 react/no-danger-with-children
// - X14806 react/void-dom-elements-no-children
// - X14812 react/no-array-index-key
// - X14814 react/no-children-prop
// =============================================================================

@(private = "package")
_visit_jsx_element :: proc(l: ^_React_Linter, el: ^ast.Jsx_Element) {
	if el == nil || l.stopped || l.walk_depth >= MAX_REACT_WALK_DEPTH {
		return
	}
	l.walk_depth += 1
	defer l.walk_depth -= 1

	if .JSX in l.mode {
		attrs := el.opening_element.attributes
		has_meaningful_children := _has_meaningful_jsx_children(el.children)

		// X14803: react/jsx-no-duplicate-props (case-sensitive; ignores {...spread})
		if .Jsx_No_Duplicate_Props in l.enabled {
			_check_jsx_duplicate_props(l, attrs)
		}

		// Locate key / dangerouslySetInnerHTML / children attributes in a single pass over attrs.
		danger_attr: ^ast.Jsx_Attribute_Item
		children_attr: ^ast.Jsx_Attribute_Item
		key_attr: ^ast.Jsx_Attribute_Item

		for &attr in attrs {
			if attr.kind == .Spread || attr.is_namespaced {
				continue
			}
			switch attr.name.ident {
			case "dangerouslySetInnerHTML":
				if danger_attr == nil {
					danger_attr = &attr
				}
			case "children":
				if children_attr == nil {
					children_attr = &attr
				}
			case "key":
				if key_attr == nil {
					key_attr = &attr
				}
			}
		}

		// X14805: react/no-danger-with-children
		if (.No_Danger_With_Children in l.enabled) && danger_attr != nil {
			if has_meaningful_children || children_attr != nil {
				_emit_diag(
					l,
					.React_No_Danger_With_Children,
					el.opening_element.span,
					expected = "either dangerouslySetInnerHTML or children, not both",
					found    = "dangerouslySetInnerHTML",
					hint     = "remove children or dangerouslySetInnerHTML; React throws when both are provided",
				)
			}
		}

		// X14806: react/void-dom-elements-no-children (strictly lowercase HTML void tags)
		if .Void_Dom_Elements_No_Children in l.enabled {
			if tag, ok := el.opening_element.name.(ast.Jsx_Identifier); ok && _is_void_dom_element(tag.name) {
				if has_meaningful_children || children_attr != nil || danger_attr != nil {
					_emit_diag(
						l,
						.React_Void_Dom_Elements_No_Children,
						el.opening_element.span,
						expected = "self-closing void HTML element without children",
						found    = tag.name,
						hint     = "HTML void elements cannot have children or dangerouslySetInnerHTML",
					)
				}
			}
		}

		// X14814: react/no-children-prop
		if (.No_Children_Prop in l.enabled) && children_attr != nil {
			_, is_dom_tag := el.opening_element.name.(ast.Jsx_Identifier)
			// Always flag on lowercase DOM tags and when BOTH children={...} prop AND JSX children exist.
			// Exempt function/arrow render-prop `children={(x) => ...}` on custom components without JSX children.
			is_exempt_render_prop := false
			if !is_dom_tag && !has_meaningful_children && children_attr.kind == .Expr {
				unw := _unwrap_expr(children_attr.value.expr)
				#partial switch _ in unw {
				case ^ast.Arrow_Function_Expr, ^ast.Function_Node:
					is_exempt_render_prop = true
				}
			}
			if !is_exempt_render_prop {
				_emit_diag(
					l,
					.React_No_Children_Prop,
					children_attr.span,
					expected = "nested JSX children instead of children prop",
					found    = "children",
					hint     = "pass children between opening and closing tags instead of via the children prop",
				)
			}
		}

		// X14812: react/no-array-index-key (active when inside an iterator callback with index param)
		if (.No_Array_Index_Key in l.enabled) && l.idx_len > 0 && key_attr != nil && key_attr.kind == .Expr {
			if _is_index_only_key_expr(l, key_attr.value.expr) {
				_emit_diag(
					l,
					.React_No_Array_Index_Key,
					key_attr.span,
					expected = "stable unique item identifier for key",
					found    = "array index",
					hint     = "avoid using the bare array index as a React key; use a stable unique item ID",
				)
			}
		}

		// X14802: duplicate static literal sibling keys among direct children
		if .Jsx_Key in l.enabled {
			_check_duplicate_sibling_keys_children(l, el.children)
		}
	}

	// Recurse into attribute expressions/elements and JSX children.
	for &attr in el.opening_element.attributes {
		switch attr.kind {
		case .Boolean, .String:
		case .Expr:
			_visit_expr(l, attr.value.expr)
		case .Element:
			_visit_jsx_element(l, attr.value.element)
		case .Fragment:
			_visit_jsx_fragment(l, attr.value.fragment)
		case .Spread:
			if attr.value.spread != nil {
				_visit_expr(l, attr.value.spread.argument)
			}
		}
	}
	for &child in el.children {
		_visit_jsx_child(l, &child)
	}
}

@(private = "package")
_visit_jsx_fragment :: proc(l: ^_React_Linter, frag: ^ast.Jsx_Fragment) {
	if frag == nil || l.stopped || l.walk_depth >= MAX_REACT_WALK_DEPTH {
		return
	}
	l.walk_depth += 1
	defer l.walk_depth -= 1
	if (.JSX in l.mode) && (.Jsx_Key in l.enabled) {
		_check_duplicate_sibling_keys_children(l, frag.children)
	}
	for &child in frag.children {
		_visit_jsx_child(l, &child)
	}
}

@(private = "file")
_visit_jsx_child :: proc(l: ^_React_Linter, child: ^ast.Jsx_Child) {
	switch child.kind {
	case .Text:
	case .Element:
		_visit_jsx_element(l, child.payload.element)
	case .Fragment:
		_visit_jsx_fragment(l, child.payload.fragment)
	case .Expression_Container:
		if child.payload.expr != nil {
			_visit_expr(l, child.payload.expr)
		}
	case .Spread_Child:
		if child.payload.spread != nil {
			_visit_expr(l, child.payload.spread.expression)
		}
	}
}

// =============================================================================
// X14803: react/jsx-no-duplicate-props
// =============================================================================

@(private = "file")
_jsx_attr_name_equal :: proc "contextless" (a, b: ^ast.Jsx_Attribute_Item) -> bool {
	if a.is_namespaced != b.is_namespaced {
		return false
	}
	if !a.is_namespaced {
		return a.name.ident == b.name.ident
	}
	if a.name.namespaced == nil || b.name.namespaced == nil {
		return false
	}
	return a.name.namespaced.namespace.name == b.name.namespaced.namespace.name &&
		a.name.namespaced.name.name == b.name.namespaced.name.name
}

@(private = "file")
_check_jsx_duplicate_props :: proc(l: ^_React_Linter, attrs: []ast.Jsx_Attribute_Item) {
	n := len(attrs)
	if n < 2 {
		return
	}
	for i in 1 ..< n {
		if attrs[i].kind == .Spread {
			continue
		}
		for j in 0 ..< i {
			if attrs[j].kind == .Spread {
				continue
			}
			if _jsx_attr_name_equal(&attrs[i], &attrs[j]) {
				prop_name := attrs[i].name.ident if !attrs[i].is_namespaced else (attrs[i].name.namespaced.name.name if attrs[i].name.namespaced != nil else "")
				_emit_diag(
					l,
					.React_Jsx_No_Duplicate_Props,
					attrs[i].span,
					expected = "unique JSX prop name",
					found    = prop_name,
					hint     = "remove or rename the duplicate prop on this JSX element",
				)
				break
			}
		}
	}
}

// =============================================================================
// X14802 & X14812: Iterator Calls (`.map`, `.flatMap`, `Array.from(src, cb)`) & Arrays
// =============================================================================

@(private = "package", require_results)
_match_iterator_call :: proc "contextless" (call: ^ast.Call_Expr) -> (cb_arg_idx: int, ok: bool) {
	if call == nil {
		return 0, false
	}
	sm, is_sm := _unwrap_expr(call.callee).(^ast.Static_Member_Expr)
	if !is_sm || sm == nil {
		return 0, false
	}
	switch sm.property.name {
	case "map", "flatMap":
		if len(call.arguments) >= 1 {
			return 0, true
		}
	case "from":
		if obj, is_id := _unwrap_expr(sm.object).(^ast.Ident_Ref); is_id && obj != nil && obj.name == "Array" {
			if len(call.arguments) >= 2 {
				return 1, true
			}
		}
	}
	return 0, false
}

@(private = "package")
_visit_iterator_call :: proc(l: ^_React_Linter, call: ^ast.Call_Expr, cb_arg_idx: int) {
	_visit_expr(l, call.callee)
	for arg, i in call.arguments {
		if i != cb_arg_idx {
			_visit_argument(l, arg)
			continue
		}
		cb_expr, is_expr := ast.argument_as_expr(arg)
		if !is_expr {
			_visit_argument(l, arg)
			continue
		}
		unw := _unwrap_expr(cb_expr)

		// Extract callback params & body.
		params: ^ast.Formal_Parameters
		concise_ret: ast.Expr
		body_stmts: []ast.Stmt
		is_cb_fn := false

		#partial switch f in unw {
		case ^ast.Arrow_Function_Expr:
			if f != nil {
				is_cb_fn = true
				params = f.params
				switch b in f.body {
				case ^ast.Function_Body:
					if b != nil {
						body_stmts = b.statements
					}
				case ast.Expr:
					concise_ret = b
				}
			}
		case ^ast.Function_Node:
			if f != nil && f.body != nil {
				is_cb_fn = true
				params = f.params
				body_stmts = f.body.statements
			}
		}

		if !is_cb_fn {
			_visit_expr(l, cb_expr)
			continue
		}

		// X14802: Check missing `key` on returned JSX expressions/fragments.
		if .Jsx_Key in l.enabled {
			if concise_ret != nil {
				_check_returned_jsx_key(l, concise_ret)
			} else {
				_check_returned_jsx_key_stmts(l, body_stmts)
			}
		}

		// X14812: Push index param unless this is a static skeleton (`(_, i) => ...` on `Array.from({ length })`/`Array(n).fill(...)`).
		pushed_idx := false
		if (.No_Array_Index_Key in l.enabled) && params != nil && len(params.items) >= 2 {
			if !_is_static_skeleton_iterator(call, cb_arg_idx, params) {
				idx_pat := params.items[1].pattern
				if ap, is_ap := idx_pat.(^ast.Assignment_Pattern); is_ap && ap != nil {
					idx_pat = ap.left
				}
				if idx_id, is_id := idx_pat.(^ast.Binding_Ident); is_id && idx_id != nil {
					pushed_idx = _push_idx_param(l, idx_id.symbol_id, idx_id.name)
				}
			}
		}

		_visit_expr(l, cb_expr)
		_pop_idx_param(l, pushed_idx)
	}
}

@(private = "file")
_check_returned_jsx_key_stmts :: proc(l: ^_React_Linter, stmts: []ast.Stmt, depth: int = 0) {
	if depth >= MAX_REACT_WALK_DEPTH {
		return
	}
	for stmt in stmts {
		_check_returned_jsx_key_stmt(l, stmt, depth + 1)
	}
}

@(private = "file")
_check_returned_jsx_key_stmt :: proc(l: ^_React_Linter, stmt: ast.Stmt, depth: int = 0) {
	if stmt == nil || depth >= MAX_REACT_WALK_DEPTH {
		return
	}
	// Do NOT descend into nested functions/classes.
	#partial switch s in stmt {
	case ^ast.Return_Stmt:
		if s != nil {
			_check_returned_jsx_key(l, s.argument, depth + 1)
		}
	case ^ast.Block_Stmt:
		if s != nil {
			_check_returned_jsx_key_stmts(l, s.body, depth + 1)
		}
	case ^ast.If_Stmt:
		if s != nil {
			_check_returned_jsx_key_stmt(l, s.consequent, depth + 1)
			_check_returned_jsx_key_stmt(l, s.alternate, depth + 1)
		}
	case ^ast.Switch_Stmt:
		if s != nil {
			for sc in s.cases {
				if sc != nil {
					_check_returned_jsx_key_stmts(l, sc.consequent, depth + 1)
				}
			}
		}
	case ^ast.Try_Stmt:
		if s != nil {
			if s.block != nil {
				_check_returned_jsx_key_stmts(l, s.block.body, depth + 1)
			}
			if s.handler != nil && s.handler.body != nil {
				_check_returned_jsx_key_stmts(l, s.handler.body.body, depth + 1)
			}
			if s.finalizer != nil {
				_check_returned_jsx_key_stmts(l, s.finalizer.body, depth + 1)
			}
		}
	case ^ast.For_Stmt:
		if s != nil {
			_check_returned_jsx_key_stmt(l, s.body, depth + 1)
		}
	case ^ast.For_In_Stmt:
		if s != nil {
			_check_returned_jsx_key_stmt(l, s.body, depth + 1)
		}
	case ^ast.For_Of_Stmt:
		if s != nil {
			_check_returned_jsx_key_stmt(l, s.body, depth + 1)
		}
	case ^ast.While_Stmt:
		if s != nil {
			_check_returned_jsx_key_stmt(l, s.body, depth + 1)
		}
	case ^ast.Do_While_Stmt:
		if s != nil {
			_check_returned_jsx_key_stmt(l, s.body, depth + 1)
		}
	case ^ast.Labeled_Stmt:
		if s != nil {
			_check_returned_jsx_key_stmt(l, s.body, depth + 1)
		}
	}
}

@(private = "file")
_check_returned_jsx_key :: proc(l: ^_React_Linter, expr: ast.Expr, depth: int = 0) {
	if expr == nil || depth >= MAX_REACT_WALK_DEPTH {
		return
	}
	unw := _unwrap_expr(expr)
	#partial switch e in unw {
	case ^ast.Jsx_Element:
		if e != nil && !_jsx_has_explicit_key(e) {
			_emit_diag(
				l,
				.React_Jsx_Key,
				e.opening_element.span,
				expected = "explicit key prop on JSX element in iterator",
				found    = _jsx_tag_display_name(e.opening_element.name),
				hint     = "add a unique key={...} prop (spread {...props} does not satisfy key)",
			)
		}
	case ^ast.Jsx_Fragment:
		if e != nil {
			_emit_diag(
				l,
				.React_Jsx_Key,
				e.opening_span,
				expected = "<Fragment key={...}> instead of shorthand <>...</> in iterator",
				found    = "<>",
				hint     = "shorthand fragments cannot carry a key prop; use <Fragment key={...}>",
			)
		}
	case ^ast.Conditional_Expr:
		if e != nil {
			_check_returned_jsx_key(l, e.consequent, depth + 1)
			_check_returned_jsx_key(l, e.alternate, depth + 1)
		}
	case ^ast.Logical_Expr:
		if e != nil {
			if e.op == .And {
				_check_returned_jsx_key(l, e.right, depth + 1)
			} else {
				_check_returned_jsx_key(l, e.left, depth + 1)
				_check_returned_jsx_key(l, e.right, depth + 1)
			}
		}
	case ^ast.Sequence_Expr:
		if e != nil && len(e.expressions) > 0 {
			_check_returned_jsx_key(l, e.expressions[len(e.expressions) - 1], depth + 1)
		}
	}
}

// Check JSX array literals (`[<A />, <B />]`) for missing keys AND duplicate static literal keys.
@(private = "package")
_check_jsx_array_expr :: proc(l: ^_React_Linter, arr: ^ast.Array_Expr) {
	if arr == nil || len(arr.elements) == 0 {
		return
	}

	// Quick scan: skip arrays that contain no JSX elements/fragments at all.
	has_jsx := false
	for el in arr.elements {
		if sub, ok := ast.array_elem_as_expr(el); ok && _expr_directly_produces_jsx(sub) {
			has_jsx = true
			break
		}
	}
	if !has_jsx {
		return
	}

	seen_keys: [16]string = ---
	seen_len := 0
	overflow_keys: ^map[string]struct{}

	for el in arr.elements {
		sub, ok := ast.array_elem_as_expr(el)
		if !ok || sub == nil {
			continue
		}
		_check_returned_jsx_key(l, sub)

		// Also check duplicate static literal keys among direct JSX elements in the array literal.
		if jsx_el, is_jsx := _unwrap_expr(sub).(^ast.Jsx_Element); is_jsx && jsx_el != nil {
			if key_val, key_span, has_static := _extract_static_jsx_key(jsx_el); has_static {
				_check_and_record_sibling_key(l, key_val, key_span, &seen_keys, &seen_len, &overflow_keys)
			}
		}
	}
}

@(private = "file")
_check_duplicate_sibling_keys_children :: proc(l: ^_React_Linter, children: []ast.Jsx_Child) {
	if len(children) < 2 {
		return
	}
	seen_keys: [16]string = ---
	seen_len := 0
	overflow_keys: ^map[string]struct{}

	for &child in children {
		if child.kind != .Element || child.payload.element == nil {
			continue
		}
		if key_val, key_span, has_static := _extract_static_jsx_key(child.payload.element); has_static {
			_check_and_record_sibling_key(l, key_val, key_span, &seen_keys, &seen_len, &overflow_keys)
		}
	}
}

@(private = "file")
_check_and_record_sibling_key :: proc(
	l: ^_React_Linter,
	key_val: string,
	key_span: sp.Span,
	seen_keys: ^[16]string,
	seen_len: ^int,
	overflow_keys: ^^map[string]struct{},
) {
	if overflow_keys^ != nil {
		if key_val in overflow_keys^^ {
			_emit_diag(
				l,
				.React_Jsx_Key,
				key_span,
				expected = "unique key among sibling elements",
				found    = key_val,
				hint     = "duplicate static key among sibling JSX elements causes React reconciliation bugs",
			)
			return
		}
		overflow_keys^^[key_val] = {}
		return
	}

	for i in 0 ..< seen_len^ {
		#no_bounds_check if seen_keys[i] == key_val {
			_emit_diag(
				l,
				.React_Jsx_Key,
				key_span,
				expected = "unique key among sibling elements",
				found    = key_val,
				hint     = "duplicate static key among sibling JSX elements causes React reconciliation bugs",
			)
			return
		}
	}

	if seen_len^ < len(seen_keys) {
		#no_bounds_check seen_keys[seen_len^] = key_val
		seen_len^ += 1
		return
	}

	// Spill inline buffer + new key into arena-backed map for O(1) lookups.
	m, err := new(map[string]struct{}, l.work_alloc)
	if err != nil {
		return
	}
	m^ = make(map[string]struct{}, 32, l.work_alloc)
	for i in 0 ..< seen_len^ {
		#no_bounds_check m^[seen_keys[i]] = {}
	}
	m^[key_val] = {}
	overflow_keys^ = m
}

@(private = "file", require_results)
_extract_static_jsx_key :: proc "contextless" (el: ^ast.Jsx_Element) -> (string, sp.Span, bool) {
	for &attr in el.opening_element.attributes {
		if attr.kind == .Spread || attr.is_namespaced || attr.name.ident != "key" {
			continue
		}
		switch attr.kind {
		case .String:
			if .Has_Lone_Surrogate not_in attr.str_flags {
				if s, ok := str.js_str_as_utf8(attr.value.str); ok {
					return s, attr.span, true
				}
			}
		case .Expr:
			if s, ok := _static_key_literal_str(attr.value.expr); ok {
				return s, attr.span, true
			}
		case .Boolean, .Element, .Fragment, .Spread:
		}
		return "", sp.SPAN_NONE, false
	}
	return "", sp.SPAN_NONE, false
}

@(private = "file", require_results)
_static_key_literal_str :: proc "contextless" (expr: ast.Expr) -> (string, bool) {
	unw := _unwrap_expr(expr)
	#partial switch e in unw {
	case ^ast.String_Literal:
		return _string_lit_value(e)
	case ^ast.Template_Literal:
		if e != nil && len(e.expressions) == 0 && len(e.quasis) == 1 {
			q := &e.quasis[0]
			if .Cooked_Invalid not_in q.flags && .Has_Lone_Surrogate not_in q.flags {
				return str.js_str_as_utf8(q.cooked)
			}
		}
	case ^ast.Numeric_Literal:
		if e != nil && len(e.raw) > 0 {
			return e.raw, true
		}
	case ^ast.BigInt_Literal:
		if e != nil && len(e.value) > 0 {
			return e.value, true
		}
	case ^ast.Boolean_Literal:
		if e != nil {
			return "true" if e.value else "false", true
		}
	case ^ast.Null_Literal:
		return "null", true
	}
	return "", false
}

// =============================================================================
// X14812: Static Skeleton Exemption & Index-Only Key Detection
// =============================================================================

// Exempt static skeletons:
// `Array.from({ length: N }, (_, i) => ...)`
// `Array.from({ length: N }).map((_, i) => ...)`
// `Array(n).fill(...).map((_, i) => ...)`
// `[...Array(n)].map((_, i) => ...)`
@(private = "file", require_results)
_is_static_skeleton_iterator :: proc "contextless" (
	call: ^ast.Call_Expr,
	cb_arg_idx: int,
	params: ^ast.Formal_Parameters,
) -> bool {
	if params == nil || len(params.items) < 2 {
		return false
	}
	// First parameter must be an unused placeholder (`_` or `_...`).
	first_pat := params.items[0].pattern
	first_id, is_id := first_pat.(^ast.Binding_Ident)
	if !is_id || first_id == nil || len(first_id.name) == 0 || first_id.name[0] != '_' {
		return false
	}

	// Case 1: `Array.from({ length: N }, (_, i) => ...)` or `Array.from(Array(n), (_, i) => ...)`.
	if cb_arg_idx == 1 && len(call.arguments) >= 2 {
		if src_expr, ok := ast.argument_as_expr(call.arguments[0]); ok {
			return _is_length_like_array_source(_unwrap_expr(src_expr))
		}
		return false
	}

	// Case 2: `Array(n).fill(...).map(...)`, `Array.from({ length: N }).map(...)`, or `[...Array(n)].map(...)`.
	sm, is_sm := _unwrap_expr(call.callee).(^ast.Static_Member_Expr)
	if !is_sm || sm == nil {
		return false
	}
	recv := _unwrap_expr(sm.object)
	#partial switch r in recv {
	case ^ast.Call_Expr:
		if r != nil {
			if recv_sm, is_recv_sm := _unwrap_expr(r.callee).(^ast.Static_Member_Expr); is_recv_sm && recv_sm != nil {
				switch recv_sm.property.name {
				case "fill":
					if _is_array_ctor_expr(_unwrap_expr(recv_sm.object)) {
						return true
					}
				case "from":
					if obj, is_obj_id := _unwrap_expr(recv_sm.object).(^ast.Ident_Ref); is_obj_id && obj != nil && obj.name == "Array" && len(r.arguments) >= 1 {
						if src_expr, ok := ast.argument_as_expr(r.arguments[0]); ok {
							if _is_length_like_array_source(_unwrap_expr(src_expr)) {
								return true
							}
						}
					}
				}
			}
		}
	case ^ast.Array_Expr:
		if r != nil && len(r.elements) == 1 {
			if sp_el, is_sp := r.elements[0].(^ast.Spread_Element); is_sp && sp_el != nil {
				if _is_array_ctor_expr(_unwrap_expr(sp_el.argument)) {
					return true
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
_is_length_like_array_source :: proc "contextless" (src_unw: ast.Expr) -> bool {
	if obj, is_obj := src_unw.(^ast.Object_Expr); is_obj && obj != nil {
		for prop in obj.properties {
			if op, is_op := prop.(^ast.Object_Property); is_op && op != nil && !(.Computed in op.flags) {
				if op.key == nil && op.ident_key.name == "length" {
					return true
				}
				if kn, is_kn := op.key.(^ast.Ident_Name); is_kn && kn != nil && kn.name == "length" {
					return true
				}
			}
		}
	}
	return _is_array_ctor_expr(src_unw)
}

@(private = "file", require_results)
_is_array_ctor_expr :: proc "contextless" (e: ast.Expr) -> bool {
	#partial switch v in e {
	case ^ast.Call_Expr:
		if v != nil {
			if id, ok := _unwrap_expr(v.callee).(^ast.Ident_Ref); ok && id != nil && id.name == "Array" {
				return true
			}
		}
	case ^ast.New_Expr:
		if v != nil {
			if id, ok := _unwrap_expr(v.callee).(^ast.Ident_Ref); ok && id != nil && id.name == "Array" {
				return true
			}
		}
	}
	return false
}

// Return true iff `expr` uses ONLY the active iterator index param (plus optional static literals),
// e.g. `i`, `String(i)`, `i.toString()`, `` `row-${i}` ``, `"row-" + i`.
// Returns false for composite keys containing any other non-literal expression (e.g. `` `${item.id}-${i}` ``).
@(private = "file", require_results)
_is_index_only_key_expr :: proc "contextless" (l: ^_React_Linter, expr: ast.Expr, depth: int = 0) -> bool {
	if expr == nil || depth >= MAX_REACT_WALK_DEPTH {
		return false
	}
	unw := _unwrap_expr(expr)
	#partial switch e in unw {
	case ^ast.Ident_Ref:
		return _matches_idx_param(l, e)

	case ^ast.Call_Expr:
		if e == nil {
			return false
		}
		// `String(i)`
		if len(e.arguments) == 1 {
			if id, is_id := _unwrap_expr(e.callee).(^ast.Ident_Ref); is_id && id != nil && id.name == "String" {
				if arg_e, ok := ast.argument_as_expr(e.arguments[0]); ok {
					return _is_index_only_key_expr(l, arg_e, depth + 1)
				}
			}
		}
		// `i.toString()`
		if len(e.arguments) == 0 {
			if sm, is_sm := _unwrap_expr(e.callee).(^ast.Static_Member_Expr); is_sm && sm != nil && sm.property.name == "toString" {
				return _is_index_only_key_expr(l, sm.object, depth + 1)
			}
		}

	case ^ast.Template_Literal:
		if e == nil || len(e.expressions) == 0 {
			return false
		}
		has_idx := false
		for sub in e.expressions {
			if _is_index_only_key_expr(l, sub, depth + 1) {
				has_idx = true
			} else if !_is_static_literal_expr(sub) {
				// Composite key with another non-literal expression (`${item.id}-${i}`) -> EXEMPT!
				return false
			}
		}
		return has_idx

	case ^ast.Binary_Expr:
		if e != nil && e.op == .Addition {
			l_idx := _is_index_only_key_expr(l, e.left, depth + 1)
			r_idx := _is_index_only_key_expr(l, e.right, depth + 1)
			l_lit := _is_static_literal_expr(e.left)
			r_lit := _is_static_literal_expr(e.right)
			return (l_idx && (r_lit || r_idx)) || (r_idx && (l_lit || l_idx))
		}
	}
	return false
}

@(private = "file", require_results)
_is_static_literal_expr :: proc "contextless" (expr: ast.Expr) -> bool {
	unw := _unwrap_expr(expr)
	#partial switch e in unw {
	case ^ast.String_Literal, ^ast.Numeric_Literal, ^ast.Boolean_Literal, ^ast.Null_Literal, ^ast.BigInt_Literal:
		return true
	case ^ast.Template_Literal:
		return e != nil && len(e.expressions) == 0
	}
	return false
}

// =============================================================================
// JSX Helpers (Children, Void DOM Elements, Key Presence)
// =============================================================================

// Return true iff `children` contains at least one meaningful JSX child.
// Ignores empty comment expression containers (`{/* ... */}`) and newline-containing whitespace-only `Jsx_Text` (`only_trivia`).
@(private = "package", require_results)
_has_meaningful_jsx_children :: proc "contextless" (children: []ast.Jsx_Child) -> bool {
	for &c in children {
		switch c.kind {
		case .Text:
			if !c.only_trivia && len(c.payload.text) > 0 {
				return true
			}
		case .Expression_Container:
			if c.payload.expr != nil {
				return true
			}
		case .Element, .Fragment, .Spread_Child:
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_is_void_dom_element :: proc "contextless" (tag: string) -> bool {
	switch tag {
	case "area", "base", "br", "col", "embed", "hr", "img", "input",
	     "keygen", "link", "meta", "param", "source", "track", "wbr":
		return true
	}
	return false
}

@(private = "file", require_results)
_jsx_has_explicit_key :: proc "contextless" (el: ^ast.Jsx_Element) -> bool {
	for &attr in el.opening_element.attributes {
		if attr.kind != .Spread && !attr.is_namespaced && attr.name.ident == "key" {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_expr_directly_produces_jsx :: proc "contextless" (expr: ast.Expr, depth: int = 0) -> bool {
	if expr == nil || depth >= MAX_REACT_WALK_DEPTH {
		return false
	}
	unw := _unwrap_expr(expr)
	#partial switch e in unw {
	case ^ast.Jsx_Element, ^ast.Jsx_Fragment:
		return true
	case ^ast.Conditional_Expr:
		return e != nil && (_expr_directly_produces_jsx(e.consequent, depth + 1) || _expr_directly_produces_jsx(e.alternate, depth + 1))
	case ^ast.Logical_Expr:
		return e != nil && (_expr_directly_produces_jsx(e.left, depth + 1) || _expr_directly_produces_jsx(e.right, depth + 1))
	}
	return false
}

@(private = "file", require_results)
_jsx_tag_display_name :: proc "contextless" (name: ast.Jsx_Element_Name) -> string {
	switch n in name {
	case ast.Jsx_Identifier:
		return n.name
	case ^ast.Ident_Ref:
		return n.name if n != nil else ""
	case ^ast.Jsx_Namespaced_Name:
		return n.name.name if n != nil else ""
	case ^ast.Jsx_Member_Expression:
		return n.property.name if n != nil else ""
	case ^ast.This_Expr:
		return "this"
	}
	return ""
}
