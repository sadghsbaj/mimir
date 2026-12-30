#+vet explicit-allocators
package checker

import "core:mem"
import "mimir:ast"
import "mimir:diag"
import sp "mimir:span"
import "mimir:str"
import "mimir:syntax"
import binder "mimir_check:binder"
import ct "mimir_check:types"

// =============================================================================
// Overload Candidate Ordering (Literal / Specialized Signatures First)
// =============================================================================

// Reorder overload candidates matching `tsgo`'s `reorderCandidates` (`checker.go:9047-9096`):
//   1. When multiple signatures belong to the same function symbol across different declaration
//      containers/files (e.g. `lib.dom.d.ts` + `@types/node/timers.d.ts` `setTimeout`), splice
//      each later container's group at `cutoff_index` (ahead of earlier containers) while
//      preserving declaration order within each container.
//   2. Always hoist specialized signatures (syntactic literal parameter types) to the front
//      (`specialized_index`), advancing `cutoff_index` so non-specialized signatures never
//      precede specialized ones (TS GH#1133).
//   3. Non-function signatures (interface/class methods, call/construct signatures, synthetic
//      signatures) already arrive in final declaration-merge order from `symbols_members.odin`
//      and preserve their relative order after `cutoff_index`.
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

	last_sym := binder.SYMBOL_ID_NONE
	last_parent := binder.NODE_REF_NONE
	index := 0
	cutoff_index := 0
	specialized_index := -1
	out_len := 0

	for sid in sigs {
		sym, parent := _sig_function_decl_group(c, sid)
		if sym != binder.SYMBOL_ID_NONE && (out_len == 0 || sym == last_sym) {
			if last_parent != binder.NODE_REF_NONE && parent == last_parent {
				index += 1
			} else {
				last_parent = parent
				index = cutoff_index
			}
		} else {
			// Different symbol or non-function signature: advance `cutoff_index` so
			// subsequent reorderings cannot move past already-placed signatures.
			index = out_len
			cutoff_index = out_len
			last_parent = parent
		}
		last_sym = sym

		splice_index: int
		if _is_specialized_signature(c, sid) {
			specialized_index += 1
			splice_index = specialized_index
			cutoff_index += 1
		} else {
			splice_index = index
		}

		if splice_index < out_len {
			copy(out[splice_index + 1 : out_len + 1], out[splice_index : out_len])
		}
		out[splice_index] = sid
		out_len += 1
	}
	return out
}

@(private = "file", require_results)
_sig_function_decl_group :: proc(c: ^Checker, sig_id: ct.Sig_Id) -> (sym: binder.Symbol_Id, parent: binder.Node_Ref) {
	if c == nil || c.pb == nil {
		return binder.SYMBOL_ID_NONE, binder.NODE_REF_NONE
	}
	decl := binder.NODE_REF_NONE
	cur_id := sig_id
	for _ in 0 ..< 4 {
		sig := ct.store_signature(&c.store, cur_id)
		if sig == nil {
			break
		}
		if sig.decl != binder.NODE_REF_NONE {
			decl = sig.decl
			break
		}
		if sig.target == ct.SIG_ID_NONE || sig.target == cur_id {
			break
		}
		cur_id = sig.target
	}
	if decl == binder.NODE_REF_NONE || decl.node == syntax.NODE_ID_NONE {
		return binder.SYMBOL_ID_NONE, binder.NODE_REF_NONE
	}
	f := binder.get_file(c.pb, decl.file)
	if f == nil || int(decl.node) >= len(f.nodes) {
		return binder.SYMBOL_ID_NONE, binder.NODE_REF_NONE
	}
	fn, is_fn := f.nodes[decl.node].(^ast.Function_Node)
	if !is_fn || fn == nil {
		return binder.SYMBOL_ID_NONE, binder.NODE_REF_NONE
	}
	raw_sym := f.node_symbol[decl.node] if int(decl.node) < len(f.node_symbol) else binder.SYMBOL_ID_NONE
	if raw_sym == binder.SYMBOL_ID_NONE {
		return binder.SYMBOL_ID_NONE, binder.NODE_REF_NONE
	}
	can_sym := binder.get_canonical_symbol(c.pb, raw_sym)
	p := f.parents[decl.node] if int(decl.node) < len(f.parents) else syntax.NODE_ID_NONE
	// Unwrap `export declare function` / `export function` wrapper so sibling exported
	// overloads in the same file/namespace share the same parent container.
	if p != syntax.NODE_ID_NONE && int(p) < len(f.nodes) {
		if _, is_exp := f.nodes[p].(^ast.Export_Declaration); is_exp && int(p) < len(f.parents) {
			p = f.parents[p]
		}
	}
	return can_sym, binder.Node_Ref{file = decl.file, node = p}
}

@(private = "file", require_results)
_is_specialized_signature :: proc(c: ^Checker, sig_id: ct.Sig_Id) -> bool {
	// Syntactic-only `SignatureFlagsHasLiteralTypes` matching `tsgo` (`checker.go:19983`):
	// a signature is specialized iff at least one parameter's declared type annotation
	// is syntactically a `Ts_Literal_Type` (not a union, type alias, or semantic literal).
	// Fast O(1) cached field check on `ct.Signature.literal_param_state`!
	first_sig := ct.store_signature(&c.store, sig_id)
	if first_sig == nil {
		return false
	}
	if first_sig.literal_param_state != .Unknown {
		return first_sig.literal_param_state == .True
	}

	cur_id := sig_id
	decl := binder.NODE_REF_NONE
	for _ in 0 ..< 4 {
		sig := ct.store_signature(&c.store, cur_id)
		if sig == nil {
			first_sig.literal_param_state = .False
			return false
		}
		if sig.literal_param_state != .Unknown {
			first_sig.literal_param_state = sig.literal_param_state
			return sig.literal_param_state == .True
		}
		if sig.decl != binder.NODE_REF_NONE {
			decl = sig.decl
			break
		}
		if sig.target == ct.SIG_ID_NONE || sig.target == cur_id {
			break
		}
		cur_id = sig.target
	}

	result := false
	if decl != binder.NODE_REF_NONE && c.pb != nil {
		f := binder.get_file(c.pb, decl.file)
		if f != nil && decl.node != syntax.NODE_ID_NONE && int(decl.node) < len(f.nodes) {
			formal_params: ^ast.Formal_Parameters = nil
			#partial switch d in f.nodes[decl.node] {
			case ^ast.Ts_Function_Type:
				if d != nil {
					formal_params = d.params
				}
			case ^ast.Ts_Constructor_Type:
				if d != nil {
					formal_params = d.params
				}
			case ^ast.Ts_Call_Signature_Declaration:
				if d != nil {
					formal_params = d.params
				}
			case ^ast.Ts_Construct_Signature_Declaration:
				if d != nil {
					formal_params = d.params
				}
			case ^ast.Ts_Method_Signature:
				if d != nil {
					formal_params = d.params
				}
			case ^ast.Function_Node:
				if d != nil {
					formal_params = d.params
				}
			case ^ast.Method_Definition:
				if d != nil && d.value != nil {
					formal_params = d.value.params
				}
			case ^ast.Arrow_Function_Expr:
				if d != nil {
					formal_params = d.params
				}
			}
			if formal_params != nil {
				for &p in formal_params.items {
					if p.type_annotation != nil {
						if _, is_lit := p.type_annotation.(^ast.Ts_Literal_Type); is_lit {
							result = true
							break
						}
					}
				}
			}
		}
	}

	state: ct.Literal_Param_State = .True if result else .False
	first_sig.literal_param_state = state
	if cur_id != sig_id {
		if origin_sig := ct.store_signature(&c.store, cur_id); origin_sig != nil && origin_sig.literal_param_state == .Unknown {
			origin_sig.literal_param_state = state
		}
	}
	return result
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
	synth_first_arg_type: ct.Type_Id = ct.TYPE_NONE,
	this_arg_type: ct.Type_Id = ct.TYPE_NONE,
	check_this_in_overload: bool = true,
) -> ct.Type_Id {
	if c == nil || len(sigs) == 0 || c.oom || c.file_aborted || c.store.budget_exceeded {
		return ct.TYPE_ERROR
	}
	// When a class declares constructor overload signatures alongside a constructor
	// implementation body (`constructor(a); constructor(b); constructor(...args: any[]) {}`),
	// TypeScript excludes the implementation signature from external overload resolution.
	eff_sigs := sigs
	ctor_filtered_stack: [8]ct.Sig_Id = ---
	ctor_filtered_heap: []ct.Sig_Id = nil
	defer if ctor_filtered_heap != nil {
		delete(ctor_filtered_heap, c.heap_alloc)
	}
	if is_construct && len(sigs) > 1 && c.pb != nil {
		has_bodyless_ctor := false
		has_body_ctor := false
		for sid in sigs {
			s := ct.store_signature(&c.store, sid)
			if s == nil || s.decl == binder.NODE_REF_NONE {
				continue
			}
			f := binder.get_file(c.pb, s.decl.file)
			if f == nil || int(s.decl.node) >= len(f.nodes) {
				continue
			}
			if md, is_md := f.nodes[s.decl.node].(^ast.Method_Definition); is_md && md != nil && md.kind == .Constructor && md.value != nil {
				if md.value.body == nil {
					has_bodyless_ctor = true
				} else {
					has_body_ctor = true
				}
			}
		}
		if has_bodyless_ctor && has_body_ctor {
			buf: []ct.Sig_Id
			if len(sigs) <= len(ctor_filtered_stack) {
				buf = ctor_filtered_stack[:len(sigs)]
			} else {
				if hb, herr := make([]ct.Sig_Id, len(sigs), c.heap_alloc); herr == nil {
					ctor_filtered_heap = hb
					buf = hb
				}
			}
			if len(buf) == len(sigs) {
				out_n := 0
				for sid in sigs {
					skip_impl := false
					if s := ct.store_signature(&c.store, sid); s != nil && s.decl != binder.NODE_REF_NONE {
						if f := binder.get_file(c.pb, s.decl.file); f != nil && int(s.decl.node) < len(f.nodes) {
							if md, is_md := f.nodes[s.decl.node].(^ast.Method_Definition); is_md && md != nil && md.kind == .Constructor && md.value != nil && md.value.body != nil {
								skip_impl = true
							}
						}
					}
					if !skip_impl {
						buf[out_n] = sid
						out_n += 1
					}
				}
				if out_n > 0 {
					eff_sigs = buf[:out_n]
				}
			}
		}
	}

	first_sig := eff_sigs[0]
	// Capture outer contextual return type BEFORE checking any call arguments!
	call_ctx := c.contextual_type
	if len(eff_sigs) == 1 {
		ret, _, _ := _check_signature_call(
			c,
			file_id,
			call_span,
			eff_sigs[0],
			ta_node,
			args,
			call_ctx,
			is_construct,
			.Assignable,
			true,
			synth_first_arg_type,
			this_arg_type,
			check_this_in_overload,
		)
		return ret
	}

	c.overload_probe_depth += 1
	defer c.overload_probe_depth -= 1

	ordered := reorder_overload_candidates(c, eff_sigs, c.heap_alloc)
	defer delete(ordered, c.heap_alloc)

	phases := [2]Relation_Kind{.Subtype, .Assignable}
	checkpoint := len(c.diags.items) if c.diags != nil else 0

	for phase_kind in phases {
		for sid in ordered {
			c.stmt_overload_probes += 1
			c.file_overload_probes += 1
			if c.file_overload_probes > FILE_OVERLOAD_PROBE_BUDGET {
				if c.diags != nil {
					diag.bag_rewind(c.diags, checkpoint)
				}
				_abort_file_complexity(c, call_span, "file_overload_probe_limit")
				return ct.TYPE_ERROR
			}
			if c.stmt_overload_probes > STMT_OVERLOAD_PROBE_BUDGET || c.oom || c.file_aborted || c.store.budget_exceeded {
				if c.diags != nil {
					diag.bag_rewind(c.diags, checkpoint)
				}
				_emit_complexity_limit_once(c, call_span, "overload_probe_limit")
				return ct.TYPE_ERROR
			}
			ret, matched, touched_args := _check_signature_call(
				c,
				file_id,
				call_span,
				sid,
				ta_node,
				args,
				call_ctx,
				is_construct,
				phase_kind,
				false,
				synth_first_arg_type,
				this_arg_type,
				check_this_in_overload,
			)
			// Match `tsgo` (`chooseOverload`): overload selection is determined solely by
			// signature/argument applicability, NEVER by inner diagnostics emitted inside
			// callback bodies (preserving real errors and `@ts-expect-error` assertions!).
			if matched {
				return ret
			}
			// Only rewind diagnostics and invalidate contextual argument caches when this candidate
			// actually evaluated arguments (pruned arity/literal mismatches never touch args!).
			// Any expression that emitted diagnostics is already left uncached by `check_expr`,
			// so we never wipe non-context-sensitive nested `Call_Expr` subtrees (O(2^D) prevention).
			if touched_args {
				if c.diags != nil {
					diag.bag_rewind(c.diags, checkpoint)
				}
				_invalidate_contextual_arg_caches(c, file_id, args)
			}
			if c.oom || c.file_aborted || c.store.budget_exceeded || c.stmt_overload_probes > STMT_OVERLOAD_PROBE_BUDGET {
				if c.diags != nil {
					diag.bag_rewind(c.diags, checkpoint)
				}
				_emit_complexity_limit_once(c, call_span, "overload_probe_limit")
				return ct.TYPE_ERROR
			}
		}
	}

	// No overload matched in Phase 1 or Phase 2: instantiate the best fallback candidate so
	// its return type never leaks raw uninstantiated type parameters downstream, check
	// arguments once for inner errors, and emit `no_overload_matches`.
	return _resolve_failed_overload_fallback(
		c,
		file_id,
		call_span,
		ordered,
		first_sig,
		ta_node,
		args,
		call_ctx,
		is_construct,
		synth_first_arg_type,
		this_arg_type,
	)
}

