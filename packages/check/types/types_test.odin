package check_types

import "base:runtime"
import "core:math"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:str"
import binder "mimir_check:binder"

@(test)
test_layout_intrinsics_and_ternary :: proc(t: ^testing.T) {
	// Pin hot struct sizes.
	testing.expect_value(t, size_of(Type_Header), 24)
	testing.expect_value(t, size_of(Object_Type_Data), 44)
	testing.expect_value(t, align_of(Object_Type_Data), 4)
	testing.expect_value(t, size_of(Type_Id), 4)
	testing.expect_value(t, size_of(Sig_Id), 4)
	testing.expect_value(t, size_of(Mapper_Id), 4)
	testing.expect_value(t, size_of(Type_Flags), 4)
	testing.expect_value(t, size_of(Object_Flags), 4)
	testing.expect_value(t, size_of(Variance_Flags), 1)
	testing.expect_value(t, size_of(Ternary), 1)
	testing.expect_value(t, size_of(Intern_Bucket), 8)

	// Verify Ternary bitwise AND / OR truth table.
	testing.expect_value(t, ternary_and(.True, .True), Ternary.True)
	testing.expect_value(t, ternary_and(.True, .Maybe), Ternary.Maybe)
	testing.expect_value(t, ternary_and(.True, .Unknown), Ternary.Unknown)
	testing.expect_value(t, ternary_and(.True, .False), Ternary.False)
	testing.expect_value(t, ternary_and(.Maybe, .Unknown), Ternary.Unknown)
	testing.expect_value(t, ternary_and(.False, .Maybe), Ternary.False)

	testing.expect_value(t, ternary_or(.False, .False), Ternary.False)
	testing.expect_value(t, ternary_or(.False, .Maybe), Ternary.Maybe)
	testing.expect_value(t, ternary_or(.Unknown, .Maybe), Ternary.Maybe)
	testing.expect_value(t, ternary_or(.True, .False), Ternary.True)
	testing.expect_value(t, ternary_or(.True, .Unknown), Ternary.True)

	// Verify reserved intrinsic singleton headers.
	s: Type_Store
	err := store_init(&s, context.allocator, context.allocator)
	testing.expect_value(t, err, nil)
	defer store_destroy(&s)

	testing.expect_value(t, store_type_count(&s), int(TYPE_FIRST_DYNAMIC))
	testing.expect_value(t, store_flags(&s, TYPE_ANY), Type_Flags{.Any})
	testing.expect_value(t, store_flags(&s, TYPE_ERROR), Type_Flags{.Any, .Error_Flag})
	testing.expect_value(t, store_flags(&s, TYPE_UNKNOWN), Type_Flags{.Unknown})
	testing.expect_value(t, store_flags(&s, TYPE_NEVER), Type_Flags{.Never})
	testing.expect_value(t, store_flags(&s, TYPE_VOID), Type_Flags{.Void})
	testing.expect_value(t, store_flags(&s, TYPE_UNDEFINED), Type_Flags{.Undefined})
	testing.expect_value(t, store_flags(&s, TYPE_NULL), Type_Flags{.Null})
	testing.expect_value(t, store_flags(&s, TYPE_STRING), Type_Flags{.String})
	testing.expect_value(t, store_flags(&s, TYPE_NUMBER), Type_Flags{.Number})
	testing.expect_value(t, store_flags(&s, TYPE_BIGINT), Type_Flags{.BigInt})
	testing.expect_value(t, store_flags(&s, TYPE_BOOLEAN), Type_Flags{.Boolean})
	testing.expect_value(t, store_flags(&s, TYPE_TRUE), Type_Flags{.Boolean_Literal})
	testing.expect_value(t, store_flags(&s, TYPE_FALSE), Type_Flags{.Boolean_Literal})
	testing.expect_value(t, store_flags(&s, TYPE_ES_SYMBOL), Type_Flags{.ES_Symbol})
	testing.expect_value(t, store_flags(&s, TYPE_NON_PRIMITIVE_OBJECT), Type_Flags{.Non_Primitive})
	testing.expect_value(t, store_flags(&s, TYPE_EMPTY_OBJECT), Type_Flags{.Object})
	testing.expect(t, store_object(&s, TYPE_EMPTY_OBJECT) != nil, "empty object should have valid payload")
	testing.expect(t, store_literal(&s, TYPE_TRUE).bool_val == true, "TYPE_TRUE payload should be true")
	testing.expect(t, store_literal(&s, TYPE_FALSE).bool_val == false, "TYPE_FALSE payload should be false")
}

@(test)
test_literal_interning_and_widening :: proc(t: ^testing.T) {
	it: str.Interner
	testing.expect_value(t, str.interner_init(&it, {}, context.allocator), nil)
	defer str.interner_destroy(&it)

	s: Type_Store
	testing.expect_value(t, store_init(&s, context.allocator, context.allocator), nil)
	defer store_destroy(&s)

	atom_a, _ := str.interner_intern_slice(&it, "a")
	atom_b, _ := str.interner_intern_slice(&it, "b")
	atom_empty, _ := str.interner_intern_slice(&it, "")
	atom_big0, _ := str.interner_intern_slice(&it, "0")
	atom_big42, _ := str.interner_intern_slice(&it, "42")

	// String literal interning.
	lit_a1, err1 := make_string_literal(&s, atom_a, "a")
	testing.expect_value(t, err1, nil)
	lit_a2, err2 := make_string_literal(&s, atom_a, "a")
	testing.expect_value(t, err2, nil)
	lit_b, err3 := make_string_literal(&s, atom_b, "b")
	testing.expect_value(t, err3, nil)
	lit_empty, _ := make_string_literal(&s, atom_empty, "")

	testing.expect_value(t, lit_a1, lit_a2)
	testing.expect(t, lit_a1 != lit_b, "distinct string literals must have distinct IDs")
	testing.expect(t, is_unit_type(&s, lit_a1), "string literal is a unit type")
	testing.expect(t, !is_falsy_type(&s, lit_a1), "\"a\" is truthy")
	testing.expect(t, is_falsy_type(&s, lit_empty), "\"\" is falsy")

	// Fresh vs regular literal & widening.
	fresh_a1, err_f1 := make_fresh_literal(&s, lit_a1)
	testing.expect_value(t, err_f1, nil)
	fresh_a2, err_f2 := make_fresh_literal(&s, lit_a1)
	testing.expect_value(t, err_f2, nil)
	testing.expect_value(t, fresh_a1, fresh_a2)
	testing.expect(t, fresh_a1 != lit_a1, "fresh literal must differ from regular literal")
	testing.expect(t, .Fresh_Literal in store_object_flags(&s, fresh_a1), "fresh literal must have Fresh_Literal flag")
	testing.expect(t, !(.Fresh_Literal in store_object_flags(&s, lit_a1)), "regular literal must not be fresh")
	testing.expect_value(t, get_regular_type(&s, fresh_a1), lit_a1)
	testing.expect_value(t, get_regular_type(&s, lit_a1), lit_a1)

	testing.expect_value(t, widen_literal_type(&s, lit_a1), TYPE_STRING)
	testing.expect_value(t, widen_literal_type(&s, fresh_a1), TYPE_STRING)
	testing.expect_value(t, widen_fresh_literal_type(&s, lit_a1), lit_a1)
	testing.expect_value(t, widen_fresh_literal_type(&s, fresh_a1), TYPE_STRING)
	testing.expect_value(t, widen_literal_type(&s, TYPE_TRUE), TYPE_BOOLEAN)
	testing.expect_value(t, widen_literal_type(&s, TYPE_NULL), TYPE_NULL)
	testing.expect_value(t, widen_literal_type(&s, TYPE_UNDEFINED), TYPE_UNDEFINED)

	// Number literals: -0.0 == +0.0, NaN canonicalization.
	neg_zero := -0.0
	pos_zero := +0.0
	lit_nz, _ := make_number_literal(&s, neg_zero)
	lit_pz, _ := make_number_literal(&s, pos_zero)
	testing.expect_value(t, lit_nz, lit_pz)
	testing.expect_value(t, store_literal(&s, lit_nz).raw_text, "0")
	testing.expect(t, is_falsy_type(&s, lit_nz), "0 is falsy")

	nan1 := math.nan_f64()
	nan2 := transmute(f64)(u64(0x7FF8_0000_0000_0001)) // distinct NaN payload
	lit_nan1, _ := make_number_literal(&s, nan1)
	lit_nan2, _ := make_number_literal(&s, nan2)
	testing.expect_value(t, lit_nan1, lit_nan2)
	testing.expect_value(t, store_literal(&s, lit_nan1).raw_text, "NaN")
	testing.expect(t, is_falsy_type(&s, lit_nan1), "NaN is falsy")

	lit_42, _ := make_number_literal(&s, 42.0)
	testing.expect(t, !is_falsy_type(&s, lit_42), "42 is truthy")
	testing.expect_value(t, widen_literal_type(&s, lit_42), TYPE_NUMBER)

	// BigInt literals.
	big0, _ := make_bigint_literal(&s, atom_big0, "0")
	big42a, _ := make_bigint_literal(&s, atom_big42, "42")
	big42b, _ := make_bigint_literal(&s, atom_big42, "42")
	testing.expect_value(t, big42a, big42b)
	testing.expect(t, is_falsy_type(&s, big0), "0n is falsy")
	testing.expect(t, !is_falsy_type(&s, big42a), "42n is truthy")
	testing.expect_value(t, widen_literal_type(&s, big42a), TYPE_BIGINT)

	// Enum literals stay distinct from plain literals and across distinct enum symbols.
	enum_a1, _ := make_enum_literal(&s, binder.Symbol_Id(10), lit_a1)
	enum_a2, _ := make_enum_literal(&s, binder.Symbol_Id(10), lit_a1)
	enum_a_other, _ := make_enum_literal(&s, binder.Symbol_Id(11), lit_a1)
	testing.expect_value(t, enum_a1, enum_a2)
	testing.expect(t, enum_a1 != lit_a1, "enum literal must not collide with plain literal")
	testing.expect(t, enum_a1 != enum_a_other, "distinct enum symbols must not collide")
	testing.expect(t, .Enum_Literal in store_flags(&s, enum_a1), "enum literal must carry Enum_Literal flag")
}

