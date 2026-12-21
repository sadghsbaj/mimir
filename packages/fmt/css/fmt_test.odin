#+vet explicit-allocators
package fmt_css

import "core:mem"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import css_ast "mimir_css:ast"
import css_parser "mimir_css:parser"
import css_syntax "mimir_css:syntax"
import ir "mimir_fmt:ir"

@(private = "file")
_expect_fmt :: proc(
	t: ^testing.T,
	input: string,
	expected: string,
	opts: ir.Format_Options = ir.DEFAULT_FORMAT_OPTIONS,
	loc := #caller_location,
) {
	res := format_css(input, opts = opts, alloc = context.allocator)
	defer delete(res.output, context.allocator)
	testing.expect(t, res.ok, "expected format_css ok = true", loc = loc)
	testing.expect(t, !res.skipped_syntax_error, "expected skipped_syntax_error = false", loc = loc)
	testing.expect_value(t, res.comments_out, res.comments_in, loc = loc)
	testing.expect_value(t, res.output, expected, loc = loc)

	// Always verify idempotency on every test case.
	res2 := format_css(res.output, opts = opts, alloc = context.allocator)
	defer delete(res2.output, context.allocator)
	testing.expect(t, res2.ok, "expected second pass ok = true", loc = loc)
	testing.expect_value(t, res2.output, res.output, loc = loc)
	testing.expect(t, !res2.changed, "expected second pass changed = false", loc = loc)
}

@(test)
test_basic_rules_and_declarations :: proc(t: ^testing.T) {
	_expect_fmt(
		t,
		"body{margin:0;padding:1rem   2rem;color:red!IMPORTANT}\n.empty{}\n",
		"body {\n  margin: 0;\n  padding: 1rem 2rem;\n  color: red !important;\n}\n\n.empty {}\n",
	)

	// Empty and whitespace-only stylesheets produce empty output.
	_expect_fmt(t, "", "")
	_expect_fmt(t, "   \n\t\n  ", "")
}

@(test)
test_blank_line_rules :: proc(t: ^testing.T) {
	// Consecutive @import / @layer statements stay compact unless source has a blank line;
	// top-level rules get a blank line between them; >1 blank lines collapse to 1.
	input := `@charset "UTF-8";
@import "reset.css";
@import "tokens.css";
@layer reset, base, components;
@layer utilities;
.a {
  color: red;



  background: blue;
}
.b {
  display: block;
}
`
	expected := `@charset "UTF-8";
@import "reset.css";
@import "tokens.css";
@layer reset, base, components;
@layer utilities;

.a {
  color: red;

  background: blue;
}

.b {
  display: block;
}
`
	_expect_fmt(t, input, expected)
}

@(test)
test_css_nesting_and_interleaved_declarations :: proc(t: ^testing.T) {
	input := `.card{padding:1rem;&:hover{color:blue}& > .title{font-weight:700}background:white;&__footer{margin-top:8px}&--active{border-color:green}@media (min-width:768px){padding:2rem}}`
	expected := `.card {
  padding: 1rem;
  &:hover {
    color: blue;
  }
  & > .title {
    font-weight: 700;
  }
  background: white;
  &__footer {
    margin-top: 8px;
  }
  &--active {
    border-color: green;
  }
  @media (min-width: 768px) {
    padding: 2rem;
  }
}
`
	_expect_fmt(t, input, expected)
}

@(test)
test_selectors_combinators_pseudos_and_wrapping :: proc(t: ^testing.T) {
	input := `a>b+c~d e{color:red}
div:is(.alpha,.beta):where(#x):has(> img[alt='hero' i]){display:grid}
:global(.btn):deep(.icon){opacity:1}
li:nth-child(2n + 1 of .visible){font-weight:600}
svg|a[xlink|href^="https://"]{fill:currentColor}
`
	expected := `a > b + c ~ d e {
  color: red;
}

div:is(.alpha, .beta):where(#x):has(> img[alt="hero" i]) {
  display: grid;
}

:global(.btn):deep(.icon) {
  opacity: 1;
}

li:nth-child(2n+1 of .visible) {
  font-weight: 600;
}

svg|a[xlink|href^="https://"] {
  fill: currentColor;
}
`
	_expect_fmt(t, input, expected)

	// Long selector list wraps one per line when exceeding line_width.
	opts := ir.DEFAULT_FORMAT_OPTIONS
	opts.line_width = 40
	_expect_fmt(
		t,
		".header-navigation-primary, .header-navigation-secondary, .footer-links { color: inherit; }",
		".header-navigation-primary,\n.header-navigation-secondary,\n.footer-links {\n  color: inherit;\n}\n",
		opts = opts,
	)
}

