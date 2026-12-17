package ecmascript

import "base:runtime"
import "core:math"
import "core:testing"
import "mimir:ast"
import "mimir:str"

@(test)
test_constant_value_predicates_and_to_boolean :: proc(t: ^testing.T) {
	n_zero: Constant_Value = f64(0.0)
	n_neg_zero: Constant_Value = -0.0
	n_nan: Constant_Value = math.QNAN_F64
	n_pos: Constant_Value = f64(42.5)
	n_inf: Constant_Value = math.INF_F64
	n_neg_inf: Constant_Value = math.NEG_INF_F64

	s_empty: Constant_Value = str.JS_String("")
	s_false_text: Constant_Value = str.JS_String("false")
	s_zero_text: Constant_Value = str.JS_String("0")

	b_true: Constant_Value = true
	b_false: Constant_Value = false
	v_null: Constant_Value = Constant_Null{}
	v_undef: Constant_Value = Constant_Undefined{}
	v_nil: Constant_Value = nil

	testing.expect(t, constant_is_number(n_pos))
	testing.expect(t, !constant_is_number(s_zero_text))
	testing.expect(t, constant_is_string(s_empty))
	testing.expect(t, !constant_is_string(n_zero))
	testing.expect(t, constant_is_boolean(b_true))
	testing.expect(t, constant_is_null(v_null))
	testing.expect(t, constant_is_undefined(v_undef))
	testing.expect(t, constant_is_bigint(Constant_BigInt{raw = "1n"}))

	Case :: struct {
		val:      Constant_Value,
		expected: bool,
		ok:       bool,
	}

	cases := []Case{
		{n_zero, false, true},
		{n_neg_zero, false, true},
		{n_nan, false, true},
		{n_pos, true, true},
		{n_inf, true, true},
		{n_neg_inf, true, true},
		{s_empty, false, true},
		{s_false_text, true, true},
		{s_zero_text, true, true},
		{b_true, true, true},
		{b_false, false, true},
		{v_null, false, true},
		{v_undef, false, true},
		{v_nil, false, false},
		{Constant_BigInt{raw = "0"}, false, true},
		{Constant_BigInt{raw = "0n"}, false, true},
		{Constant_BigInt{raw = "-0n"}, false, true},
		{Constant_BigInt{raw = "0x0_0n"}, false, true},
		{Constant_BigInt{raw = "0b000n"}, false, true},
		{Constant_BigInt{raw = "0o00n"}, false, true},
		{Constant_BigInt{raw = "1n"}, true, true},
		{Constant_BigInt{raw = "-1n"}, true, true},
		{Constant_BigInt{raw = "0x10n"}, true, true},
		{Constant_BigInt{raw = "1_000_000_000_000_000_000_000n"}, true, true},
		{Constant_BigInt{raw = ""}, false, false},
		{Constant_BigInt{raw = "0x"}, false, false},
		{Constant_BigInt{raw = "invalid"}, false, false},
	}

	for tc in cases {
		actual, ok := constant_to_boolean(tc.val)
		testing.expect_value(t, ok, tc.ok)
		testing.expect_value(t, actual, tc.expected)
	}
}

