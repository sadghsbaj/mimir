#+vet explicit-allocators
#+private
package semantic

import "mimir:ast"
import "mimir:diag"
import "mimir:ecmascript"
import sp "mimir:span"
import "mimir:str"
import "mimir:syntax"

// =============================================================================
// Helper Queries on Redeclaration Chains & Ancestors
// =============================================================================

@(require_results)
_redecl_chain_first_last :: proc "contextless" (
	s: ^Scoping,
	sym_id: syntax.Symbol_Id,
) -> (
	first: Redeclaration_Entry,
	prev: Redeclaration_Entry,
	last: Redeclaration_Entry,
	count: int,
) {
	head := scoping_symbol_redecl_head(s, sym_id)
	if syntax.redeclaration_id_is_none(head) || int(head) >= len(s.redeclarations) {
		return
	}
	if meta, ok := s.redecl_meta[sym_id]; ok &&
	   int(meta.prev) < len(s.redeclarations) &&
	   int(meta.tail) < len(s.redeclarations) {
		return s.redeclarations[head], s.redeclarations[meta.prev], s.redeclarations[meta.tail], int(meta.count)
	}
	cur := head
	for !syntax.redeclaration_id_is_none(cur) && int(cur) < len(s.redeclarations) {
		entry := s.redeclarations[cur]
		if count == 0 {
			first = entry
		}
		prev = last
		last = entry
		count += 1
		cur = entry.next
	}
	return
}

@(require_results)
_is_function_decl_part_of_if_stmt :: proc "contextless" (
	fn: ^ast.Function_Node,
	b: ^Semantic_Builder,
) -> bool {
	if fn == nil || !_is_function_decl(fn) || _strict_mode(b) {
		return false
	}
	parent, ok := ancestry_parent(&b.ancestry)
	if !ok {
		return false
	}
	_, is_if := parent.node.(^ast.If_Stmt)
	return is_if
}

@(require_results)
_is_in_class_static_block :: proc "contextless" (b: ^Semantic_Builder) -> bool {
	cur := b.current_scope_id
	steps := 0
	max_steps := int(scoping_scope_count(&b.sem.scoping))
	for !syntax.scope_id_is_none(cur) && steps < max_steps {
		flags := scoping_scope_flags(&b.sem.scoping, cur)
		if .Class_Static_Block in flags {
			return true
		}
		if .Function in flags {
			return false
		}
		cur = scoping_scope_parent(&b.sem.scoping, cur)
		steps += 1
	}
	return false
}

@(require_results)
_is_in_formal_parameters :: proc "contextless" (b: ^Semantic_Builder) -> bool {
	n := ancestry_len(&b.ancestry)
	for i := n - 2; i >= 0; i -= 1 {
		f, _ := ancestry_index(&b.ancestry, i)
		#partial switch _ in f.node {
		case ^ast.Formal_Parameter:
			return true
		case ^ast.Binding_Rest_Element:
			if i > 0 {
				parent, _ := ancestry_index(&b.ancestry, i - 1)
				if _, is_rest := parent.node.(^ast.Formal_Parameter_Rest); is_rest {
					return true
				}
			}
		case ^ast.Program, ^ast.Function_Node, ^ast.Arrow_Function_Expr:
			return false
		}
	}
	return false
}

// =============================================================================
// 1. Duplicate Class Elements
// =============================================================================

_Class_Elem_Key :: struct {
	name:       str.Atom,
	is_private: bool,
	is_static:  bool,
}

@(private = "file")
_emit_dup_class_elem_error :: #force_no_inline proc(
	b: ^Semantic_Builder,
	elem: Class_Element_Record,
	prev: Class_Element_Record,
	is_ts: bool,
) {
	is_dup := true
	if ((.Getter in elem.flags) || (.Setter in elem.flags)) &&
	   ((.Getter in prev.flags) || (.Setter in prev.flags)) {
		is_dup = (elem.flags == prev.flags) || (elem.is_static != prev.is_static)
	}
	if !elem.is_private {
		is_dup = is_dup && (elem.is_static == prev.is_static)
	}

	if is_dup {
		name_str := scoping_atom_str(&b.sem.scoping, elem.name)
		if elem.is_private && elem.is_static != prev.is_static && is_ts {
			_emit_error(
				b,
				diag.DIAG_T_STATIC_INSTANCE_PRIVATE,
				elem.span,
				"static_and_instance_private",
				found = name_str,
				prev_span = prev.span,
			)
		} else {
			_emit_error(
				b,
				diag.DIAG_S_REDECLARATION,
				elem.span,
				"duplicate_class_element",
				found = name_str,
				prev_span = prev.span,
			)
		}
	}
}

@(private = "file")
_check_duplicate_class_elements_large :: #force_no_inline proc(
	b: ^Semantic_Builder,
	elems: []Class_Element_Record,
	is_ts: bool,
) {
	if b.has_seen_class_elems {
		if len(b.seen_class_elems) > 0 {
			clear(&b.seen_class_elems)
		}
	} else {
		b.seen_class_elems = make(map[_Class_Elem_Key][2]u32, max(len(elems), 16), b.allocator)
		b.has_seen_class_elems = true
	}

	for elem, idx in elems {
		if !elem.is_private && !is_ts {
			continue
		}
		key := _Class_Elem_Key{
			name       = elem.name,
			is_private = elem.is_private,
			is_static  = false if elem.is_private else elem.is_static,
		}
		slot_idx := 1 if (.Setter in elem.flags) else 0
		_, val_ptr, just_inserted, _ := map_entry(&b.seen_class_elems, key)
		if val_ptr == nil {
			continue
		}
		if just_inserted {
			val_ptr^ = {max(u32), max(u32)}
			val_ptr[slot_idx] = u32(idx)
			continue
		}
		prev_idx := val_ptr[slot_idx] if val_ptr[slot_idx] != max(u32) else val_ptr[1 - slot_idx]
		val_ptr[slot_idx] = u32(idx)
		if prev_idx != max(u32) {
			_emit_dup_class_elem_error(b, elem, elems[prev_idx], is_ts)
		}
	}
}

