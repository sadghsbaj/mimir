#+vet explicit-allocators
package check_types

import "core:mem"
import "core:strings"
import "mimir:str"
import binder "mimir_check:binder"

@(private = "file")
MAX_UNION_PRINT_MEMBERS :: 24

@(private = "file")
MAX_INTERSECTION_PRINT_MEMBERS :: 16

@(private = "file")
MAX_OBJECT_PRINT_PROPS :: 16

@(private = "file")
MAX_TUPLE_PRINT_ELEMS :: 16

@(private = "file")
DEFAULT_MAX_PRINT_BYTES :: 512

@(private = "file")
HARD_MAX_PRINT_BYTES :: 1024

@(private = "file")
MAX_LITERAL_PRINT_BYTES :: 128

@(private = "file")
MAX_ENUM_COLLAPSE_UNION_LEN :: 64

@(private = "file")
_Printer :: struct {
	store:          ^Type_Store,
	interner:       ^str.Interner,
	extra_interner: ^str.Interner,
	base_count:     u32,
	b:              strings.Builder,
	max_depth:      int,
	max_bytes:      int,
	truncated:      bool,
	visited:        [dynamic; 32]Type_Id,
}

@(private = "file", require_results)
_printer_check_budget :: #force_inline proc(p: ^_Printer) -> bool {
	if p.truncated {
		return true
	}
	if p.max_bytes > 0 && len(p.b.buf) >= p.max_bytes {
		p.truncated = true
		strings.write_string(&p.b, "...")
		return true
	}
	return false
}

// Format a Type_Id into a compact, deterministic, cycle-safe TypeScript type string.
// Caller owns the returned string allocated from `alloc`.
@(require_results)
type_to_string :: proc(
	store: ^Type_Store,
	interner: ^str.Interner,
	type_id: Type_Id,
	alloc: mem.Allocator,
	max_depth: int = 8,
	max_bytes: int = DEFAULT_MAX_PRINT_BYTES,
) -> string {
	return type_to_string_layered(store, interner, nil, max(u32), type_id, alloc, max_depth, max_bytes)
}

// Format a Type_Id using a frozen shared base interner (atoms 0..<base_count) plus a
// worker-local extra interner (atoms >= base_count) with zero base interner duplication.
@(require_results)
type_to_string_layered :: proc(
	store: ^Type_Store,
	base_interner: ^str.Interner,
	extra_interner: ^str.Interner,
	base_count: u32,
	type_id: Type_Id,
	alloc: mem.Allocator,
	max_depth: int = 8,
	max_bytes: int = DEFAULT_MAX_PRINT_BYTES,
) -> string {
	b, err := strings.builder_make(0, 64, alloc)
	if err != nil {
		return ""
	}
	p := _Printer{
		store          = store,
		interner       = base_interner,
		extra_interner = extra_interner,
		base_count     = base_count,
		b              = b,
		max_depth      = max(max_depth, 1),
		max_bytes      = clamp(max_bytes, 32, HARD_MAX_PRINT_BYTES),
	}
	_print_type(&p, type_id, 0)
	return strings.to_string(p.b)
}

// Format a property key atom for diagnostics, translating internal `\x00__sym#<id>`
// unique-symbol keys into readable `[BRAND]` / `[Symbol.iterator]` display names.
@(require_results)
format_prop_name_layered :: proc(
	store: ^Type_Store,
	base_interner: ^str.Interner,
	extra_interner: ^str.Interner,
	base_count: u32,
	prop_atom: str.Atom,
	alloc: mem.Allocator,
) -> string {
	p := _Printer{
		store          = store,
		interner       = base_interner,
		extra_interner = extra_interner,
		base_count     = base_count,
	}
	raw, ok := _resolve_atom_str(&p, prop_atom)
	if !ok {
		return ""
	}
	if !_is_unique_sym_key(raw) {
		return raw
	}
	b, err := strings.builder_make(0, 32, alloc)
	if err != nil {
		return "[unique symbol]"
	}
	p.b = b
	_write_display_prop_name(&p, raw)
	return strings.to_string(p.b)
}

@(private = "file")
_UNIQUE_SYM_KEY_PREFIX :: "\x00__sym#"

@(private = "file", require_results)
_is_unique_sym_key :: #force_inline proc "contextless" (s: string) -> bool {
	return len(s) > len(_UNIQUE_SYM_KEY_PREFIX) &&
		s[0] == 0 &&
		s[:len(_UNIQUE_SYM_KEY_PREFIX)] == _UNIQUE_SYM_KEY_PREFIX
}

