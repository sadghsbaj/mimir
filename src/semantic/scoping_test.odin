package semantic

import "base:runtime"
import "core:math"
import "core:testing"
import "mimir:arena"
import "mimir:ast"
import sp "mimir:span"
import "mimir:str"
import "mimir:syntax"

@(test)
test_scoping_scopes_and_strict_inheritance :: proc(t: ^testing.T) {
	s: Scoping
	err := scoping_init(&s, context.allocator)
	testing.expect_value(t, err, nil)
	defer scoping_destroy(&s)

	root := scoping_add_scope(&s, syntax.SCOPE_ID_NONE, syntax.Node_Id(0), {.Top})
	block_sloppy := scoping_add_scope(&s, root, syntax.Node_Id(1), {})
	fn_strict := scoping_add_scope(&s, block_sloppy, syntax.Node_Id(2), {.Function, .Strict_Mode})
	block_in_strict := scoping_add_scope(&s, fn_strict, syntax.Node_Id(3), {})
	arrow_in_strict := scoping_add_scope(&s, block_in_strict, syntax.Node_Id(4), {.Function, .Arrow})

	testing.expect_value(t, scoping_scope_count(&s), u32(5))
	testing.expect_value(t, scoping_scope_parent(&s, root), syntax.SCOPE_ID_NONE)
	testing.expect_value(t, scoping_scope_parent(&s, block_sloppy), root)
	testing.expect_value(t, scoping_scope_parent(&s, arrow_in_strict), block_in_strict)
	testing.expect_value(t, scoping_scope_node_id(&s, fn_strict), syntax.Node_Id(2))

	testing.expect_value(t, scoping_scope_is_strict(&s, root), false)
	testing.expect_value(t, scoping_scope_is_strict(&s, block_sloppy), false)
	testing.expect_value(t, scoping_scope_is_strict(&s, fn_strict), true)
	testing.expect_value(t, scoping_scope_is_strict(&s, block_in_strict), true)
	testing.expect_value(t, scoping_scope_is_strict(&s, arrow_in_strict), true)
	testing.expect(t, .Arrow in scoping_scope_flags(&s, arrow_in_strict))

	// Sentinel / out-of-bounds safety.
	testing.expect_value(t, scoping_scope_parent(&s, syntax.SCOPE_ID_NONE), syntax.SCOPE_ID_NONE)
	testing.expect_value(t, scoping_scope_node_id(&s, syntax.Scope_Id(99)), syntax.NODE_ID_NONE)
	testing.expect_value(t, scoping_scope_is_strict(&s, syntax.Scope_Id(99)), false)
}

@(test)
test_scoping_bindings_zero_alloc_lookup_and_shadow :: proc(t: ^testing.T) {
	s: Scoping
	err := scoping_init(&s, context.allocator)
	testing.expect_value(t, err, nil)
	defer scoping_destroy(&s)

	root := scoping_add_scope(&s, syntax.SCOPE_ID_NONE, syntax.Node_Id(0), {.Top})
	catch_scope := scoping_add_scope(&s, root, syntax.Node_Id(5), {.Catch_Clause})

	foo_atom, ierr1 := scoping_intern(&s, "foo")
	testing.expect_value(t, ierr1, nil)
	testing.expect_value(t, scoping_atom_str(&s, foo_atom), "foo")

	e_atom, ierr2 := scoping_intern(&s, "errVal")
	testing.expect_value(t, ierr2, nil)

	foo_sym := scoping_add_binding(
		&s,
		root,
		foo_atom,
		sp.from_bounds(6, 9),
		syntax.Node_Id(2),
		{.Block_Scoped_Variable, .Const_Variable},
	)

	// Shadow symbol on existing key must NOT overwrite primary binding in `bindings`.
	shadow_sym := scoping_add_shadow_symbol(
		&s,
		root,
		foo_atom,
		sp.from_bounds(20, 23),
		syntax.Node_Id(8),
		{.Function_Scoped_Variable},
	)
	testing.expect(t, shadow_sym != foo_sym)

	// Shadow symbol on absent key inserts into `bindings`.
	catch_sym := scoping_add_shadow_symbol(
		&s,
		catch_scope,
		e_atom,
		sp.from_bounds(30, 36),
		syntax.Node_Id(9),
		{.Catch_Variable},
	)
	outer_var_sym := scoping_add_binding(
		&s,
		root,
		e_atom,
		sp.from_bounds(45, 51),
		syntax.Node_Id(10),
		{.Function_Scoped_Variable},
	)
	s.catch_var_bindings[catch_sym] = outer_var_sym
	s.no_side_effects_symbols[foo_sym] = {}

	testing.expect_value(t, scoping_symbol_count(&s), u32(4))
	testing.expect_value(t, scoping_symbol_name(&s, foo_sym), "foo")
	testing.expect_value(t, scoping_symbol_span(&s, foo_sym), sp.from_bounds(6, 9))
	testing.expect_value(t, scoping_symbol_scope(&s, foo_sym), root)
	testing.expect_value(t, scoping_symbol_declaration(&s, foo_sym), syntax.Node_Id(2))
	testing.expect_value(t, scoping_symbol_flags(&s, foo_sym), syntax.Symbol_Flags{.Block_Scoped_Variable, .Const_Variable})
	testing.expect_value(t, s.catch_var_bindings[catch_sym], outer_var_sym)
	_, has_no_se := s.no_side_effects_symbols[foo_sym]
	testing.expect(t, has_no_se)

	// Prove zero-allocation lookup for find_binding_str on both hit and miss.
	{
		context.allocator = runtime.panic_allocator()

		found_foo, ok_foo := find_binding_str(&s, root, "foo")
		testing.expect(t, ok_foo)
		testing.expect_value(t, found_foo, foo_sym)

		found_catch, ok_catch := find_binding_str(&s, catch_scope, "errVal")
		testing.expect(t, ok_catch)
		testing.expect_value(t, found_catch, catch_sym)

		missing_sym, ok_miss := find_binding_str(&s, root, "never_interned_ident")
		testing.expect(t, !ok_miss)
		testing.expect_value(t, missing_sym, syntax.SYMBOL_ID_NONE)
	}
}

