#+vet explicit-allocators
// Object and array literal type-checking, contextual typing, spread merging, and accessors.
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
// Object & Array Literals (Contextual Typing, Spread, `as const`)
// =============================================================================

@(private = "package", require_results)
_check_object_expr :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Object_Expr,
	contextual: ct.Type_Id,
) -> ct.Type_Id {
	if e == nil {
		return ct.TYPE_EMPTY_OBJECT
	}
	if len(e.properties) == 0 {
		obj_id, _ := ct.make_object_type(&c.store, {.Anonymous, .Object_Literal, .Fresh_Literal, .Members_Resolved, .Base_Types_Resolved})
		reg_id, _ := ct.make_object_type(&c.store, {.Anonymous, .Object_Literal, .Members_Resolved, .Base_Types_Resolved})
		ct.store_object(&c.store, obj_id).regular_type = reg_id
		return obj_id
	}

	// Create both fresh literal object (for excess property checking) and regular counterpart.
	fresh_flags := ct.Object_Flags{.Anonymous, .Object_Literal, .Members_Resolved, .Base_Types_Resolved}
	if !c.in_const_context {
		fresh_flags += {.Fresh_Literal}
	}
	obj_id, err := ct.make_object_type(&c.store, fresh_flags)
	if err != nil {
		return ct.TYPE_ERROR
	}
	reg_id, _ := ct.make_object_type(&c.store, {.Anonymous, .Object_Literal, .Members_Resolved, .Base_Types_Resolved})

	mb_mark := member_builder_push(c)
	defer member_builder_pop(c, mb_mark)
	fresh_diffs: _Fresh_Reg_Diff_Buf
	defer _fresh_reg_diff_destroy(&fresh_diffs)

	effective_ctx := narrow_contextual_object_type(c, file_id, e, contextual)
	if ct.store_kind(&c.store, effective_ctx) == .Union {
		effective_ctx = _refine_contextual_object_union(c, file_id, e, effective_ctx)
	}

	// Apply `ThisType<U>` contextual marker (e.g. `Methods & ThisType<State>`) to `c.cur_this_type`.
	// Compute `obj_method_this` lazily ONLY if the object literal actually contains a method,
	// getter, or direct function property (zero overhead on plain data object literals!).
	ctx_this := _extract_contextual_this_type(c, effective_ctx)
	if ctx_this == ct.TYPE_NONE && effective_ctx != contextual {
		ctx_this = _extract_contextual_this_type(c, contextual)
	}
	obj_method_this := ct.TYPE_NONE
	save_this := c.cur_this_type
	if ctx_this != ct.TYPE_NONE {
		c.cur_this_type = ctx_this
	}
	defer c.cur_this_type = save_this

	has_spread := false
	has_any_spread := false
	spread_acc := ct.TYPE_NONE
	generic_spreads: [dynamic]ct.Type_Id
	defer if generic_spreads.allocator.procedure != nil {
		delete(generic_spreads)
	}
	dyn_str_val_t := ct.TYPE_NONE
	dyn_num_val_t := ct.TYPE_NONE
	dyn_sym_val_t := ct.TYPE_NONE

	// Track own literal keys to detect TS1117 (duplicate property) and TS2783 (spread overwrites property).
	// Fast path: when `c.diags == nil`, skip all duplicate/overwrite tracking.
	// When `e.properties` has no `Spread_Element`, check duplicates directly against
	// `c.member_builder.props[mb_mark.props_base:]` in L1 without populating `own_keys_stack`!
	lit_has_spread := false
	for prop_kind in e.properties {
		if _, is_sp := prop_kind.(^ast.Spread_Element); is_sp {
			lit_has_spread = true
			break
		}
	}
	own_keys_stack: [16]_Obj_Own_Key = ---
	own_keys_len := 0
	own_keys_heap: [dynamic]_Obj_Own_Key
	defer if own_keys_heap.allocator.procedure != nil {
		delete(own_keys_heap)
	}
	own_keys_slice := proc(stack: []_Obj_Own_Key, slen: int, heap: ^[dynamic]_Obj_Own_Key) -> []_Obj_Own_Key {
		if heap.allocator.procedure != nil {
			return heap[:]
		}
		return stack[:slen]
	}

	for prop_kind in e.properties {
		switch pk in prop_kind {
		case ^ast.Object_Property:
			if pk == nil {
				continue
			}
			key_atom, key_ok := _object_lit_property_key_atom(c, file_id, ast.object_property_key(pk), .Computed in pk.flags)
			is_num_key := false
			if key_ok {
				if .Computed not_in pk.flags {
					_, is_num_key = ast.object_property_key(pk).(^ast.Numeric_Literal)
				} else if key_expr, is_kexpr := ast.property_key_as_expr(ast.object_property_key(pk)); is_kexpr && key_expr != nil {
					if _, is_nl := ast.expr_without_parens(key_expr).(^ast.Numeric_Literal); is_nl {
						is_num_key = true
					} else if kt := _get_cached_node_type(c, file_id, ast.expr_id(key_expr)); kt != ct.TYPE_NONE {
						if lit := ct.store_literal(&c.store, kt); lit != nil && lit.kind == .Number {
							is_num_key = true
						}
					}
				}
			}
			dyn_key_t := ct.TYPE_NONE
			sym_key_t := ct.TYPE_NONE
			if !key_ok && (.Computed in pk.flags) {
				if key_expr, is_kexpr := ast.property_key_as_expr(ast.object_property_key(pk)); is_kexpr && key_expr != nil {
					kt := _get_cached_node_type(c, file_id, ast.expr_id(key_expr))
					if kt != ct.TYPE_NONE && ct.store_kind(&c.store, kt) == .Unique_Symbol {
						key_atom = _unique_symbol_key_atom(c, kt)
						key_ok = key_atom != str.ATOM_NONE
						sym_key_t = kt
					} else if kt != ct.TYPE_NONE && ct.store_literal(&c.store, kt) != nil {
						lit := ct.store_literal(&c.store, kt)
						if lit.kind == .String {
							key_atom = lit.str_atom
							key_ok = key_atom != str.ATOM_NONE
						} else if lit.kind == .Number {
							key_atom = intern_str(c, lit.raw_text)
							key_ok = key_atom != str.ATOM_NONE
							is_num_key = true
						} else {
							_check_computed_property_key_type(c, file_id, ast.expr_span(key_expr), kt)
							dyn_key_t = kt
						}
					} else if kt != ct.TYPE_NONE {
						_check_computed_property_key_type(c, file_id, ast.expr_span(key_expr), kt)
						dyn_key_t = kt
					}
				}
			}
			prop_ctx := _get_contextual_property_type(c, effective_ctx, key_atom) if key_ok else (
				_get_contextual_computed_index_type(c, effective_ctx, dyn_key_t) if dyn_key_t != ct.TYPE_NONE else ct.TYPE_NONE
			)
			if prop_ctx == ct.TYPE_NONE && sym_key_t != ct.TYPE_NONE {
				prop_ctx = _get_contextual_computed_index_type(c, effective_ctx, sym_key_t)
			}
			// Do not leak a constraint's element type (e.g. `$ZodCheck<never>[]` from naked `T` or
			// `T["_zod"]["def"]`) onto an empty `[]` literal inside an object literal!
			if prop_ctx != ct.TYPE_NONE && !c.in_const_context && effective_ctx != ct.TYPE_NONE {
				if arr_val, is_arr := ast.expr_without_parens(pk.value).(^ast.Array_Expr); is_arr && arr_val != nil && len(arr_val.elements) == 0 {
					ek := ct.store_kind(&c.store, effective_ctx)
					if ek == .Type_Parameter || ek == .Indexed_Access || ek == .Conditional || ek == .Substitution {
						prop_ctx = ct.TYPE_NONE
					}
				}
			}
			raw_val_t: ct.Type_Id
			if fn_val, is_fn := ast.expr_without_parens(pk.value).(^ast.Function_Node); is_fn && fn_val != nil {
				// Function expressions assigned directly to an object literal property bind `this` to the object.
				if obj_method_this == ct.TYPE_NONE {
					obj_method_this = _resolve_obj_literal_method_this(c, file_id, e, ctx_this, effective_ctx, mb_mark)
				}
				save_prop_this := c.cur_this_type
				c.cur_this_type = obj_method_this
				raw_val_t = _check_function_expr(c, file_id, fn_val, prop_ctx, false, true)
				c.cur_this_type = save_prop_this
				_cache_node_type(c, file_id, ast.expr_id(pk.value), raw_val_t)
			} else {
				raw_val_t = check_expr(c, file_id, pk.value, prop_ctx)
			}
			if !c.opts.strict_null_checks && c.opts.no_implicit_any && !c.in_const_context &&
				prop_ctx == ct.TYPE_NONE && !_is_js_file_id(c, file_id) && c.diags != nil &&
				(raw_val_t == ct.TYPE_NULL || raw_val_t == ct.TYPE_UNDEFINED) {
				emit_diag(c, file_id, pk.span, diag.DIAG_T_IMPLICIT_ANY, "implicit_any_object_prop", "type annotation", "any")
			}
			reg_val_t := raw_val_t
			if c.in_const_context {
				reg_val_t = ct.get_regular_type(&c.store, raw_val_t)
			} else if !_context_prefers_literal(c, prop_ctx) &&
				!(key_ok && _union_contextual_prop_prefers_literal(c, effective_ctx, key_atom)) {
				reg_val_t = _widen_for_mutable_prop(c, raw_val_t)
			} else {
				reg_val_t = ct.get_regular_type(&c.store, raw_val_t)
			}
			if !key_ok {
				if dyn_key_t != ct.TYPE_NONE {
					if !lit_has_spread && _try_add_computed_literal_union_props(c, file_id, pk.id, mb_mark, &fresh_diffs, dyn_key_t, reg_val_t) {
						continue
					}
					_record_dyn_computed_value(c, dyn_key_t, reg_val_t, &dyn_str_val_t, &dyn_num_val_t, &dyn_sym_val_t)
				}
				continue
			}
			if c.diags != nil {
				if lit_has_spread {
					_check_and_record_obj_own_key(c, file_id, pk.span, key_atom, .Value, own_keys_stack[:], &own_keys_len, &own_keys_heap)
				} else {
					_check_obj_own_key_no_spread(c, file_id, pk.span, key_atom, .Value, c.member_builder.props[mb_mark.props_base:])
				}
			}
			// Keep `Fresh_Literal` on nested object literals for `obj_id` so deep
			// excess-property checks (e.g. `const x: Outer = { inner: { a: 1, bad: 2 } }`) fire,
			// while `reg_id` holds the non-fresh regular type for indirect assignments.
			fresh_val_t := reg_val_t
			if raw_h := ct.store_header(&c.store, raw_val_t); raw_h != nil &&
				raw_h.kind == .Object && (.Fresh_Literal in raw_h.object_flags) {
				fresh_val_t = raw_val_t
				// Deep excess property check for nested fresh object literals inside intersections/unions
				// where outer relation may not re-check deep freshness. Pre-check for an actual excess
				// property before calling `is_type_assignable_to` so we never pollute relater cache on
				// normal property-type mismatches (preserving full nested mismatch paths!).
				if prop_ctx != ct.TYPE_NONE && !c.in_const_context && c.diags != nil {
					if _, is_obj_expr := ast.expr_without_parens(pk.value).(^ast.Object_Expr); is_obj_expr {
						if _fresh_obj_has_excess_prop_for_ctx(c, raw_val_t, prop_ctx) &&
							!is_type_assignable_to(c, raw_val_t, prop_ctx) &&
							is_type_assignable_to(c, ct.get_regular_type(&c.store, raw_val_t), prop_ctx) {
							_ = check_type_assignable_to(c, raw_val_t, prop_ctx, file_id, ast.expr_span(pk.value), diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
						}
					}
				}
			}
			pf: ct.Prop_Flags
			if c.in_const_context {
				pf += {.Readonly}
			}
			if is_num_key {
				pf += {.Numeric_Key}
			}
			fresh_pinfo := ct.Prop_Info{
				name    = key_atom,
				type_id = fresh_val_t,
				decl    = binder.Node_Ref{file = file_id, node = pk.id},
				flags   = pf,
			}
			rel_idx := member_builder_add_prop(c, mb_mark, fresh_pinfo)
			if fresh_val_t != reg_val_t || _fresh_reg_diff_nonempty(&fresh_diffs) {
				_fresh_reg_diff_record(&fresh_diffs, rel_idx, reg_val_t, c.heap_alloc)
			}

		case ^ast.Object_Method_Property:
			if pk == nil || pk.value == nil {
				continue
			}
			key_atom, key_ok := _object_lit_property_key_atom(c, file_id, pk.key, .Computed in pk.flags)
			is_num_key := false
			if key_ok {
				if .Computed not_in pk.flags {
					_, is_num_key = pk.key.(^ast.Numeric_Literal)
				} else if key_expr, is_kexpr := ast.property_key_as_expr(pk.key); is_kexpr && key_expr != nil {
					if _, is_nl := ast.expr_without_parens(key_expr).(^ast.Numeric_Literal); is_nl {
						is_num_key = true
					} else if kt := _get_cached_node_type(c, file_id, ast.expr_id(key_expr)); kt != ct.TYPE_NONE {
						if lit := ct.store_literal(&c.store, kt); lit != nil && lit.kind == .Number {
							is_num_key = true
						}
					}
				}
			}
			dyn_key_t := ct.TYPE_NONE
			sym_key_t := ct.TYPE_NONE
			if !key_ok && (.Computed in pk.flags) {
				if key_expr, is_kexpr := ast.property_key_as_expr(pk.key); is_kexpr && key_expr != nil {
					kt := _get_cached_node_type(c, file_id, ast.expr_id(key_expr))
					if kt != ct.TYPE_NONE && ct.store_kind(&c.store, kt) == .Unique_Symbol {
						key_atom = _unique_symbol_key_atom(c, kt)
						key_ok = key_atom != str.ATOM_NONE
						sym_key_t = kt
					} else if kt != ct.TYPE_NONE && ct.store_literal(&c.store, kt) != nil {
						lit := ct.store_literal(&c.store, kt)
						if lit.kind == .String {
							key_atom = lit.str_atom
							key_ok = key_atom != str.ATOM_NONE
						} else if lit.kind == .Number {
							key_atom = intern_str(c, lit.raw_text)
							key_ok = key_atom != str.ATOM_NONE
							is_num_key = true
						} else {
							_check_computed_property_key_type(c, file_id, ast.expr_span(key_expr), kt)
							dyn_key_t = kt
						}
					} else if kt != ct.TYPE_NONE {
						_check_computed_property_key_type(c, file_id, ast.expr_span(key_expr), kt)
						dyn_key_t = kt
					}
				}
			}
			prop_ctx := _get_contextual_property_type(c, effective_ctx, key_atom) if key_ok else (
				_get_contextual_computed_index_type(c, effective_ctx, dyn_key_t) if dyn_key_t != ct.TYPE_NONE else ct.TYPE_NONE
			)
			if prop_ctx == ct.TYPE_NONE && sym_key_t != ct.TYPE_NONE {
				prop_ctx = _get_contextual_computed_index_type(c, effective_ctx, sym_key_t)
			}

			// Object literal methods/getters/setters bind `this` to `obj_method_this`.
			if obj_method_this == ct.TYPE_NONE {
				obj_method_this = _resolve_obj_literal_method_this(c, file_id, e, ctx_this, effective_ctx, mb_mark)
			}
			save_meth_this := c.cur_this_type
			c.cur_this_type = obj_method_this

			if pk.kind == .Get {
				explicit_ret := get_type_from_type_annotation(c, file_id, pk.value.return_type)
				is_concrete_getter := pk.value.body != nil && !_expr_is_declaration_file(c, file_id)
				get_ctx := prop_ctx
				if get_ctx == ct.TYPE_NONE && explicit_ret == ct.TYPE_NONE && key_ok {
					get_ctx = _find_sibling_setter_param_type(c, file_id, e, key_atom)
				}
				ret_t := explicit_ret
				if ret_t == ct.TYPE_NONE {
					if get_ctx != ct.TYPE_NONE && pk.value.body != nil {
						getter_ctx_sig, _ := ct.store_add_signature(&c.store, ct.Signature{return_type = get_ctx})
						getter_sig_id := _build_and_check_fn_like(
							c, file_id, pk.value.id, nil, pk.value.this_param, pk.value.params,
							nil, pk.value.body, nil, false, false, true, false, getter_ctx_sig, true,
						)
						if gsig := ct.store_signature(&c.store, getter_sig_id); gsig != nil {
							ret_t = gsig.return_type
						}
						// TS2378: A 'get' accessor must return a value.
						if is_concrete_getter {
							_check_missing_return(c, file_id, pk.value.span, pk.value.body.statements, ct.TYPE_NONE, false, false, true)
						}
					} else {
						ret_t = _infer_function_body_return_type(c, file_id, pk.value.body, false, false)
						_check_function_body(c, file_id, pk.value, ret_t, is_getter = is_concrete_getter)
					}
				} else {
					_check_function_body(c, file_id, pk.value, ret_t, is_getter = is_concrete_getter)
				}
				c.cur_this_type = save_meth_this
				if key_ok {
					if c.diags != nil {
						if lit_has_spread {
							_check_and_record_obj_own_key(c, file_id, pk.span, key_atom, .Getter, own_keys_stack[:], &own_keys_len, &own_keys_heap)
						} else {
							_check_obj_own_key_no_spread(c, file_id, pk.span, key_atom, .Getter, c.member_builder.props[mb_mark.props_base:])
						}
					}
					existing := c.member_builder.props[mb_mark.props_base:]
					merged_setter := false
					for &ep in existing {
						if ep.name == key_atom && (.Set_Accessor in ep.flags) && (.Get_Accessor not_in ep.flags) {
							ep.type_id = ret_t
							ep.flags += {.Get_Accessor}
							ep.flags -= {.Readonly}
							merged_setter = true
							break
						}
					}
					if !merged_setter {
						gflags := ct.Prop_Flags{.Get_Accessor, .Readonly}
						if is_num_key {
							gflags += {.Numeric_Key}
						}
						pinfo := ct.Prop_Info{
							name    = key_atom,
							type_id = ret_t,
							decl    = binder.Node_Ref{file = file_id, node = pk.id},
							flags   = gflags,
						}
						rel_idx := member_builder_add_prop(c, mb_mark, pinfo)
						if _fresh_reg_diff_nonempty(&fresh_diffs) {
							_fresh_reg_diff_record(&fresh_diffs, rel_idx, ret_t, c.heap_alloc)
						}
					}
				} else if dyn_key_t != ct.TYPE_NONE {
					_record_dyn_computed_value(c, dyn_key_t, ret_t, &dyn_str_val_t, &dyn_num_val_t, &dyn_sym_val_t)
				}
				continue
			}

			if pk.kind == .Set {
				// Find matching prior getter (if any) to contextually type the setter parameter!
				getter_t := ct.TYPE_NONE
				existing_idx := -1
				if key_ok {
					existing := c.member_builder.props[mb_mark.props_base:]
					for &ep, ei in existing {
						if ep.name == key_atom && (.Get_Accessor in ep.flags) && (.Set_Accessor not_in ep.flags) {
							getter_t = ep.type_id
							existing_idx = ei
							break
						}
					}
					if getter_t == ct.TYPE_NONE && prop_ctx == ct.TYPE_NONE {
						getter_t = _find_sibling_getter_return_type(c, file_id, e, key_atom)
					}
				}
				set_ctx := prop_ctx if prop_ctx != ct.TYPE_NONE else getter_t
				set_t := ct.TYPE_ANY
				if pk.value.params != nil && len(pk.value.params.items) > 0 {
					p0 := &pk.value.params.items[0]
					ann_t := get_type_from_type_annotation(c, file_id, p0.type_annotation)
					if ann_t != ct.TYPE_NONE {
						set_t = ann_t
					} else if set_ctx != ct.TYPE_NONE {
						set_t = set_ctx
					} else if c.opts.no_implicit_any {
						emit_diag(c, file_id, p0.span, diag.DIAG_T_IMPLICIT_ANY, "implicit_any_param", "type annotation", "any")
					}
					sym_id := _node_symbol(c, file_id, p0.id)
					if sym_id != binder.SYMBOL_ID_NONE && int(sym_id) < len(c.symbol_types) {
						c.symbol_types[sym_id] = set_t
					} else {
						_bind_pattern_types(c, file_id, p0.pattern, set_t, false, false)
					}
					_cache_node_type(c, file_id, p0.id, set_t)
				}
				_check_function_body(c, file_id, pk.value, ct.TYPE_VOID)
				if pk.value.body != nil {
					_check_setter_no_return_value(c, file_id, pk.value.body.statements)
				}
				c.cur_this_type = save_meth_this
				if key_ok {
					if c.diags != nil {
						if lit_has_spread {
							_check_and_record_obj_own_key(c, file_id, pk.span, key_atom, .Setter, own_keys_stack[:], &own_keys_len, &own_keys_heap)
						} else {
							_check_obj_own_key_no_spread(c, file_id, pk.span, key_atom, .Setter, c.member_builder.props[mb_mark.props_base:])
						}
					}
					if existing_idx >= 0 {
						ep := &c.member_builder.props[mb_mark.props_base + existing_idx]
						ep.flags += {.Set_Accessor}
						ep.flags -= {.Readonly}
						if set_t != ep.type_id {
							ep.write_type_id = set_t
						}
					} else {
						sflags := ct.Prop_Flags{.Set_Accessor}
						if is_num_key {
							sflags += {.Numeric_Key}
						}
						pinfo := ct.Prop_Info{
							name          = key_atom,
							type_id       = set_t,
							write_type_id = set_t,
							decl          = binder.Node_Ref{file = file_id, node = pk.id},
							flags         = sflags,
						}
						rel_idx := member_builder_add_prop(c, mb_mark, pinfo)
						if _fresh_reg_diff_nonempty(&fresh_diffs) {
							_fresh_reg_diff_record(&fresh_diffs, rel_idx, set_t, c.heap_alloc)
						}
					}
				} else if dyn_key_t != ct.TYPE_NONE {
					_record_dyn_computed_value(c, dyn_key_t, set_t, &dyn_str_val_t, &dyn_num_val_t, &dyn_sym_val_t)
				}
				continue
			}

			fn_t := _check_function_expr(c, file_id, pk.value, prop_ctx, true, true)
			c.cur_this_type = save_meth_this
			if key_ok {
				if c.diags != nil {
					if lit_has_spread {
						_check_and_record_obj_own_key(c, file_id, pk.span, key_atom, .Value, own_keys_stack[:], &own_keys_len, &own_keys_heap)
					} else {
						_check_obj_own_key_no_spread(c, file_id, pk.span, key_atom, .Value, c.member_builder.props[mb_mark.props_base:])
					}
				}
				pf := ct.Prop_Flags{.Method}
				if c.in_const_context {
					pf += {.Readonly}
				}
				if is_num_key {
					pf += {.Numeric_Key}
				}
				pinfo := ct.Prop_Info{
					name    = key_atom,
					type_id = fn_t,
					decl    = binder.Node_Ref{file = file_id, node = pk.id},
					flags   = pf,
				}
				rel_idx := member_builder_add_prop(c, mb_mark, pinfo)
				if _fresh_reg_diff_nonempty(&fresh_diffs) {
					_fresh_reg_diff_record(&fresh_diffs, rel_idx, fn_t, c.heap_alloc)
				}
			} else if dyn_key_t != ct.TYPE_NONE {
				_record_dyn_computed_value(c, dyn_key_t, fn_t, &dyn_str_val_t, &dyn_num_val_t, &dyn_sym_val_t)
			}

		case ^ast.Spread_Element:
			if pk == nil {
				continue
			}
			has_spread = true
			spread_ctx := ct.TYPE_NONE
			if effective_ctx != ct.TYPE_NONE {
				#partial switch _ in ast.expr_without_parens(pk.argument) {
				case ^ast.Object_Expr, ^ast.Conditional_Expr, ^ast.Logical_Expr:
					spread_ctx = effective_ctx
				}
			}
			spread_t := check_expr(c, file_id, pk.argument, spread_ctx)
			if !_is_valid_spread_type(c, spread_t) {
				emit_diag(c, file_id, pk.span, diag.DIAG_T_SPREAD_TYPE, "spread_must_be_object", "object", type_string(c, spread_t))
				continue
			}
			if spread_t == ct.TYPE_ANY {
				has_any_spread = true
				continue
			}
			// TS2783: Under `strictNullChecks`, detect own literal properties declared BEFORE this spread
			// that are unconditionally overwritten by it.
			if c.diags != nil && c.opts.strict_null_checks {
				cur_own := own_keys_slice(own_keys_stack[:], own_keys_len, &own_keys_heap)
				if len(cur_own) > 0 {
					_check_spread_overwrites_own_props(c, file_id, cur_own, spread_t)
				}
			}
			if ct.store_kind(&c.store, spread_t) == .Mapped {
				if resolved := resolve_mapped_type(c, spread_t); resolved != ct.TYPE_NONE && resolved != spread_t {
					spread_t = resolved
				}
			}
			if ct.store_kind(&c.store, spread_t) == .Union {
				collapsed_t, collapsed_opt, can_collapse := _try_collapse_nullable_union_spread(c, spread_t)
				if can_collapse {
					if collapsed_t != ct.TYPE_NONE {
						if collapsed_opt {
							_merge_optional_spread_props(c, mb_mark, &fresh_diffs, collapsed_t)
						} else {
							_merge_spread_props(c, mb_mark, &fresh_diffs, collapsed_t, &generic_spreads)
						}
					}
					continue
				}
				// Multi-member union spread (`{ ...aOrB }`): flush accumulated chunk and left-fold!
				chunk := _flush_object_spread_chunk(c, mb_mark, &fresh_diffs, &generic_spreads)
				if chunk != ct.TYPE_NONE {
					spread_acc = _spread_combine_types(c, spread_acc, chunk, 0)
				}
				spread_acc = _spread_combine_types(c, spread_acc, spread_t, 0)
				continue
			}
			_merge_spread_props(c, mb_mark, &fresh_diffs, spread_t, &generic_spreads)
		}
	}

	if has_any_spread {
		return ct.TYPE_ANY
	}
	if spread_acc != ct.TYPE_NONE {
		tail := _flush_object_spread_chunk(c, mb_mark, &fresh_diffs, &generic_spreads)
		if tail != ct.TYPE_NONE {
			spread_acc = _spread_combine_types(c, spread_acc, tail, 0)
		}
		return spread_acc
	}

	if dyn_num_val_t != ct.TYPE_NONE {
		// Match TypeScript `getObjectLiteralIndexInfo(..., numberType)`:
		// include all numerically-named properties of the object literal in the numeric index signature.
		for ep in c.member_builder.props[mb_mark.props_base:] {
			if _expr_is_numeric_prop_name(atom_str(c, ep.name)) {
				dyn_num_val_t, _ = ct.make_union2(&c.store, dyn_num_val_t, ct.get_regular_type(&c.store, ep.type_id))
			}
		}
		member_builder_add_index_info(c, mb_mark, ct.Index_Info{
			key_type    = ct.TYPE_NUMBER,
			value_type  = dyn_num_val_t,
			is_readonly = c.in_const_context,
		}, true)
	}
	if dyn_str_val_t != ct.TYPE_NONE {
		// Match TypeScript `getObjectLiteralIndexInfo(..., stringType)`:
		// include all own properties and numeric computed values in the string index signature.
		if dyn_num_val_t != ct.TYPE_NONE {
			dyn_str_val_t, _ = ct.make_union2(&c.store, dyn_str_val_t, dyn_num_val_t)
		}
		for ep in c.member_builder.props[mb_mark.props_base:] {
			dyn_str_val_t, _ = ct.make_union2(&c.store, dyn_str_val_t, ct.get_regular_type(&c.store, ep.type_id))
		}
		member_builder_add_index_info(c, mb_mark, ct.Index_Info{
			key_type    = ct.TYPE_STRING,
			value_type  = dyn_str_val_t,
			is_readonly = c.in_const_context,
		}, true)
	}
	if dyn_sym_val_t != ct.TYPE_NONE {
		member_builder_add_index_info(c, mb_mark, ct.Index_Info{
			key_type    = ct.TYPE_ES_SYMBOL,
			value_type  = dyn_sym_val_t,
			is_readonly = c.in_const_context,
		}, true)
	}

	member_builder_freeze(c, obj_id, mb_mark)
	_fresh_reg_diff_apply(c, mb_mark, &fresh_diffs)
	member_builder_freeze(c, reg_id, mb_mark)

	if has_spread {
		ct.store_header(&c.store, obj_id).object_flags += {.Contains_Spread}
		ct.store_header(&c.store, obj_id).object_flags -= {.Fresh_Literal}
		// TS2353: Explicitly written own literal properties in an object literal with spread
		// (`{ a: 1, ...x, z: 3 }`) still undergo excess-property checking against the contextual target,
		// EXCEPT inside type assertions (`{ ...ctx, k: v } as T`) or when `obj_id` doesn't even match
		// the target structurally (e.g. speculative 1st overload `KyselyConfig` in an overloaded call!).
		if !c.in_const_context && c.diags != nil && effective_ctx != ct.TYPE_NONE && !has_any_spread &&
			!_expr_in_type_assertion(c, file_id, e.id) &&
			!_expr_in_overloaded_call_arg(c, file_id, e.id) {
			cur_own := own_keys_slice(own_keys_stack[:], own_keys_len, &own_keys_heap)
			if len(cur_own) > 0 && _target_allows_own_spread_excess_check(c, effective_ctx) {
				// Pre-check whether any own key is actually excess BEFORE calling `is_type_assignable_to`
				// so normal property-type mismatches never pollute the relater cache (preserving mismatch paths).
				has_excess_own := false
				for ok_entry in cur_own {
					if _get_contextual_property_type(c, effective_ctx, ok_entry.name) == ct.TYPE_NONE {
						has_excess_own = true
						break
					}
				}
				if has_excess_own && is_type_assignable_to(c, obj_id, effective_ctx) {
					for ok_entry in cur_own {
						if _get_contextual_property_type(c, effective_ctx, ok_entry.name) == ct.TYPE_NONE {
							emit_diag(
								c,
								file_id,
								ok_entry.span,
								diag.DIAG_T_EXCESS_PROPERTY,
								"excess_property",
								type_string(c, effective_ctx),
								prop_display_name(c, ok_entry.name),
							)
						}
					}
				}
			}
		}
	}
	ct.store_object(&c.store, obj_id).regular_type = reg_id
	if len(generic_spreads) > 0 {
		if obj_data := ct.store_object(&c.store, obj_id); obj_data != nil && (len(ct.object_props(&c.store, obj_data)) > 0 || len(ct.object_index_infos(&c.store, obj_data)) > 0) {
			_, _ = append(&generic_spreads, obj_id)
		}
		inter, _ := ct.make_intersection(&c.store, generic_spreads[:])
		return inter
	}
	return obj_id
}