@(private = "file")
_write_display_prop_name :: proc(p: ^_Printer, raw: string) {
	if !_is_unique_sym_key(raw) {
		strings.write_string(&p.b, raw)
		return
	}
	rest := raw[len(_UNIQUE_SYM_KEY_PREFIX):]
	val: u64 = 0
	valid := len(rest) > 0
	for i in 0 ..< len(rest) {
		ch := rest[i]
		if ch < '0' || ch > '9' {
			valid = false
			break
		}
		val = val * 10 + u64(ch - '0')
		if val > u64(max(u32)) {
			valid = false
			break
		}
	}
	if valid && val > 0 && p.store != nil {
		tid := Type_Id(val)
		if us := store_unique_symbol(p.store, tid); us != nil {
			if uname, ok := _resolve_atom_str(p, us.name); ok {
				strings.write_byte(&p.b, '[')
				strings.write_string(&p.b, uname)
				strings.write_byte(&p.b, ']')
				return
			}
			if sname, ok := _resolve_symbol_str(p, us.symbol); ok {
				strings.write_byte(&p.b, '[')
				strings.write_string(&p.b, sname)
				strings.write_byte(&p.b, ']')
				return
			}
		}
	}
	strings.write_string(&p.b, "[unique symbol]")
}

@(private = "file")
_print_type :: proc(p: ^_Printer, id: Type_Id, depth: int) {
	if _printer_check_budget(p) {
		return
	}
	if p.store == nil || id == TYPE_NONE || int(id) >= paged_pool_len(&p.store.headers) {
		strings.write_string(&p.b, "<none>")
		return
	}

	h := paged_pool_get(&p.store.headers, int(id))

	// Preserve type alias name when registered.
	if h.alias_symbol != binder.SYMBOL_ID_NONE {
		if name, ok := _resolve_symbol_str(p, h.alias_symbol); ok {
			strings.write_string(&p.b, _sanitize_synthetic_display_name(name))
			if h.kind == .Object {
				alias_args := object_alias_type_args(p.store, id)
				if len(alias_args) > 0 && depth < p.max_depth && !_is_visited(p, id) {
					pushed := _push_visited(p, id)
					_print_type_args(p, alias_args, depth + 1)
					if pushed {
						_pop_visited(p)
					}
				}
			}
			return
		}
	}

	switch h.kind {
	case .Intrinsic:
		_print_intrinsic(p, id)
		return

	case .Literal:
		_print_literal(p, paged_pool_get(&p.store.literals, int(h.payload_idx)))
		return

	case .Unique_Symbol:
		strings.write_string(&p.b, "unique symbol")
		return

	case .Type_Parameter:
		_print_type_param(p, id)
		return

	case .Object, .Tuple, .Union, .Intersection, .Index, .Indexed_Access,
	     .Conditional, .Mapped, .Template_Literal, .String_Mapping, .Substitution:
		// Guard against cycles and excessive nesting depth.
		if _is_visited(p, id) || depth >= p.max_depth {
			if name, ok := _resolve_type_display_name(p, id); ok {
				strings.write_string(&p.b, name)
			} else {
				strings.write_string(&p.b, "...")
			}
			return
		}
	}

	pushed := _push_visited(p, id)
	defer if pushed {
		_pop_visited(p)
	}

	#partial switch h.kind {
	case .Object:
		_print_object(p, id, depth)
	case .Tuple:
		_print_tuple(p, paged_pool_get(&p.store.tuples, int(h.payload_idx)), depth)
	case .Union:
		_print_union(p, paged_pool_get(&p.store.unions, int(h.payload_idx)), depth)
	case .Intersection:
		_print_intersection(p, paged_pool_get(&p.store.intersections, int(h.payload_idx)), depth)
	case .Index:
		idx_t := paged_pool_get(&p.store.index_types, int(h.payload_idx))
		strings.write_string(&p.b, "keyof ")
		_print_maybe_paren(p, idx_t.target, depth + 1, _needs_parens_in_prefix_or_access(p.store, idx_t.target))
	case .Indexed_Access:
		ia := paged_pool_get(&p.store.indexed_accesses, int(h.payload_idx))
		_print_maybe_paren(p, ia.object_type, depth + 1, _needs_parens_in_prefix_or_access(p.store, ia.object_type))
		if _printer_check_budget(p) {
			return
		}
		strings.write_byte(&p.b, '[')
		_print_type(p, ia.index_type, depth + 1)
		if !p.truncated {
			strings.write_byte(&p.b, ']')
		}
	case .Conditional:
		cond := paged_pool_get(&p.store.conditionals, int(h.payload_idx))
		_print_type(p, cond.check_type, depth + 1)
		if _printer_check_budget(p) {
			return
		}
		strings.write_string(&p.b, " extends ")
		_print_type(p, cond.extends_type, depth + 1)
		if _printer_check_budget(p) {
			return
		}
		strings.write_string(&p.b, " ? ")
		t_branch := cond.resolved_true if cond.resolved_true != TYPE_NONE else cond.true_type
		if t_branch != TYPE_NONE {
			_print_type(p, t_branch, depth + 1)
		} else {
			strings.write_string(&p.b, "...")
		}
		if _printer_check_budget(p) {
			return
		}
		strings.write_string(&p.b, " : ")
		f_branch := cond.resolved_false if cond.resolved_false != TYPE_NONE else cond.false_type
		if f_branch != TYPE_NONE {
			_print_type(p, f_branch, depth + 1)
		} else {
			strings.write_string(&p.b, "...")
		}
	case .Mapped:
		_print_mapped(p, paged_pool_get(&p.store.mapped_types, int(h.payload_idx)), depth)
	case .Template_Literal:
		_print_template_literal(p, paged_pool_get(&p.store.template_literals, int(h.payload_idx)), depth)
	case .String_Mapping:
		sm := paged_pool_get(&p.store.string_mappings, int(h.payload_idx))
		switch sm.kind {
		case .Uppercase:
			strings.write_string(&p.b, "Uppercase<")
		case .Lowercase:
			strings.write_string(&p.b, "Lowercase<")
		case .Capitalize:
			strings.write_string(&p.b, "Capitalize<")
		case .Uncapitalize:
			strings.write_string(&p.b, "Uncapitalize<")
		}
		_print_type(p, sm.target, depth + 1)
		if !p.truncated {
			strings.write_byte(&p.b, '>')
		}
	case .Substitution:
		sub := paged_pool_get(&p.store.substitutions, int(h.payload_idx))
		if sub.is_no_infer {
			strings.write_string(&p.b, "NoInfer<")
			_print_type(p, sub.base_type, depth + 1)
			if !p.truncated {
				strings.write_byte(&p.b, '>')
			}
		} else {
			_print_type(p, sub.base_type, depth + 1)
		}
	}
}

