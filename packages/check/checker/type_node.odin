#+vet explicit-allocators
// Type-node resolution entry points, literals, tuples, signatures, type params, and key validation.
package checker

import "core:strconv"
import "core:strings"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import sp "mimir:span"
import "mimir:str"
import "mimir:syntax"
import binder "mimir_check:binder"
import ct "mimir_check:types"

// =============================================================================
// Public Type-Node Resolution (`ast.Ts_Type` -> `ct.Type_Id`)
// =============================================================================

@(require_results)
is_const_type_reference :: proc "contextless" (tn: ast.Ts_Type) -> bool {
	ref, ok := tn.(^ast.Ts_Type_Reference)
	if !ok || ref == nil || ref.type_arguments != nil || ref.qualified != nil {
		return false
	}
	return ref.ident.name == "const"
}

@(require_results)
get_type_from_type_annotation :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	ann: ast.Ts_Type,
) -> ct.Type_Id {
	if ann == nil {
		return ct.TYPE_NONE
	}
	return get_type_from_type_node(c, file_id, ann)
}

// Resolve any of the 38 `ast.Ts_Type` AST variants into an interned `ct.Type_Id`.
@(require_results)
get_type_from_type_node :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	tn: ast.Ts_Type,
) -> ct.Type_Id {
	res := _get_type_from_type_node_raw(c, file_id, tn)
	if c != nil && c.cond_flow_active_len > 0 && res != ct.TYPE_NONE && res != ct.TYPE_ERROR {
		res = _apply_cond_flow_substs(c, res)
	}
	return res
}

@(private = "file", require_results)
_get_type_from_type_node_raw :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	tn: ast.Ts_Type,
) -> ct.Type_Id {
	if c == nil || tn == nil {
		return ct.TYPE_ERROR
	}
	if c.eval_depth >= MAX_EVAL_DEPTH {
		c.instantiation_limit_hits += 1
		_emit_complexity_limit_once(c, ast.ts_type_span(tn), "type_complexity_limit")
		return ct.TYPE_ERROR
	}
	c.eval_depth += 1
	defer c.eval_depth -= 1

	switch n in tn {
	case ^ast.Invalid_Ts_Type:
		return ct.TYPE_ERROR
	case ^ast.Ts_Any_Keyword:
		return ct.TYPE_ANY
	case ^ast.Ts_Unknown_Keyword:
		return ct.TYPE_UNKNOWN
	case ^ast.Ts_Never_Keyword:
		return ct.TYPE_NEVER
	case ^ast.Ts_Void_Keyword:
		return ct.TYPE_VOID
	case ^ast.Ts_Undefined_Keyword:
		return ct.TYPE_UNDEFINED
	case ^ast.Ts_Null_Keyword:
		return ct.TYPE_NULL
	case ^ast.Ts_String_Keyword:
		return ct.TYPE_STRING
	case ^ast.Ts_Number_Keyword:
		return ct.TYPE_NUMBER
	case ^ast.Ts_BigInt_Keyword:
		return ct.TYPE_BIGINT
	case ^ast.Ts_Boolean_Keyword:
		return ct.TYPE_BOOLEAN
	case ^ast.Ts_Symbol_Keyword:
		return ct.TYPE_ES_SYMBOL
	case ^ast.Ts_Object_Keyword:
		return ct.TYPE_NON_PRIMITIVE_OBJECT
	case ^ast.Ts_Intrinsic_Keyword:
		return ct.TYPE_ANY
	case ^ast.Ts_This_Type:
		if c.diags != nil && n != nil && !_is_valid_polymorphic_this_type_pos(c, file_id, n.id) {
			emit_diag(
				c,
				file_id,
				n.span,
				diag.DIAG_T_THIS_CONTEXT,
				"this_type_invalid_position",
				"non-static member of class or interface",
				"this",
			)
			return ct.TYPE_ERROR
		}
		if c.cur_this_type != ct.TYPE_NONE {
			return c.cur_this_type
		}
		return ct.TYPE_ANY

	case ^ast.Ts_Parenthesized_Type:
		if n == nil {
			return ct.TYPE_ERROR
		}
		return get_type_from_type_node(c, file_id, n.type_annotation)

	case ^ast.Ts_Literal_Type:
		return _type_from_literal_type(c, n)

	case ^ast.Ts_Union_Type:
		if n == nil || len(n.types) == 0 {
			return ct.TYPE_NEVER
		}
		m_stack: [16]ct.Type_Id = ---
		members, m_heap := _stack_or_heap_alloc(ct.Type_Id, m_stack[:], len(n.types), c.heap_alloc)
		if len(members) != len(n.types) {
			return ct.TYPE_ERROR
		}
		defer if m_heap {
			delete(members, c.heap_alloc)
		}
		hits_before := c.instantiation_limit_hits
		for t, i in n.types {
			if _should_abort_instantiation(c, hits_before) {
				return ct.TYPE_ERROR
			}
			members[i] = get_type_from_type_node(c, file_id, t)
		}
		u, _ := ct.make_union(&c.store, members)
		return u

	case ^ast.Ts_Intersection_Type:
		if n == nil || len(n.types) == 0 {
			return ct.TYPE_UNKNOWN
		}
		m_stack: [16]ct.Type_Id = ---
		members, m_heap := _stack_or_heap_alloc(ct.Type_Id, m_stack[:], len(n.types), c.heap_alloc)
		if len(members) != len(n.types) {
			return ct.TYPE_ERROR
		}
		defer if m_heap {
			delete(members, c.heap_alloc)
		}
		hits_before := c.instantiation_limit_hits
		for t, i in n.types {
			if _should_abort_instantiation(c, hits_before) {
				return ct.TYPE_ERROR
			}
			members[i] = get_type_from_type_node(c, file_id, t)
		}
		// Ensure resolved anonymous object literals before intersection reduction so disjoint
		// discriminant properties (`{ kind: 'a' } & { kind: 'b' }`) reduce to `never`
		// deterministically regardless of file check order (never eagerly resolve named
		// interfaces/classes here, which would make cross-file reduction order-dependent!).
		if len(members) >= 2 && c.resolving_type_alias_depth == 0 && c.members_resolving_depth == 0 {
			obj_count := 0
			for m in members {
				if ct.store_kind(&c.store, m) == .Object {
					obj_count += 1
				}
			}
			if obj_count >= 2 {
				for m in members {
					if mh := ct.store_header(&c.store, m); mh != nil && mh.kind == .Object &&
						(.Anonymous in mh.object_flags) &&
						(.Members_Resolved not_in mh.object_flags) &&
						(.Reference not_in mh.object_flags) &&
						(.Instantiated not_in mh.object_flags) {
						ensure_object_members_resolved(c, m)
					}
				}
			}
		}
		return make_reduced_intersection(c, members)

	case ^ast.Ts_Array_Type:
		if n == nil {
			return ct.TYPE_ERROR
		}
		return _type_from_array_type(c, file_id, n, false)

	case ^ast.Ts_Tuple_Type:
		return _type_from_tuple_type(c, file_id, n, false)

	case ^ast.Ts_Named_Tuple_Member:
		if n == nil {
			return ct.TYPE_ERROR
		}
		return _type_from_tuple_elem_raw(c, file_id, n.element_type)

	case ^ast.Ts_Type_Literal:
		return _type_from_type_literal(c, file_id, n)

	case ^ast.Ts_Function_Type:
		return _type_from_function_type(c, file_id, n)

	case ^ast.Ts_Constructor_Type:
		return _type_from_constructor_type(c, file_id, n)

	case ^ast.Ts_Type_Reference:
		return _type_from_type_reference(c, file_id, n)

	case ^ast.Ts_Type_Query:
		return _type_from_type_query(c, file_id, n)

	case ^ast.Ts_Type_Operator:
		return _type_from_type_operator(c, file_id, n)

	case ^ast.Ts_Indexed_Access_Type:
		if n == nil {
			return ct.TYPE_ERROR
		}
		obj_t := get_type_from_type_node(c, file_id, n.object_type)
		idx_t := get_type_from_type_node(c, file_id, n.index_type)
		if !_validate_indexed_access_type(c, file_id, ast.ts_type_span(n.index_type), obj_t, idx_t) {
			return ct.TYPE_ERROR
		}
		if c.diags != nil {
			_check_circular_indexed_access(c, file_id, n, obj_t, idx_t)
		}
		return get_indexed_access_type(c, obj_t, idx_t)

	case ^ast.Ts_Conditional_Type:
		return _type_from_conditional_type(c, file_id, n)

	case ^ast.Ts_Mapped_Type:
		return _type_from_mapped_type(c, file_id, n)

	case ^ast.Ts_Template_Literal_Type:
		return _type_from_template_literal_type(c, file_id, n)

	case ^ast.Ts_Infer_Type:
		if n == nil || n.type_parameter == nil {
			return ct.TYPE_ANY
		}
		return _get_or_make_type_param(c, file_id, n.type_parameter)

	case ^ast.Ts_Import_Type:
		return _type_from_import_type(c, file_id, n, false)

	case ^ast.Ts_Type_Predicate:
		return ct.TYPE_BOOLEAN

	case ^ast.Jsdoc_Nullable_Type:
		if n == nil {
			return ct.TYPE_ERROR
		}
		inner := get_type_from_type_node(c, file_id, n.type_annotation)
		u, _ := ct.make_union2(&c.store, inner, ct.TYPE_NULL)
		return u

	case ^ast.Jsdoc_Non_Nullable_Type:
		if n == nil {
			return ct.TYPE_ERROR
		}
		inner := get_type_from_type_node(c, file_id, n.type_annotation)
		nn, _ := ct.get_non_nullable_type(&c.store, inner)
		return nn

	case ^ast.Jsdoc_Unknown_Type:
		return ct.TYPE_ANY
	}

	return ct.TYPE_ERROR
}

// =============================================================================
// Literal, Tuple, Type Literal, Function & Constructor Type Nodes
// =============================================================================

@(private = "file", require_results)
_type_from_literal_type :: proc(c: ^Checker, n: ^ast.Ts_Literal_Type) -> ct.Type_Id {
	if n == nil {
		return ct.TYPE_ERROR
	}
	switch lit in n.literal {
	case ^ast.Boolean_Literal:
		if lit == nil {
			return ct.TYPE_BOOLEAN
		}
		return ct.TYPE_TRUE if lit.value else ct.TYPE_FALSE
	case ^ast.Numeric_Literal:
		if lit == nil {
			return ct.TYPE_NUMBER
		}
		t, _ := ct.make_number_literal(&c.store, lit.value)
		return t
	case ^ast.BigInt_Literal:
		if lit == nil {
			return ct.TYPE_BIGINT
		}
		atom := intern_str(c, lit.value)
		t, _ := ct.make_bigint_literal(&c.store, atom, lit.value)
		return t
	case ^ast.String_Literal:
		if lit == nil {
			return ct.TYPE_STRING
		}
		raw := string(lit.value)
		atom := intern_str(c, raw)
		t, _ := ct.make_string_literal(&c.store, atom, raw)
		return t
	case ^ast.Template_Literal:
		if lit == nil || len(lit.quasis) == 0 {
			return ct.TYPE_STRING
		}
		raw := string(lit.quasis[0].cooked)
		atom := intern_str(c, raw)
		t, _ := ct.make_string_literal(&c.store, atom, raw)
		return t
	case ^ast.Unary_Expr:
		if lit == nil {
			return ct.TYPE_ERROR
		}
		neg := lit.op == .Unary_Negation
		#partial switch arg in lit.argument {
		case ^ast.Numeric_Literal:
			if arg != nil {
				v := -arg.value if neg else arg.value
				t, _ := ct.make_number_literal(&c.store, v)
				return t
			}
		case ^ast.BigInt_Literal:
			if arg != nil {
				raw := arg.value
				if neg {
					b, err := strings.builder_make(0, len(raw) + 1, arena.allocator(&c.arena))
					if err == nil {
						strings.write_byte(&b, '-')
						strings.write_string(&b, raw)
						raw = strings.to_string(b)
					}
				}
				atom := intern_str(c, raw)
				t, _ := ct.make_bigint_literal(&c.store, atom, raw)
				return t
			}
		}
		return ct.TYPE_ERROR
	}
	return ct.TYPE_ERROR
}

@(private = "file", require_results)
_type_from_tuple_elem_raw :: proc(c: ^Checker, file_id: binder.File_Id, el: ast.Ts_Tuple_Elem) -> ct.Type_Id {
	if v, is_opt := el.(^ast.Ts_Optional_Type); is_opt {
		if v != nil {
			return get_type_from_type_node(c, file_id, v.type_annotation)
		}
		return ct.TYPE_ERROR
	}
	if v, is_rest := el.(^ast.Ts_Rest_Type); is_rest {
		if v != nil {
			return get_type_from_type_node(c, file_id, v.type_annotation)
		}
		return ct.TYPE_ERROR
	}
	if ty, ok := ast.ts_tuple_elem_as_type(el); ok {
		return get_type_from_type_node(c, file_id, ty)
	}
	return ct.TYPE_ERROR
}

@(private = "package", require_results)
_type_from_array_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	n: ^ast.Ts_Array_Type,
	is_readonly: bool,
) -> ct.Type_Id {
	if n == nil {
		return ct.TYPE_ERROR
	}
	if c.resolving_type_alias_depth > 0 && _type_node_refs_resolving_alias(c, file_id, n.element_type) {
		_ensure_globals_cached(c)
		target_sym := c.global_readonly_array_sym if is_readonly else c.global_array_sym
		target_type := ct.TYPE_NONE
		if target_sym != binder.SYMBOL_ID_NONE {
			target_type = get_declared_type_of_symbol(c, target_sym)
		} else {
			target_type = _get_or_create_fallback_array_target(c, is_readonly)
		}
		arr_id, err := ct.make_deferred_type_reference(&c.store, target_type, 1)
		if err != nil {
			return ct.TYPE_ERROR
		}
		_, _ = append(&c.pending_deferred_types, Pending_Deferred_Type{
			type_id   = arr_id,
			file_id   = file_id,
			node      = n.id,
			kind      = .Array_Type,
			readonly  = is_readonly,
			this_type = c.cur_this_type,
		})
		return arr_id
	}
	elem := get_type_from_type_node(c, file_id, n.element_type)
	return make_array_type(c, elem, is_readonly)
}

