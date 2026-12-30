#+vet explicit-allocators
// Binding-pattern synthesis, indexed-access/constraint validation, and conditional-branch checking.
package checker

import "mimir:ast"
import "mimir:diag"
import sp "mimir:span"
import "mimir:str"
import "mimir:syntax"
import binder "mimir_check:binder"
import ct "mimir_check:types"

// =============================================================================
// Binding-Pattern Type Synthesis, TS2842 Rename Check, TS2536 Index Check & Helpers
// =============================================================================

@(private = "file", require_results)
_is_concrete_resolved_for_ia_check :: proc(c: ^Checker, tid: ct.Type_Id, depth: int = 0) -> bool {
	if depth >= 4 || tid == ct.TYPE_NONE || tid == ct.TYPE_ANY || tid == ct.TYPE_ERROR || tid == ct.TYPE_NEVER {
		return false
	}
	if _, is_pending := _find_pending_deferred_entry(c, tid); is_pending {
		return false
	}
	if could_contain_type_variables(c, tid) {
		return false
	}
	h := ct.store_header(&c.store, tid)
	if h == nil {
		return false
	}
	#partial switch h.kind {
	case .Object:
		ensure_object_members_resolved(c, tid)
		oh := ct.store_header(&c.store, tid)
		if oh == nil || (.Members_Resolved not_in oh.object_flags) || (.Members_Resolving in oh.object_flags) {
			return false
		}
		if _has_pending_heritage_dst(c, tid) {
			return false
		}
		if obj := ct.store_object(&c.store, tid); obj != nil && obj.target != ct.TYPE_NONE {
			if _, tgt_pending := _find_pending_deferred_entry(c, obj.target); tgt_pending {
				return false
			}
			if _has_pending_heritage_dst(c, obj.target) {
				return false
			}
			if th := ct.store_header(&c.store, obj.target); th != nil && ((.Members_Resolving in th.object_flags) || (.Members_Resolved not_in th.object_flags)) {
				return false
			}
		}
		return true
	case .Intersection:
		inter := ct.store_intersection(&c.store, tid)
		if inter == nil || len(inter.types) == 0 {
			return false
		}
		m_stack: [16]ct.Type_Id = ---
		m_copy, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
		defer if m_heap {
			delete(m_copy, c.heap_alloc)
		}
		if len(m_copy) != len(inter.types) {
			return false
		}
		for m in m_copy {
			if _, m_pending := _find_pending_deferred_entry(c, m); m_pending {
				return false
			}
			mk := ct.store_kind(&c.store, m)
			if mk == .Object || mk == .Intersection {
				if !_is_concrete_resolved_for_ia_check(c, m, depth + 1) {
					return false
				}
			} else if mk != .Intrinsic && mk != .Literal && mk != .Unique_Symbol && mk != .Tuple {
				return false
			} else if m == ct.TYPE_ANY || m == ct.TYPE_ERROR || m == ct.TYPE_NEVER {
				return false
			}
		}
		return true
	}
	return false
}

// Validate `obj_t[idx_t]` in type position. Returns `false` when a concrete literal/unique-symbol
// key is definitely missing on a resolved non-instantiable `.Object`/`.Intersection` (P3-B),
// signalling the caller to recover as `ct.TYPE_ERROR` instead of leaving a deferred `.Indexed_Access`.
@(private = "package", require_results)
_validate_indexed_access_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	idx_span: sp.Span,
	obj_t, idx_t: ct.Type_Id,
) -> bool {
	if c == nil || obj_t == ct.TYPE_NONE || idx_t == ct.TYPE_NONE {
		return true
	}
	if obj_t == ct.TYPE_ERROR || idx_t == ct.TYPE_ERROR ||
		idx_t == ct.TYPE_ANY ||
		obj_t == ct.TYPE_NEVER || idx_t == ct.TYPE_NEVER {
		return true
	}
	if obj_t == ct.TYPE_ANY {
		if c.diags != nil {
			// TS2538: Even when indexing `any[K]`, `K` must be a valid index type (`string | number | symbol`).
			pk := [3]ct.Type_Id{ct.TYPE_STRING, ct.TYPE_NUMBER, ct.TYPE_ES_SYMBOL}
			if prop_key_t, pk_err := ct.make_union(&c.store, pk[:]); pk_err == nil && prop_key_t != ct.TYPE_NONE {
				if !is_type_assignable_to(c, idx_t, prop_key_t) {
					emit_diag(c, file_id, idx_span, diag.DIAG_T_INVALID_INDEX, "invalid_index_access", type_string(c, obj_t), type_string(c, idx_t))
				}
			}
		}
		return true
	}
	okind := ct.store_kind(&c.store, obj_t)
	if okind == .Mapped {
		if c.diags == nil {
			return true
		}
		md := ct.store_mapped(&c.store, obj_t)
		if md == nil || md.name_type != ct.TYPE_NONE || md.constraint_type == ct.TYPE_NONE {
			return true
		}
		// `md.constraint_type` is already in `md.mapper`'s target space — do NOT double-instantiate!
		con := md.constraint_type
		if ct.store_kind(&c.store, con) == .Index {
			if idx_t := ct.store_index_type(&c.store, con); idx_t != nil && !could_contain_type_variables(c, idx_t.target) {
				con = eval_keyof_type(c, idx_t.target)
			}
		}
		if con == ct.TYPE_NONE || con == ct.TYPE_ERROR || con == ct.TYPE_ANY {
			return true
		}
		if is_type_assignable_to(c, idx_t, con) {
			return true
		}
		// If `con` is a deferred indexed access (e.g. `AB[S]` where `AB = { a: 'a'; b: 'a' }`)
		// whose base constraint is a single unit literal `'a'`, allow `L <: 'a'`!
		if ct.store_kind(&c.store, con) == .Indexed_Access {
			con_base := get_indexed_access_base_constraint(c, con)
			if (ct.store_flags(&c.store, con_base) & ct.TYPE_FLAGS_UNIT) != {} &&
				is_type_assignable_to(c, idx_t, con_base) {
				return true
			}
		}
		emit_diag(c, file_id, idx_span, diag.DIAG_T_INVALID_INDEX, "invalid_index_access", type_string(c, obj_t), type_string(c, idx_t))
		return true
	}
	if okind == .Type_Parameter || okind == .Substitution {
		if c.diags == nil {
			return true
		}
		// TS2536: In `T[K]` where `T` is a type parameter (or narrowed substitution),
		// `K` must be assignable to `keyof T` unless `T`'s base constraint is `any`/`error`/`never`,
		// `T`'s own AST constraint is still pending deferred resolution (e.g. `type Loop<T, U extends Loop<T, U>>`),
		// or `T`'s constraint object is currently mid-member-resolution (`interface T3<T extends T3<T>> { x: T["x"] }`,
		// `class C { fn: () => this["fn"] }`).
		if okind == .Type_Parameter {
			if tpd := ct.store_type_param(&c.store, obj_t); tpd != nil && tpd.constraint == ct.TYPE_NONE && _has_real_decl(tpd.decl) {
				if df := binder.get_file(c.pb, tpd.decl.file); df != nil && int(tpd.decl.node) < len(df.nodes) {
					if tp_ast, is_tp := df.nodes[tpd.decl.node].(^ast.Ts_Type_Parameter); is_tp && tp_ast != nil && tp_ast.constraint != nil {
						return true
					}
				}
			}
		}
		prev_active_cond_base := c.active_cond_base
		c.active_cond_base = nil
		base_con := get_base_constraint_type(c, obj_t)
		c.active_cond_base = prev_active_cond_base
		if base_con == ct.TYPE_ANY || base_con == ct.TYPE_ERROR || base_con == ct.TYPE_NEVER {
			return true
		}
		if base_con != ct.TYPE_NONE && ct.store_kind(&c.store, base_con) == .Object {
			if _has_pending_heritage_dst(c, base_con) {
				return true
			}
			bh := ct.store_header(&c.store, base_con)
			if bh != nil && (.Members_Resolving in bh.object_flags) {
				return true
			}
			if bobj := ct.store_object(&c.store, base_con); bobj != nil && bobj.target != ct.TYPE_NONE {
				if _has_pending_heritage_dst(c, bobj.target) {
					return true
				}
				if th := ct.store_header(&c.store, bobj.target); th != nil && (.Members_Resolving in th.object_flags) {
					return true
				}
			}
		}
		key_t := get_index_type_of(c, obj_t)
		if key_t == ct.TYPE_NONE || key_t == ct.TYPE_ERROR || key_t == ct.TYPE_ANY {
			return true
		}
		if is_type_assignable_to(c, idx_t, key_t) {
			return true
		}
		// Contravariance of `keyof`: `T <: base_con` implies `keyof base_con <: keyof T`.
		if base_con != ct.TYPE_NONE && base_con != ct.TYPE_UNKNOWN && base_con != obj_t {
			base_keys := eval_keyof_type(c, base_con)
			if base_keys != ct.TYPE_NONE && base_keys != ct.TYPE_ERROR && base_keys != ct.TYPE_NEVER &&
				is_type_assignable_to(c, idx_t, base_keys) {
				return true
			}
			if ct.store_kind(&c.store, base_con) == .Mapped {
				if bmd := ct.store_mapped(&c.store, base_con); bmd != nil && bmd.optional_mod != .Remove {
					mb := get_mapped_base_constraint(c, base_con)
					if mb == ct.TYPE_ANY || mb == ct.TYPE_NEVER {
						return true
					}
					if mb != ct.TYPE_NONE && mb != ct.TYPE_ERROR && mb != ct.TYPE_UNKNOWN && mb != base_con {
						mb_keys := eval_keyof_type(c, mb)
						if mb_keys != ct.TYPE_NONE && mb_keys != ct.TYPE_ERROR && mb_keys != ct.TYPE_NEVER &&
							is_type_assignable_to(c, idx_t, mb_keys) {
							return true
						}
					}
				}
			}
		}
		// Key-remapped homomorphic mapped types (`keyof { [P in keyof T as Filter ? P : never]: V } <: keyof T`).
		if _is_remapped_key_subset(c, idx_t, key_t, 0) {
			return true
		}
		// Active conditional-branch narrowing on non-type-param check types (e.g.
		// `` `${SC}.${T}` extends TB ? DB[`${SC}.${T}`] : never `` or
		// `MethodNameAll extends keyof S ? S[MethodNameAll] : S`).
		if c.cond_flow_active_len > 0 && !c.cond_flow_contravariant &&
			_cond_flow_narrows_index_to_keyof(c, idx_t, key_t) {
			return true
		}
		emit_diag(c, file_id, idx_span, diag.DIAG_T_INVALID_INDEX, "invalid_index_access", type_string(c, obj_t), type_string(c, idx_t))
		return true
	}
	if okind == .Object || okind == .Intersection {
		// P3-B: Validate concrete literal / unique-symbol keys on resolved non-instantiable
		// `.Object` / `.Intersection` (e.g. `Window['__MISSING__']`, `(typeof window)['__MISSING__']`).
		ik := ct.store_kind(&c.store, idx_t)
		prop_atom := str.ATOM_NONE
		idx_key_t := ct.TYPE_NONE
		key_display := ""
		if ik == .Literal {
			if lit := ct.store_literal(&c.store, idx_t); lit != nil {
				if lit.kind == .String {
					prop_atom = lit.str_atom
					idx_key_t = ct.TYPE_STRING
					key_display = atom_str(c, lit.str_atom)
				} else if lit.kind == .Number {
					prop_atom = _canonical_numeric_prop_atom(c, lit.num_val, lit.raw_text)
					idx_key_t = ct.TYPE_NUMBER
					key_display = lit.raw_text
				}
			}
		} else if ik == .Unique_Symbol {
			prop_atom = _unique_symbol_key_atom(c, idx_t)
			idx_key_t = ct.TYPE_ES_SYMBOL
			key_display = type_string(c, idx_t)
		}
		if prop_atom != str.ATOM_NONE && c.unpopulated_inst_shells == 0 &&
			_is_concrete_resolved_for_ia_check(c, obj_t) {
			if _, has_prop := get_property_of_type(c, obj_t, prop_atom); has_prop {
				return true
			}
			if _, has_idx := get_index_value_of_type(c, obj_t, idx_t); has_idx {
				return true
			}
			if idx_key_t != ct.TYPE_NONE {
				if _, has_idx := get_index_value_of_type(c, obj_t, idx_key_t); has_idx {
					return true
				}
				if idx_key_t == ct.TYPE_NUMBER {
					if _, has_str_idx := get_index_value_of_type(c, obj_t, ct.TYPE_STRING); has_str_idx {
						return true
					}
				}
			}
			if c.diags != nil {
				emit_diag(c, file_id, idx_span, diag.DIAG_T_PROPERTY_NOT_EXIST, "property_not_exist", type_string(c, obj_t), key_display)
			}
			return false
		}
	}
	if okind == .Object {
		if c.diags == nil {
			return true
		}
		// Validate generic index `T3[K]` against materialized mapped-type objects (`mappedTypeErrors2.ts`).
		oh := ct.store_header(&c.store, obj_t)
		if oh == nil || (.Members_Resolved not_in oh.object_flags) || could_contain_type_variables(c, obj_t) {
			return true
		}
		obj := ct.store_object(&c.store, obj_t)
		is_mapped_obj := false
		if obj != nil && _has_real_decl(obj.decl) {
			if df := binder.get_file(c.pb, obj.decl.file); df != nil && int(obj.decl.node) < len(df.nodes) {
				_, is_mapped_obj = df.nodes[obj.decl.node].(^ast.Ts_Mapped_Type)
			}
		}
		if !is_mapped_obj || (ct.store_flags(&c.store, idx_t) & ct.TYPE_FLAGS_INSTANTIABLE) == {} {
			return true
		}
		key_t := eval_keyof_type(c, obj_t)
		if key_t == ct.TYPE_NONE || key_t == ct.TYPE_ERROR || key_t == ct.TYPE_ANY {
			return true
		}
		if is_type_assignable_to(c, idx_t, key_t) {
			return true
		}
		emit_diag(c, file_id, idx_span, diag.DIAG_T_INVALID_INDEX, "invalid_index_access", type_string(c, obj_t), type_string(c, idx_t))
	}
	return true
}

// Check if `name_type` of a key-remapped mapped type (`[P in C as N]`) only produces
// `never` or types assignable to `P` (a key filter like `Cond ? P : never`).
@(private = "package", require_results)
_mapped_name_type_is_subset_of_param :: proc(
	c: ^Checker,
	name_t: ct.Type_Id,
	param_t: ct.Type_Id,
	depth: int,
) -> bool {
	if c == nil || c.oom || c.file_aborted || c.store.budget_exceeded {
		return false
	}
	if depth >= 6 || name_t == ct.TYPE_NONE || name_t == ct.TYPE_NEVER {
		return true
	}
	if name_t == param_t {
		return true
	}
	#partial switch ct.store_kind(&c.store, name_t) {
	case .Substitution:
		if sub := ct.store_substitution(&c.store, name_t); sub != nil {
			return _mapped_name_type_is_subset_of_param(c, sub.base_type, param_t, depth + 1)
		}
	case .Conditional:
		t_br := get_conditional_true_type(c, name_t)
		f_br := get_conditional_false_type(c, name_t)
		return _mapped_name_type_is_subset_of_param(c, t_br, param_t, depth + 1) &&
			_mapped_name_type_is_subset_of_param(c, f_br, param_t, depth + 1)
	case .Union:
		if u := ct.store_union(&c.store, name_t); u != nil && len(u.types) > 0 {
			if len(u.types) > 256 {
				return false
			}
			for m in u.types {
				if c.oom || c.file_aborted || c.store.budget_exceeded {
					return false
				}
				if !_mapped_name_type_is_subset_of_param(c, m, param_t, depth + 1) {
					return false
				}
			}
			return true
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, name_t); inter != nil && len(inter.types) > 0 {
			for m in inter.types {
				if _mapped_name_type_is_subset_of_param(c, m, param_t, depth + 1) {
					return true
				}
			}
		}
	}
	return false
}

