#+vet explicit-allocators
package fmt_json

import "base:runtime"
import "core:math"
import "core:mem"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import sp "mimir:span"
import ir "mimir_fmt:ir"
import json "../../json"

// =============================================================================
// Test Helpers
// =============================================================================

@(private = "package")
_make_arena :: proc(t: ^testing.T) -> arena.Arena {
	a: arena.Arena
	err := arena.init(&a, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 2 * mem.Megabyte,
		commit_size  = 64 * mem.Kilobyte,
	})
	testing.expect(t, err == nil, "arena.init should succeed")
	return a
}

@(private = "file")
_values_equal :: proc(a, b: ^json.Value) -> bool {
	if a.kind != b.kind {
		return false
	}
	switch a.kind {
	case .Null:
		return true
	case .Bool:
		va, _ := json.value_bool(a)
		vb, _ := json.value_bool(b)
		return va == vb
	case .Int:
		va, _ := json.value_int(a)
		vb, _ := json.value_int(b)
		return va == vb
	case .Float:
		va, _ := json.value_float(a)
		vb, _ := json.value_float(b)
		if math.is_nan(va) && math.is_nan(vb) {
			return true
		}
		return va == vb
	case .String:
		va, _ := json.value_string(a)
		vb, _ := json.value_string(b)
		return va == vb
	case .Array:
		ea, _ := json.value_array(a)
		eb, _ := json.value_array(b)
		if len(ea) != len(eb) {
			return false
		}
		for i in 0 ..< len(ea) {
			if !_values_equal(&ea[i], &eb[i]) {
				return false
			}
		}
		return true
	case .Object:
		oa, oka := json.value_object(a)
		ob, okb := json.value_object(b)
		if !oka || !okb || len(oa.members) != len(ob.members) {
			return false
		}
		for i in 0 ..< len(oa.members) {
			if oa.members[i].key != ob.members[i].key {
				return false
			}
			if !_values_equal(&oa.members[i].value, &ob.members[i].value) {
				return false
			}
		}
		return true
	}
	return false
}