@(private = "package", require_results)
_type_from_tuple_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	n: ^ast.Ts_Tuple_Type,
	is_readonly: bool,
) -> ct.Type_Id {
	if n == nil {
		return ct.TYPE_ERROR
	}
	count := len(n.element_types)
	if count == 0 {
		t, _ := ct.make_tuple_type(&c.store, nil, nil, nil, is_readonly)
		return t
	}
	if c.resolving_type_alias_depth > 0 && _type_node_refs_resolving_alias(c, file_id, n) {
		tup_id, err := ct.make_deferred_tuple_shell(&c.store, is_readonly)
		if err != nil {
			return ct.TYPE_ERROR
		}
		_, _ = append(&c.pending_deferred_types, Pending_Deferred_Type{
			type_id   = tup_id,
			file_id   = file_id,
			node      = n.id,
			kind      = .Tuple_Type,
			readonly  = is_readonly,
			this_type = c.cur_this_type,
		})
		return tup_id
	}
	et_stack: [8]ct.Type_Id = ---
	ef_stack: [8]ct.Tuple_Elem_Flags = ---
	en_stack: [8]str.Atom = ---
	elem_types, et_heap := _stack_or_heap_alloc(ct.Type_Id, et_stack[:], count, c.heap_alloc)
	elem_flags, ef_heap := _stack_or_heap_alloc(ct.Tuple_Elem_Flags, ef_stack[:], count, c.heap_alloc)
	elem_names, en_heap := _stack_or_heap_alloc(str.Atom, en_stack[:], count, c.heap_alloc)
	if len(elem_types) != count || len(elem_flags) != count || len(elem_names) != count {
		if et_heap {
			delete(elem_types, c.heap_alloc)
		}
		if ef_heap {
			delete(elem_flags, c.heap_alloc)
		}
		if en_heap {
			delete(elem_names, c.heap_alloc)
		}
		return ct.TYPE_ERROR
	}
	defer {
		if et_heap {
			delete(elem_types, c.heap_alloc)
		}
		if ef_heap {
			delete(elem_flags, c.heap_alloc)
		}
		if en_heap {
			delete(elem_names, c.heap_alloc)
		}
	}

	has_names := false
	seen_unbounded_rest := false
	hits_before := c.instantiation_limit_hits
	for raw_el, i in n.element_types {
		if _should_abort_instantiation(c, hits_before) {
			return ct.TYPE_ERROR
		}
		elem_names[i] = str.ATOM_NONE
		flags := ct.Tuple_Elem_Flags{.Required}
		et: ct.Type_Id = ct.TYPE_ERROR

		if el, is_opt := raw_el.(^ast.Ts_Optional_Type); is_opt {
			flags = {.Optional}
			if el != nil {
				et = get_type_from_type_node(c, file_id, el.type_annotation)
			}
		} else if el, is_rest := raw_el.(^ast.Ts_Rest_Type); is_rest {
			if el != nil {
				inner := get_type_from_type_node(c, file_id, el.type_annotation)
				if arr_el, _, is_arr := get_array_element_type(c, inner); is_arr {
					flags = {.Rest}
					et = arr_el
				} else {
					flags = {.Variadic}
					et = inner
				}
			}
		} else if named, is_named := raw_el.(^ast.Ts_Named_Tuple_Member); is_named && named != nil {
			if named.label != nil {
				elem_names[i] = intern_str(c, named.label.name)
				has_names = true
			}
			if sub, is_sub_rest := named.element_type.(^ast.Ts_Rest_Type); is_sub_rest {
				if sub != nil {
					inner := get_type_from_type_node(c, file_id, sub.type_annotation)
					if arr_el, _, is_arr := get_array_element_type(c, inner); is_arr {
						flags = {.Rest}
						et = arr_el
					} else {
						flags = {.Variadic}
						et = inner
					}
				}
			} else if sub, is_sub_opt := named.element_type.(^ast.Ts_Optional_Type); is_sub_opt {
				flags = {.Optional}
				if sub != nil {
					et = get_type_from_type_node(c, file_id, sub.type_annotation)
				}
			} else if sub_ty, sub_ok := ast.ts_tuple_elem_as_type(named.element_type); sub_ok {
				if named.optional {
					flags = {.Optional}
				}
				et = get_type_from_type_node(c, file_id, sub_ty)
			}
		} else if ty, ty_ok := ast.ts_tuple_elem_as_type(raw_el); ty_ok {
			et = get_type_from_type_node(c, file_id, ty)
		}

		// TS1262: a tuple type cannot contain more than one unbounded rest element
		// (e.g. `[...string[], ...number[]]`), while bounded variadics (`[...T, ...U]`) remain valid.
		is_unbounded_rest := .Rest in flags
		if !is_unbounded_rest && (.Variadic in flags) {
			if et == ct.TYPE_ANY {
				is_unbounded_rest = true
			} else if ct.store_kind(&c.store, et) == .Tuple {
				if sub_tup := ct.store_tuple(&c.store, et); sub_tup != nil && (.Rest in sub_tup.combined_flags) {
					is_unbounded_rest = true
				}
			}
		}
		if is_unbounded_rest {
			if seen_unbounded_rest {
				emit_diag(
					c,
					file_id,
					ast.ts_tuple_elem_span(raw_el),
					diag.DIAG_T_INVALID_TUPLE_ELEMENT,
					"multiple_rest_tuple_elements",
					"single rest element",
					"rest element",
				)
			}
			seen_unbounded_rest = true
		}

		elem_types[i] = et
		elem_flags[i] = flags
	}

	names_arg := elem_names if has_names else nil
	return eval_tuple_type(c, elem_types, elem_flags, names_arg, is_readonly, n.span)
}

@(private = "file", require_results)
_type_from_type_literal :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	n: ^ast.Ts_Type_Literal,
) -> ct.Type_Id {
	if n == nil {
		return ct.TYPE_EMPTY_OBJECT
	}
	if len(n.members) == 0 && !n.lazy {
		return ct.TYPE_EMPTY_OBJECT
	}

	if c.resolving_type_alias_depth > 0 {
		obj_id, err := ct.make_object_type(&c.store, {.Anonymous, .Base_Types_Resolved})
		if err != nil {
			return ct.TYPE_ERROR
		}
		obj := ct.store_object(&c.store, obj_id)
		obj.decl = binder.Node_Ref{file = file_id, node = n.id}
		obj.this_type = c.cur_this_type
		_, _ = append(&c.pending_deferred_types, Pending_Deferred_Type{
			type_id   = obj_id,
			file_id   = file_id,
			node      = n.id,
			kind      = .Type_Literal,
			this_type = c.cur_this_type,
		})
		return obj_id
	}

	obj_id, err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	if err != nil {
		return ct.TYPE_ERROR
	}
	ct.store_object(&c.store, obj_id).decl = binder.Node_Ref{file = file_id, node = n.id}
	mb_mark := member_builder_push(c)
	defer member_builder_pop(c, mb_mark)
	_populate_type_literal_signatures(c, file_id, mb_mark, n)
	member_builder_freeze(c, obj_id, mb_mark)
	return obj_id
}

@(private = "package")
_populate_ts_signatures :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	mb_mark: Member_Builder_Mark,
	members: []ast.Ts_Signature,
) {
	// Track the slice start for THIS declaration body so duplicates within the same
	// type literal or interface body report TS2300/TS2374 without false-positiving
	// across separate merged `interface` declarations.
	local_props_start := len(c.member_builder.props)
	local_idx_start := len(c.member_builder.index_infos)
	for mem_sig in members {
		switch s in mem_sig {
		case ^ast.Ts_Property_Signature:
			if s == nil {
				continue
			}
			key_atom, key_ok, key_type := _property_key_atom_or_type(c, file_id, ast.ts_property_signature_key(s), s.computed)
			if !key_ok {
				if s.computed && key_type != ct.TYPE_NONE && _is_entity_name_property_key(ast.ts_property_signature_key(s)) {
					prop_t := get_type_from_type_annotation(c, file_id, s.type_annotation)
					if prop_t == ct.TYPE_NONE {
						prop_t = ct.TYPE_ANY
					}
					_synthesize_late_bound_index_sig(
						c,
						mb_mark,
						key_type,
						prop_t,
						s.optional,
						s.readonly,
						binder.Node_Ref{file = file_id, node = s.id},
					)
				}
				continue
			}
			if c.diags != nil {
				for &ex in c.member_builder.props[local_props_start:] {
					if ex.name == key_atom {
						emit_diag(c, file_id, s.span, diag.DIAG_T_DUPLICATE_IDENTIFIER, "duplicate_property_signature", "", atom_str(c, key_atom))
						break
					}
				}
			}
			prop_t := get_type_from_type_annotation(c, file_id, s.type_annotation)
			if prop_t == ct.TYPE_NONE {
				prop_t = ct.TYPE_ANY
			}
			pflags: ct.Prop_Flags
			if s.optional {
				pflags += {.Optional}
			}
			if s.readonly {
				pflags += {.Readonly}
			}
			if _is_numeric_property_key(c, ast.ts_property_signature_key(s), s.computed, key_type) {
				pflags += {.Numeric_Key}
			}
			sym_id := _node_symbol(c, file_id, s.id)
			member_builder_add_prop(c, mb_mark, ct.Prop_Info{
				name    = key_atom,
				type_id = prop_t,
				symbol  = sym_id,
				decl    = binder.Node_Ref{file = file_id, node = s.id},
				flags   = pflags,
			})

		case ^ast.Ts_Method_Signature:
			if s == nil {
				continue
			}
			key_atom, key_ok, key_type := _property_key_atom_or_type(c, file_id, s.key, s.computed)
			if !key_ok {
				if s.computed && key_type != ct.TYPE_NONE && _is_entity_name_property_key(s.key) {
					if s.kind == .Get {
						ret_t := get_type_from_type_annotation(c, file_id, s.return_type)
						if ret_t == ct.TYPE_NONE {
							ret_t = ct.TYPE_ANY
						}
						_synthesize_late_bound_index_sig(
							c,
							mb_mark,
							key_type,
							ret_t,
							s.optional,
							true,
							binder.Node_Ref{file = file_id, node = s.id},
						)
					} else if s.kind == .Set {
						write_t := ct.TYPE_ANY
						if s.params != nil && len(s.params.items) > 0 {
							if pt := get_type_from_type_annotation(c, file_id, s.params.items[0].type_annotation); pt != ct.TYPE_NONE {
								write_t = pt
							}
						}
						_synthesize_late_bound_index_sig(
							c,
							mb_mark,
							key_type,
							write_t,
							s.optional,
							false,
							binder.Node_Ref{file = file_id, node = s.id},
						)
					} else {
						sig_id := _build_signature_from_parts(
							c,
							file_id,
							s.id,
							s.type_parameters,
							s.this_param,
							s.params,
							s.return_type,
							true,
							false,
							true,
						)
						fn_obj, f_err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
						if f_err == nil {
							single_sig := [1]ct.Sig_Id{sig_id}
							_ = ct.object_freeze_members(&c.store, fn_obj, nil, single_sig[:], nil, nil, nil)
							_synthesize_late_bound_index_sig(
								c,
								mb_mark,
								key_type,
								fn_obj,
								s.optional,
								false,
								binder.Node_Ref{file = file_id, node = s.id},
							)
						}
					}
				}
				continue
			}
			if s.kind == .Get {
				if c.diags != nil {
					for &ex in c.member_builder.props[local_props_start:] {
						if ex.name == key_atom && ((.Get_Accessor in ex.flags) || (.Set_Accessor not_in ex.flags)) {
							emit_diag(c, file_id, s.span, diag.DIAG_T_DUPLICATE_IDENTIFIER, "duplicate_property_signature", "", atom_str(c, key_atom))
							break
						}
					}
				}
				ret_t := get_type_from_type_annotation(c, file_id, s.return_type)
				if ret_t == ct.TYPE_NONE {
					ret_t = ct.TYPE_ANY
				}
				pflags := ct.Prop_Flags{.Get_Accessor, .Readonly}
				if s.optional {
					pflags += {.Optional}
				}
				if _is_numeric_property_key(c, s.key, s.computed, key_type) {
					pflags += {.Numeric_Key}
				}
				if existing, ok := member_builder_find_prop(c, mb_mark, key_atom); ok {
					existing.type_id = ret_t
					existing.flags += {.Get_Accessor}
					if .Set_Accessor in existing.flags {
						existing.flags -= {.Readonly}
					}
				} else {
					member_builder_add_prop(c, mb_mark, ct.Prop_Info{
						name    = key_atom,
						type_id = ret_t,
						symbol  = _node_symbol(c, file_id, s.id),
						decl    = binder.Node_Ref{file = file_id, node = s.id},
						flags   = pflags,
					})
				}
				continue
			}
			if s.kind == .Set {
				if c.diags != nil {
					for &ex in c.member_builder.props[local_props_start:] {
						if ex.name == key_atom && ((.Set_Accessor in ex.flags) || (.Get_Accessor not_in ex.flags)) {
							emit_diag(c, file_id, s.span, diag.DIAG_T_DUPLICATE_IDENTIFIER, "duplicate_property_signature", "", atom_str(c, key_atom))
							break
						}
					}
				}
				write_t := ct.TYPE_ANY
				if s.params != nil && len(s.params.items) > 0 {
					if pt := get_type_from_type_annotation(c, file_id, s.params.items[0].type_annotation); pt != ct.TYPE_NONE {
						write_t = pt
					}
					_check_bodyless_sig_binding_pattern_renames(c, file_id, s.params, nil)
				}
				if existing, ok := member_builder_find_prop(c, mb_mark, key_atom); ok {
					existing.write_type_id = write_t
					existing.flags += {.Set_Accessor}
					existing.flags -= {.Readonly}
				} else {
					pflags := ct.Prop_Flags{.Set_Accessor}
					if s.optional {
						pflags += {.Optional}
					}
					if _is_numeric_property_key(c, s.key, s.computed, key_type) {
						pflags += {.Numeric_Key}
					}
					member_builder_add_prop(c, mb_mark, ct.Prop_Info{
						name          = key_atom,
						type_id       = write_t,
						write_type_id = write_t,
						symbol        = _node_symbol(c, file_id, s.id),
						decl          = binder.Node_Ref{file = file_id, node = s.id},
						flags         = pflags,
					})
				}
				continue
			}
			if c.diags != nil {
				for &ex in c.member_builder.props[local_props_start:] {
					if ex.name == key_atom && (.Method not_in ex.flags) {
						emit_diag(c, file_id, s.span, diag.DIAG_T_DUPLICATE_IDENTIFIER, "duplicate_property_signature", "", atom_str(c, key_atom))
						break
					}
				}
			}

			sig_id := _build_signature_from_parts(
				c,
				file_id,
				s.id,
				s.type_parameters,
				s.this_param,
				s.params,
				s.return_type,
				true,
				false,
				true,
			)
			// Support overloaded method signatures on interfaces/type literals!
			if existing, ok := member_builder_find_prop(c, mb_mark, key_atom); ok && (.Method in existing.flags) {
				if ct.store_object(&c.store, existing.type_id) != nil {
					_ = ct.object_add_call_sig(&c.store, existing.type_id, sig_id)
					continue
				}
			}
			fn_obj, f_err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
			if f_err != nil {
				continue
			}
			single_sig := [1]ct.Sig_Id{sig_id}
			_ = ct.object_freeze_members(&c.store, fn_obj, nil, single_sig[:], nil, nil, nil)

			pflags := ct.Prop_Flags{.Method}
			if s.optional {
				pflags += {.Optional}
			}
			if _is_numeric_property_key(c, s.key, s.computed, key_type) {
				pflags += {.Numeric_Key}
			}
			member_builder_add_prop(c, mb_mark, ct.Prop_Info{
				name    = key_atom,
				type_id = fn_obj,
				symbol  = _node_symbol(c, file_id, s.id),
				decl    = binder.Node_Ref{file = file_id, node = s.id},
				flags   = pflags,
			})

		case ^ast.Ts_Call_Signature_Declaration:
			if s == nil {
				continue
			}
			sig_id := _build_signature_from_parts(
				c,
				file_id,
				s.id,
				s.type_parameters,
				s.this_param,
				s.params,
				s.return_type,
				false,
				false,
				true,
			)
			member_builder_add_call_sig(c, mb_mark, sig_id)

		case ^ast.Ts_Construct_Signature_Declaration:
			if s == nil {
				continue
			}
			sig_id := _build_signature_from_parts(
				c,
				file_id,
				s.id,
				s.type_parameters,
				nil,
				s.params,
				s.return_type,
				false,
				false,
				true,
			)
			member_builder_add_construct_sig(c, mb_mark, sig_id)

		case ^ast.Ts_Index_Signature:
			if s == nil || len(s.parameters) == 0 || s.parameters[0] == nil {
				continue
			}
			key_t := get_type_from_type_annotation(c, file_id, s.parameters[0].type_annotation)
			if key_t == ct.TYPE_NONE {
				key_t = ct.TYPE_STRING
			}
			val_t := get_type_from_type_annotation(c, file_id, s.type_annotation)
			if val_t == ct.TYPE_NONE {
				val_t = ct.TYPE_ANY
			}
			keys_one := [1]ct.Type_Id{key_t}
			keys_stack: [16]ct.Type_Id = ---
			keys: []ct.Type_Id = keys_one[:]
			keys_heap := false
			if ct.store_kind(&c.store, key_t) == .Union {
				if u := ct.store_union(&c.store, key_t); u != nil && len(u.types) > 0 {
					keys, keys_heap = _stack_or_heap_copy(u.types, keys_stack[:], c.heap_alloc)
				}
			}
			for k in keys {
				dup_explicit := false
				for &ex_idx in c.member_builder.index_infos[local_idx_start:] {
					if ex_idx.key_type == k && _is_explicit_index_sig_decl(c, ex_idx.decl) {
						if c.diags != nil {
							emit_diag(c, file_id, s.span, diag.DIAG_T_DUPLICATE_IDENTIFIER, "duplicate_index_signature")
						}
						dup_explicit = true
						break
					}
				}
				replaced_synth := false
				if !dup_explicit {
					// Explicit index signature takes priority over synthesized late-bound computed key index info,
					// including across merged interface declarations (`mb_mark.indexes_base:`).
					for &ex_idx in c.member_builder.index_infos[mb_mark.indexes_base:] {
						if ex_idx.key_type == k && !_is_explicit_index_sig_decl(c, ex_idx.decl) {
							ex_idx = ct.Index_Info{
								key_type    = k,
								value_type  = val_t,
								decl        = binder.Node_Ref{file = file_id, node = s.id},
								is_readonly = s.readonly,
							}
							replaced_synth = true
							break
						}
					}
				}
				if !replaced_synth {
					member_builder_add_index_info(c, mb_mark, ct.Index_Info{
						key_type    = k,
						value_type  = val_t,
						decl        = binder.Node_Ref{file = file_id, node = s.id},
						is_readonly = s.readonly,
					})
				}
			}
			if keys_heap {
				delete(keys, c.heap_alloc)
			}
		}
	}
}

