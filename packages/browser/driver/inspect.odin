#+vet explicit-allocators
package browser_driver

import "core:fmt"
import "core:math"
import "core:mem"
import "core:slice"
import "core:strconv"
import "core:strings"
import "mimir:arena"
import json "../../json"
import cdp "mimir_browser:cdp"

INSPECT_MAX_MATCHED_RULES :: 20
AUDIT_DEFAULT_MAX_ISSUES  :: 50

// =============================================================================
// Public Types: Inspect & Layout Audit
// =============================================================================

Inspect_Options :: struct {
	props:      string, // "", "default", "layout", "box", "type", "colors", "all", or CSV
	matched:    bool,
	vars:       bool,
	include_ua: bool,
	timeout_ms: int,
}

Style_Prop :: struct {
	name:  string,
	value: string,
}

Matched_Decl :: struct {
	name:       string,
	value:      string,
	longhands:  []string,
	important:  bool,
	overridden: bool,
}

Matched_Rule :: struct {
	selector:     string,
	source:       string,
	origin:       string,
	is_inline:    bool,
	declarations: []Matched_Decl,
}

Inspect_Result :: struct {
	selector:       string,
	tag:            string,
	id:             string,
	classes:        string,
	x:              f64,
	y:              f64,
	width:          f64,
	height:         f64,
	viewport_w:     f64,
	viewport_h:     f64,
	off_viewport:   bool,
	scroll_w:       f64,
	client_w:       f64,
	scroll_h:       f64,
	client_h:       f64,
	overflow_x:     bool,
	overflow_y:     bool,
	margin:         [4]f64, // top, right, bottom, left
	padding:        [4]f64, // top, right, bottom, left
	border:         [4]f64, // top, right, bottom, left
	box_from_cdp:   bool,
	computed:       []Style_Prop,
	has_matched:    bool,
	matched_rules:  []Matched_Rule,
	matched_total:  int,
	matched_capped: bool,
	has_vars:       bool,
	vars:           []Style_Prop,
	allocator:      mem.Allocator,
}

inspect_result_destroy :: proc(r: ^Inspect_Result) {
	if r == nil || r.allocator.procedure == nil {
		return
	}
	a := r.allocator
	delete(r.selector, a)
	delete(r.tag, a)
	delete(r.id, a)
	delete(r.classes, a)
	for p in r.computed {
		delete(p.name, a)
		delete(p.value, a)
	}
	delete(r.computed, a)
	for mr in r.matched_rules {
		delete(mr.selector, a)
		delete(mr.source, a)
		delete(mr.origin, a)
		for d in mr.declarations {
			delete(d.name, a)
			delete(d.value, a)
			for lh in d.longhands {
				delete(lh, a)
			}
			delete(d.longhands, a)
		}
		delete(mr.declarations, a)
	}
	delete(r.matched_rules, a)
	for v in r.vars {
		delete(v.name, a)
		delete(v.value, a)
	}
	delete(r.vars, a)
	r^ = {}
}

Audit_Options :: struct {
	selector:   string, // Optional scope selector (empty = full document)
	checks:     string, // Optional CSV: overflow,zero_size,contrast,offscreen (empty = all 4)
	max_issues: int,    // Default 50
	timeout_ms: int,
}

Audit_Issue :: struct {
	check:    string, // "overflow" | "zero_size" | "contrast" | "offscreen"
	severity: string, // "error" | "warn"
	selector: string,
	detail:   string,
	ratio:    f64,
	required: f64,
	fg:       string,
	bg:       string,
	sample:   string,
}

Audit_Result :: struct {
	url:          string,
	viewport_w:   f64,
	viewport_h:   f64,
	scope:        string,
	checks:       string,
	total_issues: int,
	truncated:    bool,
	issues:       []Audit_Issue,
	allocator:    mem.Allocator,
}

audit_result_destroy :: proc(r: ^Audit_Result) {
	if r == nil || r.allocator.procedure == nil {
		return
	}
	a := r.allocator
	delete(r.url, a)
	delete(r.scope, a)
	delete(r.checks, a)
	for iss in r.issues {
		delete(iss.check, a)
		delete(iss.severity, a)
		delete(iss.selector, a)
		delete(iss.detail, a)
		delete(iss.fg, a)
		delete(iss.bg, a)
		delete(iss.sample, a)
	}
	delete(r.issues, a)
	r^ = {}
}

RGBA :: struct {
	r: f64, // 0..255
	g: f64, // 0..255
	b: f64, // 0..255
	a: f64, // 0..1
}

// =============================================================================
// Preset Property Lists & Validation
// =============================================================================

@(rodata)
INSPECT_PROPS_DEFAULT := [?]string{
	"display",
	"position",
	"z-index",
	"flex-direction",
	"justify-content",
	"align-items",
	"gap",
	"grid-template-columns",
	"overflow-x",
	"overflow-y",
	"opacity",
	"visibility",
	"pointer-events",
	"color",
	"background-color",
	"font-size",
	"font-weight",
	"line-height",
	"font-family",
}

@(rodata)
INSPECT_PROPS_LAYOUT := [?]string{
	"display",
	"position",
	"top",
	"right",
	"bottom",
	"left",
	"z-index",
	"box-sizing",
	"width",
	"height",
	"min-width",
	"max-width",
	"min-height",
	"max-height",
	"flex-direction",
	"flex-wrap",
	"flex-grow",
	"flex-shrink",
	"justify-content",
	"align-items",
	"align-self",
	"gap",
	"grid-template-columns",
	"grid-template-rows",
	"overflow-x",
	"overflow-y",
}

@(rodata)
INSPECT_PROPS_BOX := [?]string{
	"box-sizing",
	"width",
	"height",
	"margin-top",
	"margin-right",
	"margin-bottom",
	"margin-left",
	"padding-top",
	"padding-right",
	"padding-bottom",
	"padding-left",
	"border-top-width",
	"border-right-width",
	"border-bottom-width",
	"border-left-width",
	"border-top-style",
	"border-radius",
}

@(rodata)
INSPECT_PROPS_TYPE := [?]string{
	"font-family",
	"font-size",
	"font-weight",
	"font-style",
	"line-height",
	"letter-spacing",
	"text-align",
	"text-decoration-line",
	"white-space",
	"text-overflow",
	"color",
}

@(rodata)
INSPECT_PROPS_COLORS := [?]string{
	"color",
	"background-color",
	"border-top-color",
	"outline-color",
	"fill",
	"stroke",
	"opacity",
}

@(private = "file", require_results)
preset_props_for_token :: proc(tok: string) -> ([]string, bool) {
	if strings.equal_fold(tok, "default") {
		return INSPECT_PROPS_DEFAULT[:], true
	}
	if strings.equal_fold(tok, "layout") {
		return INSPECT_PROPS_LAYOUT[:], true
	}
	if strings.equal_fold(tok, "box") {
		return INSPECT_PROPS_BOX[:], true
	}
	if strings.equal_fold(tok, "type") {
		return INSPECT_PROPS_TYPE[:], true
	}
	if strings.equal_fold(tok, "colors") {
		return INSPECT_PROPS_COLORS[:], true
	}
	return nil, false
}

@(require_results)
parse_inspect_props_spec :: proc(
	spec: string,
	allocator: mem.Allocator,
) -> (props: []string, is_all: bool, ok: bool) {
	trimmed := strings.trim_space(spec)
	if len(trimmed) == 0 || strings.equal_fold(trimmed, "default") {
		return clone_str_slice(INSPECT_PROPS_DEFAULT[:], allocator)
	}
	if strings.equal_fold(trimmed, "all") {
		return nil, true, true
	}
	if preset, is_preset := preset_props_for_token(trimmed); is_preset {
		return clone_str_slice(preset, allocator)
	}

	parts := strings.split(trimmed, ",", allocator)
	defer delete(parts, allocator)

	out, merr := make([dynamic]string, 0, len(parts) * 4, allocator)
	if merr != .None {
		return nil, false, false
	}
	seen, serr := make(map[string]struct{}, len(parts) * 4, allocator)
	if serr != .None {
		delete(out)
		return nil, false, false
	}
	defer delete(seen)

	want_all := false
	for raw_p in parts {
		p := strings.trim_space(raw_p)
		if len(p) == 0 {
			for s in out { delete(s, allocator) }
			delete(out)
			return nil, false, false
		}
		// Reject whitespace inside CSS property names.
		for bi in 0 ..< len(p) {
			if p[bi] <= ' ' {
				for s in out { delete(s, allocator) }
				delete(out)
				return nil, false, false
			}
		}
		if strings.equal_fold(p, "all") {
			want_all = true
			continue
		}
		if preset, is_preset := preset_props_for_token(p); is_preset {
			if want_all {
				continue
			}
			for pp in preset {
				if _, dup := seen[pp]; dup {
					continue
				}
				pc, cerr := strings.clone(pp, allocator)
				if cerr != .None {
					for s in out { delete(s, allocator) }
					delete(out)
					return nil, false, false
				}
				seen[pc] = {}
				_, _ = append(&out, pc)
			}
			continue
		}
		if want_all {
			continue
		}
		if _, dup := seen[p]; dup {
			continue
		}
		pc, cerr := strings.clone(p, allocator)
		if cerr != .None {
			for s in out { delete(s, allocator) }
			delete(out)
			return nil, false, false
		}
		seen[pc] = {}
		_, _ = append(&out, pc)
	}
	if want_all {
		for s in out { delete(s, allocator) }
		delete(out)
		return nil, true, true
	}
	if len(out) == 0 {
		delete(out)
		return nil, false, false
	}
	return out[:], false, true
}

@(private = "file", require_results)
clone_str_slice :: proc(src: []string, allocator: mem.Allocator) -> ([]string, bool, bool) {
	out, err := make([]string, len(src), allocator)
	if err != .None {
		return nil, false, false
	}
	for s, i in src {
		c, cerr := strings.clone(s, allocator)
		if cerr != .None {
			for j in 0 ..< i { delete(out[j], allocator) }
			delete(out, allocator)
			return nil, false, false
		}
		out[i] = c
	}
	return out, false, true
}

@(require_results)
parse_audit_checks_csv :: proc(
	csv: string,
) -> (want_overflow, want_zero_size, want_contrast, want_offscreen: bool, bad_token: string, ok: bool) {
	trimmed := strings.trim_space(csv)
	if len(trimmed) == 0 {
		return true, true, true, true, "", true
	}
	rest := trimmed
	any_check := false
	for len(rest) > 0 {
		tok := rest
		if comma := strings.index_byte(rest, ','); comma >= 0 {
			tok = rest[:comma]
			rest = rest[comma + 1:]
		} else {
			rest = ""
		}
		tok = strings.trim_space(tok)
		if len(tok) == 0 {
			return false, false, false, false, "", false
		}
		switch tok {
		case "overflow":
			want_overflow = true
			any_check = true
		case "zero_size":
			want_zero_size = true
			any_check = true
		case "contrast":
			want_contrast = true
			any_check = true
		case "offscreen":
			want_offscreen = true
			any_check = true
		case:
			return false, false, false, false, tok, false
		}
	}
	return want_overflow, want_zero_size, want_contrast, want_offscreen, "", any_check
}

// =============================================================================
// Pure Formatting & Math Helpers (Unit-Tested Directly!)
// =============================================================================

@(private = "file")
write_px_val :: proc(b: ^strings.Builder, v: f64) {
	if math.abs(v) < 0.005 {
		strings.write_byte(b, '0')
		return
	}
	// Round to 2 decimal places and strip trailing fractional zeros.
	rounded := math.round(v * 100.0) / 100.0
	if math.abs(rounded - math.round(rounded)) < 0.001 {
		fmt.sbprintf(b, "%dpx", i64(math.round(rounded)))
		return
	}
	tmp: [32]u8 = ---
	s := fmt.bprintf(tmp[:], "%.2f", rounded)
	s = strings.trim_right(s, "0")
	s = strings.trim_right(s, ".")
	strings.write_string(b, s)
	strings.write_string(b, "px")
}

@(private = "file", require_results)
px_equal :: proc "contextless" (a, b: f64) -> bool {
	return math.abs(a - b) < 0.01
}

// Format 4-sided CSS box lengths [top, right, bottom, left] as compact CSS shorthand:
// e.g. `0`, `0 16px`, `4px 8px 12px`, `4px 8px 4px 12px`.
@(require_results)
format_box_shorthand :: proc(vals: [4]f64, allocator: mem.Allocator) -> string {
	t, r, bt, l := vals[0], vals[1], vals[2], vals[3]
	b := strings.builder_make(0, 32, allocator)
	defer strings.builder_destroy(&b)

	if px_equal(t, r) && px_equal(r, bt) && px_equal(bt, l) {
		write_px_val(&b, t)
	} else if px_equal(t, bt) && px_equal(r, l) {
		write_px_val(&b, t)
		strings.write_byte(&b, ' ')
		write_px_val(&b, r)
	} else if px_equal(r, l) {
		write_px_val(&b, t)
		strings.write_byte(&b, ' ')
		write_px_val(&b, r)
		strings.write_byte(&b, ' ')
		write_px_val(&b, bt)
	} else {
		write_px_val(&b, t)
		strings.write_byte(&b, ' ')
		write_px_val(&b, r)
		strings.write_byte(&b, ' ')
		write_px_val(&b, bt)
		strings.write_byte(&b, ' ')
		write_px_val(&b, l)
	}
	out, _ := strings.clone(strings.to_string(b), allocator)
	return out
}

@(private = "file")
write_compact_num :: proc(b: ^strings.Builder, v: f64) {
	if math.abs(v) < 0.005 {
		strings.write_byte(b, '0')
		return
	}
	rounded := math.round(v * 10.0) / 10.0
	if math.abs(rounded - math.round(rounded)) < 0.05 {
		fmt.sbprintf(b, "%d", i64(math.round(rounded)))
		return
	}
	fmt.sbprintf(b, "%.1f", rounded)
}

@(rodata)
SHORTHAND_PADDING := [?]string{"padding-top", "padding-right", "padding-bottom", "padding-left"}
@(rodata)
SHORTHAND_MARGIN := [?]string{"margin-top", "margin-right", "margin-bottom", "margin-left"}
@(rodata)
SHORTHAND_INSET := [?]string{"top", "right", "bottom", "left"}
@(rodata)
SHORTHAND_GAP := [?]string{"row-gap", "column-gap"}
@(rodata)
SHORTHAND_OVERFLOW := [?]string{"overflow-x", "overflow-y"}
@(rodata)
SHORTHAND_BORDER_RADIUS := [?]string{"border-top-left-radius", "border-top-right-radius", "border-bottom-right-radius", "border-bottom-left-radius"}
@(rodata)
SHORTHAND_BORDER_WIDTH := [?]string{"border-top-width", "border-right-width", "border-bottom-width", "border-left-width"}
@(rodata)
SHORTHAND_BORDER_STYLE := [?]string{"border-top-style", "border-right-style", "border-bottom-style", "border-left-style"}
@(rodata)
SHORTHAND_BORDER_COLOR := [?]string{"border-top-color", "border-right-color", "border-bottom-color", "border-left-color"}
@(rodata)
SHORTHAND_BORDER_TOP := [?]string{"border-top-width", "border-top-style", "border-top-color"}
@(rodata)
SHORTHAND_BORDER_RIGHT := [?]string{"border-right-width", "border-right-style", "border-right-color"}
@(rodata)
SHORTHAND_BORDER_BOTTOM := [?]string{"border-bottom-width", "border-bottom-style", "border-bottom-color"}
@(rodata)
SHORTHAND_BORDER_LEFT := [?]string{"border-left-width", "border-left-style", "border-left-color"}
@(rodata)
SHORTHAND_BORDER := [?]string{
	"border-top-width", "border-top-style", "border-top-color",
	"border-right-width", "border-right-style", "border-right-color",
	"border-bottom-width", "border-bottom-style", "border-bottom-color",
	"border-left-width", "border-left-style", "border-left-color",
}
@(rodata)
SHORTHAND_BACKGROUND := [?]string{
	"background-image", "background-position-x", "background-position-y",
	"background-size", "background-repeat", "background-attachment",
	"background-origin", "background-clip", "background-color",
}
@(rodata)
SHORTHAND_FONT := [?]string{
	"font-style", "font-variant-caps", "font-variant-ligatures",
	"font-variant-numeric", "font-variant-east-asian", "font-weight",
	"font-stretch", "font-size", "line-height", "font-family",
}
@(rodata)
SHORTHAND_FLEX := [?]string{"flex-grow", "flex-shrink", "flex-basis"}
@(rodata)
SHORTHAND_FLEX_FLOW := [?]string{"flex-direction", "flex-wrap"}
@(rodata)
SHORTHAND_OUTLINE := [?]string{"outline-color", "outline-style", "outline-width"}
@(rodata)
SHORTHAND_TEXT_DECORATION := [?]string{"text-decoration-line", "text-decoration-thickness", "text-decoration-style", "text-decoration-color"}
@(rodata)
SHORTHAND_PLACE_ITEMS := [?]string{"align-items", "justify-items"}
@(rodata)
SHORTHAND_PLACE_CONTENT := [?]string{"align-content", "justify-content"}
@(rodata)
SHORTHAND_PLACE_SELF := [?]string{"align-self", "justify-self"}
@(rodata)
SHORTHAND_PADDING_INLINE := [?]string{"padding-inline-start", "padding-inline-end"}
@(rodata)
SHORTHAND_PADDING_BLOCK := [?]string{"padding-block-start", "padding-block-end"}
@(rodata)
SHORTHAND_MARGIN_INLINE := [?]string{"margin-inline-start", "margin-inline-end"}
@(rodata)
SHORTHAND_MARGIN_BLOCK := [?]string{"margin-block-start", "margin-block-end"}

