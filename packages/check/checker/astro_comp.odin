#+vet explicit-allocators
package checker

import "mimir:ast"
import "mimir:diag"
import sp "mimir:span"
import "mimir:str"
import binder "mimir_check:binder"
import ct "mimir_check:types"

// =============================================================================
// Astro Lowered Component Checking (`__mimir_astro_comp(Comp, props, hasChildren?)`)
// =============================================================================
// Handles all component signatures usable inside `.astro` templates:
// - `.astro` components: `(_props: Props) => any` (generic & non-generic)
// - `.tsx` / React / Preact / Solid function components: `(props: Props, ctx?: any) => JSX.Element`
// - 0-parameter function components: `() => JSX.Element`
// - Class components & Svelte 4 legacy `SvelteComponent`: `new (props: Props) => Instance`
// - Svelte 5 components (both Mimir-lowered `.svelte` AND external `svelte` `Component<Props>`):
//   `(this: void, internals: ComponentInternals, props: Props) => Exports` (generic & non-generic)

@(private = "package", require_results)
_check_astro_component_call :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Call_Expr,
) -> ct.Type_Id {
	ret_t := _astro_element_return_type(c)
	if e == nil || len(e.arguments) < 2 {
		return ret_t
	}

	comp_expr, comp_ok := ast.argument_as_expr(e.arguments[0])
	props_expr, props_ok := ast.argument_as_expr(e.arguments[1])
	if !comp_ok || !props_ok || comp_expr == nil || props_expr == nil {
		for arg in e.arguments {
			_check_argument_expr(c, file_id, arg, ct.TYPE_NONE)
		}
		return ret_t
	}

	has_children := false
	if len(e.arguments) >= 3 {
		if ch_expr, ch_ok := ast.argument_as_expr(e.arguments[2]); ch_ok && ch_expr != nil {
			if bl, is_bl := ast.expr_without_parens(ch_expr).(^ast.Boolean_Literal); is_bl && bl != nil {
				has_children = bl.value
			}
		}
	}

	comp_span := ast.expr_span(comp_expr)
	comp_t := check_expr(c, file_id, comp_expr)
	effective_comp, _ := _unwrap_nullish_for_access(c, file_id, comp_span, comp_t, false)

	if effective_comp == ct.TYPE_ANY || effective_comp == ct.TYPE_ERROR {
		_ = check_expr(c, file_id, props_expr, ct.TYPE_NONE)
		return ret_t
	}

	// Dynamic HTML tag string variable (`const Tag: "h1" | "h2" = "h1"; <Tag />` or `const Tag: string = ...`).
	if _is_astro_dynamic_tag_type(c, effective_comp) {
		_ = check_expr(c, file_id, props_expr, ct.TYPE_NONE)
		return ret_t
	}

	apparent := get_apparent_type(c, effective_comp)
	if apparent == ct.TYPE_NONE || apparent == ct.TYPE_ERROR {
		_ = check_expr(c, file_id, props_expr, ct.TYPE_NONE)
		return ret_t
	}

	call_buf: _Sig_Buf
	_collect_signatures_buf(c, apparent, false, &call_buf)
	defer _sig_buf_destroy(&call_buf)
	call_sigs := _sig_buf_slice(&call_buf)

	construct_buf: _Sig_Buf
	_collect_signatures_buf(c, apparent, true, &construct_buf)
	defer _sig_buf_destroy(&construct_buf)
	construct_sigs := _sig_buf_slice(&construct_buf)

	is_construct := false
	raw_sigs: []ct.Sig_Id
	if len(call_sigs) > 0 {
		raw_sigs = call_sigs
	} else if len(construct_sigs) > 0 {
		raw_sigs = construct_sigs
		is_construct = true
	}

	// Mixed union of components (e.g. `AstroComp | SvelteComp | ClassComp`).
	if len(raw_sigs) == 0 && ct.store_kind(&c.store, apparent) == .Union {
		if _check_astro_union_component(c, file_id, comp_span, props_expr, apparent, has_children) {
			return ret_t
		}
	}

	if len(raw_sigs) == 0 {
		_ = check_expr(c, file_id, props_expr, ct.TYPE_NONE)
		emit_diag(c, file_id, comp_span, diag.DIAG_T_NOT_CALLABLE, "not_callable", "callable", type_string(c, effective_comp))
		return ret_t
	}

	props_arg_slice := e.arguments[1:2]

	// Single-signature fast path (99% of components: `.astro`, `.svelte`, `.tsx`, class components).
	if len(raw_sigs) == 1 {
		norm_sid, is_synth := _astro_normalize_component_signature(c, apparent, raw_sigs[0], is_construct, ret_t)
		if norm_sid == ct.SIG_ID_NONE {
			_ = check_expr(c, file_id, props_expr, ct.TYPE_NONE)
			return ret_t
		}
		_ = _check_astro_single_sig(
			c,
			file_id,
			comp_span,
			norm_sid,
			is_synth,
			props_arg_slice,
			props_expr,
			has_children,
			.Assignable,
			true,
		)
		return ret_t
	}

	// Multi-signature / overloaded component: normalize all signatures, then run 2-phase overload selection.
	norm_stack: [8]ct.Sig_Id = ---
	synth_stack: [8]bool = ---
	norm_sigs, norm_heap := _stack_or_heap_alloc(ct.Sig_Id, norm_stack[:], len(raw_sigs), c.heap_alloc)
	defer if norm_heap {
		delete(norm_sigs, c.heap_alloc)
	}
	norm_synth, synth_heap := _stack_or_heap_alloc(bool, synth_stack[:], len(raw_sigs), c.heap_alloc)
	defer if synth_heap {
		delete(norm_synth, c.heap_alloc)
	}

	norm_count := 0
	for rsid in raw_sigs {
		nsid, is_synth := _astro_normalize_component_signature(c, apparent, rsid, is_construct, ret_t)
		if nsid != ct.SIG_ID_NONE {
			norm_sigs[norm_count] = nsid
			norm_synth[norm_count] = is_synth
			norm_count += 1
		}
	}
	if norm_count == 0 {
		_ = check_expr(c, file_id, props_expr, ct.TYPE_NONE)
		return ret_t
	}

	phases := [2]Relation_Kind{.Subtype, .Assignable}
	checkpoint := len(c.diags.items) if c.diags != nil else 0

	for phase_kind in phases {
		for i in 0 ..< norm_count {
			matched := _check_astro_single_sig(
				c,
				file_id,
				comp_span,
				norm_sigs[i],
				norm_synth[i],
				props_arg_slice,
				props_expr,
				has_children,
				phase_kind,
				false,
			)
			has_new_err := _astro_has_error_diag_since(c.diags, checkpoint)
			if matched && !has_new_err {
				return ret_t
			}
			if c.diags != nil {
				diag.bag_rewind(c.diags, checkpoint)
			}
			_invalidate_expr_node_cache(c, file_id, props_expr)
		}
	}

	// No overload matched: check arguments once for inner errors and report mismatch against the primary signature
	// if it was single-overload-like or emit `no_overload_matches` cleanly.
	_ = check_expr(c, file_id, props_expr, ct.TYPE_NONE)
	emit_diag(c, file_id, comp_span, diag.DIAG_T_NO_OVERLOAD_MATCHES, "no_overload_matches")
	return ret_t
}

