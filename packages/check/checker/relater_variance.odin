#+vet explicit-allocators
// Variance fast-path, deep nesting guard, deferred conditionals, and structural mismatch paths.
package checker

import "core:strings"
import "mimir:arena"
import "mimir:ast"
import "mimir:str"
import "mimir:syntax"
import binder "mimir_check:binder"
import ct "mimir_check:types"

// =============================================================================
// Variance Fast-Path, Deep Nesting Guard, Deferred Conditionals & Mismatch Paths
// =============================================================================

// Return true iff `t` appears `>= depth_limit` times on `stack` with the same recursion
// identity and non-decreasing `Type_Id` (detecting infinite coinductive expansions like
// `interface Inf<T> { next: Inf<Box<T>> }`).
@(require_results)
is_deeply_nested_type :: proc(
	c: ^Checker,
	t: ct.Type_Id,
	stack: []ct.Type_Id,
	depth_limit: int = 3,
	keys: []u64 = nil,
) -> bool {
	if c == nil || len(stack) < depth_limit || t == ct.TYPE_NONE {
		return false
	}
	target := t
	th := ct.store_header(&c.store, target)
	if th != nil && (th.kind == .Indexed_Access || th.kind == .Substitution || th.kind == .Index) {
		target = _recursion_identity_target(c, t)
		th = ct.store_header(&c.store, target)
	}
	if th == nil {
		return false
	}
	if th.kind == .Intersection {
		if inter := ct.store_intersection(&c.store, target); inter != nil {
			for m in inter.types {
				if is_deeply_nested_type(c, m, stack, depth_limit, keys) {
					return true
				}
			}
		}
		return false
	}
	// Fast-skip scanning `stack` when `target` has no `alias_symbol` and is not a recursive
	// `.Reference` / `.Instantiated` / `.Mapped` / `.Conditional` / `.Index` (eliminates stack scans on plain objects/unions/tuples).
	if th.alias_symbol == binder.SYMBOL_ID_NONE &&
		th.kind != .Mapped &&
		th.kind != .Conditional &&
		th.kind != .Index &&
		!(th.kind == .Object && ((.Reference in th.object_flags) || (.Instantiated in th.object_flags))) {
		return false
	}
	id_key, has_id := _recursion_identity_key(c, target)
	if !has_id {
		return false
	}

	// Fuse same-identity counting AND mutually-recursive generic wrapper detection into a
	// single pass over `stack`. Bit 63 (`RELATER_KEY_WRAPPED`) avoids `store_header` lookups
	// for direct Object frames (99%+ of stack entries) inside the hot loop!
	check_inc_refs := th.kind == .Object && (.Reference in th.object_flags)
	count := 0
	last_id := ct.TYPE_NONE
	inc_refs := 0
	last_ref := ct.TYPE_NONE
	keys_n := len(keys)
	for st, i in stack {
		raw_key: u64
		if i < keys_n {
			raw_key = keys[i]
			if raw_key == RELATER_KEY_UNSET {
				st_t := _recursion_identity_target(c, st)
				st_k, _ := _recursion_identity_key(c, st_t)
				if st_t != st {
					st_k |= RELATER_KEY_WRAPPED
				}
				raw_key = st_k
				keys[i] = raw_key
			}
		} else {
			st_t := _recursion_identity_target(c, st)
			st_k, _ := _recursion_identity_key(c, st_t)
			if st_t != st {
				st_k |= RELATER_KEY_WRAPPED
			}
			raw_key = st_k
		}
		st_key := raw_key & ~RELATER_KEY_WRAPPED
		if st_key == id_key {
			if st >= last_id {
				count += 1
				if count >= depth_limit {
					return true
				}
			}
			last_id = st
		}
		if check_inc_refs && (st_key >> 56) == 1 {
			st_t := _recursion_identity_target(c, st) if (raw_key & RELATER_KEY_WRAPPED) != 0 else st
			if st_t >= last_ref {
				inc_refs += 1
			}
			last_ref = st_t
		}
	}
	if check_inc_refs && inc_refs >= 2 &&
		((count >= 1 && target > last_id) || (target > last_ref && _generic_ref_nesting_depth(c, target, 0) >= 3)) {
		return true
	}
	return false
}

@(private = "file", require_results)
_generic_ref_nesting_depth :: proc "contextless" (c: ^Checker, t: ct.Type_Id, depth: int) -> int {
	if depth >= 3 || t < ct.TYPE_FIRST_DYNAMIC {
		return depth
	}
	h := ct.store_header(&c.store, t)
	if h == nil || h.kind != .Object || (.Reference not_in h.object_flags) {
		return depth
	}
	obj := ct.store_object(&c.store, t)
	obj_args := ct.object_type_args(&c.store, obj)
	if obj == nil || len(obj_args) == 0 {
		return depth
	}
	best := depth + 1
	for a in obj_args {
		d := _generic_ref_nesting_depth(c, a, depth + 1)
		if d > best {
			best = d
			if best >= 3 {
				return best
			}
		}
	}
	return best
}

@(private = "package", require_results)
_is_global_object_type :: proc(c: ^Checker, target: ct.Type_Id) -> bool {
	if c == nil || target == ct.TYPE_NONE {
		return false
	}
	th := ct.store_header(&c.store, target)
	if th == nil || th.kind != .Object || th.symbol == binder.SYMBOL_ID_NONE {
		return false
	}
	if .Is_Constructor_Type in th.object_flags {
		return false
	}
	if !c.globals_cached {
		_ensure_globals_cached(c)
	}
	obj_sym := c.global_object_sym
	if obj_sym == binder.SYMBOL_ID_NONE {
		return false
	}
	if th.symbol == obj_sym {
		return true
	}
	if c.pb == nil || int(th.symbol) >= len(c.pb.symbols) || c.pb.symbols[th.symbol].merged_into == binder.SYMBOL_ID_NONE {
		return false
	}
	return binder.get_canonical_symbol(c.pb, th.symbol) == obj_sym
}

@(private = "file", require_results)
_fast_global_object_data :: proc(c: ^Checker, sym: binder.Symbol_Id, exclude_owner: ct.Type_Id) -> ^ct.Object_Type_Data {
	if sym == binder.SYMBOL_ID_NONE {
		return nil
	}
	t := ct.TYPE_NONE
	if int(sym) < len(c.declared_types) {
		t = c.declared_types[sym]
	}
	if t == ct.TYPE_NONE {
		t = get_declared_type_of_symbol(c, sym)
	}
	if t == ct.TYPE_NONE || t == exclude_owner {
		return nil
	}
	h := ct.store_header(&c.store, t)
	if h == nil || h.kind != .Object {
		return nil
	}
	if .Members_Resolved not_in h.object_flags {
		ensure_object_members_resolved(c, t)
	}
	return ct.store_object(&c.store, t)
}

@(private = "package", require_results)
_lookup_apparent_proto_prop :: proc(
	c: ^Checker,
	s_owner: ct.Type_Id,
	sobj_shape: ^ct.Object_Type_Data,
	prop_name: str.Atom,
) -> (ct.Prop_Info, bool) {
	if sobj_shape == nil {
		return {}, false
	}
	if !c.globals_cached {
		_ensure_globals_cached(c)
	}
	has_sigs := len(ct.object_call_sigs(&c.store, sobj_shape)) > 0 || len(ct.object_construct_sigs(&c.store, sobj_shape)) > 0
	if has_sigs && c.global_function_sym != binder.SYMBOL_ID_NONE {
		if fn_o := _fast_global_object_data(c, c.global_function_sym, s_owner); fn_o != nil {
			if p, ok := ct.object_find_prop(&c.store, fn_o, prop_name); ok {
				return p^, true
			}
		}
	}
	if c.global_object_sym != binder.SYMBOL_ID_NONE {
		if base_o := _fast_global_object_data(c, c.global_object_sym, s_owner); base_o != nil {
			if p, ok := ct.object_find_prop(&c.store, base_o, prop_name); ok {
				return p^, true
			}
		}
	}
	return {}, false
}

@(private = "file", require_results)
_ctor_sig_accessibility :: proc(c: ^Checker, sig_id: ct.Sig_Id) -> ast.Ts_Accessibility {
	sig := ct.store_signature(&c.store, sig_id)
	if sig == nil || sig.decl.node == syntax.NODE_ID_NONE {
		return .None
	}
	f := binder.get_file(c.pb, sig.decl.file)
	if f == nil || int(sig.decl.node) >= len(f.nodes) {
		return .None
	}
	if md, is_md := f.nodes[sig.decl.node].(^ast.Method_Definition); is_md && md != nil {
		return md.accessibility
	}
	return .None
}

// Match tsgo `constructorVisibilitiesAreCompatible` (`relater.go:4550-4572`):
//   target == private   -> any source (public/protected/private) allowed
//   target == protected -> public or protected source allowed (private rejected)
//   target == public    -> only public source allowed (protected/private rejected)
@(private = "package", require_results)
_ctor_visibilities_compatible :: proc(c: ^Checker, src_sig_id, tgt_sig_id: ct.Sig_Id) -> bool {
	tgt_acc := _ctor_sig_accessibility(c, tgt_sig_id)
	if tgt_acc == .Private {
		return true
	}
	src_acc := _ctor_sig_accessibility(c, src_sig_id)
	if tgt_acc == .Protected {
		return src_acc != .Private
	}
	return src_acc != .Protected && src_acc != .Private
}

