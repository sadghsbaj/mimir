#+vet explicit-allocators
// Call and new expressions, overload/signature collection, bind/call/apply, and mixin constructs.
package checker

import "core:mem"
import "mimir:ast"
import "mimir:diag"
import sp "mimir:span"
import "mimir:str"
import "mimir:syntax"
import binder "mimir_check:binder"
import program "mimir_check:program"
import ct "mimir_check:types"

// =============================================================================
// Call & New Expressions (Overloads, Generic Inference, Contextual Arguments)
// =============================================================================

@(private = "file", require_results)
_try_check_iife_call :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Call_Expr,
	contextual: ct.Type_Id,
) -> (ct.Type_Id, bool) {
	if e == nil || e.optional || e.type_arguments != nil {
		return ct.TYPE_NONE, false
	}
	callee := ast.expr_without_parens(e.callee)
	if callee == nil {
		return ct.TYPE_NONE, false
	}

	decl_node: syntax.Node_Id
	tparams: ^ast.Ts_Type_Parameter_Declaration
	this_param: ^ast.Ts_This_Parameter
	formal_params: ^ast.Formal_Parameters
	return_type: ast.Ts_Type
	body_block: ^ast.Function_Body
	body_expr: ast.Expr
	is_async := false
	is_gen := false
	is_arrow := false

	#partial switch fn in callee {
	case ^ast.Arrow_Function_Expr:
		if fn == nil || fn.type_parameters != nil || fn.params == nil {
			return ct.TYPE_NONE, false
		}
		decl_node = fn.id
		tparams = fn.type_parameters
		formal_params = fn.params
		return_type = fn.return_type
		switch b in fn.body {
		case ^ast.Function_Body:
			body_block = b
		case ast.Expr:
			body_expr = b
		}
		is_async = .Async in fn.flags
		is_arrow = true
	case ^ast.Function_Node:
		if fn == nil || fn.type_parameters != nil || fn.params == nil {
			return ct.TYPE_NONE, false
		}
		decl_node = fn.id
		tparams = fn.type_parameters
		this_param = fn.this_param
		formal_params = fn.params
		return_type = fn.return_type
		body_block = fn.body
		is_async = .Async in fn.flags
		is_gen = .Generator in fn.flags
	case:
		return ct.TYPE_NONE, false
	}

	if (contextual == ct.TYPE_NONE || return_type != nil) && _all_formal_params_annotated(formal_params) {
		return ct.TYPE_NONE, false
	}
	has_spread_arg := false
	for arg in e.arguments {
		if _, is_spread := arg.(^ast.Spread_Element); is_spread {
			has_spread_arg = true
			break
		}
	}
	// If there is a spread argument and the IIFE has NO rest parameter and no unannotated params, let normal call handle it.
	if has_spread_arg && formal_params.rest == nil && _all_formal_params_annotated(formal_params) {
		return ct.TYPE_NONE, false
	}

	n_args := len(e.arguments)
	arg_stack: [8]ct.Type_Id = ---
	arg_types, arg_heap := _stack_or_heap_alloc(ct.Type_Id, arg_stack[:], n_args, c.heap_alloc)
	defer if arg_heap {
		delete(arg_types, c.heap_alloc)
	}
	ctx_params_dyn, _ := make([dynamic]ct.Param_Info, 0, n_args + 2, c.heap_alloc)
	defer delete(ctx_params_dyn)

	has_ctx_rest := false
	for arg, i in e.arguments {
		if sp_el, is_sp := arg.(^ast.Spread_Element); is_sp && sp_el != nil {
			st := check_expr(c, file_id, sp_el.argument)
			arg_types[i] = st
			elem_t := ct.TYPE_ANY
			if arr_el, _, is_arr := get_array_element_type(c, st); is_arr {
				elem_t = arr_el
			} else if ct.store_kind(&c.store, st) == .Tuple {
				if tup := ct.store_tuple(&c.store, st); tup != nil && !has_ctx_rest {
					all_fixed := true
					for tf in tup.elem_flags {
						if (.Rest in tf) || (.Variadic in tf) {
							all_fixed = false
							break
						}
					}
					if all_fixed {
						for te in tup.elem_types {
							_, _ = append(&ctx_params_dyn, ct.Param_Info{type_id = widen_fresh_type(c, te)})
						}
						continue
					}
				}
				elem_t = _tuple_element_union(c, st)
			} else if iter_el, is_iter := get_iterable_element_type(c, st); is_iter {
				elem_t = iter_el
			} else if sym_el, sym_ok := _get_symbol_iterator_element_type(c, st, false); sym_ok {
				elem_t = sym_el
			} else if st != ct.TYPE_ANY && st != ct.TYPE_ERROR {
				emit_diag(c, file_id, sp_el.span, diag.DIAG_T_NOT_ITERABLE, "spread_not_iterable", "Iterable", type_string(c, st))
			}
			if has_ctx_rest && len(ctx_params_dyn) > 0 {
				last := &ctx_params_dyn[len(ctx_params_dyn) - 1]
				if cur_el, _, is_arr := get_array_element_type(c, last.type_id); is_arr {
					u, _ := ct.make_union2(&c.store, cur_el, elem_t)
					last.type_id = make_array_type(c, u, false)
				}
			} else {
				has_ctx_rest = true
				_, _ = append(&ctx_params_dyn, ct.Param_Info{
					type_id = make_array_type(c, elem_t, false),
					is_rest = true,
				})
			}
			continue
		}
		arg_expr, is_expr := ast.argument_as_expr(arg)
		if !is_expr || arg_expr == nil {
			arg_types[i] = ct.TYPE_ANY
			if !has_ctx_rest {
				_, _ = append(&ctx_params_dyn, ct.Param_Info{type_id = ct.TYPE_ANY})
			}
			continue
		}
		ann_t := ct.TYPE_NONE
		if !has_ctx_rest && i < len(formal_params.items) && formal_params.items[i].type_annotation != nil {
			ann_t = get_type_from_type_annotation(c, file_id, formal_params.items[i].type_annotation)
		}
		at := check_expr(c, file_id, arg_expr, ann_t)
		arg_types[i] = at
		ctx_pt := ann_t if ann_t != ct.TYPE_NONE else widen_fresh_type(c, at)
		if has_ctx_rest && len(ctx_params_dyn) > 0 {
			last := &ctx_params_dyn[len(ctx_params_dyn) - 1]
			if cur_el, _, is_arr := get_array_element_type(c, last.type_id); is_arr {
				u, _ := ct.make_union2(&c.store, cur_el, ctx_pt)
				last.type_id = make_array_type(c, u, false)
			}
		} else {
			_, _ = append(&ctx_params_dyn, ct.Param_Info{type_id = ctx_pt})
		}
	}

	ctx_sig_id, _ := ct.store_add_signature(&c.store, ct.Signature{
		params      = ctx_params_dyn[:],
		has_rest    = has_ctx_rest,
		return_type = contextual,
	})

	sig_id := _build_and_check_fn_like(
		c,
		file_id,
		decl_node,
		tparams,
		this_param,
		formal_params,
		return_type,
		body_block,
		body_expr,
		is_async,
		is_gen,
		false,
		is_arrow,
		ctx_sig_id,
	)

	obj_id, _ := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	sigs := [1]ct.Sig_Id{sig_id}
	_ = ct.object_freeze_members(&c.store, obj_id, nil, sigs[:])
	if c.flow_state.eval_depth == 0 {
		cur := e.callee
		for cur != nil {
			_cache_node_type(c, file_id, ast.expr_id(cur), obj_id)
			if pe, is_pe := cur.(^ast.Paren_Expr); is_pe && pe != nil {
				cur = pe.expression
			} else {
				break
			}
		}
	}

	sig_ptr := ct.store_signature(&c.store, sig_id)
	if sig_ptr == nil {
		return ct.TYPE_ERROR, true
	}
	sig := sig_ptr^
	// Per TS `isOptionalParameter`, untyped trailing parameters in an IIFE (index >= n_args)
	// without an explicit type annotation or `?` are treated as optional.
	eff_min_args: u32 = 0
	if formal_params != nil {
		for &p, i in formal_params.items {
			is_opt := (.Optional in p.flags) || (p.initializer != nil) || (p.type_annotation == nil && (i >= n_args || has_spread_arg))
			if !is_opt {
				eff_min_args = u32(i + 1)
			}
		}
	}
	if !has_spread_arg && u32(n_args) < eff_min_args {
		emit_diag(c, file_id, e.span, diag.DIAG_T_ARG_COUNT_MISMATCH, "arg_count_mismatch")
	} else if !sig.has_rest && !has_spread_arg && n_args > len(sig.params) {
		excess_span := ast.argument_span(e.arguments[len(sig.params)]) if len(sig.params) < len(e.arguments) else e.span
		emit_diag(c, file_id, excess_span, diag.DIAG_T_ARG_COUNT_MISMATCH, "arg_count_mismatch")
	}
	if !has_spread_arg {
		for arg, i in e.arguments {
			if arg_expr, is_expr := ast.argument_as_expr(arg); is_expr && arg_expr != nil {
				if pt, ok := _sig_param_type_at(c, &sig, i); ok {
					_ = check_type_assignable_to(c, arg_types[i], pt, file_id, ast.expr_span(arg_expr), diag.DIAG_T_ARG_NOT_ASSIGNABLE)
				}
			}
		}
	}
	return sig.return_type, true
}

@(private = "package", require_results)
_check_call_expr :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Call_Expr,
	in_chain: bool,
	chain_short: ^bool = nil,
	contextual: ct.Type_Id = ct.TYPE_NONE,
) -> ct.Type_Id {
	// `as const` / `<const T>` never propagates into nested call expressions (`tsgo` `isConstContext`).
	save_const := c.in_const_context
	c.in_const_context = false
	defer c.in_const_context = save_const

	// Special case: `super(...)` call inside a derived class constructor.
	if _, is_super := e.callee.(^ast.Super_Expr); is_super {
		return _check_super_call(c, file_id, e)
	}

	// Special case: Astro lowered component invocation `__mimir_astro_comp(Comp, { ... }, hasChildren?)`.
	if ident, is_ident := e.callee.(^ast.Ident_Ref); is_ident && ident != nil &&
		ident.name == "__mimir_astro_comp" && (len(e.arguments) == 2 || len(e.arguments) == 3) &&
		_is_ambient_astro_comp_call(c, file_id, ident) {
		return _check_astro_component_call(c, file_id, e)
	}

	// Special case: IIFE with unannotated parameters (`((x, y) => x + y)(1, 2)`).
	if !e.optional && e.type_arguments == nil {
		if iife_ret, handled := _try_check_iife_call(c, file_id, e, contextual); handled {
			return iife_ret
		}
	}

	callee_t := ct.TYPE_NONE
	have_callee := false
	// Special case: `fn.call(...)`, `fn.apply(...)`, `fn.bind(...)` on callable functions
	// (implements `strictBindCallApply` typing & avoids spurious `this: Function` mismatch!).
	// Evaluates `mem.object` ONCE and reuses the resolved member type on fallback to avoid
	// duplicate diagnostics and O(2^N) re-evaluation on chained `.bind()`/`.call()`/`.apply()`.
	if mem, is_mem := ast.expr_without_parens(e.callee).(^ast.Static_Member_Expr); is_mem && mem != nil &&
		(mem.property.name == "call" || mem.property.name == "apply" || mem.property.name == "bind") {
		_, is_direct_mem := e.callee.(^ast.Static_Member_Expr)
		mem_in_chain := in_chain && is_direct_mem
		mem_chain_short := chain_short if is_direct_mem else nil
		bca_ret, fallback_callee, handled := _try_check_fn_bind_call_apply(c, file_id, e, mem, mem_in_chain, mem_chain_short)
		if handled {
			return bca_ret
		}
		callee_t = fallback_callee
		have_callee = true
		if c.flow_state.eval_depth == 0 {
			cur := e.callee
			for cur != nil {
				_cache_node_type(c, file_id, ast.expr_id(cur), callee_t)
				if pe, is_pe := cur.(^ast.Paren_Expr); is_pe && pe != nil {
					cur = pe.expression
				} else {
					break
				}
			}
		}
	}

	if !have_callee {
		callee_t = _check_chain_child(c, file_id, e.callee, chain_short) if in_chain else check_expr(c, file_id, e.callee)
	}
	is_opt := e.optional || (in_chain && chain_short == nil && _expr_is_optional_chain(e.callee))
	effective_callee, became_opt := _unwrap_nullish_for_access(c, file_id, ast.expr_span(e.callee), callee_t, is_opt)
	if became_opt && chain_short != nil {
		chain_short^ = true
	}

	if effective_callee == ct.TYPE_ANY || effective_callee == ct.TYPE_ERROR {
		if effective_callee == ct.TYPE_ANY && e.type_arguments != nil && len(e.type_arguments.params) > 0 {
			emit_diag(c, file_id, e.type_arguments.span, diag.DIAG_T_TYPE_ARG_COUNT, "untyped_call_type_args", "0 type arguments", "type arguments on untyped call")
		}
		for arg in e.arguments {
			_check_argument_expr(c, file_id, arg, ct.TYPE_NONE)
		}
		return effective_callee
	}

	sig_buf: _Sig_Buf
	_collect_signatures_buf(c, effective_callee, false, &sig_buf)
	defer _sig_buf_destroy(&sig_buf)
	sigs := _sig_buf_slice(&sig_buf)
	if len(sigs) == 0 {
		// TS 1.0 spec 4.12: `Function` (and subtypes/intersections like `PGlite & Function`)
		// is untyped-callable (`(...args: any[]) => any`) when it has no call/construct signatures.
		if _is_untyped_function_type(c, effective_callee) {
			ctor_buf: _Sig_Buf
			_collect_signatures_buf(c, effective_callee, true, &ctor_buf)
			has_ctors := len(_sig_buf_slice(&ctor_buf)) > 0
			_sig_buf_destroy(&ctor_buf)
			if !has_ctors {
				if e.type_arguments != nil && len(e.type_arguments.params) > 0 {
					emit_diag(c, file_id, e.type_arguments.span, diag.DIAG_T_TYPE_ARG_COUNT, "untyped_call_type_args", "0 type arguments", "type arguments on untyped call")
				}
				for arg in e.arguments {
					_check_argument_expr(c, file_id, arg, ct.TYPE_NONE)
				}
				ret_t := ct.TYPE_ANY
				if became_opt && chain_short == nil && c.opts.strict_null_checks {
					ret_t, _ = ct.make_union2(&c.store, ret_t, ct.TYPE_UNDEFINED)
				}
				return ret_t
			}
		}
		for arg in e.arguments {
			_check_argument_expr(c, file_id, arg, ct.TYPE_NONE)
		}
		emit_diag(c, file_id, e.span, diag.DIAG_T_NOT_CALLABLE, "not_callable", "callable", type_string(c, effective_callee))
		return ct.TYPE_ERROR
	}

	// Verify explicit `this: Foo` parameter compatibility against call receiver (or `void` for unbound calls)
	// and extract `receiver_t` for generic `this: A` type-argument inference (e.g. `Array.prototype.flat`).
	receiver_t, this_ok := _check_call_this_context(c, file_id, e, sigs)

	// TS2775: Assertion function calls require every name in the call target to have an explicit type annotation.
	_check_assertion_call_explicit_type(c, file_id, e, sigs)

	ret_t := _resolve_call_against_signatures(c, file_id, e.span, sigs, e.type_arguments, e.arguments, false, receiver_t, this_ok)
	if len(sigs) == 1 && c.diags != nil && e.type_arguments == nil {
		_check_callback_generic_rest_arity(c, file_id, sigs[0], e.arguments)
	}
	if ret_t == ct.TYPE_ES_SYMBOL && _is_symbol_constructor_call(e) {
		ret_t = _maybe_synthesize_unique_symbol_call(c, file_id, e)
	}
	if became_opt && chain_short == nil && c.opts.strict_null_checks {
		ret_t, _ = ct.make_union2(&c.store, ret_t, ct.TYPE_UNDEFINED)
	}
	return ret_t
}

