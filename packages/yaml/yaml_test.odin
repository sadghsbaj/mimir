package mimir_yaml

import "base:runtime"
import "core:math"
import "core:mem"
import "core:strings"
import "core:testing"
import "core:time"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import mimir_md "../../packages/md"

@(private = "file")
make_test_arena :: proc(t: ^testing.T) -> arena.Arena {
	a: arena.Arena
	err := arena.init(&a, {
		mode         = .Static_VM,
		reserve_size = 4 * mem.Megabyte,
		commit_size  = 256 * mem.Kilobyte,
	})
	testing.expect(t, err == nil, "arena init failed")
	return a
}

@(private = "file")
make_test_bag :: proc(t: ^testing.T) -> diag.Diag_Bag {
	bag: diag.Diag_Bag
	err := diag.bag_init(&bag, {}, context.allocator)
	testing.expect_value(t, err, mem.Allocator_Error.None)
	return bag
}

@(test)
test_yaml_norway_and_core_schema :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)

	src := `
country: NO
yes_str: yes
no_str: no
on_str: on
off_str: off
y_str: y
n_str: n
b_true: true
b_True: True
b_TRUE: TRUE
b_false: false
b_False: False
b_FALSE: FALSE
n_null: null
n_Null: Null
n_NULL: NULL
n_tilde: ~
n_empty:
i_dec: -42
i_pos: +12345
i_oct: 0o755
i_hex: 0xDEADbeef
f_std: 3.14159
f_exp: -1.5e+4
f_nz: -0.0
f_inf: .inf
f_ninf: -.Inf
f_nan: .NaN
`
	bag := make_test_bag(t)
	defer diag.bag_destroy(&bag)

	res := parse_string(&a, src, &bag)
	testing.expect(t, !res.has_errors, "expected clean parse")
	testing.expect(t, res.doc != nil && res.doc.has_root, "expected document root")

	m, mok := value_map(&res.doc.root)
	testing.expect(t, mok, "root must be mapping")

	// Norway problem: YAML 1.1 booleans MUST stay .String under YAML 1.2.2 Core Schema!
	norway_cases := [?][2]string{
		{"country", "NO"},
		{"yes_str", "yes"},
		{"no_str", "no"},
		{"on_str", "on"},
		{"off_str", "off"},
		{"y_str", "y"},
		{"n_str", "n"},
	}
	for c in norway_cases {
		v, ok := map_get_string(m, c[0])
		testing.expect(t, ok, "expected Norway key to remain .String")
		testing.expect_value(t, v, c[1])
	}

	// Booleans
	for k in ([?]string{"b_true", "b_True", "b_TRUE"}) {
		bv, ok := map_get_bool(m, k)
		testing.expect(t, ok, "expected true bool")
		testing.expect_value(t, bv, true)
	}
	for k in ([?]string{"b_false", "b_False", "b_FALSE"}) {
		bv, ok := map_get_bool(m, k)
		testing.expect(t, ok, "expected false bool")
		testing.expect_value(t, bv, false)
	}

	// Nulls
	for k in ([?]string{"n_null", "n_Null", "n_NULL", "n_tilde", "n_empty"}) {
		e, ok := map_get(m, k)
		testing.expect(t, ok, "expected null entry")
		testing.expect(t, value_is_null(&e.value), "expected .Null")
	}

	// Integers
	iv, iok := map_get_int(m, "i_dec")
	testing.expect(t, iok)
	testing.expect_value(t, iv, i64(-42))

	iv, iok = map_get_int(m, "i_pos")
	testing.expect(t, iok)
	testing.expect_value(t, iv, i64(12345))

	iv, iok = map_get_int(m, "i_oct")
	testing.expect(t, iok)
	testing.expect_value(t, iv, i64(0o755))

	iv, iok = map_get_int(m, "i_hex")
	testing.expect(t, iok)
	testing.expect_value(t, iv, i64(0xDEADbeef))

	// Floats
	fv, fok := map_get_float(m, "f_std")
	testing.expect(t, fok)
	testing.expect(t, math.abs(fv - 3.14159) < 1e-9)

	fv, fok = map_get_float(m, "f_exp")
	testing.expect(t, fok)
	testing.expect(t, math.abs(fv - (-15000.0)) < 1e-6)

	nz_e, nz_ok := map_get(m, "f_nz")
	testing.expect(t, nz_ok)
	testing.expect(t, .Negative_Zero in nz_e.value.flags, "expected -0.0 flag")

	fv, fok = map_get_float(m, "f_inf")
	testing.expect(t, fok && math.is_inf(fv, 1))

	fv, fok = map_get_float(m, "f_ninf")
	testing.expect(t, fok && math.is_inf(fv, -1))

	fv, fok = map_get_float(m, "f_nan")
	testing.expect(t, fok && math.is_nan(fv))
}

