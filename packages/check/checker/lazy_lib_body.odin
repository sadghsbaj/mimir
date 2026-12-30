#+vet explicit-allocators
// On-demand worker-local materialization of lazily skipped `.Lib` `.d.ts` interface & type-literal bodies.
package checker

import "mimir:ast"
import "mimir:parser"
import sp "mimir:span"
import "mimir:syntax"
import binder "mimir_check:binder"
import ct "mimir_check:types"

// Cache key identifying a lazily skipped AST body (`Ts_Interface_Body` or `Ts_Type_Literal`) in a `.Lib` file.
Lazy_Body_Key :: struct {
	file_id: binder.File_Id,
	node_id: syntax.Node_Id,
}

// Active local type-parameter binding introduced inside a lazily materialized body
// (e.g. generic method `<U>`, mapped type `[P in K]`, or conditional `infer R`).
Lazy_Type_Param_Binding :: struct {
	name:    string, // zero-copy slice into immutable Lib_Unit `sf.text`
	type_id: ct.Type_Id,
}

// Re-entrant lexical context frame for resolving a lazily materialized `.Lib` body.
// `tp_base` isolates nested lazy bodies (e.g. resolving `Array.map<U>` triggering `Promise`
// materialization) so outer method type parameters never leak into inner lazy bodies.
Lazy_Context_Frame :: struct {
	file_id:           binder.File_Id,
	context_node:      syntax.Node_Id,
	tp_base:           int,
	saved_alias_depth: int,
}

// Worker-private state for lazy `.Lib` body materialization.
// All parsed AST nodes live in `c.arena` (freed automatically on `checker_destroy`),
// and the shared `Program` / `Program_Binder` remain 100% immutable across worker threads.
Lazy_Lib_State :: struct {
	bodies:        map[Lazy_Body_Key][]ast.Ts_Signature,
	context_stack: [dynamic]Lazy_Context_Frame,
	type_params:   [dynamic]Lazy_Type_Param_Binding,
}

@(private = "package")
_lazy_lib_destroy :: proc(s: ^Lazy_Lib_State) {
	if s == nil {
		return
	}
	if s.bodies.allocator.procedure != nil {
		delete(s.bodies)
	}
	if s.context_stack.allocator.procedure != nil {
		delete(s.context_stack)
	}
	if s.type_params.allocator.procedure != nil {
		delete(s.type_params)
	}
	s^ = {}
}

// Return true iff `c` is currently evaluating inside a lazily materialized body from `file_id`.
@(private = "package", require_results)
_lazy_lib_is_active :: #force_inline proc "contextless" (c: ^Checker, file_id: binder.File_Id) -> bool {
	n := len(c.lazy_lib.context_stack)
	if n == 0 {
		return false
	}
	return c.lazy_lib.context_stack[n - 1].file_id == file_id
}

// Map a lazily parsed node's `NODE_ID_NONE` to the enclosing bound declaration's `context_node`
// so `binder.resolve_name` walks the interface/namespace/global lexical scope cleanly.
@(private = "package", require_results)
_lazy_lib_resolve_context :: #force_inline proc "contextless" (
	c: ^Checker,
	file_id: binder.File_Id,
	node_id: syntax.Node_Id,
) -> syntax.Node_Id {
	if node_id != syntax.NODE_ID_NONE {
		return node_id
	}
	n := len(c.lazy_lib.context_stack)
	if n > 0 && c.lazy_lib.context_stack[n - 1].file_id == file_id {
		return c.lazy_lib.context_stack[n - 1].context_node
	}
	return syntax.NODE_ID_NONE
}

// Enter a lazy body evaluation frame anchored at bound `context_node` (e.g. `iface.id` or `tl.id`).
// Temporarily zeroes `c.resolving_type_alias_depth` so lazily parsed nodes (`id == NODE_ID_NONE`)
// are resolved immediately instead of deferred via `f.nodes[NODE_ID_NONE]`.
@(private = "package")
_lazy_lib_enter :: proc(c: ^Checker, file_id: binder.File_Id, context_node: syntax.Node_Id) {
	if c.lazy_lib.context_stack.allocator.procedure == nil {
		c.lazy_lib.context_stack, _ = make([dynamic]Lazy_Context_Frame, 0, 8, c.heap_alloc)
	}
	_, _ = append(&c.lazy_lib.context_stack, Lazy_Context_Frame{
		file_id           = file_id,
		context_node      = context_node,
		tp_base           = len(c.lazy_lib.type_params),
		saved_alias_depth = c.resolving_type_alias_depth,
	})
	c.resolving_type_alias_depth = 0
}

// Exit the innermost lazy body evaluation frame, restoring type-param scope and alias depth.
@(private = "package")
_lazy_lib_exit :: proc(c: ^Checker) {
	n := len(c.lazy_lib.context_stack)
	if n == 0 {
		return
	}
	frame := pop(&c.lazy_lib.context_stack)
	c.resolving_type_alias_depth = frame.saved_alias_depth
	if frame.tp_base < len(c.lazy_lib.type_params) {
		resize(&c.lazy_lib.type_params, frame.tp_base)
	}
}

@(private = "package", require_results)
_lazy_lib_tp_mark :: #force_inline proc "contextless" (c: ^Checker) -> int {
	return len(c.lazy_lib.type_params)
}

