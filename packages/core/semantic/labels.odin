#+vet explicit-allocators
package semantic

import "core:mem"
import sp "mimir:span"
import "mimir:str"
import "mimir:syntax"

// Active labeled statement entry tracked during semantic traversal.
Label_Entry :: struct {
	name:         str.Atom,
	span:         sp.Span,
	stmt_node_id: syntax.Node_Id,
	label_id:     syntax.Label_Id,
	used:         bool,
	is_iteration: bool,
}

// Tracks lexical label scopes, function/static-block jump boundaries, duplicates, and unused labels.
Label_Builder :: struct {
	stack:              [dynamic]Label_Entry,
	jump_boundaries:    [dynamic]int,
	unused_label_nodes: [dynamic]syntax.Node_Id,
	next_label_id:      u32,
	allocator:          mem.Allocator,
}

@(require_results)
label_builder_init :: proc(
	lb: ^Label_Builder,
	allocator: mem.Allocator = context.allocator,
) -> mem.Allocator_Error {
	lb^ = {}
	lb.allocator = allocator

	stack, s_err := make([dynamic]Label_Entry, 0, 0, allocator)
	if s_err != nil {
		label_builder_destroy(lb)
		return s_err
	}
	lb.stack = stack

	boundaries, b_err := make([dynamic]int, 0, 0, allocator)
	if b_err != nil {
		label_builder_destroy(lb)
		return b_err
	}
	lb.jump_boundaries = boundaries

	unused, u_err := make([dynamic]syntax.Node_Id, 0, 0, allocator)
	if u_err != nil {
		label_builder_destroy(lb)
		return u_err
	}
	lb.unused_label_nodes = unused

	return nil
}

label_builder_destroy :: proc(lb: ^Label_Builder) {
	if lb == nil {
		return
	}
	delete(lb.stack)
	delete(lb.jump_boundaries)
	delete(lb.unused_label_nodes)
	lb^ = {}
}

// Push a jump boundary upon entering a `Function_Body` or class `Static_Block`.
// `break`/`continue` cannot target labels declared below this boundary, and inner labels
// with the same name do not conflict with outer labels.
label_push_boundary :: proc(lb: ^Label_Builder) {
	append(&lb.jump_boundaries, len(lb.stack))
}

// Pop the innermost jump boundary upon leaving a `Function_Body` or class `Static_Block`.
label_pop_boundary :: proc(lb: ^Label_Builder) {
	if len(lb.jump_boundaries) > 0 {
		_ = pop(&lb.jump_boundaries)
	}
}

// Enter a labeled statement. Checks for duplicate labels within the current jump boundary,
// always pushes the entry onto the stack so `label_leave` pairs 1:1 even on error recovery,
// and returns the newly assigned `Label_Id` along with any duplicate span.
@(require_results)
label_enter :: proc(
	lb: ^Label_Builder,
	name: str.Atom,
	span: sp.Span,
	stmt_node_id: syntax.Node_Id,
	is_iteration: bool,
) -> (
	id: syntax.Label_Id,
	duplicate_span: sp.Span,
	is_dup: bool,
) {
	boundary := _label_current_boundary(lb)
	duplicate_span = sp.SPAN_NONE

	for i := len(lb.stack) - 1; i >= boundary; i -= 1 {
		if lb.stack[i].name == name {
			duplicate_span = lb.stack[i].span
			is_dup = true
			break
		}
	}

	id = syntax.Label_Id(lb.next_label_id)
	lb.next_label_id += 1
	append(
		&lb.stack,
		Label_Entry{
			name         = name,
			span         = span,
			stmt_node_id = stmt_node_id,
			label_id     = id,
			used         = false,
			is_iteration = is_iteration,
		},
	)
	return id, duplicate_span, is_dup
}

// Leave the innermost labeled statement, recording `stmt_node_id` in `unused_label_nodes`
// if no `break`/`continue` within its jump boundary targeted it.
label_leave :: proc(lb: ^Label_Builder) {
	if len(lb.stack) == 0 {
		return
	}
	entry := pop(&lb.stack)
	if !entry.used {
		append(&lb.unused_label_nodes, entry.stmt_node_id)
	}
}

// Resolve a `break <name>` or `continue <name>` target.
// - If found within the current function/static-block boundary, marks the label `used`
//   and returns `(entry, true, false)`.
// - If found only outside the current boundary, leaves `used` untouched and returns
//   `(entry, false, true)` so callers can emit a jump-boundary diagnostic.
// - If not found anywhere, returns a sentinel entry with `(false, false)`.
@(require_results)
label_reference :: proc(
	lb: ^Label_Builder,
	name: str.Atom,
) -> (
	entry: Label_Entry,
	found_in_fn: bool,
	crossed_fn_boundary: bool,
) {
	boundary := _label_current_boundary(lb)

	for i := len(lb.stack) - 1; i >= boundary; i -= 1 {
		if lb.stack[i].name == name {
			lb.stack[i].used = true
			return lb.stack[i], true, false
		}
	}

	for i := boundary - 1; i >= 0; i -= 1 {
		if lb.stack[i].name == name {
			return lb.stack[i], false, true
		}
	}

	return Label_Entry{
			name         = str.ATOM_NONE,
			span         = sp.SPAN_NONE,
			stmt_node_id = syntax.NODE_ID_NONE,
			label_id     = syntax.LABEL_ID_NONE,
		},
		false,
		false
}

@(private = "file", require_results)
_label_current_boundary :: #force_inline proc "contextless" (lb: ^Label_Builder) -> int {
	if len(lb.jump_boundaries) == 0 {
		return 0
	}
	return lb.jump_boundaries[len(lb.jump_boundaries) - 1]
}
