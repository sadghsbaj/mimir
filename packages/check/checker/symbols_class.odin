#+vet explicit-allocators
// Class instance members, constructor types, deferred class inferences, static field ordering, and computed keys.
package checker

import "core:strconv"
import "core:strings"
import "mimir:ast"
import "mimir:diag"
import sp "mimir:span"
import "mimir:str"
import binder "mimir_check:binder"
import ct "mimir_check:types"

// =============================================================================
// Class Instance Members & Constructor Type
// =============================================================================

@(private = "file")
_Deferred_Class_Prop :: struct {
	file_id:     binder.File_Id,
	name:        str.Atom,
	span:        sp.Span,
	value:       ast.Expr,
	is_readonly: bool,
}

@(private = "file")
_Deferred_Class_Getter :: struct {
	file_id: binder.File_Id,
	name:    str.Atom,
	span:    sp.Span,
	body:    ^ast.Function_Body,
}

@(private = "file")
_Deferred_Class_Method :: struct {
	file_id:     binder.File_Id,
	name:        str.Atom,
	fn_obj:      ct.Type_Id,
	sig_id:      ct.Sig_Id,
	fn:          ^ast.Function_Node,
	is_iterator: bool,
}

@(private = "file")
_Deferred_Ctor_Prop :: struct {
	file_id:     binder.File_Id,
	name:        str.Atom,
	span:        sp.Span,
	is_readonly: bool,
	is_optional: bool,
}

@(private = "package")
_Deferred_Class_Inferences :: struct {
	props:               [dynamic]_Deferred_Class_Prop,
	ctor_props:          [dynamic]_Deferred_Ctor_Prop,
	ctor_fn:             ^ast.Function_Node,
	ctor_file_id:        binder.File_Id,
	getters:             [dynamic]_Deferred_Class_Getter,
	methods:             [dynamic]_Deferred_Class_Method,
	unannotated_setters: [dynamic]str.Atom,
}

@(private = "package")
_deferred_class_inferences_destroy :: proc(d: ^_Deferred_Class_Inferences) {
	if d.props.allocator.procedure != nil {
		delete(d.props)
	}
	if d.ctor_props.allocator.procedure != nil {
		delete(d.ctor_props)
	}
	if d.getters.allocator.procedure != nil {
		delete(d.getters)
	}
	if d.methods.allocator.procedure != nil {
		delete(d.methods)
	}
	if d.unannotated_setters.allocator.procedure != nil {
		delete(d.unannotated_setters)
	}
}

// Look up a contextual return type for an unannotated method override from `inst_id`'s
// base classes / merged interfaces (D-5: prevents widening `'all' | 'explicit'` to `string`).
@(private = "file", require_results)
_find_base_method_contextual_return :: proc(
	c: ^Checker,
	inst_id: ct.Type_Id,
	method_name: str.Atom,
	is_async: bool,
	is_gen: bool,
) -> ct.Type_Id {
	if method_name == str.ATOM_NONE {
		return ct.TYPE_NONE
	}
	inst_obj := ct.store_object(&c.store, inst_id)
	if inst_obj == nil {
		return ct.TYPE_NONE
	}
	bases := ct.object_base_types(&c.store, inst_obj)
	if len(bases) == 0 {
		return ct.TYPE_NONE
	}
	bases_stack: [8]ct.Type_Id = ---
	bases_snap, bases_heap := _stack_or_heap_copy(bases, bases_stack[:], c.heap_alloc)
	defer if bases_heap {
		delete(bases_snap, c.heap_alloc)
	}
	for bt in bases_snap {
		prop, ok := get_property_of_type(c, bt, method_name)
		if !ok || prop.type_id == ct.TYPE_NONE || prop.type_id == ct.TYPE_ANY || prop.type_id == ct.TYPE_ERROR {
			continue
		}
		if ct.store_kind(&c.store, prop.type_id) != .Object {
			continue
		}
		ensure_object_members_resolved(c, prop.type_id)
		fn_obj := ct.store_object(&c.store, prop.type_id)
		if fn_obj == nil {
			continue
		}
		sigs := ct.object_call_sigs(&c.store, fn_obj)
		if len(sigs) != 1 {
			continue
		}
		sig := ct.store_signature(&c.store, sigs[0])
		if sig == nil {
			continue
		}
		ret_t := sig.return_type
		if ret_t == ct.TYPE_NONE || ret_t == ct.TYPE_ANY || ret_t == ct.TYPE_ERROR ||
			ret_t == ct.TYPE_VOID || ret_t == ct.TYPE_NEVER || ret_t == ct.TYPE_UNKNOWN {
			continue
		}
		if is_async && !is_gen {
			unwrapped := unwrap_awaited_type(c, ret_t)
			if unwrapped != ct.TYPE_NONE && unwrapped != ct.TYPE_ANY && unwrapped != ct.TYPE_ERROR && unwrapped != ct.TYPE_VOID {
				return unwrapped
			}
		}
		return ret_t
	}
	return ct.TYPE_NONE
}

@(private = "file")
_Ctor_Prop_Accum :: struct {
	types:          [dynamic]ct.Type_Id,
	definitely_set: bool,
}

@(private = "file", require_results)
_extract_this_prop_assign_atom :: proc(
	c: ^Checker,
	lhs: ast.Assign_Target,
) -> (str.Atom, bool) {
	#partial switch t in lhs {
	case ^ast.Static_Member_Expr:
		if t != nil && !t.optional && len(t.property.name) > 0 {
			if _, is_this := ast.expr_without_parens(t.object).(^ast.This_Expr); is_this {
				return intern_str(c, t.property.name), true
			}
		}
	case ^ast.Computed_Member_Expr:
		if t != nil && !t.optional {
			if _, is_this := ast.expr_without_parens(t.object).(^ast.This_Expr); is_this {
				if sl, is_sl := ast.expr_without_parens(t.expression).(^ast.String_Literal); is_sl && sl != nil {
					return intern_str(c, string(sl.value)), true
				}
			}
		}
	}
	return str.ATOM_NONE, false
}

@(private = "file")
_scan_ctor_expr_for_prop_assigns :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	expr: ast.Expr,
	props: []_Deferred_Ctor_Prop,
	accums: []_Ctor_Prop_Accum,
	is_unconditional: bool,
	depth: int = 0,
) {
	if expr == nil || depth >= 16 {
		return
	}
	cur := ast.expr_without_parens(expr)
	#partial switch e in cur {
	case ^ast.Assignment_Expr:
		if e == nil {
			return
		}
		if e.op == .Assign {
			if prop_atom, ok := _extract_this_prop_assign_atom(c, e.left); ok {
				for p, idx in props {
					if p.name == prop_atom {
						save_diags := c.diags
						c.diags = nil
						rhs_t := check_expr(c, file_id, e.right)
						c.diags = save_diags
						pt := ct.get_regular_type(&c.store, rhs_t) if p.is_readonly else widen_fresh_type(c, rhs_t)
						if !p.is_readonly && !_expr_is_type_assertion(e.right) {
							pt = widen_unique_symbols(c, pt)
						}
						if pt != ct.TYPE_NONE && pt != ct.TYPE_ERROR {
							if accums[idx].types.allocator.procedure == nil {
								accums[idx].types, _ = make([dynamic]ct.Type_Id, 0, 2, c.heap_alloc)
							}
							_, _ = append(&accums[idx].types, pt)
							if is_unconditional {
								accums[idx].definitely_set = true
							}
						}
						break
					}
				}
			}
		}
		_scan_ctor_expr_for_prop_assigns(c, file_id, e.right, props, accums, is_unconditional, depth + 1)
	case ^ast.Sequence_Expr:
		if e != nil {
			for sub in e.expressions {
				_scan_ctor_expr_for_prop_assigns(c, file_id, sub, props, accums, is_unconditional, depth + 1)
			}
		}
	case ^ast.Logical_Expr:
		if e != nil {
			_scan_ctor_expr_for_prop_assigns(c, file_id, e.left, props, accums, is_unconditional, depth + 1)
			_scan_ctor_expr_for_prop_assigns(c, file_id, e.right, props, accums, false, depth + 1)
		}
	case ^ast.Conditional_Expr:
		if e != nil {
			_scan_ctor_expr_for_prop_assigns(c, file_id, e.test, props, accums, is_unconditional, depth + 1)
			_scan_ctor_expr_for_prop_assigns(c, file_id, e.consequent, props, accums, false, depth + 1)
			_scan_ctor_expr_for_prop_assigns(c, file_id, e.alternate, props, accums, false, depth + 1)
		}
	}
}

@(private = "file")
_scan_ctor_stmts_for_prop_assigns :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	stmts: []ast.Stmt,
	props: []_Deferred_Ctor_Prop,
	accums: []_Ctor_Prop_Accum,
	is_unconditional: bool,
	depth: int = 0,
) {
	if depth >= 16 {
		return
	}
	for stmt in stmts {
		if stmt == nil {
			continue
		}
		#partial switch s in stmt {
		case ^ast.Expr_Stmt:
			if s != nil {
				_scan_ctor_expr_for_prop_assigns(c, file_id, s.expression, props, accums, is_unconditional, depth + 1)
			}
		case ^ast.Block_Stmt:
			if s != nil {
				_scan_ctor_stmts_for_prop_assigns(c, file_id, s.body, props, accums, is_unconditional, depth + 1)
			}
		case ^ast.If_Stmt:
			if s != nil {
				_scan_ctor_expr_for_prop_assigns(c, file_id, s.test, props, accums, is_unconditional, depth + 1)
				conseq := [1]ast.Stmt{s.consequent}
				if is_unconditional && s.alternate != nil && len(accums) <= 32 {
					prev_def: [32]bool
					then_def: [32]bool
					for a, idx in accums {
						prev_def[idx] = a.definitely_set
						accums[idx].definitely_set = false
					}
					_scan_ctor_stmts_for_prop_assigns(c, file_id, conseq[:], props, accums, true, depth + 1)
					for a, idx in accums {
						then_def[idx] = a.definitely_set
						accums[idx].definitely_set = false
					}
					alt := [1]ast.Stmt{s.alternate}
					_scan_ctor_stmts_for_prop_assigns(c, file_id, alt[:], props, accums, true, depth + 1)
					for &a, idx in accums {
						a.definitely_set = prev_def[idx] || (then_def[idx] && a.definitely_set)
					}
				} else {
					_scan_ctor_stmts_for_prop_assigns(c, file_id, conseq[:], props, accums, false, depth + 1)
					if s.alternate != nil {
						alt := [1]ast.Stmt{s.alternate}
						_scan_ctor_stmts_for_prop_assigns(c, file_id, alt[:], props, accums, false, depth + 1)
					}
				}
			}
		case ^ast.Try_Stmt:
			if s != nil {
				if s.block != nil {
					_scan_ctor_stmts_for_prop_assigns(c, file_id, s.block.body, props, accums, is_unconditional, depth + 1)
				}
				if s.handler != nil && s.handler.body != nil {
					_scan_ctor_stmts_for_prop_assigns(c, file_id, s.handler.body.body, props, accums, false, depth + 1)
				}
				if s.finalizer != nil {
					_scan_ctor_stmts_for_prop_assigns(c, file_id, s.finalizer.body, props, accums, is_unconditional, depth + 1)
				}
			}
		case ^ast.Switch_Stmt:
			if s != nil {
				for &sc in s.cases {
					_scan_ctor_stmts_for_prop_assigns(c, file_id, sc.consequent, props, accums, false, depth + 1)
				}
			}
		case ^ast.For_Stmt:
			if s != nil && s.body != nil {
				b := [1]ast.Stmt{s.body}
				_scan_ctor_stmts_for_prop_assigns(c, file_id, b[:], props, accums, false, depth + 1)
			}
		case ^ast.For_In_Stmt:
			if s != nil && s.body != nil {
				b := [1]ast.Stmt{s.body}
				_scan_ctor_stmts_for_prop_assigns(c, file_id, b[:], props, accums, false, depth + 1)
			}
		case ^ast.For_Of_Stmt:
			if s != nil && s.body != nil {
				b := [1]ast.Stmt{s.body}
				_scan_ctor_stmts_for_prop_assigns(c, file_id, b[:], props, accums, false, depth + 1)
			}
		case ^ast.While_Stmt:
			if s != nil && s.body != nil {
				b := [1]ast.Stmt{s.body}
				_scan_ctor_stmts_for_prop_assigns(c, file_id, b[:], props, accums, false, depth + 1)
			}
		case ^ast.Do_While_Stmt:
			if s != nil && s.body != nil {
				b := [1]ast.Stmt{s.body}
				_scan_ctor_stmts_for_prop_assigns(c, file_id, b[:], props, accums, false, depth + 1)
			}
		case ^ast.Labeled_Stmt:
			if s != nil && s.body != nil {
				b := [1]ast.Stmt{s.body}
				_scan_ctor_stmts_for_prop_assigns(c, file_id, b[:], props, accums, is_unconditional, depth + 1)
			}
		}
	}
}

// TypeScript `getTypeFromClassPropertyAssignments` (P3-F): infer types of unannotated,
// initializer-less class properties from `this.prop = rhs` assignments in the constructor body.
@(private = "file")
_infer_class_props_from_constructor :: proc(
	c: ^Checker,
	inst_id: ct.Type_Id,
	d: ^_Deferred_Class_Inferences,
) {
	if len(d.ctor_props) == 0 || d.ctor_fn == nil || d.ctor_fn.body == nil {
		return
	}
	accums, err := make([]_Ctor_Prop_Accum, len(d.ctor_props), c.heap_alloc)
	if err != nil {
		return
	}
	defer {
		for &a in accums {
			if a.types.allocator.procedure != nil {
				delete(a.types)
			}
		}
		delete(accums, c.heap_alloc)
	}
	save_ctor_diags := c.diags
	if _should_suppress_diags_for_file(c, d.ctor_file_id) ||
		(c.cur_file != binder.FILE_ID_NONE && d.ctor_file_id != c.cur_file) {
		c.diags = nil
	}
	_scan_ctor_stmts_for_prop_assigns(c, d.ctor_file_id, d.ctor_fn.body.statements, d.ctor_props[:], accums, true)
	c.diags = save_ctor_diags
	for item, idx in d.ctor_props {
		if len(accums[idx].types) == 0 {
			continue
		}
		inferred_t, _ := ct.make_union(&c.store, accums[idx].types[:])
		if inferred_t == ct.TYPE_NONE || inferred_t == ct.TYPE_ERROR {
			continue
		}
		if !accums[idx].definitely_set && !item.is_optional && c.opts.strict_null_checks {
			inferred_t, _ = ct.make_union2(&c.store, inferred_t, ct.TYPE_UNDEFINED)
		}
		if prop, ok := ct.object_find_prop(&c.store, ct.store_object(&c.store, inst_id), item.name); ok {
			prop.type_id = inferred_t
		}
	}
	if ih := ct.store_header(&c.store, inst_id); ih != nil {
		ih.object_flags -= {.Contains_Type_Variables_Computed, .Contains_Type_Variables, .Polymorphic_This_Checked, .Has_Polymorphic_This}
	}
}