@(private = "file")
_print_intrinsic :: proc(p: ^_Printer, id: Type_Id) {
	switch id {
	case TYPE_NONE:
		strings.write_string(&p.b, "<none>")
	case TYPE_ERROR:
		strings.write_string(&p.b, "error")
	case TYPE_ANY, TYPE_AUTO:
		strings.write_string(&p.b, "any")
	case TYPE_UNKNOWN:
		strings.write_string(&p.b, "unknown")
	case TYPE_NEVER, TYPE_SILENT_NEVER:
		strings.write_string(&p.b, "never")
	case TYPE_VOID:
		strings.write_string(&p.b, "void")
	case TYPE_UNDEFINED:
		strings.write_string(&p.b, "undefined")
	case TYPE_NULL:
		strings.write_string(&p.b, "null")
	case TYPE_STRING:
		strings.write_string(&p.b, "string")
	case TYPE_NUMBER:
		strings.write_string(&p.b, "number")
	case TYPE_BIGINT:
		strings.write_string(&p.b, "bigint")
	case TYPE_BOOLEAN:
		strings.write_string(&p.b, "boolean")
	case TYPE_ES_SYMBOL:
		strings.write_string(&p.b, "symbol")
	case TYPE_NON_PRIMITIVE_OBJECT:
		strings.write_string(&p.b, "object")
	case TYPE_WILDCARD:
		strings.write_string(&p.b, "*")
	case TYPE_MARKER_SUPER:
		strings.write_string(&p.b, "<marker:super>")
	case TYPE_MARKER_SUB:
		strings.write_string(&p.b, "<marker:sub>")
	case TYPE_MARKER_OTHER:
		strings.write_string(&p.b, "<marker:other>")
	case:
		strings.write_string(&p.b, "unknown")
	}
}

@(private = "file")
_print_literal :: proc(p: ^_Printer, lit: ^Literal_Data) {
	if lit.enum_symbol != binder.SYMBOL_ID_NONE && lit.enum_parent != binder.SYMBOL_ID_NONE {
		if parent_name, pok := _resolve_symbol_str(p, lit.enum_parent); pok {
			strings.write_string(&p.b, parent_name)
			if member_name, mok := _resolve_symbol_str(p, lit.enum_symbol); mok {
				strings.write_byte(&p.b, '.')
				strings.write_string(&p.b, member_name)
			}
			return
		}
	}
	switch lit.kind {
	case .String:
		strings.write_byte(&p.b, '"')
		limit := min(len(lit.raw_text), MAX_LITERAL_PRINT_BYTES)
		for i in 0 ..< limit {
			if _printer_check_budget(p) {
				return
			}
			ch := lit.raw_text[i]
			switch ch {
			case '"':
				strings.write_string(&p.b, "\\\"")
			case '\\':
				strings.write_string(&p.b, "\\\\")
			case '\n':
				strings.write_string(&p.b, "\\n")
			case '\r':
				strings.write_string(&p.b, "\\r")
			case '\t':
				strings.write_string(&p.b, "\\t")
			case:
				strings.write_byte(&p.b, ch)
			}
		}
		if len(lit.raw_text) > MAX_LITERAL_PRINT_BYTES {
			strings.write_string(&p.b, "...")
		}
		strings.write_byte(&p.b, '"')
	case .Number:
		strings.write_string(&p.b, lit.raw_text)
	case .BigInt:
		strings.write_string(&p.b, lit.raw_text)
		if len(lit.raw_text) == 0 || lit.raw_text[len(lit.raw_text) - 1] != 'n' {
			strings.write_byte(&p.b, 'n')
		}
	case .Boolean:
		strings.write_string(&p.b, "true" if lit.bool_val else "false")
	}
}

