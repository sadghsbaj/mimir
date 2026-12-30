#+vet explicit-allocators
// Function declarations, bodies, returns, generators, JSDoc resolution, and parameter ref checks.
package checker

import "core:strings"
import "mimir:ast"
import "mimir:diag"
import sp "mimir:span"
import "mimir:str"
import "mimir:syntax"
import binder "mimir_check:binder"
import ct "mimir_check:types"

// =============================================================================
// Function Declarations & Missing-Return Analysis
// =============================================================================

@(private = "package")
_check_function_declaration :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	fn: ^ast.Function_Node,
	ctor_class_sym: binder.Symbol_Id = binder.SYMBOL_ID_NONE,
	is_method: bool = false,
	is_getter: bool = false,
	contextual_setter_param: ct.Type_Id = ct.TYPE_NONE,
	skip_implicit_any: bool = false,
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
	jsdoc_params: [16]_Jsdoc_Param
	jsdoc_param_count := 0
	jsdoc_ret := ct.TYPE_NONE
	if _is_js_file_id(c, file_id) {
		jsdoc_param_count, jsdoc_ret = _lookup_jsdoc_fn_types(c, file_id, fn.span.start, jsdoc_params[:])
	}

	if fn.params != nil {
		save_param_this := c.cur_this_type
		if fn.this_param != nil && fn.this_param.type_annotation != nil {
			c.cur_this_type = get_type_from_type_annotation(c, file_id, fn.this_param.type_annotation)
		}
		defer c.cur_this_type = save_param_this

		if c.diags != nil && !_should_suppress_diags_for_file(c, file_id) {
			_check_formal_params_order(c, file_id, fn.params)
			if fn.body != nil {
				_check_param_initializer_refs(c, file_id, fn.params, fn.body)
			} else {
				_check_bodyless_sig_binding_pattern_renames(c, file_id, fn.params, fn.return_type)
			}
		}
		for &p, p_idx in fn.params.items {
			if fn.body == nil && p.initializer != nil {
				emit_diag(c, file_id, p.span, diag.DIAG_T_INVALID_PARAM_PROPERTY, "param_initializer_without_body", "implementation body", "parameter initializer")
			}
			// TS2463: A binding pattern parameter cannot be optional in an implementation signature.
			if fn.body != nil && (.Optional in p.flags) && p.initializer == nil && c.diags != nil && !_should_suppress_diags_for_file(c, file_id) {
				#partial switch _ in p.pattern {
				case ^ast.Object_Pattern, ^ast.Array_Pattern:
					emit_diag(c, file_id, p.span, diag.DIAG_T_INVALID_PARAM_PROPERTY, "optional_binding_pattern_param", "non-optional binding pattern", "optional binding pattern")
				}
			}
			pt := get_type_from_type_annotation(c, file_id, p.type_annotation)
			if pt == ct.TYPE_NONE && p_idx == 0 && contextual_setter_param != ct.TYPE_NONE {
				pt = contextual_setter_param
			}
			if pt == ct.TYPE_NONE && jsdoc_param_count > 0 {
				if pname, has_pn := _param_ident_name(p.pattern); has_pn {
					for ji in 0 ..< jsdoc_param_count {
						if jsdoc_params[ji].name == pname {
							pt = jsdoc_params[ji].type_id
							break
						}
					}
				}
			}
			param_init_t := ct.TYPE_NONE
			if pt == ct.TYPE_NONE {
				if p.initializer != nil {
					param_init_t = check_expr(c, file_id, p.initializer)
					pt = widen_fresh_type(c, param_init_t)
				} else {
					if !skip_implicit_any && c.opts.no_implicit_any && !_is_declaration_file(c, file_id) && !_is_js_file_id(c, file_id) {
						emit_diag(c, file_id, p.span, diag.DIAG_T_IMPLICIT_ANY, "implicit_any_param", "type annotation", "any")
					}
					pt = ct.TYPE_ANY
				}
			} else if p.initializer != nil {
				param_init_t = check_expr(c, file_id, p.initializer, pt)
				_ = check_type_assignable_to(c, param_init_t, pt, file_id, ast.expr_span(p.initializer))
			}
			sym_id := _node_symbol(c, file_id, p.id)
			sym_pt := pt
			if (.Optional in p.flags) && p.initializer == nil && c.opts.strict_null_checks {
				sym_pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
			} else if p.initializer != nil && c.opts.strict_null_checks && param_init_t != ct.TYPE_NONE &&
				!_type_includes_undefined(c, param_init_t) {
				// If an explicitly annotated parameter (`x: string | undefined = "a"`) is reassigned
				// inside the body (`x = undefined`), preserve `undefined` in its declared symbol type
				// while CFA narrows its entry flow type to `string`.
				keep_declared_undef := p.type_annotation != nil && sym_id != binder.SYMBOL_ID_NONE &&
					_is_symbol_mutated_in_file(c, file_id, binder.get_canonical_symbol(c.pb, sym_id))
				if !keep_declared_undef {
					sym_pt = _strip_undefined_from_type(c, sym_pt)
				}
			}
			if sym_id != binder.SYMBOL_ID_NONE && int(sym_id) < len(c.symbol_types) {
				c.symbol_types[sym_id] = sym_pt
			} else {
				report_param_pat := fn.body != nil && !_is_declaration_file(c, file_id) && (p.type_annotation != nil || p.initializer != nil)
				allow_def_missing := p.initializer != nil
				pat_src_t := sym_pt
				if p.type_annotation == nil && p.initializer != nil &&
					(param_init_t == ct.TYPE_NULL || param_init_t == ct.TYPE_UNDEFINED) {
					pat_src_t = param_init_t
				}
				_bind_pattern_types(c, file_id, p.pattern, pat_src_t, false, report_param_pat, false, allow_def_missing, p.type_annotation != nil)
			}
			_cache_node_type(c, file_id, p.id, sym_pt)
		}
		if fn.params.rest != nil {
			rt := get_type_from_type_annotation(c, file_id, fn.params.rest.type_annotation)
			if rt == ct.TYPE_NONE {
				if !skip_implicit_any && c.opts.no_implicit_any && !_is_declaration_file(c, file_id) && !_is_js_file_id(c, file_id) {
					emit_diag(c, file_id, fn.params.rest.span, diag.DIAG_T_IMPLICIT_ANY, "implicit_any_rest_param", "type annotation", "any[]")
				}
				rt = make_array_type(c, ct.TYPE_ANY, false)
			} else if c.diags != nil && !_should_suppress_diags_for_file(c, file_id) && !_is_valid_rest_param_type(c, rt) {
				emit_diag(c, file_id, fn.params.rest.span, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "rest_param_not_array", "array type", type_string(c, rt))
			}
			rsym := _node_symbol(c, file_id, fn.params.rest.id)
			if rsym != binder.SYMBOL_ID_NONE && int(rsym) < len(c.symbol_types) {
				c.symbol_types[rsym] = rt
			} else if fn.params.rest.rest != nil {
				_bind_pattern_types(c, file_id, fn.params.rest.rest.argument, rt, false, false)
			}
			_cache_node_type(c, file_id, fn.params.rest.id, rt)
		}
	}

	is_ambient_fn := (.Declare in fn.flags) || _is_declaration_file(c, file_id) || _node_in_ambient_module(c, file_id, fn.id)
	if (.Async in fn.flags) && is_ambient_fn {
		emit_diag(c, file_id, fn.span, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, "async_in_ambient_context", "non-async declaration", "async")
	}
	if (.Generator in fn.flags) && fn.body == nil {
		if is_ambient_fn {
			emit_diag(c, file_id, fn.span, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, "generator_in_ambient_context", "non-generator declaration", "generator")
		} else {
			emit_diag(c, file_id, fn.span, diag.DIAG_T_INVALID_MODIFIER, "generator_overload_not_allowed", "non-generator overload", "generator overload")
		}
	}

	explicit_ret := get_type_from_type_annotation(c, file_id, fn.return_type)
	if explicit_ret == ct.TYPE_NONE && jsdoc_ret != ct.TYPE_NONE {
		explicit_ret = jsdoc_ret
	}
	if fn.return_type != nil {
		if tp, is_pred := fn.return_type.(^ast.Ts_Type_Predicate); is_pred && tp != nil {
			_check_type_predicate_assignability(c, file_id, fn, tp)
			if tp.asserts {
				explicit_ret = ct.TYPE_VOID
			}
		} else if (.Generator in fn.flags) && fn.body != nil &&
			explicit_ret != ct.TYPE_NONE && explicit_ret != ct.TYPE_ERROR {
			if explicit_ret == ct.TYPE_VOID {
				emit_diag(c, file_id, ast.ts_type_span(fn.return_type), diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "generator_void_return", "Generator/Iterator", "void")
			} else if explicit_ret != ct.TYPE_ANY && explicit_ret != ct.TYPE_UNKNOWN {
				_check_generator_return_type_compat(c, file_id, ast.ts_type_span(fn.return_type), explicit_ret, .Async in fn.flags)
			}
		} else if (.Async in fn.flags) && (.Generator not_in fn.flags) &&
			explicit_ret != ct.TYPE_NONE && explicit_ret != ct.TYPE_ERROR {
			if !_is_valid_async_return_type(c, explicit_ret) {
				emit_diag(
					c,
					file_id,
					ast.ts_type_span(fn.return_type),
					diag.DIAG_T_ASYNC_RETURN_NOT_PROMISE,
					"async_return_not_promise",
					"Promise<T>",
					type_string(c, explicit_ret),
				)
			}
		}
	}
	if fn.body == nil {
		return
	}
	if !is_method && c.diags != nil && !_should_suppress_diags_for_file(c, file_id) {
		_check_function_overloads_compat(c, file_id, fn)
	}
	is_gen := .Generator in fn.flags
	if !is_method && fn.name != nil && fn.body != nil && !is_ambient_fn {
		_attach_computed_expando_props_to_fn_decl(c, file_id, fn)
	}
	if explicit_ret == ct.TYPE_NONE && is_gen {
		returns, _ := make([dynamic]ct.Type_Id, 0, 4, c.heap_alloc)
		defer delete(returns)
		yields, _ := make([dynamic]ct.Type_Id, 0, 4, c.heap_alloc)
		defer delete(yields)
		_check_function_body(c, file_id, fn, explicit_ret, ctor_class_sym, is_method, &returns, is_getter, &yields)
		raw_ret := ct.TYPE_VOID
		if len(returns) > 0 {
			u, _ := ct.make_union(&c.store, returns[:])
			raw_ret = widen_fresh_type(c, u)
		}
		gen_t := _infer_generator_return_type(c, file_id, fn.body.statements, raw_ret, .Async in fn.flags, ct.TYPE_NONE, yields[:], true)
		_patch_inferred_generator_symbol_return(c, file_id, fn, gen_t, is_method)
		return
	}
	if explicit_ret == ct.TYPE_NONE && !is_gen && !is_ambient_fn && !c.opts.strict_null_checks && c.opts.no_implicit_any && !_is_js_file_id(c, file_id) && c.diags != nil && ctor_class_sym == binder.SYMBOL_ID_NONE {
		returns, _ := make([dynamic]ct.Type_Id, 0, 4, c.heap_alloc)
		defer delete(returns)
		_check_function_body(c, file_id, fn, explicit_ret, ctor_class_sym, is_method, &returns, is_getter)
		if len(returns) > 0 {
			u, _ := ct.make_union(&c.store, returns[:])
			if u == ct.TYPE_NULL || u == ct.TYPE_UNDEFINED || _tuple_has_nullish_widening(c, u) {
				err_span := fn.name.span if fn.name != nil else fn.span
				emit_diag(c, file_id, err_span, diag.DIAG_T_IMPLICIT_ANY, "implicit_any_return", "type annotation", "")
			}
		}
		return
	}
	_check_function_body(c, file_id, fn, explicit_ret, ctor_class_sym, is_method, nil, is_getter)
}

// TS2370: A rest parameter must be of an array or tuple type (or type parameter constrained to one).
@(private = "file", require_results)
_is_valid_rest_param_type :: proc(c: ^Checker, t: ct.Type_Id, depth: int = 0) -> bool {
	if depth >= 8 || t == ct.TYPE_NONE || t == ct.TYPE_ANY || t == ct.TYPE_ERROR || t == ct.TYPE_NEVER {
		return true
	}
	h := ct.store_header(&c.store, t)
	if h == nil {
		return true
	}
	#partial switch h.kind {
	case .Tuple:
		return true
	case .Object:
		if _, _, is_arr := get_array_element_type(c, t); is_arr {
			return true
		}
		// Check if object/interface extends Array or ReadonlyArray (e.g. `interface MyArr extends Array<string> {}`).
		if obj := ct.store_object(&c.store, t); obj != nil {
			for bt in ct.object_base_types(&c.store, obj) {
				if _is_valid_rest_param_type(c, bt, depth + 1) {
					return true
				}
			}
		}
		return false
	case .Union:
		if u := ct.store_union(&c.store, t); u != nil {
			for m in u.types {
				if !_is_valid_rest_param_type(c, m, depth + 1) {
					return false
				}
			}
			return true
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, t); inter != nil {
			for m in inter.types {
				if _is_valid_rest_param_type(c, m, depth + 1) {
					return true
				}
			}
		}
		return false
	case .Type_Parameter, .Substitution, .Indexed_Access, .Conditional, .Mapped:
		if base := get_base_constraint_type(c, t); base != ct.TYPE_NONE && base != t && base != ct.TYPE_UNKNOWN {
			return _is_valid_rest_param_type(c, base, depth + 1)
		}
		return false
	}
	return false
}