@(private = "package")
_run_deferred_class_inferences :: proc(
	c: ^Checker,
	inst_id: ct.Type_Id,
	d: ^_Deferred_Class_Inferences,
) {
	// Detect direct/mutual circular references among unannotated instance property initializers
	// (e.g. `#foo = this.#bar; #bar = this.#foo;` or `["#baz"] = this["#baz"]`) under `noImplicitAny`.
	if c.opts.no_implicit_any && len(d.props) > 0 {
		_check_circular_class_prop_inits(c, d.props[:])
	}
	for item in d.props {
		save_diags := c.diags
		if _should_suppress_diags_for_file(c, item.file_id) ||
			(c.cur_file != binder.FILE_ID_NONE && item.file_id != c.cur_file) {
			c.diags = nil
		}
		xf_guard := _enter_cross_file_budget(c, item.file_id)
		init_t := check_expr(c, item.file_id, item.value)
		pt := ct.get_regular_type(&c.store, init_t) if item.is_readonly else widen_fresh_type(c, init_t)
		_exit_cross_file_budget(c, xf_guard)
		if prop, ok := ct.object_find_prop(&c.store, ct.store_object(&c.store, inst_id), item.name); ok {
			prop.type_id = pt
		}
		c.diags = save_diags
	}
	if len(d.ctor_props) > 0 {
		_infer_class_props_from_constructor(c, inst_id, d)
	}
	for item in d.getters {
		save_diags := c.diags
		if _should_suppress_diags_for_file(c, item.file_id) ||
			(c.cur_file != binder.FILE_ID_NONE && item.file_id != c.cur_file) {
			c.diags = nil
		}
		setter_t := ct.TYPE_NONE
		if prop, has_prop := ct.object_find_prop(&c.store, ct.store_object(&c.store, inst_id), item.name); has_prop {
			if (.Set_Accessor in prop.flags) && prop.write_type_id != ct.TYPE_NONE && prop.write_type_id != ct.TYPE_ANY {
				setter_t = prop.write_type_id
			}
		}
		ret_t := _infer_function_body_return_type(c, item.file_id, item.body, false, false, setter_t)
		if setter_t != ct.TYPE_NONE && ret_t != ct.TYPE_NONE && ret_t != ct.TYPE_ERROR && ret_t != ct.TYPE_ANY {
			if !is_type_assignable_to(c, ret_t, setter_t) {
				emit_assign_error(c, item.file_id, item.span, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, ret_t, setter_t, "getter_setter_type_mismatch")
			}
		}
		if prop, ok := ct.object_find_prop(&c.store, ct.store_object(&c.store, inst_id), item.name); ok {
			prop.type_id = setter_t if setter_t != ct.TYPE_NONE else ret_t
		}
		c.diags = save_diags
	}
	for key_atom in d.unannotated_setters {
		if prop, ok := ct.object_find_prop(&c.store, ct.store_object(&c.store, inst_id), key_atom); ok {
			if (.Get_Accessor in prop.flags) && prop.write_type_id == ct.TYPE_ANY && prop.type_id != ct.TYPE_ANY && prop.type_id != ct.TYPE_NONE {
				prop.write_type_id = prop.type_id
			}
		}
	}
	// Infer `[Symbol.iterator]`/`[Symbol.asyncIterator]`/`next` methods first so non-iterator
	// methods referencing a `for-of` loop over `this` class see the finalized iterator type.
	for pass in 0 ..< 2 {
		want_iter := pass == 0
		for item in d.methods {
			if item.is_iterator != want_iter {
				continue
			}
			save_diags := c.diags
			if _should_suppress_diags_for_file(c, item.file_id) ||
				(c.cur_file != binder.FILE_ID_NONE && item.file_id != c.cur_file) {
				c.diags = nil
			}
			ctx_ret := ct.TYPE_NONE
			if item.fn != nil && item.fn.return_type == nil && item.name != str.ATOM_NONE {
				ctx_ret = _find_base_method_contextual_return(
					c,
					inst_id,
					item.name,
					.Async in item.fn.flags,
					.Generator in item.fn.flags,
				)
			}
			_finish_function_node_signature_inference(c, item.file_id, item.fn, item.sig_id, ctx_ret)
			// Invalidate cached type-variable / polymorphic-this bits because deferred inference
			// may have mutated `sig.return_type` to polymorphic `this` (D-6).
			if item.fn_obj != ct.TYPE_NONE {
				if fh := ct.store_header(&c.store, item.fn_obj); fh != nil {
					fh.object_flags -= {.Contains_Type_Variables_Computed, .Contains_Type_Variables}
				}
			}
			if ih := ct.store_header(&c.store, inst_id); ih != nil {
				ih.object_flags -= {.Polymorphic_This_Checked, .Has_Polymorphic_This, .Contains_Type_Variables_Computed, .Contains_Type_Variables}
			}
			c.diags = save_diags
		}
	}
}

@(private = "file", require_results)
_class_has_constructor_body :: proc "contextless" (cls: ^ast.Class_Node) -> bool {
	if cls == nil || cls.body == nil {
		return false
	}
	for elem in cls.body.body {
		if md, ok := elem.(^ast.Method_Definition); ok && md != nil && md.kind == .Constructor && md.value != nil && md.value.body != nil {
			return true
		}
	}
	return false
}

@(private = "package")
_populate_class_instance_members :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	mb_mark: Member_Builder_Mark,
	cls: ^ast.Class_Node,
	cls_sym: binder.Symbol_Id,
	deferred: ^_Deferred_Class_Inferences,
) {
	if cls == nil || cls.body == nil {
		return
	}
	is_ambient_cls := (.Declare in cls.flags) || _is_ambient_symbol(c, cls_sym)
	has_ctor_body := !is_ambient_cls && _class_has_constructor_body(cls)
	is_js := _is_js_file_id(c, file_id)

	for elem in cls.body.body {
		switch el in elem {
		case ^ast.Static_Block:
			continue

		case ^ast.Ts_Index_Signature:
			if el == nil || el.static || len(el.parameters) == 0 || el.parameters[0] == nil {
				continue
			}
			kt := get_type_from_type_annotation(c, file_id, el.parameters[0].type_annotation)
			if kt == ct.TYPE_NONE {
				kt = ct.TYPE_STRING
			}
			vt := get_type_from_type_annotation(c, file_id, el.type_annotation)
			if vt == ct.TYPE_NONE {
				vt = ct.TYPE_ANY
			}
			keys_one := [1]ct.Type_Id{kt}
			keys_stack: [16]ct.Type_Id = ---
			keys: []ct.Type_Id = keys_one[:]
			keys_heap := false
			if ct.store_kind(&c.store, kt) == .Union {
				if u := ct.store_union(&c.store, kt); u != nil && len(u.types) > 0 {
					keys, keys_heap = _stack_or_heap_copy(u.types, keys_stack[:], c.heap_alloc)
				}
			}
			for k in keys {
				replaced_synth := false
				for &ex_idx in c.member_builder.index_infos[mb_mark.indexes_base:] {
					if ex_idx.key_type == k && !_is_explicit_index_sig_decl(c, ex_idx.decl) {
						ex_idx = ct.Index_Info{
							key_type    = k,
							value_type  = vt,
							decl        = binder.Node_Ref{file = file_id, node = el.id},
							is_readonly = el.readonly,
						}
						replaced_synth = true
						break
					}
				}
				if !replaced_synth {
					member_builder_add_index_info(c, mb_mark, ct.Index_Info{
						key_type    = k,
						value_type  = vt,
						decl        = binder.Node_Ref{file = file_id, node = el.id},
						is_readonly = el.readonly,
					})
				}
			}
			if keys_heap {
				delete(keys, c.heap_alloc)
			}

		case ^ast.Property_Definition:
			if el == nil || (.Static in el.flags) {
				continue
			}
			if (.Computed in el.flags) && c.diags != nil {
				_check_computed_class_key_restrictions(c, file_id, el.key, cls_sym)
			}
			key_atom, key_ok, key_type := _property_key_atom_or_type(c, file_id, el.key, .Computed in el.flags)
			if !key_ok {
				if (.Computed in el.flags) && key_type != ct.TYPE_NONE && _is_entity_name_property_key(el.key) {
					pt := get_type_from_type_annotation(c, file_id, el.type_annotation)
					if pt == ct.TYPE_NONE {
						if synth_t, synth_ok := _try_synthesize_explicit_fn_field_type(c, file_id, el.value); synth_ok {
							pt = synth_t
						} else if el.value != nil {
							pt = widen_fresh_type(c, check_expr(c, file_id, el.value))
						} else {
							pt = ct.TYPE_ANY
						}
					}
					_synthesize_late_bound_index_sig(
						c,
						mb_mark,
						key_type,
						pt,
						.Optional in el.flags,
						.Readonly in el.flags,
						binder.Node_Ref{file = file_id, node = el.id},
					)
				}
				continue
			}
			pt := get_type_from_type_annotation(c, file_id, el.type_annotation)
			if pt == ct.TYPE_NONE {
				if synth_t, synth_ok := _try_synthesize_explicit_fn_field_type(c, file_id, el.value); synth_ok {
					pt = synth_t
				} else {
					pt = ct.TYPE_ANY
					if el.value != nil {
						if deferred.props.allocator.procedure == nil {
							deferred.props, _ = make([dynamic]_Deferred_Class_Prop, 0, 4, c.heap_alloc)
						}
						_, _ = append(&deferred.props, _Deferred_Class_Prop{
							file_id     = file_id,
							name        = key_atom,
							span        = el.span,
							value       = el.value,
							is_readonly = .Readonly in el.flags,
						})
					} else if has_ctor_body && !is_ambient_cls && (.Declare not_in el.flags) && (.Abstract not_in el.flags) {
						if deferred.ctor_props.allocator.procedure == nil {
							deferred.ctor_props, _ = make([dynamic]_Deferred_Ctor_Prop, 0, 4, c.heap_alloc)
						}
						_, _ = append(&deferred.ctor_props, _Deferred_Ctor_Prop{
							file_id     = file_id,
							name        = key_atom,
							span        = el.span,
							is_readonly = .Readonly in el.flags,
							is_optional = .Optional in el.flags,
						})
					} else if c.opts.no_implicit_any && !is_js && (is_ambient_cls || (.Declare in el.flags) || (.Abstract in el.flags) || !has_ctor_body) {
						if !((is_ambient_cls || (.Declare in el.flags)) && el.accessibility == .Private) {
							emit_diag(c, file_id, el.span, diag.DIAG_T_IMPLICIT_ANY, "implicit_any_member", "type annotation", atom_str(c, key_atom))
						}
					}
				}
			}
			pflags := _class_member_prop_flags(el.accessibility, el.flags, el.key)
			if _is_numeric_property_key(c, el.key, .Computed in el.flags, key_type) {
				pflags += {.Numeric_Key}
			}
			member_builder_add_prop(c, mb_mark, ct.Prop_Info{
				name    = key_atom,
				type_id = pt,
				symbol  = _node_symbol(c, file_id, el.id),
				decl    = binder.Node_Ref{file = file_id, node = el.id},
				flags   = pflags,
			})

		case ^ast.Accessor_Property:
			if el == nil || (.Static in el.flags) {
				continue
			}
			if (.Computed in el.flags) && c.diags != nil {
				_check_computed_class_key_restrictions(c, file_id, el.key, cls_sym)
			}
			key_atom, key_ok, key_type := _property_key_atom_or_type(c, file_id, el.key, .Computed in el.flags)
			if !key_ok {
				if (.Computed in el.flags) && key_type != ct.TYPE_NONE && _is_entity_name_property_key(el.key) {
					pt := get_type_from_type_annotation(c, file_id, el.type_annotation)
					if pt == ct.TYPE_NONE {
						if el.value != nil {
							pt = widen_fresh_type(c, check_expr(c, file_id, el.value))
						} else {
							pt = ct.TYPE_ANY
						}
					}
					_synthesize_late_bound_index_sig(
						c,
						mb_mark,
						key_type,
						pt,
						.Optional in el.flags,
						false,
						binder.Node_Ref{file = file_id, node = el.id},
					)
				}
				continue
			}
			pt := get_type_from_type_annotation(c, file_id, el.type_annotation)
			if pt == ct.TYPE_NONE {
				pt = ct.TYPE_ANY
				if el.value != nil {
					if deferred.props.allocator.procedure == nil {
						deferred.props, _ = make([dynamic]_Deferred_Class_Prop, 0, 4, c.heap_alloc)
					}
					_, _ = append(&deferred.props, _Deferred_Class_Prop{
						file_id     = file_id,
						name        = key_atom,
						span        = el.span,
						value       = el.value,
						is_readonly = false,
					})
				} else if has_ctor_body && !is_ambient_cls && (.Declare not_in el.flags) && (.Abstract not_in el.flags) {
					if deferred.ctor_props.allocator.procedure == nil {
						deferred.ctor_props, _ = make([dynamic]_Deferred_Ctor_Prop, 0, 4, c.heap_alloc)
					}
					_, _ = append(&deferred.ctor_props, _Deferred_Ctor_Prop{
						file_id     = file_id,
						name        = key_atom,
						span        = el.span,
						is_readonly = false,
						is_optional = .Optional in el.flags,
					})
				} else if c.opts.no_implicit_any && !is_js && (is_ambient_cls || (.Declare in el.flags) || (.Abstract in el.flags) || !has_ctor_body) {
					if !((is_ambient_cls || (.Declare in el.flags)) && el.accessibility == .Private) {
						emit_diag(c, file_id, el.span, diag.DIAG_T_IMPLICIT_ANY, "implicit_any_member", "type annotation", atom_str(c, key_atom))
					}
				}
			}
			pflags := _class_member_prop_flags(el.accessibility, el.flags, el.key)
			if _is_numeric_property_key(c, el.key, .Computed in el.flags, key_type) {
				pflags += {.Numeric_Key}
			}
			member_builder_add_prop(c, mb_mark, ct.Prop_Info{
				name    = key_atom,
				type_id = pt,
				symbol  = _node_symbol(c, file_id, el.id),
				decl    = binder.Node_Ref{file = file_id, node = el.id},
				flags   = pflags,
			})

		case ^ast.Method_Definition:
			if el == nil || (.Static in el.flags) {
				continue
			}
			if el.kind == .Constructor {
				if el.value != nil && el.value.body != nil {
					deferred.ctor_fn = el.value
					deferred.ctor_file_id = file_id
				}
				// Constructor parameter properties (`constructor(public x: number, private readonly y: string)`).
				if el.value != nil && el.value.params != nil {
					for &p in el.value.params.items {
						is_param_prop := p.accessibility != .None || (.Readonly in p.flags) || (.Override in p.flags)
						if !is_param_prop {
							continue
						}
						bi, is_bi := p.pattern.(^ast.Binding_Ident)
						if !is_bi || bi == nil {
							continue
						}
						pt := get_type_from_type_annotation(c, file_id, p.type_annotation)
						if pt == ct.TYPE_NONE {
							if p.initializer != nil {
								pt = widen_fresh_type(c, check_expr(c, file_id, p.initializer))
							} else {
								pt = ct.TYPE_ANY
							}
						}
						pflags: ct.Prop_Flags
						switch p.accessibility {
						case .Private:
							pflags += {.Private}
						case .Protected:
							pflags += {.Protected}
						case .Public, .None:
							pflags += {.Public}
						}
						if .Readonly in p.flags {
							pflags += {.Readonly}
						}
						if .Optional in p.flags {
							pflags += {.Optional}
						}
						if .Override in p.flags {
							pflags += {.Override}
						}
						key_atom := intern_str(c, bi.name)
						// Find member symbol in class members table if bound.
						mem_sym := binder.SYMBOL_ID_NONE
						if csym := binder.get_symbol(c.pb, cls_sym); csym != nil && csym.members != binder.SYMBOL_TABLE_ID_NONE {
							if ms, found := binder.symbol_table_pool_get(&c.pb.tables, csym.members, key_atom); found {
								mem_sym = binder.get_canonical_symbol(c.pb, ms)
							}
						}
						member_builder_add_prop(c, mb_mark, ct.Prop_Info{
							name    = key_atom,
							type_id = pt,
							symbol  = mem_sym,
							decl    = binder.Node_Ref{file = file_id, node = p.id},
							flags   = pflags,
						})
					}
				}
				continue
			}

			if (.Computed in el.flags) && c.diags != nil {
				_check_computed_class_key_restrictions(c, file_id, el.key, cls_sym)
			}
			if el.value != nil && c.diags != nil && !is_js {
				if (.Async in el.value.flags) && is_ambient_cls {
					emit_diag(c, file_id, el.span, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, "async_in_ambient_context")
				}
				if (.Generator in el.value.flags) && el.value.body == nil {
					if is_ambient_cls {
						emit_diag(c, file_id, el.span, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, "generator_in_ambient_context")
					} else {
						emit_diag(c, file_id, el.span, diag.DIAG_T_OVERLOAD_INCOMPATIBLE, "generator_overload_signature")
					}
				}
				if el.value.body == nil {
					_check_signature_params_no_initializers(c, file_id, el.value.params)
				}
			}
			key_atom, key_ok, key_type := _property_key_atom_or_type(c, file_id, el.key, .Computed in el.flags)
			if !key_ok || el.value == nil {
				if !key_ok && el.value != nil && (.Computed in el.flags) && key_type != ct.TYPE_NONE && _is_entity_name_property_key(el.key) {
					if el.kind == .Get {
						ret_t := get_type_from_type_annotation(c, file_id, el.value.return_type)
						if ret_t == ct.TYPE_NONE {
							ret_t = ct.TYPE_ANY
						}
						_synthesize_late_bound_index_sig(
							c,
							mb_mark,
							key_type,
							ret_t,
							.Optional in el.flags,
							true,
							binder.Node_Ref{file = file_id, node = el.id},
						)
					} else if el.kind == .Set {
						write_t := ct.TYPE_ANY
						if el.value.params != nil && len(el.value.params.items) > 0 {
							if pt := get_type_from_type_annotation(c, file_id, el.value.params.items[0].type_annotation); pt != ct.TYPE_NONE {
								write_t = pt
							}
						}
						_synthesize_late_bound_index_sig(
							c,
							mb_mark,
							key_type,
							write_t,
							.Optional in el.flags,
							false,
							binder.Node_Ref{file = file_id, node = el.id},
						)
					} else {
						sig_id := _build_signature_from_parts(
							c,
							file_id,
							el.value.id,
							el.value.type_parameters,
							el.value.this_param,
							el.value.params,
							el.value.return_type,
							true,
							false,
							el.value.body == nil,
						)
						if el.value.body != nil && (el.value.return_type == nil || is_js) {
							if deferred.methods.allocator.procedure == nil {
								deferred.methods, _ = make([dynamic]_Deferred_Class_Method, 0, 8, c.heap_alloc)
							}
							_, _ = append(&deferred.methods, _Deferred_Class_Method{
								file_id     = file_id,
								sig_id      = sig_id,
								fn          = el.value,
								is_iterator = false,
							})
						}
						if fn_obj, f_err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved}); f_err == nil {
							single_sig := [1]ct.Sig_Id{sig_id}
							_ = ct.object_freeze_members(&c.store, fn_obj, nil, single_sig[:], nil, nil, nil)
							_synthesize_late_bound_index_sig(
								c,
								mb_mark,
								key_type,
								fn_obj,
								.Optional in el.flags,
								false,
								binder.Node_Ref{file = file_id, node = el.id},
							)
						}
					}
				}
				continue
			}
			pflags := _class_member_prop_flags(el.accessibility, el.flags, el.key)
			if _is_numeric_property_key(c, el.key, .Computed in el.flags, key_type) {
				pflags += {.Numeric_Key}
			}

			if el.kind == .Get {
				ret_t := get_type_from_type_annotation(c, file_id, el.value.return_type)
				if ret_t == ct.TYPE_NONE {
					ret_t = ct.TYPE_ANY
					if deferred.getters.allocator.procedure == nil {
						deferred.getters, _ = make([dynamic]_Deferred_Class_Getter, 0, 4, c.heap_alloc)
					}
					_, _ = append(&deferred.getters, _Deferred_Class_Getter{
						file_id = file_id,
						name    = key_atom,
						span    = el.span,
						body    = el.value.body,
					})
				}
				if existing, ok := member_builder_find_prop(c, mb_mark, key_atom); ok {
					existing.type_id = ret_t
					existing.flags += {.Get_Accessor}
					if .Set_Accessor in existing.flags {
						existing.flags -= {.Readonly}
					}
				} else {
					member_builder_add_prop(c, mb_mark, ct.Prop_Info{
						name    = key_atom,
						type_id = ret_t,
						symbol  = _node_symbol(c, file_id, el.id),
						decl    = binder.Node_Ref{file = file_id, node = el.id},
						flags   = pflags | {.Get_Accessor, .Readonly},
					})
				}
				continue
			}

			if el.kind == .Set {
				write_t := ct.TYPE_ANY
				has_param_ann := false
				if el.value.params != nil && len(el.value.params.items) > 0 {
					if pt := get_type_from_type_annotation(c, file_id, el.value.params.items[0].type_annotation); pt != ct.TYPE_NONE {
						write_t = pt
						has_param_ann = true
					}
				}
				if existing, ok := member_builder_find_prop(c, mb_mark, key_atom); ok {
					if !has_param_ann && (.Get_Accessor in existing.flags) && existing.type_id != ct.TYPE_ANY && existing.type_id != ct.TYPE_NONE {
						write_t = existing.type_id
					}
					existing.write_type_id = write_t
					existing.flags += {.Set_Accessor}
					existing.flags -= {.Readonly}
					if !has_param_ann {
						if deferred.unannotated_setters.allocator.procedure == nil {
							deferred.unannotated_setters, _ = make([dynamic]str.Atom, 0, 4, c.heap_alloc)
						}
						_, _ = append(&deferred.unannotated_setters, key_atom)
					}
				} else {
					member_builder_add_prop(c, mb_mark, ct.Prop_Info{
						name          = key_atom,
						type_id       = write_t,
						write_type_id = write_t,
						symbol        = _node_symbol(c, file_id, el.id),
						decl          = binder.Node_Ref{file = file_id, node = el.id},
						flags         = pflags | {.Set_Accessor},
					})
					if !has_param_ann {
						if deferred.unannotated_setters.allocator.procedure == nil {
							deferred.unannotated_setters, _ = make([dynamic]str.Atom, 0, 4, c.heap_alloc)
						}
						_, _ = append(&deferred.unannotated_setters, key_atom)
					}
				}
				continue
			}

			// Regular / overloaded class method.
			// Skip implementation body immediately when overload signatures already exist!
			if existing, ok := member_builder_find_prop(c, mb_mark, key_atom); ok && (.Method in existing.flags) {
				if el.value.body != nil {
					continue
				}
				existing_type_id := existing.type_id
				sig_id := _build_signature_from_parts(
					c,
					file_id,
					el.value.id,
					el.value.type_parameters,
					el.value.this_param,
					el.value.params,
					el.value.return_type,
					true,
					false,
					true,
				)
				if ct.store_object(&c.store, existing_type_id) != nil {
					_ = ct.object_add_call_sig(&c.store, existing_type_id, sig_id)
				}
				continue
			}

			sig_id := _build_signature_from_parts(
				c,
				file_id,
				el.value.id,
				el.value.type_parameters,
				el.value.this_param,
				el.value.params,
				el.value.return_type,
				true,
				false,
				el.value.body == nil,
			)
			if c.diags != nil && !is_js {
				_check_fn_explicit_return_rules(c, file_id, el.value, sig_id)
			}
			fn_obj, f_err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
			if f_err != nil {
				continue
			}
			single_sig := [1]ct.Sig_Id{sig_id}
			_ = ct.object_freeze_members(&c.store, fn_obj, nil, single_sig[:], nil, nil, nil)
			if el.value.body != nil && (el.value.return_type == nil || _is_js_file_id(c, file_id)) {
				if deferred.methods.allocator.procedure == nil {
					deferred.methods, _ = make([dynamic]_Deferred_Class_Method, 0, 8, c.heap_alloc)
				}
				_, _ = append(&deferred.methods, _Deferred_Class_Method{
					file_id     = file_id,
					name        = key_atom,
					fn_obj      = fn_obj,
					sig_id      = sig_id,
					fn          = el.value,
					is_iterator = _is_iterator_method_key(c, key_atom, el.key, .Computed in el.flags),
				})
			}
			_, is_priv_method := el.key.(^ast.Private_Ident)
			m_flags := pflags | {.Method, .Readonly} if is_priv_method else pflags | {.Method}
			member_builder_add_prop(c, mb_mark, ct.Prop_Info{
				name    = key_atom,
				type_id = fn_obj,
				symbol  = _node_symbol(c, file_id, el.id),
				decl    = binder.Node_Ref{file = file_id, node = el.id},
				flags   = m_flags,
			})
		}
	}
}

