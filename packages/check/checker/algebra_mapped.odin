#+vet explicit-allocators
// Lazy_Mapped_Table, mapped type evaluation, homomorphic mapped helpers, and mapped base constraints.
package checker

import "core:strconv"
import "mimir:ast"
import "mimir:str"
import binder "mimir_check:binder"
import ct "mimir_check:types"

// =============================================================================
// Lazy_Mapped_Table (`TypeScript#64526`) + Mapped Type Evaluation
// =============================================================================

@(private = "file")
LAZY_MAPPED_INIT_CAP :: u32(32)

@(private = "file")
LAZY_MAPPED_MAX_CAP :: u32(1) << 19

@(private = "package")
_lazy_mapped_table_destroy :: proc(tbl: ^Lazy_Mapped_Table) {
	if tbl == nil {
		return
	}
	if tbl.entries != nil && tbl.alloc.procedure != nil {
		delete(tbl.entries, tbl.alloc)
	}
	tbl^ = {}
}

@(private = "file", require_results)
_lazy_mapped_hash :: #force_inline proc "contextless" (mapped_id: ct.Type_Id, key_atom: str.Atom) -> u32 {
	return (u32(mapped_id) * 2654435761) ~ (u32(key_atom) * 2246822519)
}

@(private = "file", require_results)
_lazy_mapped_get :: #force_inline proc "contextless" (
	tbl: ^Lazy_Mapped_Table,
	mapped_id: ct.Type_Id,
	key_atom: str.Atom,
) -> (ct.Prop_Info, Lazy_Mapped_State) {
	if len(tbl.entries) == 0 || mapped_id == ct.TYPE_NONE || key_atom == str.ATOM_NONE {
		return {}, .Empty
	}
	mask := tbl.mask
	slot := _lazy_mapped_hash(mapped_id, key_atom) & mask
	for {
		e := tbl.entries[slot]
		if e.state == .Empty {
			return {}, .Empty
		}
		if e.mapped_id == mapped_id && e.key_atom == key_atom {
			return e.prop, e.state
		}
		slot = (slot + 1) & mask
	}
}

@(private = "file")
_lazy_mapped_grow :: proc(tbl: ^Lazy_Mapped_Table) -> bool {
	if tbl.alloc.procedure == nil {
		return false
	}
	new_cap := u32(len(tbl.entries)) << 1
	if new_cap == 0 {
		new_cap = LAZY_MAPPED_INIT_CAP
	}
	if new_cap > LAZY_MAPPED_MAX_CAP {
		return false
	}
	new_entries, err := make([]Lazy_Mapped_Entry, int(new_cap), tbl.alloc)
	if err != nil {
		return false
	}
	new_mask := new_cap - 1
	for e in tbl.entries {
		if e.state == .Empty {
			continue
		}
		slot := _lazy_mapped_hash(e.mapped_id, e.key_atom) & new_mask
		for new_entries[slot].state != .Empty {
			slot = (slot + 1) & new_mask
		}
		new_entries[slot] = e
	}
	if tbl.entries != nil {
		delete(tbl.entries, tbl.alloc)
	}
	tbl.entries = new_entries
	tbl.mask = new_mask
	return true
}

@(private = "file")
_lazy_mapped_put :: proc(
	tbl: ^Lazy_Mapped_Table,
	mapped_id: ct.Type_Id,
	key_atom: str.Atom,
	prop: ct.Prop_Info,
	state: Lazy_Mapped_State,
) {
	if mapped_id == ct.TYPE_NONE || key_atom == str.ATOM_NONE || state == .Empty {
		return
	}
	if len(tbl.entries) == 0 || (u64(tbl.count) + 1) * 10 > u64(len(tbl.entries)) * 7 {
		if !_lazy_mapped_grow(tbl) {
			return
		}
	}
	mask := tbl.mask
	slot := _lazy_mapped_hash(mapped_id, key_atom) & mask
	for {
		e := &tbl.entries[slot]
		if e.state == .Empty {
			e^ = Lazy_Mapped_Entry{
				mapped_id = mapped_id,
				key_atom  = key_atom,
				prop      = prop,
				state     = state,
			}
			tbl.count += 1
			return
		}
		if e.mapped_id == mapped_id && e.key_atom == key_atom {
			e.prop = prop
			e.state = state
			return
		}
		slot = (slot + 1) & mask
	}
}

@(private = "package", require_results)
_mapped_resolve_index_target :: proc(c: ^Checker, data: ct.Mapped_Data, idx_target: ct.Type_Id) -> ct.Type_Id {
	if data.mapper != ct.MAPPER_ID_NONE && ct.store_kind(&c.store, idx_target) == .Type_Parameter {
		return instantiate_type(c, idx_target, data.mapper)
	}
	return idx_target
}

// Check if a non-index mapped constraint `con` is a concrete key set whose `keyof` can be
// computed without materializing all `N` mapped property value types.
@(private = "package", require_results)
_keyof_concrete_mapped_constraint :: proc(c: ^Checker, con_in: ct.Type_Id) -> (ct.Type_Id, bool) {
	con := con_in
	if ct.store_kind(&c.store, con) == .Conditional {
		con = eval_conditional_type(c, con)
	}
	if (ct.store_flags(&c.store, con) & ct.TYPE_FLAGS_INSTANTIABLE) != {} {
		return ct.TYPE_NONE, false
	}
	if con == ct.TYPE_NEVER {
		return ct.TYPE_NEVER, true
	}
	if ct.store_kind(&c.store, con) == .Union {
		u := ct.store_union(&c.store, con)
		if u == nil {
			return ct.TYPE_NONE, false
		}
		for m in u.types {
			mf := ct.store_flags(&c.store, m)
			if (mf & ct.Type_Flags{.String_Literal, .Number_Literal, .String, .Number, .ES_Symbol, .Unique_ES_Symbol, .Template_Literal}) == {} {
				return ct.TYPE_NONE, false
			}
		}
		return con, true
	}
	cf := ct.store_flags(&c.store, con)
	if (cf & ct.Type_Flags{.String_Literal, .Number_Literal, .String, .Number, .ES_Symbol, .Unique_ES_Symbol, .Template_Literal}) == {} {
		return ct.TYPE_NONE, false
	}
	return con, true
}

// Look up ONLY own/inherited public (non-private, non-protected) property of an `.Object`
// (used by homomorphic `keyof` lazy mapped lookup — NEVER includes `Object.prototype` / `Function.prototype`!).
@(private = "file", require_results)
_find_own_keyof_prop_of_object :: proc(
	c: ^Checker,
	obj_id: ct.Type_Id,
	prop_name: str.Atom,
) -> (ct.Prop_Info, bool) {
	h := ct.store_header(&c.store, obj_id)
	if h == nil || h.kind != .Object {
		return {}, false
	}
	if (.Reference in h.object_flags) && (.Members_Resolved not_in h.object_flags) {
		p, ok := get_instantiated_property_of_ref(c, obj_id, prop_name)
		if !ok || (.Private in p.flags) || (.Protected in p.flags) {
			return {}, false
		}
		return p, true
	}
	if (.Instantiated in h.object_flags) && (.Reference not_in h.object_flags) && (.Members_Resolved not_in h.object_flags) {
		if aobj := ct.store_object(&c.store, obj_id); aobj != nil && aobj.target != ct.TYPE_NONE && aobj.mapper != ct.MAPPER_ID_NONE {
			p, ok := get_instantiated_property_of_anon(c, obj_id, prop_name)
			if !ok || (.Private in p.flags) || (.Protected in p.flags) {
				return {}, false
			}
			return p, true
		}
	}
	ensure_object_members_resolved(c, obj_id)
	obj := ct.store_object(&c.store, obj_id)
	if obj == nil {
		return {}, false
	}
	if (.Members_Resolving in ct.store_object_flags(&c.store, obj_id)) && obj.members_id == ct.MEMBERS_ID_NONE {
		if lp, ok := member_builder_live_find_prop(c, obj_id, prop_name); ok {
			if (.Private in lp.flags) || (.Protected in lp.flags) {
				return {}, false
			}
			return lp, true
		}
		return {}, false
	}
	if p, ok := ct.object_find_prop(&c.store, obj, prop_name); ok {
		if (.Private in p.flags) || (.Protected in p.flags) {
			return {}, false
		}
		return p^, true
	}
	if is_global_this_type(c, obj_id) {
		return lookup_global_this_property(c, prop_name)
	}
	return {}, false
}

// Check if concrete non-direct-keyof constraint `con` contains an exact property key matching
// `key_atom`. Returns `(matched_key_type, found, all_keys_concrete)`.
@(private = "package", require_results)
_find_concrete_key_in_constraint :: proc(
	c: ^Checker,
	con: ct.Type_Id,
	key_atom: str.Atom,
) -> (ct.Type_Id, bool, bool) {
	if con == ct.TYPE_NEVER {
		return ct.TYPE_NONE, false, true
	}
	if ct.store_kind(&c.store, con) == .Union {
		u := ct.store_union(&c.store, con)
		if u == nil {
			return ct.TYPE_NONE, false, false
		}
		m_stack: [16]ct.Type_Id = ---
		members, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
		if len(members) != len(u.types) {
			return ct.TYPE_NONE, false, false
		}
		defer if m_heap {
			delete(members, c.heap_alloc)
		}
		matched := ct.TYPE_NONE
		all_concrete := true
		for k in members {
			kf := ct.store_flags(&c.store, k)
			if (kf & ct.Type_Flags{.String_Literal, .Number_Literal, .String, .Number, .ES_Symbol, .Unique_ES_Symbol, .Template_Literal}) == {} &&
				_mapped_key_index_signature_kind(c, k) == ct.TYPE_NONE {
				all_concrete = false
				continue
			}
			if matched == ct.TYPE_NONE {
				if lit := ct.store_literal(&c.store, k); lit != nil {
					ka := lit.str_atom if lit.kind == .String else intern_str(c, lit.raw_text)
					if ka == key_atom {
						matched = k
					}
				} else if ct.store_kind(&c.store, k) == .Unique_Symbol {
					if _unique_symbol_key_atom(c, k) == key_atom {
						matched = k
					}
				}
			}
		}
		return matched, matched != ct.TYPE_NONE, all_concrete
	}

	kf := ct.store_flags(&c.store, con)
	if (kf & ct.Type_Flags{.String_Literal, .Number_Literal, .String, .Number, .ES_Symbol, .Unique_ES_Symbol, .Template_Literal}) == {} &&
		_mapped_key_index_signature_kind(c, con) == ct.TYPE_NONE {
		return ct.TYPE_NONE, false, false
	}
	if lit := ct.store_literal(&c.store, con); lit != nil {
		ka := lit.str_atom if lit.kind == .String else intern_str(c, lit.raw_text)
		if ka == key_atom {
			return con, true, true
		}
	} else if ct.store_kind(&c.store, con) == .Unique_Symbol {
		if _unique_symbol_key_atom(c, con) == key_atom {
			return con, true, true
		}
	}
	return ct.TYPE_NONE, false, true
}

// Threshold above which concrete mapped types stay lazy (`Lazy_Mapped_Table`) instead of
// eagerly materializing all `N` properties into an `.Object`. Small mapped types (`<= 8` keys)
// materialize cleanly into `.Object` for zero `_relate_type_level` overhead and full excess-property
// checking; large mapped types (`> 8` keys) and unmaterialized generic refs resolve properties in O(1)!
@(private = "file")
LAZY_MAPPED_PROP_THRESHOLD :: 8

@(private = "file", require_results)
_should_defer_mapped_object :: proc(c: ^Checker, obj_id: ct.Type_Id) -> bool {
	h := ct.store_header(&c.store, obj_id)
	if h == nil || h.kind != .Object {
		return false
	}
	if .Members_Resolving in h.object_flags {
		return true
	}
	obj := ct.store_object(&c.store, obj_id)
	if obj == nil {
		return false
	}
	// For unmaterialized generic Type_References, check target prop count WITHOUT materializing `obj_id`!
	if (.Reference in h.object_flags) && (.Members_Resolved not_in h.object_flags) {
		if obj.target != ct.TYPE_NONE {
			th := ct.store_header(&c.store, obj.target)
			if th == nil || (.Members_Resolved not_in th.object_flags) {
				return true
			}
			if tobj := ct.store_object(&c.store, obj.target); tobj != nil {
				return len(ct.object_props(&c.store, tobj)) > LAZY_MAPPED_PROP_THRESHOLD
			}
		}
		return true
	}
	if .Members_Resolved not_in h.object_flags {
		return true
	}
	return len(ct.object_props(&c.store, obj)) > LAZY_MAPPED_PROP_THRESHOLD
}

