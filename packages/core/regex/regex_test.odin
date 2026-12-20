package regex

import "base:runtime"
import "core:mem"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import sp "mimir:span"

// =============================================================================
// Test Helpers
// =============================================================================

@(private = "file")
format_to_string :: proc(p: ^Pattern, allocator: mem.Allocator) -> string {
	sb := strings.builder_make(0, 64, allocator)
	err := format_pattern(strings.to_writer(&sb), p)
	assert(err == .None)
	return strings.to_string(sb)
}

@(private = "file")
must_parse_literal :: proc(
	t: ^testing.T,
	a: ^arena.Arena,
	pattern: string,
	flags: string = "",
	opts: Parse_Options = {},
) -> Parse_Result {
	bag: diag.Diag_Bag
	_ = diag.bag_init(&bag, {}, arena.allocator(a))
	res := parse_literal(a, pattern, flags, opts, &bag)
	testing.expectf(
		t,
		!res.has_errors && res.pattern != nil && len(bag.items) == 0,
		"/%s/%s should parse cleanly, got %d diagnostics",
		pattern,
		flags,
		len(bag.items),
	)
	return res
}

@(private = "file")
must_fail_literal :: proc(
	t: ^testing.T,
	a: ^arena.Arena,
	pattern: string,
	flags: string = "",
	expected_code: diag.Diag_Code = diag.DIAG_NONE,
	opts: Parse_Options = {},
) -> []diag.Diagnostic {
	bag: diag.Diag_Bag
	_ = diag.bag_init(&bag, {}, arena.allocator(a))
	res := parse_literal(a, pattern, flags, opts, &bag)
	testing.expectf(
		t,
		res.has_errors && res.pattern == nil && len(bag.items) > 0,
		"/%s/%s should fail to parse",
		pattern,
		flags,
	)
	if expected_code != diag.DIAG_NONE && len(bag.items) > 0 {
		testing.expectf(
			t,
			bag.items[0].code == expected_code,
			"/%s/%s: got code %v, want %v (tag=%s)",
			pattern,
			flags,
			bag.items[0].code,
			expected_code,
			bag.items[0].tag,
		)
	}
	return bag.items[:]
}

// =============================================================================
// 1. AST Layout, 16B Unions, Zero Map / Zero Dynamic (`core:reflect`), Sorted Tables
// =============================================================================

@(private = "file")
check_no_map_or_dynamic :: proc(
	t: ^testing.T,
	ti: ^runtime.Type_Info,
	visited: ^map[typeid]bool,
) {
	if ti == nil {
		return
	}
	if ti.id in visited^ {
		return
	}
	visited^[ti.id] = true

	base := runtime.type_info_base(ti)
	#partial switch v in base.variant {
	case ^runtime.Type_Info_Map:
		testing.expectf(t, false, "Reachable regex AST type %v contains forbidden map", ti.id)
	case ^runtime.Type_Info_Dynamic_Array:
		testing.expectf(t, false, "Reachable regex AST type %v contains forbidden [dynamic]", ti.id)
	case ^runtime.Type_Info_Pointer:
		check_no_map_or_dynamic(t, v.elem, visited)
	case ^runtime.Type_Info_Slice:
		check_no_map_or_dynamic(t, v.elem, visited)
	case ^runtime.Type_Info_Array:
		check_no_map_or_dynamic(t, v.elem, visited)
	case ^runtime.Type_Info_Struct:
		for i in 0 ..< int(v.field_count) {
			check_no_map_or_dynamic(t, v.types[i], visited)
		}
	case ^runtime.Type_Info_Union:
		for variant in v.variants {
			check_no_map_or_dynamic(t, variant, visited)
		}
	}
}

@(test)
test_ast_reflect_invariants :: proc(t: ^testing.T) {
	// Verify 16B/8B union layouts via runtime reflection.
	for tid in ([?]typeid{Term, Class_Content, Node}) {
		ti := type_info_of(tid)
		testing.expect_value(t, ti.size, 16)
		testing.expect_value(t, ti.align, 8)
		u, is_union := runtime.type_info_base(ti).variant.(^runtime.Type_Info_Union)
		testing.expect(t, is_union, "Expected union type")
		if is_union {
			for v in u.variants {
				ptr, is_ptr := runtime.type_info_base(v).variant.(^runtime.Type_Info_Pointer)
				testing.expectf(t, is_ptr, "Union %v variant %v must be ^Struct", tid, v.id)
				if is_ptr {
					st, is_struct := runtime.type_info_base(ptr.elem).variant.(^runtime.Type_Info_Struct)
					testing.expectf(t, is_struct, "Union %v variant %v must point to struct", tid, v.id)
					if is_struct && st.field_count > 0 {
						testing.expectf(
							t,
							st.names[0] == "span" && st.offsets[0] == 0 && st.types[0].id == sp.Span,
							"Node %v must start with span: sp.Span at offset 0",
							ptr.elem.id,
						)
					}
				}
			}
		}
	}

	// Verify zero map and zero [dynamic] anywhere reachable from Pattern, Parse_Result, or Node.
	visited := make(map[typeid]bool, 64, context.allocator)
	defer delete(visited)
	check_no_map_or_dynamic(t, type_info_of(Pattern), &visited)
	check_no_map_or_dynamic(t, type_info_of(Parse_Result), &visited)
	check_no_map_or_dynamic(t, type_info_of(Node), &visited)
	check_no_map_or_dynamic(t, type_info_of(Flags), &visited)

	// Verify Flag enum bit positions match ast.RegExp_Flag 1:1.
	testing.expect_value(t, u8(Flag.Global), u8(0))
	testing.expect_value(t, u8(Flag.Ignore_Case), u8(1))
	testing.expect_value(t, u8(Flag.Multiline), u8(2))
	testing.expect_value(t, u8(Flag.Dot_All), u8(3))
	testing.expect_value(t, u8(Flag.Unicode), u8(4))
	testing.expect_value(t, u8(Flag.Sticky), u8(5))
	testing.expect_value(t, u8(Flag.Has_Indices), u8(6))
	testing.expect_value(t, u8(Flag.Unicode_Sets), u8(7))
}

@(test)
test_unicode_property_tables_sorted :: proc(t: ^testing.T) {
	tables := [?][]string{
		GC_PROPERTY_VALUES[:],
		SCRIPT_PROPERTY_VALUES[:],
		BINARY_UNICODE_PROPERTIES[:],
		BINARY_UNICODE_PROPERTIES_OF_STRINGS[:],
	}
	for tbl in tables {
		for i in 1 ..< len(tbl) {
			testing.expectf(
				t,
				tbl[i - 1] < tbl[i],
				"Unicode property table out of order at %d: %q >= %q",
				i,
				tbl[i - 1],
				tbl[i],
			)
		}
		// Spot-check every entry is found by bsearch_str.
		for s in tbl {
			testing.expectf(t, bsearch_str(tbl, s), "bsearch_str failed to find %q", s)
		}
	}
	testing.expect_value(t, len(BINARY_UNICODE_PROPERTIES_OF_STRINGS), 7)
}

