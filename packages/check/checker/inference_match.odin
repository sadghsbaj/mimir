#+vet explicit-allocators
// Priority-ranked bidirectional structural inference across unions, mapped, tuples, objects, and signatures.
package checker

import "core:strings"
import "core:unicode/utf8"
import "mimir:str"
import binder "mimir_check:binder"
import ct "mimir_check:types"

// =============================================================================
// Core Priority-Ranked Bidirectional Structural Inference Engine
// =============================================================================

// Package-internal entry point for single-pair structural inference (used by JSX generic components).
@(private = "package")
infer_types_for_jsx :: proc(
	c: ^Checker,
	tparams: []ct.Type_Id,
	source: ct.Type_Id,
	target: ct.Type_Id,
	sig: ^ct.Signature,
) -> []ct.Type_Id {
	n_tp := len(tparams)
	if n_tp == 0 {
		return nil
	}
	infos, i_err := make([]Inference_Info, n_tp, c.heap_alloc)
	if i_err != nil {
		return nil
	}
	defer {
		for &info in infos {
			delete(info.candidates)
			delete(info.contra_candidates)
		}
		delete(infos, c.heap_alloc)
	}
	for tp, i in tparams {
		is_const := false
		if tpd := ct.store_type_param(&c.store, tp); tpd != nil {
			is_const = tpd.is_const
		}
		infos[i] = Inference_Info{
			type_param     = tp,
			priority       = INFERENCE_PRIORITY_MAX,
			is_const_param = is_const,
			prefer_literal = _type_param_prefers_literal(c, tp),
		}
	}

	_infer_types_entry(c, infos, source, target, u16(Inference_Priority.Direct), false)

	out, o_err := make([]ct.Type_Id, n_tp, c.heap_alloc)
	if o_err != nil {
		return nil
	}
	for &info, i in infos {
		inferred := _resolve_inference_info(c, &info, sig, infos)
		if inferred == ct.TYPE_NONE {
			if tpd := ct.store_type_param(&c.store, info.type_param); tpd != nil {
				if tpd.default_type != ct.TYPE_NONE {
					inferred = tpd.default_type
				} else if tpd.constraint != ct.TYPE_NONE {
					inferred = tpd.constraint
				}
			}
		}
		if inferred == ct.TYPE_NONE {
			inferred = ct.TYPE_UNKNOWN
		}
		out[i] = inferred
	}
	return out
}

@(private = "package")
_infer_types_entry :: proc(
	c: ^Checker,
	infos: []Inference_Info,
	source, target: ct.Type_Id,
	priority: u16,
	contravariant: bool,
	reject_self_ref: bool = false,
	bivariant: bool = false,
	out_tainted: ^bool = nil,
) {
	if source == ct.TYPE_NONE || target == ct.TYPE_NONE ||
		target == ct.TYPE_ERROR ||
		len(infos) == 0 || _is_no_infer_type(c, target) {
		return
	}

	// 2-stage structural inference walk memoization:
	// Stage 1: only track targets whose walk took >= INFER_WALK_MIN_STEPS steps (`long_targets`).
	// Flat projects / short walks pay a single branch and zero allocations!
	target_is_tp := ct.store_kind(&c.store, target) == .Type_Parameter
	is_long := !target_is_tp &&
		len(c.infer_memo.long_targets) > 0 &&
		len(infos) <= INFER_WALK_MAX_INFOS &&
		_infer_long_targets_has(&c.infer_memo, target)

	if !is_long {
		steps_before := c.infer_memo.steps
		state: Inference_State = ---
		state.infos = infos
		state.priority = priority
		state.inference_priority = INFERENCE_PRIORITY_MAX
		state.contravariant = contravariant
		state.bivariant = bivariant
		state.top_level = true
		state.reject_self_ref = reject_self_ref
		state.hit_circular = false
		state.hit_depth_limit = false
		state.expanding_flags = 0
		state.depth = 0
		state.walk_steps = 0
		state.stack_len = 0
		state.visit_count = 0
		state.visit_mask = INFER_VISIT_INLINE_MASK
		state.visit_keys_heap = nil
		state.visit_prios_heap = nil
		state.visit_keys_inline = {}
		defer {
			if state.visit_keys_heap != nil {
				delete(state.visit_keys_heap, c.heap_alloc)
			}
			if state.visit_prios_heap != nil {
				delete(state.visit_prios_heap, c.heap_alloc)
			}
		}
		_infer_from_types(c, &state, source, target)
		if out_tainted != nil && (state.hit_circular || state.hit_depth_limit) {
			out_tainted^ = true
		}
		if !target_is_tp && (c.infer_memo.steps - steps_before) >= INFER_WALK_MIN_STEPS {
			_infer_long_targets_insert(&c.infer_memo, target)
		}
		return
	}

	// Stage 2: target is a known heavy target (`long_targets`). Build exact key on stack
	// (spilling to heap only for > 64 u32s) and probe `walk_entries` in O(1).
	key_len := _infer_walk_key_len(infos)
	key_stack: [64]u32 = ---
	key: []u32
	key_heap := false
	if key_len <= len(key_stack) {
		key = key_stack[:key_len]
	} else {
		buf, k_err := make([]u32, key_len, c.heap_alloc)
		if k_err == nil {
			key = buf
			key_heap = true
		}
	}
	defer if key_heap && key != nil {
		delete(key, c.heap_alloc)
	}

	key_hash: u64 = 0
	if key != nil {
		_infer_walk_key_fill(key, source, target, priority, contravariant, bivariant, true, reject_self_ref, infos)
		key_hash = _hash_u32_slice(key)
		if entry, hit := _infer_walk_get(&c.infer_memo, key_hash, key); hit {
			_infer_walk_apply_outcome(c, infos, entry.outcomes)
			c.infer_memo.walk_hits += 1
			c.infer_memo.walk_skipped += u64(entry.steps)
			return
		}
	}

	in_inst := c.instantiation_depth > 0 ||
		c.unpopulated_inst_shells > 0 ||
		len(c.pending_deferred_types) > 0 ||
		len(c.active_alias_insts) > 0 ||
		c.resolving_type_alias_depth > 0 ||
		c.members_resolving_depth > 0
	types_before := ct.store_type_count(&c.store)
	sigs_before := ct.store_sig_count(&c.store)
	inst_before := c.instantiation_count
	limit_hits_before := c.instantiation_limit_hits
	complexity_before := c.complexity_limit_emitted
	diags_before := len(c.diags.items) if c.diags != nil else 0
	relater_cutoff_before := c.relater.had_unreliable_cutoff
	steps_before := c.infer_memo.steps

	state: Inference_State = ---
	state.infos = infos
	state.priority = priority
	state.inference_priority = INFERENCE_PRIORITY_MAX
	state.contravariant = contravariant
	state.bivariant = bivariant
	state.top_level = true
	state.reject_self_ref = reject_self_ref
	state.hit_circular = false
	state.hit_depth_limit = false
	state.expanding_flags = 0
	state.depth = 0
	state.walk_steps = 0
	state.stack_len = 0
	state.visit_count = 0
	state.visit_mask = INFER_VISIT_INLINE_MASK
	state.visit_keys_heap = nil
	state.visit_prios_heap = nil
	state.visit_keys_inline = {}
	defer {
		if state.visit_keys_heap != nil {
			delete(state.visit_keys_heap, c.heap_alloc)
		}
		if state.visit_prios_heap != nil {
			delete(state.visit_prios_heap, c.heap_alloc)
		}
	}
	_infer_from_types(c, &state, source, target)

	if out_tainted != nil && (state.hit_circular || state.hit_depth_limit) {
		out_tainted^ = true
	}

	steps_delta := c.infer_memo.steps - steps_before
	diags_after := len(c.diags.items) if c.diags != nil else 0
	can_store := key != nil &&
		!in_inst &&
		!state.hit_circular &&
		!state.hit_depth_limit &&
		steps_delta >= INFER_WALK_MIN_STEPS &&
		ct.store_type_count(&c.store) == types_before &&
		ct.store_sig_count(&c.store) == sigs_before &&
		c.instantiation_count == inst_before &&
		c.instantiation_limit_hits == limit_hits_before &&
		c.complexity_limit_emitted == complexity_before &&
		!c.oom &&
		diags_after == diags_before &&
		c.relater.had_unreliable_cutoff == relater_cutoff_before
	if can_store {
		_infer_walk_put(c, &c.infer_memo, key_hash, key, infos, steps_delta)
		c.infer_memo.walk_stores += 1
	}
}

@(private = "package", require_results)
_find_inference_info :: #force_inline proc "contextless" (infos: []Inference_Info, target: ct.Type_Id) -> ^Inference_Info {
	for &info in infos {
		if info.type_param == target {
			return &info
		}
	}
	return nil
}

@(private = "package")
_record_candidate :: proc(
	c: ^Checker,
	state: ^Inference_State,
	info: ^Inference_Info,
	source: ct.Type_Id,
) {
	if info == nil || info.is_fixed || source == ct.TYPE_NONE {
		return
	}
	// In Pass 2 of call inference, never record a circular self-inference candidate mentioning
	// the callee's own uninstantiated type parameter (e.g. `new Promise((resolve, reject) => { resolve(42); })`
	// where Pass 2 contextually typed `resolve` with `(value: T | PromiseLike<T>) => void`!).
	// If `source` is a union mixing concrete types with a leaked self-reference (e.g. `string | TResult1`
	// from nested `Promise.then`), strip the self-referential constituents instead of dropping the whole union!
	if state.reject_self_ref && (source == info.type_param || _type_mentions_target_tp(c, source, info.type_param, 0)) {
		if ct.store_kind(&c.store, source) == .Union {
			if su := ct.store_union(&c.store, source); su != nil && len(su.types) > 1 {
				kept_stack: [16]ct.Type_Id = ---
				kept, kept_heap := _stack_or_heap_alloc(ct.Type_Id, kept_stack[:], len(su.types), c.heap_alloc)
				if len(kept) != len(su.types) {
					if kept_heap {
						delete(kept, c.heap_alloc)
					}
					c.oom = true
					return
				}
				defer if kept_heap {
					delete(kept, c.heap_alloc)
				}
				kn := 0
				for m in su.types {
					if m != info.type_param && !_type_mentions_target_tp(c, m, info.type_param, 0) {
						kept[kn] = m
						kn += 1
					}
				}
				if kn > 0 {
					filtered, _ := ct.make_union(&c.store, kept[:kn])
					_record_candidate(c, state, info, filtered)
				}
			}
		}
		return
	}
	p := state.priority
	if source == ct.TYPE_ERROR {
		p = max(p, u16(Inference_Priority.No_Constraints))
	}
	state.candidate_hits += 1
	state.inference_priority = min(state.inference_priority, p)
	if p > info.priority {
		return
	}
	if p < info.priority {
		clear(&info.candidates)
		clear(&info.contra_candidates)
		info.priority = p
		info.top_level = true
	}
	if !state.top_level {
		info.top_level = false
	}

	cand := source
	if state.contravariant && !state.bivariant {
		cand = ct.get_regular_type(&c.store, cand)
		for existing in info.contra_candidates {
			if existing == cand {
				return
			}
		}
		if info.contra_candidates.allocator.procedure == nil {
			info.contra_candidates, _ = make([dynamic]ct.Type_Id, 0, 2, c.heap_alloc)
		}
		_, _ = append(&info.contra_candidates, cand)
	} else {
		for existing in info.candidates {
			if existing == cand {
				return
			}
		}
		if info.candidates.allocator.procedure == nil {
			info.candidates, _ = make([dynamic]ct.Type_Id, 0, 2, c.heap_alloc)
		}
		_, _ = append(&info.candidates, cand)
	}
}