@(private = "file")
_set_or_add_ctor_prop :: proc(c: ^Checker, ctor_obj_id: ct.Type_Id, info: ct.Prop_Info) {
	if existing, ok := ct.object_find_prop(&c.store, ct.store_object(&c.store, ctor_obj_id), info.name); ok {
		existing^ = info
		return
	}
	_ = ct.object_add_prop(&c.store, ctor_obj_id, info)
}

@(private = "file", require_results)
_try_synthesize_explicit_fn_field_type :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	init: ast.Expr,
) -> (ct.Type_Id, bool) {
	if init == nil {
		return ct.TYPE_NONE, false
	}
	unw := ast.expr_without_parens(init)
	#partial switch fn in unw {
	case ^ast.Arrow_Function_Expr:
		if fn == nil || fn.return_type == nil {
			return ct.TYPE_NONE, false
		}
		if fn.params != nil {
			for &p in fn.params.items {
				if p.type_annotation == nil && p.initializer == nil {
					return ct.TYPE_NONE, false
				}
			}
			if fn.params.rest != nil && fn.params.rest.type_annotation == nil {
				return ct.TYPE_NONE, false
			}
		}
		obj_id, err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
		if err != nil {
			return ct.TYPE_NONE, false
		}
		sig_id := _build_signature_from_parts(
			c,
			file_id,
			fn.id,
			fn.type_parameters,
			nil,
			fn.params,
			fn.return_type,
			false,
			false,
		)
		single_sig := [1]ct.Sig_Id{sig_id}
		_ = ct.object_freeze_members(&c.store, obj_id, nil, single_sig[:], nil, nil, nil)
		return obj_id, true

	case ^ast.Function_Node:
		if fn == nil || fn.return_type == nil {
			return ct.TYPE_NONE, false
		}
		if fn.params != nil {
			for &p in fn.params.items {
				if p.type_annotation == nil && p.initializer == nil {
					return ct.TYPE_NONE, false
				}
			}
			if fn.params.rest != nil && fn.params.rest.type_annotation == nil {
				return ct.TYPE_NONE, false
			}
		}
		obj_id, err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
		if err != nil {
			return ct.TYPE_NONE, false
		}
		sig_id := _build_signature_from_parts(
			c,
			file_id,
			fn.id,
			fn.type_parameters,
			fn.this_param,
			fn.params,
			fn.return_type,
			false,
			false,
		)
		single_sig := [1]ct.Sig_Id{sig_id}
		_ = ct.object_freeze_members(&c.store, obj_id, nil, single_sig[:], nil, nil, nil)
		return obj_id, true
	}
	return ct.TYPE_NONE, false
}

@(private = "file", require_results)
_class_has_explicit_ctor :: proc "contextless" (cls: ^ast.Class_Node) -> bool {
	if cls == nil || cls.body == nil {
		return false
	}
	for elem in cls.body.body {
		if md, is_md := elem.(^ast.Method_Definition); is_md && md != nil && md.kind == .Constructor {
			return true
		}
	}
	return false
}

@(private = "package", require_results)
_build_class_constructor_type :: proc(c: ^Checker, sym: ^binder.Check_Symbol) -> ct.Type_Id {
	// Find primary Class_Node declaration first so circular heritage cycles with inherited
	// constructors can return a deferred (lazy) constructor shell until heritage unwinds.
	cls: ^ast.Class_Node
	cls_it := binder.symbol_decl_iter(c.pb, sym)
	for ref in binder.symbol_decl_next(&cls_it) {
		f := binder.get_file(c.pb, ref.file)
		if f == nil || int(ref.node) >= len(f.nodes) {
			continue
		}
		if cn, ok := f.nodes[ref.node].(^ast.Class_Node); ok && cn != nil {
			cls = cn
			break
		}
	}
	if cls != nil && cls.super_class != nil && !_class_has_explicit_ctor(cls) && _is_in_heritage_stack(c, sym.id) {
		ctor_obj_id, err := ct.make_object_type(&c.store, {.Anonymous, .Is_Constructor_Type, .Base_Types_Resolved}, sym.id, sym.name)
		if err != nil {
			return ct.TYPE_ERROR
		}
		c.symbol_types[sym.id] = ctor_obj_id
		// If class is merged with a namespace (`class Service extends ServiceBase<typeof Service.Base> {}
		// namespace Service { export const Base = ... }`), expose namespace exports on the deferred shell
		// immediately so heritage type arguments referencing `typeof Service.Base` resolve cleanly!
		if (sym.flags & binder.SYMBOL_MODULE_MASK) != {} && sym.exports != binder.SYMBOL_TABLE_ID_NONE {
			_populate_merged_namespace_exports(c, ctor_obj_id, sym.exports, true)
		}
		return ctor_obj_id
	}

	ctor_obj_id, err := ct.make_object_type(&c.store, {.Anonymous, .Is_Constructor_Type, .Members_Resolved, .Base_Types_Resolved}, sym.id, sym.name)
	if err != nil {
		return ct.TYPE_ERROR
	}
	// Pre-cache constructor shell BEFORE resolving `super_class` so merged class+namespace
	// hierarchies (`class Stream {}; namespace Stream { class Duplex extends Stream {}; }`
	// checked bottom-up from `Duplex`) do not trigger false `T3157 circular_type` when
	// `Stream`'s namespace exports reference `Duplex`!
	c.symbol_types[sym.id] = ctor_obj_id
	return _populate_class_constructor_type(c, sym, ctor_obj_id)
}