@(private = "file", require_results)
_astro_element_return_type :: proc(c: ^Checker) -> ct.Type_Id {
	if el_atom, ok := lookup_pb_atom(c, "__MimirAstroElement"); ok {
		if gsym, found := binder.symbol_table_pool_get(&c.pb.tables, c.pb.globals, el_atom); found {
			t := get_declared_type_of_symbol(c, binder.get_canonical_symbol(c.pb, gsym))
			if t != ct.TYPE_NONE && t != ct.TYPE_ERROR {
				return t
			}
		}
	}
	return ct.TYPE_ANY
}

@(private = "file", require_results)
_is_astro_dynamic_tag_type :: proc(c: ^Checker, type_id: ct.Type_Id) -> bool {
	f := ct.store_flags(&c.store, type_id)
	if (.String in f) || (.String_Literal in f) {
		return true
	}
	if ct.store_kind(&c.store, type_id) == .Union {
		if u := ct.store_union(&c.store, type_id); u != nil && len(u.types) > 0 {
			for m in u.types {
				mf := ct.store_flags(&c.store, m)
				if (.String not_in mf) && (.String_Literal not_in mf) {
					return false
				}
			}
			return true
		}
	}
	return false
}

// =============================================================================
// Svelte 5 / Multi-Framework Component Signature Detection & Normalization
// =============================================================================