@(private = "file", require_results)
_resolve_obj_literal_method_this :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Object_Expr,
	ctx_this, effective_ctx: ct.Type_Id,
	mb_mark: Member_Builder_Mark,
) -> ct.Type_Id {
	if ctx_this != ct.TYPE_NONE {
		return ctx_this
	}
	// Preserve an enclosing object literal's `ThisType<T>` marker on nested object literals
	// (e.g. `defineProps(p1, { bar: { get() { return this.x; } } })` where outer has `ThisType<Point>`).
	if c.cur_this_type != ct.TYPE_NONE && _is_inherited_contextual_this_type(c, file_id, e) {
		return c.cur_this_type
	}
	if effective_ctx != ct.TYPE_NONE {
		ek := ct.store_kind(&c.store, effective_ctx)
		if ek != .Type_Parameter && ek != .Substitution {
			if effective_ctx == ct.TYPE_UNKNOWN {
				return ct.TYPE_EMPTY_OBJECT
			}
			nn, _ := ct.get_non_nullable_type(&c.store, effective_ctx)
			if nn != ct.TYPE_NONE && nn != ct.TYPE_NEVER {
				return nn
			}
		}
	}
	// Under `noImplicitThis: false`, uncontextually typed object literal methods/accessors type `this` as `any`.
	if !c.opts.no_implicit_this {
		return ct.TYPE_ANY
	}
	// For uncontextually typed object literals without spreads or dynamic computed keys,
	// synthesize a self `this` type with all statically-known keys so `this.nonExistent` emits TS2339!
	if e != nil && len(e.properties) > 0 {
		for prop_kind in e.properties {
			switch pk in prop_kind {
			case ^ast.Spread_Element:
				return ct.TYPE_ANY
			case ^ast.Object_Property:
				if pk != nil && (.Computed in pk.flags) {
					return ct.TYPE_ANY
				}
			case ^ast.Object_Method_Property:
				if pk != nil && (.Computed in pk.flags) {
					return ct.TYPE_ANY
				}
			}
		}
		self_id, err := ct.make_object_type(&c.store, {.Anonymous, .Object_Literal, .Members_Resolved, .Base_Types_Resolved})
		if err != nil {
			return ct.TYPE_ANY
		}
		self_mark := member_builder_push(c)
		defer member_builder_pop(c, self_mark)
		for prop_kind in e.properties {
			key_atom := str.ATOM_NONE
			key_ok := false
			switch pk in prop_kind {
			case ^ast.Object_Property:
				if pk != nil {
					key_atom, key_ok = _object_lit_property_key_atom(c, file_id, ast.object_property_key(pk), false)
				}
			case ^ast.Object_Method_Property:
				if pk != nil {
					key_atom, key_ok = _object_lit_property_key_atom(c, file_id, pk.key, false)
				}
			case ^ast.Spread_Element:
				continue
			}
			if !key_ok || key_atom == str.ATOM_NONE {
				continue
			}
			prop_t := ct.TYPE_ANY
			for idx := mb_mark.props_base; idx < self_mark.props_base; idx += 1 {
				ap := c.member_builder.props[idx]
				if ap.name == key_atom {
					prop_t = ap.type_id
					break
				}
			}
			_ = member_builder_add_prop(c, self_mark, ct.Prop_Info{
				name    = key_atom,
				type_id = prop_t,
			})
		}
		member_builder_freeze(c, self_id, self_mark)
		return self_id
	}
	return ct.TYPE_ANY
}