@(private = "file", require_results)
_resolve_failed_overload_fallback :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	call_span: sp.Span,
	ordered: []ct.Sig_Id,
	first_sig: ct.Sig_Id,
	ta_node: ^ast.Ts_Type_Parameter_Instantiation,
	args: []ast.Argument,
	call_ctx: ct.Type_Id,
	is_construct: bool,
	synth_first_arg_type: ct.Type_Id,
	this_arg_type: ct.Type_Id = ct.TYPE_NONE,
) -> ct.Type_Id {
	has_synth_first := synth_first_arg_type != ct.TYPE_NONE
	arg_offset := 1 if has_synth_first else 0
	arg_count := len(args) + arg_offset
	has_spread := false
	for a in args {
		if _, is_sp := a.(^ast.Spread_Element); is_sp {
			has_spread = true
			break
		}
	}

	// Prefer candidates whose type-parameter arity matches explicit type arguments (when provided)
	// before falling back to value-arity-only candidates (and finally `first_sig`).
	fallback_sid := first_sig
	found_fallback := false
	ta_count := len(ta_node.params) if ta_node != nil else 0
	if ta_count > 0 {
		// Pass 1: matching type-parameter arity AND value arity (when no spread).
		if !has_spread {
			for sid in ordered {
				if s := ct.store_signature(&c.store, sid); s != nil {
					if _sig_matches_type_arg_arity(c, s.type_params, ta_count) {
						sig_copy := s^
						emin, emax, eunb := _sig_call_effective_arity(c, &sig_copy)
						if arg_count >= emin && (eunb || arg_count <= emax) {
							fallback_sid = sid
							found_fallback = true
							break
						}
					}
				}
			}
		}
		// Pass 2: matching type-parameter arity.
		if !found_fallback {
			for sid in ordered {
				if s := ct.store_signature(&c.store, sid); s != nil {
					if _sig_matches_type_arg_arity(c, s.type_params, ta_count) {
						fallback_sid = sid
						found_fallback = true
						break
					}
				}
			}
		}
	}
	if !found_fallback && !has_spread {
		for sid in ordered {
			if s := ct.store_signature(&c.store, sid); s != nil {
				sig_copy := s^
				emin, emax, eunb := _sig_call_effective_arity(c, &sig_copy)
				if arg_count >= emin && (eunb || arg_count <= emax) {
					fallback_sid = sid
					break
				}
			}
		}
	}

	inst_sid := fallback_sid
	orig_has_tparams := false
	if fsig_ptr := ct.store_signature(&c.store, fallback_sid); fsig_ptr != nil && len(fsig_ptr.type_params) > 0 {
		orig_has_tparams = true
		fsig := fsig_ptr^
		tp_stack: [8]ct.Type_Id = ---
		tparams, tp_heap := _stack_or_heap_copy(fsig.type_params, tp_stack[:], c.heap_alloc)
		defer if tp_heap {
			delete(tparams, c.heap_alloc)
		}
		if len(tparams) == len(fsig.type_params) {
			if ta_node != nil && len(ta_node.params) > 0 {
				targs, ta_err := make([]ct.Type_Id, len(tparams), c.heap_alloc)
				if ta_err == nil {
					defer delete(targs, c.heap_alloc)
					for i in 0 ..< len(tparams) {
						if i < len(ta_node.params) {
							targs[i] = get_type_from_type_node(c, file_id, ta_node.params[i])
						} else if tpd := ct.store_type_param(&c.store, tparams[i]); tpd != nil && tpd.default_type != ct.TYPE_NONE {
							targs[i] = tpd.default_type
						} else if con := get_type_param_constraint(c, tparams[i]); con != ct.TYPE_NONE {
							targs[i] = con
						} else {
							targs[i] = ct.TYPE_UNKNOWN
						}
					}
					mapper, _ := ct.make_array_mapper(&c.store, tparams, targs)
					inst_sid = instantiate_signature(c, fallback_sid, mapper, true)
				}
			} else {
				inferred, inf_ok := infer_call_type_arguments(c, file_id, fallback_sid, tparams, &fsig, args, call_ctx, false, synth_first_arg_type, this_arg_type, call_span)
				defer delete(inferred, c.heap_alloc)
				if inf_ok && len(inferred) == len(tparams) {
					mapper, _ := ct.make_array_mapper(&c.store, tparams, inferred)
					inst_sid = instantiate_signature(c, fallback_sid, mapper, true)
				}
				_invalidate_contextual_arg_caches(c, file_id, args)
			}
		}
	}

	inst_sig: ct.Signature
	has_inst_sig := false
	if s := ct.store_signature(&c.store, inst_sid); s != nil {
		inst_sig = s^
		has_inst_sig = true
	}

	// Check arguments once for inner errors (providing fallback param context to context-sensitive args
	// so callbacks do not cascade spurious `implicit_any_param` diagnostics).
	first_unbounded_spread_span: sp.Span
	has_unbounded_spread_arg := false
	param_idx := arg_offset
	for arg in args {
		if a, is_spread := arg.(^ast.Spread_Element); is_spread {
			if a != nil {
				st := check_expr(c, file_id, a.argument)
				if !has_unbounded_spread_arg && _is_unbounded_spread_type(c, st) {
					first_unbounded_spread_span = a.span
					has_unbounded_spread_arg = true
				}
			}
		} else if a, is_expr := ast.argument_as_expr(arg); is_expr {
			arg_ctx := ct.TYPE_NONE
			if has_inst_sig && _is_context_sensitive_expr(a) {
				if pt, ok := _sig_param_type_at(c, &inst_sig, param_idx); ok {
					arg_ctx = pt
				}
			}
			_ = check_expr(c, file_id, a, arg_ctx)
			param_idx += 1
		}
	}

	// Pool R3: When an overloaded call fails and ALL overloads lack an unbounded rest parameter
	// while the call contains a non-tuple unbounded spread argument (`...arr`), report TS2556
	// (`spread_not_tuple_or_rest`) on the spread argument's span so `// @ts-expect-error` right
	// above `...arr` is consumed cleanly (matching `tsgo`).
	all_lack_rest := has_unbounded_spread_arg
	if all_lack_rest {
		for sid in ordered {
			if s_ptr := ct.store_signature(&c.store, sid); s_ptr != nil {
				s_copy := s_ptr^
				_, _, eunb := _sig_call_effective_arity(c, &s_copy)
				if eunb {
					all_lack_rest = false
					break
				}
			}
		}
	}
	if all_lack_rest {
		emit_diag(c, file_id, first_unbounded_spread_span, diag.DIAG_T_ARG_COUNT_MISMATCH, "spread_not_tuple_or_rest")
	} else {
		err_span := call_span
		if !has_spread && len(args) > 0 {
			err_span = _find_common_failing_overload_arg_span(c, file_id, call_span, ordered, ta_count, args, arg_offset)
		}
		emit_diag(c, file_id, err_span, diag.DIAG_T_NO_OVERLOAD_MATCHES, "no_overload_matches")
	}
	if !has_inst_sig {
		return ct.TYPE_ERROR
	}
	ret_t := inst_sig.return_type
	if orig_has_tparams && inst_sig.mapper != ct.MAPPER_ID_NONE {
		ret_t = _rebind_returned_callable_tparams(c, ret_t, inst_sig.mapper)
	}
	if is_construct && orig_has_tparams && ct.store_kind(&c.store, ret_t) == .Object {
		rh := ct.store_header(&c.store, ret_t)
		if rh != nil && (.Class in rh.object_flags) && (.Reference not_in rh.object_flags) {
			ro := ct.store_object(&c.store, ret_t)
			ro_tparams := ct.object_type_params(&c.store, ro)
			if ro != nil && len(ro_tparams) > 0 && inst_sig.mapper != ct.MAPPER_ID_NONE {
				inst_args, ia_err := make([]ct.Type_Id, len(ro_tparams), c.heap_alloc)
				if ia_err == nil {
					defer delete(inst_args, c.heap_alloc)
					for tp, i in ro_tparams {
						inst_args[i] = instantiate_type(c, tp, inst_sig.mapper)
					}
					ret_t, _ = ct.make_type_reference(&c.store, ret_t, inst_args)
				}
			}
		}
	}
	return ret_t
}

@(private = "file", require_results)
_is_unbounded_spread_type :: proc(c: ^Checker, st: ct.Type_Id) -> bool {
	if st == ct.TYPE_NONE || st == ct.TYPE_ANY || st == ct.TYPE_ERROR || st == ct.TYPE_NEVER {
		return false
	}
	if ct.store_kind(&c.store, st) == .Tuple {
		tup := ct.store_tuple(&c.store, st)
		return tup != nil && ((.Rest in tup.combined_flags) || (.Variadic in tup.combined_flags))
	}
	return true
}

