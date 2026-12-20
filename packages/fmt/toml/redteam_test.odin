#+vet explicit-allocators
package fmt_toml

import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:source"
import sp "mimir:span"
import ir "mimir_fmt:ir"
import toml "../../toml"

@(private = "file")
_rt_toml_values_equal :: proc(a, b: ^toml.Value) -> bool {
	if a.kind != b.kind {
		return false
	}
	switch a.kind {
	case .String:
		return a.str_val == b.str_val
	case .Integer:
		return a.int_val == b.int_val
	case .Float:
		return a.float_val == b.float_val
	case .Bool:
		return a.bool_val == b.bool_val
	case .Offset_Date_Time, .Local_Date_Time, .Local_Date, .Local_Time:
		return a.dt_val == b.dt_val
	case .Array:
		if len(a.array) != len(b.array) {
			return false
		}
		for i in 0 ..< len(a.array) {
			if !_rt_toml_values_equal(&a.array[i], &b.array[i]) {
				return false
			}
		}
		return true
	case .Table:
		return _rt_toml_tables_equal(a.table, b.table)
	}
	return false
}

@(private = "file")
_rt_toml_tables_equal :: proc(a, b: ^toml.Table) -> bool {
	if a == nil || b == nil {
		return a == b
	}
	if len(a.entries) != len(b.entries) {
		return false
	}
	for i in 0 ..< len(a.entries) {
		if a.entries[i].key != b.entries[i].key {
			return false
		}
		if !_rt_toml_values_equal(&a.entries[i].value, &b.entries[i].value) {
			return false
		}
	}
	return true
}

@(private = "file")
_rt_verify_toml :: proc(t: ^testing.T, src: string, opts: ir.Format_Options, label: string) -> string {
	out_a: arena.Arena
	err := arena.init(&out_a, arena.Arena_Options{mode = .Growing_VM, reserve_size = 2 * 1024 * 1024})
	testing.expect(t, err == nil, "arena init")
	defer arena.destroy(&out_a)

	r1 := format_toml(src, opts, &out_a, nil, sp.SOURCE_ID_FIRST, context.allocator)
	testing.expectf(t, r1.ok, "[%s] format_toml failed (skipped=%v)", label, r1.skipped_syntax_error)
	testing.expect_value(t, r1.comments_out, r1.comments_in)

	// Strict idempotency.
	r2 := format_toml(r1.output, opts, &out_a, nil, sp.SOURCE_ID_FIRST, context.allocator)
	testing.expectf(t, r2.ok, "[%s] second pass failed", label)
	testing.expect_value(t, r2.output, r1.output)
	testing.expectf(t, !r2.changed, "[%s] second pass must be unchanged", label)

	// Semantic AST round-trip.
	p_a: arena.Arena
	_ = arena.init(&p_a, arena.Arena_Options{mode = .Growing_VM, reserve_size = 2 * 1024 * 1024})
	defer arena.destroy(&p_a)

	sf1, _ := source.from_string(sp.SOURCE_ID_FIRST, label, src, {})
	sf2, _ := source.from_string(sp.SOURCE_ID_FIRST, label, r1.output, {})
	p1 := toml.parse(&p_a, &sf1, nil, toml.Parse_Options{retain_comments = true})
	p2 := toml.parse(&p_a, &sf2, nil, toml.Parse_Options{retain_comments = true})
	testing.expectf(t, !p1.has_errors && !p2.has_errors, "[%s] reparse failed:\n%s", label, r1.output)
	if !p1.has_errors && !p2.has_errors {
		testing.expectf(t, _rt_toml_tables_equal(p1.doc.root, p2.doc.root), "[%s] semantic AST mismatch", label)
		testing.expect_value(t, len(p2.doc.comments), len(p1.doc.comments))
	}

	cloned, _ := strings.clone(r1.output, context.allocator)
	return cloned
}

