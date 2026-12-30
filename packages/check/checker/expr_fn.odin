#+vet explicit-allocators
// Function, arrow, and class expressions, type assertions, instantiation expressions, and generators.
package checker

import "mimir:ast"
import "mimir:diag"
import sp "mimir:span"
import "mimir:str"
import "mimir:syntax"
import binder "mimir_check:binder"
import ct "mimir_check:types"

// =============================================================================
// Function, Arrow, Class Expressions & Type Assertions (`as`, `as const`, `satisfies`)
// =============================================================================

@(private = "file", require_results)
_count_required_formal_params :: proc "contextless" (formal_params: ^ast.Formal_Parameters) -> int {
	if formal_params == nil {
		return 0
	}
	count := 0
	for &p in formal_params.items {
		if (.Optional in p.flags) || p.initializer != nil {
			break
		}
		count += 1
	}
	return count
}

@(private = "package", require_results)
_all_formal_params_annotated :: proc "contextless" (params: ^ast.Formal_Parameters) -> bool {
	if params == nil {
		return true
	}
	for &p in params.items {
		if p.type_annotation == nil {
			return false
		}
	}
	if params.rest != nil && params.rest.type_annotation == nil {
		return false
	}
	return true
}

@(private = "package", require_results)
_expr_needs_contextual_type :: proc "contextless" (expr: ast.Expr, depth: int = 0) -> bool {
	if expr == nil || depth >= 12 {
		return true
	}
	#partial switch e in expr {
	case ^ast.String_Literal, ^ast.Numeric_Literal, ^ast.Boolean_Literal, ^ast.BigInt_Literal,
	     ^ast.Template_Literal, ^ast.Array_Expr, ^ast.Object_Expr, ^ast.Arrow_Function_Expr, ^ast.Function_Node:
		return true
	case ^ast.Unary_Expr:
		return e != nil && (e.op == .Unary_Negation || e.op == .Logical_Not)
	case ^ast.Paren_Expr:
		return e != nil && _expr_needs_contextual_type(e.expression, depth + 1)
	case ^ast.Ts_Non_Null_Expr:
		return e != nil && _expr_needs_contextual_type(e.expression, depth + 1)
	case ^ast.Await_Expr:
		return e != nil && _expr_needs_contextual_type(e.argument, depth + 1)
	case ^ast.Logical_Expr:
		return e != nil && (_expr_needs_contextual_type(e.left, depth + 1) || _expr_needs_contextual_type(e.right, depth + 1))
	case ^ast.Conditional_Expr:
		return e != nil && (_expr_needs_contextual_type(e.consequent, depth + 1) || _expr_needs_contextual_type(e.alternate, depth + 1))
	case ^ast.Sequence_Expr:
		return e != nil && len(e.expressions) > 0 && _expr_needs_contextual_type(e.expressions[len(e.expressions) - 1], depth + 1)
	case ^ast.New_Expr:
		return e != nil && (len(e.arguments) > 0 || e.type_arguments == nil || len(e.type_arguments.params) == 0)
	case ^ast.Call_Expr:
		if e == nil {
			return false
		}
		if e.type_arguments == nil || len(e.type_arguments.params) == 0 {
			return true
		}
		callee := ast.expr_without_parens(e.callee)
		_, is_arrow := callee.(^ast.Arrow_Function_Expr)
		_, is_fn := callee.(^ast.Function_Node)
		if is_arrow || is_fn {
			return true
		}
		for arg in e.arguments {
			if ae, ok := ast.argument_as_expr(arg); ok && ae != nil {
				if _expr_needs_contextual_type(ae, depth + 1) {
					return true
				}
			}
		}
		return false
	}
	return false
}

