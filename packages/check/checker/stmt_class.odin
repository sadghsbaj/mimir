#+vet explicit-allocators
// Class declarations, heritage, implements/override checks, derived constructors, and overloads.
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
// Class Declarations (Heritage, Implements, Abstract, Override, Member Bodies)
// =============================================================================

// Verify TS2411 / TS2413: every explicitly declared property on an interface or class
// must be assignable to every matching index signature (`string` or `number`), and a
// `number` index value type must be assignable to the `string` index value type when both exist.
@(private = "package")
_check_object_index_signature_compat :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	type_id: ct.Type_Id,
	fallback_span: sp.Span,
) {
	obj := ct.store_object(&c.store, type_id)
	obj_indexes := ct.object_index_infos(&c.store, obj)
	if obj == nil || len(obj_indexes) == 0 {
		return
	}

	idx_count := len(obj_indexes)
	prop_count := len(ct.object_props(&c.store, obj))

	// 1. If both string and number index signatures exist, number-index value must satisfy string-index value.
	str_idx_val := ct.TYPE_NONE
	for i in 0 ..< idx_count {
		ii := ct.object_index_infos(&c.store, ct.store_object(&c.store, type_id))[i]
		if ii.key_type == ct.TYPE_STRING {
			str_idx_val = ii.value_type
			break
		}
	}
	if str_idx_val != ct.TYPE_NONE {
		for i in 0 ..< idx_count {
			ii := ct.object_index_infos(&c.store, ct.store_object(&c.store, type_id))[i]
			if ii.key_type == ct.TYPE_NUMBER {
				if ii.decl.file == file_id || ii.decl.file == binder.FILE_ID_NONE {
					_ = check_type_assignable_to(c, ii.value_type, str_idx_val, file_id, fallback_span, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
				}
			}
		}
	}

	// 2. Check each explicit property against every matching index signature (`string`, `number`, `symbol`).
	for i in 0 ..< idx_count {
		ii := ct.object_index_infos(&c.store, ct.store_object(&c.store, type_id))[i]
		if ii.key_type != ct.TYPE_STRING && ii.key_type != ct.TYPE_NUMBER && ii.key_type != ct.TYPE_ES_SYMBOL {
			continue
		}
		is_ctor_obj := .Is_Constructor_Type in ct.store_object_flags(&c.store, type_id)
		for j in 0 ..< prop_count {
			p := ct.object_props(&c.store, ct.store_object(&c.store, type_id))[j]
			if is_ctor_obj && atom_str(c, p.name) == "prototype" {
				continue
			}
			if p.decl.file != file_id && p.decl.file != binder.FILE_ID_NONE && _should_suppress_diags_for_file(c, p.decl.file) {
				continue
			}
			if (ii.decl.file != file_id && ii.decl.file != binder.FILE_ID_NONE) &&
				(p.decl.file != file_id && p.decl.file != binder.FILE_ID_NONE) {
				continue
			}
			pname := atom_str(c, p.name)
			if len(pname) > 0 && pname[0] == '#' {
				continue
			}
			is_sym_key := _is_unique_symbol_key_str(pname)
			if ii.key_type == ct.TYPE_ES_SYMBOL {
				if !is_sym_key {
					continue
				}
			} else if ii.key_type == ct.TYPE_NUMBER {
				if is_sym_key || !_is_numeric_prop_name(pname) {
					continue
				}
			} else {
				// `string` index signature applies to string/numeric keys, NOT symbol keys.
				if is_sym_key {
					continue
				}
			}
			prop_t := p.type_id
			if (.Optional in p.flags) && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
				prop_t, _ = ct.make_union2(&c.store, prop_t, ct.TYPE_UNDEFINED)
			}
			err_span := _decl_span_or_fallback(c, p.decl, file_id, _decl_span_or_fallback(c, ii.decl, file_id, fallback_span))
			_ = check_type_assignable_to(c, prop_t, ii.value_type, file_id, err_span, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
		}
	}
}

@(private = "package")
check_class_node :: proc(c: ^Checker, file_id: binder.File_Id, cls: ^ast.Class_Node) {
	if cls == nil {
		return
	}
	if len(cls.decorators) > 0 && !_is_declaration_file(c, file_id) && (.Declare not_in cls.flags) {
		_check_es_class_decorators(c, file_id, cls.decorators)
	}
	cls_sym := _node_symbol(c, file_id, cls.id)
	inst_t := get_declared_type_of_symbol(c, cls_sym) if cls_sym != binder.SYMBOL_ID_NONE else ct.TYPE_ANY
	ensure_object_members_resolved(c, inst_t)
	ctor_t := get_type_of_symbol(c, cls_sym) if cls_sym != binder.SYMBOL_ID_NONE else ct.TYPE_ANY
	_check_object_index_signature_compat(c, file_id, inst_t, cls.span)
	if ctor_t != ct.TYPE_NONE && ctor_t != ct.TYPE_ANY && ctor_t != ct.TYPE_ERROR {
		ensure_object_members_resolved(c, ctor_t)
		_check_object_index_signature_compat(c, file_id, ctor_t, cls.span)
	}

	is_abstract_class := .Abstract in cls.flags
	inst_this_t := inst_t
	if inst_obj := ct.store_object(&c.store, inst_t); inst_obj != nil && inst_obj.this_type != ct.TYPE_NONE {
		inst_this_t = inst_obj.this_type
	}

	// 1. Validate `implements` clauses against instance type!
	for impl in cls.implements {
		if impl == nil {
			continue
		}
		iface_t := _resolve_implements_clause(c, file_id, impl)
		if iface_t != ct.TYPE_NONE && iface_t != ct.TYPE_ERROR {
			check_iface_t := _instantiate_interface_this_for_implements(c, iface_t, inst_this_t)
			if check_type_assignable_to(c, inst_t, check_iface_t, file_id, impl.span, diag.DIAG_T_CLASS_IMPLEMENTS) {
				_check_implements_member_visibility(c, file_id, inst_t, check_iface_t, impl.span)
			}
		}
	}

	// 2. Validate abstract, override, and member-compatibility rules against base class.
	// Resolve the class's OWN `extends` superclass explicitly when `cls` merges with interfaces
	// (e.g. `interface Q extends TypedQB, QueryPromise {} class Q extends QueryPromise {}`)
	// instead of assuming `ibases[0]`, which may come from a merged interface declaration!
	base_t := ct.TYPE_NONE
	if inst_obj := ct.store_object(&c.store, inst_t); inst_obj != nil {
		ibases := ct.object_base_types(&c.store, inst_obj)
		if cls.super_class != nil {
			is_merged_multi := cls_sym != binder.SYMBOL_ID_NONE && binder.symbol_has_multiple_decls(binder.get_symbol(c.pb, cls_sym))
			if !is_merged_multi && len(ibases) > 0 {
				base_t = ibases[0]
			} else {
				save_diags := c.diags
				c.diags = nil
				own_base := _resolve_heritage_expr_as_type(c, file_id, cls.id, cls.super_class, cls.super_type_arguments, cls_sym, ast.expr_span(cls.super_class), true)
				c.diags = save_diags
				if own_base != ct.TYPE_NONE && own_base != ct.TYPE_ERROR {
					base_t = own_base
				} else if len(ibases) > 0 && !is_merged_multi {
					base_t = ibases[0]
				}
			}
		}
		if len(ibases) > 0 {
			_check_extends_member_compat(c, file_id, inst_t, cls.span, true)
		}
		if base_t != ct.TYPE_NONE {
			_check_static_extends_compat(c, file_id, ctor_t, base_t, cls.span)
			// TS2675: Cannot extend a class whose constructor is marked as private.
			if c.diags != nil && !_should_suppress_diags_for_file(c, file_id) && cls.super_class != nil {
				_check_extends_private_constructor(c, file_id, cls, base_t, cls_sym)
			}
		}
	}
	// TS2315: Non-generic base class given type arguments (`class B extends A<number>`).
	if cls.super_class != nil && cls.super_type_arguments != nil && len(cls.super_type_arguments.params) > 0 &&
		c.diags != nil && !_should_suppress_diags_for_file(c, file_id) {
		_check_extends_non_generic_type_args(c, file_id, cls, base_t)
	}
	// TS2562: Base class expressions cannot reference class type parameters (`class Gen<T> extends base<T>() {}`).
	if cls.super_class != nil && cls.type_parameters != nil && len(cls.type_parameters.params) > 0 &&
		c.diags != nil && !_should_suppress_diags_for_file(c, file_id) {
		_check_base_expr_class_tparams(c, file_id, cls)
	}

	if !is_abstract_class && base_t != ct.TYPE_NONE {
		// Concrete class must implement all inherited abstract members!
		// When `base_t` is an unresolved generic `.Reference`, inspect `target` directly
		// since `.Abstract` flags are invariant across type-argument instantiations.
		abs_base_t := base_t
		if bh := ct.store_header(&c.store, base_t); bh != nil && bh.kind == .Object &&
			(.Reference in bh.object_flags) && (.Members_Resolved not_in bh.object_flags) {
			if bobj := ct.store_object(&c.store, base_t); bobj != nil && bobj.target != ct.TYPE_NONE {
				abs_base_t = bobj.target
			}
		}
		ensure_object_members_resolved(c, abs_base_t)
		if bobj := ct.store_object(&c.store, abs_base_t); bobj != nil {
			inst_obj := ct.store_object(&c.store, inst_t)
			for bp in ct.object_props(&c.store, bobj) {
				if .Abstract not_in bp.flags {
					continue
				}
				if ip, ok := ct.object_find_prop(&c.store, inst_obj, bp.name); !ok || (.Abstract in ip.flags) {
					emit_diag(
						c,
						file_id,
						cls.span,
						diag.DIAG_T_ABSTRACT_CLASS_NEW,
						"missing_abstract_member",
						atom_str(c, bp.name),
						atom_str(c, binder.get_symbol(c.pb, cls_sym).name) if cls_sym != binder.SYMBOL_ID_NONE else "class",
						"non-abstract class does not implement inherited abstract member",
					)
				}
			}
		}
	}

	// 3. Check all class body elements with active class context (polymorphic `this` for instance members)!
	save_cls := c.cur_class_sym
	save_this := c.cur_this_type
	save_ctor := c.in_constructor_of_class
	save_field_init := c.in_class_field_init
	c.cur_class_sym = cls_sym
	c.cur_this_type = inst_this_t
	c.in_constructor_of_class = binder.SYMBOL_ID_NONE
	c.in_class_field_init = false
	defer {
		c.cur_class_sym = save_cls
		c.cur_this_type = save_this
		c.in_constructor_of_class = save_ctor
		c.in_class_field_init = save_field_init
	}

	if cls.body == nil {
		return
	}

	cls_is_ambient := (.Declare in cls.flags) || _is_declaration_file(c, file_id) || _node_in_ambient_module(c, file_id, cls.id)

	// TS2808: A get accessor must be at least as accessible as its corresponding setter.
	if c.diags != nil && !_should_suppress_diags_for_file(c, file_id) {
		_check_class_accessor_accessibility_pairs(c, file_id, cls.body.body)
	}

	for elem, elem_idx in cls.body.body {
		c.instantiation_count = 0
		c.complexity_limit_emitted = false
		switch el in elem {
		case ^ast.Static_Block:
			if el != nil {
				c.cur_this_type = ctor_t
				c.in_class_field_init = true
				_check_stmt_list(c, file_id, el.body)
				c.in_class_field_init = false
				c.cur_this_type = inst_this_t
			}

		case ^ast.Ts_Index_Signature:
			continue

		case ^ast.Property_Definition:
			if el == nil {
				continue
			}
			if (.Abstract in el.flags) && !is_abstract_class {
				emit_diag(c, file_id, el.span, diag.DIAG_T_ABSTRACT_IN_CONCRETE, "abstract_member_in_concrete_class")
			}
			if (.Definite in el.flags) && el.type_annotation == nil && !cls_is_ambient && (.Declare not_in el.flags) {
				emit_diag(c, file_id, el.span, diag.DIAG_T_DEFINITE_ASSIGNMENT, "definite_assignment_needs_type_annotation", "type annotation", "!")
			}
			_check_override_flag(c, file_id, el.span, el.key, .Computed in el.flags, .Override in el.flags, .Static in el.flags, base_t, cls_is_ambient || (.Declare in el.flags), .Abstract in el.flags)

			c.cur_this_type = ctor_t if (.Static in el.flags) else inst_this_t
			if el.value != nil {
				c.in_class_field_init = true
				ann_t := get_type_from_type_annotation(c, file_id, el.type_annotation)
				if ann_t != ct.TYPE_NONE && (.Optional in el.flags) && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
					ann_t, _ = ct.make_union2(&c.store, ann_t, ct.TYPE_UNDEFINED)
				}
				val_t := check_expr(c, file_id, el.value, ann_t)
				if ann_t != ct.TYPE_NONE {
					_ = check_type_assignable_to(c, val_t, ann_t, file_id, el.span)
				}
				if (.Static not_in el.flags) && c.opts.target < .ES2022 && c.diags != nil && !cls_is_ambient && (.Declare not_in el.flags) && !_is_declaration_file(c, file_id) {
					_check_field_init_ctor_shadowing(c, file_id, cls, el.value)
				}
				c.in_class_field_init = false
			}
			c.cur_this_type = inst_this_t

		case ^ast.Accessor_Property:
			if el == nil {
				continue
			}
			if (.Abstract in el.flags) && !is_abstract_class {
				emit_diag(c, file_id, el.span, diag.DIAG_T_ABSTRACT_IN_CONCRETE, "abstract_member_in_concrete_class")
			}
			if (.Definite in el.flags) && el.type_annotation == nil && !cls_is_ambient && (.Declare not_in el.flags) {
				emit_diag(c, file_id, el.span, diag.DIAG_T_DEFINITE_ASSIGNMENT, "definite_assignment_needs_type_annotation", "type annotation", "!")
			}
			if c.opts.no_implicit_any && !cls_is_ambient && (.Declare not_in el.flags) && el.type_annotation == nil && el.value == nil && !_is_js_file_id(c, file_id) {
				// TS7008: Unannotated `accessor` member implicitly has `any` type unless inferred from constructor or static block.
				if key_atom, key_ok := _property_key_atom(c, file_id, el.key, .Computed in el.flags); key_ok {
					owner_t := ctor_t if (.Static in el.flags) else inst_t
					if prop, has_prop := get_property_of_type(c, owner_t, key_atom); has_prop && prop.type_id == ct.TYPE_ANY {
						if !_class_auto_accessor_assigned_in_init_block(c, file_id, cls.body.body, key_atom, .Static in el.flags) {
							emit_diag(c, file_id, el.span, diag.DIAG_T_IMPLICIT_ANY, "implicit_any_member", "type annotation", atom_str(c, key_atom))
						}
					}
				}
			}
			_check_override_flag(c, file_id, el.span, el.key, .Computed in el.flags, .Override in el.flags, .Static in el.flags, base_t, cls_is_ambient || (.Declare in el.flags), .Abstract in el.flags)
			c.cur_this_type = ctor_t if (.Static in el.flags) else inst_this_t
			if el.value != nil {
				c.in_class_field_init = true
				ann_t := get_type_from_type_annotation(c, file_id, el.type_annotation)
				if ann_t != ct.TYPE_NONE && (.Optional in el.flags) && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
					ann_t, _ = ct.make_union2(&c.store, ann_t, ct.TYPE_UNDEFINED)
				}
				val_t := check_expr(c, file_id, el.value, ann_t)
				if ann_t != ct.TYPE_NONE {
					_ = check_type_assignable_to(c, val_t, ann_t, file_id, el.span)
				}
				if (.Static not_in el.flags) && c.opts.target < .ES2022 && c.diags != nil && !cls_is_ambient && (.Declare not_in el.flags) && !_is_declaration_file(c, file_id) {
					_check_field_init_ctor_shadowing(c, file_id, cls, el.value)
				}
				c.in_class_field_init = false
			}
			c.cur_this_type = inst_this_t

		case ^ast.Method_Definition:
			if el == nil || el.value == nil {
				continue
			}
			if (.Abstract in el.flags) && !is_abstract_class {
				emit_diag(c, file_id, el.span, diag.DIAG_T_ABSTRACT_IN_CONCRETE, "abstract_member_in_concrete_class")
			}
			if cls_is_ambient {
				if .Async in el.value.flags {
					emit_diag(c, file_id, el.span, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, "async_in_ambient_context", "non-async method", "async")
				}
				if .Generator in el.value.flags {
					emit_diag(c, file_id, el.span, diag.DIAG_T_INVALID_AMBIENT_CONTEXT, "generator_in_ambient_context", "non-generator method", "generator")
				}
			}
			if el.kind == .Constructor {
				if c.opts.erasable_syntax_only && (.Declare not_in cls.flags) && !_is_declaration_file(c, file_id) && el.value.params != nil {
					for &p in el.value.params.items {
						if p.accessibility != .None || (.Readonly in p.flags) || (.Override in p.flags) {
							emit_diag(c, file_id, p.span, diag.DIAG_T_NON_ERASABLE_SYNTAX, "erasable_syntax_only", "erasable syntax", "parameter property")
						}
					}
				}
				if cls.super_class != nil && (.Declare not_in cls.flags) && el.value.body != nil &&
					c.diags != nil && !_should_suppress_diags_for_file(c, file_id) {
					if _, is_null_super := ast.expr_without_parens(cls.super_class).(^ast.Null_Literal); !is_null_super {
						_check_derived_ctor_super(c, file_id, el.value)
					} else {
						_check_null_extends_ctor_no_super(c, file_id, el.value)
					}
				}
			} else {
				_check_override_flag(c, file_id, el.span, el.key, .Computed in el.flags, .Override in el.flags, .Static in el.flags, base_t, cls_is_ambient || (.Declare in el.flags), .Abstract in el.flags)
			}
			c.cur_this_type = ctor_t if (.Static in el.flags) else inst_this_t
			ctor_cls := cls_sym if el.kind == .Constructor else binder.SYMBOL_ID_NONE
			is_getter := el.kind == .Get && el.value.body != nil && (.Declare not_in cls.flags) && (.Abstract not_in el.flags) && !_is_declaration_file(c, file_id)
			setter_ctx_param := ct.TYPE_NONE
			if el.kind == .Set && el.value.params != nil && len(el.value.params.items) > 0 && el.value.params.items[0].type_annotation == nil {
				if key_atom, key_ok := _property_key_atom(c, file_id, el.key, .Computed in el.flags); key_ok {
					owner_t := ctor_t if (.Static in el.flags) else inst_t
					if prop, has_prop := get_property_of_type(c, owner_t, key_atom); has_prop && (.Get_Accessor in prop.flags) {
						if prop.write_type_id != ct.TYPE_NONE && prop.write_type_id != ct.TYPE_ANY {
							setter_ctx_param = prop.write_type_id
						} else if prop.type_id != ct.TYPE_NONE {
							setter_ctx_param = prop.type_id
						}
					}
				}
			}
			is_ambient_priv_method := cls_is_ambient && el.accessibility == .Private && el.value.body == nil
			_check_function_declaration(c, file_id, el.value, ctor_cls, true, is_getter, setter_ctx_param, is_ambient_priv_method)
			if el.kind == .Set && el.value.body != nil {
				_check_setter_no_return_value(c, file_id, el.value.body.statements)
			}
			if elem_idx > 0 && el.value.body != nil && (.Declare not_in cls.flags) &&
				c.diags != nil && !_should_suppress_diags_for_file(c, file_id) {
				if prev_md, is_prev_md := cls.body.body[elem_idx - 1].(^ast.Method_Definition); is_prev_md &&
					prev_md != nil && prev_md.value != nil && prev_md.value.body == nil &&
					(.Abstract not_in prev_md.flags) && prev_md.kind == el.kind &&
					(.Static in prev_md.flags) == (.Static in el.flags) {
					_check_class_method_overloads_compat(c, file_id, cls, elem_idx, el, inst_t, ctor_t)
				}
			}
			c.cur_this_type = inst_this_t
		}
	}

	// 4. Verify `strictPropertyInitialization` on uninitialized instance fields.
	check_class_property_initialization(c, file_id, cls)
}