@(private = "package")
_infer_from_types :: proc(
	c: ^Checker,
	state: ^Inference_State,
	source_in, target_in: ct.Type_Id,
) {
	if state.hit_depth_limit || state.walk_steps >= INFER_MAX_WALK_STEPS {
		state.hit_depth_limit = true
		return
	}
	c.infer_memo.steps += 1
	state.walk_steps += 1
	if state.depth >= 24 {
		state.hit_depth_limit = true
		return
	}
	if _probe_budget_exceeded(c) {
		c.variance_cache.active_reliability |= u8(ct.Relation_Result.Reports_Unmeasurable)
		state.hit_depth_limit = true
		return
	}
	if source_in == ct.TYPE_NONE || target_in == ct.TYPE_NONE || target_in == ct.TYPE_ERROR {
		return
	}

	// Strictly respect `NoInfer<T>`: never record candidates inside `NoInfer<...>`.
	if _is_no_infer_type(c, target_in) {
		return
	}

	source := source_in
	target := target_in
	if ct.store_kind(&c.store, source) == .Substitution {
		if sub := ct.store_substitution(&c.store, source); sub != nil {
			source = sub.base_type
		}
	}
	if ct.store_kind(&c.store, target) == .Substitution {
		if sub := ct.store_substitution(&c.store, target); sub != nil {
			target = sub.base_type
		}
	}

	// 1. Direct match on an inference target (Type_Parameter OR synthetic reverse-mapped `T[K]`!).
	if info := _find_inference_info(state.infos, target); info != nil {
		_record_candidate(c, state, info, source)
		return
	}

	// Error recovery: only record `TYPE_ERROR` on naked inference variables (step 1 above)
	// or direct naked inference members of a union/intersection target (e.g. `T | undefined`).
	// Never walk `TYPE_ERROR` into structured targets (`{ a: T }`, `[T]`, `(x: T) => void`).
	if source == ct.TYPE_ERROR {
		tk := ct.store_kind(&c.store, target)
		if tk == .Union {
			if tu := ct.store_union(&c.store, target); tu != nil {
				for m in tu.types {
					if info := _find_inference_info(state.infos, m); info != nil {
						_record_candidate(c, state, info, ct.TYPE_ERROR)
					}
				}
			}
		} else if tk == .Intersection {
			if ti := ct.store_intersection(&c.store, target); ti != nil {
				for m in ti.types {
					if info := _find_inference_info(state.infos, m); info != nil {
						_record_candidate(c, state, info, ct.TYPE_ERROR)
					}
				}
			}
		}
		return
	}

	// Fast-path: if `target` contains no free type variables, no inference candidate can ever be found inside it.
	if !could_contain_type_variables(c, target) {
		return
	}

	sh := ct.store_header(&c.store, source)
	th := ct.store_header(&c.store, target)
	if sh == nil || th == nil {
		return
	}
	s_kind := sh.kind
	t_kind := th.kind

	// Cycle & coinductive expansion protection mirroring tsgo `invokeOnce` (inference.go:335-368):
	// O(1) open-addressed visited lookup storing `Inference_Priority`, plus bilateral
	// `expanding_flags == 3` (`Both`) cutoff via `is_deeply_nested_type(..., 2)` ONLY on
	// structural comparisons (never on Union/Intersection decomposition, which forwards
	// unchanged `source`/`target` frames and must not trigger false circularity aborts!).
	vkey := _pack_infer_visit_key(source, target, state.contravariant)
	if status, ok := _infer_visit_get(state, vkey); ok {
		if status == u16(Inference_Priority.Circular) {
			state.hit_circular = true
		}
		state.inference_priority = min(state.inference_priority, status)
		return
	}
	_infer_visit_set(state, vkey, u16(Inference_Priority.Circular), c.heap_alloc)

	save_inf_prio := state.inference_priority
	state.inference_priority = INFERENCE_PRIORITY_MAX
	save_expanding := state.expanding_flags

	is_compound_dispatch := t_kind == .Union || t_kind == .Intersection || s_kind == .Union
	pushed := false
	if !is_compound_dispatch {
		if state.stack_len < INFER_STACK_CAP {
			idx := state.stack_len
			state.source_stack[idx] = source
			state.target_stack[idx] = target
			state.source_key_stack[idx] = RELATER_KEY_UNSET
			state.target_key_stack[idx] = RELATER_KEY_UNSET
			state.stack_len = idx + 1
			pushed = true
			if state.stack_len >= 2 {
				if (state.expanding_flags & 1) == 0 &&
					is_deeply_nested_type(c, source, state.source_stack[:state.stack_len], 2, state.source_key_stack[:state.stack_len]) {
					state.expanding_flags |= 1
				}
				if (state.expanding_flags & 2) == 0 &&
					is_deeply_nested_type(c, target, state.target_stack[:state.stack_len], 2, state.target_key_stack[:state.stack_len]) {
					state.expanding_flags |= 2
				}
			}
		} else {
			state.hit_depth_limit = true
		}
	}

	state.depth += 1
	defer {
		state.depth -= 1
		if pushed {
			state.stack_len -= 1
		}
		state.expanding_flags = save_expanding
		_infer_visit_set(state, vkey, state.inference_priority, c.heap_alloc)
		state.inference_priority = min(state.inference_priority, save_inf_prio)
	}

	if state.expanding_flags == 3 {
		state.hit_circular = true
		state.inference_priority = u16(Inference_Priority.Circular)
		return
	}

	// 1b. Same generic type-alias origin (`StateCreator<unknown, [], ..., U>` vs `StateCreator<T, [], Mos, T>`):
	//     infer directly from matching alias type arguments respecting alias parameter variance
	//     (matching `tsgo` `inferFromTypes` for matching `aliasSymbol`)!
	if source >= ct.TYPE_FIRST_DYNAMIC && target >= ct.TYPE_FIRST_DYNAMIC &&
		c.variance_cache.alias_origins.count > 0 && len(c.variance_cache.stack) == 0 {
		if _try_infer_from_same_alias_origin(c, state, source, target) {
			return
		}
	}

	// 2. Target is Union (`T | Promise<T>`, `T | undefined`, etc.).
	if t_kind == .Union {
		_infer_to_union(c, state, source, target)
		return
	}

	// 3. Target is Intersection (`T & { tag: string }` or `A & B`).
	if t_kind == .Intersection {
		_infer_to_intersection(c, state, source, target)
		return
	}

	// 4. Source is Union against non-union target: distribute inference over each member!
	if s_kind == .Union {
		u := ct.store_union(&c.store, source)
		if u != nil && len(u.types) > 0 {
			m_stack: [16]ct.Type_Id = ---
			m_copy, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
			if len(m_copy) == len(u.types) {
				defer if m_heap {
					delete(m_copy, c.heap_alloc)
				}
				// Symmetric to `_infer_to_union`: if `target` is a nominal class/interface `.Object`
				// and at least one union constituent `m` nominally matches `target`'s declaration
				// (e.g. `Ok<A, E> | Err<A, E>` vs `Ok<T, E>`), infer only from matching/derived
				// constituents so disjoint sibling classes cannot pollute inference structurally!
				has_nom_match := false
				if t_kind == .Object && len(m_copy) > 1 {
					for m in m_copy {
						if _object_matches_target_decl(c, m, target) {
							has_nom_match = true
							break
						}
					}
				}
				for m in m_copy {
					if state.hit_depth_limit {
						break
					}
					if has_nom_match && !_object_matches_or_extends_target_decl(c, m, target) {
						continue
					}
					_infer_from_types(c, state, m, target)
				}
			}
		}
		return
	}

	// 5. Target is Mapped type (Reverse Homomorphic Mapped Type Inference!).
	if t_kind == .Mapped {
		_infer_to_mapped_type(c, state, source, target)
		return
	}

	// 6. Target is Template_Literal (`` `${A}/${B}` ``, `` `on${Capitalize<E>}` ``!).
	if t_kind == .Template_Literal {
		_infer_to_template_literal(c, state, source, target)
		return
	}

	// 7. Target is String_Mapping (`Capitalize<E>`, `Uppercase<E>`, `Lowercase<E>`, `Uncapitalize<E>`).
	if t_kind == .String_Mapping {
		_infer_to_string_mapping(c, state, source, target)
		return
	}

	// 8. Target is Conditional type.
	if t_kind == .Conditional {
		_infer_to_conditional_type(c, state, source, target)
		return
	}

	// 9. Target is Index (`keyof T`): infer `{ [k in source]: unknown }` or direct `keyof S -> keyof T`.
	if t_kind == .Index {
		if ti := ct.store_index_type(&c.store, target); ti != nil {
			if s_kind == .Index {
				if si := ct.store_index_type(&c.store, source); si != nil {
					save_c := state.contravariant
					state.contravariant = !state.contravariant
					_infer_from_types(c, state, si.target, ti.target)
					state.contravariant = save_c
					return
				}
			}
			// Infer `{ [k]: unknown }` contravariantly for literal / unique symbol keys against `keyof T`
			// with `Literal_Keyof` priority (e.g. `bar('a', 'b')` -> `{ a: unknown } & { b: unknown }`,
			// `value?.foo('a')` -> `{ a: unknown }`), never overriding higher-priority `Direct` candidates!
			key_atom := str.ATOM_NONE
			has_key := false
			if lit := ct.store_literal(&c.store, source); lit != nil {
				if lit.kind == .String {
					key_atom = lit.str_atom
					has_key = true
				} else if lit.kind == .Number {
					key_atom = intern_str(c, lit.raw_text)
					has_key = true
				}
			} else if s_kind == .Unique_Symbol {
				key_atom = _unique_symbol_key_atom(c, source)
				has_key = key_atom != str.ATOM_NONE
			}
			if has_key && key_atom != str.ATOM_NONE {
				synth_obj, obj_err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
				if obj_err == nil {
					single_prop := [1]ct.Prop_Info{{
						name    = key_atom,
						type_id = ct.TYPE_UNKNOWN,
					}}
					_ = ct.object_freeze_members(&c.store, synth_obj, single_prop[:], nil, nil, nil, nil)
					save_c := state.contravariant
					save_p := state.priority
					save_top := state.top_level
					state.contravariant = !state.contravariant
					state.priority |= u16(Inference_Priority.Literal_Keyof)
					state.top_level = false
					_infer_from_types(c, state, synth_obj, ti.target)
					state.contravariant = save_c
					state.priority = save_p
					state.top_level = save_top
				}
			}
		}
		return
	}

	// 10. Target is Tuple (including variadic tuples `[...T]`, `[A, ...T, Z]`, `[...T, ...U]`).
	if t_kind == .Tuple {
		_infer_to_tuple(c, state, source, target)
		return
	}

	// 11. Array<S> / Tuple / Array-constrained Type_Parameter vs Array<T> / ReadonlyArray<T>.
	if t_el, _, t_is_arr := get_array_element_type(c, target); t_is_arr {
		save_top := state.top_level
		state.top_level = false
		defer state.top_level = save_top
		if s_el, _, s_is_arr := get_array_element_type(c, source); s_is_arr {
			_infer_from_types(c, state, s_el, t_el)
			return
		}
		if s_kind == .Tuple {
			_infer_from_types(c, state, _tuple_element_union(c, source), t_el)
			return
		}
		if s_kind == .Type_Parameter {
			if s_con := get_base_constraint_type(c, source); s_con != ct.TYPE_NONE && s_con != source {
				if s_el, _, s_is_arr := get_array_element_type(c, s_con); s_is_arr {
					_infer_from_types(c, state, s_el, t_el)
					return
				}
				if _is_tuple_constraint(c, s_con) {
					// Preserve `T[number]` for generic tuple `T` (e.g. `ZodEnum<T extends [string, ...string[]]>`
					// `new Set(this._def.values)` -> `Set<T[number]>`)!
					elem_ia, _ := ct.make_indexed_access_type(&c.store, source, ct.TYPE_NUMBER)
					_infer_from_types(c, state, elem_ia, t_el)
					return
				}
			}
		}
		// Primitives (e.g. `"z"` with apparent `String[number]: string`) must NEVER infer
		// against `Array<T>` / `ReadonlyArray<T>` (`nestedTypeVariableInfersLiteral.ts`)!
		if (sh.flags & ct.TYPE_FLAGS_PRIMITIVE) != {} {
			return
		}
	}

	// 11a. Higher-order Indexed_Access vs Indexed_Access (`A[B]` vs `T[K]` -> infer `A -> T`, `B -> K`).
	if t_kind == .Indexed_Access && s_kind == .Indexed_Access {
		sia := ct.store_indexed_access(&c.store, source)
		tia := ct.store_indexed_access(&c.store, target)
		if sia != nil && tia != nil {
			s_obj, s_idx := sia.object_type, sia.index_type
			t_obj, t_idx := tia.object_type, tia.index_type
			save_top := state.top_level
			state.top_level = false
			_infer_from_types(c, state, s_obj, t_obj)
			_infer_from_types(c, state, s_idx, t_idx)
			state.top_level = save_top
			return
		}
	}

	// 11b. Array<S> / Tuple / Array-constrained Type_Parameter vs Iterable<T>.
	if t_iter_el, t_is_iter := _direct_iterable_type_arg(c, target); t_is_iter {
		save_top := state.top_level
		state.top_level = false
		defer state.top_level = save_top
		if s_el, _, s_is_arr := get_array_element_type(c, source); s_is_arr {
			_infer_from_types(c, state, s_el, t_iter_el)
			return
		}
		if s_kind == .Tuple {
			_infer_from_types(c, state, _tuple_element_union(c, source), t_iter_el)
			return
		}
		if s_kind == .Type_Parameter {
			if s_con := get_base_constraint_type(c, source); s_con != ct.TYPE_NONE && s_con != source {
				if s_el, _, s_is_arr := get_array_element_type(c, s_con); s_is_arr {
					_infer_from_types(c, state, s_el, t_iter_el)
					return
				}
				if _is_tuple_constraint(c, s_con) {
					elem_ia, _ := ct.make_indexed_access_type(&c.store, source, ct.TYPE_NUMBER)
					_infer_from_types(c, state, elem_ia, t_iter_el)
					return
				}
			}
		}
	}

	// 12. Object vs Object (Type_Reference with variance, call/construct signatures, properties, indexers).
	if t_kind == .Object {
		if s_kind == .Conditional {
			if con := get_conditional_base_constraint(c, source); con != ct.TYPE_NONE && con != source && con != ct.TYPE_UNKNOWN && con != ct.TYPE_ANY && con != ct.TYPE_ERROR && con != ct.TYPE_NEVER {
				_infer_from_types(c, state, con, target)
				return
			}
		}
		if s_kind == .Type_Parameter || s_kind == .Substitution {
			con := get_base_constraint_type(c, source_in)
			if con == ct.TYPE_NONE || con == source_in || con == ct.TYPE_UNKNOWN || con == ct.TYPE_ANY || con == ct.TYPE_ERROR || con == ct.TYPE_NEVER {
				con = get_base_constraint_type(c, source)
			}
			if con != ct.TYPE_NONE && con != source && con != source_in && con != ct.TYPE_UNKNOWN && con != ct.TYPE_ANY && con != ct.TYPE_ERROR && con != ct.TYPE_NEVER {
				_infer_from_types(c, state, con, target)
				return
			}
		}
		_infer_to_object(c, state, source, target)
		return
	}
}

// Return true iff both `source` and `target` are nominal object types originating from the same
// class/interface declaration (e.g. `Ok<number, string>` vs `Ok<T, E>`).
@(private = "file", require_results)
_object_matches_target_decl :: proc(c: ^Checker, source, target: ct.Type_Id) -> bool {
	if source < ct.TYPE_FIRST_DYNAMIC || target < ct.TYPE_FIRST_DYNAMIC {
		return false
	}
	sh := ct.store_header(&c.store, source)
	th := ct.store_header(&c.store, target)
	if sh == nil || th == nil || sh.kind != .Object || th.kind != .Object {
		return false
	}
	sobj := ct.store_object(&c.store, source)
	tobj := ct.store_object(&c.store, target)
	if sobj == nil || tobj == nil {
		return false
	}
	t_is_ref := .Reference in th.object_flags
	t_target := tobj.target if t_is_ref else (target if th.symbol != binder.SYMBOL_ID_NONE else ct.TYPE_NONE)
	t_sym := th.symbol
	if t_sym == binder.SYMBOL_ID_NONE && t_target != ct.TYPE_NONE {
		if tth := ct.store_header(&c.store, t_target); tth != nil {
			t_sym = tth.symbol
		}
	}
	s_sym := sh.symbol
	if s_sym == binder.SYMBOL_ID_NONE && sobj.target != ct.TYPE_NONE {
		if sth := ct.store_header(&c.store, sobj.target); sth != nil {
			s_sym = sth.symbol
		}
	}
	if s_sym == binder.SYMBOL_ID_NONE || t_sym == binder.SYMBOL_ID_NONE {
		return false
	}
	if (sobj.target != ct.TYPE_NONE && sobj.target == t_target) ||
		(sobj.target == ct.TYPE_NONE && t_target != ct.TYPE_NONE && source == t_target) {
		return true
	}
	s_can := binder.get_canonical_symbol(c.pb, s_sym)
	t_can := binder.get_canonical_symbol(c.pb, t_sym)
	return s_can != binder.SYMBOL_ID_NONE && s_can == t_can
}

// Return true iff `source` nominally matches `target`'s declaration or derives from it via `extends`.
@(private = "file", require_results)
_object_matches_or_extends_target_decl :: proc(c: ^Checker, source, target: ct.Type_Id) -> bool {
	if _object_matches_target_decl(c, source, target) {
		return true
	}
	if source < ct.TYPE_FIRST_DYNAMIC || target < ct.TYPE_FIRST_DYNAMIC {
		return false
	}
	sh := ct.store_header(&c.store, source)
	th := ct.store_header(&c.store, target)
	if sh == nil || th == nil || sh.kind != .Object || th.kind != .Object {
		return false
	}
	tobj := ct.store_object(&c.store, target)
	if tobj == nil {
		return false
	}
	t_is_ref := .Reference in th.object_flags
	t_target := tobj.target if t_is_ref else (target if th.symbol != binder.SYMBOL_ID_NONE else ct.TYPE_NONE)
	t_sym := th.symbol
	if t_sym == binder.SYMBOL_ID_NONE && t_target != ct.TYPE_NONE {
		if tth := ct.store_header(&c.store, t_target); tth != nil {
			t_sym = tth.symbol
		}
	}
	if t_sym == binder.SYMBOL_ID_NONE && t_target == ct.TYPE_NONE {
		return false
	}
	t_can := binder.get_canonical_symbol(c.pb, t_sym) if t_sym != binder.SYMBOL_ID_NONE else binder.SYMBOL_ID_NONE
	return _has_uninstantiated_base_or_implements_decl(c, source, t_target, t_can)
}

// =============================================================================
// Union & Intersection Target Inference
// =============================================================================

@(private = "file")
_infer_to_union :: proc(
	c: ^Checker,
	state: ^Inference_State,
	source, target: ct.Type_Id,
) {
	u := ct.store_union(&c.store, target)
	if u == nil || len(u.types) == 0 {
		return
	}
	targets_stack: [16]ct.Type_Id = ---
	targets, targets_heap := _stack_or_heap_copy(u.types, targets_stack[:], c.heap_alloc)
	if len(targets) != len(u.types) {
		return
	}
	defer if targets_heap {
		delete(targets, c.heap_alloc)
	}

	// Split source if it is also a union.
	src_stack: [16]ct.Type_Id = ---
	sources: []ct.Type_Id
	src_heap := false
	if ct.store_kind(&c.store, source) == .Union {
		if su := ct.store_union(&c.store, source); su != nil && len(su.types) > 0 {
			sources, src_heap = _stack_or_heap_copy(su.types, src_stack[:], c.heap_alloc)
		}
	}
	if len(sources) == 0 {
		src_stack[0] = source
		sources = src_stack[:1]
	}
	defer if src_heap {
		delete(sources, c.heap_alloc)
	}

	// Partition `targets` ONCE before looping over `sources` so `_type_mentions_any_info`
	// runs O(|T|) times instead of O(|S| * |T|) on large multi-member unions (e.g. Zod).
	rem_targets_stack: [64]ct.Type_Id = ---
	rem_targets_buf, rt_heap := _stack_or_heap_alloc(ct.Type_Id, rem_targets_stack[:], len(targets), c.heap_alloc)
	if len(rem_targets_buf) != len(targets) {
		return
	}
	defer if rt_heap {
		delete(rem_targets_buf, c.heap_alloc)
	}

	non_infer_stack: [64]ct.Type_Id = ---
	non_infer_buf, ni_heap := _stack_or_heap_alloc(ct.Type_Id, non_infer_stack[:], len(targets), c.heap_alloc)
	if len(non_infer_buf) != len(targets) {
		return
	}
	defer if ni_heap {
		delete(non_infer_buf, c.heap_alloc)
	}

	rem_targets_n := 0
	non_infer_n := 0
	for t in targets {
		if _find_inference_info(state.infos, t) != nil || _type_mentions_any_info(c, t, state.infos, 0) {
			rem_targets_buf[rem_targets_n] = t
			rem_targets_n += 1
		} else {
			non_infer_buf[non_infer_n] = t
			non_infer_n += 1
		}
	}
	rem_targets := rem_targets_buf[:rem_targets_n]
	non_infer_targets := non_infer_buf[:non_infer_n]
	if len(rem_targets) == 0 {
		return
	}

	// Filter out exact/subtype constituents matching non-inferable targets (e.g. `undefined` in `T | undefined`).
	rem_sources_stack: [64]ct.Type_Id = ---
	rem_sources_buf: []ct.Type_Id
	rem_sources: []ct.Type_Id
	rs_heap := false
	if len(non_infer_targets) == 0 {
		rem_sources = sources
	} else {
		rem_sources_buf, rs_heap = _stack_or_heap_alloc(ct.Type_Id, rem_sources_stack[:], len(sources), c.heap_alloc)
		if len(rem_sources_buf) != len(sources) {
			return
		}
		rem_sources_n := 0
		for s in sources {
			matched_exact := false
			for t in non_infer_targets {
				if is_type_identical_to(c, s, t) || is_type_subtype_of(c, s, t) {
					matched_exact = true
					break
				}
			}
			if !matched_exact {
				rem_sources_buf[rem_sources_n] = s
				rem_sources_n += 1
			}
		}
		rem_sources = rem_sources_buf[:rem_sources_n]
	}
	defer if rs_heap {
		delete(rem_sources_buf, c.heap_alloc)
	}
	if len(rem_sources) == 0 {
		return
	}

	// First infer against non-naked structured targets (e.g. `Promise<T>` in `T | Promise<T>`,
	// `() => T` in `T | (() => T)`), tracking which source constituents actually matched a
	// non-naked target. Matching `tsgo` (`inferFromMatchingTypes`), source constituents that
	// matched NO non-naked target (e.g. `number` and `undefined` in `number | (() => number) | undefined`
	// against `T | (() => T)`) MUST be inferred against naked `T` at the CURRENT priority (NOT
	// demoted to `.Naked_Type_Variable`), while sources that DID match a non-naked target only
	// fall back to naked `T` at `.Naked_Type_Variable` priority when nothing was unmatched!
	matched_stack: [64]bool
	matched_flags: []bool
	matched_heap := false
	if len(rem_sources) <= len(matched_stack) {
		matched_flags = matched_stack[:len(rem_sources)]
	} else if mf, m_err := make([]bool, len(rem_sources), c.heap_alloc); m_err == nil {
		matched_flags = mf
		matched_heap = true
	}
	defer if matched_heap {
		delete(matched_flags, c.heap_alloc)
	}

	// Pre-compute whether each source constituent nominally matches (`same_decl`) a non-naked
	// union target (e.g. `Ok<number, string>` vs `Ok<T, E> | Err<T, E>`): if so, only infer
	// against target members sharing that declaration so disjoint sibling classes (`Err<T, E>`)
	// cannot pollute inference via structural method matching!
	nom_stack: [64]bool
	has_nom_match: []bool
	nom_heap := false
	if len(rem_sources) <= len(nom_stack) {
		has_nom_match = nom_stack[:len(rem_sources)]
	} else if nm, nm_err := make([]bool, len(rem_sources), c.heap_alloc); nm_err == nil {
		has_nom_match = nm
		nom_heap = true
	}
	defer if nom_heap {
		delete(has_nom_match, c.heap_alloc)
	}
	if len(rem_targets) > 1 && len(has_nom_match) == len(rem_sources) {
		for s, si in rem_sources {
			if ct.store_kind(&c.store, s) != .Object {
				continue
			}
			for t in rem_targets {
				if _find_inference_info(state.infos, t) == nil && _object_matches_target_decl(c, s, t) {
					has_nom_match[si] = true
					break
				}
			}
		}
	}

	// When inferring from a multi-member union source against a multi-member union target
	// (e.g. `Ok<number, string> | Err<boolean, Error>` vs `Ok<T, E> | Err<T, E>`),
	// collapse all covariant candidates contributed across ALL structured target members
	// into a single union candidate (`T = number | boolean`, `E = string | Error`) rather
	// than leaving separate candidates for `_find_common_supertype` to drop!
	collapse_union_cands := len(rem_sources) > 1 && !state.contravariant
	n_infos := len(state.infos)
	prev_lens_stack: [8]int
	prev_prios_stack: [8]u16
	prev_lens: []int
	prev_prios: []u16
	prev_heap := false
	if collapse_union_cands && n_infos > 0 {
		if n_infos <= len(prev_lens_stack) {
			prev_lens = prev_lens_stack[:n_infos]
			prev_prios = prev_prios_stack[:n_infos]
		} else {
			prev_lens, _ = make([]int, n_infos, c.heap_alloc)
			prev_prios, _ = make([]u16, n_infos, c.heap_alloc)
			prev_heap = true
		}
		for i in 0 ..< min(n_infos, len(prev_lens)) {
			prev_lens[i] = len(state.infos[i].candidates)
			prev_prios[i] = state.infos[i].priority
		}
	}
	defer if prev_heap {
		delete(prev_lens, c.heap_alloc)
		delete(prev_prios, c.heap_alloc)
	}

	naked_count := 0
	for t in rem_targets {
		if state.hit_depth_limit {
			break
		}
		if _find_inference_info(state.infos, t) != nil {
			naked_count += 1
		} else {
			for s, si in rem_sources {
				if state.hit_depth_limit {
					break
				}
				if si < len(has_nom_match) && has_nom_match[si] && !_object_matches_target_decl(c, s, t) {
					continue
				}
				hits_before := state.candidate_hits
				_infer_from_types(c, state, s, t)
				if si < len(matched_flags) && state.candidate_hits > hits_before {
					matched_flags[si] = true
				}
			}
		}
	}
	if collapse_union_cands && len(prev_lens) == n_infos {
		for i in 0 ..< n_infos {
			start := 0 if state.infos[i].priority < prev_prios[i] else prev_lens[i]
			if start < len(state.infos[i].candidates) && len(state.infos[i].candidates) - start > 1 {
				u_cand, _ := ct.make_union(&c.store, state.infos[i].candidates[start:])
				state.infos[i].candidates[start] = u_cand
				resize(&state.infos[i].candidates, start + 1)
			}
		}
	}

	// Then infer against naked type variables:
	// - Any unmatched source constituents infer at current priority so they are never dropped
	//   by candidates inferred from sibling structured targets (e.g. `MaybeGetter<T>`).
	// - When all sources matched structured targets, infer them against naked variables at lower
	//   `.Naked_Type_Variable` priority as a fallback.
	if naked_count > 0 {
		unmatched_stack: [64]ct.Type_Id = ---
		unmatched_buf, um_heap := _stack_or_heap_alloc(ct.Type_Id, unmatched_stack[:], len(rem_sources), c.heap_alloc)
		defer if um_heap {
			delete(unmatched_buf, c.heap_alloc)
		}
		unmatched_n := 0
		if naked_count < len(rem_targets) && len(matched_flags) == len(rem_sources) {
			for s, si in rem_sources {
				if !matched_flags[si] {
					unmatched_buf[unmatched_n] = s
					unmatched_n += 1
				}
			}
		}

		save_p := state.priority
		naked_src := ct.TYPE_NONE
		if naked_count == len(rem_targets) {
			naked_src = rem_sources[0]
			if len(rem_sources) > 1 {
				naked_src, _ = ct.make_union(&c.store, rem_sources)
			}
		} else if unmatched_n > 0 {
			naked_src = unmatched_buf[0]
			if unmatched_n > 1 {
				naked_src, _ = ct.make_union(&c.store, unmatched_buf[:unmatched_n])
			}
			// Do not let a fallback `unknown` from a union target (e.g. `partial: unknown` vs
			// `T | Partial<T> | ((state: T) => ...)`) override concrete `Direct` candidates from
			// sibling positions (e.g. `() => { count: number }` vs `() => T`)!
			if naked_src == ct.TYPE_UNKNOWN {
				state.priority |= u16(Inference_Priority.Naked_Type_Variable)
			}
		} else {
			naked_src = rem_sources[0]
			if len(rem_sources) > 1 {
				naked_src, _ = ct.make_union(&c.store, rem_sources)
			}
			state.priority |= u16(Inference_Priority.Naked_Type_Variable)
		}
		for t in rem_targets {
			if _find_inference_info(state.infos, t) != nil {
				_infer_from_types(c, state, naked_src, t)
			}
		}
		state.priority = save_p
	}
}