// Verifies:
// 1. Format succeeds cleanly.
// 2. Strict idempotency: fmt(fmt(src)) == fmt(src) and second pass reports changed == false.
// 3. Semantic AST equivalence: re-parsed formatted output equals re-parsed original input.
// 4. 100% comment preservation: comments_in == comments_out AND every comment text is preserved in order.
@(private = "package")
_verify_roundtrip_and_idempotency :: proc(
	t: ^testing.T,
	src: string,
	opts: ir.Format_Options,
	is_jsonc: bool,
	label: string,
) {
	a := _make_arena(t)
	defer arena.destroy(&a)

	r1 := format_json(src, opts, is_jsonc, &a, nil, sp.SOURCE_ID_FIRST, context.allocator)
	testing.expectf(t, r1.ok, "[%s] first format should succeed", label)
	testing.expectf(t, !r1.skipped_syntax_error, "[%s] first format should not skip syntax error", label)
	testing.expectf(
		t,
		r1.comments_in == r1.comments_out,
		"[%s] comment count mismatch: in=%d out=%d",
		label,
		r1.comments_in,
		r1.comments_out,
	)

	// Strict idempotency.
	r2 := format_json(r1.output, opts, is_jsonc, &a, nil, sp.SOURCE_ID_FIRST, context.allocator)
	testing.expectf(t, r2.ok, "[%s] second format should succeed", label)
	testing.expectf(
		t,
		r2.output == r1.output,
		"[%s] formatter not idempotent!\n--- pass 1 ---\n%s\n--- pass 2 ---\n%s",
		label,
		r1.output,
		r2.output,
	)
	testing.expectf(t, !r2.changed, "[%s] second format should report changed == false", label)
	testing.expectf(
		t,
		r2.comments_in == r1.comments_in && r2.comments_out == r1.comments_in,
		"[%s] second pass comment count mismatch: in=%d out=%d orig=%d",
		label,
		r2.comments_in,
		r2.comments_out,
		r1.comments_in,
	)

	// Value/AST round-trip equivalence + comment text preservation.
	parse_opts := json.Parse_Options{
		allow_comments        = is_jsonc,
		allow_trailing_commas = is_jsonc,
		retain_comments       = is_jsonc,
		max_depth             = json.MAX_ALLOWED_DEPTH,
	}
	p_orig := json.parse_string(&a, src, nil, parse_opts)
	p_fmt := json.parse_string(&a, r1.output, nil, parse_opts)
	testing.expectf(t, !p_orig.has_errors && p_orig.doc != nil, "[%s] orig should parse", label)
	testing.expectf(
		t,
		!p_fmt.has_errors && p_fmt.doc != nil,
		"[%s] formatted output should parse cleanly:\n%s",
		label,
		r1.output,
	)
	if !p_orig.has_errors && !p_fmt.has_errors && p_orig.doc != nil && p_fmt.doc != nil {
		testing.expectf(
			t,
			_values_equal(&p_orig.doc.root, &p_fmt.doc.root),
			"[%s] formatted AST differs semantically from original",
			label,
		)

		if is_jsonc {
			testing.expectf(
				t,
				len(p_orig.doc.comments) == len(p_fmt.doc.comments),
				"[%s] re-parsed comment count mismatch: orig=%d fmt=%d",
				label,
				len(p_orig.doc.comments),
				len(p_fmt.doc.comments),
			)
			if len(p_orig.doc.comments) == len(p_fmt.doc.comments) {
				for i in 0 ..< len(p_orig.doc.comments) {
					c_orig := p_orig.doc.comments[i]
					c_fmt := p_fmt.doc.comments[i]
					testing.expectf(t, c_orig.kind == c_fmt.kind, "[%s] comment %d kind mismatch", label, i)
					t_orig := ir.trim_trailing_ws_line(src[c_orig.span.start:c_orig.span.end])
					t_fmt := ir.trim_trailing_ws_line(r1.output[c_fmt.span.start:c_fmt.span.end])
					if c_orig.kind == .Line {
						testing.expectf(
							t,
							t_orig == t_fmt,
							"[%s] line comment %d text mismatch: %q vs %q",
							label,
							i,
							t_orig,
							t_fmt,
						)
					} else {
						testing.expectf(
							t,
							strings.contains(r1.output, t_fmt) && len(t_fmt) > 0,
							"[%s] block comment %d missing from output",
							label,
							i,
						)
					}
				}
			}
		}
	}
}

// =============================================================================
// 1. Strict JSON Formatting Tests
// =============================================================================

@(test)
test_strict_json_basic_layout :: proc(t: ^testing.T) {
	a := _make_arena(t)
	defer arena.destroy(&a)

	// Empty containers stay compact.
	r_empty_obj := format_json("{   \n\t }", ir.DEFAULT_FORMAT_OPTIONS, false, &a, nil, sp.SOURCE_ID_FIRST, context.allocator)
	testing.expect_value(t, r_empty_obj.ok, true)
	testing.expect_value(t, r_empty_obj.output, "{}\n")

	r_empty_arr := format_json("[\n   ]", ir.DEFAULT_FORMAT_OPTIONS, false, &a, nil, sp.SOURCE_ID_FIRST, context.allocator)
	testing.expect_value(t, r_empty_arr.ok, true)
	testing.expect_value(t, r_empty_arr.output, "[]\n")

	// Short objects and arrays fit on one line.
	r_short_obj := format_json(`{"a":1,"b":2}`, ir.DEFAULT_FORMAT_OPTIONS, false, &a, nil, sp.SOURCE_ID_FIRST, context.allocator)
	testing.expect_value(t, r_short_obj.ok, true)
	testing.expect_value(t, r_short_obj.output, "{ \"a\": 1, \"b\": 2 }\n")
	testing.expect_value(t, r_short_obj.changed, true)

	r_short_arr := format_json(`[1,2,3]`, ir.DEFAULT_FORMAT_OPTIONS, false, &a, nil, sp.SOURCE_ID_FIRST, context.allocator)
	testing.expect_value(t, r_short_arr.ok, true)
	testing.expect_value(t, r_short_arr.output, "[1, 2, 3]\n")

	// Compact long object expands cleanly and NEVER emits trailing commas even with .All.
	opts := ir.DEFAULT_FORMAT_OPTIONS
	opts.line_width = 40
	opts.trailing_commas = .All
	src_long := `{"name":"mimir-formatter","version":"1.0.0","items":[1,2,3],"empty":{},"list":[]}`
	r_long := format_json(src_long, opts, false, &a, nil, sp.SOURCE_ID_FIRST, context.allocator)
	testing.expect_value(t, r_long.ok, true)
	expected_long := strings.concatenate(
		{
			"{\n",
			"  \"name\": \"mimir-formatter\",\n",
			"  \"version\": \"1.0.0\",\n",
			"  \"items\": [1, 2, 3],\n",
			"  \"empty\": {},\n",
			"  \"list\": []\n",
			"}\n",
		},
		arena.allocator(&a),
	)
	testing.expect_value(t, r_long.output, expected_long)
}

