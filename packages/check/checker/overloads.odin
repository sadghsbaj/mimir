#+vet explicit-allocators
package checker

import "core:mem"
import "mimir:ast"
import "mimir:diag"
import sp "mimir:span"
import "mimir:str"
import binder "mimir_check:binder"
import ct "mimir_check:types"

// =============================================================================
// Overload Candidate Ordering (Literal / Specialized Signatures First)
// =============================================================================

// Reorder overload candidates so signatures with specialized literal / unit-union /
// template-literal parameter types are tried before general signatures, strictly
// preserving relative declaration order within each bucket (matching TS `reorderCandidates`).
@(require_results)
reorder_overload_candidates :: proc(
	c: ^Checker,
	sigs: []ct.Sig_Id,
	allocator: mem.Allocator,
) -> []ct.Sig_Id {
	if len(sigs) == 0 {
		return nil
	}
	out, err := make([]ct.Sig_Id, len(sigs), allocator)
	if err != nil {
		return nil
	}
	if len(sigs) == 1 {
		out[0] = sigs[0]
		return out
	}

	write_idx := 0
	// Bucket 1: specialized signatures (at least one literal / unit-union / template-literal param).
	for sid in sigs {
		if _is_specialized_signature(c, sid) {
			out[write_idx] = sid
			write_idx += 1
		}
	}
	// Bucket 2: general signatures in original declaration order.
	for sid in sigs {
		if !_is_specialized_signature(c, sid) {
			out[write_idx] = sid
			write_idx += 1
		}
	}
	return out
}

