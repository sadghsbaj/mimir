#+vet explicit-allocators
package checker

import "core:mem"
import "core:strconv"
import "core:strings"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import sp "mimir:span"
import "mimir:str"
import "mimir:syntax"
import binder "mimir_check:binder"
import program "mimir_check:program"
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
		if c.diags != nil {
			_validate_indexed_access_type(c, file_id, ast.ts_type_span(n.index_type), obj_t, idx_t)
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

@(private = "file", require_results)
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

@(private = "file", require_results)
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
	if len(n.members) == 0 {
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
	_populate_ts_signatures(c, file_id, mb_mark, n.members)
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
			dup_explicit := false
			for &ex_idx in c.member_builder.index_infos[local_idx_start:] {
				if ex_idx.key_type == key_t && _is_explicit_index_sig_decl(c, ex_idx.decl) {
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
					if ex_idx.key_type == key_t && !_is_explicit_index_sig_decl(c, ex_idx.decl) {
						ex_idx = ct.Index_Info{
							key_type    = key_t,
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
					key_type    = key_t,
					value_type  = val_t,
					decl        = binder.Node_Ref{file = file_id, node = s.id},
					is_readonly = s.readonly,
				})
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
// Type References, Qualified Names, Type Queries, Operators & Utility Types
// =============================================================================

@(private = "file", require_results)
_type_from_type_reference :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	ref: ^ast.Ts_Type_Reference,
) -> ct.Type_Id {
	if ref == nil {
		return ct.TYPE_ERROR
	}

	sym_id, found := _resolve_type_name(c, file_id, ref.id, ast.ts_type_ref_name(ref))
	if !found || sym_id == binder.SYMBOL_ID_NONE {
		// Check if it exists as a value-only symbol for a crisp error code.
		if ref.qualified == nil {
			if atom, a_ok := lookup_pb_atom(c, ref.ident.name); a_ok {
				val_sym := binder.resolve_name(c.pb, file_id, ref.id, atom, binder.SYMBOL_VALUE_MASK)
				if val_sym != binder.SYMBOL_ID_NONE {
					emit_diag(c, file_id, ref.span, diag.DIAG_T_VALUE_ONLY_TYPE, "value_used_as_type", "type", ref.ident.name)
					return ct.TYPE_ERROR
				}
			}
			emit_diag(c, file_id, ref.span, diag.DIAG_T_CANNOT_FIND_NAME, "cannot_find_type", "type name", ref.ident.name)
		} else {
			emit_diag(c, file_id, ref.span, diag.DIAG_T_CANNOT_FIND_NAME, "cannot_find_type", "type name", "")
		}
		return ct.TYPE_ERROR
	}

	// Follow import / re-export aliases, stopping at any merged symbol that carries a
	// type meaning (`export type X` merged with `export * as X from "./mod"`).
	sym_id = _resolve_type_alias_target(c, sym_id)
	sym := binder.get_symbol(c.pb, sym_id)
	if sym == nil {
		return ct.TYPE_ERROR
	}

	// Reject imported / namespace-qualified value-only symbols used in type position (TS2749).
	// Unresolved `.Alias` symbols (e.g. missing modules) are skipped so we don't emit cascading errors.
	if (.Alias not_in sym.flags) &&
	   (sym.flags & binder.SYMBOL_TYPE_MASK) == {} &&
	   (sym.flags & binder.SYMBOL_VALUE_MASK) != {} {
		name_str := ref.ident.name if ref.qualified == nil else (ref.qualified.right.name if ref.qualified.right != nil else "")
		emit_diag(c, file_id, ref.span, diag.DIAG_T_VALUE_ONLY_TYPE, "value_used_as_type", "type", name_str)
		return ct.TYPE_ERROR
	}

	// Intercept intrinsic type aliases (`Uppercase`, `Lowercase`, `Capitalize`, `Uncapitalize`, `NoInfer`).
	if .Type_Alias in sym.flags && _is_intrinsic_type_alias(c, sym) {
		return _eval_intrinsic_type_alias(c, file_id, sym, ref)
	}

	// Handle generic type alias instantiation directly!
	if .Type_Alias in sym.flags {
		return _instantiate_type_alias_ref(c, file_id, sym, ref)
	}

	base_type := get_declared_type_of_symbol(c, sym_id)
	if base_type == ct.TYPE_NONE || base_type == ct.TYPE_ERROR {
		return ct.TYPE_ERROR
	}

	// Check generic type parameters on interfaces / classes.
	base_obj := ct.store_object(&c.store, base_type)
	base_tparams := ct.object_type_params(&c.store, base_obj)
	if base_obj != nil && len(base_tparams) > 0 {
		// Copy type_params because evaluating type arguments may grow store arrays.
		tp_stack: [8]ct.Type_Id = ---
		tparams, tp_heap := _stack_or_heap_copy(base_tparams, tp_stack[:], c.heap_alloc)
		defer if tp_heap {
			delete(tparams, c.heap_alloc)
		}

		need_defer_ref := false
		if c.resolving_type_alias_depth > 0 {
			if ref.type_arguments != nil && _type_args_ref_resolving_alias(c, file_id, ref.type_arguments) {
				need_defer_ref = true
			} else {
				provided_n := len(ref.type_arguments.params) if ref.type_arguments != nil else 0
				if provided_n < len(tparams) {
					for i in provided_n ..< len(tparams) {
						tp_d := ct.store_type_param(&c.store, tparams[i])
						if tp_d != nil && tp_d.has_default {
							if tp_d.default_type == ct.TYPE_NONE {
								need_defer_ref = true
								break
							}
							if _has_real_decl(tp_d.decl) {
								if df := binder.get_file(c.pb, tp_d.decl.file); df != nil && int(tp_d.decl.node) < len(df.nodes) {
									if tp_ast, ok := df.nodes[tp_d.decl.node].(^ast.Ts_Type_Parameter); ok && tp_ast != nil && tp_ast.default_type != nil {
										if _type_node_refs_resolving_alias(c, tp_d.decl.file, tp_ast.default_type) {
											need_defer_ref = true
											break
										}
									}
								}
							}
						}
					}
				}
			}
		}
		if need_defer_ref {
			ref_id, r_err := ct.make_deferred_type_reference(&c.store, base_type, len(tparams))
			if r_err != nil {
				return ct.TYPE_ERROR
			}
			_, _ = append(&c.pending_deferred_types, Pending_Deferred_Type{
				type_id   = ref_id,
				file_id   = file_id,
				node      = ref.id,
				kind      = .Type_Ref_Args,
				this_type = c.cur_this_type,
			})
			return ref_id
		}

		args_stack: [8]ct.Type_Id = ---
		args, args_heap, ok := _resolve_and_check_type_args_buf(c, file_id, ref.span, tparams, ref.type_arguments, args_stack[:])
		defer if args_heap {
			delete(args, c.heap_alloc)
		}
		if !ok {
			return ct.TYPE_ERROR
		}
		inst_id, _ := ct.make_type_reference(&c.store, base_type, args)
		return inst_id
	}

	if ref.type_arguments != nil && len(ref.type_arguments.params) > 0 {
		emit_diag(c, file_id, ref.span, diag.DIAG_T_TYPE_ARG_COUNT, "type_not_generic", "0 type arguments", "")
	}
	return base_type
}

@(private = "package", require_results)
_resolve_and_check_type_args_buf :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	span: sp.Span,
	tparams: []ct.Type_Id,
	ta_node: ^ast.Ts_Type_Parameter_Instantiation,
	stack_buf: []ct.Type_Id,
	report: bool = true,
) -> (args: []ct.Type_Id, on_heap: bool, ok: bool) {
	provided := 0
	if ta_node != nil {
		provided = len(ta_node.params)
	}
	min_required := 0
	for tp_id in tparams {
		tp := ct.store_type_param(&c.store, tp_id)
		if tp == nil || (tp.default_type == ct.TYPE_NONE && !tp.has_default) {
			min_required += 1
		}
	}

	if provided < min_required || provided > len(tparams) {
		if !report {
			return nil, false, false
		}
		// In TypeScript, `class Sub extends Map {}` / `class Sub extends Set {}` (an unparameterized
		// class `extends` heritage expression targeting a generic interface+value constructor whose
		// value-side construct signature accepts 0 type arguments, e.g. `MapConstructor`, `SetConstructor`,
		// `ArrayConstructor`) is valid and defaults omitted type arguments to `any` (while `interface Foo extends Map {}`
		// and `class Sub extends GenericClass {}` still report `T3143 type_arg_count_mismatch`).
		if provided == 0 && _is_unparameterized_class_extends_ctor(c, file_id, span) {
			args, on_heap = _stack_or_heap_alloc(ct.Type_Id, stack_buf, len(tparams), c.heap_alloc)
			if len(args) != len(tparams) {
				return nil, false, false
			}
			for i in 0 ..< len(tparams) {
				tp := ct.store_type_param(&c.store, tparams[i])
				def_t := tp.default_type if (tp != nil && tp.default_type != ct.TYPE_NONE) else ct.TYPE_ANY
				if i > 0 && def_t != ct.TYPE_NONE && def_t != ct.TYPE_ANY {
					mapper, _ := ct.make_array_mapper(&c.store, tparams[:i], args[:i])
					def_t = instantiate_type(c, def_t, mapper)
				}
				args[i] = def_t
			}
			return args, on_heap, true
		}
		emit_diag(
			c,
			file_id,
			span,
			diag.DIAG_T_TYPE_ARG_COUNT,
			"type_arg_count_mismatch",
			"valid type argument count",
			"",
		)
		return nil, false, false
	}

	args, on_heap = _stack_or_heap_alloc(ct.Type_Id, stack_buf, len(tparams), c.heap_alloc)
	if len(args) != len(tparams) {
		return nil, false, false
	}
	hits_before := c.instantiation_limit_hits
	for i in 0 ..< provided {
		if _should_abort_instantiation(c, hits_before) {
			for j in i ..< len(tparams) {
				args[j] = ct.TYPE_ERROR
			}
			return args, on_heap, true
		}
		args[i] = get_type_from_type_node(c, file_id, ta_node.params[i])
	}
	// Fill defaulted type arguments (instantiating previous type params in defaults!).
	for i in provided ..< len(tparams) {
		def_t := get_type_param_default(c, tparams[i])
		if def_t == ct.TYPE_NONE {
			def_t = ct.TYPE_ANY
		}
		if i > 0 && def_t != ct.TYPE_NONE {
			mapper, _ := ct.make_array_mapper(&c.store, tparams[:i], args[:i])
			def_t = instantiate_type(c, def_t, mapper)
		}
		args[i] = def_t
	}

	// Validate constraints on provided concrete arguments (only allocate mapper if any param has a constraint!).
	has_constraint := false
	for i in 0 ..< provided {
		if get_type_param_constraint(c, tparams[i]) != ct.TYPE_NONE {
			if args[i] != ct.TYPE_ERROR && args[i] != ct.TYPE_ANY {
				has_constraint = true
				break
			}
		}
	}
	if has_constraint {
		mapper, _ := ct.make_array_mapper(&c.store, tparams, args)
		for i in 0 ..< provided {
			raw_con := get_type_param_constraint(c, tparams[i])
			if raw_con == ct.TYPE_NONE {
				continue
			}
			if args[i] == ct.TYPE_ERROR || args[i] == ct.TYPE_ANY {
				continue
			}
			inst_constraint := instantiate_type(c, raw_con, mapper)
			// In `Foo<infer U>`, a bare `infer U` (no explicit `extends` clause in AST) inherits
			// `Foo`'s concrete constraint and NEVER emits T3144 — even when the same `infer U`
			// appears multiple times across unions in a conditional `extends` clause!
			if ta_node != nil && i < len(ta_node.params) {
				if infer_n, is_infer := ta_node.params[i].(^ast.Ts_Infer_Type); is_infer {
					has_explicit_con := infer_n != nil && infer_n.type_parameter != nil && infer_n.type_parameter.constraint != nil
					if !has_explicit_con {
						infer_tp_check := ct.store_type_param(&c.store, args[i])
						if infer_tp_check != nil && inst_constraint != ct.TYPE_NONE && inst_constraint != args[i] &&
							!_constraint_mentions_any_infer_arg(c, inst_constraint, ta_node, args) {
							if infer_tp_check.constraint == ct.TYPE_NONE {
								if infer_tp := ct.store_type_param(&c.store, args[i]); infer_tp != nil {
									infer_tp.constraint = inst_constraint
								}
							} else if infer_tp_check.constraint != inst_constraint {
								// Match `tsgo` `getInferredTypeParameterConstraint` (`checker.go:17212-17277`):
								// multiple `infer T` occurrences intersect their implied constraints.
								narrowed, _ := ct.make_intersection2(&c.store, infer_tp_check.constraint, inst_constraint)
								if infer_tp := ct.store_type_param(&c.store, args[i]); infer_tp != nil {
									infer_tp.constraint = narrowed
								}
							}
						}
						continue
					}
				}
			}
			if !report {
				check_con := get_type_with_this_argument(c, inst_constraint, args[i])
				if !is_type_assignable_to(c, args[i], check_con) {
					if on_heap {
						delete(args, c.heap_alloc)
					}
					return nil, false, false
				}
			} else if c.diags != nil {
				arg_span := ast.ts_type_span(ta_node.params[i])
				if c.members_resolving_depth > 0 || c.resolving_type_alias_depth > 0 {
					_, _ = append(&c.pending_constraint_checks, Pending_Constraint_Check{
						file_id    = file_id,
						span       = arg_span,
						arg        = args[i],
						constraint = inst_constraint,
					})
				} else {
					check_con := get_type_with_this_argument(c, inst_constraint, args[i])
					if !is_type_assignable_to(c, args[i], check_con) {
						emit_assign_error(c, file_id, arg_span, diag.DIAG_T_TYPE_ARG_CONSTRAINT, args[i], check_con, "type_arg_constraint")
					}
				}
			}
		}
	}

	return args, on_heap, true
}

@(private = "package", require_results)
_resolve_and_check_type_args :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	span: sp.Span,
	tparams: []ct.Type_Id,
	ta_node: ^ast.Ts_Type_Parameter_Instantiation,
) -> ([]ct.Type_Id, bool) {
	args, _, ok := _resolve_and_check_type_args_buf(c, file_id, span, tparams, ta_node, nil)
	return args, ok
}

// Resolve a heritage value expression (`Ident_Ref` or `Static_Member_Expr`, including `globalThis.X`)
// to its canonical symbol for unparameterized `class Sub extends Map` constructor validation.
@(private = "file", require_results)
_resolve_class_extends_sym :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	context_node: syntax.Node_Id,
	expr: ast.Expr,
) -> binder.Symbol_Id {
	#partial switch e in expr {
	case ^ast.Ident_Ref:
		if e == nil {
			return binder.SYMBOL_ID_NONE
		}
		atom, ok := lookup_pb_atom(c, e.name)
		if !ok {
			return binder.SYMBOL_ID_NONE
		}
		return binder.resolve_name(
			c.pb,
			file_id,
			context_node,
			atom,
			binder.SYMBOL_TYPE_MASK | binder.SYMBOL_VALUE_MASK | binder.SYMBOL_NAMESPACE_MASK | {.Alias},
		)
	case ^ast.Static_Member_Expr:
		if e == nil {
			return binder.SYMBOL_ID_NONE
		}
		left_sym := _resolve_class_extends_sym(c, file_id, context_node, e.object)
		if left_sym != binder.SYMBOL_ID_NONE {
			if resolved, ok := _resolve_alias(c, left_sym); ok {
				left_sym = resolved
			}
			ls := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, left_sym))
			if ls != nil && ls.exports != binder.SYMBOL_TABLE_ID_NONE {
				ratom, ok := lookup_pb_atom(c, e.property.name)
				if !ok {
					return binder.SYMBOL_ID_NONE
				}
				if mem, found := binder.symbol_table_pool_get(&c.pb.tables, ls.exports, ratom); found {
					return binder.get_canonical_symbol(c.pb, mem)
				}
				return binder.SYMBOL_ID_NONE
			}
		}
		if lid, is_id := e.object.(^ast.Ident_Ref); is_id && lid != nil && lid.name == "globalThis" {
			if ratom, ok := lookup_pb_atom(c, e.property.name); ok {
				if g_sym, found := binder.symbol_table_pool_get(&c.pb.tables, c.pb.globals, ratom); found {
					return binder.get_canonical_symbol(c.pb, g_sym)
				}
			}
		}
	}
	return binder.SYMBOL_ID_NONE
}

// Return true iff we are currently resolving an unparameterized `class Sub extends Base` heritage
// expression (never `interface Sub extends Base` or `implements`) whose base is a non-class
// constructor value (e.g. `interface Map<K, V>` + `declare var Map: MapConstructor`) with at least
// one construct signature accepting 0 type arguments.
@(private = "file", require_results)
_is_unparameterized_class_extends_ctor :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	span: sp.Span,
) -> bool {
	if len(c.resolution_stack) == 0 {
		return false
	}
	top := c.resolution_stack[len(c.resolution_stack) - 1]
	if top.kind != .Heritage {
		return false
	}
	derived_sym := binder.get_symbol(c.pb, top.sym)
	if derived_sym == nil || (.Class not_in derived_sym.flags) {
		return false
	}
	it := binder.symbol_decl_iter(c.pb, derived_sym)
	for ref in binder.symbol_decl_next(&it) {
		if ref.file != file_id {
			continue
		}
		f := binder.get_file(c.pb, ref.file)
		if f == nil || int(ref.node) >= len(f.nodes) {
			continue
		}
		d, is_cls := f.nodes[ref.node].(^ast.Class_Node)
		if !is_cls || d == nil || d.super_class == nil || d.super_type_arguments != nil {
			continue
		}
		if ast.expr_span(d.super_class) != span {
			continue
		}
		base_sym := _resolve_class_extends_sym(c, file_id, d.id, d.super_class)
		if base_sym == binder.SYMBOL_ID_NONE {
			return false
		}
		if resolved, ok := _resolve_alias(c, base_sym); ok {
			base_sym = resolved
		}
		base_sym = binder.get_canonical_symbol(c.pb, base_sym)
		bs := binder.get_symbol(c.pb, base_sym)
		// True `class Base<T>` still requires explicit type arguments (TS2314).
		if bs == nil || (.Class in bs.flags) || (bs.flags & binder.SYMBOL_VALUE_MASK) == {} {
			return false
		}
		ctor_t := get_type_of_symbol(c, base_sym)
		if ctor_t == ct.TYPE_NONE || ctor_t == ct.TYPE_ERROR {
			return false
		}
		if ctor_t == ct.TYPE_ANY {
			return true
		}
		sbuf: _Sig_Buf
		defer _sig_buf_destroy(&sbuf)
		_collect_signatures_buf(c, ctor_t, true, &sbuf)
		for sid in _sig_buf_slice(&sbuf) {
			sig := ct.store_signature(&c.store, sid)
			if sig == nil {
				continue
			}
			sig_min := 0
			for stp_id in sig.type_params {
				stp := ct.store_type_param(&c.store, stp_id)
				if stp == nil || stp.default_type == ct.TYPE_NONE {
					sig_min += 1
				}
			}
			if sig_min == 0 {
				return true
			}
		}
		return false
	}
	return false
}

@(private = "file", require_results)
_instantiate_type_alias_ref :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	sym: ^binder.Check_Symbol,
	ref: ^ast.Ts_Type_Reference,
) -> ct.Type_Id {
	// Find Ts_Type_Alias_Declaration node.
	decl_node, decl_file := _find_type_alias_decl(c, sym)
	if decl_node == nil {
		return get_declared_type_of_symbol(c, sym.id)
	}
	if decl_node.type_parameters == nil || len(decl_node.type_parameters.params) == 0 {
		if ref.type_arguments != nil && len(ref.type_arguments.params) > 0 {
			emit_diag(c, file_id, ref.span, diag.DIAG_T_TYPE_ARG_COUNT, "type_not_generic")
		}
		return get_declared_type_of_symbol(c, sym.id)
	}

	tp_stack: [8]ct.Type_Id = ---
	tparams: []ct.Type_Id
	tp_heap: bool
	if c.resolving_type_alias_depth > 0 && _tp_decl_refs_resolving_alias(c, decl_file, decl_node.type_parameters) {
		tparams, tp_heap = _register_type_param_shells_buf(c, decl_file, decl_node.type_parameters, tp_stack[:])
		_, _ = append(&c.pending_deferred_types, Pending_Deferred_Type{
			type_id   = ct.TYPE_NONE,
			file_id   = decl_file,
			node      = decl_node.type_parameters.id,
			kind      = .Object_Type_Param_Bounds,
			this_type = c.cur_this_type,
		})
	} else {
		tparams, tp_heap = _resolve_type_param_list_buf(c, decl_file, decl_node.type_parameters, tp_stack[:])
	}
	defer if tp_heap {
		delete(tparams, c.heap_alloc)
	}

	// Defer generic object/mapped type alias instantiation (e.g. `Record<string, Json>`, `Box<Tree>`)
	// when its type arguments reference an actively-resolving recursive alias (while still catching
	// direct cycles through identity aliases like `type Id<T> = T; type A = Id<A>`!).
	if c.resolving_type_alias_depth > 0 &&
		int(sym.id) < len(c.resolving_declared) && !c.resolving_declared[sym.id] &&
		ref.type_arguments != nil && _type_args_ref_resolving_alias(c, file_id, ref.type_arguments) {
		body_preview := get_declared_type_of_symbol(c, sym.id)
		bk := ct.store_kind(&c.store, body_preview)
		if bk == .Mapped || bk == .Object {
			obj_id, o_err := ct.make_object_type(&c.store, {.Anonymous, .Base_Types_Resolved})
			if o_err != nil {
				return ct.TYPE_ERROR
			}
			_, _ = append(&c.pending_deferred_types, Pending_Deferred_Type{
				type_id   = obj_id,
				file_id   = file_id,
				node      = ref.id,
				kind      = .Generic_Alias_Obj,
				this_type = c.cur_this_type,
			})
			return obj_id
		}
	}

	args_stack: [8]ct.Type_Id = ---
	args, args_heap, ok := _resolve_and_check_type_args_buf(c, file_id, ref.span, tparams, ref.type_arguments, args_stack[:])
	defer if args_heap {
		delete(args, c.heap_alloc)
	}
	if !ok {
		return ct.TYPE_ERROR
	}

	return _instantiate_type_alias_body(c, sym.id, tparams, args, file_id, ref.span)
}

@(private = "package", require_results)
_instantiate_type_alias_body :: proc(
	c: ^Checker,
	sym_id: binder.Symbol_Id,
	tparams: []ct.Type_Id,
	args: []ct.Type_Id,
	file_id: binder.File_Id,
	span: sp.Span,
) -> ct.Type_Id {
	// Identity instantiation (`Tree<T>` inside `type Tree<T> = ...`): return `body_t` directly!
	all_identity := len(args) == len(tparams)
	if all_identity {
		for i in 0 ..< len(tparams) {
			if args[i] != tparams[i] {
				all_identity = false
				break
			}
		}
	}
	if all_identity {
		return get_declared_type_of_symbol(c, sym_id)
	}

	// O(1) memoization lookup for `(alias_sym, args)`.
	if cached, found := _alias_inst_cache_get(&c.alias_inst_cache, sym_id, args); found {
		return cached
	}

	// Coinductive cycle guard for recursive generic type aliases (e.g. `VitestAssertion<Chai.Deep, void, T>`).
	for i in 0 ..< len(c.active_alias_insts) {
		entry := &c.active_alias_insts[i]
		entry_args := entry.args_heap if len(entry.args_heap) > 0 else entry.args_inline[:entry.args_len]
		if entry.sym == sym_id && _type_slices_equal(entry_args, args) {
			body_preview := get_declared_type_of_symbol(c, sym_id)
			bk := ct.store_kind(&c.store, body_preview)
			if bk == .Object || bk == .Mapped || bk == .Intersection {
				if c.active_alias_insts[i].dst == ct.TYPE_NONE {
					shell, s_err := ct.make_object_type(&c.store, {.Anonymous, .Base_Types_Resolved})
					if s_err != nil {
						return ct.TYPE_ERROR
					}
					c.active_alias_insts[i].dst = shell
					c.unpopulated_inst_shells += 1
				}
				return c.active_alias_insts[i].dst
			}
			c.instantiation_limit_hits += 1
			return ct.TYPE_ANY
		}
	}

	// Runaway recursive generic alias depth limit (silent inside non-reporting relater probes).
	if c.oom || c.file_aborted || c.store.budget_exceeded {
		c.instantiation_limit_hits += 1
		return ct.TYPE_ERROR
	}
	if c.instantiation_depth >= INSTANTIATION_DEPTH_LIMIT {
		c.instantiation_limit_hits += 1
		if !(c.relater.call_depth > 0 && !c.relater.report_errors) {
			_emit_complexity_limit_once(c, span, "instantiation_depth_limit")
		}
		return ct.TYPE_ERROR
	}

	hits_before := c.instantiation_limit_hits
	c.instantiation_depth += 1
	body_t := get_declared_type_of_symbol(c, sym_id)
	active_entry := Active_Alias_Inst{
		sym      = sym_id,
		dst      = ct.TYPE_NONE,
		args_len = u32(len(args)),
	}
	if len(args) <= len(active_entry.args_inline) {
		for a, i in args {
			active_entry.args_inline[i] = a
		}
	} else {
		hb, h_err := make([]ct.Type_Id, len(args), c.heap_alloc)
		if h_err != nil {
			c.oom = true
			c.instantiation_depth -= 1
			return ct.TYPE_ERROR
		}
		copy(hb, args)
		active_entry.args_heap = hb
	}
	if _, a_err := append(&c.active_alias_insts, active_entry); a_err != nil {
		if active_entry.args_heap != nil {
			delete(active_entry.args_heap, c.heap_alloc)
		}
		c.oom = true
		c.instantiation_depth -= 1
		return ct.TYPE_ERROR
	}
	mapper, _ := ct.make_array_mapper(&c.store, tparams, args)
	res := instantiate_type(c, body_t, mapper)
	popped := pop(&c.active_alias_insts)
	if popped.args_heap != nil {
		delete(popped.args_heap, c.heap_alloc)
	}
	c.instantiation_depth -= 1

	if popped.dst != ct.TYPE_NONE {
		mb_mark := member_builder_push(c)
		_populate_alias_shell_from_type(c, popped.dst, res, mb_mark, 0)
		member_builder_freeze(c, popped.dst, mb_mark)
		member_builder_pop(c, mb_mark)
		if dh := ct.store_header(&c.store, popped.dst); dh != nil {
			dh.object_flags += {.Members_Resolved}
			dh.object_flags -= {.Contains_Type_Variables_Computed, .Contains_Type_Variables}
		}
		c.unpopulated_inst_shells -= 1
		res = popped.dst
	}

	if c.instantiation_limit_hits == hits_before &&
		!c.oom &&
		c.instantiation_count <= INSTANTIATION_COUNT_BUDGET &&
		c.resolving_type_alias_depth == 0 &&
		len(c.pending_deferred_types) == 0 {
		_alias_inst_cache_put(&c.alias_inst_cache, c.store.arena_alloc, sym_id, args, res)
		_record_alias_origin(c, res, sym_id, args)
	}
	return res
}

@(private = "file")
_populate_alias_shell_from_type :: proc(
	c: ^Checker,
	dst_id: ct.Type_Id,
	src_id_in: ct.Type_Id,
	mb_mark: Member_Builder_Mark,
	depth: int,
) {
	if depth >= 8 || dst_id == ct.TYPE_NONE || src_id_in == ct.TYPE_NONE || src_id_in == dst_id {
		return
	}
	src_id := src_id_in
	if ct.store_kind(&c.store, src_id) == .Mapped {
		src_id = resolve_mapped_type(c, src_id)
	}
	sk := ct.store_kind(&c.store, src_id)
	if sk == .Intersection {
		if inter := ct.store_intersection(&c.store, src_id); inter != nil && len(inter.types) > 0 {
			m_stack: [8]ct.Type_Id = ---
			members, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
			defer if m_heap {
				delete(members, c.heap_alloc)
			}
			for m in members {
				_populate_alias_shell_from_type(c, dst_id, m, mb_mark, depth + 1)
			}
		}
	} else if sk == .Object {
		ensure_object_members_resolved(c, src_id)
		if src_obj := ct.store_object(&c.store, src_id); src_obj != nil {
			props_stack: [16]ct.Prop_Info = ---
			props_snap, props_heap := _stack_or_heap_copy(ct.object_props(&c.store, src_obj), props_stack[:], c.heap_alloc)
			calls_stack: [8]ct.Sig_Id = ---
			calls_snap, calls_heap := _stack_or_heap_copy(ct.object_call_sigs(&c.store, src_obj), calls_stack[:], c.heap_alloc)
			ctors_stack: [8]ct.Sig_Id = ---
			ctors_snap, ctors_heap := _stack_or_heap_copy(ct.object_construct_sigs(&c.store, src_obj), ctors_stack[:], c.heap_alloc)
			idx_stack: [4]ct.Index_Info = ---
			idx_snap, idx_heap := _stack_or_heap_copy(ct.object_index_infos(&c.store, src_obj), idx_stack[:], c.heap_alloc)
			defer {
				if props_heap {
					delete(props_snap, c.heap_alloc)
				}
				if calls_heap {
					delete(calls_snap, c.heap_alloc)
				}
				if ctors_heap {
					delete(ctors_snap, c.heap_alloc)
				}
				if idx_heap {
					delete(idx_snap, c.heap_alloc)
				}
			}

			for p in props_snap {
				if _, exists := member_builder_find_prop(c, mb_mark, p.name); !exists {
					member_builder_push_prop_unique(c, p)
				}
			}
			for s in calls_snap {
				member_builder_add_call_sig(c, mb_mark, s)
			}
			for s in ctors_snap {
				member_builder_add_construct_sig(c, mb_mark, s)
			}
			for ii in idx_snap {
				member_builder_add_index_info(c, mb_mark, ii)
			}
		}
	}
}

// Beta-reduce conditional branch references to module/namespace-scoped generic type aliases
// (e.g. `VitestAssertion<A[K], R, T>`): substitute `mapper` directly into the alias type arguments
// BEFORE calling `_instantiate_type_alias_body` so `Alias_Inst_Cache` and `active_alias_insts`
// deduplicate and cycle-break on concrete arguments without building deep composite mappers!
@(private = "package", require_results)
_try_instantiate_alias_ref_with_mapper :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	ref: ^ast.Ts_Type_Reference,
	mapper: ct.Mapper_Id,
) -> (ct.Type_Id, bool) {
	sym_id, found := _resolve_type_name(c, file_id, ref.id, ast.ts_type_ref_name(ref))
	if !found || sym_id == binder.SYMBOL_ID_NONE {
		return ct.TYPE_NONE, false
	}
	if resolved, r_ok := _resolve_alias(c, sym_id); r_ok {
		sym_id = resolved
	}
	sym_id = binder.get_canonical_symbol(c.pb, sym_id)
	sym := binder.get_symbol(c.pb, sym_id)
	if sym == nil || (.Type_Alias not_in sym.flags) || _is_intrinsic_type_alias(c, sym) {
		return ct.TYPE_NONE, false
	}
	// Only beta-reduce module/namespace/global type aliases that cannot capture outer local type params.
	if sym.parent != binder.SYMBOL_ID_NONE {
		psym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, sym.parent))
		if psym == nil || (psym.flags & {.Value_Module, .Namespace_Module}) == {} {
			return ct.TYPE_NONE, false
		}
	}
	decl_node, decl_file := _find_type_alias_decl(c, sym)
	if decl_node == nil || decl_node.type_parameters == nil || len(decl_node.type_parameters.params) == 0 {
		return ct.TYPE_NONE, false
	}
	if c.resolving_type_alias_depth > 0 &&
		int(sym.id) < len(c.resolving_declared) && c.resolving_declared[sym.id] {
		return ct.TYPE_NONE, false
	}

	tp_stack: [8]ct.Type_Id = ---
	tparams: []ct.Type_Id
	tp_heap: bool
	if c.resolving_type_alias_depth > 0 && _tp_decl_refs_resolving_alias(c, decl_file, decl_node.type_parameters) {
		tparams, tp_heap = _register_type_param_shells_buf(c, decl_file, decl_node.type_parameters, tp_stack[:])
		_, _ = append(&c.pending_deferred_types, Pending_Deferred_Type{
			type_id   = ct.TYPE_NONE,
			file_id   = decl_file,
			node      = decl_node.type_parameters.id,
			kind      = .Object_Type_Param_Bounds,
			this_type = c.cur_this_type,
		})
	} else {
		tparams, tp_heap = _resolve_type_param_list_buf(c, decl_file, decl_node.type_parameters, tp_stack[:])
	}
	defer if tp_heap {
		delete(tparams, c.heap_alloc)
	}

	save_diags := c.diags
	c.diags = nil
	args_stack: [8]ct.Type_Id = ---
	args, args_heap, ok := _resolve_and_check_type_args_buf(c, file_id, ref.span, tparams, ref.type_arguments, args_stack[:])
	c.diags = save_diags
	defer if args_heap {
		delete(args, c.heap_alloc)
	}
	if !ok {
		return ct.TYPE_NONE, false
	}

	for a, i in args {
		args[i] = instantiate_type(c, a, mapper)
	}
	return _instantiate_type_alias_body(c, sym.id, tparams, args, file_id, ref.span), true
}

@(private = "file", require_results)
_is_intrinsic_type_alias :: proc(c: ^Checker, sym: ^binder.Check_Symbol) -> bool {
	decl, _ := _find_type_alias_decl(c, sym)
	if decl == nil {
		return false
	}
	_, is_intr := decl.type_annotation.(^ast.Ts_Intrinsic_Keyword)
	return is_intr
}

@(private = "file", require_results)
_eval_intrinsic_type_alias :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	sym: ^binder.Check_Symbol,
	ref: ^ast.Ts_Type_Reference,
) -> ct.Type_Id {
	return _eval_intrinsic_type_alias_args(c, file_id, sym, ref.type_arguments, ref.span)
}

@(private = "file", require_results)
_eval_intrinsic_type_alias_args :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	sym: ^binder.Check_Symbol,
	ta_node: ^ast.Ts_Type_Parameter_Instantiation,
	span: sp.Span,
) -> ct.Type_Id {
	if sym.name == c.atom_builtin_iterator_return {
		if ta_node != nil && len(ta_node.params) > 0 {
			emit_diag(c, file_id, span, diag.DIAG_T_TYPE_ARG_COUNT, "type_not_generic", "0 type arguments", "")
			return ct.TYPE_ERROR
		}
		return ct.TYPE_UNDEFINED if c.opts.strict else ct.TYPE_ANY
	}
	if ta_node == nil || len(ta_node.params) != 1 {
		emit_diag(c, file_id, span, diag.DIAG_T_TYPE_ARG_COUNT, "type_arg_count_mismatch")
		return ct.TYPE_ERROR
	}
	arg := get_type_from_type_node(c, file_id, ta_node.params[0])
	switch sym.name {
	case c.atom_uppercase, c.atom_lowercase, c.atom_capitalize, c.atom_uncapitalize:
		is_bare_infer := false
		if unwrapped := _unwrap_paren_type_ast_tn(ta_node.params[0]); unwrapped != nil {
			if inf, is_inf := unwrapped.(^ast.Ts_Infer_Type); is_inf && inf != nil && inf.type_parameter != nil && inf.type_parameter.constraint == nil {
				is_bare_infer = true
				if tp := ct.store_type_param(&c.store, arg); tp != nil {
					if tp.constraint == ct.TYPE_NONE {
						tp.constraint = ct.TYPE_STRING
					} else if tp.constraint != ct.TYPE_STRING {
						narrowed, _ := ct.make_intersection2(&c.store, tp.constraint, ct.TYPE_STRING)
						if tp2 := ct.store_type_param(&c.store, arg); tp2 != nil {
							tp2.constraint = narrowed
						}
					}
				}
			}
		}
		if !is_bare_infer && c.diags != nil {
			_check_string_mapping_arg_constraint(c, file_id, ast.ts_type_span(ta_node.params[0]), arg)
		}
		switch sym.name {
		case c.atom_uppercase:
			return _eval_string_mapping(c, .Uppercase, arg)
		case c.atom_lowercase:
			return _eval_string_mapping(c, .Lowercase, arg)
		case c.atom_capitalize:
			return _eval_string_mapping(c, .Capitalize, arg)
		case c.atom_uncapitalize:
			return _eval_string_mapping(c, .Uncapitalize, arg)
		}
	case c.atom_noinfer:
		sub, _ := ct.make_substitution_type(&c.store, arg, ct.TYPE_UNKNOWN, true)
		return sub
	}
	return arg
}

@(private = "package", require_results)
_eval_string_mapping :: proc(
	c: ^Checker,
	kind: ct.String_Mapping_Kind,
	target: ct.Type_Id,
) -> ct.Type_Id {
	return eval_string_mapping_type(c, kind, target)
}

@(private = "package", require_results)
_resolve_type_name :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	context_node: syntax.Node_Id,
	tn: ast.Ts_Type_Name,
) -> (binder.Symbol_Id, bool) {
	switch name in tn {
	case ^ast.Ident_Ref:
		if name == nil {
			return binder.SYMBOL_ID_NONE, false
		}
		atom, ok := lookup_pb_atom(c, name.name)
		if !ok {
			return binder.SYMBOL_ID_NONE, false
		}
		sym := binder.resolve_name(
			c.pb,
			file_id,
			context_node,
			atom,
			binder.SYMBOL_TYPE_MASK | binder.SYMBOL_NAMESPACE_MASK | {.Alias},
		)
		if sym == binder.SYMBOL_ID_NONE {
			return binder.SYMBOL_ID_NONE, false
		}
		return sym, true

	case ^ast.Ts_Qualified_Name:
		if name == nil || name.right == nil {
			return binder.SYMBOL_ID_NONE, false
		}
		left_sym, l_ok := _resolve_type_name(c, file_id, context_node, name.left)
		if !l_ok || left_sym == binder.SYMBOL_ID_NONE {
			// In TypeScript, `globalThis.<TypeName>` (when `globalThis` is not shadowed by a local
			// type/namespace) resolves `<TypeName>` directly in the global scope, bypassing local
			// declarations of the same name (e.g. `globalThis.ResponseInit`, `globalThis.Intl.DateTimeFormat`).
			if left_ident, is_id := name.left.(^ast.Ident_Ref); is_id && left_ident != nil && left_ident.name == "globalThis" {
				if right_atom, r_ok := lookup_pb_atom(c, name.right.name); r_ok {
					if g_sym, g_found := binder.symbol_table_pool_get(&c.pb.tables, c.pb.globals, right_atom); g_found {
						return binder.get_canonical_symbol(c.pb, g_sym), true
					}
				}
			}
			return binder.SYMBOL_ID_NONE, false
		}
		if resolved, r_ok := _resolve_alias(c, left_sym); r_ok {
			left_sym = resolved
		}
		left_sym = binder.get_canonical_symbol(c.pb, left_sym)
		ls := binder.get_symbol(c.pb, left_sym)
		if ls == nil || ls.exports == binder.SYMBOL_TABLE_ID_NONE {
			return binder.SYMBOL_ID_NONE, false
		}
		right_atom, r_ok := lookup_pb_atom(c, name.right.name)
		if !r_ok {
			return binder.SYMBOL_ID_NONE, false
		}
		if mem_sym, found := binder.symbol_table_pool_get(&c.pb.tables, ls.exports, right_atom); found {
			return binder.get_canonical_symbol(c.pb, mem_sym), true
		}
		return binder.SYMBOL_ID_NONE, false

	case ^ast.This_Expr:
		return binder.SYMBOL_ID_NONE, false
	}
	return binder.SYMBOL_ID_NONE, false
}

@(private = "file", require_results)
_type_from_type_query :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	n: ^ast.Ts_Type_Query,
) -> ct.Type_Id {
	if n == nil {
		return ct.TYPE_ERROR
	}
	res := ct.TYPE_ERROR
	switch q in n.expr_name {
	case ^ast.Ident_Ref:
		if q == nil {
			return ct.TYPE_ERROR
		}
		if q.name == "undefined" {
			return ct.TYPE_UNDEFINED if c.opts.strict_null_checks else ct.TYPE_ANY
		}
		atom, ok := lookup_pb_atom(c, q.name)
		if !ok {
			if q.name == "globalThis" {
				res = get_global_this_type(c)
				break
			}
			emit_diag(c, file_id, q.span, diag.DIAG_T_CANNOT_FIND_NAME, "cannot_find_name", "value", q.name)
			return ct.TYPE_ERROR
		}
		sym := binder.resolve_name(c.pb, file_id, n.id, atom, binder.SYMBOL_VALUE_MASK | {.Alias})
		if sym == binder.SYMBOL_ID_NONE {
			// Check if it resolves to an uninstantiated (type-only) namespace -> emit TS2708!
			ns_sym := binder.resolve_name(c.pb, file_id, n.id, atom, {.Namespace_Module, .Alias})
			if ns_sym != binder.SYMBOL_ID_NONE {
				emit_diag(c, file_id, q.span, diag.DIAG_T_TYPE_ONLY_VALUE, "cannot_use_namespace_as_value", "value", q.name)
				return ct.TYPE_ERROR
			}
			if q.name == "globalThis" {
				res = get_global_this_type(c)
				break
			}
			emit_diag(c, file_id, q.span, diag.DIAG_T_CANNOT_FIND_NAME, "cannot_find_name", "value", q.name)
			return ct.TYPE_ERROR
		}
		// Reject `typeof a` when `a` aliases an uninstantiated (type-only) namespace (`TS2708`).
		if srec := binder.get_symbol(c.pb, sym); srec != nil && (.Alias in srec.flags) && (srec.flags & binder.SYMBOL_VALUE_MASK) == {} {
			if target_sym, r_ok := _resolve_alias(c, sym); r_ok {
				if trec := binder.get_symbol(c.pb, target_sym); trec != nil &&
					(.Namespace_Module in trec.flags) && (trec.flags & binder.SYMBOL_VALUE_MASK) == {} {
					emit_diag(c, file_id, q.span, diag.DIAG_T_TYPE_ONLY_VALUE, "cannot_use_namespace_as_value", "value", q.name)
					return ct.TYPE_ERROR
				}
			}
		}
		decl_t := get_type_of_symbol(c, sym)
		res = get_flow_type_of_reference(c, file_id, q.id, sym, decl_t, check_da = false)

	case ^ast.Ts_Qualified_Name:
		res = _type_from_qualified_value_query(c, file_id, n.id, q)
		if res != ct.TYPE_ERROR && res != ct.TYPE_NONE && q != nil {
			res = _narrow_qualified_type_query(c, file_id, q, res)
		}

	case ^ast.This_Expr:
		decl_this := c.cur_this_type if c.cur_this_type != ct.TYPE_NONE else ct.TYPE_ANY
		res = get_flow_type_of_this(c, file_id, q, decl_this) if q != nil else decl_this

	case ^ast.Ts_Import_Type:
		res = _type_from_import_type(c, file_id, q, true)
	}

	// TS 4.7 instantiation type query (`typeof fn<A, B>`): instantiate generic call/construct signatures!
	if n.type_arguments != nil && len(n.type_arguments.params) > 0 && res != ct.TYPE_ERROR && res != ct.TYPE_ANY && res != ct.TYPE_NONE {
		return _instantiate_type_query_args(c, file_id, res, n.type_arguments, n.span)
	}
	return res
}

@(private = "file", require_results)
_narrow_qualified_type_query :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	qn: ^ast.Ts_Qualified_Name,
	prop_t: ct.Type_Id,
) -> ct.Type_Id {
	// Reconstruct stack-local `Static_Member_Expr` chain rooted at `qn.id` so `get_flow_type_of_member`
	// applies control-flow narrowing for `typeof x.p` / `typeof x.a.b` / `typeof this.p`!
	MAX_CHAIN :: 8
	props: [MAX_CHAIN]ast.Ident_Name = ---
	n_props := 0
	cur: ast.Ts_Type_Name = qn
	base_ident: ^ast.Ident_Ref
	base_this: ^ast.This_Expr
	for {
		switch v in cur {
		case ^ast.Ts_Qualified_Name:
			if v == nil || v.right == nil || n_props >= MAX_CHAIN {
				return prop_t
			}
			props[n_props] = ast.Ident_Name{span = v.right.span, id = v.right.id, name = v.right.name}
			n_props += 1
			cur = v.left
			continue
		case ^ast.Ident_Ref:
			base_ident = v
		case ^ast.This_Expr:
			base_this = v
		}
		break
	}
	if n_props == 0 || (base_ident == nil && base_this == nil) {
		return prop_t
	}
	members: [MAX_CHAIN]ast.Static_Member_Expr = ---
	cur_expr: ast.Expr
	if base_ident != nil {
		cur_expr = base_ident
	} else {
		cur_expr = base_this
	}
	// Build bottom-up from innermost (`n_props - 1`) to outermost (`0`), placing `qn.id` on outermost!
	for i := n_props - 1; i >= 0; i -= 1 {
		members[i] = ast.Static_Member_Expr{
			id       = qn.id if i == 0 else syntax.NODE_ID_NONE,
			object   = cur_expr,
			property = props[i],
		}
		cur_expr = &members[i]
	}
	return get_flow_type_of_member(c, file_id, &members[0], prop_t)
}

@(private = "file", require_results)
_instantiate_type_query_args :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	base_t: ct.Type_Id,
	ta_node: ^ast.Ts_Type_Parameter_Instantiation,
	span: sp.Span,
) -> ct.Type_Id {
	if ta_node == nil || len(ta_node.params) == 0 {
		return base_t
	}
	call_buf: _Sig_Buf
	defer _sig_buf_destroy(&call_buf)
	_collect_signatures_buf(c, base_t, false, &call_buf)
	ctor_buf: _Sig_Buf
	defer _sig_buf_destroy(&ctor_buf)
	_collect_signatures_buf(c, base_t, true, &ctor_buf)

	call_sigs := _sig_buf_slice(&call_buf)
	ctor_sigs := _sig_buf_slice(&ctor_buf)

	provided := len(ta_node.params)
	inst_calls, e1 := make([dynamic]ct.Sig_Id, 0, len(call_sigs), c.heap_alloc)
	inst_ctors, e2 := make([dynamic]ct.Sig_Id, 0, len(ctor_sigs), c.heap_alloc)
	if e1 != nil || e2 != nil {
		delete(inst_calls)
		delete(inst_ctors)
		return ct.TYPE_ERROR
	}
	defer {
		delete(inst_calls)
		delete(inst_ctors)
	}

	any_generic := false
	matched_any := false
	for sid in call_sigs {
		s := ct.store_signature(&c.store, sid)
		if s == nil || len(s.type_params) == 0 {
			continue
		}
		any_generic = true
		tp_stack: [8]ct.Type_Id = ---
		tparams, tp_heap := _stack_or_heap_copy(s.type_params, tp_stack[:], c.heap_alloc)
		min_tp := 0
		for tp in tparams {
			if tpd := ct.store_type_param(&c.store, tp); tpd == nil || tpd.default_type == ct.TYPE_NONE {
				min_tp += 1
			}
		}
		if provided >= min_tp && provided <= len(tparams) {
			ta_stack: [8]ct.Type_Id = ---
			targs, ta_heap, ok := _resolve_and_check_type_args_buf(c, file_id, span, tparams, ta_node, ta_stack[:], report = len(call_sigs) == 1)
			if ok {
				mapper, _ := ct.make_array_mapper(&c.store, tparams, targs)
				_, _ = append(&inst_calls, instantiate_signature(c, sid, mapper, true))
				matched_any = true
			}
			if ta_heap {
				delete(targs, c.heap_alloc)
			}
		}
		if tp_heap {
			delete(tparams, c.heap_alloc)
		}
	}
	for sid in ctor_sigs {
		s := ct.store_signature(&c.store, sid)
		if s == nil || len(s.type_params) == 0 {
			continue
		}
		any_generic = true
		tp_stack: [8]ct.Type_Id = ---
		tparams, tp_heap := _stack_or_heap_copy(s.type_params, tp_stack[:], c.heap_alloc)
		min_tp := 0
		for tp in tparams {
			if tpd := ct.store_type_param(&c.store, tp); tpd == nil || tpd.default_type == ct.TYPE_NONE {
				min_tp += 1
			}
		}
		if provided >= min_tp && provided <= len(tparams) {
			ta_stack: [8]ct.Type_Id = ---
			targs, ta_heap, ok := _resolve_and_check_type_args_buf(c, file_id, span, tparams, ta_node, ta_stack[:], report = len(ctor_sigs) == 1)
			if ok {
				mapper, _ := ct.make_array_mapper(&c.store, tparams, targs)
				_, _ = append(&inst_ctors, instantiate_signature(c, sid, mapper, true))
				matched_any = true
			}
			if ta_heap {
				delete(targs, c.heap_alloc)
			}
		}
		if tp_heap {
			delete(tparams, c.heap_alloc)
		}
	}

	if !any_generic {
		emit_diag(c, file_id, span, diag.DIAG_T_TYPE_ARG_COUNT, "type_not_generic", "0 type arguments", type_string(c, base_t))
		return ct.TYPE_ERROR
	}
	if !matched_any {
		// Fall back to reporting the mismatch against the first generic signature.
		first_sid := ct.SIG_ID_NONE
		for sid in call_sigs {
			if s := ct.store_signature(&c.store, sid); s != nil && len(s.type_params) > 0 {
				first_sid = sid
				break
			}
		}
		if first_sid == ct.SIG_ID_NONE {
			for sid in ctor_sigs {
				if s := ct.store_signature(&c.store, sid); s != nil && len(s.type_params) > 0 {
					first_sid = sid
					break
				}
			}
		}
		if first_sid != ct.SIG_ID_NONE {
			if s := ct.store_signature(&c.store, first_sid); s != nil {
				tp_stack: [8]ct.Type_Id = ---
				tparams, tp_heap := _stack_or_heap_copy(s.type_params, tp_stack[:], c.heap_alloc)
				ta_stack: [8]ct.Type_Id = ---
				targs, ta_heap, _ := _resolve_and_check_type_args_buf(c, file_id, span, tparams, ta_node, ta_stack[:], report = true)
				if ta_heap {
					delete(targs, c.heap_alloc)
				}
				if tp_heap {
					delete(tparams, c.heap_alloc)
				}
			}
		}
		return ct.TYPE_ERROR
	}

	obj_id, o_err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	if o_err != nil {
		return ct.TYPE_ERROR
	}
	mb_mark := member_builder_push(c, obj_id)
	defer member_builder_pop(c, mb_mark)
	for sid in inst_calls {
		member_builder_add_call_sig(c, mb_mark, sid)
	}
	for sid in inst_ctors {
		member_builder_add_construct_sig(c, mb_mark, sid)
	}
	// Preserve any static/own properties from `base_t` when it is an object type.
	if ct.store_kind(&c.store, base_t) == .Object {
		ensure_object_members_resolved(c, base_t)
		if bobj := ct.store_object(&c.store, base_t); bobj != nil {
			bprops := ct.object_props(&c.store, bobj)
			for i in 0 ..< len(bprops) {
				member_builder_add_prop(c, mb_mark, ct.object_props(&c.store, ct.store_object(&c.store, base_t))[i])
			}
		}
	}
	member_builder_freeze(c, obj_id, mb_mark)
	return obj_id
}

@(private = "file", require_results)
_type_from_qualified_value_query :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	context_node: syntax.Node_Id,
	qn: ^ast.Ts_Qualified_Name,
) -> ct.Type_Id {
	if qn == nil || qn.right == nil {
		return ct.TYPE_ERROR
	}
	base_t := ct.TYPE_ERROR
	switch l in qn.left {
	case ^ast.Ident_Ref:
		if l != nil {
			if atom, ok := lookup_pb_atom(c, l.name); ok {
				sym := binder.resolve_name(c.pb, file_id, context_node, atom, binder.SYMBOL_VALUE_MASK | {.Alias})
				if sym != binder.SYMBOL_ID_NONE {
					base_t = get_type_of_symbol(c, sym)
				} else if l.name == "globalThis" {
					base_t = get_global_this_type(c)
				} else {
					emit_diag(c, file_id, l.span, diag.DIAG_T_CANNOT_FIND_NAME, "cannot_find_name", "value", l.name)
					return ct.TYPE_ERROR
				}
			} else if l.name == "globalThis" {
				base_t = get_global_this_type(c)
			} else {
				emit_diag(c, file_id, l.span, diag.DIAG_T_CANNOT_FIND_NAME, "cannot_find_name", "value", l.name)
				return ct.TYPE_ERROR
			}
		}
	case ^ast.Ts_Qualified_Name:
		base_t = _type_from_qualified_value_query(c, file_id, context_node, l)
	case ^ast.This_Expr:
		base_t = c.cur_this_type if c.cur_this_type != ct.TYPE_NONE else ct.TYPE_ANY
	}
	if base_t == ct.TYPE_ERROR || base_t == ct.TYPE_ANY {
		return base_t
	}
	prop_atom := intern_str(c, qn.right.name)
	if prop, ok := get_property_of_type(c, base_t, prop_atom); ok {
		return prop.type_id
	}
	emit_diag(c, file_id, qn.right.span, diag.DIAG_T_PROPERTY_NOT_EXIST, "property_not_exist", type_string(c, base_t), qn.right.name)
	return ct.TYPE_ERROR
}

@(private = "file", require_results)
_type_from_type_operator :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	n: ^ast.Ts_Type_Operator,
) -> ct.Type_Id {
	if n == nil {
		return ct.TYPE_ERROR
	}
	switch n.op {
	case .Keyof:
		target := get_type_from_type_node(c, file_id, n.type_annotation)
		return get_index_type_of(c, target)
	case .Readonly:
		if arr, is_arr := n.type_annotation.(^ast.Ts_Array_Type); is_arr && arr != nil {
			return _type_from_array_type(c, file_id, arr, true)
		}
		if tup, is_tup := n.type_annotation.(^ast.Ts_Tuple_Type); is_tup && tup != nil {
			return _type_from_tuple_type(c, file_id, tup, true)
		}
		inner := get_type_from_type_node(c, file_id, n.type_annotation)
		if elem, _, is_arr := get_array_element_type(c, inner); is_arr {
			return make_array_type(c, elem, true)
		}
		if tup := ct.store_tuple(&c.store, inner); tup != nil {
			ro, _ := ct.make_tuple_type(&c.store, tup.elem_types, tup.elem_flags, tup.elem_names, true)
			return ro
		}
		return inner
	case .Unique:
		if cached := _get_cached_node_type(c, file_id, n.id); cached != ct.TYPE_NONE && ct.store_kind(&c.store, cached) == .Unique_Symbol {
			return cached
		}
		sym_id := _node_symbol(c, file_id, n.id)
		if sym_id == binder.SYMBOL_ID_NONE {
			if f := binder.get_file(c.pb, file_id); f != nil && int(n.id) < len(f.parents) {
				cur_id := f.parents[n.id]
				for step := 0; cur_id != syntax.NODE_ID_NONE && int(cur_id) < len(f.nodes) && step < 8; step += 1 {
					#partial switch par in f.nodes[cur_id] {
					case ^ast.Ts_Parenthesized_Type:
						cur_id = f.parents[cur_id] if int(cur_id) < len(f.parents) else syntax.NODE_ID_NONE
						continue
					case ^ast.Variable_Declarator:
						if par != nil {
							sym_id = _node_symbol(c, file_id, par.id)
						}
					case ^ast.Property_Definition:
						if par != nil {
							sym_id = _node_symbol(c, file_id, par.id)
						}
					case ^ast.Ts_Property_Signature:
						if par != nil {
							sym_id = _node_symbol(c, file_id, par.id)
						}
					case ^ast.Method_Definition:
						if par != nil {
							sym_id = _node_symbol(c, file_id, par.id)
						}
					case ^ast.Ts_Method_Signature:
						if par != nil {
							sym_id = _node_symbol(c, file_id, par.id)
						}
					case ^ast.Ts_Type_Alias_Declaration:
						if par != nil {
							sym_id = _node_symbol(c, file_id, par.id)
						}
					case ^ast.Formal_Parameter:
						if par != nil {
							sym_id = _node_symbol(c, file_id, par.id)
						}
					}
					break
				}
			}
		}
		if sym_id != binder.SYMBOL_ID_NONE {
			sym_id = binder.get_canonical_symbol(c.pb, sym_id)
			if int(sym_id) < len(c.symbol_types) && c.symbol_types[sym_id] != ct.TYPE_NONE &&
				ct.store_kind(&c.store, c.symbol_types[sym_id]) == .Unique_Symbol {
				us := c.symbol_types[sym_id]
				_cache_node_type(c, file_id, n.id, us)
				return us
			}
			if int(sym_id) < len(c.declared_types) && c.declared_types[sym_id] != ct.TYPE_NONE &&
				ct.store_kind(&c.store, c.declared_types[sym_id]) == .Unique_Symbol {
				us := c.declared_types[sym_id]
				_cache_node_type(c, file_id, n.id, us)
				return us
			}
		}
		name := str.ATOM_NONE
		if sym := binder.get_symbol(c.pb, sym_id); sym != nil {
			name = sym.name
			if sym.parent != binder.SYMBOL_ID_NONE {
				if parent_sym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, sym.parent)); parent_sym != nil &&
					atom_str(c, parent_sym.name) == "SymbolConstructor" {
					prop_s := atom_str(c, sym.name)
					if len(prop_s) > 0 && len(prop_s) < 56 {
						qbuf: [64]u8 = ---
						copy(qbuf[:7], "Symbol.")
						copy(qbuf[7:7 + len(prop_s)], prop_s)
						name = intern_str(c, string(qbuf[:7 + len(prop_s)]))
					}
				}
			}
		}
		us, _ := ct.make_unique_symbol(&c.store, name, sym_id)
		_cache_node_type(c, file_id, n.id, us)
		return us
	}
	return ct.TYPE_ERROR
}

// Evaluate `keyof T` concretely when possible, or return a deferred `Index` type.
// Under active conditional-branch flow narrowing (`c.cond_flow_active_len > 0`), preserve
// non-`NoInfer` `.Substitution(T, C)` targets when `C` contributes keys (`keyof C != never`).
@(require_results)
get_index_type_of :: proc(c: ^Checker, target: ct.Type_Id) -> ct.Type_Id {
	if c != nil && c.cond_flow_active_len > 0 && ct.store_kind(&c.store, target) == .Substitution {
		if sub := ct.store_substitution(&c.store, target); sub != nil && !sub.is_no_infer &&
			sub.constraint != ct.TYPE_NONE && sub.constraint != ct.TYPE_UNKNOWN {
			if eval_keyof_type(c, sub.constraint) != ct.TYPE_NEVER {
				idx, _ := ct.make_index_type(&c.store, target)
				return idx
			}
		}
	}
	return eval_keyof_type(c, target)
}

// Evaluate `T[K]` concretely when possible, or return a deferred `Indexed_Access` type.
@(require_results)
get_indexed_access_type :: proc(c: ^Checker, obj_t, idx_t: ct.Type_Id) -> ct.Type_Id {
	return eval_indexed_access_type(c, obj_t, idx_t)
}

@(private = "package", require_results)
_tuple_elem_type_at_index :: proc(
	c: ^Checker,
	tup: ^ct.Tuple_Data,
	idx: int,
) -> (ct.Type_Id, bool, bool) {
	for i in 0 ..< len(tup.elem_types) {
		f := tup.elem_flags[i]
		if .Rest in f || .Variadic in f {
			et := tup.elem_types[i]
			if .Variadic in f {
				if arr_el, _, ok := get_array_element_type(c, et); ok {
					et = arr_el
				}
			}
			if c.opts.no_unchecked_indexed_access && c.opts.strict_null_checks {
				et, _ = ct.make_union2(&c.store, et, ct.TYPE_UNDEFINED)
			}
			return et, true, true
		}
		if i == idx {
			et := tup.elem_types[i]
			opt := .Optional in f
			if opt && c.opts.strict_null_checks {
				et, _ = ct.make_union2(&c.store, et, ct.TYPE_UNDEFINED)
			}
			return et, opt, true
		}
	}
	return ct.TYPE_NONE, false, false
}

@(private = "package", require_results)
_is_top_level_type_alias_node :: proc(c: ^Checker, file_id: binder.File_Id, node_id: syntax.Node_Id) -> bool {
	if c == nil || c.pb == nil || file_id == binder.FILE_ID_NONE || node_id == syntax.NODE_ID_NONE {
		return false
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || int(node_id) >= len(f.parents) {
		return false
	}
	cur := f.parents[node_id]
	for steps := 0; cur != syntax.NODE_ID_NONE && int(cur) < len(f.nodes) && steps < 24; steps += 1 {
		#partial switch _ in f.nodes[cur] {
		case ^ast.Ts_Type_Alias_Declaration:
			return true
		case ^ast.Class_Node, ^ast.Ts_Interface_Declaration, ^ast.Object_Expr:
			return false
		}
		if int(cur) >= len(f.parents) {
			break
		}
		cur = f.parents[cur]
	}
	return false
}

@(private = "file", require_results)
_type_from_conditional_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	n: ^ast.Ts_Conditional_Type,
) -> ct.Type_Id {
	if n == nil {
		return ct.TYPE_ERROR
	}
	can_cache := (c.diags != nil || !c.has_diag_bag || file_id != c.cur_file) &&
		c.cond_flow_active_len == 0 &&
		(c.cur_this_type == ct.TYPE_NONE || _is_top_level_type_alias_node(c, file_id, n.id))
	if can_cache {
		if cached := _get_cached_node_type(c, file_id, n.id); cached != ct.TYPE_NONE {
			return cached
		}
	}
	hits_before := c.instantiation_limit_hits
	res := _build_conditional_from_ast(c, file_id, n)
	if can_cache && res != ct.TYPE_NONE && res != ct.TYPE_ERROR && !c.oom && c.instantiation_limit_hits == hits_before {
		_cache_node_type(c, file_id, n.id, res)
	}
	return res
}

@(require_results)
evaluate_conditional_type :: proc(c: ^Checker, cond_id: ct.Type_Id) -> ct.Type_Id {
	return eval_conditional_type(c, cond_id)
}

@(private = "package", require_results)
_resolve_non_generic_mapped_alias :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	sym_id: binder.Symbol_Id,
	n: ^ast.Ts_Mapped_Type,
) -> ct.Type_Id {
	if n == nil || n.type_parameter == nil {
		return ct.TYPE_ERROR
	}
	tp_id := _get_or_make_type_param(c, file_id, n.type_parameter)
	constraint_t := ct.TYPE_NONE
	homomorphic_src := ct.TYPE_NONE
	direct_keyof := false
	if n.type_parameter.constraint != nil {
		if op, is_op := n.type_parameter.constraint.(^ast.Ts_Type_Operator); is_op && op != nil && op.op == .Keyof {
			homomorphic_src = get_type_from_type_node(c, file_id, op.type_annotation)
			direct_keyof = true
			if n.name_type == nil {
				hs := _unwrap_algebra_wrapper_pkg(c, homomorphic_src)
				hk := ct.store_kind(&c.store, hs)
				if hk == .Object || (hk == .Mapped && !could_contain_type_variables(c, hs)) {
					constraint_t, _ = ct.make_index_type(&c.store, hs)
				} else {
					constraint_t = get_index_type_of(c, homomorphic_src)
				}
			} else {
				constraint_t = get_index_type_of(c, homomorphic_src)
			}
		} else {
			constraint_t = get_type_from_type_node(c, file_id, n.type_parameter.constraint)
		}
	}
	name_t := ct.TYPE_NONE
	if n.name_type != nil {
		name_t = get_type_from_type_node(c, file_id, n.name_type)
	}
	ro_mod := _mapped_mod_from_ast(n.readonly)
	opt_mod := _mapped_mod_from_ast(n.optional)

	mapped_id, _ := ct.make_mapped_type(&c.store, ct.Mapped_Data{
		decl            = binder.Node_Ref{file = file_id, node = n.id},
		type_param      = tp_id,
		constraint_type = constraint_t,
		name_type       = name_t,
		template_type   = ct.TYPE_NONE,
		readonly_mod    = ro_mod,
		optional_mod    = opt_mod,
	})
	// Register the `.Mapped` shell in `c.declared_types[sym_id]` BEFORE resolving its template
	// so recursive/mutually-recursive aliases (`JsonObject <-> JsonValue`, `DependencyOverrides`)
	// resolve back to `mapped_id` cleanly without triggering `T3157 circular_type`.
	if sym_id != binder.SYMBOL_ID_NONE && int(sym_id) < len(c.declared_types) {
		c.declared_types[sym_id] = mapped_id
	}

	if n.type_annotation != nil && _type_node_refs_resolving_alias(c, file_id, n.type_annotation) {
		if md_rec := ct.store_mapped(&c.store, mapped_id); md_rec != nil {
			md_rec.is_recursive = true
		}
		if homomorphic_src != ct.TYPE_NONE && !direct_keyof {
			_steady_type_map_put(&c.mapped_homomorphic_src, mapped_id, homomorphic_src)
		}
		_, _ = append(&c.pending_deferred_types, Pending_Deferred_Type{
			type_id   = mapped_id,
			file_id   = file_id,
			node      = n.id,
			kind      = .Type_Literal,
			this_type = c.cur_this_type,
		})
		return mapped_id
	}

	tmpl_t := ct.TYPE_ANY
	if n.type_annotation != nil {
		// Inside a homomorphic mapped type `{ [K in keyof T]: ... }` (without `as` remapping)
		// where `T` is constrained to an array or tuple type, TypeScript narrows `K`'s implied
		// constraint within the template to `keyof T & (number | `${number}`)`.
		// Keep this tightened constraint on the mapped type's local `K` parameter so deferred
		// `pending_constraint_checks` (e.g. `type T21<T extends unknown[]> = { [K in keyof T]: T20<K> }`)
		// also observe it (while `data.constraint_type` remains `keyof T`).
		if direct_keyof && n.name_type == nil && homomorphic_src != ct.TYPE_NONE &&
			ct.store_kind(&c.store, homomorphic_src) == .Type_Parameter {
			if src_con := get_type_param_constraint(c, homomorphic_src); src_con != ct.TYPE_NONE && _is_all_array_or_tuple_type(c, src_con, 0) {
				if tpd := ct.store_type_param(&c.store, tp_id); tpd != nil {
					orig_con := tpd.constraint
					num_str := _make_numeric_string_template_type(c)
					arr_keys, _ := ct.make_union2(&c.store, ct.TYPE_NUMBER, num_str)
					tight_con := arr_keys
					if orig_con != ct.TYPE_NONE {
						tight_con, _ = ct.make_intersection2(&c.store, orig_con, arr_keys)
					}
					if tpd2 := ct.store_type_param(&c.store, tp_id); tpd2 != nil {
						tpd2.constraint = tight_con
					}
				}
			}
		}
		tmpl_t = get_type_from_type_node(c, file_id, n.type_annotation)
	}
	if md := ct.store_mapped(&c.store, mapped_id); md != nil {
		md.template_type = tmpl_t
	}
	if mh := ct.store_header(&c.store, mapped_id); mh != nil {
		mh.object_flags -= {.Contains_Type_Variables_Computed, .Contains_Type_Variables}
	}
	return eval_mapped_type_or_defer(c, mapped_id, homomorphic_src, direct_keyof)
}

@(private = "file", require_results)
_type_from_mapped_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	n: ^ast.Ts_Mapped_Type,
) -> ct.Type_Id {
	if n == nil || n.type_parameter == nil {
		return ct.TYPE_ERROR
	}
	can_cache := (c.diags != nil || !c.has_diag_bag || file_id != c.cur_file) && c.resolving_type_alias_depth == 0 &&
		c.cond_flow_active_len == 0 &&
		(c.cur_this_type == ct.TYPE_NONE || _is_top_level_type_alias_node(c, file_id, n.id))
	if can_cache {
		if cached := _get_cached_node_type(c, file_id, n.id); cached != ct.TYPE_NONE {
			return cached
		}
	}
	hits_before := c.instantiation_limit_hits
	tp_id := _get_or_make_type_param(c, file_id, n.type_parameter)
	constraint_t := ct.TYPE_NONE
	homomorphic_src := ct.TYPE_NONE
	direct_keyof := false
	if n.type_parameter.constraint != nil {
		if op, is_op := n.type_parameter.constraint.(^ast.Ts_Type_Operator); is_op && op != nil && op.op == .Keyof {
			homomorphic_src = get_type_from_type_node(c, file_id, op.type_annotation)
			direct_keyof = true
			if n.name_type == nil {
				hs := _unwrap_algebra_wrapper_pkg(c, homomorphic_src)
				hk := ct.store_kind(&c.store, hs)
				if hk == .Object || (hk == .Mapped && !could_contain_type_variables(c, hs)) {
					constraint_t, _ = ct.make_index_type(&c.store, hs)
				} else {
					constraint_t = get_index_type_of(c, homomorphic_src)
				}
			} else {
				constraint_t = get_index_type_of(c, homomorphic_src)
			}
		} else {
			constraint_t = get_type_from_type_node(c, file_id, n.type_parameter.constraint)
		}
	}
	name_t := ct.TYPE_NONE
	if n.name_type != nil {
		name_t = get_type_from_type_node(c, file_id, n.name_type)
	}
	ro_mod := _mapped_mod_from_ast(n.readonly)
	opt_mod := _mapped_mod_from_ast(n.optional)

	// Defer mapped type template resolution inside recursive aliases
	// (e.g. `type DeepReadonly<T> = { readonly [P in keyof T]: DeepReadonly<T[P]> }`,
	// `type JsonifiableObject = { [K in string]: Jsonifiable | undefined } | { toJSON: ... }`).
	if c.resolving_type_alias_depth > 0 && n.type_annotation != nil &&
		_type_node_refs_resolving_alias(c, file_id, n.type_annotation) {
		mapped_id, _ := ct.make_mapped_type(&c.store, ct.Mapped_Data{
			decl            = binder.Node_Ref{file = file_id, node = n.id},
			type_param      = tp_id,
			constraint_type = constraint_t,
			name_type       = name_t,
			template_type   = ct.TYPE_NONE,
			readonly_mod    = ro_mod,
			optional_mod    = opt_mod,
			is_recursive    = true,
		})
		if homomorphic_src != ct.TYPE_NONE && !direct_keyof {
			_steady_type_map_put(&c.mapped_homomorphic_src, mapped_id, homomorphic_src)
		}
		_, _ = append(&c.pending_deferred_types, Pending_Deferred_Type{
			type_id   = mapped_id,
			file_id   = file_id,
			node      = n.id,
			kind      = .Type_Literal,
			this_type = c.cur_this_type,
		})
		return mapped_id
	}

	tmpl_t := ct.TYPE_ANY
	if n.type_annotation != nil {
		// Inside a homomorphic mapped type `{ [K in keyof T]: ... }` (without `as` remapping)
		// where `T` is constrained to an array or tuple type, TypeScript narrows `K`'s implied
		// constraint within the template to `keyof T & (number | `${number}`)`.
		// Keep this tightened constraint on the mapped type's local `K` parameter so deferred
		// `pending_constraint_checks` (e.g. `type T21<T extends unknown[]> = { [K in keyof T]: T20<K> }`)
		// also observe it (while `data.constraint_type` remains `keyof T`).
		if direct_keyof && n.name_type == nil && homomorphic_src != ct.TYPE_NONE &&
			ct.store_kind(&c.store, homomorphic_src) == .Type_Parameter {
			if src_con := get_type_param_constraint(c, homomorphic_src); src_con != ct.TYPE_NONE && _is_all_array_or_tuple_type(c, src_con, 0) {
				if tpd := ct.store_type_param(&c.store, tp_id); tpd != nil {
					orig_con := tpd.constraint
					num_str := _make_numeric_string_template_type(c)
					arr_keys, _ := ct.make_union2(&c.store, ct.TYPE_NUMBER, num_str)
					tight_con := arr_keys
					if orig_con != ct.TYPE_NONE {
						tight_con, _ = ct.make_intersection2(&c.store, orig_con, arr_keys)
					}
					if tpd2 := ct.store_type_param(&c.store, tp_id); tpd2 != nil {
						tpd2.constraint = tight_con
					}
				}
			}
		}
		tmpl_t = get_type_from_type_node(c, file_id, n.type_annotation)
	}

	mapped_id, _ := ct.make_mapped_type(&c.store, ct.Mapped_Data{
		decl            = binder.Node_Ref{file = file_id, node = n.id},
		type_param      = tp_id,
		constraint_type = constraint_t,
		name_type       = name_t,
		template_type   = tmpl_t,
		readonly_mod    = ro_mod,
		optional_mod    = opt_mod,
	})
	res := eval_mapped_type_or_defer(c, mapped_id, homomorphic_src, direct_keyof)
	if can_cache && res != ct.TYPE_NONE && res != ct.TYPE_ERROR && !c.oom && c.instantiation_limit_hits == hits_before {
		_cache_node_type(c, file_id, n.id, res)
	}
	return res
}

@(private = "package")
_populate_deferred_mapped_template :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	mapped_id: ct.Type_Id,
	node_id: syntax.Node_Id,
) {
	md := ct.store_mapped(&c.store, mapped_id)
	if md == nil || md.template_type != ct.TYPE_NONE {
		return
	}
	mh := ct.store_header(&c.store, mapped_id)
	if mh == nil || (.Members_Resolving in mh.object_flags) {
		// Re-entrant lookup while this mapped template is actively being populated:
		// leave `template_type == TYPE_NONE` so callers refuse to cache partial/poisoned results!
		return
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || int(node_id) >= len(f.nodes) {
		md.template_type = ct.TYPE_ANY
		return
	}
	n, ok := f.nodes[node_id].(^ast.Ts_Mapped_Type)
	if !ok || n == nil || n.type_annotation == nil {
		md.template_type = ct.TYPE_ANY
		return
	}
	// Mark `.Members_Resolving` (instead of setting `template_type = TYPE_ANY`) so re-entrant
	// queries never permanently poison `c.mapped_inst_cache` or `c.lazy_mapped_props` with `any`!
	mh.object_flags += {.Members_Resolving}
	tmpl_t := get_type_from_type_node(c, file_id, n.type_annotation)
	if mh2 := ct.store_header(&c.store, mapped_id); mh2 != nil {
		mh2.object_flags -= {.Members_Resolving, .Contains_Type_Variables_Computed, .Contains_Type_Variables}
	}
	if md2 := ct.store_mapped(&c.store, mapped_id); md2 != nil {
		md2.template_type = tmpl_t
		md2.resolved_object = ct.TYPE_NONE
	}
}

@(private = "file", require_results)
_mapped_mod_from_ast :: proc "contextless" (m: ast.Ts_Mapped_Type_Modifier) -> ct.Mapped_Mod_Kind {
	switch m {
	case .None:
		return .None
	case .True, .Plus:
		return .Add
	case .Minus:
		return .Remove
	}
	return .None
}

@(private = "package", require_results)
_ensure_mapped_template_populated :: proc(c: ^Checker, mapped_id: ct.Type_Id) -> ^ct.Mapped_Data {
	md := ct.store_mapped(&c.store, mapped_id)
	if md == nil {
		return nil
	}
	if md.template_type == ct.TYPE_NONE {
		if md.origin != ct.TYPE_NONE && md.origin != mapped_id {
			orig_md := _ensure_mapped_template_populated(c, md.origin)
			md = ct.store_mapped(&c.store, mapped_id)
			if md != nil && orig_md != nil && orig_md.template_type != ct.TYPE_NONE {
				md.template_type = orig_md.template_type
				if mh := ct.store_header(&c.store, mapped_id); mh != nil {
					mh.object_flags -= {.Contains_Type_Variables_Computed, .Contains_Type_Variables}
				}
			}
		} else if md.decl != binder.NODE_REF_NONE {
			_populate_deferred_mapped_template(c, md.decl.file, mapped_id, md.decl.node)
			md = ct.store_mapped(&c.store, mapped_id)
		}
	}
	return md
}

// Evaluate a Mapped type into a concrete Object, Tuple, or Array when concrete.
@(require_results)
resolve_mapped_type :: proc(c: ^Checker, mapped_id: ct.Type_Id) -> ct.Type_Id {
	_ = _ensure_mapped_template_populated(c, mapped_id)
	return eval_mapped_type(c, mapped_id)
}

@(private = "file", require_results)
_type_from_template_literal_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	n: ^ast.Ts_Template_Literal_Type,
) -> ct.Type_Id {
	if n == nil || len(n.quasis) == 0 {
		return ct.TYPE_STRING
	}
	texts_stack: [9]string = ---
	texts, texts_heap := _stack_or_heap_alloc(string, texts_stack[:], len(n.quasis), c.heap_alloc)
	defer if texts_heap {
		delete(texts, c.heap_alloc)
	}
	for &q, i in n.quasis {
		texts[i] = string(q.cooked)
	}
	types_stack: [8]ct.Type_Id = ---
	types, types_heap := _stack_or_heap_alloc(ct.Type_Id, types_stack[:], len(n.types), c.heap_alloc)
	defer if types_heap {
		delete(types, c.heap_alloc)
	}
	for t, i in n.types {
		types[i] = get_type_from_type_node(c, file_id, t)
		if c.diags != nil {
			_check_template_literal_placeholder(c, file_id, ast.ts_type_span(t), types[i])
		}
	}
	return eval_template_literal_type(c, texts, types, n.span)
}

@(private = "file", require_results)
_type_from_import_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	n: ^ast.Ts_Import_Type,
	is_typeof: bool,
) -> ct.Type_Id {
	if n == nil || n.source == nil {
		return ct.TYPE_ERROR
	}
	spec := string(n.source.value)
	target_file, has_edge := binder.program_binder_get_module_edge(c.pb, file_id, spec)
	amb_mod := binder.SYMBOL_ID_NONE
	if has_edge {
		tf := binder.get_file(c.pb, target_file)
		if tf == nil || (tf.module_symbol == binder.SYMBOL_ID_NONE && tf.export_assignment == binder.SYMBOL_ID_NONE) {
			amb_mod = binder.get_ambient_module(c.pb, spec)
		}
	} else {
		amb_mod = binder.get_ambient_module(c.pb, spec)
		if amb_mod == binder.SYMBOL_ID_NONE && c.prog != nil {
			if _, matched_sym, ok := program.program_match_ambient_module(c.prog, spec); ok {
				amb_mod = matched_sym
			}
		}
		if amb_mod == binder.SYMBOL_ID_NONE {
			return ct.TYPE_ANY
		}
	}

	if n.qualifier == nil {
		if has_edge && amb_mod == binder.SYMBOL_ID_NONE {
			tf := binder.get_file(c.pb, target_file)
			if tf != nil {
				if tf.export_assignment != binder.SYMBOL_ID_NONE {
					return get_type_of_symbol(c, tf.export_assignment)
				}
				if tf.module_symbol != binder.SYMBOL_ID_NONE {
					return get_type_of_symbol(c, tf.module_symbol)
				}
			}
		}
		if amb_mod != binder.SYMBOL_ID_NONE {
			if eq_atom, eq_ok := lookup_pb_atom(c, "export="); eq_ok {
				if mod := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, amb_mod)); mod != nil && mod.exports != binder.SYMBOL_TABLE_ID_NONE {
					if eq_sym, found := binder.symbol_table_pool_get(&c.pb.tables, mod.exports, eq_atom); found {
						return get_type_of_symbol(c, eq_sym)
					}
				}
			}
			return get_type_of_symbol(c, amb_mod)
		}
		return ct.TYPE_ANY
	}

	// Resolve qualifier export from target module or ambient module.
	q_sym := binder.SYMBOL_ID_NONE
	if has_edge && amb_mod == binder.SYMBOL_ID_NONE {
		q_sym = _resolve_import_type_qualifier(c, target_file, binder.SYMBOL_ID_NONE, n.qualifier)
	} else if amb_mod != binder.SYMBOL_ID_NONE {
		q_sym = _resolve_import_type_qualifier(c, binder.FILE_ID_NONE, amb_mod, n.qualifier)
	}
	if q_sym == binder.SYMBOL_ID_NONE {
		if is_typeof {
			if val_t, ok := _resolve_import_type_typeof_value(c, target_file if (has_edge && amb_mod == binder.SYMBOL_ID_NONE) else binder.FILE_ID_NONE, amb_mod, n.qualifier); ok {
				return val_t
			}
		}
		q_name := _import_type_qualifier_leaf_name(n.qualifier)
		emit_diag(c, file_id, n.span, diag.DIAG_T_MODULE_NO_EXPORT, "module_no_export", spec, q_name)
		return ct.TYPE_ERROR
	}
	if resolved, ok := _resolve_alias(c, q_sym); ok {
		q_sym = resolved
	}
	q_sym = binder.get_canonical_symbol(c.pb, q_sym)
	sym := binder.get_symbol(c.pb, q_sym)
	if sym == nil {
		return ct.TYPE_ERROR
	}

	if is_typeof {
		return get_type_of_symbol(c, q_sym)
	}

	if .Type_Alias in sym.flags {
		return _instantiate_type_alias_with_args(c, file_id, sym, n.span, n.type_arguments)
	}

	base_type := get_declared_type_of_symbol(c, q_sym)
	if base_type == ct.TYPE_NONE || base_type == ct.TYPE_ERROR {
		return ct.TYPE_ERROR
	}

	base_obj := ct.store_object(&c.store, base_type)
	base_tparams := ct.object_type_params(&c.store, base_obj)
	if base_obj != nil && len(base_tparams) > 0 {
		tparams, _ := make([]ct.Type_Id, len(base_tparams), c.heap_alloc)
		defer delete(tparams, c.heap_alloc)
		copy(tparams, base_tparams)

		args, ok := _resolve_and_check_type_args(c, file_id, n.span, tparams, n.type_arguments)
		defer delete(args, c.heap_alloc)
		if !ok {
			return ct.TYPE_ERROR
		}
		inst_id, _ := ct.make_type_reference(&c.store, base_type, args)
		return inst_id
	}

	if n.type_arguments != nil && len(n.type_arguments.params) > 0 {
		emit_diag(c, file_id, n.span, diag.DIAG_T_TYPE_ARG_COUNT, "type_not_generic", "0 type arguments", "")
	}
	return base_type
}

@(private = "package", require_results)
_instantiate_type_alias_with_args :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	sym: ^binder.Check_Symbol,
	span: sp.Span,
	ta_node: ^ast.Ts_Type_Parameter_Instantiation,
) -> ct.Type_Id {
	if _is_intrinsic_type_alias(c, sym) {
		return _eval_intrinsic_type_alias_args(c, file_id, sym, ta_node, span)
	}
	decl_node, decl_file := _find_type_alias_decl(c, sym)
	if decl_node == nil {
		return get_declared_type_of_symbol(c, sym.id)
	}
	if decl_node.type_parameters == nil || len(decl_node.type_parameters.params) == 0 {
		if ta_node != nil && len(ta_node.params) > 0 {
			emit_diag(c, file_id, span, diag.DIAG_T_TYPE_ARG_COUNT, "type_not_generic")
		}
		return get_declared_type_of_symbol(c, sym.id)
	}

	tp_stack: [8]ct.Type_Id = ---
	tparams: []ct.Type_Id
	tp_heap: bool
	if c.resolving_type_alias_depth > 0 && _tp_decl_refs_resolving_alias(c, decl_file, decl_node.type_parameters) {
		tparams, tp_heap = _register_type_param_shells_buf(c, decl_file, decl_node.type_parameters, tp_stack[:])
		_, _ = append(&c.pending_deferred_types, Pending_Deferred_Type{
			type_id   = ct.TYPE_NONE,
			file_id   = decl_file,
			node      = decl_node.type_parameters.id,
			kind      = .Object_Type_Param_Bounds,
			this_type = c.cur_this_type,
		})
	} else {
		tparams, tp_heap = _resolve_type_param_list_buf(c, decl_file, decl_node.type_parameters, tp_stack[:])
	}
	defer if tp_heap {
		delete(tparams, c.heap_alloc)
	}

	args_stack: [8]ct.Type_Id = ---
	args, args_heap, ok := _resolve_and_check_type_args_buf(c, file_id, span, tparams, ta_node, args_stack[:])
	defer if args_heap {
		delete(args, c.heap_alloc)
	}
	if !ok {
		return ct.TYPE_ERROR
	}

	return _instantiate_type_alias_body(c, sym.id, tparams, args, file_id, span)
}

@(private = "file", require_results)
_resolve_import_type_qualifier :: proc(
	c: ^Checker,
	target_file: binder.File_Id,
	amb_mod: binder.Symbol_Id,
	q: ast.Ts_Import_Type_Qualifier,
) -> binder.Symbol_Id {
	switch v in q {
	case ^ast.Ident_Name:
		if v == nil {
			return binder.SYMBOL_ID_NONE
		}
		atom, ok := lookup_pb_atom(c, v.name)
		if !ok {
			return binder.SYMBOL_ID_NONE
		}
		if amb_mod != binder.SYMBOL_ID_NONE {
			if mod := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, amb_mod)); mod != nil && mod.exports != binder.SYMBOL_TABLE_ID_NONE {
				if exp_sym, found := binder.symbol_table_pool_get(&c.pb.tables, mod.exports, atom); found {
					return exp_sym
				}
			}
			return binder.SYMBOL_ID_NONE
		}
		sym, _ := binder.resolve_module_export(c.pb, target_file, atom)
		return sym
	case ^ast.Ts_Import_Type_Qualified_Name:
		if v == nil || v.right == nil {
			return binder.SYMBOL_ID_NONE
		}
		left_sym := _resolve_import_type_qualifier(c, target_file, amb_mod, v.left)
		if left_sym == binder.SYMBOL_ID_NONE {
			return binder.SYMBOL_ID_NONE
		}
		if resolved, ok := _resolve_alias(c, left_sym); ok {
			left_sym = resolved
		}
		ls := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, left_sym))
		if ls == nil || ls.exports == binder.SYMBOL_TABLE_ID_NONE {
			return binder.SYMBOL_ID_NONE
		}
		ratom, ok := lookup_pb_atom(c, v.right.name)
		if !ok {
			return binder.SYMBOL_ID_NONE
		}
		if mem, found := binder.symbol_table_pool_get(&c.pb.tables, ls.exports, ratom); found {
			return binder.get_canonical_symbol(c.pb, mem)
		}
	}
	return binder.SYMBOL_ID_NONE
}

@(private = "file", require_results)
_import_type_qualifier_leaf_name :: proc "contextless" (q: ast.Ts_Import_Type_Qualifier) -> string {
	switch v in q {
	case ^ast.Ident_Name:
		return v.name if v != nil else ""
	case ^ast.Ts_Import_Type_Qualified_Name:
		return v.right.name if (v != nil && v.right != nil) else ""
	}
	return ""
}

// Value-side property fallback for `typeof import("./mod").obj.prop` where `obj` is an exported
// value (not a namespace/module) and `.prop` accesses a property on its value type.
@(private = "file", require_results)
_resolve_import_type_typeof_value :: proc(
	c: ^Checker,
	target_file: binder.File_Id,
	amb_mod: binder.Symbol_Id,
	q: ast.Ts_Import_Type_Qualifier,
) -> (ct.Type_Id, bool) {
	switch v in q {
	case ^ast.Ident_Name:
		sym := _resolve_import_type_qualifier(c, target_file, amb_mod, q)
		if sym == binder.SYMBOL_ID_NONE {
			return ct.TYPE_ERROR, false
		}
		if resolved, ok := _resolve_alias(c, sym); ok {
			sym = resolved
		}
		return get_type_of_symbol(c, binder.get_canonical_symbol(c.pb, sym)), true
	case ^ast.Ts_Import_Type_Qualified_Name:
		if v == nil || v.right == nil {
			return ct.TYPE_ERROR, false
		}
		left_t, ok := _resolve_import_type_typeof_value(c, target_file, amb_mod, v.left)
		if !ok || left_t == ct.TYPE_NONE || left_t == ct.TYPE_ERROR {
			return ct.TYPE_ERROR, false
		}
		prop_atom := intern_str(c, v.right.name)
		if prop, found := get_property_of_type(c, left_t, prop_atom); found {
			return prop.type_id, true
		}
	}
	return ct.TYPE_ERROR, false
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
	out, on_heap = _stack_or_heap_alloc(ct.Type_Id, stack_buf, len(decl.params), c.heap_alloc)
	if len(out) != len(decl.params) {
		return nil, false
	}
	// First pass: register all type parameter shells so forward/mutual references (`<T, U extends T>`) resolve!
	any_created := false
	for &tp, i in decl.params {
		id, created := _get_or_make_type_param_shell(c, file_id, &tp)
		out[i] = id
		if created {
			any_created = true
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
						c_res, d_res := _resolve_type_param_bounds(c, file_id, &tp, out[i])
						just_resolved_con[i] = c_res
						just_resolved_def[i] = d_res
						resolved_con[i] = true
						progressed = true
					}
				}
				if !progressed {
					break
				}
			}
			for &tp, i in decl.params {
				if out[i] == ct.TYPE_ERROR {
					continue
				}
				if !resolved_con[i] || tp.default_type != nil {
					c_res, d_res := _resolve_type_param_bounds(c, file_id, &tp, out[i])
					just_resolved_con[i] = just_resolved_con[i] || c_res
					just_resolved_def[i] = just_resolved_def[i] || d_res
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
	} else {
		for &tp, i in decl.params {
			if out[i] == ct.TYPE_ERROR {
				continue
			}
			just_resolved_con[i], just_resolved_def[i] = _resolve_type_param_bounds(c, file_id, &tp, out[i])
		}
	}

	c.members_resolving_depth -= 1
	if c.members_resolving_depth == 0 && c.resolving_type_alias_depth == 0 && len(c.pending_constraint_checks) > 0 {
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
	if c.diags != nil {
		for &tp, i in decl.params {
			if !just_resolved_def[i] || tp.constraint == nil || tp.default_type == nil || out[i] == ct.TYPE_ERROR {
				continue
			}
			_check_type_param_default_constraint(c, file_id, &tp, out[i])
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
	if c.members_resolving_depth == 0 && c.resolving_type_alias_depth == 0 && len(c.pending_constraint_checks) > 0 {
		_drain_pending_constraint_checks(c)
	}
	if just_con && c.diags != nil && tp.constraint != nil && _has_circular_type_param_constraint(c, id) {
		tp_name := tp.name.name if tp.name != nil else ""
		emit_diag(c, file_id, tp.span, diag.DIAG_T_CIRCULAR_TYPE, "circular_type_param_constraint", "", tp_name)
	}
	if just_def && c.diags != nil && tp.constraint != nil && tp.default_type != nil {
		_check_type_param_default_constraint(c, file_id, tp, id)
	}
	return id
}

@(private = "file")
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
	if con == ct.TYPE_NONE || def == ct.TYPE_NONE || con == ct.TYPE_ERROR || def == ct.TYPE_ERROR {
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

@(private = "file", require_results)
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
				// Guard against self-recursion while resolving the default.
				tp.default_type = ct.TYPE_ANY
				def := get_type_from_type_node(c, decl_ref.file, tp_ast.default_type)
				if d := ct.store_type_param(&c.store, tp_id); d != nil {
					d.default_type = def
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

@(private = "file")
_resolve_type_param_bounds :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	tp: ^ast.Ts_Type_Parameter,
	tp_id: ct.Type_Id,
) -> (just_resolved_con: bool, just_resolved_def: bool) {
	data := ct.store_type_param(&c.store, tp_id)
	if data == nil {
		return false, false
	}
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
	if tp.constraint != nil && data.constraint == ct.TYPE_NONE {
		con := get_type_from_type_node(c, file_id, tp.constraint)
		if d := ct.store_type_param(&c.store, tp_id); d != nil {
			d.constraint = con
			just_resolved_con = true
		}
	}
	if tp.default_type != nil && ct.store_type_param(&c.store, tp_id).default_type == ct.TYPE_NONE {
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
	return _get_base_constraint_type_depth(c, id, 0)
}

@(private = "file", require_results)
_get_base_constraint_type_depth :: proc(c: ^Checker, id: ct.Type_Id, depth: int) -> ct.Type_Id {
	if depth >= 8 || id == ct.TYPE_NONE {
		return id
	}
	#partial switch ct.store_kind(&c.store, id) {
	case .Type_Parameter:
		if con := get_type_param_constraint(c, id); con != ct.TYPE_NONE && con != id {
			next := _get_base_constraint_type_depth(c, con, depth + 1)
			return next if next != ct.TYPE_NONE else con
		}
		return ct.TYPE_UNKNOWN
	case .Substitution:
		if sub := ct.store_substitution(&c.store, id); sub != nil {
			base_c := _get_base_constraint_type_depth(c, sub.base_type, depth + 1)
			if !sub.is_no_infer && sub.constraint != ct.TYPE_NONE && sub.constraint != ct.TYPE_UNKNOWN && sub.constraint != id {
				con_c := _get_base_constraint_type_depth(c, sub.constraint, depth + 1)
				if base_c == ct.TYPE_NONE || base_c == ct.TYPE_UNKNOWN || base_c == sub.base_type {
					return con_c
				}
				if con_c == ct.TYPE_NONE || con_c == ct.TYPE_UNKNOWN {
					return base_c
				}
				if is_type_assignable_to(c, base_c, con_c) {
					return base_c
				}
				if is_type_assignable_to(c, con_c, base_c) {
					return con_c
				}
				inter, _ := ct.make_intersection2(&c.store, base_c, con_c)
				return inter
			}
			return base_c
		}
	case .Index:
		if idx := ct.store_index_type(&c.store, id); idx != nil {
			tk := ct.store_kind(&c.store, idx.target)
			if tk == .Mapped {
				if remapped_con := get_index_of_remapped_mapped_constraint(c, idx.target); remapped_con != ct.TYPE_NONE && remapped_con != id {
					return remapped_con
				}
			} else if tk == .Indexed_Access || tk == .Substitution {
				// Pure template-literal index-signature target (e.g. `SubSchema[P]` constrained to
				// `{ [Method: `$${Lowercase<string>}`]: Endpoint }`): expose the template key constraint
				// so nested homomorphic mapped types (`{ [M in keyof SubSchema[P]]: ... }`) satisfy template indexers.
				base_tgt := _get_base_constraint_type_depth(c, idx.target, depth + 1)
				if base_tgt != idx.target && base_tgt != ct.TYPE_NONE && ct.store_kind(&c.store, base_tgt) == .Object {
					ensure_object_members_resolved(c, base_tgt)
					if bobj := ct.store_object(&c.store, base_tgt); bobj != nil &&
						len(ct.object_props(&c.store, bobj)) == 0 {
						bidxs := ct.object_index_infos(&c.store, bobj)
						if len(bidxs) == 1 && ct.store_kind(&c.store, bidxs[0].key_type) == .Template_Literal {
							return bidxs[0].key_type
						}
					}
				}
			}
		}
	case .String_Mapping:
		if base_sm := get_string_mapping_base_constraint(c, id); base_sm != id && base_sm != ct.TYPE_NONE {
			return base_sm
		}
	case .Template_Literal:
		if base_tpl := get_template_literal_base_constraint(c, id); base_tpl != id && base_tpl != ct.TYPE_NONE {
			return base_tpl
		}
	case .Indexed_Access:
		if base_ia := get_indexed_access_base_constraint(c, id); base_ia != id && base_ia != ct.TYPE_NONE {
			return base_ia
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
					bm := _get_base_constraint_type_depth(c, m, depth + 1)
					if bm != m && bm != ct.TYPE_NONE {
						members[i] = bm
						changed = true
					}
				}
				if changed {
					if res, err := ct.make_union(&c.store, members); err == nil && res != ct.TYPE_NONE {
						return res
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
					bm := _get_base_constraint_type_depth(c, m, depth + 1)
					if bm != m && bm != ct.TYPE_NONE {
						members[i] = bm
						changed = true
					}
				}
				if changed {
					if res, err := ct.make_intersection(&c.store, members); err == nil && res != ct.TYPE_NONE {
						return res
					}
				}
			}
		}
	case .Conditional:
		base_c := get_conditional_base_constraint(c, id)
		if base_c != id && base_c != ct.TYPE_NONE {
			return base_c
		}
	case .Mapped:
		if resolved := resolve_mapped_type(c, id); resolved != id && resolved != ct.TYPE_NONE {
			return resolved
		}
		if base_m := get_mapped_base_constraint(c, id); base_m != id && base_m != ct.TYPE_NONE {
			return base_m
		}
	}
	return id
}

// =============================================================================
// Instantiation Memoization Cache (`(Type_Id, Mapper_Id) -> Type_Id`)
// =============================================================================

@(private = "file")
INST_MEMO_INIT_CAP :: u32(64)

@(private = "file")
INST_MEMO_MAX_CAP :: u32(1) << 21

@(private = "package")
_inst_memo_init :: proc(m: ^Inst_Memo_Cache, allocator: mem.Allocator) {
	m^ = {}
	m.alloc = allocator
}

@(private = "package")
_inst_memo_destroy :: proc(m: ^Inst_Memo_Cache) {
	if m == nil {
		return
	}
	if m.entries != nil && m.alloc.procedure != nil {
		delete(m.entries, m.alloc)
	}
	m^ = {}
}

// =============================================================================
// Wave B Caches: Canonical Boundary Inst, Signature Inst & Steady Memos
// (All lazily allocated on first write; zero startup cost on flat files!)
// =============================================================================

@(private = "package", require_results)
_can_cache_canonical :: #force_inline proc "contextless" (c: ^Checker, hits_before: u32) -> bool {
	return c.instantiation_limit_hits == hits_before &&
		!c.oom &&
		!c.file_aborted &&
		!c.store.budget_exceeded &&
		c.instantiation_count <= INSTANTIATION_COUNT_BUDGET &&
		c.resolving_type_alias_depth == 0 &&
		len(c.pending_deferred_types) == 0 &&
		c.unpopulated_inst_shells == 0
}

@(private = "package", require_results)
_can_steady_cache :: #force_inline proc "contextless" (c: ^Checker, hits_before: u32) -> bool {
	return c.instantiation_limit_hits == hits_before &&
		!c.oom &&
		!c.file_aborted &&
		!c.store.budget_exceeded &&
		c.instantiation_count <= INSTANTIATION_COUNT_BUDGET &&
		len(c.pending_deferred_types) == 0 &&
		c.unpopulated_inst_shells == 0 &&
		c.members_resolving_depth == 0 &&
		len(c.pending_heritage_merges) == 0 &&
		len(c.variance_cache.stack) == 0
}

@(private = "file")
_inst_front_put :: #force_inline proc(c: ^Checker, type_id: ct.Type_Id, mapper_id: ct.Mapper_Id, result: ct.Type_Id) {
	if type_id == ct.TYPE_NONE || mapper_id == ct.MAPPER_ID_NONE || result == ct.TYPE_NONE {
		return
	}
	if c.inst_front_cache == nil {
		buf, err := make([]Inst_Memo_Entry, INST_FRONT_CACHE_SIZE, c.heap_alloc)
		if err != nil {
			return
		}
		c.inst_front_cache = buf
	}
	slot := _inst_memo_hash(type_id, mapper_id) & INST_FRONT_CACHE_MASK
	c.inst_front_cache[slot] = Inst_Memo_Entry{
		type_id   = type_id,
		mapper_id = mapper_id,
		result    = result,
	}
}

@(private = "package")
_canonical_inst_cache_destroy :: proc(m: ^Canonical_Inst_Cache) {
	if m == nil {
		return
	}
	if m.entries != nil && m.alloc.procedure != nil {
		delete(m.entries, m.alloc)
	}
	m^ = {}
}

@(private = "file", require_results)
_canonical_inst_hash :: #force_inline proc "contextless" (origin: ct.Type_Id, args: ct.Type_List_Id) -> u32 {
	return (u32(origin) * 2654435761) ~ (u32(args) * 2246822519)
}

@(private = "package", require_results)
_canonical_inst_cache_get :: #force_inline proc "contextless" (
	m: ^Canonical_Inst_Cache,
	origin: ct.Type_Id,
	args: ct.Type_List_Id,
) -> (ct.Type_Id, bool) {
	if len(m.entries) == 0 || origin == ct.TYPE_NONE {
		return ct.TYPE_NONE, false
	}
	mask := m.mask
	slot := _canonical_inst_hash(origin, args) & mask
	for {
		e := m.entries[slot]
		if e.origin == ct.TYPE_NONE {
			return ct.TYPE_NONE, false
		}
		if e.origin == origin && e.args == args {
			return e.result, true
		}
		slot = (slot + 1) & mask
	}
}

@(private = "file")
_canonical_inst_cache_grow :: proc(m: ^Canonical_Inst_Cache) -> bool {
	new_cap := INST_MEMO_INIT_CAP if len(m.entries) == 0 else u32(len(m.entries)) * 2
	if new_cap > INST_MEMO_MAX_CAP {
		return false
	}
	new_entries, err := make([]Canonical_Inst_Entry, int(new_cap), m.alloc)
	if err != nil {
		return false
	}
	new_mask := new_cap - 1
	for e in m.entries {
		if e.origin == ct.TYPE_NONE {
			continue
		}
		slot := _canonical_inst_hash(e.origin, e.args) & new_mask
		for new_entries[slot].origin != ct.TYPE_NONE {
			slot = (slot + 1) & new_mask
		}
		new_entries[slot] = e
	}
	if m.entries != nil {
		delete(m.entries, m.alloc)
	}
	m.entries = new_entries
	m.mask = new_mask
	return true
}

@(private = "package")
_canonical_inst_cache_put :: proc(
	m: ^Canonical_Inst_Cache,
	origin: ct.Type_Id,
	args: ct.Type_List_Id,
	result: ct.Type_Id,
) {
	if origin == ct.TYPE_NONE || result == ct.TYPE_NONE || result == ct.TYPE_ERROR {
		return
	}
	if len(m.entries) == 0 || (m.count + 1) * 4 >= u32(len(m.entries)) * 3 {
		if !_canonical_inst_cache_grow(m) {
			return
		}
	}
	mask := m.mask
	slot := _canonical_inst_hash(origin, args) & mask
	for {
		e := &m.entries[slot]
		if e.origin == ct.TYPE_NONE {
			e^ = Canonical_Inst_Entry{origin = origin, args = args, result = result}
			m.count += 1
			return
		}
		if e.origin == origin && e.args == args {
			e.result = result
			return
		}
		slot = (slot + 1) & mask
	}
}

@(private = "package")
_sig_inst_cache_destroy :: proc(m: ^Sig_Inst_Cache) {
	if m == nil {
		return
	}
	if m.entries != nil && m.alloc.procedure != nil {
		delete(m.entries, m.alloc)
	}
	m^ = {}
}

@(private = "package", require_results)
_sig_inst_pack_key :: #force_inline proc "contextless" (
	raw_id: u32,
	is_arg_list: bool,
	erase_tp: bool,
) -> u32 {
	k := raw_id & 0x1FFF_FFFF
	if is_arg_list {
		k |= u32(1) << 30
		if (raw_id & ct.TYPE_LIST_INLINE_BIT) != 0 {
			k |= u32(1) << 29
		}
	}
	if erase_tp {
		k |= u32(1) << 31
	}
	return k
}

@(private = "file", require_results)
_sig_inst_hash :: #force_inline proc "contextless" (sig_id: ct.Sig_Id, key_tag: u32) -> u32 {
	return (u32(sig_id) * 2654435761) ~ (key_tag * 2246822519)
}

@(private = "file", require_results)
_sig_inst_cache_get :: #force_inline proc "contextless" (
	m: ^Sig_Inst_Cache,
	sig_id: ct.Sig_Id,
	key_tag: u32,
) -> (ct.Sig_Id, bool) {
	if len(m.entries) == 0 || sig_id == ct.SIG_ID_NONE {
		return ct.SIG_ID_NONE, false
	}
	mask := m.mask
	slot := _sig_inst_hash(sig_id, key_tag) & mask
	for {
		e := m.entries[slot]
		if e.sig_id == ct.SIG_ID_NONE {
			return ct.SIG_ID_NONE, false
		}
		if e.sig_id == sig_id && e.key_tag == key_tag {
			return e.result, true
		}
		slot = (slot + 1) & mask
	}
}

@(private = "file")
_sig_inst_cache_grow :: proc(m: ^Sig_Inst_Cache) -> bool {
	new_cap := INST_MEMO_INIT_CAP if len(m.entries) == 0 else u32(len(m.entries)) * 2
	if new_cap > INST_MEMO_MAX_CAP {
		return false
	}
	new_entries, err := make([]Sig_Inst_Entry, int(new_cap), m.alloc)
	if err != nil {
		return false
	}
	new_mask := new_cap - 1
	for e in m.entries {
		if e.sig_id == ct.SIG_ID_NONE {
			continue
		}
		slot := _sig_inst_hash(e.sig_id, e.key_tag) & new_mask
		for new_entries[slot].sig_id != ct.SIG_ID_NONE {
			slot = (slot + 1) & new_mask
		}
		new_entries[slot] = e
	}
	if m.entries != nil {
		delete(m.entries, m.alloc)
	}
	m.entries = new_entries
	m.mask = new_mask
	return true
}

@(private = "file")
_sig_inst_cache_put :: proc(
	m: ^Sig_Inst_Cache,
	sig_id: ct.Sig_Id,
	key_tag: u32,
	result: ct.Sig_Id,
) {
	if sig_id == ct.SIG_ID_NONE || result == ct.SIG_ID_NONE {
		return
	}
	if len(m.entries) == 0 || (m.count + 1) * 4 >= u32(len(m.entries)) * 3 {
		if !_sig_inst_cache_grow(m) {
			return
		}
	}
	mask := m.mask
	slot := _sig_inst_hash(sig_id, key_tag) & mask
	for {
		e := &m.entries[slot]
		if e.sig_id == ct.SIG_ID_NONE {
			e^ = Sig_Inst_Entry{sig_id = sig_id, key_tag = key_tag, result = result}
			m.count += 1
			return
		}
		if e.sig_id == sig_id && e.key_tag == key_tag {
			e.result = result
			return
		}
		slot = (slot + 1) & mask
	}
}

@(private = "package")
_steady_type_map_destroy :: proc(m: ^Steady_Type_Map) {
	if m == nil {
		return
	}
	if m.entries != nil && m.alloc.procedure != nil {
		delete(m.entries, m.alloc)
	}
	m^ = {}
}

@(private = "package", require_results)
_steady_type_map_get :: #force_inline proc "contextless" (
	m: ^Steady_Type_Map,
	key: ct.Type_Id,
) -> (ct.Type_Id, bool) {
	if len(m.entries) == 0 || key == ct.TYPE_NONE {
		return ct.TYPE_NONE, false
	}
	mask := m.mask
	slot := (u32(key) * 2654435761) & mask
	for {
		e := m.entries[slot]
		if e.key == ct.TYPE_NONE {
			return ct.TYPE_NONE, false
		}
		if e.key == key {
			return e.val, true
		}
		slot = (slot + 1) & mask
	}
}

@(private = "package")
_steady_type_map_put :: proc(
	m: ^Steady_Type_Map,
	key: ct.Type_Id,
	val: ct.Type_Id,
) {
	if key == ct.TYPE_NONE || val == ct.TYPE_NONE || val == ct.TYPE_ERROR {
		return
	}
	if len(m.entries) == 0 || (m.count + 1) * 4 >= u32(len(m.entries)) * 3 {
		new_cap := INST_MEMO_INIT_CAP if len(m.entries) == 0 else u32(len(m.entries)) * 2
		if new_cap > INST_MEMO_MAX_CAP {
			return
		}
		new_entries, err := make([]Steady_Type_Entry, int(new_cap), m.alloc)
		if err != nil {
			return
		}
		new_mask := new_cap - 1
		for e in m.entries {
			if e.key == ct.TYPE_NONE {
				continue
			}
			s := (u32(e.key) * 2654435761) & new_mask
			for new_entries[s].key != ct.TYPE_NONE {
				s = (s + 1) & new_mask
			}
			new_entries[s] = e
		}
		if m.entries != nil {
			delete(m.entries, m.alloc)
		}
		m.entries = new_entries
		m.mask = new_mask
	}
	mask := m.mask
	slot := (u32(key) * 2654435761) & mask
	for {
		e := &m.entries[slot]
		if e.key == ct.TYPE_NONE {
			e^ = Steady_Type_Entry{key = key, val = val}
			m.count += 1
			return
		}
		if e.key == key {
			e.val = val
			return
		}
		slot = (slot + 1) & mask
	}
}

@(private = "package")
_steady_pair_map_destroy :: proc(m: ^Steady_Pair_Map) {
	if m == nil {
		return
	}
	if m.entries != nil && m.alloc.procedure != nil {
		delete(m.entries, m.alloc)
	}
	m^ = {}
}

@(private = "package", require_results)
_steady_pair_map_get :: #force_inline proc "contextless" (
	m: ^Steady_Pair_Map,
	a, b: u32,
) -> (ct.Type_Id, bool) {
	if len(m.entries) == 0 || a == 0 {
		return ct.TYPE_NONE, false
	}
	mask := m.mask
	slot := ((a * 2654435761) ~ (b * 2246822519)) & mask
	for {
		e := m.entries[slot]
		if e.a == 0 {
			return ct.TYPE_NONE, false
		}
		if e.a == a && e.b == b {
			return e.val, true
		}
		slot = (slot + 1) & mask
	}
}

@(private = "package")
_steady_pair_map_put :: proc(
	m: ^Steady_Pair_Map,
	a, b: u32,
	val: ct.Type_Id,
) {
	if a == 0 || val == ct.TYPE_NONE || val == ct.TYPE_ERROR {
		return
	}
	if len(m.entries) == 0 || (m.count + 1) * 4 >= u32(len(m.entries)) * 3 {
		new_cap := INST_MEMO_INIT_CAP if len(m.entries) == 0 else u32(len(m.entries)) * 2
		if new_cap > INST_MEMO_MAX_CAP {
			return
		}
		new_entries, err := make([]Steady_Pair_Entry, int(new_cap), m.alloc)
		if err != nil {
			return
		}
		new_mask := new_cap - 1
		for e in m.entries {
			if e.a == 0 {
				continue
			}
			s := ((e.a * 2654435761) ~ (e.b * 2246822519)) & new_mask
			for new_entries[s].a != 0 {
				s = (s + 1) & new_mask
			}
			new_entries[s] = e
		}
		if m.entries != nil {
			delete(m.entries, m.alloc)
		}
		m.entries = new_entries
		m.mask = new_mask
	}
	mask := m.mask
	slot := ((a * 2654435761) ~ (b * 2246822519)) & mask
	for {
		e := &m.entries[slot]
		if e.a == 0 {
			e^ = Steady_Pair_Entry{a = a, b = b, val = val}
			m.count += 1
			return
		}
		if e.a == a && e.b == b {
			e.val = val
			return
		}
		slot = (slot + 1) & mask
	}
}

@(private = "file", require_results)
_inst_memo_hash :: #force_inline proc "contextless" (type_id: ct.Type_Id, mapper_id: ct.Mapper_Id) -> u32 {
	return (u32(type_id) * 2654435761) ~ (u32(mapper_id) * 2246822519)
}

@(private = "file", require_results)
_inst_memo_get :: #force_inline proc "contextless" (
	m: ^Inst_Memo_Cache,
	type_id: ct.Type_Id,
	mapper_id: ct.Mapper_Id,
) -> (ct.Type_Id, bool) {
	if len(m.entries) == 0 {
		return ct.TYPE_NONE, false
	}
	mask := m.mask
	slot := _inst_memo_hash(type_id, mapper_id) & mask
	for {
		e := m.entries[slot]
		if e.type_id == ct.TYPE_NONE {
			return ct.TYPE_NONE, false
		}
		if e.type_id == type_id && e.mapper_id == mapper_id {
			return e.result, true
		}
		slot = (slot + 1) & mask
	}
}

@(private = "file")
_inst_memo_grow :: proc(m: ^Inst_Memo_Cache) -> bool {
	new_cap := INST_MEMO_INIT_CAP if len(m.entries) == 0 else u32(len(m.entries)) * 2
	if new_cap > INST_MEMO_MAX_CAP {
		return false
	}
	new_entries, err := make([]Inst_Memo_Entry, int(new_cap), m.alloc)
	if err != nil {
		return false
	}
	new_mask := new_cap - 1
	for e in m.entries {
		if e.type_id == ct.TYPE_NONE {
			continue
		}
		slot := _inst_memo_hash(e.type_id, e.mapper_id) & new_mask
		for new_entries[slot].type_id != ct.TYPE_NONE {
			slot = (slot + 1) & new_mask
		}
		new_entries[slot] = e
	}
	if m.entries != nil {
		delete(m.entries, m.alloc)
	}
	m.entries = new_entries
	m.mask = new_mask
	return true
}

@(private = "file")
_inst_memo_put :: proc(
	m: ^Inst_Memo_Cache,
	type_id: ct.Type_Id,
	mapper_id: ct.Mapper_Id,
	result: ct.Type_Id,
) {
	if type_id == ct.TYPE_NONE || mapper_id == ct.MAPPER_ID_NONE || result == ct.TYPE_NONE {
		return
	}
	if len(m.entries) == 0 || (m.count + 1) * 4 >= u32(len(m.entries)) * 3 {
		if !_inst_memo_grow(m) {
			return
		}
	}
	mask := m.mask
	slot := _inst_memo_hash(type_id, mapper_id) & mask
	for {
		e := &m.entries[slot]
		if e.type_id == ct.TYPE_NONE {
			e^ = Inst_Memo_Entry{
				type_id   = type_id,
				mapper_id = mapper_id,
				result    = result,
			}
			m.count += 1
			return
		}
		if e.type_id == type_id && e.mapper_id == mapper_id {
			e.result = result
			return
		}
		slot = (slot + 1) & mask
	}
}

// =============================================================================
// Generic Type Alias Instantiation Cache (`(Symbol_Id, []Type_Id) -> Type_Id`)
// =============================================================================

@(private = "package")
_alias_inst_cache_init :: proc(m: ^Alias_Inst_Cache, allocator: mem.Allocator) {
	m^ = {}
	m.alloc = allocator
}

@(private = "package")
_alias_inst_cache_destroy :: proc(m: ^Alias_Inst_Cache) {
	if m == nil {
		return
	}
	if m.entries != nil && m.alloc.procedure != nil {
		delete(m.entries, m.alloc)
	}
	m^ = {}
}

@(private = "file", require_results)
_type_slices_equal :: #force_inline proc "contextless" (a, b: []ct.Type_Id) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_alias_inst_hash :: #force_inline proc "contextless" (sym: binder.Symbol_Id, args: []ct.Type_Id) -> u32 {
	h := u32(sym) * 2654435761
	for a in args {
		h = (h ~ u32(a)) * 2246822519
	}
	return h
}

@(private = "file", require_results)
_alias_inst_cache_get :: proc "contextless" (
	m: ^Alias_Inst_Cache,
	sym: binder.Symbol_Id,
	args: []ct.Type_Id,
) -> (ct.Type_Id, bool) {
	if len(m.entries) == 0 || sym == binder.SYMBOL_ID_NONE {
		return ct.TYPE_NONE, false
	}
	h := _alias_inst_hash(sym, args)
	mask := m.mask
	slot := h & mask
	for {
		e := m.entries[slot]
		if e.sym == binder.SYMBOL_ID_NONE {
			return ct.TYPE_NONE, false
		}
		if e.hash == h && e.sym == sym && _type_slices_equal(e.args, args) {
			return e.result, true
		}
		slot = (slot + 1) & mask
	}
}

@(private = "file")
_alias_inst_cache_grow :: proc(m: ^Alias_Inst_Cache) -> bool {
	new_cap := INST_MEMO_INIT_CAP if len(m.entries) == 0 else u32(len(m.entries)) * 2
	if new_cap > INST_MEMO_MAX_CAP {
		return false
	}
	new_entries, err := make([]Alias_Inst_Entry, int(new_cap), m.alloc)
	if err != nil {
		return false
	}
	new_mask := new_cap - 1
	for e in m.entries {
		if e.sym == binder.SYMBOL_ID_NONE {
			continue
		}
		slot := e.hash & new_mask
		for new_entries[slot].sym != binder.SYMBOL_ID_NONE {
			slot = (slot + 1) & new_mask
		}
		new_entries[slot] = e
	}
	if m.entries != nil {
		delete(m.entries, m.alloc)
	}
	m.entries = new_entries
	m.mask = new_mask
	return true
}

@(private = "file")
_alias_inst_cache_put :: proc(
	m: ^Alias_Inst_Cache,
	arena_alloc: mem.Allocator,
	sym: binder.Symbol_Id,
	args: []ct.Type_Id,
	result: ct.Type_Id,
) {
	if sym == binder.SYMBOL_ID_NONE || result == ct.TYPE_NONE {
		return
	}
	if len(m.entries) == 0 || (m.count + 1) * 4 >= u32(len(m.entries)) * 3 {
		if !_alias_inst_cache_grow(m) {
			return
		}
	}
	h := _alias_inst_hash(sym, args)
	mask := m.mask
	slot := h & mask
	for {
		e := &m.entries[slot]
		if e.sym == binder.SYMBOL_ID_NONE {
			args_copy: []ct.Type_Id
			if len(args) > 0 {
				buf, a_err := make([]ct.Type_Id, len(args), arena_alloc)
				if a_err != nil {
					return
				}
				copy(buf, args)
				args_copy = buf
			}
			e^ = Alias_Inst_Entry{
				sym    = sym,
				hash   = h,
				result = result,
				args   = args_copy,
			}
			m.count += 1
			return
		}
		if e.hash == h && e.sym == sym && _type_slices_equal(e.args, args) {
			e.result = result
			return
		}
		slot = (slot + 1) & mask
	}
}

// =============================================================================
// Generic Type Instantiation (`instantiate_type`, `instantiate_signature`)
// =============================================================================

@(private = "package", require_results)
_should_abort_instantiation :: #force_inline proc "contextless" (c: ^Checker, hits_before: u32) -> bool {
	if c.oom || c.file_aborted || c.store.budget_exceeded {
		return true
	}
	delta := c.instantiation_limit_hits - hits_before
	if delta == 0 {
		return false
	}
	return delta >= 1 if c.instantiation_depth >= 6 else delta >= 2
}

@(require_results)
instantiate_type :: proc(
	c: ^Checker,
	type_id: ct.Type_Id,
	mapper_id: ct.Mapper_Id,
) -> ct.Type_Id {
	if c == nil || type_id < ct.TYPE_FIRST_DYNAMIC || mapper_id == ct.MAPPER_ID_NONE {
		return type_id
	}
	h := ct.store_header(&c.store, type_id)
	if h == nil {
		return type_id
	}

	kind := h.kind
	// Fast exit for primitives, literals, unique symbols, and direct Type_Parameter lookup
	// (avoids `could_contain_type_variables`, `inst_front_cache`, and `inst_memo` bloat!).
	#partial switch kind {
	case .Intrinsic, .Literal, .Unique_Symbol:
		return type_id
	case .Type_Parameter:
		if c.oom || c.file_aborted || c.store.budget_exceeded {
			c.instantiation_limit_hits += 1
			return ct.TYPE_ERROR
		}
		if !_bump_instantiation_budget(c) {
			c.instantiation_limit_hits += 1
			return ct.TYPE_ERROR
		}
		if m := ct.store_mapper(&c.store, mapper_id); m != nil {
			switch m.kind {
			case .Identity:
				return type_id
			case .Simple:
				return ct.Type_Id(m.b) if ct.Type_Id(m.a) == type_id else type_id
			case .Array:
				srcs := ct.store_type_list(&c.store, ct.Type_List_Id(m.a))
				for src, idx in srcs {
					if src == type_id {
						tgts := ct.store_type_list(&c.store, ct.Type_List_Id(m.b))
						return tgts[idx] if idx < len(tgts) else ct.TYPE_ANY
					}
				}
				return type_id
			case .Merged:
				if c.structural_inst_depth < 128 {
					c.structural_inst_depth += 1
					res := _apply_mapper_to_type_param(c, type_id, mapper_id)
					c.structural_inst_depth -= 1
					return res
				}
			case .Composite:
			}
		}
	}

	// O(1) cached fast exit when `type_id` contains NO free type variables.
	// (Exception: `.Substitution` with `is_no_infer` must still unwrap `NoInfer<T>` -> `T`.)
	if kind != .Substitution && !could_contain_type_variables(c, type_id) {
		return type_id
	}

	// O(1) L2-resident re-entrant-safe front-cache lookup for `(type_id, mapper_id)`.
	if c.inst_front_cache != nil {
		fe := c.inst_front_cache[_inst_memo_hash(type_id, mapper_id) & INST_FRONT_CACHE_MASK]
		if fe.type_id == type_id && fe.mapper_id == mapper_id {
			return fe.result
		}
	}

	// O(1) memoization lookup for `(type_id, mapper_id)`.
	if cached, ok := _inst_memo_get(&c.inst_memo, type_id, mapper_id); ok {
		_inst_front_put(c, type_id, mapper_id, cached)
		return cached
	}

	// Separate structural vs generative instantiation depth:
	// - Pure structural kinds (`.Union`, `.Intersection`, `.Tuple`, `.Type_Parameter`,
	//   `.Substitution`, `.Index`, plain anonymous `.Object`) use `c.structural_inst_depth`
	//   capped at 256, returning `TYPE_ANY` silently without emitting T3156.
	// - Generative kinds (`.Conditional`, `.Mapped`, `.Indexed_Access`, `.Template_Literal`,
	//   `.String_Mapping`, generic `.Reference` / alias `.Object`) use `c.instantiation_depth`
	//   capped at `INSTANTIATION_DEPTH_LIMIT`, suppressing T3156 during silent relater probes.
	is_generative := false
	#partial switch kind {
	case .Conditional, .Mapped, .Indexed_Access, .Template_Literal, .String_Mapping:
		is_generative = true
	case .Object:
		is_generative = (.Reference in h.object_flags) || h.alias_symbol != binder.SYMBOL_ID_NONE
	}

	if c.oom || c.file_aborted || c.store.budget_exceeded {
		c.instantiation_limit_hits += 1
		return ct.TYPE_ERROR
	}
	if is_generative {
		if c.instantiation_depth >= INSTANTIATION_DEPTH_LIMIT {
			c.instantiation_limit_hits += 1
			if !(c.relater.call_depth > 0 && !c.relater.report_errors) {
				_emit_complexity_limit_once(c, {}, "instantiation_depth_limit")
			}
			return ct.TYPE_ERROR
		}
	} else {
		if c.structural_inst_depth >= 128 {
			c.instantiation_limit_hits += 1
			return ct.TYPE_ANY
		}
	}
	if !_bump_instantiation_budget(c) {
		c.instantiation_limit_hits += 1
		return ct.TYPE_ERROR
	}

	hits_before := c.instantiation_limit_hits
	if is_generative {
		c.instantiation_depth += 1
	} else {
		c.structural_inst_depth += 1
	}
	res, hit_cycle := _instantiate_type_body(c, type_id, kind, mapper_id)
	if is_generative {
		c.instantiation_depth -= 1
	} else {
		c.structural_inst_depth -= 1
	}

	// Strict cache-poisoning invariant: never persist while a cycle hit, deferred types
	// are pending, or unpopulated instantiation shells are live on the stack.
	can_cache := !hit_cycle &&
		_can_cache_canonical(c, hits_before) &&
		kind != .Type_Parameter
	if can_cache {
		_inst_front_put(c, type_id, mapper_id, res)
		_inst_memo_put(&c.inst_memo, type_id, mapper_id, res)
	}

	// Propagate generic type-alias origin (`(alias_sym, args)`) across subsequent instantiations
	// AFTER caching `(type_id, mapper_id) -> res` and under `structural_inst_depth` guard so
	// recursive aliases can never re-enter infinitely!
	if !hit_cycle && res != type_id && res >= ct.TYPE_FIRST_DYNAMIC &&
		c.variance_cache.alias_origins.count > 0 && c.relater.probe_inst_limit == 0 &&
		c.structural_inst_depth < 64 && c.instantiation_depth < INSTANTIATION_DEPTH_LIMIT - 4 {
		if orig_sym, orig_args, has_orig := _alias_origin_get(&c.variance_cache, type_id); has_orig && len(orig_args) > 0 {
			args_stack: [8]ct.Type_Id = ---
			new_args, na_heap := _stack_or_heap_alloc(ct.Type_Id, args_stack[:], len(orig_args), c.heap_alloc)
			if len(new_args) == len(orig_args) {
				defer if na_heap {
					delete(new_args, c.heap_alloc)
				}
				c.structural_inst_depth += 1
				for a, i in orig_args {
					new_args[i] = res if a == type_id else instantiate_type(c, a, mapper_id)
				}
				c.structural_inst_depth -= 1
				_record_alias_origin(c, res, orig_sym, new_args)
			}
		}
	}
	return res
}

@(private = "file", require_results)
_instantiate_type_body :: proc(
	c: ^Checker,
	type_id: ct.Type_Id,
	kind: ct.Type_Kind,
	mapper_id: ct.Mapper_Id,
) -> (ct.Type_Id, bool) {
	switch kind {
	case .Intrinsic, .Literal, .Unique_Symbol:
		return type_id, false

	case .Type_Parameter:
		return _apply_mapper_to_type_param(c, type_id, mapper_id), false

	case .Union:
		u := ct.store_union(&c.store, type_id)
		if u == nil || len(u.types) == 0 {
			return type_id, false
		}
		orig_stack: [16]ct.Type_Id = ---
		orig, orig_heap := _stack_or_heap_copy(u.types, orig_stack[:], c.heap_alloc)
		defer if orig_heap {
			delete(orig, c.heap_alloc)
		}
		changed := false
		hits_before := c.instantiation_limit_hits
		for m, i in orig {
			if _should_abort_instantiation(c, hits_before) {
				return ct.TYPE_ERROR, false
			}
			im := instantiate_type(c, m, mapper_id)
			if im != m {
				changed = true
			}
			orig[i] = im
		}
		if !changed {
			return type_id, false
		}
		res, _ := ct.make_union(&c.store, orig)
		return res, false

	case .Intersection:
		inter := ct.store_intersection(&c.store, type_id)
		if inter == nil || len(inter.types) == 0 {
			return type_id, false
		}
		orig_stack: [16]ct.Type_Id = ---
		orig, orig_heap := _stack_or_heap_copy(inter.types, orig_stack[:], c.heap_alloc)
		defer if orig_heap {
			delete(orig, c.heap_alloc)
		}
		changed := false
		hits_before := c.instantiation_limit_hits
		for m, i in orig {
			if _should_abort_instantiation(c, hits_before) {
				return ct.TYPE_ERROR, false
			}
			im := instantiate_type(c, m, mapper_id)
			if im != m {
				changed = true
			}
			orig[i] = im
		}
		if !changed {
			return type_id, false
		}
		return make_reduced_intersection(c, orig), false

	case .Tuple:
		tup := ct.store_tuple(&c.store, type_id)
		if tup == nil {
			return type_id, false
		}
		if len(tup.elem_types) == 0 {
			if len(c.pending_deferred_types) > 0 || c.draining_deferred_depth > 0 {
				if pend, found := _find_pending_deferred_entry(c, type_id); found {
					root_src := type_id
					eff_mapper := mapper_id
					if pend.kind == .Instantiated_Tuple && pend.src_type != ct.TYPE_NONE {
						root_src = pend.src_type
						eff_mapper = _compose_flat_mapper(c, pend.mapper, mapper_id)
					} else {
						eff_mapper = _compose_flat_mapper(c, ct.MAPPER_ID_NONE, mapper_id)
					}
					if eff_mapper == ct.MAPPER_ID_NONE {
						return root_src, true
					}
					if src_tup := ct.store_tuple(&c.store, root_src); src_tup != nil && len(src_tup.elem_types) > 0 {
						return instantiate_type(c, root_src, eff_mapper), true
					}
					if existing, ex_ok := _find_pending_instantiated_entry(c, .Instantiated_Tuple, root_src, eff_mapper); ex_ok {
						return existing, true
					}
					shell, s_err := ct.make_deferred_tuple_shell(&c.store, tup.is_readonly)
					if s_err != nil {
						return ct.TYPE_ERROR, true
					}
					_, _ = append(&c.pending_deferred_types, Pending_Deferred_Type{
						type_id  = shell,
						kind     = .Instantiated_Tuple,
						readonly = tup.is_readonly,
						src_type = root_src,
						mapper   = eff_mapper,
					})
					return shell, true
				}
			}
			return type_id, false
		}
		// Coinductive cycle guard for recursive generic tuple aliases (e.g. `type Tree<T> = T | [Tree<T>, Tree<T>]`).
		for &entry in c.instantiating_objects {
			if entry.src == type_id && entry.mapper == mapper_id {
				if entry.dst == ct.TYPE_NONE {
					shell, s_err := ct.make_deferred_tuple_shell(&c.store, tup.is_readonly)
					if s_err != nil {
						return ct.TYPE_ERROR, true
					}
					entry.dst = shell
					c.unpopulated_inst_shells += 1
				}
				return entry.dst, true
			}
		}
		elems_stack: [8]ct.Type_Id = ---
		elems, elems_heap := _stack_or_heap_copy(tup.elem_types, elems_stack[:], c.heap_alloc)
		defer if elems_heap {
			delete(elems, c.heap_alloc)
		}
		flags_stack: [8]ct.Tuple_Elem_Flags = ---
		flags, flags_heap := _stack_or_heap_copy(tup.elem_flags, flags_stack[:], c.heap_alloc)
		defer if flags_heap {
			delete(flags, c.heap_alloc)
		}
		names_stack: [8]str.Atom = ---
		names, names_heap := _stack_or_heap_copy(tup.elem_names, names_stack[:], c.heap_alloc)
		defer if names_heap {
			delete(names, c.heap_alloc)
		}
		is_ro := tup.is_readonly

		_, _ = append(&c.instantiating_objects, Instantiating_Object_Entry{src = type_id, mapper = mapper_id, dst = ct.TYPE_NONE})
		changed := false
		hits_before := c.instantiation_limit_hits
		aborted := false
		for et, i in elems {
			if _should_abort_instantiation(c, hits_before) {
				aborted = true
				break
			}
			iet := instantiate_type(c, et, mapper_id)
			if iet != et {
				changed = true
			}
			elems[i] = iet
		}
		popped := pop(&c.instantiating_objects)
		if aborted {
			if popped.dst != ct.TYPE_NONE {
				c.unpopulated_inst_shells -= 1
			}
			return ct.TYPE_ERROR, false
		}
		if popped.dst != ct.TYPE_NONE {
			_ = ct.populate_deferred_tuple_shell(&c.store, popped.dst, elems, flags, names)
			c.unpopulated_inst_shells -= 1
			return popped.dst, false
		}
		if !changed {
			return type_id, false
		}
		return eval_tuple_type(c, elems, flags, names, is_ro), false

	case .Object:
		return _instantiate_object_type(c, type_id, mapper_id)

	case .Index:
		idx := ct.store_index_type(&c.store, type_id)
		if idx == nil {
			return type_id, false
		}
		orig_target := idx.target
		it := instantiate_type(c, orig_target, mapper_id)
		if it == orig_target {
			return type_id, false
		}
		return get_index_type_of(c, it), false

	case .Indexed_Access:
		ia := ct.store_indexed_access(&c.store, type_id)
		if ia == nil {
			return type_id, false
		}
		orig_obj := ia.object_type
		orig_idx := ia.index_type
		hits_before := c.instantiation_limit_hits
		io := instantiate_type(c, orig_obj, mapper_id)
		if _should_abort_instantiation(c, hits_before) {
			return ct.TYPE_ERROR, false
		}
		ii := io if orig_idx == orig_obj else instantiate_type(c, orig_idx, mapper_id)
		if _should_abort_instantiation(c, hits_before) {
			return ct.TYPE_ERROR, false
		}
		if io == orig_obj && ii == orig_idx {
			return type_id, false
		}
		return get_indexed_access_type(c, io, ii), false

	case .Conditional:
		cd := ct.store_conditional(&c.store, type_id)
		if cd == nil {
			return type_id, false
		}
		data := cd^
		origin := data.origin if data.origin != ct.TYPE_NONE else type_id
		hits_before := c.instantiation_limit_hits
		flat_mapper := mapper_id
		arg_list := ct.TYPE_LIST_NONE
		use_canonical := false

		// Fast path: unchained conditional (`data.mapper == NONE`) with a `.Simple` mapper whose
		// mapped param IS `data.check_type` is guaranteed referenced & already depth-1 flat —
		// skip `_flatten_boundary_mapper` / AST outer-param scans! (Unrelated `.Simple` mappers
		// where `m.a != data.check_type` still go through `_flatten_boundary_mapper` so `!fl_changed`
		// avoids cloning deferred conditionals with irrelevant mappers!)
		skip_flatten := false
		if data.mapper == ct.MAPPER_ID_NONE {
			if m := ct.store_mapper(&c.store, mapper_id); m != nil && m.kind == .Simple && data.check_type == ct.Type_Id(m.a) {
				skip_flatten = true
				if c.cond_inst_cache.count > 0 && _has_real_decl(data.decl) {
					if cached_op, op_hit := _steady_pair_map_get(&c.outer_params_cache, u32(data.decl.file) + 1, u32(data.decl.node)); op_hit && cached_op != ct.TYPE_NONE {
						op_list := ct.Type_List_Id(u32(cached_op) - 1)
						if op_list == ct.Type_List_Id(ct.TYPE_LIST_INLINE_BIT | m.a) {
							inline_args := ct.Type_List_Id(ct.TYPE_LIST_INLINE_BIT | m.b)
							if cached_res, c_hit := _canonical_inst_cache_get(&c.cond_inst_cache, origin, inline_args); c_hit {
								return cached_res, false
							}
						}
					}
				}
			}
		}

		if !skip_flatten && _has_real_decl(data.decl) {
			fl_args, fl_mapper, fl_cached, fl_changed, fl_canon, fl_ok := _flatten_boundary_mapper(
				c,
				data.decl,
				data.mapper,
				mapper_id,
				nil,
				&c.cond_inst_cache,
				origin,
			)
			if fl_ok {
				if fl_cached != ct.TYPE_NONE {
					return fl_cached, false
				}
				if !fl_changed {
					if fl_canon {
						return type_id, false
					}
					// Extra/synthetic params exist: also verify direct stored operands.
					chk_same := instantiate_type(c, data.check_type, mapper_id) == data.check_type
					ext_same := chk_same && instantiate_type(c, data.extends_type, mapper_id) == data.extends_type
					t_same := ext_same && (data.true_type == ct.TYPE_NONE || instantiate_type(c, data.true_type, mapper_id) == data.true_type)
					f_same := t_same && (data.false_type == ct.TYPE_NONE || instantiate_type(c, data.false_type, mapper_id) == data.false_type)
					if f_same {
						return type_id, false
					}
				} else {
					flat_mapper = fl_mapper
					arg_list = fl_args
					use_canonical = fl_canon
				}
			} else if data.mapper != ct.MAPPER_ID_NONE {
				remapped, changed, handled := _remap_mapper_targets(c, data.mapper, mapper_id)
				if handled {
					if !changed && !_mapper_sources_enclose_decl(c, data.decl, mapper_id, 0) {
						return type_id, false
					}
					if !_mapper_sources_enclose_decl(c, data.decl, mapper_id, 0) {
						flat_mapper = remapped
					} else {
						flat_mapper, _ = ct.combine_mappers(&c.store, data.mapper, mapper_id)
					}
				} else {
					flat_mapper, _ = ct.combine_mappers(&c.store, data.mapper, mapper_id)
				}
			}
		} else if data.mapper != ct.MAPPER_ID_NONE {
			flat_mapper, _ = ct.combine_mappers(&c.store, data.mapper, mapper_id)
		}

		new_data := data
		new_data.origin = origin
		new_data.mapper = flat_mapper
		new_data.resolved_true = ct.TYPE_NONE
		new_data.resolved_false = ct.TYPE_NONE
		// Lazy conditional evaluation (`lazy_cond_mapper`): evaluate directly without
		// eagerly allocating a `Conditional_Data` unless the conditional actually stays deferred!
		res := _eval_conditional_loop(c, ct.TYPE_NONE, new_data, flat_mapper, 0)
		if use_canonical && _can_cache_canonical(c, hits_before) {
			_canonical_inst_cache_put(&c.cond_inst_cache, origin, arg_list, res)
		}
		return res, false

	case .Mapped:
		if cached, hit := _steady_pair_map_get(&c.generic_mapped_memo, u32(type_id), u32(mapper_id)); hit {
			return cached, false
		}
		md := _ensure_mapped_template_populated(c, type_id)
		if md == nil {
			return type_id, false
		}
		// If still unpopulated (actively `.Members_Resolving` re-entrantly during recursive
		// mapped alias resolution like `type DeepReadonly<T> = { readonly [P in keyof T]: DeepReadonly<T[P]> }`),
		// STILL build the deferred instantiated mapped shell with `origin` and `flat_mapper` so
		// `DeepReadonly<T[P]>` captures `{ T -> T[P] }`, while skipping eager evaluation and
		// cache writes so neither `mapped_inst_cache` nor `generic_mapped_memo` is poisoned!
		is_reentrant_unpopulated := md.template_type == ct.TYPE_NONE
		data := md^
		origin := data.origin if data.origin != ct.TYPE_NONE else type_id
		hits_before := c.instantiation_limit_hits
		flat_mapper := mapper_id
		arg_list := ct.TYPE_LIST_NONE
		use_canonical := false
		used_flattened := false

		if _has_real_decl(data.decl) {
			fl_args, fl_mapper, fl_cached, fl_changed, fl_canon, fl_ok := _flatten_boundary_mapper(
				c,
				data.decl,
				data.mapper,
				mapper_id,
				nil,
				&c.mapped_inst_cache,
				origin,
			)
			if fl_ok {
				if fl_cached != ct.TYPE_NONE {
					if _can_steady_cache(c, hits_before) {
						_steady_pair_map_put(&c.generic_mapped_memo, u32(type_id), u32(mapper_id), fl_cached)
					}
					return fl_cached, false
				}
				if !fl_changed {
					if fl_canon {
						return type_id, false
					}
					new_con_check := instantiate_type(c, data.constraint_type, mapper_id)
					if new_con_check == data.constraint_type &&
						(data.name_type == ct.TYPE_NONE || instantiate_type(c, data.name_type, mapper_id) == data.name_type) &&
						(data.template_type == ct.TYPE_NONE || instantiate_type(c, data.template_type, mapper_id) == data.template_type) {
						return type_id, false
					}
				}
				flat_mapper = fl_mapper
				arg_list = fl_args
				use_canonical = fl_canon
				used_flattened = true
			}
		}

		// Determine homomorphicity STRICTLY from the uninstantiated `origin` mapped type
		// (matching `tsgo`'s `getModifiersTypeFromMappedType` / `getHomomorphicTypeVariable`):
		//   - Direct `keyof T` (`{ [P in keyof T]: ... }`): direct homomorphic (`direct_keyof = true`)
		//   - `P in K` where declared `K` is a Type_Parameter constrained to `keyof T` (`Pick<T, K>`,
		//     `Omit<T, K>`): indirect homomorphic (`direct_keyof = false`, preserves `?`/`readonly`)
		//   - Non-homomorphic `Record<K extends keyof any, V>` (`{ [P in K]: V }`): NEVER hijacked
		//     as homomorphic even when instantiated with `K = keyof Foo` or `K2 extends keyof Foo`!
		decl_homo_src, decl_direct_keyof := _get_mapped_origin_homomorphic_info(c, origin)

		homomorphic_src := ct.TYPE_NONE
		direct_keyof := false
		new_con := ct.TYPE_NONE
		if decl_direct_keyof {
			direct_keyof = true
			idx_t := ct.store_index_type(&c.store, data.constraint_type)
			// When a homomorphic mapped type wraps another mapped type (e.g. `Flatten<Partial<...>>`
			// or `{ [k in keyof Omit<T, ...>]: T[k] }`), `eval_keyof_type` may have simplified
			// `data.constraint_type` to `Index(inner)` stripping the outer `Partial`/`Omit` modifier
			// wrapper. Only check `decl_homo_src` when `idx_t` isn't already pointing to a `.Mapped`
			// target and `decl_homo_src` differs from `idx_t.target`.
			used_mapped_decl_src := false
			if decl_homo_src != ct.TYPE_NONE && data.mapper != ct.MAPPER_ID_NONE &&
				(idx_t == nil || (idx_t.target != decl_homo_src && ct.store_kind(&c.store, idx_t.target) != .Mapped)) {
				s1: ct.Type_Id
				if ct.store_kind(&c.store, decl_homo_src) == .Type_Parameter {
					s1 = _apply_mapper_to_type_param(c, decl_homo_src, data.mapper)
				} else {
					s1 = instantiate_type(c, decl_homo_src, data.mapper)
				}
				if ct.store_kind(&c.store, _unwrap_algebra_wrapper_pkg(c, s1)) == .Mapped {
					homomorphic_src = instantiate_type(c, s1, mapper_id)
					used_mapped_decl_src = true
				}
			}
			if !used_mapped_decl_src {
				if idx_t != nil {
					// `data.constraint_type` is already in `data.mapper`'s target space, so `mapper_id`
					// advances it cleanly without double-applying swap mappers!
					homomorphic_src = instantiate_type(c, idx_t.target, mapper_id)
				} else if decl_homo_src != ct.TYPE_NONE {
					s1 := instantiate_type(c, decl_homo_src, data.mapper) if data.mapper != ct.MAPPER_ID_NONE else decl_homo_src
					homomorphic_src = instantiate_type(c, s1, mapper_id)
				}
			}
			if homomorphic_src != ct.TYPE_NONE {
				if data.name_type == ct.TYPE_NONE {
					hs := _unwrap_algebra_wrapper_pkg(c, homomorphic_src)
					hk := ct.store_kind(&c.store, hs)
					if hk == .Object || (hk == .Mapped && !could_contain_type_variables(c, hs)) {
						new_con, _ = ct.make_index_type(&c.store, hs)
					} else {
						new_con = get_index_type_of(c, homomorphic_src)
					}
				} else {
					new_con = get_index_type_of(c, homomorphic_src)
				}
			} else {
				new_con = instantiate_type(c, data.constraint_type, mapper_id)
			}
		} else {
			if decl_homo_src != ct.TYPE_NONE {
				s1 := instantiate_type(c, decl_homo_src, data.mapper) if data.mapper != ct.MAPPER_ID_NONE else decl_homo_src
				homomorphic_src = instantiate_type(c, s1, mapper_id)
			}
			new_con = instantiate_type(c, data.constraint_type, mapper_id)
		}

		if !used_flattened {
			if data.decl != binder.NODE_REF_NONE && !_mapper_sources_enclose_decl(c, data.decl, mapper_id, 0) {
				if data.mapper == ct.MAPPER_ID_NONE {
					if new_con == data.constraint_type &&
						(data.name_type == ct.TYPE_NONE || instantiate_type(c, data.name_type, mapper_id) == data.name_type) &&
						(data.template_type == ct.TYPE_NONE || instantiate_type(c, data.template_type, mapper_id) == data.template_type) {
						return type_id, false
					}
				} else {
					remapped, changed, handled := _remap_mapper_targets(c, data.mapper, mapper_id)
					if handled {
						if !changed && new_con == data.constraint_type {
							return type_id, false
						}
						flat_mapper = remapped
						used_flattened = true
					} else {
						flat_mapper, _ = ct.combine_mappers(&c.store, data.mapper, mapper_id)
					}
				}
			} else if data.mapper != ct.MAPPER_ID_NONE {
				flat_mapper, _ = ct.combine_mappers(&c.store, data.mapper, mapper_id)
			}
		}

		new_id, _ := ct.make_mapped_type(&c.store, ct.Mapped_Data{
			decl            = data.decl,
			origin          = origin,
			type_param      = data.type_param,
			constraint_type = new_con,
			name_type       = data.name_type,
			template_type   = data.template_type,
			mapper          = flat_mapper,
			readonly_mod    = data.readonly_mod,
			optional_mod    = data.optional_mod,
			is_recursive    = data.is_recursive,
		})
		// For non-homomorphic mapped types (`Record<K, V>`) whose instantiated constraint is still
		// an instantiable `Type_Parameter` or `Index` (`keyof T`), keep `new_id` deferred directly
		// so `eval_mapped_type_or_defer` never records a spurious `mapped_homomorphic_src` entry!
		new_con_kind := ct.store_kind(&c.store, new_con)
		res: ct.Type_Id
		if is_reentrant_unpopulated {
			res = new_id
		} else if decl_homo_src == ct.TYPE_NONE && !decl_direct_keyof &&
			(new_con_kind == .Type_Parameter || new_con_kind == .Index) {
			res = new_id
		} else {
			res = eval_mapped_type_or_defer(c, new_id, homomorphic_src, direct_keyof)
		}
		if !is_reentrant_unpopulated {
			if use_canonical && _can_cache_canonical(c, hits_before) {
				_canonical_inst_cache_put(&c.mapped_inst_cache, origin, arg_list, res)
			}
			if _can_steady_cache(c, hits_before) {
				_steady_pair_map_put(&c.generic_mapped_memo, u32(type_id), u32(mapper_id), res)
			}
		}
		return res, false

	case .Template_Literal:
		if cached, hit := _steady_pair_map_get(&c.template_literal_results, u32(type_id), u32(mapper_id)); hit {
			return cached, false
		}
		tpl := ct.store_template_literal(&c.store, type_id)
		if tpl == nil || len(tpl.types) == 0 {
			return type_id, false
		}
		hits_before := c.instantiation_limit_hits
		t_stack: [8]ct.Type_Id = ---
		t_copy, t_heap := _stack_or_heap_copy(tpl.types, t_stack[:], c.heap_alloc)
		defer if t_heap {
			delete(t_copy, c.heap_alloc)
		}
		texts_stack: [9]string = ---
		texts_copy, texts_heap := _stack_or_heap_copy(tpl.texts, texts_stack[:], c.heap_alloc)
		defer if texts_heap {
			delete(texts_copy, c.heap_alloc)
		}
		changed := false
		for t, i in t_copy {
			it := instantiate_type(c, t, mapper_id)
			if it != t {
				changed = true
			}
			t_copy[i] = it
		}
		if !changed {
			return type_id, false
		}
		res := eval_template_literal_type(c, texts_copy, t_copy)
		if _can_steady_cache(c, hits_before) {
			_steady_pair_map_put(&c.template_literal_results, u32(type_id), u32(mapper_id), res)
		}
		return res, false

	case .String_Mapping:
		sm := ct.store_string_mapping(&c.store, type_id)
		if sm == nil {
			return type_id, false
		}
		kind_sm := sm.kind
		orig_target := sm.target
		it := instantiate_type(c, orig_target, mapper_id)
		if it == orig_target {
			return type_id, false
		}
		return _eval_string_mapping(c, kind_sm, it), false

	case .Substitution:
		sub := ct.store_substitution(&c.store, type_id)
		if sub == nil {
			return type_id, false
		}
		orig_base := sub.base_type
		orig_con := sub.constraint
		is_ni := sub.is_no_infer
		ib := instantiate_type(c, orig_base, mapper_id)
		ic := instantiate_type(c, orig_con, mapper_id)
		if is_ni && !could_contain_type_variables(c, ib) {
			return ib, false
		}
		if ib == orig_base && ic == orig_con {
			return type_id, false
		}
		res, _ := ct.make_substitution_type(&c.store, ib, ic, is_ni)
		return res, false
	}
	return type_id, false
}

// Determine whether an uninstantiated origin Mapped type is declared homomorphic
// (`tsgo`'s `getModifiersTypeFromMappedType` / `getHomomorphicTypeVariable`):
//   1. Direct `keyof T` (`{ [P in keyof T]: ... }` or `origin.constraint_type == Index(T)`):
//      returns `(T, true)`.
//   2. Type parameter constrained to `keyof T` (`Pick<T, K extends keyof T>` / `Omit<T, K>`):
//      returns `(T, false)`.
//   3. Anything else (including `Record<K extends keyof any, V>`): returns `(TYPE_NONE, false)`.
@(private = "file", require_results)
_get_mapped_origin_homomorphic_info :: proc(
	c: ^Checker,
	origin_id: ct.Type_Id,
) -> (declared_src: ct.Type_Id, is_direct_keyof: bool) {
	omd := ct.store_mapped(&c.store, origin_id)
	if omd == nil {
		return ct.TYPE_NONE, false
	}
	orig_con := omd.constraint_type
	if idx_t := ct.store_index_type(&c.store, orig_con); idx_t != nil {
		return idx_t.target, true
	}
	if ct.store_kind(&c.store, orig_con) == .Type_Parameter {
		tp_h := ct.store_header(&c.store, orig_con)
		tp_sym := binder.get_canonical_symbol(c.pb, tp_h.symbol) if (tp_h != nil && tp_h.symbol != binder.SYMBOL_ID_NONE) else binder.SYMBOL_ID_NONE
		if _is_mapped_direct_rhs_of_alias_declaring_tparam(c, omd.decl, tp_sym) {
			if base_con := get_base_constraint_type(c, orig_con); base_con != ct.TYPE_NONE {
				if con_idx_t := ct.store_index_type(&c.store, base_con); con_idx_t != nil {
					return con_idx_t.target, false
				}
			}
		}
		return ct.TYPE_NONE, false
	}
	// Check syntactic `keyof X` AST constraint in case `orig_con` was eagerly resolved.
	if _has_real_decl(omd.decl) {
		if f := binder.get_file(c.pb, omd.decl.file); f != nil && int(omd.decl.node) < len(f.nodes) {
			if mnode, is_m := f.nodes[omd.decl.node].(^ast.Ts_Mapped_Type); is_m && mnode != nil &&
				mnode.type_parameter != nil && mnode.type_parameter.constraint != nil {
				cnode := mnode.type_parameter.constraint
				for {
					if par, is_p := cnode.(^ast.Ts_Parenthesized_Type); is_p && par != nil && par.type_annotation != nil {
						cnode = par.type_annotation
						continue
					}
					break
				}
				if op, is_op := cnode.(^ast.Ts_Type_Operator); is_op && op != nil && op.op == .Keyof {
					saved_diags := c.diags
					c.diags = nil
					src_t := get_type_from_type_node(c, omd.decl.file, op.type_annotation)
					c.diags = saved_diags
					return src_t, true
				}
			}
		}
	}
	return ct.TYPE_NONE, false
}

// Return true iff `decl` (`Ts_Mapped_Type`) is the direct RHS (unwrapping parentheses) of a
// `Ts_Type_Alias_Declaration` that declares type parameter `tp_sym_id`.
// Matches TypeScript's `getModifiersTypeFromMappedType`: `{ [P in K]: ... }` where `K extends keyof T`
// is ONLY homomorphic when it is the direct body of the type alias declaring `K` (`Pick<T, K>`),
// NOT when nested inside an intersection or other type (`WithRequired<T, K> = T & { [_ in K]: {} }`).
@(private = "package", require_results)
_is_mapped_direct_rhs_of_alias_declaring_tparam :: proc(
	c: ^Checker,
	decl: binder.Node_Ref,
	tp_sym_id: binder.Symbol_Id,
) -> bool {
	if c == nil || c.pb == nil || decl == binder.NODE_REF_NONE || tp_sym_id == binder.SYMBOL_ID_NONE {
		return false
	}
	f := binder.get_file(c.pb, decl.file)
	if f == nil || int(decl.node) >= len(f.parents) {
		return false
	}
	cur := f.parents[decl.node]
	for steps := 0; cur != syntax.NODE_ID_NONE && int(cur) < len(f.nodes) && steps < 16; steps += 1 {
		#partial switch p in f.nodes[cur] {
		case ^ast.Ts_Parenthesized_Type:
			if int(cur) >= len(f.parents) {
				return false
			}
			cur = f.parents[cur]
			continue
		case ^ast.Ts_Type_Alias_Declaration:
			if p == nil || p.type_parameters == nil {
				return false
			}
			for &tp in p.type_parameters.params {
				if binder.get_canonical_symbol(c.pb, _node_symbol(c, decl.file, tp.id)) == tp_sym_id {
					return true
				}
			}
			return false
		case:
			return false
		}
	}
	return false
}

// =============================================================================
// Wave B Boundary Re-Flattening (`get_outer_type_params` + Conservative Ref Check)
// =============================================================================

@(private = "file")
_append_unique_tp :: #force_inline proc(out: ^[dynamic]ct.Type_Id, tp: ct.Type_Id) {
	if tp == ct.TYPE_NONE {
		return
	}
	for existing in out {
		if existing == tp {
			return
		}
	}
	_, _ = append(out, tp)
}

@(private = "file")
_collect_decl_tparams :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	tp_decl: ^ast.Ts_Type_Parameter_Declaration,
	out: ^[dynamic]ct.Type_Id,
) {
	if tp_decl == nil {
		return
	}
	for &p in tp_decl.params {
		tp_id: ct.Type_Id
		if c.resolving_type_alias_depth > 0 {
			tp_id, _ = _get_or_make_type_param_shell(c, file_id, &p)
		} else {
			tp_id = _get_or_make_type_param(c, file_id, &p)
		}
		_append_unique_tp(out, tp_id)
	}
}

// Return true iff `decl` points to a real non-root AST declaration (excludes both
// `NODE_REF_NONE` and zero-initialized `Node_Ref{0, 0}` on synthetic types/signatures).
@(private = "package", require_results)
_has_real_decl :: #force_inline proc "contextless" (decl: binder.Node_Ref) -> bool {
	return decl.file != binder.FILE_ID_NONE && decl.node != syntax.NODE_ID_NONE && decl.node != 0
}

// Collect all enclosing generic type parameters (and optionally enclosing class/interface
// hierarchy `this_type` parameters) visible at `decl`.
@(private = "package", require_results)
get_outer_type_params :: proc(
	c: ^Checker,
	decl: binder.Node_Ref,
	out: ^[dynamic]ct.Type_Id,
	include_this_types: bool = true,
) -> bool {
	if c == nil || !_has_real_decl(decl) {
		return false
	}
	f := binder.get_file(c.pb, decl.file)
	if f == nil || int(decl.node) >= len(f.parents) || int(decl.node) >= len(f.nodes) {
		return false
	}
	cur := f.parents[decl.node]
	for step := 0; cur != syntax.NODE_ID_NONE && int(cur) < len(f.nodes) && step < 256; step += 1 {
		#partial switch n in f.nodes[cur] {
		case ^ast.Ts_Type_Alias_Declaration:
			if n != nil {
				_collect_decl_tparams(c, decl.file, n.type_parameters, out)
			}
		case ^ast.Ts_Interface_Declaration:
			if n != nil {
				_collect_decl_tparams(c, decl.file, n.type_parameters, out)
				if include_this_types && int(cur) < len(f.node_symbol) {
					sym := f.node_symbol[cur]
					if sym != binder.SYMBOL_ID_NONE {
						canon := binder.get_canonical_symbol(c.pb, sym)
						if int(canon) < len(c.declared_types) && c.declared_types[canon] != ct.TYPE_NONE {
							this_tps: [dynamic; 32]ct.Type_Id
							_collect_hierarchy_this_types_wide(c, c.declared_types[canon], &this_tps)
							for ttp in this_tps {
								_append_unique_tp(out, ttp)
							}
						} else if c.cur_this_type != ct.TYPE_NONE {
							_append_unique_tp(out, c.cur_this_type)
						}
					}
				}
			}
		case ^ast.Class_Node:
			if n != nil {
				_collect_decl_tparams(c, decl.file, n.type_parameters, out)
				if include_this_types {
					collected := false
					if int(cur) < len(f.node_symbol) {
						sym := f.node_symbol[cur]
						if sym != binder.SYMBOL_ID_NONE {
							canon := binder.get_canonical_symbol(c.pb, sym)
							if int(canon) < len(c.declared_types) && c.declared_types[canon] != ct.TYPE_NONE {
								this_tps: [dynamic; 32]ct.Type_Id
								_collect_hierarchy_this_types_wide(c, c.declared_types[canon], &this_tps)
								for ttp in this_tps {
									_append_unique_tp(out, ttp)
									collected = true
								}
							}
						}
					}
					if !collected && c.cur_this_type != ct.TYPE_NONE {
						_append_unique_tp(out, c.cur_this_type)
					}
				}
			}
		case ^ast.Function_Node:
			if n != nil {
				_collect_decl_tparams(c, decl.file, n.type_parameters, out)
			}
		case ^ast.Arrow_Function_Expr:
			if n != nil {
				_collect_decl_tparams(c, decl.file, n.type_parameters, out)
			}
		case ^ast.Method_Definition:
			if n != nil && n.value != nil {
				_collect_decl_tparams(c, decl.file, n.value.type_parameters, out)
			}
		case ^ast.Ts_Method_Signature:
			if n != nil {
				_collect_decl_tparams(c, decl.file, n.type_parameters, out)
			}
		case ^ast.Ts_Call_Signature_Declaration:
			if n != nil {
				_collect_decl_tparams(c, decl.file, n.type_parameters, out)
			}
		case ^ast.Ts_Construct_Signature_Declaration:
			if n != nil {
				_collect_decl_tparams(c, decl.file, n.type_parameters, out)
			}
		case ^ast.Ts_Function_Type:
			if n != nil {
				_collect_decl_tparams(c, decl.file, n.type_parameters, out)
			}
		case ^ast.Ts_Constructor_Type:
			if n != nil {
				_collect_decl_tparams(c, decl.file, n.type_parameters, out)
			}
		case ^ast.Ts_Mapped_Type:
			if n != nil && n.type_parameter != nil {
				tp_id := _get_or_make_type_param(c, decl.file, n.type_parameter)
				_append_unique_tp(out, tp_id)
			}
		case ^ast.Ts_Conditional_Type:
			if n != nil && n.extends_type != nil {
				inf_buf, _ := make([dynamic]ct.Type_Id, 0, 4, c.heap_alloc)
				_collect_infer_params_from_ast(c, decl.file, n.extends_type, &inf_buf)
				for ip in inf_buf {
					_append_unique_tp(out, ip)
				}
				delete(inf_buf)
			}
		}
		cur = f.parents[cur]
	}
	return true
}

@(private = "file")
_Tp_Ref_Walk_State :: struct {
	tp_name: string,
	is_this: bool,
	found:   bool,
}

@(private = "file")
_tp_ref_enter_node :: proc(ctx: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
	st := (^_Tp_Ref_Walk_State)(ctx.user_data)
	if st.found {
		return .Stop
	}
	#partial switch n in node {
	case ^ast.Ts_This_Type:
		if st.is_this {
			st.found = true
			return .Stop
		}
		return .Skip_Children
	case ^ast.This_Expr:
		if st.is_this {
			st.found = true
			return .Stop
		}
		return .Skip_Children
	case ^ast.Ts_Type_Reference:
		if n != nil && !st.is_this && n.qualified == nil && n.type_arguments == nil && n.ident.name == st.tp_name {
			st.found = true
			return .Stop
		}
	case ^ast.Ts_Type_Query:
		// Strictly conservative on `typeof ...` queries.
		st.found = true
		return .Stop
	case ^ast.Method_Definition:
		if n != nil && n.value != nil {
			if n.value.return_type == nil && n.value.body != nil {
				st.found = true
				return .Stop
			}
			// Annotated method: inspect signature parts only, skipping body statements.
			sub_v := ast.Visitor{enter_node = _tp_ref_enter_node}
			if n.value.type_parameters != nil {
				ast.walk_node(n.value.type_parameters, &sub_v, ctx)
			}
			if !st.found && n.value.this_param != nil {
				ast.walk_node(n.value.this_param, &sub_v, ctx)
			}
			if !st.found && n.value.params != nil {
				ast.walk_node(n.value.params, &sub_v, ctx)
			}
			if !st.found && n.value.return_type != nil {
				ast.walk_ts_type(n.value.return_type, &sub_v, ctx)
			}
			return .Stop if st.found else .Skip_Children
		}
	case ^ast.Function_Node:
		if n != nil {
			if n.return_type == nil && n.body != nil {
				st.found = true
				return .Stop
			}
			sub_v := ast.Visitor{enter_node = _tp_ref_enter_node}
			if n.type_parameters != nil {
				ast.walk_node(n.type_parameters, &sub_v, ctx)
			}
			if !st.found && n.this_param != nil {
				ast.walk_node(n.this_param, &sub_v, ctx)
			}
			if !st.found && n.params != nil {
				ast.walk_node(n.params, &sub_v, ctx)
			}
			if !st.found && n.return_type != nil {
				ast.walk_ts_type(n.return_type, &sub_v, ctx)
			}
			return .Stop if st.found else .Skip_Children
		}
	case ^ast.Arrow_Function_Expr:
		if n != nil {
			if n.return_type == nil {
				st.found = true
				return .Stop
			}
			sub_v := ast.Visitor{enter_node = _tp_ref_enter_node}
			if n.type_parameters != nil {
				ast.walk_node(n.type_parameters, &sub_v, ctx)
			}
			if !st.found && n.params != nil {
				ast.walk_node(n.params, &sub_v, ctx)
			}
			if !st.found && n.return_type != nil {
				ast.walk_ts_type(n.return_type, &sub_v, ctx)
			}
			return .Stop if st.found else .Skip_Children
		}
	case ^ast.Block_Stmt, ^ast.Function_Body:
		// Intervening block statements are conservatively assumed to possibly reference any outer param.
		st.found = true
		return .Stop
	}
	return .Continue
}

@(private = "file", require_results)
_node_possibly_refs_param :: proc(
	c: ^Checker,
	node: ast.Ast_Node,
	tp_name: string,
	is_this: bool,
) -> bool {
	if node == nil {
		return false
	}
	state := _Tp_Ref_Walk_State{
		tp_name = tp_name,
		is_this = is_this,
	}
	wctx := &c.scratch_walk_ctx
	wctx.user_data = &state
	clear(&wctx.inline_ancestors)
	clear(&wctx.overflow_ancestors)
	wctx.depth = 0
	wctx.call_depth = 0
	wctx.stopped = false
	v := ast.Visitor{enter_node = _tp_ref_enter_node}
	ast.walk_node(node, &v, wctx)
	return state.found
}

@(private = "file", require_results)
_ts_type_possibly_refs_param :: proc(
	c: ^Checker,
	tn: ast.Ts_Type,
	tp_name: string,
	is_this: bool,
) -> bool {
	if tn == nil {
		return false
	}
	state := _Tp_Ref_Walk_State{
		tp_name = tp_name,
		is_this = is_this,
	}
	wctx := &c.scratch_walk_ctx
	wctx.user_data = &state
	clear(&wctx.inline_ancestors)
	clear(&wctx.overflow_ancestors)
	wctx.depth = 0
	wctx.call_depth = 0
	wctx.stopped = false
	v := ast.Visitor{enter_node = _tp_ref_enter_node}
	ast.walk_ts_type(tn, &v, wctx)
	return state.found
}

// Strictly conservative check mirroring tsgo's `isTypeParameterPossiblyReferenced`:
// returns `true` on any ambiguity (`typeof`, `this`, unannotated method bodies,
// intervening blocks, conditional `extends` clauses, multi-decl params, synthetic params).
@(private = "package", require_results)
is_type_param_possibly_referenced :: proc(
	c: ^Checker,
	tp_id: ct.Type_Id,
	decl: binder.Node_Ref,
) -> bool {
	if c == nil || tp_id == ct.TYPE_NONE || !_has_real_decl(decl) {
		return true
	}
	tpd := ct.store_type_param(&c.store, tp_id)
	if tpd == nil || tpd.symbol == binder.SYMBOL_ID_NONE {
		return true
	}
	sym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, tpd.symbol))
	if sym == nil || binder.symbol_decl_count(c.pb, sym) != 1 {
		return true
	}
	tp_decl := binder.symbol_first_decl(sym)
	if tp_decl.file != decl.file {
		return true
	}
	f := binder.get_file(c.pb, decl.file)
	if f == nil || int(decl.node) >= len(f.nodes) || int(tp_decl.node) >= len(f.parents) {
		return true
	}

	tp_name := atom_str(c, sym.name)
	is_this := tpd.is_this_type

	container := tp_decl.node
	if !is_this {
		container = f.parents[tp_decl.node]
		if container != syntax.NODE_ID_NONE && int(container) < len(f.nodes) {
			if _, is_tpd := f.nodes[container].(^ast.Ts_Type_Parameter_Declaration); is_tpd {
				container = f.parents[container]
			}
		}
	}

	// Walk from `decl.node` up to `container`: bail true on missing container,
	// intervening statement blocks, or enclosing conditional `extends` clauses referencing `tp`.
	cur := decl.node
	reached := false
	for step := 0; cur != syntax.NODE_ID_NONE && int(cur) < len(f.nodes) && step < 256; step += 1 {
		if cur == container {
			reached = true
			break
		}
		if cur != decl.node {
			#partial switch n in f.nodes[cur] {
			case ^ast.Block_Stmt, ^ast.Function_Body:
				return true
			case ^ast.Ts_Conditional_Type:
				if n != nil && _ts_type_possibly_refs_param(c, n.extends_type, tp_name, is_this) {
					return true
				}
			}
		}
		cur = f.parents[cur]
	}
	if !reached {
		return true
	}

	return _node_possibly_refs_param(c, f.nodes[decl.node], tp_name, is_this)
}

// Collect any source `Type_Id` bound in `mapper_id` into a stack/heap buffer.
@(private = "file")
_collect_mapper_source_params_buf :: proc(
	c: ^Checker,
	mapper_id: ct.Mapper_Id,
	stack_buf: ^[16]ct.Type_Id,
	stack_len: ^int,
	heap_buf: ^[dynamic]ct.Type_Id,
	use_heap: ^bool,
	depth: int = 0,
) {
	if mapper_id == ct.MAPPER_ID_NONE || depth >= 32 {
		return
	}
	m_ptr := ct.store_mapper(&c.store, mapper_id)
	if m_ptr == nil {
		return
	}
	m := m_ptr^
	switch m.kind {
	case .Identity:
	case .Simple:
		_push_unique_param_buf(c.heap_alloc, stack_buf, stack_len, heap_buf, use_heap, ct.Type_Id(m.a))
	case .Array:
		srcs := ct.store_type_list(&c.store, ct.Type_List_Id(m.a))
		for s in srcs {
			_push_unique_param_buf(c.heap_alloc, stack_buf, stack_len, heap_buf, use_heap, s)
		}
	case .Merged, .Composite:
		_collect_mapper_source_params_buf(c, ct.Mapper_Id(m.a), stack_buf, stack_len, heap_buf, use_heap, depth + 1)
		_collect_mapper_source_params_buf(c, ct.Mapper_Id(m.b), stack_buf, stack_len, heap_buf, use_heap, depth + 1)
	}
}

@(private = "file")
_push_unique_param_buf :: proc(
	alloc: mem.Allocator,
	stack_buf: ^[16]ct.Type_Id,
	stack_len: ^int,
	heap_buf: ^[dynamic]ct.Type_Id,
	use_heap: ^bool,
	tp: ct.Type_Id,
) {
	if tp == ct.TYPE_NONE {
		return
	}
	if !use_heap^ {
		for i in 0 ..< stack_len^ {
			if stack_buf[i] == tp {
				return
			}
		}
		if stack_len^ < len(stack_buf^) {
			stack_buf[stack_len^] = tp
			stack_len^ += 1
			return
		}
		hb, err := make([dynamic]ct.Type_Id, stack_len^, 32, alloc)
		if err != nil {
			return
		}
		copy(hb[:], stack_buf[:stack_len^])
		heap_buf^ = hb
		use_heap^ = true
	} else {
		for existing in heap_buf^ {
			if existing == tp {
				return
			}
		}
	}
	_, _ = append(heap_buf, tp)
}

// Compute (and cache per AST `decl`) the list of referenced outer type parameters
// (including enclosing class/interface hierarchy `this_type`s).
@(private = "file", require_results)
_get_cached_referenced_outer_params :: proc(
	c: ^Checker,
	decl: binder.Node_Ref,
) -> (ct.Type_List_Id, bool) {
	if !_has_real_decl(decl) {
		return ct.TYPE_LIST_NONE, false
	}
	cache_a := u32(decl.file) + 1
	cache_b := u32(decl.node)
	if cached, hit := _steady_pair_map_get(&c.outer_params_cache, cache_a, cache_b); hit {
		return ct.Type_List_Id(u32(cached) - 1), true
	}

	raw_outer, r_err := make([dynamic]ct.Type_Id, 0, 8, c.heap_alloc)
	if r_err != nil {
		return ct.TYPE_LIST_NONE, false
	}
	defer delete(raw_outer)

	if !get_outer_type_params(c, decl, &raw_outer, include_this_types = true) {
		return ct.TYPE_LIST_NONE, false
	}

	kept_slice := raw_outer[:]
	kept_stack: [16]ct.Type_Id = ---
	kept_len := 0
	kept_heap: [dynamic]ct.Type_Id
	use_kept_heap := false
	defer if use_kept_heap {
		delete(kept_heap)
	}

	has_this_tp := false
	for tp in raw_outer {
		if tpd := ct.store_type_param(&c.store, tp); tpd != nil && tpd.is_this_type {
			has_this_tp = true
		}
	}

	// Fast path: 0 or 1 outer type param needs zero AST walk (100% conservative & sound:
	// `instantiate_type` already proved `could_contain_type_variables == true`).
	if len(raw_outer) >= 2 {
		for tp in raw_outer {
			if is_type_param_possibly_referenced(c, tp, decl) {
				_push_unique_param_buf(c.heap_alloc, &kept_stack, &kept_len, &kept_heap, &use_kept_heap, tp)
			}
		}
		kept_slice = kept_heap[:] if use_kept_heap else kept_stack[:kept_len]
	}
	list_id, l_err := ct.intern_type_list(&c.store, kept_slice)
	if l_err != nil {
		return ct.TYPE_LIST_NONE, false
	}

	// Only cache when no enclosing class/interface hierarchy is still resolving base types.
	can_cache_decl := !has_this_tp || (c.members_resolving_depth == 0 && len(c.pending_heritage_merges) == 0)
	if can_cache_decl {
		_steady_pair_map_put(&c.outer_params_cache, cache_a, cache_b, ct.Type_Id(u32(list_id) + 1))
	}
	return list_id, true
}

// Flatten `(inner_mapper, outer_mapper)` at AST boundary `decl` onto referenced outer
// type parameters (plus optional `own_params` for signatures).
// Zero heap allocations on the common path (`<= 16` params) via `outer_params_cache`!
@(private = "file", require_results)
_flatten_boundary_mapper :: proc(
	c: ^Checker,
	decl: binder.Node_Ref,
	inner_mapper: ct.Mapper_Id,
	outer_mapper: ct.Mapper_Id,
	own_params: []ct.Type_Id,
	canon_cache: ^Canonical_Inst_Cache = nil,
	cache_origin: ct.Type_Id = ct.TYPE_NONE,
	need_unchanged_args: bool = false,
) -> (arg_list: ct.Type_List_Id, flat_mapper: ct.Mapper_Id, cached_res: ct.Type_Id, changed: bool, can_use_canonical: bool, ok: bool) {
	outer_list, outer_ok := _get_cached_referenced_outer_params(c, decl)
	if !outer_ok {
		return ct.TYPE_LIST_NONE, ct.MAPPER_ID_NONE, ct.TYPE_NONE, false, false, false
	}

	outer_slice := ct.store_type_list(&c.store, outer_list)

	params_stack: [16]ct.Type_Id = ---
	params_len := 0
	params_heap: [dynamic]ct.Type_Id
	use_params_heap := false
	defer if use_params_heap {
		delete(params_heap)
	}

	for tp in outer_slice {
		_push_unique_param_buf(c.heap_alloc, &params_stack, &params_len, &params_heap, &use_params_heap, tp)
	}
	for tp in own_params {
		_push_unique_param_buf(c.heap_alloc, &params_stack, &params_len, &params_heap, &use_params_heap, tp)
	}
	canon_count := len(params_heap) if use_params_heap else params_len

	// Preserve any extra/synthetic source params already bound in `inner_mapper`.
	if inner_mapper != ct.MAPPER_ID_NONE {
		_collect_mapper_source_params_buf(c, inner_mapper, &params_stack, &params_len, &params_heap, &use_params_heap)
	}
	params := params_heap[:] if use_params_heap else params_stack[:params_len]
	has_extra := len(params) > canon_count

	n := len(params)
	if n == 0 {
		return ct.TYPE_LIST_NONE, ct.MAPPER_ID_NONE, ct.TYPE_NONE, false, true, true
	}

	args_stack: [16]ct.Type_Id = ---
	args, args_heap := _stack_or_heap_alloc(ct.Type_Id, args_stack[:], n, c.heap_alloc)
	if len(args) != n {
		return ct.TYPE_LIST_NONE, ct.MAPPER_ID_NONE, ct.TYPE_NONE, false, false, false
	}
	defer if args_heap {
		delete(args, c.heap_alloc)
	}

	outer_m := ct.store_mapper(&c.store, outer_mapper)
	outer_m_kind := outer_m.kind if outer_m != nil else ct.Mapper_Kind.Identity
	outer_m_a := outer_m.a if outer_m != nil else 0
	outer_m_b := outer_m.b if outer_m != nil else 0

	any_changed := false
	non_id_count := 0
	if inner_mapper == ct.MAPPER_ID_NONE && outer_m != nil {
		#partial switch outer_m_kind {
		case .Identity:
			for p, i in params {
				args[i] = p
			}
		case .Simple:
			src_tp := ct.Type_Id(outer_m_a)
			tgt_tp := ct.Type_Id(outer_m_b)
			for p, i in params {
				mapped_t := tgt_tp if p == src_tp else p
				args[i] = mapped_t
				if mapped_t != p {
					any_changed = true
					non_id_count += 1
				}
			}
		case .Array:
			o_srcs := ct.store_type_list(&c.store, ct.Type_List_Id(outer_m_a))
			o_tgts := ct.store_type_list(&c.store, ct.Type_List_Id(outer_m_b))
			for p, i in params {
				mapped_t := p
				for os, oi in o_srcs {
					if os == p {
						mapped_t = o_tgts[oi] if oi < len(o_tgts) else ct.TYPE_ANY
						break
					}
				}
				args[i] = mapped_t
				if mapped_t != p {
					any_changed = true
					non_id_count += 1
				}
			}
		case:
			for p, i in params {
				mapped_t := _apply_mapper_to_type_param(c, p, outer_mapper)
				args[i] = mapped_t
				if mapped_t != p {
					any_changed = true
					non_id_count += 1
				}
			}
		}
	} else {
		for p, i in params {
			prev_t := p
			mapped_t: ct.Type_Id
			if inner_mapper != ct.MAPPER_ID_NONE {
				if t1, bound := _apply_mapper_lookup(c, p, inner_mapper, 0); bound {
					prev_t = t1
					mapped_t = instantiate_type(c, t1, outer_mapper)
				} else {
					mapped_t = _apply_mapper_to_type_param(c, p, outer_mapper)
				}
			} else {
				mapped_t = _apply_mapper_to_type_param(c, p, outer_mapper)
			}
			args[i] = mapped_t
			if mapped_t != prev_t {
				any_changed = true
			}
			if mapped_t != p {
				non_id_count += 1
			}
		}
	}

	can_canon := !has_extra
	if !any_changed && !need_unchanged_args {
		return ct.TYPE_LIST_NONE, inner_mapper, ct.TYPE_NONE, false, can_canon, true
	}

	al := ct.TYPE_LIST_NONE
	if can_canon {
		al_res, al_err := ct.intern_type_list(&c.store, args[:canon_count])
		if al_err == nil {
			al = al_res
		} else {
			can_canon = false
		}
	}

	if !any_changed {
		return al, inner_mapper, ct.TYPE_NONE, false, can_canon, true
	}

	// Probe caller's canonical cache BEFORE allocating `flat_mapper` (`_intern_mapper` + 2x `intern_type_list`).
	if can_canon && canon_cache != nil && cache_origin != ct.TYPE_NONE {
		if cached, hit := _canonical_inst_cache_get(canon_cache, cache_origin, al); hit {
			return al, ct.MAPPER_ID_NONE, cached, true, true, true
		}
	}

	// Construct depth-1 flat mapper containing only non-identity bindings (so `Array` collapses to
	// `Simple` or `MAPPER_ID_NONE` whenever possible!).
	fm := ct.MAPPER_ID_NONE
	if non_id_count == 1 {
		for p, i in params {
			if args[i] != p {
				if outer_m_kind == .Simple && ct.Type_Id(outer_m_a) == p && ct.Type_Id(outer_m_b) == args[i] {
					fm = outer_mapper
				} else {
					fm, _ = ct.make_simple_mapper(&c.store, p, args[i])
				}
				break
			}
		}
	} else if non_id_count > 1 {
		if non_id_count == canon_count && !has_extra && len(own_params) == 0 &&
			outer_m_kind == .Array && ct.Type_List_Id(outer_m_a) == outer_list && ct.Type_List_Id(outer_m_b) == al {
			fm = outer_mapper
		} else {
			f_srcs_stack: [16]ct.Type_Id = ---
			f_tgts_stack: [16]ct.Type_Id = ---
			f_srcs, fs_heap := _stack_or_heap_alloc(ct.Type_Id, f_srcs_stack[:], non_id_count, c.heap_alloc)
			f_tgts, ft_heap := _stack_or_heap_alloc(ct.Type_Id, f_tgts_stack[:], non_id_count, c.heap_alloc)
			defer {
				if fs_heap {
					delete(f_srcs, c.heap_alloc)
				}
				if ft_heap {
					delete(f_tgts, c.heap_alloc)
				}
			}
			if len(f_srcs) == non_id_count && len(f_tgts) == non_id_count {
				wi := 0
				for p, i in params {
					if args[i] != p {
						f_srcs[wi] = p
						f_tgts[wi] = args[i]
						wi += 1
					}
				}
				fm, _ = ct.make_array_mapper(&c.store, f_srcs, f_tgts)
			}
		}
	}

	return al, fm, ct.TYPE_NONE, true, can_canon, true
}

// Return true iff any source `Type_Parameter` in `mapper_id` belongs to a lexical scope
// that encloses `decl` (or cannot be proven disjoint from `decl`).
// Because TypeScript is strictly lexically scoped, a deferred conditional or mapped AST node
// at `decl` can ONLY directly reference type parameters whose declaring scope encloses `decl`.
@(private = "file", require_results)
_mapper_sources_enclose_decl :: proc(
	c: ^Checker,
	decl: binder.Node_Ref,
	mapper_id: ct.Mapper_Id,
	depth: int,
) -> bool {
	if !_has_real_decl(decl) || mapper_id == ct.MAPPER_ID_NONE || depth >= 32 {
		return true
	}
	m_ptr := ct.store_mapper(&c.store, mapper_id)
	if m_ptr == nil {
		return true
	}
	m := m_ptr^
	switch m.kind {
	case .Identity:
		return false
	case .Simple:
		return _type_param_encloses_decl(c, ct.Type_Id(m.a), decl)
	case .Array:
		srcs := ct.store_type_list(&c.store, ct.Type_List_Id(m.a))
		for src in srcs {
			if _type_param_encloses_decl(c, src, decl) {
				return true
			}
		}
		return false
	case .Merged, .Composite:
		return _mapper_sources_enclose_decl(c, decl, ct.Mapper_Id(m.a), depth + 1) ||
			_mapper_sources_enclose_decl(c, decl, ct.Mapper_Id(m.b), depth + 1)
	}
	return true
}

@(private = "file", require_results)
_type_param_encloses_decl :: proc(
	c: ^Checker,
	tp_id: ct.Type_Id,
	decl: binder.Node_Ref,
) -> bool {
	tpd := ct.store_type_param(&c.store, tp_id)
	if tpd == nil || tpd.symbol == binder.SYMBOL_ID_NONE {
		return true
	}
	sym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, tpd.symbol))
	if sym == nil || !binder.symbol_has_decls(sym) {
		return true
	}
	decl_file := binder.get_file(c.pb, decl.file)
	if decl_file == nil || int(decl.node) >= len(decl_file.nodes) {
		return true
	}
	// For `this` type params, `tpd.symbol` is the enclosing class/interface symbol itself.
	if tpd.is_this_type {
		decl_span := ast.node_span(decl_file.nodes[decl.node])
		it := binder.symbol_decl_iter(c.pb, sym)
		for dref in binder.symbol_decl_next(&it) {
			if dref.file != decl.file {
				continue
			}
			if int(dref.node) >= len(decl_file.nodes) {
				return true
			}
			p_span := ast.node_span(decl_file.nodes[dref.node])
			if p_span.start <= decl_span.start && decl_span.end <= p_span.end {
				return true
			}
		}
		return false
	}
	// Regular type parameters: `dref` is the `Ts_Type_Parameter` AST node, whose `node_scope`
	// is the lexical scope owning that type parameter. `decl` can only reference `tp_id` if
	// `tp_scope` lies on `decl`'s lexical scope ancestor chain (same file + ancestor scope).
	if int(decl.node) >= len(decl_file.node_scope) {
		return true
	}
	decl_scope := decl_file.node_scope[decl.node]
	it := binder.symbol_decl_iter(c.pb, sym)
	for dref in binder.symbol_decl_next(&it) {
		if dref.file != decl.file {
			continue
		}
		if int(dref.node) >= len(decl_file.node_scope) {
			return true
		}
		tp_scope := decl_file.node_scope[dref.node]
		if tp_scope == 0 {
			return true
		}
		cur := decl_scope
		for step := 0; cur != 0 && int(cur) < len(decl_file.scopes) && step < 128; step += 1 {
			if cur == tp_scope {
				return true
			}
			cur = decl_file.scopes[cur].parent
		}
	}
	return false
}

// Instantiate the target types of a flat `inner_mapper` under `outer_mapper`.
// Returns `(new_mapper, changed, handled)`: when `handled && !changed`, composing
// `inner_mapper` with `outer_mapper` is a guaranteed no-op for closed deferred types!
@(private = "file", require_results)
_remap_mapper_targets :: proc(
	c: ^Checker,
	inner_mapper: ct.Mapper_Id,
	outer_mapper: ct.Mapper_Id,
	depth: int = 0,
) -> (ct.Mapper_Id, bool, bool) {
	if inner_mapper == ct.MAPPER_ID_NONE || depth >= 16 {
		return inner_mapper, false, false
	}
	m_ptr := ct.store_mapper(&c.store, inner_mapper)
	if m_ptr == nil {
		return inner_mapper, false, false
	}
	m := m_ptr^
	switch m.kind {
	case .Identity:
		return inner_mapper, false, true
	case .Simple:
		src := ct.Type_Id(m.a)
		tgt := ct.Type_Id(m.b)
		nt := instantiate_type(c, tgt, outer_mapper)
		if nt == tgt {
			return inner_mapper, false, true
		}
		nm, err := ct.make_simple_mapper(&c.store, src, nt)
		if err != nil {
			return inner_mapper, false, false
		}
		return nm, true, true
	case .Array:
		m_srcs := ct.store_type_list(&c.store, ct.Type_List_Id(m.a))
		m_tgts := ct.store_type_list(&c.store, ct.Type_List_Id(m.b))
		srcs_stack: [8]ct.Type_Id = ---
		tgts_stack: [8]ct.Type_Id = ---
		srcs, srcs_heap := _stack_or_heap_copy(m_srcs, srcs_stack[:], c.heap_alloc)
		tgts, tgts_heap := _stack_or_heap_copy(m_tgts, tgts_stack[:], c.heap_alloc)
		defer {
			if srcs_heap {
				delete(srcs, c.heap_alloc)
			}
			if tgts_heap {
				delete(tgts, c.heap_alloc)
			}
		}
		if len(srcs) != len(m_srcs) || len(tgts) != len(m_tgts) {
			return inner_mapper, false, false
		}
		changed := false
		for &t in tgts {
			nt := instantiate_type(c, t, outer_mapper)
			if nt != t {
				t = nt
				changed = true
			}
		}
		if !changed {
			return inner_mapper, false, true
		}
		nm, err := ct.make_array_mapper(&c.store, srcs, tgts)
		if err != nil {
			return inner_mapper, false, false
		}
		return nm, true, true
	case .Merged:
		m1, m2 := ct.Mapper_Id(m.a), ct.Mapper_Id(m.b)
		nm1, ch1, ok1 := _remap_mapper_targets(c, m1, outer_mapper, depth + 1)
		if !ok1 {
			return inner_mapper, false, false
		}
		nm2, ch2, ok2 := _remap_mapper_targets(c, m2, outer_mapper, depth + 1)
		if !ok2 {
			return inner_mapper, false, false
		}
		if !ch1 && !ch2 {
			return inner_mapper, false, true
		}
		nm, err := ct.merge_mappers(&c.store, nm1, nm2)
		if err != nil {
			return inner_mapper, false, false
		}
		return nm, true, true
	case .Composite:
		return inner_mapper, false, false
	}
	return inner_mapper, false, false
}

// Resolve a Type_Parameter through any composable mapper (Simple, Array, Merged, Composite),
// properly instantiating composite results (e.g. `T -> U[]` followed by `U -> number` => `number[]`).
@(private = "file", require_results)
_apply_mapper_to_type_param :: proc(
	c: ^Checker,
	tp_id: ct.Type_Id,
	mapper_id: ct.Mapper_Id,
	depth: int = 0,
) -> ct.Type_Id {
	if mapper_id == ct.MAPPER_ID_NONE || depth >= 64 {
		return tp_id
	}
	m_ptr := ct.store_mapper(&c.store, mapper_id)
	if m_ptr == nil {
		return tp_id
	}
	m := m_ptr^
	switch m.kind {
	case .Identity:
		return tp_id
	case .Simple:
		if tp_id == ct.Type_Id(m.a) {
			return ct.Type_Id(m.b)
		}
		return tp_id
	case .Array:
		srcs := ct.store_type_list(&c.store, ct.Type_List_Id(m.a))
		tgts := ct.store_type_list(&c.store, ct.Type_List_Id(m.b))
		for src, i in srcs {
			if src == tp_id {
				return tgts[i] if i < len(tgts) else ct.TYPE_ANY
			}
		}
		return tp_id
	case .Merged:
		m1, m2 := ct.Mapper_Id(m.a), ct.Mapper_Id(m.b)
		if t1, ok := _apply_mapper_lookup(c, tp_id, m1, depth + 1); ok {
			return t1
		}
		return _apply_mapper_to_type_param(c, tp_id, m2, depth + 1)
	case .Composite:
		m1, m2 := ct.Mapper_Id(m.a), ct.Mapper_Id(m.b)
		if t1, ok := _apply_mapper_lookup(c, tp_id, m1, depth + 1); ok {
			return instantiate_type(c, t1, m2)
		}
		return _apply_mapper_to_type_param(c, tp_id, m2, depth + 1)
	}
	return tp_id
}

@(private = "file", require_results)
_apply_mapper_lookup :: proc(
	c: ^Checker,
	tp_id: ct.Type_Id,
	mapper_id: ct.Mapper_Id,
	depth: int,
) -> (ct.Type_Id, bool) {
	if mapper_id == ct.MAPPER_ID_NONE || depth >= 64 {
		return ct.TYPE_NONE, false
	}
	m_ptr := ct.store_mapper(&c.store, mapper_id)
	if m_ptr == nil {
		return ct.TYPE_NONE, false
	}
	m := m_ptr^
	switch m.kind {
	case .Identity:
		return ct.TYPE_NONE, false
	case .Simple:
		if tp_id == ct.Type_Id(m.a) {
			return ct.Type_Id(m.b), true
		}
		return ct.TYPE_NONE, false
	case .Array:
		srcs := ct.store_type_list(&c.store, ct.Type_List_Id(m.a))
		tgts := ct.store_type_list(&c.store, ct.Type_List_Id(m.b))
		for src, i in srcs {
			if src == tp_id {
				return (tgts[i] if i < len(tgts) else ct.TYPE_ANY), true
			}
		}
		return ct.TYPE_NONE, false
	case .Merged:
		m1, m2 := ct.Mapper_Id(m.a), ct.Mapper_Id(m.b)
		if t1, ok := _apply_mapper_lookup(c, tp_id, m1, depth + 1); ok {
			return t1, true
		}
		return _apply_mapper_lookup(c, tp_id, m2, depth + 1)
	case .Composite:
		m1, m2 := ct.Mapper_Id(m.a), ct.Mapper_Id(m.b)
		if t1, ok := _apply_mapper_lookup(c, tp_id, m1, depth + 1); ok {
			return instantiate_type(c, t1, m2), true
		}
		return _apply_mapper_lookup(c, tp_id, m2, depth + 1)
	}
	return ct.TYPE_NONE, false
}

@(private = "package", require_results)
_is_local_class_object :: proc(c: ^Checker, h: ^ct.Type_Header) -> bool {
	if h == nil || (.Class not_in h.object_flags) {
		return false
	}
	if (.Anonymous in h.object_flags) || h.symbol == binder.SYMBOL_ID_NONE {
		return true
	}
	sym := binder.get_symbol(c.pb, h.symbol)
	if sym == nil || sym.name == str.ATOM_NONE {
		return true
	}
	ref := sym.value_declaration if sym.value_declaration != binder.NODE_REF_NONE else sym.first_decl
	if ref == binder.NODE_REF_NONE {
		return false
	}
	f := binder.get_file(c.pb, ref.file)
	if f == nil || int(ref.node) >= len(f.nodes) {
		return false
	}
	if cls, ok := f.nodes[ref.node].(^ast.Class_Node); ok && cls != nil && cls.kind == .Expression {
		return true
	}
	if int(ref.node) < len(f.parents) {
		cur := f.parents[ref.node]
		for step := 0; cur != syntax.NODE_ID_NONE && int(cur) < len(f.nodes) && step < 64; step += 1 {
			#partial switch _ in f.nodes[cur] {
			case ^ast.Function_Node, ^ast.Arrow_Function_Expr, ^ast.Method_Definition, ^ast.Class_Node:
				return true
			}
			cur = f.parents[cur]
		}
	}
	return false
}

@(private = "file", require_results)
_instantiate_object_type :: proc(
	c: ^Checker,
	type_id: ct.Type_Id,
	mapper_id: ct.Mapper_Id,
) -> (ct.Type_Id, bool) {
	h := ct.store_header(&c.store, type_id)
	obj := ct.store_object(&c.store, type_id)
	if h == nil || obj == nil {
		return type_id, false
	}

	// Generic type reference `Foo<T, U>` -> instantiate its type arguments and intern via `make_type_reference`!
	// Uses lazy deferred shell allocation on cycle detection so non-cyclic refs stay 100% canonically interned
	// with zero extra allocation, while recursive generic refs (e.g. `type Tree<T> = T | Tree<T>[] | Promise<Tree<T>>`)
	// instantiate in O(N) with exact cyclic structure.
	if (.Reference in h.object_flags) && obj.target != ct.TYPE_NONE {
		obj_type_args := ct.object_type_args(&c.store, obj)
		if len(obj_type_args) > 0 {
			if obj_type_args[0] == ct.TYPE_NONE && (len(c.pending_deferred_types) > 0 || c.draining_deferred_depth > 0) {
				if pend, found := _find_pending_deferred_entry(c, type_id); found &&
					(pend.kind == .Array_Type || pend.kind == .Type_Ref_Args || pend.kind == .Instantiated_Ref) {
					root_src := type_id
					eff_mapper := mapper_id
					if pend.kind == .Instantiated_Ref && pend.src_type != ct.TYPE_NONE {
						root_src = pend.src_type
						eff_mapper = _compose_flat_mapper(c, pend.mapper, mapper_id)
					} else {
						eff_mapper = _compose_flat_mapper(c, ct.MAPPER_ID_NONE, mapper_id)
					}
					if eff_mapper == ct.MAPPER_ID_NONE {
						return root_src, true
					}
					if src_obj := ct.store_object(&c.store, root_src); src_obj != nil {
						src_args := ct.object_type_args(&c.store, src_obj)
						if len(src_args) > 0 && src_args[0] != ct.TYPE_NONE {
							return instantiate_type(c, root_src, eff_mapper), true
						}
					}
					if existing, ex_ok := _find_pending_instantiated_entry(c, .Instantiated_Ref, root_src, eff_mapper); ex_ok {
						return existing, true
					}
					target := obj.target
					arity := len(obj_type_args)
					shell, s_err := ct.make_deferred_type_reference(&c.store, target, arity)
					if s_err != nil {
						return ct.TYPE_ERROR, true
					}
					_, _ = append(&c.pending_deferred_types, Pending_Deferred_Type{
						type_id  = shell,
						kind     = .Instantiated_Ref,
						src_type = root_src,
						mapper   = eff_mapper,
					})
					return shell, true
				}
			}
			target := obj.target
			arity := len(obj_type_args)
			for &entry in c.instantiating_objects {
				if entry.src == type_id && entry.mapper == mapper_id {
					if entry.dst == ct.TYPE_NONE {
						shell, s_err := ct.make_deferred_type_reference(&c.store, target, arity)
						if s_err != nil {
							return ct.TYPE_ERROR, true
						}
						entry.dst = shell
						c.unpopulated_inst_shells += 1
					}
					return entry.dst, true
				}
			}

			args_stack: [8]ct.Type_Id = ---
			args, args_heap := _stack_or_heap_copy(obj_type_args, args_stack[:], c.heap_alloc)
			defer if args_heap {
				delete(args, c.heap_alloc)
			}

			_, _ = append(&c.instantiating_objects, Instantiating_Object_Entry{src = type_id, mapper = mapper_id, dst = ct.TYPE_NONE})
			changed := false
			hits_before := c.instantiation_limit_hits
			aborted := false
			for a, i in args {
				if _should_abort_instantiation(c, hits_before) {
					aborted = true
					break
				}
				ia := instantiate_type(c, a, mapper_id)
				if ia != a {
					changed = true
				}
				args[i] = ia
			}
			popped := pop(&c.instantiating_objects)
			if aborted {
				if popped.dst != ct.TYPE_NONE {
					c.unpopulated_inst_shells -= 1
				}
				return ct.TYPE_ERROR, false
			}
			if popped.dst != ct.TYPE_NONE {
				_ = ct.object_set_type_args(&c.store, popped.dst, args)
				c.unpopulated_inst_shells -= 1
				return popped.dst, false
			}
			if !changed {
				return type_id, false
			}
			res, _ := ct.make_type_reference(&c.store, target, args)
			return res, false
		}
	}

	// Nominal class/interface: non-generic top-level class/interface has no free type params;
	// generic (`this` on `Array<T>`, `Map<K, V>`, etc.) maps cleanly to an interned `Type_Reference`!
	// Local/anonymous class expressions inside generic functions (`function foo<T>(x = class { prop!: T })`)
	// may capture outer type parameters even with 0 own type params, so let them instantiate members.
	if (.Class in h.object_flags) || (.Interface in h.object_flags) {
		obj_tparams := ct.object_type_params(&c.store, obj)
		if len(obj_tparams) == 0 {
			if !_is_local_class_object(c, h) {
				return type_id, false
			}
		} else {
			tp_stack: [8]ct.Type_Id = ---
			tparams, tp_heap := _stack_or_heap_copy(obj_tparams, tp_stack[:], c.heap_alloc)
			defer if tp_heap {
				delete(tparams, c.heap_alloc)
			}
			changed := false
			for tp, i in tparams {
				mapped := _apply_mapper_to_type_param(c, tp, mapper_id)
				if mapped != tp {
					tparams[i] = mapped
					changed = true
				}
			}
			if !changed {
				return type_id, false
			}
			res, _ := ct.make_type_reference(&c.store, type_id, tparams)
			return res, false
		}
	}

	// Anonymous object / function / type literal: lazy deferred shell matching `tsgo`
	// `instantiateAnonymousType` (`checker.go:22572-22595`), deferring member & signature
	// instantiation until accessed so recursive generic type aliases with generic fluent
	// overloads (e.g. Vitest `TestAPI<ExtraContext>.extend` / `.override`) never eagerly
	// blow up exponentially or observe half-populated cyclic targets!
	if type_id == ct.TYPE_EMPTY_OBJECT {
		return type_id, false
	}
	if (.Anonymous in h.object_flags) && (.Class not_in h.object_flags) && (.Interface not_in h.object_flags) &&
		(.Reference not_in h.object_flags) && (.Is_Constructor_Type not_in h.object_flags) {
		if (.Members_Resolved in h.object_flags) &&
			len(ct.object_props(&c.store, obj)) == 0 &&
			len(ct.object_call_sigs(&c.store, obj)) == 0 &&
			len(ct.object_construct_sigs(&c.store, obj)) == 0 &&
			len(ct.object_index_infos(&c.store, obj)) == 0 {
			return type_id, false
		}
		orig_flags := h.object_flags
		orig_sym := h.symbol
		orig_name := obj.name
		orig_decl := obj.decl
		// Fast identity skip: if `type_id` does not mention ANY source type parameter of
		// `mapper_id` (e.g. generic method constraint `BodyData<Options>` under outer class
		// mapper `[P -> any, I -> {}]`), return `type_id` unchanged without allocating a
		// redundant lazy shell!
		if !_mapper_affects_type(c, type_id, mapper_id) {
			return type_id, false
		}
		base_target := type_id
		eff_mapper := mapper_id
		if (.Instantiated in orig_flags) && (.Members_Resolved not_in orig_flags) &&
			obj.target != ct.TYPE_NONE && obj.mapper != ct.MAPPER_ID_NONE {
			base_target = obj.target
			combined, c_err := ct.combine_mappers(&c.store, obj.mapper, mapper_id)
			if c_err != nil || combined == ct.MAPPER_ID_NONE {
				return ct.TYPE_ERROR, false
			}
			eff_mapper = combined
		}
		if cached, hit := _inst_memo_get(&c.inst_memo, base_target, eff_mapper); hit {
			return cached, false
		}
		new_flags := (orig_flags - {.Fresh_Literal, .Members_Resolved, .Members_Resolving, .Contains_Type_Variables_Computed, .Contains_Type_Variables}) | {.Instantiated, .Base_Types_Resolved}
		new_id, err := ct.make_object_type(&c.store, new_flags, orig_sym, orig_name)
		if err != nil {
			return type_id, false
		}
		nobj := ct.store_object(&c.store, new_id)
		nobj.decl = orig_decl
		nobj.target = base_target
		nobj.mapper = eff_mapper
		if base_target != type_id && !c.oom && !c.file_aborted && !c.store.budget_exceeded &&
			c.resolving_type_alias_depth == 0 && len(c.pending_deferred_types) == 0 && c.unpopulated_inst_shells == 0 {
			_inst_memo_put(&c.inst_memo, base_target, eff_mapper, new_id)
		}
		return new_id, false
	}
	for &entry in c.instantiating_objects {
		if entry.src == type_id && entry.mapper == mapper_id {
			if entry.dst == ct.TYPE_NONE {
				ch := ct.store_header(&c.store, type_id)
				cobj := ct.store_object(&c.store, type_id)
				if ch == nil || cobj == nil {
					return type_id, true
				}
				c_flags := ch.object_flags
				c_sym := ch.symbol
				c_name := cobj.name
				c_decl := cobj.decl
				shell, s_err := ct.make_object_type(&c.store, (c_flags - {.Fresh_Literal}) | {.Instantiated, .Members_Resolved, .Base_Types_Resolved}, c_sym, c_name)
				if s_err != nil {
					return ct.TYPE_ERROR, true
				}
				ct.store_object(&c.store, shell).decl = c_decl
				entry.dst = shell
				c.unpopulated_inst_shells += 1
			}
			return entry.dst, true
		}
	}

	ensure_object_members_resolved(c, type_id)
	h = ct.store_header(&c.store, type_id)
	obj = ct.store_object(&c.store, type_id)
	obj_props := ct.object_props(&c.store, obj)
	obj_calls := ct.object_call_sigs(&c.store, obj)
	obj_ctors := ct.object_construct_sigs(&c.store, obj)
	obj_idxs := ct.object_index_infos(&c.store, obj)
	if h == nil || obj == nil || (len(obj_props) == 0 && len(obj_calls) == 0 && len(obj_ctors) == 0 && len(obj_idxs) == 0) {
		return type_id, false
	}

	// Snapshot members before instantiating (store may grow).
	props_stack: [16]ct.Prop_Info = ---
	props_snap, props_heap := _stack_or_heap_copy(obj_props, props_stack[:], c.heap_alloc)
	defer if props_heap {
		delete(props_snap, c.heap_alloc)
	}

	calls_stack: [8]ct.Sig_Id = ---
	calls_snap, calls_heap := _stack_or_heap_copy(obj_calls, calls_stack[:], c.heap_alloc)
	defer if calls_heap {
		delete(calls_snap, c.heap_alloc)
	}

	ctors_stack: [8]ct.Sig_Id = ---
	ctors_snap, ctors_heap := _stack_or_heap_copy(obj_ctors, ctors_stack[:], c.heap_alloc)
	defer if ctors_heap {
		delete(ctors_snap, c.heap_alloc)
	}

	idx_stack: [4]ct.Index_Info = ---
	idx_snap, idx_heap := _stack_or_heap_copy(obj_idxs, idx_stack[:], c.heap_alloc)
	defer if idx_heap {
		delete(idx_snap, c.heap_alloc)
	}

	orig_flags := h.object_flags
	orig_sym := h.symbol
	orig_name := obj.name
	orig_decl := obj.decl

	_, _ = append(&c.instantiating_objects, Instantiating_Object_Entry{src = type_id, mapper = mapper_id, dst = ct.TYPE_NONE})

	changed := false
	hits_before := c.instantiation_limit_hits
	aborted := false
	for &p in props_snap {
		if _should_abort_instantiation(c, hits_before) {
			aborted = true
			break
		}
		nt := instantiate_type(c, p.type_id, mapper_id)
		if nt != p.type_id {
			p.type_id = nt
			changed = true
		}
		if p.write_type_id != ct.TYPE_NONE {
			if _should_abort_instantiation(c, hits_before) {
				aborted = true
				break
			}
			nw := instantiate_type(c, p.write_type_id, mapper_id)
			if nw != p.write_type_id {
				p.write_type_id = nw
				changed = true
			}
		}
	}
	if !aborted {
		for &sid in calls_snap {
			if _should_abort_instantiation(c, hits_before) {
				aborted = true
				break
			}
			nsig := instantiate_signature(c, sid, mapper_id)
			if nsig != sid {
				sid = nsig
				changed = true
			}
		}
	}
	if !aborted {
		for &sid in ctors_snap {
			if _should_abort_instantiation(c, hits_before) {
				aborted = true
				break
			}
			nsig := instantiate_signature(c, sid, mapper_id)
			if nsig != sid {
				sid = nsig
				changed = true
			}
		}
	}
	if !aborted {
		for &ii in idx_snap {
			if _should_abort_instantiation(c, hits_before) {
				aborted = true
				break
			}
			nk := instantiate_type(c, ii.key_type, mapper_id)
			nv := instantiate_type(c, ii.value_type, mapper_id)
			if nk != ii.key_type || nv != ii.value_type {
				ii.key_type = nk
				ii.value_type = nv
				changed = true
			}
		}
	}

	popped := pop(&c.instantiating_objects)
	if aborted {
		if popped.dst != ct.TYPE_NONE {
			c.unpopulated_inst_shells -= 1
		}
		return ct.TYPE_ERROR, false
	}
	if popped.dst == ct.TYPE_NONE && !changed {
		return type_id, false
	}

	out_id := popped.dst
	if out_id == ct.TYPE_NONE {
		new_id, err := ct.make_object_type(&c.store, (orig_flags - {.Fresh_Literal}) | {.Instantiated, .Members_Resolved, .Base_Types_Resolved}, orig_sym, orig_name)
		if err != nil {
			return type_id, false
		}
		ct.store_object(&c.store, new_id).decl = orig_decl
		out_id = new_id
	}

	_ = ct.object_freeze_members(&c.store, out_id, props_snap, calls_snap, ctors_snap, idx_snap, nil)
	if popped.dst != ct.TYPE_NONE {
		c.unpopulated_inst_shells -= 1
	}
	return out_id, false
}

// Collect all non-identity source type parameters bound by `mapper_id` into `out`.
// Returns `false` if the mapper exceeds `cap(out)` (caller must assume affected).
@(private = "file", require_results)
_collect_mapper_sources :: proc(
	c: ^Checker,
	mapper_id: ct.Mapper_Id,
	out: []ct.Type_Id,
	n: ^int,
	depth: int = 0,
) -> bool {
	if mapper_id == ct.MAPPER_ID_NONE {
		return true
	}
	if depth >= 16 {
		return false
	}
	m := ct.store_mapper(&c.store, mapper_id)
	if m == nil {
		return true
	}
	switch m.kind {
	case .Identity:
		return true
	case .Simple:
		src := ct.Type_Id(m.a)
		tgt := ct.Type_Id(m.b)
		if src == tgt {
			return true
		}
		for i in 0 ..< n^ {
			if out[i] == src {
				return true
			}
		}
		if n^ >= len(out) {
			return false
		}
		out[n^] = src
		n^ += 1
		return true
	case .Array:
		srcs := ct.store_type_list(&c.store, ct.Type_List_Id(m.a))
		tgts := ct.store_type_list(&c.store, ct.Type_List_Id(m.b))
		for src, idx in srcs {
			if idx < len(tgts) && src == tgts[idx] {
				continue
			}
			dup := false
			for i in 0 ..< n^ {
				if out[i] == src {
					dup = true
					break
				}
			}
			if dup {
				continue
			}
			if n^ >= len(out) {
				return false
			}
			out[n^] = src
			n^ += 1
		}
		return true
	case .Composite, .Merged:
		if !_collect_mapper_sources(c, ct.Mapper_Id(m.a), out, n, depth + 1) {
			return false
		}
		return _collect_mapper_sources(c, ct.Mapper_Id(m.b), out, n, depth + 1)
	}
	return false
}

@(private = "file", require_results)
_mapper_affects_type :: proc(c: ^Checker, tid: ct.Type_Id, mapper_id: ct.Mapper_Id) -> bool {
	srcs_buf: [16]ct.Type_Id = ---
	n := 0
	if !_collect_mapper_sources(c, mapper_id, srcs_buf[:], &n) {
		return true
	}
	if n == 0 {
		return false
	}
	return _type_mentions_any_tp(c, tid, srcs_buf[:n])
}

// Fast read-only check whether `tid` mentions any type parameter in `tps` (used by
// `instantiate_signature` so outer-only parts like `TestAPI<ExtraContext>` keep `mapper_id`
// directly instead of wrapping a dead `[K -> K']` shadow mapper around recursive types!).
@(private = "file", require_results)
_type_mentions_any_tp :: proc(c: ^Checker, tid: ct.Type_Id, tps: []ct.Type_Id) -> bool {
	if tid < ct.TYPE_FIRST_DYNAMIC || len(tps) == 0 {
		return false
	}
	if !could_contain_type_variables(c, tid) {
		return false
	}
	for tp in tps {
		if tid == tp {
			return true
		}
	}
	visited: _Type_Visit_Set = ---
	visited.len = 0
	return _type_mentions_any_tp_walk(c, tid, tps, 0, &visited)
}

@(private = "file", require_results)
_type_mentions_any_tp_walk :: proc(
	c: ^Checker,
	tid: ct.Type_Id,
	tps: []ct.Type_Id,
	depth: int,
	visited: ^_Type_Visit_Set,
) -> bool {
	if tid < ct.TYPE_FIRST_DYNAMIC {
		return false
	}
	for tp in tps {
		if tid == tp {
			return true
		}
	}
	if depth >= 16 {
		return true
	}
	h := ct.store_header(&c.store, tid)
	if h == nil {
		return false
	}
	kind := h.kind
	#partial switch kind {
	case .Intrinsic, .Literal, .Unique_Symbol, .Type_Parameter:
		return false
	}
	if !could_contain_type_variables(c, tid) {
		return false
	}
	if !_type_visit_enter(visited, tid) {
		return false
	}
	#partial switch kind {
	case .Union:
		if u := ct.store_union(&c.store, tid); u != nil {
			for m in u.types {
				if _type_mentions_any_tp_walk(c, m, tps, depth + 1, visited) {
					return true
				}
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, tid); inter != nil {
			for m in inter.types {
				if _type_mentions_any_tp_walk(c, m, tps, depth + 1, visited) {
					return true
				}
			}
		}
	case .Tuple:
		if tup := ct.store_tuple(&c.store, tid); tup != nil {
			for el in tup.elem_types {
				if _type_mentions_any_tp_walk(c, el, tps, depth + 1, visited) {
					return true
				}
			}
		}
	case .Object:
		obj := ct.store_object(&c.store, tid)
		if obj == nil {
			return false
		}
		if .Reference in h.object_flags {
			for a in ct.object_type_args(&c.store, obj) {
				if _type_mentions_any_tp_walk(c, a, tps, depth + 1, visited) {
					return true
				}
			}
			return false
		}
		if (.Class in h.object_flags) || (.Interface in h.object_flags) {
			return false
		}
		if (.Members_Resolved not_in h.object_flags) {
			if (.Instantiated in h.object_flags) && obj.target != ct.TYPE_NONE {
				return _type_mentions_any_tp_walk(c, obj.target, tps, depth + 1, visited) ||
					_mapper_targets_mention_any_tp(c, obj.mapper, tps, depth + 1, visited)
			}
			return true
		}
		for p in ct.object_props(&c.store, obj) {
			if _type_mentions_any_tp_walk(c, p.type_id, tps, depth + 1, visited) {
				return true
			}
			if p.write_type_id != ct.TYPE_NONE && _type_mentions_any_tp_walk(c, p.write_type_id, tps, depth + 1, visited) {
				return true
			}
		}
		for sid in ct.object_call_sigs(&c.store, obj) {
			if sig := ct.store_signature(&c.store, sid); sig != nil {
				for tp_id in sig.type_params {
					if tp := ct.store_type_param(&c.store, tp_id); tp != nil {
						if tp.constraint != ct.TYPE_NONE && _type_mentions_any_tp_walk(c, tp.constraint, tps, depth + 1, visited) {
							return true
						}
						if tp.default_type != ct.TYPE_NONE && _type_mentions_any_tp_walk(c, tp.default_type, tps, depth + 1, visited) {
							return true
						}
					}
				}
				if _type_mentions_any_tp_walk(c, sig.return_type, tps, depth + 1, visited) {
					return true
				}
				if sig.this_param != ct.TYPE_NONE && _type_mentions_any_tp_walk(c, sig.this_param, tps, depth + 1, visited) {
					return true
				}
				if sig.predicate.type_id != ct.TYPE_NONE && _type_mentions_any_tp_walk(c, sig.predicate.type_id, tps, depth + 1, visited) {
					return true
				}
				for prm in sig.params {
					if _type_mentions_any_tp_walk(c, prm.type_id, tps, depth + 1, visited) {
						return true
					}
				}
			}
		}
		for sid in ct.object_construct_sigs(&c.store, obj) {
			if sig := ct.store_signature(&c.store, sid); sig != nil {
				for tp_id in sig.type_params {
					if tp := ct.store_type_param(&c.store, tp_id); tp != nil {
						if tp.constraint != ct.TYPE_NONE && _type_mentions_any_tp_walk(c, tp.constraint, tps, depth + 1, visited) {
							return true
						}
						if tp.default_type != ct.TYPE_NONE && _type_mentions_any_tp_walk(c, tp.default_type, tps, depth + 1, visited) {
							return true
						}
					}
				}
				if _type_mentions_any_tp_walk(c, sig.return_type, tps, depth + 1, visited) {
					return true
				}
				if sig.predicate.type_id != ct.TYPE_NONE && _type_mentions_any_tp_walk(c, sig.predicate.type_id, tps, depth + 1, visited) {
					return true
				}
				for prm in sig.params {
					if _type_mentions_any_tp_walk(c, prm.type_id, tps, depth + 1, visited) {
						return true
					}
				}
			}
		}
		for ii in ct.object_index_infos(&c.store, obj) {
			if _type_mentions_any_tp_walk(c, ii.key_type, tps, depth + 1, visited) ||
				_type_mentions_any_tp_walk(c, ii.value_type, tps, depth + 1, visited) {
				return true
			}
		}
	case .Index:
		if idx := ct.store_index_type(&c.store, tid); idx != nil {
			return _type_mentions_any_tp_walk(c, idx.target, tps, depth + 1, visited)
		}
	case .Indexed_Access:
		if ia := ct.store_indexed_access(&c.store, tid); ia != nil {
			return _type_mentions_any_tp_walk(c, ia.object_type, tps, depth + 1, visited) ||
				_type_mentions_any_tp_walk(c, ia.index_type, tps, depth + 1, visited)
		}
	case .Conditional:
		if cd := ct.store_conditional(&c.store, tid); cd != nil {
			cd_copy := cd^
			if cd_copy.mapper != ct.MAPPER_ID_NONE && _mapper_targets_mention_any_tp(c, cd_copy.mapper, tps, depth + 1, visited) {
				return true
			}
			// Use cached outer-param analysis when available to determine EXACT free type params
			// of a lazy conditional without false-positiving on unrelated outer mappers!
			if _has_real_decl(cd_copy.decl) {
				if outer_list, outer_ok := _get_cached_referenced_outer_params(c, cd_copy.decl); outer_ok {
					for otp in ct.store_type_list(&c.store, outer_list) {
						if cd_copy.mapper != ct.MAPPER_ID_NONE {
							if _, bound := ct.mapper_lookup(&c.store, cd_copy.mapper, otp); bound {
								continue
							}
						}
						for tp in tps {
							if otp == tp {
								return true
							}
						}
					}
					return false
				}
			}
			if _type_mentions_any_tp_walk(c, cd_copy.check_type, tps, depth + 1, visited) ||
				_type_mentions_any_tp_walk(c, cd_copy.extends_type, tps, depth + 1, visited) {
				return true
			}
			if cd_copy.true_type != ct.TYPE_NONE && _type_mentions_any_tp_walk(c, cd_copy.true_type, tps, depth + 1, visited) {
				return true
			}
			if cd_copy.false_type != ct.TYPE_NONE && _type_mentions_any_tp_walk(c, cd_copy.false_type, tps, depth + 1, visited) {
				return true
			}
			if cd_copy.true_type == ct.TYPE_NONE || cd_copy.false_type == ct.TYPE_NONE {
				return true
			}
		}
	case .Mapped:
		if md := ct.store_mapped(&c.store, tid); md != nil {
			md_copy := md^
			if md_copy.mapper != ct.MAPPER_ID_NONE && _mapper_targets_mention_any_tp(c, md_copy.mapper, tps, depth + 1, visited) {
				return true
			}
			if _has_real_decl(md_copy.decl) {
				if outer_list, outer_ok := _get_cached_referenced_outer_params(c, md_copy.decl); outer_ok {
					for otp in ct.store_type_list(&c.store, outer_list) {
						if md_copy.mapper != ct.MAPPER_ID_NONE {
							if _, bound := ct.mapper_lookup(&c.store, md_copy.mapper, otp); bound {
								continue
							}
						}
						for tp in tps {
							if otp == tp {
								return true
							}
						}
					}
					return false
				}
			}
			if _type_mentions_any_tp_walk(c, md_copy.constraint_type, tps, depth + 1, visited) {
				return true
			}
			if md_copy.name_type != ct.TYPE_NONE && _type_mentions_any_tp_walk(c, md_copy.name_type, tps, depth + 1, visited) {
				return true
			}
			if md_copy.template_type == ct.TYPE_NONE || _type_mentions_any_tp_walk(c, md_copy.template_type, tps, depth + 1, visited) {
				return true
			}
		}
	case .Template_Literal:
		if tl := ct.store_template_literal(&c.store, tid); tl != nil {
			for sub in tl.types {
				if _type_mentions_any_tp_walk(c, sub, tps, depth + 1, visited) {
					return true
				}
			}
		}
	case .String_Mapping:
		if sm := ct.store_string_mapping(&c.store, tid); sm != nil {
			return _type_mentions_any_tp_walk(c, sm.target, tps, depth + 1, visited)
		}
	case .Substitution:
		if sub := ct.store_substitution(&c.store, tid); sub != nil {
			return _type_mentions_any_tp_walk(c, sub.base_type, tps, depth + 1, visited) ||
				_type_mentions_any_tp_walk(c, sub.constraint, tps, depth + 1, visited)
		}
	}
	return false
}

@(private = "file", require_results)
_mapper_targets_mention_any_tp :: proc(
	c: ^Checker,
	mapper_id: ct.Mapper_Id,
	tps: []ct.Type_Id,
	depth: int,
	visited: ^_Type_Visit_Set,
) -> bool {
	if mapper_id == ct.MAPPER_ID_NONE {
		return false
	}
	if depth >= 16 {
		return true
	}
	m := ct.store_mapper(&c.store, mapper_id)
	if m == nil {
		return false
	}
	switch m.kind {
	case .Identity:
		return false
	case .Simple:
		return _type_mentions_any_tp_walk(c, ct.Type_Id(m.b), tps, depth + 1, visited)
	case .Array:
		for tgt in ct.store_type_list(&c.store, ct.Type_List_Id(m.b)) {
			if _type_mentions_any_tp_walk(c, tgt, tps, depth + 1, visited) {
				return true
			}
		}
		return false
	case .Composite, .Merged:
		return _mapper_targets_mention_any_tp(c, ct.Mapper_Id(m.a), tps, depth + 1, visited) ||
			_mapper_targets_mention_any_tp(c, ct.Mapper_Id(m.b), tps, depth + 1, visited)
	}
	return true
}

@(require_results)
instantiate_signature :: proc(
	c: ^Checker,
	sig_id: ct.Sig_Id,
	mapper_id: ct.Mapper_Id,
	erase_type_params: bool = false,
) -> ct.Sig_Id {
	if sig_id == ct.SIG_ID_NONE || mapper_id == ct.MAPPER_ID_NONE {
		return sig_id
	}

	// Fast O(1) lookup by `(sig_id, interned mapper_id, erase_type_params)` — zero AST walk!
	direct_key := _sig_inst_pack_key(u32(mapper_id), false, erase_type_params)
	if cached, hit := _sig_inst_cache_get(&c.sig_inst_cache, sig_id, direct_key); hit {
		return cached
	}

	sig := ct.store_signature(&c.store, sig_id)
	if sig == nil {
		return sig_id
	}
	s := sig^

	hits_before := c.instantiation_limit_hits
	origin_sig := sig_id
	origin_tparams := s.type_params
	if s.target != ct.SIG_ID_NONE {
		cur_t := s.target
		for step := 0; cur_t != ct.SIG_ID_NONE && step < 16; step += 1 {
			if osig := ct.store_signature(&c.store, cur_t); osig != nil {
				origin_sig = cur_t
				origin_tparams = osig.type_params
				cur_t = osig.target
			} else {
				break
			}
		}
	}

	// Boundary re-flattening for chained signature instantiations (`s.mapper != NONE` or `s.target != NONE`):
	// flattens `(s.mapper, mapper_id)` to depth-1 `flat_mapper` and checks canonical `(origin_sig, arg_list)`
	// AND `(origin_sig, flat_mapper)` hits without penalizing unchained first-time instantiations!
	canon_key := u32(0)
	flat_direct_key := u32(0)
	use_canonical := false
	stored_mapper := mapper_id
	if (s.mapper != ct.MAPPER_ID_NONE || s.target != ct.SIG_ID_NONE) && _has_real_decl(s.decl) {
		fl_args, fl_mapper, _, fl_changed, fl_canon, fl_ok := _flatten_boundary_mapper(
			c,
			s.decl,
			s.mapper,
			mapper_id,
			origin_tparams,
			need_unchanged_args = erase_type_params && len(s.type_params) > 0,
		)
		if fl_ok {
			if !fl_changed && fl_canon && (!erase_type_params || len(s.type_params) == 0) {
				if _can_cache_canonical(c, hits_before) {
					_sig_inst_cache_put(&c.sig_inst_cache, sig_id, direct_key, sig_id)
				}
				return sig_id
			}
			stored_mapper = fl_mapper
			if fl_mapper != ct.MAPPER_ID_NONE {
				flat_direct_key = _sig_inst_pack_key(u32(fl_mapper), false, erase_type_params)
				if cached, hit := _sig_inst_cache_get(&c.sig_inst_cache, origin_sig, flat_direct_key); hit {
					if _can_cache_canonical(c, hits_before) {
						_sig_inst_cache_put(&c.sig_inst_cache, sig_id, direct_key, cached)
					}
					return cached
				}
			}
			if fl_canon {
				use_canonical = true
				canon_key = _sig_inst_pack_key(u32(fl_args), true, erase_type_params)
				if cached, hit := _sig_inst_cache_get(&c.sig_inst_cache, origin_sig, canon_key); hit {
					if _can_cache_canonical(c, hits_before) {
						_sig_inst_cache_put(&c.sig_inst_cache, sig_id, direct_key, cached)
					}
					return cached
				}
			}
		}
	}

	// When keeping generic type parameters (`!erase_type_params`), check if any type parameter's
	// constraint or default references an outer mapped parameter (e.g. `<TProp extends this>` when
	// instantiating `Base.this_type -> Test.this_type`!). Only clone `s.type_params` when needed.
	sig_mapper := mapper_id
	new_tparams := s.type_params
	orig_tp_stack: [8]ct.Type_Id = ---
	orig_tps_for_sig: []ct.Type_Id
	orig_tp_heap := false
	defer if orig_tp_heap {
		delete(orig_tps_for_sig, c.heap_alloc)
	}
	new_tp_stack: [8]ct.Type_Id = ---
	cloned_tparams_heap := false
	cloned_tparams: []ct.Type_Id
	defer if cloned_tparams_heap {
		delete(cloned_tparams, c.heap_alloc)
	}
	changed := false

	if erase_type_params && len(s.type_params) > 0 {
		new_tparams = nil
		changed = true
	} else if !erase_type_params && len(s.type_params) > 0 {
		// Fast-skip copying `s.type_params` when no type parameter has a constraint, default, or target!
		has_tp_con_or_target := false
		for tp in s.type_params {
			if tpd := ct.store_type_param(&c.store, tp); tpd != nil &&
				(tpd.constraint != ct.TYPE_NONE || tpd.default_type != ct.TYPE_NONE || tpd.target != ct.TYPE_NONE) {
				has_tp_con_or_target = true
				break
			}
		}
		if has_tp_con_or_target {
			orig_tps_for_sig, orig_tp_heap = _stack_or_heap_copy(s.type_params, orig_tp_stack[:], c.heap_alloc)
			orig_tps := orig_tps_for_sig
			tp_needs_clone := false
			for tp in orig_tps {
				con := get_type_param_constraint(c, tp)
				if con != ct.TYPE_NONE && instantiate_type(c, con, mapper_id) != con {
					tp_needs_clone = true
					break
				}
				if tpd := ct.store_type_param(&c.store, tp); tpd != nil && tpd.default_type != ct.TYPE_NONE &&
					instantiate_type(c, tpd.default_type, mapper_id) != tpd.default_type {
					tp_needs_clone = true
					break
				}
			}
			if tp_needs_clone {
				cloned_tparams, cloned_tparams_heap = _stack_or_heap_alloc(ct.Type_Id, new_tp_stack[:], len(orig_tps), c.heap_alloc)
				if len(cloned_tparams) == len(orig_tps) {
					for tp, i in orig_tps {
						tpd := ct.store_type_param(&c.store, tp)
						tname := tpd.name if tpd != nil else str.ATOM_NONE
						tsym := tpd.symbol if tpd != nil else binder.SYMBOL_ID_NONE
						tconst := tpd.is_const if tpd != nil else false
						tthis := tpd.is_this_type if tpd != nil else false
						nt, _ := ct.make_type_param(&c.store, tsym, tname, ct.TYPE_NONE, ct.TYPE_NONE, tthis, tconst)
						cloned_tparams[i] = nt
					}
					shadow_m := ct.MAPPER_ID_NONE
					if sm, sm_err := ct.make_shadow_array_mapper(&c.store, orig_tps, cloned_tparams); sm_err == nil && sm != ct.MAPPER_ID_NONE {
						shadow_m = sm
						sig_mapper, _ = ct.merge_mappers(&c.store, shadow_m, mapper_id)
					}
					for tp, i in orig_tps {
						con := get_type_param_constraint(c, tp)
						inst_con := instantiate_type(c, con, sig_mapper) if con != ct.TYPE_NONE else ct.TYPE_NONE
						inst_def := ct.TYPE_NONE
						if tpd := ct.store_type_param(&c.store, tp); tpd != nil && tpd.default_type != ct.TYPE_NONE {
							inst_def = instantiate_type(c, tpd.default_type, sig_mapper)
						}
						if ntpd := ct.store_type_param(&c.store, cloned_tparams[i]); ntpd != nil {
							ntpd.constraint = inst_con
							ntpd.default_type = inst_def
						}
					}
					new_tparams = cloned_tparams
					changed = true
				}
			}
		}
	}

	params_stack: [8]ct.Param_Info = ---
	params_copy, params_heap := _stack_or_heap_copy(s.params, params_stack[:], c.heap_alloc)
	defer if params_heap {
		delete(params_copy, c.heap_alloc)
	}
	has_cloned_tps := len(cloned_tparams) > 0 && sig_mapper != mapper_id
	for &p in params_copy {
		if _should_abort_instantiation(c, hits_before) {
			return sig_id
		}
		pm := sig_mapper if (!has_cloned_tps || _type_mentions_any_tp(c, p.type_id, orig_tps_for_sig)) else mapper_id
		nt := instantiate_type(c, p.type_id, pm)
		if nt != p.type_id {
			p.type_id = nt
			changed = true
		}
	}

	this_m := sig_mapper if (!has_cloned_tps || _type_mentions_any_tp(c, s.this_param, orig_tps_for_sig)) else mapper_id
	new_this := instantiate_type(c, s.this_param, this_m) if s.this_param != ct.TYPE_NONE else ct.TYPE_NONE
	if new_this != s.this_param {
		changed = true
	}
	ret_m := sig_mapper if (!has_cloned_tps || _type_mentions_any_tp(c, s.return_type, orig_tps_for_sig)) else mapper_id
	new_ret := instantiate_type(c, s.return_type, ret_m)
	if new_ret != s.return_type {
		changed = true
	}
	new_pred := s.predicate
	if new_pred.type_id != ct.TYPE_NONE {
		pred_m := sig_mapper if (!has_cloned_tps || _type_mentions_any_tp(c, new_pred.type_id, orig_tps_for_sig)) else mapper_id
		nt := instantiate_type(c, new_pred.type_id, pred_m)
		if nt != new_pred.type_id {
			new_pred.type_id = nt
			changed = true
		}
	}

	res_id := sig_id
	if changed {
		// If we cloned `type_params` into fresh Type_Ids (`len(cloned_tparams) > 0`),
		// this signature owns new type parameters that do NOT match `origin_sig.type_params`,
		// so clear `target`/`mapper` to prevent `_flatten_boundary_mapper` from dropping them!
		res_target := ct.SIG_ID_NONE if len(cloned_tparams) > 0 else origin_sig
		res_mapper := ct.MAPPER_ID_NONE if len(cloned_tparams) > 0 else stored_mapper
		new_id, _ := ct.store_add_signature(&c.store, ct.Signature{
			type_params         = new_tparams,
			params              = params_copy,
			decl                = s.decl,
			predicate           = new_pred,
			this_param          = new_this,
			return_type         = new_ret,
			min_arg_count       = s.min_arg_count,
			target              = res_target,
			mapper              = res_mapper,
			has_rest            = s.has_rest,
			is_abstract         = s.is_abstract,
			is_method           = s.is_method,
			literal_param_state = s.literal_param_state,
		})
		res_id = new_id
	}

	if _can_cache_canonical(c, hits_before) {
		_sig_inst_cache_put(&c.sig_inst_cache, sig_id, direct_key, res_id)
		if flat_direct_key != 0 {
			_sig_inst_cache_put(&c.sig_inst_cache, origin_sig, flat_direct_key, res_id)
		}
		if use_canonical {
			_sig_inst_cache_put(&c.sig_inst_cache, origin_sig, canon_key, res_id)
		}
	}
	return res_id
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
			// a `unique symbol` imported via `import type tag` is valid in type position and must NOT
			// emit `T3119 type_only_import_as_value`!
			kt := ct.TYPE_NONE
			handled_type_only_sym := false
			if ident, is_ident := expr.(^ast.Ident_Ref); is_ident && ident != nil {
				if f := binder.get_file(c.pb, file_id); f != nil && int(ident.id) < len(f.parents) {
					par_id := f.parents[ident.id]
					is_type_sig_key := false
					if par_id != syntax.NODE_ID_NONE && int(par_id) < len(f.nodes) {
						#partial switch _ in f.nodes[par_id] {
						case ^ast.Ts_Property_Signature, ^ast.Ts_Method_Signature:
							is_type_sig_key = true
						}
					}
					if is_type_sig_key {
						if pb_atom, in_pb := lookup_pb_atom(c, ident.name); in_pb {
							if sym_id := binder.resolve_name(c.pb, file_id, ident.id, pb_atom, binder.SYMBOL_VALUE_MASK | {.Alias}); sym_id != binder.SYMBOL_ID_NONE {
								if sym := binder.get_symbol(c.pb, sym_id); sym != nil && (.Alias in sym.flags) && binder.symbol_is_type_only_alias(sym) {
									handled_type_only_sym = true
									if target_sym, alias_ok := _resolve_alias(c, sym_id); alias_ok {
										kt = get_type_of_symbol(c, target_sym)
									} else {
										kt = ct.TYPE_ANY
									}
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

@(private = "file", require_results)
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

@(private = "file", require_results)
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

@(private = "file", require_results)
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

@(private = "file", require_results)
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

// =============================================================================
// Deferred Recursive Type Alias Resolution
// =============================================================================

@(private = "package", require_results)
_tp_decl_refs_resolving_alias :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	tp_decl: ^ast.Ts_Type_Parameter_Declaration,
) -> bool {
	if tp_decl == nil {
		return false
	}
	for &tp in tp_decl.params {
		if tp.constraint != nil && _type_node_refs_resolving_alias(c, file_id, tp.constraint) {
			return true
		}
		if tp.default_type != nil && _type_node_refs_resolving_alias(c, file_id, tp.default_type) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_type_args_ref_resolving_alias :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	ta: ^ast.Ts_Type_Parameter_Instantiation,
	depth: int = 0,
	visited: ^[dynamic; 16]binder.Symbol_Id = nil,
) -> bool {
	if ta == nil {
		return false
	}
	for p in ta.params {
		if _type_node_refs_resolving_alias(c, file_id, p, depth + 1, visited) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_tuple_elem_refs_resolving_alias :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	el: ast.Ts_Tuple_Elem,
	depth: int,
	visited: ^[dynamic; 16]binder.Symbol_Id = nil,
) -> bool {
	if v, is_opt := el.(^ast.Ts_Optional_Type); is_opt {
		return v != nil && _type_node_refs_resolving_alias(c, file_id, v.type_annotation, depth + 1, visited)
	}
	if v, is_rest := el.(^ast.Ts_Rest_Type); is_rest {
		return v != nil && _type_node_refs_resolving_alias(c, file_id, v.type_annotation, depth + 1, visited)
	}
	if v, is_named := el.(^ast.Ts_Named_Tuple_Member); is_named {
		return v != nil && _tuple_elem_refs_resolving_alias(c, file_id, v.element_type, depth + 1, visited)
	}
	if ty, ok := ast.ts_tuple_elem_as_type(el); ok {
		return _type_node_refs_resolving_alias(c, file_id, ty, depth + 1, visited)
	}
	return false
}

@(private = "file", require_results)
_type_node_refs_resolving_alias :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	tn: ast.Ts_Type,
	depth: int = 0,
	visited: ^[dynamic; 16]binder.Symbol_Id = nil,
) -> bool {
	if tn == nil || depth >= 32 {
		return false
	}
	local_visited: [dynamic; 16]binder.Symbol_Id
	vis := visited
	if vis == nil {
		vis = &local_visited
	}
	#partial switch n in tn {
	case ^ast.Ts_Type_Reference:
		if n == nil {
			return false
		}
		if sym_id, found := _resolve_type_name(c, file_id, n.id, ast.ts_type_ref_name(n)); found && sym_id != binder.SYMBOL_ID_NONE {
			if resolved, r_ok := _resolve_alias(c, sym_id); r_ok {
				sym_id = resolved
			}
			sym_id = binder.get_canonical_symbol(c.pb, sym_id)
			if int(sym_id) < len(c.resolving_declared) && c.resolving_declared[sym_id] {
				return true
			}
			// Follow both non-generic AND generic type aliases (up to depth 8, cycle-guarded by `vis`)
			// to catch mutually recursive mapped/generic cycles (e.g. `A<T> <-> B<T>`,
			// `StructuredCloneableCollection <-> StructuredCloneable`, `JsonifiableObject <-> Jsonifiable`).
			if depth < 8 {
				sym := binder.get_symbol(c.pb, sym_id)
				if sym != nil && (.Type_Alias in sym.flags) {
					seen := false
					for prev in vis {
						if prev == sym_id {
							seen = true
							break
						}
					}
					if !seen && len(vis) < cap(vis) {
						append(vis, sym_id)
						if alias_decl, alias_file := _find_type_alias_decl(c, sym); alias_decl != nil &&
							alias_decl.type_annotation != nil {
							if _type_node_refs_resolving_alias(c, alias_file, alias_decl.type_annotation, depth + 1, vis) {
								return true
							}
						}
					}
				}
			}
		}
		return _type_args_ref_resolving_alias(c, file_id, n.type_arguments, depth + 1, vis)

	case ^ast.Ts_Type_Literal:
		if n == nil {
			return false
		}
		for m in n.members {
			switch s in m {
			case ^ast.Ts_Property_Signature:
				if s != nil && _type_node_refs_resolving_alias(c, file_id, s.type_annotation, depth + 1, vis) {
					return true
				}
			case ^ast.Ts_Method_Signature:
				if s != nil {
					if _formal_params_ref_resolving_alias(c, file_id, s.params, depth + 1, vis) ||
						_type_node_refs_resolving_alias(c, file_id, s.return_type, depth + 1, vis) {
						return true
					}
				}
			case ^ast.Ts_Call_Signature_Declaration:
				if s != nil {
					if _formal_params_ref_resolving_alias(c, file_id, s.params, depth + 1, vis) ||
						_type_node_refs_resolving_alias(c, file_id, s.return_type, depth + 1, vis) {
						return true
					}
				}
			case ^ast.Ts_Construct_Signature_Declaration:
				if s != nil {
					if _formal_params_ref_resolving_alias(c, file_id, s.params, depth + 1, vis) ||
						_type_node_refs_resolving_alias(c, file_id, s.return_type, depth + 1, vis) {
						return true
					}
				}
			case ^ast.Ts_Index_Signature:
				if s != nil && _type_node_refs_resolving_alias(c, file_id, s.type_annotation, depth + 1, vis) {
					return true
				}
			}
		}
		return false

	case ^ast.Ts_Function_Type:
		if n == nil {
			return false
		}
		return _formal_params_ref_resolving_alias(c, file_id, n.params, depth + 1, vis) ||
			_type_node_refs_resolving_alias(c, file_id, n.return_type, depth + 1, vis)

	case ^ast.Ts_Constructor_Type:
		if n == nil {
			return false
		}
		return _formal_params_ref_resolving_alias(c, file_id, n.params, depth + 1, vis) ||
			_type_node_refs_resolving_alias(c, file_id, n.return_type, depth + 1, vis)

	case ^ast.Ts_Parenthesized_Type:
		return n != nil && _type_node_refs_resolving_alias(c, file_id, n.type_annotation, depth + 1, vis)

	case ^ast.Ts_Array_Type:
		return n != nil && _type_node_refs_resolving_alias(c, file_id, n.element_type, depth + 1, vis)

	case ^ast.Ts_Type_Operator:
		return n != nil && _type_node_refs_resolving_alias(c, file_id, n.type_annotation, depth + 1, vis)

	case ^ast.Ts_Union_Type:
		if n == nil {
			return false
		}
		for t in n.types {
			if _type_node_refs_resolving_alias(c, file_id, t, depth + 1, vis) {
				return true
			}
		}
		return false

	case ^ast.Ts_Intersection_Type:
		if n == nil {
			return false
		}
		for t in n.types {
			if _type_node_refs_resolving_alias(c, file_id, t, depth + 1, vis) {
				return true
			}
		}
		return false

	case ^ast.Ts_Tuple_Type:
		if n == nil {
			return false
		}
		for el in n.element_types {
			if _tuple_elem_refs_resolving_alias(c, file_id, el, depth + 1, vis) {
				return true
			}
		}
		return false

	case ^ast.Ts_Indexed_Access_Type:
		if n == nil {
			return false
		}
		return _type_node_refs_resolving_alias(c, file_id, n.object_type, depth + 1, vis) ||
			_type_node_refs_resolving_alias(c, file_id, n.index_type, depth + 1, vis)

	case ^ast.Ts_Conditional_Type:
		if n == nil {
			return false
		}
		return _type_node_refs_resolving_alias(c, file_id, n.check_type, depth + 1, vis) ||
			_type_node_refs_resolving_alias(c, file_id, n.extends_type, depth + 1, vis) ||
			_type_node_refs_resolving_alias(c, file_id, n.true_type, depth + 1, vis) ||
			_type_node_refs_resolving_alias(c, file_id, n.false_type, depth + 1, vis)

	case ^ast.Ts_Mapped_Type:
		if n == nil {
			return false
		}
		if n.type_parameter != nil && _type_node_refs_resolving_alias(c, file_id, n.type_parameter.constraint, depth + 1, vis) {
			return true
		}
		return _type_node_refs_resolving_alias(c, file_id, n.name_type, depth + 1, vis) ||
			_type_node_refs_resolving_alias(c, file_id, n.type_annotation, depth + 1, vis)

	case ^ast.Jsdoc_Nullable_Type:
		return n != nil && _type_node_refs_resolving_alias(c, file_id, n.type_annotation, depth + 1, vis)

	case ^ast.Jsdoc_Non_Nullable_Type:
		return n != nil && _type_node_refs_resolving_alias(c, file_id, n.type_annotation, depth + 1, vis)
	}
	return false
}

@(private = "file")
_populate_deferred_tuple_from_ast :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	tup_id: ct.Type_Id,
	n: ^ast.Ts_Tuple_Type,
) {
	if n == nil || len(n.element_types) == 0 {
		return
	}
	count := len(n.element_types)
	elem_types, e1 := make([]ct.Type_Id, count, c.heap_alloc)
	elem_flags, e2 := make([]ct.Tuple_Elem_Flags, count, c.heap_alloc)
	elem_names, e3 := make([]str.Atom, count, c.heap_alloc)
	if e1 != nil || e2 != nil || e3 != nil {
		delete(elem_types, c.heap_alloc)
		delete(elem_flags, c.heap_alloc)
		delete(elem_names, c.heap_alloc)
		return
	}
	defer {
		delete(elem_types, c.heap_alloc)
		delete(elem_flags, c.heap_alloc)
		delete(elem_names, c.heap_alloc)
	}

	has_names := false
	seen_unbounded_rest := false
	hits_before := c.instantiation_limit_hits
	for raw_el, i in n.element_types {
		if _should_abort_instantiation(c, hits_before) {
			return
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
	_ = ct.populate_deferred_tuple_shell(&c.store, tup_id, elem_types, elem_flags, names_arg)
}

@(private = "package", require_results)
_is_pending_deferred_type :: proc "contextless" (c: ^Checker, type_id: ct.Type_Id) -> bool {
	for p in c.pending_deferred_types {
		if p.type_id == type_id {
			return true
		}
	}
	for d in 0 ..< c.draining_deferred_depth {
		for p in c.draining_deferred_batches[d] {
			if p.type_id == type_id {
				return true
			}
		}
	}
	return false
}

@(private = "file", require_results)
_find_pending_deferred_entry :: proc "contextless" (c: ^Checker, type_id: ct.Type_Id) -> (Pending_Deferred_Type, bool) {
	for p in c.pending_deferred_types {
		if p.type_id == type_id {
			return p, true
		}
	}
	for d := c.draining_deferred_depth - 1; d >= 0; d -= 1 {
		for p in c.draining_deferred_batches[d] {
			if p.type_id == type_id {
				return p, true
			}
		}
	}
	return {}, false
}

@(private = "file", require_results)
_find_pending_instantiated_entry :: proc "contextless" (
	c: ^Checker,
	kind: Deferred_Alias_Node_Kind,
	src_type: ct.Type_Id,
	mapper: ct.Mapper_Id,
) -> (ct.Type_Id, bool) {
	for p in c.pending_deferred_types {
		if p.kind == kind && p.src_type == src_type && p.mapper == mapper {
			return p.type_id, true
		}
	}
	for d := c.draining_deferred_depth - 1; d >= 0; d -= 1 {
		for p in c.draining_deferred_batches[d] {
			if p.kind == kind && p.src_type == src_type && p.mapper == mapper {
				return p.type_id, true
			}
		}
	}
	return ct.TYPE_NONE, false
}

@(private = "file")
_collect_mapper_source_params :: proc(
	s: ^ct.Type_Store,
	mapper_id: ct.Mapper_Id,
	out: ^[dynamic]ct.Type_Id,
	depth: int = 0,
) {
	if s == nil || mapper_id == ct.MAPPER_ID_NONE || depth >= 32 {
		return
	}
	m := ct.store_mapper(s, mapper_id)
	if m == nil {
		return
	}
	switch m.kind {
	case .Identity:
		return
	case .Simple:
		tp := ct.Type_Id(m.a)
		if tp == ct.TYPE_NONE {
			return
		}
		for ex in out^ {
			if ex == tp {
				return
			}
		}
		_, _ = append(out, tp)
	case .Array:
		srcs := ct.store_type_list(s, ct.Type_List_Id(m.a))
		for tp in srcs {
			if tp == ct.TYPE_NONE {
				continue
			}
			exists := false
			for ex in out^ {
				if ex == tp {
					exists = true
					break
				}
			}
			if !exists {
				_, _ = append(out, tp)
			}
		}
	case .Merged, .Composite:
		_collect_mapper_source_params(s, ct.Mapper_Id(m.a), out, depth + 1)
		_collect_mapper_source_params(s, ct.Mapper_Id(m.b), out, depth + 1)
	}
}

// Compose `m1` followed by `m2` into a canonical sorted flat mapper, dropping identity entries
// (`T -> T`) so cyclic deferred-tuple / deferred-ref instantiations hit fixed points in O(1).
@(private = "file", require_results)
_compose_flat_mapper :: proc(c: ^Checker, m1, m2: ct.Mapper_Id) -> ct.Mapper_Id {
	if m1 == ct.MAPPER_ID_NONE && m2 == ct.MAPPER_ID_NONE {
		return ct.MAPPER_ID_NONE
	}
	srcs, s_err := make([dynamic]ct.Type_Id, 0, 8, c.heap_alloc)
	if s_err != nil {
		combined, _ := ct.combine_mappers(&c.store, m1, m2)
		return combined
	}
	defer delete(srcs)

	_collect_mapper_source_params(&c.store, m1, &srcs)
	_collect_mapper_source_params(&c.store, m2, &srcs)
	if len(srcs) == 0 {
		return ct.MAPPER_ID_NONE
	}

	// Insertion sort by Type_Id for canonical mapper interning.
	for i in 1 ..< len(srcs) {
		key := srcs[i]
		j := i - 1
		for j >= 0 && srcs[j] > key {
			srcs[j + 1] = srcs[j]
			j -= 1
		}
		srcs[j + 1] = key
	}

	dsts, d_err := make([]ct.Type_Id, len(srcs), c.heap_alloc)
	if d_err != nil {
		combined, _ := ct.combine_mappers(&c.store, m1, m2)
		return combined
	}
	defer delete(dsts, c.heap_alloc)

	kept := 0
	for src in srcs {
		mid := _apply_mapper_to_type_param(c, src, m1) if m1 != ct.MAPPER_ID_NONE else src
		dst := instantiate_type(c, mid, m2) if m2 != ct.MAPPER_ID_NONE else mid
		if dst != src {
			srcs[kept] = src
			dsts[kept] = dst
			kept += 1
		}
	}
	if kept == 0 {
		return ct.MAPPER_ID_NONE
	}
	if kept == 1 {
		res, _ := ct.make_simple_mapper(&c.store, srcs[0], dsts[0])
		return res
	}
	res, _ := ct.make_array_mapper(&c.store, srcs[:kept], dsts[:kept])
	return res
}

@(private = "package")
_drain_pending_deferred_types :: proc(c: ^Checker) {
	if c.draining_deferred_depth > 0 {
		return
	}
	MAX_DRAIN_ROUNDS :: 1024
	for round := 0; len(c.pending_deferred_types) > 0 && round < MAX_DRAIN_ROUNDS; round += 1 {
		batch, err := make([]Pending_Deferred_Type, len(c.pending_deferred_types), c.heap_alloc)
		if err != nil {
			clear(&c.pending_deferred_types)
			return
		}
		copy(batch, c.pending_deferred_types[:])
		clear(&c.pending_deferred_types)

		pushed_batch := false
		if c.draining_deferred_depth < len(c.draining_deferred_batches) {
			c.draining_deferred_batches[c.draining_deferred_depth] = batch
			c.draining_deferred_depth += 1
			pushed_batch = true
		}

		has_inst_entries := false
		for entry in batch {
			if entry.kind == .Instantiated_Tuple || entry.kind == .Instantiated_Ref {
				has_inst_entries = true
				continue
			}
			save_this := c.cur_this_type
			if entry.this_type != ct.TYPE_NONE {
				c.cur_this_type = entry.this_type
			}
			save_diags := c.diags
			if _should_suppress_diags_for_file(c, entry.file_id) {
				c.diags = nil
			}

			switch entry.kind {
			case .Type_Literal, .Function_Type, .Constructor_Type:
				if ct.store_kind(&c.store, entry.type_id) == .Mapped {
					_populate_deferred_mapped_template(c, entry.file_id, entry.type_id, entry.node)
				} else {
					ensure_object_members_resolved(c, entry.type_id)
				}

			case .Array_Type:
				if f := binder.get_file(c.pb, entry.file_id); f != nil && int(entry.node) < len(f.nodes) {
					if arr_node, ok := f.nodes[entry.node].(^ast.Ts_Array_Type); ok && arr_node != nil {
						elem := get_type_from_type_node(c, entry.file_id, arr_node.element_type)
						single_arg := [1]ct.Type_Id{elem}
						_ = ct.object_set_type_args(&c.store, entry.type_id, single_arg[:])
					}
				}

			case .Tuple_Type:
				if f := binder.get_file(c.pb, entry.file_id); f != nil && int(entry.node) < len(f.nodes) {
					if tup_node, ok := f.nodes[entry.node].(^ast.Ts_Tuple_Type); ok && tup_node != nil {
						_populate_deferred_tuple_from_ast(c, entry.file_id, entry.type_id, tup_node)
					}
				}

			case .Object_Type_Param_Bounds:
				if f := binder.get_file(c.pb, entry.file_id); f != nil && int(entry.node) < len(f.nodes) {
					if tp_decl, ok := f.nodes[entry.node].(^ast.Ts_Type_Parameter_Declaration); ok && tp_decl != nil {
						c.members_resolving_depth += 1
						tparams := _resolve_type_param_list(c, entry.file_id, tp_decl)
						delete(tparams, c.heap_alloc)
						c.members_resolving_depth -= 1
					}
				}

			case .Type_Ref_Args:
				if f := binder.get_file(c.pb, entry.file_id); f != nil && int(entry.node) < len(f.nodes) {
					if ref, ok := f.nodes[entry.node].(^ast.Ts_Type_Reference); ok && ref != nil {
						obj := ct.store_object(&c.store, entry.type_id)
						if obj != nil && obj.target != ct.TYPE_NONE {
							target := obj.target
							base_obj := ct.store_object(&c.store, target)
							base_tparams := ct.object_type_params(&c.store, base_obj)
							if base_obj != nil && len(base_tparams) > 0 {
								tp_stack: [8]ct.Type_Id = ---
								tparams, tp_heap := _stack_or_heap_copy(base_tparams, tp_stack[:], c.heap_alloc)
								args_stack: [8]ct.Type_Id = ---
								args, args_heap, ta_ok := _resolve_and_check_type_args_buf(c, entry.file_id, ref.span, tparams, ref.type_arguments, args_stack[:])
								if ta_ok {
									_ = ct.object_set_type_args(&c.store, entry.type_id, args)
								}
								if args_heap {
									delete(args, c.heap_alloc)
								}
								if tp_heap {
									delete(tparams, c.heap_alloc)
								}
							}
						}
					}
				}

			case .Generic_Alias_Obj:
				if f := binder.get_file(c.pb, entry.file_id); f != nil && int(entry.node) < len(f.nodes) {
					if ref, ok := f.nodes[entry.node].(^ast.Ts_Type_Reference); ok && ref != nil {
						resolved := _type_from_type_reference(c, entry.file_id, ref)
						if ct.store_kind(&c.store, resolved) == .Mapped {
							resolved = resolve_mapped_type(c, resolved)
						}
						if ct.store_kind(&c.store, resolved) == .Object {
							ensure_object_members_resolved(c, resolved)
							if src_obj := ct.store_object(&c.store, resolved); src_obj != nil {
								props_stack: [16]ct.Prop_Info = ---
								props_snap, props_heap := _stack_or_heap_copy(ct.object_props(&c.store, src_obj), props_stack[:], c.heap_alloc)
								calls_stack: [8]ct.Sig_Id = ---
								calls_snap, calls_heap := _stack_or_heap_copy(ct.object_call_sigs(&c.store, src_obj), calls_stack[:], c.heap_alloc)
								ctors_stack: [8]ct.Sig_Id = ---
								ctors_snap, ctors_heap := _stack_or_heap_copy(ct.object_construct_sigs(&c.store, src_obj), ctors_stack[:], c.heap_alloc)
								idx_stack: [4]ct.Index_Info = ---
								idx_snap, idx_heap := _stack_or_heap_copy(ct.object_index_infos(&c.store, src_obj), idx_stack[:], c.heap_alloc)

								_ = ct.object_freeze_members(&c.store, entry.type_id, props_snap, calls_snap, ctors_snap, idx_snap, nil)

								if props_heap {
									delete(props_snap, c.heap_alloc)
								}
								if calls_heap {
									delete(calls_snap, c.heap_alloc)
								}
								if ctors_heap {
									delete(ctors_snap, c.heap_alloc)
								}
								if idx_heap {
									delete(idx_snap, c.heap_alloc)
								}
							}
						}
						if dh := ct.store_header(&c.store, entry.type_id); dh != nil {
							dh.object_flags += {.Members_Resolved}
						}
					}
				}

			case .Instantiated_Tuple, .Instantiated_Ref:
			}

			if eh := ct.store_header(&c.store, entry.type_id); eh != nil {
				eh.object_flags -= {.Contains_Type_Variables_Computed, .Contains_Type_Variables}
			}

			c.diags = save_diags
			c.cur_this_type = save_this
		}

		// Pass 2: populate deferred tuple/ref instantiations once their source shells are populated.
		if has_inst_entries {
			for entry in batch {
				if entry.kind == .Instantiated_Tuple {
					if dst_tup := ct.store_tuple(&c.store, entry.type_id); dst_tup != nil && len(dst_tup.elem_types) > 0 {
						continue
					}
					src_tup := ct.store_tuple(&c.store, entry.src_type)
					if src_tup == nil || len(src_tup.elem_types) == 0 {
						_, _ = append(&c.pending_deferred_types, entry)
						continue
					}
					elems_stack: [8]ct.Type_Id = ---
					elems, elems_heap := _stack_or_heap_copy(src_tup.elem_types, elems_stack[:], c.heap_alloc)
					flags_stack: [8]ct.Tuple_Elem_Flags = ---
					flags, flags_heap := _stack_or_heap_copy(src_tup.elem_flags, flags_stack[:], c.heap_alloc)
					names_stack: [8]str.Atom = ---
					names, names_heap := _stack_or_heap_copy(src_tup.elem_names, names_stack[:], c.heap_alloc)

					_, _ = append(&c.instantiating_objects, Instantiating_Object_Entry{
						src    = entry.src_type,
						mapper = entry.mapper,
						dst    = entry.type_id,
					})
					c.unpopulated_inst_shells += 1
					hits_before := c.instantiation_limit_hits
					aborted := false
					for et, i in elems {
						if _should_abort_instantiation(c, hits_before) {
							aborted = true
							break
						}
						elems[i] = instantiate_type(c, et, entry.mapper)
					}
					_ = pop(&c.instantiating_objects)
					c.unpopulated_inst_shells -= 1

					if !aborted {
						_ = ct.populate_deferred_tuple_shell(&c.store, entry.type_id, elems, flags, names)
					}
					if eh := ct.store_header(&c.store, entry.type_id); eh != nil {
						eh.object_flags -= {.Contains_Type_Variables_Computed, .Contains_Type_Variables}
					}
					if elems_heap {
						delete(elems, c.heap_alloc)
					}
					if flags_heap {
						delete(flags, c.heap_alloc)
					}
					if names_heap {
						delete(names, c.heap_alloc)
					}
				} else if entry.kind == .Instantiated_Ref {
					if dst_obj := ct.store_object(&c.store, entry.type_id); dst_obj != nil {
						dst_args := ct.object_type_args(&c.store, dst_obj)
						if len(dst_args) > 0 && dst_args[0] != ct.TYPE_NONE {
							continue
						}
					}
					src_obj := ct.store_object(&c.store, entry.src_type)
					src_args := ct.object_type_args(&c.store, src_obj) if src_obj != nil else nil
					if len(src_args) == 0 || src_args[0] == ct.TYPE_NONE {
						_, _ = append(&c.pending_deferred_types, entry)
						continue
					}
					args_stack: [8]ct.Type_Id = ---
					args, args_heap := _stack_or_heap_copy(src_args, args_stack[:], c.heap_alloc)

					_, _ = append(&c.instantiating_objects, Instantiating_Object_Entry{
						src    = entry.src_type,
						mapper = entry.mapper,
						dst    = entry.type_id,
					})
					c.unpopulated_inst_shells += 1
					hits_before := c.instantiation_limit_hits
					aborted := false
					for a, i in args {
						if _should_abort_instantiation(c, hits_before) {
							aborted = true
							break
						}
						args[i] = instantiate_type(c, a, entry.mapper)
					}
					_ = pop(&c.instantiating_objects)
					c.unpopulated_inst_shells -= 1

					if !aborted {
						_ = ct.object_set_type_args(&c.store, entry.type_id, args)
					}
					if eh := ct.store_header(&c.store, entry.type_id); eh != nil {
						eh.object_flags -= {.Contains_Type_Variables_Computed, .Contains_Type_Variables}
					}
					if args_heap {
						delete(args, c.heap_alloc)
					}
				}
			}
		}

		if pushed_batch {
			c.draining_deferred_depth -= 1
			c.draining_deferred_batches[c.draining_deferred_depth] = nil
		}
		delete(batch, c.heap_alloc)
	}
	if len(c.pending_deferred_types) > 0 {
		clear(&c.pending_deferred_types)
	}
}

// =============================================================================
// Binding-Pattern Type Synthesis, TS2842 Rename Check, TS2536 Index Check & Helpers
// =============================================================================

@(private = "file")
_validate_indexed_access_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	idx_span: sp.Span,
	obj_t, idx_t: ct.Type_Id,
) {
	if c == nil || c.diags == nil || obj_t == ct.TYPE_NONE || idx_t == ct.TYPE_NONE {
		return
	}
	if obj_t == ct.TYPE_ERROR || idx_t == ct.TYPE_ERROR ||
		obj_t == ct.TYPE_ANY || idx_t == ct.TYPE_ANY ||
		obj_t == ct.TYPE_NEVER || idx_t == ct.TYPE_NEVER {
		return
	}
	okind := ct.store_kind(&c.store, obj_t)
	if okind == .Mapped {
		md := ct.store_mapped(&c.store, obj_t)
		if md == nil || md.name_type != ct.TYPE_NONE || md.constraint_type == ct.TYPE_NONE {
			return
		}
		// `md.constraint_type` is already in `md.mapper`'s target space — do NOT double-instantiate!
		con := md.constraint_type
		if ct.store_kind(&c.store, con) == .Index {
			if idx_t := ct.store_index_type(&c.store, con); idx_t != nil && !could_contain_type_variables(c, idx_t.target) {
				con = eval_keyof_type(c, idx_t.target)
			}
		}
		if con == ct.TYPE_NONE || con == ct.TYPE_ERROR || con == ct.TYPE_ANY {
			return
		}
		if is_type_assignable_to(c, idx_t, con) {
			return
		}
		// If `con` is a deferred indexed access (e.g. `AB[S]` where `AB = { a: 'a'; b: 'a' }`)
		// whose base constraint is a single unit literal `'a'`, allow `L <: 'a'`!
		if ct.store_kind(&c.store, con) == .Indexed_Access {
			con_base := get_indexed_access_base_constraint(c, con)
			if (ct.store_flags(&c.store, con_base) & ct.TYPE_FLAGS_UNIT) != {} &&
				is_type_assignable_to(c, idx_t, con_base) {
				return
			}
		}
		emit_diag(c, file_id, idx_span, diag.DIAG_T_INVALID_INDEX, "invalid_index_access", type_string(c, obj_t), type_string(c, idx_t))
		return
	}
	if okind == .Type_Parameter || okind == .Substitution {
		// TS2536: In `T[K]` where `T` is a type parameter (or narrowed substitution),
		// `K` must be assignable to `keyof T` unless `T`'s base constraint is `any`/`error`/`never`
		// or `T`'s constraint object is currently mid-member-resolution (`interface T3<T extends T3<T>> { x: T["x"] }`,
		// `class C { fn: () => this["fn"] }`).
		base_con := get_base_constraint_type(c, obj_t)
		if base_con == ct.TYPE_ANY || base_con == ct.TYPE_ERROR || base_con == ct.TYPE_NEVER {
			return
		}
		if base_con != ct.TYPE_NONE && ct.store_kind(&c.store, base_con) == .Object {
			bh := ct.store_header(&c.store, base_con)
			if bh != nil && (.Members_Resolving in bh.object_flags) {
				return
			}
			if bobj := ct.store_object(&c.store, base_con); bobj != nil && bobj.target != ct.TYPE_NONE {
				if th := ct.store_header(&c.store, bobj.target); th != nil && (.Members_Resolving in th.object_flags) {
					return
				}
			}
		}
		key_t := get_index_type_of(c, obj_t)
		if key_t == ct.TYPE_NONE || key_t == ct.TYPE_ERROR || key_t == ct.TYPE_ANY {
			return
		}
		if is_type_assignable_to(c, idx_t, key_t) {
			return
		}
		// Contravariance of `keyof`: `T <: base_con` implies `keyof base_con <: keyof T`.
		if base_con != ct.TYPE_NONE && base_con != ct.TYPE_UNKNOWN && base_con != obj_t {
			base_keys := eval_keyof_type(c, base_con)
			if base_keys != ct.TYPE_NONE && base_keys != ct.TYPE_ERROR && base_keys != ct.TYPE_NEVER &&
				is_type_assignable_to(c, idx_t, base_keys) {
				return
			}
		}
		// Key-remapped homomorphic mapped types (`keyof { [P in keyof T as Filter ? P : never]: V } <: keyof T`).
		if _is_remapped_key_subset(c, idx_t, key_t, 0) {
			return
		}
		// Active conditional-branch narrowing on non-type-param check types (e.g.
		// `` `${SC}.${T}` extends TB ? DB[`${SC}.${T}`] : never `` or
		// `MethodNameAll extends keyof S ? S[MethodNameAll] : S`).
		if c.cond_flow_active_len > 0 && !c.cond_flow_contravariant &&
			_cond_flow_narrows_index_to_keyof(c, idx_t, key_t) {
			return
		}
		emit_diag(c, file_id, idx_span, diag.DIAG_T_INVALID_INDEX, "invalid_index_access", type_string(c, obj_t), type_string(c, idx_t))
		return
	}
	if okind == .Object {
		// Validate generic index `T3[K]` against materialized mapped-type objects (`mappedTypeErrors2.ts`).
		oh := ct.store_header(&c.store, obj_t)
		if oh == nil || (.Members_Resolved not_in oh.object_flags) || could_contain_type_variables(c, obj_t) {
			return
		}
		obj := ct.store_object(&c.store, obj_t)
		is_mapped_obj := false
		if obj != nil && _has_real_decl(obj.decl) {
			if df := binder.get_file(c.pb, obj.decl.file); df != nil && int(obj.decl.node) < len(df.nodes) {
				_, is_mapped_obj = df.nodes[obj.decl.node].(^ast.Ts_Mapped_Type)
			}
		}
		if !is_mapped_obj || (ct.store_flags(&c.store, idx_t) & ct.TYPE_FLAGS_INSTANTIABLE) == {} {
			return
		}
		key_t := eval_keyof_type(c, obj_t)
		if key_t == ct.TYPE_NONE || key_t == ct.TYPE_ERROR || key_t == ct.TYPE_ANY {
			return
		}
		if is_type_assignable_to(c, idx_t, key_t) {
			return
		}
		emit_diag(c, file_id, idx_span, diag.DIAG_T_INVALID_INDEX, "invalid_index_access", type_string(c, obj_t), type_string(c, idx_t))
	}
}

// Check if `name_type` of a key-remapped mapped type (`[P in C as N]`) only produces
// `never` or types assignable to `P` (a key filter like `Cond ? P : never`).
@(private = "file", require_results)
_mapped_name_type_is_subset_of_param :: proc(
	c: ^Checker,
	name_t: ct.Type_Id,
	param_t: ct.Type_Id,
	depth: int,
) -> bool {
	if c == nil || c.oom || c.file_aborted || c.store.budget_exceeded {
		return false
	}
	if depth >= 6 || name_t == ct.TYPE_NONE || name_t == ct.TYPE_NEVER {
		return true
	}
	if name_t == param_t {
		return true
	}
	#partial switch ct.store_kind(&c.store, name_t) {
	case .Substitution:
		if sub := ct.store_substitution(&c.store, name_t); sub != nil {
			return _mapped_name_type_is_subset_of_param(c, sub.base_type, param_t, depth + 1)
		}
	case .Conditional:
		t_br := get_conditional_true_type(c, name_t)
		f_br := get_conditional_false_type(c, name_t)
		return _mapped_name_type_is_subset_of_param(c, t_br, param_t, depth + 1) &&
			_mapped_name_type_is_subset_of_param(c, f_br, param_t, depth + 1)
	case .Union:
		if u := ct.store_union(&c.store, name_t); u != nil && len(u.types) > 0 {
			if len(u.types) > 256 {
				return false
			}
			for m in u.types {
				if c.oom || c.file_aborted || c.store.budget_exceeded {
					return false
				}
				if !_mapped_name_type_is_subset_of_param(c, m, param_t, depth + 1) {
					return false
				}
			}
			return true
		}
	}
	return false
}

// Check if `idx_t` is derived from a key-filtered mapped type over `key_t` (e.g.
// `K in keyof OmitSymbolKeys<T>` or `keyof { [P in keyof T as Cond ? P : never]: V }`).
@(private = "file", require_results)
_is_remapped_key_subset :: proc(
	c: ^Checker,
	idx_t: ct.Type_Id,
	key_t: ct.Type_Id,
	depth: int,
) -> bool {
	if c == nil || c.oom || c.file_aborted || c.store.budget_exceeded || depth >= 4 || idx_t == ct.TYPE_NONE || idx_t == ct.TYPE_ERROR {
		return false
	}
	if is_type_assignable_to(c, idx_t, key_t) {
		return true
	}
	#partial switch ct.store_kind(&c.store, idx_t) {
	case .Type_Parameter:
		if con := get_type_param_constraint(c, idx_t); con != ct.TYPE_NONE && con != idx_t {
			return _is_remapped_key_subset(c, con, key_t, depth + 1)
		}
	case .Substitution:
		if sub := ct.store_substitution(&c.store, idx_t); sub != nil {
			if sub.constraint != ct.TYPE_NONE && sub.constraint != idx_t &&
				_is_remapped_key_subset(c, sub.constraint, key_t, depth + 1) {
				return true
			}
			return _is_remapped_key_subset(c, sub.base_type, key_t, depth + 1)
		}
	case .Index:
		if it := ct.store_index_type(&c.store, idx_t); it != nil && ct.store_kind(&c.store, it.target) == .Mapped {
			if md := ct.store_mapped(&c.store, it.target); md != nil && md.name_type != ct.TYPE_NONE {
				con := md.constraint_type
				name_t := md.name_type
				param_t := md.type_param
				if md.mapper != ct.MAPPER_ID_NONE {
					name_t = instantiate_type(c, name_t, md.mapper)
				}
				if _mapped_name_type_is_subset_of_param(c, name_t, param_t, 0) {
					return _is_remapped_key_subset(c, con, key_t, depth + 1)
				}
			}
		}
	case .Union:
		if u := ct.store_union(&c.store, idx_t); u != nil && len(u.types) > 0 {
			if len(u.types) > 256 {
				return false
			}
			for m in u.types {
				if c.oom || c.file_aborted || c.store.budget_exceeded {
					return false
				}
				if !_is_remapped_key_subset(c, m, key_t, depth + 1) {
					return false
				}
			}
			return true
		}
	}
	return false
}

// Check if an active conditional true-branch condition (`Check extends Extends`) narrows `idx_t`
// to a type assignable to `key_t` (handles non-type-parameter `Check` such as template literals
// or string literals like `` `${SC}.${T}` extends TB `` or `MethodNameAll extends keyof S`).
@(private = "file", require_results)
_cond_flow_narrows_index_to_keyof :: proc(
	c: ^Checker,
	idx_t: ct.Type_Id,
	key_t: ct.Type_Id,
) -> bool {
	limit := min(c.cond_flow_active_len, len(c.cond_flow_substs))
	base_idx := _get_actual_type_variable(c, idx_t)
	for i in 0 ..< limit {
		entry := &c.cond_flow_substs[i]
		if !entry.check_done {
			saved_active := c.cond_flow_active_len
			saved_contra := c.cond_flow_contravariant
			saved_diags := c.diags
			c.cond_flow_active_len = i
			c.cond_flow_contravariant = false
			c.diags = nil
			chk_t := get_type_from_type_node(c, entry.file_id, entry.check_node)
			c.diags = saved_diags
			c.cond_flow_active_len = saved_active
			c.cond_flow_contravariant = saved_contra
			entry = &c.cond_flow_substs[i]
			entry.check_type = _get_actual_type_variable(c, chk_t)
			entry.check_done = true
		}
		if entry.check_type != base_idx && entry.check_type != idx_t &&
			!is_type_identical_to(c, base_idx, entry.check_type) {
			continue
		}
		if !entry.extends_done {
			saved_active := c.cond_flow_active_len
			saved_contra := c.cond_flow_contravariant
			saved_diags := c.diags
			c.cond_flow_active_len = i
			c.cond_flow_contravariant = false
			c.diags = nil
			ext_t := get_type_from_type_node(c, entry.file_id, entry.extends_node)
			c.diags = saved_diags
			c.cond_flow_active_len = saved_active
			c.cond_flow_contravariant = saved_contra
			entry = &c.cond_flow_substs[i]
			entry.extends_type = ext_t
			entry.extends_done = true
		}
		ext_t := entry.extends_type
		if ext_t != ct.TYPE_NONE && ext_t != ct.TYPE_ERROR && ext_t != ct.TYPE_ANY &&
			is_type_assignable_to(c, ext_t, key_t) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_ts_type_contains_prop_idx_name :: proc(
	c: ^Checker,
	idx_t: ct.Type_Id,
	target_atom: str.Atom,
	depth: int = 0,
) -> bool {
	if depth >= 4 || idx_t == ct.TYPE_NONE || target_atom == str.ATOM_NONE {
		return false
	}
	if lit := ct.store_literal(&c.store, idx_t); lit != nil {
		if lit.kind == .String {
			return lit.str_atom == target_atom
		}
		if lit.kind == .Number {
			return intern_str(c, lit.raw_text) == target_atom
		}
		return false
	}
	#partial switch ct.store_kind(&c.store, idx_t) {
	case .Union:
		if u := ct.store_union(&c.store, idx_t); u != nil {
			for m in u.types {
				if _ts_type_contains_prop_idx_name(c, m, target_atom, depth + 1) {
					return true
				}
			}
		}
	case .Type_Parameter:
		if con := get_type_param_constraint(c, idx_t); con != ct.TYPE_NONE && con != idx_t {
			return _ts_type_contains_prop_idx_name(c, con, target_atom, depth + 1)
		}
	}
	return false
}

@(private = "file", require_results)
_extract_owner_member_ann :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	f: ^binder.File_Bind_Result,
	owner_body_id: syntax.Node_Id,
	prop_atom: str.Atom,
) -> ast.Ts_Type {
	if owner_body_id == syntax.NODE_ID_NONE || int(owner_body_id) >= len(f.nodes) {
		return nil
	}
	#partial switch b in f.nodes[owner_body_id] {
	case ^ast.Ts_Type_Literal:
		if b == nil {
			return nil
		}
		for mem_sig in b.members {
			if ps, ok := mem_sig.(^ast.Ts_Property_Signature); ok && ps != nil {
				ka, kok := _property_key_atom(c, file_id, ast.ts_property_signature_key(ps), ps.computed)
				if kok && ka == prop_atom {
					return ps.type_annotation
				}
			}
		}
	case ^ast.Ts_Interface_Body:
		if b == nil {
			return nil
		}
		for mem_sig in b.body {
			if ps, ok := mem_sig.(^ast.Ts_Property_Signature); ok && ps != nil {
				ka, kok := _property_key_atom(c, file_id, ast.ts_property_signature_key(ps), ps.computed)
				if kok && ka == prop_atom {
					return ps.type_annotation
				}
			}
		}
	case ^ast.Class_Body:
		if b == nil {
			return nil
		}
		for el in b.body {
			if pd, ok := el.(^ast.Property_Definition); ok && pd != nil && (.Static not_in pd.flags) {
				ka, kok := _property_key_atom(c, file_id, pd.key, .Computed in pd.flags)
				if kok && ka == prop_atom {
					return pd.type_annotation
				}
			}
		}
	}
	return nil
}

@(private = "file", require_results)
_ast_indexed_access_targets_same_owner :: proc(
	n: ^ast.Ts_Indexed_Access_Type,
	owner_name: string,
	allow_this: bool,
) -> bool {
	if n == nil {
		return false
	}
	cur := n.object_type
	for _ in 0 ..< 8 {
		if p, ok := cur.(^ast.Ts_Parenthesized_Type); ok && p != nil {
			cur = p.type_annotation
			continue
		}
		break
	}
	#partial switch o in cur {
	case ^ast.Ts_This_Type:
		return allow_this
	case ^ast.Ts_Type_Reference:
		if o != nil && owner_name != "" {
			if ident, ok := ast.ts_type_ref_name(o).(^ast.Ident_Ref); ok && ident != nil {
				return ident.name == owner_name
			}
		}
	}
	return false
}

@(private = "file", require_results)
_ast_type_reaches_prop_cycle :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	f: ^binder.File_Bind_Result,
	owner_body_id: syntax.Node_Id,
	owner_name: string,
	allow_this: bool,
	tn: ast.Ts_Type,
	target_prop: str.Atom,
	visited: ^[16]str.Atom,
	v_len: ^int,
	depth: int,
) -> bool {
	if tn == nil || depth >= 16 {
		return false
	}
	#partial switch t in tn {
	case ^ast.Ts_Parenthesized_Type:
		if t != nil {
			return _ast_type_reaches_prop_cycle(c, file_id, f, owner_body_id, owner_name, allow_this, t.type_annotation, target_prop, visited, v_len, depth + 1)
		}
	case ^ast.Ts_Union_Type:
		if t != nil {
			for sub in t.types {
				if _ast_type_reaches_prop_cycle(c, file_id, f, owner_body_id, owner_name, allow_this, sub, target_prop, visited, v_len, depth + 1) {
					return true
				}
			}
		}
	case ^ast.Ts_Intersection_Type:
		if t != nil {
			for sub in t.types {
				if _ast_type_reaches_prop_cycle(c, file_id, f, owner_body_id, owner_name, allow_this, sub, target_prop, visited, v_len, depth + 1) {
					return true
				}
			}
		}
	case ^ast.Ts_Indexed_Access_Type:
		if t == nil || !_ast_indexed_access_targets_same_owner(t, owner_name, allow_this) {
			return false
		}
		// Extract literal property key from `t.index_type` (unwrapping parens).
		idx_node := t.index_type
		for _ in 0 ..< 8 {
			if p, ok := idx_node.(^ast.Ts_Parenthesized_Type); ok && p != nil {
				idx_node = p.type_annotation
				continue
			}
			break
		}
		lit_node, is_lit := idx_node.(^ast.Ts_Literal_Type)
		if !is_lit || lit_node == nil {
			return false
		}
		next_atom := str.ATOM_NONE
		#partial switch lv in lit_node.literal {
		case ^ast.String_Literal:
			if lv != nil {
				next_atom = intern_str(c, string(lv.value))
			}
		case ^ast.Numeric_Literal:
			if lv != nil {
				next_atom = intern_str(c, lv.raw)
			}
		}
		if next_atom == str.ATOM_NONE {
			return false
		}
		if next_atom == target_prop {
			return true
		}
		for i in 0 ..< v_len^ {
			if visited[i] == next_atom {
				return false
			}
		}
		if v_len^ >= len(visited) {
			return false
		}
		visited[v_len^] = next_atom
		v_len^ += 1
		next_ann := _extract_owner_member_ann(c, file_id, f, owner_body_id, next_atom)
		return _ast_type_reaches_prop_cycle(c, file_id, f, owner_body_id, owner_name, allow_this, next_ann, target_prop, visited, v_len, depth + 1)
	}
	return false
}

// Detect direct & indirect circular property indexed access (`type T1 = { x: T1["x"] }`,
// `type T2<K extends "x"|"y"> = { x: T2<K>[K]; y: number }`, `interface T4<T extends T4<T>> { x: T4<T>["x"] }`,
// `class C1 { x: C1["x"] }`, `class C2 { x: this["y"]; y: this["z"]; z: this["x"] }`),
// strictly guarded so normal recursive interfaces/aliases (`interface Node { next?: Node }`,
// `type Json = string | Json[]`, `interface T3<T extends T3<T>> { x: T["x"] }`) never false-positive.
@(private = "file")
_check_circular_indexed_access :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	n: ^ast.Ts_Indexed_Access_Type,
	obj_t, idx_t: ct.Type_Id,
) {
	if c == nil || c.diags == nil || n == nil || obj_t == ct.TYPE_NONE || idx_t == ct.TYPE_NONE {
		return
	}
	// Fast O(1) pre-filter: only `this[...]` or `TypeRef[...]` can target an enclosing owner.
	#partial switch _ in n.object_type {
	case ^ast.Ts_This_Type, ^ast.Ts_Type_Reference, ^ast.Ts_Parenthesized_Type:
	case:
		return
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || int(n.id) >= len(f.parents) {
		return
	}

	// Walk directly enclosing structural combinators up to a property declaration.
	// Stop immediately on functions, arrays, tuples, type references, or nested object literals.
	cur_id := f.parents[n.id]
	prop_atom := str.ATOM_NONE
	owner_body_id := syntax.NODE_ID_NONE
	prop_span := n.span
	for _ in 0 ..< 16 {
		if cur_id == syntax.NODE_ID_NONE || int(cur_id) >= len(f.nodes) {
			return
		}
		#partial switch pn in f.nodes[cur_id] {
		case ^ast.Ts_Parenthesized_Type, ^ast.Ts_Union_Type, ^ast.Ts_Intersection_Type, ^ast.Ts_Indexed_Access_Type:
			cur_id = f.parents[cur_id]
			continue
		case ^ast.Ts_Property_Signature:
			if pn == nil {
				return
			}
			ka, kok := _property_key_atom(c, file_id, ast.ts_property_signature_key(pn), pn.computed)
			if !kok {
				return
			}
			prop_atom = ka
			prop_span = pn.span
			owner_body_id = f.parents[cur_id]
		case ^ast.Property_Definition:
			if pn == nil || (.Static in pn.flags) {
				return
			}
			ka, kok := _property_key_atom(c, file_id, pn.key, .Computed in pn.flags)
			if !kok {
				return
			}
			prop_atom = ka
			prop_span = pn.span
			owner_body_id = f.parents[cur_id]
		case:
			return
		}
		break
	}
	if prop_atom == str.ATOM_NONE || owner_body_id == syntax.NODE_ID_NONE || int(owner_body_id) >= len(f.nodes) {
		return
	}

	// Identify the enclosing owner symbol/name and whether `this` refers to it.
	owner_sym := binder.SYMBOL_ID_NONE
	owner_name := ""
	allow_this := false
	#partial switch ob in f.nodes[owner_body_id] {
	case ^ast.Ts_Type_Literal:
		if ob == nil {
			return
		}
		p_id := f.parents[owner_body_id]
		for _ in 0 ..< 4 {
			if p_id == syntax.NODE_ID_NONE || int(p_id) >= len(f.nodes) {
				break
			}
			if par, is_p := f.nodes[p_id].(^ast.Ts_Parenthesized_Type); is_p && par != nil {
				p_id = f.parents[p_id]
				continue
			}
			if ta, is_ta := f.nodes[p_id].(^ast.Ts_Type_Alias_Declaration); is_ta && ta != nil && ta.name != nil {
				owner_sym = _node_symbol(c, file_id, ta.id)
				owner_name = ta.name.name
			}
			break
		}
	case ^ast.Ts_Interface_Body:
		p_id := f.parents[owner_body_id]
		if p_id != syntax.NODE_ID_NONE && int(p_id) < len(f.nodes) {
			if iface, ok := f.nodes[p_id].(^ast.Ts_Interface_Declaration); ok && iface != nil && iface.name != nil {
				owner_sym = _node_symbol(c, file_id, iface.id)
				owner_name = iface.name.name
				allow_this = true
			}
		}
	case ^ast.Class_Body:
		p_id := f.parents[owner_body_id]
		if p_id != syntax.NODE_ID_NONE && int(p_id) < len(f.nodes) {
			if cls, ok := f.nodes[p_id].(^ast.Class_Node); ok && cls != nil {
				owner_sym = _node_symbol(c, file_id, cls.id)
				if cls.name != nil {
					owner_name = cls.name.name
				}
				allow_this = true
			}
		}
	case:
		return
	}

	// Confirm `obj_t` (or the AST object reference) targets this exact enclosing owner (NOT an arbitrary type param `T`).
	same_owner := false
	if ct.store_kind(&c.store, obj_t) == .Type_Parameter {
		if tpd := ct.store_type_param(&c.store, obj_t); tpd != nil && tpd.is_this_type && allow_this && c.cur_this_type == obj_t {
			same_owner = true
		}
	} else {
		o_target := obj_t
		if oh := ct.store_header(&c.store, obj_t); oh != nil && oh.kind == .Object && (.Reference in oh.object_flags) {
			if oobj := ct.store_object(&c.store, obj_t); oobj != nil && oobj.target != ct.TYPE_NONE {
				o_target = oobj.target
			}
		}
		if oh := ct.store_header(&c.store, o_target); oh != nil && oh.kind == .Object {
			if owner_sym != binder.SYMBOL_ID_NONE && oh.symbol == owner_sym {
				same_owner = true
			} else if oobj := ct.store_object(&c.store, o_target); oobj != nil && oobj.decl.file == file_id && oobj.decl.node == owner_body_id {
				same_owner = true
			}
		}
		if !same_owner && owner_name != "" && _ast_indexed_access_targets_same_owner(n, owner_name, false) {
			// Handles recursive generic type alias shells (`type T2<K> = { x: T2<K>[K] }`).
			same_owner = true
		}
	}
	if !same_owner {
		return
	}

	// 1. Direct self-cycle: `idx_t` (or its constraint/union members) contains `prop_atom` (e.g. `T1["x"]`, `T2<K>[K]`).
	if _ts_type_contains_prop_idx_name(c, idx_t, prop_atom) {
		if !_has_diag_at_span(c, file_id, prop_span) {
			emit_diag(c, file_id, prop_span, diag.DIAG_T_CIRCULAR_TYPE, "circular_indexed_access", "", atom_str(c, prop_atom))
		}
		return
	}

	// 2. Indirect member cycle within the same owner (`x: this["y"]; y: this["z"]; z: this["x"]`).
	visited: [16]str.Atom = ---
	v_len := 0
	if _ast_type_reaches_prop_cycle(c, file_id, f, owner_body_id, owner_name, allow_this, n, prop_atom, &visited, &v_len, 0) {
		if !_has_diag_at_span(c, file_id, prop_span) {
			emit_diag(c, file_id, prop_span, diag.DIAG_T_CIRCULAR_TYPE, "circular_indexed_access", "", atom_str(c, prop_atom))
		}
	}
}

// Synthesize the structural type of an unannotated destructuring parameter pattern
// (`Array_Pattern` -> tuple `[any, ...]`, `Object_Pattern` -> `{ prop: ... }`, merging optional
// default initializers with any parameter-level `init_type`). Matches `tsgo` `getTypeFromBindingPattern`.
@(private = "package", require_results)
get_type_from_binding_pattern :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	pat: ast.Binding_Pattern,
	init_type: ct.Type_Id = ct.TYPE_NONE,
	depth: int = 0,
) -> ct.Type_Id {
	if c == nil || pat == nil || depth >= 16 {
		return ct.TYPE_ANY
	}
	#partial switch p in pat {
	case ^ast.Binding_Ident:
		return init_type if init_type != ct.TYPE_NONE else ct.TYPE_ANY

	case ^ast.Assignment_Pattern:
		if p == nil {
			return ct.TYPE_ANY
		}
		def_t := widen_fresh_type(c, check_expr(c, file_id, p.right)) if p.right != nil else ct.TYPE_NONE
		return get_type_from_binding_pattern(c, file_id, p.left, def_t, depth + 1)

	case ^ast.Array_Pattern:
		if p == nil {
			return ct.TYPE_ANY
		}
		init_is_tup := init_type != ct.TYPE_NONE && ct.store_kind(&c.store, init_type) == .Tuple
		init_is_arr := false
		init_arr_el := ct.TYPE_NONE
		if init_type != ct.TYPE_NONE && !init_is_tup {
			if arr_el, _, is_arr := get_array_element_type(c, init_type); is_arr {
				init_is_arr = true
				if arr_el != ct.TYPE_NONE && arr_el != ct.TYPE_NEVER {
					init_arr_el = arr_el
				}
			} else {
				// Non-array/non-tuple iterable initializer (e.g. `function fun([a, b] = new FooIterator)`):
				// preserve `init_type` directly instead of narrowing it to `[any, any]`!
				return init_type
			}
		}
		total := len(p.elements) + (1 if p.rest != nil else 0)
		if total == 0 {
			if init_type != ct.TYPE_NONE && (!init_is_arr || init_arr_el != ct.TYPE_NONE) {
				return init_type
			}
			empty, _ := ct.make_tuple_type(&c.store, nil, nil, nil, false)
			return empty
		}
		elems, e1 := make([]ct.Type_Id, total, c.heap_alloc)
		flags, e2 := make([]ct.Tuple_Elem_Flags, total, c.heap_alloc)
		if e1 != nil || e2 != nil {
			delete(elems, c.heap_alloc)
			delete(flags, c.heap_alloc)
			return ct.TYPE_ANY
		}
		defer {
			delete(elems, c.heap_alloc)
			delete(flags, c.heap_alloc)
		}

		// Determine if elements from index `i` onward are all optional (only trailing defaults are optional).
		last_req := -1
		for el, i in p.elements {
			if bp, ok := el.(ast.Binding_Pattern); ok && bp != nil {
				if _, is_ap := bp.(^ast.Assignment_Pattern); is_ap {
					continue
				}
			}
			last_req = i
		}
		for el, i in p.elements {
			init_el_t := init_arr_el
			if init_is_tup {
				if tup := ct.store_tuple(&c.store, init_type); tup != nil {
					if tup_el, _, ok := _tuple_elem_type_at_index(c, tup, i); ok && tup_el != ct.TYPE_NONE && tup_el != ct.TYPE_NEVER {
						init_el_t = tup_el
					}
				}
			}
			et := init_el_t if init_el_t != ct.TYPE_NONE else ct.TYPE_ANY
			ef := ct.Tuple_Elem_Flags{.Required}
			if bp, ok := el.(ast.Binding_Pattern); ok && bp != nil {
				if ap, is_ap := bp.(^ast.Assignment_Pattern); is_ap && ap != nil {
					def_t := widen_fresh_type(c, check_expr(c, file_id, ap.right)) if ap.right != nil else ct.TYPE_NONE
					et = get_type_from_binding_pattern(c, file_id, ap.left, def_t, depth + 1)
					if init_el_t != ct.TYPE_NONE && init_el_t != et {
						et, _ = ct.make_union2(&c.store, et, init_el_t)
					}
					if i > last_req && p.rest == nil {
						ef = {.Optional}
					}
				} else {
					et = get_type_from_binding_pattern(c, file_id, bp, init_el_t, depth + 1)
				}
			}
			elems[i] = et
			flags[i] = ef
		}
		if p.rest != nil {
			rest_t := init_arr_el if init_arr_el != ct.TYPE_NONE else ct.TYPE_ANY
			if p.rest.argument != nil {
				#partial switch _ in p.rest.argument {
				case ^ast.Array_Pattern, ^ast.Object_Pattern:
					sub := get_type_from_binding_pattern(c, file_id, p.rest.argument, ct.TYPE_NONE, depth + 1)
					if arr_el, _, is_arr := get_array_element_type(c, sub); is_arr {
						rest_t = arr_el
					} else if ct.store_kind(&c.store, sub) == .Tuple {
						// Variadic spread of nested tuple pattern (`...[[a, b]]` -> `[...[any, any]]`).
						elems[len(p.elements)] = sub
						flags[len(p.elements)] = {.Variadic}
						return eval_tuple_type(c, elems, flags, nil, false)
					}
				}
			}
			elems[len(p.elements)] = rest_t
			flags[len(p.elements)] = {.Rest}
		}
		tup, _ := ct.make_tuple_type(&c.store, elems, flags, nil, false)
		return tup

	case ^ast.Object_Pattern:
		if p == nil {
			return ct.TYPE_ANY
		}
		obj_id, o_err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
		if o_err != nil {
			return ct.TYPE_ANY
		}
		mb_mark := member_builder_push(c, obj_id)
		defer member_builder_pop(c, mb_mark)

		for &prop in p.properties {
			key_atom, key_ok := _property_key_atom(c, file_id, ast.binding_property_key(&prop), prop.computed)
			if !key_ok {
				continue
			}
			init_prop_t := ct.TYPE_NONE
			init_has_prop := false
			if init_type != ct.TYPE_NONE {
				if ip, ok := get_property_of_type(c, init_type, key_atom); ok {
					init_prop_t = ip.type_id
					init_has_prop = true
				}
			}
			pflags: ct.Prop_Flags
			val_t := ct.TYPE_ANY
			if ap, is_ap := prop.value.(^ast.Assignment_Pattern); is_ap && ap != nil {
				def_t := widen_fresh_type(c, check_expr(c, file_id, ap.right)) if ap.right != nil else ct.TYPE_NONE
				val_t = get_type_from_binding_pattern(c, file_id, ap.left, def_t, depth + 1)
				if init_has_prop && init_prop_t != ct.TYPE_NONE && init_prop_t != val_t {
					val_t, _ = ct.make_union2(&c.store, val_t, init_prop_t)
				}
				pflags += {.Optional}
			} else {
				val_t = get_type_from_binding_pattern(c, file_id, prop.value, init_prop_t, depth + 1)
			}
			member_builder_add_prop(c, mb_mark, ct.Prop_Info{
				name    = key_atom,
				type_id = val_t,
				flags   = pflags,
			})
		}
		// Include any extra properties present on `init_type` not named in the destructuring pattern.
		if init_type != ct.TYPE_NONE && ct.store_kind(&c.store, init_type) == .Object {
			ensure_object_members_resolved(c, init_type)
			if iobj := ct.store_object(&c.store, init_type); iobj != nil {
				iprops := ct.object_props(&c.store, iobj)
				for i in 0 ..< len(iprops) {
					ip := ct.object_props(&c.store, ct.store_object(&c.store, init_type))[i]
					if _, exists := member_builder_find_prop(c, mb_mark, ip.name); !exists {
						member_builder_add_prop(c, mb_mark, ip)
					}
				}
			}
		}
		member_builder_freeze(c, obj_id, mb_mark)
		return obj_id
	}
	return ct.TYPE_ANY
}

_Sig_Binding_Ref_Walk_State :: struct {
	name:  string,
	found: bool,
}

@(private = "file")
_sig_binding_ref_enter_node :: proc(ctx: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
	st := (^_Sig_Binding_Ref_Walk_State)(ctx.user_data)
	if st.found {
		return .Stop
	}
	#partial switch n in node {
	case ^ast.Ts_Type_Query:
		if n != nil {
			#partial switch q in n.expr_name {
			case ^ast.Ident_Ref:
				if q != nil && q.name == st.name {
					st.found = true
					return .Stop
				}
			case ^ast.Ts_Qualified_Name:
				cur := q
				for cur != nil {
					#partial switch l in cur.left {
					case ^ast.Ident_Ref:
						if l != nil && l.name == st.name {
							st.found = true
							return .Stop
						}
						cur = nil
					case ^ast.Ts_Qualified_Name:
						cur = l
					case:
						cur = nil
					}
				}
			}
		}
	}
	return .Continue
}

@(private = "file", require_results)
_sig_references_binding_name :: proc(
	c: ^Checker,
	formal_params: ^ast.Formal_Parameters,
	return_type_ann: ast.Ts_Type,
	name: string,
) -> bool {
	if c == nil || len(name) == 0 {
		return false
	}
	state := _Sig_Binding_Ref_Walk_State{
		name = name,
	}
	wctx := &c.scratch_walk_ctx
	wctx.user_data = &state
	v := ast.Visitor{enter_node = _sig_binding_ref_enter_node}
	if formal_params != nil {
		for &p in formal_params.items {
			if p.type_annotation != nil {
				clear(&wctx.inline_ancestors)
				clear(&wctx.overflow_ancestors)
				wctx.depth = 0
				wctx.call_depth = 0
				wctx.stopped = false
				ast.walk_ts_type(p.type_annotation, &v, wctx)
				if state.found {
					return true
				}
			}
		}
		if formal_params.rest != nil && formal_params.rest.type_annotation != nil {
			clear(&wctx.inline_ancestors)
			clear(&wctx.overflow_ancestors)
			wctx.depth = 0
			wctx.call_depth = 0
			wctx.stopped = false
			ast.walk_ts_type(formal_params.rest.type_annotation, &v, wctx)
			if state.found {
				return true
			}
		}
	}
	if return_type_ann != nil {
		clear(&wctx.inline_ancestors)
		clear(&wctx.overflow_ancestors)
		wctx.depth = 0
		wctx.call_depth = 0
		wctx.stopped = false
		ast.walk_ts_type(return_type_ann, &v, wctx)
		if state.found {
			return true
		}
	}
	return false
}

// Emit TS2842 (`unused_binding_rename`) for `{ a: b }` inside body-less signatures
// (`Ts_Function_Type`, `Ts_Constructor_Type`, `Ts_Call_Signature`, `Ts_Construct_Signature`,
// `Ts_Method_Signature`, ambient/abstract/overload declarations with `body == nil`) where `b`
// is an unused binding rename rather than a type annotation.
@(private = "package")
_check_bodyless_sig_binding_pattern_renames :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	formal_params: ^ast.Formal_Parameters,
	return_type_ann: ast.Ts_Type,
) {
	if c == nil || c.diags == nil || formal_params == nil || _should_suppress_diags_for_file(c, file_id) || _is_js_file_id(c, file_id) {
		return
	}
	for &p in formal_params.items {
		if p.pattern == nil {
			continue
		}
		if _, is_bi := p.pattern.(^ast.Binding_Ident); is_bi {
			continue
		}
		_check_type_sig_binding_pattern_renames(c, file_id, p.pattern, formal_params, return_type_ann)
	}
	if formal_params.rest != nil && formal_params.rest.rest != nil && formal_params.rest.rest.argument != nil {
		arg := formal_params.rest.rest.argument
		if _, is_bi := arg.(^ast.Binding_Ident); !is_bi {
			_check_type_sig_binding_pattern_renames(c, file_id, arg, formal_params, return_type_ann)
		}
	}
}

@(private = "file")
_check_type_sig_binding_pattern_renames :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	pat: ast.Binding_Pattern,
	formal_params: ^ast.Formal_Parameters,
	return_type_ann: ast.Ts_Type,
	depth: int = 0,
) {
	if c == nil || c.diags == nil || pat == nil || depth >= 16 {
		return
	}
	#partial switch p in pat {
	case ^ast.Assignment_Pattern:
		if p != nil {
			_check_type_sig_binding_pattern_renames(c, file_id, p.left, formal_params, return_type_ann, depth + 1)
		}
	case ^ast.Array_Pattern:
		if p != nil {
			for el in p.elements {
				if bp, ok := el.(ast.Binding_Pattern); ok && bp != nil {
					_check_type_sig_binding_pattern_renames(c, file_id, bp, formal_params, return_type_ann, depth + 1)
				}
			}
			if p.rest != nil && p.rest.argument != nil {
				_check_type_sig_binding_pattern_renames(c, file_id, p.rest.argument, formal_params, return_type_ann, depth + 1)
			}
		}
	case ^ast.Object_Pattern:
		if p != nil {
			for &prop in p.properties {
				if !prop.shorthand {
					target := prop.value
					if ap, is_ap := target.(^ast.Assignment_Pattern); is_ap && ap != nil {
						target = ap.left
					}
					if bi, is_bi := target.(^ast.Binding_Ident); is_bi && bi != nil {
						if !_sig_references_binding_name(c, formal_params, return_type_ann, bi.name) {
							emit_diag(
								c,
								file_id,
								bi.span,
								diag.DIAG_T_UNUSED_BINDING,
								"unused_binding_rename",
								"type annotation",
								bi.name,
								"unused binding rename in function type signature",
							)
						}
						continue
					}
				}
				_check_type_sig_binding_pattern_renames(c, file_id, prop.value, formal_params, return_type_ann, depth + 1)
			}
		}
	}
}

@(private = "file", require_results)
_formal_params_ref_resolving_alias :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	params: ^ast.Formal_Parameters,
	depth: int,
	visited: ^[dynamic; 16]binder.Symbol_Id,
) -> bool {
	if params == nil || depth >= 32 {
		return false
	}
	for &p in params.items {
		if _type_node_refs_resolving_alias(c, file_id, p.type_annotation, depth + 1, visited) {
			return true
		}
	}
	if params.rest != nil {
		if _type_node_refs_resolving_alias(c, file_id, params.rest.type_annotation, depth + 1, visited) {
			return true
		}
	}
	return false
}

// =============================================================================
// Late-Bound Index Signatures, Intrinsic/Template Constraint Checks &
// Demand-Driven Conditional-Branch Checking
// =============================================================================

@(private = "file", require_results)
_unwrap_paren_type_ast_tn :: proc "contextless" (tn: ast.Ts_Type) -> ast.Ts_Type {
	cur := tn
	for {
		if p, ok := cur.(^ast.Ts_Parenthesized_Type); ok && p != nil {
			cur = p.type_annotation
			continue
		}
		break
	}
	return cur
}

@(private = "file", require_results)
_make_property_key_union_tn :: proc(c: ^Checker) -> ct.Type_Id {
	parts := [3]ct.Type_Id{ct.TYPE_STRING, ct.TYPE_NUMBER, ct.TYPE_ES_SYMBOL}
	u, _ := ct.make_union(&c.store, parts[:])
	return u
}

// Match `tsgo` `checker.go:20105` (`isLateBindableAST`): only entity-name computed keys
// (`Ident_Ref` or `Static_Member_Expr` chains like `Symbol.obs`) synthesize late-bound index signatures.
@(private = "package", require_results)
_is_entity_name_property_key :: proc "contextless" (key: ast.Property_Key) -> bool {
	expr, ok := ast.property_key_as_expr(key)
	if !ok || expr == nil {
		return false
	}
	cur := expr
	for {
		#partial switch e in cur {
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
}

@(private = "package", require_results)
_is_explicit_index_sig_decl :: proc "contextless" (c: ^Checker, decl: binder.Node_Ref) -> bool {
	if c == nil || c.pb == nil || decl == binder.NODE_REF_NONE {
		return false
	}
	f := binder.get_file(c.pb, decl.file)
	if f == nil || int(decl.node) >= len(f.nodes) {
		return false
	}
	_, is_idx := f.nodes[decl.node].(^ast.Ts_Index_Signature)
	return is_idx
}

// Match `tsgo` `checker.go:19794-19813` (`getIndexInfosOfIndexSymbol`):
// synthesize/merge index signatures for non-literal computed property/method signatures.
@(private = "package")
_synthesize_late_bound_index_sig :: proc(
	c: ^Checker,
	mb_mark: Member_Builder_Mark,
	key_type: ct.Type_Id,
	val_t: ct.Type_Id,
	is_optional: bool,
	is_readonly: bool,
	decl: binder.Node_Ref,
) {
	if key_type == ct.TYPE_NONE {
		return
	}
	idx_key := ct.TYPE_NONE
	if is_type_assignable_to(c, key_type, ct.TYPE_NUMBER) {
		idx_key = ct.TYPE_NUMBER
	} else if is_type_assignable_to(c, key_type, ct.TYPE_ES_SYMBOL) {
		idx_key = ct.TYPE_ES_SYMBOL
	} else if is_type_assignable_to(c, key_type, _make_property_key_union_tn(c)) {
		idx_key = ct.TYPE_STRING
	}
	if idx_key == ct.TYPE_NONE {
		return
	}
	eff_val := val_t
	if is_optional && c.opts.strict_null_checks {
		eff_val, _ = ct.make_union2(&c.store, eff_val, ct.TYPE_UNDEFINED)
	}
	for &ex_idx in c.member_builder.index_infos[mb_mark.indexes_base:] {
		if ex_idx.key_type == idx_key {
			// Explicit index signature takes priority; multiple late-bound computed members merge.
			if _is_explicit_index_sig_decl(c, ex_idx.decl) {
				return
			}
			ex_idx.value_type, _ = ct.make_union2(&c.store, ex_idx.value_type, eff_val)
			ex_idx.is_readonly = ex_idx.is_readonly && is_readonly
			return
		}
	}
	member_builder_add_index_info(c, mb_mark, ct.Index_Info{
		key_type    = idx_key,
		value_type  = eff_val,
		decl        = decl,
		is_readonly = is_readonly,
	})
}

@(private = "file")
_check_string_mapping_arg_constraint :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	arg_span: sp.Span,
	arg: ct.Type_Id,
) {
	if c == nil || c.diags == nil || arg == ct.TYPE_NONE {
		return
	}
	ah := ct.store_header(&c.store, arg)
	if ah == nil {
		return
	}
	VALID_STR_MAP_FLAGS :: ct.Type_Flags{.Any, .Error_Flag, .Never, .String, .String_Literal}
	if (ah.flags & VALID_STR_MAP_FLAGS) != {} ||
		ah.kind == .Template_Literal || ah.kind == .String_Mapping {
		return
	}
	if ah.kind == .Union {
		if u := ct.store_union(&c.store, arg); u != nil && len(u.types) > 0 {
			all_ok := true
			for m in u.types {
				mh := ct.store_header(&c.store, m)
				if mh == nil || ((mh.flags & VALID_STR_MAP_FLAGS) == {} && mh.kind != .Template_Literal && mh.kind != .String_Mapping) {
					all_ok = false
					break
				}
			}
			if all_ok {
				return
			}
		}
	}
	if c.members_resolving_depth > 0 || c.resolving_type_alias_depth > 0 {
		_, _ = append(&c.pending_constraint_checks, Pending_Constraint_Check{
			file_id    = file_id,
			span       = arg_span,
			arg        = arg,
			constraint = ct.TYPE_STRING,
			code       = diag.DIAG_T_TYPE_ARG_CONSTRAINT,
			tag        = "type_arg_constraint",
		})
	} else {
		if !is_type_assignable_to(c, arg, ct.TYPE_STRING) {
			emit_assign_error(c, file_id, arg_span, diag.DIAG_T_TYPE_ARG_CONSTRAINT, arg, ct.TYPE_STRING, "type_arg_constraint")
		}
	}
}

@(private = "file", require_results)
_get_template_constraint_type :: proc(c: ^Checker) -> ct.Type_Id {
	if c.template_constraint_type == ct.TYPE_NONE {
		parts := [6]ct.Type_Id{
			ct.TYPE_STRING,
			ct.TYPE_NUMBER,
			ct.TYPE_BIGINT,
			ct.TYPE_BOOLEAN,
			ct.TYPE_NULL,
			ct.TYPE_UNDEFINED,
		}
		c.template_constraint_type, _ = ct.make_union(&c.store, parts[:])
	}
	return c.template_constraint_type
}

@(private = "file")
_check_template_literal_placeholder :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	span: sp.Span,
	ty: ct.Type_Id,
) {
	if c == nil || c.diags == nil || ty == ct.TYPE_NONE {
		return
	}
	th := ct.store_header(&c.store, ty)
	if th == nil {
		return
	}
	VALID_TMPL_FLAGS :: ct.Type_Flags{
		.Any, .Error_Flag, .Never,
		.String, .String_Literal,
		.Number, .Number_Literal,
		.BigInt, .BigInt_Literal,
		.Boolean, .Boolean_Literal,
		.Null, .Undefined,
	}
	if (th.flags & VALID_TMPL_FLAGS) != {} || th.kind == .Template_Literal || th.kind == .String_Mapping {
		return
	}
	if th.kind == .Union {
		if u := ct.store_union(&c.store, ty); u != nil && len(u.types) > 0 {
			all_ok := true
			for m in u.types {
				mh := ct.store_header(&c.store, m)
				if mh == nil || ((mh.flags & VALID_TMPL_FLAGS) == {} && mh.kind != .Template_Literal && mh.kind != .String_Mapping) {
					all_ok = false
					break
				}
			}
			if all_ok {
				return
			}
		}
	}
	tmpl_con := _get_template_constraint_type(c)
	if c.members_resolving_depth > 0 || c.resolving_type_alias_depth > 0 {
		_, _ = append(&c.pending_constraint_checks, Pending_Constraint_Check{
			file_id    = file_id,
			span       = span,
			arg        = ty,
			constraint = tmpl_con,
			code       = diag.DIAG_T_TYPE_NOT_ASSIGNABLE,
			tag        = "template_placeholder_not_assignable",
		})
	} else {
		if !is_type_assignable_to(c, ty, tmpl_con) {
			emit_assign_error(c, file_id, span, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, ty, tmpl_con, "template_placeholder_not_assignable")
		}
	}
}

@(private = "package", require_results)
_is_inside_type_alias_decl :: proc "contextless" (
	c: ^Checker,
	file_id: binder.File_Id,
	node_id: syntax.Node_Id,
) -> bool {
	if c == nil || c.pb == nil || file_id == binder.FILE_ID_NONE || node_id == syntax.NODE_ID_NONE {
		return false
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || int(node_id) >= len(f.parents) {
		return false
	}
	cur := f.parents[node_id]
	for steps := 0; cur != syntax.NODE_ID_NONE && int(cur) < len(f.nodes) && steps < 128; steps += 1 {
		#partial switch _ in f.nodes[cur] {
		case ^ast.Ts_Type_Alias_Declaration:
			return true
		case ^ast.Ts_Interface_Declaration, ^ast.Class_Node, ^ast.Function_Node,
			^ast.Variable_Declaration, ^ast.Variable_Declarator, ^ast.Program:
			return false
		}
		if int(cur) >= len(f.parents) {
			break
		}
		cur = f.parents[cur]
	}
	return false
}

@(private = "file", require_results)
_get_actual_type_variable :: proc "contextless" (c: ^Checker, id: ct.Type_Id) -> ct.Type_Id {
	cur := id
	for _ in 0 ..< 8 {
		if ct.store_kind(&c.store, cur) == .Substitution {
			if sub := ct.store_substitution(&c.store, cur); sub != nil && sub.base_type != cur && sub.base_type != ct.TYPE_NONE {
				cur = sub.base_type
				continue
			}
		}
		break
	}
	return cur
}

@(private = "file", require_results)
_apply_cond_flow_substs :: proc(c: ^Checker, res: ct.Type_Id) -> ct.Type_Id {
	rk := ct.store_kind(&c.store, res)
	if rk != .Type_Parameter && rk != .Substitution && rk != .Indexed_Access && rk != .Conditional && rk != .Index {
		return res
	}
	base_res := _get_actual_type_variable(c, res)
	base_kind := ct.store_kind(&c.store, base_res)
	if c.cond_flow_contravariant && base_kind != .Type_Parameter && base_kind != .Indexed_Access {
		return res
	}

	limit := min(c.cond_flow_active_len, len(c.cond_flow_substs))
	combined_con := ct.TYPE_NONE
	for i in 0 ..< limit {
		entry := &c.cond_flow_substs[i]
		// O(1) kind filter so unrelated outer generic expressions (e.g. `ApplyDefaultOptions<...>`)
		// are never lazily evaluated when checking a plain `.Type_Parameter`!
		switch entry.check_kind {
		case .Type_Parameter:
			if base_kind != .Type_Parameter || entry.check_type != base_res {
				continue
			}
		case .Indexed_Access:
			if base_kind != .Indexed_Access {
				continue
			}
		case .Index:
			if base_kind != .Index {
				continue
			}
		case .Other:
			if base_kind == .Type_Parameter {
				continue
			}
		}

		if !entry.check_done {
			saved_active := c.cond_flow_active_len
			saved_contra := c.cond_flow_contravariant
			saved_diags := c.diags
			c.cond_flow_active_len = i
			c.cond_flow_contravariant = false
			c.diags = nil
			chk_t := get_type_from_type_node(c, entry.file_id, entry.check_node)
			c.diags = saved_diags
			c.cond_flow_active_len = saved_active
			c.cond_flow_contravariant = saved_contra
			// Re-fetch entry pointer after possible store/array activity.
			entry = &c.cond_flow_substs[i]
			entry.check_type = _get_actual_type_variable(c, chk_t)
			entry.check_done = true
		}
		if entry.check_type != base_res {
			continue
		}

		if !entry.extends_done {
			saved_active := c.cond_flow_active_len
			saved_contra := c.cond_flow_contravariant
			saved_diags := c.diags
			c.cond_flow_active_len = i
			c.cond_flow_contravariant = false
			c.diags = nil
			ext_t := get_type_from_type_node(c, entry.file_id, entry.extends_node)
			c.diags = saved_diags
			c.cond_flow_active_len = saved_active
			c.cond_flow_contravariant = saved_contra
			entry = &c.cond_flow_substs[i]
			entry.extends_type = ext_t
			entry.extends_done = true
		}

		ext_t := entry.extends_type
		if ext_t == ct.TYPE_NONE || ext_t == ct.TYPE_ERROR || ext_t == ct.TYPE_ANY || ext_t == ct.TYPE_UNKNOWN || ext_t == base_res {
			continue
		}
		if combined_con == ct.TYPE_NONE {
			combined_con = ext_t
		} else if combined_con != ext_t {
			combined_con, _ = ct.make_intersection2(&c.store, combined_con, ext_t)
		}
	}

	if combined_con != ct.TYPE_NONE && combined_con != ct.TYPE_ANY && combined_con != ct.TYPE_UNKNOWN && combined_con != res {
		if rk == .Substitution {
			if existing_sub := ct.store_substitution(&c.store, res); existing_sub != nil && !existing_sub.is_no_infer {
				if existing_sub.constraint == combined_con {
					return res
				}
				existing_base := existing_sub.base_type
				merged_con, _ := ct.make_intersection2(&c.store, existing_sub.constraint, combined_con)
				sub, _ := ct.make_substitution_type(&c.store, existing_base, merged_con, false)
				return sub
			}
		}
		sub, _ := ct.make_substitution_type(&c.store, res, combined_con, false)
		return sub
	}
	return res
}

@(private = "file", require_results)
_unwrap_single_tuple_elem :: proc "contextless" (el: ast.Ts_Tuple_Elem) -> (ast.Ts_Type, bool) {
	if _, is_opt := el.(^ast.Ts_Optional_Type); is_opt {
		return nil, false
	}
	if _, is_rest := el.(^ast.Ts_Rest_Type); is_rest {
		return nil, false
	}
	if named, is_named := el.(^ast.Ts_Named_Tuple_Member); is_named {
		if named == nil || named.optional {
			return nil, false
		}
		return _unwrap_single_tuple_elem(named.element_type)
	}
	return ast.ts_tuple_elem_as_type(el)
}

@(private = "file", require_results)
_unwrap_cond_flow_pair :: proc "contextless" (chk_in, ext_in: ast.Ts_Type) -> (ast.Ts_Type, ast.Ts_Type) {
	chk := _unwrap_paren_type_ast_tn(chk_in)
	ext := _unwrap_paren_type_ast_tn(ext_in)
	for _ in 0 ..< 8 {
		c_tup, c_ok := chk.(^ast.Ts_Tuple_Type)
		e_tup, e_ok := ext.(^ast.Ts_Tuple_Type)
		if !c_ok || !e_ok || c_tup == nil || e_tup == nil || len(c_tup.element_types) != 1 || len(e_tup.element_types) != 1 {
			break
		}
		c_el, c_el_ok := _unwrap_single_tuple_elem(c_tup.element_types[0])
		e_el, e_el_ok := _unwrap_single_tuple_elem(e_tup.element_types[0])
		if !c_el_ok || !e_el_ok || c_el == nil || e_el == nil {
			break
		}
		chk = _unwrap_paren_type_ast_tn(c_el)
		ext = _unwrap_paren_type_ast_tn(e_el)
	}
	return chk, ext
}

// Demand-driven checker for conditional type branches inside `Ts_Type_Alias_Declaration`.
// Outside conditional branches: pure AST walk to locate `^ast.Ts_Conditional_Type` nodes
// without re-checking outer nodes that `get_declared_type_of_symbol` already checked.
@(private = "package")
_check_deferred_conditional_branches :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	tn: ast.Ts_Type,
	depth: int = 0,
) {
	if c == nil || c.diags == nil || tn == nil || c.oom || c.file_aborted || c.store.budget_exceeded || depth >= MAX_EVAL_DEPTH {
		return
	}
	#partial switch n in tn {
	case ^ast.Ts_Conditional_Type:
		_check_conditional_type_node(c, file_id, n, in_branch = false, depth = depth + 1)
	case ^ast.Ts_Parenthesized_Type:
		if n != nil {
			_check_deferred_conditional_branches(c, file_id, n.type_annotation, depth + 1)
		}
	case ^ast.Ts_Array_Type:
		if n != nil {
			_check_deferred_conditional_branches(c, file_id, n.element_type, depth + 1)
		}
	case ^ast.Ts_Type_Operator:
		if n != nil {
			_check_deferred_conditional_branches(c, file_id, n.type_annotation, depth + 1)
		}
	case ^ast.Ts_Union_Type:
		if n != nil {
			for sub in n.types {
				if c.oom || c.file_aborted || c.store.budget_exceeded {
					return
				}
				_check_deferred_conditional_branches(c, file_id, sub, depth + 1)
			}
		}
	case ^ast.Ts_Intersection_Type:
		if n != nil {
			for sub in n.types {
				if c.oom || c.file_aborted || c.store.budget_exceeded {
					return
				}
				_check_deferred_conditional_branches(c, file_id, sub, depth + 1)
			}
		}
	case ^ast.Ts_Tuple_Type:
		if n != nil {
			for el in n.element_types {
				if c.oom || c.file_aborted || c.store.budget_exceeded {
					return
				}
				_check_branch_tuple_elem(c, file_id, el, in_branch = false, depth = depth + 1)
			}
		}
	case ^ast.Ts_Named_Tuple_Member:
		if n != nil {
			_check_branch_tuple_elem(c, file_id, n.element_type, in_branch = false, depth = depth + 1)
		}
	case ^ast.Ts_Type_Reference:
		if n != nil && n.type_arguments != nil {
			for arg in n.type_arguments.params {
				if c.oom || c.file_aborted || c.store.budget_exceeded {
					return
				}
				_check_deferred_conditional_branches(c, file_id, arg, depth + 1)
			}
		}
	case ^ast.Ts_Type_Query:
		if n != nil && n.type_arguments != nil {
			for arg in n.type_arguments.params {
				if c.oom || c.file_aborted || c.store.budget_exceeded {
					return
				}
				_check_deferred_conditional_branches(c, file_id, arg, depth + 1)
			}
		}
	case ^ast.Ts_Import_Type:
		if n != nil && n.type_arguments != nil {
			for arg in n.type_arguments.params {
				if c.oom || c.file_aborted || c.store.budget_exceeded {
					return
				}
				_check_deferred_conditional_branches(c, file_id, arg, depth + 1)
			}
		}
	case ^ast.Ts_Indexed_Access_Type:
		if n != nil {
			_check_deferred_conditional_branches(c, file_id, n.object_type, depth + 1)
			_check_deferred_conditional_branches(c, file_id, n.index_type, depth + 1)
		}
	case ^ast.Ts_Template_Literal_Type:
		if n != nil {
			for sub in n.types {
				if c.oom || c.file_aborted || c.store.budget_exceeded {
					return
				}
				_check_deferred_conditional_branches(c, file_id, sub, depth + 1)
			}
		}
	case ^ast.Ts_Mapped_Type:
		_check_branch_mapped_type(c, file_id, n, in_branch = false, depth = depth + 1)
	case ^ast.Ts_Function_Type:
		if n != nil {
			_check_branch_fn_parts(c, file_id, n.type_parameters, n.this_param, n.params, n.return_type, in_branch = false, depth = depth + 1)
		}
	case ^ast.Ts_Constructor_Type:
		if n != nil {
			_check_branch_fn_parts(c, file_id, n.type_parameters, nil, n.params, n.return_type, in_branch = false, depth = depth + 1)
		}
	case ^ast.Ts_Type_Literal:
		if n != nil {
			_check_branch_type_literal(c, file_id, n, in_branch = false, depth = depth + 1)
		}
	case ^ast.Ts_Infer_Type:
		if n != nil && n.type_parameter != nil && n.type_parameter.constraint != nil {
			_check_deferred_conditional_branches(c, file_id, n.type_parameter.constraint, depth + 1)
		}
	case ^ast.Ts_Type_Predicate:
		if n != nil && n.type_annotation != nil {
			_check_deferred_conditional_branches(c, file_id, n.type_annotation, depth + 1)
		}
	case ^ast.Jsdoc_Nullable_Type:
		if n != nil {
			_check_deferred_conditional_branches(c, file_id, n.type_annotation, depth + 1)
		}
	case ^ast.Jsdoc_Non_Nullable_Type:
		if n != nil {
			_check_deferred_conditional_branches(c, file_id, n.type_annotation, depth + 1)
		}
	}
}

@(private = "file")
_check_conditional_type_node :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	n: ^ast.Ts_Conditional_Type,
	in_branch: bool,
	depth: int = 0,
) {
	if n == nil || c.oom || c.file_aborted || c.store.budget_exceeded || depth >= MAX_EVAL_DEPTH {
		return
	}
	// Ensure `infer` parameters in `extends_type` are registered with their constraints
	// (including implied constraints from templates, rest tuples, and rest formal params).
	// Zero initial capacity avoids malloc/free when a conditional has no `infer` params, and
	// `c.diags = nil` unconditionally avoids duplicate `infer U extends ...` diagnostics.
	infer_buf: [dynamic]ct.Type_Id
	infer_buf.allocator = c.heap_alloc
	defer delete(infer_buf)
	{
		saved_diags := c.diags
		c.diags = nil
		defer c.diags = saved_diags
		_collect_infer_params_from_ast(c, file_id, n.extends_type, &infer_buf)
	}

	if in_branch {
		_check_branch_type_node(c, file_id, n.check_type, depth + 1)
		_check_branch_type_node(c, file_id, n.extends_type, depth + 1)
	} else {
		_check_deferred_conditional_branches(c, file_id, n.check_type, depth + 1)
		_check_deferred_conditional_branches(c, file_id, n.extends_type, depth + 1)
	}

	// Push conditional-branch flow narrowing entry for `true_type` (skipping `extends unknown`/`any`).
	{
		pushed := false
		saved_active := c.cond_flow_active_len
		defer if pushed {
			_ = pop(&c.cond_flow_substs)
			c.cond_flow_active_len = saved_active
		}
		chk_node, ext_node := _unwrap_cond_flow_pair(n.check_type, n.extends_type)
		if chk_node != nil && ext_node != nil {
			_, ext_is_unknown := ext_node.(^ast.Ts_Unknown_Keyword)
			_, ext_is_any := ext_node.(^ast.Ts_Any_Keyword)
			if !ext_is_unknown && !ext_is_any {
				entry := Cond_Flow_Entry{
					file_id      = file_id,
					check_node   = chk_node,
					extends_node = ext_node,
					check_kind   = .Other,
				}
				#partial switch cn in chk_node {
				case ^ast.Ts_Type_Reference:
					if cn != nil && cn.type_arguments == nil {
						if sym_id, found := _resolve_type_name(c, file_id, cn.id, ast.ts_type_ref_name(cn)); found && sym_id != binder.SYMBOL_ID_NONE {
							sym_id = _resolve_type_alias_target(c, sym_id)
							if sym := binder.get_symbol(c.pb, sym_id); sym != nil && (.Type_Parameter in sym.flags) {
								entry.check_kind = .Type_Parameter
								entry.check_type = get_declared_type_of_symbol(c, sym_id)
								entry.check_done = true
							}
						}
					}
				case ^ast.Ts_Indexed_Access_Type:
					entry.check_kind = .Indexed_Access
				case ^ast.Ts_Type_Operator:
					if cn != nil && cn.op == .Keyof {
						entry.check_kind = .Index
					}
				}
				if _, a_err := append(&c.cond_flow_substs, entry); a_err == nil {
					c.cond_flow_active_len = len(c.cond_flow_substs)
					pushed = true
				}
			}
		}

		_check_branch_type_node(c, file_id, n.true_type, depth + 1)
	}

	_check_branch_type_node(c, file_id, n.false_type, depth + 1)
}

// Zero-alloc AST fast-path predicates to avoid calling `get_type_from_type_node` & Cartesian
// template expansion on nested template literals / primitive keywords inside conditional branches.
@(private = "file", require_results)
_is_trivially_string_ast :: proc "contextless" (tn: ast.Ts_Type, depth: int = 0) -> bool {
	if tn == nil || depth >= 4 {
		return false
	}
	cur := _unwrap_paren_type_ast_tn(tn)
	#partial switch n in cur {
	case ^ast.Ts_String_Keyword, ^ast.Ts_Never_Keyword, ^ast.Ts_Any_Keyword, ^ast.Ts_Template_Literal_Type:
		return true
	case ^ast.Ts_Literal_Type:
		if n != nil {
			#partial switch _ in n.literal {
			case ^ast.String_Literal, ^ast.Template_Literal:
				return true
			}
		}
	case ^ast.Ts_Union_Type:
		if n != nil && len(n.types) > 0 {
			for sub in n.types {
				if !_is_trivially_string_ast(sub, depth + 1) {
					return false
				}
			}
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_is_trivially_valid_template_ast :: proc "contextless" (tn: ast.Ts_Type, depth: int = 0) -> bool {
	if tn == nil || depth >= 4 {
		return false
	}
	cur := _unwrap_paren_type_ast_tn(tn)
	#partial switch n in cur {
	case ^ast.Ts_String_Keyword,
		^ast.Ts_Number_Keyword,
		^ast.Ts_BigInt_Keyword,
		^ast.Ts_Boolean_Keyword,
		^ast.Ts_Null_Keyword,
		^ast.Ts_Undefined_Keyword,
		^ast.Ts_Never_Keyword,
		^ast.Ts_Any_Keyword,
		^ast.Ts_Template_Literal_Type:
		return true
	case ^ast.Ts_Literal_Type:
		if n != nil {
			#partial switch _ in n.literal {
			case ^ast.String_Literal, ^ast.Numeric_Literal, ^ast.BigInt_Literal, ^ast.Boolean_Literal, ^ast.Template_Literal, ^ast.Unary_Expr:
				return true
			}
		}
	case ^ast.Ts_Union_Type:
		if n != nil && len(n.types) > 0 {
			for sub in n.types {
				if !_is_trivially_valid_template_ast(sub, depth + 1) {
					return false
				}
			}
			return true
		}
	}
	return false
}

// Zero-alloc AST predicate: true iff `tn` contains a `^ast.Ts_Conditional_Type` anywhere inside.
@(private = "file", require_results)
_type_node_contains_conditional :: proc "contextless" (tn: ast.Ts_Type, depth: int = 0) -> bool {
	if tn == nil || depth >= 64 {
		return false
	}
	#partial switch n in tn {
	case ^ast.Ts_Conditional_Type:
		return true
	case ^ast.Ts_Parenthesized_Type:
		return n != nil && _type_node_contains_conditional(n.type_annotation, depth + 1)
	case ^ast.Ts_Array_Type:
		return n != nil && _type_node_contains_conditional(n.element_type, depth + 1)
	case ^ast.Ts_Type_Operator:
		return n != nil && _type_node_contains_conditional(n.type_annotation, depth + 1)
	case ^ast.Ts_Union_Type:
		if n != nil {
			for sub in n.types {
				if _type_node_contains_conditional(sub, depth + 1) {
					return true
				}
			}
		}
	case ^ast.Ts_Intersection_Type:
		if n != nil {
			for sub in n.types {
				if _type_node_contains_conditional(sub, depth + 1) {
					return true
				}
			}
		}
	case ^ast.Ts_Tuple_Type:
		if n != nil {
			for el in n.element_types {
				if _tuple_elem_contains_conditional(el, depth + 1) {
					return true
				}
			}
		}
	case ^ast.Ts_Named_Tuple_Member:
		return n != nil && _tuple_elem_contains_conditional(n.element_type, depth + 1)
	case ^ast.Ts_Type_Reference:
		if n != nil && n.type_arguments != nil {
			for arg in n.type_arguments.params {
				if _type_node_contains_conditional(arg, depth + 1) {
					return true
				}
			}
		}
	case ^ast.Ts_Type_Query:
		if n != nil && n.type_arguments != nil {
			for arg in n.type_arguments.params {
				if _type_node_contains_conditional(arg, depth + 1) {
					return true
				}
			}
		}
	case ^ast.Ts_Import_Type:
		if n != nil && n.type_arguments != nil {
			for arg in n.type_arguments.params {
				if _type_node_contains_conditional(arg, depth + 1) {
					return true
				}
			}
		}
	case ^ast.Ts_Indexed_Access_Type:
		return n != nil && (_type_node_contains_conditional(n.object_type, depth + 1) ||
			_type_node_contains_conditional(n.index_type, depth + 1))
	case ^ast.Ts_Template_Literal_Type:
		if n != nil {
			for sub in n.types {
				if _type_node_contains_conditional(sub, depth + 1) {
					return true
				}
			}
		}
	case ^ast.Ts_Mapped_Type:
		if n != nil {
			if n.type_parameter != nil && _type_node_contains_conditional(n.type_parameter.constraint, depth + 1) {
				return true
			}
			if _type_node_contains_conditional(n.name_type, depth + 1) {
				return true
			}
			return _type_node_contains_conditional(n.type_annotation, depth + 1)
		}
	case ^ast.Ts_Function_Type:
		if n != nil {
			return _fn_parts_contain_conditional(n.type_parameters, n.this_param, n.params, n.return_type, depth + 1)
		}
	case ^ast.Ts_Constructor_Type:
		if n != nil {
			return _fn_parts_contain_conditional(n.type_parameters, nil, n.params, n.return_type, depth + 1)
		}
	case ^ast.Ts_Type_Literal:
		if n != nil {
			for mem_sig in n.members {
				switch s in mem_sig {
				case ^ast.Ts_Property_Signature:
					if s != nil && _type_node_contains_conditional(s.type_annotation, depth + 1) {
						return true
					}
				case ^ast.Ts_Method_Signature:
					if s != nil && _fn_parts_contain_conditional(s.type_parameters, s.this_param, s.params, s.return_type, depth + 1) {
						return true
					}
				case ^ast.Ts_Call_Signature_Declaration:
					if s != nil && _fn_parts_contain_conditional(s.type_parameters, s.this_param, s.params, s.return_type, depth + 1) {
						return true
					}
				case ^ast.Ts_Construct_Signature_Declaration:
					if s != nil && _fn_parts_contain_conditional(s.type_parameters, nil, s.params, s.return_type, depth + 1) {
						return true
					}
				case ^ast.Ts_Index_Signature:
					if s != nil {
						for p in s.parameters {
							if p != nil && _type_node_contains_conditional(p.type_annotation, depth + 1) {
								return true
							}
						}
						if _type_node_contains_conditional(s.type_annotation, depth + 1) {
							return true
						}
					}
				}
			}
		}
	case ^ast.Ts_Infer_Type:
		return n != nil && n.type_parameter != nil && _type_node_contains_conditional(n.type_parameter.constraint, depth + 1)
	case ^ast.Ts_Type_Predicate:
		return n != nil && _type_node_contains_conditional(n.type_annotation, depth + 1)
	case ^ast.Jsdoc_Nullable_Type:
		return n != nil && _type_node_contains_conditional(n.type_annotation, depth + 1)
	case ^ast.Jsdoc_Non_Nullable_Type:
		return n != nil && _type_node_contains_conditional(n.type_annotation, depth + 1)
	}
	return false
}

@(private = "file", require_results)
_tuple_elem_contains_conditional :: proc "contextless" (el: ast.Ts_Tuple_Elem, depth: int) -> bool {
	if v, is_opt := el.(^ast.Ts_Optional_Type); is_opt {
		return v != nil && _type_node_contains_conditional(v.type_annotation, depth + 1)
	}
	if v, is_rest := el.(^ast.Ts_Rest_Type); is_rest {
		return v != nil && _type_node_contains_conditional(v.type_annotation, depth + 1)
	}
	if named, is_named := el.(^ast.Ts_Named_Tuple_Member); is_named {
		return named != nil && _tuple_elem_contains_conditional(named.element_type, depth + 1)
	}
	if ty, ok := ast.ts_tuple_elem_as_type(el); ok {
		return _type_node_contains_conditional(ty, depth + 1)
	}
	return false
}

@(private = "file", require_results)
_fn_parts_contain_conditional :: proc "contextless" (
	tparams: ^ast.Ts_Type_Parameter_Declaration,
	this_param: ^ast.Ts_This_Parameter,
	params: ^ast.Formal_Parameters,
	return_type: ast.Ts_Type,
	depth: int,
) -> bool {
	if tparams != nil {
		for &tp in tparams.params {
			if _type_node_contains_conditional(tp.constraint, depth) ||
				_type_node_contains_conditional(tp.default_type, depth) {
				return true
			}
		}
	}
	if this_param != nil && _type_node_contains_conditional(this_param.type_annotation, depth) {
		return true
	}
	if params != nil {
		for &p in params.items {
			if _type_node_contains_conditional(p.type_annotation, depth) {
				return true
			}
		}
		if params.rest != nil && _type_node_contains_conditional(params.rest.type_annotation, depth) {
			return true
		}
	}
	return _type_node_contains_conditional(return_type, depth)
}

// Non-instantiating checker for AST nodes inside conditional `true_type` / `false_type` branches.
// Checks type-argument arity & constraints, intrinsic string mappings, template literal placeholders,
// and indexed accesses WITHOUT instantiating outer generic aliases or evaluating string/template transforms!
@(private = "file")
_check_branch_type_node :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	tn: ast.Ts_Type,
	depth: int = 0,
) {
	if c == nil || c.diags == nil || tn == nil || c.oom || c.file_aborted || c.store.budget_exceeded || depth >= MAX_EVAL_DEPTH {
		return
	}
	#partial switch n in tn {
	case ^ast.Ts_Conditional_Type:
		_check_conditional_type_node(c, file_id, n, in_branch = true, depth = depth + 1)

	case ^ast.Ts_Type_Reference:
		_check_branch_type_ref(c, file_id, n, depth + 1)

	case ^ast.Ts_Template_Literal_Type:
		if n != nil {
			for sub in n.types {
				if c.oom || c.file_aborted || c.store.budget_exceeded {
					return
				}
				_check_branch_type_node(c, file_id, sub, depth + 1)
				if _is_trivially_valid_template_ast(sub) {
					continue
				}
				saved_diags := c.diags
				c.diags = nil
				sub_t := get_type_from_type_node(c, file_id, sub)
				c.diags = saved_diags
				_check_template_literal_placeholder(c, file_id, ast.ts_type_span(sub), sub_t)
			}
		}

	case ^ast.Ts_Mapped_Type:
		_check_branch_mapped_type(c, file_id, n, in_branch = true, depth = depth + 1)

	case ^ast.Ts_Indexed_Access_Type:
		if n != nil {
			_check_branch_type_node(c, file_id, n.object_type, depth + 1)
			_check_branch_type_node(c, file_id, n.index_type, depth + 1)
			if c.oom || c.file_aborted || c.store.budget_exceeded {
				return
			}
			saved_diags := c.diags
			c.diags = nil
			obj_t := get_type_from_type_node(c, file_id, n.object_type)
			idx_t := get_type_from_type_node(c, file_id, n.index_type)
			c.diags = saved_diags
			_validate_indexed_access_type(c, file_id, ast.ts_type_span(n.index_type), obj_t, idx_t)
		}

	case ^ast.Ts_Function_Type:
		if n != nil {
			_check_branch_fn_parts(c, file_id, n.type_parameters, n.this_param, n.params, n.return_type, in_branch = true, depth = depth + 1)
		}

	case ^ast.Ts_Constructor_Type:
		if n != nil {
			_check_branch_fn_parts(c, file_id, n.type_parameters, nil, n.params, n.return_type, in_branch = true, depth = depth + 1)
		}

	case ^ast.Ts_Type_Literal:
		if n != nil {
			_check_branch_type_literal(c, file_id, n, in_branch = true, depth = depth + 1)
		}

	case ^ast.Ts_Parenthesized_Type:
		if n != nil {
			_check_branch_type_node(c, file_id, n.type_annotation, depth + 1)
		}

	case ^ast.Ts_Array_Type:
		if n != nil {
			_check_branch_type_node(c, file_id, n.element_type, depth + 1)
		}

	case ^ast.Ts_Type_Operator:
		if n != nil {
			_check_branch_type_node(c, file_id, n.type_annotation, depth + 1)
		}

	case ^ast.Ts_Union_Type:
		if n != nil {
			for sub in n.types {
				if c.oom || c.file_aborted || c.store.budget_exceeded {
					return
				}
				_check_branch_type_node(c, file_id, sub, depth + 1)
			}
		}

	case ^ast.Ts_Intersection_Type:
		if n != nil {
			for sub in n.types {
				if c.oom || c.file_aborted || c.store.budget_exceeded {
					return
				}
				_check_branch_type_node(c, file_id, sub, depth + 1)
			}
		}

	case ^ast.Ts_Tuple_Type:
		if n != nil {
			for el in n.element_types {
				if c.oom || c.file_aborted || c.store.budget_exceeded {
					return
				}
				_check_branch_tuple_elem(c, file_id, el, in_branch = true, depth = depth + 1)
			}
		}

	case ^ast.Ts_Named_Tuple_Member:
		if n != nil {
			_check_branch_tuple_elem(c, file_id, n.element_type, in_branch = true, depth = depth + 1)
		}

	case ^ast.Ts_Type_Query:
		if n != nil && n.type_arguments != nil {
			for arg in n.type_arguments.params {
				if c.oom || c.file_aborted || c.store.budget_exceeded {
					return
				}
				_check_branch_type_node(c, file_id, arg, depth + 1)
			}
		}

	case ^ast.Ts_Import_Type:
		if n != nil && n.type_arguments != nil {
			for arg in n.type_arguments.params {
				if c.oom || c.file_aborted || c.store.budget_exceeded {
					return
				}
				_check_branch_type_node(c, file_id, arg, depth + 1)
			}
		}

	case ^ast.Ts_Infer_Type:
		if n != nil && n.type_parameter != nil && n.type_parameter.constraint != nil {
			_check_branch_type_node(c, file_id, n.type_parameter.constraint, depth + 1)
		}

	case ^ast.Ts_Type_Predicate:
		if n != nil && n.type_annotation != nil {
			_check_branch_type_node(c, file_id, n.type_annotation, depth + 1)
		}

	case ^ast.Jsdoc_Nullable_Type:
		if n != nil {
			_check_branch_type_node(c, file_id, n.type_annotation, depth + 1)
		}

	case ^ast.Jsdoc_Non_Nullable_Type:
		if n != nil {
			_check_branch_type_node(c, file_id, n.type_annotation, depth + 1)
		}
	}
}

@(private = "file")
_check_branch_tuple_elem :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	el: ast.Ts_Tuple_Elem,
	in_branch: bool,
	depth: int = 0,
) {
	if c.oom || c.file_aborted || c.store.budget_exceeded || depth >= MAX_EVAL_DEPTH {
		return
	}
	if v, is_opt := el.(^ast.Ts_Optional_Type); is_opt {
		if v != nil {
			if in_branch {
				_check_branch_type_node(c, file_id, v.type_annotation, depth + 1)
			} else {
				_check_deferred_conditional_branches(c, file_id, v.type_annotation, depth + 1)
			}
		}
		return
	}
	if v, is_rest := el.(^ast.Ts_Rest_Type); is_rest {
		if v != nil {
			if in_branch {
				_check_branch_type_node(c, file_id, v.type_annotation, depth + 1)
			} else {
				_check_deferred_conditional_branches(c, file_id, v.type_annotation, depth + 1)
			}
		}
		return
	}
	if named, is_named := el.(^ast.Ts_Named_Tuple_Member); is_named {
		if named != nil {
			_check_branch_tuple_elem(c, file_id, named.element_type, in_branch, depth + 1)
		}
		return
	}
	if ty, ok := ast.ts_tuple_elem_as_type(el); ok {
		if in_branch {
			_check_branch_type_node(c, file_id, ty, depth + 1)
		} else {
			_check_deferred_conditional_branches(c, file_id, ty, depth + 1)
		}
	}
}

@(private = "file")
_check_branch_fn_parts :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	tparams: ^ast.Ts_Type_Parameter_Declaration,
	this_param: ^ast.Ts_This_Parameter,
	params: ^ast.Formal_Parameters,
	return_type: ast.Ts_Type,
	in_branch: bool,
	depth: int = 0,
) {
	if c.oom || c.file_aborted || c.store.budget_exceeded || depth >= MAX_EVAL_DEPTH {
		return
	}
	if tparams != nil {
		for &tp in tparams.params {
			if c.oom || c.file_aborted || c.store.budget_exceeded {
				return
			}
			if tp.constraint != nil {
				if in_branch {
					_check_branch_type_node(c, file_id, tp.constraint, depth + 1)
				} else {
					_check_deferred_conditional_branches(c, file_id, tp.constraint, depth + 1)
				}
			}
			if tp.default_type != nil {
				if in_branch {
					_check_branch_type_node(c, file_id, tp.default_type, depth + 1)
				} else {
					_check_deferred_conditional_branches(c, file_id, tp.default_type, depth + 1)
				}
			}
		}
	}
	if this_param != nil || params != nil {
		saved_contra := c.cond_flow_contravariant
		c.cond_flow_contravariant = !saved_contra
		defer c.cond_flow_contravariant = saved_contra
		if this_param != nil && this_param.type_annotation != nil {
			if in_branch {
				_check_branch_type_node(c, file_id, this_param.type_annotation, depth + 1)
			} else {
				_check_deferred_conditional_branches(c, file_id, this_param.type_annotation, depth + 1)
			}
		}
		if params != nil {
			for &p in params.items {
				if c.oom || c.file_aborted || c.store.budget_exceeded {
					return
				}
				if p.type_annotation != nil {
					if in_branch {
						_check_branch_type_node(c, file_id, p.type_annotation, depth + 1)
					} else {
						_check_deferred_conditional_branches(c, file_id, p.type_annotation, depth + 1)
					}
				}
			}
			if params.rest != nil && params.rest.type_annotation != nil {
				if in_branch {
					_check_branch_type_node(c, file_id, params.rest.type_annotation, depth + 1)
				} else {
					_check_deferred_conditional_branches(c, file_id, params.rest.type_annotation, depth + 1)
				}
			}
		}
	}
	if return_type != nil {
		if in_branch {
			_check_branch_type_node(c, file_id, return_type, depth + 1)
		} else {
			_check_deferred_conditional_branches(c, file_id, return_type, depth + 1)
		}
	}
}

@(private = "file")
_check_branch_type_literal :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	n: ^ast.Ts_Type_Literal,
	in_branch: bool,
	depth: int = 0,
) {
	if c.oom || c.file_aborted || c.store.budget_exceeded || depth >= MAX_EVAL_DEPTH {
		return
	}
	for mem_sig in n.members {
		if c.oom || c.file_aborted || c.store.budget_exceeded {
			return
		}
		switch s in mem_sig {
		case ^ast.Ts_Property_Signature:
			if s != nil && s.type_annotation != nil {
				if in_branch {
					_check_branch_type_node(c, file_id, s.type_annotation, depth + 1)
				} else {
					_check_deferred_conditional_branches(c, file_id, s.type_annotation, depth + 1)
				}
			}
		case ^ast.Ts_Method_Signature:
			if s != nil {
				_check_branch_fn_parts(c, file_id, s.type_parameters, s.this_param, s.params, s.return_type, in_branch, depth + 1)
			}
		case ^ast.Ts_Call_Signature_Declaration:
			if s != nil {
				_check_branch_fn_parts(c, file_id, s.type_parameters, s.this_param, s.params, s.return_type, in_branch, depth + 1)
			}
		case ^ast.Ts_Construct_Signature_Declaration:
			if s != nil {
				_check_branch_fn_parts(c, file_id, s.type_parameters, nil, s.params, s.return_type, in_branch, depth + 1)
			}
		case ^ast.Ts_Index_Signature:
			if s != nil {
				for p in s.parameters {
					if p != nil && p.type_annotation != nil {
						if in_branch {
							_check_branch_type_node(c, file_id, p.type_annotation, depth + 1)
						} else {
							_check_deferred_conditional_branches(c, file_id, p.type_annotation, depth + 1)
						}
					}
				}
				if s.type_annotation != nil {
					if in_branch {
						_check_branch_type_node(c, file_id, s.type_annotation, depth + 1)
					} else {
						_check_deferred_conditional_branches(c, file_id, s.type_annotation, depth + 1)
					}
				}
			}
		}
	}
}

@(private = "file")
_check_branch_mapped_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	n: ^ast.Ts_Mapped_Type,
	in_branch: bool,
	depth: int = 0,
) {
	if n == nil || c.oom || c.file_aborted || c.store.budget_exceeded || depth >= MAX_EVAL_DEPTH {
		return
	}
	if n.type_parameter != nil && n.type_parameter.constraint != nil {
		if in_branch {
			_check_branch_type_node(c, file_id, n.type_parameter.constraint, depth + 1)
		} else {
			_check_deferred_conditional_branches(c, file_id, n.type_parameter.constraint, depth + 1)
		}
	}
	if n.name_type != nil {
		if in_branch {
			_check_branch_type_node(c, file_id, n.name_type, depth + 1)
		} else {
			_check_deferred_conditional_branches(c, file_id, n.name_type, depth + 1)
		}
	}
	if n.type_annotation == nil {
		return
	}
	// Outside a conditional branch, skip all type-store work if `type_annotation` contains no conditional.
	if !in_branch && !_type_node_contains_conditional(n.type_annotation) {
		return
	}

	// Tighten local mapped key `K` inside `type_annotation` via a scoped `Cond_Flow_Entry`
	// (`Substitution(K, new_con)`) — NEVER mutating `Type_Param_Data.constraint` in place!
	pushed_flow := false
	saved_active := c.cond_flow_active_len
	defer if pushed_flow {
		_ = pop(&c.cond_flow_substs)
		c.cond_flow_active_len = saved_active
	}
	if n.type_parameter != nil && n.type_parameter.constraint != nil {
		saved_d := c.diags
		c.diags = nil
		tp_id := _get_or_make_type_param(c, file_id, n.type_parameter)
		c.diags = saved_d
		if tpd := ct.store_type_param(&c.store, tp_id); tpd != nil {
			orig_con := tpd.constraint
			new_con := orig_con

			if in_branch && c.cond_flow_active_len > 0 {
				saved_d2 := c.diags
				c.diags = nil
				flow_con := get_type_from_type_node(c, file_id, n.type_parameter.constraint)
				c.diags = saved_d2
				if flow_con != ct.TYPE_NONE && flow_con != ct.TYPE_ERROR {
					new_con = flow_con
				}
			}

			if n.name_type == nil {
				if op, is_op := _unwrap_paren_type_ast_tn(n.type_parameter.constraint).(^ast.Ts_Type_Operator); is_op && op != nil && op.op == .Keyof {
					saved_d3 := c.diags
					c.diags = nil
					hom_src := get_type_from_type_node(c, file_id, op.type_annotation)
					c.diags = saved_d3
					if hom_src != ct.TYPE_NONE {
						hk := ct.store_kind(&c.store, hom_src)
						src_con := ct.TYPE_NONE
						if hk == .Type_Parameter {
							src_con = get_type_param_constraint(c, hom_src)
						} else if hk == .Substitution {
							src_con = get_base_constraint_type(c, hom_src)
						}
						if src_con != ct.TYPE_NONE && _is_all_array_or_tuple_type(c, src_con, 0) {
							num_str := _make_numeric_string_template_type(c)
							arr_keys, _ := ct.make_union2(&c.store, ct.TYPE_NUMBER, num_str)
							if new_con != ct.TYPE_NONE {
								new_con, _ = ct.make_intersection2(&c.store, new_con, arr_keys)
							} else {
								new_con = arr_keys
							}
						}
					}
				}
			}

			if new_con != orig_con && new_con != ct.TYPE_NONE {
				entry := Cond_Flow_Entry{
					file_id      = file_id,
					check_kind   = .Type_Parameter,
					check_type   = tp_id,
					check_done   = true,
					extends_type = new_con,
					extends_done = true,
				}
				if _, a_err := append(&c.cond_flow_substs, entry); a_err == nil {
					c.cond_flow_active_len = len(c.cond_flow_substs)
					pushed_flow = true
				}
			}
		}
	}

	if in_branch {
		_check_branch_type_node(c, file_id, n.type_annotation, depth + 1)
	} else {
		_check_deferred_conditional_branches(c, file_id, n.type_annotation, depth + 1)
	}
}

@(private = "file")
_check_branch_type_ref :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	ref: ^ast.Ts_Type_Reference,
	depth: int = 0,
) {
	if ref == nil || c.oom || c.file_aborted || c.store.budget_exceeded || depth >= MAX_EVAL_DEPTH {
		return
	}
	// Recursively check all type arguments first (bottom-up).
	if ref.type_arguments != nil {
		for arg in ref.type_arguments.params {
			if c.oom || c.file_aborted || c.store.budget_exceeded {
				return
			}
			_check_branch_type_node(c, file_id, arg, depth + 1)
		}
	}

	sym_id, found := _resolve_type_name(c, file_id, ref.id, ast.ts_type_ref_name(ref))
	if !found || sym_id == binder.SYMBOL_ID_NONE {
		if ref.qualified == nil {
			if atom, a_ok := lookup_pb_atom(c, ref.ident.name); a_ok {
				val_sym := binder.resolve_name(c.pb, file_id, ref.id, atom, binder.SYMBOL_VALUE_MASK)
				if val_sym != binder.SYMBOL_ID_NONE {
					emit_diag(c, file_id, ref.span, diag.DIAG_T_VALUE_ONLY_TYPE, "value_used_as_type", "type", ref.ident.name)
					return
				}
			}
			emit_diag(c, file_id, ref.span, diag.DIAG_T_CANNOT_FIND_NAME, "cannot_find_type", "type name", ref.ident.name)
		} else {
			emit_diag(c, file_id, ref.span, diag.DIAG_T_CANNOT_FIND_NAME, "cannot_find_type", "type name", "")
		}
		return
	}

	sym_id = _resolve_type_alias_target(c, sym_id)
	sym := binder.get_symbol(c.pb, sym_id)
	if sym == nil {
		return
	}

	if (.Alias not_in sym.flags) &&
	   (sym.flags & binder.SYMBOL_TYPE_MASK) == {} &&
	   (sym.flags & binder.SYMBOL_VALUE_MASK) != {} {
		name_str := ref.ident.name if ref.qualified == nil else (ref.qualified.right.name if ref.qualified.right != nil else "")
		emit_diag(c, file_id, ref.span, diag.DIAG_T_VALUE_ONLY_TYPE, "value_used_as_type", "type", name_str)
		return
	}

	// Intrinsic string-mapping / NoInfer / BuiltinIteratorReturn aliases: check arity & `arg <: string` WITHOUT calling `_eval_string_mapping`!
	if .Type_Alias in sym.flags && _is_intrinsic_type_alias(c, sym) {
		if sym.name == c.atom_builtin_iterator_return {
			if ref.type_arguments != nil && len(ref.type_arguments.params) > 0 {
				emit_diag(c, file_id, ref.span, diag.DIAG_T_TYPE_ARG_COUNT, "type_not_generic", "0 type arguments", "")
			}
			return
		}
		if ref.type_arguments == nil || len(ref.type_arguments.params) != 1 {
			emit_diag(c, file_id, ref.span, diag.DIAG_T_TYPE_ARG_COUNT, "type_arg_count_mismatch")
			return
		}
		if sym.name == c.atom_uppercase || sym.name == c.atom_lowercase ||
			sym.name == c.atom_capitalize || sym.name == c.atom_uncapitalize {
			arg_node := ref.type_arguments.params[0]
			if _is_trivially_string_ast(arg_node) {
				return
			}
			saved_diags := c.diags
			c.diags = nil
			arg0 := get_type_from_type_node(c, file_id, arg_node)
			c.diags = saved_diags
			if unwrapped := _unwrap_paren_type_ast_tn(arg_node); unwrapped != nil {
				if inf, is_inf := unwrapped.(^ast.Ts_Infer_Type); is_inf && inf != nil && inf.type_parameter != nil && inf.type_parameter.constraint == nil {
					if tp := ct.store_type_param(&c.store, arg0); tp != nil {
						if tp.constraint == ct.TYPE_NONE {
							tp.constraint = ct.TYPE_STRING
						} else if tp.constraint != ct.TYPE_STRING {
							narrowed, _ := ct.make_intersection2(&c.store, tp.constraint, ct.TYPE_STRING)
							if tp2 := ct.store_type_param(&c.store, arg0); tp2 != nil {
								tp2.constraint = narrowed
							}
						}
					}
					return
				}
			}
			_check_string_mapping_arg_constraint(c, file_id, ast.ts_type_span(arg_node), arg0)
		}
		return
	}

	// Generic or non-generic Type Alias: validate arity & constraints WITHOUT calling `_instantiate_type_alias_body`!
	if .Type_Alias in sym.flags {
		decl_node, decl_file := _find_type_alias_decl(c, sym)
		if decl_node == nil {
			return
		}
		if decl_node.type_parameters == nil || len(decl_node.type_parameters.params) == 0 {
			if ref.type_arguments != nil && len(ref.type_arguments.params) > 0 {
				emit_diag(c, file_id, ref.span, diag.DIAG_T_TYPE_ARG_COUNT, "type_not_generic")
			}
			return
		}
		tp_stack: [8]ct.Type_Id = ---
		tparams: []ct.Type_Id
		tp_heap: bool
		{
			saved_diags := c.diags
			saved_active := c.cond_flow_active_len
			saved_contra := c.cond_flow_contravariant
			c.diags = nil
			c.cond_flow_active_len = 0
			c.cond_flow_contravariant = false
			defer {
				c.diags = saved_diags
				c.cond_flow_active_len = saved_active
				c.cond_flow_contravariant = saved_contra
			}
			tparams, tp_heap = _resolve_type_param_list_buf(c, decl_file, decl_node.type_parameters, tp_stack[:])
		}
		defer if tp_heap {
			delete(tparams, c.heap_alloc)
		}
		_check_branch_type_arg_constraints(c, file_id, ref.span, tparams, ref.type_arguments)
		return
	}

	// Generic or non-generic Interface / Class / Type Parameter / Enum:
	if (.Interface in sym.flags) || (.Class in sym.flags) {
		saved_diags := c.diags
		c.diags = nil
		base_type := get_declared_type_of_symbol(c, sym_id)
		c.diags = saved_diags
		if base_type == ct.TYPE_NONE || base_type == ct.TYPE_ERROR {
			return
		}
		base_obj := ct.store_object(&c.store, base_type)
		base_tparams := ct.object_type_params(&c.store, base_obj)
		if base_obj != nil && len(base_tparams) > 0 {
			tp_stack: [8]ct.Type_Id = ---
			tparams, tp_heap := _stack_or_heap_copy(base_tparams, tp_stack[:], c.heap_alloc)
			defer if tp_heap {
				delete(tparams, c.heap_alloc)
			}
			_check_branch_type_arg_constraints(c, file_id, ref.span, tparams, ref.type_arguments)
			return
		}
	}

	if ref.type_arguments != nil && len(ref.type_arguments.params) > 0 {
		emit_diag(c, file_id, ref.span, diag.DIAG_T_TYPE_ARG_COUNT, "type_not_generic", "0 type arguments", "")
	}
}

@(private = "file")
_check_branch_type_arg_constraints :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	span: sp.Span,
	tparams: []ct.Type_Id,
	ta_node: ^ast.Ts_Type_Parameter_Instantiation,
) {
	if c == nil || c.oom || c.file_aborted || c.store.budget_exceeded {
		return
	}
	provided := len(ta_node.params) if ta_node != nil else 0
	min_required := 0
	for tp_id in tparams {
		tp := ct.store_type_param(&c.store, tp_id)
		if tp == nil || (tp.default_type == ct.TYPE_NONE && !tp.has_default) {
			min_required += 1
		}
	}
	if provided < min_required || provided > len(tparams) {
		emit_diag(c, file_id, span, diag.DIAG_T_TYPE_ARG_COUNT, "type_arg_count_mismatch", "valid type argument count", "")
		return
	}

	// Fast exit: if NO provided type parameter has a non-trivial constraint -> 0 evals, 0 instantiations!
	any_con := false
	any_dep_con := false
	for i in 0 ..< provided {
		raw_con := get_type_param_constraint(c, tparams[i])
		if raw_con != ct.TYPE_NONE && raw_con != ct.TYPE_ANY && raw_con != ct.TYPE_UNKNOWN {
			any_con = true
			if could_contain_type_variables(c, raw_con) {
				any_dep_con = true
			}
		}
	}
	if !any_con {
		return
	}

	// Independent constraints fast path: evaluate ONLY the constrained arguments!
	if !any_dep_con {
		for i in 0 ..< provided {
			if c.oom || c.file_aborted || c.store.budget_exceeded {
				return
			}
			raw_con := get_type_param_constraint(c, tparams[i])
			if raw_con == ct.TYPE_NONE || raw_con == ct.TYPE_ANY || raw_con == ct.TYPE_UNKNOWN {
				continue
			}
			arg_node := ta_node.params[i]
			arg_t: ct.Type_Id
			{
				saved_diags := c.diags
				c.diags = nil
				defer c.diags = saved_diags
				arg_t = get_type_from_type_node(c, file_id, arg_node)
			}
			if arg_t == ct.TYPE_ERROR || arg_t == ct.TYPE_ANY {
				continue
			}
			if infer_n, is_infer := _unwrap_paren_type_ast_tn(arg_node).(^ast.Ts_Infer_Type); is_infer {
				has_explicit_con := infer_n != nil && infer_n.type_parameter != nil && infer_n.type_parameter.constraint != nil
				if !has_explicit_con {
					if infer_tp := ct.store_type_param(&c.store, arg_t); infer_tp != nil && raw_con != arg_t {
						if infer_tp.constraint == ct.TYPE_NONE {
							infer_tp.constraint = raw_con
						} else if infer_tp.constraint != raw_con {
							narrowed, _ := ct.make_intersection2(&c.store, infer_tp.constraint, raw_con)
							if infer_tp2 := ct.store_type_param(&c.store, arg_t); infer_tp2 != nil {
								infer_tp2.constraint = narrowed
							}
						}
					}
					continue
				}
			}
			check_con := get_type_with_this_argument(c, raw_con, arg_t)
			if !is_type_assignable_to(c, arg_t, check_con) {
				emit_assign_error(c, file_id, ast.ts_type_span(arg_node), diag.DIAG_T_TYPE_ARG_CONSTRAINT, arg_t, check_con, "type_arg_constraint")
			}
		}
		return
	}

	// Dependent constraints (e.g. `K extends keyof T`): evaluate ONLY args & defaults referenced by constraints.
	args_stack: [8]ct.Type_Id = ---
	args, args_heap := _stack_or_heap_alloc(ct.Type_Id, args_stack[:], len(tparams), c.heap_alloc)
	if len(args) != len(tparams) {
		return
	}
	defer if args_heap {
		delete(args, c.heap_alloc)
	}

	// Compute needed parameter bitmask in a single pass over constrained parameters (O(1) bit ops for <= 64 params).
	needed_mask: u64 = 0
	all_needed := len(tparams) > 64
	if !all_needed {
		for i in 0 ..< provided {
			rc := get_type_param_constraint(c, tparams[i])
			if rc != ct.TYPE_NONE && rc != ct.TYPE_ANY && rc != ct.TYPE_UNKNOWN {
				needed_mask |= u64(1) << u64(i)
				if could_contain_type_variables(c, rc) {
					needed_mask |= _collect_mentioned_tparam_mask_tn(c, rc, tparams, 0)
				}
			}
		}
	}
	need_defaults := provided < len(tparams) && (all_needed || (needed_mask & ~((u64(1) << u64(provided)) - 1)) != 0)

	hits_before := c.instantiation_limit_hits
	aborted := false
	{
		saved_diags := c.diags
		c.diags = nil
		defer c.diags = saved_diags
		for j in 0 ..< provided {
			if _should_abort_instantiation(c, hits_before) {
				aborted = true
				break
			}
			if !all_needed && !need_defaults && (needed_mask & (u64(1) << u64(j))) == 0 {
				args[j] = tparams[j]
				continue
			}
			args[j] = get_type_from_type_node(c, file_id, ta_node.params[j])
		}
		if !aborted {
			if need_defaults {
				for i in provided ..< len(tparams) {
					tp := ct.store_type_param(&c.store, tparams[i])
					def_t := tp.default_type if tp != nil else ct.TYPE_ANY
					if i > 0 && def_t != ct.TYPE_NONE {
						dm, _ := ct.make_array_mapper(&c.store, tparams[:i], args[:i])
						def_t = instantiate_type(c, def_t, dm)
					}
					args[i] = def_t
				}
			} else {
				for i in provided ..< len(tparams) {
					args[i] = tparams[i]
				}
			}
		}
	}
	if aborted {
		return
	}

	mapper, _ := ct.make_array_mapper(&c.store, tparams, args)
	for i in 0 ..< provided {
		raw_con := get_type_param_constraint(c, tparams[i])
		if raw_con == ct.TYPE_NONE || raw_con == ct.TYPE_ANY || raw_con == ct.TYPE_UNKNOWN ||
			args[i] == ct.TYPE_ERROR || args[i] == ct.TYPE_ANY {
			continue
		}
		inst_con := instantiate_type(c, raw_con, mapper)
		arg_node := ta_node.params[i]
		if infer_n, is_infer := _unwrap_paren_type_ast_tn(arg_node).(^ast.Ts_Infer_Type); is_infer {
			has_explicit_con := infer_n != nil && infer_n.type_parameter != nil && infer_n.type_parameter.constraint != nil
			if !has_explicit_con {
				if infer_tp := ct.store_type_param(&c.store, args[i]); infer_tp != nil &&
					inst_con != ct.TYPE_NONE && inst_con != args[i] &&
					!_constraint_mentions_any_infer_arg(c, inst_con, ta_node, args) {
					if infer_tp.constraint == ct.TYPE_NONE {
						infer_tp.constraint = inst_con
					} else if infer_tp.constraint != inst_con {
						narrowed, _ := ct.make_intersection2(&c.store, infer_tp.constraint, inst_con)
						if infer_tp2 := ct.store_type_param(&c.store, args[i]); infer_tp2 != nil {
							infer_tp2.constraint = narrowed
						}
					}
				}
				continue
			}
		}
		check_con := get_type_with_this_argument(c, inst_con, args[i])
		if !is_type_assignable_to(c, args[i], check_con) {
			emit_assign_error(c, file_id, ast.ts_type_span(arg_node), diag.DIAG_T_TYPE_ARG_CONSTRAINT, args[i], check_con, "type_arg_constraint")
		}
	}
}

@(private = "file", require_results)
_constraint_mentions_any_infer_arg :: proc(
	c: ^Checker,
	con: ct.Type_Id,
	ta_node: ^ast.Ts_Type_Parameter_Instantiation,
	args: []ct.Type_Id,
) -> bool {
	if ta_node == nil || con == ct.TYPE_NONE || len(ta_node.params) == 0 {
		return false
	}
	inf_stack: [16]ct.Type_Id = ---
	inf_buf, inf_heap := _stack_or_heap_alloc(ct.Type_Id, inf_stack[:], len(ta_node.params), c.heap_alloc)
	defer if inf_heap {
		delete(inf_buf, c.heap_alloc)
	}
	if len(inf_buf) != len(ta_node.params) {
		return false
	}
	inf_n := 0
	for p, idx in ta_node.params {
		if idx >= len(args) {
			break
		}
		if _, is_inf := _unwrap_paren_type_ast_tn(p).(^ast.Ts_Infer_Type); is_inf {
			inf_buf[inf_n] = args[idx]
			inf_n += 1
		}
	}
	if inf_n == 0 {
		return false
	}
	return _type_mentions_any_in_slice_tn(c, con, inf_buf[:inf_n], 0)
}

@(private = "file", require_results)
_collect_mentioned_tparam_mask_tn :: proc(c: ^Checker, id: ct.Type_Id, targets: []ct.Type_Id, depth: int) -> u64 {
	if id == ct.TYPE_NONE || depth >= 10 {
		return 0
	}
	mask: u64 = 0
	for t, idx in targets {
		if id == t {
			return u64(1) << u64(idx)
		}
	}
	#partial switch ct.store_kind(&c.store, id) {
	case .Union:
		if u := ct.store_union(&c.store, id); u != nil {
			for m in u.types {
				mask |= _collect_mentioned_tparam_mask_tn(c, m, targets, depth + 1)
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, id); inter != nil {
			for m in inter.types {
				mask |= _collect_mentioned_tparam_mask_tn(c, m, targets, depth + 1)
			}
		}
	case .Tuple:
		if tup := ct.store_tuple(&c.store, id); tup != nil {
			for el in tup.elem_types {
				mask |= _collect_mentioned_tparam_mask_tn(c, el, targets, depth + 1)
			}
		}
	case .Object:
		if obj := ct.store_object(&c.store, id); obj != nil {
			for a in ct.object_type_args(&c.store, obj) {
				mask |= _collect_mentioned_tparam_mask_tn(c, a, targets, depth + 1)
			}
		}
	case .Index:
		if ix := ct.store_index_type(&c.store, id); ix != nil {
			mask |= _collect_mentioned_tparam_mask_tn(c, ix.target, targets, depth + 1)
		}
	case .Indexed_Access:
		if ia := ct.store_indexed_access(&c.store, id); ia != nil {
			mask |= _collect_mentioned_tparam_mask_tn(c, ia.object_type, targets, depth + 1)
			mask |= _collect_mentioned_tparam_mask_tn(c, ia.index_type, targets, depth + 1)
		}
	case .Template_Literal:
		if tpl := ct.store_template_literal(&c.store, id); tpl != nil {
			for t in tpl.types {
				mask |= _collect_mentioned_tparam_mask_tn(c, t, targets, depth + 1)
			}
		}
	case .String_Mapping:
		if sm := ct.store_string_mapping(&c.store, id); sm != nil {
			mask |= _collect_mentioned_tparam_mask_tn(c, sm.target, targets, depth + 1)
		}
	case .Substitution:
		if sub := ct.store_substitution(&c.store, id); sub != nil {
			mask |= _collect_mentioned_tparam_mask_tn(c, sub.base_type, targets, depth + 1)
			mask |= _collect_mentioned_tparam_mask_tn(c, sub.constraint, targets, depth + 1)
		}
	case .Mapped:
		if md := ct.store_mapped(&c.store, id); md != nil {
			mask |= _collect_mentioned_tparam_mask_tn(c, md.constraint_type, targets, depth + 1)
			mask |= _collect_mentioned_tparam_mask_tn(c, md.template_type, targets, depth + 1)
		}
	case .Conditional:
		if cd := ct.store_conditional(&c.store, id); cd != nil {
			mask |= _collect_mentioned_tparam_mask_tn(c, cd.check_type, targets, depth + 1)
			mask |= _collect_mentioned_tparam_mask_tn(c, cd.extends_type, targets, depth + 1)
		}
	}
	return mask
}

@(private = "file", require_results)
_type_mentions_any_in_slice_tn :: proc(c: ^Checker, id: ct.Type_Id, targets: []ct.Type_Id, depth: int) -> bool {
	if id == ct.TYPE_NONE || depth >= 10 {
		return false
	}
	for t in targets {
		if id == t {
			return true
		}
	}
	#partial switch ct.store_kind(&c.store, id) {
	case .Union:
		if u := ct.store_union(&c.store, id); u != nil {
			for m in u.types {
				if _type_mentions_any_in_slice_tn(c, m, targets, depth + 1) {
					return true
				}
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, id); inter != nil {
			for m in inter.types {
				if _type_mentions_any_in_slice_tn(c, m, targets, depth + 1) {
					return true
				}
			}
		}
	case .Tuple:
		if tup := ct.store_tuple(&c.store, id); tup != nil {
			for el in tup.elem_types {
				if _type_mentions_any_in_slice_tn(c, el, targets, depth + 1) {
					return true
				}
			}
		}
	case .Object:
		if obj := ct.store_object(&c.store, id); obj != nil {
			for a in ct.object_type_args(&c.store, obj) {
				if _type_mentions_any_in_slice_tn(c, a, targets, depth + 1) {
					return true
				}
			}
		}
	case .Index:
		if ix := ct.store_index_type(&c.store, id); ix != nil {
			return _type_mentions_any_in_slice_tn(c, ix.target, targets, depth + 1)
		}
	case .Indexed_Access:
		if ia := ct.store_indexed_access(&c.store, id); ia != nil {
			return _type_mentions_any_in_slice_tn(c, ia.object_type, targets, depth + 1) ||
				_type_mentions_any_in_slice_tn(c, ia.index_type, targets, depth + 1)
		}
	case .Template_Literal:
		if tpl := ct.store_template_literal(&c.store, id); tpl != nil {
			for t in tpl.types {
				if _type_mentions_any_in_slice_tn(c, t, targets, depth + 1) {
					return true
				}
			}
		}
	case .String_Mapping:
		if sm := ct.store_string_mapping(&c.store, id); sm != nil {
			return _type_mentions_any_in_slice_tn(c, sm.target, targets, depth + 1)
		}
	case .Substitution:
		if sub := ct.store_substitution(&c.store, id); sub != nil {
			return _type_mentions_any_in_slice_tn(c, sub.base_type, targets, depth + 1) ||
				_type_mentions_any_in_slice_tn(c, sub.constraint, targets, depth + 1)
		}
	case .Mapped:
		if md := ct.store_mapped(&c.store, id); md != nil {
			return _type_mentions_any_in_slice_tn(c, md.constraint_type, targets, depth + 1) ||
				_type_mentions_any_in_slice_tn(c, md.template_type, targets, depth + 1)
		}
	case .Conditional:
		if cd := ct.store_conditional(&c.store, id); cd != nil {
			return _type_mentions_any_in_slice_tn(c, cd.check_type, targets, depth + 1) ||
				_type_mentions_any_in_slice_tn(c, cd.extends_type, targets, depth + 1)
		}
	}
	return false
}