@(private = "file")
_patch_inferred_generator_symbol_return :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	fn: ^ast.Function_Node,
	gen_t: ct.Type_Id,
	is_method: bool,
) {
	if fn == nil || gen_t == ct.TYPE_NONE || gen_t == ct.TYPE_ERROR {
		return
	}
	sym_id := _node_symbol(c, file_id, fn.id)
	if sym_id == binder.SYMBOL_ID_NONE && is_method {
		f := binder.get_file(c.pb, file_id)
		if f != nil && int(fn.id) < len(f.parents) {
			par_id := f.parents[fn.id]
			if par_id != syntax.NODE_ID_NONE {
				sym_id = _node_symbol(c, file_id, par_id)
			}
		}
	}
	if sym_id == binder.SYMBOL_ID_NONE {
		return
	}
	fn_t := get_type_of_symbol(c, sym_id)
	obj := ct.store_object(&c.store, fn_t)
	if obj == nil {
		return
	}
	sigs := ct.object_call_sigs(&c.store, obj)
	for sid in sigs {
		sig := ct.store_signature(&c.store, sid)
		if sig != nil && sig.decl.file == file_id && (sig.decl.node == fn.id || len(sigs) == 1) {
			sig.return_type = gen_t
			break
		}
	}
}

@(private = "package")
_check_function_body :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	fn: ^ast.Function_Node,
	explicit_ret: ct.Type_Id,
	ctor_class_sym: binder.Symbol_Id = binder.SYMBOL_ID_NONE,
	preserve_this: bool = true,
	inferred_returns: ^[dynamic]ct.Type_Id = nil,
	is_getter: bool = false,
	inferred_yields: ^[dynamic]ct.Type_Id = nil,
) {
	if fn == nil || fn.body == nil {
		return
	}
	is_async := .Async in fn.flags
	is_gen := .Generator in fn.flags

	save_ret := c.cur_return_type
	save_inf := c.cur_inferred_returns
	save_yields := c.cur_inferred_yields
	save_async := c.in_async
	save_gen := c.in_generator
	save_this := c.cur_this_type
	save_non_arrow := c.in_non_arrow_fn
	save_ctor := c.in_constructor_of_class
	save_field_init := c.in_class_field_init
	defer {
		c.cur_return_type = save_ret
		c.cur_inferred_returns = save_inf
		c.cur_inferred_yields = save_yields
		c.in_async = save_async
		c.in_generator = save_gen
		c.cur_this_type = save_this
		c.in_non_arrow_fn = save_non_arrow
		c.in_constructor_of_class = save_ctor
		c.in_class_field_init = save_field_init
	}

	c.cur_return_type = explicit_ret
	c.cur_inferred_returns = inferred_returns
	c.cur_inferred_yields = inferred_yields
	c.in_async = is_async
	c.in_generator = is_gen
	c.in_non_arrow_fn = true
	c.in_constructor_of_class = ctor_class_sym
	c.in_class_field_init = false
	if fn.this_param != nil && fn.this_param.type_annotation != nil {
		c.cur_this_type = get_type_from_type_annotation(c, file_id, fn.this_param.type_annotation)
	} else if !preserve_this {
		c.cur_this_type = ct.TYPE_NONE
	}

	_check_stmt_list(c, file_id, fn.body.statements)

	c.cur_return_type = save_ret
	c.cur_inferred_returns = save_inf
	c.cur_inferred_yields = save_yields
	c.in_async = save_async
	c.in_generator = save_gen
	c.cur_this_type = save_this
	c.in_non_arrow_fn = save_non_arrow
	c.in_constructor_of_class = save_ctor
	c.in_class_field_init = save_field_init

	if is_getter || explicit_ret != ct.TYPE_NONE || c.opts.no_implicit_returns {
		_check_missing_return(c, file_id, fn.span, fn.body.statements, explicit_ret, is_async, is_gen, is_getter)
	}
}

@(private = "package")
_check_return_stmt :: proc(c: ^Checker, file_id: binder.File_Id, s: ^ast.Return_Stmt) {
	if s == nil {
		return
	}
	expected := c.cur_return_type
	if c.in_generator && expected != ct.TYPE_NONE {
		expected = _unwrap_generator_return_type(c, expected, c.in_async)
	} else if c.in_async && expected != ct.TYPE_NONE {
		expected = unwrap_awaited_type(c, expected)
	}

	if s.argument == nil {
		if c.cur_inferred_returns != nil {
			_, _ = append(c.cur_inferred_returns, ct.TYPE_UNDEFINED)
			return
		}
		if expected != ct.TYPE_NONE && !_return_allows_void(c, expected) &&
			(c.opts.strict_null_checks || c.opts.no_implicit_returns || !is_type_assignable_to(c, ct.TYPE_UNDEFINED, expected)) {
			emit_assign_error(c, file_id, s.span, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, ct.TYPE_UNDEFINED, expected, "return_type_mismatch")
		}
		return
	}

	ctx_expected := expected
	if c.in_async && !c.in_generator && expected != ct.TYPE_NONE && expected != ct.TYPE_ANY && expected != ct.TYPE_ERROR &&
		_expr_can_use_promise_like_context(s.argument) {
		// In `async (): Promise<R>`, `return expr` has contextual type `R | PromiseLike<R>`
		// so `return new Promise((resolve) => ...)` infers `T = R` cleanly.
		if pl_t := _make_promise_like_type(c, expected); pl_t != ct.TYPE_NONE {
			ctx_expected, _ = ct.make_union2(&c.store, expected, pl_t)
		}
	}
	arg_t := check_expr(c, file_id, s.argument, ctx_expected)
	if c.cur_inferred_returns != nil {
		_, _ = append(c.cur_inferred_returns, arg_t)
		return
	}
	if expected == ct.TYPE_NONE && c.in_constructor_of_class != binder.SYMBOL_ID_NONE {
		ctor_inst_t := get_declared_type_of_symbol(c, c.in_constructor_of_class)
		if ctor_inst_t != ct.TYPE_NONE && ctor_inst_t != ct.TYPE_ERROR {
			_ = _check_assignable_with_obj_elaboration(c, file_id, s.argument, arg_t, ctor_inst_t, ast.expr_span(s.argument), elaborate_conditional = true)
		}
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
		_ = _check_assignable_with_obj_elaboration(c, file_id, s.argument, check_t, expected, ast.expr_span(s.argument), unwrap_awaited = c.in_async, elaborate_conditional = true)
	}
}

@(private = "file", require_results)
_expr_can_use_promise_like_context :: proc "contextless" (expr: ast.Expr) -> bool {
	if expr == nil {
		return false
	}
	#partial switch _ in expr {
	case ^ast.New_Expr,
	     ^ast.Call_Expr,
	     ^ast.Object_Expr,
	     ^ast.Paren_Expr,
	     ^ast.Conditional_Expr,
	     ^ast.Logical_Expr,
	     ^ast.Sequence_Expr,
	     ^ast.Await_Expr,
	     ^ast.Yield_Expr,
	     ^ast.Ts_As_Expr,
	     ^ast.Ts_Type_Assertion,
	     ^ast.Ts_Non_Null_Expr:
		return true
	}
	return false
}

@(private = "package", require_results)
_unwrap_generator_type_arg :: proc(
	c: ^Checker,
	ret_t: ct.Type_Id,
	arg_index: int,
	is_async: bool,
	depth: int = 0,
) -> ct.Type_Id {
	if ret_t == ct.TYPE_NONE || ret_t == ct.TYPE_ANY || ret_t == ct.TYPE_ERROR || depth >= 8 {
		return ret_t
	}
	h := ct.store_header(&c.store, ret_t)
	if h == nil {
		return ret_t
	}
	if h.kind == .Union {
		u := ct.store_union(&c.store, ret_t)
		if u == nil || len(u.types) == 0 {
			return ret_t
		}
		m_stack: [8]ct.Type_Id = ---
		members, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
		defer if m_heap {
			delete(members, c.heap_alloc)
		}
		out_stack: [8]ct.Type_Id = ---
		out, out_heap := _stack_or_heap_alloc(ct.Type_Id, out_stack[:], len(members), c.heap_alloc)
		defer if out_heap {
			delete(out, c.heap_alloc)
		}
		out_len := 0
		any_unwrapped := false
		for m in members {
			um := _unwrap_generator_type_arg(c, m, arg_index, is_async, depth + 1)
			if um != m {
				any_unwrapped = true
				if out_len < len(out) {
					out[out_len] = um
					out_len += 1
				}
			}
		}
		if any_unwrapped && out_len > 0 {
			res, _ := ct.make_union(&c.store, out[:out_len])
			return res
		}
		return ret_t
	}
	if h.kind != .Object {
		return ret_t
	}
	obj := ct.store_object(&c.store, ret_t)
	if obj == nil {
		return ret_t
	}
	if .Reference in h.object_flags {
		name := atom_str(c, obj.name)
		if name == "Generator" || name == "AsyncGenerator" ||
			name == "Iterator" || name == "AsyncIterator" ||
			name == "IterableIterator" || name == "AsyncIterableIterator" ||
			name == "Iterable" || name == "AsyncIterable" {
			targs := ct.object_type_args(&c.store, obj)
			if arg_index < len(targs) {
				tr := targs[arg_index]
				return unwrap_awaited_type(c, tr) if is_async else tr
			}
			return ct.TYPE_ANY
		}
	}
	ensure_object_members_resolved(c, ret_t)
	obj = ct.store_object(&c.store, ret_t)
	base_types := ct.object_base_types(&c.store, obj)
	if obj != nil && len(base_types) > 0 {
		bases_stack: [8]ct.Type_Id = ---
		bases, bases_heap := _stack_or_heap_copy(base_types, bases_stack[:], c.heap_alloc)
		defer if bases_heap {
			delete(bases, c.heap_alloc)
		}
		for bt in bases {
			unwrapped := _unwrap_generator_type_arg(c, bt, arg_index, is_async, depth + 1)
			if unwrapped != bt {
				return unwrapped
			}
		}
	}
	return ret_t
}

@(private = "file", require_results)
_unwrap_generator_return_type :: proc(
	c: ^Checker,
	ret_t: ct.Type_Id,
	is_async: bool,
	depth: int = 0,
) -> ct.Type_Id {
	return _unwrap_generator_type_arg(c, ret_t, 1, is_async, depth)
}

@(private = "package")
_Jsdoc_Param :: struct {
	name:    string,
	type_id: ct.Type_Id,
}

@(private = "package", require_results)
_is_js_file_id :: #force_inline proc "contextless" (c: ^Checker, file_id: binder.File_Id) -> bool {
	if c == nil || c.prog == nil || int(file_id) >= len(c.prog.files) {
		return false
	}
	meta := c.prog.files[file_id]
	return meta.user_data_host == .None && _is_plain_js_path(meta.path)
}

@(private = "package", require_results)
_param_ident_name :: proc "contextless" (pat: ast.Binding_Pattern) -> (string, bool) {
	#partial switch b in pat {
	case ^ast.Binding_Ident:
		if b != nil {
			return b.name, true
		}
	}
	return "", false
}

@(private = "file")
_Jsdoc_Template_Binding :: struct {
	name:    string,
	type_id: ct.Type_Id,
}

@(private = "file", require_results)
_jsdoc_is_ident_char :: #force_inline proc "contextless" (b: u8) -> bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || (b >= '0' && b <= '9') || b == '_' || b == '$'
}

@(private = "file", require_results)
_find_leading_jsdoc_body :: proc "contextless" (src: string, decl_start: u32) -> (string, bool) {
	pos := int(decl_start)
	if pos > len(src) {
		pos = len(src)
	}
	// Walk back over whitespace and optional `export` / `default` / `async` / `declare` modifiers.
	for _ in 0 ..< 5 {
		for pos > 0 && (src[pos - 1] == ' ' || src[pos - 1] == '\t' || src[pos - 1] == '\n' || src[pos - 1] == '\r') {
			pos -= 1
		}
		if pos >= 7 && src[pos - 7:pos] == "default" && (pos == 7 || !_jsdoc_is_ident_char(src[pos - 8])) {
			pos -= 7
			continue
		}
		if pos >= 7 && src[pos - 7:pos] == "declare" && (pos == 7 || !_jsdoc_is_ident_char(src[pos - 8])) {
			pos -= 7
			continue
		}
		if pos >= 6 && src[pos - 6:pos] == "export" && (pos == 6 || !_jsdoc_is_ident_char(src[pos - 7])) {
			pos -= 6
			continue
		}
		if pos >= 5 && src[pos - 5:pos] == "async" && (pos == 5 || !_jsdoc_is_ident_char(src[pos - 6])) {
			pos -= 5
			continue
		}
		break
	}
	for pos > 0 && (src[pos - 1] == ' ' || src[pos - 1] == '\t' || src[pos - 1] == '\n' || src[pos - 1] == '\r') {
		pos -= 1
	}
	if pos < 5 || src[pos - 2:pos] != "*/" {
		return "", false
	}
	open := pos - 2
	for open >= 3 {
		if src[open - 3:open] == "/**" {
			open -= 3
			break
		}
		if open >= 2 && src[open - 2:open] == "*/" {
			return "", false
		}
		open -= 1
	}
	if open + 3 > pos || src[open:open + 3] != "/**" {
		return "", false
	}
	return src[open + 3:pos - 2], true
}

@(private = "file", require_results)
_jsdoc_read_braced_type :: proc "contextless" (doc: string, start_idx: int) -> (type_raw: string, next_idx: int, ok: bool) {
	i := start_idx
	for i < len(doc) && (doc[i] == ' ' || doc[i] == '\t') {
		i += 1
	}
	if i >= len(doc) || doc[i] != '{' {
		return "", start_idx, false
	}
	depth := 0
	tstart := i + 1
	for i < len(doc) {
		if doc[i] == '{' {
			depth += 1
		} else if doc[i] == '}' {
			depth -= 1
			if depth == 0 {
				return doc[tstart:i], i + 1, true
			}
		}
		i += 1
	}
	return "", start_idx, false
}

@(private = "file", require_results)
_jsdoc_has_matching_outer_delims :: proc "contextless" (s: string, open_ch, close_ch: u8) -> bool {
	if len(s) < 2 || s[0] != open_ch || s[len(s) - 1] != close_ch {
		return false
	}
	depth := 0
	for i in 0 ..< len(s) {
		if s[i] == open_ch {
			depth += 1
		} else if s[i] == close_ch {
			depth -= 1
			if depth == 0 && i < len(s) - 1 {
				return false
			}
		}
	}
	return depth == 0
}