// Reject callback arguments requiring more fixed parameters than a target callback signature
// with an uninstantiated generic rest tuple (`cb: (x: number, ...args: T) => void` where `T extends any[]`).
@(private = "file")
_check_callback_generic_rest_arity :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	call_sig_id: ct.Sig_Id,
	args: []ast.Argument,
) {
	call_sig := ct.store_signature(&c.store, call_sig_id)
	if call_sig == nil || len(call_sig.type_params) > 0 {
		return
	}
	for arg, i in args {
		arg_expr, is_expr := ast.argument_as_expr(arg)
		if !is_expr || arg_expr == nil {
			continue
		}
		unw := ast.expr_without_parens(arg_expr)
		fn_params: ^ast.Formal_Parameters = nil
		#partial switch fn in unw {
		case ^ast.Arrow_Function_Expr:
			if fn != nil {
				fn_params = fn.params
			}
		case ^ast.Function_Node:
			if fn != nil {
				fn_params = fn.params
			}
		}
		if fn_params == nil || len(fn_params.items) == 0 {
			continue
		}
		pt, has_pt := _sig_param_type_at(c, call_sig, i)
		if !has_pt || pt == ct.TYPE_NONE || pt == ct.TYPE_ANY || pt == ct.TYPE_ERROR {
			continue
		}
		cb_buf: _Sig_Buf
		defer _sig_buf_destroy(&cb_buf)
		_collect_signatures_buf(c, pt, false, &cb_buf)
		cb_sigs := _sig_buf_slice(&cb_buf)
		if len(cb_sigs) != 1 {
			continue
		}
		cb_sig := ct.store_signature(&c.store, cb_sigs[0])
		if cb_sig == nil || !cb_sig.has_rest || len(cb_sig.params) == 0 {
			continue
		}
		rest_t := cb_sig.params[len(cb_sig.params) - 1].type_id
		if ct.store_kind(&c.store, rest_t) != .Type_Parameter {
			continue
		}
		cb_guaranteed := len(cb_sig.params) - 1
		if base := get_base_constraint_type(c, rest_t); base != ct.TYPE_NONE && ct.store_kind(&c.store, base) == .Tuple {
			if tup := ct.store_tuple(&c.store, base); tup != nil {
				cb_guaranteed += int(tup.min_length)
			}
		}
		req_fixed := 0
		for &p, pi in fn_params.items {
			if (.Optional not_in p.flags) && p.initializer == nil {
				req_fixed = pi + 1
			}
		}
		if req_fixed > cb_guaranteed {
			emit_diag(c, file_id, ast.expr_span(arg_expr), diag.DIAG_T_ARG_NOT_ASSIGNABLE, "arg_not_assignable", type_string(c, pt), "function with too many required parameters")
		}
	}
}

@(private = "file", require_results)
_check_super_call :: proc(c: ^Checker, file_id: binder.File_Id, e: ^ast.Call_Expr) -> ct.Type_Id {
	if c.cur_class_sym == binder.SYMBOL_ID_NONE {
		emit_diag(c, file_id, e.span, diag.DIAG_S_INVALID_SUPER, "super_only_in_derived_class", "derived class constructor", "super()")
		for arg in e.arguments {
			_check_argument_expr(c, file_id, arg, ct.TYPE_NONE)
		}
		return ct.TYPE_VOID
	}
	cls := _class_node_for_symbol(c, c.cur_class_sym)
	if cls != nil && cls.super_class == nil {
		emit_diag(c, file_id, e.span, diag.DIAG_S_INVALID_SUPER, "super_only_in_derived_class", "derived class constructor", "super()")
		for arg in e.arguments {
			_check_argument_expr(c, file_id, arg, ct.TYPE_NONE)
		}
		return ct.TYPE_VOID
	}
	if cls != nil && cls.super_class != nil {
		if _, is_null_super := ast.expr_without_parens(cls.super_class).(^ast.Null_Literal); is_null_super {
			emit_diag(c, file_id, e.span, diag.DIAG_S_INVALID_SUPER, "super_call_extends_null", "non-null base class", "super()")
			for arg in e.arguments {
				_check_argument_expr(c, file_id, arg, ct.TYPE_NONE)
			}
			return ct.TYPE_VOID
		}
	}
	if c.in_constructor_of_class == binder.SYMBOL_ID_NONE {
		emit_diag(c, file_id, e.span, diag.DIAG_S_INVALID_SUPER, "super_call_outside_constructor", "derived class constructor", "super()")
		for arg in e.arguments {
			_check_argument_expr(c, file_id, arg, ct.TYPE_NONE)
		}
		return ct.TYPE_VOID
	}
	inst := get_declared_type_of_symbol(c, c.cur_class_sym)
	ensure_object_members_resolved(c, inst)
	obj := ct.store_object(&c.store, inst)
	bases := ct.object_base_types(&c.store, obj)
	base_targs: []ct.Type_Id = nil
	if len(bases) > 0 {
		if base_obj := ct.store_object(&c.store, bases[0]); base_obj != nil {
			base_targs = ct.object_type_args(&c.store, base_obj)
		}
	}

	// Prefer the actual `cls.super_class` expression type for construct signatures so mixin
	// classes (`class Mixed extends baseClass` where `baseClass: TBase extends Constructor<ApiItem>`)
	// use the mixin constructor signature (`new (...args: any[]) => ...`) instead of `typeof ApiItem`!
	sig_buf: _Sig_Buf
	defer _sig_buf_destroy(&sig_buf)
	if cls != nil && cls.super_class != nil {
		super_ctor_t := _get_cached_node_type(c, file_id, ast.expr_id(cls.super_class))
		if super_ctor_t == ct.TYPE_NONE {
			super_ctor_t = check_expr(c, file_id, cls.super_class)
		}
		if super_ctor_t != ct.TYPE_NONE && super_ctor_t != ct.TYPE_ANY && super_ctor_t != ct.TYPE_ERROR {
			_collect_signatures_buf(c, super_ctor_t, true, &sig_buf)
		}
	}
	if len(_sig_buf_slice(&sig_buf)) == 0 && len(bases) > 0 {
		base_h := ct.store_header(&c.store, bases[0])
		if base_h != nil && base_h.symbol != binder.SYMBOL_ID_NONE {
			base_ctor := get_type_of_symbol(c, base_h.symbol)
			_collect_signatures_buf(c, base_ctor, true, &sig_buf)
		}
	}
	sigs := _sig_buf_slice(&sig_buf)
	if len(sigs) > 0 {
		// RC18: Instantiate base class construct signatures with heritage type arguments
		// (`class D extends B<number, string>`) so `super(...)` preserves contextual typing!
		if len(base_targs) > 0 {
			inst_stack: [8]ct.Sig_Id = ---
			inst_sigs, inst_heap := _stack_or_heap_alloc(ct.Sig_Id, inst_stack[:], len(sigs), c.heap_alloc)
			defer if inst_heap {
				delete(inst_sigs, c.heap_alloc)
			}
			for sid, si in sigs {
				cur_sid := sid
				if sig := ct.store_signature(&c.store, sid); sig != nil && len(sig.type_params) > 0 {
					n_bind := min(len(sig.type_params), len(base_targs))
					mapper, m_err := ct.make_array_mapper(&c.store, sig.type_params[:n_bind], base_targs[:n_bind])
					if m_err == nil {
						cur_sid = instantiate_signature(c, sid, mapper, true)
					}
				}
				inst_sigs[si] = cur_sid
			}
			_ = _resolve_call_against_signatures(c, file_id, e.span, inst_sigs, e.type_arguments, e.arguments, true)
			return ct.TYPE_VOID
		}
		_ = _resolve_call_against_signatures(c, file_id, e.span, sigs, e.type_arguments, e.arguments, true)
		return ct.TYPE_VOID
	}
	for arg in e.arguments {
		_check_argument_expr(c, file_id, arg, ct.TYPE_NONE)
	}
	return ct.TYPE_VOID
}

@(private = "package", require_results)
_check_new_expr :: proc(c: ^Checker, file_id: binder.File_Id, e: ^ast.New_Expr) -> ct.Type_Id {
	save_const := c.in_const_context
	c.in_const_context = false
	defer c.in_const_context = save_const

	callee_t := check_expr(c, file_id, e.callee)
	effective_callee, _ := _unwrap_nullish_for_access(c, file_id, ast.expr_span(e.callee), callee_t, false)
	if ck := ct.store_kind(&c.store, effective_callee); ck == .Indexed_Access || ck == .Conditional || ck == .Substitution {
		if resolved := _resolve_deferred_property_base(c, effective_callee); resolved == ct.TYPE_ANY || resolved == ct.TYPE_ERROR {
			effective_callee = resolved
		}
	}
	if effective_callee == ct.TYPE_ANY || effective_callee == ct.TYPE_ERROR {
		if effective_callee == ct.TYPE_ANY && e.type_arguments != nil && len(e.type_arguments.params) > 0 {
			emit_diag(c, file_id, e.type_arguments.span, diag.DIAG_T_TYPE_ARG_COUNT, "untyped_call_type_args", "0 type arguments", "type arguments on untyped call")
		}
		for arg in e.arguments {
			_check_argument_expr(c, file_id, arg, ct.TYPE_NONE)
		}
		return effective_callee
	}

	sig_buf: _Sig_Buf
	_collect_signatures_buf(c, effective_callee, true, &sig_buf)
	defer _sig_buf_destroy(&sig_buf)
	sigs := _sig_buf_slice(&sig_buf)
	if len(sigs) == 0 {
		// RC12: TS `resolveNewExpression` falls back to call signatures when no construct signature exists.
		// A `void`-returning call signature (without `this: void`) is allowed as `any` when `noImplicitAny: false`,
		// and emits TS7009 when `noImplicitAny: true`. Non-void call signatures always error (TS2350).
		call_buf: _Sig_Buf
		_collect_signatures_buf(c, effective_callee, false, &call_buf)
		defer _sig_buf_destroy(&call_buf)
		call_sigs := _sig_buf_slice(&call_buf)
		if len(call_sigs) > 0 {
			ret_t := _resolve_call_against_signatures(c, file_id, e.span, call_sigs, e.type_arguments, e.arguments, false)
			if c.opts.no_implicit_any {
				emit_diag(c, file_id, e.span, diag.DIAG_T_NOT_CONSTRUCTABLE, "not_constructable", "constructor", type_string(c, effective_callee))
			} else {
				// Reject `new fn()` when resolved call signature returns non-void (TS2350) or has `this: void` (TS2679).
				has_void_this := false
				has_decl_sig := false
				for csid in call_sigs {
					if cs := ct.store_signature(&c.store, csid); cs != nil {
						if cs.this_param == ct.TYPE_VOID {
							has_void_this = true
						}
						if cs.decl != binder.NODE_REF_NONE {
							has_decl_sig = true
						}
					}
				}
				if has_void_this || (has_decl_sig && ret_t != ct.TYPE_VOID && ret_t != ct.TYPE_ERROR) {
					emit_diag(c, file_id, e.span, diag.DIAG_T_NOT_CONSTRUCTABLE, "not_constructable", "void function or constructor", type_string(c, effective_callee))
				}
			}
			return ct.TYPE_ANY
		}
		for arg in e.arguments {
			_check_argument_expr(c, file_id, arg, ct.TYPE_NONE)
		}
		emit_diag(c, file_id, e.span, diag.DIAG_T_NOT_CONSTRUCTABLE, "not_constructable", "constructor", type_string(c, effective_callee))
		return ct.TYPE_ERROR
	}

	// Reject `new AbstractClass()` (including unions containing any abstract class constructor, TS2511).
	is_abstract_new := false
	if ct.store_kind(&c.store, effective_callee) == .Union {
		if u := ct.store_union(&c.store, effective_callee); u != nil {
			for m in u.types {
				mbuf: _Sig_Buf
				_collect_signatures_buf(c, m, true, &mbuf)
				msigs := _sig_buf_slice(&mbuf)
				if len(msigs) > 0 {
					m_all_abs := true
					for msid in msigs {
						if msig := ct.store_signature(&c.store, msid); msig != nil && !msig.is_abstract {
							m_all_abs = false
							break
						}
					}
					if m_all_abs {
						is_abstract_new = true
					}
				}
				_sig_buf_destroy(&mbuf)
				if is_abstract_new {
					break
				}
			}
		}
	} else {
		all_abstract := true
		for sid in sigs {
			if sig := ct.store_signature(&c.store, sid); sig != nil && !sig.is_abstract {
				all_abstract = false
				break
			}
		}
		is_abstract_new = all_abstract
	}
	if is_abstract_new {
		emit_diag(c, file_id, e.span, diag.DIAG_T_ABSTRACT_CLASS_NEW, "abstract_class_new", "concrete class", type_string(c, effective_callee))
	}

	// Reject `new Base()` when constructor is `private` (TS2673) or `protected` (TS2674).
	_check_constructor_accessibility(c, file_id, e.span, e.id, effective_callee, sigs)

	return _resolve_call_against_signatures(c, file_id, e.span, sigs, e.type_arguments, e.arguments, true)
}

@(private = "file", require_results)
_resolve_call_against_signatures :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	call_span: sp.Span,
	sigs: []ct.Sig_Id,
	ta_node: ^ast.Ts_Type_Parameter_Instantiation,
	args: []ast.Argument,
	is_construct: bool,
	this_arg_type: ct.Type_Id = ct.TYPE_NONE,
	check_this_in_overload: bool = true,
) -> ct.Type_Id {
	return resolve_call_overloads(c, file_id, call_span, sigs, ta_node, args, is_construct, ct.TYPE_NONE, this_arg_type, check_this_in_overload)
}

@(private = "package")
_check_argument_expr :: proc(c: ^Checker, file_id: binder.File_Id, arg: ast.Argument, ctx: ct.Type_Id) {
	if a, is_spread := arg.(^ast.Spread_Element); is_spread {
		if a != nil {
			_ = check_expr(c, file_id, a.argument)
		}
	} else if a, is_expr := ast.argument_as_expr(arg); is_expr {
		_ = check_expr(c, file_id, a, ctx)
	}
}

@(private = "package")
_Sig_Buf :: struct {
	inline_buf: [8]ct.Sig_Id,
	len:        int,
	heap:       [dynamic]ct.Sig_Id,
	is_heap:    bool,
}

@(private = "package", require_results)
_sig_buf_slice :: #force_inline proc "contextless" (b: ^_Sig_Buf) -> []ct.Sig_Id {
	if b.is_heap {
		return b.heap[:]
	}
	return b.inline_buf[:b.len]
}

@(private = "package")
_sig_buf_destroy :: #force_inline proc(b: ^_Sig_Buf) {
	if b.is_heap {
		delete(b.heap)
	}
}

@(private = "file")
_sig_buf_push :: proc(b: ^_Sig_Buf, sid: ct.Sig_Id, alloc: mem.Allocator) {
	if !b.is_heap {
		if b.len < len(b.inline_buf) {
			b.inline_buf[b.len] = sid
			b.len += 1
			return
		}
		b.heap, _ = make([dynamic]ct.Sig_Id, b.len, b.len * 2, alloc)
		copy(b.heap[:], b.inline_buf[:b.len])
		b.is_heap = true
	}
	_, _ = append(&b.heap, sid)
}

@(private = "package")
_collect_signatures_buf :: proc(
	c: ^Checker,
	type_id: ct.Type_Id,
	construct: bool,
	out: ^_Sig_Buf,
	depth: int = 0,
) {
	if depth >= 8 {
		return
	}
	h := ct.store_header(&c.store, type_id)
	if h == nil {
		return
	}
	#partial switch h.kind {
	case .Object:
		ensure_object_members_resolved(c, type_id)
		obj := ct.store_object(&c.store, type_id)
		if obj == nil {
			return
		}
		src := ct.object_construct_sigs(&c.store, obj) if construct else ct.object_call_sigs(&c.store, obj)
		for sid in src {
			_sig_buf_push(out, sid, c.heap_alloc)
		}
	case .Union:
		_collect_union_signatures_buf(c, type_id, construct, out)
	case .Intersection:
		inter := ct.store_intersection(&c.store, type_id)
		if inter == nil {
			return
		}
		inter_types := inter.types
		if construct && len(inter_types) > 1 {
			_collect_intersection_construct_sigs_buf(c, inter_types, out)
			return
		}
		before_n := len(_sig_buf_slice(out))
		has_non_null_marker := false
		for m in inter_types {
			if m == ct.TYPE_EMPTY_OBJECT {
				has_non_null_marker = true
			}
			_collect_signatures_buf(c, m, construct, out, depth + 1)
		}
		// Non-null assertion on instantiable type (`expr!` -> `T[K] & {}`): strip nullish from
		// each instantiable member's base constraint so `computes[key]!(this)` resolves its call sigs!
		if has_non_null_marker && len(_sig_buf_slice(out)) == before_n {
			m_stack: [8]ct.Type_Id = ---
			m_snap, m_heap := _stack_or_heap_copy(inter_types, m_stack[:], c.heap_alloc)
			defer if m_heap {
				delete(m_snap, c.heap_alloc)
			}
			for m in m_snap {
				if m == ct.TYPE_EMPTY_OBJECT {
					continue
				}
				if base := get_base_constraint_type(c, m); base != ct.TYPE_NONE && base != m && base != ct.TYPE_UNKNOWN {
					if nn, _ := ct.get_non_nullable_type(&c.store, base); nn != ct.TYPE_NONE && nn != ct.TYPE_NEVER && nn != base {
						_collect_signatures_buf(c, nn, construct, out, depth + 1)
					}
				}
			}
		}
	case .Type_Parameter:
		if con := get_type_param_constraint(c, type_id); con != ct.TYPE_NONE && con != type_id {
			_collect_signatures_buf(c, con, construct, out, depth + 1)
		}
	case .Indexed_Access, .Conditional, .Substitution, .Mapped:
		if resolved := _resolve_deferred_property_base(c, type_id); resolved != ct.TYPE_NONE && resolved != type_id {
			_collect_signatures_buf(c, resolved, construct, out, depth + 1)
			if len(_sig_buf_slice(out)) > 0 {
				return
			}
		}
		if base := get_base_constraint_type(c, type_id); base != ct.TYPE_NONE && base != type_id && base != ct.TYPE_UNKNOWN {
			_collect_signatures_buf(c, base, construct, out, depth + 1)
		}
	}
}

