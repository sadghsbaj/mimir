#+vet explicit-allocators
package fmt_toml

import "core:math"
import "core:os"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import sp "mimir:span"
import ir "mimir_fmt:ir"
import toml "../../toml"

// =============================================================================
// Test Helpers: Arena, Semantic Deep-Equal & Full Round-Trip + Idempotency Check
// =============================================================================

@(private = "file")
_make_test_arena :: proc(t: ^testing.T) -> arena.Arena {
	a: arena.Arena
	err := arena.init(&a, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 512 * 1024,
		commit_size  = 64 * 1024,
	})
	testing.expect(t, err == nil, "arena.init should succeed")
	return a
}

@(private = "file")
_expect_tables_semantically_equal :: proc(t: ^testing.T, a, b: ^toml.Table, path: string) {
	if a == nil || b == nil {
		testing.expect(t, a == b, path)
		return
	}
	testing.expect_value(t, len(a.entries), len(b.entries))
	if len(a.entries) != len(b.entries) {
		return
	}
	for &ae in a.entries {
		be, found := toml.table_get(b, ae.key)
		testing.expect(t, found, ae.key)
		if !found {
			continue
		}
		_expect_values_semantically_equal(t, &ae.value, &be.value, ae.key)
	}
}

@(private = "file")
_expect_values_semantically_equal :: proc(t: ^testing.T, a, b: ^toml.Value, key: string) {
	testing.expect_value(t, a.kind, b.kind)
	if a.kind != b.kind {
		return
	}
	switch a.kind {
	case .String:
		testing.expect_value(t, a.str_val, b.str_val)
	case .Integer:
		testing.expect_value(t, a.int_val, b.int_val)
	case .Float:
		if math.is_nan(a.float_val) {
			testing.expect(t, math.is_nan(b.float_val), key)
		} else {
			testing.expect_value(t, a.float_val, b.float_val)
		}
	case .Bool:
		testing.expect_value(t, a.bool_val, b.bool_val)
	case .Offset_Date_Time, .Local_Date_Time, .Local_Date, .Local_Time:
		testing.expect_value(t, a.dt_val, b.dt_val)
	case .Array:
		testing.expect_value(t, a.is_array_of_tables, b.is_array_of_tables)
		testing.expect_value(t, len(a.array), len(b.array))
		if len(a.array) == len(b.array) {
			for i in 0 ..< len(a.array) {
				_expect_values_semantically_equal(t, &a.array[i], &b.array[i], key)
			}
		}
	case .Table:
		_expect_tables_semantically_equal(t, a.table, b.table, key)
	}
}

// Verifies: (1) format succeeds with comments_in == comments_out,
// (2) idempotency fmt(fmt(x)) == fmt(x),
// (3) semantic round-trip: re-parsing formatted output yields 0 errors and identical AST values.
@(private = "file")
_verify_format_roundtrip :: proc(
	t: ^testing.T,
	src: string,
	opts: ir.Format_Options,
	out_a: ^arena.Arena,
) -> ir.Format_Result {
	bag: diag.Diag_Bag
	bag_err := diag.bag_init(&bag, {}, context.allocator)
	testing.expect(t, bag_err == .None, "bag_init")
	defer diag.bag_destroy(&bag)

	res1 := format_toml(src, opts, out_a, &bag, sp.SOURCE_ID_FIRST, context.allocator)
	testing.expect(t, res1.ok, "first format pass must succeed")
	testing.expect(t, !res1.skipped_syntax_error, "first pass must not report syntax error")
	testing.expect_value(t, res1.comments_out, res1.comments_in)
	testing.expect_value(t, len(bag.items), 0)

	// Idempotency pass.
	res2 := format_toml(res1.output, opts, out_a, &bag, sp.SOURCE_ID_FIRST, context.allocator)
	testing.expect(t, res2.ok, "second format pass must succeed")
	testing.expect(t, !res2.skipped_syntax_error, "second pass must not report syntax error")
	testing.expect_value(t, res2.output, res1.output)
	testing.expect(t, !res2.changed, "second pass must report changed=false")
	testing.expect_value(t, res2.comments_in, res1.comments_in)
	testing.expect_value(t, res2.comments_out, res1.comments_out)
	testing.expect_value(t, len(bag.items), 0)

	// Semantic round-trip: parse both original and formatted output via packages/toml.
	parse_a := _make_test_arena(t)
	defer arena.destroy(&parse_a)

	orig_res := toml.parse_string(&parse_a, src, nil, toml.Parse_Options{retain_comments = true})
	fmt_res := toml.parse_string(&parse_a, res1.output, nil, toml.Parse_Options{retain_comments = true})
	testing.expect(t, !orig_res.has_errors, "original TOML must parse cleanly")
	testing.expect(t, !fmt_res.has_errors, "formatted TOML must parse cleanly with 0 errors")
	if !orig_res.has_errors && !fmt_res.has_errors && orig_res.doc != nil && fmt_res.doc != nil {
		testing.expect_value(t, len(fmt_res.doc.comments), len(orig_res.doc.comments))
		_expect_tables_semantically_equal(t, orig_res.doc.root, fmt_res.doc.root, "<root>")
	}

	return res1
}