@(private = "file", require_results)
fallback_shorthand_longhands :: proc "contextless" (name_lower: string) -> []string {
	switch name_lower {
	case "padding":         return SHORTHAND_PADDING[:]
	case "margin":          return SHORTHAND_MARGIN[:]
	case "inset":           return SHORTHAND_INSET[:]
	case "gap":             return SHORTHAND_GAP[:]
	case "overflow":        return SHORTHAND_OVERFLOW[:]
	case "border-radius":   return SHORTHAND_BORDER_RADIUS[:]
	case "border-width":    return SHORTHAND_BORDER_WIDTH[:]
	case "border-style":    return SHORTHAND_BORDER_STYLE[:]
	case "border-color":    return SHORTHAND_BORDER_COLOR[:]
	case "border-top":      return SHORTHAND_BORDER_TOP[:]
	case "border-right":    return SHORTHAND_BORDER_RIGHT[:]
	case "border-bottom":   return SHORTHAND_BORDER_BOTTOM[:]
	case "border-left":     return SHORTHAND_BORDER_LEFT[:]
	case "border":          return SHORTHAND_BORDER[:]
	case "background":      return SHORTHAND_BACKGROUND[:]
	case "font":            return SHORTHAND_FONT[:]
	case "flex":            return SHORTHAND_FLEX[:]
	case "flex-flow":       return SHORTHAND_FLEX_FLOW[:]
	case "outline":         return SHORTHAND_OUTLINE[:]
	case "text-decoration": return SHORTHAND_TEXT_DECORATION[:]
	case "place-items":     return SHORTHAND_PLACE_ITEMS[:]
	case "place-content":   return SHORTHAND_PLACE_CONTENT[:]
	case "place-self":      return SHORTHAND_PLACE_SELF[:]
	case "padding-inline":  return SHORTHAND_PADDING_INLINE[:]
	case "padding-block":   return SHORTHAND_PADDING_BLOCK[:]
	case "margin-inline":   return SHORTHAND_MARGIN_INLINE[:]
	case "margin-block":    return SHORTHAND_MARGIN_BLOCK[:]
	}
	return nil
}

// CSS Cascade Level 4 priority tier:
//   ua_imp (6) > inline_imp (5) > author_imp (4) > inline (3) > author (2) > ua (1)
@(private = "file", require_results)
cascade_priority_tier :: proc "contextless" (origin: string, is_inline: bool, important: bool) -> int {
	if is_inline || origin == "inline" {
		return 5 if important else 3
	}
	if origin == "user-agent" {
		return 6 if important else 1
	}
	return 4 if important else 2
}

// Compute accurate CSS Cascade Level 4 `overridden` flags across `rules` ordered in ASCENDING
// cascade order (lowest specificity first -> highest specificity -> `inlineStyle` last).
// Expands shorthands to their longhands (`d.longhands` from CDP or fallback table), computes
// winners per expanded longhand via `ua_imp > inline_imp > author_imp > inline > author > ua`,
// and marks a shorthand `overridden = true` iff zero of its longhands won!
compute_cascade_overrides :: proc(rules: []Matched_Rule, allocator: mem.Allocator) {
	Winner :: struct {
		rule_idx: int,
		decl_idx: int,
		tier:     int,
	}
	winners, merr := make(map[string]Winner, 48, allocator)
	if merr != .None {
		return
	}
	defer {
		for k in winners {
			delete(k, allocator)
		}
		delete(winners)
	}

	normalize_key :: proc(name: string, alloc: mem.Allocator) -> (string, bool) {
		if strings.has_prefix(name, "--") {
			return name, false
		}
		for bi in 0 ..< len(name) {
			if name[bi] >= 'A' && name[bi] <= 'Z' {
				return strings.to_lower(name, alloc), true
			}
		}
		return name, false
	}

	record_winner :: proc(
		winners: ^map[string]Winner,
		prop_name: string,
		r_idx, d_idx, tier: int,
		alloc: mem.Allocator,
	) {
		key, owned := normalize_key(prop_name, alloc)
		defer if owned { delete(key, alloc) }

		if prev, exists := winners^[key]; exists {
			if tier >= prev.tier {
				winners^[key] = Winner{
					rule_idx = r_idx,
					decl_idx = d_idx,
					tier     = tier,
				}
			}
		} else {
			if kc, cerr := strings.clone(key, alloc); cerr == .None {
				winners^[kc] = Winner{
					rule_idx = r_idx,
					decl_idx = d_idx,
					tier     = tier,
				}
			}
		}
	}

	is_prop_winner :: proc(
		winners: ^map[string]Winner,
		prop_name: string,
		r_idx, d_idx: int,
		alloc: mem.Allocator,
	) -> bool {
		key, owned := normalize_key(prop_name, alloc)
		defer if owned { delete(key, alloc) }
		if w, exists := winners^[key]; exists {
			return w.rule_idx == r_idx && w.decl_idx == d_idx
		}
		return true
	}

	// Pass 1: find winning (rule_idx, decl_idx, tier) per expanded longhand property.
	for r_idx in 0 ..< len(rules) {
		rule := rules[r_idx]
		decls := rule.declarations
		for d_idx in 0 ..< len(decls) {
			d := decls[d_idx]
			if len(d.name) == 0 {
				continue
			}
			tier := cascade_priority_tier(rule.origin, rule.is_inline, d.important)
			if len(d.longhands) > 0 {
				for lh in d.longhands {
					if len(lh) > 0 {
						record_winner(&winners, lh, r_idx, d_idx, tier, allocator)
					}
				}
			} else {
				norm, owned := normalize_key(d.name, allocator)
				fb := fallback_shorthand_longhands(norm)
				if len(fb) > 0 {
					for lh in fb {
						record_winner(&winners, lh, r_idx, d_idx, tier, allocator)
					}
				} else {
					record_winner(&winners, norm, r_idx, d_idx, tier, allocator)
				}
				if owned {
					delete(norm, allocator)
				}
			}
		}
	}

	// Pass 2: assign `overridden` flag to every declaration (shorthand overridden iff 0 longhands won).
	for r_idx in 0 ..< len(rules) {
		decls := rules[r_idx].declarations
		for d_idx in 0 ..< len(decls) {
			d := decls[d_idx]
			if len(d.name) == 0 {
				continue
			}
			any_won := false
			if len(d.longhands) > 0 {
				for lh in d.longhands {
					if len(lh) > 0 && is_prop_winner(&winners, lh, r_idx, d_idx, allocator) {
						any_won = true
						break
					}
				}
			} else {
				norm, owned := normalize_key(d.name, allocator)
				fb := fallback_shorthand_longhands(norm)
				if len(fb) > 0 {
					for lh in fb {
						if is_prop_winner(&winners, lh, r_idx, d_idx, allocator) {
							any_won = true
							break
						}
					}
				} else {
					any_won = is_prop_winner(&winners, norm, r_idx, d_idx, allocator)
				}
				if owned {
					delete(norm, allocator)
				}
			}
			decls[d_idx].overridden = !any_won
		}
	}
}

@(private = "file", require_results)
hex_nibble :: proc "contextless" (ch: u8) -> (int, bool) {
	if ch >= '0' && ch <= '9' {
		return int(ch - '0'), true
	}
	if ch >= 'a' && ch <= 'f' {
		return 10 + int(ch - 'a'), true
	}
	if ch >= 'A' && ch <= 'F' {
		return 10 + int(ch - 'A'), true
	}
	return 0, false
}

@(private = "file", require_results)
parse_hex_byte :: proc "contextless" (hi, lo: u8) -> (f64, bool) {
	h, hok := hex_nibble(hi)
	l, lok := hex_nibble(lo)
	if !hok || !lok {
		return 0, false
	}
	return f64((h << 4) | l), true
}

// Parse CSS `#rgb`, `#rgba`, `#rrggbb`, `#rrggbbaa`, `rgb(...)`, or `rgba(...)` into RGBA.
@(require_results)
parse_css_color :: proc(raw: string) -> (RGBA, bool) {
	s := strings.trim_space(raw)
	if len(s) == 0 {
		return {}, false
	}
	if s == "transparent" {
		return RGBA{0, 0, 0, 0}, true
	}
	if s[0] == '#' {
		h := s[1:]
		switch len(h) {
		case 3:
			r, rok := hex_nibble(h[0])
			g, gok := hex_nibble(h[1])
			b, bok := hex_nibble(h[2])
			if !rok || !gok || !bok {
				return {}, false
			}
			return RGBA{f64(r * 17), f64(g * 17), f64(b * 17), 1.0}, true
		case 4:
			r, rok := hex_nibble(h[0])
			g, gok := hex_nibble(h[1])
			b, bok := hex_nibble(h[2])
			a, aok := hex_nibble(h[3])
			if !rok || !gok || !bok || !aok {
				return {}, false
			}
			return RGBA{f64(r * 17), f64(g * 17), f64(b * 17), f64(a * 17) / 255.0}, true
		case 6:
			r, rok := parse_hex_byte(h[0], h[1])
			g, gok := parse_hex_byte(h[2], h[3])
			b, bok := parse_hex_byte(h[4], h[5])
			if !rok || !gok || !bok {
				return {}, false
			}
			return RGBA{r, g, b, 1.0}, true
		case 8:
			r, rok := parse_hex_byte(h[0], h[1])
			g, gok := parse_hex_byte(h[2], h[3])
			b, bok := parse_hex_byte(h[4], h[5])
			a, aok := parse_hex_byte(h[6], h[7])
			if !rok || !gok || !bok || !aok {
				return {}, false
			}
			return RGBA{r, g, b, a / 255.0}, true
		}
		return {}, false
	}

	inner := ""
	if strings.has_prefix(s, "rgba(") && s[len(s) - 1] == ')' {
		inner = s[5:len(s) - 1]
	} else if strings.has_prefix(s, "rgb(") && s[len(s) - 1] == ')' {
		inner = s[4:len(s) - 1]
	} else {
		return {}, false
	}

	// Tokenize up to 4 numbers separated by commas, whitespace, or '/'.
	vals: [4]f64
	is_pct: [4]bool
	count := 0
	i := 0
	for i < len(inner) && count < 4 {
		for i < len(inner) && (inner[i] == ' ' || inner[i] == '\t' || inner[i] == ',' || inner[i] == '/') {
			i += 1
		}
		if i >= len(inner) {
			break
		}
		start := i
		for i < len(inner) && inner[i] != ' ' && inner[i] != '\t' && inner[i] != ',' && inner[i] != '/' {
			i += 1
		}
		tok := inner[start:i]
		pct := false
		if len(tok) > 0 && tok[len(tok) - 1] == '%' {
			pct = true
			tok = tok[:len(tok) - 1]
		}
		v, ok := strconv.parse_f64(tok)
		if !ok {
			return {}, false
		}
		vals[count] = v
		is_pct[count] = pct
		count += 1
	}
	if count < 3 {
		return {}, false
	}
	r := (vals[0] * 2.55) if is_pct[0] else vals[0]
	g := (vals[1] * 2.55) if is_pct[1] else vals[1]
	b := (vals[2] * 2.55) if is_pct[2] else vals[2]
	a := 1.0
	if count >= 4 {
		a = (vals[3] / 100.0) if is_pct[3] else vals[3]
	}
	return RGBA{
		r = clamp(r, 0, 255),
		g = clamp(g, 0, 255),
		b = clamp(b, 0, 255),
		a = clamp(a, 0, 1),
	}, true
}

// Porter-Duff source-over RGBA alpha compositing of `fg` over `bg`.
@(require_results)
composite_rgba :: proc "contextless" (fg, bg: RGBA) -> RGBA {
	fa := clamp(fg.a, 0, 1)
	ba := clamp(bg.a, 0, 1)
	out_a := fa + ba * (1.0 - fa)
	if out_a <= 1e-9 {
		return RGBA{0, 0, 0, 0}
	}
	inv_fa := 1.0 - fa
	return RGBA{
		r = (fg.r * fa + bg.r * ba * inv_fa) / out_a,
		g = (fg.g * fa + bg.g * ba * inv_fa) / out_a,
		b = (fg.b * fa + bg.b * ba * inv_fa) / out_a,
		a = out_a,
	}
}

@(private = "file", require_results)
srgb_channel_to_linear :: proc(ch_0_255: f64) -> f64 {
	s := clamp(ch_0_255 / 255.0, 0, 1)
	if s <= 0.04045 {
		return s / 12.92
	}
	return math.pow((s + 0.055) / 1.055, 2.4)
}

// WCAG 2.1 relative luminance (0.0 for #000, 1.0 for #fff).
@(require_results)
wcag_relative_luminance :: proc(c: RGBA) -> f64 {
	return 0.2126 * srgb_channel_to_linear(c.r) +
		0.7152 * srgb_channel_to_linear(c.g) +
		0.0722 * srgb_channel_to_linear(c.b)
}

// WCAG 2.1 contrast ratio between `fg` and `bg` (compositing translucent `fg` over `bg`).
@(require_results)
wcag_contrast_ratio :: proc(fg, bg: RGBA) -> f64 {
	eff_bg := bg
	if eff_bg.a < 1.0 {
		eff_bg = composite_rgba(eff_bg, RGBA{255, 255, 255, 1})
	}
	eff_fg := fg
	if eff_fg.a < 1.0 {
		eff_fg = composite_rgba(eff_fg, eff_bg)
	}
	l1 := wcag_relative_luminance(eff_fg)
	l2 := wcag_relative_luminance(eff_bg)
	hi := max(l1, l2)
	lo := min(l1, l2)
	return (hi + 0.05) / (lo + 0.05)
}

@(require_results)
wcag_required_ratio :: proc "contextless" (font_size_px: f64, font_weight: int) -> f64 {
	if font_size_px >= 24.0 || (font_size_px >= 18.66 && font_weight >= 700) {
		return 3.0
	}
	return 4.5
}

@(private = "file", require_results)
url_source_basename :: proc(url: string) -> string {
	s := url
	if q := strings.index_byte(s, '?'); q >= 0 {
		s = s[:q]
	}
	if h := strings.index_byte(s, '#'); h >= 0 {
		s = s[:h]
	}
	s = strings.trim_right(s, "/")
	if slash := strings.last_index_byte(s, '/'); slash >= 0 && slash + 1 < len(s) {
		return s[slash + 1:]
	}
	return s
}