@(private = "file")
_infer_to_intersection :: proc(
	c: ^Checker,
	state: ^Inference_State,
	source, target: ct.Type_Id,
) {
	inter := ct.store_intersection(&c.store, target)
	if inter == nil || len(inter.types) == 0 {
		return
	}
	t_stack: [8]ct.Type_Id = ---
	targets, t_heap := _stack_or_heap_copy(inter.types, t_stack[:], c.heap_alloc)
	if len(targets) != len(inter.types) {
		return
	}
	defer if t_heap {
		delete(targets, c.heap_alloc)
	}

	naked_count := 0
	for t in targets {
		if _find_inference_info(state.infos, t) != nil {
			naked_count += 1
		} else {
			_infer_from_types(c, state, source, t)
		}
	}
	if naked_count == 1 {
		save_p := state.priority
		state.priority |= u16(Inference_Priority.Naked_Type_Variable)
		for t in targets {
			if _find_inference_info(state.infos, t) != nil {
				_infer_from_types(c, state, source, t)
			}
		}
		state.priority = save_p
	}
}

// =============================================================================
// Reverse Homomorphic Mapped Type Inference
// =============================================================================

@(private = "file")
_infer_to_mapped_type :: proc(
	c: ^Checker,
	state: ^Inference_State,
	source, target: ct.Type_Id,
) {
	md := _ensure_mapped_template_populated(c, target)
	if md == nil {
		return
	}
	data := md^
	con := data.constraint_type
	if data.mapper != ct.MAPPER_ID_NONE {
		// Resolve constraint if outer params were bound, keeping `keyof T` intact if T is free!
		if ct.store_kind(&c.store, con) != .Index {
			con = instantiate_type(c, con, data.mapper)
		}
	}
	_infer_to_mapped_type_with_constraint(c, state, source, data, con, 0)
}

@(private = "file")
_infer_to_mapped_type_with_constraint :: proc(
	c: ^Checker,
	state: ^Inference_State,
	source: ct.Type_Id,
	data: ct.Mapped_Data,
	con: ct.Type_Id,
	depth: int,
) {
	if con == ct.TYPE_NONE || depth > 4 {
		return
	}
	con_kind := ct.store_kind(&c.store, con)
	if con_kind == .Union {
		if u := ct.store_union(&c.store, con); u != nil {
			m_stack: [8]ct.Type_Id = ---
			members, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
			defer if m_heap {
				delete(members, c.heap_alloc)
			}
			for m in members {
				_infer_to_mapped_type_with_constraint(c, state, source, data, m, depth + 1)
			}
		}
		return
	}
	if con_kind == .Intersection {
		if inter := ct.store_intersection(&c.store, con); inter != nil {
			m_stack: [8]ct.Type_Id = ---
			members, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
			defer if m_heap {
				delete(members, c.heap_alloc)
			}
			for m in members {
				_infer_to_mapped_type_with_constraint(c, state, source, data, m, depth + 1)
			}
		}
		return
	}

	// Case A: Homomorphic `{ [K in keyof T]: Template }` (including `Readonly<A & T>`) -> reverse-infer T!
	if con_kind == .Index {
		if idx := ct.store_index_type(&c.store, con); idx != nil {
			t_param := idx.target
			if data.mapper != ct.MAPPER_ID_NONE {
				t_param = instantiate_type(c, t_param, data.mapper)
			}
			if info := _find_inference_info(state.infos, t_param); info != nil && !info.is_fixed {
				if rev, ok := _reverse_infer_homomorphic_mapped(c, source, data, t_param); ok {
					save_p := state.priority
					save_top := state.top_level
					state.priority |= u16(Inference_Priority.Homomorphic_Mapped_Type)
					state.top_level = false
					_record_candidate(c, state, info, rev)
					state.priority = save_p
					state.top_level = save_top
				}
				// Also infer any OTHER unfixed outer type parameters appearing in the mapped
				// template (e.g. `A` in `Funcs<A, B> = { [K in keyof B]: { fn: (a: A, b: B) => void; thing: B[K] } }`)
				// while temporarily holding `t_param` fixed so we don't perturb its homomorphic inference!
				if len(state.infos) > 1 && ct.store_kind(&c.store, source) == .Object && data.template_type != ct.TYPE_NONE {
					tmpl := instantiate_type(c, data.template_type, data.mapper)
					has_other_unfixed := false
					for &other in state.infos {
						if other.type_param != t_param && !other.is_fixed {
							has_other_unfixed = true
							break
						}
					}
					if has_other_unfixed && tmpl != ct.TYPE_NONE {
						ensure_object_members_resolved(c, source)
						if sobj := ct.store_object(&c.store, source); sobj != nil {
							s_props := ct.object_props(&c.store, sobj)
							if len(s_props) > 0 {
								p_stack: [16]ct.Type_Id = ---
								p_types, p_heap := _stack_or_heap_alloc(ct.Type_Id, p_stack[:], len(s_props), c.heap_alloc)
								defer if p_heap {
									delete(p_types, c.heap_alloc)
								}
								if len(p_types) == len(s_props) {
									for sp, pi in s_props {
										p_types[pi] = sp.type_id
									}
									save_fixed := info.is_fixed
									save_top := state.top_level
									info.is_fixed = true
									state.top_level = false
									for pt_val in p_types {
										_infer_from_types(c, state, pt_val, tmpl)
									}
									info.is_fixed = save_fixed
									state.top_level = save_top
								}
							}
						}
					}
				}
				return
			}
			// Homomorphic mapped type over an intersection containing a free type parameter
			// (e.g. `Readonly<{ x?: boolean } & T>`): reverse-infer `T` using `({ x?: boolean } & T)[K]`.
			if ct.store_kind(&c.store, t_param) == .Intersection {
				if inter := ct.store_intersection(&c.store, t_param); inter != nil {
					m_stack: [8]ct.Type_Id = ---
					members, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
					defer if m_heap {
						delete(members, c.heap_alloc)
					}
					for m in members {
						if info := _find_inference_info(state.infos, m); info != nil && !info.is_fixed {
							if rev, ok := _reverse_infer_homomorphic_mapped(c, source, data, m, t_param); ok {
								save_p := state.priority
								save_top := state.top_level
								state.priority |= u16(Inference_Priority.Homomorphic_Mapped_Type)
								state.top_level = false
								_record_candidate(c, state, info, rev)
								state.priority = save_p
								state.top_level = save_top
							}
						}
					}
				}
				return
			}
		}
	}

	// Case B: `{ [K in KeyParam]: Template }` (e.g. `Record<K, V>` or `Pick<T, K>`).
	if con_kind == .Type_Parameter {
		if k_info := _find_inference_info(state.infos, con); k_info != nil && !k_info.is_fixed {
			keys_t := eval_keyof_type(c, source)
			if (keys_t != ct.TYPE_NEVER && keys_t != ct.TYPE_NONE) ||
				(keys_t == ct.TYPE_NEVER && source == ct.TYPE_NON_PRIMITIVE_OBJECT) {
				save_p := state.priority
				state.priority |= u16(Inference_Priority.Mapped_Type_Constraint)
				_record_candidate(c, state, k_info, keys_t)
				state.priority = save_p
			}
		}
		// Check if `KeyParam` is constrained to `keyof T` or `keyof T | keyof U` (like `Pick<T, K>`).
		if ext_con := get_type_param_constraint(c, con); ext_con != ct.TYPE_NONE {
			ext_k := ct.store_kind(&c.store, ext_con)
			if ext_k == .Index || ext_k == .Union || ext_k == .Intersection {
				_infer_to_mapped_type_with_constraint(c, state, source, data, ext_con, depth + 1)
				return
			}
		}
		// Infer value types union against template (e.g. `Record<K, V>` -> infers `V`!).
		if source == ct.TYPE_ANY {
			tmpl := instantiate_type(c, data.template_type, data.mapper)
			save_top := state.top_level
			state.top_level = false
			_infer_from_types(c, state, ct.TYPE_ANY, tmpl)
			state.top_level = save_top
		} else if ct.store_kind(&c.store, source) == .Object {
			ensure_object_members_resolved(c, source)
			sobj := ct.store_object(&c.store, source)
			s_props := ct.object_props(&c.store, sobj)
			s_idxs := ct.object_index_infos(&c.store, sobj)
			if sobj != nil && (len(s_props) > 0 || len(s_idxs) > 0) {
				vals, v_err := make([dynamic]ct.Type_Id, 0, len(s_props) + len(s_idxs), c.heap_alloc)
				if v_err == nil {
					defer delete(vals)
					for p in s_props {
						_, _ = append(&vals, p.type_id)
					}
					for ii in s_idxs {
						_, _ = append(&vals, ii.value_type)
					}
					val_union, _ := ct.make_union(&c.store, vals[:])
					tmpl := instantiate_type(c, data.template_type, data.mapper)
					save_top := state.top_level
					state.top_level = false
					_infer_from_types(c, state, val_union, tmpl)
					state.top_level = save_top
				}
			}
		}
		return
	}

	// Case C: Concrete index-key mapped type `{ [P in string]: T }` / `Record<number, T>` / `Record<symbol, T>`.
	if con == ct.TYPE_STRING || con == ct.TYPE_NUMBER || con == ct.TYPE_ES_SYMBOL {
		tmpl := instantiate_type(c, data.template_type, data.mapper)
		save_top := state.top_level
		state.top_level = false
		defer state.top_level = save_top
		if source == ct.TYPE_ANY {
			_infer_from_types(c, state, ct.TYPE_ANY, tmpl)
			return
		}
		if s_val, has_idx := _infer_index_value_of_source(c, source, con); has_idx {
			_infer_from_types(c, state, s_val, tmpl)
			return
		}
		if con == ct.TYPE_STRING && ct.store_kind(&c.store, source) == .Object {
			s_owner, s_lazy := _obj_shape_owner(c, source)
			if !_is_named_interface_object(c, s_owner) {
				_infer_object_or_mapped_props_to_string_index(c, state, source, s_owner, s_lazy, tmpl)
			}
		}
	}
}