@(private = "file", require_results)
_jsdoc_find_top_level_byte :: proc "contextless" (s: string, needle: u8) -> int {
	brace, angle, paren, brack := 0, 0, 0, 0
	in_quote: u8 = 0
	for i in 0 ..< len(s) {
		ch := s[i]
		if in_quote != 0 {
			if ch == '\\' {
				continue
			}
			if ch == in_quote {
				in_quote = 0
			}
			continue
		}
		if ch == '\'' || ch == '"' {
			in_quote = ch
			continue
		}
		if brace == 0 && angle == 0 && paren == 0 && brack == 0 && ch == needle {
			return i
		}
		switch ch {
		case '{': brace += 1
		case '}': if brace > 0 { brace -= 1 }
		case '<': angle += 1
		case '>': if angle > 0 { angle -= 1 }
		case '(': paren += 1
		case ')': if paren > 0 { paren -= 1 }
		case '[': brack += 1
		case ']': if brack > 0 { brack -= 1 }
		}
	}
	return -1
}

@(private = "file", require_results)
_resolve_jsdoc_object_literal :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	inner: string,
	tparams: []_Jsdoc_Template_Binding,
	depth: int,
) -> ct.Type_Id {
	obj_id, err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	if err != nil {
		return ct.TYPE_NONE
	}
	pos := 0
	for pos < len(inner) {
		// Skip separators, whitespace, and leading JSDoc `*` stars.
		for pos < len(inner) && (inner[pos] == ' ' || inner[pos] == '\t' || inner[pos] == '\n' || inner[pos] == '\r' || inner[pos] == ',' || inner[pos] == ';' || inner[pos] == '*') {
			pos += 1
		}
		if pos >= len(inner) {
			break
		}
		// Find end of this member at nesting depth 0 (`,` or `;` or newline).
		brace, angle, paren, brack := 0, 0, 0, 0
		end := pos
		for end < len(inner) {
			ch := inner[end]
			if brace == 0 && angle == 0 && paren == 0 && brack == 0 && (ch == ',' || ch == ';') {
				break
			}
			switch ch {
			case '{': brace += 1
			case '}': if brace > 0 { brace -= 1 }
			case '<': angle += 1
			case '>': if angle > 0 { angle -= 1 }
			case '(': paren += 1
			case ')': if paren > 0 { paren -= 1 }
			case '[': brack += 1
			case ']': if brack > 0 { brack -= 1 }
			}
			end += 1
		}
		member := strings.trim_space(inner[pos:end])
		pos = end + 1
		if len(member) == 0 {
			continue
		}
		colon := _jsdoc_find_top_level_byte(member, ':')
		if colon < 0 {
			continue
		}
		lhs := strings.trim_space(member[:colon])
		rhs := strings.trim_space(member[colon + 1:])
		flags := ct.Prop_Flags{}
		if strings.has_prefix(lhs, "readonly ") {
			flags += {.Readonly}
			lhs = strings.trim_space(lhs[len("readonly "):])
		}
		if len(lhs) > 0 && lhs[len(lhs) - 1] == '?' {
			flags += {.Optional}
			lhs = strings.trim_space(lhs[:len(lhs) - 1])
		}
		if len(lhs) >= 2 && ((lhs[0] == '\'' && lhs[len(lhs) - 1] == '\'') || (lhs[0] == '"' && lhs[len(lhs) - 1] == '"')) {
			lhs = lhs[1:len(lhs) - 1]
		}
		if len(lhs) == 0 {
			continue
		}
		pt := _resolve_jsdoc_type_expr(c, file_id, rhs, tparams, depth + 1)
		if pt == ct.TYPE_NONE {
			pt = ct.TYPE_ANY
		}
		_ = ct.object_add_prop(&c.store, obj_id, ct.Prop_Info{
			name    = intern_str(c, lhs),
			type_id = pt,
			flags   = flags,
		})
	}
	return obj_id
}

// Scan JSDoc comments in `f` for `@typedef {Type} Name` (or `@typedef {Object} Name` with `@property` tags).
@(private = "file", require_results)
_lookup_jsdoc_typedef :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	target_name: string,
	depth: int,
) -> ct.Type_Id {
	if depth >= 8 || len(target_name) == 0 {
		return ct.TYPE_NONE
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || f.sf == nil {
		return ct.TYPE_NONE
	}
	if f.program != nil && (.Has_Jsdoc not_in f.program.flags) {
		return ct.TYPE_NONE
	}
	src := f.sf.text
	if f.program != nil && len(f.program.comments) > 0 {
		for cm in f.program.comments {
			if .Is_Jsdoc not_in cm.flags {
				continue
			}
			cstart := int(cm.content_span.start)
			cend := int(cm.content_span.end)
			if cstart >= cend || cend > len(src) {
				continue
			}
			comment_body := src[cstart:cend]
			if strings.index_byte(comment_body, '@') < 0 {
				continue
			}
			if found_t := _lookup_jsdoc_typedef_in_block(c, file_id, comment_body, target_name, depth); found_t != ct.TYPE_NONE {
				return found_t
			}
		}
		return ct.TYPE_NONE
	}
	scan := 0
	for scan < len(src) {
		rel := strings.index(src[scan:], "@typedef")
		if rel < 0 {
			break
		}
		td_pos := scan + rel
		scan = td_pos + len("@typedef")
		// Ensure `@typedef` is followed by whitespace or `{`.
		if scan < len(src) && _jsdoc_is_ident_char(src[scan]) {
			continue
		}
		// Find enclosing JSDoc `*/` so we only inspect this comment block.
		close_rel := strings.index(src[scan:], "*/")
		if close_rel < 0 {
			break
		}
		if found_t := _parse_jsdoc_typedef_after_tag(c, file_id, src[scan:scan + close_rel], target_name, depth); found_t != ct.TYPE_NONE {
			return found_t
		}
	}
	return ct.TYPE_NONE
}

@(private = "file", require_results)
_lookup_jsdoc_typedef_in_block :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	comment_body: string,
	target_name: string,
	depth: int,
) -> ct.Type_Id {
	scan := 0
	for scan < len(comment_body) {
		rel := strings.index(comment_body[scan:], "@typedef")
		if rel < 0 {
			break
		}
		scan += rel + len("@typedef")
		if scan < len(comment_body) && _jsdoc_is_ident_char(comment_body[scan]) {
			continue
		}
		if found_t := _parse_jsdoc_typedef_after_tag(c, file_id, comment_body[scan:], target_name, depth); found_t != ct.TYPE_NONE {
			return found_t
		}
	}
	return ct.TYPE_NONE
}

@(private = "file", require_results)
_parse_jsdoc_typedef_after_tag :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	block: string,
	target_name: string,
	depth: int,
) -> ct.Type_Id {
	cur := 0
	type_raw, next_i, has_braced := _jsdoc_read_braced_type(block, cur)
	if has_braced {
		cur = next_i
	}
	for cur < len(block) && (block[cur] == ' ' || block[cur] == '\t') {
		cur += 1
	}
	nstart := cur
	for cur < len(block) && _jsdoc_is_ident_char(block[cur]) {
		cur += 1
	}
	td_name := block[nstart:cur]
	if td_name != target_name {
		return ct.TYPE_NONE
	}

	// Check whether this `@typedef` block defines `@property` / `@prop` tags.
	has_props := strings.contains(block[cur:], "@property") || strings.contains(block[cur:], "@prop")
	if has_props {
		obj_id, err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
		if err != nil {
			return ct.TYPE_NONE
		}
		pi := cur
		for pi < len(block) {
			if block[pi] != '@' {
				pi += 1
				continue
			}
			tstart := pi + 1
			tj := tstart
			for tj < len(block) && ((block[tj] >= 'a' && block[tj] <= 'z') || (block[tj] >= 'A' && block[tj] <= 'Z')) {
				tj += 1
			}
			ptag := block[tstart:tj]
			pi = tj
			if ptag != "property" && ptag != "prop" {
				continue
			}
			ptype_raw, pnext, p_ok := _jsdoc_read_braced_type(block, pi)
			if !p_ok {
				continue
			}
			pi = pnext
			for pi < len(block) && (block[pi] == ' ' || block[pi] == '\t') {
				pi += 1
			}
			pflags := ct.Prop_Flags{}
			if pi < len(block) && block[pi] == '[' {
				pflags += {.Optional}
				pi += 1
			}
			pn_start := pi
			for pi < len(block) && _jsdoc_is_ident_char(block[pi]) {
				pi += 1
			}
			pname := block[pn_start:pi]
			if len(pname) == 0 {
				continue
			}
			pt := _resolve_jsdoc_type_expr(c, file_id, ptype_raw, nil, depth + 1)
			if pt == ct.TYPE_NONE {
				pt = ct.TYPE_ANY
			}
			_ = ct.object_add_prop(&c.store, obj_id, ct.Prop_Info{
				name    = intern_str(c, pname),
				type_id = pt,
				flags   = pflags,
			})
		}
		return obj_id
	}

	if has_braced {
		return _resolve_jsdoc_type_expr(c, file_id, type_raw, nil, depth + 1)
	}
	return ct.TYPE_ANY
}

@(private = "file", require_results)
_resolve_jsdoc_type_expr :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	raw: string,
	tparams: []_Jsdoc_Template_Binding = nil,
	depth: int = 0,
) -> ct.Type_Id {
	if depth >= 8 {
		return ct.TYPE_ANY
	}
	s := strings.trim_space(raw)
	if len(s) == 0 {
		return ct.TYPE_NONE
	}
	for _jsdoc_has_matching_outer_delims(s, '(', ')') {
		s = strings.trim_space(s[1:len(s) - 1])
	}
	if len(s) == 0 {
		return ct.TYPE_NONE
	}

	// Trailing `=` marks an optional Closure/JSDoc type (`number=` -> `number | undefined`).
	if s[len(s) - 1] == '=' {
		inner := _resolve_jsdoc_type_expr(c, file_id, s[:len(s) - 1], tparams, depth + 1)
		if inner != ct.TYPE_NONE {
			u, _ := ct.make_union2(&c.store, inner, ct.TYPE_UNDEFINED)
			return u
		}
		return ct.TYPE_NONE
	}
	// Leading `?` nullable / `!` non-null Closure modifiers.
	if s[0] == '?' && len(s) > 1 {
		inner := _resolve_jsdoc_type_expr(c, file_id, s[1:], tparams, depth + 1)
		if inner != ct.TYPE_NONE {
			u, _ := ct.make_union2(&c.store, inner, ct.TYPE_NULL)
			return u
		}
		return ct.TYPE_NONE
	}
	if s[0] == '!' && len(s) > 1 {
		return _resolve_jsdoc_type_expr(c, file_id, s[1:], tparams, depth + 1)
	}

	// Top-level union split `A | B`.
	if bar := _jsdoc_find_top_level_byte(s, '|'); bar >= 0 {
		parts: [16]ct.Type_Id
		n := 0
		rest := s
		for len(rest) > 0 && n < len(parts) {
			idx := _jsdoc_find_top_level_byte(rest, '|')
			seg := rest if idx < 0 else rest[:idx]
			rest = "" if idx < 0 else rest[idx + 1:]
			t := _resolve_jsdoc_type_expr(c, file_id, seg, tparams, depth + 1)
			if t == ct.TYPE_NONE {
				return ct.TYPE_NONE
			}
			parts[n] = t
			n += 1
		}
		if n > 0 {
			u, _ := ct.make_union(&c.store, parts[:n])
			return u
		}
	}

	// Top-level intersection split `A & B`.
	if amp := _jsdoc_find_top_level_byte(s, '&'); amp >= 0 {
		parts: [16]ct.Type_Id
		n := 0
		rest := s
		for len(rest) > 0 && n < len(parts) {
			idx := _jsdoc_find_top_level_byte(rest, '&')
			seg := rest if idx < 0 else rest[:idx]
			rest = "" if idx < 0 else rest[idx + 1:]
			t := _resolve_jsdoc_type_expr(c, file_id, seg, tparams, depth + 1)
			if t == ct.TYPE_NONE {
				return ct.TYPE_NONE
			}
			parts[n] = t
			n += 1
		}
		if n > 0 {
			inter, _ := ct.make_intersection(&c.store, parts[:n])
			return inter
		}
	}

	// Trailing array shorthand `T[]`.
	if strings.has_suffix(s, "[]") {
		elem := _resolve_jsdoc_type_expr(c, file_id, s[:len(s) - 2], tparams, depth + 1)
		if elem != ct.TYPE_NONE {
			return make_array_type(c, elem, false)
		}
	}

	// Inline object type literal `{ id: number, name: string }`.
	if _jsdoc_has_matching_outer_delims(s, '{', '}') {
		return _resolve_jsdoc_object_literal(c, file_id, s[1:len(s) - 1], tparams, depth + 1)
	}

	// String literal types `'foo'` / `"foo"`.
	if len(s) >= 2 && ((s[0] == '\'' && s[len(s) - 1] == '\'') || (s[0] == '"' && s[len(s) - 1] == '"')) {
		inner := s[1:len(s) - 1]
		lit, _ := ct.make_string_literal(&c.store, intern_str(c, inner), inner)
		return lit
	}

	// Generic type reference `Name<A, B>` (e.g. `Array<number>`, `Promise<string>`, `Record<string, number>`).
	if lt := strings.index_byte(s, '<'); lt > 0 && s[len(s) - 1] == '>' {
		base_name := strings.trim_space(s[:lt])
		args_raw := s[lt + 1:len(s) - 1]
		arg_ids: [8]ct.Type_Id
		arg_n := 0
		rest := args_raw
		for len(rest) > 0 && arg_n < len(arg_ids) {
			comma := _jsdoc_find_top_level_byte(rest, ',')
			seg := rest if comma < 0 else rest[:comma]
			rest = "" if comma < 0 else rest[comma + 1:]
			at := _resolve_jsdoc_type_expr(c, file_id, seg, tparams, depth + 1)
			if at == ct.TYPE_NONE {
				at = ct.TYPE_ANY
			}
			arg_ids[arg_n] = at
			arg_n += 1
		}
		if base_name == "Array" && arg_n == 1 {
			return make_array_type(c, arg_ids[0], false)
		}
		if base_name == "ReadonlyArray" && arg_n == 1 {
			return make_array_type(c, arg_ids[0], true)
		}
		if base_name == "Promise" && arg_n == 1 {
			return make_promise_type(c, arg_ids[0])
		}
		if atom, ok := lookup_pb_atom(c, base_name); ok {
			if sym_id, found := binder.symbol_table_pool_get(&c.pb.tables, c.pb.globals, atom); found {
				base_t := get_declared_type_of_symbol(c, sym_id)
				if base_t != ct.TYPE_NONE && arg_n > 0 {
					inst, _ := ct.make_type_reference(&c.store, base_t, arg_ids[:arg_n])
					return inst
				}
			}
		}
	}

	// Active `@template` type parameters on the enclosing JSDoc block.
	for tp in tparams {
		if tp.name == s {
			return tp.type_id
		}
	}

	switch s {
	case "string":
		return ct.TYPE_STRING
	case "number":
		return ct.TYPE_NUMBER
	case "boolean":
		return ct.TYPE_BOOLEAN
	case "bigint":
		return ct.TYPE_BIGINT
	case "symbol":
		return ct.TYPE_ES_SYMBOL
	case "void":
		return ct.TYPE_VOID
	case "undefined":
		return ct.TYPE_UNDEFINED
	case "null":
		return ct.TYPE_NULL
	case "any", "*", "?":
		return ct.TYPE_ANY
	case "unknown":
		return ct.TYPE_UNKNOWN
	case "never":
		return ct.TYPE_NEVER
	case "object", "Object":
		return ct.TYPE_NON_PRIMITIVE_OBJECT
	case "true":
		return ct.TYPE_TRUE
	case "false":
		return ct.TYPE_FALSE
	}

	if atom, ok := lookup_pb_atom(c, s); ok {
		if f := binder.get_file(c.pb, file_id); f != nil && f.program != nil {
			if local_sym := binder.resolve_name(c.pb, file_id, f.program.id, atom, binder.SYMBOL_TYPE_MASK | {.Class}); local_sym != binder.SYMBOL_ID_NONE {
				return get_declared_type_of_symbol(c, local_sym)
			}
		}
		if sym_id, found := binder.symbol_table_pool_get(&c.pb.tables, c.pb.globals, atom); found {
			return get_declared_type_of_symbol(c, sym_id)
		}
	}

	// File-local `@typedef` lookup.
	return _lookup_jsdoc_typedef(c, file_id, s, depth + 1)
}