// Detect whether a 2-parameter call signature follows Svelte 5's `(internals, props) => Exports` convention
// (as opposed to React's `(props, deprecatedLegacyContext?) => ReactNode` or Vue's `(props, ctx) => VNode`).
@(private = "file", require_results)
_is_svelte5_component_signature :: proc(
	c: ^Checker,
	comp_t: ct.Type_Id,
	sig: ^ct.Signature,
) -> bool {
	if sig == nil || sig.has_rest || len(sig.params) != 2 {
		return false
	}

	// 1. Structural Svelte 5 component markers on `comp_t` (`z_$$bindings` from real `svelte` 5.x,
	//    or `__checkBinding` / `__bindings` from Mimir's lowered Svelte components & prelude).
	if _has_svelte5_component_marker(c, comp_t) {
		return true
	}

	p0 := sig.params[0]
	p1 := sig.params[1]

	// 2. First parameter name or type matches Svelte 5's internal anchor/internals parameter.
	if p0.name != str.ATOM_NONE {
		p0_name := atom_str(c, p0.name)
		if p0_name == "internals" || p0_name == "$$anchor" || p0_name == "$$internals" {
			return true
		}
	}
	if _type_symbol_is_named(c, p0.type_id, "ComponentInternals") {
		return true
	}

	// 3. Both parameters required and second parameter explicitly named `props` or `$$props`.
	if sig.min_arg_count == 2 && p1.name != str.ATOM_NONE {
		p1_name := atom_str(c, p1.name)
		if p1_name == "props" || p1_name == "$$props" {
			return true
		}
	}

	return false
}