@(private = "package", require_results)
_intersection_conflicts_with_target_optional_props :: proc(
	c: ^Checker,
	source: ct.Type_Id,
	inter_types: []ct.Type_Id,
	matched_idx: int,
	target: ct.Type_Id,
	kind: Relation_Kind,
) -> bool {
	if _relater_should_abort(c) || len(c.relater.source_stack) >= 24 {
		return false
	}
	// Only enable required-property verification when the winning constituent could have
	// bypassed structural required-property verification via same-alias variance
	// (e.g. `Omit<any, K> & { ... } <: Omit<Obj, K>`).
	same_alias_match := false
	if matched_idx >= 0 && matched_idx < len(inter_types) && c.variance_cache.alias_origins.count > 0 {
		m_win := inter_types[matched_idx]
		if m_win != target {
			if t_asym, _, t_aok := _alias_origin_get(&c.variance_cache, target); t_aok {
				if s_asym, _, s_aok := _alias_origin_get(&c.variance_cache, m_win); s_aok && s_asym == t_asym {
					same_alias_match = true
				} else if ct.store_kind(&c.store, m_win) == .Mapped {
					if md := ct.store_mapped(&c.store, m_win); md != nil && md.resolved_object != ct.TYPE_NONE {
						if s_asym2, _, s_aok2 := _alias_origin_get(&c.variance_cache, md.resolved_object); s_aok2 && s_asym2 == t_asym {
							same_alias_match = true
						}
					}
				}
			}
		}
	}

	// Early exit if no OTHER constituent can contribute conflicting object properties,
	// while also tracking whether every constituent is concrete when `same_alias_match` holds.
	has_other_obj := false
	source_all_concrete := same_alias_match
	for m, j in inter_types {
		mk := ct.store_kind(&c.store, m)
		if j != matched_idx && (mk == .Object || mk == .Intersection || mk == .Mapped) {
			has_other_obj = true
		}
		if source_all_concrete {
			mf := ct.store_flags(&c.store, m)
			if (mf & (ct.TYPE_FLAGS_INSTANTIABLE | ct.Type_Flags{.Any, .Never, .Unknown, .Error_Flag})) != {} {
				source_all_concrete = false
			} else if mk == .Mapped {
				if md := ct.store_mapped(&c.store, m); md == nil || md.resolved_object == ct.TYPE_NONE {
					source_all_concrete = false
				}
			}
		}
	}
	if !has_other_obj && !source_all_concrete {
		return false
	}

	t_owner, t_lazy := _obj_shape_owner(c, target)
	tobj := ct.store_object(&c.store, t_owner)
	if tobj == nil {
		return false
	}
	t_props := ct.object_props(&c.store, tobj)
	want_req_check := false
	if source_all_concrete {
		_, _, target_is_arr := get_array_element_type(c, target)
		if !target_is_arr && !_is_global_object_type(c, t_owner) && !_is_generic_object_type(c, target) {
			want_req_check = true
		}
	}
	has_opt := false
	has_req := false
	if !want_req_check {
		for tp in t_props {
			if .Optional in tp.flags {
				has_opt = true
				break
			}
		}
	} else {
		for tp in t_props {
			if .Optional in tp.flags {
				has_opt = true
				if has_req {
					break
				}
			} else {
				has_req = true
				if has_opt || !has_other_obj {
					break
				}
			}
		}
	}
	check_required := want_req_check && has_req
	if (!has_other_obj || !has_opt) && !check_required {
		return false
	}

	matched_owner := ct.TYPE_NONE
	if matched_idx >= 0 && matched_idx < len(inter_types) {
		m_win := inter_types[matched_idx]
		mwk := ct.store_kind(&c.store, m_win)
		if mwk == .Object {
			matched_owner, _ = _obj_shape_owner(c, m_win)
		} else if mwk == .Mapped {
			if md := ct.store_mapped(&c.store, m_win); md != nil && md.resolved_object != ct.TYPE_NONE {
				matched_owner, _ = _obj_shape_owner(c, md.resolved_object)
			}
		}
	}

	t_count := len(t_props)
	for i in 0 ..< t_count {
		tp := ct.object_props(&c.store, ct.store_object(&c.store, t_owner))[i]
		if .Optional not_in tp.flags {
			if !check_required || (.Private in tp.flags) || (.Protected in tp.flags) {
				continue
			}
			if matched_owner != ct.TYPE_NONE {
				if mobj := ct.store_object(&c.store, matched_owner); mobj != nil {
					if _, owned := ct.object_find_prop(&c.store, mobj, tp.name); owned {
						continue
					}
				}
			}
			if _, found := get_property_of_type(c, source, tp.name); !found {
				return true
			}
			continue
		}
		if !has_other_obj {
			continue
		}
		// If the winning constituent already owns `tp.name`, it was already checked against `target`
		// and intersecting it with other constituents can only narrow its type further.
		if matched_owner != ct.TYPE_NONE {
			if mobj := ct.store_object(&c.store, matched_owner); mobj != nil {
				if _, owned := ct.object_find_prop(&c.store, mobj, tp.name); owned {
					continue
				}
			}
		}
		sp_info, found := get_property_of_type(c, source, tp.name)
		if !found {
			continue
		}
		tp_full := tp
		if t_lazy {
			if inst_tp, ok := get_instantiated_property_of_ref(c, target, tp.name); ok {
				tp_full = inst_tp
			}
		}
		t_prop_t := tp_full.type_id
		if c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
			t_prop_t, _ = ct.make_union2(&c.store, t_prop_t, ct.TYPE_UNDEFINED)
		}
		s_prop_t := sp_info.type_id
		if (.Optional in sp_info.flags) && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
			s_prop_t, _ = ct.make_union2(&c.store, s_prop_t, ct.TYPE_UNDEFINED)
		}
		if _relate_types(c, s_prop_t, t_prop_t, kind, false) == .False {
			return true
		}
	}
	return false
}

// Verify ONLY target properties overridden in `source` (or an intermediate subclass) when
// taking the nominal `extends` shortcut across 2+ inheritance hops (`cur_depth >= 1`).
// Unchanged inherited methods (`sp.decl == tp.decl && sp.symbol == tp.symbol`) are skipped
// completely, avoiding full structural re-checking of large generic class hierarchies (e.g. Kysely).
@(private = "file", require_results)
_relate_class_overridden_props :: proc(
	c: ^Checker,
	source, s_decl, target, t_decl: ct.Type_Id,
	kind: Relation_Kind,
) -> ct.Ternary {
	ensure_object_members_resolved(c, s_decl)
	ensure_object_members_resolved(c, t_decl)
	s_owner, s_lazy := _obj_shape_owner(c, source)
	t_owner, t_lazy := _obj_shape_owner(c, target)
	sobj0 := ct.store_object(&c.store, s_owner)
	tobj0 := ct.store_object(&c.store, t_owner)
	if sobj0 == nil || tobj0 == nil {
		return .True
	}
	t_props_len := len(ct.object_props(&c.store, tobj0))
	if t_props_len == 0 {
		return .True
	}

	s_this_t := sobj0.this_type
	s_may_have_this := !s_lazy && (.Reference not_in ct.store_object_flags(&c.store, source)) &&
		(s_this_t != ct.TYPE_NONE || len(ct.object_base_types(&c.store, sobj0)) > 0)
	t_may_have_this := !t_lazy && (.Reference not_in ct.store_object_flags(&c.store, target)) &&
		(tobj0.this_type != ct.TYPE_NONE || len(ct.object_base_types(&c.store, tobj0)) > 0)
	s_this_mapper := ct.MAPPER_ID_NONE
	t_this_mapper := ct.MAPPER_ID_NONE
	s_this_mapper_checked := false
	t_this_mapper_checked := false

	result := ct.Ternary.True
	for i in 0 ..< t_props_len {
		tp_shape := ct.object_props(&c.store, ct.store_object(&c.store, t_owner))[i]
		sobj := ct.store_object(&c.store, s_owner)
		sp_ptr, found := ct.object_find_prop(&c.store, sobj, tp_shape.name)
		sp_shape: ct.Prop_Info
		if found {
			sp_shape = sp_ptr^
		} else if is_global_this_type(c, s_owner) {
			if gp, gok := lookup_global_this_property(c, tp_shape.name); gok {
				sp_shape = gp
				found = true
			}
		}
		if !found {
			if .Optional in tp_shape.flags {
				continue
			}
			if (.Private in tp_shape.flags) && _is_es_private_brand_inherited(c, source, tp_shape) {
				continue
			}
			return .False
		}
		if sp_shape.decl == tp_shape.decl && sp_shape.symbol == tp_shape.symbol {
			continue
		}
		if (.Private in tp_shape.flags) || (.Protected in tp_shape.flags) {
			if (.Private in tp_shape.flags) && sp_shape.symbol != tp_shape.symbol && _is_es_private_brand_inherited(c, source, tp_shape) {
				continue
			}
			if !_is_nominal_member_compatible(c, sp_shape, tp_shape) {
				return .False
			}
		}
		if (.Optional in sp_shape.flags) && (.Optional not_in tp_shape.flags) {
			return .False
		}
		sp_full := sp_shape
		if s_lazy {
			if inst_sp, ok := get_instantiated_property_of_ref(c, source, tp_shape.name); ok {
				sp_full = inst_sp
			}
		}
		tp_full := tp_shape
		if t_lazy {
			if inst_tp, ok := get_instantiated_property_of_ref(c, target, tp_shape.name); ok {
				tp_full = inst_tp
			}
		}
		s_prop_t := sp_full.type_id
		t_prop_t := tp_full.type_id
		if t_may_have_this && t_prop_t >= ct.TYPE_FIRST_DYNAMIC {
			t_prop_t = _relater_instantiate_this_in_type(c, t_prop_t, target, &t_this_mapper, &t_this_mapper_checked)
		}
		if s_may_have_this && s_prop_t >= ct.TYPE_FIRST_DYNAMIC {
			if t_may_have_this || s_this_t == ct.TYPE_NONE || !_type_mentions_this_type(c, t_prop_t, s_this_t, 0) {
				s_prop_t = _relater_instantiate_this_in_type(c, s_prop_t, source, &s_this_mapper, &s_this_mapper_checked)
			}
		}
		if (.Optional in tp_full.flags) && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
			t_prop_t, _ = ct.make_union2(&c.store, t_prop_t, ct.TYPE_UNDEFINED)
		}
		if (.Optional in sp_full.flags) && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
			s_prop_t, _ = ct.make_union2(&c.store, s_prop_t, ct.TYPE_UNDEFINED)
		}
		r := _relate_types(c, s_prop_t, t_prop_t, kind, false)
		if r == .False {
			return .False
		}
		result = ct.ternary_and(result, r)
	}
	return result
}

@(private = "package", require_results)
_is_global_function_type :: proc(c: ^Checker, target: ct.Type_Id) -> bool {
	if c == nil || target == ct.TYPE_NONE {
		return false
	}
	th := ct.store_header(&c.store, target)
	if th == nil || th.kind != .Object || th.symbol == binder.SYMBOL_ID_NONE {
		return false
	}
	if .Is_Constructor_Type in th.object_flags {
		return false
	}
	if !c.globals_cached {
		_ensure_globals_cached(c)
	}
	fn_sym := c.global_function_sym
	if fn_sym == binder.SYMBOL_ID_NONE {
		return false
	}
	if th.symbol == fn_sym {
		return true
	}
	if c.pb == nil || int(th.symbol) >= len(c.pb.symbols) || c.pb.symbols[th.symbol].merged_into == binder.SYMBOL_ID_NONE {
		return false
	}
	return binder.get_canonical_symbol(c.pb, th.symbol) == fn_sym
}