// Parse leading JSDoc `/** @type {Type} */` immediately preceding a JS variable declaration.
@(private = "package", require_results)
_lookup_jsdoc_var_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	vd_start: u32,
) -> ct.Type_Id {
	f := binder.get_file(c.pb, file_id)
	if f == nil || f.sf == nil || (f.program != nil && .Has_Jsdoc not_in f.program.flags) {
		return ct.TYPE_NONE
	}
	doc, has_doc := _find_leading_jsdoc_body(f.sf.text, vd_start)
	if !has_doc {
		return ct.TYPE_NONE
	}
	i := 0
	for i < len(doc) {
		if doc[i] != '@' {
			i += 1
			continue
		}
		tstart := i + 1
		j := tstart
		for j < len(doc) && ((doc[j] >= 'a' && doc[j] <= 'z') || (doc[j] >= 'A' && doc[j] <= 'Z')) {
			j += 1
		}
		tag := doc[tstart:j]
		i = j
		if tag != "type" {
			continue
		}
		if type_raw, next_i, ok := _jsdoc_read_braced_type(doc, i); ok {
			i = next_i
			return _resolve_jsdoc_type_expr(c, file_id, type_raw, nil, 0)
		}
	}
	return ct.TYPE_NONE
}

// Parse leading JSDoc `@template`, `@param {Type} name`, and `@returns {Type}` immediately
// preceding `fn_start` in plain `.js` files (never called on `.ts`/`.tsx`/`.svelte`/`.astro`).
@(private = "package", require_results)
_lookup_jsdoc_fn_types :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	fn_start: u32,
	out_params: []_Jsdoc_Param,
) -> (
	param_count: int,
	ret_type: ct.Type_Id,
) {
	ret_type = ct.TYPE_NONE
	f := binder.get_file(c.pb, file_id)
	if f == nil || f.sf == nil || (f.program != nil && .Has_Jsdoc not_in f.program.flags) {
		return 0, ct.TYPE_NONE
	}
	doc, has_doc := _find_leading_jsdoc_body(f.sf.text, fn_start)
	if !has_doc {
		return 0, ct.TYPE_NONE
	}

	// Pass 1: collect `@template [ {Constraint} ] T, U` type parameter declarations.
	tpl_buf: [8]_Jsdoc_Template_Binding
	tpl_count := 0
	{
		i := 0
		for i < len(doc) {
			if doc[i] != '@' {
				i += 1
				continue
			}
			tstart := i + 1
			j := tstart
			for j < len(doc) && ((doc[j] >= 'a' && doc[j] <= 'z') || (doc[j] >= 'A' && doc[j] <= 'Z')) {
				j += 1
			}
			tag := doc[tstart:j]
			i = j
			if tag != "template" {
				continue
			}
			constraint_t := ct.TYPE_NONE
			if c_raw, next_i, has_c := _jsdoc_read_braced_type(doc, i); has_c {
				i = next_i
				constraint_t = _resolve_jsdoc_type_expr(c, file_id, c_raw, tpl_buf[:tpl_count], 0)
			}
			// Read comma-separated template parameter identifiers up to end-of-line or next `@`.
			for i < len(doc) && doc[i] != '\n' && doc[i] != '\r' && doc[i] != '@' {
				for i < len(doc) && (doc[i] == ' ' || doc[i] == '\t' || doc[i] == ',') {
					i += 1
				}
				if i >= len(doc) || doc[i] == '\n' || doc[i] == '\r' || doc[i] == '@' {
					break
				}
				nstart := i
				for i < len(doc) && _jsdoc_is_ident_char(doc[i]) {
					i += 1
				}
				tp_name := doc[nstart:i]
				if len(tp_name) == 0 {
					break
				}
				if tpl_count < len(tpl_buf) {
					if tp_id, tp_err := ct.make_type_param(&c.store, binder.SYMBOL_ID_NONE, intern_str(c, tp_name), constraint_t, ct.TYPE_NONE, false, false); tp_err == nil {
						tpl_buf[tpl_count] = _Jsdoc_Template_Binding{name = tp_name, type_id = tp_id}
						tpl_count += 1
					}
				}
			}
		}
	}

	// If called immediately after `_build_signature_from_parts` for this JS function (e.g. from
	// `symbols.odin:_build_function_node_signature`), attach the `@template` type parameters
	// directly onto that signature so call-site generic inference works end-to-end.
	if tpl_count > 0 && ct.store_sig_count(&c.store) > 1 {
		last_sig := ct.store_signature(&c.store, ct.Sig_Id(ct.store_sig_count(&c.store) - 1))
		if last_sig != nil && len(last_sig.type_params) == 0 && last_sig.decl.file == file_id &&
			last_sig.decl.node != syntax.NODE_ID_NONE && int(last_sig.decl.node) < len(f.nodes) {
			if fn_node, is_fn := f.nodes[last_sig.decl.node].(^ast.Function_Node); is_fn && fn_node != nil && fn_node.span.start == fn_start {
				if tp_slice, alloc_err := make([]ct.Type_Id, tpl_count, c.store.arena_alloc); alloc_err == nil {
					for ti in 0 ..< tpl_count {
						tp_slice[ti] = tpl_buf[ti].type_id
					}
					last_sig.type_params = tp_slice
				}
			}
		}
	}

	// Pass 2: scan `@param {T} name` and `@returns {T}` / `@return {T}` tags.
	tparams := tpl_buf[:tpl_count]
	i := 0
	for i < len(doc) {
		if doc[i] != '@' {
			i += 1
			continue
		}
		tag_start := i + 1
		j := tag_start
		for j < len(doc) && ((doc[j] >= 'a' && doc[j] <= 'z') || (doc[j] >= 'A' && doc[j] <= 'Z')) {
			j += 1
		}
		tag := doc[tag_start:j]
		i = j
		if tag != "param" && tag != "returns" && tag != "return" {
			continue
		}
		type_raw, next_i, ok_braced := _jsdoc_read_braced_type(doc, i)
		if !ok_braced {
			continue
		}
		i = next_i
		resolved := _resolve_jsdoc_type_expr(c, file_id, type_raw, tparams, 0)
		if resolved == ct.TYPE_NONE {
			continue
		}
		if tag == "returns" || tag == "return" {
			ret_type = resolved
			continue
		}
		// `@param`: read identifier (or `[name]`).
		for i < len(doc) && (doc[i] == ' ' || doc[i] == '\t') {
			i += 1
		}
		if i < len(doc) && doc[i] == '[' {
			i += 1
		}
		nstart := i
		for i < len(doc) && _jsdoc_is_ident_char(doc[i]) {
			i += 1
		}
		pname := doc[nstart:i]
		if len(pname) > 0 && param_count < len(out_params) {
			out_params[param_count] = _Jsdoc_Param{name = pname, type_id = resolved}
			param_count += 1
		}
	}
	return param_count, ret_type
}

@(private = "package")
_check_missing_return :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	span: sp.Span,
	stmts: []ast.Stmt,
	return_type: ct.Type_Id,
	is_async: bool,
	is_gen: bool = false,
	is_getter: bool = false,
) {
	if is_getter {
		if !stmt_list_terminates_with_flow(c, file_id, stmts) {
			emit_diag(
				c,
				file_id,
				span,
				diag.DIAG_T_RETURN_MISSING,
				"getter_must_return",
				"return value",
				"implicit end of getter",
			)
		}
		return
	}
	eff_ret := return_type
	if is_gen && eff_ret != ct.TYPE_NONE {
		if gen_ret, found_gen := _try_unwrap_generator_type_arg(c, eff_ret, 1, is_async); found_gen {
			eff_ret = gen_ret
		} else {
			// Generator return types such as `{}`, `Object`, `Iterable<T>`, or `unknown` do not
			// constrain `TReturn` to a non-void value (matching tsgo `unwrapReturnType`).
			eff_ret = ct.TYPE_VOID
		}
	} else if is_async && eff_ret != ct.TYPE_NONE {
		eff_ret = unwrap_awaited_type(c, eff_ret)
	}
	needs_return := return_type != ct.TYPE_NONE && !_return_allows_void(c, eff_ret)
	if needs_return && !c.opts.strict_null_checks && !c.opts.no_implicit_returns {
		// Under `!strictNullChecks` (without `noImplicitReturns`), TS2355 only fires when a
		// function has zero explicit return statements; conditional returns do not trigger TS2366.
		if _stmts_have_any_return(stmts) {
			return
		}
	}
	if !needs_return && c.opts.no_implicit_returns {
		// TS7030: Not all code paths return a value.
		// Skip `: any`, `: void`, `: undefined`, `: error` (preserves Astro lowered `(): any {}`).
		ef := ct.store_flags(&c.store, eff_ret) if eff_ret != ct.TYPE_NONE else ct.Type_Flags{}
		if (ef & ct.Type_Flags{.Void, .Any, .Undefined, .Error_Flag}) == {} {
			if _stmts_have_value_return(stmts) {
				needs_return = true
			}
		}
	}
	if !needs_return {
		return
	}
	if !stmt_list_terminates_with_flow(c, file_id, stmts) {
		exp_str := type_string(c, return_type) if return_type != ct.TYPE_NONE else "return value"
		emit_diag(
			c,
			file_id,
			span,
			diag.DIAG_T_RETURN_MISSING,
			"return_missing",
			exp_str,
			"implicit end of function",
		)
	}
}

@(private = "file", require_results)
_stmts_have_value_return :: proc(stmts: []ast.Stmt) -> bool {
	for s in stmts {
		if _stmt_has_value_return(s) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_stmt_has_value_return :: proc(stmt: ast.Stmt) -> bool {
	if stmt == nil {
		return false
	}
	#partial switch s in stmt {
	case ^ast.Return_Stmt:
		return s != nil && s.argument != nil
	case ^ast.Block_Stmt:
		return s != nil && _stmts_have_value_return(s.body)
	case ^ast.If_Stmt:
		return s != nil && (_stmt_has_value_return(s.consequent) || _stmt_has_value_return(s.alternate))
	case ^ast.While_Stmt:
		return s != nil && _stmt_has_value_return(s.body)
	case ^ast.Do_While_Stmt:
		return s != nil && _stmt_has_value_return(s.body)
	case ^ast.For_Stmt:
		return s != nil && _stmt_has_value_return(s.body)
	case ^ast.For_In_Stmt:
		return s != nil && _stmt_has_value_return(s.body)
	case ^ast.For_Of_Stmt:
		return s != nil && _stmt_has_value_return(s.body)
	case ^ast.Labeled_Stmt:
		return s != nil && _stmt_has_value_return(s.body)
	case ^ast.With_Stmt:
		return s != nil && _stmt_has_value_return(s.body)
	case ^ast.Switch_Stmt:
		if s == nil {
			return false
		}
		for cs in s.cases {
			if cs != nil && _stmts_have_value_return(cs.consequent) {
				return true
			}
		}
	case ^ast.Try_Stmt:
		if s == nil {
			return false
		}
		if s.block != nil && _stmts_have_value_return(s.block.body) {
			return true
		}
		if s.handler != nil && s.handler.body != nil && _stmts_have_value_return(s.handler.body.body) {
			return true
		}
		if s.finalizer != nil && _stmts_have_value_return(s.finalizer.body) {
			return true
		}
	}
	return false
}

// TS2677: A type predicate's type must be assignable to its parameter's type.
@(private = "file")
_check_type_predicate_assignability :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	fn: ^ast.Function_Node,
	tp: ^ast.Ts_Type_Predicate,
) {
	if c.diags == nil || _should_suppress_diags_for_file(c, file_id) || tp == nil || tp.type_annotation == nil {
		return
	}
	pred_t := get_type_from_type_annotation(c, file_id, tp.type_annotation)
	if pred_t == ct.TYPE_NONE || pred_t == ct.TYPE_ERROR {
		return
	}

	param_t := ct.TYPE_NONE
	switch pn in tp.parameter_name {
	case ^ast.Ts_This_Type:
		// TypeScript deliberately skips TS2677 assignability checks for `this is X` and
		// `asserts this is X` (e.g. `hasValue(): this is { value: T }` on `class Box<T>`),
		// because narrowing intersects `this` with `X` at call sites.
		return
	case ^ast.Ident_Name:
		if pn != nil && fn.params != nil {
			for &p in fn.params.items {
				if bi, ok := p.pattern.(^ast.Binding_Ident); ok && bi != nil && bi.name == pn.name {
					if sym_id := _node_symbol(c, file_id, p.id); sym_id != binder.SYMBOL_ID_NONE && int(sym_id) < len(c.symbol_types) && c.symbol_types[sym_id] != ct.TYPE_NONE {
						param_t = c.symbol_types[sym_id]
					} else {
						param_t = get_type_from_type_annotation(c, file_id, p.type_annotation)
					}
					break
				}
			}
		}
	}
	if param_t == ct.TYPE_NONE || param_t == ct.TYPE_ERROR {
		return
	}
	if !is_type_assignable_to(c, pred_t, param_t) {
		emit_assign_error(c, file_id, tp.span, diag.DIAG_T_TYPE_PREDICATE_ASSIGN, pred_t, param_t, "type_predicate_not_assignable")
	}
}