// Run homomorphic non-object rules eagerly (unions, tuples, arrays, primitives, `any`, `never`,
// `unknown`, and any `as NameType` remapped types), while keeping large/unresolved object/Record/Pick/Omit
// mapped types LAZY for O(1) single-key resolution (`TypeScript#64526`)!
@(private = "package", require_results)
eval_mapped_type_or_defer :: proc(
	c: ^Checker,
	mapped_id: ct.Type_Id,
	homomorphic_src_hint: ct.Type_Id = ct.TYPE_NONE,
	is_direct_keyof: bool = false,
) -> ct.Type_Id {
	md := _ensure_mapped_template_populated(c, mapped_id)
	if md == nil || md.template_type == ct.TYPE_NONE {
		return mapped_id
	}
	if md.resolved_object != ct.TYPE_NONE {
		return md.resolved_object
	}

	data := md^
	hits_before := c.instantiation_limit_hits

	// Preserve homomorphic source for non-direct-keyof mapped types (`Pick<T, K>`, `Omit<T, K>`)
	// AND direct-keyof mapped types whose constraint was simplified out of `.Index`
	// so lazy lookup and deferred full materialization never lose `Optional`/`Readonly` modifiers!
	if homomorphic_src_hint != ct.TYPE_NONE && ct.store_kind(&c.store, data.constraint_type) != .Index {
		_steady_type_map_put(&c.mapped_homomorphic_src, mapped_id, homomorphic_src_hint)
	}

	// Soundness Gate 1: `as NameType` remapping MUST fall back to full evaluation
	// (capped tightly for recursive mapped types so `6^100` pathologies abort in O(36) steps!).
	if data.name_type != ct.TYPE_NONE {
		if data.is_recursive && c.mapped_eval_depth >= MAX_RECURSIVE_MAPPED_EVAL_DEPTH {
			return mapped_id
		}
		return eval_mapped_type(c, mapped_id, homomorphic_src_hint, is_direct_keyof)
	}

	// Detect homomorphic source & run ALL homomorphic non-object rules FIRST (Soundness Gate 2).
	homomorphic_src := homomorphic_src_hint
	direct_keyof := is_direct_keyof
	if homomorphic_src == ct.TYPE_NONE {
		if idx_t := ct.store_index_type(&c.store, data.constraint_type); idx_t != nil {
			homomorphic_src = _mapped_resolve_index_target(c, data, idx_t.target)
			direct_keyof = true
		} else if hs, ok := _steady_type_map_get(&c.mapped_homomorphic_src, mapped_id); ok {
			homomorphic_src = hs
		} else if (ct.store_flags(&c.store, data.constraint_type) & ct.TYPE_FLAGS_INSTANTIABLE) != {} &&
			_is_decl_homomorphic_constraint(c, data.decl) {
			if base_con := get_base_constraint_type(c, data.constraint_type); base_con != ct.TYPE_NONE {
				if con_idx_t := ct.store_index_type(&c.store, base_con); con_idx_t != nil {
					homomorphic_src = _mapped_resolve_index_target(c, data, con_idx_t.target)
					_steady_type_map_put(&c.mapped_homomorphic_src, mapped_id, homomorphic_src)
				}
			}
		}
	}

	if direct_keyof && homomorphic_src != ct.TYPE_NONE {
		hs := _unwrap_algebra_wrapper(c, homomorphic_src)
		hh := ct.store_header(&c.store, hs)
		if hh != nil {
			if .Error_Flag in hh.flags {
				return ct.TYPE_ERROR
			}
			// Non-object homomorphic cases MUST still resolve eagerly!
			// Distribute over unions BEFORE deferring for instantiability (matching `tsgo`
			// `instantiateMappedType`) so `Partial<U1 | U2 | T>` distributes cleanly.
			if hh.kind == .Union {
				u := ct.store_union(&c.store, hs)
				if u != nil && len(u.types) > 0 {
					members, m_err := make([]ct.Type_Id, len(u.types), c.heap_alloc)
					if m_err != nil {
						return mapped_id
					}
					defer delete(members, c.heap_alloc)
					copy(members, u.types)

					parts, p_err := make([]ct.Type_Id, len(members), c.heap_alloc)
					if p_err != nil {
						return mapped_id
					}
					defer delete(parts, c.heap_alloc)
					for m, i in members {
						parts[i] = _eval_homomorphic_mapped_for_source(c, data, m, defer_objects = true)
					}
					res, _ := ct.make_union(&c.store, parts)
					if c.instantiation_limit_hits == hits_before && !c.oom && c.instantiation_count <= INSTANTIATION_COUNT_BUDGET {
						if md_now := ct.store_mapped(&c.store, mapped_id); md_now != nil {
							md_now.resolved_object = res
						}
					}
					return res
				}
			}
			if _has_instantiable_key_source(c, hs, 0) {
				return mapped_id
			}
			if (.Never in hh.flags) || (hh.flags & ct.TYPE_FLAGS_PRIMITIVE) != {} {
				if md_now := ct.store_mapped(&c.store, mapped_id); md_now != nil {
					md_now.resolved_object = hs
				}
				return hs
			}
			if .Unknown in hh.flags {
				if md_now := ct.store_mapped(&c.store, mapped_id); md_now != nil {
					md_now.resolved_object = ct.TYPE_EMPTY_OBJECT
				}
				return ct.TYPE_EMPTY_OBJECT
			}
			if hh.kind == .Tuple {
				res := _eval_homomorphic_mapped_tuple(c, data, hs)
				if c.instantiation_limit_hits == hits_before && !c.oom && c.instantiation_count <= INSTANTIATION_COUNT_BUDGET {
					if md_now := ct.store_mapped(&c.store, mapped_id); md_now != nil {
						md_now.resolved_object = res
					}
				}
				return res
			}
			if _, is_ro, is_arr := get_array_element_type(c, hs); is_arr {
				res := _eval_homomorphic_mapped_array(c, data, is_ro)
				if c.instantiation_limit_hits == hits_before && !c.oom && c.instantiation_count <= INSTANTIATION_COUNT_BUDGET {
					if md_now := ct.store_mapped(&c.store, mapped_id); md_now != nil {
						md_now.resolved_object = res
					}
				}
				return res
			}
			// Large, unmaterialized, or self-recursive `.Object` homomorphic mapped type
			// (`Partial<Big>`, `TypedChainableFunction<T, F, C>`, `DeepReadonly<T>`):
			// keep lazy for O(1) single-key resolution instead of eager exponential expansion!
			if hh.kind == .Object && (data.is_recursive || _should_defer_mapped_object(c, hs)) {
				return mapped_id
			}
			if hh.kind == .Mapped && data.is_recursive {
				return mapped_id
			}
		}
		return eval_mapped_type(c, mapped_id, homomorphic_src, true)
	}

	// Non-direct-keyof mapped types (`Pick<T, K>`, `Omit<T, K>`, `Record<K, V>`):
	// keep lazy when recursive, instantiable, OR > LAZY_MAPPED_PROP_THRESHOLD keys!
	con := data.constraint_type
	if con == ct.TYPE_NONE {
		return mapped_id
	}
	if con == ct.TYPE_ERROR || (.Error_Flag in ct.store_flags(&c.store, con)) {
		if c.instantiation_limit_hits > hits_before || c.oom || c.file_aborted || c.store.budget_exceeded {
			return ct.TYPE_ERROR
		}
		con = ct.TYPE_ANY
	}
	if data.is_recursive && data.name_type == ct.TYPE_NONE {
		return mapped_id
	}
	if ct.store_kind(&c.store, con) == .Union {
		if u := ct.store_union(&c.store, con); u != nil && len(u.types) > LAZY_MAPPED_PROP_THRESHOLD {
			all_concrete := true
			for k in u.types {
				kf := ct.store_flags(&c.store, k)
				if (kf & ct.Type_Flags{.String_Literal, .Number_Literal, .String, .Number, .ES_Symbol, .Unique_ES_Symbol, .Template_Literal}) == {} &&
					_mapped_key_index_signature_kind(c, k) == ct.TYPE_NONE {
					all_concrete = false
					break
				}
			}
			if all_concrete {
				return mapped_id
			}
		}
	}
	return eval_mapped_type(c, mapped_id, homomorphic_src, false)
}