@(private = "file", require_results)
_relater_variance_cache_has :: proc "contextless" (vc: ^Variance_Cache, sym: binder.Symbol_Id) -> bool {
	if vc == nil || len(vc.entries) == 0 || sym == binder.SYMBOL_ID_NONE {
		return false
	}
	mask := vc.mask
	h := u32(sym) * u32(2654435769)
	slot := (h ~ (h >> 16)) & mask
	for {
		e := vc.entries[slot]
		if e.sym == binder.SYMBOL_ID_NONE {
			return false
		}
		if e.sym == sym {
			return true
		}
		slot = (slot + 1) & mask
	}
}

@(private = "package", require_results)
_can_use_variance_fast_path :: proc(c: ^Checker, target_type: ct.Type_Id) -> (can_use: bool, is_mutual_cycle: bool) {
	if len(c.variance_cache.stack) == 0 {
		return true, false
	}
	th := ct.store_header(&c.store, target_type)
	if th == nil || th.symbol == binder.SYMBOL_ID_NONE {
		return false, false
	}
	t_can := binder.get_canonical_symbol(c.pb, th.symbol)
	stack_len := len(c.variance_cache.stack)
	for active_sym, idx in c.variance_cache.stack {
		if active_sym == t_can {
			if idx < stack_len - 1 {
				c.variance_cache.active_reliability |=
					u8(ct.Relation_Result.Reports_Unmeasurable) | u8(ct.Relation_Result.Reports_Unreliable)
				return false, true
			}
			return false, false
		}
	}
	// Always allow built-in Array/ReadonlyArray and already-cached variances inside a probe.
	// Never launch nested uncached empirical probes (`stack_len >= 1`): `_get_type_param_variances_ex`
	// still allows explicit `in`/`out` annotations if called, while structural fallback runs under
	// the tight per-probe budget.
	_ensure_globals_cached(c)
	if t_can == c.global_array_sym || t_can == c.global_readonly_array_sym ||
		_relater_variance_cache_has(&c.variance_cache, t_can) {
		return true, false
	}
	return false, false
}

@(private = "package", require_results)
_build_base_ref_mapper :: proc(c: ^Checker, ref_id, target_id: ct.Type_Id) -> ct.Mapper_Id {
	obj := ct.store_object(&c.store, ref_id)
	if obj == nil {
		return ct.MAPPER_ID_NONE
	}
	if obj.mapper != ct.MAPPER_ID_NONE {
		return obj.mapper
	}
	tobj := ct.store_object(&c.store, target_id)
	if tobj == nil {
		return ct.MAPPER_ID_NONE
	}
	this_tps: [dynamic; 8]ct.Type_Id
	_collect_hierarchy_this_types(c, target_id, &this_tps)

	t_tps := ct.object_type_params(&c.store, tobj)
	o_args := ct.object_type_args(&c.store, obj)
	n_tp := min(len(t_tps), len(o_args))
	total := n_tp + len(this_tps)
	if total == 0 {
		return ct.MAPPER_ID_NONE
	}
	tp_stack: [16]ct.Type_Id = ---
	arg_stack: [16]ct.Type_Id = ---
	tps, tp_heap := _stack_or_heap_alloc(ct.Type_Id, tp_stack[:], total, c.heap_alloc)
	args, arg_heap := _stack_or_heap_alloc(ct.Type_Id, arg_stack[:], total, c.heap_alloc)
	defer {
		if tp_heap {
			delete(tps, c.heap_alloc)
		}
		if arg_heap {
			delete(args, c.heap_alloc)
		}
	}
	if len(tps) != total || len(args) != total {
		return ct.MAPPER_ID_NONE
	}
	for i in 0 ..< n_tp {
		tps[i] = t_tps[i]
		args[i] = o_args[i]
	}
	for tp, i in this_tps {
		tps[n_tp + i] = tp
		args[n_tp + i] = ref_id
	}
	m, _ := ct.make_array_mapper(&c.store, tps, args)
	if ref_obj := ct.store_object(&c.store, ref_id); ref_obj != nil {
		ref_obj.mapper = m
	}
	return m
}

// Lazily instantiate a single call or construct signature of an unmaterialized generic
// `Type_Reference`, rebinding any signature-local type parameter constraints/defaults
// that reference outer class/interface type parameters.
// Sound O(1) pre-filter: returns true iff uninstantiated `raw_sid` definitely requires more
// non-void/non-undefined/non-any arguments than `t_fixed_arity`, avoiding wasted lazy
// instantiation on incompatible overloads of giant interfaces (e.g. `HandlerInterface`).
@(private = "package", require_results)
_raw_sig_exceeds_fixed_arity :: #force_inline proc "contextless" (
	s: ^ct.Type_Store,
	raw_sid: ct.Sig_Id,
	t_fixed_arity: int,
) -> bool {
	raw_s := ct.store_signature(s, raw_sid)
	if raw_s == nil || raw_s.has_rest || int(raw_s.min_arg_count) <= t_fixed_arity {
		return false
	}
	if t_fixed_arity >= len(raw_s.params) {
		return false
	}
	extra_t := raw_s.params[t_fixed_arity].type_id
	if extra_t == ct.TYPE_NONE {
		return false
	}
	ef := ct.store_flags(s, extra_t)
	return (ef & ({.Any, .Unknown, .Void, .Undefined} | ct.TYPE_FLAGS_INSTANTIABLE | ct.TYPE_FLAGS_UNION_OR_INTERSECTION)) == {}
}

@(private = "package", require_results)
_instantiate_ref_sig :: proc(
	c: ^Checker,
	ref_id, owner_id: ct.Type_Id,
	raw_sid: ct.Sig_Id,
	is_construct: bool,
	mapper_slot: ^ct.Mapper_Id,
) -> ct.Sig_Id {
	if raw_sid == ct.SIG_ID_NONE {
		return ct.SIG_ID_NONE
	}
	m := mapper_slot^
	if m == ct.MAPPER_ID_NONE {
		m = _build_base_ref_mapper(c, ref_id, owner_id)
		mapper_slot^ = m
	}
	if m == ct.MAPPER_ID_NONE {
		return raw_sid
	}
	inst := instantiate_signature(c, raw_sid, m)
	if is_construct {
		return inst
	}
	return _rebind_ref_sig_tparams(c, inst, m)
}

@(private = "file", require_results)
_rebind_ref_sig_tparams :: proc(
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

	rebound_sid := instantiate_signature(c, sig_id, rebind_mapper, true)
	_ = ct.store_signature_set_type_params(&c.store, rebound_sid, new_tps)
	return rebound_sid
}