@(private = "file")
_scan_stmts_for_contextual_return :: proc "contextless" (
	stmts: []ast.Stmt,
	has_val_ret: ^bool,
	has_throw: ^bool,
	depth: int = 0,
) -> bool {
	if depth >= 16 {
		return true
	}
	for st in stmts {
		#partial switch s in st {
		case ^ast.Return_Stmt:
			if s != nil && s.argument != nil {
				has_val_ret^ = true
				if _expr_needs_contextual_type(s.argument) {
					return true
				}
			}
		case ^ast.Throw_Stmt:
			has_throw^ = true
		case ^ast.Block_Stmt:
			if s != nil && _scan_stmts_for_contextual_return(s.body, has_val_ret, has_throw, depth + 1) {
				return true
			}
		case ^ast.If_Stmt:
			if s != nil {
				con := [1]ast.Stmt{s.consequent}
				if _scan_stmts_for_contextual_return(con[:], has_val_ret, has_throw, depth + 1) {
					return true
				}
				if s.alternate != nil {
					alt := [1]ast.Stmt{s.alternate}
					if _scan_stmts_for_contextual_return(alt[:], has_val_ret, has_throw, depth + 1) {
						return true
					}
				}
			}
		case ^ast.Switch_Stmt:
			if s != nil {
				for &sc in s.cases {
					if _scan_stmts_for_contextual_return(sc.consequent, has_val_ret, has_throw, depth + 1) {
						return true
					}
				}
			}
		case ^ast.Try_Stmt:
			if s != nil {
				if s.block != nil && _scan_stmts_for_contextual_return(s.block.body, has_val_ret, has_throw, depth + 1) {
					return true
				}
				if s.handler != nil && s.handler.body != nil && _scan_stmts_for_contextual_return(s.handler.body.body, has_val_ret, has_throw, depth + 1) {
					return true
				}
				if s.finalizer != nil && _scan_stmts_for_contextual_return(s.finalizer.body, has_val_ret, has_throw, depth + 1) {
					return true
				}
			}
		case ^ast.For_Stmt:
			if s != nil {
				b := [1]ast.Stmt{s.body}
				if _scan_stmts_for_contextual_return(b[:], has_val_ret, has_throw, depth + 1) {
					return true
				}
			}
		case ^ast.For_In_Stmt:
			if s != nil {
				b := [1]ast.Stmt{s.body}
				if _scan_stmts_for_contextual_return(b[:], has_val_ret, has_throw, depth + 1) {
					return true
				}
			}
		case ^ast.For_Of_Stmt:
			if s != nil {
				b := [1]ast.Stmt{s.body}
				if _scan_stmts_for_contextual_return(b[:], has_val_ret, has_throw, depth + 1) {
					return true
				}
			}
		case ^ast.While_Stmt:
			if s != nil {
				b := [1]ast.Stmt{s.body}
				if _scan_stmts_for_contextual_return(b[:], has_val_ret, has_throw, depth + 1) {
					return true
				}
			}
		case ^ast.Do_While_Stmt:
			if s != nil {
				b := [1]ast.Stmt{s.body}
				if _scan_stmts_for_contextual_return(b[:], has_val_ret, has_throw, depth + 1) {
					return true
				}
			}
		case ^ast.Labeled_Stmt:
			if s != nil {
				b := [1]ast.Stmt{s.body}
				if _scan_stmts_for_contextual_return(b[:], has_val_ret, has_throw, depth + 1) {
					return true
				}
			}
		case ^ast.With_Stmt:
			if s != nil {
				b := [1]ast.Stmt{s.body}
				if _scan_stmts_for_contextual_return(b[:], has_val_ret, has_throw, depth + 1) {
					return true
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
_fn_needs_contextual_sig :: proc "contextless" (
	params: ^ast.Formal_Parameters,
	this_param: ^ast.Ts_This_Parameter,
	return_type: ast.Ts_Type,
	body_block: ^ast.Function_Body,
	body_expr: ast.Expr,
	is_arrow: bool,
	is_gen: bool,
) -> bool {
	if !_all_formal_params_annotated(params) {
		return true
	}
	if !is_arrow && this_param == nil && body_block != nil {
		return true
	}
	if return_type != nil {
		return false
	}
	if is_gen {
		return true
	}
	if body_expr != nil {
		return _expr_needs_contextual_type(body_expr)
	}
	if body_block != nil {
		has_val_ret := false
		has_throw := false
		if _scan_stmts_for_contextual_return(body_block.statements, &has_val_ret, &has_throw) {
			return true
		}
		// Preserve contextual `asserts` predicate propagation when body throws without returning a value.
		return has_throw && !has_val_ret
	}
	return false
}

@(private = "package", require_results)
_check_function_expr :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	fn: ^ast.Function_Node,
	contextual: ct.Type_Id,
	is_method: bool = false,
	has_object_this: bool = false,
) -> ct.Type_Id {
	if fn == nil {
		return ct.TYPE_ERROR
	}
	ctx_sig := ct.SIG_ID_NONE
	if contextual != ct.TYPE_NONE &&
		(_fn_needs_contextual_sig(fn.params, fn.this_param, fn.return_type, fn.body, nil, false, .Generator in fn.flags) ||
			(fn.return_type == nil && fn.type_parameters == nil)) {
		ctx_sig = _extract_contextual_call_sig(c, contextual, _count_required_formal_params(fn.params))
	}
	sig_id := _build_and_check_fn_like(
		c,
		file_id,
		fn.id,
		fn.type_parameters,
		fn.this_param,
		fn.params,
		fn.return_type,
		fn.body,
		nil,
		.Async in fn.flags,
		.Generator in fn.flags,
		is_method,
		false,
		ctx_sig,
		has_object_this,
	)
	obj_id, _ := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	sigs := [1]ct.Sig_Id{sig_id}
	_ = ct.object_freeze_members(&c.store, obj_id, nil, sigs[:])
	return obj_id
}

@(private = "package", require_results)
_check_arrow_expr :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Arrow_Function_Expr,
	contextual: ct.Type_Id,
) -> ct.Type_Id {
	if e == nil {
		return ct.TYPE_ERROR
	}
	body_block: ^ast.Function_Body
	body_expr: ast.Expr
	switch b in e.body {
	case ^ast.Function_Body:
		body_block = b
	case ast.Expr:
		body_expr = b
	}
	ctx_sig := ct.SIG_ID_NONE
	if contextual != ct.TYPE_NONE &&
		(_fn_needs_contextual_sig(e.params, nil, e.return_type, body_block, body_expr, true, false) ||
			(e.return_type == nil && e.type_parameters == nil)) {
		ctx_sig = _extract_contextual_call_sig(c, contextual, _count_required_formal_params(e.params))
	}
	sig_id := _build_and_check_fn_like(
		c,
		file_id,
		e.id,
		e.type_parameters,
		nil,
		e.params,
		e.return_type,
		body_block,
		body_expr,
		.Async in e.flags,
		false,
		false,
		true,
		ctx_sig,
	)
	obj_id, _ := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	sigs := [1]ct.Sig_Id{sig_id}
	_ = ct.object_freeze_members(&c.store, obj_id, nil, sigs[:])
	return obj_id
}

@(private = "file", require_results)
_filter_contextual_overloads :: proc(
	c: ^Checker,
	sigs: []ct.Sig_Id,
	req_params: int,
	from_intersection: bool = false,
) -> ct.Sig_Id {
	if len(sigs) == 0 {
		return ct.SIG_ID_NONE
	}
	if len(sigs) == 1 {
		return sigs[0]
	}
	// Filter overloads by arity (matching `tsgo`'s `getContextualCallSignature` + `getIntersectedSignatures`):
	// keep signatures whose parameter count (or rest) can accept `req_params`.
	app_buf: [32]ct.Sig_Id
	app_n := 0
	for sid in sigs {
		sig := ct.store_signature(&c.store, sid)
		if sig == nil {
			continue
		}
		if sig.has_rest || len(sig.params) >= req_params {
			if app_n < len(app_buf) {
				app_buf[app_n] = sid
				app_n += 1
			}
		}
	}
	if app_n == 1 {
		return app_buf[0]
	}
	if app_n > 1 {
		// For intersected callables (`((x: A) => R) & ((x: B) => R)` from union methods like `arr.some`),
		// ALWAYS combine into `(x: A | B) => R`!
		// For overloaded single objects, match `tsgo` `getIntersectedSignatures` (`checker.go:10403-10420`):
		// when `noImplicitAny` is enabled and all applicable overloads have identical type-parameter lists
		// (including generic overloads like `SSGParamsMiddleware` and disjoint param overloads like
		// `AddIndexNodeFactory.cloneWith`), synthesize the intersected contextual signature!
		if !from_intersection {
			if !c.opts.no_implicit_any {
				return ct.SIG_ID_NONE
			}
			if !_contextual_overloads_have_identical_tparams(c, app_buf[:app_n]) {
				return ct.SIG_ID_NONE
			}
		}
		if inter_sig, ok := _combine_union_or_inter_signatures(c, app_buf[:app_n], false); ok {
			return inter_sig
		}
		return app_buf[0]
	}
	return ct.SIG_ID_NONE
}

@(private = "file", require_results)
_contextual_overloads_have_identical_tparams :: proc(c: ^Checker, sigs: []ct.Sig_Id) -> bool {
	if len(sigs) <= 1 {
		return true
	}
	s0_ptr := ct.store_signature(&c.store, sigs[0])
	if s0_ptr == nil {
		return false
	}
	s0_tps := s0_ptr.type_params
	for i in 1 ..< len(sigs) {
		si_ptr := ct.store_signature(&c.store, sigs[i])
		if si_ptr == nil {
			return false
		}
		si_tps := si_ptr.type_params
		if len(s0_tps) != len(si_tps) {
			return false
		}
		if len(s0_tps) > 0 {
			m, m_err := ct.make_array_mapper(&c.store, si_tps, s0_tps)
			if m_err != nil {
				return false
			}
			for ti in 0 ..< len(s0_tps) {
				ca := get_type_param_constraint(c, s0_tps[ti])
				cb := get_type_param_constraint(c, si_tps[ti])
				if (ca == ct.TYPE_NONE) != (cb == ct.TYPE_NONE) {
					return false
				}
				if ca != ct.TYPE_NONE {
					cb_inst := instantiate_type(c, cb, m)
					if !is_type_identical_to(c, ca, cb_inst) {
						return false
					}
				}
			}
		}
	}
	return true
}

@(private = "file", require_results)
_unwrap_contextual_callable_type :: proc(c: ^Checker, t: ct.Type_Id) -> ct.Type_Id {
	cur := t
	for _ in 0 ..< 6 {
		if cur == ct.TYPE_NONE {
			break
		}
		k := ct.store_kind(&c.store, cur)
		if k == .Indexed_Access {
			next := get_indexed_access_base_constraint(c, cur)
			if next == ct.TYPE_NONE || next == cur || next == ct.TYPE_UNKNOWN {
				break
			}
			cur = next
			continue
		}
		if k == .Type_Parameter || k == .Substitution || k == .Conditional {
			next := get_base_constraint_type(c, cur)
			if next == ct.TYPE_NONE || next == cur || next == ct.TYPE_UNKNOWN {
				break
			}
			cur = next
			continue
		}
		break
	}
	return cur
}

@(private = "file", require_results)
_pick_contextual_call_sig_from_type :: proc(
	c: ^Checker,
	t_in: ct.Type_Id,
	req_params: int,
) -> ct.Sig_Id {
	t := _unwrap_contextual_callable_type(c, t_in)
	if h := ct.store_header(&c.store, t); h != nil && h.kind == .Object {
		if .Members_Resolved not_in h.object_flags {
			ensure_object_members_resolved(c, t)
		}
		obj := ct.store_object(&c.store, t)
		if obj == nil {
			return ct.SIG_ID_NONE
		}
		csigs := ct.object_call_sigs(&c.store, obj)
		if len(csigs) == 1 {
			if s0 := ct.store_signature(&c.store, csigs[0]); s0 != nil && (s0.has_rest || len(s0.params) >= req_params) {
				return csigs[0]
			}
			return ct.SIG_ID_NONE
		}
		if len(csigs) == 0 {
			return ct.SIG_ID_NONE
		}
		// Snapshot `csigs` only when >1 overloads exist since `_combine_union_or_inter_signatures` may grow store.
		s_stack: [32]ct.Sig_Id = ---
		s_copy, s_heap := _stack_or_heap_copy(csigs, s_stack[:], c.heap_alloc)
		defer if s_heap {
			delete(s_copy, c.heap_alloc)
		}
		return _filter_contextual_overloads(c, s_copy, req_params)
	}
	sbuf: _Sig_Buf
	defer _sig_buf_destroy(&sbuf)
	_collect_signatures_buf(c, t, false, &sbuf)
	is_inter := ct.store_kind(&c.store, t) == .Intersection
	return _filter_contextual_overloads(c, _sig_buf_slice(&sbuf), req_params, is_inter)
}

@(private = "package", require_results)
_extract_contextual_call_sig :: proc(
	c: ^Checker,
	contextual_in: ct.Type_Id,
	req_params: int = 0,
) -> ct.Sig_Id {
	if contextual_in == ct.TYPE_NONE {
		return ct.SIG_ID_NONE
	}
	contextual := _unwrap_contextual_callable_type(c, contextual_in)
	h := ct.store_header(&c.store, contextual)
	if h == nil {
		return ct.SIG_ID_NONE
	}
	// O(1) single-call-signature fast path bypassing `_Sig_Buf` / `_collect_signatures_buf` for 95%+ of arrows.
	if h.kind == .Object {
		if .Members_Resolved not_in h.object_flags {
			ensure_object_members_resolved(c, contextual)
		}
		obj := ct.store_object(&c.store, contextual)
		if obj == nil {
			return ct.SIG_ID_NONE
		}
		csigs := ct.object_call_sigs(&c.store, obj)
		if len(csigs) == 1 {
			if s0 := ct.store_signature(&c.store, csigs[0]); s0 != nil && (s0.has_rest || len(s0.params) >= req_params) {
				return csigs[0]
			}
			return ct.SIG_ID_NONE
		}
		if len(csigs) == 0 {
			return ct.SIG_ID_NONE
		}
		s_stack: [32]ct.Sig_Id = ---
		s_copy, s_heap := _stack_or_heap_copy(csigs, s_stack[:], c.heap_alloc)
		defer if s_heap {
			delete(s_copy, c.heap_alloc)
		}
		return _filter_contextual_overloads(c, s_copy, req_params)
	}
	if h.kind == .Union {
		if u := ct.store_union(&c.store, contextual); u != nil && len(u.types) > 0 {
			m_stack: [16]ct.Type_Id = ---
			members, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
			defer if m_heap {
				delete(members, c.heap_alloc)
			}
			sig_buf: [32]ct.Sig_Id
			sig_n := 0
			for m in members {
				mf := ct.store_flags(&c.store, m)
				if (mf & (ct.TYPE_FLAGS_PRIMITIVE | ct.TYPE_FLAGS_NULLABLE)) != {} {
					continue
				}
				if ms := _pick_contextual_call_sig_from_type(c, m, req_params); ms != ct.SIG_ID_NONE {
					if sig_n < len(sig_buf) {
						sig_buf[sig_n] = ms
						sig_n += 1
					}
				}
			}
			if sig_n == 1 {
				return sig_buf[0]
			}
			if sig_n > 1 {
				// Match TypeScript `getContextualSignature` (`checker.ts:33239-33262`):
				// a contextual union signature exists ONLY when all constituent call signatures have
				// identical parameter lists (ignoring `this` and return types); otherwise NO contextual
				// signature can be extracted (`SIG_ID_NONE`).
				return _combine_contextual_union_signatures(c, sig_buf[:sig_n])
			}
		}
	}
	return _pick_contextual_call_sig_from_type(c, contextual, req_params)
}

@(private = "file", require_results)
_slice_contextual_rest_type :: proc(
	c: ^Checker,
	rest_t: ct.Type_Id,
	skip: int,
	depth: int = 0,
) -> ct.Type_Id {
	if depth >= 4 || rest_t == ct.TYPE_NONE {
		return ct.TYPE_NONE
	}
	if el, is_ro, is_arr := get_array_element_type(c, rest_t); is_arr {
		return make_array_type(c, el, is_ro)
	}
	rk := ct.store_kind(&c.store, rest_t)
	if rk == .Tuple {
		if tup := ct.store_tuple(&c.store, rest_t); tup != nil {
			if skip < len(tup.elem_types) {
				return eval_tuple_type(c, tup.elem_types[skip:], tup.elem_flags[skip:], nil, tup.is_readonly)
			}
			if len(tup.elem_types) > 0 && (.Rest in tup.elem_flags[len(tup.elem_types) - 1]) {
				return make_array_type(c, tup.elem_types[len(tup.elem_types) - 1], tup.is_readonly)
			}
			return eval_tuple_type(c, nil, nil, nil, tup.is_readonly)
		}
		return ct.TYPE_NONE
	}
	if rk == .Union {
		if u := ct.store_union(&c.store, rest_t); u != nil && len(u.types) > 0 {
			m_stack: [8]ct.Type_Id = ---
			members, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
			defer if m_heap {
				delete(members, c.heap_alloc)
			}
			res_stack: [8]ct.Type_Id = ---
			results, r_heap := _stack_or_heap_alloc(ct.Type_Id, res_stack[:], len(members), c.heap_alloc)
			defer if r_heap {
				delete(results, c.heap_alloc)
			}
			if len(results) == len(members) {
				all_ok := true
				for m, i in members {
					sliced := _slice_contextual_rest_type(c, m, skip, depth + 1)
					if sliced == ct.TYPE_NONE {
						all_ok = false
						break
					}
					results[i] = sliced
				}
				if all_ok {
					res_u, _ := ct.make_union(&c.store, results)
					return res_u
				}
			}
		}
		return ct.TYPE_NONE
	}
	if eff_rest := get_base_constraint_type(c, rest_t); eff_rest != ct.TYPE_NONE && eff_rest != rest_t && eff_rest != ct.TYPE_UNKNOWN {
		return _slice_contextual_rest_type(c, eff_rest, skip, depth + 1)
	}
	return ct.TYPE_NONE
}

// Extract the contextual type for an unannotated rest parameter starting at position `start_idx`
// (e.g. `check(...chks)` under `check(...checks: Check[]): this`, or `(...args) => ...` under `(a: string, b: number) => void`).
@(private = "file", require_results)
_extract_contextual_rest_param_type :: proc(
	c: ^Checker,
	ctx_sig: ^ct.Signature,
	start_idx: int,
) -> ct.Type_Id {
	if ctx_sig == nil || len(ctx_sig.params) == 0 {
		return ct.TYPE_NONE
	}
	n := len(ctx_sig.params)
	if ctx_sig.has_rest {
		rest_idx := n - 1
		rest_t := ctx_sig.params[rest_idx].type_id
		if start_idx == rest_idx {
			return rest_t
		}
		if start_idx > rest_idx {
			return _slice_contextual_rest_type(c, rest_t, start_idx - rest_idx)
		}
	}
	if start_idx >= n {
		return eval_tuple_type(c, nil, nil, nil, false)
	}
	rem := n - start_idx
	elem_types, _ := make([dynamic]ct.Type_Id, 0, rem, c.heap_alloc)
	defer delete(elem_types)
	elem_flags, _ := make([dynamic]ct.Tuple_Elem_Flags, 0, rem, c.heap_alloc)
	defer delete(elem_flags)
	for i in start_idx ..< n {
		p := ctx_sig.params[i]
		if p.is_rest {
			if el, _, is_arr := get_array_element_type(c, p.type_id); is_arr {
				_, _ = append(&elem_types, el)
				_, _ = append(&elem_flags, ct.Tuple_Elem_Flags{.Rest})
			} else if ct.store_kind(&c.store, p.type_id) == .Tuple {
				if tup := ct.store_tuple(&c.store, p.type_id); tup != nil {
					for te, ti in tup.elem_types {
						_, _ = append(&elem_types, te)
						_, _ = append(&elem_flags, tup.elem_flags[ti] if ti < len(tup.elem_flags) else ct.Tuple_Elem_Flags{.Required})
					}
				}
			} else {
				_, _ = append(&elem_types, p.type_id)
				_, _ = append(&elem_flags, ct.Tuple_Elem_Flags{.Variadic})
			}
		} else {
			_, _ = append(&elem_types, p.type_id)
			_, _ = append(&elem_flags, ct.Tuple_Elem_Flags{.Optional} if p.is_optional else ct.Tuple_Elem_Flags{.Required})
		}
	}
	return eval_tuple_type(c, elem_types[:], elem_flags[:], nil, false)
}

@(private = "package", require_results)
_build_and_check_fn_like :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	decl_node: syntax.Node_Id,
	tparams_decl: ^ast.Ts_Type_Parameter_Declaration,
	this_param: ^ast.Ts_This_Parameter,
	formal_params: ^ast.Formal_Parameters,
	return_type_ann: ast.Ts_Type,
	body_block: ^ast.Function_Body,
	body_expr: ast.Expr,
	is_async: bool,
	is_gen: bool,
	is_method: bool,
	is_arrow: bool,
	ctx_sig_id: ct.Sig_Id,
	has_object_this: bool = false,
) -> ct.Sig_Id {
	save_ctor := c.in_constructor_of_class
	save_const := c.in_const_context
	c.in_constructor_of_class = binder.SYMBOL_ID_NONE
	c.in_const_context = false
	defer {
		c.in_constructor_of_class = save_ctor
		c.in_const_context = save_const
	}

	tp_stack: [8]ct.Type_Id = ---
	tparams, tp_heap := _resolve_type_param_list_buf(c, file_id, tparams_decl, tp_stack[:])
	defer if tp_heap {
		delete(tparams, c.heap_alloc)
	}

	ctx_sig: ct.Signature
	has_ctx_sig := false
	if ctx_sig_id != ct.SIG_ID_NONE {
		if s := ct.store_signature(&c.store, ctx_sig_id); s != nil {
			ctx_sig = s^
			has_ctx_sig = true
		}
	}
	// Match `tsgo` `assignContextualParameterTypes` (`checker.go:10439-10446`):
	// when a function/arrow/object-method expression has no explicit type parameters
	// and its contextual signature is generic, propagate `<A...>` onto the inferred signature!
	sig_tparams := tparams
	if len(sig_tparams) == 0 && has_ctx_sig && len(ctx_sig.type_params) > 0 {
		sig_tparams = ctx_sig.type_params
	}

	this_t := ct.TYPE_NONE
	if this_param != nil && this_param.type_annotation != nil {
		this_t = get_type_from_type_annotation(c, file_id, this_param.type_annotation)
	}
	save_param_this := c.cur_this_type
	if this_t != ct.TYPE_NONE {
		c.cur_this_type = this_t
	}
	defer c.cur_this_type = save_param_this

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

	if formal_params != nil {
		for &p, i in formal_params.items {
			is_opt := (.Optional in p.flags) || (p.initializer != nil)
			if !is_opt {
				min_args += 1
			}
			pt := get_type_from_type_annotation(c, file_id, p.type_annotation)
			param_init_t := ct.TYPE_NONE
			if pt == ct.TYPE_NONE {
				if has_ctx_sig {
					if cpt, ok := _sig_param_type_at(c, &ctx_sig, i); ok {
						pt = cpt
						if p.initializer != nil {
							param_init_t = check_expr(c, file_id, p.initializer, pt)
						}
					}
				}
				if pt == ct.TYPE_NONE && p.initializer != nil {
					param_init_t = check_expr(c, file_id, p.initializer)
					pt = widen_fresh_type(c, param_init_t)
				}
				if pt == ct.TYPE_NONE {
					if c.opts.no_implicit_any {
						emit_diag(c, file_id, p.span, diag.DIAG_T_IMPLICIT_ANY, "implicit_any_param", "type annotation", "any")
					}
					pt = ct.TYPE_ANY
				}
			} else if p.initializer != nil {
				param_init_t = check_expr(c, file_id, p.initializer, pt)
				_ = check_type_assignable_to(c, param_init_t, pt, file_id, ast.expr_span(p.initializer))
			}

			// Cache parameter symbol type so references inside the body immediately see the contextual type!
			sym_id := _node_symbol(c, file_id, p.id)
			sym_pt := pt
			if (.Optional in p.flags) && p.initializer == nil && c.opts.strict_null_checks {
				sym_pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
			} else if p.initializer != nil && c.opts.strict_null_checks && param_init_t != ct.TYPE_NONE &&
				!_expr_type_includes_undefined(c, param_init_t) {
				sym_pt = _strip_undefined_type(c, sym_pt)
			}
			if sym_id != binder.SYMBOL_ID_NONE && int(sym_id) < len(c.symbol_types) {
				c.symbol_types[sym_id] = sym_pt
			} else {
				_bind_pattern_types(c, file_id, p.pattern, sym_pt, false, false)
			}
			_cache_node_type(c, file_id, p.id, sym_pt)

			pname := str.ATOM_NONE
			if bi, ok := p.pattern.(^ast.Binding_Ident); ok && bi != nil {
				pname = intern_str(c, bi.name)
			}
			if params_len < len(params_slice) {
				params_slice[params_len] = ct.Param_Info{
					name        = pname,
					type_id     = pt,
					symbol      = sym_id,
					is_optional = is_opt,
					is_rest     = false,
				}
				params_len += 1
			}
		}
		if formal_params.rest != nil {
			has_rest = true
			rt := get_type_from_type_annotation(c, file_id, formal_params.rest.type_annotation)
			if rt == ct.TYPE_NONE {
				if has_ctx_sig {
					rt = _extract_contextual_rest_param_type(c, &ctx_sig, len(formal_params.items))
				}
				if rt == ct.TYPE_NONE {
					if c.opts.no_implicit_any && !_is_js_file_id(c, file_id) && !_expr_is_declaration_file(c, file_id) {
						emit_diag(c, file_id, formal_params.rest.span, diag.DIAG_T_IMPLICIT_ANY, "implicit_any_rest_param", "type annotation", "any[]")
					}
					rt = make_array_type(c, ct.TYPE_ANY, false)
				}
			}
			rsym := _node_symbol(c, file_id, formal_params.rest.id)
			if rsym != binder.SYMBOL_ID_NONE && int(rsym) < len(c.symbol_types) {
				c.symbol_types[rsym] = rt
			} else if formal_params.rest.rest != nil {
				_bind_pattern_types(c, file_id, formal_params.rest.rest.argument, rt, false, false)
			}
			_cache_node_type(c, file_id, formal_params.rest.id, rt)
			if params_len < len(params_slice) {
				params_slice[params_len] = ct.Param_Info{
					name    = str.ATOM_NONE,
					type_id = rt,
					symbol  = rsym,
					is_rest = true,
				}
				params_len += 1
			}
		}
	}
	params_view := params_slice[:params_len]

	explicit_ret := get_type_from_type_annotation(c, file_id, return_type_ann)
	pred: ct.Type_Predicate_Info
	if return_type_ann != nil {
		if tp, is_pred := return_type_ann.(^ast.Ts_Type_Predicate); is_pred && tp != nil {
			explicit_ret = ct.TYPE_VOID if tp.asserts else ct.TYPE_BOOLEAN
			pred.param_index = -1
			if tp.type_annotation != nil {
				pred.type_id = get_type_from_type_annotation(c, file_id, tp.type_annotation)
			}
			switch pn in tp.parameter_name {
			case ^ast.Ts_This_Type:
				pred.kind = .Asserts_This if tp.asserts else .This
			case ^ast.Ident_Name:
				pred.kind = .Asserts_Identifier if tp.asserts else .Identifier
				if pn != nil {
					pred.param_name = intern_str(c, pn.name)
					for p, idx in params_view {
						if p.name == pred.param_name {
							pred.param_index = i32(idx)
							break
						}
					}
				}
			}
		}
	}
	ctx_ret := ctx_sig.return_type if has_ctx_sig else ct.TYPE_NONE
	expected_ret := explicit_ret
	if expected_ret == ct.TYPE_NONE && ctx_ret != ct.TYPE_NONE && (ctx_ret != ct.TYPE_VOID || is_async) {
		expected_ret = ctx_ret
	}
	is_void_ctx_cb := explicit_ret == ct.TYPE_VOID ||
		(has_ctx_sig && ctx_ret != ct.TYPE_NONE && unwrap_awaited_type(c, ctx_ret) == ct.TYPE_VOID)

	// Check body (expression arrow or block body).
	actual_ret := explicit_ret
	if body_expr != nil {
		body_ctx := expected_ret
		if is_async && body_ctx != ct.TYPE_NONE {
			body_ctx = unwrap_awaited_type(c, body_ctx)
		}
		save_ret := c.cur_return_type
		save_yields := c.cur_inferred_yields
		save_async := c.in_async
		c.cur_return_type = ct.TYPE_VOID if (expected_ret == ct.TYPE_NONE && is_void_ctx_cb) else expected_ret
		c.cur_inferred_yields = nil
		c.in_async = is_async
		expr_t := check_expr(c, file_id, body_expr, body_ctx)
		c.cur_return_type = save_ret
		c.cur_inferred_yields = save_yields
		c.in_async = save_async

		if explicit_ret != ct.TYPE_NONE {
			expected_body := unwrap_awaited_type(c, explicit_ret) if is_async else explicit_ret
			check_t := unwrap_awaited_type(c, expr_t) if is_async else expr_t
			if expected_body != ct.TYPE_VOID {
				_ = _check_assignable_with_obj_elaboration(c, file_id, body_expr, check_t, expected_body, ast.expr_span(body_expr), unwrap_awaited = is_async, elaborate_conditional = true)
			}
			actual_ret = explicit_ret
		} else {
			if expected_ret == ct.TYPE_NONE && ctx_ret == ct.TYPE_NONE && !c.opts.strict_null_checks && c.opts.no_implicit_any && !_is_js_file_id(c, file_id) && c.diags != nil &&
				(expr_t == ct.TYPE_NULL || expr_t == ct.TYPE_UNDEFINED || _tuple_has_nullish_widening(c, expr_t)) {
				emit_diag(c, file_id, ast.expr_span(body_expr), diag.DIAG_T_IMPLICIT_ANY, "implicit_any_return", "type annotation", "")
			}
			if !_context_prefers_literal(c, body_ctx) {
				expr_t = widen_fresh_type(c, expr_t)
			}
			actual_ret = make_promise_type(c, unwrap_awaited_type(c, expr_t)) if is_async else expr_t
		}
	} else if body_block != nil {
		returns, _ := make([dynamic]ct.Type_Id, 0, 4, c.heap_alloc)
		defer delete(returns)
		yields: [dynamic]ct.Type_Id
		if explicit_ret == ct.TYPE_NONE && is_gen {
			yields, _ = make([dynamic]ct.Type_Id, 0, 4, c.heap_alloc)
		}
		defer delete(yields)

		save_ret := c.cur_return_type
		save_inf := c.cur_inferred_returns
		save_yields := c.cur_inferred_yields
		save_async := c.in_async
		save_gen := c.in_generator
		save_this := c.cur_this_type
		save_non_arrow := c.in_non_arrow_fn
		defer {
			c.cur_return_type = save_ret
			c.cur_inferred_returns = save_inf
			c.cur_inferred_yields = save_yields
			c.in_async = save_async
			c.in_generator = save_gen
			c.cur_this_type = save_this
			c.in_non_arrow_fn = save_non_arrow
		}

		c.cur_return_type = ct.TYPE_VOID if (expected_ret == ct.TYPE_NONE && is_void_ctx_cb) else expected_ret
		c.cur_inferred_returns = &returns if explicit_ret == ct.TYPE_NONE else nil
		c.cur_inferred_yields = &yields if (explicit_ret == ct.TYPE_NONE && is_gen) else nil
		c.in_async = is_async
		c.in_generator = is_gen
		if !is_arrow {
			c.in_non_arrow_fn = true
			if this_t != ct.TYPE_NONE {
				c.cur_this_type = this_t
			} else if has_ctx_sig && ctx_sig.this_param != ct.TYPE_NONE {
				c.cur_this_type = ctx_sig.this_param
			} else if is_method || has_object_this {
				if c.cur_this_type == ct.TYPE_NONE {
					c.cur_this_type = ct.TYPE_ANY
				}
			} else {
				c.cur_this_type = ct.TYPE_NONE
			}
		} else if this_t != ct.TYPE_NONE {
			c.cur_this_type = this_t
		}

		_check_stmt_list(c, file_id, body_block.statements)

		c.cur_return_type = save_ret
		c.cur_inferred_returns = save_inf
		c.cur_inferred_yields = save_yields
		c.in_async = save_async
		c.in_generator = save_gen
		c.cur_this_type = save_this
		c.in_non_arrow_fn = save_non_arrow

		if explicit_ret != ct.TYPE_NONE {
			actual_ret = explicit_ret
			_check_missing_return(c, file_id, body_block.span, body_block.statements, explicit_ret, is_async, is_gen)
		} else {
			raw := ct.TYPE_VOID
			if len(returns) > 0 {
				if c.opts.strict_null_checks && !is_gen && !stmt_list_terminates_with_flow(c, file_id, body_block.statements) {
					_, _ = append(&returns, ct.TYPE_UNDEFINED)
				}
				u, _ := ct.make_union(&c.store, returns[:])
				if expected_ret == ct.TYPE_NONE && ctx_ret == ct.TYPE_NONE && !c.opts.strict_null_checks && c.opts.no_implicit_any && !_is_js_file_id(c, file_id) && c.diags != nil &&
					(u == ct.TYPE_NULL || u == ct.TYPE_UNDEFINED || _tuple_has_nullish_widening(c, u)) {
					emit_diag(c, file_id, body_block.span, diag.DIAG_T_IMPLICIT_ANY, "implicit_any_return", "type annotation", "")
				}
				body_ctx := expected_ret
				if is_gen && body_ctx != ct.TYPE_NONE {
					body_ctx = _unwrap_generator_type_arg_union(c, body_ctx, 1, is_async)
				} else if is_async && body_ctx != ct.TYPE_NONE {
					body_ctx = unwrap_awaited_type(c, body_ctx)
				}
				if !_context_prefers_literal(c, body_ctx) {
					raw = widen_fresh_type(c, u)
				} else {
					raw = u
				}
			} else if stmt_list_terminates_with_flow(c, file_id, body_block.statements) {
				raw = ct.TYPE_NEVER
			}
			if is_gen {
				actual_ret = _infer_generator_return_type(c, file_id, body_block.statements, raw, is_async, expected_ret, yields[:], true)
			} else if is_async {
				actual_ret = make_promise_type(c, unwrap_awaited_type(c, raw))
			} else {
				actual_ret = raw
			}
		}
	} else if actual_ret == ct.TYPE_NONE {
		actual_ret = ct.TYPE_VOID
	}

	// Propagate contextual `asserts` type predicate onto unannotated void/never arrows/functions
	// (e.g. `const assertStr: (x: unknown) => asserts x is string = (x) => { if (...) throw ...; }`).
	if return_type_ann == nil && has_ctx_sig && pred.kind == .None &&
		(ctx_sig.predicate.kind == .Asserts_Identifier || ctx_sig.predicate.kind == .Asserts_This) &&
		(actual_ret == ct.TYPE_VOID || actual_ret == ct.TYPE_NEVER) {
		pred = ctx_sig.predicate
		if pred.kind == .Asserts_Identifier && pred.param_index >= 0 && int(pred.param_index) < len(params_view) {
			pred.param_name = params_view[pred.param_index].name
		}
	}

	// TS 5.5 inferred type predicates for unannotated arrow/function expressions returning
	// a single boolean narrowing expression (e.g. `items.filter(x => typeof x === "string")`).
	if return_type_ann == nil && !is_async && !is_gen && pred.kind == .None && len(params_view) > 0 {
		pred = infer_type_predicate_from_expr(c, file_id, params_view, body_expr, body_block, actual_ret)
	}

	sig_id, _ := ct.store_add_signature(&c.store, ct.Signature{
		type_params   = sig_tparams,
		params        = params_view,
		decl          = binder.Node_Ref{file = file_id, node = decl_node},
		predicate     = pred,
		this_param    = this_t,
		return_type   = actual_ret,
		min_arg_count = min_args,
		has_rest      = has_rest,
		is_method     = is_method,
	})
	return sig_id
}

@(private = "file", require_results)
_expr_type_includes_undefined :: proc(c: ^Checker, t: ct.Type_Id) -> bool {
	if t == ct.TYPE_UNDEFINED {
		return true
	}
	if ct.store_kind(&c.store, t) == .Union {
		if u := ct.store_union(&c.store, t); u != nil {
			for m in u.types {
				if m == ct.TYPE_UNDEFINED {
					return true
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
_get_target_elaboration_prop_type :: proc(c: ^Checker, target: ct.Type_Id, prop: str.Atom, depth: int = 0) -> ct.Type_Id {
	if target == ct.TYPE_NONE || prop == str.ATOM_NONE || depth >= 6 {
		return ct.TYPE_NONE
	}
	if ct.store_kind(&c.store, target) == .Union {
		u := ct.store_union(&c.store, target)
		if u == nil || len(u.types) == 0 {
			return ct.TYPE_NONE
		}
		u_stack: [16]ct.Type_Id = ---
		u_copy, u_heap := _stack_or_heap_copy(u.types, u_stack[:], c.heap_alloc)
		defer if u_heap {
			delete(u_copy, c.heap_alloc)
		}
		found_stack: [16]ct.Type_Id = ---
		found_buf, found_heap := _stack_or_heap_alloc(ct.Type_Id, found_stack[:], len(u_copy), c.heap_alloc)
		defer if found_heap {
			delete(found_buf, c.heap_alloc)
		}
		found_len := 0
		for m in u_copy {
			if pt := _get_target_elaboration_prop_type(c, m, prop, depth + 1); pt != ct.TYPE_NONE {
				if found_len < len(found_buf) {
					found_buf[found_len] = pt
					found_len += 1
				}
			}
		}
		if found_len == 0 {
			return ct.TYPE_NONE
		}
		if found_len == 1 {
			return found_buf[0]
		}
		res, _ := ct.make_union(&c.store, found_buf[:found_len])
		return res
	}
	if p, ok := get_property_of_type(c, target, prop); ok {
		pt := p.type_id
		if (.Optional in p.flags) && c.opts.strict_null_checks {
			pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
		}
		return pt
	}
	return _get_contextual_property_type(c, target, prop, depth + 1)
}

@(private = "package")
_check_assignable_with_obj_elaboration :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	expr: ast.Expr,
	source, target: ct.Type_Id,
	fallback_span: sp.Span,
	diag_code: diag.Diag_Code = diag.DIAG_T_TYPE_NOT_ASSIGNABLE,
	unwrap_awaited: bool = false,
	elaborate_conditional: bool = false,
	depth: int = 0,
) -> bool {
	if c == nil {
		return true
	}
	if _relate_entry(c, source, target, .Assignable, true) != .False {
		return true
	}
	m := c.relater.mismatch
	if expr != nil && depth < 16 {
		unwrapped := ast.expr_without_parens(expr)
		if elaborate_conditional {
			if cond_e, is_cond := unwrapped.(^ast.Conditional_Expr); is_cond && cond_e != nil {
				c_t := _get_cached_node_type(c, file_id, ast.expr_id(cond_e.consequent))
				if c_t == ct.TYPE_NONE && cond_e.consequent != nil {
					c_t = _get_cached_node_type(c, file_id, ast.expr_id(ast.expr_without_parens(cond_e.consequent)))
				}
				a_t := _get_cached_node_type(c, file_id, ast.expr_id(cond_e.alternate))
				if a_t == ct.TYPE_NONE && cond_e.alternate != nil {
					a_t = _get_cached_node_type(c, file_id, ast.expr_id(ast.expr_without_parens(cond_e.alternate)))
				}
				if c_t != ct.TYPE_NONE && unwrap_awaited {
					c_t = unwrap_awaited_type(c, c_t)
				}
				if a_t != ct.TYPE_NONE && unwrap_awaited {
					a_t = unwrap_awaited_type(c, a_t)
				}
				c_fails := c_t != ct.TYPE_NONE && _relate_entry(c, c_t, target, .Assignable, true) == .False
				a_fails := a_t != ct.TYPE_NONE && _relate_entry(c, a_t, target, .Assignable, true) == .False
				if c_fails || a_fails {
					if c_fails {
						_ = _check_assignable_with_obj_elaboration(c, file_id, cond_e.consequent, c_t, target, ast.expr_span(cond_e.consequent), diag_code, unwrap_awaited, elaborate_conditional, depth + 1)
					}
					if a_fails {
						_ = _check_assignable_with_obj_elaboration(c, file_id, cond_e.alternate, a_t, target, ast.expr_span(cond_e.alternate), diag_code, unwrap_awaited, elaborate_conditional, depth + 1)
					}
					return false
				}
			}
		}
		if !m.excess_prop && !m.missing_prop && !m.weak_type {
			if obj_e, is_obj := unwrapped.(^ast.Object_Expr); is_obj && obj_e != nil {
				emitted_any := false
				for prop in obj_e.properties {
					pk, is_pk := prop.(^ast.Object_Property)
					if !is_pk || pk == nil {
						continue
					}
					key_atom, key_ok := _property_key_atom(c, file_id, ast.object_property_key(pk), .Computed in pk.flags)
					if !key_ok {
						continue
					}
					sp_info, has_sp := get_property_of_type(c, source, key_atom)
					if !has_sp {
						continue
					}
					tp_t := _get_target_elaboration_prop_type(c, target, key_atom)
					if tp_t == ct.TYPE_NONE {
						continue
					}
					if !is_type_assignable_to(c, sp_info.type_id, tp_t) {
						_ = check_type_assignable_to(c, sp_info.type_id, tp_t, file_id, pk.span, diag_code)
						emitted_any = true
					}
				}
				if emitted_any {
					return false
				}
			}
		}
	}
	_emit_assign_mismatch(c, source, target, m, file_id, fallback_span, diag_code)
	return false
}

@(private = "package", require_results)
_check_class_expr :: proc(c: ^Checker, file_id: binder.File_Id, cls: ^ast.Class_Node) -> ct.Type_Id {
	if cls == nil {
		return ct.TYPE_ERROR
	}
	check_class_node(c, file_id, cls)
	if sym := _node_symbol(c, file_id, cls.id); sym != binder.SYMBOL_ID_NONE {
		return get_type_of_symbol(c, sym)
	}
	return ct.TYPE_ANY
}

@(private = "package", require_results)
_check_type_assertion :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	expr: ast.Expr,
	tn: ast.Ts_Type,
	span: sp.Span,
	contextual: ct.Type_Id = ct.TYPE_NONE,
) -> ct.Type_Id {
	// Intercept `as const` / `<const>`!
	// Match TypeScript `getContextualType` (`checker.ts:32814`): pass outer `contextual` through
	// `as const` so `[1, 2, 3] as const satisfies unknown[]` knows its mutable array context!
	if is_const_type_reference(tn) {
		save_const := c.in_const_context
		c.in_const_context = true
		res := check_expr(c, file_id, expr, contextual)
		c.in_const_context = save_const
		if c.diags != nil && res != ct.TYPE_ERROR && (.Enum_Literal not_in ct.store_flags(&c.store, res)) {
			#partial switch mem in ast.expr_without_parens(expr) {
			case ^ast.Static_Member_Expr:
				if mem != nil && !_expr_is_enum_object_ref(c, file_id, mem.object) {
					emit_diag(c, file_id, span, diag.DIAG_T_INVALID_ASSERTION, "invalid_const_assertion", "literal or enum member", type_string(c, res))
				}
			case ^ast.Computed_Member_Expr:
				if mem != nil && !_expr_is_enum_object_ref(c, file_id, mem.object) {
					emit_diag(c, file_id, span, diag.DIAG_T_INVALID_ASSERTION, "invalid_const_assertion", "literal or enum member", type_string(c, res))
				}
			}
		}
		return ct.get_regular_type(&c.store, res)
	}

	target_t := get_type_from_type_node(c, file_id, tn)
	tf := ct.store_flags(&c.store, target_t)
	ctx_t := ct.TYPE_NONE
	if (tf & ct.Type_Flags{.Any, .Unknown, .Never, .Error_Flag}) == {} && _expr_needs_contextual_type(expr) {
		ctx_t = target_t
	}
	expr_t := check_expr(c, file_id, expr, ctx_t)

	// Allow any assertion involving `any`, `unknown`, `never`, or `error`, OR when either direction overlaps!
	ef := ct.store_flags(&c.store, expr_t)
	permissive := (ef & ct.Type_Flags{.Any, .Unknown, .Never, .Error_Flag}) != {} ||
		(tf & ct.Type_Flags{.Any, .Unknown, .Never, .Error_Flag}) != {}
	if !permissive {
		if !_is_assertion_comparable(c, expr_t, target_t) {
			emit_assign_error(
				c,
				file_id,
				span,
				diag.DIAG_T_INVALID_ASSERTION,
				expr_t,
				target_t,
				"invalid_type_assertion",
				"conversion may be a mistake; convert to 'unknown' first if intentional",
			)
		}
	}
	return target_t
}

// Convert literal types to their base primitives for assertion comparability, matching
// TypeScript `checkAssertionDeferred` (`getBaseTypeOfLiteralType`).
@(private = "package", require_results)
_base_type_of_literal_for_assertion :: proc(c: ^Checker, id: ct.Type_Id, depth: int = 0) -> ct.Type_Id {
	if id == ct.TYPE_NONE || depth >= 8 {
		return id
	}
	f := ct.store_flags(&c.store, id)
	if (f & ct.Type_Flags{.String_Literal, .Template_Literal, .String_Mapping}) != {} {
		return ct.TYPE_STRING
	}
	if .Number_Literal in f {
		return ct.TYPE_NUMBER
	}
	if .BigInt_Literal in f {
		return ct.TYPE_BIGINT
	}
	if .Boolean_Literal in f {
		return ct.TYPE_BOOLEAN
	}
	if ct.store_kind(&c.store, id) == .Union {
		if u := ct.store_union(&c.store, id); u != nil && len(u.types) > 0 {
			u_stack: [16]ct.Type_Id = ---
			u_copy, u_heap := _stack_or_heap_copy(u.types, u_stack[:], c.heap_alloc)
			defer if u_heap {
				delete(u_copy, c.heap_alloc)
			}
			out_stack: [16]ct.Type_Id = ---
			out, out_heap := _stack_or_heap_alloc(ct.Type_Id, out_stack[:], len(u_copy), c.heap_alloc)
			defer if out_heap {
				delete(out, c.heap_alloc)
			}
			changed := false
			for m, i in u_copy {
				bm := _base_type_of_literal_for_assertion(c, m, depth + 1)
				out[i] = bm
				if bm != m {
					changed = true
				}
			}
			if changed {
				res, _ := ct.make_union(&c.store, out)
				return res
			}
		}
	}
	return id
}

@(private = "file", require_results)
_type_has_any_signatures :: proc(c: ^Checker, id: ct.Type_Id) -> bool {
	sbuf: _Sig_Buf
	_collect_signatures_buf(c, id, false, &sbuf)
	has_call := len(_sig_buf_slice(&sbuf)) > 0
	_sig_buf_destroy(&sbuf)
	if has_call {
		return true
	}
	cbuf: _Sig_Buf
	_collect_signatures_buf(c, id, true, &cbuf)
	has_ctor := len(_sig_buf_slice(&cbuf)) > 0
	_sig_buf_destroy(&cbuf)
	return has_ctor
}

@(private = "file", require_results)
_sigs_have_comparable_pair :: proc(c: ^Checker, src_sigs, tgt_sigs: []ct.Sig_Id) -> bool {
	s_stack: [8]ct.Sig_Id = ---
	t_stack: [8]ct.Sig_Id = ---
	s_copy, s_heap := _stack_or_heap_copy(src_sigs, s_stack[:], c.heap_alloc)
	defer if s_heap {
		delete(s_copy, c.heap_alloc)
	}
	t_copy, t_heap := _stack_or_heap_copy(tgt_sigs, t_stack[:], c.heap_alloc)
	defer if t_heap {
		delete(t_copy, c.heap_alloc)
	}
	for ts in t_copy {
		matched := false
		for ss in s_copy {
			if _relate_signatures(c, ss, ts, .Comparable) != .False ||
				_relate_signatures(c, ts, ss, .Comparable) != .False {
				matched = true
				break
			}
		}
		if !matched {
			return false
		}
	}
	return true
}

// TypeScript `comparableRelation` skips optional-vs-required mismatch on object properties
// (`propertyRelatedTo(..., skipOptional = true)` in `relater.go:4291`).
@(private = "file", require_results)
_is_object_comparable_skip_optional :: proc(c: ^Checker, source, target: ct.Type_Id, depth: int = 0) -> bool {
	if depth >= 6 || source == ct.TYPE_NONE || target == ct.TYPE_NONE {
		return false
	}
	if ct.store_kind(&c.store, source) == .Union {
		if u := ct.store_union(&c.store, source); u != nil {
			u_stack: [16]ct.Type_Id = ---
			u_copy, u_heap := _stack_or_heap_copy(u.types, u_stack[:], c.heap_alloc)
			defer if u_heap {
				delete(u_copy, c.heap_alloc)
			}
			for m in u_copy {
				if _is_object_comparable_skip_optional(c, m, target, depth + 1) {
					return true
				}
			}
		}
		return false
	}
	if ct.store_kind(&c.store, target) == .Union {
		if u := ct.store_union(&c.store, target); u != nil {
			u_stack: [16]ct.Type_Id = ---
			u_copy, u_heap := _stack_or_heap_copy(u.types, u_stack[:], c.heap_alloc)
			defer if u_heap {
				delete(u_copy, c.heap_alloc)
			}
			for m in u_copy {
				if _is_object_comparable_skip_optional(c, source, m, depth + 1) {
					return true
				}
			}
		}
		return false
	}
	if ct.store_kind(&c.store, source) != .Object || ct.store_kind(&c.store, target) != .Object {
		return false
	}
	ensure_object_members_resolved(c, source)
	ensure_object_members_resolved(c, target)
	tobj := ct.store_object(&c.store, target)
	sobj := ct.store_object(&c.store, source)
	if tobj == nil || sobj == nil || len(ct.object_props(&c.store, tobj)) == 0 {
		return false
	}
	if tcalls := ct.object_call_sigs(&c.store, tobj); len(tcalls) > 0 {
		scalls := ct.object_call_sigs(&c.store, sobj)
		if len(scalls) == 0 {
			return false
		}
		if !_sigs_have_comparable_pair(c, scalls, tcalls) {
			return false
		}
		tobj = ct.store_object(&c.store, target)
		sobj = ct.store_object(&c.store, source)
		if tobj == nil || sobj == nil {
			return false
		}
	}
	if tctors := ct.object_construct_sigs(&c.store, tobj); len(tctors) > 0 {
		sctors := ct.object_construct_sigs(&c.store, sobj)
		if len(sctors) == 0 {
			return false
		}
		if !_sigs_have_comparable_pair(c, sctors, tctors) {
			return false
		}
		tobj = ct.store_object(&c.store, target)
		sobj = ct.store_object(&c.store, source)
		if tobj == nil || sobj == nil {
			return false
		}
	}

	t_prop_count := len(ct.object_props(&c.store, tobj))
	has_required := false
	has_common := false
	for i in 0 ..< t_prop_count {
		tp := ct.object_props(&c.store, ct.store_object(&c.store, target))[i]
		if .Optional not_in tp.flags {
			has_required = true
		}
		sobj_cur := ct.store_object(&c.store, source)
		sp_ptr, found := ct.object_find_prop(&c.store, sobj_cur, tp.name)
		if !found {
			if .Optional in tp.flags {
				continue
			}
			if (.Private not_in tp.flags) && (.Protected not_in tp.flags) {
				if idx_val, has_idx := get_index_value_of_type(c, source, ct.TYPE_STRING); has_idx {
					if is_type_comparable_to(c, idx_val, tp.type_id) {
						has_common = true
						continue
					}
				}
			}
			return false
		}
		sp_info := sp_ptr^
		is_non_public := (.Private in tp.flags) || (.Protected in tp.flags) || (.Private in sp_info.flags) || (.Protected in sp_info.flags)
		if is_non_public {
			if sp_info.symbol == binder.SYMBOL_ID_NONE || tp.symbol == binder.SYMBOL_ID_NONE ||
				binder.get_canonical_symbol(c.pb, sp_info.symbol) != binder.get_canonical_symbol(c.pb, tp.symbol) {
				return false
			}
		}
		has_common = true
		sp_t := sp_info.type_id
		if (.Optional in sp_info.flags) && c.opts.strict_null_checks {
			sp_t, _ = ct.make_union2(&c.store, sp_t, ct.TYPE_UNDEFINED)
		}
		tp_t := tp.type_id
		if (.Optional in tp.flags) && c.opts.strict_null_checks {
			tp_t, _ = ct.make_union2(&c.store, tp_t, ct.TYPE_UNDEFINED)
		}
		if is_non_public {
			if !is_type_assignable_to(c, sp_t, tp_t) {
				return false
			}
		} else if !is_type_comparable_to(c, sp_t, tp_t) &&
			!is_type_comparable_to(c, tp_t, sp_t) {
			return false
		}
	}
	// Weak target type (all optional props, no sigs/index): require at least one common property.
	if !has_required && !has_common {
		return false
	}
	return true
}

@(private = "file", require_results)
_is_assertion_comparable :: proc(c: ^Checker, expr_t, target_t: ct.Type_Id) -> bool {
	base_expr := _base_type_of_literal_for_assertion(c, expr_t)
	reg_expr := ct.get_regular_type(&c.store, base_expr)
	if is_type_comparable_to(c, reg_expr, target_t) || is_type_comparable_to(c, target_t, reg_expr) {
		return true
	}
	// Global `Function` overlaps with any callable or constructable type (e.g. `fn as Context<T>`).
	if (_is_untyped_function_type(c, reg_expr) && _type_has_any_signatures(c, target_t)) ||
		(_is_untyped_function_type(c, target_t) && _type_has_any_signatures(c, reg_expr)) {
		return true
	}
	// Object comparability with `skipOptional = true` (matches TS `comparableRelation`).
	if _is_object_comparable_skip_optional(c, reg_expr, target_t) ||
		_is_object_comparable_skip_optional(c, target_t, reg_expr) {
		return true
	}
	return false
}

@(private = "file", require_results)
_expr_is_enum_object_ref :: proc(c: ^Checker, file_id: binder.File_Id, expr: ast.Expr) -> bool {
	if expr == nil {
		return false
	}
	obj_t := _get_cached_node_type(c, file_id, ast.expr_id(expr))
	if obj_t != ct.TYPE_NONE {
		if h := ct.store_header(&c.store, obj_t); h != nil {
			if (.Enum_Literal in h.flags) || (.Enum in h.flags) {
				return true
			}
			if h.symbol != binder.SYMBOL_ID_NONE {
				if sym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, h.symbol)); sym != nil {
					if (sym.flags & {.Regular_Enum, .Const_Enum}) != {} {
						return true
					}
				}
			}
		}
	}
	if ref, is_ref := ast.expr_without_parens(expr).(^ast.Ident_Ref); is_ref && ref != nil {
		if atom, ok := lookup_pb_atom(c, ref.name); ok {
			sym_id := binder.resolve_name(c.pb, file_id, ref.id, atom, binder.SYMBOL_VALUE_MASK | {.Alias})
			if sym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, sym_id)); sym != nil {
				if (sym.flags & {.Regular_Enum, .Const_Enum}) != {} {
					return true
				}
			}
		}
	}
	return false
}

