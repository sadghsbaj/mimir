#+vet explicit-allocators
package semantic

import "core:mem"
import sp "mimir:span"
import "mimir:str"
import "mimir:syntax"

// Flat record describing a single declared class element (method, property, accessor).
Class_Element_Record :: struct {
	name:        str.Atom,
	span:        sp.Span,
	flags:       syntax.Class_Element_Flags,
	is_private:  bool,
	is_static:   bool,
	is_abstract: bool,
	is_override: bool,
}

// Flat record describing a `#private` identifier reference inside a class body.
Private_Ident_Ref :: struct {
	name:           str.Atom,
	span:           sp.Span,
	node_id:        syntax.Node_Id,
	resolved_class: syntax.Class_Id,
	resolved_elem:  syntax.Class_Element_Id,
}

// Per-class metadata indexing contiguous slices into `Class_Table.elements` and `private_refs`.
Class_Entry :: struct {
	parent_class:    syntax.Class_Id,
	decl_node_id:    syntax.Node_Id,
	elem_start:      u32,
	elem_len:        u32,
	elem_cap:        u32,
	priv_ref_start:  u32,
	priv_ref_len:    u32,
	priv_ref_cap:    u32,
	is_abstract:     bool,
	has_super_class: bool,
}

// Flat arena-backed table of classes, their elements, and private identifier references.
Class_Table :: struct {
	classes:      [dynamic]Class_Entry,
	elements:     [dynamic]Class_Element_Record,
	private_refs: [dynamic]Private_Ident_Ref,
	class_stack:  [dynamic]syntax.Class_Id,
	allocator:    mem.Allocator,
}

@(require_results)
class_table_init :: proc(
	tbl: ^Class_Table,
	allocator: mem.Allocator = context.allocator,
) -> mem.Allocator_Error {
	tbl^ = {}
	tbl.allocator = allocator
	tbl.classes.allocator = allocator
	tbl.elements.allocator = allocator
	tbl.private_refs.allocator = allocator
	tbl.class_stack.allocator = allocator

	return nil
}

class_table_destroy :: proc(tbl: ^Class_Table) {
	if tbl == nil {
		return
	}
	delete(tbl.classes)
	delete(tbl.elements)
	delete(tbl.private_refs)
	delete(tbl.class_stack)
	tbl^ = {}
}

// Enter a new class declaration/expression, pushing it onto the active class stack.
@(require_results)
class_table_enter_class :: proc(
	tbl: ^Class_Table,
	decl_node_id: syntax.Node_Id,
	is_abstract := false,
	has_super_class := false,
) -> syntax.Class_Id {
	parent := class_table_current_class(tbl)
	id := syntax.Class_Id(len(tbl.classes))
	if _, err := append(
		&tbl.classes,
		Class_Entry{
			parent_class    = parent,
			decl_node_id    = decl_node_id,
			is_abstract     = is_abstract,
			has_super_class = has_super_class,
		},
	); err != nil {
		return syntax.CLASS_ID_NONE
	}
	if _, err := append(&tbl.class_stack, id); err != nil {
		_ = pop(&tbl.classes)
		return syntax.CLASS_ID_NONE
	}
	return id
}

// Leave the innermost active class on the build stack.
class_table_leave_class :: proc(tbl: ^Class_Table) {
	if len(tbl.class_stack) > 0 {
		_ = pop(&tbl.class_stack)
	}
}

// Return the innermost active class ID during build, or `CLASS_ID_NONE` if outside any class.
@(require_results)
class_table_current_class :: #force_inline proc "contextless" (tbl: ^Class_Table) -> syntax.Class_Id {
	if len(tbl.class_stack) == 0 {
		return syntax.CLASS_ID_NONE
	}
	return tbl.class_stack[len(tbl.class_stack) - 1]
}

