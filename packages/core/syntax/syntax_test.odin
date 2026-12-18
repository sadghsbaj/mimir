package syntax

import "base:runtime"
import "core:testing"
import "mimir:span"
import "mimir:str"

@(test)
test_ids_and_sentinels :: proc(t: ^testing.T) {
	testing.expect(t, NODE_ID_ROOT != NODE_ID_NONE, "NODE_ID_ROOT must differ from NODE_ID_NONE")
	testing.expect(t, SCOPE_ID_ROOT != SCOPE_ID_NONE, "SCOPE_ID_ROOT must differ from SCOPE_ID_NONE")
	testing.expect_value(t, u32(NODE_ID_ROOT), u32(0))
	testing.expect_value(t, u32(SCOPE_ID_ROOT), u32(0))
	testing.expect_value(t, u32(NODE_ID_NONE), max(u32))
	testing.expect_value(t, u32(SCOPE_ID_NONE), max(u32))

	testing.expect(t, node_id_is_none(NODE_ID_NONE))
	testing.expect(t, !node_id_is_none(NODE_ID_ROOT))
	testing.expect(t, scope_id_is_none(SCOPE_ID_NONE))
	testing.expect(t, !scope_id_is_none(SCOPE_ID_ROOT))
	testing.expect(t, symbol_id_is_none(SYMBOL_ID_NONE))
	testing.expect(t, !symbol_id_is_none(Symbol_Id(0)))
	testing.expect(t, reference_id_is_none(REFERENCE_ID_NONE))
	testing.expect(t, !reference_id_is_none(Reference_Id(0)))
	testing.expect(t, label_id_is_none(LABEL_ID_NONE))
	testing.expect(t, !label_id_is_none(Label_Id(0)))
	testing.expect(t, redeclaration_id_is_none(REDECLARATION_ID_NONE))
	testing.expect(t, !redeclaration_id_is_none(Redeclaration_Id(0)))
	testing.expect(t, class_id_is_none(CLASS_ID_NONE))
	testing.expect(t, !class_id_is_none(Class_Id(0)))
	testing.expect(t, class_element_id_is_none(CLASS_ELEMENT_ID_NONE))
	testing.expect(t, !class_element_id_is_none(Class_Element_Id(0)))

	ref := Reference{
		node_id   = Node_Id(42),
		symbol_id = SYMBOL_ID_NONE,
		scope_id  = SCOPE_ID_ROOT,
		flags     = {.Read},
	}
	testing.expect_value(t, size_of(ref), 16)
	testing.expect(t, symbol_id_is_none(ref.symbol_id))
	testing.expect(t, reference_flags_is_read_only(ref.flags))
}