// O(1) lazy single-property lookup for a Mapped type (`TypeScript#64526`) with strict
// soundness gates:
//   - Refuses lazy (`handled = false`) when `data.name_type != TYPE_NONE` (`as` remapping)
//     or when homomorphic source is non-Object (union/tuple/array/primitive/intersection/mapped).
//   - Verifies explicit key membership in constraint `K` for `Pick`/`Omit`/`Record`.
//   - Combines `+?`/`-?`/`+readonly`/`-readonly` modifiers identically to `eval_mapped_type`.
@(private = "package", require_results)
get_property_of_mapped_type :: proc(
	c: ^Checker,
	mapped_id: ct.Type_Id,
	key_atom: str.Atom,
) -> (prop: ct.Prop_Info, found: bool, handled: bool, is_concrete: bool) {
	if c == nil || mapped_id == ct.TYPE_NONE || key_atom == str.ATOM_NONE {
		return {}, false, false, false
	}
	md := _ensure_mapped_template_populated(c, mapped_id)
	if md == nil || md.template_type == ct.TYPE_NONE {
		return {}, false, false, false
	}
	if md.resolved_object != ct.TYPE_NONE {
		p, ok := get_property_of_type(c, md.resolved_object, key_atom)
		return p, ok, true, false
	}

	data := md^
	// Soundness Gate 1: refuse lazy lookup on `as NameType` key remapping!
	if data.name_type != ct.TYPE_NONE {
		return {}, false, false, false
	}

	// O(1) cache check in `Lazy_Mapped_Table`.
	if cached_prop, state := _lazy_mapped_get(&c.lazy_mapped_props, mapped_id, key_atom); state != .Empty {
		return cached_prop, state == .Found, true, true
	}

	if c.lazy_mapped_depth >= 16 {
		return {}, false, false, false
	}
	hits_before := c.instantiation_limit_hits
	c.lazy_mapped_depth += 1
	defer c.lazy_mapped_depth -= 1

	// Case A: Direct homomorphic `{ [P in keyof Obj]: T }`.
	if idx_t := ct.store_index_type(&c.store, data.constraint_type); idx_t != nil {
		hs := _unwrap_algebra_wrapper(c, _mapped_resolve_index_target(c, data, idx_t.target))
		hh := ct.store_header(&c.store, hs)
		if hh == nil {
			return {}, false, false, false
		}
		if (hh.flags & ct.TYPE_FLAGS_INSTANTIABLE) != {} ||
			(hh.kind == .Intersection && _has_instantiable_key_source(c, hs, 0)) {
			// P7: For homomorphic mapped types over instantiable intersections (e.g.
			// `Partial<Base<F, D> & Cond<F>>`), look up `key_atom` across concrete/resolved
			// constituents of `hs` before falling back to `base_hs`!
			if hh.kind == .Intersection {
				if inter := ct.store_intersection(&c.store, hs); inter != nil && len(inter.types) > 0 {
					m_stack: [32]ct.Type_Id = ---
					m_copy, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
					if len(m_copy) == len(inter.types) {
						defer if m_heap {
							delete(m_copy, c.heap_alloc)
						}
						ft_stack: [16]ct.Type_Id = ---
						found_types, ft_heap := _stack_or_heap_alloc(ct.Type_Id, ft_stack[:], len(m_copy), c.heap_alloc)
						defer if ft_heap {
							delete(found_types, c.heap_alloc)
						}
						fo_stack: [16]bool = ---
						found_opts, fo_heap := _stack_or_heap_alloc(bool, fo_stack[:], len(m_copy), c.heap_alloc)
						defer if fo_heap {
							delete(found_opts, c.heap_alloc)
						}
						found_len := 0
						all_opt := true
						all_ro := true
						first_orig_flags: ct.Prop_Flags
						for m in m_copy {
							mk := ct.store_kind(&c.store, m)
							orig_p: ct.Prop_Info
							has_orig := false
							if mk == .Object {
								if _, _, is_arr := get_array_element_type(c, m); !is_arr {
									orig_p, has_orig = _find_own_keyof_prop_of_object(c, m, key_atom)
								}
							} else if mk == .Mapped {
								if mp, mfound, mhandled, _ := get_property_of_mapped_type(c, m, key_atom); mhandled && mfound {
									orig_p = mp
									has_orig = true
								}
							} else if mk == .Intersection {
								orig_p, has_orig = get_property_of_type(c, m, key_atom)
							}
							if !has_orig {
								continue
							}
							if found_len == 0 {
								first_orig_flags = orig_p.flags
							}
							is_opt := .Optional in orig_p.flags
							if !is_opt {
								all_opt = false
							}
							if .Readonly not_in orig_p.flags {
								all_ro = false
							}
							if found_len < len(found_types) && found_len < len(found_opts) {
								found_types[found_len] = orig_p.type_id
								found_opts[found_len] = is_opt
								found_len += 1
							}
						}
						if found_len > 0 {
							key_type := _prop_key_type(c, key_atom, first_orig_flags)
							key_mapper: ct.Mapper_Id
							if data.mapper != ct.MAPPER_ID_NONE {
								key_mapper, _ = ct.make_shadow_simple_mapper(&c.store, data.type_param, key_type)
								key_mapper, _ = ct.merge_mappers(&c.store, key_mapper, data.mapper)
							} else {
								key_mapper, _ = ct.make_simple_mapper(&c.store, data.type_param, key_type)
							}
							val_t := instantiate_type(c, data.template_type, key_mapper)
							if ct.store_kind(&c.store, val_t) == .Indexed_Access && _is_homomorphic_direct_indexed_template(c, data, hs) {
								if found_len >= 2 && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
									for fi in 0 ..< found_len {
										if found_opts[fi] {
											found_types[fi], _ = ct.make_union2(&c.store, found_types[fi], ct.TYPE_UNDEFINED)
										}
									}
								}
								val_t, _ = ct.make_intersection(&c.store, found_types[:found_len])
							}
							pflags: ct.Prop_Flags
							if all_opt {
								pflags += {.Optional}
							}
							if all_ro {
								pflags += {.Readonly}
							}
							if .Numeric_Key in first_orig_flags {
								pflags += {.Numeric_Key}
							}
							switch data.readonly_mod {
							case .None:
							case .Add:
								pflags += {.Readonly}
							case .Remove:
								pflags -= {.Readonly}
							}
							switch data.optional_mod {
							case .None:
							case .Add:
								pflags += {.Optional}
							case .Remove:
								was_opt := .Optional in pflags
								pflags -= {.Optional}
								if was_opt && c.opts.strict_null_checks && !c.opts.exact_optional_property_types && val_t != ct.TYPE_NONE {
									val_t = _strip_undefined(c, val_t)
								}
							}
							return ct.Prop_Info{
								name    = key_atom,
								type_id = val_t,
								flags   = pflags,
							}, true, true, false
						}
					}
				}
			}
			// Check the base constraint of an instantiable homomorphic source (e.g. `Boxified<T>`
			// where `T extends any[]` -> `Box<any>[]`, providing `.pop()`, `.concat()`, etc.).
			base_hs := get_base_constraint_type(c, hs)
			if base_hs != ct.TYPE_NONE && base_hs != hs && base_hs != ct.TYPE_UNKNOWN && base_hs != ct.TYPE_ANY &&
				(ct.store_flags(&c.store, base_hs) & ct.TYPE_FLAGS_INSTANTIABLE) == {} &&
				!(ct.store_kind(&c.store, base_hs) == .Intersection && _has_instantiable_key_source(c, base_hs, 0)) {
				base_mapped := _eval_homomorphic_mapped_for_source(c, data, base_hs)
				if base_mapped != ct.TYPE_NONE && base_mapped != mapped_id {
					if p, ok := get_property_of_type(c, base_mapped, key_atom); ok {
						return p, true, true, false
					}
				}
			}
			return {}, false, true, false
		}
		// Soundness Gate 2: ONLY use lazy lookup when resolved modifiers_type is `.Object`!
		if hh.kind != .Object {
			return {}, false, false, false
		}
		// Arrays are also `.Object` (Type_Reference to Array/ReadonlyArray) — homomorphic array
		// preservation MUST fall back so `Readonly<T[]>` / `Partial<T[]>` preserves array shape!
		if _, _, is_arr := get_array_element_type(c, hs); is_arr {
			return {}, false, false, false
		}

		orig_prop, has_orig := _find_own_keyof_prop_of_object(c, hs, key_atom)
		if !has_orig {
			if c.instantiation_limit_hits == hits_before && !c.oom && c.instantiation_count <= INSTANTIATION_COUNT_BUDGET {
				_lazy_mapped_put(&c.lazy_mapped_props, mapped_id, key_atom, {}, .Missing)
			}
			return {}, false, true, true
		}

		key_type := _prop_key_type(c, key_atom, orig_prop.flags)

		key_mapper: ct.Mapper_Id
		if data.mapper != ct.MAPPER_ID_NONE {
			key_mapper, _ = ct.make_shadow_simple_mapper(&c.store, data.type_param, key_type)
			key_mapper, _ = ct.merge_mappers(&c.store, key_mapper, data.mapper)
		} else {
			key_mapper, _ = ct.make_simple_mapper(&c.store, data.type_param, key_type)
		}

		val_t := instantiate_type(c, data.template_type, key_mapper)
		pflags := orig_prop.flags & {.Optional, .Readonly, .Numeric_Key}
		if c.opts.exact_optional_property_types && (.Optional in orig_prop.flags) &&
			_is_homomorphic_direct_indexed_template(c, data, hs) {
			val_t = orig_prop.type_id
		}
		switch data.readonly_mod {
		case .None:
		case .Add:
			pflags += {.Readonly}
		case .Remove:
			pflags -= {.Readonly}
		}
		switch data.optional_mod {
		case .None:
		case .Add:
			pflags += {.Optional}
		case .Remove:
			was_optional := .Optional in pflags
			pflags -= {.Optional}
			if was_optional && c.opts.strict_null_checks && !c.opts.exact_optional_property_types && val_t != ct.TYPE_NONE {
				val_t = _strip_undefined(c, val_t)
			}
		}

		res := ct.Prop_Info{
			name    = key_atom,
			type_id = val_t,
			flags   = pflags,
		}
		if c.instantiation_limit_hits == hits_before && !c.oom && c.instantiation_count <= INSTANTIATION_COUNT_BUDGET {
			_lazy_mapped_put(&c.lazy_mapped_props, mapped_id, key_atom, res, .Found)
		}
		return res, true, true, true
	}

	// Case B: Non-direct-`keyof` mapped types (`Pick<T, K>`, `Omit<T, K>`, `Record<K, V>`, literal unions).
	constraint := data.constraint_type
	if constraint == ct.TYPE_NONE {
		return {}, false, true, false
	}
	if ct.store_kind(&c.store, constraint) == .Conditional {
		constraint = eval_conditional_type(c, constraint)
	}
	if (ct.store_flags(&c.store, constraint) & ct.TYPE_FLAGS_INSTANTIABLE) != {} ||
		ct.store_kind(&c.store, constraint) == .Union ||
		ct.store_kind(&c.store, constraint) == .Intersection {
		// For instantiable mapped constraints like `Pick<T, Extract<keyof T, 'b'>>`,
		// `Pick<T, Exclude<keyof T, 'a'>>`, `Pick<T | U, keyof (T | U)>` (`keyof T & keyof U`),
		// `Record<Exclude<keyof T, 'b'> | 'c', string>`:
		// substitute `keyof T` with `keyof (base_constraint(T))` to discover guaranteed keys!
		if ct.store_kind(&c.store, constraint) != .Union &&
			((ct.store_flags(&c.store, constraint) & ct.TYPE_FLAGS_INSTANTIABLE) != {} ||
				ct.store_kind(&c.store, constraint) == .Intersection) {
			base_con := _resolve_mapped_constraint_known_keys(c, constraint, 0)
			if base_con != ct.TYPE_NONE && base_con != constraint {
				if matched_k, in_con, _ := _find_concrete_key_in_constraint(c, base_con, key_atom); in_con {
					km: ct.Mapper_Id
					if data.mapper != ct.MAPPER_ID_NONE {
						km, _ = ct.make_shadow_simple_mapper(&c.store, data.type_param, matched_k)
						km, _ = ct.merge_mappers(&c.store, km, data.mapper)
					} else {
						km, _ = ct.make_simple_mapper(&c.store, data.type_param, matched_k)
					}
					val_t := instantiate_type(c, data.template_type, km)
					pflags := ct.Prop_Flags{}
					if data.readonly_mod == .Add {
						pflags += {.Readonly}
					}
					if data.optional_mod == .Add {
						pflags += {.Optional}
					}
					return ct.Prop_Info{
						name    = key_atom,
						type_id = val_t,
						flags   = pflags,
					}, true, true, false
				}
			}
			return {}, false, true, false
		}
	}

	// Soundness Gate 3: explicitly verify `key_atom` membership in concrete constraint `K`!
	matched_key, key_in_con, all_concrete := _find_concrete_key_in_constraint(c, constraint, key_atom)
	if !all_concrete {
		// Mixed concrete + instantiable union constraint (e.g. `Exclude<keyof T, 'b'> | 'c'`
		// or `Required<Omit<Base, keyof P> & P>`): check concrete members first, then resolve
		// instantiable members via base constraints!
		resolved_via_base := false
		if !key_in_con && ct.store_kind(&c.store, constraint) == .Union {
			base_con := _resolve_mapped_constraint_known_keys(c, constraint, 0)
			if base_con != ct.TYPE_NONE && base_con != constraint {
				matched_key, key_in_con, _ = _find_concrete_key_in_constraint(c, base_con, key_atom)
				resolved_via_base = key_in_con
			}
		}
		if key_in_con {
			km: ct.Mapper_Id
			if data.mapper != ct.MAPPER_ID_NONE {
				km, _ = ct.make_shadow_simple_mapper(&c.store, data.type_param, matched_key)
				km, _ = ct.merge_mappers(&c.store, km, data.mapper)
			} else {
				km, _ = ct.make_simple_mapper(&c.store, data.type_param, matched_key)
			}
			val_t := instantiate_type(c, data.template_type, km)
			if resolved_via_base && data.optional_mod == .Remove && _is_instantiable_type(c, val_t) {
				if base_m := get_mapped_base_constraint(c, mapped_id); base_m != mapped_id && base_m != ct.TYPE_NONE && base_m != ct.TYPE_ERROR {
					if bp, bp_ok := get_property_of_type(c, base_m, key_atom); bp_ok {
						return bp, true, true, false
					}
				}
			}
			pflags := ct.Prop_Flags{}
			if hom_s, has_hs := _steady_type_map_get(&c.mapped_homomorphic_src, mapped_id); has_hs && hom_s != ct.TYPE_NONE {
				if orig, orig_ok := get_property_of_type(c, hom_s, key_atom); orig_ok {
					pflags = orig.flags & {.Optional, .Readonly}
					if ct.store_kind(&c.store, val_t) == .Indexed_Access &&
						ct.store_kind(&c.store, _unwrap_algebra_wrapper(c, hom_s)) == .Intersection &&
						_is_homomorphic_direct_indexed_template(c, data, hom_s) {
						val_t = orig.type_id
					}
				}
			}
			switch data.readonly_mod {
			case .None:
			case .Add:
				pflags += {.Readonly}
			case .Remove:
				pflags -= {.Readonly}
			}
			switch data.optional_mod {
			case .None:
			case .Add:
				pflags += {.Optional}
			case .Remove:
				was_optional := .Optional in pflags
				pflags -= {.Optional}
				if was_optional && c.opts.strict_null_checks && !c.opts.exact_optional_property_types && val_t != ct.TYPE_NONE {
					val_t = _strip_undefined(c, val_t)
				}
			}
			return ct.Prop_Info{
				name    = key_atom,
				type_id = val_t,
				flags   = pflags,
			}, true, true, false
		}
		return {}, false, false, false
	}
	if !key_in_con {
		if c.instantiation_limit_hits == hits_before && !c.oom && c.instantiation_count <= INSTANTIATION_COUNT_BUDGET {
			_lazy_mapped_put(&c.lazy_mapped_props, mapped_id, key_atom, {}, .Missing)
		}
		return {}, false, true, true
	}

	key_mapper: ct.Mapper_Id
	if data.mapper != ct.MAPPER_ID_NONE {
		key_mapper, _ = ct.make_shadow_simple_mapper(&c.store, data.type_param, matched_key)
		key_mapper, _ = ct.merge_mappers(&c.store, key_mapper, data.mapper)
	} else {
		key_mapper, _ = ct.make_simple_mapper(&c.store, data.type_param, matched_key)
	}

	val_t := instantiate_type(c, data.template_type, key_mapper)

	pflags: ct.Prop_Flags
	homomorphic_src, _ := _steady_type_map_get(&c.mapped_homomorphic_src, mapped_id)
	if homomorphic_src != ct.TYPE_NONE {
		if orig, orig_ok := get_property_of_type(c, homomorphic_src, key_atom); orig_ok {
			pflags = orig.flags & {.Optional, .Readonly}
			if c.opts.exact_optional_property_types && (.Optional in orig.flags) &&
				_is_homomorphic_direct_indexed_template(c, data, homomorphic_src) {
				val_t = orig.type_id
			} else if ct.store_kind(&c.store, val_t) == .Indexed_Access &&
				ct.store_kind(&c.store, _unwrap_algebra_wrapper(c, homomorphic_src)) == .Intersection &&
				_is_homomorphic_direct_indexed_template(c, data, homomorphic_src) {
				val_t = orig.type_id
			}
		}
	}
	switch data.readonly_mod {
	case .None:
	case .Add:
		pflags += {.Readonly}
	case .Remove:
		pflags -= {.Readonly}
	}
	switch data.optional_mod {
	case .None:
	case .Add:
		pflags += {.Optional}
	case .Remove:
		was_optional := .Optional in pflags
		pflags -= {.Optional}
		if was_optional && c.opts.strict_null_checks && !c.opts.exact_optional_property_types && val_t != ct.TYPE_NONE {
			val_t = _strip_undefined(c, val_t)
		}
	}

	res := ct.Prop_Info{
		name    = key_atom,
		type_id = val_t,
		flags   = pflags,
	}
	if c.instantiation_limit_hits == hits_before && !c.oom && c.instantiation_count <= INSTANTIATION_COUNT_BUDGET {
		_lazy_mapped_put(&c.lazy_mapped_props, mapped_id, key_atom, res, .Found)
	}
	return res, true, true, true
}

@(private = "file", require_results)
_is_homomorphic_direct_indexed_template :: proc(
	c: ^Checker,
	data: ct.Mapped_Data,
	homomorphic_src: ct.Type_Id,
) -> bool {
	if data.template_type == ct.TYPE_NONE || homomorphic_src == ct.TYPE_NONE {
		return false
	}
	if ct.store_kind(&c.store, data.template_type) != .Indexed_Access {
		return false
	}
	ia := ct.store_indexed_access(&c.store, data.template_type)
	if ia == nil || ia.index_type != data.type_param {
		return false
	}
	hs := _unwrap_algebra_wrapper(c, homomorphic_src)
	if _unwrap_algebra_wrapper(c, ia.object_type) == hs {
		return true
	}
	if data.mapper != ct.MAPPER_ID_NONE {
		return _unwrap_algebra_wrapper(c, instantiate_type(c, ia.object_type, data.mapper)) == hs
	}
	return false
}

@(private = "file", require_results)
_mapped_index_key_matches :: proc(c: ^Checker, idx_key, query_key: ct.Type_Id) -> bool {
	kf := ct.store_flags(&c.store, query_key)
	if idx_key == ct.TYPE_NUMBER {
		return (kf & ct.TYPE_FLAGS_NUMBER_LIKE) != {}
	}
	if idx_key == ct.TYPE_STRING {
		return (kf & (ct.TYPE_FLAGS_STRING_LIKE | ct.TYPE_FLAGS_NUMBER_LIKE)) != {}
	}
	if idx_key == ct.TYPE_ES_SYMBOL {
		return (kf & ct.TYPE_FLAGS_ES_SYMBOL_LIKE) != {}
	}
	return is_type_assignable_to(c, query_key, idx_key)
}