_check_duplicate_class_elements :: proc(b: ^Semantic_Builder) {
	if !b.build_class_table {
		return
	}
	tbl := &b.sem.class_table
	class_count := int(class_table_count(tbl))
	is_ts := b.sem.is_ts

	_Small_Class_Entry :: struct {
		key:   _Class_Elem_Key,
		slots: [2]u32,
	}

	for cid_idx in 0 ..< class_count {
		elems := class_table_elements(tbl, syntax.Class_Id(cid_idx))
		if len(elems) < 2 {
			continue
		}

		if len(elems) > 12 {
			if !is_ts {
				has_priv := false
				for elem in elems {
					if elem.is_private {
						has_priv = true
						break
					}
				}
				if !has_priv {
					continue
				}
			}
			_check_duplicate_class_elements_large(b, elems, is_ts)
			continue
		}

		// Zero-allocation linear fast path for typical classes (<= 12 elements).
		small: [12]_Small_Class_Entry = ---
		small_len := 0
		for elem, idx in elems {
			if !elem.is_private && !is_ts {
				continue
			}
			key := _Class_Elem_Key{
				name       = elem.name,
				is_private = elem.is_private,
				is_static  = false if elem.is_private else elem.is_static,
			}
			slot_idx := 1 if (.Setter in elem.flags) else 0
			found_idx := -1
			for j in 0 ..< small_len {
				#no_bounds_check if small[j].key == key {
					found_idx = j
					break
				}
			}
			if found_idx < 0 {
				s := [2]u32{max(u32), max(u32)}
				s[slot_idx] = u32(idx)
				#no_bounds_check small[small_len] = _Small_Class_Entry{key = key, slots = s}
				small_len += 1
				continue
			}
			#no_bounds_check entry := &small[found_idx]
			prev_idx := entry.slots[slot_idx] if entry.slots[slot_idx] != max(u32) else entry.slots[1 - slot_idx]
			entry.slots[slot_idx] = u32(idx)
			if prev_idx != max(u32) {
				_emit_dup_class_elem_error(b, elem, elems[prev_idx], is_ts)
			}
		}
	}
}

// =============================================================================
// 2. Unresolved Exports (JS modules)
// =============================================================================

_check_unresolved_exports :: proc(b: ^Semantic_Builder, prog: ^ast.Program) {
	if b.sem.is_ts || !b.sem.is_module || prog == nil {
		return
	}
	for stmt in prog.body {
		exp, is_exp := stmt.(^ast.Export_Named_Declaration)
		if !is_exp || exp == nil {
			continue
		}
		for spec in exp.specifiers {
			if spec == nil {
				continue
			}
			ident, is_ref := spec.local.(^ast.Ident_Ref)
			if !is_ref || ident == nil {
				continue
			}
			if syntax.symbol_id_is_none(scoping_reference_symbol(&b.sem.scoping, ident.reference_id)) {
				_emit_error(
					b,
					diag.DIAG_S_UNDEFINED_EXPORT,
					ident.span,
					"undefined_export",
					found = ident.name,
				)
			}
		}
	}
}

// =============================================================================
// 3. Import Value Redeclarations (JS modules)
// =============================================================================

_check_import_value_redeclarations :: proc(b: ^Semantic_Builder) {
	if !b.sem.is_module || b.sem.is_ts {
		return
	}
	sc := &b.sem.scoping
	sym_count := len(sc.symbols)
	for i in 0 ..< sym_count {
		sym_id := syntax.Symbol_Id(i)
		if sc.symbols.scope_id[i] != syntax.SCOPE_ID_ROOT {
			continue
		}
		flags := sc.symbols.flags[i]
		if !(.Import in flags) {
			continue
		}
		if (flags & (syntax.SYMBOL_FLAGS_VARIABLE | {.Class, .Function})) == {} {
			continue
		}
		first, _, last, count := _redecl_chain_first_last(sc, sym_id)
		if count < 2 {
			continue
		}
		_emit_error(
			b,
			diag.DIAG_S_REDECLARATION,
			last.span,
			"redeclaration",
			found = scoping_symbol_name(sc, sym_id),
			prev_span = first.span,
		)
	}
}

// =============================================================================
// 4. Identifier Reserved Words
// =============================================================================

_check_identifier_atom :: proc(b: ^Semantic_Builder, atom: str.Atom, name: string, span: sp.Span) {
	if atom == str.ATOM_AWAIT {
		if _in_ambient(b) {
			return
		}
		if b.sem.is_module {
			_emit_error(
				b,
				diag.DIAG_S_RESERVED_KEYWORD,
				span,
				"reserved_keyword",
				found = name,
				hint = "module_await",
			)
		} else if .Class_Static_Block in _current_scope_flags(b) {
			_emit_error(
				b,
				diag.DIAG_S_RESERVED_KEYWORD,
				span,
				"class_static_block_await",
				found = name,
			)
		}
		return
	}
	if u32(atom) <= u32(b.max_special_atom) && (b.strict_reserved_mask & (u32(1) << u32(atom))) != 0 {
		if !_strict_mode(b) || _in_ambient(b) {
			return
		}
		_emit_error(
			b,
			diag.DIAG_S_RESERVED_KEYWORD,
			span,
			"strict_reserved_keyword",
			found = name,
		)
	}
}

_check_identifier :: proc(b: ^Semantic_Builder, name: string, span: sp.Span) {
	switch name {
	case "await":
		if _in_ambient(b) {
			return
		}
		if b.sem.is_module {
			_emit_error(
				b,
				diag.DIAG_S_RESERVED_KEYWORD,
				span,
				"reserved_keyword",
				found = name,
				hint = "module_await",
			)
		} else if .Class_Static_Block in _current_scope_flags(b) {
			_emit_error(
				b,
				diag.DIAG_S_RESERVED_KEYWORD,
				span,
				"class_static_block_await",
				found = name,
			)
		}
	case "implements", "interface", "let", "package", "private", "protected", "public", "static", "yield":
		if !_strict_mode(b) || _in_ambient(b) {
			return
		}
		_emit_error(
			b,
			diag.DIAG_S_RESERVED_KEYWORD,
			span,
			"strict_reserved_keyword",
			found = name,
		)
	}
}

// =============================================================================
// 5. Binding Identifier (`eval`/`arguments` in strict, `let` in sloppy lexical)
// =============================================================================