@(test)
test_selector_list_policy_and_rule_multiline :: proc(t: ^testing.T) {
	// 1. Short selector lists fitting within line_width stay on a single line;
	//    1-property non-empty rules ALWAYS format multi-line; empty rules stay compact unless commented.
	_expect_fmt(
		t,
		`*, *::before, *::after { box-sizing: border-box; }
button, input, select { font: inherit; }
.task-input, .priority-select { border-radius: 6px; }
button { cursor: pointer; }
a { color: inherit }
.empty {   }
.empty-comment { /* keep */ }
`,
		`*, *::before, *::after {
  box-sizing: border-box;
}

button, input, select {
  font: inherit;
}

.task-input, .priority-select {
  border-radius: 6px;
}

button {
  cursor: pointer;
}

a {
  color: inherit;
}

.empty {}

.empty-comment {
  /* keep */
}
`,
	)

	// 2. Long selector list exceeding default line_width (80) breaks symmetrically 1 selector per line.
	_expect_fmt(
		t,
		".task-list > .task-item:hover, .task-list > .task-item:focus-within, .task-list > .task-item.is-editing { background: var(--surface); }\n",
		".task-list > .task-item:hover,\n.task-list > .task-item:focus-within,\n.task-list > .task-item.is-editing {\n  background: var(--surface);\n}\n",
	)

	// 3. Anti-greedy check: 4 short selectors exceeding line_width MUST break 1 per line (never 2 + 2).
	opts40 := ir.DEFAULT_FORMAT_OPTIONS
	opts40.line_width = 40
	_expect_fmt(
		t,
		".alpha-item, .beta-item, .gamma-item, .delta-item { color: red; }\n",
		".alpha-item,\n.beta-item,\n.gamma-item,\n.delta-item {\n  color: red;\n}\n",
		opts = opts40,
	)

	// Exact line_width boundary including ` {`: 40 chars fits on 1 line, 41 chars breaks symmetrically.
	// len(".selector-aaa, .selector-bbb, .sel-ccc {") == 40
	_expect_fmt(
		t,
		".selector-aaa, .selector-bbb, .sel-ccc { color: red; }\n",
		".selector-aaa, .selector-bbb, .sel-ccc {\n  color: red;\n}\n",
		opts = opts40,
	)
	// len(".selector-aaa, .selector-bbb, .sel-cccd {") == 41
	_expect_fmt(
		t,
		".selector-aaa, .selector-bbb, .sel-cccd { color: red; }\n",
		".selector-aaa,\n.selector-bbb,\n.sel-cccd {\n  color: red;\n}\n",
		opts = opts40,
	)

	// 4. Nested CSS rules & functional pseudo-class selector arguments (:is, :where, :not, :has).
	_expect_fmt(
		t,
		`.panel {
  .btn, .link { color: inherit; }
  .alpha-item, .beta-item, .gamma-item, .delta-item { opacity: 1; }
  &:is(.a, .b):where(.c, .d) { display: flex; }
  &:not(.first-long-state, .second-long-state, .third-long-state) { display: none; }
  &:has(> .child-one, > .child-two, > .child-three) { gap: 8px; }
}
`,
		`.panel {
  .btn, .link {
    color: inherit;
  }
  .alpha-item,
  .beta-item,
  .gamma-item,
  .delta-item {
    opacity: 1;
  }
  &:is(.a, .b):where(.c, .d) {
    display: flex;
  }
  &:not(
    .first-long-state,
    .second-long-state,
    .third-long-state
  ) {
    display: none;
  }
  &:has(
    > .child-one,
    > .child-two,
    > .child-three
  ) {
    gap: 8px;
  }
}
`,
		opts = opts40,
	)

	// 5. Comments between selectors in a selector list:
	//    - Inline comment stays attached after `,` (flat when fitting, broken after comment when overflowing).
	//    - Own-line comment above a selector stays on its own line above that selector and expands the list symmetrically.
	_expect_fmt(
		t,
		`.a, /* inline */ .b { color: red; }
.a /* before comma */, .b { color: blue; }
.alpha,
/* note for beta */
.beta, .gamma { color: green; }
.task-list > .task-item:hover,
/* focus state */
.task-list > .task-item:focus-within,
/* editing state */
.task-list > .task-item.is-editing { background: var(--surface); }
`,
		`.a, /* inline */ .b {
  color: red;
}

.a /* before comma */, .b {
  color: blue;
}

.alpha,
/* note for beta */
.beta,
.gamma {
  color: green;
}

.task-list > .task-item:hover,
/* focus state */
.task-list > .task-item:focus-within,
/* editing state */
.task-list > .task-item.is-editing {
  background: var(--surface);
}
`,
	)

	_expect_fmt(
		t,
		".alpha-item, /* c1 */ .beta-item, .gamma-item { color: red; }\n",
		".alpha-item, /* c1 */\n.beta-item,\n.gamma-item {\n  color: red;\n}\n",
		opts = opts40,
	)

	// Line comments between selectors under `.Allow_Line_Comments`: trailing vs own-line both preserved & idempotent.
	line_sel_src := ".alpha, // after alpha\n// before beta\n.beta,\n.gamma {\n  color: red;\n}\n"
	res1 := format_css_with_dialects(
		line_sel_src,
		ir.DEFAULT_FORMAT_OPTIONS,
		DEFAULT_CSS_DIALECTS + {.Allow_Line_Comments},
		alloc = context.allocator,
	)
	defer delete(res1.output, context.allocator)
	testing.expect(t, res1.ok, "expected ok for line comments in selector list")
	testing.expect_value(t, res1.comments_in, u32(2))
	testing.expect_value(t, res1.comments_out, u32(2))
	testing.expect_value(t, res1.output, line_sel_src)

	res2 := format_css_with_dialects(
		res1.output,
		ir.DEFAULT_FORMAT_OPTIONS,
		DEFAULT_CSS_DIALECTS + {.Allow_Line_Comments},
		alloc = context.allocator,
	)
	defer delete(res2.output, context.allocator)
	testing.expect(t, res2.ok, "expected idempotent second pass for line comments in selector list")
	testing.expect_value(t, res2.output, res1.output)
	testing.expect(t, !res2.changed, "expected changed = false on second pass")
}