// TS2415 / TS2416 / TS2423 / TS2430 / TS2610 / TS2611 / TS2320: Verify each declared own member
// on a derived class or interface is compatible with any matching member on its base class/interfaces,
// and verify multiple bases of an interface do not conflict with each other.
// Performance guard: runs ONLY in `stmt.odin` and early-returns on suppressed/lib files!
@(private = "package")
_check_extends_member_compat :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	derived_t: ct.Type_Id,
	fallback_span: sp.Span,
	is_class_check: bool = false,
	iface_sym: binder.Symbol_Id = binder.SYMBOL_ID_NONE,
) {
	if c.diags == nil || _should_suppress_diags_for_file(c, file_id) {
		return
	}
	dobj := ct.store_object(&c.store, derived_t)
	dbases := ct.object_base_types(&c.store, dobj)
	dprops := ct.object_props(&c.store, dobj)
	if dobj == nil || len(dbases) == 0 {
		return
	}

	derived_this_t := dobj.this_type if dobj.this_type != ct.TYPE_NONE else derived_t

	bases_stack: [8]ct.Type_Id = ---
	bases, bases_heap := _stack_or_heap_copy(dbases, bases_stack[:], c.heap_alloc)
	defer if bases_heap {
		delete(bases, c.heap_alloc)
	}

	// TS2320: Interface extending multiple bases must not inherit conflicting members from distinct
	// `extends` heritage clauses (do NOT flag constituents of a single intersection type alias).
	if !is_class_check && len(bases) >= 2 && _interface_extends_clause_count(c, iface_sym) >= 2 {
		_check_interface_multi_base_conflicts(c, file_id, dobj, derived_this_t, bases, fallback_span)
	}

	// TS2415 / TS2430: Check derived index signatures against base index signatures.
	dindexes := ct.object_index_infos(&c.store, dobj)
	if len(dindexes) > 0 {
		idx_stack: [4]ct.Index_Info = ---
		idx_snap, idx_heap := _stack_or_heap_copy(dindexes, idx_stack[:], c.heap_alloc)
		defer if idx_heap {
			delete(idx_snap, c.heap_alloc)
		}
		for base_t in bases {
			if base_t == ct.TYPE_NONE || base_t == ct.TYPE_ERROR {
				continue
			}
			check_base_t := _instantiate_interface_this_for_implements(c, base_t, derived_this_t)
			for di in idx_snap {
				if base_val_t, has_bi := get_index_value_of_type(c, check_base_t, di.key_type); has_bi {
					if !is_type_assignable_to(c, di.value_type, base_val_t) {
						emit_assign_error(c, file_id, fallback_span, diag.DIAG_T_CLASS_IMPLEMENTS, di.value_type, base_val_t, "incompatible_index_override")
					}
				}
			}
		}
	}

	if len(dprops) == 0 {
		return
	}

	has_own_prop := false
	for dp in dprops {
		if .Inherited in dp.flags {
			continue
		}
		if dp.decl.file != file_id && dp.decl.file != binder.FILE_ID_NONE {
			continue
		}
		pname := atom_str(c, dp.name)
		if len(pname) > 0 && pname[0] == '#' {
			continue
		}
		has_own_prop = true
		break
	}
	if !has_own_prop {
		return
	}

	props_stack: [32]ct.Prop_Info = ---
	props, props_heap := _stack_or_heap_copy(dprops, props_stack[:], c.heap_alloc)
	defer if props_heap {
		delete(props, c.heap_alloc)
	}

	// A class can only have a single `extends` clause, so `len(bases) >= 2` means the base
	// was a flattened intersection mixin (e.g. `mixin(BaseClass)` -> `MixinClass & BaseClass`).
	if is_class_check && !_is_declaration_file(c, file_id) && len(bases) >= 2 {
		_check_intersection_base_accessor_compat_members(c, file_id, bases, props, fallback_span)
	}

	for base_t in bases {
		if base_t == ct.TYPE_NONE || base_t == ct.TYPE_ERROR {
			continue
		}
		if ct.store_kind(&c.store, base_t) == .Intersection {
			if is_class_check && !_is_declaration_file(c, file_id) {
				_check_intersection_base_accessor_compat(c, file_id, base_t, props, fallback_span)
			}
			continue
		}
		if ct.store_kind(&c.store, base_t) != .Object {
			continue
		}
		check_base_t := _instantiate_interface_this_for_implements(c, base_t, derived_this_t)
		base_flags := ct.store_object_flags(&c.store, check_base_t)
		is_lazy_ref := (.Reference in base_flags) && (.Members_Resolved not_in base_flags)
		if !is_lazy_ref {
			ensure_object_members_resolved(c, check_base_t)
		}

		for dp in props {
			if .Inherited in dp.flags {
				continue
			}
			if dp.decl.file != file_id && dp.decl.file != binder.FILE_ID_NONE {
				continue
			}
			// ES `#private` fields are per-class branded, not polymorphic overrides.
			pname := atom_str(c, dp.name)
			if len(pname) > 0 && pname[0] == '#' {
				continue
			}

			bp: ct.Prop_Info
			has_bp := false
			if is_lazy_ref {
				bp, has_bp = get_instantiated_property_of_ref(c, check_base_t, dp.name)
			} else {
				bobj := ct.store_object(&c.store, check_base_t)
				if bobj == nil {
					break
				}
				if bp_ptr, ok := ct.object_find_prop(&c.store, bobj, dp.name); ok && bp_ptr != nil {
					bp = bp_ptr^
					has_bp = true
				}
			}
			if !has_bp {
				continue
			}

			err_span := _decl_span_or_fallback(c, dp.decl, file_id, fallback_span)

			// TS2415: Base `private` member cannot be redeclared in a derived class/interface.
			if (.Private in bp.flags) && dp.decl != bp.decl {
				emit_diag(c, file_id, err_span, diag.DIAG_T_CLASS_IMPLEMENTS, "incompatible_override_private", "non-private base member", pname)
				continue
			}
			// Optional derived member cannot override required base member.
			if (.Optional in dp.flags) && (.Optional not_in bp.flags) {
				emit_diag(c, file_id, err_span, diag.DIAG_T_CLASS_IMPLEMENTS, "incompatible_override_optional", "required member", pname)
				continue
			}
			// Visibility cannot narrow (`public` -> `protected`/`private`, `protected` -> `private`).
			if ((.Public in bp.flags) && ((.Private in dp.flags) || (.Protected in dp.flags))) ||
				((.Protected in bp.flags) && (.Private in dp.flags)) {
				emit_diag(c, file_id, err_span, diag.DIAG_T_CLASS_IMPLEMENTS, "incompatible_override_visibility", "compatible visibility", pname)
				continue
			}

			// TS2610 / TS2611 / TS2423: Class member kind compatibility (accessor vs property vs method).
			// Only applies when the base member is declared on a concrete (non-ambient, non-interface) class.
			if is_class_check && dp.decl != bp.decl && !_is_declaration_file(c, file_id) && _prop_is_concrete_class_member(c, bp) {
				base_is_acc := _prop_is_accessor(c, bp)
				der_is_acc := _prop_is_accessor(c, dp)
				base_is_method := .Method in bp.flags
				der_is_method := .Method in dp.flags
				if base_is_acc && !der_is_acc && !der_is_method && (.Abstract not_in dp.flags) && (.Abstract not_in bp.flags) {
					emit_diag(c, file_id, err_span, diag.DIAG_T_CLASS_IMPLEMENTS, "property_overrides_accessor", "accessor", pname)
					continue
				}
				if !base_is_acc && !base_is_method && der_is_acc && (.Abstract not_in bp.flags) {
					emit_diag(c, file_id, err_span, diag.DIAG_T_CLASS_IMPLEMENTS, "accessor_overrides_property", "property", pname)
					continue
				}
				if !base_is_acc && !base_is_method && der_is_method && (.Abstract not_in bp.flags) && (.Abstract not_in dp.flags) {
					emit_diag(c, file_id, err_span, diag.DIAG_T_CLASS_IMPLEMENTS, "method_overrides_property", "property", pname)
					continue
				}
				if base_is_method && der_is_acc {
					emit_diag(c, file_id, err_span, diag.DIAG_T_CLASS_IMPLEMENTS, "accessor_overrides_method", "method", pname)
					continue
				}
			}

			dp_t := dp.type_id
			if (.Optional in dp.flags) && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
				dp_t, _ = ct.make_union2(&c.store, dp_t, ct.TYPE_UNDEFINED)
			}
			bp_t := bp.type_id
			if (.Optional in bp.flags) && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
				bp_t, _ = ct.make_union2(&c.store, bp_t, ct.TYPE_UNDEFINED)
			}
			if !is_type_assignable_to(c, dp_t, bp_t) {
				emit_assign_error(c, file_id, err_span, diag.DIAG_T_CLASS_IMPLEMENTS, dp_t, bp_t, "incompatible_override")
			}
		}
	}
}