// Check if `idx_t` is derived from a key-filtered mapped type over `key_t` (e.g.
// `K in keyof OmitSymbolKeys<T>` or `keyof { [P in keyof T as Cond ? P : never]: V }`).
@(private = "file", require_results)
_is_remapped_key_subset :: proc(
	c: ^Checker,
	idx_t: ct.Type_Id,
	key_t: ct.Type_Id,
	depth: int,
) -> bool {
	if c == nil || c.oom || c.file_aborted || c.store.budget_exceeded || depth >= 4 || idx_t == ct.TYPE_NONE || idx_t == ct.TYPE_ERROR {
		return false
	}
	if is_type_assignable_to(c, idx_t, key_t) {
		return true
	}
	#partial switch ct.store_kind(&c.store, idx_t) {
	case .Type_Parameter:
		if con := get_type_param_constraint(c, idx_t); con != ct.TYPE_NONE && con != idx_t {
			return _is_remapped_key_subset(c, con, key_t, depth + 1)
		}
	case .Substitution:
		if sub := ct.store_substitution(&c.store, idx_t); sub != nil {
			if sub.constraint != ct.TYPE_NONE && sub.constraint != idx_t &&
				_is_remapped_key_subset(c, sub.constraint, key_t, depth + 1) {
				return true
			}
			return _is_remapped_key_subset(c, sub.base_type, key_t, depth + 1)
		}
	case .Index:
		if it := ct.store_index_type(&c.store, idx_t); it != nil && ct.store_kind(&c.store, it.target) == .Mapped {
			if md := ct.store_mapped(&c.store, it.target); md != nil && md.name_type != ct.TYPE_NONE {
				con := md.constraint_type
				name_t := md.name_type
				param_t := md.type_param
				if md.mapper != ct.MAPPER_ID_NONE {
					name_t = instantiate_type(c, name_t, md.mapper)
				}
				if _mapped_name_type_is_subset_of_param(c, name_t, param_t, 0) {
					return _is_remapped_key_subset(c, con, key_t, depth + 1)
				}
			}
		}
	case .Union:
		if u := ct.store_union(&c.store, idx_t); u != nil && len(u.types) > 0 {
			if len(u.types) > 256 {
				return false
			}
			for m in u.types {
				if c.oom || c.file_aborted || c.store.budget_exceeded {
					return false
				}
				if !_is_remapped_key_subset(c, m, key_t, depth + 1) {
					return false
				}
			}
			return true
		}
	}
	return false
}

// Check if an active conditional true-branch condition (`Check extends Extends`) narrows `idx_t`
// to a type assignable to `key_t` (handles non-type-parameter `Check` such as template literals
// or string literals like `` `${SC}.${T}` extends TB `` or `MethodNameAll extends keyof S`).
@(private = "file", require_results)
_cond_flow_narrows_index_to_keyof :: proc(
	c: ^Checker,
	idx_t: ct.Type_Id,
	key_t: ct.Type_Id,
) -> bool {
	limit := min(c.cond_flow_active_len, len(c.cond_flow_substs))
	base_idx := _get_actual_type_variable(c, idx_t)
	for i in 0 ..< limit {
		entry := &c.cond_flow_substs[i]
		if !entry.check_done {
			saved_active := c.cond_flow_active_len
			saved_contra := c.cond_flow_contravariant
			saved_diags := c.diags
			c.cond_flow_active_len = i
			c.cond_flow_contravariant = false
			c.diags = nil
			chk_t := get_type_from_type_node(c, entry.file_id, entry.check_node)
			c.diags = saved_diags
			c.cond_flow_active_len = saved_active
			c.cond_flow_contravariant = saved_contra
			entry = &c.cond_flow_substs[i]
			entry.check_type = _get_actual_type_variable(c, chk_t)
			entry.check_done = true
		}
		if entry.check_type != base_idx && entry.check_type != idx_t &&
			!is_type_identical_to(c, base_idx, entry.check_type) {
			continue
		}
		if !entry.extends_done {
			saved_active := c.cond_flow_active_len
			saved_contra := c.cond_flow_contravariant
			saved_diags := c.diags
			c.cond_flow_active_len = i
			c.cond_flow_contravariant = false
			c.diags = nil
			ext_t := get_type_from_type_node(c, entry.file_id, entry.extends_node)
			c.diags = saved_diags
			c.cond_flow_active_len = saved_active
			c.cond_flow_contravariant = saved_contra
			entry = &c.cond_flow_substs[i]
			entry.extends_type = ext_t
			entry.extends_done = true
		}
		ext_t := entry.extends_type
		if ext_t != ct.TYPE_NONE && ext_t != ct.TYPE_ERROR && ext_t != ct.TYPE_ANY &&
			is_type_assignable_to(c, ext_t, key_t) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_ts_type_contains_prop_idx_name :: proc(
	c: ^Checker,
	idx_t: ct.Type_Id,
	target_atom: str.Atom,
	depth: int = 0,
) -> bool {
	if depth >= 4 || idx_t == ct.TYPE_NONE || target_atom == str.ATOM_NONE {
		return false
	}
	if lit := ct.store_literal(&c.store, idx_t); lit != nil {
		if lit.kind == .String {
			return lit.str_atom == target_atom
		}
		if lit.kind == .Number {
			return intern_str(c, lit.raw_text) == target_atom
		}
		return false
	}
	#partial switch ct.store_kind(&c.store, idx_t) {
	case .Union:
		if u := ct.store_union(&c.store, idx_t); u != nil {
			for m in u.types {
				if _ts_type_contains_prop_idx_name(c, m, target_atom, depth + 1) {
					return true
				}
			}
		}
	case .Type_Parameter:
		if con := get_type_param_constraint(c, idx_t); con != ct.TYPE_NONE && con != idx_t {
			return _ts_type_contains_prop_idx_name(c, con, target_atom, depth + 1)
		}
	}
	return false
}

@(private = "file", require_results)
_extract_owner_member_ann :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	f: ^binder.File_Bind_Result,
	owner_body_id: syntax.Node_Id,
	prop_atom: str.Atom,
) -> ast.Ts_Type {
	if owner_body_id == syntax.NODE_ID_NONE || int(owner_body_id) >= len(f.nodes) {
		return nil
	}
	#partial switch b in f.nodes[owner_body_id] {
	case ^ast.Ts_Type_Literal:
		if b == nil {
			return nil
		}
		for mem_sig in b.members {
			if ps, ok := mem_sig.(^ast.Ts_Property_Signature); ok && ps != nil {
				ka, kok := _property_key_atom(c, file_id, ast.ts_property_signature_key(ps), ps.computed)
				if kok && ka == prop_atom {
					return ps.type_annotation
				}
			}
		}
	case ^ast.Ts_Interface_Body:
		if b == nil {
			return nil
		}
		for mem_sig in b.body {
			if ps, ok := mem_sig.(^ast.Ts_Property_Signature); ok && ps != nil {
				ka, kok := _property_key_atom(c, file_id, ast.ts_property_signature_key(ps), ps.computed)
				if kok && ka == prop_atom {
					return ps.type_annotation
				}
			}
		}
	case ^ast.Class_Body:
		if b == nil {
			return nil
		}
		for el in b.body {
			if pd, ok := el.(^ast.Property_Definition); ok && pd != nil && (.Static not_in pd.flags) {
				ka, kok := _property_key_atom(c, file_id, pd.key, .Computed in pd.flags)
				if kok && ka == prop_atom {
					return pd.type_annotation
				}
			}
		}
	}
	return nil
}

@(private = "file", require_results)
_ast_indexed_access_targets_same_owner :: proc(
	n: ^ast.Ts_Indexed_Access_Type,
	owner_name: string,
	allow_this: bool,
) -> bool {
	if n == nil {
		return false
	}
	cur := n.object_type
	for _ in 0 ..< 8 {
		if p, ok := cur.(^ast.Ts_Parenthesized_Type); ok && p != nil {
			cur = p.type_annotation
			continue
		}
		break
	}
	#partial switch o in cur {
	case ^ast.Ts_This_Type:
		return allow_this
	case ^ast.Ts_Type_Reference:
		if o != nil && owner_name != "" {
			if ident, ok := ast.ts_type_ref_name(o).(^ast.Ident_Ref); ok && ident != nil {
				return ident.name == owner_name
			}
		}
	}
	return false
}

@(private = "file", require_results)
_ast_type_reaches_prop_cycle :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	f: ^binder.File_Bind_Result,
	owner_body_id: syntax.Node_Id,
	owner_name: string,
	allow_this: bool,
	tn: ast.Ts_Type,
	target_prop: str.Atom,
	visited: ^[16]str.Atom,
	v_len: ^int,
	depth: int,
) -> bool {
	if tn == nil || depth >= 16 {
		return false
	}
	#partial switch t in tn {
	case ^ast.Ts_Parenthesized_Type:
		if t != nil {
			return _ast_type_reaches_prop_cycle(c, file_id, f, owner_body_id, owner_name, allow_this, t.type_annotation, target_prop, visited, v_len, depth + 1)
		}
	case ^ast.Ts_Union_Type:
		if t != nil {
			for sub in t.types {
				if _ast_type_reaches_prop_cycle(c, file_id, f, owner_body_id, owner_name, allow_this, sub, target_prop, visited, v_len, depth + 1) {
					return true
				}
			}
		}
	case ^ast.Ts_Intersection_Type:
		if t != nil {
			for sub in t.types {
				if _ast_type_reaches_prop_cycle(c, file_id, f, owner_body_id, owner_name, allow_this, sub, target_prop, visited, v_len, depth + 1) {
					return true
				}
			}
		}
	case ^ast.Ts_Indexed_Access_Type:
		if t == nil || !_ast_indexed_access_targets_same_owner(t, owner_name, allow_this) {
			return false
		}
		// Extract literal property key from `t.index_type` (unwrapping parens).
		idx_node := t.index_type
		for _ in 0 ..< 8 {
			if p, ok := idx_node.(^ast.Ts_Parenthesized_Type); ok && p != nil {
				idx_node = p.type_annotation
				continue
			}
			break
		}
		lit_node, is_lit := idx_node.(^ast.Ts_Literal_Type)
		if !is_lit || lit_node == nil {
			return false
		}
		next_atom := str.ATOM_NONE
		#partial switch lv in lit_node.literal {
		case ^ast.String_Literal:
			if lv != nil {
				next_atom = intern_str(c, string(lv.value))
			}
		case ^ast.Numeric_Literal:
			if lv != nil {
				next_atom = intern_str(c, lv.raw)
			}
		}
		if next_atom == str.ATOM_NONE {
			return false
		}
		if next_atom == target_prop {
			return true
		}
		for i in 0 ..< v_len^ {
			if visited[i] == next_atom {
				return false
			}
		}
		if v_len^ >= len(visited) {
			return false
		}
		visited[v_len^] = next_atom
		v_len^ += 1
		next_ann := _extract_owner_member_ann(c, file_id, f, owner_body_id, next_atom)
		return _ast_type_reaches_prop_cycle(c, file_id, f, owner_body_id, owner_name, allow_this, next_ann, target_prop, visited, v_len, depth + 1)
	}
	return false
}

// Detect direct & indirect circular property indexed access (`type T1 = { x: T1["x"] }`,
// `type T2<K extends "x"|"y"> = { x: T2<K>[K]; y: number }`, `interface T4<T extends T4<T>> { x: T4<T>["x"] }`,
// `class C1 { x: C1["x"] }`, `class C2 { x: this["y"]; y: this["z"]; z: this["x"] }`),
// strictly guarded so normal recursive interfaces/aliases (`interface Node { next?: Node }`,
// `type Json = string | Json[]`, `interface T3<T extends T3<T>> { x: T["x"] }`) never false-positive.
@(private = "package")
_check_circular_indexed_access :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	n: ^ast.Ts_Indexed_Access_Type,
	obj_t, idx_t: ct.Type_Id,
) {
	if c == nil || c.diags == nil || n == nil || obj_t == ct.TYPE_NONE || idx_t == ct.TYPE_NONE {
		return
	}
	// Fast O(1) pre-filter: only `this[...]` or `TypeRef[...]` can target an enclosing owner.
	#partial switch _ in n.object_type {
	case ^ast.Ts_This_Type, ^ast.Ts_Type_Reference, ^ast.Ts_Parenthesized_Type:
	case:
		return
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || int(n.id) >= len(f.parents) {
		return
	}

	// Walk directly enclosing structural combinators up to a property declaration.
	// Stop immediately on functions, arrays, tuples, type references, or nested object literals.
	cur_id := f.parents[n.id]
	prop_atom := str.ATOM_NONE
	owner_body_id := syntax.NODE_ID_NONE
	prop_span := n.span
	for _ in 0 ..< 16 {
		if cur_id == syntax.NODE_ID_NONE || int(cur_id) >= len(f.nodes) {
			return
		}
		#partial switch pn in f.nodes[cur_id] {
		case ^ast.Ts_Parenthesized_Type, ^ast.Ts_Union_Type, ^ast.Ts_Intersection_Type, ^ast.Ts_Indexed_Access_Type:
			cur_id = f.parents[cur_id]
			continue
		case ^ast.Ts_Property_Signature:
			if pn == nil {
				return
			}
			ka, kok := _property_key_atom(c, file_id, ast.ts_property_signature_key(pn), pn.computed)
			if !kok {
				return
			}
			prop_atom = ka
			prop_span = pn.span
			owner_body_id = f.parents[cur_id]
		case ^ast.Property_Definition:
			if pn == nil || (.Static in pn.flags) {
				return
			}
			ka, kok := _property_key_atom(c, file_id, pn.key, .Computed in pn.flags)
			if !kok {
				return
			}
			prop_atom = ka
			prop_span = pn.span
			owner_body_id = f.parents[cur_id]
		case:
			return
		}
		break
	}
	if prop_atom == str.ATOM_NONE || owner_body_id == syntax.NODE_ID_NONE || int(owner_body_id) >= len(f.nodes) {
		return
	}

	// Identify the enclosing owner symbol/name and whether `this` refers to it.
	owner_sym := binder.SYMBOL_ID_NONE
	owner_name := ""
	allow_this := false
	#partial switch ob in f.nodes[owner_body_id] {
	case ^ast.Ts_Type_Literal:
		if ob == nil {
			return
		}
		p_id := f.parents[owner_body_id]
		for _ in 0 ..< 4 {
			if p_id == syntax.NODE_ID_NONE || int(p_id) >= len(f.nodes) {
				break
			}
			if par, is_p := f.nodes[p_id].(^ast.Ts_Parenthesized_Type); is_p && par != nil {
				p_id = f.parents[p_id]
				continue
			}
			if ta, is_ta := f.nodes[p_id].(^ast.Ts_Type_Alias_Declaration); is_ta && ta != nil && ta.name != nil {
				owner_sym = _node_symbol(c, file_id, ta.id)
				owner_name = ta.name.name
			}
			break
		}
	case ^ast.Ts_Interface_Body:
		p_id := f.parents[owner_body_id]
		if p_id != syntax.NODE_ID_NONE && int(p_id) < len(f.nodes) {
			if iface, ok := f.nodes[p_id].(^ast.Ts_Interface_Declaration); ok && iface != nil && iface.name != nil {
				owner_sym = _node_symbol(c, file_id, iface.id)
				owner_name = iface.name.name
				allow_this = true
			}
		}
	case ^ast.Class_Body:
		p_id := f.parents[owner_body_id]
		if p_id != syntax.NODE_ID_NONE && int(p_id) < len(f.nodes) {
			if cls, ok := f.nodes[p_id].(^ast.Class_Node); ok && cls != nil {
				owner_sym = _node_symbol(c, file_id, cls.id)
				if cls.name != nil {
					owner_name = cls.name.name
				}
				allow_this = true
			}
		}
	case:
		return
	}

	// Confirm `obj_t` (or the AST object reference) targets this exact enclosing owner (NOT an arbitrary type param `T`).
	same_owner := false
	if ct.store_kind(&c.store, obj_t) == .Type_Parameter {
		if tpd := ct.store_type_param(&c.store, obj_t); tpd != nil && tpd.is_this_type && allow_this && c.cur_this_type == obj_t {
			same_owner = true
		}
	} else {
		o_target := obj_t
		if oh := ct.store_header(&c.store, obj_t); oh != nil && oh.kind == .Object && (.Reference in oh.object_flags) {
			if oobj := ct.store_object(&c.store, obj_t); oobj != nil && oobj.target != ct.TYPE_NONE {
				o_target = oobj.target
			}
		}
		if oh := ct.store_header(&c.store, o_target); oh != nil && oh.kind == .Object {
			if owner_sym != binder.SYMBOL_ID_NONE && oh.symbol == owner_sym {
				same_owner = true
			} else if oobj := ct.store_object(&c.store, o_target); oobj != nil && oobj.decl.file == file_id && oobj.decl.node == owner_body_id {
				same_owner = true
			}
		}
		if !same_owner && owner_name != "" && _ast_indexed_access_targets_same_owner(n, owner_name, false) {
			// Handles recursive generic type alias shells (`type T2<K> = { x: T2<K>[K] }`).
			same_owner = true
		}
	}
	if !same_owner {
		return
	}

	// 1. Direct self-cycle: `idx_t` (or its constraint/union members) contains `prop_atom` (e.g. `T1["x"]`, `T2<K>[K]`).
	if _ts_type_contains_prop_idx_name(c, idx_t, prop_atom) {
		if !_has_diag_at_span(c, file_id, prop_span) {
			emit_diag(c, file_id, prop_span, diag.DIAG_T_CIRCULAR_TYPE, "circular_indexed_access", "", atom_str(c, prop_atom))
		}
		return
	}

	// 2. Indirect member cycle within the same owner (`x: this["y"]; y: this["z"]; z: this["x"]`).
	visited: [16]str.Atom = ---
	v_len := 0
	if _ast_type_reaches_prop_cycle(c, file_id, f, owner_body_id, owner_name, allow_this, n, prop_atom, &visited, &v_len, 0) {
		if !_has_diag_at_span(c, file_id, prop_span) {
			emit_diag(c, file_id, prop_span, diag.DIAG_T_CIRCULAR_TYPE, "circular_indexed_access", "", atom_str(c, prop_atom))
		}
	}
}