@(test)
test_redteam_toml_v1_spec_edge_cases :: proc(t: ^testing.T) {
	cases := [?]struct {
		name: string,
		src:  string,
	}{
		{
			"dotted_keys_implicit_super_tables",
			"a . b . c = 1\na.b.d = 2\n\n[a . e]\nf = 3\n",
		},
		{
			"subtable_before_parent_table",
			"[a.b]\nx = 1\n\n[a]\ny = 2\n",
		},
		{
			"dotted_inside_table_then_subtable",
			"[a]\nb.c = 1\n\n[a.b.d]\ne = 2\n",
		},
		{
			"aot_interleaved_with_subtables",
			"[[products]]\nname = \"Hammer\"\n\n[products.meta]\nweight = 10\n\n[[products]]\n\n[[products]]\nname = \"Nail\"\n\n[products.meta]\nweight = 1\n",
		},
		{
			"inline_table_dotted_and_nested_arrays",
			"t = { a . b = 1, a.c = [1, 2, [3, 4]], \"x.y\" = { \"\" = true }, empty = {} }\n",
		},
		{
			"multiline_basic_and_literal_with_backslash",
			"basic = \"\"\"\nThe quick brown \\\n  fox jumps over \\\n    the lazy dog.\"\"\"\nlit = '''\nfirst\nsecond\n'''\n",
		},
		{
			"quoted_keys_special_chars",
			"\"a.b\" = 1\n\"\" = 2\n'c d'.\"e.f\" = 3\n\n[\"tbl.1\" . \"\"]\nk = 4\n",
		},
		{
			"ignore_on_last_section",
			"top = 1\n\n# mimir-fmt-ignore\n[last]\nx   =   1\ny   =   [1,  2] # keep\n",
		},
		{
			"ignore_empty_section",
			"# mimir-fmt-ignore\n[empty] # keep header\n\n[next]\na=1\n",
		},
		{
			"comment_only_toml",
			"# first comment\n\n# second comment   \n",
		},
		{
			"bom_with_comments_and_keys",
			"\xEF\xBB\xBF# BOM header\na = 1\nb.c = 2\n",
		},
		{
			"crlf_multiline_strings_and_ignore",
			"s1 = \"\"\"\r\nhello\r\nworld\"\"\"\r\ns2 = '''\r\nraw\r\nlines'''\r\n\r\n# mimir-fmt-ignore\r\n[last]\r\nx   =   1\r\ny   =   2\r\n",
		},
		{
			"inline_table_with_commented_array",
			"t = { a = [\n  # inside array\n  1,\n  2,\n] }\n",
		},
	}

	for tc in cases {
		out := _rt_verify_toml(t, tc.src, ir.DEFAULT_FORMAT_OPTIONS, tc.name)
		if tc.name == "crlf_multiline_strings_and_ignore" {
			// Ignored structural section (no multiline strings) has CRLF normalized to LF,
			// while multiline strings keep their exact semantic bytes.
			testing.expect(t, strings.contains(out, "[last]\nx   =   1\ny   =   2\n"), "ignored structural CRLF normalized")
		}
		delete(out, context.allocator)
	}
}

@(test)
test_redteam_toml_zero_scratch_alloc_with_out_arena :: proc(t: ^testing.T) {
	out_a: arena.Arena
	err := arena.init(&out_a, arena.Arena_Options{mode = .Growing_VM, reserve_size = 512 * 1024})
	testing.expect(t, err == nil, "arena init")
	defer arena.destroy(&out_a)

	// Passing nil alloc with out_arena != nil must work cleanly without polluting out_arena with scratch.
	res := format_toml("[pkg]\nname='mimir'\narr=[1,2,3]\n", ir.DEFAULT_FORMAT_OPTIONS, &out_a, nil, sp.SOURCE_ID_FIRST, {})
	testing.expect(t, res.ok, "format_toml with nil alloc + out_arena must succeed")
	testing.expect_value(t, res.output, "[pkg]\nname = 'mimir'\narr = [1, 2, 3]\n")
}