@(private = "file")
_print_type_param :: proc(p: ^_Printer, id: Type_Id) {
	h := paged_pool_get(&p.store.headers, int(id))
	tp := paged_pool_get(&p.store.type_params, int(h.payload_idx))
	if tp.is_this_type {
		strings.write_string(&p.b, "this")
		return
	}
	if name, ok := _resolve_symbol_str(p, h.symbol); ok {
		strings.write_string(&p.b, name)
		return
	}
	if name, ok := _resolve_atom_str(p, tp.name); ok {
		strings.write_string(&p.b, name)
		return
	}
	strings.write_byte(&p.b, 'T')
}

@(private = "file")
_print_object :: proc(p: ^_Printer, id: Type_Id, depth: int) {
	h := paged_pool_get(&p.store.headers, int(id))
	obj := paged_pool_get(&p.store.objects, int(h.payload_idx))

	// Named reference / class / interface.
	targs := object_type_args(p.store, obj)
	if (h.object_flags & Object_Flags{.Reference, .Class, .Interface}) != {} {
		if name, ok := _resolve_object_name(p, id); ok {
			// Compact array syntax: `T[]` / `readonly T[]` with clean parenthesization.
			if (.Reference in h.object_flags) && len(targs) == 1 {
				if name == "Array" {
					elem := targs[0]
					_print_maybe_paren(p, elem, depth + 1, _needs_parens_in_array(p.store, elem))
					strings.write_string(&p.b, "[]")
					return
				}
				if name == "ReadonlyArray" {
					elem := targs[0]
					strings.write_string(&p.b, "readonly ")
					_print_maybe_paren(p, elem, depth + 1, _needs_parens_in_array(p.store, elem))
					strings.write_string(&p.b, "[]")
					return
				}
			}
			strings.write_string(&p.b, _sanitize_synthetic_display_name(name))
			if len(targs) > 0 {
				_print_type_args(p, targs, depth + 1)
			}
			return
		}
	}

	props := object_props(p.store, obj)
	call_sigs := object_call_sigs(p.store, obj)
	construct_sigs := object_construct_sigs(p.store, obj)
	index_infos := object_index_infos(p.store, obj)

	// Single-signature function or constructor shorthand.
	if len(props) == 0 && len(index_infos) == 0 {
		if len(call_sigs) == 1 && len(construct_sigs) == 0 {
			if sig := store_signature(p.store, call_sigs[0]); sig != nil {
				_print_signature(p, sig, depth + 1, false, true)
				return
			}
		}
		if len(construct_sigs) == 1 && len(call_sigs) == 0 {
			if sig := store_signature(p.store, construct_sigs[0]); sig != nil {
				_print_signature(p, sig, depth + 1, true, true)
				return
			}
		}
		if len(call_sigs) == 0 && len(construct_sigs) == 0 {
			strings.write_string(&p.b, "{}")
			return
		}
	}

	// Anonymous object / overloaded callable literal.
	strings.write_string(&p.b, "{ ")
	need_sep := false

	for idx_info in index_infos {
		if _printer_check_budget(p) {
			return
		}
		if need_sep {
			strings.write_string(&p.b, "; ")
		}
		need_sep = true
		if idx_info.is_readonly {
			strings.write_string(&p.b, "readonly ")
		}
		strings.write_string(&p.b, "[key: ")
		_print_type(p, idx_info.key_type, depth + 1)
		if _printer_check_budget(p) {
			return
		}
		strings.write_string(&p.b, "]: ")
		_print_type(p, idx_info.value_type, depth + 1)
	}

	for sig_id in call_sigs {
		if _printer_check_budget(p) {
			return
		}
		if sig := store_signature(p.store, sig_id); sig != nil {
			if need_sep {
				strings.write_string(&p.b, "; ")
			}
			need_sep = true
			_print_signature(p, sig, depth + 1, false, false)
		}
	}

	for sig_id in construct_sigs {
		if _printer_check_budget(p) {
			return
		}
		if sig := store_signature(p.store, sig_id); sig != nil {
			if need_sep {
				strings.write_string(&p.b, "; ")
			}
			need_sep = true
			_print_signature(p, sig, depth + 1, true, false)
		}
	}

	limit := min(len(props), MAX_OBJECT_PRINT_PROPS)
	for i in 0 ..< limit {
		if _printer_check_budget(p) {
			return
		}
		prop := props[i]
		if need_sep {
			strings.write_string(&p.b, "; ")
		}
		need_sep = true
		if .Readonly in prop.flags {
			strings.write_string(&p.b, "readonly ")
		}
		if name, ok := _resolve_atom_str(p, prop.name); ok {
			_write_display_prop_name(p, name)
		} else {
			strings.write_string(&p.b, "<prop>")
		}
		if .Optional in prop.flags {
			strings.write_byte(&p.b, '?')
		}
		strings.write_string(&p.b, ": ")
		_print_type(p, prop.type_id, depth + 1)
	}
	if p.truncated {
		return
	}
	if len(props) > MAX_OBJECT_PRINT_PROPS {
		if need_sep {
			strings.write_string(&p.b, "; ")
		}
		strings.write_string(&p.b, "... (+")
		strings.write_int(&p.b, len(props) - MAX_OBJECT_PRINT_PROPS)
		strings.write_string(&p.b, " more)")
	}

	strings.write_string(&p.b, " }")
}

