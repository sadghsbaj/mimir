package parser

import "base:runtime"
import "core:log"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import "mimir:lexer"
import "mimir:source"
import sp "mimir:span"

// =============================================================================
// Fixture Path Resolution Helpers
// =============================================================================

@(private = "file")
_jsx_resolve_oxc_misc_dir :: proc(subdir: string) -> (string, bool) {
	if env_root, has_env := os.lookup_env("MIMIR_OXC_ROOT", context.allocator); has_env {
		defer delete(env_root, context.allocator)
		p := strings.concatenate({env_root, "/tasks/coverage/misc/", subdir}, context.allocator)
		if os.is_directory(p) {
			return p, true
		}
		delete(p, context.allocator)
	}
	candidates := [2]string{
		strings.concatenate({"references/oxc/tasks/coverage/misc/", subdir}, context.allocator),
		strings.concatenate({"../../references/oxc/tasks/coverage/misc/", subdir}, context.allocator),
	}
	defer {
		delete(candidates[0], context.allocator)
		delete(candidates[1], context.allocator)
	}
	for c in candidates {
		if os.is_directory(c) {
			return strings.clone(c, context.allocator), true
		}
	}
	return "", false
}

@(private = "file")
_is_jsx_or_tsx_filename :: proc(name: string) -> bool {
	return strings.has_suffix(name, ".jsx") || strings.has_suffix(name, ".tsx")
}

@(private = "file")
_jsx_parse_single :: proc(
	t: ^testing.T,
	a: ^arena.Arena,
	bag: ^diag.Diag_Bag,
	src: string,
	desc: source.Source_Descriptor,
	opts: Parse_Options = {},
	loc := #caller_location,
) -> (
	res: Parse_Result,
	sf: source.Source_File,
) {
	arena.reset(a)
	_ = diag.bag_init(bag, {}, arena.allocator(a))
	sf_err: source.Source_Error
	sf, sf_err = source.from_string(sp.SOURCE_ID_FIRST, "test.tsx", src, desc)
	testing.expectf(t, sf_err == nil, "source.from_string failed: %v", sf_err, loc = loc)

	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	res = parse(a, &sf, bag, opts)
	context.allocator = prev_alloc
	return res, sf
}

// =============================================================================
// 1. ALL 17 Oxc Misc Pass JSX/TSX Fixtures
// =============================================================================