@(test)
test_panic_allocator_zero_implicit_alloc :: proc(t: ^testing.T) {
	ar: arena.Arena
	testing.expect_value(t, arena.init(&ar), nil)
	defer arena.destroy(&ar)

	saved := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = saved

	bag: diag.Diag_Bag
	_ = diag.bag_init(&bag, {}, arena.allocator(&ar))

	// Valid patterns across Annex B, u, v, ES2025 modifiers, duplicate named groups, large spill (>256 cp).
	cases := [?]struct {
		pattern: string,
		flags:   string,
	}{
		{"", ""},
		{`^(?<year>\d{4})-(?<month>\d{2})|(?<month>\d{2})/(?<year>\d{4})$`, "gu"},
		{`[\p{Basic_Emoji}&&\q{ab|c|}]`, "v"},
		{`(?im-s:^foo\A\z\Z$)`, "v"},
		{`a{18446744073709551616`, ""},
		// > 256 code points to exercise Reader arena spill & Small_Buf arena spill.
		{
			`(a|b|c|d|e|f|g|h|i|j|k|l)(?<g1>a)(?<g2>b)(?<g3>c)(?<g4>d)(?<g5>e)(?<g6>f)(?<g7>g)(?<g8>h)` +
			`(?<g9>i)(?<g10>j)(?<g11>k)(?<g12>l)(?<g13>m)(?<g14>n)(?<g15>o)(?<g16>p)(?<g17>q)(?<g18>r)` +
			`[a-zA-Z0-9_\-\.\+\*\?\^\$\(\)\[\]\{\}\|\\\/abcdefghijklmnopqrstuvwxyz0123456789]` +
			`abcdefghijklmnopqrstuvwxyz0123456789abcdefghijklmnopqrstuvwxyz0123456789`,
			"u",
		},
	}

	for tc in cases {
		res := parse_literal(&ar, tc.pattern, tc.flags, {}, &bag)
		testing.expect(t, !res.has_errors && res.pattern != nil)
	}

	// Constructor literal with escapes (`\u0075` -> `u`, `\x41` -> `A`, `\\u13A0` -> regex `\u13A0`).
	cres := parse_constructor(&ar, `"(?<\\u13A0>\\p{\x41SCII})\\k<\\u13A0>"`, `"\u0075"`, true, {}, &bag)
	testing.expect(t, !cres.has_errors && cres.pattern != nil)

	// Error paths must also never touch context.allocator.
	eres := parse_literal(&ar, `(?<x>a)(?<x>b)`, "u", {}, &bag)
	testing.expect(t, eres.has_errors)
	fres, fok := parse_flags("uv", {}, &bag)
	testing.expect(t, !fok && fres == {})
}

// =============================================================================
// 2. Flags Validation
// =============================================================================

@(test)
test_flags_valid_and_invalid :: proc(t: ^testing.T) {
	ar: arena.Arena
	testing.expect_value(t, arena.init(&ar), nil)
	defer arena.destroy(&ar)

	valid := [?]struct {
		text: string,
		want: Flags,
	}{
		{"", {}},
		{"g", {.Global}},
		{"dgimsuy", {.Has_Indices, .Global, .Ignore_Case, .Multiline, .Dot_All, .Unicode, .Sticky}},
		{"dgimsvy", {.Has_Indices, .Global, .Ignore_Case, .Multiline, .Dot_All, .Unicode_Sets, .Sticky}},
		{"vg", {.Unicode_Sets, .Global}},
		{"u", {.Unicode}},
	}
	for tc in valid {
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, arena.allocator(&ar))
		got, ok := parse_flags(tc.text, {flags_base_offset = 10}, &bag)
		testing.expect(t, ok)
		testing.expect_value(t, got, tc.want)
		testing.expect_value(t, len(bag.items), 0)
	}

	invalid := [?]struct {
		text:  string,
		start: u32,
		end:   u32,
	}{
		{"uv", 11, 12},
		{"vu", 11, 12},
		{"uu", 11, 12},
		{"vv", 11, 12},
		{"gg", 11, 12},
		{"z", 10, 11},
		{"gZ", 11, 12},
		{"$", 10, 11},
		{"g😀", 11, 15},
	}
	for tc in invalid {
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, arena.allocator(&ar))
		_, ok := parse_flags(tc.text, {flags_base_offset = 10}, &bag)
		testing.expectf(t, !ok, "flags %q should fail", tc.text)
		testing.expect_value(t, len(bag.items), 1)
		if len(bag.items) == 1 {
			testing.expect_value(t, bag.items[0].code, diag.DIAG_R_INVALID_FLAGS)
			testing.expect_value(t, bag.items[0].span, sp.from_bounds(tc.start, tc.end))
		}
	}
}

// =============================================================================
// 3. Annex B vs Unicode (`u`) Mode, Oversized/Incomplete Quantifiers, Backrefs
// =============================================================================