@(private = "file", require_results)
_decl_span_or_fallback :: proc(
	c: ^Checker,
	decl: binder.Node_Ref,
	file_id: binder.File_Id,
	fallback: sp.Span,
) -> sp.Span {
	if decl.file != file_id || decl.node == syntax.NODE_ID_NONE {
		return fallback
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil || int(decl.node) >= len(f.nodes) {
		return fallback
	}
	#partial switch n in f.nodes[decl.node] {
	case ^ast.Method_Definition:
		return n.span if n != nil else fallback
	case ^ast.Property_Definition:
		return n.span if n != nil else fallback
	case ^ast.Accessor_Property:
		return n.span if n != nil else fallback
	case ^ast.Ts_Property_Signature:
		return n.span if n != nil else fallback
	case ^ast.Ts_Method_Signature:
		return n.span if n != nil else fallback
	}
	return fallback
}

@(private = "file")
_Derived_Ctor_Scan :: struct {
	c:                         ^Checker,
	file_id:                   binder.File_Id,
	found_super:               bool,
	has_object_return:         bool,
	emitted_this_before_super: bool,
}

@(private = "file")
_check_derived_ctor_super :: proc(c: ^Checker, file_id: binder.File_Id, ctor_fn: ^ast.Function_Node) {
	if ctor_fn == nil || ctor_fn.body == nil {
		return
	}
	scan := _Derived_Ctor_Scan{
		c       = c,
		file_id = file_id,
	}
	super_called := false
	_scan_ctor_stmts(&scan, ctor_fn.body.statements, &super_called)
	if !scan.found_super && !scan.has_object_return {
		emit_diag(c, file_id, ctor_fn.span, diag.DIAG_T_SUPER_CALL_REQUIRED, "missing_super_call", "super()", "derived constructor without super()")
	}
}

@(private = "file")
_scan_ctor_stmts :: proc(scan: ^_Derived_Ctor_Scan, stmts: []ast.Stmt, super_called: ^bool) {
	for s in stmts {
		_scan_ctor_stmt(scan, s, super_called)
	}
}

@(private = "file")
_scan_ctor_stmt :: proc(scan: ^_Derived_Ctor_Scan, stmt: ast.Stmt, super_called: ^bool) {
	if stmt == nil {
		return
	}
	#partial switch s in stmt {
	case ^ast.Block_Stmt:
		if s != nil {
			_scan_ctor_stmts(scan, s.body, super_called)
		}
	case ^ast.Expr_Stmt:
		if s != nil {
			_scan_ctor_expr(scan, s.expression, super_called)
		}
	case ^ast.Variable_Declaration:
		if s != nil {
			for &d in s.declarations {
				if d.init != nil {
					_scan_ctor_expr(scan, d.init, super_called)
				}
			}
		}
	case ^ast.Return_Stmt:
		if s != nil {
			if s.argument != nil {
				_scan_ctor_expr(scan, s.argument, super_called)
				scan.has_object_return = true
			}
		}
	case ^ast.Throw_Stmt:
		if s != nil {
			_scan_ctor_expr(scan, s.argument, super_called)
		}
	case ^ast.If_Stmt:
		if s != nil {
			_scan_ctor_expr(scan, s.test, super_called)
			c_called := super_called^
			_scan_ctor_stmt(scan, s.consequent, &c_called)
			a_called := super_called^
			if s.alternate != nil {
				_scan_ctor_stmt(scan, s.alternate, &a_called)
			}
			if c_called && a_called {
				super_called^ = true
			}
		}
	case ^ast.Try_Stmt:
		if s != nil {
			t_called := super_called^
			if s.block != nil {
				_scan_ctor_stmts(scan, s.block.body, &t_called)
			}
			c_called := super_called^
			if s.handler != nil && s.handler.body != nil {
				_scan_ctor_stmts(scan, s.handler.body.body, &c_called)
			}
			if t_called && (s.handler == nil || c_called) {
				super_called^ = true
			}
			if s.finalizer != nil {
				_scan_ctor_stmts(scan, s.finalizer.body, super_called)
			}
		}
	case ^ast.Switch_Stmt:
		if s != nil {
			_scan_ctor_expr(scan, s.discriminant, super_called)
			for cs in s.cases {
				if cs == nil {
					continue
				}
				if cs.test != nil {
					_scan_ctor_expr(scan, cs.test, super_called)
				}
				branch_called := super_called^
				_scan_ctor_stmts(scan, cs.consequent, &branch_called)
			}
		}
	case ^ast.While_Stmt:
		if s != nil {
			_scan_ctor_expr(scan, s.test, super_called)
			body_called := super_called^
			_scan_ctor_stmt(scan, s.body, &body_called)
		}
	case ^ast.Do_While_Stmt:
		if s != nil {
			body_called := super_called^
			_scan_ctor_stmt(scan, s.body, &body_called)
			_scan_ctor_expr(scan, s.test, &body_called)
		}
	case ^ast.For_Stmt:
		if s != nil {
			switch init in s.init {
			case ^ast.Variable_Declaration:
				_scan_ctor_stmt(scan, init, super_called)
			case ast.Expr:
				_scan_ctor_expr(scan, init, super_called)
			}
			if s.test != nil {
				_scan_ctor_expr(scan, s.test, super_called)
			}
			body_called := super_called^
			_scan_ctor_stmt(scan, s.body, &body_called)
			if s.update != nil {
				_scan_ctor_expr(scan, s.update, &body_called)
			}
		}
	case ^ast.For_In_Stmt:
		if s != nil {
			_scan_ctor_expr(scan, s.right, super_called)
			body_called := super_called^
			_scan_ctor_stmt(scan, s.body, &body_called)
		}
	case ^ast.For_Of_Stmt:
		if s != nil {
			_scan_ctor_expr(scan, s.right, super_called)
			body_called := super_called^
			_scan_ctor_stmt(scan, s.body, &body_called)
		}
	case ^ast.Labeled_Stmt:
		if s != nil {
			_scan_ctor_stmt(scan, s.body, super_called)
		}
	}
}

@(private = "file")
_scan_ctor_expr :: proc(scan: ^_Derived_Ctor_Scan, expr: ast.Expr, super_called: ^bool) {
	if expr == nil {
		return
	}
	#partial switch e in expr {
	// Never descend into nested function/class scopes (their `this` is deferred or bound to inner scope).
	case ^ast.Function_Node, ^ast.Arrow_Function_Expr, ^ast.Class_Node:
		return
	case ^ast.This_Expr:
		if e != nil && !super_called^ && !scan.emitted_this_before_super {
			emit_diag(scan.c, scan.file_id, e.span, diag.DIAG_T_SUPER_CALL_REQUIRED, "this_before_super", "super()", "this")
			scan.emitted_this_before_super = true
		}
	case ^ast.Call_Expr:
		if e == nil {
			return
		}
		if _, is_super := ast.expr_without_parens(e.callee).(^ast.Super_Expr); is_super {
			// Evaluate `super(...)` arguments BEFORE `super()` completes (so `super(this.y)` is flagged!).
			for arg in e.arguments {
				if sp_el, is_sp := arg.(^ast.Spread_Element); is_sp && sp_el != nil {
					_scan_ctor_expr(scan, sp_el.argument, super_called)
				} else if ae, ok := ast.argument_as_expr(arg); ok {
					_scan_ctor_expr(scan, ae, super_called)
				}
			}
			scan.found_super = true
			super_called^ = true
			return
		}
		_scan_ctor_expr(scan, e.callee, super_called)
		for arg in e.arguments {
			if sp_el, is_sp := arg.(^ast.Spread_Element); is_sp && sp_el != nil {
				_scan_ctor_expr(scan, sp_el.argument, super_called)
			} else if ae, ok := ast.argument_as_expr(arg); ok {
				_scan_ctor_expr(scan, ae, super_called)
			}
		}
	case ^ast.New_Expr:
		if e != nil {
			_scan_ctor_expr(scan, e.callee, super_called)
			for arg in e.arguments {
				if sp_el, is_sp := arg.(^ast.Spread_Element); is_sp && sp_el != nil {
					_scan_ctor_expr(scan, sp_el.argument, super_called)
				} else if ae, ok := ast.argument_as_expr(arg); ok {
					_scan_ctor_expr(scan, ae, super_called)
				}
			}
		}
	case ^ast.Assignment_Expr:
		if e != nil {
			#partial switch l in e.left {
			case ^ast.Computed_Member_Expr:
				_scan_ctor_expr(scan, l, super_called)
			case ^ast.Static_Member_Expr:
				_scan_ctor_expr(scan, l, super_called)
			case ^ast.Private_Field_Expr:
				_scan_ctor_expr(scan, l, super_called)
			case ^ast.Ts_As_Expr:
				_scan_ctor_expr(scan, l, super_called)
			case ^ast.Ts_Satisfies_Expr:
				_scan_ctor_expr(scan, l, super_called)
			case ^ast.Ts_Non_Null_Expr:
				_scan_ctor_expr(scan, l, super_called)
			case ^ast.Ts_Type_Assertion:
				_scan_ctor_expr(scan, l, super_called)
			}
			_scan_ctor_expr(scan, e.right, super_called)
		}
	case ^ast.Binary_Expr:
		if e != nil {
			_scan_ctor_expr(scan, e.left, super_called)
			_scan_ctor_expr(scan, e.right, super_called)
		}
	case ^ast.Logical_Expr:
		if e != nil {
			_scan_ctor_expr(scan, e.left, super_called)
			rhs_called := super_called^
			_scan_ctor_expr(scan, e.right, &rhs_called)
		}
	case ^ast.Conditional_Expr:
		if e != nil {
			_scan_ctor_expr(scan, e.test, super_called)
			c_called := super_called^
			_scan_ctor_expr(scan, e.consequent, &c_called)
			a_called := super_called^
			_scan_ctor_expr(scan, e.alternate, &a_called)
			if c_called && a_called {
				super_called^ = true
			}
		}
	case ^ast.Sequence_Expr:
		if e != nil {
			for sub in e.expressions {
				_scan_ctor_expr(scan, sub, super_called)
			}
		}
	case ^ast.Unary_Expr:
		if e != nil {
			_scan_ctor_expr(scan, e.argument, super_called)
		}
	case ^ast.Update_Expr:
		if e != nil {
			#partial switch a in e.argument {
			case ^ast.Static_Member_Expr:
				_scan_ctor_expr(scan, a, super_called)
			case ^ast.Computed_Member_Expr:
				_scan_ctor_expr(scan, a, super_called)
			case ^ast.Private_Field_Expr:
				_scan_ctor_expr(scan, a, super_called)
			case ^ast.Ts_Non_Null_Expr:
				_scan_ctor_expr(scan, a, super_called)
			}
		}
	case ^ast.Static_Member_Expr:
		if e != nil {
			_scan_ctor_expr(scan, e.object, super_called)
		}
	case ^ast.Computed_Member_Expr:
		if e != nil {
			_scan_ctor_expr(scan, e.object, super_called)
			_scan_ctor_expr(scan, e.expression, super_called)
		}
	case ^ast.Private_Field_Expr:
		if e != nil {
			_scan_ctor_expr(scan, e.object, super_called)
		}
	case ^ast.Chain_Expr:
		if e != nil {
			switch ce in e.expression {
			case ^ast.Call_Expr:
				_scan_ctor_expr(scan, ce, super_called)
			case ^ast.Ts_Non_Null_Expr:
				_scan_ctor_expr(scan, ce, super_called)
			case ^ast.Computed_Member_Expr:
				_scan_ctor_expr(scan, ce, super_called)
			case ^ast.Static_Member_Expr:
				_scan_ctor_expr(scan, ce, super_called)
			case ^ast.Private_Field_Expr:
				_scan_ctor_expr(scan, ce, super_called)
			}
		}
	case ^ast.Paren_Expr:
		if e != nil {
			_scan_ctor_expr(scan, e.expression, super_called)
		}
	case ^ast.Ts_As_Expr:
		if e != nil {
			_scan_ctor_expr(scan, e.expression, super_called)
		}
	case ^ast.Ts_Satisfies_Expr:
		if e != nil {
			_scan_ctor_expr(scan, e.expression, super_called)
		}
	case ^ast.Ts_Type_Assertion:
		if e != nil {
			_scan_ctor_expr(scan, e.expression, super_called)
		}
	case ^ast.Ts_Non_Null_Expr:
		if e != nil {
			_scan_ctor_expr(scan, e.expression, super_called)
		}
	case ^ast.Array_Expr:
		if e != nil {
			for el in e.elements {
				if sp_el, is_sp := el.(^ast.Spread_Element); is_sp && sp_el != nil {
					_scan_ctor_expr(scan, sp_el.argument, super_called)
				} else if ae, ok := ast.array_elem_as_expr(el); ok {
					_scan_ctor_expr(scan, ae, super_called)
				}
			}
		}
	case ^ast.Object_Expr:
		if e != nil {
			for prop in e.properties {
				#partial switch p in prop {
				case ^ast.Object_Property:
					if p != nil {
						_scan_ctor_expr(scan, p.value, super_called)
					}
				case ^ast.Spread_Element:
					if p != nil {
						_scan_ctor_expr(scan, p.argument, super_called)
					}
				}
			}
		}
	case ^ast.Template_Literal:
		if e != nil {
			for sub in e.expressions {
				_scan_ctor_expr(scan, sub, super_called)
			}
		}
	case ^ast.Tagged_Template_Expr:
		if e != nil {
			_scan_ctor_expr(scan, e.tag, super_called)
			if e.quasi != nil {
				for sub in e.quasi.expressions {
					_scan_ctor_expr(scan, sub, super_called)
				}
			}
		}
	case ^ast.Await_Expr:
		if e != nil {
			_scan_ctor_expr(scan, e.argument, super_called)
		}
	}
}