// =============================================================================
// Tests
// =============================================================================

@(test)
test_templates_mimir_toml :: proc(t: ^testing.T) {
	a := _make_test_arena(t)
	defer arena.destroy(&a)

	raw_bytes, read_err := os.read_entire_file("templates/mimir.toml", context.allocator)
	testing.expect(t, read_err == nil, "should read templates/mimir.toml")
	defer delete(raw_bytes, context.allocator)

	src := string(raw_bytes)
	res := _verify_format_roundtrip(t, src, ir.DEFAULT_FORMAT_OPTIONS, &a)
	testing.expect_value(t, res.output, src)
	testing.expect(t, !res.changed, "templates/mimir.toml should already be canonically formatted")

	// Also verify narrow line width breaks the ignore array cleanly and idempotently.
	narrow := ir.DEFAULT_FORMAT_OPTIONS
	narrow.line_width = 40
	res_narrow := _verify_format_roundtrip(t, src, narrow, &a)
	testing.expect(
		t,
		strings.contains(res_narrow.output, "ignore = [\n  \".git/**\",\n  \"node_modules/**\",\n  \"dist/**\",\n  \"build/**\",\n]\n"),
		"narrow line_width=40 should expand ignore array with trailing comma",
	)
}

@(test)
test_cargo_and_pyproject_realistic_fixtures :: proc(t: ^testing.T) {
	a := _make_test_arena(t)
	defer arena.destroy(&a)

	cargo_src := `# Cargo manifest for workspace crate
[  package  ]
name   =   "mimir-demo"
version="0.1.0"
edition  =  '2021'
authors = ["Alice <a@example.com>",   "Bob <b@example.com>"]
description = """
A multi-line
  indented description
with "quotes" inside."""

[dependencies]
serde = {version="1.0",  features = [ "derive" , "rc" ] }
tokio = { version = "1.37", default-features = false, features = ["rt-multi-thread", "macros"] }
empty_dep = {   }

[  target . 'cfg(unix)' . dependencies  ]
libc = "0.2"
[[  bin  ]]
name = "demo-cli"
path = "src/main.rs"
[[bin]]
name = "demo-worker"
path = "src/worker.rs"

[profile.release]
lto = true
codegen-units = 1
`

	expected_cargo := `# Cargo manifest for workspace crate
[package]
name = "mimir-demo"
version = "0.1.0"
edition = '2021'
authors = ["Alice <a@example.com>", "Bob <b@example.com>"]
description = """
A multi-line
  indented description
with "quotes" inside."""

[dependencies]
serde = { version = "1.0", features = ["derive", "rc"] }
tokio = { version = "1.37", default-features = false, features = ["rt-multi-thread", "macros"] }
empty_dep = {}

[target.'cfg(unix)'.dependencies]
libc = "0.2"

[[bin]]
name = "demo-cli"
path = "src/main.rs"

[[bin]]
name = "demo-worker"
path = "src/worker.rs"

[profile.release]
lto = true
codegen-units = 1
`

	res_cargo := _verify_format_roundtrip(t, cargo_src, ir.DEFAULT_FORMAT_OPTIONS, &a)
	testing.expect_value(t, res_cargo.output, expected_cargo)
	testing.expect(t, res_cargo.changed, "messy Cargo.toml should be changed")

	pyproject_src := `[build-system]
requires = ["hatchling>=1.21", "hatch-vcs"]
build-backend = "hatchling.build"
[project]
name = "demo-py"
version = "2.3.4"
keywords = ["compiler", "formatter", "toml", "linter", "static-analysis", "ast", "developer-tools", "tooling"]
[project.urls]
Homepage = "https://example.com"
"Bug Tracker" = "https://example.com/issues"

[tool.ruff.lint]
select = ["E", "F", "I"]
ignore = []
`

	res_py := _verify_format_roundtrip(t, pyproject_src, ir.DEFAULT_FORMAT_OPTIONS, &a)
	testing.expect(
		t,
		strings.contains(res_py.output, "keywords = [\n  \"compiler\",\n  \"formatter\","),
		"long keywords array > 100 chars should wrap multi-line",
	)
	testing.expect(t, strings.contains(res_py.output, "\"Bug Tracker\" = \"https://example.com/issues\""), "quoted key preserved")
	testing.expect(t, strings.contains(res_py.output, "\n\n[project]\n"), "blank line between sections")
	testing.expect(t, strings.contains(res_py.output, "\n\n[project.urls]\n"), "blank line before sub-table")
}