@(private = "package", require_results)
_type_mentions_this_type :: proc(c: ^Checker, t, this_t: ct.Type_Id, depth: int) -> bool {
	if depth > 4 || t < ct.TYPE_FIRST_DYNAMIC {
		return false
	}
	if this_t != ct.TYPE_NONE && t == this_t {
		return true
	}
	switch ct.store_kind(&c.store, t) {
	case .Type_Parameter:
		if this_t == ct.TYPE_NONE {
			if tp := ct.store_type_param(&c.store, t); tp != nil && tp.is_this_type {
				return true
			}
		}
	case .Union:
		if u := ct.store_union(&c.store, t); u != nil {
			for m in u.types {
				if _type_mentions_this_type(c, m, this_t, depth + 1) {
					return true
				}
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, t); inter != nil {
			for m in inter.types {
				if _type_mentions_this_type(c, m, this_t, depth + 1) {
					return true
				}
			}
		}
	case .Tuple:
		if tup := ct.store_tuple(&c.store, t); tup != nil {
			for e in tup.elem_types {
				if _type_mentions_this_type(c, e, this_t, depth + 1) {
					return true
				}
			}
		}
	case .Object:
		if obj := ct.store_object(&c.store, t); obj != nil {
			for a in ct.object_type_args(&c.store, obj) {
				if _type_mentions_this_type(c, a, this_t, depth + 1) {
					return true
				}
			}
			h := ct.store_header(&c.store, t)
			// Only inspect members of anonymous/inline objects (`h.symbol == SYMBOL_ID_NONE`),
			// never unrelated named class/interface declarations (whose own `this` is distinct).
			if h != nil && (.Reference not_in h.object_flags) && h.symbol == binder.SYMBOL_ID_NONE {
				if (.Instantiated in h.object_flags) && (.Members_Resolved not_in h.object_flags) && obj.target != ct.TYPE_NONE {
					if _mapper_mentions_this_type(c, obj.mapper, this_t, depth + 1) {
						return true
					}
					if this_t != ct.TYPE_NONE {
						return _type_mentions_this_type(c, obj.target, this_t, depth + 1)
					}
					// If `obj.target` mentions any `this_type`, resolve `t` to check whether `obj.mapper`
					// substituted it to a concrete type or left an unmapped `this_type` intact.
					if !_type_mentions_this_type(c, obj.target, ct.TYPE_NONE, depth + 1) {
						return false
					}
					ensure_object_members_resolved(c, t)
					obj = ct.store_object(&c.store, t)
					if obj == nil {
						return false
					}
				}
				o_props := ct.object_props(&c.store, obj)
				if len(o_props) <= 16 {
					for p in o_props {
						if _type_mentions_this_type(c, p.type_id, this_t, depth + 1) {
							return true
						}
					}
				}
				for sid in ct.object_call_sigs(&c.store, obj) {
					if sig := ct.store_signature(&c.store, sid); sig != nil {
						if sig.this_param != ct.TYPE_NONE && _type_mentions_this_type(c, sig.this_param, this_t, depth + 1) {
							return true
						}
						for prm in sig.params {
							if _type_mentions_this_type(c, prm.type_id, this_t, depth + 1) {
								return true
							}
						}
						if _type_mentions_this_type(c, sig.return_type, this_t, depth + 1) {
							return true
						}
					}
				}
				for sid in ct.object_construct_sigs(&c.store, obj) {
					if sig := ct.store_signature(&c.store, sid); sig != nil {
						for prm in sig.params {
							if _type_mentions_this_type(c, prm.type_id, this_t, depth + 1) {
								return true
							}
						}
						if _type_mentions_this_type(c, sig.return_type, this_t, depth + 1) {
							return true
						}
					}
				}
				for idx in ct.object_index_infos(&c.store, obj) {
					if _type_mentions_this_type(c, idx.value_type, this_t, depth + 1) {
						return true
					}
				}
			}
		}
	case .Substitution:
		if sub := ct.store_substitution(&c.store, t); sub != nil {
			if _type_mentions_this_type(c, sub.base_type, this_t, depth + 1) ||
				_type_mentions_this_type(c, sub.constraint, this_t, depth + 1) {
				return true
			}
		}
	case .Indexed_Access:
		if ia := ct.store_indexed_access(&c.store, t); ia != nil {
			if _type_mentions_this_type(c, ia.object_type, this_t, depth + 1) ||
				_type_mentions_this_type(c, ia.index_type, this_t, depth + 1) {
				return true
			}
		}
	case .Conditional:
		if cond := ct.store_conditional(&c.store, t); cond != nil {
			if _type_mentions_this_type(c, cond.check_type, this_t, depth + 1) ||
				_type_mentions_this_type(c, cond.extends_type, this_t, depth + 1) ||
				_type_mentions_this_type(c, cond.true_type, this_t, depth + 1) ||
				_type_mentions_this_type(c, cond.false_type, this_t, depth + 1) ||
				(cond.mapper != ct.MAPPER_ID_NONE && _mapper_mentions_this_type(c, cond.mapper, this_t, depth + 1)) {
				return true
			}
		}
	case .Mapped:
		if md := ct.store_mapped(&c.store, t); md != nil {
			if _type_mentions_this_type(c, md.constraint_type, this_t, depth + 1) ||
				_type_mentions_this_type(c, md.template_type, this_t, depth + 1) ||
				(md.name_type != ct.TYPE_NONE && _type_mentions_this_type(c, md.name_type, this_t, depth + 1)) ||
				(md.mapper != ct.MAPPER_ID_NONE && _mapper_mentions_this_type(c, md.mapper, this_t, depth + 1)) {
				return true
			}
		}
	case .Index:
		if idx := ct.store_index_type(&c.store, t); idx != nil {
			if _type_mentions_this_type(c, idx.target, this_t, depth + 1) {
				return true
			}
		}
	case .Template_Literal:
		if tpl := ct.store_template_literal(&c.store, t); tpl != nil {
			for sub_t in tpl.types {
				if _type_mentions_this_type(c, sub_t, this_t, depth + 1) {
					return true
				}
			}
		}
	case .String_Mapping:
		if sm := ct.store_string_mapping(&c.store, t); sm != nil {
			if _type_mentions_this_type(c, sm.target, this_t, depth + 1) {
				return true
			}
		}
	case .Intrinsic, .Literal, .Unique_Symbol:
	}
	return false
}

@(private = "file", require_results)
_mapper_mentions_this_type :: proc(c: ^Checker, mapper_id: ct.Mapper_Id, this_t: ct.Type_Id, depth: int) -> bool {
	if depth > 6 || mapper_id == ct.MAPPER_ID_NONE {
		return false
	}
	m := ct.store_mapper(&c.store, mapper_id)
	if m == nil {
		return false
	}
	switch m.kind {
	case .Identity:
		return false
	case .Simple:
		return _type_mentions_this_type(c, ct.Type_Id(m.b), this_t, depth + 1)
	case .Array:
		tgts := ct.store_type_list(&c.store, ct.Type_List_Id(m.b))
		for tgt in tgts {
			if _type_mentions_this_type(c, tgt, this_t, depth + 1) {
				return true
			}
		}
		return false
	case .Merged, .Composite:
		return _mapper_mentions_this_type(c, ct.Mapper_Id(m.a), this_t, depth + 1) ||
			_mapper_mentions_this_type(c, ct.Mapper_Id(m.b), this_t, depth + 1)
	}
	return false
}

@(private = "file")
_relater_collect_hierarchy_this_types :: proc(
	c: ^Checker,
	obj_id: ct.Type_Id,
	out: ^[dynamic; 8]ct.Type_Id,
	depth: int = 0,
) {
	if depth >= 16 || obj_id == ct.TYPE_NONE || len(out) >= cap(out) {
		return
	}
	h := ct.store_header(&c.store, obj_id)
	if h == nil || h.kind != .Object {
		return
	}
	obj := ct.store_object(&c.store, obj_id)
	if obj == nil {
		return
	}
	if obj.this_type != ct.TYPE_NONE {
		dup := false
		for existing in out {
			if existing == obj.this_type {
				dup = true
				break
			}
		}
		if !dup && len(out) < cap(out) {
			append(out, obj.this_type)
		}
	}
	if (.Reference in h.object_flags) && obj.target != ct.TYPE_NONE {
		_relater_collect_hierarchy_this_types(c, obj.target, out, depth + 1)
	}
	for bt in ct.object_base_types(&c.store, obj) {
		_relater_collect_hierarchy_this_types(c, bt, out, depth + 1)
	}
}

@(private = "file", require_results)
_relater_get_this_mapper :: proc(
	c: ^Checker,
	owner_id: ct.Type_Id,
	cached_mapper: ^ct.Mapper_Id,
	checked: ^bool,
) -> ct.Mapper_Id {
	if checked^ {
		return cached_mapper^
	}
	checked^ = true
	this_tps: [dynamic; 8]ct.Type_Id
	_relater_collect_hierarchy_this_types(c, owner_id, &this_tps)
	if len(this_tps) == 0 {
		return ct.MAPPER_ID_NONE
	}
	targets: [8]ct.Type_Id = ---
	for i in 0 ..< len(this_tps) {
		targets[i] = owner_id
	}
	m, err := ct.make_array_mapper(&c.store, this_tps[:], targets[:len(this_tps)])
	if err == nil {
		cached_mapper^ = m
	}
	return cached_mapper^
}

@(private = "package", require_results)
_relater_instantiate_this_in_type :: proc(
	c: ^Checker,
	t: ct.Type_Id,
	owner_id: ct.Type_Id,
	cached_mapper: ^ct.Mapper_Id,
	checked: ^bool,
) -> ct.Type_Id {
	if !_type_mentions_this_type(c, t, ct.TYPE_NONE, 0) {
		return t
	}
	m := _relater_get_this_mapper(c, owner_id, cached_mapper, checked)
	if m == ct.MAPPER_ID_NONE {
		return t
	}
	return instantiate_type(c, t, m)
}

@(private = "package", require_results)
_relater_instantiate_this_in_sig :: proc(
	c: ^Checker,
	sid: ct.Sig_Id,
	owner_id: ct.Type_Id,
	cached_mapper: ^ct.Mapper_Id,
	checked: ^bool,
) -> ct.Sig_Id {
	sig := ct.store_signature(&c.store, sid)
	if sig == nil {
		return sid
	}
	has_this := sig.this_param != ct.TYPE_NONE && _type_mentions_this_type(c, sig.this_param, ct.TYPE_NONE, 0)
	if !has_this {
		for prm in sig.params {
			if _type_mentions_this_type(c, prm.type_id, ct.TYPE_NONE, 0) {
				has_this = true
				break
			}
		}
	}
	if !has_this && _type_mentions_this_type(c, sig.return_type, ct.TYPE_NONE, 0) {
		has_this = true
	}
	if !has_this {
		return sid
	}
	m := _relater_get_this_mapper(c, owner_id, cached_mapper, checked)
	if m == ct.MAPPER_ID_NONE {
		return sid
	}
	return instantiate_signature(c, sid, m, true)
}

@(private = "file", require_results)
_prop_has_contravariant_this :: proc(c: ^Checker, t, this_t: ct.Type_Id, depth: int) -> bool {
	if depth > 3 || t == ct.TYPE_NONE {
		return false
	}
	switch ct.store_kind(&c.store, t) {
	case .Union:
		if u := ct.store_union(&c.store, t); u != nil {
			for m in u.types {
				if _prop_has_contravariant_this(c, m, this_t, depth + 1) {
					return true
				}
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, t); inter != nil {
			for m in inter.types {
				if _prop_has_contravariant_this(c, m, this_t, depth + 1) {
					return true
				}
			}
		}
	case .Object:
		if po := ct.store_object(&c.store, t); po != nil {
			for sid in ct.object_call_sigs(&c.store, po) {
				if sig := ct.store_signature(&c.store, sid); sig != nil && !sig.is_method {
					if sig.this_param != ct.TYPE_NONE && _type_mentions_this_type(c, sig.this_param, this_t, 0) {
						return true
					}
					for prm in sig.params {
						if _type_mentions_this_type(c, prm.type_id, this_t, 0) {
							return true
						}
					}
				}
			}
			for sid in ct.object_construct_sigs(&c.store, po) {
				if sig := ct.store_signature(&c.store, sid); sig != nil {
					for prm in sig.params {
						if _type_mentions_this_type(c, prm.type_id, this_t, 0) {
							return true
						}
					}
				}
			}
			t_args_raw := ct.object_type_args(&c.store, po)
			if len(t_args_raw) > 0 {
				// Copy type args before calling `get_type_param_variances` (which may grow `c.store.objects`).
				arg_stack: [8]ct.Type_Id = ---
				t_args, arg_heap := _stack_or_heap_copy(t_args_raw, arg_stack[:], c.heap_alloc)
				if len(t_args) != len(t_args_raw) {
					return true
				}
				defer if arg_heap {
					delete(t_args, c.heap_alloc)
				}
				target_sym := binder.SYMBOL_ID_NONE
				if po.target != ct.TYPE_NONE {
					if th := ct.store_header(&c.store, po.target); th != nil {
						target_sym = th.symbol
					}
				}
				var_mask: u64 = 0
				any_mentions := false
				for a, ai in t_args {
					if _type_mentions_this_type(c, a, this_t, 0) {
						any_mentions = true
						if ai < 64 {
							var_mask |= (u64(1) << uint(ai))
						} else {
							var_mask = ~u64(0)
						}
					}
				}
				if any_mentions {
					variances := get_type_param_variances(c, target_sym, var_mask) if target_sym != binder.SYMBOL_ID_NONE else nil
					for a, ai in t_args {
						if !_type_mentions_this_type(c, a, this_t, 0) {
							continue
						}
						if ai >= len(variances) {
							return true
						}
						vf := variances[ai]
						if (.Contravariant in vf) || (.Unmeasurable in vf) || (.Unreliable in vf) {
							return true
						}
						// Parameter is covariant/independent/bivariant: still recurse into `a` in case
						// `a` itself contains a contravariant `this` (e.g. `Box<(x: this) => void>`).
						if _prop_has_contravariant_this(c, a, this_t, depth + 1) {
							return true
						}
					}
				}
			}
		}
	case .Intrinsic, .Literal, .Unique_Symbol, .Type_Parameter, .Tuple, .Index, .Indexed_Access, .Conditional, .Mapped, .Substitution, .Template_Literal, .String_Mapping:
	}
	return false
}

@(private = "file", require_results)
_target_decl_blocks_base_shortcut :: proc(c: ^Checker, t_decl: ct.Type_Id) -> bool {
	t_decl_obj := ct.store_object(&c.store, t_decl)
	if t_decl_obj == nil || t_decl_obj.this_type == ct.TYPE_NONE {
		return false
	}
	if .Members_Resolved not_in ct.store_object_flags(&c.store, t_decl) {
		if c.members_resolving_depth > 0 {
			return true
		}
		ensure_object_members_resolved(c, t_decl)
		if .Members_Resolved not_in ct.store_object_flags(&c.store, t_decl) {
			return true
		}
		t_decl_obj = ct.store_object(&c.store, t_decl)
		if t_decl_obj == nil {
			return true
		}
	}
	// Match any polymorphic `this` type parameter (`this_t = TYPE_NONE`), including inherited base `this_type`s.
	for sid in ct.object_call_sigs(&c.store, t_decl_obj) {
		if sig := ct.store_signature(&c.store, sid); sig != nil && !sig.is_method {
			if sig.this_param != ct.TYPE_NONE && _type_mentions_this_type(c, sig.this_param, ct.TYPE_NONE, 0) {
				return true
			}
			for prm in sig.params {
				if _type_mentions_this_type(c, prm.type_id, ct.TYPE_NONE, 0) {
					return true
				}
			}
		}
	}
	for sid in ct.object_construct_sigs(&c.store, t_decl_obj) {
		if sig := ct.store_signature(&c.store, sid); sig != nil {
			for prm in sig.params {
				if _type_mentions_this_type(c, prm.type_id, ct.TYPE_NONE, 0) {
					return true
				}
			}
		}
	}
	for p in ct.object_props(&c.store, t_decl_obj) {
		if .Method in p.flags {
			continue
		}
		if _prop_has_contravariant_this(c, p.type_id, ct.TYPE_NONE, 0) {
			return true
		}
	}
	for idx in ct.object_index_infos(&c.store, t_decl_obj) {
		if _prop_has_contravariant_this(c, idx.value_type, ct.TYPE_NONE, 0) {
			return true
		}
	}
	return false
}

// Fast-path relation via declared `extends` heritage chain (without materializing all methods of `source`).
// Only returns `(.True/.Maybe, true)` on positive proof; falls back to structural comparison on `.False`.
@(private = "package", require_results)
_try_relate_via_base_type :: proc(
	c: ^Checker,
	source, target: ct.Type_Id,
	kind: Relation_Kind,
) -> (ct.Ternary, bool, bool) {
	// Fast O(1) pre-check: if `source`'s declaration has no `extends` bases, bail immediately
	// without touching `target`, canonical symbols, or scanning `t_decl` members!
	sh0 := ct.store_header(&c.store, source)
	if sh0 == nil || sh0.kind != .Object {
		return .Unknown, false, false
	}
	s0_owner := source
	if .Reference in sh0.object_flags {
		if s0_obj := ct.store_object(&c.store, source); s0_obj != nil && s0_obj.target != ct.TYPE_NONE {
			s0_owner = s0_obj.target
		} else {
			return .Unknown, false, false
		}
	} else if sh0.symbol == binder.SYMBOL_ID_NONE {
		return .Unknown, false, false
	}
	ensure_object_members_resolved(c, s0_owner)
	if s0_bobj := ct.store_object(&c.store, s0_owner); s0_bobj == nil || len(ct.object_base_types(&c.store, s0_bobj)) == 0 {
		return .Unknown, false, false
	}

	th := ct.store_header(&c.store, target)
	if th == nil || th.symbol == binder.SYMBOL_ID_NONE {
		return .Unknown, false, false
	}
	t_can := binder.get_canonical_symbol(c.pb, th.symbol)
	if t_can == binder.SYMBOL_ID_NONE {
		return .Unknown, false, false
	}

	t_decl := target
	t_explicit_this := ct.TYPE_NONE
	if tobj := ct.store_object(&c.store, target); tobj != nil {
		t_explicit_this = tobj.this_type
		if (.Reference in th.object_flags) && tobj.target != ct.TYPE_NONE {
			t_decl = tobj.target
		}
	}
	s_eff_this := source
	if s0_obj := ct.store_object(&c.store, source); s0_obj != nil && s0_obj.this_type != ct.TYPE_NONE {
		s_eff_this = s0_obj.this_type
	}
	// When `target` was instantiated via `get_type_with_this_argument(..., source)` with the exact
	// same effective `this_type` as `source`, polymorphic `this` cannot introduce a variance mismatch!
	target_has_same_this := t_explicit_this != ct.TYPE_NONE && (t_explicit_this == s_eff_this || t_explicit_this == source)
	checked_t_this := false

	s0_is_class := .Class in ct.store_object_flags(&c.store, s0_owner)

	// Small stack-allocated BFS over `source`'s `extends` base chain (max 16 visited).
	queue: [16]ct.Type_Id = ---
	q_depth: [16]u8 = ---
	q_head := 0
	q_tail := 1
	queue[0] = source
	q_depth[0] = 0

	for q_head < q_tail {
		cur := queue[q_head]
		cur_depth := q_depth[q_head]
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
		} else {
			if ch.symbol == binder.SYMBOL_ID_NONE {
				continue
			}
			ensure_object_members_resolved(c, base_owner)
		}

		bobj := ct.store_object(&c.store, base_owner)
		b_bases := ct.object_base_types(&c.store, bobj)
		if bobj == nil || len(b_bases) == 0 {
			continue
		}

		n_bases := len(b_bases)
		for bi in 0 ..< n_bases {
			raw_b := ct.object_base_types(&c.store, ct.store_object(&c.store, base_owner))[bi]
			if raw_b == ct.TYPE_NONE || raw_b == cur {
				continue
			}
			inst_b := instantiate_type(c, raw_b, ref_mapper) if ref_mapper != ct.MAPPER_ID_NONE else raw_b
			if inst_b == ct.TYPE_NONE || inst_b == source {
				continue
			}

			if inst_b == target {
				if !checked_t_this {
					checked_t_this = true
					if !target_has_same_this && _target_decl_blocks_base_shortcut(c, t_decl) {
						return .Unknown, false, false
					}
				}
				// Class inheritance is NOT transitive when intermediate classes override members
				// (e.g. `C.foo(x: number)` <- `D.foo()` <- `E.foo(x?: string)` or `D.x: any` <- `E.x: string`).
				// Relate ONLY overridden target properties under coinductive `(source, target)` guard,
				// skipping all unchanged inherited methods.
				if s0_is_class && cur_depth >= 1 {
					is_root := _is_relater_root(&c.relater)
					saved_maybe := len(c.relater.maybe_keys)
					saved_unreliable := c.relater.had_unreliable_cutoff
					_relater_push_pair(c, source, target)
					r := _relate_class_overridden_props(c, source, s0_owner, target, t_decl, kind)
					_relater_pop_pair(c)
					if r == .False {
						if is_root {
							clear(&c.relater.maybe_keys)
							c.relater.had_unreliable_cutoff = false
						} else {
							if len(c.relater.maybe_keys) > saved_maybe {
								resize(&c.relater.maybe_keys, saved_maybe)
							}
							c.relater.had_unreliable_cutoff = saved_unreliable
						}
						return .Unknown, false, false
					}
					unreliable := c.relater.had_unreliable_cutoff
					was_maybe := r == .Maybe
					if is_root {
						clear(&c.relater.maybe_keys)
						c.relater.had_unreliable_cutoff = false
						if r == .Maybe {
							return .True, true, !unreliable
						}
					}
					return r, true, !(was_maybe && unreliable)
				}
				return .True, true, true
			}

			bh := ct.store_header(&c.store, inst_b)
			if bh != nil && bh.kind == .Object && bh.symbol != binder.SYMBOL_ID_NONE {
				b_can := binder.get_canonical_symbol(c.pb, bh.symbol)
				if b_can == t_can {
					if !checked_t_this {
						checked_t_this = true
						if !target_has_same_this && _target_decl_blocks_base_shortcut(c, t_decl) {
							return .Unknown, false, false
						}
					}
					is_root := _is_relater_root(&c.relater)
					saved_maybe := len(c.relater.maybe_keys)
					saved_unreliable := c.relater.had_unreliable_cutoff
					_relater_push_pair(c, source, target)
					inst_b_check := inst_b
					if t_explicit_this != ct.TYPE_NONE && s_eff_this != inst_b {
						inst_b_check = get_type_with_this_argument(c, inst_b, s_eff_this)
					}
					r := _relate_types(c, inst_b_check, target, kind, false)
					if r != .False && s0_is_class && cur_depth >= 1 {
						r_ov := _relate_class_overridden_props(c, source, s0_owner, target, t_decl, kind)
						r = ct.ternary_and(r, r_ov)
					}
					_relater_pop_pair(c)
					if r != .False {
						unreliable := c.relater.had_unreliable_cutoff
						was_maybe := r == .Maybe
						if is_root {
							clear(&c.relater.maybe_keys)
							c.relater.had_unreliable_cutoff = false
							if r == .Maybe {
								return .True, true, !unreliable
							}
						}
						return r, true, !(was_maybe && unreliable)
					}
					if is_root {
						clear(&c.relater.maybe_keys)
						c.relater.had_unreliable_cutoff = false
					} else {
						if len(c.relater.maybe_keys) > saved_maybe {
							resize(&c.relater.maybe_keys, saved_maybe)
						}
						c.relater.had_unreliable_cutoff = saved_unreliable
					}
					continue
				}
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
					q_depth[q_tail] = cur_depth + 1
					q_tail += 1
				}
			}
		}
	}

	return .Unknown, false, false
}