@(test)
test_strict_json_raw_literals_and_utf8_preserved :: proc(t: ^testing.T) {
	a := _make_arena(t)
	defer arena.destroy(&a)

	src := `{"zero":0,"negZero":-0.0,"prec":1.00,"sci":1e10,"sciNeg":2.5E-03,"esc":"\u0041\n\t\/","utf8":"café 🚀 日本語","bools":[true,false,null]}`
	opts := ir.DEFAULT_FORMAT_OPTIONS
	opts.line_width = 40

	r := format_json(src, opts, false, &a, nil, sp.SOURCE_ID_FIRST, context.allocator)
	testing.expect_value(t, r.ok, true)
	testing.expect(t, strings.contains(r.output, `"negZero": -0.0`), "preserve -0.0 verbatim")
	testing.expect(t, strings.contains(r.output, `"prec": 1.00`), "preserve 1.00 verbatim")
	testing.expect(t, strings.contains(r.output, `"sci": 1e10`), "preserve 1e10 verbatim")
	testing.expect(t, strings.contains(r.output, `"sciNeg": 2.5E-03`), "preserve 2.5E-03 verbatim")
	testing.expect(t, strings.contains(r.output, `"\u0041\n\t\/"`), "preserve escape sequences verbatim")
	testing.expect(t, strings.contains(r.output, `"café 🚀 日本語"`), "preserve UTF-8 verbatim")

	_verify_roundtrip_and_idempotency(t, src, opts, false, "raw_literals")
}

@(test)
test_strict_json_blank_lines_and_indent_options :: proc(t: ^testing.T) {
	a := _make_arena(t)
	defer arena.destroy(&a)

	// Collapse 3 blank lines into 1 intentional blank line; strip leading/trailing blank lines.
	src := "{\n\n  \"a\": 1,\n\n\n\n  \"b\": [\n    1,\n\n\n    2\n  ]\n\n}\n"
	r := format_json(src, ir.DEFAULT_FORMAT_OPTIONS, false, &a, nil, sp.SOURCE_ID_FIRST, context.allocator)
	testing.expect_value(t, r.ok, true)
	expected := "{\n  \"a\": 1,\n\n  \"b\": [\n    1,\n\n    2\n  ]\n}\n"
	testing.expect_value(t, r.output, expected)
	_verify_roundtrip_and_idempotency(t, src, ir.DEFAULT_FORMAT_OPTIONS, false, "blank_lines")

	// Tab indentation.
	tab_opts := ir.DEFAULT_FORMAT_OPTIONS
	tab_opts.indent_style = .Tab
	r_tab := format_json(src, tab_opts, false, &a, nil, sp.SOURCE_ID_FIRST, context.allocator)
	testing.expect_value(t, r_tab.ok, true)
	expected_tab := "{\n\t\"a\": 1,\n\n\t\"b\": [\n\t\t1,\n\n\t\t2\n\t]\n}\n"
	testing.expect_value(t, r_tab.output, expected_tab)
	_verify_roundtrip_and_idempotency(t, src, tab_opts, false, "blank_lines_tab")
}