@(private = "package", require_results)
_check_instantiation_expr :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Ts_Instantiation_Expr,
) -> ct.Type_Id {
	base_t := check_expr(c, file_id, e.expression)
	if base_t == ct.TYPE_ANY || base_t == ct.TYPE_ERROR {
		return base_t
	}
	// Preserve nullish constituents across instantiation expressions (`a<b>?.()` where `a: A | undefined`).
	had_null := false
	had_undef := false
	inst_base := base_t
	if ct.is_nullable_type(&c.store, base_t) {
		if ct.store_kind(&c.store, base_t) == .Union {
			if u := ct.store_union(&c.store, base_t); u != nil {
				for m in u.types {
					if m == ct.TYPE_NULL {
						had_null = true
					} else if m == ct.TYPE_UNDEFINED {
						had_undef = true
					}
				}
			}
		}
		nn, _ := ct.get_non_nullable_type(&c.store, base_t)
		if nn != ct.TYPE_NEVER && nn != ct.TYPE_NONE {
			inst_base = nn
		}
	}
	sbuf: _Sig_Buf
	defer _sig_buf_destroy(&sbuf)
	_collect_signatures_buf(c, inst_base, false, &sbuf)
	is_ctor := false
	if len(_sig_buf_slice(&sbuf)) == 0 {
		_collect_signatures_buf(c, inst_base, true, &sbuf)
		is_ctor = true
	}
	sigs := _sig_buf_slice(&sbuf)
	generic_sid := ct.SIG_ID_NONE
	for sid in sigs {
		if s := ct.store_signature(&c.store, sid); s != nil && len(s.type_params) > 0 {
			generic_sid = sid
			break
		}
	}
	if generic_sid == ct.SIG_ID_NONE {
		emit_diag(c, file_id, e.span, diag.DIAG_T_TYPE_ARG_COUNT, "type_not_generic", "0 type arguments", type_string(c, base_t))
		return ct.TYPE_ERROR
	}
	sig := ct.store_signature(&c.store, generic_sid)
	tp_stack: [8]ct.Type_Id = ---
	tparams, tp_heap := _stack_or_heap_copy(sig.type_params, tp_stack[:], c.heap_alloc)
	defer if tp_heap {
		delete(tparams, c.heap_alloc)
	}

	ta_stack: [8]ct.Type_Id = ---
	targs, ta_heap, ok := _resolve_and_check_type_args_buf(c, file_id, e.span, tparams, e.type_arguments, ta_stack[:])
	defer if ta_heap {
		delete(targs, c.heap_alloc)
	}
	if !ok {
		return ct.TYPE_ERROR
	}
	mapper, _ := ct.make_array_mapper(&c.store, tparams, targs)
	inst_sig := instantiate_signature(c, generic_sid, mapper, true)
	obj_id, _ := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	sigs_arr := [1]ct.Sig_Id{inst_sig}
	if is_ctor {
		_ = ct.object_freeze_members(&c.store, obj_id, nil, nil, sigs_arr[:])
	} else {
		_ = ct.object_freeze_members(&c.store, obj_id, nil, sigs_arr[:])
	}
	res_t: ct.Type_Id = obj_id
	if had_null {
		res_t, _ = ct.make_union2(&c.store, res_t, ct.TYPE_NULL)
	}
	if had_undef {
		res_t, _ = ct.make_union2(&c.store, res_t, ct.TYPE_UNDEFINED)
	}
	return res_t
}