// TS1064: The return type of an async function or method must be the global `Promise<T>` type.
@(private = "file", require_results)
_is_valid_async_return_type :: proc(c: ^Checker, t: ct.Type_Id, depth: int = 0) -> bool {
	if t == ct.TYPE_NONE || t == ct.TYPE_ERROR || depth >= 8 {
		return true
	}
	_ensure_globals_cached(c)
	if c.global_promise_sym == binder.SYMBOL_ID_NONE {
		return true
	}
	h := ct.store_header(&c.store, t)
	if h == nil {
		return true
	}
	#partial switch h.kind {
	case .Object:
		return h.symbol == c.global_promise_sym ||
			(c.global_promise_like_sym != binder.SYMBOL_ID_NONE && h.symbol == c.global_promise_like_sym)
	case .Type_Parameter:
		if con := get_type_param_constraint(c, t); con != ct.TYPE_NONE {
			return _is_valid_async_return_type(c, con, depth + 1)
		}
		return false
	case .Union:
		u := ct.store_union(&c.store, t)
		if u == nil || len(u.types) == 0 {
			return false
		}
		for m in u.types {
			if !_is_valid_async_return_type(c, m, depth + 1) {
				return false
			}
		}
		return true
	case .Intersection:
		inter := ct.store_intersection(&c.store, t)
		if inter == nil {
			return false
		}
		for m in inter.types {
			if _is_valid_async_return_type(c, m, depth + 1) {
				return true
			}
		}
		return false
	}
	return false
}

@(private = "package", require_results)
_erase_sig_type_params_to_any :: proc(c: ^Checker, sig_id: ct.Sig_Id) -> ct.Sig_Id {
	sig := ct.store_signature(&c.store, sig_id)
	if sig == nil || len(sig.type_params) == 0 {
		return sig_id
	}
	tp_stack: [8]ct.Type_Id = ---
	tps, tp_heap := _stack_or_heap_copy(sig.type_params, tp_stack[:], c.heap_alloc)
	defer if tp_heap {
		delete(tps, c.heap_alloc)
	}
	any_stack: [8]ct.Type_Id = ---
	anys, any_heap := _stack_or_heap_alloc(ct.Type_Id, any_stack[:], len(tps), c.heap_alloc)
	defer if any_heap {
		delete(anys, c.heap_alloc)
	}
	for i in 0 ..< len(anys) {
		anys[i] = ct.TYPE_ANY
	}
	mapper, m_err := ct.make_array_mapper(&c.store, tps, anys)
	if m_err != nil || mapper == ct.MAPPER_ID_NONE {
		return sig_id
	}
	return instantiate_signature(c, sig_id, mapper, true)
}

// TS2394: Verify every preceding overload signature is compatible with the implementation signature.
@(private = "file")
_check_function_overloads_compat :: proc(c: ^Checker, file_id: binder.File_Id, fn: ^ast.Function_Node) {
	fn_sym := _node_symbol(c, file_id, fn.id)
	if fn_sym == binder.SYMBOL_ID_NONE {
		return
	}
	canon_sym := binder.get_canonical_symbol(c.pb, fn_sym)
	sym := binder.get_symbol(c.pb, canon_sym)
	if sym == nil || !binder.symbol_has_multiple_decls(sym) {
		return
	}

	has_overloads := false
	it1 := binder.symbol_decl_iter(c.pb, sym)
	for ref in binder.symbol_decl_next(&it1) {
		f := binder.get_file(c.pb, ref.file)
		if f == nil || int(ref.node) >= len(f.nodes) {
			continue
		}
		if ov, ok := f.nodes[ref.node].(^ast.Function_Node); ok && ov != nil && ov.body == nil {
			has_overloads = true
			break
		}
	}
	if !has_overloads {
		return
	}

	impl_sig := _build_function_node_signature(c, file_id, fn, false)
	if _is_catchall_impl_sig(c, impl_sig) {
		return
	}
	erased_impl := ct.SIG_ID_NONE

	// Reuse pre-built overload signatures from the function symbol's call_sigs when available.
	fn_t := get_type_of_symbol(c, canon_sym)
	prebuilt_sigs: []ct.Sig_Id
	if fn_obj := ct.store_object(&c.store, fn_t); fn_obj != nil {
		prebuilt_sigs = ct.object_call_sigs(&c.store, fn_obj)
	}

	it2 := binder.symbol_decl_iter(c.pb, sym)
	for ref in binder.symbol_decl_next(&it2) {
		f := binder.get_file(c.pb, ref.file)
		if f == nil || int(ref.node) >= len(f.nodes) {
			continue
		}
		ov, ok := f.nodes[ref.node].(^ast.Function_Node)
		if !ok || ov == nil || ov.body != nil {
			continue
		}
		ov_sig := _find_prebuilt_sig_for_node(c, prebuilt_sigs, ref.file, ov.id)
		if ov_sig == ct.SIG_ID_NONE {
			ov_sig = _build_function_node_signature(c, ref.file, ov, false)
		}
		if !_is_impl_compatible_with_overload(c, impl_sig, ov_sig, false, false, &erased_impl) {
			err_span := ov.span if ref.file == file_id else fn.span
			emit_diag(c, file_id, err_span, diag.DIAG_T_OVERLOAD_INCOMPATIBLE, "overload_incompatible")
			break
		}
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
// Parameter Ordering (TS1016), `using` Disposability (TS2850), & Unused Bindings (TS6133)
// =============================================================================

// TS1016: A required parameter cannot follow an optional parameter.
@(private = "package")
_check_formal_params_order :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	params: ^ast.Formal_Parameters,
) {
	if params == nil || len(params.items) < 2 {
		return
	}
	seen_optional := false
	for &p in params.items {
		if .Optional in p.flags {
			seen_optional = true
		} else if p.initializer != nil {
			// Parameters with default initializers are optional in TypeScript and may follow `?` params
			// or precede required params without triggering TS1016.
		} else if seen_optional {
			emit_diag(
				c,
				file_id,
				p.span,
				diag.DIAG_T_INVALID_OPTIONAL_OR_DEFINITE,
				"required_after_optional",
				"optional parameter",
				"required parameter",
			)
			return
		}
	}
}

// =============================================================================
// Parameter Initializer Self/Forward Reference Checks (TS2372 / TS2373)
// =============================================================================

_Param_Ref_Ctx :: struct {
	own_syms:       []binder.Symbol_Id,
	bound_so_far:   ^[dynamic; 16]binder.Symbol_Id,
	later_syms:     []binder.Symbol_Id,
	earlier_names:  []string,
	body_var_names: []string,
}

@(private = "package")
_check_enclosing_fn_expr_param_refs_on_first_stmt :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	stmt: ast.Stmt,
) {
	f := binder.get_file(c.pb, file_id)
	if f == nil {
		return
	}
	sid := ast.stmt_id(stmt)
	if sid == syntax.NODE_ID_NONE || int(sid) >= len(f.parents) {
		return
	}
	par_id := f.parents[sid]
	if par_id == syntax.NODE_ID_NONE || int(par_id) >= len(f.nodes) {
		return
	}
	fb, is_fb := f.nodes[par_id].(^ast.Function_Body)
	if !is_fb || fb == nil || len(fb.statements) == 0 || ast.stmt_id(fb.statements[0]) != sid {
		return
	}
	if int(par_id) >= len(f.parents) {
		return
	}
	gp_id := f.parents[par_id]
	if gp_id == syntax.NODE_ID_NONE || int(gp_id) >= len(f.nodes) {
		return
	}
	#partial switch fn in f.nodes[gp_id] {
	case ^ast.Arrow_Function_Expr:
		if fn != nil && fn.params != nil {
			if int(gp_id) < len(f.parents) {
				if _, is_vd := f.nodes[f.parents[gp_id]].(^ast.Variable_Declarator); is_vd {
					return
				}
			}
			_check_param_initializer_refs(c, file_id, fn.params, fb)
		}
	}
}

@(private = "package")
_check_param_initializer_refs :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	params: ^ast.Formal_Parameters,
	body: ^ast.Function_Body = nil,
) {
	if params == nil || len(params.items) == 0 {
		return
	}
	// Fast path: skip if no parameter has an initializer or a binding pattern (0 cost on 95%+ functions).
	has_init_or_pat := false
	for &p in params.items {
		if p.initializer != nil {
			has_init_or_pat = true
			break
		}
		if p.pattern != nil {
			if _, is_bi := p.pattern.(^ast.Binding_Ident); !is_bi {
				has_init_or_pat = true
				break
			}
		}
	}
	if !has_init_or_pat {
		return
	}

	own_syms: [dynamic; 16]binder.Symbol_Id
	bound_so_far: [dynamic; 16]binder.Symbol_Id
	later_syms: [dynamic; 32]binder.Symbol_Id
	earlier_names: [dynamic; 16]string
	body_var_names: [dynamic; 16]string
	// Body-hoisted `var` collisions in parameter initializers (TS2373) only apply when
	// downleveling parameter initializers to pre-ES2020 targets.
	if body != nil && c.opts.target < .ES2020 {
		_collect_body_hoisted_var_names(body.statements, &body_var_names)
	}

	for &p, idx in params.items {
		_, is_simple_bi := p.pattern.(^ast.Binding_Ident)
		if p.initializer == nil && is_simple_bi {
			_collect_pattern_ident_names(p.pattern, &earlier_names)
			continue
		}
		clear(&own_syms)
		clear(&bound_so_far)
		clear(&later_syms)
		_collect_param_binding_syms(c, file_id, p.pattern, p.id, &own_syms)
		for j in idx + 1 ..< len(params.items) {
			_collect_param_binding_syms(c, file_id, params.items[j].pattern, params.items[j].id, &later_syms)
		}
		if params.rest != nil && params.rest.rest != nil {
			_collect_param_binding_syms(c, file_id, params.rest.rest.argument, params.rest.id, &later_syms)
		}
		if len(own_syms) > 0 || len(later_syms) > 0 || len(body_var_names) > 0 {
			ctx := _Param_Ref_Ctx{
				own_syms       = own_syms[:],
				bound_so_far   = &bound_so_far,
				later_syms     = later_syms[:],
				earlier_names  = earlier_names[:],
				body_var_names = body_var_names[:],
			}
			if p.initializer != nil {
				_scan_param_init_expr(c, file_id, p.initializer, &ctx)
			}
			if !is_simple_bi {
				_scan_param_pattern_exprs(c, file_id, p.pattern, &ctx)
			}
		}
		_collect_pattern_ident_names(p.pattern, &earlier_names)
	}
}

@(private = "file")
_collect_body_hoisted_var_names :: proc(stmts: []ast.Stmt, out: ^[dynamic; $N]string) {
	for s in stmts {
		_collect_stmt_hoisted_var_names(s, out)
	}
}

@(private = "package")
_collect_stmt_hoisted_var_names :: proc(stmt: ast.Stmt, out: ^[dynamic; $N]string) {
	if stmt == nil || len(out^) >= cap(out^) {
		return
	}
	#partial switch s in stmt {
	case ^ast.Variable_Declaration:
		if s != nil && s.kind == .Var {
			for &d in s.declarations {
				_collect_pattern_ident_names(d.binding, out)
			}
		}
	case ^ast.Block_Stmt:
		if s != nil {
			_collect_body_hoisted_var_names(s.body, out)
		}
	case ^ast.If_Stmt:
		if s != nil {
			_collect_stmt_hoisted_var_names(s.consequent, out)
			_collect_stmt_hoisted_var_names(s.alternate, out)
		}
	case ^ast.For_Stmt:
		if s != nil {
			if vd, ok := s.init.(^ast.Variable_Declaration); ok {
				_collect_stmt_hoisted_var_names(vd, out)
			}
			_collect_stmt_hoisted_var_names(s.body, out)
		}
	case ^ast.For_In_Stmt:
		if s != nil {
			if vd, ok := s.left.(^ast.Variable_Declaration); ok {
				_collect_stmt_hoisted_var_names(vd, out)
			}
			_collect_stmt_hoisted_var_names(s.body, out)
		}
	case ^ast.For_Of_Stmt:
		if s != nil {
			if vd, ok := s.left.(^ast.Variable_Declaration); ok {
				_collect_stmt_hoisted_var_names(vd, out)
			}
			_collect_stmt_hoisted_var_names(s.body, out)
		}
	case ^ast.While_Stmt:
		if s != nil {
			_collect_stmt_hoisted_var_names(s.body, out)
		}
	case ^ast.Do_While_Stmt:
		if s != nil {
			_collect_stmt_hoisted_var_names(s.body, out)
		}
	case ^ast.Switch_Stmt:
		if s != nil {
			for cs in s.cases {
				if cs != nil {
					_collect_body_hoisted_var_names(cs.consequent, out)
				}
			}
		}
	case ^ast.Try_Stmt:
		if s != nil {
			if s.block != nil {
				_collect_body_hoisted_var_names(s.block.body, out)
			}
			if s.handler != nil && s.handler.body != nil {
				_collect_body_hoisted_var_names(s.handler.body.body, out)
			}
			if s.finalizer != nil {
				_collect_body_hoisted_var_names(s.finalizer.body, out)
			}
		}
	case ^ast.Labeled_Stmt:
		if s != nil {
			_collect_stmt_hoisted_var_names(s.body, out)
		}
	}
}