@(test)
test_scoping_csr_resolved_refs_and_unresolved :: proc(t: ^testing.T) {
	s: Scoping
	err := scoping_init(&s, context.allocator)
	testing.expect_value(t, err, nil)
	defer scoping_destroy(&s)

	root := scoping_add_scope(&s, syntax.SCOPE_ID_NONE, syntax.Node_Id(0), {.Top})
	a_atom, _ := scoping_intern(&s, "a")
	b_atom, _ := scoping_intern(&s, "b")
	c_atom, _ := scoping_intern(&s, "c")
	g_atom, _ := scoping_intern(&s, "globalThing")

	sym_a := scoping_add_binding(&s, root, a_atom, sp.from_bounds(0, 1), syntax.Node_Id(1), {.Block_Scoped_Variable})
	sym_b := scoping_add_binding(&s, root, b_atom, sp.from_bounds(2, 3), syntax.Node_Id(2), {.Block_Scoped_Variable})
	sym_c := scoping_add_binding(&s, root, c_atom, sp.from_bounds(4, 5), syntax.Node_Id(3), {.Block_Scoped_Variable})

	r0 := scoping_add_reference(&s, syntax.Node_Id(10), root, {.Read})
	r1 := scoping_add_reference(&s, syntax.Node_Id(11), root, {.Write})
	r2 := scoping_add_reference(&s, syntax.Node_Id(12), root, {.Read})
	r3 := scoping_add_reference(&s, syntax.Node_Id(13), root, {.Read, .Write})
	r4 := scoping_add_reference(&s, syntax.Node_Id(14), root, {.Type})

	// Interleaved resolution: a <- {r0, r3}, b <- {r1}, c <- {}, unresolved <- {r2, r4}.
	scoping_resolve_reference(&s, r0, sym_a)
	scoping_resolve_reference(&s, r1, sym_b)
	scoping_resolve_reference(&s, r3, sym_a)
	scoping_add_root_unresolved(&s, g_atom, r2)
	scoping_add_root_unresolved(&s, g_atom, r4)

	scoping_finalize_resolved_refs(&s)

	testing.expect_value(t, scoping_reference_count(&s), u32(5))
	testing.expect_value(t, len(s.resolved_refs), 3)
	testing.expect_value(t, scoping_reference_symbol(&s, r0), sym_a)
	testing.expect_value(t, scoping_reference_symbol(&s, r2), syntax.SYMBOL_ID_NONE)
	testing.expect_value(t, scoping_reference_node_id(&s, r3), syntax.Node_Id(13))
	testing.expect_value(t, scoping_reference_scope(&s, r3), root)
	testing.expect_value(t, scoping_reference_flags(&s, r3), syntax.Reference_Flags{.Read, .Write})

	a_refs := scoping_symbol_resolved_references(&s, sym_a)
	testing.expect_value(t, len(a_refs), 2)
	testing.expect_value(t, a_refs[0], r0)
	testing.expect_value(t, a_refs[1], r3)

	b_refs := scoping_symbol_resolved_references(&s, sym_b)
	testing.expect_value(t, len(b_refs), 1)
	testing.expect_value(t, b_refs[0], r1)

	c_refs := scoping_symbol_resolved_references(&s, sym_c)
	testing.expect_value(t, len(c_refs), 0)

	// Re-finalizing after resolving an additional reference must cleanly rebuild without leaks.
	scoping_resolve_reference(&s, r4, sym_c)
	scoping_finalize_resolved_refs(&s)
	testing.expect_value(t, len(s.resolved_refs), 4)
	c_refs_after := scoping_symbol_resolved_references(&s, sym_c)
	testing.expect_value(t, len(c_refs_after), 1)
	testing.expect_value(t, c_refs_after[0], r4)

	// Root unresolved query must also be zero-alloc.
	{
		context.allocator = runtime.panic_allocator()
		unres := scoping_root_unresolved_str(&s, "globalThing")
		testing.expect_value(t, len(unres), 2)
		testing.expect_value(t, unres[0], r2)
		testing.expect_value(t, unres[1], r4)

		none_unres := scoping_root_unresolved_str(&s, "not_present")
		testing.expect_value(t, len(none_unres), 0)
	}
}