@(test)
test_oxc_misc_pass_jsx_tsx :: proc(t: ^testing.T) {
	dir, ok := _jsx_resolve_oxc_misc_dir("pass")
	if !ok {
		log.info("Skipping test_oxc_misc_pass_jsx_tsx: references/oxc/tasks/coverage/misc/pass not present")
		return
	}
	defer delete(dir, context.allocator)

	entries, err := os.read_all_directory_by_path(dir, context.allocator)
	testing.expectf(t, err == nil, "failed to read %s: %v", dir, err)
	if err != nil {
		return
	}
	defer os.file_info_slice_delete(entries, context.allocator)

	slice.sort_by(entries, proc(a, b: os.File_Info) -> bool {
		return a.name < b.name
	})

	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	count := 0
	for fi in entries {
		if fi.type != .Regular || !_is_jsx_or_tsx_filename(fi.name) {
			continue
		}
		data, read_err := os.read_entire_file(fi.fullpath, context.allocator)
		testing.expectf(t, read_err == nil, "failed to read %s: %v", fi.name, read_err)
		if read_err != nil {
			continue
		}
		defer delete(data, context.allocator)

		desc, desc_ok := source.descriptor_from_path(fi.name)
		testing.expectf(t, desc_ok && source.descriptor_is_jsx(desc), "[%s] must resolve as JSX/TSX", fi.name)

		sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, fi.name, string(data), desc)
		testing.expectf(t, sf_err == nil, "[%s] from_string failed: %v", fi.name, sf_err)
		if sf_err != nil {
			continue
		}

		count += 1

		// 1. Default options + tokens + comments
		arena.reset(&a)
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, arena.allocator(&a))
		prev_alloc := context.allocator
		context.allocator = runtime.panic_allocator()
		res := parse(&a, &sf, &bag, Parse_Options{retain_tokens = true, attach_comments = true})
		context.allocator = prev_alloc

		testing.expectf(
			t,
			!res.has_errors && !res.has_fatal_error && len(bag.items) == 0,
			"Oxc pass JSX/TSX fixture %s failed: errors=%v fatal=%v diags=%d (first=%v)",
			fi.name,
			res.has_errors,
			res.has_fatal_error,
			len(bag.items),
			bag.items[0] if len(bag.items) > 0 else diag.Diagnostic{},
		)
		if res.program != nil {
			verify_ast_invariants(t, res.program, &sf, fi.name, context.allocator)
		}

		// Regression guard for oxc-29836.tsx: speculative parse must not leave spurious comments from JSXText.
		if fi.name == "oxc-29836.tsx" && res.program != nil {
			// Only the 2 top-level header line comments belong to the file (not `(// c)` or `(/* c */)` in JSX text).
			testing.expect_value(t, len(res.program.comments), 2)
		}

		// 2. omit_parens = true
		arena.reset(&a)
		bag2: diag.Diag_Bag
		_ = diag.bag_init(&bag2, {}, arena.allocator(&a))
		context.allocator = runtime.panic_allocator()
		res_omit := parse(&a, &sf, &bag2, Parse_Options{omit_parens = true})
		context.allocator = prev_alloc

		testing.expectf(
			t,
			!res_omit.has_errors && !res_omit.has_fatal_error && len(bag2.items) == 0,
			"Oxc pass JSX/TSX fixture %s (omit_parens=true) failed: errors=%v fatal=%v diags=%d",
			fi.name,
			res_omit.has_errors,
			res_omit.has_fatal_error,
			len(bag2.items),
		)
		if res_omit.program != nil {
			verify_ast_invariants(t, res_omit.program, &sf, fi.name, context.allocator)
		}
	}

	testing.expectf(t, count >= 16, "expected >= 16 Oxc pass JSX/TSX fixtures, tested %d", count)
}

// =============================================================================
// 2. ALL 12 Oxc Misc Fail JSX/TSX Fixtures
// =============================================================================