@(private = "file", require_results)
_resolve_implements_clause :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	impl: ^ast.Ts_Class_Implements,
) -> ct.Type_Id {
	sym_id, ok := _resolve_type_name(c, file_id, impl.id, impl.expression)
	if !ok || sym_id == binder.SYMBOL_ID_NONE {
		emit_diag(c, file_id, impl.span, diag.DIAG_T_CANNOT_FIND_NAME, "cannot_find_implements_target")
		return ct.TYPE_ERROR
	}
	if resolved, r_ok := _resolve_alias(c, sym_id); r_ok {
		sym_id = resolved
	}
	if sym := binder.get_symbol(c.pb, sym_id); sym != nil && (.Type_Alias in sym.flags) {
		return _instantiate_type_alias_with_args(c, file_id, sym, impl.span, impl.type_arguments)
	}
	base_t := get_declared_type_of_symbol(c, sym_id)
	if base_obj := ct.store_object(&c.store, base_t); base_obj != nil {
		base_tparams := ct.object_type_params(&c.store, base_obj)
		if len(base_tparams) > 0 {
			tp_copy, _ := make([]ct.Type_Id, len(base_tparams), c.heap_alloc)
			defer delete(tp_copy, c.heap_alloc)
			copy(tp_copy, base_tparams)
			args, ta_ok := _resolve_and_check_type_args(c, file_id, impl.span, tp_copy, impl.type_arguments)
			defer delete(args, c.heap_alloc)
			if !ta_ok {
				return ct.TYPE_ERROR
			}
			inst, _ := ct.make_type_reference(&c.store, base_t, args)
			return inst
		}
	}
	return base_t
}

@(private = "file")
_check_override_flag :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	span: sp.Span,
	key: ast.Property_Key,
	computed: bool,
	has_override: bool,
	is_static: bool,
	base_t: ct.Type_Id,
	is_ambient_member: bool = false,
	is_abstract_member: bool = false,
) {
	if !has_override && !c.opts.no_implicit_override {
		return
	}
	key_atom, key_ok := _property_key_atom(c, file_id, key, computed)
	if !key_ok {
		// TS4127: `override` cannot be used on a member whose computed name is dynamic.
		if has_override {
			emit_diag(c, file_id, span, diag.DIAG_T_OVERRIDE_ERROR, "override_dynamic_name", "static property name", "dynamic computed property name")
		}
		return
	}
	if is_static {
		return
	}
	exists_on_base := false
	base_is_abstract := false
	if base_t != ct.TYPE_NONE {
		lookup_t := base_t
		if bh := ct.store_header(&c.store, base_t); bh != nil && bh.kind == .Object &&
			(.Reference in bh.object_flags) && (.Members_Resolved not_in bh.object_flags) {
			if bobj := ct.store_object(&c.store, base_t); bobj != nil && bobj.target != ct.TYPE_NONE {
				lookup_t = bobj.target
			}
		}
		ensure_object_members_resolved(c, lookup_t)
		if bobj := ct.store_object(&c.store, lookup_t); bobj != nil {
			if bp, found := ct.object_find_prop(&c.store, bobj, key_atom); found && bp != nil {
				exists_on_base = true
				base_is_abstract = .Abstract in bp.flags
			} else if obj_t := _get_global_object_type(c); obj_t != ct.TYPE_NONE && obj_t != ct.TYPE_ERROR {
				// Every class extending a non-null base implicitly inherits `Object.prototype`
				// members (`toString`, `valueOf`, `hasOwnProperty`, etc.), even when the base
				// interface (e.g. `interface Error` in `lib.es5.d.ts`) omits `extends Object`.
				if gobj := ct.store_object(&c.store, obj_t); gobj != nil {
					if gbp, gfound := ct.object_find_prop(&c.store, gobj, key_atom); gfound && gbp != nil {
						exists_on_base = true
					}
				}
			}
		} else if bp, found := get_property_of_type(c, lookup_t, key_atom); found {
			exists_on_base = true
			base_is_abstract = .Abstract in bp.flags
		}
	}
	if has_override && !exists_on_base {
		emit_diag(c, file_id, span, diag.DIAG_T_OVERRIDE_ERROR, "override_without_base_member", "base class member", atom_str(c, key_atom))
	} else if !has_override && exists_on_base && (!base_is_abstract || is_abstract_member) && !is_ambient_member && c.opts.no_implicit_override {
		emit_diag(c, file_id, span, diag.DIAG_T_OVERRIDE_ERROR, "missing_override_modifier", "override modifier", atom_str(c, key_atom))
	}
}

// =============================================================================
// Class/Function Overload Compat (TS2394), Static & Multi-Base Compat
// =============================================================================

@(private = "file", require_results)
_is_any_rest_type :: proc "contextless" (c: ^Checker, t: ct.Type_Id) -> bool {
	if t == ct.TYPE_ANY {
		return true
	}
	if ct.store_kind(&c.store, t) == .Object {
		if obj := ct.store_object(&c.store, t); obj != nil {
			targs := ct.object_type_args(&c.store, obj)
			if len(targs) == 1 && targs[0] == ct.TYPE_ANY {
				return true
			}
		}
	}
	return false
}

@(private = "file", require_results)
_sig_all_params_are_any :: proc "contextless" (c: ^Checker, s: ct.Signature) -> bool {
	for p, i in s.params {
		if s.has_rest && i == len(s.params) - 1 {
			if !_is_any_rest_type(c, p.type_id) {
				return false
			}
		} else if p.type_id != ct.TYPE_ANY && p.type_id != ct.TYPE_NONE {
			return false
		}
	}
	return true
}

@(private = "package", require_results)
_is_catchall_impl_sig :: proc "contextless" (c: ^Checker, sig_id: ct.Sig_Id) -> bool {
	s := ct.store_signature(&c.store, sig_id)
	if s == nil || len(s.type_params) != 0 || s.min_arg_count != 0 {
		return false
	}
	if s.this_param != ct.TYPE_NONE && s.this_param != ct.TYPE_ANY {
		return false
	}
	if s.return_type != ct.TYPE_ANY && s.return_type != ct.TYPE_NONE {
		return false
	}
	return _sig_all_params_are_any(c, s^)
}

@(private = "package", require_results)
_find_prebuilt_sig_for_node :: proc "contextless" (
	c: ^Checker,
	sigs: []ct.Sig_Id,
	file_id: binder.File_Id,
	node_id: syntax.Node_Id,
) -> ct.Sig_Id {
	for sid in sigs {
		if s := ct.store_signature(&c.store, sid); s != nil {
			if s.decl.file == file_id && s.decl.node == node_id {
				return sid
			}
		}
	}
	return ct.SIG_ID_NONE
}

@(private = "file", require_results)
_sig_param_type_at :: proc(c: ^Checker, s: ct.Signature, idx: int) -> ct.Type_Id {
	if len(s.params) == 0 {
		return ct.TYPE_NONE
	}
	if s.has_rest && idx >= len(s.params) - 1 {
		rest_t := s.params[len(s.params) - 1].type_id
		if rest_t == ct.TYPE_ANY || rest_t == ct.TYPE_ERROR {
			return rest_t
		}
		if ct.store_kind(&c.store, rest_t) == .Tuple {
			if tup := ct.store_tuple(&c.store, rest_t); tup != nil {
				if te, _, ok := _tuple_elem_type_at_index(c, tup, idx - (len(s.params) - 1)); ok {
					return te
				}
			}
			return ct.TYPE_NONE
		}
		if elem_t, ok := get_iterable_element_type(c, rest_t); ok {
			return elem_t
		}
		return ct.TYPE_ANY
	}
	if idx >= len(s.params) {
		return ct.TYPE_NONE
	}
	p := s.params[idx]
	pt := p.type_id
	if p.is_optional && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
		pt, _ = ct.make_union2(&c.store, pt, ct.TYPE_UNDEFINED)
	}
	return pt
}

@(private = "file", require_results)
_overload_return_compatible :: proc(
	c: ^Checker,
	s_ret, t_ret: ct.Type_Id,
	allow_reverse_return: bool = true,
) -> bool {
	if s_ret == ct.TYPE_NONE || t_ret == ct.TYPE_NONE ||
		t_ret == ct.TYPE_VOID || t_ret == ct.TYPE_ANY || s_ret == ct.TYPE_ANY || s_ret == t_ret {
		return true
	}
	if is_type_assignable_to(c, s_ret, t_ret) {
		return true
	}
	if !allow_reverse_return {
		return false
	}
	if is_type_assignable_to(c, t_ret, s_ret) {
		return true
	}
	// Same-symbol generic references (e.g. `ZodTuple<any, null>` vs `ZodTuple<$ZodType[], $ZodType | null>`,
	// `ZodFunction<ZodTuple<any, null>, Out>` vs `ZodFunction<$ZodFunctionIn, Out>`): allow bidirectional
	// comparability when invariant wrapper properties fail strict one-way assignability.
	sh := ct.store_header(&c.store, s_ret)
	th := ct.store_header(&c.store, t_ret)
	if sh != nil && th != nil && sh.kind == .Object && th.kind == .Object &&
		sh.symbol != binder.SYMBOL_ID_NONE && sh.symbol == th.symbol {
		if is_type_comparable_to(c, s_ret, t_ret) || is_type_comparable_to(c, t_ret, s_ret) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_check_sig_compat_pair :: proc(
	c: ^Checker,
	s: ct.Signature,
	t: ct.Signature,
	is_method_or_ctor: bool,
	is_ctor: bool,
	s_all_params_any: bool,
	allow_reverse_return: bool = true,
) -> bool {
	// 1. O(1) arity check: implementation cannot require more arguments than overload accepts.
	if !t.has_rest && int(s.min_arg_count) > len(t.params) {
		return false
	}

	// 2. O(1) fast path when impl accepts `any` for every param and has compatible/matching return.
	if s_all_params_any && (s.this_param == ct.TYPE_NONE || s.this_param == ct.TYPE_ANY) {
		if is_ctor || s.return_type == ct.TYPE_ANY || s.return_type == ct.TYPE_NONE ||
			t.return_type == ct.TYPE_VOID || t.return_type == ct.TYPE_ANY || t.return_type == ct.TYPE_NONE ||
			s.return_type == t.return_type {
			return true
		}
		return _overload_return_compatible(c, s.return_type, t.return_type, allow_reverse_return)
	}

	// 3. Return type compatibility (either direction, or target is `void`).
	if !is_ctor && !_overload_return_compatible(c, s.return_type, t.return_type, allow_reverse_return) {
		return false
	}

	strict_var := c.opts.strict_function_types && !is_method_or_ctor

	// 4. `this` parameter compatibility.
	if s.this_param != ct.TYPE_NONE && s.this_param != ct.TYPE_VOID && t.this_param != ct.TYPE_NONE {
		this_ok := is_type_assignable_to(c, t.this_param, s.this_param)
		if !this_ok && !strict_var {
			this_ok = is_type_assignable_to(c, s.this_param, t.this_param)
		}
		if !this_ok {
			return false
		}
	}

	// 5. Parameter-by-parameter assignability (ignoring return types).
	// Overload-vs-implementation compatibility relates parameters bivariantly (matching TS).
	param_count := max(len(s.params), len(t.params))
	for i in 0 ..< param_count {
		sp_t := _sig_param_type_at(c, s, i)
		if sp_t == ct.TYPE_NONE || sp_t == ct.TYPE_ANY {
			continue
		}
		tp_t := _sig_param_type_at(c, t, i)
		if tp_t == ct.TYPE_NONE || tp_t == ct.TYPE_ANY || sp_t == tp_t {
			continue
		}
		if !is_type_assignable_to(c, tp_t, sp_t) && !is_type_assignable_to(c, sp_t, tp_t) {
			return false
		}
	}
	return true
}

// Match tsgo `isImplementationCompatibleWithOverload(implementation, overload)` lazily:
// check raw/alpha-renamed signatures first in O(1)/zero-instantiation, and ONLY erase
// generic type parameters to `any` when the raw check fails (avoids catastrophic generic
// signature instantiation on Kysely's query-builder overloads!).
@(private = "package", require_results)
_is_impl_compatible_with_overload :: proc(
	c: ^Checker,
	impl_sig_id: ct.Sig_Id,
	ov_sig_id: ct.Sig_Id,
	is_method_or_ctor: bool,
	is_ctor: bool,
	erased_impl_cache: ^ct.Sig_Id,
) -> bool {
	s_ptr := ct.store_signature(&c.store, impl_sig_id)
	t_ptr := ct.store_signature(&c.store, ov_sig_id)
	if s_ptr == nil || t_ptr == nil {
		return true
	}
	s_raw := s_ptr^
	t_raw := t_ptr^

	// Fast O(1) arity failure before any instantiation or erasure.
	if !t_raw.has_rest && int(s_raw.min_arg_count) > len(t_raw.params) {
		return false
	}

	s_all_any := _sig_all_params_are_any(c, s_raw)
	if len(s_raw.type_params) == 0 {
		// Try raw overload first — avoids calling `instantiate_signature` on 99% of overloads!
		// When `t_raw` is generic, only accept sound forward return assignability (`s_ret -> t_ret`)
		// on the un-erased signature; reverse return assignability (`t_ret -> s_ret`) MUST run on
		// the erased overload (`T -> any`) so constrained `Omit<T, K> & { cfg: undefined }` does not
		// falsely match a wider implementation return (`Omit<Base, K> & { cfg: number | undefined }`).
		if _check_sig_compat_pair(c, s_raw, t_raw, is_method_or_ctor, is_ctor, s_all_any, len(t_raw.type_params) == 0) {
			return true
		}
		if len(t_raw.type_params) == 0 {
			return false
		}
		erased_ov_id := _erase_sig_type_params_to_any(c, ov_sig_id)
		et_ptr := ct.store_signature(&c.store, erased_ov_id)
		if et_ptr == nil {
			return true
		}
		return _check_sig_compat_pair(c, s_raw, et_ptr^, is_method_or_ctor, is_ctor, s_all_any, true)
	}

	// Generic implementation signature (e.g. Kysely `selectNoFrom<SE>(...): SelectQueryBuilder<...>`):
	// try alpha-renamed signature comparison FIRST before erasing `SE -> any` so identical
	// generic return types match in O(1) without instantiating `SelectQueryBuilder<..., any>`!
	if _relate_signatures(c, impl_sig_id, ov_sig_id, .Comparable) != .False {
		return true
	}

	// Fallback to tsgo erased-to-`any` comparison (handles `void` return & `recursiveTypesUsedAsFunctionParameters`).
	if erased_impl_cache^ == ct.SIG_ID_NONE {
		erased_impl_cache^ = _erase_sig_type_params_to_any(c, impl_sig_id)
	}
	erased_ov_id := _erase_sig_type_params_to_any(c, ov_sig_id)
	es_ptr := ct.store_signature(&c.store, erased_impl_cache^)
	et_ptr := ct.store_signature(&c.store, erased_ov_id)
	if es_ptr == nil || et_ptr == nil {
		return true
	}
	es := es_ptr^
	return _check_sig_compat_pair(c, es, et_ptr^, is_method_or_ctor, is_ctor, _sig_all_params_are_any(c, es))
}

// TS2394: Verify every immediately preceding matching overload signature on a class method
// or constructor is compatible with its implementation signature.
@(private = "file")
_check_class_method_overloads_compat :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	cls: ^ast.Class_Node,
	impl_idx: int,
	impl_el: ^ast.Method_Definition,
	inst_t: ct.Type_Id,
	ctor_t: ct.Type_Id,
) {
	if cls == nil || cls.body == nil || impl_el == nil || impl_el.value == nil || impl_idx <= 0 {
		return
	}
	impl_is_ctor := impl_el.kind == .Constructor
	impl_static := .Static in impl_el.flags
	impl_key := str.ATOM_NONE
	if !impl_is_ctor {
		ka, kok := _property_key_atom(c, file_id, impl_el.key, .Computed in impl_el.flags)
		if !kok {
			return
		}
		impl_key = ka
	}

	impl_sig := ct.SIG_ID_NONE
	erased_impl := ct.SIG_ID_NONE
	prebuilt_sigs: []ct.Sig_Id
	prebuilt_loaded := false

	// Scan adjacently backwards to find the start of immediately preceding overload signatures (O(K)),
	// then check in declaration order and break on the first TS2394 (matching `tsgo` `checker.go:3702`).
	first_ov := impl_idx
	for j := impl_idx - 1; j >= 0; j -= 1 {
		ov_el, is_md := cls.body.body[j].(^ast.Method_Definition)
		if !is_md || ov_el == nil || ov_el.value == nil || ov_el.value.body != nil {
			break
		}
		if (.Abstract in ov_el.flags) || ov_el.kind != impl_el.kind || (.Static in ov_el.flags) != impl_static {
			break
		}
		if !impl_is_ctor {
			ka, kok := _property_key_atom(c, file_id, ov_el.key, .Computed in ov_el.flags)
			if !kok || ka != impl_key {
				break
			}
		}
		first_ov = j
	}
	if first_ov == impl_idx {
		return
	}

	for j in first_ov ..< impl_idx {
		ov_el := cls.body.body[j].(^ast.Method_Definition)
		if impl_sig == ct.SIG_ID_NONE {
			impl_sig = _build_function_node_signature(c, file_id, impl_el.value, impl_is_ctor)
			if _is_catchall_impl_sig(c, impl_sig) {
				return
			}
		}
		if !prebuilt_loaded {
			prebuilt_loaded = true
			if impl_is_ctor {
				if cobj := ct.store_object(&c.store, ctor_t); cobj != nil {
					prebuilt_sigs = ct.object_construct_sigs(&c.store, cobj)
				}
			} else {
				owner_t := ctor_t if impl_static else inst_t
				if oobj := ct.store_object(&c.store, owner_t); oobj != nil {
					if mp, ok := ct.object_find_prop(&c.store, oobj, impl_key); ok && mp != nil {
						if mobj := ct.store_object(&c.store, mp.type_id); mobj != nil {
							prebuilt_sigs = ct.object_call_sigs(&c.store, mobj)
						}
					}
				}
			}
		}
		ov_sig := _find_prebuilt_sig_for_node(c, prebuilt_sigs, file_id, ov_el.value.id)
		if ov_sig == ct.SIG_ID_NONE {
			ov_sig = _build_function_node_signature(c, file_id, ov_el.value, impl_is_ctor)
		}
		if !_is_impl_compatible_with_overload(c, impl_sig, ov_sig, true, impl_is_ctor, &erased_impl) {
			emit_diag(c, file_id, ov_el.span, diag.DIAG_T_OVERLOAD_INCOMPATIBLE, "overload_incompatible")
			break
		}
	}
}

@(private = "file", require_results)
_prop_is_concrete_class_member :: proc(c: ^Checker, p: ct.Prop_Info) -> bool {
	if p.decl.file == binder.FILE_ID_NONE || p.decl.node == syntax.NODE_ID_NONE {
		return false
	}
	if _is_declaration_file(c, p.decl.file) {
		return false
	}
	f := binder.get_file(c.pb, p.decl.file)
	if f == nil || int(p.decl.node) >= len(f.nodes) {
		return false
	}
	#partial switch n in f.nodes[p.decl.node] {
	case ^ast.Property_Definition:
		return n != nil && (.Declare not_in n.flags)
	case ^ast.Accessor_Property:
		return n != nil && (.Declare not_in n.flags)
	case ^ast.Method_Definition:
		return n != nil
	case ^ast.Formal_Parameter:
		return n != nil
	}
	return false
}

