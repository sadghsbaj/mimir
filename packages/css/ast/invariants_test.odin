package css_ast

import "base:runtime"
import "core:mem"
import "core:reflect"
import "core:testing"
import sp "mimir:span"
import css_syntax "mimir_css:syntax"

// =============================================================================
// 1. Primary Union Layout & Subset Closure (`core:reflect`)
// =============================================================================

@(test)
test_primary_union_layout_and_subset_closure :: proc(t: ^testing.T) {
	primary_unions := [?]typeid{
		Css_Node,
		Block_Item,
		Sub_Selector,
		Supports_Condition,
		Container_Condition,
	}
	testing.expect_value(t, len(primary_unions), 5)

	root_ti := runtime.type_info_base(type_info_of(Css_Node))
	root_u, root_ok := root_ti.variant.(^runtime.Type_Info_Union)
	testing.expect(t, root_ok, "Css_Node must be a union")
	testing.expect_value(t, len(root_u.variants), int(CSS_NODE_KIND_ACTIVE_MAX))

	root_variants := make(map[typeid]bool, len(root_u.variants), context.allocator)
	defer delete(root_variants)
	for v in root_u.variants {
		root_variants[v.id] = true
	}

	for tid in primary_unions {
		ti := type_info_of(tid)
		base := runtime.type_info_base(ti)
		u, is_union := base.variant.(^runtime.Type_Info_Union)
		testing.expectf(t, is_union, "Primary type %v must be a union", tid)
		if !is_union {
			continue
		}

		testing.expectf(t, ti.size == 16, "Primary union %v size=%d, want 16", tid, ti.size)
		testing.expectf(t, ti.align == 8, "Primary union %v align=%d, want 8", tid, ti.align)
		testing.expectf(t, !u.no_nil, "Primary union %v must allow nil", tid)
		testing.expectf(t, !u.shared_nil, "Primary union %v must not use #shared_nil", tid)
		testing.expectf(t, u.tag_offset == 8, "Primary union %v tag_offset=%d, want 8", tid, u.tag_offset)
		testing.expectf(
			t,
			u.tag_type.size == size_of(uintptr),
			"Primary union %v tag_type=%v (size=%d), want pointer-width tag",
			tid,
			u.tag_type.id,
			u.tag_type.size,
		)

		for v in u.variants {
			ptr, is_ptr := runtime.type_info_base(v).variant.(^runtime.Type_Info_Pointer)
			testing.expectf(t, is_ptr, "Primary union %v variant %v must be ^Struct", tid, v.id)
			if is_ptr {
				_, is_struct := runtime.type_info_base(ptr.elem).variant.(^runtime.Type_Info_Struct)
				testing.expectf(
					t,
					is_struct,
					"Primary union %v variant %v must point to struct",
					tid,
					v.id,
				)
			}
			testing.expectf(
				t,
				v.id in root_variants,
				"Primary union %v variant %v must be a member of Css_Node",
				tid,
				v.id,
			)
		}
	}
}

// =============================================================================
// 2. Concrete AST Node Header & Size Budget Invariants (`core:reflect`)
// =============================================================================

@(test)
test_all_css_node_headers :: proc(t: ^testing.T) {
	root_u := runtime.type_info_base(type_info_of(Css_Node)).variant.(^runtime.Type_Info_Union)
	testing.expect_value(t, len(root_u.variants), int(CSS_NODE_KIND_ACTIVE_MAX))

	for v in root_u.variants {
		ptr := runtime.type_info_base(v).variant.(^runtime.Type_Info_Pointer)
		elem_ti := ptr.elem
		elem_base := runtime.type_info_base(elem_ti)
		st, is_struct := elem_base.variant.(^runtime.Type_Info_Struct)
		testing.expectf(t, is_struct, "Variant %v must point to a struct", v.id)
		if !is_struct {
			continue
		}

		testing.expectf(
			t,
			!(.packed in st.flags),
			"CSS AST struct %v must not be #packed",
			elem_ti.id,
		)
		testing.expectf(
			t,
			st.field_count >= 2,
			"CSS AST struct %v must have at least span & id header fields",
			elem_ti.id,
		)
		if st.field_count < 2 {
			continue
		}

		testing.expectf(
			t,
			st.names[0] == "span" && st.types[0].id == sp.Span && st.offsets[0] == 0,
			"CSS AST struct %v field 0 must be span: sp.Span @ +0 (got %s: %v @ +%d)",
			elem_ti.id,
			st.names[0],
			st.types[0].id,
			st.offsets[0],
		)
		testing.expectf(
			t,
			st.names[1] == "id" && st.types[1].id == css_syntax.Node_Id && st.offsets[1] == 8,
			"CSS AST struct %v field 1 must be id: css_syntax.Node_Id @ +8 (got %s: %v @ +%d)",
			elem_ti.id,
			st.names[1],
			st.types[1].id,
			st.offsets[1],
		)
		testing.expectf(
			t,
			elem_ti.align == 8,
			"CSS AST struct %v align=%d, want 8",
			elem_ti.id,
			elem_ti.align,
		)
		testing.expectf(
			t,
			elem_ti.size <= 160,
			"CSS AST struct %v size=%d exceeds 160B budget",
			elem_ti.id,
			elem_ti.size,
		)
	}
}

// =============================================================================
// 3. Zero Dynamic Containers in Reachable AST Type Graph (`core:reflect`)
// =============================================================================

@(private = "file")
_check_no_dynamic_containers :: proc(
	t: ^testing.T,
	ti: ^runtime.Type_Info,
	visited: ^map[typeid]bool,
) {
	if ti == nil || ti.id in visited {
		return
	}
	visited[ti.id] = true

	switch v in ti.variant {
	case ^runtime.Type_Info_Named:
		_check_no_dynamic_containers(t, v.base, visited)
	case ^runtime.Type_Info_Pointer:
		_check_no_dynamic_containers(t, v.elem, visited)
	case ^runtime.Type_Info_Multi_Pointer:
		_check_no_dynamic_containers(t, v.elem, visited)
	case ^runtime.Type_Info_Slice:
		_check_no_dynamic_containers(t, v.elem, visited)
	case ^runtime.Type_Info_Dynamic_Array:
		testing.expectf(t, false, "Forbidden [dynamic]T container in CSS AST type graph: %v", ti.id)
	case ^runtime.Type_Info_Fixed_Capacity_Dynamic_Array:
		testing.expectf(t, false, "Forbidden [dynamic; N]T container in CSS AST type graph: %v", ti.id)
	case ^runtime.Type_Info_Map:
		testing.expectf(t, false, "Forbidden map[K]V container in CSS AST type graph: %v", ti.id)
	case ^runtime.Type_Info_Soa_Pointer:
		testing.expectf(t, false, "Forbidden #soa pointer in CSS AST type graph: %v", ti.id)
	case ^runtime.Type_Info_Array:
		testing.expectf(
			t,
			v.count <= 8,
			"Oversized inline array %v (count=%d > 8) in CSS AST type graph",
			ti.id,
			v.count,
		)
		_check_no_dynamic_containers(t, v.elem, visited)
	case ^runtime.Type_Info_Enumerated_Array:
		testing.expectf(
			t,
			v.count <= 8,
			"Oversized enumerated array %v (count=%d > 8) in CSS AST type graph",
			ti.id,
			v.count,
		)
		_check_no_dynamic_containers(t, v.elem, visited)
	case ^runtime.Type_Info_Struct:
		testing.expectf(
			t,
			v.soa_kind != .Dynamic && v.soa_kind != .Fixed_Capacity_Dynamic,
			"Forbidden #soa[dynamic] container in CSS AST type graph: %v",
			ti.id,
		)
		for i in 0 ..< int(v.field_count) {
			_check_no_dynamic_containers(t, v.types[i], visited)
		}
	case ^runtime.Type_Info_Union:
		for variant_ti in v.variants {
			_check_no_dynamic_containers(t, variant_ti, visited)
		}
	case ^runtime.Type_Info_Bit_Set:
		_check_no_dynamic_containers(t, v.elem, visited)
		_check_no_dynamic_containers(t, v.underlying, visited)
	case ^runtime.Type_Info_Integer,
	     ^runtime.Type_Info_Rune,
	     ^runtime.Type_Info_Float,
	     ^runtime.Type_Info_Complex,
	     ^runtime.Type_Info_Quaternion,
	     ^runtime.Type_Info_String,
	     ^runtime.Type_Info_Boolean,
	     ^runtime.Type_Info_Any,
	     ^runtime.Type_Info_Type_Id,
	     ^runtime.Type_Info_Procedure,
	     ^runtime.Type_Info_Enum,
	     ^runtime.Type_Info_Simd_Vector,
	     ^runtime.Type_Info_Matrix,
	     ^runtime.Type_Info_Bit_Field,
	     ^runtime.Type_Info_Parameters:
	}
}