// Check if two signatures have identical type parameters and parameter lists (ignoring return type),
// used by `_collect_union_signatures_buf` Pass 1 (`tsgo` `getUnionSignatures`).
// When `allow_trailing_opt_diff` is true, permits differing trailing optional/rest parameters
// as long as required arity (`min_arg_count`) and all shared fixed parameters match identically
// (matching `tsgo` `unionTypeCallSignatures2.ts` and DOM `addEventListener` overloads).
@(private = "file", require_results)
_sigs_have_identical_params :: proc(c: ^Checker, a_id, b_id: ct.Sig_Id, allow_trailing_opt_diff: bool = false) -> bool {
	if a_id == b_id {
		return true
	}
	sa := ct.store_signature(&c.store, a_id)
	sb := ct.store_signature(&c.store, b_id)
	if sa == nil || sb == nil {
		return false
	}
	a := sa^
	b := sb^
	if len(a.type_params) != len(b.type_params) || a.min_arg_count != b.min_arg_count {
		return false
	}
	if !allow_trailing_opt_diff {
		if len(a.params) != len(b.params) || a.has_rest != b.has_rest {
			return false
		}
	}
	mapper := ct.MAPPER_ID_NONE
	if len(a.type_params) > 0 {
		m, m_err := ct.make_array_mapper(&c.store, b.type_params, a.type_params)
		if m_err != nil {
			return false
		}
		mapper = m
		for i in 0 ..< len(a.type_params) {
			ca := get_type_param_constraint(c, a.type_params[i])
			cb := get_type_param_constraint(c, b.type_params[i])
			if (ca == ct.TYPE_NONE) != (cb == ct.TYPE_NONE) {
				return false
			}
			if ca != ct.TYPE_NONE {
				cb_inst := instantiate_type(c, cb, mapper)
				if !is_type_identical_to(c, ca, cb_inst) {
					return false
				}
			}
		}
	}
	a_fixed := len(a.params) - (1 if (a.has_rest && len(a.params) > 0) else 0)
	b_fixed := len(b.params) - (1 if (b.has_rest && len(b.params) > 0) else 0)
	check_n := min(a_fixed, b_fixed) if allow_trailing_opt_diff else len(a.params)
	for i in 0 ..< check_n {
		pa := a.params[i]
		pb := b.params[i]
		if !allow_trailing_opt_diff && (pa.is_optional != pb.is_optional || pa.is_rest != pb.is_rest) {
			return false
		}
		pbt := instantiate_type(c, pb.type_id, mapper) if mapper != ct.MAPPER_ID_NONE else pb.type_id
		if !is_type_identical_to(c, pa.type_id, pbt) {
			return false
		}
	}
	return true
}

// Combine `sigs` into a single union (`is_union = true`, params intersected, returns unioned)
// or intersection (`is_union = false`, params unioned, returns intersected) signature,
// supporting compatible generic type parameters and padding missing trailing parameters of
// shorter signatures with `TYPE_UNKNOWN` (`tsgo` `combineUnionOrIntersectionMemberSignatures`).
@(private = "package", require_results)
_combine_union_or_inter_signatures :: proc(
	c: ^Checker,
	sigs: []ct.Sig_Id,
	is_union: bool,
) -> (ct.Sig_Id, bool) {
	n := len(sigs)
	if n == 0 || n > 32 {
		return ct.SIG_ID_NONE, false
	}
	if n == 1 {
		return sigs[0], true
	}

	// 1. Validate & align generic type parameters across all constituent signatures.
	base_tparams: []ct.Type_Id = nil
	tparam_mappers: [32]ct.Mapper_Id
	for sid, i in sigs {
		sig := ct.store_signature(&c.store, sid)
		if sig == nil {
			return ct.SIG_ID_NONE, false
		}
		if len(sig.type_params) == 0 {
			continue
		}
		if base_tparams == nil {
			base_tparams = sig.type_params
			continue
		}
		if len(sig.type_params) != len(base_tparams) {
			return ct.SIG_ID_NONE, false
		}
		m, m_err := ct.make_array_mapper(&c.store, sig.type_params, base_tparams)
		if m_err != nil {
			return ct.SIG_ID_NONE, false
		}
		// Verify constraints are compatible; for union call signatures with matching type-param
		// arity but distinct constraints (e.g. `SelectQueryBuilder<DB1>.select | SelectQueryBuilder<DB2>.select`),
		// allow alignment so parameter intersections synthesize a callable union signature!
		if !is_union {
			for ti in 0 ..< len(base_tparams) {
				ca := get_type_param_constraint(c, base_tparams[ti])
				cb := get_type_param_constraint(c, sig.type_params[ti])
				if (ca == ct.TYPE_NONE) != (cb == ct.TYPE_NONE) {
					return ct.SIG_ID_NONE, false
				}
				if ca != ct.TYPE_NONE {
					cb_inst := instantiate_type(c, cb, m)
					if !is_type_identical_to(c, ca, cb_inst) {
						return ct.SIG_ID_NONE, false
					}
				}
			}
		}
		tparam_mappers[i] = m
	}

	// Snapshot `base_tparams` in case store grows while building union/intersection param types.
	// For union signatures whose constituents have distinct type-parameter constraints, create
	// fresh type parameters with intersected constraints (`C1 & C2`)!
	tp_stack: [8]ct.Type_Id = ---
	tp_snap, tp_heap := _stack_or_heap_copy(base_tparams, tp_stack[:], c.heap_alloc)
	if len(tp_snap) != len(base_tparams) {
		if tp_heap {
			delete(tp_snap, c.heap_alloc)
		}
		c.oom = true
		return ct.SIG_ID_NONE, false
	}
	defer if tp_heap {
		delete(tp_snap, c.heap_alloc)
	}
	if is_union && len(tp_snap) > 0 {
		constraints_differ := false
		for ti in 0 ..< len(tp_snap) {
			ca := get_type_param_constraint(c, tp_snap[ti])
			for i in 0 ..< n {
				sig := ct.store_signature(&c.store, sigs[i])
				if sig == nil || ti >= len(sig.type_params) {
					continue
				}
				cb := get_type_param_constraint(c, sig.type_params[ti])
				cb_inst := instantiate_type(c, cb, tparam_mappers[i]) if (cb != ct.TYPE_NONE && tparam_mappers[i] != ct.MAPPER_ID_NONE) else cb
				if (ca == ct.TYPE_NONE) != (cb_inst == ct.TYPE_NONE) ||
					(ca != ct.TYPE_NONE && !is_type_identical_to(c, ca, cb_inst)) {
					constraints_differ = true
					break
				}
			}
			if constraints_differ {
				break
			}
		}
		if constraints_differ {
			orig_base, ob_err := make([]ct.Type_Id, len(tp_snap), c.heap_alloc)
			if ob_err != nil {
				c.oom = true
				return ct.SIG_ID_NONE, false
			}
			defer delete(orig_base, c.heap_alloc)
			copy(orig_base, tp_snap)
			for ti in 0 ..< len(tp_snap) {
				c_buf: [32]ct.Type_Id
				c_n := 0
				for i in 0 ..< n {
					sig := ct.store_signature(&c.store, sigs[i])
					if sig == nil || ti >= len(sig.type_params) {
						continue
					}
					cb := get_type_param_constraint(c, sig.type_params[ti])
					if cb != ct.TYPE_NONE {
						cb_inst := instantiate_type(c, cb, tparam_mappers[i]) if tparam_mappers[i] != ct.MAPPER_ID_NONE else cb
						if c_n < len(c_buf) {
							c_buf[c_n] = cb_inst
							c_n += 1
						}
					}
				}
				new_con := ct.TYPE_NONE
				if c_n == 1 {
					new_con = c_buf[0]
				} else if c_n > 1 {
					new_con, _ = ct.make_intersection(&c.store, c_buf[:c_n])
				}
				tpd := ct.store_type_param(&c.store, orig_base[ti])
				if tpd != nil {
					if cloned, c_err := ct.make_type_param(&c.store, tpd.symbol, tpd.name, new_con, tpd.default_type, tpd.is_this_type, tpd.is_const); c_err == nil {
						tp_snap[ti] = cloned
					}
				}
			}
			for i in 0 ..< n {
				sig := ct.store_signature(&c.store, sigs[i])
				if sig != nil && len(sig.type_params) == len(tp_snap) {
					if m, m_err := ct.make_array_mapper(&c.store, sig.type_params, tp_snap); m_err == nil {
						tparam_mappers[i] = m
					}
				}
			}
		}
	}

	ret_buf: [32]ct.Type_Id
	this_buf: [32]ct.Type_Id
	this_n := 0
	either_has_rest := false
	combined_min_args := u32(0)
	max_declared_fixed := 0
	for i in 0 ..< n {
		sig := ct.store_signature(&c.store, sigs[i])
		rt := sig.return_type
		if tparam_mappers[i] != ct.MAPPER_ID_NONE && rt != ct.TYPE_NONE {
			rt = instantiate_type(c, rt, tparam_mappers[i])
		}
		ret_buf[i] = rt
		if sig.this_param != ct.TYPE_NONE {
			tp := sig.this_param
			if tparam_mappers[i] != ct.MAPPER_ID_NONE {
				tp = instantiate_type(c, tp, tparam_mappers[i])
			}
			this_buf[this_n] = tp
			this_n += 1
		}
		if sig.min_arg_count > combined_min_args {
			combined_min_args = sig.min_arg_count
		}
		fixed_n := len(sig.params)
		if sig.has_rest && fixed_n > 0 {
			fixed_n -= 1
			either_has_rest = true
		}
		if fixed_n > max_declared_fixed {
			max_declared_fixed = fixed_n
		}
	}

	total_params := max_declared_fixed + (1 if either_has_rest else 0)
	params_stack: [8]ct.Param_Info = ---
	params: []ct.Param_Info
	params_heap := false
	if total_params > 0 {
		params, params_heap = _stack_or_heap_alloc(ct.Param_Info, params_stack[:], total_params, c.heap_alloc)
		if len(params) != total_params {
			return ct.SIG_ID_NONE, false
		}
	}
	defer if params_heap {
		delete(params, c.heap_alloc)
	}

	p_types_buf: [32]ct.Type_Id
	for pi in 0 ..< max_declared_fixed {
		pname := str.ATOM_NONE
		p_count := 0
		for i in 0 ..< n {
			sig := ct.store_signature(&c.store, sigs[i])
			fixed_n := len(sig.params) - (1 if (sig.has_rest && len(sig.params) > 0) else 0)
			pt := ct.TYPE_UNKNOWN
			if pi < fixed_n {
				p := sig.params[pi]
				if pname == str.ATOM_NONE {
					pname = p.name
				}
				pt = p.type_id
				if tparam_mappers[i] != ct.MAPPER_ID_NONE {
					pt = instantiate_type(c, pt, tparam_mappers[i])
				}
				if p.is_optional && c.opts.strict_null_checks {
					pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
				}
			} else if sig.has_rest && len(sig.params) > 0 {
				rest_t := sig.params[len(sig.params) - 1].type_id
				if tparam_mappers[i] != ct.MAPPER_ID_NONE {
					rest_t = instantiate_type(c, rest_t, tparam_mappers[i])
				}
				if el, _, is_arr := get_array_element_type(c, rest_t); is_arr {
					pt = el
				} else if ct.store_kind(&c.store, rest_t) == .Tuple {
					if tup := ct.store_tuple(&c.store, rest_t); tup != nil {
						if tup_el, _, ok := _tuple_elem_type_at_index(c, tup, pi - fixed_n); ok {
							pt = tup_el
						}
					}
				}
			} else if !is_union {
				// For intersected contextual signatures (`!is_union`), omit missing trailing params
				// rather than widening `T | unknown` -> `unknown` on shorter overloads.
				continue
			}
			p_types_buf[p_count] = pt
			p_count += 1
		}
		combined_pt := ct.TYPE_UNKNOWN
		if p_count == 1 {
			combined_pt = p_types_buf[0]
		} else if p_count > 1 {
			if is_union {
				combined_pt, _ = ct.make_intersection(&c.store, p_types_buf[:p_count])
			} else {
				combined_pt, _ = ct.make_union(&c.store, p_types_buf[:p_count])
			}
		}
		params[pi] = ct.Param_Info{
			name        = pname,
			type_id     = combined_pt,
			is_optional = u32(pi) >= combined_min_args,
		}
	}

	if either_has_rest {
		r_count := 0
		for i in 0 ..< n {
			sig := ct.store_signature(&c.store, sigs[i])
			el_t := ct.TYPE_UNKNOWN
			if sig.has_rest && len(sig.params) > 0 {
				rest_t := sig.params[len(sig.params) - 1].type_id
				if tparam_mappers[i] != ct.MAPPER_ID_NONE {
					rest_t = instantiate_type(c, rest_t, tparam_mappers[i])
				}
				if el, _, is_arr := get_array_element_type(c, rest_t); is_arr {
					el_t = el
				} else {
					el_t = ct.TYPE_ANY
				}
			} else if !is_union {
				continue
			}
			p_types_buf[r_count] = el_t
			r_count += 1
		}
		combined_el := ct.TYPE_UNKNOWN
		if r_count == 1 {
			combined_el = p_types_buf[0]
		} else if r_count > 1 {
			if is_union {
				combined_el, _ = ct.make_intersection(&c.store, p_types_buf[:r_count])
			} else {
				combined_el, _ = ct.make_union(&c.store, p_types_buf[:r_count])
			}
		}
		rest_arr := make_array_type(c, combined_el, false)
		params[max_declared_fixed] = ct.Param_Info{
			name    = intern_str(c, "args"),
			type_id = rest_arr,
			is_rest = true,
		}
	}

	combined_this := ct.TYPE_NONE
	if this_n == 1 {
		combined_this = this_buf[0]
	} else if this_n > 1 {
		if is_union {
			combined_this, _ = ct.make_intersection(&c.store, this_buf[:this_n])
		} else {
			combined_this, _ = ct.make_union(&c.store, this_buf[:this_n])
		}
	}

	combined_ret: ct.Type_Id
	if is_union {
		combined_ret = _reduce_union_by_subtype(c, ret_buf[:n])
	} else {
		// For intersected contextual signatures, intersect non-void return types; if disjoint
		// primitives collapse to `never`, avoid poisoning contextual return typing with `never`.
		all_same := true
		for i in 1 ..< n {
			if ret_buf[i] != ret_buf[0] {
				all_same = false
				break
			}
		}
		if all_same {
			combined_ret = ret_buf[0]
		} else {
			inter_ret, _ := ct.make_intersection(&c.store, ret_buf[:n])
			combined_ret = ct.TYPE_NONE if inter_ret == ct.TYPE_NEVER else inter_ret
		}
	}

	combined_pred: ct.Type_Predicate_Info
	if is_union && n > 0 {
		first_sig := ct.store_signature(&c.store, sigs[0])
		if first_sig != nil && first_sig.predicate.kind != .None {
			pred_kind := first_sig.predicate.kind
			pred_param_idx := first_sig.predicate.param_index
			pred_param_name := first_sig.predicate.param_name
			pred_has_type := first_sig.predicate.type_id != ct.TYPE_NONE
			pred_compat := true
			pred_types_buf: [32]ct.Type_Id
			pred_types_n := 0
			for i in 0 ..< n {
				sig := ct.store_signature(&c.store, sigs[i])
				if sig == nil || sig.predicate.kind != pred_kind {
					pred_compat = false
					break
				}
				if (pred_kind == .Identifier || pred_kind == .Asserts_Identifier) && sig.predicate.param_index != pred_param_idx {
					pred_compat = false
					break
				}
				if (sig.predicate.type_id != ct.TYPE_NONE) != pred_has_type {
					pred_compat = false
					break
				}
				if pred_has_type {
					pt := sig.predicate.type_id
					if tparam_mappers[i] != ct.MAPPER_ID_NONE {
						pt = instantiate_type(c, pt, tparam_mappers[i])
					}
					pred_types_buf[pred_types_n] = pt
					pred_types_n += 1
				}
			}
			if pred_compat {
				combined_pred = ct.Type_Predicate_Info{
					param_index = pred_param_idx,
					param_name  = pred_param_name,
					kind        = pred_kind,
				}
				if pred_has_type && pred_types_n > 0 {
					combined_pred.type_id, _ = ct.make_union(&c.store, pred_types_buf[:pred_types_n])
				}
			}
		}
	}

	synth_sid, add_err := ct.store_add_signature(&c.store, ct.Signature{
		type_params   = tp_snap,
		params        = params,
		predicate     = combined_pred,
		this_param    = combined_this,
		return_type   = combined_ret,
		min_arg_count = combined_min_args,
		has_rest      = either_has_rest,
	})
	if add_err != nil {
		return ct.SIG_ID_NONE, false
	}
	return synth_sid, true
}