// Construct a reverse-inferred Object, Array, or Tuple type for `{ [K in keyof T]: Template }`.
// For each property `p: S_p` of `source`, infers the placeholder `T[K]` by matching `S_p` against `Template`!
@(private = "package", require_results)
_reverse_infer_homomorphic_mapped :: proc(
	c: ^Checker,
	source: ct.Type_Id,
	data: ct.Mapped_Data,
	t_param: ct.Type_Id,
	index_owner: ct.Type_Id = ct.TYPE_NONE,
) -> (ct.Type_Id, bool) {
	if c.reverse_infer_depth >= 8 || (c.reverse_infer_depth > 0 && c.reverse_infer_steps >= 256) || c.oom || _probe_budget_exceeded(c) {
		return ct.TYPE_NONE, false
	}
	is_root := c.reverse_infer_depth == 0
	if is_root {
		c.reverse_infer_steps = 0
	}
	c.reverse_infer_depth += 1
	c.reverse_infer_steps += 1
	defer {
		c.reverse_infer_depth -= 1
		if is_root {
			c.reverse_infer_steps = 0
		}
	}

	owner := index_owner if index_owner != ct.TYPE_NONE else t_param
	placeholder, _ := ct.make_indexed_access_type(&c.store, owner, data.type_param)
	tmpl := instantiate_type(c, data.template_type, data.mapper)
	// When `Readonly<A & T>` has `constraint = "x" | keyof T` and `tmpl = (A & T)[K]`,
	// recognize `(A & T)[K]` as the direct placeholder for `t_param` (`T`)!
	if tmpl != placeholder && ct.store_kind(&c.store, tmpl) == .Indexed_Access {
		if tia := ct.store_indexed_access(&c.store, tmpl); tia != nil && tia.index_type == data.type_param &&
			ct.store_kind(&c.store, tia.object_type) == .Intersection {
			if inter := ct.store_intersection(&c.store, tia.object_type); inter != nil {
				for m in inter.types {
					if m == t_param {
						placeholder = tmpl
						break
					}
				}
			}
		}
	}
	is_const_tp := false
	if tpd := ct.store_type_param(&c.store, t_param); tpd != nil {
		is_const_tp = tpd.is_const
	}

	src := source
	// Deferred / lazy `.Mapped` source (e.g. `Readonly<AliasNode>` vs `Readonly<T>`,
	// or `ProcessedParseJSONResultsPluginOptions` vs `Readonly<T>`):
	//   1) O(1) Fast Path: matching identity homomorphic mapped type `{ [P in keyof X]: X[P] }`
	//      with identical modifiers returns `X` directly without materializing `X`!
	//   2) General Fallback: materialize via `resolve_mapped_type` and reverse-infer its shape.
	if ct.store_kind(&c.store, src) == .Mapped {
		if smd := _ensure_mapped_template_populated(c, src); smd != nil {
			sdata := smd^
			if tmpl == placeholder &&
				data.name_type == ct.TYPE_NONE &&
				sdata.name_type == ct.TYPE_NONE &&
				sdata.optional_mod == data.optional_mod &&
				sdata.readonly_mod == data.readonly_mod {
				if s_idx := ct.store_index_type(&c.store, sdata.constraint_type); s_idx != nil {
					if ct.store_kind(&c.store, sdata.template_type) == .Indexed_Access {
						if sia := ct.store_indexed_access(&c.store, sdata.template_type); sia != nil &&
							sia.index_type == sdata.type_param {
							s_target := instantiate_type(c, s_idx.target, sdata.mapper) if sdata.mapper != ct.MAPPER_ID_NONE else s_idx.target
							s_obj := instantiate_type(c, sia.object_type, sdata.mapper) if sdata.mapper != ct.MAPPER_ID_NONE else sia.object_type
							if (sia.object_type == s_idx.target || s_obj == s_target) &&
								s_target != ct.TYPE_NONE && s_target != ct.TYPE_ERROR {
								return s_target, true
							}
						}
					}
				}
			}
		}
		resolved_src := resolve_mapped_type(c, src)
		if resolved_src == src || resolved_src == ct.TYPE_NONE || resolved_src == ct.TYPE_ERROR {
			return ct.TYPE_NONE, false
		}
		src = resolved_src
	}

	// Union source (e.g. from resolving a distributive homomorphic mapped type over a union):
	if ct.store_kind(&c.store, src) == .Union {
		if u := ct.store_union(&c.store, src); u != nil && len(u.types) > 0 {
			m_stack: [8]ct.Type_Id = ---
			m_copy, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
			if len(m_copy) == len(u.types) {
				defer if m_heap {
					delete(m_copy, c.heap_alloc)
				}
				rev_stack: [8]ct.Type_Id = ---
				rev_buf, rev_heap := _stack_or_heap_alloc(ct.Type_Id, rev_stack[:], len(m_copy), c.heap_alloc)
				if len(rev_buf) == len(m_copy) {
					defer if rev_heap {
						delete(rev_buf, c.heap_alloc)
					}
					rev_n := 0
					for m in m_copy {
						if c.reverse_infer_steps >= 256 || c.oom || _probe_budget_exceeded(c) {
							break
						}
						c.reverse_infer_steps += 1
						if rm, ok := _reverse_infer_homomorphic_mapped(c, m, data, t_param, index_owner); ok {
							rev_buf[rev_n] = rm
							rev_n += 1
						}
					}
					if rev_n > 0 {
						res, _ := ct.make_union(&c.store, rev_buf[:rev_n])
						return res, true
					}
				}
			}
		}
		return ct.TYPE_NONE, false
	}

	// Intersection source (e.g. `{ a: string } & { b: string }` against `{ [K in keyof T]: T[K] }`):
	// reverse-infer each constituent and combine as an intersection!
	if ct.store_kind(&c.store, src) == .Intersection {
		if inter := ct.store_intersection(&c.store, src); inter != nil && len(inter.types) > 0 {
			m_stack: [8]ct.Type_Id = ---
			m_copy, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
			if len(m_copy) == len(inter.types) {
				defer if m_heap {
					delete(m_copy, c.heap_alloc)
				}
				rev_stack: [8]ct.Type_Id = ---
				rev_buf, rev_heap := _stack_or_heap_alloc(ct.Type_Id, rev_stack[:], len(m_copy), c.heap_alloc)
				if len(rev_buf) == len(m_copy) {
					defer if rev_heap {
						delete(rev_buf, c.heap_alloc)
					}
					rev_n := 0
					for m in m_copy {
						if c.reverse_infer_steps >= 256 || c.oom || _probe_budget_exceeded(c) {
							break
						}
						c.reverse_infer_steps += 1
						if rm, ok := _reverse_infer_homomorphic_mapped(c, m, data, t_param); ok {
							rev_buf[rev_n] = rm
							rev_n += 1
						}
					}
					if rev_n > 0 {
						res, _ := ct.make_intersection(&c.store, rev_buf[:rev_n])
						return res, true
					}
				}
			}
		}
		return ct.TYPE_NONE, false
	}

	// Array source: reverse-infer element type.
	if s_el, s_ro, s_is_arr := get_array_element_type(c, src); s_is_arr {
		rev_el, ok := _reverse_infer_single_prop(c, s_el, tmpl, placeholder, is_const_tp)
		if !ok {
			return ct.TYPE_NONE, false
		}
		out_ro := s_ro && data.readonly_mod != .Add
		return make_array_type(c, rev_el, out_ro), true
	}

	// Tuple source: reverse-infer each element type.
	if ct.store_kind(&c.store, src) == .Tuple {
		st := ct.store_tuple(&c.store, src)
		if st == nil {
			return ct.TYPE_NONE, false
		}
		n := len(st.elem_types)
		se_stack: [8]ct.Type_Id = ---
		sf_stack: [8]ct.Tuple_Elem_Flags = ---
		s_elems, se_heap := _stack_or_heap_copy(st.elem_types, se_stack[:], c.heap_alloc)
		s_flags, sf_heap := _stack_or_heap_copy(st.elem_flags, sf_stack[:], c.heap_alloc)
		if len(s_elems) != n || len(s_flags) != n {
			if se_heap {
				delete(s_elems, c.heap_alloc)
			}
			if sf_heap {
				delete(s_flags, c.heap_alloc)
			}
			return ct.TYPE_NONE, false
		}
		defer {
			if se_heap {
				delete(s_elems, c.heap_alloc)
			}
			if sf_heap {
				delete(s_flags, c.heap_alloc)
			}
		}
		s_ro := st.is_readonly

		for el, i in s_elems {
			if c.reverse_infer_steps >= 256 || c.oom || _probe_budget_exceeded(c) {
				return ct.TYPE_NONE, false
			}
			c.reverse_infer_steps += 1
			rev_el, ok := _reverse_infer_single_prop(c, el, tmpl, placeholder, is_const_tp)
			if !ok {
				return ct.TYPE_NONE, false
			}
			s_elems[i] = rev_el
			if data.optional_mod == .Add && (.Optional in s_flags[i]) {
				s_flags[i] = {.Required}
			}
		}
		out_ro := s_ro && data.readonly_mod != .Add
		return eval_tuple_type(c, s_elems, s_flags, nil, out_ro), true
	}

	// Object source: reverse-infer each property & string index signature.
	if ct.store_kind(&c.store, src) != .Object {
		return ct.TYPE_NONE, false
	}
	ensure_object_members_resolved(c, src)
	sobj := ct.store_object(&c.store, src)
	s_props := ct.object_props(&c.store, sobj)
	s_idxs := ct.object_index_infos(&c.store, sobj)
	if sobj == nil || (len(s_props) == 0 && len(s_idxs) == 0) {
		return ct.TYPE_NONE, false
	}

	ps_stack: [16]ct.Prop_Info = ---
	props_snap, ps_heap := _stack_or_heap_copy(s_props, ps_stack[:], c.heap_alloc)
	if len(props_snap) != len(s_props) {
		return ct.TYPE_NONE, false
	}
	defer if ps_heap {
		delete(props_snap, c.heap_alloc)
	}

	is_stack: [4]ct.Index_Info = ---
	idx_snap, is_heap := _stack_or_heap_copy(s_idxs, is_stack[:], c.heap_alloc)
	if len(idx_snap) != len(s_idxs) {
		return ct.TYPE_NONE, false
	}
	defer if is_heap {
		delete(idx_snap, c.heap_alloc)
	}

	rev_id, r_err := ct.make_object_type(&c.store, {.Anonymous, .Reverse_Mapped, .Members_Resolved, .Base_Types_Resolved})
	if r_err != nil {
		return ct.TYPE_NONE, false
	}
	mb_mark := member_builder_push(c)
	defer member_builder_pop(c, mb_mark)

	any_resolved := false
	for p in props_snap {
		if c.reverse_infer_steps >= 256 || c.oom || _probe_budget_exceeded(c) {
			break
		}
		c.reverse_infer_steps += 1
		rev_t, ok := _reverse_infer_single_prop(c, p.type_id, tmpl, placeholder, is_const_tp)
		if ok {
			any_resolved = true
		} else {
			rev_t = ct.TYPE_UNKNOWN
		}
		pf := p.flags & {.Optional, .Readonly}
		if data.optional_mod == .Add {
			pf -= {.Optional}
		}
		if data.readonly_mod == .Add {
			pf -= {.Readonly}
		}
		member_builder_add_prop(c, mb_mark, ct.Prop_Info{
			name    = p.name,
			type_id = rev_t,
			flags   = pf,
		})
	}

	for ii in idx_snap {
		if c.reverse_infer_steps >= 256 || c.oom || _probe_budget_exceeded(c) {
			break
		}
		c.reverse_infer_steps += 1
		rev_v, ok := _reverse_infer_single_prop(c, ii.value_type, tmpl, placeholder, is_const_tp)
		if ok {
			any_resolved = true
		} else {
			rev_v = ct.TYPE_UNKNOWN
		}
		member_builder_add_index_info(c, mb_mark, ct.Index_Info{
			key_type    = ii.key_type,
			value_type  = rev_v,
			is_readonly = ii.is_readonly && data.readonly_mod != .Add,
		})
	}

	if !any_resolved {
		return ct.TYPE_NONE, false
	}
	member_builder_freeze(c, rev_id, mb_mark)
	return rev_id, true
}

@(private = "file", require_results)
_reverse_infer_single_prop :: proc(
	c: ^Checker,
	src_prop_type, template_type, placeholder: ct.Type_Id,
	is_const_param: bool = false,
) -> (ct.Type_Id, bool) {
	if template_type != placeholder && ct.store_kind(&c.store, src_prop_type) == .Union {
		if u := ct.store_union(&c.store, src_prop_type); u != nil && len(u.types) > 1 {
			m_stack: [16]ct.Type_Id = ---
			members, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
			if len(members) != len(u.types) {
				if m_heap {
					delete(members, c.heap_alloc)
				}
				c.oom = true
				return ct.TYPE_NONE, false
			}
			defer if m_heap {
				delete(members, c.heap_alloc)
			}
			res_stack: [16]ct.Type_Id = ---
			res_buf, res_heap := _stack_or_heap_alloc(ct.Type_Id, res_stack[:], len(members), c.heap_alloc)
			if len(res_buf) != len(members) {
				if res_heap {
					delete(res_buf, c.heap_alloc)
				}
				c.oom = true
				return ct.TYPE_NONE, false
			}
			defer if res_heap {
				delete(res_buf, c.heap_alloc)
			}
			res_n := 0
			for m in members {
				if c.reverse_infer_steps >= 256 || c.oom || _probe_budget_exceeded(c) {
					break
				}
				c.reverse_infer_steps += 1
				if r, ok := _reverse_infer_single_prop(c, m, template_type, placeholder, is_const_param); ok {
					res_buf[res_n] = r
					res_n += 1
				}
			}
			if res_n > 0 {
				if res_n == 1 {
					return res_buf[0], true
				}
				combined, _ := ct.make_union(&c.store, res_buf[:res_n])
				return combined, true
			}
		}
	}

	sub_info := [1]Inference_Info{
		{
			type_param     = placeholder,
			priority       = INFERENCE_PRIORITY_MAX,
			top_level      = true,
			is_const_param = is_const_param,
			implied_arity  = -1,
		},
	}
	sub_info[0].candidates, _ = make([dynamic]ct.Type_Id, 0, 2, c.heap_alloc)
	sub_info[0].contra_candidates, _ = make([dynamic]ct.Type_Id, 0, 2, c.heap_alloc)
	defer {
		delete(sub_info[0].candidates)
		delete(sub_info[0].contra_candidates)
	}

	_infer_types_entry(c, sub_info[:], src_prop_type, template_type, u16(Inference_Priority.Direct), false)
	if !_info_has_candidates(&sub_info[0]) {
		return ct.TYPE_NONE, false
	}
	res := _resolve_inference_info(c, &sub_info[0], nil, sub_info[:])
	if res == ct.TYPE_NONE {
		return ct.TYPE_NONE, false
	}
	if is_const_param {
		return ct.get_regular_type(&c.store, res), true
	}
	return widen_fresh_type(c, res), true
}

// =============================================================================
// Template Literal & Intrinsic String Mapping Inference
// =============================================================================

@(private = "file")
_infer_to_template_literal :: proc(
	c: ^Checker,
	state: ^Inference_State,
	source, target: ct.Type_Id,
) {
	ttpl := ct.store_template_literal(&c.store, target)
	if ttpl == nil || len(ttpl.texts) == 0 {
		return
	}
	t_texts, e1 := make([]string, len(ttpl.texts), c.heap_alloc)
	t_types, e2 := make([]ct.Type_Id, len(ttpl.types), c.heap_alloc)
	if e1 != nil || e2 != nil {
		delete(t_texts, c.heap_alloc)
		delete(t_types, c.heap_alloc)
		return
	}
	defer {
		delete(t_texts, c.heap_alloc)
		delete(t_types, c.heap_alloc)
	}
	copy(t_texts, ttpl.texts)
	copy(t_types, ttpl.types)

	save_top := state.top_level
	state.top_level = false
	defer state.top_level = save_top

	// Case A: Source is a concrete String_Literal (e.g. `"users/42"` against `` `${A}/${B}` ``,
	// or `"onClick"` against `` `on${Capitalize<E>}` ``)!
	if lit := ct.store_literal(&c.store, source); lit != nil && lit.kind == .String {
		text := lit.raw_text
		prefix := t_texts[0]
		suffix := t_texts[len(t_texts) - 1]
		if !strings.has_prefix(text, prefix) || !strings.has_suffix(text, suffix) {
			return
		}
		if len(text) < len(prefix) + len(suffix) {
			return
		}
		pos := len(prefix)
		end := len(text) - len(suffix)
		n_holes := len(t_types)

		for i in 0 ..< n_holes {
			piece := ""
			if i == n_holes - 1 {
				piece = text[pos:end]
				pos = end
			} else {
				sep := t_texts[i + 1]
				if len(sep) > 0 {
					idx := strings.index(text[pos:end], sep)
					if idx < 0 {
						return
					}
					piece = text[pos : pos + idx]
					pos += idx + len(sep)
				} else {
					if h_lit := ct.store_literal(&c.store, t_types[i]); h_lit != nil && h_lit.kind == .String {
						if !strings.has_prefix(text[pos:end], h_lit.raw_text) {
							return
						}
						piece = h_lit.raw_text
						pos += len(h_lit.raw_text)
					} else {
						if pos >= end {
							return
						}
						_, r_len := utf8.decode_rune_in_string(text[pos:end])
						if r_len <= 0 {
							r_len = 1
						}
						piece = text[pos : pos + r_len]
						pos += r_len
					}
				}
			}
			piece_t := _convert_template_piece_for_target(c, piece, t_types[i], state.infos)
			_infer_from_types(c, state, piece_t, t_types[i])
		}
		return
	}

	// Case B: Source is also a Template_Literal with matching static segments.
	if ct.store_kind(&c.store, source) == .Template_Literal {
		stpl := ct.store_template_literal(&c.store, source)
		if stpl != nil && len(stpl.texts) == len(t_texts) && len(stpl.types) == len(t_types) {
			if !strings.has_prefix(stpl.texts[0], t_texts[0]) ||
				!strings.has_suffix(stpl.texts[len(stpl.texts) - 1], t_texts[len(t_texts) - 1]) {
				return
			}
			for i in 1 ..< len(t_texts) - 1 {
				if stpl.texts[i] != t_texts[i] {
					return
				}
			}
			s_types, st_err := make([]ct.Type_Id, len(stpl.types), c.heap_alloc)
			if st_err != nil {
				return
			}
			defer delete(s_types, c.heap_alloc)
			copy(s_types, stpl.types)
			for i in 0 ..< len(t_types) {
				_infer_from_types(c, state, s_types[i], t_types[i])
			}
		}
	}
}

// Convert a matched template substring into a number/boolean/bigint literal when inferring
// to a type parameter constrained to `number`/`boolean`/`bigint`, else string literal.
@(private = "file", require_results)
_convert_template_piece_for_target :: proc(
	c: ^Checker,
	piece: string,
	hole: ct.Type_Id,
	infos: []Inference_Info,
) -> ct.Type_Id {
	if info := _find_inference_info(infos, hole); info != nil {
		if con := get_type_param_constraint(c, info.type_param); con != ct.TYPE_NONE {
			cf := ct.store_flags(&c.store, con)
			if (.String not_in cf) {
				if (cf & ct.TYPE_FLAGS_NUMBER_LIKE) != {} {
					if v, ok := _parse_ts_number_str(piece); ok {
						nl, _ := ct.make_number_literal(&c.store, v)
						return nl
					}
				} else if (cf & ct.TYPE_FLAGS_BOOLEAN_LIKE) != {} {
					if piece == "true" {
						return ct.TYPE_TRUE
					}
					if piece == "false" {
						return ct.TYPE_FALSE
					}
				} else if (cf & ct.TYPE_FLAGS_BIGINT_LIKE) != {} {
					if _is_ts_bigint_str(piece) {
						atom := intern_str(c, piece)
						bl, _ := ct.make_bigint_literal(&c.store, atom, piece)
						return bl
					}
				}
			}
		}
	}
	atom := intern_str(c, piece)
	sl, _ := ct.make_string_literal(&c.store, atom, piece)
	return sl
}

// Invert intrinsic `Capitalize<E>`, `Uncapitalize<E>`, `Uppercase<E>`, `Lowercase<E>`
// during template/string literal inference where unambiguous!
@(private = "file")
_infer_to_string_mapping :: proc(
	c: ^Checker,
	state: ^Inference_State,
	source, target: ct.Type_Id,
) {
	sm := ct.store_string_mapping(&c.store, target)
	if sm == nil {
		return
	}
	kind := sm.kind
	inner := sm.target

	// Matching two String_Mappings of the same kind (e.g. `Capitalize<S>` -> `Capitalize<T>`).
	if ct.store_kind(&c.store, source) == .String_Mapping {
		if ssm := ct.store_string_mapping(&c.store, source); ssm != nil && ssm.kind == kind {
			_infer_from_types(c, state, ssm.target, inner)
			return
		}
	}

	// Concrete string literal inversion (e.g. `"Click"` against `Capitalize<E>` -> `E = "click"`).
	if lit := ct.store_literal(&c.store, source); lit != nil && lit.kind == .String {
		piece := lit.raw_text
		// Verify `piece` is actually in the image of `kind`!
		if transform_string_by_mapping(c, kind, piece) != piece {
			return
		}
		inverted := piece
		switch kind {
		case .Capitalize:
			inverted = transform_string_by_mapping(c, .Uncapitalize, piece)
		case .Uppercase:
			inverted = transform_string_by_mapping(c, .Lowercase, piece)
		case .Uncapitalize, .Lowercase:
			inverted = piece
		}
		atom := intern_str(c, inverted)
		inv_lit, _ := ct.make_string_literal(&c.store, atom, inverted)
		_infer_from_types(c, state, inv_lit, inner)
	}
}

// =============================================================================
// Variadic Tuple Inference
// =============================================================================