@(private = "file", require_results)
_sig_matches_type_arg_arity :: proc(c: ^Checker, tparams: []ct.Type_Id, provided: int) -> bool {
	if provided > len(tparams) {
		return false
	}
	min_required := 0
	for tp_id in tparams {
		tp := ct.store_type_param(&c.store, tp_id)
		if tp == nil || (tp.default_type == ct.TYPE_NONE && !tp.has_default) {
			min_required += 1
		}
	}
	return provided >= min_required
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
	call_ctx: ct.Type_Id,
	is_construct: bool,
	rel_kind: Relation_Kind,
	report: bool,
	synth_first_arg_type: ct.Type_Id = ct.TYPE_NONE,
	this_arg_type: ct.Type_Id = ct.TYPE_NONE,
	check_this_in_overload: bool = true,
) -> (ret_type: ct.Type_Id, ok: bool, touched_args: bool) {
	sig_ptr := ct.store_signature(&c.store, sig_id_in)
	if sig_ptr == nil {
		return ct.TYPE_ERROR, false, false
	}
	orig_sig := sig_ptr^
	sig_id := sig_id_in
	sig := orig_sig

	has_synth_first := synth_first_arg_type != ct.TYPE_NONE
	arg_offset := 1 if has_synth_first else 0

	// 1. Quick argument count check BEFORE expensive generic instantiation (unless spread is present).
	has_spread := false
	for a in args {
		if _, is_sp := a.(^ast.Spread_Element); is_sp {
			has_spread = true
			break
		}
	}
	arg_count := len(args) + arg_offset
	eff_min, eff_max, eff_unbounded := _sig_call_effective_arity(c, &sig)
	if !has_spread {
		if arg_count < eff_min || (!eff_unbounded && arg_count > eff_max) {
			if report {
				for arg in args {
					_check_argument_expr(c, file_id, arg, ct.TYPE_NONE)
				}
				err_span := call_span
				if !eff_unbounded && arg_count > eff_max {
					excess_i := eff_max - arg_offset
					if excess_i >= 0 && excess_i < len(args) {
						err_span = ast.argument_span(args[excess_i])
					}
				}
				emit_diag(c, file_id, err_span, diag.DIAG_T_ARG_COUNT_MISMATCH, "arg_count_mismatch")
				return sig.return_type, false, true
			}
			return sig.return_type, false, false
		}
	}

	// 1b. Sound O(1) literal-discriminant rejection BEFORE generic instantiation / callback checking!
	// Strictly gated on `!report && !has_spread`, non-rest concrete unit / unit-union params,
	// and non-context-sensitive plain concrete unit literal arguments.
	if !report && !has_spread && _overload_literal_tag_mismatch(c, file_id, &sig, args, arg_offset) {
		return sig.return_type, false, false
	}

	// 2. Explicit or inferred generic type arguments.
	inst_targs_mapper := ct.MAPPER_ID_NONE
	if len(sig.type_params) > 0 {
		tp_stack: [8]ct.Type_Id = ---
		tparams, tp_heap := _stack_or_heap_copy(sig.type_params, tp_stack[:], c.heap_alloc)
		if len(tparams) != len(sig.type_params) {
			return ct.TYPE_ERROR, false, false
		}
		defer if tp_heap {
			delete(tparams, c.heap_alloc)
		}

		if ta_node != nil && len(ta_node.params) > 0 {
			ta_stack: [8]ct.Type_Id = ---
			targs, ta_heap, ta_ok := _resolve_and_check_type_args_buf(c, file_id, call_span, tparams, ta_node, ta_stack[:], report)
			defer if ta_heap {
				delete(targs, c.heap_alloc)
			}
			if !ta_ok {
				if !report {
					return ct.TYPE_ERROR, false, false
				}
			} else {
				mapper, _ := ct.make_array_mapper(&c.store, tparams, targs)
				inst_targs_mapper = mapper
				sig_id = instantiate_signature(c, sig_id_in, mapper, true)
				if inst_sig := ct.store_signature(&c.store, sig_id); inst_sig != nil {
					sig = inst_sig^
				} else {
					return ct.TYPE_ERROR, false, true
				}
			}
		} else {
			touched_args = true
			inferred, inf_ok := infer_call_type_arguments(c, file_id, sig_id_in, tparams, &sig, args, call_ctx, false, synth_first_arg_type, this_arg_type, call_span)
			defer delete(inferred, c.heap_alloc)
			if !inf_ok {
				if !report {
					return ct.TYPE_ERROR, false, true
				}
			} else {
				mapper, _ := ct.make_array_mapper(&c.store, tparams, inferred)
				inst_targs_mapper = mapper
				sig_id = instantiate_signature(c, sig_id_in, mapper, true)
				if inst_sig := ct.store_signature(&c.store, sig_id); inst_sig != nil {
					sig = inst_sig^
				} else {
					return ct.TYPE_ERROR, false, true
				}
				// Surgically clear speculative node_type cache entries ONLY inside contextualizable
				// argument shells (objects, arrays, functions, ternaries, etc.) — never wiping already-checked
				// non-context-sensitive inner `Call_Expr` / `Jsx_Element` subtrees (eliminates O(2^D) hang!).
				_invalidate_contextual_arg_caches(c, file_id, args)
			}
		}
	} else if ta_node != nil && len(ta_node.params) > 0 {
		if report {
			emit_diag(c, file_id, call_span, diag.DIAG_T_TYPE_ARG_COUNT, "type_not_generic", "0 type arguments", "")
		}
		return sig.return_type, false, false
	}

	// 2b. During multi-overload probing, reject candidates whose instantiated `this` parameter
	// is incompatible with the call receiver so `this`-overloaded methods select the right branch.
	if !report && check_this_in_overload && sig.this_param != ct.TYPE_NONE && this_arg_type != ct.TYPE_NONE {
		if !_is_receiver_compatible_with_this_param(c, this_arg_type, sig.this_param) {
			return sig.return_type, false, touched_args
		}
	}

	// Recompute effective arity after generic instantiation (e.g. `(...args: T)` -> `(...args: [string, number])`).
	eff_min, eff_max, eff_unbounded = _sig_call_effective_arity(c, &sig)
	leading_min := _sig_leading_min_before_rest(c, &sig)
	if !has_spread {
		if arg_count < eff_min || (!eff_unbounded && arg_count > eff_max) {
			if report {
				for arg in args {
					_check_argument_expr(c, file_id, arg, ct.TYPE_NONE)
				}
				err_span := call_span
				if !eff_unbounded && arg_count > eff_max {
					excess_i := eff_max - arg_offset
					if excess_i >= 0 && excess_i < len(args) {
						err_span = ast.argument_span(args[excess_i])
					}
				}
				emit_diag(c, file_id, err_span, diag.DIAG_T_ARG_COUNT_MISMATCH, "arg_count_mismatch")
				return sig.return_type, false, true
			}
			return sig.return_type, false, touched_args
		}
	}

	// Detect non-array rest parameter (union of tuples, generic type parameter, variadic tuple tail, etc.)
	// matching `tsgo` (`relater.go:1891-1914`, `checker.go:9370-9415`).
	non_arr_rest, non_arr_fixed := _get_non_array_rest_type(c, &sig)
	use_non_arr_rest := false
	fixed_arg_count := len(args)
	if non_arr_rest != ct.TYPE_NONE && non_arr_fixed >= arg_offset {
		cand_fixed := min(non_arr_fixed - arg_offset, len(args))
		spread_in_fixed := false
		for fi in 0 ..< cand_fixed {
			if _, is_sp := args[fi].(^ast.Spread_Element); is_sp {
				spread_in_fixed = true
				break
			}
		}
		if !spread_in_fixed {
			use_non_arr_rest = true
			fixed_arg_count = cand_fixed
		}
	}

	// 3. When probing overload candidates (`!report`), check non-context-sensitive arguments FIRST
	// so literal mismatches (e.g. `"click"` vs `"keydown"`) fail fast without probing callbacks!
	rest_checked_in_prepass := false
	if !report {
		param_idx := 0
		if has_synth_first {
			param_t, has_param := _sig_param_type_at(c, &sig, 0)
			if !has_param {
				if !eff_unbounded {
					return sig.return_type, false, touched_args
				}
			} else if !_arg_matches_param(c, synth_first_arg_type, param_t, rel_kind) {
				return sig.return_type, false, touched_args
			}
			param_idx = 1
		}
		has_unbounded_spread := false
		pre_args := args[:fixed_arg_count] if use_non_arr_rest else args
		for arg in pre_args {
			if a, is_spread := arg.(^ast.Spread_Element); is_spread {
				if a != nil {
					touched_args = true
					st := check_expr(c, file_id, a.argument)
					sp_ok, sp_unbounded := _check_spread_arg(
						c, file_id, call_span, a.span, st, &sig, leading_min, eff_unbounded, &param_idx, rel_kind, false, nil,
					)
					if sp_unbounded {
						has_unbounded_spread = true
					}
					if !sp_ok {
						return sig.return_type, false, true
					}
				}
			} else if a, is_expr := ast.argument_as_expr(arg); is_expr {
				param_t, has_param := _sig_param_type_at(c, &sig, param_idx)
				if !has_param {
					if !eff_unbounded {
						return sig.return_type, false, touched_args
					}
					param_t = ct.TYPE_NONE
				}
				if !_is_context_sensitive_expr(a) {
					touched_args = true
					pushed_ctx_alias := _try_push_ctx_alias_for_inst_param(c, file_id, a, &orig_sig, inst_targs_mapper, param_idx)
					arg_const := _sig_arg_is_const_context(c, &orig_sig, param_idx) && _is_valid_const_assertion_arg(a)
					save_const := c.in_const_context
					if arg_const {
						c.in_const_context = true
					}
					at := check_expr(c, file_id, a, param_t)
					c.in_const_context = save_const
					if pushed_ctx_alias {
						_ctx_alias_pop()
					}
					if has_param && !_arg_matches_param(c, at, param_t, rel_kind) {
						return sig.return_type, false, true
					}
				}
				param_idx += 1
			}
		}
		if use_non_arr_rest {
			rest_args := args[fixed_arg_count:]
			if !_rest_args_has_context_sensitive(rest_args) {
				touched_args = true
				spread_t, spread_ok := _get_spread_argument_type(
					c, file_id, call_span, rest_args, non_arr_rest, &orig_sig, non_arr_fixed, false,
				)
				if !spread_ok || !_arg_matches_param(c, spread_t, non_arr_rest, rel_kind) {
					return sig.return_type, false, true
				}
				rest_checked_in_prepass = true
			}
		} else if has_spread && !has_unbounded_spread {
			if param_idx < eff_min || (!eff_unbounded && param_idx > eff_max) {
				return sig.return_type, false, touched_args
			}
		}
	}

	// 4. Full argument checking with contextual parameter types.
	touched_args = true
	all_ok := true
	param_idx := 0
	has_unbounded_spread := false
	emitted_arity_err := false
	if has_synth_first {
		param_t, has_param := _sig_param_type_at(c, &sig, 0)
		if has_param {
			if report {
				if !check_type_assignable_to(c, synth_first_arg_type, param_t, file_id, call_span, diag.DIAG_T_ARG_NOT_ASSIGNABLE) {
					all_ok = false
				}
			} else if !_arg_matches_param(c, synth_first_arg_type, param_t, rel_kind) {
				all_ok = false
			}
		} else if !eff_unbounded {
			all_ok = false
			if report && !emitted_arity_err {
				emit_diag(c, file_id, call_span, diag.DIAG_T_ARG_COUNT_MISMATCH, "arg_count_mismatch")
				emitted_arity_err = true
			}
		}
		param_idx = 1
	}
	full_args := args[:fixed_arg_count] if use_non_arr_rest else args
	for arg in full_args {
		if a, is_spread := arg.(^ast.Spread_Element); is_spread {
			if a != nil {
				st := check_expr(c, file_id, a.argument)
				sp_ok, sp_unbounded := _check_spread_arg(
					c, file_id, call_span, a.span, st, &sig, leading_min, eff_unbounded, &param_idx, rel_kind, report && all_ok, &emitted_arity_err,
				)
				if sp_unbounded {
					has_unbounded_spread = true
				}
				if !sp_ok {
					all_ok = false
				}
			}
		} else if a, is_expr := ast.argument_as_expr(arg); is_expr {
			param_t, has_param := _sig_param_type_at(c, &sig, param_idx)
			if !has_param {
				param_t = ct.TYPE_NONE
			}
			if !report && !_is_context_sensitive_expr(a) {
				// Already checked in fast pre-pass above.
				param_idx += 1
				continue
			}
			pushed_ctx_alias := _try_push_ctx_alias_for_inst_param(c, file_id, a, &orig_sig, inst_targs_mapper, param_idx)
			arg_const := _sig_arg_is_const_context(c, &orig_sig, param_idx) && _is_valid_const_assertion_arg(a)
			save_const := c.in_const_context
			if arg_const {
				c.in_const_context = true
			}
			at := check_expr(c, file_id, a, param_t)
			c.in_const_context = save_const
			if pushed_ctx_alias {
				_ctx_alias_pop()
			}
			if has_param {
				if report && all_ok {
					if !_check_arg_assignable_with_elaboration(c, file_id, a, at, param_t) {
						all_ok = false
					}
				} else if !report && !_arg_matches_param(c, at, param_t, rel_kind) {
					all_ok = false
				}
			} else if !eff_unbounded {
				all_ok = false
				if report && !emitted_arity_err {
					emit_diag(c, file_id, call_span, diag.DIAG_T_ARG_COUNT_MISMATCH, "arg_count_mismatch")
					emitted_arity_err = true
				}
			}
			param_idx += 1
		}
	}

	if use_non_arr_rest {
		if report || !rest_checked_in_prepass {
			rest_args := args[fixed_arg_count:]
			spread_t, spread_ok := _get_spread_argument_type(
				c, file_id, call_span, rest_args, non_arr_rest, &orig_sig, non_arr_fixed, report,
			)
			if !spread_ok {
				all_ok = false
			} else if report && all_ok {
				err_span := call_span
				if len(rest_args) == 1 {
					err_span = ast.argument_span(rest_args[0])
				} else if len(rest_args) > 1 {
					first_sp := ast.argument_span(rest_args[0])
					last_sp := ast.argument_span(rest_args[len(rest_args) - 1])
					err_span = sp.Span{start = first_sp.start, end = last_sp.end}
				}
				if !check_type_assignable_to(c, spread_t, non_arr_rest, file_id, err_span, diag.DIAG_T_ARG_NOT_ASSIGNABLE) {
					all_ok = false
				}
			} else if !report && !_arg_matches_param(c, spread_t, non_arr_rest, rel_kind) {
				all_ok = false
			}
		}
	} else if has_spread && !has_unbounded_spread {
		if param_idx < eff_min || (!eff_unbounded && param_idx > eff_max) {
			all_ok = false
			if report && !emitted_arity_err {
				emit_diag(c, file_id, call_span, diag.DIAG_T_ARG_COUNT_MISMATCH, "arg_count_mismatch")
			}
		}
	}

	ret_t := sig.return_type
	// Rebind inner generic signature type parameters whose constraints/defaults reference
	// the outer call's instantiated type parameters (e.g. `makePicker<User>()` returning
	// `<K extends keyof T>(obj: T, key: K) => T[K]` -> `<K' extends keyof User>(...) => User[K']`).
	if len(orig_sig.type_params) > 0 && sig.mapper != ct.MAPPER_ID_NONE {
		ret_t = _rebind_returned_callable_tparams(c, ret_t, sig.mapper)
		if !is_construct && call_ctx != ct.TYPE_NONE && (ta_node == nil || len(ta_node.params) == 0) {
			ret_t = _propagate_generic_contextual_sig_to_return(c, ret_t, call_ctx)
		}
	}
	// Wrap generic class constructor return type into interned `Type_Reference` `Foo<T>`.
	if is_construct && len(orig_sig.type_params) > 0 && ct.store_kind(&c.store, ret_t) == .Object {
		rh := ct.store_header(&c.store, ret_t)
		if rh != nil && (.Class in rh.object_flags) && (.Reference not_in rh.object_flags) {
			ro := ct.store_object(&c.store, ret_t)
			ro_tparams := ct.object_type_params(&c.store, ro)
			if ro != nil && len(ro_tparams) > 0 && sig.mapper != ct.MAPPER_ID_NONE {
				inst_args, ia_err := make([]ct.Type_Id, len(ro_tparams), c.heap_alloc)
				if ia_err == nil {
					defer delete(inst_args, c.heap_alloc)
					for tp, i in ro_tparams {
						inst_args[i] = instantiate_type(c, tp, sig.mapper)
					}
					ret_t, _ = ct.make_type_reference(&c.store, ret_t, inst_args)
				}
			}
		}
	}

	if all_ok {
		_record_call_return_alias_origin(c, file_id, call_span, ret_t, &orig_sig, inst_targs_mapper)
	}

	return ret_t, all_ok, touched_args
}

// Required parameter count BEFORE the first rest/variadic position in `sig`.
// Differs from `_sig_effective_arity.min_args` when a rest tuple has trailing required
// elements after an internal rest/variadic element (e.g. `[number, ...boolean[], string]`).
@(private = "file", require_results)
_sig_leading_min_before_rest :: proc(c: ^Checker, sig: ^ct.Signature) -> int {
	leading := _sig_trimmed_fixed_min(c, sig)
	if !sig.has_rest || len(sig.params) == 0 {
		return leading
	}
	rest_t := sig.params[len(sig.params) - 1].type_id
	if ct.store_kind(&c.store, rest_t) == .Tuple {
		if tup := ct.store_tuple(&c.store, rest_t); tup != nil {
			for ef in tup.elem_flags {
				if (.Rest in ef) || (.Variadic in ef) {
					break
				}
				if .Required in ef {
					leading += 1
				}
			}
		}
	}
	return leading
}

@(private = "file", require_results)
_sig_type_includes_void :: proc(c: ^Checker, t: ct.Type_Id) -> bool {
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
_sig_trimmed_fixed_min :: proc(c: ^Checker, sig: ^ct.Signature) -> int {
	min_args := int(sig.min_arg_count)
	fixed := len(sig.params) - (1 if sig.has_rest else 0)
	if min_args > fixed {
		min_args = fixed
	}
	// Trailing required parameters whose type includes `void` (e.g. `resolve(value: void | PromiseLike<void>)`)
	// are optional at call sites (matching TS `getMinArgumentCount`).
	for min_args > 0 {
		if _sig_type_includes_void(c, sig.params[min_args - 1].type_id) {
			min_args -= 1
		} else {
			break
		}
	}
	return min_args
}

@(private = "file", require_results)
_sig_call_effective_arity :: proc(c: ^Checker, sig: ^ct.Signature) -> (min_args: int, max_fixed: int, unbounded: bool) {
	return _sig_effective_arity(c, sig)
}

// When all arity-compatible non-generic overload candidates fail on the exact same argument
// index, point `no_overload_matches` at that argument's span (matching TS2769 span placement,
// so inline `// @ts-expect-error` above a specific argument suppresses cleanly).
@(private = "file", require_results)
_find_common_failing_overload_arg_span :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	call_span: sp.Span,
	ordered: []ct.Sig_Id,
	ta_count: int,
	args: []ast.Argument,
	arg_offset: int,
) -> sp.Span {
	if len(ordered) > 16 || len(args) == 0 {
		return call_span
	}
	arg_count := len(args) + arg_offset
	common_fail := -1
	checked_any := false
	for sid in ordered {
		s_ptr := ct.store_signature(&c.store, sid)
		if s_ptr == nil {
			continue
		}
		s := s_ptr^
		if ta_count > 0 && !_sig_matches_type_arg_arity(c, s.type_params, ta_count) {
			continue
		}
		emin, emax, eunb := _sig_call_effective_arity(c, &s)
		if arg_count < emin || (!eunb && arg_count > emax) {
			continue
		}
		if len(s.type_params) > 0 {
			// Skip uninstantiated generic candidates when blaming positional arg index.
			return call_span
		}
		fail_idx := -1
		for arg, i in args {
			a, is_expr := ast.argument_as_expr(arg)
			if !is_expr || a == nil {
				return call_span
			}
			pt, has_p := _sig_param_type_at(c, &s, i + arg_offset)
			if !has_p {
				fail_idx = i
				break
			}
			at := _get_cached_node_type(c, file_id, ast.expr_id(a))
			if at == ct.TYPE_NONE {
				return call_span
			}
			if !is_type_assignable_to(c, at, pt) {
				fail_idx = i
				break
			}
		}
		if fail_idx < 0 {
			return call_span
		}
		if !checked_any {
			common_fail = fail_idx
			checked_any = true
		} else if fail_idx != common_fail {
			return call_span
		}
	}
	if checked_any && common_fail >= 0 && common_fail < len(args) {
		if a, is_expr := ast.argument_as_expr(args[common_fail]); is_expr && a != nil {
			return ast.expr_span(a)
		}
	}
	return call_span
}