@(test)
test_source_order_and_table_structures :: proc(t: ^testing.T) {
	a := _make_test_arena(t)
	defer arena.destroy(&a)

	// Out-of-order sub-table before super-table, interleaved [[aot]], interleaved dotted keys,
	// dotted keys inside inline tables, and sub-tables inside [[aot]].
	src := `root_key = 1
a . b . c = 10
mid = 20
a . b . d = 30
inline_dotted = { p . q = 1, r = 2, p . s = 3 }

[outer.sub]
x = 1

[outer]
y = 2

[[fruits]]
name = "apple"

[fruits.physical]
color = "red"

[[fruits.varieties]]
name = "red delicious"

[unrelated]
flag = true

[[fruits]]
name = "banana"

[dotted_parent]
b . c = 1

[dotted_parent.b.d]
e = 2
`

	expected := `root_key = 1
a.b.c = 10
mid = 20
a.b.d = 30
inline_dotted = { p.q = 1, r = 2, p.s = 3 }

[outer.sub]
x = 1

[outer]
y = 2

[[fruits]]
name = "apple"

[fruits.physical]
color = "red"

[[fruits.varieties]]
name = "red delicious"

[unrelated]
flag = true

[[fruits]]
name = "banana"

[dotted_parent]
b.c = 1

[dotted_parent.b.d]
e = 2
`

	res := _verify_format_roundtrip(t, src, ir.DEFAULT_FORMAT_OPTIONS, &a)
	testing.expect_value(t, res.output, expected)
}

@(test)
test_scalar_literal_fidelity :: proc(t: ^testing.T) {
	a := _make_test_arena(t)
	defer arena.destroy(&a)

	src := `basic = "hello\n\t\"world\""
literal = 'C:\Users\nodejs\templates'
ml_basic = """
line 1
  line 2 \
  joined"""
ml_literal = '''
The first newline is
trimmed in raw strings.
   All other whitespace
   is preserved.
'''

dec_int = 1_000_000
pos_int = +99
neg_int = -17
hex_int = 0xdead_beef
oct_int = 0o755
bin_int = 0b1101_0110

flt_std = 3.1415
flt_exp = 5e+22
flt_sep = 1_000.5
flt_inf = inf
flt_pinf = +inf
flt_ninf = -inf
flt_nan = nan
flt_pnan = +nan
flt_nnan = -nan

bool_t = true
bool_f = false

odt1 = 1979-05-27T07:32:00Z
odt2 = 1979-05-27T00:32:00-07:00
odt3 = 1979-05-27 07:32:00.999999Z
ldt = 1979-05-27T07:32:00
ld = 1979-05-27
lt = 07:32:00.123456
`

	res := _verify_format_roundtrip(t, src, ir.DEFAULT_FORMAT_OPTIONS, &a)
	// Every scalar literal must be preserved byte-for-byte.
	testing.expect_value(t, res.output, src)
	testing.expect(t, !res.changed, "already formatted scalar literals should not change")
}