@(test)
test_zero_dynamic_containers_in_ast_graph :: proc(t: ^testing.T) {
	visited := make(map[typeid]bool, 128, context.allocator)
	defer delete(visited)

	_check_no_dynamic_containers(t, type_info_of(Stylesheet), &visited)
	_check_no_dynamic_containers(t, type_info_of(Css_Node), &visited)
	testing.expect(
		t,
		len(visited) >= int(CSS_NODE_KIND_ACTIVE_MAX),
		"DFS must traverse all concrete CSS AST structs",
	)
}

// =============================================================================
// 4. Css_Node_Kind Bijection & Reserved Range (`core:reflect`)
// =============================================================================

@(test)
test_css_node_kind_bijection_and_reserved_range :: proc(t: ^testing.T) {
	fields := reflect.enum_fields_zipped(Css_Node_Kind)
	testing.expect_value(t, len(fields), int(CSS_NODE_KIND_ACTIVE_MAX) + 1)

	root_u := runtime.type_info_base(type_info_of(Css_Node)).variant.(^runtime.Type_Info_Union)
	testing.expect_value(t, len(root_u.variants), int(CSS_NODE_KIND_ACTIVE_MAX))

	seen: [128]bool
	active_count := 0

	for f in fields {
		val := int(f.value)
		testing.expectf(t, val >= 0 && val <= 127, "Css_Node_Kind %s out of 128-bit set range: %d", f.name, val)
		testing.expectf(t, !seen[val], "Duplicate Css_Node_Kind value %d for %s", val, f.name)
		seen[val] = true

		if f.name == "Invalid" {
			testing.expect_value(t, val, 0)
			continue
		}

		testing.expectf(
			t,
			val >= int(CSS_NODE_KIND_ACTIVE_MIN) && val <= int(CSS_NODE_KIND_ACTIVE_MAX),
			"Active Css_Node_Kind %s=%d falls outside active range",
			f.name,
			val,
		)
		active_count += 1

		variant_ptr := runtime.type_info_base(root_u.variants[val - 1]).variant.(^runtime.Type_Info_Pointer)
		named, is_named := variant_ptr.elem.variant.(^runtime.Type_Info_Named)
		testing.expectf(t, is_named, "Css_Node variant %d must be named struct", val - 1)
		if is_named {
			testing.expectf(
				t,
				named.name == f.name,
				"Bijection mismatch at tag %d: Css_Node_Kind=%s vs Css_Node=^%s",
				val,
				f.name,
				named.name,
			)
		}
	}

	testing.expect_value(t, active_count, int(CSS_NODE_KIND_ACTIVE_MAX))

	for r in int(CSS_NODE_KIND_RESERVED_MIN) ..= int(CSS_NODE_KIND_RESERVED_MAX) {
		testing.expectf(t, !seen[r], "Reserved Css_Node_Kind slot %d must remain unused", r)
	}
}

// =============================================================================
// 5. Differential Raw_Ptr_Union vs Exhaustive Switch Verification (All Variants)
// =============================================================================

@(private = "file")
_verify_css_node_variant :: proc(t: ^testing.T, n: Css_Node, expected_span: sp.Span, expected_id: css_syntax.Node_Id, expected_kind: Css_Node_Kind) {
	hdr_safe := _node_header_safe(n)
	kind_safe := _node_kind_safe(n)

	testing.expect(t, hdr_safe != nil, "safe header must be non-nil for live variant")
	testing.expect_value(t, node_rawptr(n), rawptr(hdr_safe))
	testing.expect_value(t, node_span(n), expected_span)
	testing.expect_value(t, node_id(n), expected_id)
	testing.expect_value(t, node_kind(n), expected_kind)
	testing.expect_value(t, node_kind(n), kind_safe)
	if hdr_safe != nil {
		testing.expect_value(t, node_span(n), hdr_safe.span)
		testing.expect_value(t, node_id(n), hdr_safe.id)
	}
}