// Construct `AsyncGenerator<Y, R, N>` (fallback `AsyncIterable<Y>`) or
// `Generator<Y, R, N>` (fallback `Iterable<Y>`) from `c.pb.globals`.
@(private = "package", require_results)
make_generator_type :: proc(
	c: ^Checker,
	yield_t: ct.Type_Id,
	ret_t: ct.Type_Id,
	next_t: ct.Type_Id,
	is_async: bool,
) -> ct.Type_Id {
	primary_name := "AsyncGenerator" if is_async else "Generator"
	if atom, ok := lookup_pb_atom(c, primary_name); ok {
		if sym_id, found := binder.symbol_table_pool_get(&c.pb.tables, c.pb.globals, atom); found {
			if target := get_declared_type_of_symbol(c, sym_id); target != ct.TYPE_NONE && target != ct.TYPE_ERROR {
				args := [3]ct.Type_Id{yield_t, ret_t, next_t}
				if ref, err := ct.make_type_reference(&c.store, target, args[:]); err == nil && ref != ct.TYPE_NONE {
					return ref
				}
			}
		}
	}
	fallback_name := "AsyncIterable" if is_async else "Iterable"
	if atom, ok := lookup_pb_atom(c, fallback_name); ok {
		if sym_id, found := binder.symbol_table_pool_get(&c.pb.tables, c.pb.globals, atom); found {
			if target := get_declared_type_of_symbol(c, sym_id); target != ct.TYPE_NONE && target != ct.TYPE_ERROR {
				args := [1]ct.Type_Id{yield_t}
				if ref, err := ct.make_type_reference(&c.store, target, args[:]); err == nil && ref != ct.TYPE_NONE {
					return ref
				}
			}
		}
	}
	return ct.TYPE_ANY
}