@(test)
test_yaml_all_scalar_styles_and_chomping :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)

	src := `
plain_multi:
  first line
  second line

  third para
single: 'it''s
  folded

  next'
double: "a\0\a\b\t\n\v\f\r\e \"\/\\\N\_\L\P\x41\u0042\U00000043\
  joined"
lit_clip: |
  line 1
  line 2

lit_strip: |-
  line 1
  line 2

lit_keep: |+
  line 1
  line 2


lit_indent_first: |2-
    two spaces kept
  at indent 2
lit_chomp_first: |+2
    kept
folded_clip: >
  hello
  world

  new para
    indented
    block
  end
folded_strip: >-
  a
  b

`
	bag := make_test_bag(t)
	defer diag.bag_destroy(&bag)

	res := parse_string(&a, src, &bag)
	testing.expect(t, !res.has_errors, "expected all scalar styles to parse cleanly")
	m, _ := value_map(&res.doc.root)

	v, _ := map_get_string(m, "plain_multi")
	testing.expect_value(t, v, "first line second line\nthird para")

	v, _ = map_get_string(m, "single")
	testing.expect_value(t, v, "it's folded\nnext")

	v, _ = map_get_string(m, "double")
	expected_dq := "a\x00\x07\b\t\n\v\f\r\x1b \"/\\\u0085\u00a0\u2028\u2029ABCjoined"
	testing.expect_value(t, v, expected_dq)

	v, _ = map_get_string(m, "lit_clip")
	testing.expect_value(t, v, "line 1\nline 2\n")

	v, _ = map_get_string(m, "lit_strip")
	testing.expect_value(t, v, "line 1\nline 2")

	v, _ = map_get_string(m, "lit_keep")
	testing.expect_value(t, v, "line 1\nline 2\n\n\n")

	v, _ = map_get_string(m, "lit_indent_first")
	testing.expect_value(t, v, "  two spaces kept\nat indent 2")

	v, _ = map_get_string(m, "lit_chomp_first")
	testing.expect_value(t, v, "  kept\n")

	v, _ = map_get_string(m, "folded_clip")
	testing.expect_value(t, v, "hello world\nnew para\n  indented\n  block\nend\n")

	v, _ = map_get_string(m, "folded_strip")
	testing.expect_value(t, v, "a b")

	// Reject lone surrogate in double-quoted escape.
	bag2 := make_test_bag(t)
	defer diag.bag_destroy(&bag2)
	bad_surr := parse_string(&a, `"\uD800"`, &bag2)
	testing.expect(t, bad_surr.has_errors, "lone surrogate must fail")
	testing.expect(t, len(bag2.items) > 0 && bag2.items[0].code == DIAG_M_YAML_LONE_SURROGATE)

	// Reject §8.1.1.1 over-indented leading empty line in block scalar.
	bag3 := make_test_bag(t)
	defer diag.bag_destroy(&bag3)
	bad_indent := parse_string(&a, "a: |\n    \n  text\n", &bag3)
	testing.expect(t, bad_indent.has_errors, "over-indented leading empty line must fail")
	testing.expect(t, len(bag3.items) > 0 && bag3.items[0].code == DIAG_M_YAML_INVALID_BLOCK_INDENT)
}

@(test)
test_yaml_complex_keys_multidoc_directives_tags :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)

	src := `
%YAML 1.2
%TAG !e! tag:example.com,2000:app/
---
? [a, b]
: !e!item 42
str_num: !!str 123
non_spec: ! true
verbatim: !<tag:yaml.org,2002:int> "99"
...
---
second: ok
`
	bag := make_test_bag(t)
	defer diag.bag_destroy(&bag)

	res := parse_string(&a, src, &bag)
	testing.expect(t, !res.has_errors, "expected multi-doc stream with directives & tags to parse cleanly")
	testing.expect_value(t, len(res.stream.documents), 2)

	doc0 := &res.stream.documents[0]
	testing.expect(t, doc0.has_yaml_directive)
	testing.expect_value(t, doc0.version_major, u8(1))
	testing.expect_value(t, doc0.version_minor, u8(2))
	testing.expect(t, doc0.has_explicit_start && doc0.has_explicit_end)

	m0, _ := value_map(&doc0.root)
	testing.expect_value(t, len(m0.entries), 4)

	// Complex sequence key `[a, b]`
	kseq, ksok := value_seq(&m0.entries[0].key)
	testing.expect(t, ksok && len(kseq) == 2)
	tag0, tok0 := value_tag(&m0.entries[0].value)
	testing.expect(t, tok0)
	testing.expect_value(t, tag0, "tag:example.com,2000:app/item")

	// !!str 123 -> .String("123")
	sv, sok := map_get_string(m0, "str_num")
	testing.expect(t, sok)
	testing.expect_value(t, sv, "123")

	// ! true -> .String("true")
	nv, nok := map_get_string(m0, "non_spec")
	testing.expect(t, nok)
	testing.expect_value(t, nv, "true")

	// !<tag:yaml.org,2002:int> "99" -> .Int(99)
	iv, iok := map_get_int(m0, "verbatim")
	testing.expect(t, iok)
	testing.expect_value(t, iv, i64(99))

	// parse_document rejects multi-doc streams!
	bag2 := make_test_bag(t)
	defer diag.bag_destroy(&bag2)
	single_res := parse_document(&a, "---\na: 1\n---\nb: 2\n", &bag2)
	testing.expect(t, single_res.has_errors, "parse_document must reject multiple documents")
	testing.expect(t, len(bag2.items) > 0 && single_res.has_errors)
	found_multi := false
	for d in bag2.items {
		if d.code == DIAG_M_YAML_MULTIPLE_DOCUMENTS {
			found_multi = true
		}
	}
	testing.expect(t, found_multi, "expected DIAG_M_YAML_MULTIPLE_DOCUMENTS")
}