@(test)
test_scoping_redeclarations_chain_and_merge_matrix :: proc(t: ^testing.T) {
	s: Scoping
	err := scoping_init(&s, context.allocator)
	testing.expect_value(t, err, nil)
	defer scoping_destroy(&s)

	root := scoping_add_scope(&s, syntax.SCOPE_ID_NONE, syntax.Node_Id(0), {.Top})
	atom_f, _ := scoping_intern(&s, "Foo")

	sym := scoping_add_binding(
		&s,
		root,
		atom_f,
		sp.from_bounds(0, 10),
		syntax.Node_Id(1),
		{.Interface},
	)
	testing.expect_value(t, scoping_symbol_has_redeclarations(&s, sym), false)

	// Merge second interface + namespace (Value_Module) onto same symbol.
	scoping_add_redeclaration(&s, sym, sp.from_bounds(20, 30), syntax.Node_Id(2), {.Interface})
	scoping_add_redeclaration(&s, sym, sp.from_bounds(40, 50), syntax.Node_Id(3), {.Value_Module})

	testing.expect_value(t, scoping_symbol_has_redeclarations(&s, sym), true)
	testing.expect_value(t, scoping_symbol_flags(&s, sym), syntax.Symbol_Flags{.Interface, .Value_Module})

	// Walk chain and verify original declaration is preserved first, followed by chronological merges.
	head := scoping_symbol_redecl_head(&s, sym)
	e0, ok0 := scoping_redeclaration(&s, head)
	testing.expect(t, ok0)
	testing.expect_value(t, e0.span, sp.from_bounds(0, 10))
	testing.expect_value(t, e0.declaration_node_id, syntax.Node_Id(1))
	testing.expect_value(t, e0.flags, syntax.Symbol_Flags{.Interface})

	e1, ok1 := scoping_redeclaration(&s, e0.next)
	testing.expect(t, ok1)
	testing.expect_value(t, e1.span, sp.from_bounds(20, 30))
	testing.expect_value(t, e1.declaration_node_id, syntax.Node_Id(2))
	testing.expect_value(t, e1.flags, syntax.Symbol_Flags{.Interface})

	e2, ok2 := scoping_redeclaration(&s, e1.next)
	testing.expect(t, ok2)
	testing.expect_value(t, e2.span, sp.from_bounds(40, 50))
	testing.expect_value(t, e2.declaration_node_id, syntax.Node_Id(3))
	testing.expect_value(t, e2.flags, syntax.Symbol_Flags{.Value_Module})
	testing.expect_value(t, e2.next, syntax.REDECLARATION_ID_NONE)

	// TS declaration-merging rules.
	testing.expect(t, symbol_flags_can_merge_in_mode({.Type_Import}, {.Block_Scoped_Variable, .Const_Variable}, true))
	testing.expect(t, symbol_flags_can_merge_in_mode({.Import}, {.Interface}, true))
	testing.expect(t, symbol_flags_can_merge_in_mode({.Function, .Ambient}, {.Class}, true))
	testing.expect(t, symbol_flags_can_merge_in_mode({.Class}, {.Function, .Ambient}, true))
	testing.expect(t, symbol_flags_can_merge_in_mode({.Interface}, {.Interface}, true))
	testing.expect(t, symbol_flags_can_merge_in_mode({.Interface}, {.Class}, true))
	testing.expect(t, symbol_flags_can_merge_in_mode({.Value_Module}, {.Function}, true))
	testing.expect(t, symbol_flags_can_merge_in_mode({.Value_Module}, {.Class}, true))
	testing.expect(t, symbol_flags_can_merge_in_mode({.Value_Module}, {.Regular_Enum}, true))
	testing.expect(t, symbol_flags_can_merge_in_mode({.Value_Module}, {.Value_Module}, true))
	testing.expect(t, symbol_flags_can_merge_in_mode({.Namespace_Module}, {.Block_Scoped_Variable}, true))

	// TS disallowed merges.
	testing.expect(t, !symbol_flags_can_merge_in_mode({.Import}, {.Import}, true))
	testing.expect(t, !symbol_flags_can_merge_in_mode({.Import}, {.Type_Import}, true))
	testing.expect(t, !symbol_flags_can_merge_in_mode({.Block_Scoped_Variable}, {.Block_Scoped_Variable}, true))
	testing.expect(t, !symbol_flags_can_merge_in_mode({.Type_Alias}, {.Type_Alias}, true))
	testing.expect(t, !symbol_flags_can_merge_in_mode({.Type_Alias}, {.Interface}, true))
	testing.expect(t, !symbol_flags_can_merge_in_mode({.Const_Enum}, {.Regular_Enum}, true))

	// JS strict import & class/function rules.
	testing.expect(t, !symbol_flags_can_merge_in_mode({.Import}, {.Block_Scoped_Variable}, false))
	testing.expect(t, !symbol_flags_can_merge_in_mode({.Import}, {.Function_Scoped_Variable}, false))
	testing.expect(t, !symbol_flags_can_merge_in_mode({.Import}, {.Function}, false))
	testing.expect(t, !symbol_flags_can_merge_in_mode({.Import}, {.Class}, false))
	testing.expect(t, !symbol_flags_can_merge_in_mode({.Function}, {.Class}, false))
	testing.expect(t, symbol_flags_can_merge_in_mode({.Function_Scoped_Variable}, {.Function_Scoped_Variable}, false))
	testing.expect(t, symbol_flags_can_merge_in_mode({.Function_Scoped_Variable}, {.Function}, false))
}