@(private = "package")
_collect_pattern_ident_names :: proc(pat: ast.Binding_Pattern, out: ^[dynamic; $N]string) {
	if pat == nil || len(out^) >= cap(out^) {
		return
	}
	switch p in pat {
	case ^ast.Invalid_Binding:
		return
	case ^ast.Binding_Ident:
		if p != nil && len(out^) < cap(out^) {
			append(out, p.name)
		}
	case ^ast.Assignment_Pattern:
		if p != nil {
			_collect_pattern_ident_names(p.left, out)
		}
	case ^ast.Object_Pattern:
		if p != nil {
			for &prop in p.properties {
				_collect_pattern_ident_names(prop.value, out)
			}
			if p.rest != nil {
				_collect_pattern_ident_names(p.rest.argument, out)
			}
		}
	case ^ast.Array_Pattern:
		if p != nil {
			for raw_el in p.elements {
				if el_pat, ok := raw_el.(ast.Binding_Pattern); ok {
					_collect_pattern_ident_names(el_pat, out)
				}
			}
			if p.rest != nil {
				_collect_pattern_ident_names(p.rest.argument, out)
			}
		}
	}
}

@(private = "file")
_scan_param_pattern_exprs :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	pat: ast.Binding_Pattern,
	ctx: ^_Param_Ref_Ctx,
) {
	if pat == nil {
		return
	}
	switch p in pat {
	case ^ast.Invalid_Binding:
		return
	case ^ast.Binding_Ident:
		if p != nil && ctx.bound_so_far != nil && len(ctx.bound_so_far^) < cap(ctx.bound_so_far^) {
			if sym_id := _node_symbol(c, file_id, p.id); sym_id != binder.SYMBOL_ID_NONE {
				append(ctx.bound_so_far, binder.get_canonical_symbol(c.pb, sym_id))
			}
		}
		return
	case ^ast.Assignment_Pattern:
		if p != nil {
			// Evaluate default initializer BEFORE recording left-hand bindings so `{ a = a }`
			// is flagged while `{ a = 0, b = a }` allows referencing `a` in `b`'s initializer.
			_scan_param_init_expr(c, file_id, p.right, ctx)
			_scan_param_pattern_exprs(c, file_id, p.left, ctx)
		}
	case ^ast.Object_Pattern:
		if p != nil {
			for &prop in p.properties {
				if prop.computed {
					if ke, ok := ast.property_key_as_expr(ast.binding_property_key(&prop)); ok {
						_scan_param_init_expr(c, file_id, ke, ctx)
					}
				}
				_scan_param_pattern_exprs(c, file_id, prop.value, ctx)
			}
			if p.rest != nil {
				_scan_param_pattern_exprs(c, file_id, p.rest.argument, ctx)
			}
		}
	case ^ast.Array_Pattern:
		if p != nil {
			for raw_el in p.elements {
				if el_pat, ok := raw_el.(ast.Binding_Pattern); ok {
					_scan_param_pattern_exprs(c, file_id, el_pat, ctx)
				}
			}
			if p.rest != nil {
				_scan_param_pattern_exprs(c, file_id, p.rest.argument, ctx)
			}
		}
	}
}

@(private = "package")
_collect_param_binding_syms :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	pat: ast.Binding_Pattern,
	owner_node: syntax.Node_Id,
	out: ^[dynamic; $N]binder.Symbol_Id,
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
		sym_id := _node_symbol(c, file_id, p.id)
		if sym_id == binder.SYMBOL_ID_NONE && owner_node != syntax.NODE_ID_NONE {
			sym_id = _node_symbol(c, file_id, owner_node)
		}
		if sym_id != binder.SYMBOL_ID_NONE && len(out^) < cap(out^) {
			append(out, binder.get_canonical_symbol(c.pb, sym_id))
		}
	case ^ast.Assignment_Pattern:
		if p != nil {
			_collect_param_binding_syms(c, file_id, p.left, owner_node, out)
		}
	case ^ast.Object_Pattern:
		if p == nil {
			return
		}
		for &prop in p.properties {
			_collect_param_binding_syms(c, file_id, prop.value, syntax.NODE_ID_NONE, out)
		}
		if p.rest != nil {
			_collect_param_binding_syms(c, file_id, p.rest.argument, syntax.NODE_ID_NONE, out)
		}
	case ^ast.Array_Pattern:
		if p == nil {
			return
		}
		for raw_el in p.elements {
			if el_pat, ok := raw_el.(ast.Binding_Pattern); ok {
				_collect_param_binding_syms(c, file_id, el_pat, syntax.NODE_ID_NONE, out)
			}
		}
		if p.rest != nil {
			_collect_param_binding_syms(c, file_id, p.rest.argument, syntax.NODE_ID_NONE, out)
		}
	}
}

@(private = "file")
_scan_param_init_expr :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	expr: ast.Expr,
	ctx: ^_Param_Ref_Ctx,
) {
	if expr == nil {
		return
	}
	#partial switch e in expr {
	case ^ast.Ident_Ref:
		if e == nil {
			return
		}
		if atom, ok := lookup_pb_atom(c, e.name); ok {
			sym_id := binder.resolve_name(c.pb, file_id, e.id, atom, binder.SYMBOL_VALUE_MASK | {.Alias})
			if sym_id != binder.SYMBOL_ID_NONE {
				canon := binder.get_canonical_symbol(c.pb, sym_id)
				if ctx.bound_so_far != nil {
					for s in ctx.bound_so_far^ {
						if s == canon {
							return
						}
					}
				}
				for s in ctx.own_syms {
					if s == canon {
						emit_diag(c, file_id, e.span, diag.DIAG_T_DEFINITE_ASSIGNMENT, "param_self_reference", "initialized value", e.name)
						return
					}
				}
				for s in ctx.later_syms {
					if s == canon {
						emit_diag(c, file_id, e.span, diag.DIAG_T_DEFINITE_ASSIGNMENT, "param_forward_reference", "earlier parameter", e.name)
						return
					}
				}
			}
		}
		if len(ctx.body_var_names) > 0 {
			is_earlier := false
			for en in ctx.earlier_names {
				if en == e.name {
					is_earlier = true
					break
				}
			}
			if !is_earlier {
				for bn in ctx.body_var_names {
					if bn == e.name {
						emit_diag(c, file_id, e.span, diag.DIAG_T_DEFINITE_ASSIGNMENT, "param_forward_reference", "earlier parameter", e.name)
						return
					}
				}
			}
		}
	case ^ast.Function_Node, ^ast.Arrow_Function_Expr:
		// Nested function/arrow bodies execute lazily (deferred); references inside them are valid.
		return
	case ^ast.Class_Node:
		if e == nil {
			return
		}
		_scan_param_init_expr(c, file_id, e.super_class, ctx)
		if e.body != nil {
			for elem in e.body.body {
				#partial switch el in elem {
				case ^ast.Property_Definition:
					if el != nil {
						if .Computed in el.flags {
							if ke, ok := ast.property_key_as_expr(el.key); ok {
								_scan_param_init_expr(c, file_id, ke, ctx)
							}
						}
						if (.Static in el.flags) && el.value != nil {
							_scan_param_init_expr(c, file_id, el.value, ctx)
						}
					}
				case ^ast.Accessor_Property:
					if el != nil {
						if .Computed in el.flags {
							if ke, ok := ast.property_key_as_expr(el.key); ok {
								_scan_param_init_expr(c, file_id, ke, ctx)
							}
						}
						if (.Static in el.flags) && el.value != nil {
							_scan_param_init_expr(c, file_id, el.value, ctx)
						}
					}
				case ^ast.Method_Definition:
					if el != nil && (.Computed in el.flags) {
						if ke, ok := ast.property_key_as_expr(el.key); ok {
							_scan_param_init_expr(c, file_id, ke, ctx)
						}
					}
				}
			}
		}
	case ^ast.Paren_Expr:
		if e != nil {
			_scan_param_init_expr(c, file_id, e.expression, ctx)
		}
	case ^ast.Unary_Expr:
		if e != nil {
			_scan_param_init_expr(c, file_id, e.argument, ctx)
		}
	case ^ast.Update_Expr:
		if e != nil {
			if se, ok := _simple_assign_target_as_expr(e.argument); ok {
				_scan_param_init_expr(c, file_id, se, ctx)
			}
		}
	case ^ast.Binary_Expr:
		if e != nil {
			_scan_param_init_expr(c, file_id, e.left, ctx)
			_scan_param_init_expr(c, file_id, e.right, ctx)
		}
	case ^ast.Logical_Expr:
		if e != nil {
			_scan_param_init_expr(c, file_id, e.left, ctx)
			_scan_param_init_expr(c, file_id, e.right, ctx)
		}
	case ^ast.Conditional_Expr:
		if e != nil {
			_scan_param_init_expr(c, file_id, e.test, ctx)
			_scan_param_init_expr(c, file_id, e.consequent, ctx)
			_scan_param_init_expr(c, file_id, e.alternate, ctx)
		}
	case ^ast.Assignment_Expr:
		if e != nil {
			_scan_param_init_expr(c, file_id, e.right, ctx)
		}
	case ^ast.Sequence_Expr:
		if e != nil {
			for sub in e.expressions {
				_scan_param_init_expr(c, file_id, sub, ctx)
			}
		}
	case ^ast.Static_Member_Expr:
		if e != nil {
			_scan_param_init_expr(c, file_id, e.object, ctx)
		}
	case ^ast.Computed_Member_Expr:
		if e != nil {
			_scan_param_init_expr(c, file_id, e.object, ctx)
			_scan_param_init_expr(c, file_id, e.expression, ctx)
		}
	case ^ast.Private_Field_Expr:
		if e != nil {
			_scan_param_init_expr(c, file_id, e.object, ctx)
		}
	case ^ast.Chain_Expr:
		if e != nil {
			switch ce in e.expression {
			case ^ast.Static_Member_Expr:
				_scan_param_init_expr(c, file_id, ce, ctx)
			case ^ast.Computed_Member_Expr:
				_scan_param_init_expr(c, file_id, ce, ctx)
			case ^ast.Private_Field_Expr:
				_scan_param_init_expr(c, file_id, ce, ctx)
			case ^ast.Call_Expr:
				_scan_param_init_expr(c, file_id, ce, ctx)
			case ^ast.Ts_Non_Null_Expr:
				_scan_param_init_expr(c, file_id, ce, ctx)
			}
		}
	case ^ast.Call_Expr:
		if e != nil {
			_scan_param_init_expr(c, file_id, e.callee, ctx)
			for arg in e.arguments {
				if ae, ok := ast.argument_as_expr(arg); ok {
					_scan_param_init_expr(c, file_id, ae, ctx)
				} else if sp_arg, is_sp := arg.(^ast.Spread_Element); is_sp && sp_arg != nil {
					_scan_param_init_expr(c, file_id, sp_arg.argument, ctx)
				}
			}
		}
	case ^ast.New_Expr:
		if e != nil {
			_scan_param_init_expr(c, file_id, e.callee, ctx)
			for arg in e.arguments {
				if ae, ok := ast.argument_as_expr(arg); ok {
					_scan_param_init_expr(c, file_id, ae, ctx)
				} else if sp_arg, is_sp := arg.(^ast.Spread_Element); is_sp && sp_arg != nil {
					_scan_param_init_expr(c, file_id, sp_arg.argument, ctx)
				}
			}
		}
	case ^ast.Array_Expr:
		if e != nil {
			for raw_el in e.elements {
				if ae, ok := ast.array_elem_as_expr(raw_el); ok {
					_scan_param_init_expr(c, file_id, ae, ctx)
				} else if sp_el, is_sp := raw_el.(^ast.Spread_Element); is_sp && sp_el != nil {
					_scan_param_init_expr(c, file_id, sp_el.argument, ctx)
				}
			}
		}
	case ^ast.Object_Expr:
		if e != nil {
			for prop in e.properties {
				#partial switch pr in prop {
				case ^ast.Object_Property:
					if pr != nil {
						if .Computed in pr.flags {
							if ke, ok := ast.property_key_as_expr(pr.key); ok {
								_scan_param_init_expr(c, file_id, ke, ctx)
							}
						}
						_scan_param_init_expr(c, file_id, pr.value, ctx)
					}
				case ^ast.Object_Method_Property:
					if pr != nil && (.Computed in pr.flags) {
						if ke, ok := ast.property_key_as_expr(pr.key); ok {
							_scan_param_init_expr(c, file_id, ke, ctx)
						}
					}
				case ^ast.Spread_Element:
					if pr != nil {
						_scan_param_init_expr(c, file_id, pr.argument, ctx)
					}
				}
			}
		}
	case ^ast.Template_Literal:
		if e != nil {
			for sub in e.expressions {
				_scan_param_init_expr(c, file_id, sub, ctx)
			}
		}
	case ^ast.Tagged_Template_Expr:
		if e != nil {
			_scan_param_init_expr(c, file_id, e.tag, ctx)
			if e.quasi != nil {
				for sub in e.quasi.expressions {
					_scan_param_init_expr(c, file_id, sub, ctx)
				}
			}
		}
	case ^ast.Await_Expr:
		if e != nil {
			_scan_param_init_expr(c, file_id, e.argument, ctx)
		}
	case ^ast.Yield_Expr:
		if e != nil {
			_scan_param_init_expr(c, file_id, e.argument, ctx)
		}
	case ^ast.Ts_As_Expr:
		if e != nil {
			_scan_param_init_expr(c, file_id, e.expression, ctx)
		}
	case ^ast.Ts_Satisfies_Expr:
		if e != nil {
			_scan_param_init_expr(c, file_id, e.expression, ctx)
		}
	case ^ast.Ts_Type_Assertion:
		if e != nil {
			_scan_param_init_expr(c, file_id, e.expression, ctx)
		}
	case ^ast.Ts_Non_Null_Expr:
		if e != nil {
			_scan_param_init_expr(c, file_id, e.expression, ctx)
		}
	}
}

