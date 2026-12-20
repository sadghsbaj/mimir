#+vet explicit-allocators
package fmt_yaml

import "base:runtime"
import "core:math"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import sp "mimir:span"
import ir "mimir_fmt:ir"
import yaml "../../yaml"

@(private = "file")
_make_test_arena :: proc(t: ^testing.T) -> arena.Arena {
	a: arena.Arena
	err := arena.init(&a, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 2 * 1024 * 1024,
		commit_size  = 64 * 1024,
	})
	testing.expect(t, err == nil, "arena.init should succeed")
	return a
}

@(private = "file")
_assert_values_equal :: proc(t: ^testing.T, a: ^yaml.Value, b: ^yaml.Value, ctx: string) {
	testing.expect_value(t, b.kind, a.kind)
	if a.kind != b.kind {
		return
	}

	a_anchor, a_has_anc := yaml.value_anchor(a)
	b_anchor, b_has_anc := yaml.value_anchor(b)
	testing.expect_value(t, b_has_anc, a_has_anc)
	if a_has_anc && b_has_anc {
		testing.expect_value(t, b_anchor, a_anchor)
	}

	a_tag, a_has_tag := yaml.value_tag(a)
	b_tag, b_has_tag := yaml.value_tag(b)
	testing.expect_value(t, b_has_tag, a_has_tag)
	if a_has_tag && b_has_tag {
		testing.expect_value(t, b_tag, a_tag)
	}

	switch a.kind {
	case .Null:
		// Equal.
	case .Bool:
		testing.expect_value(t, b.payload.bool_val, a.payload.bool_val)
	case .Int:
		testing.expect_value(t, b.payload.int_val, a.payload.int_val)
	case .Float:
		fa := a.payload.float_val
		fb := b.payload.float_val
		if math.is_nan(fa) {
			testing.expect(t, math.is_nan(fb), ctx)
		} else {
			testing.expect_value(t, fb, fa)
			testing.expect_value(t, .Negative_Zero in b.flags, .Negative_Zero in a.flags)
		}
	case .String:
		sa := string(a.payload.str_ptr[:a._len]) if (a._len > 0 && a.payload.str_ptr != nil) else ""
		sb := string(b.payload.str_ptr[:b._len]) if (b._len > 0 && b.payload.str_ptr != nil) else ""
		testing.expect_value(t, sb, sa)
	case .Alias:
		an := a.payload.alias_ptr.name if a.payload.alias_ptr != nil else ""
		bn := b.payload.alias_ptr.name if b.payload.alias_ptr != nil else ""
		testing.expect_value(t, bn, an)
	case .Sequence:
		testing.expect_value(t, b._len, a._len)
		if a._len == b._len && a._len > 0 {
			sa := a.payload.seq_ptr[:a._len]
			sb := b.payload.seq_ptr[:b._len]
			for i in 0 ..< int(a._len) {
				_assert_values_equal(t, &sa[i], &sb[i], ctx)
			}
		}
	case .Mapping:
		ma := a.payload.map_ptr
		mb := b.payload.map_ptr
		la := len(ma.entries) if ma != nil else 0
		lb := len(mb.entries) if mb != nil else 0
		testing.expect_value(t, lb, la)
		if la == lb && la > 0 {
			for i in 0 ..< la {
				_assert_values_equal(t, &ma.entries[i].key, &mb.entries[i].key, ctx)
				_assert_values_equal(t, &ma.entries[i].value, &mb.entries[i].value, ctx)
			}
		}
	}
}