@(private = "package", require_results)
_populate_class_constructor_type :: proc(c: ^Checker, sym: ^binder.Check_Symbol, ctor_obj_id: ct.Type_Id) -> ct.Type_Id {
	inst_type := get_declared_type_of_symbol(c, sym.id)

	// Find primary Class_Node declaration.
	cls: ^ast.Class_Node
	cls_file := binder.FILE_ID_NONE
	cls_it := binder.symbol_decl_iter(c.pb, sym)
	for ref in binder.symbol_decl_next(&cls_it) {
		f := binder.get_file(c.pb, ref.file)
		if f == nil || int(ref.node) >= len(f.nodes) {
			continue
		}
		if cn, ok := f.nodes[ref.node].(^ast.Class_Node); ok && cn != nil {
			cls = cn
			cls_file = ref.file
			break
		}
	}
	if cls == nil {
		return ctor_obj_id
	}

	save_diags := c.diags
	if _should_suppress_diags_for_file(c, cls_file) {
		c.diags = nil
	}
	defer c.diags = save_diags

	is_abstract := .Abstract in cls.flags
	inst_obj := ct.store_object(&c.store, inst_type)
	// `ct.object_type_params` is an immutable arena-backed Type_List slice; slice past any
	// captured outer type parameters so constructor signatures & TS2302 only see own params!
	all_cls_tparams := ct.object_type_params(&c.store, inst_obj)
	outer_tp_count := int(inst_obj.outer_type_param_count) if inst_obj != nil else 0
	cls_tparams := all_cls_tparams[outer_tp_count:] if outer_tp_count <= len(all_cls_tparams) else nil

	has_explicit_ctor := false
	mb_mark := member_builder_push(c)

	// Phase 1: Collect explicit `constructor` signatures FIRST (without evaluating static initializers).
	if cls.body != nil {
		ctor_acc_seen := false
		ctor_acc_expected := ast.Ts_Accessibility.Public
		for elem in cls.body.body {
			el, is_md := elem.(^ast.Method_Definition)
			if !is_md || el == nil || el.value == nil || el.kind != .Constructor {
				continue
			}
			if c.diags != nil && !_is_js_file_id(c, cls_file) {
				eff_acc := el.accessibility if el.accessibility != .None else ast.Ts_Accessibility.Public
				if !ctor_acc_seen {
					ctor_acc_seen = true
					ctor_acc_expected = eff_acc
				} else if eff_acc != ctor_acc_expected {
					emit_diag(c, cls_file, el.span, diag.DIAG_T_OVERLOAD_INCOMPATIBLE, "constructor_overload_accessibility")
				}
				if el.value.body == nil {
					_check_signature_params_no_initializers(c, cls_file, el.value.params)
				}
			}
			has_explicit_ctor = true
			sig_id := _build_signature_from_parts(
				c,
				cls_file,
				el.id,
				nil,
				nil,
				el.value.params,
				nil,
				false,
				is_abstract,
				el.value.body == nil,
			)
			if sig := ct.store_signature(&c.store, sig_id); sig != nil {
				sig.return_type = inst_type
				if len(cls_tparams) > 0 {
					_ = ct.store_signature_set_type_params(&c.store, sig_id, cls_tparams)
				}
			}
			member_builder_add_construct_sig(c, mb_mark, sig_id)
		}
	}

	// Inherit base class construct signatures & static properties (and generic mixin intersection).
	mixin_base_tp := ct.TYPE_NONE
	if cls.super_class != nil {
		base_ctor_t := check_expr(c, cls_file, cls.super_class)
		if ct.store_kind(&c.store, base_ctor_t) == .Type_Parameter {
			mixin_base_tp = base_ctor_t
			base_inst_t := _make_mixin_instance_type(c, base_ctor_t)
			ret_inst_t, _ := ct.make_intersection2(&c.store, inst_type, base_inst_t)
			if has_explicit_ctor {
				for sid in c.member_builder.construct_sigs[mb_mark.ctors_base:] {
					if sig := ct.store_signature(&c.store, sid); sig != nil {
						sig.return_type = ret_inst_t
					}
				}
			} else {
				inherited_ctor := false
				eff_base := get_base_constraint_type(c, base_ctor_t)
				sbuf: _Sig_Buf
				defer _sig_buf_destroy(&sbuf)
				_collect_signatures_buf(c, eff_base, true, &sbuf)
				for bsig_id in _sig_buf_slice(&sbuf) {
					if bsig := ct.store_signature(&c.store, bsig_id); bsig != nil {
						derived_sig := bsig^
						derived_sig.decl = binder.NODE_REF_NONE
						derived_sig.target = ct.SIG_ID_NONE
						derived_sig.mapper = ct.MAPPER_ID_NONE
						derived_sig.return_type = ret_inst_t
						derived_sig.is_abstract = is_abstract
						if len(cls_tparams) > 0 {
							derived_sig.type_params = cls_tparams
						}
						new_sid, _ := ct.store_add_signature(&c.store, derived_sig)
						member_builder_add_construct_sig(c, mb_mark, new_sid)
						inherited_ctor = true
					}
				}
				if !inherited_ctor {
					rest_params := [1]ct.Param_Info{{
						name    = intern_str(c, "args"),
						type_id = make_array_type(c, ct.TYPE_ANY, false),
						is_rest = true,
					}}
					def_sig, _ := ct.store_add_signature(&c.store, ct.Signature{
						type_params = cls_tparams,
						params      = rest_params[:],
						return_type = ret_inst_t,
						has_rest    = true,
						is_abstract = is_abstract,
					})
					member_builder_add_construct_sig(c, mb_mark, def_sig)
				}
			}
		} else if ct.store_kind(&c.store, base_ctor_t) == .Object && base_ctor_t != ctor_obj_id {
			ensure_object_members_resolved(c, base_ctor_t)
			bobj := ct.store_object(&c.store, base_ctor_t)
			if bobj != nil {
				// Snapshot props and construct signatures before mutating store pools.
				bprops_stack: [16]ct.Prop_Info = ---
				bprops, bprops_heap := _stack_or_heap_copy(ct.object_props(&c.store, bobj), bprops_stack[:], c.heap_alloc)
				defer if bprops_heap {
					delete(bprops, c.heap_alloc)
				}
				bsigs_stack: [8]ct.Sig_Id = ---
				bsigs, bsigs_heap := _stack_or_heap_copy(ct.object_construct_sigs(&c.store, bobj), bsigs_stack[:], c.heap_alloc)
				defer if bsigs_heap {
					delete(bsigs, c.heap_alloc)
				}
				bidxs_stack: [4]ct.Index_Info = ---
				bidxs, bidxs_heap := _stack_or_heap_copy(ct.object_index_infos(&c.store, bobj), bidxs_stack[:], c.heap_alloc)
				defer if bidxs_heap {
					delete(bidxs, c.heap_alloc)
				}
				// Inherit static props & static index signatures from base constructor (own static props overwrite below).
				for p in bprops {
					if _, exists := member_builder_find_prop(c, mb_mark, p.name); !exists {
						ip := p
						ip.flags += {.Inherited}
						member_builder_push_prop_unique(c, ip)
					}
				}
				for ii in bidxs {
					member_builder_add_index_info(c, mb_mark, ii, true)
				}
				if !has_explicit_ctor {
					// Only instantiate inherited constructor parameters when at least one base
					// construct signature actually has BOTH type parameters AND formal parameters!
					needs_param_inst := false
					for bsig_id in bsigs {
						if bsig := ct.store_signature(&c.store, bsig_id); bsig != nil && len(bsig.type_params) > 0 && len(bsig.params) > 0 {
							needs_param_inst = true
							break
						}
					}

					super_args_stack: [8]ct.Type_Id = ---
					super_args: []ct.Type_Id
					super_args_heap := false
					if needs_param_inst && cls.super_type_arguments != nil && len(cls.super_type_arguments.params) > 0 {
						n_super := len(cls.super_type_arguments.params)
						super_args, super_args_heap = _stack_or_heap_alloc(ct.Type_Id, super_args_stack[:], n_super, c.heap_alloc)
						if len(super_args) != n_super {
							if super_args_heap {
								delete(super_args, c.heap_alloc)
								super_args_heap = false
							}
							super_args = nil
							c.oom = true
						} else {
							for ta, ti in cls.super_type_arguments.params {
								super_args[ti] = get_type_from_type_node(c, cls_file, ta)
							}
						}
					}
					defer if super_args_heap {
						delete(super_args, c.heap_alloc)
					}

					for bsig_id in bsigs {
						if bsig := ct.store_signature(&c.store, bsig_id); bsig != nil {
							derived_sig := bsig^
							inst_p_stack: [8]ct.Param_Info = ---
							inst_params: []ct.Param_Info
							inst_params_heap := false
							if needs_param_inst && len(bsig.type_params) > 0 && len(bsig.params) > 0 {
								tp_count := len(bsig.type_params)
								b_tps_stack: [8]ct.Type_Id = ---
								b_tps, b_tps_heap := _stack_or_heap_copy(bsig.type_params, b_tps_stack[:], c.heap_alloc)
								b_args_stack: [8]ct.Type_Id = ---
								b_args, b_args_heap := _stack_or_heap_alloc(ct.Type_Id, b_args_stack[:], tp_count, c.heap_alloc)
								if len(b_tps) == tp_count && len(b_args) == tp_count {
									for i in 0 ..< tp_count {
										if i < len(super_args) {
											b_args[i] = super_args[i]
										} else if tpd := ct.store_type_param(&c.store, b_tps[i]); tpd != nil && tpd.default_type != ct.TYPE_NONE {
											b_args[i] = tpd.default_type
										} else {
											b_args[i] = ct.TYPE_ANY
										}
									}
									if smapper, m_err := ct.make_array_mapper(&c.store, b_tps, b_args); m_err == nil && smapper != ct.MAPPER_ID_NONE {
										// Instantiate only parameter types (return_type and type_params are overwritten below).
										n_params := len(ct.store_signature(&c.store, bsig_id).params)
										inst_params, inst_params_heap = _stack_or_heap_alloc(ct.Param_Info, inst_p_stack[:], n_params, c.heap_alloc)
										if len(inst_params) == n_params {
											for pi in 0 ..< n_params {
												pinfo := ct.store_signature(&c.store, bsig_id).params[pi]
												pinfo.type_id = instantiate_type(c, pinfo.type_id, smapper)
												inst_params[pi] = pinfo
											}
											derived_sig.params = inst_params
										}
									}
								}
								if b_tps_heap {
									delete(b_tps, c.heap_alloc)
								}
								if b_args_heap {
									delete(b_args, c.heap_alloc)
								}
							}
							derived_sig.decl = binder.NODE_REF_NONE
							derived_sig.target = ct.SIG_ID_NONE
							derived_sig.mapper = ct.MAPPER_ID_NONE
							derived_sig.return_type = inst_type
							derived_sig.is_abstract = is_abstract
							derived_sig.type_params = cls_tparams
							new_sid, _ := ct.store_add_signature(&c.store, derived_sig)
							if inst_params_heap {
								delete(inst_params, c.heap_alloc)
							}
							member_builder_add_construct_sig(c, mb_mark, new_sid)
						}
					}
				}
			}
		} else if ct.store_kind(&c.store, base_ctor_t) == .Intersection {
			// Inherit static properties, static index signatures, and construct signatures from
			// intersection mixin constructors (`Mixin(ConcreteBase)`, `typeof M1 & typeof C1`, etc.).
			if inter := ct.store_intersection(&c.store, base_ctor_t); inter != nil && len(inter.types) > 0 {
				m_stack: [8]ct.Type_Id = ---
				members, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
				defer if m_heap {
					delete(members, c.heap_alloc)
				}
				for m in members {
					em := get_base_constraint_type(c, m) if ct.store_kind(&c.store, m) == .Type_Parameter else m
					if ct.store_kind(&c.store, em) != .Object || em == ctor_obj_id {
						continue
					}
					ensure_object_members_resolved(c, em)
					mobj := ct.store_object(&c.store, em)
					if mobj == nil {
						continue
					}
					mp_stack: [16]ct.Prop_Info = ---
					mprops, mp_heap := _stack_or_heap_copy(ct.object_props(&c.store, mobj), mp_stack[:], c.heap_alloc)
					for p in mprops {
						if _, exists := member_builder_find_prop(c, mb_mark, p.name); !exists {
							ip := p
							ip.flags += {.Inherited}
							member_builder_push_prop_unique(c, ip)
						}
					}
					if mp_heap {
						delete(mprops, c.heap_alloc)
					}
					mi_stack: [4]ct.Index_Info = ---
					midxs, mi_heap := _stack_or_heap_copy(ct.object_index_infos(&c.store, mobj), mi_stack[:], c.heap_alloc)
					for ii in midxs {
						member_builder_add_index_info(c, mb_mark, ii, true)
					}
					if mi_heap {
						delete(midxs, c.heap_alloc)
					}
				}
				if !has_explicit_ctor {
					sbuf: _Sig_Buf
					defer _sig_buf_destroy(&sbuf)
					_collect_signatures_buf(c, base_ctor_t, true, &sbuf)
					for bsig_id in _sig_buf_slice(&sbuf) {
						if bsig := ct.store_signature(&c.store, bsig_id); bsig != nil {
							derived_sig := bsig^
							derived_sig.decl = binder.NODE_REF_NONE
							derived_sig.target = ct.SIG_ID_NONE
							derived_sig.mapper = ct.MAPPER_ID_NONE
							derived_sig.return_type = inst_type
							derived_sig.is_abstract = is_abstract
							derived_sig.type_params = cls_tparams
							new_sid, _ := ct.store_add_signature(&c.store, derived_sig)
							member_builder_add_construct_sig(c, mb_mark, new_sid)
						}
					}
				}
			}
		}
	}

	if len(c.member_builder.construct_sigs[mb_mark.ctors_base:]) == 0 {
		def_sig, _ := ct.store_add_signature(&c.store, ct.Signature{
			type_params = cls_tparams,
			return_type = inst_type,
			is_abstract = is_abstract,
		})
		member_builder_add_construct_sig(c, mb_mark, def_sig)
	}

	// Merged `declare function Foo(...); declare class Foo { ... }` (`classFunctionMerging.ts`):
	// attach all merged function call signatures onto the class constructor type.
	if .Function in sym.flags {
		has_fn_overloads := false
		ov_it := binder.symbol_decl_iter(c.pb, sym)
		for ref in binder.symbol_decl_next(&ov_it) {
			f := binder.get_file(c.pb, ref.file)
			if f == nil || int(ref.node) >= len(f.nodes) {
				continue
			}
			if fn, ok := f.nodes[ref.node].(^ast.Function_Node); ok && fn != nil && fn.body == nil {
				has_fn_overloads = true
				break
			}
		}
		fn_it := binder.symbol_decl_iter(c.pb, sym)
		for ref in binder.symbol_decl_next(&fn_it) {
			f := binder.get_file(c.pb, ref.file)
			if f == nil || int(ref.node) >= len(f.nodes) {
				continue
			}
			fn, ok := f.nodes[ref.node].(^ast.Function_Node)
			if !ok || fn == nil {
				continue
			}
			if has_fn_overloads && fn.body != nil {
				continue
			}
			csig_id := _build_signature_from_parts(
				c,
				ref.file,
				fn.id,
				fn.type_parameters,
				fn.this_param,
				fn.params,
				fn.return_type,
				false,
				false,
				fn.body == nil,
			)
			if fn.body != nil && (fn.return_type == nil || _is_js_file_id(c, ref.file)) {
				_finish_function_node_signature_inference(c, ref.file, fn, csig_id)
			}
			member_builder_add_call_sig(c, mb_mark, csig_id)
		}
	}

	member_builder_freeze(c, ctor_obj_id, mb_mark)
	member_builder_pop(c, mb_mark)

	// Cache the constructor type BEFORE evaluating static member initializers / methods so
	// self-referencing factories (`static create = (issues) => new ZodError(issues)`) resolve
	// cleanly to `ctor_obj_id` with full `construct_sigs` and zero bogus `T3157 circular_type`!
	final_ctor_t := ctor_obj_id
	if mixin_base_tp != ct.TYPE_NONE {
		final_ctor_t, _ = ct.make_intersection2(&c.store, ctor_obj_id, mixin_base_tp)
	}
	c.symbol_types[sym.id] = final_ctor_t

	// Phase 2 (2-pass): Register ALL static member shells, annotated types, static index
	// signatures, and getter/setter pairs BEFORE evaluating static field initializers,
	// unannotated static getter bodies, and unannotated static method bodies so forward
	// static references (`static s = C.#method()`, `static get #f() { A.#x = 1; }`, etc.)
	// resolve cleanly!
	// Elevate `members_resolving_depth` across Phase 2 (and flush `prop_lookup_cache` on exit)
	// so provisional `TYPE_ANY` static shells are never cached into `prop_lookup_cache` before
	// Pass 2B, `prototype`, and merged namespace exports finish mutating `ctor_obj_id`.
	save_cls := c.cur_class_sym
	save_this := c.cur_this_type
	c.cur_class_sym = sym.id
	c.cur_this_type = final_ctor_t
	c.members_resolving_depth += 1
	defer {
		c.cur_class_sym = save_cls
		c.cur_this_type = save_this
		c.members_resolving_depth -= 1
		_invalidate_prop_lookup_cache(c)
	}

	if cls.body != nil {
		_Deferred_Static_Prop :: struct {
			name:        str.Atom,
			span:        sp.Span,
			value:       ast.Expr,
			is_readonly: bool,
		}
		_Deferred_Static_Getter :: struct {
			name: str.Atom,
			span: sp.Span,
			body: ^ast.Function_Body,
		}
		_Deferred_Static_Method :: struct {
			span:   sp.Span,
			sig_id: ct.Sig_Id,
			fn:     ^ast.Function_Node,
		}
		def_props: [dynamic]_Deferred_Static_Prop
		def_getters: [dynamic]_Deferred_Static_Getter
		def_methods: [dynamic]_Deferred_Static_Method
		unannotated_setters: [dynamic]str.Atom
		defer {
			if def_props.allocator.procedure != nil { delete(def_props) }
			if def_getters.allocator.procedure != nil { delete(def_getters) }
			if def_methods.allocator.procedure != nil { delete(def_methods) }
			if unannotated_setters.allocator.procedure != nil { delete(unannotated_setters) }
		}

		// Pass 2A: Register all static index signatures, field/accessor/method shells & explicit types.
		for elem in cls.body.body {
			switch el in elem {
			case ^ast.Static_Block:
				// Checked in Pass 2B after all static shells are registered.

			case ^ast.Ts_Index_Signature:
				if el == nil || !el.static || len(el.parameters) == 0 || el.parameters[0] == nil {
					continue
				}
				kt := get_type_from_type_annotation(c, cls_file, el.parameters[0].type_annotation)
				if kt == ct.TYPE_NONE {
					kt = ct.TYPE_STRING
				}
				vt := get_type_from_type_annotation(c, cls_file, el.type_annotation)
				if vt == ct.TYPE_NONE {
					vt = ct.TYPE_ANY
				}
				if len(cls_tparams) > 0 {
					if _type_refs_any_type_param(c, kt, cls_tparams, 0) || _type_refs_any_type_param(c, vt, cls_tparams, 0) {
						emit_diag(c, cls_file, el.span, diag.DIAG_T_INVALID_TYPE_PARAM, "static_member_class_tparam")
					}
				}
				keys_one := [1]ct.Type_Id{kt}
				keys_stack: [16]ct.Type_Id = ---
				keys: []ct.Type_Id = keys_one[:]
				keys_heap := false
				if ct.store_kind(&c.store, kt) == .Union {
					if u := ct.store_union(&c.store, kt); u != nil && len(u.types) > 0 {
						keys, keys_heap = _stack_or_heap_copy(u.types, keys_stack[:], c.heap_alloc)
					}
				}
				for k in keys {
					new_ii := ct.Index_Info{
						key_type    = k,
						value_type  = vt,
						decl        = binder.Node_Ref{file = cls_file, node = el.id},
						is_readonly = el.readonly,
					}
					// Own static index signature overrides any inherited base static index signature of the same key type.
					updated_ii := false
					if ctor_o := ct.store_object(&c.store, ctor_obj_id); ctor_o != nil {
						for &existing_ii in ct.object_index_infos(&c.store, ctor_o) {
							if existing_ii.key_type == k {
								existing_ii = new_ii
								updated_ii = true
								break
							}
						}
					}
					if !updated_ii {
						_ = ct.object_add_index_info(&c.store, ctor_obj_id, new_ii, true)
					}
				}
				if keys_heap {
					delete(keys, c.heap_alloc)
				}

			case ^ast.Property_Definition:
				if el == nil || (.Static not_in el.flags) {
					continue
				}
				key_atom, key_ok := _property_key_atom(c, cls_file, el.key, .Computed in el.flags)
				if !key_ok {
					continue
				}
				pt := get_type_from_type_annotation(c, cls_file, el.type_annotation)
				if pt == ct.TYPE_NONE {
					if synth_t, synth_ok := _try_synthesize_explicit_fn_field_type(c, cls_file, el.value); synth_ok {
						pt = synth_t
						if len(cls_tparams) > 0 && _type_refs_any_type_param(c, pt, cls_tparams, 0) {
							emit_diag(c, cls_file, el.span, diag.DIAG_T_INVALID_TYPE_PARAM, "static_member_class_tparam")
						}
					} else {
						pt = ct.TYPE_ANY
						if el.value != nil {
							if def_props.allocator.procedure == nil {
								def_props, _ = make([dynamic]_Deferred_Static_Prop, 0, 4, c.heap_alloc)
							}
							_, _ = append(&def_props, _Deferred_Static_Prop{
								name        = key_atom,
								span        = el.span,
								value       = el.value,
								is_readonly = .Readonly in el.flags,
							})
						}
					}
				} else if len(cls_tparams) > 0 && _type_refs_any_type_param(c, pt, cls_tparams, 0) {
					emit_diag(c, cls_file, el.span, diag.DIAG_T_INVALID_TYPE_PARAM, "static_member_class_tparam")
				}
				pflags := _class_member_prop_flags(el.accessibility, el.flags, el.key)
				_set_or_add_ctor_prop(c, ctor_obj_id, ct.Prop_Info{
					name    = key_atom,
					type_id = pt,
					symbol  = _node_symbol(c, cls_file, el.id),
					decl    = binder.Node_Ref{file = cls_file, node = el.id},
					flags   = pflags,
				})

			case ^ast.Accessor_Property:
				if el == nil || (.Static not_in el.flags) {
					continue
				}
				key_atom, key_ok := _property_key_atom(c, cls_file, el.key, .Computed in el.flags)
				if !key_ok {
					continue
				}
				pt := get_type_from_type_annotation(c, cls_file, el.type_annotation)
				if pt == ct.TYPE_NONE {
					pt = ct.TYPE_ANY
					if el.value != nil {
						if def_props.allocator.procedure == nil {
							def_props, _ = make([dynamic]_Deferred_Static_Prop, 0, 4, c.heap_alloc)
						}
						_, _ = append(&def_props, _Deferred_Static_Prop{
							name        = key_atom,
							span        = el.span,
							value       = el.value,
							is_readonly = false,
						})
					}
				} else if len(cls_tparams) > 0 && _type_refs_any_type_param(c, pt, cls_tparams, 0) {
					emit_diag(c, cls_file, el.span, diag.DIAG_T_INVALID_TYPE_PARAM, "static_member_class_tparam")
				}
				pflags := _class_member_prop_flags(el.accessibility, el.flags, el.key)
				_set_or_add_ctor_prop(c, ctor_obj_id, ct.Prop_Info{
					name    = key_atom,
					type_id = pt,
					symbol  = _node_symbol(c, cls_file, el.id),
					decl    = binder.Node_Ref{file = cls_file, node = el.id},
					flags   = pflags,
				})

			case ^ast.Method_Definition:
				if el == nil || el.value == nil || el.kind == .Constructor || (.Static not_in el.flags) {
					continue
				}
				key_atom, key_ok := _property_key_atom(c, cls_file, el.key, .Computed in el.flags)
				if !key_ok {
					continue
				}
				pflags := _class_member_prop_flags(el.accessibility, el.flags, el.key)
				if el.kind == .Get {
					ret_t := get_type_from_type_annotation(c, cls_file, el.value.return_type)
					if ret_t == ct.TYPE_NONE {
						ret_t = ct.TYPE_ANY
						if el.value.body != nil {
							if def_getters.allocator.procedure == nil {
								def_getters, _ = make([dynamic]_Deferred_Static_Getter, 0, 4, c.heap_alloc)
							}
							_, _ = append(&def_getters, _Deferred_Static_Getter{
								name = key_atom,
								span = el.span,
								body = el.value.body,
							})
						}
					} else if len(cls_tparams) > 0 && _type_refs_any_type_param(c, ret_t, cls_tparams, 0) {
						emit_diag(c, cls_file, el.span, diag.DIAG_T_INVALID_TYPE_PARAM, "static_member_class_tparam")
					}
					if existing, ok := ct.object_find_prop(&c.store, ct.store_object(&c.store, ctor_obj_id), key_atom); ok && (.Inherited not_in existing.flags) && (.Set_Accessor in existing.flags) {
						existing.type_id = ret_t
						existing.flags |= pflags | {.Get_Accessor}
						existing.flags -= {.Readonly}
					} else {
						_set_or_add_ctor_prop(c, ctor_obj_id, ct.Prop_Info{
							name    = key_atom,
							type_id = ret_t,
							symbol  = _node_symbol(c, cls_file, el.id),
							decl    = binder.Node_Ref{file = cls_file, node = el.id},
							flags   = pflags | {.Get_Accessor, .Readonly},
						})
					}
					continue
				}

				if el.kind == .Set {
					write_t := ct.TYPE_ANY
					has_param_ann := false
					if el.value.params != nil && len(el.value.params.items) > 0 {
						if pt := get_type_from_type_annotation(c, cls_file, el.value.params.items[0].type_annotation); pt != ct.TYPE_NONE {
							write_t = pt
							has_param_ann = true
						}
					}
					if len(cls_tparams) > 0 && _type_refs_any_type_param(c, write_t, cls_tparams, 0) {
						emit_diag(c, cls_file, el.span, diag.DIAG_T_INVALID_TYPE_PARAM, "static_member_class_tparam")
					}
					if existing, ok := ct.object_find_prop(&c.store, ct.store_object(&c.store, ctor_obj_id), key_atom); ok && (.Inherited not_in existing.flags) && (.Get_Accessor in existing.flags) {
						if !has_param_ann && existing.type_id != ct.TYPE_ANY && existing.type_id != ct.TYPE_NONE {
							write_t = existing.type_id
						}
						existing.write_type_id = write_t
						existing.flags |= pflags | {.Set_Accessor}
						existing.flags -= {.Readonly}
						if !has_param_ann {
							if unannotated_setters.allocator.procedure == nil {
								unannotated_setters, _ = make([dynamic]str.Atom, 0, 4, c.heap_alloc)
							}
							_, _ = append(&unannotated_setters, key_atom)
						}
					} else {
						_set_or_add_ctor_prop(c, ctor_obj_id, ct.Prop_Info{
							name          = key_atom,
							type_id       = write_t,
							write_type_id = write_t,
							symbol        = _node_symbol(c, cls_file, el.id),
							decl          = binder.Node_Ref{file = cls_file, node = el.id},
							flags         = pflags | {.Set_Accessor},
						})
						if !has_param_ann {
							if unannotated_setters.allocator.procedure == nil {
								unannotated_setters, _ = make([dynamic]str.Atom, 0, 4, c.heap_alloc)
							}
							_, _ = append(&unannotated_setters, key_atom)
						}
					}
					continue
				}

				// Overloaded static method: skip implementation body if overload sigs already exist on THIS class.
				if existing, ok := ct.object_find_prop(&c.store, ct.store_object(&c.store, ctor_obj_id), key_atom); ok && (.Inherited not_in existing.flags) && (.Method in existing.flags) {
					if el.value.body != nil {
						continue
					}
					existing_type_id := existing.type_id
					sig_id := _build_signature_from_parts(
						c,
						cls_file,
						el.value.id,
						el.value.type_parameters,
						el.value.this_param,
						el.value.params,
						el.value.return_type,
						true,
						false,
						true,
					)
					if len(cls_tparams) > 0 && _sig_refs_any_type_param(c, sig_id, cls_tparams, 0) {
						emit_diag(c, cls_file, el.span, diag.DIAG_T_INVALID_TYPE_PARAM, "static_member_class_tparam")
					}
					if ct.store_object(&c.store, existing_type_id) != nil {
						_ = ct.object_add_call_sig(&c.store, existing_type_id, sig_id)
					}
					continue
				}

				// Pre-register the static method's callable shell on `ctor_obj_id` BEFORE building
				// its signature so self-referential parameter/return annotations (`static g(t: typeof C.g)`)
				// resolve cleanly without `T3137 property_not_exist` (`recursiveFunctionTypes1.ts`)!
				fn_obj, f_err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
				if f_err == nil {
					_, is_priv_static_method := el.key.(^ast.Private_Ident)
					sm_flags := pflags | {.Method, .Readonly} if is_priv_static_method else pflags | {.Method}
					_set_or_add_ctor_prop(c, ctor_obj_id, ct.Prop_Info{
						name    = key_atom,
						type_id = fn_obj,
						symbol  = _node_symbol(c, cls_file, el.id),
						decl    = binder.Node_Ref{file = cls_file, node = el.id},
						flags   = sm_flags,
					})
				}
				sig_id := _build_signature_from_parts(
					c,
					cls_file,
					el.value.id,
					el.value.type_parameters,
					el.value.this_param,
					el.value.params,
					el.value.return_type,
					true,
					false,
					el.value.body == nil,
				)
				if el.value.body != nil && (el.value.return_type == nil || _is_js_file_id(c, cls_file)) {
					if def_methods.allocator.procedure == nil {
						def_methods, _ = make([dynamic]_Deferred_Static_Method, 0, 4, c.heap_alloc)
					}
					_, _ = append(&def_methods, _Deferred_Static_Method{
						span   = el.span,
						sig_id = sig_id,
						fn     = el.value,
					})
				} else if len(cls_tparams) > 0 && _sig_refs_any_type_param(c, sig_id, cls_tparams, 0) {
					emit_diag(c, cls_file, el.span, diag.DIAG_T_INVALID_TYPE_PARAM, "static_member_class_tparam")
				}
				if f_err == nil {
					_ = ct.object_add_call_sig(&c.store, fn_obj, sig_id)
				}
			}
		}

		// Pass 2B: Run deferred static method, getter, and field inferences now that ALL static shells exist!
		for item in def_methods {
			_finish_function_node_signature_inference(c, cls_file, item.fn, item.sig_id)
			if len(cls_tparams) > 0 && _sig_refs_any_type_param(c, item.sig_id, cls_tparams, 0) {
				emit_diag(c, cls_file, item.span, diag.DIAG_T_INVALID_TYPE_PARAM, "static_member_class_tparam")
			}
		}
		for item in def_getters {
			ret_t := _infer_function_body_return_type(c, cls_file, item.body, false, false)
			if len(cls_tparams) > 0 && _type_refs_any_type_param(c, ret_t, cls_tparams, 0) {
				emit_diag(c, cls_file, item.span, diag.DIAG_T_INVALID_TYPE_PARAM, "static_member_class_tparam")
			}
			if prop, ok := ct.object_find_prop(&c.store, ct.store_object(&c.store, ctor_obj_id), item.name); ok {
				prop.type_id = ret_t
			}
		}
		for key_atom in unannotated_setters {
			if prop, ok := ct.object_find_prop(&c.store, ct.store_object(&c.store, ctor_obj_id), key_atom); ok {
				if (.Get_Accessor in prop.flags) && prop.write_type_id == ct.TYPE_ANY && prop.type_id != ct.TYPE_ANY && prop.type_id != ct.TYPE_NONE {
					prop.write_type_id = prop.type_id
				}
			}
		}
		for item in def_props {
			init_t := check_expr(c, cls_file, item.value)
			pt := ct.get_regular_type(&c.store, init_t) if item.is_readonly else widen_fresh_type(c, init_t)
			if len(cls_tparams) > 0 && _type_refs_any_type_param(c, pt, cls_tparams, 0) {
				emit_diag(c, cls_file, item.span, diag.DIAG_T_INVALID_TYPE_PARAM, "static_member_class_tparam")
			}
			if prop, ok := ct.object_find_prop(&c.store, ct.store_object(&c.store, ctor_obj_id), item.name); ok {
				prop.type_id = pt
			}
		}
		// TS2729: check synchronous static field initializers that read a later static field
		// declared below them (e.g. `static bar = A.foo + 1; static foo = 1;`).
		_check_static_field_init_order(c, cls_file, cls, sym.name)
		if len(cls_tparams) > 0 {
			for elem in cls.body.body {
				#partial switch el in elem {
				case ^ast.Static_Block:
					if el != nil {
						_check_static_block_class_tparams(c, cls_file, el, cls_tparams)
					}
				case ^ast.Method_Definition:
					if el != nil && (.Static in el.flags) && el.value != nil && el.value.body != nil {
						_check_static_member_body_class_tparams(c, cls_file, el.value.body, cls_tparams)
					}
				case ^ast.Property_Definition:
					if el != nil && (.Static in el.flags) && el.value != nil {
						_check_expr_class_tparams(c, cls_file, el.value, cls_tparams)
					}
				}
			}
		}
		// TS2411 / TS2413: validate static index signature compatibility on `ctor_obj_id`.
		_check_static_index_signature_compat(c, cls_file, ctor_obj_id, cls.span)
	}

	// Expose built-in `prototype: C` (or `C<any, ...>` for generic classes) on `ctor_obj_id`
	// when not overridden by an own explicit `static prototype` member.
	proto_atom := intern_str(c, "prototype")
	existing_proto, has_proto := ct.object_find_prop(&c.store, ct.store_object(&c.store, ctor_obj_id), proto_atom)
	if !has_proto || (.Inherited in existing_proto.flags) {
		proto_t := inst_type
		if len(all_cls_tparams) > 0 {
			any_stack: [8]ct.Type_Id = ---
			any_args, any_heap := _stack_or_heap_alloc(ct.Type_Id, any_stack[:], len(all_cls_tparams), c.heap_alloc)
			if len(any_args) == len(all_cls_tparams) {
				for i in 0 ..< len(any_args) {
					any_args[i] = ct.TYPE_ANY
				}
				proto_t, _ = ct.make_type_reference(&c.store, inst_type, any_args)
			}
			if any_heap {
				delete(any_args, c.heap_alloc)
			}
		}
		_set_or_add_ctor_prop(c, ctor_obj_id, ct.Prop_Info{
			name    = proto_atom,
			type_id = proto_t,
			flags   = {.Inherited},
		})
	}

	// If class is merged with a namespace, expose the namespace's exported values as static properties!
	if (sym.flags & binder.SYMBOL_MODULE_MASK) != {} && sym.exports != binder.SYMBOL_TABLE_ID_NONE {
		_populate_merged_namespace_exports(c, ctor_obj_id, sym.exports, true)
	}

	return final_ctor_t
}

