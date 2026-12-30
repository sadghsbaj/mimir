#+vet explicit-allocators
// Type-level complexity caps, keyof, indexed-access, variadic tuple, reduced intersections, and helpers.
package checker

import "core:math"
import "core:mem"
import "core:strconv"
import "mimir:ast"
import "mimir:diag"
import sp "mimir:span"
import "mimir:str"
import binder "mimir_check:binder"
import ct "mimir_check:types"

// Hard non-termination & complexity caps for type-level evaluation.
INSTANTIATION_DEPTH_LIMIT :: 50
TAIL_RECURSION_CAP :: 1000
TEMPLATE_CROSS_PRODUCT_CAP :: 100_000
TUPLE_DISTRIBUTION_CAP :: 256
MAX_TUPLE_ELEMENTS :: 10_000
MAX_TEMPLATE_STRING_BYTES :: 262_144
MAX_TEMPLATE_EXPANSION_BYTES :: 4 * 1024 * 1024
MAX_TEMPLATE_LITERAL_PLACEHOLDERS :: 512
MAX_MAPPED_OBJECT_PROPS :: 16_384
MAX_MAPPED_EVAL_DEPTH :: 16
MAX_RECURSIVE_MAPPED_EVAL_DEPTH :: 2
MAX_CHECKER_TYPES :: 1_000_000
MAX_CHECKER_BYTES :: uint(512 * mem.Megabyte)

@(private = "package")
_abort_file_complexity :: proc(c: ^Checker, span: sp.Span, tag: string) {
	if c == nil {
		return
	}
	c.file_aborted = true
	if c.diags == nil || c.file_abort_diag_emitted {
		return
	}
	c.file_abort_diag_emitted = true
	c.complexity_limit_emitted = true
	c.file_had_complexity_error = true
	emit_diag(
		c,
		c.cur_file,
		span,
		diag.DIAG_T_TYPE_COMPLEXITY_LIMIT,
		tag,
		"",
		"",
		"type instantiation is excessively deep and possibly infinite",
	)
}

@(private = "package")
_emit_complexity_limit_once :: proc(c: ^Checker, span: sp.Span, tag: string) {
	if c == nil || c.diags == nil || c.complexity_limit_emitted || c.file_abort_diag_emitted {
		return
	}
	c.complexity_limit_emitted = true
	c.file_had_complexity_error = true
	emit_diag(
		c,
		c.cur_file,
		span,
		diag.DIAG_T_TYPE_COMPLEXITY_LIMIT,
		tag,
		"",
		"",
		"type instantiation is excessively deep and possibly infinite",
	)
}

@(private = "package", require_results)
_bump_instantiation_budget :: proc(c: ^Checker, span: sp.Span = {}) -> bool {
	if c == nil {
		return true
	}
	if c.oom || c.file_aborted || c.store.budget_exceeded {
		if c.store.budget_exceeded && !c.oom {
			c.oom = true
			_emit_complexity_limit_once(c, span, "checker_memory_limit")
		}
		c.instantiation_limit_hits += 1
		return false
	}
	c.instantiation_count += 1
	c.file_instantiation_count += 1
	if c.file_instantiation_count > FILE_INSTANTIATION_BUDGET {
		c.instantiation_limit_hits += 1
		_abort_file_complexity(c, span, "file_instantiation_budget_limit")
		return false
	}
	if c.instantiation_count > INSTANTIATION_COUNT_BUDGET {
		c.instantiation_limit_hits += 1
		_emit_complexity_limit_once(c, span, "instantiation_budget_limit")
		return false
	}
	if (c.file_instantiation_count & 4095) == 0 {
		max_types := int(c.store.max_types) if c.store.max_types > 0 else MAX_CHECKER_TYPES
		max_bytes := c.store.max_bytes if c.store.max_bytes > 0 else MAX_CHECKER_BYTES
		if ct.store_type_count(&c.store) > max_types || checker_estimated_bytes(c) > max_bytes {
			c.oom = true
			c.store.budget_exceeded = true
			c.instantiation_limit_hits += 1
			_emit_complexity_limit_once(c, span, "checker_memory_limit")
			return false
		}
	}
	return true
}

// =============================================================================
// `keyof T` Evaluation
// =============================================================================

// Evaluate `keyof T` concretely when possible, or return a deferred `Index` type.
@(require_results)
eval_keyof_type :: proc(c: ^Checker, target_in: ct.Type_Id) -> ct.Type_Id {
	if c == nil || target_in == ct.TYPE_NONE {
		return ct.TYPE_NEVER
	}
	if !_bump_instantiation_budget(c) {
		return ct.TYPE_ERROR
	}
	// Preserve narrowing `Substitution(X, C)` constraints on instantiable operands so
	// deferred `keyof Substitution(T, readonly unknown[])` keeps its narrowed constraint!
	target := _unwrap_indexed_access_operand(c, target_in)
	if cached, hit := _steady_type_map_get(&c.index_type_memo, target); hit {
		return cached
	}
	hits_before := c.instantiation_limit_hits
	res := _eval_keyof_type_uncached(c, target)
	if _can_steady_cache(c, hits_before) && res != ct.TYPE_ERROR && res != ct.TYPE_NONE {
		th := ct.store_header(&c.store, target)
		can_cache := th != nil && (th.kind != .Object || (.Members_Resolved in th.object_flags))
		if !can_cache && th != nil && th.kind == .Object && (.Reference in th.object_flags) {
			if robj := ct.store_object(&c.store, target); robj != nil && robj.target != ct.TYPE_NONE {
				if rth := ct.store_header(&c.store, robj.target); rth != nil && (.Members_Resolved in rth.object_flags) {
					can_cache = true
				}
			}
		}
		if can_cache {
			_steady_type_map_put(&c.index_type_memo, target, res)
		}
	}
	return res
}

@(private = "file", require_results)
_eval_keyof_type_uncached :: proc(c: ^Checker, target: ct.Type_Id) -> ct.Type_Id {
	h := ct.store_header(&c.store, target)
	if h == nil {
		return ct.TYPE_NEVER
	}
	if .Error_Flag in h.flags {
		return ct.TYPE_ERROR
	}
	// In TypeScript, both `keyof any` and `keyof never` produce `string | number | symbol`.
	if (.Any in h.flags) || (.Never in h.flags) {
		return _make_property_key_union(c)
	}
	if (.Unknown in h.flags) || (.Void in h.flags) || (.Null in h.flags) || (.Undefined in h.flags) {
		return ct.TYPE_NEVER
	}

	if h.kind == .Mapped {
		// Per TypeScript (`getIndexTypeForMappedType`): `keyof { [P in C]: V }` (without `as` remapping)
		// simplifies directly via `C` even if `resolved_object` was already materialized — preserving
		// `keyof Record<string, V> == string`, `keyof Readonly<Record<string, V>> == string`,
		// and `keyof Record<any, any> == any`!
		if md := ct.store_mapped(&c.store, target); md != nil && md.name_type == ct.TYPE_NONE && md.constraint_type != ct.TYPE_NONE {
			data := md^
			if data.constraint_type == ct.TYPE_ANY {
				return ct.TYPE_ANY
			}
			if idx := ct.store_index_type(&c.store, data.constraint_type); idx != nil {
				hs := _unwrap_algebra_wrapper(c, _mapped_resolve_index_target(c, data, idx.target))
				hk := ct.store_kind(&c.store, hs)
				if (hk == .Object || hk == .Mapped) && !_is_instantiable_type(c, hs) {
					return eval_keyof_type(c, hs)
				}
			} else if con_keys, ok := _keyof_concrete_mapped_constraint(c, data.constraint_type); ok {
				return con_keys
			}
		}
		resolved := eval_mapped_type(c, target)
		if resolved != target && resolved != ct.TYPE_NONE {
			return eval_keyof_type(c, resolved)
		}
		// `keyof { [P in C]: V }` (without `as` key remapping) simplifies directly to `C`!
		// With `as NameType` remapping, defer `Index(target)` so generic instantiations
		// evaluate `as NameType` per-key (`RequiredKeysOf<PartialObj> == "b"`), while
		// `_get_base_constraint_type_depth(.Index)` computes the upper-bound constraint `N[P := C]`!
		if md := ct.store_mapped(&c.store, target); md != nil && md.name_type == ct.TYPE_NONE && md.constraint_type != ct.TYPE_NONE {
			con := md.constraint_type
			if con == ct.TYPE_ANY {
				return ct.TYPE_ANY
			}
			if con != target {
				return con
			}
		}
		idx, _ := ct.make_index_type(&c.store, target)
		return idx
	}

	if h.kind == .Conditional {
		resolved := eval_conditional_type(c, target)
		if resolved != target && resolved != ct.TYPE_NONE {
			return eval_keyof_type(c, resolved)
		}
		idx, _ := ct.make_index_type(&c.store, target)
		return idx
	}

	if (h.flags & ct.TYPE_FLAGS_INSTANTIABLE) != {} {
		idx, _ := ct.make_index_type(&c.store, target)
		return idx
	}

	// Unions: `keyof (A | B) = (keyof A) & (keyof B)`.
	if h.kind == .Union {
		u := ct.store_union(&c.store, target)
		if u == nil || len(u.types) == 0 {
			return ct.TYPE_NEVER
		}
		m_stack: [16]ct.Type_Id = ---
		members, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
		if len(members) != len(u.types) {
			return ct.TYPE_ERROR
		}
		defer if m_heap {
			delete(members, c.heap_alloc)
		}

		p_stack: [16]ct.Type_Id = ---
		parts, p_heap := _stack_or_heap_alloc(ct.Type_Id, p_stack[:], len(members), c.heap_alloc)
		if len(parts) != len(members) {
			return ct.TYPE_ERROR
		}
		defer if p_heap {
			delete(parts, c.heap_alloc)
		}
		for m, i in members {
			parts[i] = eval_keyof_type(c, m)
		}
		// Boolean absorption law (`A & (A | B) == A`): drop superset union parts
		// (prevents `keyof ((T & object) | (T & object & any[]))` from exploding
		// `keyof T & (keyof T | number | "at" | ...)` into 40 redundant intersections!).
		kept_len := 0
		for i in 0 ..< len(parts) {
			pi := parts[i]
			if pi == ct.TYPE_NEVER {
				return ct.TYPE_NEVER
			}
			absorbed := false
			if ct.store_kind(&c.store, pi) == .Union {
				if pu := ct.store_union(&c.store, pi); pu != nil {
					for j in 0 ..< len(parts) {
						if i == j {
							continue
						}
						pj := parts[j]
						if ct.store_kind(&c.store, pj) == .Union {
							continue
						}
						for um in pu.types {
							if um == pj {
								absorbed = true
								break
							}
						}
						if absorbed {
							break
						}
					}
				}
			}
			if !absorbed {
				parts[kept_len] = pi
				kept_len += 1
			}
		}
		if kept_len == 0 {
			return ct.TYPE_NEVER
		}
		if kept_len == 1 {
			return parts[0]
		}
		// Fold pairwise so disjoint key unions collapse to `never` immediately instead of
		// multiplying all union cardinalities together and overflowing `MAX_UNION_CONSTITUENTS`.
		acc := parts[0]
		for i in 1 ..< kept_len {
			acc, _ = ct.make_intersection2(&c.store, acc, parts[i])
			if acc == ct.TYPE_NEVER {
				return ct.TYPE_NEVER
			}
		}
		return acc
	}

	// Intersections: `keyof (A & B) = (keyof A) | (keyof B)`.
	if h.kind == .Intersection {
		inter := ct.store_intersection(&c.store, target)
		if inter == nil || len(inter.types) == 0 {
			return ct.TYPE_NEVER
		}
		m_stack: [16]ct.Type_Id = ---
		members, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
		if len(members) != len(inter.types) {
			return ct.TYPE_ERROR
		}
		defer if m_heap {
			delete(members, c.heap_alloc)
		}

		k_stack: [16]ct.Type_Id = ---
		keys, k_heap := _stack_or_heap_alloc(ct.Type_Id, k_stack[:], len(members), c.heap_alloc)
		if len(keys) != len(members) {
			return ct.TYPE_ERROR
		}
		defer if k_heap {
			delete(keys, c.heap_alloc)
		}
		for m, i in members {
			keys[i] = eval_keyof_type(c, m)
		}
		res, _ := ct.make_union(&c.store, keys)
		return res
	}

	// Tuples: string-literal fixed indices ("0", "1", ...), "length", `number`, and apparent Array keys.
	if h.kind == .Tuple {
		tup := ct.store_tuple(&c.store, target)
		if tup == nil {
			return ct.TYPE_NEVER
		}
		is_ro := tup.is_readonly
		elem_count := len(tup.elem_types)
		flags_snap, f_err := make([]ct.Tuple_Elem_Flags, len(tup.elem_flags), c.heap_alloc)
		if f_err != nil {
			return ct.TYPE_ERROR
		}
		defer delete(flags_snap, c.heap_alloc)
		copy(flags_snap, tup.elem_flags)

		keys, k_err := make([dynamic]ct.Type_Id, 0, elem_count + 8, c.heap_alloc)
		if k_err != nil {
			return ct.TYPE_ERROR
		}
		defer delete(keys)

		// Include numeric index domain + concrete string indices for fixed prefix elements.
		_, _ = append(&keys, ct.TYPE_NUMBER)
		for i in 0 ..< elem_count {
			ef := flags_snap[i]
			if (.Rest in ef) || (.Variadic in ef) {
				break
			}
			idx_buf: [24]u8
			idx_str := strconv.write_int(idx_buf[:], i64(i), 10)
			idx_atom := intern_str(c, idx_str)
			lit, _ := ct.make_string_literal(&c.store, idx_atom, idx_str)
			_, _ = append(&keys, lit)
		}
		len_lit, _ := ct.make_string_literal(&c.store, c.atom_length, "length")
		_, _ = append(&keys, len_lit)

		// Apparent Array / ReadonlyArray keys.
		arr_t := make_array_type(c, _tuple_element_union(c, target), is_ro)
		_, _ = append(&keys, eval_keyof_type(c, arr_t))

		res, _ := ct.make_union(&c.store, keys[:])
		return res
	}

	// Objects / Interfaces / Classes / Generic References / Arrays.
	if h.kind == .Object {
		// Per TypeScript (`tsgo`), `keyof Record<any, any>` (and `keyof { [P in any]: V }`)
		// evaluates to `any` (NOT `string | number | symbol`), while `keyof { [k: string]: any }`
		// stays `string | number` and `keyof Record<PropertyKey, any>` stays `string | number | symbol`.
		if _is_any_constraint_mapped_object(c, target) {
			return ct.TYPE_ANY
		}
		// D6b: If the target object (or its underlying generic declaration) is currently mid-resolution
		// with incomplete class/heritage keys or waiting on pending heritage merges, defer `keyof target`
		// as `.Index(target)` instead of returning a partial key union missing inherited members.
		if _should_defer_live_keyof(c, target) {
			idx, _ := ct.make_index_type(&c.store, target)
			return idx
		}
		// Lazy `keyof` on unmaterialized generic `Type_Reference` and lazy instantiated anonymous
		// objects: collect property names directly from `ref_target` WITHOUT instantiating all
		// property types, while STILL instantiating generic `index_infos[i].key_type`!
		if ((.Reference in h.object_flags) || (.Instantiated in h.object_flags)) && (.Members_Resolved not_in h.object_flags) {
			is_ref := .Reference in h.object_flags
			if ref_obj := ct.store_object(&c.store, target); ref_obj != nil && ref_obj.target != ct.TYPE_NONE && (is_ref || ref_obj.mapper != ct.MAPPER_ID_NONE) {
				ref_target := ref_obj.target
				anon_mapper := ref_obj.mapper
				ensure_object_members_resolved(c, ref_target)
				if _should_defer_live_keyof(c, ref_target) {
					idx, _ := ct.make_index_type(&c.store, target)
					return idx
				}
				tobj := ct.store_object(&c.store, ref_target)
				if tobj == nil {
					return ct.TYPE_NEVER
				}
				t_live := (.Members_Resolving in ct.store_object_flags(&c.store, ref_target)) && tobj.members_id == ct.MEMBERS_ID_NONE
				t_props := member_builder_live_props(c, ref_target) if t_live else ct.object_props(&c.store, tobj)
				t_idxs := member_builder_live_index_infos(c, ref_target) if t_live else ct.object_index_infos(&c.store, tobj)
				prop_count := len(t_props)
				idx_count := len(t_idxs)

				keys, k_err := make([dynamic]ct.Type_Id, 0, prop_count + idx_count + 1, c.heap_alloc)
				if k_err != nil {
					return ct.TYPE_ERROR
				}
				defer delete(keys)

				for i in 0 ..< prop_count {
					p := member_builder_live_props(c, ref_target)[i] if t_live else ct.object_props(&c.store, ct.store_object(&c.store, ref_target))[i]
					if (.Private in p.flags) || (.Protected in p.flags) {
						continue
					}
					_, _ = append(&keys, _prop_key_type(c, p.name, p.flags))
				}
				if idx_count > 0 {
					mapper := _get_or_create_ref_mapper(c, target, ref_target) if is_ref else anon_mapper
					for i in 0 ..< idx_count {
						idx_info := member_builder_live_index_infos(c, ref_target)[i] if t_live else ct.object_index_infos(&c.store, ct.store_object(&c.store, ref_target))[i]
						kt := idx_info.key_type
						if mapper != ct.MAPPER_ID_NONE && could_contain_type_variables(c, kt) {
							kt = instantiate_type(c, kt, mapper)
						}
						if kt == ct.TYPE_STRING {
							_, _ = append(&keys, ct.TYPE_STRING)
							_, _ = append(&keys, ct.TYPE_NUMBER)
						} else {
							_, _ = append(&keys, kt)
						}
					}
				}
				if t_live {
					mapper := _get_or_create_ref_mapper(c, target, ref_target) if is_ref else anon_mapper
					_collect_live_resolving_object_ast_keys(c, ref_target, mapper, &keys)
				}
				u, _ := ct.make_union(&c.store, keys[:])
				return u
			}
		}

		ensure_object_members_resolved(c, target)
		if _should_defer_live_keyof(c, target) {
			idx, _ := ct.make_index_type(&c.store, target)
			return idx
		}
		obj := ct.store_object(&c.store, target)
		if obj == nil {
			return ct.TYPE_NEVER
		}
		is_live_resolving := (.Members_Resolving in ct.store_object_flags(&c.store, target)) && obj.members_id == ct.MEMBERS_ID_NONE
		props := member_builder_live_props(c, target) if is_live_resolving else ct.object_props(&c.store, obj)
		idxs := member_builder_live_index_infos(c, target) if is_live_resolving else ct.object_index_infos(&c.store, obj)
		prop_count := len(props)
		idx_count := len(idxs)
		keys, k_err := make([dynamic]ct.Type_Id, 0, prop_count + idx_count + 1, c.heap_alloc)
		if k_err != nil {
			return ct.TYPE_ERROR
		}
		defer delete(keys)

		// Snapshot property names & flags so store growth during literal creation is safe.
		for i in 0 ..< prop_count {
			p := member_builder_live_props(c, target)[i] if is_live_resolving else ct.object_props(&c.store, ct.store_object(&c.store, target))[i]
			if (.Private in p.flags) || (.Protected in p.flags) {
				continue
			}
			_, _ = append(&keys, _prop_key_type(c, p.name, p.flags))
		}
		is_mapped_obj := false
		if _has_real_decl(obj.decl) {
			if df := binder.get_file(c.pb, obj.decl.file); df != nil && int(obj.decl.node) < len(df.nodes) {
				if mt, is_mt := df.nodes[obj.decl.node].(^ast.Ts_Mapped_Type); is_mt && mt != nil && mt.name_type == nil {
					is_mapped_obj = true
				}
			}
		}
		for i in 0 ..< idx_count {
			idx_info := member_builder_live_index_infos(c, target)[i] if is_live_resolving else ct.object_index_infos(&c.store, ct.store_object(&c.store, target))[i]
			if idx_info.key_type == ct.TYPE_STRING {
				_, _ = append(&keys, ct.TYPE_STRING)
				if !is_mapped_obj {
					_, _ = append(&keys, ct.TYPE_NUMBER)
				}
			} else {
				_, _ = append(&keys, idx_info.key_type)
			}
		}
		if is_live_resolving {
			_collect_live_resolving_object_ast_keys(c, target, ct.MAPPER_ID_NONE, &keys)
		}
		u, _ := ct.make_union(&c.store, keys[:])
		return u
	}

	// Primitives / Literals / Template Literals / String Mappings -> apparent object keys.
	if (h.flags & (ct.TYPE_FLAGS_PRIMITIVE | ct.Type_Flags{.Template_Literal, .String_Mapping})) != {} {
		apparent := get_apparent_type(c, target)
		if apparent != target && apparent != ct.TYPE_NONE {
			return eval_keyof_type(c, apparent)
		}
		return ct.TYPE_NEVER
	}

	if .Non_Primitive in h.flags {
		return ct.TYPE_NEVER
	}

	idx, _ := ct.make_index_type(&c.store, target)
	return idx
}