@(private = "package")
_assert_yaml_roundtrip :: proc(
	t: ^testing.T,
	orig_src: string,
	opts: ir.Format_Options,
	label: string,
) -> string {
	out_a := _make_test_arena(t)
	defer arena.destroy(&out_a)

	bag: diag.Diag_Bag
	testing.expect(t, diag.bag_init(&bag, {}, context.allocator) == .None, "bag_init")
	defer diag.bag_destroy(&bag)

	res := format_yaml(orig_src, opts, &out_a, &bag, sp.SOURCE_ID_FIRST, context.allocator)
	testing.expectf(t, res.ok, "[%s] format_yaml failed (skipped=%v, diags=%d)", label, res.skipped_syntax_error, len(bag.items))
	testing.expectf(t, !res.skipped_syntax_error, "[%s] should not skip syntax error", label)
	testing.expect_value(t, res.comments_out, res.comments_in)
	testing.expect_value(t, len(bag.items), 0)

	// Verify idempotency: fmt(fmt(x)) == fmt(x).
	res2 := format_yaml(res.output, opts, &out_a, &bag, sp.SOURCE_ID_FIRST, context.allocator)
	testing.expectf(t, res2.ok, "[%s] second format_yaml pass failed", label)
	testing.expect_value(t, res2.output, res.output)
	testing.expectf(t, !res2.changed, "[%s] second format_yaml pass should report changed == false", label)
	testing.expect_value(t, res2.comments_out, res.comments_in)

	// Verify semantic round-trip via yaml.parse_string.
	p1_a := _make_test_arena(t)
	defer arena.destroy(&p1_a)
	p2_a := _make_test_arena(t)
	defer arena.destroy(&p2_a)

	p1 := yaml.parse_string(&p1_a, orig_src, nil, yaml.Parse_Options{retain_comments = true})
	p2 := yaml.parse_string(&p2_a, res.output, nil, yaml.Parse_Options{retain_comments = true})
	testing.expectf(t, !p1.has_errors && p1.stream != nil, "[%s] original YAML failed to parse", label)
	testing.expectf(t, !p2.has_errors && p2.stream != nil, "[%s] formatted YAML failed to parse:\n%s", label, res.output)

	if !p1.has_errors && !p2.has_errors && p1.stream != nil && p2.stream != nil {
		testing.expect_value(t, len(p2.stream.documents), len(p1.stream.documents))
		if len(p1.stream.documents) == len(p2.stream.documents) {
			for i in 0 ..< len(p1.stream.documents) {
				d1 := &p1.stream.documents[i]
				d2 := &p2.stream.documents[i]
				testing.expect_value(t, d2.has_explicit_start, d1.has_explicit_start)
				testing.expect_value(t, d2.has_explicit_end, d1.has_explicit_end)
				testing.expect_value(t, len(d2.directives), len(d1.directives))
				if len(d1.directives) == len(d2.directives) {
					for j in 0 ..< len(d1.directives) {
						testing.expect_value(t, d2.directives[j].kind, d1.directives[j].kind)
						testing.expect_value(t, d2.directives[j].handle, d1.directives[j].handle)
						testing.expect_value(t, d2.directives[j].prefix, d1.directives[j].prefix)
					}
				}
				_assert_values_equal(t, &d1.root, &d2.root, label)
			}
		}

		// Verify 100% comment text & byte-order preservation.
		testing.expect_value(t, len(p2.stream.comments), len(p1.stream.comments))
		if len(p1.stream.comments) == len(p2.stream.comments) {
			for i in 0 ..< len(p1.stream.comments) {
				c1 := ir.trim_trailing_ws_line(orig_src[p1.stream.comments[i].span.start:p1.stream.comments[i].span.end])
				c2 := ir.trim_trailing_ws_line(res.output[p2.stream.comments[i].span.start:p2.stream.comments[i].span.end])
				testing.expect_value(t, c2, c1)
			}
		}
	}

	cloned, clone_err := strings.clone(res.output, context.allocator)
	testing.expect(t, clone_err == .None, "clone output")
	return cloned
}