@(test)
test_yaml_anchors_aliases_cycles_and_billion_laughs :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)

	// 1. Valid alias graph + transparent query dereferencing + anchor redefinition.
	valid_src := `
defaults: &def
  host: localhost
  port: 5432
service:
  db: *def
redef1: &x first
use1: *x
redef2: &x second
use2: *x
`
	res := parse_string(&a, valid_src)
	testing.expect(t, !res.has_errors)
	m, _ := value_map(&res.doc.root)

	host_val, hok := map_get_path(m, "service", "db", "host")
	testing.expect(t, hok)
	hs, hsok := value_string(host_val)
	testing.expect(t, hsok)
	testing.expect_value(t, hs, "localhost")

	u1, u1ok := map_get_string(m, "use1")
	u2, u2ok := map_get_string(m, "use2")
	testing.expect(t, u1ok && u2ok)
	testing.expect_value(t, u1, "first")
	testing.expect_value(t, u2, "second")

	// 2. Self-cyclic alias `&a [*a]` MUST emit DIAG_M_YAML_CYCLIC_ALIAS and mark is_cycle == true!
	bag_cyc := make_test_bag(t)
	defer diag.bag_destroy(&bag_cyc)

	cyc_res := parse_string(&a, "&a [*a]\n", &bag_cyc)
	testing.expect(t, cyc_res.has_errors, "cyclic alias must error by default")
	found_cyc := false
	for d in bag_cyc.items {
		if d.code == DIAG_M_YAML_CYCLIC_ALIAS {
			found_cyc = true
		}
	}
	testing.expect(t, found_cyc, "expected DIAG_M_YAML_CYCLIC_ALIAS")
	seq, sok := value_seq(&cyc_res.doc.root)
	testing.expect(t, sok && len(seq) == 1)
	testing.expect_value(t, seq[0].kind, Value_Kind.Alias)
	testing.expect(t, seq[0].payload.alias_ptr != nil && seq[0].payload.alias_ptr.is_cycle, "expected is_cycle == true")
	_, rok := resolve_alias(&seq[0])
	testing.expect(t, !rok, "resolve_alias must stop cleanly on cyclic alias")

	// Allow cyclic aliases option: no error, still marks is_cycle == true.
	cyc_ok := parse_string(&a, "&a [*a]\n", nil, Parse_Options{allow_cyclic_aliases = true})
	testing.expect(t, !cyc_ok.has_errors)

	// 3. Billion-laughs DAG DoS: 9^9 = 387M logical nodes!
	// Must parse instantaneously with O(source) arena memory and emit DIAG_M_YAML_ALIAS_EXPANSION_LIMIT!
	bl_src := `
a: &a ["lol","lol","lol","lol","lol","lol","lol","lol","lol"]
b: &b [*a,*a,*a,*a,*a,*a,*a,*a,*a]
c: &c [*b,*b,*b,*b,*b,*b,*b,*b,*b]
d: &d [*c,*c,*c,*c,*c,*c,*c,*c,*c]
e: &e [*d,*d,*d,*d,*d,*d,*d,*d,*d]
f: &f [*e,*e,*e,*e,*e,*e,*e,*e,*e]
g: &g [*f,*f,*f,*f,*f,*f,*f,*f,*f]
h: &h [*g,*g,*g,*g,*g,*g,*g,*g,*g]
i: &i [*h,*h,*h,*h,*h,*h,*h,*h,*h]
`
	bl_arena := make_test_arena(t)
	defer arena.destroy(&bl_arena)
	bag_bl := make_test_bag(t)
	defer diag.bag_destroy(&bag_bl)

	bl_res := parse_string(&bl_arena, bl_src, &bag_bl)
	testing.expect(t, bl_res.has_errors, "billion-laughs must trigger expansion limit diagnostic")
	found_bl := false
	for d in bag_bl.items {
		if d.code == DIAG_M_YAML_ALIAS_EXPANSION_LIMIT {
			found_bl = true
		}
	}
	testing.expect(t, found_bl, "expected DIAG_M_YAML_ALIAS_EXPANSION_LIMIT")
	used := arena.total_used(&bl_arena)
	testing.expect(t, used < 64 * 1024, "billion-laughs must stay O(source) memory (< 64 KiB)")
}