// Check argument assignability, elaborating object-literal property mismatches and
// tuple-literal element mismatches onto the offending member's span so diagnostics and
// inline `// @ts-ignore`/`@ts-expect-error` comments attach to the exact failing line.
@(private = "file", require_results)
_check_arg_assignable_with_elaboration :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	arg_expr: ast.Expr,
	at, param_t: ct.Type_Id,
) -> bool {
	if c == nil {
		return true
	}
	if _relate_entry(c, at, param_t, .Assignable, true) != .False {
		return true
	}
	m := c.relater.mismatch
	err_span := ast.expr_span(arg_expr)
	unwrapped := ast.expr_without_parens(arg_expr)
	if obj_e, is_obj := unwrapped.(^ast.Object_Expr); is_obj && obj_e != nil {
		// Deterministically scan `obj_e.properties` in source order (never relying on cache-dependent
		// `c.relater.mismatch` fields) so elaboration spans are 100% invariant across 1 vs N workers!
		err_span = _find_object_literal_failing_prop_span(c, file_id, obj_e, at, param_t, err_span)
	} else if arr_e, is_arr := unwrapped.(^ast.Array_Expr); is_arr && arr_e != nil {
		err_span = _find_tuple_literal_failing_elem_span(c, file_id, arr_e, at, param_t, err_span, 0)
	}
	_emit_assign_mismatch(c, at, param_t, m, file_id, err_span, diag.DIAG_T_ARG_NOT_ASSIGNABLE)
	return false
}

@(private = "file", require_results)
_unwrap_tuple_for_elaboration :: proc(
	c: ^Checker,
	t: ct.Type_Id,
	elem_count: int,
	depth: int,
) -> ct.Type_Id {
	if t == ct.TYPE_NONE || depth >= 6 {
		return ct.TYPE_NONE
	}
	k := ct.store_kind(&c.store, t)
	#partial switch k {
	case .Tuple:
		return t
	case .Substitution:
		if sub := ct.store_substitution(&c.store, t); sub != nil && sub.base_type != t {
			return _unwrap_tuple_for_elaboration(c, sub.base_type, elem_count, depth + 1)
		}
	case .Union:
		if u := ct.store_union(&c.store, t); u != nil {
			matched := ct.TYPE_NONE
			matched_n := 0
			for m in u.types {
				if (ct.store_flags(&c.store, m) & ct.TYPE_FLAGS_NULLABLE) != {} {
					continue
				}
				if tup_id := _unwrap_tuple_for_elaboration(c, m, elem_count, depth + 1); tup_id != ct.TYPE_NONE {
					if tup := ct.store_tuple(&c.store, tup_id); tup != nil {
						has_var := (.Rest in tup.combined_flags) || (.Variadic in tup.combined_flags)
						if elem_count >= int(tup.min_length) && (has_var || elem_count <= len(tup.elem_types)) {
							matched = tup_id
							matched_n += 1
						}
					}
				}
			}
			if matched_n == 1 {
				return matched
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, t); inter != nil {
			for m in inter.types {
				if tup_id := _unwrap_tuple_for_elaboration(c, m, elem_count, depth + 1); tup_id != ct.TYPE_NONE {
					return tup_id
				}
			}
		}
	}
	return ct.TYPE_NONE
}

@(private = "file", require_results)
_find_tuple_literal_failing_elem_span :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	arr_e: ^ast.Array_Expr,
	at, param_t: ct.Type_Id,
	fallback: sp.Span,
	depth: int,
) -> sp.Span {
	if arr_e == nil || depth >= 6 || len(arr_e.elements) == 0 {
		return fallback
	}
	tgt_tup_id := _unwrap_tuple_for_elaboration(c, param_t, len(arr_e.elements), 0)
	if tgt_tup_id == ct.TYPE_NONE {
		return fallback
	}
	tgt_tup := ct.store_tuple(&c.store, tgt_tup_id)
	if tgt_tup == nil {
		return fallback
	}
	has_rest := .Rest in tgt_tup.combined_flags
	has_var := .Variadic in tgt_tup.combined_flags
	// Tuple length mismatch belongs on the whole `[...]` literal (matching `tsgo`).
	if len(arr_e.elements) < int(tgt_tup.min_length) || (!has_rest && !has_var && len(arr_e.elements) > len(tgt_tup.elem_types)) {
		return fallback
	}
	// Do not shift element indices past any spread or elided hole.
	for raw_el in arr_e.elements {
		if sub, is_expr := ast.array_elem_as_expr(raw_el); !is_expr || sub == nil {
			return fallback
		}
	}

	at_tup: ^ct.Tuple_Data = nil
	if ct.store_kind(&c.store, at) == .Tuple {
		if cand := ct.store_tuple(&c.store, at); cand != nil &&
			(.Rest not_in cand.combined_flags) && (.Variadic not_in cand.combined_flags) &&
			len(cand.elem_types) == len(arr_e.elements) {
			at_tup = cand
		}
	}

	for raw_el, i in arr_e.elements {
		sub_expr, is_expr := ast.array_elem_as_expr(raw_el)
		if !is_expr || sub_expr == nil {
			break
		}
		// Re-fetch `tgt_tup` in case `is_type_assignable_to` grew the type store.
		cur_tgt := ct.store_tuple(&c.store, tgt_tup_id)
		if cur_tgt == nil {
			break
		}
		tgt_el := ct.TYPE_NONE
		if i < len(cur_tgt.elem_types) {
			ef := cur_tgt.elem_flags[i]
			if .Variadic in ef {
				break
			}
			if .Rest in ef {
				tgt_el = cur_tgt.elem_types[i]
			} else {
				tgt_el = cur_tgt.elem_types[i]
				if (.Optional in ef) && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
					tgt_el, _ = ct.make_union2(&c.store, tgt_el, ct.TYPE_UNDEFINED)
				}
			}
		} else if len(cur_tgt.elem_types) > 0 && (.Rest in cur_tgt.elem_flags[len(cur_tgt.elem_types) - 1]) {
			tgt_el = cur_tgt.elem_types[len(cur_tgt.elem_types) - 1]
		} else {
			break
		}
		if tgt_el == ct.TYPE_NONE {
			continue
		}

		src_el := ct.TYPE_NONE
		if at_tup != nil {
			if cur_at := ct.store_tuple(&c.store, at); cur_at != nil && i < len(cur_at.elem_types) {
				src_el = cur_at.elem_types[i]
			}
		}
		if src_el == ct.TYPE_NONE {
			src_el = _get_cached_node_type(c, file_id, ast.expr_id(sub_expr))
		}
		if src_el == ct.TYPE_NONE {
			continue
		}
		if !is_type_assignable_to(c, src_el, tgt_el) {
			sub_span := ast.expr_span(sub_expr)
			sub_unwrapped := ast.expr_without_parens(sub_expr)
			if sub_obj, is_obj := sub_unwrapped.(^ast.Object_Expr); is_obj && sub_obj != nil {
				return _find_object_literal_failing_prop_span(c, file_id, sub_obj, src_el, tgt_el, sub_span)
			}
			if sub_arr, is_arr := sub_unwrapped.(^ast.Array_Expr); is_arr && sub_arr != nil {
				return _find_tuple_literal_failing_elem_span(c, file_id, sub_arr, src_el, tgt_el, sub_span, depth + 1)
			}
			return sub_span
		}
	}
	return fallback
}

@(private = "file", require_results)
_find_object_literal_failing_prop_span :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	obj_e: ^ast.Object_Expr,
	at, param_t: ct.Type_Id,
	fallback: sp.Span,
) -> sp.Span {
	ak := ct.store_kind(&c.store, at)
	if ak != .Object && ak != .Intersection {
		return fallback
	}
	is_fresh := ak == .Object && (.Fresh_Literal in ct.store_object_flags(&c.store, at))
	for pk in obj_e.properties {
		key_atom := str.ATOM_NONE
		key_ok := false
		prop_span := fallback
		switch prop in pk {
		case ^ast.Object_Property:
			if prop != nil && (.Computed not_in prop.flags) {
				key_atom, key_ok = _property_key_atom(c, file_id, ast.object_property_key(prop), false)
				prop_span = prop.span
			}
		case ^ast.Object_Method_Property:
			if prop != nil && (.Computed not_in prop.flags) {
				key_atom, key_ok = _property_key_atom(c, file_id, prop.key, false)
				prop_span = prop.span
			}
		case ^ast.Spread_Element:
			continue
		}
		if !key_ok || key_atom == str.ATOM_NONE {
			continue
		}
		src_p, has_src := get_property_of_type(c, at, key_atom)
		if !has_src {
			continue
		}
		tgt_pt := _get_contextual_property_type(c, param_t, key_atom)
		if tgt_pt == ct.TYPE_NONE {
			if is_fresh {
				return prop_span
			}
			continue
		}
		if !is_type_assignable_to(c, src_p.type_id, tgt_pt) {
			return prop_span
		}
	}
	return fallback
}

// Exact `tsgo` (`relater.go:1891-1914`): returns the effective non-array rest type
// for `sig` (union of tuples, generic type parameter, variadic tuple tail, etc.), or
// `TYPE_NONE` when `sig` has no rest param, has an `Array`/`ReadonlyArray`/`any`/`error`
// rest param, or has a pure fixed/optional tuple rest param.
// Also returns `fixed_param_count`: the number of fixed leading parameters before the
// non-array rest slice (matching `tsgo` `getParameterCount(sig) - 1`).
@(private = "package", require_results)
_get_non_array_rest_type :: proc(c: ^Checker, sig: ^ct.Signature) -> (rest_t: ct.Type_Id, fixed_param_count: int) {
	if !sig.has_rest || len(sig.params) == 0 {
		return ct.TYPE_NONE, len(sig.params)
	}
	raw_rest := sig.params[len(sig.params) - 1].type_id
	if raw_rest == ct.TYPE_NONE || raw_rest == ct.TYPE_ANY || raw_rest == ct.TYPE_ERROR {
		return ct.TYPE_NONE, len(sig.params) - 1
	}
	if _, _, is_arr := get_array_element_type(c, raw_rest); is_arr {
		return ct.TYPE_NONE, len(sig.params) - 1
	}
	if ct.store_kind(&c.store, raw_rest) == .Tuple {
		tup := ct.store_tuple(&c.store, raw_rest)
		if tup == nil || ((.Rest not_in tup.combined_flags) && (.Variadic not_in tup.combined_flags)) {
			return ct.TYPE_NONE, len(sig.params) - 1
		}
		fixed_len := int(tup.fixed_length)
		if fixed_len >= len(tup.elem_types) {
			return ct.TYPE_NONE, len(sig.params) - 1
		}
		tail_elems := tup.elem_types[fixed_len:]
		tail_flags := tup.elem_flags[fixed_len:]
		// `[...X[]]` (single `.Rest` element) is equivalent to plain `X[]` (array rest).
		if len(tail_elems) == 1 && (.Rest in tail_flags[0]) {
			return ct.TYPE_NONE, len(sig.params) - 1 + fixed_len
		}
		te_stack: [16]ct.Type_Id = ---
		tf_stack: [16]ct.Tuple_Elem_Flags = ---
		te_snap, te_heap := _stack_or_heap_copy(tail_elems, te_stack[:], c.heap_alloc)
		tf_snap, tf_heap := _stack_or_heap_copy(tail_flags, tf_stack[:], c.heap_alloc)
		defer {
			if te_heap {
				delete(te_snap, c.heap_alloc)
			}
			if tf_heap {
				delete(tf_snap, c.heap_alloc)
			}
		}
		tail_t, err := ct.make_tuple_type(&c.store, te_snap, tf_snap, nil, false)
		if err != nil {
			return ct.TYPE_NONE, len(sig.params) - 1
		}
		return tail_t, len(sig.params) - 1 + fixed_len
	}
	return raw_rest, len(sig.params) - 1
}

@(private = "file", require_results)
_is_array_like_for_spread :: proc(c: ^Checker, t: ct.Type_Id, depth: int = 0) -> bool {
	if t == ct.TYPE_NONE || depth >= 8 {
		return false
	}
	if t == ct.TYPE_ANY || t == ct.TYPE_ERROR || t == ct.TYPE_NEVER {
		return true
	}
	if (ct.store_flags(&c.store, t) & ct.TYPE_FLAGS_NULLABLE) != {} {
		return false
	}
	k := ct.store_kind(&c.store, t)
	if k == .Tuple {
		return true
	}
	if _, _, is_arr := get_array_element_type(c, t); is_arr {
		return true
	}
	if k == .Union {
		u := ct.store_union(&c.store, t)
		if u == nil || len(u.types) == 0 {
			return false
		}
		m_stack: [16]ct.Type_Id = ---
		members, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
		defer if m_heap {
			delete(members, c.heap_alloc)
		}
		if len(members) != len(u.types) {
			return false
		}
		for m in members {
			if m == ct.TYPE_NEVER {
				continue
			}
			if !_is_array_like_for_spread(c, m, depth + 1) {
				return false
			}
		}
		return true
	}
	if k == .Type_Parameter {
		if con := get_base_constraint_type(c, t); con != ct.TYPE_NONE && con != t {
			return _is_array_like_for_spread(c, con, depth + 1)
		}
		return false
	}
	return is_type_assignable_to(c, t, make_array_type(c, ct.TYPE_ANY, true))
}