@(private = "file", require_results)
_type_from_function_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	n: ^ast.Ts_Function_Type,
) -> ct.Type_Id {
	if n == nil {
		return ct.TYPE_ERROR
	}
	if c.resolving_type_alias_depth > 0 {
		obj_id, err := ct.make_object_type(&c.store, {.Anonymous, .Base_Types_Resolved})
		if err != nil {
			return ct.TYPE_ERROR
		}
		obj := ct.store_object(&c.store, obj_id)
		obj.decl = binder.Node_Ref{file = file_id, node = n.id}
		obj.this_type = c.cur_this_type
		_, _ = append(&c.pending_deferred_types, Pending_Deferred_Type{
			type_id   = obj_id,
			file_id   = file_id,
			node      = n.id,
			kind      = .Function_Type,
			this_type = c.cur_this_type,
		})
		return obj_id
	}
	sig_id := _build_signature_from_parts(
		c,
		file_id,
		n.id,
		n.type_parameters,
		n.this_param,
		n.params,
		n.return_type,
		false,
		false,
		true,
	)
	obj_id, err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	if err != nil {
		return ct.TYPE_ERROR
	}
	obj := ct.store_object(&c.store, obj_id)
	obj.decl = binder.Node_Ref{file = file_id, node = n.id}
	single_sig := [1]ct.Sig_Id{sig_id}
	_ = ct.object_freeze_members(&c.store, obj_id, nil, single_sig[:], nil, nil, nil)
	return obj_id
}

@(private = "file", require_results)
_type_from_constructor_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	n: ^ast.Ts_Constructor_Type,
) -> ct.Type_Id {
	if n == nil {
		return ct.TYPE_ERROR
	}
	if c.resolving_type_alias_depth > 0 {
		obj_id, err := ct.make_object_type(&c.store, {.Anonymous, .Base_Types_Resolved})
		if err != nil {
			return ct.TYPE_ERROR
		}
		obj := ct.store_object(&c.store, obj_id)
		obj.decl = binder.Node_Ref{file = file_id, node = n.id}
		obj.this_type = c.cur_this_type
		_, _ = append(&c.pending_deferred_types, Pending_Deferred_Type{
			type_id   = obj_id,
			file_id   = file_id,
			node      = n.id,
			kind      = .Constructor_Type,
			this_type = c.cur_this_type,
		})
		return obj_id
	}
	sig_id := _build_signature_from_parts(
		c,
		file_id,
		n.id,
		n.type_parameters,
		nil,
		n.params,
		n.return_type,
		false,
		n.is_abstract,
		true,
	)
	obj_id, err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	if err != nil {
		return ct.TYPE_ERROR
	}
	obj := ct.store_object(&c.store, obj_id)
	obj.decl = binder.Node_Ref{file = file_id, node = n.id}
	single_sig := [1]ct.Sig_Id{sig_id}
	_ = ct.object_freeze_members(&c.store, obj_id, nil, nil, single_sig[:], nil, nil)
	return obj_id
}

@(private = "package", require_results)
_build_signature_from_parts :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	decl_node: syntax.Node_Id,
	type_params_decl: ^ast.Ts_Type_Parameter_Declaration,
	this_param: ^ast.Ts_This_Parameter,
	formal_params: ^ast.Formal_Parameters,
	return_type_ann: ast.Ts_Type,
	is_method: bool,
	is_abstract: bool,
	is_bodyless_sig: bool = false,
) -> ct.Sig_Id {
	tp_lazy_mark := _lazy_lib_tp_mark(c)
	defer _lazy_lib_tp_restore(c, tp_lazy_mark)

	tp_stack: [8]ct.Type_Id = ---
	tparams, tp_heap := _resolve_type_param_list_buf(c, file_id, type_params_decl, tp_stack[:])
	defer if tp_heap {
		delete(tparams, c.heap_alloc)
	}

	this_t := ct.TYPE_NONE
	if this_param != nil && this_param.type_annotation != nil {
		this_t = get_type_from_type_annotation(c, file_id, this_param.type_annotation)
	}

	total_params := 0
	if formal_params != nil {
		total_params = len(formal_params.items) + (1 if formal_params.rest != nil else 0)
	}
	params_stack: [8]ct.Param_Info = ---
	params_slice, params_heap := _stack_or_heap_alloc(ct.Param_Info, params_stack[:], total_params, c.heap_alloc)
	defer if params_heap {
		delete(params_slice, c.heap_alloc)
	}
	params_len := 0
	min_args: u32 = 0
	has_rest := false

	has_lit_param := false

	if formal_params != nil {
		for &p in formal_params.items {
			if !has_lit_param && p.type_annotation != nil {
				if _, is_lit := p.type_annotation.(^ast.Ts_Literal_Type); is_lit {
					has_lit_param = true
				}
			}
			is_opt := (.Optional in p.flags) || (p.initializer != nil)
			if !is_opt {
				min_args += 1
			}
			pt := get_type_from_type_annotation(c, file_id, p.type_annotation)
			if pt == ct.TYPE_NONE {
				init_t := ct.TYPE_NONE
				if p.initializer != nil {
					init_t = widen_fresh_type(c, check_expr(c, file_id, p.initializer))
				}
				if p.pattern != nil {
					#partial switch _ in p.pattern {
					case ^ast.Array_Pattern, ^ast.Object_Pattern:
						pt = get_type_from_binding_pattern(c, file_id, p.pattern, init_t)
					}
				}
				if pt == ct.TYPE_NONE {
					pt = init_t if init_t != ct.TYPE_NONE else ct.TYPE_ANY
				}
			}
			pname := str.ATOM_NONE
			if bi, ok := p.pattern.(^ast.Binding_Ident); ok && bi != nil {
				pname = intern_str(c, bi.name)
			}
			if params_len < len(params_slice) {
				params_slice[params_len] = ct.Param_Info{
					name        = pname,
					type_id     = pt,
					symbol      = _node_symbol(c, file_id, p.id),
					is_optional = is_opt,
					is_rest     = false,
				}
				params_len += 1
			}
		}
		if formal_params.rest != nil {
			has_rest = true
			rt := get_type_from_type_annotation(c, file_id, formal_params.rest.type_annotation)
			if rt == ct.TYPE_NONE && formal_params.rest.rest != nil && formal_params.rest.rest.argument != nil {
				#partial switch _ in formal_params.rest.rest.argument {
				case ^ast.Array_Pattern, ^ast.Object_Pattern:
					rt = get_type_from_binding_pattern(c, file_id, formal_params.rest.rest.argument)
				}
			}
			if rt == ct.TYPE_NONE {
				rt = make_array_type(c, ct.TYPE_ANY, false)
			}
			rname := str.ATOM_NONE
			if formal_params.rest.rest != nil {
				if bi, ok := formal_params.rest.rest.argument.(^ast.Binding_Ident); ok && bi != nil {
					rname = intern_str(c, bi.name)
				}
			}
			if params_len < len(params_slice) {
				params_slice[params_len] = ct.Param_Info{
					name        = rname,
					type_id     = rt,
					symbol      = _node_symbol(c, file_id, formal_params.rest.id),
					is_optional = false,
					is_rest     = true,
				}
				params_len += 1
			}
		}
	}

	if is_bodyless_sig {
		_check_bodyless_sig_binding_pattern_renames(c, file_id, formal_params, return_type_ann)
	}

	params_view := params_slice[:params_len]
	ret_t := ct.TYPE_ANY
	pred: ct.Type_Predicate_Info
	if return_type_ann != nil {
		if tp, is_pred := return_type_ann.(^ast.Ts_Type_Predicate); is_pred && tp != nil {
			ret_t = ct.TYPE_VOID if tp.asserts else ct.TYPE_BOOLEAN
			pred = _build_type_predicate(c, file_id, tp, params_view)
		} else {
			ret_t = get_type_from_type_annotation(c, file_id, return_type_ann)
		}
	}

	sig_id, _ := ct.store_add_signature(&c.store, ct.Signature{
		type_params         = tparams,
		params              = params_view,
		decl                = binder.Node_Ref{file = file_id, node = decl_node},
		predicate           = pred,
		this_param          = this_t,
		return_type         = ret_t,
		min_arg_count       = min_args,
		has_rest            = has_rest,
		is_abstract         = is_abstract,
		is_method           = is_method,
		literal_param_state = .True if has_lit_param else .False,
	})
	return sig_id
}

@(private = "file", require_results)
_build_type_predicate :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	tp: ^ast.Ts_Type_Predicate,
	params: []ct.Param_Info,
) -> ct.Type_Predicate_Info {
	info: ct.Type_Predicate_Info
	info.param_index = -1
	if tp.type_annotation != nil {
		info.type_id = get_type_from_type_annotation(c, file_id, tp.type_annotation)
	}
	switch pn in tp.parameter_name {
	case ^ast.Ts_This_Type:
		info.kind = .Asserts_This if tp.asserts else .This
	case ^ast.Ident_Name:
		info.kind = .Asserts_Identifier if tp.asserts else .Identifier
		if pn != nil {
			info.param_name = intern_str(c, pn.name)
			for p, idx in params {
				if p.name == info.param_name {
					info.param_index = i32(idx)
					break
				}
			}
		}
	}
	return info
}

// =============================================================================
// Type Parameter Helpers
// =============================================================================

// Register type parameter shells only (Pass 1) without resolving constraints/defaults yet.
@(private = "package", require_results)
_register_type_param_shells_buf :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	decl: ^ast.Ts_Type_Parameter_Declaration,
	stack_buf: []ct.Type_Id,
) -> (out: []ct.Type_Id, on_heap: bool) {
	if decl == nil || len(decl.params) == 0 {
		return nil, false
	}
	save_tp_diags := c.diags
	c.diags = _decl_diags_for_file(c, binder.Node_Ref{file = file_id, node = decl.id})
	defer c.diags = save_tp_diags

	out, on_heap = _stack_or_heap_alloc(ct.Type_Id, stack_buf, len(decl.params), c.heap_alloc)
	if len(out) != len(decl.params) {
		return nil, false
	}
	for &tp, i in decl.params {
		id, _ := _get_or_make_type_param_shell(c, file_id, &tp)
		out[i] = id
	}
	return out, on_heap
}