@(test)
test_yaml_large_map_index_duplicates_and_comments :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)

	sb := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, "# header comment\n")
	for i in 0 ..< 32 {
		strings.write_string(&sb, "key_")
		strings.write_byte(&sb, u8('a' + (i / 10)))
		strings.write_byte(&sb, u8('0' + (i % 10)))
		strings.write_string(&sb, ": ")
		strings.write_int(&sb, i)
		if i == 0 {
			strings.write_string(&sb, " # inline comment")
		}
		strings.write_byte(&sb, '\n')
	}
	strings.write_string(&sb, "key_a0: 999\n") // duplicate key!
	src := strings.to_string(sb)

	bag := make_test_bag(t)
	defer diag.bag_destroy(&bag)

	res := parse_string(&a, src, &bag, Parse_Options{
		retain_comments       = true,
		reject_duplicate_keys = true,
	})
	testing.expect(t, res.has_errors, "duplicate key must error when reject_duplicate_keys=true")
	found_dup := false
	for d in bag.items {
		if d.code == DIAG_M_YAML_DUPLICATE_KEY {
			found_dup = true
		}
	}
	testing.expect(t, found_dup, "expected DIAG_M_YAML_DUPLICATE_KEY")
	testing.expect_value(t, len(res.stream.comments), 2)

	m, _ := value_map(&res.doc.root)
	testing.expect(t, len(m._index) > 0, "large mapping (>= 16 string keys) must build FNV-1a index")
	v0, ok0 := map_get_int(m, "key_a0")
	testing.expect(t, ok0)
	testing.expect_value(t, v0, i64(999)) // last-write-wins!
	v31, ok31 := map_get_int(m, "key_d1")
	testing.expect(t, ok31)
	testing.expect_value(t, v31, i64(31))
}

@(test)
test_yaml_markdown_frontmatter_bridge_exact_host_spans :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)

	md_src := `---
title: "Mimir YAML Engine"
draft: false
priority: 42
tags:
  - compiler
  - odin
  - yaml
author:
  name: Ada
  country: NO
---

# Welcome

This document tests the **real** Markdown-to-YAML frontmatter bridge.
`
	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, "guide.md", md_src, {})
	testing.expect(t, sf_err == nil)

	md_res := mimir_md.parse(&a, &sf, nil, mimir_md.MD_OPTIONS_DOCS)
	testing.expect(t, !md_res.has_errors && md_res.doc != nil, "markdown parse must succeed")
	testing.expect(t, len(md_res.doc.blocks) > 0, "expected blocks in markdown doc")
	fm, is_fm := md_res.doc.blocks[0].(^mimir_md.Frontmatter)
	testing.expect(t, is_fm && fm != nil, "expected leading YAML frontmatter block")
	testing.expect_value(t, fm.format, mimir_md.Frontmatter_Format.YAML)

	// Hand fm.raw + fm.body_span.start directly to mimir_yaml.parse_embedded!
	y_res := parse_embedded(&a, fm.raw, sf.id, fm.body_span.start)
	testing.expect(t, !y_res.has_errors && y_res.doc != nil, "embedded YAML parse must succeed")

	m, mok := value_map(&y_res.doc.root)
	testing.expect(t, mok)

	// Verify EVERY parsed YAML key & scalar span maps back to the EXACT substring in the host `.md` file!
	title_e, _ := map_get(m, "title")
	testing.expect_value(t, md_src[title_e.key.span.start:title_e.key.span.end], "title")
	testing.expect_value(t, md_src[title_e.value.span.start:title_e.value.span.end], `"Mimir YAML Engine"`)

	draft_e, _ := map_get(m, "draft")
	testing.expect_value(t, md_src[draft_e.key.span.start:draft_e.key.span.end], "draft")
	testing.expect_value(t, md_src[draft_e.value.span.start:draft_e.value.span.end], "false")

	prio_e, _ := map_get(m, "priority")
	testing.expect_value(t, md_src[prio_e.value.span.start:prio_e.value.span.end], "42")

	tags_slice, tok := map_get_seq(m, "tags")
	testing.expect(t, tok && len(tags_slice) == 3)
	testing.expect_value(t, md_src[tags_slice[0].span.start:tags_slice[0].span.end], "compiler")
	testing.expect_value(t, md_src[tags_slice[1].span.start:tags_slice[1].span.end], "odin")
	testing.expect_value(t, md_src[tags_slice[2].span.start:tags_slice[2].span.end], "yaml")

	country_v, cok := map_get_path(m, "author", "country")
	testing.expect(t, cok)
	cs, csok := value_string(country_v)
	testing.expect(t, csok)
	testing.expect_value(t, cs, "NO")
	testing.expect_value(t, md_src[country_v.span.start:country_v.span.end], "NO")
}