@(test)
test_class_table_nested_and_private_resolution :: proc(t: ^testing.T) {
	sc: Scoping
	testing.expect_value(t, scoping_init(&sc, context.allocator), nil)
	defer scoping_destroy(&sc)

	tbl: Class_Table
	testing.expect_value(t, class_table_init(&tbl, context.allocator), nil)
	defer class_table_destroy(&tbl)

	a_outer_static, _ := scoping_intern(&sc, "outerStatic")
	a_outer_after, _ := scoping_intern(&sc, "outerAfter")
	a_shared, _ := scoping_intern(&sc, "shared")
	a_inner_only, _ := scoping_intern(&sc, "innerOnly")
	a_missing, _ := scoping_intern(&sc, "missing")
	a_pub, _ := scoping_intern(&sc, "pubMethod")

	testing.expect_value(t, class_table_current_class(&tbl), syntax.CLASS_ID_NONE)

	outer := class_table_enter_class(&tbl, syntax.Node_Id(10), is_abstract = true, has_super_class = false)
	testing.expect_value(t, class_table_current_class(&tbl), outer)

	e_outer_0 := class_table_add_element(
		&tbl,
		outer,
		Class_Element_Record{
			name       = a_outer_static,
			span       = sp.from_bounds(10, 22),
			flags      = {.Property},
			is_private = true,
			is_static  = true,
		},
	)
	e_outer_1 := class_table_add_element(
		&tbl,
		outer,
		Class_Element_Record{
			name       = a_shared,
			span       = sp.from_bounds(25, 32),
			flags      = {.Method},
			is_private = true,
		},
	)
	class_table_add_private_ref(
		&tbl,
		outer,
		Private_Ident_Ref{
			name           = a_outer_static,
			span           = sp.from_bounds(35, 47),
			node_id        = syntax.Node_Id(11),
			resolved_class = syntax.CLASS_ID_NONE,
			resolved_elem  = syntax.CLASS_ELEMENT_ID_NONE,
		},
	)

	// Nested inner class interleaved BEFORE Outer finishes adding elements & refs.
	inner := class_table_enter_class(&tbl, syntax.Node_Id(20), is_abstract = false, has_super_class = true)
	testing.expect_value(t, class_table_current_class(&tbl), inner)

	e_inner_0 := class_table_add_element(
		&tbl,
		inner,
		Class_Element_Record{
			name       = a_shared,
			span       = sp.from_bounds(60, 67),
			flags      = {.Getter},
			is_private = true,
		},
	)
	e_inner_1 := class_table_add_element(
		&tbl,
		inner,
		Class_Element_Record{
			name        = a_pub,
			span        = sp.from_bounds(70, 79),
			flags       = {.Method},
			is_private  = false,
			is_override = true,
		},
	)
	e_inner_2 := class_table_add_element(
		&tbl,
		inner,
		Class_Element_Record{
			name       = a_inner_only,
			span       = sp.from_bounds(80, 90),
			flags      = {.Property},
			is_private = true,
		},
	)
	class_table_add_private_ref(
		&tbl,
		inner,
		Private_Ident_Ref{
			name           = a_outer_static,
			span           = sp.from_bounds(95, 107),
			node_id        = syntax.Node_Id(21),
			resolved_class = outer,
			resolved_elem  = e_outer_0,
		},
	)

	class_table_leave_class(&tbl)
	testing.expect_value(t, class_table_current_class(&tbl), outer)

	// Interleaved additions back on Outer after Inner closed.
	e_outer_2 := class_table_add_element(
		&tbl,
		outer,
		Class_Element_Record{
			name       = a_outer_after,
			span       = sp.from_bounds(120, 130),
			flags      = {.Property},
			is_private = true,
		},
	)
	class_table_add_private_ref(
		&tbl,
		outer,
		Private_Ident_Ref{
			name           = a_outer_after,
			span           = sp.from_bounds(135, 145),
			node_id        = syntax.Node_Id(12),
			resolved_class = outer,
			resolved_elem  = e_outer_2,
		},
	)
	class_table_leave_class(&tbl)
	testing.expect_value(t, class_table_current_class(&tbl), syntax.CLASS_ID_NONE)

	testing.expect_value(t, class_table_count(&tbl), u32(2))
	testing.expect_value(t, e_outer_0, syntax.Class_Element_Id(0))
	testing.expect_value(t, e_outer_1, syntax.Class_Element_Id(1))
	testing.expect_value(t, e_outer_2, syntax.Class_Element_Id(2))
	testing.expect_value(t, e_inner_0, syntax.Class_Element_Id(0))
	testing.expect_value(t, e_inner_1, syntax.Class_Element_Id(1))
	testing.expect_value(t, e_inner_2, syntax.Class_Element_Id(2))

	// Verify both slices remain intact and contiguous after interleaving.
	outer_elems := class_table_elements(&tbl, outer)
	testing.expect_value(t, len(outer_elems), 3)
	testing.expect_value(t, outer_elems[0].name, a_outer_static)
	testing.expect_value(t, outer_elems[1].name, a_shared)
	testing.expect_value(t, outer_elems[2].name, a_outer_after)

	inner_elems := class_table_elements(&tbl, inner)
	testing.expect_value(t, len(inner_elems), 3)
	testing.expect_value(t, inner_elems[0].name, a_shared)
	testing.expect_value(t, inner_elems[1].name, a_pub)
	testing.expect_value(t, inner_elems[2].name, a_inner_only)

	outer_refs := class_table_private_refs(&tbl, outer)
	testing.expect_value(t, len(outer_refs), 2)
	testing.expect_value(t, outer_refs[0].name, a_outer_static)
	testing.expect_value(t, outer_refs[1].name, a_outer_after)

	inner_refs := class_table_private_refs(&tbl, inner)
	testing.expect_value(t, len(inner_refs), 1)
	testing.expect_value(t, inner_refs[0].name, a_outer_static)

	// Ancestor private identifier resolution:
	// 1. Inner resolves static private element on Outer.
	rc, re, ok := class_table_resolve_private_ident(&tbl, inner, a_outer_static)
	testing.expect(t, ok)
	testing.expect_value(t, rc, outer)
	testing.expect_value(t, re, e_outer_0)
	testing.expect(t, class_table_elements(&tbl, rc)[re].is_static)

	// 2. Inner resolves interleaved Outer element added after Inner.
	rc, re, ok = class_table_resolve_private_ident(&tbl, inner, a_outer_after)
	testing.expect(t, ok)
	testing.expect_value(t, rc, outer)
	testing.expect_value(t, re, e_outer_2)

	// 3. Inner shadows `#shared` from Outer.
	rc, re, ok = class_table_resolve_private_ident(&tbl, inner, a_shared)
	testing.expect(t, ok)
	testing.expect_value(t, rc, inner)
	testing.expect_value(t, re, e_inner_0)

	// 4. Outer cannot see Inner's private element, nor public elements as private.
	_, _, ok = class_table_resolve_private_ident(&tbl, outer, a_inner_only)
	testing.expect(t, !ok)
	_, _, ok = class_table_resolve_private_ident(&tbl, inner, a_pub)
	testing.expect(t, !ok)
	_, _, ok = class_table_resolve_private_ident(&tbl, inner, a_missing)
	testing.expect(t, !ok)
}