// Match `tsgo` (`checker.go:29688-29699`): `...x` copies spread elements into a fresh
// mutable rest array at runtime, so strip `readonly` on arrays/tuples (mapping over unions).
@(private = "file", require_results)
_get_mutable_array_or_tuple_type :: proc(c: ^Checker, t: ct.Type_Id, depth: int = 0) -> ct.Type_Id {
	if t == ct.TYPE_NONE || t == ct.TYPE_ANY || t == ct.TYPE_ERROR || t == ct.TYPE_NEVER || depth >= 8 {
		return t
	}
	k := ct.store_kind(&c.store, t)
	if k == .Union {
		u := ct.store_union(&c.store, t)
		if u == nil || len(u.types) == 0 {
			return t
		}
		m_stack: [16]ct.Type_Id = ---
		members, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
		defer if m_heap {
			delete(members, c.heap_alloc)
		}
		if len(members) != len(u.types) {
			return t
		}
		changed := false
		for m, i in members {
			nm := _get_mutable_array_or_tuple_type(c, m, depth + 1)
			if nm != m {
				members[i] = nm
				changed = true
			}
		}
		if !changed {
			return t
		}
		res, err := ct.make_union(&c.store, members)
		return res if err == nil else t
	}
	if elem, is_ro, is_arr := get_array_element_type(c, t); is_arr {
		if !is_ro {
			return t
		}
		return make_array_type(c, elem, false)
	}
	if k == .Tuple {
		tup := ct.store_tuple(&c.store, t)
		if tup == nil || !tup.is_readonly {
			return t
		}
		te_stack: [16]ct.Type_Id = ---
		tf_stack: [16]ct.Tuple_Elem_Flags = ---
		tn_stack: [16]str.Atom = ---
		te_snap, te_heap := _stack_or_heap_copy(tup.elem_types, te_stack[:], c.heap_alloc)
		tf_snap, tf_heap := _stack_or_heap_copy(tup.elem_flags, tf_stack[:], c.heap_alloc)
		tn_snap, tn_heap := _stack_or_heap_copy(tup.elem_names, tn_stack[:], c.heap_alloc)
		defer {
			if te_heap {
				delete(te_snap, c.heap_alloc)
			}
			if tf_heap {
				delete(tf_snap, c.heap_alloc)
			}
			if tn_heap {
				delete(tn_snap, c.heap_alloc)
			}
		}
		if len(te_snap) != len(tup.elem_types) || len(tf_snap) != len(tup.elem_flags) || len(tn_snap) != len(tup.elem_names) {
			return t
		}
		res, err := ct.make_tuple_type(&c.store, te_snap, tf_snap, tn_snap if len(tn_snap) > 0 else nil, false)
		return res if err == nil else t
	}
	base := get_base_constraint_type(c, t)
	if base == ct.TYPE_NONE {
		base = t
	}
	if _, is_ro, is_arr := get_array_element_type(c, base); is_arr && !is_ro {
		return t
	}
	if ct.store_kind(&c.store, base) == .Tuple {
		if bt := ct.store_tuple(&c.store, base); bt != nil && !bt.is_readonly {
			return t
		}
	}
	if ct.store_kind(&c.store, base) == .Union {
		if u := ct.store_union(&c.store, base); u != nil && len(u.types) > 0 {
			all_mutable := true
			saw_any := false
			for m in u.types {
				if m == ct.TYPE_NEVER {
					continue
				}
				saw_any = true
				if _, is_ro, is_arr := get_array_element_type(c, m); is_arr {
					if is_ro {
						all_mutable = false
						break
					}
					continue
				}
				if ct.store_kind(&c.store, m) == .Tuple {
					if mt := ct.store_tuple(&c.store, m); mt != nil && !mt.is_readonly {
						continue
					}
				}
				all_mutable = false
				break
			}
			if saw_any && all_mutable {
				return t
			}
		}
	}
	elems := [1]ct.Type_Id{t}
	flags := [1]ct.Tuple_Elem_Flags{{.Variadic}}
	res, err := ct.make_tuple_type(&c.store, elems[:], flags[:], nil, false)
	return res if err == nil else t
}

@(private = "file", require_results)
_get_contextual_rest_elem_type :: proc(
	c: ^Checker,
	rest_t: ct.Type_Id,
	elem_idx: int,
	rest_len: int,
	first_spread_idx: int,
	last_spread_idx: int,
	depth: int = 0,
) -> ct.Type_Id {
	if c == nil || c.oom || c.file_aborted || c.store.budget_exceeded ||
		rest_t == ct.TYPE_NONE || rest_t == ct.TYPE_ANY || rest_t == ct.TYPE_ERROR || depth >= 4 {
		return ct.TYPE_NONE
	}
	k := ct.store_kind(&c.store, rest_t)
	if k == .Union {
		u := ct.store_union(&c.store, rest_t)
		if u == nil || len(u.types) == 0 || len(u.types) > 64 {
			return ct.TYPE_NONE
		}
		m_stack: [16]ct.Type_Id = ---
		members, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
		defer if m_heap {
			delete(members, c.heap_alloc)
		}
		p_stack: [16]ct.Type_Id = ---
		parts, p_heap := _stack_or_heap_alloc(ct.Type_Id, p_stack[:], len(members), c.heap_alloc)
		defer if p_heap {
			delete(parts, c.heap_alloc)
		}
		pn := 0
		for m in members {
			if c.oom || c.file_aborted || c.store.budget_exceeded {
				return ct.TYPE_NONE
			}
			sub := _get_contextual_rest_elem_type(c, m, elem_idx, rest_len, first_spread_idx, last_spread_idx, depth + 1)
			if sub != ct.TYPE_NONE && sub != ct.TYPE_NEVER && sub != ct.TYPE_ERROR && pn < len(parts) {
				parts[pn] = sub
				pn += 1
			}
		}
		if pn == 0 {
			return ct.TYPE_NONE
		}
		if pn == 1 {
			return parts[0]
		}
		res, _ := ct.make_union(&c.store, parts[:pn])
		return res
	}
	if k == .Tuple {
		tup := ct.store_tuple(&c.store, rest_t)
		if tup == nil || len(tup.elem_types) == 0 {
			return ct.TYPE_NONE
		}
		fixed_len := int(tup.fixed_length)
		if (first_spread_idx < 0 || elem_idx < first_spread_idx) && elem_idx < fixed_len {
			return tup.elem_types[elem_idx]
		}
		if rest_len >= 0 && (last_spread_idx < 0 || elem_idx > last_spread_idx) &&
			((.Rest in tup.combined_flags) || (.Variadic in tup.combined_flags)) {
			fixed_end_len := 0
			for i := len(tup.elem_flags) - 1; i >= 0; i -= 1 {
				ef := tup.elem_flags[i]
				if (.Rest in ef) || (.Variadic in ef) {
					break
				}
				fixed_end_len += 1
			}
			offset := rest_len - elem_idx
			if offset > 0 && offset <= fixed_end_len {
				return tup.elem_types[len(tup.elem_types) - offset]
			}
		}
		if el, _, ok := _tuple_elem_type_at_variadic(c, rest_t, elem_idx); ok {
			return el
		}
		return ct.TYPE_NONE
	}
	if elem, _, is_arr := get_array_element_type(c, rest_t); is_arr {
		return elem
	}
	num_lit, n_err := ct.make_number_literal(&c.store, f64(elem_idx))
	if n_err != nil {
		return ct.TYPE_NONE
	}
	save_diags := c.diags
	c.diags = nil
	ia := get_indexed_access_type(c, rest_t, num_lit)
	c.diags = save_diags
	if ia == ct.TYPE_ERROR || ia == ct.TYPE_NEVER {
		return ct.TYPE_NONE
	}
	return ia
}

@(private = "file", require_results)
_rest_args_has_context_sensitive :: proc "contextless" (rest_args: []ast.Argument) -> bool {
	for arg in rest_args {
		if sp_el, is_sp := arg.(^ast.Spread_Element); is_sp {
			if sp_el != nil && _is_context_sensitive_expr(sp_el.argument) {
				return true
			}
		} else if a, is_expr := ast.argument_as_expr(arg); is_expr {
			if _is_context_sensitive_expr(a) {
				return true
			}
		}
	}
	return false
}

// Match `tsgo` (`checker.go:29623-29686`): assemble the spread argument tuple/array type
// for the trailing arguments corresponding to a non-array rest parameter `rest_t`.
@(private = "file", require_results)
_get_spread_argument_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	call_span: sp.Span,
	rest_args: []ast.Argument,
	rest_t: ct.Type_Id,
	orig_sig: ^ct.Signature,
	fixed_param_count: int,
	report: bool,
) -> (spread_t: ct.Type_Id, ok: bool) {
	if len(rest_args) == 0 {
		empty, _ := ct.make_tuple_type(&c.store, nil, nil, nil, false)
		return empty, true
	}

	in_const := _sig_arg_is_const_context(c, orig_sig, fixed_param_count)

	// Single trailing `...x`: check `x` directly with contextual type `rest_t`.
	if len(rest_args) == 1 {
		if sp_el, is_sp := rest_args[0].(^ast.Spread_Element); is_sp {
			if sp_el == nil {
				empty, _ := ct.make_tuple_type(&c.store, nil, nil, nil, false)
				return empty, true
			}
			save_const := c.in_const_context
			if in_const && _is_valid_const_assertion_arg(sp_el.argument) {
				c.in_const_context = true
			}
			st := check_expr(c, file_id, sp_el.argument, rest_t)
			c.in_const_context = save_const
			if _is_array_like_for_spread(c, st) {
				return _get_mutable_array_or_tuple_type(c, st), true
			}
			iter_el := ct.TYPE_NONE
			is_iter := false
			if it_el, ok_it := get_iterable_element_type(c, st); ok_it {
				iter_el = it_el
				is_iter = true
			} else if sym_el, ok_sym := _get_symbol_iterator_element_type(c, st, false); ok_sym {
				iter_el = sym_el
				is_iter = true
			}
			if !is_iter {
				if report {
					emit_diag(c, file_id, sp_el.span, diag.DIAG_T_NOT_ITERABLE, "spread_not_iterable", "Iterable", type_string(c, st))
				}
				return ct.TYPE_ERROR, false
			}
			return make_array_type(c, iter_el, in_const), true
		}
	}

	first_spread_idx := -1
	last_spread_idx := -1
	for arg, ri in rest_args {
		if _, is_sp := arg.(^ast.Spread_Element); is_sp {
			if first_spread_idx < 0 {
				first_spread_idx = ri
			}
			last_spread_idx = ri
		}
	}

	el_stack: [16]ct.Type_Id = ---
	fl_stack: [16]ct.Tuple_Elem_Flags = ---
	elems, el_heap := _stack_or_heap_alloc(ct.Type_Id, el_stack[:], len(rest_args), c.heap_alloc)
	flags, fl_heap := _stack_or_heap_alloc(ct.Tuple_Elem_Flags, fl_stack[:], len(rest_args), c.heap_alloc)
	defer {
		if el_heap {
			delete(elems, c.heap_alloc)
		}
		if fl_heap {
			delete(flags, c.heap_alloc)
		}
	}
	if len(elems) != len(rest_args) || len(flags) != len(rest_args) {
		c.oom = true
		return ct.TYPE_ERROR, false
	}
	out_n := 0
	all_ok := true
	for arg, ri in rest_args {
		if sp_el, is_sp := arg.(^ast.Spread_Element); is_sp {
			if sp_el == nil {
				continue
			}
			st := check_expr(c, file_id, sp_el.argument)
			if _is_array_like_for_spread(c, st) {
				elems[out_n] = _get_mutable_array_or_tuple_type(c, st)
				flags[out_n] = {.Variadic}
				out_n += 1
			} else {
				iter_el := ct.TYPE_NONE
				is_iter := false
				if it_el, ok_it := get_iterable_element_type(c, st); ok_it {
					iter_el = it_el
					is_iter = true
				} else if sym_el, ok_sym := _get_symbol_iterator_element_type(c, st, false); ok_sym {
					iter_el = sym_el
					is_iter = true
				}
				if !is_iter {
					all_ok = false
					if report {
						emit_diag(c, file_id, sp_el.span, diag.DIAG_T_NOT_ITERABLE, "spread_not_iterable", "Iterable", type_string(c, st))
					} else {
						return ct.TYPE_ERROR, false
					}
					elems[out_n] = ct.TYPE_ANY
					flags[out_n] = {.Rest}
					out_n += 1
				} else {
					elems[out_n] = iter_el
					flags[out_n] = {.Rest}
					out_n += 1
				}
			}
		} else if a, is_expr := ast.argument_as_expr(arg); is_expr {
			ctx_el := _get_contextual_rest_elem_type(c, rest_t, ri, len(rest_args), first_spread_idx, last_spread_idx)
			save_const := c.in_const_context
			if in_const && _is_valid_const_assertion_arg(a) {
				c.in_const_context = true
			}
			at := check_expr(c, file_id, a, ctx_el)
			c.in_const_context = save_const
			elems[out_n] = at
			flags[out_n] = {.Required}
			out_n += 1
		}
	}

	if !all_ok {
		return ct.TYPE_ERROR, false
	}
	tup := eval_tuple_type(c, elems[:out_n], flags[:out_n], nil, false, call_span)
	return tup, true
}