@(test)
test_union_canonicalization :: proc(t: ^testing.T) {
	it: str.Interner
	testing.expect_value(t, str.interner_init(&it, {}, context.allocator), nil)
	defer str.interner_destroy(&it)

	s: Type_Store
	testing.expect_value(t, store_init(&s, context.allocator, context.allocator), nil)
	defer store_destroy(&s)

	atom_a, _ := str.interner_intern_slice(&it, "a")
	atom_b, _ := str.interner_intern_slice(&it, "b")
	lit_a, _ := make_string_literal(&s, atom_a, "a")
	lit_b, _ := make_string_literal(&s, atom_b, "b")
	fresh_a, _ := make_fresh_literal(&s, lit_a)
	lit_42, _ := make_number_literal(&s, 42)
	atom_sym, _ := str.interner_intern_slice(&it, "S")
	uniq_sym, _ := make_unique_symbol(&s, atom_sym, binder.Symbol_Id(1))

	// Empty & singleton & never stripping.
	u_empty, _ := make_union(&s, nil)
	testing.expect_value(t, u_empty, TYPE_NEVER)

	u_never, _ := make_union2(&s, TYPE_STRING, TYPE_NEVER)
	testing.expect_value(t, u_never, TYPE_STRING)

	u_silent_never, _ := make_union2(&s, TYPE_SILENT_NEVER, TYPE_NUMBER)
	testing.expect_value(t, u_silent_never, TYPE_NUMBER)

	// Absorption: error > any > unknown.
	u_any, _ := make_union2(&s, TYPE_STRING, TYPE_ANY)
	testing.expect_value(t, u_any, TYPE_ANY)

	u_err, _ := make_union2(&s, TYPE_ANY, TYPE_ERROR)
	testing.expect_value(t, u_err, TYPE_ERROR)

	u_unk, _ := make_union2(&s, TYPE_STRING, TYPE_UNKNOWN)
	testing.expect_value(t, u_unk, TYPE_UNKNOWN)

	u_any_unk, _ := make_union2(&s, TYPE_UNKNOWN, TYPE_ANY)
	testing.expect_value(t, u_any_unk, TYPE_ANY)

	// true | false == boolean (including fresh variants).
	u_bool1, _ := make_union2(&s, TYPE_TRUE, TYPE_FALSE)
	testing.expect_value(t, u_bool1, TYPE_BOOLEAN)
	fresh_true, _ := make_fresh_literal(&s, TYPE_TRUE)
	u_bool2, _ := make_union2(&s, fresh_true, TYPE_FALSE)
	testing.expect_value(t, u_bool2, TYPE_BOOLEAN)

	// Literals absorbed by base primitives.
	u_str, _ := make_union2(&s, lit_a, TYPE_STRING)
	testing.expect_value(t, u_str, TYPE_STRING)
	u_num, _ := make_union2(&s, lit_42, TYPE_NUMBER)
	testing.expect_value(t, u_num, TYPE_NUMBER)
	u_sym, _ := make_union2(&s, uniq_sym, TYPE_ES_SYMBOL)
	testing.expect_value(t, u_sym, TYPE_ES_SYMBOL)

	// Fresh + regular of same literal collapses to regular.
	u_fresh_reg, _ := make_union2(&s, fresh_a, lit_a)
	testing.expect_value(t, u_fresh_reg, lit_a)

	// Order-independent deduplication, flattening, and interning.
	u1, _ := make_union(&s, []Type_Id{TYPE_NUMBER, TYPE_STRING, TYPE_NUMBER})
	u2, _ := make_union(&s, []Type_Id{TYPE_STRING, TYPE_NUMBER})
	testing.expect_value(t, u1, u2)
	u1_data := store_union(&s, u1)
	testing.expect_value(t, len(u1_data.types), 2)
	testing.expect_value(t, u1_data.types[0], TYPE_STRING)
	testing.expect_value(t, u1_data.types[1], TYPE_NUMBER)

	// Nested flattening.
	u3, _ := make_union(&s, []Type_Id{u1, lit_b, lit_a, TYPE_UNDEFINED})
	u4, _ := make_union(&s, []Type_Id{lit_a, TYPE_UNDEFINED, TYPE_NUMBER, lit_b, TYPE_STRING})
	testing.expect_value(t, u3, u4)
	// Because TYPE_STRING is present, lit_a and lit_b are absorbed -> undefined | string | number.
	u3_data := store_union(&s, u3)
	testing.expect_value(t, len(u3_data.types), 3)
	testing.expect_value(t, u3_data.types[0], TYPE_UNDEFINED)
	testing.expect_value(t, u3_data.types[1], TYPE_STRING)
	testing.expect_value(t, u3_data.types[2], TYPE_NUMBER)

	// Nullable & NonNullable helpers.
	testing.expect(t, is_nullable_type(&s, u3), "union with undefined is nullable")
	non_null, _ := get_non_nullable_type(&s, u3)
	testing.expect_value(t, non_null, u1)
	testing.expect(t, !is_nullable_type(&s, non_null), "string | number is not nullable")

	// Complexity ordering: primitive < object < conditional.
	obj, _ := make_object_type(&s, {.Anonymous})
	cond, _ := make_conditional_type(&s, Conditional_Data{
		check_type   = TYPE_STRING,
		extends_type = TYPE_NUMBER,
		true_type    = TYPE_TRUE,
		false_type   = TYPE_FALSE,
	})
	u_complex, _ := make_union(&s, []Type_Id{cond, obj, TYPE_STRING})
	uc := store_union(&s, u_complex)
	testing.expect_value(t, len(uc.types), 3)
	testing.expect_value(t, uc.types[0], TYPE_STRING)
	testing.expect_value(t, uc.types[1], obj)
	testing.expect_value(t, uc.types[2], cond)

	// Fast 2- and 3-element direct-mapped Union_Front_Cache hit check (`T | undefined`, `T | null | undefined`).
	u_opt1, _ := make_union2(&s, obj, TYPE_UNDEFINED)
	testing.expect(t, s.union_front_cache != nil, "first pair union should lazily allocate union_front_cache")
	u_opt2, _ := make_union2(&s, TYPE_UNDEFINED, obj)
	testing.expect_value(t, u_opt1, u_opt2)
	u_tri1, _ := make_union(&s, []Type_Id{obj, TYPE_NULL, TYPE_UNDEFINED})
	u_tri2, _ := make_union(&s, []Type_Id{TYPE_UNDEFINED, obj, TYPE_NULL})
	testing.expect_value(t, u_tri1, u_tri2)

	// Large union (> 32 elements) exercising heap spill + quicksort + deduplication + interning.
	fwd: [50]Type_Id
	rev: [50]Type_Id
	for i in 0 ..< 50 {
		lit_i, _ := make_number_literal(&s, f64(i))
		fwd[i] = lit_i
		rev[49 - i] = lit_i
	}
	u_big1, err_big1 := make_union(&s, fwd[:])
	u_big2, err_big2 := make_union(&s, rev[:])
	testing.expect_value(t, err_big1, nil)
	testing.expect_value(t, err_big2, nil)
	testing.expect_value(t, u_big1, u_big2)
	testing.expect_value(t, len(store_union(&s, u_big1).types), 50)
	// Verify ascending sorted order of number literals.
	for i in 0 ..< 50 {
		testing.expect_value(t, store_literal(&s, store_union(&s, u_big1).types[i]).num_val, f64(i))
	}
}

@(test)
test_intersection_canonicalization :: proc(t: ^testing.T) {
	it: str.Interner
	testing.expect_value(t, str.interner_init(&it, {}, context.allocator), nil)
	defer str.interner_destroy(&it)

	s: Type_Store
	testing.expect_value(t, store_init(&s, context.allocator, context.allocator), nil)
	defer store_destroy(&s)

	atom_a, _ := str.interner_intern_slice(&it, "a")
	atom_b, _ := str.interner_intern_slice(&it, "b")
	lit_a, _ := make_string_literal(&s, atom_a, "a")
	lit_b, _ := make_string_literal(&s, atom_b, "b")
	obj_a, _ := make_object_type(&s, {.Anonymous})
	obj_b, _ := make_object_type(&s, {.Anonymous})
	obj_c, _ := make_object_type(&s, {.Anonymous})

	// Disjoint primitives, null & {}, conflicting literals -> never.
	i_sn, _ := make_intersection2(&s, TYPE_STRING, TYPE_NUMBER)
	testing.expect_value(t, i_sn, TYPE_NEVER)

	i_ab, _ := make_intersection2(&s, lit_a, lit_b)
	testing.expect_value(t, i_ab, TYPE_NEVER)

	i_null_obj, _ := make_intersection2(&s, TYPE_NULL, TYPE_EMPTY_OBJECT)
	testing.expect_value(t, i_null_obj, TYPE_NEVER)

	i_undef_obj, _ := make_intersection2(&s, TYPE_UNDEFINED, obj_a)
	testing.expect_value(t, i_undef_obj, TYPE_NEVER)

	i_str_nonprim, _ := make_intersection2(&s, TYPE_STRING, TYPE_NON_PRIMITIVE_OBJECT)
	testing.expect_value(t, i_str_nonprim, TYPE_NEVER)

	// Branded primitive (`string & { __brand: ... }`) must NOT collapse to never!
	i_branded, _ := make_intersection2(&s, TYPE_STRING, obj_a)
	testing.expect(t, i_branded != TYPE_NEVER, "branded primitive must be preserved")
	testing.expect_value(t, store_kind(&s, i_branded), Type_Kind.Intersection)

	// Redundant supertype elimination.
	i_str_a, _ := make_intersection2(&s, TYPE_STRING, lit_a)
	testing.expect_value(t, i_str_a, lit_a)
	i_a_str, _ := make_intersection2(&s, lit_a, TYPE_STRING)
	testing.expect_value(t, i_a_str, lit_a)
	i_void_undef, _ := make_intersection2(&s, TYPE_VOID, TYPE_UNDEFINED)
	testing.expect_value(t, i_void_undef, TYPE_UNDEFINED)

	// Unknown stripped, never/any/error absorption.
	i_unk, _ := make_intersection2(&s, obj_a, TYPE_UNKNOWN)
	testing.expect_value(t, i_unk, obj_a)
	i_any, _ := make_intersection2(&s, obj_a, TYPE_ANY)
	testing.expect_value(t, i_any, TYPE_ANY)
	i_never, _ := make_intersection2(&s, TYPE_ANY, TYPE_NEVER)
	testing.expect_value(t, i_never, TYPE_NEVER)

	// Order preservation & interning on object intersections.
	i_ab1, _ := make_intersection2(&s, obj_a, obj_b)
	i_ab2, _ := make_intersection2(&s, obj_a, obj_b)
	i_ba, _ := make_intersection2(&s, obj_b, obj_a)
	testing.expect_value(t, i_ab1, i_ab2)
	testing.expect(t, i_ab1 != i_ba, "object intersection must preserve operand order")

	// Nested flattening.
	i_abc1, _ := make_intersection2(&s, i_ab1, obj_c)
	i_abc2, _ := make_intersection(&s, []Type_Id{obj_a, obj_b, obj_c})
	testing.expect_value(t, i_abc1, i_abc2)

	// Bounded distribution over unions: (string | number) & string == string.
	u_sn, _ := make_union2(&s, TYPE_STRING, TYPE_NUMBER)
	i_dist, _ := make_intersection2(&s, u_sn, TYPE_STRING)
	testing.expect_value(t, i_dist, TYPE_STRING)
}

@(test)
test_object_props_and_compound_interning :: proc(t: ^testing.T) {
	it: str.Interner
	testing.expect_value(t, str.interner_init(&it, {}, context.allocator), nil)
	defer str.interner_destroy(&it)

	s: Type_Store
	testing.expect_value(t, store_init(&s, context.allocator, context.allocator), nil)
	defer store_destroy(&s)

	// Test object property storage across linear (<= 8) and promoted hash (> 8) regimes.
	obj_id, _ := make_object_type(&s, {.Object_Literal})

	atoms: [50]str.Atom
	for i in 0 ..< 50 {
		b, _ := strings.builder_make(0, 16, context.allocator)
		strings.write_string(&b, "p")
		strings.write_int(&b, i)
		prop_str := strings.to_string(b)
		atom, _ := str.interner_intern_copy(&it, prop_str)
		strings.builder_destroy(&b)
		atoms[i] = atom

		add_err := object_add_prop(&s, obj_id, Prop_Info{
			name    = atom,
			type_id = TYPE_NUMBER if i % 2 == 0 else TYPE_STRING,
		})
		testing.expect_value(t, add_err, nil)

		m := object_members(&s, store_object(&s, obj_id))
		if i == 7 {
			testing.expect_value(t, len(m.prop_buckets), 0)
		}
		if i == 8 {
			testing.expect(t, len(m.prop_buckets) > 0, "prop table should promote after > 8 properties")
		}
	}

	for i in 0 ..< 50 {
		p, ok := object_find_prop(&s, store_object(&s, obj_id), atoms[i])
		testing.expect(t, ok, "property must be found after hash promotion")
		expected := TYPE_NUMBER if i % 2 == 0 else TYPE_STRING
		testing.expect_value(t, p.type_id, expected)
	}

	// Overwrite an existing property.
	testing.expect_value(t, object_add_prop(&s, obj_id, Prop_Info{name = atoms[3], type_id = TYPE_BOOLEAN}), nil)
	p3, ok3 := object_find_prop(&s, store_object(&s, obj_id), atoms[3])
	testing.expect(t, ok3, "overwritten property must be found")
	testing.expect_value(t, p3.type_id, TYPE_BOOLEAN)
	testing.expect_value(t, len(object_props(&s, store_object(&s, obj_id))), 50)

	// Tuple metadata & interning.
	tup1, _ := make_tuple_type(
		&s,
		[]Type_Id{TYPE_STRING, TYPE_NUMBER, TYPE_BOOLEAN},
		[]Tuple_Elem_Flags{{.Required}, {.Optional}, {.Rest}},
		nil,
		true,
	)
	tup2, _ := make_tuple_type(
		&s,
		[]Type_Id{TYPE_STRING, TYPE_NUMBER, TYPE_BOOLEAN},
		[]Tuple_Elem_Flags{{.Required}, {.Optional}, {.Rest}},
		nil,
		true,
	)
	testing.expect_value(t, tup1, tup2)
	td := store_tuple(&s, tup1)
	testing.expect_value(t, td.min_length, u32(1))
	testing.expect_value(t, td.fixed_length, u32(2))
	testing.expect(t, td.is_readonly, "tuple must be readonly")
	testing.expect(t, .Readonly_Tuple in store_object_flags(&s, tup1), "header must set Readonly_Tuple")

	// Type references, index, indexed-access, template-literal, string-mapping, substitution interning.
	ref1, _ := make_type_reference(&s, obj_id, []Type_Id{TYPE_STRING})
	ref2, _ := make_type_reference(&s, obj_id, []Type_Id{TYPE_STRING})
	testing.expect_value(t, ref1, ref2)

	idx1, _ := make_index_type(&s, obj_id, false)
	idx2, _ := make_index_type(&s, obj_id, false)
	testing.expect_value(t, idx1, idx2)

	ia1, _ := make_indexed_access_type(&s, obj_id, TYPE_STRING)
	ia2, _ := make_indexed_access_type(&s, obj_id, TYPE_STRING)
	testing.expect_value(t, ia1, ia2)

	tpl1, _ := make_template_literal_type(&s, []string{"on_", "_end"}, []Type_Id{TYPE_STRING})
	tpl2, _ := make_template_literal_type(&s, []string{"on_", "_end"}, []Type_Id{TYPE_STRING})
	testing.expect_value(t, tpl1, tpl2)

	sm1, _ := make_string_mapping_type(&s, .Uppercase, TYPE_STRING)
	sm2, _ := make_string_mapping_type(&s, .Uppercase, TYPE_STRING)
	testing.expect_value(t, sm1, sm2)

	tp_t, _ := make_type_param(&s, binder.Symbol_Id(50))
	sub1, _ := make_substitution_type(&s, tp_t, TYPE_STRING, true)
	sub2, _ := make_substitution_type(&s, tp_t, TYPE_STRING, true)
	testing.expect_value(t, sub1, sub2)

	u_with_tp, _ := make_union2(&s, TYPE_NUMBER, tp_t)
	testing.expect(t, type_contains_flag(&s, u_with_tp, {.Type_Parameter}), "union should contain Type_Parameter")
	testing.expect(t, !type_contains_flag(&s, u_with_tp, {.Conditional}), "union should not contain Conditional")
}