@(private = "file", require_results)
_simple_assign_target_as_expr :: proc "contextless" (target: ast.Simple_Assign_Target) -> (ast.Expr, bool) {
	#partial switch t in target {
	case ^ast.Ident_Ref:
		return t, t != nil
	case ^ast.Static_Member_Expr:
		return t, t != nil
	case ^ast.Computed_Member_Expr:
		return t, t != nil
	case ^ast.Private_Field_Expr:
		return t, t != nil
	case ^ast.Ts_Non_Null_Expr:
		return t, t != nil
	}
	return nil, false
}

@(private = "file", require_results)
_try_unwrap_generator_type_arg :: proc(
	c: ^Checker,
	ret_t: ct.Type_Id,
	arg_index: int,
	is_async: bool,
	depth: int = 0,
) -> (ct.Type_Id, bool) {
	if ret_t == ct.TYPE_NONE || ret_t == ct.TYPE_ANY || ret_t == ct.TYPE_ERROR || depth >= 8 {
		return ct.TYPE_ANY, false
	}
	h := ct.store_header(&c.store, ret_t)
	if h == nil || h.kind != .Object {
		return ct.TYPE_NONE, false
	}
	obj := ct.store_object(&c.store, ret_t)
	if obj == nil {
		return ct.TYPE_NONE, false
	}
	if .Reference in h.object_flags {
		name := atom_str(c, obj.name)
		if name == "Generator" || name == "AsyncGenerator" ||
			name == "Iterator" || name == "AsyncIterator" ||
			name == "IterableIterator" || name == "AsyncIterableIterator" ||
			name == "Iterable" || name == "AsyncIterable" {
			targs := ct.object_type_args(&c.store, obj)
			if arg_index < len(targs) {
				tr := targs[arg_index]
				// For AsyncGenerator<TYield, TReturn, TNext>, TYield (0) and TReturn (1) are awaited
				// by the async generator protocol, whereas TNext (2) is passed directly into `.next(...)`.
				return unwrap_awaited_type(c, tr) if (is_async && arg_index != 2) else tr, true
			}
			return ct.TYPE_ANY, true
		}
	}
	ensure_object_members_resolved(c, ret_t)
	obj = ct.store_object(&c.store, ret_t)
	base_types := ct.object_base_types(&c.store, obj)
	if obj != nil && len(base_types) > 0 {
		bases_stack: [8]ct.Type_Id = ---
		bases, bases_heap := _stack_or_heap_copy(base_types, bases_stack[:], c.heap_alloc)
		defer if bases_heap {
			delete(bases, c.heap_alloc)
		}
		for bt in bases {
			if unwrapped, ok := _try_unwrap_generator_type_arg(c, bt, arg_index, is_async, depth + 1); ok {
				return unwrapped, true
			}
		}
	}
	return ct.TYPE_NONE, false
}

// TS2322 / TS2741: Verify that a generator instantiation `Generator<Y, R, N>` is assignable
// to the generator function's explicit return type annotation (matching tsgo).
@(private = "file")
_check_generator_return_type_compat :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	span: sp.Span,
	explicit_ret: ct.Type_Id,
	is_async: bool,
) {
	yield_t, has_y := _try_unwrap_generator_type_arg(c, explicit_ret, 0, is_async)
	if !has_y {
		yield_t = ct.TYPE_ANY
	}
	ret_t, has_r := _try_unwrap_generator_type_arg(c, explicit_ret, 1, is_async)
	if !has_r {
		ret_t = yield_t
	}
	next_t, has_n := _try_unwrap_generator_type_arg(c, explicit_ret, 2, is_async)
	if !has_n {
		next_t = ct.TYPE_UNKNOWN
	}
	gen_inst := ct.TYPE_NONE
	primary_name := "AsyncGenerator" if is_async else "Generator"
	has_primary := false
	if atom, ok := lookup_pb_atom(c, primary_name); ok {
		if _, found := binder.symbol_table_pool_get(&c.pb.tables, c.pb.globals, atom); found {
			has_primary = true
		}
	}
	if has_primary {
		gen_inst = make_generator_type(c, yield_t, ret_t, next_t, is_async)
	} else {
		iter_name := "AsyncIterableIterator" if is_async else "IterableIterator"
		if atom, ok := lookup_pb_atom(c, iter_name); ok {
			if sym_id, found := binder.symbol_table_pool_get(&c.pb.tables, c.pb.globals, atom); found {
				if target := get_declared_type_of_symbol(c, sym_id); target != ct.TYPE_NONE && target != ct.TYPE_ERROR {
					args := [1]ct.Type_Id{yield_t}
					if ref, err := ct.make_type_reference(&c.store, target, args[:]); err == nil && ref != ct.TYPE_NONE {
						gen_inst = ref
					}
				}
			}
		}
		if gen_inst == ct.TYPE_NONE {
			gen_inst = make_generator_type(c, yield_t, ret_t, next_t, is_async)
		}
	}
	if gen_inst == ct.TYPE_ANY || gen_inst == ct.TYPE_NONE || gen_inst == ct.TYPE_ERROR {
		return
	}
	_ = check_type_assignable_to(c, gen_inst, explicit_ret, file_id, span)
}

@(private = "file", require_results)
_stmts_have_any_return :: proc(stmts: []ast.Stmt) -> bool {
	for s in stmts {
		if _stmt_has_any_return(s) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_stmt_has_any_return :: proc(stmt: ast.Stmt) -> bool {
	if stmt == nil {
		return false
	}
	#partial switch s in stmt {
	case ^ast.Return_Stmt:
		return s != nil
	case ^ast.Block_Stmt:
		return s != nil && _stmts_have_any_return(s.body)
	case ^ast.If_Stmt:
		return s != nil && (_stmt_has_any_return(s.consequent) || _stmt_has_any_return(s.alternate))
	case ^ast.While_Stmt:
		return s != nil && _stmt_has_any_return(s.body)
	case ^ast.Do_While_Stmt:
		return s != nil && _stmt_has_any_return(s.body)
	case ^ast.For_Stmt:
		return s != nil && _stmt_has_any_return(s.body)
	case ^ast.For_In_Stmt:
		return s != nil && _stmt_has_any_return(s.body)
	case ^ast.For_Of_Stmt:
		return s != nil && _stmt_has_any_return(s.body)
	case ^ast.Labeled_Stmt:
		return s != nil && _stmt_has_any_return(s.body)
	case ^ast.With_Stmt:
		return s != nil && _stmt_has_any_return(s.body)
	case ^ast.Switch_Stmt:
		if s == nil {
			return false
		}
		for cs in s.cases {
			if cs != nil && _stmts_have_any_return(cs.consequent) {
				return true
			}
		}
	case ^ast.Try_Stmt:
		if s == nil {
			return false
		}
		if s.block != nil && _stmts_have_any_return(s.block.body) {
			return true
		}
		if s.handler != nil && s.handler.body != nil && _stmts_have_any_return(s.handler.body.body) {
			return true
		}
		if s.finalizer != nil && _stmts_have_any_return(s.finalizer.body) {
			return true
		}
	}
	return false
}

// =============================================================================
// Final Parity Helpers (Expando Functions, Default-Init Params, Async PromiseLike,
// Destructuring Accessibility/Void/Widening, ES Class Decorators, Export/Iterable)
// =============================================================================

@(private = "package", require_results)
_is_expando_candidate_fn :: proc(c: ^Checker, init_expr: ast.Expr, ann_t: ct.Type_Id) -> bool {
	if init_expr == nil {
		return false
	}
	unw := ast.expr_without_parens(init_expr)
	is_fn_lit := false
	#partial switch _ in unw {
	case ^ast.Arrow_Function_Expr, ^ast.Function_Node:
		is_fn_lit = true
	}
	if !is_fn_lit {
		return false
	}
	// If explicitly annotated as a callable object with zero properties, do NOT allow expando augmentation.
	if ann_t != ct.TYPE_NONE && ct.store_kind(&c.store, ann_t) == .Object {
		ensure_object_members_resolved(c, ann_t)
		if aobj := ct.store_object(&c.store, ann_t); aobj != nil && len(ct.object_props(&c.store, aobj)) == 0 {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_extract_expando_key_atom :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	lhs_expr: ast.Assign_Target,
	var_name: string,
) -> (str.Atom, bool) {
	#partial switch lhs in lhs_expr {
	case ^ast.Static_Member_Expr:
		if lhs != nil && !lhs.optional {
			if ir, ok := ast.expr_without_parens(lhs.object).(^ast.Ident_Ref); ok && ir != nil && ir.name == var_name && len(lhs.property.name) > 0 {
				return intern_str(c, lhs.property.name), true
			}
		}
	case ^ast.Computed_Member_Expr:
		if lhs != nil && !lhs.optional {
			if ir, ok := ast.expr_without_parens(lhs.object).(^ast.Ident_Ref); ok && ir != nil && ir.name == var_name {
				unw_key := ast.expr_without_parens(lhs.expression)
				#partial switch ke in unw_key {
				case ^ast.String_Literal:
					if ke != nil {
						return intern_str(c, string(ke.value)), true
					}
				case ^ast.Numeric_Literal:
					if ke != nil {
						lt, _ := ct.make_number_literal(&c.store, ke.value)
						if ld := ct.store_literal(&c.store, lt); ld != nil {
							return intern_str(c, ld.raw_text), true
						}
					}
				case ^ast.Template_Literal:
					if ke != nil && len(ke.expressions) == 0 && len(ke.quasis) == 1 {
						return intern_str(c, string(ke.quasis[0].cooked)), true
					}
				case ^ast.Ident_Ref:
					if ke != nil {
						save_diags := c.diags
						c.diags = nil
						c.flow_state.eval_depth += 1
						kt := check_expr(c, file_id, lhs.expression)
						c.flow_state.eval_depth -= 1
						c.diags = save_diags
						if kt != ct.TYPE_NONE && kt != ct.TYPE_ANY && kt != ct.TYPE_ERROR {
							if ct.store_kind(&c.store, kt) == .Unique_Symbol {
								if sa := _unique_symbol_key_atom(c, kt); sa != str.ATOM_NONE {
									return sa, true
								}
							} else if ld := ct.store_literal(&c.store, kt); ld != nil {
								if ld.kind == .String {
									return ld.str_atom, true
								}
								if ld.kind == .Number {
									return intern_str(c, ld.raw_text), true
								}
							}
						}
					}
				}
			}
		}
	}
	return str.ATOM_NONE, false
}

@(private = "file")
_collect_expando_props_after_node :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	decl_node_id: syntax.Node_Id,
	var_name: string,
	ann_t: ct.Type_Id,
	expando_props: ^[dynamic; 16]ct.Prop_Info,
) {
	f := binder.get_file(c.pb, file_id)
	if f == nil || decl_node_id == syntax.NODE_ID_NONE || int(decl_node_id) >= len(f.parents) {
		return
	}
	stmt_node_id := decl_node_id
	par_id := f.parents[stmt_node_id]
	if par_id != syntax.NODE_ID_NONE && int(par_id) < len(f.nodes) {
		if _, is_exp := f.nodes[par_id].(^ast.Export_Declaration); is_exp {
			stmt_node_id = par_id
			if int(stmt_node_id) < len(f.parents) {
				par_id = f.parents[stmt_node_id]
			} else {
				return
			}
		}
	}
	if par_id == syntax.NODE_ID_NONE || int(par_id) >= len(f.nodes) {
		return
	}
	sib_stmts: []ast.Stmt
	#partial switch par in f.nodes[par_id] {
	case ^ast.Block_Stmt:
		if par != nil {
			sib_stmts = par.body
		}
	case ^ast.Function_Body:
		if par != nil {
			sib_stmts = par.statements
		}
	case ^ast.Program:
		if par != nil {
			sib_stmts = par.body
		}
	case ^ast.Switch_Case:
		if par != nil {
			sib_stmts = par.consequent
		}
	}
	if len(sib_stmts) < 2 {
		return
	}
	my_idx := -1
	for st, idx in sib_stmts {
		if ast.stmt_id(st) == stmt_node_id {
			my_idx = idx
			break
		}
	}
	if my_idx < 0 || my_idx + 1 >= len(sib_stmts) {
		return
	}

	stmt_loop: for i in my_idx + 1 ..< len(sib_stmts) {
		#partial switch st in sib_stmts[i] {
		case ^ast.Return_Stmt, ^ast.Throw_Stmt:
			break stmt_loop
		case ^ast.Expr_Stmt:
			if st != nil {
				_collect_expando_from_stmt_expr(c, file_id, st.expression, var_name, ann_t, expando_props)
			}
		case ^ast.Variable_Declaration:
			if st != nil {
				for &d in st.declarations {
					if d.init != nil {
						_collect_expando_from_stmt_expr(c, file_id, d.init, var_name, ann_t, expando_props)
					}
				}
			}
		case ^ast.Export_Declaration:
			if st != nil && st.declaration != nil {
				if vd_stmt, is_vd := st.declaration.(^ast.Variable_Declaration); is_vd && vd_stmt != nil {
					for &d in vd_stmt.declarations {
						if d.init != nil {
							_collect_expando_from_stmt_expr(c, file_id, d.init, var_name, ann_t, expando_props)
						}
					}
				}
			}
		}
	}
}

@(private = "file", require_results)
_stmt_expando_is_type_assertion :: proc "contextless" (expr: ast.Expr) -> bool {
	if expr == nil {
		return false
	}
	#partial switch e in ast.expr_without_parens(expr) {
	case ^ast.Ts_As_Expr, ^ast.Ts_Type_Assertion:
		return e != nil
	}
	return false
}