@(private = "file", require_results)
_is_specialized_signature :: proc(c: ^Checker, sig_id: ct.Sig_Id) -> bool {
	sig := ct.store_signature(&c.store, sig_id)
	if sig == nil {
		return false
	}
	for p in sig.params {
		if _is_specialized_param_type(c, p.type_id) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_is_specialized_param_type :: proc(c: ^Checker, id: ct.Type_Id) -> bool {
	h := ct.store_header(&c.store, id)
	if h == nil {
		return false
	}
	if (h.flags & (ct.TYPE_FLAGS_LITERAL | ct.Type_Flags{.Unique_ES_Symbol, .Template_Literal})) != {} {
		return true
	}
	if h.kind == .Union {
		u := ct.store_union(&c.store, id)
		if u == nil || len(u.types) == 0 {
			return false
		}
		has_unit := false
		for m in u.types {
			mf := ct.store_flags(&c.store, m)
			if (mf & (ct.TYPE_FLAGS_LITERAL | ct.Type_Flags{.Unique_ES_Symbol, .Template_Literal})) != {} {
				has_unit = true
			} else if (mf & ct.TYPE_FLAGS_NULLABLE) == {} {
				// Union mixes a non-literal general type (e.g. `string | "a"` -> already absorbed, or `number | "a"`).
				return false
			}
		}
		return has_unit
	}
	return false
}

// =============================================================================
// 2-Phase Overload Selection (`Subtype` -> `Assignable`)
// =============================================================================

@(require_results)
resolve_call_overloads :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	call_span: sp.Span,
	sigs: []ct.Sig_Id,
	ta_node: ^ast.Ts_Type_Parameter_Instantiation,
	args: []ast.Argument,
	is_construct: bool,
) -> ct.Type_Id {
	if len(sigs) == 0 {
		return ct.TYPE_ERROR
	}
	if len(sigs) == 1 {
		ret, _ := _check_signature_call(
			c,
			file_id,
			call_span,
			sigs[0],
			ta_node,
			args,
			is_construct,
			.Assignable,
			true,
		)
		return ret
	}

	ordered := reorder_overload_candidates(c, sigs, c.heap_alloc)
	defer delete(ordered, c.heap_alloc)

	phases := [2]Relation_Kind{.Subtype, .Assignable}
	checkpoint := len(c.diags.items) if c.diags != nil else 0

	for phase_kind in phases {
		for sid in ordered {
			ret, matched := _check_signature_call(
				c,
				file_id,
				call_span,
				sid,
				ta_node,
				args,
				is_construct,
				phase_kind,
				false,
			)
			has_new_err := _has_error_diag_since(c.diags, checkpoint)
			if matched && !has_new_err {
				return ret
			}
			// Roll back diagnostics and clear cached node types of context-sensitive arguments
			// so subsequent candidates re-check callbacks cleanly with their own contextual types!
			if c.diags != nil {
				diag.bag_rewind(c.diags, checkpoint)
			}
			_invalidate_context_sensitive_arg_caches(c, file_id, args)
		}
	}

	// No overload matched in Phase 1 or Phase 2: check arguments once for inner errors, then emit crisp diag.
	for arg in args {
		_check_argument_expr(c, file_id, arg, ct.TYPE_NONE)
	}
	emit_diag(c, file_id, call_span, diag.DIAG_T_NO_OVERLOAD_MATCHES, "no_overload_matches")
	if sig := ct.store_signature(&c.store, sigs[0]); sig != nil {
		return sig.return_type
	}
	return ct.TYPE_ERROR
}

@(private = "file", require_results)
_has_error_diag_since :: proc "contextless" (bag: ^diag.Diag_Bag, checkpoint: int) -> bool {
	if bag == nil || checkpoint >= len(bag.items) {
		return false
	}
	for i in checkpoint ..< len(bag.items) {
		if bag.items[i].severity == .Error {
			return true
		}
	}
	return false
}

// =============================================================================
// Single-Candidate Call Checking + 2-Pass Generic Inference
// =============================================================================

@(private = "file", require_results)
_check_signature_call :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	call_span: sp.Span,
	sig_id_in: ct.Sig_Id,
	ta_node: ^ast.Ts_Type_Parameter_Instantiation,
	args: []ast.Argument,
	is_construct: bool,
	rel_kind: Relation_Kind,
	report: bool,
) -> (ret_type: ct.Type_Id, ok: bool) {
	sig_ptr := ct.store_signature(&c.store, sig_id_in)
	if sig_ptr == nil {
		return ct.TYPE_ERROR, false
	}
	sig_id := sig_id_in
	sig := sig_ptr^

	// 1. Quick argument count check BEFORE expensive generic instantiation (unless spread is present).
	has_spread := false
	for a in args {
		if _, is_sp := a.(^ast.Spread_Element); is_sp {
			has_spread = true
			break
		}
	}
	arg_count := len(args)
	max_args := len(sig.params)
	if !has_spread {
		if arg_count < int(sig.min_arg_count) || (!sig.has_rest && arg_count > max_args) {
			if report {
				for arg in args {
					_check_argument_expr(c, file_id, arg, ct.TYPE_NONE)
				}
				emit_diag(c, file_id, call_span, diag.DIAG_T_ARG_COUNT_MISMATCH, "arg_count_mismatch")
			}
			return sig.return_type, false
		}
	}

	// 2. Explicit or inferred generic type arguments.
	if len(sig.type_params) > 0 {
		tparams, tp_err := make([]ct.Type_Id, len(sig.type_params), c.heap_alloc)
		if tp_err != nil {
			return ct.TYPE_ERROR, false
		}
		defer delete(tparams, c.heap_alloc)
		copy(tparams, sig.type_params)

		if ta_node != nil && len(ta_node.params) > 0 {
			targs, ta_ok := _resolve_and_check_type_args(c, file_id, call_span, tparams, ta_node)
			defer delete(targs, c.heap_alloc)
			if !ta_ok {
				if !report {
					return ct.TYPE_ERROR, false
				}
			} else {
				mapper, _ := ct.make_array_mapper(&c.store, tparams, targs)
				sig_id = instantiate_signature(c, sig_id_in, mapper, true)
				sig = ct.store_signature(&c.store, sig_id)^
			}
		} else {
			inferred, inf_ok := _infer_generic_call_type_args_v2(c, file_id, tparams, &sig, args, !report)
			defer delete(inferred, c.heap_alloc)
			if !inf_ok {
				if !report {
					return ct.TYPE_ERROR, false
				}
			} else {
				mapper, _ := ct.make_array_mapper(&c.store, tparams, inferred)
				sig_id = instantiate_signature(c, sig_id_in, mapper, true)
				sig = ct.store_signature(&c.store, sig_id)^
			}
		}
	} else if ta_node != nil && len(ta_node.params) > 0 {
		if report {
			emit_diag(c, file_id, call_span, diag.DIAG_T_TYPE_ARG_COUNT, "type_not_generic", "0 type arguments", "")
		}
		return sig.return_type, false
	}

	// 3. When probing overload candidates (`!report`), check non-context-sensitive arguments FIRST
	// so literal mismatches (e.g. `"click"` vs `"keydown"`) fail fast without probing callbacks!
	if !report {
		param_idx := 0
		for arg in args {
			param_t, has_param := _sig_param_type_at(c, &sig, param_idx)
			if !has_param {
				param_t = ct.TYPE_NONE
			}
			switch a in arg {
			case ^ast.Spread_Element:
				if a != nil {
					st := check_expr(c, file_id, a.argument)
					if arr_el, _, is_arr := get_array_element_type(c, st); is_arr && has_param {
						if !_arg_matches_param(c, arr_el, param_t, rel_kind) {
							return sig.return_type, false
						}
					}
				}
			case ast.Expr:
				if !_is_context_sensitive_expr(a) {
					at := check_expr(c, file_id, a, param_t)
					if has_param && !_arg_matches_param(c, at, param_t, rel_kind) {
						return sig.return_type, false
					}
				}
				param_idx += 1
			}
		}
	}

	// 4. Full argument checking with contextual parameter types.
	all_ok := true
	param_idx := 0
	for arg in args {
		param_t, has_param := _sig_param_type_at(c, &sig, param_idx)
		if !has_param {
			param_t = ct.TYPE_NONE
		}
		switch a in arg {
		case ^ast.Spread_Element:
			if a != nil {
				st := check_expr(c, file_id, a.argument)
				if arr_el, _, is_arr := get_array_element_type(c, st); is_arr && has_param {
					if !_arg_matches_param(c, arr_el, param_t, rel_kind) {
						all_ok = false
						if report {
							_ = check_type_assignable_to(c, arr_el, param_t, file_id, a.span, diag.DIAG_T_ARG_NOT_ASSIGNABLE)
						}
					}
				}
			}
		case ast.Expr:
			if !report && !_is_context_sensitive_expr(a) {
				// Already checked in fast pre-pass above.
				param_idx += 1
				continue
			}
			at := check_expr(c, file_id, a, param_t)
			if has_param {
				if report {
					if !check_type_assignable_to(c, at, param_t, file_id, ast.expr_span(a), diag.DIAG_T_ARG_NOT_ASSIGNABLE) {
						all_ok = false
					}
				} else if !_arg_matches_param(c, at, param_t, rel_kind) {
					all_ok = false
				}
			}
			param_idx += 1
		}
	}

	ret_t := sig.return_type
	// Wrap generic class constructor return type into interned `Type_Reference` `Foo<T>`.
	if is_construct && len(sig_ptr.type_params) > 0 && ct.store_kind(&c.store, ret_t) == .Object {
		rh := ct.store_header(&c.store, ret_t)
		if rh != nil && (.Class in rh.object_flags) && (.Reference not_in rh.object_flags) {
			ro := ct.store_object(&c.store, ret_t)
			if ro != nil && len(ro.type_params) > 0 && sig.mapper != ct.MAPPER_ID_NONE {
				inst_args, ia_err := make([]ct.Type_Id, len(ro.type_params), c.heap_alloc)
				if ia_err == nil {
					defer delete(inst_args, c.heap_alloc)
					for tp, i in ro.type_params {
						inst_args[i] = instantiate_type(c, tp, sig.mapper)
					}
					ret_t, _ = ct.make_type_reference(&c.store, ret_t, inst_args)
				}
			}
		}
	}

	return ret_t, all_ok
}