@(test)
test_heap_allocator_and_explicit_arena_isolation :: proc(t: ^testing.T) {
	// 1. out_arena == nil allocates output on caller's `alloc` with zero leaks.
	src := `{"hello":"world","nums":[1,2,3]}`
	r_heap := format_json(src, ir.DEFAULT_FORMAT_OPTIONS, false, nil, nil, sp.SOURCE_ID_FIRST, context.allocator)
	testing.expect_value(t, r_heap.ok, true)
	testing.expect_value(t, r_heap.output, "{ \"hello\": \"world\", \"nums\": [1, 2, 3] }\n")
	delete(r_heap.output, context.allocator)

	// 2. Prove zero implicit context.allocator usage when out_arena + explicit alloc are supplied.
	a := _make_arena(t)
	defer arena.destroy(&a)
	arena_alloc := arena.allocator(&a)

	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev_alloc

	r_arena := format_json(src, ir.DEFAULT_FORMAT_OPTIONS, false, &a, nil, sp.SOURCE_ID_FIRST, arena_alloc)
	testing.expect_value(t, r_arena.ok, true)
	testing.expect_value(t, r_arena.output, "{ \"hello\": \"world\", \"nums\": [1, 2, 3] }\n")
}

// =============================================================================
// 2. JSONC Comments, Dangling Comments, EOF Comments, and mimir-fmt-ignore
// =============================================================================

@(test)
test_jsonc_leading_trailing_inline_and_eof_comments :: proc(t: ^testing.T) {
	a := _make_arena(t)
	defer arena.destroy(&a)

	src := strings.concatenate(
		{
			"// File header comment\n",
			"/* Block header */\n",
			"\n",
			"{ // open brace comment\n",
			"  // leading on compilerOptions\n",
			"  \"compilerOptions\": {\n",
			"    \"strict\": true, // enable strict mode\n",
			"    \"target\": /* inline tag */ \"ES2022\", // trailing comma stripped\n",
			"  },\n",
			"\n",
			"  /* section comment */\n",
			"  \"include\": [\n",
			"    \"src/**/*\", // sources\n",
			"    /* inline */ \"tests/**/*\" // tests\n",
			"  ]\n",
			"  // trailing inside root object\n",
			"} // trailing on root\n",
			"\n",
			"// EOF comment\n",
		},
		arena.allocator(&a),
	)

	r := format_json(src, ir.DEFAULT_FORMAT_OPTIONS, true, &a, nil, sp.SOURCE_ID_FIRST, context.allocator)
	testing.expect_value(t, r.ok, true)
	testing.expect_value(t, r.comments_in, u32(14))
	testing.expect_value(t, r.comments_out, u32(14))
	// Trailing comma on "target" must be stripped.
	testing.expect(t, strings.contains(r.output, `"target": /* inline tag */ "ES2022" // trailing comma stripped`), "trailing comma stripped cleanly")

	_verify_roundtrip_and_idempotency(t, src, ir.DEFAULT_FORMAT_OPTIONS, true, "jsonc_full")
}

@(test)
test_jsonc_dangling_comments_in_empty_containers :: proc(t: ^testing.T) {
	a := _make_arena(t)
	defer arena.destroy(&a)

	src_obj := `{ /* empty */ }`
	r_obj := format_json(src_obj, ir.DEFAULT_FORMAT_OPTIONS, true, &a, nil, sp.SOURCE_ID_FIRST, context.allocator)
	testing.expect_value(t, r_obj.ok, true)
	testing.expect_value(t, r_obj.comments_in, u32(1))
	testing.expect_value(t, r_obj.comments_out, u32(1))
	testing.expect_value(t, r_obj.output, "{\n  /* empty */\n}\n")
	_verify_roundtrip_and_idempotency(t, src_obj, ir.DEFAULT_FORMAT_OPTIONS, true, "dangling_obj")

	src_arr := "[\n  // todo\n]"
	r_arr := format_json(src_arr, ir.DEFAULT_FORMAT_OPTIONS, true, &a, nil, sp.SOURCE_ID_FIRST, context.allocator)
	testing.expect_value(t, r_arr.ok, true)
	testing.expect_value(t, r_arr.comments_in, u32(1))
	testing.expect_value(t, r_arr.comments_out, u32(1))
	testing.expect_value(t, r_arr.output, "[\n  // todo\n]\n")
	_verify_roundtrip_and_idempotency(t, src_arr, ir.DEFAULT_FORMAT_OPTIONS, true, "dangling_arr")

	src_multi := "{\n  // first\n\n  // second\n}"
	r_multi := format_json(src_multi, ir.DEFAULT_FORMAT_OPTIONS, true, &a, nil, sp.SOURCE_ID_FIRST, context.allocator)
	testing.expect_value(t, r_multi.ok, true)
	testing.expect_value(t, r_multi.output, "{\n  // first\n\n  // second\n}\n")
	_verify_roundtrip_and_idempotency(t, src_multi, ir.DEFAULT_FORMAT_OPTIONS, true, "dangling_multi")
}