@(private = "file", require_results)
_stmt_expando_widen_unique_symbol :: proc(c: ^Checker, t: ct.Type_Id, depth: int = 0) -> ct.Type_Id {
	if t == ct.TYPE_NONE || depth >= 8 {
		return t
	}
	k := ct.store_kind(&c.store, t)
	if k == .Unique_Symbol {
		return ct.TYPE_ES_SYMBOL
	}
	if k == .Union {
		u := ct.store_union(&c.store, t)
		if u == nil || len(u.types) == 0 {
			return t
		}
		has_usym := false
		for m in u.types {
			if ct.store_kind(&c.store, m) == .Unique_Symbol {
				has_usym = true
				break
			}
		}
		if !has_usym {
			return t
		}
		snap_stack: [16]ct.Type_Id = ---
		snap, snap_heap := _stack_or_heap_copy(u.types, snap_stack[:], c.heap_alloc)
		defer if snap_heap {
			delete(snap, c.heap_alloc)
		}
		for &m in snap {
			m = _stmt_expando_widen_unique_symbol(c, m, depth + 1)
		}
		res, _ := ct.make_union(&c.store, snap)
		return res
	}
	return t
}

@(private = "file")
_collect_expando_from_stmt_expr :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	expr: ast.Expr,
	var_name: string,
	ann_t: ct.Type_Id,
	expando_props: ^[dynamic; 16]ct.Prop_Info,
) {
	cur := ast.expr_without_parens(expr)
	for _ in 0 ..< 8 {
		ae, is_ae := cur.(^ast.Assignment_Expr)
		if !is_ae || ae == nil || ae.op != .Assign {
			return
		}
		if prop_atom, key_ok := _extract_expando_key_atom(c, file_id, ae.left, var_name); key_ok && prop_atom != str.ATOM_NONE {
			prop_ctx := ct.TYPE_NONE
			if ann_t != ct.TYPE_NONE {
				if ap, found := get_property_of_type(c, ann_t, prop_atom); found {
					prop_ctx = ap.type_id
				}
			}
			save_diags := c.diags
			c.diags = nil
			c.flow_state.eval_depth += 1
			rhs_t := check_expr(c, file_id, ae.right, prop_ctx)
			c.flow_state.eval_depth -= 1
			c.diags = save_diags
			if prop_ctx == ct.TYPE_NONE {
				rhs_t = widen_fresh_type(c, rhs_t)
				if !_stmt_expando_is_type_assertion(ae.right) {
					rhs_t = _stmt_expando_widen_unique_symbol(c, rhs_t)
				}
			}
			replaced := false
			for &ep in expando_props {
				if ep.name == prop_atom {
					ep.type_id = rhs_t
					replaced = true
					break
				}
			}
			if !replaced && len(expando_props) < cap(expando_props) {
				append(expando_props, ct.Prop_Info{
					name    = prop_atom,
					type_id = rhs_t,
				})
			}
		}
		cur = ast.expr_without_parens(ae.right)
	}
}

@(private = "file")
_attach_computed_expando_props_to_fn_decl :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	fn: ^ast.Function_Node,
) {
	if fn == nil || fn.name == nil {
		return
	}
	sym_id := _node_symbol(c, file_id, fn.id)
	if sym_id == binder.SYMBOL_ID_NONE {
		return
	}
	canon_sym := binder.get_canonical_symbol(c.pb, sym_id)
	if canon_sym == binder.SYMBOL_ID_NONE || int(canon_sym) >= len(c.symbol_types) {
		return
	}
	expando_props: [dynamic; 16]ct.Prop_Info
	_collect_expando_props_after_node(c, file_id, fn.id, fn.name.name, ct.TYPE_NONE, &expando_props)
	if len(expando_props) == 0 {
		return
	}
	cur_t := get_type_of_symbol(c, canon_sym)
	if cur_t == ct.TYPE_NONE || cur_t == ct.TYPE_ERROR || cur_t == ct.TYPE_ANY {
		return
	}
	// Only rebuild if at least one collected expando prop is not yet present on `cur_t`.
	needs_merge := false
	for ep in expando_props {
		if _, found := get_property_of_type(c, cur_t, ep.name); !found {
			needs_merge = true
			break
		}
	}
	if !needs_merge {
		return
	}
	merged_t := _combine_callable_with_expando_props(c, cur_t, expando_props[:])
	c.symbol_types[canon_sym] = merged_t
}

@(private = "package")
_collect_expando_fn_props :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	vd: ^ast.Variable_Declaration,
	var_name: string,
	ann_t: ct.Type_Id,
	expando_props: ^[dynamic; 16]ct.Prop_Info,
) {
	if vd == nil {
		return
	}
	_collect_expando_props_after_node(c, file_id, vd.id, var_name, ann_t, expando_props)
}

@(private = "package", require_results)
_make_prelim_expando_fn_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	init_expr: ast.Expr,
	expando_props: []ct.Prop_Info,
) -> ct.Type_Id {
	prelim_id, err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	if err != nil {
		return ct.TYPE_ANY
	}
	mb := member_builder_push(c)
	defer member_builder_pop(c, mb)
	unw := ast.expr_without_parens(init_expr)
	#partial switch fn in unw {
	case ^ast.Function_Node:
		if fn != nil {
			sig_id := _build_signature_from_parts(c, file_id, fn.id, fn.type_parameters, fn.this_param, fn.params, fn.return_type, false, false)
			if sig := ct.store_signature(&c.store, sig_id); sig != nil && fn.return_type == nil {
				sig.return_type = ct.TYPE_ANY
			}
			member_builder_add_call_sig(c, mb, sig_id)
		}
	case ^ast.Arrow_Function_Expr:
		if fn != nil {
			sig_id := _build_signature_from_parts(c, file_id, fn.id, fn.type_parameters, nil, fn.params, fn.return_type, false, false)
			if sig := ct.store_signature(&c.store, sig_id); sig != nil && fn.return_type == nil {
				sig.return_type = ct.TYPE_ANY
			}
			member_builder_add_call_sig(c, mb, sig_id)
		}
	}
	for ep in expando_props {
		member_builder_add_prop(c, mb, ep)
	}
	member_builder_freeze(c, prelim_id, mb)
	return prelim_id
}

@(private = "package", require_results)
_combine_callable_with_expando_props :: proc(
	c: ^Checker,
	init_t: ct.Type_Id,
	expando_props: []ct.Prop_Info,
) -> ct.Type_Id {
	if init_t == ct.TYPE_NONE || init_t == ct.TYPE_ERROR || init_t == ct.TYPE_ANY || len(expando_props) == 0 {
		return init_t
	}
	if ct.store_kind(&c.store, init_t) != .Object {
		return init_t
	}
	init_obj := ct.store_object(&c.store, init_t)
	if init_obj == nil || len(ct.object_call_sigs(&c.store, init_obj)) == 0 {
		return init_t
	}
	// Construct combined callable+expando-properties anonymous object.
	comb_id, err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	if err != nil {
		return init_t
	}
	init_obj = ct.store_object(&c.store, init_t)
	if init_obj == nil {
		return init_t
	}
	mb := member_builder_push(c)
	defer member_builder_pop(c, mb)
	for sig_id in ct.object_call_sigs(&c.store, init_obj) {
		member_builder_add_call_sig(c, mb, sig_id)
	}
	for sig_id in ct.object_construct_sigs(&c.store, init_obj) {
		member_builder_add_construct_sig(c, mb, sig_id)
	}
	for p in ct.object_props(&c.store, init_obj) {
		member_builder_add_prop(c, mb, p)
	}
	for ep in expando_props {
		member_builder_add_prop(c, mb, ep)
	}
	member_builder_freeze(c, comb_id, mb)
	return comb_id
}

@(private = "package")
_maybe_refine_never_fn_init :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	init_expr: ast.Expr,
	init_t: ct.Type_Id,
) -> bool {
	if init_expr == nil || ct.store_kind(&c.store, init_t) != .Object {
		return false
	}
	body: ^ast.Function_Body
	is_async := false
	is_gen := false
	has_ret_ann := false
	#partial switch fn in ast.expr_without_parens(init_expr) {
	case ^ast.Arrow_Function_Expr:
		if fn == nil {
			return false
		}
		has_ret_ann = fn.return_type != nil
		is_async = .Async in fn.flags
		body, _ = fn.body.(^ast.Function_Body)
	case ^ast.Function_Node:
		if fn == nil {
			return false
		}
		has_ret_ann = fn.return_type != nil
		is_async = .Async in fn.flags
		is_gen = .Generator in fn.flags
		body = fn.body
	case:
		return false
	}
	if has_ret_ann || is_gen || body == nil || len(body.statements) == 0 {
		return false
	}
	if _stmts_have_any_return(body.statements) {
		return false
	}
	if !stmt_list_terminates_with_flow(c, file_id, body.statements) {
		return false
	}
	obj := ct.store_object(&c.store, init_t)
	if obj == nil {
		return false
	}
	sigs := ct.object_call_sigs(&c.store, obj)
	if len(sigs) != 1 {
		return false
	}
	if sig := ct.store_signature(&c.store, sigs[0]); sig != nil {
		never_ret := make_promise_type(c, ct.TYPE_NEVER) if is_async else ct.TYPE_NEVER
		if sig.return_type == ct.TYPE_VOID || (is_async && unwrap_awaited_type(c, sig.return_type) == ct.TYPE_VOID) {
			sig.return_type = never_ret
			return true
		}
	}
	return false
}

@(private = "package", require_results)
_type_contains_void :: proc(c: ^Checker, t: ct.Type_Id) -> bool {
	if t == ct.TYPE_VOID {
		return true
	}
	if ct.store_kind(&c.store, t) == .Union {
		if u := ct.store_union(&c.store, t); u != nil {
			for m in u.types {
				if m == ct.TYPE_VOID {
					return true
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
_type_includes_undefined :: proc(c: ^Checker, t: ct.Type_Id) -> bool {
	if t == ct.TYPE_UNDEFINED || t == ct.TYPE_VOID || t == ct.TYPE_ANY || t == ct.TYPE_UNKNOWN {
		return true
	}
	if ct.store_kind(&c.store, t) == .Union {
		if u := ct.store_union(&c.store, t); u != nil {
			for m in u.types {
				if m == ct.TYPE_UNDEFINED || m == ct.TYPE_VOID {
					return true
				}
			}
		}
	}
	return false
}

@(private = "package", require_results)
_strip_undefined_for_default :: proc(c: ^Checker, t: ct.Type_Id) -> ct.Type_Id {
	if t == ct.TYPE_UNDEFINED {
		return ct.TYPE_NEVER
	}
	if c.opts.strict_null_checks {
		k := ct.store_kind(&c.store, t)
		if k == .Indexed_Access || k == .Type_Parameter || k == .Conditional || k == .Substitution {
			base := _resolve_deferred_property_base(c, t)
			if base == ct.TYPE_NONE || base == t {
				base = get_base_constraint_type(c, t)
			}
			if base != ct.TYPE_NONE && base != t {
				if stripped := _strip_undefined_for_default(c, base); stripped != base {
					inter, _ := ct.make_intersection2(&c.store, t, ct.TYPE_EMPTY_OBJECT)
					return inter
				}
			}
		}
	}
	if ct.store_kind(&c.store, t) != .Union {
		return t
	}
	u := ct.store_union(&c.store, t)
	if u == nil || len(u.types) == 0 {
		return t
	}
	has_undef := false
	for m in u.types {
		if m == ct.TYPE_UNDEFINED {
			has_undef = true
			break
		}
	}
	if !has_undef {
		return t
	}
	kept_stack: [16]ct.Type_Id = ---
	kept, kept_heap := _stack_or_heap_alloc(ct.Type_Id, kept_stack[:], len(u.types), c.heap_alloc)
	defer if kept_heap {
		delete(kept, c.heap_alloc)
	}
	u_stack: [16]ct.Type_Id = ---
	u_copy, u_heap := _stack_or_heap_copy(u.types, u_stack[:], c.heap_alloc)
	defer if u_heap {
		delete(u_copy, c.heap_alloc)
	}
	n := 0
	for m in u_copy {
		if m != ct.TYPE_UNDEFINED && n < len(kept) {
			sm := _strip_undefined_for_default(c, m)
			if sm != ct.TYPE_NEVER {
				kept[n] = sm
				n += 1
			}
		}
	}
	if n == 0 {
		return ct.TYPE_NEVER
	}
	res, _ := ct.make_union(&c.store, kept[:n])
	return res
}

@(private = "file", require_results)
_strip_undefined_from_type :: proc(c: ^Checker, t: ct.Type_Id) -> ct.Type_Id {
	if t == ct.TYPE_UNDEFINED {
		return ct.TYPE_UNDEFINED
	}
	if ct.store_kind(&c.store, t) != .Union {
		return t
	}
	u := ct.store_union(&c.store, t)
	if u == nil || len(u.types) == 0 {
		return t
	}
	has_undef := false
	for m in u.types {
		if m == ct.TYPE_UNDEFINED {
			has_undef = true
			break
		}
	}
	if !has_undef {
		return t
	}
	kept_stack: [16]ct.Type_Id = ---
	kept, kept_heap := _stack_or_heap_alloc(ct.Type_Id, kept_stack[:], len(u.types), c.heap_alloc)
	defer if kept_heap {
		delete(kept, c.heap_alloc)
	}
	n := 0
	for m in u.types {
		if m != ct.TYPE_UNDEFINED && n < len(kept) {
			kept[n] = m
			n += 1
		}
	}
	if n == 0 {
		return t
	}
	res, _ := ct.make_union(&c.store, kept[:n])
	return res
}

@(private = "file", require_results)
_make_promise_like_type :: proc(c: ^Checker, elem_t: ct.Type_Id) -> ct.Type_Id {
	_ensure_globals_cached(c)
	if c.global_promise_like_sym == binder.SYMBOL_ID_NONE {
		return ct.TYPE_NONE
	}
	pl_decl := get_declared_type_of_symbol(c, c.global_promise_like_sym)
	if pl_decl == ct.TYPE_NONE || pl_decl == ct.TYPE_ERROR {
		return ct.TYPE_NONE
	}
	args := [1]ct.Type_Id{elem_t}
	ref, _ := ct.make_type_reference(&c.store, pl_decl, args[:])
	return ref
}

@(private = "package", require_results)
_is_builtin_type_keyword_name :: proc "contextless" (name: string) -> bool {
	switch name {
	case "string", "number", "boolean", "symbol", "bigint", "void", "never", "unknown", "any", "object", "undefined", "null":
		return true
	}
	return false
}