@(test)
test_operators_and_precedence :: proc(t: ^testing.T) {
	// Every operator enum variant maps to a non-empty string.
	for op in Assignment_Op {
		testing.expect(t, len(assignment_op_as_str(op)) > 0)
		testing.expect_value(t, assignment_op_precedence(op), Precedence.Assign)
	}
	for op in Binary_Op {
		testing.expect(t, len(binary_op_as_str(op)) > 0)
		prec := binary_op_precedence(op)
		lower := binary_op_lower_precedence(op)
		testing.expect(t, lower < prec, "binary_op_lower_precedence must be strictly less than precedence")
	}
	for op in Logical_Op {
		testing.expect(t, len(logical_op_as_str(op)) > 0)
		prec := logical_op_precedence(op)
		lower := logical_op_lower_precedence(op)
		testing.expect(t, lower < prec, "logical_op_lower_precedence must be strictly less than precedence")
	}
	for op in Unary_Op {
		testing.expect(t, len(unary_op_as_str(op)) > 0)
		testing.expect_value(t, unary_op_precedence(op), Precedence.Prefix)
	}
	for op in Update_Op {
		testing.expect(t, len(update_op_as_str(op)) > 0)
	}

	// Strict monotonicity of ECMAScript precedence levels.
	prev := -1
	for p in Precedence {
		testing.expect(t, int(p) == prev + 1)
		prev = int(p)
	}
	testing.expect(t, binary_op_precedence(.Exponential) > binary_op_precedence(.Multiplication))
	testing.expect(t, binary_op_precedence(.Multiplication) > binary_op_precedence(.Addition))
	testing.expect(t, binary_op_precedence(.Addition) > binary_op_precedence(.Shift_Left))
	testing.expect(t, binary_op_precedence(.Shift_Left) > binary_op_precedence(.Less_Than))
	testing.expect(t, binary_op_precedence(.Less_Than) > binary_op_precedence(.Equality))
	testing.expect(t, binary_op_precedence(.Equality) > binary_op_precedence(.Bitwise_And))
	testing.expect(t, binary_op_precedence(.Bitwise_And) > binary_op_precedence(.Bitwise_Xor))
	testing.expect(t, binary_op_precedence(.Bitwise_Xor) > binary_op_precedence(.Bitwise_Or))
	testing.expect(t, binary_op_precedence(.Bitwise_Or) > logical_op_precedence(.And))
	testing.expect(t, logical_op_precedence(.And) > logical_op_precedence(.Or))
	testing.expect(t, logical_op_precedence(.Or) > logical_op_precedence(.Coalesce))
	testing.expect(t, logical_op_precedence(.Coalesce) > Precedence.Conditional)
	testing.expect(t, Precedence.Conditional > Precedence.Assign)

	// Associativity checks.
	testing.expect(t, precedence_is_right_associative(.Exponentiation))
	testing.expect(t, precedence_is_right_associative(.Conditional))
	testing.expect(t, precedence_is_right_associative(.Assign))
	testing.expect(t, precedence_is_left_associative(.Add))
	testing.expect(t, precedence_is_left_associative(.Multiply))
	testing.expect(t, precedence_is_left_associative(.Member))

	// Equality & comparison inverse involutions.
	eq_count := 0
	cmp_count := 0
	for op in Binary_Op {
		inv_eq, ok_eq := binary_op_inverse_equality(op)
		testing.expect_value(t, ok_eq, binary_op_is_equality(op))
		if ok_eq {
			eq_count += 1
			testing.expect(t, inv_eq != op)
			back, ok_back := binary_op_inverse_equality(inv_eq)
			testing.expect(t, ok_back)
			testing.expect_value(t, back, op)
		}

		inv_cmp, ok_cmp := binary_op_inverse_compare(op)
		testing.expect_value(t, ok_cmp, binary_op_is_compare(op))
		if ok_cmp {
			cmp_count += 1
			testing.expect(t, inv_cmp != op)
			back, ok_back := binary_op_inverse_compare(inv_cmp)
			testing.expect(t, ok_back)
			testing.expect_value(t, back, op)
		}
	}
	testing.expect_value(t, eq_count, 4)
	testing.expect_value(t, cmp_count, 4)

	// Assignment <-> Binary / Logical round-trips.
	bin_roundtrips := 0
	log_roundtrips := 0
	for op in Assignment_Op {
		bin, is_bin := assignment_op_to_binary_op(op)
		log, is_log := assignment_op_to_logical_op(op)
		testing.expect_value(t, is_log, assignment_op_is_logical(op))
		if is_bin {
			bin_roundtrips += 1
			back, ok := binary_op_to_assignment_op(bin)
			testing.expect(t, ok)
			testing.expect_value(t, back, op)
			testing.expect(t, assignment_op_is_arithmetic(op) || assignment_op_is_bitwise(op))
		}
		if is_log {
			log_roundtrips += 1
			testing.expect_value(t, logical_op_to_assignment_op(log), op)
		}
		if op == .Assign {
			testing.expect(t, !is_bin && !is_log)
		}
	}
	testing.expect_value(t, bin_roundtrips, 12)
	testing.expect_value(t, log_roundtrips, 3)

	// Operator classification spot checks.
	testing.expect(t, binary_op_is_arithmetic(.Addition))
	testing.expect(t, binary_op_is_arithmetic(.Exponential))
	testing.expect(t, !binary_op_is_arithmetic(.Bitwise_And))
	testing.expect(t, binary_op_is_bitwise(.Shift_Right_Zero_Fill))
	testing.expect(t, binary_op_is_bitwise(.Bitwise_Xor))
	testing.expect(t, !binary_op_is_bitwise(.Addition))
	testing.expect(t, binary_op_is_relational(.In))
	testing.expect(t, binary_op_is_relational(.Instanceof))
	testing.expect(t, !binary_op_is_relational(.Less_Than))
	testing.expect(t, unary_op_is_keyword(.Typeof))
	testing.expect(t, unary_op_is_keyword(.Void))
	testing.expect(t, unary_op_is_keyword(.Delete))
	testing.expect(t, !unary_op_is_keyword(.Logical_Not))
}

