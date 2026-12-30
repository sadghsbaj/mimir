#+vet explicit-allocators
// Conditional type evaluation, tail recursion loop, branch constraints, and permissive instantiation.
package checker

import "mimir:ast"
import "mimir:diag"
import sp "mimir:span"
import "mimir:str"
import "mimir:syntax"
import binder "mimir_check:binder"
import ct "mimir_check:types"

// =============================================================================
// Conditional Types (`T extends U ? X : Y`), `infer U [extends C]`, Tail Loop
// =============================================================================

// Build a Conditional type from AST, collecting `infer` parameters without eagerly
// resolving recursive branches so self-recursive aliases (`Awaited<T>`, `Trim<S>`) work cleanly!
@(private = "package", require_results)
_build_conditional_from_ast :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	n: ^ast.Ts_Conditional_Type,
	mapper: ct.Mapper_Id = ct.MAPPER_ID_NONE,
) -> ct.Type_Id {
	if n == nil {
		return ct.TYPE_ERROR
	}
	check_t := get_type_from_type_node(c, file_id, n.check_type)

	// Collect all `infer U [extends C]` type parameters in `n.extends_type`.
	infer_buf, _ := make([dynamic]ct.Type_Id, 0, 4, c.heap_alloc)
	defer delete(infer_buf)
	_collect_infer_params_from_ast(c, file_id, n.extends_type, &infer_buf)

	// TS2304 / invalid infer constraint: an `infer V extends U` constraint cannot reference
	// another `infer` type parameter declared in the same `extends` clause.
	if c.diags != nil && len(infer_buf) > 0 {
		for tp_id in infer_buf {
			if con := get_type_param_constraint(c, tp_id); con != ct.TYPE_NONE {
				if _type_mentions_any_in_slice(c, con, infer_buf[:], 0) {
					emit_diag(c, file_id, n.span, diag.DIAG_T_INVALID_TYPE_PARAM, "infer_constraint_references_infer", "", "")
				}
			}
		}
	}

	extends_t := get_type_from_type_node(c, file_id, n.extends_type)

	// Distributive iff the syntactic `check_type` (unwrapping parens) is a naked Type_Parameter
	// (including when wrapped in a conditional-flow `.Substitution`!).
	check_unwrapped := _unwrap_algebra_wrapper(c, check_t)
	is_dist := ct.store_kind(&c.store, check_unwrapped) == .Type_Parameter && _is_naked_type_param_ast(n.check_type)

	true_t := ct.TYPE_NONE
	false_t := ct.TYPE_NONE
	if n.id == syntax.NODE_ID_NONE && _lazy_lib_is_active(c, file_id) {
		tp_mark := _lazy_lib_tp_mark(c)
		for tp_id in infer_buf {
			if tpd := ct.store_type_param(&c.store, tp_id); tpd != nil && tpd.name != str.ATOM_NONE {
				_lazy_lib_push_type_param(c, atom_str(c, tpd.name), tp_id)
			}
		}
		true_t = get_type_from_type_node(c, file_id, n.true_type)
		_lazy_lib_tp_restore(c, tp_mark)
		false_t = get_type_from_type_node(c, file_id, n.false_type)
	}

	cond_id, _ := ct.make_conditional_type(&c.store, ct.Conditional_Data{
		infer_params    = infer_buf[:],
		decl            = binder.Node_Ref{file = file_id, node = n.id},
		check_type      = check_t,
		extends_type    = extends_t,
		true_type       = true_t,  // resolved lazily from `decl` on demand (eager for lazy `.Lib` nodes)!
		false_type      = false_t, // resolved lazily from `decl` on demand (eager for lazy `.Lib` nodes)!
		mapper          = mapper,
		is_distributive = is_dist,
	})
	return eval_conditional_type(c, cond_id)
}

@(private = "file", require_results)
_is_naked_type_param_ast :: proc "contextless" (tn: ast.Ts_Type) -> bool {
	cur := tn
	for {
		if p, ok := cur.(^ast.Ts_Parenthesized_Type); ok && p != nil {
			cur = p.type_annotation
			continue
		}
		break
	}
	ref, is_ref := cur.(^ast.Ts_Type_Reference)
	return is_ref && ref != nil && ref.type_arguments == nil
}

// Evaluate a Conditional type with an iterative tail-recursion loop (`TAIL_RECURSION_CAP = 1000`).
@(require_results)
eval_conditional_type :: proc(c: ^Checker, cond_id: ct.Type_Id) -> ct.Type_Id {
	cd := ct.store_conditional(&c.store, cond_id)
	if cd == nil {
		return cond_id
	}
	data := cd^
	return _eval_conditional_loop(c, cond_id, data, data.mapper, 0)
}

@(private = "file")
_collect_direct_any_infer_matches :: proc(
	c: ^Checker,
	target_in: ct.Type_Id,
	infer_params: []ct.Type_Id,
	matched: []bool,
	depth: int,
) {
	if depth >= 16 || target_in == ct.TYPE_NONE {
		return
	}
	target := _unwrap_algebra_wrapper(c, target_in)
	for ip, idx in infer_params {
		if target == ip {
			matched[idx] = true
			return
		}
	}
	#partial switch ct.store_kind(&c.store, target) {
	case .Union:
		if u := ct.store_union(&c.store, target); u != nil {
			for m in u.types {
				_collect_direct_any_infer_matches(c, m, infer_params, matched, depth + 1)
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, target); inter != nil {
			for m in inter.types {
				_collect_direct_any_infer_matches(c, m, infer_params, matched, depth + 1)
			}
		}
	}
}

@(private = "package", require_results)
_eval_conditional_loop :: proc(
	c: ^Checker,
	initial_cond_id: ct.Type_Id,
	start_data: ct.Conditional_Data,
	start_mapper: ct.Mapper_Id,
	start_step: int,
	force_dist_union: bool = false,
) -> ct.Type_Id {
	cur_cond_id := initial_cond_id
	cur_data := start_data
	cur_mapper := start_mapper
	hits_before := c.instantiation_limit_hits

	for step := start_step; step < TAIL_RECURSION_CAP; step += 1 {
		if _should_abort_instantiation(c, hits_before) {
			return ct.TYPE_ERROR
		}
		if !_bump_instantiation_budget(c) {
			return ct.TYPE_ERROR
		}
		inst_check := instantiate_type(c, cur_data.check_type, cur_mapper)
		inst_check = _unwrap_algebra_wrapper(c, inst_check)

		if inst_check == ct.TYPE_ERROR {
			if c.instantiation_limit_hits > hits_before || c.oom || c.file_aborted || c.store.budget_exceeded {
				return ct.TYPE_ERROR
			}
			inst_check = ct.TYPE_ANY
		}

		// Distributive `never` collapses immediately to `never` (empty union).
		if inst_check == ct.TYPE_NEVER && cur_data.is_distributive {
			return ct.TYPE_NEVER
		}

		// `any` (both distributive and non-distributive, matching `tsgo` where `any` splits
		// conditionals unless `extends any | unknown`) yields `true_branch | false_branch`,
		// inferring `any` only for `infer` params matched directly at root/union/intersection
		// of `extends_type` and falling back to each uninferred param's instantiated constraint
		// (or `unknown`).
		if inst_check == ct.TYPE_ANY {
			if c.instantiation_depth >= 24 || (step - start_step) >= 8 {
				// P15d: Emit TS2589 when `inst_check == TYPE_ANY` hits an infinite recursive
				// conditional depth overflow (same alias repeated on `active_alias_insts` or
				// tail-recursion overflow under `any`), matching `tsgo`.
				if c.diags != nil && !(c.relater.call_depth > 0 && !c.relater.report_errors) {
					is_rec_overflow := (step - start_step) >= 8
					if !is_rec_overflow && len(c.active_alias_insts) >= 8 {
						top_sym := c.active_alias_insts[len(c.active_alias_insts) - 1].sym
						same_count := 0
						for entry in c.active_alias_insts {
							if entry.sym == top_sym {
								same_count += 1
							}
						}
						if same_count >= 8 {
							is_rec_overflow = true
						}
					}
					if is_rec_overflow {
						err_file := cur_data.decl.file if cur_data.decl.file != binder.FILE_ID_NONE else c.cur_file
						err_span := sp.SPAN_EMPTY
						if err_file != c.cur_file && _should_suppress_diags_for_file(c, err_file) {
							err_file = c.cur_file
						} else if cur_data.decl != binder.NODE_REF_NONE {
							if f := binder.get_file(c.pb, cur_data.decl.file); f != nil && int(cur_data.decl.node) < len(f.nodes) {
								err_span = ast.node_span(f.nodes[cur_data.decl.node])
							}
						}
						if c.active_check_site_file == c.cur_file && c.active_check_site_span != sp.SPAN_EMPTY {
							err_file = c.active_check_site_file
							err_span = c.active_check_site_span
						}
						c.instantiation_limit_hits += 1
						c.complexity_limit_emitted = true
						c.file_had_complexity_error = true
						emit_diag(
							c,
							err_file,
							err_span,
							diag.DIAG_T_TYPE_COMPLEXITY_LIMIT,
							"instantiation_depth_limit",
							"",
							"",
							"type instantiation is excessively deep and possibly infinite",
						)
						return ct.TYPE_ERROR
					}
				}
				return ct.TYPE_ANY
			}
			t_mapper := cur_mapper
			if len(cur_data.infer_params) > 0 {
				inf_stack: [8]ct.Type_Id = ---
				inf_params, inf_heap := _stack_or_heap_copy(cur_data.infer_params, inf_stack[:], c.heap_alloc)
				any_stack: [8]ct.Type_Id = ---
				any_vals, any_heap := _stack_or_heap_alloc(ct.Type_Id, any_stack[:], len(inf_params), c.heap_alloc)
				matched_stack: [8]bool
				matched: []bool
				matched_heap := false
				if len(inf_params) <= len(matched_stack) {
					matched = matched_stack[:len(inf_params)]
				} else {
					if mb, merr := make([]bool, len(inf_params), c.heap_alloc); merr == nil {
						matched = mb
						matched_heap = true
					}
				}
				if len(inf_params) == len(cur_data.infer_params) && len(any_vals) == len(inf_params) && len(matched) == len(inf_params) {
					pattern_mapper := cur_mapper
					if pattern_mapper != ct.MAPPER_ID_NONE {
						id_inf_mapper, _ := ct.make_shadow_array_mapper(&c.store, inf_params, inf_params)
						pattern_mapper, _ = ct.merge_mappers(&c.store, id_inf_mapper, cur_mapper)
					}
					inst_ext_pattern := instantiate_type(c, cur_data.extends_type, pattern_mapper)
					_collect_direct_any_infer_matches(c, inst_ext_pattern, inf_params, matched, 0)
					for ip, i in inf_params {
						if matched[i] {
							any_vals[i] = ct.TYPE_ANY
						} else {
							raw_con := get_type_param_constraint(c, ip)
							if raw_con != ct.TYPE_NONE {
								inst_con := instantiate_type(c, raw_con, cur_mapper)
								if inst_con != ct.TYPE_NONE && inst_con != ct.TYPE_ERROR && inst_con != ip {
									any_vals[i] = inst_con
								} else {
									any_vals[i] = ct.TYPE_UNKNOWN
								}
							} else {
								any_vals[i] = ct.TYPE_UNKNOWN
							}
						}
					}
					if cur_mapper != ct.MAPPER_ID_NONE {
						if inf_m, m_err := ct.make_shadow_array_mapper(&c.store, inf_params, any_vals); m_err == nil && inf_m != ct.MAPPER_ID_NONE {
							t_mapper, _ = ct.merge_mappers(&c.store, inf_m, cur_mapper)
						}
					} else {
						if inf_m, m_err := ct.make_array_mapper(&c.store, inf_params, any_vals); m_err == nil && inf_m != ct.MAPPER_ID_NONE {
							t_mapper = inf_m
						}
					}
				}
				if matched_heap {
					delete(matched, c.heap_alloc)
				}
				if inf_heap {
					delete(inf_params, c.heap_alloc)
				}
				if any_heap {
					delete(any_vals, c.heap_alloc)
				}
			}
			t_res := _resolve_conditional_branch(c, cur_data, t_mapper, true)
			// P15d: When evaluating the true branch of an `any extends ...` conditional hits an
			// immediate self-recursive alias cycle inside a variadic tuple spread (e.g.
			// `[...TimesArray<T, 46, Iteration>, ...T[]]`) or direct alias self-call (NOT a deferred
			// mapped/object wrapper like `DeepPartial<any>`), emit TS2589 matching `tsgo`!
			if c.instantiation_limit_hits > hits_before && !c.complexity_limit_emitted &&
				c.diags != nil && !(c.relater.call_depth > 0 && !c.relater.report_errors) {
				if t_ast, t_file, has_t := _get_conditional_branch_ast(c, cur_data.decl, true); has_t && t_ast != nil {
					unw_t := _unwrap_paren_type_ast(t_ast)
					inf_span := sp.SPAN_EMPTY
					is_eager_self_rec := false
					if tup_ast, is_tup := unw_t.(^ast.Ts_Tuple_Type); is_tup && tup_ast != nil {
						for raw_el in tup_ast.element_types {
							if rest_el, is_rest := raw_el.(^ast.Ts_Rest_Type); is_rest && rest_el != nil {
								if rest_ref, is_ref := _unwrap_paren_type_ast(rest_el.type_annotation).(^ast.Ts_Type_Reference); is_ref && rest_ref != nil {
									is_eager_self_rec = true
									inf_span = ast.node_span(rest_ref)
									break
								}
							}
						}
					} else if ref_ast, is_ref := unw_t.(^ast.Ts_Type_Reference); is_ref && ref_ast != nil {
						is_eager_self_rec = true
						inf_span = ast.node_span(ref_ast)
					}
					if is_eager_self_rec {
						err_file := t_file if t_file != binder.FILE_ID_NONE else c.cur_file
						if err_file != c.cur_file && _should_suppress_diags_for_file(c, err_file) {
							err_file = c.cur_file
							inf_span = sp.SPAN_EMPTY
						}
						if c.active_check_site_file == c.cur_file && c.active_check_site_span != sp.SPAN_EMPTY {
							err_file = c.active_check_site_file
							inf_span = c.active_check_site_span
						}
						c.complexity_limit_emitted = true
						c.file_had_complexity_error = true
						emit_diag(
							c,
							err_file,
							inf_span,
							diag.DIAG_T_TYPE_COMPLEXITY_LIMIT,
							"instantiation_depth_limit",
							"",
							"",
							"type instantiation is excessively deep and possibly infinite",
						)
						return ct.TYPE_ERROR
					}
				}
			}
			if t_res == ct.TYPE_ANY {
				return ct.TYPE_ANY
			}
			if _should_abort_instantiation(c, hits_before) {
				return ct.TYPE_ERROR
			}
			// `any extends any ? T : F` and `any extends unknown ? T : F` always evaluate
			// strictly to `T` (never `T | F`, matching `tsgo`).
			if len(cur_data.infer_params) == 0 {
				inst_ext := instantiate_type(c, cur_data.extends_type, cur_mapper)
				if inst_ext == ct.TYPE_ANY || inst_ext == ct.TYPE_UNKNOWN {
					return t_res
				}
			}
			f_res := _resolve_conditional_branch(c, cur_data, cur_mapper, false)
			u, _ := ct.make_union2(&c.store, t_res, f_res)
			return u
		}

		// Distributive `boolean`: TS treats `boolean` as `true | false`, so distribute over both literals!
		check_tp := _unwrap_algebra_wrapper(c, cur_data.check_type)
		if cur_data.is_distributive && ct.store_kind(&c.store, check_tp) == .Type_Parameter && inst_check == ct.TYPE_BOOLEAN {
			t_mapper := cur_mapper
			f_mapper := cur_mapper
			sm_t, _ := ct.make_simple_mapper(&c.store, check_tp, ct.TYPE_TRUE)
			t_mapper, _ = ct.merge_mappers(&c.store, sm_t, cur_mapper)
			sm_f, _ := ct.make_simple_mapper(&c.store, check_tp, ct.TYPE_FALSE)
			f_mapper, _ = ct.merge_mappers(&c.store, sm_f, cur_mapper)
			r_true := _eval_conditional_loop(c, ct.TYPE_NONE, cur_data, t_mapper, step + 1, force_dist_union)
			if _should_abort_instantiation(c, hits_before) {
				return ct.TYPE_ERROR
			}
			r_false := _eval_conditional_loop(c, ct.TYPE_NONE, cur_data, f_mapper, step + 1, force_dist_union)
			res, _ := ct.make_union2(&c.store, r_true, r_false)
			return res
		}

		// Distributive union: distribute over concrete unions AND unions whose instantiable members
		// are all closed structural containers (`.Object` / non-variadic `.Tuple`) or — for small
		// mixed unions (`len <= 8` with at least one concrete/non-TP member) — bare `.Type_Parameter`
		// (e.g. `Awaited<T | typeof ABORTED>`). Avoids multiplying pure-TP unions (`TB | A`) or
		// deferred `.Indexed_Access`/`.Conditional`/`.Mapped` members (e.g. Kysely builders).
		// Guard `check_tp == .Type_Parameter` so synthetic conditionals with non-TP `check_type` cannot loop.
		if cur_data.is_distributive && ct.store_kind(&c.store, check_tp) == .Type_Parameter && ct.store_kind(&c.store, inst_check) == .Union {
			can_dist_union := true
			if !force_dist_union {
				if u_chk := ct.store_union(&c.store, inst_check); u_chk != nil {
					allow_bare_tp := len(u_chk.types) <= 8
					allow_mixed_index := len(u_chk.types) <= 64 && _is_simple_exclude_extract_conditional(c, cur_data, cur_mapper)
					has_bare_tp := false
					has_non_tp := false
					has_index := false
					has_concrete_key := false
					for m in u_chk.types {
						mk := ct.store_kind(&c.store, m)
						if mk == .Type_Parameter {
							has_bare_tp = true
							if !allow_bare_tp {
								can_dist_union = false
								break
							}
							continue
						}
						if mk == .Index && allow_mixed_index {
							has_index = true
							has_non_tp = true
							continue
						}
						has_non_tp = true
						if !_is_non_distributable_container(c, m) && _is_instantiable_type(c, m) {
							can_dist_union = false
							break
						}
						if !_is_instantiable_type(c, m) {
							has_concrete_key = true
						}
					}
					if has_bare_tp && !has_non_tp {
						can_dist_union = false
					}
					if has_index && !has_concrete_key {
						can_dist_union = false
					}
				}
			}
			if can_dist_union {
				if fast_res, fast_ok := _try_distribute_conditional_by_ref_arg(c, cur_data, inst_check, cur_mapper, step); fast_ok {
					return fast_res
				}
				u := ct.store_union(&c.store, inst_check)
				if u != nil && len(u.types) > 0 {
					u_copy, u_err := make([]ct.Type_Id, len(u.types), c.heap_alloc)
					if u_err != nil {
						return ct.TYPE_ERROR
					}
					defer delete(u_copy, c.heap_alloc)
					copy(u_copy, u.types)

					results, r_err := make([]ct.Type_Id, len(u_copy), c.heap_alloc)
					if r_err != nil {
						return ct.TYPE_ERROR
					}
					defer delete(results, c.heap_alloc)

					for m, i in u_copy {
						if _should_abort_instantiation(c, hits_before) {
							return ct.TYPE_ERROR
						}
						mem_mapper := cur_mapper
						if cur_mapper != ct.MAPPER_ID_NONE {
							sm, _ := ct.make_shadow_simple_mapper(&c.store, check_tp, m)
							mem_mapper, _ = ct.merge_mappers(&c.store, sm, cur_mapper)
						} else {
							mem_mapper, _ = ct.make_simple_mapper(&c.store, check_tp, m)
						}
						results[i] = _eval_conditional_loop(c, ct.TYPE_NONE, cur_data, mem_mapper, step + 1, force_dist_union)
						if results[i] == ct.TYPE_ANY {
							return ct.TYPE_ANY
						}
					}
					res, _ := ct.make_union(&c.store, results)
					return res
				}
			}
		}

		// Evaluate `extends` check + `infer U [extends C]` pattern matching!
		branch_is_true := false
		branch_mapper := cur_mapper

		// If check_type still contains an uninstantiated type parameter (e.g. `T`, `[T]`, `Promise<T>`, `OK<Output>`):
		// - For non-distributive conditionals OR non-distributable structural containers (`.Object` / non-variadic `.Tuple`,
		//   which can never instantiate to `never` or a union), attempt sound early resolution before deferring!
		if _is_instantiable_type(c, inst_check) {
			decided := false

			if !cur_data.is_distributive && len(cur_data.infer_params) == 0 {
				inst_ext := instantiate_type(c, cur_data.extends_type, cur_mapper)
				if inst_ext != ct.TYPE_ERROR {
					ext_flags := ct.store_flags(&c.store, inst_ext)
					// O(1) fast path for `[X] extends [unknown]` / `[X] extends [any]` without
					// allocating permissive or restrictive instantiations!
					if ct.store_kind(&c.store, inst_check) == .Tuple &&
						ct.store_kind(&c.store, inst_ext) == .Tuple {
						c_tup := ct.store_tuple(&c.store, inst_check)
						e_tup := ct.store_tuple(&c.store, inst_ext)
						if c_tup != nil && e_tup != nil &&
							(!c_tup.is_readonly || e_tup.is_readonly) &&
							len(c_tup.elem_types) == 1 && len(c_tup.elem_flags) == 1 &&
							(c_tup.elem_flags[0] & {.Optional, .Rest, .Variadic}) == {} &&
							len(e_tup.elem_types) == 1 && len(e_tup.elem_flags) == 1 &&
							(e_tup.elem_flags[0] & {.Optional, .Rest, .Variadic}) == {} &&
							(e_tup.elem_types[0] == ct.TYPE_UNKNOWN || e_tup.elem_types[0] == ct.TYPE_ANY) {
							return _resolve_conditional_branch(c, cur_data, cur_mapper, true)
						}
					}
					// Restrictive check: `extends any` / `extends unknown` is unconditionally true!
					if (ext_flags & ct.Type_Flags{.Any, .Unknown}) != {} {
						branch_is_true = true
						decided = true
					} else if c.eval_depth < MAX_EVAL_DEPTH / 2 {
						saved_diags := c.diags
						c.diags = nil
						defer c.diags = saved_diags
						// Permissive check (replace type params with TYPE_WILDCARD): detects definitely-false early!
						perm_check := _get_permissive_instantiation(c, inst_check, 0)
						perm_ext := _get_permissive_instantiation(c, inst_ext, 0)
						if !is_type_assignable_to(c, perm_check, perm_ext) {
							branch_is_true = false
							decided = true
						} else {
							// Restrictive check: detects definitely-true early (never widen `inst_ext` type params,
							// and never allow an `any`-bearing constraint like `Record<string, any>[K] == any`
							// to prematurely constant-fold a generic conditional to `true`!).
							rest_check := _get_restrictive_instantiation(c, inst_check, 0)
							if rest_check != ct.TYPE_ANY && !_type_contains_any(c, rest_check, 0) &&
								_is_assignable_in_conditional(c, rest_check, inst_ext) &&
								!(ct.store_kind(&c.store, rest_check) == .Conditional && is_type_assignable_to(c, rest_check, ct.TYPE_NEVER)) {
								branch_is_true = true
								decided = true
							}
						}
					}
				}
			} else if cur_data.is_distributive && len(cur_data.infer_params) == 0 && _is_non_distributable_container(c, inst_check) {
				// Sound early resolution for non-distributable structural containers (`.Object`,
				// non-variadic `.Tuple`, or intersection thereof) in distributive conditionals
				// (e.g. `Awaited`'s `T extends null | undefined`, `NonNullable<Box<T>>`, and
				// Zustand's `TakeTwo<[partial: S | ..., replace?: false]>` checking `{ length: 0 }`).
				inst_ext := instantiate_type(c, cur_data.extends_type, cur_mapper)
				if inst_ext != ct.TYPE_ERROR {
					ext_flags := ct.store_flags(&c.store, inst_ext)
					if (ext_flags & ct.Type_Flags{.Any, .Unknown}) != {} {
						branch_is_true = true
						decided = true
					} else if _is_strictly_non_object_type(c, inst_ext) {
						branch_is_true = false
						decided = true
					} else if ct.store_kind(&c.store, inst_check) == .Tuple {
						// Non-variadic tuples have statically fixed length even when element types contain
						// free type parameters (e.g. `TakeTwo<[partial: S | ..., replace?: false]>` vs `{ length: 0 }`).
						if c.eval_depth < MAX_EVAL_DEPTH / 2 {
							saved_diags := c.diags
							c.diags = nil
							defer c.diags = saved_diags
							perm_check := _get_permissive_instantiation(c, inst_check, 0)
							perm_ext := _get_permissive_instantiation(c, inst_ext, 0)
							if !_is_assignable_in_conditional(c, perm_check, perm_ext) {
								branch_is_true = false
								decided = true
							} else {
								rest_check := _get_restrictive_instantiation(c, inst_check, 0)
								if rest_check != ct.TYPE_ANY && !_type_contains_any(c, rest_check, 0) &&
									_is_assignable_in_conditional(c, rest_check, inst_ext) &&
									!(ct.store_kind(&c.store, rest_check) == .Conditional && is_type_assignable_to(c, rest_check, ct.TYPE_NEVER)) {
									branch_is_true = true
									decided = true
								}
							}
						}
					} else if (ct.store_kind(&c.store, inst_check) == .Object ||
							ct.store_kind(&c.store, inst_check) == .Intersection) &&
						_is_definite_false_distributive_object(c, inst_check, inst_ext) {
						branch_is_true = false
						decided = true
					} else if c.eval_depth < MAX_EVAL_DEPTH / 2 {
						saved_diags := c.diags
						c.diags = nil
						defer c.diags = saved_diags
						rest_check := _get_restrictive_instantiation(c, inst_check, 0)
						if rest_check != ct.TYPE_ANY && !_type_contains_any(c, rest_check, 0) &&
							_is_assignable_in_conditional(c, rest_check, inst_ext) &&
							!(ct.store_kind(&c.store, rest_check) == .Conditional && is_type_assignable_to(c, rest_check, ct.TYPE_NEVER)) {
							branch_is_true = true
							decided = true
						}
					}
				}
			} else if len(cur_data.infer_params) > 0 &&
				(_is_non_distributable_container(c, inst_check) ||
					(!cur_data.is_distributive &&
						ct.store_kind(&c.store, inst_check) == .Union &&
						_is_callable_or_union_of_callables(c, inst_check))) {
				// Zero-allocation sound early resolution with `infer` on structural containers
				// (`.Object` / non-variadic `.Tuple`), e.g. `Awaited<Promise<T>>` -> `Awaited<T>`
				// and `Awaited<QueryResult<R>>` / `Awaited<OK<Output>>` -> non-thenable unwrap,
				// plus non-distributive `UnionToIntersection` on already-distributed `.Union` of callables!
				inf_stack: [8]ct.Type_Id = ---
				inf_params, inf_heap := _stack_or_heap_copy(cur_data.infer_params, inf_stack[:], c.heap_alloc)
				if len(inf_params) == len(cur_data.infer_params) {
					pattern_mapper := cur_mapper
					if pattern_mapper != ct.MAPPER_ID_NONE {
						id_inf_mapper, _ := ct.make_shadow_array_mapper(&c.store, inf_params, inf_params)
						pattern_mapper, _ = ct.merge_mappers(&c.store, id_inf_mapper, cur_mapper)
					}
					inst_ext_pattern := instantiate_type(c, cur_data.extends_type, pattern_mapper)

					slots_stack: [8]_Infer_Slot
					slots: []_Infer_Slot
					slots_heap := false
					if len(inf_params) <= len(slots_stack) {
						slots = slots_stack[:len(inf_params)]
					} else if s_buf, s_err := make([]_Infer_Slot, len(inf_params), c.heap_alloc); s_err == nil {
						slots = s_buf
						slots_heap = true
					}

					vals_stack: [8]ct.Type_Id = ---
					inferred_vals, vals_heap := _stack_or_heap_alloc(ct.Type_Id, vals_stack[:], len(inf_params), c.heap_alloc)

					if len(slots) == len(inf_params) && len(inferred_vals) == len(inf_params) {
						hit_inst := false
						match_ok := _match_infer_pattern(c, inst_check, inst_ext_pattern, inf_params, slots, 0, false, &hit_inst)
						if !match_ok && hit_inst && !_type_contains_any(c, inst_check, 0) {
							// Retry without `hit_inst` for sound definitely-true matching when
							// `source` contains `unknown` matched against `any` (e.g. `Awaited`'s
							// `(value: T) => unknown` vs `(value: infer V, ...args: infer _) => any`);
							// `_finalize_and_check_infer_match` enforces full constraint & assignability checks!
							for &sl in slots {
								sl = {}
							}
							match_ok = _match_infer_pattern(c, inst_check, inst_ext_pattern, inf_params, slots, 0, false, nil)
						}
						if match_ok {
							if merged_m, ok := _finalize_and_check_infer_match(c, inst_check, inst_ext_pattern, cur_mapper, inf_params, slots, inferred_vals); ok {
								branch_is_true = true
								branch_mapper = merged_m
								decided = true
							}
						}
						if !decided {
							if merged_m, ok := _try_match_infer_overloaded(c, inst_check, inst_ext_pattern, cur_mapper, inf_params, slots, inferred_vals, &hit_inst); ok {
								branch_is_true = true
								branch_mapper = merged_m
								decided = true
							} else if hit_inst && !_type_contains_any(c, inst_check, 0) {
								if merged_m2, ok2 := _try_match_infer_overloaded(c, inst_check, inst_ext_pattern, cur_mapper, inf_params, slots, inferred_vals, nil); ok2 {
									branch_is_true = true
									branch_mapper = merged_m2
									decided = true
								}
							}
							if !decided && !match_ok && !hit_inst {
								// Structural mismatch independent of free type parameters (e.g. missing required
								// property `then` on a closed object/interface without string index signature).
								branch_is_true = false
								decided = true
							} else if !decided && !match_ok && c.eval_depth < MAX_EVAL_DEPTH / 2 && _is_non_distributable_container(c, inst_check) {
								// P15a: Permissive definite-false check on non-distributable containers even
								// when `len(infer_params) > 0` (replacing all free/infer params with WILDCARD).
								saved_diags := c.diags
								c.diags = nil
								perm_ext := _get_permissive_instantiation(c, inst_ext_pattern, 0)
								if perm_ext != ct.TYPE_WILDCARD && perm_ext != ct.TYPE_ANY && perm_ext != ct.TYPE_UNKNOWN {
									inst_k := ct.store_kind(&c.store, inst_check)
									if inst_k == .Object {
										if _is_definite_false_distributive_object(c, inst_check, perm_ext) {
											branch_is_true = false
											decided = true
										}
									} else if inst_k == .Intersection && _is_definite_false_distributive_object(c, inst_check, perm_ext) {
										branch_is_true = false
										decided = true
									} else {
										perm_check := _get_permissive_instantiation(c, inst_check, 0)
										if perm_check != ct.TYPE_WILDCARD && !_is_assignable_in_conditional(c, perm_check, perm_ext) {
											branch_is_true = false
											decided = true
										}
									}
								}
								c.diags = saved_diags
							}
						}
					}

					if slots_heap {
						delete(slots, c.heap_alloc)
					}
					if vals_heap {
						delete(inferred_vals, c.heap_alloc)
					}
				}
				if inf_heap {
					delete(inf_params, c.heap_alloc)
				}
			}

			if !decided {
				if cur_cond_id != ct.TYPE_NONE && cur_mapper == ct.store_conditional(&c.store, cur_cond_id).mapper {
					return cur_cond_id
				}
				deferred_data := cur_data
				deferred_data.mapper = cur_mapper
				deferred_data.resolved_true = ct.TYPE_NONE
				deferred_data.resolved_false = ct.TYPE_NONE
				deferred_id, _ := ct.make_conditional_type(&c.store, deferred_data)
				return deferred_id
			}
		} else if len(cur_data.infer_params) > 0 {
			// Copy infer_params using stack fast-path (zero heap alloc for <= 8 infer params).
			inf_stack: [8]ct.Type_Id = ---
			inf_params, inf_heap := _stack_or_heap_copy(cur_data.infer_params, inf_stack[:], c.heap_alloc)
			if len(inf_params) != len(cur_data.infer_params) {
				if inf_heap {
					delete(inf_params, c.heap_alloc)
				}
				return ct.TYPE_ERROR
			}

			// Instantiate non-infer outer type parameters inside `extends_type` while keeping `infer_params` free!
			// Mask `inf_params -> inf_params` in front of `cur_mapper` so recursive conditionals reusing the
			// same `infer` AST Type_Ids (e.g. `SnakeToCamel`, `Split`, `Reverse`) do not substitute outer bindings.
			pattern_mapper := cur_mapper
			if pattern_mapper != ct.MAPPER_ID_NONE {
				id_inf_mapper, _ := ct.make_shadow_array_mapper(&c.store, inf_params, inf_params)
				pattern_mapper, _ = ct.merge_mappers(&c.store, id_inf_mapper, cur_mapper)
			}
			inst_ext_pattern := instantiate_type(c, cur_data.extends_type, pattern_mapper)

			slots_stack: [8]_Infer_Slot
			slots: []_Infer_Slot
			slots_heap := false
			if len(inf_params) <= len(slots_stack) {
				slots = slots_stack[:len(inf_params)]
			} else {
				s_buf, s_err := make([]_Infer_Slot, len(inf_params), c.heap_alloc)
				if s_err != nil {
					if inf_heap {
						delete(inf_params, c.heap_alloc)
					}
					return ct.TYPE_ERROR
				}
				slots = s_buf
				slots_heap = true
			}

			vals_stack: [8]ct.Type_Id = ---
			inferred_vals, vals_heap := _stack_or_heap_alloc(ct.Type_Id, vals_stack[:], len(inf_params), c.heap_alloc)
			if len(inferred_vals) != len(inf_params) {
				if inf_heap {
					delete(inf_params, c.heap_alloc)
				}
				if slots_heap {
					delete(slots, c.heap_alloc)
				}
				if vals_heap {
					delete(inferred_vals, c.heap_alloc)
				}
				return ct.TYPE_ERROR
			}

			match_ok := _match_infer_pattern(c, inst_check, inst_ext_pattern, inf_params, slots, 0, false)
			if match_ok {
				if merged_m, ok := _finalize_and_check_infer_match(c, inst_check, inst_ext_pattern, cur_mapper, inf_params, slots, inferred_vals); ok {
					branch_is_true = true
					branch_mapper = merged_m
				}
			}
			if !branch_is_true {
				if merged_m, ok := _try_match_infer_overloaded(c, inst_check, inst_ext_pattern, cur_mapper, inf_params, slots, inferred_vals, nil); ok {
					branch_is_true = true
					branch_mapper = merged_m
				}
			}

			if inf_heap {
				delete(inf_params, c.heap_alloc)
			}
			if slots_heap {
				delete(slots, c.heap_alloc)
			}
			if vals_heap {
				delete(inferred_vals, c.heap_alloc)
			}
		} else {
			inst_ext := instantiate_type(c, cur_data.extends_type, cur_mapper)
			if _is_instantiable_type(c, inst_ext) {
				if cur_cond_id != ct.TYPE_NONE && cur_mapper == ct.store_conditional(&c.store, cur_cond_id).mapper {
					return cur_cond_id
				}
				deferred_data := cur_data
				deferred_data.mapper = cur_mapper
				deferred_data.resolved_true = ct.TYPE_NONE
				deferred_data.resolved_false = ct.TYPE_NONE
				deferred_id, _ := ct.make_conditional_type(&c.store, deferred_data)
				return deferred_id
			}
			branch_is_true = _is_assignable_in_conditional(c, inst_check, inst_ext)
		}

		// Try tail-recursion step on the chosen branch AST!
		branch_ast, branch_file, has_ast := _get_conditional_branch_ast(c, cur_data.decl, branch_is_true)
		if has_ast && branch_ast != nil {
			unwrapped := _unwrap_paren_type_ast(branch_ast)

			// Tail Case A: Branch is directly another Conditional type!
			// Reuse or create the node-cached uninstantiated Conditional root (WITHOUT evaluating
			// it under `mapper = NONE`) so nested conditionals allocate ZERO per-step nodes and
			// preserve canonical `origin` for `cond_inst_cache`!
			if next_cond_ast, is_cond := unwrapped.(^ast.Ts_Conditional_Type); is_cond && next_cond_ast != nil {
				can_cache_root := (c.diags != nil || !c.has_diag_bag || branch_file != c.cur_file) &&
					c.cond_flow_active_len == 0 &&
					(c.cur_this_type == ct.TYPE_NONE || _is_top_level_type_alias_node(c, branch_file, next_cond_ast.id))
				if can_cache_root {
					if cached := _get_cached_node_type(c, branch_file, next_cond_ast.id); cached != ct.TYPE_NONE && ct.store_kind(&c.store, cached) == .Conditional {
						if next_cd := ct.store_conditional(&c.store, cached); next_cd != nil && next_cd.mapper == ct.MAPPER_ID_NONE {
							cur_cond_id = ct.TYPE_NONE
							cur_data = next_cd^
							cur_mapper = branch_mapper
							continue
						}
					}
				}
				saved_diags := c.diags
				if branch_mapper != ct.MAPPER_ID_NONE {
					c.diags = nil
				}
				saved_tail_this := c.cur_this_type
				if decl_this := _find_enclosing_decl_this_type(c, cur_data.decl); decl_this != ct.TYPE_NONE {
					c.cur_this_type = decl_this
				}
				next_check := get_type_from_type_node(c, branch_file, next_cond_ast.check_type)
				next_inf, _ := make([dynamic]ct.Type_Id, 0, 4, c.heap_alloc)
				_collect_infer_params_from_ast(c, branch_file, next_cond_ast.extends_type, &next_inf)
				next_ext := get_type_from_type_node(c, branch_file, next_cond_ast.extends_type)
				c.cur_this_type = saved_tail_this
				c.diags = saved_diags
				next_dist := ct.store_kind(&c.store, _unwrap_algebra_wrapper(c, next_check)) == .Type_Parameter &&
					_is_naked_type_param_ast(next_cond_ast.check_type)

				root_id, _ := ct.make_conditional_type(&c.store, ct.Conditional_Data{
					infer_params    = next_inf[:],
					decl            = binder.Node_Ref{file = branch_file, node = next_cond_ast.id},
					check_type      = next_check,
					extends_type    = next_ext,
					mapper          = ct.MAPPER_ID_NONE,
					is_distributive = next_dist,
				})
				delete(next_inf)
				if can_cache_root && root_id != ct.TYPE_NONE && !c.oom && c.instantiation_limit_hits == hits_before &&
					(_is_instantiable_type(c, next_check) || _is_instantiable_type(c, next_ext)) {
					_cache_node_type(c, branch_file, next_cond_ast.id, root_id)
				}

				if root_id == ct.TYPE_NONE {
					c.oom = true
					return ct.TYPE_ERROR
				}
				next_cd := ct.store_conditional(&c.store, root_id)
				if next_cd == nil {
					c.oom = true
					return ct.TYPE_ERROR
				}
				cur_cond_id = ct.TYPE_NONE
				cur_data = next_cd^
				cur_mapper = branch_mapper
				continue
			}

			// Tail Case B: Branch is a generic Type Alias reference whose body is a Conditional type!
			if ref_ast, is_ref := unwrapped.(^ast.Ts_Type_Reference); is_ref && ref_ast != nil {
				if next_data, next_mapper, is_tail := _try_prepare_tail_alias_step(c, branch_file, ref_ast, branch_mapper); is_tail {
					cur_cond_id = ct.TYPE_NONE
					cur_data = next_data
					cur_mapper = next_mapper
					continue
				}
			}
		}

		// Non-tail branch: evaluate and return!
		return _resolve_conditional_branch(c, cur_data, branch_mapper, branch_is_true)
	}

	// Tail-recursion cap reached (`TAIL_RECURSION_CAP = 1000`): emit clean diagnostic!
	err_file := cur_data.decl.file if cur_data.decl.file != binder.FILE_ID_NONE else c.cur_file
	err_span := sp.SPAN_EMPTY
	if err_file != c.cur_file && _should_suppress_diags_for_file(c, err_file) {
		err_file = c.cur_file
	} else if cur_data.decl != binder.NODE_REF_NONE {
		if f := binder.get_file(c.pb, cur_data.decl.file); f != nil && int(cur_data.decl.node) < len(f.nodes) {
			err_span = ast.node_span(f.nodes[cur_data.decl.node])
		}
	}
	if c.active_check_site_file == c.cur_file && c.active_check_site_span != sp.SPAN_EMPTY {
		err_file = c.active_check_site_file
		err_span = c.active_check_site_span
	}
	c.complexity_limit_emitted = true
	if c.diags != nil {
		c.file_had_complexity_error = true
	}
	emit_diag(
		c,
		err_file,
		err_span,
		diag.DIAG_T_TYPE_COMPLEXITY_LIMIT,
		"tail_recursion_limit",
		"",
		"",
		"type instantiation is excessively deep and possibly infinite",
	)
	return ct.TYPE_ERROR
}