// Synthesize the structural type of an unannotated destructuring parameter pattern
// (`Array_Pattern` -> tuple `[any, ...]`, `Object_Pattern` -> `{ prop: ... }`, merging optional
// default initializers with any parameter-level `init_type`). Matches `tsgo` `getTypeFromBindingPattern`.
@(private = "package", require_results)
get_type_from_binding_pattern :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	pat: ast.Binding_Pattern,
	init_type: ct.Type_Id = ct.TYPE_NONE,
	depth: int = 0,
) -> ct.Type_Id {
	if c == nil || pat == nil || depth >= 16 {
		return ct.TYPE_ANY
	}
	#partial switch p in pat {
	case ^ast.Binding_Ident:
		return init_type if init_type != ct.TYPE_NONE else ct.TYPE_ANY

	case ^ast.Assignment_Pattern:
		if p == nil {
			return ct.TYPE_ANY
		}
		def_t := widen_fresh_type(c, check_expr(c, file_id, p.right)) if p.right != nil else ct.TYPE_NONE
		return get_type_from_binding_pattern(c, file_id, p.left, def_t, depth + 1)

	case ^ast.Array_Pattern:
		if p == nil {
			return ct.TYPE_ANY
		}
		init_is_tup := init_type != ct.TYPE_NONE && ct.store_kind(&c.store, init_type) == .Tuple
		init_is_arr := false
		init_arr_el := ct.TYPE_NONE
		if init_type != ct.TYPE_NONE && !init_is_tup {
			if arr_el, _, is_arr := get_array_element_type(c, init_type); is_arr {
				init_is_arr = true
				if arr_el != ct.TYPE_NONE && arr_el != ct.TYPE_NEVER {
					init_arr_el = arr_el
				}
			} else {
				// Non-array/non-tuple iterable initializer (e.g. `function fun([a, b] = new FooIterator)`):
				// preserve `init_type` directly instead of narrowing it to `[any, any]`!
				return init_type
			}
		}
		total := len(p.elements) + (1 if p.rest != nil else 0)
		if total == 0 {
			if init_type != ct.TYPE_NONE && (!init_is_arr || init_arr_el != ct.TYPE_NONE) {
				return init_type
			}
			empty, _ := ct.make_tuple_type(&c.store, nil, nil, nil, false)
			return empty
		}
		elems, e1 := make([]ct.Type_Id, total, c.heap_alloc)
		flags, e2 := make([]ct.Tuple_Elem_Flags, total, c.heap_alloc)
		if e1 != nil || e2 != nil {
			delete(elems, c.heap_alloc)
			delete(flags, c.heap_alloc)
			return ct.TYPE_ANY
		}
		defer {
			delete(elems, c.heap_alloc)
			delete(flags, c.heap_alloc)
		}

		// Determine if elements from index `i` onward are all optional (only trailing defaults are optional).
		last_req := -1
		for el, i in p.elements {
			if bp, ok := el.(ast.Binding_Pattern); ok && bp != nil {
				if _, is_ap := bp.(^ast.Assignment_Pattern); is_ap {
					continue
				}
			}
			last_req = i
		}
		for el, i in p.elements {
			init_el_t := init_arr_el
			if init_is_tup {
				if tup := ct.store_tuple(&c.store, init_type); tup != nil {
					if tup_el, _, ok := _tuple_elem_type_at_index(c, tup, i); ok && tup_el != ct.TYPE_NONE && tup_el != ct.TYPE_NEVER {
						init_el_t = tup_el
					}
				}
			}
			et := init_el_t if init_el_t != ct.TYPE_NONE else ct.TYPE_ANY
			ef := ct.Tuple_Elem_Flags{.Required}
			if bp, ok := el.(ast.Binding_Pattern); ok && bp != nil {
				if ap, is_ap := bp.(^ast.Assignment_Pattern); is_ap && ap != nil {
					def_t := widen_fresh_type(c, check_expr(c, file_id, ap.right)) if ap.right != nil else ct.TYPE_NONE
					et = get_type_from_binding_pattern(c, file_id, ap.left, def_t, depth + 1)
					if init_el_t != ct.TYPE_NONE && init_el_t != et {
						et, _ = ct.make_union2(&c.store, et, init_el_t)
					}
					if i > last_req && p.rest == nil {
						ef = {.Optional}
					}
				} else {
					et = get_type_from_binding_pattern(c, file_id, bp, init_el_t, depth + 1)
				}
			}
			elems[i] = et
			flags[i] = ef
		}
		if p.rest != nil {
			rest_t := init_arr_el if init_arr_el != ct.TYPE_NONE else ct.TYPE_ANY
			if p.rest.argument != nil {
				#partial switch _ in p.rest.argument {
				case ^ast.Array_Pattern, ^ast.Object_Pattern:
					sub := get_type_from_binding_pattern(c, file_id, p.rest.argument, ct.TYPE_NONE, depth + 1)
					if arr_el, _, is_arr := get_array_element_type(c, sub); is_arr {
						rest_t = arr_el
					} else if ct.store_kind(&c.store, sub) == .Tuple {
						// Variadic spread of nested tuple pattern (`...[[a, b]]` -> `[...[any, any]]`).
						elems[len(p.elements)] = sub
						flags[len(p.elements)] = {.Variadic}
						return eval_tuple_type(c, elems, flags, nil, false)
					}
				}
			}
			elems[len(p.elements)] = rest_t
			flags[len(p.elements)] = {.Rest}
		}
		tup, _ := ct.make_tuple_type(&c.store, elems, flags, nil, false)
		return tup

	case ^ast.Object_Pattern:
		if p == nil {
			return ct.TYPE_ANY
		}
		obj_id, o_err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
		if o_err != nil {
			return ct.TYPE_ANY
		}
		mb_mark := member_builder_push(c, obj_id)
		defer member_builder_pop(c, mb_mark)

		for &prop in p.properties {
			key_atom, key_ok := _property_key_atom(c, file_id, ast.binding_property_key(&prop), prop.computed)
			if !key_ok {
				continue
			}
			init_prop_t := ct.TYPE_NONE
			init_has_prop := false
			if init_type != ct.TYPE_NONE {
				if ip, ok := get_property_of_type(c, init_type, key_atom); ok {
					init_prop_t = ip.type_id
					init_has_prop = true
				}
			}
			pflags: ct.Prop_Flags
			if _is_numeric_property_key(c, ast.binding_property_key(&prop), prop.computed, ct.TYPE_NONE) {
				pflags += {.Numeric_Key}
			}
			val_t := ct.TYPE_ANY
			if ap, is_ap := prop.value.(^ast.Assignment_Pattern); is_ap && ap != nil {
				def_t := widen_fresh_type(c, check_expr(c, file_id, ap.right)) if ap.right != nil else ct.TYPE_NONE
				val_t = get_type_from_binding_pattern(c, file_id, ap.left, def_t, depth + 1)
				if init_has_prop && init_prop_t != ct.TYPE_NONE && init_prop_t != val_t {
					val_t, _ = ct.make_union2(&c.store, val_t, init_prop_t)
				}
				pflags += {.Optional}
			} else {
				val_t = get_type_from_binding_pattern(c, file_id, prop.value, init_prop_t, depth + 1)
			}
			member_builder_add_prop(c, mb_mark, ct.Prop_Info{
				name    = key_atom,
				type_id = val_t,
				flags   = pflags,
			})
		}
		// Include any extra properties present on `init_type` not named in the destructuring pattern.
		if init_type != ct.TYPE_NONE && ct.store_kind(&c.store, init_type) == .Object {
			ensure_object_members_resolved(c, init_type)
			if iobj := ct.store_object(&c.store, init_type); iobj != nil {
				iprops := ct.object_props(&c.store, iobj)
				for i in 0 ..< len(iprops) {
					ip := ct.object_props(&c.store, ct.store_object(&c.store, init_type))[i]
					if _, exists := member_builder_find_prop(c, mb_mark, ip.name); !exists {
						member_builder_add_prop(c, mb_mark, ip)
					}
				}
			}
		}
		member_builder_freeze(c, obj_id, mb_mark)
		return obj_id
	}
	return ct.TYPE_ANY
}

_Sig_Binding_Ref_Walk_State :: struct {
	name:  string,
	found: bool,
}

@(private = "file")
_sig_binding_ref_enter_node :: proc(ctx: ^ast.Walk_Ctx, node: ast.Ast_Node) -> ast.Walk_Control {
	st := (^_Sig_Binding_Ref_Walk_State)(ctx.user_data)
	if st.found {
		return .Stop
	}
	#partial switch n in node {
	case ^ast.Ts_Type_Query:
		if n != nil {
			#partial switch q in n.expr_name {
			case ^ast.Ident_Ref:
				if q != nil && q.name == st.name {
					st.found = true
					return .Stop
				}
			case ^ast.Ts_Qualified_Name:
				cur := q
				for cur != nil {
					#partial switch l in cur.left {
					case ^ast.Ident_Ref:
						if l != nil && l.name == st.name {
							st.found = true
							return .Stop
						}
						cur = nil
					case ^ast.Ts_Qualified_Name:
						cur = l
					case:
						cur = nil
					}
				}
			}
		}
	}
	return .Continue
}

@(private = "file", require_results)
_sig_references_binding_name :: proc(
	c: ^Checker,
	formal_params: ^ast.Formal_Parameters,
	return_type_ann: ast.Ts_Type,
	name: string,
) -> bool {
	if c == nil || len(name) == 0 {
		return false
	}
	state := _Sig_Binding_Ref_Walk_State{
		name = name,
	}
	wctx := &c.scratch_walk_ctx
	wctx.user_data = &state
	v := ast.Visitor{enter_node = _sig_binding_ref_enter_node}
	if formal_params != nil {
		for &p in formal_params.items {
			if p.type_annotation != nil {
				clear(&wctx.inline_ancestors)
				clear(&wctx.overflow_ancestors)
				wctx.depth = 0
				wctx.call_depth = 0
				wctx.stopped = false
				ast.walk_ts_type(p.type_annotation, &v, wctx)
				if state.found {
					return true
				}
			}
		}
		if formal_params.rest != nil && formal_params.rest.type_annotation != nil {
			clear(&wctx.inline_ancestors)
			clear(&wctx.overflow_ancestors)
			wctx.depth = 0
			wctx.call_depth = 0
			wctx.stopped = false
			ast.walk_ts_type(formal_params.rest.type_annotation, &v, wctx)
			if state.found {
				return true
			}
		}
	}
	if return_type_ann != nil {
		clear(&wctx.inline_ancestors)
		clear(&wctx.overflow_ancestors)
		wctx.depth = 0
		wctx.call_depth = 0
		wctx.stopped = false
		ast.walk_ts_type(return_type_ann, &v, wctx)
		if state.found {
			return true
		}
	}
	return false
}

// Emit TS2842 (`unused_binding_rename`) for `{ a: b }` inside body-less signatures
// (`Ts_Function_Type`, `Ts_Constructor_Type`, `Ts_Call_Signature`, `Ts_Construct_Signature`,
// `Ts_Method_Signature`, ambient/abstract/overload declarations with `body == nil`) where `b`
// is an unused binding rename rather than a type annotation.
@(private = "package")
_check_bodyless_sig_binding_pattern_renames :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	formal_params: ^ast.Formal_Parameters,
	return_type_ann: ast.Ts_Type,
) {
	if c == nil || c.diags == nil || formal_params == nil || _should_suppress_diags_for_file(c, file_id) || _is_js_file_id(c, file_id) {
		return
	}
	for &p in formal_params.items {
		if p.pattern == nil {
			continue
		}
		if _, is_bi := p.pattern.(^ast.Binding_Ident); is_bi {
			continue
		}
		_check_type_sig_binding_pattern_renames(c, file_id, p.pattern, formal_params, return_type_ann)
	}
	if formal_params.rest != nil && formal_params.rest.rest != nil && formal_params.rest.rest.argument != nil {
		arg := formal_params.rest.rest.argument
		if _, is_bi := arg.(^ast.Binding_Ident); !is_bi {
			_check_type_sig_binding_pattern_renames(c, file_id, arg, formal_params, return_type_ann)
		}
	}
}