@(private = "file")
_print_signature :: proc(
	p: ^_Printer,
	sig: ^Signature,
	depth: int,
	is_construct: bool,
	arrow: bool,
) {
	if is_construct {
		strings.write_string(&p.b, "new ")
	}
	if len(sig.type_params) > 0 {
		_print_type_args(p, sig.type_params, depth)
	}
	strings.write_byte(&p.b, '(')
	need_comma := false
	if sig.this_param != TYPE_NONE {
		strings.write_string(&p.b, "this: ")
		_print_type(p, sig.this_param, depth)
		need_comma = true
	}
	for param, i in sig.params {
		if _printer_check_budget(p) {
			return
		}
		if need_comma {
			strings.write_string(&p.b, ", ")
		}
		need_comma = true
		if param.is_rest {
			strings.write_string(&p.b, "...")
		}
		if name, ok := _resolve_atom_str(p, param.name); ok {
			strings.write_string(&p.b, name)
		} else {
			strings.write_byte(&p.b, 'p')
			strings.write_int(&p.b, i)
		}
		if param.is_optional && !param.is_rest {
			strings.write_byte(&p.b, '?')
		}
		strings.write_string(&p.b, ": ")
		_print_type(p, param.type_id, depth)
	}
	if _printer_check_budget(p) {
		return
	}
	strings.write_byte(&p.b, ')')
	strings.write_string(&p.b, " => " if arrow else ": ")

	switch sig.predicate.kind {
	case .None:
		_print_type(p, sig.return_type, depth)
	case .Identifier:
		if name, ok := _resolve_atom_str(p, sig.predicate.param_name); ok {
			strings.write_string(&p.b, name)
		} else {
			strings.write_byte(&p.b, 'p')
		}
		strings.write_string(&p.b, " is ")
		_print_type(p, sig.predicate.type_id, depth)
	case .This:
		strings.write_string(&p.b, "this is ")
		_print_type(p, sig.predicate.type_id, depth)
	case .Asserts_Identifier:
		strings.write_string(&p.b, "asserts ")
		if name, ok := _resolve_atom_str(p, sig.predicate.param_name); ok {
			strings.write_string(&p.b, name)
		} else {
			strings.write_byte(&p.b, 'p')
		}
		if sig.predicate.type_id != TYPE_NONE {
			strings.write_string(&p.b, " is ")
			_print_type(p, sig.predicate.type_id, depth)
		}
	case .Asserts_This:
		strings.write_string(&p.b, "asserts this")
		if sig.predicate.type_id != TYPE_NONE {
			strings.write_string(&p.b, " is ")
			_print_type(p, sig.predicate.type_id, depth)
		}
	}
}

@(private = "file")
_print_tuple :: proc(p: ^_Printer, tup: ^Tuple_Data, depth: int) {
	if tup.is_readonly {
		strings.write_string(&p.b, "readonly ")
	}
	strings.write_byte(&p.b, '[')
	limit := min(len(tup.elem_types), MAX_TUPLE_PRINT_ELEMS)
	for i in 0 ..< limit {
		if _printer_check_budget(p) {
			return
		}
		if i > 0 {
			strings.write_string(&p.b, ", ")
		}
		flags := tup.elem_flags[i] if i < len(tup.elem_flags) else Tuple_Elem_Flags{.Required}
		is_rest := (.Rest in flags) || (.Variadic in flags)
		is_opt := .Optional in flags

		has_label := false
		if i < len(tup.elem_names) {
			if label, ok := _resolve_atom_str(p, tup.elem_names[i]); ok {
				has_label = true
				if is_rest {
					strings.write_string(&p.b, "...")
				}
				strings.write_string(&p.b, label)
				if is_opt && !is_rest {
					strings.write_byte(&p.b, '?')
				}
				strings.write_string(&p.b, ": ")
			}
		}

		if !has_label && is_rest {
			strings.write_string(&p.b, "...")
		}
		elem := tup.elem_types[i]
		if !has_label && is_opt {
			_print_maybe_paren(p, elem, depth + 1, _needs_parens_in_array(p.store, elem))
			if !p.truncated {
				strings.write_byte(&p.b, '?')
			}
		} else {
			_print_type(p, elem, depth + 1)
		}
	}
	if p.truncated {
		return
	}
	if len(tup.elem_types) > MAX_TUPLE_PRINT_ELEMS {
		strings.write_string(&p.b, ", ... (+")
		strings.write_int(&p.b, len(tup.elem_types) - MAX_TUPLE_PRINT_ELEMS)
		strings.write_string(&p.b, " more)")
	}
	strings.write_byte(&p.b, ']')
}