// Populate exported value members of a namespace merged with a class or enum into `obj_id`,
// skipping already-populated class static members or enum members so they are never overwritten.
@(private = "package")
_populate_merged_namespace_exports :: proc(
	c: ^Checker,
	obj_id: ct.Type_Id,
	tbl_id: binder.Symbol_Table_Id,
	is_class: bool,
) {
	entries := binder.symbol_table_pool_entries(&c.pb.tables, tbl_id)
	for e in entries {
		ename := str.interner_str(&c.pb.interner, e.key)
		if ename == "export=" {
			continue
		}
		if existing, exists := ct.object_find_prop(&c.store, ct.store_object(&c.store, obj_id), e.key); exists && (.Inherited not_in existing.flags) {
			continue
		}
		raw_id := binder.get_canonical_symbol(c.pb, e.sym)
		if raw_sym := binder.get_symbol(c.pb, raw_id); raw_sym != nil {
			if binder.symbol_is_type_only_alias(raw_sym) {
				continue
			}
			if is_class && ((.Static in raw_sym.flags) || (raw_sym.flags & binder.SYMBOL_CLASS_MEMBER) != {}) {
				continue
			}
			if !is_class && (.Enum_Member in raw_sym.flags) {
				continue
			}
		}
		esym_id := raw_id
		if resolved, ok := _resolve_alias(c, esym_id); ok {
			esym_id = resolved
		}
		esym := binder.get_symbol(c.pb, esym_id)
		if esym == nil || (esym.flags & binder.SYMBOL_VALUE_MASK) == {} {
			continue
		}
		// TS2300: A namespace merged with a class cannot export a value member named `prototype`.
		if is_class && ename == "prototype" {
			decl_ref := esym.value_declaration if esym.value_declaration != binder.NODE_REF_NONE else esym.first_decl
			if decl_ref.file != binder.FILE_ID_NONE && !_should_suppress_diags_for_file(c, decl_ref.file) {
				if df := binder.get_file(c.pb, decl_ref.file); df != nil && int(decl_ref.node) < len(df.nodes) {
					emit_diag(c, decl_ref.file, ast.node_span(df.nodes[decl_ref.node]), diag.DIAG_T_DUPLICATE_IDENTIFIER, "duplicate_prototype_on_clodule", found = "prototype")
				}
			}
			continue
		}
		et := get_type_of_symbol(c, esym_id)
		is_mutable_var := ((esym.flags & binder.SYMBOL_VARIABLE_MASK) != {}) && (.Const_Variable not_in esym.flags) && (.Readonly not_in esym.flags)
		pflags: ct.Prop_Flags = {} if is_mutable_var else {.Readonly}
		decl_ref := esym.value_declaration if esym.value_declaration != binder.NODE_REF_NONE else esym.first_decl
		prop := ct.Prop_Info{
			name    = e.key,
			type_id = et,
			symbol  = esym_id,
			decl    = decl_ref,
			flags   = pflags,
		}
		if is_class {
			_set_or_add_ctor_prop(c, obj_id, prop)
		} else {
			_ = ct.object_add_prop(&c.store, obj_id, prop)
		}
	}
}