@(private = "file", require_results)
_check_spread_arg :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	call_span: sp.Span,
	spread_span: sp.Span,
	spread_type: ct.Type_Id,
	sig: ^ct.Signature,
	eff_min: int,
	eff_unbounded: bool,
	param_idx: ^int,
	rel_kind: Relation_Kind,
	report: bool,
	emitted_arity_err: ^bool,
) -> (ok: bool, is_unbounded: bool) {
	ok = true
	if ct.store_kind(&c.store, spread_type) == .Union {
		u := ct.store_union(&c.store, spread_type)
		// Match `tsgo` (`checker.go:9237, 30210`): a union-of-tuples spread is NOT expanded
		// into positional args ahead of unsatisfied required parameters (`TS2556`, e.g.
		// `callWithSpread5.ts`). Once `param_idx^ >= eff_min` (e.g. all-optional params or
		// rest position), validate each union constituent independently.
		if u != nil && len(u.types) > 0 && param_idx^ >= eff_min {
			has_tuple_member := false
			for m in u.types {
				if ct.store_kind(&c.store, m) == .Tuple {
					has_tuple_member = true
					break
				}
			}
			if has_tuple_member {
				m_stack: [16]ct.Type_Id = ---
				members, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
				defer if m_heap {
					delete(members, c.heap_alloc)
				}
				start_idx := param_idx^
				min_end_idx := max(int)
				saw_member := false
				for m in members {
					if m == ct.TYPE_NEVER || m == spread_type {
						continue
					}
					saw_member = true
					m_idx := start_idx
					m_ok, m_unb := _check_spread_arg(
						c, file_id, call_span, spread_span, m, sig, eff_min, eff_unbounded, &m_idx, rel_kind, report, emitted_arity_err,
					)
					if m_unb {
						is_unbounded = true
					}
					if m_idx < min_end_idx {
						min_end_idx = m_idx
					}
					if !m_ok {
						ok = false
						if !report {
							return false, is_unbounded
						}
						break
					}
				}
				if saw_member && min_end_idx != max(int) {
					param_idx^ = min_end_idx
				}
				return ok, is_unbounded
			}
		}
	}
	if ct.store_kind(&c.store, spread_type) == .Tuple {
		tup := ct.store_tuple(&c.store, spread_type)
		if tup == nil {
			return true, false
		}
		te_stack: [16]ct.Type_Id = ---
		tf_stack: [16]ct.Tuple_Elem_Flags = ---
		te_snap, te_heap := _stack_or_heap_copy(tup.elem_types, te_stack[:], c.heap_alloc)
		tf_snap, tf_heap := _stack_or_heap_copy(tup.elem_flags, tf_stack[:], c.heap_alloc)
		defer {
			if te_heap {
				delete(te_snap, c.heap_alloc)
			}
			if tf_heap {
				delete(tf_snap, c.heap_alloc)
			}
		}

		for te, ti in te_snap {
			tf := tf_snap[ti] if ti < len(tf_snap) else ct.Tuple_Elem_Flags{.Required}
			param_t, has_param := _sig_param_type_at(c, sig, param_idx^)
			if (.Rest in tf) || (.Variadic in tf) {
				is_unbounded = true
				// TS2556: An unbounded spread segment (e.g. `...number[]`) is only sound if the
				// callee accepts an unbounded rest parameter (or has all-optional parameters with
				// `eff_min == 0 && len(sig.params) > 0`) and all required fixed params are satisfied.
				allows_unbounded := eff_unbounded || (eff_min == 0 && len(sig.params) > 0 && param_idx^ < len(sig.params))
				if !allows_unbounded || param_idx^ < eff_min {
					ok = false
					if !report {
						return false, true
					}
					if emitted_arity_err != nil && !emitted_arity_err^ {
						emit_diag(c, file_id, spread_span, diag.DIAG_T_ARG_COUNT_MISMATCH, "spread_not_tuple_or_rest")
						emitted_arity_err^ = true
					}
					continue
				}
				elem_t := te
				if .Variadic in tf {
					if arr_el, _, is_arr := get_array_element_type(c, te); is_arr {
						elem_t = arr_el
					} else {
						continue
					}
				}
				if has_param {
					if report {
						if !check_type_assignable_to(c, elem_t, param_t, file_id, spread_span, diag.DIAG_T_ARG_NOT_ASSIGNABLE) {
							ok = false
						}
					} else if !_arg_matches_param(c, elem_t, param_t, rel_kind) {
						return false, true
					}
				}
				continue
			}

			// Fixed tuple element (Required or Optional): validate against current `param_idx` and advance.
			if !has_param {
				ok = false
				if !report {
					return false, is_unbounded
				}
				if emitted_arity_err != nil && !emitted_arity_err^ {
					emit_diag(c, file_id, call_span, diag.DIAG_T_ARG_COUNT_MISMATCH, "arg_count_mismatch")
					emitted_arity_err^ = true
				}
				param_idx^ += 1
				continue
			}
			eff_te := te
			if (.Optional in tf) && c.opts.strict_null_checks {
				eff_te, _ = ct.make_union2(&c.store, te, ct.TYPE_UNDEFINED)
			}
			if report {
				if !check_type_assignable_to(c, eff_te, param_t, file_id, spread_span, diag.DIAG_T_ARG_NOT_ASSIGNABLE) {
					ok = false
				}
			} else if !_arg_matches_param(c, eff_te, param_t, rel_kind) {
				return false, is_unbounded
			}
			param_idx^ += 1
		}
		return ok, is_unbounded
	}

	// Non-tuple spread (array or iterable): unbounded element stream.
	is_unbounded = true
	if spread_type == ct.TYPE_ANY || spread_type == ct.TYPE_ERROR || spread_type == ct.TYPE_NEVER {
		return true, true
	}
	allows_unbounded := eff_unbounded || (eff_min == 0 && len(sig.params) > 0 && param_idx^ < len(sig.params))
	if !allows_unbounded || param_idx^ < eff_min {
		if !report {
			return false, true
		}
		if emitted_arity_err != nil && !emitted_arity_err^ {
			emit_diag(c, file_id, spread_span, diag.DIAG_T_ARG_COUNT_MISMATCH, "spread_not_tuple_or_rest")
			emitted_arity_err^ = true
		}
		return false, true
	}

	// Direct variadic rest-parameter match (`usePrivateType<T>(...args: T)` called with `...args`
	// where `spread_type` is directly assignable to the raw rest type parameter `T` without unpacking!).
	if sig.has_rest && len(sig.params) > 0 && param_idx^ == len(sig.params) - 1 {
		raw_rest_t := sig.params[len(sig.params) - 1].type_id
		if ct.store_kind(&c.store, raw_rest_t) == .Type_Parameter &&
			is_type_assignable_to(c, spread_type, raw_rest_t) {
			return true, true
		}
	}

	spread_el := ct.TYPE_NONE
	is_iterable := false
	if arr_el, _, is_arr := get_array_element_type(c, spread_type); is_arr {
		spread_el = arr_el
		is_iterable = true
	} else if iter_el, is_iter := get_iterable_element_type(c, spread_type); is_iter {
		spread_el = iter_el
		is_iterable = true
	} else if sym_el, is_sym_iter := _get_symbol_iterator_element_type(c, spread_type, false); is_sym_iter {
		spread_el = sym_el
		is_iterable = true
	}

	if !is_iterable {
		if !report {
			return false, true
		}
		emit_diag(c, file_id, spread_span, diag.DIAG_T_NOT_ITERABLE, "spread_not_iterable", "Iterable", type_string(c, spread_type))
		return false, true
	}

	param_t, has_param := _sig_param_type_at(c, sig, param_idx^)
	if !has_param {
		return true, true
	}
	if report {
		if !check_type_assignable_to(c, spread_el, param_t, file_id, spread_span, diag.DIAG_T_ARG_NOT_ASSIGNABLE) {
			ok = false
		}
	} else if !_arg_matches_param(c, spread_el, param_t, rel_kind) {
		return false, true
	}
	return ok, true
}

@(private = "file", require_results)
_param_is_void_returning_callable :: proc(c: ^Checker, param_t: ct.Type_Id) -> bool {
	if param_t == ct.TYPE_NONE {
		return false
	}
	t := param_t
	if ct.store_kind(&c.store, t) == .Union {
		u := ct.store_union(&c.store, t)
		if u == nil {
			return false
		}
		found := ct.TYPE_NONE
		for m in u.types {
			if m == ct.TYPE_UNDEFINED || m == ct.TYPE_NULL {
				continue
			}
			if found != ct.TYPE_NONE {
				return false
			}
			found = m
		}
		if found == ct.TYPE_NONE {
			return false
		}
		t = found
	}
	if ct.store_kind(&c.store, t) != .Object {
		return false
	}
	ensure_object_members_resolved(c, t)
	obj := ct.store_object(&c.store, t)
	if obj == nil {
		return false
	}
	cs := ct.object_call_sigs(&c.store, obj)
	if len(cs) != 1 {
		return false
	}
	sig := ct.store_signature(&c.store, cs[0])
	return sig != nil && sig.return_type == ct.TYPE_VOID
}

@(private = "file", require_results)
_arg_matches_param :: proc(
	c: ^Checker,
	arg_t, param_t: ct.Type_Id,
	rel_kind: Relation_Kind,
) -> bool {
	if !is_type_related_to(c, arg_t, param_t, rel_kind) {
		if rel_kind == .Subtype && _param_is_void_returning_callable(c, param_t) && is_type_assignable_to(c, arg_t, param_t) {
			return true
		}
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
// Sound O(1) Overload Literal-Tag Pruning (Pre-Instantiation Fast Reject)
// =============================================================================

// Returns true iff `id` is a concrete, non-instantiable plain unit literal
// (string/number/boolean/bigint — strictly excluding enums, type variables, any/unknown/never/error).
@(private = "file", require_results)
_is_plain_unit_literal :: proc(c: ^Checker, id: ct.Type_Id) -> bool {
	if id == ct.TYPE_NONE {
		return false
	}
	h := ct.store_header(&c.store, id)
	if h == nil {
		return false
	}
	if (h.flags & ct.TYPE_FLAGS_LITERAL) == {} {
		return false
	}
	if (h.flags & ct.Type_Flags{.Enum_Literal, .Enum, .Any, .Unknown, .Never, .Error_Flag, .Type_Parameter}) != {} {
		return false
	}
	if h.kind == .Literal {
		lit := ct.store_literal(&c.store, id)
		if lit == nil || lit.enum_symbol != binder.SYMBOL_ID_NONE {
			return false
		}
	}
	return true
}

// Returns true iff `param_t` is concrete, non-instantiable, and either a single plain
// unit literal or a union strictly of plain unit literals (plus optional `undefined`/`null`
// from optional parameters). Any general type, enum, template literal, or type variable
// causes an immediate `false` bailout so pruning is 100% sound.
@(private = "file", require_results)
_param_is_prunable_unit_literal :: proc(c: ^Checker, param_t: ct.Type_Id) -> bool {
	if param_t == ct.TYPE_NONE {
		return false
	}
	h := ct.store_header(&c.store, param_t)
	if h == nil {
		return false
	}
	// O(1) fast bailout for the common case (non-literal, non-union parameter types).
	if (h.flags & (ct.TYPE_FLAGS_LITERAL | ct.Type_Flags{.Union})) == {} {
		return false
	}
	if (h.flags & ct.Type_Flags{.Any, .Unknown, .Never, .Error_Flag, .Type_Parameter, .Enum_Literal, .Enum}) != {} {
		return false
	}
	if h.kind != .Union {
		return _is_plain_unit_literal(c, param_t)
	}
	if could_contain_type_variables(c, param_t) {
		return false
	}
	u := ct.store_union(&c.store, param_t)
	if u == nil || len(u.types) == 0 {
		return false
	}
	has_lit := false
	for m in u.types {
		if _is_plain_unit_literal(c, m) {
			has_lit = true
		} else if m == ct.TYPE_UNDEFINED || m == ct.TYPE_NULL {
			// Optional/nullable unit-literal union (e.g. `mode?: "GET" | "POST"`):
			// a concrete string/number/boolean/bigint literal still cannot match null/undefined.
			continue
		} else {
			return false
		}
	}
	return has_lit
}

// Extract a concrete plain unit literal's regular Type_Id from `arg` WITHOUT triggering
// side effects or contextual evaluation. Checks pure AST literal syntax first, and falls
// back to already-cached `c.node_types` strictly for non-contextual `Ident_Ref` / `Static_Member_Expr`.
@(private = "file", require_results)
_try_extract_concrete_literal_arg :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	arg: ast.Argument,
) -> (ct.Type_Id, bool) {
	expr, is_expr := ast.argument_as_expr(arg)
	if !is_expr || expr == nil {
		return ct.TYPE_NONE, false
	}
	inner := ast.expr_without_parens(expr)
	if inner == nil {
		return ct.TYPE_NONE, false
	}
	#partial switch e in inner {
	case ^ast.String_Literal:
		if e != nil {
			raw := string(e.value)
			atom := intern_str(c, raw)
			lit, err := ct.make_string_literal(&c.store, atom, raw)
			if err == nil {
				return lit, true
			}
		}
		return ct.TYPE_NONE, false
	case ^ast.Numeric_Literal:
		if e != nil {
			lit, err := ct.make_number_literal(&c.store, e.value)
			if err == nil {
				return lit, true
			}
		}
		return ct.TYPE_NONE, false
	case ^ast.Boolean_Literal:
		if e != nil {
			return (ct.TYPE_TRUE if e.value else ct.TYPE_FALSE), true
		}
		return ct.TYPE_NONE, false
	case ^ast.BigInt_Literal:
		if e != nil {
			atom := intern_str(c, e.value)
			lit, err := ct.make_bigint_literal(&c.store, atom, e.value)
			if err == nil {
				return lit, true
			}
		}
		return ct.TYPE_NONE, false
	case ^ast.Unary_Expr:
		if e != nil && e.op == .Unary_Negation {
			if nl, ok := ast.expr_without_parens(e.argument).(^ast.Numeric_Literal); ok && nl != nil {
				lit, err := ct.make_number_literal(&c.store, -nl.value)
				if err == nil {
					return lit, true
				}
			}
		}
		return ct.TYPE_NONE, false
	case ^ast.Ident_Ref, ^ast.Static_Member_Expr:
		if file_id == binder.FILE_ID_NONE || int(file_id) >= len(c.node_types) {
			return ct.TYPE_NONE, false
		}
		nt := c.node_types[file_id]
		nid := ast.expr_id(inner)
		if nid == syntax.NODE_ID_NONE || int(nid) >= len(nt) {
			return ct.TYPE_NONE, false
		}
		cached := nt[nid]
		if _is_plain_unit_literal(c, cached) {
			return ct.get_regular_type(&c.store, cached), true
		}
		return ct.TYPE_NONE, false
	}
	return ct.TYPE_NONE, false
}

@(private = "file", require_results)
_plain_literal_matches_param :: proc(c: ^Checker, arg_reg: ct.Type_Id, param_t: ct.Type_Id) -> bool {
	if ct.store_kind(&c.store, param_t) == .Union {
		u := ct.store_union(&c.store, param_t)
		if u == nil {
			return true
		}
		for m in u.types {
			if ct.get_regular_type(&c.store, m) == arg_reg {
				return true
			}
		}
		return false
	}
	return ct.get_regular_type(&c.store, param_t) == arg_reg
}