@(test)
test_yaml_panic_allocator_zero_implicit_alloc :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)

	src := `
%YAML 1.2
---
# Comment
service: &svc
  name: "mimir-\x79aml"
  ports: [8080, 8443]
  script: |
    echo "hello"
    echo "world"
copy: *svc
`
	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev_alloc

	res := parse_string(&a, src, nil, Parse_Options{retain_comments = true})
	testing.expect(t, !res.has_errors && !res.oom_hit)
	m, _ := value_map(&res.doc.root)
	name_v, ok := map_get_path(m, "copy", "name")
	testing.expect(t, ok)
	ns, nok := value_string(name_v)
	testing.expect(t, nok)
	testing.expect_value(t, ns, "mimir-yaml")
}

@(test)
test_yaml_tiny_arena_oom_guard :: proc(t: ^testing.T) {
	// 4 KiB Static_VM arena must trigger graceful DIAG_X_ENGINE_OOM without crashing or leaking.
	small_arena: arena.Arena
	err := arena.init(&small_arena, {
		mode         = .Static_VM,
		reserve_size = 4 * mem.Kilobyte,
		commit_size  = 4 * mem.Kilobyte,
	})
	testing.expect(t, err == nil)
	defer arena.destroy(&small_arena)

	sb := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&sb)
	for i in 0 ..< 400 {
		strings.write_string(&sb, "- item_")
		strings.write_int(&sb, i)
		strings.write_string(&sb, ": [1, 2, 3, \"hello\\nworld\"]\n")
	}
	big_src := strings.to_string(sb)

	bag := make_test_bag(t)
	defer diag.bag_destroy(&bag)

	res := parse_string(&small_arena, big_src, &bag)
	testing.expect(t, res.oom_hit, "4 KiB arena must hit OOM on large YAML")
	testing.expect(t, res.has_errors, "OOM must set has_errors")
	found_oom := false
	for d in bag.items {
		if d.code == diag.DIAG_X_ENGINE_OOM {
			found_oom = true
		}
	}
	testing.expect(t, found_oom, "expected DIAG_X_ENGINE_OOM diagnostic")
}

@(test)
test_yaml_deterministic_prng_fuzz_500 :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)

	alphabet := " \t\n\r-:?[]{},#&*!|>'\"\\01239abcXYZ%~.\x00\xEF\xBB\xBF"
	state: u64 = 0x9E3779B97F4A7C15
	next_u64 :: proc "contextless" (s: ^u64) -> u64 {
		x := s^
		x ~= x << 13
		x ~= x >> 7
		x ~= x << 17
		s^ = x
		return x
	}

	buf: [256]u8 = ---
	for case_idx in 0 ..< 500 {
		arena.reset(&a)
		n := int(next_u64(&state) % 192) + 1
		for i in 0 ..< n {
			buf[i] = alphabet[next_u64(&state) % u64(len(alphabet))]
		}
		src := string(buf[:n])
		res := parse_string(&a, src, nil, Parse_Options{
			retain_comments       = (case_idx & 1) == 0,
			reject_duplicate_keys = (case_idx & 2) == 0,
			max_depth             = 32,
			max_errors            = 16,
		})
		testing.expect(t, res.stream != nil || res.oom_hit, "fuzzer parse must return valid stream or OOM")
		if res.stream != nil {
			for d in res.stream.documents {
				testing.expect(t, d.span.start <= d.span.end && int(d.span.end) <= n, "span bounds valid")
			}
		}
	}
}

@(test)
test_yaml_redteam_single_quoted_doc_marker_halts_at_max_errors :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)

	sb := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, "'a\n")
	for _ in 0 ..< 500 {
		strings.write_string(&sb, "---\n")
	}
	src := strings.to_string(sb)

	bag := make_test_bag(t)
	defer diag.bag_destroy(&bag)

	res := parse_string(&a, src, &bag, Parse_Options{max_errors = 8})
	testing.expect(t, res.has_errors, "unterminated single-quoted scalar with doc markers must error")
	// At most max_errors (8) + 1 fatal error-limit diagnostic.
	testing.expect(t, len(bag.items) <= 9, "diagnostics must stay bounded by max_errors")
}