// Extract all `var(--name...)` custom property references from a CSS declaration value.
@(private = "file")
extract_css_var_refs :: proc(val: string, out_set: ^map[string]struct{}, allocator: mem.Allocator) {
	i := 0
	for i < len(val) {
		idx := strings.index(val[i:], "var(")
		if idx < 0 {
			break
		}
		pos := i + idx + 4
		for pos < len(val) && (val[pos] == ' ' || val[pos] == '\t' || val[pos] == '\n') {
			pos += 1
		}
		if pos + 2 <= len(val) && val[pos] == '-' && val[pos + 1] == '-' {
			start := pos
			pos += 2
			for pos < len(val) {
				ch := val[pos]
				if ch == ',' || ch == ')' || ch <= ' ' || ch == '(' {
					break
				}
				pos += 1
			}
			name := val[start:pos]
			if len(name) > 2 {
				if _, dup := out_set^[name]; !dup {
					if nc, cerr := strings.clone(name, allocator); cerr == .None {
						out_set^[nc] = {}
					}
				}
			}
		}
		i = pos
	}
}

// =============================================================================
// Lazy Per-Session CSS Enable Hook
// =============================================================================

// Lazily enable `CSS` domain (and `DOM` for OOPIF child sessions) ONCE per `session_id`.
// Guarantees zero overhead for sessions never using CSS inspection AND ensures Chrome emits
// all pre-existing `CSS.styleSheetAdded` events before `CSS.getMatchedStylesForNode` executes.
ensure_css_enabled :: proc(s: ^Session, target_session_id: string = "", timeout_ms: int = 0) -> Driver_Error {
	if s == nil || s.cdp == nil {
		return .Invalid_Argument
	}
	sid := target_session_id if len(target_session_id) > 0 else s.session_id
	if len(sid) == 0 {
		return .Invalid_Argument
	}
	if _, already := s.enabled_css_sessions[sid]; already {
		return .None
	}

	// Register telemetry bucket BEFORE CSS.enable so OOPIF child sessions capture CSS.styleSheetAdded!
	cdp.session_telemetry_register(s.cdp, sid)
	if sid != s.session_id {
		ensure_child_dom_enabled(s, sid)
	}

	eff_to := timeout_ms if timeout_ms > 0 else 5000
	res, err := cdp.call(s.cdp, sid, "CSS.enable", "{}", eff_to, s.allocator)
	defer cdp.call_result_destroy(&res)
	if err != .None || !res.ok {
		set_session_error(s, res.remote_error_msg)
		return .CDP_Failed
	}

	if k, kerr := strings.clone(sid, s.allocator); kerr == .None {
		s.enabled_css_sessions[k] = {}
	}
	return .None
}

// =============================================================================
// Embedded JS Helpers for Inspect, Audit, Style & Overflow Checks
// =============================================================================

@(private = "file")
JS_INSPECT_ELEMENT_FN :: `function(props, allFlag, cfgVw, cfgVh) {
  var el = this;
  var doc = el.ownerDocument || document;
  var win = (doc && doc.defaultView) || window;
  var cs = win.getComputedStyle(el);
  var r = el.getBoundingClientRect();
  var docEl = doc && doc.documentElement;
  var docW = (docEl && docEl.clientWidth) || 0;
  var winW = win.innerWidth || 0;
  var vw = (docW > 0 && winW > 0) ? Math.min(docW, winW) : (docW || winW);
  var docH = (docEl && docEl.clientHeight) || 0;
  var winH = win.innerHeight || 0;
  var vh = (docH > 0 && winH > 0) ? Math.min(docH, winH) : (docH || winH);
  var isTopWin = false;
  try { isTopWin = (win === win.top); } catch (_) {}
  if (isTopWin && cfgVw > 0 && (vw <= 0 || cfgVw < vw)) vw = cfgVw;
  if (isTopWin && cfgVh > 0 && (vh <= 0 || cfgVh < vh)) vh = cfgVh;
  var cls = "";
  if (typeof el.className === "string") {
    cls = el.className.trim().replace(/\s+/g, " ");
  } else if (el.getAttribute) {
    cls = (el.getAttribute("class") || "").trim().replace(/\s+/g, " ");
  }
  var isHiddenDisplay = (cs.display === "none");
  var hasBox = (r.width > 0 || r.height > 0);
  var nonZeroPos = (r.left !== 0 || r.top !== 0 || r.width !== 0 || r.height !== 0);
  var offVp = false;
  if (!isHiddenDisplay && nonZeroPos) {
    if (hasBox) {
      offVp = (r.right <= 0 || r.left >= vw || r.bottom <= 0 || r.top >= vh);
    } else {
      offVp = (r.left < 0 || r.left >= vw || r.top < 0 || r.top >= vh);
    }
  }
  var sw = el.scrollWidth || 0;
  var cw = el.clientWidth || 0;
  var sh = el.scrollHeight || 0;
  var ch = el.clientHeight || 0;
  var pf = function(v) { var n = parseFloat(v); return isFinite(n) ? n : 0; };
  var computed = [];
  if (allFlag) {
    var names = [];
    for (var i = 0; i < cs.length; i++) {
      names.push(cs[i]);
    }
    names.sort();
    for (var j = 0; j < names.length; j++) {
      var k = names[j];
      computed.push([k, (cs.getPropertyValue(k) || "").trim()]);
    }
  } else if (Array.isArray(props)) {
    for (var i = 0; i < props.length; i++) {
      var k = props[i];
      computed.push([k, (cs.getPropertyValue(k) || "").trim()]);
    }
  }
  return {
    tag: (el.tagName || "").toLowerCase(),
    id: el.id || "",
    classes: cls,
    x: r.left,
    y: r.top,
    width: r.width,
    height: r.height,
    vw: vw,
    vh: vh,
    off_viewport: offVp,
    scroll_w: sw,
    client_w: cw,
    scroll_h: sh,
    client_h: ch,
    overflow_x: sw > cw + 1,
    overflow_y: sh > ch + 1,
    margin: [pf(cs.marginTop), pf(cs.marginRight), pf(cs.marginBottom), pf(cs.marginLeft)],
    padding: [pf(cs.paddingTop), pf(cs.paddingRight), pf(cs.paddingBottom), pf(cs.paddingLeft)],
    border: [pf(cs.borderTopWidth), pf(cs.borderRightWidth), pf(cs.borderBottomWidth), pf(cs.borderLeftWidth)],
    computed: computed
  };
}`

@(private = "file")
JS_RESOLVE_VARS_FN :: `function(names) {
  var doc = this.ownerDocument || document;
  var win = (doc && doc.defaultView) || window;
  var cs = win.getComputedStyle(this);
  var out = [];
  for (var i = 0; i < names.length; i++) {
    out.push((cs.getPropertyValue(names[i]) || "").trim());
  }
  return out;
}`

@(private = "file")
JS_READ_STYLE_PROP_FN :: `function(prop) {
  var doc = this.ownerDocument || document;
  var win = (doc && doc.defaultView) || window;
  if (!win || !win.getComputedStyle) return "";
  return (win.getComputedStyle(this).getPropertyValue(prop) || "").trim();
}`

@(private = "file")
JS_MEASURE_OVERFLOW_FN :: `function() {
  return {
    sw: this.scrollWidth || 0,
    cw: this.clientWidth || 0,
    sh: this.scrollHeight || 0,
    ch: this.clientHeight || 0
  };
}`