@(test)
test_symbol_flags_merging_matrix :: proc(t: ^testing.T) {
	VAR :: Symbol_Flags{.Function_Scoped_Variable}
	LET :: Symbol_Flags{.Block_Scoped_Variable}
	CONST :: Symbol_Flags{.Block_Scoped_Variable, .Const_Variable}
	FUNC :: Symbol_Flags{.Function}
	CLASS :: Symbol_Flags{.Class}
	IFACE :: Symbol_Flags{.Interface}
	TYPE_ALIAS :: Symbol_Flags{.Type_Alias}
	ENUM :: Symbol_Flags{.Regular_Enum}
	CONST_ENUM :: Symbol_Flags{.Const_Enum}
	ENUM_MEMBER :: Symbol_Flags{.Enum_Member}
	VAL_NS :: Symbol_Flags{.Value_Module}
	TYPE_NS :: Symbol_Flags{.Namespace_Module}
	IMPORT :: Symbol_Flags{.Import}
	TYPE_IMPORT :: Symbol_Flags{.Type_Import}

	Merge_Case :: struct {
		name:     string,
		a:        Symbol_Flags,
		b:        Symbol_Flags,
		expected: bool,
	}

	cases := [?]Merge_Case{
		// Valid JS/TS merges
		{"var / var", VAR, VAR, true},
		{"var / function", VAR, FUNC, true},
		{"function / function", FUNC, FUNC, true},
		{"interface / interface", IFACE, IFACE, true},
		{"interface / class", IFACE, CLASS, true},
		{"function / value namespace", FUNC, VAL_NS, true},
		{"function / type namespace", FUNC, TYPE_NS, true},
		{"class / value namespace", CLASS, VAL_NS, true},
		{"class / type namespace", CLASS, TYPE_NS, true},
		{"enum / value namespace", ENUM, VAL_NS, true},
		{"enum / type namespace", ENUM, TYPE_NS, true},
		{"enum / enum", ENUM, ENUM, true},
		{"const enum / const enum", CONST_ENUM, CONST_ENUM, true},
		{"value namespace / value namespace", VAL_NS, VAL_NS, true},
		{"type alias / let (disjoint spaces)", TYPE_ALIAS, LET, true},
		{"type alias / var (disjoint spaces)", TYPE_ALIAS, VAR, true},
		{"type alias / function (disjoint spaces)", TYPE_ALIAS, FUNC, true},
		{"interface / let (disjoint spaces)", IFACE, LET, true},
		{"type import / let (disjoint spaces)", TYPE_IMPORT, LET, true},
		{"type import / var (disjoint spaces)", TYPE_IMPORT, VAR, true},
		{"type import / function (disjoint spaces)", TYPE_IMPORT, FUNC, true},

		// Illegal JS/TS redeclarations / conflicts
		{"let / var", LET, VAR, false},
		{"let / let", LET, LET, false},
		{"const / const", CONST, CONST, false},
		{"let / const", LET, CONST, false},
		{"let / function", LET, FUNC, false},
		{"let / class", LET, CLASS, false},
		{"var / class", VAR, CLASS, false},
		{"class / function", CLASS, FUNC, false},
		{"class / class", CLASS, CLASS, false},
		{"interface / type alias", IFACE, TYPE_ALIAS, false},
		{"type alias / type alias", TYPE_ALIAS, TYPE_ALIAS, false},
		{"class / type alias", CLASS, TYPE_ALIAS, false},
		{"const enum / value namespace", CONST_ENUM, VAL_NS, false},
		{"const enum / regular enum", CONST_ENUM, ENUM, false},
		{"import / let", IMPORT, LET, false},
		{"import / var", IMPORT, VAR, false},
		{"import / function", IMPORT, FUNC, false},
		{"import / class", IMPORT, CLASS, false},
		{"import / interface", IMPORT, IFACE, false},
		{"import / type alias", IMPORT, TYPE_ALIAS, false},
		{"import / namespace", IMPORT, TYPE_NS, false},
		{"import / import", IMPORT, IMPORT, false},
		{"import / type import", IMPORT, TYPE_IMPORT, false},
		{"type import / type import", TYPE_IMPORT, TYPE_IMPORT, false},
		{"type import / interface", TYPE_IMPORT, IFACE, false},
		{"type import / type alias", TYPE_IMPORT, TYPE_ALIAS, false},
		{"type import / class", TYPE_IMPORT, CLASS, false},
		{"enum member / enum member", ENUM_MEMBER, ENUM_MEMBER, false},
	}

	for c in cases {
		testing.expectf(
			t,
			symbol_flags_can_merge(c.a, c.b) == c.expected,
			"can_merge(%s) expected %v",
			c.name,
			c.expected,
		)
		testing.expectf(
			t,
			symbol_flags_can_merge(c.b, c.a) == c.expected,
			"can_merge symmetric(%s) expected %v",
			c.name,
			c.expected,
		)
	}

	// Space & category helpers.
	testing.expect(t, symbol_flags_is_value(VAR))
	testing.expect(t, symbol_flags_is_value(IMPORT))
	testing.expect(t, !symbol_flags_is_value(IFACE))
	testing.expect(t, !symbol_flags_is_value(TYPE_IMPORT))

	testing.expect(t, symbol_flags_is_type(IFACE))
	testing.expect(t, symbol_flags_is_type(CLASS))
	testing.expect(t, symbol_flags_is_type(TYPE_ALIAS))
	testing.expect(t, symbol_flags_is_type(TYPE_IMPORT))
	testing.expect(t, !symbol_flags_is_type(VAR))
	testing.expect(t, !symbol_flags_is_type(FUNC))

	testing.expect(t, symbol_flags_is_namespace(VAL_NS))
	testing.expect(t, symbol_flags_is_namespace(TYPE_NS))
	testing.expect(t, symbol_flags_is_namespace(ENUM))
	testing.expect(t, !symbol_flags_is_namespace(CLASS))

	testing.expect(t, symbol_flags_is_variable(VAR))
	testing.expect(t, symbol_flags_is_variable(CONST))
	testing.expect(t, !symbol_flags_is_variable(FUNC))

	testing.expect(t, symbol_flags_is_block_scoped(LET))
	testing.expect(t, symbol_flags_is_block_scoped(CLASS))
	testing.expect(t, symbol_flags_is_block_scoped(ENUM))
	testing.expect(t, !symbol_flags_is_block_scoped(VAR))
	testing.expect(t, !symbol_flags_is_block_scoped(FUNC))
}