// Append an element record to `class_id` in O(1) amortized time, maintaining a contiguous
// per-class slice even when nested classes interleave element additions.
@(require_results)
class_table_add_element :: proc(
	tbl: ^Class_Table,
	class_id: syntax.Class_Id,
	rec: Class_Element_Record,
) -> syntax.Class_Element_Id {
	if syntax.class_id_is_none(class_id) || int(class_id) >= len(tbl.classes) {
		return syntax.CLASS_ELEMENT_ID_NONE
	}

	entry := &tbl.classes[class_id]
	elem_local_id := syntax.Class_Element_Id(entry.elem_len)

	if entry.elem_len < entry.elem_cap {
		idx := int(entry.elem_start) + int(entry.elem_len)
		if idx < len(tbl.elements) {
			tbl.elements[idx] = rec
			entry.elem_len += 1
			return elem_local_id
		}
	}

	if entry.elem_len == 0 {
		entry.elem_start = u32(len(tbl.elements))
		if _, err := append(&tbl.elements, rec); err != nil {
			return syntax.CLASS_ELEMENT_ID_NONE
		}
		entry.elem_len = 1
		entry.elem_cap = 1
		return elem_local_id
	}

	if entry.elem_start + entry.elem_cap == u32(len(tbl.elements)) {
		if _, err := append(&tbl.elements, rec); err != nil {
			return syntax.CLASS_ELEMENT_ID_NONE
		}
		entry.elem_len += 1
		entry.elem_cap = entry.elem_len
		return elem_local_id
	}

	return _class_table_relocate_and_add_element(tbl, entry, rec, elem_local_id)
}

@(private = "file", cold, require_results)
_class_table_relocate_and_add_element :: #force_no_inline proc(
	tbl: ^Class_Table,
	entry: ^Class_Entry,
	rec: Class_Element_Record,
	elem_local_id: syntax.Class_Element_Id,
) -> syntax.Class_Element_Id {
	// Interleaved nested class: relocate with geometric 2x capacity so repeated interleaving is O(1) amortized.
	old_start := int(entry.elem_start)
	old_len := int(entry.elem_len)
	new_cap := max(old_len * 2, 8)
	cur_len := len(tbl.elements)
	if err := resize(&tbl.elements, cur_len + new_cap); err != nil {
		return syntax.CLASS_ELEMENT_ID_NONE
	}
	copy(tbl.elements[cur_len:cur_len + old_len], tbl.elements[old_start:old_start + old_len])
	tbl.elements[cur_len + old_len] = rec
	entry.elem_start = u32(cur_len)
	entry.elem_len = u32(old_len + 1)
	entry.elem_cap = u32(new_cap)
	return elem_local_id
}

// Record a `#private` identifier reference owned by `class_id` in O(1) amortized time,
// keeping each class's private reference slice contiguous across interleaved nested classes.
class_table_add_private_ref :: proc(
	tbl: ^Class_Table,
	class_id: syntax.Class_Id,
	ref: Private_Ident_Ref,
) {
	if syntax.class_id_is_none(class_id) || int(class_id) >= len(tbl.classes) {
		return
	}

	entry := &tbl.classes[class_id]
	if entry.priv_ref_len < entry.priv_ref_cap {
		idx := int(entry.priv_ref_start) + int(entry.priv_ref_len)
		if idx < len(tbl.private_refs) {
			tbl.private_refs[idx] = ref
			entry.priv_ref_len += 1
			return
		}
	}

	if entry.priv_ref_len == 0 {
		entry.priv_ref_start = u32(len(tbl.private_refs))
		if _, err := append(&tbl.private_refs, ref); err != nil {
			return
		}
		entry.priv_ref_len = 1
		entry.priv_ref_cap = 1
		return
	}

	if entry.priv_ref_start + entry.priv_ref_cap == u32(len(tbl.private_refs)) {
		if _, err := append(&tbl.private_refs, ref); err != nil {
			return
		}
		entry.priv_ref_len += 1
		entry.priv_ref_cap = entry.priv_ref_len
		return
	}

	_class_table_relocate_and_add_private_ref(tbl, entry, ref)
}