// Union return types of combined union signatures using literal reduction (`ct.make_union`)
// so distinct named interfaces like `Promise<void> | PromiseLike<void>` are preserved
// (needed for `"catch" in thenReturn` narrowing), while still absorbing empty-array
// `never[]` / `readonly never[]` into a compatible supertype array constituent
// (e.g. `(readonly unknown[] | readonly []).concat()` -> `unknown[]`).
@(private = "file", require_results)
_reduce_union_by_subtype :: proc(c: ^Checker, types: []ct.Type_Id) -> ct.Type_Id {
	raw_u, _ := ct.make_union(&c.store, types)
	if ct.store_kind(&c.store, raw_u) != .Union {
		return raw_u
	}
	u := ct.store_union(&c.store, raw_u)
	if u == nil || len(u.types) < 2 || len(u.types) > 32 {
		return raw_u
	}
	m_buf: [32]ct.Type_Id = ---
	m_len := len(u.types)
	copy(m_buf[:m_len], u.types[:m_len])
	members := m_buf[:m_len]

	removed: [32]bool
	any_removed := false
	for i in 0 ..< m_len {
		el_sub, ro_sub, is_arr_sub := get_array_element_type(c, members[i])
		if !is_arr_sub || el_sub != ct.TYPE_NEVER {
			continue
		}
		for j in 0 ..< m_len {
			if i == j || removed[j] {
				continue
			}
			el_sup, ro_sup, is_arr_sup := get_array_element_type(c, members[j])
			if !is_arr_sup || (ro_sub && !ro_sup) {
				continue
			}
			if el_sup == ct.TYPE_NEVER && ro_sub == ro_sup && j > i {
				continue
			}
			removed[i] = true
			any_removed = true
			break
		}
	}
	if !any_removed {
		return raw_u
	}
	kept_buf: [32]ct.Type_Id = ---
	kept_n := 0
	for i in 0 ..< m_len {
		if !removed[i] {
			kept_buf[kept_n] = members[i]
			kept_n += 1
		}
	}
	if kept_n == 0 {
		return raw_u
	}
	if kept_n == 1 {
		return kept_buf[0]
	}
	res, _ := ct.make_union(&c.store, kept_buf[:kept_n])
	return res
}

@(private = "file", require_results)
_sigs_are_identical :: proc(c: ^Checker, a_id, b_id: ct.Sig_Id) -> bool {
	if a_id == b_id {
		return true
	}
	if !_sigs_have_identical_params(c, a_id, b_id, false) {
		return false
	}
	sa := ct.store_signature(&c.store, a_id)
	sb := ct.store_signature(&c.store, b_id)
	if sa == nil || sb == nil {
		return false
	}
	a := sa^
	b := sb^
	if a.predicate.kind != b.predicate.kind {
		return false
	}
	if a.predicate.kind != .None && a.predicate.param_index != b.predicate.param_index {
		return false
	}
	mapper := ct.MAPPER_ID_NONE
	if len(a.type_params) > 0 {
		m, m_err := ct.make_array_mapper(&c.store, b.type_params, a.type_params)
		if m_err != nil {
			return false
		}
		mapper = m
	}
	if (a.this_param == ct.TYPE_NONE) != (b.this_param == ct.TYPE_NONE) {
		return false
	}
	if a.this_param != ct.TYPE_NONE {
		bt := instantiate_type(c, b.this_param, mapper) if mapper != ct.MAPPER_ID_NONE else b.this_param
		if !is_type_identical_to(c, a.this_param, bt) {
			return false
		}
	}
	br := instantiate_type(c, b.return_type, mapper) if (mapper != ct.MAPPER_ID_NONE && b.return_type != ct.TYPE_NONE) else b.return_type
	if !is_type_identical_to(c, a.return_type, br) {
		return false
	}
	if a.predicate.kind != .None {
		if (a.predicate.type_id == ct.TYPE_NONE) != (b.predicate.type_id == ct.TYPE_NONE) {
			return false
		}
		if a.predicate.type_id != ct.TYPE_NONE {
			bp := instantiate_type(c, b.predicate.type_id, mapper) if mapper != ct.MAPPER_ID_NONE else b.predicate.type_id
			if !is_type_identical_to(c, a.predicate.type_id, bp) {
				return false
			}
		}
	}
	return true
}

@(private = "file", require_results)
_sig_lists_identical :: proc(c: ^Checker, a, b: []ct.Sig_Id) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		if !_sigs_are_identical(c, a[i], b[i]) {
			return false
		}
	}
	return true
}

// TS 3.3+ union-of-callables synthesis (`tsgo` `getUnionSignatures`):
// 1. Deduplicate identical constituent signature lists (`tsgo` `getUnionSignatures`).
// 2. Pass 1: find signatures whose parameter list & type parameters match identically across
//    every union constituent (e.g. `HTMLElement.addEventListener | SVGElement.addEventListener`).
// 3. Pass 2: if Pass 1 finds none, combine compatible signatures (including generic ones!)
//    intersecting parameters (with `TYPE_UNKNOWN` padding for shorter sigs) and unioning returns.
@(private = "file")
_collect_union_signatures_buf :: proc(
	c: ^Checker,
	union_type_id: ct.Type_Id,
	construct: bool,
	out: ^_Sig_Buf,
) {
	u := ct.store_union(&c.store, union_type_id)
	if u == nil || len(u.types) < 2 || len(u.types) > 32 {
		return
	}
	n := len(u.types)
	members_buf: [32]ct.Type_Id
	copy(members_buf[:n], u.types[:n])
	members := members_buf[:n]

	lists: [32]_Sig_Buf
	defer {
		for i in 0 ..< n {
			_sig_buf_destroy(&lists[i])
		}
	}

	for m, i in members {
		_collect_signatures_buf(c, m, construct, &lists[i])
		if len(_sig_buf_slice(&lists[i])) == 0 {
			if !construct && _is_untyped_function_type(c, m) {
				cbuf: _Sig_Buf
				_collect_signatures_buf(c, m, true, &cbuf)
				has_ctors := len(_sig_buf_slice(&cbuf)) > 0
				_sig_buf_destroy(&cbuf)
				if !has_ctors {
					if untyped_sid := _make_untyped_function_call_sig(c); untyped_sid != ct.SIG_ID_NONE {
						_sig_buf_push(&lists[i], untyped_sid, c.heap_alloc)
						continue
					}
				}
			}
			return
		}
	}

	// Fast O(1) exact `Sig_Id`-slice dedup before Pass 1 (zero type instantiations).
	// Structural return-type `.Identity` dedup is deferred until Pass 1 finds no match
	// and `count_over_one > 1` so large overloaded unions with generic return types do
	// not explode into O(N^2 * overloads) return-type instantiations (`tsgo` `getUnionSignatures`).
	uniq_idx: [32]int = ---
	uniq_n := 0
	idx_over_one := 0
	count_over_one := 0
	for i in 0 ..< n {
		cur := _sig_buf_slice(&lists[i])
		dup := false
		for j in 0 ..< uniq_n {
			prev := _sig_buf_slice(&lists[uniq_idx[j]])
			if len(prev) == len(cur) {
				same := true
				for k in 0 ..< len(cur) {
					if prev[k] != cur[k] {
						same = false
						break
					}
				}
				if same {
					dup = true
					break
				}
			}
		}
		if dup {
			continue
		}
		if len(cur) > 1 {
			idx_over_one = uniq_n
			count_over_one += 1
		}
		uniq_idx[uniq_n] = i
		uniq_n += 1
	}
	if uniq_n == 0 {
		return
	}
	if uniq_n == 1 {
		for sid in _sig_buf_slice(&lists[uniq_idx[0]]) {
			_sig_buf_push(out, sid, c.heap_alloc)
		}
		return
	}

	// Pass 1: exact parameter-list matches across all constituents, then Pass 1b allowing
	// differing trailing optional/rest parameters (e.g. `(x: number)` + `(x: number, s?: string)`
	// and DOM `addEventListener` overloads across element unions).
	found_any := false
	first_list := _sig_buf_slice(&lists[uniq_idx[0]])
	match_buf: [32]ct.Sig_Id
	for cand in first_list {
		match_buf[0] = cand
		all_matched := true
		for ui in 1 ..< uniq_n {
			found_m := false
			for ms in _sig_buf_slice(&lists[uniq_idx[ui]]) {
				if _sigs_have_identical_params(c, cand, ms, false) {
					match_buf[ui] = ms
					found_m = true
					break
				}
			}
			if !found_m {
				for ms in _sig_buf_slice(&lists[uniq_idx[ui]]) {
					if _sigs_have_identical_params(c, cand, ms, true) {
						match_buf[ui] = ms
						found_m = true
						break
					}
				}
			}
			if !found_m {
				all_matched = false
				break
			}
		}
		if all_matched {
			if synth, ok := _combine_union_or_inter_signatures(c, match_buf[:uniq_n], true); ok {
				_sig_buf_push(out, synth, c.heap_alloc)
				found_any = true
			}
		}
	}
	if found_any {
		return
	}

	// Only if Pass 1 found nothing AND multiple constituents are overloaded, deduplicate
	// structurally identical overloaded constituents (same `len > 1`) so duplicated union
	// branches with distinct `Sig_Id`s do not spuriously disable Pass 2.
	if count_over_one > 1 {
		new_uniq_n := 0
		new_count_over_one := 0
		new_idx_over_one := 0
		for ui in 0 ..< uniq_n {
			cur := _sig_buf_slice(&lists[uniq_idx[ui]])
			dup := false
			if len(cur) > 1 {
				for uj in 0 ..< new_uniq_n {
					prev := _sig_buf_slice(&lists[uniq_idx[uj]])
					if len(prev) == len(cur) && _sig_lists_identical(c, prev, cur) {
						dup = true
						break
					}
				}
			}
			if dup {
				continue
			}
			if len(cur) > 1 {
				new_idx_over_one = new_uniq_n
				new_count_over_one += 1
			}
			uniq_idx[new_uniq_n] = uniq_idx[ui]
			new_uniq_n += 1
		}
		uniq_n = new_uniq_n
		count_over_one = new_count_over_one
		idx_over_one = new_idx_over_one
		if uniq_n == 1 {
			for sid in _sig_buf_slice(&lists[uniq_idx[0]]) {
				_sig_buf_push(out, sid, c.heap_alloc)
			}
			return
		}
	}

	// Pass 2: combine signatures when at most one unique constituent is overloaded (`tsgo`).
	if count_over_one <= 1 {
		master := _sig_buf_slice(&lists[uniq_idx[idx_over_one]])
		for msig in master {
			for ui in 0 ..< uniq_n {
				if ui == idx_over_one {
					match_buf[ui] = msig
				} else {
					match_buf[ui] = _sig_buf_slice(&lists[uniq_idx[ui]])[0]
				}
			}
			if synth, ok := _combine_union_or_inter_signatures(c, match_buf[:uniq_n], true); ok {
				_sig_buf_push(out, synth, c.heap_alloc)
			}
		}
		return
	}

	// Pass 2b: when all overloaded constituents share the same overload count `multi_len`
	// (while any remaining constituents have 1 signature), combine pairwise by overload index
	// (e.g. `SelectQueryBuilder<DB1> | SelectQueryBuilder<DB2>` or `OverloadedA | OverloadedB | SingleC`).
	multi_len := 0
	compat_multi := true
	for ui in 0 ..< uniq_n {
		ln := len(_sig_buf_slice(&lists[uniq_idx[ui]]))
		if ln > 1 {
			if multi_len == 0 {
				multi_len = ln
			} else if ln != multi_len {
				compat_multi = false
				break
			}
		}
	}
	if compat_multi && multi_len > 1 {
		any_pair := false
		for oi in 0 ..< multi_len {
			for ui in 0 ..< uniq_n {
				ls := _sig_buf_slice(&lists[uniq_idx[ui]])
				match_buf[ui] = ls[oi] if len(ls) == multi_len else ls[0]
			}
			if synth, ok := _combine_union_or_inter_signatures(c, match_buf[:uniq_n], true); ok {
				_sig_buf_push(out, synth, c.heap_alloc)
				any_pair = true
			}
		}
		if any_pair {
			return
		}
	}

	for ui in 0 ..< uniq_n {
		ls := _sig_buf_slice(&lists[uniq_idx[ui]])
		match_buf[ui] = ls[len(ls) - 1]
	}
	if synth, ok := _combine_union_or_inter_signatures(c, match_buf[:uniq_n], true); ok {
		_sig_buf_push(out, synth, c.heap_alloc)
	}
}

@(private = "package", require_results)
_get_call_signatures :: proc(c: ^Checker, type_id: ct.Type_Id) -> []ct.Sig_Id {
	out, _ := make([dynamic]ct.Sig_Id, 0, 2, c.heap_alloc)
	_collect_signatures(c, type_id, false, &out)
	return out[:]
}

@(private = "package", require_results)
_get_construct_signatures :: proc(c: ^Checker, type_id: ct.Type_Id) -> []ct.Sig_Id {
	out, _ := make([dynamic]ct.Sig_Id, 0, 2, c.heap_alloc)
	_collect_signatures(c, type_id, true, &out)
	return out[:]
}

@(private = "file")
_collect_signatures :: proc(
	c: ^Checker,
	type_id: ct.Type_Id,
	construct: bool,
	out: ^[dynamic]ct.Sig_Id,
) {
	h := ct.store_header(&c.store, type_id)
	if h == nil {
		return
	}
	#partial switch h.kind {
	case .Object:
		ensure_object_members_resolved(c, type_id)
		obj := ct.store_object(&c.store, type_id)
		if obj == nil {
			return
		}
		src := ct.object_construct_sigs(&c.store, obj) if construct else ct.object_call_sigs(&c.store, obj)
		for sid in src {
			_, _ = append(out, sid)
		}
	case .Union:
		ubuf: _Sig_Buf
		defer _sig_buf_destroy(&ubuf)
		_collect_union_signatures_buf(c, type_id, construct, &ubuf)
		for sid in _sig_buf_slice(&ubuf) {
			_, _ = append(out, sid)
		}
	case .Intersection:
		inter := ct.store_intersection(&c.store, type_id)
		if inter == nil {
			return
		}
		if construct && len(inter.types) > 1 {
			buf: _Sig_Buf
			defer _sig_buf_destroy(&buf)
			_collect_intersection_construct_sigs_buf(c, inter.types, &buf)
			for sid in _sig_buf_slice(&buf) {
				_, _ = append(out, sid)
			}
			return
		}
		for m in inter.types {
			_collect_signatures(c, m, construct, out)
		}
	case .Type_Parameter:
		if con := get_type_param_constraint(c, type_id); con != ct.TYPE_NONE {
			_collect_signatures(c, con, construct, out)
		}
	}
}

// =============================================================================
// Phase 4B: `ThisType<T>` Extraction & Explicit `this` Call Context Checking
// =============================================================================

// Extract the contextual `this` type `U` from any `ThisType<U>` marker embedded in `ctx`
// (including intersections like `{ m(): number } & ThisType<{ x: number }>` and unions).
@(private = "package", require_results)
_extract_contextual_this_type :: proc(c: ^Checker, ctx: ct.Type_Id, depth: int = 0) -> ct.Type_Id {
	if ctx == ct.TYPE_NONE || depth >= 8 {
		return ct.TYPE_NONE
	}
	h := ct.store_header(&c.store, ctx)
	if h == nil {
		return ct.TYPE_NONE
	}
	#partial switch h.kind {
	case .Object:
		if .Reference in h.object_flags {
			obj := ct.store_object(&c.store, ctx)
			targs := ct.object_type_args(&c.store, obj)
			if obj != nil && len(targs) == 1 {
				_ensure_globals_cached(c)
				if (c.global_this_type_sym != binder.SYMBOL_ID_NONE && h.symbol == c.global_this_type_sym) ||
					obj.name == c.atom_this_type {
					return targs[0]
				}
			}
		}
	case .Intersection:
		inter := ct.store_intersection(&c.store, ctx)
		if inter == nil || len(inter.types) == 0 {
			return ct.TYPE_NONE
		}
		found: [dynamic; 4]ct.Type_Id
		for m in inter.types {
			if u := _extract_contextual_this_type(c, m, depth + 1); u != ct.TYPE_NONE {
				if len(found) < cap(found) {
					append(&found, u)
				}
			}
		}
		if len(found) == 1 {
			return found[0]
		}
		if len(found) > 1 {
			res, _ := ct.make_intersection(&c.store, found[:])
			return res
		}
	case .Union:
		u := ct.store_union(&c.store, ctx)
		if u == nil || len(u.types) == 0 {
			return ct.TYPE_NONE
		}
		u_types := u.types
		found: [dynamic; 4]ct.Type_Id
		for m in u_types {
			if (ct.store_flags(&c.store, m) & ct.TYPE_FLAGS_NULLABLE) != {} {
				continue
			}
			if sub := _extract_contextual_this_type(c, m, depth + 1); sub != ct.TYPE_NONE {
				if len(found) < cap(found) {
					append(&found, sub)
				}
			}
		}
		if len(found) == 1 {
			return found[0]
		}
		if len(found) > 1 {
			res, _ := ct.make_union(&c.store, found[:])
			return res
		}
	}
	return ct.TYPE_NONE
}

