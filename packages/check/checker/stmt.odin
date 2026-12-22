#+vet explicit-allocators
package checker

import "mimir:ast"
import "mimir:diag"
import sp "mimir:span"
import "mimir:str"
import binder "mimir_check:binder"
import program "mimir_check:program"
import ct "mimir_check:types"

// =============================================================================
// Statement & Declaration Type-Checking
// =============================================================================

check_stmt :: proc(c: ^Checker, file_id: binder.File_Id, stmt: ast.Stmt) {
	if c == nil || stmt == nil {
		return
	}

	switch s in stmt {
	case ^ast.Invalid_Stmt, ^ast.Empty_Stmt, ^ast.Debugger_Stmt, ^ast.Break_Stmt, ^ast.Continue_Stmt:
		return

	case ^ast.Block_Stmt:
		if s == nil {
			return
		}
		for sub in s.body {
			check_stmt(c, file_id, sub)
		}

	case ^ast.Expr_Stmt:
		if s != nil {
			_ = check_expr(c, file_id, s.expression)
		}

	case ^ast.Labeled_Stmt:
		if s != nil {
			check_stmt(c, file_id, s.body)
		}

	case ^ast.With_Stmt:
		if s != nil {
			_ = check_expr(c, file_id, s.object)
			check_stmt(c, file_id, s.body)
		}

	case ^ast.Variable_Declaration:
		_check_variable_declaration(c, file_id, s)

	case ^ast.Function_Node:
		_check_function_declaration(c, file_id, s)

	case ^ast.Class_Node:
		check_class_node(c, file_id, s)

	case ^ast.Ts_Interface_Declaration:
		if s != nil {
			if sym_id := _node_symbol(c, file_id, s.id); sym_id != binder.SYMBOL_ID_NONE {
				t := get_declared_type_of_symbol(c, sym_id)
				ensure_object_members_resolved(c, t)
				_check_object_index_signature_compat(c, file_id, t, s.span)
			}
		}

	case ^ast.Ts_Type_Alias_Declaration:
		if s != nil {
			if sym_id := _node_symbol(c, file_id, s.id); sym_id != binder.SYMBOL_ID_NONE {
				_ = get_declared_type_of_symbol(c, sym_id)
			}
		}

	case ^ast.Ts_Enum_Declaration:
		if s != nil {
			if sym_id := _node_symbol(c, file_id, s.id); sym_id != binder.SYMBOL_ID_NONE {
				_ = get_type_of_symbol(c, sym_id)
			}
		}

	case ^ast.Ts_Module_Declaration:
		_check_module_declaration(c, file_id, s)

	case ^ast.Ts_Import_Equals_Declaration:
		return

	case ^ast.If_Stmt:
		if s != nil {
			_ = check_expr(c, file_id, s.test)
			check_stmt(c, file_id, s.consequent)
			check_stmt(c, file_id, s.alternate)
		}

	case ^ast.While_Stmt:
		if s != nil {
			_ = check_expr(c, file_id, s.test)
			check_stmt(c, file_id, s.body)
		}

	case ^ast.Do_While_Stmt:
		if s != nil {
			check_stmt(c, file_id, s.body)
			_ = check_expr(c, file_id, s.test)
		}

	case ^ast.For_Stmt:
		if s != nil {
			switch init in s.init {
			case ^ast.Variable_Declaration:
				_check_variable_declaration(c, file_id, init)
			case ast.Expr:
				_ = check_expr(c, file_id, init)
			}
			if s.test != nil {
				_ = check_expr(c, file_id, s.test)
			}
			if s.update != nil {
				_ = check_expr(c, file_id, s.update)
			}
			check_stmt(c, file_id, s.body)
		}

	case ^ast.For_In_Stmt:
		_check_for_in_stmt(c, file_id, s)

	case ^ast.For_Of_Stmt:
		_check_for_of_stmt(c, file_id, s)

	case ^ast.Switch_Stmt:
		if s != nil {
			disc_t := check_expr(c, file_id, s.discriminant)
			for cs in s.cases {
				if cs == nil {
					continue
				}
				if cs.test != nil {
					ct_t := check_expr(c, file_id, cs.test)
					if !is_type_comparable_to(c, ct_t, disc_t) && !is_type_comparable_to(c, disc_t, ct_t) {
						emit_diag(c, file_id, ast.expr_span(cs.test), diag.DIAG_T_INVALID_OPERATOR, "switch_case_uncomparable", type_string(c, disc_t), type_string(c, ct_t))
					}
				}
				for sub in cs.consequent {
					check_stmt(c, file_id, sub)
				}
			}
		}

	case ^ast.Throw_Stmt:
		if s != nil {
			_ = check_expr(c, file_id, s.argument)
		}

	case ^ast.Try_Stmt:
		if s != nil {
			if s.block != nil {
				for sub in s.block.body {
					check_stmt(c, file_id, sub)
				}
			}
			if s.handler != nil {
				if s.handler.param != nil {
					catch_t := ct.TYPE_UNKNOWN if c.opts.use_unknown_in_catch_variables else ct.TYPE_ANY
					if s.handler.param.type_annotation != nil {
						catch_t = get_type_from_type_annotation(c, file_id, s.handler.param.type_annotation)
					}
					_bind_pattern_types(c, file_id, s.handler.param.pattern, catch_t, false, false)
				}
				if s.handler.body != nil {
					for sub in s.handler.body.body {
						check_stmt(c, file_id, sub)
					}
				}
			}
			if s.finalizer != nil {
				for sub in s.finalizer.body {
					check_stmt(c, file_id, sub)
				}
			}
		}

	case ^ast.Return_Stmt:
		_check_return_stmt(c, file_id, s)

	case ^ast.Import_Declaration:
		_check_import_declaration(c, file_id, s)

	case ^ast.Export_Declaration:
		if s != nil && s.declaration != nil {
			check_stmt(c, file_id, ast.decl_to_stmt(s.declaration))
		}

	case ^ast.Export_Named_Declaration:
		_check_export_named_declaration(c, file_id, s)

	case ^ast.Export_From_Declaration:
		_check_export_from_declaration(c, file_id, s)

	case ^ast.Export_Default_Declaration:
		if s != nil {
			switch d in s.declaration {
			case ^ast.Function_Node:
				_check_function_declaration(c, file_id, d)
			case ^ast.Class_Node:
				check_class_node(c, file_id, d)
			case ^ast.Ts_Interface_Declaration:
				if d != nil {
					if sym_id := _node_symbol(c, file_id, d.id); sym_id != binder.SYMBOL_ID_NONE {
						ensure_object_members_resolved(c, get_declared_type_of_symbol(c, sym_id))
					}
				}
			case ast.Expr:
				_ = check_expr(c, file_id, d)
			}
		}

	case ^ast.Export_All_Declaration:
		return

	case ^ast.Ts_Export_Assignment:
		if s != nil {
			_ = check_expr(c, file_id, s.expression)
		}

	case ^ast.Ts_Namespace_Export_Declaration:
		return
	}
}