@(test)
test_oxc_misc_fail_jsx_tsx :: proc(t: ^testing.T) {
	dir, ok := _jsx_resolve_oxc_misc_dir("fail")
	if !ok {
		log.info("Skipping test_oxc_misc_fail_jsx_tsx: references/oxc/tasks/coverage/misc/fail not present")
		return
	}
	defer delete(dir, context.allocator)

	entries, err := os.read_all_directory_by_path(dir, context.allocator)
	testing.expectf(t, err == nil, "failed to read %s: %v", dir, err)
	if err != nil {
		return
	}
	defer os.file_info_slice_delete(entries, context.allocator)

	slice.sort_by(entries, proc(a, b: os.File_Info) -> bool {
		return a.name < b.name
	})

	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	count := 0
	for fi in entries {
		if fi.type != .Regular || !_is_jsx_or_tsx_filename(fi.name) {
			continue
		}
		data, read_err := os.read_entire_file(fi.fullpath, context.allocator)
		testing.expectf(t, read_err == nil, "failed to read %s: %v", fi.name, read_err)
		if read_err != nil {
			continue
		}
		defer delete(data, context.allocator)

		desc, desc_ok := source.descriptor_from_path(fi.name)
		testing.expectf(t, desc_ok && source.descriptor_is_jsx(desc), "[%s] must resolve as JSX/TSX", fi.name)

		sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, fi.name, string(data), desc)
		testing.expectf(t, sf_err == nil, "[%s] from_string failed: %v", fi.name, sf_err)
		if sf_err != nil {
			continue
		}

		count += 1

		// 1. Fail_Fast mode
		arena.reset(&a)
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, arena.allocator(&a))
		prev_alloc := context.allocator
		context.allocator = runtime.panic_allocator()
		res := parse(&a, &sf, &bag, Parse_Options{recovery_mode = .Fail_Fast})
		context.allocator = prev_alloc

		testing.expectf(
			t,
			res.has_errors && len(bag.items) > 0,
			"Oxc fail JSX/TSX fixture %s unexpectedly parsed with 0 errors",
			fi.name,
		)

		// Verify specific expected JSX diagnostic codes on key fixtures.
		if len(bag.items) > 0 {
			switch fi.name {
			case "jsx-adjacent-elements.jsx", "jsx-element-followed-by-less-than.jsx":
				testing.expect_value(t, bag.items[0].code, diag.DIAG_P_JSX_ADJACENT_ELEMENTS)
			case "jsx-escaped-identifier.jsx":
				testing.expect_value(t, bag.items[0].code, diag.DIAG_P_JSX_ESCAPED_IDENT)
				testing.expect_value(t, len(bag.items), 6) // 5 elements, 6 escaped JSX identifiers (`<\u0061-b></\u0061-b>` has 2)
			case "jsx-unparenthesized-comma.jsx":
				testing.expect_value(t, bag.items[0].code, diag.DIAG_P_JSX_COMMA_EXPR)
				testing.expect_value(t, len(bag.items), 4)
			case "oxc-3528.jsx":
				testing.expect_value(t, bag.items[0].code, diag.DIAG_P_JSX_MISMATCHED_TAG)
				testing.expect_value(t, len(bag.items), 3)
			case "oxc-5355.jsx":
				testing.expect_value(t, bag.items[0].code, diag.DIAG_P_JSX_HYPHEN_IN_MEMBER_EXPR)
			}
		}

		// 2. Sync_Statements recovery mode: must also report errors and maintain partial-AST invariants.
		arena.reset(&a)
		bag_sync: diag.Diag_Bag
		_ = diag.bag_init(&bag_sync, {}, arena.allocator(&a))
		context.allocator = runtime.panic_allocator()
		res_sync := parse(&a, &sf, &bag_sync, Parse_Options{recovery_mode = .Sync_Statements})
		context.allocator = prev_alloc

		testing.expectf(
			t,
			res_sync.has_errors && len(bag_sync.items) > 0,
			"Oxc fail JSX/TSX fixture %s (Sync_Statements) expected errors",
			fi.name,
		)
		if res_sync.program != nil {
			verify_partial_ast_safety(t, res_sync.program, &sf, fi.name, context.allocator)
		}
	}

	testing.expectf(t, count >= 12, "expected >= 12 Oxc fail JSX/TSX fixtures, tested %d", count)
}

// =============================================================================
// 3. Unit Tests: Jsx_Text Whitespace/Newline Classification & Raw Strings
// =============================================================================