_check_binding_identifier :: proc(b: ^Semantic_Builder, ident: ^ast.Binding_Ident) {
	if ident == nil || b.sem.is_dts {
		return
	}
	switch ident.name {
	case "eval", "arguments":
		if !_strict_mode(b) {
			return
		}
		parent, has_parent := ancestry_parent(&b.ancestry)
		is_direct_rest := false
		if has_parent {
			if _, is_bre := parent.node.(^ast.Binding_Rest_Element); is_bre {
				if gp, has_gp := ancestry_from_top(&b.ancestry, 2); has_gp {
					_, is_direct_rest = gp.node.(^ast.Formal_Parameter_Rest)
				}
			}
		}

		is_destructured_parent := false
		if has_parent {
			#partial switch _ in parent.node {
			case ^ast.Variable_Declarator,
			     ^ast.Binding_Property,
			     ^ast.Array_Pattern,
			     ^ast.Assignment_Pattern,
			     ^ast.Binding_Rest_Element:
				is_destructured_parent = true
			}
		}

		is_ok := _in_ambient(b) && (is_direct_rest || !is_destructured_parent)
		if !is_ok {
			_emit_error(
				b,
				diag.DIAG_S_STRICT_MODE_ASSIGN,
				ident.span,
				"strict_mode_binding",
				found = ident.name,
			)
		}

	case "let":
		if _strict_mode(b) {
			return
		}
		n := ancestry_len(&b.ancestry)
		for i := n - 2; i >= 0; i -= 1 {
			f, _ := ancestry_index(&b.ancestry, i)
			#partial switch node in f.node {
			case ^ast.Variable_Declaration:
				if node != nil && node.kind != .Var {
					_emit_error(
						b,
						diag.DIAG_S_INVALID_LET_DECL,
						ident.span,
						"invalid_let_declaration",
						found = "let",
					)
				}
				return
			case ^ast.Function_Node, ^ast.Arrow_Function_Expr:
				return
			}
		}
	}
}

// =============================================================================
// 6. Identifier Reference (strict write to `eval`/`arguments`, `arguments` in class field/static block)
// =============================================================================

_check_ident_ref_fast :: #force_inline proc(b: ^Semantic_Builder, ident: ^ast.Ident_Ref, atom: str.Atom) {
	if u32(atom) > u32(b.max_special_atom) {
		return
	}
	if (b.checked_ident_mask & (u32(1) << u32(atom))) == 0 {
		return
	}
	_check_ident_ref_special(b, ident, atom)
}

@(cold)
_check_ident_ref_special :: #force_no_inline proc(b: ^Semantic_Builder, ident: ^ast.Ident_Ref, atom: str.Atom) {
	ancestry_push(&b.ancestry, Ancestor_Frame{node = ident, node_id = ident.id, scope_id = b.current_scope_id})
	defer ancestry_pop(&b.ancestry)
	_check_identifier_atom(b, atom, ident.name, ident.span)
	if atom == str.ATOM_EVAL || atom == str.ATOM_ARGUMENTS {
		_check_identifier_reference(b, ident)
	}
}

_check_binding_ident_fast :: #force_inline proc(b: ^Semantic_Builder, ident: ^ast.Binding_Ident) {
	if !syntax.symbol_id_is_none(ident.symbol_id) && int(ident.symbol_id) < len(b.sem.scoping.symbols) {
		atom := b.sem.scoping.symbols.name[ident.symbol_id]
		if u32(atom) > u32(b.max_special_atom) {
			return
		}
		if (b.checked_ident_mask & (u32(1) << u32(atom))) == 0 {
			return
		}
		_check_binding_ident_special(b, ident, atom)
		return
	}
	_check_binding_ident_fallback(b, ident)
}

@(cold)
_check_binding_ident_fallback :: #force_no_inline proc(b: ^Semantic_Builder, ident: ^ast.Binding_Ident) {
	ancestry_push(&b.ancestry, Ancestor_Frame{node = ident, node_id = ident.id, scope_id = b.current_scope_id})
	defer ancestry_pop(&b.ancestry)
	_check_identifier(b, ident.name, ident.span)
	_check_binding_identifier(b, ident)
}

@(cold)
_check_binding_ident_special :: #force_no_inline proc(b: ^Semantic_Builder, ident: ^ast.Binding_Ident, atom: str.Atom) {
	ancestry_push(&b.ancestry, Ancestor_Frame{node = ident, node_id = ident.id, scope_id = b.current_scope_id})
	defer ancestry_pop(&b.ancestry)
	_check_identifier_atom(b, atom, ident.name, ident.span)
	if atom == str.ATOM_EVAL || atom == str.ATOM_ARGUMENTS || atom == str.ATOM_LET {
		_check_binding_identifier(b, ident)
	}
}

_check_identifier_reference :: proc(b: ^Semantic_Builder, ident: ^ast.Ident_Ref) {
	if ident == nil || b.sem.is_dts {
		return
	}

	if (ident.name == "eval" || ident.name == "arguments") && _strict_mode(b) {
		if .Write in scoping_reference_flags(&b.sem.scoping, ident.reference_id) {
			_emit_error(
				b,
				diag.DIAG_S_STRICT_MODE_ASSIGN,
				ident.span,
				"strict_mode_assign",
				found = ident.name,
			)
			return
		}
	}

	if ident.name == "arguments" &&
	   b.build_class_table &&
	   !syntax.class_id_is_none(class_table_current_class(&b.sem.class_table)) {
		ref_flags := scoping_reference_flags(&b.sem.scoping, ident.reference_id)
		if syntax.reference_flags_is_type(ref_flags) && !syntax.reference_flags_is_value(ref_flags) {
			return
		}
		prev_ptr := rawptr(ident)
		n := ancestry_len(&b.ancestry)
		for i := n - 2; i >= 0; i -= 1 {
			f, _ := ancestry_index(&b.ancestry, i)
			#partial switch node in f.node {
			case ^ast.Function_Node, ^ast.Ts_Type_Query:
				return
			case ^ast.Property_Definition:
				if node != nil && node.value != nil && ast.expr_rawptr(node.value) == prev_ptr {
					_emit_error(
						b,
						diag.DIAG_S_UNEXPECTED_ARGUMENTS,
						ident.span,
						"unexpected_arguments",
						found = "arguments",
						hint = "class_field_initializer",
					)
					return
				}
			case ^ast.Accessor_Property:
				if node != nil && node.value != nil && ast.expr_rawptr(node.value) == prev_ptr {
					_emit_error(
						b,
						diag.DIAG_S_UNEXPECTED_ARGUMENTS,
						ident.span,
						"unexpected_arguments",
						found = "arguments",
						hint = "class_field_initializer",
					)
					return
				}
			case ^ast.Static_Block:
				_emit_error(
					b,
					diag.DIAG_S_UNEXPECTED_ARGUMENTS,
					ident.span,
					"unexpected_arguments",
					found = "arguments",
					hint = "static_block",
				)
				return
			}
			prev_ptr = ast.node_rawptr(f.node)
		}
	}
}

// =============================================================================
// 7 & 8. Private Identifier Outside Class / Undeclared Private Identifier
// =============================================================================