@(private = "file", require_results)
_is_distinct_unit_literal :: #force_inline proc "contextless" (s: ^ct.Type_Store, tid: ct.Type_Id) -> bool {
	f := ct.store_flags(s, tid)
	return (f & ct.TYPE_FLAGS_LITERAL) != {} && (.Enum_Literal not_in f)
}

@(private = "file", require_results)
_iface_has_direct_param_prop :: proc(c: ^Checker, iface_id, tp_id: ct.Type_Id) -> bool {
	ensure_object_members_resolved(c, iface_id)
	obj := ct.store_object(&c.store, iface_id)
	if obj == nil {
		return false
	}
	for p in ct.object_props(&c.store, obj) {
		if (.Optional not_in p.flags) && (.Private not_in p.flags) && (.Protected not_in p.flags) && p.type_id == tp_id {
			return true
		}
	}
	return false
}

// Fast path mirroring tsrs's `try_distribute_conditional_by_ref_arg`:
// When a distributive conditional `T extends Target<..., Lit, ...> ? X : never` distributes
// over a large union (`>= 8` members) of `Target<...>` references, skip members whose
// discriminant type argument is a distinct unit literal != `Lit` (guaranteed to yield `never`).
@(private = "file", require_results)
_try_distribute_conditional_by_ref_arg :: proc(
	c: ^Checker,
	cur_data: ct.Conditional_Data,
	inst_check: ct.Type_Id,
	cur_mapper: ct.Mapper_Id,
	step: int,
) -> (ct.Type_Id, bool) {
	if !cur_data.is_distributive || ct.store_kind(&c.store, cur_data.check_type) != .Type_Parameter {
		return ct.TYPE_NONE, false
	}
	u := ct.store_union(&c.store, inst_check)
	if u == nil || len(u.types) < 8 {
		return ct.TYPE_NONE, false
	}

	// False branch MUST be unconditionally `never`.
	false_is_never := cur_data.false_type == ct.TYPE_NEVER
	if !false_is_never && cur_data.false_type == ct.TYPE_NONE {
		if f_ast, _, ok := _get_conditional_branch_ast(c, cur_data.decl, false); ok && f_ast != nil {
			_, false_is_never = _unwrap_paren_type_ast(f_ast).(^ast.Ts_Never_Keyword)
		}
	}
	if !false_is_never {
		return ct.TYPE_NONE, false
	}

	// `extends_type` must be a generic Type_Reference `Target<...>` (not tuple, no alias).
	ext_h := ct.store_header(&c.store, cur_data.extends_type)
	if ext_h == nil || ext_h.kind != .Object || (.Reference not_in ext_h.object_flags) ||
		(.Tuple in ext_h.object_flags) || ext_h.alias_symbol != binder.SYMBOL_ID_NONE {
		return ct.TYPE_NONE, false
	}
	ext_obj := ct.store_object(&c.store, cur_data.extends_type)
	ext_type_args := ct.object_type_args(&c.store, ext_obj)
	if ext_obj == nil || ext_obj.target == ct.TYPE_NONE || len(ext_type_args) == 0 {
		return ct.TYPE_NONE, false
	}
	target_iface := ext_obj.target

	// Fast bailout on unrelated unions: check first 4 members for a matching Target ref.
	has_matching_member := false
	probe_n := min(4, len(u.types))
	for i in 0 ..< probe_n {
		m := u.types[i]
		mh := ct.store_header(&c.store, m)
		if mh != nil && mh.kind == .Object && (.Reference in mh.object_flags) {
			if mobj := ct.store_object(&c.store, m); mobj != nil && mobj.target == target_iface {
				has_matching_member = true
				break
			}
		}
	}
	if !has_matching_member {
		return ct.TYPE_NONE, false
	}

	th := ct.store_header(&c.store, target_iface)
	if th == nil || th.symbol == binder.SYMBOL_ID_NONE ||
		((.Interface not_in th.object_flags) && (.Class not_in th.object_flags)) {
		return ct.TYPE_NONE, false
	}

	// Snapshot `ext_args` before variance probing (store may grow).
	ext_args_stack: [8]ct.Type_Id = ---
	ext_args, ext_heap := _stack_or_heap_copy(ext_type_args, ext_args_stack[:], c.heap_alloc)
	if len(ext_args) != len(ext_type_args) {
		return ct.TYPE_NONE, false
	}
	defer if ext_heap {
		delete(ext_args, c.heap_alloc)
	}

	variances := get_type_param_variances(c, th.symbol)
	if len(variances) == 0 || len(variances) != len(ext_args) {
		return ct.TYPE_NONE, false
	}
	tobj := ct.store_object(&c.store, target_iface)
	if tobj == nil || len(ct.object_type_params(&c.store, tobj)) != len(variances) {
		return ct.TYPE_NONE, false
	}

	// Locate a discriminant parameter index bound to a concrete distinct unit literal.
	disc_idx := -1
	target_lit := ct.TYPE_NONE
	has_direct_prop := false
	for arg, i in ext_args {
		v := variances[i]
		if (.Covariant not_in v && .Contravariant not_in v) || (.Unmeasurable in v) || (.Unreliable in v) {
			continue
		}
		if arg == cur_data.check_type {
			continue
		}
		is_inf := false
		for ip in cur_data.infer_params {
			if ip == arg {
				is_inf = true
				break
			}
		}
		if is_inf {
			continue
		}
		concrete := instantiate_type(c, arg, cur_mapper)
		if _is_distinct_unit_literal(&c.store, concrete) {
			tobj_now := ct.store_object(&c.store, target_iface)
			t_params_now := ct.object_type_params(&c.store, tobj_now)
			direct := tobj_now != nil && i < len(t_params_now) &&
				_iface_has_direct_param_prop(c, target_iface, t_params_now[i])
			disc_idx = i
			target_lit = ct.get_regular_type(&c.store, concrete)
			has_direct_prop = direct
			if direct {
				break
			}
		}
	}
	if disc_idx < 0 || target_lit == ct.TYPE_NONE {
		return ct.TYPE_NONE, false
	}
	if !has_direct_prop {
		// Without a direct required discriminant property, require all variances to be reliable.
		for v in variances {
			if (.Unmeasurable in v) || (.Unreliable in v) {
				return ct.TYPE_NONE, false
			}
		}
	}

	// Re-fetch union slice (variance probing / member resolution may have grown store).
	u_now := ct.store_union(&c.store, inst_check)
	if u_now == nil || len(u_now.types) == 0 {
		return ct.TYPE_NONE, false
	}
	u_copy, u_err := make([]ct.Type_Id, len(u_now.types), c.heap_alloc)
	if u_err != nil {
		return ct.TYPE_NONE, false
	}
	defer delete(u_copy, c.heap_alloc)
	copy(u_copy, u_now.types)

	kept, k_err := make([dynamic]ct.Type_Id, 0, 8, c.heap_alloc)
	if k_err != nil {
		return ct.TYPE_NONE, false
	}
	defer delete(kept)

	arity := len(variances)
	for m in u_copy {
		skip := false
		mh := ct.store_header(&c.store, m)
		if mh != nil && mh.kind == .Object && (.Reference in mh.object_flags) && (.Tuple not_in mh.object_flags) {
			if mobj := ct.store_object(&c.store, m); mobj != nil && mobj.target == target_iface {
				m_args := ct.object_type_args(&c.store, mobj)
				if len(m_args) == arity {
					disc_arg := m_args[disc_idx]
					if _is_distinct_unit_literal(&c.store, disc_arg) && ct.get_regular_type(&c.store, disc_arg) != target_lit {
						if has_direct_prop {
							skip = true
						} else {
							args_safe := true
							for a in m_args {
								af := ct.store_flags(&c.store, a)
								if (af & ct.Type_Flags{.Any, .Never, .Error_Flag, .Void}) != {} {
									args_safe = false
									break
								}
							}
							skip = args_safe
						}
					}
				}
			}
		}
		if !skip {
			_, _ = append(&kept, m)
		}
	}

	if len(kept) == 0 {
		return ct.TYPE_NEVER, true
	}

	results, r_err := make([]ct.Type_Id, len(kept), c.heap_alloc)
	if r_err != nil {
		return ct.TYPE_NONE, false
	}
	defer delete(results, c.heap_alloc)

	for m, i in kept {
		mem_mapper := cur_mapper
		if cur_mapper != ct.MAPPER_ID_NONE {
			sm, _ := ct.make_shadow_simple_mapper(&c.store, cur_data.check_type, m)
			mem_mapper, _ = ct.merge_mappers(&c.store, sm, cur_mapper)
		} else {
			mem_mapper, _ = ct.make_simple_mapper(&c.store, cur_data.check_type, m)
		}
		results[i] = _eval_conditional_loop(c, ct.TYPE_NONE, cur_data, mem_mapper, step + 1)
	}
	res, _ := ct.make_union(&c.store, results)
	return res, true
}

@(private = "file", require_results)
_find_enclosing_decl_this_type :: proc(c: ^Checker, decl: binder.Node_Ref) -> ct.Type_Id {
	if c == nil || c.pb == nil || decl.file == binder.FILE_ID_NONE || decl.node == syntax.NODE_ID_NONE {
		return ct.TYPE_NONE
	}
	f := binder.get_file(c.pb, decl.file)
	if f == nil || int(decl.node) >= len(f.parents) || int(decl.node) >= len(f.nodes) {
		return ct.TYPE_NONE
	}
	cur := f.parents[decl.node]
	for steps := 0; cur != syntax.NODE_ID_NONE && int(cur) < len(f.nodes) && steps < 128; steps += 1 {
		#partial switch _ in f.nodes[cur] {
		case ^ast.Ts_Interface_Declaration, ^ast.Class_Node:
			if int(cur) < len(f.node_symbol) {
				sym := f.node_symbol[cur]
				if sym != binder.SYMBOL_ID_NONE {
					canon := binder.get_canonical_symbol(c.pb, sym)
					decl_t := c.declared_types[canon] if int(canon) < len(c.declared_types) else ct.TYPE_NONE
					if decl_t == ct.TYPE_NONE {
						decl_t = get_declared_type_of_symbol(c, canon)
					}
					if obj := ct.store_object(&c.store, decl_t); obj != nil && obj.this_type != ct.TYPE_NONE {
						return obj.this_type
					}
				}
			}
			return ct.TYPE_NONE
		case ^ast.Ts_Type_Alias_Declaration, ^ast.Program:
			return ct.TYPE_NONE
		}
		if int(cur) >= len(f.parents) {
			break
		}
		cur = f.parents[cur]
	}
	return ct.TYPE_NONE
}

@(private = "package", require_results)
_resolve_conditional_branch :: proc(
	c: ^Checker,
	data: ct.Conditional_Data,
	mapper: ct.Mapper_Id,
	is_true: bool,
	suppress_raw_diags: bool = false,
) -> ct.Type_Id {
	stored := data.true_type if is_true else data.false_type
	if stored != ct.TYPE_NONE {
		return instantiate_type(c, stored, mapper)
	}
	branch_ast, branch_file, ok := _get_conditional_branch_ast(c, data.decl, is_true)
	if !ok || branch_ast == nil {
		return ct.TYPE_ERROR
	}
	// When resolving a conditional branch AST strictly to apply a substitution/instantiation
	// `mapper` (or expression-level narrowing `Substitution(X, U)`), suppress diagnostics on the
	// uninstantiated raw AST so narrowed types do not trigger false constraint errors before
	// substitution is applied. Also clear any outer conditional-branch flow stack and suppress
	// raw branch diags for type-alias conditionals (always checked by
	// `_check_deferred_conditional_branches` with full `cond_flow_substs` narrowing).
	saved_cond_flow_len := c.cond_flow_active_len
	saved_cond_flow_contra := c.cond_flow_contravariant
	c.cond_flow_active_len = 0
	c.cond_flow_contravariant = false
	saved_this := c.cur_this_type
	if decl_this := _find_enclosing_decl_this_type(c, data.decl); decl_this != ct.TYPE_NONE {
		c.cur_this_type = decl_this
	}
	defer {
		c.cur_this_type = saved_this
		c.cond_flow_active_len = saved_cond_flow_len
		c.cond_flow_contravariant = saved_cond_flow_contra
	}

	hits_raw := c.instantiation_limit_hits
	saved_diags := c.diags
	if mapper != ct.MAPPER_ID_NONE || suppress_raw_diags ||
		_is_inside_type_alias_decl(c, branch_file, data.decl.node) {
		c.diags = nil
	}
	defer c.diags = saved_diags

	unwrapped_ast := _unwrap_paren_type_ast(branch_ast)
	if ref, is_ref := unwrapped_ast.(^ast.Ts_Type_Reference); is_ref && ref != nil && ref.type_arguments != nil {
		if inst_res, handled := _try_instantiate_alias_ref_with_mapper(c, branch_file, ref, mapper); handled {
			return inst_res
		}
	}

	raw_t := get_type_from_type_node(c, branch_file, branch_ast)
	c.diags = saved_diags
	if c.instantiation_limit_hits != hits_raw && raw_t == ct.TYPE_ERROR {
		if !(c.relater.call_depth > 0 && !c.relater.report_errors) {
			limit_span := c.active_check_site_span if (c.active_check_site_file == c.cur_file && c.active_check_site_span != sp.SPAN_EMPTY) else sp.SPAN_EMPTY
			_emit_complexity_limit_once(c, limit_span, "instantiation_depth_limit")
		}
		return ct.TYPE_ERROR
	}
	return instantiate_type(c, raw_t, mapper)
}

@(private = "package", require_results)
_get_conditional_branch_ast :: proc(
	c: ^Checker,
	decl: binder.Node_Ref,
	is_true: bool,
) -> (ast.Ts_Type, binder.File_Id, bool) {
	if decl == binder.NODE_REF_NONE {
		return nil, binder.FILE_ID_NONE, false
	}
	f := binder.get_file(c.pb, decl.file)
	if f == nil || int(decl.node) >= len(f.nodes) {
		return nil, binder.FILE_ID_NONE, false
	}
	cn, ok := f.nodes[decl.node].(^ast.Ts_Conditional_Type)
	if !ok || cn == nil {
		return nil, binder.FILE_ID_NONE, false
	}
	return (cn.true_type if is_true else cn.false_type), decl.file, true
}