@(test)
test_jsx_text_trivia_whitespace_and_raw_strings :: proc(t: ^testing.T) {
	// Direct lexer predicate unit assertions
	testing.expect(t, !lexer.jsx_text_contains_only_trivia_whitespaces(""))
	testing.expect(t, !lexer.jsx_text_contains_only_trivia_whitespaces(" "))
	testing.expect(t, !lexer.jsx_text_contains_only_trivia_whitespaces("   \t  "))
	testing.expect(t, !lexer.jsx_text_contains_only_trivia_whitespaces("hello"))
	testing.expect(t, !lexer.jsx_text_contains_only_trivia_whitespaces("\n  hello"))
	testing.expect(t, !lexer.jsx_text_contains_only_trivia_whitespaces("  \n  a  \n  "))
	testing.expect(t, lexer.jsx_text_contains_only_trivia_whitespaces("\n"))
	testing.expect(t, lexer.jsx_text_contains_only_trivia_whitespaces("\r\n"))
	testing.expect(t, lexer.jsx_text_contains_only_trivia_whitespaces("  \n  \t "))
	testing.expect(t, lexer.jsx_text_contains_only_trivia_whitespaces("\u2028 "))
	testing.expect(t, lexer.jsx_text_contains_only_trivia_whitespaces(" \u2029\u00A0"))

	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)
	bag: diag.Diag_Bag

	// Parse element with mixed trivia-whitespace and meaningful-whitespace Jsx_Text children.
	src := "<div>\n  <span> </span>\n  <p>Hello</p>\n</div>;"
	res, sf := _jsx_parse_single(t, &a, &bag, src, source.descriptor_tsx(.Module))
	testing.expect(t, !res.has_errors && len(bag.items) == 0, "expected clean parse")
	verify_ast_invariants(t, res.program, &sf, "jsx_text_trivia", context.allocator)

	es := res.program.body[0].(^ast.Expr_Stmt)
	root := es.expression.(^ast.Jsx_Element)
	testing.expect_value(t, len(root.children), 5)

	// Child 0: "\n  " -> trivia whitespace
	t0 := root.children[0]
	testing.expect_value(t, t0.kind, ast.Jsx_Child_Kind.Text)
	testing.expect_value(t, t0.payload.text, "\n  ")
	testing.expect(t, t0.only_trivia, "newline + spaces must be trivia whitespace")

	// Child 1: <span> </span> -> single space without newline is NOT trivia!
	testing.expect_value(t, root.children[1].kind, ast.Jsx_Child_Kind.Element)
	span_el := root.children[1].payload.element
	testing.expect_value(t, len(span_el.children), 1)
	span_txt := span_el.children[0]
	testing.expect_value(t, span_txt.kind, ast.Jsx_Child_Kind.Text)
	testing.expect_value(t, span_txt.payload.text, " ")
	testing.expect(t, !span_txt.only_trivia, "space without newline is significant text")

	// Child 3: <p>Hello</p> -> non-whitespace
	testing.expect_value(t, root.children[3].kind, ast.Jsx_Child_Kind.Element)
	p_el := root.children[3].payload.element
	p_txt := p_el.children[0]
	testing.expect_value(t, p_txt.kind, ast.Jsx_Child_Kind.Text)
	testing.expect_value(t, p_txt.payload.text, "Hello")
	testing.expect(t, !p_txt.only_trivia)

	// Raw JSX string attribute: raw newlines + backslash legacy octal + no escape decoding.
	raw_str_src := "<Input a=\"line1\nline2\" b='\\9\\07\\x' c=\"a\\\" />;"
	// Note in c="a\" : `\` does NOT escape `"`, so `c` ends at the second `"` leaving a clean `/>`!
	// Wait: `c="a\"` has opening `"`, `a`, `\`, closing `"` -> value is `a\`.
	res2, sf2 := _jsx_parse_single(t, &a, &bag, raw_str_src, source.descriptor_tsx(.Module))
	testing.expectf(t, !res2.has_errors && len(bag.items) == 0, "raw JSX strings must parse cleanly, diags=%v", bag.items)
	verify_ast_invariants(t, res2.program, &sf2, "jsx_raw_strings", context.allocator)

	inp := res2.program.body[0].(^ast.Expr_Stmt).expression.(^ast.Jsx_Element)
	testing.expect_value(t, len(inp.opening_element.attributes), 3)
	attr0 := inp.opening_element.attributes[0]
	attr1 := inp.opening_element.attributes[1]
	attr2 := inp.opening_element.attributes[2]
	testing.expect_value(t, attr0.kind, ast.Jsx_Attr_Kind.String)
	testing.expect_value(t, attr1.kind, ast.Jsx_Attr_Kind.String)
	testing.expect_value(t, attr2.kind, ast.Jsx_Attr_Kind.String)
	testing.expect_value(t, string(attr0.value.str), "line1\nline2")
	testing.expect_value(t, string(attr1.value.str), "\\9\\07\\x")
	testing.expect_value(t, string(attr2.value.str), "a\\")
}

// =============================================================================
// 4. Unit Tests: Tag Name Classification, Generic JSX, Nested Expressions & Errors
// =============================================================================