@(private = "file")
_infer_to_tuple :: proc(
	c: ^Checker,
	state: ^Inference_State,
	source, target: ct.Type_Id,
) {
	tt := ct.store_tuple(&c.store, target)
	if tt == nil {
		return
	}
	t_len := len(tt.elem_types)
	t_elems, e1 := make([]ct.Type_Id, t_len, c.heap_alloc)
	t_flags, e2 := make([]ct.Tuple_Elem_Flags, t_len, c.heap_alloc)
	if e1 != nil || e2 != nil {
		delete(t_elems, c.heap_alloc)
		delete(t_flags, c.heap_alloc)
		return
	}
	defer {
		delete(t_elems, c.heap_alloc)
		delete(t_flags, c.heap_alloc)
	}
	copy(t_elems, tt.elem_types)
	copy(t_flags, tt.elem_flags)

	save_top := state.top_level
	state.top_level = false
	defer state.top_level = save_top

	// Source is Array<S> against single variadic `[...T]` or rest `[...T[]]`.
	if s_el, _, s_is_arr := get_array_element_type(c, source); s_is_arr {
		if t_len == 1 {
			if .Variadic in t_flags[0] {
				_infer_from_types(c, state, source, t_elems[0])
				return
			}
			if .Rest in t_flags[0] {
				_infer_from_types(c, state, s_el, t_elems[0])
				return
			}
		}
		return
	}

	if ct.store_kind(&c.store, source) != .Tuple {
		return
	}
	st := ct.store_tuple(&c.store, source)
	if st == nil {
		return
	}
	s_len := len(st.elem_types)
	s_ro := st.is_readonly
	s_elems, se1 := make([]ct.Type_Id, s_len, c.heap_alloc)
	s_flags, se2 := make([]ct.Tuple_Elem_Flags, s_len, c.heap_alloc)
	if se1 != nil || se2 != nil {
		delete(s_elems, c.heap_alloc)
		delete(s_flags, c.heap_alloc)
		return
	}
	defer {
		delete(s_elems, c.heap_alloc)
		delete(s_flags, c.heap_alloc)
	}
	copy(s_elems, st.elem_types)
	copy(s_flags, st.elem_flags)

	// Locate first and last non-fixed (Rest/Variadic) indices in target.
	start_fixed := 0
	for start_fixed < t_len && (.Rest not_in t_flags[start_fixed]) && (.Variadic not_in t_flags[start_fixed]) {
		start_fixed += 1
	}
	end_fixed := 0
	for end_fixed < t_len - start_fixed &&
		(.Rest not_in t_flags[t_len - 1 - end_fixed]) &&
		(.Variadic not_in t_flags[t_len - 1 - end_fixed]) {
		end_fixed += 1
	}

	// Case 1: Fixed target tuple (no rest/variadic elements).
	if start_fixed == t_len {
		n := min(s_len, t_len)
		for i in 0 ..< n {
			_infer_from_types(c, state, s_elems[i], t_elems[i])
		}
		return
	}

	// Infer leading fixed prefix.
	pre_n := min(start_fixed, s_len)
	for i in 0 ..< pre_n {
		_infer_from_types(c, state, s_elems[i], t_elems[i])
	}

	// Infer trailing fixed suffix.
	if s_len >= start_fixed + end_fixed {
		for j in 0 ..< end_fixed {
			si := s_len - end_fixed + j
			ti := t_len - end_fixed + j
			_infer_from_types(c, state, s_elems[si], t_elems[ti])
		}
	}

	mid_start := min(start_fixed, s_len)
	mid_end := min(s_len, max(mid_start, s_len - end_fixed))
	mid_count := t_len - start_fixed - end_fixed

	// Case 2: Single variadic/rest element in middle (`[...T]`, `[A, ...T]`, `[...T, Z]`, `[A, ...T, Z]`).
	if mid_count == 1 {
		mid_t := t_elems[start_fixed]
		mid_f := t_flags[start_fixed]
		if .Variadic in mid_f {
			save_p := state.priority
			if end_fixed > 0 && (.Optional in t_flags[t_len - 1]) {
				state.priority |= u16(Inference_Priority.Speculative_Tuple)
			}
			if mid_end - mid_start == 1 && (.Variadic in s_flags[mid_start]) {
				_infer_from_types(c, state, s_elems[mid_start], mid_t)
			} else {
				slice_tup := eval_tuple_type(c, s_elems[mid_start:mid_end], s_flags[mid_start:mid_end], nil, s_ro)
				_infer_from_types(c, state, slice_tup, mid_t)
			}
			state.priority = save_p
		} else if .Rest in mid_f {
			if mid_end > mid_start {
				u, _ := ct.make_union(&c.store, s_elems[mid_start:mid_end])
				_infer_from_types(c, state, u, mid_t)
			}
		}
		return
	}

	// Case 3: Two adjacent variadic elements `[...T, ...U]` where T has a known fixed-tuple constraint arity.
	if mid_count == 2 && (.Variadic in t_flags[start_fixed]) && (.Variadic in t_flags[start_fixed + 1]) {
		if t_info := _find_inference_info(state.infos, t_elems[start_fixed]); t_info != nil {
			arity := t_info.implied_arity
			if arity < 0 {
				if con := get_type_param_constraint(c, t_info.type_param); con != ct.TYPE_NONE && ct.store_kind(&c.store, con) == .Tuple {
					if ctup := ct.store_tuple(&c.store, con); ctup != nil &&
						(.Rest not_in ctup.combined_flags) && (.Variadic not_in ctup.combined_flags) {
						arity = int(ctup.fixed_length)
					}
				}
			}
			if arity >= 0 && mid_start + arity <= mid_end {
				split := mid_start + arity
				left_tup := eval_tuple_type(c, s_elems[mid_start:split], s_flags[mid_start:split], nil, s_ro)
				right_tup := eval_tuple_type(c, s_elems[split:mid_end], s_flags[split:mid_end], nil, s_ro)
				_infer_from_types(c, state, left_tup, t_elems[start_fixed])
				_infer_from_types(c, state, right_tup, t_elems[start_fixed + 1])
			}
		}
	}
}

// =============================================================================
// Conditional & Object / Signature / Variance-Aware Type_Reference Inference
// =============================================================================

@(private = "file")
_infer_to_conditional_type :: proc(
	c: ^Checker,
	state: ^Inference_State,
	source, target: ct.Type_Id,
) {
	src_cond := ct.TYPE_NONE
	if ct.store_kind(&c.store, source) == .Conditional {
		src_cond = source
	} else if ct.store_kind(&c.store, source) == .Intersection {
		if inter := ct.store_intersection(&c.store, source); inter != nil && len(inter.types) > 0 {
			tc_match := ct.store_conditional(&c.store, target)
			fallback_cond := ct.TYPE_NONE
			for m in inter.types {
				if ct.store_kind(&c.store, m) == .Conditional {
					if tc_match != nil && tc_match.decl != binder.NODE_REF_NONE {
						if sc_m := ct.store_conditional(&c.store, m); sc_m != nil && sc_m.decl == tc_match.decl {
							src_cond = m
							break
						}
					}
					if fallback_cond == ct.TYPE_NONE {
						fallback_cond = m
					}
				}
			}
			if src_cond == ct.TYPE_NONE {
				src_cond = fallback_cond
			}
		}
	}

	if src_cond != ct.TYPE_NONE {
		sc := ct.store_conditional(&c.store, src_cond)
		tc := ct.store_conditional(&c.store, target)
		if sc != nil && tc != nil {
			s_cond := sc^
			t_cond := tc^
			s_check := instantiate_type(c, s_cond.check_type, s_cond.mapper)
			t_check := instantiate_type(c, t_cond.check_type, t_cond.mapper)
			s_ext := instantiate_type(c, s_cond.extends_type, s_cond.mapper)
			t_ext := instantiate_type(c, t_cond.extends_type, t_cond.mapper)
			_infer_from_types(c, state, s_check, t_check)
			_infer_from_types(c, state, s_ext, t_ext)
			_infer_from_types(c, state, get_conditional_true_type(c, src_cond), get_conditional_true_type(c, target))
			_infer_from_types(c, state, get_conditional_false_type(c, src_cond), get_conditional_false_type(c, target))
			return
		}
	}

	t_true := get_conditional_true_type(c, target)
	t_false := get_conditional_false_type(c, target)
	save_p := state.priority
	if state.contravariant {
		state.priority |= u16(Inference_Priority.Contravariant_Conditional)
	}
	has_both := t_true != ct.TYPE_NONE && t_true != ct.TYPE_NEVER && t_false != ct.TYPE_NONE && t_false != ct.TYPE_NEVER
	true_is_naked := has_both && _find_inference_info(state.infos, t_true) != nil
	false_is_naked := has_both && _find_inference_info(state.infos, t_false) != nil
	if t_true != ct.TYPE_NONE {
		if true_is_naked && !false_is_naked {
			state.priority |= u16(Inference_Priority.Naked_Type_Variable)
		}
		_infer_from_types(c, state, source, t_true)
		state.priority = save_p | (u16(Inference_Priority.Contravariant_Conditional) if state.contravariant else 0)
	}
	if t_false != ct.TYPE_NONE {
		if false_is_naked && !true_is_naked {
			state.priority |= u16(Inference_Priority.Naked_Type_Variable)
		}
		_infer_from_types(c, state, source, t_false)
	}
	state.priority = save_p
}

@(private = "file", require_results)
_has_uninstantiated_base_or_implements_decl :: proc(
	c: ^Checker,
	start_obj: ct.Type_Id,
	want_target: ct.Type_Id,
	want_can: binder.Symbol_Id,
) -> bool {
	sh := ct.store_header(&c.store, start_obj)
	if sh == nil || sh.kind != .Object {
		return false
	}
	start_decl := start_obj
	if .Reference in sh.object_flags {
		if sobj := ct.store_object(&c.store, start_obj); sobj != nil && sobj.target != ct.TYPE_NONE {
			start_decl = sobj.target
		} else {
			return false
		}
	} else if sh.symbol == binder.SYMBOL_ID_NONE {
		return false
	}

	queue: [16]ct.Type_Id = ---
	q_head := 0
	q_tail := 1
	queue[0] = start_decl

	for q_head < q_tail {
		cur := queue[q_head]
		q_head += 1

		ch := ct.store_header(&c.store, cur)
		if ch == nil || ch.kind != .Object {
			continue
		}
		if (.Members_Resolved not_in ch.object_flags) && ch.symbol != binder.SYMBOL_ID_NONE {
			ensure_object_members_resolved(c, cur)
		}
		bobj := ct.store_object(&c.store, cur)
		if bobj != nil {
			bases := ct.object_base_types(&c.store, bobj)
			n_bases := len(bases)
			for bi in 0 ..< n_bases {
				raw_b := ct.object_base_types(&c.store, ct.store_object(&c.store, cur))[bi]
				if raw_b == ct.TYPE_NONE {
					continue
				}
				bh := ct.store_header(&c.store, raw_b)
				if bh == nil || bh.kind != .Object {
					continue
				}
				next_decl := raw_b
				if .Reference in bh.object_flags {
					if bo := ct.store_object(&c.store, raw_b); bo != nil && bo.target != ct.TYPE_NONE {
						next_decl = bo.target
					}
				}
				if next_decl == want_target && want_target != ct.TYPE_NONE {
					return true
				}
				if want_can != binder.SYMBOL_ID_NONE {
					nh := ct.store_header(&c.store, next_decl)
					if nh != nil && nh.symbol != binder.SYMBOL_ID_NONE &&
						binder.get_canonical_symbol(c.pb, nh.symbol) == want_can {
						return true
					}
				}
				if q_tail < len(queue) {
					seen := false
					for qi in 0 ..< q_tail {
						if queue[qi] == next_decl {
							seen = true
							break
						}
					}
					if !seen {
						queue[q_tail] = next_decl
						q_tail += 1
					}
				}
			}
		}
	}
	return false
}

// Walk `start_obj`'s instantiated `extends` chain (matching `tsgo`'s `getBaseTypes`; never
// walking class `implements` clauses) to find an instantiation matching `(want_target, want_can)`
// with `want_arg_count` type arguments.
@(private = "file", require_results)
_find_instantiated_base_or_implements :: proc(
	c: ^Checker,
	start_obj: ct.Type_Id,
	want_target: ct.Type_Id,
	want_can: binder.Symbol_Id,
	want_arg_count: int,
) -> ct.Type_Id {
	if (want_target == ct.TYPE_NONE && want_can == binder.SYMBOL_ID_NONE) ||
		!_has_uninstantiated_base_or_implements_decl(c, start_obj, want_target, want_can) {
		return ct.TYPE_NONE
	}

	queue: [16]ct.Type_Id = ---
	q_head := 0
	q_tail := 1
	queue[0] = start_obj

	for q_head < q_tail {
		cur := queue[q_head]
		q_head += 1

		ch := ct.store_header(&c.store, cur)
		if ch == nil || ch.kind != .Object {
			continue
		}
		base_owner := cur
		ref_mapper := ct.MAPPER_ID_NONE
		if .Reference in ch.object_flags {
			if cobj := ct.store_object(&c.store, cur); cobj != nil && cobj.target != ct.TYPE_NONE {
				base_owner = cobj.target
				ensure_object_members_resolved(c, base_owner)
				ref_mapper = _build_base_ref_mapper(c, cur, base_owner)
			} else {
				continue
			}
		} else if ch.symbol != binder.SYMBOL_ID_NONE {
			ensure_object_members_resolved(c, base_owner)
		} else {
			continue
		}

		// 1. Walk `extends` base types.
		if bobj := ct.store_object(&c.store, base_owner); bobj != nil {
			n_bases := len(ct.object_base_types(&c.store, bobj))
			for bi in 0 ..< n_bases {
				raw_b := ct.object_base_types(&c.store, ct.store_object(&c.store, base_owner))[bi]
				if raw_b == ct.TYPE_NONE || raw_b == cur {
					continue
				}
				inst_b := instantiate_type(c, raw_b, ref_mapper) if ref_mapper != ct.MAPPER_ID_NONE else raw_b
				if inst_b == ct.TYPE_NONE || inst_b == start_obj {
					continue
				}
				if _matches_nominal_with_arity(c, inst_b, want_target, want_can, want_arg_count) {
					return inst_b
				}
				if q_tail < len(queue) {
					seen := false
					for qi in 0 ..< q_tail {
						if queue[qi] == inst_b {
							seen = true
							break
						}
					}
					if !seen {
						queue[q_tail] = inst_b
						q_tail += 1
					}
				}
			}
		}
	}
	return ct.TYPE_NONE
}

@(private = "file", require_results)
_matches_nominal_with_arity :: proc(
	c: ^Checker,
	cand: ct.Type_Id,
	want_target: ct.Type_Id,
	want_can: binder.Symbol_Id,
	want_arg_count: int,
) -> bool {
	bh := ct.store_header(&c.store, cand)
	if bh == nil || bh.kind != .Object {
		return false
	}
	ib_obj := ct.store_object(&c.store, cand)
	if ib_obj == nil {
		return false
	}
	ib_sym := bh.symbol
	if ib_sym == binder.SYMBOL_ID_NONE && ib_obj.target != ct.TYPE_NONE {
		if ibth := ct.store_header(&c.store, ib_obj.target); ibth != nil {
			ib_sym = ibth.symbol
		}
	}
	ib_can := binder.get_canonical_symbol(c.pb, ib_sym) if ib_sym != binder.SYMBOL_ID_NONE else binder.SYMBOL_ID_NONE
	matches := (ib_obj.target != ct.TYPE_NONE && ib_obj.target == want_target) ||
		(ib_obj.target == ct.TYPE_NONE && want_target != ct.TYPE_NONE && cand == want_target) ||
		(ib_can != binder.SYMBOL_ID_NONE && ib_can == want_can)
	if !matches {
		return false
	}
	b_raw_args := ct.object_type_args(&c.store, ib_obj)
	if len(b_raw_args) == 0 && ib_obj.target == ct.TYPE_NONE {
		b_raw_args = ct.object_type_params(&c.store, ib_obj)
	}
	return len(b_raw_args) == want_arg_count
}