@(private = "file")
_print_union :: proc(p: ^_Printer, u: ^Union_Data, depth: int) {
	has_enum_lit := false
	has_nullable := false
	// Skip the O(N^2) enum-collapse inner scan and full-union scan when the union exceeds 64 members.
	if len(u.types) <= MAX_ENUM_COLLAPSE_UNION_LEN {
		for m in u.types {
			mf := store_flags(p.store, m)
			if .Enum_Literal in mf {
				has_enum_lit = true
			}
			if (mf & TYPE_FLAGS_NULLABLE) != {} {
				has_nullable = true
			}
		}
	}
	if !has_enum_lit {
		if !has_nullable {
			limit := min(len(u.types), MAX_UNION_PRINT_MEMBERS)
			for i in 0 ..< limit {
				if _printer_check_budget(p) {
					return
				}
				if i > 0 {
					strings.write_string(&p.b, " | ")
				}
				m := u.types[i]
				_print_maybe_paren(p, m, depth + 1, _needs_parens_in_union(p.store, m))
			}
			if p.truncated {
				return
			}
			if len(u.types) > MAX_UNION_PRINT_MEMBERS {
				strings.write_string(&p.b, " | ... (+")
				strings.write_int(&p.b, len(u.types) - MAX_UNION_PRINT_MEMBERS)
				strings.write_string(&p.b, " more)")
			}
			return
		}
		// Print non-nullable members first, then `null`, then `undefined` (idiomatic TS display).
		printed := 0
		omitted := 0
		for pass in 0 ..< 2 {
			want_null := pass == 1
			for m in u.types {
				if _printer_check_budget(p) {
					return
				}
				is_null := (store_flags(p.store, m) & TYPE_FLAGS_NULLABLE) != {}
				if is_null != want_null {
					continue
				}
				if printed >= MAX_UNION_PRINT_MEMBERS {
					omitted += 1
					continue
				}
				if printed > 0 {
					strings.write_string(&p.b, " | ")
				}
				_print_maybe_paren(p, m, depth + 1, _needs_parens_in_union(p.store, m))
				printed += 1
			}
		}
		if p.truncated {
			return
		}
		if omitted > 0 {
			strings.write_string(&p.b, " | ... (+")
			strings.write_int(&p.b, omitted)
			strings.write_string(&p.b, " more)")
		}
		return
	}

	// Collapse complete enum member sets (e.g. `Color.Red | Color.Blue` -> `Color`,
	// `Color.Red | Color.Blue | undefined` -> `Color | undefined`) while keeping
	// partial subsets printed explicitly (e.g. `Color.Red | undefined`).
	printed := 0
	omitted := 0
	for pass in 0 ..< 2 {
		want_null := pass == 1
		if want_null && !has_nullable {
			break
		}
		for m, i in u.types {
			if _printer_check_budget(p) {
				return
			}
			mf := store_flags(p.store, m)
			is_null := (mf & TYPE_FLAGS_NULLABLE) != {}
			if is_null != want_null {
				continue
			}
			collapsed_enum := binder.SYMBOL_ID_NONE
			if !want_null && (.Enum_Literal in mf) {
				if lit := store_literal(p.store, m); lit != nil && lit.enum_parent != binder.SYMBOL_ID_NONE && lit.enum_member_count > 0 {
					ep := lit.enum_parent
					seen_earlier := false
					count := 0
					for other, j in u.types {
						if .Enum_Literal in store_flags(p.store, other) {
							if olit := store_literal(p.store, other); olit != nil && olit.enum_parent == ep {
								count += 1
								if j < i {
									seen_earlier = true
								}
							}
						}
					}
					if count >= int(lit.enum_member_count) {
						if seen_earlier {
							continue
						}
						collapsed_enum = ep
					}
				}
			}

			if printed >= MAX_UNION_PRINT_MEMBERS {
				omitted += 1
				continue
			}
			if printed > 0 {
				strings.write_string(&p.b, " | ")
			}
			if collapsed_enum != binder.SYMBOL_ID_NONE {
				if ename, ok := _resolve_symbol_str(p, collapsed_enum); ok {
					strings.write_string(&p.b, ename)
					printed += 1
					continue
				}
			}
			_print_maybe_paren(p, m, depth + 1, _needs_parens_in_union(p.store, m))
			printed += 1
		}
	}
	if p.truncated {
		return
	}
	if omitted > 0 {
		strings.write_string(&p.b, " | ... (+")
		strings.write_int(&p.b, omitted)
		strings.write_string(&p.b, " more)")
	}
}

@(private = "file")
_print_intersection :: proc(p: ^_Printer, inter: ^Intersection_Data, depth: int) {
	limit := min(len(inter.types), MAX_INTERSECTION_PRINT_MEMBERS)
	for i in 0 ..< limit {
		if _printer_check_budget(p) {
			return
		}
		if i > 0 {
			strings.write_string(&p.b, " & ")
		}
		m := inter.types[i]
		_print_maybe_paren(p, m, depth + 1, _needs_parens_in_intersection(p.store, m))
	}
	if p.truncated {
		return
	}
	if len(inter.types) > MAX_INTERSECTION_PRINT_MEMBERS {
		strings.write_string(&p.b, " & ... (+")
		strings.write_int(&p.b, len(inter.types) - MAX_INTERSECTION_PRINT_MEMBERS)
		strings.write_string(&p.b, " more)")
	}
}