// Fast O(1) AST check: return `(decl_id, can_sym, is_ref, true)` iff `id` is a named pure interface
// (or Type_Reference to one) whose merged declarations have ZERO own members/signatures and EXACTLY 1 `extends` clause.
@(private = "file", require_results)
_empty_single_extends_interface_decl :: proc(
	c: ^Checker,
	id: ct.Type_Id,
) -> (decl_id: ct.Type_Id, can_sym: binder.Symbol_Id, is_ref: bool, ok: bool) {
	h := ct.store_header(&c.store, id)
	if h == nil || h.kind != .Object {
		return ct.TYPE_NONE, binder.SYMBOL_ID_NONE, false, false
	}
	decl_id = id
	is_ref = .Reference in h.object_flags
	if is_ref {
		obj := ct.store_object(&c.store, id)
		if obj == nil || obj.target == ct.TYPE_NONE {
			return ct.TYPE_NONE, binder.SYMBOL_ID_NONE, false, false
		}
		decl_id = obj.target
	}
	dh := ct.store_header(&c.store, decl_id)
	if dh == nil || dh.kind != .Object || (.Interface not_in dh.object_flags) || (.Class in dh.object_flags) ||
		dh.symbol == binder.SYMBOL_ID_NONE {
		return ct.TYPE_NONE, binder.SYMBOL_ID_NONE, false, false
	}
	// Fast O(1) rejection for already-resolved interfaces that do not have exactly 1 base type
	// (eliminates symbol/AST lookup for 95%+ of interfaces on the hot path!).
	if .Members_Resolved in dh.object_flags {
		dobj := ct.store_object(&c.store, decl_id)
		if dobj == nil || len(ct.object_base_types(&c.store, dobj)) != 1 {
			return ct.TYPE_NONE, binder.SYMBOL_ID_NONE, false, false
		}
	}
	can_sym = binder.get_canonical_symbol(c.pb, dh.symbol)
	if can_sym == binder.SYMBOL_ID_NONE {
		return ct.TYPE_NONE, binder.SYMBOL_ID_NONE, false, false
	}
	sym := binder.get_symbol(c.pb, can_sym)
	if sym == nil || (.Class in sym.flags) {
		return ct.TYPE_NONE, binder.SYMBOL_ID_NONE, false, false
	}
	extends_count := 0
	it := binder.symbol_decl_iter(c.pb, sym)
	for ref in binder.symbol_decl_next(&it) {
		f := binder.get_file(c.pb, ref.file)
		if f == nil || int(ref.node) >= len(f.nodes) {
			return ct.TYPE_NONE, binder.SYMBOL_ID_NONE, false, false
		}
		d, is_iface := f.nodes[ref.node].(^ast.Ts_Interface_Declaration)
		if !is_iface || d == nil {
			return ct.TYPE_NONE, binder.SYMBOL_ID_NONE, false, false
		}
		if d.body != nil && (d.body.lazy || len(d.body.body) > 0) {
			return ct.TYPE_NONE, binder.SYMBOL_ID_NONE, false, false
		}
		extends_count += len(d.extends)
		if extends_count > 1 {
			return ct.TYPE_NONE, binder.SYMBOL_ID_NONE, false, false
		}
	}
	if extends_count != 1 {
		return ct.TYPE_NONE, binder.SYMBOL_ID_NONE, false, false
	}
	return decl_id, can_sym, is_ref, true
}