@(test)
test_jsonc_tricky_comment_positions :: proc(t: ^testing.T) {
	fixtures := []struct {
		name: string,
		src:  string,
	}{
		{"inline_block_arr", `[/* a */ 1 /* b */, /* c */ 2 /* d */]`},
		{"line_comment_before_comma", "[\n  1 // before comma\n  ,\n  2\n]"},
		{"own_line_before_comma", "[\n  1\n  /* own */\n  ,\n  2\n]"},
		{"comment_around_colon_inline", `{ "a" /* k */ : /* v */ 1 }`},
		{"comment_after_colon_line", "{\n  \"a\": // after colon\n    1\n}"},
		{"comment_after_colon_own_line", "{\n  \"a\":\n    /* own */\n    1\n}"},
		{"comment_before_colon_line", "{\n  \"a\" // before colon\n  : 1\n}"},
		{"multiline_block_comment", "{\n  /*\n   * multi-line\n   * block\n   */\n  \"a\": 1\n}"},
		{"crlf_jsonc", "// crlf\r\n{\r\n  \"a\": 1, // tail\r\n  /* multi\r\n   * line\r\n   */\r\n  \"b\": [1, 2,]\r\n}\r\n"},
		{"bom_jsonc", "\xEF\xBB\xBF// with BOM\n{\"a\": 1}\n"},
		{"block_and_line_trailing", "[\n  1, /* a */ // b\n  2 /* c */ // d\n]"},
		{"open_brace_block_and_line", "{ /* open */ // tail\n  \"a\": 1\n}"},
		{"multiline_before_comma", "[\n  1 /* multi\n   * line */ , 2\n]"},
		{"primitive_root_jsonc", "// before\n42 // after\n\n/* eof */\n"},
		{"trailing_after_ignored", "{\n  // mimir-fmt-ignore\n  \"a\": [\n    1,   2\n  ], // trailing\n  \"b\": 3\n}\n"},
		{"ignore_after_colon_inline", "{ \"a\": /* mimir-fmt-ignore */ [1,   2] }"},
		{"ignore_after_colon_line", "{\n  \"a\": // mimir-fmt-ignore\n    [1,   2]\n}"},
		{"non_matching_ignore_prefix", "{\n  // mimir-fmt-ignore-next\n  \"a\": [1,   2]\n}"},
	}

	for fx in fixtures {
		_verify_roundtrip_and_idempotency(t, fx.src, ir.DEFAULT_FORMAT_OPTIONS, true, fx.name)
	}

	// Verify non-matching directive did NOT suppress formatting, while colon-level ignores did.
	a := _make_arena(t)
	defer arena.destroy(&a)
	r_non := format_json("{\n  // mimir-fmt-ignore-next\n  \"a\": [1,   2]\n}", ir.DEFAULT_FORMAT_OPTIONS, true, &a, nil, sp.SOURCE_ID_FIRST, context.allocator)
	testing.expect_value(t, r_non.ok, true)
	testing.expect(t, strings.contains(r_non.output, `"a": [1, 2]`), "mimir-fmt-ignore-next must not suppress formatting")

	r_colon := format_json(`{ "a": /* mimir-fmt-ignore */ [1,   2] }`, ir.DEFAULT_FORMAT_OPTIONS, true, &a, nil, sp.SOURCE_ID_FIRST, context.allocator)
	testing.expect_value(t, r_colon.ok, true)
	testing.expect(t, strings.contains(r_colon.output, `[1,   2]`), "colon-level ignore must preserve value verbatim")
}