// Lazily project index signatures of a Mapped type without materializing all named properties!
@(private = "package", require_results)
get_index_value_of_mapped_type :: proc(
	c: ^Checker,
	mapped_id, key_type: ct.Type_Id,
) -> (ct.Type_Id, bool, bool /* handled */) {
	if c == nil || mapped_id == ct.TYPE_NONE || key_type == ct.TYPE_NONE {
		return ct.TYPE_NONE, false, false
	}
	md := _ensure_mapped_template_populated(c, mapped_id)
	if md == nil || md.template_type == ct.TYPE_NONE {
		return ct.TYPE_NONE, false, false
	}
	if md.resolved_object != ct.TYPE_NONE {
		vt, ok := get_index_value_of_type(c, md.resolved_object, key_type)
		return vt, ok, true
	}
	data := md^
	if data.name_type != ct.TYPE_NONE {
		return ct.TYPE_NONE, false, false
	}
	if c.lazy_mapped_depth >= 16 {
		return ct.TYPE_NONE, false, false
	}
	c.lazy_mapped_depth += 1
	defer c.lazy_mapped_depth -= 1

	// Collect candidate index-signature key types from either `keyof Obj` or concrete constraint `K`.
	cand_keys: [dynamic; 8]ct.Type_Id
	if idx_t := ct.store_index_type(&c.store, data.constraint_type); idx_t != nil {
		hs := _unwrap_algebra_wrapper(c, _mapped_resolve_index_target(c, data, idx_t.target))
		hh := ct.store_header(&c.store, hs)
		if hh == nil {
			return ct.TYPE_NONE, false, false
		}
		if (hh.flags & ct.TYPE_FLAGS_INSTANTIABLE) != {} ||
			(hh.kind == .Intersection && _has_instantiable_key_source(c, hs, 0)) {
			// Homomorphic array/tuple mapped type (`{ [I in keyof K]: F<K[I]> }` where `K extends unknown[]`):
			// numeric indexing resolves by substituting `I := number` into the template!
			// Also project string/symbol/explicit-number index signatures when the non-nullish base
			// constraint of `hs` (e.g. `T extends Maybe<AnyObject>`) exposes one (P15).
			kf := ct.store_flags(&c.store, key_type)
			base_hs := get_base_constraint_type(c, hs)
			non_null_base := _strip_null_undefined(c, base_hs)
			if ((kf & ct.TYPE_FLAGS_NUMBER_LIKE) != {}) || _is_numeric_string_template_type(c, key_type) {
				arr_base := base_hs if base_hs != ct.TYPE_NONE else non_null_base
				if is_arr_tup, _ := _is_array_or_tuple_like(c, arr_base); is_arr_tup {
					key_m: ct.Mapper_Id
					if data.mapper != ct.MAPPER_ID_NONE {
						key_m, _ = ct.make_shadow_simple_mapper(&c.store, data.type_param, ct.TYPE_NUMBER)
						key_m, _ = ct.merge_mappers(&c.store, key_m, data.mapper)
					} else {
						key_m, _ = ct.make_simple_mapper(&c.store, data.type_param, ct.TYPE_NUMBER)
					}
					val_t := instantiate_type(c, data.template_type, key_m)
					if data.optional_mod == .Add && c.opts.strict_null_checks {
						val_t, _ = ct.make_union2(&c.store, val_t, ct.TYPE_UNDEFINED)
					}
					return val_t, true, true
				}
			}
			if non_null_base != ct.TYPE_NONE && non_null_base != ct.TYPE_NEVER &&
				non_null_base != ct.TYPE_UNKNOWN && non_null_base != hs {
				proj_key := ct.TYPE_NONE
				if (kf & ct.TYPE_FLAGS_STRING_LIKE) != {} {
					if _, has_str := get_index_value_of_type(c, non_null_base, ct.TYPE_STRING); has_str {
						proj_key = ct.TYPE_STRING
					}
				} else if (kf & ct.TYPE_FLAGS_NUMBER_LIKE) != {} {
					if _, has_num := get_index_value_of_type(c, non_null_base, ct.TYPE_NUMBER, allow_string_fallback = false); has_num {
						proj_key = ct.TYPE_NUMBER
					}
				} else if (kf & ct.TYPE_FLAGS_ES_SYMBOL_LIKE) != {} {
					if _, has_sym := get_index_value_of_type(c, non_null_base, ct.TYPE_ES_SYMBOL); has_sym {
						proj_key = ct.TYPE_ES_SYMBOL
					}
				}
				if proj_key != ct.TYPE_NONE {
					key_m: ct.Mapper_Id
					if data.mapper != ct.MAPPER_ID_NONE {
						key_m, _ = ct.make_shadow_simple_mapper(&c.store, data.type_param, proj_key)
						key_m, _ = ct.merge_mappers(&c.store, key_m, data.mapper)
					} else {
						key_m, _ = ct.make_simple_mapper(&c.store, data.type_param, proj_key)
					}
					val_t := instantiate_type(c, data.template_type, key_m)
					if data.optional_mod == .Add && c.opts.strict_null_checks {
						val_t, _ = ct.make_union2(&c.store, val_t, ct.TYPE_UNDEFINED)
					}
					return val_t, true, true
				}
			}
			return ct.TYPE_NONE, false, true
		}
		if hh.kind != .Object {
			return ct.TYPE_NONE, false, false
		}
		if _, _, is_arr := get_array_element_type(c, hs); is_arr {
			return ct.TYPE_NONE, false, false
		}

		// Inspect `hs`'s index infos (lazily on generic Type_Reference!).
		src_id := hs
		ref_mapper := ct.MAPPER_ID_NONE
		if (.Reference in hh.object_flags) && (.Members_Resolved not_in hh.object_flags) {
			if robj := ct.store_object(&c.store, hs); robj != nil && robj.target != ct.TYPE_NONE {
				src_id = robj.target
				ref_mapper = _get_or_create_ref_mapper(c, hs, src_id)
			}
		}
		ensure_object_members_resolved(c, src_id)
		src_obj := ct.store_object(&c.store, src_id)
		if src_obj != nil {
			idxs := ct.object_index_infos(&c.store, src_obj)
			idx_count := len(idxs)
			for i in 0 ..< idx_count {
				ii := ct.object_index_infos(&c.store, ct.store_object(&c.store, src_id))[i]
				kt := ii.key_type
				if ref_mapper != ct.MAPPER_ID_NONE && could_contain_type_variables(c, kt) {
					kt = instantiate_type(c, kt, ref_mapper)
				}
				if kt == ct.TYPE_STRING {
					if len(cand_keys) < cap(cand_keys) {
						append(&cand_keys, ct.TYPE_STRING)
					}
					if len(cand_keys) < cap(cand_keys) {
						append(&cand_keys, ct.TYPE_NUMBER)
					}
				} else if len(cand_keys) < cap(cand_keys) {
					append(&cand_keys, kt)
				}
			}
		}
	} else {
		constraint := data.constraint_type
		if constraint == ct.TYPE_NONE {
			return ct.TYPE_NONE, false, true
		}
		if ct.store_kind(&c.store, constraint) == .Conditional {
			constraint = eval_conditional_type(c, constraint)
		}
		if (ct.store_flags(&c.store, constraint) & ct.TYPE_FLAGS_INSTANTIABLE) != {} {
			return ct.TYPE_NONE, false, true
		}
		if ct.store_kind(&c.store, constraint) == .Union {
			if u := ct.store_union(&c.store, constraint); u != nil {
				m_stack: [16]ct.Type_Id = ---
				members, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
				if len(members) != len(u.types) {
					return ct.TYPE_NONE, false, false
				}
				defer if m_heap {
					delete(members, c.heap_alloc)
				}
				for m in members {
					if ik := _mapped_key_index_signature_kind(c, m); ik != ct.TYPE_NONE {
						if len(cand_keys) < cap(cand_keys) {
							append(&cand_keys, ik)
						}
					}
				}
			}
		} else if ik := _mapped_key_index_signature_kind(c, constraint); ik != ct.TYPE_NONE {
			append(&cand_keys, ik)
		}
	}

	if len(cand_keys) == 0 {
		return ct.TYPE_NONE, false, true
	}

	// Prefer exact number match for numeric queries, then string, then symbol, then general assignable!
	kf := ct.store_flags(&c.store, key_type)
	want_num := (kf & ct.TYPE_FLAGS_NUMBER_LIKE) != {}
	want_str := (kf & ct.TYPE_FLAGS_STRING_LIKE) != {}
	want_sym := (kf & ct.TYPE_FLAGS_ES_SYMBOL_LIKE) != {}

	chosen_key := ct.TYPE_NONE
	if want_num {
		for ck in cand_keys {
			if ck == ct.TYPE_NUMBER {
				chosen_key = ck
				break
			}
		}
		if chosen_key == ct.TYPE_NONE {
			for ck in cand_keys {
				if ck == ct.TYPE_STRING {
					chosen_key = ck
					break
				}
			}
		}
	}
	if chosen_key == ct.TYPE_NONE && want_str {
		for ck in cand_keys {
			if ck == ct.TYPE_STRING {
				chosen_key = ck
				break
			}
		}
	}
	if chosen_key == ct.TYPE_NONE && want_sym {
		for ck in cand_keys {
			if ck == ct.TYPE_ES_SYMBOL {
				chosen_key = ck
				break
			}
		}
	}
	if chosen_key == ct.TYPE_NONE {
		for ck in cand_keys {
			if _mapped_index_key_matches(c, ck, key_type) {
				chosen_key = ck
				break
			}
		}
	}
	if chosen_key == ct.TYPE_NONE {
		return ct.TYPE_NONE, false, true
	}

	key_mapper: ct.Mapper_Id
	if data.mapper != ct.MAPPER_ID_NONE {
		key_mapper, _ = ct.make_shadow_simple_mapper(&c.store, data.type_param, chosen_key)
		key_mapper, _ = ct.merge_mappers(&c.store, key_mapper, data.mapper)
	} else {
		key_mapper, _ = ct.make_simple_mapper(&c.store, data.type_param, chosen_key)
	}
	val_t := instantiate_type(c, data.template_type, key_mapper)
	if data.optional_mod == .Add && c.opts.strict_null_checks {
		val_t, _ = ct.make_union2(&c.store, val_t, ct.TYPE_UNDEFINED)
	}
	return val_t, true, true
}

@(private = "package", require_results)
_is_mapped_index_readonly :: proc(
	c: ^Checker,
	mapped_id, key_type: ct.Type_Id,
) -> (bool, bool /* handled */) {
	md := ct.store_mapped(&c.store, mapped_id)
	if md == nil || md.resolved_object != ct.TYPE_NONE || md.name_type != ct.TYPE_NONE {
		return false, false
	}
	data := md^
	_, has_idx, idx_handled := get_index_value_of_mapped_type(c, mapped_id, key_type)
	if !idx_handled {
		return false, false
	}
	if !has_idx {
		return false, true
	}
	switch data.readonly_mod {
	case .Add:
		return true, true
	case .Remove:
		return false, true
	case .None:
		homomorphic_src := ct.TYPE_NONE
		if idx_t := ct.store_index_type(&c.store, data.constraint_type); idx_t != nil {
			homomorphic_src = _unwrap_algebra_wrapper(c, _mapped_resolve_index_target(c, data, idx_t.target))
		} else {
			homomorphic_src, _ = _steady_type_map_get(&c.mapped_homomorphic_src, mapped_id)
		}
		if homomorphic_src != ct.TYPE_NONE {
			return _is_source_index_readonly(c, homomorphic_src, key_type), true
		}
		return false, true
	}
	return false, true
}

