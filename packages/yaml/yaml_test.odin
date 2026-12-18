package mimir_yaml

import "base:runtime"
import "core:math"
import "core:mem"
import "core:strings"
import "core:testing"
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