@(private = "file", require_results)
_prop_is_accessor :: proc(c: ^Checker, p: ct.Prop_Info) -> bool {
	if (.Get_Accessor in p.flags) || (.Set_Accessor in p.flags) {
		return true
	}
	if p.decl.file != binder.FILE_ID_NONE && p.decl.node != syntax.NODE_ID_NONE {
		if f := binder.get_file(c.pb, p.decl.file); f != nil && int(p.decl.node) < len(f.nodes) {
			if _, is_acc := f.nodes[p.decl.node].(^ast.Accessor_Property); is_acc {
				return true
			}
		}
	}
	return false
}

// TS2417: Verify derived class static side is compatible with base class static side.
@(private = "file")
_check_static_extends_compat :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	derived_ctor_t: ct.Type_Id,
	base_inst_t: ct.Type_Id,
	fallback_span: sp.Span,
) {
	if c.diags == nil || _should_suppress_diags_for_file(c, file_id) {
		return
	}
	if derived_ctor_t == ct.TYPE_NONE || derived_ctor_t == ct.TYPE_ANY || derived_ctor_t == ct.TYPE_ERROR {
		return
	}
	bh := ct.store_header(&c.store, base_inst_t)
	if bh == nil || bh.symbol == binder.SYMBOL_ID_NONE {
		return
	}
	base_ctor_t := get_type_of_symbol(c, bh.symbol)
	if base_ctor_t == ct.TYPE_NONE || base_ctor_t == ct.TYPE_ANY || base_ctor_t == ct.TYPE_ERROR || base_ctor_t == derived_ctor_t {
		return
	}
	ensure_object_members_resolved(c, derived_ctor_t)
	dobj := ct.store_object(&c.store, derived_ctor_t)
	if dobj == nil {
		return
	}
	dprops := ct.object_props(&c.store, dobj)
	if len(dprops) == 0 || (len(dprops) == 1 && atom_str(c, dprops[0].name) == "prototype") {
		return
	}
	ensure_object_members_resolved(c, base_ctor_t)
	bobj := ct.store_object(&c.store, base_ctor_t)
	if bobj == nil {
		return
	}
	props_stack: [32]ct.Prop_Info = ---
	props, props_heap := _stack_or_heap_copy(dprops, props_stack[:], c.heap_alloc)
	defer if props_heap {
		delete(props, c.heap_alloc)
	}

	for dp in props {
		if .Inherited in dp.flags {
			continue
		}
		if dp.decl.file != file_id && dp.decl.file != binder.FILE_ID_NONE {
			continue
		}
		pname := atom_str(c, dp.name)
		if len(pname) == 0 || pname[0] == '#' || pname == "prototype" {
			continue
		}
		bobj_cur := ct.store_object(&c.store, base_ctor_t)
		bp_ptr, ok := ct.object_find_prop(&c.store, bobj_cur, dp.name)
		if !ok || bp_ptr == nil {
			continue
		}
		bp := bp_ptr^
		if dp.decl == bp.decl {
			continue
		}
		err_span := _decl_span_or_fallback(c, dp.decl, file_id, fallback_span)
		if .Private in bp.flags {
			emit_diag(c, file_id, err_span, diag.DIAG_T_CLASS_IMPLEMENTS, "incompatible_static_override_private", "non-private static base member", pname)
			continue
		}
		if ((.Public in bp.flags) && ((.Private in dp.flags) || (.Protected in dp.flags))) ||
			((.Protected in bp.flags) && (.Private in dp.flags)) {
			emit_diag(c, file_id, err_span, diag.DIAG_T_CLASS_IMPLEMENTS, "incompatible_static_override_visibility", "compatible static visibility", pname)
			continue
		}
		if (.Optional in dp.flags) && (.Optional not_in bp.flags) {
			emit_diag(c, file_id, err_span, diag.DIAG_T_CLASS_IMPLEMENTS, "incompatible_static_override_optional", "required static member", pname)
			continue
		}
		dp_t := dp.type_id
		if (.Optional in dp.flags) && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
			dp_t, _ = ct.make_union2(&c.store, dp_t, ct.TYPE_UNDEFINED)
		}
		bp_t := bp.type_id
		if (.Optional in bp.flags) && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
			bp_t, _ = ct.make_union2(&c.store, bp_t, ct.TYPE_UNDEFINED)
		}
		if !is_type_assignable_to(c, dp_t, bp_t) {
			emit_assign_error(c, file_id, err_span, diag.DIAG_T_CLASS_IMPLEMENTS, dp_t, bp_t, "incompatible_static_override")
		}
	}
}

// TS2320: Interface extending multiple bases cannot simultaneously inherit conflicting members
// from distinct bases (unless explicitly redeclared on the derived interface itself).
// Performance: checks overlapping property names on uninstantiated `_obj_shape_owner` first
// and lazily instantiates ONLY shared properties via `get_instantiated_property_of_ref`!
@(private = "file")
_check_interface_multi_base_conflicts :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	dobj: ^ct.Object_Type_Data,
	derived_this_t: ct.Type_Id,
	bases: []ct.Type_Id,
	fallback_span: sp.Span,
) {
	if len(bases) < 2 {
		return
	}
	_Base_Shape :: struct {
		base_t:     ct.Type_Id,
		owner_t:    ct.Type_Id,
		is_lazy:    bool,
		this_bound: ct.Type_Id,
	}
	shapes_stack: [8]_Base_Shape = ---
	shapes, shapes_heap := _stack_or_heap_alloc(_Base_Shape, shapes_stack[:], len(bases), c.heap_alloc)
	defer if shapes_heap {
		delete(shapes, c.heap_alloc)
	}
	for bt, i in bases {
		if bt == ct.TYPE_NONE || bt == ct.TYPE_ERROR || ct.store_kind(&c.store, bt) != .Object {
			shapes[i] = {}
			continue
		}
		owner, is_lazy := _obj_shape_owner(c, bt)
		if owner == ct.TYPE_NONE {
			shapes[i] = {}
			continue
		}
		if !is_lazy {
			ensure_object_members_resolved(c, owner)
		}
		shapes[i] = _Base_Shape{
			base_t     = bt,
			owner_t    = owner,
			is_lazy    = is_lazy,
			this_bound = ct.TYPE_NONE,
		}
	}

	for i in 0 ..< len(shapes) {
		if shapes[i].owner_t == ct.TYPE_NONE {
			continue
		}
		owner1 := ct.store_object(&c.store, shapes[i].owner_t)
		if owner1 == nil {
			continue
		}
		p1_slice := ct.object_props(&c.store, owner1)
		if len(p1_slice) == 0 {
			continue
		}
		p1_stack: [32]ct.Prop_Info = ---
		p1_snap, p1_heap := _stack_or_heap_copy(p1_slice, p1_stack[:], c.heap_alloc)
		defer if p1_heap {
			delete(p1_snap, c.heap_alloc)
		}

		for j in i + 1 ..< len(shapes) {
			if shapes[j].owner_t == ct.TYPE_NONE || shapes[j].base_t == shapes[i].base_t {
				continue
			}
			for p1_shape in p1_snap {
				// Skip if the derived interface itself explicitly declares this property.
				if dp_ptr, has_own := ct.object_find_prop(&c.store, dobj, p1_shape.name); has_own && dp_ptr != nil && (.Inherited not_in dp_ptr.flags) {
					continue
				}
				// Fast uninstantiated shape check on base j before touching any instantiation!
				owner2 := ct.store_object(&c.store, shapes[j].owner_t)
				if owner2 == nil {
					break
				}
				p2_shape_ptr, found2 := ct.object_find_prop(&c.store, owner2, p1_shape.name)
				if !found2 || p2_shape_ptr == nil {
					// Check lazy/mapped bases of base j (e.g. `interface B extends Partial<X>`)!
					if len(ct.object_base_types(&c.store, owner2)) == 0 {
						continue
					}
				} else if p1_shape.decl == p2_shape_ptr.decl && p1_shape.type_id == p2_shape_ptr.type_id &&
					!could_contain_type_variables(c, p1_shape.type_id) {
					continue
				}
				// Overlapping property found — lazily instantiate ONLY this property on base i & base j!
				if shapes[i].this_bound == ct.TYPE_NONE {
					shapes[i].this_bound = _instantiate_interface_this_for_implements(c, shapes[i].base_t, derived_this_t)
				}
				if shapes[j].this_bound == ct.TYPE_NONE {
					shapes[j].this_bound = _instantiate_interface_this_for_implements(c, shapes[j].base_t, derived_this_t)
				}
				p1, ok1 := _lookup_base_prop_lazy(c, shapes[i].this_bound, p1_shape.name)
				p2, ok2 := _lookup_base_prop_lazy(c, shapes[j].this_bound, p1_shape.name)
				if !ok1 || !ok2 {
					continue
				}
				if _check_interface_base_prop_pair_conflict(c, file_id, fallback_span, p1, p2) {
					return
				}
			}

			// Also check base j's own properties against base i when base i has unresolved/mapped bases
			// (e.g. `interface A extends Partial<X>` vs `interface B { port?: number | undefined }`).
			owner1_cur := ct.store_object(&c.store, shapes[i].owner_t)
			owner2_cur := ct.store_object(&c.store, shapes[j].owner_t)
			if owner1_cur != nil && owner2_cur != nil && len(ct.object_base_types(&c.store, owner1_cur)) > 0 {
				p2_slice := ct.object_props(&c.store, owner2_cur)
				if len(p2_slice) > 0 {
					p2_stack: [32]ct.Prop_Info = ---
					p2_snap, p2_heap := _stack_or_heap_copy(p2_slice, p2_stack[:], c.heap_alloc)
					defer if p2_heap {
						delete(p2_snap, c.heap_alloc)
					}
					for p2_shape in p2_snap {
						if dp_ptr, has_own := ct.object_find_prop(&c.store, dobj, p2_shape.name); has_own && dp_ptr != nil && (.Inherited not_in dp_ptr.flags) {
							continue
						}
						if _, already_in_1 := ct.object_find_prop(&c.store, owner1_cur, p2_shape.name); already_in_1 {
							continue
						}
						if shapes[i].this_bound == ct.TYPE_NONE {
							shapes[i].this_bound = _instantiate_interface_this_for_implements(c, shapes[i].base_t, derived_this_t)
						}
						if shapes[j].this_bound == ct.TYPE_NONE {
							shapes[j].this_bound = _instantiate_interface_this_for_implements(c, shapes[j].base_t, derived_this_t)
						}
						p1, ok1 := _lookup_base_prop_lazy(c, shapes[i].this_bound, p2_shape.name)
						p2, ok2 := _lookup_base_prop_lazy(c, shapes[j].this_bound, p2_shape.name)
						if !ok1 || !ok2 {
							continue
						}
						if _check_interface_base_prop_pair_conflict(c, file_id, fallback_span, p1, p2) {
							return
						}
					}
				}
			}
		}
	}
}