@(test)
test_type_mappers :: proc(t: ^testing.T) {
	s: Type_Store
	testing.expect_value(t, store_init(&s, context.allocator, context.allocator), nil)
	defer store_destroy(&s)

	tp_t, _ := make_type_param(&s, binder.Symbol_Id(1))
	tp_u, _ := make_type_param(&s, binder.Symbol_Id(2))
	tp_v, _ := make_type_param(&s, binder.Symbol_Id(3))

	// Identity mapper.
	_, ok_none := mapper_lookup(&s, MAPPER_ID_NONE, tp_t)
	testing.expect(t, !ok_none, "MAPPER_ID_NONE must not map anything")

	// Simple mapper: T -> string.
	m_simple, _ := make_simple_mapper(&s, tp_t, TYPE_STRING)
	res, ok := mapper_lookup(&s, m_simple, tp_t)
	testing.expect(t, ok, "Simple mapper must find T")
	testing.expect_value(t, res, TYPE_STRING)
	_, ok_u := mapper_lookup(&s, m_simple, tp_u)
	testing.expect(t, !ok_u, "Simple mapper must not find U")

	// Array mapper: [T, U] -> [number, boolean].
	m_arr, _ := make_array_mapper(&s, []Type_Id{tp_t, tp_u}, []Type_Id{TYPE_NUMBER, TYPE_BOOLEAN})
	r1, ok1 := mapper_lookup(&s, m_arr, tp_t)
	r2, ok2 := mapper_lookup(&s, m_arr, tp_u)
	_, ok3 := mapper_lookup(&s, m_arr, tp_v)
	testing.expect(t, ok1 && ok2 && !ok3, "Array mapper must map T and U only")
	testing.expect_value(t, r1, TYPE_NUMBER)
	testing.expect_value(t, r2, TYPE_BOOLEAN)

	// Merged mapper: m_simple (T -> string) shadows m_arr (T -> number, U -> boolean).
	m_merged, _ := merge_mappers(&s, m_simple, m_arr)
	rm_t, okm_t := mapper_lookup(&s, m_merged, tp_t)
	rm_u, okm_u := mapper_lookup(&s, m_merged, tp_u)
	testing.expect(t, okm_t && okm_u, "Merged mapper must find T and U")
	testing.expect_value(t, rm_t, TYPE_STRING)
	testing.expect_value(t, rm_u, TYPE_BOOLEAN)

	// Composite mapper: (T -> U) composed with (U -> number) => T -> number.
	m_t_to_u, _ := make_simple_mapper(&s, tp_t, tp_u)
	m_u_to_num, _ := make_simple_mapper(&s, tp_u, TYPE_NUMBER)
	m_comp, _ := combine_mappers(&s, m_t_to_u, m_u_to_num)
	rc_t, okc_t := mapper_lookup(&s, m_comp, tp_t)
	rc_u, okc_u := mapper_lookup(&s, m_comp, tp_u)
	testing.expect(t, okc_t && okc_u, "Composite mapper must map both T and U")
	testing.expect_value(t, rc_t, TYPE_NUMBER)
	testing.expect_value(t, rc_u, TYPE_NUMBER)
}

@(test)
test_relation_cache_bitpacking_and_scale :: proc(t: ^testing.T) {
	rc: Relation_Caches
	relation_caches_init(&rc, context.allocator)
	defer relation_caches_destroy(&rc)

	// All 5 independent caches.
	testing.expect_value(t, relation_cache_put(&rc.identity, TYPE_STRING, TYPE_STRING, u8(Relation_Result.Succeeded)), nil)
	testing.expect_value(t, relation_cache_put(&rc.subtype, TYPE_TRUE, TYPE_BOOLEAN, u8(Relation_Result.Succeeded)), nil)
	testing.expect_value(t, relation_cache_put(&rc.strict_subtype, TYPE_NUMBER, TYPE_STRING, u8(Relation_Result.Failed)), nil)
	testing.expect_value(
		t,
		relation_cache_put(
			&rc.assignable,
			TYPE_ANY,
			TYPE_NUMBER,
			u8(Relation_Result.Succeeded) | u8(Relation_Result.Reports_Unreliable),
			state = 3,
		),
		nil,
	)
	testing.expect_value(t, relation_cache_put(&rc.comparable, TYPE_NULL, TYPE_UNDEFINED, u8(Relation_Result.Failed)), nil)

	testing.expect_value(t, relation_cache_get(&rc.identity, TYPE_STRING, TYPE_STRING), u8(Relation_Result.Succeeded))
	testing.expect_value(t, relation_cache_get(&rc.identity, TYPE_TRUE, TYPE_BOOLEAN), u8(0))
	testing.expect_value(t, relation_cache_get(&rc.subtype, TYPE_TRUE, TYPE_BOOLEAN), u8(Relation_Result.Succeeded))
	testing.expect_value(t, relation_cache_get(&rc.strict_subtype, TYPE_NUMBER, TYPE_STRING), u8(Relation_Result.Failed))
	testing.expect_value(
		t,
		relation_cache_get(&rc.assignable, TYPE_ANY, TYPE_NUMBER, state = 3),
		u8(Relation_Result.Succeeded) | u8(Relation_Result.Reports_Unreliable),
	)
	testing.expect_value(t, relation_cache_get(&rc.assignable, TYPE_ANY, TYPE_NUMBER, state = 0), u8(0))
	testing.expect_value(t, relation_cache_get(&rc.comparable, TYPE_NULL, TYPE_UNDEFINED), u8(Relation_Result.Failed))

	// Boundary test: max fast-path ID (2^28 - 1) vs overflow ID (2^28) + 128-bit alpha-renamed key.
	max_fast := Type_Id(RELATION_ID_LIMIT - 1)
	overflow_id := Type_Id(RELATION_ID_LIMIT)
	testing.expect_value(t, relation_cache_put(&rc.subtype, max_fast, max_fast, u8(Relation_Result.Succeeded), state = 2), nil)
	testing.expect_value(t, relation_cache_get(&rc.subtype, max_fast, max_fast, state = 2), u8(Relation_Result.Succeeded))
	testing.expect_value(t, rc.subtype.overflow_count, u32(0))

	testing.expect_value(t, relation_cache_put(&rc.subtype, overflow_id, TYPE_STRING, u8(Relation_Result.Failed)), nil)
	testing.expect_value(t, relation_cache_get(&rc.subtype, overflow_id, TYPE_STRING), u8(Relation_Result.Failed))
	testing.expect_value(t, rc.subtype.overflow_count, u32(1))

	testing.expect_value(t, relation_cache_put_128(&rc.subtype, 0xDEAD_BEEF_1234_5678, 0xCAFE_BABE_8765_4321, u8(Relation_Result.Complexity_Overflow)), nil)
	testing.expect_value(t, relation_cache_get_128(&rc.subtype, 0xDEAD_BEEF_1234_5678, 0xCAFE_BABE_8765_4321), u8(Relation_Result.Complexity_Overflow))

	// Scale test: 10,000 inserts across multiple resizes.
	c: Relation_Cache
	relation_cache_init(&c, context.allocator)
	defer relation_cache_destroy(&c)

	for i in u32(1) ..= u32(10_000) {
		res := u8(Relation_Result.Succeeded) if (i & 1) == 0 else u8(Relation_Result.Failed)
		state := u8(i & 3)
		err := relation_cache_put(&c, Type_Id(i), Type_Id(i * 3 + 7), res, state)
		testing.expect_value(t, err, nil)
	}
	testing.expect_value(t, c.count, u32(10_000))
	for i in u32(1) ..= u32(10_000) {
		expected := u8(Relation_Result.Succeeded) if (i & 1) == 0 else u8(Relation_Result.Failed)
		state := u8(i & 3)
		actual := relation_cache_get(&c, Type_Id(i), Type_Id(i * 3 + 7), state)
		testing.expect_value(t, actual, expected)
	}

	relation_cache_clear(&c)
	testing.expect_value(t, c.count, u32(0))
	testing.expect_value(t, relation_cache_get(&c, Type_Id(1), Type_Id(10), 1), u8(0))
}

@(test)
test_printer_all_kinds_and_cycles :: proc(t: ^testing.T) {
	it: str.Interner
	testing.expect_value(t, str.interner_init(&it, {}, context.allocator), nil)
	defer str.interner_destroy(&it)

	s: Type_Store
	testing.expect_value(t, store_init(&s, context.allocator, context.allocator), nil)
	defer store_destroy(&s)

	check_str :: proc(t: ^testing.T, s: ^Type_Store, it: ^str.Interner, id: Type_Id, expected: string, max_depth: int = 8) {
		got := type_to_string(s, it, id, context.allocator, max_depth)
		defer delete(got, context.allocator)
		testing.expect_value(t, got, expected)
	}

	// Intrinsics & literals.
	check_str(t, &s, &it, TYPE_STRING, "string")
	check_str(t, &s, &it, TYPE_NEVER, "never")
	check_str(t, &s, &it, TYPE_UNKNOWN, "unknown")
	check_str(t, &s, &it, TYPE_EMPTY_OBJECT, "{}")
	check_str(t, &s, &it, TYPE_NON_PRIMITIVE_OBJECT, "object")
	check_str(t, &s, &it, TYPE_TRUE, "true")
	check_str(t, &s, &it, TYPE_FALSE, "false")

	atom_hi, _ := str.interner_intern_slice(&it, "hi\n\"x\"")
	lit_hi, _ := make_string_literal(&s, atom_hi, "hi\n\"x\"")
	check_str(t, &s, &it, lit_hi, "\"hi\\n\\\"x\\\"\"")

	lit_42, _ := make_number_literal(&s, 42)
	check_str(t, &s, &it, lit_42, "42")
	lit_neg, _ := make_number_literal(&s, -3.5)
	check_str(t, &s, &it, lit_neg, "-3.5")

	atom_big, _ := str.interner_intern_slice(&it, "99")
	lit_big, _ := make_bigint_literal(&s, atom_big, "99")
	check_str(t, &s, &it, lit_big, "99n")

	uniq_sym, _ := make_unique_symbol(&s, atom_hi, binder.Symbol_Id(5))
	check_str(t, &s, &it, uniq_sym, "unique symbol")

	// Function object & parenthesization inside Array<T> and Intersection.
	atom_x, _ := str.interner_intern_slice(&it, "x")
	fn_obj, _ := make_object_type(&s, {.Anonymous})
	fn_sig_id, _ := store_add_signature(&s, Signature{
		params      = []Param_Info{{name = atom_x, type_id = TYPE_NUMBER}},
		return_type = TYPE_VOID,
	})
	_ = object_add_call_sig(&s, fn_obj, fn_sig_id)
	check_str(t, &s, &it, fn_obj, "(x: number) => void")

	atom_array, _ := str.interner_intern_slice(&it, "Array")
	arr_target, _ := make_object_type(&s, {.Interface}, binder.Symbol_Id(100), atom_array)
	u_sn, _ := make_union2(&s, TYPE_STRING, TYPE_NUMBER)
	arr_union, _ := make_type_reference(&s, arr_target, []Type_Id{u_sn})
	arr_fn, _ := make_type_reference(&s, arr_target, []Type_Id{fn_obj})
	check_str(t, &s, &it, arr_union, "(string | number)[]")
	check_str(t, &s, &it, arr_fn, "((x: number) => void)[]")

	// Anonymous object with props & intersection parenthesizing union.
	atom_id, _ := str.interner_intern_slice(&it, "id")
	atom_opt, _ := str.interner_intern_slice(&it, "tag")
	obj_lit, _ := make_object_type(&s, {.Object_Literal})
	_ = object_add_prop(&s, obj_lit, Prop_Info{name = atom_id, type_id = TYPE_NUMBER, flags = {.Readonly}})
	_ = object_add_prop(&s, obj_lit, Prop_Info{name = atom_opt, type_id = TYPE_STRING, flags = {.Optional}})
	check_str(t, &s, &it, obj_lit, "{ readonly id: number; tag?: string }")

	inter_fn_obj, _ := make_intersection2(&s, fn_obj, obj_lit)
	check_str(t, &s, &it, inter_fn_obj, "((x: number) => void) & { readonly id: number; tag?: string }")

	// Tuple with labels, optional, rest, readonly.
	atom_first, _ := str.interner_intern_slice(&it, "first")
	atom_rest, _ := str.interner_intern_slice(&it, "rest")
	tup, _ := make_tuple_type(
		&s,
		[]Type_Id{TYPE_STRING, TYPE_NUMBER},
		[]Tuple_Elem_Flags{{.Required}, {.Rest}},
		[]str.Atom{atom_first, atom_rest},
		true,
	)
	check_str(t, &s, &it, tup, "readonly [first: string, ...rest: number]")

	// Type_Parameter, Index, Indexed_Access, Conditional, Mapped, Template_Literal, String_Mapping, Substitution.
	atom_T, _ := str.interner_intern_slice(&it, "T")
	atom_K, _ := str.interner_intern_slice(&it, "K")
	tp_t, _ := make_type_param(&s, binder.Symbol_Id(200), atom_T)
	tp_k, _ := make_type_param(&s, binder.Symbol_Id(201), atom_K)
	check_str(t, &s, &it, tp_t, "T")

	keyof_t, _ := make_index_type(&s, tp_t)
	check_str(t, &s, &it, keyof_t, "keyof T")

	ia_tk, _ := make_indexed_access_type(&s, tp_t, tp_k)
	check_str(t, &s, &it, ia_tk, "T[K]")

	cond_t, _ := make_conditional_type(&s, Conditional_Data{
		check_type   = tp_t,
		extends_type = TYPE_STRING,
		true_type    = TYPE_TRUE,
		false_type   = TYPE_FALSE,
	})
	check_str(t, &s, &it, cond_t, "T extends string ? true : false")

	mapped_t, _ := make_mapped_type(&s, Mapped_Data{
		type_param      = tp_k,
		constraint_type = keyof_t,
		template_type   = ia_tk,
		readonly_mod    = .Add,
		optional_mod    = .Add,
	})
	check_str(t, &s, &it, mapped_t, "{ readonly [K in keyof T]?: T[K] }")

	tpl_t, _ := make_template_literal_type(&s, []string{"get_", ""}, []Type_Id{tp_t})
	check_str(t, &s, &it, tpl_t, "`get_${T}`")

	sm_t, _ := make_string_mapping_type(&s, .Capitalize, tp_t)
	check_str(t, &s, &it, sm_t, "Capitalize<T>")

	sub_t, _ := make_substitution_type(&s, tp_t, TYPE_STRING, true)
	check_str(t, &s, &it, sub_t, "NoInfer<T>")

	// Type alias preservation via registered symbol name.
	atom_my_alias, _ := str.interner_intern_slice(&it, "MyAlias")
	_ = store_register_symbol_name(&s, binder.Symbol_Id(300), atom_my_alias)
	aliased_union, _ := make_union2(&s, TYPE_STRING, TYPE_BOOLEAN)
	store_header(&s, aliased_union).alias_symbol = binder.Symbol_Id(300)
	check_str(t, &s, &it, aliased_union, "MyAlias")

	// Self-referential recursive anonymous object: MUST terminate cleanly with `...`!
	atom_next, _ := str.interner_intern_slice(&it, "next")
	rec_obj, _ := make_object_type(&s, {.Anonymous})
	_ = object_add_prop(&s, rec_obj, Prop_Info{name = atom_next, type_id = rec_obj})
	check_str(t, &s, &it, rec_obj, "{ next: ... }")

	// Self-referential named interface: prints interface name cleanly!
	atom_node, _ := str.interner_intern_slice(&it, "Node")
	_ = store_register_symbol_name(&s, binder.Symbol_Id(301), atom_node)
	rec_iface, _ := make_object_type(&s, {.Interface}, binder.Symbol_Id(301), atom_node)
	_ = object_add_prop(&s, rec_iface, Prop_Info{name = atom_next, type_id = rec_iface})
	check_str(t, &s, &it, rec_iface, "Node")

	// Huge union truncation (> 24 members).
	huge_members: [30]Type_Id
	for i in 0 ..< 30 {
		huge_members[i], _ = make_number_literal(&s, f64(i))
	}
	huge_u, _ := make_union(&s, huge_members[:])
	huge_str := type_to_string(&s, &it, huge_u, context.allocator)
	defer delete(huge_str, context.allocator)
	testing.expect(t, strings.contains(huge_str, "+6 more"), "huge union should truncate with +6 more")
}