@(test)
test_enum_data_eval_arithmetic_bitwise_strings_and_refs :: proc(t: ^testing.T) {
	sc: Scoping
	testing.expect_value(t, scoping_init(&sc, context.allocator), nil)
	defer scoping_destroy(&sc)

	ed: Enum_Data
	testing.expect_value(t, enum_data_init(&ed, context.allocator), nil)
	defer enum_data_destroy(&ed)

	root := scoping_add_scope(&sc, syntax.SCOPE_ID_NONE, syntax.Node_Id(0), {.Top})
	e1_body_a := scoping_add_scope(&sc, root, syntax.Node_Id(10), {})
	e1_body_b := scoping_add_scope(&sc, root, syntax.Node_Id(20), {})
	e2_body := scoping_add_scope(&sc, root, syntax.Node_Id(30), {})

	e1_atom, _ := scoping_intern(&sc, "Flags")
	e2_atom, _ := scoping_intern(&sc, "Other")
	a_atom, _ := scoping_intern(&sc, "A")
	b_atom, _ := scoping_intern(&sc, "B")
	s_atom, _ := scoping_intern(&sc, "S")

	e1_sym := scoping_add_binding(&sc, root, e1_atom, sp.from_bounds(0, 5), syntax.Node_Id(1), {.Const_Enum})
	e2_sym := scoping_add_binding(&sc, root, e2_atom, sp.from_bounds(6, 11), syntax.Node_Id(2), {.Regular_Enum})
	m_a := scoping_add_binding(&sc, e1_body_a, a_atom, sp.from_bounds(12, 13), syntax.Node_Id(11), {.Enum_Member})
	m_b := scoping_add_binding(&sc, e1_body_b, b_atom, sp.from_bounds(22, 23), syntax.Node_Id(21), {.Enum_Member})
	m_s := scoping_add_binding(&sc, e2_body, s_atom, sp.from_bounds(32, 33), syntax.Node_Id(31), {.Enum_Member})

	enum_data_register_body(&ed, e1_sym, e1_body_a)
	enum_data_register_body(&ed, e1_sym, e1_body_b)
	enum_data_register_body(&ed, e2_sym, e2_body)
	enum_data_mark_const(&ed, e1_sym)

	testing.expect(t, enum_data_is_const(&ed, e1_sym))
	testing.expect(t, !enum_data_is_const(&ed, e2_sym))
	testing.expect_value(t, len(enum_data_body_scopes(&ed, e1_sym)), 2)

	// Auto-increment progression & failure after string.
	v0, ok0 := enum_data_next_auto_value({}, false)
	testing.expect(t, ok0)
	testing.expect_value(t, v0.kind, Enum_Member_Value_Kind.Number)
	testing.expect_value(t, v0.number, 0.0)

	v1, ok1 := enum_data_next_auto_value(v0, true)
	testing.expect(t, ok1)
	testing.expect_value(t, v1.number, 1.0)

	_, ok_after_str := enum_data_next_auto_value(Enum_Member_Value{kind = .String, str_val = "hi"}, true)
	testing.expect(t, !ok_after_str)

	// Seed A = 1, B = 2, Other.S = "tag_".
	enum_data_set_value(&ed, m_a, Enum_Member_Value{kind = .Number, number = 1})
	enum_data_set_value(&ed, m_b, Enum_Member_Value{kind = .Number, number = 2})
	enum_data_set_value(&ed, m_s, Enum_Member_Value{kind = .String, str_val = "tag_"})

	// Stack-allocated AST exprs for constant evaluation tests.
	lit_1 := ast.Numeric_Literal{value = 1}
	lit_2 := ast.Numeric_Literal{value = 2}
	lit_3 := ast.Numeric_Literal{value = 3}
	lit_5 := ast.Numeric_Literal{value = 5}
	lit_31 := ast.Numeric_Literal{value = 31}
	lit_0 := ast.Numeric_Literal{value = 0}
	lit_neg1 := ast.Unary_Expr{op = .Unary_Negation, argument = &lit_1}

	// Unary `~5 == -6`.
	unary_not := ast.Unary_Expr{op = .Bitwise_Not, argument = &lit_5}
	val, ok := evaluate_enum_expr(&ed, &sc, e1_sym, &unary_not, context.allocator)
	testing.expect(t, ok)
	testing.expect_value(t, val.number, -6.0)

	// Bitwise `1 << 31 == -2147483648` (signed i32 via to_int32).
	shl_31 := ast.Binary_Expr{op = .Shift_Left, left = &lit_1, right = &lit_31}
	val, ok = evaluate_enum_expr(&ed, &sc, e1_sym, &shl_31, context.allocator)
	testing.expect(t, ok)
	testing.expect_value(t, val.number, -2147483648.0)

	// Unsigned right shift `-1 >>> 0 == 4294967295` (u32 via to_uint32).
	ushr_0 := ast.Binary_Expr{op = .Shift_Right_Zero_Fill, left = &lit_neg1, right = &lit_0}
	val, ok = evaluate_enum_expr(&ed, &sc, e1_sym, &ushr_0, context.allocator)
	testing.expect(t, ok)
	testing.expect_value(t, val.number, 4294967295.0)

	// Exponentiation `2 ** 3 == 8`, XOR `5 ^ 3 == 6`, remainder `5 % 2 == 1`.
	pow_expr := ast.Binary_Expr{op = .Exponential, left = &lit_2, right = &lit_3}
	val, ok = evaluate_enum_expr(&ed, &sc, e1_sym, &pow_expr, context.allocator)
	testing.expect(t, ok)
	testing.expect_value(t, val.number, 8.0)

	xor_expr := ast.Binary_Expr{op = .Bitwise_Xor, left = &lit_5, right = &lit_3}
	val, ok = evaluate_enum_expr(&ed, &sc, e1_sym, &xor_expr, context.allocator)
	testing.expect(t, ok)
	testing.expect_value(t, val.number, 6.0)

	rem_expr := ast.Binary_Expr{op = .Remainder, left = &lit_5, right = &lit_2}
	val, ok = evaluate_enum_expr(&ed, &sc, e1_sym, &rem_expr, context.allocator)
	testing.expect(t, ok)
	testing.expect_value(t, val.number, 1.0)

	// Globals: Infinity & NaN.
	inf_ref := ast.Ident_Ref{name = "Infinity", reference_id = syntax.REFERENCE_ID_NONE}
	val, ok = evaluate_enum_expr(&ed, &sc, e1_sym, &inf_ref, context.allocator)
	testing.expect(t, ok)
	testing.expect(t, math.is_inf_f64(val.number, 1))

	nan_ref := ast.Ident_Ref{name = "NaN", reference_id = syntax.REFERENCE_ID_NONE}
	val, ok = evaluate_enum_expr(&ed, &sc, e1_sym, &nan_ref, context.allocator)
	testing.expect(t, ok)
	testing.expect(t, math.is_nan_f64(val.number))

	// Sibling member refs across merged body scopes (`A | B == 3`).
	ref_a := ast.Ident_Ref{name = "A", reference_id = syntax.REFERENCE_ID_NONE}
	ref_b := ast.Ident_Ref{name = "B", reference_id = syntax.REFERENCE_ID_NONE}
	or_ab := ast.Binary_Expr{op = .Bitwise_Or, left = &ref_a, right = &ref_b}
	val, ok = evaluate_enum_expr(&ed, &sc, e1_sym, &or_ab, context.allocator)
	testing.expect(t, ok)
	testing.expect_value(t, val.number, 3.0)

	// Cross-enum static member access `Flags.B` and computed access `Other["S"]`.
	flags_ref := ast.Ident_Ref{name = "Flags", reference_id = syntax.REFERENCE_ID_NONE}
	prop_b := ast.Ident_Name{name = "B"}
	static_flags_b := ast.Static_Member_Expr{object = &flags_ref, property = &prop_b}
	val, ok = evaluate_enum_expr(&ed, &sc, e2_sym, &static_flags_b, context.allocator)
	testing.expect(t, ok)
	testing.expect_value(t, val.number, 2.0)

	other_ref := ast.Ident_Ref{name = "Other", reference_id = syntax.REFERENCE_ID_NONE}
	key_s := ast.String_Literal{value = str.JS_String("S")}
	computed_other_s := ast.Computed_Member_Expr{object = &other_ref, expression = &key_s}

	// Chained string + number concatenation: `(Other["S"] + 1) + 2` -> `"tag_12"` (zero leaked intermediates!).
	concat_1 := ast.Binary_Expr{op = .Addition, left = &computed_other_s, right = &lit_1}
	concat_2 := ast.Binary_Expr{op = .Addition, left = &concat_1, right = &lit_2}
	val, ok = evaluate_enum_expr(&ed, &sc, e1_sym, &concat_2, context.allocator)
	testing.expect(t, ok)
	testing.expect_value(t, val.kind, Enum_Member_Value_Kind.String)
	testing.expect_value(t, val.str_val, "tag_12")

	// No-substitution template literal & template with substitution.
	q_only := ast.Template_Element{cooked = str.JS_String("plain"), flags = {.Tail}}
	quasis_only := [1]^ast.Template_Element{&q_only}
	tpl_plain := ast.Template_Literal{quasis = quasis_only[:]}
	val, ok = evaluate_enum_expr(&ed, &sc, e1_sym, &tpl_plain, context.allocator)
	testing.expect(t, ok)
	testing.expect_value(t, val.str_val, "plain")

	q_head := ast.Template_Element{cooked = str.JS_String("v")}
	q_tail := ast.Template_Element{cooked = str.JS_String("!"), flags = {.Tail}}
	quasis_sub := [2]^ast.Template_Element{&q_head, &q_tail}
	exprs_sub := [1]ast.Expr{&or_ab}
	tpl_sub := ast.Template_Literal{quasis = quasis_sub[:], expressions = exprs_sub[:]}
	val, ok = evaluate_enum_expr(&ed, &sc, e1_sym, &tpl_sub, context.allocator)
	testing.expect(t, ok)
	testing.expect_value(t, val.str_val, "v3!")

	// Edge cases: unary on string fails, 1 ** Infinity is NaN, -0.0 / NaN / Infinity / 1e-7 string concat.
	str_three := ast.String_Literal{value = str.JS_String("3")}
	unary_on_str := ast.Unary_Expr{op = .Unary_Negation, argument = &str_three}
	_, ok_ustr := evaluate_enum_expr(&ed, &sc, e1_sym, &unary_on_str, context.allocator)
	testing.expect(t, !ok_ustr)

	one_pow_inf := ast.Binary_Expr{op = .Exponential, left = &lit_1, right = &inf_ref}
	val, ok = evaluate_enum_expr(&ed, &sc, e1_sym, &one_pow_inf, context.allocator)
	testing.expect(t, ok)
	testing.expect(t, math.is_nan_f64(val.number))

	neg_zero := ast.Unary_Expr{op = .Unary_Negation, argument = &lit_0}
	str_x := ast.String_Literal{value = str.JS_String("x")}
	nz_concat := ast.Binary_Expr{op = .Addition, left = &neg_zero, right = &str_x}
	val, ok = evaluate_enum_expr(&ed, &sc, e1_sym, &nz_concat, context.allocator)
	testing.expect(t, ok)
	testing.expect_value(t, val.str_val, "0x")

	lit_small := ast.Numeric_Literal{value = 1e-7}
	str_empty := ast.String_Literal{value = str.JS_String("")}
	small_concat := ast.Binary_Expr{op = .Addition, left = &lit_small, right = &str_empty}
	val, ok = evaluate_enum_expr(&ed, &sc, e1_sym, &small_concat, context.allocator)
	testing.expect(t, ok)
	testing.expect_value(t, val.str_val, "1e-7")

	nan_concat := ast.Binary_Expr{op = .Addition, left = &nan_ref, right = &str_empty}
	val, ok = evaluate_enum_expr(&ed, &sc, e1_sym, &nan_concat, context.allocator)
	testing.expect(t, ok)
	testing.expect_value(t, val.str_val, "NaN")

	inf_concat := ast.Binary_Expr{op = .Addition, left = &inf_ref, right = &str_empty}
	val, ok = evaluate_enum_expr(&ed, &sc, e1_sym, &inf_concat, context.allocator)
	testing.expect(t, ok)
	testing.expect_value(t, val.str_val, "Infinity")
}