@(test)
test_github_actions_workflow :: proc(t: ^testing.T) {
	src := `# CI Workflow for Mimir
name:   CI

on:
  push:
    branches:  [  main,   develop  ]
  pull_request:
    branches: [main]

permissions:
  contents: read

jobs:
  build-and-test:
    name: Build & Test
    runs-on: ubuntu-latest
    strategy:
      fail-fast: false
      matrix:
        os: [ubuntu-latest, macos-14]
        mode: [debug, release]

    steps:
      # Checkout repository
      - name: Checkout
        uses: actions/checkout@v4
        with:
          fetch-depth: 0

      - name: Run quality gates
        env:
          CI: "true"
          JOBS: "4"
        run: |
          make check
          make test

          make asan
`
	out := _assert_yaml_roundtrip(t, src, ir.DEFAULT_FORMAT_OPTIONS, "github_actions")
	defer delete(out, context.allocator)

	expected := `# CI Workflow for Mimir
name: CI

on:
  push:
    branches: [main, develop]
  pull_request:
    branches: [main]

permissions:
  contents: read

jobs:
  build-and-test:
    name: Build & Test
    runs-on: ubuntu-latest
    strategy:
      fail-fast: false
      matrix:
        os: [ubuntu-latest, macos-14]
        mode: [debug, release]

    steps:
      # Checkout repository
      - name: Checkout
        uses: actions/checkout@v4
        with:
          fetch-depth: 0

      - name: Run quality gates
        env:
          CI: "true"
          JOBS: "4"
        run: |
          make check
          make test

          make asan
`
	testing.expect_value(t, out, expected)
}

@(test)
test_kubernetes_multidoc :: proc(t: ^testing.T) {
	src := `%YAML 1.2
---
# ConfigMap manifest
apiVersion: v1
kind: ConfigMap
metadata:
  name: app-config
  labels: {app: web, tier: frontend}
data:
  LOG_LEVEL: "info"
  PORT: "8080"
  ENABLED: "true"
...
---
# Deployment manifest
apiVersion: apps/v1
kind: Deployment
metadata:
  name: web
spec:
  replicas: 3
  selector:
    matchLabels:
      app: web
  template:
    metadata:
      labels:
        app: web
    spec:
      containers:
        - name: web
          image: ghcr.io/acme/web:1.2.3
          ports:
            - containerPort: 8080
          env: []
          resources: {}
---
apiVersion: v1
kind: Service
metadata:
  name: web-svc
spec:
  selector:
    app: web
  ports:
    - protocol: TCP
      port: 80
      targetPort: 8080
`
	out := _assert_yaml_roundtrip(t, src, ir.DEFAULT_FORMAT_OPTIONS, "k8s_multidoc")
	defer delete(out, context.allocator)

	testing.expect(t, strings.contains(out, "%YAML 1.2\n---\n"), "preserves %YAML 1.2 and ---")
	testing.expect(t, strings.contains(out, "...\n---\n"), "preserves ... and ---")
	testing.expect(t, strings.contains(out, "labels: { app: web, tier: frontend }\n"), "formats flow map cleanly")
	testing.expect(t, strings.contains(out, "env: []\n"), "preserves empty []")
	testing.expect(t, strings.contains(out, "resources: {}\n"), "preserves empty {}")
	testing.expect(t, strings.contains(out, "        - name: web\n          image: ghcr.io/acme/web:1.2.3\n"), "compact mapping in sequence")
}

@(test)
test_openapi_yaml :: proc(t: ^testing.T) {
	src := `openapi: 3.1.0
info:
  title: Mimir API
  version: "1.0.0"
  description: >-
    High-performance tooling API
    for static analysis and formatting.

paths:
  /health:
    get:
      summary: Health check
      responses:
        "200":
          description: OK
          content:
            application/json:
              schema:
                $ref: "#/components/schemas/Health"
        "404":
          description: Not Found
components:
  schemas:
    Health:
      type: object
      required: [status, uptime]
      properties:
        status:
          type: string
        uptime:
          type: integer
`
	out := _assert_yaml_roundtrip(t, src, ir.DEFAULT_FORMAT_OPTIONS, "openapi")
	defer delete(out, context.allocator)

	testing.expect(t, strings.contains(out, `version: "1.0.0"`), "quoted version stays quoted")
	testing.expect(t, strings.contains(out, `"200":`), "quoted status code stays quoted")
	testing.expect(t, strings.contains(out, `"404":`), "quoted status code stays quoted")
	testing.expect(t, strings.contains(out, `description: >-`), "preserves folded strip header")
}