@(private = "package", require_results)
_unwrap_paren_type_ast :: proc "contextless" (tn: ast.Ts_Type) -> ast.Ts_Type {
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

// Check if a branch AST `ref` is a tail call to a generic Type Alias whose body is a Conditional type.
@(private = "file", require_results)
_try_prepare_tail_alias_step :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	ref: ^ast.Ts_Type_Reference,
	branch_mapper: ct.Mapper_Id,
) -> (ct.Conditional_Data, ct.Mapper_Id, bool) {
	sym_id, found := _resolve_type_name(c, file_id, ref.id, ast.ts_type_ref_name(ref))
	if !found || sym_id == binder.SYMBOL_ID_NONE {
		return {}, ct.MAPPER_ID_NONE, false
	}
	if resolved, r_ok := _resolve_alias(c, sym_id); r_ok {
		sym_id = resolved
	}
	sym_id = binder.get_canonical_symbol(c.pb, sym_id)
	sym := binder.get_symbol(c.pb, sym_id)
	if sym == nil || (.Type_Alias not_in sym.flags) {
		return {}, ct.MAPPER_ID_NONE, false
	}
	decl_node, decl_file := _find_type_alias_decl(c, sym)
	if decl_node == nil || decl_node.type_parameters == nil || len(decl_node.type_parameters.params) == 0 {
		return {}, ct.MAPPER_ID_NONE, false
	}
	// Body must be a Conditional type (after unwrapping parens).
	body_unwrapped := _unwrap_paren_type_ast(decl_node.type_annotation)
	if _, is_cond := body_unwrapped.(^ast.Ts_Conditional_Type); !is_cond {
		return {}, ct.MAPPER_ID_NONE, false
	}

	tparams := _resolve_type_param_list(c, decl_file, decl_node.type_parameters)
	defer delete(tparams, c.heap_alloc)
	if len(tparams) == 0 {
		return {}, ct.MAPPER_ID_NONE, false
	}

	provided := 0
	if ref.type_arguments != nil {
		provided = len(ref.type_arguments.params)
	}
	if provided > len(tparams) {
		return {}, ct.MAPPER_ID_NONE, false
	}

	args, a_err := make([]ct.Type_Id, len(tparams), c.heap_alloc)
	if a_err != nil {
		return {}, ct.MAPPER_ID_NONE, false
	}
	defer delete(args, c.heap_alloc)

	saved_diags := c.diags
	for i in 0 ..< provided {
		if branch_mapper != ct.MAPPER_ID_NONE {
			c.diags = nil
		}
		raw_arg := get_type_from_type_node(c, file_id, ref.type_arguments.params[i])
		c.diags = saved_diags
		args[i] = instantiate_type(c, raw_arg, branch_mapper)
	}
	for i in provided ..< len(tparams) {
		tp := ct.store_type_param(&c.store, tparams[i])
		if tp == nil || tp.default_type == ct.TYPE_NONE {
			return {}, ct.MAPPER_ID_NONE, false
		}
		def_t := tp.default_type
		if i > 0 {
			dm, _ := ct.make_array_mapper(&c.store, tparams[:i], args[:i])
			def_t = instantiate_type(c, def_t, dm)
		}
		args[i] = def_t
	}

	body_t := get_declared_type_of_symbol(c, sym.id)
	cd := ct.store_conditional(&c.store, body_t)
	if cd == nil {
		return {}, ct.MAPPER_ID_NONE, false
	}
	next_data := cd^
	next_mapper, _ := ct.make_array_mapper(&c.store, tparams, args)
	return next_data, next_mapper, true
}

// Resolve the true branch of a deferred conditional type, substituting `T` with
// `Substitution_Type(base = T, constraint = U)` so `T` is narrowed to `U` inside the true branch!
@(private = "package", require_results)
get_conditional_true_type :: proc(c: ^Checker, cond_id: ct.Type_Id) -> ct.Type_Id {
	cd := ct.store_conditional(&c.store, cond_id)
	if cd == nil {
		return ct.TYPE_UNKNOWN
	}
	if cd.resolved_true != ct.TYPE_NONE {
		return cd.resolved_true
	}
	if c.eval_depth >= MAX_EVAL_DEPTH {
		return ct.TYPE_UNKNOWN
	}
	hits_before := c.instantiation_limit_hits
	c.eval_depth += 1
	defer c.eval_depth -= 1

	data := cd^
	branch_mapper := data.mapper

	// Narrow `check_type` to `Substitution(inst_check, inst_ext)` inside the true branch!
	// Handles naked `Type_Parameter` (`T`), nested `Substitution` (`Substitution(T, U1)`),
	// 1-tuple non-distributive `[X] extends [C]` (`Substitution(X, C)`),
	// AND general instantiable expressions (`Expr extends U ? Expr : never`, `T["k"] extends U ? T["k"] : never`).
	inst_check := instantiate_type(c, data.check_type, data.mapper)
	inst_ext := instantiate_type(c, data.extends_type, data.mapper)
	expr_sub := ct.TYPE_NONE
	expr_sub_from := inst_check
	check_k := ct.store_kind(&c.store, inst_check)
	if check_k == .Type_Parameter {
		if inst_ext != ct.TYPE_NONE && inst_ext != ct.TYPE_ERROR &&
			inst_ext != ct.TYPE_ANY && inst_ext != ct.TYPE_UNKNOWN && inst_ext != inst_check {
			sub_t, _ := ct.make_substitution_type(&c.store, inst_check, inst_ext, false)
			// Bind both original `data.check_type` and `inst_check` so AST references to `T` get the substitution!
			sm, _ := ct.make_simple_mapper(&c.store, data.check_type, sub_t)
			branch_mapper, _ = ct.merge_mappers(&c.store, sm, branch_mapper)
			if inst_check != data.check_type {
				sm2, _ := ct.make_simple_mapper(&c.store, inst_check, sub_t)
				branch_mapper, _ = ct.merge_mappers(&c.store, sm2, branch_mapper)
			}
		}
	} else if check_k == .Substitution {
		if prev_sub := ct.store_substitution(&c.store, inst_check); prev_sub != nil &&
			inst_ext != ct.TYPE_NONE && inst_ext != ct.TYPE_ERROR && inst_ext != inst_check {
			base_t := prev_sub.base_type
			narrowed_con := inst_ext
			if !prev_sub.is_no_infer && prev_sub.constraint != ct.TYPE_NONE && prev_sub.constraint != ct.TYPE_UNKNOWN {
				narrowed_con, _ = ct.make_intersection2(&c.store, prev_sub.constraint, inst_ext)
			}
			sub_t, _ := ct.make_substitution_type(&c.store, base_t, narrowed_con, false)
			if ct.store_kind(&c.store, data.check_type) == .Type_Parameter {
				sm, _ := ct.make_simple_mapper(&c.store, data.check_type, sub_t)
				branch_mapper, _ = ct.merge_mappers(&c.store, sm, branch_mapper)
			}
			if ct.store_kind(&c.store, base_t) == .Type_Parameter && base_t != data.check_type {
				sm2, _ := ct.make_simple_mapper(&c.store, base_t, sub_t)
				branch_mapper, _ = ct.merge_mappers(&c.store, sm2, branch_mapper)
			}
		}
	} else if check_k == .Tuple && ct.store_kind(&c.store, inst_ext) == .Tuple && len(data.infer_params) == 0 {
		// 1-tuple non-distributive conditional `[X] extends [C] ? True : False` narrows `X` to `Substitution(X, C)`!
		c_tup := ct.store_tuple(&c.store, inst_check)
		e_tup := ct.store_tuple(&c.store, inst_ext)
		if c_tup != nil && e_tup != nil &&
			len(c_tup.elem_types) == 1 && len(c_tup.elem_flags) == 1 &&
			(c_tup.elem_flags[0] & {.Optional, .Rest, .Variadic}) == {} &&
			len(e_tup.elem_types) == 1 && len(e_tup.elem_flags) == 1 &&
			(e_tup.elem_flags[0] & {.Optional, .Rest, .Variadic}) == {} {
			c_el := c_tup.elem_types[0]
			e_el := e_tup.elem_types[0]
			if e_el != ct.TYPE_NONE && e_el != ct.TYPE_ERROR && e_el != ct.TYPE_UNKNOWN && e_el != ct.TYPE_ANY && e_el != c_el {
				c_el_k := ct.store_kind(&c.store, c_el)
				orig_c_el := ct.TYPE_NONE
				if ct.store_kind(&c.store, data.check_type) == .Tuple {
					if orig_tup := ct.store_tuple(&c.store, data.check_type); orig_tup != nil && len(orig_tup.elem_types) == 1 {
						orig_c_el = orig_tup.elem_types[0]
					}
				}
				if c_el_k == .Type_Parameter {
					sub_t, _ := ct.make_substitution_type(&c.store, c_el, e_el, false)
					sm, _ := ct.make_shadow_simple_mapper(&c.store, c_el, sub_t)
					branch_mapper, _ = ct.merge_mappers(&c.store, sm, branch_mapper)
					if orig_c_el != ct.TYPE_NONE && orig_c_el != c_el && ct.store_kind(&c.store, orig_c_el) == .Type_Parameter {
						sm2, _ := ct.make_shadow_simple_mapper(&c.store, orig_c_el, sub_t)
						branch_mapper, _ = ct.merge_mappers(&c.store, sm2, branch_mapper)
					}
				} else if c_el_k == .Substitution {
					if ps := ct.store_substitution(&c.store, c_el); ps != nil {
						narrowed := e_el
						if !ps.is_no_infer && ps.constraint != ct.TYPE_NONE && ps.constraint != ct.TYPE_UNKNOWN {
							narrowed, _ = ct.make_intersection2(&c.store, ps.constraint, e_el)
						}
						sub_t, _ := ct.make_substitution_type(&c.store, ps.base_type, narrowed, false)
						if ct.store_kind(&c.store, ps.base_type) == .Type_Parameter {
							sm, _ := ct.make_shadow_simple_mapper(&c.store, ps.base_type, sub_t)
							branch_mapper, _ = ct.merge_mappers(&c.store, sm, branch_mapper)
						}
						if orig_c_el != ct.TYPE_NONE && orig_c_el != ps.base_type && ct.store_kind(&c.store, orig_c_el) == .Type_Parameter {
							sm2, _ := ct.make_shadow_simple_mapper(&c.store, orig_c_el, sub_t)
							branch_mapper, _ = ct.merge_mappers(&c.store, sm2, branch_mapper)
						}
					}
				} else if _is_instantiable_type(c, c_el) {
					expr_sub, _ = ct.make_substitution_type(&c.store, c_el, e_el, false)
					expr_sub_from = c_el
					if orig_c_el != ct.TYPE_NONE && ct.store_kind(&c.store, orig_c_el) == .Type_Parameter {
						sm, _ := ct.make_shadow_simple_mapper(&c.store, orig_c_el, expr_sub)
						branch_mapper, _ = ct.merge_mappers(&c.store, sm, branch_mapper)
					}
				}
			}
		}
	} else if len(data.infer_params) == 0 && inst_ext != ct.TYPE_NONE && inst_ext != ct.TYPE_ERROR &&
		inst_ext != ct.TYPE_UNKNOWN && inst_ext != ct.TYPE_ANY && inst_ext != inst_check &&
		inst_check != ct.TYPE_ANY && inst_check != ct.TYPE_UNKNOWN && inst_check != ct.TYPE_NEVER &&
		inst_check != ct.TYPE_ERROR && inst_check != ct.TYPE_VOID &&
		(_is_instantiable_type(c, inst_check) || _is_instantiable_type(c, inst_ext)) {
		expr_sub, _ = ct.make_substitution_type(&c.store, inst_check, inst_ext, false)
		expr_sub_from = inst_check
		// Also shadow-bind `data.check_type` when it is a Type_Parameter mapped to `inst_check`
		// (e.g. `type EPlusFallback<C> = C extends Keys ? EMap[C] : ...` instantiated with `C = Lowercase<T>`).
		if ct.store_kind(&c.store, data.check_type) == .Type_Parameter {
			sm, _ := ct.make_shadow_simple_mapper(&c.store, data.check_type, expr_sub)
			branch_mapper, _ = ct.merge_mappers(&c.store, sm, branch_mapper)
		}
	}

	// Infer implied base constraints for `infer` parameters when `inst_check` has a concrete
	// base constraint (e.g. `S extends [...infer L, infer R]` with `S extends string[]` implies
	// `L <: string[]` and `R <: string`, giving deferred conditionals like `ReleaseSavepoint<S, SN>`
	// an accurate base constraint!).
	if len(data.infer_params) > 0 {
		base_check := get_base_constraint_type(c, inst_check)
		if base_check != ct.TYPE_NONE && base_check != ct.TYPE_UNKNOWN && base_check != ct.TYPE_ANY && base_check != ct.TYPE_ERROR && base_check != inst_check {
			inf_stack: [8]ct.Type_Id = ---
			inf_params, inf_heap := _stack_or_heap_copy(data.infer_params, inf_stack[:], c.heap_alloc)
			if len(inf_params) == len(data.infer_params) {
				defer if inf_heap {
					delete(inf_params, c.heap_alloc)
				}
				pattern_mapper := data.mapper
				if pattern_mapper != ct.MAPPER_ID_NONE {
					id_inf_mapper, _ := ct.make_shadow_array_mapper(&c.store, inf_params, inf_params)
					pattern_mapper, _ = ct.merge_mappers(&c.store, id_inf_mapper, data.mapper)
				}
				inst_ext_pattern := instantiate_type(c, data.extends_type, pattern_mapper)

				slots_stack: [8]_Infer_Slot
				slots: []_Infer_Slot
				slots_heap := false
				if len(inf_params) <= len(slots_stack) {
					slots = slots_stack[:len(inf_params)]
				} else if s_buf, s_err := make([]_Infer_Slot, len(inf_params), c.heap_alloc); s_err == nil {
					slots = s_buf
					slots_heap = true
				}
				defer if slots_heap {
					delete(slots, c.heap_alloc)
				}

				if len(slots) == len(inf_params) {
					matched := _match_infer_pattern(c, base_check, inst_ext_pattern, inf_params, slots, 0, false)
					// Also infer implied base constraints when an array base constraint (e.g. `S extends string[]`)
					// is destructured against a tuple pattern with fixed/variadic elements (e.g. `[...infer L, infer R]`,
					// where `L` is guaranteed to be a sub-array `string[]` and `R` an element `string`!).
					if !matched && ct.store_kind(&c.store, inst_ext_pattern) == .Tuple {
						if arr_el, _, is_arr := get_array_element_type(c, base_check); is_arr {
							if tup := ct.store_tuple(&c.store, inst_ext_pattern); tup != nil {
								e_stack: [8]ct.Type_Id = ---
								f_stack: [8]ct.Tuple_Elem_Flags = ---
								t_elems, e_heap := _stack_or_heap_copy(tup.elem_types, e_stack[:], c.heap_alloc)
								t_flags, f_heap := _stack_or_heap_copy(tup.elem_flags, f_stack[:], c.heap_alloc)
								defer {
									if e_heap {
										delete(t_elems, c.heap_alloc)
									}
									if f_heap {
										delete(t_flags, c.heap_alloc)
									}
								}
								if len(t_elems) == len(tup.elem_types) && len(t_flags) == len(tup.elem_flags) {
									for el, ei in t_elems {
										ef := t_flags[ei]
										cand := base_check if (.Variadic in ef) else arr_el
										if _match_infer_pattern(c, cand, el, inf_params, slots, 0, false) {
											matched = true
										}
									}
								}
							}
						}
					}
					if matched {
						for ip, idx in inf_params {
							inferred := slots[idx].covariant
							if inferred == ct.TYPE_NONE {
								inferred = slots[idx].contravariant
							}
							if inferred != ct.TYPE_NONE && inferred != ct.TYPE_UNKNOWN && inferred != ct.TYPE_ERROR && inferred != ip {
								sub_ip, _ := ct.make_substitution_type(&c.store, ip, inferred, false)
								sm_ip, _ := ct.make_simple_mapper(&c.store, ip, sub_ip)
								branch_mapper, _ = ct.merge_mappers(&c.store, sm_ip, branch_mapper)
							}
						}
					}
				}
			}
		}
	}

	res := _resolve_conditional_branch(c, data, branch_mapper, true, expr_sub != ct.TYPE_NONE)
	if expr_sub != ct.TYPE_NONE {
		saved_diags_sub := c.diags
		c.diags = nil
		sub_act := _Sub_Expr_Active{
			from_is_inst = could_contain_type_variables(c, expr_sub_from),
		}
		replaced := _substitute_expr_in_type(c, res, expr_sub_from, expr_sub, 0, true, &sub_act)
		c.diags = saved_diags_sub
		if replaced == res && res != expr_sub &&
			ct.store_kind(&c.store, res) == .Conditional &&
			ct.store_kind(&c.store, expr_sub_from) == .Conditional {
			rc := ct.store_conditional(&c.store, res)
			fc := ct.store_conditional(&c.store, expr_sub_from)
			if rc != nil && fc != nil && rc.decl != binder.NODE_REF_NONE &&
				rc.decl == fc.decl && rc.check_type == fc.check_type && rc.extends_type == fc.extends_type {
				rc_chk := instantiate_type(c, rc.check_type, rc.mapper)
				fc_chk := instantiate_type(c, fc.check_type, fc.mapper)
				if rc_chk == fc_chk {
					replaced = expr_sub
				}
			}
		}
		res = replaced
	}
	if c.instantiation_limit_hits == hits_before && !c.oom && c.instantiation_count <= INSTANTIATION_COUNT_BUDGET {
		if cd_now := ct.store_conditional(&c.store, cond_id); cd_now != nil {
			cd_now.resolved_true = res
		}
	}
	return res
}

// Resolve and cache the false branch of a deferred conditional type.
@(private = "package", require_results)
get_conditional_false_type :: proc(c: ^Checker, cond_id: ct.Type_Id) -> ct.Type_Id {
	cd := ct.store_conditional(&c.store, cond_id)
	if cd == nil {
		return ct.TYPE_UNKNOWN
	}
	if cd.resolved_false != ct.TYPE_NONE {
		return cd.resolved_false
	}
	if c.eval_depth >= MAX_EVAL_DEPTH {
		return ct.TYPE_UNKNOWN
	}
	hits_before := c.instantiation_limit_hits
	c.eval_depth += 1
	defer c.eval_depth -= 1

	data := cd^
	res := _resolve_conditional_branch(c, data, data.mapper, false)
	if c.instantiation_limit_hits == hits_before && !c.oom && c.instantiation_count <= INSTANTIATION_COUNT_BUDGET {
		if cd_now := ct.store_conditional(&c.store, cond_id); cd_now != nil {
			cd_now.resolved_false = res
		}
	}
	return res
}

// Compute the inferred true branch for a deferred conditional type's default constraint
// (matches `tsgo`'s `getInferredTrueTypeFromConditionalType` / `getInferredType`):
// when `check_type` is deferred, each unbound `infer U extends C` resolves directly to its
// instantiated constraint `C` (and an unconstrained `infer U` resolves to its implied
// constraint from `base_check`, or `unknown`), preventing exponential $b^{10}$ unrolling
// of recursive `infer` aliases (like `type-fest`'s `JoinHelper`) when checking constraints!
@(private = "file", require_results)
_get_conditional_inferred_true_type :: proc(c: ^Checker, cond_id: ct.Type_Id, use_base_check_infer: bool = true) -> ct.Type_Id {
	cd := ct.store_conditional(&c.store, cond_id)
	if cd == nil {
		return ct.TYPE_UNKNOWN
	}
	if len(cd.infer_params) == 0 {
		return get_conditional_true_type(c, cond_id)
	}
	if c.eval_depth >= MAX_EVAL_DEPTH {
		return ct.TYPE_UNKNOWN
	}
	c.eval_depth += 1
	defer c.eval_depth -= 1

	data := cd^
	branch_mapper := data.mapper

	inst_check := instantiate_type(c, data.check_type, data.mapper)

	inf_stack: [8]ct.Type_Id = ---
	inf_params, inf_heap := _stack_or_heap_copy(data.infer_params, inf_stack[:], c.heap_alloc)
	if len(inf_params) != len(data.infer_params) {
		return ct.TYPE_UNKNOWN
	}
	defer if inf_heap {
		delete(inf_params, c.heap_alloc)
	}

	// Check implied constraints from `base_check` for unconstrained `infer U` parameters.
	implied_stack: [8]ct.Type_Id
	implied_vals: []ct.Type_Id
	implied_heap := false
	if len(inf_params) <= len(implied_stack) {
		implied_vals = implied_stack[:len(inf_params)]
	} else if iv, iv_err := make([]ct.Type_Id, len(inf_params), c.heap_alloc); iv_err == nil {
		implied_vals = iv
		implied_heap = true
	}
	defer if implied_heap {
		delete(implied_vals, c.heap_alloc)
	}

	has_narrowable_infer := ct.store_kind(&c.store, inst_check) == .Indexed_Access
	if !has_narrowable_infer {
		for ip in inf_params {
			tp := ct.store_type_param(&c.store, ip)
			if tp == nil || tp.constraint == ct.TYPE_NONE || tp.constraint == ct.TYPE_UNKNOWN || tp.constraint == ct.TYPE_STRING {
				has_narrowable_infer = true
				break
			}
			if el, _, is_arr := get_array_element_type(c, tp.constraint); is_arr && el == ct.TYPE_UNKNOWN {
				has_narrowable_infer = true
				break
			}
		}
	}
	if use_base_check_infer && has_narrowable_infer && len(implied_vals) == len(inf_params) {
		base_check := get_base_constraint_type(c, inst_check)
		match_src := base_check
		if (match_src == ct.TYPE_NONE || match_src == ct.TYPE_UNKNOWN || match_src == inst_check) &&
			ct.store_kind(&c.store, inst_check) == .Mapped {
			match_src = inst_check
		}
		if match_src != ct.TYPE_NONE && match_src != ct.TYPE_UNKNOWN && match_src != ct.TYPE_ANY && match_src != ct.TYPE_ERROR &&
			(match_src != inst_check || ct.store_kind(&c.store, inst_check) == .Mapped) {
			pattern_mapper := data.mapper
			if pattern_mapper != ct.MAPPER_ID_NONE {
				id_inf_mapper, _ := ct.make_shadow_array_mapper(&c.store, inf_params, inf_params)
				pattern_mapper, _ = ct.merge_mappers(&c.store, id_inf_mapper, data.mapper)
			}
			inst_ext_pattern := instantiate_type(c, data.extends_type, pattern_mapper)

			slots_stack: [8]_Infer_Slot
			slots: []_Infer_Slot
			slots_heap := false
			if len(inf_params) <= len(slots_stack) {
				slots = slots_stack[:len(inf_params)]
			} else if s_buf, s_err := make([]_Infer_Slot, len(inf_params), c.heap_alloc); s_err == nil {
				slots = s_buf
				slots_heap = true
			}
			defer if slots_heap {
				delete(slots, c.heap_alloc)
			}
			if len(slots) == len(inf_params) {
				// Infer from `base_check` for structural patterns (e.g. `[...infer L, infer R]`,
				// `object & { then(onfulfilled: infer F): any }`), EXCEPT when `inst_ext_pattern`
				// is a top-level intersection containing a direct bare `infer` constituent
				// (e.g. `infer Underlying & TagContainer<...>`) where matching each constituent
				// independently would unsoundly bind `Underlying = base_check`.
				matched := false
				if !_ext_has_direct_bare_infer_in_intersection(c, inst_ext_pattern, inf_params) {
					matched = _match_infer_pattern(c, match_src, inst_ext_pattern, inf_params, slots, 0, false)
					if !matched && ct.store_kind(&c.store, inst_ext_pattern) == .Tuple {
						if arr_el, _, is_arr := get_array_element_type(c, match_src); is_arr {
							if tup := ct.store_tuple(&c.store, inst_ext_pattern); tup != nil {
								e_stack: [8]ct.Type_Id = ---
								f_stack: [8]ct.Tuple_Elem_Flags = ---
								t_elems, e_heap := _stack_or_heap_copy(tup.elem_types, e_stack[:], c.heap_alloc)
								t_flags, f_heap := _stack_or_heap_copy(tup.elem_flags, f_stack[:], c.heap_alloc)
								defer {
									if e_heap {
										delete(t_elems, c.heap_alloc)
									}
									if f_heap {
										delete(t_flags, c.heap_alloc)
									}
								}
								if len(t_elems) == len(tup.elem_types) && len(t_flags) == len(tup.elem_flags) {
									for el, ei in t_elems {
										ef := t_flags[ei]
										cand := match_src if (.Variadic in ef) else arr_el
										if _match_infer_pattern(c, cand, el, inf_params, slots, 0, false) {
											matched = true
										}
									}
								}
							}
						}
					}
				}
				if matched {
					for _, idx in inf_params {
						inferred := slots[idx].covariant
						if inferred == ct.TYPE_NONE {
							inferred = slots[idx].contravariant
						}
						implied_vals[idx] = inferred
					}
				}
			}
		}
	}

	// Bind each `infer` param to its instantiated explicit constraint `C` (or implied constraint / `unknown`).
	non_fixing_mapper := data.mapper
	val_stack: [8]ct.Type_Id = ---
	inferred_targets, val_heap := _stack_or_heap_alloc(ct.Type_Id, val_stack[:], len(inf_params), c.heap_alloc)
	if len(inferred_targets) != len(inf_params) {
		return ct.TYPE_UNKNOWN
	}
	defer if val_heap {
		delete(inferred_targets, c.heap_alloc)
	}

	for ip, idx in inf_params {
		target_t := ct.TYPE_UNKNOWN
		if tp := ct.store_type_param(&c.store, ip); tp != nil && tp.constraint != ct.TYPE_NONE && tp.constraint != ct.TYPE_ERROR {
			target_t = instantiate_type(c, tp.constraint, non_fixing_mapper)
		}
		if idx < len(implied_vals) && implied_vals[idx] != ct.TYPE_NONE && implied_vals[idx] != ct.TYPE_ERROR && implied_vals[idx] != ip {
			imp := implied_vals[idx]
			if target_t == ct.TYPE_UNKNOWN || is_type_assignable_to(c, imp, target_t) {
				target_t = imp
			}
		} else if target_t == ct.TYPE_UNKNOWN && _is_infer_param_rest_param(c, data.extends_type, ip) {
			// A bare `infer P` in rest-parameter position (`(...args: infer P) => any`) has implied constraint `any[]`.
			target_t = make_array_type(c, ct.TYPE_ANY, false)
		}
		inferred_targets[idx] = target_t
		if target_t != ip {
			sm, _ := ct.make_simple_mapper(&c.store, ip, target_t)
			non_fixing_mapper, _ = ct.merge_mappers(&c.store, sm, non_fixing_mapper)
		}
	}

	if inf_m, m_err := ct.make_shadow_array_mapper(&c.store, inf_params, inferred_targets); m_err == nil && inf_m != ct.MAPPER_ID_NONE {
		branch_mapper, _ = ct.merge_mappers(&c.store, inf_m, branch_mapper)
	}

	// Narrow `check_type` to `Substitution(inst_check, inst_ext_narrow)` AFTER instantiating
	// `infer` params in `extends_type` so raw unbound `infer` params (e.g. `[...infer L, infer R]`)
	// do not weaken `check_type`'s own base constraint (e.g. `S extends string[]`).
	inst_ext_narrow := instantiate_type(c, data.extends_type, branch_mapper)
	if ct.store_kind(&c.store, inst_check) == .Type_Parameter {
		if inst_ext_narrow != ct.TYPE_NONE && inst_ext_narrow != ct.TYPE_ERROR && inst_ext_narrow != inst_check {
			sub_t, _ := ct.make_substitution_type(&c.store, inst_check, inst_ext_narrow, false)
			sm, _ := ct.make_shadow_simple_mapper(&c.store, data.check_type, sub_t)
			branch_mapper, _ = ct.merge_mappers(&c.store, sm, branch_mapper)
			if inst_check != data.check_type {
				sm2, _ := ct.make_shadow_simple_mapper(&c.store, inst_check, sub_t)
				branch_mapper, _ = ct.merge_mappers(&c.store, sm2, branch_mapper)
			}
		}
	} else if ct.store_kind(&c.store, inst_check) == .Substitution {
		if prev_sub := ct.store_substitution(&c.store, inst_check); prev_sub != nil &&
			inst_ext_narrow != ct.TYPE_NONE && inst_ext_narrow != ct.TYPE_ERROR && inst_ext_narrow != inst_check {
			base_t := prev_sub.base_type
			narrowed_con := inst_ext_narrow
			if !prev_sub.is_no_infer && prev_sub.constraint != ct.TYPE_NONE && prev_sub.constraint != ct.TYPE_UNKNOWN {
				narrowed_con, _ = ct.make_intersection2(&c.store, prev_sub.constraint, inst_ext_narrow)
			}
			sub_t, _ := ct.make_substitution_type(&c.store, base_t, narrowed_con, false)
			if ct.store_kind(&c.store, data.check_type) == .Type_Parameter {
				sm, _ := ct.make_shadow_simple_mapper(&c.store, data.check_type, sub_t)
				branch_mapper, _ = ct.merge_mappers(&c.store, sm, branch_mapper)
			}
			if ct.store_kind(&c.store, base_t) == .Type_Parameter && base_t != data.check_type {
				sm2, _ := ct.make_shadow_simple_mapper(&c.store, base_t, sub_t)
				branch_mapper, _ = ct.merge_mappers(&c.store, sm2, branch_mapper)
			}
		}
	}

	return _resolve_conditional_branch(c, data, branch_mapper, true)
}

@(private = "file")
_SUB_EXPR_MAX_STEPS :: 96

@(private = "file")
_Sub_Expr_Active :: struct {
	ids:          [16]ct.Type_Id,
	len:          int,
	steps:        int,
	from_is_inst: bool,
}