@(private = "file")
_print_mapped :: proc(p: ^_Printer, m: ^Mapped_Data, depth: int) {
	strings.write_string(&p.b, "{ ")
	switch m.readonly_mod {
	case .None:
	case .Add:
		strings.write_string(&p.b, "readonly ")
	case .Remove:
		strings.write_string(&p.b, "-readonly ")
	}
	strings.write_byte(&p.b, '[')
	_print_type(p, m.type_param, depth + 1)
	if _printer_check_budget(p) {
		return
	}
	strings.write_string(&p.b, " in ")
	_print_type(p, m.constraint_type, depth + 1)
	if _printer_check_budget(p) {
		return
	}
	if m.name_type != TYPE_NONE {
		strings.write_string(&p.b, " as ")
		_print_type(p, m.name_type, depth + 1)
		if _printer_check_budget(p) {
			return
		}
	}
	strings.write_byte(&p.b, ']')
	switch m.optional_mod {
	case .None:
	case .Add:
		strings.write_byte(&p.b, '?')
	case .Remove:
		strings.write_string(&p.b, "-?")
	}
	strings.write_string(&p.b, ": ")
	_print_type(p, m.template_type, depth + 1)
	if !p.truncated {
		strings.write_string(&p.b, " }")
	}
}

@(private = "file")
_print_template_literal :: proc(p: ^_Printer, tpl: ^Template_Literal_Data, depth: int) {
	strings.write_byte(&p.b, '`')
	for i in 0 ..< len(tpl.texts) {
		if _printer_check_budget(p) {
			return
		}
		txt := tpl.texts[i]
		if len(txt) > MAX_LITERAL_PRINT_BYTES {
			strings.write_string(&p.b, txt[:MAX_LITERAL_PRINT_BYTES])
			strings.write_string(&p.b, "...")
		} else {
			strings.write_string(&p.b, txt)
		}
		if i < len(tpl.types) {
			if _printer_check_budget(p) {
				return
			}
			strings.write_string(&p.b, "${")
			_print_type(p, tpl.types[i], depth + 1)
			if _printer_check_budget(p) {
				return
			}
			strings.write_byte(&p.b, '}')
		}
	}
	if !p.truncated {
		strings.write_byte(&p.b, '`')
	}
}

@(private = "file")
_print_type_args :: proc(p: ^_Printer, args: []Type_Id, depth: int) {
	strings.write_byte(&p.b, '<')
	for arg, i in args {
		if _printer_check_budget(p) {
			return
		}
		if i > 0 {
			strings.write_string(&p.b, ", ")
		}
		_print_type(p, arg, depth)
	}
	if !p.truncated {
		strings.write_byte(&p.b, '>')
	}
}

@(private = "file")
_print_maybe_paren :: proc(p: ^_Printer, id: Type_Id, depth: int, need_parens: bool) {
	if _printer_check_budget(p) {
		return
	}
	if need_parens {
		strings.write_byte(&p.b, '(')
		_print_type(p, id, depth)
		if !p.truncated {
			strings.write_byte(&p.b, ')')
		}
	} else {
		_print_type(p, id, depth)
	}
}

@(private = "file", require_results)
_is_function_like_object :: proc "contextless" (s: ^Type_Store, id: Type_Id) -> bool {
	h := store_header(s, id)
	if h == nil || h.kind != .Object {
		return false
	}
	if h.alias_symbol != binder.SYMBOL_ID_NONE {
		return false
	}
	if (h.object_flags & Object_Flags{.Reference, .Class, .Interface}) != {} {
		return false
	}
	obj := paged_pool_get(&s.objects, int(h.payload_idx))
	if len(object_props(s, obj)) != 0 || len(object_index_infos(s, obj)) != 0 {
		return false
	}
	calls := object_call_sigs(s, obj)
	ctors := object_construct_sigs(s, obj)
	return (len(calls) == 1 && len(ctors) == 0) ||
		(len(ctors) == 1 && len(calls) == 0)
}

@(private = "file", require_results)
_needs_parens_in_array :: proc "contextless" (s: ^Type_Store, id: Type_Id) -> bool {
	h := store_header(s, id)
	if h == nil || h.alias_symbol != binder.SYMBOL_ID_NONE {
		return false
	}
	#partial switch h.kind {
	case .Union, .Intersection, .Conditional, .Index:
		return true
	case .Object:
		return _is_function_like_object(s, id)
	}
	return false
}

@(private = "file", require_results)
_needs_parens_in_union :: proc "contextless" (s: ^Type_Store, id: Type_Id) -> bool {
	h := store_header(s, id)
	if h == nil || h.alias_symbol != binder.SYMBOL_ID_NONE {
		return false
	}
	#partial switch h.kind {
	case .Conditional:
		return true
	case .Object:
		return _is_function_like_object(s, id)
	}
	return false
}