@(test)
test_anchors_aliases_and_tags :: proc(t: ^testing.T) {
	src := `%TAG !e! tag:example.com,2000:app/
---
defaults: &defaults
  adapter: postgres
  host: localhost
  port: &default_port 5432

development:
  <<: *defaults
  database: dev_db
  mirror_port: *default_port

tagged:
  str_num: !!str 123
  str_bool: !!str true
  explicit_int: !!int "42"
  custom: !e!widget [1, 2, 3]
  local: !secret "token"
  verbatim: !<tag:yaml.org,2002:str> plain
  anchored_tag: &atag !!str "hello"
  ref_atag: *atag
  anchored_seq: &aseq
    - first
    - second
  seq_copy: *aseq
`
	out := _assert_yaml_roundtrip(t, src, ir.DEFAULT_FORMAT_OPTIONS, "anchors_tags")
	defer delete(out, context.allocator)

	testing.expect(t, strings.contains(out, "%TAG !e! tag:example.com,2000:app/\n---\n"), "preserves %TAG directive")
	testing.expect(t, strings.contains(out, "defaults: &defaults\n  adapter: postgres\n"), "anchor on block map on parent line")
	testing.expect(t, strings.contains(out, "<<: *defaults\n"), "preserves merge alias")
	testing.expect(t, strings.contains(out, "str_num: !!str 123\n"), "preserves !!str tag")
	testing.expect(t, strings.contains(out, "custom: !e!widget [1, 2, 3]\n"), "preserves custom %TAG handle")
	testing.expect(t, strings.contains(out, "anchored_tag: &atag !!str \"hello\"\n"), "preserves anchor+tag")
}

@(test)
test_block_scalars_all_styles :: proc(t: ^testing.T) {
	src := `literal_clip: |
    line 1
      indented line 2

    line 4

literal_strip: |- # strip trailing newline
    alpha
    beta

literal_keep: |+
    keep one
    keep two

folded_clip: >
    folded paragraph
    continues here

      verbatim block
      inside folded

    second paragraph

folded_strip: >-
    just one line
    folded

explicit_indent: |4
      two leading spaces
    normal line

trailing_spaces: |
    has spaces   
    next

keep_at_eof: |+
    final line


`
	out := _assert_yaml_roundtrip(t, src, ir.DEFAULT_FORMAT_OPTIONS, "block_scalars")
	defer delete(out, context.allocator)

	testing.expect(t, strings.contains(out, "literal_strip: |- # strip trailing newline\n  alpha\n  beta\n"), "block scalar header comment and re-indent")
	testing.expect(t, strings.contains(out, "explicit_indent: |2\n    two leading spaces\n  normal line\n"), "explicit indent normalized to indent_width")
	testing.expect(t, strings.contains(out, "  has spaces   \n"), "trailing spaces inside block scalar preserved")
	testing.expect(t, strings.has_suffix(out, "keep_at_eof: |+\n  final line\n\n\n"), "keep chomp EOF trailing newlines preserved")

	// Also verify indent_width = 4 with explicit indent block scalar!
	opts4 := ir.DEFAULT_FORMAT_OPTIONS
	opts4.indent_width = 4
	out4 := _assert_yaml_roundtrip(t, src, opts4, "block_scalars_indent4")
	defer delete(out4, context.allocator)
	testing.expect(t, strings.contains(out4, "explicit_indent: |4\n      two leading spaces\n    normal line\n"), "explicit indent matches indent_width=4")
}

