#+vet explicit-allocators
#+private
package semantic

import "mimir:ast"
import "mimir:diag"
import "mimir:ecmascript"
import sp "mimir:span"
import "mimir:str"

// =============================================================================
// 1. `export =` Coexisting with Other Exports
// =============================================================================

_check_ts_export_assignment_in_program :: proc(b: ^Semantic_Builder, prog: ^ast.Program) {
	if prog == nil {
		return
	}
	_check_ts_export_assignment_in_stmts(b, prog.body)
}

_check_ts_export_assignment_in_namespace :: proc(b: ^Semantic_Builder, decl: ^ast.Ts_Module_Declaration) {
	if decl == nil {
		return
	}
	switch body in decl.body {
	case ^ast.Ts_Module_Declaration:
		_check_ts_export_assignment_in_namespace(b, body)
	case ^ast.Ts_Module_Block:
		if body != nil {
			_check_ts_export_assignment_in_stmts(b, body.body)
		}
	}
}

_check_ts_export_assignment_in_stmts :: proc(b: ^Semantic_Builder, stmts: []ast.Stmt) {
	has_other_exports := false
	has_export_assign := false

	for stmt in stmts {
		#partial switch s in stmt {
		case ^ast.Ts_Export_Assignment:
			if s != nil {
				has_export_assign = true
			}
		case ^ast.Export_Named_Declaration:
			if s != nil && len(s.specifiers) > 0 {
				has_other_exports = true
			}
		case ^ast.Export_From_Declaration:
			if s != nil && len(s.specifiers) > 0 {
				has_other_exports = true
			}
		case ^ast.Export_Declaration, ^ast.Export_Default_Declaration, ^ast.Export_All_Declaration:
			has_other_exports = true
		}
	}

	if has_export_assign && has_other_exports {
		for stmt in stmts {
			if ea, is_ea := stmt.(^ast.Ts_Export_Assignment); is_ea && ea != nil {
				_emit_error(
					b,
					diag.DIAG_T_EXPORT_ASSIGNMENT_CONFLICT,
					ea.span,
					"export_assignment_conflict",
					found = "export =",
				)
			}
		}
	}
}

// =============================================================================
// 2. Type Annotation on `for-in` / `for-of` Left Declarator
// =============================================================================

_check_ts_for_statement_left :: proc(b: ^Semantic_Builder, left: ast.For_Left, is_for_in: bool) {
	decl, is_decl := left.(^ast.Variable_Declaration)
	if !is_decl || decl == nil {
		return
	}
	for declarator in decl.declarations {
		if declarator != nil && declarator.type_annotation != nil {
			_emit_error(
				b,
				diag.DIAG_T_FOR_LEFT_TYPE_ANNOTATION,
				ast.pattern_span(declarator.binding),
				"for_left_type_annotation",
				found = "for-in" if is_for_in else "for-of",
			)
		}
	}
}

// =============================================================================
// 3. TS Class: Abstract Members in Concrete Class & Missing Overload Implementations
// =============================================================================

@(require_results)
_class_elem_is_abstract :: proc "contextless" (elem: ast.Class_Element) -> (is_abstract: bool, is_prop: bool, span: sp.Span) {
	switch e in elem {
	case ^ast.Property_Definition:
		if e != nil && (.Abstract in e.flags) {
			return true, true, ast.property_key_span(e.key)
		}
	case ^ast.Accessor_Property:
		if e != nil && (.Abstract in e.flags) {
			return true, true, ast.property_key_span(e.key)
		}
	case ^ast.Method_Definition:
		if e != nil && (.Abstract in e.flags) {
			return true, false, ast.property_key_span(e.key)
		}
	case ^ast.Static_Block, ^ast.Ts_Index_Signature:
	}
	return false, false, sp.SPAN_NONE
}

