#+vet explicit-allocators
package fmt_order

import "core:mem"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import css_props "mimir_css:props"

@(private = "file")
_STOCK_CSS_ORDER_TOML :: #load("../../../templates/fmt/css-order.toml", string)

@(test)
test_parse_stock_css_order_template :: proc(t: ^testing.T) {
	cfg, bag, sf, ok := parse_css_order("templates/fmt/css-order.toml", _STOCK_CSS_ORDER_TOML, context.allocator)
	defer css_order_destroy(&cfg)
	defer diag.bag_destroy(&bag)
	defer source.destroy(&sf)

	testing.expect(t, ok, "stock templates/fmt/css-order.toml must parse and validate cleanly")
	testing.expect_value(t, len(bag.items), 0)
	testing.expect_value(t, bag.error_count, u32(0))
	testing.expect_value(t, cfg.unspecified, Unspecified_Mode.Bottom)
	testing.expect_value(t, cfg.custom_prop_rank, u16(0))
	testing.expect_value(t, cfg.total_listed, u16(css_props.CSS_PROP_COUNT))
	testing.expect_value(t, len(cfg.groups), 12)

	// Every standard CSS property must have an explicit rank != CSS_RANK_UNSPECIFIED,
	// and every shorthand edge must satisfy rank(shorthand) < rank(longhand).
	for i in 0 ..< css_props.CSS_PROP_COUNT {
		testing.expect(t, cfg.prop_rank[i] != CSS_RANK_UNSPECIFIED, "every standard property must be ranked")
	}
	for edge in css_props.SHORTHAND_EDGES {
		testing.expect(
			t,
			cfg.prop_rank[edge.shorthand] < cfg.prop_rank[edge.longhand],
			"shorthand must precede longhand in stock template",
		)
	}

	// Semantic diff against stock template must report 0 missing properties.
	diff := compute_css_order_diff(&cfg, context.allocator)
	defer css_order_diff_destroy(&diff)
	testing.expect_value(t, len(diff.missing), 0)

	// Merging 0 missing properties returns unchanged text cleanly.
	merged, added, merge_ok := merge_missing_css_props(_STOCK_CSS_ORDER_TOML, &cfg, &diff, context.allocator)
	defer delete(merged, context.allocator)
	testing.expect(t, merge_ok, "merge with 0 missing should succeed")
	testing.expect_value(t, added, 0)
	testing.expect_value(t, merged, _STOCK_CSS_ORDER_TOML)
}