@(test)
test_to_int32_and_to_uint32_matrix :: proc(t: ^testing.T) {
	Case :: struct {
		input:   f64,
		want_i:  i32,
		want_u:  u32,
	}

	cases := []Case{
		// Special IEEE-754 values
		{math.QNAN_F64, 0, 0},
		{0.0, 0, 0},
		{-0.0, 0, 0},
		{math.INF_F64, 0, 0},
		{math.NEG_INF_F64, 0, 0},

		// Subnormals and fractions in (-1, 1)
		{math.F64_MIN, 0, 0},
		{-math.F64_MIN, 0, 0},
		{0.9, 0, 0},
		{-0.9, 0, 0},
		{0.9999999999999999, 0, 0},
		{-0.9999999999999999, 0, 0},

		// Truncation toward zero
		{1.0, 1, 1},
		{-1.0, -1, 4294967295},
		{1.9, 1, 1},
		{-1.9, -1, 4294967295},
		{42.7, 42, 42},
		{-42.7, -42, 4294967254},

		// 32-bit signed/unsigned wrap boundaries
		{2147483647.0, 2147483647, 2147483647},
		{2147483648.0, -2147483648, 2147483648},
		{4294967295.0, -1, 4294967295},
		{4294967296.0, 0, 0},
		{4294967297.0, 1, 1},
		{4294967301.0, 5, 5},
		{-2147483648.0, -2147483648, 2147483648},
		{-2147483649.0, 2147483647, 2147483647},
		{-4294967295.0, 1, 1},
		{-4294967296.0, 0, 0},
		{-4294967297.0, -1, 4294967295},

		// Large floats and powers of two
		{1e20, 1661992960, 1661992960},
		{-1e20, -1661992960, 2632974336},
		{9007199254740991.0, -1, 4294967295}, // 2^53 - 1
		{-9007199254740991.0, 1, 1},          // -(2^53 - 1)
		{9007199254740992.0, 0, 0},           // 2^53
		{-9007199254740992.0, 0, 0},          // -2^53
		{1e100, 0, 0},
		{-1e100, 0, 0},
		{math.F64_MAX, 0, 0},
		{-math.F64_MAX, 0, 0},
	}

	for tc in cases {
		testing.expect_value(t, to_int32(tc.input), tc.want_i)
		testing.expect_value(t, to_uint32(tc.input), tc.want_u)
	}
}