// =============================================================================
// Variable Declarations & Destructuring Patterns
// =============================================================================

@(private = "file")
_check_variable_declaration :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	vd: ^ast.Variable_Declaration,
) {
	if vd == nil {
		return
	}
	is_const := vd.kind == .Const || vd.kind == .Using || vd.kind == .Await_Using

	for &decl in vd.declarations {
		ann_t := get_type_from_type_annotation(c, file_id, decl.type_annotation)
		var_t := ann_t

		if decl.init != nil {
			if ann_t == ct.TYPE_NONE && !c.in_const_context && _is_empty_array_literal(decl.init) {
				if _, is_bi := decl.binding.(^ast.Binding_Ident); is_bi {
					var_t = make_evolving_array_type(c)
					_cache_node_type(c, file_id, ast.expr_id(decl.init), var_t)
				} else {
					init_t := check_expr(c, file_id, decl.init, ann_t)
					var_t = ct.get_regular_type(&c.store, init_t) if is_const else widen_fresh_type(c, init_t)
				}
			} else {
				init_t := check_expr(c, file_id, decl.init, ann_t)
				if ann_t != ct.TYPE_NONE {
					_ = check_type_assignable_to(c, init_t, ann_t, file_id, decl.span)
					var_t = ann_t
				} else if is_const {
					var_t = ct.get_regular_type(&c.store, init_t)
				} else {
					var_t = widen_fresh_type(c, init_t)
				}
			}
		} else if var_t == ct.TYPE_NONE {
			var_t = ct.TYPE_ANY
		}

		// Record binding symbol types (simple ident or destructuring pattern).
		if bi, is_bi := decl.binding.(^ast.Binding_Ident); is_bi && bi != nil {
			sym_id := _node_symbol(c, file_id, decl.id)
			if sym_id == binder.SYMBOL_ID_NONE {
				sym_id = _node_symbol(c, file_id, bi.id)
			}
			if sym_id != binder.SYMBOL_ID_NONE && int(sym_id) < len(c.symbol_types) {
				c.symbol_types[sym_id] = var_t
			}
			_cache_node_type(c, file_id, bi.id, var_t)
			_cache_node_type(c, file_id, decl.id, var_t)
		} else {
			_bind_pattern_types(c, file_id, decl.binding, var_t, is_const, true)
			_cache_node_type(c, file_id, decl.id, var_t)
		}
	}
}

@(private = "package")
_bind_pattern_types :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	pat: ast.Binding_Pattern,
	src_type: ct.Type_Id,
	is_const: bool,
	report_errors: bool,
) {
	if pat == nil {
		return
	}
	switch p in pat {
	case ^ast.Invalid_Binding:
		return

	case ^ast.Binding_Ident:
		if p == nil {
			return
		}
		t := ct.get_regular_type(&c.store, src_type) if is_const else widen_fresh_type(c, src_type)
		if sym_id := _node_symbol(c, file_id, p.id); sym_id != binder.SYMBOL_ID_NONE && int(sym_id) < len(c.symbol_types) {
			c.symbol_types[sym_id] = t
		}
		_cache_node_type(c, file_id, p.id, t)

	case ^ast.Assignment_Pattern:
		if p == nil {
			return
		}
		def_t := check_expr(c, file_id, p.right)
		nn_src, _ := ct.get_non_nullable_type(&c.store, src_type)
		eff_t := def_t
		if src_type != ct.TYPE_UNDEFINED && nn_src != ct.TYPE_NEVER {
			if src_type == ct.TYPE_ANY {
				eff_t = ct.TYPE_ANY
			} else if is_type_assignable_to(c, def_t, nn_src) {
				eff_t = nn_src
			} else {
				eff_t, _ = ct.make_union2(&c.store, nn_src, widen_fresh_type(c, def_t))
			}
		}
		_bind_pattern_types(c, file_id, p.left, eff_t, is_const, report_errors)

	case ^ast.Object_Pattern:
		if p == nil {
			return
		}
		if report_errors && c.opts.strict_null_checks && ct.is_nullable_type(&c.store, src_type) {
			emit_diag(c, file_id, p.span, diag.DIAG_T_POSSIBLY_NULLISH, "destructure_nullish", "non-nullish object", type_string(c, src_type))
		}
		eff_src, _ := ct.get_non_nullable_type(&c.store, src_type)

		omitted_keys, _ := make([dynamic]str.Atom, 0, len(p.properties), c.heap_alloc)
		defer delete(omitted_keys)

		for &prop in p.properties {
			key_atom, key_ok := _property_key_atom(c, file_id, ast.binding_property_key(&prop), prop.computed)
			prop_t := ct.TYPE_ANY
			if key_ok {
				_, _ = append(&omitted_keys, key_atom)
				if eff_src == ct.TYPE_ANY || eff_src == ct.TYPE_ERROR {
					prop_t = eff_src
				} else if pi, found := get_property_of_type(c, eff_src, key_atom); found {
					prop_t = pi.type_id
					if (.Optional in pi.flags) && c.opts.strict_null_checks {
						prop_t, _ = ct.make_union2(&c.store, prop_t, ct.TYPE_UNDEFINED)
					}
				} else if idx_v, has_idx := get_index_value_of_type(c, eff_src, ct.TYPE_STRING); has_idx {
					prop_t = idx_v
				} else {
					if report_errors {
						emit_diag(c, file_id, prop.span, diag.DIAG_T_PROPERTY_NOT_EXIST, "property_not_exist", type_string(c, eff_src), atom_str(c, key_atom))
					}
					prop_t = ct.TYPE_ERROR
				}
			}
			_bind_pattern_types(c, file_id, prop.value, prop_t, is_const, report_errors)
		}

		if p.rest != nil {
			rest_t := _build_object_rest_type(c, eff_src, omitted_keys[:])
			_bind_pattern_types(c, file_id, p.rest.argument, rest_t, is_const, report_errors)
		}

	case ^ast.Array_Pattern:
		if p == nil {
			return
		}
		if report_errors && c.opts.strict_null_checks && ct.is_nullable_type(&c.store, src_type) {
			emit_diag(c, file_id, p.span, diag.DIAG_T_POSSIBLY_NULLISH, "destructure_nullish", "iterable", type_string(c, src_type))
		}
		eff_src, _ := ct.get_non_nullable_type(&c.store, src_type)
		iter_elem, is_iter := get_iterable_element_type(c, eff_src)
		if !is_iter && eff_src != ct.TYPE_ANY && eff_src != ct.TYPE_ERROR {
			if report_errors {
				emit_diag(c, file_id, p.span, diag.DIAG_T_NOT_ITERABLE, "destructure_not_iterable", "Iterable", type_string(c, eff_src))
			}
			iter_elem = ct.TYPE_ERROR
		}

		is_tup := ct.store_kind(&c.store, eff_src) == .Tuple
		for raw_el, idx in p.elements {
			switch el in raw_el {
			case ^ast.Elision:
				continue
			case ast.Binding_Pattern:
				el_t := iter_elem
				if is_tup {
					if cur_tup := ct.store_tuple(&c.store, eff_src); cur_tup != nil {
						if te, _, ok := _tuple_elem_type_at_index(c, cur_tup, idx); ok {
							el_t = te
						} else {
							if report_errors {
								emit_diag(c, file_id, ast.pattern_span(el), diag.DIAG_T_INVALID_INDEX, "tuple_destructure_oob", type_string(c, eff_src), "")
							}
							el_t = ct.TYPE_UNDEFINED
						}
					}
				}
				_bind_pattern_types(c, file_id, el, el_t, is_const, report_errors)
			}
		}

		if p.rest != nil {
			rest_t := _build_tuple_or_array_rest_type(c, eff_src, iter_elem, len(p.elements))
			_bind_pattern_types(c, file_id, p.rest.argument, rest_t, is_const, report_errors)
		}
	}
}

