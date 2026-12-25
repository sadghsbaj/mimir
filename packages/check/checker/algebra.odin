#+vet explicit-allocators
package checker

import "core:math"
import "core:mem"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import sp "mimir:span"
import "mimir:str"
import "mimir:syntax"
import binder "mimir_check:binder"
import ct "mimir_check:types"

// Hard non-termination & complexity caps for type-level evaluation.
INSTANTIATION_DEPTH_LIMIT :: 100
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
		return false
	}
	c.instantiation_count += 1
	c.file_instantiation_count += 1
	if c.file_instantiation_count > FILE_INSTANTIATION_BUDGET {
		_abort_file_complexity(c, span, "file_instantiation_budget_limit")
		return false
	}
	if c.instantiation_count > INSTANTIATION_COUNT_BUDGET {
		_emit_complexity_limit_once(c, span, "instantiation_budget_limit")
		return false
	}
	if (c.file_instantiation_count & 4095) == 0 {
		max_types := int(c.store.max_types) if c.store.max_types > 0 else MAX_CHECKER_TYPES
		max_bytes := c.store.max_bytes if c.store.max_bytes > 0 else MAX_CHECKER_BYTES
		if ct.store_type_count(&c.store) > max_types || checker_estimated_bytes(c) > max_bytes {
			c.oom = true
			c.store.budget_exceeded = true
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
		// `keyof Record<string, V> == string` and `keyof Readonly<Record<string, V>> == string`!
		if md := ct.store_mapped(&c.store, target); md != nil && md.name_type == ct.TYPE_NONE && md.constraint_type != ct.TYPE_NONE {
			data := md^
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
				pk := [3]ct.Type_Id{ct.TYPE_STRING, ct.TYPE_NUMBER, ct.TYPE_ES_SYMBOL}
				u, _ := ct.make_union(&c.store, pk[:])
				return u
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
		inter, _ := ct.make_intersection(&c.store, parts[:kept_len])
		return inter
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
		// Lazy `keyof` on unmaterialized generic `Type_Reference` and lazy instantiated anonymous
		// objects: collect property names directly from `ref_target` WITHOUT instantiating all
		// property types, while STILL instantiating generic `index_infos[i].key_type`!
		if ((.Reference in h.object_flags) || (.Instantiated in h.object_flags)) && (.Members_Resolved not_in h.object_flags) {
			is_ref := .Reference in h.object_flags
			if ref_obj := ct.store_object(&c.store, target); ref_obj != nil && ref_obj.target != ct.TYPE_NONE && (is_ref || ref_obj.mapper != ct.MAPPER_ID_NONE) {
				ref_target := ref_obj.target
				anon_mapper := ref_obj.mapper
				ensure_object_members_resolved(c, ref_target)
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
					kstr := atom_str(c, p.name)
					if sym_type, is_sym := _unique_symbol_type_from_key_str(kstr); is_sym {
						_, _ = append(&keys, sym_type)
						continue
					}
					lit, _ := ct.make_string_literal(&c.store, p.name, kstr)
					_, _ = append(&keys, lit)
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
			kstr := atom_str(c, p.name)
			if sym_type, is_sym := _unique_symbol_type_from_key_str(kstr); is_sym {
				_, _ = append(&keys, sym_type)
				continue
			}
			lit, _ := ct.make_string_literal(&c.store, p.name, kstr)
			_, _ = append(&keys, lit)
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
				_collect_ts_signature_ast_keys(c, obj.decl.file, tl.members, mapper, keys)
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
					_collect_ts_signature_ast_keys(c, ref.file, iface.body.body, mapper, keys)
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
			key_atom, key_ok, _ := _property_key_atom_or_type(c, file_id, ast.ts_property_signature_key(s), s.computed)
			if !key_ok {
				continue
			}
			kstr := atom_str(c, key_atom)
			if sym_type, is_sym := _unique_symbol_type_from_key_str(kstr); is_sym {
				_, _ = append(keys, sym_type)
			} else {
				lit, _ := ct.make_string_literal(&c.store, key_atom, kstr)
				_, _ = append(keys, lit)
			}

		case ^ast.Ts_Method_Signature:
			if s == nil {
				continue
			}
			key_atom, key_ok, _ := _property_key_atom_or_type(c, file_id, s.key, s.computed)
			if !key_ok {
				continue
			}
			kstr := atom_str(c, key_atom)
			if sym_type, is_sym := _unique_symbol_type_from_key_str(kstr); is_sym {
				_, _ = append(keys, sym_type)
			} else {
				lit, _ := ct.make_string_literal(&c.store, key_atom, kstr)
				_, _ = append(keys, lit)
			}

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

@(private = "file", require_results)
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
	if obj_t == ct.TYPE_NEVER || idx_t == ct.TYPE_NEVER {
		return ct.TYPE_NEVER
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
	if _is_instantiable_type(c, idx_t) ||
		obj_kind == .Type_Parameter || obj_kind == .Substitution ||
		obj_kind == .Index || obj_kind == .Indexed_Access ||
		obj_kind == .Conditional || obj_kind == .Mapped {
		ia, _ := ct.make_indexed_access_type(&c.store, obj_t, idx_t)
		return ia
	}
	if obj_kind == .Object && c.resolving_type_alias_depth > 0 {
		if oh := ct.store_header(&c.store, obj_t); oh != nil && (.Members_Resolved not_in oh.object_flags) &&
			(.Instantiated not_in oh.object_flags) && _is_instantiable_type(c, obj_t) {
			ia, _ := ct.make_indexed_access_type(&c.store, obj_t, idx_t)
			return ia
		}
	}

	// Generic intersection `(T & { b: string })["k"]`:
	// If concrete constituent(s) provide property `"k"` and NO instantiable constituent's
	// constraint provides `"k"`, resolve directly to the concrete property type; otherwise
	// keep deferred so later instantiation `T := { k: 42 }` preserves the narrowed type!
	if obj_kind == .Intersection {
		if prop_atom, is_concrete_key := _concrete_prop_atom_from_key(c, idx_t); is_concrete_key {
			if inter := ct.store_intersection(&c.store, obj_t); inter != nil && len(inter.types) > 0 {
				m_stack: [16]ct.Type_Id = ---
				m_copy, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
				if len(m_copy) == len(inter.types) {
					defer if m_heap {
						delete(m_copy, c.heap_alloc)
					}
					has_inst := false
					for m in m_copy {
						if _is_instantiable_type(c, m) {
							has_inst = true
							break
						}
					}
					if has_inst {
						inst_has_prop := false
						c_stack: [16]ct.Type_Id = ---
						c_props, c_heap := _stack_or_heap_alloc(ct.Type_Id, c_stack[:], len(m_copy), c.heap_alloc)
						defer if c_heap {
							delete(c_props, c.heap_alloc)
						}
						c_len := 0
						all_opt := true
						for m in m_copy {
							if _is_instantiable_type(c, m) {
								base_m := get_base_constraint_type(c, m)
								if base_m != ct.TYPE_NONE && base_m != ct.TYPE_UNKNOWN && base_m != ct.TYPE_ANY {
									if _, ok := get_property_of_type(c, base_m, prop_atom); ok {
										inst_has_prop = true
										break
									}
								}
								continue
							}
							if p, ok := get_property_of_type(c, m, prop_atom); ok {
								if .Optional not_in p.flags {
									all_opt = false
								}
								if c_len < len(c_props) {
									c_props[c_len] = p.type_id
									c_len += 1
								}
							}
						}
						if !inst_has_prop && c_len > 0 {
							res_t, _ := ct.make_intersection(&c.store, c_props[:c_len])
							if all_opt && c.opts.strict_null_checks {
								res_t, _ = ct.make_union2(&c.store, res_t, ct.TYPE_UNDEFINED)
							}
							return res_t
						}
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

	// Array / ReadonlyArray indexing: `T[][number]` -> `T`, `T[][`${number}`]` -> `T`, `T[]["length"]` -> `number`.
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

	// Concrete property lookup by string/number literal or unique symbol (works on Objects, Intersections, Apparent Primitives).
	if lit := ct.store_literal(&c.store, idx_t); lit != nil {
		prop_atom := str.ATOM_NONE
		if lit.kind == .String {
			prop_atom = lit.str_atom
		} else if lit.kind == .Number {
			prop_atom = intern_str(c, lit.raw_text)
		}
		if prop_atom != str.ATOM_NONE {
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
		if prop, ok := get_property_of_type(c, obj_t, prop_atom); ok {
			pt := prop.type_id
			if (.Optional in prop.flags) && c.opts.strict_null_checks {
				pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
			}
			return pt
		}
	}

	// Index signature lookup (e.g. `Record<string, V>[string]` -> `V`, `String[number]` -> `string`).
	if val_t, ok := get_index_value_of_type(c, obj_t, idx_t); ok {
		return val_t
	}

	if idx_t == ct.TYPE_ANY {
		return ct.TYPE_ANY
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
			for j in i ..< n {
				t_cur := ct.store_tuple(&c.store, tuple_id)
				ej := t_cur.elem_types[j]
				fj := t_cur.elem_flags[j]
				if .Variadic in fj {
					if arr_el, _, is_arr := get_array_element_type(c, ej); is_arr {
						ej = arr_el
					} else if ct.store_kind(&c.store, ej) == .Tuple {
						ej = _tuple_element_union(c, ej)
					} else if con := get_type_param_constraint(c, ej); con != ct.TYPE_NONE {
						if con_el, _, con_arr := get_array_element_type(c, con); con_arr {
							ej = con_el
						}
					}
				} else if (.Optional in fj) && c.opts.strict_null_checks {
					ej, _ = ct.make_union2(&c.store, ej, ct.TYPE_UNDEFINED)
				}
				_, _ = append(&parts, ej)
			}
			u, _ := ct.make_union(&c.store, parts[:])
			return u, true, true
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

@(private = "file", require_results)
_mapped_resolve_index_target :: proc(c: ^Checker, data: ct.Mapped_Data, idx_target: ct.Type_Id) -> ct.Type_Id {
	if data.mapper != ct.MAPPER_ID_NONE && ct.store_kind(&c.store, idx_target) == .Type_Parameter {
		return instantiate_type(c, idx_target, data.mapper)
	}
	return idx_target
}

// Check if a non-index mapped constraint `con` is a concrete key set whose `keyof` can be
// computed without materializing all `N` mapped property value types.
@(private = "file", require_results)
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
@(private = "file", require_results)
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
		for k in members {
			kf := ct.store_flags(&c.store, k)
			if (kf & ct.Type_Flags{.String_Literal, .Number_Literal, .String, .Number, .ES_Symbol, .Unique_ES_Symbol, .Template_Literal}) == {} &&
				_mapped_key_index_signature_kind(c, k) == ct.TYPE_NONE {
				return ct.TYPE_NONE, false, false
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
		return matched, matched != ct.TYPE_NONE, true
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
			if _has_instantiable_key_source(c, hs, 0) {
				return mapped_id
			}
			// Non-object homomorphic cases MUST still resolve eagerly!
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
		if (hh.flags & ct.TYPE_FLAGS_INSTANTIABLE) != {} {
			// Check the base constraint of an instantiable homomorphic source (e.g. `Boxified<T>`
			// where `T extends any[]` -> `Box<any>[]`, providing `.pop()`, `.concat()`, etc.).
			base_hs := get_base_constraint_type(c, hs)
			if base_hs != ct.TYPE_NONE && base_hs != hs && base_hs != ct.TYPE_UNKNOWN && base_hs != ct.TYPE_ANY &&
				(ct.store_flags(&c.store, base_hs) & ct.TYPE_FLAGS_INSTANTIABLE) == {} {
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

		kstr := atom_str(c, key_atom)
		key_type: ct.Type_Id
		if sym_t, is_sym := _unique_symbol_type_from_key_str(kstr); is_sym {
			key_type = sym_t
		} else {
			key_type, _ = ct.make_string_literal(&c.store, key_atom, kstr)
		}

		key_mapper: ct.Mapper_Id
		if data.mapper != ct.MAPPER_ID_NONE {
			key_mapper, _ = ct.make_shadow_simple_mapper(&c.store, data.type_param, key_type)
			key_mapper, _ = ct.merge_mappers(&c.store, key_mapper, data.mapper)
		} else {
			key_mapper, _ = ct.make_simple_mapper(&c.store, data.type_param, key_type)
		}

		val_t := instantiate_type(c, data.template_type, key_mapper)
		pflags := orig_prop.flags & {.Optional, .Readonly}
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
			pflags -= {.Optional}
			if val_t != ct.TYPE_NONE {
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
		if (ct.store_flags(&c.store, constraint) & ct.TYPE_FLAGS_INSTANTIABLE) != {} ||
			ct.store_kind(&c.store, constraint) == .Intersection {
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
					} else if data.optional_mod == .Remove && val_t != ct.TYPE_NONE {
						val_t = _strip_undefined(c, val_t)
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
		// Mixed concrete + instantiable union constraint (e.g. `Exclude<keyof T, 'b'> | 'c'`):
		// check concrete members first, then resolve instantiable members via base constraints!
		if !key_in_con && ct.store_kind(&c.store, constraint) == .Union {
			base_con := _resolve_mapped_constraint_known_keys(c, constraint, 0)
			if base_con != ct.TYPE_NONE && base_con != constraint {
				matched_key, key_in_con, _ = _find_concrete_key_in_constraint(c, base_con, key_atom)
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
			pflags := ct.Prop_Flags{}
			if data.readonly_mod == .Add {
				pflags += {.Readonly}
			}
			if data.optional_mod == .Add {
				pflags += {.Optional}
			} else if data.optional_mod == .Remove && val_t != ct.TYPE_NONE {
				val_t = _strip_undefined(c, val_t)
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
			if c.opts.exact_optional_property_types && (.Optional in orig.flags) && data.optional_mod != .Remove &&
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
		pflags -= {.Optional}
		if val_t != ct.TYPE_NONE {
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
	if ia.object_type == homomorphic_src {
		return true
	}
	if data.mapper != ct.MAPPER_ID_NONE {
		return instantiate_type(c, ia.object_type, data.mapper) == homomorphic_src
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
		if (hh.flags & ct.TYPE_FLAGS_INSTANTIABLE) != {} {
			// Homomorphic array/tuple mapped type (`{ [I in keyof K]: F<K[I]> }` where `K extends unknown[]`):
			// numeric indexing resolves by substituting `I := number` into the template!
			kf := ct.store_flags(&c.store, key_type)
			if ((kf & ct.TYPE_FLAGS_NUMBER_LIKE) != {}) || _is_numeric_string_template_type(c, key_type) {
				base_hs := get_base_constraint_type(c, hs)
				if is_arr_tup, _ := _is_array_or_tuple_like(c, base_hs); is_arr_tup {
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
					} else if data.optional_mod == .Remove {
						val_t = _strip_undefined(c, val_t)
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
	} else if data.optional_mod == .Remove {
		val_t = _strip_undefined(c, val_t)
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

	// Homomorphic direct `[P in keyof S]` special rules (when no `as NameType` remapping).
	if direct_keyof && homomorphic_src != ct.TYPE_NONE && data.name_type == ct.TYPE_NONE {
		hs := _unwrap_algebra_wrapper(c, homomorphic_src)
		hh := ct.store_header(&c.store, hs)
		if hh != nil {
			// Still instantiable (uninstantiated generic T, or intersection containing generic T): keep deferred.
			if _has_instantiable_key_source(c, hs, 0) {
				return mapped_id
			}
			// Distribute homomorphic mapped type over unions: `Partial<A | B>` -> `Partial<A> | Partial<B>`.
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

			// Primitives / null / undefined / void / never pass through homomorphic mapped types!
			// (`any` maps over `keyof any` as index signatures, or maps to an array if the
			// homomorphic type variable has an array/tuple constraint, matching `tsgo`.)
			if (.Never in hh.flags) || (hh.flags & ct.TYPE_FLAGS_PRIMITIVE) != {} {
				if md_now := ct.store_mapped(&c.store, mapped_id); md_now != nil {
					md_now.resolved_object = hs
				}
				return hs
			}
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
				} else if data.optional_mod == .Remove {
					idx_val = _strip_undefined(c, idx_val)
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
			if lit := ct.store_literal(&c.store, ok_id); lit != nil {
				prop_atom = lit.str_atom if lit.kind == .String else intern_str(c, lit.raw_text)
			} else if ct.store_kind(&c.store, ok_id) == .Unique_Symbol {
				prop_atom = _unique_symbol_key_atom(c, ok_id)
			} else {
				continue
			}
			pflags: ct.Prop_Flags
			prop_val := val_t
			if homomorphic_src != ct.TYPE_NONE && orig_prop_atom != str.ATOM_NONE {
				if orig, found := get_property_of_type(c, homomorphic_src, orig_prop_atom); found {
					pflags = orig.flags & {.Optional, .Readonly}
					if c.opts.exact_optional_property_types && (.Optional in orig.flags) && data.optional_mod != .Remove &&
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
				pflags -= {.Optional}
				if prop_val != ct.TYPE_NONE {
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
	c.mapped_eval_depth += 1
	defer c.mapped_eval_depth -= 1

	sub_con: ct.Type_Id
	if defer_objects && data.name_type == ct.TYPE_NONE && ct.store_kind(&c.store, _unwrap_algebra_wrapper(c, src)) == .Object {
		sub_con, _ = ct.make_index_type(&c.store, _unwrap_algebra_wrapper(c, src))
	} else {
		sub_con = eval_keyof_type(c, src)
	}
	// Re-bind the original homomorphic type parameter (if constraint was `keyof T`) to `src`!
	new_mapper := data.mapper
	if orig_idx := ct.store_index_type(&c.store, data.constraint_type); orig_idx != nil &&
		ct.store_kind(&c.store, orig_idx.target) == .Type_Parameter {
		sm, _ := ct.make_simple_mapper(&c.store, orig_idx.target, src)
		new_mapper, _ = ct.merge_mappers(&c.store, sm, data.mapper)
	} else if data.template_type != ct.TYPE_NONE && ct.store_kind(&c.store, data.template_type) == .Indexed_Access {
		if ia := ct.store_indexed_access(&c.store, data.template_type); ia != nil &&
			ct.store_kind(&c.store, ia.object_type) == .Type_Parameter {
			sm, _ := ct.make_simple_mapper(&c.store, ia.object_type, src)
			new_mapper, _ = ct.merge_mappers(&c.store, sm, data.mapper)
		}
	} else if data.origin != ct.TYPE_NONE {
		if omd := ct.store_mapped(&c.store, data.origin); omd != nil {
			if oidx := ct.store_index_type(&c.store, omd.constraint_type); oidx != nil &&
				ct.store_kind(&c.store, oidx.target) == .Type_Parameter {
				sm, _ := ct.make_shadow_simple_mapper(&c.store, oidx.target, src)
				new_mapper, _ = ct.merge_mappers(&c.store, sm, data.mapper)
			}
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
			} else if data.optional_mod == .Remove {
				val = _strip_undefined(c, val)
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
			nf = {.Required}
			val = _strip_undefined(c, val)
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
		elem = _strip_undefined(c, elem)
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
			if m == ct.TYPE_EMPTY_OBJECT || (.Unknown in mf) {
				continue
			}
			if ct.store_kind(&c.store, m) == .Object {
				ensure_object_members_resolved(c, m)
				if obj := ct.store_object(&c.store, m); obj != nil &&
					len(ct.object_props(&c.store, obj)) == 0 && len(ct.object_call_sigs(&c.store, obj)) == 0 &&
					len(ct.object_construct_sigs(&c.store, obj)) == 0 && len(ct.object_index_infos(&c.store, obj)) == 0 {
					continue
				}
			}
			return ct.TYPE_NONE
		}
		return base_key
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
@(private = "file", require_results)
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
@(private = "file", require_results)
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
@(private = "file", require_results)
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
			kstr := atom_str(c, p.name)
			if sym_type, is_sym := _unique_symbol_type_from_key_str(kstr); is_sym {
				if skip_dedup {
					if sym_type != ct.TYPE_NONE && sym_type != ct.TYPE_NEVER {
						_, _ = append(keys, sym_type)
					}
				} else {
					_append_unique_key(keys, sym_type)
				}
				continue
			}
			lit, _ := ct.make_string_literal(&c.store, p.name, kstr)
			if skip_dedup {
				if lit != ct.TYPE_NONE && lit != ct.TYPE_NEVER {
					_, _ = append(keys, lit)
				}
			} else {
				_append_unique_key(keys, lit)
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

	cond_id, _ := ct.make_conditional_type(&c.store, ct.Conditional_Data{
		infer_params    = infer_buf[:],
		decl            = binder.Node_Ref{file = file_id, node = n.id},
		check_type      = check_t,
		extends_type    = extends_t,
		true_type       = ct.TYPE_NONE, // resolved lazily from `decl` on demand!
		false_type      = ct.TYPE_NONE, // resolved lazily from `decl` on demand!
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
			return ct.TYPE_ERROR
		}

		// Distributive `never` collapses immediately to `never` (empty union).
		if inst_check == ct.TYPE_NEVER && cur_data.is_distributive {
			return ct.TYPE_NEVER
		}

		// Distributive `any` yields `true_branch | false_branch`, inferring `any` only for `infer`
		// params matched directly at root/union/intersection of `extends_type` and falling back to
		// each uninferred param's instantiated constraint (or `unknown`) per `tsgo`.
		if inst_check == ct.TYPE_ANY && cur_data.is_distributive {
			if c.instantiation_depth >= 24 || (step - start_step) >= 8 {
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
			if t_res == ct.TYPE_ANY {
				return ct.TYPE_ANY
			}
			if _should_abort_instantiation(c, hits_before) {
				return ct.TYPE_ERROR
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
					has_bare_tp := false
					has_non_tp := false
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
						has_non_tp = true
						if !_is_non_distributable_container(c, m) && _is_instantiable_type(c, m) {
							can_dist_union = false
							break
						}
					}
					if has_bare_tp && !has_non_tp {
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
					} else {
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
				}
			} else if len(cur_data.infer_params) > 0 && _is_non_distributable_container(c, inst_check) {
				// Zero-allocation sound early resolution with `infer` on structural containers
				// (`.Object` / non-variadic `.Tuple`), e.g. `Awaited<Promise<T>>` -> `Awaited<T>`
				// and `Awaited<QueryResult<R>>` / `Awaited<OK<Output>>` -> non-thenable unwrap!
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
						if !match_ok && !hit_inst {
							// Structural mismatch independent of free type parameters (e.g. missing required
							// property `then` on a closed object/interface without string index signature).
							branch_is_true = false
							decided = true
						} else if match_ok {
							for slot, idx in slots {
								if slot.covariant != ct.TYPE_NONE {
									inferred_vals[idx] = slot.covariant
								} else if slot.contravariant != ct.TYPE_NONE {
									inferred_vals[idx] = slot.contravariant
								} else {
									inferred_vals[idx] = ct.TYPE_UNKNOWN
								}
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

							constraints_ok := true
							for ip, idx in inf_params {
								tp := ct.store_type_param(&c.store, ip)
								if tp != nil && tp.constraint != ct.TYPE_NONE {
									inst_con := instantiate_type(c, tp.constraint, merged_m)
									if !is_type_assignable_to(c, inferred_vals[idx], inst_con) {
										constraints_ok = false
										break
									}
								}
							}
							if constraints_ok {
								concrete_ext := instantiate_type(c, inst_ext_pattern, inf_mapper)
								if _is_assignable_in_conditional(c, inst_check, concrete_ext) {
									branch_is_true = true
									branch_mapper = merged_m
									decided = true
								}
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
				// Finalize each infer param: covariant candidates unioned, contravariant candidates intersected.
				for slot, idx in slots {
					if slot.covariant != ct.TYPE_NONE {
						inferred_vals[idx] = slot.covariant
					} else if slot.contravariant != ct.TYPE_NONE {
						inferred_vals[idx] = slot.contravariant
					} else {
						inferred_vals[idx] = ct.TYPE_UNKNOWN
					}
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
				constraints_ok := true
				for ip, idx in inf_params {
					tp := ct.store_type_param(&c.store, ip)
					if tp != nil && tp.constraint != ct.TYPE_NONE {
						inst_con := instantiate_type(c, tp.constraint, merged_m)
						if !is_type_assignable_to(c, inferred_vals[idx], inst_con) {
							constraints_ok = false
							break
						}
					}
				}

				if constraints_ok {
					// Verify final assignability with inferred types substituted!
					concrete_ext := instantiate_type(c, inst_ext_pattern, inf_mapper)
					if _is_assignable_in_conditional(c, inst_check, concrete_ext) {
						branch_is_true = true
						branch_mapper = merged_m
					}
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
	if cur_data.decl != binder.NODE_REF_NONE {
		if f := binder.get_file(c.pb, cur_data.decl.file); f != nil && int(cur_data.decl.node) < len(f.nodes) {
			err_span = ast.node_span(f.nodes[cur_data.decl.node])
		}
	}
	c.complexity_limit_emitted = true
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

@(private = "file", require_results)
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
	unwrapped_ast := _unwrap_paren_type_ast(branch_ast)
	if ref, is_ref := unwrapped_ast.(^ast.Ts_Type_Reference); is_ref && ref != nil && ref.type_arguments != nil {
		if inst_res, handled := _try_instantiate_alias_ref_with_mapper(c, branch_file, ref, mapper); handled {
			return inst_res
		}
	}
	// When resolving a conditional branch AST strictly to apply a substitution/instantiation
	// `mapper` (or expression-level narrowing `Substitution(X, U)`), suppress diagnostics on the
	// uninstantiated raw AST so narrowed types do not trigger false constraint errors before
	// substitution is applied. Also clear any outer conditional-branch flow stack and suppress
	// raw branch diags for type-alias conditionals in `c.cur_file` (checked by
	// `_check_deferred_conditional_branches` to avoid duplicate diagnostics).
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
		(branch_file == c.cur_file && _is_inside_type_alias_decl(c, branch_file, data.decl.node)) {
		c.diags = nil
	}
	raw_t := get_type_from_type_node(c, branch_file, branch_ast)
	c.diags = saved_diags
	if c.instantiation_limit_hits != hits_raw && raw_t == ct.TYPE_ERROR {
		if !(c.relater.call_depth > 0 && !c.relater.report_errors) {
			_emit_complexity_limit_once(c, {}, "instantiation_depth_limit")
		}
		return ct.TYPE_ERROR
	}
	return instantiate_type(c, raw_t, mapper)
}

@(private = "file", require_results)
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

@(private = "file", require_results)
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
		if inst_ext != ct.TYPE_NONE && inst_ext != ct.TYPE_ERROR && inst_ext != inst_check {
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
		ct.store_kind(&c.store, data.check_type) != .Intrinsic &&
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
		replaced := _substitute_expr_in_type(c, res, expr_sub_from, expr_sub, 0)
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

	has_narrowable_infer := false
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
	if use_base_check_infer && has_narrowable_infer && len(implied_vals) == len(inf_params) {
		base_check := get_base_constraint_type(c, inst_check)
		if base_check != ct.TYPE_NONE && base_check != ct.TYPE_UNKNOWN && base_check != ct.TYPE_ANY && base_check != ct.TYPE_ERROR && base_check != inst_check {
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
					matched = _match_infer_pattern(c, base_check, inst_ext_pattern, inf_params, slots, 0, false)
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

// Replace occurrences of a non-Type_Parameter expression `from_t` inside `t` with `to_t`
// (e.g. `Expr extends U ? Expr : never` -> `Substitution(Expr, U)`).
@(private = "file", require_results)
_substitute_expr_in_type :: proc(
	c: ^Checker,
	t, from_t, to_t: ct.Type_Id,
	depth: int,
) -> ct.Type_Id {
	if depth >= 4 || t == ct.TYPE_NONE || from_t == ct.TYPE_NONE || to_t == ct.TYPE_NONE {
		return t
	}
	if t == from_t {
		return to_t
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
					sm := _substitute_expr_in_type(c, m, from_t, to_t, depth + 1)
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
					sm := _substitute_expr_in_type(c, m, from_t, to_t, depth + 1)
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
			so := _substitute_expr_in_type(c, ia.object_type, from_t, to_t, depth + 1)
			si := _substitute_expr_in_type(c, ia.index_type, from_t, to_t, depth + 1)
			if so != ia.object_type || si != ia.index_type {
				return eval_indexed_access_type(c, so, si)
			}
		}
	case .Index:
		if idx := ct.store_index_type(&c.store, t); idx != nil {
			st := _substitute_expr_in_type(c, idx.target, from_t, to_t, depth + 1)
			if st != idx.target {
				return eval_keyof_type(c, st)
			}
		}
	case .Mapped:
		if md := ct.store_mapped(&c.store, t); md != nil && md.resolved_object == ct.TYPE_NONE {
			data := md^
			new_con := _substitute_expr_in_type(c, data.constraint_type, from_t, to_t, depth + 1)
			new_tmpl := _substitute_expr_in_type(c, data.template_type, from_t, to_t, depth + 1) if data.template_type != ct.TYPE_NONE else ct.TYPE_NONE
			new_name := _substitute_expr_in_type(c, data.name_type, from_t, to_t, depth + 1) if data.name_type != ct.TYPE_NONE else ct.TYPE_NONE
			if new_con != data.constraint_type || new_tmpl != data.template_type || new_name != data.name_type {
				new_md := data
				new_md.constraint_type = new_con
				new_md.template_type = new_tmpl
				new_md.name_type = new_name
				new_id, _ := ct.make_mapped_type(&c.store, new_md)
				return new_id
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
					sel := _substitute_expr_in_type(c, el, from_t, to_t, depth + 1)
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
	}
	return t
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
	f_res := get_conditional_false_type(c, cond_id)
	if t_res == ct.TYPE_ANY || t_res == ct.TYPE_ERROR {
		return f_res
	}
	if f_res == ct.TYPE_ANY || f_res == ct.TYPE_ERROR {
		return t_res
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
	if is_type_assignable_to(c, base_check, inst_ext) {
		return false
	}
	if (ct.store_flags(&c.store, inst_ext) & ct.TYPE_FLAGS_UNIT) != {} {
		return is_type_assignable_to(c, inst_ext, base_check)
	}
	if ct.store_kind(&c.store, inst_ext) == .Union {
		if u := ct.store_union(&c.store, inst_ext); u != nil {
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
get_constraint_of_distributive_conditional_type :: proc(c: ^Checker, cond_id: ct.Type_Id) -> ct.Type_Id {
	cd := ct.store_conditional(&c.store, cond_id)
	if cd == nil || !cd.is_distributive {
		return ct.TYPE_NONE
	}
	if c.eval_depth >= MAX_EVAL_DEPTH {
		return ct.TYPE_NONE
	}
	data := cd^
	inst_check := instantiate_type(c, data.check_type, data.mapper)
	ck := ct.store_kind(&c.store, inst_check)
	base_check := ct.TYPE_NONE
	#partial switch ck {
	case .Type_Parameter, .Substitution:
		base_check = get_base_constraint_type(c, inst_check)
	case .Conditional:
		base_check = get_conditional_base_constraint(c, inst_check)
	case .Indexed_Access:
		base_check = get_indexed_access_base_constraint(c, inst_check)
	case .Index:
		// If `keyof MappedWithAsNameType`, compute its remapped key constraint (`N[P := C]`);
		// otherwise `keyof T` has upper bound `string | number | symbol` (`PropertyKey`), so
		// `Exclude<keyof T, symbol>` reduces cleanly to `string | number`!
		if idx := ct.store_index_type(&c.store, inst_check); idx != nil && ct.store_kind(&c.store, idx.target) == .Mapped {
			if remapped := get_index_of_remapped_mapped_constraint(c, idx.target); remapped != ct.TYPE_NONE && remapped != inst_check {
				base_check = remapped
			}
		}
		if base_check == ct.TYPE_NONE {
			base_check = _make_property_key_union(c)
		}
	case:
		return ct.TYPE_NONE
	}
	if base_check == ct.TYPE_NONE || base_check == inst_check || base_check == ct.TYPE_UNKNOWN ||
		base_check == ct.TYPE_ERROR {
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

	inst_ext := instantiate_type(c, data.extends_type, data.mapper)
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
	c.diags = saved_diags
	if res == cond_id || res == ct.TYPE_NONE || res == ct.TYPE_ERROR || res == ct.TYPE_NEVER {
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

@(private = "file")
_COND_BASE_MAX_DEPTH :: 20

@(private = "file")
_COND_BASE_MAX_VISITED :: 192

@(private = "file")
_Cond_Base_Active :: struct {
	ids:              [_COND_BASE_ACTIVE_CAP]ct.Type_Id,
	decls:            [_COND_BASE_ACTIVE_CAP]binder.Node_Ref,
	checks:           [_COND_BASE_ACTIVE_CAP]ct.Type_Id,
	len:              int,
	visited_nodes:    int,
	min_cycle_idx:    int,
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
	hits_before := c.instantiation_limit_hits
	act := _Cond_Base_Active{
		min_cycle_idx = _COND_BASE_ACTIVE_CAP,
	}
	res := _get_conditional_base_constraint_rec(c, cond_id, &act, 0)
	// At root (`depth == 0`), any cycle was strictly internal to `cond_id`, so its least-fixed-point
	// base constraint is self-contained and safe to cache (skip caching if a depth cutoff fired).
	if _can_steady_cache(c, hits_before) && res != ct.TYPE_NONE && res != ct.TYPE_ERROR && !act.hit_depth_cutoff {
		_steady_type_map_put(&c.cond_base_constraint_memo, cond_id, res)
	}
	return res
}

@(private = "file", require_results)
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
	if depth >= _COND_BASE_MAX_DEPTH || c.eval_depth >= MAX_EVAL_DEPTH || act.visited_nodes >= _COND_BASE_MAX_VISITED {
		act.hit_cycle = true
		act.hit_depth_cutoff = true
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
			step_res := _resolve_branch_base_constraint(c, inst_check, act, depth + 1)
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
	act.decls[my_idx] = decl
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
		if dist_c := get_constraint_of_distributive_conditional_type(c, cond_id); dist_c != ct.TYPE_NONE && dist_c != cond_id {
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
				cycle_before_d := act.hit_cycle
				dist_res := _resolve_branch_base_constraint(c, dist_c, act, depth + 1)
				d_hit_cycle := act.hit_cycle && !cycle_before_d
				if dist_res != ct.TYPE_NONE && dist_res != ct.TYPE_UNKNOWN && dist_res != ct.TYPE_ERROR &&
					!(dist_res == ct.TYPE_NEVER && d_hit_cycle && dist_c != ct.TYPE_NEVER) {
					res = dist_res
					used_dist = true
				}
			}
		}
	}

	if !used_dist {
		if c.oom || c.instantiation_limit_hits != hits_before {
			act.hit_depth_cutoff = true
			res = ct.TYPE_UNKNOWN
		} else {
			// 2. Default constraint (`inferred_true_branch | false_branch`), eliding `any` branches
			//    (matching `tsgo` `getDefaultConstraintOfConditionalType`) and recursively reducing
			//    nested deferred conditionals, substitutions, indexed mapped types, tuples, intersections,
			//    and templates!
			t_raw := _get_conditional_inferred_true_type(c, cond_id)
			if c.oom || c.instantiation_limit_hits != hits_before {
				act.hit_depth_cutoff = true
				res = ct.TYPE_UNKNOWN
			} else {
				f_raw := get_conditional_false_type(c, cond_id)
				if c.oom || c.instantiation_limit_hits != hits_before {
					act.hit_depth_cutoff = true
					res = ct.TYPE_UNKNOWN
				} else if t_raw == ct.TYPE_ANY || t_raw == ct.TYPE_ERROR {
					if f_raw == ct.TYPE_ANY || f_raw == ct.TYPE_ERROR {
						res = f_raw
					} else {
						cycle_before_f := act.hit_cycle
						f_res := _resolve_branch_base_constraint(c, f_raw, act, depth + 1)
						f_hit_cycle := act.hit_cycle && !cycle_before_f
						if f_res == ct.TYPE_NEVER && f_hit_cycle && f_raw != ct.TYPE_NEVER {
							res = ct.TYPE_UNKNOWN
						} else {
							res = f_res
						}
					}
				} else if f_raw == ct.TYPE_ANY || f_raw == ct.TYPE_ERROR {
					cycle_before_t := act.hit_cycle
					t_res := _resolve_branch_base_constraint(c, t_raw, act, depth + 1)
					t_hit_cycle := act.hit_cycle && !cycle_before_t
					if t_res == ct.TYPE_NEVER && t_hit_cycle && t_raw != ct.TYPE_NEVER {
						res = ct.TYPE_UNKNOWN
					} else {
						res = t_res
					}
				} else {
					cycle_before_t := act.hit_cycle
					t_res := _resolve_branch_base_constraint(c, t_raw, act, depth + 1)
					t_hit_cycle := act.hit_cycle && !cycle_before_t
					if c.oom || c.instantiation_limit_hits != hits_before {
						act.hit_depth_cutoff = true
						res = ct.TYPE_UNKNOWN
					} else {
						cycle_before_f := act.hit_cycle
						f_res := _resolve_branch_base_constraint(c, f_raw, act, depth + 1)
						f_hit_cycle := act.hit_cycle && !cycle_before_f

						if t_res == ct.TYPE_ANY || t_res == ct.TYPE_ERROR {
							res = ct.TYPE_UNKNOWN if (f_res == ct.TYPE_NEVER && f_hit_cycle && f_raw != ct.TYPE_NEVER) else f_res
						} else if f_res == ct.TYPE_ANY || f_res == ct.TYPE_ERROR {
							res = ct.TYPE_UNKNOWN if (t_res == ct.TYPE_NEVER && t_hit_cycle && t_raw != ct.TYPE_NEVER) else t_res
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

@(private = "file", require_results)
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
		if idx := ct.store_index_type(&c.store, id); idx != nil && ct.store_kind(&c.store, idx.target) == .Mapped {
			if remapped := get_index_of_remapped_mapped_constraint(c, idx.target); remapped != ct.TYPE_NONE && remapped != id {
				return _resolve_branch_base_constraint(c, remapped, act, depth + 1)
			}
		}
		return id
	case .Substitution:
		if sub := ct.store_substitution(&c.store, id); sub != nil {
			base_c := _resolve_branch_base_constraint(c, sub.base_type, act, depth + 1)
			if !sub.is_no_infer && sub.constraint != ct.TYPE_NONE && sub.constraint != ct.TYPE_UNKNOWN && sub.constraint != id {
				con_c := _resolve_branch_base_constraint(c, sub.constraint, act, depth + 1)
				if base_c == ct.TYPE_NONE || base_c == ct.TYPE_UNKNOWN || base_c == sub.base_type {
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
						elem = _strip_undefined(c, elem)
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

// Recursively compute the base constraint of a substituted mapped-type template (e.g. from
// `{ [T in TB]: keyof DB[T] & string }[TB]` or `{ [T in TB]: `${T & string}.${keyof DB[T] & string}` }[TB]`),
// cleanly reducing nested `.Indexed_Access`, `.Conditional`, `.Template_Literal`, `.Intersection`, `.Union`!
@(private = "file", require_results)
_reduce_indexed_access_sub_constraint :: proc(c: ^Checker, id: ct.Type_Id, depth: int, act: ^_Cond_Base_Active = nil) -> ct.Type_Id {
	if depth >= 8 || id == ct.TYPE_NONE || c.eval_depth >= MAX_EVAL_DEPTH {
		return id
	}
	#partial switch ct.store_kind(&c.store, id) {
	case .Conditional:
		next := _get_conditional_base_constraint_rec(c, id, act, depth + 1) if act != nil else get_conditional_base_constraint(c, id)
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

// Substitute index type `index_type` for the mapped type parameter `P` in `{ [P in K]: F<P> }`
// (matches `tsgo`'s `substituteIndexedMappedType`), used when computing base constraints of
// deferred `Indexed_Access` on deferred `Mapped` types!
@(private = "package", require_results)
substitute_indexed_mapped_type :: proc(
	c: ^Checker,
	mapped_id, index_type: ct.Type_Id,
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
	if data.optional_mod == .Add && c.opts.strict_null_checks {
		val, _ = ct.make_union2(&c.store, val, ct.TYPE_UNDEFINED)
	} else if data.optional_mod == .Remove {
		val = _strip_undefined(c, val)
	}
	return val
}

// Compute the base constraint of a deferred `Indexed_Access` type `Obj[Idx]`, covering:
//   1. `substitute_indexed_mapped_type` for `{ [P in K]: F<P> }[I]` (with recursive template reduction!)
//   2. Homomorphic array/tuple mapped indexing (`Chunks[Index]` where `Chunks extends UnknownArray[]`
//      and `Index extends keyof Chunks` -> `UnknownArray`)
//   3. Intersection base constraints `(A & B)[I]`
//   4. Concrete-key `T["k"]` and index-signature fallbacks.
@(private = "file", require_results)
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

@(private = "package", require_results)
get_indexed_access_base_constraint :: proc(c: ^Checker, ia_id: ct.Type_Id, depth: int = 0, act: ^_Cond_Base_Active = nil) -> ct.Type_Id {
	if depth >= 8 || ia_id == ct.TYPE_NONE || c.eval_depth >= MAX_EVAL_DEPTH {
		return ia_id
	}
	ia := ct.store_indexed_access(&c.store, ia_id)
	if ia == nil {
		return ia_id
	}
	ia_obj := ia.object_type
	ia_idx := ia.index_type

	c.eval_depth += 1
	defer c.eval_depth -= 1

	// 1. Direct `Indexed_Access` on a deferred `.Mapped` type (`{ [P in K]: F<P> }[I]`):
	//    substitute `P -> I` in `F<P>` (matching `tsgo`'s `substituteIndexedMappedType`)
	//    and recursively reduce nested templates (`.Template_Literal`, `.Intersection`, `.Conditional`, etc.)!
	if ct.store_kind(&c.store, ia_obj) == .Tuple {
		if lit := ct.store_literal(&c.store, ia_idx); lit != nil && lit.kind == .String && lit.str_atom == c.atom_length {
			return ct.TYPE_NUMBER
		}
	}
	if ct.store_kind(&c.store, ia_obj) == .Mapped {
		if md := ct.store_mapped(&c.store, ia_obj); md != nil && md.name_type == ct.TYPE_NONE {
			// `md.constraint_type` is already in `md.mapper`'s target space — do NOT double-instantiate!
			con := md.constraint_type
			if _index_assignable_to_mapped_constraint(c, ia_idx, con) {
				if sub := substitute_indexed_mapped_type(c, ia_obj, ia_idx); sub != ct.TYPE_NONE && sub != ia_id {
					return _reduce_indexed_access_sub_constraint(c, sub, depth + 1, act)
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
	//    to an array or tuple): constraint is the element type!
	if _is_homomorphic_array_key_constraint(c, base_idx, ia_obj, base_obj, 0) {
		if arr_el, _, is_arr := get_array_element_type(c, base_obj); is_arr {
			return arr_el
		}
		if ct.store_kind(&c.store, base_obj) == .Tuple {
			return _tuple_element_union(c, base_obj)
		}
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
		if arr_el, _, is_arr := get_array_element_type(c, base_obj); is_arr {
			return arr_el
		}
		if ct.store_kind(&c.store, base_obj) == .Tuple {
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

	// 3. Intersection base object: try indexing each constituent with original `ia_idx` first
	//    (preserves mapped intersections like `{ a: number } & { [K in P]: V }`), then `base_idx`.
	if ct.store_kind(&c.store, base_obj) == .Intersection {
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
				for m in m_copy {
					ev := eval_indexed_access_type(c, m, ia_idx)
					if ct.store_kind(&c.store, ev) == .Indexed_Access && base_idx != ia_idx {
						ev = eval_indexed_access_type(c, m, base_idx)
					}
					if ev != ct.TYPE_NONE && ev != ct.TYPE_ERROR && ev != ct.TYPE_UNKNOWN &&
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
	if base_obj != ia_obj || base_idx != ia_idx {
		ev := eval_indexed_access_type(c, base_obj, base_idx)
		if ev != ia_id && ev != ct.TYPE_NONE {
			return ev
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

// Compute a concrete base constraint for a deferred `.Mapped` type (`Omit<T, K>`, `Pick<T, K>`,
// `{ [k in keyof T]?: true }`) by substituting constrained free type parameters with their
// base constraints (guarded by `eval_depth` and `mapped_eval_depth`, skipping recursive mapped types).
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
	defer if c.instantiation_limit_hits == hits_before && !c.oom && c.instantiation_count <= INSTANTIATION_COUNT_BUDGET {
		_steady_type_map_put(&c.cond_base_constraint_memo, mapped_id, result)
	}
	// Case A: Homomorphic direct `keyof S` (`{ [k in keyof T]?: true }` where `T extends ZodRawShape`).
	if idx_t := ct.store_index_type(&c.store, data.constraint_type); idx_t != nil {
		hs := _unwrap_algebra_wrapper(c, _mapped_resolve_index_target(c, data, idx_t.target))
		if (ct.store_flags(&c.store, hs) & ct.TYPE_FLAGS_INSTANTIABLE) != {} {
			base_hs := get_base_constraint_type(c, hs)
			if base_hs != hs && base_hs != ct.TYPE_NONE && base_hs != ct.TYPE_UNKNOWN &&
				base_hs != ct.TYPE_ANY && base_hs != ct.TYPE_ERROR &&
				(ct.store_flags(&c.store, base_hs) & ct.TYPE_FLAGS_INSTANTIABLE) == {} {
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
					res := _eval_homomorphic_mapped_for_source(c, data, base_hs, defer_objects = true)
					if res != ct.TYPE_NONE && res != ct.TYPE_ERROR && res != mapped_id {
						result = res
					}
				}
			}
		}
		return result
	}

	// Case B: Non-direct-`keyof` deferred mapped types (`Omit<TSchema, '~standard'>`,
	// `Omit<InferIssue<T>, 'input' | 'received'>`, `Pick<T, K>`):
	// resolve guaranteed keys via `_resolve_mapped_constraint_known_keys` and substitute
	// constrained mapper targets with their base constraints.
	con := data.constraint_type
	if con == ct.TYPE_NONE {
		return mapped_id
	}
	if ct.store_kind(&c.store, con) == .Conditional {
		con = eval_conditional_type(c, con)
	}
	if (ct.store_flags(&c.store, con) & ct.TYPE_FLAGS_INSTANTIABLE) == {} && ct.store_kind(&c.store, con) != .Intersection {
		return mapped_id
	}
	base_con := _resolve_mapped_constraint_known_keys(c, con, 0)
	if base_con == ct.TYPE_NONE || base_con == con || base_con == ct.TYPE_NEVER || base_con == ct.TYPE_ERROR ||
		(ct.store_flags(&c.store, base_con) & ct.TYPE_FLAGS_INSTANTIABLE) != {} {
		return mapped_id
	}

	// Widen instantiable targets inside `data.mapper` to their base constraints so `T[P]` resolves cleanly.
	base_mapper := data.mapper
	if data.mapper != ct.MAPPER_ID_NONE {
		if m := ct.store_mapper(&c.store, data.mapper); m != nil {
			#partial switch m.kind {
			case .Simple:
				m_src := ct.Type_Id(m.a)
				m_tgt := ct.Type_Id(m.b)
				if (ct.store_flags(&c.store, m_tgt) & ct.TYPE_FLAGS_INSTANTIABLE) != {} {
					bt := get_base_constraint_type(c, m_tgt)
					if bt != ct.TYPE_NONE && bt != m_tgt && bt != ct.TYPE_UNKNOWN && bt != ct.TYPE_ERROR {
						base_mapper, _ = ct.make_simple_mapper(&c.store, m_src, bt)
					}
				}
			case .Array:
				m_srcs := ct.store_type_list(&c.store, ct.Type_List_Id(m.a))
				m_tgts := ct.store_type_list(&c.store, ct.Type_List_Id(m.b))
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
							if (ct.store_flags(&c.store, tgt) & ct.TYPE_FLAGS_INSTANTIABLE) != {} {
								bt := get_base_constraint_type(c, tgt)
								if bt != ct.TYPE_NONE && bt != tgt && bt != ct.TYPE_UNKNOWN && bt != ct.TYPE_ERROR {
									tgts[ti] = bt
									changed = true
								}
							}
						}
						if changed {
							base_mapper, _ = ct.make_array_mapper(&c.store, srcs, tgts)
						}
					}
				}
			}
		}
	}

	base_homo := ct.TYPE_NONE
	if hs, ok := _steady_type_map_get(&c.mapped_homomorphic_src, mapped_id); ok && hs != ct.TYPE_NONE {
		bh := get_base_constraint_type(c, hs)
		if bh != ct.TYPE_NONE && bh != ct.TYPE_UNKNOWN && bh != ct.TYPE_ERROR {
			base_homo = bh
		} else {
			base_homo = hs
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

@(private = "file", require_results)
_template_placeholder_base_constraint :: proc(c: ^Checker, ty: ct.Type_Id, depth: int, act: ^_Cond_Base_Active = nil) -> ct.Type_Id {
	if depth >= 8 || ty == ct.TYPE_NONE {
		return ct.TYPE_STRING
	}
	#partial switch ct.store_kind(&c.store, ty) {
	case .Indexed_Access:
		bt := get_indexed_access_base_constraint(c, ty, 0, act)
		if bt != ty && bt != ct.TYPE_NONE {
			return _template_placeholder_base_constraint(c, bt, depth + 1, act)
		}
		return ct.TYPE_STRING
	case .Conditional:
		bt: ct.Type_Id
		if act != nil {
			bt = _get_conditional_base_constraint_rec(c, ty, act, depth + 1)
		} else {
			bt = get_conditional_base_constraint(c, ty)
		}
		if bt != ty && bt != ct.TYPE_NONE {
			return _template_placeholder_base_constraint(c, bt, depth + 1, act)
		}
		return ct.TYPE_STRING
	case .Template_Literal:
		return get_template_literal_base_constraint(c, ty, act)
	case .String_Mapping:
		return get_string_mapping_base_constraint(c, ty)
	case .Index:
		if idx := ct.store_index_type(&c.store, ty); idx != nil && ct.store_kind(&c.store, idx.target) == .Mapped {
			if remapped := get_index_of_remapped_mapped_constraint(c, idx.target); remapped != ct.TYPE_NONE && remapped != ty {
				return remapped
			}
		}
		return _make_property_key_union(c)
	case .Intersection:
		if inter := ct.store_intersection(&c.store, ty); inter != nil && len(inter.types) > 0 {
			m_stack: [16]ct.Type_Id = ---
			members, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
			if len(members) == len(inter.types) {
				defer if m_heap {
					delete(members, c.heap_alloc)
				}
				changed := false
				for m, i in members {
					bm := _template_placeholder_base_constraint(c, m, depth + 1, act)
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
		return ty
	case .Union:
		if u := ct.store_union(&c.store, ty); u != nil && len(u.types) > 0 {
			m_stack: [16]ct.Type_Id = ---
			members, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
			if len(members) == len(u.types) {
				defer if m_heap {
					delete(members, c.heap_alloc)
				}
				changed := false
				for m, i in members {
					bm := _template_placeholder_base_constraint(c, m, depth + 1, act)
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
		return ty
	case .Type_Parameter, .Substitution:
		bt := get_base_constraint_type(c, ty)
		if bt != ty && bt != ct.TYPE_NONE {
			return _template_placeholder_base_constraint(c, bt, depth + 1, act)
		}
		return ct.TYPE_STRING
	}
	return ty
}

// Compute the base constraint of a deferred `Template_Literal` type by substituting each
// placeholder with its base constraint (coercing unconstrained / `unknown` / `any` to `string`).
// Example: `` `prefix_${T}` `` with `T extends "a" | "b"` -> `"prefix_a" | "prefix_b"`;
// `` `id_${T}` `` with `T extends number` -> `` `id_${number}` ``; otherwise `string`.
@(private = "package", require_results)
get_template_literal_base_constraint :: proc(c: ^Checker, tpl_id: ct.Type_Id, act: ^_Cond_Base_Active = nil) -> ct.Type_Id {
	tpl := ct.store_template_literal(&c.store, tpl_id)
	if tpl == nil || len(tpl.texts) == 0 {
		return ct.TYPE_STRING
	}
	if len(tpl.types) == 0 {
		return tpl_id
	}
	if c.eval_depth >= MAX_EVAL_DEPTH {
		return ct.TYPE_STRING
	}
	c.eval_depth += 1
	defer c.eval_depth -= 1

	t_stack: [8]string = ---
	texts, t_heap := _stack_or_heap_copy(tpl.texts, t_stack[:], c.heap_alloc)
	ty_stack: [8]ct.Type_Id = ---
	types, ty_heap := _stack_or_heap_copy(tpl.types, ty_stack[:], c.heap_alloc)
	defer {
		if t_heap {
			delete(texts, c.heap_alloc)
		}
		if ty_heap {
			delete(types, c.heap_alloc)
		}
	}
	if len(texts) != len(tpl.texts) || len(types) != len(tpl.types) {
		return ct.TYPE_STRING
	}

	changed := false
	for ty, i in types {
		bt := _template_placeholder_base_constraint(c, ty, 0, act)
		if bt == ct.TYPE_NONE || bt == ct.TYPE_UNKNOWN || bt == ct.TYPE_ANY || bt == ct.TYPE_ERROR ||
			(bt == ct.TYPE_NEVER && act != nil && act.hit_cycle) {
			bt = ct.TYPE_STRING
		}
		if bt != ty {
			types[i] = bt
			changed = true
		}
	}
	if !changed {
		return ct.TYPE_STRING
	}
	res := eval_template_literal_type(c, texts, types)
	if res == ct.TYPE_ERROR || res == ct.TYPE_NONE {
		return ct.TYPE_STRING
	}
	return res
}

// Compute the base constraint of a deferred `String_Mapping` type (e.g. `Uppercase<T>` where
// `T extends "a" | "b"` -> `"A" | "B"`).
@(private = "package", require_results)
get_string_mapping_base_constraint :: proc(c: ^Checker, sm_id: ct.Type_Id) -> ct.Type_Id {
	sm := ct.store_string_mapping(&c.store, sm_id)
	if sm == nil {
		return ct.TYPE_STRING
	}
	if c.eval_depth >= MAX_EVAL_DEPTH {
		return ct.TYPE_STRING
	}
	sm_kind := sm.kind
	sm_target := sm.target
	c.eval_depth += 1
	defer c.eval_depth -= 1

	base_t := get_base_constraint_type(c, sm_target)
	if ct.store_kind(&c.store, sm_target) == .Template_Literal {
		base_t = get_template_literal_base_constraint(c, sm_target)
	} else if ct.store_kind(&c.store, sm_target) == .Indexed_Access {
		base_t = get_indexed_access_base_constraint(c, sm_target)
	}
	if base_t == ct.TYPE_NONE || base_t == ct.TYPE_UNKNOWN || base_t == ct.TYPE_ANY || base_t == ct.TYPE_ERROR {
		return ct.TYPE_STRING
	}
	if base_t == sm_target {
		return ct.TYPE_STRING
	}
	res := eval_string_mapping_type(c, sm_kind, base_t)
	if res == ct.TYPE_ERROR || res == ct.TYPE_NONE {
		return ct.TYPE_STRING
	}
	return res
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
		}
	case .Index, .Indexed_Access, .Conditional, .Mapped, .Template_Literal, .String_Mapping:
		return ct.TYPE_WILDCARD
	}
	return id
}

@(private = "file", require_results)
_type_contains_any :: proc(c: ^Checker, id: ct.Type_Id, depth: int) -> bool {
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
				if _type_contains_any(c, m, depth + 1) {
					return true
				}
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, id); inter != nil {
			for m in inter.types {
				if _type_contains_any(c, m, depth + 1) {
					return true
				}
			}
		}
	case .Tuple:
		if tup := ct.store_tuple(&c.store, id); tup != nil {
			for el in tup.elem_types {
				if _type_contains_any(c, el, depth + 1) {
					return true
				}
			}
		}
	case .Mapped:
		if md := ct.store_mapped(&c.store, id); md != nil {
			if md.resolved_object != ct.TYPE_NONE {
				return _type_contains_any(c, md.resolved_object, depth + 1)
			}
			if _type_contains_any(c, md.template_type, depth + 1) {
				return true
			}
		}
	case .Object:
		if obj := ct.store_object(&c.store, id); obj != nil {
			for a in ct.object_type_args(&c.store, obj) {
				if _type_contains_any(c, a, depth + 1) {
					return true
				}
			}
			if .Members_Resolved in h.object_flags {
				for ii in ct.object_index_infos(&c.store, obj) {
					if _type_contains_any(c, ii.value_type, depth + 1) {
						return true
					}
				}
				for p in ct.object_props(&c.store, obj) {
					if _type_contains_any(c, p.type_id, depth + 1) {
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
	case .Type_Parameter:
		con := get_type_param_constraint(c, id)
		if con != ct.TYPE_NONE && con != id {
			// Avoid collapsing `T extends { x: any }` / `T extends Record<string, any>` prematurely:
			// if constraint contains `any`, substitute `unknown` so assignability never sees `any`!
			if _type_contains_any(c, con, 0) {
				return ct.TYPE_UNKNOWN
			}
			return con
		}
		return id
	case .Indexed_Access:
		if base_con := get_base_constraint_type(c, id); base_con != ct.TYPE_NONE &&
			(base_con == ct.TYPE_ANY || _type_contains_any(c, base_con, 0)) {
			return ct.TYPE_UNKNOWN
		}
		return id
	case .Tuple:
		if tup := ct.store_tuple(&c.store, id); tup != nil && len(tup.elem_types) > 0 {
			elems, e1 := make([]ct.Type_Id, len(tup.elem_types), c.heap_alloc)
			flags, e2 := make([]ct.Tuple_Elem_Flags, len(tup.elem_flags), c.heap_alloc)
			if e1 != nil || e2 != nil {
				delete(elems, c.heap_alloc)
				delete(flags, c.heap_alloc)
				return id
			}
			defer {
				delete(elems, c.heap_alloc)
				delete(flags, c.heap_alloc)
			}
			copy(elems, tup.elem_types)
			copy(flags, tup.elem_flags)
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
					args, err := make([]ct.Type_Id, len(obj_args), c.heap_alloc)
					if err != nil {
						return id
					}
					defer delete(args, c.heap_alloc)
					copy(args, obj_args)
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
// AST `infer` Parameter Discovery
// =============================================================================

@(private = "package")
_collect_infer_params_from_ast :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	tn: ast.Ts_Type,
	out: ^[dynamic]ct.Type_Id,
	in_readonly_tuple: bool = false,
) {
	if tn == nil {
		return
	}
	#partial switch n in tn {
	case ^ast.Ts_Infer_Type:
		if n != nil && n.type_parameter != nil {
			tp_id := _get_or_make_type_param(c, file_id, n.type_parameter)
			// Deduplicate same infer param symbol if referenced twice, validating TS2838
			// (multiple `infer U extends ...` declarations must have identical constraints).
			for existing in out^ {
				if existing == tp_id {
					if n.type_parameter.constraint != nil {
						second_con := get_type_from_type_node(c, file_id, n.type_parameter.constraint)
						existing_con := get_type_param_constraint(c, tp_id)
						if existing_con == ct.TYPE_NONE {
							if tpd := ct.store_type_param(&c.store, tp_id); tpd != nil {
								tpd.constraint = second_con
							}
						} else if c.diags != nil && !is_type_identical_to(c, existing_con, second_con) {
							emit_diag(
								c,
								file_id,
								n.type_parameter.span,
								diag.DIAG_T_INVALID_TYPE_PARAM,
								"infer_conflicting_constraints",
								type_string(c, existing_con),
								type_string(c, second_con),
							)
						}
					}
					return
				}
			}
			_, _ = append(out, tp_id)
		}
	case ^ast.Ts_Parenthesized_Type:
		if n != nil {
			_collect_infer_params_from_ast(c, file_id, n.type_annotation, out, in_readonly_tuple)
		}
	case ^ast.Ts_Array_Type:
		if n != nil {
			_collect_infer_params_from_ast(c, file_id, n.element_type, out)
		}
	case ^ast.Ts_Type_Operator:
		if n != nil {
			_collect_infer_params_from_ast(c, file_id, n.type_annotation, out, n.op == .Readonly)
		}
	case ^ast.Ts_Union_Type:
		if n != nil {
			for sub in n.types {
				_collect_infer_params_from_ast(c, file_id, sub, out)
			}
		}
	case ^ast.Ts_Intersection_Type:
		if n != nil {
			for sub in n.types {
				_collect_infer_params_from_ast(c, file_id, sub, out)
			}
		}
	case ^ast.Ts_Tuple_Type:
		if n != nil {
			for el in n.element_types {
				_collect_infer_from_tuple_elem(c, file_id, el, out, in_readonly_tuple)
			}
		}
	case ^ast.Ts_Named_Tuple_Member:
		if n != nil {
			_collect_infer_from_tuple_elem(c, file_id, n.element_type, out, in_readonly_tuple)
		}
	case ^ast.Ts_Type_Reference:
		if n != nil && n.type_arguments != nil {
			for arg in n.type_arguments.params {
				_collect_infer_params_from_ast(c, file_id, arg, out)
			}
		}
	case ^ast.Ts_Indexed_Access_Type:
		if n != nil {
			_collect_infer_params_from_ast(c, file_id, n.object_type, out)
			_collect_infer_params_from_ast(c, file_id, n.index_type, out)
		}
	case ^ast.Ts_Template_Literal_Type:
		if n != nil {
			for sub in n.types {
				unwrapped := _unwrap_paren_type_ast(sub)
				if inf, is_inf := unwrapped.(^ast.Ts_Infer_Type); is_inf && inf != nil && inf.type_parameter != nil {
					tp_id := _get_or_make_type_param(c, file_id, inf.type_parameter)
					// TS implied constraint: `infer U` in template literal defaults to `string` when unconstrained.
					if inf.type_parameter.constraint == nil {
						if tp := ct.store_type_param(&c.store, tp_id); tp != nil && tp.constraint == ct.TYPE_NONE {
							tp.constraint = ct.TYPE_STRING
						}
					}
					already := false
					for existing in out^ {
						if existing == tp_id {
							already = true
							break
						}
					}
					if !already {
						_, _ = append(out, tp_id)
					}
					continue
				}
				_collect_infer_params_from_ast(c, file_id, sub, out)
			}
		}
	case ^ast.Ts_Function_Type:
		if n != nil {
			if n.this_param != nil && n.this_param.type_annotation != nil {
				_collect_infer_params_from_ast(c, file_id, n.this_param.type_annotation, out)
			}
			_collect_infer_from_formal_params(c, file_id, n.params, out)
			if n.return_type != nil {
				_collect_infer_params_from_ast(c, file_id, n.return_type, out)
			}
		}
	case ^ast.Ts_Constructor_Type:
		if n != nil {
			_collect_infer_from_formal_params(c, file_id, n.params, out)
			if n.return_type != nil {
				_collect_infer_params_from_ast(c, file_id, n.return_type, out)
			}
		}
	case ^ast.Ts_Type_Literal:
		if n != nil {
			for m in n.members {
				switch s in m {
				case ^ast.Ts_Property_Signature:
					if s != nil && s.type_annotation != nil {
						_collect_infer_params_from_ast(c, file_id, s.type_annotation, out)
					}
				case ^ast.Ts_Method_Signature:
					if s != nil {
						if s.this_param != nil && s.this_param.type_annotation != nil {
							_collect_infer_params_from_ast(c, file_id, s.this_param.type_annotation, out)
						}
						_collect_infer_from_formal_params(c, file_id, s.params, out)
						if s.return_type != nil {
							_collect_infer_params_from_ast(c, file_id, s.return_type, out)
						}
					}
				case ^ast.Ts_Call_Signature_Declaration:
					if s != nil {
						if s.this_param != nil && s.this_param.type_annotation != nil {
							_collect_infer_params_from_ast(c, file_id, s.this_param.type_annotation, out)
						}
						_collect_infer_from_formal_params(c, file_id, s.params, out)
						if s.return_type != nil {
							_collect_infer_params_from_ast(c, file_id, s.return_type, out)
						}
					}
				case ^ast.Ts_Construct_Signature_Declaration:
					if s != nil {
						_collect_infer_from_formal_params(c, file_id, s.params, out)
						if s.return_type != nil {
							_collect_infer_params_from_ast(c, file_id, s.return_type, out)
						}
					}
				case ^ast.Ts_Index_Signature:
					if s != nil && s.type_annotation != nil {
						_collect_infer_params_from_ast(c, file_id, s.type_annotation, out)
					}
				}
			}
		}
	case ^ast.Ts_Mapped_Type:
		if n != nil && n.type_annotation != nil {
			_collect_infer_params_from_ast(c, file_id, n.type_annotation, out)
		}
	case ^ast.Ts_Type_Predicate:
		if n != nil && n.type_annotation != nil {
			_collect_infer_params_from_ast(c, file_id, n.type_annotation, out)
		}
	}
}

@(private = "file")
_collect_infer_from_tuple_elem :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	el: ast.Ts_Tuple_Elem,
	out: ^[dynamic]ct.Type_Id,
	in_readonly_tuple: bool = false,
) {
	if v, is_opt := el.(^ast.Ts_Optional_Type); is_opt {
		if v != nil {
			_collect_infer_params_from_ast(c, file_id, v.type_annotation, out)
		}
		return
	}
	if v, is_rest := el.(^ast.Ts_Rest_Type); is_rest {
		if v != nil {
			unwrapped := _unwrap_paren_type_ast(v.type_annotation)
			if named, is_named := unwrapped.(^ast.Ts_Named_Tuple_Member); is_named && named != nil {
				if ty, ty_ok := ast.ts_tuple_elem_as_type(named.element_type); ty_ok {
					unwrapped = _unwrap_paren_type_ast(ty)
				}
			}
			if inf, is_inf := unwrapped.(^ast.Ts_Infer_Type); is_inf && inf != nil && inf.type_parameter != nil {
				tp_id := _get_or_make_type_param(c, file_id, inf.type_parameter)
				// TS implied constraint: `...infer Tail` in tuple defaults to `unknown[]` (`tsgo` `checker.go:17235`).
				if inf.type_parameter.constraint == nil {
					if tp := ct.store_type_param(&c.store, tp_id); tp != nil && tp.constraint == ct.TYPE_NONE {
						implied := make_array_type(c, ct.TYPE_UNKNOWN, false)
						if tp_now := ct.store_type_param(&c.store, tp_id); tp_now != nil && tp_now.constraint == ct.TYPE_NONE {
							tp_now.constraint = implied
						}
					}
				}
				already := false
				for existing in out^ {
					if existing == tp_id {
						already = true
						break
					}
				}
				if !already {
					_, _ = append(out, tp_id)
				}
				return
			}
			_collect_infer_params_from_ast(c, file_id, v.type_annotation, out)
		}
		return
	}
	if named, is_named := el.(^ast.Ts_Named_Tuple_Member); is_named {
		if named != nil {
			_collect_infer_from_tuple_elem(c, file_id, named.element_type, out, in_readonly_tuple)
		}
		return
	}
	if ty, ok := ast.ts_tuple_elem_as_type(el); ok {
		_collect_infer_params_from_ast(c, file_id, ty, out, in_readonly_tuple)
	}
}

@(private = "file")
_collect_infer_from_formal_params :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	fp: ^ast.Formal_Parameters,
	out: ^[dynamic]ct.Type_Id,
) {
	if fp == nil {
		return
	}
	for &p in fp.items {
		if p.type_annotation != nil {
			_collect_infer_params_from_ast(c, file_id, p.type_annotation, out)
		}
	}
	if fp.rest != nil && fp.rest.type_annotation != nil {
		unwrapped := _unwrap_paren_type_ast(fp.rest.type_annotation)
		if inf, is_inf := unwrapped.(^ast.Ts_Infer_Type); is_inf && inf != nil && inf.type_parameter != nil {
			tp_id := _get_or_make_type_param(c, file_id, inf.type_parameter)
			if inf.type_parameter.constraint == nil {
				if tp := ct.store_type_param(&c.store, tp_id); tp != nil && tp.constraint == ct.TYPE_NONE {
					implied := make_array_type(c, ct.TYPE_UNKNOWN, false)
					if tp_now := ct.store_type_param(&c.store, tp_id); tp_now != nil && tp_now.constraint == ct.TYPE_NONE {
						tp_now.constraint = implied
					}
				}
			}
			already := false
			for existing in out^ {
				if existing == tp_id {
					already = true
					break
				}
			}
			if !already {
				_, _ = append(out, tp_id)
			}
		} else {
			_collect_infer_params_from_ast(c, file_id, fp.rest.type_annotation, out)
		}
	}
}

// =============================================================================
// Structural Pattern Matching for `infer U` (Co- & Contra-variant Candidates)
// =============================================================================

@(private = "file")
_Infer_Slot :: struct {
	covariant:     ct.Type_Id,
	contravariant: ct.Type_Id,
}

@(private = "file", require_results)
_match_infer_pattern :: proc(
	c: ^Checker,
	source_in, target_in: ct.Type_Id,
	infer_params: []ct.Type_Id,
	slots: []_Infer_Slot,
	depth: int,
	contravariant: bool,
	hit_instantiable: ^bool = nil,
) -> bool {
	if depth >= 32 || source_in == ct.TYPE_NONE || target_in == ct.TYPE_NONE {
		if hit_instantiable != nil {
			hit_instantiable^ = true
		}
		return true
	}
	source := _unwrap_algebra_wrapper(c, source_in)
	target := _unwrap_algebra_wrapper(c, target_in)

	// 1. Direct match on an `infer` type parameter:
	//    - Covariant positions union candidates (`make_union2`).
	//    - Contravariant positions intersect candidates (`make_intersection2`, e.g. `UnionToIntersection<U>`).
	for ip, idx in infer_params {
		if target == ip {
			if contravariant {
				if slots[idx].contravariant == ct.TYPE_NONE {
					slots[idx].contravariant = source
				} else if slots[idx].contravariant != source {
					slots[idx].contravariant, _ = ct.make_intersection2(&c.store, slots[idx].contravariant, source)
				}
			} else {
				if slots[idx].covariant == ct.TYPE_NONE {
					slots[idx].covariant = source
				} else if slots[idx].covariant != source {
					slots[idx].covariant, _ = ct.make_union2(&c.store, slots[idx].covariant, source)
				}
			}
			return true
		}
	}

	// 1b. Identical non-infer source & target (e.g. default type args `any == any` in
	//     `Iterator<T, any, any>` vs `Iterator<infer V, any, any>`) always match!
	if source == target && !_type_mentions_any_param(c, target, infer_params, 0) {
		return true
	}

	sh := ct.store_header(&c.store, source)
	th := ct.store_header(&c.store, target)
	if sh == nil || th == nil {
		if hit_instantiable != nil {
			hit_instantiable^ = true
		}
		return true
	}

	// When tracking `hit_instantiable` (sound definitely-false detection on generic containers),
	// any instantiable non-container on `source` or non-infer instantiable on `target` makes
	// structural failure uncertain (e.g. `{ then: T }` vs `{ then(...): any }` MUST defer!).
	if hit_instantiable != nil {
		#partial switch sh.kind {
		case .Type_Parameter, .Indexed_Access, .Conditional, .Mapped, .Substitution, .Index, .Template_Literal, .String_Mapping:
			hit_instantiable^ = true
			return false
		case .Intrinsic:
			if source == ct.TYPE_ANY || source == ct.TYPE_UNKNOWN {
				hit_instantiable^ = true
				return false
			}
		}
		#partial switch th.kind {
		case .Type_Parameter, .Indexed_Access, .Conditional, .Mapped, .Substitution, .Index:
			hit_instantiable^ = true
			return false
		}
	}

	// 2. Intersection target: e.g. `object & { then(onfulfilled: infer F, ...args: infer _): any }`.
	if th.kind == .Intersection {
		inter := ct.store_intersection(&c.store, target)
		if inter == nil {
			return true
		}
		m_stack: [8]ct.Type_Id = ---
		m_copy, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
		if len(m_copy) != len(inter.types) {
			if m_heap {
				delete(m_copy, c.heap_alloc)
			}
			if hit_instantiable != nil {
				hit_instantiable^ = true
			}
			return false
		}
		defer if m_heap {
			delete(m_copy, c.heap_alloc)
		}
		for m in m_copy {
			if !_match_infer_pattern(c, source, m, infer_params, slots, depth + 1, contravariant, hit_instantiable) {
				return false
			}
		}
		return true
	}

	// 3. Union target: e.g. `(infer U) | undefined` or `string | Box<infer U>`.
	if th.kind == .Union {
		if hit_instantiable != nil {
			hit_instantiable^ = true
		}
		u := ct.store_union(&c.store, target)
		if u == nil {
			return true
		}
		m_stack: [8]ct.Type_Id = ---
		m_copy, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
		if len(m_copy) != len(u.types) {
			if m_heap {
				delete(m_copy, c.heap_alloc)
			}
			return false
		}
		defer if m_heap {
			delete(m_copy, c.heap_alloc)
		}

		// When source is also a union, filter out source constituents already satisfied by
		// non-infer target constituents (e.g. `{ a: number } | undefined` vs `{ a: infer V } | undefined`).
		eff_source := source
		if sh.kind == .Union {
			if su := ct.store_union(&c.store, source); su != nil && len(su.types) > 0 {
				su_stack: [16]ct.Type_Id = ---
				su_copy, su_heap := _stack_or_heap_copy(su.types, su_stack[:], c.heap_alloc)
				defer if su_heap {
					delete(su_copy, c.heap_alloc)
				}
				rem_stack: [16]ct.Type_Id = ---
				rem, rem_heap := _stack_or_heap_alloc(ct.Type_Id, rem_stack[:], len(su_copy), c.heap_alloc)
				defer if rem_heap {
					delete(rem, c.heap_alloc)
				}
				rem_len := 0
				for sm in su_copy {
					matched_non_infer := false
					for tm in m_copy {
						if !_type_mentions_any_param(c, tm, infer_params, 0) && is_type_assignable_to(c, sm, tm) {
							matched_non_infer = true
							break
						}
					}
					if !matched_non_infer {
						rem[rem_len] = sm
						rem_len += 1
					}
				}
				if rem_len > 0 && rem_len < len(su_copy) {
					eff_source, _ = ct.make_union(&c.store, rem[:rem_len])
				}
			}
		}

		for m in m_copy {
			if _type_mentions_any_param(c, m, infer_params, 0) {
				_ = _match_infer_pattern(c, eff_source, m, infer_params, slots, depth + 1, contravariant, hit_instantiable)
			}
		}
		return true
	}

	// 4. Union source against structured non-union target: distribute matching across every
	//    constituent so covariant positions union and contravariant positions intersect
	//    (handles `((k: A) => void) | ((k: B) => void)` -> `A & B` for any union arity).
	if sh.kind == .Union {
		su := ct.store_union(&c.store, source)
		if su == nil || len(su.types) == 0 {
			return false
		}
		s_stack: [16]ct.Type_Id = ---
		s_copy, s_heap := _stack_or_heap_copy(su.types, s_stack[:], c.heap_alloc)
		if len(s_copy) != len(su.types) {
			if s_heap {
				delete(s_copy, c.heap_alloc)
			}
			if hit_instantiable != nil {
				hit_instantiable^ = true
			}
			return false
		}
		defer if s_heap {
			delete(s_copy, c.heap_alloc)
		}
		for sm in s_copy {
			if !_match_infer_pattern(c, sm, target, infer_params, slots, depth + 1, contravariant, hit_instantiable) {
				return false
			}
		}
		return true
	}

	// 5. Template literal pattern matching: `` S extends `${infer Head}-${infer Tail}` ``!
	if th.kind == .Template_Literal {
		return _match_infer_template_literal(c, source, target, infer_params, slots, depth + 1, contravariant)
	}

	// 6. Tuple / variadic tuple pattern matching: `[infer First, ...infer Rest]`, `[...infer Init, infer Last]`!
	if th.kind == .Tuple {
		return _match_infer_tuple(c, source, target, infer_params, slots, depth + 1, contravariant, hit_instantiable)
	}

	// 7. Object / Function / Constructor / Generic Type_Reference pattern matching.
	if th.kind == .Object {
		return _match_infer_object(c, source, target, infer_params, slots, depth + 1, contravariant, hit_instantiable)
	}

	return true
}

@(private = "file", require_results)
_match_infer_template_literal :: proc(
	c: ^Checker,
	source, target: ct.Type_Id,
	infer_params: []ct.Type_Id,
	slots: []_Infer_Slot,
	depth: int,
	contravariant: bool,
) -> bool {
	ttpl := ct.store_template_literal(&c.store, target)
	if ttpl == nil || len(ttpl.texts) == 0 {
		return false
	}
	t_texts, e1 := make([]string, len(ttpl.texts), c.heap_alloc)
	t_types, e2 := make([]ct.Type_Id, len(ttpl.types), c.heap_alloc)
	if e1 != nil || e2 != nil {
		delete(t_texts, c.heap_alloc)
		delete(t_types, c.heap_alloc)
		return false
	}
	defer {
		delete(t_texts, c.heap_alloc)
		delete(t_types, c.heap_alloc)
	}
	copy(t_texts, ttpl.texts)
	copy(t_types, ttpl.types)

	// Case A: Source is a concrete String_Literal!
	if lit := ct.store_literal(&c.store, source); lit != nil && lit.kind == .String {
		text := lit.raw_text
		prefix := t_texts[0]
		suffix := t_texts[len(t_texts) - 1]
		if !strings.has_prefix(text, prefix) || !strings.has_suffix(text, suffix) {
			return false
		}
		if len(text) < len(prefix) + len(suffix) {
			return false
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
						return false
					}
					piece = text[pos : pos + idx]
					pos += idx + len(sep)
				} else {
					// Adjacent placeholders (`${infer First}${infer Rest}`):
					// if concrete string literal, match it; else consume 1 UTF-8 codepoint (TS semantics!).
					if h_lit := ct.store_literal(&c.store, t_types[i]); h_lit != nil && h_lit.kind == .String {
						if !strings.has_prefix(text[pos:end], h_lit.raw_text) {
							return false
						}
						piece = h_lit.raw_text
						pos += len(h_lit.raw_text)
					} else {
						if pos >= end {
							return false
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

			piece_t := _template_piece_to_type(c, piece, t_types[i], infer_params)
			if !_match_infer_pattern(c, piece_t, t_types[i], infer_params, slots, depth + 1, contravariant) {
				return false
			}
		}
		return pos == end
	}

	// Case B: Source is also a Template_Literal with matching spans!
	if ct.store_kind(&c.store, source) == .Template_Literal {
		stpl := ct.store_template_literal(&c.store, source)
		if stpl != nil && len(stpl.texts) == len(t_texts) && len(stpl.types) == len(t_types) {
			if !strings.has_prefix(stpl.texts[0], t_texts[0]) ||
				!strings.has_suffix(stpl.texts[len(stpl.texts) - 1], t_texts[len(t_texts) - 1]) {
				return false
			}
			for i in 1 ..< len(t_texts) - 1 {
				if stpl.texts[i] != t_texts[i] {
					return false
				}
			}
			s_types, st_err := make([]ct.Type_Id, len(stpl.types), c.heap_alloc)
			if st_err != nil {
				return false
			}
			defer delete(s_types, c.heap_alloc)
			copy(s_types, stpl.types)
			for i in 0 ..< len(t_types) {
				if !_match_infer_pattern(c, s_types[i], t_types[i], infer_params, slots, depth + 1, contravariant) {
					return false
				}
			}
			return true
		}
	}

	return false
}

// Convert a matched template literal substring into a string literal — OR, per TS 4.8,
// into a number/boolean/bigint literal when matching `infer U extends number/boolean/bigint`!
@(private = "file", require_results)
_template_piece_to_type :: proc(
	c: ^Checker,
	piece: string,
	hole: ct.Type_Id,
	infer_params: []ct.Type_Id,
) -> ct.Type_Id {
	is_infer := false
	for ip in infer_params {
		if ip == hole {
			is_infer = true
			break
		}
	}
	if is_infer {
		if tp := ct.store_type_param(&c.store, hole); tp != nil && tp.constraint != ct.TYPE_NONE {
			cf := ct.store_flags(&c.store, tp.constraint)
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
	atom := intern_str(c, piece)
	sl, _ := ct.make_string_literal(&c.store, atom, piece)
	return sl
}

@(private = "file", require_results)
_match_infer_tuple :: proc(
	c: ^Checker,
	source, target: ct.Type_Id,
	infer_params: []ct.Type_Id,
	slots: []_Infer_Slot,
	depth: int,
	contravariant: bool,
	hit_instantiable: ^bool = nil,
) -> bool {
	tt := ct.store_tuple(&c.store, target)
	if tt == nil {
		return false
	}
	t_len := len(tt.elem_types)
	t_elems, e1 := make([]ct.Type_Id, t_len, c.heap_alloc)
	t_flags, e2 := make([]ct.Tuple_Elem_Flags, t_len, c.heap_alloc)
	if e1 != nil || e2 != nil {
		delete(t_elems, c.heap_alloc)
		delete(t_flags, c.heap_alloc)
		if hit_instantiable != nil {
			hit_instantiable^ = true
		}
		return false
	}
	defer {
		delete(t_elems, c.heap_alloc)
		delete(t_flags, c.heap_alloc)
	}
	copy(t_elems, tt.elem_types)
	copy(t_flags, tt.elem_flags)

	// Locate rest / variadic element in target pattern if present.
	t_rest_idx := -1
	for i in 0 ..< t_len {
		if (.Rest in t_flags[i]) || (.Variadic in t_flags[i]) {
			t_rest_idx = i
			break
		}
	}

	// Source is an Array (e.g. `number[]` matching `[...infer R]` or `[...(infer E)[]]`).
	if s_arr_el, _, s_is_arr := get_array_element_type(c, source); s_is_arr {
		if t_len == 1 && t_rest_idx == 0 {
			if .Variadic in t_flags[0] {
				return _match_infer_pattern(c, source, t_elems[0], infer_params, slots, depth + 1, contravariant, hit_instantiable)
			}
			return _match_infer_pattern(c, s_arr_el, t_elems[0], infer_params, slots, depth + 1, contravariant, hit_instantiable)
		}
		return false
	}

	if ct.store_kind(&c.store, source) != .Tuple {
		return false
	}
	st := ct.store_tuple(&c.store, source)
	if st == nil {
		return false
	}
	s_len := len(st.elem_types)
	s_ro := st.is_readonly
	s_elems, se1 := make([]ct.Type_Id, s_len, c.heap_alloc)
	s_flags, se2 := make([]ct.Tuple_Elem_Flags, s_len, c.heap_alloc)
	s_names: []str.Atom
	if len(st.elem_names) > 0 {
		s_names, _ = make([]str.Atom, len(st.elem_names), c.heap_alloc)
		copy(s_names, st.elem_names)
	}
	if se1 != nil || se2 != nil {
		delete(s_elems, c.heap_alloc)
		delete(s_flags, c.heap_alloc)
		delete(s_names, c.heap_alloc)
		if hit_instantiable != nil {
			hit_instantiable^ = true
		}
		return false
	}
	defer {
		delete(s_elems, c.heap_alloc)
		delete(s_flags, c.heap_alloc)
		delete(s_names, c.heap_alloc)
	}
	copy(s_elems, st.elem_types)
	copy(s_flags, st.elem_flags)

	if hit_instantiable != nil {
		for ef in s_flags {
			if .Variadic in ef {
				hit_instantiable^ = true
				return false
			}
		}
	}

	// No rest/variadic in target pattern: fixed positional match.
	if t_rest_idx < 0 {
		if s_len > t_len {
			return false
		}
		for i in 0 ..< t_len {
			if i < s_len {
				if !_match_infer_pattern(c, s_elems[i], t_elems[i], infer_params, slots, depth + 1, contravariant, hit_instantiable) {
					return false
				}
			} else if .Optional not_in t_flags[i] {
				return false
			}
		}
		return true
	}

	// Target has rest/variadic at `t_rest_idx`: split into prefix `0..pre`, middle, suffix `suf`.
	pre := t_rest_idx
	suf := t_len - t_rest_idx - 1
	if s_len < pre + suf {
		return false
	}

	// Match leading prefix.
	for i in 0 ..< pre {
		if (.Rest in s_flags[i]) || (.Variadic in s_flags[i]) {
			return false
		}
		if !_match_infer_pattern(c, s_elems[i], t_elems[i], infer_params, slots, depth + 1, contravariant, hit_instantiable) {
			return false
		}
	}

	// Match trailing suffix.
	for j in 0 ..< suf {
		si := s_len - suf + j
		ti := t_rest_idx + 1 + j
		if (.Rest in s_flags[si]) || (.Variadic in s_flags[si]) {
			return false
		}
		if !_match_infer_pattern(c, s_elems[si], t_elems[ti], infer_params, slots, depth + 1, contravariant, hit_instantiable) {
			return false
		}
	}

	// Match middle slice `s_elems[pre ..< s_len - suf]`.
	mid_end := s_len - suf
	if .Variadic in t_flags[t_rest_idx] {
		mid_names := s_names[pre:mid_end] if len(s_names) >= mid_end else nil
		mid_tup := eval_tuple_type(c, s_elems[pre:mid_end], s_flags[pre:mid_end], mid_names, s_ro)
		return _match_infer_pattern(c, mid_tup, t_elems[t_rest_idx], infer_params, slots, depth + 1, contravariant, hit_instantiable)
	}

	// `.Rest` element (e.g. `...(infer E)[]`).
	if mid_end > pre {
		mid_u, _ := ct.make_union(&c.store, s_elems[pre:mid_end])
		return _match_infer_pattern(c, mid_u, t_elems[t_rest_idx], infer_params, slots, depth + 1, contravariant, hit_instantiable)
	}
	return _match_infer_pattern(c, ct.TYPE_NEVER, t_elems[t_rest_idx], infer_params, slots, depth + 1, contravariant, hit_instantiable)
}

@(private = "file", require_results)
_match_infer_object :: proc(
	c: ^Checker,
	source, target: ct.Type_Id,
	infer_params: []ct.Type_Id,
	slots: []_Infer_Slot,
	depth: int,
	contravariant: bool,
	hit_instantiable: ^bool = nil,
) -> bool {
	sh := ct.store_header(&c.store, source)
	th := ct.store_header(&c.store, target)
	if sh == nil || th == nil {
		return false
	}
	s_kind := sh.kind
	s_sym := sh.symbol
	t_obj_flags := th.object_flags
	t_sym := th.symbol

	// 1. Generic Type_Reference matching (`Promise<number>` vs `Promise<infer V>`, `Map<K, V>` vs `Map<infer K, infer V>`,
	// `Array<string>` vs `Array<infer E>`, `Tuple` vs `Array<infer E>`).
	if (.Reference in t_obj_flags) {
		tobj := ct.store_object(&c.store, target)
		t_type_args := ct.object_type_args(&c.store, tobj)
		if tobj != nil && len(t_type_args) > 0 {
			// Tuple vs Array<infer E> / ReadonlyArray<infer E>.
			if t_arr_el, _, t_is_arr := get_array_element_type(c, target); t_is_arr {
				if s_kind == .Tuple {
					return _match_infer_pattern(c, _tuple_element_union(c, source), t_arr_el, infer_params, slots, depth + 1, contravariant, hit_instantiable)
				}
				if s_arr_el, _, s_is_arr := get_array_element_type(c, source); s_is_arr {
					return _match_infer_pattern(c, s_arr_el, t_arr_el, infer_params, slots, depth + 1, contravariant, hit_instantiable)
				}
			}

			// Direct same-target or same-symbol Type_Reference match.
			if s_kind == .Object {
				sobj := ct.store_object(&c.store, source)
				s_type_args := ct.object_type_args(&c.store, sobj)
				if sobj != nil && len(s_type_args) == len(t_type_args) &&
					((sobj.target != ct.TYPE_NONE && sobj.target == tobj.target) ||
						(s_sym != binder.SYMBOL_ID_NONE && s_sym == t_sym)) {
					s_args, sa_err := make([]ct.Type_Id, len(s_type_args), c.heap_alloc)
					t_args, ta_err := make([]ct.Type_Id, len(t_type_args), c.heap_alloc)
					if sa_err == nil && ta_err == nil {
						copy(s_args, s_type_args)
						copy(t_args, t_type_args)
						ok := true
						for i in 0 ..< len(s_args) {
							if !_match_infer_pattern(c, s_args[i], t_args[i], infer_params, slots, depth + 1, contravariant, hit_instantiable) {
								ok = false
								break
							}
						}
						delete(s_args, c.heap_alloc)
						delete(t_args, c.heap_alloc)
						return ok
					}
					delete(s_args, c.heap_alloc)
					delete(t_args, c.heap_alloc)
				}
			}

			// Check base types of `source` (e.g. `RegExpMatchArray extends Array<string>` vs `Array<infer E>`).
			// For unmaterialized lazy generic `Type_Reference`s (e.g. Kysely `SelectQueryBuilder<DB, TB, O>`),
			// inspect `sobj.target`'s base types first so we NEVER eagerly materialize 80+ methods!
			if s_kind == .Object && t_sym != binder.SYMBOL_ID_NONE {
				sh_now := ct.store_header(&c.store, source)
				if sh_now != nil && (.Reference in sh_now.object_flags) && (.Members_Resolved not_in sh_now.object_flags) {
					if sobj_ref := ct.store_object(&c.store, source); sobj_ref != nil && sobj_ref.target != ct.TYPE_NONE {
						ref_tgt := sobj_ref.target
						ensure_object_members_resolved(c, ref_tgt)
						if tgt_obj := ct.store_object(&c.store, ref_tgt); tgt_obj != nil {
							matched_base := ct.TYPE_NONE
							for b in ct.object_base_types(&c.store, tgt_obj) {
								if bh := ct.store_header(&c.store, b); bh != nil && bh.symbol == t_sym {
									matched_base = b
									break
								}
							}
							if matched_base != ct.TYPE_NONE {
								ref_m := _get_or_create_ref_mapper(c, source, ref_tgt)
								inst_base := instantiate_type(c, matched_base, ref_m) if ref_m != ct.MAPPER_ID_NONE else matched_base
								return _match_infer_object(c, inst_base, target, infer_params, slots, depth + 1, contravariant, hit_instantiable)
							}
						}
					}
				} else {
					ensure_object_members_resolved(c, source)
					if sobj_now := ct.store_object(&c.store, source); sobj_now != nil {
						s_bases := ct.object_base_types(&c.store, sobj_now)
						if len(s_bases) > 0 {
							bases, b_err := make([]ct.Type_Id, len(s_bases), c.heap_alloc)
							if b_err == nil {
								copy(bases, s_bases)
								for b in bases {
									bh := ct.store_header(&c.store, b)
									if bh != nil && bh.symbol == t_sym {
										ok := _match_infer_object(c, b, target, infer_params, slots, depth + 1, contravariant, hit_instantiable)
										delete(bases, c.heap_alloc)
										return ok
									}
								}
								delete(bases, c.heap_alloc)
							}
						}
					}
				}
			}
		}
	}

	ensure_object_members_resolved(c, target)
	tobj := ct.store_object(&c.store, target)
	if tobj == nil {
		return false
	}

	// 2. Call signatures: `(...args: infer P) => infer R`!
	if len(ct.object_call_sigs(&c.store, tobj)) > 0 {
		// Fast lazy check: an unmaterialized generic `Type_Reference` whose target interface/class
		// has zero call signatures cannot match a callable pattern (avoids eagerly materializing
		// 80+ method interfaces like `SelectQueryBuilder<DB, TB, O>`!).
		if s_kind == .Object {
			if sh_now := ct.store_header(&c.store, source); sh_now != nil &&
				(.Reference in sh_now.object_flags) && (.Members_Resolved not_in sh_now.object_flags) {
				if sobj_ref := ct.store_object(&c.store, source); sobj_ref != nil && sobj_ref.target != ct.TYPE_NONE {
					ref_tgt := sobj_ref.target
					ensure_object_members_resolved(c, ref_tgt)
					if tgt_obj := ct.store_object(&c.store, ref_tgt); tgt_obj != nil && len(ct.object_call_sigs(&c.store, tgt_obj)) == 0 {
						return false
					}
				}
			}
		}
		sbuf: _Sig_Buf
		defer _sig_buf_destroy(&sbuf)
		_collect_signatures_buf(c, source, false, &sbuf)
		s_sigs := _sig_buf_slice(&sbuf)
		if len(s_sigs) == 0 {
			return false
		}
		// Match target call signatures against source's trailing overload signatures pairwise
		// (matching TS `inferFromSignatures`: 1 target sig matches the LAST source overload;
		// N target sigs match the last N source overloads in order, e.g. Zustand `StoreDevtools`).
		t_sigs_raw := ct.object_call_sigs(&c.store, ct.store_object(&c.store, target))
		t_sigs_stack: [8]ct.Sig_Id = ---
		t_sigs, t_sigs_heap := _stack_or_heap_copy(t_sigs_raw, t_sigs_stack[:], c.heap_alloc)
		defer if t_sigs_heap {
			delete(t_sigs, c.heap_alloc)
		}
		if len(t_sigs) != len(t_sigs_raw) {
			return false
		}
		s_count := len(s_sigs)
		t_count := len(t_sigs)
		for ti in 0 ..< t_count {
			si := (s_count - t_count + ti) if s_count >= t_count else (0 if ti < t_count - s_count else ti - (t_count - s_count))
			if !_match_infer_signature(c, s_sigs[si], t_sigs[ti], infer_params, slots, depth + 1, contravariant, hit_instantiable) {
				return false
			}
		}
	}

	// 3. Construct signatures: `abstract new (...args: infer P) => infer R`!
	if len(ct.object_construct_sigs(&c.store, ct.store_object(&c.store, target))) > 0 {
		if s_kind == .Object {
			if sh_now := ct.store_header(&c.store, source); sh_now != nil &&
				(.Reference in sh_now.object_flags) && (.Members_Resolved not_in sh_now.object_flags) {
				if sobj_ref := ct.store_object(&c.store, source); sobj_ref != nil && sobj_ref.target != ct.TYPE_NONE {
					ref_tgt := sobj_ref.target
					ensure_object_members_resolved(c, ref_tgt)
					if tgt_obj := ct.store_object(&c.store, ref_tgt); tgt_obj != nil && len(ct.object_construct_sigs(&c.store, tgt_obj)) == 0 {
						return false
					}
				}
			}
		}
		sbuf: _Sig_Buf
		defer _sig_buf_destroy(&sbuf)
		_collect_signatures_buf(c, source, true, &sbuf)
		s_sigs := _sig_buf_slice(&sbuf)
		if len(s_sigs) == 0 {
			return false
		}
		t_sigs_raw := ct.object_construct_sigs(&c.store, ct.store_object(&c.store, target))
		t_sigs_stack: [8]ct.Sig_Id = ---
		t_sigs, t_sigs_heap := _stack_or_heap_copy(t_sigs_raw, t_sigs_stack[:], c.heap_alloc)
		defer if t_sigs_heap {
			delete(t_sigs, c.heap_alloc)
		}
		if len(t_sigs) != len(t_sigs_raw) {
			return false
		}
		s_count := len(s_sigs)
		t_count := len(t_sigs)
		for ti in 0 ..< t_count {
			si := (s_count - t_count + ti) if s_count >= t_count else (0 if ti < t_count - s_count else ti - (t_count - s_count))
			if !_match_infer_signature(c, s_sigs[si], t_sigs[ti], infer_params, slots, depth + 1, contravariant, hit_instantiable) {
				return false
			}
		}
	}

	// 4. Structural properties: `T extends { prop: infer V }` & `Promise<T> extends PromiseLike<infer V>`!
	t_prop_count := len(ct.object_props(&c.store, ct.store_object(&c.store, target)))
	for i in 0 ..< t_prop_count {
		tp := ct.object_props(&c.store, ct.store_object(&c.store, target))[i]
		sp, found := get_property_of_type(c, source, tp.name)
		if !found {
			if .Optional in tp.flags {
				continue
			}
			if hit_instantiable != nil {
				if iv, has_idx := get_index_value_of_type(c, source, ct.TYPE_STRING); has_idx {
					if iv == ct.TYPE_ANY || _is_instantiable_type(c, iv) {
						hit_instantiable^ = true
					}
				}
			}
			return false
		}
		if !_match_infer_pattern(c, sp.type_id, tp.type_id, infer_params, slots, depth + 1, contravariant, hit_instantiable) {
			return false
		}
	}

	// 5. Index signatures: `T extends { [k: string]: infer V }`!
	t_idx_count := len(ct.object_index_infos(&c.store, ct.store_object(&c.store, target)))
	for i in 0 ..< t_idx_count {
		t_idx := ct.object_index_infos(&c.store, ct.store_object(&c.store, target))[i]
		if s_val, has_idx := get_index_value_of_type(c, source, t_idx.key_type); has_idx {
			if !_match_infer_pattern(c, s_val, t_idx.value_type, infer_params, slots, depth + 1, contravariant, hit_instantiable) {
				return false
			}
		} else if s_kind == .Object {
			// Anonymous object literal props against index sig value type.
			ensure_object_members_resolved(c, source)
			sobj := ct.store_object(&c.store, source)
			s_props := ct.object_props(&c.store, sobj)
			if sobj != nil && len(s_props) > 0 {
				vals, v_err := make([]ct.Type_Id, len(s_props), c.heap_alloc)
				if v_err == nil {
					for p, pi in s_props {
						vals[pi] = p.type_id
					}
					u, _ := ct.make_union(&c.store, vals)
					delete(vals, c.heap_alloc)
					if !_match_infer_pattern(c, u, t_idx.value_type, infer_params, slots, depth + 1, contravariant, hit_instantiable) {
						return false
					}
				}
			}
		}
	}

	return true
}

@(private = "file", require_results)
_match_infer_signature :: proc(
	c: ^Checker,
	s_sig_id, t_sig_id: ct.Sig_Id,
	infer_params: []ct.Type_Id,
	slots: []_Infer_Slot,
	depth: int,
	contravariant: bool,
	hit_instantiable: ^bool = nil,
) -> bool {
	ssig := ct.store_signature(&c.store, s_sig_id)
	tsig := ct.store_signature(&c.store, t_sig_id)
	if ssig == nil || tsig == nil {
		return false
	}
	// When matching a generic source signature `<T extends C>(...) => R` against a non-generic
	// conditional `infer` target `(...args: infer A) => infer R`, erase source type parameters
	// to their constraints (or `unknown` if unconstrained) so unbound `T` never leaks!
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

	// Match `this` parameter if target specifies one (e.g. `ThisParameterType<T>`).
	if t.this_param != ct.TYPE_NONE {
		s_this := s.this_param if s.this_param != ct.TYPE_NONE else ct.TYPE_UNKNOWN
		if !_match_infer_pattern(c, s_this, t.this_param, infer_params, slots, depth + 1, param_contra, hit_instantiable) {
			return false
		}
	}

	t_fixed := len(t.params) - (1 if t.has_rest else 0)

	// Match leading fixed positional parameters (contravariant position).
	for i in 0 ..< t_fixed {
		if i < len(s.params) {
			sp_t, ok := _sig_param_type_at(c, &s, i)
			if ok {
				if !_match_infer_pattern(c, sp_t, t.params[i].type_id, infer_params, slots, depth + 1, param_contra, hit_instantiable) {
					return false
				}
			}
		} else if s.has_rest {
			sp_t, ok := _sig_param_type_at(c, &s, i)
			if ok {
				if !_match_infer_pattern(c, sp_t, t.params[i].type_id, infer_params, slots, depth + 1, param_contra, hit_instantiable) {
					return false
				}
			}
		} else if !t.params[i].is_optional {
			// Source has fewer params (valid in JS/TS for `(x: T) => void` vs `() => void`, infer `never` or `unknown`).
			if _type_mentions_any_param(c, t.params[i].type_id, infer_params, 0) {
				return false
			}
		}
	}

	// Match target rest parameter (`...args: infer P`) as a Tuple of source's remaining params (contravariant).
	if t.has_rest && len(t.params) > 0 {
		t_rest_type := t.params[len(t.params) - 1].type_id
		rem_tuple := _build_params_tuple(c, &s, t_fixed)
		if !_match_infer_pattern(c, rem_tuple, t_rest_type, infer_params, slots, depth + 1, param_contra, hit_instantiable) {
			return false
		}
	}

	// Match type predicate (`(arg: any) => arg is infer R` / `asserts arg is infer R`).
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

	// Match return type (`infer R`, covariant position).
	if !_match_infer_pattern(c, s.return_type, t.return_type, infer_params, slots, depth + 1, contravariant, hit_instantiable) {
		return false
	}

	return true
}

// Convert signature parameters starting at `start_idx` into a Tuple type (for `Parameters<F>` / `ConstructorParameters<C>`
// and partial prefix matching like `T extends (c: HTMLElement, ...args: infer P) => infer R`).
@(private = "file", require_results)
_build_params_tuple :: proc(c: ^Checker, sig: ^ct.Signature, start_idx: int) -> ct.Type_Id {
	// If `start_idx` falls at or inside a trailing rest parameter (e.g. `(...args: [HTMLElement, Matcher, Opts?]) => T`
	// with `start_idx == 1`, or `(...args: string[]) => void` with `start_idx == 1`), slice into that rest parameter!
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
		if ct.store_kind(&c.store, rest_u) == .Tuple {
			if tup := ct.store_tuple(&c.store, rest_u); tup != nil {
				n := len(tup.elem_types)
				slice_start := n
				for i in 0 ..< n {
					ef := tup.elem_flags[i] if i < len(tup.elem_flags) else ct.Tuple_Elem_Flags{.Required}
					if (.Rest in ef) || (.Variadic in ef) {
						slice_start = i
						break
					}
					if i == rest_offset {
						slice_start = i
						break
					}
				}
				if slice_start >= n {
					empty, _ := ct.make_tuple_type(&c.store, nil, nil, nil, tup.is_readonly)
					return empty
				}
				rem_n := n - slice_start
				e_stack: [8]ct.Type_Id = ---
				f_stack: [8]ct.Tuple_Elem_Flags = ---
				n_stack: [8]str.Atom = ---
				re, re_heap := _stack_or_heap_copy(tup.elem_types[slice_start:], e_stack[:], c.heap_alloc)
				rf, rf_heap := _stack_or_heap_copy(tup.elem_flags[slice_start:], f_stack[:], c.heap_alloc)
				rn: []str.Atom
				rn_heap := false
				if len(tup.elem_names) >= n {
					rn, rn_heap = _stack_or_heap_copy(tup.elem_names[slice_start:n], n_stack[:], c.heap_alloc)
				}
				is_ro := tup.is_readonly
				defer {
					if re_heap {
						delete(re, c.heap_alloc)
					}
					if rf_heap {
						delete(rf, c.heap_alloc)
					}
					if rn_heap {
						delete(rn, c.heap_alloc)
					}
				}
				if len(re) == rem_n && len(rf) == rem_n {
					return eval_tuple_type(c, re, rf, rn, is_ro)
				}
			}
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
	names, e3 := make([]str.Atom, len(rem), c.heap_alloc)
	if e1 != nil || e2 != nil || e3 != nil {
		delete(elems, c.heap_alloc)
		delete(flags, c.heap_alloc)
		delete(names, c.heap_alloc)
		return ct.TYPE_ERROR
	}
	defer {
		delete(elems, c.heap_alloc)
		delete(flags, c.heap_alloc)
		delete(names, c.heap_alloc)
	}

	has_names := false
	for p, i in rem {
		names[i] = p.name
		if p.name != str.ATOM_NONE {
			has_names = true
		}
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
	names_arg := names if has_names else nil
	return eval_tuple_type(c, elems, flags, names_arg, false)
}

@(private = "file", require_results)
_mentions_cache_slot :: #force_inline proc "contextless" (id: ct.Type_Id, params: []ct.Type_Id) -> u32 {
	h := u64(id) * 11400714819323198485
	for p in params {
		h = (h ~ u64(p)) * 1099511628211
	}
	return u32(h >> 32) & MENTIONS_CACHE_MASK
}

@(private = "file", require_results)
_mapper_targets_mention_any_param :: proc(
	c: ^Checker,
	mapper_id: ct.Mapper_Id,
	params: []ct.Type_Id,
	depth: int,
	visited: ^_Type_Visit_Set,
	saw_unresolved: ^bool,
) -> bool {
	if mapper_id == ct.MAPPER_ID_NONE || depth >= 12 {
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
		return _type_mentions_any_param(c, ct.Type_Id(m.b), params, depth + 1, visited, saw_unresolved)
	case .Array:
		for tgt in ct.store_type_list(&c.store, ct.Type_List_Id(m.b)) {
			if _type_mentions_any_param(c, tgt, params, depth + 1, visited, saw_unresolved) {
				return true
			}
		}
		return false
	case .Composite, .Merged:
		return _mapper_targets_mention_any_param(c, ct.Mapper_Id(m.a), params, depth + 1, visited, saw_unresolved) ||
			_mapper_targets_mention_any_param(c, ct.Mapper_Id(m.b), params, depth + 1, visited, saw_unresolved)
	}
	return false
}

@(private = "package", require_results)
_type_mentions_any_param :: proc(
	c: ^Checker,
	id: ct.Type_Id,
	params: []ct.Type_Id,
	depth: int,
	visited: ^_Type_Visit_Set = nil,
	saw_unresolved: ^bool = nil,
) -> bool {
	if depth >= 12 || id < ct.TYPE_FIRST_DYNAMIC {
		return false
	}
	for p in params {
		if id == p {
			return true
		}
	}
	if !could_contain_type_variables(c, id) {
		return false
	}

	use_cache := depth == 0 && visited == nil && len(params) >= 1 && len(params) <= 4
	cache_slot := u32(0)
	if use_cache {
		cache_slot = _mentions_cache_slot(id, params)
		if c.mentions_cache != nil {
			entry := c.mentions_cache[cache_slot]
			if entry.type_id == id && int(entry.params_len) == len(params) {
				matched := true
				for i in 0 ..< len(params) {
					if entry.params[i] != params[i] {
						matched = false
						break
					}
				}
				if matched {
					return entry.result != 0
				}
			}
		}
	}

	local_v: _Type_Visit_Set = ---
	v := visited
	if v == nil {
		local_v.len = 0
		v = &local_v
	}
	if !_type_visit_enter(v, id) {
		return false
	}

	local_unresolved := false
	unres_ptr := saw_unresolved if saw_unresolved != nil else &local_unresolved

	res := false
	h := ct.store_header(&c.store, id)
	if h != nil {
		#partial switch h.kind {
		case .Union:
			if u := ct.store_union(&c.store, id); u != nil {
				for m in u.types {
					if _type_mentions_any_param(c, m, params, depth + 1, v, unres_ptr) {
						res = true
						break
					}
				}
			}
		case .Intersection:
			if inter := ct.store_intersection(&c.store, id); inter != nil {
				for m in inter.types {
					if _type_mentions_any_param(c, m, params, depth + 1, v, unres_ptr) {
						res = true
						break
					}
				}
			}
		case .Tuple:
			if tup := ct.store_tuple(&c.store, id); tup != nil {
				for e in tup.elem_types {
					if _type_mentions_any_param(c, e, params, depth + 1, v, unres_ptr) {
						res = true
						break
					}
				}
			}
		case .Template_Literal:
			if tpl := ct.store_template_literal(&c.store, id); tpl != nil {
				for t in tpl.types {
					if _type_mentions_any_param(c, t, params, depth + 1, v, unres_ptr) {
						res = true
						break
					}
				}
			}
		case .Index:
			if idx := ct.store_index_type(&c.store, id); idx != nil {
				res = _type_mentions_any_param(c, idx.target, params, depth + 1, v, unres_ptr)
			}
		case .Indexed_Access:
			if ia := ct.store_indexed_access(&c.store, id); ia != nil {
				res = _type_mentions_any_param(c, ia.object_type, params, depth + 1, v, unres_ptr) ||
					_type_mentions_any_param(c, ia.index_type, params, depth + 1, v, unres_ptr)
			}
		case .String_Mapping:
			if sm := ct.store_string_mapping(&c.store, id); sm != nil {
				res = _type_mentions_any_param(c, sm.target, params, depth + 1, v, unres_ptr)
			}
		case .Substitution:
			if sub := ct.store_substitution(&c.store, id); sub != nil {
				res = _type_mentions_any_param(c, sub.base_type, params, depth + 1, v, unres_ptr) ||
					_type_mentions_any_param(c, sub.constraint, params, depth + 1, v, unres_ptr)
			}
		case .Mapped:
			if md := ct.store_mapped(&c.store, id); md != nil {
				res = _type_mentions_any_param(c, md.constraint_type, params, depth + 1, v, unres_ptr) ||
					_type_mentions_any_param(c, md.name_type, params, depth + 1, v, unres_ptr) ||
					_type_mentions_any_param(c, md.template_type, params, depth + 1, v, unres_ptr)
			}
		case .Conditional:
			if cd := ct.store_conditional(&c.store, id); cd != nil {
				res = _type_mentions_any_param(c, cd.check_type, params, depth + 1, v, unres_ptr) ||
					_type_mentions_any_param(c, cd.extends_type, params, depth + 1, v, unres_ptr) ||
					_type_mentions_any_param(c, cd.true_type, params, depth + 1, v, unres_ptr) ||
					_type_mentions_any_param(c, cd.false_type, params, depth + 1, v, unres_ptr)
			}
		case .Object:
			if obj := ct.store_object(&c.store, id); obj != nil {
				for a in ct.object_type_args(&c.store, obj) {
					if _type_mentions_any_param(c, a, params, depth + 1, v, unres_ptr) {
						res = true
						break
					}
				}
				if !res && (.Reference not_in h.object_flags) {
					if .Members_Resolved not_in h.object_flags {
						unres_ptr^ = true
						if (.Instantiated in h.object_flags) && obj.target != ct.TYPE_NONE {
							res = _type_mentions_any_param(c, obj.target, params, depth + 1, v, unres_ptr) ||
								_mapper_targets_mention_any_param(c, obj.mapper, params, depth + 1, v, unres_ptr)
						}
					}
					if !res {
						for prop in ct.object_props(&c.store, obj) {
							if _type_mentions_any_param(c, prop.type_id, params, depth + 1, v, unres_ptr) {
								res = true
								break
							}
						}
					}
					if !res {
						outer_sigs: for sid in ct.object_call_sigs(&c.store, obj) {
							if sig := ct.store_signature(&c.store, sid); sig != nil {
								if _type_mentions_any_param(c, sig.return_type, params, depth + 1, v, unres_ptr) {
									res = true
									break outer_sigs
								}
								for prm in sig.params {
									if _type_mentions_any_param(c, prm.type_id, params, depth + 1, v, unres_ptr) {
										res = true
										break outer_sigs
									}
								}
							}
						}
					}
				}
			}
		}
	}

	if use_cache && (res || (!local_unresolved && c.members_resolving_depth == 0 && c.unpopulated_inst_shells == 0 && len(c.pending_deferred_types) == 0)) {
		if c.mentions_cache == nil {
			mc, mc_err := make([]Mentions_Param_Entry, MENTIONS_CACHE_SIZE, c.heap_alloc)
			if mc_err == nil {
				c.mentions_cache = mc
			}
		}
		if c.mentions_cache != nil {
			entry := Mentions_Param_Entry{
				type_id    = id,
				params_len = u8(len(params)),
				result     = 1 if res else 0,
			}
			for i in 0 ..< len(params) {
				entry.params[i] = params[i]
			}
			c.mentions_cache[cache_slot] = entry
		}
	}
	return res
}

// =============================================================================
// Template Literal & Intrinsic String Mapping Evaluation
// =============================================================================

// Evaluate a template literal type: flatten nested templates and literals,
// distribute unions/booleans with `TEMPLATE_CROSS_PRODUCT_CAP` (100,000) guard.
@(require_results)
eval_template_literal_type :: proc(
	c: ^Checker,
	texts: []string,
	types: []ct.Type_Id,
	span: sp.Span = {},
) -> ct.Type_Id {
	if len(texts) == 0 {
		return ct.TYPE_STRING
	}
	if !_bump_instantiation_budget(c, span) {
		return ct.TYPE_ERROR
	}
	if len(types) == 0 {
		atom := intern_str(c, texts[0])
		lit, _ := ct.make_string_literal(&c.store, atom, texts[0])
		return lit
	}

	// Unwrap wrappers and check for `never` / `error` + compute cartesian cross-product size!
	unwrapped, u_err := make([]ct.Type_Id, len(types), c.heap_alloc)
	if u_err != nil {
		return ct.TYPE_ERROR
	}
	defer delete(unwrapped, c.heap_alloc)

	product := u64(1)
	for t, i in types {
		ut := _unwrap_algebra_wrapper(c, t)
		if ut == ct.TYPE_NEVER {
			return ct.TYPE_NEVER
		}
		if ut == ct.TYPE_ERROR {
			return ct.TYPE_ERROR
		}
		unwrapped[i] = ut

		card := u64(1)
		if ct.store_kind(&c.store, ut) == .Union {
			if u := ct.store_union(&c.store, ut); u != nil && len(u.types) > 0 {
				card = u64(len(u.types))
			}
		} else if ut == ct.TYPE_BOOLEAN {
			card = 2
		}

		if card > 1 {
			if product >= (u64(TEMPLATE_CROSS_PRODUCT_CAP) + card - 1) / card {
				emit_diag(
					c,
					c.cur_file,
					span,
					diag.DIAG_T_TYPE_COMPLEXITY_LIMIT,
					"template_cross_product_limit",
					"",
					"",
					"template literal union expansion exceeds complexity limit (100,000)",
				)
				return ct.TYPE_ERROR
			}
			product *= card
		}
	}

	// Fast path: single combination (no unions or booleans).
	if product <= 1 {
		return _eval_single_template_literal(c, texts, unwrapped, span)
	}

	// Snapshot per-slot option slices so store growth cannot invalidate pointers.
	n_slots := len(unwrapped)
	slot_opts, so_err := make([][]ct.Type_Id, n_slots, c.heap_alloc)
	if so_err != nil {
		return ct.TYPE_ERROR
	}
	defer {
		for sl in slot_opts {
			delete(sl, c.heap_alloc)
		}
		delete(slot_opts, c.heap_alloc)
	}

	for ut, i in unwrapped {
		if ct.store_kind(&c.store, ut) == .Union {
			u := ct.store_union(&c.store, ut)
			sl, _ := make([]ct.Type_Id, len(u.types), c.heap_alloc)
			copy(sl, u.types)
			slot_opts[i] = sl
		} else if ut == ct.TYPE_BOOLEAN {
			sl, _ := make([]ct.Type_Id, 2, c.heap_alloc)
			sl[0] = ct.TYPE_TRUE
			sl[1] = ct.TYPE_FALSE
			slot_opts[i] = sl
		} else {
			sl, _ := make([]ct.Type_Id, 1, c.heap_alloc)
			sl[0] = ut
			slot_opts[i] = sl
		}
	}

	indices, idx_err := make([]int, n_slots, c.heap_alloc)
	combo, cb_err := make([]ct.Type_Id, n_slots, c.heap_alloc)
	results, res_err := make([]ct.Type_Id, int(product), c.heap_alloc)
	if idx_err != nil || cb_err != nil || res_err != nil {
		delete(indices, c.heap_alloc)
		delete(combo, c.heap_alloc)
		delete(results, c.heap_alloc)
		return ct.TYPE_ERROR
	}
	defer {
		delete(indices, c.heap_alloc)
		delete(combo, c.heap_alloc)
		delete(results, c.heap_alloc)
	}

	cumulative_bytes := 0
	for out_i in 0 ..< int(product) {
		if (out_i & 63) == 0 && !_bump_instantiation_budget(c, span) {
			return ct.TYPE_ERROR
		}
		for s in 0 ..< n_slots {
			combo[s] = slot_opts[s][indices[s]]
		}
		res_i := _eval_single_template_literal(c, texts, combo, span)
		if res_i == ct.TYPE_ERROR {
			return ct.TYPE_ERROR
		}
		if lit := ct.store_literal(&c.store, res_i); lit != nil {
			cumulative_bytes += len(lit.raw_text)
		} else if tpl := ct.store_template_literal(&c.store, res_i); tpl != nil {
			for seg in tpl.texts {
				cumulative_bytes += len(seg)
			}
		}
		if cumulative_bytes > MAX_TEMPLATE_EXPANSION_BYTES {
			emit_diag(
				c,
				c.cur_file,
				span,
				diag.DIAG_T_TYPE_COMPLEXITY_LIMIT,
				"template_expansion_bytes_limit",
				"",
				"",
				"template literal union expansion exceeds byte limit",
			)
			return ct.TYPE_ERROR
		}
		results[out_i] = res_i

		// Increment mixed-radix odometer from right to left.
		for s := n_slots - 1; s >= 0; s -= 1 {
			indices[s] += 1
			if indices[s] < len(slot_opts[s]) {
				break
			}
			indices[s] = 0
		}
	}

	u_res, _ := ct.make_union(&c.store, results)
	return u_res
}

@(private = "package", require_results)
_eval_single_template_literal :: proc(
	c: ^Checker,
	texts: []string,
	types: []ct.Type_Id,
	span: sp.Span = {},
) -> ct.Type_Id {
	Text_Span :: struct {
		off: int,
		len: int,
	}

	// Re-entrant scratch save/restore on `c.template_str_buf` (backed by `c.heap_alloc`):
	// zero bump-arena allocation during assembly; interners clone only on miss.
	base := len(c.template_str_buf)
	defer resize(&c.template_str_buf, base)

	spans_stack: [16]Text_Span = ---
	spans_len := 0
	spans_heap: [dynamic]Text_Span
	defer if spans_heap.allocator.procedure != nil {
		delete(spans_heap)
	}

	types_stack: [16]ct.Type_Id = ---
	types_len := 0
	types_heap: [dynamic]ct.Type_Id
	defer if types_heap.allocator.procedure != nil {
		delete(types_heap)
	}

	push_span :: #force_inline proc(
		sp_val: Text_Span,
		stack: ^[16]Text_Span,
		slen: ^int,
		heap: ^[dynamic]Text_Span,
		alloc: mem.Allocator,
	) {
		if heap.allocator.procedure == nil {
			if slen^ < len(stack) {
				stack[slen^] = sp_val
				slen^ += 1
				return
			}
			heap^, _ = make([dynamic]Text_Span, 0, 32, alloc)
			_, _ = append(heap, ..stack[:slen^])
		}
		_, _ = append(heap, sp_val)
	}

	push_type :: #force_inline proc(
		t_val: ct.Type_Id,
		stack: ^[16]ct.Type_Id,
		tlen: ^int,
		heap: ^[dynamic]ct.Type_Id,
		alloc: mem.Allocator,
	) {
		if heap.allocator.procedure == nil {
			if tlen^ < len(stack) {
				stack[tlen^] = t_val
				tlen^ += 1
				return
			}
			heap^, _ = make([dynamic]ct.Type_Id, 0, 32, alloc)
			_, _ = append(heap, ..stack[:tlen^])
		}
		_, _ = append(heap, t_val)
	}

	append_bounded :: #force_inline proc(c: ^Checker, base: int, s: string, span: sp.Span) -> bool {
		if (len(c.template_str_buf) - base) + len(s) > MAX_TEMPLATE_STRING_BYTES {
			_emit_complexity_limit_once(c, span, "template_string_byte_limit")
			return false
		}
		_, _ = append_string(&c.template_str_buf, s)
		return true
	}

	chunk_start := len(c.template_str_buf)
	if !append_bounded(c, base, texts[0], span) {
		return ct.TYPE_ERROR
	}

	for i in 0 ..< len(types) {
		t := types[i]
		if lit_str, is_const := _template_const_text(c, t); is_const {
			if !append_bounded(c, base, lit_str, span) {
				return ct.TYPE_ERROR
			}
		} else if ct.store_kind(&c.store, t) == .Template_Literal {
			// Splice nested template literal directly!
			sub := ct.store_template_literal(&c.store, t)
			if sub != nil && len(sub.texts) > 0 {
				if !append_bounded(c, base, sub.texts[0], span) {
					return ct.TYPE_ERROR
				}
				for si in 0 ..< len(sub.types) {
					cur_types_n := len(types_heap) if types_heap.allocator.procedure != nil else types_len
					if cur_types_n >= MAX_TEMPLATE_LITERAL_PLACEHOLDERS {
						_emit_complexity_limit_once(c, span, "template_placeholder_limit")
						return ct.TYPE_ERROR
					}
					push_span(Text_Span{off = chunk_start, len = len(c.template_str_buf) - chunk_start}, &spans_stack, &spans_len, &spans_heap, c.heap_alloc)
					push_type(sub.types[si], &types_stack, &types_len, &types_heap, c.heap_alloc)
					chunk_start = len(c.template_str_buf)
					if si + 1 < len(sub.texts) {
						if !append_bounded(c, base, sub.texts[si + 1], span) {
							return ct.TYPE_ERROR
						}
					}
				}
			}
		} else {
			// Collapse adjacent `${string}${string}` with empty separator.
			cur_types_n := len(types_heap) if types_heap.allocator.procedure != nil else types_len
			last_type := ct.TYPE_NONE
			if cur_types_n > 0 {
				last_type = types_heap[cur_types_n - 1] if types_heap.allocator.procedure != nil else types_stack[cur_types_n - 1]
			}
			if cur_types_n > 0 && last_type == ct.TYPE_STRING &&
				t == ct.TYPE_STRING && len(c.template_str_buf) == chunk_start {
				// Already covered by previous `${string}`.
			} else {
				if cur_types_n >= MAX_TEMPLATE_LITERAL_PLACEHOLDERS {
					_emit_complexity_limit_once(c, span, "template_placeholder_limit")
					return ct.TYPE_ERROR
				}
				push_span(Text_Span{off = chunk_start, len = len(c.template_str_buf) - chunk_start}, &spans_stack, &spans_len, &spans_heap, c.heap_alloc)
				push_type(t, &types_stack, &types_len, &types_heap, c.heap_alloc)
				chunk_start = len(c.template_str_buf)
			}
		}

		if i + 1 < len(texts) {
			if !append_bounded(c, base, texts[i + 1], span) {
				return ct.TYPE_ERROR
			}
		}
	}
	push_span(Text_Span{off = chunk_start, len = len(c.template_str_buf) - chunk_start}, &spans_stack, &spans_len, &spans_heap, c.heap_alloc)

	text_spans := spans_heap[:] if spans_heap.allocator.procedure != nil else spans_stack[:spans_len]
	flat_types := types_heap[:] if types_heap.allocator.procedure != nil else types_stack[:types_len]

	// All placeholders were concrete -> collapse to a single String_Literal!
	if len(flat_types) == 0 {
		sp0 := text_spans[0]
		s := string(c.template_str_buf[sp0.off : sp0.off + sp0.len])
		atom := intern_str(c, s)
		lit, _ := ct.make_string_literal(&c.store, atom, s)
		return lit
	}

	// Single placeholder with empty surrounding texts (`${T}`): simplify if string-like!
	if len(flat_types) == 1 && text_spans[0].len == 0 && text_spans[1].len == 0 {
		only := flat_types[0]
		of := ct.store_flags(&c.store, only)
		if (.String in of) || (.Template_Literal in of) || (.String_Mapping in of) || (.String_Literal in of) {
			return only
		}
		if only == ct.TYPE_ANY {
			return ct.TYPE_STRING
		}
	}

	texts_stack: [16]string = ---
	flat_texts, texts_on_heap := _stack_or_heap_alloc(string, texts_stack[:], len(text_spans), c.heap_alloc)
	defer if texts_on_heap {
		delete(flat_texts, c.heap_alloc)
	}
	if len(flat_texts) != len(text_spans) {
		return ct.TYPE_ERROR
	}
	for sp_i, i in text_spans {
		flat_texts[i] = string(c.template_str_buf[sp_i.off : sp_i.off + sp_i.len])
	}

	res, _ := ct.make_template_literal_type(&c.store, flat_texts, flat_types)
	return res
}

@(private = "file", require_results)
_template_const_text :: proc(c: ^Checker, t: ct.Type_Id) -> (string, bool) {
	h := ct.store_header(&c.store, t)
	if h == nil {
		return "", false
	}
	if h.kind == .Literal {
		lit := ct.store_literal(&c.store, t)
		if lit == nil {
			return "", false
		}
		switch lit.kind {
		case .String, .Number:
			return lit.raw_text, true
		case .BigInt:
			raw := lit.raw_text
			if len(raw) > 0 && raw[len(raw) - 1] == 'n' {
				return raw[:len(raw) - 1], true
			}
			return raw, true
		case .Boolean:
			return ("true" if lit.bool_val else "false"), true
		}
	}
	if .Null in h.flags {
		return "null", true
	}
	if .Undefined in h.flags {
		return "undefined", true
	}
	return "", false
}

// Evaluate `Uppercase<T>`, `Lowercase<T>`, `Capitalize<T>`, `Uncapitalize<T>`,
// distributing over unions AND template literals!
@(require_results)
eval_string_mapping_type :: proc(
	c: ^Checker,
	kind: ct.String_Mapping_Kind,
	target_in: ct.Type_Id,
) -> ct.Type_Id {
	target := _unwrap_algebra_wrapper(c, target_in)
	h := ct.store_header(&c.store, target)
	if h == nil {
		return ct.TYPE_STRING
	}

	if (h.flags & ct.Type_Flags{.Any, .Never, .Error_Flag}) != {} {
		return target
	}

	// Distribute over unions.
	if h.kind == .Union {
		u := ct.store_union(&c.store, target)
		if u == nil || len(u.types) == 0 {
			return ct.TYPE_NEVER
		}
		u_copy, u_err := make([]ct.Type_Id, len(u.types), c.heap_alloc)
		if u_err != nil {
			return ct.TYPE_ERROR
		}
		defer delete(u_copy, c.heap_alloc)
		copy(u_copy, u.types)

		mapped, m_err := make([]ct.Type_Id, len(u_copy), c.heap_alloc)
		if m_err != nil {
			return ct.TYPE_ERROR
		}
		defer delete(mapped, c.heap_alloc)
		for m, i in u_copy {
			mapped[i] = eval_string_mapping_type(c, kind, m)
		}
		res, _ := ct.make_union(&c.store, mapped)
		return res
	}

	// Concrete string literal transformation.
	if h.kind == .Literal {
		if lit := ct.store_literal(&c.store, target); lit != nil && lit.kind == .String {
			transformed := transform_string_by_mapping(c, kind, lit.raw_text)
			atom := intern_str(c, transformed)
			res, _ := ct.make_string_literal(&c.store, atom, transformed)
			return res
		}
	}

	// Template literal distribution: e.g. `Capitalize<`hello_${string}`>` -> `` `Hello_${string}` ``!
	if h.kind == .Template_Literal {
		tpl := ct.store_template_literal(&c.store, target)
		if tpl != nil && len(tpl.texts) > 0 {
			new_texts, e1 := make([]string, len(tpl.texts), c.heap_alloc)
			new_types, e2 := make([]ct.Type_Id, len(tpl.types), c.heap_alloc)
			if e1 != nil || e2 != nil {
				delete(new_texts, c.heap_alloc)
				delete(new_types, c.heap_alloc)
				return target
			}
			defer {
				delete(new_texts, c.heap_alloc)
				delete(new_types, c.heap_alloc)
			}
			copy(new_texts, tpl.texts)
			copy(new_types, tpl.types)

			switch kind {
			case .Uppercase, .Lowercase:
				for t, i in new_texts {
					new_texts[i] = transform_string_by_mapping(c, kind, t)
				}
				for ty, i in new_types {
					tf := ct.store_flags(&c.store, ty)
					if (tf & (ct.TYPE_FLAGS_NUMBER_LIKE | ct.TYPE_FLAGS_BIGINT_LIKE)) == {} {
						new_types[i] = eval_string_mapping_type(c, kind, ty)
					}
				}
			case .Capitalize, .Uncapitalize:
				if len(new_texts[0]) > 0 {
					new_texts[0] = transform_string_by_mapping(c, kind, new_texts[0])
				} else if len(new_types) > 0 {
					new_types[0] = eval_string_mapping_type(c, kind, new_types[0])
				}
			}
			return eval_template_literal_type(c, new_texts, new_types)
		}
	}

	// Nested String_Mapping simplification (`Uppercase<Lowercase<T>>` -> `Uppercase<T>`).
	if h.kind == .String_Mapping {
		if inner := ct.store_string_mapping(&c.store, target); inner != nil {
			if inner.kind == kind {
				return target
			}
			if kind == .Uppercase || kind == .Lowercase {
				return eval_string_mapping_type(c, kind, inner.target)
			}
		}
	}

	res, _ := ct.make_string_mapping_type(&c.store, kind, target)
	return res
}

@(private = "package", require_results)
transform_string_by_mapping :: proc(c: ^Checker, kind: ct.String_Mapping_Kind, s: string) -> string {
	if len(s) == 0 {
		return s
	}
	buf, err := make([]u8, len(s), arena.allocator(&c.arena))
	if err != nil {
		return s
	}
	copy(buf, s)
	switch kind {
	case .Uppercase:
		for i in 0 ..< len(buf) {
			if buf[i] >= 'a' && buf[i] <= 'z' {
				buf[i] -= 'a' - 'A'
			}
		}
	case .Lowercase:
		for i in 0 ..< len(buf) {
			if buf[i] >= 'A' && buf[i] <= 'Z' {
				buf[i] += 'a' - 'A'
			}
		}
	case .Capitalize:
		if buf[0] >= 'a' && buf[0] <= 'z' {
			buf[0] -= 'a' - 'A'
		}
	case .Uncapitalize:
		if buf[0] >= 'A' && buf[0] <= 'Z' {
			buf[0] += 'a' - 'A'
		}
	}
	return string(buf)
}

// =============================================================================
// Shared Internal Helpers
// =============================================================================

// Return true iff `id` is or transitively contains an uninstantiated type parameter or deferred type-level operator.
@(private = "file")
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

// Resolve guaranteed concrete keys of a deferred mapped constraint like `Extract<keyof T, 'b'>`,
// `Exclude<keyof T, 'a'>`, `Exclude<keyof T, 'b'> | 'c'`, or `keyof (T | U)` by substituting
// `keyof T` with `eval_keyof_type(base_constraint(T))`.
@(private = "file", require_results)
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
			if resolved_check != inst_check && resolved_check != ct.TYPE_NONE {
				if ct.store_kind(&c.store, data.check_type) == .Type_Parameter {
					sm, _ := ct.make_shadow_simple_mapper(&c.store, data.check_type, resolved_check)
					merged := sm
					if data.mapper != ct.MAPPER_ID_NONE {
						merged, _ = ct.merge_mappers(&c.store, sm, data.mapper)
					}
					return _eval_conditional_loop(c, id, data, merged, 0)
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

@(private = "file", require_results)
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

@(private = "file", require_results)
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

@(private = "file", require_results)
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
_is_instantiable_type :: proc(
	c: ^Checker,
	id: ct.Type_Id,
	depth: int = 0,
	visited: ^_Type_Visit_Set = nil,
) -> bool {
	if depth >= 16 || id < ct.TYPE_FIRST_DYNAMIC {
		return false
	}
	local_v: _Type_Visit_Set = ---
	v := visited
	if v == nil {
		local_v.len = 0
		v = &local_v
	}
	if !_type_visit_enter(v, id) {
		return false
	}
	h := ct.store_header(&c.store, id)
	if h == nil {
		return false
	}
	switch h.kind {
	case .Intrinsic, .Literal, .Unique_Symbol:
		return false
	case .Type_Parameter, .Index, .Indexed_Access, .Conditional:
		return true
	case .Mapped:
		return _is_mapped_type_instantiable(c, id, depth + 1, v)
	case .Substitution:
		if sub := ct.store_substitution(&c.store, id); sub != nil {
			return _is_instantiable_type(c, sub.base_type, depth + 1, v)
		}
		return false
	case .String_Mapping:
		if sm := ct.store_string_mapping(&c.store, id); sm != nil {
			return _is_instantiable_type(c, sm.target, depth + 1, v)
		}
		return false
	case .Template_Literal:
		if tpl := ct.store_template_literal(&c.store, id); tpl != nil {
			for t in tpl.types {
				if _is_instantiable_type(c, t, depth + 1, v) {
					return true
				}
			}
		}
		return false
	case .Tuple:
		if tup := ct.store_tuple(&c.store, id); tup != nil {
			for el in tup.elem_types {
				if _is_instantiable_type(c, el, depth + 1, v) {
					return true
				}
			}
		}
		return false
	case .Union:
		if u := ct.store_union(&c.store, id); u != nil {
			for m in u.types {
				if _is_instantiable_type(c, m, depth + 1, v) {
					return true
				}
			}
		}
		return false
	case .Intersection:
		if inter := ct.store_intersection(&c.store, id); inter != nil {
			for m in inter.types {
				if _is_instantiable_type(c, m, depth + 1, v) {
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
				if _is_instantiable_type(c, a, depth + 1, v) {
					return true
				}
			}
			return false
		}
		if .Anonymous in h.object_flags {
			if .Members_Resolved not_in h.object_flags {
				if .Members_Resolving in h.object_flags {
					return false
				}
				ensure_object_members_resolved(c, id)
				obj = ct.store_object(&c.store, id)
				if obj == nil {
					return false
				}
			}
			// Skip call/construct signatures (e.g. `Promise.then`'s callback `(value: T) => TResult1`)
			// because method-level type parameters like `TResult1` are bound by the outer signature,
			// not free instantiable type parameters of the conditional!
			for p in ct.object_props(&c.store, obj) {
				if _is_instantiable_type(c, p.type_id, depth + 1, v) {
					return true
				}
			}
			for ii in ct.object_index_infos(&c.store, obj) {
				if _is_instantiable_type(c, ii.key_type, depth + 1, v) ||
					_is_instantiable_type(c, ii.value_type, depth + 1, v) {
					return true
				}
			}
		}
		return false
	}
	return false
}

@(private = "file", require_results)
_is_mapped_type_instantiable :: proc(
	c: ^Checker,
	id: ct.Type_Id,
	depth: int,
	v: ^_Type_Visit_Set,
) -> bool {
	md := ct.store_mapped(&c.store, id)
	if md == nil {
		return true
	}
	if md.resolved_object != ct.TYPE_NONE {
		return _is_instantiable_type(c, md.resolved_object, depth + 1, v)
	}
	if md.name_type != ct.TYPE_NONE {
		return true
	}
	if idx := ct.store_index_type(&c.store, md.constraint_type); idx != nil {
		tgt := _mapped_resolve_index_target(c, md^, idx.target)
		if ct.store_kind(&c.store, _unwrap_algebra_wrapper(c, tgt)) != .Object {
			return true
		}
		if _is_instantiable_type(c, tgt, depth + 1, v) {
			return true
		}
	} else {
		// Only concrete resolvable property-key constraints (NOT `any`, `unknown`, etc.)
		// are non-instantiable lazy mapped types!
		if _is_instantiable_type(c, md.constraint_type, depth + 1, v) {
			return true
		}
		if _, _, all_concrete := _find_concrete_key_in_constraint(c, md.constraint_type, str.ATOM_NONE); !all_concrete {
			return true
		}
	}
	if md.template_type != ct.TYPE_NONE && could_contain_type_variables(c, md.template_type) {
		return _template_has_free_instantiable(c, md.template_type, md.type_param, md.mapper, depth + 1, v)
	}
	return false
}

@(private = "file", require_results)
_template_has_free_instantiable :: proc(
	c: ^Checker,
	id: ct.Type_Id,
	bound_param: ct.Type_Id,
	mapper: ct.Mapper_Id,
	depth: int,
	v: ^_Type_Visit_Set,
) -> bool {
	if depth >= 16 || id == ct.TYPE_NONE || id == bound_param {
		return false
	}
	h := ct.store_header(&c.store, id)
	if h == nil {
		return false
	}
	#partial switch h.kind {
	case .Intrinsic, .Literal, .Unique_Symbol:
		return false
	case .Type_Parameter:
		if mapper != ct.MAPPER_ID_NONE {
			if mapped, ok := ct.mapper_lookup(&c.store, mapper, id); ok {
				return _is_instantiable_type(c, mapped, depth + 1, v)
			}
		}
		return true
	case .Indexed_Access:
		if ia := ct.store_indexed_access(&c.store, id); ia != nil {
			return _template_has_free_instantiable(c, ia.object_type, bound_param, mapper, depth + 1, v) ||
				_template_has_free_instantiable(c, ia.index_type, bound_param, mapper, depth + 1, v)
		}
		return false
	case .Index:
		if ix := ct.store_index_type(&c.store, id); ix != nil {
			return _template_has_free_instantiable(c, ix.target, bound_param, mapper, depth + 1, v)
		}
		return false
	case .Union:
		if u := ct.store_union(&c.store, id); u != nil {
			for m in u.types {
				if _template_has_free_instantiable(c, m, bound_param, mapper, depth + 1, v) {
					return true
				}
			}
		}
		return false
	case .Intersection:
		if inter := ct.store_intersection(&c.store, id); inter != nil {
			for m in inter.types {
				if _template_has_free_instantiable(c, m, bound_param, mapper, depth + 1, v) {
					return true
				}
			}
		}
		return false
	case .Tuple:
		if tup := ct.store_tuple(&c.store, id); tup != nil {
			for el in tup.elem_types {
				if _template_has_free_instantiable(c, el, bound_param, mapper, depth + 1, v) {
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
				if _template_has_free_instantiable(c, a, bound_param, mapper, depth + 1, v) {
					return true
				}
			}
			return false
		}
		if .Anonymous in h.object_flags {
			for p in ct.object_props(&c.store, obj) {
				if _template_has_free_instantiable(c, p.type_id, bound_param, mapper, depth + 1, v) {
					return true
				}
			}
		}
		return false
	case .Template_Literal:
		if tpl := ct.store_template_literal(&c.store, id); tpl != nil {
			for t in tpl.types {
				if _template_has_free_instantiable(c, t, bound_param, mapper, depth + 1, v) {
					return true
				}
			}
		}
		return false
	case .String_Mapping:
		if sm := ct.store_string_mapping(&c.store, id); sm != nil {
			return _template_has_free_instantiable(c, sm.target, bound_param, mapper, depth + 1, v)
		}
		return false
	case .Substitution:
		if sub := ct.store_substitution(&c.store, id); sub != nil {
			return _template_has_free_instantiable(c, sub.base_type, bound_param, mapper, depth + 1, v)
		}
		return false
	case .Conditional, .Mapped:
		return true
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

@(private = "file", require_results)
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

@(private = "file", require_results)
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