@(test)
test_quoted_semantics_and_quote_option :: proc(t: ^testing.T) {
	src := `bool_str: "true"
false_str: 'false'
int_str: "123"
float_str: '3.14'
null_str: "null"
tilde_str: '~'
empty_str: ""
escaped_dq: "line1\nline2\t\"quoted\""
escaped_sq: 'it''s fine'
with_backslash_sq: 'C:\Users\dev'
plain_dq: "hello world"
plain_sq: 'hello world'
actual_bool: true
actual_int: 123
actual_hex: 0xFF
actual_null: null
actual_tilde: ~
`
	// Default quotes = Double.
	out_dq := _assert_yaml_roundtrip(t, src, ir.DEFAULT_FORMAT_OPTIONS, "quotes_double")
	defer delete(out_dq, context.allocator)

	testing.expect(t, strings.contains(out_dq, `bool_str: "true"`), "bool string stays quoted")
	testing.expect(t, strings.contains(out_dq, `false_str: "false"`), "safe single-quoted converts to double")
	testing.expect(t, strings.contains(out_dq, `int_str: "123"`), "int string stays quoted")
	testing.expect(t, strings.contains(out_dq, `float_str: "3.14"`), "safe single-quoted float converts to double")
	testing.expect(t, strings.contains(out_dq, `escaped_dq: "line1\nline2\t\"quoted\""`), "escaped double-quoted preserved verbatim")
	testing.expect(t, strings.contains(out_dq, `escaped_sq: 'it''s fine'`), "escaped single-quoted preserved verbatim")
	testing.expect(t, strings.contains(out_dq, `with_backslash_sq: 'C:\Users\dev'`), "single-quoted backslash NOT converted to double")
	testing.expect(t, strings.contains(out_dq, `plain_sq: "hello world"`), "safe single-quoted converts to double")

	// Quotes = Single.
	opts_sq := ir.DEFAULT_FORMAT_OPTIONS
	opts_sq.quotes = .Single
	out_sq := _assert_yaml_roundtrip(t, src, opts_sq, "quotes_single")
	defer delete(out_sq, context.allocator)

	testing.expect(t, strings.contains(out_sq, `bool_str: 'true'`), "safe double-quoted bool converts to single")
	testing.expect(t, strings.contains(out_sq, `int_str: '123'`), "safe double-quoted int converts to single")
	testing.expect(t, strings.contains(out_sq, `escaped_dq: "line1\nline2\t\"quoted\""`), "escaped double-quoted stays double")
	testing.expect(t, strings.contains(out_sq, `plain_dq: 'hello world'`), "safe double-quoted converts to single")
}

@(test)
test_flow_collections_and_wrapping :: proc(t: ^testing.T) {
	src := `short_seq: [  1,   2,   3 ]
short_map: {a: 1,   b: 2}
empty_seq: []
empty_map: {}
long_seq: [alpha_element, beta_element, gamma_element, delta_element, epsilon_element, zeta_element]
long_map: {first_property: "value_one", second_property: "value_two", third_property: "value_three"}
single_pair: [a: 1, b: 2]
flow_with_comments:
  [
    1, # first item
    # before second
    2
  ]
map_with_comments:
  {
    x: 10, # x coord
    # y comment
    y: 20
  }
`
	opts := ir.DEFAULT_FORMAT_OPTIONS
	opts.line_width = 60
	out := _assert_yaml_roundtrip(t, src, opts, "flow_collections")
	defer delete(out, context.allocator)

	testing.expect(t, strings.contains(out, "short_seq: [1, 2, 3]\n"), "compact flat flow sequence")
	testing.expect(t, strings.contains(out, "short_map: { a: 1, b: 2 }\n"), "spaced flat flow mapping")
	testing.expect(t, strings.contains(out, "empty_seq: []\n"), "empty flow sequence")
	testing.expect(t, strings.contains(out, "empty_map: {}\n"), "empty flow mapping")
	testing.expect(t, strings.contains(out, "long_seq:\n  [\n    alpha_element,\n"), "long flow sequence wraps cleanly per YAML 1.2 §7.4")
	testing.expect(t, strings.contains(out, "long_map:\n  {\n    first_property: \"value_one\",\n"), "long flow mapping wraps cleanly per YAML 1.2 §7.4")
	testing.expect(t, strings.contains(out, "    1, # first item\n"), "flow sequence trailing comment preserved")
	testing.expect(t, strings.contains(out, "    x: 10, # x coord\n"), "flow mapping trailing comment preserved")
}