@(test)
test_enum_members_declaration_evaluation :: proc(t: ^testing.T) {
	sc: Scoping
	testing.expect_value(t, scoping_init(&sc, context.allocator), nil)
	defer scoping_destroy(&sc)

	ed: Enum_Data
	testing.expect_value(t, enum_data_init(&ed, context.allocator), nil)
	defer enum_data_destroy(&ed)

	root := scoping_add_scope(&sc, syntax.SCOPE_ID_NONE, syntax.Node_Id(0), {.Top})
	body_scope := scoping_add_scope(&sc, root, syntax.Node_Id(1), {})

	e_atom, _ := scoping_intern(&sc, "Color")
	r_atom, _ := scoping_intern(&sc, "Red")
	g_atom, _ := scoping_intern(&sc, "Green")
	b_atom, _ := scoping_intern(&sc, "Blue")
	s_atom, _ := scoping_intern(&sc, "Label")
	u_atom, _ := scoping_intern(&sc, "AfterStr")

	e_sym := scoping_add_binding(&sc, root, e_atom, sp.from_bounds(0, 5), syntax.Node_Id(10), {.Const_Enum})
	r_sym := scoping_add_binding(&sc, body_scope, r_atom, sp.from_bounds(6, 9), syntax.Node_Id(11), {.Enum_Member})
	g_sym := scoping_add_binding(&sc, body_scope, g_atom, sp.from_bounds(10, 15), syntax.Node_Id(12), {.Enum_Member})
	b_sym := scoping_add_binding(&sc, body_scope, b_atom, sp.from_bounds(16, 20), syntax.Node_Id(13), {.Enum_Member})
	s_sym := scoping_add_binding(&sc, body_scope, s_atom, sp.from_bounds(21, 26), syntax.Node_Id(14), {.Enum_Member})
	u_sym := scoping_add_binding(&sc, body_scope, u_atom, sp.from_bounds(27, 35), syntax.Node_Id(15), {.Enum_Member})

	n_red := ast.Ident_Name{name = "Red"}
	n_green := ast.Ident_Name{name = "Green"}
	n_blue := ast.Ident_Name{name = "Blue"}
	n_label := ast.Ident_Name{name = "Label"}
	n_after := ast.Ident_Name{name = "AfterStr"}

	init_10 := ast.Numeric_Literal{value = 10}
	init_str := ast.String_Literal{value = str.JS_String("rgb")}

	m0 := ast.Ts_Enum_Member{name = &n_red}
	m1 := ast.Ts_Enum_Member{name = &n_green, initializer = &init_10}
	m2 := ast.Ts_Enum_Member{name = &n_blue}
	m3 := ast.Ts_Enum_Member{name = &n_label, initializer = &init_str}
	m4 := ast.Ts_Enum_Member{name = &n_after}
	members := [5]^ast.Ts_Enum_Member{&m0, &m1, &m2, &m3, &m4}

	body := ast.Ts_Enum_Body{scope_id = body_scope, members = members[:]}
	enum_ident := ast.Binding_Ident{name = "Color", symbol_id = e_sym}
	decl := ast.Ts_Enum_Declaration{name = &enum_ident, body = &body, is_const = true}

	// Ambient `const enum` still auto-increments numeric members and stops after strings.
	evaluate_enum_members(&ed, &sc, &decl, true, context.allocator)

	testing.expect(t, enum_data_is_const(&ed, e_sym))

	vr, okr := enum_data_get_value(&ed, r_sym)
	testing.expect(t, okr)
	testing.expect_value(t, vr.number, 0.0)

	vg, okg := enum_data_get_value(&ed, g_sym)
	testing.expect(t, okg)
	testing.expect_value(t, vg.number, 10.0)

	vb, okb := enum_data_get_value(&ed, b_sym)
	testing.expect(t, okb)
	testing.expect_value(t, vb.number, 11.0)

	vs, oks := enum_data_get_value(&ed, s_sym)
	testing.expect(t, oks)
	testing.expect_value(t, vs.str_val, "rgb")

	_, oku := enum_data_get_value(&ed, u_sym)
	testing.expect(t, !oku)
}