@(test)
test_custom_properties_and_values :: proc(t: ^testing.T) {
	// Custom properties: `--empty: ;` space toggle MUST be preserved, token gluing preserved.
	input := `:root {
  --empty: ;
  --tight:;
  --primary: #3b82f6;
  --concat: var(--a)var(--b);
  --expr: calc(100% - 2rem);
  --quoted: 'keep-single';
  --imp: 1 !important;
}
.box {
  width: calc(100%   -   16px);
  height: calc((100vh - 4rem) / 2);
  font: 16px/1.5 'Inter', system-ui, sans-serif;
  color: oklch(0.7 0.15 240 / 0.8);
  background: rgb(255 0 0 / 50%);
  background-image: url('hero.png');
  content: "it's ok";
  --fallback-test: var(--missing,);
  grid-template-columns: [main-start] 1fr [main-end];
  grid-template-areas: "header header" "main aside";
}
`
	expected := `:root {
  --empty: ;
  --tight:;
  --primary: #3b82f6;
  --concat: var(--a)var(--b);
  --expr: calc(100% - 2rem);
  --quoted: 'keep-single';
  --imp: 1 !important;
}

.box {
  width: calc(100% - 16px);
  height: calc((100vh - 4rem) / 2);
  font: 16px/1.5 "Inter", system-ui, sans-serif;
  color: oklch(0.7 0.15 240 / 0.8);
  background: rgb(255 0 0 / 50%);
  background-image: url("hero.png");
  content: "it's ok";
  --fallback-test: var(--missing,);
  grid-template-columns: [main-start] 1fr [main-end];
  grid-template-areas: "header header" "main aside";
}
`
	_expect_fmt(t, input, expected)

	// Single quotes option: safe strings switch to single quotes, `"it's ok"` stays double, `@charset` stays double!
	single_opts := ir.DEFAULT_FORMAT_OPTIONS
	single_opts.quotes = .Single
	_expect_fmt(
		t,
		`@charset "UTF-8";
@import "base.css";
a[data-x="foo"] {
  content: "hello";
  font-family: "it's ok";
  background: url("a.png");
}
`,
		`@charset "UTF-8";
@import 'base.css';

a[data-x='foo'] {
  content: 'hello';
  font-family: "it's ok";
  background: url('a.png');
}
`,
		opts = single_opts,
	)
}

@(test)
test_modern_at_rules_and_wrapping :: proc(t: ^testing.T) {
	input := `@layer reset, base;
@layer base {
  body { margin: 0 }
}
@property --angle {
  syntax: '<angle>';
  inherits: false;
  initial-value: 0deg;
}
@keyframes spin {
  from { transform: rotate(0deg) }
  50% { transform: rotate(180deg) }
  to { transform: rotate(360deg) }
}
@keyframes reveal {
  entry 0% { opacity: 0 }
  scroll 50% { opacity: 1 }
}
@supports ((display: grid) and (gap: 1rem)) or selector(:has(> img)) {
  .grid { display: grid; gap: 1rem }
}
@supports not ((display: grid) and (subgrid: true)) {
  .grid { display: flex }
}
@container sidebar (inline-size >= 30cqi) and style(--theme: dark) {
  .item { color: white }
}
@container scroll-state(stuck: top) {
  .nav { box-shadow: 0 2px 8px rgb(0 0 0 / 0.2) }
}
@scope (.card) to (.slot) {
  p { margin: 0 }
}
@starting-style {
  .modal { opacity: 0 }
}
@font-face {
  font-family: 'Inter';
  src: url(inter.woff2) format('woff2');
  unicode-range: U+0025-00FF, U+4??;
}
`
	expected := `@layer reset, base;

@layer base {
  body {
    margin: 0;
  }
}

@property --angle {
  syntax: "<angle>";
  inherits: false;
  initial-value: 0deg;
}

@keyframes spin {
  from {
    transform: rotate(0deg);
  }
  50% {
    transform: rotate(180deg);
  }
  to {
    transform: rotate(360deg);
  }
}

@keyframes reveal {
  entry 0% {
    opacity: 0;
  }
  scroll 50% {
    opacity: 1;
  }
}

@supports ((display: grid) and (gap: 1rem)) or selector(:has(> img)) {
  .grid {
    display: grid;
    gap: 1rem;
  }
}

@supports not ((display: grid) and (subgrid: true)) {
  .grid {
    display: flex;
  }
}

@container sidebar (inline-size >= 30cqi) and style(--theme: dark) {
  .item {
    color: white;
  }
}

@container scroll-state(stuck: top) {
  .nav {
    box-shadow: 0 2px 8px rgb(0 0 0 / 0.2);
  }
}

@scope (.card) to (.slot) {
  p {
    margin: 0;
  }
}

@starting-style {
  .modal {
    opacity: 0;
  }
}

@font-face {
  font-family: "Inter";
  src: url(inter.woff2) format("woff2");
  unicode-range: U+0025-00FF, U+4??;
}
`
	_expect_fmt(t, input, expected)

	// Narrow line_width wraps long @media / @supports / @container preludes cleanly.
	narrow := ir.DEFAULT_FORMAT_OPTIONS
	narrow.line_width = 45
	_expect_fmt(
		t,
		`@media screen and (min-width: 768px) and (max-width: 1200px) { .a { color: red; } }`,
		"@media screen\n  and (min-width: 768px)\n  and (max-width: 1200px) {\n  .a {\n    color: red;\n  }\n}\n",
		opts = narrow,
	)
}