@(private = "file", require_results)
_check_call_this_context :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Call_Expr,
	sigs: []ct.Sig_Id,
) -> (receiver_t: ct.Type_Id, this_ok: bool) {
	if len(sigs) == 0 {
		return ct.TYPE_NONE, true
	}
	any_has_this := false
	all_have_this := true
	for sid in sigs {
		sig := ct.store_signature(&c.store, sid)
		if sig != nil && sig.this_param != ct.TYPE_NONE {
			any_has_this = true
		} else {
			all_have_this = false
		}
	}
	if !any_has_this {
		return ct.TYPE_NONE, true
	}

	receiver_t = _extract_call_receiver_type(c, file_id, e.callee)
	if !all_have_this || c.diags == nil {
		return receiver_t, true
	}

	first_this := ct.TYPE_NONE
	for sid in sigs {
		sig := ct.store_signature(&c.store, sid)
		if sig == nil || sig.this_param == ct.TYPE_NONE {
			return receiver_t, true
		}
		eff_this := sig.this_param
		if len(sig.type_params) > 0 {
			// Erase method-local generic type parameters on `this: ReadonlyArray<T>` to their
			// constraint (or `unknown`) so uninstantiated `T` never causes false `this_context_mismatch`!
			tp_stack: [8]ct.Type_Id = ---
			dst_stack: [8]ct.Type_Id = ---
			tp_snap, tp_heap := _stack_or_heap_copy(sig.type_params, tp_stack[:], c.heap_alloc)
			dst_buf, dst_heap := _stack_or_heap_alloc(ct.Type_Id, dst_stack[:], len(tp_snap), c.heap_alloc)
			defer {
				if tp_heap { delete(tp_snap, c.heap_alloc) }
				if dst_heap { delete(dst_buf, c.heap_alloc) }
			}
			for tp, ti in tp_snap {
				con := get_type_param_constraint(c, tp)
				dst_buf[ti] = con if (con != ct.TYPE_NONE && con != tp) else ct.TYPE_UNKNOWN
			}
			if mapper, merr := ct.make_array_mapper(&c.store, tp_snap, dst_buf); merr == nil {
				eff_this = instantiate_type(c, eff_this, mapper)
			}
		}
		if first_this == ct.TYPE_NONE {
			first_this = eff_this
		}
		if _is_receiver_compatible_with_this_param(c, receiver_t, eff_this) {
			return receiver_t, true
		}
	}

	if first_this != ct.TYPE_NONE {
		emit_assign_error(
			c,
			file_id,
			e.span,
			diag.DIAG_T_THIS_CONTEXT,
			receiver_t,
			first_this,
			"this_context_mismatch",
			"the 'this' context of call is not assignable to signature's 'this' parameter",
		)
		return receiver_t, false
	}
	return receiver_t, true
}

@(private = "package", require_results)
_extract_call_receiver_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	callee: ast.Expr,
) -> ct.Type_Id {
	cur := callee
	for cur != nil {
		#partial switch e in cur {
		case ^ast.Paren_Expr:
			cur = e.expression if e != nil else nil
		case ^ast.Ts_Non_Null_Expr:
			cur = e.expression if e != nil else nil
		case ^ast.Chain_Expr:
			if e != nil {
				#partial switch ce in e.expression {
				case ^ast.Static_Member_Expr:
					cur = ce
				case ^ast.Computed_Member_Expr:
					cur = ce
				case ^ast.Private_Field_Expr:
					cur = ce
				case ^ast.Ts_Non_Null_Expr:
					cur = ce
				case:
					return ct.TYPE_VOID
				}
				continue
			}
			return ct.TYPE_VOID
		case ^ast.Static_Member_Expr:
			if e != nil {
				return _receiver_obj_type(c, file_id, e.object, e.optional)
			}
			return ct.TYPE_VOID
		case ^ast.Computed_Member_Expr:
			if e != nil {
				return _receiver_obj_type(c, file_id, e.object, e.optional)
			}
			return ct.TYPE_VOID
		case ^ast.Private_Field_Expr:
			if e != nil {
				return _receiver_obj_type(c, file_id, e.object, e.optional)
			}
			return ct.TYPE_VOID
		case:
			// Unbound function call (`fn(...)`, `const f = obj.m; f()`): `this` context is `void`.
			return ct.TYPE_VOID
		}
	}
	return ct.TYPE_VOID
}

@(private = "file", require_results)
_receiver_obj_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	obj_expr: ast.Expr,
	is_opt: bool,
) -> ct.Type_Id {
	if obj_expr == nil {
		return ct.TYPE_VOID
	}
	if _, is_super := ast.expr_without_parens(obj_expr).(^ast.Super_Expr); is_super {
		return c.cur_this_type if c.cur_this_type != ct.TYPE_NONE else ct.TYPE_ANY
	}
	t := _get_cached_node_type(c, file_id, ast.expr_id(obj_expr))
	if t == ct.TYPE_NONE {
		t = check_expr(c, file_id, obj_expr)
	}
	if is_opt && c.opts.strict_null_checks {
		nn, _ := ct.get_non_nullable_type(&c.store, t)
		return nn
	}
	return t
}

@(private = "package", require_results)
_is_receiver_compatible_with_this_param :: proc(
	c: ^Checker,
	receiver_t, this_param: ct.Type_Id,
) -> bool {
	if receiver_t == ct.TYPE_NONE || receiver_t == ct.TYPE_ANY || receiver_t == ct.TYPE_ERROR {
		return true
	}
	if this_param == ct.TYPE_NONE || this_param == ct.TYPE_ANY ||
		this_param == ct.TYPE_UNKNOWN || this_param == ct.TYPE_VOID {
		return true
	}
	if (ct.store_flags(&c.store, this_param) & ct.TYPE_FLAGS_INSTANTIABLE) != {} {
		if ct.store_kind(&c.store, this_param) == .Type_Parameter {
			if con := get_type_param_constraint(c, this_param); con != ct.TYPE_NONE {
				return is_type_assignable_to(c, receiver_t, con)
			}
		}
		return true
	}
	return is_type_assignable_to(c, receiver_t, this_param)
}

// TS2775: Assertions require every name in the call target to be declared with an explicit type annotation.
@(private = "file")
_check_assertion_call_explicit_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Call_Expr,
	sigs: []ct.Sig_Id,
) {
	if c == nil || c.diags == nil || e == nil || len(sigs) == 0 {
		return
	}
	has_asserts := false
	for sid in sigs {
		if sig := ct.store_signature(&c.store, sid); sig != nil {
			if sig.predicate.kind == .Asserts_Identifier || sig.predicate.kind == .Asserts_This {
				has_asserts = true
				break
			}
		}
	}
	if !has_asserts {
		return
	}
	if !_callee_has_explicit_type_annotation(c, file_id, e.callee) {
		emit_diag(
			c,
			file_id,
			e.span,
			diag.DIAG_T_TYPE_PREDICATE_ASSIGN,
			"assertion_requires_explicit_type",
			"explicit type annotation",
			"inferred assertion function",
			"assertions require every name in the call target to be declared with an explicit type annotation",
		)
	}
}

@(private = "file", require_results)
_callee_has_explicit_type_annotation :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	callee: ast.Expr,
) -> bool {
	if callee == nil {
		return true
	}
	cur := ast.expr_without_parens(callee)
	#partial switch n in cur {
	case ^ast.Ts_Non_Null_Expr:
		return n == nil || _callee_has_explicit_type_annotation(c, file_id, n.expression)
	case ^ast.Static_Member_Expr:
		if n == nil {
			return true
		}
		return _callee_has_explicit_type_annotation(c, file_id, n.object)
	case ^ast.Ident_Ref:
		if n == nil {
			return true
		}
		atom, in_pb := lookup_pb_atom(c, n.name)
		if !in_pb {
			return true
		}
		sym_id := binder.resolve_name(c.pb, file_id, n.id, atom, binder.SYMBOL_VALUE_MASK | {.Alias})
		if sym_id == binder.SYMBOL_ID_NONE {
			return true
		}
		if resolved, r_ok := _resolve_alias(c, sym_id); r_ok {
			sym_id = resolved
		}
		sym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, sym_id))
		if sym == nil {
			return true
		}
		// Function declarations, classes, namespaces, enums, and methods are inherently explicitly declared.
		if (sym.flags & {.Function, .Class, .Method, .Value_Module, .Namespace_Module, .Regular_Enum, .Const_Enum}) != {} {
			return true
		}
		decl_ref := sym.value_declaration
		if decl_ref == binder.NODE_REF_NONE && binder.symbol_has_decls(sym) {
			decl_ref = sym.first_decl
		}
		if decl_ref == binder.NODE_REF_NONE {
			return true
		}
		df := binder.get_file(c.pb, decl_ref.file)
		if df == nil || int(decl_ref.node) >= len(df.nodes) {
			return true
		}
		#partial switch d in df.nodes[decl_ref.node] {
		case ^ast.Variable_Declarator:
			return d == nil || d.type_annotation != nil
		case ^ast.Formal_Parameter:
			return d == nil || d.type_annotation != nil
		case ^ast.Property_Definition:
			return d == nil || d.type_annotation != nil
		}
	}
	return true
}

@(private = "file", require_results)
_is_symbol_constructor_call :: proc "contextless" (e: ^ast.Call_Expr) -> bool {
	if e == nil || e.callee == nil {
		return false
	}
	callee := ast.expr_without_parens(e.callee)
	#partial switch n in callee {
	case ^ast.Ident_Ref:
		return n != nil && n.name == "Symbol"
	case ^ast.Static_Member_Expr:
		if n != nil && n.property.name == "for" {
			if obj, ok := ast.expr_without_parens(n.object).(^ast.Ident_Ref); ok && obj != nil {
				return obj.name == "Symbol"
			}
		}
	}
	return false
}

// Synthesize a `Unique_Symbol` type for `Symbol(...)` / `Symbol.for(...)` calls when:
//   1. Contextually typed by an explicit `unique symbol` annotation (`const TAG: unique symbol = Symbol('tag')`), OR
//   2. Directly initializing an unannotated `const` variable or `readonly` class property (`const TAG = Symbol('tag')`).
@(private = "file", require_results)
_maybe_synthesize_unique_symbol_call :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Call_Expr,
) -> ct.Type_Id {
	if c.contextual_type != ct.TYPE_NONE {
		if ct.store_kind(&c.store, c.contextual_type) == .Unique_Symbol {
			return c.contextual_type
		}
		return ct.TYPE_ES_SYMBOL
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || int(e.id) >= len(f.parents) {
		return ct.TYPE_ES_SYMBOL
	}
	par_id := f.parents[e.id]
	if par_id == syntax.NODE_ID_NONE || int(par_id) >= len(f.nodes) {
		return ct.TYPE_ES_SYMBOL
	}
	#partial switch par in f.nodes[par_id] {
	case ^ast.Variable_Declarator:
		if par != nil && par.kind == .Const && par.type_annotation == nil {
			sym_id := _node_symbol(c, file_id, par.id)
			name := str.ATOM_NONE
			if sym := binder.get_symbol(c.pb, sym_id); sym != nil {
				name = sym.name
			}
			if us, err := ct.make_unique_symbol(&c.store, name, sym_id); err == nil {
				return us
			}
		}
	case ^ast.Property_Definition:
		if par != nil && (.Readonly in par.flags) && par.type_annotation == nil {
			sym_id := _node_symbol(c, file_id, par.id)
			name := str.ATOM_NONE
			if sym := binder.get_symbol(c.pb, sym_id); sym != nil {
				name = sym.name
			}
			if us, err := ct.make_unique_symbol(&c.store, name, sym_id); err == nil {
				return us
			}
		}
	}
	return ct.TYPE_ES_SYMBOL
}

@(private = "package", require_results)
_unique_symbol_prop_atom :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	idx_t: ct.Type_Id,
	idx_expr: ast.Expr,
) -> str.Atom {
	// Canonical unique symbol property key atom (`\x00__sym#<type_id>`) — matches
	// `type_node.odin`, `symbols.odin`, `flow.odin`, and `algebra.odin` on both reads and writes!
	if ct.store_kind(&c.store, idx_t) == .Unique_Symbol {
		if atom := _unique_symbol_key_atom(c, idx_t); atom != str.ATOM_NONE {
			return atom
		}
	}
	if idx_expr != nil {
		#partial switch k in ast.expr_without_parens(idx_expr) {
		case ^ast.Ident_Ref:
			if atom, ok := _property_key_atom(c, file_id, k, true); ok && atom != str.ATOM_NONE {
				return atom
			}
		case ^ast.Static_Member_Expr:
			if atom, ok := _property_key_atom(c, file_id, k, true); ok && atom != str.ATOM_NONE {
				return atom
			}
		}
	}
	return str.ATOM_NONE
}

// =============================================================================
// Logical Assignment Truthy/Falsy Helpers & Untyped `Function` Callability
// =============================================================================

@(private = "package", require_results)
_type_can_be_falsy :: proc(c: ^Checker, id: ct.Type_Id, depth: int = 0) -> bool {
	if id == ct.TYPE_NONE || depth >= 8 {
		return true
	}
	if ct.is_falsy_type(&c.store, id) {
		return true
	}
	f := ct.store_flags(&c.store, id)
	if (f & ct.Type_Flags{.Any, .Unknown, .Error_Flag, .Void, .Boolean, .String, .Number, .BigInt, .Type_Parameter, .Template_Literal, .String_Mapping, .Conditional, .Indexed_Access, .Substitution}) != {} {
		return true
	}
	if ct.store_kind(&c.store, id) == .Union {
		if u := ct.store_union(&c.store, id); u != nil {
			for m in u.types {
				if _type_can_be_falsy(c, m, depth + 1) {
					return true
				}
			}
		}
	}
	return false
}

@(private = "package", require_results)
_remove_definitely_falsy_types :: proc(c: ^Checker, id: ct.Type_Id, depth: int = 0) -> ct.Type_Id {
	if id == ct.TYPE_NONE || depth >= 8 {
		return id
	}
	if id == ct.TYPE_VOID || ct.is_falsy_type(&c.store, id) {
		return ct.TYPE_NEVER
	}
	f := ct.store_flags(&c.store, id)
	if .Boolean in f {
		return ct.TYPE_TRUE
	}
	if ct.store_kind(&c.store, id) == .Union {
		if u := ct.store_union(&c.store, id); u != nil && len(u.types) > 0 {
			u_stack: [16]ct.Type_Id = ---
			u_copy, u_heap := _stack_or_heap_copy(u.types, u_stack[:], c.heap_alloc)
			defer if u_heap {
				delete(u_copy, c.heap_alloc)
			}
			kept_stack: [16]ct.Type_Id = ---
			kept, kept_heap := _stack_or_heap_alloc(ct.Type_Id, kept_stack[:], len(u_copy), c.heap_alloc)
			defer if kept_heap {
				delete(kept, c.heap_alloc)
			}
			n := 0
			for m in u_copy {
				tm := _remove_definitely_falsy_types(c, m, depth + 1)
				if tm != ct.TYPE_NEVER {
					kept[n] = tm
					n += 1
				}
			}
			if n == 0 {
				return ct.TYPE_NEVER
			}
			res, _ := ct.make_union(&c.store, kept[:n])
			return res
		}
	}
	return id
}

@(private = "package", require_results)
_extract_definitely_falsy_types :: proc(c: ^Checker, id: ct.Type_Id, depth: int = 0) -> ct.Type_Id {
	if id == ct.TYPE_NONE || depth >= 8 {
		return ct.TYPE_NEVER
	}
	if ct.is_falsy_type(&c.store, id) {
		return id
	}
	f := ct.store_flags(&c.store, id)
	if (f & ct.Type_Flags{.Any, .Unknown, .Error_Flag}) != {} {
		return id
	}
	if .Boolean in f {
		return ct.TYPE_FALSE
	}
	if .String in f {
		lit, _ := ct.make_string_literal(&c.store, intern_str(c, ""), "")
		return lit
	}
	if .Number in f {
		lit, _ := ct.make_number_literal(&c.store, 0)
		return lit
	}
	if .BigInt in f {
		lit, _ := ct.make_bigint_literal(&c.store, intern_str(c, "0"), "0")
		return lit
	}
	if ct.store_kind(&c.store, id) == .Union {
		if u := ct.store_union(&c.store, id); u != nil && len(u.types) > 0 {
			u_stack: [16]ct.Type_Id = ---
			u_copy, u_heap := _stack_or_heap_copy(u.types, u_stack[:], c.heap_alloc)
			defer if u_heap {
				delete(u_copy, c.heap_alloc)
			}
			kept_stack: [16]ct.Type_Id = ---
			kept, kept_heap := _stack_or_heap_alloc(ct.Type_Id, kept_stack[:], len(u_copy), c.heap_alloc)
			defer if kept_heap {
				delete(kept, c.heap_alloc)
			}
			n := 0
			for m in u_copy {
				fm := _extract_definitely_falsy_types(c, m, depth + 1)
				if fm != ct.TYPE_NEVER {
					kept[n] = fm
					n += 1
				}
			}
			if n == 0 {
				return ct.TYPE_NEVER
			}
			res, _ := ct.make_union(&c.store, kept[:n])
			return res
		}
	}
	return ct.TYPE_NEVER
}