@(test)
test_string_to_number_matrix :: proc(t: ^testing.T) {
	// Empty & ECMAScript whitespace (including BOM, NBSP, LS, PS, Ideographic Space)
	ws_all := "\t\v\f \u00A0\u1680\u2000\u200A\u202F\u205F\u3000\uFEFF\n\r\u2028\u2029"

	empty_val := string_to_number("")
	testing.expect_value(t, transmute(u64)empty_val, u64(0))

	ws_only_val := string_to_number(ws_all)
	testing.expect_value(t, transmute(u64)ws_only_val, u64(0))

	testing.expect_value(t, string_to_number("\uFEFF\u00A0\u2028 42 \u2029\t\r\n"), 42.0)
	testing.expect_value(t, string_to_number("\uFEFF0x1f\u00A0"), 31.0)
	testing.expect_value(t, string_to_number("\u2028Infinity\u2029"), math.INF_F64)

	// Non-ECMAScript whitespace (U+0085 NEL) must NOT be trimmed
	testing.expect(t, math.is_nan(string_to_number("1\u0085")))
	testing.expect(t, math.is_nan(string_to_number("\u00851")))

	// Infinities (case-sensitive per ECMAScript)
	testing.expect_value(t, string_to_number("Infinity"), math.INF_F64)
	testing.expect_value(t, string_to_number("+Infinity"), math.INF_F64)
	testing.expect_value(t, string_to_number("-Infinity"), math.NEG_INF_F64)

	// Valid non-decimal integers
	testing.expect_value(t, string_to_number("0x1f"), 31.0)
	testing.expect_value(t, string_to_number("0X1F"), 31.0)
	testing.expect_value(t, string_to_number("0x0"), 0.0)
	testing.expect_value(t, string_to_number("0B1010"), 10.0)
	testing.expect_value(t, string_to_number("0b00001111"), 15.0)
	testing.expect_value(t, string_to_number("0o755"), 493.0)
	testing.expect_value(t, string_to_number("0O10"), 8.0)

	// Large non-decimal rounding & overflow
	// 2^53 + 1 rounds to even -> 2^53 (9007199254740992.0)
	testing.expect_value(t, string_to_number("0x20000000000001"), 9007199254740992.0)
	// 2^53 + 3 rounds to even -> 2^53 + 4 (9007199254740996.0)
	testing.expect_value(t, string_to_number("0x20000000000003"), 9007199254740996.0)
	// > 2^1024 overflows to +Infinity
	big_hex := "0x1" +
		"0000000000000000000000000000000000000000000000000000000000000000" +
		"0000000000000000000000000000000000000000000000000000000000000000" +
		"0000000000000000000000000000000000000000000000000000000000000000" +
		"0000000000000000000000000000000000000000000000000000000000000000"
	testing.expect_value(t, string_to_number(big_hex), math.INF_F64)

	// Valid decimals & floats
	testing.expect_value(t, string_to_number("123"), 123.0)
	testing.expect_value(t, string_to_number("+42"), 42.0)
	testing.expect_value(t, string_to_number("-42"), -42.0)
	testing.expect_value(t, string_to_number(".5"), 0.5)
	testing.expect_value(t, string_to_number("-.5"), -0.5)
	testing.expect_value(t, string_to_number("1."), 1.0)
	testing.expect_value(t, string_to_number("1e5"), 100000.0)
	testing.expect_value(t, string_to_number("1.e+2"), 100.0)
	testing.expect_value(t, string_to_number("-3.5e-2"), -0.035)
	testing.expect_value(t, string_to_number("-3.14E-2"), -0.0314)
	testing.expect_value(t, string_to_number("0123"), 123.0) // base 10, not octal
	testing.expect_value(t, string_to_number("08"), 8.0)
	testing.expect_value(t, string_to_number("1e309"), math.INF_F64)
	testing.expect_value(t, string_to_number("-1e309"), math.NEG_INF_F64)

	// Exact +0 and -0 sign bit verification
	NEG_ZERO_BITS :: u64(0x8000_0000_0000_0000)
	testing.expect_value(t, transmute(u64)string_to_number("+0"), u64(0))
	testing.expect_value(t, transmute(u64)string_to_number("0"), u64(0))
	testing.expect_value(t, transmute(u64)string_to_number("-0"), NEG_ZERO_BITS)
	testing.expect_value(t, transmute(u64)string_to_number("-0.0"), NEG_ZERO_BITS)
	testing.expect_value(t, transmute(u64)string_to_number("-0e0"), NEG_ZERO_BITS)
	testing.expect_value(t, transmute(u64)string_to_number("-1e-400"), NEG_ZERO_BITS)

	// Invalid strings MUST produce NaN
	invalid_inputs := []string{
		"-0x1",
		"+0x1",
		"0x-1",
		"0x+1",
		"-0b1",
		"+0B1",
		"-0o7",
		"+0O7",
		"0x",
		"0b",
		"0o",
		"0b2",
		"0o8",
		"0xg",
		"0x1_0",
		"0b1_0",
		"0o7_7",
		"1_000",
		"1.2_3",
		"1e1_0",
		"0h3ff0000000000000",
		"0x1p4",
		"infinity",
		"INFINITY",
		"Inf",
		"-inf",
		"+inf",
		"NaN",
		"nan",
		"abc",
		"12px",
		"+",
		"-",
		".",
		"+.",
		"-.",
		"1e",
		"1e+",
		"1e-",
		"1.2.3",
		"1 2",
		"++1",
		"--1",
	}

	for inp in invalid_inputs {
		v := string_to_number(inp)
		testing.expectf(t, math.is_nan(v), "expected NaN for input %q, got %v", inp, v)
	}

	// JS_String wrapper (UTF-8 vs lone surrogate)
	testing.expect_value(t, js_string_to_number(str.JS_String(" 12.5 ")), 12.5)
	lone_surr_bytes := [4]u8{'1', 0xED, 0xA0, 0x80} // "1\uD800" in WTF-8
	lone_js := str.JS_String(string(lone_surr_bytes[:]))
	testing.expect(t, math.is_nan(js_string_to_number(lone_js)))
}