@(private = "file", require_results)
_method_static_name :: proc "contextless" (key: ast.Property_Key, computed: bool) -> (str.JS_String, bool) {
	if !computed {
		switch k in key {
		case ^ast.Ident_Name:
			if k == nil {
				return "", false
			}
			return str.JS_String(k.name), true
		case ^ast.Private_Ident:
			return "", false
		case ast.Expr:
			#partial switch e in k {
			case ^ast.String_Literal:
				if e == nil {
					return "", false
				}
				return e.value, true
			case ^ast.Numeric_Literal:
				if e == nil || len(e.raw) == 0 {
					return "", false
				}
				return str.JS_String(e.raw), true
			case ^ast.BigInt_Literal:
				if e == nil {
					return "", false
				}
				if len(e.value) > 0 {
					return str.JS_String(e.value), true
				}
				if len(e.raw) > 0 {
					return str.JS_String(e.raw), true
				}
			}
		}
		return "", false
	}

	expr, is_expr := key.(ast.Expr)
	if !is_expr {
		return "", false
	}
	#partial switch e in expr {
	case ^ast.String_Literal:
		if e == nil {
			return "", false
		}
		return e.value, true
	case ^ast.Template_Literal:
		if e != nil && len(e.expressions) == 0 && len(e.quasis) == 1 && e.quasis[0] != nil {
			q := e.quasis[0]
			if !(.Cooked_Invalid in q.flags) {
				return q.cooked, true
			}
		}
	case ^ast.Numeric_Literal:
		if e == nil || len(e.raw) == 0 {
			return "", false
		}
		return str.JS_String(e.raw), true
	case ^ast.BigInt_Literal:
		if e == nil {
			return "", false
		}
		if len(e.value) > 0 {
			return str.JS_String(e.value), true
		}
		if len(e.raw) > 0 {
			return str.JS_String(e.raw), true
		}
	case ^ast.Null_Literal:
		if e != nil {
			return str.JS_String("null"), true
		}
	}
	return "", false
}

_check_ts_class :: proc(b: ^Semantic_Builder, cls: ^ast.Class_Node) {
	if cls == nil || cls.body == nil {
		return
	}

	if !(.Abstract in cls.flags) {
		for elem in cls.body.body {
			is_abs, is_prop, err_span := _class_elem_is_abstract(elem)
			if is_abs {
				_emit_error(
					b,
					diag.DIAG_T_ABSTRACT_IN_CONCRETE,
					err_span,
					"abstract_property_in_concrete_class" if is_prop else "abstract_method_in_concrete_class",
				)
			}
		}
	}

	if !_in_ambient(b) {
		elems := cls.body.body
		in_overload_group := false
		for i in 0 ..< len(elems) {
			m, is_method := elems[i].(^ast.Method_Definition)
			if is_method &&
			   m != nil &&
			   !(.Abstract in m.flags) &&
			   !(.Optional in m.flags) &&
			   m.value != nil &&
			   m.value.kind == .TS_Empty_Body_Function {
				a_name, a_has_name := _method_static_name(m.key, .Computed in m.flags)
				next_is_same := false
				if i + 1 < len(elems) {
					if next_m, ok := elems[i + 1].(^ast.Method_Definition); ok &&
					   next_m != nil &&
					   (.Static in m.flags) == (.Static in next_m.flags) &&
					   m.kind == next_m.kind &&
					   !(.Abstract in next_m.flags) {
						b_name, b_has_name := _method_static_name(next_m.key, .Computed in next_m.flags)
						if a_has_name == b_has_name && (!a_has_name || a_name == b_name) {
							next_is_same = true
						}
					}
				}
				if next_is_same {
					in_overload_group = true
				} else if a_has_name || in_overload_group {
					tag := "constructor_impl_missing" if m.kind == .Constructor else "method_impl_missing"
					_emit_error(b, diag.DIAG_T_MISSING_IMPLEMENTATION, ast.property_key_span(m.key), tag)
					in_overload_group = false
				} else {
					in_overload_group = false
				}
			} else {
				in_overload_group = false
			}
		}
	}
}

// =============================================================================
// 4. TS Method Definition: Param Props in Overload Constructor & Accessor Without Body
// =============================================================================

_check_ts_method_definition :: proc(b: ^Semantic_Builder, m: ^ast.Method_Definition) {
	if m == nil || m.value == nil {
		return
	}
	is_empty_body := m.value.kind == .TS_Empty_Body_Function
	if !is_empty_body {
		return
	}

	if m.kind == .Constructor && m.value.params != nil {
		for param in m.value.params.items {
			if param == nil {
				continue
			}
			has_modifier := param.accessibility != .None || (.Readonly in param.flags) || (.Override in param.flags)
			if has_modifier {
				_emit_error(
					b,
					diag.DIAG_T_PARAM_PROP_NO_IMPL,
					param.span,
					"parameter_property_without_impl",
				)
			}
		}
	}

	if (m.kind == .Get || m.kind == .Set) && !(.Abstract in m.flags) && !_in_ambient(b) {
		_emit_error(
			b,
			diag.DIAG_T_MISSING_IMPLEMENTATION,
			ast.property_key_span(m.key),
			"accessor_without_body",
		)
	}
}

// =============================================================================
// 5. TS Signature Formal Parameters: Duplicate Bound Names
// =============================================================================

_Sig_Param_Dup_Entry :: struct {
	name: string,
	span: sp.Span,
}