@(private = "package", require_results)
_is_untyped_function_type :: proc(c: ^Checker, type_id: ct.Type_Id, depth: int = 0) -> bool {
	if type_id == ct.TYPE_NONE || depth >= 8 {
		return false
	}
	_ensure_globals_cached(c)
	if c.global_function_sym == binder.SYMBOL_ID_NONE {
		return false
	}
	h := ct.store_header(&c.store, type_id)
	if h == nil {
		return false
	}
	#partial switch h.kind {
	case .Object:
		fn_sym := binder.get_canonical_symbol(c.pb, c.global_function_sym)
		if h.symbol != binder.SYMBOL_ID_NONE && binder.get_canonical_symbol(c.pb, h.symbol) == fn_sym {
			return true
		}
		ensure_object_members_resolved(c, type_id)
		obj := ct.store_object(&c.store, type_id)
		if obj == nil || len(ct.object_call_sigs(&c.store, obj)) > 0 || len(ct.object_construct_sigs(&c.store, obj)) > 0 {
			return false
		}
		// Fast out for non-function objects before checking structural assignability to `Function`.
		if _, has_bind := get_property_of_type(c, type_id, intern_str(c, "bind")); !has_bind {
			return false
		}
		fn_t := get_declared_type_of_symbol(c, c.global_function_sym)
		return fn_t != ct.TYPE_NONE && is_type_assignable_to(c, type_id, fn_t)
	case .Intersection:
		if inter := ct.store_intersection(&c.store, type_id); inter != nil {
			i_stack: [8]ct.Type_Id = ---
			i_copy, i_heap := _stack_or_heap_copy(inter.types, i_stack[:], c.heap_alloc)
			defer if i_heap {
				delete(i_copy, c.heap_alloc)
			}
			for m in i_copy {
				if _is_untyped_function_type(c, m, depth + 1) {
					return true
				}
			}
		}
	case .Type_Parameter:
		if con := get_type_param_constraint(c, type_id); con != ct.TYPE_NONE {
			return _is_untyped_function_type(c, con, depth + 1)
		}
	}
	return false
}

@(private = "file", require_results)
_make_untyped_function_call_sig :: proc(c: ^Checker) -> ct.Sig_Id {
	params := [1]ct.Param_Info{{
		name    = intern_str(c, "args"),
		type_id = make_array_type(c, ct.TYPE_ANY, false),
		is_rest = true,
	}}
	sid, s_err := ct.store_add_signature(&c.store, ct.Signature{
		params        = params[:],
		return_type   = ct.TYPE_ANY,
		min_arg_count = 0,
		has_rest      = true,
	})
	if s_err != nil {
		return ct.SIG_ID_NONE
	}
	return sid
}

// =============================================================================
// Structural `[Symbol.iterator]` / `[Symbol.asyncIterator]` Element Extraction
// =============================================================================

@(private = "package", require_results)
_get_symbol_iterator_element_type :: proc(
	c: ^Checker,
	type_id: ct.Type_Id,
	is_async: bool,
	depth: int = 0,
) -> (ct.Type_Id, bool) {
	if type_id == ct.TYPE_NONE || type_id == ct.TYPE_ANY || type_id == ct.TYPE_ERROR || depth >= 6 {
		return ct.TYPE_NONE, false
	}
	if ct.store_kind(&c.store, type_id) == .Type_Parameter {
		if base := get_base_constraint_type(c, type_id); base != ct.TYPE_NONE && base != type_id {
			return _get_symbol_iterator_element_type(c, base, is_async, depth + 1)
		}
		return ct.TYPE_NONE, false
	}
	if ct.store_kind(&c.store, type_id) == .Union {
		u := ct.store_union(&c.store, type_id)
		if u == nil || len(u.types) == 0 {
			return ct.TYPE_NONE, false
		}
		u_stack: [16]ct.Type_Id = ---
		u_copy, u_heap := _stack_or_heap_copy(u.types, u_stack[:], c.heap_alloc)
		defer if u_heap {
			delete(u_copy, c.heap_alloc)
		}
		parts_stack: [16]ct.Type_Id = ---
		parts, parts_heap := _stack_or_heap_alloc(ct.Type_Id, parts_stack[:], len(u_copy), c.heap_alloc)
		defer if parts_heap {
			delete(parts, c.heap_alloc)
		}
		for m, i in u_copy {
			if el, ok := get_iterable_element_type(c, m); ok {
				parts[i] = el
			} else if el2, ok2 := _get_symbol_iterator_element_type(c, m, is_async, depth + 1); ok2 {
				parts[i] = el2
			} else {
				return ct.TYPE_NONE, false
			}
		}
		res, _ := ct.make_union(&c.store, parts)
		return res, true
	}
	_ensure_globals_cached(c)
	if c.global_symbol_sym == binder.SYMBOL_ID_NONE {
		return ct.TYPE_NONE, false
	}
	sym_ctor_t := get_type_of_symbol(c, c.global_symbol_sym)
	well_known_name := "asyncIterator" if is_async else "iterator"
	wk_prop, has_wk := get_property_of_type(c, sym_ctor_t, intern_str(c, well_known_name))
	if !has_wk || ct.store_kind(&c.store, wk_prop.type_id) != .Unique_Symbol {
		return ct.TYPE_NONE, false
	}
	iter_atom := _unique_symbol_key_atom(c, wk_prop.type_id)
	if iter_atom == str.ATOM_NONE {
		return ct.TYPE_NONE, false
	}
	iter_prop, has_iter := get_property_of_type(c, type_id, iter_atom)
	if !has_iter {
		// In `async function*`, `yield*` can also delegate to synchronous iterables (`[Symbol.iterator]`).
		if is_async {
			return _get_symbol_iterator_element_type(c, type_id, false, depth + 1)
		}
		return ct.TYPE_NONE, false
	}
	if (.Optional in iter_prop.flags) && c.opts.strict_null_checks {
		return ct.TYPE_NONE, false
	}
	if iter_prop.type_id == ct.TYPE_ANY || iter_prop.type_id == ct.TYPE_ERROR {
		return ct.TYPE_ANY, true
	}
	sbuf: _Sig_Buf
	defer _sig_buf_destroy(&sbuf)
	_collect_signatures_buf(c, iter_prop.type_id, false, &sbuf)
	sigs := _sig_buf_slice(&sbuf)
	if len(sigs) == 0 {
		return ct.TYPE_NONE, false
	}
	sig: ^ct.Signature = nil
	for sid in sigs {
		cand := ct.store_signature(&c.store, sid)
		if cand != nil && cand.min_arg_count == 0 && cand.return_type != ct.TYPE_NONE {
			sig = cand
			break
		}
	}
	if sig == nil {
		return ct.TYPE_NONE, false
	}
	ret_t := sig.return_type
	if ret_t == ct.TYPE_ANY || ret_t == ct.TYPE_ERROR {
		return ct.TYPE_ANY, true
	}
	if el := _unwrap_generator_type_arg(c, ret_t, 0, is_async); el != ret_t && el != ct.TYPE_NONE {
		return el, true
	}
	if el, ok := get_iterable_element_type(c, ret_t); ok {
		return el, true
	}
	// TS2767: If the iterator declares a `return` property, it must be callable (when non-undefined).
	if ret_prop, has_ret := get_property_of_type(c, ret_t, intern_str(c, "return")); has_ret {
		rp_t := _strip_undefined_type(c, ret_prop.type_id) if (.Optional in ret_prop.flags) else ret_prop.type_id
		if rp_t != ct.TYPE_ANY && rp_t != ct.TYPE_ERROR && rp_t != ct.TYPE_NEVER && rp_t != ct.TYPE_UNDEFINED {
			rsbuf: _Sig_Buf
			_collect_signatures_buf(c, rp_t, false, &rsbuf)
			has_ret_call := len(_sig_buf_slice(&rsbuf)) > 0
			_sig_buf_destroy(&rsbuf)
			if !has_ret_call {
				return ct.TYPE_NONE, false
			}
		}
	}
	// Structurally inspect `ret_t.next().value` for custom iterators!
	next_prop, has_next := get_property_of_type(c, ret_t, intern_str(c, "next"))
	if !has_next || ((.Optional in next_prop.flags) && c.opts.strict_null_checks) {
		return ct.TYPE_NONE, false
	}
	if next_prop.type_id == ct.TYPE_ANY || next_prop.type_id == ct.TYPE_ERROR {
		return ct.TYPE_ANY, true
	}
	nsbuf: _Sig_Buf
	defer _sig_buf_destroy(&nsbuf)
	_collect_signatures_buf(c, next_prop.type_id, false, &nsbuf)
	nsigs := _sig_buf_slice(&nsbuf)
	if len(nsigs) == 0 {
		return ct.TYPE_NONE, false
	}
	nsig := ct.store_signature(&c.store, nsigs[0])
	if nsig == nil || nsig.return_type == ct.TYPE_NONE {
		return ct.TYPE_NONE, false
	}
	next_ret := nsig.return_type
	if is_async {
		next_ret = unwrap_awaited_type(c, next_ret)
	}
	if next_ret == ct.TYPE_ANY || next_ret == ct.TYPE_ERROR {
		return ct.TYPE_ANY, true
	}
	return _extract_iterator_result_value_type(c, next_ret)
}

// =============================================================================
// Enclosing Class & Protected/Private Constructor Accessibility Checks
// =============================================================================

@(private = "package", require_results)
_node_has_enclosing_class :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	node_id: syntax.Node_Id,
	target_class: binder.Symbol_Id,
	allow_derived: bool,
) -> bool {
	if c == nil || c.pb == nil || node_id == syntax.NODE_ID_NONE || file_id == binder.FILE_ID_NONE || target_class == binder.SYMBOL_ID_NONE {
		return false
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || int(node_id) >= len(f.parents) {
		return false
	}
	cur := f.parents[node_id]
	for _ in 0 ..< 128 {
		if cur == syntax.NODE_ID_NONE || int(cur) >= len(f.nodes) {
			return false
		}
		if cls, ok := f.nodes[cur].(^ast.Class_Node); ok && cls != nil {
			cls_sym := _node_symbol(c, file_id, cls.id)
			if cls_sym != binder.SYMBOL_ID_NONE {
				canon := binder.get_canonical_symbol(c.pb, cls_sym)
				if canon == target_class {
					return true
				}
				if allow_derived && _is_class_derived_from(c, canon, target_class) {
					return true
				}
			}
		}
		if int(cur) >= len(f.parents) {
			return false
		}
		cur = f.parents[cur]
	}
	return false
}

@(private = "file")
_check_constructor_accessibility :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	span: sp.Span,
	new_node: syntax.Node_Id,
	callee_t: ct.Type_Id,
	sigs: []ct.Sig_Id,
) {
	if c == nil || c.diags == nil || len(sigs) == 0 {
		return
	}
	target_class := binder.SYMBOL_ID_NONE
	if h := ct.store_header(&c.store, callee_t); h != nil && h.symbol != binder.SYMBOL_ID_NONE {
		target_class = binder.get_canonical_symbol(c.pb, h.symbol)
	}

	restricted_acc := ast.Ts_Accessibility.None
	decl_class := binder.SYMBOL_ID_NONE

	for sid in sigs {
		sig := ct.store_signature(&c.store, sid)
		if sig == nil {
			return
		}
		if sig.decl == binder.NODE_REF_NONE {
			// Synthesized default constructor on a derived class inherits its base class constructor's accessibility!
			if target_class == binder.SYMBOL_ID_NONE {
				return
			}
			inh_acc, inh_decl_cls := _find_inherited_constructor_accessibility(c, target_class)
			if inh_acc == .None {
				return
			}
			if restricted_acc == .None {
				restricted_acc = inh_acc
				decl_class = inh_decl_cls
			}
			continue
		}
		df := binder.get_file(c.pb, sig.decl.file)
		if df == nil || int(sig.decl.node) >= len(df.nodes) {
			return
		}
		md, is_md := df.nodes[sig.decl.node].(^ast.Method_Definition)
		if !is_md || md == nil || md.kind != .Constructor {
			return
		}
		if md.accessibility != .Private && md.accessibility != .Protected {
			// At least one public construct signature exists.
			return
		}
		if restricted_acc == .None {
			restricted_acc = md.accessibility
			// Find owning Class_Node for the constructor declaration.
			if int(md.id) < len(df.parents) {
				cur := df.parents[md.id]
				for _ in 0 ..< 8 {
					if cur == syntax.NODE_ID_NONE || int(cur) >= len(df.nodes) {
						break
					}
					if cls, ok := df.nodes[cur].(^ast.Class_Node); ok && cls != nil {
						decl_class = _node_symbol(c, sig.decl.file, cls.id)
						break
					}
					if int(cur) >= len(df.parents) {
						break
					}
					cur = df.parents[cur]
				}
			}
		}
	}

	if restricted_acc == .None {
		return
	}
	if decl_class == binder.SYMBOL_ID_NONE {
		decl_class = target_class
	}
	if decl_class == binder.SYMBOL_ID_NONE {
		return
	}

	if restricted_acc == .Private {
		if c.cur_class_sym != binder.SYMBOL_ID_NONE && binder.get_canonical_symbol(c.pb, c.cur_class_sym) == decl_class {
			return
		}
		if _node_has_enclosing_class(c, file_id, new_node, decl_class, false) {
			return
		}
		emit_diag(
			c,
			file_id,
			span,
			diag.DIAG_T_ACCESSIBILITY,
			"private_constructor_access",
			"accessible constructor",
			type_string(c, callee_t),
			"constructor of class is private and only accessible within the class declaration",
		)
		return
	}

	// TS2674: Protected constructor is constructable within `target_class` or any subclass derived from `target_class`.
	allowed_class := target_class if target_class != binder.SYMBOL_ID_NONE else decl_class
	if c.cur_class_sym != binder.SYMBOL_ID_NONE {
		cur_canon := binder.get_canonical_symbol(c.pb, c.cur_class_sym)
		if cur_canon == allowed_class || _is_class_derived_from(c, cur_canon, allowed_class) {
			return
		}
	}
	if _node_has_enclosing_class(c, file_id, new_node, allowed_class, true) {
		return
	}
	emit_diag(
		c,
		file_id,
		span,
		diag.DIAG_T_ACCESSIBILITY,
		"protected_constructor_access",
		"accessible constructor",
		type_string(c, callee_t),
		"constructor of class is protected and only accessible within the class declaration",
	)
}

@(private = "file", require_results)
_find_inherited_constructor_accessibility :: proc(
	c: ^Checker,
	cls_sym: binder.Symbol_Id,
	depth: int = 0,
) -> (ast.Ts_Accessibility, binder.Symbol_Id) {
	if depth >= 16 || cls_sym == binder.SYMBOL_ID_NONE {
		return .None, binder.SYMBOL_ID_NONE
	}
	canon := binder.get_canonical_symbol(c.pb, cls_sym)
	inst_t := get_declared_type_of_symbol(c, canon)
	if inst_t == ct.TYPE_NONE || inst_t == ct.TYPE_ERROR || ct.store_kind(&c.store, inst_t) != .Object {
		return .None, binder.SYMBOL_ID_NONE
	}
	ensure_object_members_resolved(c, inst_t)
	obj := ct.store_object(&c.store, inst_t)
	if obj == nil {
		return .None, binder.SYMBOL_ID_NONE
	}
	bases := ct.object_base_types(&c.store, obj)
	for bt in bases {
		bh := ct.store_header(&c.store, bt)
		if bh == nil || bh.kind != .Object || bh.symbol == binder.SYMBOL_ID_NONE {
			continue
		}
		base_canon := binder.get_canonical_symbol(c.pb, bh.symbol)
		base_sym := binder.get_symbol(c.pb, base_canon)
		if base_sym == nil || (.Class not_in base_sym.flags) {
			continue
		}
		dref := base_sym.value_declaration
		if df := binder.get_file(c.pb, dref.file); df != nil && dref.node != syntax.NODE_ID_NONE && int(dref.node) < len(df.nodes) {
			if bcls, ok := df.nodes[dref.node].(^ast.Class_Node); ok && bcls != nil && bcls.body != nil {
				found_ctor := false
				acc := ast.Ts_Accessibility.None
				for elem in bcls.body.body {
					if md, is_md := elem.(^ast.Method_Definition); is_md && md != nil && md.kind == .Constructor {
						found_ctor = true
						if md.accessibility != .Private && md.accessibility != .Protected {
							return .None, binder.SYMBOL_ID_NONE
						}
						if acc == .None {
							acc = md.accessibility
						}
					}
				}
				if found_ctor {
					return acc, base_canon
				}
			}
		}
		if inh_acc, inh_cls := _find_inherited_constructor_accessibility(c, base_canon, depth + 1); inh_acc != .None {
			return inh_acc, inh_cls
		}
	}
	return .None, binder.SYMBOL_ID_NONE
}