@(test)
test_scope_and_reference_flags :: proc(t: ^testing.T) {
	testing.expect(t, scope_flags_is_var({.Top}))
	testing.expect(t, scope_flags_is_var({.Function, .Strict_Mode}))
	testing.expect(t, scope_flags_is_var({.Class_Static_Block}))
	testing.expect(t, scope_flags_is_var({.TS_Module_Block}))
	testing.expect(t, !scope_flags_is_var({.Strict_Mode}))
	testing.expect(t, !scope_flags_is_var({.Catch_Clause}))

	testing.expect(t, scope_flags_is_block({}))
	testing.expect(t, scope_flags_is_block({.Strict_Mode}))
	testing.expect(t, !scope_flags_is_block({.Function}))
	testing.expect(t, scope_flags_is_strict_mode(scope_flags_with_strict_mode({}, true)))
	testing.expect(t, !scope_flags_is_strict_mode(scope_flags_with_strict_mode({}, false)))

	read_only := Reference_Flags{.Read}
	write_only := Reference_Flags{.Write}
	read_write := Reference_Flags{.Read, .Write}
	type_only := Reference_Flags{.Type}
	typeof_ref := Reference_Flags{.Read, .Value_As_Type}
	ns_ref := Reference_Flags{.Type, .Namespace}
	mem_write := Reference_Flags{.Read, .Member_Write_Target}

	testing.expect(t, reference_flags_is_read(read_only))
	testing.expect(t, reference_flags_is_read_only(read_only))
	testing.expect(t, !reference_flags_is_write(read_only))
	testing.expect(t, reference_flags_is_value(read_only))

	testing.expect(t, reference_flags_is_write(write_only))
	testing.expect(t, reference_flags_is_write_only(write_only))
	testing.expect(t, !reference_flags_is_read_only(write_only))
	testing.expect(t, reference_flags_is_value(write_only))

	testing.expect(t, reference_flags_is_read_write(read_write))
	testing.expect(t, !reference_flags_is_read_only(read_write))
	testing.expect(t, !reference_flags_is_write_only(read_write))

	testing.expect(t, reference_flags_is_type(type_only))
	testing.expect(t, !reference_flags_is_value(type_only))
	testing.expect(t, !reference_flags_is_read_only(type_only))
	testing.expect(t, !reference_flags_is_write_only(type_only))
	testing.expect(t, !reference_flags_is_read_only({}))
	testing.expect(t, !reference_flags_is_write_only({}))

	testing.expect(t, reference_flags_is_value_as_type(typeof_ref))
	testing.expect(t, reference_flags_is_namespace(ns_ref))
	testing.expect(t, reference_flags_is_member_write_target(mem_write))
}

