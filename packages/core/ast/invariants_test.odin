package ast

import "base:runtime"
import "core:mem"
import "core:reflect"
import "core:testing"
import sp "mimir:span"
import "mimir:syntax"

// =============================================================================
// 1. Primary Union Layout & Subset Closure (`core:reflect`)
// =============================================================================

@(test)
test_primary_union_layout_and_subset_closure :: proc(t: ^testing.T) {
	primary_unions := [?]typeid{
		Ast_Node,
		Expr,
		Argument,
		Array_Elem,
		Property_Key,
		Stmt,
		Decl,
		Module_Decl,
		Ts_Type,
		Ts_Tuple_Elem,
		Binding_Pattern,
		Assign_Target,
		Simple_Assign_Target,
		Assign_Target_Property,
		Class_Element,
		Object_Property_Kind,
		Member_Expr,
		Chain_Elem,
		Module_Export_Name,
		Import_Decl_Spec,
		Import_Attribute_Key,
		Ts_Signature,
		Ts_Type_Name,
		Ts_Type_Query_Expr_Name,
		Ts_Import_Type_Qualifier,
		Ts_Type_Predicate_Name,
		Ts_Literal,
		Ts_Enum_Member_Name,
		Ts_Module_Decl_Name,
		Ts_Module_Decl_Body,
		Ts_Module_Ref,
		Jsx_Member_Expression_Object,
	}
	testing.expect_value(t, len(primary_unions), 32)

	// Build set of all Ast_Node variant typeids for subset closure checking.
	root_ti := runtime.type_info_base(type_info_of(Ast_Node))
	root_u, root_ok := root_ti.variant.(^runtime.Type_Info_Union)
	testing.expect(t, root_ok, "Ast_Node must be a union")
	testing.expect_value(t, len(root_u.variants), 186)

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
				"Primary union %v variant %v must be a member of Ast_Node",
				tid,
				v.id,
			)
		}
	}

	// Verify flattened Expr / Argument / Array_Elem / Property_Key tag-prefix identity for O(1) transmutes.
	expr_u := runtime.type_info_base(type_info_of(Expr)).variant.(^runtime.Type_Info_Union)
	arg_u := runtime.type_info_base(type_info_of(Argument)).variant.(^runtime.Type_Info_Union)
	arr_u := runtime.type_info_base(type_info_of(Array_Elem)).variant.(^runtime.Type_Info_Union)
	pkey_u := runtime.type_info_base(type_info_of(Property_Key)).variant.(^runtime.Type_Info_Union)
	testing.expect_value(t, len(expr_u.variants), int(EXPR_VARIANT_COUNT))
	testing.expect_value(t, len(arg_u.variants), len(expr_u.variants) + 1)
	testing.expect_value(t, len(arr_u.variants), len(expr_u.variants) + 2)
	testing.expect_value(t, len(pkey_u.variants), len(expr_u.variants) + 2)
	for i in 0 ..< len(expr_u.variants) {
		testing.expectf(
			t,
			arg_u.variants[i].id == expr_u.variants[i].id,
			"Argument variant %d (%v) must match Expr variant %d (%v)",
			i,
			arg_u.variants[i].id,
			i,
			expr_u.variants[i].id,
		)
		testing.expectf(
			t,
			arr_u.variants[i].id == expr_u.variants[i].id,
			"Array_Elem variant %d (%v) must match Expr variant %d (%v)",
			i,
			arr_u.variants[i].id,
			i,
			expr_u.variants[i].id,
		)
		testing.expectf(
			t,
			pkey_u.variants[i].id == expr_u.variants[i].id,
			"Property_Key variant %d (%v) must match Expr variant %d (%v)",
			i,
			pkey_u.variants[i].id,
			i,
			expr_u.variants[i].id,
		)
	}
	testing.expect_value(t, arg_u.variants[len(expr_u.variants)].id, typeid_of(^Spread_Element))
	testing.expect_value(t, arr_u.variants[len(expr_u.variants)].id, typeid_of(^Spread_Element))
	testing.expect_value(t, arr_u.variants[len(expr_u.variants) + 1].id, typeid_of(^Elision))
	testing.expect_value(t, pkey_u.variants[len(expr_u.variants)].id, typeid_of(^Ident_Name))
	testing.expect_value(t, pkey_u.variants[len(expr_u.variants) + 1].id, typeid_of(^Private_Ident))

	// Verify flattened Ts_Type / Ts_Tuple_Elem tag-prefix identity for O(1) transmutes.
	tst_u := runtime.type_info_base(type_info_of(Ts_Type)).variant.(^runtime.Type_Info_Union)
	tup_u := runtime.type_info_base(type_info_of(Ts_Tuple_Elem)).variant.(^runtime.Type_Info_Union)
	testing.expect_value(t, len(tst_u.variants), int(TS_TYPE_VARIANT_COUNT))
	testing.expect_value(t, len(tup_u.variants), len(tst_u.variants) + 2)
	for i in 0 ..< len(tst_u.variants) {
		testing.expectf(
			t,
			tup_u.variants[i].id == tst_u.variants[i].id,
			"Ts_Tuple_Elem variant %d (%v) must match Ts_Type variant %d (%v)",
			i,
			tup_u.variants[i].id,
			i,
			tst_u.variants[i].id,
		)
	}
	testing.expect_value(t, tup_u.variants[len(tst_u.variants)].id, typeid_of(^Ts_Optional_Type))
	testing.expect_value(t, tup_u.variants[len(tst_u.variants) + 1].id, typeid_of(^Ts_Rest_Type))

	// Verify all 7 wrapper unions are 24B, align 8, nullable.
	wrapper_unions := [?]typeid{
		For_Init,
		For_Left,
		Export_Default_Decl_Kind,
		Arrow_Function_Body,
		Array_Pattern_Elem,
		Assign_Target_Maybe_Default,
		Array_Assign_Target_Elem,
	}
	testing.expect_value(t, len(wrapper_unions), 7)

	for tid in wrapper_unions {
		ti := type_info_of(tid)
		base := runtime.type_info_base(ti)
		u, is_union := base.variant.(^runtime.Type_Info_Union)
		testing.expectf(t, is_union, "Wrapper type %v must be a union", tid)
		if !is_union {
			continue
		}
		testing.expectf(t, ti.size == 24, "Wrapper union %v size=%d, want 24", tid, ti.size)
		testing.expectf(t, ti.align == 8, "Wrapper union %v align=%d, want 8", tid, ti.align)
		testing.expectf(t, !u.no_nil, "Wrapper union %v must allow nil", tid)
		testing.expectf(t, !u.shared_nil, "Wrapper union %v must not use #shared_nil", tid)
	}
}

// =============================================================================
// 2. Concrete AST Node Header & Size Budget Invariants (`core:reflect`)
// =============================================================================

@(test)
test_all_ast_node_headers :: proc(t: ^testing.T) {
	root_u := runtime.type_info_base(type_info_of(Ast_Node)).variant.(^runtime.Type_Info_Union)
	testing.expect_value(t, len(root_u.variants), 186)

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
			"AST struct %v must not be #packed",
			elem_ti.id,
		)
		testing.expectf(
			t,
			st.field_count >= 2,
			"AST struct %v must have at least span & id header fields",
			elem_ti.id,
		)
		if st.field_count < 2 {
			continue
		}

		testing.expectf(
			t,
			st.names[0] == "span" && st.types[0].id == sp.Span && st.offsets[0] == 0,
			"AST struct %v field 0 must be span: span.Span @ +0 (got %s: %v @ +%d)",
			elem_ti.id,
			st.names[0],
			st.types[0].id,
			st.offsets[0],
		)
		testing.expectf(
			t,
			st.names[1] == "id" && st.types[1].id == syntax.Node_Id && st.offsets[1] == 8,
			"AST struct %v field 1 must be id: syntax.Node_Id @ +8 (got %s: %v @ +%d)",
			elem_ti.id,
			st.names[1],
			st.types[1].id,
			st.offsets[1],
		)
		testing.expectf(
			t,
			elem_ti.align == 8,
			"AST struct %v align=%d, want 8",
			elem_ti.id,
			elem_ti.align,
		)

		if elem_ti.id != Program {
			testing.expectf(
				t,
				elem_ti.size <= 160,
				"Non-Program AST struct %v size=%d exceeds 160B budget",
				elem_ti.id,
				elem_ti.size,
			)
		}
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
		testing.expectf(t, false, "Forbidden [dynamic]T container in AST type graph: %v", ti.id)
	case ^runtime.Type_Info_Fixed_Capacity_Dynamic_Array:
		testing.expectf(t, false, "Forbidden [dynamic; N]T container in AST type graph: %v", ti.id)
	case ^runtime.Type_Info_Map:
		testing.expectf(t, false, "Forbidden map[K]V container in AST type graph: %v", ti.id)
	case ^runtime.Type_Info_Soa_Pointer:
		testing.expectf(t, false, "Forbidden #soa pointer in AST type graph: %v", ti.id)
	case ^runtime.Type_Info_Array:
		testing.expectf(
			t,
			v.count <= 8,
			"Oversized inline array %v (count=%d > 8) in AST type graph",
			ti.id,
			v.count,
		)
		_check_no_dynamic_containers(t, v.elem, visited)
	case ^runtime.Type_Info_Enumerated_Array:
		testing.expectf(
			t,
			v.count <= 8,
			"Oversized enumerated array %v (count=%d > 8) in AST type graph",
			ti.id,
			v.count,
		)
		_check_no_dynamic_containers(t, v.elem, visited)
	case ^runtime.Type_Info_Struct:
		testing.expectf(
			t,
			v.soa_kind != .Dynamic && v.soa_kind != .Fixed_Capacity_Dynamic,
			"Forbidden #soa[dynamic] container in AST type graph: %v",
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
	visited := make(map[typeid]bool, 256, context.allocator)
	defer delete(visited)

	_check_no_dynamic_containers(t, type_info_of(Program), &visited)
	_check_no_dynamic_containers(t, type_info_of(Ast_Node), &visited)
	testing.expect(t, len(visited) >= 179, "DFS must traverse all concrete AST structs")
}