// Infer `AsyncGenerator<Y, R, unknown>` or `Generator<Y, R, unknown>` for an unannotated
// generator / async generator body whose statements have already been type-checked.
@(private = "package", require_results)
_infer_generator_return_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	stmts: []ast.Stmt,
	raw_ret: ct.Type_Id,
	is_async: bool,
	expected_ret: ct.Type_Id,
	in_pass_yields: []ct.Type_Id = nil,
	has_in_pass: bool = false,
) -> ct.Type_Id {
	yields_fallback: [dynamic]ct.Type_Id
	defer delete(yields_fallback)

	bare_yield_span: sp.Span
	has_bare_yield := false
	yield_slice := in_pass_yields
	if !has_in_pass {
		yields_fallback, _ = make([dynamic]ct.Type_Id, 0, 4, c.heap_alloc)
		for st in stmts {
			_collect_yielded_types_in_stmt(c, file_id, st, is_async, &yields_fallback, &has_bare_yield, &bare_yield_span)
		}
		yield_slice = yields_fallback[:]
	}

	yield_t := ct.TYPE_NEVER
	if len(yield_slice) > 0 {
		u, _ := ct.make_union(&c.store, yield_slice)
		yield_ctx := ct.TYPE_NONE
		if expected_ret != ct.TYPE_NONE {
			yield_ctx = _unwrap_generator_type_arg_union(c, expected_ret, 0, is_async)
		}
		if !_context_prefers_literal(c, yield_ctx) {
			yield_t = widen_fresh_type(c, u)
		} else {
			yield_t = u
		}
		if !c.opts.strict_null_checks && yield_t == ct.TYPE_UNDEFINED {
			yield_t = ct.TYPE_ANY
		}
		if has_in_pass && !has_bare_yield && c.opts.no_implicit_any && !c.opts.strict_null_checks &&
			yield_t == ct.TYPE_ANY && !_is_js_file_id(c, file_id) && c.diags != nil {
			for st in stmts {
				if _find_bare_yield_in_stmt(st, &bare_yield_span) {
					has_bare_yield = true
					break
				}
			}
		}
		if has_bare_yield && c.opts.no_implicit_any && !c.opts.strict_null_checks &&
			yield_t == ct.TYPE_ANY && !_is_js_file_id(c, file_id) && c.diags != nil {
			emit_diag(c, file_id, bare_yield_span, diag.DIAG_T_IMPLICIT_ANY, "implicit_any_yield", "return type annotation", "any")
		}
	}

	ret_t := unwrap_awaited_type(c, raw_ret) if is_async else raw_ret
	return make_generator_type(c, yield_t, ret_t, ct.TYPE_UNKNOWN, is_async)
}

