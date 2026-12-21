#+vet explicit-allocators
package fmt_css

import "core:mem"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import css_props "mimir_css:props"
import css_syntax "mimir_css:syntax"
import ir "mimir_fmt:ir"
import fmt_order "mimir_fmt:order"

@(private = "file")
_STOCK_CSS_ORDER_TOML :: #load("../../../templates/fmt/css-order.toml", string)

@(private = "file")
_load_stock_order :: proc(t: ^testing.T, loc := #caller_location) -> fmt_order.Css_Order_Config {
	cfg, bag, sf, ok := fmt_order.parse_css_order("templates/fmt/css-order.toml", _STOCK_CSS_ORDER_TOML, context.allocator)
	defer diag.bag_destroy(&bag)
	defer source.destroy(&sf)
	testing.expect(t, ok, "stock css-order.toml must parse cleanly", loc = loc)
	return cfg
}

@(private = "file")
_expect_sorted_css :: proc(
	t: ^testing.T,
	input: string,
	expected: string,
	order: ^fmt_order.Css_Order_Config,
	dialects: css_syntax.Css_Dialect_Flags = DEFAULT_CSS_DIALECTS,
	loc := #caller_location,
) {
	opts := Css_Format_Options{
		base      = ir.DEFAULT_FORMAT_OPTIONS,
		dialects  = dialects,
		css_order = order,
	}
	res1 := format_css_with_options(input, opts = opts, alloc = context.allocator)
	defer delete(res1.output, context.allocator)
	testing.expect(t, res1.ok, "expected sorted format_css ok = true", loc = loc)
	testing.expect_value(t, res1.comments_out, res1.comments_in, loc = loc)
	testing.expect_value(t, res1.output, expected, loc = loc)

	// Strict idempotency: fmt(fmt(src)) == fmt(src).
	res2 := format_css_with_options(res1.output, opts = opts, alloc = context.allocator)
	defer delete(res2.output, context.allocator)
	testing.expect(t, res2.ok, "expected second pass ok = true", loc = loc)
	testing.expect_value(t, res2.comments_out, res2.comments_in, loc = loc)
	testing.expect_value(t, res2.output, res1.output, loc = loc)
	testing.expect(t, !res2.changed, "expected second pass changed = false", loc = loc)
}

@(test)
test_css_sort_outside_in_logical_order :: proc(t: ^testing.T) {
	order := _load_stock_order(t)
	defer fmt_order.css_order_destroy(&order)

	input := `.card {
  cursor: pointer;
  transition: opacity 0.2s ease;
  opacity: 0.9;
  font-size: 1rem;
  color: #111;
  background: #fff;
  border: 1px solid #ddd;
  margin: 1rem;
  width: 300px;
  display: flex;
  position: relative;
  --brand: #3b82f6;
}
`
	expected := `.card {
  --brand: #3b82f6;
  position: relative;
  display: flex;
  width: 300px;
  margin: 1rem;
  border: 1px solid #ddd;
  color: #111;
  background: #fff;
  font-size: 1rem;
  opacity: 0.9;
  transition: opacity 0.2s ease;
  cursor: pointer;
}
`
	_expect_sorted_css(t, input, expected, &order)

	// When css_order == nil, declaration order MUST remain completely untouched.
	res_nil := format_css(input, alloc = context.allocator)
	defer delete(res_nil.output, context.allocator)
	testing.expect(t, res_nil.ok, "nil css_order format must succeed")
	testing.expect_value(t, res_nil.output, input)
}