_check_private_identifier_outside_class :: proc(b: ^Semantic_Builder, ident: ^ast.Private_Ident) {
	if ident == nil || !b.build_class_table {
		return
	}
	if syntax.class_id_is_none(class_table_current_class(&b.sem.class_table)) {
		_emit_error(
			b,
			diag.DIAG_S_PRIVATE_NOT_IN_CLASS,
			ident.span,
			"private_not_in_class",
			found = ident.name,
		)
	}
}

_check_private_identifier :: proc(b: ^Semantic_Builder) {
	if !b.build_class_table {
		return
	}
	cur_class := class_table_current_class(&b.sem.class_table)
	if syntax.class_id_is_none(cur_class) {
		return
	}
	refs := class_table_private_refs(&b.sem.class_table, cur_class)
	for ref in refs {
		if !syntax.class_element_id_is_none(ref.resolved_elem) {
			continue
		}
		_, _, ok := class_table_resolve_private_ident(&b.sem.class_table, cur_class, ref.name)
		if !ok {
			_emit_error(
				b,
				diag.DIAG_S_UNDECLARED_PRIVATE_ID,
				ref.span,
				"undeclared_private_identifier",
				found = scoping_atom_str(&b.sem.scoping, ref.name),
			)
		}
	}
}

// =============================================================================
// 9 & 10. Strict Numeric & String Literals
// =============================================================================

_check_number_literal :: proc(b: ^Semantic_Builder, lit: ^ast.Numeric_Literal) {
	if lit == nil || !_strict_mode(b) {
		return
	}
	if lit.base == .Legacy_Octal {
		_emit_error(b, diag.DIAG_S_STRICT_LITERAL, lit.span, "legacy_octal_literal", found = lit.raw)
		return
	}
	if .Has_Leading_Zero in lit.flags {
		_emit_error(b, diag.DIAG_S_STRICT_LITERAL, lit.span, "leading_zero_decimal", found = lit.raw)
		return
	}
	if len(lit.raw) >= 2 && lit.raw[0] == '0' && lit.raw[1] >= '0' && lit.raw[1] <= '9' {
		all_octal := true
		for i in 1 ..< len(lit.raw) {
			if lit.raw[i] < '0' || lit.raw[i] > '7' {
				all_octal = false
				break
			}
		}
		tag := "legacy_octal_literal" if all_octal else "leading_zero_decimal"
		_emit_error(b, diag.DIAG_S_STRICT_LITERAL, lit.span, tag, found = lit.raw)
	}
}

_check_string_literal :: proc(b: ^Semantic_Builder, lit: ^ast.String_Literal) {
	if lit == nil || !_strict_mode(b) {
		return
	}
	if .Has_Legacy_Octal in lit.flags {
		_emit_error(b, diag.DIAG_S_STRICT_LITERAL, lit.span, "strict_octal_escape", found = lit.raw)
		return
	}
	// Fallback scan for synthetic ASTs carrying raw text without pre-set lexer flags.
	raw := lit.raw
	if len(raw) >= 4 && len(raw) != len(string(lit.value)) + 2 {
		i := 1
		end := len(raw) - 1
		for i < end {
			if raw[i] == '\\' && i + 1 < end {
				nxt := raw[i + 1]
				if nxt == '0' && i + 2 < end && raw[i + 2] >= '0' && raw[i + 2] <= '9' {
					_emit_error(b, diag.DIAG_S_STRICT_LITERAL, lit.span, "strict_octal_escape", found = raw)
					return
				}
				if nxt >= '1' && nxt <= '9' {
					_emit_error(b, diag.DIAG_S_STRICT_LITERAL, lit.span, "strict_octal_escape", found = raw)
					return
				}
				i += 2
				continue
			}
			i += 1
		}
	}
}

// =============================================================================
// JSX Opening Element Checks (Duplicate Attribute Names)
// =============================================================================

@(private = "file")
_Jsx_Attr_Key :: struct {
	namespace: string,
	name:      string,
}

@(private = "file", require_results)
_jsx_attr_key :: proc "contextless" (item: ast.Jsx_Attribute_Item) -> (_Jsx_Attr_Key, bool) {
	if item.kind == .Spread {
		return {}, false
	}
	if item.is_namespaced {
		n := item.name.namespaced
		if n == nil {
			return {}, false
		}
		return _Jsx_Attr_Key{namespace = n.namespace.name, name = n.name.name}, true
	}
	return _Jsx_Attr_Key{name = item.name.ident}, true
}

_check_jsx_opening_element :: proc(b: ^Semantic_Builder, open: ^ast.Jsx_Opening_Element) {
	attrs := open.attributes
	if len(attrs) < 2 {
		return
	}
	if len(attrs) > 16 {
		_check_jsx_opening_element_large(b, attrs)
		return
	}
	for i in 0 ..< len(attrs) {
		ai := attrs[i]
		ki, valid_i := _jsx_attr_key(ai)
		if !valid_i {
			continue
		}
		for j in 0 ..< i {
			kj, valid_j := _jsx_attr_key(attrs[j])
			if valid_j && ki == kj {
				_emit_error(
					b,
					diag.DIAG_S_JSX_DUPLICATE_ATTR,
					ast.jsx_attribute_name_span(ai),
					"jsx_duplicate_attribute",
					found = ki.name,
				)
				break
			}
		}
	}
}

@(private = "file", cold)
_check_jsx_opening_element_large :: #force_no_inline proc(
	b: ^Semantic_Builder,
	attrs: []ast.Jsx_Attribute_Item,
) {
	seen := make(map[_Jsx_Attr_Key]struct{}, len(attrs), b.allocator)
	defer delete(seen)
	for item in attrs {
		key, valid := _jsx_attr_key(item)
		if !valid {
			continue
		}
		if key in seen {
			_emit_error(
				b,
				diag.DIAG_S_JSX_DUPLICATE_ATTR,
				ast.jsx_attribute_name_span(item),
				"jsx_duplicate_attribute",
				found = key.name,
			)
		} else {
			seen[key] = {}
		}
	}
}

// =============================================================================
// 11. `"use strict"` Directive with Non-Simple Parameter List
// =============================================================================

