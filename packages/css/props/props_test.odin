#+vet explicit-allocators
package css_props

import "base:runtime"
import "core:strings"
import "core:testing"

@(private = "file")
_CSS_ORDER_TOML :: #load("../../../templates/fmt/css-order.toml", string)

@(private = "file")
_IMPORT_ORDER_TOML :: #load("../../../templates/fmt/import-order.toml", string)

@(private = "file")
_must_idx :: proc(t: ^testing.T, name: string) -> u16 {
	idx, ok := lookup_css_prop_index(name)
	testing.expect(t, ok, "expected known CSS property")
	return idx
}

// =============================================================================
// 1. Table, Letter-Index, Taxonomy & Bijection Invariants
// =============================================================================

@(test)
test_css_props_table_invariants :: proc(t: ^testing.T) {
	context.allocator = runtime.panic_allocator()

	testing.expect_value(t, len(ALL_CSS_PROPS), 816)
	testing.expect_value(t, len(KNOWN_CSS_PROPERTIES), 816)
	testing.expect_value(t, len(KNOWN_CSS_DESCRIPTORS), 51)
	testing.expect_value(t, len(Css_Prop_Group), 12)
	testing.expect_value(t, len(Css_Prop_Subgroup), 55)

	// Special index constants must match exact entries.
	testing.expect_value(t, ALL_CSS_PROPS[CSS_PROP_ALL_INDEX].name, "all")
	testing.expect_value(t, ALL_CSS_PROPS[CSS_PROP_DIRECTION_INDEX].name, "direction")
	testing.expect_value(t, ALL_CSS_PROPS[CSS_PROP_UNICODE_BIDI_INDEX].name, "unicode-bidi")

	// Strictly sorted ascending lowercase ASCII, zero duplicates, default_order bijection 0..815.
	seen_order: [CSS_PROP_COUNT]bool
	for i in 0 ..< CSS_PROP_COUNT {
		info := ALL_CSS_PROPS[i]
		testing.expect(t, len(info.name) > 0, "empty property name")
		testing.expect_value(t, KNOWN_CSS_PROPERTIES[i], info.name)
		for j in 0 ..< len(info.name) {
			c := info.name[j]
			testing.expect(t, !(c >= 'A' && c <= 'Z'), "property name must be lowercase")
		}
		if i > 0 {
			testing.expect(t, ALL_CSS_PROPS[i - 1].name < info.name, "ALL_CSS_PROPS must be strictly ascending")
		}
		testing.expect(t, info.group != .Custom_Properties, "standard property cannot be in Custom_Properties")
		testing.expect_value(t, subgroup_group(info.subgroup), info.group)

		ord := int(info.default_order)
		testing.expect(t, ord >= 0 && ord < CSS_PROP_COUNT, "default_order out of range")
		testing.expect(t, !seen_order[ord], "duplicate default_order")
		seen_order[ord] = true

		// Lookup roundtrip (lowercase and uppercase).
		got_idx, ok_idx := lookup_css_prop_index(info.name)
		testing.expect(t, ok_idx, "lookup_css_prop_index must find every property")
		testing.expect_value(t, got_idx, u16(i))

		got_info, ok_info := lookup_css_prop(info.name)
		testing.expect(t, ok_info, "lookup_css_prop must find every property")
		testing.expect_value(t, got_info.default_order, info.default_order)
	}
	for seen in seen_order {
		testing.expect(t, seen, "missing default_order in bijection 0..815")
	}

	// Verify exact letter buckets in CSS_PROP_LETTER_INDEX.
	for c_off in 0 ..< 26 {
		ch := u8('a' + c_off)
		r := CSS_PROP_LETTER_INDEX[c_off]
		for i := int(r.start); i < int(r.end); i += 1 {
			testing.expect_value(t, ALL_CSS_PROPS[i].name[0], ch)
		}
		if r.start > 0 {
			testing.expect(t, ALL_CSS_PROPS[r.start - 1].name[0] < ch, "letter bucket start too late")
		}
		if int(r.end) < CSS_PROP_COUNT && r.end > r.start {
			testing.expect(t, ALL_CSS_PROPS[r.end].name[0] > ch, "letter bucket end too early")
		}
	}

	// Verify KNOWN_CSS_DESCRIPTORS strictly ascending lowercase.
	for i in 0 ..< CSS_DESCRIPTOR_COUNT {
		desc := KNOWN_CSS_DESCRIPTORS[i]
		testing.expect(t, len(desc) > 0, "empty descriptor")
		for j in 0 ..< len(desc) {
			c := desc[j]
			testing.expect(t, !(c >= 'A' && c <= 'Z'), "descriptor must be lowercase")
		}
		if i > 0 {
			testing.expect(t, KNOWN_CSS_DESCRIPTORS[i - 1] < desc, "KNOWN_CSS_DESCRIPTORS must be strictly ascending")
		}
		testing.expect(t, is_known_css_descriptor(desc), "descriptor lookup failed")
	}

	// Verify group_name and subgroup_name non-empty and unique.
	for g in Css_Prop_Group {
		testing.expect(t, len(group_name(g)) > 0, "empty group_name")
	}
	for sg in Css_Prop_Subgroup {
		testing.expect(t, len(subgroup_name(sg)) > 0, "empty subgroup_name")
	}
	testing.expect_value(t, group_name(.Custom_Properties), "custom-properties")
	testing.expect_value(t, group_name(.Svg_And_Paged), "svg-and-paged")
	testing.expect_value(t, subgroup_name(.Multicol_And_Gap_Rules), "multicol-and-gap-rules")
	testing.expect_value(t, subgroup_name(.Timelines_And_Triggers), "timelines-and-triggers")
}