@(private = "package")
_Fresh_Reg_Diff :: struct {
	rel_idx:  int,
	reg_type: ct.Type_Id,
}

@(private = "package")
_Fresh_Reg_Diff_Buf :: struct {
	inline_buf: [dynamic; 8]_Fresh_Reg_Diff,
	heap_buf:   [dynamic]_Fresh_Reg_Diff,
	on_heap:    bool,
}

@(private = "package", require_results)
_fresh_reg_diff_nonempty :: #force_inline proc "contextless" (b: ^_Fresh_Reg_Diff_Buf) -> bool {
	return len(b.heap_buf) > 0 if b.on_heap else len(b.inline_buf) > 0
}

@(private = "package")
_fresh_reg_diff_record :: proc(b: ^_Fresh_Reg_Diff_Buf, rel_idx: int, reg_type: ct.Type_Id, alloc: mem.Allocator) {
	item := _Fresh_Reg_Diff{rel_idx = rel_idx, reg_type = reg_type}
	if !b.on_heap {
		if len(b.inline_buf) < cap(b.inline_buf) {
			append(&b.inline_buf, item)
			return
		}
		hb, err := make([dynamic]_Fresh_Reg_Diff, len(b.inline_buf), 16, alloc)
		if err != nil {
			return
		}
		copy(hb[:], b.inline_buf[:])
		b.heap_buf = hb
		b.on_heap = true
	}
	_, _ = append(&b.heap_buf, item)
}

@(private = "package")
_fresh_reg_diff_apply :: proc "contextless" (c: ^Checker, mark: Member_Builder_Mark, b: ^_Fresh_Reg_Diff_Buf) {
	diffs := b.heap_buf[:] if b.on_heap else b.inline_buf[:]
	if len(diffs) == 0 {
		return
	}
	props := c.member_builder.props[mark.props_base:]
	for d in diffs {
		if d.rel_idx >= 0 && d.rel_idx < len(props) {
			props[d.rel_idx].type_id = d.reg_type
		}
	}
}

@(private = "package")
_fresh_reg_diff_destroy :: proc(b: ^_Fresh_Reg_Diff_Buf) {
	if b.on_heap {
		delete(b.heap_buf)
	}
	b^ = {}
}

@(private = "package", require_results)
_strip_undefined_type :: proc(c: ^Checker, id: ct.Type_Id) -> ct.Type_Id {
	if !c.opts.strict_null_checks || id == ct.TYPE_NONE {
		return id
	}
	if id == ct.TYPE_UNDEFINED {
		return ct.TYPE_NEVER
	}
	if ct.store_kind(&c.store, id) != .Union {
		return id
	}
	u := ct.store_union(&c.store, id)
	if u == nil || len(u.types) == 0 {
		return id
	}
	has_undef := false
	for m in u.types {
		if m == ct.TYPE_UNDEFINED {
			has_undef = true
			break
		}
	}
	if !has_undef {
		return id
	}
	rem_stack: [16]ct.Type_Id = ---
	rem_buf, rem_heap := _stack_or_heap_alloc(ct.Type_Id, rem_stack[:], len(u.types), c.heap_alloc)
	defer if rem_heap {
		delete(rem_buf, c.heap_alloc)
	}
	rem_n := 0
	for m in u.types {
		if m == ct.TYPE_UNDEFINED {
			continue
		}
		rem_buf[rem_n] = m
		rem_n += 1
	}
	if rem_n == 0 {
		return ct.TYPE_UNDEFINED
	}
	if rem_n == 1 {
		return rem_buf[0]
	}
	res, _ := ct.make_union(&c.store, rem_buf[:rem_n])
	return res
}

@(private = "file")
_merge_single_spread_prop :: proc(
	c: ^Checker,
	mark: Member_Builder_Mark,
	fresh_diffs: ^_Fresh_Reg_Diff_Buf,
	np_in: ct.Prop_Info,
) {
	np := np_in
	// Spreading creates mutable own data properties (getters become data properties, readonly is removed).
	if (.Get_Accessor in np.flags) || (.Set_Accessor in np.flags) {
		np.write_type_id = ct.TYPE_NONE
	}
	np.flags -= {.Get_Accessor, .Set_Accessor, .Readonly}
	if c.in_const_context {
		np.flags += {.Readonly}
	}
	// TS object spread: spreading an `.Optional` property over an existing property merges
	// types (`prev | stripUndefined(np)`) and preserves requiredness if `prev` was required!
	if .Optional in np.flags {
		existing_slice := c.member_builder.props[mark.props_base:]
		for &ep, rel_idx in existing_slice {
			if ep.name == np.name {
				add_t := _strip_undefined_type(c, np.type_id) if (.Optional not_in ep.flags) else np.type_id
				combined_t, _ := ct.make_union2(&c.store, ep.type_id, add_t)
				ep.type_id = combined_t
				if fresh_diffs != nil && _fresh_reg_diff_nonempty(fresh_diffs) {
					_fresh_reg_diff_record(fresh_diffs, rel_idx, combined_t, c.heap_alloc)
				}
				return
			}
		}
	}
	rel_idx := member_builder_add_prop(c, mark, np)
	if fresh_diffs != nil && _fresh_reg_diff_nonempty(fresh_diffs) {
		_fresh_reg_diff_record(fresh_diffs, rel_idx, np.type_id, c.heap_alloc)
	}
}

@(private = "package")
_merge_spread_props :: proc(
	c: ^Checker,
	mark: Member_Builder_Mark,
	fresh_diffs: ^_Fresh_Reg_Diff_Buf,
	spread_t: ct.Type_Id,
	generic_spreads: ^[dynamic]ct.Type_Id = nil,
) {
	sk := ct.store_kind(&c.store, spread_t)
	if sk == .Object {
		ensure_object_members_resolved(c, spread_t)
		sobj := ct.store_object(&c.store, spread_t)
		if sobj == nil {
			return
		}
		props_stack: [16]ct.Prop_Info = ---
		props_snap, props_heap := _stack_or_heap_copy(ct.object_props(&c.store, sobj), props_stack[:], c.heap_alloc)
		defer if props_heap {
			delete(props_snap, c.heap_alloc)
		}
		idx_stack: [4]ct.Index_Info = ---
		idx_snap, idx_heap := _stack_or_heap_copy(ct.object_index_infos(&c.store, sobj), idx_stack[:], c.heap_alloc)
		defer if idx_heap {
			delete(idx_snap, c.heap_alloc)
		}
		is_class_inst := (.Is_Class_Instance in ct.store_object_flags(&c.store, spread_t))
		for p in props_snap {
			if (.Private in p.flags) || (.Protected in p.flags) {
				continue
			}
			if is_class_inst && (.Method in p.flags) {
				continue
			}
			_merge_single_spread_prop(c, mark, fresh_diffs, p)
		}
		for ii in idx_snap {
			ni := ii
			if c.in_const_context {
				ni.is_readonly = true
			}
			member_builder_add_index_info(c, mark, ni, true)
		}
		return
	}
	if sk == .Intersection {
		_merge_intersection_spread_props(c, mark, fresh_diffs, spread_t, false, generic_spreads)
		return
	}
	if sk == .Mapped {
		// Concrete-key mapped types (e.g. `Record<string, string>`, `Omit<T, K>` with concrete keys):
		// `resolve_mapped_type` defers instantiable constraints in O(1) while materializing concrete keys
		// even when property value types contain type variables!
		if resolved := resolve_mapped_type(c, spread_t); resolved != ct.TYPE_NONE && resolved != spread_t {
			_merge_spread_props(c, mark, fresh_diffs, resolved, generic_spreads)
			return
		}
	}
	if generic_spreads != nil && (sk == .Type_Parameter || sk == .Substitution || sk == .Indexed_Access || sk == .Conditional || sk == .Mapped) {
		if generic_spreads.allocator.procedure == nil {
			generic_spreads^, _ = make([dynamic]ct.Type_Id, 0, 2, c.heap_alloc)
		}
		_, _ = append(generic_spreads, spread_t)
	}
}

@(private = "file", require_results)
_is_empty_spread_member :: proc(c: ^Checker, id: ct.Type_Id) -> bool {
	f := ct.store_flags(&c.store, id)
	if (f & (ct.TYPE_FLAGS_NULLABLE | ct.TYPE_FLAGS_BOOLEAN_LIKE | ct.TYPE_FLAGS_NUMBER_LIKE | ct.TYPE_FLAGS_STRING_LIKE | ct.TYPE_FLAGS_BIGINT_LIKE | ct.Type_Flags{.Void, .Never, .Non_Primitive})) != {} {
		return true
	}
	if ct.store_kind(&c.store, id) == .Object {
		ensure_object_members_resolved(c, id)
		if obj := ct.store_object(&c.store, id); obj != nil {
			return len(ct.object_props(&c.store, obj)) == 0 && len(ct.object_index_infos(&c.store, obj)) == 0
		}
	}
	return false
}

// Collapse `{ ...(cond && { a: 1 }) }` (`false | { a: 1 }`) or `{ ...maybeObj }` (`Obj | undefined | null | {}`)
// into a single optional spread without creating a union blowup (`tsgo` `tryMergeUnionOfObjectTypeAndEmptyObject`).
@(private = "package", require_results)
_try_collapse_nullable_union_spread :: proc(
	c: ^Checker,
	union_t: ct.Type_Id,
) -> (target: ct.Type_Id, make_optional: bool, ok: bool) {
	u := ct.store_union(&c.store, union_t)
	if u == nil || len(u.types) == 0 {
		return ct.TYPE_NONE, false, true
	}
	m_stack: [16]ct.Type_Id = ---
	members, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
	defer if m_heap {
		delete(members, c.heap_alloc)
	}
	non_empty := ct.TYPE_NONE
	saw_empty := false
	for m in members {
		if _is_empty_spread_member(c, m) {
			saw_empty = true
			continue
		}
		if non_empty != ct.TYPE_NONE {
			return ct.TYPE_NONE, false, false
		}
		mk := ct.store_kind(&c.store, m)
		if mk == .Mapped {
			if resolved := resolve_mapped_type(c, m); resolved != ct.TYPE_NONE && resolved != m {
				rk := ct.store_kind(&c.store, resolved)
				if rk == .Object || rk == .Intersection {
					non_empty = resolved
					continue
				}
			}
		}
		if mk != .Object && mk != .Intersection {
			return ct.TYPE_NONE, false, false
		}
		non_empty = m
	}
	return non_empty, saw_empty, true
}

@(private = "package")
_merge_optional_spread_props :: proc(
	c: ^Checker,
	mark: Member_Builder_Mark,
	fresh_diffs: ^_Fresh_Reg_Diff_Buf,
	spread_t: ct.Type_Id,
) {
	sk := ct.store_kind(&c.store, spread_t)
	if sk == .Object {
		ensure_object_members_resolved(c, spread_t)
		sobj := ct.store_object(&c.store, spread_t)
		if sobj == nil {
			return
		}
		props_stack: [16]ct.Prop_Info = ---
		props_snap, props_heap := _stack_or_heap_copy(ct.object_props(&c.store, sobj), props_stack[:], c.heap_alloc)
		defer if props_heap {
			delete(props_snap, c.heap_alloc)
		}
		idx_stack: [4]ct.Index_Info = ---
		idx_snap, idx_heap := _stack_or_heap_copy(ct.object_index_infos(&c.store, sobj), idx_stack[:], c.heap_alloc)
		defer if idx_heap {
			delete(idx_snap, c.heap_alloc)
		}
		is_class_inst := (.Is_Class_Instance in ct.store_object_flags(&c.store, spread_t))
		for p in props_snap {
			if (.Private in p.flags) || (.Protected in p.flags) {
				continue
			}
			if is_class_inst && (.Method in p.flags) {
				continue
			}
			np := p
			np.flags += {.Optional}
			_merge_single_spread_prop(c, mark, fresh_diffs, np)
		}
		for ii in idx_snap {
			ni := ii
			if c.in_const_context {
				ni.is_readonly = true
			}
			member_builder_add_index_info(c, mark, ni, true)
		}
		return
	}
	if sk == .Intersection {
		_merge_intersection_spread_props(c, mark, fresh_diffs, spread_t, true, nil)
		return
	}
	if sk == .Mapped {
		if resolved := resolve_mapped_type(c, spread_t); resolved != ct.TYPE_NONE && resolved != spread_t {
			_merge_optional_spread_props(c, mark, fresh_diffs, resolved)
		}
	}
}

@(private = "file")
_collect_intersection_spread_members :: proc(
	c: ^Checker,
	spread_t: ct.Type_Id,
	props: ^[dynamic]ct.Prop_Info,
	indexes: ^[dynamic]ct.Index_Info,
	generic_spreads: ^[dynamic]ct.Type_Id,
	depth: int = 0,
) {
	if depth >= 6 || spread_t == ct.TYPE_NONE {
		return
	}
	sk := ct.store_kind(&c.store, spread_t)
	if sk == .Object {
		ensure_object_members_resolved(c, spread_t)
		sobj := ct.store_object(&c.store, spread_t)
		if sobj == nil {
			return
		}
		props_stack: [16]ct.Prop_Info = ---
		props_snap, props_heap := _stack_or_heap_copy(ct.object_props(&c.store, sobj), props_stack[:], c.heap_alloc)
		defer if props_heap {
			delete(props_snap, c.heap_alloc)
		}
		idx_stack: [4]ct.Index_Info = ---
		idx_snap, idx_heap := _stack_or_heap_copy(ct.object_index_infos(&c.store, sobj), idx_stack[:], c.heap_alloc)
		defer if idx_heap {
			delete(idx_snap, c.heap_alloc)
		}
		is_class_inst := (.Is_Class_Instance in ct.store_object_flags(&c.store, spread_t))
		for p in props_snap {
			if (.Private in p.flags) || (.Protected in p.flags) {
				continue
			}
			if is_class_inst && (.Method in p.flags) {
				continue
			}
			found_idx := -1
			for ep, idx in props^ {
				if ep.name == p.name {
					found_idx = idx
					break
				}
			}
			if found_idx >= 0 {
				ep := &props[found_idx]
				ep_opt := .Optional in ep.flags
				p_opt := .Optional in p.flags
				t1 := ep.type_id
				t2 := p.type_id
				if ep_opt && !p_opt {
					ep.flags -= {.Optional}
					t1 = _strip_undefined_type(c, t1)
				} else if !ep_opt && p_opt {
					t2 = _strip_undefined_type(c, t2)
				}
				inter_t, _ := ct.make_intersection2(&c.store, t1, t2)
				ep.type_id = inter_t
			} else {
				_, _ = append(props, p)
			}
		}
		for ii in idx_snap {
			_, _ = append(indexes, ii)
		}
		return
	}
	if sk == .Intersection {
		inter := ct.store_intersection(&c.store, spread_t)
		if inter == nil {
			return
		}
		m_stack: [16]ct.Type_Id = ---
		members, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
		defer if m_heap {
			delete(members, c.heap_alloc)
		}
		for m in members {
			_collect_intersection_spread_members(c, m, props, indexes, generic_spreads, depth + 1)
		}
		return
	}
	if sk == .Mapped {
		if resolved := resolve_mapped_type(c, spread_t); resolved != ct.TYPE_NONE && resolved != spread_t {
			_collect_intersection_spread_members(c, resolved, props, indexes, generic_spreads, depth + 1)
			return
		}
	}
	if generic_spreads != nil && (sk == .Type_Parameter || sk == .Substitution || sk == .Indexed_Access || sk == .Conditional || sk == .Mapped) {
		if generic_spreads.allocator.procedure == nil {
			generic_spreads^, _ = make([dynamic]ct.Type_Id, 0, 2, c.heap_alloc)
		}
		_, _ = append(generic_spreads, spread_t)
	}
}