@(private = "file")
JS_AUDIT_LAYOUT_FN :: `function(opts) {
  var root = (this && this.nodeType === 1) ? this : (document.documentElement || document.body);
  var doc = (root && root.ownerDocument) || document;
  var win = (doc && doc.defaultView) || window;
  var docEl = doc && doc.documentElement;
  var docW = (docEl && docEl.clientWidth) || 0;
  var winW = (win && win.innerWidth) || 0;
  var vw = (docW > 0 && winW > 0) ? Math.min(docW, winW) : (docW || winW);
  var docH = (docEl && docEl.clientHeight) || 0;
  var winH = (win && win.innerHeight) || 0;
  var vh = (docH > 0 && winH > 0) ? Math.min(docH, winH) : (docH || winH);
  var isTopWin = false;
  try { isTopWin = (win === win.top); } catch (_) {}
  if (isTopWin && opts && opts.viewport_w > 0 && (vw <= 0 || opts.viewport_w < vw)) vw = opts.viewport_w;
  if (isTopWin && opts && opts.viewport_h > 0 && (vh <= 0 || opts.viewport_h < vh)) vh = opts.viewport_h;

  if (!root) {
    return {
      url: (win && win.location && win.location.href) || "",
      vw: vw,
      vh: vh,
      total_issues: 0,
      truncated: false,
      issues: []
    };
  }

  var MAX_AUDIT_NODES = 5000;
  var maxIssues = (opts && opts.max_issues > 0) ? opts.max_issues : 50;
  var wantOverflow = !opts || !!opts.overflow;
  var wantZeroSize = !opts || !!opts.zero_size;
  var wantContrast = !opts || !!opts.contrast;
  var wantOffscreen = !opts || !!opts.offscreen;
  var scoped = !!(opts && opts.scoped);

  var issues = [];
  var totalIssues = 0;
  var pushIssue = function(item) {
    totalIssues += 1;
    if (issues.length < maxIssues) {
      issues.push(item);
    }
  };

  var SKIP_TAGS = { SCRIPT: 1, STYLE: 1, NOSCRIPT: 1, META: 1, LINK: 1, HEAD: 1, TEMPLATE: 1, BR: 1, TITLE: 1 };
  var INTERACTIVE_SEL = 'button, a[href], input:not([type="hidden"]), select, textarea, [role="button"], [role="link"], [role="tab"], [role="checkbox"], [role="combobox"]';

  var nextParent = function(n) {
    if (!n) return null;
    if (n.parentElement) return n.parentElement;
    var rn = n.getRootNode && n.getRootNode();
    return (rn && rn.host) ? rn.host : null;
  };

  var csCache = new WeakMap();
  var getCS = function(el) {
    var c = csCache.get(el);
    if (!c) {
      c = win.getComputedStyle(el);
      csCache.set(el, c);
    }
    return c;
  };

  var isClipSrOnly = function(cs) {
    var clip = cs.clip;
    if (clip === "rect(0px, 0px, 0px, 0px)" || clip === "rect(0px 0px 0px 0px)") return true;
    var cp = cs.clipPath;
    if (cp === "inset(50%)" || cp === "inset(100%)") return true;
    return false;
  };

  var isBoxSrOnly = function(cs, r) {
    return (
      (cs.position === "absolute" || cs.position === "fixed") &&
      r.width <= 1 && r.height <= 1 &&
      (cs.overflowX === "hidden" || cs.overflowX === "clip") &&
      (cs.overflowY === "hidden" || cs.overflowY === "clip")
    );
  };

  var isHiddenFast = function(el, cs) {
    if (el.inert || (el.hasAttribute && (el.hasAttribute("inert") || el.hasAttribute("hidden")))) return true;
    if (el.getAttribute && el.getAttribute("aria-hidden") === "true") return true;
    if (
      cs.display === "none" ||
      cs.visibility === "hidden" ||
      cs.visibility === "collapse" ||
      cs.contentVisibility === "hidden" ||
      parseFloat(cs.opacity) === 0
    ) {
      return true;
    }
    if (isClipSrOnly(cs)) return true;
    return false;
  };

  var firstDirectSummary = function(det) {
    var kids = det.children;
    if (!kids) return null;
    for (var k = 0; k < kids.length; k++) {
      if (kids[k].tagName === "SUMMARY") return kids[k];
    }
    return null;
  };

  var hiddenCache = new WeakMap();
  var isVisuallyHiddenOrAncestor = function(el) {
    if (!el || el.nodeType !== 1) return false;
    var cached = hiddenCache.get(el);
    if (cached !== undefined) return cached;
    var cs = getCS(el);
    var hidden = isHiddenFast(el, cs);
    if (!hidden && (cs.position === "absolute" || cs.position === "fixed")) {
      if (isBoxSrOnly(cs, el.getBoundingClientRect())) hidden = true;
    }
    if (!hidden) {
      var p = nextParent(el);
      if (p) {
        if (p.tagName === "DETAILS" && !p.open && el.parentElement === p) {
          if (el !== firstDirectSummary(p)) hidden = true;
        }
        if (!hidden) hidden = isVisuallyHiddenOrAncestor(p);
      }
    }
    hiddenCache.set(el, hidden);
    return hidden;
  };

  // WCAG 2.1 SC 1.4.3 explicitly exempts inactive/disabled UI components (:disabled,
  // aria-disabled="true", and descendants inside <fieldset disabled> or disabled buttons).
  var disabledCache = new WeakMap();
  var isDisabledOrAncestor = function(el) {
    if (!el || el.nodeType !== 1) return false;
    var cached = disabledCache.get(el);
    if (cached !== undefined) return cached;
    var dis = false;
    if (el.getAttribute && el.getAttribute("aria-disabled") === "true") {
      dis = true;
    } else {
      try { dis = el.matches(":disabled"); } catch (_) {}
    }
    if (!dis) {
      var p = nextParent(el);
      if (p) dis = isDisabledOrAncestor(p);
    }
    disabledCache.set(el, dis);
    return dis;
  };

  var compactSelector = function(el) {
    if (!el || !el.tagName) return "";
    var tag = el.tagName.toLowerCase();
    if (el.id) return tag + "#" + el.id;
    var tid = el.getAttribute && el.getAttribute("data-testid");
    if (tid) return tag + '[data-testid="' + tid + '"]';
    var rawCls = typeof el.className === "string"
      ? el.className
      : (el.getAttribute ? (el.getAttribute("class") || "") : "");
    var cls = "";
    if (rawCls) {
      var parts = rawCls.trim().split(/\s+/).filter(Boolean).slice(0, 2);
      if (parts.length > 0) cls = "." + parts.join(".");
    }
    if (cls) return tag + cls;
    var pe = nextParent(el);
    if (pe && pe.id) {
      return pe.tagName.toLowerCase() + "#" + pe.id + " > " + tag;
    }
    return tag;
  };

  var isFixedContainingBlock = function(pcs) {
    return (
      (pcs.transform && pcs.transform !== "none") ||
      (pcs.filter && pcs.filter !== "none") ||
      (pcs.perspective && pcs.perspective !== "none")
    );
  };

  var hasClippedAncestorX = function(el) {
    var isFixed = (getCS(el).position === "fixed");
    var inCB = !isFixed;
    var p = nextParent(el);
    while (p && p !== docEl && p !== doc.body) {
      var pcs = getCS(p);
      if (!inCB && isFixedContainingBlock(pcs)) inCB = true;
      if (inCB) {
        var ox = pcs.overflowX;
        if (ox === "auto" || ox === "scroll" || ox === "hidden" || ox === "clip") {
          var pr = p.getBoundingClientRect();
          if (pr.left >= -1 && pr.right <= vw + 1) return true;
        }
      }
      p = nextParent(p);
    }
    return false;
  };

  var hasScrollAncestorX = function(el) {
    var isFixed = (getCS(el).position === "fixed");
    var inCB = !isFixed;
    var p = nextParent(el);
    while (p && p !== docEl && p !== doc.body) {
      var pcs = getCS(p);
      if (!inCB && isFixedContainingBlock(pcs)) inCB = true;
      if (inCB) {
        var ox = pcs.overflowX;
        if (ox === "auto" || ox === "scroll") return true;
      }
      p = nextParent(p);
    }
    return false;
  };

  var hasNonZeroDescendant = function(node) {
    var q = [node];
    var steps = 0;
    while (q.length > 0 && steps < 200) {
      var cur = q.pop();
      var kids = cur.children;
      if (kids) {
        for (var ki = 0; ki < kids.length; ki++) {
          steps += 1;
          var kr = kids[ki].getBoundingClientRect();
          if (kr.width > 0 && kr.height > 0) return true;
          q.push(kids[ki]);
        }
      }
      if (cur === node && doc.createRange && cur.childNodes) {
        for (var ti = 0; ti < cur.childNodes.length; ti++) {
          var tn = cur.childNodes[ti];
          if (tn.nodeType === 3 && (tn.nodeValue || "").trim().length > 0) {
            try {
              var rg = doc.createRange();
              rg.selectNodeContents(tn);
              var tr = rg.getBoundingClientRect();
              if (tr.width > 0 && tr.height > 0) return true;
            } catch (_) {}
          }
        }
      }
    }
    return false;
  };

  // Full CSS Color 4 parser: rgb/rgba, color(srgb ...), oklch, oklab (+ none/angles/%/sci),
  // with cached 1x1 offscreen canvas two-sentinel fallback for any other valid Color 4 format!
  var NUM_RE = "(?:none|[-+]?(?:\\d+\\.?\\d*|\\.\\d+)(?:e[-+]?\\d+)?%?)";
  var ANG_RE = "(?:none|[-+]?(?:\\d+\\.?\\d*|\\.\\d+)(?:e[-+]?\\d+)?(?:deg|rad|grad|turn)?)";
  var RGB_RE = new RegExp("^rgba?\\(\\s*(" + NUM_RE + ")\\s*[,\\s]\\s*(" + NUM_RE + ")\\s*[,\\s]\\s*(" + NUM_RE + ")(?:\\s*[,/]\\s*(" + NUM_RE + "))?\\s*\\)$", "i");
  var SRGB_RE = new RegExp("^color\\(\\s*srgb\\s+(" + NUM_RE + ")\\s+(" + NUM_RE + ")\\s+(" + NUM_RE + ")(?:\\s*\\/\\s*(" + NUM_RE + "))?\\s*\\)$", "i");
  var OKLAB_RE = new RegExp("^oklab\\(\\s*(" + NUM_RE + ")\\s+(" + NUM_RE + ")\\s+(" + NUM_RE + ")(?:\\s*\\/\\s*(" + NUM_RE + "))?\\s*\\)$", "i");
  var OKLCH_RE = new RegExp("^oklch\\(\\s*(" + NUM_RE + ")\\s+(" + NUM_RE + ")\\s+(" + ANG_RE + ")(?:\\s*\\/\\s*(" + NUM_RE + "))?\\s*\\)$", "i");

  var parseChan = function(tok, pctScale) {
    if (!tok || tok.toLowerCase() === "none") return 0;
    var v = parseFloat(tok);
    if (!isFinite(v)) return 0;
    return tok.endsWith("%") ? (v / 100) * pctScale : v;
  };

  var parseAlpha = function(tok) {
    if (tok === undefined || tok === null) return 1;
    if (tok.toLowerCase() === "none") return 0;
    var v = parseFloat(tok);
    if (!isFinite(v)) return 1;
    var a = tok.endsWith("%") ? v / 100 : v;
    return Math.max(0, Math.min(1, a));
  };

  var parseAngleDeg = function(tok) {
    if (!tok) return 0;
    var low = tok.toLowerCase();
    if (low === "none") return 0;
    var v = parseFloat(low);
    if (!isFinite(v)) return 0;
    if (low.endsWith("rad")) return (v * 180) / Math.PI;
    if (low.endsWith("grad")) return v * 0.9;
    if (low.endsWith("turn")) return v * 360;
    return v;
  };

  var linToSrgb255 = function(c) {
    var cl = Math.max(0, Math.min(1, c));
    var s = cl <= 0.0031308 ? 12.92 * cl : 1.055 * Math.pow(cl, 1 / 2.4) - 0.055;
    return Math.max(0, Math.min(255, s * 255));
  };

  var oklabToRGBA = function(L, a, b, alpha) {
    var l_ = L + 0.3963377774 * a + 0.2158037573 * b;
    var m_ = L - 0.1055613458 * a - 0.0638541728 * b;
    var s_ = L - 0.0894841775 * a - 1.2914855480 * b;
    var l = l_ * l_ * l_;
    var m = m_ * m_ * m_;
    var s = s_ * s_ * s_;
    var lr =  4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s;
    var lg = -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s;
    var lb = -0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s;
    return { r: linToSrgb255(lr), g: linToSrgb255(lg), b: linToSrgb255(lb), a: alpha };
  };

  var colorCtx = null;
  var colorCache = Object.create(null);
  var parseViaCanvas = function(str) {
    try {
      if (!colorCtx) {
        var cv = doc.createElement("canvas");
        cv.width = 1;
        cv.height = 1;
        colorCtx = cv.getContext("2d", { willReadFrequently: true });
      }
      if (!colorCtx) return null;
      colorCtx.fillStyle = "#010203";
      colorCtx.fillStyle = str;
      if (colorCtx.fillStyle === "#010203") {
        colorCtx.fillStyle = "#040506";
        colorCtx.fillStyle = str;
        if (colorCtx.fillStyle === "#040506") return null;
      }
      colorCtx.clearRect(0, 0, 1, 1);
      colorCtx.fillRect(0, 0, 1, 1);
      var px = colorCtx.getImageData(0, 0, 1, 1).data;
      return { r: px[0], g: px[1], b: px[2], a: px[3] / 255 };
    } catch (_) {
      return null;
    }
  };

  var parseRGBA = function(raw) {
    if (!raw) return { r: 0, g: 0, b: 0, a: 0 };
    var str = raw.trim();
    if (!str || str === "transparent") return { r: 0, g: 0, b: 0, a: 0 };
    if (str in colorCache) return colorCache[str];

    var out = null;
    var m = str.match(RGB_RE);
    if (m) {
      out = {
        r: Math.max(0, Math.min(255, parseChan(m[1], 255))),
        g: Math.max(0, Math.min(255, parseChan(m[2], 255))),
        b: Math.max(0, Math.min(255, parseChan(m[3], 255))),
        a: parseAlpha(m[4])
      };
    } else if ((m = str.match(SRGB_RE))) {
      out = {
        r: Math.max(0, Math.min(255, parseChan(m[1], 1) * 255)),
        g: Math.max(0, Math.min(255, parseChan(m[2], 1) * 255)),
        b: Math.max(0, Math.min(255, parseChan(m[3], 1) * 255)),
        a: parseAlpha(m[4])
      };
    } else if ((m = str.match(OKLAB_RE))) {
      out = oklabToRGBA(parseChan(m[1], 1), parseChan(m[2], 0.4), parseChan(m[3], 0.4), parseAlpha(m[4]));
    } else if ((m = str.match(OKLCH_RE))) {
      var L = parseChan(m[1], 1);
      var C = Math.max(0, parseChan(m[2], 0.4));
      var hRad = (parseAngleDeg(m[3]) * Math.PI) / 180;
      out = oklabToRGBA(L, C * Math.cos(hRad), C * Math.sin(hRad), parseAlpha(m[4]));
    } else {
      out = parseViaCanvas(str);
    }
    colorCache[str] = out;
    return out;
  };

  var blendOver = function(fg, bg) {
    var fa = fg.a, ba = bg.a;
    var oa = fa + ba * (1 - fa);
    if (oa <= 1e-9) return { r: 0, g: 0, b: 0, a: 0 };
    var inv = 1 - fa;
    return {
      r: (fg.r * fa + bg.r * ba * inv) / oa,
      g: (fg.g * fa + bg.g * ba * inv) / oa,
      b: (fg.b * fa + bg.b * ba * inv) / oa,
      a: oa
    };
  };

  var lin = function(ch) {
    var s = Math.max(0, Math.min(1, ch / 255));
    return s <= 0.04045 ? s / 12.92 : Math.pow((s + 0.055) / 1.055, 2.4);
  };

  var lum = function(c) {
    return 0.2126 * lin(c.r) + 0.7152 * lin(c.g) + 0.0722 * lin(c.b);
  };

  var fmtRGB = function(c) {
    return "rgb(" + Math.round(c.r) + ", " + Math.round(c.g) + ", " + Math.round(c.b) + ")";
  };

  // 1. Document-level horizontal overflow (when unscoped).
  if (wantOverflow && !scoped && docEl) {
    var refDocW = (vw > 0 && docEl.clientWidth > vw) ? vw : docEl.clientWidth;
    if (docEl.scrollWidth > refDocW + 1) {
      var diff = docEl.scrollWidth - refDocW;
      pushIssue({
        check: "overflow",
        severity: "error",
        selector: "html",
        detail: "document horizontal overflow: scrollWidth=" + docEl.scrollWidth + " > clientWidth=" + refDocW + " (+" + diff + "px)"
      });
    }
  }

  // Iterative top-down stack walk capped at MAX_AUDIT_NODES, pruning SKIP_TAGS,
  // non-root SVGElements, hidden/sr-only subtrees, and closed <details> before layout reads!
  var stack = [];
  if (scoped) {
    if (!isVisuallyHiddenOrAncestor(root)) {
      stack.push(root);
    }
  } else {
    var rootKids = root.children;
    for (var rk = rootKids.length - 1; rk >= 0; rk--) {
      stack.push(rootKids[rk]);
    }
  }

  var reportedProtruding = new WeakSet();
  var visitedCount = 0;
  var nodesTruncated = false;

  while (stack.length > 0) {
    var el = stack.pop();
    if (!el || el.nodeType !== 1) continue;
    if (SKIP_TAGS[el.tagName]) continue;
    var isSvgEl = (typeof SVGElement !== "undefined") && (el instanceof SVGElement);
    var tagLow = el.tagName.toLowerCase();
    if (isSvgEl && tagLow !== "svg") continue;

    if (visitedCount >= MAX_AUDIT_NODES) {
      nodesTruncated = true;
      break;
    }
    visitedCount += 1;

    var cs = getCS(el);
    if (isHiddenFast(el, cs)) continue;

    var r = el.getBoundingClientRect();
    if (isBoxSrOnly(cs, r)) continue;

    var isInteractive = false;
    try { isInteractive = el.matches(INTERACTIVE_SEL); } catch (_) {}

    // 2. Zero-size interactive controls.
    if (wantZeroSize && isInteractive) {
      if (r.width === 0 || r.height === 0) {
        var skipZero = false;
        if (cs.display === "contents" && hasNonZeroDescendant(el)) {
          skipZero = true;
        } else if (tagLow === "input" && cs.position === "absolute") {
          var itype = (el.type || "").toLowerCase();
          if ((itype === "checkbox" || itype === "radio" || itype === "file") && el.labels && el.labels.length > 0) {
            for (var li = 0; li < el.labels.length; li++) {
              var lr = el.labels[li].getBoundingClientRect();
              if (lr.width > 0 && lr.height > 0) {
                skipZero = true;
                break;
              }
            }
          }
        }
        if (!skipZero) {
          pushIssue({
            check: "zero_size",
            severity: "error",
            selector: compactSelector(el),
            detail: "visible interactive control has zero size (" + Math.round(r.width) + "x" + Math.round(r.height) + ")"
          });
        }
      }
    }

    // 3. Offscreen interactive controls (completely outside horizontal viewport).
    if (wantOffscreen && isInteractive && r.width > 0 && r.height > 0) {
      if ((r.right <= 0 || r.left >= vw) && !hasScrollAncestorX(el)) {
        pushIssue({
          check: "offscreen",
          severity: "error",
          selector: compactSelector(el),
          detail: "interactive control off-viewport horizontally (left=" + Math.round(r.left) + ", right=" + Math.round(r.right) + ", viewport_w=" + vw + ")"
        });
      }
    }

    // 4. Element horizontal overflow & viewport protrusion.
    if (wantOverflow && el !== docEl && el !== doc.body) {
      if (r.width > 0 && r.height > 0 && (r.right > vw + 1 || r.left < -1)) {
        var pe = nextParent(el);
        var parentProtruded = pe && reportedProtruding.has(pe);
        if (!hasClippedAncestorX(el)) {
          reportedProtruding.add(el);
          if (!parentProtruded) {
            var overPx = r.right > vw + 1 ? Math.round(r.right - vw) : Math.round(-r.left);
            pushIssue({
              check: "overflow",
              severity: "error",
              selector: compactSelector(el),
              detail: "extends beyond horizontal viewport (left=" + Math.round(r.left) + ", right=" + Math.round(r.right) + ", viewport_w=" + vw + ", +" + overPx + "px)"
            });
          }
        }
      }
      if (tagLow !== "input" && tagLow !== "textarea" && tagLow !== "select" && tagLow !== "svg" && el.clientWidth > 0) {
        var ox = cs.overflowX;
        if ((ox === "visible" || ox === "hidden") && cs.textOverflow !== "ellipsis" && el.scrollWidth > el.clientWidth + 2) {
          var childCovers = false;
          if (ox === "visible") {
            for (var ci = 0; ci < el.children.length; ci++) {
              var ch = el.children[ci];
              if (ch.scrollWidth >= el.scrollWidth - 1 && ch.getBoundingClientRect().width > el.clientWidth + 1) {
                childCovers = true;
                break;
              }
            }
          }
          if (!childCovers && !reportedProtruding.has(el)) {
            pushIssue({
              check: "overflow",
              severity: "error",
              selector: compactSelector(el),
              detail: "content overflow-x (" + ox + "): scrollWidth=" + el.scrollWidth + " > clientWidth=" + el.clientWidth + " (+" + (el.scrollWidth - el.clientWidth) + "px)"
            });
          }
        }
      }
    }

    // 5. WCAG 2.1 contrast on visible leaf text-bearing elements (Shadow DOM + exact ancestor opacity;
    //    skips inactive/disabled UI components per WCAG 2.1 SC 1.4.3).
    if (wantContrast && r.width > 0 && r.height > 0 && !isDisabledOrAncestor(el)) {
      var sample = "";
      for (var ni = 0; ni < el.childNodes.length; ni++) {
        var cn = el.childNodes[ni];
        if (cn.nodeType === 3) {
          var t = (cn.nodeValue || "").trim();
          if (t.length > 0) {
            sample = sample ? (sample + " " + t) : t;
          }
        }
      }
      if (sample.length > 0) {
        var fs = parseFloat(cs.fontSize) || 16;
        if (fs >= 1 && cs.webkitTextFillColor !== "rgba(0, 0, 0, 0)") {
          var fg = parseRGBA(cs.color);
          if (fg) {
            var fgBuf = { r: fg.r, g: fg.g, b: fg.b, a: fg.a };
            var bgBuf = { r: 0, g: 0, b: 0, a: 0 };
            var hasBgImg = false;
            var cur = el;
            while (cur && cur.nodeType === 1) {
              var ccs = getCS(cur);
              if (bgBuf.a < 0.999) {
                if (ccs.backgroundImage && ccs.backgroundImage !== "none") {
                  hasBgImg = true;
                  break;
                }
                var rawBg = ccs.backgroundColor;
                if (rawBg && rawBg !== "transparent" && rawBg !== "rgba(0, 0, 0, 0)") {
                  var bgc = parseRGBA(rawBg);
                  if (!bgc) {
                    // Fail-safe: never treat an unparsed non-transparent background as transparent!
                    hasBgImg = true;
                    break;
                  }
                  if (bgc.a > 0) {
                    fgBuf = blendOver(fgBuf, bgc);
                    bgBuf = blendOver(bgBuf, bgc);
                  }
                }
              }
              var curOp = parseFloat(ccs.opacity);
              if (isFinite(curOp) && curOp < 1) {
                curOp = Math.max(0, curOp);
                fgBuf = { r: fgBuf.r, g: fgBuf.g, b: fgBuf.b, a: fgBuf.a * curOp };
                bgBuf = { r: bgBuf.r, g: bgBuf.g, b: bgBuf.b, a: bgBuf.a * curOp };
              }
              cur = nextParent(cur);
            }
            if (!hasBgImg) {
              var canvasWhite = { r: 255, g: 255, b: 255, a: 1 };
              var effBg = blendOver(bgBuf, canvasWhite);
              var effFg = blendOver(fgBuf, canvasWhite);
              var l1 = lum(effFg);
              var l2 = lum(effBg);
              var ratio = (Math.max(l1, l2) + 0.05) / (Math.min(l1, l2) + 0.05);
              var fwRaw = cs.fontWeight;
              var fw = parseInt(fwRaw, 10);
              if (!isFinite(fw)) fw = (fwRaw === "bold" || fwRaw === "bolder") ? 700 : 400;
              var req = (fs >= 24 || (fs >= 18.66 && fw >= 700)) ? 3.0 : 4.5;
              if (ratio < req) {
                var ratioR = Math.round(ratio * 100) / 100;
                var compactSample = sample.replace(/\s+/g, " ");
                if (compactSample.length > 40) compactSample = compactSample.slice(0, 37) + "...";
                var fgStr = fmtRGB(effFg);
                var bgStr = fmtRGB(effBg);
                pushIssue({
                  check: "contrast",
                  severity: "warn",
                  selector: compactSelector(el),
                  detail: "contrast " + ratioR.toFixed(2) + ":1 < " + req.toFixed(1) + ":1 (" + fgStr + " on " + bgStr + ') "' + compactSample + '"',
                  ratio: ratioR,
                  required: req,
                  fg: fgStr,
                  bg: bgStr,
                  sample: compactSample
                });
              }
            }
          }
        }
      }
    }

    // Push children in reverse document order; prune closed <details> non-<summary> children and <svg> internals.
    if (el.tagName === "DETAILS" && !el.open) {
      var sum = firstDirectSummary(el);
      if (sum) stack.push(sum);
    } else if (!isSvgEl) {
      var kids = el.children;
      if (kids) {
        for (var ki = kids.length - 1; ki >= 0; ki--) {
          stack.push(kids[ki]);
        }
      }
    }
  }

  return {
    url: (win && win.location && win.location.href) || "",
    vw: vw,
    vh: vh,
    total_issues: totalIssues,
    truncated: (totalIssues > issues.length) || nodesTruncated,
    issues: issues
  };
}`