// Collect syntactic property/method/index-signature keys from a `Ts_Type_Literal` or
// `Ts_Interface_Declaration` that is currently `.Members_Resolving` without evaluating
// any property value types. Prevents cyclic `keyof` constraints (e.g. Astro's
// `InferEntrySchema<C extends keyof DataEntryMap>` inside `DataEntryMap`'s own body)
// from observing an incomplete `never` key union.
@(private = "file")
_collect_live_resolving_object_ast_keys :: proc(
	c: ^Checker,
	target: ct.Type_Id,
	mapper: ct.Mapper_Id,
	keys: ^[dynamic]ct.Type_Id,
) {
	h := ct.store_header(&c.store, target)
	obj := ct.store_object(&c.store, target)
	if h == nil || obj == nil {
		return
	}
	if _has_real_decl(obj.decl) {
		if f := binder.get_file(c.pb, obj.decl.file); f != nil && int(obj.decl.node) < len(f.nodes) {
			if tl, is_tl := f.nodes[obj.decl.node].(^ast.Ts_Type_Literal); is_tl && tl != nil {
				tl_members := _get_type_literal_members(c, obj.decl.file, tl)
				if tl.lazy {
					_lazy_lib_enter(c, obj.decl.file, tl.id)
				}
				_collect_ts_signature_ast_keys(c, obj.decl.file, tl_members, mapper, keys)
				if tl.lazy {
					_lazy_lib_exit(c)
				}
				return
			}
		}
	}
	if h.symbol != binder.SYMBOL_ID_NONE && (.Interface in h.object_flags) {
		if sym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, h.symbol)); sym != nil {
			it := binder.symbol_decl_iter(c.pb, sym)
			for ref in binder.symbol_decl_next(&it) {
				f := binder.get_file(c.pb, ref.file)
				if f == nil || int(ref.node) >= len(f.nodes) {
					continue
				}
				if iface, is_if := f.nodes[ref.node].(^ast.Ts_Interface_Declaration); is_if && iface != nil && iface.body != nil {
					body_members := _get_interface_body_members(c, ref.file, iface.body)
					if iface.body.lazy {
						_lazy_lib_enter(c, ref.file, iface.id)
					}
					_collect_ts_signature_ast_keys(c, ref.file, body_members, mapper, keys)
					if iface.body.lazy {
						_lazy_lib_exit(c)
					}
				}
			}
		}
	}
}

@(private = "file")
_collect_ts_signature_ast_keys :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	members: []ast.Ts_Signature,
	mapper: ct.Mapper_Id,
	keys: ^[dynamic]ct.Type_Id,
) {
	for mem_sig in members {
		#partial switch s in mem_sig {
		case ^ast.Ts_Property_Signature:
			if s == nil {
				continue
			}
			key_expr := ast.ts_property_signature_key(s)
			key_atom, key_ok, _ := _property_key_atom_or_type(c, file_id, key_expr, s.computed)
			if !key_ok {
				continue
			}
			kflags := ct.Prop_Flags{}
			if !s.computed {
				if _, is_num := key_expr.(^ast.Numeric_Literal); is_num {
					kflags += {.Numeric_Key}
				}
			}
			_, _ = append(keys, _prop_key_type(c, key_atom, kflags))

		case ^ast.Ts_Method_Signature:
			if s == nil {
				continue
			}
			key_atom, key_ok, _ := _property_key_atom_or_type(c, file_id, s.key, s.computed)
			if !key_ok {
				continue
			}
			kflags := ct.Prop_Flags{}
			if !s.computed {
				if _, is_num := s.key.(^ast.Numeric_Literal); is_num {
					kflags += {.Numeric_Key}
				}
			}
			_, _ = append(keys, _prop_key_type(c, key_atom, kflags))

		case ^ast.Ts_Index_Signature:
			if s == nil || len(s.parameters) == 0 || s.parameters[0] == nil {
				continue
			}
			kt := get_type_from_type_annotation(c, file_id, s.parameters[0].type_annotation)
			if kt == ct.TYPE_NONE {
				kt = ct.TYPE_STRING
			}
			if mapper != ct.MAPPER_ID_NONE && could_contain_type_variables(c, kt) {
				kt = instantiate_type(c, kt, mapper)
			}
			if kt == ct.TYPE_STRING {
				_, _ = append(keys, ct.TYPE_STRING)
				_, _ = append(keys, ct.TYPE_NUMBER)
			} else {
				_, _ = append(keys, kt)
			}
		}
	}
}

// Convert a property name + flags into its `keyof` literal/unique-symbol type,
// emitting a numeric literal type when `Prop_Flag.Numeric_Key` is set (TS `keyof { 0: string }` == `0`).
@(private = "package", require_results)
_prop_key_type :: proc(c: ^Checker, name: str.Atom, flags: ct.Prop_Flags) -> ct.Type_Id {
	kstr := atom_str(c, name)
	if sym_type, is_sym := _unique_symbol_type_from_key_str(kstr); is_sym {
		return sym_type
	}
	if .Numeric_Key in flags {
		if num_val, num_ok := strconv.parse_f64(kstr); num_ok {
			lit, _ := ct.make_number_literal(&c.store, num_val)
			return lit
		}
	}
	lit, _ := ct.make_string_literal(&c.store, name, kstr)
	return lit
}

@(private = "package", require_results)
_make_property_key_union :: proc(c: ^Checker) -> ct.Type_Id {
	parts := [3]ct.Type_Id{ct.TYPE_STRING, ct.TYPE_NUMBER, ct.TYPE_ES_SYMBOL}
	u, _ := ct.make_union(&c.store, parts[:])
	return u
}

// =============================================================================
// `T[K]` Indexed Access Evaluation
// =============================================================================

// Evaluate `T[K]` concretely when possible, or return a deferred `Indexed_Access` type.
@(require_results)
eval_indexed_access_type :: proc(c: ^Checker, obj_in, idx_in: ct.Type_Id) -> ct.Type_Id {
	if c == nil || obj_in == ct.TYPE_ERROR || idx_in == ct.TYPE_ERROR {
		return ct.TYPE_ERROR
	}
	if obj_in == ct.TYPE_NONE || idx_in == ct.TYPE_NONE {
		return ct.TYPE_ERROR
	}
	if !_bump_instantiation_budget(c) {
		return ct.TYPE_ERROR
	}
	if c.eval_depth >= MAX_EVAL_DEPTH {
		ia, _ := ct.make_indexed_access_type(&c.store, obj_in, idx_in)
		return ia
	}
	c.eval_depth += 1
	defer c.eval_depth -= 1

	// Preserve narrowing `Substitution(X, C)` constraints on instantiable operands so
	// deferred `EMap[Substitution(Lowercase<T>, "event")]` keeps its narrowed constraint `"event"`!
	obj_t := _unwrap_indexed_access_operand(c, obj_in)
	idx_t := _unwrap_indexed_access_operand(c, idx_in)

	if obj_t == ct.TYPE_ANY {
		return ct.TYPE_ANY
	}
	if obj_t == ct.TYPE_NEVER {
		return ct.TYPE_NEVER
	}
	if idx_t == ct.TYPE_NEVER {
		obj_k := ct.store_kind(&c.store, obj_t)
		if obj_k != .Type_Parameter && obj_k != .Union {
			// Match `tsgo` `getPropertyTypeForIndexType`: `never` is assignable to any index
			// signature (`number`, `string`, `symbol`, or template literal), so e.g.
			// `Record<string, T>[never]` -> `T` and `{ [k: string]: string; [k: number]: number }[never]` -> `number`,
			// while `{ a: string }[never]` with no index signature collapses to `never`.
			if obj_k == .Object || obj_k == .Mapped || obj_k == .Intersection {
				if val_t, ok := get_index_value_of_type(c, obj_t, ct.TYPE_NUMBER, allow_string_fallback = false); ok {
					return val_t
				}
				if val_t, ok := get_index_value_of_type(c, obj_t, ct.TYPE_STRING); ok {
					return val_t
				}
				if val_t, ok := get_index_value_of_type(c, obj_t, ct.TYPE_ES_SYMBOL); ok {
					return val_t
				}
				if val_t, ok := get_index_value_of_type(c, obj_t, ct.TYPE_NEVER); ok {
					return val_t
				}
			}
			return ct.TYPE_NEVER
		}
	}

	is_union_ia := ct.store_kind(&c.store, obj_t) == .Union || ct.store_kind(&c.store, idx_t) == .Union
	if is_union_ia {
		if cached, hit := _steady_pair_map_get(&c.indexed_access_union_memo, u32(obj_t), u32(idx_t)); hit {
			return cached
		}
	}
	hits_before := c.instantiation_limit_hits
	res := _eval_indexed_access_uncached(c, obj_t, idx_t)
	if is_union_ia && _can_steady_cache(c, hits_before) && res != ct.TYPE_ERROR && res != ct.TYPE_NONE {
		oh := ct.store_header(&c.store, obj_t)
		if oh != nil && (oh.kind != .Object || (.Members_Resolved in oh.object_flags)) {
			_steady_pair_map_put(&c.indexed_access_union_memo, u32(obj_t), u32(idx_t), res)
		}
	}
	return res
}