@(test)
test_tailwind_v4_at_rules :: proc(t: ^testing.T) {
	input := `@import "tailwindcss";
@plugin "@tailwindcss/typography";
@custom-variant dark (&:where(.dark, .dark *));
@theme {
  --color-*: initial;
  --color-brand: oklch(0.65 0.2 260);
  --font-display: "Satoshi", sans-serif;
}
@utility tab-* {
  tab-size: --value(integer);
}
.btn {
  @apply bg-[#fff]/50 hover:text-sm font-semibold;
  color: var(--color-brand);
}
`
	expected := `@import "tailwindcss";
@plugin "@tailwindcss/typography";
@custom-variant dark (&:where(.dark, .dark *));

@theme {
  --color-*: initial;
  --color-brand: oklch(0.65 0.2 260);
  --font-display: "Satoshi", sans-serif;
}

@utility tab-* {
  tab-size: --value(integer);
}

.btn {
  @apply bg-[#fff]/50 hover:text-sm font-semibold;
  color: var(--color-brand);
}
`
	_expect_fmt(t, input, expected)
}

@(test)
test_comments_and_ignore_directives :: proc(t: ^testing.T) {
	input := `/* file header */
.empty {
  /* dangling inside empty rule */
}

/* leading rule comment */
.card { /* open brace comment */
  /* leading decl */
  color: red; /* trailing decl */
  /* mimir-fmt-ignore */
  margin:   1px   2px   3px   4px;
  padding: 8px;
  /* trailing inside block */
}

/* mimir-fmt-ignore */
.verbatim   {   /* inner comment */  color:red;  background:blue }

/* eof comment */
`
	expected := `/* file header */
.empty {
  /* dangling inside empty rule */
}

/* leading rule comment */
.card { /* open brace comment */
  /* leading decl */
  color: red; /* trailing decl */
  /* mimir-fmt-ignore */
  margin:   1px   2px   3px   4px;
  padding: 8px;
  /* trailing inside block */
}

/* mimir-fmt-ignore */
.verbatim   {   /* inner comment */  color:red;  background:blue }

/* eof comment */
`
	_expect_fmt(t, input, expected)

	// Comment-only stylesheet preserves all comments.
	_expect_fmt(t, "/* a */\n\n/* b */\n", "/* a */\n\n/* b */\n")

	// Line comments when `.Allow_Line_Comments` dialect is enabled.
	line_src := "// top note\n.a, // first\n.b // before brace\n{\n  color: red; // inline\n}\n\n.empty {\n  // dangling\n}\n\n// eof\n"
	res := format_css_with_dialects(
		line_src,
		ir.DEFAULT_FORMAT_OPTIONS,
		DEFAULT_CSS_DIALECTS + {.Allow_Line_Comments},
		alloc = context.allocator,
	)
	defer delete(res.output, context.allocator)
	testing.expect(t, res.ok, "expected ok with line comments")
	testing.expect_value(t, res.comments_in, u32(6))
	testing.expect_value(t, res.comments_out, u32(6))
	testing.expect_value(t, res.output, line_src)

	// Idempotency with line comments.
	res2 := format_css_with_dialects(
		res.output,
		ir.DEFAULT_FORMAT_OPTIONS,
		DEFAULT_CSS_DIALECTS + {.Allow_Line_Comments},
		alloc = context.allocator,
	)
	defer delete(res2.output, context.allocator)
	testing.expect(t, res2.ok, "expected second pass ok with line comments")
	testing.expect_value(t, res2.output, res.output)
}

@(test)
test_compound_vs_descendant_comments_and_crlf :: proc(t: ^testing.T) {
	// Compound selector with comment MUST stay compound (no spaces inserted around comment).
	_expect_fmt(t, ".a/*c*/.b{color:red}", ".a/*c*/.b {\n  color: red;\n}\n")
	// Descendant selector with comment stays descendant.
	_expect_fmt(t, ".a /*c*/ .b{color:red}", ".a /*c*/ .b {\n  color: red;\n}\n")

	// CRLF line endings normalize cleanly to LF (including inside multiline comments & ignore blocks).
	_expect_fmt(
		t,
		"/* line 1\r\n * line 2\r\n */\r\n/* mimir-fmt-ignore */\r\n.raw {\r\n  a:  1;\r\n}\r\n.b { color: red; }\r\n",
		"/* line 1\n * line 2\n */\n/* mimir-fmt-ignore */\n.raw {\n  a:  1;\n}\n\n.b {\n  color: red;\n}\n",
	)
}