@(private = "file")
_check_type_sig_binding_pattern_renames :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	pat: ast.Binding_Pattern,
	formal_params: ^ast.Formal_Parameters,
	return_type_ann: ast.Ts_Type,
	depth: int = 0,
) {
	if c == nil || c.diags == nil || pat == nil || depth >= 16 {
		return
	}
	#partial switch p in pat {
	case ^ast.Assignment_Pattern:
		if p != nil {
			_check_type_sig_binding_pattern_renames(c, file_id, p.left, formal_params, return_type_ann, depth + 1)
		}
	case ^ast.Array_Pattern:
		if p != nil {
			for el in p.elements {
				if bp, ok := el.(ast.Binding_Pattern); ok && bp != nil {
					_check_type_sig_binding_pattern_renames(c, file_id, bp, formal_params, return_type_ann, depth + 1)
				}
			}
			if p.rest != nil && p.rest.argument != nil {
				_check_type_sig_binding_pattern_renames(c, file_id, p.rest.argument, formal_params, return_type_ann, depth + 1)
			}
		}
	case ^ast.Object_Pattern:
		if p != nil {
			for &prop in p.properties {
				if !prop.shorthand {
					target := prop.value
					if ap, is_ap := target.(^ast.Assignment_Pattern); is_ap && ap != nil {
						target = ap.left
					}
					if bi, is_bi := target.(^ast.Binding_Ident); is_bi && bi != nil {
						if !_sig_references_binding_name(c, formal_params, return_type_ann, bi.name) {
							emit_diag(
								c,
								file_id,
								bi.span,
								diag.DIAG_T_UNUSED_BINDING,
								"unused_binding_rename",
								"type annotation",
								bi.name,
								"unused binding rename in function type signature",
							)
						}
						continue
					}
				}
				_check_type_sig_binding_pattern_renames(c, file_id, prop.value, formal_params, return_type_ann, depth + 1)
			}
		}
	}
}

@(private = "package", require_results)
_formal_params_ref_resolving_alias :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	params: ^ast.Formal_Parameters,
	depth: int,
	visited: ^[dynamic; 16]binder.Symbol_Id,
) -> bool {
	if params == nil || depth >= 32 {
		return false
	}
	for &p in params.items {
		if _type_node_refs_resolving_alias(c, file_id, p.type_annotation, depth + 1, visited) {
			return true
		}
	}
	if params.rest != nil {
		if _type_node_refs_resolving_alias(c, file_id, params.rest.type_annotation, depth + 1, visited) {
			return true
		}
	}
	return false
}

// =============================================================================
// Late-Bound Index Signatures, Intrinsic/Template Constraint Checks &
// Demand-Driven Conditional-Branch Checking
// =============================================================================

@(private = "package", require_results)
_unwrap_paren_type_ast_tn :: proc "contextless" (tn: ast.Ts_Type) -> ast.Ts_Type {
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

@(private = "file", require_results)
_make_property_key_union_tn :: proc(c: ^Checker) -> ct.Type_Id {
	parts := [3]ct.Type_Id{ct.TYPE_STRING, ct.TYPE_NUMBER, ct.TYPE_ES_SYMBOL}
	u, _ := ct.make_union(&c.store, parts[:])
	return u
}

// Match `tsgo` `checker.go:20105` (`isLateBindableAST`): only entity-name computed keys
// (`Ident_Ref` or `Static_Member_Expr` chains like `Symbol.obs`) synthesize late-bound index signatures.
@(private = "package", require_results)
_is_entity_name_property_key :: proc "contextless" (key: ast.Property_Key) -> bool {
	expr, ok := ast.property_key_as_expr(key)
	if !ok || expr == nil {
		return false
	}
	cur := expr
	for {
		#partial switch e in cur {
		case ^ast.Ident_Ref:
			return e != nil
		case ^ast.Static_Member_Expr:
			if e == nil {
				return false
			}
			cur = e.object
		case:
			return false
		}
	}
}

@(private = "package", require_results)
_is_explicit_index_sig_decl :: proc "contextless" (c: ^Checker, decl: binder.Node_Ref) -> bool {
	if c == nil || c.pb == nil || decl == binder.NODE_REF_NONE {
		return false
	}
	f := binder.get_file(c.pb, decl.file)
	if f == nil || int(decl.node) >= len(f.nodes) {
		return false
	}
	_, is_idx := f.nodes[decl.node].(^ast.Ts_Index_Signature)
	return is_idx
}

// Match `tsgo` `checker.go:19794-19813` (`getIndexInfosOfIndexSymbol`):
// synthesize/merge index signatures for non-literal computed property/method signatures.
@(private = "package")
_synthesize_late_bound_index_sig :: proc(
	c: ^Checker,
	mb_mark: Member_Builder_Mark,
	key_type: ct.Type_Id,
	val_t: ct.Type_Id,
	is_optional: bool,
	is_readonly: bool,
	decl: binder.Node_Ref,
) {
	if key_type == ct.TYPE_NONE {
		return
	}
	idx_key := ct.TYPE_NONE
	if is_type_assignable_to(c, key_type, ct.TYPE_NUMBER) {
		idx_key = ct.TYPE_NUMBER
	} else if is_type_assignable_to(c, key_type, ct.TYPE_ES_SYMBOL) {
		idx_key = ct.TYPE_ES_SYMBOL
	} else if is_type_assignable_to(c, key_type, _make_property_key_union_tn(c)) {
		idx_key = ct.TYPE_STRING
	}
	if idx_key == ct.TYPE_NONE {
		return
	}
	eff_val := val_t
	if is_optional && c.opts.strict_null_checks {
		eff_val, _ = ct.make_union2(&c.store, eff_val, ct.TYPE_UNDEFINED)
	}
	for &ex_idx in c.member_builder.index_infos[mb_mark.indexes_base:] {
		if ex_idx.key_type == idx_key {
			// Explicit index signature takes priority; multiple late-bound computed members merge.
			if _is_explicit_index_sig_decl(c, ex_idx.decl) {
				return
			}
			ex_idx.value_type, _ = ct.make_union2(&c.store, ex_idx.value_type, eff_val)
			ex_idx.is_readonly = ex_idx.is_readonly && is_readonly
			return
		}
	}
	member_builder_add_index_info(c, mb_mark, ct.Index_Info{
		key_type    = idx_key,
		value_type  = eff_val,
		decl        = decl,
		is_readonly = is_readonly,
	})
}

@(private = "package")
_check_string_mapping_arg_constraint :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	arg_span: sp.Span,
	arg: ct.Type_Id,
) {
	if c == nil || c.diags == nil || arg == ct.TYPE_NONE {
		return
	}
	ah := ct.store_header(&c.store, arg)
	if ah == nil {
		return
	}
	VALID_STR_MAP_FLAGS :: ct.Type_Flags{.Any, .Error_Flag, .Never, .String, .String_Literal}
	if (ah.flags & VALID_STR_MAP_FLAGS) != {} ||
		ah.kind == .Template_Literal || ah.kind == .String_Mapping {
		return
	}
	if ah.kind == .Union {
		if u := ct.store_union(&c.store, arg); u != nil && len(u.types) > 0 {
			all_ok := true
			for m in u.types {
				mh := ct.store_header(&c.store, m)
				if mh == nil || ((mh.flags & VALID_STR_MAP_FLAGS) == {} && mh.kind != .Template_Literal && mh.kind != .String_Mapping) {
					all_ok = false
					break
				}
			}
			if all_ok {
				return
			}
		}
	}
	if c.members_resolving_depth > 0 || c.resolving_type_alias_depth > 0 {
		_, _ = append(&c.pending_constraint_checks, Pending_Constraint_Check{
			file_id       = file_id,
			span          = arg_span,
			arg           = arg,
			constraint    = ct.TYPE_STRING,
			code          = diag.DIAG_T_TYPE_ARG_CONSTRAINT,
			tag           = "type_arg_constraint",
			to_decl_diags = c.has_decl_diags && c.diags == &c.decl_diags,
		})
	} else {
		if !is_type_assignable_to(c, arg, ct.TYPE_STRING) {
			emit_assign_error(c, file_id, arg_span, diag.DIAG_T_TYPE_ARG_CONSTRAINT, arg, ct.TYPE_STRING, "type_arg_constraint")
		}
	}
}

@(private = "file", require_results)
_get_template_constraint_type :: proc(c: ^Checker) -> ct.Type_Id {
	if c.template_constraint_type == ct.TYPE_NONE {
		parts := [6]ct.Type_Id{
			ct.TYPE_STRING,
			ct.TYPE_NUMBER,
			ct.TYPE_BIGINT,
			ct.TYPE_BOOLEAN,
			ct.TYPE_NULL,
			ct.TYPE_UNDEFINED,
		}
		c.template_constraint_type, _ = ct.make_union(&c.store, parts[:])
	}
	return c.template_constraint_type
}

@(private = "package")
_check_template_literal_placeholder :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	span: sp.Span,
	ty: ct.Type_Id,
) {
	if c == nil || c.diags == nil || ty == ct.TYPE_NONE {
		return
	}
	th := ct.store_header(&c.store, ty)
	if th == nil {
		return
	}
	VALID_TMPL_FLAGS :: ct.Type_Flags{
		.Any, .Error_Flag, .Never,
		.String, .String_Literal,
		.Number, .Number_Literal,
		.BigInt, .BigInt_Literal,
		.Boolean, .Boolean_Literal,
		.Null, .Undefined,
	}
	if (th.flags & VALID_TMPL_FLAGS) != {} || th.kind == .Template_Literal || th.kind == .String_Mapping {
		return
	}
	if th.kind == .Union {
		if u := ct.store_union(&c.store, ty); u != nil && len(u.types) > 0 {
			all_ok := true
			for m in u.types {
				mh := ct.store_header(&c.store, m)
				if mh == nil || ((mh.flags & VALID_TMPL_FLAGS) == {} && mh.kind != .Template_Literal && mh.kind != .String_Mapping) {
					all_ok = false
					break
				}
			}
			if all_ok {
				return
			}
		}
	}
	tmpl_con := _get_template_constraint_type(c)
	if c.members_resolving_depth > 0 || c.resolving_type_alias_depth > 0 {
		_, _ = append(&c.pending_constraint_checks, Pending_Constraint_Check{
			file_id       = file_id,
			span          = span,
			arg           = ty,
			constraint    = tmpl_con,
			code          = diag.DIAG_T_TYPE_NOT_ASSIGNABLE,
			tag           = "template_placeholder_not_assignable",
			to_decl_diags = c.has_decl_diags && c.diags == &c.decl_diags,
		})
	} else {
		if !is_type_assignable_to(c, ty, tmpl_con) {
			emit_assign_error(c, file_id, span, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, ty, tmpl_con, "template_placeholder_not_assignable")
		}
	}
}

@(private = "package", require_results)
_is_inside_type_alias_decl :: proc "contextless" (
	c: ^Checker,
	file_id: binder.File_Id,
	node_id: syntax.Node_Id,
) -> bool {
	if c == nil || c.pb == nil || file_id == binder.FILE_ID_NONE || node_id == syntax.NODE_ID_NONE {
		return false
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || int(node_id) >= len(f.parents) {
		return false
	}
	cur := f.parents[node_id]
	for steps := 0; cur != syntax.NODE_ID_NONE && int(cur) < len(f.nodes) && steps < 128; steps += 1 {
		#partial switch _ in f.nodes[cur] {
		case ^ast.Ts_Type_Alias_Declaration:
			return true
		case ^ast.Ts_Interface_Declaration, ^ast.Class_Node, ^ast.Function_Node,
			^ast.Variable_Declaration, ^ast.Variable_Declarator, ^ast.Program:
			return false
		}
		if int(cur) >= len(f.parents) {
			break
		}
		cur = f.parents[cur]
	}
	return false
}

@(private = "file", require_results)
_get_actual_type_variable :: proc "contextless" (c: ^Checker, id: ct.Type_Id) -> ct.Type_Id {
	cur := id
	for _ in 0 ..< 8 {
		if ct.store_kind(&c.store, cur) == .Substitution {
			if sub := ct.store_substitution(&c.store, cur); sub != nil && sub.base_type != cur && sub.base_type != ct.TYPE_NONE {
				cur = sub.base_type
				continue
			}
		}
		break
	}
	return cur
}

@(private = "package", require_results)
_apply_cond_flow_substs :: proc(c: ^Checker, res: ct.Type_Id) -> ct.Type_Id {
	rk := ct.store_kind(&c.store, res)
	limit := min(c.cond_flow_active_len, len(c.cond_flow_substs))
	if rk != .Type_Parameter && rk != .Substitution && rk != .Indexed_Access && rk != .Conditional && rk != .Index {
		if c.cond_flow_contravariant {
			return res
		}
		has_other := false
		for i in 0 ..< limit {
			if c.cond_flow_substs[i].check_kind == .Other {
				has_other = true
				break
			}
		}
		// Allow `.Other` conditional entries (e.g. `typeof globalThis extends { [P in Id]: any }`)
		// to narrow concrete `.Object` types even when `!could_contain_type_variables(c, res)` (P6).
		if !has_other || (rk != .Object && !could_contain_type_variables(c, res)) {
			return res
		}
	}
	base_res := _get_actual_type_variable(c, res)
	base_kind := ct.store_kind(&c.store, base_res)
	if c.cond_flow_contravariant && base_kind != .Type_Parameter && base_kind != .Indexed_Access {
		return res
	}

	combined_con := ct.TYPE_NONE
	for i in 0 ..< limit {
		entry := &c.cond_flow_substs[i]
		// O(1) kind filter so unrelated outer generic expressions (e.g. `ApplyDefaultOptions<...>`)
		// are never lazily evaluated when checking a plain `.Type_Parameter`!
		switch entry.check_kind {
		case .Type_Parameter:
			if base_kind != .Type_Parameter || entry.check_type != base_res {
				continue
			}
		case .Indexed_Access:
			if base_kind != .Indexed_Access {
				continue
			}
		case .Index:
			if base_kind != .Index {
				continue
			}
		case .Other:
			if base_kind == .Type_Parameter {
				continue
			}
		}

		if !entry.check_done {
			saved_active := c.cond_flow_active_len
			saved_contra := c.cond_flow_contravariant
			saved_diags := c.diags
			c.cond_flow_active_len = i
			c.cond_flow_contravariant = false
			c.diags = nil
			chk_t := get_type_from_type_node(c, entry.file_id, entry.check_node)
			c.diags = saved_diags
			c.cond_flow_active_len = saved_active
			c.cond_flow_contravariant = saved_contra
			// Re-fetch entry pointer after possible store/array activity.
			entry = &c.cond_flow_substs[i]
			entry.check_type = _get_actual_type_variable(c, chk_t)
			entry.check_done = true
		}
		if entry.check_type != base_res {
			continue
		}

		if !entry.extends_done {
			saved_active := c.cond_flow_active_len
			saved_contra := c.cond_flow_contravariant
			saved_diags := c.diags
			c.cond_flow_active_len = i
			c.cond_flow_contravariant = false
			c.diags = nil
			ext_t := get_type_from_type_node(c, entry.file_id, entry.extends_node)
			c.diags = saved_diags
			c.cond_flow_active_len = saved_active
			c.cond_flow_contravariant = saved_contra
			entry = &c.cond_flow_substs[i]
			entry.extends_type = ext_t
			entry.extends_done = true
		}

		ext_t := entry.extends_type
		// Intersection absorption (`A & any == any`, `A & error == error`): matching TypeScript's
		// `getSubstitutionIntersection`, an `extends any`/`error` clause absorbs the combined
		// constraint and returns un-narrowed `res` (P6).
		if ext_t == ct.TYPE_ANY || ext_t == ct.TYPE_ERROR {
			return res
		}
		if ext_t == ct.TYPE_NONE || ext_t == ct.TYPE_UNKNOWN || ext_t == base_res {
			continue
		}
		if combined_con == ct.TYPE_NONE {
			combined_con = ext_t
		} else if combined_con != ext_t {
			combined_con, _ = ct.make_intersection2(&c.store, combined_con, ext_t)
		}
	}

	if combined_con != ct.TYPE_NONE && combined_con != ct.TYPE_ANY && combined_con != ct.TYPE_UNKNOWN && combined_con != res {
		// Concrete non-instantiable objects (e.g. `typeof globalThis extends { [P in Id]: any }`)
		// must narrow via intersection (`res & combined_con`) because `_unwrap_indexed_access_operand`
		// strips `.Substitution` wrappers from non-instantiable base types (P6).
		if rk == .Object && !could_contain_type_variables(c, res) {
			inter, _ := ct.make_intersection2(&c.store, res, combined_con)
			return inter
		}
		if rk == .Substitution {
			if existing_sub := ct.store_substitution(&c.store, res); existing_sub != nil && !existing_sub.is_no_infer {
				if existing_sub.constraint == combined_con {
					return res
				}
				existing_base := existing_sub.base_type
				merged_con, _ := ct.make_intersection2(&c.store, existing_sub.constraint, combined_con)
				sub, _ := ct.make_substitution_type(&c.store, existing_base, merged_con, false)
				return sub
			}
		}
		sub, _ := ct.make_substitution_type(&c.store, res, combined_con, false)
		return sub
	}
	return res
}