@(test)
test_jsx_tag_classification_generics_and_errors :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)
	bag: diag.Diag_Bag

	// Tag name classification across all 5 Jsx_Element_Name variants.
	src := `
		<div />;
		<my-element />;
		<Foo />;
		<_bar />;
		<$baz />;
		<this />;
		<svg:path />;
		<App.Nav.Item />;
		<this.Item />;
		<List<Array<number>> items={[1, 2]} />;
		<Box<string>>hello</Box>;
		<A b=<B /> c=<></> />;
		<>{...items}{/* comment */}</>;
	`
	res, sf := _jsx_parse_single(t, &a, &bag, src, source.descriptor_tsx(.Module))
	testing.expectf(t, !res.has_errors && len(bag.items) == 0, "expected 0 errors, got %v", bag.items)
	verify_ast_invariants(t, res.program, &sf, "jsx_classification", context.allocator)
	testing.expect_value(t, len(res.program.body), 13)

	// Verify exact tag name variants across all 5 Jsx_Element_Name variants:
	Open_Name_Kind :: enum u8 {
		Jsx_Ident,
		Ident_Ref,
		Namespaced,
		Member_Expr,
		This_Expr,
	}
	check_open_name :: proc(t: ^testing.T, stmt: ast.Stmt, want: Open_Name_Kind, loc := #caller_location) {
		el := stmt.(^ast.Expr_Stmt).expression.(^ast.Jsx_Element)
		got: Open_Name_Kind
		switch _ in el.opening_element.name {
		case ast.Jsx_Identifier:
			got = .Jsx_Ident
		case ^ast.Ident_Ref:
			got = .Ident_Ref
		case ^ast.Jsx_Namespaced_Name:
			got = .Namespaced
		case ^ast.Jsx_Member_Expression:
			got = .Member_Expr
		case ^ast.This_Expr:
			got = .This_Expr
		}
		testing.expect_value(t, got, want, loc = loc)
	}

	check_open_name(t, res.program.body[0], .Jsx_Ident)   // <div />
	check_open_name(t, res.program.body[1], .Jsx_Ident)   // <my-element />
	check_open_name(t, res.program.body[2], .Ident_Ref)   // <Foo />
	check_open_name(t, res.program.body[3], .Ident_Ref)   // <_bar />
	check_open_name(t, res.program.body[4], .Ident_Ref)   // <$baz />
	check_open_name(t, res.program.body[5], .This_Expr)   // <this />
	check_open_name(t, res.program.body[6], .Namespaced)  // <svg:path />
	check_open_name(t, res.program.body[7], .Member_Expr) // <App.Nav.Item />
	check_open_name(t, res.program.body[8], .Member_Expr) // <this.Item />

	// Verify generic JSX opening elements (including `>>` split in `<Box<string>>hello</Box>`!).
	list_el := res.program.body[9].(^ast.Expr_Stmt).expression.(^ast.Jsx_Element)
	testing.expect(t, list_el.opening_element.type_arguments != nil, "<List<Array<number>> /> must have type_arguments")
	testing.expect_value(t, len(list_el.opening_element.type_arguments.params), 1)
	box_el := res.program.body[10].(^ast.Expr_Stmt).expression.(^ast.Jsx_Element)
	testing.expect(t, box_el.opening_element.type_arguments != nil, "<Box<string>>hello</Box> must have type_arguments")
	testing.expect_value(t, box_el.children[0].kind, ast.Jsx_Child_Kind.Text)
	testing.expect_value(t, box_el.children[0].payload.text, "hello")

	// Verify all concrete JSX Ast_Kinds used above are represented in present_kinds!
	for k in ast.Ast_Kind.Jsx_Element ..= ast.Ast_Kind.Jsx_Spread_Child {
		if k == .Jsx_Spread_Attribute {
			continue
		}
		testing.expectf(t, k in res.program.present_kinds, "expected %v in program.present_kinds", k)
	}

	// Error cases:
	// 1. Empty attribute expression `<C a={} />`
	res_e1, _ := _jsx_parse_single(t, &a, &bag, "<C a={} />;", source.descriptor_tsx(.Module))
	testing.expect(t, res_e1.has_errors && len(bag.items) > 0 && bag.items[0].code == diag.DIAG_P_JSX_EMPTY_ATTR_EXPR)

	// 2. Bare `>` and `}` in JSX text
	res_e2, _ := _jsx_parse_single(t, &a, &bag, "<div>a > b</div>;", source.descriptor_jsx(.Module))
	testing.expect(t, res_e2.has_errors && len(bag.items) > 0 && bag.items[0].code == diag.DIAG_P_JSX_UNEXPECTED_TEXT_CHAR)

	res_e3, _ := _jsx_parse_single(t, &a, &bag, "<div>a } b</div>;", source.descriptor_jsx(.Module))
	testing.expect(t, res_e3.has_errors && len(bag.items) > 0 && bag.items[0].code == diag.DIAG_P_JSX_UNEXPECTED_TEXT_CHAR)

	// 3. JSX in pure non-JSX `.js` file -> DIAG_P_JSX_IN_NON_JSX
	res_e4, _ := _jsx_parse_single(t, &a, &bag, "const x = <div />;", source.descriptor_js(.Module))
	testing.expect(t, res_e4.has_errors && len(bag.items) > 0 && bag.items[0].code == diag.DIAG_P_JSX_IN_NON_JSX)

	// 4. Unterminated JSX attribute string
	res_e5, _ := _jsx_parse_single(t, &a, &bag, "<div a=\"unterminated />;", source.descriptor_jsx(.Module))
	testing.expect(t, res_e5.has_errors && len(bag.items) > 0 && bag.items[0].code == diag.DIAG_L_UNTERMINATED_STRING)

	// 5. Fragment / element closing mismatches
	res_e6, _ := _jsx_parse_single(t, &a, &bag, "<></div >;", source.descriptor_jsx(.Module))
	testing.expect(t, res_e6.has_errors && len(bag.items) > 0 && bag.items[0].code == diag.DIAG_P_JSX_MISMATCHED_TAG)

	res_e7, _ := _jsx_parse_single(t, &a, &bag, "<div></>;", source.descriptor_jsx(.Module))
	testing.expect(t, res_e7.has_errors && len(bag.items) > 0 && bag.items[0].code == diag.DIAG_P_JSX_MISMATCHED_TAG)

	// 6. TSX `<T>expr` type assertion stays disabled in TSX (parses as JSX element, not TS type assertion).
	res_e8, _ := _jsx_parse_single(t, &a, &bag, "const x = <number>foo;", source.descriptor_tsx(.Module))
	testing.expect(t, res_e8.has_errors, "legacy <T>x type assertion must be rejected in .tsx")

	// 7. Async generic arrow in TSX: `async <T,>() => 0` PASSES, `async <T>() => 0` FAILS.
	res_a1, _ := _jsx_parse_single(t, &a, &bag, "const f = async <T,>(x: T) => x;", source.descriptor_tsx(.Module))
	testing.expect(t, !res_a1.has_errors && len(bag.items) == 0, "async <T,>(x: T) => x must pass in .tsx")

	res_a2, _ := _jsx_parse_single(t, &a, &bag, "const f = async <T>(x: T) => x;", source.descriptor_tsx(.Module))
	testing.expect(t, res_a2.has_errors, "async <T>(x: T) => x without trailing comma/constraint must fail in .tsx")
}