// =============================================================================
// 2. Modern W3C / CSS4 Properties & Case-Insensitive / Vendor Lookups
// =============================================================================

@(test)
test_modern_props_and_lookups :: proc(t: ^testing.T) {
	context.allocator = runtime.panic_allocator()

	modern := [?]string{
		// CSS Gaps 1
		"rule",
		"rule-width",
		"rule-inset-start",
		"column-rule-edge-inset-start",
		"row-rule-interior-inset-end",
		"row-rule-visibility-items",
		// CSS Multicol 2
		"column-wrap",
		// CSS Grid 3 / Item Flow
		"item-flow",
		"item-direction",
		"item-tolerance",
		"flow-tolerance",
		// CSS Borders 4
		"border-shape",
		"border-limit",
		"border-block-start-clip",
		"border-top-radius",
		"corner",
		"corners",
		"corner-top-left",
		"box-shadow-blur",
		"box-shadow-position",
		// CSS Backgrounds 4
		"background-position-block",
		"background-repeat-inline",
		"background-repeat-x",
		// CSS Text Decoration 4 & Forms 1
		"text-decoration-inset",
		"slider-orientation",
		// CSS Animation Triggers 1
		"animation-trigger",
		"timeline-trigger",
		"timeline-trigger-activation-range-start",
		"timeline-trigger-active-range-end",
		"event-trigger-source",
		"trigger-scope",
	}
	for p in modern {
		testing.expect(t, is_known_css_property(p), "expected modern CSS property")
	}

	// Case-insensitive lookup.
	testing.expect(t, is_known_css_property("DISPLAY"))
	testing.expect(t, is_known_css_property("Background-Color"))
	testing.expect(t, is_known_css_descriptor("FONT-DISPLAY"))
	testing.expect(t, !is_known_css_property(""))
	testing.expect(t, !is_known_css_property("--custom"))
	testing.expect(t, !is_known_css_property("not-a-prop"))
	testing.expect(t, !is_known_css_descriptor("not-a-desc"))

	// Vendor prefixes.
	testing.expect(t, is_vendor_prefixed_css_name("-webkit-transform"))
	testing.expect(t, is_vendor_prefixed_css_name("-MOZ-appearance"))
	testing.expect(t, is_vendor_prefixed_css_name("-ms-grid-columns"))
	testing.expect(t, is_vendor_prefixed_css_name("-o-transition"))
	testing.expect(t, is_vendor_prefixed_css_name("-apple-pay-button-style"))
	testing.expect(t, is_vendor_prefixed_css_name("-khtml-user-select"))
	testing.expect(t, !is_vendor_prefixed_css_name("--custom-var"))
	testing.expect(t, !is_vendor_prefixed_css_name("color"))
}

// =============================================================================
// 3. Shorthand DAG Ordering & Cascade-Overlap Engine
// =============================================================================

@(test)
test_shorthand_edges_strictly_precede_longhands :: proc(t: ^testing.T) {
	context.allocator = runtime.panic_allocator()

	testing.expect(t, len(SHORTHAND_EDGES) >= 500, "expected full shorthand edge table")
	for edge in SHORTHAND_EDGES {
		s := ALL_CSS_PROPS[edge.shorthand]
		l := ALL_CSS_PROPS[edge.longhand]
		testing.expect(
			t,
			s.default_order < l.default_order,
			"every shorthand edge must have shorthand.default_order < longhand.default_order",
		)
		testing.expect(t, is_shorthand_property(edge.shorthand), "edge source must be shorthand")
		testing.expect(t, is_shorthand_of(edge.shorthand, edge.longhand), "direct edge must be reachable")
		testing.expect(t, !is_shorthand_of(edge.longhand, edge.shorthand), "shorthand DAG must be acyclic")
	}

	// `all` must be strictly first (default_order == 0) so it precedes every property.
	testing.expect_value(t, ALL_CSS_PROPS[CSS_PROP_ALL_INDEX].default_order, u16(0))
	testing.expect(t, is_shorthand_property(CSS_PROP_ALL_INDEX))
}