// Evaluate a Mapped type into a concrete Object, Tuple, or Array when its constraint
// (or homomorphic source) is concrete.
@(require_results)
eval_mapped_type :: proc(
	c: ^Checker,
	mapped_id: ct.Type_Id,
	homomorphic_src_hint: ct.Type_Id = ct.TYPE_NONE,
	is_direct_keyof: bool = false,
) -> ct.Type_Id {
	md := _ensure_mapped_template_populated(c, mapped_id)
	if md == nil || md.template_type == ct.TYPE_NONE {
		return mapped_id
	}
	if md.resolved_object != ct.TYPE_NONE {
		return md.resolved_object
	}
	if !_bump_instantiation_budget(c) {
		return ct.TYPE_ERROR
	}
	if c.mapped_eval_depth >= MAX_MAPPED_EVAL_DEPTH || (md.is_recursive && c.mapped_eval_depth >= MAX_RECURSIVE_MAPPED_EVAL_DEPTH) {
		return mapped_id
	}
	if md.decl != binder.NODE_REF_NONE {
		same_decl_count := 0
		scan_n := min(c.mapped_eval_depth, len(c.mapped_eval_decls))
		for i in 0 ..< scan_n {
			if c.mapped_eval_decls[i] == md.decl {
				same_decl_count += 1
			}
		}
		if same_decl_count >= MAX_RECURSIVE_MAPPED_EVAL_DEPTH {
			return mapped_id
		}
	}
	if c.mapped_eval_depth < len(c.mapped_eval_decls) {
		c.mapped_eval_decls[c.mapped_eval_depth] = md.decl
	}
	c.mapped_eval_depth += 1
	defer c.mapped_eval_depth -= 1

	hits_before := c.instantiation_limit_hits
	data := md^

	// Preserve homomorphic source when constraint was simplified out of `.Index`.
	if homomorphic_src_hint != ct.TYPE_NONE && ct.store_kind(&c.store, data.constraint_type) != .Index {
		_steady_type_map_put(&c.mapped_homomorphic_src, mapped_id, homomorphic_src_hint)
	}

	// Detect homomorphic source strictly from direct `keyof S` or an instantiable constraint
	// whose base constraint is `keyof S` (e.g. `Pick<T, K>` and `Omit<T, K>`).
	// Non-homomorphic mapped types (e.g. `type Keys = keyof User; { [K in Keys]: User[K] }`) MUST NOT
	// preserve optionality/readonly modifiers from `User`.
	homomorphic_src := homomorphic_src_hint
	direct_keyof := is_direct_keyof
	if homomorphic_src == ct.TYPE_NONE {
		if idx_t := ct.store_index_type(&c.store, data.constraint_type); idx_t != nil {
			homomorphic_src = _mapped_resolve_index_target(c, data, idx_t.target)
			direct_keyof = true
		} else if hs, ok := _steady_type_map_get(&c.mapped_homomorphic_src, mapped_id); ok {
			homomorphic_src = hs
		} else if (ct.store_flags(&c.store, data.constraint_type) & ct.TYPE_FLAGS_INSTANTIABLE) != {} &&
			_is_decl_homomorphic_constraint(c, data.decl) {
			if base_con := get_base_constraint_type(c, data.constraint_type); base_con != ct.TYPE_NONE {
				if con_idx_t := ct.store_index_type(&c.store, base_con); con_idx_t != nil {
					homomorphic_src = _mapped_resolve_index_target(c, data, con_idx_t.target)
				}
			}
		}
	}

	// Homomorphic direct `[P in keyof S]` special rules.
	// Union distribution (`EvA | EvB`) and `never`/primitive pass-through apply even with
	// `as NameType` key remapping (matching `tsgo` `instantiateMappedType`), while tuple/array
	// preservation and `any`-as-array rules apply only without `as NameType`.
	if direct_keyof && homomorphic_src != ct.TYPE_NONE {
		hs := _unwrap_algebra_wrapper(c, homomorphic_src)
		hh := ct.store_header(&c.store, hs)
		if hh != nil {
			if .Error_Flag in hh.flags {
				return ct.TYPE_ERROR
			}
			// Distribute homomorphic mapped type over unions BEFORE deferring for instantiability
			// (matching `tsgo` `instantiateMappedType`):
			// `Partial<A | B>` -> `Partial<A> | Partial<B>`,
			// `Partial<U1 | U2 | T>` -> `Partial<U1> | Partial<U2> | Partial<T>`,
			// AND `HomomorphicOmit<EvA | EvB, K>` -> `HomomorphicOmit<EvA, K> | HomomorphicOmit<EvB, K>`!
			if hh.kind == .Union {
				u := ct.store_union(&c.store, hs)
				if u != nil && len(u.types) > 0 {
					members, m_err := make([]ct.Type_Id, len(u.types), c.heap_alloc)
					if m_err != nil {
						return mapped_id
					}
					defer delete(members, c.heap_alloc)
					copy(members, u.types)

					parts, p_err := make([]ct.Type_Id, len(members), c.heap_alloc)
					if p_err != nil {
						return mapped_id
					}
					defer delete(parts, c.heap_alloc)
					for m, i in members {
						parts[i] = _eval_homomorphic_mapped_for_source(c, data, m)
					}
					res, _ := ct.make_union(&c.store, parts)
					if c.instantiation_limit_hits == hits_before && !c.oom && c.instantiation_count <= INSTANTIATION_COUNT_BUDGET {
						if md_now := ct.store_mapped(&c.store, mapped_id); md_now != nil {
							md_now.resolved_object = res
						}
					}
					return res
				}
			}
			// Still instantiable (uninstantiated generic T, or intersection containing generic T): keep deferred.
			if _has_instantiable_key_source(c, hs, 0) {
				return mapped_id
			}

			// Primitives / null / undefined / void / never pass through homomorphic mapped types!
			// (`any` maps over `keyof any` as index signatures, or maps to an array if the
			// homomorphic type variable has an array/tuple constraint, matching `tsgo`.)
			if (.Never in hh.flags) || (hh.flags & ct.TYPE_FLAGS_PRIMITIVE) != {} {
				if md_now := ct.store_mapped(&c.store, mapped_id); md_now != nil {
					md_now.resolved_object = hs
				}
				return hs
			}
			if data.name_type == ct.TYPE_NONE {
				if .Any in hh.flags {
					if data.origin != ct.TYPE_NONE {
						if orig_md := ct.store_mapped(&c.store, data.origin); orig_md != nil {
							if orig_idx := ct.store_index_type(&c.store, orig_md.constraint_type); orig_idx != nil &&
								ct.store_kind(&c.store, orig_idx.target) == .Type_Parameter {
								if src_con := get_type_param_constraint(c, orig_idx.target); src_con != ct.TYPE_NONE && _is_all_array_or_tuple_type(c, src_con, 0) {
									res := _eval_homomorphic_mapped_array(c, data, false)
									if c.instantiation_limit_hits == hits_before && !c.oom && c.instantiation_count <= INSTANTIATION_COUNT_BUDGET {
										if md_now := ct.store_mapped(&c.store, mapped_id); md_now != nil {
											md_now.resolved_object = res
										}
									}
									return res
								}
							}
						}
					}
				}
				if .Unknown in hh.flags {
					if md_now := ct.store_mapped(&c.store, mapped_id); md_now != nil {
						md_now.resolved_object = ct.TYPE_EMPTY_OBJECT
					}
					return ct.TYPE_EMPTY_OBJECT
				}

				// Homomorphic Tuple preservation (`Partial<[string, number]>` -> `[string?, number?]`,
				// `Readonly<[string, number]>` -> `readonly [string, number]`,
				// `Boxify<[string, number]>` -> `[Box<string>, Box<number>]`)!
				if hh.kind == .Tuple {
					res := _eval_homomorphic_mapped_tuple(c, data, hs)
					if c.instantiation_limit_hits == hits_before && !c.oom && c.instantiation_count <= INSTANTIATION_COUNT_BUDGET {
						if md_now := ct.store_mapped(&c.store, mapped_id); md_now != nil {
							md_now.resolved_object = res
						}
					}
					return res
				}

				// Homomorphic Array preservation (`Readonly<number[]>` -> `readonly number[]`,
				// `Boxify<string[]>` -> `Box<string>[]`)!
				if _, is_ro, is_arr := get_array_element_type(c, hs); is_arr {
					res := _eval_homomorphic_mapped_array(c, data, is_ro)
					if c.instantiation_limit_hits == hits_before && !c.oom && c.instantiation_count <= INSTANTIATION_COUNT_BUDGET {
						if md_now := ct.store_mapped(&c.store, mapped_id); md_now != nil {
							md_now.resolved_object = res
						}
					}
					return res
				}
			}
		}
	}

	// Evaluate concrete constraint keys.
	constraint := data.constraint_type
	if constraint == ct.TYPE_NONE {
		return mapped_id
	}
	if ct.store_kind(&c.store, constraint) == .Conditional {
		constraint = eval_conditional_type(c, constraint)
	}
	if ct.store_kind(&c.store, constraint) == .Index {
		if idx_t := ct.store_index_type(&c.store, constraint); idx_t != nil {
			constraint = eval_keyof_type(c, _mapped_resolve_index_target(c, data, idx_t.target))
		}
	}
	if constraint == ct.TYPE_ERROR || (.Error_Flag in ct.store_flags(&c.store, constraint)) {
		if c.instantiation_limit_hits > hits_before || c.oom || c.file_aborted || c.store.budget_exceeded {
			return ct.TYPE_ERROR
		}
		constraint = ct.TYPE_ANY
	}
	if (ct.store_flags(&c.store, constraint) & ct.TYPE_FLAGS_INSTANTIABLE) != {} {
		return mapped_id
	}

	keys, k_err := make([dynamic]ct.Type_Id, 0, 8, c.heap_alloc)
	if k_err != nil {
		return mapped_id
	}
	defer delete(keys)

	// Homomorphic direct `[P in keyof S]` over an `.Object` or `.Intersection` (e.g.
	// `Flatten<A & Record<string, unknown>>` or `Partial<{ a: string; [x: string]: unknown }>`):
	// collect ALL named property keys AND ALL index signature keys WITHOUT running `make_union`
	// across them (otherwise `string` index signatures absorb & wipe out all named properties!).
	used_homomorphic_keys := false
	if direct_keyof && homomorphic_src != ct.TYPE_NONE {
		hs := _unwrap_algebra_wrapper(c, homomorphic_src)
		hk := ct.store_kind(&c.store, hs)
		if (hk == .Object || hk == .Intersection) && !_is_instantiable_type(c, hs) {
			_collect_homomorphic_mapped_keys(c, hs, &keys, 0)
			used_homomorphic_keys = true
		}
	}

	// `{ [P in any]: V }` (without `as NameType`) creates string/number/symbol index signatures
	// with `P` bound to `any` (matching `tsgo`).
	is_any_constraint := false
	if !used_homomorphic_keys {
		if constraint == ct.TYPE_ANY && data.name_type == ct.TYPE_NONE {
			is_any_constraint = true
			_, _ = append(&keys, ct.TYPE_STRING)
			_, _ = append(&keys, ct.TYPE_NUMBER)
			_, _ = append(&keys, ct.TYPE_ES_SYMBOL)
		} else if ct.store_kind(&c.store, constraint) == .Union {
			if u := ct.store_union(&c.store, constraint); u != nil {
				for m in u.types {
					_, _ = append(&keys, m)
				}
			}
		} else if constraint != ct.TYPE_NEVER {
			_, _ = append(&keys, constraint)
		}
	}

	// Ensure all constraint elements are concrete:
	// - Without `as NameType`, elements must be concrete property keys (literals, primitives, template literals, unique symbols).
	// - With `as NameType` (TS 4.1+ key remapping, e.g. `[E in Event as E['kind']]`), elements may be any non-instantiable types.
	if data.name_type != ct.TYPE_NONE {
		for k in keys {
			if _is_instantiable_type(c, k) {
				return mapped_id
			}
		}
	} else {
		for k in keys {
			kf := ct.store_flags(&c.store, k)
			if (kf & (ct.Type_Flags{.String_Literal, .Number_Literal, .String, .Number, .ES_Symbol, .Unique_ES_Symbol, .Template_Literal})) == {} &&
				_mapped_key_index_signature_kind(c, k) == ct.TYPE_NONE {
				return mapped_id
			}
		}
	}

	obj_flags := ct.Object_Flags{.Anonymous, .Base_Types_Resolved}
	if data.is_recursive {
		obj_flags += {.Members_Resolving}
	}
	obj_id, o_err := ct.make_object_type(&c.store, obj_flags)
	if o_err != nil {
		return mapped_id
	}
	ct.store_object(&c.store, obj_id).decl = data.decl
	// Pre-bind `resolved_object = obj_id` BEFORE instantiating property templates so
	// self-recursive AND mutually-recursive mapped types resolve coinductively back to
	// `obj_id` in O(1). Only mark `.Members_Resolving` and bump `c.members_resolving_depth`
	// when `data.is_recursive` so non-recursive mapped types keep steady/relation caches hot!
	if md_pre := ct.store_mapped(&c.store, mapped_id); md_pre != nil {
		md_pre.resolved_object = obj_id
	}
	mb_mark := member_builder_push(c, obj_id)
	defer member_builder_pop(c, mb_mark)
	if data.is_recursive {
		c.members_resolving_depth += 1
	}
	defer if data.is_recursive {
		c.members_resolving_depth -= 1
	}

	// Merge overlapping string/number literal keys (e.g. two distinct string enums sharing
	// value `"cat"` in `{ [V in EnumA | EnumB]: Extract<..., { type: V }>[] }`) into a single
	// union key `EnumA.CAT | EnumB.CAT` BEFORE instantiating the template so the property is not
	// overwritten by the last enum member!
	if data.name_type == ct.TYPE_NONE && !is_any_constraint && len(keys) > 1 {
		_merge_overlapping_literal_mapped_keys(c, &keys)
	}

	remapped_prop_idx: map[str.Atom]int
	if data.name_type != ct.TYPE_NONE && len(keys) > 32 {
		if m, m_err := make(map[str.Atom]int, len(keys), c.heap_alloc); m_err == nil {
			remapped_prop_idx = m
		}
	}
	defer if remapped_prop_idx.allocator.procedure != nil {
		delete(remapped_prop_idx)
	}

	for k in keys {
		if !_bump_instantiation_budget(c) || _should_abort_instantiation(c, hits_before) {
			if md_abort := ct.store_mapped(&c.store, mapped_id); md_abort != nil {
				md_abort.resolved_object = ct.TYPE_NONE
			}
			return ct.TYPE_ERROR
		}
		if len(c.member_builder.props) - mb_mark.props_base >= MAX_MAPPED_OBJECT_PROPS {
			if md_abort := ct.store_mapped(&c.store, mapped_id); md_abort != nil {
				md_abort.resolved_object = ct.TYPE_NONE
			}
			_emit_complexity_limit_once(c, {}, "mapped_object_prop_limit")
			return ct.TYPE_ERROR
		}
		bind_key := ct.TYPE_ANY if is_any_constraint else k
		key_mapper: ct.Mapper_Id
		if data.mapper != ct.MAPPER_ID_NONE {
			key_mapper, _ = ct.make_shadow_simple_mapper(&c.store, data.type_param, bind_key)
			key_mapper, _ = ct.merge_mappers(&c.store, key_mapper, data.mapper)
		} else {
			key_mapper, _ = ct.make_simple_mapper(&c.store, data.type_param, bind_key)
		}

		// Key remapping (`as NameType`): if evaluates to `never`, filter key out!
		// If remapped key is still instantiable, defer the mapped type.
		out_key := k
		if data.name_type != ct.TYPE_NONE {
			out_key = instantiate_type(c, data.name_type, key_mapper)
			if _is_instantiable_type(c, out_key) {
				if md_abort := ct.store_mapped(&c.store, mapped_id); md_abort != nil {
					md_abort.resolved_object = ct.TYPE_NONE
				}
				return mapped_id
			}
			if out_key == ct.TYPE_NEVER {
				continue
			}
		}

		val_t := instantiate_type(c, data.template_type, key_mapper)

		// Collect output keys (zero heap alloc for the common non-union case; supports union from `as NameType`).
		out_keys_stack: [1]ct.Type_Id = {out_key}
		out_keys: []ct.Type_Id
		out_keys_buf: []ct.Type_Id
		if ct.store_kind(&c.store, out_key) == .Union {
			if ou := ct.store_union(&c.store, out_key); ou != nil && len(ou.types) > 0 {
				if data.name_type == ct.TYPE_NONE {
					// Merged overlapping literal keys (e.g. `E1.CAT | E2.CAT`) share one property name.
					out_keys_stack[0] = ou.types[0]
					out_keys = out_keys_stack[:]
				} else if buf, ok_err := make([]ct.Type_Id, len(ou.types), c.heap_alloc); ok_err == nil {
					out_len := 0
					for om in ou.types {
						if om != ct.TYPE_NEVER {
							buf[out_len] = om
							out_len += 1
						}
					}
					out_keys_buf = buf
					out_keys = buf[:out_len]
				}
			}
		} else if out_key != ct.TYPE_NEVER {
			out_keys = out_keys_stack[:]
		}

		orig_prop_atom := str.ATOM_NONE
		if orig_lit := ct.store_literal(&c.store, k); orig_lit != nil {
			orig_prop_atom = orig_lit.str_atom if orig_lit.kind == .String else intern_str(c, orig_lit.raw_text)
		} else if ct.store_kind(&c.store, k) == .Unique_Symbol {
			orig_prop_atom = _unique_symbol_key_atom(c, k)
		} else if ct.store_kind(&c.store, k) == .Union {
			if ku := ct.store_union(&c.store, k); ku != nil && len(ku.types) > 0 {
				if ku_lit := ct.store_literal(&c.store, ku.types[0]); ku_lit != nil {
					orig_prop_atom = ku_lit.str_atom if ku_lit.kind == .String else intern_str(c, ku_lit.raw_text)
				}
			}
		}

		for ok_id in out_keys {
			if !_bump_instantiation_budget(c) {
				if len(out_keys_buf) > 0 {
					delete(out_keys_buf, c.heap_alloc)
				}
				if md_abort := ct.store_mapped(&c.store, mapped_id); md_abort != nil {
					md_abort.resolved_object = ct.TYPE_NONE
				}
				return ct.TYPE_ERROR
			}
			if len(c.member_builder.props) - mb_mark.props_base >= MAX_MAPPED_OBJECT_PROPS {
				if len(out_keys_buf) > 0 {
					delete(out_keys_buf, c.heap_alloc)
				}
				if md_abort := ct.store_mapped(&c.store, mapped_id); md_abort != nil {
					md_abort.resolved_object = ct.TYPE_NONE
				}
				_emit_complexity_limit_once(c, {}, "mapped_object_prop_limit")
				return ct.TYPE_ERROR
			}
			if idx_key := _mapped_key_index_signature_kind(c, ok_id); idx_key != ct.TYPE_NONE {
				is_ro := data.readonly_mod == .Add
				if data.readonly_mod == .None && homomorphic_src != ct.TYPE_NONE {
					is_ro = _is_source_index_readonly(c, homomorphic_src, idx_key)
				}
				idx_val := val_t
				if data.optional_mod == .Add && c.opts.strict_null_checks {
					idx_val, _ = ct.make_union2(&c.store, idx_val, ct.TYPE_UNDEFINED)
				}
				merged_idx := false
				for &existing in c.member_builder.index_infos[mb_mark.indexes_base:] {
					if existing.key_type == idx_key {
						if existing.value_type != idx_val {
							existing.value_type, _ = ct.make_union2(&c.store, existing.value_type, idx_val)
						}
						existing.is_readonly = existing.is_readonly && is_ro
						merged_idx = true
						break
					}
				}
				if !merged_idx {
					member_builder_add_index_info(c, mb_mark, ct.Index_Info{
						key_type    = idx_key,
						value_type  = idx_val,
						is_readonly = is_ro,
					})
				}
				continue
			}

			prop_atom := str.ATOM_NONE
			is_numeric_key := false
			if lit := ct.store_literal(&c.store, ok_id); lit != nil {
				if lit.kind == .String {
					prop_atom = lit.str_atom
				} else {
					prop_atom = intern_str(c, lit.raw_text)
					is_numeric_key = lit.kind == .Number
				}
			} else if ct.store_kind(&c.store, ok_id) == .Unique_Symbol {
				prop_atom = _unique_symbol_key_atom(c, ok_id)
			} else {
				continue
			}
			pflags: ct.Prop_Flags
			if is_numeric_key {
				pflags += {.Numeric_Key}
			}
			prop_val := val_t
			if homomorphic_src != ct.TYPE_NONE && orig_prop_atom != str.ATOM_NONE {
				if orig, found := get_property_of_type(c, homomorphic_src, orig_prop_atom); found {
					pflags = (orig.flags & {.Optional, .Readonly, .Numeric_Key}) | (pflags & {.Numeric_Key})
					if c.opts.exact_optional_property_types && (.Optional in orig.flags) &&
						_is_homomorphic_direct_indexed_template(c, data, homomorphic_src) {
						prop_val = orig.type_id
					}
				}
			}
			switch data.readonly_mod {
			case .None:
			case .Add:
				pflags += {.Readonly}
			case .Remove:
				pflags -= {.Readonly}
			}
			switch data.optional_mod {
			case .None:
			case .Add:
				pflags += {.Optional}
			case .Remove:
				was_optional := .Optional in pflags
				pflags -= {.Optional}
				if was_optional && c.opts.strict_null_checks && !c.opts.exact_optional_property_types && prop_val != ct.TYPE_NONE {
					prop_val = _strip_undefined(c, prop_val)
				}
			}
			// Without `as NameType` key remapping, keys are already unique -> O(1) push!
			// With `as NameType`, use O(1) hash map when > 32 keys to avoid O(N^2) scans.
			if data.name_type != ct.TYPE_NONE {
				if remapped_prop_idx.allocator.procedure == nil &&
					(len(c.member_builder.props) - mb_mark.props_base) >= 32 {
					cur_props := c.member_builder.props[mb_mark.props_base:]
					if m, m_err := make(map[str.Atom]int, max(64, len(cur_props) * 2), c.heap_alloc); m_err == nil {
						for ep, idx in cur_props {
							m[ep.name] = idx
						}
						remapped_prop_idx = m
					}
				}
				existing: ^ct.Prop_Info
				exists := false
				if remapped_prop_idx.allocator.procedure != nil {
					if rel_idx, ok := remapped_prop_idx[prop_atom]; ok {
						existing = &c.member_builder.props[mb_mark.props_base + rel_idx]
						exists = true
					}
				} else {
					existing, exists = member_builder_find_prop(c, mb_mark, prop_atom)
				}
				if exists {
					// Colliding `as`-remapped keys union their value types and combine Optional/Readonly
					// modifiers with OR (matching `tsgo`).
					if existing.type_id != prop_val {
						existing.type_id, _ = ct.make_union2(&c.store, existing.type_id, prop_val)
					}
					if .Optional in pflags {
						existing.flags += {.Optional}
					}
					if .Readonly in pflags {
						existing.flags += {.Readonly}
					}
					continue
				}
				if remapped_prop_idx.allocator.procedure != nil {
					remapped_prop_idx[prop_atom] = len(c.member_builder.props) - mb_mark.props_base
				}
			}
			member_builder_push_prop_unique(c, ct.Prop_Info{
				name    = prop_atom,
				type_id = prop_val,
				flags   = pflags,
			})
		}
		if len(out_keys_buf) > 0 {
			delete(out_keys_buf, c.heap_alloc)
		}
	}

	member_builder_freeze(c, obj_id, mb_mark)
	if oh := ct.store_header(&c.store, obj_id); oh != nil {
		oh.object_flags -= {.Members_Resolving}
		oh.object_flags += {.Members_Resolved}
	}
	if md_now := ct.store_mapped(&c.store, mapped_id); md_now != nil {
		if c.instantiation_limit_hits != hits_before || c.oom || c.instantiation_count > INSTANTIATION_COUNT_BUDGET {
			md_now.resolved_object = ct.TYPE_NONE
		} else {
			md_now.resolved_object = obj_id
			if data.name_type == ct.TYPE_NONE {
				_steady_type_map_put(&c.mapped_homomorphic_src, obj_id, mapped_id)
			}
		}
	}
	return obj_id
}