@(private = "file", require_results)
_eval_indexed_access_uncached :: proc(c: ^Checker, obj_t, idx_t: ct.Type_Id) -> ct.Type_Id {

	// Eagerly resolve Mapped / Conditional operands when concrete.
	if ct.store_kind(&c.store, obj_t) == .Mapped {
		// O(1) lazy single-property / index-signature indexed access on mapped types
		// (`Partial<Big>["foo"]`, `Record<K, V>["k"]`) without materializing all N keys!
		if lit := ct.store_literal(&c.store, idx_t); lit != nil {
			prop_atom := str.ATOM_NONE
			if lit.kind == .String {
				prop_atom = lit.str_atom
			} else if lit.kind == .Number {
				prop_atom = intern_str(c, lit.raw_text)
			}
			if prop_atom != str.ATOM_NONE {
				if prop, found, handled, _ := get_property_of_mapped_type(c, obj_t, prop_atom); handled {
					if found {
						pt := prop.type_id
						if (.Optional in prop.flags) && c.opts.strict_null_checks {
							pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
						}
						return pt
					}
					if vt, has_idx, idx_handled := get_index_value_of_mapped_type(c, obj_t, idx_t); idx_handled && has_idx {
						return vt
					}
				}
			}
		} else if ct.store_kind(&c.store, idx_t) == .Unique_Symbol {
			prop_atom := _unique_symbol_key_atom(c, idx_t)
			if prop, found, handled, _ := get_property_of_mapped_type(c, obj_t, prop_atom); handled {
				if found {
					pt := prop.type_id
					if (.Optional in prop.flags) && c.opts.strict_null_checks {
						pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
					}
					return pt
				}
				if vt, has_idx, idx_handled := get_index_value_of_mapped_type(c, obj_t, idx_t); idx_handled && has_idx {
					return vt
				}
			}
		} else if (ct.store_flags(&c.store, idx_t) & ct.Type_Flags{.String, .Number, .ES_Symbol, .Template_Literal}) != {} {
			if vt, has_idx, idx_handled := get_index_value_of_mapped_type(c, obj_t, idx_t); idx_handled && has_idx {
				return vt
			}
		}

		// Direct `{ [P in any]: V }[any]` (or `{ [P in string | number | symbol]: V }[any]`) evaluation:
		// substitute `P -> any` cleanly (matching `tsgo`), BEFORE `eval_mapped_type` materializes
		// index signatures (which would otherwise lose `V[P := any]` to `idx_t == TYPE_ANY -> any`).
		if idx_t == ct.TYPE_ANY {
			if md := ct.store_mapped(&c.store, obj_t); md != nil && md.name_type == ct.TYPE_NONE &&
				(md.constraint_type == ct.TYPE_ANY || _is_property_key_union(c, md.constraint_type)) {
				data := md^
				sub_m: ct.Mapper_Id
				if data.mapper != ct.MAPPER_ID_NONE {
					sub_m, _ = ct.make_shadow_simple_mapper(&c.store, data.type_param, ct.TYPE_ANY)
					sub_m, _ = ct.merge_mappers(&c.store, sub_m, data.mapper)
				} else {
					sub_m, _ = ct.make_simple_mapper(&c.store, data.type_param, ct.TYPE_ANY)
				}
				val := instantiate_type(c, data.template_type, sub_m)
				if data.optional_mod == .Add && c.opts.strict_null_checks {
					val, _ = ct.make_union2(&c.store, val, ct.TYPE_UNDEFINED)
				} else if data.optional_mod == .Remove {
					val = _strip_undefined(c, val)
				}
				return val
			}
		}

		// Generic index into a concrete-key mapped type `{ [P in ConcreteK]: E }[GenericX]`
		// (TS PR #47109): substitute `P := GenericX` directly before materializing to `.Object`,
		// preserving correlated template types like `Types[T][] | undefined` and `((p: P<T>) => void) | undefined`!
		if _is_instantiable_type(c, idx_t) {
			if md := _ensure_mapped_template_populated(c, obj_t); md != nil &&
				md.name_type == ct.TYPE_NONE && md.template_type != ct.TYPE_NONE {
				con := md.constraint_type
				if ct.store_kind(&c.store, con) == .Index {
					if idx_d := ct.store_index_type(&c.store, con); idx_d != nil && !could_contain_type_variables(c, idx_d.target) {
						con = eval_keyof_type(c, idx_d.target)
					}
				}
				if con != ct.TYPE_NONE && !_is_instantiable_type(c, con) && _index_assignable_to_mapped_constraint(c, idx_t, con) {
					if sub := substitute_indexed_mapped_type(c, obj_t, idx_t, md.resolved_object); sub != ct.TYPE_NONE {
						return sub
					}
				}
			}
		}

		res := eval_mapped_type(c, obj_t)
		if res != obj_t && res != ct.TYPE_NONE {
			return eval_indexed_access_type(c, res, idx_t)
		}
		// Deferred homomorphic/generic mapped type simplification: `{ [P in K]: V }[I]` -> `V[P := I]`!
		// ONLY sound when `V` is distributive in `P` (e.g. `P`, `O[P]`, or independent of `P`);
		// non-distributive templates (like `{} extends Pick<T, K> ? K : never` or `T[K] extends object ? ... : K`)
		// MUST stay deferred until instantiated per key so `keyof T` distributes over individual keys!
		if md := ct.store_mapped(&c.store, obj_t); md != nil {
			data := md^
			con := data.constraint_type
			if data.mapper != ct.MAPPER_ID_NONE && con != ct.TYPE_NONE {
				con = instantiate_type(c, con, data.mapper)
			}
			if data.name_type == ct.TYPE_NONE &&
				(idx_t == con || is_type_assignable_to(c, idx_t, con)) {
				tk := ct.store_kind(&c.store, data.template_type)
				// A single concrete unit key (e.g. `"tables"` on `{ [T in "tables" | Deferred]: ... }`)
				// has cardinality 1, so substituting `P := idx_t` into any template is sound even when
				// other union members of `con` remain deferred!
				is_unit_key := (ct.store_flags(&c.store, idx_t) & ct.TYPE_FLAGS_UNIT) != {} &&
					!_is_instantiable_type(c, idx_t)
				can_simplify := is_unit_key
				if !can_simplify {
					if data.template_type == data.type_param {
						can_simplify = true
					} else if tk == .Indexed_Access {
						if ia := ct.store_indexed_access(&c.store, data.template_type); ia != nil && ia.index_type == data.type_param {
							can_simplify = !_type_mentions_any_param(c, ia.object_type, {data.type_param}, 0)
						}
					} else if tk == .Conditional {
						can_simplify = _is_distributive_cond_mapped_template(c, data.template_type, data.type_param)
					} else if tk != .Mapped && !could_contain_type_variables(c, data.template_type) {
						can_simplify = true
					}
				}
				if can_simplify {
					sub_m: ct.Mapper_Id
					if data.mapper != ct.MAPPER_ID_NONE {
						sub_m, _ = ct.make_shadow_simple_mapper(&c.store, data.type_param, idx_t)
						sub_m, _ = ct.merge_mappers(&c.store, sub_m, data.mapper)
					} else {
						sub_m, _ = ct.make_simple_mapper(&c.store, data.type_param, idx_t)
					}
					val := instantiate_type(c, data.template_type, sub_m)
					if data.optional_mod == .Add && c.opts.strict_null_checks {
						val, _ = ct.make_union2(&c.store, val, ct.TYPE_UNDEFINED)
					} else if data.optional_mod == .Remove {
						val = _strip_undefined(c, val)
					}
					return val
				}
			}
		}
	}
	if ct.store_kind(&c.store, obj_t) == .Conditional {
		res := eval_conditional_type(c, obj_t)
		if res != obj_t && res != ct.TYPE_NONE {
			return eval_indexed_access_type(c, res, idx_t)
		}
	}
	if ct.store_kind(&c.store, idx_t) == .Conditional {
		res := eval_conditional_type(c, idx_t)
		if res != idx_t && res != ct.TYPE_NONE {
			return eval_indexed_access_type(c, obj_t, res)
		}
	}

	if ct.store_kind(&c.store, obj_t) == .Object && c.resolving_type_alias_depth > 0 {
		if oh := ct.store_header(&c.store, obj_t); oh != nil && (.Members_Resolved not_in oh.object_flags) &&
			(.Instantiated not_in oh.object_flags) {
			if odata := ct.store_object(&c.store, obj_t); odata != nil && odata.decl != binder.NODE_REF_NONE {
				if of := binder.get_file(c.pb, odata.decl.file); of != nil && int(odata.decl.node) < len(of.nodes) {
					if tl, is_tl := of.nodes[odata.decl.node].(^ast.Ts_Type_Literal); is_tl && tl != nil &&
						_type_node_refs_resolving_alias(c, odata.decl.file, tl) {
						ia, _ := ct.make_indexed_access_type(&c.store, obj_t, idx_t)
						return ia
					}
				}
			}
		}
	}

	// Distribute over union index types: `T[K1 | K2] => T[K1] | T[K2]`.
	if ct.store_kind(&c.store, idx_t) == .Union {
		u := ct.store_union(&c.store, idx_t)
		if u != nil && len(u.types) > 0 {
			u_stack: [16]ct.Type_Id = ---
			u_copy, u_heap := _stack_or_heap_copy(u.types, u_stack[:], c.heap_alloc)
			if len(u_copy) != len(u.types) {
				return ct.TYPE_ERROR
			}
			defer if u_heap {
				delete(u_copy, c.heap_alloc)
			}

			p_stack: [16]ct.Type_Id = ---
			parts, p_heap := _stack_or_heap_alloc(ct.Type_Id, p_stack[:], len(u_copy), c.heap_alloc)
			if len(parts) != len(u_copy) {
				return ct.TYPE_ERROR
			}
			defer if p_heap {
				delete(parts, c.heap_alloc)
			}
			for m, i in u_copy {
				parts[i] = eval_indexed_access_type(c, obj_t, m)
			}
			res, _ := ct.make_union(&c.store, parts)
			return res
		}
	}

	// Distribute over union object types: `(A | B)[K] => A[K] | B[K]`.
	if ct.store_kind(&c.store, obj_t) == .Union {
		u := ct.store_union(&c.store, obj_t)
		if u != nil && len(u.types) > 0 {
			u_stack: [16]ct.Type_Id = ---
			u_copy, u_heap := _stack_or_heap_copy(u.types, u_stack[:], c.heap_alloc)
			if len(u_copy) != len(u.types) {
				return ct.TYPE_ERROR
			}
			defer if u_heap {
				delete(u_copy, c.heap_alloc)
			}

			p_stack: [16]ct.Type_Id = ---
			parts, p_heap := _stack_or_heap_alloc(ct.Type_Id, p_stack[:], len(u_copy), c.heap_alloc)
			if len(parts) != len(u_copy) {
				return ct.TYPE_ERROR
			}
			defer if p_heap {
				delete(parts, c.heap_alloc)
			}
			for m, i in u_copy {
				parts[i] = eval_indexed_access_type(c, m, idx_t)
			}
			res, _ := ct.make_union(&c.store, parts)
			return res
		}
	}

	// Defer immediately if `idx_t` is instantiable, OR if `obj_t` itself is an opaque
	// instantiable kind (`Type_Parameter`, `Substitution`, `Index`, `Indexed_Access`,
	// `Conditional`, `Mapped`). Concrete containers carrying type arguments (like
	// `BaseSchema<InferOutput<T>, ...>["~types"]`, `T[][number]`, `[T, U][0]`,
	// `(Foo<T> & {})["prop"]`) resolve directly against their known structure!
	obj_kind := ct.store_kind(&c.store, obj_t)
	// P8d: Keep `T[never]` deferred when `T` is a `.Type_Parameter` (matching TS `getIndexedAccessType`,
	// since `T` could instantiate to `any` where `any[never]` is `any`), while collapsing non-TP `X[never]` to `never`.
	if idx_t == ct.TYPE_NEVER && obj_kind != .Type_Parameter {
		return ct.TYPE_NEVER
	}
	if obj_kind == .Object && _is_instantiable_type(c, idx_t) {
		// Materialized concrete-key mapped object indexed by generic `idx_t` (TS PR #47109):
		// recover the originating `.Mapped` template and substitute `P := idx_t`!
		if orig_mapped, has_orig := _steady_type_map_get(&c.mapped_homomorphic_src, obj_t); has_orig &&
			ct.store_kind(&c.store, orig_mapped) == .Mapped {
			if md := _ensure_mapped_template_populated(c, orig_mapped); md != nil &&
				md.name_type == ct.TYPE_NONE && md.template_type != ct.TYPE_NONE {
				con := md.constraint_type
				if ct.store_kind(&c.store, con) == .Index {
					if idx_d := ct.store_index_type(&c.store, con); idx_d != nil && !could_contain_type_variables(c, idx_d.target) {
						con = eval_keyof_type(c, idx_d.target)
					}
				}
				if con != ct.TYPE_NONE && !_is_instantiable_type(c, con) && _index_assignable_to_mapped_constraint(c, idx_t, con) {
					if sub := substitute_indexed_mapped_type(c, orig_mapped, idx_t, obj_t); sub != ct.TYPE_NONE {
						return sub
					}
				}
			}
		}
	}
	if _is_instantiable_type(c, idx_t) ||
		obj_kind == .Type_Parameter || obj_kind == .Substitution ||
		obj_kind == .Index || obj_kind == .Indexed_Access ||
		obj_kind == .Conditional || obj_kind == .Mapped {
		ia, _ := ct.make_indexed_access_type(&c.store, obj_t, idx_t)
		return ia
	}

	// Array / ReadonlyArray indexing: `T[][number]` -> `T`, `T[][`${number}`]` -> `T`, `T[]["length"]` -> `number`.
	// Handle in O(1) before the `resolving_type_alias_depth > 0` deferral so array element indexing
	// resolves directly during generic alias resolution without waiting for `Array<T>` member materialization.
	if elem, _, is_arr := get_array_element_type(c, obj_t); is_arr {
		idx_f := ct.store_flags(&c.store, idx_t)
		if (.Number in idx_f) || (.Number_Literal in idx_f) || _is_numeric_string_template_type(c, idx_t) {
			return elem
		}
		if lit := ct.store_literal(&c.store, idx_t); lit != nil && lit.kind == .String {
			if lit.str_atom == c.atom_length {
				return ct.TYPE_NUMBER
			}
			if parsed, ok := strconv.parse_int(lit.raw_text); ok && parsed >= 0 {
				return elem
			}
		}
	}

	if obj_kind == .Object && c.resolving_type_alias_depth > 0 {
		if oh := ct.store_header(&c.store, obj_t); oh != nil && (.Members_Resolved not_in oh.object_flags) &&
			(.Instantiated not_in oh.object_flags) && _is_instantiable_type(c, obj_t) {
			ia, _ := ct.make_indexed_access_type(&c.store, obj_t, idx_t)
			return ia
		}
	}

	// Generic intersection `(S & State<T>)["a"]`:
	// Keep deferred ONLY when an intersection member (recursively unwrapping nested intersections)
	// is an opaque instantiable kind (`.Type_Parameter`, `.Substitution`, `.Index`, `.Indexed_Access`,
	// `.Conditional`, `.Mapped`) that could later narrow property `"a"` on instantiation — NOT for
	// concrete generic `.Object` / `Type_Reference` or `.Tuple` members (e.g. `TableOptions_A<T> & TableOptions_B<T>`).
	if obj_kind == .Intersection {
		if _, is_concrete_key := _concrete_prop_atom_from_key(c, idx_t); is_concrete_key {
			if inter := ct.store_intersection(&c.store, obj_t); inter != nil && len(inter.types) > 0 {
				for m in inter.types {
					if _is_opaque_instantiable_member(c, m) {
						ia, _ := ct.make_indexed_access_type(&c.store, obj_t, idx_t)
						return ia
					}
				}
			}
		}
	}

	// Tuple indexing: `T[number]`, `T["length"]`, `T[0]`, `T["0"]`, variadic rest, and array methods.
	if obj_kind == .Tuple {
		tup := ct.store_tuple(&c.store, obj_t)
		if tup != nil {
			has_variadic := .Variadic in tup.combined_flags
			if .Number in ct.store_flags(&c.store, idx_t) {
				if !has_variadic {
					return _tuple_element_union(c, obj_t)
				}
			}
			if lit_ptr := ct.store_literal(&c.store, idx_t); lit_ptr != nil {
				lit := lit_ptr^
				if lit.kind == .Number {
					idx := int(lit.num_val)
					if idx >= 0 && f64(idx) == lit.num_val {
						if el, _, ok := _tuple_elem_type_at_variadic(c, obj_t, idx); ok {
							return el
						}
					}
					if !has_variadic {
						return _tuple_element_union(c, obj_t)
					}
				} else if lit.kind == .String {
					if lit.str_atom == c.atom_length {
						if !has_variadic || (.Rest in tup.combined_flags) {
							return _tuple_length_type(c, obj_t)
						}
						ia, _ := ct.make_indexed_access_type(&c.store, obj_t, idx_t)
						return ia
					}
					if parsed, ok := strconv.parse_int(lit.raw_text); ok && parsed >= 0 {
						if el, _, el_ok := _tuple_elem_type_at_variadic(c, obj_t, parsed); el_ok {
							return el
						}
					}
					// Apparent Array / ReadonlyArray property lookup (e.g. `T["push"]`, `T["map"]`).
					if prop, p_ok := get_property_of_type(c, obj_t, lit.str_atom); p_ok {
						return prop.type_id
					}
				}
			}
			if has_variadic {
				ia, _ := ct.make_indexed_access_type(&c.store, obj_t, idx_t)
				return ia
			}
		}
	}

	// Concrete property lookup by string/number literal or unique symbol (works on Objects, Intersections, Apparent Primitives).
	is_concrete_prop_key := false
	if lit := ct.store_literal(&c.store, idx_t); lit != nil {
		prop_atom := str.ATOM_NONE
		if lit.kind == .String {
			prop_atom = lit.str_atom
		} else if lit.kind == .Number {
			prop_atom = intern_str(c, lit.raw_text)
		}
		if prop_atom != str.ATOM_NONE {
			is_concrete_prop_key = true
			if prop, ok := get_property_of_type(c, obj_t, prop_atom); ok {
				pt := prop.type_id
				if (.Optional in prop.flags) && c.opts.strict_null_checks {
					pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
				}
				return pt
			}
		}
	} else if ct.store_kind(&c.store, idx_t) == .Unique_Symbol {
		prop_atom := _unique_symbol_key_atom(c, idx_t)
		if prop_atom != str.ATOM_NONE {
			is_concrete_prop_key = true
			if prop, ok := get_property_of_type(c, obj_t, prop_atom); ok {
				pt := prop.type_id
				if (.Optional in prop.flags) && c.opts.strict_null_checks {
					pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
				}
				return pt
			}
		}
	}

	// Index signature lookup (e.g. `Record<string, V>[string]` -> `V`, `String[number]` -> `string`).
	if val_t, ok := get_index_value_of_type(c, obj_t, idx_t); ok {
		return val_t
	}

	if idx_t == ct.TYPE_ANY {
		return ct.TYPE_ANY
	}

	// P3-B: Missing concrete literal/unique-symbol key on a resolved non-instantiable `.Object`
	// or `.Intersection` with no matching index signature recovers to `TYPE_ERROR` (matching `tsgo`'s
	// `errorType` recovery so `Missing | false` collapses to `error`/`any` without cascading FPs).
	if is_concrete_prop_key && c.members_resolving_depth == 0 && len(c.pending_heritage_merges) == 0 &&
		(obj_kind == .Object || obj_kind == .Intersection) && !_is_instantiable_type(c, obj_t) {
		all_resolved := true
		if obj_kind == .Object {
			if oh := ct.store_header(&c.store, obj_t); oh == nil || (.Members_Resolving in oh.object_flags) {
				all_resolved = false
			}
		} else if inter := ct.store_intersection(&c.store, obj_t); inter != nil {
			for m in inter.types {
				mh := ct.store_header(&c.store, m)
				if mh == nil || (mh.kind == .Object && (.Members_Resolving in mh.object_flags)) {
					all_resolved = false
					break
				}
			}
		}
		if all_resolved {
			return ct.TYPE_ERROR
		}
	}

	ia, _ := ct.make_indexed_access_type(&c.store, obj_t, idx_t)
	return ia
}

@(private = "package", require_results)
_tuple_length_type :: proc(c: ^Checker, tuple_id: ct.Type_Id) -> ct.Type_Id {
	tup := ct.store_tuple(&c.store, tuple_id)
	if tup == nil {
		return ct.TYPE_NUMBER
	}
	if (.Rest in tup.combined_flags) || (.Variadic in tup.combined_flags) {
		return ct.TYPE_NUMBER
	}
	max_len := u32(len(tup.elem_types))
	min_len := tup.min_length
	if min_len == max_len {
		lt, _ := ct.make_number_literal(&c.store, f64(max_len))
		return lt
	}
	count := int(max_len - min_len) + 1
	parts, err := make([]ct.Type_Id, count, c.heap_alloc)
	if err != nil {
		return ct.TYPE_NUMBER
	}
	defer delete(parts, c.heap_alloc)
	for i in 0 ..< count {
		parts[i], _ = ct.make_number_literal(&c.store, f64(min_len + u32(i)))
	}
	u, _ := ct.make_union(&c.store, parts)
	return u
}

// Look up the element type at index `idx` in a tuple, accurately handling leading/middle/trailing rest elements!
@(private = "package", require_results)
_tuple_elem_type_at_variadic :: proc(
	c: ^Checker,
	tuple_id: ct.Type_Id,
	idx: int,
) -> (ct.Type_Id, bool, bool) {
	tup := ct.store_tuple(&c.store, tuple_id)
	if tup == nil || idx < 0 {
		return ct.TYPE_NONE, false, false
	}
	n := len(tup.elem_types)
	for i in 0 ..< n {
		tup_now := ct.store_tuple(&c.store, tuple_id)
		ef := tup_now.elem_flags[i]
		if (.Rest in ef) || (.Variadic in ef) {
			// Index `idx` falls at or after a rest/variadic element: could match this rest OR any subsequent element!
			parts, err := make([dynamic]ct.Type_Id, 0, n - i, c.heap_alloc)
			if err != nil {
				return ct.TYPE_ANY, true, true
			}
			defer delete(parts)
			// P3-G: For a generic variadic spread `[...TRouters][0]`, TS produces `TRouters[number]`
			// without adding `| undefined` under `noUncheckedIndexedAccess`!
			all_generic_variadic := true
			for j in i ..< n {
				t_cur := ct.store_tuple(&c.store, tuple_id)
				ej := t_cur.elem_types[j]
				fj := t_cur.elem_flags[j]
				if .Variadic in fj {
					if arr_el, _, is_arr := get_array_element_type(c, ej); is_arr {
						ej = arr_el
						all_generic_variadic = false
					} else if ct.store_kind(&c.store, ej) == .Tuple {
						ej = _tuple_element_union(c, ej)
						all_generic_variadic = false
					} else if _is_instantiable_type(c, ej) {
						ej = eval_indexed_access_type(c, ej, ct.TYPE_NUMBER)
					} else if con := get_type_param_constraint(c, ej); con != ct.TYPE_NONE {
						if con_el, _, con_arr := get_array_element_type(c, con); con_arr {
							ej = con_el
						}
						all_generic_variadic = false
					}
				} else {
					all_generic_variadic = false
					if (.Optional in fj) && c.opts.strict_null_checks {
						ej, _ = ct.make_union2(&c.store, ej, ct.TYPE_UNDEFINED)
					}
				}
				_, _ = append(&parts, ej)
			}
			u, _ := ct.make_union(&c.store, parts[:])
			return u, !all_generic_variadic, true
		}
		if i == idx {
			et := tup_now.elem_types[i]
			is_opt := .Optional in ef
			if is_opt && c.opts.strict_null_checks {
				et, _ = ct.make_union2(&c.store, et, ct.TYPE_UNDEFINED)
			}
			return et, is_opt, true
		}
	}
	return ct.TYPE_NONE, false, false
}