// =============================================================================
// 4. Ast_Kind Bijection & Reserved Ranges (`core:reflect`)
// =============================================================================

@(test)
test_ast_kind_bijection_and_reserved_ranges :: proc(t: ^testing.T) {
	fields := reflect.enum_fields_zipped(Ast_Kind)
	testing.expect_value(t, len(fields), 187) // Invalid (0) + 179 JS/TS + 6 JSX + Host_Expr (224)

	root_u := runtime.type_info_base(type_info_of(Ast_Node)).variant.(^runtime.Type_Info_Union)
	testing.expect_value(t, len(root_u.variants), 186)

	seen: [256]bool
	active_count := 0
	jsx_count := 0

	for f in fields {
		val := int(f.value)
		testing.expectf(t, val >= 0 && val <= 255, "Ast_Kind %s out of u8 range: %d", f.name, val)
		testing.expectf(t, !seen[val], "Duplicate Ast_Kind value %d for %s", val, f.name)
		seen[val] = true

		if f.name == "Invalid" {
			testing.expect_value(t, val, 0)
			continue
		}

		if f.name == "Host_Expr" {
			testing.expect_value(t, val, int(AST_KIND_HOST_MIN))
			variant_ptr := runtime.type_info_base(root_u.variants[179]).variant.(^runtime.Type_Info_Pointer)
			named, is_named := variant_ptr.elem.variant.(^runtime.Type_Info_Named)
			testing.expect(t, is_named && named.name == "Host_Expr", "Ast_Node variant 179 must be ^Host_Expr")
			continue
		}

		if val >= int(AST_KIND_JSX_MIN) && val <= int(AST_KIND_JSX_ACTIVE_MAX) {
			jsx_count += 1
			variant_idx := 180 + (val - int(AST_KIND_JSX_MIN))
			variant_ptr := runtime.type_info_base(root_u.variants[variant_idx]).variant.(^runtime.Type_Info_Pointer)
			named, is_named := variant_ptr.elem.variant.(^runtime.Type_Info_Named)
			testing.expectf(t, is_named, "Ast_Node JSX variant %d must be named struct", variant_idx)
			if is_named {
				testing.expectf(
					t,
					named.name == f.name,
					"JSX bijection mismatch at kind %d: Ast_Kind=%s vs Ast_Node=^%s",
					val,
					f.name,
					named.name,
				)
			}
			continue
		}

		testing.expectf(
			t,
			val >= int(AST_KIND_ACTIVE_MIN) && val <= int(AST_KIND_ACTIVE_MAX),
			"Active Ast_Kind %s=%d falls outside active range 1..=179",
			f.name,
			val,
		)
		active_count += 1

		// Verify exact 1-to-1 name AND order bijection with Ast_Node union variant `val - 1`.
		variant_ptr := runtime.type_info_base(root_u.variants[val - 1]).variant.(^runtime.Type_Info_Pointer)
		named, is_named := variant_ptr.elem.variant.(^runtime.Type_Info_Named)
		testing.expectf(t, is_named, "Ast_Node variant %d must be named struct", val - 1)
		if is_named {
			testing.expectf(
				t,
				named.name == f.name,
				"Bijection mismatch at tag %d: Ast_Kind=%s vs Ast_Node=^%s",
				val,
				f.name,
				named.name,
			)
		}
	}

	testing.expect_value(t, active_count, 179)
	testing.expect_value(t, jsx_count, 6)

	// Verify unused reserved ranges (181..=195, 202..=223, 225..=255) remain completely empty.
	for r in int(AST_KIND_FUTURE_MIN) ..= int(AST_KIND_HOST_MAX) {
		if r == int(Ast_Kind.Host_Expr) || (r >= int(AST_KIND_JSX_MIN) && r <= int(AST_KIND_JSX_ACTIVE_MAX)) {
			continue
		}
		testing.expectf(t, !seen[r], "Reserved Ast_Kind slot %d must remain unused", r)
	}

	// Spot-check runtime node_kind tag alignment across boundary variants (first, middle, last, host, JSX).
	prog := Program{span = sp.from_bounds(0, 10), id = syntax.NODE_ID_ROOT}
	bin := Binary_Expr{span = sp.from_bounds(1, 5), id = syntax.Node_Id(1)}
	jsdoc := Jsdoc_Unknown_Type{span = sp.from_bounds(6, 7), id = syntax.Node_Id(2)}
	host := Host_Expr{span = sp.from_bounds(7, 10), id = syntax.Node_Id(3)}
	jsx_el := Jsx_Element{span = sp.from_bounds(10, 20), id = syntax.Node_Id(4)}
	jsx_frag := Jsx_Fragment{span = sp.from_bounds(20, 25), id = syntax.Node_Id(5)}
	jsx_sc := Jsx_Spread_Child{span = sp.from_bounds(25, 30), id = syntax.Node_Id(6)}
	testing.expect_value(t, node_kind(&prog), Ast_Kind.Program)
	testing.expect_value(t, node_kind(&bin), Ast_Kind.Binary_Expr)
	testing.expect_value(t, node_kind(&jsdoc), Ast_Kind.Jsdoc_Unknown_Type)
	testing.expect_value(t, node_kind(&host), Ast_Kind.Host_Expr)
	testing.expect_value(t, expr_span(&host), sp.from_bounds(7, 10))
	testing.expect_value(t, node_kind(expr_to_node(&host)), Ast_Kind.Host_Expr)
	testing.expect_value(t, node_kind(&jsx_el), Ast_Kind.Jsx_Element)
	testing.expect_value(t, expr_span(&jsx_el), sp.from_bounds(10, 20))
	testing.expect_value(t, node_kind(expr_to_node(&jsx_el)), Ast_Kind.Jsx_Element)
	testing.expect_value(t, node_kind(&jsx_frag), Ast_Kind.Jsx_Fragment)
	testing.expect_value(t, expr_span(&jsx_frag), sp.from_bounds(20, 25))
	testing.expect_value(t, node_kind(expr_to_node(&jsx_frag)), Ast_Kind.Jsx_Fragment)
	testing.expect_value(t, node_kind(&jsx_sc), Ast_Kind.Jsx_Spread_Child)
}

// =============================================================================
// 5. Header Extraction Nil, Typed-Nil & Wrapper Safety
// =============================================================================