@(private = "file", require_results)
_check_interface_base_prop_pair_conflict :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	fallback_span: sp.Span,
	p1, p2: ct.Prop_Info,
) -> bool {
	if p1.decl == p2.decl && p1.type_id == p2.type_id {
		return false
	}
	// Distinct private declarations conflict across bases.
	if ((.Private in p1.flags) || (.Private in p2.flags)) && p1.decl != p2.decl {
		emit_diag(c, file_id, fallback_span, diag.DIAG_T_CLASS_IMPLEMENTS, "interface_base_conflict", "compatible base member", atom_str(c, p1.name))
		return true
	}
	// TS2320: Required vs optional property mismatch across extended bases (even under `strictNullChecks: false`).
	if (.Optional in p1.flags) != (.Optional in p2.flags) {
		emit_diag(c, file_id, fallback_span, diag.DIAG_T_CLASS_IMPLEMENTS, "interface_base_conflict", "matching optionality", atom_str(c, p1.name))
		return true
	}
	t1 := p1.type_id
	if (.Optional in p1.flags) && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
		t1, _ = ct.make_union2(&c.store, t1, ct.TYPE_UNDEFINED)
	}
	t2 := p2.type_id
	if (.Optional in p2.flags) && c.opts.strict_null_checks && !c.opts.exact_optional_property_types {
		t2, _ = ct.make_union2(&c.store, t2, ct.TYPE_UNDEFINED)
	}
	if !is_type_identical_to(c, t1, t2) {
		if _sigs_have_generic_vs_nongeneric_conflict(c, t1, t2) ||
			!(is_type_assignable_to(c, t1, t2) && is_type_assignable_to(c, t2, t1)) {
			emit_assign_error(c, file_id, fallback_span, diag.DIAG_T_CLASS_IMPLEMENTS, t1, t2, "interface_base_conflict")
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_sigs_have_generic_vs_nongeneric_conflict :: proc(c: ^Checker, t1, t2: ct.Type_Id) -> bool {
	if ct.store_kind(&c.store, t1) != .Object || ct.store_kind(&c.store, t2) != .Object {
		return false
	}
	o1 := ct.store_object(&c.store, t1)
	o2 := ct.store_object(&c.store, t2)
	if o1 == nil || o2 == nil {
		return false
	}
	s1 := ct.object_call_sigs(&c.store, o1)
	s2 := ct.object_call_sigs(&c.store, o2)
	if len(s1) == 0 || len(s2) == 0 {
		return false
	}
	g1, ng1 := false, false
	for sid in s1 {
		if sig := ct.store_signature(&c.store, sid); sig != nil {
			if len(sig.type_params) > 0 {
				g1 = true
			} else {
				ng1 = true
			}
		}
	}
	g2, ng2 := false, false
	for sid in s2 {
		if sig := ct.store_signature(&c.store, sid); sig != nil {
			if len(sig.type_params) > 0 {
				g2 = true
			} else {
				ng2 = true
			}
		}
	}
	return (g1 && !ng1 && ng2 && !g2) || (g2 && !ng2 && ng1 && !g1)
}

@(private = "file", require_results)
_interface_extends_clause_count :: proc(c: ^Checker, iface_sym: binder.Symbol_Id) -> int {
	if iface_sym == binder.SYMBOL_ID_NONE {
		return 2
	}
	sym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, iface_sym))
	if sym == nil {
		return 2
	}
	count := 0
	it := binder.symbol_decl_iter(c.pb, sym)
	for dref in binder.symbol_decl_next(&it) {
		f := binder.get_file(c.pb, dref.file)
		if f == nil || dref.node == syntax.NODE_ID_NONE || int(dref.node) >= len(f.nodes) {
			continue
		}
		if iface, is_if := f.nodes[dref.node].(^ast.Ts_Interface_Declaration); is_if && iface != nil {
			count += len(iface.extends)
		}
	}
	return count
}

@(private = "file", require_results)
_lookup_base_prop_lazy :: proc(c: ^Checker, base_t: ct.Type_Id, prop_name: str.Atom) -> (ct.Prop_Info, bool) {
	bf := ct.store_object_flags(&c.store, base_t)
	if (.Reference in bf) && (.Members_Resolved not_in bf) {
		return get_instantiated_property_of_ref(c, base_t, prop_name)
	}
	ensure_object_members_resolved(c, base_t)
	if obj := ct.store_object(&c.store, base_t); obj != nil {
		if p, ok := ct.object_find_prop(&c.store, obj, prop_name); ok && p != nil {
			return p^, true
		}
	}
	return {}, false
}

// TS17005: A constructor cannot contain a `super()` call when its class extends `null`.
@(private = "file")
_check_null_extends_ctor_no_super :: proc(c: ^Checker, file_id: binder.File_Id, ctor_fn: ^ast.Function_Node) {
	if ctor_fn == nil || ctor_fn.body == nil {
		return
	}
	scan := _Derived_Ctor_Scan{
		c                         = c,
		file_id                   = file_id,
		emitted_this_before_super = true, // suppress this-before-super inside null-extending scan
	}
	super_called := false
	_scan_ctor_stmts(&scan, ctor_fn.body.statements, &super_called)
	if scan.found_super {
		emit_diag(c, file_id, ctor_fn.span, diag.DIAG_T_SUPER_CALL_REQUIRED, "super_call_in_null_extends", "no super() call", "super() in class extending null")
	}
}

// TS2611: Class overriding a member of an intersection (mixin) base class as an accessor when
// the base intersection synthesizes a property (either a concrete property on one member or a
// merged property declared on 2+ members of the intersection).
@(private = "file")
_check_intersection_base_accessor_compat :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	base_inter_t: ct.Type_Id,
	props: []ct.Prop_Info,
	fallback_span: sp.Span,
) {
	inter := ct.store_intersection(&c.store, base_inter_t)
	if inter == nil || len(inter.types) == 0 {
		return
	}
	m_stack: [8]ct.Type_Id = ---
	members, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
	defer if m_heap {
		delete(members, c.heap_alloc)
	}
	_check_intersection_base_accessor_compat_members(c, file_id, members, props, fallback_span)
}

@(private = "file")
_check_intersection_base_accessor_compat_members :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	members: []ct.Type_Id,
	props: []ct.Prop_Info,
	fallback_span: sp.Span,
) {
	for dp in props {
		if .Inherited in dp.flags {
			continue
		}
		if dp.decl.file != file_id && dp.decl.file != binder.FILE_ID_NONE {
			continue
		}
		der_is_acc := _prop_is_accessor(c, dp)
		der_is_method := .Method in dp.flags
		hit_count := 0
		has_concrete_prop := false
		has_abstract_or_interface := false
		// Bitwise intersection of constituent accessor kinds (`{.Get_Accessor, .Set_Accessor}`):
		// matching TS `createUnionOrIntersectionProperty`, an intersection of `get` + `get` stays
		// an accessor, whereas `get` + `set` intersects to `{}` and synthesizes a property (TS2611)!
		common_acc_mask := ct.Prop_Flags{.Get_Accessor, .Set_Accessor}
		for m in members {
			if ct.store_kind(&c.store, m) != .Object {
				continue
			}
			ensure_object_members_resolved(c, m)
			mobj := ct.store_object(&c.store, m)
			if mobj == nil {
				continue
			}
			bp_ptr, ok := ct.object_find_prop(&c.store, mobj, dp.name)
			if !ok || bp_ptr == nil || dp.decl == bp_ptr.decl {
				continue
			}
			hit_count += 1
			bp := bp_ptr^
			if (.Abstract in bp.flags) || !_prop_is_concrete_class_member(c, bp) {
				has_abstract_or_interface = true
				break
			}
			if _prop_is_accessor(c, bp) {
				bp_acc := bp.flags & {.Get_Accessor, .Set_Accessor}
				// ES `accessor x = ...` declarations act as both getter and setter.
				if bp_acc == {} {
					bp_acc = {.Get_Accessor, .Set_Accessor}
				}
				common_acc_mask &= bp_acc
			} else if .Method not_in bp.flags {
				has_concrete_prop = true
				common_acc_mask = {}
			} else {
				common_acc_mask = {}
			}
		}
		if hit_count == 0 || has_abstract_or_interface {
			continue
		}
		base_is_accessor := !has_concrete_prop && common_acc_mask != {}
		base_is_property := has_concrete_prop || (hit_count >= 2 && common_acc_mask == {})
		if der_is_acc {
			if base_is_property {
				err_span := _decl_span_or_fallback(c, dp.decl, file_id, fallback_span)
				emit_diag(c, file_id, err_span, diag.DIAG_T_CLASS_IMPLEMENTS, "accessor_overrides_property", "property", atom_str(c, dp.name))
			}
		} else if !der_is_method && (.Abstract not_in dp.flags) && base_is_accessor {
			err_span := _decl_span_or_fallback(c, dp.decl, file_id, fallback_span)
			emit_diag(c, file_id, err_span, diag.DIAG_T_CLASS_IMPLEMENTS, "property_overrides_accessor", "accessor", atom_str(c, dp.name))
		}
	}
}

@(private = "file")
_check_es_class_decorators :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	decorators: []^ast.Decorator,
) {
	for dec in decorators {
		if dec == nil || dec.expression == nil {
			continue
		}
		dec_t := check_expr(c, file_id, dec.expression)
		if dec_t == ct.TYPE_NONE || dec_t == ct.TYPE_ANY || dec_t == ct.TYPE_ERROR {
			continue
		}
		sbuf: _Sig_Buf
		defer _sig_buf_destroy(&sbuf)
		_collect_signatures_buf(c, dec_t, false, &sbuf)
		sigs := _sig_buf_slice(&sbuf)
		if len(sigs) == 0 {
			continue
		}
		// Stage-3 ES class decorators receive 2 arguments: `(value, context)`.
		// Reject decorators whose every signature requires > 2 arguments (TS1238).
		any_accepts_two := false
		for sid in sigs {
			if sp := ct.store_signature(&c.store, sid); sp != nil {
				if sp.min_arg_count <= 2 {
					any_accepts_two = true
					break
				}
			}
		}
		if !any_accepts_two {
			emit_diag(c, file_id, dec.span, diag.DIAG_T_ARG_COUNT_MISMATCH, "decorator_arg_count", "at most 2 parameters", "3+ required parameters")
		}
	}
}

// TS2420: Validate member visibility when a class `implements` an interface or class type.
// A `private` or `protected` class member cannot implement a `public` interface member,
// a `private` member cannot implement a `protected` member, and distinct `private` declarations do not match.
@(private = "file")
_check_implements_member_visibility :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	inst_t: ct.Type_Id,
	target_t: ct.Type_Id,
	err_span: sp.Span,
	depth: int = 0,
) {
	if depth >= 6 || target_t == ct.TYPE_NONE || target_t == ct.TYPE_ANY || target_t == ct.TYPE_ERROR {
		return
	}
	tk := ct.store_kind(&c.store, target_t)
	if tk == .Intersection {
		if inter := ct.store_intersection(&c.store, target_t); inter != nil {
			m_stack: [8]ct.Type_Id = ---
			members, m_heap := _stack_or_heap_copy(inter.types, m_stack[:], c.heap_alloc)
			defer if m_heap {
				delete(members, c.heap_alloc)
			}
			for m in members {
				_check_implements_member_visibility(c, file_id, inst_t, m, err_span, depth + 1)
			}
		}
		return
	}
	if tk != .Object {
		return
	}
	ensure_object_members_resolved(c, target_t)
	ensure_object_members_resolved(c, inst_t)
	tobj := ct.store_object(&c.store, target_t)
	if tobj == nil {
		return
	}
	tprops := ct.object_props(&c.store, tobj)
	if len(tprops) == 0 {
		return
	}
	props_stack: [16]ct.Prop_Info = ---
	props_copy, props_heap := _stack_or_heap_copy(tprops, props_stack[:], c.heap_alloc)
	defer if props_heap {
		delete(props_copy, c.heap_alloc)
	}
	for tp in props_copy {
		cp, has_cp := get_property_of_type(c, inst_t, tp.name)
		if !has_cp {
			continue
		}
		tp_priv := .Private in tp.flags
		tp_prot := .Protected in tp.flags
		cp_priv := .Private in cp.flags
		cp_prot := .Protected in cp.flags
		if !tp_priv && !tp_prot {
			// Target member is public: implementing member MUST be public (not private/protected).
			if cp_priv || cp_prot {
				emit_diag(c, file_id, err_span, diag.DIAG_T_CLASS_IMPLEMENTS, "incompatible_implements_visibility", "public member", atom_str(c, tp.name))
				return
			}
		} else if tp_prot && cp_priv {
			emit_diag(c, file_id, err_span, diag.DIAG_T_CLASS_IMPLEMENTS, "incompatible_implements_visibility", "protected or public member", atom_str(c, tp.name))
			return
		} else if tp_priv && (!cp_priv || cp.decl != tp.decl) {
			emit_diag(c, file_id, err_span, diag.DIAG_T_CLASS_IMPLEMENTS, "incompatible_implements_visibility", "matching private member", atom_str(c, tp.name))
			return
		}
	}
}