// TS2302 helpers: check whether a resolved type/signature references any enclosing class type parameter.
@(private = "file", require_results)
_type_refs_any_type_param :: proc(
	c: ^Checker,
	tid: ct.Type_Id,
	targets: []ct.Type_Id,
	depth: int,
	visited: ^_Type_Visit_Set = nil,
) -> bool {
	if tid < ct.TYPE_FIRST_DYNAMIC || depth >= 12 {
		return false
	}
	for t in targets {
		if tid == t {
			return true
		}
	}
	h := ct.store_header(&c.store, tid)
	if h == nil {
		return false
	}
	#partial switch h.kind {
	case .Intrinsic, .Literal, .Unique_Symbol, .Type_Parameter:
		return false
	}
	local_v: _Type_Visit_Set = ---
	v := visited
	if v == nil {
		local_v.len = 0
		v = &local_v
	}
	if !_type_visit_enter(v, tid) {
		return false
	}
	#partial switch h.kind {
	case .Union:
		if u := ct.store_union(&c.store, tid); u != nil {
			for m in u.types {
				if _type_refs_any_type_param(c, m, targets, depth + 1, v) {
					return true
				}
			}
		}
	case .Intersection:
		if inter := ct.store_intersection(&c.store, tid); inter != nil {
			for m in inter.types {
				if _type_refs_any_type_param(c, m, targets, depth + 1, v) {
					return true
				}
			}
		}
	case .Tuple:
		if tup := ct.store_tuple(&c.store, tid); tup != nil {
			for el in tup.elem_types {
				if _type_refs_any_type_param(c, el, targets, depth + 1, v) {
					return true
				}
			}
		}
	case .Index:
		if idx := ct.store_index_type(&c.store, tid); idx != nil {
			return _type_refs_any_type_param(c, idx.target, targets, depth + 1, v)
		}
	case .Indexed_Access:
		if ia := ct.store_indexed_access(&c.store, tid); ia != nil {
			return _type_refs_any_type_param(c, ia.object_type, targets, depth + 1, v) ||
				_type_refs_any_type_param(c, ia.index_type, targets, depth + 1, v)
		}
	case .Conditional:
		if cond := ct.store_conditional(&c.store, tid); cond != nil {
			return _type_refs_any_type_param(c, cond.check_type, targets, depth + 1, v) ||
				_type_refs_any_type_param(c, cond.extends_type, targets, depth + 1, v) ||
				_type_refs_any_type_param(c, cond.true_type, targets, depth + 1, v) ||
				_type_refs_any_type_param(c, cond.false_type, targets, depth + 1, v)
		}
	case .Mapped:
		if m := ct.store_mapped(&c.store, tid); m != nil {
			return _type_refs_any_type_param(c, m.constraint_type, targets, depth + 1, v) ||
				_type_refs_any_type_param(c, m.name_type, targets, depth + 1, v) ||
				_type_refs_any_type_param(c, m.template_type, targets, depth + 1, v)
		}
	case .Template_Literal:
		if tl := ct.store_template_literal(&c.store, tid); tl != nil {
			for sub in tl.types {
				if _type_refs_any_type_param(c, sub, targets, depth + 1, v) {
					return true
				}
			}
		}
	case .String_Mapping:
		if sm := ct.store_string_mapping(&c.store, tid); sm != nil {
			return _type_refs_any_type_param(c, sm.target, targets, depth + 1, v)
		}
	case .Substitution:
		if sub := ct.store_substitution(&c.store, tid); sub != nil {
			return _type_refs_any_type_param(c, sub.base_type, targets, depth + 1, v) ||
				_type_refs_any_type_param(c, sub.constraint, targets, depth + 1, v)
		}
	case .Object:
		obj := ct.store_object(&c.store, tid)
		if obj == nil {
			return false
		}
		if .Reference in h.object_flags {
			for a in ct.object_type_args(&c.store, obj) {
				if _type_refs_any_type_param(c, a, targets, depth + 1, v) {
					return true
				}
			}
			return false
		}
		if (.Class in h.object_flags) || (.Interface in h.object_flags) {
			return false
		}
		for sid in ct.object_call_sigs(&c.store, obj) {
			if _sig_refs_any_type_param(c, sid, targets, depth + 1, v) {
				return true
			}
		}
		for sid in ct.object_construct_sigs(&c.store, obj) {
			if _sig_refs_any_type_param(c, sid, targets, depth + 1, v) {
				return true
			}
		}
		for p in ct.object_props(&c.store, obj) {
			if _type_refs_any_type_param(c, p.type_id, targets, depth + 1, v) ||
				(p.write_type_id != ct.TYPE_NONE && _type_refs_any_type_param(c, p.write_type_id, targets, depth + 1, v)) {
				return true
			}
		}
		for ii in ct.object_index_infos(&c.store, obj) {
			if _type_refs_any_type_param(c, ii.key_type, targets, depth + 1, v) ||
				_type_refs_any_type_param(c, ii.value_type, targets, depth + 1, v) {
				return true
			}
		}
	}
	return false
}

@(private = "file", require_results)
_sig_refs_any_type_param :: proc(
	c: ^Checker,
	sig_id: ct.Sig_Id,
	targets: []ct.Type_Id,
	depth: int,
	visited: ^_Type_Visit_Set = nil,
) -> bool {
	if sig_id == ct.SIG_ID_NONE || depth >= 12 {
		return false
	}
	sig := ct.store_signature(&c.store, sig_id)
	if sig == nil {
		return false
	}
	for tp in sig.type_params {
		if tpd := ct.store_type_param(&c.store, tp); tpd != nil {
			if tpd.constraint != ct.TYPE_NONE && _type_refs_any_type_param(c, tpd.constraint, targets, depth + 1, visited) {
				return true
			}
			if tpd.default_type != ct.TYPE_NONE && _type_refs_any_type_param(c, tpd.default_type, targets, depth + 1, visited) {
				return true
			}
		}
	}
	if sig.this_param != ct.TYPE_NONE && _type_refs_any_type_param(c, sig.this_param, targets, depth + 1, visited) {
		return true
	}
	if sig.return_type != ct.TYPE_NONE && _type_refs_any_type_param(c, sig.return_type, targets, depth + 1, visited) {
		return true
	}
	if sig.predicate.type_id != ct.TYPE_NONE && _type_refs_any_type_param(c, sig.predicate.type_id, targets, depth + 1, visited) {
		return true
	}
	for p in sig.params {
		if _type_refs_any_type_param(c, p.type_id, targets, depth + 1, visited) {
			return true
		}
	}
	return false
}

@(private = "file")
_check_static_block_class_tparams :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	sb: ^ast.Static_Block,
	cls_tparams: []ct.Type_Id,
) {
	if sb == nil || len(cls_tparams) == 0 {
		return
	}
	for stmt in sb.body {
		_check_stmt_class_tparams(c, file_id, stmt, cls_tparams)
	}
}

@(private = "file")
_check_stmt_class_tparams :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	stmt: ast.Stmt,
	cls_tparams: []ct.Type_Id,
) {
	if stmt == nil {
		return
	}
	#partial switch s in stmt {
	case ^ast.Variable_Declaration:
		if s != nil {
			for &d in s.declarations {
				if d.type_annotation != nil {
					t := get_type_from_type_annotation(c, file_id, d.type_annotation)
					if _type_refs_any_type_param(c, t, cls_tparams, 0) {
						emit_diag(c, file_id, d.span, diag.DIAG_T_INVALID_TYPE_PARAM, "static_member_class_tparam")
					}
				}
			}
		}
	case ^ast.Block_Stmt:
		if s != nil {
			for sub in s.body {
				_check_stmt_class_tparams(c, file_id, sub, cls_tparams)
			}
		}
	case ^ast.If_Stmt:
		if s != nil {
			_check_stmt_class_tparams(c, file_id, s.consequent, cls_tparams)
			_check_stmt_class_tparams(c, file_id, s.alternate, cls_tparams)
		}
	}
}

// Build a deferred `InstanceType<TBase>` conditional (`TBase extends abstract new (...args: any[]) => infer R ? R : any`)
// so generic mixins preserve the concrete base class's instance members upon instantiation.
@(private = "file", require_results)
_make_mixin_instance_type :: proc(c: ^Checker, base_ctor_t: ct.Type_Id) -> ct.Type_Id {
	r_tp, tp_err := ct.make_type_param(&c.store, binder.SYMBOL_ID_NONE, intern_str(c, "R"))
	if tp_err != nil {
		return ct.TYPE_EMPTY_OBJECT
	}
	ext_obj, obj_err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	if obj_err != nil {
		return ct.TYPE_EMPTY_OBJECT
	}
	rest_params := [1]ct.Param_Info{{
		name    = intern_str(c, "args"),
		type_id = make_array_type(c, ct.TYPE_ANY, false),
		is_rest = true,
	}}
	sig_id, _ := ct.store_add_signature(&c.store, ct.Signature{
		params      = rest_params[:],
		return_type = r_tp,
		has_rest    = true,
		is_abstract = true,
	})
	single_sig := [1]ct.Sig_Id{sig_id}
	_ = ct.object_freeze_members(&c.store, ext_obj, nil, nil, single_sig[:], nil, nil)

	inf_params := [1]ct.Type_Id{r_tp}
	cond_id, _ := ct.make_conditional_type(&c.store, ct.Conditional_Data{
		infer_params    = inf_params[:],
		decl            = binder.NODE_REF_NONE,
		check_type      = base_ctor_t,
		extends_type    = ext_obj,
		true_type       = r_tp,
		false_type      = ct.TYPE_EMPTY_OBJECT,
		is_distributive = true,
	})
	return eval_conditional_type(c, cond_id)
}

@(private = "file", require_results)
_class_member_prop_flags :: proc "contextless" (
	acc: ast.Ts_Accessibility,
	mflags: ast.Class_Member_Flags,
	key: ast.Property_Key,
) -> ct.Prop_Flags {
	pf: ct.Prop_Flags
	switch acc {
	case .Private:
		pf += {.Private}
	case .Protected:
		pf += {.Protected}
	case .Public:
		pf += {.Public}
	case .None:
		if _, is_priv := key.(^ast.Private_Ident); is_priv {
			pf += {.Private}
		} else {
			pf += {.Public}
		}
	}
	if .Optional in mflags {
		pf += {.Optional}
	}
	if .Readonly in mflags {
		pf += {.Readonly}
	}
	if .Static in mflags {
		pf += {.Static}
	}
	if .Abstract in mflags {
		pf += {.Abstract}
	}
	if .Override in mflags {
		pf += {.Override}
	}
	return pf
}

@(private = "file")
_check_circular_class_prop_inits :: proc(c: ^Checker, props: []_Deferred_Class_Prop) {
	n := len(props)
	if n == 0 || n > 64 {
		return
	}
	// Build adjacency bitmask: `deps[i]` has bit `j` set iff `props[i].value` directly references `this.<props[j]>`.
	deps: [64]u64
	for i in 0 ..< n {
		if _is_js_file_id(c, props[i].file_id) {
			continue
		}
		_collect_this_prop_deps(c, props[i].value, props, &deps[i])
	}
	for i in 0 ..< n {
		if deps[i] == 0 {
			continue
		}
		// Reachability check: can `i` reach `i` through `deps`?
		visited: u64 = 0
		frontier := deps[i]
		for frontier != 0 {
			if (frontier & (u64(1) << u64(i))) != 0 {
				emit_diag(c, props[i].file_id, props[i].span, diag.DIAG_T_IMPLICIT_ANY, "circular_member_implicit_any", "type annotation", atom_str(c, props[i].name))
				break
			}
			next_frontier: u64 = 0
			for j in 0 ..< n {
				bit := u64(1) << u64(j)
				if (frontier & bit) != 0 && (visited & bit) == 0 {
					visited |= bit
					next_frontier |= deps[j]
				}
			}
			frontier = next_frontier & ~visited
		}
	}
}