@(private = "file")
_infer_to_object :: proc(
	c: ^Checker,
	state: ^Inference_State,
	source, target: ct.Type_Id,
) {
	sh := ct.store_header(&c.store, source)
	th := ct.store_header(&c.store, target)
	if sh == nil || th == nil {
		return
	}
	source_kind := sh.kind

	save_top := state.top_level
	state.top_level = false
	defer state.top_level = save_top

	// 1. Generic Type_Reference & raw generic shell matching (`Foo<S...>` vs `Foo<T...>`,
	//    including raw declared class/interface shells from `new GenericClass(...)` whose
	//    constructor `sig.return_type` carries params in `object_type_params` rather than
	//    `.Reference` `object_type_args`, AND bidirectional `extends`/`implements` chains)
	//    respecting variance BEFORE forcing `ensure_object_members_resolved`!
	if source_kind == .Object {
		sobj := ct.store_object(&c.store, source)
		tobj := ct.store_object(&c.store, target)
		t_is_ref := .Reference in th.object_flags
		t_type_args := ct.object_type_args(&c.store, tobj) if t_is_ref else ct.object_type_params(&c.store, tobj)
		if sobj != nil && tobj != nil && len(t_type_args) > 0 {
			t_target := tobj.target if t_is_ref else target
			t_type_args_len := len(t_type_args)
			t_sym := th.symbol
			if t_sym == binder.SYMBOL_ID_NONE && t_target != ct.TYPE_NONE {
				if tth := ct.store_header(&c.store, t_target); tth != nil {
					t_sym = tth.symbol
				}
			}
			t_can := binder.get_canonical_symbol(c.pb, t_sym) if t_sym != binder.SYMBOL_ID_NONE else binder.SYMBOL_ID_NONE

			s_is_ref := .Reference in sh.object_flags
			s_target := sobj.target if s_is_ref else (source if sh.symbol != binder.SYMBOL_ID_NONE else ct.TYPE_NONE)
			s_sym := sh.symbol
			if s_sym == binder.SYMBOL_ID_NONE && sobj.target != ct.TYPE_NONE {
				if sth := ct.store_header(&c.store, sobj.target); sth != nil {
					s_sym = sth.symbol
				}
			}
			s_can := binder.get_canonical_symbol(c.pb, s_sym) if s_sym != binder.SYMBOL_ID_NONE else binder.SYMBOL_ID_NONE

			same_decl := (sobj.target != ct.TYPE_NONE && sobj.target == t_target) ||
				(sobj.target == ct.TYPE_NONE && t_target != ct.TYPE_NONE && source == t_target) ||
				(s_can != binder.SYMBOL_ID_NONE && s_can == t_can)

			s_raw_args := ct.object_type_args(&c.store, sobj)
			if len(s_raw_args) == 0 && sobj.target == ct.TYPE_NONE {
				if s_tps := ct.object_type_params(&c.store, sobj); len(s_tps) > 0 {
					s_raw_args = s_tps
				}
			}

			if same_decl && len(s_raw_args) == t_type_args_len {
				_infer_matching_nominal_type_args(c, state, s_raw_args, t_type_args, t_sym)
				return
			}

			// Walk `source`'s `extends`/`implements` chain to find `target` (`Sub<A> -> Super<T>`).
			if !same_decl {
				// `PromiseLike<S>` <-> `Promise<T>`: `interface Promise<T>` in `lib.es5.d.ts` does not
				// nominally `extends PromiseLike<T>`, so match their single type argument directly
				// (essential for `await Promise.all(...)` Pass 0 contextual return inference!).
				if c.global_promise_sym != binder.SYMBOL_ID_NONE && c.global_promise_like_sym != binder.SYMBOL_ID_NONE &&
					len(s_raw_args) == 1 && t_type_args_len == 1 &&
					((s_sym == c.global_promise_like_sym && t_sym == c.global_promise_sym) ||
						(s_sym == c.global_promise_sym && t_sym == c.global_promise_like_sym)) {
					_infer_from_types(c, state, s_raw_args[0], t_type_args[0])
					return
				}
				// Fast-skip `PromiseLike<X>` -> unrelated target that is neither `Promise`/`PromiseLike`
				// nor has a `then` property (avoids walking base chains and all target members on async returns).
				if c.global_promise_like_sym != binder.SYMBOL_ID_NONE &&
					s_sym == c.global_promise_like_sym &&
					t_sym != c.global_promise_sym && t_sym != c.global_promise_like_sym {
					t_base_owner, _ := _obj_shape_owner(c, target)
					if tb_obj := ct.store_object(&c.store, t_base_owner); tb_obj != nil &&
						len(ct.object_call_sigs(&c.store, tb_obj)) == 0 &&
						len(ct.object_construct_sigs(&c.store, tb_obj)) == 0 &&
						len(ct.object_index_infos(&c.store, tb_obj)) == 0 {
						if _, has_then := ct.object_find_prop(&c.store, tb_obj, c.atom_then); !has_then {
							return
						}
					}
				}
				if inst_b := _find_instantiated_base_or_implements(c, source, t_target, t_can, t_type_args_len); inst_b != ct.TYPE_NONE {
					if ib_obj := ct.store_object(&c.store, inst_b); ib_obj != nil {
						ib_args := ct.object_type_args(&c.store, ib_obj)
						if len(ib_args) == 0 && ib_obj.target == ct.TYPE_NONE {
							ib_args = ct.object_type_params(&c.store, ib_obj)
						}
						if len(ib_args) == t_type_args_len {
							_infer_matching_nominal_type_args(c, state, ib_args, t_type_args, t_sym)
							return
						}
					}
					_infer_from_types(c, state, inst_b, target)
					return
				}
				// Walk `target`'s `extends`/`implements` chain to find `source` (Pass 0 return-type
				// inference `SuperInterface<DB, TB, O> -> ImplClass<DB', TB', O'>`, e.g.
				// `return new SelectQueryBuilderImpl(props)` against `SelectQueryBuilder<DB, TB, O>`!).
				if len(s_raw_args) > 0 {
					if inst_t_base := _find_instantiated_base_or_implements(c, target, s_target, s_can, len(s_raw_args)); inst_t_base != ct.TYPE_NONE &&
						could_contain_type_variables(c, inst_t_base) {
						if it_obj := ct.store_object(&c.store, inst_t_base); it_obj != nil {
							it_args := ct.object_type_args(&c.store, it_obj)
							if len(it_args) == 0 && it_obj.target == ct.TYPE_NONE {
								it_args = ct.object_type_params(&c.store, it_obj)
							}
							if len(it_args) == len(s_raw_args) {
								_infer_matching_nominal_type_args(c, state, s_raw_args, it_args, s_sym)
								return
							}
						}
						_infer_from_types(c, state, source, inst_t_base)
						return
					}
				}
			}
		}
	}

	if !could_contain_type_variables(c, target) {
		return
	}
	t_owner, t_lazy := _obj_shape_owner(c, target)
	if !t_lazy && !could_contain_type_variables(c, target) {
		return
	}
	tobj := ct.store_object(&c.store, t_owner)
	if tobj == nil {
		return
	}

	s_owner := source
	s_lazy := false
	if source_kind == .Object {
		s_owner, s_lazy = _obj_shape_owner(c, source)
		// Fast-skip `PromiseLike<X>` -> unrelated anonymous/concrete target with no `then`, call/construct, or index sigs.
		if c.global_promise_like_sym != binder.SYMBOL_ID_NONE {
			s_oh := ct.store_header(&c.store, s_owner)
			t_oh := ct.store_header(&c.store, t_owner)
			if s_oh != nil && s_oh.symbol == c.global_promise_like_sym &&
				(t_oh == nil || (t_oh.symbol != c.global_promise_sym && t_oh.symbol != c.global_promise_like_sym)) &&
				len(ct.object_call_sigs(&c.store, tobj)) == 0 &&
				len(ct.object_construct_sigs(&c.store, tobj)) == 0 &&
				len(ct.object_index_infos(&c.store, tobj)) == 0 {
				if _, has_then := ct.object_find_prop(&c.store, tobj, c.atom_then); !has_then {
					return
				}
			}
		}
		// Match tsgo `typesDefinitelyUnrelated` (inference.go:715): skip structural inference
		// between object types with disjoint discriminant properties (e.g. `{ kind: 'b', data: [1, 2] }`
		// vs `{ kind: 'a', data: T }` in a discriminated union target!).
		if sobj_d := ct.store_object(&c.store, s_owner); sobj_d != nil &&
			ct.are_object_props_discriminant_disjoint(&c.store, sobj_d, tobj, true) {
			return
		}
	}
	t_ref_mapper := ct.MAPPER_ID_NONE
	s_ref_mapper := ct.MAPPER_ID_NONE

	// 2. Call signatures (`(x: S) => R1` vs `(x: T) => R2`, contravariant in parameters, covariant in return/predicate!).
	t_call_n := len(ct.object_call_sigs(&c.store, tobj))
	if t_call_n > 0 {
		if s_lazy {
			s_call_n := len(ct.object_call_sigs(&c.store, ct.store_object(&c.store, s_owner)))
			if s_call_n > 0 {
				for i in 0 ..< t_call_n {
					raw_t_sig := ct.object_call_sigs(&c.store, ct.store_object(&c.store, t_owner))[i]
					t_sig_id := _instantiate_ref_sig(c, target, t_owner, raw_t_sig, false, &t_ref_mapper) if t_lazy else raw_t_sig
					s_idx := max(s_call_n - t_call_n + i, 0)
					raw_s_sig := ct.object_call_sigs(&c.store, ct.store_object(&c.store, s_owner))[s_idx]
					s_sig_id := _instantiate_ref_sig(c, source, s_owner, raw_s_sig, false, &s_ref_mapper)
					_infer_from_signature(c, state, s_sig_id, t_sig_id)
				}
			}
		} else {
			sbuf: _Sig_Buf
			defer _sig_buf_destroy(&sbuf)
			_collect_signatures_buf(c, source, false, &sbuf)
			s_sigs := _sig_buf_slice(&sbuf)
			if len(s_sigs) > 0 {
				for i in 0 ..< t_call_n {
					raw_t_sig := ct.object_call_sigs(&c.store, ct.store_object(&c.store, t_owner))[i]
					t_sig_id := _instantiate_ref_sig(c, target, t_owner, raw_t_sig, false, &t_ref_mapper) if t_lazy else raw_t_sig
					s_idx := max(len(s_sigs) - t_call_n + i, 0)
					_infer_from_signature(c, state, s_sigs[s_idx], t_sig_id)
				}
			}
		}
	}

	// 3. Construct signatures (`new (...args: S) => R1` vs `new (...args: T) => R2`).
	// For an intersection of constructors (e.g. stacked mixins `MixinCtor & BaseCtor`),
	// collect construct signatures from the outermost/first constructible constituent so
	// `InstanceType<MixinCtor & BaseCtor>` preserves the outer mixin's added members
	// rather than falling back to the innermost base class signature!
	t_ctor_n := len(ct.object_construct_sigs(&c.store, ct.store_object(&c.store, t_owner)))
	if t_ctor_n > 0 {
		if s_lazy {
			s_ctor_n := len(ct.object_construct_sigs(&c.store, ct.store_object(&c.store, s_owner)))
			if s_ctor_n > 0 {
				for i in 0 ..< t_ctor_n {
					raw_t_sig := ct.object_construct_sigs(&c.store, ct.store_object(&c.store, t_owner))[i]
					t_sig_id := _instantiate_ref_sig(c, target, t_owner, raw_t_sig, true, &t_ref_mapper) if t_lazy else raw_t_sig
					s_idx := max(s_ctor_n - t_ctor_n + i, 0)
					raw_s_sig := ct.object_construct_sigs(&c.store, ct.store_object(&c.store, s_owner))[s_idx]
					s_sig_id := _instantiate_ref_sig(c, source, s_owner, raw_s_sig, true, &s_ref_mapper)
					_infer_from_signature(c, state, s_sig_id, t_sig_id)
				}
			}
		} else {
			sbuf: _Sig_Buf
			defer _sig_buf_destroy(&sbuf)
			if source_kind == .Intersection {
				_ = _collect_first_intersection_construct_sigs(c, source, &sbuf)
			} else {
				_collect_signatures_buf(c, source, true, &sbuf)
			}
			s_sigs := _sig_buf_slice(&sbuf)
			if len(s_sigs) > 0 {
				for i in 0 ..< t_ctor_n {
					raw_t_sig := ct.object_construct_sigs(&c.store, ct.store_object(&c.store, t_owner))[i]
					t_sig_id := _instantiate_ref_sig(c, target, t_owner, raw_t_sig, true, &t_ref_mapper) if t_lazy else raw_t_sig
					s_idx := max(len(s_sigs) - t_ctor_n + i, 0)
					_infer_from_signature(c, state, s_sigs[s_idx], t_sig_id)
				}
			}
		}
	}

	// 4. Structural properties (lazily resolve ONLY properties present on BOTH source and target,
	//    and iterate over the smaller property set when `source` is a concrete/ref object!).
	t_prop_n := len(ct.object_props(&c.store, ct.store_object(&c.store, t_owner)))
	if t_prop_n > 0 {
		s_prop_n := len(ct.object_props(&c.store, ct.store_object(&c.store, s_owner))) if source_kind == .Object else -1
		if source_kind == .Object && s_prop_n >= 0 && t_prop_n > 8 && s_prop_n < t_prop_n && !is_global_this_type(c, s_owner) {
			for i in 0 ..< s_prop_n {
				sp_shape := ct.object_props(&c.store, ct.store_object(&c.store, s_owner))[i]
				tp_ptr, has_t := ct.object_find_prop(&c.store, ct.store_object(&c.store, t_owner), sp_shape.name)
				if !has_t {
					continue
				}
				tp := tp_ptr^
				if t_lazy {
					if inst_tp, ok := get_instantiated_property_of_ref(c, target, sp_shape.name); ok {
						tp = inst_tp
					}
				}
				sp := sp_shape
				if s_lazy {
					if inst_sp, ok := get_instantiated_property_of_ref(c, source, sp_shape.name); ok {
						sp = inst_sp
					}
				}
				s_pt := sp.type_id
				t_pt := tp.type_id
				if .Optional in sp.flags {
					s_pt = _strip_undefined_for_infer(c, s_pt)
				}
				if .Optional in tp.flags {
					t_pt = _strip_undefined_for_infer(c, t_pt)
				}
				_infer_from_types(c, state, s_pt, t_pt)
			}
		} else {
			for i in 0 ..< t_prop_n {
				tp_shape := ct.object_props(&c.store, ct.store_object(&c.store, t_owner))[i]
				sp: ct.Prop_Info
				found: bool
				if s_lazy {
					if _, has_s_shape := ct.object_find_prop(&c.store, ct.store_object(&c.store, s_owner), tp_shape.name); has_s_shape {
						sp, found = get_instantiated_property_of_ref(c, source, tp_shape.name)
					} else if t_prop_n <= 8 {
						// Preserve `Function` / `Object` fallback (e.g. `{ toString(): T }`) without penalizing giant targets.
						sp, found = get_property_of_type(c, source, tp_shape.name)
					}
				} else {
					sp, found = get_property_of_type(c, source, tp_shape.name)
				}
				if !found {
					continue
				}
				tp := tp_shape
				if t_lazy {
					if inst_tp, ok := get_instantiated_property_of_ref(c, target, tp_shape.name); ok {
						tp = inst_tp
					}
				}
				s_pt := sp.type_id
				t_pt := tp.type_id
				if .Optional in sp.flags {
					s_pt = _strip_undefined_for_infer(c, s_pt)
				}
				if .Optional in tp.flags {
					t_pt = _strip_undefined_for_infer(c, t_pt)
				}
				_infer_from_types(c, state, s_pt, t_pt)
			}
		}
	}

	// 5. Index signatures (`{ [k: string]: T }` against `{ a: number; b: string }`,
	//    `Partial<Record<K, V>>`, lazy `.Mapped`, or `{ [k: string]: S }`).
	t_idx_n := len(ct.object_index_infos(&c.store, ct.store_object(&c.store, t_owner)))
	for i in 0 ..< t_idx_n {
		t_idx := ct.object_index_infos(&c.store, ct.store_object(&c.store, t_owner))[i]
		if t_lazy {
			if t_ref_mapper == ct.MAPPER_ID_NONE {
				t_ref_mapper = _build_base_ref_mapper(c, target, t_owner)
			}
			if t_ref_mapper != ct.MAPPER_ID_NONE {
				t_idx.key_type = instantiate_type(c, t_idx.key_type, t_ref_mapper)
				t_idx.value_type = instantiate_type(c, t_idx.value_type, t_ref_mapper)
			}
		}
		if source == ct.TYPE_ANY {
			_infer_from_types(c, state, ct.TYPE_ANY, t_idx.value_type)
		} else if s_val, has_idx := _infer_index_value_of_source(c, source, t_idx.key_type); has_idx {
			_infer_from_types(c, state, s_val, t_idx.value_type)
		} else if t_idx.key_type == ct.TYPE_STRING {
			// Named interfaces (e.g. `ArrayLike<T>`) have NO implicit string index signature in TS;
			// do NOT infer their properties (like `length: number`) into `{ [k: string]: T }`!
			if !_is_named_interface_object(c, s_owner) {
				_infer_object_or_mapped_props_to_string_index(c, state, source, s_owner, s_lazy, t_idx.value_type)
			}
		}
	}
}

// Look up the index value type of `source` for `key_type` during generic inference,
// including numeric index signatures of `.Tuple` types (e.g. `as const` tuples against
// `ArrayLike<T>` / `{ [n: number]: T }` / `Record<number, T>`), tuple-constrained
// `Type_Parameter`s (preserving `T[number]`), branded/template string indexers whose
// `key_type` is assignable to `key_type` (including on named interfaces), and
// intersections/unions containing them.
@(private = "file", require_results)
_infer_index_value_of_source :: proc(
	c: ^Checker,
	source, key_type: ct.Type_Id,
) -> (ct.Type_Id, bool) {
	if s_val, has_idx := get_index_value_of_type(c, source, key_type); has_idx {
		return s_val, true
	}
	if key_type == ct.TYPE_NUMBER {
		if s_val, ok := _infer_tuple_number_index_value(c, source, 0); ok {
			return s_val, true
		}
	}
	return _infer_assignable_index_value(c, source, key_type, 0)
}

// Collect index signature values from `source` whose key type is assignable to `key_type`
// (e.g. branded string keys `string & { __tag: 'event' }` or template literal keys against
// `{ [s: string]: T }`, including on named interfaces like `AdjacencyMap`).
@(private = "file", require_results)
_infer_assignable_index_value :: proc(
	c: ^Checker,
	source, key_type: ct.Type_Id,
	depth: int,
) -> (ct.Type_Id, bool) {
	if depth >= 8 || source == ct.TYPE_NONE || key_type == ct.TYPE_NONE {
		return ct.TYPE_NONE, false
	}
	h := ct.store_header(&c.store, source)
	if h == nil {
		return ct.TYPE_NONE, false
	}
	#partial switch h.kind {
	case .Object:
		s_owner, s_lazy := _obj_shape_owner(c, source)
		ensure_object_members_resolved(c, s_owner)
		sobj := ct.store_object(&c.store, s_owner)
		if sobj == nil {
			return ct.TYPE_NONE, false
		}
		s_idx_n := len(ct.object_index_infos(&c.store, sobj))
		if s_idx_n == 0 {
			return ct.TYPE_NONE, false
		}
		// For anonymous objects with both regular properties and branded/template indexers,
		// defer to `_infer_object_or_mapped_props_to_string_index` so regular properties are
		// unioned alongside the assignable-key indexers!
		if key_type == ct.TYPE_STRING && !_is_named_interface_object(c, s_owner) && len(ct.object_props(&c.store, sobj)) > 0 {
			return ct.TYPE_NONE, false
		}
		vals_stack: [8]ct.Type_Id = ---
		vals_n := 0
		vals_dyn: [dynamic]ct.Type_Id
		defer if vals_dyn.allocator.procedure != nil {
			delete(vals_dyn)
		}
		s_ref_mapper := ct.MAPPER_ID_NONE
		for ii in 0 ..< s_idx_n {
			s_idx := ct.object_index_infos(&c.store, ct.store_object(&c.store, s_owner))[ii]
			if s_lazy {
				if s_ref_mapper == ct.MAPPER_ID_NONE {
					s_ref_mapper = _build_base_ref_mapper(c, source, s_owner)
				}
				if s_ref_mapper != ct.MAPPER_ID_NONE {
					s_idx.key_type = instantiate_type(c, s_idx.key_type, s_ref_mapper)
					s_idx.value_type = instantiate_type(c, s_idx.value_type, s_ref_mapper)
				}
			}
			if s_idx.key_type == ct.TYPE_NONE || s_idx.key_type == ct.TYPE_NEVER ||
				s_idx.key_type == ct.TYPE_ANY || s_idx.key_type == ct.TYPE_ERROR {
				continue
			}
			if is_type_assignable_to(c, s_idx.key_type, key_type) {
				if vals_dyn.allocator.procedure != nil {
					_, _ = append(&vals_dyn, s_idx.value_type)
				} else if vals_n < len(vals_stack) {
					vals_stack[vals_n] = s_idx.value_type
					vals_n += 1
				} else {
					vals_dyn, _ = make([dynamic]ct.Type_Id, 0, s_idx_n, c.heap_alloc)
					_, _ = append(&vals_dyn, ..vals_stack[:vals_n])
					_, _ = append(&vals_dyn, s_idx.value_type)
				}
			}
		}
		if vals_dyn.allocator.procedure != nil && len(vals_dyn) > 0 {
			u, _ := ct.make_union(&c.store, vals_dyn[:])
			return u, true
		}
		if vals_n == 1 {
			return vals_stack[0], true
		}
		if vals_n > 1 {
			u, _ := ct.make_union(&c.store, vals_stack[:vals_n])
			return u, true
		}
	case .Intersection:
		inter := ct.store_intersection(&c.store, source)
		if inter == nil || len(inter.types) == 0 {
			return ct.TYPE_NONE, false
		}
		m_stack: [16]ct.Type_Id = ---
		m_copy, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
		defer if m_heap {
			delete(m_copy, c.heap_alloc)
		}
		vals_stack: [16]ct.Type_Id = ---
		vals_n := 0
		for m in m_copy {
			if vt, ok := _infer_assignable_index_value(c, m, key_type, depth + 1); ok && vals_n < len(vals_stack) {
				vals_stack[vals_n] = vt
				vals_n += 1
			}
		}
		if vals_n == 1 {
			return vals_stack[0], true
		}
		if vals_n > 1 {
			u, _ := ct.make_union(&c.store, vals_stack[:vals_n])
			return u, true
		}
	case .Mapped:
		res := resolve_mapped_type(c, source)
		if res != source && res != ct.TYPE_NONE {
			return _infer_assignable_index_value(c, res, key_type, depth + 1)
		}
		if md := _ensure_mapped_template_populated(c, source); md != nil &&
			md.template_type != ct.TYPE_NONE && md.name_type == ct.TYPE_NONE {
			data := md^
			con := data.constraint_type
			if data.mapper != ct.MAPPER_ID_NONE && con != ct.TYPE_NONE {
				con = instantiate_type(c, con, data.mapper)
			}
			if con != ct.TYPE_NONE && con != ct.TYPE_NEVER && con != ct.TYPE_ANY && con != ct.TYPE_ERROR &&
				is_type_assignable_to(c, con, key_type) {
				tmpl := instantiate_type(c, data.template_type, data.mapper) if data.mapper != ct.MAPPER_ID_NONE else data.template_type
				if data.optional_mod == .Add && c.opts.strict_null_checks {
					tmpl, _ = ct.make_union2(&c.store, tmpl, ct.TYPE_UNDEFINED)
				}
				return tmpl, true
			}
		}
	case .Type_Parameter, .Substitution, .Conditional:
		if con := get_base_constraint_type(c, source); con != ct.TYPE_NONE && con != source &&
			con != ct.TYPE_UNKNOWN && con != ct.TYPE_ANY && con != ct.TYPE_ERROR && con != ct.TYPE_NEVER {
			return _infer_assignable_index_value(c, con, key_type, depth + 1)
		}
	}
	return ct.TYPE_NONE, false
}