@(test)
test_comments_preservation_and_placement :: proc(t: ^testing.T) {
	a := _make_test_arena(t)
	defer arena.destroy(&a)

	src := `# File header comment
# Second header line

root = 1   # trailing on root entry



after_multi_blank = 2

# Trailing note for root section

# Attached doc comment for section A
# Line 2 of doc comment
[a]   # trailing on header
k1 = 10
k2 = [ # comment right after open bracket
  # leading before first elem
  "one",   # trailing on first elem

  # leading before second elem
  "two" # comment before comma on second elem
  ,
  "three", # trailing on last elem
  # trailing inside array before close
] # trailing after array close

empty_with_comment = [
  # intentionally empty
]

# Detached comment before B
[b]
x = """
hello
""" # trailing after multiline string

# EOF comment 1

# EOF comment 2
`

	expected := `# File header comment
# Second header line

root = 1 # trailing on root entry

after_multi_blank = 2

# Trailing note for root section

# Attached doc comment for section A
# Line 2 of doc comment
[a] # trailing on header
k1 = 10
k2 = [ # comment right after open bracket
  # leading before first elem
  "one", # trailing on first elem

  # leading before second elem
  "two", # comment before comma on second elem
  "three", # trailing on last elem
  # trailing inside array before close
] # trailing after array close

empty_with_comment = [
  # intentionally empty
]

# Detached comment before B
[b]
x = """
hello
""" # trailing after multiline string

# EOF comment 1

# EOF comment 2
`

	res := _verify_format_roundtrip(t, src, ir.DEFAULT_FORMAT_OPTIONS, &a)
	testing.expect_value(t, res.output, expected)
	testing.expect_value(t, res.comments_in, u32(20))
	testing.expect_value(t, res.comments_out, u32(20))
}

@(test)
test_ignore_directives :: proc(t: ^testing.T) {
	a := _make_test_arena(t)
	defer arena.destroy(&a)

	src := `# mimir-fmt-ignore
aligned_entry   =   [1,   2,   3]   # keep spacing

normal_entry   =   [1,   2,   3]

# mimir-fmt-ignore
# blank line below cancels ignore

not_ignored   =   42

# mimir-fmt-ignore
[  custom_table  ]  # table comment
a     = 1
bb    = 2
# comment inside ignored table
ccc   = [  10,   20  ]  # inline comment

# comment attached to next formatted section
[formatted_after]
x   =   1

arr_with_ignored_elem = [
  # mimir-fmt-ignore
  { a   =   1,   b   =   2 },
  { c   =   3,   d   =   4 },
]
`

	expected := `# mimir-fmt-ignore
aligned_entry   =   [1,   2,   3]   # keep spacing

normal_entry = [1, 2, 3]

# mimir-fmt-ignore
# blank line below cancels ignore

not_ignored = 42

# mimir-fmt-ignore
[  custom_table  ]  # table comment
a     = 1
bb    = 2
# comment inside ignored table
ccc   = [  10,   20  ]  # inline comment

# comment attached to next formatted section
[formatted_after]
x = 1

arr_with_ignored_elem = [
  # mimir-fmt-ignore
  { a   =   1,   b   =   2 },
  { c = 3, d = 4 },
]
`

	res := _verify_format_roundtrip(t, src, ir.DEFAULT_FORMAT_OPTIONS, &a)
	testing.expect_value(t, res.output, expected)
	testing.expect_value(t, res.comments_in, u32(10))
	testing.expect_value(t, res.comments_out, u32(10))
}