@(test)
test_comments_and_mimir_fmt_ignore :: proc(t: ^testing.T) {
	src := `# File header comment
# Second header line

root: # inline on mapping key
  # Leading comment on child
  first: 1 # trailing on scalar
  # Indented trailing inside root

# Top-level section comment
second:
  # mimir-fmt-ignore
  matrix:   [  1,   2,   3  ] # keep me too
  normal:   [  4,   5,   6  ]
  # mimir-fmt-ignore
  custom_block:
    a:   {x: 1,   y: 2}
    b:   [  10,   20  ]

items:
  # mimir-fmt-ignore
  -   raw:   [  1,   2  ]
      extra:   "spaced"
  -   formatted:   [  3,   4  ]
  - # comment after dash
    nested: true
# Trailing EOF comment
`
	out := _assert_yaml_roundtrip(t, src, ir.DEFAULT_FORMAT_OPTIONS, "comments_and_ignore")
	defer delete(out, context.allocator)

	testing.expect(t, strings.contains(out, "# Top-level section comment\nsecond:\n"), "dedented comment stays at col 0")
	testing.expect(t, strings.contains(out, "  # Indented trailing inside root\n\n# Top-level section comment\n"), "indented trailing comment stays indented")
	testing.expect(t, strings.contains(out, "  # mimir-fmt-ignore\n  matrix:   [  1,   2,   3  ] # keep me too\n"), "ignored mapping entry stays verbatim")
	testing.expect(t, strings.contains(out, "  normal: [4, 5, 6]\n"), "non-ignored sibling gets formatted")
	testing.expect(t, strings.contains(out, "  custom_block:\n    a:   {x: 1,   y: 2}\n    b:   [  10,   20  ]\n"), "multiline ignored mapping entry preserved")
	testing.expect(t, strings.contains(out, "  -   raw:   [  1,   2  ]\n      extra:   \"spaced\"\n"), "ignored sequence item preserved")
	testing.expect(t, strings.contains(out, "  - formatted: [3, 4]\n"), "non-ignored sequence item formatted")
	testing.expect(t, strings.has_suffix(out, "# Trailing EOF comment\n"), "EOF comment preserved")
}

@(test)
test_tab_indent_style_forces_spaces_yaml12 :: proc(t: ^testing.T) {
	src := `services:
  api:
    image: nginx
    ports:
      - "80:80"
    env:
      - name: NODE_ENV
        value: production
    script: |
      echo hello
      if true; then
        echo nested
      fi
`
	opts := ir.DEFAULT_FORMAT_OPTIONS
	opts.indent_style = .Tab
	opts.indent_width = 2

	out := _assert_yaml_roundtrip(t, src, opts, "tab_style_forced_spaces_2")
	defer delete(out, context.allocator)
	testing.expect(t, !strings.contains_rune(out, '\t'), "YAML 1.2 output MUST NOT contain literal tab indentation")

	opts4 := opts
	opts4.indent_width = 4
	out4 := _assert_yaml_roundtrip(t, src, opts4, "tab_style_forced_spaces_4")
	defer delete(out4, context.allocator)
	testing.expect(t, !strings.contains_rune(out4, '\t'), "YAML 1.2 output with indent_width=4 MUST NOT contain literal tabs")
	testing.expect(t, strings.contains(out4, "services:\n    api:\n        image: nginx\n"), "indent_width=4 emits 4 spaces")
	testing.expect(t, strings.contains(out4, "        env:\n            - name: NODE_ENV\n              value: production\n"), "compact mapping aligns +2 under dash even at indent_width=4")
}

@(test)
test_syntax_error_safety_and_diags :: proc(t: ^testing.T) {
	bad_inputs := [?]string{
		"a: [1, 2\n",
		"a:\n\tb: 1\n",
		"key: \"unterminated\n",
		"%YAML 1.2\n%YAML 1.2\n---\na: 1\n",
		"a: *undefined_anchor\n",
	}

	for src, idx in bad_inputs {
		bag: diag.Diag_Bag
		testing.expect(t, diag.bag_init(&bag, {}, context.allocator) == .None, "bag_init")
		defer diag.bag_destroy(&bag)

		res := format_yaml(src, ir.DEFAULT_FORMAT_OPTIONS, nil, &bag, sp.Source_Id(idx + 1), context.allocator)
		testing.expectf(t, !res.ok, "bad input %d must return ok == false", idx)
		testing.expectf(t, res.skipped_syntax_error, "bad input %d must set skipped_syntax_error == true", idx)
		testing.expect_value(t, res.output, "")
		testing.expectf(t, len(bag.items) > 0, "bad input %d must propagate diagnostics to bag", idx)

		// Read every cloned diagnostic field after format_yaml destroyed its internal arena (ASan UAF check).
		for d in bag.items {
			testing.expect(t, yaml.is_yaml_diag_code(d.code), "diagnostic code should be in YAML bucket")
			testing.expect(t, len(d.tag) > 0, "cloned tag must be readable")
		}
	}
}