// Returns true iff at least one positional non-rest parameter of `sig` is a concrete
// unit-literal / unit-literal-union that cannot possibly match the corresponding concrete
// unit-literal argument in `args`. Caller MUST guarantee `!has_spread`.
@(private = "package", require_results)
_overload_literal_tag_mismatch :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	sig: ^ct.Signature,
	args: []ast.Argument,
	arg_offset: int,
) -> bool {
	if sig == nil || len(sig.params) == 0 || len(args) == 0 {
		return false
	}
	fixed_count := len(sig.params) - (1 if sig.has_rest else 0)
	if fixed_count <= arg_offset {
		return false
	}
	check_n := min(len(args), fixed_count - arg_offset)
	for i in 0 ..< check_n {
		p := sig.params[i + arg_offset]
		if p.is_rest {
			break
		}
		if !_param_is_prunable_unit_literal(c, p.type_id) {
			continue
		}
		arg_reg, has_lit := _try_extract_concrete_literal_arg(c, file_id, args[i])
		if !has_lit {
			continue
		}
		if !_plain_literal_matches_param(c, arg_reg, p.type_id) {
			return true
		}
	}
	return false
}

// =============================================================================
// Context Sensitivity & Cache Invalidation Helpers
// =============================================================================

@(private = "package", require_results)
_is_context_sensitive_expr :: proc "contextless" (expr: ast.Expr) -> bool {
	if expr == nil {
		return false
	}
	#partial switch e in expr {
	case ^ast.Paren_Expr:
		return e != nil && _is_context_sensitive_expr(e.expression)
	case ^ast.Arrow_Function_Expr:
		if e != nil && e.params != nil {
			for &p in e.params.items {
				if p.type_annotation == nil {
					return true
				}
			}
			if e.params.rest != nil && e.params.rest.type_annotation == nil {
				return true
			}
		}
		if e != nil {
			if body_expr, is_expr := e.body.(ast.Expr); is_expr && _is_context_sensitive_expr(body_expr) {
				return true
			}
		}
		return false
	case ^ast.Function_Node:
		if e != nil {
			if e.this_param != nil && e.this_param.type_annotation == nil {
				return true
			}
			if e.params != nil {
				for &p in e.params.items {
					if p.type_annotation == nil {
						return true
					}
				}
				if e.params.rest != nil && e.params.rest.type_annotation == nil {
					return true
				}
			}
		}
		return false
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
				if sub, ok := ast.array_elem_as_expr(el); ok && _is_context_sensitive_expr(sub) {
					return true
				}
			}
		}
	case ^ast.Conditional_Expr:
		return e != nil && (_is_context_sensitive_expr(e.consequent) || _is_context_sensitive_expr(e.alternate))
	case ^ast.Logical_Expr:
		return e != nil && (e.op == .Or || e.op == .Coalesce) && (_is_context_sensitive_expr(e.left) || _is_context_sensitive_expr(e.right))
	}
	return false
}

// Surgically clear cached `node_types` ONLY for contextualizable expression shells
// (functions, arrows, object/array literals, ternaries, logicals, templates, assertions),
// NEVER recursively wiping non-context-sensitive `Call_Expr` / `New_Expr` / `Jsx_Element` subtrees!
@(private = "package")
_invalidate_contextual_shell_cache :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	expr: ast.Expr,
) {
	if expr == nil || file_id == binder.FILE_ID_NONE || int(file_id) >= len(c.node_types) {
		return
	}
	nt := c.node_types[file_id]
	if len(nt) == 0 {
		return
	}
	#partial switch e in expr {
	case ^ast.Arrow_Function_Expr, ^ast.Function_Node:
		_invalidate_expr_node_cache(c, file_id, expr)
	case ^ast.Paren_Expr:
		if e != nil {
			if int(e.id) < len(nt) {
				nt[e.id] = ct.TYPE_NONE
			}
			_invalidate_contextual_shell_cache(c, file_id, e.expression)
		}
	case ^ast.Object_Expr:
		if e != nil {
			if int(e.id) < len(nt) {
				nt[e.id] = ct.TYPE_NONE
			}
			for pk in e.properties {
				switch prop in pk {
				case ^ast.Object_Property:
					if prop != nil {
						_invalidate_contextual_shell_cache(c, file_id, prop.value)
					}
				case ^ast.Object_Method_Property:
					if prop != nil && prop.value != nil {
						_invalidate_expr_node_cache(c, file_id, prop.value)
					}
				case ^ast.Spread_Element:
					if prop != nil {
						_invalidate_contextual_shell_cache(c, file_id, prop.argument)
					}
				}
			}
		}
	case ^ast.Array_Expr:
		if e != nil {
			if int(e.id) < len(nt) {
				nt[e.id] = ct.TYPE_NONE
			}
			for el in e.elements {
				if sp_el, is_sp := el.(^ast.Spread_Element); is_sp && sp_el != nil {
					_invalidate_contextual_shell_cache(c, file_id, sp_el.argument)
				} else if sub, ok := ast.array_elem_as_expr(el); ok {
					_invalidate_contextual_shell_cache(c, file_id, sub)
				}
			}
		}
	case ^ast.Conditional_Expr:
		if e != nil {
			if int(e.id) < len(nt) {
				nt[e.id] = ct.TYPE_NONE
			}
			_invalidate_contextual_shell_cache(c, file_id, e.consequent)
			_invalidate_contextual_shell_cache(c, file_id, e.alternate)
		}
	case ^ast.Logical_Expr:
		if e != nil {
			if int(e.id) < len(nt) {
				nt[e.id] = ct.TYPE_NONE
			}
			_invalidate_contextual_shell_cache(c, file_id, e.left)
			_invalidate_contextual_shell_cache(c, file_id, e.right)
		}
	case ^ast.Sequence_Expr:
		if e != nil && len(e.expressions) > 0 {
			if int(e.id) < len(nt) {
				nt[e.id] = ct.TYPE_NONE
			}
			_invalidate_contextual_shell_cache(c, file_id, e.expressions[len(e.expressions) - 1])
		}
	case ^ast.Template_Literal:
		if e != nil && int(e.id) < len(nt) {
			nt[e.id] = ct.TYPE_NONE
		}
	case ^ast.Await_Expr:
		if e != nil {
			if int(e.id) < len(nt) {
				nt[e.id] = ct.TYPE_NONE
			}
			_invalidate_contextual_shell_cache(c, file_id, e.argument)
		}
	case ^ast.Yield_Expr:
		if e != nil {
			if int(e.id) < len(nt) {
				nt[e.id] = ct.TYPE_NONE
			}
			if e.argument != nil {
				_invalidate_contextual_shell_cache(c, file_id, e.argument)
			}
		}
	case ^ast.Ts_Non_Null_Expr:
		if e != nil {
			if int(e.id) < len(nt) {
				nt[e.id] = ct.TYPE_NONE
			}
			_invalidate_contextual_shell_cache(c, file_id, e.expression)
		}
	case ^ast.Call_Expr:
		// Only invalidate a `Call_Expr` shell if it directly holds a context-sensitive arg
		// (e.g. `wrap(x => x + 1)`), NEVER recursively wiping non-sensitive inner calls!
		if e != nil {
			has_cs := false
			for arg in e.arguments {
				if sub, ok := ast.argument_as_expr(arg); ok && _is_context_sensitive_expr(sub) {
					has_cs = true
					_invalidate_contextual_shell_cache(c, file_id, sub)
				}
			}
			if has_cs && int(e.id) < len(nt) {
				nt[e.id] = ct.TYPE_NONE
			}
		}
	case ^ast.New_Expr:
		if e != nil {
			has_cs := false
			for arg in e.arguments {
				if sub, ok := ast.argument_as_expr(arg); ok && _is_context_sensitive_expr(sub) {
					has_cs = true
					_invalidate_contextual_shell_cache(c, file_id, sub)
				}
			}
			if has_cs && int(e.id) < len(nt) {
				nt[e.id] = ct.TYPE_NONE
			}
		}
	}
}