// =============================================================================
// Variadic Tuple Evaluation & Flattening
// =============================================================================

// Construct and normalize a tuple type, flattening concrete tuple spreads,
// converting array spreads to `.Rest`, and distributing bounded union spreads.
@(require_results)
eval_tuple_type :: proc(
	c: ^Checker,
	raw_elems: []ct.Type_Id,
	raw_flags: []ct.Tuple_Elem_Flags,
	raw_names: []str.Atom,
	is_readonly: bool,
	span: sp.Span = {},
) -> ct.Type_Id {
	if len(raw_elems) == 0 {
		t, _ := ct.make_tuple_type(&c.store, nil, nil, nil, is_readonly)
		return t
	}
	if len(raw_elems) > MAX_TUPLE_ELEMENTS {
		_emit_complexity_limit_once(c, span, "tuple_element_limit")
		return ct.TYPE_ERROR
	}

	// Precompute cumulative variadic union cross-product upfront and check for `...never`.
	// Rejects >= TEMPLATE_CROSS_PRODUCT_CAP (100,000) with TS2590 and skips distribution > TUPLE_DISTRIBUTION_CAP (256).
	union_product := u64(1)
	first_union_idx := -1
	exceeds_complexity_cap := false
	for el, i in raw_elems {
		ef := raw_flags[i] if i < len(raw_flags) else ct.Tuple_Elem_Flags{.Required}
		if .Variadic not_in ef {
			continue
		}
		u_el := _unwrap_algebra_wrapper(c, el)
		if u_el == ct.TYPE_NEVER {
			return ct.TYPE_NEVER
		}
		if ct.store_kind(&c.store, u_el) == .Union {
			if u := ct.store_union(&c.store, u_el); u != nil && len(u.types) > 0 {
				if first_union_idx < 0 {
					first_union_idx = i
				}
				card := u64(len(u.types))
				if card > 1 && !exceeds_complexity_cap {
					if union_product >= (u64(TEMPLATE_CROSS_PRODUCT_CAP) + card - 1) / card {
						exceeds_complexity_cap = true
					} else {
						union_product *= card
					}
				}
			}
		}
	}

	if exceeds_complexity_cap {
		emit_diag(
			c,
			c.cur_file,
			span,
			diag.DIAG_T_TYPE_COMPLEXITY_LIMIT,
			"tuple_cross_product_limit",
			"",
			"",
			"variadic tuple union expansion exceeds complexity limit (100,000)",
		)
		return ct.TYPE_ERROR
	}

	if first_union_idx >= 0 && union_product <= u64(TUPLE_DISTRIBUTION_CAP) {
		u_el := _unwrap_algebra_wrapper(c, raw_elems[first_union_idx])
		if u := ct.store_union(&c.store, u_el); u != nil && len(u.types) > 0 {
			u_copy, u_err := make([]ct.Type_Id, len(u.types), c.heap_alloc)
			if u_err != nil {
				return ct.TYPE_ERROR
			}
			defer delete(u_copy, c.heap_alloc)
			copy(u_copy, u.types)

			work_elems, w_err := make([]ct.Type_Id, len(raw_elems), c.heap_alloc)
			if w_err != nil {
				return ct.TYPE_ERROR
			}
			defer delete(work_elems, c.heap_alloc)
			copy(work_elems, raw_elems)

			results, r_err := make([]ct.Type_Id, len(u_copy), c.heap_alloc)
			if r_err != nil {
				return ct.TYPE_ERROR
			}
			defer delete(results, c.heap_alloc)
			for m, mi in u_copy {
				work_elems[first_union_idx] = m
				results[mi] = eval_tuple_type(c, work_elems, raw_flags, raw_names, is_readonly, span)
			}
			res, _ := ct.make_union(&c.store, results)
			return res
		}
	}

	out_elems, e1 := make([dynamic]ct.Type_Id, 0, len(raw_elems), c.heap_alloc)
	out_flags, e2 := make([dynamic]ct.Tuple_Elem_Flags, 0, len(raw_elems), c.heap_alloc)
	out_names, e3 := make([dynamic]str.Atom, 0, len(raw_elems), c.heap_alloc)
	if e1 != nil || e2 != nil || e3 != nil {
		delete(out_elems)
		delete(out_flags)
		delete(out_names)
		return ct.TYPE_ERROR
	}
	defer {
		delete(out_elems)
		delete(out_flags)
		delete(out_names)
	}

	has_any_name := false
	merged_adjacent_rest := false
	for el, i in raw_elems {
		ef := raw_flags[i] if i < len(raw_flags) else ct.Tuple_Elem_Flags{.Required}
		en := raw_names[i] if i < len(raw_names) else str.ATOM_NONE

		if .Variadic in ef {
			u_el := _unwrap_algebra_wrapper(c, el)
			// Flatten concrete tuple spreads: `[...[1, 2], 3, ...[4, 5]]` -> `[1, 2, 3, 4, 5]`!
			if ct.store_kind(&c.store, u_el) == .Tuple {
				sub := ct.store_tuple(&c.store, u_el)
				if sub != nil {
					if len(out_elems) + len(sub.elem_types) > MAX_TUPLE_ELEMENTS {
						_emit_complexity_limit_once(c, span, "tuple_element_limit")
						return ct.TYPE_ERROR
					}
					for se, si in sub.elem_types {
						sf := sub.elem_flags[si] if si < len(sub.elem_flags) else ct.Tuple_Elem_Flags{.Required}
						sn := sub.elem_names[si] if si < len(sub.elem_names) else str.ATOM_NONE
						if (.Rest in sf) && len(out_flags) > 0 && (.Rest in out_flags[len(out_flags) - 1]) {
							// Merge adjacent `.Rest` elements: `[...A[], ...B[]]` -> `[...(A | B)[]]`.
							merged_el, _ := ct.make_union2(&c.store, out_elems[len(out_elems) - 1], se)
							out_elems[len(out_elems) - 1] = merged_el
							merged_adjacent_rest = true
							continue
						}
						if sn != str.ATOM_NONE {
							has_any_name = true
						}
						_, _ = append(&out_elems, se)
						_, _ = append(&out_flags, sf)
						_, _ = append(&out_names, sn)
					}
					continue
				}
			}
			// Convert concrete array spreads (`...number[]`) to `.Rest(number)`, merging adjacent `.Rest`s.
			if arr_el, _, is_arr := get_array_element_type(c, u_el); is_arr {
				if len(out_flags) > 0 && (.Rest in out_flags[len(out_flags) - 1]) {
					merged_el, _ := ct.make_union2(&c.store, out_elems[len(out_elems) - 1], arr_el)
					out_elems[len(out_elems) - 1] = merged_el
					merged_adjacent_rest = true
					continue
				}
				if len(out_elems) >= MAX_TUPLE_ELEMENTS {
					_emit_complexity_limit_once(c, span, "tuple_element_limit")
					return ct.TYPE_ERROR
				}
				if en != str.ATOM_NONE {
					has_any_name = true
				}
				_, _ = append(&out_elems, arr_el)
				_, _ = append(&out_flags, ct.Tuple_Elem_Flags{.Rest})
				_, _ = append(&out_names, en)
				continue
			}
			if u_el == ct.TYPE_ANY {
				if len(out_flags) > 0 && (.Rest in out_flags[len(out_flags) - 1]) {
					out_elems[len(out_elems) - 1] = ct.TYPE_ANY
					merged_adjacent_rest = true
					continue
				}
				if len(out_elems) >= MAX_TUPLE_ELEMENTS {
					_emit_complexity_limit_once(c, span, "tuple_element_limit")
					return ct.TYPE_ERROR
				}
				if en != str.ATOM_NONE {
					has_any_name = true
				}
				_, _ = append(&out_elems, ct.TYPE_ANY)
				_, _ = append(&out_flags, ct.Tuple_Elem_Flags{.Rest})
				_, _ = append(&out_names, en)
				continue
			}
		}

		if (.Rest in ef) && len(out_flags) > 0 && (.Rest in out_flags[len(out_flags) - 1]) {
			merged_el, _ := ct.make_union2(&c.store, out_elems[len(out_elems) - 1], el)
			out_elems[len(out_elems) - 1] = merged_el
			merged_adjacent_rest = true
			continue
		}
		if len(out_elems) >= MAX_TUPLE_ELEMENTS {
			_emit_complexity_limit_once(c, span, "tuple_element_limit")
			return ct.TYPE_ERROR
		}
		if en != str.ATOM_NONE {
			has_any_name = true
		}
		_, _ = append(&out_elems, el)
		_, _ = append(&out_flags, ef)
		_, _ = append(&out_names, en)
	}

	// Collapse merged adjacent unbounded variadic array spreads `[...A[], ...B[]]` -> `(A | B)[]`
	// (while preserving single `[...T[]]` tuple contextualization in destructuring).
	if merged_adjacent_rest && len(out_elems) == 1 && (.Rest in out_flags[0]) && !has_any_name {
		return make_array_type(c, out_elems[0], is_readonly)
	}
	// Collapse single variadic spread over a homomorphic tuple/array mapped type (`[...{ [I in keyof T]: F<T[I]> }]`)
	// when its effective mutability matches `is_readonly` (e.g. `Unzip<[...T]>` -> `Unzip<T>`).
	if len(out_elems) == 1 && (.Variadic in out_flags[0]) && !has_any_name && ct.store_kind(&c.store, out_elems[0]) == .Mapped {
		if m_src, _, m_ok := _get_homomorphic_mapped_source(c, out_elems[0]); m_ok {
			if is_arr_tup, src_ro := _is_array_or_tuple_base_for_mapped(c, m_src); is_arr_tup {
				if md := ct.store_mapped(&c.store, out_elems[0]); md != nil {
					mapped_ro := src_ro
					switch md.readonly_mod {
					case .None:
					case .Add:
						mapped_ro = true
					case .Remove:
						mapped_ro = false
					}
					if mapped_ro == is_readonly {
						return out_elems[0]
					}
				}
			}
		}
	}

	names_arg := out_names[:] if has_any_name else nil
	res, _ := ct.make_tuple_type(&c.store, out_elems[:], out_flags[:], names_arg, is_readonly)
	return res
}