// General TS sibling empty-interface shared-generic-base fast path:
// When `source` (`interface A extends Base<X> {}`) and `target` (`interface B extends Base<Y> {}`)
// are distinct empty interfaces that both inherit from the exact same single generic base `Base`,
// relate their instantiated bases `Base<X>` vs `Base<Y>` directly (hitting O(1) variance!).
@(private = "package", require_results)
_try_relate_sibling_empty_interfaces :: proc(
	c: ^Checker,
	source, target: ct.Type_Id,
	kind: Relation_Kind,
) -> (ct.Ternary, bool, bool) {
	s_decl, s_can, s_is_ref, s_ok := _empty_single_extends_interface_decl(c, source)
	if !s_ok {
		return .Unknown, false, false
	}
	t_decl, t_can, t_is_ref, t_ok := _empty_single_extends_interface_decl(c, target)
	if !t_ok || s_can == t_can {
		return .Unknown, false, false
	}

	ensure_object_members_resolved(c, s_decl)
	ensure_object_members_resolved(c, t_decl)

	s_obj := ct.store_object(&c.store, s_decl)
	t_obj := ct.store_object(&c.store, t_decl)
	if s_obj == nil || t_obj == nil {
		return .Unknown, false, false
	}
	s_bases := ct.object_base_types(&c.store, s_obj)
	t_bases := ct.object_base_types(&c.store, t_obj)
	if len(s_bases) != 1 || len(t_bases) != 1 {
		return .Unknown, false, false
	}
	raw_s_base := s_bases[0]
	raw_t_base := t_bases[0]
	if raw_s_base == ct.TYPE_NONE || raw_t_base == ct.TYPE_NONE {
		return .Unknown, false, false
	}
	sbh := ct.store_header(&c.store, raw_s_base)
	tbh := ct.store_header(&c.store, raw_t_base)
	if sbh == nil || tbh == nil || sbh.kind != .Object || tbh.kind != .Object ||
		(.Reference not_in sbh.object_flags) || (.Reference not_in tbh.object_flags) {
		return .Unknown, false, false
	}
	sb_obj := ct.store_object(&c.store, raw_s_base)
	tb_obj := ct.store_object(&c.store, raw_t_base)
	if sb_obj == nil || tb_obj == nil || sb_obj.target == ct.TYPE_NONE || sb_obj.target != tb_obj.target {
		return .Unknown, false, false
	}
	shared_base_target := sb_obj.target
	if _target_decl_blocks_base_shortcut(c, shared_base_target) {
		return .Unknown, false, false
	}

	inst_s_base := raw_s_base
	if s_is_ref {
		if s_mapper := _build_base_ref_mapper(c, source, s_decl); s_mapper != ct.MAPPER_ID_NONE {
			inst_s_base = instantiate_type(c, raw_s_base, s_mapper)
		}
	}
	inst_t_base := raw_t_base
	if t_is_ref {
		if t_mapper := _build_base_ref_mapper(c, target, t_decl); t_mapper != ct.MAPPER_ID_NONE {
			inst_t_base = instantiate_type(c, raw_t_base, t_mapper)
		}
	}
	if inst_s_base == ct.TYPE_NONE || inst_t_base == ct.TYPE_NONE ||
		inst_s_base == source || inst_t_base == target {
		return .Unknown, false, false
	}

	is_root := _is_relater_root(&c.relater)
	_relater_push_pair(c, source, target)
	r := _relate_types(c, inst_s_base, inst_t_base, kind, false)
	_relater_pop_pair(c)

	unreliable := c.relater.had_unreliable_cutoff
	was_maybe := r == .Maybe
	if is_root {
		clear(&c.relater.maybe_keys)
		c.relater.had_unreliable_cutoff = false
		if r == .Maybe {
			return .True, true, !unreliable
		}
	}
	return r, true, !(was_maybe && unreliable)
}

@(private = "package", require_results)
_recursion_identity_target :: proc "contextless" (c: ^Checker, t_in: ct.Type_Id) -> ct.Type_Id {
	t := t_in
	for _ in 0 ..< 8 {
		h := ct.store_header(&c.store, t)
		if h == nil {
			return t
		}
		if h.kind == .Indexed_Access {
			if ia := ct.store_indexed_access(&c.store, t); ia != nil {
				t = ia.object_type
				continue
			}
		}
		if h.kind == .Substitution {
			if sub := ct.store_substitution(&c.store, t); sub != nil {
				t = sub.base_type
				continue
			}
		}
		if h.kind == .Index {
			if idx := ct.store_index_type(&c.store, t); idx != nil {
				t = idx.target
				continue
			}
		}
		break
	}
	return t
}

// Canonical identity key for recursion detection: distinguishes generic instantiations
// originating from the same generic interface/class/mapped/conditional declaration.
@(private = "package", require_results)
_recursion_identity_key :: proc "contextless" (c: ^Checker, t: ct.Type_Id) -> (u64, bool) {
	h := ct.store_header(&c.store, t)
	if h == nil {
		return 0, false
	}
	#partial switch h.kind {
	case .Object:
		obj := ct.store_object(&c.store, t)
		if obj == nil {
			return 0, false
		}
		if (.Reference in h.object_flags) && obj.target != ct.TYPE_NONE {
			if th := ct.store_header(&c.store, obj.target); th != nil && th.symbol != binder.SYMBOL_ID_NONE {
				return (u64(1) << 56) | u64(th.symbol), true
			}
			return (u64(1) << 56) | u64(obj.target), true
		}
		if h.alias_symbol != binder.SYMBOL_ID_NONE {
			return (u64(2) << 56) | u64(h.alias_symbol), true
		}
		if h.symbol != binder.SYMBOL_ID_NONE {
			return (u64(1) << 56) | u64(h.symbol), true
		}
		if obj.decl != binder.NODE_REF_NONE && obj.decl.node != 0 {
			return (u64(3) << 56) | (u64(obj.decl.file) << 32) | u64(obj.decl.node), true
		}
	case .Mapped:
		if h.alias_symbol != binder.SYMBOL_ID_NONE {
			return (u64(2) << 56) | u64(h.alias_symbol), true
		}
		if md := ct.store_mapped(&c.store, t); md != nil && md.decl != binder.NODE_REF_NONE && md.decl.node != 0 {
			return (u64(4) << 56) | (u64(md.decl.file) << 32) | u64(md.decl.node), true
		}
	case .Conditional:
		if h.alias_symbol != binder.SYMBOL_ID_NONE {
			return (u64(2) << 56) | u64(h.alias_symbol), true
		}
		if cd := ct.store_conditional(&c.store, t); cd != nil && cd.decl != binder.NODE_REF_NONE && cd.decl.node != 0 {
			return (u64(5) << 56) | (u64(cd.decl.file) << 32) | u64(cd.decl.node), true
		}
	}
	if h.alias_symbol != binder.SYMBOL_ID_NONE {
		return (u64(2) << 56) | u64(h.alias_symbol), true
	}
	return 0, false
}