@(test)
test_raw_ptr_union_matches_safe_switch_all_variants :: proc(t: ^testing.T) {
	// Instantiate one concrete node of EVERY SINGLE variant in Css_Node (64/64) and verify
	// Raw_Ptr_Union extraction equals safe switch extraction across Css_Node, Block_Item,
	// Sub_Selector, Supports_Condition, and Container_Condition.
	n01 := Stylesheet{span = sp.from_bounds(1, 2), id = css_syntax.Node_Id(1)}
	n02 := Style_Rule{span = sp.from_bounds(2, 3), id = css_syntax.Node_Id(2)}
	n03 := Nested_Declarations{span = sp.from_bounds(3, 4), id = css_syntax.Node_Id(3)}
	n04 := Declaration{span = sp.from_bounds(4, 5), id = css_syntax.Node_Id(4)}
	n05 := Empty_Stmt{span = sp.from_bounds(5, 6), id = css_syntax.Node_Id(5)}
	n06 := Bogus_Rule{span = sp.from_bounds(6, 7), id = css_syntax.Node_Id(6)}
	n07 := Bogus_Decl{span = sp.from_bounds(7, 8), id = css_syntax.Node_Id(7)}
	n08 := Bogus_Selector{span = sp.from_bounds(8, 9), id = css_syntax.Node_Id(8)}
	n09 := Bogus_Sub_Selector{span = sp.from_bounds(9, 10), id = css_syntax.Node_Id(9)}
	n10 := Bogus_At_Rule{span = sp.from_bounds(10, 11), id = css_syntax.Node_Id(10)}
	n11 := Function_Value{span = sp.from_bounds(11, 12), id = css_syntax.Node_Id(11)}
	n12 := Simple_Block_Value{span = sp.from_bounds(12, 13), id = css_syntax.Node_Id(12)}
	n13 := If_Function_Value{span = sp.from_bounds(13, 14), id = css_syntax.Node_Id(13)}
	n14 := Attr_Function_Value{span = sp.from_bounds(14, 15), id = css_syntax.Node_Id(14)}
	n15 := Complex_Selector{span = sp.from_bounds(15, 16), id = css_syntax.Node_Id(15)}
	n16 := Compound_Selector{span = sp.from_bounds(16, 17), id = css_syntax.Node_Id(16)}
	n17 := Type_Selector{span = sp.from_bounds(17, 18), id = css_syntax.Node_Id(17)}
	n18 := Id_Selector{span = sp.from_bounds(18, 19), id = css_syntax.Node_Id(18)}
	n19 := Class_Selector{span = sp.from_bounds(19, 20), id = css_syntax.Node_Id(19)}
	n20 := Nesting_Selector{span = sp.from_bounds(20, 21), id = css_syntax.Node_Id(20)}
	n21 := Attr_Selector{span = sp.from_bounds(21, 22), id = css_syntax.Node_Id(21)}
	n22 := Nth_Selector{span = sp.from_bounds(22, 23), id = css_syntax.Node_Id(22)}
	n23 := Pseudo_Class_Selector{span = sp.from_bounds(23, 24), id = css_syntax.Node_Id(23)}
	n24 := Pseudo_Element_Selector{span = sp.from_bounds(24, 25), id = css_syntax.Node_Id(24)}
	n25 := Media_Rule{span = sp.from_bounds(25, 26), id = css_syntax.Node_Id(25)}
	n26 := Supports_Rule{span = sp.from_bounds(26, 27), id = css_syntax.Node_Id(26)}
	n27 := Container_Rule{span = sp.from_bounds(27, 28), id = css_syntax.Node_Id(27)}
	n28 := Scope_Rule{span = sp.from_bounds(28, 29), id = css_syntax.Node_Id(28)}
	n29 := Starting_Style_Rule{span = sp.from_bounds(29, 30), id = css_syntax.Node_Id(29)}
	n30 := Layer_Block_Rule{span = sp.from_bounds(30, 31), id = css_syntax.Node_Id(30)}
	n31 := Document_Rule{span = sp.from_bounds(31, 32), id = css_syntax.Node_Id(31)}
	n32 := Layer_Statement_Rule{span = sp.from_bounds(32, 33), id = css_syntax.Node_Id(32)}
	n33 := Import_Rule{span = sp.from_bounds(33, 34), id = css_syntax.Node_Id(33)}
	n34 := Namespace_Rule{span = sp.from_bounds(34, 35), id = css_syntax.Node_Id(34)}
	n35 := Charset_Rule{span = sp.from_bounds(35, 36), id = css_syntax.Node_Id(35)}
	n36 := Custom_Media_Rule{span = sp.from_bounds(36, 37), id = css_syntax.Node_Id(36)}
	n37 := Keyframes_Rule{span = sp.from_bounds(37, 38), id = css_syntax.Node_Id(37)}
	n38 := Keyframe_Block{span = sp.from_bounds(38, 39), id = css_syntax.Node_Id(38)}
	n39 := Property_Rule{span = sp.from_bounds(39, 40), id = css_syntax.Node_Id(39)}
	n40 := Position_Try_Rule{span = sp.from_bounds(40, 41), id = css_syntax.Node_Id(40)}
	n41 := View_Transition_Rule{span = sp.from_bounds(41, 42), id = css_syntax.Node_Id(41)}
	n42 := Font_Face_Rule{span = sp.from_bounds(42, 43), id = css_syntax.Node_Id(42)}
	n43 := Counter_Style_Rule{span = sp.from_bounds(43, 44), id = css_syntax.Node_Id(43)}
	n44 := Color_Profile_Rule{span = sp.from_bounds(44, 45), id = css_syntax.Node_Id(44)}
	n45 := Font_Palette_Values_Rule{span = sp.from_bounds(45, 46), id = css_syntax.Node_Id(45)}
	n46 := Font_Feature_Values_Rule{span = sp.from_bounds(46, 47), id = css_syntax.Node_Id(46)}
	n47 := Font_Feature_Block_Rule{span = sp.from_bounds(47, 48), id = css_syntax.Node_Id(47)}
	n48 := Page_Rule{span = sp.from_bounds(48, 49), id = css_syntax.Node_Id(48)}
	n49 := Page_Margin_Rule{span = sp.from_bounds(49, 50), id = css_syntax.Node_Id(49)}
	n50 := Viewport_Rule{span = sp.from_bounds(50, 51), id = css_syntax.Node_Id(50)}
	n51 := Function_Rule{span = sp.from_bounds(51, 52), id = css_syntax.Node_Id(51)}
	n52 := Css_Module_Value_Rule{span = sp.from_bounds(52, 53), id = css_syntax.Node_Id(52)}
	n53 := Tailwind_At_Rule{span = sp.from_bounds(53, 54), id = css_syntax.Node_Id(53)}
	n54 := Unknown_At_Rule{span = sp.from_bounds(54, 55), id = css_syntax.Node_Id(54)}
	n55 := Supports_Not{span = sp.from_bounds(55, 56), id = css_syntax.Node_Id(55)}
	n56 := Supports_Binary{span = sp.from_bounds(56, 57), id = css_syntax.Node_Id(56)}
	n57 := Supports_Decl{span = sp.from_bounds(57, 58), id = css_syntax.Node_Id(57)}
	n58 := Supports_Feature_Test{span = sp.from_bounds(58, 59), id = css_syntax.Node_Id(58)}
	n59 := Container_Not{span = sp.from_bounds(59, 60), id = css_syntax.Node_Id(59)}
	n60 := Container_Binary{span = sp.from_bounds(60, 61), id = css_syntax.Node_Id(60)}
	n61 := Container_Size_Query{span = sp.from_bounds(61, 62), id = css_syntax.Node_Id(61)}
	n62 := Container_Style_Query{span = sp.from_bounds(62, 63), id = css_syntax.Node_Id(62)}
	n63 := Container_Scroll_State_Query{span = sp.from_bounds(63, 64), id = css_syntax.Node_Id(63)}
	n64 := Container_Anchored_Query{span = sp.from_bounds(64, 65), id = css_syntax.Node_Id(64)}

	all_nodes := [?]Css_Node{
		&n01, &n02, &n03, &n04, &n05, &n06, &n07, &n08, &n09, &n10,
		&n11, &n12, &n13, &n14, &n15, &n16, &n17, &n18, &n19, &n20,
		&n21, &n22, &n23, &n24, &n25, &n26, &n27, &n28, &n29, &n30,
		&n31, &n32, &n33, &n34, &n35, &n36, &n37, &n38, &n39, &n40,
		&n41, &n42, &n43, &n44, &n45, &n46, &n47, &n48, &n49, &n50,
		&n51, &n52, &n53, &n54, &n55, &n56, &n57, &n58, &n59, &n60,
		&n61, &n62, &n63, &n64,
	}
	testing.expect_value(t, len(all_nodes), int(CSS_NODE_KIND_ACTIVE_MAX))

	for i in 0 ..< len(all_nodes) {
		k := u32(i + 1)
		_verify_css_node_variant(
			t,
			all_nodes[i],
			sp.from_bounds(k, k + 1),
			css_syntax.Node_Id(k),
			Css_Node_Kind(k),
		)
	}

	// Verify all 36 Block_Item variants match block_item_to_node safe extraction.
	block_items := [?]Block_Item{
		&n04, &n03, &n02, &n25, &n26, &n27, &n28, &n29, &n30, &n31,
		&n32, &n33, &n34, &n35, &n36, &n37, &n39, &n40, &n41, &n42,
		&n43, &n44, &n45, &n46, &n47, &n48, &n49, &n50, &n51, &n52,
		&n53, &n54, &n05, &n06, &n07, &n10,
	}
	bi_u := runtime.type_info_base(type_info_of(Block_Item)).variant.(^runtime.Type_Info_Union)
	testing.expect_value(t, len(block_items), len(bi_u.variants))
	for item in block_items {
		up := block_item_to_node(item)
		hdr_safe := _node_header_safe(up)
		testing.expect(t, hdr_safe != nil, "block_item_to_node must resolve")
		testing.expect_value(t, block_item_rawptr(item), rawptr(hdr_safe))
		testing.expect_value(t, block_item_span(item), hdr_safe.span)
		testing.expect_value(t, block_item_id(item), hdr_safe.id)
	}

	// Verify all 8 Sub_Selector variants match sub_selector_to_node safe extraction.
	sub_sels := [?]Sub_Selector{&n17, &n18, &n19, &n21, &n23, &n24, &n20, &n09}
	ss_u := runtime.type_info_base(type_info_of(Sub_Selector)).variant.(^runtime.Type_Info_Union)
	testing.expect_value(t, len(sub_sels), len(ss_u.variants))
	for sub in sub_sels {
		up := sub_selector_to_node(sub)
		hdr_safe := _node_header_safe(up)
		testing.expect(t, hdr_safe != nil, "sub_selector_to_node must resolve")
		testing.expect_value(t, sub_selector_rawptr(sub), rawptr(hdr_safe))
		testing.expect_value(t, sub_selector_span(sub), hdr_safe.span)
		testing.expect_value(t, sub_selector_id(sub), hdr_safe.id)
	}

	// Verify all 4 Supports_Condition variants.
	sup_conds := [?]Supports_Condition{&n55, &n56, &n57, &n58}
	sc_u := runtime.type_info_base(type_info_of(Supports_Condition)).variant.(^runtime.Type_Info_Union)
	testing.expect_value(t, len(sup_conds), len(sc_u.variants))
	for c in sup_conds {
		up := supports_condition_to_node(c)
		hdr_safe := _node_header_safe(up)
		testing.expect(t, hdr_safe != nil, "supports_condition_to_node must resolve")
		testing.expect_value(t, supports_condition_rawptr(c), rawptr(hdr_safe))
		testing.expect_value(t, supports_condition_span(c), hdr_safe.span)
		testing.expect_value(t, supports_condition_id(c), hdr_safe.id)
	}

	// Verify all 6 Container_Condition variants.
	cnt_conds := [?]Container_Condition{&n59, &n60, &n61, &n62, &n63, &n64}
	cc_u := runtime.type_info_base(type_info_of(Container_Condition)).variant.(^runtime.Type_Info_Union)
	testing.expect_value(t, len(cnt_conds), len(cc_u.variants))
	for c in cnt_conds {
		up := container_condition_to_node(c)
		hdr_safe := _node_header_safe(up)
		testing.expect(t, hdr_safe != nil, "container_condition_to_node must resolve")
		testing.expect_value(t, container_condition_rawptr(c), rawptr(hdr_safe))
		testing.expect_value(t, container_condition_span(c), hdr_safe.span)
		testing.expect_value(t, container_condition_id(c), hdr_safe.id)
	}
}