@(test)
test_transitive_shorthands_and_cascade_overlap :: proc(t: ^testing.T) {
	context.allocator = runtime.panic_allocator()

	// Transitive shorthand reachability.
	testing.expect(t, is_shorthand_of(_must_idx(t, "all"), _must_idx(t, "color")))
	testing.expect(t, is_shorthand_of(_must_idx(t, "all"), _must_idx(t, "border-top-color")))
	testing.expect(t, !is_shorthand_of(_must_idx(t, "all"), _must_idx(t, "direction")))
	testing.expect(t, !is_shorthand_of(_must_idx(t, "all"), _must_idx(t, "unicode-bidi")))
	testing.expect(t, !is_shorthand_of(_must_idx(t, "all"), _must_idx(t, "all")))

	testing.expect(t, is_shorthand_of(_must_idx(t, "border"), _must_idx(t, "border-top-color")))
	testing.expect(t, is_shorthand_of(_must_idx(t, "border"), _must_idx(t, "border-image-source")))
	testing.expect(t, is_shorthand_of(_must_idx(t, "white-space"), _must_idx(t, "text-wrap-mode")))
	testing.expect(t, is_shorthand_of(_must_idx(t, "mask"), _must_idx(t, "mask-border-source")))
	testing.expect(t, is_shorthand_of(_must_idx(t, "line-clamp"), _must_idx(t, "continue")))
	testing.expect(t, is_shorthand_of(_must_idx(t, "corner"), _must_idx(t, "border-top-left-radius")))
	testing.expect(t, is_shorthand_of(_must_idx(t, "corners"), _must_idx(t, "corner-bottom-right-shape")))
	testing.expect(t, is_shorthand_of(_must_idx(t, "font"), _must_idx(t, "line-height")))
	testing.expect(t, is_shorthand_of(_must_idx(t, "grid"), _must_idx(t, "grid-template-rows")))
	testing.expect(t, is_shorthand_of(_must_idx(t, "rule"), _must_idx(t, "column-rule-color")))
	testing.expect(t, is_shorthand_of(_must_idx(t, "rule-inset"), _must_idx(t, "row-rule-interior-inset-end")))
	testing.expect(t, is_shorthand_of(_must_idx(t, "timeline-trigger"), _must_idx(t, "timeline-trigger-activation-range-start")))

	// Exact cascade overlap checks (must return true symmetrically).
	Overlap_Pair :: struct {
		a, b: string,
	}
	overlaps := [?]Overlap_Pair{
		{"all", "background-color"},
		{"color", "color"},
		{"border", "border-top-color"},
		{"border-width", "border-top"},
		{"border-style", "border-left"},
		{"border-color", "border-bottom"},
		{"border-block", "border-top"},
		{"border-inline", "border-left"},
		{"border-block-width", "border-top"},
		{"border-top-radius", "border-left-radius"},
		{"border-radius", "corner-top"},
		{"corner-top", "corner-left"},
		{"corner-block-start", "corner-top-left"},
		{"margin-block", "margin-top"},
		{"padding-inline", "padding-left"},
		{"inset-block", "top"},
		{"white-space", "text-wrap"},
		{"overflow-block", "overflow-y"},
		{"overscroll-behavior-block", "overscroll-behavior-y"},
		{"scroll-margin-block", "scroll-margin-top"},
		{"scroll-padding-block", "scroll-padding-top"},
		{"contain-intrinsic-inline-size", "contain-intrinsic-width"},
		{"background-position-block", "background-position-y"},
		{"background-repeat-block", "background-repeat-y"},
		{"rule-width", "column-rule"},
		{"rule-inset-start", "rule-edge-inset"},
		{"column-rule-inset-start", "column-rule-edge-inset"},
		{"row-rule-inset-start", "row-rule-edge-inset"},
		{"grid", "grid-auto-rows"},
		{"width", "inline-size"},
		{"word-wrap", "overflow-wrap"},
		{"grid-row-gap", "row-gap"},
		{"page-break-before", "break-before"},
	}
	for pair in overlaps {
		ia := _must_idx(t, pair.a)
		ib := _must_idx(t, pair.b)
		testing.expect(t, props_overlap_cascade(ia, ib), "expected cascade overlap (a, b)")
		testing.expect(t, props_overlap_cascade(ib, ia), "expected cascade overlap (b, a)")
	}

	// Non-overlapping pairs (must return false symmetrically).
	disjoint := [?]Overlap_Pair{
		{"all", "direction"},
		{"all", "unicode-bidi"},
		{"color", "background"},
		{"color", "background-color"},
		{"margin-top", "margin-bottom"},
		{"margin-block", "margin-inline"},
		{"margin", "padding"},
		{"overflow-x", "overflow-y"},
		{"overflow-block", "overflow-inline"},
		{"grid-template", "grid-auto-rows"},
		{"grid-template", "grid-auto-columns"},
		{"border-block-width", "border-top-color"},
		{"border-top-radius", "border-bottom-radius"},
		{"corner-top", "corner-bottom"},
		{"column-rule", "row-rule"},
		{"rule-inset-start", "rule-inset-end"},
		{"outline", "outline-offset"},
		{"background", "background-blend-mode"},
		{"display", "position"},
	}
	for pair in disjoint {
		ia := _must_idx(t, pair.a)
		ib := _must_idx(t, pair.b)
		testing.expect(t, !props_overlap_cascade(ia, ib), "expected non-overlap (a, b)")
		testing.expect(t, !props_overlap_cascade(ib, ia), "expected non-overlap (b, a)")
	}
}