_Sig_Param_Dup_Ctx :: struct {
	b:           ^Semantic_Builder,
	inline_seen: [dynamic; 8]_Sig_Param_Dup_Entry,
	spill_seen:  map[string]sp.Span,
	use_map:     bool,
}

_sig_param_dup_cb :: proc(ident: ^ast.Binding_Ident, user_data: rawptr) {
	ctx := (^_Sig_Param_Dup_Ctx)(user_data)
	if ident == nil || len(ident.name) == 0 {
		return
	}
	if !ctx.use_map {
		for entry in ctx.inline_seen {
			if entry.name == ident.name {
				_emit_error(
					ctx.b,
					diag.DIAG_S_REDECLARATION,
					ident.span,
					"redeclaration",
					found = ident.name,
					prev_span = entry.span,
				)
				return
			}
		}
		if append(&ctx.inline_seen, _Sig_Param_Dup_Entry{name = ident.name, span = ident.span}) > 0 {
			return
		}
		ctx.spill_seen = make(map[string]sp.Span, 16, ctx.b.allocator)
		ctx.use_map = true
		for entry in ctx.inline_seen {
			ctx.spill_seen[entry.name] = entry.span
		}
	}
	if prev_span, exists := ctx.spill_seen[ident.name]; exists {
		_emit_error(
			ctx.b,
			diag.DIAG_S_REDECLARATION,
			ident.span,
			"redeclaration",
			found = ident.name,
			prev_span = prev_span,
		)
	} else {
		ctx.spill_seen[ident.name] = ident.span
	}
}

_check_ts_formal_parameters :: proc(b: ^Semantic_Builder, params: ^ast.Formal_Parameters) {
	if params == nil || params.kind != .Signature {
		return
	}
	total := len(params.items) + (1 if params.rest != nil else 0)
	if total < 2 {
		return
	}
	ctx := _Sig_Param_Dup_Ctx{
		b = b,
	}
	defer if ctx.use_map {
		delete(ctx.spill_seen)
	}
	ecmascript.bound_names_of_formal_params(params, _sig_param_dup_cb, &ctx)
}

// =============================================================================
// 6, 7 & 8. JSDoc Type Syntax (`?T`, `T?`, `!T`, `T!`, `*`)
// =============================================================================

_check_jsdoc_nullable_type :: proc(b: ^Semantic_Builder, ty: ^ast.Jsdoc_Nullable_Type) {
	if ty == nil {
		return
	}
	_emit_error(
		b,
		diag.DIAG_T_JSDOC_TYPE_SYNTAX,
		ty.span,
		"jsdoc_nullable_type",
		found = "T?" if ty.postfix else "?T",
	)
}

_check_jsdoc_non_nullable_type :: proc(b: ^Semantic_Builder, ty: ^ast.Jsdoc_Non_Nullable_Type) {
	if ty == nil {
		return
	}
	_emit_error(
		b,
		diag.DIAG_T_JSDOC_TYPE_SYNTAX,
		ty.span,
		"jsdoc_non_nullable_type",
		found = "T!" if ty.postfix else "!T",
	)
}

_check_jsdoc_unknown_type :: proc(b: ^Semantic_Builder, ty: ^ast.Jsdoc_Unknown_Type) {
	if ty == nil {
		return
	}
	_emit_error(
		b,
		diag.DIAG_T_JSDOC_TYPE_SYNTAX,
		ty.span,
		"jsdoc_unknown_type",
		found = "*",
	)
}

// =============================================================================
// 9. Type Predicate Position (`x is T` / `asserts x`)
// =============================================================================

@(require_results)
_is_allowed_type_predicate_position :: proc "contextless" (b: ^Semantic_Builder) -> bool {
	parent, ok1 := ancestry_from_top(&b.ancestry, 1)
	if !ok1 {
		return false
	}
	if _, is_ann := parent.node.(^ast.Ts_Type_Annotation); !is_ann {
		return false
	}

	gp, ok2 := ancestry_from_top(&b.ancestry, 2)
	if !ok2 {
		return false
	}

	#partial switch node in gp.node {
	case ^ast.Function_Node:
		ggp, ok3 := ancestry_from_top(&b.ancestry, 3)
		if !ok3 {
			return true
		}
		#partial switch owner in ggp.node {
		case ^ast.Method_Definition:
			return owner != nil && owner.kind == .Method
		case ^ast.Object_Method_Property:
			return owner != nil && owner.kind == .Init
		}
		return true
	case ^ast.Arrow_Function_Expr, ^ast.Ts_Function_Type, ^ast.Ts_Call_Signature_Declaration:
		return true
	case ^ast.Ts_Method_Signature:
		return node != nil && node.kind == .Method
	}
	return false
}