@(test)
test_bound_names_zero_alloc_and_all_constructs :: proc(t: ^testing.T) {
	Collected :: struct {
		names: [dynamic; 16]string,
	}

	collect_cb :: proc(ident: ^ast.Binding_Ident, user_data: rawptr) {
		c := (^Collected)(user_data)
		_ = append(&c.names, ident.name)
	}

	// Build AST nodes on stack: zero heap allocations anywhere in the test.
	id_a := ast.Binding_Ident{name = "a"}
	id_c := ast.Binding_Ident{name = "c"}
	id_d := ast.Binding_Ident{name = "d"}
	id_e := ast.Binding_Ident{name = "e"}
	lit_1 := ast.Numeric_Literal{value = 1, raw = "1"}

	// { d = 1 }
	assign_d := ast.Assignment_Pattern{
		left  = &id_d,
		right = &lit_1,
	}
	prop_d := ast.Binding_Property{
		shorthand = true,
		value     = &assign_d,
	}
	inner_obj_props := [1]^ast.Binding_Property{&prop_d}
	inner_obj := ast.Object_Pattern{
		properties = inner_obj_props[:],
	}

	// [c, , { d = 1 }, ...e]
	elision := ast.Elision{}
	inv_bind := ast.Invalid_Binding{}
	rest_e := ast.Binding_Rest_Element{argument = &id_e}
	arr_elems := [4]ast.Array_Pattern_Elem{
		ast.Binding_Pattern(&id_c),
		&elision,
		ast.Binding_Pattern(&inner_obj),
		ast.Binding_Pattern(&inv_bind),
	}
	arr_pat := ast.Array_Pattern{
		elements = arr_elems[:],
		rest     = &rest_e,
	}

	// { a, b: [c, , { d = 1 }, ...e] }
	prop_a := ast.Binding_Property{
		shorthand = true,
		value     = &id_a,
	}
	prop_b := ast.Binding_Property{
		value = &arr_pat,
	}
	outer_props := [2]^ast.Binding_Property{&prop_a, &prop_b}
	outer_obj := ast.Object_Pattern{
		properties = outer_props[:],
	}

	// Variable_Declaration with two declarators
	id_z := ast.Binding_Ident{name = "z"}
	decl1 := ast.Variable_Declarator{binding = &outer_obj}
	decl2 := ast.Variable_Declarator{binding = &id_z}
	decls := [2]^ast.Variable_Declarator{&decl1, &decl2}
	var_decl := ast.Variable_Declaration{
		kind         = .Const,
		declarations = decls[:],
	}

	// Formal_Parameters: (p1, { a, b: ... }, ...rest_p)
	id_p1 := ast.Binding_Ident{name = "p1"}
	id_rest_p := ast.Binding_Ident{name = "rest_p"}
	fp1 := ast.Formal_Parameter{pattern = &id_p1}
	fp2 := ast.Formal_Parameter{pattern = &outer_obj}
	fp_items := [2]^ast.Formal_Parameter{&fp1, &fp2}
	fp_rest_elem := ast.Binding_Rest_Element{argument = &id_rest_p}
	fp_rest := ast.Formal_Parameter_Rest{rest = &fp_rest_elem}
	formal_params := ast.Formal_Parameters{
		items = fp_items[:],
		rest  = &fp_rest,
	}

	// Declarations (JS + TS)
	id_fn := ast.Binding_Ident{name = "myFn"}
	id_cls := ast.Binding_Ident{name = "MyClass"}
	id_iface := ast.Binding_Ident{name = "MyIface"}
	id_alias := ast.Binding_Ident{name = "MyAlias"}
	id_enum := ast.Binding_Ident{name = "MyEnum"}
	id_ns := ast.Binding_Ident{name = "MyNS"}
	id_imp := ast.Binding_Ident{name = "MyImp"}
	mod_str_lit := ast.String_Literal{value = str.JS_String("ambient-mod")}
	global_ident := ast.Ident_Name{name = "global"}

	fn_decl := ast.Function_Node{name = &id_fn}
	anon_fn := ast.Function_Node{name = nil}
	cls_decl := ast.Class_Node{name = &id_cls}
	iface_decl := ast.Ts_Interface_Declaration{name = &id_iface}
	alias_decl := ast.Ts_Type_Alias_Declaration{name = &id_alias}
	enum_decl := ast.Ts_Enum_Declaration{name = &id_enum}
	ns_decl := ast.Ts_Module_Declaration{name = &id_ns, kind = .Namespace}
	ambient_mod_decl := ast.Ts_Module_Declaration{name = &mod_str_lit, kind = .Module}
	global_mod_decl := ast.Ts_Module_Declaration{name = &global_ident, kind = .Global}
	imp_eq_decl := ast.Ts_Import_Equals_Declaration{name = &id_imp}

	// For_Left: Variable_Declaration vs Assign_Target
	for_ref := ast.Ident_Ref{name = "existing"}

	// Prove ZERO allocations across all bound_names_* walkers with panic_allocator.
	{
		prev_alloc := context.allocator
		context.allocator = runtime.panic_allocator()
		defer context.allocator = prev_alloc

		// 1. Deeply nested pattern
		c1: Collected
		bound_names_of_pattern(&outer_obj, collect_cb, &c1)
		testing.expect_value(t, len(c1.names), 4)
		testing.expect_value(t, c1.names[0], "a")
		testing.expect_value(t, c1.names[1], "c")
		testing.expect_value(t, c1.names[2], "d")
		testing.expect_value(t, c1.names[3], "e")

		// 2. Variable_Declaration
		c2: Collected
		bound_names_of_var_decl(&var_decl, collect_cb, &c2)
		testing.expect_value(t, len(c2.names), 5)
		testing.expect_value(t, c2.names[0], "a")
		testing.expect_value(t, c2.names[1], "c")
		testing.expect_value(t, c2.names[2], "d")
		testing.expect_value(t, c2.names[3], "e")
		testing.expect_value(t, c2.names[4], "z")

		// 3. Formal_Parameters with rest
		c3: Collected
		bound_names_of_formal_params(&formal_params, collect_cb, &c3)
		testing.expect_value(t, len(c3.names), 6)
		testing.expect_value(t, c3.names[0], "p1")
		testing.expect_value(t, c3.names[1], "a")
		testing.expect_value(t, c3.names[2], "c")
		testing.expect_value(t, c3.names[3], "d")
		testing.expect_value(t, c3.names[4], "e")
		testing.expect_value(t, c3.names[5], "rest_p")

		// 4. All ast.Decl variants
		c4: Collected
		bound_names_of_decl(&fn_decl, collect_cb, &c4)
		bound_names_of_decl(&anon_fn, collect_cb, &c4)
		bound_names_of_decl(&cls_decl, collect_cb, &c4)
		bound_names_of_decl(&iface_decl, collect_cb, &c4)
		bound_names_of_decl(&alias_decl, collect_cb, &c4)
		bound_names_of_decl(&enum_decl, collect_cb, &c4)
		bound_names_of_decl(&ns_decl, collect_cb, &c4)
		bound_names_of_decl(&ambient_mod_decl, collect_cb, &c4)
		bound_names_of_decl(&global_mod_decl, collect_cb, &c4)
		bound_names_of_decl(&imp_eq_decl, collect_cb, &c4)

		testing.expect_value(t, len(c4.names), 7)
		testing.expect_value(t, c4.names[0], "myFn")
		testing.expect_value(t, c4.names[1], "MyClass")
		testing.expect_value(t, c4.names[2], "MyIface")
		testing.expect_value(t, c4.names[3], "MyAlias")
		testing.expect_value(t, c4.names[4], "MyEnum")
		testing.expect_value(t, c4.names[5], "MyNS")
		testing.expect_value(t, c4.names[6], "MyImp")

		// 5. Decl wrapping Variable_Declaration
		c5: Collected
		bound_names_of_decl(&var_decl, collect_cb, &c5)
		testing.expect_value(t, len(c5.names), 5)

		// 6. For_Left (Variable_Declaration vs Assign_Target)
		c6: Collected
		bound_names_of_for_left(&var_decl, collect_cb, &c6)
		testing.expect_value(t, len(c6.names), 5)

		c7: Collected
		bound_names_of_for_left(ast.Assign_Target(&for_ref), collect_cb, &c7)
		testing.expect_value(t, len(c7.names), 0)

		// 7. Nil safety
		bound_names_of_pattern(nil, collect_cb, &c7)
		bound_names_of_formal_params(nil, collect_cb, &c7)
		bound_names_of_var_decl(nil, collect_cb, &c7)
		bound_names_of_decl(nil, collect_cb, &c7)
		bound_names_of_for_left(nil, collect_cb, &c7)
		bound_names_of_pattern(&outer_obj, nil, nil)
		testing.expect_value(t, len(c7.names), 0)
	}
}