@(test)
test_label_builder_duplicates_boundaries_and_unused :: proc(t: ^testing.T) {
	sc: Scoping
	testing.expect_value(t, scoping_init(&sc, context.allocator), nil)
	defer scoping_destroy(&sc)

	lb: Label_Builder
	testing.expect_value(t, label_builder_init(&lb, context.allocator), nil)
	defer label_builder_destroy(&lb)

	a_outer, _ := scoping_intern(&sc, "outer")
	a_inner, _ := scoping_intern(&sc, "inner")
	a_missing, _ := scoping_intern(&sc, "missing")

	// Enter outer label.
	id0, dup_span, is_dup := label_enter(&lb, a_outer, sp.from_bounds(0, 5), syntax.Node_Id(10), true)
	testing.expect_value(t, id0, syntax.Label_Id(0))
	testing.expect(t, !is_dup)
	testing.expect_value(t, dup_span, sp.SPAN_NONE)

	// Duplicate label within same function must be detected with original span.
	id1, dup_span1, is_dup1 := label_enter(&lb, a_outer, sp.from_bounds(10, 15), syntax.Node_Id(11), false)
	testing.expect_value(t, id1, syntax.Label_Id(1))
	testing.expect(t, is_dup1)
	testing.expect_value(t, dup_span1, sp.from_bounds(0, 5))
	label_leave(&lb) // Node 11 unused!

	// Enter inner label, reference it -> used.
	id2, _, is_dup2 := label_enter(&lb, a_inner, sp.from_bounds(20, 25), syntax.Node_Id(12), true)
	testing.expect_value(t, id2, syntax.Label_Id(2))
	testing.expect(t, !is_dup2)

	entry, found_in_fn, crossed := label_reference(&lb, a_inner)
	testing.expect(t, found_in_fn)
	testing.expect(t, !crossed)
	testing.expect_value(t, entry.label_id, id2)
	testing.expect(t, entry.is_iteration)
	testing.expect(t, entry.used)

	// Push function / static-block jump boundary.
	label_push_boundary(&lb)

	// Referencing outer label across boundary must report crossed_fn_boundary and NOT mark it used!
	crossed_entry, found_fn2, crossed2 := label_reference(&lb, a_outer)
	testing.expect(t, !found_fn2)
	testing.expect(t, crossed2)
	testing.expect_value(t, crossed_entry.label_id, id0)

	// Reusing `outer` label name inside nested function is legal (not a duplicate).
	id3, _, is_dup3 := label_enter(&lb, a_outer, sp.from_bounds(40, 45), syntax.Node_Id(20), false)
	testing.expect_value(t, id3, syntax.Label_Id(3))
	testing.expect(t, !is_dup3)

	// Missing label returns (false, false).
	_, found_miss, crossed_miss := label_reference(&lb, a_missing)
	testing.expect(t, !found_miss)
	testing.expect(t, !crossed_miss)

	// Reference inner-function `outer` -> marks id3 used, not id0.
	fn_entry, found_fn3, crossed3 := label_reference(&lb, a_outer)
	testing.expect(t, found_fn3)
	testing.expect(t, !crossed3)
	testing.expect_value(t, fn_entry.label_id, id3)

	label_leave(&lb) // id3 used
	label_pop_boundary(&lb)
	label_leave(&lb) // id2 used
	label_leave(&lb) // id0 unused (outer was only referenced across fn boundary!)

	testing.expect_value(t, len(lb.stack), 0)
	testing.expect_value(t, len(lb.jump_boundaries), 0)
	testing.expect_value(t, len(lb.unused_label_nodes), 2)
	testing.expect_value(t, lb.unused_label_nodes[0], syntax.Node_Id(11))
	testing.expect_value(t, lb.unused_label_nodes[1], syntax.Node_Id(10))
}