@(test)
test_header_extraction_nil_typed_nil_and_mutation :: proc(t: ^testing.T) {
	// Untyped nil
	nil_node: Css_Node = nil
	testing.expect_value(t, node_span(nil_node), sp.SPAN_NONE)
	testing.expect_value(t, node_id(nil_node), css_syntax.NODE_ID_NONE)
	testing.expect_value(t, node_rawptr(nil_node), rawptr(nil))
	testing.expect_value(t, node_kind(nil_node), Css_Node_Kind.Invalid)
	set_node_id(nil_node, css_syntax.Node_Id(77)) // safe no-op

	// Typed nil across unions
	typed_nil_decl: ^Declaration = nil
	typed_nil_node: Css_Node = typed_nil_decl
	testing.expect_value(t, node_span(typed_nil_node), sp.SPAN_NONE)
	testing.expect_value(t, node_id(typed_nil_node), css_syntax.NODE_ID_NONE)
	testing.expect_value(t, node_rawptr(typed_nil_node), rawptr(nil))
	testing.expect_value(t, node_kind(typed_nil_node), Css_Node_Kind.Invalid)
	set_node_id(typed_nil_node, css_syntax.Node_Id(77))

	typed_nil_bi: Block_Item = typed_nil_decl
	testing.expect_value(t, block_item_span(typed_nil_bi), sp.SPAN_NONE)
	testing.expect_value(t, block_item_id(typed_nil_bi), css_syntax.NODE_ID_NONE)
	testing.expect_value(t, block_item_rawptr(typed_nil_bi), rawptr(nil))
	testing.expect_value(t, block_item_to_node(typed_nil_bi), Css_Node(nil))

	typed_nil_sub: Sub_Selector = (^Class_Selector)(nil)
	testing.expect_value(t, sub_selector_span(typed_nil_sub), sp.SPAN_NONE)
	testing.expect_value(t, sub_selector_id(typed_nil_sub), css_syntax.NODE_ID_NONE)
	testing.expect_value(t, sub_selector_rawptr(typed_nil_sub), rawptr(nil))
	testing.expect_value(t, sub_selector_to_node(typed_nil_sub), Css_Node(nil))

	typed_nil_sup: Supports_Condition = (^Supports_Decl)(nil)
	testing.expect_value(t, supports_condition_span(typed_nil_sup), sp.SPAN_NONE)
	testing.expect_value(t, supports_condition_id(typed_nil_sup), css_syntax.NODE_ID_NONE)
	testing.expect_value(t, supports_condition_to_node(typed_nil_sup), Css_Node(nil))

	typed_nil_cnt: Container_Condition = (^Container_Anchored_Query)(nil)
	testing.expect_value(t, container_condition_span(typed_nil_cnt), sp.SPAN_NONE)
	testing.expect_value(t, container_condition_id(typed_nil_cnt), css_syntax.NODE_ID_NONE)
	testing.expect_value(t, container_condition_to_node(typed_nil_cnt), Css_Node(nil))

	// Live set_node_id + alloc_node + has_bogus_nodes
	decl, err := alloc_node(
		Declaration{
			span = sp.from_bounds(4, 15),
			id   = css_syntax.Node_Id(5),
			name = "color",
		},
		context.allocator,
	)
	testing.expect_value(t, err, mem.Allocator_Error.None)
	defer free(decl, context.allocator)

	set_node_id(decl, css_syntax.Node_Id(42))
	testing.expect_value(t, decl.id, css_syntax.Node_Id(42))
	testing.expect_value(t, node_id(decl), css_syntax.Node_Id(42))

	clean := Stylesheet{present_kinds = {.Stylesheet, .Style_Rule, .Declaration}}
	dirty := Stylesheet{present_kinds = {.Stylesheet, .Bogus_Decl}}
	testing.expect(t, !has_bogus_nodes(nil), "nil Stylesheet has no bogus nodes")
	testing.expect(t, !has_bogus_nodes(&clean), "clean Stylesheet has no bogus nodes")
	testing.expect(t, has_bogus_nodes(&dirty), "Stylesheet with Bogus_Decl must report bogus")
}

// =============================================================================
// 6. Visitor Traversal, Modern 2025/2026 Nodes, Whole-File Skip & Overflow Stack
// =============================================================================