@(private = "file", require_results)
_build_tuple_or_array_rest_type :: proc(
	c: ^Checker,
	eff_src: ct.Type_Id,
	iter_elem: ct.Type_Id,
	start_idx: int,
) -> ct.Type_Id {
	if ct.store_kind(&c.store, eff_src) != .Tuple {
		return make_array_type(c, iter_elem, false)
	}
	tup := ct.store_tuple(&c.store, eff_src)
	if tup == nil {
		return make_array_type(c, iter_elem, false)
	}
	// In JS/TS, destructuring rest (`const [a, ...rest] = roTup`) always allocates a fresh mutable tuple/array.
	n := len(tup.elem_types)

	// Check whether any `.Rest` or `.Variadic` element appears before `start_idx`.
	for i in 0 ..< min(start_idx, n) {
		ef := tup.elem_flags[i] if i < len(tup.elem_flags) else ct.Tuple_Elem_Flags{.Required}
		if .Rest in ef {
			if i == n - 1 {
				return make_array_type(c, tup.elem_types[i], false)
			}
			return make_array_type(c, iter_elem, false)
		}
		if .Variadic in ef {
			return make_array_type(c, iter_elem, false)
		}
	}

	if start_idx >= n {
		return eval_tuple_type(c, nil, nil, nil, false)
	}

	// Copy tail elements/flags/names out of `c.store.tuples` before `eval_tuple_type` mutates store.
	tail_len := n - start_idx
	elem_stack: [16]ct.Type_Id = ---
	flag_stack: [16]ct.Tuple_Elem_Flags = ---
	name_stack: [16]str.Atom = ---

	tail_elems, elems_heap := _stack_or_heap_copy(tup.elem_types[start_idx:n], elem_stack[:], c.heap_alloc)
	defer if elems_heap {
		delete(tail_elems, c.heap_alloc)
	}

	tail_flags: []ct.Tuple_Elem_Flags
	flags_heap := false
	if start_idx < len(tup.elem_flags) {
		end_f := min(n, len(tup.elem_flags))
		tail_flags, flags_heap = _stack_or_heap_copy(tup.elem_flags[start_idx:end_f], flag_stack[:], c.heap_alloc)
	}
	defer if flags_heap {
		delete(tail_flags, c.heap_alloc)
	}

	tail_names: []str.Atom
	names_heap := false
	if len(tup.elem_names) > start_idx {
		end_nm := min(n, len(tup.elem_names))
		tail_names, names_heap = _stack_or_heap_copy(tup.elem_names[start_idx:end_nm], name_stack[:], c.heap_alloc)
	}
	defer if names_heap {
		delete(tail_names, c.heap_alloc)
	}

	if len(tail_elems) != tail_len {
		return make_array_type(c, iter_elem, false)
	}
	return eval_tuple_type(c, tail_elems, tail_flags, tail_names, false)
}

@(private = "file", require_results)
_build_object_rest_type :: proc(c: ^Checker, src_type: ct.Type_Id, omitted: []str.Atom) -> ct.Type_Id {
	if ct.store_kind(&c.store, src_type) != .Object {
		return src_type
	}
	ensure_object_members_resolved(c, src_type)
	sobj := ct.store_object(&c.store, src_type)
	if sobj == nil {
		return ct.TYPE_EMPTY_OBJECT
	}
	props_snap, _ := make([]ct.Prop_Info, len(sobj.props), c.heap_alloc)
	defer delete(props_snap, c.heap_alloc)
	copy(props_snap, sobj.props[:])

	obj_id, _ := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	for p in props_snap {
		skip := false
		for om in omitted {
			if p.name == om {
				skip = true
				break
			}
		}
		if skip || (.Private in p.flags) || (.Protected in p.flags) {
			continue
		}
		_ = ct.object_add_prop(ct.store_object(&c.store, obj_id), p, c.store.alloc)
	}
	return obj_id
}

// =============================================================================
// Function Declarations & Missing-Return Analysis
// =============================================================================