_check_directive :: proc(b: ^Semantic_Builder, dir: ^ast.Directive) {
	if dir == nil || dir.directive != "use strict" {
		return
	}
	if !(.Function in _current_scope_flags(b)) {
		return
	}
	scope_node_id := scoping_scope_node_id(&b.sem.scoping, b.current_scope_id)
	idx, ok := ancestry_find_index_by_node_id(&b.ancestry, scope_node_id)
	if !ok {
		return
	}
	frame, _ := ancestry_index(&b.ancestry, idx)
	params: ^ast.Formal_Parameters
	#partial switch fn in frame.node {
	case ^ast.Function_Node:
		if fn != nil {
			params = fn.params
		}
	case ^ast.Arrow_Function_Expr:
		if fn != nil {
			params = fn.params
		}
	}
	if params != nil && !ecmascript.is_simple_parameter_list(params) {
		_emit_error(b, diag.DIAG_S_ILLEGAL_USE_STRICT, dir.span, "illegal_use_strict", found = "use strict")
	}
}

// =============================================================================
// 12. `with` Statement in Strict Mode or TS
// =============================================================================

_check_with_statement :: proc(b: ^Semantic_Builder, stmt: ^ast.With_Stmt) {
	if stmt == nil {
		return
	}
	if _strict_mode(b) || b.sem.is_ts {
		kw_span := sp.from_bounds(stmt.span.start, min(stmt.span.start + 4, stmt.span.end))
		_emit_error(b, diag.DIAG_S_WITH_IN_STRICT, kw_span, "with_in_strict", found = "with")
	}
}

// =============================================================================
// 13, 14 & 15. `break`, `continue`, and `labeled` Statements
// =============================================================================

_check_break_statement :: proc(b: ^Semantic_Builder, stmt: ^ast.Break_Stmt) {
	if stmt == nil {
		return
	}
	n := ancestry_len(&b.ancestry)
	for i := n - 2; i >= 0; i -= 1 {
		f, _ := ancestry_index(&b.ancestry, i)
		#partial switch node in f.node {
		case ^ast.Program:
			if stmt.label == nil {
				_emit_error(b, diag.DIAG_S_INVALID_BREAK_CONTINUE, stmt.span, "invalid_break", found = "break")
			} else {
				_emit_error(
					b,
					diag.DIAG_S_INVALID_LABEL,
					stmt.label.span,
					"undefined_label",
					found = stmt.label.name,
				)
			}
			return
		case ^ast.Function_Node, ^ast.Arrow_Function_Expr, ^ast.Static_Block:
			if stmt.label == nil {
				_emit_error(b, diag.DIAG_S_INVALID_BREAK_CONTINUE, stmt.span, "invalid_break", found = "break")
			} else {
				_emit_error(
					b,
					diag.DIAG_S_INVALID_LABEL,
					stmt.label.span,
					"label_crosses_boundary",
					found = stmt.label.name,
				)
			}
			return
		case ^ast.Labeled_Stmt:
			if stmt.label != nil && node != nil && node.label != nil && node.label.name == stmt.label.name {
				return
			}
		case ^ast.For_Stmt, ^ast.For_In_Stmt, ^ast.For_Of_Stmt, ^ast.While_Stmt, ^ast.Do_While_Stmt, ^ast.Switch_Stmt:
			if stmt.label == nil {
				return
			}
		}
	}
}

_check_continue_statement :: proc(b: ^Semantic_Builder, stmt: ^ast.Continue_Stmt) {
	if stmt == nil {
		return
	}
	n := ancestry_len(&b.ancestry)
	for i := n - 2; i >= 0; i -= 1 {
		f, _ := ancestry_index(&b.ancestry, i)
		#partial switch node in f.node {
		case ^ast.Program:
			if stmt.label == nil {
				_emit_error(b, diag.DIAG_S_INVALID_BREAK_CONTINUE, stmt.span, "invalid_continue", found = "continue")
			} else {
				_emit_error(
					b,
					diag.DIAG_S_INVALID_LABEL,
					stmt.label.span,
					"undefined_label",
					found = stmt.label.name,
				)
			}
			return
		case ^ast.Function_Node, ^ast.Arrow_Function_Expr, ^ast.Static_Block:
			if stmt.label == nil {
				_emit_error(b, diag.DIAG_S_INVALID_BREAK_CONTINUE, stmt.span, "invalid_continue", found = "continue")
			} else {
				_emit_error(
					b,
					diag.DIAG_S_INVALID_LABEL,
					stmt.label.span,
					"label_crosses_boundary",
					found = stmt.label.name,
				)
			}
			return
		case ^ast.Labeled_Stmt:
			if stmt.label != nil && node != nil && node.label != nil && node.label.name == stmt.label.name {
				target := node.body
				for {
					nested, is_lbl := target.(^ast.Labeled_Stmt)
					if !is_lbl || nested == nil {
						break
					}
					target = nested.body
				}
				if _stmt_is_iteration(target) {
					return
				}
				_emit_error(
					b,
					diag.DIAG_S_INVALID_LABEL,
					stmt.label.span,
					"continue_non_iteration_label",
					found = stmt.label.name,
					prev_span = node.label.span,
				)
				return
			}
		case ^ast.For_Stmt, ^ast.For_In_Stmt, ^ast.For_Of_Stmt, ^ast.While_Stmt, ^ast.Do_While_Stmt:
			if stmt.label == nil {
				return
			}
		}
	}
}

_check_labeled_statement :: proc(b: ^Semantic_Builder, stmt: ^ast.Labeled_Stmt) {
	if stmt == nil || stmt.label == nil {
		return
	}
	n := ancestry_len(&b.ancestry)
	for i := n - 2; i >= 0; i -= 1 {
		f, _ := ancestry_index(&b.ancestry, i)
		#partial switch node in f.node {
		case ^ast.Function_Node, ^ast.Arrow_Function_Expr, ^ast.Static_Block:
			return
		case ^ast.Labeled_Stmt:
			if node != nil && node.label != nil && node.label.name == stmt.label.name {
				_emit_error(
					b,
					diag.DIAG_S_INVALID_LABEL,
					stmt.label.span,
					"duplicate_label",
					found = stmt.label.name,
					prev_span = node.label.span,
				)
				return
			}
		}
	}
}

// =============================================================================
// 16 & 17. Function Declaration in Single-Statement / Labeled Position
// =============================================================================

_check_function_declaration :: proc(b: ^Semantic_Builder, stmt: ast.Stmt, is_if_stmt: bool) {
	fn, is_fn := stmt.(^ast.Function_Node)
	if !is_fn || fn == nil || !_is_function_decl(fn) {
		return
	}
	if _strict_mode(b) {
		_emit_error(b, diag.DIAG_S_INVALID_FUNC_DECL, fn.span, "function_decl_strict")
	} else if !is_if_stmt {
		_emit_error(b, diag.DIAG_S_INVALID_FUNC_DECL, fn.span, "function_decl_non_strict")
	}
}