@(test)
test_yaml_redteam_many_anchors_and_tags_linear_time :: proc(t: ^testing.T) {
	a: arena.Arena
	err := arena.init(&a, {
		mode         = .Static_VM,
		reserve_size = 32 * mem.Megabyte,
		commit_size  = 2 * mem.Megabyte,
	})
	testing.expect(t, err == nil)
	defer arena.destroy(&a)

	// 10,000 distinct anchors + trailing alias lookup: must be O(N), not O(N^2).
	sb := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&sb)
	for i in 0 ..< 10_000 {
		strings.write_string(&sb, "- &a")
		strings.write_int(&sb, i)
		strings.write_string(&sb, " 1\n")
	}
	strings.write_string(&sb, "- *a9999\n")
	src := strings.to_string(sb)

	t0 := time.tick_now()
	res := parse_string(&a, src)
	elapsed_ms := time.duration_milliseconds(time.tick_since(t0))

	testing.expect(t, !res.has_errors && !res.oom_hit, "10,000 anchors must parse cleanly")
	seq, sok := value_seq(&res.doc.root)
	testing.expect(t, sok && len(seq) == 10_001)
	iv, iok := value_int(&seq[10_000])
	testing.expect(t, iok && iv == 1, "alias to last anchor must resolve")
	// Even under unoptimized debug + ASan, O(N) takes well under 250ms (O(N^2) takes multi-seconds).
	testing.expect(t, elapsed_ms < 250.0, "10,000 anchors must run in O(N) time")

	// Also verify large %TAG directive table (1,000 handles) stays O(N) and resolves accurately.
	arena.reset(&a)
	sb_tag := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&sb_tag)
	for i in 0 ..< 1_000 {
		strings.write_string(&sb_tag, "%TAG !h")
		strings.write_int(&sb_tag, i)
		strings.write_string(&sb_tag, "! tag:example.com,2026:ns")
		strings.write_int(&sb_tag, i)
		strings.write_string(&sb_tag, "/\n")
	}
	strings.write_string(&sb_tag, "---\n!h999!item ok\n")
	tag_res := parse_string(&a, strings.to_string(sb_tag))
	testing.expect(t, !tag_res.has_errors && !tag_res.oom_hit)
	resolved_tag, rtok := value_tag(&tag_res.doc.root)
	testing.expect(t, rtok)
	testing.expect_value(t, resolved_tag, "tag:example.com,2026:ns999/item")
}

@(test)
test_yaml_redteam_explicit_core_tags_and_float_edge_cases :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)

	// 1. Mismatched explicit Core Schema tags MUST stay .String with explicit tag + emit error!
	bad_cases := [?][3]string{
		{"!!int true", "true", TAG_YAML_INT},
		{"!!bool 42", "42", TAG_YAML_BOOL},
		{"!!float ~", "~", TAG_YAML_FLOAT},
		{"!!float 0x10", "0x10", TAG_YAML_FLOAT},
		{"!!float 0o10", "0o10", TAG_YAML_FLOAT},
		{"!!int 99999999999999999999", "99999999999999999999", TAG_YAML_INT},
	}
	for c in bad_cases {
		arena.reset(&a)
		bag := make_test_bag(t)
		res := parse_string(&a, c[0], &bag)
		testing.expect(t, res.has_errors, "invalid explicit core tag value must error")
		testing.expect(t, len(bag.items) > 0 && bag.items[0].code == DIAG_M_YAML_INVALID_TAG)
		testing.expect_value(t, res.doc.root.kind, Value_Kind.String)
		sv, sok := value_string(&res.doc.root)
		testing.expect(t, sok)
		testing.expect_value(t, sv, c[1])
		tv, tok := value_tag(&res.doc.root)
		testing.expect(t, tok)
		testing.expect_value(t, tv, c[2])
		diag.bag_destroy(&bag)
	}

	// 2. Valid float edge cases: !!float -0, 1e400, -1e400, !!float 42.
	arena.reset(&a)
	good_src := `
f_neg_zero: !!float -0
f_int: !!float 42
f_pos_ovf: 1e400
f_neg_ovf: -1e400
`
	bag_ok := make_test_bag(t)
	defer diag.bag_destroy(&bag_ok)
	res := parse_string(&a, good_src, &bag_ok)
	testing.expect(t, !res.has_errors, "valid float edge cases must parse without errors")
	m, mok := value_map(&res.doc.root)
	testing.expect(t, mok)

	nz_e, nz_ok := map_get(m, "f_neg_zero")
	testing.expect(t, nz_ok)
	testing.expect_value(t, nz_e.value.kind, Value_Kind.Float)
	testing.expect(t, .Negative_Zero in nz_e.value.flags, "!!float -0 must set .Negative_Zero")
	testing.expect(t, math.sign_bit(nz_e.value.payload.float_val), "!!float -0 must preserve IEEE -0.0 sign bit")

	fi, fiok := map_get_float(m, "f_int")
	testing.expect(t, fiok && fi == 42.0)

	po, pook := map_get_float(m, "f_pos_ovf")
	testing.expect(t, pook && math.is_inf(po, 1), "1e400 must overflow cleanly to +Inf")

	no, nook := map_get_float(m, "f_neg_ovf")
	testing.expect(t, nook && math.is_inf(no, -1), "-1e400 must overflow cleanly to -Inf")
}