@(private = "file")
_invalidate_contextual_arg_caches :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	args: []ast.Argument,
) {
	if file_id == binder.FILE_ID_NONE || int(file_id) >= len(c.node_types) {
		return
	}
	if len(c.node_types[file_id]) == 0 {
		return
	}
	for arg in args {
		if a, is_spread := arg.(^ast.Spread_Element); is_spread {
			if a != nil && a.argument != nil {
				_invalidate_contextual_shell_cache(c, file_id, a.argument)
			}
		} else if a, is_expr := ast.argument_as_expr(arg); is_expr {
			if a != nil {
				_invalidate_contextual_shell_cache(c, file_id, a)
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
@(private = "file", require_results)
_type_is_unit_discriminant :: proc(c: ^Checker, id: ct.Type_Id) -> bool {
	if id == ct.TYPE_NONE {
		return false
	}
	if (ct.store_flags(&c.store, id) & ct.TYPE_FLAGS_UNIT) != {} {
		return true
	}
	if ct.store_kind(&c.store, id) == .Union {
		if u := ct.store_union(&c.store, id); u != nil {
			for m in u.types {
				if (ct.store_flags(&c.store, m) & ct.TYPE_FLAGS_UNIT) != {} {
					return true
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
_union_has_unit_discriminant_prop :: proc(c: ^Checker, members: []ct.Type_Id, key_atom: str.Atom) -> bool {
	for m in members {
		if prop, found := get_property_of_type(c, m, key_atom); found {
			if _type_is_unit_discriminant(c, prop.type_id) {
				return true
			}
		}
	}
	return false
}

@(require_results)
narrow_contextual_object_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Object_Expr,
	contextual: ct.Type_Id,
) -> ct.Type_Id {
	if c == nil || e == nil || contextual == ct.TYPE_NONE || len(e.properties) == 0 {
		return contextual
	}
	if ct.store_kind(&c.store, contextual) != .Union {
		return contextual
	}
	u := ct.store_union(&c.store, contextual)
	if u == nil || len(u.types) < 2 {
		return contextual
	}

	// Snapshot union members onto stack/heap BEFORE property lookups (store arrays may grow).
	members_stack: [16]ct.Type_Id = ---
	members, members_heap := _stack_or_heap_copy(u.types, members_stack[:], c.heap_alloc)
	if len(members) != len(u.types) {
		return contextual
	}
	defer if members_heap {
		delete(members, c.heap_alloc)
	}

	Disc_Entry :: struct {
		key: str.Atom,
		val: ct.Type_Id,
	}

	discs_stack: [8]Disc_Entry = ---
	discs_buf, discs_heap := _stack_or_heap_alloc(Disc_Entry, discs_stack[:], len(e.properties), c.heap_alloc)
	if len(discs_buf) != len(e.properties) {
		return contextual
	}
	defer if discs_heap {
		delete(discs_buf, c.heap_alloc)
	}
	discs_len := 0

	// Pre-scan pure literal properties in `e.properties` (zero side effects, no recursive callback checks).
	for pk in e.properties {
		op, is_op := pk.(^ast.Object_Property)
		if !is_op || op == nil || (.Computed in op.flags) {
			continue
		}
		key_atom, key_ok := _property_key_atom(c, file_id, ast.object_property_key(op), false)
		if !key_ok || key_atom == str.ATOM_NONE {
			continue
		}
		inner_val := ast.expr_without_parens(op.value)
		if inner_val == nil {
			continue
		}
		// Only evaluate Ident_Ref / Static_Member_Expr property values when `key_atom` is
		// actually a unit-typed discriminant property on at least one union member
		// (skips non-discriminant properties like `user` / `at` in O(1)!).
		#partial switch _ in inner_val {
		case ^ast.Ident_Ref, ^ast.Static_Member_Expr:
			if !_union_has_unit_discriminant_prop(c, members, key_atom) {
				continue
			}
		}
		lit_t, is_lit := _try_eval_pure_literal_expr(c, file_id, inner_val)
		if !is_lit {
			continue
		}
		discs_buf[discs_len] = Disc_Entry{key = key_atom, val = lit_t}
		discs_len += 1
	}

	if discs_len == 0 {
		return contextual
	}
	discs := discs_buf[:discs_len]

	surviving_stack: [16]ct.Type_Id = ---
	surviving_buf, surviving_heap := _stack_or_heap_alloc(ct.Type_Id, surviving_stack[:], len(members), c.heap_alloc)
	if len(surviving_buf) != len(members) {
		return contextual
	}
	defer if surviving_heap {
		delete(surviving_buf, c.heap_alloc)
	}
	surviving_len := 0

	for m in members {
		mf := ct.store_flags(&c.store, m)
		if (mf & ct.Type_Flags{.Any, .Unknown, .Error_Flag}) != {} {
			surviving_buf[surviving_len] = m
			surviving_len += 1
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
			prop_check_t := prop.type_id
			if could_contain_type_variables(c, prop_check_t) {
				if base_c := get_base_constraint_type(c, prop_check_t); base_c != ct.TYPE_NONE && base_c != ct.TYPE_ERROR {
					prop_check_t = base_c
				} else {
					continue
				}
			}
			if !is_type_assignable_to(c, d.val, prop_check_t) {
				matches_all = false
				break
			}
		}
		if matches_all {
			surviving_buf[surviving_len] = m
			surviving_len += 1
		}
	}

	if surviving_len == 0 || surviving_len == len(members) {
		return contextual
	}
	narrowed, _ := ct.make_union(&c.store, surviving_buf[:surviving_len])
	return narrowed
}

@(private = "file", require_results)
_is_pure_member_chain :: proc "contextless" (expr: ast.Expr) -> bool {
	cur := ast.expr_without_parens(expr)
	for _ in 0 ..< 8 {
		if cur == nil {
			return false
		}
		#partial switch e in cur {
		case ^ast.Ident_Ref:
			return e != nil
		case ^ast.Static_Member_Expr:
			if e == nil || e.optional {
				return false
			}
			cur = ast.expr_without_parens(e.object)
		case:
			return false
		}
	}
	return false
}

@(private = "file", require_results)
_try_eval_pure_literal_expr :: proc(c: ^Checker, file_id: binder.File_Id, expr: ast.Expr) -> (ct.Type_Id, bool) {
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
		if e != nil && file_id != binder.FILE_ID_NONE {
			t := _get_cached_node_type(c, file_id, e.id)
			if t == ct.TYPE_NONE {
				// Fast-bail before running uncached `check_expr` + CFA if the resolved symbol's
				// cached type is a concrete `.Object` or non-unit primitive (cannot yield a unit discriminant).
				if atom, ok := lookup_pb_atom(c, e.name); ok {
					sym := binder.resolve_name(c.pb, file_id, e.id, atom, binder.SYMBOL_VALUE_MASK | {.Alias})
					if sym != binder.SYMBOL_ID_NONE && int(sym) < len(c.symbol_types) {
						if st := c.symbol_types[sym]; st != ct.TYPE_NONE {
							sh := ct.store_header(&c.store, st)
							if sh != nil && (sh.kind == .Object ||
								((sh.flags & ct.TYPE_FLAGS_UNIT) == {} &&
									sh.kind != .Union && sh.kind != .Type_Parameter &&
									sh.kind != .Indexed_Access && sh.kind != .Conditional &&
									sh.kind != .Substitution && st != ct.TYPE_BOOLEAN)) {
								return ct.TYPE_NONE, false
							}
						}
					}
				}
				save_diags := c.diags
				c.diags = nil
				c.flow_state.eval_depth += 1
				t = check_expr(c, file_id, inner)
				c.flow_state.eval_depth -= 1
				c.diags = save_diags
			}
			if t != ct.TYPE_NONE && (ct.store_flags(&c.store, t) & ct.TYPE_FLAGS_UNIT) != {} {
				return ct.get_regular_type(&c.store, t), true
			}
		}
	case ^ast.Static_Member_Expr:
		if e != nil && file_id != binder.FILE_ID_NONE && _is_pure_member_chain(inner) {
			t := _get_cached_node_type(c, file_id, e.id)
			if t == ct.TYPE_NONE {
				save_diags := c.diags
				c.diags = nil
				c.flow_state.eval_depth += 1
				t = check_expr(c, file_id, inner)
				c.flow_state.eval_depth -= 1
				c.diags = save_diags
			}
			if t != ct.TYPE_NONE && (ct.store_flags(&c.store, t) & ct.TYPE_FLAGS_UNIT) != {} {
				return ct.get_regular_type(&c.store, t), true
			}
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

// Re-attach generic contextual signature type parameters `<A...>` onto an instantiated
// non-generic callable return type when Pass 0 inferred outer type parameters from `<A...>`
// (e.g. `const f: <A>(x: A) => A[] = wrap(list)` or `const g: <A, B>(b: B, a: A) => [A, B] = flip(zip)`).
@(private = "file", require_results)
_propagate_generic_contextual_sig_to_return :: proc(
	c: ^Checker,
	ret_t: ct.Type_Id,
	call_ctx: ct.Type_Id,
) -> ct.Type_Id {
	if ret_t < ct.TYPE_FIRST_DYNAMIC || call_ctx < ct.TYPE_FIRST_DYNAMIC {
		return ret_t
	}
	ch := ct.store_header(&c.store, call_ctx)
	rh := ct.store_header(&c.store, ret_t)
	if ch == nil || ch.kind != .Object || rh == nil || rh.kind != .Object ||
		(.Class in rh.object_flags) || (.Interface in rh.object_flags) || (.Reference in rh.object_flags) {
		return ret_t
	}
	ensure_object_members_resolved(c, call_ctx)
	if (.Instantiated in rh.object_flags) && (.Members_Resolved not_in rh.object_flags) {
		if robj0 := ct.store_object(&c.store, ret_t); robj0 != nil && robj0.target != ct.TYPE_NONE {
			ensure_object_members_resolved(c, robj0.target)
			if tobj := ct.store_object(&c.store, robj0.target); tobj == nil || len(ct.object_call_sigs(&c.store, tobj)) != 1 {
				return ret_t
			}
		}
		ensure_object_members_resolved(c, ret_t)
	}
	cobj := ct.store_object(&c.store, call_ctx)
	robj := ct.store_object(&c.store, ret_t)
	if cobj == nil || robj == nil {
		return ret_t
	}
	ccalls := ct.object_call_sigs(&c.store, cobj)
	rcalls := ct.object_call_sigs(&c.store, robj)
	if len(ccalls) != 1 || len(rcalls) != 1 {
		return ret_t
	}
	csig_ptr := ct.store_signature(&c.store, ccalls[0])
	rsig_ptr := ct.store_signature(&c.store, rcalls[0])
	if csig_ptr == nil || rsig_ptr == nil || len(csig_ptr.type_params) == 0 || len(rsig_ptr.type_params) > 0 {
		return ret_t
	}
	csig_tps := csig_ptr.type_params
	rsig := rsig_ptr^
	mentions_any := false
	for tp in csig_tps {
		if _type_mentions_target_tp(c, rsig.return_type, tp, 0) {
			mentions_any = true
			break
		}
		for p in rsig.params {
			if _type_mentions_target_tp(c, p.type_id, tp, 0) {
				mentions_any = true
				break
			}
		}
		if mentions_any {
			break
		}
	}
	if !mentions_any {
		return ret_t
	}
	tp_stack: [8]ct.Type_Id = ---
	tp_snap, tp_heap := _stack_or_heap_copy(csig_tps, tp_stack[:], c.heap_alloc)
	defer if tp_heap {
		delete(tp_snap, c.heap_alloc)
	}
	new_sig := rsig
	new_sig.type_params = tp_snap
	new_sig.target = ct.SIG_ID_NONE
	new_sig.mapper = ct.MAPPER_ID_NONE
	new_sid, add_err := ct.store_add_signature(&c.store, new_sig)
	if add_err != nil {
		return ret_t
	}
	new_obj, obj_err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	if obj_err != nil {
		return ret_t
	}
	sigs := [1]ct.Sig_Id{new_sid}
	_ = ct.object_freeze_members(&c.store, new_obj, nil, sigs[:])
	return new_obj
}

// =============================================================================
// Curried Higher-Order Generic Return Rebinding
// =============================================================================

// Rebind inner generic call/construct signature type parameters on a returned anonymous
// callable object when their constraints or defaults reference outer instantiated type
// parameters (e.g. `function makePicker<T>() { return <K extends keyof T>(o: T, k: K): T[K] => ... }`).
// Allocates a fresh anonymous object whenever any signature changes so shared generic
// return objects are never mutated in place.
@(private = "file", require_results)
_rebind_returned_callable_tparams :: proc(
	c: ^Checker,
	type_id: ct.Type_Id,
	outer_mapper: ct.Mapper_Id,
) -> ct.Type_Id {
	if outer_mapper == ct.MAPPER_ID_NONE || type_id < ct.TYPE_FIRST_DYNAMIC {
		return type_id
	}
	h := ct.store_header(&c.store, type_id)
	if h == nil || h.kind != .Object || (.Class in h.object_flags) || (.Interface in h.object_flags) || (.Reference in h.object_flags) {
		return type_id
	}
	obj := ct.store_object(&c.store, type_id)
	if obj == nil {
		return type_id
	}
	if (.Instantiated in h.object_flags) && (.Members_Resolved not_in h.object_flags) && obj.target != ct.TYPE_NONE {
		if _mapper_ends_with(c, obj.mapper, outer_mapper) {
			return type_id
		}
		target := obj.target
		ensure_object_members_resolved(c, target)
		tobj := ct.store_object(&c.store, target)
		if tobj == nil {
			return type_id
		}
		has_target_generic := false
		for sid in ct.object_call_sigs(&c.store, tobj) {
			if sig := ct.store_signature(&c.store, sid); sig != nil && len(sig.type_params) > 0 {
				has_target_generic = true
				break
			}
		}
		if !has_target_generic {
			for sid in ct.object_construct_sigs(&c.store, tobj) {
				if sig := ct.store_signature(&c.store, sid); sig != nil && len(sig.type_params) > 0 {
					has_target_generic = true
					break
				}
			}
		}
		if !has_target_generic {
			return type_id
		}
		ensure_object_members_resolved(c, type_id)
		obj = ct.store_object(&c.store, type_id)
		if obj == nil {
			return type_id
		}
	}
	obj_calls := ct.object_call_sigs(&c.store, obj)
	obj_ctors := ct.object_construct_sigs(&c.store, obj)
	if len(obj_calls) == 0 && len(obj_ctors) == 0 {
		return type_id
	}

	// Fast O(1) scan: skip completely when no signature has its own type parameters.
	has_generic_sig := false
	for sid in obj_calls {
		if sig := ct.store_signature(&c.store, sid); sig != nil && len(sig.type_params) > 0 {
			has_generic_sig = true
			break
		}
	}
	if !has_generic_sig {
		for sid in obj_ctors {
			if sig := ct.store_signature(&c.store, sid); sig != nil && len(sig.type_params) > 0 {
				has_generic_sig = true
				break
			}
		}
	}
	if !has_generic_sig {
		return type_id
	}

	call_n := len(obj_calls)
	ctor_n := len(obj_ctors)
	call_stack: [8]ct.Sig_Id = ---
	ctor_stack: [8]ct.Sig_Id = ---
	new_calls, calls_heap := _stack_or_heap_copy(obj_calls, call_stack[:], c.heap_alloc)
	new_ctors, ctors_heap := _stack_or_heap_copy(obj_ctors, ctor_stack[:], c.heap_alloc)
	defer {
		if calls_heap {
			delete(new_calls, c.heap_alloc)
		}
		if ctors_heap {
			delete(new_ctors, c.heap_alloc)
		}
	}
	if len(new_calls) != call_n || len(new_ctors) != ctor_n {
		return type_id
	}

	any_changed := false
	for sid, i in new_calls {
		rebound := _rebind_returned_sig_tparams(c, sid, outer_mapper)
		if rebound != sid {
			new_calls[i] = rebound
			any_changed = true
		}
	}
	for sid, i in new_ctors {
		rebound := _rebind_returned_sig_tparams(c, sid, outer_mapper)
		if rebound != sid {
			new_ctors[i] = rebound
			any_changed = true
		}
	}
	if !any_changed {
		return type_id
	}

	// Re-fetch source object (store pools may have grown during signature instantiation)
	// and clone into a fresh anonymous object with the rebound signatures.
	src_obj := ct.store_object(&c.store, type_id)
	props_stack: [8]ct.Prop_Info = ---
	idx_stack: [4]ct.Index_Info = ---
	props_snap, props_heap := _stack_or_heap_copy(ct.object_props(&c.store, src_obj), props_stack[:], c.heap_alloc)
	idx_snap, idx_heap := _stack_or_heap_copy(ct.object_index_infos(&c.store, src_obj), idx_stack[:], c.heap_alloc)
	defer {
		if props_heap {
			delete(props_snap, c.heap_alloc)
		}
		if idx_heap {
			delete(idx_snap, c.heap_alloc)
		}
	}

	new_obj_id, err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	if err != nil {
		return type_id
	}
	_ = ct.object_freeze_members(&c.store, new_obj_id, props_snap, new_calls, new_ctors, idx_snap)
	return new_obj_id
}

@(private = "file", require_results)
_rebind_returned_sig_tparams :: proc(
	c: ^Checker,
	sig_id: ct.Sig_Id,
	outer_mapper: ct.Mapper_Id,
) -> ct.Sig_Id {
	if sig_id == ct.SIG_ID_NONE || outer_mapper == ct.MAPPER_ID_NONE {
		return sig_id
	}
	sig := ct.store_signature(&c.store, sig_id)
	if sig == nil || len(sig.type_params) == 0 {
		return sig_id
	}

	old_stack: [8]ct.Type_Id = ---
	old_tps, old_heap := _stack_or_heap_copy(sig.type_params, old_stack[:], c.heap_alloc)
	if len(old_tps) == 0 {
		return sig_id
	}
	defer if old_heap {
		delete(old_tps, c.heap_alloc)
	}

	new_stack: [8]ct.Type_Id = ---
	new_tps, new_heap := _stack_or_heap_alloc(ct.Type_Id, new_stack[:], len(old_tps), c.heap_alloc)
	if len(new_tps) != len(old_tps) {
		return sig_id
	}
	defer if new_heap {
		delete(new_tps, c.heap_alloc)
	}

	any_changed := false
	for tp, i in old_tps {
		new_tps[i] = tp
		tpd := ct.store_type_param(&c.store, tp)
		if tpd == nil {
			continue
		}
		orig_con := tpd.constraint
		orig_def := tpd.default_type
		inst_con := instantiate_type(c, orig_con, outer_mapper) if orig_con != ct.TYPE_NONE else ct.TYPE_NONE
		inst_def := instantiate_type(c, orig_def, outer_mapper) if orig_def != ct.TYPE_NONE else ct.TYPE_NONE
		if inst_con != orig_con || inst_def != orig_def {
			tpd2 := ct.store_type_param(&c.store, tp)
			if cloned, c_err := ct.make_type_param(&c.store, tpd2.symbol, tpd2.name, inst_con, inst_def, tpd2.is_this_type, tpd2.is_const); c_err == nil {
				new_tps[i] = cloned
				any_changed = true
			}
		}
	}
	if !any_changed {
		return sig_id
	}

	rebind_mapper, m_err := ct.make_array_mapper(&c.store, old_tps, new_tps)
	if m_err != nil || rebind_mapper == ct.MAPPER_ID_NONE {
		return sig_id
	}
	for tp in new_tps {
		tpd := ct.store_type_param(&c.store, tp)
		if tpd == nil {
			continue
		}
		con := tpd.constraint
		def := tpd.default_type
		if con != ct.TYPE_NONE {
			nc := instantiate_type(c, con, rebind_mapper)
			ct.store_type_param(&c.store, tp).constraint = nc
		}
		if def != ct.TYPE_NONE {
			nd := instantiate_type(c, def, rebind_mapper)
			ct.store_type_param(&c.store, tp).default_type = nd
		}
	}

	rebound_sid := instantiate_signature(c, sig_id, rebind_mapper, false)
	if rsig := ct.store_signature(&c.store, rebound_sid); rsig != nil {
		tp_store, tp_err := make([]ct.Type_Id, len(new_tps), c.store.arena_alloc)
		if tp_err == nil {
			copy(tp_store, new_tps)
			if c.store.arena_supports_free && rsig.type_params != nil {
				delete(rsig.type_params, c.store.arena_alloc)
			}
			rsig.type_params = tp_store
		}
	}
	return rebound_sid
}