@(private = "file", require_results)
_arg_matches_param :: proc(
	c: ^Checker,
	arg_t, param_t: ct.Type_Id,
	rel_kind: Relation_Kind,
) -> bool {
	if !is_type_related_to(c, arg_t, param_t, rel_kind) {
		return false
	}
	// In Phase 1 (`.Subtype`), also enforce excess property checking on fresh object literals
	// so `{ a: 1, extra: 2 }` doesn't prematurely match `{ a: number }` before `{ a: number; extra: number }`!
	if rel_kind == .Subtype && ct.store_kind(&c.store, arg_t) == .Object &&
		(.Fresh_Literal in ct.store_object_flags(&c.store, arg_t)) {
		if !is_type_assignable_to(c, arg_t, param_t) {
			return false
		}
	}
	return true
}

// =============================================================================
// 2-Pass Generic Type Argument Inference (Respecting `NoInfer<T>` & Constraints)
// =============================================================================

@(private = "file", require_results)
_infer_generic_call_type_args_v2 :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	tparams: []ct.Type_Id,
	sig: ^ct.Signature,
	args: []ast.Argument,
	strict_constraints: bool,
) -> ([]ct.Type_Id, bool) {
	inferred, err := make([]ct.Type_Id, len(tparams), c.heap_alloc)
	if err != nil {
		return nil, false
	}

	// Precompute which type parameters prefer literal inference (constrained to primitive/unit/template or `const`).
	prefer_lit, pl_err := make([]bool, len(tparams), c.heap_alloc)
	if pl_err != nil {
		delete(inferred, c.heap_alloc)
		return nil, false
	}
	defer delete(prefer_lit, c.heap_alloc)
	for tp, i in tparams {
		prefer_lit[i] = _type_param_prefers_literal_inference(c, tp)
	}

	// Pass 1: infer from non-context-sensitive arguments.
	param_idx := 0
	for arg in args {
		expr, is_expr := arg.(ast.Expr)
		if !is_expr || expr == nil {
			continue
		}
		pt, has_p := _sig_param_type_at(c, sig, param_idx)
		param_idx += 1
		if !has_p || _is_context_sensitive_expr(expr) {
			continue
		}
		// Skip `NoInfer<...>` direct param during Pass 1 inference.
		if _is_no_infer_type(c, pt) {
			continue
		}
		// Pass contextual param type when checking array/object literals if target mentions a literal-preferring param!
		pass1_ctx := pt if _param_prefers_literal_ctx(c, pt, tparams, prefer_lit) else ct.TYPE_NONE
		at := check_expr(c, file_id, expr, pass1_ctx)
		_collect_type_inference_v2(c, tparams, prefer_lit, inferred, at, pt, 0)
	}

	// Pass 2: infer from context-sensitive callbacks/objects using already-inferred type params!
	partial_args, pa_err := make([]ct.Type_Id, len(tparams), c.heap_alloc)
	if pa_err != nil {
		delete(inferred, c.heap_alloc)
		return nil, false
	}
	defer delete(partial_args, c.heap_alloc)
	for tp, i in tparams {
		partial_args[i] = inferred[i] if inferred[i] != ct.TYPE_NONE else tp
	}
	partial_mapper, _ := ct.make_array_mapper(&c.store, tparams, partial_args)

	param_idx = 0
	for arg in args {
		expr, is_expr := arg.(ast.Expr)
		if !is_expr || expr == nil {
			continue
		}
		pt, has_p := _sig_param_type_at(c, sig, param_idx)
		param_idx += 1
		if !has_p || !_is_context_sensitive_expr(expr) {
			continue
		}
		ctx_pt := instantiate_type(c, pt, partial_mapper)
		at := check_expr(c, file_id, expr, ctx_pt)
		if !_is_no_infer_type(c, pt) {
			_collect_type_inference_v2(c, tparams, prefer_lit, inferred, at, pt, 0)
		}
	}

	// Fill unresolved type params with default (substituting earlier params!) or constraint or unknown.
	for tp, i in tparams {
		if inferred[i] == ct.TYPE_NONE {
			tpd := ct.store_type_param(&c.store, tp)
			if tpd != nil && tpd.default_type != ct.TYPE_NONE {
				def_t := tpd.default_type
				if i > 0 {
					dm, _ := ct.make_array_mapper(&c.store, tparams[:i], inferred[:i])
					def_t = instantiate_type(c, def_t, dm)
				}
				inferred[i] = def_t
			} else if con := get_type_param_constraint(c, tp); con != ct.TYPE_NONE {
				con_inst := con
				if i > 0 {
					cm, _ := ct.make_array_mapper(&c.store, tparams[:i], inferred[:i])
					con_inst = instantiate_type(c, con, cm)
				}
				inferred[i] = con_inst
			} else {
				inferred[i] = ct.TYPE_UNKNOWN
			}
		}
	}

	// When probing overload candidates, reject candidates whose inferred type args violate constraints!
	if strict_constraints {
		full_mapper, _ := ct.make_array_mapper(&c.store, tparams, inferred)
		for tp, i in tparams {
			if con := get_type_param_constraint(c, tp); con != ct.TYPE_NONE {
				inst_con := instantiate_type(c, con, full_mapper)
				if !is_type_assignable_to(c, inferred[i], inst_con) {
					delete(inferred, c.heap_alloc)
					return nil, false
				}
			}
		}
	}

	return inferred, true
}