@(private = "file", require_results)
_find_bare_yield_in_stmt :: proc(stmt: ast.Stmt, out_span: ^sp.Span) -> bool {
	if stmt == nil {
		return false
	}
	#partial switch s in stmt {
	case ^ast.Block_Stmt:
		if s != nil {
			for sub in s.body {
				if _find_bare_yield_in_stmt(sub, out_span) {
					return true
				}
			}
		}
	case ^ast.Expr_Stmt:
		if s != nil {
			return _find_bare_yield_in_expr(s.expression, out_span)
		}
	case ^ast.Labeled_Stmt:
		if s != nil {
			return _find_bare_yield_in_stmt(s.body, out_span)
		}
	case ^ast.If_Stmt:
		if s != nil {
			return _find_bare_yield_in_expr(s.test, out_span) ||
				_find_bare_yield_in_stmt(s.consequent, out_span) ||
				_find_bare_yield_in_stmt(s.alternate, out_span)
		}
	case ^ast.While_Stmt:
		if s != nil {
			return _find_bare_yield_in_expr(s.test, out_span) || _find_bare_yield_in_stmt(s.body, out_span)
		}
	case ^ast.Do_While_Stmt:
		if s != nil {
			return _find_bare_yield_in_stmt(s.body, out_span) || _find_bare_yield_in_expr(s.test, out_span)
		}
	case ^ast.For_Stmt:
		if s != nil {
			return _find_bare_yield_in_stmt(s.body, out_span)
		}
	case ^ast.For_In_Stmt:
		if s != nil {
			return _find_bare_yield_in_stmt(s.body, out_span)
		}
	case ^ast.For_Of_Stmt:
		if s != nil {
			return _find_bare_yield_in_stmt(s.body, out_span)
		}
	case ^ast.Try_Stmt:
		if s != nil {
			if s.block != nil {
				for sub in s.block.body {
					if _find_bare_yield_in_stmt(sub, out_span) {
						return true
					}
				}
			}
			if s.handler != nil && s.handler.body != nil {
				for sub in s.handler.body.body {
					if _find_bare_yield_in_stmt(sub, out_span) {
						return true
					}
				}
			}
			if s.finalizer != nil {
				for sub in s.finalizer.body {
					if _find_bare_yield_in_stmt(sub, out_span) {
						return true
					}
				}
			}
		}
	case ^ast.Return_Stmt:
		if s != nil {
			return _find_bare_yield_in_expr(s.argument, out_span)
		}
	case ^ast.Variable_Declaration:
		if s != nil {
			for d in s.declarations {
				if _find_bare_yield_in_expr(d.init, out_span) {
					return true
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
_find_bare_yield_in_expr :: proc(expr: ast.Expr, out_span: ^sp.Span) -> bool {
	if expr == nil {
		return false
	}
	#partial switch e in expr {
	case ^ast.Function_Node, ^ast.Arrow_Function_Expr, ^ast.Class_Node:
		return false
	case ^ast.Yield_Expr:
		if e != nil && e.argument == nil {
			if out_span != nil {
				out_span^ = e.span
			}
			return true
		}
		return e != nil && _find_bare_yield_in_expr(e.argument, out_span)
	case ^ast.Paren_Expr:
		return e != nil && _find_bare_yield_in_expr(e.expression, out_span)
	case ^ast.Sequence_Expr:
		if e != nil {
			for sub in e.expressions {
				if _find_bare_yield_in_expr(sub, out_span) {
					return true
				}
			}
		}
	case ^ast.Assignment_Expr:
		return e != nil && _find_bare_yield_in_expr(e.right, out_span)
	case ^ast.Conditional_Expr:
		return e != nil && (_find_bare_yield_in_expr(e.consequent, out_span) || _find_bare_yield_in_expr(e.alternate, out_span))
	}
	return false
}

@(private = "file")
_collect_yielded_types_in_stmt :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	stmt: ast.Stmt,
	is_async: bool,
	yields: ^[dynamic]ct.Type_Id,
	has_bare_yield: ^bool = nil,
	bare_yield_span: ^sp.Span = nil,
) {
	if stmt == nil {
		return
	}
	#partial switch s in stmt {
	case ^ast.Block_Stmt:
		if s != nil {
			for sub in s.body {
				_collect_yielded_types_in_stmt(c, file_id, sub, is_async, yields, has_bare_yield, bare_yield_span)
			}
		}
	case ^ast.Expr_Stmt:
		if s != nil {
			_collect_yielded_types_in_expr(c, file_id, s.expression, is_async, yields, has_bare_yield, bare_yield_span)
		}
	case ^ast.Labeled_Stmt:
		if s != nil {
			_collect_yielded_types_in_stmt(c, file_id, s.body, is_async, yields, has_bare_yield, bare_yield_span)
		}
	case ^ast.With_Stmt:
		if s != nil {
			_collect_yielded_types_in_expr(c, file_id, s.object, is_async, yields, has_bare_yield, bare_yield_span)
			_collect_yielded_types_in_stmt(c, file_id, s.body, is_async, yields, has_bare_yield, bare_yield_span)
		}
	case ^ast.Variable_Declaration:
		if s != nil {
			for d in s.declarations {
				if d.init != nil {
					_collect_yielded_types_in_expr(c, file_id, d.init, is_async, yields, has_bare_yield, bare_yield_span)
				}
			}
		}
	case ^ast.If_Stmt:
		if s != nil {
			_collect_yielded_types_in_expr(c, file_id, s.test, is_async, yields, has_bare_yield, bare_yield_span)
			_collect_yielded_types_in_stmt(c, file_id, s.consequent, is_async, yields, has_bare_yield, bare_yield_span)
			_collect_yielded_types_in_stmt(c, file_id, s.alternate, is_async, yields, has_bare_yield, bare_yield_span)
		}
	case ^ast.While_Stmt:
		if s != nil {
			_collect_yielded_types_in_expr(c, file_id, s.test, is_async, yields, has_bare_yield, bare_yield_span)
			_collect_yielded_types_in_stmt(c, file_id, s.body, is_async, yields, has_bare_yield, bare_yield_span)
		}
	case ^ast.Do_While_Stmt:
		if s != nil {
			_collect_yielded_types_in_stmt(c, file_id, s.body, is_async, yields, has_bare_yield, bare_yield_span)
			_collect_yielded_types_in_expr(c, file_id, s.test, is_async, yields, has_bare_yield, bare_yield_span)
		}
	case ^ast.For_Stmt:
		if s != nil {
			switch init in s.init {
			case ^ast.Variable_Declaration:
				_collect_yielded_types_in_stmt(c, file_id, init, is_async, yields, has_bare_yield, bare_yield_span)
			case ast.Expr:
				_collect_yielded_types_in_expr(c, file_id, init, is_async, yields, has_bare_yield, bare_yield_span)
			}
			_collect_yielded_types_in_expr(c, file_id, s.test, is_async, yields, has_bare_yield, bare_yield_span)
			_collect_yielded_types_in_expr(c, file_id, s.update, is_async, yields, has_bare_yield, bare_yield_span)
			_collect_yielded_types_in_stmt(c, file_id, s.body, is_async, yields, has_bare_yield, bare_yield_span)
		}
	case ^ast.For_In_Stmt:
		if s != nil {
			_collect_yielded_types_in_expr(c, file_id, s.right, is_async, yields, has_bare_yield, bare_yield_span)
			_collect_yielded_types_in_stmt(c, file_id, s.body, is_async, yields, has_bare_yield, bare_yield_span)
		}
	case ^ast.For_Of_Stmt:
		if s != nil {
			_collect_yielded_types_in_expr(c, file_id, s.right, is_async, yields, has_bare_yield, bare_yield_span)
			_collect_yielded_types_in_stmt(c, file_id, s.body, is_async, yields, has_bare_yield, bare_yield_span)
		}
	case ^ast.Switch_Stmt:
		if s != nil {
			_collect_yielded_types_in_expr(c, file_id, s.discriminant, is_async, yields, has_bare_yield, bare_yield_span)
			for cs in s.cases {
				if cs == nil {
					continue
				}
				_collect_yielded_types_in_expr(c, file_id, cs.test, is_async, yields, has_bare_yield, bare_yield_span)
				for sub in cs.consequent {
					_collect_yielded_types_in_stmt(c, file_id, sub, is_async, yields, has_bare_yield, bare_yield_span)
				}
			}
		}
	case ^ast.Try_Stmt:
		if s != nil {
			if s.block != nil {
				for sub in s.block.body {
					_collect_yielded_types_in_stmt(c, file_id, sub, is_async, yields, has_bare_yield, bare_yield_span)
				}
			}
			if s.handler != nil && s.handler.body != nil {
				for sub in s.handler.body.body {
					_collect_yielded_types_in_stmt(c, file_id, sub, is_async, yields, has_bare_yield, bare_yield_span)
				}
			}
			if s.finalizer != nil {
				for sub in s.finalizer.body {
					_collect_yielded_types_in_stmt(c, file_id, sub, is_async, yields, has_bare_yield, bare_yield_span)
				}
			}
		}
	case ^ast.Return_Stmt:
		if s != nil {
			_collect_yielded_types_in_expr(c, file_id, s.argument, is_async, yields, has_bare_yield, bare_yield_span)
		}
	case ^ast.Throw_Stmt:
		if s != nil {
			_collect_yielded_types_in_expr(c, file_id, s.argument, is_async, yields, has_bare_yield, bare_yield_span)
		}
	}
}

@(private = "file")
_collect_yielded_types_in_expr :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	expr: ast.Expr,
	is_async: bool,
	yields: ^[dynamic]ct.Type_Id,
	has_bare_yield: ^bool = nil,
	bare_yield_span: ^sp.Span = nil,
) {
	if expr == nil {
		return
	}
	#partial switch e in expr {
	case ^ast.Function_Node, ^ast.Arrow_Function_Expr, ^ast.Class_Node:
		// Do not descend into nested function/class boundaries.
		return

	case ^ast.Yield_Expr:
		if e == nil {
			return
		}
		if e.argument == nil {
			if has_bare_yield != nil && !has_bare_yield^ {
				has_bare_yield^ = true
				if bare_yield_span != nil {
					bare_yield_span^ = e.span
				}
			}
			_, _ = append(yields, ct.TYPE_UNDEFINED)
			return
		}
		_collect_yielded_types_in_expr(c, file_id, e.argument, is_async, yields, has_bare_yield, bare_yield_span)
		arg_t := _get_cached_node_type(c, file_id, ast.expr_id(e.argument))
		if arg_t == ct.TYPE_NONE {
			arg_t = check_expr(c, file_id, e.argument)
		}
		if e.delegate {
			del_elem := ct.TYPE_ANY
			if arg_t != ct.TYPE_ANY && arg_t != ct.TYPE_ERROR {
				if el, ok := get_iterable_element_type(c, arg_t); ok {
					del_elem = el
				} else if el2, ok2 := _get_symbol_iterator_element_type(c, arg_t, is_async); ok2 {
					del_elem = el2
				} else if un := _unwrap_generator_type_arg(c, arg_t, 0, is_async); un != arg_t && un != ct.TYPE_NONE {
					del_elem = un
				}
			}
			y_t := unwrap_awaited_type(c, del_elem) if is_async else del_elem
			_, _ = append(yields, y_t)
		} else {
			y_t := unwrap_awaited_type(c, arg_t) if is_async else arg_t
			_, _ = append(yields, y_t)
		}

	case ^ast.Paren_Expr:
		if e != nil {
			_collect_yielded_types_in_expr(c, file_id, e.expression, is_async, yields)
		}
	case ^ast.Await_Expr:
		if e != nil {
			_collect_yielded_types_in_expr(c, file_id, e.argument, is_async, yields)
		}
	case ^ast.Unary_Expr:
		if e != nil {
			_collect_yielded_types_in_expr(c, file_id, e.argument, is_async, yields)
		}
	case ^ast.Binary_Expr:
		if e != nil {
			_collect_yielded_types_in_expr(c, file_id, e.left, is_async, yields)
			_collect_yielded_types_in_expr(c, file_id, e.right, is_async, yields)
		}
	case ^ast.Logical_Expr:
		if e != nil {
			_collect_yielded_types_in_expr(c, file_id, e.left, is_async, yields)
			_collect_yielded_types_in_expr(c, file_id, e.right, is_async, yields)
		}
	case ^ast.Conditional_Expr:
		if e != nil {
			_collect_yielded_types_in_expr(c, file_id, e.test, is_async, yields)
			_collect_yielded_types_in_expr(c, file_id, e.consequent, is_async, yields)
			_collect_yielded_types_in_expr(c, file_id, e.alternate, is_async, yields)
		}
	case ^ast.Assignment_Expr:
		if e != nil {
			_collect_yielded_types_in_expr(c, file_id, e.right, is_async, yields)
		}
	case ^ast.Sequence_Expr:
		if e != nil {
			for sub in e.expressions {
				_collect_yielded_types_in_expr(c, file_id, sub, is_async, yields)
			}
		}
	case ^ast.Call_Expr:
		if e != nil {
			_collect_yielded_types_in_expr(c, file_id, e.callee, is_async, yields)
			for arg in e.arguments {
				if sp_el, is_sp := arg.(^ast.Spread_Element); is_sp && sp_el != nil {
					_collect_yielded_types_in_expr(c, file_id, sp_el.argument, is_async, yields)
				} else if ae, ok := ast.argument_as_expr(arg); ok {
					_collect_yielded_types_in_expr(c, file_id, ae, is_async, yields)
				}
			}
		}
	case ^ast.New_Expr:
		if e != nil {
			_collect_yielded_types_in_expr(c, file_id, e.callee, is_async, yields)
			for arg in e.arguments {
				if sp_el, is_sp := arg.(^ast.Spread_Element); is_sp && sp_el != nil {
					_collect_yielded_types_in_expr(c, file_id, sp_el.argument, is_async, yields)
				} else if ae, ok := ast.argument_as_expr(arg); ok {
					_collect_yielded_types_in_expr(c, file_id, ae, is_async, yields)
				}
			}
		}
	case ^ast.Array_Expr:
		if e != nil {
			for elem in e.elements {
				if sp_el, is_sp := elem.(^ast.Spread_Element); is_sp && sp_el != nil {
					_collect_yielded_types_in_expr(c, file_id, sp_el.argument, is_async, yields)
				} else if ae, ok := ast.array_elem_as_expr(elem); ok {
					_collect_yielded_types_in_expr(c, file_id, ae, is_async, yields)
				}
			}
		}
	case ^ast.Object_Expr:
		if e != nil {
			for prop in e.properties {
				#partial switch pr in prop {
				case ^ast.Object_Property:
					if pr != nil {
						_collect_yielded_types_in_expr(c, file_id, pr.value, is_async, yields)
					}
				case ^ast.Spread_Element:
					if pr != nil {
						_collect_yielded_types_in_expr(c, file_id, pr.argument, is_async, yields)
					}
				}
			}
		}
	case ^ast.Static_Member_Expr:
		if e != nil {
			_collect_yielded_types_in_expr(c, file_id, e.object, is_async, yields)
		}
	case ^ast.Computed_Member_Expr:
		if e != nil {
			_collect_yielded_types_in_expr(c, file_id, e.object, is_async, yields)
			_collect_yielded_types_in_expr(c, file_id, e.expression, is_async, yields)
		}
	case ^ast.Private_Field_Expr:
		if e != nil {
			_collect_yielded_types_in_expr(c, file_id, e.object, is_async, yields)
		}
	case ^ast.Chain_Expr:
		if e != nil {
			switch ce in e.expression {
			case ^ast.Static_Member_Expr:
				_collect_yielded_types_in_expr(c, file_id, ce, is_async, yields)
			case ^ast.Computed_Member_Expr:
				_collect_yielded_types_in_expr(c, file_id, ce, is_async, yields)
			case ^ast.Private_Field_Expr:
				_collect_yielded_types_in_expr(c, file_id, ce, is_async, yields)
			case ^ast.Call_Expr:
				_collect_yielded_types_in_expr(c, file_id, ce, is_async, yields)
			case ^ast.Ts_Non_Null_Expr:
				_collect_yielded_types_in_expr(c, file_id, ce, is_async, yields)
			}
		}
	case ^ast.Template_Literal:
		if e != nil {
			for sub in e.expressions {
				_collect_yielded_types_in_expr(c, file_id, sub, is_async, yields)
			}
		}
	case ^ast.Tagged_Template_Expr:
		if e != nil {
			_collect_yielded_types_in_expr(c, file_id, e.tag, is_async, yields)
			if e.quasi != nil {
				for sub in e.quasi.expressions {
					_collect_yielded_types_in_expr(c, file_id, sub, is_async, yields)
				}
			}
		}
	case ^ast.Ts_As_Expr:
		if e != nil {
			_collect_yielded_types_in_expr(c, file_id, e.expression, is_async, yields)
		}
	case ^ast.Ts_Type_Assertion:
		if e != nil {
			_collect_yielded_types_in_expr(c, file_id, e.expression, is_async, yields)
		}
	case ^ast.Ts_Satisfies_Expr:
		if e != nil {
			_collect_yielded_types_in_expr(c, file_id, e.expression, is_async, yields)
		}
	case ^ast.Ts_Non_Null_Expr:
		if e != nil {
			_collect_yielded_types_in_expr(c, file_id, e.expression, is_async, yields)
		}
	case ^ast.Ts_Instantiation_Expr:
		if e != nil {
			_collect_yielded_types_in_expr(c, file_id, e.expression, is_async, yields)
		}
	case ^ast.Import_Expr:
		if e != nil {
			_collect_yielded_types_in_expr(c, file_id, e.source, is_async, yields)
			_collect_yielded_types_in_expr(c, file_id, e.options, is_async, yields)
		}
	}
}