@(private = "file")
_merge_intersection_spread_props :: proc(
	c: ^Checker,
	mark: Member_Builder_Mark,
	fresh_diffs: ^_Fresh_Reg_Diff_Buf,
	spread_t: ct.Type_Id,
	make_optional: bool,
	generic_spreads: ^[dynamic]ct.Type_Id,
) {
	props, _ := make([dynamic]ct.Prop_Info, 0, 16, c.heap_alloc)
	defer delete(props)
	indexes, _ := make([dynamic]ct.Index_Info, 0, 4, c.heap_alloc)
	defer delete(indexes)
	_collect_intersection_spread_members(c, spread_t, &props, &indexes, generic_spreads)
	for p in props {
		np := p
		if make_optional {
			np.flags += {.Optional}
		}
		_merge_single_spread_prop(c, mark, fresh_diffs, np)
	}
	for ii in indexes {
		ni := ii
		if c.in_const_context {
			ni.is_readonly = true
		}
		member_builder_add_index_info(c, mark, ni, true)
	}
}

@(private = "package", require_results)
_flush_object_spread_chunk :: proc(
	c: ^Checker,
	mark: Member_Builder_Mark,
	fresh_diffs: ^_Fresh_Reg_Diff_Buf,
	generic_spreads: ^[dynamic]ct.Type_Id,
) -> ct.Type_Id {
	has_props := len(c.member_builder.props) > mark.props_base || len(c.member_builder.index_infos) > mark.indexes_base
	has_generics := generic_spreads != nil && len(generic_spreads^) > 0
	if !has_props && !has_generics {
		return ct.TYPE_NONE
	}
	chunk_t := ct.TYPE_NONE
	if has_props {
		_fresh_reg_diff_apply(c, mark, fresh_diffs)
		_fresh_reg_diff_destroy(fresh_diffs)
		chunk_obj, err := ct.make_object_type(&c.store, {.Anonymous, .Object_Literal, .Contains_Spread, .Members_Resolved, .Base_Types_Resolved})
		if err == nil {
			member_builder_freeze(c, chunk_obj, mark)
			chunk_t = chunk_obj
		}
		// P2-1: Reset the active frame's scratch slices WITHOUT popping `mb.frames[mark.frame_idx]`,
		// because `_check_object_expr` continues adding subsequent props under `mark` and owns `defer member_builder_pop`!
		member_builder_reset_frame(c, mark)
	}
	if has_generics {
		if chunk_t != ct.TYPE_NONE {
			_, _ = append(generic_spreads, chunk_t)
		}
		inter, _ := ct.make_intersection(&c.store, generic_spreads[:])
		clear(generic_spreads)
		return inter
	}
	return chunk_t
}

// Left-fold object spread combining `left` and `right`, distributing over unions
// (mirroring `tsgo`'s `getSpreadType` with a cross-product guard to prevent blowup).
@(private = "package", require_results)
_spread_combine_types :: proc(
	c: ^Checker,
	left, right: ct.Type_Id,
	depth: int,
) -> ct.Type_Id {
	if left == ct.TYPE_NONE {
		// Normalize single union/nullish spread so `{ ...maybeObj }` maps nullish/primitive
		// members to `{}` instead of leaking `undefined` out of an object literal!
		if right == ct.TYPE_NONE {
			return ct.TYPE_EMPTY_OBJECT
		}
		if _is_empty_spread_member(c, right) {
			return ct.TYPE_EMPTY_OBJECT
		}
		if ct.store_kind(&c.store, right) == .Union {
			return _spread_combine_types(c, ct.TYPE_EMPTY_OBJECT, right, depth)
		}
		return right
	}
	if right == ct.TYPE_NONE {
		return left
	}
	if left == ct.TYPE_ANY || right == ct.TYPE_ANY {
		return ct.TYPE_ANY
	}
	if left == ct.TYPE_NEVER {
		return right
	}
	if right == ct.TYPE_NEVER {
		return left
	}
	if depth >= 6 {
		inter, _ := ct.make_intersection(&c.store, []ct.Type_Id{left, right})
		return inter
	}
	lk := ct.store_kind(&c.store, left)
	rk := ct.store_kind(&c.store, right)
	if lk == .Union {
		if lu := ct.store_union(&c.store, left); lu != nil && len(lu.types) > 0 {
			r_len := 1
			if rk == .Union {
				if ru := ct.store_union(&c.store, right); ru != nil {
					r_len = len(ru.types)
				}
			}
			if len(lu.types) * r_len <= 64 {
				l_stack: [16]ct.Type_Id = ---
				l_copy, l_heap := _stack_or_heap_copy(lu.types, l_stack[:], c.heap_alloc)
				defer if l_heap {
					delete(l_copy, c.heap_alloc)
				}
				res_stack: [16]ct.Type_Id = ---
				res_buf, res_heap := _stack_or_heap_alloc(ct.Type_Id, res_stack[:], len(l_copy), c.heap_alloc)
				defer if res_heap {
					delete(res_buf, c.heap_alloc)
				}
				if len(res_buf) == len(l_copy) {
					for m, i in l_copy {
						res_buf[i] = _spread_combine_types(c, m, right, depth + 1)
					}
					u, _ := ct.make_union(&c.store, res_buf)
					return u
				}
			}
		}
	}
	if rk == .Union {
		if ru := ct.store_union(&c.store, right); ru != nil && len(ru.types) > 0 && len(ru.types) <= 64 {
			r_stack: [16]ct.Type_Id = ---
			r_copy, r_heap := _stack_or_heap_copy(ru.types, r_stack[:], c.heap_alloc)
			defer if r_heap {
				delete(r_copy, c.heap_alloc)
			}
			res_stack: [16]ct.Type_Id = ---
			res_buf, res_heap := _stack_or_heap_alloc(ct.Type_Id, res_stack[:], len(r_copy), c.heap_alloc)
			defer if res_heap {
				delete(res_buf, c.heap_alloc)
			}
			if len(res_buf) == len(r_copy) {
				for m, i in r_copy {
					res_buf[i] = _spread_combine_types(c, left, m, depth + 1)
				}
				u, _ := ct.make_union(&c.store, res_buf)
				return u
			}
		}
	}
	if _is_empty_spread_member(c, right) {
		return ct.TYPE_EMPTY_OBJECT if _is_empty_spread_member(c, left) else left
	}
	if _is_empty_spread_member(c, left) {
		return right
	}
	if lk == .Type_Parameter || lk == .Substitution || lk == .Indexed_Access || lk == .Conditional || lk == .Mapped ||
		rk == .Type_Parameter || rk == .Substitution || rk == .Indexed_Access || rk == .Conditional || rk == .Mapped {
		inter, _ := ct.make_intersection(&c.store, []ct.Type_Id{left, right})
		return inter
	}

	// Both `left` and `right` are concrete Object / Intersection types: merge right over left!
	out_obj, err := ct.make_object_type(&c.store, {.Anonymous, .Object_Literal, .Contains_Spread, .Members_Resolved, .Base_Types_Resolved})
	if err != nil {
		return left
	}
	mb_mark := member_builder_push(c)
	defer member_builder_pop(c, mb_mark)
	generic_spreads: [dynamic]ct.Type_Id
	defer if generic_spreads.allocator.procedure != nil {
		delete(generic_spreads)
	}
	_merge_spread_props(c, mb_mark, nil, left, &generic_spreads)
	_merge_spread_right_over_left(c, mb_mark, right, &generic_spreads)
	member_builder_freeze(c, out_obj, mb_mark)
	if len(generic_spreads) > 0 {
		if obj_data := ct.store_object(&c.store, out_obj); obj_data != nil &&
			(len(ct.object_props(&c.store, obj_data)) > 0 || len(ct.object_index_infos(&c.store, obj_data)) > 0) {
			_, _ = append(&generic_spreads, out_obj)
		}
		inter, _ := ct.make_intersection(&c.store, generic_spreads[:])
		return inter
	}
	return out_obj
}

@(private = "file")
_merge_spread_right_over_left :: proc(
	c: ^Checker,
	mark: Member_Builder_Mark,
	right: ct.Type_Id,
	generic_spreads: ^[dynamic]ct.Type_Id = nil,
) {
	rk := ct.store_kind(&c.store, right)
	if rk == .Object {
		ensure_object_members_resolved(c, right)
		robj := ct.store_object(&c.store, right)
		if robj == nil {
			return
		}
		props_stack: [16]ct.Prop_Info = ---
		props_snap, props_heap := _stack_or_heap_copy(ct.object_props(&c.store, robj), props_stack[:], c.heap_alloc)
		defer if props_heap {
			delete(props_snap, c.heap_alloc)
		}
		idx_stack: [4]ct.Index_Info = ---
		idx_snap, idx_heap := _stack_or_heap_copy(ct.object_index_infos(&c.store, robj), idx_stack[:], c.heap_alloc)
		defer if idx_heap {
			delete(idx_snap, c.heap_alloc)
		}
		for p in props_snap {
			if (.Private in p.flags) || (.Protected in p.flags) {
				continue
			}
			_merge_single_spread_prop(c, mark, nil, p)
		}
		for ii in idx_snap {
			ni := ii
			if c.in_const_context {
				ni.is_readonly = true
			}
			member_builder_add_index_info(c, mark, ni, true)
		}
		return
	}
	if rk == .Intersection {
		_merge_intersection_spread_props(c, mark, nil, right, false, generic_spreads)
	}
}