@(private = "file", require_results)
_unwrap_single_tuple_elem :: proc "contextless" (el: ast.Ts_Tuple_Elem) -> (ast.Ts_Type, bool) {
	if _, is_opt := el.(^ast.Ts_Optional_Type); is_opt {
		return nil, false
	}
	if _, is_rest := el.(^ast.Ts_Rest_Type); is_rest {
		return nil, false
	}
	if named, is_named := el.(^ast.Ts_Named_Tuple_Member); is_named {
		if named == nil || named.optional {
			return nil, false
		}
		return _unwrap_single_tuple_elem(named.element_type)
	}
	return ast.ts_tuple_elem_as_type(el)
}

@(private = "file", require_results)
_unwrap_cond_flow_pair :: proc "contextless" (chk_in, ext_in: ast.Ts_Type) -> (ast.Ts_Type, ast.Ts_Type) {
	chk := _unwrap_paren_type_ast_tn(chk_in)
	ext := _unwrap_paren_type_ast_tn(ext_in)
	for _ in 0 ..< 8 {
		c_tup, c_ok := chk.(^ast.Ts_Tuple_Type)
		e_tup, e_ok := ext.(^ast.Ts_Tuple_Type)
		if !c_ok || !e_ok || c_tup == nil || e_tup == nil || len(c_tup.element_types) != 1 || len(e_tup.element_types) != 1 {
			break
		}
		c_el, c_el_ok := _unwrap_single_tuple_elem(c_tup.element_types[0])
		e_el, e_el_ok := _unwrap_single_tuple_elem(e_tup.element_types[0])
		if !c_el_ok || !e_el_ok || c_el == nil || e_el == nil {
			break
		}
		chk = _unwrap_paren_type_ast_tn(c_el)
		ext = _unwrap_paren_type_ast_tn(e_el)
	}
	return chk, ext
}

// Demand-driven checker for conditional type branches inside `Ts_Type_Alias_Declaration`.
// Outside conditional branches: pure AST walk to locate `^ast.Ts_Conditional_Type` nodes
// without re-checking outer nodes that `get_declared_type_of_symbol` already checked.
@(private = "package")
_check_deferred_conditional_branches :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	tn: ast.Ts_Type,
	depth: int = 0,
) {
	if c == nil || c.diags == nil || tn == nil || c.oom || c.file_aborted || c.store.budget_exceeded || depth >= MAX_EVAL_DEPTH {
		return
	}
	#partial switch n in tn {
	case ^ast.Ts_Conditional_Type:
		_check_conditional_type_node(c, file_id, n, in_branch = false, depth = depth + 1)
	case ^ast.Ts_Parenthesized_Type:
		if n != nil {
			_check_deferred_conditional_branches(c, file_id, n.type_annotation, depth + 1)
		}
	case ^ast.Ts_Array_Type:
		if n != nil {
			_check_deferred_conditional_branches(c, file_id, n.element_type, depth + 1)
		}
	case ^ast.Ts_Type_Operator:
		if n != nil {
			_check_deferred_conditional_branches(c, file_id, n.type_annotation, depth + 1)
		}
	case ^ast.Ts_Union_Type:
		if n != nil {
			for sub in n.types {
				if c.oom || c.file_aborted || c.store.budget_exceeded {
					return
				}
				_check_deferred_conditional_branches(c, file_id, sub, depth + 1)
			}
		}
	case ^ast.Ts_Intersection_Type:
		if n != nil {
			for sub in n.types {
				if c.oom || c.file_aborted || c.store.budget_exceeded {
					return
				}
				_check_deferred_conditional_branches(c, file_id, sub, depth + 1)
			}
		}
	case ^ast.Ts_Tuple_Type:
		if n != nil {
			for el in n.element_types {
				if c.oom || c.file_aborted || c.store.budget_exceeded {
					return
				}
				_check_branch_tuple_elem(c, file_id, el, in_branch = false, depth = depth + 1)
			}
		}
	case ^ast.Ts_Named_Tuple_Member:
		if n != nil {
			_check_branch_tuple_elem(c, file_id, n.element_type, in_branch = false, depth = depth + 1)
		}
	case ^ast.Ts_Type_Reference:
		if n != nil && n.type_arguments != nil {
			for arg in n.type_arguments.params {
				if c.oom || c.file_aborted || c.store.budget_exceeded {
					return
				}
				_check_deferred_conditional_branches(c, file_id, arg, depth + 1)
			}
		}
	case ^ast.Ts_Type_Query:
		if n != nil && n.type_arguments != nil {
			for arg in n.type_arguments.params {
				if c.oom || c.file_aborted || c.store.budget_exceeded {
					return
				}
				_check_deferred_conditional_branches(c, file_id, arg, depth + 1)
			}
		}
	case ^ast.Ts_Import_Type:
		if n != nil && n.type_arguments != nil {
			for arg in n.type_arguments.params {
				if c.oom || c.file_aborted || c.store.budget_exceeded {
					return
				}
				_check_deferred_conditional_branches(c, file_id, arg, depth + 1)
			}
		}
	case ^ast.Ts_Indexed_Access_Type:
		if n != nil {
			_check_deferred_conditional_branches(c, file_id, n.object_type, depth + 1)
			_check_deferred_conditional_branches(c, file_id, n.index_type, depth + 1)
		}
	case ^ast.Ts_Template_Literal_Type:
		if n != nil {
			for sub in n.types {
				if c.oom || c.file_aborted || c.store.budget_exceeded {
					return
				}
				_check_deferred_conditional_branches(c, file_id, sub, depth + 1)
			}
		}
	case ^ast.Ts_Mapped_Type:
		_check_branch_mapped_type(c, file_id, n, in_branch = false, depth = depth + 1)
	case ^ast.Ts_Function_Type:
		if n != nil {
			_check_branch_fn_parts(c, file_id, n.type_parameters, n.this_param, n.params, n.return_type, in_branch = false, depth = depth + 1)
		}
	case ^ast.Ts_Constructor_Type:
		if n != nil {
			_check_branch_fn_parts(c, file_id, n.type_parameters, nil, n.params, n.return_type, in_branch = false, depth = depth + 1)
		}
	case ^ast.Ts_Type_Literal:
		if n != nil {
			_check_branch_type_literal(c, file_id, n, in_branch = false, depth = depth + 1)
		}
	case ^ast.Ts_Infer_Type:
		if n != nil && n.type_parameter != nil && n.type_parameter.constraint != nil {
			_check_deferred_conditional_branches(c, file_id, n.type_parameter.constraint, depth + 1)
		}
	case ^ast.Ts_Type_Predicate:
		if n != nil && n.type_annotation != nil {
			_check_deferred_conditional_branches(c, file_id, n.type_annotation, depth + 1)
		}
	case ^ast.Jsdoc_Nullable_Type:
		if n != nil {
			_check_deferred_conditional_branches(c, file_id, n.type_annotation, depth + 1)
		}
	case ^ast.Jsdoc_Non_Nullable_Type:
		if n != nil {
			_check_deferred_conditional_branches(c, file_id, n.type_annotation, depth + 1)
		}
	}
}

@(private = "file")
_check_conditional_type_node :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	n: ^ast.Ts_Conditional_Type,
	in_branch: bool,
	depth: int = 0,
) {
	if n == nil || c.oom || c.file_aborted || c.store.budget_exceeded || depth >= MAX_EVAL_DEPTH {
		return
	}
	// Ensure `infer` parameters in `extends_type` are registered with their constraints
	// (including implied constraints from templates, rest tuples, and rest formal params).
	// Zero initial capacity avoids malloc/free when a conditional has no `infer` params, and
	// `c.diags = nil` unconditionally avoids duplicate `infer U extends ...` diagnostics.
	infer_buf: [dynamic]ct.Type_Id
	infer_buf.allocator = c.heap_alloc
	defer delete(infer_buf)
	{
		saved_diags := c.diags
		c.diags = nil
		defer c.diags = saved_diags
		_collect_infer_params_from_ast(c, file_id, n.extends_type, &infer_buf)
	}

	if in_branch {
		_check_branch_type_node(c, file_id, n.check_type, depth + 1)
		_check_branch_type_node(c, file_id, n.extends_type, depth + 1)
	} else {
		_check_deferred_conditional_branches(c, file_id, n.check_type, depth + 1)
		_check_deferred_conditional_branches(c, file_id, n.extends_type, depth + 1)
	}

	// Push conditional-branch flow narrowing entry for `true_type` (skipping `extends unknown`,
	// which is the identity of intersection; `extends any` is kept so it absorbs outer narrowing).
	{
		pushed := false
		saved_active := c.cond_flow_active_len
		defer if pushed {
			_ = pop(&c.cond_flow_substs)
			c.cond_flow_active_len = saved_active
		}
		chk_node, ext_node := _unwrap_cond_flow_pair(n.check_type, n.extends_type)
		if chk_node != nil && ext_node != nil {
			_, ext_is_unknown := ext_node.(^ast.Ts_Unknown_Keyword)
			_, ext_is_any := ext_node.(^ast.Ts_Any_Keyword)
			if !ext_is_unknown {
				entry := Cond_Flow_Entry{
					file_id      = file_id,
					check_node   = chk_node,
					extends_node = ext_node,
					check_kind   = .Other,
					extends_type = ct.TYPE_ANY if ext_is_any else ct.TYPE_NONE,
					extends_done = ext_is_any,
				}
				#partial switch cn in chk_node {
				case ^ast.Ts_Type_Reference:
					if cn != nil && cn.type_arguments == nil {
						if sym_id, found := _resolve_type_name(c, file_id, cn.id, ast.ts_type_ref_name(cn)); found && sym_id != binder.SYMBOL_ID_NONE {
							sym_id = _resolve_type_alias_target(c, sym_id)
							if sym := binder.get_symbol(c.pb, sym_id); sym != nil && (.Type_Parameter in sym.flags) {
								entry.check_kind = .Type_Parameter
								entry.check_type = get_declared_type_of_symbol(c, sym_id)
								entry.check_done = true
							}
						}
					}
				case ^ast.Ts_Indexed_Access_Type:
					entry.check_kind = .Indexed_Access
				case ^ast.Ts_Type_Operator:
					if cn != nil && cn.op == .Keyof {
						entry.check_kind = .Index
					}
				}
				if _, a_err := append(&c.cond_flow_substs, entry); a_err == nil {
					c.cond_flow_active_len = len(c.cond_flow_substs)
					pushed = true
				}
			}
		}

		_check_branch_type_node(c, file_id, n.true_type, depth + 1)
	}

	_check_branch_type_node(c, file_id, n.false_type, depth + 1)
}

// Zero-alloc AST fast-path predicates to avoid calling `get_type_from_type_node` & Cartesian
// template expansion on nested template literals / primitive keywords inside conditional branches.
@(private = "file", require_results)
_is_trivially_string_ast :: proc "contextless" (tn: ast.Ts_Type, depth: int = 0) -> bool {
	if tn == nil || depth >= 4 {
		return false
	}
	cur := _unwrap_paren_type_ast_tn(tn)
	#partial switch n in cur {
	case ^ast.Ts_String_Keyword, ^ast.Ts_Never_Keyword, ^ast.Ts_Any_Keyword, ^ast.Ts_Template_Literal_Type:
		return true
	case ^ast.Ts_Literal_Type:
		if n != nil {
			#partial switch _ in n.literal {
			case ^ast.String_Literal, ^ast.Template_Literal:
				return true
			}
		}
	case ^ast.Ts_Union_Type:
		if n != nil && len(n.types) > 0 {
			for sub in n.types {
				if !_is_trivially_string_ast(sub, depth + 1) {
					return false
				}
			}
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_is_trivially_valid_template_ast :: proc "contextless" (tn: ast.Ts_Type, depth: int = 0) -> bool {
	if tn == nil || depth >= 4 {
		return false
	}
	cur := _unwrap_paren_type_ast_tn(tn)
	#partial switch n in cur {
	case ^ast.Ts_String_Keyword,
		^ast.Ts_Number_Keyword,
		^ast.Ts_BigInt_Keyword,
		^ast.Ts_Boolean_Keyword,
		^ast.Ts_Null_Keyword,
		^ast.Ts_Undefined_Keyword,
		^ast.Ts_Never_Keyword,
		^ast.Ts_Any_Keyword,
		^ast.Ts_Template_Literal_Type:
		return true
	case ^ast.Ts_Literal_Type:
		if n != nil {
			#partial switch _ in n.literal {
			case ^ast.String_Literal, ^ast.Numeric_Literal, ^ast.BigInt_Literal, ^ast.Boolean_Literal, ^ast.Template_Literal, ^ast.Unary_Expr:
				return true
			}
		}
	case ^ast.Ts_Union_Type:
		if n != nil && len(n.types) > 0 {
			for sub in n.types {
				if !_is_trivially_valid_template_ast(sub, depth + 1) {
					return false
				}
			}
			return true
		}
	}
	return false
}