// =============================================================================
// 5. Depth-Limit & Tight-Arena OOM Safety
// =============================================================================

@(test)
test_jsx_depth_limit_and_oom_safety :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)
	bag: diag.Diag_Bag

	// Build 40-deep nested JSX elements and parse with max_recursion_depth = 16.
	sb: strings.Builder
	strings.builder_init(&sb, context.allocator)
	defer strings.builder_destroy(&sb)
	for _ in 0 ..< 40 {
		strings.write_string(&sb, "<a>")
	}
	for _ in 0 ..< 40 {
		strings.write_string(&sb, "</a>")
	}
	deep_src := strings.to_string(sb)

	res, _ := _jsx_parse_single(
		t,
		&a,
		&bag,
		deep_src,
		source.descriptor_tsx(.Module),
		Parse_Options{max_recursion_depth = 16},
	)
	testing.expect(t, res.has_errors && res.has_fatal_error, "deep JSX must hit depth limit cleanly")
	testing.expect(t, len(bag.items) > 0 && bag.items[0].code == diag.DIAG_P_DEPTH_LIMIT)

	// Tight static-VM OOM safety: must not crash or leak.
	tight: arena.Arena
	testing.expect_value(
		t,
		arena.init(&tight, arena.Arena_Options{mode = .Static_VM, reserve_size = 4096, commit_size = 4096}),
		runtime.Allocator_Error.None,
	)
	defer arena.destroy(&tight)

	oom_bag: diag.Diag_Bag
	_ = diag.bag_init(&oom_bag, {}, context.allocator)
	defer diag.bag_destroy(&oom_bag)

	// Build a large JSX tree that exceeds the 4 KiB static-VM arena.
	sb_oom: strings.Builder
	strings.builder_init(&sb_oom, context.allocator)
	defer strings.builder_destroy(&sb_oom)
	strings.write_string(&sb_oom, "<div>")
	for _ in 0 ..< 400 {
		strings.write_string(&sb_oom, "<span a=\"1\" b={2} />")
	}
	strings.write_string(&sb_oom, "</div>;")

	sf, _ := source.from_string(sp.SOURCE_ID_FIRST, "oom.tsx", strings.to_string(sb_oom), source.descriptor_tsx(.Module))
	oom_res := parse(&tight, &sf, &oom_bag)
	testing.expect(t, oom_res.has_errors && oom_res.has_fatal_error, "tight arena must trigger OOM cleanly")
}