@(private = "package", require_results)
_resolve_type_param_list_buf :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	decl: ^ast.Ts_Type_Parameter_Declaration,
	stack_buf: []ct.Type_Id,
) -> (out: []ct.Type_Id, on_heap: bool) {
	if decl == nil || len(decl.params) == 0 {
		return nil, false
	}
	save_tp_diags := c.diags
	c.diags = _decl_diags_for_file(c, binder.Node_Ref{file = file_id, node = decl.id})
	defer c.diags = save_tp_diags

	out, on_heap = _stack_or_heap_alloc(ct.Type_Id, stack_buf, len(decl.params), c.heap_alloc)
	if len(out) != len(decl.params) {
		return nil, false
	}
	// First pass: register all type parameter shells so forward/mutual references (`<T, U extends T>`) resolve!
	any_created := false
	lazy_active := _lazy_lib_is_active(c, file_id)
	for &tp, i in decl.params {
		id, created := _get_or_make_type_param_shell(c, file_id, &tp)
		out[i] = id
		if created {
			any_created = true
		}
		if lazy_active && tp.id == syntax.NODE_ID_NONE && tp.name != nil {
			_lazy_lib_push_type_param(c, tp.name.name, id)
		}
	}
	if any_created && c.diags != nil && len(decl.params) >= 2 {
		for i in 1 ..< len(decl.params) {
			ni := decl.params[i].name
			if ni == nil || ni.name == "" {
				continue
			}
			for j in 0 ..< i {
				nj := decl.params[j].name
				if nj != nil && nj.name == ni.name {
					emit_diag(c, file_id, ni.span, diag.DIAG_T_DUPLICATE_IDENTIFIER, "duplicate_type_param", "", ni.name)
					break
				}
			}
		}
	}
	if c.resolving_type_alias_depth > 0 && _tp_decl_refs_resolving_alias(c, file_id, decl) {
		_, _ = append(&c.pending_deferred_types, Pending_Deferred_Type{
			type_id   = ct.TYPE_NONE,
			file_id   = file_id,
			node      = decl.id,
			kind      = .Object_Type_Param_Bounds,
			this_type = c.cur_this_type,
		})
		return out, on_heap
	}
	// Second pass: resolve constraints & defaults, tracking newly resolved bounds to validate once.
	con_stack: [8]bool
	def_stack: [8]bool
	just_resolved_con: []bool
	just_resolved_def: []bool
	def_heap := false
	if len(decl.params) <= len(def_stack) {
		just_resolved_con = con_stack[:len(decl.params)]
		just_resolved_def = def_stack[:len(decl.params)]
	} else {
		just_resolved_con, _ = make([]bool, len(decl.params), c.heap_alloc)
		just_resolved_def, _ = make([]bool, len(decl.params), c.heap_alloc)
		def_heap = true
	}
	defer if def_heap {
		delete(just_resolved_con, c.heap_alloc)
		delete(just_resolved_def, c.heap_alloc)
	}

	// Defer type-argument constraint checks while resolving type-parameter bounds so self-referential
	// constraints (e.g. `Fetcher extends ResourceFetcher<Source, Awaited<ReturnType<Fetcher>>>`)
	// see `Fetcher`'s own populated constraint before verifying `ReturnType<Fetcher>`!
	c.members_resolving_depth += 1

	// Resolve constraints in topological order when 2+ params have constraints so forward
	// references like `<T extends Record<K, number>, K extends string>` see `K`'s constraint
	// before checking `Record<K, number>`!
	if len(decl.params) >= 2 {
		con_count := 0
		for &tp in decl.params {
			if tp.constraint != nil {
				con_count += 1
			}
		}
		if con_count >= 2 {
			resolved_stack: [16]bool
			resolved_con: []bool
			res_heap := false
			if len(decl.params) <= len(resolved_stack) {
				resolved_con = resolved_stack[:len(decl.params)]
			} else {
				resolved_con, _ = make([]bool, len(decl.params), c.heap_alloc)
				res_heap = true
			}
			defer if res_heap {
				delete(resolved_con, c.heap_alloc)
			}
			for &tp, i in decl.params {
				if out[i] == ct.TYPE_ERROR || tp.constraint == nil {
					resolved_con[i] = true
				}
			}
			for _ in 0 ..< len(decl.params) {
				progressed := false
				for &tp, i in decl.params {
					if resolved_con[i] {
						continue
					}
					if !_type_node_refs_unresolved_tparam(tp.constraint, decl.params, resolved_con, i, 0) {
						c_res, _ := _resolve_type_param_bounds(c, file_id, &tp, out[i], true, false)
						just_resolved_con[i] = c_res
						resolved_con[i] = true
						progressed = true
					}
				}
				if !progressed {
					break
				}
			}
			for &tp, i in decl.params {
				if out[i] == ct.TYPE_ERROR || resolved_con[i] {
					continue
				}
				c_res, _ := _resolve_type_param_bounds(c, file_id, &tp, out[i], true, false)
				just_resolved_con[i] = just_resolved_con[i] || c_res
			}
			for &tp, i in decl.params {
				if out[i] == ct.TYPE_ERROR || tp.default_type == nil {
					continue
				}
				_, d_res := _resolve_type_param_bounds(c, file_id, &tp, out[i], false, true)
				just_resolved_def[i] = just_resolved_def[i] || d_res
			}
		} else {
			for &tp, i in decl.params {
				if out[i] == ct.TYPE_ERROR {
					continue
				}
				just_resolved_con[i], _ = _resolve_type_param_bounds(c, file_id, &tp, out[i], true, false)
			}
			for &tp, i in decl.params {
				if out[i] == ct.TYPE_ERROR || tp.default_type == nil {
					continue
				}
				_, just_resolved_def[i] = _resolve_type_param_bounds(c, file_id, &tp, out[i], false, true)
			}
		}
	} else {
		for &tp, i in decl.params {
			if out[i] == ct.TYPE_ERROR {
				continue
			}
			just_resolved_con[i], just_resolved_def[i] = _resolve_type_param_bounds(c, file_id, &tp, out[i])
		}
	}

	c.members_resolving_depth -= 1
	if _can_drain_pending_constraint_checks(c) {
		_drain_pending_constraint_checks(c)
	}

	// Third pass: detect direct/indirect circular type-parameter constraints (`T extends T`, `T extends U, U extends T` -> TS2313)
	// without false-positiving on valid F-bounded polymorphism (`T extends Comparable<T>`).
	if c.diags != nil {
		for &tp, i in decl.params {
			if !just_resolved_con[i] || tp.constraint == nil || out[i] == ct.TYPE_ERROR {
				continue
			}
			if _has_circular_type_param_constraint(c, out[i]) {
				tp_name := tp.name.name if tp.name != nil else ""
				emit_diag(c, file_id, tp.span, diag.DIAG_T_CIRCULAR_TYPE, "circular_type_param_constraint", "", tp_name)
			}
		}
	}

	// Fourth pass: verify TS2344 (`default_type` must satisfy `constraint`) once all constraints are populated.
	// Defer inside speculative probes / re-entrant evaluation so `_decl_diags_for_file` never triggers
	// full synchronous constraint relation inside conditional/relater probes.
	// Skip cross-file declaration-site checks when lazily resolving another file (`file_id != c.cur_file`)
	// to prevent thread-order-dependent diagnostics during cyclic member resolution; the owning file
	// validates its declarations authoritatively when checked as `c.cur_file`.
	if c.diags != nil && (c.cur_file == binder.FILE_ID_NONE || file_id == c.cur_file) {
		defer_default_check := c.eval_depth > 0 ||
			c.relater.call_depth > 0 ||
			save_tp_diags == nil ||
			c.members_resolving_depth > 0 ||
			c.resolving_type_alias_depth > 0 ||
			len(c.pending_heritage_merges) > 0
		to_decl_diags := c.has_decl_diags && c.diags == &c.decl_diags
		for &tp, i in decl.params {
			if !just_resolved_def[i] || tp.constraint == nil || tp.default_type == nil || out[i] == ct.TYPE_ERROR {
				continue
			}
			if defer_default_check {
				_queue_type_param_default_constraint(c, file_id, &tp, out[i], to_decl_diags)
			} else {
				_check_type_param_default_constraint(c, file_id, &tp, out[i])
			}
		}
	}
	return out, on_heap
}

@(private = "package", require_results)
_resolve_type_param_list :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	decl: ^ast.Ts_Type_Parameter_Declaration,
) -> []ct.Type_Id {
	out, _ := _resolve_type_param_list_buf(c, file_id, decl, nil)
	return out
}

@(private = "package", require_results)
_get_or_make_type_param :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	tp: ^ast.Ts_Type_Parameter,
) -> ct.Type_Id {
	id, _ := _get_or_make_type_param_shell(c, file_id, tp)
	c.members_resolving_depth += 1
	just_con, just_def := _resolve_type_param_bounds(c, file_id, tp, id)
	c.members_resolving_depth -= 1
	if _can_drain_pending_constraint_checks(c) {
		_drain_pending_constraint_checks(c)
	}
	if just_con && c.diags != nil && tp.constraint != nil && _has_circular_type_param_constraint(c, id) {
		tp_name := tp.name.name if tp.name != nil else ""
		emit_diag(c, file_id, tp.span, diag.DIAG_T_CIRCULAR_TYPE, "circular_type_param_constraint", "", tp_name)
	}
	if just_def && c.diags != nil && (c.cur_file == binder.FILE_ID_NONE || file_id == c.cur_file) && tp.constraint != nil && tp.default_type != nil {
		if c.eval_depth > 0 ||
			c.relater.call_depth > 0 ||
			c.members_resolving_depth > 0 ||
			c.resolving_type_alias_depth > 0 ||
			len(c.pending_heritage_merges) > 0 {
			_queue_type_param_default_constraint(c, file_id, tp, id, c.has_decl_diags && c.diags == &c.decl_diags)
		} else {
			_check_type_param_default_constraint(c, file_id, tp, id)
		}
	}
	return id
}

@(private = "file")
_queue_type_param_default_constraint :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	tp: ^ast.Ts_Type_Parameter,
	tp_id: ct.Type_Id,
	to_decl_diags: bool,
) {
	data := ct.store_type_param(&c.store, tp_id)
	if data == nil {
		return
	}
	con := data.constraint
	def := data.default_type
	if con == ct.TYPE_NONE || def == ct.TYPE_NONE || con == ct.TYPE_ERROR || def == ct.TYPE_ERROR || con == def {
		return
	}
	con_m := ct.MAPPER_ID_NONE
	if could_contain_type_variables(c, con) {
		con_m, _ = ct.make_simple_mapper(&c.store, tp_id, def)
	}
	_, _ = append(&c.pending_constraint_checks, Pending_Constraint_Check{
		file_id        = file_id,
		span           = ast.ts_type_span(tp.default_type),
		arg            = def,
		constraint     = ct.TYPE_NONE,
		raw_constraint = con,
		mapper         = con_m,
		to_decl_diags  = to_decl_diags,
	})
}

@(private = "package")
_check_type_param_default_constraint :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	tp: ^ast.Ts_Type_Parameter,
	tp_id: ct.Type_Id,
) {
	data := ct.store_type_param(&c.store, tp_id)
	if data == nil {
		return
	}
	con := data.constraint
	def := data.default_type
	if con == ct.TYPE_NONE || def == ct.TYPE_NONE || con == ct.TYPE_ERROR || def == ct.TYPE_ERROR || con == def {
		return
	}
	check_con := con
	if could_contain_type_variables(c, con) {
		if m, m_err := ct.make_simple_mapper(&c.store, tp_id, def); m_err == nil && m != ct.MAPPER_ID_NONE {
			check_con = instantiate_type(c, con, m)
		}
	}
	check_con = get_type_with_this_argument(c, check_con, def)
	if !is_type_assignable_to(c, def, check_con) {
		emit_assign_error(c, file_id, ast.ts_type_span(tp.default_type), diag.DIAG_T_TYPE_ARG_CONSTRAINT, def, check_con, "type_arg_constraint")
	}
}

@(private = "package", require_results)
_get_or_make_type_param_shell :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	tp: ^ast.Ts_Type_Parameter,
) -> (ct.Type_Id, bool) {
	sym_id := _node_symbol(c, file_id, tp.id)
	if sym_id != binder.SYMBOL_ID_NONE && int(sym_id) < len(c.declared_types) {
		if existing := c.declared_types[sym_id]; existing != ct.TYPE_NONE {
			return existing, false
		}
	}
	name := str.ATOM_NONE
	if tp.name != nil {
		name = intern_str(c, tp.name.name)
	}
	_register_symbol_display_name(c, sym_id)
	tp_decl_ref := binder.Node_Ref{file = file_id, node = tp.id}
	id, _ := ct.make_type_param(&c.store, sym_id, name, ct.TYPE_NONE, ct.TYPE_NONE, false, .Const in tp.flags, tp_decl_ref, tp.default_type != nil)
	if sym_id != binder.SYMBOL_ID_NONE && int(sym_id) < len(c.declared_types) {
		c.declared_types[sym_id] = id
	}
	return id, true
}