@(private = "file")
_check_function_declaration :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	fn: ^ast.Function_Node,
	ctor_class_sym: binder.Symbol_Id = binder.SYMBOL_ID_NONE,
) {
	if fn == nil {
		return
	}
	save_ctor := c.in_constructor_of_class
	c.in_constructor_of_class = ctor_class_sym
	defer c.in_constructor_of_class = save_ctor
	// Resolve parameter and return type annotations (also validates overload signatures).
	if fn.type_parameters != nil {
		tps := _resolve_type_param_list(c, file_id, fn.type_parameters)
		delete(tps, c.heap_alloc)
	}
	if fn.params != nil {
		for &p in fn.params.items {
			pt := get_type_from_type_annotation(c, file_id, p.type_annotation)
			if pt == ct.TYPE_NONE {
				if p.initializer != nil {
					pt = widen_fresh_type(c, check_expr(c, file_id, p.initializer))
				} else {
					if fn.body != nil && c.opts.no_implicit_any {
						emit_diag(c, file_id, p.span, diag.DIAG_T_IMPLICIT_ANY, "implicit_any_param", "type annotation", "any")
					}
					pt = ct.TYPE_ANY
				}
			} else if p.initializer != nil {
				init_t := check_expr(c, file_id, p.initializer, pt)
				_ = check_type_assignable_to(c, init_t, pt, file_id, ast.expr_span(p.initializer))
			}
			sym_id := _node_symbol(c, file_id, p.id)
			sym_pt := pt
			if (.Optional in p.flags) && p.initializer == nil && c.opts.strict_null_checks {
				sym_pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
			}
			if sym_id != binder.SYMBOL_ID_NONE && int(sym_id) < len(c.symbol_types) {
				c.symbol_types[sym_id] = sym_pt
			} else {
				_bind_pattern_types(c, file_id, p.pattern, sym_pt, false, false)
			}
			_cache_node_type(c, file_id, p.id, sym_pt)
		}
		if fn.params.rest != nil {
			rt := get_type_from_type_annotation(c, file_id, fn.params.rest.type_annotation)
			if rt == ct.TYPE_NONE {
				rt = make_array_type(c, ct.TYPE_ANY, false)
			}
			if rsym := _node_symbol(c, file_id, fn.params.rest.id); rsym != binder.SYMBOL_ID_NONE && int(rsym) < len(c.symbol_types) {
				c.symbol_types[rsym] = rt
			}
		}
	}

	explicit_ret := get_type_from_type_annotation(c, file_id, fn.return_type)
	if fn.return_type != nil {
		if tp, is_pred := fn.return_type.(^ast.Ts_Type_Predicate); is_pred && tp != nil && tp.asserts {
			explicit_ret = ct.TYPE_VOID
		}
	}
	if fn.body == nil {
		return
	}
	_check_function_body(c, file_id, fn, explicit_ret, ctor_class_sym)
}

@(private = "package")
_check_function_body :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	fn: ^ast.Function_Node,
	explicit_ret: ct.Type_Id,
	ctor_class_sym: binder.Symbol_Id = binder.SYMBOL_ID_NONE,
) {
	if fn == nil || fn.body == nil {
		return
	}
	is_async := .Async in fn.flags
	is_gen := .Generator in fn.flags

	save_ret := c.cur_return_type
	save_inf := c.cur_inferred_returns
	save_async := c.in_async
	save_gen := c.in_generator
	save_this := c.cur_this_type
	save_ctor := c.in_constructor_of_class

	c.cur_return_type = explicit_ret
	c.cur_inferred_returns = nil
	c.in_async = is_async
	c.in_generator = is_gen
	c.in_constructor_of_class = ctor_class_sym
	if fn.this_param != nil && fn.this_param.type_annotation != nil {
		c.cur_this_type = get_type_from_type_annotation(c, file_id, fn.this_param.type_annotation)
	}

	for st in fn.body.statements {
		check_stmt(c, file_id, st)
	}

	c.cur_return_type = save_ret
	c.cur_inferred_returns = save_inf
	c.in_async = save_async
	c.in_generator = save_gen
	c.cur_this_type = save_this
	c.in_constructor_of_class = save_ctor

	if explicit_ret != ct.TYPE_NONE {
		_check_missing_return(c, file_id, fn.span, fn.body.statements, explicit_ret, is_async)
	}
}

@(private = "file")
_check_return_stmt :: proc(c: ^Checker, file_id: binder.File_Id, s: ^ast.Return_Stmt) {
	if s == nil {
		return
	}
	expected := c.cur_return_type
	if c.in_async && expected != ct.TYPE_NONE {
		expected = unwrap_awaited_type(c, expected)
	}

	if s.argument == nil {
		if c.cur_inferred_returns != nil {
			_, _ = append(c.cur_inferred_returns, ct.TYPE_UNDEFINED)
			return
		}
		if expected != ct.TYPE_NONE && !_return_allows_void(c, expected) {
			emit_assign_error(c, file_id, s.span, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, ct.TYPE_UNDEFINED, expected, "return_type_mismatch")
		}
		return
	}

	arg_t := check_expr(c, file_id, s.argument, expected)
	if c.cur_inferred_returns != nil {
		_, _ = append(c.cur_inferred_returns, arg_t)
		return
	}
	if expected != ct.TYPE_NONE {
		check_t := unwrap_awaited_type(c, arg_t) if c.in_async else arg_t
		if expected == ct.TYPE_VOID {
			// In TS, `return undefined` (and in `async` functions `return Promise<void | undefined>`)
			// is allowed in `void` functions; returning non-undefined/non-void is an error.
			af := ct.store_flags(&c.store, check_t)
			if (af & ct.Type_Flags{.Void, .Undefined, .Any, .Never, .Error_Flag}) == {} &&
				!is_type_assignable_to(c, check_t, expected) {
				emit_assign_error(c, file_id, ast.expr_span(s.argument), diag.DIAG_T_TYPE_NOT_ASSIGNABLE, check_t, expected, "return_type_mismatch")
			}
			return
		}
		_ = check_type_assignable_to(c, check_t, expected, file_id, ast.expr_span(s.argument))
	}
}

@(private = "package")
_check_missing_return :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	span: sp.Span,
	stmts: []ast.Stmt,
	return_type: ct.Type_Id,
	is_async: bool,
) {
	eff_ret := unwrap_awaited_type(c, return_type) if is_async else return_type
	if _return_allows_void(c, eff_ret) {
		return
	}
	if !stmt_list_terminates_with_flow(c, file_id, stmts) {
		emit_diag(
			c,
			file_id,
			span,
			diag.DIAG_T_RETURN_MISSING,
			"return_missing",
			type_string(c, return_type),
			"implicit end of function",
		)
	}
}