@(test)
test_walk_stylesheet_modern_css_and_controls :: proc(t: ^testing.T) {
	// Construct a stylesheet exercising 2023-2026 constructs:
	//   1) Style_Rule with chained pseudos `::column::scroll-marker:target-current` +
	//      Declaration with `if(style(--dark: 1): attr(data-c type(<color>), red); else: blue)`
	//      + Nested_Declarations
	//   2) @function --neg(--v <length>: 1px) returns <length> { result: calc(...); }
	//   3) @container scroll-state(stuck: top) and anchored(fallback: flip-block) { ... }
	//   4) @supports at-rule(@starting-style) { ... }
	//   5) @keyframes slide { scroll 50% { opacity: 1; } }

	// (1) Selectors & Declarations with if() + attr()
	p_col := Pseudo_Element_Selector{span = sp.from_bounds(0, 8), id = css_syntax.Node_Id(3), name = "column"}
	p_sm := Pseudo_Element_Selector{span = sp.from_bounds(8, 23), id = css_syntax.Node_Id(4), name = "scroll-marker"}
	p_tc := Pseudo_Class_Selector{span = sp.from_bounds(23, 38), id = css_syntax.Node_Id(5), name = "target-current"}
	subs := [3]Sub_Selector{&p_col, &p_sm, &p_tc}
	comp := Compound_Selector{
		span          = sp.from_bounds(0, 38),
		id            = css_syntax.Node_Id(2),
		sub_selectors = subs[:],
	}
	comps := [1]Compound_Selector{comp}
	sel := Complex_Selector{
		span      = sp.from_bounds(0, 38),
		id        = css_syntax.Node_Id(1),
		compounds = comps[:],
	}
	sels := [1]Complex_Selector{sel}

	attr_fb := [1]Component_Value{
		{span = sp.from_bounds(75, 78), kind = .Ident},
	}
	attr_fn := Attr_Function_Value{
		span      = sp.from_bounds(55, 79),
		id        = css_syntax.Node_Id(8),
		name      = "data-c",
		type_kind = .Type_Syntax,
		fallback  = attr_fb[:],
	}
	if_branch0_res := [1]Component_Value{
		{span = sp.from_bounds(55, 79), kind = .Attr_Function, payload = {attr_fn = &attr_fn}},
	}
	if_branch1_res := [1]Component_Value{
		{span = sp.from_bounds(87, 91), kind = .Ident},
	}
	if_branches := [2]If_Branch{
		{
			span          = sp.from_bounds(46, 79),
			test_span     = sp.from_bounds(46, 54),
			test_kind     = .Style,
			result_values = if_branch0_res[:],
		},
		{
			span          = sp.from_bounds(81, 91),
			test_span     = sp.from_bounds(81, 85),
			test_kind     = .Else,
			result_values = if_branch1_res[:],
		},
	}
	if_fn := If_Function_Value{
		span     = sp.from_bounds(43, 92),
		id       = css_syntax.Node_Id(7),
		branches = if_branches[:],
	}
	decl_vals := [1]Component_Value{
		{span = sp.from_bounds(43, 92), kind = .If_Function, payload = {if_fn = &if_fn}},
	}
	decl := Declaration{
		span   = sp.from_bounds(40, 93),
		id     = css_syntax.Node_Id(6),
		flags  = {.Has_If_Func, .Has_Semicolon},
		name   = "color",
		values = decl_vals[:],
	}
	nested_decl := Declaration{
		span = sp.from_bounds(95, 108),
		id   = css_syntax.Node_Id(10),
		name = "opacity",
	}
	nested_decls_slice := [1]^Declaration{&nested_decl}
	nested_block := Nested_Declarations{
		span         = sp.from_bounds(95, 108),
		id           = css_syntax.Node_Id(9),
		flags        = {.Implicit},
		declarations = nested_decls_slice[:],
	}
	rule_items := [2]Block_Item{&decl, &nested_block}
	style_rule := Style_Rule{
		span      = sp.from_bounds(0, 110),
		id        = css_syntax.Node_Id(11),
		selectors = sels[:],
		items     = rule_items[:],
	}

	// (2) @function --neg
	fn_res_decl := Declaration{
		span  = sp.from_bounds(150, 165),
		id    = css_syntax.Node_Id(13),
		flags = {.Is_Result_Descriptor},
		name  = "result",
	}
	fn_items := [1]Block_Item{&fn_res_decl}
	fn_params := [1]Function_Param{
		{span = sp.from_bounds(130, 145), name = "--v"},
	}
	fn_rule := Function_Rule{
		span   = sp.from_bounds(112, 168),
		id     = css_syntax.Node_Id(12),
		name   = "--neg",
		params = fn_params[:],
		items  = fn_items[:],
	}

	// (3) @container scroll-state(...) and anchored(...)
	ss_q := Container_Scroll_State_Query{span = sp.from_bounds(181, 204), id = css_syntax.Node_Id(15), feature = "stuck"}
	anc_q := Container_Anchored_Query{span = sp.from_bounds(209, 238), id = css_syntax.Node_Id(16), feature = "fallback"}
	cnt_bin := Container_Binary{span = sp.from_bounds(181, 238), id = css_syntax.Node_Id(17), op = .And, left = &ss_q, right = &anc_q}
	cnt_rule := Container_Rule{
		span      = sp.from_bounds(170, 245),
		id        = css_syntax.Node_Id(14),
		condition = &cnt_bin,
	}

	// (4) @supports at-rule(@starting-style)
	at_kw_vals := [1]Component_Value{
		{span = sp.from_bounds(266, 281), kind = .At_Keyword},
	}
	sup_test := Supports_Feature_Test{
		span   = sp.from_bounds(258, 282),
		id     = css_syntax.Node_Id(19),
		kind   = .At_Rule,
		name   = "at-rule",
		values = at_kw_vals[:],
	}
	sup_rule := Supports_Rule{
		span      = sp.from_bounds(247, 290),
		id        = css_syntax.Node_Id(18),
		condition = &sup_test,
	}

	// (5) @keyframes with Chrome 147 `scroll 50%` range
	kf_sels := [1]Keyframe_Selector{
		{span = sp.from_bounds(310, 320), kind = .Named_Range, range_name = .Scroll, percentage = 50.0},
	}
	kf_blocks := [1]Keyframe_Block{
		{span = sp.from_bounds(310, 335), id = css_syntax.Node_Id(21), selectors = kf_sels[:]},
	}
	kf_rule := Keyframes_Rule{
		span    = sp.from_bounds(292, 340),
		id      = css_syntax.Node_Id(20),
		at_kind = .Keyframes,
		name    = "slide",
		blocks  = kf_blocks[:],
	}

	top_items := [5]Block_Item{&style_rule, &fn_rule, &cnt_rule, &sup_rule, &kf_rule}
	sheet := Stylesheet{
		span = sp.from_bounds(0, 340),
		id   = css_syntax.NODE_ID_ROOT,
		present_kinds = {
			.Stylesheet, .Style_Rule, .Complex_Selector, .Compound_Selector,
			.Pseudo_Element_Selector, .Pseudo_Class_Selector, .Declaration,
			.If_Function_Value, .Attr_Function_Value, .Nested_Declarations,
			.Function_Rule, .Container_Rule, .Container_Binary,
			.Container_Scroll_State_Query, .Container_Anchored_Query,
			.Supports_Rule, .Supports_Feature_Test, .Keyframes_Rule, .Keyframe_Block,
		},
		items = top_items[:],
	}

	// (a) O(1) whole-stylesheet skip when kind_filter is disjoint from present_kinds.
	Count_State :: struct {
		nodes:   int,
		leaves:  int,
		cvalues: int,
		saw_if:  bool,
		saw_at:  bool,
		saw_ss:  bool,
		saw_anc: bool,
	}
	st: Count_State
	ctx: Walk_Ctx
	walk_ctx_init(&ctx, context.allocator, &st)
	defer walk_ctx_destroy(&ctx)

	skip_v := Visitor{
		kind_filter = {.Page_Rule},
		enter_node  = proc(c: ^Walk_Ctx, node: Css_Node) -> Walk_Control {
			_ = node
			s := (^Count_State)(c.user_data)
			s.nodes += 1
			return .Continue
		},
	}
	walk_stylesheet(&sheet, &skip_v, &ctx)
	testing.expect_value(t, st.nodes, 0)

	// (b) Full walk visits all 22 nodes (Stylesheet + 21 descendants) and 5 Component_Values.
	full_v := Visitor{
		enter_node = proc(c: ^Walk_Ctx, node: Css_Node) -> Walk_Control {
			s := (^Count_State)(c.user_data)
			s.nodes += 1
			#partial switch node_kind(node) {
			case .If_Function_Value:
				s.saw_if = true
			case .Supports_Feature_Test:
				s.saw_at = true
			case .Container_Scroll_State_Query:
				s.saw_ss = true
			case .Container_Anchored_Query:
				s.saw_anc = true
			}
			return .Continue
		},
		leave_node = proc(c: ^Walk_Ctx, node: Css_Node) {
			_ = node
			s := (^Count_State)(c.user_data)
			s.leaves += 1
		},
		visit_component_value = proc(c: ^Walk_Ctx, cv: ^Component_Value) -> Walk_Control {
			_ = cv
			s := (^Count_State)(c.user_data)
			s.cvalues += 1
			return .Continue
		},
	}
	walk_stylesheet(&sheet, &full_v, &ctx)
	testing.expect_value(t, st.nodes, 22)
	testing.expect_value(t, st.leaves, 22)
	testing.expect_value(t, st.cvalues, 5)
	testing.expect(t, st.saw_if, "must visit If_Function_Value")
	testing.expect(t, st.saw_at, "must visit Supports_Feature_Test")
	testing.expect(t, st.saw_ss, "must visit Container_Scroll_State_Query")
	testing.expect(t, st.saw_anc, "must visit Container_Anchored_Query")

	// (c) Skip_Children skips subtree and balances leave_node; Stop halts immediately.
	st = {}
	skip_children_v := Visitor{
		enter_node = proc(c: ^Walk_Ctx, node: Css_Node) -> Walk_Control {
			s := (^Count_State)(c.user_data)
			s.nodes += 1
			if node_kind(node) == .Style_Rule {
				return .Skip_Children
			}
			return .Continue
		},
		leave_node = proc(c: ^Walk_Ctx, node: Css_Node) {
			_ = node
			s := (^Count_State)(c.user_data)
			s.leaves += 1
		},
	}
	walk_stylesheet(&sheet, &skip_children_v, &ctx)
	// Skips 10 descendants of Style_Rule -> 22 - 10 = 12 visited and 12 left.
	testing.expect_value(t, st.nodes, 12)
	testing.expect_value(t, st.leaves, 12)

	st = {}
	stop_v := Visitor{
		enter_node = proc(c: ^Walk_Ctx, node: Css_Node) -> Walk_Control {
			s := (^Count_State)(c.user_data)
			s.nodes += 1
			if node_kind(node) == .Style_Rule {
				return .Stop
			}
			return .Continue
		},
		leave_node = proc(c: ^Walk_Ctx, node: Css_Node) {
			_ = node
			s := (^Count_State)(c.user_data)
			s.leaves += 1
		},
	}
	walk_stylesheet(&sheet, &stop_v, &ctx)
	testing.expect_value(t, st.nodes, 2)
	testing.expect_value(t, st.leaves, 0)
	testing.expect(t, ctx.stopped, "ctx.stopped must be true after .Stop")

	// (d) Direct helper entrypoints: walk_block_item, walk_selector, walk_component_value.
	st = {}
	walk_block_item(&fn_rule, &full_v, &ctx)
	testing.expect_value(t, st.nodes, 2) // Function_Rule + fn_res_decl

	st = {}
	walk_selector(&sel, &full_v, &ctx)
	testing.expect_value(t, st.nodes, 5) // Complex + Compound + 3 pseudos

	st = {}
	walk_component_value(&decl_vals[0], &full_v, &ctx)
	testing.expect_value(t, st.nodes, 2) // If_Function_Value + Attr_Function_Value
	testing.expect_value(t, st.cvalues, 4)

	// (e) Deep nesting > 64 triggers overflow_ancestors cleanly with zero leaks.
	DEPTH :: 80
	blocks := make([]Simple_Block_Value, DEPTH, context.allocator)
	defer delete(blocks)
	cvs := make([]Component_Value, DEPTH, context.allocator)
	defer delete(cvs)

	leaf_fn := Function_Value{span = sp.from_bounds(0, 1), id = css_syntax.Node_Id(999), name = "deep"}
	cvs[DEPTH - 1] = Component_Value{
		span    = sp.from_bounds(0, 1),
		kind    = .Function,
		payload = {func = &leaf_fn},
	}
	blocks[DEPTH - 1] = Simple_Block_Value{
		span   = sp.from_bounds(0, 1),
		id     = css_syntax.Node_Id(DEPTH),
		delim  = .Paren,
		values = cvs[DEPTH - 1 : DEPTH],
	}
	for i := DEPTH - 2; i >= 0; i -= 1 {
		cvs[i] = Component_Value{
			span    = sp.from_bounds(0, 1),
			kind    = .Simple_Block,
			payload = {block = &blocks[i + 1]},
		}
		blocks[i] = Simple_Block_Value{
			span   = sp.from_bounds(0, 1),
			id     = css_syntax.Node_Id(i + 1),
			delim  = .Paren,
			values = cvs[i : i + 1],
		}
	}
	root_cv := [1]Component_Value{
		{span = sp.from_bounds(0, 1), kind = .Simple_Block, payload = {block = &blocks[0]}},
	}
	deep_decl := Declaration{span = sp.from_bounds(0, 1), id = css_syntax.Node_Id(1000), values = root_cv[:]}
	deep_items := [1]Block_Item{&deep_decl}
	deep_sheet := Stylesheet{
		span          = sp.from_bounds(0, 1),
		id            = css_syntax.NODE_ID_ROOT,
		present_kinds = {.Stylesheet, .Declaration, .Simple_Block_Value, .Function_Value},
		items         = deep_items[:],
	}

	Deep_State :: struct {
		leaf_depth:       int,
		parent_id:        css_syntax.Node_Id,
		root_ancestor_id: css_syntax.Node_Id,
		used_overflow:    bool,
	}
	deep_st: Deep_State
	ctx.user_data = &deep_st
	deep_v := Visitor{
		enter_node = proc(c: ^Walk_Ctx, node: Css_Node) -> Walk_Control {
			if node_kind(node) == .Function_Value {
				s := (^Deep_State)(c.user_data)
				s.leaf_depth = walk_ctx_depth(c)
				s.used_overflow = len(c.overflow_ancestors) > 0
				if p, ok := walk_ctx_parent(c); ok {
					s.parent_id = node_id(p)
				}
				if root_a, ok := walk_ctx_ancestor(c, s.leaf_depth - 1); ok {
					s.root_ancestor_id = node_id(root_a)
				}
			}
			return .Continue
		},
	}
	walk_stylesheet(&deep_sheet, &deep_v, &ctx)
	// Ancestors above leaf_fn: Stylesheet (1) + Declaration (1) + 80 Simple_Block_Values = 82.
	testing.expect_value(t, deep_st.leaf_depth, DEPTH + 2)
	testing.expect(t, deep_st.used_overflow, "Depth > 64 must spill into overflow_ancestors")
	testing.expect_value(t, deep_st.parent_id, css_syntax.Node_Id(DEPTH))
	testing.expect_value(t, deep_st.root_ancestor_id, css_syntax.NODE_ID_ROOT)
	testing.expect_value(t, walk_ctx_depth(&ctx), 0)
	testing.expect_value(t, len(ctx.inline_ancestors), 0)
	testing.expect_value(t, len(ctx.overflow_ancestors), 0)
}