// =============================================================================
// Core Driver APIs: inspect_element, audit_layout, E2E style/overflow helpers
// =============================================================================

@(private = "file", require_results)
parse_quad_bounds :: proc(arr: []json.Value) -> (min_x, max_x, min_y, max_y: f64, axis_aligned: bool, ok: bool) {
	if len(arr) < 8 {
		return 0, 0, 0, 0, false, false
	}
	q: [8]f64
	for i in 0 ..< 8 {
		v, vok := json.value_number(&arr[i])
		if !vok {
			return 0, 0, 0, 0, false, false
		}
		q[i] = v
	}
	// Axis-aligned check: top edge horizontal (y0==y1) and left edge vertical (x0==x3).
	aligned := math.abs(q[1] - q[3]) < 0.05 && math.abs(q[0] - q[6]) < 0.05
	min_x = min(min(q[0], q[2]), min(q[4], q[6]))
	max_x = max(max(q[0], q[2]), max(q[4], q[6]))
	min_y = min(min(q[1], q[3]), min(q[5], q[7]))
	max_y = max(max(q[1], q[3]), max(q[5], q[7]))
	return min_x, max_x, min_y, max_y, aligned, true
}

// Fetch CDP DOM.getBoxModel when available (silently returning false for display:none or rotated elements).
@(private = "file")
try_fetch_cdp_box_model :: proc(
	s: ^Session,
	target_sid: string,
	object_id: string,
	timeout_ms: int,
	margin_out: ^[4]f64,
	padding_out: ^[4]f64,
	border_out: ^[4]f64,
	allocator: mem.Allocator,
) -> bool {
	if target_sid != s.session_id {
		ensure_child_dom_enabled(s, target_sid)
	}
	bw: cdp.JSON_Writer
	if cdp.jw_init(&bw, 96 + len(object_id), allocator) != .None {
		return false
	}
	defer cdp.jw_destroy(&bw)
	cdp.jw_begin_object(&bw)
	cdp.jw_kv_string(&bw, "objectId", object_id)
	cdp.jw_end_object(&bw)

	eff_box_to := timeout_ms if timeout_ms > 0 else 3000
	res, err := cdp.call(s.cdp, target_sid, "DOM.getBoxModel", cdp.jw_string(&bw), eff_box_to, allocator)
	defer cdp.call_result_destroy(&res)
	if err != .None || !res.ok {
		return false
	}

	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 256 * 1024}) != nil {
		return false
	}
	defer arena.destroy(&a)

	obj, ok := cdp.parse_result_object(&a, res.raw_frame)
	if !ok {
		return false
	}
	model, mok := json.object_get_object(obj, "model")
	if !mok {
		return false
	}
	c_arr, cok := json.object_get_array(model, "content")
	p_arr, pok := json.object_get_array(model, "padding")
	b_arr, bok := json.object_get_array(model, "border")
	m_arr, mmok := json.object_get_array(model, "margin")
	if !cok || !pok || !bok || !mmok {
		return false
	}
	c_x0, c_x1, c_y0, c_y1, c_al, c_ok := parse_quad_bounds(c_arr)
	p_x0, p_x1, p_y0, p_y1, p_al, p_ok := parse_quad_bounds(p_arr)
	b_x0, b_x1, b_y0, b_y1, b_al, b_ok := parse_quad_bounds(b_arr)
	m_x0, m_x1, m_y0, m_y1, m_al, m_ok := parse_quad_bounds(m_arr)
	if !c_ok || !p_ok || !b_ok || !m_ok || !c_al || !p_al || !b_al || !m_al {
		return false
	}

	padding_out^ = {
		max(0.0, c_y0 - p_y0),
		max(0.0, p_x1 - c_x1),
		max(0.0, p_y1 - c_y1),
		max(0.0, c_x0 - p_x0),
	}
	border_out^ = {
		max(0.0, p_y0 - b_y0),
		max(0.0, b_x1 - p_x1),
		max(0.0, b_y1 - p_y1),
		max(0.0, p_x0 - b_x0),
	}
	margin_out^ = {
		b_y0 - m_y0,
		m_x1 - b_x1,
		m_y1 - b_y1,
		b_x0 - m_x0,
	}
	return true
}

// Strip one or more trailing `!important` annotations (case-insensitive) from a CDP CSSProperty value.
@(private, require_results)
strip_trailing_important :: proc(raw: string) -> (cleaned: string, had_important: bool) {
	s := strings.trim_space(raw)
	if len(s) < len("!important") {
		return s, false
	}
	had := false
	for {
		trimmed := strings.trim_right_space(s)
		if len(trimmed) < 9 || !strings.equal_fold(trimmed[len(trimmed) - 9:], "important") {
			break
		}
		before_imp := strings.trim_right_space(trimmed[:len(trimmed) - 9])
		if len(before_imp) == 0 || before_imp[len(before_imp) - 1] != '!' {
			break
		}
		s = strings.trim_right_space(before_imp[:len(before_imp) - 1])
		had = true
	}
	return s, had
}

@(private = "file")
extract_decls_from_css_style :: proc(
	style_obj: ^json.Object,
	var_set: ^map[string]struct{},
	collect_vars: bool,
	allocator: mem.Allocator,
) -> []Matched_Decl {
	if style_obj == nil {
		return nil
	}
	props_arr, pok := json.object_get_array(style_obj, "cssProperties")
	if !pok || len(props_arr) == 0 {
		return nil
	}

	// Detect whether this CSSStyle includes authored source ranges (authored rules vs UA rules).
	// When ranges exist, skip Chrome's synthetic shorthand-expanded longhands that lack a range.
	any_has_range := false
	for i in 0 ..< len(props_arr) {
		if po, ok := json.value_object(&props_arr[i]); ok {
			if _, hr := json.object_get_object(po, "range"); hr {
				any_has_range = true
				break
			}
		}
	}

	out, merr := make([dynamic]Matched_Decl, 0, len(props_arr), allocator)
	if merr != .None {
		return nil
	}

	for i in 0 ..< len(props_arr) {
		po, ok := json.value_object(&props_arr[i])
		if !ok {
			continue
		}
		disabled, _ := json.object_get_bool(po, "disabled")
		if disabled {
			continue
		}
		if parsed_ok, has_po := json.object_get_bool(po, "parsedOk"); has_po && !parsed_ok {
			continue
		}
		name, has_name := json.object_get_string(po, "name")
		if !has_name || len(name) == 0 {
			continue
		}
		val, _ := json.object_get_string(po, "value")

		if collect_vars && var_set != nil {
			if strings.has_prefix(name, "--") {
				if _, dup := var_set^[name]; !dup {
					if nc, cerr := strings.clone(name, allocator); cerr == .None {
						var_set^[nc] = {}
					}
				}
			}
			extract_css_var_refs(val, var_set, allocator)
		}

		_, has_range := json.object_get_object(po, "range")
		implicit, _ := json.object_get_bool(po, "implicit")
		if any_has_range {
			if !has_range {
				continue
			}
		} else if implicit {
			continue
		}

		// QA #5: Strip any trailing `!important` Chrome leaves in `CSSProperty.value` so text never emits `!important !important`!
		clean_val, val_had_imp := strip_trailing_important(val)
		important, _ := json.object_get_bool(po, "important")
		important = important || val_had_imp

		// RT-3 P1-6: Capture expanded `longhandProperties` from CDP shorthands for exact cascade overrides!
		longhands_slice: []string
		if lh_arr, has_lh := json.object_get_array(po, "longhandProperties"); has_lh && len(lh_arr) > 0 {
			lh_dyn, lh_err := make([dynamic]string, 0, len(lh_arr), allocator)
			if lh_err == .None {
				for li in 0 ..< len(lh_arr) {
					if lho, lok := json.value_object(&lh_arr[li]); lok {
						if lhn, has_lhn := json.object_get_string(lho, "name"); has_lhn && len(lhn) > 0 {
							lhnc, _ := strings.clone(lhn, allocator)
							_, _ = append(&lh_dyn, lhnc)
						}
					}
				}
				if len(lh_dyn) > 0 {
					longhands_slice = lh_dyn[:]
				} else {
					delete(lh_dyn)
				}
			}
		}

		nc, _ := strings.clone(name, allocator)
		vc, _ := strings.clone(clean_val, allocator)
		_, _ = append(&out, Matched_Decl{
			name      = nc,
			value     = vc,
			longhands = longhands_slice,
			important = important,
		})
	}
	return out[:]
}

@(private = "file")
collect_vars_from_css_style :: proc(
	style_obj: ^json.Object,
	var_set: ^map[string]struct{},
	allocator: mem.Allocator,
) {
	if style_obj == nil || var_set == nil {
		return
	}
	props_arr, pok := json.object_get_array(style_obj, "cssProperties")
	if !pok {
		return
	}
	for i in 0 ..< len(props_arr) {
		po, ok := json.value_object(&props_arr[i])
		if !ok {
			continue
		}
		disabled, _ := json.object_get_bool(po, "disabled")
		if disabled {
			continue
		}
		name, has_name := json.object_get_string(po, "name")
		if !has_name || len(name) == 0 {
			continue
		}
		if strings.has_prefix(name, "--") {
			if _, dup := var_set^[name]; !dup {
				if nc, cerr := strings.clone(name, allocator); cerr == .None {
					var_set^[nc] = {}
				}
			}
		}
		if val, has_v := json.object_get_string(po, "value"); has_v && len(val) > 0 {
			extract_css_var_refs(val, var_set, allocator)
		}
	}
}

@(private = "file", require_results)
format_rule_source_location :: proc(
	s: ^Session,
	target_sid: string,
	origin: string,
	style_sheet_id: string,
	rule_start_line: i64,
	has_range: bool,
	allocator: mem.Allocator,
) -> string {
	if origin == "user-agent" {
		c, _ := strings.clone("user-agent", allocator)
		return c
	}
	if len(style_sheet_id) > 0 {
		if meta, found := cdp.session_stylesheet_lookup(s.cdp, target_sid, style_sheet_id, allocator); found {
			defer cdp.style_sheet_meta_destroy(&meta, allocator)
			// RT-3 P1-7: Respect Vite/Svelte inline `<style>` tags annotated with `/*# sourceURL=... */` (`hasSourceURL: true`)!
			if (meta.is_inline && !meta.has_source_url) || len(meta.source_url) == 0 {
				line := meta.start_line + rule_start_line + 1
				if has_range || meta.start_line > 0 {
					return fmt.aprintf("<style>:%d", line, allocator = allocator)
				}
				c, _ := strings.clone("<style>", allocator)
				return c
			}
			base := url_source_basename(meta.source_url)
			if len(base) == 0 {
				base = meta.source_url
			}
			if has_range {
				return fmt.aprintf("%s:%d", base, rule_start_line + 1, allocator = allocator)
			}
			c, _ := strings.clone(base, allocator)
			return c
		}
	}
	if origin == "injected" {
		c, _ := strings.clone("<injected>", allocator)
		return c
	}
	c, _ := strings.clone("<style>", allocator)
	return c
}