@(test)
test_annex_b_vs_unicode_and_quantifiers :: proc(t: ^testing.T) {
	ar: arena.Arena
	testing.expect_value(t, arena.init(&ar), nil)
	defer arena.destroy(&ar)

	// Pass cases (Annex B & u/v)
	pass_cases := [?]struct {
		pattern: string,
		flags:   string,
	}{
		{"", ""},
		{"a+b*?c{1}d{2,}e{3,4}?", ""},
		{"x{9007199254740991}", ""},
		{"x{9007199254740991,9007199254740991}", "u"},
		{"(?=a){1}", ""},
		{"(?!a){1}", ""},
		{"a{1", ""},
		{"a|{", ""},
		{"a{,", ""},
		{"a{1,", ""},
		{"a]", ""},
		{"a}", ""},
		{"[a-c]]", ""},
		{`[\d-\D]`, ""},
		{`\c0`, ""},
		{`[\c0]`, ""},
		{`[\cA]`, "u"},
		{`[\cz]`, "u"},
		{`[\cA-\cZ]`, "u"},
		{`()\01`, ""},
		{`\0`, ""},
		{`\0`, "u"},
		{`\u`, ""},
		{`\u{`, ""},
		{`\u{1f600}`, ""},
		{`\u{1f600}`, "u"},
		{`\1`, ""},
		{`\1()`, ""},
		{`\1()`, "u"},
		{`\k<a>`, ""},
		{`\k<4>`, ""},
		{`(?<a>)\k<a>`, ""},
		{`(?<a>)\k<a>`, "u"},
		{`a{18446744073709551616`, ""},
		{`a{18446744073709551616,`, ""},
		{`a{1,18446744073709551616`, ""},
		{`a{18446744073709551616x}`, ""},
		{`{18446744073709551616`, ""},
	}
	for tc in pass_cases {
		_ = must_parse_literal(t, &ar, tc.pattern, tc.flags)
		arena.reset(&ar)
	}

	// Incomplete oversized quantifiers must produce literal chars in Annex B and fail in u/v.
	for pat in ([?]string{
		"a{18446744073709551616",
		"a{18446744073709551616,",
		"a{1,18446744073709551616",
		"a{18446744073709551616x}",
		"{18446744073709551616",
	}) {
		res := must_parse_literal(t, &ar, pat, "")
		terms := res.pattern.body.body[0].body
		testing.expect_value(t, len(terms), len(pat))
		for term, i in terms {
			ch, is_ch := term.(^Character)
			testing.expect(t, is_ch)
			if is_ch {
				testing.expect_value(t, ch.value, u32(pat[i]))
			}
		}
		_ = must_fail_literal(t, &ar, pat, "u")
		_ = must_fail_literal(t, &ar, pat, "v")
		arena.reset(&ar)
	}

	// Oversized decimal backreferences: fail in u/v, fallback cleanly in Annex B.
	for pat in ([?]string{
		`()\4294967295`,
		`()\4294967296`,
		`()\4294967297`,
		`()\18446744073709551615`,
		`()\18446744073709551616`,
		`()\999999999999999999999999999999999999`,
	}) {
		_ = must_fail_literal(t, &ar, pat, "u", diag.DIAG_R_INVALID_REFERENCE)
		_ = must_fail_literal(t, &ar, pat, "v", diag.DIAG_R_INVALID_REFERENCE)
		res := must_parse_literal(t, &ar, pat, "")
		formatted := format_to_string(res.pattern, context.allocator)
		testing.expect_value(t, formatted, pat)
		delete(formatted)
		arena.reset(&ar)
	}

	// Fail cases with specific error codes.
	fail_cases := [?]struct {
		pattern: string,
		flags:   string,
		code:    diag.Diag_Code,
	}{
		{"a)", "", diag.DIAG_R_INVALID_PATTERN},
		{"a]", "u", diag.DIAG_R_INVALID_PATTERN},
		{"a}", "u", diag.DIAG_R_INVALID_PATTERN},
		{`a\`, "", diag.DIAG_R_INVALID_ESCAPE},
		{`a\`, "u", diag.DIAG_R_INVALID_ESCAPE},
		{`a\`, "v", diag.DIAG_R_INVALID_ESCAPE},
		{"+", "u", diag.DIAG_R_INVALID_QUANTIFIER},
		{"a|+", "", diag.DIAG_R_INVALID_QUANTIFIER},
		{"a{2,1}", "", diag.DIAG_R_INVALID_QUANTIFIER},
		{"x{9007199254740992}", "", diag.DIAG_R_INVALID_QUANTIFIER},
		{"x{9007199254740991,9007199254740992}", "", diag.DIAG_R_INVALID_QUANTIFIER},
		{"x{99999999999999999999999999999999999999999999999999}", "", diag.DIAG_R_INVALID_QUANTIFIER},
		{"(?=a){1}", "u", diag.DIAG_R_INVALID_QUANTIFIER},
		{"(?!a){1}", "u", diag.DIAG_R_INVALID_QUANTIFIER},
		{"(", "", diag.DIAG_R_UNCLOSED_GROUP},
		{"(?=a", "", diag.DIAG_R_UNCLOSED_GROUP},
		{"(?<!a", "", diag.DIAG_R_UNCLOSED_GROUP},
		{"a(?:", "", diag.DIAG_R_UNCLOSED_GROUP},
		{"(?<a>", "", diag.DIAG_R_UNCLOSED_GROUP},
		{"[", "", diag.DIAG_R_INVALID_CHAR_CLASS},
		{"[z-a]", "", diag.DIAG_R_INVALID_CHAR_CLASS},
		{"[a--b]", "", diag.DIAG_R_INVALID_CHAR_CLASS},
		{`[\d-z]`, "u", diag.DIAG_R_INVALID_CHAR_CLASS},
		{`[a-\d]`, "u", diag.DIAG_R_INVALID_CHAR_CLASS},
		{`[\c1]`, "u", diag.DIAG_R_INVALID_CHAR_CLASS},
		{`()\01`, "u", diag.DIAG_R_INVALID_ESCAPE},
		{`\c0`, "u", diag.DIAG_R_INVALID_ESCAPE},
		{`\ua`, "u", diag.DIAG_R_INVALID_ESCAPE},
		{`\u{110000}`, "u", diag.DIAG_R_INVALID_ESCAPE},
		{`\u{FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF}`, "u", diag.DIAG_R_INVALID_ESCAPE},
		{`\1`, "u", diag.DIAG_R_INVALID_REFERENCE},
		{`()\2`, "u", diag.DIAG_R_INVALID_REFERENCE},
		{`\k<a>`, "u", diag.DIAG_R_INVALID_REFERENCE},
		{`(?<foo>)\k<bar>`, "u", diag.DIAG_R_INVALID_REFERENCE},
		{`(?<foo>)\k<bar>`, "", diag.DIAG_R_INVALID_REFERENCE},
	}
	for tc in fail_cases {
		_ = must_fail_literal(t, &ar, tc.pattern, tc.flags, tc.code)
		arena.reset(&ar)
	}
}

// =============================================================================
// 4. Buffer Boundaries (`\A`, `\z`, `\Z`)
// =============================================================================

@(test)
test_buffer_boundaries :: proc(t: ^testing.T) {
	ar: arena.Arena
	testing.expect_value(t, arena.init(&ar), nil)
	defer arena.destroy(&ar)

	// In u/v mode: \A, \z, \Z are Boundary_Assertion nodes, non-quantifiable, invalid in [].
	for flags in ([?]string{"u", "v"}) {
		res := must_parse_literal(t, &ar, `\Afoo\Z\z`, flags)
		terms := res.pattern.body.body[0].body
		testing.expect_value(t, len(terms), 6)

		b0, ok0 := terms[0].(^Boundary_Assertion)
		testing.expect(t, ok0 && b0.kind == .Start_Buffer)
		b4, ok4 := terms[4].(^Boundary_Assertion)
		testing.expect(t, ok4 && b4.kind == .End_Buffer_Optional_Newline)
		b5, ok5 := terms[5].(^Boundary_Assertion)
		testing.expect(t, ok5 && b5.kind == .End_Buffer)

		_ = must_fail_literal(t, &ar, `\A*`, flags, diag.DIAG_R_INVALID_QUANTIFIER)
		_ = must_fail_literal(t, &ar, `\z+`, flags, diag.DIAG_R_INVALID_QUANTIFIER)
		_ = must_fail_literal(t, &ar, `\Z{2}`, flags, diag.DIAG_R_INVALID_QUANTIFIER)
		_ = must_fail_literal(t, &ar, `[\A]`, flags)
		_ = must_fail_literal(t, &ar, `[\z\Z]`, flags)
		arena.reset(&ar)
	}

	// In Annex B mode: \A, \z, \Z are identity escapes (quantifiable & allowed in []).
	res := must_parse_literal(t, &ar, `\A*\z+\Z{2}[\A\z\Z]`, "")
	terms := res.pattern.body.body[0].body
	testing.expect_value(t, len(terms), 4)
	q0, ok0 := terms[0].(^Quantifier)
	testing.expect(t, ok0)
	if ok0 {
		ch, is_ch := q0.body.(^Character)
		testing.expect(t, is_ch && ch.kind == .Identifier && ch.value == 'A')
	}
}

// =============================================================================
// 5. `v`-Mode Unicode Sets (`--`, `&&`, `\q{...}`, `MayContainStrings`) & Properties
// =============================================================================

@(test)
test_v_mode_sets_and_unicode_properties :: proc(t: ^testing.T) {
	ar: arena.Arena
	testing.expect_value(t, arena.init(&ar), nil)
	defer arena.destroy(&ar)

	// Valid v-mode sets and MayContainStrings propagation.
	pass_v := [?]struct {
		pattern:     string,
		want_string: bool,
	}{
		{`[a-z]`, false},
		{`[\q{}]`, true},
		{`[\q{a|b}]`, false},
		{`[\q{ab}]`, true},
		{`[\p{Basic_Emoji}]`, true},
		{`[[\q{ab}]&&[a-z]]`, false},
		{`[[\q{ab}]&&\p{Basic_Emoji}]`, true},
		{`[[\q{ab}]--[a-z]]`, true},
		{`[[a-z]--[\q{ab}]]`, false},
		{`[[^\q{ng}&&\q{o|k}]]`, false},
		{`[[^\q{o|k}--\q{ng}]]`, false},
		{`[a&&b&&c]`, false},
		{`[a--b--c]`, false},
		{`[[a-z]--b--c]`, false},
		{`[a-z0-9[.\]]]`, false},
	}
	for tc in pass_v {
		res := must_parse_literal(t, &ar, tc.pattern, "v")
		cc, is_cc := res.pattern.body.body[0].body[0].(^Character_Class)
		testing.expectf(t, is_cc, "/%s/v should parse to Character_Class", tc.pattern)
		if is_cc {
			testing.expectf(
				t,
				cc.strings == tc.want_string,
				"/%s/v: strings=%v, want %v",
				tc.pattern,
				cc.strings,
				tc.want_string,
			)
		}
		arena.reset(&ar)
	}

	// Verify class set errors and forbidden negated strings.
	fail_v := [?]struct {
		pattern: string,
		flags:   string,
		code:    diag.Diag_Code,
	}{
		{`\p{Basic_Emoji}`, "u", diag.DIAG_R_INVALID_PROPERTY},
		{`\P{Basic_Emoji}`, "v", diag.DIAG_R_INVALID_PROPERTY},
		{`\p{Foo=Bar}`, "u", diag.DIAG_R_INVALID_PROPERTY},
		{`\p{Foo}`, "u", diag.DIAG_R_INVALID_PROPERTY},
		{`\p{foo1bar}`, "v", diag.DIAG_R_INVALID_PROPERTY},
		{`\p{Script=}`, "v", diag.DIAG_R_INVALID_PROPERTY},
		{`\p{Script=Latin`, "v", diag.DIAG_R_INVALID_PROPERTY},
		{`\p{ASCII=}`, "v", diag.DIAG_R_INVALID_PROPERTY},
		{`\p{}`, "v", diag.DIAG_R_INVALID_PROPERTY},
		{`[^\p{Basic_Emoji}]`, "v", diag.DIAG_R_INVALID_CHAR_CLASS},
		{`[[^\p{Basic_Emoji}]]`, "v", diag.DIAG_R_INVALID_CLASS_SET},
		{`[^\q{}]`, "v", diag.DIAG_R_INVALID_CHAR_CLASS},
		{`[[^\q{ng}]]`, "v", diag.DIAG_R_INVALID_CLASS_SET},
		{`[[^\q{a|}]]`, "v", diag.DIAG_R_INVALID_CLASS_SET},
		{`[[^\q{}&&\q{ng}]]`, "v", diag.DIAG_R_INVALID_CLASS_SET},
		{`[[^\q{ng}--\q{o|k}]]`, "v", diag.DIAG_R_INVALID_CLASS_SET},
		{`[[z-a]]`, "v", diag.DIAG_R_INVALID_CLASS_SET},
		{`[&&]`, "v", diag.DIAG_R_INVALID_CLASS_SET},
		{`[a&&&b]`, "v", diag.DIAG_R_INVALID_CLASS_SET},
		{`[a&&]`, "v", diag.DIAG_R_INVALID_CLASS_SET},
		{`[a&&b--c]`, "v", diag.DIAG_R_INVALID_CLASS_SET},
		{`[a--b&&c]`, "v", diag.DIAG_R_INVALID_CLASS_SET},
		{`[\q{]`, "v", diag.DIAG_R_INVALID_CLASS_SET},
		{`[\q{\a}]`, "v", diag.DIAG_R_INVALID_CLASS_SET},
		{`[a-]`, "v", diag.DIAG_R_INVALID_CHAR_CLASS},
		{`[a-b&&c]`, "v", diag.DIAG_R_INVALID_CHAR_CLASS},
		// Double punctuator rejection inside v-mode class (e.g. `!!`, `##`, `~~`).
		{`[!!]`, "v", diag.DIAG_R_INVALID_CLASS_SET},
		{`[~~]`, "v", diag.DIAG_R_INVALID_CLASS_SET},
	}
	for tc in fail_v {
		_ = must_fail_literal(t, &ar, tc.pattern, tc.flags, tc.code)
		arena.reset(&ar)
	}

	// Valid Unicode properties + aliases (including Unicode 16/17 scripts in Oxc table).
	for pat in ([?]string{
		`\p{Emoji_Presentation}\P{Script_Extensions=Latin}\p{Sc}|\p{P}`,
		`^\p{General_Category=cntrl}+$`,
		`\p{sc=Seal}\p{Script=Jurchen}\p{scx=Jurc}`,
		`\p{sc=Pcun}\P{Script_Extensions=Proto_Cuneiform}`,
	}) {
		_ = must_parse_literal(t, &ar, pat, "u")
		arena.reset(&ar)
	}
}

// =============================================================================
// 6. ES2025 Duplicate Named Capture Groups & Modifiers
// =============================================================================

@(test)
test_es2025_duplicate_named_groups_and_modifiers :: proc(t: ^testing.T) {
	ar: arena.Arena
	testing.expect_value(t, arena.init(&ar), nil)
	defer arena.destroy(&ar)

	// Valid ES2025 duplicate named groups in separate alternatives.
	for pat in ([?]string{
		`(?<n1>..)|(?<n1>..)`,
		`(?<year>[0-9]{4})-[0-9]{2}|[0-9]{2}-(?<year>[0-9]{4})`,
		`(?:(?<a>x)|(?<a>y))\k<a>`,
		`(?:(?<x>a)|(?<y>a)(?<x>b))(?:(?<z>c)|(?<z>d))`,
		`(?:(?:(?<x>a)|(?<x>b)|c)\k<x>){2}`,
		`(?<x>a)|(?:(?<x>b)|(?<x>c))`,
		`(?<Ꭰ>)|(?<\u13A0>)`,
	}) {
		_ = must_parse_literal(t, &ar, pat, "u")
		arena.reset(&ar)
	}

	// Invalid duplicate named groups (incl. Oxc misc fail fixtures) must emit DIAG_R_DUPLICATE_GROUP_NAME with .Prev_Decl label.
	for pat in ([?]string{
		`(?<n>.)(?<n>..)`,
		`(?<x>a|(?<x>b))`,
		`(?<x>a)[[a]\q{b|c}](?<x>d)`,
		`(?:(?<x>a)|b)(?:c|(?<x>d))`,
		`(?:(?<x>a)|(?<x>b))(?<x>c)`,
		`(?<x>a)(?:(?<x>b)|(?<x>c))`,
		`(?:(?:(?<x>a)|(?<x>b))|(?:))(?<x>c)`,
		`(?<Ꭰ>)(?<\u13A0>)`,
	}) {
		flags := "v" if strings.contains(pat, `\q{`) else "u"
		diags := must_fail_literal(t, &ar, pat, flags, diag.DIAG_R_DUPLICATE_GROUP_NAME)
		testing.expect_value(t, len(diags[0].labels), 1)
		if len(diags[0].labels) == 1 {
			testing.expect_value(t, diags[0].labels[0].kind, diag.Label_Kind.Prev_Decl)
		}
		arena.reset(&ar)
	}

	// Reports the LATEST earlier conflicting group in `(?:(?<a>x)|(?<a>y))(?<a>z)`.
	diags := must_fail_literal(t, &ar, `(?:(?<a>x)|(?<a>y))(?<a>z)`, "u", diag.DIAG_R_DUPLICATE_GROUP_NAME)
	testing.expect_value(t, diags[0].span, sp.from_bounds(22, 23))
	testing.expect_value(t, diags[0].labels[0].span, sp.from_bounds(14, 15))
	arena.reset(&ar)

	// Escaped group names & surrogate pair group name validation.
	for tc in ([?]struct {
		pattern: string,
		flags:   string,
		name:    string,
	}{
		{`(?<Ꭰ>)\k<\u13A0>`, "", "Ꭰ"},
		{`(?<\u13A0>)\k<Ꭰ>`, "", "Ꭰ"},
		{`(?<\u{13A0}>)\k<\u13A0>`, "u", "Ꭰ"},
		{`(?<𝒜>)\k<\uD835\uDC9C>`, "u", "𝒜"},
		{`(?<𝒜>)\k<𝒜>`, "", "𝒜"},
	}) {
		res := must_parse_literal(t, &ar, tc.pattern, tc.flags)
		terms := res.pattern.body.body[0].body
		cg, is_cg := terms[0].(^Capturing_Group)
		nr, is_nr := terms[1].(^Named_Reference)
		testing.expect(t, is_cg && is_nr)
		if is_cg && is_nr {
			testing.expect_value(t, cg.name, tc.name)
			testing.expect_value(t, nr.name, tc.name)
		}
		arena.reset(&ar)
	}

	// Non-ID surrogate pair in group name -> DIAG_R_INVALID_SURROGATE.
	_ = must_fail_literal(t, &ar, `(?<🌚>)`, "", diag.DIAG_R_INVALID_SURROGATE)
	_ = must_fail_literal(t, &ar, `(?<_🌚>)`, "", diag.DIAG_R_INVALID_SURROGATE)
	arena.reset(&ar)

	// ES2025 modifiers: valid + capture count check + invalid cases.
	for pat in ([?]string{
		`(?:.)`,
		`(?s:.)`,
		`(?ism:.)`,
		`(?-s:.)`,
		`(?-smi:.)`,
		`(?s-im:.)`,
		`(?im-s:.)`,
		`(?ims-:.)`,
	}) {
		res := must_parse_literal(t, &ar, pat, "v")
		testing.expect_value(t, res.num_capturing_groups, u32(0))
		arena.reset(&ar)
	}

	// Modifier groups do not increment capture count (`regexp-modifier-group-capture-count.js`).
	_ = must_fail_literal(t, &ar, `(?i:a)(?m:b)(?s:c)(?-ims:d)\1`, "u", diag.DIAG_R_INVALID_REFERENCE)

	for pat in ([?]string{
		`(?a:.)`,
		`(?-S:.)`,
		`(?-:.)`,
		`(?iM:.)`,
		`(?imms:.)`,
		`(?ii-s:.)`,
		`(?i-i:.)`,
		`(?i-msm:.)`,
		`(?i`,
		`(?i-`,
		`(?i-s`,
		`(?)`,
	}) {
		_ = must_fail_literal(t, &ar, pat, "", diag.DIAG_R_INVALID_MODIFIER)
		arena.reset(&ar)
	}
}

// =============================================================================
// 7. Constructor Literals, Unicode Surrogates, Base Offsets, Round-Trip Display, Walk, Depth Limit
// =============================================================================

@(test)
test_constructor_literals :: proc(t: ^testing.T) {
	ar: arena.Arena
	testing.expect_value(t, arena.init(&ar), nil)
	defer arena.destroy(&ar)

	// Escapes, line continuations, line endings, legacy octals, unicode property aliases, template literals.
	valid_ctor := [?]struct {
		pat:       string,
		flags:     string,
		has_flags: bool,
	}{
		{`""`, "", false},
		{`''`, "", false},
		{"``", "", false},
		{"\"\\\n\"", "", false},
		{`"\b\f\n\r\t\v"`, "", false},
		{`"\n"`, `"u"`, true},
		{"\"a\\\nb\"", "", false},
		{"`a\\\nb`", "", false},
		{"`a\rb`", "", false},
		{"`a\r\nb`", "", false},
		{`"\01"`, "", false},
		{`"\012"`, `"u"`, true},
		{`"\377"`, `"v"`, true},
		{`"\477"`, "", false},
		{`"\08"`, "", false},
		{`"\09"`, "", false},
		{`"\\p{\u0041SCII}"`, `"u"`, true},
		{`"\\p{\x67c=\u004c}"`, `"u"`, true},
		{`"\\p{Script=\u0047reek}"`, `"\u0075"`, true},
		{"`\\\\p{\\u0053cript_Extensions=\\x48ira}`", `"v"`, true},
		{`"(?<\\u13A0>)\\k<\\u13A0>"`, "", false},
		{`"(?<\x61>)\\k<a>"`, "", false},
		{`'\\d{4}-\\d{2}-\\d{2}'`, `'vi'`, true},
		{`"\165"`, `"\165"`, true},
		{"`\\0\\x30\\u0030\\u{30}\\z\\$\\`\\\\\\\\`", "", false},
	}
	for tc in valid_ctor {
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, arena.allocator(&ar))
		res := parse_constructor(&ar, tc.pat, tc.flags, tc.has_flags, {}, &bag)
		testing.expectf(
			t,
			!res.has_errors && res.pattern != nil,
			"new RegExp(%s, %s) failed (%d diags)",
			tc.pat,
			tc.flags,
			len(bag.items),
		)
		arena.reset(&ar)
	}

	// Constructor unicode escape preserves Escape_Kind -> Character_Kind.Unicode_Escape & exact span.
	{
		src := `"\\u{\x30\x30\x36\x31}b"`
		res := parse_constructor(&ar, src, `"u"`, true)
		testing.expect(t, !res.has_errors && res.pattern != nil)
		terms := res.pattern.body.body[0].body
		testing.expect_value(t, len(terms), 2)
		ch0 := terms[0].(^Character)
		ch1 := terms[1].(^Character)
		testing.expect_value(t, ch0.value, u32('a'))
		testing.expect_value(t, src[ch0.span.start:ch0.span.end], `\\u{\x30\x30\x36\x31}`)
		testing.expect_value(t, ch1.value, u32('b'))
		testing.expect_value(t, src[ch1.span.start:ch1.span.end], "b")
		arena.reset(&ar)
	}

	// String-decoded unicode escape preserves Character_Kind.Unicode_Escape (`[A\u0301]`).
	{
		res := parse_constructor(&ar, `"[A\u0301]"`, "", false)
		testing.expect(t, !res.has_errors && res.pattern != nil)
		cc := res.pattern.body.body[0].body[0].(^Character_Class)
		testing.expect_value(t, len(cc.body), 2)
		testing.expect_value(t, cc.body[0].(^Character).kind, Character_Kind.Symbol)
		testing.expect_value(t, cc.body[1].(^Character).kind, Character_Kind.Unicode_Escape)
		arena.reset(&ar)
	}

	// Invalid constructor inputs: unquoted, template substitution, invalid template escapes, bad unicode escape.
	for bad in ([?]string{
		"unquoted",
		`'\u{1234568}'`,
		"`hello ${world}`",
		"`\\1`",
		"`\\00`",
		"`\\x0`",
		"`\\u000`",
		"`\\u{110000}`",
		`"unterminated`,
		`"a"extra`,
	}) {
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, arena.allocator(&ar))
		res := parse_constructor(&ar, bad, "", false, {pattern_base_offset = 7}, &bag)
		testing.expectf(t, res.has_errors && len(bag.items) == 1, "bad constructor %s should fail", bad)
		if len(bag.items) == 1 {
			testing.expect_value(t, bag.items[0].code, diag.DIAG_R_INVALID_INPUT)
			testing.expect_value(t, bag.items[0].span, sp.from_bounds(7, 7 + u32(len(bad))))
		}
		arena.reset(&ar)
	}
}