@(private = "file")
_collect_this_prop_deps :: proc(c: ^Checker, expr: ast.Expr, props: []_Deferred_Class_Prop, mask: ^u64) {
	if expr == nil {
		return
	}
	#partial switch e in expr {
	case ^ast.Paren_Expr:
		if e != nil { _collect_this_prop_deps(c, e.expression, props, mask) }
	case ^ast.Private_Field_Expr:
		if e != nil && e.field != nil {
			if _, is_this := ast.expr_without_parens(e.object).(^ast.This_Expr); is_this {
				atom := _private_field_name_atom(c, e.field.name)
				for p, j in props {
					if p.name == atom {
						mask^ |= u64(1) << u64(j)
						break
					}
				}
			}
			_collect_this_prop_deps(c, e.object, props, mask)
		}
	case ^ast.Static_Member_Expr:
		if e != nil {
			if _, is_this := ast.expr_without_parens(e.object).(^ast.This_Expr); is_this {
				atom := intern_str(c, e.property.name)
				for p, j in props {
					if p.name == atom {
						mask^ |= u64(1) << u64(j)
						break
					}
				}
			}
			_collect_this_prop_deps(c, e.object, props, mask)
		}
	case ^ast.Computed_Member_Expr:
		if e != nil {
			if _, is_this := ast.expr_without_parens(e.object).(^ast.This_Expr); is_this {
				if sl, is_sl := ast.expr_without_parens(e.expression).(^ast.String_Literal); is_sl && sl != nil {
					atom := intern_str(c, string(sl.value))
					for p, j in props {
						if p.name == atom {
							mask^ |= u64(1) << u64(j)
							break
						}
					}
				}
			}
			_collect_this_prop_deps(c, e.object, props, mask)
			_collect_this_prop_deps(c, e.expression, props, mask)
		}
	case ^ast.Binary_Expr:
		if e != nil {
			_collect_this_prop_deps(c, e.left, props, mask)
			_collect_this_prop_deps(c, e.right, props, mask)
		}
	case ^ast.Logical_Expr:
		if e != nil {
			_collect_this_prop_deps(c, e.left, props, mask)
			_collect_this_prop_deps(c, e.right, props, mask)
		}
	case ^ast.Conditional_Expr:
		if e != nil {
			_collect_this_prop_deps(c, e.test, props, mask)
			_collect_this_prop_deps(c, e.consequent, props, mask)
			_collect_this_prop_deps(c, e.alternate, props, mask)
		}
	case ^ast.Unary_Expr:
		if e != nil { _collect_this_prop_deps(c, e.argument, props, mask) }
	case ^ast.Call_Expr:
		if e != nil {
			_collect_this_prop_deps(c, e.callee, props, mask)
			for arg in e.arguments {
				if sp_el, is_sp := arg.(^ast.Spread_Element); is_sp {
					if sp_el != nil {
						_collect_this_prop_deps(c, sp_el.argument, props, mask)
					}
				} else if ae, ok := ast.argument_as_expr(arg); ok {
					_collect_this_prop_deps(c, ae, props, mask)
				}
			}
		}
	case ^ast.Array_Expr:
		if e != nil {
			for el in e.elements {
				if sp_el, is_sp := el.(^ast.Spread_Element); is_sp {
					if sp_el != nil {
						_collect_this_prop_deps(c, sp_el.argument, props, mask)
					}
				} else if ee, ok := ast.array_elem_as_expr(el); ok {
					_collect_this_prop_deps(c, ee, props, mask)
				}
			}
		}
	case ^ast.Object_Expr:
		if e != nil {
			for item in e.properties {
				#partial switch pk in item {
				case ^ast.Object_Property:
					if pk != nil {
						_collect_this_prop_deps(c, pk.value, props, mask)
					}
				case ^ast.Spread_Element:
					if pk != nil {
						_collect_this_prop_deps(c, pk.argument, props, mask)
					}
				}
			}
		}
	case ^ast.Ts_As_Expr:
		if e != nil { _collect_this_prop_deps(c, e.expression, props, mask) }
	case ^ast.Ts_Satisfies_Expr:
		if e != nil { _collect_this_prop_deps(c, e.expression, props, mask) }
	case ^ast.Ts_Non_Null_Expr:
		if e != nil { _collect_this_prop_deps(c, e.expression, props, mask) }
	case ^ast.Ts_Type_Assertion:
		if e != nil { _collect_this_prop_deps(c, e.expression, props, mask) }
	// Do NOT descend into Function_Node / Arrow_Function_Expr / Class_Node (deferred execution).
	}
}

// TS2411 / TS2413: validate static index signatures on a class constructor type.
@(private = "file")
_check_static_index_signature_compat :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	ctor_obj_id: ct.Type_Id,
	fallback_span: sp.Span,
) {
	if c.diags == nil {
		return
	}
	obj := ct.store_object(&c.store, ctor_obj_id)
	if obj == nil {
		return
	}
	idxs_raw := ct.object_index_infos(&c.store, obj)
	if len(idxs_raw) == 0 {
		return
	}
	idxs_stack: [4]ct.Index_Info = ---
	idxs, idxs_heap := _stack_or_heap_copy(idxs_raw, idxs_stack[:], c.heap_alloc)
	defer if idxs_heap {
		delete(idxs, c.heap_alloc)
	}
	str_val := ct.TYPE_NONE
	num_val := ct.TYPE_NONE
	num_decl := binder.NODE_REF_NONE
	for ii in idxs {
		if ii.key_type == ct.TYPE_STRING {
			str_val = ii.value_type
		} else if ii.key_type == ct.TYPE_NUMBER {
			num_val = ii.value_type
			num_decl = ii.decl
		}
	}
	// TS2413: `number` static index type must be assignable to `string` static index type.
	if str_val != ct.TYPE_NONE && num_val != ct.TYPE_NONE {
		if !is_type_assignable_to(c, num_val, str_val) {
			err_span := fallback_span
			if num_decl.file == file_id {
				if f := binder.get_file(c.pb, file_id); f != nil && int(num_decl.node) < len(f.nodes) {
					err_span = ast.node_span(f.nodes[num_decl.node])
				}
			}
			emit_assign_error(c, file_id, err_span, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, num_val, str_val, "index_signature_incompatible")
		}
	}
	// TS2411: own static properties must be assignable to static index signatures.
	props_stack: [16]ct.Prop_Info = ---
	props, props_heap := _stack_or_heap_copy(ct.object_props(&c.store, ct.store_object(&c.store, ctor_obj_id)), props_stack[:], c.heap_alloc)
	defer if props_heap {
		delete(props, c.heap_alloc)
	}
	for p in props {
		if (.Inherited in p.flags) || (.Private in p.flags) {
			continue
		}
		kstr := atom_str(c, p.name)
		if len(kstr) > 0 && kstr[0] == '#' {
			continue
		}
		key_t := _index_key_type_for_prop_name(c, p.name)
		target_t := ct.TYPE_NONE
		if key_t == ct.TYPE_NUMBER && num_val != ct.TYPE_NONE {
			target_t = num_val
		} else if (key_t == ct.TYPE_STRING || key_t == ct.TYPE_NUMBER) && str_val != ct.TYPE_NONE {
			target_t = str_val
		}
		if target_t == ct.TYPE_NONE || target_t == ct.TYPE_ANY {
			continue
		}
		if !is_type_assignable_to(c, p.type_id, target_t) {
			err_span := fallback_span
			if p.decl.file == file_id {
				if f := binder.get_file(c.pb, file_id); f != nil && int(p.decl.node) < len(f.nodes) {
					err_span = ast.node_span(f.nodes[p.decl.node])
				}
			}
			emit_assign_error(c, file_id, err_span, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, p.type_id, target_t, "property_not_assignable_to_index")
		}
	}
}

@(private = "file")
_Static_Field_Pos :: struct {
	name:  str.Atom,
	start: u32,
}

// TS2729: flag synchronous static field initializers that read a static field declared later.
@(private = "file")
_check_static_field_init_order :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	cls: ^ast.Class_Node,
	cls_name: str.Atom,
) {
	if c.diags == nil || cls == nil || cls.body == nil {
		return
	}
	fields_stack: [16]_Static_Field_Pos = ---
	fields_len := 0
	for elem in cls.body.body {
		#partial switch el in elem {
		case ^ast.Property_Definition:
			if el != nil && (.Static in el.flags) && fields_len < len(fields_stack) {
				if k, ok := _property_key_atom(c, file_id, el.key, .Computed in el.flags); ok {
					fields_stack[fields_len] = _Static_Field_Pos{name = k, start = el.span.start}
					fields_len += 1
				}
			}
		case ^ast.Accessor_Property:
			if el != nil && (.Static in el.flags) && fields_len < len(fields_stack) {
				if k, ok := _property_key_atom(c, file_id, el.key, .Computed in el.flags); ok {
					fields_stack[fields_len] = _Static_Field_Pos{name = k, start = el.span.start}
					fields_len += 1
				}
			}
		}
	}
	if fields_len < 2 {
		return
	}
	cls_name_str := atom_str(c, cls_name) if cls_name != str.ATOM_NONE else ""
	for elem in cls.body.body {
		init_expr: ast.Expr
		init_pos: u32
		#partial switch el in elem {
		case ^ast.Property_Definition:
			if el != nil && (.Static in el.flags) && el.value != nil {
				init_expr = el.value
				init_pos = el.span.start
			}
		case ^ast.Accessor_Property:
			if el != nil && (.Static in el.flags) && el.value != nil {
				init_expr = el.value
				init_pos = el.span.start
			}
		}
		if init_expr == nil {
			continue
		}
		_scan_expr_for_later_static_field(c, file_id, init_expr, init_pos, cls_name_str, fields_stack[:fields_len])
	}
}

@(private = "file")
_scan_expr_for_later_static_field :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	expr: ast.Expr,
	cur_pos: u32,
	cls_name: string,
	fields: []_Static_Field_Pos,
) {
	if expr == nil {
		return
	}
	#partial switch e in expr {
	case ^ast.Paren_Expr:
		if e != nil { _scan_expr_for_later_static_field(c, file_id, e.expression, cur_pos, cls_name, fields) }
	case ^ast.Static_Member_Expr:
		if e != nil {
			is_self := false
			obj := ast.expr_without_parens(e.object)
			if _, is_this := obj.(^ast.This_Expr); is_this {
				is_self = true
			} else if id, is_id := obj.(^ast.Ident_Ref); is_id && id != nil && len(cls_name) > 0 && id.name == cls_name {
				is_self = true
			}
			if is_self {
				prop_atom := intern_str(c, e.property.name)
				for f in fields {
					if f.name == prop_atom && f.start > cur_pos {
						emit_diag(c, file_id, e.property.span, diag.DIAG_T_DEFINITE_ASSIGNMENT, "static_prop_used_before_init", "initialized property", e.property.name)
						break
					}
				}
			}
			_scan_expr_for_later_static_field(c, file_id, e.object, cur_pos, cls_name, fields)
		}
	case ^ast.Private_Field_Expr:
		if e != nil && e.field != nil {
			is_self := false
			obj := ast.expr_without_parens(e.object)
			if _, is_this := obj.(^ast.This_Expr); is_this {
				is_self = true
			} else if id, is_id := obj.(^ast.Ident_Ref); is_id && id != nil && len(cls_name) > 0 && id.name == cls_name {
				is_self = true
			}
			if is_self {
				prop_atom := _private_field_name_atom(c, e.field.name)
				for f in fields {
					if f.name == prop_atom && f.start > cur_pos {
						emit_diag(c, file_id, e.field.span, diag.DIAG_T_DEFINITE_ASSIGNMENT, "static_prop_used_before_init", "initialized property", e.field.name)
						break
					}
				}
			}
			_scan_expr_for_later_static_field(c, file_id, e.object, cur_pos, cls_name, fields)
		}
	case ^ast.Binary_Expr:
		if e != nil {
			_scan_expr_for_later_static_field(c, file_id, e.left, cur_pos, cls_name, fields)
			_scan_expr_for_later_static_field(c, file_id, e.right, cur_pos, cls_name, fields)
		}
	case ^ast.Logical_Expr:
		if e != nil {
			_scan_expr_for_later_static_field(c, file_id, e.left, cur_pos, cls_name, fields)
			_scan_expr_for_later_static_field(c, file_id, e.right, cur_pos, cls_name, fields)
		}
	case ^ast.Conditional_Expr:
		if e != nil {
			_scan_expr_for_later_static_field(c, file_id, e.test, cur_pos, cls_name, fields)
			_scan_expr_for_later_static_field(c, file_id, e.consequent, cur_pos, cls_name, fields)
			_scan_expr_for_later_static_field(c, file_id, e.alternate, cur_pos, cls_name, fields)
		}
	case ^ast.Unary_Expr:
		if e != nil { _scan_expr_for_later_static_field(c, file_id, e.argument, cur_pos, cls_name, fields) }
	case ^ast.Call_Expr:
		if e != nil {
			_scan_expr_for_later_static_field(c, file_id, e.callee, cur_pos, cls_name, fields)
			for arg in e.arguments {
				if sp_el, is_sp := arg.(^ast.Spread_Element); is_sp {
					if sp_el != nil {
						_scan_expr_for_later_static_field(c, file_id, sp_el.argument, cur_pos, cls_name, fields)
					}
				} else if ae, ok := ast.argument_as_expr(arg); ok {
					_scan_expr_for_later_static_field(c, file_id, ae, cur_pos, cls_name, fields)
				}
			}
		}
	case ^ast.Array_Expr:
		if e != nil {
			for el in e.elements {
				if sp_el, is_sp := el.(^ast.Spread_Element); is_sp {
					if sp_el != nil {
						_scan_expr_for_later_static_field(c, file_id, sp_el.argument, cur_pos, cls_name, fields)
					}
				} else if ee, ok := ast.array_elem_as_expr(el); ok {
					_scan_expr_for_later_static_field(c, file_id, ee, cur_pos, cls_name, fields)
				}
			}
		}
	case ^ast.Object_Expr:
		if e != nil {
			for item in e.properties {
				#partial switch pk in item {
				case ^ast.Object_Property:
					if pk != nil {
						_scan_expr_for_later_static_field(c, file_id, pk.value, cur_pos, cls_name, fields)
					}
				case ^ast.Spread_Element:
					if pk != nil {
						_scan_expr_for_later_static_field(c, file_id, pk.argument, cur_pos, cls_name, fields)
					}
				}
			}
		}
	case ^ast.Ts_As_Expr:
		if e != nil { _scan_expr_for_later_static_field(c, file_id, e.expression, cur_pos, cls_name, fields) }
	case ^ast.Ts_Satisfies_Expr:
		if e != nil { _scan_expr_for_later_static_field(c, file_id, e.expression, cur_pos, cls_name, fields) }
	case ^ast.Ts_Non_Null_Expr:
		if e != nil { _scan_expr_for_later_static_field(c, file_id, e.expression, cur_pos, cls_name, fields) }
	case ^ast.Ts_Type_Assertion:
		if e != nil { _scan_expr_for_later_static_field(c, file_id, e.expression, cur_pos, cls_name, fields) }
	}
}

@(private = "file", require_results)
_private_field_name_atom :: proc(c: ^Checker, name: string) -> str.Atom {
	if len(name) > 0 && name[0] == '#' {
		return intern_str(c, name)
	}
	if len(name) + 1 <= 128 {
		buf: [128]u8 = ---
		buf[0] = '#'
		copy(buf[1:], name)
		return intern_str(c, string(buf[:len(name) + 1]))
	}
	joined, err := strings.concatenate({"#", name}, c.heap_alloc)
	if err != nil {
		return intern_str(c, name)
	}
	defer delete(joined, c.heap_alloc)
	return intern_str(c, joined)
}

// Determine the matching index-signature key type for property `prop_name` when falling back
// to index signatures during union property lookup.
@(private = "package", require_results)
_index_key_type_for_prop_name :: proc(c: ^Checker, prop_name: str.Atom) -> ct.Type_Id {
	s := atom_str(c, prop_name)
	if _is_unique_symbol_key_str(s) {
		return ct.TYPE_ES_SYMBOL
	}
	if len(s) > 0 && s[0] >= '0' && s[0] <= '9' {
		if idx, ok := strconv.parse_int(s); ok && idx >= 0 {
			return ct.TYPE_NUMBER
		}
	}
	return ct.TYPE_STRING
}

@(private = "file", require_results)
_is_iterator_method_key :: proc(c: ^Checker, key_atom: str.Atom, key: ast.Property_Key, computed: bool) -> bool {
	if !computed {
		return atom_str(c, key_atom) == "next"
	}
	if expr, ok := ast.property_key_as_expr(key); ok {
		if mem, is_mem := ast.expr_without_parens(expr).(^ast.Static_Member_Expr); is_mem && mem != nil {
			if id, is_id := ast.expr_without_parens(mem.object).(^ast.Ident_Ref); is_id && id != nil && id.name == "Symbol" {
				return mem.property.name == "iterator" || mem.property.name == "asyncIterator"
			}
		}
	}
	return false
}

@(private = "package", require_results)
_class_has_unannotated_iterator_method :: proc(c: ^Checker, cls_sym: binder.Symbol_Id) -> bool {
	sym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, cls_sym))
	if sym == nil {
		return false
	}
	it := binder.symbol_decl_iter(c.pb, sym)
	for ref in binder.symbol_decl_next(&it) {
		f := binder.get_file(c.pb, ref.file)
		if f == nil || int(ref.node) >= len(f.nodes) {
			continue
		}
		cls, ok := f.nodes[ref.node].(^ast.Class_Node)
		if !ok || cls == nil || cls.body == nil {
			continue
		}
		for elem in cls.body.body {
			md, is_md := elem.(^ast.Method_Definition)
			if !is_md || md == nil || md.value == nil || md.kind != .Method || (.Static in md.flags) {
				continue
			}
			if md.value.return_type != nil || md.value.body == nil {
				continue
			}
			if .Computed in md.flags {
				if _is_iterator_method_key(c, str.ATOM_NONE, md.key, true) {
					return true
				}
			} else if id, is_id := md.key.(^ast.Ident_Name); is_id && id != nil && id.name == "next" {
				return true
			}
		}
	}
	return false
}