_check_ts_type_predicate :: proc(b: ^Semantic_Builder, pred: ^ast.Ts_Type_Predicate) {
	if pred == nil {
		return
	}
	if !_is_allowed_type_predicate_position(b) {
		_emit_error(
			b,
			diag.DIAG_T_TYPE_PREDICATE_POSITION,
			pred.span,
			"type_predicate_invalid_position",
		)
	}
}

// =============================================================================
// 10, 11 & 12. External Module, Namespace & Global Declaration Context
// =============================================================================

@(require_results)
_node_is_module_decl :: proc "contextless" (node: ast.Ast_Node) -> bool {
	#partial switch _ in node {
	case ^ast.Import_Declaration,
	     ^ast.Export_Declaration,
	     ^ast.Export_Named_Declaration,
	     ^ast.Export_From_Declaration,
	     ^ast.Export_Default_Declaration,
	     ^ast.Export_All_Declaration,
	     ^ast.Ts_Export_Assignment,
	     ^ast.Ts_Namespace_Export_Declaration:
		return true
	}
	return false
}

_check_ts_module_or_global_placement :: proc(b: ^Semantic_Builder, span: sp.Span) {
	n := ancestry_len(&b.ancestry)
	for i := n - 2; i >= 0; i -= 1 {
		f, _ := ancestry_index(&b.ancestry, i)
		#partial switch _ in f.node {
		case ^ast.Program, ^ast.Ts_Module_Block, ^ast.Ts_Module_Declaration:
			return
		}
		if _node_is_module_decl(f.node) {
			continue
		}
		_emit_error(
			b,
			diag.DIAG_T_INVALID_NAMESPACE_CONTEXT,
			span,
			"not_allowed_namespace_declaration",
		)
		return
	}
}

_check_ts_external_module_declaration :: proc(b: ^Semantic_Builder, decl: ^ast.Ts_Module_Declaration) {
	if decl == nil {
		return
	}

	// Find nearest non-module-export-wrapper ancestor.
	n := ancestry_len(&b.ancestry)
	a1_idx := -1
	for i := n - 2; i >= 0; i -= 1 {
		f, _ := ancestry_index(&b.ancestry, i)
		if !_node_is_module_decl(f.node) {
			a1_idx = i
			break
		}
	}

	if a1_idx >= 0 {
		a1, _ := ancestry_index(&b.ancestry, a1_idx)
		#partial switch _ in a1.node {
		case ^ast.Program:
			// Valid top-level ambient module declaration.
		case ^ast.Ts_Module_Block:
			a2_idx := -1
			for i := a1_idx - 1; i >= 0; i -= 1 {
				f, _ := ancestry_index(&b.ancestry, i)
				if !_node_is_module_decl(f.node) {
					a2_idx = i
					break
				}
			}
			valid_augmentation := false
			is_nested_mod := false
			if a2_idx >= 0 {
				a2, _ := ancestry_index(&b.ancestry, a2_idx)
				if parent_mod, is_mod := a2.node.(^ast.Ts_Module_Declaration); is_mod && parent_mod != nil {
					is_nested_mod = true
					if _ts_module_is_external(parent_mod) && b.is_script {
						a3_idx := -1
						for i := a2_idx - 1; i >= 0; i -= 1 {
							f, _ := ancestry_index(&b.ancestry, i)
							if !_node_is_module_decl(f.node) {
								a3_idx = i
								break
							}
						}
						if a3_idx >= 0 {
							a3, _ := ancestry_index(&b.ancestry, a3_idx)
							_, valid_augmentation = a3.node.(^ast.Program)
						}
					}
				}
			}
			if !valid_augmentation {
				tag := "nested_ambient_module" if is_nested_mod else "not_allowed_ambient_module"
				_emit_error(b, diag.DIAG_T_INVALID_NAMESPACE_CONTEXT, decl.span, tag)
			}
		case ^ast.Ts_Module_Declaration:
			_emit_error(b, diag.DIAG_T_INVALID_NAMESPACE_CONTEXT, decl.span, "nested_ambient_module")
		case:
			_emit_error(b, diag.DIAG_T_INVALID_NAMESPACE_CONTEXT, decl.span, "not_allowed_ambient_module")
		}
	}

	if blk, is_blk := decl.body.(^ast.Ts_Module_Block); is_blk && blk != nil {
		_check_ts_export_assignment_in_stmts(b, blk.body)
	}
}