// =============================================================================
// Typed `Function.prototype.{call, apply, bind}` (`strictBindCallApply`)
// =============================================================================

@(private = "file", require_results)
_try_check_fn_bind_call_apply :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Call_Expr,
	mem: ^ast.Static_Member_Expr,
	in_chain: bool,
	chain_short: ^bool,
) -> (ret_t: ct.Type_Id, fallback_callee: ct.Type_Id, handled: bool) {
	recv_t := _check_chain_child(c, file_id, mem.object, chain_short) if in_chain else check_expr(c, file_id, mem.object)
	is_mem_opt := mem.optional || (in_chain && chain_short == nil && _expr_is_optional_chain(mem.object))
	eff_recv, mem_became_opt := _unwrap_nullish_for_access(c, file_id, ast.expr_span(mem.object), recv_t, is_mem_opt)
	if mem_became_opt && chain_short != nil {
		chain_short^ = true
	}
	if eff_recv == ct.TYPE_ANY || eff_recv == ct.TYPE_ERROR || eff_recv == ct.TYPE_NEVER {
		return ct.TYPE_NONE, _finish_static_member_lookup(c, file_id, mem, eff_recv, mem_became_opt, chain_short), false
	}

	// Respect explicit user-defined own properties named `call` / `apply` / `bind` (e.g. non-Function APIs).
	if ct.store_kind(&c.store, eff_recv) == .Object {
		ensure_object_members_resolved(c, eff_recv)
		if obj := ct.store_object(&c.store, eff_recv); obj != nil {
			if _, has_own := ct.object_find_prop(&c.store, obj, intern_str(c, mem.property.name)); has_own {
				return ct.TYPE_NONE, _finish_static_member_lookup(c, file_id, mem, eff_recv, mem_became_opt, chain_short), false
			}
		}
	}

	recv_buf: _Sig_Buf
	_collect_signatures_buf(c, eff_recv, false, &recv_buf)
	defer _sig_buf_destroy(&recv_buf)
	recv_sigs := _sig_buf_slice(&recv_buf)
	if len(recv_sigs) == 0 {
		return ct.TYPE_NONE, _finish_static_member_lookup(c, file_id, mem, eff_recv, mem_became_opt, chain_short), false
	}

	call_opt := e.optional || mem_became_opt
	if call_opt && chain_short != nil {
		chain_short^ = true
	}

	if !c.opts.strict_bind_call_apply {
		for arg in e.arguments {
			_check_argument_expr(c, file_id, arg, ct.TYPE_NONE)
		}
		ret := ct.TYPE_ANY
		if call_opt && chain_short == nil && c.opts.strict_null_checks {
			ret, _ = ct.make_union2(&c.store, ret, ct.TYPE_UNDEFINED)
		}
		return ret, ct.TYPE_NONE, true
	}

	method_name := mem.property.name
	synth_buf: _Sig_Buf
	defer _sig_buf_destroy(&synth_buf)

	has_spread_arg := false
	for arg in e.arguments {
		if _, is_sp := arg.(^ast.Spread_Element); is_sp {
			has_spread_arg = true
			break
		}
	}
	bound_count := max(len(e.arguments) - 1, 0)

	for sid in recv_sigs {
		orig_ptr := ct.store_signature(&c.store, sid)
		if orig_ptr == nil {
			continue
		}
		orig := orig_ptr^
		this_t := orig.this_param if orig.this_param != ct.TYPE_NONE else ct.TYPE_ANY
		this_optional := orig.this_param == ct.TYPE_NONE || orig.this_param == ct.TYPE_ANY ||
			orig.this_param == ct.TYPE_UNKNOWN || orig.this_param == ct.TYPE_VOID

		switch method_name {
		case "call":
			n_params := 1 + len(orig.params)
			p_stack: [8]ct.Param_Info = ---
			params, p_heap := _stack_or_heap_alloc(ct.Param_Info, p_stack[:], n_params, c.heap_alloc)
			if len(params) != n_params {
				continue
			}
			params[0] = ct.Param_Info{
				name        = intern_str(c, "thisArg"),
				type_id     = this_t,
				is_optional = this_optional && orig.min_arg_count == 0,
			}
			for p, pi in orig.params {
				params[1 + pi] = p
			}
			min_args := u32(0) if (this_optional && orig.min_arg_count == 0) else (1 + orig.min_arg_count)
			new_sid, s_err := ct.store_add_signature(&c.store, ct.Signature{
				type_params   = orig.type_params,
				params        = params,
				return_type   = orig.return_type,
				min_arg_count = min_args,
				has_rest      = orig.has_rest,
			})
			if p_heap {
				delete(params, c.heap_alloc)
			}
			if s_err == nil {
				_sig_buf_push(&synth_buf, new_sid, c.heap_alloc)
			}

		case "apply":
			args_tup := _build_params_tuple_type(c, &orig)
			// Match `CallableFunction.apply<T, A extends any[], R>(this: (this: T, ...args: A) => R, thisArg: T, args: A): R`:
			// `A` is constrained to mutable `any[]`, so a readonly tuple/array parameter list
			// (e.g. `Args extends readonly unknown[]` or `readonly number[]`) clamps to mutable `any[]`!
			if args_tup != ct.TYPE_ANY && args_tup != ct.TYPE_ERROR {
				any_arr := make_array_type(c, ct.TYPE_ANY, false)
				if !is_type_assignable_to(c, args_tup, any_arr) {
					args_tup = any_arr
				}
			}
			args_optional := orig.min_arg_count == 0
			params := [2]ct.Param_Info{
				{
					name        = intern_str(c, "thisArg"),
					type_id     = this_t,
					is_optional = this_optional && args_optional,
				},
				{
					name        = intern_str(c, "args"),
					type_id     = args_tup,
					is_optional = args_optional,
				},
			}
			min_args := u32(0)
			if !args_optional {
				min_args = 2
			} else if !this_optional {
				min_args = 1
			}
			new_sid, s_err := ct.store_add_signature(&c.store, ct.Signature{
				type_params   = orig.type_params,
				params        = params[:],
				return_type   = orig.return_type,
				min_arg_count = min_args,
			})
			if s_err == nil {
				_sig_buf_push(&synth_buf, new_sid, c.heap_alloc)
			}

		case "bind":
			// When binding ONLY `thisArg` (`bound_count == 0 && !has_spread_arg`) on an overloaded
			// callable (`len(recv_sigs) > 1`), preserve ALL overloads on the returned bound function
			// (matching TS `strictBindCallApply` — fixes `this.superRefine.bind(this)`, `.default.bind(this)`, `.catch.bind(this)`!).
			if len(recv_sigs) > 1 && !has_spread_arg && bound_count == 0 {
				bound_sigs, bs_err := make([dynamic]ct.Sig_Id, 0, len(recv_sigs), c.heap_alloc)
				if bs_err == nil {
					defer delete(bound_sigs)
					this_types, tt_err := make([dynamic]ct.Type_Id, 0, len(recv_sigs), c.heap_alloc)
					defer if tt_err == nil {
						delete(this_types)
					}
					all_this_opt := true
					for rsid in recv_sigs {
						rs_ptr := ct.store_signature(&c.store, rsid)
						if rs_ptr == nil {
							continue
						}
						rs := rs_ptr^
						if rs.this_param != ct.TYPE_NONE && rs.this_param != ct.TYPE_ANY && rs.this_param != ct.TYPE_UNKNOWN {
							all_this_opt = false
							if tt_err == nil {
								_, _ = append(&this_types, rs.this_param)
							}
						}
						if new_rsid, add_e := ct.store_add_signature(&c.store, ct.Signature{
							type_params   = rs.type_params,
							params        = rs.params,
							predicate     = rs.predicate,
							return_type   = rs.return_type,
							min_arg_count = rs.min_arg_count,
							has_rest      = rs.has_rest,
						}); add_e == nil {
							_, _ = append(&bound_sigs, new_rsid)
						}
					}
					if len(bound_sigs) > 0 {
						ret_fn_obj, ro_err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
						if ro_err == nil {
							_ = ct.object_freeze_members(&c.store, ret_fn_obj, nil, bound_sigs[:])
							bind_this_t := ct.TYPE_ANY
							if len(this_types) == 1 {
								bind_this_t = this_types[0]
							} else if len(this_types) > 1 {
								bind_this_t, _ = ct.make_intersection(&c.store, this_types[:])
							}
							bp := [1]ct.Param_Info{{
								name        = intern_str(c, "thisArg"),
								type_id     = bind_this_t,
								is_optional = all_this_opt,
							}}
							bind_min := u32(0) if all_this_opt else u32(1)
							if new_sid, s_err := ct.store_add_signature(&c.store, ct.Signature{
								params        = bp[:],
								return_type   = ret_fn_obj,
								min_arg_count = bind_min,
							}); s_err == nil {
								_sig_buf_push(&synth_buf, new_sid, c.heap_alloc)
								break
							}
						}
					}
				}
			}

			fixed_n := len(orig.params) - (1 if (orig.has_rest && len(orig.params) > 0) else 0)
			k := 0 if has_spread_arg else bound_count
			take_k := k if orig.has_rest else min(k, fixed_n)

			// Build returned bound function signature (with `this` stripped and first `take_k` args bound).
			rem_fixed := max(fixed_n - take_k, 0)
			rem_total := rem_fixed + (1 if orig.has_rest else 0)
			rp_stack: [8]ct.Param_Info = ---
			rem_params: []ct.Param_Info
			rem_heap := false
			if rem_total > 0 {
				rp, rp_h := _stack_or_heap_alloc(ct.Param_Info, rp_stack[:], rem_total, c.heap_alloc)
				if len(rp) != rem_total {
					continue
				}
				rem_heap = rp_h
				for i in 0 ..< rem_fixed {
					rp[i] = orig.params[take_k + i]
				}
				if orig.has_rest && len(orig.params) > 0 {
					rp[rem_fixed] = orig.params[len(orig.params) - 1]
				}
				rem_params = rp
			}
			rem_min := u32(max(int(orig.min_arg_count) - take_k, 0))
			ret_sig_id, rs_err := ct.store_add_signature(&c.store, ct.Signature{
				type_params   = orig.type_params if take_k == 0 else nil,
				params        = rem_params,
				predicate     = orig.predicate if take_k == 0 else ct.Type_Predicate_Info{},
				return_type   = orig.return_type,
				min_arg_count = rem_min,
				has_rest      = orig.has_rest,
			})
			if rem_heap {
				delete(rem_params, c.heap_alloc)
			}
			if rs_err != nil {
				continue
			}
			ret_fn_obj, ro_err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
			if ro_err != nil {
				continue
			}
			ret_sigs := [1]ct.Sig_Id{ret_sig_id}
			_ = ct.object_freeze_members(&c.store, ret_fn_obj, nil, ret_sigs[:])

			// Build `.bind(thisArg, arg0, ..., arg_{take_k-1})` call signature.
			bp_stack: [8]ct.Param_Info = ---
			bind_params, bp_heap := _stack_or_heap_alloc(ct.Param_Info, bp_stack[:], 1 + take_k, c.heap_alloc)
			if len(bind_params) != 1 + take_k {
				continue
			}
			bind_params[0] = ct.Param_Info{
				name        = intern_str(c, "thisArg"),
				type_id     = this_t,
				is_optional = this_optional && take_k == 0,
			}
			for i in 0 ..< take_k {
				if i < fixed_n {
					bind_params[1 + i] = orig.params[i]
				} else if pt, ok := _sig_param_type_at(c, &orig, i); ok {
					bind_params[1 + i] = ct.Param_Info{
						name    = str.ATOM_NONE,
						type_id = pt,
					}
				}
			}
			bind_min := u32(0) if (this_optional && take_k == 0) else u32(1 + take_k)
			new_sid, s_err := ct.store_add_signature(&c.store, ct.Signature{
				type_params   = orig.type_params if take_k > 0 else nil,
				params        = bind_params,
				return_type   = ret_fn_obj,
				min_arg_count = bind_min,
				has_rest      = has_spread_arg,
			})
			if bp_heap {
				delete(bind_params, c.heap_alloc)
			}
			if s_err == nil {
				_sig_buf_push(&synth_buf, new_sid, c.heap_alloc)
			}
		}
	}

	synth_sigs := _sig_buf_slice(&synth_buf)
	if len(synth_sigs) == 0 {
		return ct.TYPE_NONE, _finish_static_member_lookup(c, file_id, mem, eff_recv, mem_became_opt, chain_short), false
	}

	ret_t = _resolve_call_against_signatures(c, file_id, e.span, synth_sigs, e.type_arguments, e.arguments, false)
	if call_opt && chain_short == nil && c.opts.strict_null_checks {
		ret_t, _ = ct.make_union2(&c.store, ret_t, ct.TYPE_UNDEFINED)
	}
	return ret_t, ct.TYPE_NONE, true
}

@(private = "file", require_results)
_build_params_tuple_type :: proc(c: ^Checker, sig: ^ct.Signature) -> ct.Type_Id {
	n := len(sig.params)
	if n == 0 {
		tup, _ := ct.make_tuple_type(&c.store, nil)
		return tup
	}
	if n == 1 && sig.params[0].is_rest {
		return sig.params[0].type_id
	}
	elems_stack: [16]ct.Type_Id = ---
	flags_stack: [16]ct.Tuple_Elem_Flags = ---
	elems, e_heap := _stack_or_heap_alloc(ct.Type_Id, elems_stack[:], n, c.heap_alloc)
	flags, f_heap := _stack_or_heap_alloc(ct.Tuple_Elem_Flags, flags_stack[:], n, c.heap_alloc)
	defer {
		if e_heap {
			delete(elems, c.heap_alloc)
		}
		if f_heap {
			delete(flags, c.heap_alloc)
		}
	}
	for p, i in sig.params {
		if p.is_rest {
			if arr_el, _, is_arr := get_array_element_type(c, p.type_id); is_arr {
				elems[i] = arr_el
				flags[i] = {.Rest}
			} else {
				elems[i] = p.type_id
				flags[i] = {.Variadic}
			}
		} else if p.is_optional {
			elems[i] = p.type_id
			flags[i] = {.Optional}
		} else {
			elems[i] = p.type_id
			flags[i] = {.Required}
		}
	}
	return eval_tuple_type(c, elems, flags, nil, false)
}

// =============================================================================
// Mixin Intersection Construct Signature Filtering
// =============================================================================