@(test)
test_validation_errors_and_fix_edits :: proc(t: ^testing.T) {
	// 1. Invalid `unspecified` with typo -> Fix_Edit suggesting `"bottom"`.
	{
		src := `unspecified = "botom"

[[group]]
name = "core"
properties = ["display", "color"]
`
		cfg, bag, sf, ok := parse_css_order("css-order.toml", src, context.allocator)
		defer css_order_destroy(&cfg)
		defer diag.bag_destroy(&bag)
		defer source.destroy(&sf)

		testing.expect(t, !ok, "typo in unspecified must fail")
		testing.expect_value(t, bag.error_count, u32(1))
		if len(bag.items) == 1 {
			d := bag.items[0]
			testing.expect_value(t, d.code, DIAG_X_CSS_ORDER_INVALID_VALUE)
			testing.expect(t, .Fix_Inline in d.flags, "expected inline Fix_Edit on unspecified typo")
			testing.expect_value(t, d.fix.single.replacement, `"bottom"`)
		}
	}

	// 2. Missing required keys (`unspecified` and `[[group]]`).
	{
		src := "# empty config\n"
		cfg, bag, sf, ok := parse_css_order("css-order.toml", src, context.allocator)
		defer css_order_destroy(&cfg)
		defer diag.bag_destroy(&bag)
		defer source.destroy(&sf)

		testing.expect(t, !ok, "empty css-order.toml must fail")
		testing.expect_value(t, bag.error_count, u32(2))
	}

	// 3. Unknown top-level and group keys with Levenshtein Fix_Edit.
	{
		src := `unspecifed = "top"

[[group]]
name = "layout"
propeties = ["display"]
`
		cfg, bag, sf, ok := parse_css_order("css-order.toml", src, context.allocator)
		defer css_order_destroy(&cfg)
		defer diag.bag_destroy(&bag)
		defer source.destroy(&sf)

		testing.expect(t, !ok, "unknown keys must fail")
		found_top_fix := false
		found_grp_fix := false
		for d in bag.items {
			if d.code == DIAG_X_CSS_ORDER_UNKNOWN_KEY && .Fix_Inline in d.flags {
				if d.fix.single.replacement == "unspecified" {
					found_top_fix = true
				}
				if d.fix.single.replacement == "properties" {
					found_grp_fix = true
				}
			}
		}
		testing.expect(t, found_top_fix, "expected Fix_Edit suggesting 'unspecified'")
		testing.expect(t, found_grp_fix, "expected Fix_Edit suggesting 'properties'")
	}

	// 4. Unknown CSS property with Levenshtein Fix_Edit via css_props.closest_css_property.
	{
		src := `unspecified = "preserve"

[[group]]
name = "colors"
properties = ["colr", "backgrund-color"]
`
		cfg, bag, sf, ok := parse_css_order("css-order.toml", src, context.allocator)
		defer css_order_destroy(&cfg)
		defer diag.bag_destroy(&bag)
		defer source.destroy(&sf)

		testing.expect(t, !ok, "unknown CSS properties must fail")
		testing.expect_value(t, bag.error_count, u32(2))
		if len(bag.items) == 2 {
			testing.expect_value(t, bag.items[0].code, DIAG_X_CSS_ORDER_UNKNOWN_PROP)
			testing.expect(t, .Fix_Inline in bag.items[0].flags, "expected Fix_Edit for colr")
			testing.expect_value(t, bag.items[0].fix.single.replacement, `"color"`)

			testing.expect_value(t, bag.items[1].code, DIAG_X_CSS_ORDER_UNKNOWN_PROP)
			testing.expect(t, .Fix_Inline in bag.items[1].flags, "expected Fix_Edit for backgrund-color")
			testing.expect_value(t, bag.items[1].fix.single.replacement, `"background-color"`)
		}
	}

	// 5. Duplicate property and duplicate "--*" wildcard.
	{
		src := `unspecified = "bottom"

[[group]]
name = "g1"
properties = ["--*", "color", "display"]

[[group]]
name = "g2"
properties = ["--*", "color"]
`
		cfg, bag, sf, ok := parse_css_order("css-order.toml", src, context.allocator)
		defer css_order_destroy(&cfg)
		defer diag.bag_destroy(&bag)
		defer source.destroy(&sf)

		testing.expect(t, !ok, "duplicate properties must fail")
		testing.expect_value(t, bag.error_count, u32(2))
		for d in bag.items {
			testing.expect_value(t, d.code, DIAG_X_CSS_ORDER_DUPLICATE_PROP)
			testing.expect_value(t, len(d.labels), 1)
		}
	}

	// 6. Shorthand-after-longhand violation (both within same group and across groups).
	{
		src := `unspecified = "bottom"

[[group]]
name = "box"
properties = ["margin-top", "margin"]
`
		cfg, bag, sf, ok := parse_css_order("css-order.toml", src, context.allocator)
		defer css_order_destroy(&cfg)
		defer diag.bag_destroy(&bag)
		defer source.destroy(&sf)

		testing.expect(t, !ok, "margin-top before margin must fail shorthand order check")
		testing.expect_value(t, bag.error_count, u32(1))
		if len(bag.items) == 1 {
			d := bag.items[0]
			testing.expect_value(t, d.code, DIAG_X_CSS_ORDER_SHORTHAND_ORDER)
			testing.expect_value(t, d.hint, "shorthand 'margin' must precede longhand 'margin-top' in css-order.toml")
		}
	}

	// 7. Empty group name rejected.
	{
		src := `unspecified = "top"

[[group]]
name = "   "
properties = ["display"]
`
		cfg, bag, sf, ok := parse_css_order("css-order.toml", src, context.allocator)
		defer css_order_destroy(&cfg)
		defer diag.bag_destroy(&bag)
		defer source.destroy(&sf)

		testing.expect(t, !ok, "whitespace-only group name must fail")
		testing.expect_value(t, bag.error_count, u32(1))
		if len(bag.items) == 1 {
			testing.expect_value(t, bag.items[0].code, DIAG_X_CSS_ORDER_INVALID_VALUE)
		}
	}

	// 8. Independent lifetime verification: destroy cfg BEFORE inspecting bag and sf.
	{
		src := `unspecified = "bottom"

[[group]]
name = "bad"
properties = ["colr"]
`
		cfg, bag, sf, ok := parse_css_order("custom.toml", src, context.allocator)
		testing.expect(t, !ok, "expected error on unknown prop")
		css_order_destroy(&cfg)
		// bag and sf must remain 100% valid after cfg is destroyed!
		testing.expect_value(t, bag.error_count, u32(1))
		testing.expect_value(t, bag.items[0].fix.single.replacement, `"color"`)
		testing.expect_value(t, sf.path, "custom.toml")
		diag.bag_destroy(&bag)
		source.destroy(&sf)
	}
}