@(test)
test_edge_cases_empty_comment_only_and_allocators :: proc(t: ^testing.T) {
	// 1. Empty and whitespace-only inputs.
	{
		res := format_yaml("", ir.DEFAULT_FORMAT_OPTIONS, nil, nil, sp.SOURCE_ID_NONE, context.allocator)
		testing.expect(t, res.ok, "empty string ok")
		testing.expect_value(t, res.output, "")
		testing.expect(t, !res.changed, "empty string unchanged")

		res_ws := format_yaml("   \n\n  \n", ir.DEFAULT_FORMAT_OPTIONS, nil, nil, sp.SOURCE_ID_NONE, context.allocator)
		testing.expect(t, res_ws.ok, "whitespace-only ok")
		testing.expect_value(t, res_ws.output, "")
		testing.expect(t, res_ws.changed, "whitespace-only changed to empty")
	}

	// 2. Comment-only file.
	{
		src := "# only comments\n\n# second comment   \n"
		out := _assert_yaml_roundtrip(t, src, ir.DEFAULT_FORMAT_OPTIONS, "comment_only")
		defer delete(out, context.allocator)
		testing.expect_value(t, out, "# only comments\n\n# second comment\n")
	}

	// 3. Heap allocation mode (`out_arena == nil`).
	{
		src := "a:   1\nb:   [1,  2]\n"
		res := format_yaml(src, ir.DEFAULT_FORMAT_OPTIONS, nil, nil, sp.SOURCE_ID_FIRST, context.allocator)
		defer delete(res.output, context.allocator)
		testing.expect(t, res.ok, "heap alloc mode ok")
		testing.expect(t, res.changed, "heap alloc mode changed")
		testing.expect_value(t, res.output, "a: 1\nb: [1, 2]\n")
	}

	// 4. Explicit complex keys, indentless sequences, empty docs, and blank-line collapsing.
	{
		src := "? [1, 2]\n: complex_val\n\n\n\nitems:\n- a\n- b\n"
		out := _assert_yaml_roundtrip(t, src, ir.DEFAULT_FORMAT_OPTIONS, "complex_key_and_indentless")
		defer delete(out, context.allocator)
		testing.expect(t, strings.contains(out, "items:\n  - a\n  - b\n"), "indentless sequence normalized")
		testing.expect(t, !strings.contains(out, "\n\n\n"), "multiple blank lines collapsed to one")
	}

	// 5. Explicit-allocator proof: zero implicit context.allocator usage when out_arena & alloc are provided!
	{
		out_a := _make_test_arena(t)
		defer arena.destroy(&out_a)
		explicit_alloc := context.allocator

		saved := context.allocator
		context.allocator = runtime.panic_allocator()
		defer context.allocator = saved

		res := format_yaml("a: 1\nb: [2, 3]\n", ir.DEFAULT_FORMAT_OPTIONS, &out_a, nil, sp.SOURCE_ID_FIRST, explicit_alloc)
		testing.expect(t, res.ok, "must succeed with panic context.allocator")
		testing.expect_value(t, res.output, "a: 1\nb: [2, 3]\n")
	}
}