@(private = "file", require_results)
_type_param_prefers_literal_inference :: proc(c: ^Checker, tp_id: ct.Type_Id) -> bool {
	tp := ct.store_type_param(&c.store, tp_id)
	if tp == nil {
		return false
	}
	if tp.is_const {
		return true
	}
	con := get_type_param_constraint(c, tp_id)
	if con == ct.TYPE_NONE {
		return false
	}
	return _constraint_prefers_literal(c, con)
}

@(private = "file", require_results)
_constraint_prefers_literal :: proc(c: ^Checker, con: ct.Type_Id) -> bool {
	f := ct.store_flags(&c.store, con)
	if (f & (ct.TYPE_FLAGS_STRING_LIKE | ct.TYPE_FLAGS_NUMBER_LIKE | ct.TYPE_FLAGS_BIGINT_LIKE |
		ct.TYPE_FLAGS_BOOLEAN_LIKE | ct.TYPE_FLAGS_ES_SYMBOL_LIKE | ct.TYPE_FLAGS_UNIT)) != {} {
		return true
	}
	if ct.store_kind(&c.store, con) == .Index {
		return true
	}
	if ct.store_kind(&c.store, con) == .Union {
		if u := ct.store_union(&c.store, con); u != nil {
			for m in u.types {
				if _constraint_prefers_literal(c, m) {
					return true
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
_param_prefers_literal_ctx :: proc(
	c: ^Checker,
	pt: ct.Type_Id,
	tparams: []ct.Type_Id,
	prefer_lit: []bool,
) -> bool {
	for tp, i in tparams {
		if prefer_lit[i] {
			if pt == tp {
				return true
			}
			if elem, _, is_arr := get_array_element_type(c, pt); is_arr && elem == tp {
				return true
			}
		}
	}
	return false
}

@(private = "file", require_results)
_is_no_infer_type :: proc "contextless" (c: ^Checker, id: ct.Type_Id) -> bool {
	if ct.store_kind(&c.store, id) != .Substitution {
		return false
	}
	sub := ct.store_substitution(&c.store, id)
	return sub != nil && sub.is_no_infer
}

@(private = "file")
_collect_type_inference_v2 :: proc(
	c: ^Checker,
	tparams: []ct.Type_Id,
	prefer_lit: []bool,
	inferred: []ct.Type_Id,
	source, target: ct.Type_Id,
	depth: int,
) {
	if depth >= 10 || source == ct.TYPE_NONE || target == ct.TYPE_NONE {
		return
	}
	// Respect `NoInfer<T>`: never infer type parameters from inside `NoInfer<...>`!
	if _is_no_infer_type(c, target) {
		return
	}

	// Direct match on type parameter T.
	for tp, i in tparams {
		if target == tp {
			cand := ct.get_regular_type(&c.store, source) if prefer_lit[i] else widen_fresh_type(c, source)
			if inferred[i] == ct.TYPE_NONE {
				inferred[i] = cand
			} else if inferred[i] != cand {
				inferred[i], _ = ct.make_union2(&c.store, inferred[i], cand)
			}
			return
		}
	}

	// Array<S> vs Array<T> (and Tuple vs Array<T>).
	s_el, _, s_arr := get_array_element_type(c, source)
	t_el, _, t_arr := get_array_element_type(c, target)
	if s_arr && t_arr {
		_collect_type_inference_v2(c, tparams, prefer_lit, inferred, s_el, t_el, depth + 1)
		return
	}
	if ct.store_kind(&c.store, source) == .Tuple && t_arr {
		_collect_type_inference_v2(c, tparams, prefer_lit, inferred, _tuple_element_union(c, source), t_el, depth + 1)
		return
	}

	// Tuple vs Tuple.
	if ct.store_kind(&c.store, source) == .Tuple && ct.store_kind(&c.store, target) == .Tuple {
		st := ct.store_tuple(&c.store, source)
		tt := ct.store_tuple(&c.store, target)
		if st != nil && tt != nil {
			n := min(len(st.elem_types), len(tt.elem_types))
			for i in 0 ..< n {
				se := ct.store_tuple(&c.store, source).elem_types[i]
				te := ct.store_tuple(&c.store, target).elem_types[i]
				_collect_type_inference_v2(c, tparams, prefer_lit, inferred, se, te, depth + 1)
			}
		}
		return
	}

	// Union target (e.g. `T | PromiseLike<T>` or `T | undefined`): infer against each member!
	if ct.store_kind(&c.store, target) == .Union {
		u := ct.store_union(&c.store, target)
		if u != nil {
			m_copy, err := make([]ct.Type_Id, len(u.types), c.heap_alloc)
			if err == nil {
				defer delete(m_copy, c.heap_alloc)
				copy(m_copy, u.types)
				for m in m_copy {
					_collect_type_inference_v2(c, tparams, prefer_lit, inferred, source, m, depth + 1)
				}
			}
		}
		return
	}

	sh := ct.store_header(&c.store, source)
	th := ct.store_header(&c.store, target)
	if sh == nil || th == nil {
		return
	}

	if sh.kind == .Object && th.kind == .Object {
		sobj := ct.store_object(&c.store, source)
		tobj := ct.store_object(&c.store, target)
		if sobj == nil || tobj == nil {
			return
		}
		// Generic Type_Reference Foo<S...> vs Foo<T...>.
		if len(sobj.type_args) > 0 && len(sobj.type_args) == len(tobj.type_args) &&
			sobj.target != ct.TYPE_NONE && sobj.target == tobj.target {
			s_args, e1 := make([]ct.Type_Id, len(sobj.type_args), c.heap_alloc)
			t_args, e2 := make([]ct.Type_Id, len(tobj.type_args), c.heap_alloc)
			if e1 == nil && e2 == nil {
				copy(s_args, sobj.type_args)
				copy(t_args, tobj.type_args)
				for i in 0 ..< len(s_args) {
					_collect_type_inference_v2(c, tparams, prefer_lit, inferred, s_args[i], t_args[i], depth + 1)
				}
			}
			delete(s_args, c.heap_alloc)
			delete(t_args, c.heap_alloc)
			return
		}

		// Function return type & type-predicate inference (`() => R` / `(x) => x is S`).
		if len(sobj.call_sigs) > 0 && len(tobj.call_sigs) > 0 {
			ssig := ct.store_signature(&c.store, sobj.call_sigs[0])
			tsig := ct.store_signature(&c.store, tobj.call_sigs[0])
			if ssig != nil && tsig != nil {
				s_ret := ssig.return_type
				t_ret := tsig.return_type
				s_pred := ssig.predicate
				t_pred := tsig.predicate
				if t_pred.kind != .None && s_pred.kind != .None &&
					t_pred.type_id != ct.TYPE_NONE && s_pred.type_id != ct.TYPE_NONE {
					_collect_type_inference_v2(c, tparams, prefer_lit, inferred, s_pred.type_id, t_pred.type_id, depth + 1)
				}
				_collect_type_inference_v2(c, tparams, prefer_lit, inferred, s_ret, t_ret, depth + 1)
			}
		}

		// Structural object property inference.
		ensure_object_members_resolved(c, source)
		ensure_object_members_resolved(c, target)
		t_prop_count := len(ct.store_object(&c.store, target).props)
		for i in 0 ..< t_prop_count {
			tp_prop := ct.store_object(&c.store, target).props[i]
			if sp_prop, ok := get_property_of_type(c, source, tp_prop.name); ok {
				_collect_type_inference_v2(c, tparams, prefer_lit, inferred, sp_prop.type_id, tp_prop.type_id, depth + 1)
			}
		}
	}
}

@(private = "file", require_results)
_is_context_sensitive_expr :: proc "contextless" (expr: ast.Expr) -> bool {
	if expr == nil {
		return false
	}
	#partial switch e in expr {
	case ^ast.Paren_Expr:
		return e != nil && _is_context_sensitive_expr(e.expression)
	case ^ast.Arrow_Function_Expr:
		if e != nil && e.params != nil {
			for p in e.params.items {
				if p != nil && p.type_annotation == nil {
					return true
				}
			}
		}
		return e != nil && e.return_type == nil
	case ^ast.Function_Node:
		if e != nil && e.params != nil {
			for p in e.params.items {
				if p != nil && p.type_annotation == nil {
					return true
				}
			}
		}
		return e != nil && e.return_type == nil
	case ^ast.Object_Expr:
		if e != nil {
			for pk in e.properties {
				switch prop in pk {
				case ^ast.Object_Property:
					if prop != nil && _is_context_sensitive_expr(prop.value) {
						return true
					}
				case ^ast.Object_Method_Property:
					if prop != nil && prop.value != nil && _is_context_sensitive_expr(prop.value) {
						return true
					}
				case ^ast.Spread_Element:
				}
			}
		}
	case ^ast.Array_Expr:
		if e != nil {
			for el in e.elements {
				if sub, ok := el.(ast.Expr); ok && _is_context_sensitive_expr(sub) {
					return true
				}
			}
		}
	}
	return false
}

// Clear cached `node_types` entries inside context-sensitive arguments when an overload
// candidate fails and is rolled back, preventing stale callback parameter types from leaking!
@(private = "file")
_invalidate_context_sensitive_arg_caches :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	args: []ast.Argument,
) {
	if file_id == binder.FILE_ID_NONE || int(file_id) >= len(c.node_types) {
		return
	}
	nt := c.node_types[file_id]
	if len(nt) == 0 {
		return
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil {
		return
	}
	for arg in args {
		expr, is_expr := arg.(ast.Expr)
		if !is_expr || expr == nil || !_is_context_sensitive_expr(expr) {
			continue
		}
		// Every descendant AST node of `expr` lies strictly within `expr`'s byte span!
		arg_span := ast.expr_span(expr)
		if arg_span.end <= arg_span.start {
			continue
		}
		for node, idx in f.nodes {
			if idx >= len(nt) || nt[idx] == ct.TYPE_NONE {
				continue
			}
			nsp := ast.node_span(node)
			if nsp.start >= arg_span.start && nsp.end <= arg_span.end {
				nt[idx] = ct.TYPE_NONE
			}
		}
	}
}

// =============================================================================
// Discriminated Union Contextual Narrowing for Object Literals
// =============================================================================

// When an object literal is contextually typed by a discriminated union
// (e.g. `type Action = { kind: "a"; handler: (x: number) => void } | { kind: "b"; handler: (y: string) => void }`),
// narrow the contextual union using any literal discriminant fields written in the object literal
// BEFORE checking callbacks and remaining properties!
@(require_results)
narrow_contextual_object_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Object_Expr,
	contextual: ct.Type_Id,
) -> ct.Type_Id {
	if c == nil || e == nil || contextual == ct.TYPE_NONE {
		return contextual
	}
	if ct.store_kind(&c.store, contextual) != .Union {
		return contextual
	}
	u := ct.store_union(&c.store, contextual)
	if u == nil || len(u.types) < 2 {
		return contextual
	}

	Disc_Entry :: struct {
		key: str.Atom,
		val: ct.Type_Id,
	}

	// Pre-scan pure literal properties in `e.properties` (zero side effects, no recursive callback checks).
	discs, d_err := make([dynamic]Disc_Entry, 0, 4, c.heap_alloc)
	if d_err != nil {
		return contextual
	}
	defer delete(discs)

	for pk in e.properties {
		op, is_op := pk.(^ast.Object_Property)
		if !is_op || op == nil || (.Computed in op.flags) {
			continue
		}
		lit_t, is_lit := _try_eval_pure_literal_expr(c, op.value)
		if !is_lit {
			continue
		}
		key_atom, key_ok := _property_key_atom(c, file_id, op.key, false)
		if !key_ok || key_atom == str.ATOM_NONE {
			continue
		}
		_, _ = append(&discs, Disc_Entry{key = key_atom, val = lit_t})
	}

	if len(discs) == 0 {
		return contextual
	}

	// Snapshot union members because `get_property_of_type` may grow store arrays.
	members, m_err := make([]ct.Type_Id, len(u.types), c.heap_alloc)
	if m_err != nil {
		return contextual
	}
	defer delete(members, c.heap_alloc)
	copy(members, u.types)

	surviving, s_err := make([dynamic]ct.Type_Id, 0, len(members), c.heap_alloc)
	if s_err != nil {
		return contextual
	}
	defer delete(surviving)

	for m in members {
		mf := ct.store_flags(&c.store, m)
		if (mf & ct.Type_Flags{.Any, .Unknown, .Error_Flag}) != {} {
			_, _ = append(&surviving, m)
			continue
		}
		matches_all := true
		for d in discs {
			prop, found := get_property_of_type(c, m, d.key)
			if !found {
				if idx_v, has_idx := get_index_value_of_type(c, m, ct.TYPE_STRING); has_idx {
					if !is_type_assignable_to(c, d.val, idx_v) {
						matches_all = false
						break
					}
					continue
				}
				matches_all = false
				break
			}
			if !is_type_assignable_to(c, d.val, prop.type_id) {
				matches_all = false
				break
			}
		}
		if matches_all {
			_, _ = append(&surviving, m)
		}
	}

	if len(surviving) == 0 || len(surviving) == len(members) {
		return contextual
	}
	narrowed, _ := ct.make_union(&c.store, surviving[:])
	return narrowed
}

@(private = "file", require_results)
_try_eval_pure_literal_expr :: proc(c: ^Checker, expr: ast.Expr) -> (ct.Type_Id, bool) {
	inner := ast.expr_without_parens(expr)
	if inner == nil {
		return ct.TYPE_NONE, false
	}
	#partial switch e in inner {
	case ^ast.String_Literal:
		if e != nil {
			raw := string(e.value)
			atom := intern_str(c, raw)
			lit, _ := ct.make_string_literal(&c.store, atom, raw)
			return lit, true
		}
	case ^ast.Numeric_Literal:
		if e != nil {
			lit, _ := ct.make_number_literal(&c.store, e.value)
			return lit, true
		}
	case ^ast.Boolean_Literal:
		if e != nil {
			return (ct.TYPE_TRUE if e.value else ct.TYPE_FALSE), true
		}
	case ^ast.Null_Literal:
		return ct.TYPE_NULL, true
	case ^ast.Ident_Ref:
		if e != nil && e.name == "undefined" {
			return ct.TYPE_UNDEFINED, true
		}
	case ^ast.Unary_Expr:
		if e != nil && e.op == .Unary_Negation {
			if nl, ok := ast.expr_without_parens(e.argument).(^ast.Numeric_Literal); ok && nl != nil {
				lit, _ := ct.make_number_literal(&c.store, -nl.value)
				return lit, true
			}
		}
	}
	return ct.TYPE_NONE, false
}