@(private = "file", require_results)
_has_svelte5_component_marker :: proc(c: ^Checker, comp_t: ct.Type_Id, depth: int = 0) -> bool {
	if depth >= 4 || comp_t == ct.TYPE_NONE || comp_t == ct.TYPE_ERROR {
		return false
	}
	#partial switch ct.store_kind(&c.store, comp_t) {
	case .Object:
		ensure_object_members_resolved(c, comp_t)
		obj := ct.store_object(&c.store, comp_t)
		if obj == nil {
			return false
		}
		for p in obj.props {
			pname := atom_str(c, p.name)
			if pname == "z_$$bindings" || pname == "__checkBinding" || pname == "__bindings" {
				return true
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, comp_t); inter != nil {
			for m in inter.types {
				if _has_svelte5_component_marker(c, m, depth + 1) {
					return true
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
_type_symbol_is_named :: proc(c: ^Checker, type_id: ct.Type_Id, expected_name: string) -> bool {
	if type_id == ct.TYPE_NONE || type_id == ct.TYPE_ERROR {
		return false
	}
	h := ct.store_header(&c.store, type_id)
	if h == nil {
		return false
	}
	sym_id := h.symbol
	if sym_id == binder.SYMBOL_ID_NONE && h.kind == .Object {
		if obj := ct.store_object(&c.store, type_id); obj != nil && obj.target != ct.TYPE_NONE {
			if th := ct.store_header(&c.store, obj.target); th != nil {
				sym_id = th.symbol
			}
		}
	}
	if sym_id == binder.SYMBOL_ID_NONE {
		return false
	}
	sym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, sym_id))
	if sym == nil || sym.name == str.ATOM_NONE {
		return false
	}
	return str.interner_str(&c.pb.interner, sym.name) == expected_name
}

// Extract the props parameter type from a component's call or construct signature.
@(private = "file", require_results)
_astro_extract_props_from_sig :: proc(
	c: ^Checker,
	comp_t: ct.Type_Id,
	sig: ^ct.Signature,
	is_construct: bool,
) -> ct.Type_Id {
	if sig == nil {
		return ct.TYPE_ANY
	}

	if is_construct {
		// Svelte 4 legacy `SvelteComponent`: instance exposes `$$prop_def: Props`.
		if prop_def_atom, ok := lookup_pb_atom(c, "$$prop_def"); ok {
			if p, found := get_property_of_type(c, sig.return_type, prop_def_atom); found {
				return p.type_id
			}
		}
		if len(sig.params) > 0 && !sig.params[0].is_rest {
			return sig.params[0].type_id
		}
		// Vue 3 `DefineComponent` (`new (...args: any[]) => { $props: Props }`) or instance `props`.
		if vprops_atom, ok := lookup_pb_atom(c, "$props"); ok {
			if p, found := get_property_of_type(c, sig.return_type, vprops_atom); found {
				return p.type_id
			}
		}
		if p, found := get_property_of_type(c, sig.return_type, c.atom_props); found {
			return p.type_id
		}
		return ct.TYPE_EMPTY_OBJECT
	}

	// Call signature (function component).
	if len(sig.params) == 0 {
		return ct.TYPE_EMPTY_OBJECT
	}
	if _is_svelte5_component_signature(c, comp_t, sig) {
		return sig.params[1].type_id
	}
	if sig.params[0].is_rest {
		if el, _, is_arr := get_array_element_type(c, sig.params[0].type_id); is_arr {
			return el
		}
		return ct.TYPE_ANY
	}
	return sig.params[0].type_id
}

// Normalize a component signature into a 1-parameter `(props: Props) => __MimirAstroElement` signature
// while preserving generic `type_params` and `mapper`. Reuses `sid` directly with zero allocations
// for standard 1-parameter non-rest function components (`.astro`, `.tsx`).
@(private = "file", require_results)
_astro_normalize_component_signature :: proc(
	c: ^Checker,
	comp_t: ct.Type_Id,
	sid: ct.Sig_Id,
	is_construct: bool,
	ret_t: ct.Type_Id,
) -> (norm_sid: ct.Sig_Id, is_synthetic: bool) {
	sig_ptr := ct.store_signature(&c.store, sid)
	if sig_ptr == nil {
		return ct.SIG_ID_NONE, false
	}
	sig := sig_ptr^

	// Zero-allocation fast path: standard 1-arg non-rest function component (`.astro`, `.tsx`).
	if !is_construct && len(sig.params) == 1 && !sig.params[0].is_rest {
		return sid, false
	}

	props_t := _astro_extract_props_from_sig(c, comp_t, &sig, is_construct)
	params, p_err := make([]ct.Param_Info, 1, c.store.alloc)
	if p_err != nil {
		return ct.SIG_ID_NONE, false
	}
	params[0] = ct.Param_Info{
		name        = c.atom_props,
		type_id     = props_t,
		is_optional = false,
	}

	nsid, add_err := ct.store_add_signature(&c.store, ct.Signature{
		type_params   = sig.type_params,
		params        = params,
		return_type   = ret_t,
		min_arg_count = 1,
		has_rest      = false,
		mapper        = sig.mapper,
	})
	if add_err != nil {
		return ct.SIG_ID_NONE, false
	}
	return nsid, true
}

// =============================================================================
// Single-Signature Props Inference, Validation & Pinpoint Span Reporting
// =============================================================================

@(private = "file", require_results)
_check_astro_single_sig :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	comp_span: sp.Span,
	sig_id_in: ct.Sig_Id,
	is_synthetic: bool,
	props_arg_slice: []ast.Argument,
	props_expr: ast.Expr,
	has_children: bool,
	rel_kind: Relation_Kind,
	report: bool,
) -> bool {
	sig_ptr := ct.store_signature(&c.store, sig_id_in)
	if sig_ptr == nil {
		return false
	}
	orig_sig := sig_ptr^
	sig := orig_sig

	// 1. Infer generic type arguments if the component signature is generic (works identically for
	//    generic `.astro`, generic `.tsx`, AND generic `.svelte` `<script generics="T">` components!).
	if len(sig.type_params) > 0 {
		tp_stack: [8]ct.Type_Id = ---
		tparams, tp_heap := _stack_or_heap_copy(sig.type_params, tp_stack[:], c.heap_alloc)
		if len(tparams) != len(sig.type_params) {
			return false
		}
		defer if tp_heap {
			delete(tparams, c.heap_alloc)
		}

		memo_sig_id := ct.SIG_ID_NONE if is_synthetic else sig_id_in
		inferred, inf_ok := infer_call_type_arguments(
			c,
			file_id,
			memo_sig_id,
			tparams,
			&sig,
			props_arg_slice,
			ct.TYPE_NONE,
			!report,
		)
		defer delete(inferred, c.heap_alloc)
		if !inf_ok {
			if !report {
				return false
			}
		} else {
			mapper, _ := ct.make_array_mapper(&c.store, tparams, inferred)
			if report {
				clamped := false
				for tp, ti in tparams {
					if ti >= len(inferred) {
						break
					}
					if inferred[ti] == ct.TYPE_ANY || inferred[ti] == ct.TYPE_ERROR || inferred[ti] == ct.TYPE_NEVER {
						continue
					}
					if con := get_type_param_constraint(c, tp); con != ct.TYPE_NONE {
						inst_con := instantiate_type(c, con, mapper)
						if inst_con != ct.TYPE_ANY && inst_con != ct.TYPE_ERROR && !is_type_assignable_to(c, inferred[ti], inst_con) {
							inferred[ti] = inst_con
							clamped = true
						}
					}
				}
				if clamped {
					mapper, _ = ct.make_array_mapper(&c.store, tparams, inferred)
				}
			}
			inst_sid := instantiate_signature(c, sig_id_in, mapper, true)
			sig = ct.store_signature(&c.store, inst_sid)^
			_invalidate_expr_node_cache(c, file_id, props_expr)
		}
	}

	target_props := sig.params[0].type_id if len(sig.params) > 0 else ct.TYPE_EMPTY_OBJECT
	props_t := _check_astro_props_expr(c, file_id, props_expr, target_props, has_children)

	if !report {
		if !is_type_related_to(c, props_t, target_props, rel_kind) {
			return false
		}
		if rel_kind == .Subtype && ct.store_kind(&c.store, props_t) == .Object &&
			(.Fresh_Literal in ct.store_object_flags(&c.store, props_t)) {
			if !is_type_assignable_to(c, props_t, target_props) {
				return false
			}
		}
		return true
	}

	if _relate_entry(c, props_t, target_props, .Assignable, true) != .False {
		return true
	}

	saved_mismatch := c.relater.mismatch
	_report_astro_props_mismatch(c, file_id, comp_span, props_expr, props_t, target_props, saved_mismatch)
	return false
}

// Check the lowered `{ ... }` props literal with contextual type `target_props`, tag it with
// `.Jsx_Attributes` (enforcing excess-property checks on `{}` and exempting hyphenated attrs),
// and satisfy slot-backed `children` when the `.astro` tag has semantic template children.
@(private = "file", require_results)
_check_astro_props_expr :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	props_expr: ast.Expr,
	target_props: ct.Type_Id,
	has_children: bool,
) -> ct.Type_Id {
	props_t := check_expr(c, file_id, props_expr, target_props)
	if props_t == ct.TYPE_NONE || props_t == ct.TYPE_ERROR || props_t == ct.TYPE_ANY || props_t == ct.TYPE_EMPTY_OBJECT {
		return props_t
	}
	if _, is_obj := ast.expr_without_parens(props_expr).(^ast.Object_Expr); !is_obj {
		return props_t
	}
	if ct.store_kind(&c.store, props_t) != .Object {
		return props_t
	}
	pflags := ct.store_object_flags(&c.store, props_t)
	if .Object_Literal not_in pflags {
		return props_t
	}

	ct.store_header(&c.store, props_t).object_flags += {.Jsx_Attributes}

	// When `<Comp ...>slot children</Comp>` has semantic template children and the component declares
	// a `children` prop (e.g. Svelte 5 `children: Snippet` or React `children: ReactNode`), synthesize
	// `children` only if the user did not explicitly pass a `children={...}` attribute.
	if has_children && target_props != ct.TYPE_NONE && target_props != ct.TYPE_ANY && target_props != ct.TYPE_ERROR {
		sobj := ct.store_object(&c.store, props_t)
		if sobj != nil {
			if _, has_explicit := ct.object_find_prop(sobj, c.atom_children); !has_explicit {
				if target_ch, target_wants_children := get_property_of_type(c, target_props, c.atom_children); target_wants_children {
					ch_pinfo := ct.Prop_Info{
						name    = c.atom_children,
						type_id = target_ch.type_id,
					}
					_ = ct.object_add_prop(ct.store_object(&c.store, props_t), ch_pinfo, c.store.alloc)
					if reg_id := ct.store_object(&c.store, props_t).regular_type; reg_id != ct.TYPE_NONE {
						if reg_obj := ct.store_object(&c.store, reg_id); reg_obj != nil {
							_ = ct.object_add_prop(reg_obj, ch_pinfo, c.store.alloc)
						}
					}
				}
			}
		}
	}

	return props_t
}

@(private = "file", require_results)
_check_astro_union_component :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	comp_span: sp.Span,
	props_expr: ast.Expr,
	union_t: ct.Type_Id,
	has_children: bool,
) -> bool {
	u := ct.store_union(&c.store, union_t)
	if u == nil || len(u.types) == 0 {
		return false
	}

	m_stack: [16]ct.Type_Id = ---
	members, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
	defer if m_heap {
		delete(members, c.heap_alloc)
	}

	mp_stack: [16]ct.Type_Id = ---
	member_props, mp_heap := _stack_or_heap_alloc(ct.Type_Id, mp_stack[:], len(members), c.heap_alloc)
	defer if mp_heap {
		delete(member_props, c.heap_alloc)
	}

	for m, i in members {
		if _is_astro_dynamic_tag_type(c, m) {
			member_props[i] = ct.TYPE_ANY
			continue
		}
		cbuf: _Sig_Buf
		_collect_signatures_buf(c, m, false, &cbuf)
		csigs := _sig_buf_slice(&cbuf)
		if len(csigs) > 0 {
			sig := ct.store_signature(&c.store, csigs[0])
			member_props[i] = _astro_extract_props_from_sig(c, m, sig, false)
			_sig_buf_destroy(&cbuf)
			continue
		}
		_sig_buf_destroy(&cbuf)

		nbuf: _Sig_Buf
		_collect_signatures_buf(c, m, true, &nbuf)
		nsigs := _sig_buf_slice(&nbuf)
		if len(nsigs) > 0 {
			sig := ct.store_signature(&c.store, nsigs[0])
			member_props[i] = _astro_extract_props_from_sig(c, m, sig, true)
			_sig_buf_destroy(&nbuf)
			continue
		}
		_sig_buf_destroy(&nbuf)
		return false
	}

	combined_props, _ := ct.make_intersection(&c.store, member_props)
	props_t := _check_astro_props_expr(c, file_id, props_expr, combined_props, has_children)
	if _relate_entry(c, props_t, combined_props, .Assignable, true) == .False {
		saved_mismatch := c.relater.mismatch
		_report_astro_props_mismatch(c, file_id, comp_span, props_expr, props_t, combined_props, saved_mismatch)
	}
	return true
}