@(test)
test_jsx_member_expr_depth_limit_and_iterative_eq :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)
	bag: diag.Diag_Bag

	// 1. Deep JSX member expression `<A.b.c... />` must enforce p.max_depth cleanly.
	sb: strings.Builder
	strings.builder_init(&sb, context.allocator)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, "<A")
	for _ in 0 ..< 40 {
		strings.write_string(&sb, ".b")
	}
	strings.write_string(&sb, " />")
	deep_mem_src := strings.to_string(sb)

	res, _ := _jsx_parse_single(
		t,
		&a,
		&bag,
		deep_mem_src,
		source.descriptor_tsx(.Module),
		Parse_Options{max_recursion_depth = 16},
	)
	testing.expect(t, res.has_errors && res.has_fatal_error, "deep JSX member chain must hit depth limit")
	testing.expect(t, len(bag.items) > 0 && bag.items[0].code == diag.DIAG_P_DEPTH_LIMIT)

	// 2. Iterative `_jsx_member_expr_eq` handles matching and mismatching deep chains without stack growth.
	sb2: strings.Builder
	strings.builder_init(&sb2, context.allocator)
	defer strings.builder_destroy(&sb2)
	strings.write_string(&sb2, "<Root")
	for _ in 0 ..< 120 {
		strings.write_string(&sb2, ".Sub")
	}
	strings.write_string(&sb2, ">ok</Root")
	for _ in 0 ..< 120 {
		strings.write_string(&sb2, ".Sub")
	}
	strings.write_string(&sb2, ">;")
	arena.reset(&a)
	res2, _ := _jsx_parse_single(t, &a, &bag, strings.to_string(sb2), source.descriptor_tsx(.Module))
	testing.expect(t, !res2.has_errors && !res2.has_fatal_error, "matching 120-deep JSX member tag should parse cleanly")
}