@(test)
test_adversarial_yaml12_corner_cases :: proc(t: ^testing.T) {
	// 1. `# mimir-fmt-ignore` at root entry 0 only ignores entry 0, NOT entry 1!
	{
		src := "# mimir-fmt-ignore\nfirst:   [  1,   2  ]\nsecond:   [  3,   4  ]\n"
		out := _assert_yaml_roundtrip(t, src, ir.DEFAULT_FORMAT_OPTIONS, "root_ignore_entry0")
		defer delete(out, context.allocator)
		testing.expect_value(t, out, "# mimir-fmt-ignore\nfirst:   [  1,   2  ]\nsecond: [3, 4]\n")
	}

	// 2. Comments on directives, `---`, `...`, and around empty docs.
	{
		src := `# pre-directive
%YAML 1.2 # yaml version
# between directive and start
--- # doc start
# before first key
a: 1 # inline
# before doc end
... # doc end
---
---
b: 2
# final eof comment
`
		out := _assert_yaml_roundtrip(t, src, ir.DEFAULT_FORMAT_OPTIONS, "doc_marker_comments")
		defer delete(out, context.allocator)
		testing.expect(t, strings.contains(out, "%YAML 1.2 # yaml version\n"), "directive trailing comment")
		testing.expect(t, strings.contains(out, "--- # doc start\n"), "doc start trailing comment")
		testing.expect(t, strings.contains(out, "... # doc end\n"), "doc end trailing comment")
	}

	// 3. Empty block scalars, multiline plain & quoted scalars, root block scalar, root sequence, root anchor.
	{
		cases := [?]struct {
			name: string,
			src:  string,
		}{
			{"empty_block_clip", "a: |\nb: 1\n"},
			{"empty_block_strip", "a: |-\nb: 1\n"},
			{"empty_block_keep_mid", "a: |+\n\n\nb: 1\n"},
			{"empty_block_keep_eof", "a: |+\n\n\n"},
			{"multiline_plain", "text: hello\n  world\n  again\n"},
			{"multiline_dq", "dq: \"first line\n  second line\"\n"},
			{"multiline_sq", "sq: 'first line\n  second line'\n"},
			{"root_block_scalar", "|\n  hello\n  world\n"},
			{"root_sequence", "- one\n- two\n- key: val\n  next: 2\n"},
			{"flow_implicit_nulls", "m1: { a, b }\nm2: { : val }\n"},
			{"empty_flow_with_comment", "s:\n  [\n    # empty seq comment\n  ]\nm:\n  {\n    # empty map comment\n  }\n"},
			{"nested_flow_wrap", "matrix: [[alpha_one, beta_two, gamma_three], [delta_four, epsilon_five, zeta_six]]\n"},
			{"compact_seq_with_long_flow", "- matrix: [alpha_very_long_name, beta_very_long_name, gamma_very_long_name]\n  run: |2\n      leading\n    normal\n"},
			{"crlf_input", "a: 1\r\nb:\r\n  c: \"hello\"\r\n"},
			{"implicit_null_values", "empty_val:\nexplicit_null: null\ntilde_null: ~\n"},
		}

		for tc in cases {
			opts := ir.DEFAULT_FORMAT_OPTIONS
			opts.line_width = 45
			out := _assert_yaml_roundtrip(t, tc.src, opts, tc.name)
			delete(out, context.allocator)
		}

		// Non-cyclic root anchor with sibling scalar anchor.
		out_anc := _assert_yaml_roundtrip(t, "&root\na: &x 1\nb: *x\n", ir.DEFAULT_FORMAT_OPTIONS, "root_anchor_valid")
		defer delete(out_anc, context.allocator)
		testing.expect(t, strings.contains(out_anc, "&root\na: &x 1\nb: *x\n"), "root anchor stays on own line")
	}

	// 4. Full options matrix idempotency & semantic round-trip sweep.
	{
		fixtures := [?]string{
			"name: demo\nlist:\n  - a: 1\n    b: 'two'\n    c: [1, 2, 3]\n  - a: \"true\"\n    d: |\n      line 1\n      line 2\n",
			"---\n# doc 1\nkey: { x: '1', y: \"2\", z: [a, b, c, d, e, f, g, h] }\n...\n---\nitems:\n  - name: first\n    desc: >-\n      wrapped\n      text\n",
		}
		opt_matrix := [?]ir.Format_Options{
			{line_width = 40, indent_width = 2, indent_style = .Space, quotes = .Double},
			{line_width = 40, indent_width = 4, indent_style = .Tab, quotes = .Single},
			{line_width = 80, indent_width = 2, indent_style = .Tab, quotes = .Single},
			{line_width = 100, indent_width = 3, indent_style = .Space, quotes = .Double},
		}
		for fix, fi in fixtures {
			for opt, oi in opt_matrix {
				_ = fi
				_ = oi
				out := _assert_yaml_roundtrip(t, fix, opt, "options_matrix")
				testing.expect(t, !strings.contains_rune(out, '\t'), "matrix output must never contain tab indentation")
				delete(out, context.allocator)
			}
		}
	}
}