@(private = "file", require_results)
_return_allows_void :: proc(c: ^Checker, t: ct.Type_Id) -> bool {
	if t == ct.TYPE_NONE {
		return true
	}
	f := ct.store_flags(&c.store, t)
	if (f & ct.Type_Flags{.Void, .Any, .Undefined, .Unknown, .Error_Flag}) != {} {
		return true
	}
	if ct.store_kind(&c.store, t) == .Union {
		if u := ct.store_union(&c.store, t); u != nil {
			for m in u.types {
				mf := ct.store_flags(&c.store, m)
				if (mf & ct.Type_Flags{.Void, .Undefined, .Any}) != {} {
					return true
				}
			}
		}
	}
	return false
}

// =============================================================================
// Class Declarations (Heritage, Implements, Abstract, Override, Member Bodies)
// =============================================================================

// Verify TS2411 / TS2413: every explicitly declared property on an interface or class
// must be assignable to every matching index signature (`string` or `number`), and a
// `number` index value type must be assignable to the `string` index value type when both exist.
@(private = "file")
_check_object_index_signature_compat :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	type_id: ct.Type_Id,
	fallback_span: sp.Span,
) {
	obj := ct.store_object(&c.store, type_id)
	if obj == nil || len(obj.index_infos) == 0 {
		return
	}

	idx_count := len(obj.index_infos)
	prop_count := len(obj.props)

	// 1. If both string and number index signatures exist, number-index value must satisfy string-index value.
	str_idx_val := ct.TYPE_NONE
	for i in 0 ..< idx_count {
		ii := ct.store_object(&c.store, type_id).index_infos[i]
		if ii.key_type == ct.TYPE_STRING {
			str_idx_val = ii.value_type
			break
		}
	}
	if str_idx_val != ct.TYPE_NONE {
		for i in 0 ..< idx_count {
			ii := ct.store_object(&c.store, type_id).index_infos[i]
			if ii.key_type == ct.TYPE_NUMBER {
				if ii.decl.file == file_id || ii.decl.file == binder.FILE_ID_NONE {
					_ = check_type_assignable_to(c, ii.value_type, str_idx_val, file_id, fallback_span, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
				}
			}
		}
	}

	// 2. Check each explicit property against every matching index signature.
	for i in 0 ..< idx_count {
		ii := ct.store_object(&c.store, type_id).index_infos[i]
		if ii.key_type != ct.TYPE_STRING && ii.key_type != ct.TYPE_NUMBER {
			continue
		}
		for j in 0 ..< prop_count {
			p := ct.store_object(&c.store, type_id).props[j]
			if p.decl.file != file_id && p.decl.file != binder.FILE_ID_NONE {
				continue
			}
			if .Late_Bound in p.flags {
				continue
			}
			if ii.key_type == ct.TYPE_NUMBER && !_is_numeric_prop_name(atom_str(c, p.name)) {
				continue
			}
			prop_t := p.type_id
			if (.Optional in p.flags) && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
				prop_t, _ = ct.make_union2(&c.store, prop_t, ct.TYPE_UNDEFINED)
			}
			_ = check_type_assignable_to(c, prop_t, ii.value_type, file_id, fallback_span, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
		}
	}
}

@(private = "package")
check_class_node :: proc(c: ^Checker, file_id: binder.File_Id, cls: ^ast.Class_Node) {
	if cls == nil {
		return
	}
	cls_sym := _node_symbol(c, file_id, cls.id)
	inst_t := get_declared_type_of_symbol(c, cls_sym) if cls_sym != binder.SYMBOL_ID_NONE else ct.TYPE_ANY
	ctor_t := get_type_of_symbol(c, cls_sym) if cls_sym != binder.SYMBOL_ID_NONE else ct.TYPE_ANY
	ensure_object_members_resolved(c, inst_t)
	_check_object_index_signature_compat(c, file_id, inst_t, cls.span)

	is_abstract_class := .Abstract in cls.flags
	inst_this_t := inst_t
	if inst_obj := ct.store_object(&c.store, inst_t); inst_obj != nil && inst_obj.this_type != ct.TYPE_NONE {
		inst_this_t = inst_obj.this_type
	}

	// 1. Validate `implements` clauses against instance type!
	for impl in cls.implements {
		if impl == nil {
			continue
		}
		iface_t := _resolve_implements_clause(c, file_id, impl)
		if iface_t != ct.TYPE_NONE && iface_t != ct.TYPE_ERROR {
			check_iface_t := _instantiate_interface_this_for_implements(c, iface_t, inst_this_t)
			_ = check_type_assignable_to(c, inst_t, check_iface_t, file_id, impl.span, diag.DIAG_T_CLASS_IMPLEMENTS)
		}
	}

	// 2. Validate abstract & override member rules against base class.
	base_t := ct.TYPE_NONE
	if inst_obj := ct.store_object(&c.store, inst_t); inst_obj != nil && len(inst_obj.base_types) > 0 {
		base_t = inst_obj.base_types[0]
		ensure_object_members_resolved(c, base_t)
	}

	if !is_abstract_class && base_t != ct.TYPE_NONE {
		// Concrete class must implement all inherited abstract members!
		if bobj := ct.store_object(&c.store, base_t); bobj != nil {
			inst_obj := ct.store_object(&c.store, inst_t)
			for bp in bobj.props {
				if .Abstract not_in bp.flags {
					continue
				}
				if ip, ok := ct.object_find_prop(inst_obj, bp.name); !ok || (.Abstract in ip.flags) {
					emit_diag(
						c,
						file_id,
						cls.span,
						diag.DIAG_T_ABSTRACT_CLASS_NEW,
						"missing_abstract_member",
						atom_str(c, bp.name),
						atom_str(c, binder.get_symbol(c.pb, cls_sym).name) if cls_sym != binder.SYMBOL_ID_NONE else "class",
						"non-abstract class does not implement inherited abstract member",
					)
				}
			}
		}
	}

	// 3. Check all class body elements with active class context (polymorphic `this` for instance members)!
	save_cls := c.cur_class_sym
	save_this := c.cur_this_type
	save_ctor := c.in_constructor_of_class
	c.cur_class_sym = cls_sym
	c.cur_this_type = inst_this_t
	c.in_constructor_of_class = binder.SYMBOL_ID_NONE
	defer {
		c.cur_class_sym = save_cls
		c.cur_this_type = save_this
		c.in_constructor_of_class = save_ctor
	}

	if cls.body == nil {
		return
	}

	for elem in cls.body.body {
		switch el in elem {
		case ^ast.Static_Block:
			if el != nil {
				c.cur_this_type = ctor_t
				for st in el.body {
					check_stmt(c, file_id, st)
				}
				c.cur_this_type = inst_this_t
			}

		case ^ast.Ts_Index_Signature:
			continue

		case ^ast.Property_Definition:
			if el == nil {
				continue
			}
			if (.Abstract in el.flags) && !is_abstract_class {
				emit_diag(c, file_id, el.span, diag.DIAG_T_ABSTRACT_IN_CONCRETE, "abstract_member_in_concrete_class")
			}
			_check_override_flag(c, file_id, el.span, el.key, .Computed in el.flags, .Override in el.flags, .Static in el.flags, base_t)

			c.cur_this_type = ctor_t if (.Static in el.flags) else inst_this_t
			if el.value != nil {
				ann_t := get_type_from_type_annotation(c, file_id, el.type_annotation)
				val_t := check_expr(c, file_id, el.value, ann_t)
				if ann_t != ct.TYPE_NONE {
					_ = check_type_assignable_to(c, val_t, ann_t, file_id, el.span)
				}
			}
			c.cur_this_type = inst_this_t

		case ^ast.Accessor_Property:
			if el == nil {
				continue
			}
			if (.Abstract in el.flags) && !is_abstract_class {
				emit_diag(c, file_id, el.span, diag.DIAG_T_ABSTRACT_IN_CONCRETE, "abstract_member_in_concrete_class")
			}
			_check_override_flag(c, file_id, el.span, el.key, .Computed in el.flags, .Override in el.flags, .Static in el.flags, base_t)
			c.cur_this_type = ctor_t if (.Static in el.flags) else inst_this_t
			if el.value != nil {
				ann_t := get_type_from_type_annotation(c, file_id, el.type_annotation)
				val_t := check_expr(c, file_id, el.value, ann_t)
				if ann_t != ct.TYPE_NONE {
					_ = check_type_assignable_to(c, val_t, ann_t, file_id, el.span)
				}
			}
			c.cur_this_type = inst_this_t

		case ^ast.Method_Definition:
			if el == nil || el.value == nil {
				continue
			}
			if (.Abstract in el.flags) && !is_abstract_class {
				emit_diag(c, file_id, el.span, diag.DIAG_T_ABSTRACT_IN_CONCRETE, "abstract_member_in_concrete_class")
			}
			if el.kind != .Constructor {
				_check_override_flag(c, file_id, el.span, el.key, .Computed in el.flags, .Override in el.flags, .Static in el.flags, base_t)
			}
			c.cur_this_type = ctor_t if (.Static in el.flags) else inst_this_t
			ctor_cls := cls_sym if el.kind == .Constructor else binder.SYMBOL_ID_NONE
			_check_function_declaration(c, file_id, el.value, ctor_cls)
			c.cur_this_type = inst_this_t
		}
	}

	// 4. Verify `strictPropertyInitialization` on uninitialized instance fields.
	check_class_property_initialization(c, file_id, cls)
}

@(private = "file", require_results)
_resolve_implements_clause :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	impl: ^ast.Ts_Class_Implements,
) -> ct.Type_Id {
	sym_id, ok := _resolve_type_name(c, file_id, impl.id, impl.expression)
	if !ok || sym_id == binder.SYMBOL_ID_NONE {
		emit_diag(c, file_id, impl.span, diag.DIAG_T_CANNOT_FIND_NAME, "cannot_find_implements_target")
		return ct.TYPE_ERROR
	}
	if resolved, r_ok := _resolve_alias(c, sym_id); r_ok {
		sym_id = resolved
	}
	base_t := get_declared_type_of_symbol(c, sym_id)
	if base_obj := ct.store_object(&c.store, base_t); base_obj != nil && len(base_obj.type_params) > 0 {
		tp_copy, _ := make([]ct.Type_Id, len(base_obj.type_params), c.heap_alloc)
		defer delete(tp_copy, c.heap_alloc)
		copy(tp_copy, base_obj.type_params)
		args, ta_ok := _resolve_and_check_type_args(c, file_id, impl.span, tp_copy, impl.type_arguments)
		defer delete(args, c.heap_alloc)
		if !ta_ok {
			return ct.TYPE_ERROR
		}
		inst, _ := ct.make_type_reference(&c.store, base_t, args)
		return inst
	}
	return base_t
}