@(private = "file", cold)
_class_table_relocate_and_add_private_ref :: #force_no_inline proc(
	tbl: ^Class_Table,
	entry: ^Class_Entry,
	ref: Private_Ident_Ref,
) {
	old_start := int(entry.priv_ref_start)
	old_len := int(entry.priv_ref_len)
	new_cap := max(old_len * 2, 8)
	cur_len := len(tbl.private_refs)
	if err := resize(&tbl.private_refs, cur_len + new_cap); err != nil {
		return
	}
	copy(
		tbl.private_refs[cur_len:cur_len + old_len],
		tbl.private_refs[old_start:old_start + old_len],
	)
	tbl.private_refs[cur_len + old_len] = ref
	entry.priv_ref_start = u32(cur_len)
	entry.priv_ref_len = u32(old_len + 1)
	entry.priv_ref_cap = u32(new_cap)
}

// Resolve a `#private` identifier starting at `start_class` and walking enclosing
// `parent_class` links until a matching private element declaration is found.
@(require_results)
class_table_resolve_private_ident :: proc "contextless" (
	tbl: ^Class_Table,
	start_class: syntax.Class_Id,
	name: str.Atom,
) -> (
	class_id: syntax.Class_Id,
	elem_id: syntax.Class_Element_Id,
	ok: bool,
) {
	if name == str.ATOM_NONE {
		return syntax.CLASS_ID_NONE, syntax.CLASS_ELEMENT_ID_NONE, false
	}

	cur := start_class
	steps := 0
	max_steps := len(tbl.classes)
	for !syntax.class_id_is_none(cur) && int(cur) < max_steps && steps < max_steps {
		elems := class_table_elements(tbl, cur)
		for elem, i in elems {
			if elem.is_private && elem.name == name {
				return cur, syntax.Class_Element_Id(i), true
			}
		}
		cur = tbl.classes[cur].parent_class
		steps += 1
	}

	return syntax.CLASS_ID_NONE, syntax.CLASS_ELEMENT_ID_NONE, false
}

// Return the slice of declared elements belonging to `class_id`.
@(require_results)
class_table_elements :: #force_inline proc "contextless" (
	tbl: ^Class_Table,
	class_id: syntax.Class_Id,
) -> []Class_Element_Record {
	if syntax.class_id_is_none(class_id) || int(class_id) >= len(tbl.classes) {
		return nil
	}
	entry := tbl.classes[class_id]
	if entry.elem_len == 0 {
		return nil
	}
	start := int(entry.elem_start)
	end := start + int(entry.elem_len)
	if end > len(tbl.elements) {
		return nil
	}
	return tbl.elements[start:end]
}

// Return the slice of private identifier references recorded in `class_id`.
@(require_results)
class_table_private_refs :: #force_inline proc "contextless" (
	tbl: ^Class_Table,
	class_id: syntax.Class_Id,
) -> []Private_Ident_Ref {
	if syntax.class_id_is_none(class_id) || int(class_id) >= len(tbl.classes) {
		return nil
	}
	entry := tbl.classes[class_id]
	if entry.priv_ref_len == 0 {
		return nil
	}
	start := int(entry.priv_ref_start)
	end := start + int(entry.priv_ref_len)
	if end > len(tbl.private_refs) {
		return nil
	}
	return tbl.private_refs[start:end]
}

// Return the total number of classes registered in `tbl`.
@(require_results)
class_table_count :: #force_inline proc "contextless" (tbl: ^Class_Table) -> u32 {
	return u32(len(tbl.classes))
}

// Return the `Class_Entry` metadata for `class_id`.
@(require_results)
class_table_entry :: #force_inline proc "contextless" (
	tbl: ^Class_Table,
	class_id: syntax.Class_Id,
) -> (
	Class_Entry,
	bool,
) {
	if syntax.class_id_is_none(class_id) || int(class_id) >= len(tbl.classes) {
		return {}, false
	}
	return tbl.classes[class_id], true
}