@(test)
test_surrogates_offsets_display_walk_and_depth :: proc(t: ^testing.T) {
	ar: arena.Arena
	testing.expect_value(t, arena.init(&ar), nil)
	defer arena.destroy(&ar)

	// Non-u mode splits non-BMP emoji into 2 UTF-16 code units; u/v keeps 1 code point.
	emoji_pat := "このEmoji🥹の数が変わる"
	for tc in ([?]struct {
		flags: string,
		want:  int,
	}{
		{"", 15},
		{"u", 14},
		{"v", 14},
	}) {
		res := must_parse_literal(t, &ar, emoji_pat, tc.flags)
		testing.expect_value(t, len(res.pattern.body.body[0].body), tc.want)
		formatted := format_to_string(res.pattern, context.allocator)
		testing.expect_value(t, formatted, emoji_pat)
		delete(formatted)
		arena.reset(&ar)
	}

	// Non-zero pattern_base_offset shifts all spans identically without altering AST semantics.
	base_pat := `(?<id>[a-z]+)\k<id>`
	r0 := must_parse_literal(t, &ar, base_pat, "u", {pattern_base_offset = 0})
	r1 := must_parse_literal(t, &ar, base_pat, "u", {pattern_base_offset = 100})
	testing.expect_value(t, r0.pattern.span, sp.from_bounds(0, u32(len(base_pat))))
	testing.expect_value(t, r1.pattern.span, sp.from_bounds(100, 100 + u32(len(base_pat))))
	testing.expect_value(
		t,
		term_span(r1.pattern.body.body[0].body[0]),
		sp.from_bounds(100, 113),
	)
	testing.expect_value(
		t,
		term_span(r1.pattern.body.body[0].body[1]),
		sp.from_bounds(113, 119),
	)
	arena.reset(&ar)

	// Display round-trip checks.
	roundtrips := [?]struct {
		pattern: string,
		flags:   string,
		want:    string,
	}{
		{"", "", "(?:)"},
		{`^(?=ab)\b(?!cd)(?<=ef)\B(?<!gh)$`, "u", `^(?=ab)\b(?!cd)(?<=ef)\B(?<!gh)$`},
		{`[a&&b]`, "v", `[a&&b]`},
		{`[^a--b--c]`, "v", `[^a--b--c]`},
		{`[\q{abc|d|e|}]`, "v", `[\q{abc|d|e|}]`},
		{`\p{Basic_Emoji}`, "v", `\p{Basic_Emoji}`},
		{`\p{L}`, "u", `\p{L}`},
		{`\p{sc=Greek}`, "u", `\p{sc=Greek}`},
		{`\n\cM\0\x41\u{1f600}\.`, "u", `\n\cM\0\x41\u{1F600}\.`},
		{`(?smi:.)`, "v", `(?ims:.)`},
		{`\0022`, "", `\0022`},
		{`[\c0]`, "", `[\cP]`},
		{`Em🥹j`, "", `Em🥹j`},
		{`\udf06`, "u", `\uDF06`},
		{`\A\z\Z`, "u", `\A\z\Z`},
	}
	for tc in roundtrips {
		res := must_parse_literal(t, &ar, tc.pattern, tc.flags)
		got := format_to_string(res.pattern, context.allocator)
		testing.expectf(t, got == tc.want, "/%s/%s: got %q, want %q", tc.pattern, tc.flags, got, tc.want)
		delete(got)
		arena.reset(&ar)
	}

	// Visitor walk test (verifies balanced enter/leave, Skip_Children, and Stop).
	{
		Walk_Counter :: struct {
			entered:      int,
			left:         int,
			groups:       int,
			class_ranges: int,
		}
		res := must_parse_literal(t, &ar, `(?<a>[a-z]+)|[\q{xy|z}]`, "v")
		counts: Walk_Counter
		v := Visitor{
			user_data = &counts,
			enter_node = proc(v: ^Visitor, node: Node) -> Walk_Control {
				c := (^Walk_Counter)(v.user_data)
				c.entered += 1
				#partial switch _ in node {
				case ^Capturing_Group:
					c.groups += 1
				case ^Character_Class_Range:
					c.class_ranges += 1
				}
				return .Continue
			},
			leave_node = proc(v: ^Visitor, _: Node) {
				c := (^Walk_Counter)(v.user_data)
				c.left += 1
			},
		}
		walk_pattern(res.pattern, &v)
		testing.expect_value(t, counts.entered, counts.left)
		testing.expect_value(t, counts.groups, 1)
		testing.expect_value(t, counts.class_ranges, 1)
		testing.expect(t, counts.entered > 10)

		// Verify Stop halts traversal immediately.
		stops := 0
		stop_v := Visitor{
			user_data = &stops,
			enter_node = proc(v: ^Visitor, _: Node) -> Walk_Control {
				s := (^int)(v.user_data)
				s^ += 1
				return .Stop
			},
		}
		walk_pattern(res.pattern, &stop_v)
		testing.expect_value(t, stops, 1)
		arena.reset(&ar)
	}

	// Depth limit guard on both nested groups and v-mode nested character classes.
	{
		sb := strings.builder_make(0, 128, context.allocator)
		defer strings.builder_destroy(&sb)
		for _ in 0 ..< 40 {
			strings.write_byte(&sb, '(')
		}
		strings.write_byte(&sb, 'a')
		for _ in 0 ..< 40 {
			strings.write_byte(&sb, ')')
		}
		deep_groups := strings.to_string(sb)
		_ = must_fail_literal(t, &ar, deep_groups, "u", diag.DIAG_R_DEPTH_LIMIT, {max_depth = 16})
		arena.reset(&ar)

		sb2 := strings.builder_make(0, 128, context.allocator)
		defer strings.builder_destroy(&sb2)
		for _ in 0 ..< 40 {
			strings.write_byte(&sb2, '[')
		}
		strings.write_byte(&sb2, 'a')
		for _ in 0 ..< 40 {
			strings.write_byte(&sb2, ']')
		}
		deep_classes := strings.to_string(sb2)
		_ = must_fail_literal(t, &ar, deep_classes, "v", diag.DIAG_R_DEPTH_LIMIT, {max_depth = 16})
		arena.reset(&ar)
	}

	// Unterminated v-mode character class ending right after a single char (2-token lookahead at EOF).
	{
		diags := must_fail_literal(t, &ar, "[a", "v", diag.DIAG_R_INVALID_CHAR_CLASS)
		testing.expect_value(t, len(diags), 1)
		if len(diags) > 0 {
			testing.expect_value(t, diags[0].tag, "unterminated_character_class")
		}
		arena.reset(&ar)
	}
}