// Zero-alloc AST predicate: true iff `tn` contains a `^ast.Ts_Conditional_Type` anywhere inside.
@(private = "file", require_results)
_type_node_contains_conditional :: proc "contextless" (tn: ast.Ts_Type, depth: int = 0) -> bool {
	if tn == nil || depth >= 64 {
		return false
	}
	#partial switch n in tn {
	case ^ast.Ts_Conditional_Type:
		return true
	case ^ast.Ts_Parenthesized_Type:
		return n != nil && _type_node_contains_conditional(n.type_annotation, depth + 1)
	case ^ast.Ts_Array_Type:
		return n != nil && _type_node_contains_conditional(n.element_type, depth + 1)
	case ^ast.Ts_Type_Operator:
		return n != nil && _type_node_contains_conditional(n.type_annotation, depth + 1)
	case ^ast.Ts_Union_Type:
		if n != nil {
			for sub in n.types {
				if _type_node_contains_conditional(sub, depth + 1) {
					return true
				}
			}
		}
	case ^ast.Ts_Intersection_Type:
		if n != nil {
			for sub in n.types {
				if _type_node_contains_conditional(sub, depth + 1) {
					return true
				}
			}
		}
	case ^ast.Ts_Tuple_Type:
		if n != nil {
			for el in n.element_types {
				if _tuple_elem_contains_conditional(el, depth + 1) {
					return true
				}
			}
		}
	case ^ast.Ts_Named_Tuple_Member:
		return n != nil && _tuple_elem_contains_conditional(n.element_type, depth + 1)
	case ^ast.Ts_Type_Reference:
		if n != nil && n.type_arguments != nil {
			for arg in n.type_arguments.params {
				if _type_node_contains_conditional(arg, depth + 1) {
					return true
				}
			}
		}
	case ^ast.Ts_Type_Query:
		if n != nil && n.type_arguments != nil {
			for arg in n.type_arguments.params {
				if _type_node_contains_conditional(arg, depth + 1) {
					return true
				}
			}
		}
	case ^ast.Ts_Import_Type:
		if n != nil && n.type_arguments != nil {
			for arg in n.type_arguments.params {
				if _type_node_contains_conditional(arg, depth + 1) {
					return true
				}
			}
		}
	case ^ast.Ts_Indexed_Access_Type:
		return n != nil && (_type_node_contains_conditional(n.object_type, depth + 1) ||
			_type_node_contains_conditional(n.index_type, depth + 1))
	case ^ast.Ts_Template_Literal_Type:
		if n != nil {
			for sub in n.types {
				if _type_node_contains_conditional(sub, depth + 1) {
					return true
				}
			}
		}
	case ^ast.Ts_Mapped_Type:
		if n != nil {
			if n.type_parameter != nil && _type_node_contains_conditional(n.type_parameter.constraint, depth + 1) {
				return true
			}
			if _type_node_contains_conditional(n.name_type, depth + 1) {
				return true
			}
			return _type_node_contains_conditional(n.type_annotation, depth + 1)
		}
	case ^ast.Ts_Function_Type:
		if n != nil {
			return _fn_parts_contain_conditional(n.type_parameters, n.this_param, n.params, n.return_type, depth + 1)
		}
	case ^ast.Ts_Constructor_Type:
		if n != nil {
			return _fn_parts_contain_conditional(n.type_parameters, nil, n.params, n.return_type, depth + 1)
		}
	case ^ast.Ts_Type_Literal:
		if n != nil {
			for mem_sig in n.members {
				switch s in mem_sig {
				case ^ast.Ts_Property_Signature:
					if s != nil && _type_node_contains_conditional(s.type_annotation, depth + 1) {
						return true
					}
				case ^ast.Ts_Method_Signature:
					if s != nil && _fn_parts_contain_conditional(s.type_parameters, s.this_param, s.params, s.return_type, depth + 1) {
						return true
					}
				case ^ast.Ts_Call_Signature_Declaration:
					if s != nil && _fn_parts_contain_conditional(s.type_parameters, s.this_param, s.params, s.return_type, depth + 1) {
						return true
					}
				case ^ast.Ts_Construct_Signature_Declaration:
					if s != nil && _fn_parts_contain_conditional(s.type_parameters, nil, s.params, s.return_type, depth + 1) {
						return true
					}
				case ^ast.Ts_Index_Signature:
					if s != nil {
						for p in s.parameters {
							if p != nil && _type_node_contains_conditional(p.type_annotation, depth + 1) {
								return true
							}
						}
						if _type_node_contains_conditional(s.type_annotation, depth + 1) {
							return true
						}
					}
				}
			}
		}
	case ^ast.Ts_Infer_Type:
		return n != nil && n.type_parameter != nil && _type_node_contains_conditional(n.type_parameter.constraint, depth + 1)
	case ^ast.Ts_Type_Predicate:
		return n != nil && _type_node_contains_conditional(n.type_annotation, depth + 1)
	case ^ast.Jsdoc_Nullable_Type:
		return n != nil && _type_node_contains_conditional(n.type_annotation, depth + 1)
	case ^ast.Jsdoc_Non_Nullable_Type:
		return n != nil && _type_node_contains_conditional(n.type_annotation, depth + 1)
	}
	return false
}

@(private = "file", require_results)
_tuple_elem_contains_conditional :: proc "contextless" (el: ast.Ts_Tuple_Elem, depth: int) -> bool {
	if v, is_opt := el.(^ast.Ts_Optional_Type); is_opt {
		return v != nil && _type_node_contains_conditional(v.type_annotation, depth + 1)
	}
	if v, is_rest := el.(^ast.Ts_Rest_Type); is_rest {
		return v != nil && _type_node_contains_conditional(v.type_annotation, depth + 1)
	}
	if named, is_named := el.(^ast.Ts_Named_Tuple_Member); is_named {
		return named != nil && _tuple_elem_contains_conditional(named.element_type, depth + 1)
	}
	if ty, ok := ast.ts_tuple_elem_as_type(el); ok {
		return _type_node_contains_conditional(ty, depth + 1)
	}
	return false
}

@(private = "file", require_results)
_fn_parts_contain_conditional :: proc "contextless" (
	tparams: ^ast.Ts_Type_Parameter_Declaration,
	this_param: ^ast.Ts_This_Parameter,
	params: ^ast.Formal_Parameters,
	return_type: ast.Ts_Type,
	depth: int,
) -> bool {
	if tparams != nil {
		for &tp in tparams.params {
			if _type_node_contains_conditional(tp.constraint, depth) ||
				_type_node_contains_conditional(tp.default_type, depth) {
				return true
			}
		}
	}
	if this_param != nil && _type_node_contains_conditional(this_param.type_annotation, depth) {
		return true
	}
	if params != nil {
		for &p in params.items {
			if _type_node_contains_conditional(p.type_annotation, depth) {
				return true
			}
		}
		if params.rest != nil && _type_node_contains_conditional(params.rest.type_annotation, depth) {
			return true
		}
	}
	return _type_node_contains_conditional(return_type, depth)
}

// Non-instantiating checker for AST nodes inside conditional `true_type` / `false_type` branches.
// Checks type-argument arity & constraints, intrinsic string mappings, template literal placeholders,
// and indexed accesses WITHOUT instantiating outer generic aliases or evaluating string/template transforms!
@(private = "package")
_check_branch_type_node :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	tn: ast.Ts_Type,
	depth: int = 0,
) {
	if c == nil || c.diags == nil || tn == nil || c.oom || c.file_aborted || c.store.budget_exceeded || depth >= MAX_EVAL_DEPTH {
		return
	}
	#partial switch n in tn {
	case ^ast.Ts_Conditional_Type:
		_check_conditional_type_node(c, file_id, n, in_branch = true, depth = depth + 1)

	case ^ast.Ts_Type_Reference:
		_check_branch_type_ref(c, file_id, n, depth + 1)

	case ^ast.Ts_Template_Literal_Type:
		if n != nil {
			for sub in n.types {
				if c.oom || c.file_aborted || c.store.budget_exceeded {
					return
				}
				_check_branch_type_node(c, file_id, sub, depth + 1)
				if _is_trivially_valid_template_ast(sub) {
					continue
				}
				saved_diags := c.diags
				c.diags = nil
				sub_t := get_type_from_type_node(c, file_id, sub)
				c.diags = saved_diags
				_check_template_literal_placeholder(c, file_id, ast.ts_type_span(sub), sub_t)
			}
		}

	case ^ast.Ts_Mapped_Type:
		_check_branch_mapped_type(c, file_id, n, in_branch = true, depth = depth + 1)

	case ^ast.Ts_Indexed_Access_Type:
		if n != nil {
			_check_branch_type_node(c, file_id, n.object_type, depth + 1)
			_check_branch_type_node(c, file_id, n.index_type, depth + 1)
			if c.oom || c.file_aborted || c.store.budget_exceeded {
				return
			}
			saved_diags := c.diags
			c.diags = nil
			obj_t := get_type_from_type_node(c, file_id, n.object_type)
			idx_t := get_type_from_type_node(c, file_id, n.index_type)
			c.diags = saved_diags
			_ = _validate_indexed_access_type(c, file_id, ast.ts_type_span(n.index_type), obj_t, idx_t)
		}

	case ^ast.Ts_Function_Type:
		if n != nil {
			_check_branch_fn_parts(c, file_id, n.type_parameters, n.this_param, n.params, n.return_type, in_branch = true, depth = depth + 1)
		}

	case ^ast.Ts_Constructor_Type:
		if n != nil {
			_check_branch_fn_parts(c, file_id, n.type_parameters, nil, n.params, n.return_type, in_branch = true, depth = depth + 1)
		}

	case ^ast.Ts_Type_Literal:
		if n != nil {
			_check_branch_type_literal(c, file_id, n, in_branch = true, depth = depth + 1)
		}

	case ^ast.Ts_Parenthesized_Type:
		if n != nil {
			_check_branch_type_node(c, file_id, n.type_annotation, depth + 1)
		}

	case ^ast.Ts_Array_Type:
		if n != nil {
			_check_branch_type_node(c, file_id, n.element_type, depth + 1)
		}

	case ^ast.Ts_Type_Operator:
		if n != nil {
			_check_branch_type_node(c, file_id, n.type_annotation, depth + 1)
		}

	case ^ast.Ts_Union_Type:
		if n != nil {
			for sub in n.types {
				if c.oom || c.file_aborted || c.store.budget_exceeded {
					return
				}
				_check_branch_type_node(c, file_id, sub, depth + 1)
			}
		}

	case ^ast.Ts_Intersection_Type:
		if n != nil {
			for sub in n.types {
				if c.oom || c.file_aborted || c.store.budget_exceeded {
					return
				}
				_check_branch_type_node(c, file_id, sub, depth + 1)
			}
		}

	case ^ast.Ts_Tuple_Type:
		if n != nil {
			for el in n.element_types {
				if c.oom || c.file_aborted || c.store.budget_exceeded {
					return
				}
				_check_branch_tuple_elem(c, file_id, el, in_branch = true, depth = depth + 1)
			}
		}

	case ^ast.Ts_Named_Tuple_Member:
		if n != nil {
			_check_branch_tuple_elem(c, file_id, n.element_type, in_branch = true, depth = depth + 1)
		}

	case ^ast.Ts_Type_Query:
		if n != nil && n.type_arguments != nil {
			for arg in n.type_arguments.params {
				if c.oom || c.file_aborted || c.store.budget_exceeded {
					return
				}
				_check_branch_type_node(c, file_id, arg, depth + 1)
			}
		}

	case ^ast.Ts_Import_Type:
		if n != nil && n.type_arguments != nil {
			for arg in n.type_arguments.params {
				if c.oom || c.file_aborted || c.store.budget_exceeded {
					return
				}
				_check_branch_type_node(c, file_id, arg, depth + 1)
			}
		}

	case ^ast.Ts_Infer_Type:
		if n != nil && n.type_parameter != nil && n.type_parameter.constraint != nil {
			_check_branch_type_node(c, file_id, n.type_parameter.constraint, depth + 1)
		}

	case ^ast.Ts_Type_Predicate:
		if n != nil && n.type_annotation != nil {
			_check_branch_type_node(c, file_id, n.type_annotation, depth + 1)
		}

	case ^ast.Jsdoc_Nullable_Type:
		if n != nil {
			_check_branch_type_node(c, file_id, n.type_annotation, depth + 1)
		}

	case ^ast.Jsdoc_Non_Nullable_Type:
		if n != nil {
			_check_branch_type_node(c, file_id, n.type_annotation, depth + 1)
		}
	}
}

@(private = "file")
_keep_only_complexity_diags_since :: proc(b: ^diag.Diag_Bag, mark: int, fallback_span: sp.Span) {
	if b == nil || mark < 0 || mark >= len(b.items) {
		return
	}
	w := mark
	for i in mark ..< len(b.items) {
		d := b.items[i]
		if d.code == diag.DIAG_T_TYPE_COMPLEXITY_LIMIT {
			if d.span == sp.SPAN_EMPTY && fallback_span != sp.SPAN_EMPTY {
				d.span = fallback_span
			}
			b.items[w] = d
			w += 1
			continue
		}
		#partial switch d.severity {
		case .Error:
			if b.error_count > 0 {
				b.error_count -= 1
			}
		case .Warning:
			if b.warning_count > 0 {
				b.warning_count -= 1
			}
		}
		if b.owns_cloned_strings {
			diag.diag_destroy_cloned(&b.items[i], b.allocator)
		}
	}
	resize(&b.items, w)
	if !b.unlimited && b.max_diagnostics > 0 && u32(w) < b.max_diagnostics {
		b.truncated = false
	}
}

@(private = "file")
_check_branch_tuple_elem :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	el: ast.Ts_Tuple_Elem,
	in_branch: bool,
	depth: int = 0,
) {
	if c.oom || c.file_aborted || c.store.budget_exceeded || depth >= MAX_EVAL_DEPTH {
		return
	}
	if v, is_opt := el.(^ast.Ts_Optional_Type); is_opt {
		if v != nil {
			if in_branch {
				_check_branch_type_node(c, file_id, v.type_annotation, depth + 1)
			} else {
				_check_deferred_conditional_branches(c, file_id, v.type_annotation, depth + 1)
			}
		}
		return
	}
	if v, is_rest := el.(^ast.Ts_Rest_Type); is_rest {
		if v != nil {
			if in_branch {
				_check_branch_type_node(c, file_id, v.type_annotation, depth + 1)
				if v.type_annotation != nil && !c.oom && !c.file_aborted && !c.store.budget_exceeded && c.diags != nil {
					if _, is_infer := v.type_annotation.(^ast.Ts_Infer_Type); !is_infer {
						site_span := ast.ts_type_span(v.type_annotation)
						saved_site_file := c.active_check_site_file
						saved_site_span := c.active_check_site_span
						c.active_check_site_file = file_id
						c.active_check_site_span = site_span
						defer {
							c.active_check_site_file = saved_site_file
							c.active_check_site_span = saved_site_span
						}
						mark := len(c.diags.items)
						_ = get_type_from_type_node(c, file_id, v.type_annotation)
						if len(c.diags.items) > mark {
							_keep_only_complexity_diags_since(c.diags, mark, site_span if c.cur_file == file_id else sp.SPAN_EMPTY)
						}
					}
				}
			} else {
				_check_deferred_conditional_branches(c, file_id, v.type_annotation, depth + 1)
			}
		}
		return
	}
	if named, is_named := el.(^ast.Ts_Named_Tuple_Member); is_named {
		if named != nil {
			_check_branch_tuple_elem(c, file_id, named.element_type, in_branch, depth + 1)
		}
		return
	}
	if ty, ok := ast.ts_tuple_elem_as_type(el); ok {
		if in_branch {
			_check_branch_type_node(c, file_id, ty, depth + 1)
		} else {
			_check_deferred_conditional_branches(c, file_id, ty, depth + 1)
		}
	}
}