@(test)
test_is_simple_parameter_list_matrix :: proc(t: ^testing.T) {
	id_a := ast.Binding_Ident{name = "a"}
	id_b := ast.Binding_Ident{name = "b"}
	lit_1 := ast.Numeric_Literal{value = 1, raw = "1"}

	// nil -> true
	testing.expect(t, is_simple_parameter_list(nil))

	// () -> true
	empty_params := ast.Formal_Parameters{}
	testing.expect(t, is_simple_parameter_list(&empty_params))

	// (a, b) -> true
	p_a := ast.Formal_Parameter{pattern = &id_a}
	p_b := ast.Formal_Parameter{pattern = &id_b}
	simple_items := [2]^ast.Formal_Parameter{&p_a, &p_b}
	simple_params := ast.Formal_Parameters{items = simple_items[:]}
	testing.expect(t, is_simple_parameter_list(&simple_params))

	// (a = 1) via initializer -> false
	p_default := ast.Formal_Parameter{pattern = &id_a, initializer = &lit_1}
	default_items := [1]^ast.Formal_Parameter{&p_default}
	default_params := ast.Formal_Parameters{items = default_items[:]}
	testing.expect(t, !is_simple_parameter_list(&default_params))

	// (a = 1) via Assignment_Pattern -> false
	assign_pat := ast.Assignment_Pattern{left = &id_a, right = &lit_1}
	p_assign := ast.Formal_Parameter{pattern = &assign_pat}
	assign_items := [1]^ast.Formal_Parameter{&p_assign}
	assign_params := ast.Formal_Parameters{items = assign_items[:]}
	testing.expect(t, !is_simple_parameter_list(&assign_params))

	// (...a) -> false
	rest_el := ast.Binding_Rest_Element{argument = &id_a}
	rest_param := ast.Formal_Parameter_Rest{rest = &rest_el}
	with_rest := ast.Formal_Parameters{rest = &rest_param}
	testing.expect(t, !is_simple_parameter_list(&with_rest))

	// ({a}) -> false
	obj_pat := ast.Object_Pattern{}
	p_obj := ast.Formal_Parameter{pattern = &obj_pat}
	obj_items := [1]^ast.Formal_Parameter{&p_obj}
	obj_params := ast.Formal_Parameters{items = obj_items[:]}
	testing.expect(t, !is_simple_parameter_list(&obj_params))

	// ([a]) -> false
	arr_pat := ast.Array_Pattern{}
	p_arr := ast.Formal_Parameter{pattern = &arr_pat}
	arr_items := [1]^ast.Formal_Parameter{&p_arr}
	arr_params := ast.Formal_Parameters{items = arr_items[:]}
	testing.expect(t, !is_simple_parameter_list(&arr_params))

	// Invalid_Binding -> false
	inv := ast.Invalid_Binding{}
	p_inv := ast.Formal_Parameter{pattern = &inv}
	inv_items := [1]^ast.Formal_Parameter{&p_inv}
	inv_params := ast.Formal_Parameters{items = inv_items[:]}
	testing.expect(t, !is_simple_parameter_list(&inv_params))
}