_check_ts_namespace_declaration :: proc(b: ^Semantic_Builder, decl: ^ast.Ts_Module_Declaration) {
	if decl == nil {
		return
	}
	_check_ts_module_or_global_placement(b, decl.span)
	_check_ts_export_assignment_in_namespace(b, decl)
}

_check_ts_global_declaration :: proc(b: ^Semantic_Builder, decl: ^ast.Ts_Module_Declaration) {
	if decl == nil {
		return
	}
	_check_ts_module_or_global_placement(b, decl.span)
	if !decl.declare && !_in_ambient(b) {
		err_span := decl.span
		if id, ok := decl.name.(^ast.Ident_Name); ok && id != nil {
			err_span = id.span
		}
		_emit_error(
			b,
			diag.DIAG_T_INVALID_NAMESPACE_CONTEXT,
			err_span,
			"global_augmentation_requires_declare",
		)
	}
}

// =============================================================================
// 13. TS Enum Declaration (Duplicate Lone-Surrogate Members & Missing Initializer)
// =============================================================================

_check_ts_enum_declaration :: proc(b: ^Semantic_Builder, decl: ^ast.Ts_Enum_Declaration) {
	if decl == nil || decl.body == nil {
		return
	}

	need_initializer := false
	lone_surrogates: map[str.JS_String]sp.Span
	has_lone_map := false
	defer if has_lone_map {
		delete(lone_surrogates)
	}

	for member in decl.body.members {
		if member == nil {
			continue
		}

		// Check duplicate lone-surrogate member names (not stored in UTF-8 Scoping table).
		js_name: str.JS_String
		has_lone := false
		name_span := sp.SPAN_NONE
		switch n in member.name {
		case ^ast.Ident_Name:
		case ^ast.String_Literal:
			if n != nil && (.Has_Lone_Surrogate in n.flags) {
				js_name = n.value
				has_lone = true
				name_span = n.span
			}
		case ^ast.Template_Literal:
			if n != nil && len(n.expressions) == 0 && len(n.quasis) == 1 && n.quasis[0] != nil {
				q := n.quasis[0]
				if !(.Cooked_Invalid in q.flags) && (.Has_Lone_Surrogate in q.flags) {
					js_name = q.cooked
					has_lone = true
					name_span = n.span
				}
			}
		}

		if has_lone {
			if !has_lone_map {
				lone_surrogates = make(map[str.JS_String]sp.Span, 4, b.allocator)
				has_lone_map = true
			}
			if prev_span, exists := lone_surrogates[js_name]; exists {
				_emit_error(
					b,
					diag.DIAG_S_REDECLARATION,
					name_span,
					"duplicate_enum_member",
					prev_span = prev_span,
				)
			} else {
				lone_surrogates[js_name] = name_span
			}
		}

		if member.initializer != nil {
			inner := ast.expr_without_parens(member.initializer)
			is_const_numeric_form := false
			#partial switch _ in inner {
			case ^ast.Numeric_Literal,
			     ^ast.Ident_Ref,
			     ^ast.Static_Member_Expr,
			     ^ast.Computed_Member_Expr,
			     ^ast.Private_Field_Expr,
			     ^ast.Binary_Expr,
			     ^ast.Unary_Expr:
				is_const_numeric_form = true
			}
			need_initializer = !is_const_numeric_form
		} else if need_initializer && (decl.is_const || !_in_ambient(b)) {
			_emit_error(
				b,
				diag.DIAG_T_ENUM_MEMBER_INITIALIZER,
				member.span,
				"enum_member_must_have_initializer",
			)
		}
	}
}

// =============================================================================
// 14. `infer` Type Outside Conditional `extends` Clause
// =============================================================================

_check_ts_infer_type :: proc(b: ^Semantic_Builder, infer_ty: ^ast.Ts_Infer_Type) {
	if infer_ty == nil {
		return
	}
	in_extends := false
	n := ancestry_len(&b.ancestry)
	for i := n - 2; i >= 0; i -= 1 {
		f, _ := ancestry_index(&b.ancestry, i)
		if ct, is_ct := f.node.(^ast.Ts_Conditional_Type); is_ct && ct != nil {
			ext_span := ast.ts_type_span(ct.extends_type)
			if !sp.is_none(ext_span) &&
			   ext_span.start <= infer_ty.span.start &&
			   infer_ty.span.end <= ext_span.end {
				in_extends = true
				break
			}
		}
	}
	if !in_extends {
		_emit_error(
			b,
			diag.DIAG_T_INFER_OUTSIDE_EXTENDS,
			infer_ty.span,
			"infer_outside_extends",
			found = "infer",
		)
	}
}