@(test)
test_semantic_diff_and_text_preserving_merge :: proc(t: ^testing.T) {
	// Customized user file with:
	// - Stale managed SHA header (must be stripped on merge)
	// - Custom header/subgroup/inline comments (must ALL survive untouched)
	// - Renamed custom groups, single-line & multiline arrays, missing trailing comma
	// - Missing subgroup siblings (e.g. margin-top, margin-left), missing shorthand (padding),
	//   missing subgroup inside existing group (grid inside my-layout), and missing entire groups
	//   (e.g. interaction, svg-and-paged -> appended as new [[group]] sections)
	user_toml := `# mimir-template-sha256: 0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
# Team custom CSS property order — DO NOT REMOVE THIS HEADER!
unspecified = "bottom"

# Single-line custom vars group
[[group]]
name = "my-vars"
properties = ["--*"]

[[group]]
name = "my-layout"
properties = [
  # Display & Flexbox
  "display", # inline comment on display
  "flex",
  "flex-direction"
]

[[group]]
name = "my-box"
properties = [
  "width",
  "margin", # shorthand anchor
  "margin-bottom",
  "padding-top", # missing padding shorthand must land BEFORE this!
]

[[group]]
name = "my-colors"
properties = ["color", "background-color"]
`

	cfg, bag, sf, ok := parse_css_order(".mimir/fmt/css-order.toml", user_toml, context.allocator)
	defer css_order_destroy(&cfg)
	defer diag.bag_destroy(&bag)
	defer source.destroy(&sf)
	testing.expect(t, ok, "customized user css-order.toml must parse cleanly")
	testing.expect_value(t, bag.error_count, u32(0))

	diff := compute_css_order_diff(&cfg, context.allocator)
	defer css_order_diff_destroy(&diff)
	testing.expect_value(t, len(diff.missing), css_props.CSS_PROP_COUNT - int(cfg.total_listed))

	// Check specific semantic match reasons and targets:
	found_margin_top := false
	found_padding := false
	found_grid := false
	found_cursor := false
	for m in diff.missing {
		switch m.prop_name {
		case "margin-top":
			found_margin_top = true
			testing.expect_value(t, m.reason, "subgroup")
			testing.expect_value(t, m.target_group_name, "my-box")
			testing.expect_value(t, m.insert_after_prop, "margin")
		case "padding":
			found_padding = true
			testing.expect_value(t, m.reason, "subgroup")
			testing.expect_value(t, m.target_group_name, "my-box")
			// Must be inserted BEFORE padding-top (after margin-bottom)!
			testing.expect_value(t, m.insert_after_prop, "margin-bottom")
		case "grid":
			found_grid = true
			testing.expect_value(t, m.reason, "group")
			testing.expect_value(t, m.target_group_name, "my-layout")
		case "cursor":
			found_cursor = true
			testing.expect_value(t, m.reason, "new-group")
			testing.expect_value(t, m.target_group_idx, -1)
			testing.expect_value(t, m.target_group_name, "interaction")
		}
	}
	testing.expect(t, found_margin_top, "expected margin-top in diff")
	testing.expect(t, found_padding, "expected padding in diff")
	testing.expect(t, found_grid, "expected grid in diff")
	testing.expect(t, found_cursor, "expected cursor in diff")

	// Merge and verify text preservation + strict re-parse invariant!
	merged, added, merge_ok := merge_missing_css_props(user_toml, &cfg, &diff, context.allocator)
	defer delete(merged, context.allocator)
	testing.expect(t, merge_ok, "merge_missing_css_props must succeed")
	testing.expect_value(t, added, len(diff.missing))

	// Stale managed SHA header MUST be stripped.
	testing.expect(t, !strings.contains(merged, "mimir-template-sha256:"), "stale template sha header must be stripped")

	// All user comments and custom group names MUST be preserved verbatim.
	testing.expect(t, strings.contains(merged, "# Team custom CSS property order — DO NOT REMOVE THIS HEADER!"), "top comment preserved")
	testing.expect(t, strings.contains(merged, "# Single-line custom vars group"), "group comment preserved")
	testing.expect(t, strings.contains(merged, "# Display & Flexbox"), "subgroup comment preserved")
	testing.expect(t, strings.contains(merged, `"display", # inline comment on display`), "inline comment preserved")
	testing.expect(t, strings.contains(merged, `"margin", # shorthand anchor`), "margin inline comment preserved")
	testing.expect(t, strings.contains(merged, `"padding-top", # missing padding shorthand must land BEFORE this!`), "padding-top inline comment preserved")
	testing.expect(t, strings.contains(merged, `name = "my-vars"`), "custom group name preserved")
	testing.expect(t, strings.contains(merged, `name = "my-layout"`), "custom group name preserved")
	testing.expect(t, strings.contains(merged, `name = "my-box"`), "custom group name preserved")
	testing.expect(t, strings.contains(merged, `name = "my-colors"`), "custom group name preserved")
	testing.expect(t, strings.contains(merged, `name = "interaction"`), "new group appended for missing interaction group")

	// Critical invariant: merged TOML parses cleanly with 0 errors and 0 remaining missing props!
	merged_cfg, merged_bag, merged_sf, merged_ok := parse_css_order(".mimir/fmt/css-order.toml", merged, context.allocator)
	defer css_order_destroy(&merged_cfg)
	defer diag.bag_destroy(&merged_bag)
	defer source.destroy(&merged_sf)

	testing.expect(t, merged_ok, "merged css-order.toml must parse with 0 errors")
	testing.expect_value(t, merged_bag.error_count, u32(0))
	testing.expect_value(t, merged_cfg.total_listed, u16(css_props.CSS_PROP_COUNT))

	after_diff := compute_css_order_diff(&merged_cfg, context.allocator)
	defer css_order_diff_destroy(&after_diff)
	testing.expect_value(t, len(after_diff.missing), 0)
}