// Fast-path relation for two generic instantiations sharing `target_type` (e.g. `Tree<Sub>` vs `Tree<Base>`
// or raw generic shell `ZodError` vs `ZodError<any>`).
// Returns `(result, true)` if variance definitively decides the relation, or `(.Unknown, false)` to fall back structurally.
@(private = "package", require_results)
_relate_same_target_via_variance :: proc(
	c: ^Checker,
	src_args_in, tgt_args_in: []ct.Type_Id,
	target_type: ct.Type_Id,
	kind: Relation_Kind,
) -> (ct.Ternary, bool) {
	th := ct.store_header(&c.store, target_type)
	if th == nil || th.symbol == binder.SYMBOL_ID_NONE {
		return .Unknown, false
	}

	// Pre-filter identical args BEFORE copying or probing variance:
	// - If ALL args are identical, immediately return `.True, true` (zero variance probing!).
	// - Otherwise measure variance ONLY for differing parameter indices (`needed_mask`).
	n_raw := min(len(src_args_in), len(tgt_args_in))
	if n_raw == 0 || len(src_args_in) != len(tgt_args_in) {
		return .Unknown, false
	}
	needed_mask: u64 = 0
	all_equal := true
	for i in 0 ..< n_raw {
		if src_args_in[i] != tgt_args_in[i] {
			all_equal = false
			if i < 64 {
				needed_mask |= (u64(1) << uint(i))
			} else {
				needed_mask = ~u64(0)
			}
		}
	}
	if all_equal {
		return .True, true
	}

	// Copy type arguments BEFORE `_get_type_param_variances_ex` because variance probing may grow store arrays.
	s_stack: [8]ct.Type_Id = ---
	t_stack: [8]ct.Type_Id = ---
	s_args, s_heap := _stack_or_heap_copy(src_args_in[:n_raw], s_stack[:], c.heap_alloc)
	t_args, t_heap := _stack_or_heap_copy(tgt_args_in[:n_raw], t_stack[:], c.heap_alloc)
	if len(s_args) != n_raw || len(t_args) != n_raw {
		if s_heap {
			delete(s_args, c.heap_alloc)
		}
		if t_heap {
			delete(t_args, c.heap_alloc)
		}
		return .Unknown, false
	}
	defer {
		if s_heap {
			delete(s_args, c.heap_alloc)
		}
		if t_heap {
			delete(t_args, c.heap_alloc)
		}
	}

	variances, has_explicit := _get_type_param_variances_ex(c, th.symbol, needed_mask)
	if len(variances) == 0 {
		return .Unknown, false
	}
	n := min(n_raw, len(variances))
	if n == 0 {
		return .Unknown, false
	}

	result := ct.Ternary.True
	unm_passed_mask: u64 = 0
	for i in 0 ..< n {
		if s_args[i] == t_args[i] {
			continue
		}
		vf := variances[i]
		base_v := vf & VARIANCE_MASK_BASE
		s_arg := s_args[i]
		t_arg := t_args[i]
		arg_r := ct.Ternary.False

		// Exact `tsgo` variance relation (`relater.go:3955-3994`):
		// 1. `.Unmeasurable`: test identity first (so structurally identical args like
		//    `Transaction<DB> <: Transaction<DB>` succeed in O(1) without expanding 70 methods);
		//    only bail to structural comparison when identity fails.
		// 2. `.Unreliable`: STILL run the variance check; succeed in O(1) if all params pass,
		//    and fall back to structural comparison ONLY on failure.
		if .Unmeasurable in vf {
			arg_r = _relate_types(c, s_arg, t_arg, .Identity, false)
			if arg_r == .True && i < 64 {
				unm_passed_mask |= (u64(1) << uint(i))
			}
		} else if base_v == {.Independent} {
			continue
		} else if kind == .Identity {
			arg_r = _relate_types(c, s_arg, t_arg, .Identity, false)
		} else if base_v == {.Covariant} {
			arg_r = _relate_types(c, s_arg, t_arg, kind, false)
		} else if base_v == {.Contravariant} {
			arg_r = _relate_types(c, t_arg, s_arg, kind, false)
		} else if base_v == {.Covariant, .Contravariant} {
			// Invariant: requires BOTH A <: B and B <: A!
			r1 := _relate_types(c, s_arg, t_arg, kind, false)
			if r1 != .False {
				r2 := _relate_types(c, t_arg, s_arg, kind, false)
				arg_r = ct.ternary_and(r1, r2)
			}
		} else {
			// Bivariant (`{}`): succeeds if A <: B OR B <: A.
			r1 := _relate_types(c, s_arg, t_arg, kind, false)
			if r1 != .False {
				arg_r = r1
			} else {
				arg_r = _relate_types(c, t_arg, s_arg, kind, false)
			}
		}

		if arg_r == .False {
			// Explicit TS 4.7 `in`/`out`/`in out` annotations are authoritative even if structurally compatible.
			if has_explicit {
				return .False, true
			}
			// Exact `tsgo` fast-fail (`relater.go:3303-3330`):
			// Allow structural fallback ONLY if any differing parameter is Unmeasurable/Unreliable
			// (skipping Unmeasurable HKT params that already matched identically!), or has a
			// covariant `void` target argument / contravariant rest tuple / optional mapped target.
			// Never let invariant structural fallback flip an authoritative `.False` into `.True`!
			allows_structural := (.Unmeasurable in vf) || (.Unreliable in vf)
			if !allows_structural {
				for j in 0 ..< n {
					if s_args[j] == t_args[j] {
						continue
					}
					vj := variances[j]
					if (.Unmeasurable in vj) && j < 64 && (unm_passed_mask & (u64(1) << uint(j))) != 0 {
						continue
					}
					if (.Unmeasurable in vj) || (.Unreliable in vj) {
						allows_structural = true
						break
					}
					bvj := vj & VARIANCE_MASK_BASE
					if bvj == {.Covariant} && _type_includes_void(c, t_args[j]) {
						allows_structural = true
						break
					}
					if bvj == {.Contravariant} && _is_contravariant_rest_tuple_candidate(c, s_args[j]) {
						allows_structural = true
						break
					}
				}
			}
			if !allows_structural && _target_uses_optional_mapped_type(c, target_type) {
				allows_structural = true
			}
			if allows_structural {
				return .Unknown, false
			}
			return .False, true
		}
		result = ct.ternary_and(result, arg_r)
	}

	return result, true
}

// Match `tsgo` `VarianceFlagsUnreliable` for `Partial<T>` / optional mapped wrappers:
// `Partial<A>` and `Partial<B>` can be mutually assignable even when `A` and `B` are unrelated
// (`nongenericPartialInstantiationsRelatedInBothDirections.ts`), so fall back structurally on failure.
@(private = "file", require_results)
_type_is_optional_mapped :: proc(c: ^Checker, t: ct.Type_Id) -> bool {
	if t == ct.TYPE_NONE || ct.store_kind(&c.store, t) != .Mapped {
		return false
	}
	md := ct.store_mapped(&c.store, t)
	return md != nil && md.optional_mod == .Add
}

@(private = "file", require_results)
_target_uses_optional_mapped_type :: proc(c: ^Checker, target_type: ct.Type_Id) -> bool {
	if target_type == ct.TYPE_NONE || ct.store_kind(&c.store, target_type) != .Object {
		return false
	}
	ensure_object_members_resolved(c, target_type)
	obj := ct.store_object(&c.store, target_type)
	if obj == nil {
		return false
	}
	for p in ct.object_props(&c.store, obj) {
		if _type_is_optional_mapped(c, p.type_id) {
			return true
		}
	}
	for sid in ct.object_call_sigs(&c.store, obj) {
		if sig := ct.store_signature(&c.store, sid); sig != nil {
			if _type_is_optional_mapped(c, sig.return_type) {
				return true
			}
			for pm in sig.params {
				if _type_is_optional_mapped(c, pm.type_id) {
					return true
				}
			}
		}
	}
	for sid in ct.object_construct_sigs(&c.store, obj) {
		if sig := ct.store_signature(&c.store, sid); sig != nil {
			if _type_is_optional_mapped(c, sig.return_type) {
				return true
			}
			for pm in sig.params {
				if _type_is_optional_mapped(c, pm.type_id) {
					return true
				}
			}
		}
	}
	return false
}

@(private = "package", require_results)
_relate_same_alias_via_variance :: proc(
	c: ^Checker,
	alias_sym: binder.Symbol_Id,
	src_args_in, tgt_args_in: []ct.Type_Id,
	kind: Relation_Kind,
) -> (ct.Ternary, bool) {
	n_raw := min(len(src_args_in), len(tgt_args_in))
	if n_raw == 0 || len(src_args_in) != len(tgt_args_in) {
		return .Unknown, false
	}
	needed_mask: u64 = 0
	all_equal := true
	for i in 0 ..< n_raw {
		if src_args_in[i] != tgt_args_in[i] {
			all_equal = false
			if i < 64 {
				needed_mask |= (u64(1) << uint(i))
			} else {
				needed_mask = ~u64(0)
			}
		}
	}
	if all_equal {
		return .True, true
	}

	s_stack: [8]ct.Type_Id = ---
	t_stack: [8]ct.Type_Id = ---
	s_args, s_heap := _stack_or_heap_copy(src_args_in[:n_raw], s_stack[:], c.heap_alloc)
	t_args, t_heap := _stack_or_heap_copy(tgt_args_in[:n_raw], t_stack[:], c.heap_alloc)
	if len(s_args) != n_raw || len(t_args) != n_raw {
		if s_heap {
			delete(s_args, c.heap_alloc)
		}
		if t_heap {
			delete(t_args, c.heap_alloc)
		}
		return .Unknown, false
	}
	defer {
		if s_heap {
			delete(s_args, c.heap_alloc)
		}
		if t_heap {
			delete(t_args, c.heap_alloc)
		}
	}

	variances, has_explicit := _get_alias_type_param_variances_ex(c, alias_sym, needed_mask)
	if len(variances) == 0 {
		return .Unknown, false
	}
	n := min(n_raw, len(variances))
	if n == 0 {
		return .Unknown, false
	}

	result := ct.Ternary.True
	for i in 0 ..< n {
		if s_args[i] == t_args[i] {
			continue
		}
		vf := variances[i]
		base_v := vf & VARIANCE_MASK_BASE
		s_arg := s_args[i]
		t_arg := t_args[i]
		arg_r := ct.Ternary.False

		if .Unmeasurable in vf {
			arg_r = _relate_types(c, s_arg, t_arg, .Identity, false)
		} else if base_v == {.Independent} {
			// Never treat an `.Unreliable` `.Independent` result as `.True` without structural
			// verification (only verified zero-usage in the structural walk skips the argument).
			if .Unreliable in vf {
				return .Unknown, false
			}
			continue
		} else if base_v == {.Covariant} {
			arg_r = _relate_types(c, s_arg, t_arg, kind, false)
		} else if base_v == {.Contravariant} {
			arg_r = _relate_types(c, t_arg, s_arg, kind, false)
		} else if base_v == {.Covariant, .Contravariant} {
			r1 := _relate_types(c, s_arg, t_arg, kind, false)
			if r1 != .False {
				r2 := _relate_types(c, t_arg, s_arg, kind, false)
				arg_r = ct.ternary_and(r1, r2)
			}
		} else {
			r1 := _relate_types(c, s_arg, t_arg, kind, false)
			if r1 != .False {
				arg_r = r1
			} else {
				arg_r = _relate_types(c, t_arg, s_arg, kind, false)
			}
		}

		if arg_r == .False {
			if has_explicit {
				return .False, true
			}
			// Non-explicit alias variance is `.Unreliable`: fall back cleanly to structural comparison!
			return .Unknown, false
		}
		result = ct.ternary_and(result, arg_r)
	}
	return result, true
}