// Collect construct signatures across an intersection of constructor types (e.g. stacked
// mixins `Activatable_Ctor & Tagged_Ctor & Entity_Ctor`). When a class constructor member
// (`Is_Constructor_Type`) produces a return type that is a strict subtype of another
// member's construct return type, the subsumed base constructor signature is omitted so
// `InstanceType<T>` and `new RichEntity(...)` preserve all stacked mixin layers!
@(private = "file")
_collect_intersection_construct_sigs_buf :: proc(
	c: ^Checker,
	members_in: []ct.Type_Id,
	out: ^_Sig_Buf,
) {
	m_stack: [16]ct.Type_Id = ---
	members, m_heap := _stack_or_heap_copy(members_in, m_stack[:], c.heap_alloc)
	defer if m_heap {
		delete(members, c.heap_alloc)
	}

	Entry :: struct {
		sid:          ct.Sig_Id,
		ret:          ct.Type_Id,
		is_class_ctr: bool,
	}
	entries_stack: [16]Entry = ---
	entries_dyn: [dynamic]Entry
	defer if entries_dyn.allocator.procedure != nil {
		delete(entries_dyn)
	}
	entry_count := 0
	has_class_ctr := false

	for m in members {
		mh := ct.store_header(&c.store, m)
		is_cls := mh != nil && mh.kind == .Object && (.Is_Constructor_Type in mh.object_flags)
		mbuf: _Sig_Buf
		_collect_signatures_buf(c, m, true, &mbuf)
		msigs := _sig_buf_slice(&mbuf)
		for sid in msigs {
			sig := ct.store_signature(&c.store, sid)
			ret := sig.return_type if sig != nil else ct.TYPE_NONE
			if is_cls {
				has_class_ctr = true
			}
			ent := Entry{sid = sid, ret = ret, is_class_ctr = is_cls}
			if entries_dyn.allocator.procedure == nil {
				if entry_count < len(entries_stack) {
					entries_stack[entry_count] = ent
					entry_count += 1
				} else {
					entries_dyn, _ = make([dynamic]Entry, entry_count, entry_count * 2, c.heap_alloc)
					copy(entries_dyn[:], entries_stack[:entry_count])
					_, _ = append(&entries_dyn, ent)
				}
			} else {
				_, _ = append(&entries_dyn, ent)
			}
		}
		_sig_buf_destroy(&mbuf)
	}

	entries := entries_dyn[:] if entries_dyn.allocator.procedure != nil else entries_stack[:entry_count]
	if len(entries) <= 1 {
		for ent in entries {
			_sig_buf_push(out, ent.sid, c.heap_alloc)
		}
		return
	}

	// TS 2.2+ Mixin constructor intersection synthesis (`tsgo` `getIntersectionConstructSignatures`):
	// Classify constructable constituents into mixin constructors (single construct signature
	// `new (...args: any[]) => R`) vs base constructors. If at least one mixin constructor is
	// present alongside other constructable members, synthesize construct signatures preserving
	// the non-mixin constructor's parameter lists while intersecting ALL constructable return types!
	mixin_rets: [dynamic]ct.Type_Id
	defer if mixin_rets.allocator.procedure != nil {
		delete(mixin_rets)
	}
	non_mixin_sids: [dynamic]ct.Sig_Id
	defer if non_mixin_sids.allocator.procedure != nil {
		delete(non_mixin_sids)
	}
	mixin_count := 0
	non_mixin_member_count := 0
	for m in members {
		mbuf: _Sig_Buf
		_collect_signatures_buf(c, m, true, &mbuf)
		msigs := _sig_buf_slice(&mbuf)
		if len(msigs) == 0 {
			_sig_buf_destroy(&mbuf)
			continue
		}
		if len(msigs) == 1 && _is_mixin_construct_signature(c, msigs[0]) {
			if sig := ct.store_signature(&c.store, msigs[0]); sig != nil && sig.return_type != ct.TYPE_NONE {
				if mixin_rets.allocator.procedure == nil {
					mixin_rets, _ = make([dynamic]ct.Type_Id, 0, 4, c.heap_alloc)
				}
				_, _ = append(&mixin_rets, sig.return_type)
				mixin_count += 1
			}
		} else {
			non_mixin_member_count += 1
			if non_mixin_sids.allocator.procedure == nil {
				non_mixin_sids, _ = make([dynamic]ct.Sig_Id, 0, len(msigs), c.heap_alloc)
			}
			for sid in msigs {
				_, _ = append(&non_mixin_sids, sid)
			}
		}
		_sig_buf_destroy(&mbuf)
	}

	if mixin_count > 0 && (non_mixin_member_count > 0 || mixin_count >= 2) {
		if non_mixin_member_count == 0 {
			// All constructable members are mixin constructors (e.g. `typeof M1 & typeof M2`):
			// synthesize `new (...args: any[]) => M1 & M2`!
			combined_ret, _ := ct.make_intersection(&c.store, mixin_rets[:])
			rest_param := [1]ct.Param_Info{{
				name    = intern_str(c, "args"),
				type_id = make_array_type(c, ct.TYPE_ANY, false),
				is_rest = true,
			}}
			if synth_sid, s_err := ct.store_add_signature(&c.store, ct.Signature{
				params        = rest_param[:],
				return_type   = combined_ret,
				min_arg_count = 0,
				has_rest      = true,
			}); s_err == nil {
				_sig_buf_push(out, synth_sid, c.heap_alloc)
				return
			}
		} else {
			// Mixin constructor(s) combined with concrete base constructor(s):
			// keep each base construct overload's params & type params, intersecting its return
			// type with every mixin's return type!
			for bsid in non_mixin_sids {
				bsig_ptr := ct.store_signature(&c.store, bsid)
				if bsig_ptr == nil {
					continue
				}
				bsig := bsig_ptr^
				ret_parts_stack: [16]ct.Type_Id = ---
				ret_parts, rp_heap := _stack_or_heap_alloc(ct.Type_Id, ret_parts_stack[:], len(mixin_rets) + 1, c.heap_alloc)
				if len(ret_parts) == len(mixin_rets) + 1 {
					for mr, i in mixin_rets {
						ret_parts[i] = mr
					}
					ret_parts[len(mixin_rets)] = bsig.return_type
					combined_ret, _ := ct.make_intersection(&c.store, ret_parts)
					if rp_heap {
						delete(ret_parts, c.heap_alloc)
					}
					if synth_sid, s_err := ct.store_add_signature(&c.store, ct.Signature{
						type_params   = bsig.type_params,
						params        = bsig.params,
						this_param    = bsig.this_param,
						predicate     = bsig.predicate,
						return_type   = combined_ret,
						min_arg_count = bsig.min_arg_count,
						has_rest      = bsig.has_rest,
					}); s_err == nil {
						_sig_buf_push(out, synth_sid, c.heap_alloc)
					}
				} else if rp_heap {
					delete(ret_parts, c.heap_alloc)
				}
			}
			if len(_sig_buf_slice(out)) > 0 {
				return
			}
		}
	}

	if !has_class_ctr {
		for ent in entries {
			_sig_buf_push(out, ent.sid, c.heap_alloc)
		}
		return
	}

	for ent, i in entries {
		subsumed := false
		if ent.ret != ct.TYPE_NONE && ent.ret != ct.TYPE_ANY && ent.ret != ct.TYPE_ERROR {
			for other, j in entries {
				if i == j || !other.is_class_ctr {
					continue
				}
				if other.ret == ct.TYPE_NONE || other.ret == ct.TYPE_ANY || other.ret == ct.TYPE_ERROR || other.ret == ent.ret {
					continue
				}
				if is_type_subtype_of(c, other.ret, ent.ret) && !is_type_subtype_of(c, ent.ret, other.ret) {
					subsumed = true
					break
				}
			}
		}
		if !subsumed {
			_sig_buf_push(out, ent.sid, c.heap_alloc)
		}
	}
}

// Return true for JS/TS indirect call idiom `(0, obj.fn)(...)` / `(0, eval)(...)` / `(0, obj.fn)` tagged template.
@(private = "package", require_results)
_is_indirect_call_sequence :: proc(c: ^Checker, file_id: binder.File_Id, e: ^ast.Sequence_Expr) -> bool {
	if c == nil || c.pb == nil || e == nil || len(e.expressions) != 2 || file_id == binder.FILE_ID_NONE {
		return false
	}
	num, is_num := e.expressions[0].(^ast.Numeric_Literal)
	if !is_num || num == nil || num.raw != "0" {
		return false
	}
	right_ok := false
	#partial switch r in e.expressions[1] {
	case ^ast.Static_Member_Expr, ^ast.Computed_Member_Expr, ^ast.Private_Field_Expr:
		right_ok = true
	case ^ast.Ident_Ref:
		right_ok = r != nil && r.name == "eval"
	}
	if !right_ok {
		return false
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || int(e.id) >= len(f.parents) {
		return false
	}
	par_id := f.parents[e.id]
	if par_id == syntax.NODE_ID_NONE || int(par_id) >= len(f.nodes) {
		return false
	}
	if _, is_paren := f.nodes[par_id].(^ast.Paren_Expr); !is_paren {
		return false
	}
	if int(par_id) >= len(f.parents) {
		return false
	}
	gp_id := f.parents[par_id]
	if gp_id == syntax.NODE_ID_NONE || int(gp_id) >= len(f.nodes) {
		return false
	}
	#partial switch gp in f.nodes[gp_id] {
	case ^ast.Call_Expr:
		return gp != nil && ast.expr_id(gp.callee) == par_id
	case ^ast.Tagged_Template_Expr:
		return gp != nil && ast.expr_id(gp.tag) == par_id
	}
	return false
}

@(private = "package", require_results)
_resolve_dynamic_import_namespace :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	source_expr: ast.Expr,
) -> ct.Type_Id {
	if source_expr == nil {
		return ct.TYPE_ANY
	}
	str_lit, is_str := ast.expr_without_parens(source_expr).(^ast.String_Literal)
	if !is_str || str_lit == nil {
		return ct.TYPE_ANY
	}
	spec := string(str_lit.value)
	target_file, has_edge := binder.program_binder_get_module_edge(c.pb, file_id, spec)
	amb_mod := binder.SYMBOL_ID_NONE
	if has_edge {
		tf := binder.get_file(c.pb, target_file)
		if tf != nil {
			if tf.module_symbol != binder.SYMBOL_ID_NONE {
				ns_t := get_type_of_symbol(c, tf.module_symbol)
				return _ensure_dynamic_import_default_prop(c, tf.module_symbol, ns_t)
			}
			if tf.export_assignment != binder.SYMBOL_ID_NONE {
				return get_type_of_symbol(c, tf.export_assignment)
			}
		}
		amb_mod = binder.get_ambient_module(c.pb, spec)
	} else {
		amb_mod = binder.get_ambient_module(c.pb, spec)
		if amb_mod == binder.SYMBOL_ID_NONE && c.prog != nil {
			if _, matched_sym, ok := program.program_match_ambient_module(c.prog, spec); ok {
				amb_mod = matched_sym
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

// Ensures `export default <expr>` (which uses `.Export_Value` flag) is visible as `.default`
// on a dynamically imported module namespace object even before `SYMBOL_VALUE_MASK` includes `.Export_Value`.
@(private = "file", require_results)
_ensure_dynamic_import_default_prop :: proc(c: ^Checker, mod_sym_id: binder.Symbol_Id, ns_t: ct.Type_Id) -> ct.Type_Id {
	if ct.store_kind(&c.store, ns_t) != .Object {
		return ns_t
	}
	ensure_object_members_resolved(c, ns_t)
	ns_obj := ct.store_object(&c.store, ns_t)
	if ns_obj == nil {
		return ns_t
	}
	if _, has_def := ct.object_find_prop(&c.store, ns_obj, str.ATOM_DEFAULT); has_def {
		return ns_t
	}
	msym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, mod_sym_id))
	if msym == nil || msym.exports == binder.SYMBOL_TABLE_ID_NONE {
		return ns_t
	}
	def_sym_id, found_def := binder.symbol_table_pool_get(&c.pb.tables, msym.exports, str.ATOM_DEFAULT)
	if !found_def {
		return ns_t
	}
	def_sym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, def_sym_id))
	if def_sym == nil || (.Export_Value not_in def_sym.flags) {
		return ns_t
	}
	def_t := get_type_of_symbol(c, def_sym_id)
	out_id, err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	if err != nil {
		return ns_t
	}
	mb_mark := member_builder_push(c)
	defer member_builder_pop(c, mb_mark)
	for p in ct.object_props(&c.store, ns_obj) {
		_ = member_builder_add_prop(c, mb_mark, p)
	}
	_ = member_builder_add_prop(c, mb_mark, ct.Prop_Info{
		name    = str.ATOM_DEFAULT,
		type_id = def_t,
		symbol  = def_sym_id,
		flags   = {.Readonly},
	})
	member_builder_freeze(c, out_id, mb_mark)
	return out_id
}

// Extract `.value` element type from an IteratorResult<T, TReturn> (or union of YieldResult | ReturnResult).
@(private = "file", require_results)
_extract_iterator_result_value_type :: proc(c: ^Checker, res_t: ct.Type_Id) -> (ct.Type_Id, bool) {
	if res_t == ct.TYPE_NONE {
		return ct.TYPE_NONE, false
	}
	if res_t == ct.TYPE_ANY || res_t == ct.TYPE_ERROR {
		return ct.TYPE_ANY, true
	}
	val_atom := intern_str(c, "value")
	done_atom := intern_str(c, "done")
	if ct.store_kind(&c.store, res_t) == .Union {
		u := ct.store_union(&c.store, res_t)
		if u == nil || len(u.types) == 0 {
			return ct.TYPE_NONE, false
		}
		u_stack: [16]ct.Type_Id = ---
		u_copy, u_heap := _stack_or_heap_copy(u.types, u_stack[:], c.heap_alloc)
		defer if u_heap {
			delete(u_copy, c.heap_alloc)
		}
		vals_stack: [16]ct.Type_Id = ---
		vals, vals_heap := _stack_or_heap_alloc(ct.Type_Id, vals_stack[:], len(u_copy), c.heap_alloc)
		defer if vals_heap {
			delete(vals, c.heap_alloc)
		}
		vals_len := 0
		any_obj := false
		for m in u_copy {
			if m == ct.TYPE_ANY {
				return ct.TYPE_ANY, true
			}
			// Skip `IteratorReturnResult` (`{ done: true, value: TReturn }`) when collecting yielded values!
			if dp, has_done := get_property_of_type(c, m, done_atom); has_done {
				any_obj = true
				if dp.type_id == ct.TYPE_TRUE {
					continue
				}
			}
			if vp, has_val := get_property_of_type(c, m, val_atom); has_val {
				any_obj = true
				if vals_len < len(vals) {
					vals[vals_len] = vp.type_id
					vals_len += 1
				}
			}
		}
		if vals_len > 0 {
			out, _ := ct.make_union(&c.store, vals[:vals_len])
			return out, true
		}
		if any_obj {
			return ct.TYPE_ANY, true
		}
		return ct.TYPE_NONE, false
	}
	if vp, has_val := get_property_of_type(c, res_t, val_atom); has_val {
		return vp.type_id, true
	}
	if _, has_done := get_property_of_type(c, res_t, done_atom); has_done {
		return ct.TYPE_ANY, true
	}
	return ct.TYPE_NONE, false
}

// Returns true iff `c.cur_this_type` was inherited from an enclosing object literal's `ThisType<T>`
// marker (not from an enclosing class method or standalone function).
@(private = "package", require_results)
_is_inherited_contextual_this_type :: proc(c: ^Checker, file_id: binder.File_Id, e: ^ast.Object_Expr) -> bool {
	if c == nil || c.pb == nil || e == nil || c.cur_this_type == ct.TYPE_NONE {
		return false
	}
	if c.cur_class_sym != binder.SYMBOL_ID_NONE {
		inst := get_declared_type_of_symbol(c, c.cur_class_sym)
		ctor := get_type_of_symbol(c, c.cur_class_sym)
		if c.cur_this_type == inst || c.cur_this_type == ctor {
			return false
		}
		if obj := ct.store_object(&c.store, inst); obj != nil && obj.this_type == c.cur_this_type {
			return false
		}
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || int(e.id) >= len(f.parents) {
		return false
	}
	cur := f.parents[e.id]
	for _ in 0 ..< 32 {
		if cur == syntax.NODE_ID_NONE || int(cur) >= len(f.nodes) {
			return false
		}
		#partial switch _ in f.nodes[cur] {
		case ^ast.Object_Expr:
			return true
		case ^ast.Function_Node, ^ast.Arrow_Function_Expr, ^ast.Class_Node, ^ast.Program:
			return false
		}
		if int(cur) >= len(f.parents) {
			return false
		}
		cur = f.parents[cur]
	}
	return false
}

@(private = "file", require_results)
_is_mixin_construct_signature :: proc(c: ^Checker, sid: ct.Sig_Id) -> bool {
	sig := ct.store_signature(&c.store, sid)
	if sig == nil || len(sig.type_params) > 0 || !sig.has_rest || len(sig.params) != 1 {
		return false
	}
	rest_t := sig.params[0].type_id
	if rest_t == ct.TYPE_ANY {
		return true
	}
	if el, _, is_arr := get_array_element_type(c, rest_t); is_arr && el == ct.TYPE_ANY {
		return true
	}
	return false
}

// Validate `TNext` compatibility when consuming a `Generator` / `AsyncGenerator` / `Iterator`
// via spread `[...g]`, array destructuring `[x] = g`, or `yield* g` (`TS2763..TS2766`).
@(private = "package")
_check_iterator_next_assignable :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	span: sp.Span,
	iter_t: ct.Type_Id,
	expected_next: ct.Type_Id,
	is_async: bool,
) {
	if !c.opts.strict_null_checks || iter_t == ct.TYPE_ANY || iter_t == ct.TYPE_ERROR ||
		expected_next == ct.TYPE_ANY || expected_next == ct.TYPE_ERROR || expected_next == ct.TYPE_NONE {
		return
	}
	tnext := _unwrap_generator_type_arg(c, iter_t, 2, is_async)
	if tnext == ct.TYPE_NONE || tnext == iter_t || tnext == ct.TYPE_ANY || tnext == ct.TYPE_UNKNOWN || tnext == ct.TYPE_ERROR {
		return
	}
	if !is_type_assignable_to(c, expected_next, tnext) {
		emit_assign_error(
			c,
			file_id,
			span,
			diag.DIAG_T_TYPE_NOT_ASSIGNABLE,
			expected_next,
			tnext,
			"iterator_next_not_assignable",
			"iterator 'next' parameter type is incompatible",
		)
	}
}