@(private = "file", require_results)
_infer_tuple_number_index_value :: proc(
	c: ^Checker,
	source: ct.Type_Id,
	depth: int,
) -> (ct.Type_Id, bool) {
	if depth >= 8 || source == ct.TYPE_NONE {
		return ct.TYPE_NONE, false
	}
	h := ct.store_header(&c.store, source)
	if h == nil {
		return ct.TYPE_NONE, false
	}
	#partial switch h.kind {
	case .Tuple:
		return _tuple_element_union(c, source), true
	case .Type_Parameter:
		if s_con := get_base_constraint_type(c, source); s_con != ct.TYPE_NONE && s_con != source {
			if _is_tuple_constraint(c, s_con) {
				elem_ia, _ := ct.make_indexed_access_type(&c.store, source, ct.TYPE_NUMBER)
				return elem_ia, true
			}
			if vt, ok := _infer_tuple_number_index_value(c, s_con, depth + 1); ok {
				return vt, true
			}
		}
	case .Substitution:
		if sub := ct.store_substitution(&c.store, source); sub != nil && sub.base_type != source {
			return _infer_tuple_number_index_value(c, sub.base_type, depth + 1)
		}
	case .Conditional:
		if bc := get_conditional_base_constraint(c, source); bc != ct.TYPE_NONE && bc != source {
			return _infer_tuple_number_index_value(c, bc, depth + 1)
		}
	case .Intersection:
		inter := ct.store_intersection(&c.store, source)
		if inter == nil || len(inter.types) == 0 {
			return ct.TYPE_NONE, false
		}
		m_stack: [16]ct.Type_Id = ---
		members, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
		defer if m_heap {
			delete(members, c.heap_alloc)
		}
		if len(members) != len(inter.types) {
			c.oom = true
			return ct.TYPE_NONE, false
		}
		v_stack: [16]ct.Type_Id = ---
		vals, v_heap := _stack_or_heap_alloc(ct.Type_Id, v_stack[:], len(members), c.heap_alloc)
		defer if v_heap {
			delete(vals, c.heap_alloc)
		}
		if len(vals) != len(members) {
			c.oom = true
			return ct.TYPE_NONE, false
		}
		val_len := 0
		for m in members {
			if vt, ok := _infer_tuple_number_index_value(c, m, depth + 1); ok {
				vals[val_len] = vt
				val_len += 1
			}
		}
		if val_len == 0 {
			return ct.TYPE_NONE, false
		}
		if val_len == 1 {
			return vals[0], true
		}
		res, _ := ct.make_intersection(&c.store, vals[:val_len])
		return res, true
	case .Union:
		u := ct.store_union(&c.store, source)
		if u == nil || len(u.types) == 0 {
			return ct.TYPE_NONE, false
		}
		m_stack: [16]ct.Type_Id = ---
		members, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
		defer if m_heap {
			delete(members, c.heap_alloc)
		}
		if len(members) != len(u.types) {
			c.oom = true
			return ct.TYPE_NONE, false
		}
		v_stack: [16]ct.Type_Id = ---
		vals, v_heap := _stack_or_heap_alloc(ct.Type_Id, v_stack[:], len(members), c.heap_alloc)
		defer if v_heap {
			delete(vals, c.heap_alloc)
		}
		if len(vals) != len(members) {
			c.oom = true
			return ct.TYPE_NONE, false
		}
		val_len := 0
		for m in members {
			if m == ct.TYPE_NEVER {
				continue
			}
			if vt, ok := get_index_value_of_type(c, m, ct.TYPE_NUMBER); ok {
				vals[val_len] = vt
				val_len += 1
			} else if vt2, ok2 := _infer_tuple_number_index_value(c, m, depth + 1); ok2 {
				vals[val_len] = vt2
				val_len += 1
			} else {
				return ct.TYPE_NONE, false
			}
		}
		if val_len == 0 {
			return ct.TYPE_NONE, false
		}
		res, _ := ct.make_union(&c.store, vals[:val_len])
		return res, true
	}
	return ct.TYPE_NONE, false
}

@(private = "file", require_results)
_is_named_interface_object :: proc(c: ^Checker, obj_t: ct.Type_Id) -> bool {
	if obj_t == ct.TYPE_NONE || ct.store_kind(&c.store, obj_t) != .Object {
		return false
	}
	of := ct.store_object_flags(&c.store, obj_t)
	if .Interface in of {
		return true
	}
	if .Reference in of {
		if obj := ct.store_object(&c.store, obj_t); obj != nil && obj.target != ct.TYPE_NONE {
			return .Interface in ct.store_object_flags(&c.store, obj.target)
		}
	}
	return false
}

@(private = "file")
_infer_matching_nominal_type_args :: proc(
	c: ^Checker,
	state: ^Inference_State,
	s_raw_args, t_raw_args: []ct.Type_Id,
	t_sym: binder.Symbol_Id,
) {
	n := len(s_raw_args)
	if n == 0 || n != len(t_raw_args) {
		return
	}
	s_stack: [8]ct.Type_Id = ---
	t_stack: [8]ct.Type_Id = ---
	s_args, s_heap := _stack_or_heap_copy(s_raw_args, s_stack[:], c.heap_alloc)
	t_args, t_heap := _stack_or_heap_copy(t_raw_args, t_stack[:], c.heap_alloc)
	defer {
		if s_heap {
			delete(s_args, c.heap_alloc)
		}
		if t_heap {
			delete(t_args, c.heap_alloc)
		}
	}
	if len(s_args) != n || len(t_args) != n {
		return
	}
	needed_mask: u64 = 0
	for i in 0 ..< n {
		if could_contain_type_variables(c, t_args[i]) {
			if i < 64 {
				needed_mask |= (u64(1) << uint(i))
			} else {
				needed_mask = ~u64(0)
			}
		}
	}
	if needed_mask == 0 {
		return
	}
	variances := get_type_param_variances(c, t_sym, needed_mask)
	for i in 0 ..< n {
		if i < 64 && (needed_mask & (u64(1) << uint(i))) == 0 {
			continue
		}
		save_c := state.contravariant
		save_b := state.bivariant
		if i < len(variances) {
			vf := variances[i]
			if (.Unmeasurable not_in vf) && (.Unreliable not_in vf) {
				base_v := vf & VARIANCE_MASK_BASE
				if base_v == {.Contravariant} {
					state.contravariant = !state.contravariant
				} else if base_v == {} {
					state.bivariant = true
				}
			}
		}
		_infer_from_types(c, state, s_args[i], t_args[i])
		state.contravariant = save_c
		state.bivariant = save_b
	}
}

@(private = "file")
_infer_object_or_mapped_props_to_string_index :: proc(
	c: ^Checker,
	state: ^Inference_State,
	source, s_owner_in: ct.Type_Id,
	s_lazy_in: bool,
	target_val: ct.Type_Id,
) {
	src := source
	s_owner := s_owner_in
	s_lazy := s_lazy_in
	sk := ct.store_kind(&c.store, src)

	if sk == .Mapped {
		resolved := resolve_mapped_type(c, src)
		if resolved != src && resolved != ct.TYPE_NONE && resolved != ct.TYPE_ERROR {
			if s_val, has_idx := get_index_value_of_type(c, resolved, ct.TYPE_STRING); has_idx {
				_infer_from_types(c, state, s_val, target_val)
				return
			}
			src = resolved
			sk = ct.store_kind(&c.store, src)
			if sk == .Object {
				s_owner, s_lazy = _obj_shape_owner(c, src)
			}
		} else {
			// Deferred generic mapped type (e.g. `Partial<Record<K, V>>` or `Record<string, V>`):
			// infer from the mapped type's instantiated template type!
			if smd := _ensure_mapped_template_populated(c, src); smd != nil && smd.template_type != ct.TYPE_NONE {
				tmpl := instantiate_type(c, smd.template_type, smd.mapper) if smd.mapper != ct.MAPPER_ID_NONE else smd.template_type
				if smd.optional_mod == .Add && !c.opts.exact_optional_property_types {
					tmpl = _strip_undefined_for_infer(c, tmpl)
				}
				_infer_from_types(c, state, tmpl, target_val)
			}
			return
		}
	}

	if sk != .Object {
		return
	}
	sobj := ct.store_object(&c.store, s_owner)
	if sobj == nil {
		return
	}
	s_prop_n := len(ct.object_props(&c.store, sobj))
	s_idx_n := len(ct.object_index_infos(&c.store, sobj))
	if s_prop_n == 0 && s_idx_n == 0 {
		return
	}
	vals, v_err := make([dynamic]ct.Type_Id, 0, s_prop_n + s_idx_n, c.heap_alloc)
	if v_err != nil {
		return
	}
	defer delete(vals)

	for pi in 0 ..< s_prop_n {
		sp := ct.object_props(&c.store, ct.store_object(&c.store, s_owner))[pi]
		if s_lazy {
			if inst_sp, ok := get_instantiated_property_of_ref(c, src, sp.name); ok {
				sp = inst_sp
			}
		}
		pt := sp.type_id
		if (.Optional in sp.flags) && !c.opts.exact_optional_property_types {
			pt = _strip_undefined_for_infer(c, pt)
		}
		_, _ = append(&vals, pt)
	}
	s_ref_mapper := ct.MAPPER_ID_NONE
	for ii in 0 ..< s_idx_n {
		idx := ct.object_index_infos(&c.store, ct.store_object(&c.store, s_owner))[ii]
		if s_lazy {
			if s_ref_mapper == ct.MAPPER_ID_NONE {
				s_ref_mapper = _build_base_ref_mapper(c, src, s_owner)
			}
			if s_ref_mapper != ct.MAPPER_ID_NONE {
				idx.key_type = instantiate_type(c, idx.key_type, s_ref_mapper)
				idx.value_type = instantiate_type(c, idx.value_type, s_ref_mapper)
			}
		}
		if idx.key_type == ct.TYPE_STRING || idx.key_type == ct.TYPE_NUMBER ||
			(idx.key_type != ct.TYPE_NONE && idx.key_type != ct.TYPE_NEVER &&
				idx.key_type != ct.TYPE_ANY && idx.key_type != ct.TYPE_ERROR &&
				is_type_assignable_to(c, idx.key_type, ct.TYPE_STRING)) {
			_, _ = append(&vals, idx.value_type)
		}
	}
	if len(vals) > 0 {
		u, _ := ct.make_union(&c.store, vals[:])
		_infer_from_types(c, state, u, target_val)
	}
}

// Infer type arguments for generic signature `src_sig_id` against a target signature `tgt_sig`
// (params, `this`, rest, and optionally return type), validate constraints when requested,
// and return the instantiated signature id.
@(private = "package", require_results)
instantiate_generic_sig_for_target :: proc(
	c: ^Checker,
	src_sig_id: ct.Sig_Id,
	tgt_sig: ^ct.Signature,
	infer_from_return: bool,
	check_constraints: bool,
) -> (ct.Sig_Id, bool) {
	if c.instantiation_depth >= INSTANTIATION_DEPTH_LIMIT || tgt_sig == nil {
		return src_sig_id, false
	}
	ssig := ct.store_signature(&c.store, src_sig_id)
	if ssig == nil || len(ssig.type_params) == 0 {
		return src_sig_id, true
	}
	s := ssig^
	t := tgt_sig^

	c.instantiation_depth += 1
	defer c.instantiation_depth -= 1

	tp_stack: [8]ct.Type_Id = ---
	s_tps, tp_heap := _stack_or_heap_copy(s.type_params, tp_stack[:], c.heap_alloc)
	if len(s_tps) != len(s.type_params) {
		return src_sig_id, false
	}
	defer if tp_heap {
		delete(s_tps, c.heap_alloc)
	}

	n_tp := len(s_tps)
	infos_stack: [8]Inference_Info
	infos: []Inference_Info
	infos_heap := false
	if n_tp <= len(infos_stack) {
		infos = infos_stack[:n_tp]
	} else {
		inf_buf, i_err := make([]Inference_Info, n_tp, c.heap_alloc)
		if i_err != nil {
			return src_sig_id, false
		}
		infos = inf_buf
		infos_heap = true
	}
	defer {
		for &info in infos {
			if info.candidates.allocator.procedure != nil {
				delete(info.candidates)
			}
			if info.contra_candidates.allocator.procedure != nil {
				delete(info.contra_candidates)
			}
		}
		if infos_heap {
			delete(infos, c.heap_alloc)
		}
	}

	for tp, i in s_tps {
		tpd := ct.store_type_param(&c.store, tp)
		is_const := tpd != nil && tpd.is_const
		infos[i] = Inference_Info{
			type_param     = tp,
			priority       = INFERENCE_PRIORITY_MAX,
			top_level      = true,
			is_const_param = is_const,
			prefer_literal = is_const || _type_param_prefers_literal(c, tp),
			implied_arity  = -1,
		}
	}

	// Infer from target `this` parameter and positional parameters (target provides argument types).
	if s.this_param != ct.TYPE_NONE && t.this_param != ct.TYPE_NONE {
		_infer_types_entry(c, infos, t.this_param, s.this_param, u16(Inference_Priority.Direct), false)
	}

	_, s_fixed_total, s_unbounded := _sig_effective_arity(c, &s)
	_, t_fixed_total, t_unbounded := _sig_effective_arity(c, &t)
	param_n := t_fixed_total if s_unbounded else min(s_fixed_total, t_fixed_total)
	for i in 0 ..< param_n {
		sp_t, s_ok := _sig_param_type_at(c, &s, i)
		tp_t, t_ok := _sig_param_type_at(c, &t, i)
		if s_ok && t_ok {
			_infer_types_entry(c, infos, tp_t, sp_t, u16(Inference_Priority.Direct), false)
		}
	}
	if s_unbounded && t_unbounded && len(s.params) > 0 && len(t.params) > 0 {
		s_rest := _rest_param_elem_type(c, s.params[len(s.params) - 1].type_id)
		t_rest := _rest_param_elem_type(c, t.params[len(t.params) - 1].type_id)
		_infer_types_entry(c, infos, t_rest, s_rest, u16(Inference_Priority.Direct), false)
	}

	// Also infer from target return type at lower priority so return-only type params resolve.
	if infer_from_return &&
		t.return_type != ct.TYPE_NONE &&
		t.return_type != ct.TYPE_VOID &&
		t.return_type != ct.TYPE_ANY &&
		t.return_type != ct.TYPE_UNKNOWN &&
		t.return_type != ct.TYPE_ERROR &&
		s.return_type != ct.TYPE_NONE {
		_infer_types_entry(c, infos, t.return_type, s.return_type, u16(Inference_Priority.Return_Type), false)
	}

	inferred_stack: [8]ct.Type_Id = ---
	inferred, inf_heap := _stack_or_heap_alloc(ct.Type_Id, inferred_stack[:], n_tp, c.heap_alloc)
	if len(inferred) != n_tp {
		return src_sig_id, false
	}
	defer if inf_heap {
		delete(inferred, c.heap_alloc)
	}

	for &info, i in infos {
		resolved := _resolve_inference_info(c, &info, &s, infos)
		if resolved == ct.TYPE_NONE {
			tp := info.type_param
			tpd := ct.store_type_param(&c.store, tp)
			if tpd != nil && tpd.default_type != ct.TYPE_NONE {
				def_t := tpd.default_type
				if i > 0 {
					dm, _ := ct.make_array_mapper(&c.store, s_tps[:i], inferred[:i])
					def_t = instantiate_type(c, def_t, dm)
				}
				resolved = def_t
			} else if con := get_type_param_constraint(c, tp); con != ct.TYPE_NONE {
				con_inst := con
				if i > 0 {
					cm, _ := ct.make_array_mapper(&c.store, s_tps[:i], inferred[:i])
					con_inst = instantiate_type(c, con, cm)
				}
				resolved = con_inst
			} else {
				resolved = ct.TYPE_UNKNOWN
			}
		}
		inferred[i] = resolved
		info.inferred_type = resolved
	}

	if check_constraints {
		// Clamp any inferred type argument that violates its instantiated constraint to that
		// constraint (matching `tsgo`'s `getTypeFromInference` in `instantiateSignatureInContextOf`):
		// - `<T extends string>() => T` vs `() => unknown`: clamps `T` to `string` -> `() => string <: () => unknown` (OK!)
		// - `<T, S extends T>(x: T, y: S) => void` vs `<T2, S2>(x: T2, y: S2) => void`: clamps `S` to `T2`
		//   -> `(x: T2, y: T2) => void` vs `(x: T2, y: S2) => void` -> FAILS (`assignmentStricterConstraints.ts`)!
		if !_verify_inferred_constraints(c, s_tps, inferred) {
			if clamp_m, cm_err := ct.make_array_mapper(&c.store, s_tps, inferred); cm_err == nil && clamp_m != ct.MAPPER_ID_NONE {
				for tp, i in s_tps {
					con := get_type_param_constraint(c, tp)
					if con == ct.TYPE_NONE || inferred[i] == ct.TYPE_ANY || inferred[i] == ct.TYPE_ERROR {
						continue
					}
					inst_con := instantiate_type(c, con, clamp_m)
					if inst_con != ct.TYPE_NONE && inst_con != ct.TYPE_ERROR && !is_type_assignable_to(c, inferred[i], inst_con) {
						inferred[i] = inst_con
						infos[i].inferred_type = inst_con
						clamp_m, _ = ct.make_array_mapper(&c.store, s_tps, inferred)
					}
				}
			}
			if !_verify_inferred_constraints(c, s_tps, inferred) {
				return src_sig_id, false
			}
		}
	}

	mapper, m_err := ct.make_array_mapper(&c.store, s_tps, inferred)
	if m_err != nil {
		return src_sig_id, false
	}
	if mapper == ct.MAPPER_ID_NONE {
		// Identity instantiation (e.g. a recursive generic function passed as a callback inside
		// its own body where `inferred == s_tps`): use a shadow mapper so `instantiate_signature`
		// still erases `type_params` instead of bailing out!
		mapper, m_err = ct.make_shadow_array_mapper(&c.store, s_tps, inferred)
		if m_err != nil || mapper == ct.MAPPER_ID_NONE {
			return src_sig_id, false
		}
	}
	inst_id := instantiate_signature(c, src_sig_id, mapper, true)
	if ct.store_signature(&c.store, inst_id) == nil {
		return src_sig_id, false
	}
	return inst_id, true
}