@(private = "file")
_check_override_flag :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	span: sp.Span,
	key: ast.Property_Key,
	computed: bool,
	has_override: bool,
	is_static: bool,
	base_t: ct.Type_Id,
) {
	if is_static {
		return
	}
	key_atom, key_ok := _property_key_atom(c, file_id, key, computed)
	if !key_ok {
		return
	}
	exists_on_base := false
	if base_t != ct.TYPE_NONE {
		if bobj := ct.store_object(&c.store, base_t); bobj != nil {
			_, exists_on_base = ct.object_find_prop(bobj, key_atom)
		}
	}
	if has_override && !exists_on_base {
		emit_diag(c, file_id, span, diag.DIAG_T_OVERRIDE_ERROR, "override_without_base_member", "base class member", atom_str(c, key_atom))
	} else if !has_override && exists_on_base && c.opts.no_implicit_override {
		emit_diag(c, file_id, span, diag.DIAG_T_OVERRIDE_ERROR, "missing_override_modifier", "override modifier", atom_str(c, key_atom))
	}
}

// =============================================================================
// Namespace/Module Declarations & Loops (`for-in`, `for-of`)
// =============================================================================

@(private = "file")
_check_module_declaration :: proc(c: ^Checker, file_id: binder.File_Id, md: ^ast.Ts_Module_Declaration) {
	if md == nil || md.body == nil {
		return
	}
	switch b in md.body {
	case ^ast.Ts_Module_Declaration:
		_check_module_declaration(c, file_id, b)
	case ^ast.Ts_Module_Block:
		if b != nil {
			for st in b.body {
				check_stmt(c, file_id, st)
			}
		}
	}
}