@(test)
test_css_sort_cascade_safety :: proc(t: ^testing.T) {
	order := _load_stock_order(t)
	defer fmt_order.css_order_destroy(&order)

	// 1. Duplicate property fallbacks (`100vh` / `100dvh`) NEVER reordered relative to each other.
	_expect_sorted_css(
		t,
		`.hero {
  color: white;
  height: 100vh;
  display: grid;
  height: 100dvh;
}
`,
		`.hero {
  display: grid;
  height: 100vh;
  height: 100dvh;
  color: white;
}
`,
		&order,
	)

	// 2. Vendor-prefixed property sorts alongside standard counterpart and preserves relative order.
	_expect_sorted_css(
		t,
		`.glass {
  color: #fff;
  -webkit-backdrop-filter: blur(8px);
  display: flex;
  backdrop-filter: blur(8px);
}
`,
		`.glass {
  display: flex;
  color: #fff;
  -webkit-backdrop-filter: blur(8px);
  backdrop-filter: blur(8px);
}
`,
		&order,
	)

	// 3. Partial logical/physical overlap (`margin-block` vs `margin-top`) NEVER flipped.
	_expect_sorted_css(
		t,
		`.logical {
  color: black;
  margin-top: 2rem;
  display: block;
  margin-block: 1rem;
}
`,
		`.logical {
  display: block;
  margin-top: 2rem;
  margin-block: 1rem;
  color: black;
}
`,
		&order,
	)

	// 4. Partial cross-shorthand overlap (`border-width` vs `border-top`) NEVER flipped.
	_expect_sorted_css(
		t,
		`.box {
  color: red;
  border-top: 1px solid red;
  display: flex;
  border-width: 2px;
}
`,
		`.box {
  display: flex;
  border-top: 1px solid red;
  border-width: 2px;
  color: red;
}
`,
		&order,
	)

	// 5. Intentional weird shorthand-after-longhand override (`margin-top` then `margin`) NEVER flipped!
	_expect_sorted_css(
		t,
		`.override {
  color: blue;
  margin-top: 10px;
  position: relative;
  margin: 0;
}
`,
		`.override {
  position: relative;
  margin-top: 10px;
  margin: 0;
  color: blue;
}
`,
		&order,
	)

	// 6. Legacy alias overlap (`overflow-wrap` vs `word-wrap`) NEVER flipped!
	_expect_sorted_css(
		t,
		`.wrap {
  cursor: text;
  word-wrap: break-word;
  overflow-wrap: anywhere;
  display: block;
}
`,
		`.wrap {
  display: block;
  word-wrap: break-word;
  overflow-wrap: anywhere;
  cursor: text;
}
`,
		&order,
	)

	// 7. `all: unset` preserves cascade with non-custom properties while allowing `--*` before `all`.
	_expect_sorted_css(
		t,
		`.btn {
  color: red;
  all: unset;
  --accent: blue;
  cursor: pointer;
}
`,
		`.btn {
  --accent: blue;
  color: red;
  all: unset;
  cursor: pointer;
}
`,
		&order,
	)
}

@(test)
test_css_sort_barriers_and_at_rules :: proc(t: ^testing.T) {
	order := _load_stock_order(t)
	defer fmt_order.css_order_destroy(&order)

	// Nested rules, @media, and @apply act as strict barriers (declarations never cross them).
	_expect_sorted_css(
		t,
		`.card {
  color: red;
  display: flex;
  &:hover {
    opacity: 0.8;
    position: relative;
  }
  padding: 1rem;
  margin: 2rem;
  @apply px-4 py-2;
  cursor: pointer;
  z-index: 10;
  @media (min-width: 768px) {
    color: blue;
    display: grid;
  }
}
`,
		`.card {
  display: flex;
  color: red;
  &:hover {
    position: relative;
    opacity: 0.8;
  }
  margin: 2rem;
  padding: 1rem;
  @apply px-4 py-2;
  z-index: 10;
  cursor: pointer;
  @media (min-width: 768px) {
    display: grid;
    color: blue;
  }
}
`,
		&order,
	)

	// @keyframes stops ARE sorted; @font-face, @property, @counter-style, @page are SKIPPED.
	_expect_sorted_css(
		t,
		`@keyframes fade {
  from {
    opacity: 0;
    display: block;
  }
  to {
    color: red;
    transform: translateY(0);
    opacity: 1;
  }
}

@font-face {
  font-weight: 700;
  src: url("inter.woff2");
  font-family: "Inter";
}

@property --angle {
  initial-value: 0deg;
  inherits: false;
  syntax: "<angle>";
}

@counter-style thumbs {
  suffix: " ";
  symbols: "\1F44D";
  system: cyclic;
}

@page :first {
  size: A4;
  margin: 2cm;
}
`,
		`@keyframes fade {
  from {
    display: block;
    opacity: 0;
  }
  to {
    color: red;
    opacity: 1;
    transform: translateY(0);
  }
}

@font-face {
  font-weight: 700;
  src: url("inter.woff2");
  font-family: "Inter";
}

@property --angle {
  initial-value: 0deg;
  inherits: false;
  syntax: "<angle>";
}

@counter-style thumbs {
  suffix: " ";
  symbols: "\1F44D";
  system: cyclic;
}

@page :first {
  size: A4;
  margin: 2cm;
}
`,
		&order,
	)
}