@(test)
test_identifier_ascii_unicode_whitespace_and_keywords :: proc(t: ^testing.T) {
	// Verify 64-byte alignment of ASCII_ID_FLAGS LUT.
	testing.expect_value(t, uintptr(&ASCII_ID_FLAGS) % 64, uintptr(0))

	// Exhaustive 0..255 check for ASCII ID helpers.
	for b in 0 ..< 256 {
		ch := u8(b)
		expected_start := (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || ch == '$' || ch == '_'
		expected_cont := expected_start || (ch >= '0' && ch <= '9')
		testing.expect_value(t, is_ascii_id_start(ch), expected_start)
		testing.expect_value(t, is_ascii_id_continue(ch), expected_cont)
	}

	// Valid identifiers across 1/4/8/9/16/17-byte SWAR boundaries and Unicode planes.
	valid_names := [?]string{
		"a",
		"$",
		"_",
		"abcd",                  // 4B
		"abcdefgh",              // 8B
		"abcdefghi",             // 9B (1 + 8)
		"abcdefgh12345678",      // 16B
		"abcdefgh123456789",     // 17B (1 + 8 + 8)
		"$__foo_Bar_0123456789", // >17B
		"µ",                     // 2B Latin-1
		"é",                     // 2B Latin-1
		"É",                     // 2B Latin-1 upper
		"αβγΔ",                  // Greek
		"変数名",                  // CJK
		"ख",                     // 3B Devanagari
		"𐀀",                     // 4B Linear B (supplementary plane)
		"a\u200cb",              // ZWNJ in continue position
		"a\u200db",              // ZWJ in continue position
		"abcdefgh12345678αβ",    // ASCII >= 16B then Unicode
		"abcé",                  // ASCII 3B then Unicode
		"abcdefghé",             // ASCII 8B then Unicode (breaks 8B SWAR loop)
		"µAखB𐀀_9",              // Unicode start + mixed ASCII/Unicode
		"\u2118",                // Other_ID_Start (SCRIPT CAPITAL P)
		"a\u00b7b",              // Other_ID_Continue (MIDDLE DOT)
		"a\u30fb",               // Other_ID_Continue (KATAKANA MIDDLE DOT)
	}
	for s in valid_names {
		testing.expectf(t, is_identifier_name(s), "expected valid identifier: %q", s)
	}

	// Invalid identifiers.
	invalid_names := [?]string{
		"",
		"0",
		"9abc",
		"-a",
		"a-b",
		"abcd-efgh",           // invalid inside 8B SWAR chunk
		"abcdefgh1234567-",    // invalid at byte 16
		"abcdefgh12345678-",   // invalid at byte 17
		"a b",
		"\u200ca",             // ZWNJ NOT valid at start
		"\u200da",             // ZWJ NOT valid at start
		"£",                   // currency symbol
		"a£",                  // currency symbol in continue
		"৸",                   // non-ID number
		"𐄬",                   // 4B non-ID number
		"😀",                   // emoji start
		"foo😀bar",            // emoji mid
		"abcdefgh😀",          // emoji after 8B ASCII
		"\xff",                // invalid UTF-8 byte
		"abc\xff",             // invalid UTF-8 after ASCII
	}
	for s in invalid_names {
		testing.expectf(t, !is_identifier_name(s), "expected invalid identifier: %q", s)
	}

	// ZWNJ / ZWJ & U+2E2F Pattern_Syntax direct rune checks.
	testing.expect(t, !is_id_start(CHAR_ZWNJ))
	testing.expect(t, !is_id_start(CHAR_ZWJ))
	testing.expect(t, is_id_continue(CHAR_ZWNJ))
	testing.expect(t, is_id_continue(CHAR_ZWJ))
	testing.expect(t, !is_id_start(0x2E2F))
	testing.expect(t, !is_id_continue(0x2E2F))
	testing.expect(t, !is_identifier_name("\u2E2F"))
	testing.expect(t, !is_identifier_name("a\u2E2F"))
	testing.expect(t, !is_id_start(rune(-1)))
	testing.expect(t, !is_id_continue(rune(-1)))

	// Line terminators.
	testing.expect(t, is_line_terminator('\n'))
	testing.expect(t, is_line_terminator('\r'))
	testing.expect(t, is_line_terminator(CHAR_LS))
	testing.expect(t, is_line_terminator(CHAR_PS))
	testing.expect(t, !is_irregular_line_terminator('\n'))
	testing.expect(t, !is_irregular_line_terminator('\r'))
	testing.expect(t, is_irregular_line_terminator(CHAR_LS))
	testing.expect(t, is_irregular_line_terminator(CHAR_PS))
	testing.expect(t, !is_line_terminator(' '))
	testing.expect(t, !is_line_terminator(0x0085))

	// ECMAScript §12.2 WhiteSpace.
	ws_chars := [?]rune{' ', '\t', '\v', '\f', 0x00A0, 0xFEFF, 0x1680, 0x2000, 0x2003, 0x200A, 0x202F, 0x205F, 0x3000}
	for r in ws_chars {
		testing.expectf(t, is_white_space(r), "expected whitespace: U+%04X", u32(r))
	}
	non_ws_chars := [?]rune{'\n', '\r', CHAR_LS, CHAR_PS, 0x0085, 0x200B, 'a', '0', rune(-1)}
	for r in non_ws_chars {
		testing.expectf(t, !is_white_space(r), "expected non-whitespace: U+%04X", u32(r))
	}

	// Reserved, strict-reserved, contextual keywords & global objects.
	testing.expect(t, is_reserved_keyword("function"))
	testing.expect(t, is_reserved_keyword("class"))
	testing.expect(t, is_reserved_keyword("await"))
	testing.expect(t, is_reserved_keyword("yield"))
	testing.expect(t, !is_reserved_keyword("let"))
	testing.expect(t, !is_reserved_keyword("foo"))

	testing.expect(t, is_strict_reserved_keyword("let"))
	testing.expect(t, is_strict_reserved_keyword("static"))
	testing.expect(t, is_strict_reserved_keyword("interface"))
	testing.expect(t, is_strict_reserved_keyword("implements"))
	testing.expect(t, is_strict_reserved_keyword("private"))
	testing.expect(t, !is_strict_reserved_keyword("function"))
	testing.expect(t, !is_strict_reserved_keyword("foo"))

	testing.expect(t, is_contextual_keyword("async"))
	testing.expect(t, is_contextual_keyword("satisfies"))
	testing.expect(t, is_contextual_keyword("using"))
	testing.expect(t, is_contextual_keyword("type"))
	testing.expect(t, is_contextual_keyword("from"))
	testing.expect(t, !is_contextual_keyword("foo"))

	testing.expect(t, is_global_object("Infinity"))
	testing.expect(t, is_global_object("NaN"))
	testing.expect(t, is_global_object("globalThis"))
	testing.expect(t, is_global_object("undefined"))
	testing.expect(t, !is_global_object("Object"))
	testing.expect(t, !is_global_object("foo"))
}

@(test)
test_module_record_lifecycle_zero_leaks :: proc(t: ^testing.T) {
	test_alloc := context.allocator
	// Guard with panic_allocator to prove Module_Record never uses implicit context.allocator.
	context.allocator = runtime.panic_allocator()

	// Empty init/destroy must not allocate or leak.
	empty_mr: Module_Record
	module_record_init(&empty_mr, test_alloc)
	module_record_destroy(&empty_mr)

	mr: Module_Record
	module_record_init(&mr, test_alloc)
	defer module_record_destroy(&mr)

	mr.has_module_syntax = true
	mr.has_ts_export_assignment = true

	attrs := [1]Import_Attribute{
		{
			key   = Name_Span{name = str.JS_String("type"), span = span.from_bounds(30, 34)},
			value = Name_Span{name = str.JS_String("json"), span = span.from_bounds(36, 42)},
		},
	}

	// Add two requests for the same specifier and one for another specifier.
	err1 := module_record_add_requested_module(&mr, str.JS_String("./data.json"), Requested_Module{
		statement_span = span.from_bounds(0, 44),
		span           = span.from_bounds(15, 28),
		attributes     = attrs[:],
		is_type        = false,
		is_import      = true,
	})
	testing.expect_value(t, err1, runtime.Allocator_Error.None)

	err2 := module_record_add_requested_module(&mr, str.JS_String("./data.json"), Requested_Module{
		statement_span = span.from_bounds(45, 90),
		span           = span.from_bounds(65, 78),
		attributes     = nil,
		is_type        = true,
		is_import      = true,
	})
	testing.expect_value(t, err2, runtime.Allocator_Error.None)

	err3 := module_record_add_requested_module(&mr, str.JS_String("./other"), Requested_Module{
		statement_span = span.from_bounds(91, 120),
		span           = span.from_bounds(110, 119),
		attributes     = nil,
		is_type        = false,
		is_import      = false,
	})
	testing.expect_value(t, err3, runtime.Allocator_Error.None)

	// Populate all other lists and maps.
	_, imp_err := append(&mr.import_entries, Import_Entry{
		statement_span = span.from_bounds(0, 44),
		module_request = Name_Span{name = str.JS_String("./data.json"), span = span.from_bounds(15, 28)},
		import_name    = Import_Name{kind = .Default, name = Name_Span{name = str.JS_String("default"), span = span.from_bounds(7, 11)}},
		local_name     = Name_Span{name = str.JS_String("data"), span = span.from_bounds(7, 11)},
		is_type        = false,
	})
	testing.expect_value(t, imp_err, runtime.Allocator_Error.None)

	_, loc_err := append(&mr.local_export_entries, Export_Entry{
		statement_span = span.from_bounds(121, 140),
		span           = span.from_bounds(128, 138),
		export_name    = Name_Span{name = str.JS_String("foo"), span = span.from_bounds(130, 133)},
		local_name     = Name_Span{name = str.JS_String("foo"), span = span.from_bounds(130, 133)},
		import_kind    = .Null,
		export_kind    = .Name,
		local_kind     = .Name,
		has_module_req = false,
		is_type        = false,
	})
	testing.expect_value(t, loc_err, runtime.Allocator_Error.None)

	_, ind_err := append(&mr.indirect_export_entries, Export_Entry{
		statement_span = span.from_bounds(141, 175),
		span           = span.from_bounds(148, 154),
		module_request = Name_Span{name = str.JS_String("./other"), span = span.from_bounds(165, 174)},
		import_name    = Name_Span{name = str.JS_String("a"), span = span.from_bounds(150, 151)},
		export_name    = Name_Span{name = str.JS_String("b"), span = span.from_bounds(155, 156)},
		import_kind    = .Name,
		export_kind    = .Name,
		local_kind     = .Null,
		has_module_req = true,
		is_type        = true,
	})
	testing.expect_value(t, ind_err, runtime.Allocator_Error.None)

	_, star_err := append(&mr.star_export_entries, Export_Entry{
		statement_span = span.from_bounds(176, 200),
		span           = span.from_bounds(176, 200),
		module_request = Name_Span{name = str.JS_String("./other"), span = span.from_bounds(190, 199)},
		import_kind    = .All_But_Default,
		export_kind    = .Null,
		local_kind     = .Null,
		has_module_req = true,
		is_type        = false,
	})
	testing.expect_value(t, star_err, runtime.Allocator_Error.None)

	mr.exported_bindings["foo"] = span.from_bounds(130, 133)

	_, dyn_err := append(&mr.dynamic_imports, Dynamic_Import_Entry{
		span                = span.from_bounds(201, 220),
		expr_span           = span.from_bounds(208, 219),
		specifier           = str.JS_String("./lazy.js"),
		is_static_specifier = true,
	})
	testing.expect_value(t, dyn_err, runtime.Allocator_Error.None)

	_, eq_err := append(&mr.ts_import_equals, Ts_Import_Equals_Entry{
		statement_span      = span.from_bounds(221, 260),
		module_request_span = span.from_bounds(245, 258),
		local_name          = Name_Span{name = str.JS_String("fs"), span = span.from_bounds(228, 230)},
		module_request      = str.JS_String("node:fs"),
		is_type             = false,
		is_external_module  = true,
	})
	testing.expect_value(t, eq_err, runtime.Allocator_Error.None)

	_, meta_err := append(&mr.import_metas, span.from_bounds(261, 272))
	testing.expect_value(t, meta_err, runtime.Allocator_Error.None)

	// Assertions on populated state.
	testing.expect(t, mr.has_module_syntax)
	testing.expect(t, mr.has_ts_export_assignment)
	testing.expect_value(t, len(mr.requested_modules), 2)
	testing.expect_value(t, len(mr.requested_modules["./data.json"]), 2)
	testing.expect_value(t, len(mr.requested_modules["./data.json"][0].attributes), 1)
	testing.expect_value(t, len(mr.requested_modules["./other"]), 1)
	testing.expect_value(t, len(mr.import_entries), 1)
	testing.expect_value(t, len(mr.local_export_entries), 1)
	testing.expect_value(t, len(mr.indirect_export_entries), 1)
	testing.expect_value(t, len(mr.star_export_entries), 1)
	testing.expect_value(t, len(mr.exported_bindings), 1)
	testing.expect_value(t, len(mr.dynamic_imports), 1)
	testing.expect_value(t, len(mr.ts_import_equals), 1)
	testing.expect_value(t, len(mr.import_metas), 1)
}