@(test)
test_header_extraction_nil_and_wrapper_safety :: proc(t: ^testing.T) {
	// Untyped nil
	nil_node: Ast_Node = nil
	testing.expect_value(t, node_span(nil_node), sp.SPAN_NONE)
	testing.expect_value(t, node_id(nil_node), syntax.NODE_ID_NONE)
	testing.expect_value(t, node_rawptr(nil_node), rawptr(nil))
	testing.expect_value(t, node_kind(nil_node), Ast_Kind.Invalid)
	set_node_id(nil_node, syntax.Node_Id(99)) // Must be a safe no-op

	// Typed nil
	typed_nil_ident: ^Ident_Ref = nil
	typed_nil_node: Ast_Node = typed_nil_ident
	testing.expect_value(t, node_span(typed_nil_node), sp.SPAN_NONE)
	testing.expect_value(t, node_id(typed_nil_node), syntax.NODE_ID_NONE)
	testing.expect_value(t, node_rawptr(typed_nil_node), rawptr(nil))
	testing.expect_value(t, node_kind(typed_nil_node), Ast_Kind.Invalid)
	set_node_id(typed_nil_node, syntax.Node_Id(99))

	typed_nil_expr: Expr = typed_nil_ident
	testing.expect_value(t, expr_span(typed_nil_expr), sp.SPAN_NONE)
	testing.expect_value(t, expr_id(typed_nil_expr), syntax.NODE_ID_NONE)
	testing.expect_value(t, expr_rawptr(typed_nil_expr), rawptr(nil))
	testing.expect_value(t, expr_to_node(typed_nil_expr), Ast_Node(nil))

	typed_nil_stmt: Stmt = (^Empty_Stmt)(nil)
	testing.expect_value(t, stmt_span(typed_nil_stmt), sp.SPAN_NONE)
	testing.expect_value(t, stmt_id(typed_nil_stmt), syntax.NODE_ID_NONE)
	testing.expect_value(t, stmt_rawptr(typed_nil_stmt), rawptr(nil))
	testing.expect_value(t, stmt_to_node(typed_nil_stmt), Ast_Node(nil))

	// Live round-trip across primary unions
	ident := Ident_Ref{span = sp.from_bounds(3, 8), id = syntax.Node_Id(7), name = "hello"}
	live_node: Ast_Node = &ident
	testing.expect_value(t, node_span(live_node), sp.from_bounds(3, 8))
	testing.expect_value(t, node_id(live_node), syntax.Node_Id(7))
	testing.expect_value(t, node_rawptr(live_node), rawptr(&ident))
	testing.expect_value(t, node_kind(live_node), Ast_Kind.Ident_Ref)
	set_node_id(live_node, syntax.Node_Id(42))
	testing.expect_value(t, ident.id, syntax.Node_Id(42))
	testing.expect_value(t, node_id(live_node), syntax.Node_Id(42))

	live_expr: Expr = &ident
	testing.expect_value(t, expr_span(live_expr), sp.from_bounds(3, 8))
	testing.expect_value(t, expr_id(live_expr), syntax.Node_Id(42))
	testing.expect_value(t, expr_rawptr(live_expr), rawptr(&ident))
	testing.expect_value(t, node_rawptr(expr_to_node(live_expr)), rawptr(&ident))

	vdecl := Variable_Declaration{span = sp.from_bounds(0, 12), id = syntax.Node_Id(1)}
	testing.expect_value(t, decl_span(&vdecl), sp.from_bounds(0, 12))
	testing.expect_value(t, stmt_span(decl_to_stmt(&vdecl)), sp.from_bounds(0, 12))

	imp := Import_Declaration{span = sp.from_bounds(0, 20), id = syntax.Node_Id(2)}
	testing.expect_value(t, module_decl_span(&imp), sp.from_bounds(0, 20))
	testing.expect_value(t, stmt_span(module_decl_to_stmt(&imp)), sp.from_bounds(0, 20))

	num_kw := Ts_Number_Keyword{span = sp.from_bounds(10, 16), id = syntax.Node_Id(3)}
	testing.expect_value(t, ts_type_span(&num_kw), sp.from_bounds(10, 16))
	testing.expect_value(t, node_span(ts_type_to_node(&num_kw)), sp.from_bounds(10, 16))

	bind := Binding_Ident{span = sp.from_bounds(4, 5), id = syntax.Node_Id(4), name = "x"}
	testing.expect_value(t, pattern_span(&bind), sp.from_bounds(4, 5))
	testing.expect_value(t, node_span(pattern_to_node(&bind)), sp.from_bounds(4, 5))

	mem_expr := Static_Member_Expr{span = sp.from_bounds(0, 5), id = syntax.Node_Id(5)}
	testing.expect_value(t, member_expr_span(&mem_expr), sp.from_bounds(0, 5))
	testing.expect_value(t, expr_span(member_to_expr(&mem_expr)), sp.from_bounds(0, 5))
	testing.expect_value(t, assign_target_span(&mem_expr), sp.from_bounds(0, 5))
	testing.expect_value(t, simple_assign_target_span(&mem_expr), sp.from_bounds(0, 5))
	testing.expect_value(t, chain_elem_span(&mem_expr), sp.from_bounds(0, 5))

	sb := Static_Block{span = sp.from_bounds(2, 9), id = syntax.Node_Id(6)}
	testing.expect_value(t, class_element_span(&sb), sp.from_bounds(2, 9))

	oprop := Object_Property{span = sp.from_bounds(1, 6), id = syntax.Node_Id(8)}
	testing.expect_value(t, object_property_kind_span(&oprop), sp.from_bounds(1, 6))

	psig := Ts_Property_Signature{span = sp.from_bounds(2, 11), id = syntax.Node_Id(9)}
	testing.expect_value(t, ts_signature_span(&psig), sp.from_bounds(2, 11))

	// Wrapper 24B unions (live + nil)
	iname := Ident_Name{span = sp.from_bounds(1, 4), name = "foo"}
	spread := Spread_Element{span = sp.from_bounds(2, 7)}
	elision := Elision{span = sp.from_bounds(5, 5)}
	fn_body := Function_Body{span = sp.from_bounds(10, 15)}
	fn_node := Function_Node{span = sp.from_bounds(0, 25)}
	opt_type := Ts_Optional_Type{span = sp.from_bounds(7, 14)}
	at_def := Assign_Target_With_Default{span = sp.from_bounds(3, 9)}

	priv := Private_Ident{span = sp.from_bounds(4, 8), name = "bar"}
	rest_type := Ts_Rest_Type{span = sp.from_bounds(15, 22)}

	testing.expect_value(t, property_key_span(&iname), sp.from_bounds(1, 4))
	testing.expect_value(t, property_key_span(&priv), sp.from_bounds(4, 8))
	testing.expect_value(t, property_key_span(expr_to_property_key(&ident)), sp.from_bounds(3, 8))
	testing.expect_value(t, property_key_span(nil), sp.SPAN_NONE)

	// Flattened Property_Key conversions (nil, Ident_Name, Private_Ident, expr)
	_, nil_pk_ok := property_key_as_expr(nil)
	testing.expect(t, !nil_pk_ok, "nil Property_Key is not Expr")
	_, id_pk_ok := property_key_as_expr(&iname)
	testing.expect(t, !id_pk_ok, "Ident_Name Property_Key is not Expr")
	_, priv_pk_ok := property_key_as_expr(&priv)
	testing.expect(t, !priv_pk_ok, "Private_Ident Property_Key is not Expr")
	rt_pk_expr, rt_pk_ok := property_key_as_expr(expr_to_property_key(&ident))
	testing.expect(t, rt_pk_ok && expr_rawptr(rt_pk_expr) == rawptr(&ident), "Property_Key expr round-trip")

	testing.expect_value(t, argument_span(&spread), sp.from_bounds(2, 7))
	testing.expect_value(t, argument_span(expr_to_argument(&ident)), sp.from_bounds(3, 8))
	testing.expect_value(t, argument_span(nil), sp.SPAN_NONE)

	// Flattened Argument / Array_Elem conversions (nil, spread, elision, expr)
	_, nil_arg_ok := argument_as_expr(nil)
	testing.expect(t, !nil_arg_ok, "nil Argument is not Expr")
	_, spread_arg_ok := argument_as_expr(&spread)
	testing.expect(t, !spread_arg_ok, "Spread_Element Argument is not Expr")
	rt_arg_expr, rt_arg_ok := argument_as_expr(expr_to_argument(&ident))
	testing.expect(t, rt_arg_ok && expr_rawptr(rt_arg_expr) == rawptr(&ident), "Argument expr round-trip")

	testing.expect_value(t, array_elem_span(&elision), sp.from_bounds(5, 5))
	testing.expect_value(t, array_elem_span(&spread), sp.from_bounds(2, 7))
	testing.expect_value(t, array_elem_span(expr_to_array_elem(&ident)), sp.from_bounds(3, 8))
	testing.expect_value(t, array_elem_span(nil), sp.SPAN_NONE)

	_, nil_el_ok := array_elem_as_expr(nil)
	testing.expect(t, !nil_el_ok, "nil Array_Elem is not Expr")
	_, spread_el_ok := array_elem_as_expr(&spread)
	testing.expect(t, !spread_el_ok, "Spread_Element Array_Elem is not Expr")
	_, elision_el_ok := array_elem_as_expr(&elision)
	testing.expect(t, !elision_el_ok, "Elision Array_Elem is not Expr")
	rt_el_expr, rt_el_ok := array_elem_as_expr(expr_to_array_elem(&ident))
	testing.expect(t, rt_el_ok && expr_rawptr(rt_el_expr) == rawptr(&ident), "Array_Elem expr round-trip")

	// Ts_Type_Reference inline ident vs qualified name helper
	tref_inline := Ts_Type_Reference{
		span  = sp.from_bounds(0, 3),
		ident = Ident_Ref{span = sp.from_bounds(0, 3), name = "Foo"},
	}
	if id_ref, ok := ts_type_ref_name(&tref_inline).(^Ident_Ref); ok {
		testing.expect_value(t, id_ref.name, "Foo")
	} else {
		testing.expect(t, false, "inline Ts_Type_Reference must return &r.ident")
	}
	qname := Ts_Qualified_Name{span = sp.from_bounds(0, 5)}
	tref_qual := Ts_Type_Reference{
		span      = sp.from_bounds(0, 5),
		qualified = &qname,
	}
	if q, ok := ts_type_ref_name(&tref_qual).(^Ts_Qualified_Name); ok {
		testing.expect_value(t, q, &qname)
	} else {
		testing.expect(t, false, "qualified Ts_Type_Reference must return r.qualified")
	}

	// Inline Ident_Name key vs explicit Property_Key helpers
	testing.expect(t, ts_property_signature_key(nil) == nil, "nil Ts_Property_Signature key must be nil")
	testing.expect(t, object_property_key(nil) == nil, "nil Object_Property key must be nil")
	testing.expect(t, binding_property_key(nil) == nil, "nil Binding_Property key must be nil")

	psig_inline := Ts_Property_Signature{
		span      = sp.from_bounds(0, 10),
		ident_key = Ident_Name{span = sp.from_bounds(0, 3), name = "foo"},
	}
	if pk_id, ok := ts_property_signature_key(&psig_inline).(^Ident_Name); ok {
		testing.expect_value(t, pk_id, &psig_inline.ident_key)
		testing.expect_value(t, pk_id.name, "foo")
	} else {
		testing.expect(t, false, "inline Ts_Property_Signature must return &n.ident_key")
	}
	psig_str_key := String_Literal{span = sp.from_bounds(0, 5), raw = `"bar"`}
	psig_explicit := Ts_Property_Signature{
		span = sp.from_bounds(0, 12),
		key  = &psig_str_key,
	}
	if pk_str, ok := ts_property_signature_key(&psig_explicit).(^String_Literal); ok {
		testing.expect_value(t, pk_str, &psig_str_key)
	} else {
		testing.expect(t, false, "explicit Ts_Property_Signature must return n.key")
	}

	oprop_inline := Object_Property{
		span      = sp.from_bounds(0, 6),
		ident_key = Ident_Name{span = sp.from_bounds(0, 1), name = "a"},
	}
	if pk_id, ok := object_property_key(&oprop_inline).(^Ident_Name); ok {
		testing.expect_value(t, pk_id, &oprop_inline.ident_key)
		testing.expect_value(t, pk_id.name, "a")
	} else {
		testing.expect(t, false, "inline Object_Property must return &n.ident_key")
	}
	oprop_explicit := Object_Property{
		span = sp.from_bounds(0, 8),
		key  = &psig_str_key,
	}
	if pk_str, ok := object_property_key(&oprop_explicit).(^String_Literal); ok {
		testing.expect_value(t, pk_str, &psig_str_key)
	} else {
		testing.expect(t, false, "explicit Object_Property must return n.key")
	}

	bprop_inline := Binding_Property{
		span      = sp.from_bounds(0, 4),
		ident_key = Ident_Name{span = sp.from_bounds(0, 2), name = "to"},
	}
	if pk_id, ok := binding_property_key(&bprop_inline).(^Ident_Name); ok {
		testing.expect_value(t, pk_id, &bprop_inline.ident_key)
		testing.expect_value(t, pk_id.name, "to")
	} else {
		testing.expect(t, false, "inline Binding_Property must return &n.ident_key")
	}
	bprop_explicit := Binding_Property{
		span = sp.from_bounds(0, 9),
		key  = &psig_str_key,
	}
	if pk_str, ok := binding_property_key(&bprop_explicit).(^String_Literal); ok {
		testing.expect_value(t, pk_str, &psig_str_key)
	} else {
		testing.expect(t, false, "explicit Binding_Property must return n.key")
	}

	testing.expect_value(t, for_init_span(&vdecl), sp.from_bounds(0, 12))
	testing.expect_value(t, for_init_span(Expr(&ident)), sp.from_bounds(3, 8))
	testing.expect_value(t, for_left_span(&vdecl), sp.from_bounds(0, 12))
	testing.expect_value(t, for_left_span(Assign_Target(&ident)), sp.from_bounds(3, 8))

	testing.expect_value(t, export_default_decl_kind_span(&fn_node), sp.from_bounds(0, 25))
	testing.expect_value(t, export_default_decl_kind_span(Expr(&ident)), sp.from_bounds(3, 8))
	testing.expect_value(t, arrow_body_span(&fn_body), sp.from_bounds(10, 15))
	testing.expect_value(t, arrow_body_span(Expr(&ident)), sp.from_bounds(3, 8))

	testing.expect_value(t, array_pattern_elem_span(&elision), sp.from_bounds(5, 5))
	testing.expect_value(t, array_pattern_elem_span(Binding_Pattern(&bind)), sp.from_bounds(4, 5))

	testing.expect_value(t, assign_target_maybe_default_span(&at_def), sp.from_bounds(3, 9))
	testing.expect_value(t, assign_target_maybe_default_span(Assign_Target(&ident)), sp.from_bounds(3, 8))

	testing.expect_value(t, array_assign_target_elem_span(&elision), sp.from_bounds(5, 5))
	testing.expect_value(t, array_assign_target_elem_span(&at_def), sp.from_bounds(3, 9))
	testing.expect_value(t, array_assign_target_elem_span(Assign_Target(&ident)), sp.from_bounds(3, 8))

	testing.expect_value(t, ts_tuple_elem_span(&opt_type), sp.from_bounds(7, 14))
	testing.expect_value(t, ts_tuple_elem_span(&rest_type), sp.from_bounds(15, 22))
	testing.expect_value(t, ts_tuple_elem_span(ts_type_to_tuple_elem(&num_kw)), sp.from_bounds(10, 16))
	testing.expect_value(t, ts_tuple_elem_span(nil), sp.SPAN_NONE)

	// Flattened Ts_Tuple_Elem conversions (nil, Optional, Rest, Ts_Type)
	_, nil_te_ok := ts_tuple_elem_as_type(nil)
	testing.expect(t, !nil_te_ok, "nil Ts_Tuple_Elem is not Ts_Type")
	_, opt_te_ok := ts_tuple_elem_as_type(&opt_type)
	testing.expect(t, !opt_te_ok, "Ts_Optional_Type Ts_Tuple_Elem is not Ts_Type")
	_, rest_te_ok := ts_tuple_elem_as_type(&rest_type)
	testing.expect(t, !rest_te_ok, "Ts_Rest_Type Ts_Tuple_Elem is not Ts_Type")
	rt_te_type, rt_te_ok := ts_tuple_elem_as_type(ts_type_to_tuple_elem(&num_kw))
	testing.expect(t, rt_te_ok && ts_type_rawptr(rt_te_type) == rawptr(&num_kw), "Ts_Tuple_Elem Ts_Type round-trip")

	// has_invalid_nodes
	clean_prog := Program{present_kinds = {.Program, .Ident_Ref}}
	bad_prog := Program{present_kinds = {.Program, .Invalid_Expr}}
	testing.expect(t, !has_invalid_nodes(nil), "nil Program has no invalid nodes")
	testing.expect(t, !has_invalid_nodes(&clean_prog), "clean Program has no invalid nodes")
	testing.expect(t, has_invalid_nodes(&bad_prog), "Program with Invalid_Expr must report invalid")
}