// =============================================================================
// 8. Differential Tests: `validate_pattern` vs `parse_pattern`
// =============================================================================

@(test)
test_validate_pattern_differential :: proc(t: ^testing.T) {
	ar_parse: arena.Arena
	ar_val: arena.Arena
	testing.expect_value(t, arena.init(&ar_parse), nil)
	testing.expect_value(t, arena.init(&ar_val), nil)
	defer arena.destroy(&ar_parse)
	defer arena.destroy(&ar_val)

	// 120+ valid and invalid patterns exercising every fast-path branch, boundary, and fallback.
	patterns := [?]string{
		// Empty & simple literals
		"",
		"a",
		"abc123",
		"hello world!",
		"/api/v1/users/profile",
		"foo_bar-baz~qux@example.com",
		"...",
		".*?",
		".+?",
		".??",
		// Anchors & disjunctions
		"^$",
		"^abc$",
		"^a|b|c$",
		"foo|bar|baz|qux",
		"|",
		"||",
		"a|",
		"|a",
		"^|$",
		"^a+$|^b*$",
		// Quantifiers (valid)
		"a*",
		"a+",
		"a?",
		"a*?",
		"a+?",
		"a??",
		"a*b+c?d*?e+?f??",
		"[a-z]+",
		"[a-z]*?",
		"[0-9]??",
		// Quantifiers (invalid / lone / stacked)
		"*",
		"+",
		"?",
		"*?",
		"+?",
		"??",
		"^*",
		"$+",
		"|?",
		"a|+",
		"a|*",
		"a|?",
		"a**",
		"a++",
		"a*+",
		"a+*",
		"a?*",
		"a?+",
		"a???",
		"a*?+",
		"a+*?",
		"a??*",
		"[a-z]++",
		"[a-z]*+",
		"^+$",
		// Flat ASCII character classes (valid)
		"[]",
		"[^]",
		"[-]",
		"[^-]",
		"[a]",
		"[^a]",
		"[a-z]",
		"[A-Za-z0-9_]",
		"^[a-zA-Z0-9_]+$",
		"[a-a]",
		"[a-]",
		"[-a]",
		"[--]",
		"[---]",
		"[--a]",
		"[!--b]",
		"[a-b-c]",
		"[a-z0-9_-]+",
		"[^a-zA-Z0-9]+",
		"[a[b]",
		"[a^b]",
		"[^^]",
		"[a*+?^$.|]",
		"[a-z][0-9]*[A-Z]?",
		// Character classes (invalid / tricky)
		"[",
		"[^",
		"[a",
		"[a-",
		"[z-a]",
		"[9-0]",
		"[Z-A]",
		"[a--b]",
		"[a-z][z-a]",
		"[a-z][a",
		// Lone `]` (valid in Annex B, invalid in u/v)
		"]",
		"a]",
		"a]*",
		"[a-z]]",
		"]]+",
		// Braces & braced quantifiers (Annex B vs u/v)
		"{",
		"}",
		"a}",
		"a{1}",
		"a{1,2}",
		"a{2,1}",
		"a{1,",
		"a{1",
		"{1,2}",
		"a{0,3}?",
		// Groups & lookarounds
		"()",
		"(a)",
		"(?:a|b)+",
		"(?=a){1}",
		"(?!a){1}",
		"(?<foo>a)\\k<foo>",
		"(?<x>a)|(?<x>b)",
		"(?<x>a)(?<x>b)",
		"(",
		")",
		"a)",
		"(?i:abc)",
		"(?-:abc)",
		// Escapes & unicode properties
		`a\`,
		`\d+`,
		`\s*`,
		`\w+`,
		`\bword\b`,
		`\Afoo\z`,
		`\A*`,
		`[\d-z]`,
		`[a-\d]`,
		`[\c0]`,
		`\c0`,
		`\1`,
		`()\1`,
		`\p{ASCII}+`,
		`\p{Basic_Emoji}`,
		`\P{Basic_Emoji}`,
		`\u{1f600}`,
		`\u{110000}`,
		// v-mode sets & double punctuators
		`[a&&b]`,
		`[a--b]`,
		`[!!]`,
		`[~~]`,
		`[\q{ab|c}]`,
		`[^\q{ab}]`,
		`[[a-z]--[aeiou]]+`,
		// Non-ASCII UTF-8 & control characters (CR/LF)
		"café+",
		"日本語*",
		"😀+",
		"[a-é]",
		"[😀-😎]",
		"a\nb",
		"a\rb",
		"[a\nb]",
		"[a\rb]",
	}

	flag_sets := [?]Flags{
		{},
		{.Global, .Ignore_Case},
		{.Unicode},
		{.Unicode, .Global},
		{.Unicode_Sets},
	}

	opts := Parse_Options{pattern_base_offset = 17, source_id = sp.SOURCE_ID_FIRST}

	for pat in patterns {
		for fl in flag_sets {
			bag_p: diag.Diag_Bag
			bag_v: diag.Diag_Bag
			_ = diag.bag_init(&bag_p, {}, arena.allocator(&ar_parse))
			_ = diag.bag_init(&bag_v, {}, arena.allocator(&ar_val))

			res_p := parse_pattern(&ar_parse, pat, fl, opts, &bag_p)
			ok_v := validate_pattern(&ar_val, pat, fl, opts, &bag_v)

			testing.expectf(
				t,
				ok_v == !res_p.has_errors,
				"parity mismatch on /%q/ flags=%v: validate=%v, parse_ok=%v",
				pat,
				fl,
				ok_v,
				!res_p.has_errors,
			)
			testing.expectf(
				t,
				len(bag_v.items) == len(bag_p.items),
				"diag count mismatch on /%q/ flags=%v: validate=%d, parse=%d",
				pat,
				fl,
				len(bag_v.items),
				len(bag_p.items),
			)
			if len(bag_v.items) == len(bag_p.items) {
				for i in 0 ..< len(bag_p.items) {
					dp := bag_p.items[i]
					dv := bag_v.items[i]
					testing.expectf(t, dv.code == dp.code, "diag[%d].code mismatch on /%q/", i, pat)
					testing.expectf(t, dv.span == dp.span, "diag[%d].span mismatch on /%q/", i, pat)
					testing.expectf(t, dv.tag == dp.tag, "diag[%d].tag mismatch on /%q/", i, pat)
					testing.expectf(t, dv.expected == dp.expected, "diag[%d].expected mismatch on /%q/", i, pat)
					testing.expectf(t, dv.found == dp.found, "diag[%d].found mismatch on /%q/", i, pat)
					testing.expectf(t, dv.hint == dp.hint, "diag[%d].hint mismatch on /%q/", i, pat)
					testing.expectf(t, len(dv.labels) == len(dp.labels), "diag[%d].labels mismatch on /%q/", i, pat)
				}
			}

			arena.reset(&ar_parse)
			arena.reset(&ar_val)
		}
	}

	// Verify max_depth == 1 edge cases match parse_pattern identically.
	for pat in ([?]string{"", "abc", "[a-z]"}) {
		for fl in ([?]Flags{{}, {.Unicode}, {.Unicode_Sets}}) {
			bag_p: diag.Diag_Bag
			bag_v: diag.Diag_Bag
			_ = diag.bag_init(&bag_p, {}, arena.allocator(&ar_parse))
			_ = diag.bag_init(&bag_v, {}, arena.allocator(&ar_val))

			dopts := Parse_Options{max_depth = 1}
			res_p := parse_pattern(&ar_parse, pat, fl, dopts, &bag_p)
			ok_v := validate_pattern(&ar_val, pat, fl, dopts, &bag_v)
			testing.expect_value(t, ok_v, !res_p.has_errors)
			testing.expect_value(t, len(bag_v.items), len(bag_p.items))
			arena.reset(&ar_parse)
			arena.reset(&ar_val)
		}
	}

	// Verify fast-path allocates ZERO arena bytes on valid ASCII patterns.
	fast_cases := [?]struct {
		pat: string,
		fl:  Flags,
	}{
		{"", {}},
		{"", {.Unicode_Sets}},
		{"^[a-zA-Z0-9_]+$", {}},
		{"^[a-zA-Z0-9_]+$", {.Unicode}},
		{"foo|bar|baz|qux", {.Ignore_Case}},
		{"[A-Z][a-z]+", {}},
		{"a]*", {}},
		{"^[^a-z0-9_-]*?$", {.Unicode}},
	}
	for tc in fast_cases {
		arena.reset(&ar_val)
		ok := validate_pattern(&ar_val, tc.pat, tc.fl)
		testing.expectf(t, ok, "fast case /%q/ flags=%v should validate", tc.pat, tc.fl)
		testing.expectf(
			t,
			arena.total_used(&ar_val) == 0,
			"fast case /%q/ flags=%v should allocate 0 bytes, used %d",
			tc.pat,
			tc.fl,
			arena.total_used(&ar_val),
		)
	}
}

@(test)
test_regex_oom_and_prepass_dos_hardening :: proc(t: ^testing.T) {
	// 1. Tight Static_VM arena OOM in reader_buf_push (>256 chars) and small_buf_push/to_slice (>8 alts/terms)
	// MUST report has_errors=true and never silently truncate the AST.
	sb_long := strings.builder_make(0, 4096, context.allocator)
	defer strings.builder_destroy(&sb_long)
	for i in 0 ..< 400 {
		if i > 0 {
			strings.write_byte(&sb_long, '|')
		}
		strings.write_string(&sb_long, "ab")
	}
	long_alt := strings.to_string(sb_long)

	for sz in ([?]uint{4096, 8192}) {
		tight: arena.Arena
		testing.expect_value(
			t,
			arena.init(&tight, arena.Arena_Options{mode = .Static_VM, reserve_size = sz, commit_size = 4096}),
			nil,
		)
		res := parse_pattern(&tight, long_alt, {.Unicode})
		testing.expectf(t, res.has_errors, "tight arena (%dB) must propagate regex OOM to has_errors", sz)
		arena.destroy(&tight)
	}

	// 2. Prepass max_depth enforcement on deep groups + named groups (blocks O(N^2) alt_path blowup).
	ar: arena.Arena
	testing.expect_value(t, arena.init(&ar), nil)
	defer arena.destroy(&ar)

	sb_deep := strings.builder_make(0, 4096, context.allocator)
	defer strings.builder_destroy(&sb_deep)
	for _ in 0 ..< 600 {
		strings.write_byte(&sb_deep, '(')
	}
	strings.write_string(&sb_deep, "(?<g>a)")
	for _ in 0 ..< 600 {
		strings.write_byte(&sb_deep, ')')
	}
	_ = must_fail_literal(t, &ar, strings.to_string(sb_deep), "u", diag.DIAG_R_DEPTH_LIMIT, {max_depth = 32})
	arena.reset(&ar)

	// 3. Large number of distinct named capture groups + backreferences (O(1) hash index, no O(N^2) scan).
	sb_named := strings.builder_make(0, 32768, context.allocator)
	defer strings.builder_destroy(&sb_named)
	for i in 0 ..< 1500 {
		strings.write_string(&sb_named, "(?<g")
		strings.write_int(&sb_named, i)
		strings.write_string(&sb_named, ">a)")
	}
	strings.write_string(&sb_named, "\\k<g1499>")
	bag: diag.Diag_Bag
	_ = diag.bag_init(&bag, {}, arena.allocator(&ar))
	res_named := parse_pattern(&ar, strings.to_string(sb_named), {.Unicode}, {}, &bag)
	testing.expect(t, !res_named.has_errors && res_named.pattern != nil, "1500 named groups + backref should parse cleanly")
	testing.expect_value(t, res_named.num_capturing_groups, u32(1500))
}