@(test)
test_zero_implicit_context_allocator :: proc(t: ^testing.T) {
	// Prove that every public API uses its explicit allocator and NEVER touches context.allocator.
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), nil)
	defer arena.destroy(&a)
	arena_alloc := arena.allocator(&a)

	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev_alloc

	it: str.Interner
	testing.expect_value(t, str.interner_init(&it, {}, arena_alloc), nil)

	s: Type_Store
	testing.expect_value(t, store_init(&s, arena_alloc, arena_alloc), nil)
	defer store_destroy(&s)

	atom_foo, _ := str.interner_intern_slice(&it, "foo")
	lit_foo, _ := make_string_literal(&s, atom_foo, "foo")
	fresh_foo, _ := make_fresh_literal(&s, lit_foo)
	lit_num, _ := make_number_literal(&s, 3.14)
	u, _ := make_union(&s, []Type_Id{fresh_foo, lit_num, TYPE_UNDEFINED})
	non_null, _ := get_non_nullable_type(&s, u)

	obj, _ := make_object_type(&s, {.Object_Literal})
	for i in 0 ..< 12 {
		_ = object_add_prop(&s, obj, Prop_Info{name = str.Atom(100 + i), type_id = non_null})
	}
	inter, _ := make_intersection2(&s, TYPE_STRING, obj)
	tp, _ := make_type_param(&s, binder.Symbol_Id(1), atom_foo)
	m1, _ := make_simple_mapper(&s, tp, inter)
	m2, _ := make_array_mapper(&s, []Type_Id{tp, TYPE_STRING}, []Type_Id{lit_num, TYPE_BOOLEAN})
	_, _ = merge_mappers(&s, m1, m2)
	_, _ = combine_mappers(&s, m1, m2)
	rels: Relation_Caches
	relation_caches_init(&rels, arena_alloc)
	defer relation_caches_destroy(&rels)
	_ = relation_cache_put(&rels.assignable, inter, TYPE_ANY, u8(Relation_Result.Succeeded))
	_ = relation_cache_get(&rels.assignable, inter, TYPE_ANY)

	printed := type_to_string(&s, &it, inter, arena_alloc)
	testing.expect(t, len(printed) > 0, "printer must succeed under panic context.allocator")
}

@(test)
test_union_complexity_cap_ts2590 :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), nil)
	defer arena.destroy(&a)
	arena_alloc := arena.allocator(&a)

	s: Type_Store
	testing.expect_value(t, store_init(&s, arena_alloc, context.allocator), nil)
	defer store_destroy(&s)

	// 1. Small/normal unions never trip the complexity cap.
	small := [3]Type_Id{TYPE_STRING, TYPE_NUMBER, TYPE_BOOLEAN}
	u_small, err_small := make_union(&s, small[:])
	testing.expect_value(t, err_small, nil)
	testing.expect(t, u_small != TYPE_ERROR, "small union must succeed")
	testing.expect(t, !s.union_complexity_exceeded, "small union must not set union_complexity_exceeded")

	// 2. Direct > MAX_UNION_CONSTITUENTS (100,001 distinct literals) triggers TS2590 guard -> TYPE_ERROR.
	count := MAX_UNION_CONSTITUENTS + 1
	members, m_err := make([]Type_Id, count, arena_alloc)
	testing.expect_value(t, m_err, nil)
	for i in 0 ..< count {
		lit, l_err := make_number_literal(&s, f64(i))
		testing.expect_value(t, l_err, nil)
		members[i] = lit
	}
	u_huge, err_huge := make_union(&s, members)
	testing.expect_value(t, err_huge, nil)
	testing.expect_value(t, u_huge, TYPE_ERROR)
	testing.expect(t, s.union_complexity_exceeded, "exceeding MAX_UNION_CONSTITUENTS must set union_complexity_exceeded")

	// 3. Flattening two large unions whose combined size exceeds MAX_UNION_CONSTITUENTS also trips the guard.
	s.union_complexity_exceeded = false
	half := 60_000
	u_left, l_err := make_union(&s, members[:half])
	testing.expect_value(t, l_err, nil)
	testing.expect(t, u_left != TYPE_ERROR, "60k union must be under cap")
	testing.expect(t, !s.union_complexity_exceeded, "60k union must not trip cap")

	u_right, r_err := make_union(&s, members[count - half : count])
	testing.expect_value(t, r_err, nil)
	testing.expect(t, u_right != TYPE_ERROR, "second 60k union must be under cap")

	u_merged, merge_err := make_union2(&s, u_left, u_right)
	testing.expect_value(t, merge_err, nil)
	testing.expect_value(t, u_merged, TYPE_ERROR)
	testing.expect(t, s.union_complexity_exceeded, "merging two 60k unions (120k flattened) must trip TS2590 guard")
}