@(private = "package", require_results)
_check_array_expr :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Array_Expr,
	contextual: ct.Type_Id,
) -> ct.Type_Id {
	if e == nil {
		return make_array_type(c, ct.TYPE_NEVER, false)
	}

	// Check if contextual type expects a Tuple (or we are in `as const` context).
	c.in_array_literal_depth += 1
	defer c.in_array_literal_depth -= 1

	elem_count := len(e.elements)
	ctx_tuple, has_ctx_tuple := _extract_contextual_tuple(c, contextual, elem_count)
	want_tuple := c.in_const_context || has_ctx_tuple
	ctx_arr_elem := _extract_contextual_array_elem(c, contextual)

	// Fast stack-backed buffers for common array literals without spreads (zero heap alloc for <= 8 elems!).
	has_spread_el := false
	for raw_el in e.elements {
		if _, is_sp := raw_el.(^ast.Spread_Element); is_sp {
			has_spread_el = true
			break
		}
	}
	elem_types_stack: [8]ct.Type_Id = ---
	elem_flags_stack: [8]ct.Tuple_Elem_Flags = ---
	elem_types_dyn: [dynamic]ct.Type_Id
	elem_flags_dyn: [dynamic]ct.Tuple_Elem_Flags
	use_stack_elems := !has_spread_el && elem_count <= len(elem_types_stack)
	if !use_stack_elems {
		elem_types_dyn, _ = make([dynamic]ct.Type_Id, 0, elem_count, c.heap_alloc)
		elem_flags_dyn, _ = make([dynamic]ct.Tuple_Elem_Flags, 0, elem_count, c.heap_alloc)
	}
	defer if !use_stack_elems {
		delete(elem_types_dyn)
		delete(elem_flags_dyn)
	}
	stack_elem_len := 0
	stack_flag_len := 0

	for raw_el, i in e.elements {
		elem_ctx := ctx_arr_elem
		if has_ctx_tuple {
			cur_tup_idx := stack_elem_len if use_stack_elems else len(elem_types_dyn)
			remaining_after := elem_count - i - 1
			eff_total := cur_tup_idx + 1 + remaining_after
			if tup_el_ctx := _extract_contextual_tuple_elem(c, contextual, ctx_tuple, eff_total, cur_tup_idx); tup_el_ctx != ct.TYPE_NONE {
				elem_ctx = tup_el_ctx
			}
		}

		if _, is_el := raw_el.(^ast.Elision); is_el {
			if use_stack_elems {
				elem_types_stack[stack_elem_len] = ct.TYPE_UNDEFINED
				stack_elem_len += 1
				elem_flags_stack[stack_flag_len] = ct.Tuple_Elem_Flags{.Required}
				stack_flag_len += 1
			} else {
				_, _ = append(&elem_types_dyn, ct.TYPE_UNDEFINED)
				_, _ = append(&elem_flags_dyn, ct.Tuple_Elem_Flags{.Required})
			}
		} else if el, is_spread := raw_el.(^ast.Spread_Element); is_spread {
			if el == nil {
				continue
			}
			st := check_expr(c, file_id, el.argument)
			if st == ct.TYPE_NEVER || st == ct.TYPE_SILENT_NEVER {
				continue
			}
			if arr_el, _, is_arr := get_array_element_type(c, st); is_arr {
				if want_tuple {
					_, _ = append(&elem_types_dyn, arr_el)
					_, _ = append(&elem_flags_dyn, ct.Tuple_Elem_Flags{.Rest})
				} else {
					_, _ = append(&elem_types_dyn, arr_el)
				}
			} else if ct.store_kind(&c.store, st) == .Tuple {
				if tup := ct.store_tuple(&c.store, st); tup != nil {
					tup_elems := tup.elem_types
					tup_flags := tup.elem_flags
					if want_tuple {
						for te, ti in tup_elems {
							_, _ = append(&elem_types_dyn, te)
							_, _ = append(&elem_flags_dyn, tup_flags[ti])
						}
					} else {
						for te, ti in tup_elems {
							tf := tup_flags[ti] if ti < len(tup_flags) else ct.Tuple_Elem_Flags{.Required}
							if .Variadic in tf {
								if iter_el, ok := get_iterable_element_type(c, te); ok {
									_, _ = append(&elem_types_dyn, iter_el)
								} else {
									_, _ = append(&elem_types_dyn, te)
								}
							} else {
								_, _ = append(&elem_types_dyn, te)
							}
						}
					}
				}
			} else if ct.store_kind(&c.store, st) == .Type_Parameter && _is_array_or_tuple_constrained(c, st) {
				if want_tuple {
					_, _ = append(&elem_types_dyn, st)
					_, _ = append(&elem_flags_dyn, ct.Tuple_Elem_Flags{.Variadic})
				} else if iter_el, ok := get_iterable_element_type(c, st); ok {
					_, _ = append(&elem_types_dyn, iter_el)
				} else {
					_, _ = append(&elem_types_dyn, ct.TYPE_UNKNOWN)
				}
			} else if iter_el, ok := get_iterable_element_type(c, st); ok {
				_check_iterator_next_assignable(c, file_id, el.span, st, ct.TYPE_UNDEFINED, false)
				_, _ = append(&elem_types_dyn, iter_el)
				_, _ = append(&elem_flags_dyn, ct.Tuple_Elem_Flags{.Rest})
			} else if sym_iter_el, sym_ok := _get_symbol_iterator_element_type(c, st, false); sym_ok {
				_check_iterator_next_assignable(c, file_id, el.span, st, ct.TYPE_UNDEFINED, false)
				_, _ = append(&elem_types_dyn, sym_iter_el)
				_, _ = append(&elem_flags_dyn, ct.Tuple_Elem_Flags{.Rest})
			} else {
				emit_diag(c, file_id, el.span, diag.DIAG_T_NOT_ITERABLE, "spread_not_iterable", "Iterable", type_string(c, st))
				_, _ = append(&elem_types_dyn, ct.TYPE_ANY)
				_, _ = append(&elem_flags_dyn, ct.Tuple_Elem_Flags{.Rest})
			}
		} else if el, is_expr := ast.array_elem_as_expr(raw_el); is_expr {
			raw_et := check_expr(c, file_id, el, elem_ctx)
			et := raw_et
			if c.in_const_context {
				et = ct.get_regular_type(&c.store, raw_et)
			} else if !_array_elem_context_prefers_literal(c, elem_ctx) {
				// Under `!strictNullChecks`, keep `null`/`undefined` unwidened inside array literals
				// until BCT completes at the outermost array literal (`arrayLiteralWidened.ts`).
				if !c.opts.strict_null_checks && (raw_et == ct.TYPE_NULL || raw_et == ct.TYPE_UNDEFINED) {
					et = raw_et
				} else {
					et = widen_fresh_type(c, raw_et)
				}
			} else {
				et = ct.get_regular_type(&c.store, raw_et)
			}
			// Preserve `.Fresh_Literal` on object-literal elements when contextually typed
			// so excess-property checking fires on array literals targeting arrays/numeric indexers!
			if elem_ctx != ct.TYPE_NONE && !c.in_const_context {
				if raw_h := ct.store_header(&c.store, raw_et); raw_h != nil &&
					raw_h.kind == .Object && (.Fresh_Literal in raw_h.object_flags) {
					et = raw_et
					// Check excess properties directly on fresh object-literal elements against `elem_ctx`
					// (BCT or Array<T> relation can otherwise drop freshness before checking elements!).
					if !want_tuple && c.diags != nil {
						if _, is_obj_el := ast.expr_without_parens(el).(^ast.Object_Expr); is_obj_el {
							if !is_type_assignable_to(c, raw_et, elem_ctx) &&
								is_type_assignable_to(c, ct.get_regular_type(&c.store, raw_et), elem_ctx) {
								_ = check_type_assignable_to(c, raw_et, elem_ctx, file_id, ast.expr_span(el), diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
							}
						}
					}
				}
			}
			if use_stack_elems {
				elem_types_stack[stack_elem_len] = et
				stack_elem_len += 1
				elem_flags_stack[stack_flag_len] = ct.Tuple_Elem_Flags{.Required}
				stack_flag_len += 1
			} else {
				_, _ = append(&elem_types_dyn, et)
				_, _ = append(&elem_flags_dyn, ct.Tuple_Elem_Flags{.Required})
			}
		}
	}

	elem_types := elem_types_stack[:stack_elem_len] if use_stack_elems else elem_types_dyn[:]
	elem_flags := elem_flags_stack[:stack_flag_len] if use_stack_elems else elem_flags_dyn[:]

	if want_tuple {
		is_ro := c.in_const_context && !_has_mutable_array_like_type(c, contextual)
		return eval_tuple_type(c, elem_types, elem_flags, nil, is_ro)
	}

	if len(elem_types) == 0 {
		// Empty `[]` against a union of >= 2 array types (`string[] | Promise<string[]>[]`)
		// stays `never[]` so it assigns cleanly to whichever union member is expected.
		if ctx_arr_elem != ct.TYPE_NONE && !_is_multi_array_union_context(c, contextual) {
			return make_array_type(c, ctx_arr_elem, false)
		}
		if !c.opts.strict_null_checks {
			if c.in_array_literal_depth == 1 {
				return make_array_type(c, ct.TYPE_ANY, false)
			}
			return make_array_type(c, ct.TYPE_UNDEFINED, false)
		}
		return make_array_type(c, ct.TYPE_NEVER, false)
	}
	res_arr: ct.Type_Id
	if len(elem_types) >= 2 {
		if bct := _get_best_common_type(c, elem_types); bct != ct.TYPE_NONE {
			res_arr = make_array_type(c, bct, false)
		} else {
			elem_union, _ := ct.make_union(&c.store, elem_types)
			res_arr = make_array_type(c, elem_union, false)
		}
	} else {
		elem_union, _ := ct.make_union(&c.store, elem_types)
		res_arr = make_array_type(c, elem_union, false)
	}
	if !c.opts.strict_null_checks && !c.in_const_context && c.in_array_literal_depth == 1 {
		res_arr = _widen_array_literal_nullish(c, res_arr, 0)
	}
	return res_arr
}

@(private = "file", require_results)
_widen_array_literal_nullish :: proc(c: ^Checker, id: ct.Type_Id, depth: int) -> ct.Type_Id {
	if depth >= 8 {
		return id
	}
	if id == ct.TYPE_NULL || id == ct.TYPE_UNDEFINED || id == ct.TYPE_NEVER {
		return ct.TYPE_ANY
	}
	if el, is_ro, is_arr := get_array_element_type(c, id); is_arr {
		wel := _widen_array_literal_nullish(c, el, depth + 1)
		if wel != el {
			return make_array_type(c, wel, is_ro)
		}
		return id
	}
	return id
}

@(private = "file", require_results)
_union_contextual_prop_prefers_literal :: proc(c: ^Checker, ctx: ct.Type_Id, prop: str.Atom) -> bool {
	if ctx == ct.TYPE_NONE || prop == str.ATOM_NONE || ct.store_kind(&c.store, ctx) != .Union {
		return false
	}
	u := ct.store_union(&c.store, ctx)
	if u == nil || len(u.types) < 2 {
		return false
	}
	u_stack: [16]ct.Type_Id = ---
	u_copy, u_heap := _stack_or_heap_copy(u.types, u_stack[:], c.heap_alloc)
	defer if u_heap {
		delete(u_copy, c.heap_alloc)
	}
	for m in u_copy {
		mf := ct.store_flags(&c.store, m)
		if (mf & (ct.TYPE_FLAGS_NULLABLE | ct.TYPE_FLAGS_PRIMITIVE)) != {} {
			continue
		}
		if pt := _get_contextual_property_type(c, m, prop, 1); pt != ct.TYPE_NONE && _context_prefers_literal(c, pt) {
			return true
		}
	}
	return false
}

@(private = "package", require_results)
_expr_make_promise_like_type :: proc(c: ^Checker, elem_t: ct.Type_Id) -> ct.Type_Id {
	_ensure_globals_cached(c)
	if c.global_promise_like_sym == binder.SYMBOL_ID_NONE {
		return ct.TYPE_NONE
	}
	pl_decl := get_declared_type_of_symbol(c, c.global_promise_like_sym)
	if pl_decl == ct.TYPE_NONE || pl_decl == ct.TYPE_ERROR {
		return ct.TYPE_NONE
	}
	args := [1]ct.Type_Id{elem_t}
	ref, err := ct.make_type_reference(&c.store, pl_decl, args[:])
	if err != nil {
		return ct.TYPE_NONE
	}
	return ref
}

@(private = "package", require_results)
_get_non_null_assert_type :: proc(c: ^Checker, inner_t: ct.Type_Id) -> ct.Type_Id {
	if inner_t == ct.TYPE_NONE || inner_t == ct.TYPE_ERROR || inner_t == ct.TYPE_ANY {
		return inner_t
	}
	nn, _ := ct.get_non_nullable_type(&c.store, inner_t)
	if c.opts.strict_null_checks {
		k := ct.store_kind(&c.store, nn)
		if k == .Type_Parameter || k == .Indexed_Access || k == .Conditional || k == .Substitution {
			inter, _ := ct.make_intersection2(&c.store, nn, ct.TYPE_EMPTY_OBJECT)
			return inter
		}
		if k == .Union {
			if u := ct.store_union(&c.store, nn); u != nil && len(u.types) > 0 {
				u_stack: [16]ct.Type_Id = ---
				u_copy, u_heap := _stack_or_heap_copy(u.types, u_stack[:], c.heap_alloc)
				defer if u_heap {
					delete(u_copy, c.heap_alloc)
				}
				changed := false
				for m, i in u_copy {
					nm := _get_non_null_assert_type(c, m)
					if nm != m {
						u_copy[i] = nm
						changed = true
					}
				}
				if changed {
					res, _ := ct.make_union(&c.store, u_copy)
					return res
				}
			}
		}
	}
	return nn
}

@(private = "file", require_results)
_is_this_type_marker :: proc(c: ^Checker, id: ct.Type_Id) -> bool {
	h := ct.store_header(&c.store, id)
	if h == nil || h.kind != .Object || (.Reference not_in h.object_flags) {
		return false
	}
	obj := ct.store_object(&c.store, id)
	if obj == nil || len(ct.object_type_args(&c.store, obj)) != 1 {
		return false
	}
	_ensure_globals_cached(c)
	return (c.global_this_type_sym != binder.SYMBOL_ID_NONE && h.symbol == c.global_this_type_sym) ||
		obj.name == c.atom_this_type
}

@(private = "package", require_results)
_get_contextual_property_type :: proc(c: ^Checker, ctx: ct.Type_Id, prop: str.Atom, depth: int = 0) -> ct.Type_Id {
	if ctx == ct.TYPE_NONE || prop == str.ATOM_NONE || depth >= 8 {
		return ct.TYPE_NONE
	}
	h := ct.store_header(&c.store, ctx)
	if h == nil {
		return ct.TYPE_NONE
	}
	switch h.kind {
	case .Intrinsic, .Literal, .Unique_Symbol, .Template_Literal, .String_Mapping, .Index:
		// Non-nullish primitives expose boxed prototype properties (e.g. `string` exposes `normalize`),
		// which participate in union contextual property resolution (TS7006 on conflicting overloads).
		if (h.flags & (ct.TYPE_FLAGS_STRING_LIKE | ct.TYPE_FLAGS_NUMBER_LIKE | ct.TYPE_FLAGS_BOOLEAN_LIKE | ct.TYPE_FLAGS_BIGINT_LIKE | ct.TYPE_FLAGS_ES_SYMBOL_LIKE)) != {} {
			if p, ok := get_property_of_type(c, ctx, prop); ok {
				return p.type_id
			}
		}
		return ct.TYPE_NONE
	case .Indexed_Access, .Conditional, .Substitution, .Type_Parameter:
		if resolved := _resolve_deferred_property_base(c, ctx); resolved != ct.TYPE_NONE && resolved != ctx {
			if r := _get_contextual_property_type(c, resolved, prop, depth + 1); r != ct.TYPE_NONE {
				return r
			}
		}
		if base := get_base_constraint_type(c, ctx); base != ct.TYPE_NONE && base != ctx && base != ct.TYPE_UNKNOWN {
			return _get_contextual_property_type(c, base, prop, depth + 1)
		}
		return ct.TYPE_NONE
	case .Mapped:
		if p, found, handled, is_concrete := get_property_of_mapped_type(c, ctx, prop); handled {
			if found {
				return p.type_id
			}
			if idx_v, idx_found, idx_handled := get_index_value_of_mapped_type(c, ctx, ct.TYPE_STRING); idx_handled {
				return idx_v if idx_found else ct.TYPE_NONE
			}
			if is_concrete {
				return ct.TYPE_NONE
			}
		} else if resolved := resolve_mapped_type(c, ctx); resolved != ct.TYPE_NONE && resolved != ctx {
			return _get_contextual_property_type(c, resolved, prop, depth + 1)
		}
		if base := get_base_constraint_type(c, ctx); base != ct.TYPE_NONE && base != ctx && base != ct.TYPE_UNKNOWN {
			return _get_contextual_property_type(c, base, prop, depth + 1)
		}
		return ct.TYPE_NONE
	case .Intersection:
		inter := ct.store_intersection(&c.store, ctx)
		if inter == nil || len(inter.types) == 0 {
			return ct.TYPE_NONE
		}
		m_stack: [16]ct.Type_Id = ---
		m_copy, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
		defer if m_heap {
			delete(m_copy, c.heap_alloc)
		}
		found_stack: [16]ct.Type_Id = ---
		found_buf, found_heap := _stack_or_heap_alloc(ct.Type_Id, found_stack[:], len(m_copy), c.heap_alloc)
		defer if found_heap {
			delete(found_buf, c.heap_alloc)
		}
		found_len := 0
		for m in m_copy {
			if _is_this_type_marker(c, m) {
				continue
			}
			if pt := _get_contextual_property_type(c, m, prop, depth + 1); pt != ct.TYPE_NONE {
				if found_len < len(found_buf) {
					found_buf[found_len] = pt
					found_len += 1
				}
			}
		}
		if found_len == 0 {
			return ct.TYPE_NONE
		}
		if found_len == 1 {
			return found_buf[0]
		}
		res, _ := ct.make_intersection(&c.store, found_buf[:found_len])
		return res
	case .Union:
		u := ct.store_union(&c.store, ctx)
		if u == nil || len(u.types) == 0 {
			return ct.TYPE_NONE
		}
		u_stack: [16]ct.Type_Id = ---
		u_copy, u_heap := _stack_or_heap_copy(u.types, u_stack[:], c.heap_alloc)
		defer if u_heap {
			delete(u_copy, c.heap_alloc)
		}
		found_stack: [16]ct.Type_Id = ---
		found_buf, found_heap := _stack_or_heap_alloc(ct.Type_Id, found_stack[:], len(u_copy), c.heap_alloc)
		defer if found_heap {
			delete(found_buf, c.heap_alloc)
		}
		found_len := 0
		for m in u_copy {
			mf := ct.store_flags(&c.store, m)
			if (mf & ct.TYPE_FLAGS_NULLABLE) != {} {
				continue
			}
			if pt := _get_contextual_property_type(c, m, prop, depth + 1); pt != ct.TYPE_NONE {
				if found_len < len(found_buf) {
					found_buf[found_len] = pt
					found_len += 1
				}
			}
		}
		if found_len == 0 {
			return ct.TYPE_NONE
		}
		if found_len == 1 {
			return found_buf[0]
		}
		res, _ := ct.make_union(&c.store, found_buf[:found_len])
		return res
	case .Object, .Tuple:
		if p, ok := get_property_of_type(c, ctx, prop); ok {
			return p.type_id
		}
		prop_name := atom_str(c, prop)
		if _is_unique_symbol_key_str(prop_name) {
			if idx_v, ok := get_index_value_of_type(c, ctx, ct.TYPE_ES_SYMBOL); ok {
				return idx_v
			}
			return ct.TYPE_NONE
		}
		if _expr_is_numeric_prop_name(prop_name) {
			if idx_v, ok := get_index_value_of_type(c, ctx, ct.TYPE_NUMBER); ok {
				return idx_v
			}
		}
		if idx_v, ok := get_index_value_of_type(c, ctx, ct.TYPE_STRING); ok {
			return idx_v
		}
		return ct.TYPE_NONE
	}
	return ct.TYPE_NONE
}

@(private = "file", require_results)
_array_elem_context_prefers_literal :: proc(c: ^Checker, ctx: ct.Type_Id) -> bool {
	if ctx == ct.TYPE_NONE {
		return false
	}
	// An unconstrained non-`const` type parameter (e.g. `K`, `V` in `new Map([['a', 'b']])`)
	// must widen fresh literal elements inside mutable array/tuple literals!
	// A constrained type parameter (e.g. `C extends string`) still prefers literals.
	if ct.store_kind(&c.store, ctx) == .Type_Parameter {
		if tp := ct.store_type_param(&c.store, ctx); tp != nil && !tp.is_const {
			con := get_type_param_constraint(c, ctx)
			if con == ct.TYPE_NONE || con == ct.TYPE_UNKNOWN {
				return false
			}
			return true
		}
	}
	return _context_prefers_literal(c, ctx)
}

@(private = "package", require_results)
_context_prefers_literal :: proc(c: ^Checker, ctx: ct.Type_Id, depth: int = 0) -> bool {
	if ctx == ct.TYPE_NONE || depth >= 8 {
		return false
	}
	save_diags := c.diags
	save_limit_hits := c.instantiation_limit_hits
	if depth == 0 {
		c.diags = nil
	}
	defer if depth == 0 {
		c.diags = save_diags
		c.instantiation_limit_hits = save_limit_hits
	}
	f := ct.store_flags(&c.store, ctx)
	if (f & (ct.TYPE_FLAGS_UNIT | ct.Type_Flags{.Type_Parameter, .Template_Literal, .Index})) != {} {
		return true
	}
	k := ct.store_kind(&c.store, ctx)
	if k == .Union {
		if u := ct.store_union(&c.store, ctx); u != nil {
			u_stack: [16]ct.Type_Id = ---
			u_copy, u_heap := _stack_or_heap_copy(u.types, u_stack[:], c.heap_alloc)
			defer if u_heap {
				delete(u_copy, c.heap_alloc)
			}
			for m in u_copy {
				if _context_prefers_literal(c, m, depth + 1) {
					return true
				}
			}
		}
	} else if k == .Intersection {
		if inter := ct.store_intersection(&c.store, ctx); inter != nil {
			m_stack: [16]ct.Type_Id = ---
			m_copy, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
			defer if m_heap {
				delete(m_copy, c.heap_alloc)
			}
			for m in m_copy {
				if _context_prefers_literal(c, m, depth + 1) {
					return true
				}
			}
		}
	} else if k == .Substitution {
		if sub := ct.store_substitution(&c.store, ctx); sub != nil {
			return _context_prefers_literal(c, sub.base_type, depth + 1)
		}
	} else if k == .Indexed_Access {
		if resolved := _resolve_deferred_property_base(c, ctx); resolved != ct.TYPE_NONE && resolved != ctx {
			if _context_prefers_literal(c, resolved, depth + 1) {
				return true
			}
		}
		if base := get_base_constraint_type(c, ctx); base != ct.TYPE_NONE && base != ctx && base != ct.TYPE_UNKNOWN {
			return _context_prefers_literal(c, base, depth + 1)
		}
	} else if k == .Mapped {
		if md := ct.store_mapped(&c.store, ctx); md != nil && md.resolved_object != ct.TYPE_NONE {
			return _context_prefers_literal(c, md.resolved_object, depth + 1)
		}
	} else if k == .Conditional {
		if depth < 3 {
			if _context_prefers_literal(c, get_conditional_true_type(c, ctx), depth + 1) ||
				_context_prefers_literal(c, get_conditional_false_type(c, ctx), depth + 1) {
				return true
			}
		}
	} else if k == .Tuple {
		if tup := ct.store_tuple(&c.store, ctx); tup != nil {
			for el, ti in tup.elem_types {
				ef := tup.elem_flags[ti] if ti < len(tup.elem_flags) else ct.Tuple_Elem_Flags{.Required}
				if (.Variadic in ef) || _context_prefers_literal(c, el, depth + 1) {
					return true
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
_is_array_or_tuple_type :: proc(c: ^Checker, id: ct.Type_Id, depth: int = 0) -> bool {
	if id == ct.TYPE_NONE || depth >= 8 {
		return false
	}
	if _, _, is_arr := get_array_element_type(c, id); is_arr {
		return true
	}
	k := ct.store_kind(&c.store, id)
	if k == .Tuple {
		return true
	}
	if k == .Union {
		if u := ct.store_union(&c.store, id); u != nil && len(u.types) > 0 {
			for m in u.types {
				if !_is_array_or_tuple_type(c, m, depth + 1) {
					return false
				}
			}
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_is_array_or_tuple_constrained :: proc(c: ^Checker, tp: ct.Type_Id) -> bool {
	base := get_base_constraint_type(c, tp)
	if base == ct.TYPE_NONE || base == tp {
		return false
	}
	return _is_array_or_tuple_type(c, base)
}

@(private = "file", require_results)
_tuple_accepts_arity :: proc(tup: ^ct.Tuple_Data, arity: int) -> bool {
	if tup == nil {
		return false
	}
	if arity < int(tup.min_length) {
		return false
	}
	if (.Rest in tup.combined_flags) || (.Variadic in tup.combined_flags) {
		return true
	}
	return arity <= len(tup.elem_types)
}

@(private = "file", require_results)
_extract_contextual_tuple :: proc(c: ^Checker, ctx: ct.Type_Id, elem_count: int = -1, depth: int = 0) -> (ct.Type_Id, bool) {
	if ctx == ct.TYPE_NONE || depth >= 6 {
		return ct.TYPE_NONE, false
	}
	k := ct.store_kind(&c.store, ctx)
	if k == .Tuple {
		return ctx, true
	}
	if k == .Type_Parameter {
		if con := get_type_param_constraint(c, ctx); con != ct.TYPE_NONE {
			return _extract_contextual_tuple(c, con, elem_count, depth + 1)
		}
		return ct.TYPE_NONE, false
	}
	if k == .Substitution {
		if sub := ct.store_substitution(&c.store, ctx); sub != nil {
			inner := sub.constraint if (!sub.is_no_infer && sub.constraint != ct.TYPE_NONE) else sub.base_type
			if inner != ct.TYPE_NONE && inner != ctx {
				return _extract_contextual_tuple(c, inner, elem_count, depth + 1)
			}
		}
		return ct.TYPE_NONE, false
	}
	if k == .Indexed_Access {
		if resolved := _resolve_deferred_property_base(c, ctx); resolved != ct.TYPE_NONE && resolved != ctx {
			return _extract_contextual_tuple(c, resolved, elem_count, depth + 1)
		}
		if base := get_base_constraint_type(c, ctx); base != ct.TYPE_NONE && base != ctx {
			return _extract_contextual_tuple(c, base, elem_count, depth + 1)
		}
		return ct.TYPE_NONE, false
	}
	if k == .Intersection {
		if inter := ct.store_intersection(&c.store, ctx); inter != nil {
			for m in inter.types {
				if _, ok := _extract_contextual_tuple(c, m, elem_count, depth + 1); ok {
					// Return TYPE_NONE with `has_tuple = true` so element extraction intersects all tuple constituents.
					return ct.TYPE_NONE, true
				}
			}
		}
		return ct.TYPE_NONE, false
	}
	if k == .Union {
		if u := ct.store_union(&c.store, ctx); u != nil {
			first_tup := ct.TYPE_NONE
			compat_tup := ct.TYPE_NONE
			compat_count := 0
			for m in u.types {
				tup_m, ok_m := _extract_contextual_tuple(c, m, elem_count, depth + 1)
				if ok_m {
					if tup_m == ct.TYPE_NONE {
						return ct.TYPE_NONE, true
					}
					if first_tup == ct.TYPE_NONE {
						first_tup = tup_m
					}
					if elem_count >= 0 {
						if tup := ct.store_tuple(&c.store, tup_m); _tuple_accepts_arity(tup, elem_count) {
							compat_tup = tup_m
							compat_count += 1
						}
					}
				}
			}
			if compat_count == 1 {
				return compat_tup, true
			}
			if compat_count > 1 {
				// Multiple arity-compatible tuples in union: return TYPE_NONE with `has_tuple = true`
				// so `_extract_contextual_tuple_elem` unions their i-th element types!
				return ct.TYPE_NONE, true
			}
			if first_tup != ct.TYPE_NONE {
				return first_tup, true
			}
		}
	}
	return ct.TYPE_NONE, false
}

@(private = "file", require_results)
_contextual_tuple_elem_from_tuple :: proc(
	c: ^Checker,
	tup: ^ct.Tuple_Data,
	idx: int,
	depth: int,
) -> (ct.Type_Id, bool) {
	if tup == nil || depth >= 6 {
		return ct.TYPE_NONE, false
	}
	for i in 0 ..< len(tup.elem_types) {
		f := tup.elem_flags[i] if i < len(tup.elem_flags) else ct.Tuple_Elem_Flags{.Required}
		if .Variadic in f {
			et := tup.elem_types[i]
			et_k := ct.store_kind(&c.store, et)
			if et_k == .Type_Parameter || et_k == .Substitution {
				if base := get_base_constraint_type(c, et); base != ct.TYPE_NONE && base != et {
					if ct.store_kind(&c.store, base) == .Tuple {
						return _contextual_tuple_elem_from_tuple(c, ct.store_tuple(&c.store, base), idx - i, depth + 1)
					}
					if arr_el, _, is_arr := get_array_element_type(c, base); is_arr {
						return arr_el, true
					}
				}
				return ct.TYPE_NONE, false
			}
			if ct_el, _, ok := _tuple_elem_type_at_index(c, tup, idx); ok {
				return ct_el, true
			}
			return ct.TYPE_NONE, false
		}
		if .Rest in f || i == idx {
			if ct_el, _, ok := _tuple_elem_type_at_index(c, tup, idx); ok {
				return ct_el, true
			}
			return ct.TYPE_NONE, false
		}
	}
	return ct.TYPE_NONE, false
}

@(private = "file", require_results)
_extract_contextual_tuple_elem :: proc(
	c: ^Checker,
	ctx: ct.Type_Id,
	single_tuple: ct.Type_Id,
	elem_count: int,
	idx: int,
	depth: int = 0,
) -> ct.Type_Id {
	if single_tuple != ct.TYPE_NONE {
		if tup := ct.store_tuple(&c.store, single_tuple); tup != nil {
			if ct_el, ok := _contextual_tuple_elem_from_tuple(c, tup, idx, depth); ok {
				return ct_el
			}
		}
		return ct.TYPE_NONE
	}
	if ctx == ct.TYPE_NONE || depth >= 6 {
		return ct.TYPE_NONE
	}
	k := ct.store_kind(&c.store, ctx)
	if k == .Tuple {
		if tup := ct.store_tuple(&c.store, ctx); tup != nil && (elem_count < 0 || _tuple_accepts_arity(tup, elem_count)) {
			if ct_el, ok := _contextual_tuple_elem_from_tuple(c, tup, idx, depth); ok {
				return ct_el
			}
		}
		return ct.TYPE_NONE
	}
	if k == .Type_Parameter {
		if con := get_type_param_constraint(c, ctx); con != ct.TYPE_NONE {
			return _extract_contextual_tuple_elem(c, con, ct.TYPE_NONE, elem_count, idx, depth + 1)
		}
		return ct.TYPE_NONE
	}
	if k == .Substitution {
		if sub := ct.store_substitution(&c.store, ctx); sub != nil {
			inner := sub.constraint if (!sub.is_no_infer && sub.constraint != ct.TYPE_NONE) else sub.base_type
			if inner != ct.TYPE_NONE && inner != ctx {
				return _extract_contextual_tuple_elem(c, inner, ct.TYPE_NONE, elem_count, idx, depth + 1)
			}
		}
		return ct.TYPE_NONE
	}
	if k == .Indexed_Access {
		if resolved := _resolve_deferred_property_base(c, ctx); resolved != ct.TYPE_NONE && resolved != ctx {
			return _extract_contextual_tuple_elem(c, resolved, ct.TYPE_NONE, elem_count, idx, depth + 1)
		}
		if base := get_base_constraint_type(c, ctx); base != ct.TYPE_NONE && base != ctx {
			return _extract_contextual_tuple_elem(c, base, ct.TYPE_NONE, elem_count, idx, depth + 1)
		}
		return ct.TYPE_NONE
	}
	if k == .Intersection {
		if inter := ct.store_intersection(&c.store, ctx); inter != nil {
			parts: [16]ct.Type_Id
			pn := 0
			for m in inter.types {
				if ct_el := _extract_contextual_tuple_elem(c, m, ct.TYPE_NONE, -1, idx, depth + 1); ct_el != ct.TYPE_NONE && pn < len(parts) {
					parts[pn] = ct_el
					pn += 1
				}
			}
			if pn == 1 {
				return parts[0]
			}
			if pn > 1 {
				res, _ := ct.make_intersection(&c.store, parts[:pn])
				return res
			}
		}
		return ct.TYPE_NONE
	}
	if k == .Union {
		if u := ct.store_union(&c.store, ctx); u != nil {
			parts: [16]ct.Type_Id
			pn := 0
			for m in u.types {
				if ct_el := _extract_contextual_tuple_elem(c, m, ct.TYPE_NONE, elem_count, idx, depth + 1); ct_el != ct.TYPE_NONE && pn < len(parts) {
					parts[pn] = ct_el
					pn += 1
				}
			}
			if pn == 1 {
				return parts[0]
			}
			if pn > 1 {
				res, _ := ct.make_union(&c.store, parts[:pn])
				return res
			}
		}
	}
	return ct.TYPE_NONE
}

@(private = "file", require_results)
_is_multi_array_union_context :: proc(c: ^Checker, ctx: ct.Type_Id) -> bool {
	if ctx == ct.TYPE_NONE || ct.store_kind(&c.store, ctx) != .Union {
		return false
	}
	u := ct.store_union(&c.store, ctx)
	if u == nil || len(u.types) < 2 {
		return false
	}
	arr_count := 0
	for m in u.types {
		if _, _, is_arr := get_array_element_type(c, m); is_arr {
			arr_count += 1
			if arr_count >= 2 {
				return true
			}
		}
	}
	return false
}

// TypeScript `getBestCommonType` subtype reduction for array literal elements.
@(private = "file", require_results)
_get_best_common_type :: proc(c: ^Checker, types: []ct.Type_Id) -> ct.Type_Id {
	if len(types) < 2 || len(types) > 32 {
		return ct.TYPE_NONE
	}
	best := ct.TYPE_NONE
	for cand in types {
		if cand == ct.TYPE_NONE || cand == ct.TYPE_ERROR {
			return ct.TYPE_NONE
		}
		if cand == ct.TYPE_ANY {
			return ct.TYPE_ANY
		}
		if cand == ct.TYPE_NEVER {
			continue
		}
		if !c.opts.strict_null_checks && (cand == ct.TYPE_NULL || cand == ct.TYPE_UNDEFINED) {
			continue
		}
		if _is_empty_or_weak_object_type(c, cand) {
			continue
		}
		all_sub := true
		for other in types {
			if other == cand || other == ct.TYPE_NEVER {
				continue
			}
			if !c.opts.strict_null_checks && (other == ct.TYPE_NULL || other == ct.TYPE_UNDEFINED) {
				continue
			}
			if !_can_subtype_reduce_union_pair(c, other, cand) {
				all_sub = false
				break
			}
		}
		if all_sub {
			best = cand
			break
		}
	}
	return best
}

@(private = "file", require_results)
_extract_contextual_array_elem :: proc(c: ^Checker, ctx: ct.Type_Id, depth: int = 0) -> ct.Type_Id {
	if ctx == ct.TYPE_NONE || depth >= 4 {
		return ct.TYPE_NONE
	}
	if (ct.store_flags(&c.store, ctx) & ct.TYPE_FLAGS_STRING_LIKE) != {} {
		return ct.TYPE_NONE
	}
	if elem, _, ok := get_array_element_type(c, ctx); ok {
		return elem
	}
	k := ct.store_kind(&c.store, ctx)
	if k == .Type_Parameter {
		if con := get_type_param_constraint(c, ctx); con != ct.TYPE_NONE {
			return _extract_contextual_array_elem(c, con, depth + 1)
		}
		return ct.TYPE_NONE
	}
	if k == .Substitution {
		if sub := ct.store_substitution(&c.store, ctx); sub != nil {
			inner := sub.constraint if (!sub.is_no_infer && sub.constraint != ct.TYPE_NONE) else sub.base_type
			if inner != ct.TYPE_NONE && inner != ctx {
				return _extract_contextual_array_elem(c, inner, depth + 1)
			}
		}
		return ct.TYPE_NONE
	}
	if k == .Indexed_Access {
		if resolved := _resolve_deferred_property_base(c, ctx); resolved != ct.TYPE_NONE && resolved != ctx {
			return _extract_contextual_array_elem(c, resolved, depth + 1)
		}
		if base := get_base_constraint_type(c, ctx); base != ct.TYPE_NONE && base != ctx {
			return _extract_contextual_array_elem(c, base, depth + 1)
		}
		return ct.TYPE_NONE
	}
	if k == .Union {
		u := ct.store_union(&c.store, ctx)
		if u == nil || len(u.types) == 0 {
			return ct.TYPE_NONE
		}
		m_stack: [16]ct.Type_Id = ---
		members, m_heap := _stack_or_heap_copy(u.types, m_stack[:], c.heap_alloc)
		defer if m_heap {
			delete(members, c.heap_alloc)
		}
		if len(members) != len(u.types) {
			return ct.TYPE_NONE
		}
		arr_stack: [16]ct.Type_Id = ---
		arr_elems, arr_heap := _stack_or_heap_alloc(ct.Type_Id, arr_stack[:], len(members), c.heap_alloc)
		defer if arr_heap {
			delete(arr_elems, c.heap_alloc)
		}
		idx_stack: [16]ct.Type_Id = ---
		idx_elems, idx_heap := _stack_or_heap_alloc(ct.Type_Id, idx_stack[:], len(members), c.heap_alloc)
		defer if idx_heap {
			delete(idx_elems, c.heap_alloc)
		}
		if len(arr_elems) != len(members) || len(idx_elems) != len(members) {
			return ct.TYPE_NONE
		}
		arr_n := 0
		idx_n := 0
		for m in members {
			if (ct.store_flags(&c.store, m) & ct.TYPE_FLAGS_STRING_LIKE) != {} {
				continue
			}
			if elem, _, is_arr := get_array_element_type(c, m); is_arr {
				if arr_n < len(arr_elems) {
					arr_elems[arr_n] = elem
					arr_n += 1
				}
			} else if iter_el, is_iter := get_iterable_element_type(c, m); is_iter {
				if arr_n < len(arr_elems) {
					arr_elems[arr_n] = iter_el
					arr_n += 1
				}
			} else if ct.store_kind(&c.store, m) == .Type_Parameter {
				if con := get_type_param_constraint(c, m); con != ct.TYPE_NONE {
					if sub := _extract_contextual_array_elem(c, con, depth + 1); sub != ct.TYPE_NONE {
						if arr_n < len(arr_elems) {
							arr_elems[arr_n] = sub
							arr_n += 1
						}
					}
				}
			} else {
				if idx_v, has_idx := get_index_value_of_type(c, m, ct.TYPE_NUMBER); has_idx {
					if idx_n < len(idx_elems) {
						idx_elems[idx_n] = idx_v
						idx_n += 1
					}
				} else if str_idx_v, has_str_idx := get_index_value_of_type(c, m, ct.TYPE_STRING); has_str_idx {
					// Include callable string-index values (e.g. `Record<string, (arg: string) => void> | Array<(arg: number) => void>`)
					// so conflicting contextual callback signatures emit TS7006 cleanly.
					if idx_n < len(idx_elems) && str_idx_v != ct.TYPE_ANY && str_idx_v != ct.TYPE_UNKNOWN {
						idx_elems[idx_n] = str_idx_v
						idx_n += 1
					}
				}
			}
		}
		if arr_n > 0 {
			if idx_n > 0 {
				comb_stack: [32]ct.Type_Id = ---
				comb_n := 0
				for k in 0 ..< arr_n {
					if comb_n < len(comb_stack) {
						comb_stack[comb_n] = arr_elems[k]
						comb_n += 1
					}
				}
				for k in 0 ..< idx_n {
					if comb_n < len(comb_stack) {
						comb_stack[comb_n] = idx_elems[k]
						comb_n += 1
					}
				}
				res, _ := ct.make_union(&c.store, comb_stack[:comb_n])
				return res
			}
			if arr_n == 1 {
				return arr_elems[0]
			}
			res, _ := ct.make_union(&c.store, arr_elems[:arr_n])
			return res
		}
		if idx_n > 0 {
			if idx_n == 1 {
				return idx_elems[0]
			}
			res, _ := ct.make_union(&c.store, idx_elems[:idx_n])
			return res
		}
		return ct.TYPE_NONE
	}
	if iter_el, ok := get_iterable_element_type(c, ctx); ok {
		return iter_el
	}
	if idx_v, ok := get_index_value_of_type(c, ctx, ct.TYPE_NUMBER); ok {
		return idx_v
	}
	return ct.TYPE_NONE
}

@(private = "file")
_Obj_Own_Key_Kind :: enum u8 {
	Value  = 0,
	Getter = 1,
	Setter = 2,
}

@(private = "file")
_Obj_Own_Key :: struct {
	name: str.Atom,
	span: sp.Span,
	kind: _Obj_Own_Key_Kind,
}

@(private = "file")
_check_and_record_obj_own_key :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	span: sp.Span,
	name: str.Atom,
	kind: _Obj_Own_Key_Kind,
	stack: []_Obj_Own_Key,
	slen: ^int,
	heap: ^[dynamic]_Obj_Own_Key,
) {
	if name == str.ATOM_NONE {
		return
	}
	existing := heap[:] if heap.allocator.procedure != nil else stack[:slen^]
	for item in existing {
		if item.name != name {
			continue
		}
		// Allow valid `get x()` + `set x(v)` accessor pair; reject all other duplicates (TS1117).
		is_valid_pair := (item.kind == .Getter && kind == .Setter) || (item.kind == .Setter && kind == .Getter)
		if !is_valid_pair {
			emit_diag(c, file_id, span, diag.DIAG_T_DUPLICATE_IDENTIFIER, "duplicate_property", "unique property name", atom_str(c, name))
			return
		}
	}
	entry := _Obj_Own_Key{name = name, span = span, kind = kind}
	if heap.allocator.procedure == nil {
		if slen^ < len(stack) {
			stack[slen^] = entry
			slen^ += 1
			return
		}
		hb, err := make([dynamic]_Obj_Own_Key, slen^, len(stack) * 2, c.heap_alloc)
		if err != nil {
			return
		}
		copy(hb[:], stack[:slen^])
		heap^ = hb
	}
	_, _ = append(heap, entry)
}

@(private = "file")
_check_spread_overwrites_own_props :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	own_keys: []_Obj_Own_Key,
	spread_t: ct.Type_Id,
	depth: int = 0,
) {
	if depth >= 4 || spread_t == ct.TYPE_NONE {
		return
	}
	sk := ct.store_kind(&c.store, spread_t)
	if sk == .Object {
		ensure_object_members_resolved(c, spread_t)
		sobj := ct.store_object(&c.store, spread_t)
		if sobj == nil {
			return
		}
		is_class_inst := (.Is_Class_Instance in ct.store_object_flags(&c.store, spread_t))
		for item in own_keys {
			if p, found := ct.object_find_prop(&c.store, sobj, item.name); found {
				if (.Optional in p.flags) || (.Private in p.flags) || (.Protected in p.flags) {
					continue
				}
				if is_class_inst && (.Method in p.flags) {
					continue
				}
				emit_diag(c, file_id, item.span, diag.DIAG_T_DUPLICATE_IDENTIFIER, "spread_overwrites_property", "non-overwritten property", atom_str(c, item.name))
			}
		}
		return
	}
	if sk == .Union {
		u := ct.store_union(&c.store, spread_t)
		if u == nil || len(u.types) == 0 {
			return
		}
		u_stack: [16]ct.Type_Id = ---
		u_copy, u_heap := _stack_or_heap_copy(u.types, u_stack[:], c.heap_alloc)
		defer if u_heap {
			delete(u_copy, c.heap_alloc)
		}
		for item in own_keys {
			all_req := true
			for m in u_copy {
				if !_type_unconditionally_has_own_prop(c, m, item.name, depth + 1) {
					all_req = false
					break
				}
			}
			if all_req {
				emit_diag(c, file_id, item.span, diag.DIAG_T_DUPLICATE_IDENTIFIER, "spread_overwrites_property", "non-overwritten property", atom_str(c, item.name))
			}
		}
		return
	}
	if sk == .Intersection {
		if inter := ct.store_intersection(&c.store, spread_t); inter != nil {
			for m in inter.types {
				_check_spread_overwrites_own_props(c, file_id, own_keys, m, depth + 1)
			}
		}
	}
}

@(private = "file", require_results)
_type_unconditionally_has_own_prop :: proc(c: ^Checker, t: ct.Type_Id, name: str.Atom, depth: int) -> bool {
	if depth >= 6 || t == ct.TYPE_NONE {
		return false
	}
	k := ct.store_kind(&c.store, t)
	if k == .Object {
		ensure_object_members_resolved(c, t)
		obj := ct.store_object(&c.store, t)
		if obj == nil {
			return false
		}
		p, found := ct.object_find_prop(&c.store, obj, name)
		if !found || (.Optional in p.flags) || (.Private in p.flags) || (.Protected in p.flags) {
			return false
		}
		if (.Is_Class_Instance in ct.store_object_flags(&c.store, t)) && (.Method in p.flags) {
			return false
		}
		return true
	}
	if k == .Intersection {
		if inter := ct.store_intersection(&c.store, t); inter != nil {
			for m in inter.types {
				if _type_unconditionally_has_own_prop(c, m, name, depth + 1) {
					return true
				}
			}
		}
		return false
	}
	if k == .Union {
		if u := ct.store_union(&c.store, t); u != nil && len(u.types) > 0 {
			for m in u.types {
				if !_type_unconditionally_has_own_prop(c, m, name, depth + 1) {
					return false
				}
			}
			return true
		}
	}
	return false
}

@(private = "file")
_check_computed_property_key_type :: proc(c: ^Checker, file_id: binder.File_Id, span: sp.Span, key_t: ct.Type_Id) {
	if key_t == ct.TYPE_NONE || key_t == ct.TYPE_ANY || key_t == ct.TYPE_ERROR || key_t == ct.TYPE_NEVER {
		return
	}
	if !_is_valid_index_key_type(c, key_t) {
		emit_diag(c, file_id, span, diag.DIAG_T_INVALID_INDEX, "computed_property_key_invalid", "string | number | symbol", type_string(c, key_t))
	}
}

@(private = "file", require_results)
_get_contextual_computed_index_type :: proc(c: ^Checker, ctx: ct.Type_Id, key_t: ct.Type_Id) -> ct.Type_Id {
	if ctx == ct.TYPE_NONE || key_t == ct.TYPE_NONE {
		return ct.TYPE_NONE
	}
	if val_t, ok := get_index_value_of_type(c, ctx, key_t); ok {
		return val_t
	}
	if val_t, ok := get_index_value_of_type(c, ctx, ct.TYPE_STRING); ok {
		return val_t
	}
	return ct.TYPE_NONE
}

@(private = "file")
_record_dyn_computed_value :: proc(
	c: ^Checker,
	key_t, val_t: ct.Type_Id,
	str_acc, num_acc, sym_acc: ^ct.Type_Id,
) {
	kf := ct.store_flags(&c.store, key_t)
	target: ^ct.Type_Id
	if (kf & ct.TYPE_FLAGS_NUMBER_LIKE) != {} {
		target = num_acc
	} else if (kf & ct.TYPE_FLAGS_ES_SYMBOL_LIKE) != {} {
		target = sym_acc
	} else if (kf & (ct.TYPE_FLAGS_STRING_LIKE | ct.Type_Flags{.Any})) != {} || _is_valid_index_key_type(c, key_t) {
		target = str_acc
	} else {
		return
	}
	if target^ == ct.TYPE_NONE {
		target^ = val_t
	} else {
		target^, _ = ct.make_union2(&c.store, target^, val_t)
	}
}

@(private = "file", require_results)
_widen_for_mutable_prop :: proc(c: ^Checker, id: ct.Type_Id) -> ct.Type_Id {
	w := widen_fresh_type(c, id)
	if !c.opts.strict_null_checks && (w == ct.TYPE_NULL || w == ct.TYPE_UNDEFINED) {
		return ct.TYPE_ANY
	}
	return w
}

@(private = "package", require_results)
_is_valid_spread_type :: proc(c: ^Checker, id: ct.Type_Id, depth: int = 0) -> bool {
	if id == ct.TYPE_NONE || depth >= 8 {
		return false
	}
	if id == ct.TYPE_ANY || id == ct.TYPE_ERROR {
		return true
	}
	// Resolve base constraints for instantiable types, then remove definitely-falsy union members (`tsgo`).
	cur := id
	k := ct.store_kind(&c.store, cur)
	if k == .Union {
		u := ct.store_union(&c.store, cur)
		if u == nil || len(u.types) == 0 {
			return false
		}
		u_stack: [16]ct.Type_Id = ---
		u_copy, u_heap := _stack_or_heap_copy(u.types, u_stack[:], c.heap_alloc)
		defer if u_heap {
			delete(u_copy, c.heap_alloc)
		}
		has_non_falsy := false
		for m in u_copy {
			mc := _resolve_spread_constraint(c, m)
			if _is_definitely_falsy_for_spread(c, mc) {
				continue
			}
			has_non_falsy = true
			if !_is_valid_spread_type(c, mc, depth + 1) {
				return false
			}
		}
		return has_non_falsy
	}
	if k == .Intersection {
		inter := ct.store_intersection(&c.store, cur)
		if inter == nil || len(inter.types) == 0 {
			return false
		}
		m_stack: [16]ct.Type_Id = ---
		m_copy, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
		defer if m_heap {
			delete(m_copy, c.heap_alloc)
		}
		// Match `tsgo`: `T & undefined` is falsy/non-object and fails spread validation!
		for m in m_copy {
			if (ct.store_flags(&c.store, m) & ct.TYPE_FLAGS_NULLABLE) != {} {
				return false
			}
		}
		for m in m_copy {
			if _is_valid_spread_type(c, m, depth + 1) {
				return true
			}
		}
		return false
	}
	eff := _resolve_spread_constraint(c, cur)
	if eff != cur {
		return _is_valid_spread_type(c, eff, depth + 1)
	}
	f := ct.store_flags(&c.store, cur)
	// Unconstrained type parameters / instantiable non-primitives are valid spread types in TS 3.2+.
	return k == .Mapped || (f & ct.Type_Flags{.Any, .Error_Flag, .Object, .Non_Primitive, .Type_Parameter, .Indexed_Access, .Conditional, .Substitution}) != {}
}

@(private = "file", require_results)
_resolve_spread_constraint :: proc(c: ^Checker, id: ct.Type_Id) -> ct.Type_Id {
	k := ct.store_kind(&c.store, id)
	if k == .Type_Parameter || k == .Indexed_Access || k == .Conditional || k == .Substitution {
		if base := get_base_constraint_type(c, id); base != ct.TYPE_NONE && base != id && base != ct.TYPE_UNKNOWN {
			return base
		}
	}
	return id
}

@(private = "file", require_results)
_is_definitely_falsy_for_spread :: proc(c: ^Checker, id: ct.Type_Id) -> bool {
	if id == ct.TYPE_NULL || id == ct.TYPE_UNDEFINED || id == ct.TYPE_VOID || id == ct.TYPE_NEVER || id == ct.TYPE_FALSE {
		return true
	}
	if ct.store_kind(&c.store, id) == .Intersection {
		if inter := ct.store_intersection(&c.store, id); inter != nil {
			for m in inter.types {
				if (ct.store_flags(&c.store, m) & (ct.TYPE_FLAGS_NULLABLE | ct.Type_Flags{.Void, .Never})) != {} {
					return true
				}
			}
		}
	}
	if lit := ct.store_literal(&c.store, id); lit != nil {
		#partial switch lit.kind {
		case .String:
			return len(lit.raw_text) == 0
		case .Number:
			return lit.num_val == 0
		case .Boolean:
			return !lit.bool_val
		case .BigInt:
			return lit.raw_text == "0n" || lit.raw_text == "0"
		}
	}
	return false
}

@(private = "file", require_results)
_object_lit_property_key_atom :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	key: ast.Property_Key,
	computed: bool,
) -> (str.Atom, bool) {
	if !computed {
		if num_lit, is_num := key.(^ast.Numeric_Literal); is_num && num_lit != nil {
			// Normalize numeric property keys (`1`, `1.0`, `1.`, `1.00` -> `"1"`) per JS/TS ToNumber semantics.
			lit_t, _ := ct.make_number_literal(&c.store, num_lit.value)
			if lit := ct.store_literal(&c.store, lit_t); lit != nil && len(lit.raw_text) > 0 {
				return intern_str(c, lit.raw_text), true
			}
		}
	}
	return _property_key_atom(c, file_id, key, computed)
}

// =============================================================================
// Wave-2 Fast-Path & Conformance Helpers
// =============================================================================

// Fast L1 duplicate-property check for object literals WITHOUT `...spread`, avoiding
// allocating or populating `own_keys_stack` / `own_keys_heap` entirely.
@(private = "file")
_check_obj_own_key_no_spread :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	span: sp.Span,
	name: str.Atom,
	kind: _Obj_Own_Key_Kind,
	existing: []ct.Prop_Info,
) {
	if name == str.ATOM_NONE || len(existing) == 0 {
		return
	}
	for ep in existing {
		if ep.name != name {
			continue
		}
		is_valid_pair := (kind == .Getter && (.Set_Accessor in ep.flags) && (.Get_Accessor not_in ep.flags)) ||
			(kind == .Setter && (.Get_Accessor in ep.flags) && (.Set_Accessor not_in ep.flags))
		if !is_valid_pair {
			emit_diag(c, file_id, span, diag.DIAG_T_DUPLICATE_IDENTIFIER, "duplicate_property", "unique property name", atom_str(c, name))
			return
		}
	}
}

// Match TypeScript `someType(contextualType, isMutableArrayLikeType)` (`checker.ts:33399`):
// returns true iff `ctx` (or any union/constraint constituent) is a mutable `T[]` / `Array<T>`
// or mutable tuple (not `readonly T[]`, `ReadonlyArray<T>`, or `readonly [...]`).
@(private = "file", require_results)
_has_mutable_array_like_type :: proc(c: ^Checker, ctx: ct.Type_Id, depth: int = 0) -> bool {
	if ctx == ct.TYPE_NONE || depth >= 6 {
		return false
	}
	if _, is_ro, is_arr := get_array_element_type(c, ctx); is_arr {
		return !is_ro
	}
	k := ct.store_kind(&c.store, ctx)
	if k == .Tuple {
		if tup := ct.store_tuple(&c.store, ctx); tup != nil {
			return !tup.is_readonly
		}
		return false
	}
	if k == .Union {
		if u := ct.store_union(&c.store, ctx); u != nil {
			for m in u.types {
				if _has_mutable_array_like_type(c, m, depth + 1) {
					return true
				}
			}
		}
		return false
	}
	if k == .Intersection {
		if inter := ct.store_intersection(&c.store, ctx); inter != nil {
			for m in inter.types {
				if _has_mutable_array_like_type(c, m, depth + 1) {
					return true
				}
			}
		}
		return false
	}
	if k == .Type_Parameter {
		if con := get_type_param_constraint(c, ctx); con != ct.TYPE_NONE && con != ctx {
			return _has_mutable_array_like_type(c, con, depth + 1)
		}
	}
	return false
}

@(private = "package", require_results)
_property_key_span :: proc "contextless" (key: ast.Property_Key) -> (sp.Span, bool) {
	if expr, ok := ast.property_key_as_expr(key); ok && expr != nil {
		return ast.expr_span(expr), true
	}
	return {}, false
}

// =============================================================================
// Final Parity Helpers (Object Literal Accessors, Computed Literal Unions,
// Logical Truthiness, Subtype Reduction, Mixins, `new.target`, Iterator `TNext`)
// =============================================================================

// Emit optional properties for computed literal-union keys (`{ ...node, [prop]: val }`
// where `prop: 'withinGroup' | 'orderBy'`), matching `tsgo` instead of creating a
// conflicting `[x: string]` index signature.
@(private = "file", require_results)
_try_add_computed_literal_union_props :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	decl_node: syntax.Node_Id,
	mark: Member_Builder_Mark,
	fresh_diffs: ^_Fresh_Reg_Diff_Buf,
	dyn_key_t, val_t: ct.Type_Id,
) -> bool {
	if ct.store_kind(&c.store, dyn_key_t) != .Union {
		return false
	}
	u := ct.store_union(&c.store, dyn_key_t)
	if u == nil || len(u.types) == 0 || len(u.types) > 32 {
		return false
	}
	keys_buf: [32]str.Atom
	keys_num: [32]bool
	kn := 0
	for m in u.types {
		lit := ct.store_literal(&c.store, m)
		if lit == nil || (lit.kind != .String && lit.kind != .Number) {
			return false
		}
		ka := lit.str_atom if lit.kind == .String else intern_str(c, lit.raw_text)
		if ka == str.ATOM_NONE {
			return false
		}
		keys_buf[kn] = ka
		keys_num[kn] = lit.kind == .Number
		kn += 1
	}
	for ki in 0 ..< kn {
		ka := keys_buf[ki]
		pf := ct.Prop_Flags{.Optional}
		if c.in_const_context {
			pf += {.Readonly}
		}
		if keys_num[ki] {
			pf += {.Numeric_Key}
		}
		pinfo := ct.Prop_Info{
			name    = ka,
			type_id = val_t,
			decl    = binder.Node_Ref{file = file_id, node = decl_node},
			flags   = pf,
		}
		_merge_single_spread_prop(c, mark, fresh_diffs, pinfo)
	}
	return true
}

// Cross-contextualize an unannotated object-literal `get` accessor from a sibling `set`
// accessor's parameter type annotation (regardless of declaration order).
@(private = "file", require_results)
_find_sibling_setter_param_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Object_Expr,
	key_atom: str.Atom,
) -> ct.Type_Id {
	if e == nil || key_atom == str.ATOM_NONE {
		return ct.TYPE_NONE
	}
	for pk in e.properties {
		mp, is_mp := pk.(^ast.Object_Method_Property)
		if !is_mp || mp == nil || mp.kind != .Set || mp.value == nil || (.Computed in mp.flags) {
			continue
		}
		ka, ok := _object_lit_property_key_atom(c, file_id, mp.key, false)
		if !ok || ka != key_atom {
			continue
		}
		if mp.value.params != nil && len(mp.value.params.items) > 0 {
			p0 := &mp.value.params.items[0]
			if p0.type_annotation != nil {
				return get_type_from_type_annotation(c, file_id, p0.type_annotation)
			}
		}
	}
	return ct.TYPE_NONE
}

// Cross-contextualize an unannotated object-literal `set` accessor from a sibling `get`
// accessor declared AFTER the setter.
@(private = "file", require_results)
_find_sibling_getter_return_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Object_Expr,
	key_atom: str.Atom,
) -> ct.Type_Id {
	if e == nil || key_atom == str.ATOM_NONE {
		return ct.TYPE_NONE
	}
	for pk in e.properties {
		mp, is_mp := pk.(^ast.Object_Method_Property)
		if !is_mp || mp == nil || mp.kind != .Get || mp.value == nil || (.Computed in mp.flags) {
			continue
		}
		ka, ok := _object_lit_property_key_atom(c, file_id, mp.key, false)
		if !ok || ka != key_atom {
			continue
		}
		if mp.value.return_type != nil {
			if ann := get_type_from_type_annotation(c, file_id, mp.value.return_type); ann != ct.TYPE_NONE {
				return ann
			}
		}
		if mp.value.body != nil {
			save_diags := c.diags
			c.diags = nil
			c.flow_state.eval_depth += 1
			inferred := _infer_function_body_return_type(c, file_id, mp.value.body, false, false)
			c.flow_state.eval_depth -= 1
			c.diags = save_diags
			if inferred != ct.TYPE_NONE && inferred != ct.TYPE_ERROR {
				return inferred
			}
		}
	}
	return ct.TYPE_NONE
}

@(private = "file", require_results)
_is_empty_or_weak_object_type :: proc(c: ^Checker, id: ct.Type_Id) -> bool {
	h := ct.store_header(&c.store, id)
	if h == nil || h.kind != .Object {
		return false
	}
	if (.Reference in h.object_flags) || (.Class in h.object_flags) {
		return false
	}
	obj := ct.store_object(&c.store, id)
	if obj == nil {
		return false
	}
	if len(ct.object_call_sigs(&c.store, obj)) > 0 || len(ct.object_construct_sigs(&c.store, obj)) > 0 ||
		len(ct.object_index_infos(&c.store, obj)) > 0 {
		return false
	}
	props := ct.object_props(&c.store, obj)
	if len(props) == 0 {
		return true
	}
	for p in props {
		if .Optional not_in p.flags {
			return false
		}
	}
	return true
}

// Guarded subtype check for conditional / array `UnionReductionSubtype` & `getBestCommonType`:
// prevents collapsing `{ a: 1 } | {}` -> `{}` or `{ a: 1, b: 2 } | { a: 1 }` -> `{ a: 1 }`
// when both are anonymous object literals!
@(private = "package", require_results)
_can_subtype_reduce_union_pair :: proc(c: ^Checker, sub, sup: ct.Type_Id) -> bool {
	if sub == sup {
		return true
	}
	if sup == ct.TYPE_UNKNOWN || sup == ct.TYPE_ANY {
		return true
	}
	if _is_empty_or_weak_object_type(c, sup) {
		return false
	}
	sh := ct.store_header(&c.store, sub)
	th := ct.store_header(&c.store, sup)
	if sh != nil && th != nil && sh.kind == .Object && th.kind == .Object &&
		(.Object_Literal in sh.object_flags) && (.Object_Literal in th.object_flags) {
		// Do not collapse distinct anonymous object literals into a smaller supertype literal.
		return false
	}
	return is_type_subtype_of(c, sub, sup)
}

// Refine a contextual union type for an object literal using:
// 1. Template literal values (`d: `${"s"}``, `href: `2${undefined}332132``)
// 2. Explicit `undefined` property values (`disc: undefined` eliminates required non-nullable `disc: true`)
// 3. Missing required unit/discriminant properties (`{ cb: n => ... }` eliminates `{ disc: true; cb: ... }`)
@(private = "file", require_results)
_refine_contextual_object_union :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	e: ^ast.Object_Expr,
	ctx_union: ct.Type_Id,
) -> ct.Type_Id {
	if e == nil || ctx_union == ct.TYPE_NONE || ct.store_kind(&c.store, ctx_union) != .Union {
		return ctx_union
	}
	u := ct.store_union(&c.store, ctx_union)
	if u == nil || len(u.types) < 2 {
		return ctx_union
	}
	u_stack: [16]ct.Type_Id = ---
	members, u_heap := _stack_or_heap_copy(u.types, u_stack[:], c.heap_alloc)
	defer if u_heap {
		delete(members, c.heap_alloc)
	}
	keep_stack: [16]bool = ---
	keep, k_heap := _stack_or_heap_alloc(bool, keep_stack[:], len(members), c.heap_alloc)
	defer if k_heap {
		delete(keep, c.heap_alloc)
	}
	for i in 0 ..< len(keep) {
		keep[i] = true
	}

	has_spread := false
	present_keys_stack: [16]str.Atom = ---
	present_keys_len := 0
	present_keys_heap: [dynamic]str.Atom
	defer if present_keys_heap.allocator.procedure != nil {
		delete(present_keys_heap)
	}
	add_present := proc(k: str.Atom, stack: []str.Atom, slen: ^int, heap: ^[dynamic]str.Atom, alloc: mem.Allocator) {
		if k == str.ATOM_NONE {
			return
		}
		if heap.allocator.procedure != nil {
			_, _ = append(heap, k)
			return
		}
		if slen^ < len(stack) {
			stack[slen^] = k
			slen^ += 1
		} else {
			heap^, _ = make([dynamic]str.Atom, 0, len(stack) * 2, alloc)
			for prev in stack {
				_, _ = append(heap, prev)
			}
			_, _ = append(heap, k)
		}
	}

	narrowed := false
	for pk in e.properties {
		if _, is_sp := pk.(^ast.Spread_Element); is_sp {
			has_spread = true
			continue
		}
		if op, is_op := pk.(^ast.Object_Property); is_op && op != nil {
			key_atom, key_ok := _object_lit_property_key_atom(c, file_id, ast.object_property_key(op), .Computed in op.flags)
			if !key_ok {
				continue
			}
			add_present(key_atom, present_keys_stack[:], &present_keys_len, &present_keys_heap, c.heap_alloc)
			val_unw := ast.expr_without_parens(op.value)
			if tl, is_tl := val_unw.(^ast.Template_Literal); is_tl && tl != nil {
				// Evaluate template literal speculatively in const context without diagnostics
				// so evaluatable templates like `${"s"}` yield literal `"s"` for union discrimination.
				save_diags := c.diags
				save_const := c.in_const_context
				c.diags = nil
				c.in_const_context = true
				tl_t := check_expr(c, file_id, op.value)
				c.in_const_context = save_const
				c.diags = save_diags
				if tl_t != ct.TYPE_NONE && tl_t != ct.TYPE_ANY && tl_t != ct.TYPE_ERROR {
					lit_check_t := tl_t
					for m, mi in members {
						if !keep[mi] {
							continue
						}
						mf := ct.store_flags(&c.store, m)
						if (mf & (ct.TYPE_FLAGS_NULLABLE | ct.TYPE_FLAGS_PRIMITIVE)) != {} {
							keep[mi] = false
							narrowed = true
							continue
						}
						if mp, has_mp := get_property_of_type(c, m, key_atom); has_mp {
							mp_t := mp.type_id
							if (.Optional in mp.flags) && c.opts.strict_null_checks {
								mp_t, _ = ct.make_union2(&c.store, mp_t, ct.TYPE_UNDEFINED)
							}
							if !is_type_assignable_to(c, lit_check_t, mp_t) {
								keep[mi] = false
								narrowed = true
							}
						}
					}
				}
			} else if ir, is_ir := val_unw.(^ast.Ident_Ref); is_ir && ir != nil && ir.name == "undefined" && c.opts.strict_null_checks {
				for m, mi in members {
					if !keep[mi] {
						continue
					}
					if mp, has_mp := get_property_of_type(c, m, key_atom); has_mp {
						if (.Optional not_in mp.flags) && !is_type_assignable_to(c, ct.TYPE_UNDEFINED, mp.type_id) {
							keep[mi] = false
							narrowed = true
						}
					}
				}
			}
		} else if om, is_om := pk.(^ast.Object_Method_Property); is_om && om != nil {
			if key_atom, key_ok := _object_lit_property_key_atom(c, file_id, om.key, .Computed in om.flags); key_ok {
				add_present(key_atom, present_keys_stack[:], &present_keys_len, &present_keys_heap, c.heap_alloc)
			}
		}
	}

	// Missing required discriminant properties: if `!has_spread`, eliminate union members that require
	// a unit/discriminant property absent from this object literal (e.g. `f({ cb: n => ... })` against
	// `{ disc: true; cb: (s: string) => void } | { disc?: false; cb: (n: number) => void }`).
	if !has_spread {
		present := present_keys_heap[:] if present_keys_heap.allocator.procedure != nil else present_keys_stack[:present_keys_len]
		for m, mi in members {
			if !keep[mi] || ct.store_kind(&c.store, m) != .Object {
				continue
			}
			ensure_object_members_resolved(c, m)
			mobj := ct.store_object(&c.store, m)
			if mobj == nil {
				continue
			}
			for mp in ct.object_props(&c.store, mobj) {
				if .Optional in mp.flags {
					continue
				}
				mpf := ct.store_flags(&c.store, mp.type_id)
				if (mpf & (ct.TYPE_FLAGS_UNIT | ct.Type_Flags{.Boolean})) == {} {
					continue
				}
				found := false
				for pk_atom in present {
					if pk_atom == mp.name {
						found = true
						break
					}
				}
				if !found {
					keep[mi] = false
					narrowed = true
					break
				}
			}
		}
	}

	if !narrowed {
		return ctx_union
	}
	kept_stack: [16]ct.Type_Id = ---
	kept, kept_heap := _stack_or_heap_alloc(ct.Type_Id, kept_stack[:], len(members), c.heap_alloc)
	defer if kept_heap {
		delete(kept, c.heap_alloc)
	}
	kn := 0
	for m, mi in members {
		if keep[mi] {
			kept[kn] = m
			kn += 1
		}
	}
	if kn == 0 || kn == len(members) {
		return ctx_union
	}
	if kn == 1 {
		return kept[0]
	}
	res, _ := ct.make_union(&c.store, kept[:kn])
	return res
}