@(private = "file")
_check_branch_fn_parts :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	tparams: ^ast.Ts_Type_Parameter_Declaration,
	this_param: ^ast.Ts_This_Parameter,
	params: ^ast.Formal_Parameters,
	return_type: ast.Ts_Type,
	in_branch: bool,
	depth: int = 0,
) {
	if c.oom || c.file_aborted || c.store.budget_exceeded || depth >= MAX_EVAL_DEPTH {
		return
	}
	if tparams != nil {
		for &tp in tparams.params {
			if c.oom || c.file_aborted || c.store.budget_exceeded {
				return
			}
			if tp.constraint != nil {
				if in_branch {
					_check_branch_type_node(c, file_id, tp.constraint, depth + 1)
				} else {
					_check_deferred_conditional_branches(c, file_id, tp.constraint, depth + 1)
				}
			}
			if tp.default_type != nil {
				if in_branch {
					_check_branch_type_node(c, file_id, tp.default_type, depth + 1)
				} else {
					_check_deferred_conditional_branches(c, file_id, tp.default_type, depth + 1)
				}
			}
		}
	}
	if this_param != nil || params != nil {
		saved_contra := c.cond_flow_contravariant
		c.cond_flow_contravariant = !saved_contra
		defer c.cond_flow_contravariant = saved_contra
		if this_param != nil && this_param.type_annotation != nil {
			if in_branch {
				_check_branch_type_node(c, file_id, this_param.type_annotation, depth + 1)
			} else {
				_check_deferred_conditional_branches(c, file_id, this_param.type_annotation, depth + 1)
			}
		}
		if params != nil {
			for &p in params.items {
				if c.oom || c.file_aborted || c.store.budget_exceeded {
					return
				}
				if p.type_annotation != nil {
					if in_branch {
						_check_branch_type_node(c, file_id, p.type_annotation, depth + 1)
					} else {
						_check_deferred_conditional_branches(c, file_id, p.type_annotation, depth + 1)
					}
				}
			}
			if params.rest != nil && params.rest.type_annotation != nil {
				if in_branch {
					_check_branch_type_node(c, file_id, params.rest.type_annotation, depth + 1)
				} else {
					_check_deferred_conditional_branches(c, file_id, params.rest.type_annotation, depth + 1)
				}
			}
		}
	}
	if return_type != nil {
		if in_branch {
			_check_branch_type_node(c, file_id, return_type, depth + 1)
		} else {
			_check_deferred_conditional_branches(c, file_id, return_type, depth + 1)
		}
	}
}

@(private = "file")
_check_branch_type_literal :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	n: ^ast.Ts_Type_Literal,
	in_branch: bool,
	depth: int = 0,
) {
	if c.oom || c.file_aborted || c.store.budget_exceeded || depth >= MAX_EVAL_DEPTH {
		return
	}
	for mem_sig in n.members {
		if c.oom || c.file_aborted || c.store.budget_exceeded {
			return
		}
		switch s in mem_sig {
		case ^ast.Ts_Property_Signature:
			if s != nil && s.type_annotation != nil {
				if in_branch {
					_check_branch_type_node(c, file_id, s.type_annotation, depth + 1)
				} else {
					_check_deferred_conditional_branches(c, file_id, s.type_annotation, depth + 1)
				}
			}
		case ^ast.Ts_Method_Signature:
			if s != nil {
				_check_branch_fn_parts(c, file_id, s.type_parameters, s.this_param, s.params, s.return_type, in_branch, depth + 1)
			}
		case ^ast.Ts_Call_Signature_Declaration:
			if s != nil {
				_check_branch_fn_parts(c, file_id, s.type_parameters, s.this_param, s.params, s.return_type, in_branch, depth + 1)
			}
		case ^ast.Ts_Construct_Signature_Declaration:
			if s != nil {
				_check_branch_fn_parts(c, file_id, s.type_parameters, nil, s.params, s.return_type, in_branch, depth + 1)
			}
		case ^ast.Ts_Index_Signature:
			if s != nil {
				for p in s.parameters {
					if p != nil && p.type_annotation != nil {
						if in_branch {
							_check_branch_type_node(c, file_id, p.type_annotation, depth + 1)
						} else {
							_check_deferred_conditional_branches(c, file_id, p.type_annotation, depth + 1)
						}
					}
				}
				if s.type_annotation != nil {
					if in_branch {
						_check_branch_type_node(c, file_id, s.type_annotation, depth + 1)
					} else {
						_check_deferred_conditional_branches(c, file_id, s.type_annotation, depth + 1)
					}
				}
			}
		}
	}
}

@(private = "file")
_check_branch_mapped_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	n: ^ast.Ts_Mapped_Type,
	in_branch: bool,
	depth: int = 0,
) {
	if n == nil || c.oom || c.file_aborted || c.store.budget_exceeded || depth >= MAX_EVAL_DEPTH {
		return
	}
	if n.type_parameter != nil && n.type_parameter.constraint != nil {
		if in_branch {
			_check_branch_type_node(c, file_id, n.type_parameter.constraint, depth + 1)
		} else {
			_check_deferred_conditional_branches(c, file_id, n.type_parameter.constraint, depth + 1)
		}
	}
	if n.name_type != nil {
		if in_branch {
			_check_branch_type_node(c, file_id, n.name_type, depth + 1)
		} else {
			_check_deferred_conditional_branches(c, file_id, n.name_type, depth + 1)
		}
	}
	if n.type_annotation == nil {
		return
	}
	// Outside a conditional branch, skip all type-store work if `type_annotation` contains no conditional.
	if !in_branch && !_type_node_contains_conditional(n.type_annotation) {
		return
	}

	// Tighten local mapped key `K` inside `type_annotation` via a scoped `Cond_Flow_Entry`
	// (`Substitution(K, new_con)`) — NEVER mutating `Type_Param_Data.constraint` in place!
	pushed_flow := false
	saved_active := c.cond_flow_active_len
	defer if pushed_flow {
		_ = pop(&c.cond_flow_substs)
		c.cond_flow_active_len = saved_active
	}
	if n.type_parameter != nil && n.type_parameter.constraint != nil {
		saved_d := c.diags
		c.diags = nil
		tp_id := _get_or_make_type_param(c, file_id, n.type_parameter)
		c.diags = saved_d
		if tpd := ct.store_type_param(&c.store, tp_id); tpd != nil {
			orig_con := tpd.constraint
			new_con := orig_con

			if in_branch && c.cond_flow_active_len > 0 {
				saved_d2 := c.diags
				c.diags = nil
				flow_con := get_type_from_type_node(c, file_id, n.type_parameter.constraint)
				c.diags = saved_d2
				if flow_con != ct.TYPE_NONE && flow_con != ct.TYPE_ERROR {
					new_con = flow_con
				}
			}

			if n.name_type == nil {
				if op, is_op := _unwrap_paren_type_ast_tn(n.type_parameter.constraint).(^ast.Ts_Type_Operator); is_op && op != nil && op.op == .Keyof {
					saved_d3 := c.diags
					c.diags = nil
					hom_src := get_type_from_type_node(c, file_id, op.type_annotation)
					c.diags = saved_d3
					if hom_src != ct.TYPE_NONE {
						hk := ct.store_kind(&c.store, hom_src)
						src_con := ct.TYPE_NONE
						if hk == .Type_Parameter {
							src_con = get_type_param_constraint(c, hom_src)
						} else if hk == .Substitution {
							src_con = get_base_constraint_type(c, hom_src)
						}
						if src_con != ct.TYPE_NONE && _is_all_array_or_tuple_type(c, src_con, 0) {
							num_str := _make_numeric_string_template_type(c)
							arr_keys, _ := ct.make_union2(&c.store, ct.TYPE_NUMBER, num_str)
							if new_con != ct.TYPE_NONE {
								new_con, _ = ct.make_intersection2(&c.store, new_con, arr_keys)
							} else {
								new_con = arr_keys
							}
						}
					}
				}
			}

			if new_con != orig_con && new_con != ct.TYPE_NONE {
				entry := Cond_Flow_Entry{
					file_id      = file_id,
					check_kind   = .Type_Parameter,
					check_type   = tp_id,
					check_done   = true,
					extends_type = new_con,
					extends_done = true,
				}
				if _, a_err := append(&c.cond_flow_substs, entry); a_err == nil {
					c.cond_flow_active_len = len(c.cond_flow_substs)
					pushed_flow = true
				}
			}
		}
	}

	if in_branch {
		_check_branch_type_node(c, file_id, n.type_annotation, depth + 1)
	} else {
		_check_deferred_conditional_branches(c, file_id, n.type_annotation, depth + 1)
	}
}

@(private = "file")
_check_branch_type_ref :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	ref: ^ast.Ts_Type_Reference,
	depth: int = 0,
) {
	if ref == nil || c.oom || c.file_aborted || c.store.budget_exceeded || depth >= MAX_EVAL_DEPTH {
		return
	}
	// Recursively check all type arguments first (bottom-up).
	if ref.type_arguments != nil {
		for arg in ref.type_arguments.params {
			if c.oom || c.file_aborted || c.store.budget_exceeded {
				return
			}
			_check_branch_type_node(c, file_id, arg, depth + 1)
		}
	}

	sym_id, found := _resolve_type_name(c, file_id, ref.id, ast.ts_type_ref_name(ref))
	if !found || sym_id == binder.SYMBOL_ID_NONE {
		if ref.qualified == nil {
			if atom, a_ok := lookup_pb_atom(c, ref.ident.name); a_ok {
				val_sym := binder.resolve_name(c.pb, file_id, ref.id, atom, binder.SYMBOL_VALUE_MASK)
				if val_sym != binder.SYMBOL_ID_NONE {
					emit_diag(c, file_id, ref.span, diag.DIAG_T_VALUE_ONLY_TYPE, "value_used_as_type", "type", ref.ident.name)
					return
				}
			}
			emit_diag(c, file_id, ref.span, diag.DIAG_T_CANNOT_FIND_NAME, "cannot_find_type", "type name", ref.ident.name)
		} else {
			emit_diag(c, file_id, ref.span, diag.DIAG_T_CANNOT_FIND_NAME, "cannot_find_type", "type name", "")
		}
		return
	}

	sym_id = _resolve_type_alias_target(c, sym_id)
	sym := binder.get_symbol(c.pb, sym_id)
	if sym == nil {
		return
	}
	// Unresolved import alias (e.g. missing module or shorthand ambient module): bail out
	// without emitting cascading `T3143 type_not_generic`.
	if (.Alias in sym.flags) && (sym.flags & binder.SYMBOL_TYPE_MASK) == {} {
		return
	}

	if (.Alias not_in sym.flags) &&
	   (sym.flags & binder.SYMBOL_TYPE_MASK) == {} &&
	   (sym.flags & binder.SYMBOL_VALUE_MASK) != {} {
		name_str := ref.ident.name if ref.qualified == nil else (ref.qualified.right.name if ref.qualified.right != nil else "")
		emit_diag(c, file_id, ref.span, diag.DIAG_T_VALUE_ONLY_TYPE, "value_used_as_type", "type", name_str)
		return
	}

	// Intrinsic string-mapping / NoInfer / BuiltinIteratorReturn aliases: check arity & `arg <: string` WITHOUT calling `_eval_string_mapping`!
	if .Type_Alias in sym.flags && _is_intrinsic_type_alias(c, sym) {
		if sym.name == c.atom_builtin_iterator_return {
			if ref.type_arguments != nil && len(ref.type_arguments.params) > 0 {
				emit_diag(c, file_id, ref.span, diag.DIAG_T_TYPE_ARG_COUNT, "type_not_generic", "0 type arguments", "")
			}
			return
		}
		if ref.type_arguments == nil || len(ref.type_arguments.params) != 1 {
			emit_diag(c, file_id, ref.span, diag.DIAG_T_TYPE_ARG_COUNT, "type_arg_count_mismatch")
			return
		}
		if sym.name == c.atom_uppercase || sym.name == c.atom_lowercase ||
			sym.name == c.atom_capitalize || sym.name == c.atom_uncapitalize {
			arg_node := ref.type_arguments.params[0]
			if _is_trivially_string_ast(arg_node) {
				return
			}
			saved_diags := c.diags
			c.diags = nil
			arg0 := get_type_from_type_node(c, file_id, arg_node)
			c.diags = saved_diags
			if unwrapped := _unwrap_paren_type_ast_tn(arg_node); unwrapped != nil {
				if inf, is_inf := unwrapped.(^ast.Ts_Infer_Type); is_inf && inf != nil && inf.type_parameter != nil && inf.type_parameter.constraint == nil {
					if tp := ct.store_type_param(&c.store, arg0); tp != nil {
						if tp.constraint == ct.TYPE_NONE {
							tp.constraint = ct.TYPE_STRING
						} else if tp.constraint != ct.TYPE_STRING {
							narrowed, _ := ct.make_intersection2(&c.store, tp.constraint, ct.TYPE_STRING)
							if tp2 := ct.store_type_param(&c.store, arg0); tp2 != nil {
								tp2.constraint = narrowed
							}
						}
					}
					return
				}
			}
			_check_string_mapping_arg_constraint(c, file_id, ast.ts_type_span(arg_node), arg0)
		}
		return
	}

	// Generic or non-generic Type Alias: validate arity & constraints WITHOUT calling `_instantiate_type_alias_body`!
	if .Type_Alias in sym.flags {
		decl_node, decl_file := _find_type_alias_decl(c, sym)
		if decl_node == nil {
			return
		}
		if decl_node.type_parameters == nil || len(decl_node.type_parameters.params) == 0 {
			if ref.type_arguments != nil && len(ref.type_arguments.params) > 0 {
				saved_diags := c.diags
				c.diags = nil
				base_t := get_declared_type_of_symbol(c, sym.id)
				c.diags = saved_diags
				if base_t != ct.TYPE_ERROR {
					emit_diag(c, file_id, ref.span, diag.DIAG_T_TYPE_ARG_COUNT, "type_not_generic")
				}
			}
			return
		}
		tp_stack: [8]ct.Type_Id = ---
		tparams: []ct.Type_Id
		tp_heap: bool
		{
			saved_diags := c.diags
			saved_active := c.cond_flow_active_len
			saved_contra := c.cond_flow_contravariant
			c.diags = nil
			c.cond_flow_active_len = 0
			c.cond_flow_contravariant = false
			defer {
				c.diags = saved_diags
				c.cond_flow_active_len = saved_active
				c.cond_flow_contravariant = saved_contra
			}
			tparams, tp_heap = _resolve_type_param_list_buf(c, decl_file, decl_node.type_parameters, tp_stack[:])
		}
		defer if tp_heap {
			delete(tparams, c.heap_alloc)
		}
		_check_branch_type_arg_constraints(c, file_id, ref.span, tparams, ref.type_arguments)
		return
	}

	// Generic or non-generic Interface / Class / Type Parameter / Enum:
	if (.Interface in sym.flags) || (.Class in sym.flags) {
		saved_diags := c.diags
		c.diags = nil
		base_type := get_declared_type_of_symbol(c, sym_id)
		c.diags = saved_diags
		if base_type == ct.TYPE_NONE || base_type == ct.TYPE_ERROR || base_type == ct.TYPE_ANY {
			return
		}
		base_obj := ct.store_object(&c.store, base_type)
		base_tparams := ct.object_type_params(&c.store, base_obj)
		if base_obj != nil && len(base_tparams) > 0 {
			tp_stack: [8]ct.Type_Id = ---
			tparams, tp_heap := _stack_or_heap_copy(base_tparams, tp_stack[:], c.heap_alloc)
			defer if tp_heap {
				delete(tparams, c.heap_alloc)
			}
			_check_branch_type_arg_constraints(c, file_id, ref.span, tparams, ref.type_arguments)
			return
		}
	}

	if ref.type_arguments != nil && len(ref.type_arguments.params) > 0 {
		emit_diag(c, file_id, ref.span, diag.DIAG_T_TYPE_ARG_COUNT, "type_not_generic", "0 type arguments", "")
	}
}