@(private = "package", require_results)
_is_yield_value_consumed :: proc(c: ^Checker, file_id: binder.File_Id, e: ^ast.Yield_Expr) -> bool {
	if c == nil || c.pb == nil || e == nil || file_id == binder.FILE_ID_NONE {
		return false
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || int(e.id) >= len(f.parents) {
		return false
	}
	cur := e.id
	for _ in 0 ..< 16 {
		par_id := f.parents[cur]
		if par_id == syntax.NODE_ID_NONE || int(par_id) >= len(f.nodes) {
			return false
		}
		#partial switch par in f.nodes[par_id] {
		case ^ast.Paren_Expr:
			cur = par_id
			continue
		case ^ast.Expr_Stmt:
			return false
		case ^ast.Sequence_Expr:
			if par != nil && len(par.expressions) > 0 && ast.expr_id(par.expressions[len(par.expressions) - 1]) != cur {
				return false
			}
			cur = par_id
			continue
		case ^ast.Unary_Expr:
			if par != nil && par.op == .Void {
				return false
			}
			return true
		case:
			return true
		}
	}
	return false
}

// Union-aware wrapper around `_unwrap_generator_type_arg` so contextual return types like
// `Generator<0, 0, 1> | AsyncGenerator<0, 0, 1>` unwrap matching sync/async generator type args!
@(private = "package", require_results)
_unwrap_generator_type_arg_union :: proc(
	c: ^Checker,
	ret_t: ct.Type_Id,
	arg_index: int,
	is_async: bool,
	depth: int = 0,
) -> ct.Type_Id {
	if ret_t == ct.TYPE_NONE || ret_t == ct.TYPE_ANY || ret_t == ct.TYPE_ERROR || depth >= 6 {
		return ret_t
	}
	if ct.store_kind(&c.store, ret_t) != .Union {
		return _unwrap_generator_type_arg(c, ret_t, arg_index, is_async)
	}
	u := ct.store_union(&c.store, ret_t)
	if u == nil || len(u.types) == 0 {
		return ret_t
	}
	u_stack: [16]ct.Type_Id = ---
	members, m_heap := _stack_or_heap_copy(u.types, u_stack[:], c.heap_alloc)
	defer if m_heap {
		delete(members, c.heap_alloc)
	}
	out_stack: [16]ct.Type_Id = ---
	out_buf, out_heap := _stack_or_heap_alloc(ct.Type_Id, out_stack[:], len(members), c.heap_alloc)
	defer if out_heap {
		delete(out_buf, c.heap_alloc)
	}
	out_n := 0
	for m in members {
		// Prefer members matching async vs sync generator when both exist in the union.
		if h := ct.store_header(&c.store, m); h != nil && h.kind == .Object && (.Reference in h.object_flags) {
			if obj := ct.store_object(&c.store, m); obj != nil {
				name := atom_str(c, obj.name)
				is_async_name := name == "AsyncGenerator" || name == "AsyncIterator" || name == "AsyncIterableIterator" || name == "AsyncIterable"
				is_sync_name := name == "Generator" || name == "Iterator" || name == "IterableIterator" || name == "Iterable"
				if (is_async && is_sync_name) || (!is_async && is_async_name) {
					continue
				}
			}
		}
		un := _unwrap_generator_type_arg(c, m, arg_index, is_async)
		if un != m && un != ct.TYPE_NONE && out_n < len(out_buf) {
			out_buf[out_n] = un
			out_n += 1
		}
	}
	if out_n == 0 {
		// Fallback: unwrap any generator member in the union regardless of async/sync name.
		for m in members {
			un := _unwrap_generator_type_arg(c, m, arg_index, is_async)
			if un != m && un != ct.TYPE_NONE && out_n < len(out_buf) {
				out_buf[out_n] = un
				out_n += 1
			}
		}
	}
	if out_n == 0 {
		return ret_t
	}
	if out_n == 1 {
		return out_buf[0]
	}
	res, _ := ct.make_union(&c.store, out_buf[:out_n])
	return res
}