// =============================================================================
// 7. O(log N + depth) Span-Pruned Cursor Lookup (`node_at_offset`)
// =============================================================================

@(test)
test_node_at_offset_pruning_ancestors_and_modes :: proc(t: ^testing.T) {
	// Layout:
	//   rule0 [0..40): `.a:nth-child(2n+1 of .x) { width: calc(10px); }`
	//     - class_a [0..2)
	//     - nth_of_cls [21..23) inside Nth_Selector [13..23) inside Pseudo_Class_Selector [2..24)
	//     - calc_fn [34..44)? No, keep spans strictly nested inside [0..40):
	//       decl0 [26..39), calc_fn [33..39)
	//   rule1 [42..60): sibling with intentionally bogus inner [0..2) to PROVE outer span pruning!
	cls_a := Class_Selector{span = sp.from_bounds(0, 2), id = css_syntax.Node_Id(3), name = "a"}
	cls_x := Class_Selector{span = sp.from_bounds(21, 23), id = css_syntax.Node_Id(7), name = "x"}
	of_subs := [1]Sub_Selector{&cls_x}
	of_comps := [1]Compound_Selector{{span = sp.from_bounds(21, 23), id = css_syntax.Node_Id(6), sub_selectors = of_subs[:]}}
	of_sels := [1]Complex_Selector{{span = sp.from_bounds(21, 23), id = css_syntax.Node_Id(5), compounds = of_comps[:]}}
	nth := Nth_Selector{
		span         = sp.from_bounds(13, 23),
		id           = css_syntax.Node_Id(4),
		a            = 2,
		b            = 1,
		flags        = {.Has_Of},
		of_selectors = of_sels[:],
	}
	p_nth := Pseudo_Class_Selector{
		span  = sp.from_bounds(2, 24),
		id    = css_syntax.Node_Id(8),
		flags = {.Functional},
		name  = "nth-child",
		arg   = Pseudo_Arg{
			span    = sp.from_bounds(13, 23),
			form    = .Nth,
			grammar = .Nth_Of_Selector,
			data    = {nth = &nth},
		},
	}
	subs0 := [2]Sub_Selector{&cls_a, &p_nth}
	comps0 := [1]Compound_Selector{{span = sp.from_bounds(0, 24), id = css_syntax.Node_Id(2), sub_selectors = subs0[:]}}
	sels0 := [1]Complex_Selector{{span = sp.from_bounds(0, 24), id = css_syntax.Node_Id(1), compounds = comps0[:]}}

	calc_fn := Function_Value{span = sp.from_bounds(33, 39), id = css_syntax.Node_Id(10), name = "calc"}
	decl0_vals := [1]Component_Value{{span = sp.from_bounds(33, 39), kind = .Function, payload = {func = &calc_fn}}}
	decl0 := Declaration{span = sp.from_bounds(26, 39), id = css_syntax.Node_Id(9), name = "width", values = decl0_vals[:]}
	items0 := [1]Block_Item{&decl0}
	rule0 := Style_Rule{span = sp.from_bounds(0, 40), id = css_syntax.Node_Id(11), selectors = sels0[:], items = items0[:]}

	// Sibling rule1 [42..60) has a bogus child at [0..2) that MUST be pruned when querying offset=1!
	bogus_inner := Declaration{span = sp.from_bounds(0, 2), id = css_syntax.Node_Id(99), name = "pruned"}
	items1 := [1]Block_Item{&bogus_inner}
	rule1 := Style_Rule{span = sp.from_bounds(42, 60), id = css_syntax.Node_Id(12), items = items1[:]}

	top := [2]Block_Item{&rule0, &rule1}
	sheet := Stylesheet{
		span  = sp.from_bounds(0, 60),
		id    = css_syntax.NODE_ID_ROOT,
		items = top[:],
	}

	ancestors := make([dynamic]Css_Node, 0, 8, context.allocator)
	defer delete(ancestors)

	// Offset 1 -> resolves to cls_a (NOT bogus_inner), with ancestors [Stylesheet, rule0, Complex, Compound].
	n1, ok1 := node_at_offset(&sheet, 1, .Inclusive_End, &ancestors)
	testing.expect(t, ok1, "offset 1 must resolve")
	testing.expect_value(t, node_rawptr(n1), rawptr(&cls_a))
	testing.expect_value(t, len(ancestors), 4)
	testing.expect_value(t, node_rawptr(ancestors[0]), rawptr(&sheet))
	testing.expect_value(t, node_rawptr(ancestors[1]), rawptr(&rule0))
	testing.expect_value(t, node_rawptr(ancestors[2]), rawptr(&sels0[0]))
	testing.expect_value(t, node_rawptr(ancestors[3]), rawptr(&comps0[0]))

	// Offset 22 -> descends through Pseudo_Class_Selector -> Nth_Selector -> of_selectors -> cls_x!
	n22, ok22 := node_at_offset(&sheet, 22, .Inclusive_End, &ancestors)
	testing.expect(t, ok22, "offset 22 must resolve inside :nth-child(... of .x)")
	testing.expect_value(t, node_rawptr(n22), rawptr(&cls_x))
	testing.expect_value(t, len(ancestors), 8)
	testing.expect_value(t, node_rawptr(ancestors[4]), rawptr(&p_nth))
	testing.expect_value(t, node_rawptr(ancestors[5]), rawptr(&nth))

	// Offset 35 -> descends through Declaration -> Component_Value -> Function_Value (`calc`).
	n35, ok35 := node_at_offset(&sheet, 35, .Inclusive_End, &ancestors)
	testing.expect(t, ok35, "offset 35 must resolve inside calc()")
	testing.expect_value(t, node_rawptr(n35), rawptr(&calc_fn))
	testing.expect_value(t, len(ancestors), 3)
	testing.expect_value(t, node_rawptr(ancestors[2]), rawptr(&decl0))

	// Exact end boundary offset 39 of calc_fn [33..39):
	// - Inclusive_End -> calc_fn
	// - Exclusive_End -> rule0 [0..40)
	n39_inc, ok39_inc := node_at_offset(&sheet, 39, .Inclusive_End)
	testing.expect(t, ok39_inc)
	testing.expect_value(t, node_rawptr(n39_inc), rawptr(&calc_fn))

	n39_exc, ok39_exc := node_at_offset(&sheet, 39, .Exclusive_End)
	testing.expect(t, ok39_exc)
	testing.expect_value(t, node_rawptr(n39_exc), rawptr(&rule0))

	// Out-of-range offset clears ancestors and returns (nil, false).
	noob, okoob := node_at_offset(&sheet, 100, .Inclusive_End, &ancestors)
	testing.expect(t, !okoob, "out-of-range offset must fail")
	testing.expect_value(t, noob, Css_Node(nil))
	testing.expect_value(t, len(ancestors), 0)

	// Exclusive_End at sheet.span.end (60) -> out of range.
	nend, okend := node_at_offset(&sheet, 60, .Exclusive_End)
	testing.expect(t, !okend, "offset == end under Exclusive_End must fail")
	testing.expect_value(t, nend, Css_Node(nil))
}