@(private = "file", require_results)
_matches_sub_target :: proc "contextless" (c: ^Checker, t, from_t: ct.Type_Id) -> bool {
	if t == from_t {
		return true
	}
	if ct.store_kind(&c.store, t) == .Indexed_Access && ct.store_kind(&c.store, from_t) == .Indexed_Access {
		tia := ct.store_indexed_access(&c.store, t)
		fia := ct.store_indexed_access(&c.store, from_t)
		if tia != nil && fia != nil && tia.object_type == fia.object_type && tia.index_type == fia.index_type {
			return true
		}
	}
	return false
}

// Replace occurrences of a non-Type_Parameter expression `from_t` inside `t` with `to_t`
// (e.g. `Expr extends U ? Expr : never` -> `Substitution(Expr, U)`).
// Matches `tsgo` `getConditionalFlowTypeOfType`: non-type-variable `from_t` (like `number`
// or `"parameters"`) is ONLY substituted in covariant positions, whereas type variables
// (`.Type_Parameter` / `.Indexed_Access`) are substituted regardless of variance!
@(private = "file", require_results)
_substitute_expr_in_type :: proc(
	c: ^Checker,
	t, from_t, to_t: ct.Type_Id,
	depth: int,
	covariant: bool = true,
	act: ^_Sub_Expr_Active = nil,
) -> ct.Type_Id {
	if depth >= 8 || t == ct.TYPE_NONE || from_t == ct.TYPE_NONE || to_t == ct.TYPE_NONE {
		return t
	}
	if act != nil && act.steps >= _SUB_EXPR_MAX_STEPS {
		return t
	}
	if _matches_sub_target(c, t, from_t) {
		if covariant {
			return to_t
		}
		fk := ct.store_kind(&c.store, from_t)
		if fk == .Type_Parameter || fk == .Indexed_Access {
			return to_t
		}
		return t
	}
	if act != nil && act.from_is_inst && !could_contain_type_variables(c, t) {
		return t
	}
	if act != nil {
		for i in 0 ..< act.len {
			if act.ids[i] == t {
				return t
			}
		}
		if act.len >= len(act.ids) {
			return t
		}
		act.steps += 1
		act.ids[act.len] = t
		act.len += 1
	}
	defer if act != nil {
		act.len -= 1
	}
	#partial switch ct.store_kind(&c.store, t) {
	case .Union:
		if u := ct.store_union(&c.store, t); u != nil && len(u.types) > 0 {
			m_stack: [16]ct.Type_Id = ---
			m_copy, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
			if len(m_copy) == len(u.types) {
				defer if m_heap {
					delete(m_copy, c.heap_alloc)
				}
				changed := false
				for m, i in m_copy {
					sm := _substitute_expr_in_type(c, m, from_t, to_t, depth + 1, covariant, act)
					if sm != m {
						m_copy[i] = sm
						changed = true
					}
				}
				if changed {
					res, _ := ct.make_union(&c.store, m_copy)
					return res
				}
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, t); inter != nil && len(inter.types) > 0 {
			m_stack: [16]ct.Type_Id = ---
			m_copy, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
			if len(m_copy) == len(inter.types) {
				defer if m_heap {
					delete(m_copy, c.heap_alloc)
				}
				changed := false
				for m, i in m_copy {
					sm := _substitute_expr_in_type(c, m, from_t, to_t, depth + 1, covariant, act)
					if sm != m {
						m_copy[i] = sm
						changed = true
					}
				}
				if changed {
					res, _ := ct.make_intersection(&c.store, m_copy)
					return res
				}
			}
		}
	case .Indexed_Access:
		if ia := ct.store_indexed_access(&c.store, t); ia != nil {
			so := _substitute_expr_in_type(c, ia.object_type, from_t, to_t, depth + 1, covariant, act)
			si := _substitute_expr_in_type(c, ia.index_type, from_t, to_t, depth + 1, covariant, act)
			if so != ia.object_type || si != ia.index_type {
				return eval_indexed_access_type(c, so, si)
			}
		}
	case .Index:
		if idx := ct.store_index_type(&c.store, t); idx != nil {
			st := _substitute_expr_in_type(c, idx.target, from_t, to_t, depth + 1, covariant, act)
			if st != idx.target {
				return eval_keyof_type(c, st)
			}
		}
	case .Mapped:
		if md := ct.store_mapped(&c.store, t); md != nil && md.resolved_object == ct.TYPE_NONE {
			data := md^
			new_con := _substitute_expr_in_type(c, data.constraint_type, from_t, to_t, depth + 1, covariant, act)
			new_tmpl := _substitute_expr_in_type(c, data.template_type, from_t, to_t, depth + 1, covariant, act) if data.template_type != ct.TYPE_NONE else ct.TYPE_NONE
			new_name := _substitute_expr_in_type(c, data.name_type, from_t, to_t, depth + 1, covariant, act) if data.name_type != ct.TYPE_NONE else ct.TYPE_NONE
			if new_con != data.constraint_type || new_tmpl != data.template_type || new_name != data.name_type {
				new_md := data
				new_md.constraint_type = new_con
				new_md.template_type = new_tmpl
				new_md.name_type = new_name
				new_id, _ := ct.make_mapped_type(&c.store, new_md)
				return new_id
			}
		}
	case .Conditional:
		if depth < 3 && c.eval_depth < MAX_EVAL_DEPTH {
			if cd := ct.store_conditional(&c.store, t); cd != nil {
				data := cd^
				if (data.true_type == ct.TYPE_NONE || data.false_type == ct.TYPE_NONE) &&
					(depth >= 2 || (act != nil && act.steps >= 32)) {
					return t
				}
				c.eval_depth += 1
				defer c.eval_depth -= 1

				eff_mapper := data.mapper
				if eff_mapper != ct.MAPPER_ID_NONE && len(data.infer_params) > 0 {
					inf_stack: [8]ct.Type_Id = ---
					inf_copy, inf_heap := _stack_or_heap_copy(data.infer_params, inf_stack[:], c.heap_alloc)
					if len(inf_copy) == len(data.infer_params) {
						id_inf_m, _ := ct.make_shadow_array_mapper(&c.store, inf_copy, inf_copy)
						eff_mapper, _ = ct.merge_mappers(&c.store, id_inf_m, eff_mapper)
					}
					if inf_heap {
						delete(inf_copy, c.heap_alloc)
					}
				}
				inst_check := instantiate_type(c, data.check_type, data.mapper)
				inst_ext := instantiate_type(c, data.extends_type, eff_mapper)
				inst_true := _resolve_conditional_branch(c, data, eff_mapper, true, true)
				inst_false := _resolve_conditional_branch(c, data, data.mapper, false, true)
				if inst_check != ct.TYPE_ERROR && inst_ext != ct.TYPE_ERROR &&
					inst_true != ct.TYPE_ERROR && inst_false != ct.TYPE_ERROR {
					new_check := _substitute_expr_in_type(c, inst_check, from_t, to_t, depth + 1, covariant, act)
					new_ext := _substitute_expr_in_type(c, inst_ext, from_t, to_t, depth + 1, covariant, act)
					new_true := _substitute_expr_in_type(c, inst_true, from_t, to_t, depth + 1, covariant, act)
					new_false := _substitute_expr_in_type(c, inst_false, from_t, to_t, depth + 1, covariant, act)
					if new_check != inst_check || new_ext != inst_ext || new_true != inst_true || new_false != inst_false {
						new_cd := data
						new_cd.decl = binder.NODE_REF_NONE
						new_cd.check_type = new_check
						new_cd.extends_type = new_ext
						new_cd.true_type = new_true
						new_cd.false_type = new_false
						new_cd.mapper = ct.MAPPER_ID_NONE
						new_cd.resolved_true = ct.TYPE_NONE
						new_cd.resolved_false = ct.TYPE_NONE
						if new_cd.is_distributive && ct.store_kind(&c.store, _unwrap_algebra_wrapper(c, new_check)) != .Type_Parameter {
							new_cd.is_distributive = false
						}
						if new_id, err := ct.make_conditional_type(&c.store, new_cd); err == nil && new_id != ct.TYPE_NONE {
							return new_id
						}
					}
				}
			}
		}
	case .Tuple:
		if tup := ct.store_tuple(&c.store, t); tup != nil && len(tup.elem_types) > 0 {
			e_stack: [8]ct.Type_Id = ---
			f_stack: [8]ct.Tuple_Elem_Flags = ---
			elems, e_heap := _stack_or_heap_copy(tup.elem_types, e_stack[:], c.heap_alloc)
			flags, f_heap := _stack_or_heap_copy(tup.elem_flags, f_stack[:], c.heap_alloc)
			defer {
				if e_heap {
					delete(elems, c.heap_alloc)
				}
				if f_heap {
					delete(flags, c.heap_alloc)
				}
			}
			if len(elems) == len(tup.elem_types) && len(flags) == len(tup.elem_flags) {
				is_ro := tup.is_readonly
				changed := false
				for el, i in elems {
					sel := _substitute_expr_in_type(c, el, from_t, to_t, depth + 1, covariant, act)
					if sel != el {
						elems[i] = sel
						changed = true
					}
				}
				if changed {
					return eval_tuple_type(c, elems, flags, nil, is_ro)
				}
			}
		}
	case .Object:
		oh := ct.store_header(&c.store, t)
		if oh == nil {
			return t
		}
		// Generic Type_Reference (e.g. `ExtractTableRelations<TSchema, TSchema[K]>` or `Array<TSchema[K]['_']['name']>`):
		if .Reference in oh.object_flags {
			if obj := ct.store_object(&c.store, t); obj != nil && obj.target != ct.TYPE_NONE {
				orig_args := ct.object_type_args(&c.store, obj)
				if len(orig_args) > 0 {
					ref_target := obj.target
					a_stack: [8]ct.Type_Id = ---
					a_copy, a_heap := _stack_or_heap_copy(orig_args, a_stack[:], c.heap_alloc)
					if len(a_copy) == len(orig_args) {
						defer if a_heap {
							delete(a_copy, c.heap_alloc)
						}
						changed := false
						for a, i in a_copy {
							sa := _substitute_expr_in_type(c, a, from_t, to_t, depth + 1, covariant, act)
							if sa != a {
								a_copy[i] = sa
								changed = true
							}
						}
						if changed {
							if new_ref, err := ct.make_type_reference(&c.store, ref_target, a_copy); err == nil {
								return new_ref
							}
						}
					}
				}
			}
			return t
		}
		// Anonymous object literals (`{ dbName: TSchema[K]['_']['name'] }`, callable types `(cb: ...) => ...`):
		// resolve lazy anonymous members on demand (skipping mid-resolution cycles), substitute across
		// properties, index signatures, call signatures, and construct signatures!
		if .Anonymous in oh.object_flags {
			if .Members_Resolved not_in oh.object_flags {
				if .Members_Resolving in oh.object_flags {
					return t
				}
				ensure_object_members_resolved(c, t)
				oh = ct.store_header(&c.store, t)
				if oh == nil || (.Members_Resolved not_in oh.object_flags) {
					return t
				}
			}
			obj := ct.store_object(&c.store, t)
			if obj == nil {
				return t
			}
			orig_flags := oh.object_flags
			orig_sym := oh.symbol
			orig_name := obj.name
			orig_decl := obj.decl

			orig_props := ct.object_props(&c.store, obj)
			orig_calls := ct.object_call_sigs(&c.store, obj)
			orig_ctors := ct.object_construct_sigs(&c.store, obj)
			orig_idxs := ct.object_index_infos(&c.store, obj)
			orig_bases := ct.object_base_types(&c.store, obj)

			// For `.Indexed_Access` / `.Type_Parameter` narrowing, substitute properties & index infos too;
			// for concrete literal narrowing (e.g. `callOfConditionalTypeWithConcreteBranches`), keep
			// pure-callable narrowing behavior when `props` are present only if a member actually changes.
			p_stack: [16]ct.Prop_Info = ---
			props_copy, p_heap := _stack_or_heap_copy(orig_props, p_stack[:], c.heap_alloc)
			defer if p_heap {
				delete(props_copy, c.heap_alloc)
			}
			c_stack: [8]ct.Sig_Id = ---
			calls_copy, c_heap := _stack_or_heap_copy(orig_calls, c_stack[:], c.heap_alloc)
			defer if c_heap {
				delete(calls_copy, c.heap_alloc)
			}
			ct_stack: [4]ct.Sig_Id = ---
			ctors_copy, ct_heap := _stack_or_heap_copy(orig_ctors, ct_stack[:], c.heap_alloc)
			defer if ct_heap {
				delete(ctors_copy, c.heap_alloc)
			}
			i_stack: [4]ct.Index_Info = ---
			idxs_copy, i_heap := _stack_or_heap_copy(orig_idxs, i_stack[:], c.heap_alloc)
			defer if i_heap {
				delete(idxs_copy, c.heap_alloc)
			}
			b_stack: [4]ct.Type_Id = ---
			bases_copy, b_heap := _stack_or_heap_copy(orig_bases, b_stack[:], c.heap_alloc)
			defer if b_heap {
				delete(bases_copy, c.heap_alloc)
			}
			if len(props_copy) != len(orig_props) || len(calls_copy) != len(orig_calls) ||
				len(ctors_copy) != len(orig_ctors) || len(idxs_copy) != len(orig_idxs) ||
				len(bases_copy) != len(orig_bases) {
				return t
			}

			any_changed := false
			from_is_var := ct.store_kind(&c.store, from_t) == .Indexed_Access || ct.store_kind(&c.store, from_t) == .Type_Parameter

			if from_is_var || len(props_copy) > 0 {
				for &p in props_copy {
					if from_is_var && !could_contain_type_variables(c, p.type_id) {
						continue
					}
					np := _substitute_expr_in_type(c, p.type_id, from_t, to_t, depth + 1, covariant, act)
					if np != p.type_id {
						p.type_id = np
						any_changed = true
					}
				}
			}
			for &ii in idxs_copy {
				nk := _substitute_expr_in_type(c, ii.key_type, from_t, to_t, depth + 1, covariant, act)
				nv := _substitute_expr_in_type(c, ii.value_type, from_t, to_t, depth + 1, covariant, act)
				if nk != ii.key_type || nv != ii.value_type {
					ii.key_type = nk
					ii.value_type = nv
					any_changed = true
				}
			}
			if len(calls_copy) <= 8 {
				for sid, si in calls_copy {
					sig_ptr := ct.store_signature(&c.store, sid)
					if sig_ptr == nil {
						continue
					}
					s := sig_ptr^
					sp_stack: [8]ct.Param_Info = ---
					sp_copy, sp_heap := _stack_or_heap_copy(s.params, sp_stack[:], c.heap_alloc)
					sig_changed := false
					if len(sp_copy) == len(s.params) {
						for &p in sp_copy {
							np := _substitute_expr_in_type(c, p.type_id, from_t, to_t, depth + 1, !covariant, act)
							if np != p.type_id {
								p.type_id = np
								sig_changed = true
							}
						}
					}
					nret := _substitute_expr_in_type(c, s.return_type, from_t, to_t, depth + 1, covariant, act)
					if nret != s.return_type {
						sig_changed = true
					}
					if sig_changed {
						nsid, _ := ct.store_add_signature(&c.store, ct.Signature{
							type_params         = s.type_params,
							params              = sp_copy,
							decl                = s.decl,
							predicate           = s.predicate,
							this_param          = s.this_param,
							return_type         = nret,
							min_arg_count       = s.min_arg_count,
							has_rest            = s.has_rest,
							is_abstract         = s.is_abstract,
							is_method           = s.is_method,
							literal_param_state = s.literal_param_state,
						})
						calls_copy[si] = nsid
						any_changed = true
					}
					if sp_heap {
						delete(sp_copy, c.heap_alloc)
					}
				}
			}
			if len(ctors_copy) <= 4 {
				for sid, si in ctors_copy {
					sig_ptr := ct.store_signature(&c.store, sid)
					if sig_ptr == nil {
						continue
					}
					s := sig_ptr^
					sp_stack: [8]ct.Param_Info = ---
					sp_copy, sp_heap := _stack_or_heap_copy(s.params, sp_stack[:], c.heap_alloc)
					sig_changed := false
					if len(sp_copy) == len(s.params) {
						for &p in sp_copy {
							np := _substitute_expr_in_type(c, p.type_id, from_t, to_t, depth + 1, !covariant, act)
							if np != p.type_id {
								p.type_id = np
								sig_changed = true
							}
						}
					}
					nret := _substitute_expr_in_type(c, s.return_type, from_t, to_t, depth + 1, covariant, act)
					if nret != s.return_type {
						sig_changed = true
					}
					if sig_changed {
						nsid, _ := ct.store_add_signature(&c.store, ct.Signature{
							type_params         = s.type_params,
							params              = sp_copy,
							decl                = s.decl,
							predicate           = s.predicate,
							this_param          = s.this_param,
							return_type         = nret,
							min_arg_count       = s.min_arg_count,
							has_rest            = s.has_rest,
							is_abstract         = s.is_abstract,
							is_method           = s.is_method,
							literal_param_state = s.literal_param_state,
						})
						ctors_copy[si] = nsid
						any_changed = true
					}
					if sp_heap {
						delete(sp_copy, c.heap_alloc)
					}
				}
			}
			if any_changed {
				if new_obj, err := ct.make_object_type(&c.store, (orig_flags - {.Fresh_Literal}) | {.Members_Resolved, .Base_Types_Resolved}, orig_sym, orig_name); err == nil {
					ct.store_object(&c.store, new_obj).decl = orig_decl
					_ = ct.object_freeze_members(&c.store, new_obj, props_copy, calls_copy, ctors_copy, idxs_copy, bases_copy)
					return new_obj
				}
			}
		}
	}
	return t
}

// Simplify trivial deferred conditional types matching `tsgo`'s `getSimplifiedConditionalType`:
//   - `T extends U ? T : never` -> `T` (if `restrictive(T) <: restrictive(U)` or `T == any`) or `never` (if `T & U == never`)
//   - `T extends U ? never : T` -> `never` (if `restrictive(T) <: restrictive(U)` and `T != any`) or `T` (if `T & U == never` or `T == any`)
@(private = "package", require_results)
get_simplified_conditional_type :: proc(c: ^Checker, cond_id: ct.Type_Id, depth: int = 0) -> ct.Type_Id {
	if depth >= 8 || cond_id == ct.TYPE_NONE || ct.store_kind(&c.store, cond_id) != .Conditional {
		return cond_id
	}
	cd := ct.store_conditional(&c.store, cond_id)
	if cd == nil || len(cd.infer_params) > 0 {
		return cond_id
	}
	data := cd^
	inst_check := instantiate_type(c, data.check_type, data.mapper)
	inst_ext := instantiate_type(c, data.extends_type, data.mapper)
	if inst_check == ct.TYPE_ERROR || inst_ext == ct.TYPE_ERROR {
		return cond_id
	}
	true_t := get_conditional_true_type(c, cond_id)
	false_t := get_conditional_false_type(c, cond_id)
	actual_check := _unwrap_algebra_wrapper(c, inst_check)

	// `T extends U ? T : never` (e.g. `Extract<T, T>`, `Extract<keyof Params, keyof Params>`).
	if false_t == ct.TYPE_NEVER && _unwrap_algebra_wrapper(c, true_t) == actual_check {
		if inst_check == ct.TYPE_ANY || inst_ext == ct.TYPE_ANY || inst_ext == ct.TYPE_UNKNOWN || inst_check == inst_ext {
			return get_simplified_conditional_type(c, true_t, depth + 1)
		}
		if inst_ext == ct.TYPE_NEVER {
			return ct.TYPE_NEVER
		}
	}

	// `T extends U ? never : T` (e.g. `Exclude<T, never>`, `Exclude<keyof Params, never>`).
	if true_t == ct.TYPE_NEVER && _unwrap_algebra_wrapper(c, false_t) == actual_check {
		if inst_check != ct.TYPE_ANY && (inst_ext == ct.TYPE_ANY || inst_ext == ct.TYPE_UNKNOWN || inst_check == inst_ext) {
			return ct.TYPE_NEVER
		}
		if inst_check == ct.TYPE_ANY || inst_ext == ct.TYPE_NEVER {
			return get_simplified_conditional_type(c, false_t, depth + 1)
		}
	}
	return cond_id
}

// Default constraint (`inferred_true_branch | false_branch`) of a deferred conditional type,
// preserving `Substitution(T, U)` so `T extends string ? T : never` relates to BOTH `T` and `string`!
@(private = "package", require_results)
get_conditional_default_constraint :: proc(c: ^Checker, cond_id: ct.Type_Id, use_base_check_infer: bool = true) -> ct.Type_Id {
	cd := ct.store_conditional(&c.store, cond_id)
	if cd == nil {
		return ct.TYPE_UNKNOWN
	}
	if c.eval_depth >= MAX_EVAL_DEPTH {
		return ct.TYPE_UNKNOWN
	}
	c.eval_depth += 1
	defer c.eval_depth -= 1

	t_res := _get_conditional_inferred_true_type(c, cond_id, use_base_check_infer = use_base_check_infer)
	// When `extends_type` is `unknown` or `any` (with no `infer` params), the false branch is
	// unreachable for every non-`never` check type (and distributive `never` yields `never`).
	if len(cd.infer_params) == 0 {
		inst_ext := instantiate_type(c, cd.extends_type, cd.mapper)
		if inst_ext == ct.TYPE_UNKNOWN || inst_ext == ct.TYPE_ANY {
			return t_res
		}
	}
	f_res := get_conditional_false_type(c, cond_id)
	// When a distributive conditional already has a tighter non-`any` constraint (e.g.
	// `InstanceType<Request>` where `Request extends typeof Unrelated` -> `Unrelated`,
	// even though the false branch is `any`), do not widen it back to `any`!
	if (t_res == ct.TYPE_ANY || f_res == ct.TYPE_ANY) && cd.is_distributive {
		if dist := get_constraint_of_distributive_conditional_type(c, cond_id); dist != ct.TYPE_NONE &&
			dist != cond_id && dist != ct.TYPE_ANY && dist != ct.TYPE_UNKNOWN && dist != ct.TYPE_ERROR {
			return dist
		}
	}
	u, _ := ct.make_union2(&c.store, t_res, f_res)
	return u
}

// True iff `inst_ext` contains a unit literal that is a strict subtype of `base_check`
// (e.g. `base_check = number`, `inst_ext = 2`), meaning substituting `T -> base_check` into
// `T extends 2 ? "oops" : number` would unsoundly discard the `"oops"` branch!
@(private = "file", require_results)
_ext_has_strict_unit_subtype :: proc(c: ^Checker, base_check, inst_ext: ct.Type_Id) -> bool {
	if inst_ext == ct.TYPE_NONE || inst_ext == ct.TYPE_ERROR {
		return false
	}
	// Perf-1: Check O(1) unit presence on `inst_ext` BEFORE launching a full structural
	// `is_type_assignable_to(c, base_check, inst_ext)` check!
	if (ct.store_flags(&c.store, inst_ext) & ct.TYPE_FLAGS_UNIT) != {} {
		if is_type_assignable_to(c, base_check, inst_ext) {
			return false
		}
		return is_type_assignable_to(c, inst_ext, base_check)
	}
	if ct.store_kind(&c.store, inst_ext) == .Union {
		u := ct.store_union(&c.store, inst_ext)
		if u == nil || len(u.types) == 0 {
			return false
		}
		has_any_unit := false
		for m in u.types {
			if (ct.store_flags(&c.store, m) & ct.TYPE_FLAGS_UNIT) != {} {
				has_any_unit = true
				break
			}
		}
		if !has_any_unit {
			return false
		}
		if is_type_assignable_to(c, base_check, inst_ext) {
			return false
		}
		u = ct.store_union(&c.store, inst_ext)
		if u != nil {
			m_stack: [16]ct.Type_Id = ---
			members, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
			if len(members) == len(u.types) {
				defer if m_heap {
					delete(members, c.heap_alloc)
				}
				for m in members {
					if (ct.store_flags(&c.store, m) & ct.TYPE_FLAGS_UNIT) != {} && is_type_assignable_to(c, m, base_check) {
						return true
					}
				}
			}
		}
	}
	return false
}

// Compute the constraint of a distributive conditional type `T extends U ? X : Y` by substituting
// `T` with its base constraint `base_constraint(T)` (matches `tsgo`'s `getConstraintOfDistributiveConditionalType`).
// Example: `T extends string`, `T extends string ? number : boolean` -> `number` (NOT `number | boolean`!).
@(private = "package", require_results)
get_constraint_of_distributive_conditional_type :: proc(c: ^Checker, cond_id: ct.Type_Id, act_in: ^_Cond_Base_Active = nil) -> ct.Type_Id {
	cd := ct.store_conditional(&c.store, cond_id)
	if cd == nil || !cd.is_distributive {
		return ct.TYPE_NONE
	}
	if c.eval_depth >= MAX_EVAL_DEPTH {
		return ct.TYPE_NONE
	}
	act := act_in if act_in != nil else c.active_cond_base
	hits_before := c.instantiation_limit_hits
	data := cd^
	inst_check := instantiate_type(c, data.check_type, data.mapper)
	ck := ct.store_kind(&c.store, inst_check)
	base_check := ct.TYPE_NONE
	#partial switch ck {
	case .Type_Parameter, .Substitution:
		base_check = get_base_constraint_type(c, inst_check)
	case .Conditional:
		base_check = _get_conditional_base_constraint_rec(c, inst_check, act, act.cur_depth + 1) if act != nil else get_conditional_base_constraint(c, inst_check)
	case .Indexed_Access:
		base_check = get_indexed_access_base_constraint(c, inst_check, (act.cur_depth + 1) if act != nil else 0, act)
	case .Mapped:
		if len(data.infer_params) == 0 {
			base_check = get_mapped_base_constraint(c, inst_check)
		}
	case .Union:
		if len(data.infer_params) == 0 {
			base_check = get_base_constraint_type(c, inst_check)
		}
	case .Index:
		// If `keyof MappedWithAsNameType`, compute its remapped key constraint (`N[P := C]`);
		// otherwise `keyof T` has upper bound `string | number | symbol` (`PropertyKey`), so
		// `Exclude<keyof T, symbol>` reduces cleanly to `string | number`!
		if idx := ct.store_index_type(&c.store, inst_check); idx != nil && ct.store_kind(&c.store, idx.target) == .Mapped {
			if remapped := get_index_of_remapped_mapped_constraint(c, idx.target); remapped != ct.TYPE_NONE && remapped != inst_check {
				if ct.store_kind(&c.store, remapped) == .Conditional {
					reduced := _get_conditional_base_constraint_rec(c, remapped, act, act.cur_depth + 1) if act != nil else get_conditional_base_constraint(c, remapped)
					if reduced != ct.TYPE_NONE && reduced != ct.TYPE_UNKNOWN && reduced != ct.TYPE_ERROR {
						remapped = reduced
					}
				}
				base_check = remapped
			}
		}
		if base_check == ct.TYPE_NONE {
			base_check = _make_property_key_union(c)
		}
	case:
		return ct.TYPE_NONE
	}
	if base_check == ct.TYPE_ERROR {
		if c.instantiation_limit_hits > hits_before || c.oom || c.file_aborted || c.store.budget_exceeded {
			return ct.TYPE_NONE
		}
		return ct.TYPE_ERROR
	}

	// Check `T extends U ? never : ...` via `.Strict_Subtype` BEFORE bailing on
	// unconstrained `base_check == TYPE_UNKNOWN` so `Exclude<T, T>` yields `never`
	// even for unconstrained `T` (while `.Strict_Subtype` keeps `Exclude<T, any>` sound).
	inst_ext := ct.TYPE_NONE
	if len(data.infer_params) == 0 && inst_check != ct.TYPE_ANY {
		true_is_never := data.true_type == ct.TYPE_NEVER
		if !true_is_never && data.true_type == ct.TYPE_NONE {
			if t_ast, _, ok := _get_conditional_branch_ast(c, data.decl, true); ok && t_ast != nil {
				_, true_is_never = _unwrap_paren_type_ast(t_ast).(^ast.Ts_Never_Keyword)
			}
		}
		if true_is_never {
			c.eval_depth += 1
			inst_ext = instantiate_type(c, data.extends_type, data.mapper)
			if inst_ext != ct.TYPE_NONE && inst_ext != ct.TYPE_ERROR {
				saved_diags_nv := c.diags
				c.diags = nil
				chk_sub := _relate_types(c, inst_check, inst_ext, .Strict_Subtype, false) != .False
				c.diags = saved_diags_nv
				if chk_sub {
					c.eval_depth -= 1
					return ct.TYPE_NEVER
				}
			}
			c.eval_depth -= 1
		}
	}

	if base_check == ct.TYPE_NONE || base_check == inst_check || base_check == ct.TYPE_UNKNOWN {
		return ct.TYPE_NONE
	}
	force_dist := true
	if ct.store_kind(&c.store, base_check) == .Union {
		if u := ct.store_union(&c.store, base_check); u != nil && len(u.types) > 32 {
			if len(data.infer_params) > 0 {
				return ct.TYPE_NONE
			}
			force_dist = false
		}
	}

	c.eval_depth += 1
	defer c.eval_depth -= 1

	if inst_ext == ct.TYPE_NONE {
		inst_ext = instantiate_type(c, data.extends_type, data.mapper)
	}
	if _ext_has_strict_unit_subtype(c, base_check, inst_ext) {
		return ct.TYPE_NONE
	}

	dist_mapper := data.mapper
	check_tp := _unwrap_algebra_wrapper(c, data.check_type)
	inst_check_tp := _unwrap_algebra_wrapper(c, inst_check)
	if dist_mapper != ct.MAPPER_ID_NONE {
		sm, _ := ct.make_shadow_simple_mapper(&c.store, check_tp, base_check)
		dist_mapper, _ = ct.merge_mappers(&c.store, sm, dist_mapper)
		if inst_check_tp != check_tp && ct.store_kind(&c.store, inst_check_tp) == .Type_Parameter {
			sm2, _ := ct.make_shadow_simple_mapper(&c.store, inst_check_tp, base_check)
			dist_mapper, _ = ct.merge_mappers(&c.store, sm2, dist_mapper)
		}
	} else {
		dist_mapper, _ = ct.make_simple_mapper(&c.store, check_tp, base_check)
	}

	// Cap tail-recursion steps tightly (max 8 steps) so recursive `type-fest` conditionals
	// never unroll 1000 steps during constraint computation while non-recursive distributive
	// conditionals (`T extends string ? number : boolean`, `T extends "a" | "b" ? ...`) finish in 1-2 steps.
	saved_diags := c.diags
	c.diags = nil
	res := _eval_conditional_loop(c, ct.TYPE_NONE, data, dist_mapper, TAIL_RECURSION_CAP - 8, force_dist_union = force_dist)
	if res == ct.TYPE_NEVER {
		keep_never := len(data.infer_params) == 0 &&
			inst_ext != ct.TYPE_NONE && inst_ext != ct.TYPE_ERROR &&
			base_check != ct.TYPE_ANY &&
			_relate_types(c, base_check, inst_ext, .Strict_Subtype, false) != .False
		c.diags = saved_diags
		if keep_never {
			return ct.TYPE_NEVER
		}
		return ct.TYPE_NONE
	}
	c.diags = saved_diags
	if res == cond_id || res == ct.TYPE_NONE || res == ct.TYPE_ERROR {
		return ct.TYPE_NONE
	}
	return res
}