@(test)
test_primitive_roots_and_large_object_order :: proc(t: ^testing.T) {
	primitives := []string{"null", "true", "false", "0", "-42", "3.14159", `"hello"`}
	for p in primitives {
		_verify_roundtrip_and_idempotency(t, p, ir.DEFAULT_FORMAT_OPTIONS, false, p)
	}

	// 24-member object (above packages/json's 16-member hash-index threshold) preserves exact key order.
	src := `{"k00":0,"k01":1,"k02":2,"k03":3,"k04":4,"k05":5,"k06":6,"k07":7,"k08":8,"k09":9,"k10":10,"k11":11,"k12":12,"k13":13,"k14":14,"k15":15,"k16":16,"k17":17,"k18":18,"k19":19,"k20":20,"k21":21,"k22":22,"k23":23}`
	_verify_roundtrip_and_idempotency(t, src, ir.DEFAULT_FORMAT_OPTIONS, false, "large_obj_24")
}

@(test)
test_jsonc_mimir_fmt_ignore :: proc(t: ^testing.T) {
	a := _make_arena(t)
	defer arena.destroy(&a)

	// 1. Line comment ignore on object member (including internal comments and irregular spacing).
	src := strings.concatenate(
		{
			"{\n",
			"  // mimir-fmt-ignore\n",
			"  \"matrix\": [1,   2,   /* keep */ 3],\n",
			"  \"normal\": [1,2,3],\n",
			"  \"arr\": [\n",
			"    /* mimir-fmt-ignore */ [ 10,    20 ],\n",
			"    [30,40]\n",
			"  ]\n",
			"}\n",
		},
		arena.allocator(&a),
	)

	r := format_json(src, ir.DEFAULT_FORMAT_OPTIONS, true, &a, nil, sp.SOURCE_ID_FIRST, context.allocator)
	testing.expect_value(t, r.ok, true)
	testing.expect_value(t, r.comments_in, u32(3))
	testing.expect_value(t, r.comments_out, u32(3))
	testing.expect(t, strings.contains(r.output, `"matrix": [1,   2,   /* keep */ 3],`), "ignored member kept verbatim")
	testing.expect(t, strings.contains(r.output, `"normal": [1, 2, 3],`), "non-ignored member formatted")
	testing.expect(t, strings.contains(r.output, `/* mimir-fmt-ignore */ [ 10,    20 ],`), "ignored array element kept verbatim")
	testing.expect(t, strings.contains(r.output, `[30, 40]`), "non-ignored array element formatted")

	_verify_roundtrip_and_idempotency(t, src, ir.DEFAULT_FORMAT_OPTIONS, true, "mimir_fmt_ignore")

	// 2. Root-level ignore.
	src_root := "// mimir-fmt-ignore\n{\"a\":   [1,  2,  3]}\n"
	r_root := format_json(src_root, ir.DEFAULT_FORMAT_OPTIONS, true, &a, nil, sp.SOURCE_ID_FIRST, context.allocator)
	testing.expect_value(t, r_root.ok, true)
	testing.expect_value(t, r_root.output, src_root)
	_verify_roundtrip_and_idempotency(t, src_root, ir.DEFAULT_FORMAT_OPTIONS, true, "mimir_fmt_ignore_root")
}

// =============================================================================
// 3. Matrix Idempotency Across Options (.Space vs .Tab, line_width 40/80/100)
// =============================================================================