@(test)
test_node_at_offset_binary_search_and_partial_ast :: proc(t: ^testing.T) {
	// 16 top-level rules exercising binary search on Stylesheet.items (n > 4),
	// including touching spans, zero-width Empty_Stmt, and nil fallback.
	N :: 16
	decls: [N]Declaration
	rules: [N]Style_Rule
	rule_items: [N][1]Block_Item
	top: [N]Block_Item

	empty4 := Empty_Stmt{span = sp.from_bounds(20, 20), id = css_syntax.Node_Id(501)}
	nested3 := Nested_Declarations{span = sp.from_bounds(15, 20), id = css_syntax.Node_Id(500)}
	nested3_decls: [1]^Declaration

	for i in 0 ..< N {
		start, end: u32
		switch i {
		case 0:
			start, end = 0, 5
		case 1:
			start, end = 6, 10
		case 2:
			start, end = 10, 15
		case 3:
			start, end = 15, 20
		case 4:
			start, end = 20, 20
		case 5:
			start, end = 20, 25
		case:
			start = u32((i - 3) * 10)
			end = start + 5
		}
		decls[i] = Declaration{span = sp.from_bounds(start, end), id = css_syntax.Node_Id(100 + i), name = "p"}
		if i == 3 {
			nested3_decls[0] = &decls[3]
			nested3.declarations = nested3_decls[:]
			rule_items[i][0] = &nested3
			rules[i] = Style_Rule{span = sp.from_bounds(start, end), id = css_syntax.Node_Id(200 + i), items = rule_items[i][:]}
			top[i] = &rules[i]
		} else if i == 4 {
			top[i] = &empty4
		} else {
			rule_items[i][0] = &decls[i]
			rules[i] = Style_Rule{span = sp.from_bounds(start, end), id = css_syntax.Node_Id(200 + i), items = rule_items[i][:]}
			top[i] = &rules[i]
		}
	}

	sheet := Stylesheet{
		span  = sp.from_bounds(0, 130),
		id    = css_syntax.NODE_ID_ROOT,
		items = top[:],
	}

	n0, ok0 := node_at_offset(&sheet, 2, .Inclusive_End)
	testing.expect(t, ok0)
	testing.expect_value(t, node_rawptr(n0), rawptr(&decls[0]))

	n10, ok10 := node_at_offset(&sheet, 72, .Inclusive_End)
	testing.expect(t, ok10)
	testing.expect_value(t, node_rawptr(n10), rawptr(&decls[10]))

	// Gap between [30..35) and [40..45) -> resolves to Stylesheet.
	ngap, okgap := node_at_offset(&sheet, 37, .Inclusive_End)
	testing.expect(t, okgap)
	testing.expect_value(t, node_rawptr(ngap), rawptr(&sheet))

	// Touching offset 15: rule[3] (depth 3 via Nested_Declarations) beats rule[2] (depth 2).
	nt, okt := node_at_offset(&sheet, 15, .Inclusive_End)
	testing.expect(t, okt)
	testing.expect_value(t, node_rawptr(nt), rawptr(&decls[3]))

	// Partial AST with nil Block_Item in middle -> binary search falls back to linear scan cleanly.
	bogus := Bogus_Rule{span = sp.from_bounds(6, 10), id = css_syntax.Node_Id(700)}
	partial_top := [6]Block_Item{
		&rules[0], // [0..5)
		&bogus,    // [6..10)
		nil,       // SPAN_NONE
		&rules[6], // [30..35)
		&rules[7], // [40..45)
		&rules[8], // [50..55)
	}
	partial_sheet := Stylesheet{
		span  = sp.from_bounds(0, 60),
		id    = css_syntax.NODE_ID_ROOT,
		items = partial_top[:],
	}

	pb, okb := node_at_offset(&partial_sheet, 8, .Inclusive_End)
	testing.expect(t, okb)
	testing.expect_value(t, node_rawptr(pb), rawptr(&bogus))

	pa, oka := node_at_offset(&partial_sheet, 52, .Inclusive_End)
	testing.expect(t, oka)
	testing.expect_value(t, node_rawptr(pa), rawptr(&decls[8]))
}