// TS2301: Initializer of instance member variable cannot reference identifier declared in the constructor.
@(private = "file")
_check_field_init_ctor_shadowing :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	cls: ^ast.Class_Node,
	init_expr: ast.Expr,
) {
	if cls == nil || cls.body == nil || init_expr == nil {
		return
	}
	ctor_fn: ^ast.Function_Node = nil
	for elem in cls.body.body {
		if md, is_md := elem.(^ast.Method_Definition); is_md && md != nil && md.kind == .Constructor && md.value != nil && md.value.body != nil {
			ctor_fn = md.value
			break
		}
	}
	if ctor_fn == nil {
		return
	}
	names_stack: [16]string = ---
	names_len := 0
	names_heap: [dynamic]string
	defer if names_heap.allocator.procedure != nil {
		delete(names_heap)
	}
	add_name := proc(name: string, stack: []string, slen: ^int, heap: ^[dynamic]string, alloc: mem.Allocator) {
		if len(name) == 0 {
			return
		}
		if heap.allocator.procedure != nil {
			for n in heap^ {
				if n == name {
					return
				}
			}
			_, _ = append(heap, name)
			return
		}
		for n in stack[:slen^] {
			if n == name {
				return
			}
		}
		if slen^ < len(stack) {
			stack[slen^] = name
			slen^ += 1
		} else {
			heap^, _ = make([dynamic]string, 0, len(stack) * 2, alloc)
			for n in stack {
				_, _ = append(heap, n)
			}
			_, _ = append(heap, name)
		}
	}
	collect_pat := proc(pat: ast.Binding_Pattern, stack: []string, slen: ^int, heap: ^[dynamic]string, alloc: mem.Allocator, add: proc(string, []string, ^int, ^[dynamic]string, mem.Allocator)) {
		if pat == nil {
			return
		}
		if bi, ok := pat.(^ast.Binding_Ident); ok && bi != nil {
			add(bi.name, stack, slen, heap, alloc)
		} else if ap, ok2 := pat.(^ast.Assignment_Pattern); ok2 && ap != nil {
			if bi2, ok3 := ap.left.(^ast.Binding_Ident); ok3 && bi2 != nil {
				add(bi2.name, stack, slen, heap, alloc)
			}
		}
	}
	if ctor_fn.params != nil {
		for &p in ctor_fn.params.items {
			collect_pat(p.pattern, names_stack[:], &names_len, &names_heap, c.heap_alloc, add_name)
		}
		if ctor_fn.params.rest != nil && ctor_fn.params.rest.rest != nil {
			collect_pat(ctor_fn.params.rest.rest.argument, names_stack[:], &names_len, &names_heap, c.heap_alloc, add_name)
		}
	}
	if ctor_fn.body != nil {
		for st in ctor_fn.body.statements {
			#partial switch s in st {
			case ^ast.Variable_Declaration:
				if s != nil {
					for &d in s.declarations {
						collect_pat(d.binding, names_stack[:], &names_len, &names_heap, c.heap_alloc, add_name)
					}
				}
			case ^ast.Function_Node:
				if s != nil && s.name != nil {
					add_name(s.name.name, names_stack[:], &names_len, &names_heap, c.heap_alloc)
				}
			}
		}
	}
	ctor_names := names_heap[:] if names_heap.allocator.procedure != nil else names_stack[:names_len]
	if len(ctor_names) == 0 {
		return
	}
	_walk_expr_for_ctor_shadowing(c, file_id, cls.span, init_expr, ctor_names, 0)
}

@(private = "file")
_walk_expr_for_ctor_shadowing :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	cls_span: sp.Span,
	expr: ast.Expr,
	ctor_names: []string,
	depth: int,
) {
	if expr == nil || depth >= 48 {
		return
	}
	#partial switch e in expr {
	case ^ast.Ident_Ref:
		if e == nil {
			return
		}
		matched := false
		for cn in ctor_names {
			if e.name == cn {
				matched = true
				break
			}
		}
		if !matched {
			return
		}
		if atom, in_pb := lookup_pb_atom(c, e.name); in_pb {
			sid := binder.resolve_name(c.pb, file_id, e.id, atom, binder.SYMBOL_VALUE_MASK | {.Alias})
			if sid != binder.SYMBOL_ID_NONE {
				canon := binder.get_canonical_symbol(c.pb, sid)
				if sym := binder.get_symbol(c.pb, canon); sym != nil {
					// If `e` resolves to a declaration INSIDE this class (e.g. local `var field = this.field;`
					// inside an arrow initializer), it is NOT referencing an outer variable shadowed by ctor!
					decl := binder.symbol_first_decl(sym)
					if decl.file == file_id && decl.node != syntax.NODE_ID_NONE {
						if f := binder.get_file(c.pb, file_id); f != nil && int(decl.node) < len(f.nodes) {
							if dspan, ok := _node_span_for_ctor_shadow(f.nodes[decl.node]); ok {
								if dspan.start >= cls_span.start && dspan.end <= cls_span.end {
									return
								}
							}
						}
					}
					emit_diag(c, file_id, e.span, diag.DIAG_T_DEFINITE_ASSIGNMENT, "initializer_references_ctor_param", "non-shadowed identifier", e.name)
				}
			}
		}
	case ^ast.Paren_Expr:
		if e != nil {
			_walk_expr_for_ctor_shadowing(c, file_id, cls_span, e.expression, ctor_names, depth + 1)
		}
	case ^ast.Ts_As_Expr:
		if e != nil {
			_walk_expr_for_ctor_shadowing(c, file_id, cls_span, e.expression, ctor_names, depth + 1)
		}
	case ^ast.Ts_Type_Assertion:
		if e != nil {
			_walk_expr_for_ctor_shadowing(c, file_id, cls_span, e.expression, ctor_names, depth + 1)
		}
	case ^ast.Ts_Satisfies_Expr:
		if e != nil {
			_walk_expr_for_ctor_shadowing(c, file_id, cls_span, e.expression, ctor_names, depth + 1)
		}
	case ^ast.Ts_Non_Null_Expr:
		if e != nil {
			_walk_expr_for_ctor_shadowing(c, file_id, cls_span, e.expression, ctor_names, depth + 1)
		}
	case ^ast.Static_Member_Expr:
		if e != nil {
			_walk_expr_for_ctor_shadowing(c, file_id, cls_span, e.object, ctor_names, depth + 1)
		}
	case ^ast.Private_Field_Expr:
		if e != nil {
			_walk_expr_for_ctor_shadowing(c, file_id, cls_span, e.object, ctor_names, depth + 1)
		}
	case ^ast.Computed_Member_Expr:
		if e != nil {
			_walk_expr_for_ctor_shadowing(c, file_id, cls_span, e.object, ctor_names, depth + 1)
			_walk_expr_for_ctor_shadowing(c, file_id, cls_span, e.expression, ctor_names, depth + 1)
		}
	case ^ast.Call_Expr:
		if e != nil {
			_walk_expr_for_ctor_shadowing(c, file_id, cls_span, e.callee, ctor_names, depth + 1)
			for arg in e.arguments {
				if ae, ok := ast.argument_as_expr(arg); ok {
					_walk_expr_for_ctor_shadowing(c, file_id, cls_span, ae, ctor_names, depth + 1)
				} else if sp_el, is_sp := arg.(^ast.Spread_Element); is_sp && sp_el != nil {
					_walk_expr_for_ctor_shadowing(c, file_id, cls_span, sp_el.argument, ctor_names, depth + 1)
				}
			}
		}
	case ^ast.New_Expr:
		if e != nil {
			_walk_expr_for_ctor_shadowing(c, file_id, cls_span, e.callee, ctor_names, depth + 1)
			for arg in e.arguments {
				if ae, ok := ast.argument_as_expr(arg); ok {
					_walk_expr_for_ctor_shadowing(c, file_id, cls_span, ae, ctor_names, depth + 1)
				}
			}
		}
	case ^ast.Unary_Expr:
		if e != nil {
			_walk_expr_for_ctor_shadowing(c, file_id, cls_span, e.argument, ctor_names, depth + 1)
		}
	case ^ast.Binary_Expr:
		if e != nil {
			_walk_expr_for_ctor_shadowing(c, file_id, cls_span, e.left, ctor_names, depth + 1)
			_walk_expr_for_ctor_shadowing(c, file_id, cls_span, e.right, ctor_names, depth + 1)
		}
	case ^ast.Logical_Expr:
		if e != nil {
			_walk_expr_for_ctor_shadowing(c, file_id, cls_span, e.left, ctor_names, depth + 1)
			_walk_expr_for_ctor_shadowing(c, file_id, cls_span, e.right, ctor_names, depth + 1)
		}
	case ^ast.Conditional_Expr:
		if e != nil {
			_walk_expr_for_ctor_shadowing(c, file_id, cls_span, e.test, ctor_names, depth + 1)
			_walk_expr_for_ctor_shadowing(c, file_id, cls_span, e.consequent, ctor_names, depth + 1)
			_walk_expr_for_ctor_shadowing(c, file_id, cls_span, e.alternate, ctor_names, depth + 1)
		}
	case ^ast.Assignment_Expr:
		if e != nil {
			_walk_expr_for_ctor_shadowing(c, file_id, cls_span, e.right, ctor_names, depth + 1)
		}
	case ^ast.Array_Expr:
		if e != nil {
			for raw in e.elements {
				if el, ok := ast.array_elem_as_expr(raw); ok {
					_walk_expr_for_ctor_shadowing(c, file_id, cls_span, el, ctor_names, depth + 1)
				}
			}
		}
	case ^ast.Object_Expr:
		if e != nil {
			for p in e.properties {
				if op, ok := p.(^ast.Object_Property); ok && op != nil {
					_walk_expr_for_ctor_shadowing(c, file_id, cls_span, op.value, ctor_names, depth + 1)
				}
			}
		}
	case ^ast.Arrow_Function_Expr:
		if e != nil {
			switch b in e.body {
			case ^ast.Function_Body:
				if b != nil {
					for st in b.statements {
						_walk_stmt_for_ctor_shadowing(c, file_id, cls_span, st, ctor_names, depth + 1)
					}
				}
			case ast.Expr:
				_walk_expr_for_ctor_shadowing(c, file_id, cls_span, b, ctor_names, depth + 1)
			}
		}
	case ^ast.Function_Node:
		if e != nil && e.body != nil {
			for st in e.body.statements {
				_walk_stmt_for_ctor_shadowing(c, file_id, cls_span, st, ctor_names, depth + 1)
			}
		}
	}
}

@(private = "file")
_walk_stmt_for_ctor_shadowing :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	cls_span: sp.Span,
	stmt: ast.Stmt,
	ctor_names: []string,
	depth: int,
) {
	if stmt == nil || depth >= 48 {
		return
	}
	#partial switch s in stmt {
	case ^ast.Block_Stmt:
		if s != nil {
			for sub in s.body {
				_walk_stmt_for_ctor_shadowing(c, file_id, cls_span, sub, ctor_names, depth + 1)
			}
		}
	case ^ast.Expr_Stmt:
		if s != nil {
			_walk_expr_for_ctor_shadowing(c, file_id, cls_span, s.expression, ctor_names, depth + 1)
		}
	case ^ast.Return_Stmt:
		if s != nil {
			_walk_expr_for_ctor_shadowing(c, file_id, cls_span, s.argument, ctor_names, depth + 1)
		}
	case ^ast.Variable_Declaration:
		if s != nil {
			for &d in s.declarations {
				_walk_expr_for_ctor_shadowing(c, file_id, cls_span, d.init, ctor_names, depth + 1)
			}
		}
	case ^ast.If_Stmt:
		if s != nil {
			_walk_expr_for_ctor_shadowing(c, file_id, cls_span, s.test, ctor_names, depth + 1)
			_walk_stmt_for_ctor_shadowing(c, file_id, cls_span, s.consequent, ctor_names, depth + 1)
			_walk_stmt_for_ctor_shadowing(c, file_id, cls_span, s.alternate, ctor_names, depth + 1)
		}
	}
}

@(private = "file", require_results)
_node_span_for_ctor_shadow :: proc "contextless" (node: ast.Ast_Node) -> (sp.Span, bool) {
	#partial switch n in node {
	case ^ast.Variable_Declarator:
		if n != nil {
			return n.span, true
		}
	case ^ast.Binding_Ident:
		if n != nil {
			return n.span, true
		}
	case ^ast.Formal_Parameter:
		if n != nil {
			return n.span, true
		}
	case ^ast.Function_Node:
		if n != nil {
			return n.span, true
		}
	case ^ast.Class_Node:
		if n != nil {
			return n.span, true
		}
	}
	return {}, false
}