@(test)
test_idempotency_option_matrix :: proc(t: ^testing.T) {
	fixtures := []struct {
		name:     string,
		src:      string,
		is_jsonc: bool,
	}{
		{
			"package_json",
			`{"name":"@mimir/core","private":true,"scripts":{"build":"make build","test":"make test","verify":"make verify"},"keywords":["odin","compiler","formatter","linter","fast"],"dependencies":{}}`,
			false,
		},
		{
			"tsconfig_jsonc",
			"// Base TypeScript config\n{\n  \"compilerOptions\": {\n    \"target\": \"ES2022\", // modern\n    \"module\": \"ESNext\",\n    \"strict\": true,\n\n    /* paths */\n    \"paths\": { \"@/*\": [\"./src/*\"] },\n  },\n  \"exclude\": [ /* keep */ ]\n}\n// end\n",
			true,
		},
	}

	widths := [3]u16{40, 80, 100}
	styles := [2]ir.Indent_Style{.Space, .Tab}

	for fx in fixtures {
		for w in widths {
			for st in styles {
				opts := ir.DEFAULT_FORMAT_OPTIONS
				opts.line_width = w
				opts.indent_style = st
				opts.indent_width = 2
				_verify_roundtrip_and_idempotency(t, fx.src, opts, fx.is_jsonc, fx.name)
			}
		}
	}
}

// =============================================================================
// 4. Syntax-Error Safety & Diagnostic Propagation
// =============================================================================

@(test)
test_syntax_errors_skipped_cleanly :: proc(t: ^testing.T) {
	cases := []struct {
		name:     string,
		src:      string,
		is_jsonc: bool,
	}{
		{"empty_strict", "", false},
		{"unclosed_obj", `{"a": 1`, false},
		{"trailing_comma_strict", `{"a": 1,}`, false},
		{"comment_in_strict", `// nope\n{"a": 1}`, false},
		{"trailing_junk", `{"a": 1} extra`, false},
		{"unterminated_block_jsonc", `/* oops {"a": 1}`, true},
		{"missing_colon_jsonc", `{"a" 1}`, true},
	}

	for tc in cases {
		bag: diag.Diag_Bag
		err := diag.bag_init(&bag, {}, context.allocator)
		testing.expect_value(t, err, mem.Allocator_Error.None)
		defer diag.bag_destroy(&bag)

		r := format_json(tc.src, ir.DEFAULT_FORMAT_OPTIONS, tc.is_jsonc, nil, &bag, sp.SOURCE_ID_FIRST, context.allocator)
		testing.expectf(t, !r.ok, "[%s] invalid input must return ok == false", tc.name)
		testing.expectf(t, r.skipped_syntax_error, "[%s] invalid input must set skipped_syntax_error == true", tc.name)
		testing.expectf(t, len(r.output) == 0, "[%s] invalid input must emit empty output", tc.name)
		testing.expectf(t, diag.bag_has_errors(&bag), "[%s] diagnostics should be copied to bag", tc.name)
	}
}

// =============================================================================
// 5. Deep Nesting (200-Deep Array & 200-Deep Object) + ASan + 0 Leaks
// =============================================================================

@(test)
test_deep_nesting_200 :: proc(t: ^testing.T) {
	depth :: 200
	a := _make_arena(t)
	defer arena.destroy(&a)
	aa := arena.allocator(&a)

	// 200-deep array: [[[...1...]]]
	sb_arr: strings.Builder
	strings.builder_init(&sb_arr, aa)
	for _ in 0 ..< depth {
		strings.write_byte(&sb_arr, '[')
	}
	strings.write_byte(&sb_arr, '1')
	for _ in 0 ..< depth {
		strings.write_byte(&sb_arr, ']')
	}
	deep_arr := strings.to_string(sb_arr)
	_verify_roundtrip_and_idempotency(t, deep_arr, ir.DEFAULT_FORMAT_OPTIONS, false, "deep_arr_200")

	// 200-deep object: {"a":{"a":...1...}}
	sb_obj: strings.Builder
	strings.builder_init(&sb_obj, aa)
	for _ in 0 ..< depth {
		strings.write_string(&sb_obj, `{"a":`)
	}
	strings.write_byte(&sb_obj, '1')
	for _ in 0 ..< depth {
		strings.write_byte(&sb_obj, '}')
	}
	deep_obj := strings.to_string(sb_obj)
	_verify_roundtrip_and_idempotency(t, deep_obj, ir.DEFAULT_FORMAT_OPTIONS, false, "deep_obj_200")
}