@(private = "file")
_check_branch_type_arg_constraints :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	span: sp.Span,
	tparams: []ct.Type_Id,
	ta_node: ^ast.Ts_Type_Parameter_Instantiation,
) {
	if c == nil || c.oom || c.file_aborted || c.store.budget_exceeded {
		return
	}
	provided := len(ta_node.params) if ta_node != nil else 0
	min_required := 0
	for tp_id in tparams {
		tp := ct.store_type_param(&c.store, tp_id)
		if tp == nil || (tp.default_type == ct.TYPE_NONE && !tp.has_default) {
			min_required += 1
		}
	}
	if provided < min_required || provided > len(tparams) {
		emit_diag(c, file_id, span, diag.DIAG_T_TYPE_ARG_COUNT, "type_arg_count_mismatch", "valid type argument count", "")
		return
	}

	// Fast exit: if NO provided type parameter has a non-trivial constraint -> 0 evals, 0 instantiations!
	any_con := false
	any_dep_con := false
	for i in 0 ..< provided {
		raw_con := get_type_param_constraint(c, tparams[i])
		if raw_con != ct.TYPE_NONE && raw_con != ct.TYPE_ANY && raw_con != ct.TYPE_UNKNOWN {
			any_con = true
			if could_contain_type_variables(c, raw_con) {
				any_dep_con = true
			}
		}
	}
	if !any_con {
		return
	}

	// Independent constraints fast path: evaluate ONLY the constrained arguments!
	if !any_dep_con {
		for i in 0 ..< provided {
			if c.oom || c.file_aborted || c.store.budget_exceeded {
				return
			}
			raw_con := get_type_param_constraint(c, tparams[i])
			if raw_con == ct.TYPE_NONE || raw_con == ct.TYPE_ANY || raw_con == ct.TYPE_UNKNOWN {
				continue
			}
			arg_node := ta_node.params[i]
			arg_t: ct.Type_Id
			{
				saved_diags := c.diags
				c.diags = nil
				defer c.diags = saved_diags
				arg_t = get_type_from_type_node(c, file_id, arg_node)
			}
			if arg_t == ct.TYPE_ERROR || arg_t == ct.TYPE_ANY {
				continue
			}
			if infer_n, is_infer := _unwrap_paren_type_ast_tn(arg_node).(^ast.Ts_Infer_Type); is_infer {
				has_explicit_con := infer_n != nil && infer_n.type_parameter != nil && infer_n.type_parameter.constraint != nil
				if !has_explicit_con {
					if infer_tp := ct.store_type_param(&c.store, arg_t); infer_tp != nil && raw_con != arg_t {
						if infer_tp.constraint == ct.TYPE_NONE {
							infer_tp.constraint = raw_con
						} else if infer_tp.constraint != raw_con {
							narrowed, _ := ct.make_intersection2(&c.store, infer_tp.constraint, raw_con)
							if infer_tp2 := ct.store_type_param(&c.store, arg_t); infer_tp2 != nil {
								infer_tp2.constraint = narrowed
							}
						}
					}
					continue
				}
			}
			check_con := get_type_with_this_argument(c, raw_con, arg_t)
			if !is_type_assignable_to(c, arg_t, check_con) {
				emit_assign_error(c, file_id, ast.ts_type_span(arg_node), diag.DIAG_T_TYPE_ARG_CONSTRAINT, arg_t, check_con, "type_arg_constraint")
			}
		}
		return
	}

	// Dependent constraints (e.g. `K extends keyof T`): evaluate ONLY args & defaults referenced by constraints.
	args_stack: [8]ct.Type_Id = ---
	args, args_heap := _stack_or_heap_alloc(ct.Type_Id, args_stack[:], len(tparams), c.heap_alloc)
	if len(args) != len(tparams) {
		return
	}
	defer if args_heap {
		delete(args, c.heap_alloc)
	}

	// Compute needed parameter bitmask in a single pass over constrained parameters (O(1) bit ops for <= 64 params).
	needed_mask: u64 = 0
	all_needed := len(tparams) > 64
	if !all_needed {
		for i in 0 ..< provided {
			rc := get_type_param_constraint(c, tparams[i])
			if rc != ct.TYPE_NONE && rc != ct.TYPE_ANY && rc != ct.TYPE_UNKNOWN {
				needed_mask |= u64(1) << u64(i)
				if could_contain_type_variables(c, rc) {
					needed_mask |= _collect_mentioned_tparam_mask_tn(c, rc, tparams, 0)
				}
			}
		}
	}
	need_defaults := provided < len(tparams) && (all_needed || (needed_mask & ~((u64(1) << u64(provided)) - 1)) != 0)

	hits_before := c.instantiation_limit_hits
	aborted := false
	{
		saved_diags := c.diags
		c.diags = nil
		defer c.diags = saved_diags
		for j in 0 ..< provided {
			if _should_abort_instantiation(c, hits_before) {
				aborted = true
				break
			}
			if !all_needed && !need_defaults && (needed_mask & (u64(1) << u64(j))) == 0 {
				args[j] = tparams[j]
				continue
			}
			args[j] = get_type_from_type_node(c, file_id, ta_node.params[j])
		}
		if !aborted {
			if need_defaults {
				for i in provided ..< len(tparams) {
					tp := ct.store_type_param(&c.store, tparams[i])
					def_t := tp.default_type if tp != nil else ct.TYPE_ANY
					if i > 0 && def_t != ct.TYPE_NONE {
						dm, _ := ct.make_array_mapper(&c.store, tparams[:i], args[:i])
						def_t = instantiate_type(c, def_t, dm)
					}
					args[i] = def_t
				}
			} else {
				for i in provided ..< len(tparams) {
					args[i] = tparams[i]
				}
			}
		}
	}
	if aborted {
		return
	}

	mapper, _ := ct.make_array_mapper(&c.store, tparams, args)
	for i in 0 ..< provided {
		raw_con := get_type_param_constraint(c, tparams[i])
		if raw_con == ct.TYPE_NONE || raw_con == ct.TYPE_ANY || raw_con == ct.TYPE_UNKNOWN ||
			args[i] == ct.TYPE_ERROR || args[i] == ct.TYPE_ANY {
			continue
		}
		inst_con := instantiate_type(c, raw_con, mapper)
		arg_node := ta_node.params[i]
		if infer_n, is_infer := _unwrap_paren_type_ast_tn(arg_node).(^ast.Ts_Infer_Type); is_infer {
			has_explicit_con := infer_n != nil && infer_n.type_parameter != nil && infer_n.type_parameter.constraint != nil
			if !has_explicit_con {
				if infer_tp := ct.store_type_param(&c.store, args[i]); infer_tp != nil &&
					inst_con != ct.TYPE_NONE && inst_con != args[i] &&
					!_constraint_mentions_any_infer_arg(c, inst_con, ta_node, args) {
					if infer_tp.constraint == ct.TYPE_NONE {
						infer_tp.constraint = inst_con
					} else if infer_tp.constraint != inst_con {
						narrowed, _ := ct.make_intersection2(&c.store, infer_tp.constraint, inst_con)
						if infer_tp2 := ct.store_type_param(&c.store, args[i]); infer_tp2 != nil {
							infer_tp2.constraint = narrowed
						}
					}
				}
				continue
			}
		}
		check_con := get_type_with_this_argument(c, inst_con, args[i])
		if !is_type_assignable_to(c, args[i], check_con) {
			emit_assign_error(c, file_id, ast.ts_type_span(arg_node), diag.DIAG_T_TYPE_ARG_CONSTRAINT, args[i], check_con, "type_arg_constraint")
		}
	}
}

@(private = "package", require_results)
_constraint_mentions_any_infer_arg :: proc(
	c: ^Checker,
	con: ct.Type_Id,
	ta_node: ^ast.Ts_Type_Parameter_Instantiation,
	args: []ct.Type_Id,
) -> bool {
	if ta_node == nil || con == ct.TYPE_NONE || len(ta_node.params) == 0 {
		return false
	}
	inf_stack: [16]ct.Type_Id = ---
	inf_buf, inf_heap := _stack_or_heap_alloc(ct.Type_Id, inf_stack[:], len(ta_node.params), c.heap_alloc)
	defer if inf_heap {
		delete(inf_buf, c.heap_alloc)
	}
	if len(inf_buf) != len(ta_node.params) {
		return false
	}
	inf_n := 0
	for p, idx in ta_node.params {
		if idx >= len(args) {
			break
		}
		if _, is_inf := _unwrap_paren_type_ast_tn(p).(^ast.Ts_Infer_Type); is_inf {
			inf_buf[inf_n] = args[idx]
			inf_n += 1
		}
	}
	if inf_n == 0 {
		return false
	}
	return _type_mentions_any_in_slice_tn(c, con, inf_buf[:inf_n], 0)
}

@(private = "file", require_results)
_collect_mentioned_tparam_mask_tn :: proc(c: ^Checker, id: ct.Type_Id, targets: []ct.Type_Id, depth: int) -> u64 {
	if id == ct.TYPE_NONE || depth >= 10 {
		return 0
	}
	mask: u64 = 0
	for t, idx in targets {
		if id == t {
			return u64(1) << u64(idx)
		}
	}
	#partial switch ct.store_kind(&c.store, id) {
	case .Union:
		if u := ct.store_union(&c.store, id); u != nil {
			for m in u.types {
				mask |= _collect_mentioned_tparam_mask_tn(c, m, targets, depth + 1)
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, id); inter != nil {
			for m in inter.types {
				mask |= _collect_mentioned_tparam_mask_tn(c, m, targets, depth + 1)
			}
		}
	case .Tuple:
		if tup := ct.store_tuple(&c.store, id); tup != nil {
			for el in tup.elem_types {
				mask |= _collect_mentioned_tparam_mask_tn(c, el, targets, depth + 1)
			}
		}
	case .Object:
		if obj := ct.store_object(&c.store, id); obj != nil {
			for a in ct.object_type_args(&c.store, obj) {
				mask |= _collect_mentioned_tparam_mask_tn(c, a, targets, depth + 1)
			}
		}
	case .Index:
		if ix := ct.store_index_type(&c.store, id); ix != nil {
			mask |= _collect_mentioned_tparam_mask_tn(c, ix.target, targets, depth + 1)
		}
	case .Indexed_Access:
		if ia := ct.store_indexed_access(&c.store, id); ia != nil {
			mask |= _collect_mentioned_tparam_mask_tn(c, ia.object_type, targets, depth + 1)
			mask |= _collect_mentioned_tparam_mask_tn(c, ia.index_type, targets, depth + 1)
		}
	case .Template_Literal:
		if tpl := ct.store_template_literal(&c.store, id); tpl != nil {
			for t in tpl.types {
				mask |= _collect_mentioned_tparam_mask_tn(c, t, targets, depth + 1)
			}
		}
	case .String_Mapping:
		if sm := ct.store_string_mapping(&c.store, id); sm != nil {
			mask |= _collect_mentioned_tparam_mask_tn(c, sm.target, targets, depth + 1)
		}
	case .Substitution:
		if sub := ct.store_substitution(&c.store, id); sub != nil {
			mask |= _collect_mentioned_tparam_mask_tn(c, sub.base_type, targets, depth + 1)
			mask |= _collect_mentioned_tparam_mask_tn(c, sub.constraint, targets, depth + 1)
		}
	case .Mapped:
		if md := ct.store_mapped(&c.store, id); md != nil {
			mask |= _collect_mentioned_tparam_mask_tn(c, md.constraint_type, targets, depth + 1)
			mask |= _collect_mentioned_tparam_mask_tn(c, md.template_type, targets, depth + 1)
		}
	case .Conditional:
		if cd := ct.store_conditional(&c.store, id); cd != nil {
			mask |= _collect_mentioned_tparam_mask_tn(c, cd.check_type, targets, depth + 1)
			mask |= _collect_mentioned_tparam_mask_tn(c, cd.extends_type, targets, depth + 1)
		}
	}
	return mask
}

@(private = "file", require_results)
_type_mentions_any_in_slice_tn :: proc(c: ^Checker, id: ct.Type_Id, targets: []ct.Type_Id, depth: int) -> bool {
	if id == ct.TYPE_NONE || depth >= 10 {
		return false
	}
	for t in targets {
		if id == t {
			return true
		}
	}
	#partial switch ct.store_kind(&c.store, id) {
	case .Union:
		if u := ct.store_union(&c.store, id); u != nil {
			for m in u.types {
				if _type_mentions_any_in_slice_tn(c, m, targets, depth + 1) {
					return true
				}
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, id); inter != nil {
			for m in inter.types {
				if _type_mentions_any_in_slice_tn(c, m, targets, depth + 1) {
					return true
				}
			}
		}
	case .Tuple:
		if tup := ct.store_tuple(&c.store, id); tup != nil {
			for el in tup.elem_types {
				if _type_mentions_any_in_slice_tn(c, el, targets, depth + 1) {
					return true
				}
			}
		}
	case .Object:
		if obj := ct.store_object(&c.store, id); obj != nil {
			for a in ct.object_type_args(&c.store, obj) {
				if _type_mentions_any_in_slice_tn(c, a, targets, depth + 1) {
					return true
				}
			}
		}
	case .Index:
		if ix := ct.store_index_type(&c.store, id); ix != nil {
			return _type_mentions_any_in_slice_tn(c, ix.target, targets, depth + 1)
		}
	case .Indexed_Access:
		if ia := ct.store_indexed_access(&c.store, id); ia != nil {
			return _type_mentions_any_in_slice_tn(c, ia.object_type, targets, depth + 1) ||
				_type_mentions_any_in_slice_tn(c, ia.index_type, targets, depth + 1)
		}
	case .Template_Literal:
		if tpl := ct.store_template_literal(&c.store, id); tpl != nil {
			for t in tpl.types {
				if _type_mentions_any_in_slice_tn(c, t, targets, depth + 1) {
					return true
				}
			}
		}
	case .String_Mapping:
		if sm := ct.store_string_mapping(&c.store, id); sm != nil {
			return _type_mentions_any_in_slice_tn(c, sm.target, targets, depth + 1)
		}
	case .Substitution:
		if sub := ct.store_substitution(&c.store, id); sub != nil {
			return _type_mentions_any_in_slice_tn(c, sub.base_type, targets, depth + 1) ||
				_type_mentions_any_in_slice_tn(c, sub.constraint, targets, depth + 1)
		}
	case .Mapped:
		if md := ct.store_mapped(&c.store, id); md != nil {
			return _type_mentions_any_in_slice_tn(c, md.constraint_type, targets, depth + 1) ||
				_type_mentions_any_in_slice_tn(c, md.template_type, targets, depth + 1)
		}
	case .Conditional:
		if cd := ct.store_conditional(&c.store, id); cd != nil {
			return _type_mentions_any_in_slice_tn(c, cd.check_type, targets, depth + 1) ||
				_type_mentions_any_in_slice_tn(c, cd.extends_type, targets, depth + 1)
		}
	}
	return false
}