// Inspect any element matched by a Mimir locator (`@e3`, `role=...`, CSS, Open Shadow DOM `>>`,
// same-origin `<iframe>` `>>`, AND cross-origin OOPIF `iframe >> ...`).
// Intentionally does NOT require actionability so hidden / 0x0 / obscured / disabled elements can be debugged!
@(require_results)
inspect_element :: proc(
	s: ^Session,
	selector: string,
	opts: Inspect_Options = {},
	allocator: mem.Allocator = {},
) -> (Inspect_Result, Driver_Error) {
	if s == nil || s.cdp == nil || len(strings.trim_space(selector)) == 0 {
		return {}, .Invalid_Argument
	}
	clear_session_error(s)
	alloc := allocator if allocator.procedure != nil else s.allocator
	call_timeout := opts.timeout_ms if opts.timeout_ms > 0 else effective_timeout(s, 0)

	prop_list, is_all_props, props_ok := parse_inspect_props_spec(opts.props, alloc)
	if !props_ok {
		msg := fmt.aprintf("invalid props specification %q", opts.props, allocator = alloc)
		set_session_error(s, msg)
		delete(msg, alloc)
		return {}, .Invalid_Argument
	}
	defer {
		for p in prop_list { delete(p, alloc) }
		delete(prop_list, alloc)
	}

	// Resolve locator without actionability gating (works for display:none, 0x0, Shadow DOM, OOPIFs!).
	resolved, rerr := resolve_locator_target(s, selector, alloc)
	if rerr != .None {
		return {}, rerr
	}
	defer {
		release_step_objects_on(s, resolved.owner_session_id)
		resolved_target_object_destroy(&resolved)
	}
	target_sid := resolved.owner_session_id if len(resolved.owner_session_id) > 0 else s.session_id

	// 1. Single JS pass: target identity, geometry, overflow, computed box fallback, and requested computed props.
	cw: cdp.JSON_Writer
	if cdp.jw_init(&cw, len(JS_INSPECT_ELEMENT_FN) + 512, alloc) != .None {
		return {}, .Alloc_Failed
	}
	defer cdp.jw_destroy(&cw)
	cdp.jw_begin_object(&cw)
	cdp.jw_kv_string(&cw, "objectId", resolved.object_id)
	cdp.jw_kv_string(&cw, "functionDeclaration", JS_INSPECT_ELEMENT_FN + MIMIR_CDP_SOURCE_URL_COMMENT)
	cdp.jw_key(&cw, "arguments")
	cdp.jw_begin_array(&cw)
	cdp.jw_begin_object(&cw)
	cdp.jw_key(&cw, "value")
	cdp.jw_begin_array(&cw)
	for p in prop_list {
		cdp.jw_string_val(&cw, p)
	}
	cdp.jw_end_array(&cw)
	cdp.jw_end_object(&cw)
	cdp.jw_begin_object(&cw)
	cdp.jw_kv_bool(&cw, "value", is_all_props)
	cdp.jw_end_object(&cw)
	cdp.jw_begin_object(&cw)
	cdp.jw_kv_int(&cw, "value", i64(s.viewport_width))
	cdp.jw_end_object(&cw)
	cdp.jw_begin_object(&cw)
	cdp.jw_kv_int(&cw, "value", i64(s.viewport_height))
	cdp.jw_end_object(&cw)
	cdp.jw_end_array(&cw)
	cdp.jw_kv_bool(&cw, "returnByValue", true)
	cdp.jw_end_object(&cw)

	js_res, js_err := cdp.call(s.cdp, target_sid, "Runtime.callFunctionOn", cdp.jw_string(&cw), call_timeout, alloc)
	defer cdp.call_result_destroy(&js_res)
	if js_err != .None || !js_res.ok {
		set_session_error(s, js_res.remote_error_msg)
		return {}, .CDP_Failed
	}

	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 2 * mem.Megabyte}) != nil {
		return {}, .Alloc_Failed
	}
	defer arena.destroy(&a)

	js_obj, js_ok := cdp.parse_result_object(&a, js_res.raw_frame)
	if !js_ok {
		return {}, .CDP_Failed
	}
	r_obj, r_ok := json.object_get_object(js_obj, "result")
	if !r_ok {
		return {}, .CDP_Failed
	}
	val_obj, v_ok := json.object_get_object(r_obj, "value")
	if !v_ok {
		return {}, .CDP_Failed
	}

	sel_c, _ := strings.clone(selector, alloc)
	tag_s, _ := json.object_get_string(val_obj, "tag")
	id_s, _ := json.object_get_string(val_obj, "id")
	cls_s, _ := json.object_get_string(val_obj, "classes")
	tag_c, _ := strings.clone(tag_s, alloc)
	id_c, _ := strings.clone(id_s, alloc)
	cls_c, _ := strings.clone(cls_s, alloc)

	out := Inspect_Result{
		selector   = sel_c,
		tag        = tag_c,
		id         = id_c,
		classes    = cls_c,
		has_matched = opts.matched,
		has_vars    = opts.vars,
		allocator  = alloc,
	}
	out.x, _ = json.object_get_number(val_obj, "x")
	out.y, _ = json.object_get_number(val_obj, "y")
	out.width, _ = json.object_get_number(val_obj, "width")
	out.height, _ = json.object_get_number(val_obj, "height")
	out.viewport_w, _ = json.object_get_number(val_obj, "vw")
	out.viewport_h, _ = json.object_get_number(val_obj, "vh")
	out.off_viewport, _ = json.object_get_bool(val_obj, "off_viewport")
	out.scroll_w, _ = json.object_get_number(val_obj, "scroll_w")
	out.client_w, _ = json.object_get_number(val_obj, "client_w")
	out.scroll_h, _ = json.object_get_number(val_obj, "scroll_h")
	out.client_h, _ = json.object_get_number(val_obj, "client_h")
	out.overflow_x, _ = json.object_get_bool(val_obj, "overflow_x")
	out.overflow_y, _ = json.object_get_bool(val_obj, "overflow_y")

	read_4_floats :: proc(obj: ^json.Object, key: string) -> [4]f64 {
		res: [4]f64
		if arr, ok := json.object_get_array(obj, key); ok {
			for i in 0 ..< min(len(arr), 4) {
				res[i], _ = json.value_number(&arr[i])
			}
		}
		return res
	}
	out.margin = read_4_floats(val_obj, "margin")
	out.padding = read_4_floats(val_obj, "padding")
	out.border = read_4_floats(val_obj, "border")

	if comp_arr, cok := json.object_get_array(val_obj, "computed"); cok && len(comp_arr) > 0 {
		comp_dyn, cmerr := make([dynamic]Style_Prop, 0, len(comp_arr), alloc)
		if cmerr == .None {
			for i in 0 ..< len(comp_arr) {
				if pair, pok := json.value_array(&comp_arr[i]); pok && len(pair) >= 2 {
					pn, _ := json.value_string(&pair[0])
					pv, _ := json.value_string(&pair[1])
					if len(pn) > 0 {
						pnc, _ := strings.clone(pn, alloc)
						pvc, _ := strings.clone(pv, alloc)
						_, _ = append(&comp_dyn, Style_Prop{name = pnc, value = pvc})
					}
				}
			}
			out.computed = comp_dyn[:]
		}
	}

	// 2. Try CDP DOM.getBoxModel (gracefully falls back to computed box on display:none / rotated boxes).
	cdp_m, cdp_p, cdp_b: [4]f64
	if try_fetch_cdp_box_model(s, target_sid, resolved.object_id, call_timeout, &cdp_m, &cdp_p, &cdp_b, alloc) {
		out.margin = cdp_m
		out.padding = cdp_p
		out.border = cdp_b
		out.box_from_cdp = true
	}

	// 3. Matched CSS rules & custom properties (lazy CSS.enable ONLY when requested!).
	if opts.matched || opts.vars {
		if css_err := ensure_css_enabled(s, target_sid, call_timeout); css_err != .None {
			inspect_result_destroy(&out)
			return {}, css_err
		}

		// Prime DOM document handle (depth: 0, pierce: true) so DOM.requestNode always succeeds
		// across navigations, Shadow DOM roots, and OOPIF child sessions.
		doc_res, _ := cdp.call(s.cdp, target_sid, "DOM.getDocument", `{"depth":0,"pierce":true}`, call_timeout, alloc)
		cdp.call_result_destroy(&doc_res)

		// Request DOM nodeId from RemoteObject objectId.
		rnw: cdp.JSON_Writer
		if cdp.jw_init(&rnw, 96 + len(resolved.object_id), alloc) != .None {
			inspect_result_destroy(&out)
			return {}, .Alloc_Failed
		}
		cdp.jw_begin_object(&rnw)
		cdp.jw_kv_string(&rnw, "objectId", resolved.object_id)
		cdp.jw_end_object(&rnw)
		rn_res, rn_err := cdp.call(s.cdp, target_sid, "DOM.requestNode", cdp.jw_string(&rnw), call_timeout, alloc)
		cdp.jw_destroy(&rnw)
		defer cdp.call_result_destroy(&rn_res)

		node_id := i64(0)
		if rn_err == .None && rn_res.ok {
			arena.reset(&a)
			if rn_obj, rn_ok := cdp.parse_result_object(&a, rn_res.raw_frame); rn_ok {
				node_id, _ = json.object_get_int(rn_obj, "nodeId")
			}
		}

		if node_id > 0 {
			msw: cdp.JSON_Writer
			if cdp.jw_init(&msw, 64, alloc) != .None {
				inspect_result_destroy(&out)
				return {}, .Alloc_Failed
			}
			cdp.jw_begin_object(&msw)
			cdp.jw_kv_int(&msw, "nodeId", node_id)
			cdp.jw_end_object(&msw)
			ms_res, ms_err := cdp.call(s.cdp, target_sid, "CSS.getMatchedStylesForNode", cdp.jw_string(&msw), call_timeout, alloc)
			cdp.jw_destroy(&msw)
			defer cdp.call_result_destroy(&ms_res)

			if ms_err == .None && ms_res.ok {
				arena.reset(&a)
				if ms_obj, ms_ok := cdp.parse_result_object(&a, ms_res.raw_frame); ms_ok {
					var_set, vserr := make(map[string]struct{}, 16, alloc)
					defer {
						for k in var_set { delete(k, alloc) }
						delete(var_set)
					}
					have_var_set := (vserr == .None) && opts.vars

					// Collect matched rules in ascending cascade order (lowest -> highest -> inlineStyle).
					rules_dyn, rmerr := make([dynamic]Matched_Rule, 0, 16, alloc)
					if rmerr == .None {
						if m_arr, mok := json.object_get_array(ms_obj, "matchedCSSRules"); mok {
							for i in 0 ..< len(m_arr) {
								match_obj, m_ok := json.value_object(&m_arr[i])
								if !m_ok { continue }
								rule_obj, r_ok2 := json.object_get_object(match_obj, "rule")
								if !r_ok2 { continue }
								origin, _ := json.object_get_string(rule_obj, "origin")
								style_obj, s_ok := json.object_get_object(rule_obj, "style")
								if !s_ok { continue }

								if origin == "user-agent" && !opts.include_ua {
									if have_var_set {
										collect_vars_from_css_style(style_obj, &var_set, alloc)
									}
									continue
								}

								if !opts.matched {
									if have_var_set {
										collect_vars_from_css_style(style_obj, &var_set, alloc)
									}
									continue
								}

								decls := extract_decls_from_css_style(style_obj, &var_set if have_var_set else nil, have_var_set, alloc)
								if len(decls) == 0 {
									delete(decls, alloc)
									continue
								}

								sel_text := ""
								rule_line := i64(0)
								has_range := false
								if sl_obj, sl_ok := json.object_get_object(rule_obj, "selectorList"); sl_ok {
									sel_text, _ = json.object_get_string(sl_obj, "text")
									if sels_arr, sa_ok := json.object_get_array(sl_obj, "selectors"); sa_ok && len(sels_arr) > 0 {
										if s0, s0_ok := json.value_object(&sels_arr[0]); s0_ok {
											if rng, rng_ok := json.object_get_object(s0, "range"); rng_ok {
												if ln_f, ln_ok := json.object_get_number(rng, "startLine"); ln_ok {
													rule_line = i64(ln_f)
													has_range = true
												}
											}
										}
									}
								}
								if !has_range {
									if rng, rng_ok := json.object_get_object(style_obj, "range"); rng_ok {
										if ln_f, ln_ok := json.object_get_number(rng, "startLine"); ln_ok {
											rule_line = i64(ln_f)
											has_range = true
										}
									}
								}
								ss_id, _ := json.object_get_string(rule_obj, "styleSheetId")
								if len(ss_id) == 0 {
									ss_id, _ = json.object_get_string(style_obj, "styleSheetId")
								}

								src_loc := format_rule_source_location(s, target_sid, origin, ss_id, rule_line, has_range, alloc)
								sel_c2, _ := strings.clone(sel_text, alloc)
								org_c, _ := strings.clone(origin, alloc)
								_, _ = append(&rules_dyn, Matched_Rule{
									selector     = sel_c2,
									source       = src_loc,
									origin       = org_c,
									is_inline    = false,
									declarations = decls,
								})
							}
						}

						// Inline style comes LAST in ascending cascade order (highest normal & !important priority).
						if inline_obj, iok := json.object_get_object(ms_obj, "inlineStyle"); iok {
							if opts.matched {
								decls := extract_decls_from_css_style(inline_obj, &var_set if have_var_set else nil, have_var_set, alloc)
								if len(decls) > 0 {
									sel_in, _ := strings.clone("inline", alloc)
									src_in, _ := strings.clone("inline", alloc)
									org_in, _ := strings.clone("inline", alloc)
									_, _ = append(&rules_dyn, Matched_Rule{
										selector     = sel_in,
										source       = src_in,
										origin       = org_in,
										is_inline    = true,
										declarations = decls,
									})
								} else {
									delete(decls, alloc)
								}
							} else if have_var_set {
								collect_vars_from_css_style(inline_obj, &var_set, alloc)
							}
						}

						if opts.matched {
							compute_cascade_overrides(rules_dyn[:], alloc)

							// Reverse to highest-priority first (inline -> highest specificity -> lowest) and cap cleanly!
							total_rules := len(rules_dyn)
							out.matched_total = total_rules
							keep := min(total_rules, INSPECT_MAX_MATCHED_RULES)
							out.matched_capped = total_rules > keep

							if keep > 0 {
								kept, kerr := make([]Matched_Rule, keep, alloc)
								if kerr == .None {
									for k_idx in 0 ..< keep {
										kept[k_idx] = rules_dyn[total_rules - 1 - k_idx]
									}
									// Destroy dropped lowest-specificity rules beyond cap.
									for drop_idx in 0 ..< (total_rules - keep) {
										mr := rules_dyn[drop_idx]
										delete(mr.selector, alloc)
										delete(mr.source, alloc)
										delete(mr.origin, alloc)
										for d in mr.declarations {
											delete(d.name, alloc)
											delete(d.value, alloc)
											for lh in d.longhands {
												delete(lh, alloc)
											}
											delete(d.longhands, alloc)
										}
										delete(mr.declarations, alloc)
									}
									out.matched_rules = kept
								} else {
									for mr in rules_dyn {
										delete(mr.selector, alloc)
										delete(mr.source, alloc)
										delete(mr.origin, alloc)
										for d in mr.declarations {
											delete(d.name, alloc)
											delete(d.value, alloc)
											for lh in d.longhands {
												delete(lh, alloc)
											}
											delete(d.longhands, alloc)
										}
										delete(mr.declarations, alloc)
									}
								}
							}
						}
						delete(rules_dyn)
					}

					// Collect inherited custom properties (`:root`, parent elements, etc.) when `opts.vars`.
					if have_var_set {
						if inh_arr, iok := json.object_get_array(ms_obj, "inherited"); iok {
							for i in 0 ..< len(inh_arr) {
								inh_obj, ih_ok := json.value_object(&inh_arr[i])
								if !ih_ok { continue }
								if isty, is_ok := json.object_get_object(inh_obj, "inlineStyle"); is_ok {
									collect_vars_from_css_style(isty, &var_set, alloc)
								}
								if im_arr, im_ok := json.object_get_array(inh_obj, "matchedCSSRules"); im_ok {
									for j in 0 ..< len(im_arr) {
										m_o, m_ok2 := json.value_object(&im_arr[j])
										if !m_ok2 { continue }
										if ro, r_ok3 := json.object_get_object(m_o, "rule"); r_ok3 {
											if so, s_ok3 := json.object_get_object(ro, "style"); s_ok3 {
												collect_vars_from_css_style(so, &var_set, alloc)
											}
										}
									}
								}
							}
						}

						if len(var_set) > 0 {
							names_dyn, nerr := make([dynamic]string, 0, len(var_set), alloc)
							if nerr == .None {
								defer delete(names_dyn)
								for k in var_set {
									_, _ = append(&names_dyn, k)
								}
								slice.sort(names_dyn[:])

								vw: cdp.JSON_Writer
								if cdp.jw_init(&vw, len(JS_RESOLVE_VARS_FN) + 256, alloc) == .None {
									defer cdp.jw_destroy(&vw)
									cdp.jw_begin_object(&vw)
									cdp.jw_kv_string(&vw, "objectId", resolved.object_id)
									cdp.jw_kv_string(&vw, "functionDeclaration", JS_RESOLVE_VARS_FN + MIMIR_CDP_SOURCE_URL_COMMENT)
									cdp.jw_key(&vw, "arguments")
									cdp.jw_begin_array(&vw)
									cdp.jw_begin_object(&vw)
									cdp.jw_key(&vw, "value")
									cdp.jw_begin_array(&vw)
									for vn in names_dyn {
										cdp.jw_string_val(&vw, vn)
									}
									cdp.jw_end_array(&vw)
									cdp.jw_end_object(&vw)
									cdp.jw_end_array(&vw)
									cdp.jw_kv_bool(&vw, "returnByValue", true)
									cdp.jw_end_object(&vw)

									vres, verr := cdp.call(s.cdp, target_sid, "Runtime.callFunctionOn", cdp.jw_string(&vw), call_timeout, alloc)
									defer cdp.call_result_destroy(&vres)
									if verr == .None && vres.ok {
										arena.reset(&a)
										if v_root, vr_ok := cdp.parse_result_object(&a, vres.raw_frame); vr_ok {
											if v_res, vr_ok2 := json.object_get_object(v_root, "result"); vr_ok2 {
												if v_arr, va_ok := json.object_get_array(v_res, "value"); va_ok {
													vars_dyn, vd_err := make([dynamic]Style_Prop, 0, len(names_dyn), alloc)
													if vd_err == .None {
														for idx in 0 ..< min(len(names_dyn), len(v_arr)) {
															vv, _ := json.value_string(&v_arr[idx])
															if len(vv) == 0 {
																continue
															}
															nc, _ := strings.clone(names_dyn[idx], alloc)
															vc, _ := strings.clone(vv, alloc)
															_, _ = append(&vars_dyn, Style_Prop{name = nc, value = vc})
														}
														out.vars = vars_dyn[:]
													}
												}
											}
										}
									}
								}
							}
						}
					}
				}
			}
		}
	}

	return out, .None
}