@(private = "file")
_check_for_in_stmt :: proc(c: ^Checker, file_id: binder.File_Id, s: ^ast.For_In_Stmt) {
	if s == nil {
		return
	}
	rt := check_expr(c, file_id, s.right)
	rf := ct.store_flags(&c.store, rt)
	if (rf & (ct.Type_Flags{.Any, .Error_Flag, .Object, .Non_Primitive, .Union, .Intersection, .Type_Parameter})) == {} {
		emit_diag(c, file_id, ast.expr_span(s.right), diag.DIAG_T_INVALID_OPERATOR, "for_in_rhs_not_object", "object", type_string(c, rt))
	}
	switch l in s.left {
	case ^ast.Variable_Declaration:
		if l != nil {
			for &d in l.declarations {
				_bind_pattern_types(c, file_id, d.binding, ct.TYPE_STRING, l.kind == .Const, true)
			}
		}
	case ast.Assign_Target:
		_ = _check_assign_target_stmt(c, file_id, l, ct.TYPE_STRING)
	}
	check_stmt(c, file_id, s.body)
}

@(private = "file")
_check_for_of_stmt :: proc(c: ^Checker, file_id: binder.File_Id, s: ^ast.For_Of_Stmt) {
	if s == nil {
		return
	}
	elem_t := get_for_of_element_type(c, file_id, s)
	switch l in s.left {
	case ^ast.Variable_Declaration:
		if l != nil {
			for &d in l.declarations {
				_bind_pattern_types(c, file_id, d.binding, elem_t, l.kind == .Const, true)
			}
		}
	case ast.Assign_Target:
		_ = _check_assign_target_stmt(c, file_id, l, elem_t)
	}
	check_stmt(c, file_id, s.body)
}

@(private = "file", require_results)
_check_assign_target_stmt :: proc(c: ^Checker, file_id: binder.File_Id, target: ast.Assign_Target, val_t: ct.Type_Id) -> ct.Type_Id {
	#partial switch t in target {
	case ^ast.Ident_Ref:
		if t != nil {
			lhs_t := _check_ident_ref(c, file_id, t, false)
			_ = check_type_assignable_to(c, val_t, lhs_t, file_id, t.span)
			return lhs_t
		}
	}
	return ct.TYPE_ANY
}

@(private = "package", require_results)
get_for_of_element_type :: proc(c: ^Checker, file_id: binder.File_Id, s: ^ast.For_Of_Stmt) -> ct.Type_Id {
	rt := check_expr(c, file_id, s.right)
	if rt == ct.TYPE_ANY || rt == ct.TYPE_ERROR {
		return rt
	}
	if el, ok := get_iterable_element_type(c, rt); ok {
		return unwrap_awaited_type(c, el) if s.await else el
	}
	emit_diag(c, file_id, ast.expr_span(s.right), diag.DIAG_T_NOT_ITERABLE, "not_iterable", "Iterable", type_string(c, rt))
	return ct.TYPE_ERROR
}

// Extract iterated element type from Array<T>, ReadonlyArray<T>, Tuple, string, Iterable<T>, AsyncIterable<T>, Set<T>, Map<K, V>, etc.
@(require_results)
get_iterable_element_type :: proc(c: ^Checker, type_id: ct.Type_Id) -> (ct.Type_Id, bool) {
	if type_id == ct.TYPE_ANY || type_id == ct.TYPE_ERROR {
		return type_id, true
	}
	if elem, _, is_arr := get_array_element_type(c, type_id); is_arr {
		return elem, true
	}
	h := ct.store_header(&c.store, type_id)
	if h == nil {
		return ct.TYPE_NONE, false
	}
	if h.kind == .Tuple {
		return _tuple_element_union(c, type_id), true
	}
	if (h.flags & ct.TYPE_FLAGS_STRING_LIKE) != {} {
		return ct.TYPE_STRING, true
	}
	if h.kind == .Union {
		u := ct.store_union(&c.store, type_id)
		if u == nil || len(u.types) == 0 {
			return ct.TYPE_NONE, false
		}
		elems, _ := make([]ct.Type_Id, len(u.types), c.heap_alloc)
		defer delete(elems, c.heap_alloc)
		for m, i in u.types {
			el, ok := get_iterable_element_type(c, m)
			if !ok {
				return ct.TYPE_NONE, false
			}
			elems[i] = el
		}
		res, _ := ct.make_union(&c.store, elems)
		return res, true
	}
	if h.kind == .Object {
		_ensure_globals_cached(c)
		obj := ct.store_object(&c.store, type_id)
		if obj != nil && (.Reference in h.object_flags) && len(obj.type_args) >= 1 {
			if (c.global_iterable_sym != binder.SYMBOL_ID_NONE && h.symbol == c.global_iterable_sym) ||
				(c.global_async_iterable_sym != binder.SYMBOL_ID_NONE && h.symbol == c.global_async_iterable_sym) {
				return obj.type_args[0], true
			}
			// Common ES built-in iterables: Set<T>, Map<K, V>, Generator<T>, IterableIterator<T>.
			sym_name := atom_str(c, obj.name)
			if sym_name == "Set" || sym_name == "ReadonlySet" || sym_name == "IterableIterator" ||
				sym_name == "AsyncIterableIterator" || sym_name == "Generator" || sym_name == "AsyncGenerator" {
				return obj.type_args[0], true
			}
			if (sym_name == "Map" || sym_name == "ReadonlyMap") && len(obj.type_args) == 2 {
				pair := [2]ct.Type_Id{obj.type_args[0], obj.type_args[1]}
				tup, _ := ct.make_tuple_type(&c.store, pair[:])
				return tup, true
			}
		}
		// Check base types for `extends Iterable<T>`.
		ensure_object_members_resolved(c, type_id)
		obj = ct.store_object(&c.store, type_id)
		if obj != nil {
			for bt in obj.base_types {
				if el, ok := get_iterable_element_type(c, bt); ok {
					return el, true
				}
			}
		}
	}
	return ct.TYPE_NONE, false
}

// =============================================================================
// Import / Export Verification (`DIAG_T_MODULE_NO_EXPORT`)
// =============================================================================