// Emit pinpoint per-property diagnostics for Astro component prop mismatches so each invalid or
// unknown attribute maps cleanly to its exact `.astro` attribute span (and missing required props
// map cleanly to the component tag span).
@(private = "file")
_report_astro_props_mismatch :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	comp_span: sp.Span,
	props_expr: ast.Expr,
	props_t: ct.Type_Id,
	target_props: ct.Type_Id,
	initial_mismatch: Mismatch_Info,
) {
	resolved_target := target_props
	if ct.store_kind(&c.store, resolved_target) == .Mapped {
		if r := resolve_mapped_type(c, resolved_target); r != ct.TYPE_NONE {
			resolved_target = r
		}
	} else if ct.store_kind(&c.store, resolved_target) == .Conditional {
		if r := eval_conditional_type(c, resolved_target); r != ct.TYPE_NONE {
			resolved_target = r
		}
	}

	props_obj, is_obj := ast.expr_without_parens(props_expr).(^ast.Object_Expr)

	// Decompose concrete object targets per explicit attribute so wrong prop types AND excess props
	// each report on their exact attribute span in the `.astro` source.
	if is_obj && props_obj != nil && ct.store_kind(&c.store, resolved_target) == .Object &&
		ct.store_kind(&c.store, props_t) == .Object {
		ensure_object_members_resolved(c, props_t)
		ensure_object_members_resolved(c, resolved_target)

		is_fresh := .Fresh_Literal in ct.store_object_flags(&c.store, props_t)
		str_idx_t, has_str_idx := get_index_value_of_type(c, resolved_target, ct.TYPE_STRING)
		num_idx_t, has_num_idx := get_index_value_of_type(c, resolved_target, ct.TYPE_NUMBER)
		emitted := 0

		for prop_kind in props_obj.properties {
			op, is_op := prop_kind.(^ast.Object_Property)
			if !is_op || op == nil || (.Computed in op.flags) {
				continue
			}
			key_atom, key_ok := _property_key_atom(c, file_id, ast.object_property_key(op), false)
			if !key_ok || key_atom == str.ATOM_NONE {
				continue
			}
			sobj := ct.store_object(&c.store, props_t)
			if sobj == nil {
				break
			}
			sp_info, has_sp := ct.object_find_prop(sobj, key_atom)
			if !has_sp {
				continue
			}

			if tp_info, has_tp := get_property_of_type(c, resolved_target, key_atom); has_tp {
				exp_t := tp_info.type_id
				if (.Optional in tp_info.flags) && c.opts.strict_null_checks {
					exp_t, _ = ct.make_union2(&c.store, exp_t, ct.TYPE_UNDEFINED)
				}
				if !check_type_assignable_to(c, sp_info.type_id, exp_t, file_id, op.span, diag.DIAG_T_ARG_NOT_ASSIGNABLE) {
					emitted += 1
				}
			} else {
				key_str := atom_str(c, key_atom)
				if has_str_idx {
					if !check_type_assignable_to(c, sp_info.type_id, str_idx_t, file_id, op.span, diag.DIAG_T_ARG_NOT_ASSIGNABLE) {
						emitted += 1
					}
				} else if has_num_idx && _astro_is_numeric_key(key_str) {
					if !check_type_assignable_to(c, sp_info.type_id, num_idx_t, file_id, op.span, diag.DIAG_T_ARG_NOT_ASSIGNABLE) {
						emitted += 1
					}
				} else if is_fresh && !_astro_is_hyphenated_key(key_str) {
					emit_diag(
						c,
						file_id,
						op.span,
						diag.DIAG_T_EXCESS_PROPERTY,
						"excess_property",
						type_string(c, target_props),
						key_str,
						"object literal may only specify known properties",
					)
					emitted += 1
				}
			}
		}

		if emitted > 0 {
			return
		}
		// Missing required props / weak-type / spread mismatch -> report on component tag span.
		_emit_assign_mismatch(c, props_t, target_props, initial_mismatch, file_id, comp_span, diag.DIAG_T_ARG_NOT_ASSIGNABLE)
		return
	}

	// Non-object targets (Unions, Intersections, Type_Parameters): pinpoint span from initial mismatch.
	m := initial_mismatch
	err_span := comp_span if (m.has_mismatch && m.missing_prop) else ast.expr_span(props_expr)
	if is_obj && props_obj != nil && m.has_mismatch && !m.missing_prop {
		target_key := m.prop_path[0] if m.prop_path_len > 0 else m.prop_name
		if prop_span, found := _find_object_prop_span(c, file_id, props_obj, target_key); found {
			err_span = prop_span
		}
	}
	_emit_assign_mismatch(c, props_t, target_props, m, file_id, err_span, diag.DIAG_T_ARG_NOT_ASSIGNABLE)
}

@(private = "file", require_results)
_find_object_prop_span :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	obj: ^ast.Object_Expr,
	target_key: str.Atom,
) -> (sp.Span, bool) {
	if obj == nil || target_key == str.ATOM_NONE {
		return sp.SPAN_EMPTY, false
	}
	for prop_kind in obj.properties {
		op, is_op := prop_kind.(^ast.Object_Property)
		if !is_op || op == nil || (.Computed in op.flags) {
			continue
		}
		if key_atom, ok := _property_key_atom(c, file_id, ast.object_property_key(op), false); ok && key_atom == target_key {
			return op.span, true
		}
	}
	return sp.SPAN_EMPTY, false
}

@(private = "file", require_results)
_astro_is_hyphenated_key :: #force_inline proc "contextless" (name: string) -> bool {
	for i in 0 ..< len(name) {
		if name[i] == '-' {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_astro_is_numeric_key :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	for i in 0 ..< len(s) {
		if s[i] < '0' || s[i] > '9' {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_astro_has_error_diag_since :: proc "contextless" (bag: ^diag.Diag_Bag, checkpoint: int) -> bool {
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