@(test)
test_extended_at_rules_and_custom_prop_edges :: proc(t: ^testing.T) {
	input := `@namespace svg "http://www.w3.org/2000/svg";
@custom-media --narrow (width <= 600px);
@custom-media --always true;
@position-try --flip-top {
  top: anchor(bottom);
}
@view-transition {
  navigation: auto;
}
@color-profile --srgb-linear {
  src: url(srgb.icc);
}
@font-palette-values --brand-palette {
  font-family: 'Bungee';
  base-palette: 1;
}
@font-feature-values 'Inter' {
  @stylistic {
    alt: 1;
  }
}
@viewport {
  width: device-width;
}
@document url-prefix("https://example.com/") {
  body { color: black; }
}
:root {
  --empty-imp: !important;
  --obj: { a: 1; b: 2 };
  --url: https://example.com/a/b;
}
`
	expected := `@namespace svg "http://www.w3.org/2000/svg";
@custom-media --narrow (width <= 600px);
@custom-media --always true;

@position-try --flip-top {
  top: anchor(bottom);
}

@view-transition {
  navigation: auto;
}

@color-profile --srgb-linear {
  src: url(srgb.icc);
}

@font-palette-values --brand-palette {
  font-family: "Bungee";
  base-palette: 1;
}

@font-feature-values "Inter" {
  @stylistic {
    alt: 1;
  }
}

@viewport {
  width: device-width;
}

@document url-prefix("https://example.com/") {
  body {
    color: black;
  }
}

:root {
  --empty-imp: !important;
  --obj: { a: 1; b: 2 };
  --url: https://example.com/a/b;
}
`
	_expect_fmt(t, input, expected)
}

@(test)
test_syntax_error_safety_and_diags_cloning :: proc(t: ^testing.T) {
	bag: diag.Diag_Bag
	err := diag.bag_init(&bag, {}, context.allocator)
	testing.expect_value(t, err, mem.Allocator_Error.None)
	defer diag.bag_destroy(&bag)

	bad_css := ".broken { color: red; \n @media ("
	res := format_css(bad_css, ir.DEFAULT_FORMAT_OPTIONS, diags = &bag, source_id = sp.Source_Id(7), alloc = context.allocator)
	defer delete(res.output, context.allocator)

	testing.expect(t, !res.ok, "expected ok = false on syntax error")
	testing.expect(t, res.skipped_syntax_error, "expected skipped_syntax_error = true")
	testing.expect_value(t, res.output, "")
	testing.expect(t, len(bag.items) > 0, "expected diagnostics cloned into caller bag")

	// Ensure cloned diagnostic strings remain readable after format_css destroyed its scratch arena.
	for d in bag.items {
		testing.expect(t, len(d.tag) > 0, "expected non-empty cloned diagnostic tag")
	}
}

@(test)
test_out_arena_allocation_contract :: proc(t: ^testing.T) {
	out_a: arena.Arena
	init_err := arena.init(&out_a, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 1 * mem.Megabyte,
		commit_size  = 64 * mem.Kilobyte,
	})
	testing.expect(t, init_err == nil, "expected arena init ok")
	defer arena.destroy(&out_a)

	res := format_css("a{color:red}", ir.DEFAULT_FORMAT_OPTIONS, out_arena = &out_a, alloc = {})
	testing.expect(t, res.ok, "expected ok with out_arena and zero heap alloc")
	testing.expect_value(t, res.output, "a {\n  color: red;\n}\n")
	testing.expect(t, res.changed, "expected changed = true")
}

// =============================================================================
// Automated Invariant Harness (Fixtures x Option Matrix)
// =============================================================================

@(private = "file")
_Ast_Signature :: struct {
	top_items:   int,
	style_rules: int,
	at_rules:    int,
	decls:       int,
	important:   int,
	selectors:   int,
	comments:    int,
	decl_names:  [dynamic]string,
}

@(private = "file")
_collect_signature :: proc(sheet: ^css_ast.Stylesheet, alloc: mem.Allocator) -> _Ast_Signature {
	sig := _Ast_Signature{
		comments = len(sheet.comments),
	}
	sig.decl_names.allocator = alloc
	_walk_sig_items(&sig, sheet.items, is_top = true)
	return sig
}

@(private = "file")
_walk_sig_decls :: proc(sig: ^_Ast_Signature, decls: []^css_ast.Declaration) {
	for d in decls {
		if d == nil {
			continue
		}
		sig.decls += 1
		if .Is_Important in d.flags {
			sig.important += 1
		}
		_, _ = append(&sig.decl_names, d.name)
	}
}