@(private = "package", require_results)
_relate_deferred_conditionals :: proc(
	c: ^Checker,
	source, target: ct.Type_Id,
	kind: Relation_Kind,
) -> (result: ct.Ternary) {
	sc := ct.store_conditional(&c.store, source)
	tc := ct.store_conditional(&c.store, target)
	if sc == nil || tc == nil {
		return .False
	}
	s_data := sc^
	t_data := tc^

	if s_data.decl != binder.NODE_REF_NONE && s_data.decl == t_data.decl &&
		(s_data.mapper == t_data.mapper || _mappers_structurally_equal(c, s_data.mapper, t_data.mapper, 0)) {
		return .True
	}

	// Roll back coinductive `maybe_keys` and `had_unreliable_cutoff` on EVERY `.False` return
	// so failed speculative deferred-conditional probes never poison subsequent relation checks.
	saved_maybe := len(c.relater.maybe_keys)
	saved_unreliable := c.relater.had_unreliable_cutoff
	defer if result == .False {
		if len(c.relater.maybe_keys) > saved_maybe {
			resize(&c.relater.maybe_keys, saved_maybe)
		}
		c.relater.had_unreliable_cutoff = saved_unreliable
	}

	res := ct.Ternary.True

	// 1. Bidirectional checkType relation BEFORE expensive `infer` inference on `extends`.
	s_check := instantiate_type(c, s_data.check_type, s_data.mapper)
	t_check := instantiate_type(c, t_data.check_type, t_data.mapper)
	if s_check != t_check {
		chk_maybe := len(c.relater.maybe_keys)
		chk_unreliable := c.relater.had_unreliable_cutoff
		r_chk := _relate_types(c, s_check, t_check, kind, false)
		if r_chk == .False {
			if len(c.relater.maybe_keys) > chk_maybe {
				resize(&c.relater.maybe_keys, chk_maybe)
			}
			c.relater.had_unreliable_cutoff = chk_unreliable
			r_chk = _relate_types(c, t_check, s_check, kind, false)
			if r_chk == .False {
				return .False
			}
		}
		res = ct.ternary_and(res, r_chk)
	}

	// 2. Mirrors `tsgo` `relater.go:3755-3776`:
	//    Instantiate `extends` types; if `source` has `infer` params, infer them from `t_ext`
	//    against `s_ext` and instantiate `s_ext` (and later `s_true`) with the inferred mapper.
	t_ext := instantiate_type(c, t_data.extends_type, t_data.mapper)
	s_ext: ct.Type_Id
	infer_mapper := ct.MAPPER_ID_NONE
	if len(s_data.infer_params) > 0 {
		inf_stack: [8]ct.Type_Id = ---
		inf_params, inf_heap := _stack_or_heap_copy(s_data.infer_params, inf_stack[:], c.heap_alloc)
		defer if inf_heap {
			delete(inf_params, c.heap_alloc)
		}
		if len(inf_params) != len(s_data.infer_params) {
			return .False
		}
		pat_mapper := s_data.mapper
		if pat_mapper != ct.MAPPER_ID_NONE {
			id_inf_mapper, _ := ct.make_shadow_array_mapper(&c.store, inf_params, inf_params)
			pat_mapper, _ = ct.merge_mappers(&c.store, id_inf_mapper, s_data.mapper)
		}
		s_ext = instantiate_type(c, s_data.extends_type, pat_mapper)

		n_inf := len(inf_params)
		infos_stack: [8]Inference_Info
		infos: []Inference_Info
		infos_heap := false
		if n_inf <= len(infos_stack) {
			infos = infos_stack[:n_inf]
		} else {
			ib, i_err := make([]Inference_Info, n_inf, c.heap_alloc)
			if i_err != nil {
				return .False
			}
			infos = ib
			infos_heap = true
		}
		defer {
			for &info in infos {
				delete(info.candidates)
				delete(info.contra_candidates)
			}
			if infos_heap {
				delete(infos, c.heap_alloc)
			}
		}
		for tp, i in inf_params {
			tpd := ct.store_type_param(&c.store, tp)
			is_const := tpd != nil && tpd.is_const
			infos[i] = Inference_Info{
				type_param     = tp,
				priority       = INFERENCE_PRIORITY_MAX,
				top_level      = true,
				is_const_param = is_const,
				prefer_literal = is_const,
				implied_arity  = -1,
			}
		}
		_infer_types_entry(c, infos, t_ext, s_ext, u16(Inference_Priority.Direct), false)

		vals_stack: [8]ct.Type_Id = ---
		inferred_vals, vals_heap := _stack_or_heap_alloc(ct.Type_Id, vals_stack[:], n_inf, c.heap_alloc)
		defer if vals_heap {
			delete(inferred_vals, c.heap_alloc)
		}
		if len(inferred_vals) != n_inf {
			return .False
		}
		for &info, i in infos {
			cov_t := ct.TYPE_NONE
			if len(info.candidates) == 1 {
				cov_t = info.candidates[0]
			} else if len(info.candidates) > 1 {
				cov_t, _ = ct.make_union(&c.store, info.candidates[:])
			}
			contra_t := ct.TYPE_NONE
			if len(info.contra_candidates) == 1 {
				contra_t = info.contra_candidates[0]
			} else if len(info.contra_candidates) > 1 {
				contra_t, _ = ct.make_intersection(&c.store, info.contra_candidates[:])
			}
			resolved := ct.TYPE_NONE
			if cov_t == ct.TYPE_NONE {
				resolved = contra_t
			} else if contra_t == ct.TYPE_NONE {
				resolved = cov_t
			} else if (ct.store_flags(&c.store, cov_t) & ct.Type_Flags{.Never, .Any}) == {} {
				matches_contra := false
				for cc in info.contra_candidates {
					p_maybe := len(c.relater.maybe_keys)
					p_unrel := c.relater.had_unreliable_cutoff
					pr := _relate_types(c, cov_t, cc, .Assignable, false)
					if pr != .False {
						matches_contra = true
						break
					}
					if len(c.relater.maybe_keys) > p_maybe {
						resize(&c.relater.maybe_keys, p_maybe)
					}
					c.relater.had_unreliable_cutoff = p_unrel
				}
				resolved = cov_t if matches_contra else contra_t
			} else {
				resolved = contra_t
			}
			if resolved == ct.TYPE_NONE {
				resolved = ct.TYPE_UNKNOWN
			} else if tpd := ct.store_type_param(&c.store, info.type_param); tpd != nil && tpd.constraint != ct.TYPE_NONE {
				con := instantiate_type(c, tpd.constraint, pat_mapper)
				if con != ct.TYPE_NONE && con != ct.TYPE_ANY && con != ct.TYPE_UNKNOWN {
					p_maybe := len(c.relater.maybe_keys)
					p_unrel := c.relater.had_unreliable_cutoff
					pr := _relate_types(c, resolved, con, .Assignable, false)
					if pr == .False {
						if len(c.relater.maybe_keys) > p_maybe {
							resize(&c.relater.maybe_keys, p_maybe)
						}
						c.relater.had_unreliable_cutoff = p_unrel
						return .False
					}
					res = ct.ternary_and(res, pr)
				}
			}
			inferred_vals[i] = resolved
		}
		if m, m_err := ct.make_array_mapper(&c.store, inf_params, inferred_vals); m_err == nil {
			infer_mapper = m
			s_ext = instantiate_type(c, s_ext, infer_mapper)
		}
	} else {
		s_ext = instantiate_type(c, s_data.extends_type, s_data.mapper)
	}

	r_ext := _relate_types(c, s_ext, t_ext, .Identity, false)
	if r_ext == .False {
		return .False
	}
	res = ct.ternary_and(res, r_ext)

	// 3. Relate instantiated true and false branches under `kind`.
	s_true := get_conditional_true_type(c, source)
	if infer_mapper != ct.MAPPER_ID_NONE {
		s_true = instantiate_type(c, s_true, infer_mapper)
	}
	t_true := get_conditional_true_type(c, target)
	rt := _relate_types(c, s_true, t_true, kind, false)
	if rt == .False {
		return .False
	}
	res = ct.ternary_and(res, rt)

	s_false := get_conditional_false_type(c, source)
	t_false := get_conditional_false_type(c, target)
	rf := _relate_types(c, s_false, t_false, kind, false)
	if rf == .False {
		return .False
	}
	return ct.ternary_and(res, rf)
}

@(private = "package")
_push_mismatch_prop :: #force_inline proc "contextless" (c: ^Checker, name: str.Atom) {
	if c.relater.prop_path_depth < len(c.relater.prop_path_stack) {
		c.relater.prop_path_stack[c.relater.prop_path_depth] = name
	}
	c.relater.prop_path_depth += 1
}

@(private = "package")
_pop_mismatch_prop :: #force_inline proc "contextless" (c: ^Checker) {
	if c.relater.prop_path_depth > 0 {
		c.relater.prop_path_depth -= 1
	}
}

@(private = "package")
_record_prop_mismatch :: proc "contextless" (
	c: ^Checker,
	src, tgt: ct.Type_Id,
	prop_name: str.Atom,
	missing: bool,
	priv: bool,
) {
	// Keep the deepest leaf failure so nested paths like `user.address.zip` are never overwritten by outer frames!
	if c.relater.mismatch.has_mismatch {
		return
	}
	info := Mismatch_Info{
		has_mismatch     = true,
		source           = src,
		target           = tgt,
		prop_name        = prop_name,
		missing_prop     = missing,
		private_mismatch = priv,
	}
	depth := min(c.relater.prop_path_depth, len(c.relater.prop_path_stack))
	start := 0
	if depth > 4 {
		start = depth - 4
	}
	idx := 0
	for i := start; i < depth && idx < 4; i += 1 {
		info.prop_path[idx] = c.relater.prop_path_stack[i]
		idx += 1
	}
	// If leaf prop_name was not already pushed (e.g. missing/optional/private prop), append it!
	if prop_name != str.ATOM_NONE && (idx == 0 || info.prop_path[idx - 1] != prop_name) {
		if idx < 4 {
			info.prop_path[idx] = prop_name
			idx += 1
		} else {
			info.prop_path[0] = info.prop_path[1]
			info.prop_path[1] = info.prop_path[2]
			info.prop_path[2] = info.prop_path[3]
			info.prop_path[3] = prop_name
		}
	}
	info.prop_path_len = u8(idx)
	c.relater.mismatch = info
}

@(private = "package", require_results)
_fmt_mismatch_path :: proc(c: ^Checker, m: ^Mismatch_Info) -> string {
	if m.prop_path_len == 0 {
		if m.prop_name == str.ATOM_NONE {
			return ""
		}
		return prop_display_name(c, m.prop_name)
	}
	if m.prop_path_len == 1 {
		return prop_display_name(c, m.prop_path[0])
	}
	total_len := int(m.prop_path_len) - 1
	for i in 0 ..< int(m.prop_path_len) {
		total_len += len(prop_display_name(c, m.prop_path[i]))
	}
	b, err := strings.builder_make(0, total_len, arena.allocator(&c.arena))
	if err != nil {
		return prop_display_name(c, m.prop_name)
	}
	for i in 0 ..< int(m.prop_path_len) {
		if i > 0 {
			strings.write_byte(&b, '.')
		}
		strings.write_string(&b, prop_display_name(c, m.prop_path[i]))
	}
	return strings.to_string(b)
}