// Single-pass layout & accessibility contrast audit across the page (or scoped to `opts.selector`).
@(require_results)
audit_layout :: proc(
	s: ^Session,
	opts: Audit_Options = {},
	allocator: mem.Allocator = {},
) -> (Audit_Result, Driver_Error) {
	if s == nil || s.cdp == nil {
		return {}, .Invalid_Argument
	}
	clear_session_error(s)
	alloc := allocator if allocator.procedure != nil else s.allocator
	call_timeout := opts.timeout_ms if opts.timeout_ms > 0 else effective_timeout(s, 0)

	want_overflow, want_zero_size, want_contrast, want_offscreen, bad_tok, checks_ok := parse_audit_checks_csv(opts.checks)
	if !checks_ok {
		msg := fmt.aprintf(
			"invalid audit check %q (expected CSV of overflow,zero_size,contrast,offscreen)",
			bad_tok,
			allocator = alloc,
		)
		set_session_error(s, msg)
		delete(msg, alloc)
		return {}, .Invalid_Argument
	}

	max_issues := opts.max_issues if opts.max_issues > 0 else AUDIT_DEFAULT_MAX_ISSUES

	// Build JSON options argument for JS_AUDIT_LAYOUT_FN.
	ow: cdp.JSON_Writer
	if cdp.jw_init(&ow, 160, alloc) != .None {
		return {}, .Alloc_Failed
	}
	defer cdp.jw_destroy(&ow)
	cdp.jw_begin_object(&ow)
	cdp.jw_kv_bool(&ow, "overflow", want_overflow)
	cdp.jw_kv_bool(&ow, "zero_size", want_zero_size)
	cdp.jw_kv_bool(&ow, "contrast", want_contrast)
	cdp.jw_kv_bool(&ow, "offscreen", want_offscreen)
	cdp.jw_kv_bool(&ow, "scoped", len(strings.trim_space(opts.selector)) > 0)
	cdp.jw_kv_int(&ow, "max_issues", i64(max_issues))
	cdp.jw_kv_int(&ow, "viewport_w", i64(s.viewport_width))
	cdp.jw_kv_int(&ow, "viewport_h", i64(s.viewport_height))
	cdp.jw_end_object(&ow)

	raw_frame := ""
	cdp_res: cdp.Call_Result
	defer cdp.call_result_destroy(&cdp_res)

	if len(strings.trim_space(opts.selector)) > 0 {
		resolved, rerr := resolve_locator_target(s, opts.selector, alloc)
		if rerr != .None {
			return {}, rerr
		}
		defer {
			release_step_objects_on(s, resolved.owner_session_id)
			resolved_target_object_destroy(&resolved)
		}
		target_sid := resolved.owner_session_id if len(resolved.owner_session_id) > 0 else s.session_id

		cw: cdp.JSON_Writer
		if cdp.jw_init(&cw, len(JS_AUDIT_LAYOUT_FN) + 256, alloc) != .None {
			return {}, .Alloc_Failed
		}
		defer cdp.jw_destroy(&cw)
		cdp.jw_begin_object(&cw)
		cdp.jw_kv_string(&cw, "objectId", resolved.object_id)
		cdp.jw_kv_string(&cw, "functionDeclaration", JS_AUDIT_LAYOUT_FN + MIMIR_CDP_SOURCE_URL_COMMENT)
		cdp.jw_key(&cw, "arguments")
		cdp.jw_begin_array(&cw)
		cdp.jw_begin_object(&cw)
		cdp.jw_kv_raw(&cw, "value", cdp.jw_string(&ow))
		cdp.jw_end_object(&cw)
		cdp.jw_end_array(&cw)
		cdp.jw_kv_bool(&cw, "returnByValue", true)
		cdp.jw_end_object(&cw)

		res, err := cdp.call(s.cdp, target_sid, "Runtime.callFunctionOn", cdp.jw_string(&cw), call_timeout, alloc)
		cdp_res = res
		if err != .None || !cdp_res.ok {
			set_session_error(s, cdp_res.remote_error_msg)
			return {}, .CDP_Failed
		}
		raw_frame = cdp_res.raw_frame
	} else {
		expr := fmt.aprintf("(%s).call(document.documentElement, %s)%s", JS_AUDIT_LAYOUT_FN, cdp.jw_string(&ow), MIMIR_CDP_SOURCE_URL_COMMENT, allocator = alloc)
		defer delete(expr, alloc)

		ew: cdp.JSON_Writer
		if cdp.jw_init(&ew, len(expr) + 96, alloc) != .None {
			return {}, .Alloc_Failed
		}
		defer cdp.jw_destroy(&ew)
		cdp.jw_begin_object(&ew)
		cdp.jw_kv_string(&ew, "expression", expr)
		cdp.jw_kv_bool(&ew, "returnByValue", true)
		cdp.jw_end_object(&ew)

		res, err := cdp.call(s.cdp, s.session_id, "Runtime.evaluate", cdp.jw_string(&ew), call_timeout, alloc)
		cdp_res = res
		if err != .None || !cdp_res.ok {
			set_session_error(s, cdp_res.remote_error_msg)
			return {}, .CDP_Failed
		}
		raw_frame = cdp_res.raw_frame
	}

	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 2 * mem.Megabyte}) != nil {
		return {}, .Alloc_Failed
	}
	defer arena.destroy(&a)

	root_obj, rok := cdp.parse_result_object(&a, raw_frame)
	if !rok {
		return {}, .CDP_Failed
	}
	r_obj, r_ok := json.object_get_object(root_obj, "result")
	if !r_ok {
		return {}, .CDP_Failed
	}
	v_obj, v_ok := json.object_get_object(r_obj, "value")
	if !v_ok {
		return {}, .CDP_Failed
	}

	url_s, _ := json.object_get_string(v_obj, "url")
	vw, _ := json.object_get_number(v_obj, "vw")
	vh, _ := json.object_get_number(v_obj, "vh")
	total_i, _ := json.object_get_int(v_obj, "total_issues")
	trunc, _ := json.object_get_bool(v_obj, "truncated")

	checks_label := strings.trim_space(opts.checks)
	if len(checks_label) == 0 {
		checks_label = "overflow,zero_size,contrast,offscreen"
	}

	url_c, _ := strings.clone(url_s, alloc)
	scope_c, _ := strings.clone(strings.trim_space(opts.selector), alloc)
	checks_c, _ := strings.clone(checks_label, alloc)

	issues_slice: []Audit_Issue
	if iss_arr, iok := json.object_get_array(v_obj, "issues"); iok && len(iss_arr) > 0 {
		iss_dyn, imerr := make([dynamic]Audit_Issue, 0, len(iss_arr), alloc)
		if imerr == .None {
			for i in 0 ..< len(iss_arr) {
				io_obj, io_ok := json.value_object(&iss_arr[i])
				if !io_ok { continue }
				chk, _ := json.object_get_string(io_obj, "check")
				sev, _ := json.object_get_string(io_obj, "severity")
				sel, _ := json.object_get_string(io_obj, "selector")
				det, _ := json.object_get_string(io_obj, "detail")
				ratio, _ := json.object_get_number(io_obj, "ratio")
				req, _ := json.object_get_number(io_obj, "required")
				fg, _ := json.object_get_string(io_obj, "fg")
				bg, _ := json.object_get_string(io_obj, "bg")
				samp, _ := json.object_get_string(io_obj, "sample")

				chk_c, _ := strings.clone(chk, alloc)
				sev_c, _ := strings.clone(sev, alloc)
				sel_c, _ := strings.clone(sel, alloc)
				det_c, _ := strings.clone(det, alloc)
				fg_c, _ := strings.clone(fg, alloc)
				bg_c, _ := strings.clone(bg, alloc)
				samp_c, _ := strings.clone(samp, alloc)
				_, _ = append(&iss_dyn, Audit_Issue{
					check    = chk_c,
					severity = sev_c,
					selector = sel_c,
					detail   = det_c,
					ratio    = ratio,
					required = req,
					fg       = fg_c,
					bg       = bg_c,
					sample   = samp_c,
				})
			}
			issues_slice = iss_dyn[:]
		}
	}

	return Audit_Result{
		url          = url_c,
		viewport_w   = vw,
		viewport_h   = vh,
		scope        = scope_c,
		checks       = checks_c,
		total_issues = int(total_i),
		truncated    = trunc,
		issues       = issues_slice,
		allocator    = alloc,
	}, .None
}

// Lightweight E2E helper: read a single computed CSS property (standard OR `--*` custom property)
// across Shadow DOM, same-origin iframes, and cross-origin OOPIFs!
@(require_results)
read_computed_style_prop :: proc(
	s: ^Session,
	selector: string,
	prop: string,
	timeout_ms: int = 0,
	allocator: mem.Allocator = {},
) -> (val: string, err: Driver_Error) {
	if s == nil || s.cdp == nil || len(strings.trim_space(selector)) == 0 || len(strings.trim_space(prop)) == 0 {
		return "", .Invalid_Argument
	}
	clear_session_error(s)
	alloc := allocator if allocator.procedure != nil else s.allocator
	call_timeout := timeout_ms if timeout_ms > 0 else effective_timeout(s, 0)

	resolved, rerr := resolve_locator_target(s, selector, alloc)
	if rerr != .None {
		return "", rerr
	}
	defer {
		release_step_objects_on(s, resolved.owner_session_id)
		resolved_target_object_destroy(&resolved)
	}
	target_sid := resolved.owner_session_id if len(resolved.owner_session_id) > 0 else s.session_id

	cw: cdp.JSON_Writer
	if cdp.jw_init(&cw, len(JS_READ_STYLE_PROP_FN) + len(prop) + 128, alloc) != .None {
		return "", .Alloc_Failed
	}
	defer cdp.jw_destroy(&cw)
	cdp.jw_begin_object(&cw)
	cdp.jw_kv_string(&cw, "objectId", resolved.object_id)
	cdp.jw_kv_string(&cw, "functionDeclaration", JS_READ_STYLE_PROP_FN + MIMIR_CDP_SOURCE_URL_COMMENT)
	cdp.jw_key(&cw, "arguments")
	cdp.jw_begin_array(&cw)
	cdp.jw_begin_object(&cw)
	cdp.jw_kv_string(&cw, "value", strings.trim_space(prop))
	cdp.jw_end_object(&cw)
	cdp.jw_end_array(&cw)
	cdp.jw_kv_bool(&cw, "returnByValue", true)
	cdp.jw_end_object(&cw)

	res, cerr := cdp.call(s.cdp, target_sid, "Runtime.callFunctionOn", cdp.jw_string(&cw), call_timeout, alloc)
	defer cdp.call_result_destroy(&res)
	if cerr != .None || !res.ok {
		set_session_error(s, res.remote_error_msg)
		return "", .CDP_Failed
	}

	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 256 * 1024}) != nil {
		return "", .Alloc_Failed
	}
	defer arena.destroy(&a)

	obj, ok := cdp.parse_result_object(&a, res.raw_frame)
	if !ok {
		return "", .CDP_Failed
	}
	ro, rok := json.object_get_object(obj, "result")
	if !rok {
		return "", .CDP_Failed
	}
	v, _ := json.object_get_string(ro, "value")
	vc, aerr := strings.clone(v, alloc)
	if aerr != .None {
		return "", .Alloc_Failed
	}
	return vc, .None
}

// Lightweight E2E helper: verify no scroll overflow along `axis` (`"x"` default, `"y"`, `"both"`).
// When `selector == ""`, inspects `document.documentElement`.
@(require_results)
check_no_overflow :: proc(
	s: ^Session,
	selector: string = "",
	axis: string = "x",
	timeout_ms: int = 0,
	allocator: mem.Allocator = {},
) -> (ok: bool, detail: string, err: Driver_Error) {
	if s == nil || s.cdp == nil {
		return false, "", .Invalid_Argument
	}
	clear_session_error(s)
	eff_axis := axis if len(axis) > 0 else "x"
	if eff_axis != "x" && eff_axis != "y" && eff_axis != "both" {
		return false, "", .Invalid_Argument
	}
	alloc := allocator if allocator.procedure != nil else s.allocator
	call_timeout := timeout_ms if timeout_ms > 0 else effective_timeout(s, 0)

	cdp_res: cdp.Call_Result
	defer cdp.call_result_destroy(&cdp_res)
	raw_frame := ""
	target_label := "document"
	is_doc_check := len(strings.trim_space(selector)) == 0

	if is_doc_check {
		expr := `(function(){var d=document.documentElement;if(!d)return {sw:0,cw:0,sh:0,ch:0};return {sw:d.scrollWidth||0,cw:d.clientWidth||0,sh:d.scrollHeight||0,ch:d.clientHeight||0};})()` + MIMIR_CDP_SOURCE_URL_COMMENT
		ew: cdp.JSON_Writer
		if cdp.jw_init(&ew, len(expr) + 64, alloc) != .None {
			return false, "", .Alloc_Failed
		}
		defer cdp.jw_destroy(&ew)
		cdp.jw_begin_object(&ew)
		cdp.jw_kv_string(&ew, "expression", expr)
		cdp.jw_kv_bool(&ew, "returnByValue", true)
		cdp.jw_end_object(&ew)

		res, cerr := cdp.call(s.cdp, s.session_id, "Runtime.evaluate", cdp.jw_string(&ew), call_timeout, alloc)
		cdp_res = res
		if cerr != .None || !cdp_res.ok {
			set_session_error(s, cdp_res.remote_error_msg)
			return false, "", .CDP_Failed
		}
		raw_frame = cdp_res.raw_frame
	} else {
		target_label = selector
		resolved, rerr := resolve_locator_target(s, selector, alloc)
		if rerr != .None {
			return false, "", rerr
		}
		defer {
			release_step_objects_on(s, resolved.owner_session_id)
			resolved_target_object_destroy(&resolved)
		}
		target_sid := resolved.owner_session_id if len(resolved.owner_session_id) > 0 else s.session_id

		cw: cdp.JSON_Writer
		if cdp.jw_init(&cw, len(JS_MEASURE_OVERFLOW_FN) + 128, alloc) != .None {
			return false, "", .Alloc_Failed
		}
		defer cdp.jw_destroy(&cw)
		cdp.jw_begin_object(&cw)
		cdp.jw_kv_string(&cw, "objectId", resolved.object_id)
		cdp.jw_kv_string(&cw, "functionDeclaration", JS_MEASURE_OVERFLOW_FN + MIMIR_CDP_SOURCE_URL_COMMENT)
		cdp.jw_kv_bool(&cw, "returnByValue", true)
		cdp.jw_end_object(&cw)

		res, cerr := cdp.call(s.cdp, target_sid, "Runtime.callFunctionOn", cdp.jw_string(&cw), call_timeout, alloc)
		cdp_res = res
		if cerr != .None || !cdp_res.ok {
			set_session_error(s, cdp_res.remote_error_msg)
			return false, "", .CDP_Failed
		}
		raw_frame = cdp_res.raw_frame
	}

	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 256 * 1024}) != nil {
		return false, "", .Alloc_Failed
	}
	defer arena.destroy(&a)

	obj, pok := cdp.parse_result_object(&a, raw_frame)
	if !pok {
		return false, "", .CDP_Failed
	}
	ro, rok := json.object_get_object(obj, "result")
	if !rok {
		return false, "", .CDP_Failed
	}
	vo, vok := json.object_get_object(ro, "value")
	if !vok {
		return false, "", .CDP_Failed
	}

	sw_f, _ := json.object_get_number(vo, "sw")
	cw_f, _ := json.object_get_number(vo, "cw")
	sh_f, _ := json.object_get_number(vo, "sh")
	ch_f, _ := json.object_get_number(vo, "ch")
	sw, cw_i, sh, ch_i := i64(math.round(sw_f)), i64(math.round(cw_f)), i64(math.round(sh_f)), i64(math.round(ch_f))
	if is_doc_check && s.mobile && s.viewport_width > 0 && cw_i > i64(s.viewport_width) {
		cw_i = i64(s.viewport_width)
	}

	over_x := (eff_axis == "x" || eff_axis == "both") && (sw > cw_i + 1)
	over_y := (eff_axis == "y" || eff_axis == "both") && (sh > ch_i + 1)
	if !over_x && !over_y {
		return true, "", .None
	}

	if over_x && over_y {
		return false, fmt.aprintf(
			"overflow on %s: scrollWidth=%d > clientWidth=%d (+%dpx) and scrollHeight=%d > clientHeight=%d (+%dpx)",
			target_label,
			sw,
			cw_i,
			sw - cw_i,
			sh,
			ch_i,
			sh - ch_i,
			allocator = alloc,
		), .None
	}
	if over_x {
		return false, fmt.aprintf(
			"horizontal overflow on %s: scrollWidth=%d > clientWidth=%d (+%dpx)",
			target_label,
			sw,
			cw_i,
			sw - cw_i,
			allocator = alloc,
		), .None
	}
	return false, fmt.aprintf(
		"vertical overflow on %s: scrollHeight=%d > clientHeight=%d (+%dpx)",
		target_label,
		sh,
		ch_i,
		sh - ch_i,
		allocator = alloc,
	), .None
}