@(private = "file", require_results)
_eval_homomorphic_mapped_for_source :: proc(
	c: ^Checker,
	data: ct.Mapped_Data,
	src: ct.Type_Id,
	defer_objects: bool = false,
) -> ct.Type_Id {
	if c.mapped_eval_depth >= MAX_MAPPED_EVAL_DEPTH || (data.is_recursive && c.mapped_eval_depth >= MAX_RECURSIVE_MAPPED_EVAL_DEPTH) {
		return ct.TYPE_ERROR
	}
	if c.mapped_eval_depth < len(c.mapped_eval_decls) {
		c.mapped_eval_decls[c.mapped_eval_depth] = binder.NODE_REF_NONE
	}
	c.mapped_eval_depth += 1
	defer c.mapped_eval_depth -= 1

	sub_con: ct.Type_Id
	unwrapped_src := _unwrap_algebra_wrapper(c, src)
	src_k := ct.store_kind(&c.store, unwrapped_src)
	if defer_objects && data.name_type == ct.TYPE_NONE &&
		(src_k == .Object || (src_k == .Intersection && _has_instantiable_key_source(c, unwrapped_src, 0))) {
		sub_con, _ = ct.make_index_type(&c.store, unwrapped_src)
	} else {
		sub_con = eval_keyof_type(c, src)
	}
	// Re-bind the original homomorphic type parameter (if constraint was `keyof T`) to `src`!
	// Shadow any outer binding of `T` in `data.mapper` so union distribution (`EvA | EvB`)
	// rebinds `T` inside both `template_type` and `name_type`.
	new_mapper := data.mapper
	if orig_idx := ct.store_index_type(&c.store, data.constraint_type); orig_idx != nil &&
		ct.store_kind(&c.store, orig_idx.target) == .Type_Parameter {
		sm, _ := ct.make_shadow_simple_mapper(&c.store, orig_idx.target, src)
		new_mapper, _ = ct.merge_mappers(&c.store, sm, data.mapper)
	} else if data.origin != ct.TYPE_NONE {
		if omd := ct.store_mapped(&c.store, data.origin); omd != nil {
			if oidx := ct.store_index_type(&c.store, omd.constraint_type); oidx != nil &&
				ct.store_kind(&c.store, oidx.target) == .Type_Parameter {
				sm, _ := ct.make_shadow_simple_mapper(&c.store, oidx.target, src)
				new_mapper, _ = ct.merge_mappers(&c.store, sm, data.mapper)
			}
		}
	} else if data.template_type != ct.TYPE_NONE && ct.store_kind(&c.store, data.template_type) == .Indexed_Access {
		if ia := ct.store_indexed_access(&c.store, data.template_type); ia != nil &&
			ct.store_kind(&c.store, ia.object_type) == .Type_Parameter {
			sm, _ := ct.make_shadow_simple_mapper(&c.store, ia.object_type, src)
			new_mapper, _ = ct.merge_mappers(&c.store, sm, data.mapper)
		}
	}

	if sub_con == data.constraint_type && new_mapper == data.mapper {
		return ct.TYPE_NONE
	}
	sub_id, _ := ct.make_mapped_type(&c.store, ct.Mapped_Data{
		decl            = data.decl,
		origin          = data.origin,
		type_param      = data.type_param,
		constraint_type = sub_con,
		name_type       = data.name_type,
		template_type   = data.template_type,
		mapper          = new_mapper,
		readonly_mod    = data.readonly_mod,
		optional_mod    = data.optional_mod,
		is_recursive    = data.is_recursive,
	})
	if defer_objects {
		return eval_mapped_type_or_defer(c, sub_id, src, true)
	}
	return eval_mapped_type(c, sub_id, src, true)
}

@(private = "file", require_results)
_eval_homomorphic_mapped_tuple :: proc(c: ^Checker, data: ct.Mapped_Data, tuple_id: ct.Type_Id) -> ct.Type_Id {
	if c.mapped_eval_depth >= MAX_MAPPED_EVAL_DEPTH || (data.is_recursive && c.mapped_eval_depth >= MAX_RECURSIVE_MAPPED_EVAL_DEPTH) {
		return ct.TYPE_ERROR
	}
	if c.mapped_eval_depth < len(c.mapped_eval_decls) {
		c.mapped_eval_decls[c.mapped_eval_depth] = binder.NODE_REF_NONE
	}
	c.mapped_eval_depth += 1
	defer c.mapped_eval_depth -= 1

	tup := ct.store_tuple(&c.store, tuple_id)
	if tup == nil {
		return tuple_id
	}
	n := len(tup.elem_types)
	orig_ro := tup.is_readonly
	new_ro := orig_ro
	switch data.readonly_mod {
	case .None:
	case .Add:
		new_ro = true
	case .Remove:
		new_ro = false
	}

	if n == 0 {
		res, _ := ct.make_tuple_type(&c.store, nil, nil, nil, new_ro)
		return res
	}

	flags_snap, f_err := make([]ct.Tuple_Elem_Flags, n, c.heap_alloc)
	if f_err != nil {
		return tuple_id
	}
	defer delete(flags_snap, c.heap_alloc)
	copy(flags_snap, tup.elem_flags)

	names_snap: []str.Atom
	if len(tup.elem_names) > 0 {
		names_snap, _ = make([]str.Atom, len(tup.elem_names), c.heap_alloc)
		copy(names_snap, tup.elem_names)
	}
	defer delete(names_snap, c.heap_alloc)

	new_elems, e1 := make([]ct.Type_Id, n, c.heap_alloc)
	new_flags, e2 := make([]ct.Tuple_Elem_Flags, n, c.heap_alloc)
	if e1 != nil || e2 != nil {
		delete(new_elems, c.heap_alloc)
		delete(new_flags, c.heap_alloc)
		return tuple_id
	}
	defer {
		delete(new_elems, c.heap_alloc)
		delete(new_flags, c.heap_alloc)
	}

	for i in 0 ..< n {
		ef := flags_snap[i]
		if .Rest in ef {
			key_m, _ := ct.make_simple_mapper(&c.store, data.type_param, ct.TYPE_NUMBER)
			if data.mapper != ct.MAPPER_ID_NONE {
				key_m, _ = ct.merge_mappers(&c.store, key_m, data.mapper)
			}
			val := instantiate_type(c, data.template_type, key_m)
			if data.optional_mod == .Add && c.opts.strict_null_checks {
				val, _ = ct.make_union2(&c.store, val, ct.TYPE_UNDEFINED)
			}
			new_elems[i] = val
			new_flags[i] = {.Rest}
			continue
		}
		if .Variadic in ef {
			ve := ct.store_tuple(&c.store, tuple_id).elem_types[i]
			new_elems[i] = _eval_homomorphic_mapped_for_source(c, data, ve)
			new_flags[i] = {.Variadic}
			continue
		}

		idx_buf: [24]u8
		idx_str := strconv.write_int(idx_buf[:], i64(i), 10)
		idx_atom := intern_str(c, idx_str)
		k_lit, _ := ct.make_string_literal(&c.store, idx_atom, idx_str)
		key_m, _ := ct.make_simple_mapper(&c.store, data.type_param, k_lit)
		if data.mapper != ct.MAPPER_ID_NONE {
			key_m, _ = ct.merge_mappers(&c.store, key_m, data.mapper)
		}
		val := instantiate_type(c, data.template_type, key_m)
		nf := ef
		switch data.optional_mod {
		case .None:
		case .Add:
			nf = {.Optional}
		case .Remove:
			was_optional := .Optional in ef
			nf = {.Required}
			if was_optional && c.opts.strict_null_checks && !c.opts.exact_optional_property_types && val != ct.TYPE_NONE {
				val = _strip_undefined(c, val)
			}
		}
		new_elems[i] = val
		new_flags[i] = nf
	}

	return eval_tuple_type(c, new_elems, new_flags, names_snap, new_ro)
}

@(private = "file", require_results)
_eval_homomorphic_mapped_array :: proc(c: ^Checker, data: ct.Mapped_Data, orig_ro: bool) -> ct.Type_Id {
	key_m, _ := ct.make_simple_mapper(&c.store, data.type_param, ct.TYPE_NUMBER)
	if data.mapper != ct.MAPPER_ID_NONE {
		key_m, _ = ct.merge_mappers(&c.store, key_m, data.mapper)
	}
	elem := instantiate_type(c, data.template_type, key_m)
	switch data.optional_mod {
	case .None:
	case .Add:
		if c.opts.strict_null_checks {
			elem, _ = ct.make_union2(&c.store, elem, ct.TYPE_UNDEFINED)
		}
	case .Remove:
	}
	new_ro := orig_ro
	switch data.readonly_mod {
	case .None:
	case .Add:
		new_ro = true
	case .Remove:
		new_ro = false
	}
	return make_array_type(c, elem, new_ro)
}