// TS2411: Check dynamic computed instance members (e.g. `get [1 << 6]()`) against class index signatures.
@(private = "package")
_check_dynamic_computed_class_members_index_compat :: proc(
	c: ^Checker,
	type_id: ct.Type_Id,
	sym: ^binder.Check_Symbol,
) {
	it := binder.symbol_decl_iter(c.pb, sym)
	for ref in binder.symbol_decl_next(&it) {
		f := binder.get_file(c.pb, ref.file)
		if f == nil || int(ref.node) >= len(f.nodes) || _should_suppress_diags_for_file(c, ref.file) {
			continue
		}
		cls, is_cls := f.nodes[ref.node].(^ast.Class_Node)
		if !is_cls || cls == nil || cls.body == nil {
			continue
		}
		for elem in cls.body.body {
			key_expr: ast.Expr
			member_t := ct.TYPE_NONE
			err_span := sp.SPAN_NONE
			#partial switch el in elem {
			case ^ast.Property_Definition:
				if el == nil || (.Static in el.flags) || (.Computed not_in el.flags) {
					continue
				}
				if ex, ok := ast.property_key_as_expr(el.key); ok {
					key_expr = ex
					err_span = el.span
					if el.type_annotation != nil {
						member_t = get_type_from_type_annotation(c, ref.file, el.type_annotation)
					} else if el.value != nil {
						member_t = widen_fresh_type(c, check_expr(c, ref.file, el.value))
					}
				}
			case ^ast.Method_Definition:
				if el == nil || (.Static in el.flags) || (.Computed not_in el.flags) || el.value == nil || el.kind == .Constructor || el.kind == .Set {
					continue
				}
				if ex, ok := ast.property_key_as_expr(el.key); ok {
					key_expr = ex
					err_span = el.span
					if el.kind == .Get {
						if el.value.return_type != nil {
							member_t = get_type_from_type_annotation(c, ref.file, el.value.return_type)
						} else if el.value.body != nil {
							member_t = _infer_function_body_return_type(c, ref.file, el.value.body, false, false)
						}
					} else {
						sig_id := _build_function_node_signature(c, ref.file, el.value, true)
						if fn_obj, f_err := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved}); f_err == nil {
							single_sig := [1]ct.Sig_Id{sig_id}
							_ = ct.object_freeze_members(&c.store, fn_obj, nil, single_sig[:], nil, nil, nil)
							member_t = fn_obj
						}
					}
				}
			}
			if key_expr == nil || member_t == ct.TYPE_NONE || member_t == ct.TYPE_ANY || member_t == ct.TYPE_ERROR {
				continue
			}
			kt := check_expr(c, ref.file, key_expr)
			// Skip literal/unique-symbol keys already checked via named properties.
			if ct.store_literal(&c.store, kt) != nil || ct.store_kind(&c.store, kt) == .Unique_Symbol {
				continue
			}
			if target_t, has_idx := get_index_value_of_type(c, type_id, kt); has_idx && target_t != ct.TYPE_NONE && target_t != ct.TYPE_ANY {
				if !is_type_assignable_to(c, member_t, target_t) {
					emit_assign_error(c, ref.file, err_span, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, member_t, target_t, "property_not_assignable_to_index")
				}
			}
		}
	}
}

// TS2465 (`this`), TS2466 (`super`), TS2449 (self-class TDZ) inside class computed property names.
@(private = "file")
_check_computed_class_key_restrictions :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	key: ast.Property_Key,
	cls_sym: binder.Symbol_Id,
) {
	if c.diags == nil {
		return
	}
	if expr, ok := ast.property_key_as_expr(key); ok && expr != nil {
		canon_cls := binder.get_canonical_symbol(c.pb, cls_sym) if cls_sym != binder.SYMBOL_ID_NONE else binder.SYMBOL_ID_NONE
		_scan_computed_key_expr(c, file_id, expr, canon_cls)
	}
}

@(private = "file")
_scan_computed_key_expr :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	expr: ast.Expr,
	cls_sym: binder.Symbol_Id,
) {
	if expr == nil {
		return
	}
	#partial switch e in expr {
	case ^ast.This_Expr:
		if e != nil {
			emit_diag(c, file_id, e.span, diag.DIAG_T_INVALID_TYPE_ANNOTATION, "this_in_computed_property_name")
		}
	case ^ast.Super_Expr:
		if e != nil {
			emit_diag(c, file_id, e.span, diag.DIAG_T_INVALID_TYPE_ANNOTATION, "super_in_computed_property_name")
		}
	case ^ast.Ident_Ref:
		if e != nil && cls_sym != binder.SYMBOL_ID_NONE {
			if atom, ok := lookup_pb_atom(c, e.name); ok {
				if sym := binder.resolve_name(c.pb, file_id, e.id, atom, binder.SYMBOL_VALUE_MASK | {.Alias}); sym != binder.SYMBOL_ID_NONE {
					if binder.get_canonical_symbol(c.pb, sym) == cls_sym {
						emit_diag(c, file_id, e.span, diag.DIAG_T_DEFINITE_ASSIGNMENT, "class_used_before_declaration", "declared class", e.name)
					}
				}
			}
		}
	case ^ast.Paren_Expr:
		if e != nil { _scan_computed_key_expr(c, file_id, e.expression, cls_sym) }
	case ^ast.Static_Member_Expr:
		if e != nil { _scan_computed_key_expr(c, file_id, e.object, cls_sym) }
	case ^ast.Computed_Member_Expr:
		if e != nil {
			_scan_computed_key_expr(c, file_id, e.object, cls_sym)
			_scan_computed_key_expr(c, file_id, e.expression, cls_sym)
		}
	case ^ast.Binary_Expr:
		if e != nil {
			_scan_computed_key_expr(c, file_id, e.left, cls_sym)
			_scan_computed_key_expr(c, file_id, e.right, cls_sym)
		}
	case ^ast.Logical_Expr:
		if e != nil {
			_scan_computed_key_expr(c, file_id, e.left, cls_sym)
			_scan_computed_key_expr(c, file_id, e.right, cls_sym)
		}
	case ^ast.Conditional_Expr:
		if e != nil {
			_scan_computed_key_expr(c, file_id, e.test, cls_sym)
			_scan_computed_key_expr(c, file_id, e.consequent, cls_sym)
			_scan_computed_key_expr(c, file_id, e.alternate, cls_sym)
		}
	case ^ast.Unary_Expr:
		if e != nil { _scan_computed_key_expr(c, file_id, e.argument, cls_sym) }
	case ^ast.Call_Expr:
		if e != nil {
			_scan_computed_key_expr(c, file_id, e.callee, cls_sym)
			for arg in e.arguments {
				if sp_el, is_sp := arg.(^ast.Spread_Element); is_sp {
					if sp_el != nil { _scan_computed_key_expr(c, file_id, sp_el.argument, cls_sym) }
				} else if ae, ok := ast.argument_as_expr(arg); ok {
					_scan_computed_key_expr(c, file_id, ae, cls_sym)
				}
			}
		}
	case ^ast.New_Expr:
		if e != nil {
			_scan_computed_key_expr(c, file_id, e.callee, cls_sym)
			for arg in e.arguments {
				if sp_el, is_sp := arg.(^ast.Spread_Element); is_sp {
					if sp_el != nil { _scan_computed_key_expr(c, file_id, sp_el.argument, cls_sym) }
				} else if ae, ok := ast.argument_as_expr(arg); ok {
					_scan_computed_key_expr(c, file_id, ae, cls_sym)
				}
			}
		}
	case ^ast.Array_Expr:
		if e != nil {
			for el in e.elements {
				if sp_el, is_sp := el.(^ast.Spread_Element); is_sp {
					if sp_el != nil { _scan_computed_key_expr(c, file_id, sp_el.argument, cls_sym) }
				} else if ee, ok := ast.array_elem_as_expr(el); ok {
					_scan_computed_key_expr(c, file_id, ee, cls_sym)
				}
			}
		}
	case ^ast.Object_Expr:
		if e != nil {
			for item in e.properties {
				#partial switch pk in item {
				case ^ast.Object_Property:
					if pk != nil {
						if .Computed in pk.flags {
							if kex, ok := ast.property_key_as_expr(pk.key); ok {
								_scan_computed_key_expr(c, file_id, kex, cls_sym)
							}
						}
						_scan_computed_key_expr(c, file_id, pk.value, cls_sym)
					}
				case ^ast.Object_Method_Property:
					if pk != nil && (.Computed in pk.flags) {
						if kex, ok := ast.property_key_as_expr(pk.key); ok {
							_scan_computed_key_expr(c, file_id, kex, cls_sym)
						}
					}
				case ^ast.Spread_Element:
					if pk != nil { _scan_computed_key_expr(c, file_id, pk.argument, cls_sym) }
				}
			}
		}
	case ^ast.Template_Literal:
		if e != nil {
			for sub in e.expressions {
				_scan_computed_key_expr(c, file_id, sub, cls_sym)
			}
		}
	case ^ast.Ts_As_Expr:
		if e != nil { _scan_computed_key_expr(c, file_id, e.expression, cls_sym) }
	case ^ast.Ts_Satisfies_Expr:
		if e != nil { _scan_computed_key_expr(c, file_id, e.expression, cls_sym) }
	case ^ast.Ts_Non_Null_Expr:
		if e != nil { _scan_computed_key_expr(c, file_id, e.expression, cls_sym) }
	case ^ast.Ts_Type_Assertion:
		if e != nil { _scan_computed_key_expr(c, file_id, e.expression, cls_sym) }
	}
}

// TS2302: Static method/getter/setter bodies and static field initializers cannot reference enclosing class type parameters.
@(private = "file")
_check_static_member_body_class_tparams :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	body: ^ast.Function_Body,
	cls_tparams: []ct.Type_Id,
) {
	if body == nil || len(cls_tparams) == 0 || c.diags == nil {
		return
	}
	for stmt in body.statements {
		_check_static_stmt_class_tparams(c, file_id, stmt, cls_tparams)
	}
}

@(private = "file")
_check_static_stmt_class_tparams :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	stmt: ast.Stmt,
	cls_tparams: []ct.Type_Id,
) {
	if stmt == nil {
		return
	}
	#partial switch s in stmt {
	case ^ast.Variable_Declaration:
		if s != nil {
			for &d in s.declarations {
				if d.type_annotation != nil {
					_check_type_node_class_tparams(c, file_id, d.type_annotation, cls_tparams)
				}
				if d.init != nil {
					_check_expr_class_tparams(c, file_id, d.init, cls_tparams)
				}
			}
		}
	case ^ast.Expr_Stmt:
		if s != nil { _check_expr_class_tparams(c, file_id, s.expression, cls_tparams) }
	case ^ast.Return_Stmt:
		if s != nil && s.argument != nil { _check_expr_class_tparams(c, file_id, s.argument, cls_tparams) }
	case ^ast.Block_Stmt:
		if s != nil {
			for sub in s.body { _check_static_stmt_class_tparams(c, file_id, sub, cls_tparams) }
		}
	case ^ast.If_Stmt:
		if s != nil {
			_check_expr_class_tparams(c, file_id, s.test, cls_tparams)
			_check_static_stmt_class_tparams(c, file_id, s.consequent, cls_tparams)
			_check_static_stmt_class_tparams(c, file_id, s.alternate, cls_tparams)
		}
	}
}

@(private = "file")
_check_expr_class_tparams :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	expr: ast.Expr,
	cls_tparams: []ct.Type_Id,
) {
	if expr == nil {
		return
	}
	#partial switch e in expr {
	case ^ast.Paren_Expr:
		if e != nil { _check_expr_class_tparams(c, file_id, e.expression, cls_tparams) }
	case ^ast.Call_Expr:
		if e != nil {
			if e.type_arguments != nil {
				for ta in e.type_arguments.params {
					_check_type_node_class_tparams(c, file_id, ta, cls_tparams)
				}
			}
			_check_expr_class_tparams(c, file_id, e.callee, cls_tparams)
			for arg in e.arguments {
				if sp_el, is_sp := arg.(^ast.Spread_Element); is_sp {
					if sp_el != nil { _check_expr_class_tparams(c, file_id, sp_el.argument, cls_tparams) }
				} else if ae, ok := ast.argument_as_expr(arg); ok {
					_check_expr_class_tparams(c, file_id, ae, cls_tparams)
				}
			}
		}
	case ^ast.New_Expr:
		if e != nil {
			if e.type_arguments != nil {
				for ta in e.type_arguments.params {
					_check_type_node_class_tparams(c, file_id, ta, cls_tparams)
				}
			}
			_check_expr_class_tparams(c, file_id, e.callee, cls_tparams)
		}
	case ^ast.Object_Expr:
		if e != nil {
			for item in e.properties {
				#partial switch pk in item {
				case ^ast.Object_Property:
					if pk != nil {
						if .Computed in pk.flags {
							if kex, ok := ast.property_key_as_expr(pk.key); ok {
								_check_expr_class_tparams(c, file_id, kex, cls_tparams)
							}
						}
						_check_expr_class_tparams(c, file_id, pk.value, cls_tparams)
					}
				case ^ast.Object_Method_Property:
					if pk != nil {
						if .Computed in pk.flags {
							if kex, ok := ast.property_key_as_expr(pk.key); ok {
								_check_expr_class_tparams(c, file_id, kex, cls_tparams)
							}
						}
						if pk.value != nil && pk.value.body != nil {
							_check_static_member_body_class_tparams(c, file_id, pk.value.body, cls_tparams)
						}
					}
				case ^ast.Spread_Element:
					if pk != nil { _check_expr_class_tparams(c, file_id, pk.argument, cls_tparams) }
				}
			}
		}
	case ^ast.Array_Expr:
		if e != nil {
			for el in e.elements {
				if ee, ok := ast.array_elem_as_expr(el); ok {
					_check_expr_class_tparams(c, file_id, ee, cls_tparams)
				}
			}
		}
	case ^ast.Binary_Expr:
		if e != nil {
			_check_expr_class_tparams(c, file_id, e.left, cls_tparams)
			_check_expr_class_tparams(c, file_id, e.right, cls_tparams)
		}
	case ^ast.Ts_As_Expr:
		if e != nil {
			_check_expr_class_tparams(c, file_id, e.expression, cls_tparams)
			_check_type_node_class_tparams(c, file_id, e.type_annotation, cls_tparams)
		}
	case ^ast.Ts_Satisfies_Expr:
		if e != nil {
			_check_expr_class_tparams(c, file_id, e.expression, cls_tparams)
			_check_type_node_class_tparams(c, file_id, e.type_annotation, cls_tparams)
		}
	case ^ast.Ts_Type_Assertion:
		if e != nil {
			_check_expr_class_tparams(c, file_id, e.expression, cls_tparams)
			_check_type_node_class_tparams(c, file_id, e.type_annotation, cls_tparams)
		}
	}
}

@(private = "file")
_check_type_node_class_tparams :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	tn: ast.Ts_Type,
	cls_tparams: []ct.Type_Id,
) {
	if tn == nil {
		return
	}
	#partial switch n in tn {
	case ^ast.Ts_Type_Reference:
		if n != nil {
			if n.qualified == nil {
				if atom, ok := lookup_pb_atom(c, n.ident.name); ok {
					if sym := binder.resolve_name(c.pb, file_id, n.id, atom, binder.SYMBOL_TYPE_MASK | {.Alias}); sym != binder.SYMBOL_ID_NONE {
						canon := binder.get_canonical_symbol(c.pb, sym)
						for tp in cls_tparams {
							if tpd := ct.store_type_param(&c.store, tp); tpd != nil && tpd.symbol == canon {
								emit_diag(c, file_id, n.span, diag.DIAG_T_INVALID_TYPE_PARAM, "static_member_class_tparam")
								break
							}
						}
					}
				}
			}
			if n.type_arguments != nil {
				for ta in n.type_arguments.params {
					_check_type_node_class_tparams(c, file_id, ta, cls_tparams)
				}
			}
		}
	case ^ast.Ts_Array_Type:
		if n != nil { _check_type_node_class_tparams(c, file_id, n.element_type, cls_tparams) }
	case ^ast.Ts_Union_Type:
		if n != nil {
			for sub in n.types { _check_type_node_class_tparams(c, file_id, sub, cls_tparams) }
		}
	case ^ast.Ts_Intersection_Type:
		if n != nil {
			for sub in n.types { _check_type_node_class_tparams(c, file_id, sub, cls_tparams) }
		}
	case ^ast.Ts_Parenthesized_Type:
		if n != nil { _check_type_node_class_tparams(c, file_id, n.type_annotation, cls_tparams) }
	}
}