@(test)
test_options_matrix_idempotency_and_roundtrip :: proc(t: ^testing.T) {
	a := _make_test_arena(t)
	defer arena.destroy(&a)

	fixture := `# Options matrix test
[section]
short_arr = ["a", "b", "c"]
medium_arr = ["alpha", "beta", "gamma", "delta", "epsilon"]
commented_arr = [
  "one", # first
  "two"
]
inline_tbl = { k1 = "val1", k2 = [1, 2, 3], k3 = { nested = true } }
nested_arr = [[1, 2, 3], [4, 5, 6], [7, 8, 9], [10, 11, 12]]

[[items]]
name = "first"
tags = ["tag-one", "tag-two", "tag-three", "tag-four"]
`

	indent_styles := [?]ir.Indent_Style{.Space, .Tab}
	line_widths := [?]u16{40, 100}
	trailing_styles := [?]ir.Trailing_Comma_Style{.All, .None}

	for style in indent_styles {
		for lw in line_widths {
			for tc in trailing_styles {
				opts := ir.Format_Options{
					line_width      = lw,
					indent_width    = 2,
					indent_style    = style,
					trailing_commas = tc,
				}
				res := _verify_format_roundtrip(t, fixture, opts, &a)

				// Inline table must NEVER have trailing commas or newlines between braces.
				testing.expect(
					t,
					strings.contains(res.output, `inline_tbl = { k1 = "val1", k2 = [1, 2, 3], k3 = { nested = true } }`),
					"inline table must remain single-line without trailing comma",
				)

				// Check indent style on multi-line commented_arr.
				if style == .Tab {
					testing.expect(t, strings.contains(res.output, "\n\t\"one\", # first\n"), "tab indent expected")
				} else {
					testing.expect(t, strings.contains(res.output, "\n  \"one\", # first\n"), "space indent expected")
				}

				// Check trailing comma behavior on broken arrays.
				if tc == .All {
					testing.expect(t, strings.contains(res.output, "\"two\",\n]"), "trailing comma expected when .All")
				} else {
					testing.expect(t, strings.contains(res.output, "\"two\"\n]"), "no trailing comma expected when .None")
				}
			}
		}
	}
}

@(test)
test_empty_comment_only_and_bom :: proc(t: ^testing.T) {
	a := _make_test_arena(t)
	defer arena.destroy(&a)

	// Empty input.
	r_empty := _verify_format_roundtrip(t, "", ir.DEFAULT_FORMAT_OPTIONS, &a)
	testing.expect_value(t, r_empty.output, "")
	testing.expect(t, !r_empty.changed, "empty input is unchanged")

	// Whitespace-only input.
	r_ws := _verify_format_roundtrip(t, "   \n\t\n  ", ir.DEFAULT_FORMAT_OPTIONS, &a)
	testing.expect_value(t, r_ws.output, "")
	testing.expect(t, r_ws.changed, "whitespace-only input normalizes to empty")

	// Comment-only input.
	comment_only := "# solo comment\n\n\n# second comment   \n"
	r_c := _verify_format_roundtrip(t, comment_only, ir.DEFAULT_FORMAT_OPTIONS, &a)
	testing.expect_value(t, r_c.output, "# solo comment\n\n# second comment\n")
	testing.expect_value(t, r_c.comments_in, u32(2))
	testing.expect_value(t, r_c.comments_out, u32(2))

	// UTF-8 BOM at start of file.
	bom_src := "\xEF\xBB\xBFtitle   =   \"BOM\"\n[sec]\na = 1\n"
	r_bom := _verify_format_roundtrip(t, bom_src, ir.DEFAULT_FORMAT_OPTIONS, &a)
	testing.expect_value(t, r_bom.output, "title = \"BOM\"\n\n[sec]\na = 1\n")
}