_check_function_declaration_in_labeled_statement :: proc(b: ^Semantic_Builder, body: ast.Stmt) {
	fn, is_fn := body.(^ast.Function_Node)
	if !is_fn || fn == nil || !_is_function_decl(fn) {
		return
	}
	if _strict_mode(b) {
		_emit_error(b, diag.DIAG_S_INVALID_FUNC_DECL, fn.span, "labeled_function_strict")
		return
	}
	n := ancestry_len(&b.ancestry)
	for i := n - 2; i >= 0; i -= 1 {
		f, _ := ancestry_index(&b.ancestry, i)
		#partial switch _ in f.node {
		case ^ast.Labeled_Stmt:
			continue
		case ^ast.For_Of_Stmt,
		     ^ast.For_In_Stmt,
		     ^ast.For_Stmt,
		     ^ast.While_Stmt,
		     ^ast.Do_While_Stmt,
		     ^ast.With_Stmt,
		     ^ast.If_Stmt:
			_emit_error(b, diag.DIAG_S_INVALID_FUNC_DECL, fn.span, "labeled_function_in_single_stmt")
			return
		case:
			return
		}
	}
}

// =============================================================================
// 18 & 19. `for-in` / `for-of` Initializer & `for await` in Static Block
// =============================================================================

_check_for_statement_left :: proc(b: ^Semantic_Builder, left: ast.For_Left, is_for_in: bool) {
	decl, is_decl := left.(^ast.Variable_Declaration)
	if !is_decl || decl == nil || len(decl.declarations) > 1 {
		return
	}
	strict := _strict_mode(b)
	for &declarator in decl.declarations {
		if declarator.init == nil {
			continue
		}
		_, is_ident := declarator.binding.(^ast.Binding_Ident)
		if strict || decl.kind != .Var || !is_for_in || !is_ident {
			_emit_error(
				b,
				diag.DIAG_S_INVALID_FOR_INIT,
				decl.span,
				"unexpected_for_loop_init",
				found = "for-in" if is_for_in else "for-of",
			)
		}
	}
}

_check_for_of_statement :: proc(b: ^Semantic_Builder, stmt: ^ast.For_Of_Stmt) {
	if stmt == nil {
		return
	}
	if stmt.await && _is_in_class_static_block(b) {
		_emit_error(
			b,
			diag.DIAG_S_AWAIT_YIELD_CONTEXT,
			stmt.span,
			"for_await_in_static_block",
			found = "for await",
		)
	}
}

// =============================================================================
// 20, 21 & 22. Class Missing Name / Duplicate Constructor & JS Redeclarations
// =============================================================================

_check_class :: proc(b: ^Semantic_Builder, cls: ^ast.Class_Node) {
	if cls == nil {
		return
	}
	if cls.body != nil {
		_check_private_identifier(b)
	}

	if cls.kind == .Declaration && cls.name == nil {
		parent_is_export_default := false
		if parent, ok := ancestry_parent(&b.ancestry); ok {
			_, parent_is_export_default = parent.node.(^ast.Export_Default_Declaration)
		}
		if !parent_is_export_default {
			kw_span := sp.from_bounds(cls.span.start, min(cls.span.start + 5, cls.span.end))
			_emit_error(b, diag.DIAG_S_INVALID_CLASS, kw_span, "class_decl_missing_name")
		}
	}

	if cls.body == nil {
		return
	}
	prev_ctor := sp.SPAN_NONE
	for elem in cls.body.body {
		m, is_method := elem.(^ast.Method_Definition)
		if !is_method || m == nil || m.kind != .Constructor || m.value == nil || m.value.body == nil {
			continue
		}
		ctor_span := ast.property_key_span(m.key)
		if sp.is_none(ctor_span) {
			ctor_span = m.span
		}
		if !sp.is_none(prev_ctor) {
			_emit_error(
				b,
				diag.DIAG_S_INVALID_CLASS,
				ctor_span,
				"duplicate_constructor",
				found = "constructor",
				prev_span = prev_ctor,
			)
			return
		}
		prev_ctor = ctor_span
	}
}

_check_class_redeclaration :: proc(b: ^Semantic_Builder, cls: ^ast.Class_Node) {
	if cls == nil || cls.name == nil || syntax.symbol_id_is_none(cls.name.symbol_id) {
		return
	}
	_, prev, _, count := _redecl_chain_first_last(&b.sem.scoping, cls.name.symbol_id)
	if count < 2 {
		return
	}
	if .Function in prev.flags {
		_emit_error(
			b,
			diag.DIAG_S_REDECLARATION,
			cls.name.span,
			"redeclaration",
			found = cls.name.name,
			prev_span = prev.span,
		)
	}
}

_check_function_redeclaration :: proc(b: ^Semantic_Builder, fn: ^ast.Function_Node) {
	if fn == nil || !_is_function_decl(fn) || fn.name == nil || syntax.symbol_id_is_none(fn.name.symbol_id) {
		return
	}
	sc := &b.sem.scoping
	head := scoping_symbol_redecl_head(sc, fn.name.symbol_id)
	if syntax.redeclaration_id_is_none(head) {
		return
	}
	if _is_function_decl_part_of_if_stmt(fn, b) {
		return
	}

	_, prev, _, count := _redecl_chain_first_last(sc, fn.name.symbol_id)
	if count < 2 {
		return
	}
	if .Block_Scoped_Variable in prev.flags {
		return
	}

	sflags := _current_scope_flags(b)
	if (prev.flags & {.Function_Scoped_Variable, .Function}) != {} &&
	   ((.Function in sflags) || (.Class_Static_Block in sflags) || (!b.sem.is_module && (.Top in sflags))) {
		return
	}

	if !((.Strict_Mode in sflags) || (.Async in fn.flags) || (.Generator in fn.flags)) {
		if .Function in prev.flags {
			if b.sem.is_ts {
				return
			}
			// O(1) check via redecl_meta for whether any previous declaration (excluding last) was async/generator.
			if meta, has_meta := sc.redecl_meta[fn.name.symbol_id]; has_meta {
				if !syntax.redeclaration_id_is_none(meta.first_async_or_gen) &&
				   meta.first_async_or_gen != meta.tail &&
				   int(meta.first_async_or_gen) < len(sc.redeclarations) {
					entry := sc.redeclarations[meta.first_async_or_gen]
					_emit_error(
						b,
						diag.DIAG_S_REDECLARATION,
						fn.name.span,
						"redeclaration",
						found = fn.name.name,
						prev_span = entry.span,
					)
					return
				}
				return
			}
			// Fallback walk when redecl_meta is absent.
			cur := head
			seen := 0
			for !syntax.redeclaration_id_is_none(cur) && int(cur) < len(sc.redeclarations) && seen < count - 1 {
				entry := sc.redeclarations[cur]
				if .Async_Or_Generator_Function in entry.flags {
					_emit_error(
						b,
						diag.DIAG_S_REDECLARATION,
						fn.name.span,
						"redeclaration",
						found = fn.name.name,
						prev_span = entry.span,
					)
					return
				}
				cur = entry.next
				seen += 1
			}
			return
		}
	}

	_emit_error(
		b,
		diag.DIAG_S_REDECLARATION,
		fn.name.span,
		"redeclaration",
		found = fn.name.name,
		prev_span = prev.span,
	)
}