@(private = "file")
_walk_sig_items :: proc(sig: ^_Ast_Signature, items: []css_ast.Block_Item, is_top: bool) {
	for item in items {
		if _, is_empty := item.(^css_ast.Empty_Stmt); is_empty {
			continue
		}
		if is_top {
			sig.top_items += 1
		}
		switch n in item {
		case ^css_ast.Declaration:
			if n != nil {
				sig.decls += 1
				if .Is_Important in n.flags {
					sig.important += 1
				}
				_, _ = append(&sig.decl_names, n.name)
			}
		case ^css_ast.Nested_Declarations:
			if n != nil {
				_walk_sig_decls(sig, n.declarations)
			}
		case ^css_ast.Style_Rule:
			if n != nil {
				sig.style_rules += 1
				sig.selectors += len(n.selectors)
				_walk_sig_items(sig, n.items, is_top = false)
			}
		case ^css_ast.Media_Rule:
			if n != nil {
				sig.at_rules += 1
				_walk_sig_items(sig, n.items, is_top = false)
			}
		case ^css_ast.Supports_Rule:
			if n != nil {
				sig.at_rules += 1
				_walk_sig_items(sig, n.items, is_top = false)
			}
		case ^css_ast.Container_Rule:
			if n != nil {
				sig.at_rules += 1
				_walk_sig_items(sig, n.items, is_top = false)
			}
		case ^css_ast.Scope_Rule:
			if n != nil {
				sig.at_rules += 1
				_walk_sig_items(sig, n.items, is_top = false)
			}
		case ^css_ast.Starting_Style_Rule:
			if n != nil {
				sig.at_rules += 1
				_walk_sig_items(sig, n.items, is_top = false)
			}
		case ^css_ast.Layer_Block_Rule:
			if n != nil {
				sig.at_rules += 1
				_walk_sig_items(sig, n.items, is_top = false)
			}
		case ^css_ast.Document_Rule:
			if n != nil {
				sig.at_rules += 1
				_walk_sig_items(sig, n.items, is_top = false)
			}
		case ^css_ast.Keyframes_Rule:
			if n != nil {
				sig.at_rules += 1
				for kb in n.blocks {
					_walk_sig_decls(sig, kb.declarations)
				}
			}
		case ^css_ast.Property_Rule:
			if n != nil {
				sig.at_rules += 1
				_walk_sig_decls(sig, n.declarations)
			}
		case ^css_ast.Position_Try_Rule:
			if n != nil {
				sig.at_rules += 1
				_walk_sig_decls(sig, n.declarations)
			}
		case ^css_ast.View_Transition_Rule:
			if n != nil {
				sig.at_rules += 1
				_walk_sig_decls(sig, n.declarations)
			}
		case ^css_ast.Font_Face_Rule:
			if n != nil {
				sig.at_rules += 1
				_walk_sig_decls(sig, n.declarations)
			}
		case ^css_ast.Counter_Style_Rule:
			if n != nil {
				sig.at_rules += 1
				_walk_sig_decls(sig, n.declarations)
			}
		case ^css_ast.Color_Profile_Rule:
			if n != nil {
				sig.at_rules += 1
				_walk_sig_decls(sig, n.declarations)
			}
		case ^css_ast.Font_Palette_Values_Rule:
			if n != nil {
				sig.at_rules += 1
				_walk_sig_decls(sig, n.declarations)
			}
		case ^css_ast.Font_Feature_Values_Rule:
			if n != nil {
				sig.at_rules += 1
				_walk_sig_items(sig, n.items, is_top = false)
			}
		case ^css_ast.Font_Feature_Block_Rule:
			if n != nil {
				sig.at_rules += 1
				_walk_sig_decls(sig, n.declarations)
			}
		case ^css_ast.Page_Rule:
			if n != nil {
				sig.at_rules += 1
				_walk_sig_items(sig, n.items, is_top = false)
			}
		case ^css_ast.Page_Margin_Rule:
			if n != nil {
				sig.at_rules += 1
				_walk_sig_items(sig, n.items, is_top = false)
			}
		case ^css_ast.Viewport_Rule:
			if n != nil {
				sig.at_rules += 1
				_walk_sig_decls(sig, n.declarations)
			}
		case ^css_ast.Function_Rule:
			if n != nil {
				sig.at_rules += 1
				_walk_sig_items(sig, n.items, is_top = false)
			}
		case ^css_ast.Tailwind_At_Rule:
			if n != nil {
				sig.at_rules += 1
				_walk_sig_items(sig, n.items, is_top = false)
			}
		case ^css_ast.Unknown_At_Rule:
			if n != nil {
				sig.at_rules += 1
				_walk_sig_items(sig, n.items, is_top = false)
			}
		case ^css_ast.Layer_Statement_Rule,
		     ^css_ast.Import_Rule,
		     ^css_ast.Namespace_Rule,
		     ^css_ast.Charset_Rule,
		     ^css_ast.Custom_Media_Rule,
		     ^css_ast.Css_Module_Value_Rule:
			sig.at_rules += 1
		case ^css_ast.Empty_Stmt,
		     ^css_ast.Bogus_Rule,
		     ^css_ast.Bogus_Decl,
		     ^css_ast.Bogus_At_Rule:
		}
	}
}

@(private = "file")
_parse_for_verify :: proc(a: ^arena.Arena, src: string) -> css_parser.Parse_Result {
	sf, _ := source.from_string(sp.SOURCE_ID_NONE, "<verify.css>", src, {})
	opts := css_parser.Css_Parse_Options{
		source_opts     = css_syntax.Css_Source_Options{
			embedding = .Stylesheet,
			dialects  = DEFAULT_CSS_DIALECTS,
		},
		attach_comments = true,
	}
	return css_parser.parse(a, &sf, nil, opts)
}