// =============================================================================
// Compact Text & Strict RFC 8259 JSON Formatters
// =============================================================================

@(require_results)
format_inspect_text :: proc(res: ^Inspect_Result, allocator: mem.Allocator) -> string {
	if res == nil {
		c, _ := strings.clone("", allocator)
		return c
	}
	b := strings.builder_make(0, 512, allocator)
	defer strings.builder_destroy(&b)

	// Line 1: target identity
	strings.write_string(&b, "target: <")
	strings.write_string(&b, res.tag if len(res.tag) > 0 else "element")
	if len(res.id) > 0 {
		strings.write_byte(&b, '#')
		strings.write_string(&b, res.id)
	}
	if len(res.classes) > 0 {
		rest := res.classes
		for len(rest) > 0 {
			tok := rest
			if sp := strings.index_byte(rest, ' '); sp >= 0 {
				tok = rest[:sp]
				rest = strings.trim_left_space(rest[sp + 1:])
			} else {
				rest = ""
			}
			if len(tok) > 0 {
				strings.write_byte(&b, '.')
				strings.write_string(&b, tok)
			}
		}
	}
	strings.write_string(&b, ">\n")

	// Line 2: rect & viewport
	strings.write_string(&b, "rect: x=")
	write_compact_num(&b, res.x)
	strings.write_string(&b, " y=")
	write_compact_num(&b, res.y)
	strings.write_byte(&b, ' ')
	write_compact_num(&b, res.width)
	strings.write_byte(&b, 'x')
	write_compact_num(&b, res.height)
	strings.write_string(&b, " (viewport ")
	write_compact_num(&b, res.viewport_w)
	strings.write_byte(&b, 'x')
	write_compact_num(&b, res.viewport_h)
	strings.write_byte(&b, ')')
	if res.off_viewport {
		strings.write_string(&b, " [off-viewport]")
	}
	strings.write_byte(&b, '\n')

	// Line 3: box model shorthand
	m_s := format_box_shorthand(res.margin, allocator)
	p_s := format_box_shorthand(res.padding, allocator)
	bd_s := format_box_shorthand(res.border, allocator)
	defer {
		delete(m_s, allocator)
		delete(p_s, allocator)
		delete(bd_s, allocator)
	}
	fmt.sbprintf(&b, "box: margin=%s padding=%s border=%s\n", m_s, p_s, bd_s)

	// Line 4: scroll & overflow
	ov_label := "none"
	if res.overflow_x && res.overflow_y {
		ov_label = "x,y"
	} else if res.overflow_x {
		ov_label = "x"
	} else if res.overflow_y {
		ov_label = "y"
	}
	strings.write_string(&b, "overflow: ")
	strings.write_string(&b, ov_label)
	strings.write_string(&b, " (scroll=")
	write_compact_num(&b, res.scroll_w)
	strings.write_byte(&b, 'x')
	write_compact_num(&b, res.scroll_h)
	strings.write_string(&b, " client=")
	write_compact_num(&b, res.client_w)
	strings.write_byte(&b, 'x')
	write_compact_num(&b, res.client_h)
	strings.write_string(&b, ")\n")

	// Lines 5..N: computed properties packed cleanly (<= ~96 bytes per line for token efficiency)
	if len(res.computed) > 0 {
		strings.write_string(&b, "computed:\n")
		line_len := 0
		for p in res.computed {
			entry_len := len(p.name) + 2 + len(p.value)
			if line_len == 0 {
				strings.write_string(&b, "  ")
				line_len = 2
			} else if line_len + 2 + entry_len > 96 {
				strings.write_string(&b, "\n  ")
				line_len = 2
			} else {
				strings.write_string(&b, "; ")
				line_len += 2
			}
			strings.write_string(&b, p.name)
			strings.write_string(&b, ": ")
			strings.write_string(&b, p.value)
			line_len += entry_len
		}
		strings.write_byte(&b, '\n')
	}

	// Matched cascade rules (when requested)
	if res.has_matched || len(res.matched_rules) > 0 {
		if len(res.matched_rules) == 0 {
			strings.write_string(&b, "matched: (none)\n")
		} else {
			if res.matched_capped {
				fmt.sbprintf(&b, "matched (showing %d of %d rules):\n", len(res.matched_rules), res.matched_total)
			} else {
				fmt.sbprintf(&b, "matched (%d rules):\n", len(res.matched_rules))
			}
			for mr in res.matched_rules {
				strings.write_string(&b, "  ")
				strings.write_string(&b, mr.selector)
				if len(mr.source) > 0 && mr.source != mr.selector {
					strings.write_string(&b, " (")
					strings.write_string(&b, mr.source)
					strings.write_byte(&b, ')')
				}
				strings.write_string(&b, ": ")

				win_cnt := 0
				for d in mr.declarations {
					if d.overridden {
						continue
					}
					if win_cnt > 0 {
						strings.write_string(&b, "; ")
					}
					strings.write_string(&b, d.name)
					strings.write_string(&b, ": ")
					strings.write_string(&b, d.value)
					if d.important {
						strings.write_string(&b, " !important")
					}
					win_cnt += 1
				}

				ov_cnt := 0
				for d in mr.declarations {
					if !d.overridden {
						continue
					}
					if ov_cnt == 0 {
						if win_cnt > 0 {
							strings.write_byte(&b, ' ')
						}
						strings.write_string(&b, "[overridden: ")
					} else {
						strings.write_string(&b, ", ")
					}
					strings.write_string(&b, d.name)
					ov_cnt += 1
				}
				if ov_cnt > 0 {
					strings.write_byte(&b, ']')
				}
				strings.write_byte(&b, '\n')
			}
		}
	}

	// Resolved CSS custom properties (when requested)
	if res.has_vars || len(res.vars) > 0 {
		if len(res.vars) == 0 {
			strings.write_string(&b, "vars: (none)\n")
		} else {
			strings.write_string(&b, "vars:\n")
			line_len := 0
			for v in res.vars {
				entry_len := len(v.name) + 2 + len(v.value)
				if line_len == 0 {
					strings.write_string(&b, "  ")
					line_len = 2
				} else if line_len + 2 + entry_len > 96 {
					strings.write_string(&b, "\n  ")
					line_len = 2
				} else {
					strings.write_string(&b, "; ")
					line_len += 2
				}
				strings.write_string(&b, v.name)
				strings.write_string(&b, ": ")
				strings.write_string(&b, v.value)
				line_len += entry_len
			}
			strings.write_byte(&b, '\n')
		}
	}

	out, _ := strings.clone(strings.to_string(b), allocator)
	return out
}

@(require_results)
format_inspect_json :: proc(res: ^Inspect_Result, allocator: mem.Allocator) -> string {
	if res == nil {
		c, _ := strings.clone("{}", allocator)
		return c
	}
	w: cdp.JSON_Writer
	if cdp.jw_init(&w, 1024, allocator) != .None {
		return ""
	}
	defer cdp.jw_destroy(&w)

	m_s := format_box_shorthand(res.margin, allocator)
	p_s := format_box_shorthand(res.padding, allocator)
	bd_s := format_box_shorthand(res.border, allocator)
	defer {
		delete(m_s, allocator)
		delete(p_s, allocator)
		delete(bd_s, allocator)
	}

	cdp.jw_begin_object(&w)
	cdp.jw_kv_string(&w, "selector", res.selector)

	cdp.jw_key(&w, "target")
	cdp.jw_begin_object(&w)
	cdp.jw_kv_string(&w, "tag", res.tag)
	cdp.jw_kv_string(&w, "id", res.id)
	cdp.jw_kv_string(&w, "classes", res.classes)
	cdp.jw_end_object(&w)

	cdp.jw_key(&w, "rect")
	cdp.jw_begin_object(&w)
	cdp.jw_kv_float(&w, "x", res.x)
	cdp.jw_kv_float(&w, "y", res.y)
	cdp.jw_kv_float(&w, "width", res.width)
	cdp.jw_kv_float(&w, "height", res.height)
	cdp.jw_kv_float(&w, "viewport_w", res.viewport_w)
	cdp.jw_kv_float(&w, "viewport_h", res.viewport_h)
	cdp.jw_kv_bool(&w, "off_viewport", res.off_viewport)
	cdp.jw_end_object(&w)

	cdp.jw_key(&w, "box")
	cdp.jw_begin_object(&w)
	cdp.jw_kv_string(&w, "margin", m_s)
	cdp.jw_kv_string(&w, "padding", p_s)
	cdp.jw_kv_string(&w, "border", bd_s)
	write_4_arr :: proc(w: ^cdp.JSON_Writer, key: string, v: [4]f64) {
		cdp.jw_key(w, key)
		cdp.jw_begin_array(w)
		for f in v {
			cdp.jw_float_val(w, f)
		}
		cdp.jw_end_array(w)
	}
	write_4_arr(&w, "margin_px", res.margin)
	write_4_arr(&w, "padding_px", res.padding)
	write_4_arr(&w, "border_px", res.border)
	cdp.jw_kv_bool(&w, "from_cdp", res.box_from_cdp)
	cdp.jw_end_object(&w)

	cdp.jw_key(&w, "overflow")
	cdp.jw_begin_object(&w)
	cdp.jw_kv_bool(&w, "x", res.overflow_x)
	cdp.jw_kv_bool(&w, "y", res.overflow_y)
	cdp.jw_kv_float(&w, "scroll_w", res.scroll_w)
	cdp.jw_kv_float(&w, "client_w", res.client_w)
	cdp.jw_kv_float(&w, "scroll_h", res.scroll_h)
	cdp.jw_kv_float(&w, "client_h", res.client_h)
	cdp.jw_end_object(&w)

	cdp.jw_key(&w, "computed")
	cdp.jw_begin_object(&w)
	for p in res.computed {
		cdp.jw_kv_string(&w, p.name, p.value)
	}
	cdp.jw_end_object(&w)

	if res.has_matched || len(res.matched_rules) > 0 {
		cdp.jw_kv_int(&w, "matched_total", i64(res.matched_total))
		if res.matched_capped {
			cdp.jw_kv_bool(&w, "matched_capped", true)
		}
		cdp.jw_key(&w, "matched")
		cdp.jw_begin_array(&w)
		for mr in res.matched_rules {
			cdp.jw_begin_object(&w)
			cdp.jw_kv_string(&w, "selector", mr.selector)
			cdp.jw_kv_string(&w, "source", mr.source)
			cdp.jw_kv_string(&w, "origin", mr.origin)
			cdp.jw_kv_bool(&w, "is_inline", mr.is_inline)
			cdp.jw_key(&w, "declarations")
			cdp.jw_begin_array(&w)
			for d in mr.declarations {
				cdp.jw_begin_object(&w)
				cdp.jw_kv_string(&w, "name", d.name)
				cdp.jw_kv_string(&w, "value", d.value)
				cdp.jw_kv_bool(&w, "important", d.important)
				cdp.jw_kv_bool(&w, "overridden", d.overridden)
				cdp.jw_end_object(&w)
			}
			cdp.jw_end_array(&w)
			cdp.jw_end_object(&w)
		}
		cdp.jw_end_array(&w)
	}

	if res.has_vars || len(res.vars) > 0 {
		cdp.jw_key(&w, "vars")
		cdp.jw_begin_object(&w)
		for v in res.vars {
			cdp.jw_kv_string(&w, v.name, v.value)
		}
		cdp.jw_end_object(&w)
	}

	cdp.jw_end_object(&w)
	if !cdp.jw_ok(&w) {
		return ""
	}
	out, _ := strings.clone(cdp.jw_string(&w), allocator)
	return out
}

@(require_results)
format_audit_text :: proc(res: ^Audit_Result, allocator: mem.Allocator) -> string {
	if res == nil {
		c, _ := strings.clone("", allocator)
		return c
	}
	b := strings.builder_make(0, 512, allocator)
	defer strings.builder_destroy(&b)

	strings.write_string(&b, "audit: ")
	if res.total_issues == 0 {
		strings.write_string(&b, "0 issues")
		if res.truncated {
			strings.write_string(&b, " (truncated)")
		}
	} else {
		fmt.sbprintf(&b, "%d issue(s)", res.total_issues)
		if res.truncated && res.total_issues > len(res.issues) {
			fmt.sbprintf(&b, " (showing %d)", len(res.issues))
		} else if res.truncated {
			strings.write_string(&b, " (truncated)")
		}
	}
	strings.write_string(&b, " viewport=")
	write_compact_num(&b, res.viewport_w)
	strings.write_byte(&b, 'x')
	write_compact_num(&b, res.viewport_h)
	if len(res.scope) > 0 {
		fmt.sbprintf(&b, " scope=%q", res.scope)
	}
	if len(res.url) > 0 {
		fmt.sbprintf(&b, " url=%s", res.url)
	}
	strings.write_byte(&b, '\n')

	for iss in res.issues {
		fmt.sbprintf(&b, "  [%s] %s: %s\n", iss.check, iss.selector, iss.detail)
	}
	if res.truncated {
		if res.total_issues > len(res.issues) {
			fmt.sbprintf(&b, "  ... (%d more issues truncated)\n", res.total_issues - len(res.issues))
		} else {
			strings.write_string(&b, "  ... (DOM walk truncated at node cap)\n")
		}
	}

	out, _ := strings.clone(strings.to_string(b), allocator)
	return out
}

@(require_results)
format_audit_json :: proc(res: ^Audit_Result, allocator: mem.Allocator) -> string {
	if res == nil {
		c, _ := strings.clone("{}", allocator)
		return c
	}
	w: cdp.JSON_Writer
	if cdp.jw_init(&w, 1024, allocator) != .None {
		return ""
	}
	defer cdp.jw_destroy(&w)

	cdp.jw_begin_object(&w)
	cdp.jw_kv_string(&w, "url", res.url)
	cdp.jw_kv_float(&w, "viewport_w", res.viewport_w)
	cdp.jw_kv_float(&w, "viewport_h", res.viewport_h)
	if len(res.scope) > 0 {
		cdp.jw_kv_string(&w, "scope", res.scope)
	}
	cdp.jw_kv_string(&w, "checks", res.checks)
	cdp.jw_kv_int(&w, "total_issues", i64(res.total_issues))
	cdp.jw_kv_bool(&w, "truncated", res.truncated)
	cdp.jw_key(&w, "issues")
	cdp.jw_begin_array(&w)
	for iss in res.issues {
		cdp.jw_begin_object(&w)
		cdp.jw_kv_string(&w, "check", iss.check)
		cdp.jw_kv_string(&w, "severity", iss.severity)
		cdp.jw_kv_string(&w, "selector", iss.selector)
		cdp.jw_kv_string(&w, "detail", iss.detail)
		if iss.check == "contrast" {
			cdp.jw_kv_float(&w, "ratio", iss.ratio)
			cdp.jw_kv_float(&w, "required", iss.required)
			cdp.jw_kv_string(&w, "fg", iss.fg)
			cdp.jw_kv_string(&w, "bg", iss.bg)
			cdp.jw_kv_string(&w, "sample", iss.sample)
		}
		cdp.jw_end_object(&w)
	}
	cdp.jw_end_array(&w)
	cdp.jw_end_object(&w)
	if !cdp.jw_ok(&w) {
		return ""
	}
	out, _ := strings.clone(cdp.jw_string(&w), allocator)
	return out
}