@(private = "file", require_results)
_target_allows_own_spread_excess_check :: proc(c: ^Checker, t: ct.Type_Id, depth: int = 0) -> bool {
	if depth >= 4 || t == ct.TYPE_NONE || t == ct.TYPE_ANY || t == ct.TYPE_UNKNOWN || t == ct.TYPE_ERROR {
		return false
	}
	tk := ct.store_kind(&c.store, t)
	if tk == .Object {
		ensure_object_members_resolved(c, t)
		obj := ct.store_object(&c.store, t)
		if obj == nil {
			return false
		}
		if len(ct.object_index_infos(&c.store, obj)) > 0 {
			return false
		}
		return len(ct.object_props(&c.store, obj)) > 0
	}
	if tk == .Intersection {
		if inter := ct.store_intersection(&c.store, t); inter != nil {
			any_concrete := false
			for m in inter.types {
				if ct.store_kind(&c.store, m) == .Object {
					ensure_object_members_resolved(c, m)
					if mo := ct.store_object(&c.store, m); mo != nil {
						if len(ct.object_index_infos(&c.store, mo)) > 0 {
							return false
						}
						if len(ct.object_props(&c.store, mo)) > 0 {
							any_concrete = true
						}
					}
				} else if !_target_allows_own_spread_excess_check(c, m, depth + 1) {
					return false
				}
			}
			return any_concrete
		}
	}
	return false
}