@(require_results)
get_type_param_default :: proc(c: ^Checker, tp_id: ct.Type_Id) -> ct.Type_Id {
	tp := ct.store_type_param(&c.store, tp_id)
	if tp == nil {
		return ct.TYPE_NONE
	}
	if tp.default_type != ct.TYPE_NONE {
		return tp.default_type
	}
	if tp.has_default && _has_real_decl(tp.decl) {
		decl_ref := tp.decl
		if f := binder.get_file(c.pb, decl_ref.file); f != nil && int(decl_ref.node) < len(f.nodes) {
			if tp_ast, ok := f.nodes[decl_ref.node].(^ast.Ts_Type_Parameter); ok && tp_ast != nil && tp_ast.default_type != nil {
				save_diags := c.diags
				c.diags = _decl_diags_for_file(c, decl_ref)
				defer c.diags = save_diags
				// Guard against self-recursion while resolving the default.
				tp.default_type = ct.TYPE_ANY
				def := get_type_from_type_node(c, decl_ref.file, tp_ast.default_type)
				if d := ct.store_type_param(&c.store, tp_id); d != nil {
					d.default_type = def
					// Validate TS2344 (`default_type` vs `constraint`) consistently whether
					// the default was resolved lazily here or eagerly in `_resolve_type_param_list_buf`.
					if c.diags != nil && (c.cur_file == binder.FILE_ID_NONE || decl_ref.file == c.cur_file) && tp_ast.constraint != nil && def != ct.TYPE_NONE && def != ct.TYPE_ERROR {
						if d.constraint == ct.TYPE_NONE {
							_, _ = _resolve_type_param_bounds(c, decl_ref.file, tp_ast, tp_id, true, false)
						}
						if d2 := ct.store_type_param(&c.store, tp_id); d2 != nil && d2.constraint != ct.TYPE_NONE && d2.constraint != ct.TYPE_ERROR && d2.constraint != def {
							if c.members_resolving_depth > 0 ||
								c.resolving_type_alias_depth > 0 ||
								len(c.pending_heritage_merges) > 0 ||
								c.eval_depth > 0 ||
								c.relater.call_depth > 0 ||
								save_diags == nil {
								_queue_type_param_default_constraint(c, decl_ref.file, tp_ast, tp_id, c.has_decl_diags && c.diags == &c.decl_diags)
							} else {
								_check_type_param_default_constraint(c, decl_ref.file, tp_ast, tp_id)
							}
						}
					}
				}
				return def
			}
		}
	}
	if tp.target != ct.TYPE_NONE && tp.mapper != ct.MAPPER_ID_NONE {
		target := tp.target
		mapper := tp.mapper
		tp.default_type = ct.TYPE_ANY
		target_def := get_type_param_default(c, target)
		if target_def != ct.TYPE_NONE {
			inst := instantiate_type(c, target_def, mapper)
			if d := ct.store_type_param(&c.store, tp_id); d != nil {
				d.default_type = inst
			}
			return inst
		}
		if d := ct.store_type_param(&c.store, tp_id); d != nil {
			d.default_type = ct.TYPE_NONE
		}
	}
	return ct.TYPE_NONE
}

@(private = "package")
_resolve_type_param_bounds :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	tp: ^ast.Ts_Type_Parameter,
	tp_id: ct.Type_Id,
	resolve_con: bool = true,
	resolve_def: bool = true,
) -> (just_resolved_con: bool, just_resolved_def: bool) {
	data := ct.store_type_param(&c.store, tp_id)
	if data == nil {
		return false, false
	}
	save_tp_diags := c.diags
	c.diags = _decl_diags_for_file(c, binder.Node_Ref{file = file_id, node = tp.id})
	defer c.diags = save_tp_diags
	// Resolving type-parameter bounds must never bake an outer conditional branch's
	// flow-narrowing `Substitution` permanently into `Type_Param_Data.constraint`.
	saved_cond_flow_len := c.cond_flow_active_len
	saved_cond_flow_contra := c.cond_flow_contravariant
	c.cond_flow_active_len = 0
	c.cond_flow_contravariant = false
	defer {
		c.cond_flow_active_len = saved_cond_flow_len
		c.cond_flow_contravariant = saved_cond_flow_contra
	}
	if resolve_con && tp.constraint != nil && data.constraint == ct.TYPE_NONE {
		// Guard against self-referential constraints (e.g. `U extends Loop<T, U>`,
		// `T extends { x: Map<T["x"]> }`) so re-entrant resolution breaks cleanly
		// without hitting `MAX_EVAL_DEPTH` or emitting false `T3142 invalid_index_access`.
		data.constraint = ct.TYPE_ANY
		con := get_type_from_type_node(c, file_id, tp.constraint)
		if d := ct.store_type_param(&c.store, tp_id); d != nil {
			d.constraint = con
			just_resolved_con = true
		}
	}
	if resolve_def && tp.default_type != nil && ct.store_type_param(&c.store, tp_id).default_type == ct.TYPE_NONE {
		if d_pre := ct.store_type_param(&c.store, tp_id); d_pre != nil {
			d_pre.default_type = ct.TYPE_ANY
		}
		def := get_type_from_type_node(c, file_id, tp.default_type)
		if d := ct.store_type_param(&c.store, tp_id); d != nil {
			d.default_type = def
			just_resolved_def = true
		}
	}
	return just_resolved_con, just_resolved_def
}

@(require_results)
get_type_param_constraint :: proc(c: ^Checker, tp_id: ct.Type_Id) -> ct.Type_Id {
	tp := ct.store_type_param(&c.store, tp_id)
	if tp == nil {
		return ct.TYPE_NONE
	}
	if tp.constraint != ct.TYPE_NONE {
		return tp.constraint
	}
	if tp.target != ct.TYPE_NONE && tp.mapper != ct.MAPPER_ID_NONE {
		target := tp.target
		mapper := tp.mapper
		// Re-entrancy cycle sentinel: prevents self-referential cloned signature type params
		// (`<T extends Foo<T>>`) from infinitely recursing through `target -> mapper -> tp_id`.
		tp.constraint = ct.TYPE_UNKNOWN
		target_con := get_type_param_constraint(c, target)
		if target_con != ct.TYPE_NONE {
			inst := instantiate_type(c, target_con, mapper)
			if d := ct.store_type_param(&c.store, tp_id); d != nil {
				d.constraint = inst
			}
			return inst
		}
		if d := ct.store_type_param(&c.store, tp_id); d != nil {
			d.constraint = ct.TYPE_NONE
			d.target = ct.TYPE_NONE
		}
	}
	return ct.TYPE_NONE
}

@(require_results)
get_base_constraint_type :: proc(c: ^Checker, id: ct.Type_Id) -> ct.Type_Id {
	hit_cutoff := false
	return _get_base_constraint_type_depth(c, id, 0, &hit_cutoff)
}

@(private = "package", require_results)
_get_base_constraint_type_depth :: proc(c: ^Checker, id: ct.Type_Id, depth: int, hit_cutoff: ^bool) -> ct.Type_Id {
	if id == ct.TYPE_NONE {
		return id
	}
	if depth >= 8 {
		c.base_constraint_cycle_epoch += 1
		if hit_cutoff != nil {
			hit_cutoff^ = true
		}
		return id
	}
	kind := ct.store_kind(&c.store, id)
	#partial switch kind {
	case .Object, .Intrinsic, .Literal, .Unique_Symbol, .Tuple:
		return id
	}

	can_memo := false
	#partial switch kind {
	case .Substitution, .Union, .Intersection, .Index:
		can_memo = true
	case .Type_Parameter:
		if tpd := ct.store_type_param(&c.store, id); tpd != nil {
			if tpd.constraint == ct.TYPE_NONE && tpd.target == ct.TYPE_NONE {
				return ct.TYPE_UNKNOWN
			}
			can_memo = true
		} else {
			return ct.TYPE_UNKNOWN
		}
	}

	if can_memo {
		if cached, hit := _steady_type_map_get(&c.base_constraint_memo, id); hit {
			return cached
		}
		for i in 0 ..< c.base_constraint_active_len {
			if c.base_constraint_active[i] == id {
				c.base_constraint_cycle_epoch += 1
				if hit_cutoff != nil {
					hit_cutoff^ = true
				}
				return id
			}
		}
		if c.base_constraint_active_len >= len(c.base_constraint_active) {
			c.base_constraint_cycle_epoch += 1
			if hit_cutoff != nil {
				hit_cutoff^ = true
			}
			return id
		}
		c.base_constraint_active[c.base_constraint_active_len] = id
		c.base_constraint_active_len += 1
	}
	defer if can_memo {
		c.base_constraint_active_len -= 1
	}

	hits_before := c.instantiation_limit_hits
	circ_before := c.circular_alias_hits
	cycle_before := c.base_constraint_cycle_epoch
	local_cutoff := false
	res := id

	#partial switch kind {
	case .Type_Parameter:
		if con := get_type_param_constraint(c, id); con != ct.TYPE_NONE && con != id {
			next := _get_base_constraint_type_depth(c, con, depth + 1, &local_cutoff)
			res = next if next != ct.TYPE_NONE else con
		} else {
			res = ct.TYPE_UNKNOWN
		}
	case .Substitution:
		if sub := ct.store_substitution(&c.store, id); sub != nil {
			sub_base := sub.base_type
			sub_con := sub.constraint
			sub_no_infer := sub.is_no_infer
			base_c := _get_base_constraint_type_depth(c, sub_base, depth + 1, &local_cutoff)
			if !sub_no_infer && sub_con != ct.TYPE_NONE && sub_con != ct.TYPE_UNKNOWN && sub_con != id {
				con_c := _get_base_constraint_type_depth(c, sub_con, depth + 1, &local_cutoff)
				if base_c == ct.TYPE_NONE || base_c == ct.TYPE_UNKNOWN ||
					(base_c == ct.TYPE_ANY && con_c != ct.TYPE_NONE && con_c != ct.TYPE_UNKNOWN && con_c != ct.TYPE_ANY) ||
					(base_c == sub_base && ct.store_kind(&c.store, sub_base) == .Type_Parameter) {
					res = con_c
				} else if con_c == ct.TYPE_NONE || con_c == ct.TYPE_UNKNOWN {
					res = base_c
				} else if is_type_assignable_to(c, base_c, con_c) {
					res = base_c
				} else if is_type_assignable_to(c, con_c, base_c) {
					res = con_c
				} else {
					res, _ = ct.make_intersection2(&c.store, base_c, con_c)
				}
			} else {
				res = base_c
			}
		}
	case .Index:
		if idx := ct.store_index_type(&c.store, id); idx != nil {
			idx_target := idx.target
			tk := ct.store_kind(&c.store, idx_target)
			if tk == .Mapped {
				if remapped_con := get_index_of_remapped_mapped_constraint(c, idx_target); remapped_con != ct.TYPE_NONE && remapped_con != id {
					res = remapped_con
				}
			} else if tk == .Indexed_Access || tk == .Substitution {
				// Pure template-literal index-signature target (e.g. `SubSchema[P]` constrained to
				// `{ [Method: `$${Lowercase<string>}`]: Endpoint }`): expose the template key constraint
				// so nested homomorphic mapped types (`{ [M in keyof SubSchema[P]]: ... }`) satisfy template indexers.
				base_tgt := _get_base_constraint_type_depth(c, idx_target, depth + 1, &local_cutoff)
				if base_tgt != idx_target && base_tgt != ct.TYPE_NONE && ct.store_kind(&c.store, base_tgt) == .Object {
					ensure_object_members_resolved(c, base_tgt)
					if bobj := ct.store_object(&c.store, base_tgt); bobj != nil &&
						len(ct.object_props(&c.store, bobj)) == 0 {
						bidxs := ct.object_index_infos(&c.store, bobj)
						if len(bidxs) == 1 && ct.store_kind(&c.store, bidxs[0].key_type) == .Template_Literal {
							res = bidxs[0].key_type
						}
					}
				}
			}
		}
	case .String_Mapping:
		if base_sm := get_string_mapping_base_constraint(c, id); base_sm != id && base_sm != ct.TYPE_NONE {
			res = base_sm
		}
	case .Template_Literal:
		if base_tpl := get_template_literal_base_constraint(c, id); base_tpl != id && base_tpl != ct.TYPE_NONE {
			res = base_tpl
		}
	case .Indexed_Access:
		if base_ia := get_indexed_access_base_constraint(c, id); base_ia != id && base_ia != ct.TYPE_NONE {
			next := _get_base_constraint_type_depth(c, base_ia, depth + 1, &local_cutoff)
			res = next if next != ct.TYPE_NONE else base_ia
		}
	case .Union:
		if u := ct.store_union(&c.store, id); u != nil && len(u.types) > 0 {
			m_stack: [16]ct.Type_Id = ---
			members, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
			if len(members) == len(u.types) {
				defer if m_heap {
					delete(members, c.heap_alloc)
				}
				changed := false
				for m, i in members {
					bm := _get_base_constraint_type_depth(c, m, depth + 1, &local_cutoff)
					if bm != m && bm != ct.TYPE_NONE {
						members[i] = bm
						changed = true
					}
				}
				if changed {
					if u_res, err := ct.make_union(&c.store, members); err == nil && u_res != ct.TYPE_NONE {
						res = u_res
					}
				}
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, id); inter != nil && len(inter.types) > 0 {
			m_stack: [16]ct.Type_Id = ---
			members, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
			if len(members) == len(inter.types) {
				defer if m_heap {
					delete(members, c.heap_alloc)
				}
				changed := false
				for m, i in members {
					bm := _get_base_constraint_type_depth(c, m, depth + 1, &local_cutoff)
					if bm != m && bm != ct.TYPE_NONE {
						members[i] = bm
						changed = true
					}
				}
				if changed {
					if inter_res, err := ct.make_intersection(&c.store, members); err == nil && inter_res != ct.TYPE_NONE {
						if ct.store_kind(&c.store, inter_res) == .Intersection {
							res = make_reduced_intersection(c, members)
						} else {
							res = inter_res
						}
					}
				}
			}
		}
	case .Conditional:
		base_c := get_conditional_base_constraint(c, id)
		if base_c != id && base_c != ct.TYPE_NONE {
			if ct.store_kind(&c.store, base_c) == .Mapped {
				next := _get_base_constraint_type_depth(c, base_c, depth + 1, &local_cutoff)
				res = next if next != ct.TYPE_NONE else base_c
			} else {
				res = base_c
			}
		}
	case .Mapped:
		if resolved := resolve_mapped_type(c, id); resolved != id && resolved != ct.TYPE_NONE {
			res = resolved
		} else if base_m := get_mapped_base_constraint(c, id); base_m != id && base_m != ct.TYPE_NONE {
			res = base_m
		}
	}

	if local_cutoff || c.base_constraint_cycle_epoch != cycle_before {
		if hit_cutoff != nil {
			hit_cutoff^ = true
		}
	} else if can_memo && _can_steady_cache(c, hits_before) && c.circular_alias_hits == circ_before &&
		res != ct.TYPE_NONE && res != ct.TYPE_ERROR {
		_steady_type_map_put(&c.base_constraint_memo, id, res)
	}
	return res
}

// =============================================================================
// Shared AST Property Key & Node Symbol Helpers
// =============================================================================

@(private = "package")
UNIQUE_SYMBOL_KEY_PREFIX :: "\x00__sym#"