@(private = "file")
_check_import_declaration :: proc(c: ^Checker, file_id: binder.File_Id, imp: ^ast.Import_Declaration) {
	if imp == nil || imp.source == nil || len(imp.specifiers) == 0 {
		return
	}
	spec := string(imp.source.value)
	target_file, has_edge := binder.program_binder_get_module_edge(c.pb, file_id, spec)
	if has_edge {
		if tf := binder.get_file(c.pb, target_file); tf != nil && tf.module_symbol == binder.SYMBOL_ID_NONE && tf.export_assignment == binder.SYMBOL_ID_NONE {
			has_edge = false
		}
	}
	amb_mod := binder.get_ambient_module(c.pb, spec) if !has_edge else binder.SYMBOL_ID_NONE
	if !has_edge && amb_mod == binder.SYMBOL_ID_NONE && c.prog != nil {
		if _, matched_sym, ok := program.program_match_ambient_module(c.prog, spec); ok {
			amb_mod = matched_sym
		}
	}
	if !has_edge && amb_mod == binder.SYMBOL_ID_NONE {
		// Unresolved module diagnostic was already emitted by `program`.
		return
	}

	for sp_item in imp.specifiers {
		switch s in sp_item {
		case ^ast.Import_Specifier:
			if s == nil {
				continue
			}
			exp_name := _module_export_name_str(s.imported)
			_verify_module_has_export(c, file_id, s.span, target_file, has_edge, amb_mod, spec, exp_name)

		case ^ast.Import_Default_Specifier:
			if s == nil {
				continue
			}
			if c.opts.allow_synthetic_default_imports || c.opts.es_module_interop {
				if has_edge {
					tf := binder.get_file(c.pb, target_file)
					// Allow default import if target has `export =` under allowSyntheticDefaultImports/esModuleInterop.
					if tf != nil && tf.export_assignment != binder.SYMBOL_ID_NONE {
						continue
					}
				} else if amb_mod != binder.SYMBOL_ID_NONE {
					if eq_atom, ok := lookup_pb_atom(c, "export="); ok {
						if mod := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, amb_mod)); mod != nil && mod.exports != binder.SYMBOL_TABLE_ID_NONE {
							if _, found := binder.symbol_table_pool_get(&c.pb.tables, mod.exports, eq_atom); found {
								continue
							}
						}
					}
				}
			}
			_verify_module_has_export(c, file_id, s.span, target_file, has_edge, amb_mod, spec, "default")

		case ^ast.Import_Namespace_Specifier:
			continue
		}
	}
}

@(private = "file")
_check_export_named_declaration :: proc(c: ^Checker, file_id: binder.File_Id, exp: ^ast.Export_Named_Declaration) {
	if exp == nil {
		return
	}
	for sp_item in exp.specifiers {
		if sp_item == nil {
			continue
		}
		local_name := _module_export_name_str(sp_item.local)
		if atom, ok := lookup_pb_atom(c, local_name); ok {
			sym := binder.resolve_name(c.pb, file_id, sp_item.id, atom, binder.SYMBOL_ALL_MASK)
			if sym != binder.SYMBOL_ID_NONE {
				continue
			}
		}
		emit_diag(c, file_id, sp_item.span, diag.DIAG_T_CANNOT_FIND_NAME, "cannot_find_export_target", "declared symbol", local_name)
	}
}

@(private = "file")
_check_export_from_declaration :: proc(c: ^Checker, file_id: binder.File_Id, exp: ^ast.Export_From_Declaration) {
	if exp == nil || exp.source == nil {
		return
	}
	spec := string(exp.source.value)
	target_file, has_edge := binder.program_binder_get_module_edge(c.pb, file_id, spec)
	if has_edge {
		if tf := binder.get_file(c.pb, target_file); tf != nil && tf.module_symbol == binder.SYMBOL_ID_NONE && tf.export_assignment == binder.SYMBOL_ID_NONE {
			has_edge = false
		}
	}
	amb_mod := binder.get_ambient_module(c.pb, spec) if !has_edge else binder.SYMBOL_ID_NONE
	if !has_edge && amb_mod == binder.SYMBOL_ID_NONE && c.prog != nil {
		if _, matched_sym, ok := program.program_match_ambient_module(c.prog, spec); ok {
			amb_mod = matched_sym
		}
	}
	if !has_edge && amb_mod == binder.SYMBOL_ID_NONE {
		return
	}
	for sp_item in exp.specifiers {
		if sp_item == nil {
			continue
		}
		exp_name := _module_export_name_str(sp_item.local)
		_verify_module_has_export(c, file_id, sp_item.span, target_file, has_edge, amb_mod, spec, exp_name)
	}
}

@(private = "file")
_verify_module_has_export :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	span: sp.Span,
	target_file: binder.File_Id,
	has_edge: bool,
	amb_mod: binder.Symbol_Id,
	spec: string,
	export_name: string,
) {
	atom, has_atom := lookup_pb_atom(c, export_name)
	if has_edge {
		tf := binder.get_file(c.pb, target_file)
		if tf == nil || !tf.is_external_module {
			return
		}
		if has_atom {
			sym, amb := binder.resolve_module_export(c.pb, target_file, atom, emit_diag = false)
			if amb {
				emit_diag(c, file_id, span, diag.DIAG_T_AMBIGUOUS_EXPORT_STAR, "ambiguous_export_star", found = export_name)
				return
			}
			if sym != binder.SYMBOL_ID_NONE {
				return
			}
		}
		emit_diag(c, file_id, span, diag.DIAG_T_MODULE_NO_EXPORT, "module_no_export", spec, export_name)
		return
	}
	if amb_mod != binder.SYMBOL_ID_NONE {
		mod := binder.get_symbol(c.pb, amb_mod)
		if mod != nil && mod.exports != binder.SYMBOL_TABLE_ID_NONE && has_atom {
			if _, found := binder.symbol_table_pool_get(&c.pb.tables, mod.exports, atom); found {
				return
			}
		}
		emit_diag(c, file_id, span, diag.DIAG_T_MODULE_NO_EXPORT, "module_no_export", spec, export_name)
	}
}

@(private = "file", require_results)
_module_export_name_str :: proc "contextless" (n: ast.Module_Export_Name) -> string {
	switch v in n {
	case ^ast.Ident_Name:
		return v.name if v != nil else ""
	case ^ast.Ident_Ref:
		return v.name if v != nil else ""
	case ^ast.String_Literal:
		return string(v.value) if v != nil else ""
	}
	return ""
}