@(test)
test_syntax_errors_skip_and_report_diagnostics :: proc(t: ^testing.T) {
	a := _make_test_arena(t)
	defer arena.destroy(&a)

	bad_inputs := [?]string{
		"a = [1, 2",
		"t = { a = 1, }",
		"t = {\n  a = 1\n}",
		"dup = 1\ndup = 2\n",
		"[sec]\na = 1\n[sec]\nb = 2\n",
		"key = ",
		"bad = \"unterminated",
	}

	for bad in bad_inputs {
		bag: diag.Diag_Bag
		testing.expect(t, diag.bag_init(&bag, {}, context.allocator) == .None, "bag_init")
		defer diag.bag_destroy(&bag)

		res := format_toml(bad, ir.DEFAULT_FORMAT_OPTIONS, &a, &bag, sp.SOURCE_ID_FIRST, context.allocator)
		testing.expect(t, !res.ok, "invalid TOML must return ok=false")
		testing.expect(t, res.skipped_syntax_error, "invalid TOML must set skipped_syntax_error=true")
		testing.expect_value(t, res.output, "")
		testing.expect(t, len(bag.items) > 0, "parser diagnostics must be copied into diags bag")

		// Verify cloned diagnostics (including labels on duplicate/redefined errors) are valid after work_arena destroy.
		for d in bag.items {
			testing.expect(t, len(d.tag) > 0, "diagnostic tag should be intact")
			for lbl in d.labels {
				testing.expect(t, !sp.is_none(lbl.span), "cloned label span should be intact")
			}
		}

		// Also verify nil diags bag works without crashing.
		res_nil := format_toml(bad, ir.DEFAULT_FORMAT_OPTIONS, &a, nil, sp.SOURCE_ID_NONE, context.allocator)
		testing.expect(t, !res_nil.ok, "nil diags must still return ok=false")
		testing.expect(t, res_nil.skipped_syntax_error, "nil diags must still set skipped_syntax_error=true")
	}
}

@(test)
test_heap_allocator_output_zero_leaks :: proc(t: ^testing.T) {
	src := `[workspace]
include   =   ["src/**",  "lib/**"]
# comment
[check]
strict = true
`
	res := format_toml(src, ir.DEFAULT_FORMAT_OPTIONS, nil, nil, sp.SOURCE_ID_NONE, context.allocator)
	defer delete(res.output, context.allocator)

	testing.expect(t, res.ok, "heap-allocated output should succeed")
	testing.expect(t, res.changed, "input should be formatted")
	testing.expect_value(t, res.comments_in, u32(1))
	testing.expect_value(t, res.comments_out, u32(1))
	testing.expect_value(
		t,
		res.output,
		"[workspace]\ninclude = [\"src/**\", \"lib/**\"]\n\n# comment\n[check]\nstrict = true\n",
	)
}

@(test)
test_edge_cases_quoted_keys_crlf_empty_tables :: proc(t: ^testing.T) {
	a := _make_test_arena(t)
	defer arena.destroy(&a)

	// Quoted keys with dots, commas, escapes, empty quoted keys, empty tables, and ignored [[aot]].
	src := `"" = "empty-basic"
"a.b" . 'c d' = 1
"escaped \"quote\" \\" . sub = 2
tricky_inline = { "a,b" . 'c=d' = 1, "e}f" . g = 2, '' = "empty-lit" }
inline_with_commented_arr = { a = [
  # inside inline array
  1,
], b = 2 }

[  "x.y" . 'z w'  ]

[[empty_aot]]

# mimir-fmt-ignore
[[  ignored_aot  ]]
x   =   10
y   =   20

[[ignored_aot]]
x   =   30
`

	expected := `"" = "empty-basic"
"a.b".'c d' = 1
"escaped \"quote\" \\".sub = 2
tricky_inline = { "a,b".'c=d' = 1, "e}f".g = 2, '' = "empty-lit" }
inline_with_commented_arr = { a = [
  # inside inline array
  1,
], b = 2 }

["x.y".'z w']

[[empty_aot]]

# mimir-fmt-ignore
[[  ignored_aot  ]]
x   =   10
y   =   20

[[ignored_aot]]
x = 30
`

	res := _verify_format_roundtrip(t, src, ir.DEFAULT_FORMAT_OPTIONS, &a)
	testing.expect_value(t, res.output, expected)
	testing.expect_value(t, res.comments_in, u32(2))
	testing.expect_value(t, res.comments_out, u32(2))

	// CRLF line endings normalize cleanly to LF and round-trip idempotently.
	crlf_src := "[a]\r\nk = 1 # c1\r\n\r\n[b]\r\narr = [1, 2]\r\n"
	res_crlf := _verify_format_roundtrip(t, crlf_src, ir.DEFAULT_FORMAT_OPTIONS, &a)
	testing.expect_value(t, res_crlf.output, "[a]\nk = 1 # c1\n\n[b]\narr = [1, 2]\n")
}