@(private = "file", require_results)
_expr_in_type_assertion :: proc(c: ^Checker, file_id: binder.File_Id, node_id: syntax.Node_Id) -> bool {
	if c == nil || c.pb == nil || node_id == syntax.NODE_ID_NONE {
		return false
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || int(node_id) >= len(f.parents) {
		return false
	}
	cur := f.parents[node_id]
	for _ in 0 ..< 8 {
		if cur == syntax.NODE_ID_NONE || int(cur) >= len(f.nodes) {
			return false
		}
		#partial switch _ in f.nodes[cur] {
		case ^ast.Paren_Expr:
			if int(cur) >= len(f.parents) {
				return false
			}
			cur = f.parents[cur]
		case ^ast.Ts_As_Expr, ^ast.Ts_Type_Assertion:
			return true
		case:
			return false
		}
	}
	return false
}

@(private = "file", require_results)
_expr_in_overloaded_call_arg :: proc(c: ^Checker, file_id: binder.File_Id, node_id: syntax.Node_Id) -> bool {
	if c == nil || c.pb == nil || node_id == syntax.NODE_ID_NONE {
		return false
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || int(node_id) >= len(f.parents) {
		return false
	}
	cur := f.parents[node_id]
	for _ in 0 ..< 8 {
		if cur == syntax.NODE_ID_NONE || int(cur) >= len(f.nodes) {
			return false
		}
		#partial switch n in f.nodes[cur] {
		case ^ast.Paren_Expr:
			if int(cur) >= len(f.parents) {
				return false
			}
			cur = f.parents[cur]
		case ^ast.Call_Expr:
			if n != nil && n.callee != nil {
				ct_t := _get_cached_node_type(c, file_id, ast.expr_id(n.callee))
				if ct_t != ct.TYPE_NONE && ct_t != ct.TYPE_ANY && ct_t != ct.TYPE_ERROR {
					sbuf: _Sig_Buf
					defer _sig_buf_destroy(&sbuf)
					_collect_signatures_buf(c, ct_t, false, &sbuf)
					return len(_sig_buf_slice(&sbuf)) > 1
				}
			}
			return false
		case ^ast.New_Expr:
			if n != nil && n.callee != nil {
				ct_t := _get_cached_node_type(c, file_id, ast.expr_id(n.callee))
				if ct_t != ct.TYPE_NONE && ct_t != ct.TYPE_ANY && ct_t != ct.TYPE_ERROR {
					sbuf: _Sig_Buf
					defer _sig_buf_destroy(&sbuf)
					_collect_signatures_buf(c, ct_t, true, &sbuf)
					return len(_sig_buf_slice(&sbuf)) > 1
				}
			}
			return false
		case:
			return false
		}
	}
	return false
}

@(private = "file", require_results)
_fresh_obj_has_excess_prop_for_ctx :: proc(c: ^Checker, fresh_obj_t: ct.Type_Id, ctx_t: ct.Type_Id) -> bool {
	if fresh_obj_t == ct.TYPE_NONE || ctx_t == ct.TYPE_NONE || ctx_t == ct.TYPE_ANY || ctx_t == ct.TYPE_UNKNOWN {
		return false
	}
	obj := ct.store_object(&c.store, fresh_obj_t)
	if obj == nil {
		return false
	}
	for p in ct.object_props(&c.store, obj) {
		if _get_contextual_property_type(c, ctx_t, p.name) == ct.TYPE_NONE {
			return true
		}
	}
	return false
}