@(test)
test_intersection_discriminant_reduction :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), nil)
	defer arena.destroy(&a)
	arena_alloc := arena.allocator(&a)

	it: str.Interner
	testing.expect_value(t, str.interner_init(&it, {}, arena_alloc), nil)

	s: Type_Store
	testing.expect_value(t, store_init(&s, arena_alloc, context.allocator), nil)
	defer store_destroy(&s)

	atom_kind, _ := str.interner_intern_slice(&it, "kind")
	atom_a, _ := str.interner_intern_slice(&it, "a")
	atom_b, _ := str.interner_intern_slice(&it, "b")
	atom_c, _ := str.interner_intern_slice(&it, "c")

	lit_a, _ := make_string_literal(&s, atom_a, "a")
	lit_b, _ := make_string_literal(&s, atom_b, "b")
	lit_c, _ := make_string_literal(&s, atom_c, "c")

	// 1. Conflicting required unit-type discriminants reduce to `TYPE_NEVER`.
	obj_a, _ := make_object_type(&s, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	_ = object_add_prop(&s, obj_a, Prop_Info{name = atom_kind, type_id = lit_a})
	obj_b, _ := make_object_type(&s, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	_ = object_add_prop(&s, obj_b, Prop_Info{name = atom_kind, type_id = lit_b})

	conflict, err1 := make_intersection2(&s, obj_a, obj_b)
	testing.expect_value(t, err1, nil)
	testing.expect_value(t, conflict, TYPE_NEVER)

	// 2. Union of unit types (`'a' | 'b'`) disjoint from `'c'` reduces to `TYPE_NEVER`.
	ab_union, _ := make_union2(&s, lit_a, lit_b)
	obj_ab, _ := make_object_type(&s, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	_ = object_add_prop(&s, obj_ab, Prop_Info{name = atom_kind, type_id = ab_union})
	obj_c, _ := make_object_type(&s, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	_ = object_add_prop(&s, obj_c, Prop_Info{name = atom_kind, type_id = lit_c})

	ab_vs_c, err2 := make_intersection2(&s, obj_ab, obj_c)
	testing.expect_value(t, err2, nil)
	testing.expect_value(t, ab_vs_c, TYPE_NEVER)

	// 3. Overlapping unit union (`'a' | 'b'` vs `'a'`) does NOT reduce to `TYPE_NEVER`.
	ab_vs_a, err3 := make_intersection2(&s, obj_ab, obj_a)
	testing.expect_value(t, err3, nil)
	testing.expect(t, ab_vs_a != TYPE_NEVER, "overlapping discriminant intersection must not collapse to never")

	// 4. Both optional (`{ kind?: 'a' } & { kind?: 'b' }`) is inhabited by `{}` -> NOT `TYPE_NEVER`.
	opt_a, _ := make_object_type(&s, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	_ = object_add_prop(&s, opt_a, Prop_Info{name = atom_kind, type_id = lit_a, flags = {.Optional}})
	opt_b, _ := make_object_type(&s, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	_ = object_add_prop(&s, opt_b, Prop_Info{name = atom_kind, type_id = lit_b, flags = {.Optional}})

	opt_both, err4 := make_intersection2(&s, opt_a, opt_b)
	testing.expect_value(t, err4, nil)
	testing.expect(t, opt_both != TYPE_NEVER, "two optional conflicting discriminants are inhabited by {}")

	// 5. Required `'a'` vs optional `'b'` cannot match -> reduces to `TYPE_NEVER`.
	req_vs_opt, err5 := make_intersection2(&s, obj_a, opt_b)
	testing.expect_value(t, err5, nil)
	testing.expect_value(t, req_vs_opt, TYPE_NEVER)

	// 6. TS 3.9+ rule: non-unit `{ kind: string } & { kind: number }` does NOT reduce to `TYPE_NEVER`.
	obj_str, _ := make_object_type(&s, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	_ = object_add_prop(&s, obj_str, Prop_Info{name = atom_kind, type_id = TYPE_STRING})
	obj_num, _ := make_object_type(&s, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	_ = object_add_prop(&s, obj_num, Prop_Info{name = atom_kind, type_id = TYPE_NUMBER})

	str_vs_num, err6 := make_intersection2(&s, obj_str, obj_num)
	testing.expect_value(t, err6, nil)
	testing.expect(t, str_vs_num != TYPE_NEVER, "non-unit string/number property intersection must not collapse to never")

	// 7. Unit literal vs `{}` or branded object type does NOT collapse to `TYPE_NEVER`,
	//    while `null`/`undefined` vs `{}` and unit literal vs `object` DO collapse to `TYPE_NEVER`.
	atom_id, _ := str.interner_intern_slice(&it, "id")
	atom_brand, _ := str.interner_intern_slice(&it, "__brand")
	lit_home, _ := make_string_literal(&s, atom_a, "home")
	lit_route, _ := make_string_literal(&s, atom_b, "Route")

	obj_id_home, _ := make_object_type(&s, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	_ = object_add_prop(&s, obj_id_home, Prop_Info{name = atom_id, type_id = lit_home})

	obj_id_empty, _ := make_object_type(&s, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	_ = object_add_prop(&s, obj_id_empty, Prop_Info{name = atom_id, type_id = TYPE_EMPTY_OBJECT})

	brand_obj, _ := make_object_type(&s, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	_ = object_add_prop(&s, brand_obj, Prop_Info{name = atom_brand, type_id = lit_route, flags = {.Readonly}})
	obj_id_brand, _ := make_object_type(&s, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	_ = object_add_prop(&s, obj_id_brand, Prop_Info{name = atom_id, type_id = brand_obj})

	obj_id_null, _ := make_object_type(&s, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	_ = object_add_prop(&s, obj_id_null, Prop_Info{name = atom_id, type_id = TYPE_NULL})

	obj_id_nonprim, _ := make_object_type(&s, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	_ = object_add_prop(&s, obj_id_nonprim, Prop_Info{name = atom_id, type_id = TYPE_NON_PRIMITIVE_OBJECT})

	home_vs_empty, err7 := make_intersection2(&s, obj_id_home, obj_id_empty)
	testing.expect_value(t, err7, nil)
	testing.expect(t, home_vs_empty != TYPE_NEVER, "{ id: 'home' } & { id: {} } must not collapse to never")

	home_vs_brand, err8 := make_intersection2(&s, obj_id_home, obj_id_brand)
	testing.expect_value(t, err8, nil)
	testing.expect(t, home_vs_brand != TYPE_NEVER, "{ id: 'home' } & { id: Brand } must not collapse to never")

	null_vs_empty, err9 := make_intersection2(&s, obj_id_null, obj_id_empty)
	testing.expect_value(t, err9, nil)
	testing.expect_value(t, null_vs_empty, TYPE_NEVER)

	home_vs_nonprim, err10 := make_intersection2(&s, obj_id_home, obj_id_nonprim)
	testing.expect_value(t, err10, nil)
	testing.expect_value(t, home_vs_nonprim, TYPE_NEVER)
}

@(test)
test_inline_singleton_type_list_pointer_stability :: proc(t: ^testing.T) {
	// Exercise BOTH tracking allocator (arena_supports_free == true) and real bump arena (false).
	for use_bump in ([2]bool{false, true}) {
		a: arena.Arena
		if use_bump {
			testing.expect_value(t, arena.init(&a), nil)
		}
		defer if use_bump {
			arena.destroy(&a)
		}
		a_alloc := arena.allocator(&a) if use_bump else context.allocator

		s: Type_Store
		testing.expect_value(t, store_init(&s, a_alloc, context.allocator), nil)
		defer store_destroy(&s)

		// Empty list -> TYPE_LIST_NONE.
		empty_id, empty_err := intern_type_list(&s, nil)
		testing.expect_value(t, empty_err, nil)
		testing.expect_value(t, empty_id, TYPE_LIST_NONE)
		testing.expect_value(t, store_type_list_len(&s, empty_id), 0)
		testing.expect_value(t, store_type_list_at(&s, empty_id, 0), TYPE_NONE)

		// Inline 1-element list sets bit 31 and bypasses short_table completely.
		id_none, e0 := intern_type_list(&s, []Type_Id{TYPE_NONE})
		id_str, e1 := intern_type_list(&s, []Type_Id{TYPE_STRING})
		id_str2, e2 := intern_type_list(&s, []Type_Id{TYPE_STRING})
		testing.expect_value(t, e0, nil)
		testing.expect_value(t, e1, nil)
		testing.expect_value(t, e2, nil)
		testing.expect(t, id_none != TYPE_LIST_NONE, "[TYPE_NONE] must be distinct from TYPE_LIST_NONE")
		testing.expect(t, (u32(id_none) & TYPE_LIST_INLINE_BIT) != 0, "1-elem list must set TYPE_LIST_INLINE_BIT")
		testing.expect(t, (u32(id_str) & TYPE_LIST_INLINE_BIT) != 0, "1-elem list must set TYPE_LIST_INLINE_BIT")
		testing.expect_value(t, id_str, id_str2)
		testing.expect_value(t, s.type_lists.short_count, u32(0))

		// Hold raw pointer to the first singleton slice BEFORE growing across > 4 slabs (4,500+ types)!
		s_str_before := store_type_list(&s, id_str)
		testing.expect_value(t, len(s_str_before), 1)
		testing.expect_value(t, s_str_before[0], TYPE_STRING)
		ptr_before := raw_data(s_str_before)

		// Allocate 4,500 dynamic literal types and intern 1-element lists spanning slabs 0..4.
		ids, ids_err := make([]Type_List_Id, 4500, context.allocator)
		testing.expect_value(t, ids_err, nil)
		defer delete(ids, context.allocator)
		lits, lits_err := make([]Type_Id, 4500, context.allocator)
		testing.expect_value(t, lits_err, nil)
		defer delete(lits, context.allocator)

		for i in 0 ..< 4500 {
			lit, l_err := make_number_literal(&s, f64(i))
			testing.expect_value(t, l_err, nil)
			lits[i] = lit
			lid, i_err := intern_type_list(&s, []Type_Id{lit})
			testing.expect_value(t, i_err, nil)
			testing.expect(t, (u32(lid) & TYPE_LIST_INLINE_BIT) != 0, "dynamic 1-elem list must be inline")
			ids[i] = lid
		}
		testing.expect(t, len(s.type_lists.singleton_slabs) >= 5, "should span >= 5 1024-entry slabs")
		testing.expect_value(t, s.type_lists.short_count, u32(0))

		// Original slice pointer MUST remain 100% stable and readable after multi-slab growth!
		s_str_after := store_type_list(&s, id_str)
		testing.expect_value(t, raw_data(s_str_after), ptr_before)
		testing.expect_value(t, s_str_before[0], TYPE_STRING)

		// Verify store_type_list, store_type_list_len, and store_type_list_at across slab boundaries.
		for idx in ([5]int{0, 1000, 1023, 1024, 4499}) {
			sl := store_type_list(&s, ids[idx])
			testing.expect_value(t, len(sl), 1)
			testing.expect_value(t, sl[0], lits[idx])
			testing.expect_value(t, store_type_list_len(&s, ids[idx]), 1)
			testing.expect_value(t, store_type_list_at(&s, ids[idx], 0), lits[idx])
			testing.expect_value(t, store_type_list_at(&s, ids[idx], 1), TYPE_NONE)
			testing.expect_value(t, store_type_list_at(&s, ids[idx], -1), TYPE_NONE)
		}

		// Verify multi-element lists (len 2, 3, 4) still dedup cleanly and never collide with inline IDs.
		l2, e_l2 := intern_type_list(&s, []Type_Id{TYPE_STRING, TYPE_NONE})
		l4, e_l4 := intern_type_list(&s, []Type_Id{TYPE_STRING, TYPE_NUMBER, TYPE_BOOLEAN, TYPE_BIGINT})
		testing.expect_value(t, e_l2, nil)
		testing.expect_value(t, e_l4, nil)
		testing.expect(t, l2 != id_str, "[string, TYPE_NONE] must not collide with inline [string]")
		testing.expect(t, (u32(l2) & TYPE_LIST_INLINE_BIT) == 0, "2-elem list must not set inline bit")
		testing.expect_value(t, store_type_list_len(&s, l2), 2)
		testing.expect_value(t, store_type_list_at(&s, l2, 1), TYPE_NONE)
		testing.expect_value(t, store_type_list_len(&s, l4), 4)
		testing.expect_value(t, store_type_list_at(&s, l4, 3), TYPE_BIGINT)
		testing.expect_value(t, store_type_list_at(&s, l4, 4), TYPE_NONE)
	}
}

@(test)
test_paged_pool_pointer_stability_and_uaf_torture :: proc(t: ^testing.T) {
	// 1. Direct Paged_Pool stress test across many chunk boundaries (SHIFT = 6 => 64 elements/chunk).
	{
		Pool_Item :: struct {
			idx:   u32,
			tag:   u64,
			extra: [3]u32,
		}
		p: Paged_Pool(Pool_Item, 6)
		paged_pool_init(&p, context.allocator)
		defer paged_pool_destroy(&p)

		// Empty sparse pool allocates 0 bytes!
		testing.expect_value(t, paged_pool_len(&p), 0)
		testing.expect_value(t, paged_pool_bytes(&p), uint(0))

		const_count :: 5120 // 80 chunks!
		ptrs, p_err := make([]^Pool_Item, const_count, context.allocator)
		testing.expect_value(t, p_err, nil)
		defer delete(ptrs, context.allocator)

		for i in 0 ..< const_count {
			idx, err := paged_pool_append(&p, Pool_Item{
				idx   = u32(i),
				tag   = u64(i) * 0x9E37_79B9_7F4A_7C15,
				extra = {u32(i + 1), u32(i + 2), u32(i + 3)},
			})
			testing.expect_value(t, err, nil)
			testing.expect_value(t, idx, i)
			ptrs[i] = paged_pool_get(&p, i)
		}

		testing.expect_value(t, paged_pool_len(&p), const_count)
		testing.expect_value(t, int(p.chunks_len), 80)
		testing.expect(t, paged_pool_bytes(&p) >= uint(const_count) * size_of(Pool_Item), "paged_pool_bytes must cover live chunks")

		// Every single captured pointer from chunk 0..79 MUST remain identical in address and value!
		for i in 0 ..< const_count {
			cur := paged_pool_get(&p, i)
			testing.expect_value(t, ptrs[i], cur)
			testing.expect_value(t, ptrs[i].idx, u32(i))
			testing.expect_value(t, ptrs[i].tag, u64(i) * 0x9E37_79B9_7F4A_7C15)
			testing.expect_value(t, ptrs[i].extra[2], u32(i + 3))
		}
	}

	// 2. Full Type_Store pointer-stability torture test across 5,000+ appends for
	//    Type_Header, Object_Type_Data, Structured_Members, Intersection_Data, Union_Data, Signature, Type_Mapper.
	//    Tests BOTH tracking allocator and real bump arena (works cleanly under GLIBC_TUNABLES=glibc.malloc.mmap_threshold=64 + ASan).
	for use_bump in ([2]bool{false, true}) {
		a: arena.Arena
		if use_bump {
			testing.expect_value(t, arena.init(&a), nil)
		}
		defer if use_bump {
			arena.destroy(&a)
		}
		a_alloc := arena.allocator(&a) if use_bump else context.allocator

		s: Type_Store
		testing.expect_value(t, store_init(&s, a_alloc, context.allocator), nil)
		defer store_destroy(&s)

		// Capture pointers BEFORE massive growth across dozens of chunk boundaries!
		obj0_id, o0_err := make_object_type(&s, {.Anonymous, .Members_Resolved}, binder.Symbol_Id(42), str.Atom(7))
		testing.expect_value(t, o0_err, nil)
		testing.expect_value(t, object_add_prop(&s, obj0_id, Prop_Info{name = str.Atom(99), type_id = TYPE_STRING}), nil)

		obj1_id, o1_err := make_object_type(&s, {.Interface}, binder.Symbol_Id(43), str.Atom(8))
		testing.expect_value(t, o1_err, nil)

		inter0_id, i0_err := make_intersection2(&s, obj0_id, obj1_id)
		testing.expect_value(t, i0_err, nil)

		union0_id, u0_err := make_union2(&s, obj0_id, TYPE_STRING)
		testing.expect_value(t, u0_err, nil)

		sig0_id, sig0_err := store_add_signature(&s, Signature{
			return_type = obj0_id,
			params      = []Param_Info{{name = str.Atom(5), type_id = TYPE_NUMBER}},
		})
		testing.expect_value(t, sig0_err, nil)

		tp0_id, tp0_err := make_type_param(&s, binder.Symbol_Id(77), str.Atom(12))
		testing.expect_value(t, tp0_err, nil)
		mapper0_id, m0_err := make_simple_mapper(&s, tp0_id, TYPE_BOOLEAN)
		testing.expect_value(t, m0_err, nil)

		h0_ptr := store_header(&s, obj0_id)
		obj0_ptr := store_object(&s, obj0_id)
		mem0_ptr := object_members(&s, obj0_ptr)
		inter0_ptr := store_intersection(&s, inter0_id)
		union0_ptr := store_union(&s, union0_id)
		sig0_ptr := store_signature(&s, sig0_id)
		mapper0_ptr := store_mapper(&s, mapper0_id)

		testing.expect(
			t,
			h0_ptr != nil && obj0_ptr != nil && mem0_ptr != nil && inter0_ptr != nil &&
			union0_ptr != nil && sig0_ptr != nil && mapper0_ptr != nil,
			"all initial Type_Store pointers must be non-nil",
		)

		// Append 5,500+ entries into every major pool (crossing > 10-80 chunk boundaries each!).
		for i in 0 ..< 5500 {
			oid, oe := make_object_type(&s, {.Anonymous}, binder.Symbol_Id(1000 + i), str.Atom(200 + i))
			testing.expect_value(t, oe, nil)
			if i < 600 {
				testing.expect_value(t, object_add_prop(&s, oid, Prop_Info{name = str.Atom(300 + i), type_id = TYPE_NUMBER}), nil)
			}
			_, ie := make_intersection2(&s, oid, obj1_id)
			testing.expect_value(t, ie, nil)
			_, ue := make_union2(&s, oid, TYPE_NUMBER)
			testing.expect_value(t, ue, nil)
			_, se := store_add_signature(&s, Signature{return_type = oid})
			testing.expect_value(t, se, nil)
			if i < 600 {
				_, me := make_simple_mapper(&s, tp0_id, oid)
				testing.expect_value(t, me, nil)
			}
		}

		testing.expect(t, store_type_count(&s) > 16_000, "headers pool should grow past 30+ chunks")
		testing.expect(t, store_object_count(&s) > 5_500, "objects pool should grow past 20+ chunks")
		testing.expect(t, store_sig_count(&s) > 5_500, "signatures pool should grow past 20+ chunks")
		testing.expect(t, store_mapper_count(&s) > 600, "mappers pool should grow past 2+ chunks")

		// Assert EVERY captured original pointer still has the EXACT same address AND intact data!
		testing.expect_value(t, h0_ptr, store_header(&s, obj0_id))
		testing.expect_value(t, h0_ptr.symbol, binder.Symbol_Id(42))
		testing.expect_value(t, h0_ptr.kind, Type_Kind.Object)

		testing.expect_value(t, obj0_ptr, store_object(&s, obj0_id))
		testing.expect_value(t, obj0_ptr.name, str.Atom(7))

		testing.expect_value(t, mem0_ptr, object_members(&s, obj0_ptr))
		testing.expect_value(t, len(mem0_ptr.props), 1)
		testing.expect_value(t, mem0_ptr.props[0].name, str.Atom(99))
		testing.expect_value(t, mem0_ptr.props[0].type_id, TYPE_STRING)

		testing.expect_value(t, inter0_ptr, store_intersection(&s, inter0_id))
		testing.expect_value(t, len(inter0_ptr.types), 2)
		testing.expect_value(t, inter0_ptr.types[0], obj0_id)
		testing.expect_value(t, inter0_ptr.types[1], obj1_id)

		testing.expect_value(t, union0_ptr, store_union(&s, union0_id))
		testing.expect_value(t, len(union0_ptr.types), 2)

		testing.expect_value(t, sig0_ptr, store_signature(&s, sig0_id))
		testing.expect_value(t, sig0_ptr.return_type, obj0_id)
		testing.expect_value(t, len(sig0_ptr.params), 1)
		testing.expect_value(t, sig0_ptr.params[0].type_id, TYPE_NUMBER)

		testing.expect_value(t, mapper0_ptr, store_mapper(&s, mapper0_id))
		testing.expect_value(t, mapper0_ptr.kind, Mapper_Kind.Simple)
		testing.expect_value(t, Type_Id(mapper0_ptr.a), tp0_id)
		testing.expect_value(t, Type_Id(mapper0_ptr.b), TYPE_BOOLEAN)
	}
}

@(test)
test_intersection_union_distribution_complexity_cap :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), nil)
	defer arena.destroy(&a)
	arena_alloc := arena.allocator(&a)

	s: Type_Store
	testing.expect_value(t, store_init(&s, arena_alloc, context.allocator), nil)
	defer store_destroy(&s)

	// Build 5 disjoint 10-member unions of distinct object types: 10^5 == 100,000 == MAX_UNION_CONSTITUENTS.
	unions: [5]Type_Id
	for ui in 0 ..< 5 {
		members: [10]Type_Id
		for mi in 0 ..< 10 {
			oid, oerr := make_object_type(&s, {.Anonymous, .Members_Resolved, .Base_Types_Resolved}, binder.Symbol_Id(ui * 100 + mi + 1))
			testing.expect_value(t, oerr, nil)
			members[mi] = oid
		}
		u, uerr := make_union(&s, members[:])
		testing.expect_value(t, uerr, nil)
		unions[ui] = u
	}

	// 1. 3 unions -> product 1,000 <= MAX_INTERSECTION_DISTRIBUTION (1024): distributes without error.
	inter3, err3 := make_intersection(&s, unions[:3])
	testing.expect_value(t, err3, nil)
	testing.expect(t, !s.union_complexity_exceeded)
	testing.expect_value(t, store_kind(&s, inter3), Type_Kind.Union)

	// 2. 4 unions -> product 10,000 (between 1024 and 100,000): skips distribution, keeps intersection, no TS2590.
	inter4, err4 := make_intersection(&s, unions[:4])
	testing.expect_value(t, err4, nil)
	testing.expect(t, !s.union_complexity_exceeded)
	testing.expect_value(t, store_kind(&s, inter4), Type_Kind.Intersection)

	// 3. 5 unions -> product 100,000 >= MAX_UNION_CONSTITUENTS: sets union_complexity_exceeded and returns TYPE_ERROR.
	inter5, err5 := make_intersection(&s, unions[:5])
	testing.expect_value(t, err5, nil)
	testing.expect_value(t, inter5, TYPE_ERROR)
	testing.expect(t, s.union_complexity_exceeded, "10^5 intersection cross-product must trigger TS2590 cap")

	// 4. Left-associative `(U1 & U2 & U3 & U4) & U5` also flattens and triggers the 100,000 cap.
	s.union_complexity_exceeded = false
	inter_step, err_step := make_intersection2(&s, inter4, unions[4])
	testing.expect_value(t, err_step, nil)
	testing.expect_value(t, inter_step, TYPE_ERROR)
	testing.expect(t, s.union_complexity_exceeded, "chained intersection reaching 10^5 must trigger TS2590 cap")
}

@(test)
test_fc1_tuple_cap_intersection_cap_unique_sym_dedup_and_boolean_unit_reduction :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), nil)
	defer arena.destroy(&a)
	arena_alloc := arena.allocator(&a)

	s: Type_Store
	testing.expect_value(t, store_init(&s, arena_alloc, context.allocator), nil)
	defer store_destroy(&s)

	// 1. P0-2: MAX_TUPLE_ELEMENTS cap.
	{
		elems := make([]Type_Id, MAX_TUPLE_ELEMENTS + 1, context.allocator)
		defer delete(elems, context.allocator)
		for i in 0 ..< len(elems) {
			elems[i] = TYPE_NUMBER
		}
		ok_tup, ok_err := make_tuple_type(&s, elems[:MAX_TUPLE_ELEMENTS])
		testing.expect_value(t, ok_err, nil)
		testing.expect(t, ok_tup != TYPE_ERROR && !s.union_complexity_exceeded, "MAX_TUPLE_ELEMENTS must succeed")

		bad_tup, bad_err := make_tuple_type(&s, elems[:])
		testing.expect_value(t, bad_err, nil)
		testing.expect_value(t, bad_tup, TYPE_ERROR)
		testing.expect(t, s.union_complexity_exceeded, "exceeding MAX_TUPLE_ELEMENTS must set union_complexity_exceeded")
		s.union_complexity_exceeded = false
	}

	// 2. P1-3: MAX_INTERSECTION_CONSTITUENTS cap + hash-set dedup when len(items) > 64.
	{
		// > 64 items with duplicates: verify order-preserving hash-set dedup.
		objs := make([]Type_Id, 80, context.allocator)
		defer delete(objs, context.allocator)
		for i in 0 ..< len(objs) {
			oid, oerr := make_object_type(&s, {.Anonymous, .Members_Resolved, .Base_Types_Resolved}, binder.Symbol_Id(5000 + i))
			testing.expect_value(t, oerr, nil)
			objs[i] = oid
		}
		with_dups := make([]Type_Id, 160, context.allocator)
		defer delete(with_dups, context.allocator)
		for i in 0 ..< 80 {
			with_dups[i] = objs[i]
			with_dups[80 + i] = objs[i]
		}
		dedup_inter, derr := make_intersection(&s, with_dups)
		testing.expect_value(t, derr, nil)
		testing.expect(t, !s.union_complexity_exceeded)
		testing.expect_value(t, store_kind(&s, dedup_inter), Type_Kind.Intersection)
		idata := store_intersection(&s, dedup_inter)
		testing.expect(t, idata != nil && len(idata.types) == 80, "hash-set dedup must collapse 160 -> 80")
		if idata != nil && len(idata.types) == 80 {
			testing.expect_value(t, idata.types[0], objs[0])
			testing.expect_value(t, idata.types[79], objs[79])
		}

		// Exceeding MAX_INTERSECTION_CONSTITUENTS returns TYPE_ERROR and sets complexity flag.
		huge := make([]Type_Id, MAX_INTERSECTION_CONSTITUENTS + 1, context.allocator)
		defer delete(huge, context.allocator)
		for i in 0 ..< len(huge) {
			oid, oerr := make_object_type(&s, {.Anonymous, .Members_Resolved, .Base_Types_Resolved}, binder.Symbol_Id(10_000 + i))
			testing.expect_value(t, oerr, nil)
			huge[i] = oid
		}
		cap_inter, cerr := make_intersection(&s, huge)
		testing.expect_value(t, cerr, nil)
		testing.expect_value(t, cap_inter, TYPE_ERROR)
		testing.expect(t, s.union_complexity_exceeded, "exceeding MAX_INTERSECTION_CONSTITUENTS must set union_complexity_exceeded")
		s.union_complexity_exceeded = false
	}

	// 3. RC-5: unique symbol dedup by declaring Symbol_Id.
	{
		u1, e1 := make_unique_symbol(&s, str.Atom(101), binder.Symbol_Id(42))
		u2, e2 := make_unique_symbol(&s, str.Atom(101), binder.Symbol_Id(42))
		u3, e3 := make_unique_symbol(&s, str.Atom(101), binder.Symbol_Id(43))
		u4, e4 := make_unique_symbol(&s, str.Atom(101), binder.SYMBOL_ID_NONE)
		u5, e5 := make_unique_symbol(&s, str.Atom(101), binder.SYMBOL_ID_NONE)
		testing.expect_value(t, e1, nil)
		testing.expect_value(t, e2, nil)
		testing.expect_value(t, e3, nil)
		testing.expect_value(t, e4, nil)
		testing.expect_value(t, e5, nil)
		testing.expect_value(t, u1, u2)
		testing.expect(t, u1 != u3, "distinct symbols must produce distinct unique symbols")
		testing.expect(t, u4 != u5, "SYMBOL_ID_NONE must still mint fresh unique symbols")
	}

	// 4. Cluster 6: TYPE_BOOLEAN recognized as unit union (`true | false`) in object intersection reduction.
	{
		global_atom := str.Atom(777)
		make_obj_with_prop :: proc(s: ^Type_Store, prop_name: str.Atom, prop_t: Type_Id) -> Type_Id {
			oid, _ := make_object_type(s, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
			_ = object_add_prop(s, oid, Prop_Info{name = prop_name, type_id = prop_t})
			return oid
		}

		obj_str := make_obj_with_prop(&s, global_atom, TYPE_STRING)
		obj_bool := make_obj_with_prop(&s, global_atom, TYPE_BOOLEAN)
		obj_true := make_obj_with_prop(&s, global_atom, TYPE_TRUE)
		obj_num := make_obj_with_prop(&s, global_atom, TYPE_NUMBER)
		lit_a, _ := make_string_literal(&s, str.Atom(888), "a")
		bool_or_a, _ := make_union2(&s, TYPE_BOOLEAN, lit_a)
		obj_bool_or_a := make_obj_with_prop(&s, global_atom, bool_or_a)

		// `{ global: string } & { global: boolean }` -> `never`
		i_disjoint, err1 := make_intersection2(&s, obj_str, obj_bool)
		testing.expect_value(t, err1, nil)
		testing.expect_value(t, i_disjoint, TYPE_NEVER)

		// `{ global: boolean } & { global: true }` -> NOT `never` (`true` overlaps `boolean`)
		i_overlap, err2 := make_intersection2(&s, obj_bool, obj_true)
		testing.expect_value(t, err2, nil)
		testing.expect(t, i_overlap != TYPE_NEVER, "{ global: boolean } & { global: true } must NOT reduce to never")

		// `{ global: boolean | "a" } & { global: number }` -> `never`
		i_u_disjoint, err3 := make_intersection2(&s, obj_bool_or_a, obj_num)
		testing.expect_value(t, err3, nil)
		testing.expect_value(t, i_u_disjoint, TYPE_NEVER)

		// `{ global: boolean | "a" } & { global: string }` -> NOT `never` ("a" overlaps string)
		i_u_overlap, err4 := make_intersection2(&s, obj_bool_or_a, obj_str)
		testing.expect_value(t, err4, nil)
		testing.expect(t, i_u_overlap != TYPE_NEVER, "{ global: boolean | \"a\" } & { global: string } must NOT reduce to never")
	}

	// 5. RT-1: MAX_TEMPLATE_LITERAL_PLACEHOLDERS (512) cap.
	{
		texts_ok := make([]string, MAX_TEMPLATE_LITERAL_PLACEHOLDERS + 1, context.allocator)
		types_ok := make([]Type_Id, MAX_TEMPLATE_LITERAL_PLACEHOLDERS, context.allocator)
		defer {
			delete(texts_ok, context.allocator)
			delete(types_ok, context.allocator)
		}
		for i in 0 ..< MAX_TEMPLATE_LITERAL_PLACEHOLDERS {
			types_ok[i] = TYPE_NUMBER if (i & 1) == 0 else TYPE_BIGINT
		}
		ok_tpl, ok_err := make_template_literal_type(&s, texts_ok, types_ok)
		testing.expect_value(t, ok_err, nil)
		testing.expect(t, ok_tpl != TYPE_ERROR && !s.union_complexity_exceeded, "512 placeholders must succeed")

		texts_bad := make([]string, MAX_TEMPLATE_LITERAL_PLACEHOLDERS + 2, context.allocator)
		types_bad := make([]Type_Id, MAX_TEMPLATE_LITERAL_PLACEHOLDERS + 1, context.allocator)
		defer {
			delete(texts_bad, context.allocator)
			delete(types_bad, context.allocator)
		}
		for i in 0 ..< MAX_TEMPLATE_LITERAL_PLACEHOLDERS + 1 {
			types_bad[i] = TYPE_NUMBER if (i & 1) == 0 else TYPE_BIGINT
		}
		bad_tpl, bad_err := make_template_literal_type(&s, texts_bad, types_bad)
		testing.expect_value(t, bad_err, nil)
		testing.expect_value(t, bad_tpl, TYPE_ERROR)
		testing.expect(t, s.union_complexity_exceeded, "exceeding MAX_TEMPLATE_LITERAL_PLACEHOLDERS must set union_complexity_exceeded")
		s.union_complexity_exceeded = false
	}
}

@(test)
test_printer_lazy_callable_unions_and_recursive_callables :: proc(t: ^testing.T) {
	it: str.Interner
	testing.expect_value(t, str.interner_init(&it, {}, context.allocator), nil)
	defer str.interner_destroy(&it)

	s: Type_Store
	testing.expect_value(t, store_init(&s, context.allocator, context.allocator), nil)
	defer store_destroy(&s)

	check_str :: proc(t: ^testing.T, s: ^Type_Store, it: ^str.Interner, id: Type_Id, expected: string, max_depth: int = 8) {
		got := type_to_string(s, it, id, context.allocator, max_depth)
		defer delete(got, context.allocator)
		testing.expect_value(t, got, expected)
	}

	atom_S, _ := str.interner_intern_slice(&it, "S")
	atom_A, _ := str.interner_intern_slice(&it, "A")
	atom_P, _ := str.interner_intern_slice(&it, "P")
	atom_T, _ := str.interner_intern_slice(&it, "T")
	atom_User, _ := str.interner_intern_slice(&it, "User")
	atom_prevState, _ := str.interner_intern_slice(&it, "prevState")
	atom_value, _ := str.interner_intern_slice(&it, "value")
	atom_props, _ := str.interner_intern_slice(&it, "props")
	atom_ReactNode, _ := str.interner_intern_slice(&it, "ReactNode")
	atom_ReactElement, _ := str.interner_intern_slice(&it, "ReactElement")
	atom_Component, _ := str.interner_intern_slice(&it, "Component")
	atom_Array, _ := str.interner_intern_slice(&it, "Array")
	atom_x, _ := str.interner_intern_slice(&it, "x")

	tp_S, _ := make_type_param(&s, binder.Symbol_Id(500), atom_S)
	tp_A, _ := make_type_param(&s, binder.Symbol_Id(501), atom_A)
	tp_P, _ := make_type_param(&s, binder.Symbol_Id(502), atom_P)
	tp_T, _ := make_type_param(&s, binder.Symbol_Id(503), atom_T)

	// 1. Dispatch<SetStateAction<User | null>> with unresolved lazy `.Instantiated` anonymous shells.
	_ = store_register_symbol_name(&s, binder.Symbol_Id(510), atom_User)
	user_t, _ := make_object_type(&s, {.Interface, .Members_Resolved, .Base_Types_Resolved}, binder.Symbol_Id(510), atom_User)
	user_or_null, _ := make_union2(&s, user_t, TYPE_NULL)

	// Template: `(prevState: S) => S`
	set_state_fn_tpl, _ := make_object_type(&s, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	set_state_sig, _ := store_add_signature(&s, Signature{
		params      = []Param_Info{{name = atom_prevState, type_id = tp_S}},
		return_type = tp_S,
	})
	_ = object_add_call_sig(&s, set_state_fn_tpl, set_state_sig)

	// Lazy instantiated shell for `(prevState: User | null) => User | null` (NOT `.Members_Resolved`).
	m_s_user, _ := make_simple_mapper(&s, tp_S, user_or_null)
	set_state_fn_lazy, _ := make_object_type(&s, {.Anonymous, .Instantiated, .Base_Types_Resolved})
	store_object(&s, set_state_fn_lazy).target = set_state_fn_tpl
	store_object(&s, set_state_fn_lazy).mapper = m_s_user

	set_state_action, _ := make_union(&s, []Type_Id{user_t, TYPE_NULL, set_state_fn_lazy})

	// Template: `(value: A) => void`, lazily instantiated with `[A -> SetStateAction<User | null>]`.
	dispatch_tpl, _ := make_object_type(&s, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	dispatch_sig, _ := store_add_signature(&s, Signature{
		params      = []Param_Info{{name = atom_value, type_id = tp_A}},
		return_type = TYPE_VOID,
	})
	_ = object_add_call_sig(&s, dispatch_tpl, dispatch_sig)

	m_a_ssa, _ := make_simple_mapper(&s, tp_A, set_state_action)
	dispatch_lazy, _ := make_object_type(&s, {.Anonymous, .Instantiated, .Base_Types_Resolved})
	store_object(&s, dispatch_lazy).target = dispatch_tpl
	store_object(&s, dispatch_lazy).mapper = m_a_ssa

	check_str(t, &s, &it, dispatch_lazy, "(value: User | ((prevState: User | null) => User | null) | null) => void")

	// 2. ReactElement<unknown, string | JSXElementConstructor<any>> with lazy callable & constructable shells.
	_ = store_register_symbol_name(&s, binder.Symbol_Id(511), atom_ReactNode)
	_ = store_register_symbol_name(&s, binder.Symbol_Id(512), atom_ReactElement)
	_ = store_register_symbol_name(&s, binder.Symbol_Id(513), atom_Component)
	react_node_t, _ := make_object_type(&s, {.Interface, .Members_Resolved, .Base_Types_Resolved}, binder.Symbol_Id(511), atom_ReactNode)
	react_elem_iface, _ := make_object_type(&s, {.Interface, .Members_Resolved, .Base_Types_Resolved}, binder.Symbol_Id(512), atom_ReactElement)
	comp_iface, _ := make_object_type(&s, {.Class, .Members_Resolved, .Base_Types_Resolved}, binder.Symbol_Id(513), atom_Component)
	comp_p_any, _ := make_type_reference(&s, comp_iface, []Type_Id{tp_P, TYPE_ANY})

	jsx_fn_tpl, _ := make_object_type(&s, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	jsx_fn_sig, _ := store_add_signature(&s, Signature{
		params      = []Param_Info{{name = atom_props, type_id = tp_P}},
		return_type = react_node_t,
	})
	_ = object_add_call_sig(&s, jsx_fn_tpl, jsx_fn_sig)

	jsx_ctor_tpl, _ := make_object_type(&s, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	jsx_ctor_sig, _ := store_add_signature(&s, Signature{
		params      = []Param_Info{{name = atom_props, type_id = tp_P}},
		return_type = comp_p_any,
	})
	_ = object_add_construct_sig(&s, jsx_ctor_tpl, jsx_ctor_sig)

	m_p_any, _ := make_simple_mapper(&s, tp_P, TYPE_ANY)
	jsx_fn_lazy, _ := make_object_type(&s, {.Anonymous, .Instantiated, .Base_Types_Resolved})
	store_object(&s, jsx_fn_lazy).target = jsx_fn_tpl
	store_object(&s, jsx_fn_lazy).mapper = m_p_any

	jsx_ctor_lazy, _ := make_object_type(&s, {.Anonymous, .Instantiated, .Base_Types_Resolved})
	store_object(&s, jsx_ctor_lazy).target = jsx_ctor_tpl
	store_object(&s, jsx_ctor_lazy).mapper = m_p_any

	tag_union, _ := make_union(&s, []Type_Id{TYPE_STRING, jsx_fn_lazy, jsx_ctor_lazy})
	react_elem_ref, _ := make_type_reference(&s, react_elem_iface, []Type_Id{TYPE_UNKNOWN, tag_union})

	check_str(
		t,
		&s,
		&it,
		react_elem_ref,
		"ReactElement<unknown, string | ((props: any) => ReactNode) | (new (props: any) => Component<any, any>)>",
	)

	// Depth-capped fallback on nested callable/constructable union members must emit
	// `((...) => ...)` / `(new (...) => ...)` instead of `{}` or bare `...`.
	check_str(
		t,
		&s,
		&it,
		react_elem_ref,
		"ReactElement<unknown, string | ((...) => ...) | (new (...) => ...)>",
		max_depth = 2,
	)

	// 3. Composite mapper + generic signature type parameter shadowing + mapped Array<T> parenthesization.
	arr_iface, _ := make_object_type(&s, {.Interface, .Members_Resolved, .Base_Types_Resolved}, binder.Symbol_Id(514), atom_Array)
	arr_of_t, _ := make_type_reference(&s, arr_iface, []Type_Id{tp_T})
	// Template: `<T>(x: T) => T[]` with outer mapper `[T -> string | number]` (shadowed by `<T>`!)
	// vs `(x: P) => P[]` with composite mapper `[P -> T] o [T -> string | number]` -> `(x: string | number) => (string | number)[]`
	shadow_tpl, _ := make_object_type(&s, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	shadow_sig, _ := store_add_signature(&s, Signature{
		type_params = []Type_Id{tp_T},
		params      = []Param_Info{{name = atom_x, type_id = tp_T}},
		return_type = arr_of_t,
	})
	_ = object_add_call_sig(&s, shadow_tpl, shadow_sig)
	u_sn, _ := make_union2(&s, TYPE_STRING, TYPE_NUMBER)
	m_t_sn, _ := make_simple_mapper(&s, tp_T, u_sn)
	shadow_lazy, _ := make_object_type(&s, {.Anonymous, .Instantiated, .Base_Types_Resolved})
	store_object(&s, shadow_lazy).target = shadow_tpl
	store_object(&s, shadow_lazy).mapper = m_t_sn
	check_str(t, &s, &it, shadow_lazy, "<T>(x: T) => T[]")

	arr_of_p, _ := make_type_reference(&s, arr_iface, []Type_Id{tp_P})
	comp_fn_tpl, _ := make_object_type(&s, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	comp_fn_sig, _ := store_add_signature(&s, Signature{
		params      = []Param_Info{{name = atom_x, type_id = tp_P}},
		return_type = arr_of_p,
	})
	_ = object_add_call_sig(&s, comp_fn_tpl, comp_fn_sig)
	m_p_t, _ := make_simple_mapper(&s, tp_P, tp_T)
	m_comp, _ := combine_mappers(&s, m_p_t, m_t_sn)
	comp_fn_lazy, _ := make_object_type(&s, {.Anonymous, .Instantiated, .Base_Types_Resolved})
	store_object(&s, comp_fn_lazy).target = comp_fn_tpl
	store_object(&s, comp_fn_lazy).mapper = m_comp
	check_str(t, &s, &it, comp_fn_lazy, "(x: string | number) => (string | number)[]")

	// 4. Recursive anonymous callable `Rec = (x: Rec) => Rec` must terminate cleanly with bounded output.
	rec_fn, _ := make_object_type(&s, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	rec_sig, _ := store_add_signature(&s, Signature{
		params      = []Param_Info{{name = atom_x, type_id = rec_fn}},
		return_type = rec_fn,
	})
	_ = object_add_call_sig(&s, rec_fn, rec_sig)
	check_str(t, &s, &it, rec_fn, "(x: (...) => ...) => (...) => ...")
}

@(test)
test_printer_conditional_mapper_and_infer_shadowing :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), nil)
	defer arena.destroy(&a)
	arena_alloc := arena.allocator(&a)

	it: str.Interner
	testing.expect_value(t, str.interner_init(&it, {}, context.allocator), nil)
	defer str.interner_destroy(&it)

	s: Type_Store
	testing.expect_value(t, store_init(&s, arena_alloc, context.allocator), nil)
	defer store_destroy(&s)

	check_str :: proc(t: ^testing.T, s: ^Type_Store, it: ^str.Interner, id: Type_Id, expected: string, max_depth: int = 8) {
		got := type_to_string(s, it, id, context.allocator, max_depth)
		defer delete(got, context.allocator)
		testing.expect_value(t, got, expected)
	}

	atom_T, _ := str.interner_intern_slice(&it, "T")
	atom_U, _ := str.interner_intern_slice(&it, "U")
	atom_Value, _ := str.interner_intern_slice(&it, "Value")

	tp_T, _ := make_type_param(&s, binder.Symbol_Id(601), atom_T)
	tp_U, _ := make_type_param(&s, binder.Symbol_Id(602), atom_U)
	tp_Value, _ := make_type_param(&s, binder.Symbol_Id(603), atom_Value)

	// 1. Deferred conditional with mapper `[T -> Value]` prints `Value` (not raw template param `T`).
	no_infer_T, _ := make_substitution_type(&s, tp_T, TYPE_UNKNOWN, is_no_infer = true)
	m_t_val, _ := make_simple_mapper(&s, tp_T, tp_Value)
	cond_mapped, _ := make_conditional_type(&s, Conditional_Data{
		check_type   = no_infer_T,
		extends_type = TYPE_STRING,
		true_type    = tp_T,
		false_type   = TYPE_NEVER,
		mapper       = m_t_val,
	})
	check_str(t, &s, &it, cond_mapped, "NoInfer<Value> extends string ? Value : never")

	// 2. `infer_params` (`U`) are shadowed in extends_type & uncached true_type even when mapped externally,
	//    while false_type still sees the outer mapper (`U -> number`).
	m_u_num, _ := make_simple_mapper(&s, tp_U, TYPE_NUMBER)
	m_both, _ := combine_mappers(&s, m_t_val, m_u_num)
	inf := [1]Type_Id{tp_U}
	cond_infer, _ := make_conditional_type(&s, Conditional_Data{
		infer_params = inf[:],
		check_type   = tp_T,
		extends_type = tp_U,
		true_type    = tp_U,
		false_type   = tp_U,
		mapper       = m_both,
	})
	check_str(t, &s, &it, cond_infer, "Value extends U ? U : number")

	// 3. Already-instantiated `resolved_true` / `resolved_false` must NOT be double-mapped by `cond.mapper`.
	m_t_str, _ := make_simple_mapper(&s, tp_T, TYPE_STRING)
	cond_resolved, _ := make_conditional_type(&s, Conditional_Data{
		check_type     = tp_T,
		extends_type   = TYPE_UNKNOWN,
		resolved_true  = tp_T,
		resolved_false = TYPE_BOOLEAN,
		mapper         = m_t_str,
	})
	check_str(t, &s, &it, cond_resolved, "string extends unknown ? T : boolean")
}

@(test)
test_sort_types_keyed_parity_with_compare_types :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), nil)
	defer arena.destroy(&a)
	arena_alloc := arena.allocator(&a)

	it: str.Interner
	testing.expect_value(t, str.interner_init(&it, {}, context.allocator), nil)
	defer str.interner_destroy(&it)

	s: Type_Store
	testing.expect_value(t, store_init(&s, arena_alloc, context.allocator), nil)
	defer store_destroy(&s)

	// Build a rich pool of 90+ distinct types spanning intrinsics, objects, tuples,
	// string literals (0/1/2/3-byte, shared 3-byte prefixes, NUL-byte suffix, enum literals, fresh/regular),
	// number literals (negative, 0, positive, NaN), bigint literals, booleans, and type parameters.
	pool := make([dynamic]Type_Id, 0, 128, context.allocator)
	defer delete(pool)

	append(&pool, TYPE_UNKNOWN, TYPE_UNDEFINED, TYPE_NULL, TYPE_VOID, TYPE_STRING, TYPE_NUMBER, TYPE_BIGINT, TYPE_BOOLEAN)
	append(&pool, TYPE_TRUE, TYPE_FALSE, TYPE_ES_SYMBOL, TYPE_NON_PRIMITIVE_OBJECT, TYPE_EMPTY_OBJECT, TYPE_NEVER)

	str_samples := [?]string{
		"", "a", "a\x00", "ab", "abc", "abcd", "abce",
		"prefix_z", "prefix_a", "prefix_m", "prefix_aa", "prefix_ab",
		"z", "zz", "zzz", "0", "1", "10", "2",
		"column_id", "column_name", "column_created_at", "column_updated_at",
		"select", "insert", "update", "delete", "where", "from", "join", "limit",
	}
	for txt in str_samples {
		atom, _ := str.interner_intern_slice(&it, txt)
		lit, _ := make_string_literal(&s, atom, txt)
		append(&pool, lit)
		fresh, _ := make_fresh_literal(&s, lit)
		append(&pool, fresh)
	}
	// Enum string literals sharing identical raw_text with distinct enum symbols.
	atom_enum, _ := str.interner_intern_slice(&it, "dup_enum")
	base_enum_lit, _ := make_string_literal(&s, atom_enum, "dup_enum")
	e1, _ := make_enum_literal(&s, binder.Symbol_Id(50), base_enum_lit)
	e2, _ := make_enum_literal(&s, binder.Symbol_Id(10), base_enum_lit)
	append(&pool, e1, e2)

	// Number literals including NaN, negatives, zero, and floats.
	num_samples := [?]f64{math.nan_f64(), 100.0, -5.5, 0.0, 1.0, 2.5, -1000.0, 42.0}
	for nv in num_samples {
		nlit, _ := make_number_literal(&s, nv)
		append(&pool, nlit)
	}

	// BigInt literals.
	bi_samples := [?]string{"100", "2", "10", "-5", "0"}
	for bv in bi_samples {
		ba, _ := str.interner_intern_slice(&it, bv)
		blit, _ := make_bigint_literal(&s, ba, bv)
		append(&pool, blit)
	}

	// Objects and type parameters.
	for i in 0 ..< 8 {
		obj, _ := make_object_type(&s, {.Anonymous, .Members_Resolved})
		append(&pool, obj)
		tp, _ := make_type_param(&s, binder.Symbol_Id(100 + i), str.Atom(10 + i))
		append(&pool, tp)
	}

	// Verify exact parity between `_sort_types` and naive `_insertion_sort_types` across
	// every size tier: <=3, 4..24 (keyed insertion), 25..64 (keyed64 quicksort), 65..len (keyed256 quicksort).
	test_sizes := [?]int{3, 4, 15, 24, 25, 48, 64, 65, len(pool)}
	for sz in test_sizes {
		n := min(sz, len(pool))
		got := make([]Type_Id, n, context.allocator)
		ref := make([]Type_Id, n, context.allocator)
		defer delete(got)
		defer delete(ref)

		// Deterministic pseudo-shuffled permutation.
		for i in 0 ..< n {
			src_idx := (i * 37 + 13) % n
			got[i] = pool[src_idx]
			ref[i] = pool[src_idx]
		}

		_sort_types(&s, got)
		_insertion_sort_types(&s, ref)

		for i in 0 ..< n {
			testing.expectf(
				t,
				got[i] == ref[i],
				"sort mismatch at n=%d idx=%d: got=%v ref=%v",
				n,
				i,
				got[i],
				ref[i],
			)
		}
	}
}

@(test)
test_intersection_front_cache_order_and_unresolved_soundness :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), nil)
	defer arena.destroy(&a)
	arena_alloc := arena.allocator(&a)

	it: str.Interner
	testing.expect_value(t, str.interner_init(&it, {}, context.allocator), nil)
	defer str.interner_destroy(&it)

	s: Type_Store
	testing.expect_value(t, store_init(&s, arena_alloc, context.allocator), nil)
	defer store_destroy(&s)

	atom_kind, _ := str.interner_intern_slice(&it, "kind")
	atom_a, _ := str.interner_intern_slice(&it, "a")
	atom_b, _ := str.interner_intern_slice(&it, "b")
	lit_a, _ := make_string_literal(&s, atom_a, "a")
	lit_b, _ := make_string_literal(&s, atom_b, "b")

	// 1. Order preservation: A & B must NOT collide with B & A in intersection_front_cache.
	obj1, _ := make_object_type(&s, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	obj2, _ := make_object_type(&s, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})

	ab1, err1 := make_intersection2(&s, obj1, obj2)
	testing.expect_value(t, err1, nil)
	testing.expect(t, s.intersection_front_cache != nil, "resolved 2-element intersection should populate front cache")

	ab2, err2 := make_intersection2(&s, obj1, obj2)
	testing.expect_value(t, err2, nil)
	testing.expect_value(t, ab2, ab1)

	ba1, err3 := make_intersection2(&s, obj2, obj1)
	testing.expect_value(t, err3, nil)
	testing.expect(t, ba1 != ab1, "intersection front cache must preserve left-to-right operand order")
	ba_members := store_intersection(&s, ba1).types
	testing.expect_value(t, len(ba_members), 2)
	testing.expect_value(t, ba_members[0], obj2)
	testing.expect_value(t, ba_members[1], obj1)

	// 2. Unresolved object shells MUST NOT poison intersection_front_cache before members resolve.
	shell_a, _ := make_object_type(&s, {.Anonymous})
	shell_b, _ := make_object_type(&s, {.Anonymous})
	before_resolve, err4 := make_intersection2(&s, shell_a, shell_b)
	testing.expect_value(t, err4, nil)
	testing.expect(t, before_resolve != TYPE_NEVER, "unresolved shells cannot be proven disjoint yet")

	// Now resolve both shells with conflicting discriminants: next make_intersection2 MUST reduce to NEVER!
	_ = object_add_prop(&s, shell_a, Prop_Info{name = atom_kind, type_id = lit_a})
	_ = object_add_prop(&s, shell_b, Prop_Info{name = atom_kind, type_id = lit_b})
	store_header(&s, shell_a).object_flags += {.Members_Resolved, .Base_Types_Resolved}
	store_header(&s, shell_b).object_flags += {.Members_Resolved, .Base_Types_Resolved}

	after_resolve, err5 := make_intersection2(&s, shell_a, shell_b)
	testing.expect_value(t, err5, nil)
	testing.expect_value(t, after_resolve, TYPE_NEVER)

	// 3. Union dedup fast-path still collapses fresh + regular of the same literal while keeping distinct literals.
	fresh_a, _ := make_fresh_literal(&s, lit_a)
	u_dedup, err6 := make_union(&s, []Type_Id{fresh_a, lit_b, lit_a})
	testing.expect_value(t, err6, nil)
	u_members := store_union(&s, u_dedup).types
	testing.expect_value(t, len(u_members), 2)
	testing.expect_value(t, u_members[0], lit_a)
	testing.expect_value(t, u_members[1], lit_b)
}

@(test)
test_intersection_front_cache_nested_unresolved_object_in_union :: proc(t: ^testing.T) {
	// Red-Team M9 regression: `((I1 & I2) | I3) & B` where `I1` is an unresolved Object shell
	// nested inside an `.Intersection` inside a `.Union` MUST NOT poison `intersection_front_cache`
	// before `I1` resolves its members!
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), nil)
	defer arena.destroy(&a)
	arena_alloc := arena.allocator(&a)

	it: str.Interner
	testing.expect_value(t, str.interner_init(&it, {}, context.allocator), nil)
	defer str.interner_destroy(&it)

	s: Type_Store
	testing.expect_value(t, store_init(&s, arena_alloc, context.allocator), nil)
	defer store_destroy(&s)

	atom_kind, _ := str.interner_intern_slice(&it, "kind")
	atom_a, _ := str.interner_intern_slice(&it, "a")
	atom_b, _ := str.interner_intern_slice(&it, "b")
	lit_a, _ := make_string_literal(&s, atom_a, "a")
	lit_b, _ := make_string_literal(&s, atom_b, "b")

	// I1 is unresolved initially; I2, I3, B are resolved.
	i1, _ := make_object_type(&s, {.Anonymous})
	i2, _ := make_object_type(&s, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	i3, _ := make_object_type(&s, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
	b_obj, _ := make_object_type(&s, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})

	_ = object_add_prop(&s, i3, Prop_Info{name = atom_kind, type_id = lit_a})
	_ = object_add_prop(&s, b_obj, Prop_Info{name = atom_kind, type_id = lit_b})

	i1_and_i2, err1 := make_intersection2(&s, i1, i2)
	testing.expect_value(t, err1, nil)
	u_nested, err2 := make_union2(&s, i1_and_i2, i3)
	testing.expect_value(t, err2, nil)

	// Before I1 resolves: `((I1 & I2) | I3) & B` distributes to `(I1 & I2 & B) | never` = `I1 & I2 & B` (not never).
	before, err3 := make_intersection2(&s, u_nested, b_obj)
	testing.expect_value(t, err3, nil)
	testing.expect(t, before != TYPE_NEVER, "before I1 resolves, (I1 & I2 & B) cannot be proven disjoint")

	// Now resolve I1 with conflicting discriminant `kind: "a"` (disjoint with B's `kind: "b"`).
	_ = object_add_prop(&s, i1, Prop_Info{name = atom_kind, type_id = lit_a})
	store_header(&s, i1).object_flags += {.Members_Resolved, .Base_Types_Resolved}

	// Next `make_intersection2(u_nested, b_obj)` MUST NOT hit a stale front-cache entry and MUST reduce to NEVER!
	after, err4 := make_intersection2(&s, u_nested, b_obj)
	testing.expect_value(t, err4, nil)
	testing.expect_value(t, after, TYPE_NEVER)
}