@(private = "package", require_results)
_unique_symbol_key_atom :: proc(c: ^Checker, sym_type: ct.Type_Id) -> str.Atom {
	buf: [32]u8 = ---
	copy(buf[:len(UNIQUE_SYMBOL_KEY_PREFIX)], UNIQUE_SYMBOL_KEY_PREFIX)
	num_str := strconv.write_uint(buf[len(UNIQUE_SYMBOL_KEY_PREFIX):], u64(sym_type), 10)
	key_str := string(buf[:len(UNIQUE_SYMBOL_KEY_PREFIX) + len(num_str)])
	return intern_str(c, key_str)
}

@(private = "package", require_results)
_is_unique_symbol_key_str :: #force_inline proc "contextless" (s: string) -> bool {
	return len(s) > len(UNIQUE_SYMBOL_KEY_PREFIX) &&
		s[0] == 0 &&
		s[:len(UNIQUE_SYMBOL_KEY_PREFIX)] == UNIQUE_SYMBOL_KEY_PREFIX
}

@(private = "package", require_results)
_unique_symbol_type_from_key_str :: proc "contextless" (s: string) -> (ct.Type_Id, bool) {
	if !_is_unique_symbol_key_str(s) {
		return ct.TYPE_NONE, false
	}
	rest := s[len(UNIQUE_SYMBOL_KEY_PREFIX):]
	val: u64 = 0
	for i in 0 ..< len(rest) {
		ch := rest[i]
		if ch < '0' || ch > '9' {
			return ct.TYPE_NONE, false
		}
		val = val * 10 + u64(ch - '0')
		if val > u64(max(u32)) {
			return ct.TYPE_NONE, false
		}
	}
	if val == 0 {
		return ct.TYPE_NONE, false
	}
	return ct.Type_Id(val), true
}

@(private = "package", require_results)
_is_numeric_property_key :: proc(
	c: ^Checker,
	key: ast.Property_Key,
	computed: bool,
	key_type: ct.Type_Id,
) -> bool {
	if !computed {
		if expr, ok := ast.property_key_as_expr(key); ok {
			_, is_num := expr.(^ast.Numeric_Literal)
			return is_num
		}
		return false
	}
	if key_type != ct.TYPE_NONE {
		if lit := ct.store_literal(&c.store, key_type); lit != nil && lit.kind == .Number {
			return true
		}
	}
	return false
}

@(private = "package", require_results)
_property_key_atom :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	key: ast.Property_Key,
	computed: bool,
) -> (str.Atom, bool) {
	atom, is_named, _ := _property_key_atom_or_type(c, file_id, key, computed)
	return atom, is_named
}

@(private = "package", require_results)
_property_key_atom_or_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	key: ast.Property_Key,
	computed: bool,
) -> (atom: str.Atom, is_named: bool, key_type: ct.Type_Id) {
	if k, is_id := key.(^ast.Ident_Name); is_id {
		if k != nil {
			return intern_str(c, k.name), true, ct.TYPE_NONE
		}
		return str.ATOM_NONE, false, ct.TYPE_NONE
	}
	if k, is_priv := key.(^ast.Private_Ident); is_priv {
		if k != nil {
			b, err := strings.builder_make(0, len(k.name) + 1, arena.allocator(&c.arena))
			if err == nil {
				strings.write_byte(&b, '#')
				strings.write_string(&b, k.name)
				return intern_str(c, strings.to_string(b)), true, ct.TYPE_NONE
			}
			return intern_str(c, k.name), true, ct.TYPE_NONE
		}
		return str.ATOM_NONE, false, ct.TYPE_NONE
	}
	if expr, ok := ast.property_key_as_expr(key); ok {
		if !computed {
			#partial switch e in expr {
			case ^ast.String_Literal:
				if e != nil {
					return intern_str(c, string(e.value)), true, ct.TYPE_NONE
				}
			case ^ast.Numeric_Literal:
				if e != nil {
					return _canonical_numeric_prop_atom(c, e.value, e.raw), true, ct.TYPE_NONE
				}
			case ^ast.Ident_Ref:
				if e != nil {
					return intern_str(c, e.name), true, ct.TYPE_NONE
				}
			}
		} else {
			// In type-level computed property keys (`Ts_Property_Signature` / `Ts_Method_Signature`),
			// a `unique symbol` imported via `import type tag` OR accessed through a type-only
			// namespace/object import (`import type * as symbols; [symbols.override]: ...`) is valid
			// in type position and must NOT emit `T3119 type_only_import_as_value`!
			kt := ct.TYPE_NONE
			handled_type_only_sym := false
			key_node_id := syntax.NODE_ID_NONE
			#partial switch ke in expr {
			case ^ast.Ident_Ref:
				if ke != nil {
					key_node_id = ke.id
				}
			case ^ast.Static_Member_Expr:
				if ke != nil {
					key_node_id = ke.id
				}
			}
			if f := binder.get_file(c.pb, file_id); f != nil && key_node_id != syntax.NODE_ID_NONE && int(key_node_id) < len(f.parents) {
				par_id := f.parents[key_node_id]
				is_type_sig_key := false
				if par_id != syntax.NODE_ID_NONE && int(par_id) < len(f.nodes) {
					#partial switch _ in f.nodes[par_id] {
					case ^ast.Ts_Property_Signature, ^ast.Ts_Method_Signature:
						is_type_sig_key = true
					}
				}
				if is_type_sig_key {
					// Walk Static_Member_Expr chain down to root Ident_Ref (collecting member names in reverse).
					chain_names: [16]string
					chain_len := 0
					cur_e := expr
					root_ident: ^ast.Ident_Ref = nil
					for {
						if id_ref, is_id := cur_e.(^ast.Ident_Ref); is_id && id_ref != nil {
							root_ident = id_ref
							break
						}
						if sm, is_sm := cur_e.(^ast.Static_Member_Expr); is_sm && sm != nil && !sm.optional && len(sm.property.name) > 0 && chain_len < len(chain_names) {
							chain_names[chain_len] = sm.property.name
							chain_len += 1
							cur_e = sm.object
							continue
						}
						break
					}
					if root_ident != nil {
						if pb_atom, in_pb := lookup_pb_atom(c, root_ident.name); in_pb {
							if sym_id := binder.resolve_name(c.pb, file_id, _lazy_lib_resolve_context(c, file_id, root_ident.id), pb_atom, binder.SYMBOL_VALUE_MASK | {.Alias}); sym_id != binder.SYMBOL_ID_NONE {
								if sym := binder.get_symbol(c.pb, sym_id); sym != nil && (.Alias in sym.flags) && binder.symbol_is_type_only_alias(sym) {
									handled_type_only_sym = true
									cur_t := ct.TYPE_ANY
									if target_sym, alias_ok := _resolve_alias(c, sym_id); alias_ok {
										cur_t = get_type_of_symbol(c, target_sym)
									}
									for ci := chain_len - 1; ci >= 0; ci -= 1 {
										if cur_t == ct.TYPE_ANY || cur_t == ct.TYPE_ERROR {
											break
										}
										prop_atom := intern_str(c, chain_names[ci])
										if prop, found := get_property_of_type(c, cur_t, prop_atom); found {
											cur_t = prop.type_id
										} else {
											if c.diags != nil {
												emit_diag(c, file_id, ast.expr_span(expr), diag.DIAG_T_PROPERTY_NOT_EXIST, "property_not_exist", type_string(c, cur_t), chain_names[ci])
											}
											cur_t = ct.TYPE_ERROR
											break
										}
									}
									kt = cur_t
								}
							}
						}
					}
				}
			}
			// Evaluate computed key and validate TS2464 / TS1166 / TS1169 / TS1170 / TS2465 / TS2466 / TS2467.
			if !handled_type_only_sym {
				kt = check_expr(c, file_id, expr)
				if c.diags != nil {
					_validate_computed_property_key(c, file_id, expr, kt)
				}
			}
			if lit := ct.store_literal(&c.store, kt); lit != nil {
				if lit.kind == .String {
					return lit.str_atom, true, kt
				}
				if lit.kind == .Number {
					return _canonical_numeric_prop_atom(c, lit.num_val, lit.raw_text), true, kt
				}
			}
			if ct.store_kind(&c.store, kt) == .Unique_Symbol {
				return _unique_symbol_key_atom(c, kt), true, kt
			}
			return str.ATOM_NONE, false, kt
		}
	}
	return str.ATOM_NONE, false, ct.TYPE_NONE
}

// =============================================================================
// Type-Node Validation Helpers (TS2526, TS2313, Merged Export Type, Computed Keys)
// =============================================================================

@(private = "package", require_results)
_resolve_type_alias_target :: proc(c: ^Checker, sym_id: binder.Symbol_Id) -> binder.Symbol_Id {
	cur := binder.get_canonical_symbol(c.pb, sym_id)
	sym := binder.get_symbol(c.pb, cur)
	if sym == nil {
		return cur
	}
	// If the symbol itself already has a type meaning (e.g. `export type X` merged with `export * as X`), stop!
	if (sym.flags & binder.SYMBOL_TYPE_MASK) != {} {
		return cur
	}
	if .Alias not_in sym.flags {
		return cur
	}
	// Fast path: regular alias resolution lands on a symbol with a type meaning.
	resolved, r_ok := _resolve_alias(c, cur)
	if r_ok {
		r_can := binder.get_canonical_symbol(c.pb, resolved)
		if r_sym := binder.get_symbol(c.pb, r_can); r_sym != nil && (r_sym.flags & binder.SYMBOL_TYPE_MASK) != {} {
			return r_can
		}
	}
	// Slow path: step one alias hop at a time to stop at any intermediate merged `export type` + `export * as ns`!
	step := cur
	for _ in 0 ..< 16 {
		s := binder.get_symbol(c.pb, step)
		if s == nil {
			break
		}
		if (s.flags & binder.SYMBOL_TYPE_MASK) != {} {
			return step
		}
		if .Alias not_in s.flags {
			break
		}
		info := binder.symbol_alias_info(c.pb, s)
		if info == nil {
			break
		}
		if info.kind == .Named_Import || info.kind == .Re_Export {
			target_file, has_edge := binder.program_binder_get_module_edge(c.pb, info.file, info.specifier)
			if !has_edge {
				break
			}
			tf := binder.get_file(c.pb, target_file)
			if tf == nil || tf.module_symbol == binder.SYMBOL_ID_NONE {
				break
			}
			mod_sym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, tf.module_symbol))
			if mod_sym == nil || mod_sym.exports == binder.SYMBOL_TABLE_ID_NONE {
				break
			}
			next_sym, found := binder.symbol_table_pool_get(&c.pb.tables, mod_sym.exports, info.export_name)
			if !found {
				break
			}
			next_can := binder.get_canonical_symbol(c.pb, next_sym)
			if next_can == step {
				break
			}
			step = next_can
			continue
		}
		break
	}
	if r_ok {
		return binder.get_canonical_symbol(c.pb, resolved)
	}
	return cur
}

// Match tsgo `getThisType` / `GetThisContainer` (`checker.go:23022-23034`):
// polymorphic `this` type is valid ONLY inside a non-static member of a class or interface
// (and inside a constructor body, NOT constructor parameter types).
@(private = "file", require_results)
_is_valid_polymorphic_this_type_pos :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	node_id: syntax.Node_Id,
) -> bool {
	f := binder.get_file(c.pb, file_id)
	if f == nil || node_id == syntax.NODE_ID_NONE || int(node_id) >= len(f.parents) {
		return true
	}
	prev := node_id
	cur := f.parents[node_id]
	in_fn_body := false
	for _ in 0 ..< 128 {
		if cur == syntax.NODE_ID_NONE || int(cur) >= len(f.nodes) {
			return false
		}
		#partial switch n in f.nodes[cur] {
		case ^ast.Ts_Interface_Body:
			return true
		case ^ast.Method_Definition:
			if n == nil || (.Static in n.flags) {
				return false
			}
			if n.kind == .Constructor {
				return in_fn_body
			}
			return true
		case ^ast.Property_Definition:
			return n != nil && (.Static not_in n.flags)
		case ^ast.Accessor_Property:
			return n != nil && (.Static not_in n.flags)
		case ^ast.Static_Block:
			return false
		case ^ast.Ts_Index_Signature:
			if n != nil {
				parent_id := f.parents[cur]
				if parent_id != syntax.NODE_ID_NONE && int(parent_id) < len(f.nodes) {
					if _, in_cls_body := f.nodes[parent_id].(^ast.Class_Body); in_cls_body {
						return !n.static
					}
				}
			}
		case ^ast.Object_Method_Property:
			return false
		case ^ast.Function_Node:
			if n != nil {
				in_fn_body = n.body != nil && prev == n.body.id
				parent_id := f.parents[cur]
				if parent_id != syntax.NODE_ID_NONE && int(parent_id) < len(f.nodes) {
					if _, is_md := f.nodes[parent_id].(^ast.Method_Definition); is_md {
						prev = cur
						cur = parent_id
						continue
					}
				}
			}
			return false
		case ^ast.Class_Node, ^ast.Ts_Interface_Declaration, ^ast.Ts_Module_Declaration, ^ast.Program:
			return false
		}
		prev = cur
		cur = f.parents[cur]
	}
	return false
}

// Detect direct/indirect circular type-parameter constraints (`T extends T`, `T extends U, U extends T`,
// `T extends U | string, U extends T`) without false-positiving on F-bounded polymorphism (`T extends Comparable<T>`).
@(private = "file", require_results)
_has_circular_type_param_constraint :: proc(c: ^Checker, start_tp: ct.Type_Id) -> bool {
	visited: _Type_Visit_Set = ---
	visited.len = 0
	return _has_circular_tp_constraint_rec(c, start_tp, start_tp, &visited, 0)
}

@(private = "file", require_results)
_has_circular_tp_constraint_rec :: proc(
	c: ^Checker,
	start_tp: ct.Type_Id,
	cur: ct.Type_Id,
	visited: ^_Type_Visit_Set,
	depth: int,
) -> bool {
	if depth >= 32 {
		return false
	}
	con := get_type_param_constraint(c, cur)
	if con == ct.TYPE_NONE || con == ct.TYPE_ERROR {
		return false
	}
	return _constraint_reaches_tp(c, start_tp, con, visited, depth + 1)
}