// Return the canonical index-signature key type (`TYPE_STRING`, `TYPE_NUMBER`, `TYPE_ES_SYMBOL`,
// or a `.Template_Literal`) if `key_id` represents an index-signature key domain, including
// autocomplete-preserving open-union intersections like `string & {}`, `number & {}`, `symbol & {}`,
// and `string & NonNullable<unknown>`. Returns `TYPE_NONE` otherwise.
@(private = "file", require_results)
_mapped_key_index_signature_kind :: proc(c: ^Checker, key_id: ct.Type_Id) -> ct.Type_Id {
	if key_id == ct.TYPE_NONE {
		return ct.TYPE_NONE
	}
	kf := ct.store_flags(&c.store, key_id)
	if .String in kf {
		return ct.TYPE_STRING
	}
	if .Number in kf {
		return ct.TYPE_NUMBER
	}
	if .ES_Symbol in kf {
		return ct.TYPE_ES_SYMBOL
	}
	if .Template_Literal in kf {
		return key_id
	}
	if ct.store_kind(&c.store, key_id) == .Intersection {
		inter := ct.store_intersection(&c.store, key_id)
		if inter == nil || len(inter.types) < 2 {
			return ct.TYPE_NONE
		}
		// Copy slice header by value because `ensure_object_members_resolved` may grow store arrays.
		members := inter.types
		base_key := ct.TYPE_NONE
		has_brand_obj := false
		for m in members {
			mf := ct.store_flags(&c.store, m)
			if .String in mf {
				if base_key != ct.TYPE_NONE && base_key != ct.TYPE_STRING {
					return ct.TYPE_NONE
				}
				base_key = ct.TYPE_STRING
				continue
			}
			if .Number in mf {
				if base_key != ct.TYPE_NONE && base_key != ct.TYPE_NUMBER {
					return ct.TYPE_NONE
				}
				base_key = ct.TYPE_NUMBER
				continue
			}
			if .ES_Symbol in mf {
				if base_key != ct.TYPE_NONE && base_key != ct.TYPE_ES_SYMBOL {
					return ct.TYPE_NONE
				}
				base_key = ct.TYPE_ES_SYMBOL
				continue
			}
			if .Template_Literal in mf {
				if base_key != ct.TYPE_NONE && base_key != m {
					return ct.TYPE_NONE
				}
				base_key = m
				continue
			}
			if m == ct.TYPE_EMPTY_OBJECT || (.Unknown in mf) || _is_empty_non_nullish_object(c, m) {
				continue
			}
			if ct.store_kind(&c.store, m) == .Object {
				// Branded key intersection (`string & { a: number }`, `TimerId`): preserve the full
				// intersection as the index key type instead of widening to plain `string`/`number`,
				// so `{ foo: 1 }` is rejected while `tm[tid]` and `{}` are accepted!
				has_brand_obj = true
				continue
			}
			return ct.TYPE_NONE
		}
		if base_key == ct.TYPE_NONE {
			return ct.TYPE_NONE
		}
		return key_id if has_brand_obj else base_key
	}
	return ct.TYPE_NONE
}

@(private = "file", require_results)
_is_source_index_readonly :: proc(c: ^Checker, src_t, key_t: ct.Type_Id) -> bool {
	sk := ct.store_kind(&c.store, src_t)
	if sk == .Intersection {
		if inter := ct.store_intersection(&c.store, src_t); inter != nil {
			m_stack: [16]ct.Type_Id = ---
			m_copy, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
			if len(m_copy) == len(inter.types) {
				defer if m_heap {
					delete(m_copy, c.heap_alloc)
				}
				found_any := false
				all_ro := true
				for m in m_copy {
					if ct.store_kind(&c.store, m) == .Object {
						ensure_object_members_resolved(c, m)
						if mobj := ct.store_object(&c.store, m); mobj != nil {
							for idx in ct.object_index_infos(&c.store, mobj) {
								if idx.key_type == key_t {
									found_any = true
									if !idx.is_readonly {
										all_ro = false
									}
								}
							}
						}
					}
				}
				return found_any && all_ro
			}
		}
		return false
	}
	if sk != .Object {
		return false
	}
	ensure_object_members_resolved(c, src_t)
	obj := ct.store_object(&c.store, src_t)
	if obj == nil {
		return false
	}
	for idx in ct.object_index_infos(&c.store, obj) {
		if idx.key_type == key_t {
			return idx.is_readonly
		}
	}
	return false
}

// Return true iff `t` is the PropertyKey union `string | number | symbol`.
@(private = "package", require_results)
_is_property_key_union :: proc "contextless" (c: ^Checker, t: ct.Type_Id) -> bool {
	if ct.store_kind(&c.store, t) != .Union {
		return false
	}
	u := ct.store_union(&c.store, t)
	if u == nil || len(u.types) < 3 {
		return false
	}
	has_s, has_n, has_sym := false, false, false
	for m in u.types {
		mf := ct.store_flags(&c.store, m)
		if .String in mf {
			has_s = true
		} else if .Number in mf {
			has_n = true
		} else if .ES_Symbol in mf {
			has_sym = true
		} else {
			return false
		}
	}
	return has_s && has_n && has_sym
}

// Extract a single concrete property name atom from a string/number literal or unique symbol key.
@(private = "package", require_results)
_concrete_prop_atom_from_key :: proc(c: ^Checker, idx_t: ct.Type_Id) -> (str.Atom, bool) {
	if lit := ct.store_literal(&c.store, idx_t); lit != nil {
		if lit.kind == .String && lit.str_atom != str.ATOM_NONE {
			return lit.str_atom, true
		}
		if lit.kind == .Number {
			return intern_str(c, lit.raw_text), true
		}
		return str.ATOM_NONE, false
	}
	if ct.store_kind(&c.store, idx_t) == .Unique_Symbol {
		a := _unique_symbol_key_atom(c, idx_t)
		return a, a != str.ATOM_NONE
	}
	return str.ATOM_NONE, false
}

// Verify that a mapped type's AST declaration has a homomorphic `in` constraint
// (e.g. `Pick<T, K extends keyof T>` or `keyof T`), rejecting non-homomorphic
// `Record<K extends keyof any, T>` even when instantiated with `Key extends keyof Foo`!
@(private = "file", require_results)
_is_decl_homomorphic_constraint :: proc(c: ^Checker, decl: binder.Node_Ref) -> bool {
	if decl == binder.NODE_REF_NONE {
		return true
	}
	f := binder.get_file(c.pb, decl.file)
	if f == nil || int(decl.node) >= len(f.nodes) {
		return true
	}
	mt, is_mt := f.nodes[decl.node].(^ast.Ts_Mapped_Type)
	if !is_mt || mt == nil || mt.type_parameter == nil || mt.type_parameter.constraint == nil {
		return true
	}
	con_ast := _unwrap_paren_type_ast(mt.type_parameter.constraint)
	if op, is_op := con_ast.(^ast.Ts_Type_Operator); is_op && op != nil && op.op == .Keyof {
		return true
	}
	if ref, is_ref := con_ast.(^ast.Ts_Type_Reference); is_ref && ref != nil && ref.type_arguments == nil {
		if sym_id, found := _resolve_type_name(c, decl.file, ref.id, ast.ts_type_ref_name(ref)); found && sym_id != binder.SYMBOL_ID_NONE {
			sym_id = binder.get_canonical_symbol(c.pb, sym_id)
			if sym := binder.get_symbol(c.pb, sym_id); sym != nil && (.Type_Parameter in sym.flags) {
				if !_is_mapped_direct_rhs_of_alias_declaring_tparam(c, decl, sym_id) {
					return false
				}
				tp_t := get_declared_type_of_symbol(c, sym_id)
				if tp_con := get_type_param_constraint(c, tp_t); tp_con != ct.TYPE_NONE {
					if idx_t := ct.store_index_type(&c.store, tp_con); idx_t != nil {
						return idx_t.target != ct.TYPE_ANY
					}
					return false
				}
				return false
			}
		}
	}
	return true
}

@(private = "file")
_append_unique_key :: proc(keys: ^[dynamic]ct.Type_Id, k: ct.Type_Id) {
	if k == ct.TYPE_NONE || k == ct.TYPE_NEVER {
		return
	}
	for existing in keys^ {
		if existing == k {
			return
		}
	}
	_, _ = append(keys, k)
}

@(private = "file")
_append_unique_key_from :: proc(keys: ^[dynamic]ct.Type_Id, start_idx: int, k: ct.Type_Id) {
	if k == ct.TYPE_NONE || k == ct.TYPE_NEVER {
		return
	}
	for i in start_idx ..< len(keys^) {
		if keys^[i] == k {
			return
		}
	}
	_, _ = append(keys, k)
}

// Return true iff `tmpl_t` is a distributive conditional type (`F<T[P]>` or `F<P>`, e.g.
// `Awaited<T[K]>`) whose result distributes linearly over unions substituted for mapped type
// parameter `mapped_tp`, making `{ [P in K]: F<T[P]> }[I]` mathematically identical to `F<T[I]>`.
@(private = "package", require_results)
_is_distributive_cond_mapped_template :: proc(c: ^Checker, tmpl_t, mapped_tp: ct.Type_Id) -> bool {
	if tmpl_t == ct.TYPE_NONE || mapped_tp == ct.TYPE_NONE || ct.store_kind(&c.store, tmpl_t) != .Conditional {
		return false
	}
	cd := ct.store_conditional(&c.store, tmpl_t)
	if cd == nil || !cd.is_distributive || cd.mapper == ct.MAPPER_ID_NONE {
		return false
	}
	data := cd^
	inst_check := instantiate_type(c, data.check_type, data.mapper)
	check_ok := false
	if inst_check == mapped_tp {
		check_ok = true
	} else if ct.store_kind(&c.store, inst_check) == .Indexed_Access {
		if ia := ct.store_indexed_access(&c.store, inst_check); ia != nil && ia.index_type == mapped_tp {
			check_ok = !_type_mentions_any_param(c, ia.object_type, {mapped_tp}, 0)
		}
	}
	if !check_ok {
		return false
	}
	// Ensure `mapped_tp` does not appear directly in `extends_type` or the uninstantiated branches
	// (only via `data.check_type` bound through `data.mapper`).
	if _type_mentions_any_param(c, data.extends_type, {mapped_tp}, 0) {
		return false
	}
	if data.true_type != ct.TYPE_NONE && _type_mentions_any_param(c, data.true_type, {mapped_tp}, 0) {
		return false
	}
	if data.false_type != ct.TYPE_NONE && _type_mentions_any_param(c, data.false_type, {mapped_tp}, 0) {
		return false
	}
	return true
}

// Return true iff `infer_tp` appears directly as the type of a rest parameter (`...args: infer P`)
// in a call or construct signature of `extends_t`.
@(private = "package", require_results)
_is_infer_param_rest_param :: proc(c: ^Checker, extends_t, infer_tp: ct.Type_Id) -> bool {
	if extends_t == ct.TYPE_NONE || infer_tp == ct.TYPE_NONE || ct.store_kind(&c.store, extends_t) != .Object {
		return false
	}
	obj := ct.store_object(&c.store, extends_t)
	if obj == nil {
		return false
	}
	for sid in ct.object_call_sigs(&c.store, obj) {
		if sig := ct.store_signature(&c.store, sid); sig != nil && sig.has_rest && len(sig.params) > 0 {
			if sig.params[len(sig.params) - 1].type_id == infer_tp {
				return true
			}
		}
	}
	for sid in ct.object_construct_sigs(&c.store, obj) {
		if sig := ct.store_signature(&c.store, sid); sig != nil && sig.has_rest && len(sig.params) > 0 {
			if sig.params[len(sig.params) - 1].type_id == infer_tp {
				return true
			}
		}
	}
	return false
}

// Collect ALL named property keys and ALL index signature keys from a homomorphic mapped-type
// source (Object or Intersection, e.g. `A & Record<string, unknown>`) without `make_union`
// absorbing literal keys into `string`/`number`!
@(private = "file")
_collect_homomorphic_mapped_keys :: proc(
	c: ^Checker,
	src_in: ct.Type_Id,
	keys: ^[dynamic]ct.Type_Id,
	depth: int,
) {
	if depth >= 8 || src_in == ct.TYPE_NONE {
		return
	}
	src := _unwrap_algebra_wrapper(c, src_in)
	h := ct.store_header(&c.store, src)
	if h == nil {
		return
	}
	#partial switch h.kind {
	case .Intersection:
		inter := ct.store_intersection(&c.store, src)
		if inter == nil || len(inter.types) == 0 {
			return
		}
		m_stack: [16]ct.Type_Id = ---
		m_copy, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
		if len(m_copy) != len(inter.types) {
			return
		}
		defer if m_heap {
			delete(m_copy, c.heap_alloc)
		}
		for m in m_copy {
			_collect_homomorphic_mapped_keys(c, m, keys, depth + 1)
		}
	case .Mapped:
		if resolved := eval_mapped_type(c, src); resolved != src && resolved != ct.TYPE_NONE {
			_collect_homomorphic_mapped_keys(c, resolved, keys, depth + 1)
			return
		}
		k_all := eval_keyof_type(c, src)
		if ct.store_kind(&c.store, k_all) == .Union {
			if u := ct.store_union(&c.store, k_all); u != nil {
				for km in u.types {
					_append_unique_key(keys, km)
				}
			}
		} else {
			_append_unique_key(keys, k_all)
		}
	case .Object:
		ensure_object_members_resolved(c, src)
		obj := ct.store_object(&c.store, src)
		if obj == nil {
			return
		}
		is_live := (.Members_Resolving in ct.store_object_flags(&c.store, src)) && obj.members_id == ct.MEMBERS_ID_NONE
		props := member_builder_live_props(c, src) if is_live else ct.object_props(&c.store, obj)
		idxs := member_builder_live_index_infos(c, src) if is_live else ct.object_index_infos(&c.store, obj)
		prop_count := len(props)
		idx_count := len(idxs)

		// A single `.Object`'s own properties are already unique — skip O(N^2) dedup scan when `keys` is empty!
		skip_dedup := len(keys^) == 0
		_ = reserve(keys, len(keys^) + prop_count + idx_count)

		for i in 0 ..< prop_count {
			p := member_builder_live_props(c, src)[i] if is_live else ct.object_props(&c.store, ct.store_object(&c.store, src))[i]
			if (.Private in p.flags) || (.Protected in p.flags) {
				continue
			}
			key_t := _prop_key_type(c, p.name, p.flags)
			if skip_dedup {
				if key_t != ct.TYPE_NONE && key_t != ct.TYPE_NEVER {
					_, _ = append(keys, key_t)
				}
			} else {
				_append_unique_key(keys, key_t)
			}
		}
		is_mapped_src := false
		if _has_real_decl(obj.decl) {
			if df := binder.get_file(c.pb, obj.decl.file); df != nil && int(obj.decl.node) < len(df.nodes) {
				if mt, is_mt := df.nodes[obj.decl.node].(^ast.Ts_Mapped_Type); is_mt && mt != nil && mt.name_type == nil {
					is_mapped_src = true
				}
			}
		}
		idx_base := len(keys^)
		for i in 0 ..< idx_count {
			ii := member_builder_live_index_infos(c, src)[i] if is_live else ct.object_index_infos(&c.store, ct.store_object(&c.store, src))[i]
			if ii.key_type == ct.TYPE_STRING {
				if skip_dedup {
					_append_unique_key_from(keys, idx_base, ct.TYPE_STRING)
					if !is_mapped_src {
						_append_unique_key_from(keys, idx_base, ct.TYPE_NUMBER)
					}
				} else {
					_append_unique_key(keys, ct.TYPE_STRING)
					if !is_mapped_src {
						_append_unique_key(keys, ct.TYPE_NUMBER)
					}
				}
			} else if skip_dedup && (ii.key_type == ct.TYPE_NUMBER || ii.key_type == ct.TYPE_ES_SYMBOL) {
				_append_unique_key_from(keys, idx_base, ii.key_type)
			} else {
				_append_unique_key(keys, ii.key_type)
			}
		}
	case:
		k_all := eval_keyof_type(c, src)
		if ct.store_kind(&c.store, k_all) == .Union {
			if u := ct.store_union(&c.store, k_all); u != nil {
				for km in u.types {
					_append_unique_key(keys, km)
				}
			}
		} else {
			_append_unique_key(keys, k_all)
		}
	}
}