@(test)
test_merge_clamps_split_shorthand_across_groups :: proc(t: ^testing.T) {
	// Edge case: user split margin AND transitive border longhands across two groups:
	// group 0 has `margin-top` and `border-top-width` (grandchild of `border`!),
	// group 1 has `margin-left`, `margin-right`, `border-bottom-width`, `border-left-width`, `border-right-width` (majority!).
	// Missing shorthands `margin`, `border`, and `border-top` MUST ALL be clamped into group 0
	// before their longhands so re-parsing the merged file passes with 0 errors!
	src := `unspecified = "bottom"

[[group]]
name = "early"
properties = [
  "margin-top",
  "border-top-width",
]

[[group]]
name = "late"
properties = [
  "margin-left",
  "margin-right",
  "border-bottom-width",
  "border-left-width",
  "border-right-width",
]
`
	cfg, bag, sf, ok := parse_css_order("split.toml", src, context.allocator)
	defer css_order_destroy(&cfg)
	defer diag.bag_destroy(&bag)
	defer source.destroy(&sf)
	testing.expect(t, ok, "split config must parse")

	diff := compute_css_order_diff(&cfg, context.allocator)
	defer css_order_diff_destroy(&diff)

	merged, _, merge_ok := merge_missing_css_props(src, &cfg, &diff, context.allocator)
	defer delete(merged, context.allocator)
	testing.expect(t, merge_ok, "merge on split-group config must succeed")

	m_cfg, m_bag, m_sf, m_ok := parse_css_order("split.toml", merged, context.allocator)
	defer css_order_destroy(&m_cfg)
	defer diag.bag_destroy(&m_bag)
	defer source.destroy(&m_sf)
	testing.expect(t, m_ok, "merged split-group config must satisfy shorthand-before-longhand invariant")
	testing.expect_value(t, m_bag.error_count, u32(0))
	testing.expect_value(t, m_cfg.total_listed, u16(css_props.CSS_PROP_COUNT))
}