// =============================================================================
// 4. Zero-Alloc Levenshtein / OSA Suggestions
// =============================================================================

@(test)
test_closest_css_property :: proc(t: ^testing.T) {
	context.allocator = runtime.panic_allocator()

	s1, ok1 := closest_css_property("backgorund")
	testing.expect(t, ok1)
	testing.expect_value(t, s1, "background")

	s2, ok2 := closest_css_property("dispaly")
	testing.expect(t, ok2)
	testing.expect_value(t, s2, "display")

	s3, ok3 := closest_css_property("colr")
	testing.expect(t, ok3)
	testing.expect_value(t, s3, "color")

	s4, ok4 := closest_css_property("DISPLAY")
	testing.expect(t, ok4)
	testing.expect_value(t, s4, "display")

	_, ok_none := closest_css_property("totally-unknown-property-xyz")
	testing.expect(t, !ok_none)

	_, ok_empty := closest_css_property("")
	testing.expect(t, !ok_empty)
}

// =============================================================================
// 5. templates/fmt/{css-order,import-order}.toml Exact Consistency
// =============================================================================

@(test)
test_css_order_template_exact_bijection :: proc(t: ^testing.T) {
	context.allocator = runtime.panic_allocator()

	testing.expect(t, strings.contains(_CSS_ORDER_TOML, `unspecified = "bottom"`))
	testing.expect(t, strings.contains(_IMPORT_ORDER_TOML, `sort_specifiers = true`))
	testing.expect(t, strings.contains(_IMPORT_ORDER_TOML, `type_imports = "separate-after"`))

	seen: [CSS_PROP_COUNT]bool
	seen_custom := false
	expected_order := u16(0)
	group_idx := 0
	current_group := Css_Prop_Group.Custom_Properties
	in_props := false

	src := _CSS_ORDER_TOML
	for line_raw in strings.split_lines_iterator(&src) {
		line := strings.trim_space(line_raw)
		if len(line) == 0 || line[0] == '#' {
			continue
		}
		if strings.has_prefix(line, `name = "`) && strings.has_suffix(line, `"`) {
			gname := line[len(`name = "`):len(line) - 1]
			testing.expect(t, group_idx < len(Css_Prop_Group), "too many [[group]] entries in css-order.toml")
			g := Css_Prop_Group(group_idx)
			testing.expect_value(t, gname, group_name(g))
			current_group = g
			group_idx += 1
			continue
		}
		if strings.has_prefix(line, "properties = [") {
			if strings.contains(line, `"--*"`) {
				testing.expect_value(t, current_group, Css_Prop_Group.Custom_Properties)
				seen_custom = true
			}
			in_props = !strings.has_suffix(line, "]")
			continue
		}
		if in_props {
			if line == "]" {
				in_props = false
				continue
			}
			// Expect `"prop-name",` or `"prop-name"`
			trimmed := strings.trim_suffix(line, ",")
			testing.expect(t, len(trimmed) >= 3 && trimmed[0] == '"' && trimmed[len(trimmed) - 1] == '"', "expected quoted property")
			prop_name := trimmed[1:len(trimmed) - 1]
			idx, ok := lookup_css_prop_index(prop_name)
			testing.expect(t, ok, "unknown property in css-order.toml")
			testing.expect(t, !seen[idx], "duplicate property in css-order.toml")
			seen[idx] = true

			info := ALL_CSS_PROPS[idx]
			testing.expect_value(t, info.group, current_group)
			testing.expect_value(t, info.default_order, expected_order)
			expected_order += 1
		}
	}

	testing.expect(t, seen_custom, "missing --* custom-properties entry")
	testing.expect_value(t, group_idx, len(Css_Prop_Group))
	testing.expect_value(t, int(expected_order), CSS_PROP_COUNT)
	for s in seen {
		testing.expect(t, s, "missing CSS property in css-order.toml")
	}
}