@(private = "file", require_results)
_needs_parens_in_intersection :: proc "contextless" (s: ^Type_Store, id: Type_Id) -> bool {
	h := store_header(s, id)
	if h == nil || h.alias_symbol != binder.SYMBOL_ID_NONE {
		return false
	}
	#partial switch h.kind {
	case .Union, .Conditional:
		return true
	case .Object:
		return _is_function_like_object(s, id)
	}
	return false
}

@(private = "file", require_results)
_needs_parens_in_prefix_or_access :: proc "contextless" (s: ^Type_Store, id: Type_Id) -> bool {
	return _needs_parens_in_array(s, id)
}

@(private = "file", require_results)
_resolve_atom_str :: proc "contextless" (p: ^_Printer, atom: str.Atom) -> (string, bool) {
	if atom == str.ATOM_NONE {
		return "", false
	}
	s: string
	if u32(atom) < p.base_count {
		if p.interner == nil {
			return "", false
		}
		s = str.interner_str(p.interner, atom)
	} else {
		if p.extra_interner == nil {
			return "", false
		}
		s = str.interner_str(p.extra_interner, str.Atom(u32(atom) - p.base_count))
	}
	if len(s) == 0 {
		return "", false
	}
	return s, true
}

@(private = "file", require_results)
_resolve_symbol_str :: proc "contextless" (p: ^_Printer, sym: binder.Symbol_Id) -> (string, bool) {
	if sym == binder.SYMBOL_ID_NONE {
		return "", false
	}
	atom, ok := store_symbol_name(p.store, sym)
	if !ok {
		return "", false
	}
	return _resolve_atom_str(p, atom)
}

@(private = "file", require_results)
_resolve_object_name :: proc "contextless" (p: ^_Printer, id: Type_Id) -> (string, bool) {
	h := paged_pool_get(&p.store.headers, int(id))
	if name, ok := _resolve_symbol_str(p, h.symbol); ok {
		return name, true
	}
	obj := paged_pool_get(&p.store.objects, int(h.payload_idx))
	if name, ok := _resolve_atom_str(p, obj.name); ok {
		return name, true
	}
	if obj.target != TYPE_NONE && obj.target != id {
		if th := store_header(p.store, obj.target); th != nil {
			if name, ok := _resolve_symbol_str(p, th.symbol); ok {
				return name, true
			}
			if th.kind == .Object {
				if name, ok := _resolve_atom_str(p, paged_pool_get(&p.store.objects, int(th.payload_idx)).name); ok {
					return name, true
				}
			}
		}
	}
	return "", false
}

@(private = "file", require_results)
_sanitize_synthetic_display_name :: #force_inline proc "contextless" (name: string) -> string {
	// Fast path: regular user/stdlib identifiers do not start with `__Mimir`.
	if len(name) < 8 || name[0] != '_' || name[1] != '_' {
		return name
	}
	if name == "__MimirGenericProps" {
		return "Props"
	}
	if len(name) >= len("__MimirGenericHelper") && name[:len("__MimirGenericHelper")] == "__MimirGenericHelper" {
		return "Helper"
	}
	if name == "__MimirSvelteSnippet" {
		return "Snippet"
	}
	if name == "__MimirSvelteSnippetReturn" {
		return "SnippetReturn"
	}
	if name == "__MimirSvelteHTMLAttrs" {
		return "HTMLAttributes"
	}
	if name == "__MimirSvelteSVGAttrs" {
		return "SVGAttributes"
	}
	if name == "__MimirAstroElement" {
		return "AstroElement"
	}
	if len(name) > len("__MimirSvelte") && name[:len("__MimirSvelte")] == "__MimirSvelte" {
		return name[len("__MimirSvelte"):]
	}
	return name
}

@(private = "file", require_results)
_resolve_type_display_name :: proc "contextless" (p: ^_Printer, id: Type_Id) -> (string, bool) {
	h := paged_pool_get(&p.store.headers, int(id))
	if name, ok := _resolve_symbol_str(p, h.alias_symbol); ok {
		return _sanitize_synthetic_display_name(name), true
	}
	if h.kind == .Object && (h.object_flags & Object_Flags{.Reference, .Class, .Interface}) != {} {
		if name, ok := _resolve_object_name(p, id); ok {
			return _sanitize_synthetic_display_name(name), true
		}
	}
	return "", false
}

@(private = "file", require_results)
_is_visited :: proc "contextless" (p: ^_Printer, id: Type_Id) -> bool {
	for v in p.visited {
		if v == id {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_push_visited :: proc "contextless" (p: ^_Printer, id: Type_Id) -> bool {
	if len(p.visited) < cap(p.visited) {
		append(&p.visited, id)
		return true
	}
	return false
}

@(private = "file")
_pop_visited :: proc "contextless" (p: ^_Printer) {
	_, _ = pop_safe(&p.visited)
}