@(test)
test_css_sort_unspecified_modes :: proc(t: ^testing.T) {
	// 1. unspecified = "top": unlisted property sorts BEFORE listed properties.
	{
		toml_src := `unspecified = "top"

[[group]]
name = "core"
properties = ["display", "color"]
`
		cfg, bag, sf, ok := fmt_order.parse_css_order("top.toml", toml_src, context.allocator)
		defer fmt_order.css_order_destroy(&cfg)
		defer diag.bag_destroy(&bag)
		defer source.destroy(&sf)
		testing.expect(t, ok, "top.toml must parse")

		_expect_sorted_css(
			t,
			".a {\n  color: red;\n  z-index: 1;\n  display: flex;\n}\n",
			".a {\n  z-index: 1;\n  display: flex;\n  color: red;\n}\n",
			&cfg,
		)
	}

	// 2. unspecified = "bottom": unlisted property sorts AFTER listed properties.
	{
		toml_src := `unspecified = "bottom"

[[group]]
name = "core"
properties = ["display", "color"]
`
		cfg, bag, sf, ok := fmt_order.parse_css_order("bottom.toml", toml_src, context.allocator)
		defer fmt_order.css_order_destroy(&cfg)
		defer diag.bag_destroy(&bag)
		defer source.destroy(&sf)
		testing.expect(t, ok, "bottom.toml must parse")

		_expect_sorted_css(
			t,
			".a {\n  z-index: 1;\n  color: red;\n  display: flex;\n}\n",
			".a {\n  display: flex;\n  color: red;\n  z-index: 1;\n}\n",
			&cfg,
		)
	}

	// 3. unspecified = "preserve": unlisted property acts as a barrier staying in place.
	{
		toml_src := `unspecified = "preserve"

[[group]]
name = "core"
properties = ["position", "display", "color", "opacity"]
`
		cfg, bag, sf, ok := fmt_order.parse_css_order("preserve.toml", toml_src, context.allocator)
		defer fmt_order.css_order_destroy(&cfg)
		defer diag.bag_destroy(&bag)
		defer source.destroy(&sf)
		testing.expect(t, ok, "preserve.toml must parse")

		_expect_sorted_css(
			t,
			".a {\n  color: red;\n  display: flex;\n  z-index: 5;\n  opacity: 0.5;\n  position: relative;\n}\n",
			".a {\n  display: flex;\n  color: red;\n  z-index: 5;\n  position: relative;\n  opacity: 0.5;\n}\n",
			&cfg,
		)
	}
}