@(private = "file", require_results)
_constraint_reaches_tp :: proc(
	c: ^Checker,
	start_tp: ct.Type_Id,
	con: ct.Type_Id,
	visited: ^_Type_Visit_Set,
	depth: int = 0,
) -> bool {
	if con == start_tp {
		return true
	}
	if depth >= 32 {
		return false
	}
	k := ct.store_kind(&c.store, con)
	#partial switch k {
	case .Type_Parameter, .Union, .Intersection, .Indexed_Access:
		if _type_visit_contains(visited, con) || visited.len >= 64 {
			return false
		}
		_ = _type_visit_enter(visited, con)
	case:
		return false
	}
	#partial switch k {
	case .Type_Parameter:
		return _has_circular_tp_constraint_rec(c, start_tp, con, visited, depth + 1)
	case .Union:
		if u := ct.store_union(&c.store, con); u != nil {
			for m in u.types {
				if _constraint_reaches_tp(c, start_tp, m, visited, depth + 1) {
					return true
				}
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, con); inter != nil {
			for m in inter.types {
				if _constraint_reaches_tp(c, start_tp, m, visited, depth + 1) {
					return true
				}
			}
		}
	case .Indexed_Access:
		if ia := ct.store_indexed_access(&c.store, con); ia != nil {
			if _constraint_reaches_tp(c, start_tp, ia.object_type, visited, depth + 1) ||
				_constraint_reaches_tp(c, start_tp, ia.index_type, visited, depth + 1) {
				return true
			}
		}
	}
	return false
}

@(private = "package", require_results)
_has_diag_at_span :: proc "contextless" (c: ^Checker, file_id: binder.File_Id, span: sp.Span) -> bool {
	if c == nil || c.diags == nil {
		return false
	}
	sid := source_id_for_file(c, file_id)
	items := c.diags.items[:]
	start := max(0, len(items) - 32)
	for i := len(items) - 1; i >= start; i -= 1 {
		if items[i].source_id == sid && items[i].span == span {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_is_entity_name_expr :: proc "contextless" (expr: ast.Expr) -> bool {
	cur := expr
	for _ in 0 ..< 32 {
		#partial switch e in cur {
		case ^ast.Paren_Expr:
			if e == nil {
				return false
			}
			cur = e.expression
		case ^ast.Ident_Ref:
			return e != nil
		case ^ast.Static_Member_Expr:
			if e == nil {
				return false
			}
			cur = e.object
		case:
			return false
		}
	}
	return false
}

@(private = "file")
_validate_computed_property_key :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	expr: ast.Expr,
	kt: ct.Type_Id,
) {
	if expr == nil || c.diags == nil || _should_suppress_diags_for_file(c, file_id) {
		return
	}
	expr_span := ast.expr_span(expr)
	if _has_diag_at_span(c, file_id, expr_span) {
		return
	}

	// 1. TS2464: computed property name expression must be assignable to `string | number | symbol | any`,
	//    and never purely `null` / `undefined` (even under `!strictNullChecks`).
	kf := ct.store_flags(&c.store, kt)
	type_valid := true
	if (.Null in kf) || (.Undefined in kf) {
		type_valid = false
	} else if (kf & (ct.TYPE_FLAGS_STRING_LIKE | ct.TYPE_FLAGS_NUMBER_LIKE | ct.TYPE_FLAGS_ES_SYMBOL_LIKE | ct.Type_Flags{.Any, .Error_Flag, .Never})) == {} {
		key_types := [3]ct.Type_Id{ct.TYPE_STRING, ct.TYPE_NUMBER, ct.TYPE_ES_SYMBOL}
		prop_key_union, _ := ct.make_union(&c.store, key_types[:])
		if !is_type_assignable_to(c, kt, prop_key_union) {
			type_valid = false
		}
	}
	if !type_valid {
		emit_diag(
			c,
			file_id,
			expr_span,
			diag.DIAG_T_INVALID_INDEX,
			"computed_prop_invalid_type",
			"string | number | symbol | any",
			"",
			"computed property name must be of type 'string', 'number', 'symbol', or 'any'",
		)
	}

	// Inspect immediate AST parent to classify declaration context.
	f := binder.get_file(c.pb, file_id)
	expr_id := ast.expr_id(expr)
	if f == nil || expr_id == syntax.NODE_ID_NONE || int(expr_id) >= len(f.parents) {
		return
	}
	parent_id := f.parents[expr_id]
	if parent_id == syntax.NODE_ID_NONE || int(parent_id) >= len(f.nodes) {
		return
	}

	is_interface_member := false
	is_type_literal_member := false
	is_class_prop := false
	is_class_member := false
	is_ambient_class_member := false
	is_object_in_arrow := false
	enclosing_tparams: ^ast.Ts_Type_Parameter_Declaration = nil

	#partial switch pn in f.nodes[parent_id] {
	case ^ast.Ts_Property_Signature, ^ast.Ts_Method_Signature:
		gp_id := f.parents[parent_id]
		if gp_id != syntax.NODE_ID_NONE && int(gp_id) < len(f.nodes) {
			#partial switch gp in f.nodes[gp_id] {
			case ^ast.Ts_Interface_Body:
				is_interface_member = true
				ggp_id := f.parents[gp_id]
				if ggp_id != syntax.NODE_ID_NONE && int(ggp_id) < len(f.nodes) {
					if iface, ok := f.nodes[ggp_id].(^ast.Ts_Interface_Declaration); ok && iface != nil {
						enclosing_tparams = iface.type_parameters
					}
				}
			case ^ast.Ts_Type_Literal:
				is_type_literal_member = true
			}
		}
	case ^ast.Property_Definition:
		is_class_member = true
		is_class_prop = true
		is_ambient_class_member, enclosing_tparams = _computed_key_class_context(f, parent_id)
	case ^ast.Accessor_Property:
		is_class_member = true
		is_class_prop = true
		is_ambient_class_member, enclosing_tparams = _computed_key_class_context(f, parent_id)
	case ^ast.Method_Definition:
		is_class_member = true
		is_ambient_class_member, enclosing_tparams = _computed_key_class_context(f, parent_id)
		if pn != nil && pn.value != nil && pn.value.body == nil {
			is_class_prop = true
		}
	case ^ast.Object_Property, ^ast.Object_Method_Property:
		// Check if this object literal is inside an arrow function (where `super` in computed key is TS2466)
		// or inside a static class member (where class type parameters in computed keys are TS2302).
		walk_id := f.parents[parent_id]
		in_static_member := false
		for _ in 0 ..< 64 {
			if walk_id == syntax.NODE_ID_NONE || int(walk_id) >= len(f.nodes) {
				break
			}
			#partial switch wn in f.nodes[walk_id] {
			case ^ast.Arrow_Function_Expr:
				if !in_static_member {
					is_object_in_arrow = true
				}
			case ^ast.Method_Definition:
				if wn != nil && (.Static in wn.flags) {
					in_static_member = true
				} else {
					walk_id = syntax.NODE_ID_NONE
					continue
				}
			case ^ast.Property_Definition:
				if wn != nil && (.Static in wn.flags) {
					in_static_member = true
				} else {
					walk_id = syntax.NODE_ID_NONE
					continue
				}
			case ^ast.Accessor_Property:
				if wn != nil && (.Static in wn.flags) {
					in_static_member = true
				} else {
					walk_id = syntax.NODE_ID_NONE
					continue
				}
			case ^ast.Static_Block:
				in_static_member = true
			case ^ast.Class_Node:
				if in_static_member && wn != nil {
					enclosing_tparams = wn.type_parameters
				}
				walk_id = syntax.NODE_ID_NONE
				continue
			case ^ast.Program:
				walk_id = syntax.NODE_ID_NONE
				continue
			}
			walk_id = f.parents[walk_id]
		}
	}

	// 2. TS1169 / TS1170 / TS1166: literal or unique symbol requirement (matches tsgo
	//    `checkGrammarForInvalidDynamicName`: entity-name expressions like `Symbol.obs` are allowed).
	if type_valid {
		is_simple_lit_or_sym := (kf & ct.Type_Flags{.Error_Flag, .Never, .Unique_ES_Symbol, .String_Literal, .Number_Literal}) != {}
		if !is_simple_lit_or_sym && !_is_entity_name_expr(expr) {
			if is_interface_member {
				emit_diag(c, file_id, expr_span, diag.DIAG_T_INVALID_INTERFACE, "computed_prop_interface_literal", "literal or unique symbol")
			} else if is_type_literal_member {
				emit_diag(c, file_id, expr_span, diag.DIAG_T_INVALID_TYPE_ANNOTATION, "computed_prop_type_literal", "literal or unique symbol")
			} else if is_ambient_class_member {
				emit_diag(c, file_id, expr_span, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, "computed_prop_ambient_literal", "literal or unique symbol")
			} else if is_class_prop {
				emit_diag(c, file_id, expr_span, diag.DIAG_T_INVALID_TYPE_ANNOTATION, "computed_prop_class_literal", "literal or unique symbol")
			}
		}
	}

	// 3. TS2465 (`this`), TS2466 (`super`), TS2467 (enclosing class/interface type parameter).
	if is_class_member || is_object_in_arrow || (enclosing_tparams != nil && len(enclosing_tparams.params) > 0) {
		_scan_computed_key_expr(c, file_id, expr, is_class_member, is_class_member, is_object_in_arrow, enclosing_tparams, 0)
	}
}

@(private = "file", require_results)
_computed_key_class_context :: proc "contextless" (
	f: ^binder.File_Bind_Result,
	member_id: syntax.Node_Id,
) -> (is_ambient: bool, tparams: ^ast.Ts_Type_Parameter_Declaration) {
	if f == nil || member_id == syntax.NODE_ID_NONE || int(member_id) >= len(f.parents) {
		return false, nil
	}
	body_id := f.parents[member_id]
	if body_id == syntax.NODE_ID_NONE || int(body_id) >= len(f.parents) {
		return false, nil
	}
	cls_id := f.parents[body_id]
	if cls_id == syntax.NODE_ID_NONE || int(cls_id) >= len(f.nodes) {
		return false, nil
	}
	if cls, ok := f.nodes[cls_id].(^ast.Class_Node); ok && cls != nil {
		return (.Declare in cls.flags), cls.type_parameters
	}
	return false, nil
}