@(test)
test_all_structures_on_mimir_arena :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), nil)
	defer arena.destroy(&a)

	alloc := arena.allocator(&a)

	// Run two full build + arena.reset cycles to exercise ASan poisoning and reuse.
	for cycle in 0 ..< 2 {
		sc: Scoping
		testing.expect_value(t, scoping_init(&sc, alloc), nil)

		ct: Class_Table
		testing.expect_value(t, class_table_init(&ct, alloc), nil)

		ed: Enum_Data
		testing.expect_value(t, enum_data_init(&ed, alloc), nil)

		lb: Label_Builder
		testing.expect_value(t, label_builder_init(&lb, alloc), nil)

		root := scoping_add_scope(&sc, syntax.SCOPE_ID_NONE, syntax.Node_Id(0), {.Top, .Strict_Mode})
		child := scoping_add_scope(&sc, root, syntax.Node_Id(1), {})
		testing.expect(t, scoping_scope_is_strict(&sc, child))

		x_atom, _ := scoping_intern(&sc, "x")
		p_atom, _ := scoping_intern(&sc, "secret")
		l_atom, _ := scoping_intern(&sc, "loop")

		sym := scoping_add_binding(&sc, root, x_atom, sp.from_bounds(0, 1), syntax.Node_Id(2), {.Interface})
		scoping_add_redeclaration(&sc, sym, sp.from_bounds(5, 6), syntax.Node_Id(3), {.Class})
		ref := scoping_add_reference(&sc, syntax.Node_Id(4), child, {.Read, .Type})
		scoping_resolve_reference(&sc, ref, sym)
		scoping_finalize_resolved_refs(&sc)
		testing.expect_value(t, len(scoping_symbol_resolved_references(&sc, sym)), 1)

		cls := class_table_enter_class(&ct, syntax.Node_Id(5))
		elem := class_table_add_element(
			&ct,
			cls,
			Class_Element_Record{name = p_atom, span = sp.from_bounds(10, 17), flags = {.Property}, is_private = true},
		)
		rc, re, ok := class_table_resolve_private_ident(&ct, cls, p_atom)
		testing.expect(t, ok)
		testing.expect_value(t, rc, cls)
		testing.expect_value(t, re, elem)
		class_table_leave_class(&ct)

		s_lit := ast.String_Literal{value = str.JS_String("n_")}
		n_lit := ast.Numeric_Literal{value = f64(cycle + 7)}
		bin := ast.Binary_Expr{op = .Addition, left = &s_lit, right = &n_lit}
		eval_val, eval_ok := evaluate_enum_expr(&ed, &sc, syntax.SYMBOL_ID_NONE, &bin, alloc)
		testing.expect(t, eval_ok)
		testing.expect_value(t, eval_val.str_val, "n_7" if cycle == 0 else "n_8")

		_, _, is_dup := label_enter(&lb, l_atom, sp.from_bounds(20, 24), syntax.Node_Id(6), true)
		testing.expect(t, !is_dup)
		label_leave(&lb)
		testing.expect_value(t, len(lb.unused_label_nodes), 1)

		// Destroy calls on arena-backed containers must be safe no-ops, followed by arena.reset.
		label_builder_destroy(&lb)
		enum_data_destroy(&ed)
		class_table_destroy(&ct)
		scoping_destroy(&sc)
		arena.reset(&a)
	}
}