// Match TypeScript `getContextualSignature` (`checker.ts:33239-33262`):
// combine contextual union call signatures ONLY when all have identical parameter lists
// (ignoring `this` and return types); return `SIG_ID_NONE` otherwise!
@(private = "file", require_results)
_combine_contextual_union_signatures :: proc(c: ^Checker, sigs: []ct.Sig_Id) -> ct.Sig_Id {
	if len(sigs) == 0 {
		return ct.SIG_ID_NONE
	}
	if len(sigs) == 1 {
		return sigs[0]
	}
	base_ptr := ct.store_signature(&c.store, sigs[0])
	if base_ptr == nil || len(base_ptr.type_params) > 0 {
		return ct.SIG_ID_NONE
	}
	base := base_ptr^
	ret_buf: [32]ct.Type_Id
	ret_n := 0
	if base.return_type != ct.TYPE_NONE {
		ret_buf[0] = base.return_type
		ret_n = 1
	}

	for sid in sigs[1:] {
		cur := ct.store_signature(&c.store, sid)
		if cur == nil || len(cur.type_params) > 0 {
			return ct.SIG_ID_NONE
		}
		if len(cur.params) != len(base.params) || cur.has_rest != base.has_rest || cur.min_arg_count != base.min_arg_count {
			return ct.SIG_ID_NONE
		}
		for i in 0 ..< len(base.params) {
			bp := base.params[i]
			cp := cur.params[i]
			if bp.is_optional != cp.is_optional || bp.is_rest != cp.is_rest {
				return ct.SIG_ID_NONE
			}
			if !is_type_identical_to(c, bp.type_id, cp.type_id) {
				return ct.SIG_ID_NONE
			}
		}
		if cur.return_type != ct.TYPE_NONE && ret_n < len(ret_buf) {
			ret_buf[ret_n] = cur.return_type
			ret_n += 1
		}
	}

	ret_t := ct.TYPE_VOID
	if ret_n == 1 {
		ret_t = ret_buf[0]
	} else if ret_n > 1 {
		ret_t, _ = ct.make_union(&c.store, ret_buf[:ret_n])
	}
	synth := base
	synth.return_type = ret_t
	synth.decl = binder.NODE_REF_NONE
	synth.target = ct.SIG_ID_NONE
	synth.mapper = ct.MAPPER_ID_NONE
	sid, err := ct.store_add_signature(&c.store, synth)
	if err != nil {
		return ct.SIG_ID_NONE
	}
	return sid
}