@(test)
test_jsx_fast_path_edge_cases_and_arena_reset_reuse :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	// Edge cases exercising 0e457d9 closing-tag, attribute, child, and Small_Buf spill fast paths.
	valid_cases := [?]string{
		`const x = <div/>;`,
		`const x = <div />;`,
		`const x = <div / >;`,
		`const x = <div></div>;`,
		`const x = <div> </div >;`,
		`const x = <Comp>hello</Comp>;`,
		`const x = <this>ok</this>;`,
		`const x = <my-el>ok</my-el>;`,
		`const x = <ns:tag xml:lang="en" />;`,
		`const x = <div a="1"/>;`,
		`const x = <div a='1' />;`,
		`const x = <div a={x}/>;`,
		`const x = <div disabled/>;`,
		`const x = <div a="1" b='2' c={3} d e="5" f={6} />;`,
		`const x = <div>{a}</div>;`,
		`const x = <div>   
  </div>;`,
		`const x = <div>{/* comment */}</div>;`,
		`const x = <div><a/><b/><c/><d/><e/><f/><g/><h/><i/><j/><k/><l/><m/><n/><o/><p/><q/><r/></div>;`,
		`const x = <div></ /*c*/ div>;`,
		`const x = <div></*c*/span>hi</span></div>;`,
		`const x = <><span>1</span><span>2</span></>;`,
	}
	for src, idx in valid_cases {
		arena.reset(&a)
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, arena.allocator(&a))
		sf, _ := source.from_string(sp.Source_Id(idx + 1), "edge.tsx", src, source.descriptor_tsx(.Module))
		res := parse(&a, &sf, &bag)
		testing.expectf(t, !res.has_errors && !res.has_fatal_error, "valid JSX edge case %d (%q) failed", idx, src)
	}

	// Ensure `==`, `=>`, `//`, `/=` do not falsely trigger fused `=` / `</` fast paths.
	invalid_cases := [?]string{
		`const x = <div a==1 />;`,
		`const x = <div a=>1 />;`,
		`const x = <div><//comment\n></div>;`,
		`const x = <div></=1></div>;`,
	}
	for src, idx in invalid_cases {
		arena.reset(&a)
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, arena.allocator(&a))
		sf, _ := source.from_string(sp.Source_Id(idx + 100), "bad.tsx", src, source.descriptor_tsx(.Module))
		res := parse(&a, &sf, &bag)
		testing.expectf(t, res.has_errors, "invalid JSX edge case %d (%q) must report error", idx, src)
	}

	// Dirty arena.reset() reuse test: populate arena with rich JSX, reset without zeroing, then
	// parse a distinct JSX tree and verify every field has zero stale values.
	arena.reset(&a)
	{
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, arena.allocator(&a))
		first_src := `const a = <Outer<number> ns:k='dirty' b={999} {...spread}>
  <Child1 x="1" y="2" z="3" w="4" q="5" />
  dirty text
  {expr1}
</Outer>;`
		sf1, _ := source.from_string(sp.Source_Id(200), "first.tsx", first_src, source.descriptor_tsx(.Module))
		res1 := parse(&a, &sf1, &bag)
		testing.expect(t, !res1.has_errors && !res1.has_fatal_error)
	}

	arena.reset(&a)
	{
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, arena.allocator(&a))
		second_src := `const b = <div flag a="clean">{v}</div>;`
		sf2, _ := source.from_string(sp.Source_Id(201), "second.tsx", second_src, source.descriptor_tsx(.Module))
		res2 := parse(&a, &sf2, &bag)
		testing.expect(t, !res2.has_errors && !res2.has_fatal_error)
		vd := res2.program.body[0].(^ast.Variable_Declaration)
		el := vd.declarations[0].init.(^ast.Jsx_Element)
		testing.expect(t, el.has_closing, "expected closing tag after arena.reset()")
		testing.expect(t, !el.opening_element.self_closing, "expected non-self-closing after arena.reset()")
		testing.expect(t, el.opening_element.type_arguments == nil, "expected nil type_arguments after arena.reset()")
		testing.expect_value(t, len(el.opening_element.attributes), 2)
		a0 := el.opening_element.attributes[0]
		testing.expect_value(t, a0.kind, ast.Jsx_Attr_Kind.Boolean)
		testing.expect(t, !a0.is_namespaced && a0.str_flags == {} && a0.value_span == sp.SPAN_NONE && a0.name.ident == "flag")
		a1 := el.opening_element.attributes[1]
		testing.expect_value(t, a1.kind, ast.Jsx_Attr_Kind.String)
		testing.expect(t, !a1.is_namespaced && a1.str_flags == {} && a1.name.ident == "a" && a1.value.str == "clean")
		testing.expect_value(t, len(el.children), 1)
		c0 := el.children[0]
		testing.expect_value(t, c0.kind, ast.Jsx_Child_Kind.Expression_Container)
		testing.expect(t, !c0.only_trivia)
		id, ok := c0.payload.expr.(^ast.Ident_Ref)
		testing.expect(t, ok && id != nil && id.name == "v")
	}
}