// =============================================================================
// 8. Comment_Table Sorted O(log K) Lookup
// =============================================================================

@(test)
test_comment_table_lookup :: proc(t: ^testing.T) {
	nodes: [3]Empty_Stmt
	missing: Empty_Stmt

	indices := [?]u32{0, 1, 2, 3, 4}
	entries := [?]Node_Comment_Entry{
		{
			node_ptr = rawptr(&nodes[0]),
			leading  = Comment_Range{start = 0, len = 2},
			trailing = Comment_Range{start = 2, len = 1},
			inner    = Comment_Range{},
		},
		{
			node_ptr = rawptr(&nodes[1]),
			leading  = Comment_Range{},
			trailing = Comment_Range{},
			inner    = Comment_Range{start = 3, len = 1},
		},
		{
			node_ptr = rawptr(&nodes[2]),
			leading  = Comment_Range{start = 4, len = 1},
		},
	}

	tbl := Comment_Table{
		entries = entries[:],
		indices = indices[:],
	}

	lead0 := leading_comments(&tbl, rawptr(&nodes[0]))
	testing.expect_value(t, len(lead0), 2)
	testing.expect_value(t, lead0[0], u32(0))
	testing.expect_value(t, lead0[1], u32(1))

	trail0 := trailing_comments(&tbl, rawptr(&nodes[0]))
	testing.expect_value(t, len(trail0), 1)
	testing.expect_value(t, trail0[0], u32(2))

	inner0 := inner_comments(&tbl, rawptr(&nodes[0]))
	testing.expect_value(t, len(inner0), 0)

	inner1 := inner_comments(&tbl, rawptr(&nodes[1]))
	testing.expect_value(t, len(inner1), 1)
	testing.expect_value(t, inner1[0], u32(3))

	lead2 := leading_comments(&tbl, rawptr(&nodes[2]))
	testing.expect_value(t, len(lead2), 1)
	testing.expect_value(t, lead2[0], u32(4))

	// Missing pointer, nil pointer, nil table.
	testing.expect_value(t, len(leading_comments(&tbl, rawptr(&missing))), 0)
	testing.expect_value(t, len(trailing_comments(&tbl, nil)), 0)
	testing.expect_value(t, len(inner_comments(nil, rawptr(&nodes[0]))), 0)
}

// =============================================================================
// 9. Red-Team Iterative Binary Spine Walk & Depth Guard
// =============================================================================

@(test)
test_redteam_iterative_binary_spine_and_depth_guard :: proc(t: ^testing.T) {
	TERMS :: 5000

	// Build a 5,000-term left-leaning Supports_Binary chain.
	s_leaves := make([]Supports_Feature_Test, TERMS, context.allocator)
	defer delete(s_leaves, context.allocator)
	s_bins := make([]Supports_Binary, TERMS - 1, context.allocator)
	defer delete(s_bins, context.allocator)

	for i in 0 ..< TERMS {
		off := u32(i * 10)
		s_leaves[i] = Supports_Feature_Test{
			span = sp.from_bounds(off, off + 5),
			id   = css_syntax.Node_Id(i + 2),
			kind = .General_Enclosed,
		}
	}
	s_cond: Supports_Condition = &s_leaves[0]
	for i in 1 ..< TERMS {
		s_bins[i - 1] = Supports_Binary{
			span  = sp.from_bounds(0, s_leaves[i].span.end),
			id    = css_syntax.Node_Id(TERMS + i + 2),
			op    = .And,
			left  = s_cond,
			right = &s_leaves[i],
		}
		s_cond = &s_bins[i - 1]
	}

	s_rule := Supports_Rule{
		span      = sp.from_bounds(0, s_leaves[TERMS - 1].span.end),
		id        = css_syntax.Node_Id(1),
		condition = s_cond,
	}
	items := [?]Block_Item{&s_rule}
	sheet := Stylesheet{
		span          = s_rule.span,
		id            = css_syntax.NODE_ID_ROOT,
		present_kinds = {.Stylesheet, .Supports_Rule, .Supports_Binary, .Supports_Feature_Test},
		items         = items[:],
	}

	Walk_Count :: struct {
		enters: int,
		leaves: int,
		tests:  int,
		bins:   int,
	}
	wc: Walk_Count
	ctx: Walk_Ctx
	walk_ctx_init(&ctx, context.allocator, &wc)
	defer walk_ctx_destroy(&ctx)

	v := Visitor{
		enter_node = proc(c: ^Walk_Ctx, node: Css_Node) -> Walk_Control {
			st := (^Walk_Count)(c.user_data)
			st.enters += 1
			#partial switch _ in node {
			case ^Supports_Feature_Test:
				st.tests += 1
			case ^Supports_Binary:
				st.bins += 1
			}
			return .Continue
		},
		leave_node = proc(c: ^Walk_Ctx, node: Css_Node) {
			st := (^Walk_Count)(c.user_data)
			st.leaves += 1
		},
	}

	walk_stylesheet(&sheet, &v, &ctx)
	testing.expect_value(t, wc.enters, wc.leaves)
	testing.expect_value(t, wc.tests, TERMS)
	testing.expect_value(t, wc.bins, TERMS - 1)
	testing.expect_value(t, walk_ctx_depth(&ctx), 0)

	// Offset lookup at leftmost leaf (depth ~5,000) and rightmost leaf without stack overflow.
	anc := make([dynamic]Css_Node, 0, 0, context.allocator)
	defer delete(anc)

	left_node, left_ok := node_at_offset(&sheet, 2, .Inclusive_End, &anc)
	testing.expect(t, left_ok)
	testing.expect_value(t, node_rawptr(left_node), rawptr(&s_leaves[0]))
	testing.expect_value(t, len(anc), TERMS + 1)

	right_off := s_leaves[TERMS - 1].span.start + 2
	right_node, right_ok := node_at_offset(&sheet, right_off, .Inclusive_End)
	testing.expect(t, right_ok)
	testing.expect_value(t, node_rawptr(right_node), rawptr(&s_leaves[TERMS - 1]))
}