@(private = "file")
_scan_computed_key_expr :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	expr: ast.Expr,
	forbid_this: bool,
	forbid_super: bool,
	forbid_super_call: bool,
	enclosing_tparams: ^ast.Ts_Type_Parameter_Declaration,
	depth: int,
) {
	if expr == nil || depth > 32 {
		return
	}
	#partial switch e in expr {
	case ^ast.This_Expr:
		if forbid_this && e != nil {
			emit_diag(c, file_id, e.span, diag.DIAG_T_THIS_CONTEXT, "computed_prop_this", "", "this")
		}
	case ^ast.Super_Expr:
		if forbid_super && e != nil {
			emit_diag(c, file_id, e.span, diag.DIAG_T_THIS_CONTEXT, "computed_prop_super", "", "super")
		}
	case ^ast.Paren_Expr:
		if e != nil {
			_scan_computed_key_expr(c, file_id, e.expression, forbid_this, forbid_super, forbid_super_call, enclosing_tparams, depth + 1)
		}
	case ^ast.Unary_Expr:
		if e != nil {
			_scan_computed_key_expr(c, file_id, e.argument, forbid_this, forbid_super, forbid_super_call, enclosing_tparams, depth + 1)
		}
	case ^ast.Update_Expr:
		if e != nil {
			#partial switch arg in e.argument {
			case ^ast.Static_Member_Expr:
				if arg != nil {
					_scan_computed_key_expr(c, file_id, arg.object, forbid_this, forbid_super, forbid_super_call, enclosing_tparams, depth + 1)
				}
			case ^ast.Computed_Member_Expr:
				if arg != nil {
					_scan_computed_key_expr(c, file_id, arg.object, forbid_this, forbid_super, forbid_super_call, enclosing_tparams, depth + 1)
					_scan_computed_key_expr(c, file_id, arg.expression, forbid_this, forbid_super, forbid_super_call, enclosing_tparams, depth + 1)
				}
			}
		}
	case ^ast.Binary_Expr:
		if e != nil {
			_scan_computed_key_expr(c, file_id, e.left, forbid_this, forbid_super, forbid_super_call, enclosing_tparams, depth + 1)
			_scan_computed_key_expr(c, file_id, e.right, forbid_this, forbid_super, forbid_super_call, enclosing_tparams, depth + 1)
		}
	case ^ast.Logical_Expr:
		if e != nil {
			_scan_computed_key_expr(c, file_id, e.left, forbid_this, forbid_super, forbid_super_call, enclosing_tparams, depth + 1)
			_scan_computed_key_expr(c, file_id, e.right, forbid_this, forbid_super, forbid_super_call, enclosing_tparams, depth + 1)
		}
	case ^ast.Conditional_Expr:
		if e != nil {
			_scan_computed_key_expr(c, file_id, e.test, forbid_this, forbid_super, forbid_super_call, enclosing_tparams, depth + 1)
			_scan_computed_key_expr(c, file_id, e.consequent, forbid_this, forbid_super, forbid_super_call, enclosing_tparams, depth + 1)
			_scan_computed_key_expr(c, file_id, e.alternate, forbid_this, forbid_super, forbid_super_call, enclosing_tparams, depth + 1)
		}
	case ^ast.Sequence_Expr:
		if e != nil {
			for sub in e.expressions {
				_scan_computed_key_expr(c, file_id, sub, forbid_this, forbid_super, forbid_super_call, enclosing_tparams, depth + 1)
			}
		}
	case ^ast.Static_Member_Expr:
		if e != nil {
			_scan_computed_key_expr(c, file_id, e.object, forbid_this, forbid_super, forbid_super_call, enclosing_tparams, depth + 1)
		}
	case ^ast.Computed_Member_Expr:
		if e != nil {
			_scan_computed_key_expr(c, file_id, e.object, forbid_this, forbid_super, forbid_super_call, enclosing_tparams, depth + 1)
			_scan_computed_key_expr(c, file_id, e.expression, forbid_this, forbid_super, forbid_super_call, enclosing_tparams, depth + 1)
		}
	case ^ast.Call_Expr:
		if e != nil {
			if forbid_super_call && !forbid_super {
				if sup, is_sup := e.callee.(^ast.Super_Expr); is_sup && sup != nil {
					emit_diag(c, file_id, sup.span, diag.DIAG_T_THIS_CONTEXT, "computed_prop_super", "", "super")
				}
			}
			_scan_computed_key_expr(c, file_id, e.callee, forbid_this, forbid_super, forbid_super_call, enclosing_tparams, depth + 1)
			if e.type_arguments != nil && enclosing_tparams != nil {
				for ta in e.type_arguments.params {
					_scan_computed_key_type(c, file_id, ta, enclosing_tparams, depth + 1)
				}
			}
			for arg in e.arguments {
				if ae, ok := ast.argument_as_expr(arg); ok {
					_scan_computed_key_expr(c, file_id, ae, forbid_this, forbid_super, forbid_super_call, enclosing_tparams, depth + 1)
				} else if se, is_sp := arg.(^ast.Spread_Element); is_sp && se != nil {
					_scan_computed_key_expr(c, file_id, se.argument, forbid_this, forbid_super, forbid_super_call, enclosing_tparams, depth + 1)
				}
			}
		}
	case ^ast.New_Expr:
		if e != nil {
			_scan_computed_key_expr(c, file_id, e.callee, forbid_this, forbid_super, forbid_super_call, enclosing_tparams, depth + 1)
			if e.type_arguments != nil && enclosing_tparams != nil {
				for ta in e.type_arguments.params {
					_scan_computed_key_type(c, file_id, ta, enclosing_tparams, depth + 1)
				}
			}
			for arg in e.arguments {
				if ae, ok := ast.argument_as_expr(arg); ok {
					_scan_computed_key_expr(c, file_id, ae, forbid_this, forbid_super, forbid_super_call, enclosing_tparams, depth + 1)
				}
			}
		}
	case ^ast.Template_Literal:
		if e != nil {
			for sub in e.expressions {
				_scan_computed_key_expr(c, file_id, sub, forbid_this, forbid_super, forbid_super_call, enclosing_tparams, depth + 1)
			}
		}
	case ^ast.Tagged_Template_Expr:
		if e != nil {
			_scan_computed_key_expr(c, file_id, e.tag, forbid_this, forbid_super, forbid_super_call, enclosing_tparams, depth + 1)
			if e.type_arguments != nil && enclosing_tparams != nil {
				for ta in e.type_arguments.params {
					_scan_computed_key_type(c, file_id, ta, enclosing_tparams, depth + 1)
				}
			}
			if e.quasi != nil {
				for sub in e.quasi.expressions {
					_scan_computed_key_expr(c, file_id, sub, forbid_this, forbid_super, forbid_super_call, enclosing_tparams, depth + 1)
				}
			}
		}
	case ^ast.Ts_As_Expr:
		if e != nil {
			_scan_computed_key_expr(c, file_id, e.expression, forbid_this, forbid_super, forbid_super_call, enclosing_tparams, depth + 1)
			if enclosing_tparams != nil {
				_scan_computed_key_type(c, file_id, e.type_annotation, enclosing_tparams, depth + 1)
			}
		}
	case ^ast.Ts_Satisfies_Expr:
		if e != nil {
			_scan_computed_key_expr(c, file_id, e.expression, forbid_this, forbid_super, forbid_super_call, enclosing_tparams, depth + 1)
			if enclosing_tparams != nil {
				_scan_computed_key_type(c, file_id, e.type_annotation, enclosing_tparams, depth + 1)
			}
		}
	case ^ast.Ts_Type_Assertion:
		if e != nil {
			_scan_computed_key_expr(c, file_id, e.expression, forbid_this, forbid_super, forbid_super_call, enclosing_tparams, depth + 1)
			if enclosing_tparams != nil {
				_scan_computed_key_type(c, file_id, e.type_annotation, enclosing_tparams, depth + 1)
			}
		}
	case ^ast.Ts_Non_Null_Expr:
		if e != nil {
			_scan_computed_key_expr(c, file_id, e.expression, forbid_this, forbid_super, forbid_super_call, enclosing_tparams, depth + 1)
		}
	case ^ast.Ts_Instantiation_Expr:
		if e != nil {
			_scan_computed_key_expr(c, file_id, e.expression, forbid_this, forbid_super, forbid_super_call, enclosing_tparams, depth + 1)
			if e.type_arguments != nil && enclosing_tparams != nil {
				for ta in e.type_arguments.params {
					_scan_computed_key_type(c, file_id, ta, enclosing_tparams, depth + 1)
				}
			}
		}
	case ^ast.Assignment_Expr:
		if e != nil {
			_scan_computed_key_expr(c, file_id, e.right, forbid_this, forbid_super, forbid_super_call, enclosing_tparams, depth + 1)
		}
	case ^ast.Array_Expr:
		if e != nil {
			for el in e.elements {
				if ae, ok := ast.array_elem_as_expr(el); ok {
					_scan_computed_key_expr(c, file_id, ae, forbid_this, forbid_super, forbid_super_call, enclosing_tparams, depth + 1)
				} else if se, is_sp := el.(^ast.Spread_Element); is_sp && se != nil {
					_scan_computed_key_expr(c, file_id, se.argument, forbid_this, forbid_super, forbid_super_call, enclosing_tparams, depth + 1)
				}
			}
		}
	case ^ast.Object_Expr:
		if e != nil {
			for prop_kind in e.properties {
				switch pk in prop_kind {
				case ^ast.Object_Property:
					if pk != nil {
						if .Computed in pk.flags {
							if ke, ok := ast.property_key_as_expr(pk.key); ok {
								_scan_computed_key_expr(c, file_id, ke, forbid_this, forbid_super, forbid_super_call, enclosing_tparams, depth + 1)
							}
						}
						_scan_computed_key_expr(c, file_id, pk.value, forbid_this, forbid_super, forbid_super_call, enclosing_tparams, depth + 1)
					}
				case ^ast.Object_Method_Property:
					if pk != nil && (.Computed in pk.flags) {
						if ke, ok := ast.property_key_as_expr(pk.key); ok {
							_scan_computed_key_expr(c, file_id, ke, forbid_this, forbid_super, forbid_super_call, enclosing_tparams, depth + 1)
						}
					}
				case ^ast.Spread_Element:
					if pk != nil {
						_scan_computed_key_expr(c, file_id, pk.argument, forbid_this, forbid_super, forbid_super_call, enclosing_tparams, depth + 1)
					}
				}
			}
		}
	}
}

@(private = "package", require_results)
_canonical_numeric_prop_atom :: proc(c: ^Checker, val: f64, raw: string) -> str.Atom {
	// Canonicalize exact integer JS numeric property keys (`1.`, `1.0`, `0x10`, `1e2` -> `"1"`, `"16"`, `"100"`),
	// preserving non-integer raw spellings like `"1.1"` to match object literals.
	if val == f64(i64(val)) && val >= -9007199254740991.0 && val <= 9007199254740991.0 {
		buf: [32]u8 = ---
		s := strconv.write_int(buf[:], i64(val), 10)
		return intern_str(c, s)
	}
	return intern_str(c, raw)
}

@(private = "package", require_results)
_is_all_array_or_tuple_type :: proc(c: ^Checker, id: ct.Type_Id, depth: int) -> bool {
	if id == ct.TYPE_NONE || depth > 6 {
		return false
	}
	if _, _, is_arr := get_array_element_type(c, id); is_arr {
		return true
	}
	k := ct.store_kind(&c.store, id)
	if k == .Tuple {
		return true
	}
	if k == .Union {
		if u := ct.store_union(&c.store, id); u != nil && len(u.types) > 0 {
			for m in u.types {
				if !_is_all_array_or_tuple_type(c, m, depth + 1) {
					return false
				}
			}
			return true
		}
	}
	return false
}

@(private = "package", require_results)
_make_numeric_string_template_type :: proc(c: ^Checker) -> ct.Type_Id {
	texts := [2]string{"", ""}
	types := [1]ct.Type_Id{ct.TYPE_NUMBER}
	tl, _ := ct.make_template_literal_type(&c.store, texts[:], types[:])
	return tl
}

@(private = "file", require_results)
_type_node_refs_unresolved_tparam :: proc(
	tn: ast.Ts_Type,
	params: []ast.Ts_Type_Parameter,
	resolved: []bool,
	self_idx: int,
	depth: int,
) -> bool {
	if tn == nil || depth > 16 {
		return false
	}
	#partial switch n in tn {
	case ^ast.Ts_Type_Reference:
		if n == nil {
			return false
		}
		if n.qualified == nil {
			name := n.ident.name
			for &p, j in params {
				if j != self_idx && !resolved[j] && p.name != nil && p.name.name == name {
					return true
				}
			}
		}
		if n.type_arguments != nil {
			for ta in n.type_arguments.params {
				if _type_node_refs_unresolved_tparam(ta, params, resolved, self_idx, depth + 1) {
					return true
				}
			}
		}
	case ^ast.Ts_Parenthesized_Type:
		if n != nil {
			return _type_node_refs_unresolved_tparam(n.type_annotation, params, resolved, self_idx, depth + 1)
		}
	case ^ast.Ts_Array_Type:
		if n != nil {
			return _type_node_refs_unresolved_tparam(n.element_type, params, resolved, self_idx, depth + 1)
		}
	case ^ast.Ts_Type_Operator:
		if n != nil {
			return _type_node_refs_unresolved_tparam(n.type_annotation, params, resolved, self_idx, depth + 1)
		}
	case ^ast.Ts_Union_Type:
		if n != nil {
			for sub in n.types {
				if _type_node_refs_unresolved_tparam(sub, params, resolved, self_idx, depth + 1) {
					return true
				}
			}
		}
	case ^ast.Ts_Intersection_Type:
		if n != nil {
			for sub in n.types {
				if _type_node_refs_unresolved_tparam(sub, params, resolved, self_idx, depth + 1) {
					return true
				}
			}
		}
	case ^ast.Ts_Indexed_Access_Type:
		if n != nil {
			return _type_node_refs_unresolved_tparam(n.object_type, params, resolved, self_idx, depth + 1) ||
				_type_node_refs_unresolved_tparam(n.index_type, params, resolved, self_idx, depth + 1)
		}
	case ^ast.Ts_Tuple_Type:
		if n != nil {
			for el in n.element_types {
				if t, ok := ast.ts_tuple_elem_as_type(el); ok {
					if _type_node_refs_unresolved_tparam(t, params, resolved, self_idx, depth + 1) {
						return true
					}
				}
			}
		}
	case ^ast.Ts_Conditional_Type:
		if n != nil {
			return _type_node_refs_unresolved_tparam(n.check_type, params, resolved, self_idx, depth + 1) ||
				_type_node_refs_unresolved_tparam(n.extends_type, params, resolved, self_idx, depth + 1) ||
				_type_node_refs_unresolved_tparam(n.true_type, params, resolved, self_idx, depth + 1) ||
				_type_node_refs_unresolved_tparam(n.false_type, params, resolved, self_idx, depth + 1)
		}
	case ^ast.Ts_Mapped_Type:
		if n != nil {
			if n.type_parameter != nil && _type_node_refs_unresolved_tparam(n.type_parameter.constraint, params, resolved, self_idx, depth + 1) {
				return true
			}
			return _type_node_refs_unresolved_tparam(n.type_annotation, params, resolved, self_idx, depth + 1)
		}
	case ^ast.Ts_Type_Literal:
		if n != nil {
			for mem in n.members {
				#partial switch m in mem {
				case ^ast.Ts_Property_Signature:
					if m != nil && _type_node_refs_unresolved_tparam(m.type_annotation, params, resolved, self_idx, depth + 1) {
						return true
					}
				case ^ast.Ts_Index_Signature:
					if m != nil && _type_node_refs_unresolved_tparam(m.type_annotation, params, resolved, self_idx, depth + 1) {
						return true
					}
				}
			}
		}
	case ^ast.Ts_Function_Type:
		if n != nil {
			if _type_node_refs_unresolved_tparam(n.return_type, params, resolved, self_idx, depth + 1) {
				return true
			}
		}
	}
	return false
}

@(private = "file")
_scan_computed_key_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	tn: ast.Ts_Type,
	enclosing_tparams: ^ast.Ts_Type_Parameter_Declaration,
	depth: int,
) {
	if tn == nil || enclosing_tparams == nil || depth > 32 {
		return
	}
	#partial switch n in tn {
	case ^ast.Ts_Type_Reference:
		if n == nil {
			return
		}
		if n.qualified == nil {
			if sym_id, found := _resolve_type_name(c, file_id, n.id, ast.ts_type_ref_name(n)); found {
				can := binder.get_canonical_symbol(c.pb, sym_id)
				for &tp in enclosing_tparams.params {
					if _node_symbol(c, file_id, tp.id) == can {
						emit_diag(c, file_id, n.span, diag.DIAG_T_INVALID_TYPE_PARAM, "computed_prop_type_param", "", n.ident.name)
						break
					}
				}
			}
		}
		if n.type_arguments != nil {
			for ta in n.type_arguments.params {
				_scan_computed_key_type(c, file_id, ta, enclosing_tparams, depth + 1)
			}
		}
	case ^ast.Ts_Parenthesized_Type:
		if n != nil {
			_scan_computed_key_type(c, file_id, n.type_annotation, enclosing_tparams, depth + 1)
		}
	case ^ast.Ts_Array_Type:
		if n != nil {
			_scan_computed_key_type(c, file_id, n.element_type, enclosing_tparams, depth + 1)
		}
	case ^ast.Ts_Union_Type:
		if n != nil {
			for m in n.types {
				_scan_computed_key_type(c, file_id, m, enclosing_tparams, depth + 1)
			}
		}
	case ^ast.Ts_Intersection_Type:
		if n != nil {
			for m in n.types {
				_scan_computed_key_type(c, file_id, m, enclosing_tparams, depth + 1)
			}
		}
	case ^ast.Ts_Indexed_Access_Type:
		if n != nil {
			_scan_computed_key_type(c, file_id, n.object_type, enclosing_tparams, depth + 1)
			_scan_computed_key_type(c, file_id, n.index_type, enclosing_tparams, depth + 1)
		}
	case ^ast.Ts_Type_Operator:
		if n != nil {
			_scan_computed_key_type(c, file_id, n.type_annotation, enclosing_tparams, depth + 1)
		}
	}
}

@(private = "package", require_results)
_node_symbol :: #force_inline proc "contextless" (
	c: ^Checker,
	file_id: binder.File_Id,
	node_id: syntax.Node_Id,
) -> binder.Symbol_Id {
	f := binder.get_file(c.pb, file_id)
	if f == nil || node_id == syntax.NODE_ID_NONE || int(node_id) >= len(f.node_symbol) {
		return binder.SYMBOL_ID_NONE
	}
	return binder.get_canonical_symbol(c.pb, f.node_symbol[node_id])
}