// Recursively compute the base constraint of a substituted mapped-type template (e.g. from
// `{ [T in TB]: keyof DB[T] & string }[TB]` or `{ [T in TB]: `${T & string}.${keyof DB[T] & string}` }[TB]`),
// cleanly reducing nested `.Indexed_Access`, `.Conditional`, `.Template_Literal`, `.Intersection`, `.Union`!
@(private = "file", require_results)
_reduce_indexed_access_sub_constraint :: proc(c: ^Checker, id: ct.Type_Id, depth: int, act_in: ^_Cond_Base_Active = nil) -> ct.Type_Id {
	if depth >= 8 || id == ct.TYPE_NONE || c.eval_depth >= MAX_EVAL_DEPTH {
		return id
	}
	act := act_in if act_in != nil else c.active_cond_base
	#partial switch ct.store_kind(&c.store, id) {
	case .Conditional:
		next := _get_conditional_base_constraint_rec(c, id, act, max(depth + 1, act.cur_depth + 1)) if act != nil else get_conditional_base_constraint(c, id)
		if next != id && next != ct.TYPE_NONE && next != ct.TYPE_UNKNOWN {
			return next
		}
	case .Indexed_Access:
		if next := get_indexed_access_base_constraint(c, id, depth + 1, act); next != id && next != ct.TYPE_NONE {
			return next
		}
	case .Template_Literal:
		if next := get_template_literal_base_constraint(c, id, act); next != id && next != ct.TYPE_NONE {
			return next
		}
	case .String_Mapping:
		if next := get_string_mapping_base_constraint(c, id); next != id && next != ct.TYPE_NONE {
			return next
		}
	case .Mapped:
		if resolved := eval_mapped_type(c, id); resolved != id && resolved != ct.TYPE_NONE {
			return _reduce_indexed_access_sub_constraint(c, resolved, depth + 1, act)
		}
	case .Substitution:
		if sub := ct.store_substitution(&c.store, id); sub != nil {
			if !sub.is_no_infer && sub.constraint != ct.TYPE_NONE && sub.constraint != ct.TYPE_UNKNOWN && sub.constraint != id {
				return _reduce_indexed_access_sub_constraint(c, sub.constraint, depth + 1, act)
			}
			return _reduce_indexed_access_sub_constraint(c, sub.base_type, depth + 1, act)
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
					bm := _reduce_indexed_access_sub_constraint(c, m, depth + 1, act)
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
					bm := _reduce_indexed_access_sub_constraint(c, m, depth + 1, act)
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

@(private = "file", require_results)
_mapped_could_access_optional_prop :: proc(c: ^Checker, obj_id, index_type: ct.Type_Id) -> bool {
	if obj_id == ct.TYPE_NONE || ct.store_kind(&c.store, obj_id) != .Object {
		return false
	}
	ensure_object_members_resolved(c, obj_id)
	obj := ct.store_object(&c.store, obj_id)
	if obj == nil {
		return false
	}
	idx_con := get_base_constraint_type(c, index_type)
	if idx_con == ct.TYPE_NONE || idx_con == ct.TYPE_UNKNOWN {
		return false
	}
	props := ct.object_props(&c.store, obj)
	for i in 0 ..< len(props) {
		p := ct.object_props(&c.store, ct.store_object(&c.store, obj_id))[i]
		if .Optional not_in p.flags {
			continue
		}
		key_t := _prop_key_type(c, p.name, p.flags)
		if is_type_assignable_to(c, key_t, idx_con) {
			return true
		}
	}
	return false
}

// Substitute index type `index_type` for the mapped type parameter `P` in `{ [P in K]: F<P> }`
// (matches `tsgo`'s `substituteIndexedMappedType`), used when computing base constraints of
// deferred `Indexed_Access` on deferred `Mapped` types!
@(private = "package", require_results)
substitute_indexed_mapped_type :: proc(
	c: ^Checker,
	mapped_id, index_type: ct.Type_Id,
	concrete_obj: ct.Type_Id = ct.TYPE_NONE,
) -> ct.Type_Id {
	md := _ensure_mapped_template_populated(c, mapped_id)
	if md == nil || md.name_type != ct.TYPE_NONE || md.template_type == ct.TYPE_NONE {
		return ct.TYPE_NONE
	}
	if c.eval_depth >= MAX_EVAL_DEPTH {
		return ct.TYPE_NONE
	}
	data := md^
	c.eval_depth += 1
	defer c.eval_depth -= 1

	sub_m: ct.Mapper_Id
	if data.mapper != ct.MAPPER_ID_NONE {
		sub_m, _ = ct.make_shadow_simple_mapper(&c.store, data.type_param, index_type)
		sub_m, _ = ct.merge_mappers(&c.store, sub_m, data.mapper)
	} else {
		sub_m, _ = ct.make_simple_mapper(&c.store, data.type_param, index_type)
	}
	val := instantiate_type(c, data.template_type, sub_m)
	is_opt := data.optional_mod == .Add
	if !is_opt && data.optional_mod == .None && concrete_obj != ct.TYPE_NONE {
		is_opt = _mapped_could_access_optional_prop(c, concrete_obj, index_type)
	}
	if is_opt && c.opts.strict_null_checks {
		val, _ = ct.make_union2(&c.store, val, ct.TYPE_UNDEFINED)
	} else if data.optional_mod == .Remove && !c.opts.exact_optional_property_types {
		stripped := _strip_undefined(c, val)
		if stripped == val && concrete_obj != ct.TYPE_NONE && ct.store_kind(&c.store, val) == .Indexed_Access {
			// When `-?` strips optionality from a homomorphic template (`Required<Foo>[T]`)
			// whose substituted value is still an indexed access (`Foo[T]`), index the
			// materialized `Required<Foo>` object (`concrete_obj`) so `-?` is preserved.
			ia_concrete, _ := ct.make_indexed_access_type(&c.store, concrete_obj, index_type)
			val = ia_concrete
		} else {
			val = stripped
		}
	}
	return val
}

// Compute the base constraint of a deferred `Indexed_Access` type `Obj[Idx]`, covering:
//   1. `substitute_indexed_mapped_type` for `{ [P in K]: F<P> }[I]` (with recursive template reduction!)
//   2. Homomorphic array/tuple mapped indexing (`Chunks[Index]` where `Chunks extends UnknownArray[]`
//      and `Index extends keyof Chunks` -> `UnknownArray`)
//   3. Intersection base constraints `(A & B)[I]`
//   4. Concrete-key `T["k"]` and index-signature fallbacks.
@(private = "package", require_results)
_index_assignable_to_mapped_constraint :: proc(c: ^Checker, ia_idx, con: ct.Type_Id) -> bool {
	if ia_idx == con || con == ct.TYPE_ANY {
		return true
	}
	if ct.store_kind(&c.store, ia_idx) == .Index && ct.store_kind(&c.store, con) == .Index {
		i1 := ct.store_index_type(&c.store, ia_idx)
		i2 := ct.store_index_type(&c.store, con)
		if i1 != nil && i2 != nil && i1.target == i2.target && (!i2.strings_only || i1.strings_only) {
			return true
		}
	}
	return is_type_assignable_to(c, ia_idx, con)
}

// Per-checker cycle/cutoff invalidation uses `c.base_constraint_cycle_epoch`.

@(private = "file", require_results)
_algebra_has_pending_heritage_dst :: proc "contextless" (c: ^Checker, dst_id: ct.Type_Id) -> bool {
	for entry in c.pending_heritage_merges {
		if entry.dst == dst_id {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_should_defer_live_keyof :: proc(c: ^Checker, obj_id: ct.Type_Id) -> bool {
	if _algebra_has_pending_heritage_dst(c, obj_id) {
		return true
	}
	oh := ct.store_header(&c.store, obj_id)
	if oh == nil || (.Members_Resolving not_in oh.object_flags) {
		return false
	}
	if .Class in oh.object_flags {
		return true
	}
	obj := ct.store_object(&c.store, obj_id)
	if obj == nil {
		return true
	}
	if _has_real_decl(obj.decl) {
		if f := binder.get_file(c.pb, obj.decl.file); f != nil && int(obj.decl.node) < len(f.nodes) {
			if _, is_tl := f.nodes[obj.decl.node].(^ast.Ts_Type_Literal); is_tl {
				return false
			}
		}
	}
	if oh.symbol != binder.SYMBOL_ID_NONE && (.Interface in oh.object_flags) {
		if sym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, oh.symbol)); sym != nil {
			has_iface := false
			it := binder.symbol_decl_iter(c.pb, sym)
			for ref in binder.symbol_decl_next(&it) {
				f := binder.get_file(c.pb, ref.file)
				if f == nil || int(ref.node) >= len(f.nodes) {
					continue
				}
				if iface, is_if := f.nodes[ref.node].(^ast.Ts_Interface_Declaration); is_if && iface != nil {
					has_iface = true
					if len(iface.extends) > 0 {
						return true
					}
				}
			}
			if has_iface {
				return false
			}
		}
	}
	return true
}

@(private = "file", require_results)
_is_any_constraint_mapped_object :: proc(c: ^Checker, id: ct.Type_Id, depth: int = 0) -> bool {
	if depth >= 8 || id == ct.TYPE_NONE {
		return false
	}
	if orig_mapped, has_orig := _steady_type_map_get(&c.mapped_homomorphic_src, id); has_orig &&
		ct.store_kind(&c.store, orig_mapped) == .Mapped {
		if orig_md := ct.store_mapped(&c.store, orig_mapped); orig_md != nil && orig_md.name_type == ct.TYPE_NONE {
			con := orig_md.constraint_type
			if ct.store_kind(&c.store, con) == .Conditional {
				con = eval_conditional_type(c, con)
			}
			if con == ct.TYPE_ANY {
				return true
			}
			if idx := ct.store_index_type(&c.store, con); idx != nil {
				hs := _unwrap_algebra_wrapper(c, _mapped_resolve_index_target(c, orig_md^, idx.target))
				return _is_any_constraint_mapped_object(c, hs, depth + 1)
			}
		}
	}
	return false
}

@(private = "file", require_results)
_is_opaque_instantiable_member :: proc(c: ^Checker, id: ct.Type_Id, depth: int = 0) -> bool {
	if id == ct.TYPE_NONE || depth >= 8 {
		return false
	}
	#partial switch ct.store_kind(&c.store, id) {
	case .Type_Parameter, .Substitution, .Index, .Indexed_Access, .Conditional:
		return true
	case .Mapped:
		return _is_instantiable_type(c, id)
	case .Intersection:
		if inter := ct.store_intersection(&c.store, id); inter != nil {
			for m in inter.types {
				if _is_opaque_instantiable_member(c, m, depth + 1) {
					return true
				}
			}
		}
	}
	return false
}

@(private = "package", require_results)
get_indexed_access_base_constraint :: proc(c: ^Checker, ia_id: ct.Type_Id, depth: int = 0, act_in: ^_Cond_Base_Active = nil) -> ct.Type_Id {
	if ia_id == ct.TYPE_NONE || c.eval_depth >= MAX_EVAL_DEPTH {
		return ia_id
	}
	if cached, hit := _steady_type_map_get(&c.base_constraint_memo, ia_id); hit {
		return cached
	}
	act := act_in if act_in != nil else c.active_cond_base
	if act != nil {
		if act.visited_nodes >= _COND_BASE_MAX_VISITED || act.cur_depth >= _COND_BASE_MAX_DEPTH {
			act.hit_cycle = true
			act.hit_depth_cutoff = true
			c.base_constraint_cycle_epoch += 1
			return ia_id
		}
	}
	if depth >= 8 || c.base_constraint_active_len >= 8 || c.base_constraint_active_len >= len(c.base_constraint_active) {
		c.base_constraint_cycle_epoch += 1
		if act != nil {
			act.hit_cycle = true
			act.hit_depth_cutoff = true
		}
		return ia_id
	}
	for i in 0 ..< c.base_constraint_active_len {
		if c.base_constraint_active[i] == ia_id {
			c.base_constraint_cycle_epoch += 1
			if act != nil {
				act.hit_cycle = true
			}
			return ia_id
		}
	}
	ia := ct.store_indexed_access(&c.store, ia_id)
	if ia == nil {
		return ia_id
	}
	ia_obj := ia.object_type
	ia_idx := ia.index_type

	prev_act_depth := 0
	if act != nil {
		act.visited_nodes += 1
		prev_act_depth = act.cur_depth
		act.cur_depth = max(act.cur_depth + 1, depth)
	}
	defer if act != nil {
		act.cur_depth = prev_act_depth
	}

	c.base_constraint_active[c.base_constraint_active_len] = ia_id
	c.base_constraint_active_len += 1
	defer c.base_constraint_active_len -= 1

	hits_before := c.instantiation_limit_hits
	cycle_before := c.base_constraint_cycle_epoch
	res := _get_indexed_access_base_constraint_uncached(c, ia_id, ia_obj, ia_idx, depth, act)
	if _can_steady_cache(c, hits_before) &&
		c.base_constraint_cycle_epoch == cycle_before &&
		(act == nil || (!act.hit_cycle && !act.hit_depth_cutoff)) &&
		res != ct.TYPE_NONE && res != ct.TYPE_ERROR {
		_steady_type_map_put(&c.base_constraint_memo, ia_id, res)
	}
	return res
}

@(private = "file", require_results)
_get_indexed_access_base_constraint_uncached :: proc(
	c: ^Checker,
	ia_id, ia_obj, ia_idx: ct.Type_Id,
	depth: int,
	act: ^_Cond_Base_Active,
) -> ct.Type_Id {
	c.eval_depth += 1
	defer c.eval_depth -= 1

	// 1. Direct `Indexed_Access` on a deferred `.Mapped` type (`{ [P in K]: F<P> }[I]`):
	//    substitute `P -> I` in `F<P>` (matching `tsgo`'s `substituteIndexedMappedType`)
	//    and recursively reduce nested templates (`.Template_Literal`, `.Intersection`, `.Conditional`, etc.)!
	if ct.store_kind(&c.store, ia_obj) == .Tuple {
		if lit := ct.store_literal(&c.store, ia_idx); lit != nil && lit.kind == .String && lit.str_atom == c.atom_length {
			return ct.TYPE_NUMBER
		}
		// P9b: Simplify `[R][R extends unknown ? 0 : never]` / `[R][R extends any ? 0 : never]`
		// (classic pre-TS-5.4 `StaticNoInfer<R>` / `DoNotInfer<R>` encoding) directly to `R`'s base constraint!
		if ct.store_kind(&c.store, ia_idx) == .Conditional {
			if tup := ct.store_tuple(&c.store, ia_obj); tup != nil &&
				len(tup.elem_types) == 1 && len(tup.elem_flags) == 1 &&
				(tup.elem_flags[0] & {.Optional, .Rest, .Variadic}) == {} {
				elem0 := tup.elem_types[0]
				if cd := ct.store_conditional(&c.store, ia_idx); cd != nil && len(cd.infer_params) == 0 {
					inst_ext := instantiate_type(c, cd.extends_type, cd.mapper)
					if inst_ext == ct.TYPE_UNKNOWN || inst_ext == ct.TYPE_ANY {
						t_br := get_conditional_true_type(c, ia_idx)
						if t_lit := ct.store_literal(&c.store, t_br); t_lit != nil && t_lit.kind == .Number && t_lit.num_val == 0 {
							return _reduce_indexed_access_sub_constraint(c, elem0, depth + 1, act)
						}
					}
				}
			}
		}
	}
	if ct.store_kind(&c.store, ia_obj) == .Mapped {
		if md := _ensure_mapped_template_populated(c, ia_obj); md != nil && md.template_type != ct.TYPE_NONE {
			// `md.constraint_type` is already in `md.mapper`'s target space — do NOT double-instantiate!
			con := md.constraint_type
			if md.name_type == ct.TYPE_NONE {
				if _index_assignable_to_mapped_constraint(c, ia_idx, con) {
					if sub := substitute_indexed_mapped_type(c, ia_obj, ia_idx); sub != ct.TYPE_NONE && sub != ia_id {
						return _reduce_indexed_access_sub_constraint(c, sub, depth + 1, act)
					}
				}
			} else if con != ct.TYPE_NONE {
				// Key-remapped mapped type `{ [K in C as N]: Template }[I]`:
				// every property value in the mapped type is an instantiation of `Template` for some `K in C`.
				// When `I` is `keyof M` (or assignable to `keyof M`), substituting `K -> C` gives a sound
				// upper bound (`Values<{ [K in keyof T as K & string]: { src: K; logic: T[K] } }>`).
				idx_matches_mapped := false
				if idx_t := ct.store_index_type(&c.store, ia_idx); idx_t != nil && idx_t.target == ia_obj {
					idx_matches_mapped = true
				} else if _index_assignable_to_mapped_constraint(c, ia_idx, eval_keyof_type(c, ia_obj)) {
					idx_matches_mapped = true
				}
				if idx_matches_mapped {
					data := md^
					sub_key := con
					if _mapped_name_type_is_subset_of_param(c, data.name_type, data.type_param, 0) {
						remapped_con := get_index_of_remapped_mapped_constraint(c, ia_obj)
						if remapped_con != ct.TYPE_NONE && remapped_con != ct.TYPE_ERROR && remapped_con != ct.TYPE_NEVER {
							sub_key = remapped_con
						}
					}
					sub_m: ct.Mapper_Id
					if data.mapper != ct.MAPPER_ID_NONE {
						sub_m, _ = ct.make_shadow_simple_mapper(&c.store, data.type_param, sub_key)
						sub_m, _ = ct.merge_mappers(&c.store, sub_m, data.mapper)
					} else {
						sub_m, _ = ct.make_simple_mapper(&c.store, data.type_param, sub_key)
					}
					val := instantiate_type(c, data.template_type, sub_m)
					if data.optional_mod == .Add && c.opts.strict_null_checks {
						val, _ = ct.make_union2(&c.store, val, ct.TYPE_UNDEFINED)
					} else if data.optional_mod == .Remove {
						val = _strip_undefined(c, val)
					}
					if val != ct.TYPE_NONE && val != ia_id {
						return _reduce_indexed_access_sub_constraint(c, val, depth + 1, act)
					}
				}
			}
		}
	}

	// Distribute `(A & B)[K]` base constraint over intersection members (`A[K] & B[K]`) when
	// there are 2+ non-`{}` members (skipping `NonNullable<X>` = `X & {}`, whose base constraint
	// strips `null | undefined` via `get_base_constraint_type(c, ia_obj)` below!).
	if ct.store_kind(&c.store, ia_obj) == .Intersection {
		if inter := ct.store_intersection(&c.store, ia_obj); inter != nil && len(inter.types) > 1 {
			non_empty_count := 0
			for m in inter.types {
				if m != ct.TYPE_EMPTY_OBJECT {
					non_empty_count += 1
				}
			}
			if non_empty_count >= 2 {
				// D-2: For a single concrete property key on an intersection (e.g.
				// `(K & { readonly config: C })['type']` where `K extends PQHKTBase` uses polymorphic `this`),
				// resolve via `get_property_of_type(c, base_obj_inter, prop_atom)` so polymorphic `this`
				// binds to the FULL intersection receiver instead of each constituent in isolation!
				if prop_atom, is_concrete := _concrete_prop_atom_from_key(c, ia_idx); is_concrete {
					base_obj_inter := get_base_constraint_type(c, ia_obj)
					if base_obj_inter != ct.TYPE_NONE && base_obj_inter != ct.TYPE_UNKNOWN &&
						base_obj_inter != ct.TYPE_ERROR && base_obj_inter != ct.TYPE_NEVER {
						if prop, found := get_property_of_type(c, base_obj_inter, prop_atom); found {
							pt := prop.type_id
							if (.Optional in prop.flags) && c.opts.strict_null_checks {
								pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
							}
							if pt != ct.TYPE_NONE && pt != ct.TYPE_ERROR && pt != ia_id {
								return pt
							}
						}
					}
				}
				m_stack: [16]ct.Type_Id = ---
				m_copy, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
				if len(m_copy) == len(inter.types) {
					defer if m_heap {
						delete(m_copy, c.heap_alloc)
					}
					p_stack: [16]ct.Type_Id = ---
					parts, p_heap := _stack_or_heap_alloc(ct.Type_Id, p_stack[:], len(m_copy), c.heap_alloc)
					defer if p_heap {
						delete(parts, c.heap_alloc)
					}
					parts_len := 0
					saw_unknown := false
					for m in m_copy {
						if m == ct.TYPE_EMPTY_OBJECT {
							continue
						}
						if sub_ia := eval_indexed_access_type(c, m, ia_idx); sub_ia != ct.TYPE_NONE && sub_ia != ct.TYPE_ERROR && sub_ia != ia_id {
							sub_base := get_indexed_access_base_constraint(c, sub_ia, depth + 1, act) if ct.store_kind(&c.store, sub_ia) == .Indexed_Access else sub_ia
							if sub_base == ct.TYPE_UNKNOWN {
								saw_unknown = true
							} else if sub_base != ct.TYPE_NONE && sub_base != ct.TYPE_ERROR &&
								ct.store_kind(&c.store, sub_base) != .Indexed_Access && parts_len < len(parts) {
								parts[parts_len] = sub_base
								parts_len += 1
							}
						}
					}
					if parts_len > 0 {
						if res, err := ct.make_intersection(&c.store, parts[:parts_len]); err == nil && res != ct.TYPE_NONE && res != ia_id {
							return res
						}
					} else if saw_unknown {
						return ct.TYPE_UNKNOWN
					}
				}
			}
		}
	}

	base_obj := get_base_constraint_type(c, ia_obj)
	if ct.store_kind(&c.store, base_obj) == .Tuple {
		if lit := ct.store_literal(&c.store, ia_idx); lit != nil && lit.kind == .String && lit.str_atom == c.atom_length {
			return ct.TYPE_NUMBER
		}
	}
	if ct.store_kind(&c.store, base_obj) == .Indexed_Access && base_obj == ia_obj {
		base_obj = get_indexed_access_base_constraint(c, ia_obj, depth + 1, act)
	}
	if ct.store_kind(&c.store, base_obj) == .Mapped {
		if resolved := eval_mapped_type(c, base_obj); resolved != ct.TYPE_NONE && resolved != base_obj {
			base_obj = resolved
		} else if md := ct.store_mapped(&c.store, base_obj); md != nil && md.name_type == ct.TYPE_NONE {
			con := md.constraint_type
			if _index_assignable_to_mapped_constraint(c, ia_idx, con) {
				if sub := substitute_indexed_mapped_type(c, base_obj, ia_idx); sub != ct.TYPE_NONE && sub != ia_id {
					return _reduce_indexed_access_sub_constraint(c, sub, depth + 1, act)
				}
			}
		}
	}

	base_idx := get_base_constraint_type(c, ia_idx)

	// 2. Homomorphic array/tuple mapped index (`Chunks[Index]` where `Index extends keyof Chunks`
	//    or `Index extends keyof Chunks & (number | `${number}`)` and `Chunks` is constrained
	//    to an array or tuple): short-circuit BEFORE recursing unless `base_obj` is actually an array or tuple!
	arr_el, _, base_is_arr := get_array_element_type(c, base_obj)
	base_is_tup := !base_is_arr && ct.store_kind(&c.store, base_obj) == .Tuple
	if (base_is_arr || base_is_tup) && _is_homomorphic_array_key_constraint(c, base_idx, ia_obj, base_obj, 0) {
		if base_is_arr {
			return arr_el
		}
		return _tuple_element_union(c, base_obj)
	}
	base_idx_has_index := ct.store_kind(&c.store, base_idx) == .Index
	base_idx_has_number := false
	if !base_idx_has_index && ct.store_kind(&c.store, base_idx) == .Intersection {
		if bi_inter := ct.store_intersection(&c.store, base_idx); bi_inter != nil {
			for m in bi_inter.types {
				mk := ct.store_kind(&c.store, m)
				if mk == .Index {
					base_idx_has_index = true
				} else if m == ct.TYPE_NUMBER {
					base_idx_has_number = true
				} else if mk == .Template_Literal {
					if tl := ct.store_template_literal(&c.store, m); tl != nil &&
						len(tl.types) == 1 && tl.types[0] == ct.TYPE_NUMBER &&
						len(tl.texts) == 2 && len(tl.texts[0]) == 0 && len(tl.texts[1]) == 0 {
						base_idx_has_number = true
					}
				}
			}
		}
	}
	if base_idx_has_number {
		if base_is_arr {
			return arr_el
		}
		if base_is_tup {
			return _tuple_element_union(c, base_obj)
		}
	}
	if base_idx_has_index {
		if str_val, has_str := get_index_value_of_type(c, base_obj, ct.TYPE_STRING); has_str {
			if sym_val, has_sym := get_index_value_of_type(c, base_obj, ct.TYPE_ES_SYMBOL); has_sym {
				u, _ := ct.make_union2(&c.store, str_val, sym_val)
				return u
			}
			return str_val
		}
		if num_val, has_num := get_index_value_of_type(c, base_obj, ct.TYPE_NUMBER); has_num {
			return num_val
		}
		// Pure template-literal index-signature object (no named properties, e.g.
		// `{ [Method: `$${Lowercase<string>}`]: Endpoint }`): `O[M]` for `M extends keyof O`
		// has base constraint equal to the union of its template index value types.
		if base_obj != ia_obj && base_obj != ct.TYPE_NONE && ct.store_kind(&c.store, base_obj) == .Object {
			ensure_object_members_resolved(c, base_obj)
			if bobj := ct.store_object(&c.store, base_obj); bobj != nil &&
				len(ct.object_props(&c.store, bobj)) == 0 {
				bidxs := ct.object_index_infos(&c.store, bobj)
				if len(bidxs) == 1 && ct.store_kind(&c.store, bidxs[0].key_type) == .Template_Literal {
					return bidxs[0].value_type
				}
			}
		}
	}

	// 3. Intersection base object: for concrete property keys, resolve via `get_property_of_type`
	//    on the full intersection so polymorphic `this` receives `base_obj`; otherwise try indexing
	//    each constituent with original `ia_idx` first, then `base_idx`.
	if ct.store_kind(&c.store, base_obj) == .Intersection {
		if prop_atom, is_concrete := _concrete_prop_atom_from_key(c, ia_idx); is_concrete {
			if prop, found := get_property_of_type(c, base_obj, prop_atom); found {
				pt := prop.type_id
				if (.Optional in prop.flags) && c.opts.strict_null_checks {
					pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
				}
				if pt != ct.TYPE_NONE && pt != ct.TYPE_ERROR && pt != ia_id {
					return pt
				}
			}
		}
		if inter := ct.store_intersection(&c.store, base_obj); inter != nil && len(inter.types) > 0 {
			m_stack: [16]ct.Type_Id = ---
			m_copy, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
			if len(m_copy) == len(inter.types) {
				defer if m_heap {
					delete(m_copy, c.heap_alloc)
				}
				r_stack: [16]ct.Type_Id = ---
				r_buf, r_heap := _stack_or_heap_alloc(ct.Type_Id, r_stack[:], len(m_copy), c.heap_alloc)
				defer if r_heap {
					delete(r_buf, c.heap_alloc)
				}
				r_len := 0
				saw_unknown := false
				for m in m_copy {
					ev := eval_indexed_access_type(c, m, ia_idx)
					if ct.store_kind(&c.store, ev) == .Indexed_Access && base_idx != ia_idx {
						ev = eval_indexed_access_type(c, m, base_idx)
					}
					if ev == ct.TYPE_UNKNOWN {
						saw_unknown = true
					} else if ev != ct.TYPE_NONE && ev != ct.TYPE_ERROR &&
						ct.store_kind(&c.store, ev) != .Indexed_Access && r_len < len(r_buf) {
						r_buf[r_len] = ev
						r_len += 1
					}
				}
				if r_len == 1 {
					return r_buf[0]
				}
				if r_len > 1 {
					res, _ := ct.make_intersection(&c.store, r_buf[:r_len])
					return res
				}
				if saw_unknown {
					return ct.TYPE_UNKNOWN
				}
			}
		}
	}

	// 4. General base constraint evaluation: try `base_obj[ia_idx]` then `base_obj[base_idx]`.
	if base_obj != ia_obj && base_obj != ct.TYPE_NONE && base_obj != ct.TYPE_UNKNOWN {
		ev := eval_indexed_access_type(c, base_obj, ia_idx)
		if ev != ia_id && ev != ct.TYPE_NONE && ct.store_kind(&c.store, ev) != .Indexed_Access {
			return ev
		}
	}
	if base_obj != ct.TYPE_UNKNOWN && (base_obj != ia_obj || base_idx != ia_idx) {
		ev := eval_indexed_access_type(c, base_obj, base_idx)
		if ev != ia_id && ev != ct.TYPE_NONE {
			return ev
		}
	}
	// P15: If `base_obj` has a `string` index signature of `any` (e.g. `Record<any, any>[K]`,
	// `Record<string, any>[K]`, `{ [k: string]: any }[K]`), its base constraint for any key is `any`.
	if base_obj != ct.TYPE_NONE && base_obj != ct.TYPE_UNKNOWN && base_obj != ct.TYPE_ERROR {
		if str_val, has_str := get_index_value_of_type(c, base_obj, ct.TYPE_STRING); has_str && str_val == ct.TYPE_ANY {
			return ct.TYPE_ANY
		}
	}
	return ia_id
}

// Resolve target concrete-key `T["k"]` (or chained `T["_zod"]["def"]` or `(T & B)["k"]`)
// to its explicit named property type on `base_constraint(T)` — matching TypeScript's rule
// that assigning to `T["k"]` is checked against `base_constraint(T)["k"]` ONLY when `"k"` is
// a single concrete key naming an EXPLICIT property (NEVER an index signature like `Record<string, V>`
// and NEVER a union/generic key `T[K]`)!
@(private = "package", require_results)
get_concrete_key_property_of_indexed_access :: proc(
	c: ^Checker,
	ia_id: ct.Type_Id,
	depth: int = 0,
) -> (ct.Type_Id, bool) {
	if depth >= 6 || ia_id == ct.TYPE_NONE || c.eval_depth >= MAX_EVAL_DEPTH {
		return ct.TYPE_NONE, false
	}
	ia := ct.store_indexed_access(&c.store, ia_id)
	if ia == nil {
		return ct.TYPE_NONE, false
	}
	ia_obj := ia.object_type
	ia_idx := ia.index_type

	// Key must be (or have base constraint equal to) a SINGLE concrete property name, OR `number`
	// (matching `tsgo` `checker.go:27217` where `indexInfo.keyType != numberType` is the sole
	// `AccessFlagsNoIndexSignatures` exclusion so `T[number]` where `T extends string[]` unwraps to `string`).
	prop_atom, is_concrete := _concrete_prop_atom_from_key(c, ia_idx)
	is_num_index := false
	if !is_concrete {
		base_idx := get_base_constraint_type(c, ia_idx)
		prop_atom, is_concrete = _concrete_prop_atom_from_key(c, base_idx)
		if !is_concrete {
			if ia_idx == ct.TYPE_NUMBER || base_idx == ct.TYPE_NUMBER {
				is_num_index = true
			} else {
				return ct.TYPE_NONE, false
			}
		}
	}

	c.eval_depth += 1
	defer c.eval_depth -= 1

	base_obj := ct.TYPE_NONE
	if ct.store_kind(&c.store, ia_obj) == .Indexed_Access {
		if nested, ok := get_concrete_key_property_of_indexed_access(c, ia_obj, depth + 1); ok {
			base_obj = nested
		} else {
			base_obj = get_indexed_access_base_constraint(c, ia_obj)
		}
	} else {
		base_obj = get_base_constraint_type(c, ia_obj)
	}
	if base_obj == ct.TYPE_ANY {
		return ct.TYPE_ANY, true
	}
	if base_obj == ct.TYPE_NONE || base_obj == ct.TYPE_UNKNOWN || base_obj == ct.TYPE_ERROR {
		return ct.TYPE_NONE, false
	}
	if ct.store_kind(&c.store, base_obj) == .Mapped {
		if resolved := eval_mapped_type(c, base_obj); resolved != ct.TYPE_NONE {
			base_obj = resolved
		}
	}

	if is_num_index {
		if arr_el, _, is_arr := get_array_element_type(c, base_obj); is_arr {
			return arr_el, true
		}
		if ct.store_kind(&c.store, base_obj) == .Object {
			ensure_object_members_resolved(c, base_obj)
			if obj := ct.store_object(&c.store, base_obj); obj != nil {
				for idx_info in ct.object_index_infos(&c.store, obj) {
					if idx_info.key_type == ct.TYPE_NUMBER {
						return idx_info.value_type, true
					}
				}
			}
		}
		return ct.TYPE_NONE, false
	}

	// Only explicit named properties (get_property_of_type does NOT fall back to index signatures!).
	if prop, ok := get_property_of_type(c, base_obj, prop_atom); ok {
		pt := prop.type_id
		if (.Optional in prop.flags) && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
			pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
		}
		return pt, true
	}
	return ct.TYPE_NONE, false
}

// =============================================================================
// Reduced Intersection Construction (`Literal & {}`, Disjoint Object Reduction)
// =============================================================================

@(private = "file", require_results)
_is_empty_obj_for_lit_reduction :: proc(c: ^Checker, id: ct.Type_Id) -> bool {
	if id == ct.TYPE_EMPTY_OBJECT {
		return true
	}
	h := ct.store_header(&c.store, id)
	if h == nil || h.kind != .Object || (.Anonymous not_in h.object_flags) ||
		(.Reference in h.object_flags) || (.Members_Resolved not_in h.object_flags) {
		return false
	}
	obj := ct.store_object(&c.store, id)
	return obj != nil &&
		len(ct.object_props(&c.store, obj)) == 0 &&
		len(ct.object_call_sigs(&c.store, obj)) == 0 &&
		len(ct.object_construct_sigs(&c.store, obj)) == 0 &&
		len(ct.object_index_infos(&c.store, obj)) == 0
}

@(private = "file", require_results)
_simplify_single_intersection :: proc(c: ^Checker, id: ct.Type_Id) -> ct.Type_Id {
	if ct.store_kind(&c.store, id) != .Intersection {
		return id
	}
	inter := ct.store_intersection(&c.store, id)
	if inter == nil || len(inter.types) < 2 {
		return id
	}

	// 1. Single zero-copy scan for both `.Literal & {}` reduction AND unresolved concrete `.Object` members.
	//    When all `.Object` constituents are already `.Members_Resolved`, `ct.make_intersection` already
	//    checked discriminant disjointness, so we skip copying `inter.types` and `could_contain_type_variables`!
	has_lit := false
	has_empty := false
	cand_obj_count := 0
	unresolved_obj_count := 0
	for m in inter.types {
		mh := ct.store_header(&c.store, m)
		if mh == nil {
			continue
		}
		if mh.kind == .Literal && (mh.flags & ct.TYPE_FLAGS_NULLABLE) == {} {
			has_lit = true
		} else if mh.kind == .Object {
			if _is_empty_obj_for_lit_reduction(c, m) {
				has_empty = true
			}
			if (.Reference not_in mh.object_flags) && (.Members_Resolving not_in mh.object_flags) {
				cand_obj_count += 1
				if .Members_Resolved not_in mh.object_flags {
					unresolved_obj_count += 1
				}
			}
		}
	}
	if has_lit && has_empty {
		m_stack: [16]ct.Type_Id = ---
		kept, k_heap := _stack_or_heap_alloc(ct.Type_Id, m_stack[:], len(inter.types), c.heap_alloc)
		if len(kept) == len(inter.types) {
			defer if k_heap {
				delete(kept, c.heap_alloc)
			}
			n := 0
			for m in inter.types {
				if _is_empty_obj_for_lit_reduction(c, m) {
					continue
				}
				kept[n] = m
				n += 1
			}
			if n == 1 {
				return kept[0]
			}
			if n > 1 && n < len(inter.types) {
				res, _ := ct.make_intersection(&c.store, kept[:n])
				return res
			}
		}
	}

	// 2. Concrete non-generic `.Object` disjoint-property reduction (only when >= 2 candidate
	//    non-reference `.Object` constituents exist AND at least one was not yet resolved!).
	if cand_obj_count >= 2 && unresolved_obj_count > 0 &&
		c.resolving_type_alias_depth == 0 && c.members_resolving_depth == 0 {
		m_stack: [16]ct.Type_Id = ---
		m_copy, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
		if len(m_copy) == len(inter.types) {
			defer if m_heap {
				delete(m_copy, c.heap_alloc)
			}
			concrete_count := 0
			resolved_any := false
			for m in m_copy {
				if mh := ct.store_header(&c.store, m); mh != nil && mh.kind == .Object &&
					(.Reference not_in mh.object_flags) && (.Members_Resolving not_in mh.object_flags) &&
					!could_contain_type_variables(c, m) {
					concrete_count += 1
					if .Members_Resolved not_in mh.object_flags {
						ensure_object_members_resolved(c, m)
						resolved_any = true
					}
				}
			}
			if concrete_count >= 2 && resolved_any {
				// Re-check discriminant/boolean disjointness now that concrete objects are resolved.
				for i in 0 ..< len(m_copy) {
					hi := ct.store_header(&c.store, m_copy[i])
					if hi == nil || hi.kind != .Object || (.Members_Resolved not_in hi.object_flags) {
						continue
					}
					oi := ct.store_object(&c.store, m_copy[i])
					if oi == nil || len(ct.object_props(&c.store, oi)) == 0 {
						continue
					}
					for j in i + 1 ..< len(m_copy) {
						hj := ct.store_header(&c.store, m_copy[j])
						if hj == nil || hj.kind != .Object || (.Members_Resolved not_in hj.object_flags) {
							continue
						}
						oj := ct.store_object(&c.store, m_copy[j])
						if oj == nil || len(ct.object_props(&c.store, oj)) == 0 {
							continue
						}
						if ct.are_object_props_discriminant_disjoint(&c.store, oi, oj) {
							return ct.TYPE_NEVER
						}
					}
				}
			}
		}
	}
	return id
}

@(private = "package", require_results)
make_reduced_intersection :: proc(c: ^Checker, members: []ct.Type_Id) -> ct.Type_Id {
	raw, _ := ct.make_intersection(&c.store, members)
	k := ct.store_kind(&c.store, raw)
	if k == .Intersection {
		return _simplify_single_intersection(c, raw)
	}
	if k == .Union {
		u := ct.store_union(&c.store, raw)
		if u == nil || len(u.types) == 0 {
			return raw
		}
		has_inter := false
		for m in u.types {
			if ct.store_kind(&c.store, m) == .Intersection {
				has_inter = true
				break
			}
		}
		if !has_inter {
			return raw
		}
		u_stack: [16]ct.Type_Id = ---
		u_copy, u_heap := _stack_or_heap_copy(u.types, u_stack[:], c.heap_alloc)
		if len(u_copy) != len(u.types) {
			return raw
		}
		defer if u_heap {
			delete(u_copy, c.heap_alloc)
		}
		changed := false
		for m, i in u_copy {
			sm := _simplify_single_intersection(c, m)
			if sm != m {
				u_copy[i] = sm
				changed = true
			}
		}
		if !changed {
			return raw
		}
		res, _ := ct.make_union(&c.store, u_copy)
		return res
	}
	return raw
}

// =============================================================================
// Shared Internal Helpers
// =============================================================================

// Return true iff `id` is or transitively contains an uninstantiated type parameter or deferred type-level operator.
@(private = "package")
_merge_overlapping_literal_mapped_keys :: proc(c: ^Checker, keys: ^[dynamic]ct.Type_Id) {
	n := len(keys^)
	if n < 2 {
		return
	}
	// O(N) pre-scan: plain interned `.String_Literal`s are already unique by `str_atom`, so
	// overlapping property atoms can ONLY occur when at least one key is `.Enum_Literal` or `.Number_Literal`.
	has_overlap_candidate := false
	for k in keys^ {
		kf := ct.store_flags(&c.store, k)
		if (.Enum_Literal in kf) || (.Number_Literal in kf) {
			has_overlap_candidate = true
			break
		}
	}
	if !has_overlap_candidate {
		return
	}

	// O(N) hash-map merge for large key sets (> 32) containing enum or number literals.
	if n > 32 {
		seen, m_err := make(map[str.Atom]int, n, c.heap_alloc)
		if m_err != nil {
			return
		}
		defer delete(seen)

		write_idx := 0
		for i in 0 ..< n {
			k := keys^[i]
			ai := _mapped_literal_key_atom(c, k)
			if ai == str.ATOM_NONE {
				keys^[write_idx] = k
				write_idx += 1
				continue
			}
			if prev_idx, exists := seen[ai]; exists {
				if keys^[prev_idx] != k {
					keys^[prev_idx], _ = ct.make_union2(&c.store, keys^[prev_idx], k)
				}
			} else {
				seen[ai] = write_idx
				keys^[write_idx] = k
				write_idx += 1
			}
		}
		resize(keys, write_idx)
		return
	}

	// Small key set (<= 32): zero-alloc check before merging.
	has_dup := false
	for i in 0 ..< n {
		ai := _mapped_literal_key_atom(c, keys^[i])
		if ai == str.ATOM_NONE {
			continue
		}
		for j in i + 1 ..< n {
			if _mapped_literal_key_atom(c, keys^[j]) == ai {
				has_dup = true
				break
			}
		}
		if has_dup {
			break
		}
	}
	if !has_dup {
		return
	}

	used, u_err := make([]bool, n, c.heap_alloc)
	if u_err != nil {
		return
	}
	defer delete(used, c.heap_alloc)

	write_idx := 0
	for i in 0 ..< n {
		if used[i] {
			continue
		}
		k := keys^[i]
		ai := _mapped_literal_key_atom(c, k)
		if ai == str.ATOM_NONE {
			keys^[write_idx] = k
			write_idx += 1
			continue
		}
		group := k
		for j in i + 1 ..< n {
			if !used[j] && _mapped_literal_key_atom(c, keys^[j]) == ai {
				used[j] = true
				group, _ = ct.make_union2(&c.store, group, keys^[j])
			}
		}
		keys^[write_idx] = group
		write_idx += 1
	}
	resize(keys, write_idx)
}

@(private = "file", require_results)
_mapped_literal_key_atom :: proc(c: ^Checker, id: ct.Type_Id) -> str.Atom {
	if lit := ct.store_literal(&c.store, id); lit != nil {
		if lit.kind == .String {
			return lit.str_atom
		}
		if lit.kind == .Number {
			return intern_str(c, lit.raw_text)
		}
	}
	return str.ATOM_NONE
}

@(private = "file", require_results)
_is_pure_index_domain_type :: proc "contextless" (c: ^Checker, id: ct.Type_Id) -> bool {
	if id == ct.TYPE_STRING || id == ct.TYPE_NUMBER || id == ct.TYPE_ES_SYMBOL {
		return true
	}
	if ct.store_kind(&c.store, id) == .Union {
		if u := ct.store_union(&c.store, id); u != nil && len(u.types) > 0 {
			for m in u.types {
				if m != ct.TYPE_STRING && m != ct.TYPE_NUMBER && m != ct.TYPE_ES_SYMBOL {
					return false
				}
			}
			return true
		}
	}
	return false
}

// Resolve guaranteed concrete keys of a deferred mapped constraint like `Extract<keyof T, 'b'>`,
// `Exclude<keyof T, 'a'>`, `Exclude<keyof T, 'b'> | 'c'`, or `keyof (T | U)` by substituting
// `keyof T` with `eval_keyof_type(base_constraint(T))`.
@(private = "package", require_results)
_resolve_mapped_constraint_known_keys :: proc(c: ^Checker, id: ct.Type_Id, depth: int) -> ct.Type_Id {
	if id == ct.TYPE_NONE || depth > 8 || c.eval_depth >= MAX_EVAL_DEPTH {
		return id
	}
	k := ct.store_kind(&c.store, id)
	#partial switch k {
	case .Index:
		if idx := ct.store_index_type(&c.store, id); idx != nil {
			base_t := get_base_constraint_type(c, idx.target)
			if base_t != ct.TYPE_NONE && base_t != idx.target && base_t != ct.TYPE_UNKNOWN && base_t != ct.TYPE_ANY {
				return eval_keyof_type(c, base_t)
			}
		}
	case .Type_Parameter:
		if con := get_type_param_constraint(c, id); con != ct.TYPE_NONE && con != id {
			return _resolve_mapped_constraint_known_keys(c, con, depth + 1)
		}
	case .Conditional:
		if cd := ct.store_conditional(&c.store, id); cd != nil {
			data := cd^
			inst_check := instantiate_type(c, data.check_type, data.mapper)
			resolved_check := _resolve_mapped_constraint_known_keys(c, inst_check, depth + 1)
			inst_ext := instantiate_type(c, data.extends_type, data.mapper)
			resolved_ext := _resolve_mapped_constraint_known_keys(c, inst_ext, depth + 1)
			if (resolved_check != inst_check || resolved_ext != inst_ext) &&
				resolved_check != ct.TYPE_NONE && resolved_ext != ct.TYPE_NONE &&
				len(data.infer_params) == 0 {
				if ct.store_kind(&c.store, data.check_type) == .Type_Parameter {
					// P9b: For `Exclude<keyof M, keyof Rec>` (`T extends U ? never : T`) where `U`
					// (`keyof Rec`) is instantiable, `Rec` could instantiate to `{}` (`keyof {} == never`),
					// so the sound upper bound of `Exclude<keyof M, keyof Rec>` is `resolved_check`
					// (`keyof base(M)`), keeping `Omit<M, keyof Rec> & Rec` properly bounded!
					eff_ext := resolved_ext
					if data.is_distributive && _is_instantiable_type(c, inst_ext) {
						true_is_never := data.true_type == ct.TYPE_NEVER
						if !true_is_never && data.true_type == ct.TYPE_NONE {
							if t_ast, _, ok := _get_conditional_branch_ast(c, data.decl, true); ok && t_ast != nil {
								_, true_is_never = _unwrap_paren_type_ast(t_ast).(^ast.Ts_Never_Keyword)
							}
						}
						if true_is_never && _is_cond_false_branch_check_type(c, &data, inst_check) &&
							_is_pure_index_domain_type(c, resolved_check) {
							return resolved_check
						}
					}
					merged := data.mapper
					if ct.store_kind(&c.store, data.extends_type) == .Type_Parameter && eff_ext != inst_ext {
						sm_ext, _ := ct.make_shadow_simple_mapper(&c.store, data.extends_type, eff_ext)
						merged = sm_ext if merged == ct.MAPPER_ID_NONE else merged
						if data.mapper != ct.MAPPER_ID_NONE {
							merged, _ = ct.merge_mappers(&c.store, sm_ext, data.mapper)
						}
					}
					if resolved_check != inst_check {
						sm, _ := ct.make_shadow_simple_mapper(&c.store, data.check_type, resolved_check)
						if merged != ct.MAPPER_ID_NONE {
							merged, _ = ct.merge_mappers(&c.store, sm, merged)
						} else {
							merged = sm
						}
					}
					eval_data := data
					if ct.store_kind(&c.store, data.extends_type) != .Type_Parameter && eff_ext != inst_ext {
						eval_data.extends_type = eff_ext
					}
					return _eval_conditional_loop(c, ct.TYPE_NONE, eval_data, merged, 0)
				}
				eval_data := data
				eval_data.check_type = resolved_check
				eval_data.extends_type = resolved_ext
				if eval_data.is_distributive && ct.store_kind(&c.store, _unwrap_algebra_wrapper(c, resolved_check)) != .Type_Parameter {
					eval_data.is_distributive = false
				}
				return _eval_conditional_loop(c, ct.TYPE_NONE, eval_data, data.mapper, 0)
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
					rm := _resolve_mapped_constraint_known_keys(c, m, depth + 1)
					if rm != m && rm != ct.TYPE_NONE {
						members[i] = rm
						changed = true
					}
				}
				if changed {
					res, _ := ct.make_intersection(&c.store, members)
					return res
				}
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
					rm := _resolve_mapped_constraint_known_keys(c, m, depth + 1)
					if rm != m && rm != ct.TYPE_NONE {
						members[i] = rm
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

@(private = "package", require_results)
_is_numeric_string_template_type :: proc(c: ^Checker, id: ct.Type_Id) -> bool {
	if ct.store_kind(&c.store, id) != .Template_Literal {
		return false
	}
	tl := ct.store_template_literal(&c.store, id)
	if tl == nil || len(tl.types) != 1 || len(tl.texts) != 2 {
		return false
	}
	return tl.texts[0] == "" && tl.texts[1] == "" && tl.types[0] == ct.TYPE_NUMBER
}

@(private = "file", require_results)
_is_homomorphic_array_key_constraint :: proc(
	c: ^Checker,
	id: ct.Type_Id,
	ia_obj, base_obj: ct.Type_Id,
	depth: int,
) -> bool {
	if id == ct.TYPE_NONE || depth > 4 {
		return false
	}
	if id == ct.TYPE_NUMBER || _is_numeric_string_template_type(c, id) {
		return true
	}
	k := ct.store_kind(&c.store, id)
	if k == .Index {
		if idx_info := ct.store_index_type(&c.store, id); idx_info != nil {
			idx_tgt := idx_info.target
			return idx_tgt == ia_obj || idx_tgt == base_obj || get_base_constraint_type(c, idx_tgt) == base_obj
		}
		return false
	}
	if k == .Intersection {
		if inter := ct.store_intersection(&c.store, id); inter != nil {
			for m in inter.types {
				if _is_homomorphic_array_key_constraint(c, m, ia_obj, base_obj, depth + 1) {
					return true
				}
			}
		}
		return false
	}
	if k == .Union {
		if u := ct.store_union(&c.store, id); u != nil && len(u.types) > 0 {
			for m in u.types {
				if !_is_homomorphic_array_key_constraint(c, m, ia_obj, base_obj, depth + 1) {
					return false
				}
			}
			return true
		}
		return false
	}
	return false
}

@(private = "package", require_results)
_has_instantiable_key_source :: proc(c: ^Checker, id: ct.Type_Id, depth: int) -> bool {
	if id == ct.TYPE_NONE || depth > 8 {
		return false
	}
	h := ct.store_header(&c.store, id)
	if h == nil {
		return false
	}
	if (h.flags & ct.TYPE_FLAGS_INSTANTIABLE) != {} {
		return true
	}
	if h.kind == .Intersection {
		if inter := ct.store_intersection(&c.store, id); inter != nil {
			for m in inter.types {
				if _has_instantiable_key_source(c, m, depth + 1) {
					return true
				}
			}
		}
	}
	return false
}

@(private = "package", require_results)
_type_mentions_any_in_slice :: proc(c: ^Checker, id: ct.Type_Id, targets: []ct.Type_Id, depth: int) -> bool {
	if id == ct.TYPE_NONE || len(targets) == 0 || depth > 12 {
		return false
	}
	for t in targets {
		if id == t {
			return true
		}
	}
	h := ct.store_header(&c.store, id)
	if h == nil {
		return false
	}
	#partial switch h.kind {
	case .Union:
		if u := ct.store_union(&c.store, id); u != nil {
			for m in u.types {
				if _type_mentions_any_in_slice(c, m, targets, depth + 1) {
					return true
				}
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, id); inter != nil {
			for m in inter.types {
				if _type_mentions_any_in_slice(c, m, targets, depth + 1) {
					return true
				}
			}
		}
	case .Tuple:
		if tup := ct.store_tuple(&c.store, id); tup != nil {
			for el in tup.elem_types {
				if _type_mentions_any_in_slice(c, el, targets, depth + 1) {
					return true
				}
			}
		}
	case .Object:
		if obj := ct.store_object(&c.store, id); obj != nil {
			for a in ct.object_type_args(&c.store, obj) {
				if _type_mentions_any_in_slice(c, a, targets, depth + 1) {
					return true
				}
			}
		}
	case .Index:
		if ix := ct.store_index_type(&c.store, id); ix != nil {
			return _type_mentions_any_in_slice(c, ix.target, targets, depth + 1)
		}
	case .Indexed_Access:
		if ia := ct.store_indexed_access(&c.store, id); ia != nil {
			return _type_mentions_any_in_slice(c, ia.object_type, targets, depth + 1) ||
				_type_mentions_any_in_slice(c, ia.index_type, targets, depth + 1)
		}
	case .Template_Literal:
		if tl := ct.store_template_literal(&c.store, id); tl != nil {
			for t in tl.types {
				if _type_mentions_any_in_slice(c, t, targets, depth + 1) {
					return true
				}
			}
		}
	case .String_Mapping:
		if sm := ct.store_string_mapping(&c.store, id); sm != nil {
			return _type_mentions_any_in_slice(c, sm.target, targets, depth + 1)
		}
	case .Substitution:
		if sub := ct.store_substitution(&c.store, id); sub != nil {
			return _type_mentions_any_in_slice(c, sub.base_type, targets, depth + 1)
		}
	}
	return false
}

@(private = "file", require_results)
_type_id_in_slice :: proc "contextless" (id: ct.Type_Id, list: []ct.Type_Id) -> bool {
	for x in list {
		if x == id {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_ast_is_non_generic_leaf :: proc "contextless" (tn: ast.Ts_Type) -> bool {
	if tn == nil {
		return true
	}
	#partial switch t in _unwrap_paren_type_ast(tn) {
	case ^ast.Ts_Literal_Type,
		^ast.Ts_Any_Keyword,
		^ast.Ts_Unknown_Keyword,
		^ast.Ts_Never_Keyword,
		^ast.Ts_Void_Keyword,
		^ast.Ts_String_Keyword,
		^ast.Ts_Number_Keyword,
		^ast.Ts_Boolean_Keyword,
		^ast.Ts_Symbol_Keyword,
		^ast.Ts_BigInt_Keyword,
		^ast.Ts_Object_Keyword,
		^ast.Ts_Null_Keyword,
		^ast.Ts_Undefined_Keyword:
		return true
	}
	return false
}

@(private = "file", require_results)
_is_sig_instantiable :: proc(
	c: ^Checker,
	sig_id: ct.Sig_Id,
	depth: int,
	v: ^_Type_Visit_Set,
	bound: []ct.Type_Id,
	mapper: ct.Mapper_Id,
) -> bool {
	sig_ptr := ct.store_signature(&c.store, sig_id)
	if sig_ptr == nil {
		return false
	}
	s := sig_ptr^
	sig_bound_buf: [16]ct.Type_Id = ---
	sig_bound := bound
	sig_v := v
	local_sig_v: _Type_Visit_Set = ---
	if len(s.type_params) > 0 {
		n := min(len(bound), len(sig_bound_buf))
		if n > 0 {
			copy(sig_bound_buf[:n], bound[:n])
		}
		for tp in s.type_params {
			if n < len(sig_bound_buf) {
				sig_bound_buf[n] = tp
				n += 1
			}
		}
		sig_bound = sig_bound_buf[:n]
		local_sig_v.len = 0
		sig_v = &local_sig_v
		for tp in s.type_params {
			if tpd := ct.store_type_param(&c.store, tp); tpd != nil && tpd.constraint != ct.TYPE_NONE {
				if _is_instantiable_type(c, tpd.constraint, depth + 1, sig_v, sig_bound, mapper) {
					return true
				}
			}
		}
	}
	if s.this_param != ct.TYPE_NONE {
		if _is_instantiable_type(c, s.this_param, depth + 1, sig_v, sig_bound, mapper) {
			return true
		}
	}
	for p in s.params {
		if _is_instantiable_type(c, p.type_id, depth + 1, sig_v, sig_bound, mapper) {
			return true
		}
	}
	if _is_instantiable_type(c, s.return_type, depth + 1, sig_v, sig_bound, mapper) {
		return true
	}
	if s.predicate.type_id != ct.TYPE_NONE {
		if _is_instantiable_type(c, s.predicate.type_id, depth + 1, sig_v, sig_bound, mapper) {
			return true
		}
	}
	return false
}

@(private = "package", require_results)
_is_instantiable_type :: proc(
	c: ^Checker,
	id: ct.Type_Id,
	depth: int = 0,
	visited: ^_Type_Visit_Set = nil,
	bound: []ct.Type_Id = nil,
	mapper: ct.Mapper_Id = ct.MAPPER_ID_NONE,
	uncertain: ^bool = nil,
) -> bool {
	if id < ct.TYPE_FIRST_DYNAMIC {
		return false
	}
	if depth >= 16 {
		if uncertain != nil {
			uncertain^ = true
		}
		return false
	}
	h := ct.store_header(&c.store, id)
	if h == nil {
		return false
	}
	// Perf-6: O(1) bitflag cache on `Type_Header.object_flags` for unbound unmapped queries!
	can_flag_cache := len(bound) == 0 && mapper == ct.MAPPER_ID_NONE
	if can_flag_cache && (.Instantiable_Checked in h.object_flags) {
		return .Is_Instantiable in h.object_flags
	}
	if h.kind == .Type_Parameter {
		if len(bound) > 0 && _type_id_in_slice(id, bound) {
			return false
		}
		if mapper != ct.MAPPER_ID_NONE {
			if mapped, ok := ct.mapper_lookup(&c.store, mapper, id); ok {
				local_mv: _Type_Visit_Set = ---
				local_mv.len = 0
				return _is_instantiable_type(c, mapped, depth + 1, &local_mv, bound, ct.MAPPER_ID_NONE, uncertain)
			}
		}
		return true
	}
	local_v: _Type_Visit_Set = ---
	v := visited
	if v == nil || mapper != ct.MAPPER_ID_NONE {
		local_v.len = 0
		v = &local_v
	}
	if !_type_visit_enter(v, id) {
		if uncertain != nil {
			uncertain^ = true
		}
		return false
	}

	local_uncertain := false
	child_uncertain := &local_uncertain if can_flag_cache else uncertain
	res := _is_instantiable_type_body(c, id, h, depth, v, bound, mapper, child_uncertain)

	if can_flag_cache {
		if local_uncertain && uncertain != nil {
			uncertain^ = true
		}
		if (res || !local_uncertain) && !c.oom {
			if h_now := ct.store_header(&c.store, id); h_now != nil {
				safe_to_cache := true
				#partial switch h_now.kind {
				case .Object:
					if .Members_Resolving in h_now.object_flags {
						safe_to_cache = false
					} else if .Reference not_in h_now.object_flags && .Anonymous in h_now.object_flags {
						if .Members_Resolved not_in h_now.object_flags {
							safe_to_cache = false
						} else if !res {
							// Deferred class methods can mutate `sig.return_type` in place (e.g. inferring
							// polymorphic `this`); skip caching `false` on callable anonymous objects.
							if obj := ct.store_object(&c.store, id); obj == nil ||
								len(ct.object_call_sigs(&c.store, obj)) > 0 ||
								len(ct.object_construct_sigs(&c.store, obj)) > 0 {
								safe_to_cache = false
							}
						}
					}
				case .Mapped:
					if .Members_Resolving in h_now.object_flags {
						safe_to_cache = false
					} else if md := ct.store_mapped(&c.store, id); md == nil || md.template_type == ct.TYPE_NONE {
						safe_to_cache = false
					}
				case .Tuple:
					if !res && len(c.pending_deferred_types) > 0 {
						if tup := ct.store_tuple(&c.store, id); tup == nil || len(tup.elem_types) == 0 {
							safe_to_cache = false
						}
					}
				}
				if safe_to_cache {
					h_now.object_flags += {.Instantiable_Checked}
					if res {
						h_now.object_flags += {.Is_Instantiable}
					}
				}
			}
		}
	}
	return res
}

@(private = "file", require_results)
_is_instantiable_type_body :: proc(
	c: ^Checker,
	id: ct.Type_Id,
	h: ^ct.Type_Header,
	depth: int,
	v: ^_Type_Visit_Set,
	bound: []ct.Type_Id,
	mapper: ct.Mapper_Id,
	uncertain: ^bool,
) -> bool {
	switch h.kind {
	case .Intrinsic, .Literal, .Unique_Symbol:
		return false
	case .Type_Parameter:
		return true
	case .Index:
		if len(bound) == 0 && mapper == ct.MAPPER_ID_NONE {
			return true
		}
		if idx := ct.store_index_type(&c.store, id); idx != nil {
			return _is_instantiable_type(c, idx.target, depth + 1, v, bound, mapper, uncertain)
		}
		return false
	case .Indexed_Access:
		if len(bound) == 0 && mapper == ct.MAPPER_ID_NONE {
			return true
		}
		if ia := ct.store_indexed_access(&c.store, id); ia != nil {
			return _is_instantiable_type(c, ia.object_type, depth + 1, v, bound, mapper, uncertain) ||
				_is_instantiable_type(c, ia.index_type, depth + 1, v, bound, mapper, uncertain)
		}
		return false
	case .Conditional:
		if len(bound) == 0 && mapper == ct.MAPPER_ID_NONE {
			return true
		}
		cd := ct.store_conditional(&c.store, id)
		if cd == nil {
			return true
		}
		eff_m := cd.mapper if cd.mapper != ct.MAPPER_ID_NONE else mapper
		local_cv: _Type_Visit_Set = ---
		local_cv.len = 0
		if _is_instantiable_type(c, cd.check_type, depth + 1, &local_cv, bound, eff_m, uncertain) {
			return true
		}
		ext_bound := bound
		ext_bound_buf: [16]ct.Type_Id = ---
		if len(cd.infer_params) > 0 {
			n := min(len(bound), len(ext_bound_buf))
			if n > 0 {
				copy(ext_bound_buf[:n], bound[:n])
			}
			for ip in cd.infer_params {
				if n < len(ext_bound_buf) {
					ext_bound_buf[n] = ip
					n += 1
				}
			}
			ext_bound = ext_bound_buf[:n]
		}
		local_cv.len = 0
		if _is_instantiable_type(c, cd.extends_type, depth + 1, &local_cv, ext_bound, eff_m, uncertain) {
			return true
		}
		if cd.true_type != ct.TYPE_NONE {
			local_cv.len = 0
			if _is_instantiable_type(c, cd.true_type, depth + 1, &local_cv, ext_bound, eff_m, uncertain) {
				return true
			}
		} else if cd.decl != binder.NODE_REF_NONE && c.eval_depth < MAX_EVAL_DEPTH {
			if t_ast, _, ok := _get_conditional_branch_ast(c, cd.decl, true); ok && t_ast != nil && !_ast_is_non_generic_leaf(t_ast) {
				saved_diags := c.diags
				c.diags = nil
				c.eval_depth += 1
				t_ty := _resolve_conditional_branch(c, cd^, eff_m, true, true)
				c.eval_depth -= 1
				c.diags = saved_diags
				if t_ty != ct.TYPE_NONE {
					local_cv.len = 0
					if _is_instantiable_type(c, t_ty, depth + 1, &local_cv, ext_bound, ct.MAPPER_ID_NONE, uncertain) {
						return true
					}
				}
			}
		}
		if cd.false_type != ct.TYPE_NONE {
			local_cv.len = 0
			if _is_instantiable_type(c, cd.false_type, depth + 1, &local_cv, bound, eff_m, uncertain) {
				return true
			}
		} else if cd.decl != binder.NODE_REF_NONE && c.eval_depth < MAX_EVAL_DEPTH {
			if f_ast, _, ok := _get_conditional_branch_ast(c, cd.decl, false); ok && f_ast != nil && !_ast_is_non_generic_leaf(f_ast) {
				saved_diags := c.diags
				c.diags = nil
				c.eval_depth += 1
				f_ty := _resolve_conditional_branch(c, cd^, eff_m, false, true)
				c.eval_depth -= 1
				c.diags = saved_diags
				if f_ty != ct.TYPE_NONE {
					local_cv.len = 0
					if _is_instantiable_type(c, f_ty, depth + 1, &local_cv, bound, ct.MAPPER_ID_NONE, uncertain) {
						return true
					}
				}
			}
		}
		return false
	case .Mapped:
		if (.Members_Resolving in h.object_flags) && uncertain != nil {
			uncertain^ = true
		}
		return _is_mapped_type_instantiable(c, id, depth + 1, v, bound, mapper)
	case .Substitution:
		if sub := ct.store_substitution(&c.store, id); sub != nil {
			if _is_instantiable_type(c, sub.base_type, depth + 1, v, bound, mapper, uncertain) {
				return true
			}
			if len(bound) > 0 && sub.constraint != ct.TYPE_NONE {
				return _is_instantiable_type(c, sub.constraint, depth + 1, v, bound, mapper, uncertain)
			}
		}
		return false
	case .String_Mapping:
		if sm := ct.store_string_mapping(&c.store, id); sm != nil {
			return _is_instantiable_type(c, sm.target, depth + 1, v, bound, mapper, uncertain)
		}
		return false
	case .Template_Literal:
		if tpl := ct.store_template_literal(&c.store, id); tpl != nil {
			for t in tpl.types {
				if _is_instantiable_type(c, t, depth + 1, v, bound, mapper, uncertain) {
					return true
				}
			}
		}
		return false
	case .Tuple:
		if tup := ct.store_tuple(&c.store, id); tup != nil {
			for el in tup.elem_types {
				if _is_instantiable_type(c, el, depth + 1, v, bound, mapper, uncertain) {
					return true
				}
			}
		}
		return false
	case .Union:
		if u := ct.store_union(&c.store, id); u != nil {
			for m in u.types {
				if _is_instantiable_type(c, m, depth + 1, v, bound, mapper, uncertain) {
					return true
				}
			}
		}
		return false
	case .Intersection:
		if inter := ct.store_intersection(&c.store, id); inter != nil {
			for m in inter.types {
				if _is_instantiable_type(c, m, depth + 1, v, bound, mapper, uncertain) {
					return true
				}
			}
		}
		return false
	case .Object:
		obj := ct.store_object(&c.store, id)
		if obj == nil {
			return false
		}
		if .Reference in h.object_flags {
			for a in ct.object_type_args(&c.store, obj) {
				if _is_instantiable_type(c, a, depth + 1, v, bound, mapper, uncertain) {
					return true
				}
			}
			return false
		}
		if .Anonymous in h.object_flags {
			if .Members_Resolved not_in h.object_flags {
				if .Members_Resolving in h.object_flags {
					if uncertain != nil {
						uncertain^ = true
					}
					return false
				}
				ensure_object_members_resolved(c, id)
				obj = ct.store_object(&c.store, id)
				if obj == nil {
					return false
				}
				if h2 := ct.store_header(&c.store, id); h2 != nil && (.Members_Resolved not_in h2.object_flags) {
					if uncertain != nil {
						uncertain^ = true
					}
				}
			}
			prop_count := len(ct.object_props(&c.store, obj))
			for i in 0 ..< prop_count {
				p := ct.object_props(&c.store, ct.store_object(&c.store, id))[i]
				if _is_instantiable_type(c, p.type_id, depth + 1, v, bound, mapper, uncertain) {
					return true
				}
			}
			idx_count := len(ct.object_index_infos(&c.store, ct.store_object(&c.store, id)))
			for i in 0 ..< idx_count {
				ii := ct.object_index_infos(&c.store, ct.store_object(&c.store, id))[i]
				if _is_instantiable_type(c, ii.key_type, depth + 1, v, bound, mapper, uncertain) ||
					_is_instantiable_type(c, ii.value_type, depth + 1, v, bound, mapper, uncertain) {
					return true
				}
			}
			// Walk call & construct signatures passing bound `sig.type_params` so signature-local
			// type parameters (like `<T>` in `Equal<X, Y>` or `<TResult1>` in `Promise.then`) are
			// ignored while free outer type parameters (`X` in `<T>() => T extends X ? 1 : 2`) ARE detected!
			call_count := len(ct.object_call_sigs(&c.store, ct.store_object(&c.store, id)))
			for i in 0 ..< call_count {
				sid := ct.object_call_sigs(&c.store, ct.store_object(&c.store, id))[i]
				if _is_sig_instantiable(c, sid, depth + 1, v, bound, mapper) {
					return true
				}
			}
			ctor_count := len(ct.object_construct_sigs(&c.store, ct.store_object(&c.store, id)))
			for i in 0 ..< ctor_count {
				sid := ct.object_construct_sigs(&c.store, ct.store_object(&c.store, id))[i]
				if _is_sig_instantiable(c, sid, depth + 1, v, bound, mapper) {
					return true
				}
			}
		}
		return false
	}
	return false
}

@(private = "file", require_results)
_is_concrete_keyof_target :: proc(
	c: ^Checker,
	id: ct.Type_Id,
	depth: int,
	v: ^_Type_Visit_Set,
	bound: []ct.Type_Id,
	mapper: ct.Mapper_Id,
) -> bool {
	if depth >= 16 || id == ct.TYPE_NONE {
		return false
	}
	u := _unwrap_algebra_wrapper(c, id)
	k := ct.store_kind(&c.store, u)
	if k == .Object || k == .Mapped {
		return !_is_instantiable_type(c, u, depth + 1, v, bound, mapper)
	}
	if k == .Intersection {
		inter := ct.store_intersection(&c.store, u)
		if inter == nil || len(inter.types) == 0 {
			return false
		}
		for m in inter.types {
			if !_is_concrete_keyof_target(c, m, depth + 1, v, bound, mapper) {
				return false
			}
		}
		return true
	}
	return false
}

@(private = "file", require_results)
_is_mapped_type_instantiable :: proc(
	c: ^Checker,
	id: ct.Type_Id,
	depth: int,
	v: ^_Type_Visit_Set,
	bound: []ct.Type_Id = nil,
	mapper: ct.Mapper_Id = ct.MAPPER_ID_NONE,
) -> bool {
	md := ct.store_mapped(&c.store, id)
	if md == nil {
		return true
	}
	if md.resolved_object != ct.TYPE_NONE {
		return _is_instantiable_type(c, md.resolved_object, depth + 1, v, bound, mapper)
	}
	if md.name_type != ct.TYPE_NONE {
		if len(bound) == 0 && mapper == ct.MAPPER_ID_NONE {
			return true
		}
		eff_m := md.mapper if md.mapper != ct.MAPPER_ID_NONE else mapper
		local_mv: _Type_Visit_Set = ---
		local_mv.len = 0
		if _is_instantiable_type(c, md.constraint_type, depth + 1, &local_mv, bound, eff_m) {
			return true
		}
		m_bound_buf: [16]ct.Type_Id = ---
		n := min(len(bound), len(m_bound_buf) - 1)
		if n > 0 {
			copy(m_bound_buf[:n], bound[:n])
		}
		m_bound_buf[n] = md.type_param
		m_bound := m_bound_buf[:n + 1]
		local_mv.len = 0
		if _is_instantiable_type(c, md.name_type, depth + 1, &local_mv, m_bound, eff_m) {
			return true
		}
		if md.template_type != ct.TYPE_NONE {
			local_mv.len = 0
			return _is_instantiable_type(c, md.template_type, depth + 1, &local_mv, m_bound, eff_m)
		}
		return false
	}
	if idx := ct.store_index_type(&c.store, md.constraint_type); idx != nil {
		tgt := _mapped_resolve_index_target(c, md^, idx.target)
		if !_is_concrete_keyof_target(c, tgt, depth + 1, v, bound, mapper) {
			return true
		}
	} else {
		// Only concrete resolvable property-key constraints (NOT `any`, `unknown`, etc.)
		// are non-instantiable lazy mapped types!
		if _is_instantiable_type(c, md.constraint_type, depth + 1, v, bound, mapper) {
			return true
		}
		if len(bound) == 0 && mapper == ct.MAPPER_ID_NONE {
			if _, _, all_concrete := _find_concrete_key_in_constraint(c, md.constraint_type, str.ATOM_NONE); !all_concrete {
				return true
			}
		}
	}
	if md.template_type != ct.TYPE_NONE && could_contain_type_variables(c, md.template_type) {
		eff_m := md.mapper
		if eff_m == ct.MAPPER_ID_NONE {
			eff_m = mapper
		} else if mapper != ct.MAPPER_ID_NONE && eff_m != mapper {
			if combined, err := ct.combine_mappers(&c.store, eff_m, mapper); err == nil && combined != ct.MAPPER_ID_NONE {
				eff_m = combined
			}
		}
		m_bound_buf: [16]ct.Type_Id = ---
		n := min(len(bound), len(m_bound_buf) - 1)
		if n > 0 {
			copy(m_bound_buf[:n], bound[:n])
		}
		if md.type_param != ct.TYPE_NONE {
			m_bound_buf[n] = md.type_param
			n += 1
		}
		local_mv: _Type_Visit_Set = ---
		local_mv.len = 0
		return _is_instantiable_type(c, md.template_type, depth + 1, &local_mv, m_bound_buf[:n], eff_m)
	}
	return false
}

// Package-visible alias for `_unwrap_algebra_wrapper`.
@(private = "package", require_results)
_unwrap_algebra_wrapper_pkg :: #force_inline proc(c: ^Checker, id_in: ct.Type_Id) -> ct.Type_Id {
	return _unwrap_algebra_wrapper(c, id_in)
}

// Unwrap `Substitution` (`NoInfer<T>`) and trivial `X & {}` (`NonNullable<X>`) wrappers
// so type-level operators inspect the underlying concrete type seamlessly.
@(private = "file", require_results)
_unwrap_indexed_access_operand :: proc(c: ^Checker, id_in: ct.Type_Id) -> ct.Type_Id {
	id := id_in
	for _ in 0 ..< 8 {
		h := ct.store_header(&c.store, id)
		if h == nil {
			return id
		}
		if h.kind == .Substitution {
			if sub := ct.store_substitution(&c.store, id); sub != nil && sub.base_type != ct.TYPE_NONE {
				if sub.is_no_infer || sub.constraint == ct.TYPE_NONE || !_is_instantiable_type(c, sub.base_type) {
					id = sub.base_type
					continue
				}
			}
			break
		}
		if h.kind == .Intersection {
			if inter := ct.store_intersection(&c.store, id); inter != nil && len(inter.types) == 2 {
				other := ct.TYPE_NONE
				if inter.types[0] == ct.TYPE_EMPTY_OBJECT {
					other = inter.types[1]
				} else if inter.types[1] == ct.TYPE_EMPTY_OBJECT {
					other = inter.types[0]
				}
				if other != ct.TYPE_NONE && other != ct.TYPE_UNKNOWN && !ct.is_nullable_type(&c.store, other) {
					of := ct.store_flags(&c.store, other)
					if (of & (ct.TYPE_FLAGS_INSTANTIABLE | ct.Type_Flags{.Unknown})) == {} {
						id = other
						continue
					}
				}
			}
		}
		break
	}
	return id
}

@(private = "package", require_results)
_unwrap_algebra_wrapper :: proc(c: ^Checker, id_in: ct.Type_Id) -> ct.Type_Id {
	id := id_in
	for _ in 0 ..< 8 {
		h := ct.store_header(&c.store, id)
		if h == nil {
			return id
		}
		if h.kind == .Substitution {
			if sub := ct.store_substitution(&c.store, id); sub != nil && sub.base_type != ct.TYPE_NONE {
				id = sub.base_type
				continue
			}
		}
		// Unwrap `X & {}` produced by `NonNullable<X>` when `X` is already a concrete non-nullable type!
		if h.kind == .Intersection {
			if inter := ct.store_intersection(&c.store, id); inter != nil && len(inter.types) == 2 {
				other := ct.TYPE_NONE
				if inter.types[0] == ct.TYPE_EMPTY_OBJECT {
					other = inter.types[1]
				} else if inter.types[1] == ct.TYPE_EMPTY_OBJECT {
					other = inter.types[0]
				}
				if other != ct.TYPE_NONE && other != ct.TYPE_UNKNOWN && !ct.is_nullable_type(&c.store, other) {
					of := ct.store_flags(&c.store, other)
					if (of & (ct.TYPE_FLAGS_INSTANTIABLE | ct.Type_Flags{.Unknown})) == {} {
						id = other
						continue
					}
				}
			}
		}
		break
	}
	return id
}

@(private = "package", require_results)
_strip_undefined :: proc(c: ^Checker, id: ct.Type_Id) -> ct.Type_Id {
	if id == ct.TYPE_UNDEFINED {
		return ct.TYPE_NEVER
	}
	if ct.store_kind(&c.store, id) != .Union {
		return id
	}
	u := ct.store_union(&c.store, id)
	if u == nil {
		return id
	}
	kept, err := make([dynamic]ct.Type_Id, 0, len(u.types), c.heap_alloc)
	if err != nil {
		return id
	}
	defer delete(kept)
	for m in u.types {
		if m != ct.TYPE_UNDEFINED {
			_, _ = append(&kept, m)
		}
	}
	res, _ := ct.make_union(&c.store, kept[:])
	return res
}

@(private = "package", require_results)
_parse_ts_number_str :: proc(s: string) -> (f64, bool) {
	if len(s) == 0 {
		return 0, false
	}
	// Reject leading/trailing whitespace and leading '+' (TS template `${number}` requires trimmed finite numeric syntax).
	if s[0] <= ' ' || s[len(s) - 1] <= ' ' || s[0] == '+' {
		return 0, false
	}
	// Validate strict JS finite decimal / scientific notation (e.g. `42`, `-0.5`, `.5`, `-12.3E-4`, `123E-4`, `567E8`).
	// Rejects underscores (`1_000`), `NaN`, `Infinity`, hex floats, and trailing garbage.
	i := 0
	if s[i] == '-' {
		i += 1
		if i >= len(s) {
			return 0, false
		}
	}
	has_int_digits := false
	for i < len(s) && s[i] >= '0' && s[i] <= '9' {
		has_int_digits = true
		i += 1
	}
	has_frac_digits := false
	if i < len(s) && s[i] == '.' {
		i += 1
		for i < len(s) && s[i] >= '0' && s[i] <= '9' {
			has_frac_digits = true
			i += 1
		}
	}
	if !has_int_digits && !has_frac_digits {
		return 0, false
	}
	if i < len(s) && (s[i] == 'e' || s[i] == 'E') {
		i += 1
		if i < len(s) && (s[i] == '+' || s[i] == '-') {
			i += 1
		}
		has_exp_digits := false
		for i < len(s) && s[i] >= '0' && s[i] <= '9' {
			has_exp_digits = true
			i += 1
		}
		if !has_exp_digits {
			return 0, false
		}
	}
	if i != len(s) {
		return 0, false
	}
	val, ok := strconv.parse_f64(s)
	if !ok || math.is_nan(val) || math.is_inf(val, 0) {
		return 0, false
	}
	return val, true
}

@(private = "package", require_results)
_is_ts_bigint_str :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	i := 0
	if s[0] == '-' {
		i = 1
		if len(s) == 1 {
			return false
		}
	}
	for ; i < len(s); i += 1 {
		if s[i] < '0' || s[i] > '9' {
			return false
		}
	}
	return true
}