@(private = "file", require_results)
_strip_null_undefined :: proc(c: ^Checker, id: ct.Type_Id) -> ct.Type_Id {
	if id == ct.TYPE_NULL || id == ct.TYPE_UNDEFINED {
		return ct.TYPE_NEVER
	}
	if ct.store_kind(&c.store, id) != .Union {
		return id
	}
	u := ct.store_union(&c.store, id)
	if u == nil || len(u.types) == 0 {
		return id
	}
	has_nullish := false
	for m in u.types {
		if m == ct.TYPE_NULL || m == ct.TYPE_UNDEFINED {
			has_nullish = true
			break
		}
	}
	if !has_nullish {
		return id
	}
	k_stack: [16]ct.Type_Id = ---
	kept, k_heap := _stack_or_heap_alloc(ct.Type_Id, k_stack[:], len(u.types), c.heap_alloc)
	if len(kept) != len(u.types) {
		return id
	}
	defer if k_heap {
		delete(kept, c.heap_alloc)
	}
	kept_len := 0
	for m in u.types {
		if m != ct.TYPE_NULL && m != ct.TYPE_UNDEFINED {
			kept[kept_len] = m
			kept_len += 1
		}
	}
	if kept_len == 0 {
		return ct.TYPE_NEVER
	}
	res, _ := ct.make_union(&c.store, kept[:kept_len])
	return res
}

@(private = "file", require_results)
_widen_mapper_to_base_constraints :: proc(c: ^Checker, mapper_id: ct.Mapper_Id, depth: int = 0) -> (ct.Mapper_Id, bool) {
	if mapper_id == ct.MAPPER_ID_NONE || depth >= 8 {
		return mapper_id, false
	}
	m := ct.store_mapper(&c.store, mapper_id)
	if m == nil {
		return mapper_id, false
	}
	md := m^
	#partial switch md.kind {
	case .Simple:
		m_src := ct.Type_Id(md.a)
		m_tgt := ct.Type_Id(md.b)
		if _is_instantiable_type(c, m_tgt) {
			bt := get_base_constraint_type(c, m_tgt)
			if bt != ct.TYPE_NONE && bt != m_tgt && bt != ct.TYPE_UNKNOWN && bt != ct.TYPE_ERROR {
				res, _ := ct.make_simple_mapper(&c.store, m_src, bt)
				return res, true
			}
		}
	case .Array:
		m_srcs := ct.store_type_list(&c.store, ct.Type_List_Id(md.a))
		m_tgts := ct.store_type_list(&c.store, ct.Type_List_Id(md.b))
		if len(m_srcs) > 0 && len(m_srcs) == len(m_tgts) {
			s_stack: [8]ct.Type_Id = ---
			t_stack: [8]ct.Type_Id = ---
			srcs, s_heap := _stack_or_heap_copy(m_srcs, s_stack[:], c.heap_alloc)
			tgts, t_heap := _stack_or_heap_copy(m_tgts, t_stack[:], c.heap_alloc)
			defer {
				if s_heap {
					delete(srcs, c.heap_alloc)
				}
				if t_heap {
					delete(tgts, c.heap_alloc)
				}
			}
			if len(srcs) == len(m_srcs) && len(tgts) == len(m_tgts) {
				changed := false
				for tgt, ti in tgts {
					if _is_instantiable_type(c, tgt) {
						bt := get_base_constraint_type(c, tgt)
						if bt != ct.TYPE_NONE && bt != tgt && bt != ct.TYPE_UNKNOWN && bt != ct.TYPE_ERROR {
							tgts[ti] = bt
							changed = true
						}
					}
				}
				if changed {
					res, _ := ct.make_array_mapper(&c.store, srcs, tgts)
					return res, true
				}
			}
		}
	case .Composite:
		ma, ca := _widen_mapper_to_base_constraints(c, ct.Mapper_Id(md.a), depth + 1)
		mb, cb := _widen_mapper_to_base_constraints(c, ct.Mapper_Id(md.b), depth + 1)
		if ca || cb {
			res, _ := ct.merge_mappers(&c.store, ma, mb)
			return res, true
		}
	}
	return mapper_id, false
}

// Compute a concrete base constraint for a deferred `.Mapped` type (`Omit<T, K>`, `Pick<T, K>`,
// `{ [k in keyof T]?: true }`, `Required<Update<Base, P>>`) by substituting constrained free
// type parameters with their base constraints (guarded by `eval_depth` and `mapped_eval_depth`,
// skipping recursive mapped types).
// Memoized in `c.cond_base_constraint_memo` (`.Mapped` and `.Conditional` Type_Ids are disjoint).
@(private = "package", require_results)
get_mapped_base_constraint :: proc(c: ^Checker, mapped_id: ct.Type_Id) -> ct.Type_Id {
	if c == nil || mapped_id == ct.TYPE_NONE || c.eval_depth >= MAX_EVAL_DEPTH || c.mapped_eval_depth >= MAX_MAPPED_EVAL_DEPTH {
		return mapped_id
	}
	if cached, hit := _steady_type_map_get(&c.cond_base_constraint_memo, mapped_id); hit {
		return cached
	}
	md := _ensure_mapped_template_populated(c, mapped_id)
	if md == nil || md.template_type == ct.TYPE_NONE {
		return mapped_id
	}
	if md.resolved_object != ct.TYPE_NONE {
		return md.resolved_object
	}
	data := md^
	if data.is_recursive || data.name_type != ct.TYPE_NONE {
		return mapped_id
	}

	hits_before := c.instantiation_limit_hits
	c.eval_depth += 1
	defer c.eval_depth -= 1

	result := mapped_id
	defer if _can_steady_cache(c, hits_before) && c.resolving_type_alias_depth == 0 {
		_steady_type_map_put(&c.cond_base_constraint_memo, mapped_id, result)
	}
	// Case A: Homomorphic direct `keyof S` (`{ [k in keyof T]?: true }` where `T extends ZodRawShape`,
	// or `Required<Update<Base, P>>` where `P extends Partial<Base>`).
	if idx_t := ct.store_index_type(&c.store, data.constraint_type); idx_t != nil {
		hs := _unwrap_algebra_wrapper(c, _mapped_resolve_index_target(c, data, idx_t.target))
		if _is_instantiable_type(c, hs) {
			base_hs := get_base_constraint_type(c, hs)
			if base_hs != hs && base_hs != ct.TYPE_NONE && base_hs != ct.TYPE_UNKNOWN &&
				base_hs != ct.TYPE_ANY && base_hs != ct.TYPE_ERROR &&
				!_is_instantiable_type(c, base_hs) {
				all_inst := false
				if u := ct.store_union(&c.store, base_hs); u != nil && len(u.types) > 0 {
					all_inst = true
					for m in u.types {
						if (ct.store_flags(&c.store, m) & ct.TYPE_FLAGS_INSTANTIABLE) == {} {
							all_inst = false
							break
						}
					}
				}
				if !all_inst {
					widened_data := data
					widened_data.mapper, _ = _widen_mapper_to_base_constraints(c, data.mapper)
					res := _eval_homomorphic_mapped_for_source(c, widened_data, base_hs, defer_objects = true)
					if res != ct.TYPE_NONE && res != ct.TYPE_ERROR && res != mapped_id {
						result = res
					}
				}
			}
		} else if data.mapper != ct.MAPPER_ID_NONE {
			if base_mapper, m_changed := _widen_mapper_to_base_constraints(c, data.mapper); m_changed {
				sub_id, _ := ct.make_mapped_type(&c.store, ct.Mapped_Data{
					decl            = data.decl,
					origin          = data.origin,
					type_param      = data.type_param,
					constraint_type = data.constraint_type,
					name_type       = ct.TYPE_NONE,
					template_type   = data.template_type,
					mapper          = base_mapper,
					readonly_mod    = data.readonly_mod,
					optional_mod    = data.optional_mod,
					is_recursive    = data.is_recursive,
				})
				res := eval_mapped_type_or_defer(c, sub_id, hs, true)
				if res != ct.TYPE_NONE && res != ct.TYPE_ERROR && res != mapped_id {
					result = res
				}
			}
		}
		return result
	}

	// Case B: Non-direct-`keyof` deferred mapped types (`Omit<TSchema, '~standard'>`,
	// `Omit<InferIssue<T>, 'input' | 'received'>`, `Pick<T, K>`, `Update<Base, P>`):
	// resolve guaranteed keys via `_resolve_mapped_constraint_known_keys` and substitute
	// constrained mapper targets with their base constraints.
	con := data.constraint_type
	if con == ct.TYPE_NONE {
		return mapped_id
	}
	if ct.store_kind(&c.store, con) == .Conditional {
		con = eval_conditional_type(c, con)
	}
	base_mapper, mapper_widened := _widen_mapper_to_base_constraints(c, data.mapper)
	con_needs_resolve := _is_instantiable_type(c, con) || ct.store_kind(&c.store, con) == .Intersection
	base_con := con
	if con_needs_resolve {
		resolved_con := _resolve_mapped_constraint_known_keys(c, con, 0)
		if resolved_con == ct.TYPE_NEVER {
			result = ct.TYPE_EMPTY_OBJECT
			return result
		}
		if resolved_con == ct.TYPE_NONE || resolved_con == con || resolved_con == ct.TYPE_ERROR ||
			_is_instantiable_type(c, resolved_con) {
			return mapped_id
		}
		base_con = resolved_con
	} else if !mapper_widened {
		return mapped_id
	}

	base_homo := ct.TYPE_NONE
	if hs, ok := _steady_type_map_get(&c.mapped_homomorphic_src, mapped_id); ok && hs != ct.TYPE_NONE {
		bh := get_base_constraint_type(c, hs)
		if bh != ct.TYPE_NONE && bh != ct.TYPE_UNKNOWN && bh != ct.TYPE_ERROR {
			base_homo = bh
		} else {
			base_homo = hs
		}
	} else if data.origin != ct.TYPE_NONE {
		if omd := ct.store_mapped(&c.store, data.origin); omd != nil {
			if oidx := ct.store_index_type(&c.store, omd.constraint_type); oidx != nil {
				hs_orig := instantiate_type(c, oidx.target, base_mapper) if base_mapper != ct.MAPPER_ID_NONE else oidx.target
				if hs_orig != ct.TYPE_NONE && hs_orig != ct.TYPE_UNKNOWN && hs_orig != ct.TYPE_ERROR {
					bh := get_base_constraint_type(c, hs_orig)
					base_homo = bh if (bh != ct.TYPE_NONE && bh != ct.TYPE_UNKNOWN && bh != ct.TYPE_ERROR) else hs_orig
				}
			}
		}
	}
	if base_con == data.constraint_type && base_mapper == data.mapper {
		return mapped_id
	}
	sub_id, _ := ct.make_mapped_type(&c.store, ct.Mapped_Data{
		decl            = data.decl,
		origin          = data.origin,
		type_param      = data.type_param,
		constraint_type = base_con,
		name_type       = ct.TYPE_NONE,
		template_type   = data.template_type,
		mapper          = base_mapper,
		readonly_mod    = data.readonly_mod,
		optional_mod    = data.optional_mod,
		is_recursive    = data.is_recursive,
	})
	result = eval_mapped_type_or_defer(c, sub_id, base_homo, false)
	return result
}

// Compute the base constraint of a deferred `keyof { [P in C as N]: V }` index type
// (`N[P := C]` reduced to its base constraint, e.g. `keyof OmitIndexSignature<FirstType>` <: `keyof FirstType`).
@(private = "package", require_results)
get_index_of_remapped_mapped_constraint :: proc(c: ^Checker, mapped_id: ct.Type_Id) -> ct.Type_Id {
	if c == nil || mapped_id == ct.TYPE_NONE || c.eval_depth >= MAX_EVAL_DEPTH {
		return ct.TYPE_NONE
	}
	md := ct.store_mapped(&c.store, mapped_id)
	if md == nil || md.name_type == ct.TYPE_NONE || md.constraint_type == ct.TYPE_NONE || md.is_recursive {
		return ct.TYPE_NONE
	}
	data := md^
	con := data.constraint_type
	c.eval_depth += 1
	defer c.eval_depth -= 1

	if ct.store_kind(&c.store, con) == .Union {
		if u := ct.store_union(&c.store, con); u != nil && len(u.types) > 0 {
			m_stack: [16]ct.Type_Id = ---
			members, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
			if len(members) == len(u.types) {
				defer if m_heap {
					delete(members, c.heap_alloc)
				}
				r_stack: [16]ct.Type_Id = ---
				remapped, r_heap := _stack_or_heap_alloc(ct.Type_Id, r_stack[:], len(members), c.heap_alloc)
				if len(remapped) == len(members) {
					defer if r_heap {
						delete(remapped, c.heap_alloc)
					}
					for m, mi in members {
						km: ct.Mapper_Id
						if data.mapper != ct.MAPPER_ID_NONE {
							km, _ = ct.make_shadow_simple_mapper(&c.store, data.type_param, m)
							km, _ = ct.merge_mappers(&c.store, km, data.mapper)
						} else {
							km, _ = ct.make_simple_mapper(&c.store, data.type_param, m)
						}
						remapped[mi] = instantiate_type(c, data.name_type, km)
					}
					u_res, _ := ct.make_union(&c.store, remapped)
					if u_res != ct.TYPE_NONE && u_res != ct.TYPE_ERROR && u_res != mapped_id {
						return get_base_constraint_type(c, u_res)
					}
				}
			}
		}
		return ct.TYPE_NONE
	}

	km: ct.Mapper_Id
	if data.mapper != ct.MAPPER_ID_NONE {
		km, _ = ct.make_shadow_simple_mapper(&c.store, data.type_param, con)
		km, _ = ct.merge_mappers(&c.store, km, data.mapper)
	} else {
		km, _ = ct.make_simple_mapper(&c.store, data.type_param, con)
	}
	remapped := instantiate_type(c, data.name_type, km)
	if remapped != ct.TYPE_NONE && remapped != ct.TYPE_ERROR && remapped != mapped_id {
		return get_base_constraint_type(c, remapped)
	}
	return ct.TYPE_NONE
}