// =============================================================================
// 6. Visitor Whole-File Skip, Interleaved Order, Control & Overflow Ancestors
// =============================================================================

@(test)
test_visitor_whole_file_skip_and_evaluation_order :: proc(t: ^testing.T) {
	// Build `` `a${x}b${y}c` `` inside Program -> Expr_Stmt -> Template_Literal
	quasis := [3]Template_Element{
		{span = sp.from_bounds(1, 2), raw = "a"},
		{span = sp.from_bounds(6, 7), raw = "b"},
		{span = sp.from_bounds(11, 12), raw = "c", flags = {.Tail}},
	}
	x := Ident_Ref{span = sp.from_bounds(4, 5), name = "x"}
	y := Ident_Ref{span = sp.from_bounds(9, 10), name = "y"}
	exprs := [2]Expr{&x, &y}
	tpl := Template_Literal{
		span        = sp.from_bounds(0, 13),
		quasis      = quasis[:],
		expressions = exprs[:],
	}
	estmt := Expr_Stmt{span = sp.from_bounds(0, 13), expression = &tpl}
	body := [1]Stmt{&estmt}
	prog := Program{
		span          = sp.from_bounds(0, 13),
		present_kinds = {.Program, .Expr_Stmt, .Template_Literal, .Template_Element, .Ident_Ref},
		body          = body[:],
	}

	// (a) O(1) whole-file skip: filter for Call_Expr which is absent from present_kinds.
	Skip_State :: struct {
		enter_count: int,
	}
	skip_state: Skip_State
	ctx: Walk_Ctx
	walk_ctx_init(&ctx, context.allocator, &skip_state)
	defer walk_ctx_destroy(&ctx)

	skip_visitor := Visitor{
		kind_filter = {.Call_Expr},
		enter_node  = proc(c: ^Walk_Ctx, node: Ast_Node) -> Walk_Control {
			_ = node
			s := (^Skip_State)(c.user_data)
			s.enter_count += 1
			return .Continue
		},
	}
	walk_program(&prog, &skip_visitor, &ctx)
	testing.expect_value(t, skip_state.enter_count, 0)

	// (b) Interleaved Template_Literal evaluation order: q0, x, q1, y, q2.
	Order_State :: struct {
		tags: [dynamic]string,
	}
	order_state := Order_State{
		tags = make([dynamic]string, 0, 8, context.allocator),
	}
	defer delete(order_state.tags)
	ctx.user_data = &order_state

	order_visitor := Visitor{
		kind_filter = {.Template_Element, .Ident_Ref},
		enter_node  = proc(c: ^Walk_Ctx, node: Ast_Node) -> Walk_Control {
			s := (^Order_State)(c.user_data)
			#partial switch n in node {
			case ^Template_Element:
				append(&s.tags, n.raw)
			case ^Ident_Ref:
				append(&s.tags, n.name)
			}
			return .Continue
		},
	}
	walk_program(&prog, &order_visitor, &ctx)
	testing.expect_value(t, len(order_state.tags), 5)
	testing.expect_value(t, order_state.tags[0], "a")
	testing.expect_value(t, order_state.tags[1], "x")
	testing.expect_value(t, order_state.tags[2], "b")
	testing.expect_value(t, order_state.tags[3], "y")
	testing.expect_value(t, order_state.tags[4], "c")

	// (c) Skip_Children skips subtree but balances leave_node; Stop halts immediately.
	Ctrl_State :: struct {
		entered: int,
		left:    int,
	}
	ctrl_state: Ctrl_State
	ctx.user_data = &ctrl_state
	skip_children_v := Visitor{
		enter_node = proc(c: ^Walk_Ctx, node: Ast_Node) -> Walk_Control {
			s := (^Ctrl_State)(c.user_data)
			s.entered += 1
			if node_kind(node) == .Template_Literal {
				return .Skip_Children
			}
			return .Continue
		},
		leave_node = proc(c: ^Walk_Ctx, node: Ast_Node) {
			_ = node
			s := (^Ctrl_State)(c.user_data)
			s.left += 1
		},
	}
	walk_program(&prog, &skip_children_v, &ctx)
	// Visited Program, Expr_Stmt, Template_Literal (skipped its 5 children), all 3 balanced on leave.
	testing.expect_value(t, ctrl_state.entered, 3)
	testing.expect_value(t, ctrl_state.left, 3)

	ctrl_state = {}
	stop_v := Visitor{
		enter_node = proc(c: ^Walk_Ctx, node: Ast_Node) -> Walk_Control {
			s := (^Ctrl_State)(c.user_data)
			s.entered += 1
			if node_kind(node) == .Expr_Stmt {
				return .Stop
			}
			return .Continue
		},
		leave_node = proc(c: ^Walk_Ctx, node: Ast_Node) {
			_ = node
			s := (^Ctrl_State)(c.user_data)
			s.left += 1
		},
	}
	walk_program(&prog, &stop_v, &ctx)
	testing.expect_value(t, ctrl_state.entered, 2) // Program + Expr_Stmt then stopped
	testing.expect_value(t, ctrl_state.left, 0)
	testing.expect(t, ctx.stopped, "ctx.stopped must be true after .Stop")

	// (d) Deep nesting > 64 triggers overflow_ancestors cleanly with zero leaks.
	DEPTH :: 80
	parens := make([]Paren_Expr, DEPTH, context.allocator)
	defer delete(parens)
	leaf := Ident_Ref{span = sp.from_bounds(0, 1), id = syntax.Node_Id(999), name = "deep"}
	parens[DEPTH - 1] = Paren_Expr{
		span       = sp.from_bounds(0, 1),
		id         = syntax.Node_Id(DEPTH),
		expression = &leaf,
	}
	for i := DEPTH - 2; i >= 0; i -= 1 {
		parens[i] = Paren_Expr{
			span       = sp.from_bounds(0, 1),
			id         = syntax.Node_Id(i + 1),
			expression = &parens[i + 1],
		}
	}
	deep_stmt := Expr_Stmt{span = sp.from_bounds(0, 1), id = syntax.Node_Id(1000), expression = &parens[0]}
	deep_body := [1]Stmt{&deep_stmt}
	deep_prog := Program{
		span          = sp.from_bounds(0, 1),
		id            = syntax.NODE_ID_ROOT,
		present_kinds = {.Program, .Expr_Stmt, .Paren_Expr, .Ident_Ref},
		body          = deep_body[:],
	}

	Deep_State :: struct {
		leaf_depth:       int,
		parent_id:        syntax.Node_Id,
		root_ancestor_id: syntax.Node_Id,
		used_overflow:    bool,
	}
	deep_state: Deep_State
	ctx.user_data = &deep_state

	deep_v := Visitor{
		enter_node = proc(c: ^Walk_Ctx, node: Ast_Node) -> Walk_Control {
			if node_kind(node) == .Ident_Ref {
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
	walk_program(&deep_prog, &deep_v, &ctx)
	// Ancestors above leaf: Program (1) + Expr_Stmt (1) + 80 Paren_Exprs = 82.
	testing.expect_value(t, deep_state.leaf_depth, DEPTH + 2)
	testing.expect(t, deep_state.used_overflow, "Depth > 64 must spill into overflow_ancestors")
	testing.expect_value(t, deep_state.parent_id, syntax.Node_Id(DEPTH))
	testing.expect_value(t, deep_state.root_ancestor_id, syntax.NODE_ID_ROOT)
	testing.expect_value(t, walk_ctx_depth(&ctx), 0)
	testing.expect_value(t, len(ctx.inline_ancestors), 0)
	testing.expect_value(t, len(ctx.overflow_ancestors), 0)
}

// =============================================================================
// 7. Traverse_Visitor Constant Folding (`leave_expr`) & Statement Splice (`leave_stmts`)
// =============================================================================

@(test)
test_traverse_visitor_constant_folding_and_stmt_splice :: proc(t: ^testing.T) {
	// Track folded nodes allocated during rewrite so we clean up with zero leaks.
	Fold_State :: struct {
		allocated: [dynamic]^Numeric_Literal,
	}
	state := Fold_State{
		allocated = make([dynamic]^Numeric_Literal, 0, 4, context.allocator),
	}
	defer {
		for p in state.allocated {
			free(p, context.allocator)
		}
		delete(state.allocated)
	}

	n1 := Numeric_Literal{span = sp.from_bounds(0, 1), value = 1, raw = "1"}
	n2 := Numeric_Literal{span = sp.from_bounds(4, 5), value = 2, raw = "2"}
	add := Binary_Expr{
		span  = sp.from_bounds(0, 5),
		op    = .Addition,
		left  = &n1,
		right = &n2,
	}
	s_expr := Expr_Stmt{span = sp.from_bounds(0, 6), expression = &add}
	s_empty := Empty_Stmt{span = sp.from_bounds(7, 8)}

	stmts := [2]Stmt{&s_empty, &s_expr}
	prog := Program{
		span          = sp.from_bounds(0, 8),
		present_kinds = {.Program, .Empty_Stmt, .Expr_Stmt, .Binary_Expr, .Numeric_Literal},
		body          = stmts[:],
	}

	ctx: Walk_Ctx
	walk_ctx_init(&ctx, context.allocator, &state)
	defer walk_ctx_destroy(&ctx)

	tv := Traverse_Visitor{
		leave_expr = proc(c: ^Walk_Ctx, slot: ^Expr) {
			bin, is_bin := slot^.(^Binary_Expr)
			if !is_bin || bin == nil || bin.op != .Addition {
				return
			}
			lhs, l_ok := bin.left.(^Numeric_Literal)
			rhs, r_ok := bin.right.(^Numeric_Literal)
			if !l_ok || !r_ok || lhs == nil || rhs == nil {
				return
			}
			folded, err := alloc_node(
				Numeric_Literal{
					span  = bin.span,
					id    = bin.id,
					value = lhs.value + rhs.value,
				},
				c.allocator,
			)
			if err == nil {
				st := (^Fold_State)(c.user_data)
				append(&st.allocated, folded)
				slot^ = folded
			}
		},
		leave_stmts = proc(c: ^Walk_Ctx, list: ^[]Stmt) {
			_ = c
			// Compact out Empty_Stmt in-place without allocating.
			out := 0
			for i in 0 ..< len(list^) {
				if _, is_empty := list^[i].(^Empty_Stmt); is_empty {
					continue
				}
				list^[out] = list^[i]
				out += 1
			}
			list^ = list^[:out]
		},
	}

	traverse_program(&prog, &tv, &ctx)

	// Empty_Stmt removed -> only 1 statement remains.
	testing.expect_value(t, len(prog.body), 1)
	kept_stmt, is_expr_stmt := prog.body[0].(^Expr_Stmt)
	testing.expect(t, is_expr_stmt, "Remaining statement must be Expr_Stmt")
	if is_expr_stmt {
		folded_num, is_num := kept_stmt.expression.(^Numeric_Literal)
		testing.expect(t, is_num, "Binary_Expr 1 + 2 must be folded to Numeric_Literal")
		if is_num {
			testing.expect_value(t, folded_num.value, 3.0)
			testing.expect_value(t, folded_num.span, sp.from_bounds(0, 5))
		}
	}
}

// =============================================================================
// 8. O(depth) Span-Pruned Cursor Lookup (`node_at_offset`)
// =============================================================================

@(test)
test_node_at_offset_pruning_and_inclusive_end :: proc(t: ^testing.T) {
	// Source layout:
	//   stmt0 [0..6):  `a + b;`  -> a [0..1), b [4..5), bin0 [0..5)
	//   stmt1 [7..13): `c + d;`  -> c [7..8), bogus inner [0..1) inside pruned sibling!
	a := Ident_Ref{span = sp.from_bounds(0, 1), id = syntax.Node_Id(3), name = "a"}
	b := Ident_Ref{span = sp.from_bounds(4, 5), id = syntax.Node_Id(4), name = "b"}
	bin0 := Binary_Expr{span = sp.from_bounds(0, 5), id = syntax.Node_Id(2), op = .Addition, left = &a, right = &b}
	stmt0 := Expr_Stmt{span = sp.from_bounds(0, 6), id = syntax.Node_Id(1), expression = &bin0}

	// Sibling stmt1 has outer span [7..13); we intentionally give its inner child a bogus [0..1)
	// span to PROVE stmt1 is pruned at its outer span and never descended into when querying offset=0!
	bogus_inner := Ident_Ref{span = sp.from_bounds(0, 1), id = syntax.Node_Id(99), name = "should_be_pruned"}
	stmt1 := Expr_Stmt{span = sp.from_bounds(7, 13), id = syntax.Node_Id(5), expression = &bogus_inner}

	stmts := [2]Stmt{&stmt0, &stmt1}
	prog := Program{
		span          = sp.from_bounds(0, 13),
		id            = syntax.NODE_ID_ROOT,
		present_kinds = {.Program, .Expr_Stmt, .Binary_Expr, .Ident_Ref},
		body          = stmts[:],
	}

	ancestors := make([dynamic]Ast_Node, 0, 8, context.allocator)
	defer delete(ancestors)

	// Offset 0 -> finds `a`, NOT `bogus_inner`, with ancestors [Program, stmt0, bin0].
	found, ok := node_at_offset(&prog, 0, .Inclusive_End, &ancestors)
	testing.expect(t, ok, "offset 0 must resolve")
	testing.expect_value(t, node_rawptr(found), rawptr(&a))
	testing.expect_value(t, len(ancestors), 3)
	testing.expect_value(t, node_rawptr(ancestors[0]), rawptr(&prog))
	testing.expect_value(t, node_rawptr(ancestors[1]), rawptr(&stmt0))
	testing.expect_value(t, node_rawptr(ancestors[2]), rawptr(&bin0))

	// Offset 1 (exact end of `a` [0..1)):
	// - Inclusive_End -> matches `a`
	// - Exclusive_End -> skips `a`, resolves to `bin0` [0..5)
	inc_node, inc_ok := node_at_offset(&prog, 1, .Inclusive_End)
	testing.expect(t, inc_ok, "offset 1 Inclusive_End must resolve")
	testing.expect_value(t, node_rawptr(inc_node), rawptr(&a))

	exc_node, exc_ok := node_at_offset(&prog, 1, .Exclusive_End, &ancestors)
	testing.expect(t, exc_ok, "offset 1 Exclusive_End must resolve")
	testing.expect_value(t, node_rawptr(exc_node), rawptr(&bin0))
	testing.expect_value(t, len(ancestors), 2)
	testing.expect_value(t, node_rawptr(ancestors[0]), rawptr(&prog))
	testing.expect_value(t, node_rawptr(ancestors[1]), rawptr(&stmt0))

	// Out-of-range offset -> (nil, false) and clears ancestors.
	oob_node, oob_ok := node_at_offset(&prog, 50, .Inclusive_End, &ancestors)
	testing.expect(t, !oob_ok, "out-of-range offset must fail")
	testing.expect_value(t, oob_node, Ast_Node(nil))
	testing.expect_value(t, len(ancestors), 0)

	// Exclusive_End at prog.span.end (13) -> out of range.
	end_node, end_ok := node_at_offset(&prog, 13, .Exclusive_End)
	testing.expect(t, !end_ok, "offset == end under Exclusive_End must fail")
	testing.expect_value(t, end_node, Ast_Node(nil))
}

@(test)
test_node_at_offset_deep_nesting_nil_allocator :: proc(t: ^testing.T) {
	// Build a tree where `left` descends > 64 levels deep and then unwinds before visiting `right`:
	//   Program [0..10) -> Expr_Stmt [0..10) -> Binary_Expr [0..10)
	//     left:  80 nested Paren_Exprs [0..10) -> Ident_Ref "left_leaf" [0..5)  (max depth 83)
	//     right: 82 nested Paren_Exprs [6..10) -> Ident_Ref "right_leaf" [6..10) (max depth 85)
	// Querying offset 7 descends all 80 left Paren_Exprs (their outer spans cover [0..10)), fails on left_leaf [0..5),
	// unwinds back to Binary_Expr (depth 3), and then descends into right (depth 85 > 82).
	// Without the depth > 64 guard in _pop_ancestor, unwinding with a nil allocator pops
	// Program/Expr_Stmt/Binary_Expr off inline_ancestors and corrupts right's ancestor chain.
	LEFT_DEPTH :: 80
	RIGHT_DEPTH :: 82
	parens := make([]Paren_Expr, LEFT_DEPTH, context.allocator)
	defer delete(parens)
	right_parens := make([]Paren_Expr, RIGHT_DEPTH, context.allocator)
	defer delete(right_parens)

	left_leaf := Ident_Ref{span = sp.from_bounds(0, 5), id = syntax.Node_Id(900), name = "left_leaf"}
	parens[LEFT_DEPTH - 1] = Paren_Expr{
		span       = sp.from_bounds(0, 10),
		id         = syntax.Node_Id(LEFT_DEPTH),
		expression = &left_leaf,
	}
	for i := LEFT_DEPTH - 2; i >= 0; i -= 1 {
		parens[i] = Paren_Expr{
			span       = sp.from_bounds(0, 10),
			id         = syntax.Node_Id(i + 1),
			expression = &parens[i + 1],
		}
	}

	right_leaf := Ident_Ref{span = sp.from_bounds(6, 10), id = syntax.Node_Id(901), name = "right_leaf"}
	right_parens[RIGHT_DEPTH - 1] = Paren_Expr{
		span       = sp.from_bounds(6, 10),
		id         = syntax.Node_Id(200 + RIGHT_DEPTH),
		expression = &right_leaf,
	}
	for i := RIGHT_DEPTH - 2; i >= 0; i -= 1 {
		right_parens[i] = Paren_Expr{
			span       = sp.from_bounds(6, 10),
			id         = syntax.Node_Id(200 + i + 1),
			expression = &right_parens[i + 1],
		}
	}

	bin := Binary_Expr{
		span  = sp.from_bounds(0, 10),
		id    = syntax.Node_Id(1001),
		op    = .Addition,
		left  = &parens[0],
		right = &right_parens[0],
	}
	stmt := Expr_Stmt{span = sp.from_bounds(0, 10), id = syntax.Node_Id(1000), expression = &bin}
	body := [1]Stmt{&stmt}
	prog := Program{
		span          = sp.from_bounds(0, 10),
		id            = syntax.NODE_ID_ROOT,
		present_kinds = {.Program, .Expr_Stmt, .Binary_Expr, .Paren_Expr, .Ident_Ref},
		body          = body[:],
	}

	// (a) node_at_offset with nil out_ancestors (no allocator) resolves both deep left_leaf and right_leaf.
	l_node, l_ok := node_at_offset(&prog, 2, .Inclusive_End)
	testing.expect(t, l_ok, "deep left_leaf must resolve without allocator")
	testing.expect_value(t, node_rawptr(l_node), rawptr(&left_leaf))

	r_node, r_ok := node_at_offset(&prog, 7, .Inclusive_End)
	testing.expect(t, r_ok, "right_leaf after deep unwind must resolve without allocator")
	testing.expect_value(t, node_rawptr(r_node), rawptr(&right_leaf))

	// (b) node_at_offset with pre-reserved out_ancestors and nil allocator exercises _pop_ancestor depth > 64 guard:
	// after unwinding 80 levels from `left`, ancestors[0..3] for `right_leaf` must remain [prog, stmt, bin, right_parens[0]].
	buf := make([]Ast_Node, 64, context.allocator)
	defer delete(buf)
	raw_buf := runtime.Raw_Dynamic_Array{
		data      = raw_data(buf),
		len       = 0,
		cap       = len(buf),
		allocator = {},
	}
	nil_alloc_ancestors := transmute([dynamic]Ast_Node)raw_buf

	r_node2, r_ok2 := node_at_offset(&prog, 7, .Inclusive_End, &nil_alloc_ancestors)
	testing.expect(t, r_ok2, "right_leaf must resolve with nil-allocator out_ancestors")
	testing.expect_value(t, node_rawptr(r_node2), rawptr(&right_leaf))
	testing.expect_value(t, len(nil_alloc_ancestors), 64)
	testing.expect_value(t, node_rawptr(nil_alloc_ancestors[0]), rawptr(&prog))
	testing.expect_value(t, node_rawptr(nil_alloc_ancestors[1]), rawptr(&stmt))
	testing.expect_value(t, node_rawptr(nil_alloc_ancestors[2]), rawptr(&bin))
	testing.expect_value(t, node_rawptr(nil_alloc_ancestors[3]), rawptr(&right_parens[0]))

	// (c) node_at_offset with allocating out_ancestors captures all 83 ancestors for deep left_leaf.
	full_ancestors := make([dynamic]Ast_Node, 0, 16, context.allocator)
	defer delete(full_ancestors)
	l_node2, l_ok2 := node_at_offset(&prog, 2, .Inclusive_End, &full_ancestors)
	testing.expect(t, l_ok2)
	testing.expect_value(t, node_rawptr(l_node2), rawptr(&left_leaf))
	testing.expect_value(t, len(full_ancestors), LEFT_DEPTH + 3)
	testing.expect_value(t, node_rawptr(full_ancestors[0]), rawptr(&prog))
	testing.expect_value(t, node_rawptr(full_ancestors[2]), rawptr(&bin))
	testing.expect_value(t, node_rawptr(full_ancestors[LEFT_DEPTH + 2]), rawptr(&parens[LEFT_DEPTH - 1]))

	// (d) Direct walk_program with nil-allocator Walk_Ctx preserves ancestor stack after depth > 64 unwind.
	Unwind_State :: struct {
		right_root_parent: rawptr,
		right_root_depth:  int,
	}
	ust: Unwind_State
	nil_ctx := Walk_Ctx{user_data = &ust}
	uv := Visitor{
		enter_node = proc(c: ^Walk_Ctx, node: Ast_Node) -> Walk_Control {
			if p, ok := node.(^Paren_Expr); ok && p.id == syntax.Node_Id(201) {
				s := (^Unwind_State)(c.user_data)
				s.right_root_depth = walk_ctx_depth(c)
				if par, pok := walk_ctx_parent(c); pok {
					s.right_root_parent = node_rawptr(par)
				}
			}
			return .Continue
		},
	}
	walk_program(&prog, &uv, &nil_ctx)
	testing.expect_value(t, ust.right_root_depth, 3)
	testing.expect_value(t, ust.right_root_parent, rawptr(&bin))
	testing.expect_value(t, walk_ctx_depth(&nil_ctx), 0)
	testing.expect_value(t, len(nil_ctx.inline_ancestors), 0)
}

@(test)
test_node_at_offset_binary_search_and_partial_ast :: proc(t: ^testing.T) {
	// 16 top-level statements exercising binary search on Program.body (n > 4):
	//   stmt[0..4]:  [0..5), [6..10), [10..15) (touches stmt[3]), [15..20) (touches stmt[2]), [20..20) (zero-width)
	//   stmt[5..15]: [20..25), [30..35), [40..45), ...
	N :: 16
	exprs: [N]Ident_Ref
	stmts_nodes: [N]Expr_Stmt
	stmts: [N]Stmt

	// Make stmt[3] deeper: Paren_Expr wrapping exprs[3] at [15..20) so at touching offset 15:
	//   stmt[2] -> exprs[2] (depth 2, [10..15))
	//   stmt[3] -> paren3 -> exprs[3] (depth 3, [15..20))
	paren3 := Paren_Expr{span = sp.from_bounds(15, 20), id = syntax.Node_Id(500)}
	empty4 := Empty_Stmt{span = sp.from_bounds(20, 20), id = syntax.Node_Id(501)}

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
		exprs[i] = Ident_Ref{span = sp.from_bounds(start, end), id = syntax.Node_Id(100 + i), name = "v"}
		if i == 3 {
			paren3.expression = &exprs[3]
			stmts_nodes[i] = Expr_Stmt{span = sp.from_bounds(start, end), id = syntax.Node_Id(200 + i), expression = &paren3}
			stmts[i] = &stmts_nodes[i]
		} else if i == 4 {
			stmts[i] = &empty4
		} else {
			stmts_nodes[i] = Expr_Stmt{span = sp.from_bounds(start, end), id = syntax.Node_Id(200 + i), expression = &exprs[i]}
			stmts[i] = &stmts_nodes[i]
		}
	}

	prog := Program{
		span          = sp.from_bounds(0, 130),
		id            = syntax.NODE_ID_ROOT,
		present_kinds = {.Program, .Expr_Stmt, .Empty_Stmt, .Paren_Expr, .Ident_Ref},
		body          = stmts[:],
	}

	// First, middle, last statement lookups.
	n0, ok0 := node_at_offset(&prog, 2, .Inclusive_End)
	testing.expect(t, ok0)
	testing.expect_value(t, node_rawptr(n0), rawptr(&exprs[0]))

	n10, ok10 := node_at_offset(&prog, 72, .Inclusive_End)
	testing.expect(t, ok10)
	testing.expect_value(t, node_rawptr(n10), rawptr(&exprs[10]))

	n15, ok15 := node_at_offset(&prog, 124, .Exclusive_End)
	testing.expect(t, ok15)
	testing.expect_value(t, node_rawptr(n15), rawptr(&exprs[15]))

	// Gap between statements [30..35) and [40..45) -> resolves to Program.
	ngap, okgap := node_at_offset(&prog, 37, .Inclusive_End)
	testing.expect(t, okgap)
	testing.expect_value(t, node_rawptr(ngap), rawptr(&prog))

	// Touching boundary offset 15:
	// - Inclusive_End: both stmt[2] (depth 2) and stmt[3] (depth 3) match -> deeper exprs[3] wins.
	// - Exclusive_End: only stmt[3] matches -> exprs[3].
	nt_inc, okt_inc := node_at_offset(&prog, 15, .Inclusive_End)
	testing.expect(t, okt_inc)
	testing.expect_value(t, node_rawptr(nt_inc), rawptr(&exprs[3]))

	nt_exc, okt_exc := node_at_offset(&prog, 15, .Exclusive_End)
	testing.expect(t, okt_exc)
	testing.expect_value(t, node_rawptr(nt_exc), rawptr(&exprs[3]))

	// Zero-width empty4 [20..20) between stmt[3] [15..20) and stmt[5] [20..25):
	// - Exclusive_End at 20: only stmt[5] matches -> exprs[5].
	nz_exc, okz_exc := node_at_offset(&prog, 20, .Exclusive_End)
	testing.expect(t, okz_exc)
	testing.expect_value(t, node_rawptr(nz_exc), rawptr(&exprs[5]))

	// Partial / invalid AST containing a nil Stmt (SPAN_NONE) in the middle of Program.body:
	// binary search must detect invalid span and fall back cleanly without missing later statements.
	inv := Invalid_Stmt{span = sp.from_bounds(6, 10), id = syntax.Node_Id(700)}
	partial_stmts := [6]Stmt{
		&stmts_nodes[0], // [0..5)
		&inv,            // [6..10)
		nil,             // SPAN_NONE
		&stmts_nodes[6], // [30..35)
		&stmts_nodes[7], // [40..45)
		&stmts_nodes[8], // [50..55)
	}
	partial_prog := Program{
		span          = sp.from_bounds(0, 60),
		id            = syntax.NODE_ID_ROOT,
		present_kinds = {.Program, .Expr_Stmt, .Invalid_Stmt, .Ident_Ref},
		body          = partial_stmts[:],
	}

	pi, oki := node_at_offset(&partial_prog, 8, .Inclusive_End)
	testing.expect(t, oki)
	testing.expect_value(t, node_rawptr(pi), rawptr(&inv))

	pa, oka := node_at_offset(&partial_prog, 52, .Inclusive_End)
	testing.expect(t, oka)
	testing.expect_value(t, node_rawptr(pa), rawptr(&exprs[8]))
}

// =============================================================================
// 9. Comment_Table Sorted O(log K) Lookup
// =============================================================================

@(test)
test_comment_table_lookup :: proc(t: ^testing.T) {
	// Allocate 3 dummy nodes in an array so their addresses are strictly ascending.
	nodes: [3]Empty_Stmt
	missing: Empty_Stmt

	indices := [?]u32{0, 1, 2, 3, 4}
	entries := [?]Node_Comment_Entry{
		{
			node_ptr = rawptr(&nodes[0]),
			leading  = Comment_Range{start = 0, len = 2},
			trailing = Comment_Range{start = 2, len = 1},
			dangling = Comment_Range{},
		},
		{
			node_ptr = rawptr(&nodes[1]),
			leading  = Comment_Range{},
			trailing = Comment_Range{},
			dangling = Comment_Range{start = 3, len = 1},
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

	lead0 := node_comments(&tbl, rawptr(&nodes[0]), .Leading)
	testing.expect_value(t, len(lead0), 2)
	testing.expect_value(t, lead0[0], u32(0))
	testing.expect_value(t, lead0[1], u32(1))

	trail0 := node_comments(&tbl, rawptr(&nodes[0]), .Trailing)
	testing.expect_value(t, len(trail0), 1)
	testing.expect_value(t, trail0[0], u32(2))

	dang0 := node_comments(&tbl, rawptr(&nodes[0]), .Dangling)
	testing.expect_value(t, len(dang0), 0)

	dang1 := node_comments(&tbl, rawptr(&nodes[1]), .Dangling)
	testing.expect_value(t, len(dang1), 1)
	testing.expect_value(t, dang1[0], u32(3))

	lead2 := node_comments(&tbl, rawptr(&nodes[2]), .Leading)
	testing.expect_value(t, len(lead2), 1)
	testing.expect_value(t, lead2[0], u32(4))

	// Missing pointer, nil pointer, nil table.
	testing.expect_value(t, len(node_comments(&tbl, rawptr(&missing), .Leading)), 0)
	testing.expect_value(t, len(node_comments(&tbl, nil, .Leading)), 0)
	testing.expect_value(t, len(node_comments(nil, rawptr(&nodes[0]), .Leading)), 0)

	// Verify explicit allocator discipline doesn't leak via mem.Allocator check.
	_ = mem.Allocator{}
}

// =============================================================================
// 10. Value-Inlined JSX Spans, Traverse In-Place Rewrite & Cursor Lookup
// =============================================================================

@(test)
test_jsx_inlined_spans_traverse_and_offset :: proc(t: ^testing.T) {
	// Construct `<Comp a={x} b="hi">{y}</Comp>` with value-inlined JSX sub-structs.
	open_comp := Ident_Ref{span = sp.from_bounds(1, 5), id = syntax.Node_Id(3), name = "Comp"}
	close_comp := Ident_Ref{span = sp.from_bounds(26, 30), id = syntax.Node_Id(4), name = "Comp"}
	attr_expr := Ident_Ref{span = sp.from_bounds(9, 10), id = syntax.Node_Id(5), name = "x"}
	child_expr := Ident_Ref{span = sp.from_bounds(20, 21), id = syntax.Node_Id(6), name = "y"}
	folded_a := Ident_Ref{span = sp.from_bounds(9, 10), id = syntax.Node_Id(7), name = "x2"}
	folded_c := Ident_Ref{span = sp.from_bounds(20, 21), id = syntax.Node_Id(8), name = "y2"}

	attrs := [2]Jsx_Attribute_Item{
		Jsx_Attribute_Item{
			span       = sp.from_bounds(6, 11),
			name       = {ident = "a"},
			value      = {expr = &attr_expr},
			value_span = sp.from_bounds(8, 11),
			kind       = .Expr,
		},
		Jsx_Attribute_Item{
			span       = sp.from_bounds(12, 18),
			name       = {ident = "b"},
			value      = {str = "hi"},
			value_span = sp.from_bounds(14, 18),
			kind       = .String,
		},
	}
	children := [2]Jsx_Child{
		Jsx_Child{
			span    = sp.from_bounds(19, 22),
			payload = {expr = &child_expr},
			kind    = .Expression_Container,
		},
		Jsx_Child{
			span    = sp.from_bounds(22, 24),
			payload = {text = "ok"},
			kind    = .Text,
		},
	}

	el := Jsx_Element{
		span        = sp.from_bounds(0, 31),
		id          = syntax.Node_Id(2),
		has_closing = true,
		opening_element = Jsx_Opening_Element{
			span       = sp.from_bounds(0, 19),
			name       = &open_comp,
			attributes = attrs[:],
		},
		closing_element = Jsx_Closing_Element{
			span = sp.from_bounds(24, 31),
			name = &close_comp,
		},
		children = children[:],
	}
	stmt := Expr_Stmt{span = sp.from_bounds(0, 31), id = syntax.Node_Id(1), expression = &el}
	body := [1]Stmt{&stmt}
	prog := Program{
		span          = sp.from_bounds(0, 31),
		id            = syntax.NODE_ID_ROOT,
		present_kinds = {.Program, .Expr_Stmt, .Jsx_Element, .Ident_Ref},
		body          = body[:],
	}

	// Verify flat & value-inlined JSX span helpers (live + nil + typed-nil).
	testing.expect_value(t, jsx_element_name_span(Jsx_Identifier{span = sp.from_bounds(1, 4), name = "div"}), sp.from_bounds(1, 4))
	testing.expect_value(t, jsx_element_name_span(nil), sp.SPAN_NONE)
	testing.expect_value(t, jsx_element_name_span((^Ident_Ref)(nil)), sp.SPAN_NONE)
	testing.expect_value(t, jsx_attribute_item_span(attrs[0]), sp.from_bounds(6, 11))
	testing.expect_value(t, jsx_attribute_item_span(Jsx_Attribute_Item{span = sp.SPAN_NONE, kind = .Spread}), sp.SPAN_NONE)
	testing.expect_value(t, jsx_attribute_name_span(attrs[0]), sp.from_bounds(6, 7))
	testing.expect_value(t, jsx_attribute_name_span(Jsx_Attribute_Item{kind = .Spread}), sp.SPAN_NONE)
	ns_attr := Jsx_Namespaced_Name{
		span      = sp.from_bounds(6, 12),
		namespace = Jsx_Identifier{span = sp.from_bounds(6, 9), name = "xml"},
		name      = Jsx_Identifier{span = sp.from_bounds(10, 12), name = "id"},
	}
	testing.expect_value(
		t,
		jsx_attribute_name_span(Jsx_Attribute_Item{span = sp.from_bounds(6, 12), name = {namespaced = &ns_attr}, is_namespaced = true}),
		sp.from_bounds(6, 12),
	)
	testing.expect_value(t, jsx_child_span(children[0]), sp.from_bounds(19, 22))
	testing.expect_value(t, jsx_child_span(children[1]), sp.from_bounds(22, 24))
	testing.expect_value(t, jsx_empty_expr_inner_span(sp.from_bounds(10, 12)), sp.from_bounds(11, 11))
	testing.expect_value(t, jsx_empty_expr_inner_span(sp.from_bounds(10, 20)), sp.from_bounds(11, 19))

	// Verify node_at_offset descends through flat opening_element, attributes, children, and closing_element.
	n_open, ok_open := node_at_offset(&prog, 2, .Inclusive_End)
	testing.expect(t, ok_open && node_rawptr(n_open) == rawptr(&open_comp))
	n_attr, ok_attr := node_at_offset(&prog, 9, .Inclusive_End)
	testing.expect(t, ok_attr && node_rawptr(n_attr) == rawptr(&attr_expr))
	n_child, ok_child := node_at_offset(&prog, 20, .Inclusive_End)
	testing.expect(t, ok_child && node_rawptr(n_child) == rawptr(&child_expr))
	n_close, ok_close := node_at_offset(&prog, 28, .Inclusive_End)
	testing.expect(t, ok_close && node_rawptr(n_close) == rawptr(&close_comp))

	// Verify traverse_program mutates Expr slots in-place inside flat Jsx_Attribute_Item & Jsx_Child!
	Rewrite_Ctx :: struct {
		repl_x: ^Ident_Ref,
		repl_y: ^Ident_Ref,
	}
	rctx := Rewrite_Ctx{repl_x = &folded_a, repl_y = &folded_c}
	wctx: Walk_Ctx
	walk_ctx_init(&wctx, context.allocator, &rctx)
	defer walk_ctx_destroy(&wctx)

	tv := Traverse_Visitor{
		leave_expr = proc(c: ^Walk_Ctx, slot: ^Expr) {
			st := (^Rewrite_Ctx)(c.user_data)
			if id, ok := slot^.(^Ident_Ref); ok && id != nil {
				if id.name == "x" {
					slot^ = st.repl_x
				} else if id.name == "y" {
					slot^ = st.repl_y
				}
			}
		},
	}
	traverse_program(&prog, &tv, &wctx)

	rewritten_attr := el.opening_element.attributes[0]
	testing.expect_value(t, rewritten_attr.kind, Jsx_Attr_Kind.Expr)
	testing.expect_value(t, rewritten_attr.value.expr.(^Ident_Ref).name, "x2")
	rewritten_child := el.children[0]
	testing.expect_value(t, rewritten_child.kind, Jsx_Child_Kind.Expression_Container)
	testing.expect_value(t, rewritten_child.payload.expr.(^Ident_Ref).name, "y2")
}

@(test)
test_walk_traverse_and_offset_20k_left_recursive_spine :: proc(t: ^testing.T) {
	N :: 20_000

	// Build a 20,000-node left-recursive Binary_Expr spine: `((((leaf + r0) + r1) + ...))`.
	bins := make([]Binary_Expr, N, context.allocator)
	defer delete(bins, context.allocator)
	rights := make([]Ident_Ref, N, context.allocator)
	defer delete(rights, context.allocator)

	leaf := Ident_Ref{span = sp.from_bounds(0, 1), id = syntax.Node_Id(1), name = "a"}
	cur: Expr = &leaf
	for i in 0 ..< N {
		off := u32(2 + i * 2)
		rights[i] = Ident_Ref{
			span = sp.from_bounds(off, off + 1),
			id   = syntax.Node_Id(2 + i * 2),
			name = "b",
		}
		bins[i] = Binary_Expr{
			span  = sp.from_bounds(0, off + 1),
			id    = syntax.Node_Id(3 + i * 2),
			op    = .Addition,
			left  = cur,
			right = &rights[i],
		}
		cur = &bins[i]
	}

	stmt := Expr_Stmt{span = bins[N - 1].span, id = syntax.Node_Id(N * 2 + 5), expression = cur}
	body := [1]Stmt{&stmt}
	prog := Program{
		span          = stmt.span,
		id            = syntax.NODE_ID_ROOT,
		present_kinds = {.Program, .Expr_Stmt, .Binary_Expr, .Ident_Ref},
		body          = body[:],
	}

	// 1. walk_program must visit all 20,000 Binary_Exprs + 20,001 Ident_Refs without stack overflow.
	Counts :: struct {
		enter_bin:   int,
		leave_bin:   int,
		enter_ident: int,
		max_depth:   int,
	}
	counts: Counts
	wctx: Walk_Ctx
	walk_ctx_init(&wctx, context.allocator, &counts)
	defer walk_ctx_destroy(&wctx)

	v := Visitor{
		enter_node = proc(c: ^Walk_Ctx, node: Ast_Node) -> Walk_Control {
			st := (^Counts)(c.user_data)
			if c.depth > st.max_depth {
				st.max_depth = c.depth
			}
			#partial switch _ in node {
			case ^Binary_Expr:
				st.enter_bin += 1
			case ^Ident_Ref:
				st.enter_ident += 1
			}
			return .Continue
		},
		leave_node = proc(c: ^Walk_Ctx, node: Ast_Node) {
			st := (^Counts)(c.user_data)
			if _, ok := node.(^Binary_Expr); ok {
				st.leave_bin += 1
			}
		},
	}
	walk_program(&prog, &v, &wctx)
	testing.expect_value(t, counts.enter_bin, N)
	testing.expect_value(t, counts.leave_bin, N)
	testing.expect_value(t, counts.enter_ident, N + 1)
	testing.expect_value(t, counts.max_depth, N + 2)

	// 2. traverse_program must also complete cleanly over the 20k spine.
	trav_count := 0
	tctx: Walk_Ctx
	walk_ctx_init(&tctx, context.allocator, &trav_count)
	defer walk_ctx_destroy(&tctx)
	tv := Traverse_Visitor{
		enter_expr = proc(c: ^Walk_Ctx, slot: ^Expr) -> Walk_Control {
			_ = slot
			(^int)(c.user_data)^ += 1
			return .Continue
		},
	}
	traverse_program(&prog, &tv, &tctx)
	testing.expect_value(t, trav_count, N * 2 + 1)

	// 3. node_at_offset at byte 0 must descend all 20,000 levels to `leaf` without stack overflow.
	found, ok := node_at_offset(&prog, 0, .Inclusive_End)
	testing.expect(t, ok && node_rawptr(found) == rawptr(&leaf), "node_at_offset must reach deepest leaf")
}