@(test)
test_yaml_redteam_duplicate_non_string_scalar_keys :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)

	dup_cases := [?]string{
		"1: a\n1: b\n",
		"true: a\ntrue: b\n",
		"~: a\nnull: b\n",
		"-0.0: a\n0.0: b\n",
		".nan: a\n.NaN: b\n",
	}
	for src in dup_cases {
		arena.reset(&a)
		bag := make_test_bag(t)
		res := parse_string(&a, src, &bag, Parse_Options{reject_duplicate_keys = true})
		testing.expect(t, res.has_errors, "duplicate non-string scalar key must error")
		found := false
		for d in bag.items {
			if d.code == DIAG_M_YAML_DUPLICATE_KEY {
				found = true
			}
		}
		testing.expect(t, found, "expected DIAG_M_YAML_DUPLICATE_KEY")
		diag.bag_destroy(&bag)
	}

	// Distinct types with similar lexical forms must NOT collide (int 1 vs string "1", null vs "null").
	arena.reset(&a)
	distinct_src := "1: a\n\"1\": b\ntrue: c\n\"true\": d\nnull: e\n\"null\": f\n"
	res_ok := parse_string(&a, distinct_src, nil, Parse_Options{reject_duplicate_keys = true})
	testing.expect(t, !res_ok.has_errors, "distinct scalar types must not be flagged as duplicate keys")
}

@(test)
test_yaml_redteam_nested_anchor_tagged_empty_block_and_stream_billion_laughs :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)

	// 1. Nested same-name anchor redefinition `&a { x: &a 1, y: *a }`.
	nested_src := "&a { x: &a 1, y: *a }\n"
	bag1 := make_test_bag(t)
	defer diag.bag_destroy(&bag1)
	res1 := parse_string(&a, nested_src, &bag1)
	testing.expect(t, !res1.has_errors, "nested same-name anchor redefinition must parse cleanly")
	m1, m1ok := value_map(&res1.doc.root)
	testing.expect(t, m1ok)
	yv, yok := map_get_int(m1, "y")
	testing.expect(t, yok && yv == 1, "*a must resolve to inner &a = 1")

	// 2. Tagged empty block scalar `!!null |-\n` must emit empty scalar text in test.event, not "|-"!
	arena.reset(&a)
	empty_blk_src := "!!null |-\n"
	res2 := parse_string(&a, empty_blk_src)
	testing.expect(t, !res2.has_errors)
	testing.expect_value(t, res2.doc.root.kind, Value_Kind.Null)
	sb := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&sb)
	write_stream_events(&sb, res2.stream, empty_blk_src)
	testing.expect_value(t, strings.to_string(sb), "+STR\n+DOC\n=VAL <tag:yaml.org,2002:null> |\n-DOC\n-STR\n")

	// 3. Multi-document stream-wide billion-laughs cap + Alias_Ref.target == nil after cap!
	arena.reset(&a)
	sb_md := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&sb_md)
	// Each doc stays under budget (50 each), but 5 docs exceed stream budget of 100!
	for _ in 0 ..< 5 {
		strings.write_string(&sb_md, "---\na: &a [1, 2, 3, 4, 5, 6, 7, 8, 9, 10]\nb: [*a, *a, *a, *a, *a]\n")
	}
	bag3 := make_test_bag(t)
	defer diag.bag_destroy(&bag3)
	res3 := parse_string(&a, strings.to_string(sb_md), &bag3, Parse_Options{max_alias_expansions = 100})
	testing.expect(t, res3.has_errors, "stream-wide alias budget must trigger across documents")
	found_limit := false
	for d in bag3.items {
		if d.code == DIAG_M_YAML_ALIAS_EXPANSION_LIMIT {
			found_limit = true
		}
	}
	testing.expect(t, found_limit, "expected DIAG_M_YAML_ALIAS_EXPANSION_LIMIT across docs")

	// Verify last document's aliases have target == nil once budget is exceeded!
	last_doc := &res3.stream.documents[len(res3.stream.documents) - 1]
	last_m, lmok := value_map(&last_doc.root)
	testing.expect(t, lmok)
	b_seq, bsok := map_get_seq(last_m, "b")
	testing.expect(t, bsok && len(b_seq) == 5)
	testing.expect_value(t, b_seq[4].kind, Value_Kind.Alias)
	testing.expect(t, b_seq[4].payload.alias_ptr != nil && b_seq[4].payload.alias_ptr.target == nil,
		"Alias_Ref.target must be nil once expansion budget is exceeded")
}