@(test)
test_prop_name_matrix :: proc(t: ^testing.T) {
	ident := ast.Ident_Name{name = "foo"}
	priv := ast.Private_Ident{name = "secret"}
	ident_ref := ast.Ident_Ref{name = "dynKey"}
	str_lit := ast.String_Literal{value = str.JS_String("bar"), raw = `"bar"`}
	lone_bytes := [3]u8{0xED, 0xA0, 0x80}
	str_lone_flag := ast.String_Literal{
		flags = {.Has_Lone_Surrogate},
		value = str.JS_String(string(lone_bytes[:])),
	}
	str_lone_unflagged := ast.String_Literal{
		value = str.JS_String(string(lone_bytes[:])),
	}
	num_lit := ast.Numeric_Literal{value = 42, raw = "42"}
	bigint_lit := ast.BigInt_Literal{value = "99", raw = "99n"}
	bigint_raw_only := ast.BigInt_Literal{raw = "7n"}

	// No-substitution template literal with valid cooked
	q_valid := ast.Template_Element{
		flags  = {.Tail},
		raw    = "baz",
		cooked = str.JS_String("baz"),
	}
	q_valid_slice := [1]^ast.Template_Element{&q_valid}
	tpl_static := ast.Template_Literal{quasis = q_valid_slice[:]}

	// Template literal with invalid cooked
	q_invalid := ast.Template_Element{
		flags = {.Tail, .Cooked_Invalid},
		raw   = `\xZZ`,
	}
	q_invalid_slice := [1]^ast.Template_Element{&q_invalid}
	tpl_invalid_cooked := ast.Template_Literal{quasis = q_invalid_slice[:]}

	// Template literal with substitution
	q_head := ast.Template_Element{raw = "a", cooked = str.JS_String("a")}
	q_tail := ast.Template_Element{flags = {.Tail}, raw = "b", cooked = str.JS_String("b")}
	q_sub_slice := [2]^ast.Template_Element{&q_head, &q_tail}
	expr_sub_slice := [1]ast.Expr{&ident_ref}
	tpl_with_sub := ast.Template_Literal{
		quasis      = q_sub_slice[:],
		expressions = expr_sub_slice[:],
	}

	// Non-computed static keys
	{
		name, ok := prop_name(&ident, false)
		testing.expect(t, ok)
		testing.expect_value(t, name, "foo")
	}
	{
		name, ok := prop_name(ast.Expr(&str_lit), false)
		testing.expect(t, ok)
		testing.expect_value(t, name, "bar")
	}
	{
		name, ok := prop_name(ast.Expr(&num_lit), false)
		testing.expect(t, ok)
		testing.expect_value(t, name, "42")
	}
	{
		name, ok := prop_name(ast.Expr(&bigint_lit), false)
		testing.expect(t, ok)
		testing.expect_value(t, name, "99")
	}
	{
		name, ok := prop_name(ast.Expr(&bigint_raw_only), false)
		testing.expect(t, ok)
		testing.expect_value(t, name, "7n")
	}

	// Non-computed rejected keys
	{
		name, ok := prop_name(&priv, false)
		testing.expect(t, !ok)
		testing.expect_value(t, name, "")
	}
	{
		name, ok := prop_name(ast.Expr(&str_lone_flag), false)
		testing.expect(t, !ok)
		testing.expect_value(t, name, "")
	}
	{
		name, ok := prop_name(ast.Expr(&str_lone_unflagged), false)
		testing.expect(t, !ok)
		testing.expect_value(t, name, "")
	}
	{
		name, ok := prop_name(nil, false)
		testing.expect(t, !ok)
		testing.expect_value(t, name, "")
	}

	// Computed static keys (string & no-substitution template)
	{
		name, ok := prop_name(ast.Expr(&str_lit), true)
		testing.expect(t, ok)
		testing.expect_value(t, name, "bar")
	}
	{
		name, ok := prop_name(ast.Expr(&tpl_static), true)
		testing.expect(t, ok)
		testing.expect_value(t, name, "baz")
	}

	// Computed rejected keys
	{
		name, ok := prop_name(ast.Expr(&ident_ref), true)
		testing.expect(t, !ok)
		testing.expect_value(t, name, "")
	}
	{
		name, ok := prop_name(ast.Expr(&tpl_with_sub), true)
		testing.expect(t, !ok)
		testing.expect_value(t, name, "")
	}
	{
		name, ok := prop_name(ast.Expr(&tpl_invalid_cooked), true)
		testing.expect(t, !ok)
		testing.expect_value(t, name, "")
	}
	{
		name, ok := prop_name(ast.Expr(&str_lone_flag), true)
		testing.expect(t, !ok)
		testing.expect_value(t, name, "")
	}
	{
		name, ok := prop_name(&priv, true)
		testing.expect(t, !ok)
		testing.expect_value(t, name, "")
	}
	{
		name, ok := prop_name(&ident, true)
		testing.expect(t, !ok)
		testing.expect_value(t, name, "")
	}
}