@(test)
test_css_sort_comment_preservation :: proc(t: ^testing.T) {
	order := _load_stock_order(t)
	defer fmt_order.css_order_destroy(&order)

	// 1. Leading comments move WITH their declaration; inner & trailing inline comments stay attached;
	//    top-of-block blank-line-separated header comment stays at top; block trailing comment stays at end.
	_expect_sorted_css(
		t,
		`.card { /* open comment */
  /* Block header comment */

  /* color lead 1 */
  /* color lead 2 */
  color: /* inner color */ red; /* color trail */
  /* display lead */
  display: /* inner display */ flex; /* display trail */
  /* block trailing comment */
}
`,
		`.card { /* open comment */
  /* Block header comment */

  /* display lead */
  display: /* inner display */ flex; /* display trail */
  /* color lead 1 */
  /* color lead 2 */
  color: /* inner color */ red; /* color trail */
  /* block trailing comment */
}
`,
		&order,
	)

	// 2. Line comments (`// ...`) with `.Allow_Line_Comments` move cleanly with their declarations.
	pcss := DEFAULT_CSS_DIALECTS + {.Allow_Line_Comments}
	_expect_sorted_css(
		t,
		`.card {
  // color line lead
  color: red; // color line trail
  // display line lead
  display: flex; // display line trail
}
`,
		`.card {
  // display line lead
  display: flex; // display line trail
  // color line lead
  color: red; // color line trail
}
`,
		&order,
		dialects = pcss,
	)

	// 3. Detached mid-block section comment acts as a sub-run divider.
	_expect_sorted_css(
		t,
		`.panel {
  color: red;
  display: flex;

  /* Typography section */

  opacity: 1;
  font-size: 1rem;
}
`,
		`.panel {
  display: flex;
  color: red;

  /* Typography section */

  font-size: 1rem;
  opacity: 1;
}
`,
		&order,
	)

	// 4. `mimir-fmt-ignore` acts as a barrier and keeps raw declaration untouched.
	_expect_sorted_css(
		t,
		`.raw {
  color: red;
  display: flex;
  /* mimir-fmt-ignore */
  z-index:   999;
  opacity: 0.5;
  position: absolute;
}
`,
		`.raw {
  display: flex;
  color: red;
  /* mimir-fmt-ignore */
  z-index:   999;
  position: absolute;
  opacity: 0.5;
}
`,
		&order,
	)

	// 5. Same-line declarations with inline comment between them.
	_expect_sorted_css(
		t,
		".inline { color: red; /* layout */ display: flex; }\n",
		".inline {\n  /* layout */\n  display: flex;\n  color: red;\n}\n",
		&order,
	)
}

@(test)
test_css_sort_large_block_and_scratch_arena_reuse :: proc(t: ^testing.T) {
	order := _load_stock_order(t)
	defer fmt_order.css_order_destroy(&order)

	// Build a large CSS block with > 64 declarations (80 distinct properties in reverse order)
	// to exercise the arena-backed fallback path in `_kahn_sort_slots` and `push_decl`.
	sb: strings.Builder
	strings.builder_init(&sb, context.allocator)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, ".huge {\n")
	count := 0
	for i := css_props.CSS_PROP_COUNT - 1; i >= 0 && count < 80; i -= 1 {
		p := css_props.ALL_CSS_PROPS[i]
		// Skip shorthands so pure rank order is unambiguous.
		if css_props.is_shorthand_property(u16(i)) {
			continue
		}
		strings.write_string(&sb, "  ")
		strings.write_string(&sb, p.name)
		strings.write_string(&sb, ": inherit;\n")
		count += 1
	}
	strings.write_string(&sb, "}\n")
	huge_src := strings.to_string(sb)

	// Baseline with fresh arena.
	fresh := format_css(huge_src, alloc = context.allocator, css_order = &order)
	defer delete(fresh.output, context.allocator)
	testing.expect(t, fresh.ok, "large block sort must succeed")

	// Verify strict idempotency on large block.
	fresh2 := format_css(fresh.output, alloc = context.allocator, css_order = &order)
	defer delete(fresh2.output, context.allocator)
	testing.expect(t, fresh2.ok, "large block second pass must succeed")
	testing.expect_value(t, fresh2.output, fresh.output)
	testing.expect(t, !fresh2.changed, "large block second pass must not change")

	// P11 reusable scratch_arena + out_arena across 10 iterations (proves dirty-memory safety).
	scratch: arena.Arena
	out_a: arena.Arena
	s_err := arena.init(&scratch, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 4 * mem.Megabyte,
		commit_size  = 64 * mem.Kilobyte,
	})
	o_err := arena.init(&out_a, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 4 * mem.Megabyte,
		commit_size  = 64 * mem.Kilobyte,
	})
	testing.expect(t, s_err == nil && o_err == nil, "arena init")
	defer arena.destroy(&scratch)
	defer arena.destroy(&out_a)

	for _ in 0 ..< 10 {
		arena.reset(&scratch)
		arena.reset(&out_a)
		res := format_css(
			huge_src,
			opts = ir.DEFAULT_FORMAT_OPTIONS,
			out_arena = &out_a,
			source_id = sp.Source_Id(1),
			alloc = {},
			scratch_arena = &scratch,
			css_order = &order,
		)
		testing.expect(t, res.ok, "reused scratch_arena sort must succeed")
		testing.expect_value(t, res.output, fresh.output)
	}
}