@(test)
test_scratch_arena_reuse :: proc(t: ^testing.T) {
	scratch: arena.Arena
	init_err := arena.init(&scratch, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 2 * mem.Megabyte,
		commit_size  = 64 * mem.Kilobyte,
	})
	testing.expect(t, init_err == nil, "scratch arena init")
	defer arena.destroy(&scratch)

	for _ in 0 ..< 5 {
		arena.reset(&scratch)
		cfg, bag, sf, ok := parse_css_order("css-order.toml", _STOCK_CSS_ORDER_TOML, context.allocator, &scratch)
		testing.expect(t, ok, "parse with scratch_arena must succeed")
		testing.expect_value(t, cfg.total_listed, u16(css_props.CSS_PROP_COUNT))

		diff := compute_css_order_diff(&cfg, context.allocator)
		merged, added, m_ok := merge_missing_css_props(_STOCK_CSS_ORDER_TOML, &cfg, &diff, context.allocator, &scratch)
		testing.expect(t, m_ok, "merge with scratch_arena must succeed")
		testing.expect_value(t, added, 0)
		delete(merged, context.allocator)
		css_order_diff_destroy(&diff)
		css_order_destroy(&cfg)
		diag.bag_destroy(&bag)
		source.destroy(&sf)
	}
}

@(test)
test_merge_anchor_neg1_same_line_first_elem :: proc(t: ^testing.T) {
	// Regression [Fmt #8]: when `is_multiline && anchor < 0` and `elems[0]` sits on the SAME line
	// as `[` (e.g. `properties = ["margin-top",\n  "margin-bottom",\n]`), prepended shorthands
	// (`margin`) MUST be inserted BEFORE `elems[0]` (breaking `elems[0]` onto its own line) so
	// shorthands strictly precede longhands and the merged TOML re-parses with 0 errors.
	cases := [4]string{
		`unspecified = "bottom"

[[group]]
name = "box"
properties = ["margin-top",
  "margin-bottom",
]
`,
		`unspecified = "bottom"

[[group]]
name = "box"
properties = [ "margin-top",
  "margin-bottom",
]
`,
		`unspecified = "bottom"

[[group]]
name = "box"
properties = ["margin-top"
]
`,
		`unspecified = "bottom"

[[group]]
name = "box"
properties = [ # keep header comment
  "margin-top",
  "margin-bottom",
]
`,
	}

	for src, ci in cases {
		cfg, bag, sf, ok := parse_css_order("same-line-first.toml", src, context.allocator)
		defer css_order_destroy(&cfg)
		defer diag.bag_destroy(&bag)
		defer source.destroy(&sf)
		testing.expect(t, ok, "initial config must parse")

		diff := compute_css_order_diff(&cfg, context.allocator)
		defer css_order_diff_destroy(&diff)

		merged, added, merge_ok := merge_missing_css_props(src, &cfg, &diff, context.allocator)
		defer delete(merged, context.allocator)
		testing.expect(t, merge_ok, "merge must succeed")
		testing.expect(t, added > 0, "missing properties must be added")

		idx_margin := strings.index(merged, `"margin"`)
		idx_margin_top := strings.index(merged, `"margin-top"`)
		testing.expect(t, idx_margin >= 0 && idx_margin_top >= 0 && idx_margin < idx_margin_top,
			"shorthand `margin` must strictly precede `margin-top`")
		if ci == 3 {
			idx_comment := strings.index(merged, "# keep header comment")
			testing.expect(t, idx_comment >= 0 && idx_comment < idx_margin,
				"same-line header comment on '[' line must be preserved before prepended properties")
		}

		m_cfg, m_bag, m_sf, m_ok := parse_css_order("same-line-first.toml", merged, context.allocator)
		defer css_order_destroy(&m_cfg)
		defer diag.bag_destroy(&m_bag)
		defer source.destroy(&m_sf)
		testing.expect(t, m_ok, "merged config must re-parse with 0 errors")
		testing.expect_value(t, m_bag.error_count, u32(0))
		testing.expect_value(t, m_cfg.total_listed, u16(css_props.CSS_PROP_COUNT))

		after_diff := compute_css_order_diff(&m_cfg, context.allocator)
		defer css_order_diff_destroy(&after_diff)
		testing.expect_value(t, len(after_diff.missing), 0)
	}
}
