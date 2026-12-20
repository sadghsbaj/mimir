#+vet explicit-allocators
package fmt_json

import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:source"
import sp "mimir:span"
import ir "mimir_fmt:ir"
import json "../../json"

@(test)
test_redteam_json_spec_tricky_values :: proc(t: ^testing.T) {
	cases := [?]struct {
		name: string,
		src:  string,
	}{
		{"surrogate_pairs_and_escapes", `{"emoji":"\uD83D\uDE00","ctrl":"\u0000\b\f\n\r\t\"\\\/"}`},
		{"boundary_numbers", `[0,-0,1e308,-1e308,1e-308,9007199254740991,-9007199254740991,999999999999999999999999999999999]`},
		{"bom_object", "\xEF\xBB\xBF{\"a\":1,\"b\":[true,false,null]}"},
		{"crlf_strict", "{\r\n  \"x\": 1,\r\n  \"y\": [1, 2, 3]\r\n}\r\n"},
		{"unicode_keys_and_values", "{\"日本語\":\"🚀\",\"αβγ\":\"café\",\"\":\"empty\"}"},
		{"nested_empty_containers", `[[],{},[{}],{"a":[],"b":{}}]`} ,
	}

	for tc in cases {
		_verify_roundtrip_and_idempotency(t, tc.src, ir.DEFAULT_FORMAT_OPTIONS, false, tc.name)
	}
}

@(test)
test_redteam_jsonc_adversarial_comments_and_ignore :: proc(t: ^testing.T) {
	cases := [?]struct {
		name: string,
		src:  string,
	}{
		{
			"comments_around_colon_and_comma",
			"{\n" +
			"  /* before key */\n" +
			"  \"a\" /* pre-colon */ : /* post-colon */ 1 /* pre-comma */ , /* post-comma */\n" +
			"  \"b\" // line-pre-colon\n" +
			"  : // line-post-colon\n" +
			"  2 // line-pre-comma\n" +
			"  ,\n" +
			"  \"c\": 3 // after-last\n" +
			"}\n",
		},
		{
			"comments_inside_empty_containers",
			"{\n  \"emptyObj\": { /* c1 */\n    // c2\n  },\n  \"emptyArr\": [ // c3\n    /* c4 */\n  ]\n}\n",
		},
		{
			"ignore_at_eof",
			"{\"a\": 1}\n// mimir-fmt-ignore\n",
		},
		{
			"ignore_before_and_after_last_member",
			"{\n  \"a\": 1,\n  // mimir-fmt-ignore\n  \"b\": [1,   2,   3],\n  // mimir-fmt-ignore\n}\n",
		},
		{
			"ignore_root_crlf",
			"// mimir-fmt-ignore\r\n{\r\n  \"raw\":   [1,   2,   3]\r\n}\r\n",
		},
		{
			"ignore_after_colon_inline_and_multiline",
			"{\n  \"x\": /* mimir-fmt-ignore */ [1,   2,   3],\n  \"y\":\n    // mimir-fmt-ignore\n    [4,   5,   6]\n}\n",
		},
		{
			"ignore_with_inner_comments",
			"{\n  // mimir-fmt-ignore\n  \"arr\": [\n    1, // inner line comment\n    /* inner block */ 2\n  ]\n}\n",
		},
		{
			"bom_and_crlf_jsonc",
			"\xEF\xBB\xBF// header\r\n{\r\n  /* multi\r\n     line */\r\n  \"a\": 1, // tail\r\n}\r\n",
		},
		{
			"inline_block_around_delimiters",
			"{ /* open */ \"a\": [ /* a0 */ 1, /* a1 */ 2 /* a2 */ ] /* close */ }",
		},
		{
			"trailing_comma_pre_post_comments",
			"{\n  \"a\": 1 /* pre */ , /* post */\n}\n",
		},
	}

	opts_narrow := ir.Format_Options{line_width = 40, indent_width = 2}
	for tc in cases {
		_verify_roundtrip_and_idempotency(t, tc.src, ir.DEFAULT_FORMAT_OPTIONS, true, tc.name)
		_verify_roundtrip_and_idempotency(t, tc.src, opts_narrow, true, tc.name)
	}

	// Verify CRLF is completely normalized to LF in output.
	a := _make_arena(t)
	defer arena.destroy(&a)
	r := format_json(
		"// mimir-fmt-ignore\r\n{\r\n  \"k\":   [1,  2]\r\n}\r\n",
		ir.DEFAULT_FORMAT_OPTIONS,
		true,
		&a,
		nil,
		sp.SOURCE_ID_FIRST,
		context.allocator,
	)
	testing.expect(t, r.ok, "crlf jsonc ok")
	testing.expect(t, !strings.contains(r.output, "\r"), "output must not contain CR")
}

@(test)
test_redteam_json_syntax_error_and_comment_only_safety :: proc(t: ^testing.T) {
	bad_cases := [?]struct {
		name:     string,
		src:      string,
		is_jsonc: bool,
	}{
		{"empty_json", "", false},
		{"empty_jsonc", "   \n\t ", true},
		{"comment_only_jsonc", "// only line comment\n/* and block */\n", true},
		{"strict_rejects_comments", "{\"a\": 1} // nope\n", false},
		{"strict_rejects_trailing_comma", "[1, 2,]", false},
		{"invalid_utf8", "{\"a\": \"\xff\xfe\"}", false},
		{"binary_garbage", "\x00\x01\xff\xfe", true},
		{"overflow_float", "[1e500]", false},
	}

	a := _make_arena(t)
	defer arena.destroy(&a)

	for tc in bad_cases {
		arena.reset(&a)
		r := format_json(tc.src, ir.DEFAULT_FORMAT_OPTIONS, tc.is_jsonc, &a, nil, sp.SOURCE_ID_FIRST, context.allocator)
		testing.expectf(t, !r.ok, "[%s] must return ok=false", tc.name)
		testing.expectf(t, r.skipped_syntax_error, "[%s] must set skipped_syntax_error=true", tc.name)
		testing.expect_value(t, r.output, "")
	}

	// Verify deep 128-level nesting formats and round-trips cleanly.
	sb: strings.Builder
	strings.builder_init(&sb, context.allocator)
	defer strings.builder_destroy(&sb)
	for _ in 0 ..< 128 {
		strings.write_byte(&sb, '[')
	}
	strings.write_string(&sb, "42")
	for _ in 0 ..< 128 {
		strings.write_byte(&sb, ']')
	}
	deep := strings.to_string(sb)
	_verify_roundtrip_and_idempotency(t, deep, ir.DEFAULT_FORMAT_OPTIONS, false, "deep_128")

	// Sanity check re-parse on formatted deep JSON.
	arena.reset(&a)
	r_deep := format_json(deep, ir.DEFAULT_FORMAT_OPTIONS, false, &a, nil, sp.SOURCE_ID_FIRST, context.allocator)
	testing.expect(t, r_deep.ok, "deep 128 ok")
	sf, _ := source.from_string(sp.SOURCE_ID_FIRST, "deep", r_deep.output, {})
	pr := json.parse(&a, &sf, nil, json.Parse_Options{max_depth = json.MAX_ALLOWED_DEPTH})
	testing.expect(t, !pr.has_errors, "deep 128 reparses cleanly")
}