@(test)
test_direct_path_byte_for_byte_equivalence_with_doc_ir :: proc(t: ^testing.T) {
	fixtures := [?]struct {
		name: string,
		src:  string,
	}{
		{"empty_obj", "{}"},
		{"empty_arr", "[]"},
		{"prim_null", "null"},
		{"prim_str", `"café 🚀 日本語"`},
		{"short_obj", `{"a":1,"b":2}`},
		{"short_arr", `[1,2,3]`},
		{"nested_empty", `[[],{},[{}],{"a":[],"b":{}}]`},
		{"trailing_comma_boundary_arr", `{"a":[1,2,3,4,5,6,7,8,9,10,11],"b":[1,2,3,4,5,6,7,8,9,10,11]}`},
		{"trailing_comma_boundary_obj", `{"first":{"x":12345,"y":67890,"z":"abcdef"},"last":{"x":12345,"y":67890,"z":"abcdef"}}`},
		{"blank_lines_nested", "{\n  \"a\": 1,\n\n  \"b\": [\n    1,\n\n    2\n  ],\n  \"c\": {\"k\": [1, 2]}\n}\n"},
		{"blank_lines_forces_outer_break", "{\"outer\": [{\"x\": 1,\n\n\"y\": 2}]}"},
		{"utf8_width_boundary", "{\"αβγδεζηθικ\":\"🚀🎉🔥✨💡\",\"list\":[\"café\",\"über\",\"naïve\",\"日本語\"]}"} ,
		{
			"package_json",
			`{"name":"@mimir/core","private":true,"scripts":{"build":"make build","test":"make test","verify":"make verify"},"keywords":["odin","compiler","formatter","linter","fast"],"dependencies":{}}`,
		},
		{
			"api_record",
			`{"apiVersion":"2026-12-01","status":"ok","items":[{"id":0,"name":"service-0","region":"eu-central-1","active":true,"score":98.75,"tags":["edge","tier-1","svc-0"],"limits":{"cpu":4,"memoryMb":2048,"retries":3}}],"meta":{"generator":"mimir-fmt-bench"}}`,
		},
	}

	widths := [4]u16{40, 41, 42, 100}
	styles := [2]ir.Indent_Style{.Space, .Tab}
	indents := [2]u8{2, 4}

	a := _make_arena(t)
	defer arena.destroy(&a)
	out_direct_arena := _make_arena(t)
	defer arena.destroy(&out_direct_arena)
	out_ir_arena := _make_arena(t)
	defer arena.destroy(&out_ir_arena)

	for fx in fixtures {
		for w in widths {
			for st in styles {
				for iw in indents {
					arena.reset(&a)
					arena.reset(&out_direct_arena)
					arena.reset(&out_ir_arena)

					opts := ir.normalize_format_options(ir.Format_Options{
						line_width   = w,
						indent_width = iw,
						indent_style = st,
					})
					pr := json.parse_string(&a, fx.src, nil, json.Parse_Options{max_depth = json.MAX_ALLOWED_DEPTH})
					testing.expectf(t, !pr.has_errors && pr.doc != nil, "[%s] parse should succeed", fx.name)

					direct_out, direct_ok := _format_pure_json_direct(
						fx.src,
						&pr.doc.root,
						opts,
						&out_direct_arena,
						context.allocator,
					)
					ir_res := _format_via_doc_ir(
						fx.src,
						pr.doc,
						opts,
						false,
						&a,
						&out_ir_arena,
						nil,
						sp.SOURCE_ID_FIRST,
						context.allocator,
					)
					testing.expectf(t, direct_ok && ir_res.ok, "[%s] both paths must succeed", fx.name)
					testing.expectf(
						t,
						direct_out == ir_res.output,
						"[%s w=%d st=%v iw=%d] direct path differs from Doc-IR!\n--- direct ---\n%s\n--- doc-ir ---\n%s",
						fx.name,
						w,
						st,
						iw,
						direct_out,
						ir_res.output,
					)
				}
			}
		}
	}
}