@(private = "package")
_lazy_lib_tp_restore :: proc(c: ^Checker, mark: int) {
	if mark < len(c.lazy_lib.type_params) {
		resize(&c.lazy_lib.type_params, mark)
	}
}

@(private = "package")
_lazy_lib_push_type_param :: proc(c: ^Checker, name: string, type_id: ct.Type_Id) {
	if len(name) == 0 || type_id == ct.TYPE_NONE {
		return
	}
	if c.lazy_lib.type_params.allocator.procedure == nil {
		c.lazy_lib.type_params, _ = make([dynamic]Lazy_Type_Param_Binding, 0, 16, c.heap_alloc)
	}
	_, _ = append(&c.lazy_lib.type_params, Lazy_Type_Param_Binding{
		name    = name,
		type_id = type_id,
	})
}

// Look up a local type parameter introduced inside the current active lazy body frame.
@(private = "package", require_results)
_lazy_lib_lookup_type_param :: proc "contextless" (
	c: ^Checker,
	file_id: binder.File_Id,
	name: string,
) -> (
	ct.Type_Id,
	bool,
) {
	n := len(c.lazy_lib.context_stack)
	if n == 0 || len(name) == 0 {
		return ct.TYPE_NONE, false
	}
	frame := c.lazy_lib.context_stack[n - 1]
	if frame.file_id != file_id {
		return ct.TYPE_NONE, false
	}
	for i := len(c.lazy_lib.type_params) - 1; i >= frame.tp_base; i -= 1 {
		if c.lazy_lib.type_params[i].name == name {
			return c.lazy_lib.type_params[i].type_id, true
		}
	}
	return ct.TYPE_NONE, false
}

// Materialize (or return cached) parsed `[]ast.Ts_Signature` for a lazily skipped `{ ... }` body
// into `c.arena`. 100% worker-local and thread-safe.
@(private = "package", require_results)
_lazy_lib_materialize_body :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	body_node_id: syntax.Node_Id,
	body_span: sp.Span,
) -> []ast.Ts_Signature {
	key := Lazy_Body_Key{
		file_id = file_id,
		node_id = body_node_id,
	}
	if c.lazy_lib.bodies.allocator.procedure != nil {
		if cached, hit := c.lazy_lib.bodies[key]; hit {
			return cached
		}
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || f.sf == nil {
		return nil
	}
	members, _ := parser.parse_lazy_ts_signatures(&c.arena, f.sf, body_span)
	if c.lazy_lib.bodies.allocator.procedure == nil {
		c.lazy_lib.bodies, _ = make(map[Lazy_Body_Key][]ast.Ts_Signature, 32, c.heap_alloc)
	}
	c.lazy_lib.bodies[key] = members
	return members
}

// Return the member signatures of `body`, materializing lazily into `c.arena` if `body.lazy == true`.
@(private = "package", require_results)
_get_interface_body_members :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	body: ^ast.Ts_Interface_Body,
) -> []ast.Ts_Signature {
	if body == nil {
		return nil
	}
	if !body.lazy {
		return body.body
	}
	return _lazy_lib_materialize_body(c, file_id, body.id, body.span)
}

// Return the member signatures of `tl`, materializing lazily into `c.arena` if `tl.lazy == true`.
@(private = "package", require_results)
_get_type_literal_members :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	tl: ^ast.Ts_Type_Literal,
) -> []ast.Ts_Signature {
	if tl == nil {
		return nil
	}
	if !tl.lazy {
		return tl.members
	}
	return _lazy_lib_materialize_body(c, file_id, tl.id, tl.span)
}

// Populate signatures of an interface declaration, transparently handling lazy `.Lib` bodies.
@(private = "package")
_populate_interface_body_signatures :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	mb_mark: Member_Builder_Mark,
	iface: ^ast.Ts_Interface_Declaration,
) {
	if iface == nil || iface.body == nil {
		return
	}
	if !iface.body.lazy {
		_populate_ts_signatures(c, file_id, mb_mark, iface.body.body)
		if c.diags != nil {
			_check_ts_signature_list_rules(c, file_id, iface.body.body)
		}
		return
	}
	members := _lazy_lib_materialize_body(c, file_id, iface.body.id, iface.body.span)
	if len(members) == 0 {
		return
	}
	_lazy_lib_enter(c, file_id, iface.id)
	defer _lazy_lib_exit(c)
	_populate_ts_signatures(c, file_id, mb_mark, members)
	if c.diags != nil {
		_check_ts_signature_list_rules(c, file_id, members)
	}
}

// Populate signatures of a `Ts_Type_Literal`, transparently handling lazy `.Lib` bodies.
@(private = "package")
_populate_type_literal_signatures :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	mb_mark: Member_Builder_Mark,
	tl: ^ast.Ts_Type_Literal,
	check_rules: bool = false,
) {
	if tl == nil {
		return
	}
	if !tl.lazy {
		_populate_ts_signatures(c, file_id, mb_mark, tl.members)
		if check_rules && c.diags != nil {
			_check_ts_signature_list_rules(c, file_id, tl.members)
		}
		return
	}
	members := _lazy_lib_materialize_body(c, file_id, tl.id, tl.span)
	if len(members) == 0 {
		return
	}
	_lazy_lib_enter(c, file_id, tl.id)
	defer _lazy_lib_exit(c)
	_populate_ts_signatures(c, file_id, mb_mark, members)
	if check_rules && c.diags != nil {
		_check_ts_signature_list_rules(c, file_id, members)
	}
}