@(private = "file", require_results)
_type_mentions_any_tp_slice :: proc(c: ^Checker, id: ct.Type_Id, tps: []ct.Type_Id) -> bool {
	if id < ct.TYPE_FIRST_DYNAMIC || len(tps) == 0 {
		return false
	}
	for tp in tps {
		if _type_mentions_target_tp(c, id, tp, 0) {
			return true
		}
	}
	return false
}

@(private = "file")
_infer_from_signature :: proc(
	c: ^Checker,
	state: ^Inference_State,
	s_sig_id, t_sig_id: ct.Sig_Id,
) {
	ssig := ct.store_signature(&c.store, s_sig_id)
	tsig := ct.store_signature(&c.store, t_sig_id)
	if ssig == nil || tsig == nil {
		return
	}
	s := ssig^
	t := tsig^

	s_orig_has_tps := len(s.type_params) > 0
	t_orig_has_tps := len(t.type_params) > 0
	s_tp_stack: [8]ct.Type_Id = ---
	s_orig_tps: []ct.Type_Id
	s_tp_heap := false
	if s_orig_has_tps {
		s_orig_tps, s_tp_heap = _stack_or_heap_copy(s.type_params, s_tp_stack[:], c.heap_alloc)
	}
	defer if s_tp_heap {
		delete(s_orig_tps, c.heap_alloc)
	}

	t_tp_stack: [8]ct.Type_Id = ---
	t_orig_tps: []ct.Type_Id
	t_tp_heap := false
	if t_orig_has_tps {
		t_orig_tps, t_tp_heap = _stack_or_heap_copy(t.type_params, t_tp_stack[:], c.heap_alloc)
	}
	defer if t_tp_heap {
		delete(t_orig_tps, c.heap_alloc)
	}

	// Lexically shadow `t_orig_tps` against `state.infos`: a nested generic signature's own
	// type parameters are lexically bound and cannot be outer call inference targets even when
	// sharing a `Type_Id` via a recursive type alias.
	Shadow_Info_Entry :: struct {
		idx: int,
		tp:  ct.Type_Id,
	}
	shadow_stack: [8]Shadow_Info_Entry = ---
	shadow_len := 0
	shadow_heap: [dynamic]Shadow_Info_Entry
	shadow_use_heap := false
	if t_orig_has_tps && len(state.infos) > 0 {
		for &info, idx in state.infos {
			if info.type_param != ct.TYPE_NONE && _id_in_slice(t_orig_tps, info.type_param) {
				entry := Shadow_Info_Entry{idx = idx, tp = info.type_param}
				info.type_param = ct.TYPE_NONE
				if !shadow_use_heap {
					if shadow_len < len(shadow_stack) {
						shadow_stack[shadow_len] = entry
						shadow_len += 1
					} else {
						hb, hb_err := make([dynamic]Shadow_Info_Entry, shadow_len, max(shadow_len * 2, 16), c.heap_alloc)
						if hb_err == nil {
							copy(hb[:], shadow_stack[:shadow_len])
							shadow_heap = hb
							shadow_use_heap = true
							_, _ = append(&shadow_heap, entry)
						}
					}
				} else {
					_, _ = append(&shadow_heap, entry)
				}
			}
		}
	}
	defer {
		if shadow_use_heap {
			for se in shadow_heap {
				state.infos[se.idx].type_param = se.tp
			}
			delete(shadow_heap)
		} else {
			for i in 0 ..< shadow_len {
				se := shadow_stack[i]
				state.infos[se.idx].type_param = se.tp
			}
		}
	}

	// When a generic function (e.g. `identity: <T>(x: T) => T`) is passed as a callback to a
	// non-generic target signature (e.g. `Array<number>.map<U>`'s `(value: number, ...) => U`),
	// instantiate `s`'s type params from `t`'s params first so `s.return_type` yields `number` instead of raw `T`!
	// When BOTH `s` and `t` have the same number of type parameters (e.g. `Ok.andThen<U, F>` vs
	// `Result.andThen<U2, F2>`), align `s.type_params -> t.type_params` so matching local params
	// cancel cleanly in union inference (and erase any local `t` param that leaks into outer candidates).
	// Otherwise erase `s`'s local type params to their base constraints (or `unknown` when unconstrained).
	s_instantiated := false
	s_aligned_to_t := false
	s_erased_to_base := false
	orig_s := s
	if s_orig_has_tps {
		if !t_orig_has_tps {
			// Only instantiate `s`'s local type params from `t`'s parameter types when `t`'s
			// parameters do not contain unfixed outer inference targets (otherwise `s`'s generic
			// parameter gets bound to the outer `T` and feeds `T` back as a candidate for itself,
			// e.g. `foo7<T>(1, b: { new <T>(x: T): string })`!).
			t_params_have_unfixed := false
			for tp in t.params {
				if _type_mentions_any_info(c, tp.type_id, state.infos, 0) {
					t_params_have_unfixed = true
					break
				}
			}
			if !t_params_have_unfixed && _sig_has_concrete_non_any_param(c, &t) {
				if inst_s_id, ok := instantiate_generic_sig_for_target(c, s_sig_id, &t, false, false); ok {
					if inst_s := ct.store_signature(&c.store, inst_s_id); inst_s != nil {
						s = inst_s^
						s_instantiated = true
					}
				}
			}
		} else if len(s_orig_tps) == len(t_orig_tps) {
			if _type_slices_equal(s_orig_tps, t_orig_tps) {
				s_aligned_to_t = true
			} else if align_m, am_err := ct.make_array_mapper(&c.store, s_orig_tps, t_orig_tps); am_err == nil && align_m != ct.MAPPER_ID_NONE {
				aligned_id := instantiate_signature(c, s_sig_id, align_m, true)
				if aligned_s := ct.store_signature(&c.store, aligned_id); aligned_s != nil {
					s = aligned_s^
					s_aligned_to_t = true
				}
			}
		}
		if !s_instantiated && !s_aligned_to_t {
			if base_s_id := _erase_sig_to_base_constraints(c, s_sig_id); base_s_id != s_sig_id {
				if base_s := ct.store_signature(&c.store, base_s_id); base_s != nil {
					s = base_s^
					s_erased_to_base = true
				}
			}
		}
	}
	if t_orig_has_tps && !s_aligned_to_t {
		if erased_t_id := _erase_sig_local_tparams(c, t_sig_id, state.infos); erased_t_id != t_sig_id {
			if erased_t := ct.store_signature(&c.store, erased_t_id); erased_t != nil {
				t = erased_t^
			}
		}
	}

	// If `s` was aligned to `t.type_params`, snapshot info candidate counts so any local `t`
	// type parameter (not in `state.infos`) that leaks into newly recorded candidates can be
	// cleanly sanitized to its base constraint (or `any` if unconstrained).
	n_infos := len(state.infos)
	cov_prev_stack: [8]int
	contra_prev_stack: [8]int
	prio_prev_stack: [8]u16
	cov_prev: []int
	contra_prev: []int
	prio_prev: []u16
	snap_heap := false
	if s_aligned_to_t && n_infos > 0 {
		if n_infos <= len(cov_prev_stack) {
			cov_prev = cov_prev_stack[:n_infos]
			contra_prev = contra_prev_stack[:n_infos]
			prio_prev = prio_prev_stack[:n_infos]
		} else {
			cov_prev, _ = make([]int, n_infos, c.heap_alloc)
			contra_prev, _ = make([]int, n_infos, c.heap_alloc)
			prio_prev, _ = make([]u16, n_infos, c.heap_alloc)
			snap_heap = true
		}
		for i in 0 ..< min(n_infos, len(cov_prev)) {
			cov_prev[i] = len(state.infos[i].candidates)
			contra_prev[i] = len(state.infos[i].contra_candidates)
			prio_prev[i] = state.infos[i].priority
		}
	}
	defer if snap_heap {
		delete(cov_prev, c.heap_alloc)
		delete(contra_prev, c.heap_alloc)
		delete(prio_prev, c.heap_alloc)
	}

	// Infer type predicate & return type BEFORE parameters so complex contravariant parameter
	// conditionals (e.g. `Get<Mutate<StoreApi<T>, Mps>, 'setState', never>`) cannot exhaust
	// `walk_steps` / depth budget and starve covariant return-type inference (`() => U`)!
	if t.predicate.kind != .None && s.predicate.kind != .None &&
		s.predicate.kind == t.predicate.kind &&
		t.predicate.type_id != ct.TYPE_NONE && s.predicate.type_id != ct.TYPE_NONE {
		_infer_from_types(c, state, s.predicate.type_id, t.predicate.type_id)
	} else {
		_infer_from_types(c, state, s.return_type, t.return_type)
	}

	// Parameters are contravariant under `strictFunctionTypes` (bivariant for methods)!
	// Once `bivariant` is set on a method signature, it persists for nested signatures (`tsgo` `inferFromSignature`).
	save_c := state.contravariant
	save_b := state.bivariant
	if t.is_method {
		state.bivariant = true
	} else if !state.bivariant && c.opts.strict_function_types {
		state.contravariant = !state.contravariant
	}

	if s.this_param != ct.TYPE_NONE && t.this_param != ct.TYPE_NONE {
		save_p := state.priority
		if s_erased_to_base && orig_s.this_param != ct.TYPE_NONE && _type_mentions_any_tp_slice(c, orig_s.this_param, s_orig_tps) {
			state.priority |= u16(Inference_Priority.No_Constraints)
		}
		_infer_from_types(c, state, s.this_param, t.this_param)
		state.priority = save_p
	}

	t_fixed := len(t.params) - (1 if t.has_rest else 0)
	s_fixed := len(s.params) - (1 if s.has_rest else 0)
	param_n := t_fixed if s.has_rest else min(s_fixed, t_fixed)
	for i in 0 ..< param_n {
		sp_t, s_ok := _sig_param_type_at(c, &s, i)
		tp_t, t_ok := _sig_param_type_at(c, &t, i)
		if s_ok && t_ok {
			save_p := state.priority
			// When a generic callback's parameter depended on its own type parameters and was
			// erased to base constraints (because `t` still has unfixed outer inference targets),
			// demote its contravariant candidate to `No_Constraints` priority so it never
			// overrides concrete covariant candidates from sibling arguments while still
			// providing a fallback when no concrete candidate exists.
			if s_erased_to_base {
				if orig_sp_t, orig_ok := _sig_param_type_at(c, &orig_s, i); orig_ok && _type_mentions_any_tp_slice(c, orig_sp_t, s_orig_tps) {
					state.priority |= u16(Inference_Priority.No_Constraints)
				}
			}
			_infer_from_types(c, state, sp_t, tp_t)
			state.priority = save_p
		}
	}
	if t.has_rest && len(t.params) > 0 {
		t_rest := t.params[len(t.params) - 1].type_id
		if s.has_rest && len(s.params) > 0 && s_fixed <= t_fixed {
			s_rest := s.params[len(s.params) - 1].type_id
			save_p := state.priority
			if s_erased_to_base && len(orig_s.params) > 0 &&
				_type_mentions_any_tp_slice(c, orig_s.params[len(orig_s.params) - 1].type_id, s_orig_tps) {
				state.priority |= u16(Inference_Priority.No_Constraints)
			}
			_infer_from_types(c, state, s_rest, t_rest)
			state.priority = save_p
		} else {
			t_rest_k := ct.store_kind(&c.store, t_rest)
			if t_rest_k == .Tuple || t_rest_k == .Type_Parameter {
				rem_n := max(len(s.params) - t_fixed, 0)
				elems_stack: [16]ct.Type_Id = ---
				flags_stack: [16]ct.Tuple_Elem_Flags = ---
				elems, e_heap := _stack_or_heap_alloc(ct.Type_Id, elems_stack[:], rem_n, c.heap_alloc)
				flags, f_heap := _stack_or_heap_alloc(ct.Tuple_Elem_Flags, flags_stack[:], rem_n, c.heap_alloc)
				defer {
					if e_heap {
						delete(elems, c.heap_alloc)
					}
					if f_heap {
						delete(flags, c.heap_alloc)
					}
				}
				if len(elems) == rem_n && len(flags) == rem_n {
					rem_mentions_erased := false
					for i in 0 ..< rem_n {
						sp_p := s.params[t_fixed + i]
						if s_erased_to_base && t_fixed + i < len(orig_s.params) &&
							_type_mentions_any_tp_slice(c, orig_s.params[t_fixed + i].type_id, s_orig_tps) {
							rem_mentions_erased = true
						}
						if sp_p.is_rest {
							if arr_el, _, is_arr := get_array_element_type(c, sp_p.type_id); is_arr {
								elems[i] = arr_el
								flags[i] = {.Rest}
							} else {
								elems[i] = sp_p.type_id
								flags[i] = {.Variadic}
							}
						} else if sp_p.is_optional {
							el_t := sp_p.type_id
							if c.opts.strict_null_checks {
								el_t, _ = ct.make_union2(&c.store, el_t, ct.TYPE_UNDEFINED)
							}
							elems[i] = el_t
							flags[i] = {.Optional}
						} else {
							elems[i] = sp_p.type_id
							flags[i] = {.Required}
						}
					}
					s_rem_tup := eval_tuple_type(c, elems, flags, nil, false)
					save_p := state.priority
					if rem_mentions_erased {
						state.priority |= u16(Inference_Priority.No_Constraints)
					}
					_infer_from_types(c, state, s_rem_tup, t_rest)
					state.priority = save_p
				}
			}
		}
	}

	state.contravariant = save_c
	state.bivariant = save_b

	// Sanitize any local `t_orig_tps` (not in `state.infos`) that leaked into newly added candidates
	// when `s` was aligned to `t.type_params` (e.g. `extractGenRet(<T extends string>(x: T) => [x])` -> `string[]`).
	if s_aligned_to_t && len(cov_prev) == n_infos && len(t_orig_tps) > 0 {
		local_t_stack: [8]ct.Type_Id = ---
		local_t_n := 0
		for tp in t_orig_tps {
			if _find_inference_info(state.infos, tp) == nil && local_t_n < len(local_t_stack) {
				local_t_stack[local_t_n] = tp
				local_t_n += 1
			}
		}
		if local_t_n > 0 {
			local_ts := local_t_stack[:local_t_n]
			san_mapper := ct.MAPPER_ID_NONE
			for &info, idx in state.infos {
				cov_start := 0 if info.priority < prio_prev[idx] else cov_prev[idx]
				for ci := cov_start; ci < len(info.candidates); ci += 1 {
					if _type_mentions_any_tp_slice(c, info.candidates[ci], local_ts) {
						if san_mapper == ct.MAPPER_ID_NONE {
							san_mapper = _build_local_tparam_erase_mapper(c, local_ts)
						}
						if san_mapper != ct.MAPPER_ID_NONE {
							info.candidates[ci] = instantiate_type(c, info.candidates[ci], san_mapper)
						}
					}
				}
				contra_start := 0 if info.priority < prio_prev[idx] else contra_prev[idx]
				for ci := contra_start; ci < len(info.contra_candidates); ci += 1 {
					if _type_mentions_any_tp_slice(c, info.contra_candidates[ci], local_ts) {
						if san_mapper == ct.MAPPER_ID_NONE {
							san_mapper = _build_local_tparam_erase_mapper(c, local_ts)
						}
						if san_mapper != ct.MAPPER_ID_NONE {
							info.contra_candidates[ci] = instantiate_type(c, info.contra_candidates[ci], san_mapper)
						}
					}
				}
			}
		}
	}
}

@(private = "file", require_results)
_build_local_tparam_erase_mapper :: proc(c: ^Checker, tps: []ct.Type_Id) -> ct.Mapper_Id {
	if len(tps) == 0 {
		return ct.MAPPER_ID_NONE
	}
	rep_stack: [8]ct.Type_Id = ---
	reps, r_heap := _stack_or_heap_alloc(ct.Type_Id, rep_stack[:], len(tps), c.heap_alloc)
	if len(reps) != len(tps) {
		return ct.MAPPER_ID_NONE
	}
	defer if r_heap {
		delete(reps, c.heap_alloc)
	}
	any_mapper := ct.MAPPER_ID_NONE
	for tp, i in tps {
		con := get_type_param_constraint(c, tp)
		if con != ct.TYPE_NONE && con != tp {
			if i > 0 {
				pm, _ := ct.make_array_mapper(&c.store, tps[:i], reps[:i])
				con = instantiate_type(c, con, pm)
			}
			// Break F-bounded self-referential constraints (e.g. `<S extends Array<S>>(x: S) => T`):
			// replace remaining occurrences of `tps` inside `con` with `any` (matching `_erase_sig_to_base_constraints`).
			if _type_mentions_any_tp_slice(c, con, tps) {
				if any_mapper == ct.MAPPER_ID_NONE {
					anys_stack: [8]ct.Type_Id = ---
					anys, a_heap := _stack_or_heap_alloc(ct.Type_Id, anys_stack[:], len(tps), c.heap_alloc)
					if len(anys) == len(tps) {
						for j in 0 ..< len(anys) {
							anys[j] = ct.TYPE_ANY
						}
						any_mapper, _ = ct.make_array_mapper(&c.store, tps, anys)
					}
					if a_heap {
						delete(anys, c.heap_alloc)
					}
				}
				if any_mapper != ct.MAPPER_ID_NONE {
					con = instantiate_type(c, con, any_mapper)
				} else {
					con = ct.TYPE_UNKNOWN
				}
			}
			reps[i] = con
		} else {
			reps[i] = ct.TYPE_UNKNOWN
		}
	}
	m, _ := ct.make_array_mapper(&c.store, tps, reps)
	return m
}

@(private = "package", require_results)
_sig_has_concrete_non_any_param :: proc(c: ^Checker, sig: ^ct.Signature) -> bool {
	if sig == nil {
		return false
	}
	if sig.this_param != ct.TYPE_NONE && sig.this_param != ct.TYPE_ANY && sig.this_param != ct.TYPE_NEVER {
		return true
	}
	for p in sig.params {
		pt := p.type_id
		if p.is_rest {
			if el, _, is_arr := get_array_element_type(c, pt); is_arr {
				pt = el
			}
		}
		if pt != ct.TYPE_NONE && pt != ct.TYPE_ANY && pt != ct.TYPE_NEVER {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_is_tuple_constraint :: proc(c: ^Checker, id: ct.Type_Id) -> bool {
	k := ct.store_kind(&c.store, id)
	if k == .Tuple {
		return true
	}
	if k == .Union {
		if u := ct.store_union(&c.store, id); u != nil && len(u.types) > 0 {
			for m in u.types {
				if ct.store_kind(&c.store, m) != .Tuple {
					return false
				}
			}
			return true
		}
	}
	return false
}