@(test)
test_invariant_harness_matrix :: proc(t: ^testing.T) {
	fixtures := [?]struct {
		name: string,
		src:  string,
	}{
		{
			"modern_layers_nesting",
			`@charset "UTF-8";
@import "reset.css" layer(reset);
@import url('theme.css') layer(theme) supports(display: grid) screen and (min-width: 640px);
@layer reset, base, theme, components;
@layer components {
  .card, .panel, .dialog-container-wrapper {
    --empty: ;
    --gap: 1rem;
    padding: calc(var(--gap) + 8px);
    background: linear-gradient(135deg, oklch(0.7 0.15 240) 0%, oklch(0.6 0.2 280) 50%, oklch(0.5 0.25 320) 100%);
    box-shadow: 0 1px 3px rgb(0 0 0 / 0.1), 0 4px 6px rgb(0 0 0 / 0.1), 0 10px 15px rgb(0 0 0 / 0.1);
    &:hover > .title {
      color: var(--accent, #2563eb) !important;
    }
    border-radius: 12px;
  }
}
`,
		},
		{
			"conditionals_and_queries",
			`@media screen and (min-width: 768px) and (max-width: 1280px), print and (orientation: landscape) {
  .layout { display: grid; grid-template-columns: [start] 1fr [mid] 2fr [end]; }
}
@supports ((display: grid) and (gap: 1rem)) or selector(:has(> img[alt='photo'])) {
  .gallery { display: grid; }
}
@supports not ((display: subgrid) or (container-type: inline-size)) {
  .fallback { display: flex; }
}
@container main (inline-size >= 40cqi) and (style(--density: compact) or style(--gap > 1em)) {
  .row { padding: 4px; }
}
@container scroll-state(stuck: top) and anchored(fallback: flip-block) {
  .sticky-pop { opacity: 0.95; }
}
`,
		},
		{
			"selectors_svelte_vue_modules",
			`@value primary: #0ea5e9;
.root :global(.btn):not(:disabled):is(.primary, .secondary, .tertiary-long-button-variant) {
  composes: base from './base.module.css';
  color: primary;
}
.wrapper :deep(.inner) > span + a ~ em {
  font: 14px/1.4 'JetBrains Mono', monospace;
}
ul > li:nth-child(3n+2 of .active, .selected) {
  content: "item's label";
}
`,
		},
		{
			"tailwind_v4_full",
			`@import "tailwindcss";
@source "../src/**/*.svelte";
@plugin "@tailwindcss/forms";
@custom-variant dark (&:where(.dark, .dark *));
@theme {
  --color-*: initial;
  --color-primary: oklch(0.62 0.21 255);
  --spacing-card: 1.5rem;
}
@utility content-auto {
  content-visibility: auto;
}
.hero {
  @apply flex items-center gap-4 bg-[#0f172a]/90 hover:text-white;
  min-height: calc(100dvh - 4rem);
}
`,
		},
		{
			"keyframes_property_scope_function",
			`@property --progress {
  syntax: '<percentage>';
  inherits: true;
  initial-value: 0%;
}
@function --fluid(--min <length>: 1rem, --max <length>: 2rem) returns <length> {
  result: clamp(var(--min), 4vw, var(--max));
}
@keyframes slide {
  from, 0% { transform: translateX(0); }
  entry 25% { opacity: 0.5; }
  to { transform: translateX(100%); }
}
@scope (.article, .post) to (.footnotes, .aside) {
  p { line-height: 1.6; }
}
@starting-style {
  dialog[open] { opacity: 0; }
}
`,
		},
		{
			"comments_everywhere_and_ignore",
			`/* top banner */
/* second banner */
.a /* before brace */ { /* open */
  /* before prop */
  color: /* before val */ red /* before imp */ !important; /* after decl */
  /* mimir-fmt-ignore */
  border:   1px    solid    #000;
  width: calc(100% /* c1 */ - /* c2 */ 2rem);
  /* tail */
}
.empty-with-comment {
  /* keep me */
}
/* mimir-fmt-ignore */
.keep-raw  >  span { /* inner */ padding:1px 2px }
@media screen /* m1 */ and (min-width: /* m2 */ 600px) {
  .b, /* s1 */ .c {
    display: block;
  }
}
@supports /* s0 */ not /* s1 */ ((display: grid) /* s2 */ and /* s3 */ (gap: 1px)) {
  .d { display: flex; }
}
@container sidebar /* c1 */ (inline-size >= 30cqi) /* c2 */ and /* c3 */ style(--theme: dark) {
  .e { color: white; }
}
@scope /* sc1 */ (.card) /* sc2 */ to (.slot) {
  p { margin: 0; }
}
/* eof */
`,
		},
		{
			"values_l5_if_attr_and_page",
			`@page :first {
  margin: 2cm;
  @top-center {
    content: "Chapter 1";
  }
}
@counter-style thumbs {
  system: cyclic;
  symbols: "\1F44D";
  suffix: " ";
}
.dynamic {
  color: if(style(--theme: dark): #f8fafc; else: #0f172a);
  width: attr(data-width px, 100%);
  padding: attr(data-pad type(<length>), 8px);
}
`,
		},
	}

	indent_styles := [?]ir.Indent_Style{.Space, .Tab}
	quote_styles := [?]ir.Quote_Style{.Double, .Single}
	line_widths := [?]u16{40, 80, 100}

	verify_arena: arena.Arena
	init_err := arena.init(&verify_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 4 * mem.Megabyte,
		commit_size  = 128 * mem.Kilobyte,
	})
	testing.expect(t, init_err == nil, "expected arena init ok")
	defer arena.destroy(&verify_arena)

	for fx in fixtures {
		arena.reset(&verify_arena)
		orig_parse := _parse_for_verify(&verify_arena, fx.src)
		testing.expectf(t, !orig_parse.has_errors && orig_parse.sheet != nil, "fixture %s must parse cleanly", fx.name)
		orig_sig := _collect_signature(orig_parse.sheet, context.allocator)
		defer delete(orig_sig.decl_names)

		for is in indent_styles {
			for qs in quote_styles {
				for lw in line_widths {
					opts := ir.Format_Options{
						line_width      = lw,
						indent_width    = 2,
						indent_style    = is,
						quotes          = qs,
						semicolons      = .Always,
						trailing_commas = .All,
						html_whitespace = .Css,
					}

					r1 := format_css(fx.src, opts = opts, alloc = context.allocator)
					defer delete(r1.output, context.allocator)
					if !r1.ok {
						testing.expectf(t, false, "format_css failed for fixture=%s is=%v qs=%v lw=%d", fx.name, is, qs, lw)
						continue
					}

					// Invariant 3a: comment counts match.
					testing.expectf(
						t,
						r1.comments_in == r1.comments_out,
						"comment loss for fixture=%s: in=%d out=%d",
						fx.name,
						r1.comments_in,
						r1.comments_out,
					)

					// Invariant 1: Idempotency `fmt(fmt(x)) == fmt(x)`.
					r2 := format_css(r1.output, opts = opts, alloc = context.allocator)
					defer delete(r2.output, context.allocator)
					testing.expectf(t, r2.ok, "second pass failed for fixture=%s", fx.name)
					if r2.output != r1.output {
						testing.expectf(
							t,
							false,
							"idempotency failed for fixture=%s is=%v qs=%v lw=%d\n--- PASS 1 ---\n%s\n--- PASS 2 ---\n%s",
							fx.name,
							is,
							qs,
							lw,
							r1.output,
							r2.output,
						)
					}

					// Invariant 2 & 3b: Re-parse formatted CSS -> 0 syntax errors, 0 bogus nodes, matching AST structure & comments.
					reparse_arena: arena.Arena
					_ = arena.init(&reparse_arena, arena.Arena_Options{
						mode         = .Growing_VM,
						reserve_size = 2 * mem.Megabyte,
						commit_size  = 64 * mem.Kilobyte,
					})
					defer arena.destroy(&reparse_arena)

					reparsed := _parse_for_verify(&reparse_arena, r1.output)
					testing.expectf(
						t,
						!reparsed.has_errors && reparsed.sheet != nil && !css_ast.has_bogus_nodes(reparsed.sheet),
						"re-parse failed for fixture=%s is=%v qs=%v lw=%d\n--- OUTPUT ---\n%s",
						fx.name,
						is,
						qs,
						lw,
						r1.output,
					)
					if reparsed.sheet != nil {
						new_sig := _collect_signature(reparsed.sheet, context.allocator)
						defer delete(new_sig.decl_names)
						testing.expectf(t, new_sig.top_items == orig_sig.top_items, "top_items mismatch on %s: %d vs %d", fx.name, new_sig.top_items, orig_sig.top_items)
						testing.expectf(t, new_sig.style_rules == orig_sig.style_rules, "style_rules mismatch on %s: %d vs %d", fx.name, new_sig.style_rules, orig_sig.style_rules)
						testing.expectf(t, new_sig.at_rules == orig_sig.at_rules, "at_rules mismatch on %s: %d vs %d", fx.name, new_sig.at_rules, orig_sig.at_rules)
						testing.expectf(t, new_sig.decls == orig_sig.decls, "decls mismatch on %s: %d vs %d", fx.name, new_sig.decls, orig_sig.decls)
						testing.expectf(t, new_sig.important == orig_sig.important, "important mismatch on %s: %d vs %d", fx.name, new_sig.important, orig_sig.important)
						testing.expectf(t, new_sig.selectors == orig_sig.selectors, "selectors mismatch on %s: %d vs %d", fx.name, new_sig.selectors, orig_sig.selectors)
						testing.expectf(t, new_sig.comments == orig_sig.comments, "comments mismatch on %s: %d vs %d", fx.name, new_sig.comments, orig_sig.comments)
						if len(new_sig.decl_names) == len(orig_sig.decl_names) {
							for dn, idx in orig_sig.decl_names {
								if new_sig.decl_names[idx] != dn {
									testing.expectf(
										t,
										false,
										"decl name mismatch at %d on %s: got %q want %q",
										idx,
										fx.name,
										new_sig.decl_names[idx],
										dn,
									)
								}
							}
						}
					}

					// Verify Tab indent style actually uses tabs when indented.
					if is == .Tab && strings.contains(r1.output, "\n\t") {
						testing.expect(t, !strings.contains(r1.output, "\n  color:"), "expected tab indent")
					}
				}
			}
		}
	}
}