// TS2675: Cannot extend a class whose constructor is marked as `private`.
@(private = "file")
_check_extends_private_constructor :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	cls: ^ast.Class_Node,
	base_t: ct.Type_Id,
	cls_sym: binder.Symbol_Id,
) {
	bh := ct.store_header(&c.store, base_t)
	if bh == nil || bh.kind != .Object || bh.symbol == binder.SYMBOL_ID_NONE {
		return
	}
	base_canon := binder.get_canonical_symbol(c.pb, bh.symbol)
	if base_canon == binder.SYMBOL_ID_NONE {
		return
	}
	if cls_sym != binder.SYMBOL_ID_NONE && binder.get_canonical_symbol(c.pb, cls_sym) == base_canon {
		return
	}
	// Walk base class (and its ancestors) to see if its constructor is `private`.
	cur_cls := base_canon
	for _ in 0 ..< 16 {
		bsym := binder.get_symbol(c.pb, cur_cls)
		if bsym == nil || (.Class not_in bsym.flags) {
			return
		}
		dref := bsym.value_declaration
		if df := binder.get_file(c.pb, dref.file); df != nil && dref.node != syntax.NODE_ID_NONE && int(dref.node) < len(df.nodes) {
			if bcls, ok := df.nodes[dref.node].(^ast.Class_Node); ok && bcls != nil && bcls.body != nil {
				found_ctor := false
				all_private := true
				for elem in bcls.body.body {
					if md, is_md := elem.(^ast.Method_Definition); is_md && md != nil && md.kind == .Constructor {
						found_ctor = true
						if md.accessibility != .Private {
							all_private = false
							break
						}
					}
				}
				if found_ctor {
					if all_private && !_node_has_enclosing_class(c, file_id, cls.id, cur_cls, false) {
						emit_diag(c, file_id, ast.expr_span(cls.super_class), diag.DIAG_T_ACCESSIBILITY, "cannot_extend_private_constructor", "non-private constructor", atom_str(c, bsym.name))
					}
					return
				}
			}
		}
		// Move to superclass if no explicit constructor on `cur_cls`.
		inst_t := get_declared_type_of_symbol(c, cur_cls)
		if inst_t == ct.TYPE_NONE || ct.store_kind(&c.store, inst_t) != .Object {
			return
		}
		ensure_object_members_resolved(c, inst_t)
		bobj := ct.store_object(&c.store, inst_t)
		if bobj == nil {
			return
		}
		nbases := ct.object_base_types(&c.store, bobj)
		if len(nbases) == 0 {
			return
		}
		nh := ct.store_header(&c.store, nbases[0])
		if nh == nil || nh.symbol == binder.SYMBOL_ID_NONE {
			return
		}
		next_canon := binder.get_canonical_symbol(c.pb, nh.symbol)
		if next_canon == cur_cls {
			return
		}
		cur_cls = next_canon
	}
}

// TS2315: Non-generic base class given type arguments (`class B extends A<number>`).
@(private = "file")
_check_extends_non_generic_type_args :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	cls: ^ast.Class_Node,
	base_t: ct.Type_Id,
) {
	if base_t == ct.TYPE_NONE || base_t == ct.TYPE_ERROR {
		return
	}
	bh := ct.store_header(&c.store, base_t)
	if bh == nil || bh.kind != .Object || bh.symbol == binder.SYMBOL_ID_NONE {
		return
	}
	// If `base_t` is a generic Reference, it IS generic!
	if .Reference in bh.object_flags {
		return
	}
	// Check if `cls.super_class` itself has any generic construct signature (e.g. `var x: { new<T>(s: any): Q }`).
	super_t := check_expr(c, file_id, cls.super_class)
	if super_t != ct.TYPE_NONE && super_t != ct.TYPE_ANY && super_t != ct.TYPE_ERROR {
		sbuf: _Sig_Buf
		_collect_signatures_buf(c, super_t, true, &sbuf)
		has_gen_ctor := false
		for sid in _sig_buf_slice(&sbuf) {
			if sig := ct.store_signature(&c.store, sid); sig != nil && len(sig.type_params) > 0 {
				has_gen_ctor = true
				break
			}
		}
		_sig_buf_destroy(&sbuf)
		if has_gen_ctor {
			return
		}
	}
	bsym := binder.get_symbol(c.pb, binder.get_canonical_symbol(c.pb, bh.symbol))
	if bsym == nil || (.Class not_in bsym.flags) {
		return
	}
	dref := bsym.value_declaration
	if df := binder.get_file(c.pb, dref.file); df != nil && dref.node != syntax.NODE_ID_NONE && int(dref.node) < len(df.nodes) {
		if bcls, ok := df.nodes[dref.node].(^ast.Class_Node); ok && bcls != nil {
			if bcls.type_parameters == nil || len(bcls.type_parameters.params) == 0 {
				emit_diag(c, file_id, ast.expr_span(cls.super_class), diag.DIAG_T_TYPE_ARG_COUNT, "type_not_generic", "0 type arguments", atom_str(c, bsym.name))
			}
		}
	}
}

// TS2562: Base class expressions cannot reference class type parameters (`class Gen<T> extends base<T>() {}`).
@(private = "file")
_check_base_expr_class_tparams :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	cls: ^ast.Class_Node,
) {
	if cls == nil || cls.super_class == nil || cls.type_parameters == nil {
		return
	}
	// Simple entity names (`class D<T> extends Base`) cannot contain type arguments in `super_class` itself.
	if _is_entity_name_expr(cls.super_class) {
		return
	}
	tp_names: [16]string
	tp_n := 0
	for &tp in cls.type_parameters.params {
		if tp.name != nil && tp_n < len(tp_names) {
			tp_names[tp_n] = tp.name.name
			tp_n += 1
		}
	}
	if tp_n == 0 {
		return
	}
	f := binder.get_file(c.pb, file_id)
	if f == nil {
		return
	}
	super_id := ast.expr_id(cls.super_class)
	if super_id == syntax.NODE_ID_NONE {
		return
	}
	for node, idx in f.nodes {
		nid := syntax.Node_Id(idx)
		if tr, is_tr := node.(^ast.Ts_Type_Reference); is_tr && tr != nil {
			if !_node_is_descendant_of(f, nid, super_id) {
				continue
			}
			if tr.qualified == nil && len(tr.ident.name) > 0 {
				for ti in 0 ..< tp_n {
					if tr.ident.name == tp_names[ti] {
						emit_diag(c, file_id, tr.span, diag.DIAG_T_INVALID_TYPE_PARAM, "base_expr_class_tparam", "no class type parameter", tr.ident.name)
						return
					}
				}
			}
		}
	}
}

@(private = "file", require_results)
_is_entity_name_expr :: proc "contextless" (expr: ast.Expr) -> bool {
	cur := ast.expr_without_parens(expr)
	for {
		#partial switch e in cur {
		case ^ast.Ident_Ref:
			return e != nil
		case ^ast.Static_Member_Expr:
			if e == nil || e.optional {
				return false
			}
			cur = ast.expr_without_parens(e.object)
		case:
			return false
		}
	}
}

// TS2808: A get accessor must be at least as accessible as the setter.
@(private = "file")
_check_class_accessor_accessibility_pairs :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	body: []ast.Class_Element,
) {
	_acc_rank :: proc "contextless" (a: ast.Ts_Accessibility) -> int {
		switch a {
		case .None, .Public:
			return 0
		case .Protected:
			return 1
		case .Private:
			return 2
		}
		return 0
	}
	for elem, i in body {
		md, is_md := elem.(^ast.Method_Definition)
		if !is_md || md == nil || md.kind != .Get {
			continue
		}
		k1, ok1 := _property_key_atom(c, file_id, md.key, .Computed in md.flags)
		if !ok1 {
			continue
		}
		is_stat := .Static in md.flags
		g_rank := _acc_rank(md.accessibility)
		if g_rank == 0 {
			continue
		}
		for other, j in body {
			if j == i {
				continue
			}
			omd, is_omd := other.(^ast.Method_Definition)
			if !is_omd || omd == nil || omd.kind != .Set || (.Static in omd.flags) != is_stat {
				continue
			}
			k2, ok2 := _property_key_atom(c, file_id, omd.key, .Computed in omd.flags)
			if !ok2 || k2 != k1 {
				continue
			}
			if g_rank > _acc_rank(omd.accessibility) {
				emit_diag(c, file_id, md.span, diag.DIAG_T_ACCESSIBILITY, "getter_less_accessible_than_setter", "compatible accessor visibility", atom_str(c, k1))
			}
			break
		}
	}
}

@(private = "file", require_results)
_class_auto_accessor_assigned_in_init_block :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	body: []ast.Class_Element,
	key_atom: str.Atom,
	is_static: bool,
) -> bool {
	for elem in body {
		if is_static {
			if sb, is_sb := elem.(^ast.Static_Block); is_sb && sb != nil {
				if _stmts_assign_this_prop_any_path(c, file_id, sb.body, key_atom) {
					return true
				}
			}
		} else {
			if md, is_md := elem.(^ast.Method_Definition); is_md && md != nil && md.kind == .Constructor && md.value != nil && md.value.body != nil {
				if _stmts_assign_this_prop_any_path(c, file_id, md.value.body.statements, key_atom) {
					return true
				}
			}
		}
	}
	return false
}

@(private = "file", require_results)
_stmts_assign_this_prop_any_path :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	stmts: []ast.Stmt,
	key_atom: str.Atom,
	depth: int = 0,
) -> bool {
	if depth >= 16 {
		return false
	}
	for st in stmts {
		if st == nil {
			continue
		}
		#partial switch s in st {
		case ^ast.Expr_Stmt:
			if s != nil {
				if ae, is_ae := ast.expr_without_parens(s.expression).(^ast.Assignment_Expr); is_ae && ae != nil && ae.op == .Assign {
					if sm, is_sm := ae.left.(^ast.Static_Member_Expr); is_sm && sm != nil && _is_this_expr(sm.object) && intern_str(c, sm.property.name) == key_atom {
						return true
					}
					if cm, is_cm := ae.left.(^ast.Computed_Member_Expr); is_cm && cm != nil && _is_this_expr(cm.object) {
						kt := check_expr(c, file_id, cm.expression)
						if ct.store_kind(&c.store, kt) == .Unique_Symbol {
							if _unique_symbol_key_atom(c, kt) == key_atom {
								return true
							}
						} else if lit := ct.store_literal(&c.store, kt); lit != nil {
							if (lit.kind == .String && lit.str_atom == key_atom) ||
								(lit.kind == .Number && len(lit.raw_text) > 0 && intern_str(c, lit.raw_text) == key_atom) {
								return true
							}
						}
					}
				}
			}
		case ^ast.Block_Stmt:
			if s != nil && _stmts_assign_this_prop_any_path(c, file_id, s.body, key_atom, depth + 1) {
				return true
			}
		case ^ast.If_Stmt:
			if s != nil {
				if s.consequent != nil && _stmts_assign_this_prop_any_path(c, file_id, []ast.Stmt{s.consequent}, key_atom, depth + 1) {
					return true
				}
				if s.alternate != nil && _stmts_assign_this_prop_any_path(c, file_id, []ast.Stmt{s.alternate}, key_atom, depth + 1) {
					return true
				}
			}
		case ^ast.Try_Stmt:
			if s != nil {
				if s.block != nil && _stmts_assign_this_prop_any_path(c, file_id, s.block.body, key_atom, depth + 1) {
					return true
				}
				if s.handler != nil && s.handler.body != nil && _stmts_assign_this_prop_any_path(c, file_id, s.handler.body.body, key_atom, depth + 1) {
					return true
				}
				if s.finalizer != nil && _stmts_assign_this_prop_any_path(c, file_id, s.finalizer.body, key_atom, depth + 1) {
					return true
				}
			}
		}
	}
	return false
}

// TS2408: Setters cannot return a value (`return expr;`; bare `return;` is allowed).
@(private = "package")
_check_setter_no_return_value :: proc(
	c: ^Checker,
	file_id: binder.File_Id,
	stmts: []ast.Stmt,
	depth: int = 0,
) {
	if c == nil || c.diags == nil || depth >= 32 {
		return
	}
	for st in stmts {
		if st == nil {
			continue
		}
		#partial switch s in st {
		case ^ast.Return_Stmt:
			if s != nil && s.argument != nil {
				emit_diag(c, file_id, s.span, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "setter_return_value", "no return value", "return expression")
			}
		case ^ast.Block_Stmt:
			if s != nil {
				_check_setter_no_return_value(c, file_id, s.body, depth + 1)
			}
		case ^ast.If_Stmt:
			if s != nil {
				if s.consequent != nil {
					_check_setter_no_return_value(c, file_id, []ast.Stmt{s.consequent}, depth + 1)
				}
				if s.alternate != nil {
					_check_setter_no_return_value(c, file_id, []ast.Stmt{s.alternate}, depth + 1)
				}
			}
		case ^ast.While_Stmt:
			if s != nil && s.body != nil {
				_check_setter_no_return_value(c, file_id, []ast.Stmt{s.body}, depth + 1)
			}
		case ^ast.Do_While_Stmt:
			if s != nil && s.body != nil {
				_check_setter_no_return_value(c, file_id, []ast.Stmt{s.body}, depth + 1)
			}
		case ^ast.For_Stmt:
			if s != nil && s.body != nil {
				_check_setter_no_return_value(c, file_id, []ast.Stmt{s.body}, depth + 1)
			}
		case ^ast.For_In_Stmt:
			if s != nil && s.body != nil {
				_check_setter_no_return_value(c, file_id, []ast.Stmt{s.body}, depth + 1)
			}
		case ^ast.For_Of_Stmt:
			if s != nil && s.body != nil {
				_check_setter_no_return_value(c, file_id, []ast.Stmt{s.body}, depth + 1)
			}
		case ^ast.Switch_Stmt:
			if s != nil {
				for cs in s.cases {
					if cs != nil {
						_check_setter_no_return_value(c, file_id, cs.consequent, depth + 1)
					}
				}
			}
		case ^ast.Try_Stmt:
			if s != nil {
				if s.block != nil {
					_check_setter_no_return_value(c, file_id, s.block.body, depth + 1)
				}
				if s.handler != nil && s.handler.body != nil {
					_check_setter_no_return_value(c, file_id, s.handler.body.body, depth + 1)
				}
				if s.finalizer != nil {
					_check_setter_no_return_value(c, file_id, s.finalizer.body, depth + 1)
				}
			}
		case ^ast.Labeled_Stmt:
			if s != nil && s.body != nil {
				_check_setter_no_return_value(c, file_id, []ast.Stmt{s.body}, depth + 1)
			}
		}
	}
}