// =============================================================================
// 23. `super()` and `super.x` Context Validation
// =============================================================================

_get_class_scope_for_id :: proc "contextless" (
	b: ^Semantic_Builder,
	cid: syntax.Class_Id,
) -> (
	syntax.Scope_Id,
	^ast.Class_Node,
) {
	if !b.build_class_table || syntax.class_id_is_none(cid) {
		return syntax.SCOPE_ID_NONE, nil
	}
	entry, ok := class_table_entry(&b.sem.class_table, cid)
	if !ok {
		return syntax.SCOPE_ID_NONE, nil
	}
	idx, found := ancestry_find_index_by_node_id(&b.ancestry, entry.decl_node_id)
	if !found {
		return syntax.SCOPE_ID_NONE, nil
	}
	frame, _ := ancestry_index(&b.ancestry, idx)
	if cls, is_cls := frame.node.(^ast.Class_Node); is_cls && cls != nil {
		return cls.scope_id, cls
	}
	return syntax.SCOPE_ID_NONE, nil
}

_check_super :: proc(b: ^Semantic_Builder, sup: ^ast.Super_Expr) {
	if sup == nil {
		return
	}
	super_call_span := sp.SPAN_NONE
	if parent, ok := ancestry_parent(&b.ancestry); ok {
		#partial switch p in parent.node {
		case ^ast.Call_Expr:
			if p != nil && ast.expr_rawptr(p.callee) == rawptr(sup) {
				super_call_span = p.span
			}
		case ^ast.New_Expr:
			if p != nil && ast.expr_rawptr(p.callee) == rawptr(sup) {
				super_call_span = p.span
			}
		}
	}
	is_super_call := !sp.is_none(super_call_span)

	cur_cid := class_table_current_class(&b.sem.class_table) if b.build_class_table else syntax.CLASS_ID_NONE
	class_scope_id, cur_cls := _get_class_scope_for_id(b, cur_cid)
	prev_scope_id := syntax.SCOPE_ID_NONE

	cur_scope := b.current_scope_id
	steps := 0
	max_steps := int(scoping_scope_count(&b.sem.scoping))

	scopes_loop: for !syntax.scope_id_is_none(cur_scope) && steps < max_steps {
		steps += 1
		if !syntax.scope_id_is_none(class_scope_id) && cur_scope == class_scope_id {
			// Walk up ancestors from prev_scope_id's node (or `sup` itself).
			start_idx := ancestry_len(&b.ancestry) - 1
			if !syntax.scope_id_is_none(prev_scope_id) {
				if found_idx, ok := ancestry_find_index_by_node_id(
					&b.ancestry,
					scoping_scope_node_id(&b.sem.scoping, prev_scope_id),
				); ok {
					start_idx = found_idx
				}
			}
			start_frame, _ := ancestry_index(&b.ancestry, start_idx)
			prev_ptr := ast.node_rawptr(start_frame.node)

			found_class_elem := false
			for i := start_idx - 1; i >= 0; i -= 1 {
				f, _ := ancestry_index(&b.ancestry, i)
				#partial switch node in f.node {
				case ^ast.Property_Definition:
					if node != nil && node.value != nil && ast.expr_rawptr(node.value) == prev_ptr {
						if is_super_call {
							break scopes_loop
						}
						return
					}
					found_class_elem = true
				case ^ast.Accessor_Property:
					if node != nil && node.value != nil && ast.expr_rawptr(node.value) == prev_ptr {
						if is_super_call {
							break scopes_loop
						}
						return
					}
					found_class_elem = true
				case ^ast.Method_Definition:
					found_class_elem = true
				case ^ast.Ts_Index_Signature:
					if node != nil && node.type_annotation != nil && ast.ts_type_rawptr(node.type_annotation) == prev_ptr {
						if is_super_call {
							break scopes_loop
						}
						return
					}
					found_class_elem = true
				case ^ast.Class_Node:
					found_class_elem = true
				case:
					prev_ptr = ast.node_rawptr(f.node)
					continue
				}
				if found_class_elem {
					break
				}
			}

			// Inside computed key, decorator, or class heritage -> check enclosing class/object method.
			prev_scope_id = cur_scope
			if entry, ok := class_table_entry(&b.sem.class_table, cur_cid); ok {
				cur_cid = entry.parent_class
				class_scope_id, cur_cls = _get_class_scope_for_id(b, cur_cid)
			} else {
				cur_cid = syntax.CLASS_ID_NONE
				class_scope_id = syntax.SCOPE_ID_NONE
				cur_cls = nil
			}
			cur_scope = scoping_scope_parent(&b.sem.scoping, cur_scope)
			continue scopes_loop
		}

		sflags := scoping_scope_flags(&b.sem.scoping, cur_scope)
		if .Class_Static_Block in sflags {
			if is_super_call {
				break scopes_loop
			}
			return
		}

		if !(.Function in sflags) || (.Arrow in sflags) {
			prev_scope_id = cur_scope
			cur_scope = scoping_scope_parent(&b.sem.scoping, cur_scope)
			continue scopes_loop
		}

		fn_node_id := scoping_scope_node_id(&b.sem.scoping, cur_scope)
		fn_idx, ok := ancestry_find_index_by_node_id(&b.ancestry, fn_node_id)
		if !ok || fn_idx == 0 {
			break scopes_loop
		}
		fn_frame, _ := ancestry_index(&b.ancestry, fn_idx)
		fn_ptr := ast.node_rawptr(fn_frame.node)
		parent_frame, _ := ancestry_index(&b.ancestry, fn_idx - 1)

		#partial switch p in parent_frame.node {
		case ^ast.Object_Method_Property:
			if p != nil && rawptr(p.value) == fn_ptr {
				if is_super_call {
					break scopes_loop
				}
				return
			}
			break scopes_loop
		case ^ast.Method_Definition:
			if p != nil && rawptr(p.value) == fn_ptr {
				if is_super_call {
					if p.kind != .Constructor {
						break scopes_loop
					}
					if cur_cls != nil && cur_cls.super_class == nil {
						_emit_error(
							b,
							diag.DIAG_S_INVALID_SUPER,
							sup.span,
							"super_without_derived_class",
							found = "super()",
							prev_span = cur_cls.span,
						)
					}
				}
				return
			}
			break scopes_loop
		case:
			break scopes_loop
		}
	}

	if is_super_call {
		_emit_error(b, diag.DIAG_S_INVALID_SUPER, super_call_span, "unexpected_super_call", found = "super()")
	} else {
		_emit_error(b, diag.DIAG_S_INVALID_SUPER, sup.span, "unexpected_super_reference", found = "super")
	}
}