@(test)
test_yaml_tag_amplification_dos_and_cache :: proc(t: ^testing.T) {
	a := make_test_arena(t)
	defer arena.destroy(&a)

	// Build a 64 KiB %TAG prefix.
	prefix_sb := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&prefix_sb)
	strings.write_string(&prefix_sb, "tag:example.com,2026:")
	for _ in 0 ..< 64 * 1024 {
		strings.write_byte(&prefix_sb, 'a')
	}
	strings.write_byte(&prefix_sb, '/')
	big_prefix := strings.to_string(prefix_sb)

	// 1. Identical suffix repeated 2,000x (would allocate ~130 MiB uncached -> must stay tiny via cache!).
	src1_sb := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&src1_sb)
	strings.write_string(&src1_sb, "%TAG !a! ")
	strings.write_string(&src1_sb, big_prefix)
	strings.write_string(&src1_sb, "\n---\n")
	for _ in 0 ..< 2000 {
		strings.write_string(&src1_sb, "- !a!x 1\n")
	}

	bag1 := make_test_bag(t)
	defer diag.bag_destroy(&bag1)
	res1 := parse_string(&a, strings.to_string(src1_sb), &bag1)
	testing.expect(t, !res1.has_errors && !res1.oom_hit, "repeated %TAG suffix must cache cleanly without error or OOM")
	seq1, sok1 := value_seq(&res1.doc.root)
	testing.expect(t, sok1 && len(seq1) == 2000)
	t0, tok0 := value_tag(&seq1[0])
	tlast, tokl := value_tag(&seq1[1999])
	testing.expect(t, tok0 && tokl && len(t0) == len(big_prefix) + 1 && t0 == tlast)
	used1 := arena.total_used(&a)
	testing.expect(t, used1 < 2 * mem.Megabyte, "cached %TAG resolution must not amplify arena memory")

	// 2. Distinct suffixes with 64 KiB prefix (50 distinct tags would allocate >3 MiB -> capped at 1 MiB budget!).
	arena.reset(&a)
	src2_sb := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&src2_sb)
	strings.write_string(&src2_sb, "%TAG !a! ")
	strings.write_string(&src2_sb, big_prefix)
	strings.write_string(&src2_sb, "\n---\n")
	for i in 0 ..< 50 {
		strings.write_string(&src2_sb, "- !a!x")
		strings.write_int(&src2_sb, i)
		strings.write_string(&src2_sb, " 1\n")
	}

	bag2 := make_test_bag(t)
	defer diag.bag_destroy(&bag2)
	res2 := parse_string(&a, strings.to_string(src2_sb), &bag2)
	testing.expect(t, res2.has_errors && !res2.oom_hit, "distinct %TAG amplification must trigger budget error, not OOM")
	limit_count := 0
	for d in bag2.items {
		if d.code == DIAG_M_YAML_TAG_EXPANSION_LIMIT {
			limit_count += 1
		}
	}
	testing.expect_value(t, limit_count, 1)
	used2 := arena.total_used(&a)
	testing.expect(t, used2 < 2 * mem.Megabyte, "budget-capped %TAG resolution must bound arena usage")

	// 3. Multi-document stream-wide budget enforcement (each doc under budget, stream exceeds budget).
	arena.reset(&a)
	src3_sb := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&src3_sb)
	for doc_i in 0 ..< 4 {
		strings.write_string(&src3_sb, "%TAG !a! ")
		strings.write_string(&src3_sb, big_prefix)
		strings.write_string(&src3_sb, "\n---\n- !a!k")
		strings.write_int(&src3_sb, doc_i)
		strings.write_string(&src3_sb, " 1\n...\n")
	}
	bag3 := make_test_bag(t)
	defer diag.bag_destroy(&bag3)
	res3 := parse_string(&a, strings.to_string(src3_sb), &bag3, Parse_Options{max_tag_uri_bytes = 150 * 1024})
	testing.expect(t, res3.has_errors && !res3.oom_hit, "stream-wide %TAG budget must trigger across documents")
	found_stream_limit := false
	for d in bag3.items {
		if d.code == DIAG_M_YAML_TAG_EXPANSION_LIMIT {
			found_stream_limit = true
		}
	}
	testing.expect(t, found_stream_limit, "expected DIAG_M_YAML_TAG_EXPANSION_LIMIT across multi-doc stream")
}

@(test)
test_yaml_tight_arena_oom_stepped :: proc(t: ^testing.T) {
	// Rich multi-document YAML payload exercising directives, tags, anchors, aliases, flow/block collections, and scalars.
	sb := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, "%YAML 1.2\n%TAG !e! tag:example.com,2026:ns/\n---\n")
	strings.write_string(&sb, "base: &b { alpha: 1, beta: [\"hello\\nworld\", 'single''q', true, null, 3.14] }\n")
	strings.write_string(&sb, "items:\n")
	for i in 0 ..< 120 {
		strings.write_string(&sb, "  - !e!item")
		strings.write_int(&sb, i % 16)
		strings.write_string(&sb, "\n    id: ")
		strings.write_int(&sb, i)
		strings.write_string(&sb, "\n    ref: *b\n    note: |\n      line one\n      line two\n")
	}
	src := strings.to_string(sb)

	budgets := [?]uint{4 * 1024, 8 * 1024, 16 * 1024, 32 * 1024}
	oom_seen := false
	for budget in budgets {
		a: arena.Arena
		aerr := arena.init(&a, {
			mode         = .Static_VM,
			reserve_size = budget,
			commit_size  = budget,
		})
		testing.expect(t, aerr == nil)
		defer arena.destroy(&a)

		bag := make_test_bag(t)
		defer diag.bag_destroy(&bag)

		res := parse_string(&a, src, &bag, Parse_Options{retain_comments = true, reject_duplicate_keys = true})
		if res.oom_hit {
			oom_seen = true
			testing.expect(t, res.has_errors, "oom_hit must imply has_errors")
		}
	}
	testing.expect(t, oom_seen, "expected at least one tight arena budget to hit OOM cleanly")
}
