#+vet explicit-allocators
package fmt_yaml

import "core:strings"
import "core:testing"
import ir "mimir_fmt:ir"

@(test)
test_redteam_yaml_alias_anchor_tag_keys_need_space_before_colon :: proc(t: ^testing.T) {
	// Regressions from yaml-test-suite (26DV, E76Z, FH7J, PW8X, WZ62, X38W) and biome-yaml:
	// YAML 1.2 allows `:` inside anchor/alias/tag names, so `*a : v`, `&a : v`, `!!str : v` MUST keep a space before `:`.
	cases := [?]struct {
		name: string,
		src:  string,
	}{
		{
			"alias_and_anchor_keys_block",
			"&a a: &b b\n*b : *a\n",
		},
		{
			"26DV_mixed_quoted_alias_anchor_keys",
			"\"top1\" : \n  \"key1\" : &alias1 scalar1\n'top2' : \n  'key2' : &alias2 scalar2\ntop3: &node3 \n  *alias1 : scalar3\ntop4: \n  *alias2 : scalar4\ntop5   :    \n  scalar5\ntop6: \n  &anchor6 'key6' : scalar6\n",
		},
		{
			"FH7J_tag_only_keys",
			"- !!str\n-\n  !!null : a\n  b: !!str\n- !!str : !!null\n",
		},
		{
			"PW8X_anchor_only_keys",
			"- &a\n- a\n-\n  &a : a\n  b: &b\n-\n  &c : &a\n-\n  ? &d\n-\n  ? &e\n  : &a\n",
		},
		{
			"WZ62_flow_tag_only_key",
			"{\n  foo : !!str,\n  !!str : bar,\n}\n",
		},
		{
			"X38W_flow_alias_key",
			"{ &a [a, &b b]: *b, *a : [c, *b, d]}\n",
		},
		{
			"biome_flow_mapping_empty_plain_with_props",
			"[&abc : \"x\", {&xyz}, {&cde :\"y\"}]\n",
		},
		{
			"biome_flow_seq_tag_colon_key",
			"[1, \"abc\", &x !!x, !foo: abc, !bar : xyz]\n",
		},
	}

	for tc in cases {
		out := _assert_yaml_roundtrip(t, tc.src, ir.DEFAULT_FORMAT_OPTIONS, tc.name)
		delete(out, context.allocator)
	}
}

@(test)
test_redteam_yaml_empty_keep_block_scalars :: proc(t: ^testing.T) {
	// Regressions from yaml-test-suite (2G84/03, JEF9/01, JEF9/02, K858) and biome-yaml:
	cases := [?]struct {
		name: string,
		src:  string,
	}{
		{"2G84_03_empty_keep_no_trailing_nl", "--- |1+"},
		{"JEF9_01_keep_spaces_nl", "- |+\n   \n"},
		{"JEF9_02_keep_spaces_no_nl", "- |+\n   "},
		{"K858_strip_clip_keep_empty", "strip: >-\n\nclip: >\n\nkeep: |+\n\n"},
		{"biome_folded_empty_keep_mid", "- >- # comment\n ab\n\n- >+\n\n- >-4 # comment\n    xyz\n\n- >-2\n  # comment\n  xyz\n"},
		{"biome_literal_empty_keep_mid", "- |-\n ab\n\n- |+ # comment\n\n- |1-\n xyz\n"},
	}

	for tc in cases {
		out := _assert_yaml_roundtrip(t, tc.src, ir.DEFAULT_FORMAT_OPTIONS, tc.name)
		delete(out, context.allocator)
	}
}

@(test)
test_redteam_yaml_explicit_complex_keys_and_flow_keys :: proc(t: ^testing.T) {
	// Regressions from yaml-test-suite (5WE3, CT4Q, KK5P, M5DY) and biome-yaml:
	cases := [?]struct {
		name: string,
		src:  string,
	}{
		{
			"5WE3_explicit_key_with_comments",
			"? explicit key # Empty value\n? |\n  block key\n: - one # Explicit compact\n  - two # block value\n",
		},
		{
			"CT4Q_flow_single_pair_multiline_explicit_key",
			"[\n? foo\n bar : baz\n]\n",
		},
		{
			"KK5P_complex_keys_empty_and_block",
			"complex1:\n  ? - a\ncomplex2:\n  ? - a\n  : b\ncomplex3:\n  ? - a\n  : >\n    b\ncomplex4:\n  ? >\n    a\n  :\ncomplex5:\n  ? - a\n  : - b\n",
		},
		{
			"M5DY_multiline_flow_key_idempotency",
			"? - Detroit Tigers\n  - Chicago cubs\n:\n  - 2001-07-23\n\n? [ New York Yankees,\n    Atlanta Braves ]\n: [ 2001-07-02, 2001-08-12,\n    2001-08-14 ]\n",
		},
		{
			"biome_explicit_key_empty_val_with_next_comment",
			"# Equivalent to {{a: 10}: null, {b: 11}: null}\n? a: 10\n? b: 11\n\n# Equivalent to {{c: 12, {d: 13}: null}: null}\n? c: 12\n  ? d: 13\n",
		},
		{
			"biome_explicit_key_separated_by_trivia",
			"? a: 10\n# this is another trivia\nc: 30\nd:\n  e: 50\n# this is another trivia\n  f: 70\n",
		},
	}

	opts_narrow := ir.Format_Options{line_width = 40, indent_width = 2, indent_style = .Tab}
	for tc in cases {
		out1 := _assert_yaml_roundtrip(t, tc.src, ir.DEFAULT_FORMAT_OPTIONS, tc.name)
		delete(out1, context.allocator)
		out2 := _assert_yaml_roundtrip(t, tc.src, opts_narrow, tc.name)
		testing.expect(t, !strings.contains_rune(out2, '\t'), "YAML must never emit tab indentation")
		delete(out2, context.allocator)
	}
}

@(test)
test_redteam_yaml_bom_crlf_quoted_keywords_and_block_scalars :: proc(t: ^testing.T) {
	cases := [?]struct {
		name: string,
		src:  string,
	}{
		{"bom_and_comment", "\xEF\xBB\xBF# BOM header\na: 1\nb: 2\n"},
		{"crlf_block_scalar_and_keep", "a: |\r\n  line1\r\n  line2\r\nb: |+\r\n  kept\r\n\r\n"},
		{"crlf_ignore_directive", "# mimir-fmt-ignore\r\na:   [  1,   2  ]\r\nb:   [  3,   4  ]\r\n"},
		{"quoted_yaml11_and_12_scalars", "a: \"true\"\nb: \"null\"\nc: \"123\"\nd: \"0x10\"\ne: \"on\"\nf: \"yes\"\ng: 'no'\nh: 'off'\n"},
		{"seq_block_scalars_explicit_indent", "- |2\n    leading\n  normal\n- >2-\n    folded\n  line\n"},
	}

	opts := ir.Format_Options{line_width = 40, indent_width = 4, indent_style = .Tab, quotes = .Single}
	for tc in cases {
		out := _assert_yaml_roundtrip(t, tc.src, opts, tc.name)
		testing.expectf(t, !strings.contains(out, "\r"), "[%s] must not contain CR", tc.name)
		testing.expectf(t, !strings.contains_rune(out, '\t'), "[%s] must not contain tab", tc.name)
		delete(out, context.allocator)
	}
}