// =============================================================================
// 24. Duplicate `__proto__` Property in Object Literal
// =============================================================================

_check_object_expression :: proc(b: ^Semantic_Builder, obj: ^ast.Object_Expr) {
	if obj == nil || len(obj.properties) < 2 {
		return
	}
	prev_proto := sp.SPAN_NONE
	for prop in obj.properties {
		p, is_prop := prop.(^ast.Object_Property)
		if !is_prop || p == nil {
			continue
		}
		if (.Computed in p.flags) || (.Shorthand in p.flags) || (.Method in p.flags) || p.kind != .Init {
			continue
		}
		pkey := ast.object_property_key(p)
		name, ok := ecmascript.prop_name(pkey, false)
		if !ok || name != "__proto__" {
			continue
		}
		key_span := ast.property_key_span(pkey)
		if !sp.is_none(prev_proto) {
			_emit_error(
				b,
				diag.DIAG_S_REDECLARATION,
				key_span,
				"duplicate_proto_property",
				found = "__proto__",
				prev_span = prev_proto,
			)
		}
		prev_proto = key_span
	}
}

// =============================================================================
// 25. Invalid `delete` (unqualified identifier in strict, private field)
// =============================================================================

_check_unary_expression :: proc(b: ^Semantic_Builder, expr: ^ast.Unary_Expr) {
	if expr == nil || expr.op != .Delete {
		return
	}
	inner := _unwrap_inner_expr(expr.argument)
	#partial switch arg in inner {
	case ^ast.Ident_Ref:
		if arg != nil && _strict_mode(b) {
			_emit_error(b, diag.DIAG_S_INVALID_DELETE, arg.span, "delete_of_unqualified", found = arg.name)
		}
	case ^ast.Private_Field_Expr:
		if arg != nil {
			_emit_error(b, diag.DIAG_S_INVALID_DELETE, arg.span, "delete_private_field")
		}
	case ^ast.Chain_Expr:
		if arg != nil {
			if pf, is_pf := arg.expression.(^ast.Private_Field_Expr); is_pf && pf != nil {
				span := pf.field.span if pf.field != nil else pf.span
				_emit_error(b, diag.DIAG_S_INVALID_DELETE, span, "delete_private_field")
			}
		}
	}
}

// =============================================================================
// 26 & 27. `using` Placement & JS `var` Redeclaring Lexical Function
// =============================================================================

_check_variable_declaration :: proc(b: ^Semantic_Builder, decl: ^ast.Variable_Declaration) {
	if decl == nil {
		return
	}
	if (decl.kind == .Using || decl.kind == .Await_Using) &&
	   b.is_script &&
	   (.Top in _current_scope_flags(b)) {
		_emit_error(b, diag.DIAG_S_INVALID_USING_DECL, decl.span, "using_in_script_top_level")
	}
	if decl.kind == .Await_Using && _is_in_class_static_block(b) {
		_emit_error(b, diag.DIAG_S_INVALID_USING_DECL, decl.span, "await_using_in_static_block")
	}
}

_Var_Redecl_Check_Ctx :: struct {
	b:         ^Semantic_Builder,
	decl_span: sp.Span,
}

_check_var_redecl_cb :: proc(ident: ^ast.Binding_Ident, user_data: rawptr) {
	ctx := (^_Var_Redecl_Check_Ctx)(user_data)
	if ident == nil || syntax.symbol_id_is_none(ident.symbol_id) {
		return
	}
	_, prev, _, count := _redecl_chain_first_last(&ctx.b.sem.scoping, ident.symbol_id)
	if count < 2 {
		return
	}
	if .Function in prev.flags {
		_emit_error(
			ctx.b,
			diag.DIAG_S_REDECLARATION,
			ctx.decl_span,
			"redeclaration",
			found = ident.name,
			prev_span = prev.span,
		)
	}
}

_check_variable_declarator_redeclaration :: proc(b: ^Semantic_Builder, decl: ^ast.Variable_Declarator) {
	if decl == nil {
		return
	}
	parent, ok := ancestry_parent(&b.ancestry)
	if !ok {
		return
	}
	var_decl, is_var := parent.node.(^ast.Variable_Declaration)
	if !is_var || var_decl == nil || var_decl.kind != .Var {
		return
	}
	sflags := _current_scope_flags(b)
	if ((.Top in sflags) || (.Function in sflags)) && !(b.sem.is_module && (.Top in sflags)) {
		return
	}
	ctx := _Var_Redecl_Check_Ctx{b = b, decl_span = decl.span}
	ecmascript.bound_names_of_pattern(decl.binding, _check_var_redecl_cb, &ctx)
}

// =============================================================================
// 28 & 29. `await` & `yield` Context Checks
// =============================================================================

_check_await_expression :: proc(b: ^Semantic_Builder, expr: ^ast.Await_Expr) {
	if expr == nil {
		return
	}
	if _is_in_formal_parameters(b) {
		_emit_error(b, diag.DIAG_S_AWAIT_YIELD_CONTEXT, expr.span, "await_in_parameter", found = "await")
	}
	if _is_in_class_static_block(b) {
		kw_span := sp.from_bounds(expr.span.start, min(expr.span.start + 5, expr.span.end))
		_emit_error(b, diag.DIAG_S_AWAIT_YIELD_CONTEXT, kw_span, "await_in_static_block", found = "await")
	}
}

_check_yield_expression :: proc(b: ^Semantic_Builder, expr: ^ast.Yield_Expr) {
	if expr == nil {
		return
	}
	if _is_in_formal_parameters(b) {
		_emit_error(b, diag.DIAG_S_AWAIT_YIELD_CONTEXT, expr.span, "yield_in_parameter", found = "yield")
	}
}