// True iff `id` is strictly a primitive / literal / null / undefined / void / never / unique-symbol
// (or union thereof), so an `.Object` or `.Tuple` is guaranteed NEVER assignable to `id` in O(1)!
@(private = "file", require_results)
_is_strictly_non_object_type :: proc "contextless" (c: ^Checker, id: ct.Type_Id) -> bool {
	if id == ct.TYPE_NONE {
		return false
	}
	f := ct.store_flags(&c.store, id)
	if (f & (ct.TYPE_FLAGS_PRIMITIVE | ct.Type_Flags{.Never})) != {} {
		return true
	}
	if ct.store_kind(&c.store, id) == .Union {
		u := ct.store_union(&c.store, id)
		if u == nil || len(u.types) == 0 {
			return false
		}
		for m in u.types {
			mf := ct.store_flags(&c.store, m)
			if (mf & (ct.TYPE_FLAGS_PRIMITIVE | ct.Type_Flags{.Never})) == {} {
				return false
			}
		}
		return true
	}
	return false
}

@(private = "file", require_results)
_is_assignable_in_conditional :: proc(c: ^Checker, source, target: ct.Type_Id) -> bool {
	if is_type_assignable_to(c, source, target) {
		return true
	}
	// Tuple -> structural Object (e.g. `[any, any] extends { length: 2 }`,
	// `[A, B?] extends { length: 1 | 2 }`, `[string, number] extends { 0: string; length: 2 }`):
	// `relater` widens Tuple -> Array<ElemUnion> (losing literal `length` and fixed numeric keys).
	// Verify directly against the tuple's exact properties when `target` is a non-Array structural object.
	s_u := _unwrap_algebra_wrapper(c, source)
	t_u := _unwrap_algebra_wrapper(c, target)
	if ct.store_kind(&c.store, s_u) != .Tuple || ct.store_kind(&c.store, t_u) != .Object {
		return false
	}
	if _, _, t_is_arr := get_array_element_type(c, t_u); t_is_arr {
		return false
	}
	ensure_object_members_resolved(c, t_u)
	tobj := ct.store_object(&c.store, t_u)
	if tobj == nil {
		return false
	}
	if len(ct.object_call_sigs(&c.store, tobj)) > 0 || len(ct.object_construct_sigs(&c.store, tobj)) > 0 {
		return false
	}
	t_prop_count := len(ct.object_props(&c.store, tobj))
	t_idx_count := len(ct.object_index_infos(&c.store, tobj))
	if t_prop_count == 0 && t_idx_count == 0 {
		return false
	}
	for i in 0 ..< t_prop_count {
		tp := ct.object_props(&c.store, ct.store_object(&c.store, t_u))[i]
		sp, found := get_property_of_type(c, s_u, tp.name)
		if !found {
			if .Optional in tp.flags {
				continue
			}
			return false
		}
		if (.Optional in sp.flags) && (.Optional not_in tp.flags) && c.opts.strict_null_checks {
			return false
		}
		sp_t := sp.type_id
		if (.Optional in sp.flags) && c.opts.strict_null_checks {
			sp_t, _ = ct.make_union2(&c.store, sp_t, ct.TYPE_UNDEFINED)
		}
		tp_t := tp.type_id
		if (.Optional in tp.flags) && c.opts.strict_null_checks {
			tp_t, _ = ct.make_union2(&c.store, tp_t, ct.TYPE_UNDEFINED)
		}
		if !is_type_assignable_to(c, sp_t, tp_t) {
			return false
		}
	}
	for i in 0 ..< t_idx_count {
		t_idx := ct.object_index_infos(&c.store, ct.store_object(&c.store, t_u))[i]
		s_val, has_idx := get_index_value_of_type(c, s_u, t_idx.key_type)
		if !has_idx || !is_type_assignable_to(c, s_val, t_idx.value_type) {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_is_non_distributable_container :: proc "contextless" (c: ^Checker, id: ct.Type_Id) -> bool {
	k := ct.store_kind(&c.store, id)
	if k == .Object {
		return true
	}
	if k == .Tuple {
		if tup := ct.store_tuple(&c.store, id); tup != nil {
			for ef in tup.elem_flags {
				if .Variadic in ef {
					return false
				}
			}
			return true
		}
	}
	if k == .Intersection {
		if inter := ct.store_intersection(&c.store, id); inter != nil && len(inter.types) > 0 {
			for m in inter.types {
				mk := ct.store_kind(&c.store, m)
				if mk == .Object {
					continue
				}
				if mk == .Tuple {
					if tup := ct.store_tuple(&c.store, m); tup != nil {
						has_var := false
						for ef in tup.elem_flags {
							if .Variadic in ef {
								has_var = true
								break
							}
						}
						if !has_var {
							continue
						}
					}
				}
				return false
			}
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_ext_has_direct_bare_infer_in_intersection :: proc "contextless" (
	c: ^Checker,
	ext_t: ct.Type_Id,
	inf_params: []ct.Type_Id,
) -> bool {
	if ct.store_kind(&c.store, ext_t) != .Intersection {
		return false
	}
	inter := ct.store_intersection(&c.store, ext_t)
	if inter == nil {
		return false
	}
	for m in inter.types {
		for ip in inf_params {
			if m == ip {
				return true
			}
		}
	}
	return false
}

@(private = "file", require_results)
_is_cond_true_branch_check_type :: proc "contextless" (c: ^Checker, cd: ^ct.Conditional_Data, inst_check: ct.Type_Id) -> bool {
	if cd == nil {
		return false
	}
	if cd.true_type != ct.TYPE_NONE {
		if cd.true_type == cd.check_type || (inst_check != ct.TYPE_NONE && cd.true_type == inst_check) {
			return true
		}
	}
	if cd.decl == binder.NODE_REF_NONE || c.pb == nil {
		return false
	}
	f := binder.get_file(c.pb, cd.decl.file)
	if f == nil || int(cd.decl.node) >= len(f.nodes) {
		return false
	}
	cn, is_cn := f.nodes[cd.decl.node].(^ast.Ts_Conditional_Type)
	if !is_cn || cn == nil {
		return false
	}
	c_ref, c_ok := _unwrap_paren_type_ast(cn.check_type).(^ast.Ts_Type_Reference)
	t_ref, t_ok := _unwrap_paren_type_ast(cn.true_type).(^ast.Ts_Type_Reference)
	if !c_ok || !t_ok || c_ref == nil || t_ref == nil ||
		c_ref.qualified != nil || t_ref.qualified != nil ||
		c_ref.type_arguments != nil || t_ref.type_arguments != nil {
		return false
	}
	return c_ref.ident.name == t_ref.ident.name && len(c_ref.ident.name) > 0
}

@(private = "file", require_results)
_resolve_true_branch_ext_cap :: proc(c: ^Checker, cd: ^ct.Conditional_Data) -> ct.Type_Id {
	if cd == nil || len(cd.infer_params) > 0 {
		return ct.TYPE_NONE
	}
	inst_ext := instantiate_type(c, cd.extends_type, cd.mapper)
	if inst_ext == ct.TYPE_NONE || inst_ext == ct.TYPE_ERROR || inst_ext == ct.TYPE_ANY || inst_ext == ct.TYPE_UNKNOWN {
		return ct.TYPE_NONE
	}
	if _is_instantiable_type(c, inst_ext) {
		base_ext := get_base_constraint_type(c, inst_ext)
		if base_ext != ct.TYPE_NONE && base_ext != ct.TYPE_ERROR && base_ext != ct.TYPE_ANY && base_ext != ct.TYPE_UNKNOWN {
			return base_ext
		}
		return ct.TYPE_NONE
	}
	return inst_ext
}

@(private = "file", require_results)
_is_callable_or_union_of_callables :: proc(c: ^Checker, id: ct.Type_Id) -> bool {
	if id == ct.TYPE_NONE {
		return false
	}
	k := ct.store_kind(&c.store, id)
	if k == .Union {
		u := ct.store_union(&c.store, id)
		if u == nil || len(u.types) == 0 {
			return false
		}
		for m in u.types {
			if !_is_callable_or_union_of_callables(c, m) {
				return false
			}
		}
		return true
	}
	if k == .Object {
		sbuf: _Sig_Buf
		defer _sig_buf_destroy(&sbuf)
		_collect_signatures_buf(c, id, false, &sbuf)
		return len(_sig_buf_slice(&sbuf)) > 0
	}
	return false
}

@(private = "package", require_results)
_is_cond_false_branch_check_type :: proc "contextless" (c: ^Checker, cd: ^ct.Conditional_Data, inst_check: ct.Type_Id) -> bool {
	if cd == nil {
		return false
	}
	if cd.false_type != ct.TYPE_NONE {
		if cd.false_type == cd.check_type || (inst_check != ct.TYPE_NONE && cd.false_type == inst_check) {
			return true
		}
	}
	if cd.decl == binder.NODE_REF_NONE || c.pb == nil {
		return false
	}
	f := binder.get_file(c.pb, cd.decl.file)
	if f == nil || int(cd.decl.node) >= len(f.nodes) {
		return false
	}
	cn, is_cn := f.nodes[cd.decl.node].(^ast.Ts_Conditional_Type)
	if !is_cn || cn == nil {
		return false
	}
	c_ref, c_ok := _unwrap_paren_type_ast(cn.check_type).(^ast.Ts_Type_Reference)
	f_ref, f_ok := _unwrap_paren_type_ast(cn.false_type).(^ast.Ts_Type_Reference)
	if !c_ok || !f_ok || c_ref == nil || f_ref == nil ||
		c_ref.qualified != nil || f_ref.qualified != nil ||
		c_ref.type_arguments != nil || f_ref.type_arguments != nil {
		return false
	}
	return c_ref.ident.name == f_ref.ident.name && len(c_ref.ident.name) > 0
}

@(private = "file")
_COND_BASE_ACTIVE_CAP :: 24

@(private = "package")
_COND_BASE_MAX_DEPTH :: 20

@(private = "package")
_COND_BASE_MAX_VISITED :: 192

@(private = "package")
_Cond_Base_Active :: struct {
	ids:              [_COND_BASE_ACTIVE_CAP]ct.Type_Id,
	decls:            [_COND_BASE_ACTIVE_CAP]binder.Node_Ref,
	checks:           [_COND_BASE_ACTIVE_CAP]ct.Type_Id,
	len:              int,
	visited_nodes:    int,
	min_cycle_idx:    int,
	cur_depth:        int,
	hit_cycle:        bool,
	hit_depth_cutoff: bool,
}

@(private = "file", require_results)
_cond_base_active_find :: proc "contextless" (act: ^_Cond_Base_Active, cond_id: ct.Type_Id, decl: binder.Node_Ref) -> int {
	for i in 0 ..< act.len {
		if act.ids[i] == cond_id {
			return i
		}
		if decl != binder.NODE_REF_NONE && act.decls[i] == decl {
			return i
		}
	}
	return -1
}

// Compute the resolved base constraint of a deferred conditional type, using
// `get_constraint_of_distributive_conditional_type` when distributive, narrowing `Check`
// to `Substitution(Check, Extends)`, and recursively reducing nested/recursive deferred
// conditionals with a least-fixed-point cycle guard!
// Memoized in `c.cond_base_constraint_memo`.
@(private = "package", require_results)
get_conditional_base_constraint :: proc(c: ^Checker, cond_id: ct.Type_Id) -> ct.Type_Id {
	cd := ct.store_conditional(&c.store, cond_id)
	if cd == nil {
		return ct.TYPE_UNKNOWN
	}
	if cached, hit := _steady_type_map_get(&c.cond_base_constraint_memo, cond_id); hit {
		return cached
	}
	// Perf-2: Inherit enclosing `_Cond_Base_Active` on re-entrant calls (e.g. across
	// `get_base_constraint_type` / `get_indexed_access_base_constraint` / relater hops)
	// so cross-call cycles share active IDs, visited budget, and depth instead of resetting to 0!
	if prev_act := c.active_cond_base; prev_act != nil {
		return _get_conditional_base_constraint_rec(c, cond_id, prev_act, prev_act.cur_depth + 1)
	}
	hits_before := c.instantiation_limit_hits
	act := _Cond_Base_Active{
		min_cycle_idx = _COND_BASE_ACTIVE_CAP,
	}
	c.active_cond_base = &act
	defer c.active_cond_base = nil
	res := _get_conditional_base_constraint_rec(c, cond_id, &act, 0)
	// At root (`prev_act == nil`), any cycle was strictly internal to `cond_id`, so its least-fixed-point
	// base constraint is self-contained and safe to cache (skip caching if a depth cutoff fired).
	if _can_steady_cache(c, hits_before) && res != ct.TYPE_NONE && res != ct.TYPE_ERROR && !act.hit_depth_cutoff {
		_steady_type_map_put(&c.cond_base_constraint_memo, cond_id, res)
	}
	return res
}

@(private = "package", require_results)
_get_conditional_base_constraint_rec :: proc(
	c: ^Checker,
	cond_id: ct.Type_Id,
	act: ^_Cond_Base_Active,
	depth: int,
) -> ct.Type_Id {
	cd := ct.store_conditional(&c.store, cond_id)
	if cd == nil {
		return ct.TYPE_UNKNOWN
	}
	if cached, hit := _steady_type_map_get(&c.cond_base_constraint_memo, cond_id); hit {
		return cached
	}
	prev_active := c.active_cond_base
	c.active_cond_base = act
	defer c.active_cond_base = prev_active
	prev_depth := act.cur_depth
	act.cur_depth = depth
	defer act.cur_depth = prev_depth
	if depth >= _COND_BASE_MAX_DEPTH || c.eval_depth >= MAX_EVAL_DEPTH || act.visited_nodes >= _COND_BASE_MAX_VISITED {
		act.hit_cycle = true
		act.hit_depth_cutoff = true
		// Even at depth/visited cutoff, `X extends E ? X : never` (`Extract<RecCond, PropertyKey>`)
		// and `Static extends unknown[] ? Static : []` have a sound upper bound capped by `E | F`!
		if len(cd.infer_params) == 0 && c.eval_depth < MAX_EVAL_DEPTH {
			data_cut := cd^
			inst_check_cut := instantiate_type(c, data_cut.check_type, data_cut.mapper)
			if _is_cond_true_branch_check_type(c, &data_cut, inst_check_cut) {
				if ext_cap := _resolve_true_branch_ext_cap(c, &data_cut); ext_cap != ct.TYPE_NONE {
					f_cut := data_cut.false_type
					if f_cut == ct.TYPE_NONE {
						if f_ast, _, ok := _get_conditional_branch_ast(c, data_cut.decl, false); ok && f_ast != nil {
							if _, is_nv := _unwrap_paren_type_ast(f_ast).(^ast.Ts_Never_Keyword); is_nv {
								f_cut = ct.TYPE_NEVER
							} else {
								f_cut = get_conditional_false_type(c, cond_id)
							}
						}
					} else if data_cut.mapper != ct.MAPPER_ID_NONE {
						f_cut = instantiate_type(c, f_cut, data_cut.mapper)
					}
					if f_cut == ct.TYPE_NEVER {
						return ext_cap
					}
					if f_cut != ct.TYPE_NONE && f_cut != ct.TYPE_ERROR && f_cut != ct.TYPE_ANY && f_cut != ct.TYPE_UNKNOWN && !_is_instantiable_type(c, f_cut) {
						u_cut, _ := ct.make_union2(&c.store, ext_cap, f_cut)
						return u_cut
					}
				}
			}
		}
		return ct.TYPE_UNKNOWN
	}
	act.visited_nodes += 1

	decl := cd.decl
	inst_check := instantiate_type(c, cd.check_type, cd.mapper)
	if match_idx := _cond_base_active_find(act, cond_id, decl); match_idx >= 0 {
		// Recursive self-reference in a conditional union constraint contributes no new upper bound
		// beyond the non-recursive base branches (Knaster-Tarski least fixed point), EXCEPT when a
		// recursive identity-base-case conditional (`F<T> = T extends E ? F<Step<T>> : T`) recurses
		// with a DIFFERENT check type (`Step<T>`), whose non-recursive false branch is `Step<T>`!
		act.hit_cycle = true
		if match_idx < act.min_cycle_idx {
			act.min_cycle_idx = match_idx
		}
		if act.ids[match_idx] != cond_id &&
			cd.is_distributive &&
			inst_check != ct.TYPE_NONE &&
			inst_check != act.checks[match_idx] &&
			_is_cond_false_branch_check_type(c, cd, inst_check) &&
			act.len < _COND_BASE_ACTIVE_CAP {
			guard_idx := act.len
			act.ids[guard_idx] = cond_id
			act.decls[guard_idx] = decl
			act.checks[guard_idx] = inst_check
			act.len += 1
			// X-5: Exclude `extends_type` from `inst_check`'s union base constraint in the false-branch
			// cycle base case (e.g. `StateValuePath<C>` where `C extends string | StateValueMap` -> `string`).
			data_cyc := cd^
			step_input := _get_conditional_narrowed_false_type(c, cond_id, data_cyc, inst_check)
			if step_input == ct.TYPE_NONE || step_input == ct.TYPE_ERROR {
				step_input = inst_check
			}
			step_res := _resolve_branch_base_constraint(c, step_input, act, depth + 1)
			act.len -= 1
			return step_res
		}
		return ct.TYPE_NEVER
	}
	if act.len >= _COND_BASE_ACTIVE_CAP {
		act.hit_cycle = true
		act.hit_depth_cutoff = true
		return ct.TYPE_UNKNOWN
	}

	my_idx := act.len
	saved_min_cycle := act.min_cycle_idx
	saved_depth_cutoff := act.hit_depth_cutoff
	act.ids[my_idx] = cond_id
	// Keep `act.decls[my_idx]` unset while resolving `inst_check`'s base constraint so nested
	// same-alias conditionals (e.g. `Parameters<Parameters<T>[1]>[0]`) do not falsely hit a
	// decl cycle; exact `act.ids[my_idx] = cond_id` still guards true identity cycles, and
	// `act.decls[my_idx] = decl` is armed before descending into this conditional's branches.
	act.decls[my_idx] = binder.NODE_REF_NONE
	act.checks[my_idx] = inst_check
	act.len += 1
	act.min_cycle_idx = _COND_BASE_ACTIVE_CAP
	act.hit_depth_cutoff = false

	hits_before := c.instantiation_limit_hits
	c.eval_depth += 1

	res := ct.TYPE_UNKNOWN
	// 1. Distributive conditional with constrained check type (`T extends C`):
	//    tightly bounded by `TAIL_RECURSION_CAP - 8`, `_Cond_Base_Active`, `_COND_BASE_MAX_DEPTH`,
	//    `_COND_BASE_MAX_VISITED`, and `cond_base_constraint_memo`; fall through to Step 2 if the
	//    distributive result stays the same conditional decl or resolves to `unknown` / cycle-derived `never`!
	used_dist := false
	if cd.is_distributive {
		saved_visited_d := act.visited_nodes
		saved_cutoff_d := act.hit_depth_cutoff
		saved_cycle_d := act.hit_cycle
		hits_before_d := c.instantiation_limit_hits
		if dist_c := get_constraint_of_distributive_conditional_type(c, cond_id, act); dist_c != ct.TYPE_NONE && dist_c != cond_id {
			if dist_c == ct.TYPE_ERROR && c.instantiation_limit_hits == hits_before_d && !c.oom && !c.file_aborted && !c.store.budget_exceeded {
				res = ct.TYPE_ERROR
				used_dist = true
			} else {
				dist_same_decl := false
				if decl != binder.NODE_REF_NONE {
					if ct.store_kind(&c.store, dist_c) == .Conditional {
						if dcd := ct.store_conditional(&c.store, dist_c); dcd != nil && dcd.decl == decl {
							dist_same_decl = true
						}
					} else if ct.store_kind(&c.store, dist_c) == .Union {
						if du := ct.store_union(&c.store, dist_c); du != nil {
							for dm in du.types {
								if ct.store_kind(&c.store, dm) == .Conditional {
									if dcd := ct.store_conditional(&c.store, dm); dcd != nil && dcd.decl == decl {
										dist_same_decl = true
										break
									}
								}
							}
						}
					}
				}
				if !dist_same_decl {
					act.decls[my_idx] = decl
					cycle_before_d := act.hit_cycle
					dist_res := _resolve_branch_base_constraint(c, dist_c, act, depth + 1)
					d_hit_cycle := act.hit_cycle && !cycle_before_d
					// If a distributive `X extends U ? X : F` collapsed to `any` solely because
					// `base_check(X) == any`, fall through to Step 2 so `ext_cap` (`U`) caps the
					// true branch (e.g. `Assume<X, Target>`) while explicit `any` branches stay `any`.
					dist_uncapped_any := dist_res == ct.TYPE_ANY &&
						len(cd.infer_params) == 0 &&
						_is_cond_true_branch_check_type(c, cd, inst_check) &&
						_resolve_true_branch_ext_cap(c, cd) != ct.TYPE_NONE
					if dist_res != ct.TYPE_NONE && dist_res != ct.TYPE_UNKNOWN && dist_res != ct.TYPE_ERROR &&
						!dist_uncapped_any &&
						!(dist_res == ct.TYPE_NEVER && d_hit_cycle && dist_c != ct.TYPE_NEVER) {
						res = dist_res
						used_dist = true
					}
					if !used_dist {
						act.decls[my_idx] = binder.NODE_REF_NONE
					}
				} else if ct.store_kind(&c.store, inst_check) == .Index && ct.store_kind(&c.store, dist_c) == .Conditional {
					// Distributive conditional over `keyof MappedWithAs` (e.g. `Exclude<keyof OmitIdx<T>, never>`)
					// simplified its check type to `keyof T` (`Exclude<keyof T, never>`): use `dist_c`'s
					// default constraint (`keyof T`) without re-entering the same conditional decl!
					if def_d := get_conditional_default_constraint(c, dist_c); def_d != ct.TYPE_NONE &&
						def_d != ct.TYPE_UNKNOWN && def_d != ct.TYPE_ERROR && def_d != dist_c && def_d != cond_id {
						res = def_d
						used_dist = true
					}
				}
			}
		}
		if !used_dist {
			// Speculative Step 1 failed; do not let its unrolling starve Step 2's cycle-guarded resolution.
			act.hit_depth_cutoff = saved_cutoff_d
			act.hit_cycle = saved_cycle_d
			if act.visited_nodes > saved_visited_d + 16 {
				act.visited_nodes = saved_visited_d + 16
			}
		}
	}

	if !used_dist && len(cd.infer_params) > 0 && ct.store_kind(&c.store, inst_check) == .Indexed_Access {
		// D4b: When `inst_check` is a deferred `.Indexed_Access` (e.g. `this['prepare']` in
		// `ReturnType<this['prepare']>` or non-distributive `this['prepare'] extends (...args: any) => infer R ? R : ...`),
		// evaluate `infer` against `get_base_constraint_type(c, inst_check)` when it matches `extends_type`!
		if base_ia_check := get_base_constraint_type(c, inst_check); base_ia_check != ct.TYPE_NONE &&
			base_ia_check != inst_check && base_ia_check != ct.TYPE_UNKNOWN &&
			base_ia_check != ct.TYPE_ANY && base_ia_check != ct.TYPE_ERROR {
			if ia_res, ia_ok := _eval_indexed_access_infer_base_constraint(c, cd^, base_ia_check); ia_ok {
				act.decls[my_idx] = decl
				cycle_before_ia := act.hit_cycle
				ia_resolved := _resolve_branch_base_constraint(c, ia_res, act, depth + 1)
				ia_hit_cycle := act.hit_cycle && !cycle_before_ia
				if ia_resolved != ct.TYPE_NONE && ia_resolved != ct.TYPE_UNKNOWN && ia_resolved != ct.TYPE_ERROR &&
					!(ia_resolved == ct.TYPE_NEVER && ia_hit_cycle && ia_res != ct.TYPE_NEVER) {
					res = ia_resolved
					used_dist = true
				}
				if !used_dist {
					act.decls[my_idx] = binder.NODE_REF_NONE
				}
			}
		}
	}

	if !used_dist && len(cd.infer_params) > 0 &&
		(ct.store_kind(&c.store, inst_check) == .Conditional ||
			(ct.store_kind(&c.store, inst_check) == .Union && _is_callable_or_union_of_callables(c, inst_check))) {
		// P3 U2I: Contravariant `infer` base-constraint inference when `inst_check` is either:
		//  - a distributive conditional whose base constraint is a function or union of functions, OR
		//  - an already-distributed `.Union` of callables (e.g. `U2I<M1<T> | ... | M6<T>>`).
		base_cond_check := ct.TYPE_NONE
		if ct.store_kind(&c.store, inst_check) == .Union {
			base_cond_check = inst_check
		} else if inner_cd := ct.store_conditional(&c.store, inst_check); inner_cd != nil && inner_cd.is_distributive {
			cand := _get_conditional_base_constraint_rec(c, inst_check, act, depth + 1)
			if cand != ct.TYPE_NONE && cand != inst_check &&
				cand != ct.TYPE_UNKNOWN && cand != ct.TYPE_ANY &&
				cand != ct.TYPE_ERROR && _is_callable_or_union_of_callables(c, cand) {
				base_cond_check = cand
			}
		}
		if base_cond_check != ct.TYPE_NONE {
			if u2i_res, u2i_ok := _eval_indexed_access_infer_base_constraint(c, cd^, base_cond_check); u2i_ok &&
				u2i_res != ct.TYPE_NONE && u2i_res != ct.TYPE_NEVER && u2i_res != ct.TYPE_UNKNOWN && u2i_res != ct.TYPE_ERROR {
				act.decls[my_idx] = decl
				cycle_before_u2i := act.hit_cycle
				u2i_resolved := _resolve_branch_base_constraint(c, u2i_res, act, depth + 1)
				u2i_hit_cycle := act.hit_cycle && !cycle_before_u2i
				if u2i_resolved != ct.TYPE_NONE && u2i_resolved != ct.TYPE_UNKNOWN && u2i_resolved != ct.TYPE_ERROR &&
					!(u2i_resolved == ct.TYPE_NEVER && u2i_hit_cycle && u2i_res != ct.TYPE_NEVER) {
					res = u2i_resolved
					used_dist = true
				}
			}
		}
	}

	if !used_dist {
		act.decls[my_idx] = decl
		hits_step2 := c.instantiation_limit_hits
		if c.oom {
			act.hit_depth_cutoff = true
			res = ct.TYPE_UNKNOWN
		} else {
			// 2. Default constraint (`inferred_true_branch | false_branch`, matching `tsgo`
			//    `getDefaultConstraintOfConditionalType` — preserving `any`/`error` branches!)
			//    and recursively reducing nested deferred conditionals, substitutions, indexed
			//    mapped types, tuples, intersections, and templates!
			data_copy := cd^
			true_is_check := len(data_copy.infer_params) == 0 && _is_cond_true_branch_check_type(c, &data_copy, inst_check)
			t_raw := _get_conditional_inferred_true_type(c, cond_id)
			if !true_is_check && len(data_copy.infer_params) == 0 && ct.store_kind(&c.store, t_raw) == .Substitution {
				if sub_t := ct.store_substitution(&c.store, t_raw); sub_t != nil && sub_t.base_type == inst_check {
					true_is_check = true
				}
			}
			ext_cap := _resolve_true_branch_ext_cap(c, &data_copy) if true_is_check else ct.TYPE_NONE
			// If `extends_type` is `unknown` or `any` (with no `infer` params), the false branch is
			// unreachable (for non-`never` check types it takes true; for `never` distributive yields `never`).
			ext_is_top := false
			if len(data_copy.infer_params) == 0 {
				inst_ext_check := instantiate_type(c, data_copy.extends_type, data_copy.mapper)
				ext_is_top = inst_ext_check == ct.TYPE_UNKNOWN || inst_ext_check == ct.TYPE_ANY
			}

			t_raw_failed := c.instantiation_limit_hits != hits_step2 &&
				(t_raw == ct.TYPE_NONE || t_raw == ct.TYPE_ERROR || t_raw == ct.TYPE_UNKNOWN ||
					t_raw == ct.TYPE_NEVER || t_raw == ct.TYPE_ANY)
			if t_raw_failed {
				// Any `Ts_Template_Literal_Type` branch (e.g. `` `${K}.${StateValuePath<C>}` ``)
				// is always bounded above by `string` even if an inner recursive instantiation hit a limit.
				if t_ast, _, has_t := _get_conditional_branch_ast(c, data_copy.decl, true); has_t && t_ast != nil {
					if _, is_tpl := _unwrap_paren_type_ast(t_ast).(^ast.Ts_Template_Literal_Type); is_tpl {
						t_raw = ct.TYPE_STRING
						t_raw_failed = false
					}
				}
			}
			if c.oom || (t_raw_failed && ext_cap == ct.TYPE_NONE) {
				act.hit_depth_cutoff = true
				res = ct.TYPE_UNKNOWN
			} else if ext_is_top {
				if t_raw == ct.TYPE_ANY || t_raw == ct.TYPE_ERROR {
					res = t_raw
				} else {
					cycle_before_t := act.hit_cycle
					cutoff_before_t := act.hit_depth_cutoff
					t_res := _resolve_branch_base_constraint(c, t_raw, act, depth + 1)
					t_hit_cycle := act.hit_cycle && !cycle_before_t
					t_hit_cutoff := act.hit_depth_cutoff && !cutoff_before_t
					if ext_cap != ct.TYPE_NONE && (t_res == ct.TYPE_UNKNOWN || t_hit_cutoff || (t_res == ct.TYPE_NEVER && t_hit_cycle && t_raw != ct.TYPE_NEVER)) {
						t_res = ext_cap
						t_hit_cycle = false
					}
					if t_res == ct.TYPE_NEVER && t_hit_cycle && t_raw != ct.TYPE_NEVER {
						res = ct.TYPE_UNKNOWN
					} else {
						res = t_res
					}
				}
			} else if t_raw == ct.TYPE_ERROR {
				res = ct.TYPE_ERROR
			} else if t_raw == ct.TYPE_ANY {
				res = ct.TYPE_ANY
			} else {
				hits_after_t_raw := c.instantiation_limit_hits
				f_raw := _get_conditional_narrowed_false_type(c, cond_id, data_copy, inst_check)
				f_raw_failed := c.instantiation_limit_hits != hits_after_t_raw &&
					(f_raw == ct.TYPE_NONE || f_raw == ct.TYPE_ERROR || f_raw == ct.TYPE_UNKNOWN ||
						f_raw == ct.TYPE_NEVER || f_raw == ct.TYPE_ANY)
				if c.oom || (f_raw_failed && ext_cap == ct.TYPE_NONE) {
					act.hit_depth_cutoff = true
					res = ct.TYPE_UNKNOWN
				} else if f_raw == ct.TYPE_ERROR {
					res = ct.TYPE_ERROR
				} else if f_raw == ct.TYPE_ANY {
					res = ct.TYPE_ANY
				} else {
					hits_before_t_res := c.instantiation_limit_hits
					cycle_before_t := act.hit_cycle
					cutoff_before_t := act.hit_depth_cutoff
					t_res := ext_cap if (t_raw_failed && ext_cap != ct.TYPE_NONE) else _resolve_branch_base_constraint(c, t_raw, act, depth + 1)
					t_hit_cycle := act.hit_cycle && !cycle_before_t
					t_hit_cutoff := act.hit_depth_cutoff && !cutoff_before_t
					t_res_failed := c.instantiation_limit_hits != hits_before_t_res &&
						(t_res == ct.TYPE_NONE || t_res == ct.TYPE_ERROR || t_res == ct.TYPE_UNKNOWN ||
							t_res == ct.TYPE_NEVER || t_res == ct.TYPE_ANY)
					if ext_cap != ct.TYPE_NONE && (t_res == ct.TYPE_UNKNOWN || (t_res == ct.TYPE_ANY && t_raw != ct.TYPE_ANY) || t_hit_cutoff || (t_res == ct.TYPE_NEVER && t_hit_cycle && t_raw != ct.TYPE_NEVER) || t_res_failed) {
						t_res = ext_cap
						t_hit_cycle = false
					}
					if c.oom || (t_res_failed && ext_cap == ct.TYPE_NONE) {
						act.hit_depth_cutoff = true
						res = ct.TYPE_UNKNOWN
					} else if t_res == ct.TYPE_ERROR || t_res == ct.TYPE_ANY {
						res = t_res
					} else {
						cycle_before_f := act.hit_cycle
						f_res := _resolve_branch_base_constraint(c, f_raw, act, depth + 1)
						f_hit_cycle := act.hit_cycle && !cycle_before_f

						if f_res == ct.TYPE_ERROR || f_res == ct.TYPE_ANY {
							res = f_res
						} else {
							u, _ := ct.make_union2(&c.store, t_res, f_res)
							// Conservative fallback: if EVERY branch diverged on a cycle and produced nothing but `never`
							// (with no explicit `never` branch), return `unknown` to avoid false-positive `never`!
							if u == ct.TYPE_NEVER && (t_hit_cycle || f_hit_cycle) && t_raw != ct.TYPE_NEVER && f_raw != ct.TYPE_NEVER {
								res = ct.TYPE_UNKNOWN
							} else {
								res = u
							}
						}
					}
				}
			}
		}
	}

	c.eval_depth -= 1
	act.len -= 1

	// Memoize intermediate conditional node iff NO cycle escaped above `my_idx` and no depth cutoff fired!
	local_min_cycle := act.min_cycle_idx
	local_depth_cutoff := act.hit_depth_cutoff
	if local_min_cycle >= my_idx && !local_depth_cutoff &&
		_can_steady_cache(c, hits_before) && res != ct.TYPE_NONE && res != ct.TYPE_ERROR {
		_steady_type_map_put(&c.cond_base_constraint_memo, cond_id, res)
	}
	if local_min_cycle < saved_min_cycle {
		act.min_cycle_idx = local_min_cycle
	} else {
		act.min_cycle_idx = saved_min_cycle
	}
	act.hit_depth_cutoff = saved_depth_cutoff || local_depth_cutoff
	return res
}

// True iff `cur_data` is a simple non-recursive `Exclude`/`Extract` conditional
// (`T extends ConcreteU ? never : T` or `T extends ConcreteU ? T : never`, no `infer` params),
// safe to distribute over mixed unions containing concrete literal keys + `.Index` (`keyof ...`).
@(private = "file", require_results)
_is_simple_exclude_extract_conditional :: proc(
	c: ^Checker,
	cur_data: ct.Conditional_Data,
	cur_mapper: ct.Mapper_Id,
) -> bool {
	if len(cur_data.infer_params) > 0 || !cur_data.is_distributive {
		return false
	}
	inst_ext := instantiate_type(c, cur_data.extends_type, cur_mapper)
	if inst_ext == ct.TYPE_NONE || inst_ext == ct.TYPE_ERROR || _is_instantiable_type(c, inst_ext) {
		return false
	}
	true_is_never := cur_data.true_type == ct.TYPE_NEVER
	false_is_never := cur_data.false_type == ct.TYPE_NEVER
	if !true_is_never && cur_data.true_type == ct.TYPE_NONE {
		if t_ast, _, ok := _get_conditional_branch_ast(c, cur_data.decl, true); ok && t_ast != nil {
			_, true_is_never = _unwrap_paren_type_ast(t_ast).(^ast.Ts_Never_Keyword)
		}
	}
	if !false_is_never && cur_data.false_type == ct.TYPE_NONE {
		if f_ast, _, ok := _get_conditional_branch_ast(c, cur_data.decl, false); ok && f_ast != nil {
			_, false_is_never = _unwrap_paren_type_ast(f_ast).(^ast.Ts_Never_Keyword)
		}
	}
	if true_is_never && !false_is_never {
		data := cur_data
		return _is_cond_false_branch_check_type(c, &data, ct.TYPE_NONE)
	}
	if false_is_never && !true_is_never {
		if cur_data.true_type != ct.TYPE_NONE {
			return cur_data.true_type == cur_data.check_type
		}
		if cur_data.decl != binder.NODE_REF_NONE && c.pb != nil {
			if f := binder.get_file(c.pb, cur_data.decl.file); f != nil && int(cur_data.decl.node) < len(f.nodes) {
				if cn, is_cn := f.nodes[cur_data.decl.node].(^ast.Ts_Conditional_Type); is_cn && cn != nil {
					c_ref, c_ok := _unwrap_paren_type_ast(cn.check_type).(^ast.Ts_Type_Reference)
					t_ref, t_ok := _unwrap_paren_type_ast(cn.true_type).(^ast.Ts_Type_Reference)
					return c_ok && t_ok && c_ref != nil && t_ref != nil &&
						c_ref.qualified == nil && t_ref.qualified == nil &&
						c_ref.type_arguments == nil && t_ref.type_arguments == nil &&
						c_ref.ident.name == t_ref.ident.name && len(c_ref.ident.name) > 0
				}
			}
		}
	}
	return false
}

// Sound early definitely-false check for a concrete non-distributable `.Object` (or `.Intersection`
// of non-empty `.Object`s) in a distributive conditional (`ActorLogic<S> extends (...args: any[]) => any`
// -> `false` because `ActorLogic<S>` has 0 call signatures), strictly guarded against unresolved/empty
// objects, `any` base types, generic/`any` index signatures, and unreplaced anonymous-object type variables.
@(private = "file", require_results)
_is_definite_false_distributive_object :: proc(c: ^Checker, inst_check, inst_ext: ct.Type_Id) -> bool {
	if c.members_resolving_depth > 0 || len(c.pending_heritage_merges) > 0 {
		return false
	}
	oh := ct.store_header(&c.store, inst_check)
	if oh == nil {
		return false
	}
	if oh.kind == .Intersection {
		inter := ct.store_intersection(&c.store, inst_check)
		if inter == nil || len(inter.types) == 0 {
			return false
		}
		m_stack: [16]ct.Type_Id = ---
		members, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
		if len(members) != len(inter.types) {
			return false
		}
		defer if m_heap {
			delete(members, c.heap_alloc)
		}
		has_calls := false
		has_ctors := false
		for m in members {
			mh_in := ct.store_header(&c.store, m)
			if mh_in == nil || mh_in.kind != .Object || (.Members_Resolving in mh_in.object_flags) {
				return false
			}
			mem_obj := m
			if (.Reference in mh_in.object_flags) && (.Members_Resolved not_in mh_in.object_flags) {
				robj := ct.store_object(&c.store, m)
				if robj == nil || robj.target == ct.TYPE_NONE {
					return false
				}
				mem_obj = robj.target
			}
			ensure_object_members_resolved(c, mem_obj)
			mh := ct.store_header(&c.store, mem_obj)
			if mh == nil || (.Members_Resolved not_in mh.object_flags) || (.Members_Resolving in mh.object_flags) {
				return false
			}
			mobj := ct.store_object(&c.store, mem_obj)
			if mobj == nil {
				return false
			}
			props := ct.object_props(&c.store, mobj)
			calls := ct.object_call_sigs(&c.store, mobj)
			ctors := ct.object_construct_sigs(&c.store, mobj)
			idxs := ct.object_index_infos(&c.store, mobj)
			if len(props) == 0 && len(calls) == 0 && len(ctors) == 0 && len(idxs) == 0 {
				return false
			}
			for b in ct.object_base_types(&c.store, mobj) {
				if b == ct.TYPE_ANY || b == ct.TYPE_ERROR || ct.store_kind(&c.store, b) == .Type_Parameter {
					return false
				}
			}
			for ii in idxs {
				if ii.value_type == ct.TYPE_ANY || could_contain_type_variables(c, ii.key_type) || could_contain_type_variables(c, ii.value_type) {
					return false
				}
			}
			if len(calls) > 0 {
				has_calls = true
			}
			if len(ctors) > 0 {
				has_ctors = true
			}
		}
		return _target_requires_missing_signatures(c, inst_ext, has_calls, has_ctors)
	}
	if oh.kind != .Object || (.Members_Resolving in oh.object_flags) {
		return false
	}
	is_ref := .Reference in oh.object_flags
	mem_obj := inst_check
	if is_ref && (.Members_Resolved not_in oh.object_flags) {
		robj := ct.store_object(&c.store, inst_check)
		if robj == nil || robj.target == ct.TYPE_NONE {
			return false
		}
		mem_obj = robj.target
	}
	ensure_object_members_resolved(c, mem_obj)
	mh := ct.store_header(&c.store, mem_obj)
	if mh == nil || (.Members_Resolved not_in mh.object_flags) || (.Members_Resolving in mh.object_flags) {
		return false
	}
	mobj := ct.store_object(&c.store, mem_obj)
	if mobj == nil {
		return false
	}
	props := ct.object_props(&c.store, mobj)
	calls := ct.object_call_sigs(&c.store, mobj)
	ctors := ct.object_construct_sigs(&c.store, mobj)
	idxs := ct.object_index_infos(&c.store, mobj)
	if len(props) == 0 && len(calls) == 0 && len(ctors) == 0 && len(idxs) == 0 {
		return false
	}
	for b in ct.object_base_types(&c.store, mobj) {
		if b == ct.TYPE_ANY || b == ct.TYPE_ERROR || ct.store_kind(&c.store, b) == .Type_Parameter {
			return false
		}
	}
	for ii in idxs {
		if ii.value_type == ct.TYPE_ANY || could_contain_type_variables(c, ii.key_type) || could_contain_type_variables(c, ii.value_type) {
			return false
		}
	}

	// Fast O(1) structural impossibility for both `.Reference` and anonymous `.Object`:
	// an object with 0 call signatures (or 0 construct signatures) can NEVER satisfy a
	// callable (or constructable) target under any instantiation of free type parameters!
	if _target_requires_missing_signatures(c, inst_ext, len(calls) > 0, len(ctors) > 0) {
		return true
	}

	// P3-H: Structural definite-false for anonymous `.Object` (e.g.
	// `{ status: 'yield'; value: TYield } extends { status: 'return' }`): check concrete
	// non-generic required properties on `inst_ext` (and union members of `inst_ext`).
	if !is_ref {
		return _anon_object_definite_false_against_target(c, inst_check, inst_ext, len(idxs) > 0)
	}
	perm_check := _get_permissive_instantiation(c, inst_check, 0)
	perm_ext := _get_permissive_instantiation(c, inst_ext, 0)
	if could_contain_type_variables(c, perm_check) || could_contain_type_variables(c, perm_ext) {
		return false
	}
	return !_is_assignable_in_conditional(c, perm_check, perm_ext)
}

@(private = "file", require_results)
_anon_object_definite_false_against_target :: proc(
	c: ^Checker,
	src_obj, target: ct.Type_Id,
	src_has_idx: bool,
	depth: int = 0,
) -> bool {
	if target == ct.TYPE_NONE || depth >= 8 {
		return false
	}
	tk := ct.store_kind(&c.store, target)
	if tk == .Union {
		u := ct.store_union(&c.store, target)
		if u == nil || len(u.types) == 0 {
			return false
		}
		m_stack: [16]ct.Type_Id = ---
		members, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
		if len(members) != len(u.types) {
			return false
		}
		defer if m_heap {
			delete(members, c.heap_alloc)
		}
		for m in members {
			if !_is_strictly_non_object_type(c, m) &&
				!_anon_object_definite_false_against_target(c, src_obj, m, src_has_idx, depth + 1) {
				return false
			}
		}
		return true
	}
	if tk != .Object {
		return false
	}
	th := ct.store_header(&c.store, target)
	if th == nil || (.Members_Resolving in th.object_flags) {
		return false
	}
	t_mem := target
	if (.Reference in th.object_flags) && (.Members_Resolved not_in th.object_flags) {
		if _is_instantiable_type(c, target) {
			if tobj := ct.store_object(&c.store, target); tobj != nil && tobj.target != ct.TYPE_NONE {
				t_mem = tobj.target
			}
		} else {
			ensure_object_members_resolved(c, target)
		}
	} else {
		ensure_object_members_resolved(c, t_mem)
	}
	tmh := ct.store_header(&c.store, t_mem)
	if tmh == nil || (.Members_Resolved not_in tmh.object_flags) || (.Members_Resolving in tmh.object_flags) {
		return false
	}
	tobj := ct.store_object(&c.store, t_mem)
	if tobj == nil {
		return false
	}
	t_prop_count := len(ct.object_props(&c.store, tobj))
	for i in 0 ..< t_prop_count {
		tp := ct.object_props(&c.store, ct.store_object(&c.store, t_mem))[i]
		if (.Optional in tp.flags) || (.Private in tp.flags) || (.Protected in tp.flags) {
			continue
		}
		if tp.type_id == ct.TYPE_NONE || tp.type_id == ct.TYPE_ANY || tp.type_id == ct.TYPE_UNKNOWN ||
			tp.type_id == ct.TYPE_ERROR || tp.type_id == ct.TYPE_WILDCARD ||
			could_contain_type_variables(c, tp.type_id) {
			continue
		}
		sp, found := get_property_of_type(c, src_obj, tp.name)
		if !found {
			if !src_has_idx {
				return true
			}
			continue
		}
		if .Optional in sp.flags {
			return true
		}
		if sp.type_id != ct.TYPE_NONE && sp.type_id != ct.TYPE_ANY && sp.type_id != ct.TYPE_ERROR &&
			sp.type_id != ct.TYPE_WILDCARD && !could_contain_type_variables(c, sp.type_id) {
			if !is_type_assignable_to(c, sp.type_id, tp.type_id) {
				return true
			}
		}
	}
	return false
}

@(private = "file", require_results)
_target_requires_missing_signatures :: proc(c: ^Checker, target: ct.Type_Id, has_calls, has_ctors: bool) -> bool {
	if target == ct.TYPE_NONE {
		return false
	}
	tk := ct.store_kind(&c.store, target)
	if tk == .Object {
		th := ct.store_header(&c.store, target)
		if th == nil || (.Members_Resolving in th.object_flags) {
			return false
		}
		t_mem := target
		if (.Reference in th.object_flags) && (.Members_Resolved not_in th.object_flags) {
			if tobj := ct.store_object(&c.store, target); tobj != nil && tobj.target != ct.TYPE_NONE {
				t_mem = tobj.target
			}
		}
		ensure_object_members_resolved(c, t_mem)
		tmh := ct.store_header(&c.store, t_mem)
		if tmh == nil || (.Members_Resolved not_in tmh.object_flags) || (.Members_Resolving in tmh.object_flags) {
			return false
		}
		tobj := ct.store_object(&c.store, t_mem)
		if tobj == nil {
			return false
		}
		if !has_calls && len(ct.object_call_sigs(&c.store, tobj)) > 0 {
			return true
		}
		if !has_ctors && len(ct.object_construct_sigs(&c.store, tobj)) > 0 {
			return true
		}
		return false
	}
	if tk == .Union {
		if u := ct.store_union(&c.store, target); u != nil && len(u.types) > 0 {
			m_stack: [16]ct.Type_Id = ---
			members, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
			if len(members) != len(u.types) {
				return false
			}
			defer if m_heap {
				delete(members, c.heap_alloc)
			}
			for m in members {
				if !_is_strictly_non_object_type(c, m) && !_target_requires_missing_signatures(c, m, has_calls, has_ctors) {
					return false
				}
			}
			return true
		}
	}
	return false
}

// D4b: Evaluate an `infer`-bearing conditional whose `inst_check` is a deferred `.Indexed_Access`
// (e.g. `this['prepare']`) against `base_ia_check = get_base_constraint_type(c, inst_check)`.
// Returns `(true_branch_result, true)` strictly when `base_ia_check` matches `extends_type`!
@(private = "file", require_results)
_eval_indexed_access_infer_base_constraint :: proc(
	c: ^Checker,
	data: ct.Conditional_Data,
	base_ia_check: ct.Type_Id,
) -> (ct.Type_Id, bool) {
	if len(data.infer_params) == 0 || c.eval_depth >= MAX_EVAL_DEPTH {
		return ct.TYPE_NONE, false
	}
	inf_stack: [8]ct.Type_Id = ---
	inf_params, inf_heap := _stack_or_heap_copy(data.infer_params, inf_stack[:], c.heap_alloc)
	if len(inf_params) != len(data.infer_params) {
		return ct.TYPE_NONE, false
	}
	defer if inf_heap {
		delete(inf_params, c.heap_alloc)
	}

	pattern_mapper := data.mapper
	if pattern_mapper != ct.MAPPER_ID_NONE {
		id_inf_m, _ := ct.make_shadow_array_mapper(&c.store, inf_params, inf_params)
		pattern_mapper, _ = ct.merge_mappers(&c.store, id_inf_m, data.mapper)
	}
	inst_ext_pattern := instantiate_type(c, data.extends_type, pattern_mapper)
	if inst_ext_pattern == ct.TYPE_NONE || inst_ext_pattern == ct.TYPE_ERROR {
		return ct.TYPE_NONE, false
	}
	if _ext_has_direct_bare_infer_in_intersection(c, inst_ext_pattern, inf_params) {
		return ct.TYPE_NONE, false
	}

	slots_stack: [8]_Infer_Slot
	slots: []_Infer_Slot
	slots_heap := false
	if len(inf_params) <= len(slots_stack) {
		slots = slots_stack[:len(inf_params)]
	} else if s_buf, s_err := make([]_Infer_Slot, len(inf_params), c.heap_alloc); s_err == nil {
		slots = s_buf
		slots_heap = true
	} else {
		return ct.TYPE_NONE, false
	}
	defer if slots_heap {
		delete(slots, c.heap_alloc)
	}

	if !_match_infer_pattern(c, base_ia_check, inst_ext_pattern, inf_params, slots, 0, false) {
		return ct.TYPE_NONE, false
	}

	vals_stack: [8]ct.Type_Id = ---
	inferred_vals, vals_heap := _stack_or_heap_alloc(ct.Type_Id, vals_stack[:], len(inf_params), c.heap_alloc)
	if len(inferred_vals) != len(inf_params) {
		return ct.TYPE_NONE, false
	}
	defer if vals_heap {
		delete(inferred_vals, c.heap_alloc)
	}

	for slot, idx in slots {
		if slot.covariant != ct.TYPE_NONE {
			inferred_vals[idx] = slot.covariant
		} else if slot.contravariant != ct.TYPE_NONE {
			inferred_vals[idx] = slot.contravariant
		} else {
			default_t := ct.TYPE_UNKNOWN
			if raw_con := get_type_param_constraint(c, inf_params[idx]); raw_con != ct.TYPE_NONE {
				inst_con := instantiate_type(c, raw_con, data.mapper)
				if inst_con != ct.TYPE_NONE && inst_con != ct.TYPE_ERROR && inst_con != inf_params[idx] {
					default_t = inst_con
				}
			}
			inferred_vals[idx] = default_t
		}
	}
	_fill_implied_target_constraints(c, inst_ext_pattern, inf_params, slots, inferred_vals)

	inf_mapper: ct.Mapper_Id
	merged_m: ct.Mapper_Id
	if data.mapper != ct.MAPPER_ID_NONE {
		inf_mapper, _ = ct.make_shadow_array_mapper(&c.store, inf_params, inferred_vals)
		merged_m, _ = ct.merge_mappers(&c.store, inf_mapper, data.mapper)
	} else {
		inf_mapper, _ = ct.make_array_mapper(&c.store, inf_params, inferred_vals)
		merged_m = inf_mapper
	}

	for ip, idx in inf_params {
		if tp := ct.store_type_param(&c.store, ip); tp != nil && tp.constraint != ct.TYPE_NONE {
			inst_con := instantiate_type(c, tp.constraint, merged_m)
			if !is_type_assignable_to(c, inferred_vals[idx], inst_con) {
				return ct.TYPE_NONE, false
			}
		}
	}
	concrete_ext := instantiate_type(c, inst_ext_pattern, inf_mapper)
	if !_is_assignable_in_conditional(c, base_ia_check, concrete_ext) {
		return ct.TYPE_NONE, false
	}
	saved_diags := c.diags
	c.diags = nil
	res := _resolve_conditional_branch(c, data, merged_m, true, true)
	c.diags = saved_diags
	if res == ct.TYPE_NONE || res == ct.TYPE_ERROR {
		return ct.TYPE_NONE, false
	}
	return res, true
}

// D10: In `get_conditional_base_constraint`, when `check_type` is a distributive naked type
// parameter `P` whose base constraint is a union `U1 | U2` and `extends_type` covers `U2`
// (e.g. `undefined`), instantiate the false branch with `P -> exclude(constraint(P), extends_type)`!
@(private = "file", require_results)
_get_conditional_narrowed_false_type :: proc(
	c: ^Checker,
	cond_id: ct.Type_Id,
	data: ct.Conditional_Data,
	inst_check: ct.Type_Id,
) -> ct.Type_Id {
	ck := ct.store_kind(&c.store, inst_check)
	if data.is_distributive && len(data.infer_params) == 0 && (ck == .Type_Parameter || ck == .Substitution) {
		con_p := get_base_constraint_type(c, inst_check)
		if ct.store_kind(&c.store, con_p) == .Union {
			inst_ext := instantiate_type(c, data.extends_type, data.mapper)
			if inst_ext != ct.TYPE_NONE && inst_ext != ct.TYPE_ERROR &&
				inst_ext != ct.TYPE_ANY && inst_ext != ct.TYPE_UNKNOWN &&
				!_is_instantiable_type(c, inst_ext) {
				if u := ct.store_union(&c.store, con_p); u != nil && len(u.types) > 1 {
					m_stack: [16]ct.Type_Id = ---
					members, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
					if len(members) == len(u.types) {
						defer if m_heap {
							delete(members, c.heap_alloc)
						}
						k_stack: [16]ct.Type_Id = ---
						kept, k_heap := _stack_or_heap_alloc(ct.Type_Id, k_stack[:], len(members), c.heap_alloc)
						if len(kept) == len(members) {
							defer if k_heap {
								delete(kept, c.heap_alloc)
							}
							kept_len := 0
							for m in members {
								if !is_type_assignable_to(c, m, inst_ext) {
									kept[kept_len] = m
									kept_len += 1
								}
							}
							if kept_len > 0 && kept_len < len(members) {
								if excluded_con, err := ct.make_union(&c.store, kept[:kept_len]); err == nil &&
									excluded_con != ct.TYPE_NONE && excluded_con != ct.TYPE_NEVER {
									false_mapper := data.mapper
									check_tp := _unwrap_algebra_wrapper(c, data.check_type)
									inst_check_tp := _unwrap_algebra_wrapper(c, inst_check)
									if false_mapper != ct.MAPPER_ID_NONE {
										sm, _ := ct.make_shadow_simple_mapper(&c.store, check_tp, excluded_con)
										false_mapper, _ = ct.merge_mappers(&c.store, sm, false_mapper)
										if inst_check_tp != check_tp && ct.store_kind(&c.store, inst_check_tp) == .Type_Parameter {
											sm2, _ := ct.make_shadow_simple_mapper(&c.store, inst_check_tp, excluded_con)
											false_mapper, _ = ct.merge_mappers(&c.store, sm2, false_mapper)
										}
									} else {
										false_mapper, _ = ct.make_simple_mapper(&c.store, check_tp, excluded_con)
									}
									saved_diags := c.diags
									c.diags = nil
									narrowed_f := _resolve_conditional_branch(c, data, false_mapper, false, true)
									c.diags = saved_diags
									if narrowed_f != ct.TYPE_NONE && narrowed_f != ct.TYPE_ERROR {
										return narrowed_f
									}
								}
							}
						}
					}
				}
			}
		}
	}
	return get_conditional_false_type(c, cond_id)
}

@(private = "package", require_results)
_is_array_or_tuple_like :: proc(c: ^Checker, id: ct.Type_Id) -> (is_arr_or_tup: bool, is_ro: bool) {
	if id == ct.TYPE_NONE {
		return false, false
	}
	if _, ro, is_arr := get_array_element_type(c, id); is_arr {
		return true, ro
	}
	k := ct.store_kind(&c.store, id)
	if k == .Tuple {
		tup := ct.store_tuple(&c.store, id)
		return true, tup != nil && tup.is_readonly
	}
	if k == .Union {
		u := ct.store_union(&c.store, id)
		if u == nil || len(u.types) == 0 {
			return false, false
		}
		any_ro := false
		saw_non_never := false
		for m in u.types {
			if m == ct.TYPE_NEVER {
				continue
			}
			saw_non_never = true
			if _, m_ro, m_arr := get_array_element_type(c, m); m_arr {
				any_ro = any_ro || m_ro
			} else if ct.store_kind(&c.store, m) == .Tuple {
				mt := ct.store_tuple(&c.store, m)
				any_ro = any_ro || (mt != nil && mt.is_readonly)
			} else {
				return false, false
			}
		}
		return saw_non_never, any_ro
	}
	return false, false
}

@(private = "file", require_results)
_resolve_branch_base_constraint :: proc(
	c: ^Checker,
	id: ct.Type_Id,
	act: ^_Cond_Base_Active,
	depth: int,
) -> ct.Type_Id {
	if id == ct.TYPE_NONE {
		return id
	}
	if depth >= _COND_BASE_MAX_DEPTH {
		act.hit_depth_cutoff = true
		return id
	}
	#partial switch ct.store_kind(&c.store, id) {
	case .Type_Parameter:
		if con := get_type_param_constraint(c, id); con != ct.TYPE_NONE && con != id {
			return _resolve_branch_base_constraint(c, con, act, depth + 1)
		}
		return ct.TYPE_UNKNOWN
	case .Index:
		// P3-I: Preserve `keyof MappedWithAs` (`Index(Mapped)`) instead of eagerly over-widening
		// it to `keyof Source` (which breaks `Pick<WithoutIndexSignature<T>, FilterKeys<WithoutIndexSignature<T>>>`);
		// downstream targets expecting `keyof Source` still widen via `get_base_constraint_type(.Index)`.
		return id
	case .Substitution:
		if sub := ct.store_substitution(&c.store, id); sub != nil {
			base_c := _resolve_branch_base_constraint(c, sub.base_type, act, depth + 1)
			if !sub.is_no_infer && sub.constraint != ct.TYPE_NONE && sub.constraint != ct.TYPE_UNKNOWN && sub.constraint != id {
				con_c := _resolve_branch_base_constraint(c, sub.constraint, act, depth + 1)
				if base_c == ct.TYPE_NONE || base_c == ct.TYPE_UNKNOWN ||
					(base_c == ct.TYPE_ANY && con_c != ct.TYPE_NONE && con_c != ct.TYPE_UNKNOWN && con_c != ct.TYPE_ANY) ||
					(base_c == sub.base_type && ct.store_kind(&c.store, sub.base_type) == .Type_Parameter) {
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
	case .Conditional:
		// Do not double-increment `depth` (`_get_conditional_base_constraint_rec` already received `depth + 1`).
		return _get_conditional_base_constraint_rec(c, id, act, depth)
	case .Indexed_Access:
		if base_ia := get_indexed_access_base_constraint(c, id, 0, act); base_ia != id && base_ia != ct.TYPE_NONE {
			return _resolve_branch_base_constraint(c, base_ia, act, depth + 1)
		}
	case .Template_Literal:
		if base_tpl := get_template_literal_base_constraint(c, id, act); base_tpl != id && base_tpl != ct.TYPE_NONE {
			return base_tpl
		}
	case .String_Mapping:
		if base_sm := get_string_mapping_base_constraint(c, id); base_sm != id && base_sm != ct.TYPE_NONE {
			return base_sm
		}
	case .Tuple:
		if tup := ct.store_tuple(&c.store, id); tup != nil && len(tup.elem_types) > 0 {
			e_stack: [8]ct.Type_Id = ---
			f_stack: [8]ct.Tuple_Elem_Flags = ---
			elems, e_heap := _stack_or_heap_copy(tup.elem_types, e_stack[:], c.heap_alloc)
			flags, f_heap := _stack_or_heap_copy(tup.elem_flags, f_stack[:], c.heap_alloc)
			names_stack: [8]str.Atom = ---
			names: []str.Atom
			names_heap := false
			if len(tup.elem_names) > 0 {
				names, names_heap = _stack_or_heap_copy(tup.elem_names, names_stack[:], c.heap_alloc)
			}
			defer {
				if e_heap {
					delete(elems, c.heap_alloc)
				}
				if f_heap {
					delete(flags, c.heap_alloc)
				}
				if names_heap {
					delete(names, c.heap_alloc)
				}
			}
			if len(elems) == len(tup.elem_types) && len(flags) == len(tup.elem_flags) {
				is_ro := tup.is_readonly
				changed := false
				for el, i in elems {
					// Preserve non-variadic plain Type_Parameter elements so `[U] <: [U]` still passes
					// while `relater` resolves `U`'s constraint when checking `[U] <: [Constraint]`!
					if (.Variadic not_in flags[i]) && ct.store_kind(&c.store, el) == .Type_Parameter {
						continue
					}
					bel := _resolve_branch_base_constraint(c, el, act, depth + 1)
					if bel != el && bel != ct.TYPE_NONE {
						elems[i] = bel
						changed = true
					}
				}
				if changed {
					return eval_tuple_type(c, elems, flags, names, is_ro)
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
					bm := _resolve_branch_base_constraint(c, m, act, depth + 1)
					if bm != m && bm != ct.TYPE_NONE {
						members[i] = bm
						changed = true
					}
				}
				if changed {
					res, _ := ct.make_intersection(&c.store, members)
					return res
				}
			}
		}
	case .Mapped:
		if resolved := eval_mapped_type(c, id); resolved != id && resolved != ct.TYPE_NONE {
			return _resolve_branch_base_constraint(c, resolved, act, depth + 1)
		}
		if md := ct.store_mapped(&c.store, id); md != nil && md.name_type == ct.TYPE_NONE {
			data := md^
			if idx_t := ct.store_index_type(&c.store, data.constraint_type); idx_t != nil {
				raw_src := _unwrap_algebra_wrapper(c, _mapped_resolve_index_target(c, data, idx_t.target))
				base_src := _resolve_branch_base_constraint(c, raw_src, act, depth + 1)
				if is_arr_or_tup, src_ro := _is_array_or_tuple_like(c, base_src); is_arr_or_tup {
					key_m, _ := ct.make_simple_mapper(&c.store, data.type_param, ct.TYPE_NUMBER)
					if data.mapper != ct.MAPPER_ID_NONE {
						key_m, _ = ct.merge_mappers(&c.store, key_m, data.mapper)
					}
					elem := instantiate_type(c, data.template_type, key_m)
					if elem != ct.TYPE_NONE {
						if reduced_el := _resolve_branch_base_constraint(c, elem, act, depth + 1); reduced_el != ct.TYPE_NONE {
							elem = reduced_el
						}
					}
					switch data.optional_mod {
					case .None:
					case .Add:
						if c.opts.strict_null_checks {
							elem, _ = ct.make_union2(&c.store, elem, ct.TYPE_UNDEFINED)
						}
					case .Remove:
					}
					new_ro := src_ro
					switch data.readonly_mod {
					case .None:
					case .Add:
						new_ro = true
					case .Remove:
						new_ro = false
					}
					return make_array_type(c, elem, new_ro)
				}
			}
		}
		if base_m := get_mapped_base_constraint(c, id); base_m != id && base_m != ct.TYPE_NONE && base_m != ct.TYPE_ERROR {
			if ct.store_kind(&c.store, base_m) != .Mapped {
				return _resolve_branch_base_constraint(c, base_m, act, depth + 1)
			}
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
					bm := _resolve_branch_base_constraint(c, m, act, depth + 1)
					if bm != m && bm != ct.TYPE_NONE {
						members[i] = bm
						changed = true
					}
				}
				if changed {
					res, _ := ct.make_union(&c.store, members)
					return res
				}
			}
		}
	}
	return id
}

// Permissive instantiation for deferred conditionals: replaces every free Type_Parameter
// with `TYPE_WILDCARD` (which matches anything), allowing early detection of definitely-false branches.
@(private = "file", require_results)
_get_permissive_instantiation :: proc(c: ^Checker, id: ct.Type_Id, depth: int) -> ct.Type_Id {
	if depth >= 16 || id == ct.TYPE_NONE {
		return id
	}
	if !could_contain_type_variables(c, id) {
		return id
	}
	h := ct.store_header(&c.store, id)
	if h == nil {
		return id
	}
	#partial switch h.kind {
	case .Intrinsic, .Literal, .Unique_Symbol:
		return id
	case .Type_Parameter:
		return ct.TYPE_WILDCARD
	case .Substitution:
		if sub := ct.store_substitution(&c.store, id); sub != nil {
			return _get_permissive_instantiation(c, sub.base_type, depth + 1)
		}
		return ct.TYPE_WILDCARD
	case .Union:
		if u := ct.store_union(&c.store, id); u != nil && len(u.types) > 0 {
			p_stack: [16]ct.Type_Id = ---
			parts, p_heap := _stack_or_heap_copy(u.types, p_stack[:], c.heap_alloc)
			if len(parts) != len(u.types) {
				return ct.TYPE_WILDCARD
			}
			defer if p_heap {
				delete(parts, c.heap_alloc)
			}
			changed := false
			for m, i in parts {
				pm := _get_permissive_instantiation(c, m, depth + 1)
				if pm != m {
					changed = true
				}
				parts[i] = pm
			}
			if !changed {
				return id
			}
			res, _ := ct.make_union(&c.store, parts)
			return res
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, id); inter != nil && len(inter.types) > 0 {
			p_stack: [16]ct.Type_Id = ---
			parts, p_heap := _stack_or_heap_copy(inter.types, p_stack[:], c.heap_alloc)
			if len(parts) != len(inter.types) {
				return ct.TYPE_WILDCARD
			}
			defer if p_heap {
				delete(parts, c.heap_alloc)
			}
			changed := false
			for m, i in parts {
				pm := _get_permissive_instantiation(c, m, depth + 1)
				if pm != m {
					changed = true
				}
				parts[i] = pm
			}
			if !changed {
				return id
			}
			res, _ := ct.make_intersection(&c.store, parts)
			return res
		}
	case .Tuple:
		if tup := ct.store_tuple(&c.store, id); tup != nil && len(tup.elem_types) > 0 {
			e_stack: [8]ct.Type_Id = ---
			f_stack: [8]ct.Tuple_Elem_Flags = ---
			elems, e_heap := _stack_or_heap_copy(tup.elem_types, e_stack[:], c.heap_alloc)
			flags, f_heap := _stack_or_heap_copy(tup.elem_flags, f_stack[:], c.heap_alloc)
			if len(elems) != len(tup.elem_types) || len(flags) != len(tup.elem_flags) {
				if e_heap {
					delete(elems, c.heap_alloc)
				}
				if f_heap {
					delete(flags, c.heap_alloc)
				}
				return ct.TYPE_WILDCARD
			}
			defer {
				if e_heap {
					delete(elems, c.heap_alloc)
				}
				if f_heap {
					delete(flags, c.heap_alloc)
				}
			}
			is_ro := tup.is_readonly
			changed := false
			for el, i in elems {
				pel := _get_permissive_instantiation(c, el, depth + 1)
				if pel != el {
					changed = true
				}
				elems[i] = pel
			}
			if !changed {
				return id
			}
			return eval_tuple_type(c, elems, flags, nil, is_ro)
		}
	case .Object:
		if (.Reference in h.object_flags) {
			if obj := ct.store_object(&c.store, id); obj != nil && obj.target != ct.TYPE_NONE {
				obj_args := ct.object_type_args(&c.store, obj)
				if len(obj_args) > 0 {
					target := obj.target
					a_stack: [8]ct.Type_Id = ---
					args, a_heap := _stack_or_heap_copy(obj_args, a_stack[:], c.heap_alloc)
					if len(args) != len(obj_args) {
						return ct.TYPE_WILDCARD
					}
					defer if a_heap {
						delete(args, c.heap_alloc)
					}
					changed := false
					for a, i in args {
						pa := _get_permissive_instantiation(c, a, depth + 1)
						if pa != a {
							changed = true
						}
						args[i] = pa
					}
					if !changed {
						return id
					}
					res, _ := ct.make_type_reference(&c.store, target, args)
					return res
				}
			}
		} else if (.Anonymous in h.object_flags) && _is_instantiable_type(c, id) {
			return ct.TYPE_WILDCARD
		}
	case .Index, .Indexed_Access, .Conditional, .Mapped, .Template_Literal, .String_Mapping:
		return ct.TYPE_WILDCARD
	}
	return id
}

@(private = "file", require_results)
_type_contains_any :: proc(c: ^Checker, id: ct.Type_Id, depth: int, resolve_anon_objs: bool = false) -> bool {
	if depth >= 8 || id == ct.TYPE_NONE {
		return false
	}
	h := ct.store_header(&c.store, id)
	if h == nil {
		return false
	}
	if .Any in h.flags {
		return true
	}
	#partial switch h.kind {
	case .Union:
		if u := ct.store_union(&c.store, id); u != nil {
			for m in u.types {
				if _type_contains_any(c, m, depth + 1, resolve_anon_objs) {
					return true
				}
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, id); inter != nil {
			for m in inter.types {
				if _type_contains_any(c, m, depth + 1, resolve_anon_objs) {
					return true
				}
			}
		}
	case .Tuple:
		if tup := ct.store_tuple(&c.store, id); tup != nil {
			for el in tup.elem_types {
				if _type_contains_any(c, el, depth + 1, resolve_anon_objs) {
					return true
				}
			}
		}
	case .Mapped:
		if md := ct.store_mapped(&c.store, id); md != nil {
			if md.resolved_object != ct.TYPE_NONE {
				return _type_contains_any(c, md.resolved_object, depth + 1, resolve_anon_objs)
			}
			if _type_contains_any(c, md.template_type, depth + 1, resolve_anon_objs) {
				return true
			}
		}
	case .Object:
		if resolve_anon_objs && (.Anonymous in h.object_flags) && (.Members_Resolved not_in h.object_flags) && (.Members_Resolving not_in h.object_flags) {
			saved_diags := c.diags
			c.diags = nil
			ensure_object_members_resolved(c, id)
			c.diags = saved_diags
			h = ct.store_header(&c.store, id)
			if h == nil {
				return false
			}
		}
		if obj := ct.store_object(&c.store, id); obj != nil {
			for a in ct.object_type_args(&c.store, obj) {
				if _type_contains_any(c, a, depth + 1, resolve_anon_objs) {
					return true
				}
			}
			if .Members_Resolved in h.object_flags {
				for ii in ct.object_index_infos(&c.store, obj) {
					if _type_contains_any(c, ii.value_type, depth + 1, resolve_anon_objs) {
						return true
					}
				}
				for p in ct.object_props(&c.store, obj) {
					if _type_contains_any(c, p.type_id, depth + 1, resolve_anon_objs) {
						return true
					}
				}
			}
		}
	}
	return false
}

// Restrictive instantiation for deferred conditionals: replaces unconstrained or any-constrained
// Type_Parameters (and instantiable algebra nodes like `T[k]`) with `unknown`, while substituting
// concrete non-`any` constraints, allowing sound early detection of definitely-true non-distributive
// branches (e.g. `[T] extends [unknown]`, `T[] extends readonly unknown[]`) without prematurely
// folding `T[k] extends X` when `T extends Record<string, any>`!
@(private = "file", require_results)
_get_restrictive_instantiation :: proc(c: ^Checker, id: ct.Type_Id, depth: int) -> ct.Type_Id {
	if depth >= 16 || id == ct.TYPE_NONE {
		return id
	}
	if !could_contain_type_variables(c, id) {
		return id
	}
	h := ct.store_header(&c.store, id)
	if h == nil {
		return id
	}
	#partial switch h.kind {
	case .Intrinsic, .Literal, .Unique_Symbol:
		return id
	case .Conditional, .Mapped:
		return ct.TYPE_UNKNOWN
	case .Type_Parameter:
		con := get_type_param_constraint(c, id)
		if con != ct.TYPE_NONE && con != id {
			// Avoid collapsing `T extends { x: any }` / `T extends Record<string, any>` prematurely:
			// if constraint contains `any` or is a deferred conditional/mapped type, substitute `unknown`!
			ck := ct.store_kind(&c.store, con)
			if ck == .Conditional || ck == .Mapped || _type_contains_any(c, con, 0, true) {
				return ct.TYPE_UNKNOWN
			}
			return _get_restrictive_instantiation(c, con, depth + 1)
		}
		return id
	case .Indexed_Access:
		if base_con := get_base_constraint_type(c, id); base_con != ct.TYPE_NONE &&
			(base_con == ct.TYPE_ANY || _type_contains_any(c, base_con, 0)) {
			return ct.TYPE_UNKNOWN
		}
		return id
	case .Union:
		if u := ct.store_union(&c.store, id); u != nil && len(u.types) > 0 {
			for m in u.types {
				if _get_restrictive_instantiation(c, m, depth + 1) == ct.TYPE_UNKNOWN {
					return ct.TYPE_UNKNOWN
				}
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, id); inter != nil && len(inter.types) > 0 {
			m_stack: [8]ct.Type_Id = ---
			kept, k_heap := _stack_or_heap_alloc(ct.Type_Id, m_stack[:], len(inter.types), c.heap_alloc)
			if len(kept) == len(inter.types) {
				defer if k_heap {
					delete(kept, c.heap_alloc)
				}
				n := 0
				changed := false
				for m in inter.types {
					rm := _get_restrictive_instantiation(c, m, depth + 1)
					if rm != m {
						changed = true
					}
					if rm == ct.TYPE_UNKNOWN {
						changed = true
						continue
					}
					kept[n] = rm
					n += 1
				}
				if n == 0 {
					return ct.TYPE_UNKNOWN
				}
				if !changed {
					return id
				}
				res, _ := ct.make_intersection(&c.store, kept[:n])
				return res
			}
		}
	case .Tuple:
		if tup := ct.store_tuple(&c.store, id); tup != nil && len(tup.elem_types) > 0 {
			e_stack: [8]ct.Type_Id = ---
			f_stack: [8]ct.Tuple_Elem_Flags = ---
			elems, e_heap := _stack_or_heap_copy(tup.elem_types, e_stack[:], c.heap_alloc)
			flags, f_heap := _stack_or_heap_copy(tup.elem_flags, f_stack[:], c.heap_alloc)
			defer {
				if e_heap {
					delete(elems, c.heap_alloc)
				}
				if f_heap {
					delete(flags, c.heap_alloc)
				}
			}
			if len(elems) != len(tup.elem_types) || len(flags) != len(tup.elem_flags) {
				return id
			}
			is_ro := tup.is_readonly
			changed := false
			for el, i in elems {
				rel := _get_restrictive_instantiation(c, el, depth + 1)
				if rel != el {
					changed = true
				}
				elems[i] = rel
			}
			if !changed {
				return id
			}
			return eval_tuple_type(c, elems, flags, nil, is_ro)
		}
	case .Object:
		if (.Reference in h.object_flags) {
			if obj := ct.store_object(&c.store, id); obj != nil && obj.target != ct.TYPE_NONE {
				obj_args := ct.object_type_args(&c.store, obj)
				if len(obj_args) > 0 {
					target := obj.target
					a_stack: [8]ct.Type_Id = ---
					args, a_heap := _stack_or_heap_copy(obj_args, a_stack[:], c.heap_alloc)
					defer if a_heap {
						delete(args, c.heap_alloc)
					}
					if len(args) != len(obj_args) {
						return id
					}
					changed := false
					for a, i in args {
						ra := _get_restrictive_instantiation(c, a, depth + 1)
						if ra != a {
							changed = true
						}
						args[i] = ra
					}
					if !changed {
						return id
					}
					res, _ := ct.make_type_reference(&c.store, target, args)
					return res
				}
			}
		}
	}
	return id
}

// =============================================================================
// Pool P2: Conditional `infer` Implied Target Constraints + Overloaded Callables
// =============================================================================

@(private = "file", require_results)
_finalize_and_check_infer_match :: proc(
	c: ^Checker,
	inst_check, inst_ext_pattern: ct.Type_Id,
	cur_mapper: ct.Mapper_Id,
	inf_params: []ct.Type_Id,
	slots: []_Infer_Slot,
	inferred_vals: []ct.Type_Id,
) -> (ct.Mapper_Id, bool) {
	// Finalize each infer param: covariant candidates unioned, contravariant candidates intersected;
	// uninferred params default to their explicit `infer U extends C` constraint, then implied
	// enclosing generic `Type_Reference` parameter constraint, then `unknown`.
	has_uninferred_unknown := false
	for slot, idx in slots {
		if slot.covariant != ct.TYPE_NONE {
			inferred_vals[idx] = slot.covariant
		} else if slot.contravariant != ct.TYPE_NONE {
			inferred_vals[idx] = slot.contravariant
		} else {
			default_t := ct.TYPE_UNKNOWN
			if raw_con := get_type_param_constraint(c, inf_params[idx]); raw_con != ct.TYPE_NONE {
				inst_con := instantiate_type(c, raw_con, cur_mapper)
				if inst_con != ct.TYPE_NONE && inst_con != ct.TYPE_ERROR && inst_con != inf_params[idx] {
					default_t = inst_con
				}
			}
			inferred_vals[idx] = default_t
			if default_t == ct.TYPE_UNKNOWN {
				has_uninferred_unknown = true
			}
		}
	}
	if has_uninferred_unknown {
		_fill_implied_target_constraints(c, inst_ext_pattern, inf_params, slots, inferred_vals)
	}

	inf_mapper: ct.Mapper_Id
	merged_m: ct.Mapper_Id
	if cur_mapper != ct.MAPPER_ID_NONE {
		inf_mapper, _ = ct.make_shadow_array_mapper(&c.store, inf_params, inferred_vals)
		merged_m, _ = ct.merge_mappers(&c.store, inf_mapper, cur_mapper)
	} else {
		inf_mapper, _ = ct.make_array_mapper(&c.store, inf_params, inferred_vals)
		merged_m = inf_mapper
	}

	// Validate TS 4.7 `infer U extends Constraint` constraints!
	for ip, idx in inf_params {
		tp := ct.store_type_param(&c.store, ip)
		if tp != nil && tp.constraint != ct.TYPE_NONE {
			inst_con := instantiate_type(c, tp.constraint, merged_m)
			if !is_type_assignable_to(c, inferred_vals[idx], inst_con) {
				return ct.MAPPER_ID_NONE, false
			}
		}
	}

	// Verify final assignability with inferred types substituted!
	concrete_ext := instantiate_type(c, inst_ext_pattern, inf_mapper)
	if !_is_assignable_in_conditional(c, inst_check, concrete_ext) {
		return ct.MAPPER_ID_NONE, false
	}
	return merged_m, true
}

// When `_match_infer_pattern` leaves an unconstrained `infer` param `P` with zero candidates
// (e.g. `AnyLogic extends Logic<infer S, infer E, infer I, infer Sys, infer Em>` where
// `AnyLogic.transition` has `scope: any`), recover `P`'s implied constraint from any enclosing
// generic `Type_Reference` `G<..., P, ...>` in `inst_ext_pattern` whose k-th type parameter has
// constraint `C` (instantiated with already-inferred sibling args / own constraints).
@(private = "file")
_fill_implied_target_constraints :: proc(
	c: ^Checker,
	inst_ext_pattern: ct.Type_Id,
	inf_params: []ct.Type_Id,
	slots: []_Infer_Slot,
	inferred_vals: []ct.Type_Id,
) {
	if inst_ext_pattern == ct.TYPE_NONE || len(inf_params) == 0 {
		return
	}
	for ip, idx in inf_params {
		if slots[idx].covariant != ct.TYPE_NONE || slots[idx].contravariant != ct.TYPE_NONE {
			continue
		}
		if inferred_vals[idx] != ct.TYPE_UNKNOWN {
			continue
		}
		v := _Type_Visit_Set{}
		implied := _find_implied_infer_constraint_rec(c, inst_ext_pattern, ip, inf_params, inferred_vals, 0, &v)
		if implied != ct.TYPE_NONE && implied != ct.TYPE_ERROR && implied != ct.TYPE_UNKNOWN && implied != ip {
			inferred_vals[idx] = implied
		}
	}
}

@(private = "file", require_results)
_combine_implied_constraint :: proc(c: ^Checker, cur, next: ct.Type_Id) -> ct.Type_Id {
	if next == ct.TYPE_NONE || next == ct.TYPE_ERROR || next == ct.TYPE_UNKNOWN {
		return cur
	}
	if cur == ct.TYPE_NONE {
		return next
	}
	if cur == next {
		return cur
	}
	res, _ := ct.make_intersection2(&c.store, cur, next)
	return res
}

@(private = "file", require_results)
_find_implied_infer_constraint_rec :: proc(
	c: ^Checker,
	pat, target_ip: ct.Type_Id,
	inf_params, inferred_vals: []ct.Type_Id,
	depth: int,
	v: ^_Type_Visit_Set,
) -> ct.Type_Id {
	if depth >= 8 || pat == ct.TYPE_NONE || pat < ct.TYPE_FIRST_DYNAMIC {
		return ct.TYPE_NONE
	}
	if !_type_visit_enter(v, pat) {
		return ct.TYPE_NONE
	}
	h := ct.store_header(&c.store, pat)
	if h == nil {
		return ct.TYPE_NONE
	}
	acc := ct.TYPE_NONE
	#partial switch h.kind {
	case .Object:
		obj := ct.store_object(&c.store, pat)
		if obj == nil {
			return ct.TYPE_NONE
		}
		if .Reference in h.object_flags {
			ref_target := obj.target
			orig_args := ct.object_type_args(&c.store, obj)
			if ref_target != ct.TYPE_NONE && len(orig_args) > 0 {
				a_stack: [8]ct.Type_Id = ---
				args_copy, a_heap := _stack_or_heap_copy(orig_args, a_stack[:], c.heap_alloc)
				if len(args_copy) == len(orig_args) {
					defer if a_heap {
						delete(args_copy, c.heap_alloc)
					}
					tgt_obj := ct.store_object(&c.store, ref_target)
					t_params := ct.object_type_params(&c.store, tgt_obj) if tgt_obj != nil else nil
					tp_stack: [8]ct.Type_Id = ---
					tps_copy, tp_heap := _stack_or_heap_copy(t_params, tp_stack[:], c.heap_alloc)
					defer if tp_heap {
						delete(tps_copy, c.heap_alloc)
					}
					offset := len(tps_copy) - len(args_copy) if len(tps_copy) >= len(args_copy) else -1
					for a, k in args_copy {
						if a == target_ip && offset >= 0 {
							tp_k := tps_copy[offset + k]
							if raw_c := get_type_param_constraint(c, tp_k); raw_c != ct.TYPE_NONE &&
								raw_c != ct.TYPE_ERROR && raw_c != ct.TYPE_UNKNOWN && raw_c != tp_k {
								inst_c := raw_c
								if could_contain_type_variables(c, raw_c) {
									sub_stack: [8]ct.Type_Id = ---
									sub_args, sub_heap := _stack_or_heap_alloc(ct.Type_Id, sub_stack[:], len(args_copy), c.heap_alloc)
									if len(sub_args) == len(args_copy) {
										inf_m, _ := ct.make_shadow_array_mapper(&c.store, inf_params, inferred_vals)
										for aj, j in args_copy {
											if j == k {
												sub_args[j] = ct.TYPE_UNKNOWN
											} else if inf_m != ct.MAPPER_ID_NONE && could_contain_type_variables(c, aj) {
												sub_args[j] = instantiate_type(c, aj, inf_m)
											} else {
												sub_args[j] = aj
											}
										}
										ref_m, _ := ct.make_array_mapper(&c.store, tps_copy[offset:], sub_args)
										inst_c = instantiate_type(c, raw_c, ref_m)
										if sub_heap {
											delete(sub_args, c.heap_alloc)
										}
									}
								}
								if inst_c != ct.TYPE_NONE && inst_c != ct.TYPE_ERROR &&
									inst_c != ct.TYPE_UNKNOWN && inst_c != target_ip &&
									!_type_mentions_any_in_slice(c, inst_c, inf_params, 0) {
									acc = _combine_implied_constraint(c, acc, inst_c)
								}
							}
						} else {
							sub := _find_implied_infer_constraint_rec(c, a, target_ip, inf_params, inferred_vals, depth + 1, v)
							acc = _combine_implied_constraint(c, acc, sub)
						}
					}
				}
			}
			return acc
		}
		if (.Anonymous in h.object_flags) && (.Members_Resolved in h.object_flags) {
			prop_count := len(ct.object_props(&c.store, obj))
			for i in 0 ..< prop_count {
				p := ct.object_props(&c.store, ct.store_object(&c.store, pat))[i]
				sub := _find_implied_infer_constraint_rec(c, p.type_id, target_ip, inf_params, inferred_vals, depth + 1, v)
				acc = _combine_implied_constraint(c, acc, sub)
			}
			call_count := len(ct.object_call_sigs(&c.store, ct.store_object(&c.store, pat)))
			for i in 0 ..< call_count {
				sid := ct.object_call_sigs(&c.store, ct.store_object(&c.store, pat))[i]
				if sp := ct.store_signature(&c.store, sid); sp != nil {
					s := sp^
					for p in s.params {
						sub := _find_implied_infer_constraint_rec(c, p.type_id, target_ip, inf_params, inferred_vals, depth + 1, v)
						acc = _combine_implied_constraint(c, acc, sub)
					}
					sub := _find_implied_infer_constraint_rec(c, s.return_type, target_ip, inf_params, inferred_vals, depth + 1, v)
					acc = _combine_implied_constraint(c, acc, sub)
				}
			}
			ctor_count := len(ct.object_construct_sigs(&c.store, ct.store_object(&c.store, pat)))
			for i in 0 ..< ctor_count {
				sid := ct.object_construct_sigs(&c.store, ct.store_object(&c.store, pat))[i]
				if sp := ct.store_signature(&c.store, sid); sp != nil {
					s := sp^
					for p in s.params {
						sub := _find_implied_infer_constraint_rec(c, p.type_id, target_ip, inf_params, inferred_vals, depth + 1, v)
						acc = _combine_implied_constraint(c, acc, sub)
					}
					sub := _find_implied_infer_constraint_rec(c, s.return_type, target_ip, inf_params, inferred_vals, depth + 1, v)
					acc = _combine_implied_constraint(c, acc, sub)
				}
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, pat); inter != nil {
			m_stack: [16]ct.Type_Id = ---
			members, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
			if len(members) == len(inter.types) {
				defer if m_heap {
					delete(members, c.heap_alloc)
				}
				for m in members {
					sub := _find_implied_infer_constraint_rec(c, m, target_ip, inf_params, inferred_vals, depth + 1, v)
					acc = _combine_implied_constraint(c, acc, sub)
				}
			}
		}
	case .Union:
		if u := ct.store_union(&c.store, pat); u != nil {
			m_stack: [16]ct.Type_Id = ---
			members, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
			if len(members) == len(u.types) {
				defer if m_heap {
					delete(members, c.heap_alloc)
				}
				for m in members {
					sub := _find_implied_infer_constraint_rec(c, m, target_ip, inf_params, inferred_vals, depth + 1, v)
					acc = _combine_implied_constraint(c, acc, sub)
				}
			}
		}
	case .Tuple:
		if tup := ct.store_tuple(&c.store, pat); tup != nil {
			e_stack: [8]ct.Type_Id = ---
			elems, e_heap := _stack_or_heap_copy(tup.elem_types, e_stack[:], c.heap_alloc)
			if len(elems) == len(tup.elem_types) {
				defer if e_heap {
					delete(elems, c.heap_alloc)
				}
				for el in elems {
					sub := _find_implied_infer_constraint_rec(c, el, target_ip, inf_params, inferred_vals, depth + 1, v)
					acc = _combine_implied_constraint(c, acc, sub)
				}
			}
		}
	}
	return acc
}

// Overload-aware fallback for `_match_infer_pattern` when a source callable/object has multiple
// overload signatures (e.g. `StepTransition` with `=> [S, any[]]` and `=> S`) matched against
// a single target signature (`=> [infer S, any[]]`). Scans overloads from last to first so
// TypeScript's "last overload wins when compatible" semantics are preserved while earlier
// compatible overloads are tried when the last overload fails to match or fails assignability.
@(private = "file", require_results)
_count_direct_sigs :: proc(c: ^Checker, id_in: ct.Type_Id, depth: int = 0) -> (calls: int, ctors: int) {
	if depth >= 4 || id_in == ct.TYPE_NONE {
		return 0, 0
	}
	id := _unwrap_algebra_wrapper(c, id_in)
	h := ct.store_header(&c.store, id)
	if h == nil {
		return 0, 0
	}
	#partial switch h.kind {
	case .Object:
		inspect_id := id
		if (.Members_Resolved not_in h.object_flags) && (.Reference in h.object_flags) {
			if obj := ct.store_object(&c.store, id); obj != nil && obj.target != ct.TYPE_NONE {
				inspect_id = obj.target
			}
		}
		if ih := ct.store_header(&c.store, inspect_id); ih != nil && (.Members_Resolved not_in ih.object_flags) {
			if .Members_Resolving in ih.object_flags {
				return 0, 0
			}
			ensure_object_members_resolved(c, inspect_id)
		}
		obj := ct.store_object(&c.store, inspect_id)
		if obj == nil {
			return 0, 0
		}
		return len(ct.object_call_sigs(&c.store, obj)), len(ct.object_construct_sigs(&c.store, obj))
	case .Intersection:
		if inter := ct.store_intersection(&c.store, id); inter != nil {
			for m in inter.types {
				mc, mk := _count_direct_sigs(c, m, depth + 1)
				calls += mc
				ctors += mk
				if calls > 1 || ctors > 1 {
					return calls, ctors
				}
			}
		}
	}
	return calls, ctors
}

// Fast zero-allocation pre-check: true iff `id_in` has >1 call or construct signatures on itself,
// an intersection member, or one of its direct/inherited object properties.
@(private = "file", require_results)
_has_multi_overload_quick :: proc(c: ^Checker, id_in: ct.Type_Id, depth: int = 0) -> bool {
	if depth >= 3 || id_in == ct.TYPE_NONE {
		return false
	}
	id := _unwrap_algebra_wrapper(c, id_in)
	if calls, ctors := _count_direct_sigs(c, id); calls > 1 || ctors > 1 {
		return true
	}
	h := ct.store_header(&c.store, id)
	if h == nil {
		return false
	}
	#partial switch h.kind {
	case .Intersection:
		if inter := ct.store_intersection(&c.store, id); inter != nil {
			for m in inter.types {
				if _has_multi_overload_quick(c, m, depth + 1) {
					return true
				}
			}
		}
	case .Object:
		inspect_id := id
		if (.Members_Resolved not_in h.object_flags) && (.Reference in h.object_flags) {
			if obj := ct.store_object(&c.store, id); obj != nil && obj.target != ct.TYPE_NONE {
				inspect_id = obj.target
			}
		}
		if ih := ct.store_header(&c.store, inspect_id); ih != nil && (.Members_Resolved not_in ih.object_flags) {
			if .Members_Resolving in ih.object_flags {
				return false
			}
			ensure_object_members_resolved(c, inspect_id)
		}
		obj := ct.store_object(&c.store, inspect_id)
		if obj == nil {
			return false
		}
		n_props := len(ct.object_props(&c.store, obj))
		for i in 0 ..< n_props {
			p := ct.object_props(&c.store, ct.store_object(&c.store, inspect_id))[i]
			if pc, pk := _count_direct_sigs(c, p.type_id); pc > 1 || pk > 1 {
				return true
			}
		}
		n_bases := len(ct.object_base_types(&c.store, ct.store_object(&c.store, inspect_id)))
		for i in 0 ..< n_bases {
			bt := ct.object_base_types(&c.store, ct.store_object(&c.store, inspect_id))[i]
			if _has_multi_overload_quick(c, bt, depth + 1) {
				return true
			}
		}
	}
	return false
}

@(private = "file", require_results)
_try_match_infer_overloaded :: proc(
	c: ^Checker,
	inst_check, inst_ext_pattern: ct.Type_Id,
	cur_mapper: ct.Mapper_Id,
	inf_params: []ct.Type_Id,
	slots: []_Infer_Slot,
	inferred_vals: []ct.Type_Id,
	hit_inst: ^bool,
) -> (ct.Mapper_Id, bool) {
	if c.eval_depth >= MAX_EVAL_DEPTH / 2 {
		return ct.MAPPER_ID_NONE, false
	}
	ext_u := _unwrap_algebra_wrapper(c, inst_ext_pattern)
	ext_k := ct.store_kind(&c.store, ext_u)
	if ext_k != .Object && ext_k != .Intersection {
		return ct.MAPPER_ID_NONE, false
	}
	if !_has_multi_overload_quick(c, inst_check) {
		return ct.MAPPER_ID_NONE, false
	}

	// Fast top-level multi-overload callable/constructable check: try every source overload
	// against the single target signature and validate constraints + final assignability!
	if ext_k == .Object {
		ensure_object_members_resolved(c, ext_u)
		tobj := ct.store_object(&c.store, ext_u)
		if tobj != nil {
			t_calls := ct.object_call_sigs(&c.store, tobj)
			t_ctors := ct.object_construct_sigs(&c.store, tobj)
			is_single_call := len(t_calls) == 1 && len(t_ctors) == 0
			is_single_ctor := len(t_ctors) == 1 && len(t_calls) == 0
			if is_single_call || is_single_ctor {
				sbuf: _Sig_Buf
				defer _sig_buf_destroy(&sbuf)
				_collect_signatures_buf(c, inst_check, is_single_ctor, &sbuf)
				s_sigs := _sig_buf_slice(&sbuf)
				if len(s_sigs) > 1 {
					t_sig_id := t_ctors[0] if is_single_ctor else t_calls[0]
					try_stack: [8]_Infer_Slot
					try_slots: []_Infer_Slot
					try_heap := false
					if len(inf_params) <= len(try_stack) {
						try_slots = try_stack[:len(inf_params)]
					} else if sb, s_err := make([]_Infer_Slot, len(inf_params), c.heap_alloc); s_err == nil {
						try_slots = sb
						try_heap = true
					}
					defer if try_heap {
						delete(try_slots, c.heap_alloc)
					}
					if len(try_slots) == len(inf_params) {
						for si := len(s_sigs) - 1; si >= 0; si -= 1 {
							for &sl in try_slots {
								sl = {}
							}
							if !_match_infer_sig_local(c, s_sigs[si], t_sig_id, inf_params, try_slots, 1, false, hit_inst) {
								continue
							}
							if !_match_infer_object_non_sig_members_overload(c, inst_check, ext_u, inf_params, try_slots, 1, false, hit_inst) {
								continue
							}
							if merged_m, ok := _finalize_and_check_infer_match(c, inst_check, inst_ext_pattern, cur_mapper, inf_params, try_slots, inferred_vals); ok {
								copy(slots, try_slots)
								return merged_m, true
							}
						}
					}
				}
			}
		}
	}

	// Nested overloaded property/intersection fallback (e.g. `{ transition: StepTransition }`).
	try_stack: [8]_Infer_Slot
	try_slots: []_Infer_Slot
	try_heap := false
	if len(inf_params) <= len(try_stack) {
		try_slots = try_stack[:len(inf_params)]
	} else if sb, s_err := make([]_Infer_Slot, len(inf_params), c.heap_alloc); s_err == nil {
		try_slots = sb
		try_heap = true
	}
	defer if try_heap {
		delete(try_slots, c.heap_alloc)
	}
	if len(try_slots) != len(inf_params) {
		return ct.MAPPER_ID_NONE, false
	}
	used_overload := false
	if _match_infer_pattern_overload_aware(c, inst_check, inst_ext_pattern, inf_params, try_slots, 0, false, hit_inst, &used_overload) && used_overload {
		if merged_m, ok := _finalize_and_check_infer_match(c, inst_check, inst_ext_pattern, cur_mapper, inf_params, try_slots, inferred_vals); ok {
			copy(slots, try_slots)
			return merged_m, true
		}
	}
	return ct.MAPPER_ID_NONE, false
}

@(private = "file", require_results)
_match_infer_object_non_sig_members_overload :: proc(
	c: ^Checker,
	source, target: ct.Type_Id,
	infer_params: []ct.Type_Id,
	slots: []_Infer_Slot,
	depth: int,
	contravariant: bool,
	hit_instantiable: ^bool,
) -> bool {
	tobj := ct.store_object(&c.store, target)
	if tobj == nil {
		return false
	}
	t_prop_count := len(ct.object_props(&c.store, tobj))
	for i in 0 ..< t_prop_count {
		tp := ct.object_props(&c.store, ct.store_object(&c.store, target))[i]
		sp, found := get_property_of_type(c, source, tp.name)
		if !found {
			if .Optional in tp.flags {
				continue
			}
			return false
		}
		sp_t, tp_t := _normalize_infer_prop_types(c, sp, tp)
		if !_match_infer_pattern(c, sp_t, tp_t, infer_params, slots, depth + 1, contravariant, hit_instantiable) {
			return false
		}
	}
	t_idx_count := len(ct.object_index_infos(&c.store, ct.store_object(&c.store, target)))
	for i in 0 ..< t_idx_count {
		t_idx := ct.object_index_infos(&c.store, ct.store_object(&c.store, target))[i]
		if s_val, has_idx := get_index_value_of_type(c, source, t_idx.key_type); has_idx {
			if !_match_infer_pattern(c, s_val, t_idx.value_type, infer_params, slots, depth + 1, contravariant, hit_instantiable) {
				return false
			}
		}
	}
	return true
}

@(private = "file", require_results)
_match_infer_pattern_overload_aware :: proc(
	c: ^Checker,
	source_in, target_in: ct.Type_Id,
	infer_params: []ct.Type_Id,
	slots: []_Infer_Slot,
	depth: int,
	contravariant: bool,
	hit_instantiable: ^bool,
	used_overload: ^bool,
) -> bool {
	if depth >= 12 {
		return _match_infer_pattern(c, source_in, target_in, infer_params, slots, depth, contravariant, hit_instantiable)
	}
	source := _unwrap_algebra_wrapper(c, source_in)
	target := _unwrap_algebra_wrapper(c, target_in)
	th := ct.store_header(&c.store, target)
	if th == nil {
		return false
	}
	if th.kind == .Intersection {
		inter := ct.store_intersection(&c.store, target)
		if inter == nil {
			return true
		}
		m_stack: [8]ct.Type_Id = ---
		m_copy, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
		if len(m_copy) != len(inter.types) {
			return false
		}
		defer if m_heap {
			delete(m_copy, c.heap_alloc)
		}
		for m in m_copy {
			if !_match_infer_pattern_overload_aware(c, source, m, infer_params, slots, depth + 1, contravariant, hit_instantiable, used_overload) {
				return false
			}
		}
		return true
	}
	if th.kind != .Object {
		return _match_infer_pattern(c, source, target, infer_params, slots, depth, contravariant, hit_instantiable)
	}
	ensure_object_members_resolved(c, target)
	tobj := ct.store_object(&c.store, target)
	if tobj == nil {
		return false
	}

	// Call signatures with multi-overload source matching single target signature.
	t_calls_raw := ct.object_call_sigs(&c.store, tobj)
	if len(t_calls_raw) > 0 {
		sbuf: _Sig_Buf
		defer _sig_buf_destroy(&sbuf)
		_collect_signatures_buf(c, source, false, &sbuf)
		s_sigs := _sig_buf_slice(&sbuf)
		if len(s_sigs) == 0 {
			return false
		}
		t_stack: [8]ct.Sig_Id = ---
		t_sigs, t_heap := _stack_or_heap_copy(t_calls_raw, t_stack[:], c.heap_alloc)
		defer if t_heap {
			delete(t_sigs, c.heap_alloc)
		}
		if len(t_sigs) != len(t_calls_raw) {
			return false
		}
		if len(t_sigs) == 1 && len(s_sigs) > 1 {
			matched_any := false
			save_stack: [8]_Infer_Slot
			save_slots: []_Infer_Slot
			save_heap := false
			if len(slots) <= len(save_stack) {
				save_slots = save_stack[:len(slots)]
			} else if sb, s_err := make([]_Infer_Slot, len(slots), c.heap_alloc); s_err == nil {
				save_slots = sb
				save_heap = true
			}
			defer if save_heap {
				delete(save_slots, c.heap_alloc)
			}
			if len(save_slots) == len(slots) {
				copy(save_slots, slots)
				for si := len(s_sigs) - 1; si >= 0; si -= 1 {
					copy(slots, save_slots)
					if _match_infer_sig_local(c, s_sigs[si], t_sigs[0], infer_params, slots, depth + 1, contravariant, hit_instantiable) {
						matched_any = true
						used_overload^ = true
						break
					}
				}
			}
			if !matched_any {
				return false
			}
		} else {
			s_count := len(s_sigs)
			t_count := len(t_sigs)
			for ti in 0 ..< t_count {
				si := (s_count - t_count + ti) if s_count >= t_count else (0 if ti < t_count - s_count else ti - (t_count - s_count))
				if !_match_infer_sig_local(c, s_sigs[si], t_sigs[ti], infer_params, slots, depth + 1, contravariant, hit_instantiable) {
					return false
				}
			}
		}
	}

	// Construct signatures with multi-overload source matching single target signature.
	t_ctors_raw := ct.object_construct_sigs(&c.store, ct.store_object(&c.store, target))
	if len(t_ctors_raw) > 0 {
		sbuf: _Sig_Buf
		defer _sig_buf_destroy(&sbuf)
		_collect_signatures_buf(c, source, true, &sbuf)
		s_sigs := _sig_buf_slice(&sbuf)
		if len(s_sigs) == 0 {
			return false
		}
		t_stack: [8]ct.Sig_Id = ---
		t_sigs, t_heap := _stack_or_heap_copy(t_ctors_raw, t_stack[:], c.heap_alloc)
		defer if t_heap {
			delete(t_sigs, c.heap_alloc)
		}
		if len(t_sigs) != len(t_ctors_raw) {
			return false
		}
		if len(t_sigs) == 1 && len(s_sigs) > 1 {
			matched_any := false
			save_stack: [8]_Infer_Slot
			save_slots: []_Infer_Slot
			save_heap := false
			if len(slots) <= len(save_stack) {
				save_slots = save_stack[:len(slots)]
			} else if sb, s_err := make([]_Infer_Slot, len(slots), c.heap_alloc); s_err == nil {
				save_slots = sb
				save_heap = true
			}
			defer if save_heap {
				delete(save_slots, c.heap_alloc)
			}
			if len(save_slots) == len(slots) {
				copy(save_slots, slots)
				for si := len(s_sigs) - 1; si >= 0; si -= 1 {
					copy(slots, save_slots)
					if _match_infer_sig_local(c, s_sigs[si], t_sigs[0], infer_params, slots, depth + 1, contravariant, hit_instantiable) {
						matched_any = true
						used_overload^ = true
						break
					}
				}
			}
			if !matched_any {
				return false
			}
		} else {
			s_count := len(s_sigs)
			t_count := len(t_sigs)
			for ti in 0 ..< t_count {
				si := (s_count - t_count + ti) if s_count >= t_count else (0 if ti < t_count - s_count else ti - (t_count - s_count))
				if !_match_infer_sig_local(c, s_sigs[si], t_sigs[ti], infer_params, slots, depth + 1, contravariant, hit_instantiable) {
					return false
				}
			}
		}
	}

	// Properties: recurse overload-aware so `{ transition: StepTransition }` matches compatible overloads!
	t_prop_count := len(ct.object_props(&c.store, ct.store_object(&c.store, target)))
	for i in 0 ..< t_prop_count {
		tp := ct.object_props(&c.store, ct.store_object(&c.store, target))[i]
		sp, found := get_property_of_type(c, source, tp.name)
		if !found {
			if .Optional in tp.flags {
				continue
			}
			return false
		}
		save_stack: [8]_Infer_Slot
		save_slots: []_Infer_Slot
		save_heap := false
		if len(slots) <= len(save_stack) {
			save_slots = save_stack[:len(slots)]
		} else if sb, s_err := make([]_Infer_Slot, len(slots), c.heap_alloc); s_err == nil {
			save_slots = sb
			save_heap = true
		}
		if len(save_slots) == len(slots) {
			copy(save_slots, slots)
		}
		sp_t, tp_t := _normalize_infer_prop_types(c, sp, tp)
		ok := _match_infer_pattern(c, sp_t, tp_t, infer_params, slots, depth + 1, contravariant, hit_instantiable)
		if !ok {
			if len(save_slots) == len(slots) {
				copy(slots, save_slots)
			}
			ok = _match_infer_pattern_overload_aware(c, sp_t, tp_t, infer_params, slots, depth + 1, contravariant, hit_instantiable, used_overload)
		}
		if save_heap {
			delete(save_slots, c.heap_alloc)
		}
		if !ok {
			return false
		}
	}

	// Index signatures.
	t_idx_count := len(ct.object_index_infos(&c.store, ct.store_object(&c.store, target)))
	for i in 0 ..< t_idx_count {
		t_idx := ct.object_index_infos(&c.store, ct.store_object(&c.store, target))[i]
		if s_val, has_idx := get_index_value_of_type(c, source, t_idx.key_type); has_idx {
			if !_match_infer_pattern(c, s_val, t_idx.value_type, infer_params, slots, depth + 1, contravariant, hit_instantiable) {
				return false
			}
		}
	}

	return true
}

@(private = "file", require_results)
_match_infer_sig_local :: proc(
	c: ^Checker,
	s_sig_id, t_sig_id: ct.Sig_Id,
	infer_params: []ct.Type_Id,
	slots: []_Infer_Slot,
	depth: int,
	contravariant: bool,
	hit_instantiable: ^bool,
) -> bool {
	ssig := ct.store_signature(&c.store, s_sig_id)
	tsig := ct.store_signature(&c.store, t_sig_id)
	if ssig == nil || tsig == nil {
		return false
	}
	if len(ssig.type_params) > 0 && len(tsig.type_params) == 0 {
		tp_stack: [8]ct.Type_Id = ---
		tps, tp_heap := _stack_or_heap_copy(ssig.type_params, tp_stack[:], c.heap_alloc)
		defer if tp_heap {
			delete(tps, c.heap_alloc)
		}
		if len(tps) == len(ssig.type_params) {
			val_stack: [8]ct.Type_Id = ---
			vals, val_heap := _stack_or_heap_alloc(ct.Type_Id, val_stack[:], len(tps), c.heap_alloc)
			defer if val_heap {
				delete(vals, c.heap_alloc)
			}
			if len(vals) == len(tps) {
				for tp, i in tps {
					con := get_type_param_constraint(c, tp)
					if con != ct.TYPE_NONE && con != ct.TYPE_ERROR && con != tp {
						if i > 0 {
							prev_m, _ := ct.make_array_mapper(&c.store, tps[:i], vals[:i])
							con = instantiate_type(c, con, prev_m)
						}
						vals[i] = con
					} else {
						vals[i] = ct.TYPE_UNKNOWN
					}
				}
				erase_m, _ := ct.make_array_mapper(&c.store, tps, vals)
				erased_s := instantiate_signature(c, s_sig_id, erase_m, true)
				if esig := ct.store_signature(&c.store, erased_s); esig != nil {
					ssig = esig
				}
				tsig = ct.store_signature(&c.store, t_sig_id)
				if tsig == nil {
					return false
				}
			}
		}
	}
	s := ssig^
	t := tsig^
	param_contra := !contravariant

	if t.predicate.kind != .None && s.predicate.kind != t.predicate.kind {
		return false
	}

	if t.this_param != ct.TYPE_NONE {
		s_this := s.this_param if s.this_param != ct.TYPE_NONE else ct.TYPE_UNKNOWN
		if !_match_infer_pattern(c, s_this, t.this_param, infer_params, slots, depth + 1, param_contra, hit_instantiable) {
			return false
		}
	}

	t_fixed := len(t.params) - (1 if t.has_rest else 0)
	for i in 0 ..< t_fixed {
		tp_t, t_ok := _sig_param_type_at(c, &t, i)
		if !t_ok {
			tp_t = t.params[i].type_id
		}
		if i < len(s.params) || s.has_rest {
			sp_t, ok := _sig_param_type_at(c, &s, i)
			if ok {
				if !_match_infer_pattern(c, sp_t, tp_t, infer_params, slots, depth + 1, param_contra, hit_instantiable) {
					return false
				}
			}
		} else if !t.params[i].is_optional {
			if _type_mentions_any_param(c, t.params[i].type_id, infer_params, 0) {
				return false
			}
		}
	}

	if t.has_rest && len(t.params) > 0 {
		t_rest_type := t.params[len(t.params) - 1].type_id
		rem_tuple := _build_params_tuple_local(c, &s, t_fixed)
		if !_match_infer_pattern(c, rem_tuple, t_rest_type, infer_params, slots, depth + 1, param_contra, hit_instantiable) {
			return false
		}
	}

	if t.predicate.kind != .None {
		if s.predicate.kind != t.predicate.kind {
			return false
		}
		if t.predicate.type_id != ct.TYPE_NONE {
			if s.predicate.type_id == ct.TYPE_NONE {
				return false
			}
			if !_match_infer_pattern(c, s.predicate.type_id, t.predicate.type_id, infer_params, slots, depth + 1, contravariant, hit_instantiable) {
				return false
			}
		}
	}

	if !_match_infer_pattern(c, s.return_type, t.return_type, infer_params, slots, depth + 1, contravariant, hit_instantiable) {
		return false
	}
	return true
}

@(private = "file", require_results)
_build_params_tuple_local :: proc(c: ^Checker, sig: ^ct.Signature, start_idx: int) -> ct.Type_Id {
	if sig.has_rest && len(sig.params) > 0 && start_idx >= len(sig.params) - 1 {
		rest_offset := start_idx - (len(sig.params) - 1)
		rest_t := sig.params[len(sig.params) - 1].type_id
		rest_u := _unwrap_algebra_wrapper(c, rest_t)
		if rest_u == ct.TYPE_ANY {
			return make_array_type(c, ct.TYPE_ANY, false)
		}
		if rest_offset == 0 {
			return rest_t
		}
		if _, _, is_arr := get_array_element_type(c, rest_u); is_arr {
			return rest_u
		}
		empty, _ := ct.make_tuple_type(&c.store, nil, nil, nil, false)
		return empty
	}
	if start_idx >= len(sig.params) {
		empty, _ := ct.make_tuple_type(&c.store, nil, nil, nil, false)
		return empty
	}
	rem := sig.params[start_idx:]
	elems, e1 := make([]ct.Type_Id, len(rem), c.heap_alloc)
	flags, e2 := make([]ct.Tuple_Elem_Flags, len(rem), c.heap_alloc)
	if e1 != nil || e2 != nil {
		delete(elems, c.heap_alloc)
		delete(flags, c.heap_alloc)
		return ct.TYPE_ERROR
	}
	defer {
		delete(elems, c.heap_alloc)
		delete(flags, c.heap_alloc)
	}
	for p, i in rem {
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
