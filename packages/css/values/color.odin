#+vet explicit-allocators
package css_values

import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import css_ast "mimir_css:ast"
import css_syntax "mimir_css:syntax"

// CSS Color Level 4 & 5 color spaces (including 2025 `display-p3-linear`).
Color_Space :: enum u8 {
	Srgb = 0,
	Hsl,
	Hwb,
	Lab,
	Lch,
	Oklab,
	Oklch,
	Srgb_Linear,
	Display_P3,
	Display_P3_Linear,
	A98_Rgb,
	Prophoto_Rgb,
	Rec2020,
	Xyz_D50,
	Xyz_D65,
}

// Polar hue interpolation method in `color-mix(in <polar-space> <method> hue, ...)`.
Hue_Interpolation :: enum u8 {
	Shorter = 0,
	Longer,
	Increasing,
	Decreasing,
}

// Representation kind of a single color component or alpha channel.
Color_Channel_Kind :: enum u8 {
	Number = 0,
	Percentage,
	Angle,
	None,
	Keyword, // Relative color origin channel keyword (`r`, `g`, `b`, `l`, `c`, `h`, `alpha`, etc.)
	Calc,    // Math expression channel (`calc(...)`, `min(...)`, etc.)
}

// Single parsed color channel or alpha component.
Color_Channel :: struct {
	value:   f64,
	kind:    Color_Channel_Kind,
	unit:    css_syntax.Unit_Kind,
	_pad:    [6]u8,
	keyword: string,
}

// Discriminant for `Css_Color`.
Css_Color_Kind :: enum u8 {
	Invalid = 0,
	Hex,
	Named,
	Transparent,
	Current_Color,
	System,
	Function,   // rgb/rgba/hsl/hsla/hwb/lab/lch/oklab/oklch/color(...)
	Color_Mix,  // color-mix(...)
	Light_Dark, // light-dark(...)
	Relative,   // oklch(from ...), rgb(from ...), alpha(from ... / ...)
	Var,        // var(--...) inside nested color origins / combinators
}

// Single color stop inside `color-mix(...)`.
Color_Mix_Stop :: struct {
	color:          Css_Color,
	percentage:     f64,
	has_percentage: bool,
	_pad:           [7]u8,
}

// Arena-allocated payload for `color-mix(in <space> [<hue-method>], <color> [<pct>]?, ...)`.
// Supports CSS Color 5 2-stop syntax and 2026 multi-color 3+ stop syntax.
Color_Mix :: struct {
	space:    Color_Space,
	hue_mode: Hue_Interpolation,
	has_hue:  bool,
	_pad:     [5]u8,
	stops:    []Color_Mix_Stop,
}

// Arena-allocated payload for `light-dark(<light-color>, <dark-color>)`.
Light_Dark_Color :: struct {
	light: Css_Color,
	dark:  Css_Color,
}

// Arena-allocated payload for CSS Color 5 relative color syntax (`oklch(from ...)`, `rgb(from ...)`,
// `color(from ...)`, and 2026 `alpha(from <color> / <alpha>)`).
Relative_Color :: struct {
	origin:        Css_Color,
	space:         Color_Space,
	has_alpha:     bool,
	is_alpha_func: bool,
	_pad:          [5]u8,
	c1:            Color_Channel,
	c2:            Color_Channel,
	c3:            Color_Channel,
	alpha:         Color_Channel,
}

// Compact tagged CSS Color Level 4 & 5 representation.
Css_Color :: struct {
	span:       sp.Span,
	kind:       Css_Color_Kind,
	space:      Color_Space,
	has_alpha:  bool,
	rgba:       [4]u8,
	_pad:       u8,
	c1:         Color_Channel,
	c2:         Color_Channel,
	c3:         Color_Channel,
	alpha:      Color_Channel,
	name:       string,
	mix:        ^Color_Mix,
	light_dark: ^Light_Dark_Color,
	relative:   ^Relative_Color,
}

@(private = "file")
Named_Color_Entry :: struct {
	name: string,
	rgb:  [3]u8,
}

// All 148 CSS Color Level 4 named colors, sorted strictly ascending by lowercase ASCII name.
@(rodata)
NAMED_COLOR_TABLE := [?]Named_Color_Entry{
	{"aliceblue", {240, 248, 255}},
	{"antiquewhite", {250, 235, 215}},
	{"aqua", {0, 255, 255}},
	{"aquamarine", {127, 255, 212}},
	{"azure", {240, 255, 255}},
	{"beige", {245, 245, 220}},
	{"bisque", {255, 228, 196}},
	{"black", {0, 0, 0}},
	{"blanchedalmond", {255, 235, 205}},
	{"blue", {0, 0, 255}},
	{"blueviolet", {138, 43, 226}},
	{"brown", {165, 42, 42}},
	{"burlywood", {222, 184, 135}},
	{"cadetblue", {95, 158, 160}},
	{"chartreuse", {127, 255, 0}},
	{"chocolate", {210, 105, 30}},
	{"coral", {255, 127, 80}},
	{"cornflowerblue", {100, 149, 237}},
	{"cornsilk", {255, 248, 220}},
	{"crimson", {220, 20, 60}},
	{"cyan", {0, 255, 255}},
	{"darkblue", {0, 0, 139}},
	{"darkcyan", {0, 139, 139}},
	{"darkgoldenrod", {184, 134, 11}},
	{"darkgray", {169, 169, 169}},
	{"darkgreen", {0, 100, 0}},
	{"darkgrey", {169, 169, 169}},
	{"darkkhaki", {189, 183, 107}},
	{"darkmagenta", {139, 0, 139}},
	{"darkolivegreen", {85, 107, 47}},
	{"darkorange", {255, 140, 0}},
	{"darkorchid", {153, 50, 204}},
	{"darkred", {139, 0, 0}},
	{"darksalmon", {233, 150, 122}},
	{"darkseagreen", {143, 188, 143}},
	{"darkslateblue", {72, 61, 139}},
	{"darkslategray", {47, 79, 79}},
	{"darkslategrey", {47, 79, 79}},
	{"darkturquoise", {0, 206, 209}},
	{"darkviolet", {148, 0, 211}},
	{"deeppink", {255, 20, 147}},
	{"deepskyblue", {0, 191, 255}},
	{"dimgray", {105, 105, 105}},
	{"dimgrey", {105, 105, 105}},
	{"dodgerblue", {30, 144, 255}},
	{"firebrick", {178, 34, 34}},
	{"floralwhite", {255, 250, 240}},
	{"forestgreen", {34, 139, 34}},
	{"fuchsia", {255, 0, 255}},
	{"gainsboro", {220, 220, 220}},
	{"ghostwhite", {248, 248, 255}},
	{"gold", {255, 215, 0}},
	{"goldenrod", {218, 165, 32}},
	{"gray", {128, 128, 128}},
	{"green", {0, 128, 0}},
	{"greenyellow", {173, 255, 47}},
	{"grey", {128, 128, 128}},
	{"honeydew", {240, 255, 240}},
	{"hotpink", {255, 105, 180}},
	{"indianred", {205, 92, 92}},
	{"indigo", {75, 0, 130}},
	{"ivory", {255, 255, 240}},
	{"khaki", {240, 230, 140}},
	{"lavender", {230, 230, 250}},
	{"lavenderblush", {255, 240, 245}},
	{"lawngreen", {124, 252, 0}},
	{"lemonchiffon", {255, 250, 205}},
	{"lightblue", {173, 216, 230}},
	{"lightcoral", {240, 128, 128}},
	{"lightcyan", {224, 255, 255}},
	{"lightgoldenrodyellow", {250, 250, 210}},
	{"lightgray", {211, 211, 211}},
	{"lightgreen", {144, 238, 144}},
	{"lightgrey", {211, 211, 211}},
	{"lightpink", {255, 182, 193}},
	{"lightsalmon", {255, 160, 122}},
	{"lightseagreen", {32, 178, 170}},
	{"lightskyblue", {135, 206, 250}},
	{"lightslategray", {119, 136, 153}},
	{"lightslategrey", {119, 136, 153}},
	{"lightsteelblue", {176, 196, 222}},
	{"lightyellow", {255, 255, 224}},
	{"lime", {0, 255, 0}},
	{"limegreen", {50, 205, 50}},
	{"linen", {250, 240, 230}},
	{"magenta", {255, 0, 255}},
	{"maroon", {128, 0, 0}},
	{"mediumaquamarine", {102, 205, 170}},
	{"mediumblue", {0, 0, 205}},
	{"mediumorchid", {186, 85, 211}},
	{"mediumpurple", {147, 112, 219}},
	{"mediumseagreen", {60, 179, 113}},
	{"mediumslateblue", {123, 104, 238}},
	{"mediumspringgreen", {0, 250, 154}},
	{"mediumturquoise", {72, 209, 204}},
	{"mediumvioletred", {199, 21, 133}},
	{"midnightblue", {25, 25, 112}},
	{"mintcream", {245, 255, 250}},
	{"mistyrose", {255, 228, 225}},
	{"moccasin", {255, 228, 181}},
	{"navajowhite", {255, 222, 173}},
	{"navy", {0, 0, 128}},
	{"oldlace", {253, 245, 230}},
	{"olive", {128, 128, 0}},
	{"olivedrab", {107, 142, 35}},
	{"orange", {255, 165, 0}},
	{"orangered", {255, 69, 0}},
	{"orchid", {218, 112, 214}},
	{"palegoldenrod", {238, 232, 170}},
	{"palegreen", {152, 251, 152}},
	{"paleturquoise", {175, 238, 238}},
	{"palevioletred", {219, 112, 147}},
	{"papayawhip", {255, 239, 213}},
	{"peachpuff", {255, 218, 185}},
	{"peru", {205, 133, 63}},
	{"pink", {255, 192, 203}},
	{"plum", {221, 160, 221}},
	{"powderblue", {176, 224, 230}},
	{"purple", {128, 0, 128}},
	{"rebeccapurple", {102, 51, 153}},
	{"red", {255, 0, 0}},
	{"rosybrown", {188, 143, 143}},
	{"royalblue", {65, 105, 225}},
	{"saddlebrown", {139, 69, 19}},
	{"salmon", {250, 128, 114}},
	{"sandybrown", {244, 164, 96}},
	{"seagreen", {46, 139, 87}},
	{"seashell", {255, 245, 238}},
	{"sienna", {160, 82, 45}},
	{"silver", {192, 192, 192}},
	{"skyblue", {135, 206, 235}},
	{"slateblue", {106, 90, 205}},
	{"slategray", {112, 128, 144}},
	{"slategrey", {112, 128, 144}},
	{"snow", {255, 250, 250}},
	{"springgreen", {0, 255, 127}},
	{"steelblue", {70, 130, 180}},
	{"tan", {210, 180, 140}},
	{"teal", {0, 128, 128}},
	{"thistle", {216, 191, 216}},
	{"tomato", {255, 99, 71}},
	{"turquoise", {64, 224, 208}},
	{"violet", {238, 130, 238}},
	{"wheat", {245, 222, 179}},
	{"white", {255, 255, 255}},
	{"whitesmoke", {245, 245, 245}},
	{"yellow", {255, 255, 0}},
	{"yellowgreen", {154, 205, 50}},
}

#assert(len(NAMED_COLOR_TABLE) == 148)

// All 19 CSS Color Level 4 system colors, sorted strictly ascending by lowercase ASCII name.
@(rodata)
SYSTEM_COLOR_TABLE := [?]string{
	"accentcolor",
	"accentcolortext",
	"activetext",
	"buttonborder",
	"buttonface",
	"buttontext",
	"canvas",
	"canvastext",
	"field",
	"fieldtext",
	"graytext",
	"highlight",
	"highlighttext",
	"linktext",
	"mark",
	"marktext",
	"selecteditem",
	"selecteditemtext",
	"visitedtext",
}

#assert(len(SYSTEM_COLOR_TABLE) == 19)

@(private = "file")
Color_Space_Entry :: struct {
	name:  string,
	space: Color_Space,
}

// Sorted strictly ascending by lowercase ASCII name.
@(rodata)
COLOR_SPACE_TABLE := [?]Color_Space_Entry{
	{"a98-rgb", .A98_Rgb},
	{"display-p3", .Display_P3},
	{"display-p3-linear", .Display_P3_Linear},
	{"hsl", .Hsl},
	{"hwb", .Hwb},
	{"lab", .Lab},
	{"lch", .Lch},
	{"oklab", .Oklab},
	{"oklch", .Oklch},
	{"prophoto-rgb", .Prophoto_Rgb},
	{"rec2020", .Rec2020},
	{"srgb", .Srgb},
	{"srgb-linear", .Srgb_Linear},
	{"xyz", .Xyz_D65},
	{"xyz-d50", .Xyz_D50},
	{"xyz-d65", .Xyz_D65},
}

// Look up a standard CSS Color 4 named color (ASCII case-insensitive).
@(require_results)
lookup_named_color :: proc "contextless" (name: string) -> ([3]u8, bool) {
	if len(name) < 3 || len(name) > 20 {
		return {}, false
	}
	lo := 0
	hi := len(NAMED_COLOR_TABLE)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		cmp := _ascii_icmp_lower_key(name, NAMED_COLOR_TABLE[mid].name)
		if cmp == 0 {
			return NAMED_COLOR_TABLE[mid].rgb, true
		}
		if cmp < 0 {
			hi = mid
		} else {
			lo = mid + 1
		}
	}
	return {}, false
}

// Return true iff name is a CSS Color 4 system color keyword (ASCII case-insensitive).
@(require_results)
lookup_system_color :: proc "contextless" (name: string) -> bool {
	if len(name) < 4 || len(name) > 16 {
		return false
	}
	lo := 0
	hi := len(SYSTEM_COLOR_TABLE)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		cmp := _ascii_icmp_lower_key(name, SYSTEM_COLOR_TABLE[mid])
		if cmp == 0 {
			return true
		}
		if cmp < 0 {
			hi = mid
		} else {
			lo = mid + 1
		}
	}
	return false
}

// Look up a CSS Color 4/5 `<color-space>` keyword (ASCII case-insensitive).
@(require_results)
lookup_color_space :: proc "contextless" (name: string) -> (Color_Space, bool) {
	if len(name) < 3 || len(name) > 17 {
		return .Srgb, false
	}
	lo := 0
	hi := len(COLOR_SPACE_TABLE)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		cmp := _ascii_icmp_lower_key(name, COLOR_SPACE_TABLE[mid].name)
		if cmp == 0 {
			return COLOR_SPACE_TABLE[mid].space, true
		}
		if cmp < 0 {
			hi = mid
		} else {
			lo = mid + 1
		}
	}
	return .Srgb, false
}

// Parse a CSS Color Level 4/5 value from a slice of Component_Value tokens (must contain exactly one color token).
// When `a == nil`, validates without arena allocation (nested pointers remain nil).
@(require_results)
parse_color :: proc(
	a: ^arena.Arena,
	vals: []css_ast.Component_Value,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag = nil,
) -> (
	Css_Color,
	bool,
) {
	if len(vals) != 1 {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_COLOR, _values_span(vals), "invalid_color_arity", expected = "<color>")
		return {}, false
	}
	return parse_color_token(a, vals[0], sf, bag)
}

// Parse a single Component_Value token as a CSS Color Level 4/5 value.
// When `a == nil`, validates without arena allocation (nested pointers remain nil).
@(require_results)
parse_color_token :: proc(
	a: ^arena.Arena,
	cv: css_ast.Component_Value,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag = nil,
) -> (
	Css_Color,
	bool,
) {
	return _parse_color_token_inner(a, cv, sf, bag, allow_var = false, depth = 0)
}

// --- Internal color parsing implementation ---

@(private = "file", require_results)
_parse_color_token_inner :: proc(
	a: ^arena.Arena,
	cv: css_ast.Component_Value,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag,
	allow_var: bool,
	depth: u32,
) -> (
	Css_Color,
	bool,
) {
	if depth >= MAX_VALUE_DEPTH {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_COLOR, cv.span, "color_depth_limit", expected = "<color>")
		return {}, false
	}

	#partial switch cv.kind {
	case .Hash:
		body := _cv_hash_text(cv, sf)
		rgba, has_alpha, ok := _parse_hex_color(body)
		if !ok {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_COLOR, cv.span, "invalid_hex_color", expected = "#rgb | #rgba | #rrggbb | #rrggbbaa")
			return {}, false
		}
		return Css_Color{
			span      = cv.span,
			kind      = .Hex,
			space     = .Srgb,
			has_alpha = has_alpha,
			rgba      = rgba,
		}, true

	case .Ident:
		ident := _cv_ident_text(cv, sf)
		if css_syntax.ascii_ieq(ident, "transparent") {
			return Css_Color{
				span      = cv.span,
				kind      = .Transparent,
				space     = .Srgb,
				has_alpha = true,
				rgba      = {0, 0, 0, 0},
				name      = ident,
			}, true
		}
		if css_syntax.ascii_ieq(ident, "currentcolor") {
			return Css_Color{
				span = cv.span,
				kind = .Current_Color,
				name = ident,
			}, true
		}
		if rgb, ok := lookup_named_color(ident); ok {
			return Css_Color{
				span = cv.span,
				kind = .Named,
				space = .Srgb,
				rgba = {rgb[0], rgb[1], rgb[2], 255},
				name = ident,
			}, true
		}
		if lookup_system_color(ident) {
			return Css_Color{
				span = cv.span,
				kind = .System,
				name = ident,
			}, true
		}
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_COLOR, cv.span, "unknown_color_keyword", expected = "<color>", found = ident)
		return {}, false

	case .Function:
		fn := cv.payload.func
		if fn == nil {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_COLOR, cv.span, "invalid_color_function", expected = "<color>")
			return {}, false
		}
		if allow_var && css_syntax.ascii_ieq(fn.name, "var") {
			if len(fn.args) >= 1 && fn.args[0].kind == .Dashed_Ident {
				return Css_Color{
					span = cv.span,
					kind = .Var,
					name = _cv_ident_text(fn.args[0], sf),
				}, true
			}
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_COLOR, cv.span, "invalid_var_color", expected = "var(--custom-prop)")
			return {}, false
		}
		return _parse_color_function(a, fn, sf, bag, depth + 1)
	}

	_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_COLOR, cv.span, "invalid_color_token", expected = "<color>")
	return {}, false
}

@(private = "file", require_results)
_hex_val :: #force_inline proc "contextless" (b: u8) -> (u8, bool) {
	if b >= '0' && b <= '9' {
		return b - '0', true
	}
	lo := b | 0x20
	if lo >= 'a' && lo <= 'f' {
		return lo - 'a' + 10, true
	}
	return 0, false
}

@(private = "file", require_results)
_parse_hex_color :: proc "contextless" (body: string) -> (rgba: [4]u8, has_alpha: bool, ok: bool) {
	switch len(body) {
	case 3:
		r, ok0 := _hex_val(body[0])
		g, ok1 := _hex_val(body[1])
		b, ok2 := _hex_val(body[2])
		if !(ok0 && ok1 && ok2) {
			return {}, false, false
		}
		return {(r << 4) | r, (g << 4) | g, (b << 4) | b, 255}, false, true
	case 4:
		r, ok0 := _hex_val(body[0])
		g, ok1 := _hex_val(body[1])
		b, ok2 := _hex_val(body[2])
		a, ok3 := _hex_val(body[3])
		if !(ok0 && ok1 && ok2 && ok3) {
			return {}, false, false
		}
		return {(r << 4) | r, (g << 4) | g, (b << 4) | b, (a << 4) | a}, true, true
	case 6:
		r0, ok0 := _hex_val(body[0])
		r1, ok1 := _hex_val(body[1])
		g0, ok2 := _hex_val(body[2])
		g1, ok3 := _hex_val(body[3])
		b0, ok4 := _hex_val(body[4])
		b1, ok5 := _hex_val(body[5])
		if !(ok0 && ok1 && ok2 && ok3 && ok4 && ok5) {
			return {}, false, false
		}
		return {(r0 << 4) | r1, (g0 << 4) | g1, (b0 << 4) | b1, 255}, false, true
	case 8:
		r0, ok0 := _hex_val(body[0])
		r1, ok1 := _hex_val(body[1])
		g0, ok2 := _hex_val(body[2])
		g1, ok3 := _hex_val(body[3])
		b0, ok4 := _hex_val(body[4])
		b1, ok5 := _hex_val(body[5])
		a0, ok6 := _hex_val(body[6])
		a1, ok7 := _hex_val(body[7])
		if !(ok0 && ok1 && ok2 && ok3 && ok4 && ok5 && ok6 && ok7) {
			return {}, false, false
		}
		return {(r0 << 4) | r1, (g0 << 4) | g1, (b0 << 4) | b1, (a0 << 4) | a1}, true, true
	}
	return {}, false, false
}

@(private = "file", require_results)
_parse_color_function :: proc(
	a: ^arena.Arena,
	fn: ^css_ast.Function_Value,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag,
	depth: u32,
) -> (
	Css_Color,
	bool,
) {
	name := fn.name
	args := fn.args

	if css_syntax.ascii_ieq(name, "rgb") || css_syntax.ascii_ieq(name, "rgba") {
		if _starts_with_from(args, sf) {
			return _parse_relative_color_fn(a, fn, .Srgb, sf, bag, depth)
		}
		return _parse_rgb_func(fn, sf, bag)
	}
	if css_syntax.ascii_ieq(name, "hsl") || css_syntax.ascii_ieq(name, "hsla") {
		if _starts_with_from(args, sf) {
			return _parse_relative_color_fn(a, fn, .Hsl, sf, bag, depth)
		}
		return _parse_hsl_func(fn, sf, bag)
	}
	if css_syntax.ascii_ieq(name, "hwb") {
		if _starts_with_from(args, sf) {
			return _parse_relative_color_fn(a, fn, .Hwb, sf, bag, depth)
		}
		return _parse_modern_3ch_func(fn, .Hwb, sf, bag)
	}
	if css_syntax.ascii_ieq(name, "lab") {
		if _starts_with_from(args, sf) {
			return _parse_relative_color_fn(a, fn, .Lab, sf, bag, depth)
		}
		return _parse_modern_3ch_func(fn, .Lab, sf, bag)
	}
	if css_syntax.ascii_ieq(name, "lch") {
		if _starts_with_from(args, sf) {
			return _parse_relative_color_fn(a, fn, .Lch, sf, bag, depth)
		}
		return _parse_modern_3ch_func(fn, .Lch, sf, bag)
	}
	if css_syntax.ascii_ieq(name, "oklab") {
		if _starts_with_from(args, sf) {
			return _parse_relative_color_fn(a, fn, .Oklab, sf, bag, depth)
		}
		return _parse_modern_3ch_func(fn, .Oklab, sf, bag)
	}
	if css_syntax.ascii_ieq(name, "oklch") {
		if _starts_with_from(args, sf) {
			return _parse_relative_color_fn(a, fn, .Oklch, sf, bag, depth)
		}
		return _parse_modern_3ch_func(fn, .Oklch, sf, bag)
	}
	if css_syntax.ascii_ieq(name, "color") {
		return _parse_color_space_func(a, fn, sf, bag, depth)
	}
	if css_syntax.ascii_ieq(name, "color-mix") {
		return _parse_color_mix_func(a, fn, sf, bag, depth)
	}
	if css_syntax.ascii_ieq(name, "light-dark") {
		return _parse_light_dark_func(a, fn, sf, bag, depth)
	}
	if css_syntax.ascii_ieq(name, "alpha") {
		return _parse_alpha_func(a, fn, sf, bag, depth)
	}

	_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_COLOR, fn.span, "unknown_color_function", expected = "<color>", found = name)
	return {}, false
}

@(private = "file", require_results)
_starts_with_from :: #force_inline proc "contextless" (
	args: []css_ast.Component_Value,
	sf: ^source.Source_File,
) -> bool {
	return len(args) >= 2 && args[0].kind == .Ident && css_syntax.ascii_ieq(_cv_ident_text(args[0], sf), "from")
}

@(private = "file", require_results)
_has_top_level_comma :: proc "contextless" (vals: []css_ast.Component_Value) -> bool {
	for cv in vals {
		if _cv_is_comma(cv) {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_is_color_math_fn :: proc "contextless" (cv: css_ast.Component_Value) -> bool {
	if cv.kind != .Function || cv.payload.func == nil {
		return false
	}
	_, is_math := lookup_math_func(cv.payload.func.name)
	return is_math || css_syntax.ascii_ieq(cv.payload.func.name, "var")
}

@(private = "file")
Channel_Accept :: enum u8 {
	Num_Or_Pct = 0, // <number> | <percentage>
	Hue,            // <number> | <angle>
	Pct_Only,       // <percentage>
	Num_Only,       // <number>
}

@(private = "file", require_results)
_parse_channel :: proc "contextless" (
	cv: css_ast.Component_Value,
	accept: Channel_Accept,
	sf: ^source.Source_File,
	allow_none: bool,
	relative_space: Color_Space = .Srgb,
	is_relative := false,
	alpha_only := false,
) -> (
	Color_Channel,
	bool,
) {
	if _is_color_math_fn(cv) {
		return Color_Channel{kind = .Calc, keyword = cv.payload.func.name}, true
	}

	if cv.kind == .Ident {
		ident := _cv_ident_text(cv, sf)
		if allow_none && css_syntax.ascii_ieq(ident, "none") {
			return Color_Channel{kind = .None, keyword = ident}, true
		}
		if is_relative {
			if alpha_only {
				if css_syntax.ascii_ieq(ident, "alpha") {
					return Color_Channel{kind = .Keyword, keyword = ident}, true
				}
			} else if _is_valid_relative_channel_ident(ident, relative_space) {
				return Color_Channel{kind = .Keyword, keyword = ident}, true
			}
		}
		return {}, false
	}

	switch accept {
	case .Num_Or_Pct:
		if cv.kind == .Number {
			return Color_Channel{value = cv.payload.num, kind = .Number}, true
		}
		if cv.kind == .Percentage {
			return Color_Channel{value = cv.payload.num, kind = .Percentage}, true
		}
	case .Hue:
		if cv.kind == .Number {
			return Color_Channel{value = cv.payload.num, kind = .Number}, true
		}
		if cv.kind == .Dimension && css_syntax.unit_category(cv.unit) == .Angle {
			return Color_Channel{value = cv.payload.num, kind = .Angle, unit = cv.unit}, true
		}
	case .Pct_Only:
		if cv.kind == .Percentage {
			return Color_Channel{value = cv.payload.num, kind = .Percentage}, true
		}
	case .Num_Only:
		if cv.kind == .Number {
			return Color_Channel{value = cv.payload.num, kind = .Number}, true
		}
	}
	return {}, false
}

@(private = "file", require_results)
_is_valid_relative_channel_ident :: proc "contextless" (ident: string, space: Color_Space) -> bool {
	if css_syntax.ascii_ieq(ident, "alpha") {
		return true
	}
	switch space {
	case .Srgb, .Srgb_Linear, .Display_P3, .Display_P3_Linear, .A98_Rgb, .Prophoto_Rgb, .Rec2020:
		return css_syntax.ascii_ieq(ident, "r") || css_syntax.ascii_ieq(ident, "g") || css_syntax.ascii_ieq(ident, "b")
	case .Hsl:
		return css_syntax.ascii_ieq(ident, "h") || css_syntax.ascii_ieq(ident, "s") || css_syntax.ascii_ieq(ident, "l")
	case .Hwb:
		return css_syntax.ascii_ieq(ident, "h") || css_syntax.ascii_ieq(ident, "w") || css_syntax.ascii_ieq(ident, "b")
	case .Lab, .Oklab:
		return css_syntax.ascii_ieq(ident, "l") || css_syntax.ascii_ieq(ident, "a") || css_syntax.ascii_ieq(ident, "b")
	case .Lch, .Oklch:
		return css_syntax.ascii_ieq(ident, "l") || css_syntax.ascii_ieq(ident, "c") || css_syntax.ascii_ieq(ident, "h")
	case .Xyz_D50, .Xyz_D65:
		return css_syntax.ascii_ieq(ident, "x") || css_syntax.ascii_ieq(ident, "y") || css_syntax.ascii_ieq(ident, "z")
	}
	return false
}

@(private = "file", require_results)
_space_channel_accepts :: proc "contextless" (space: Color_Space) -> (Channel_Accept, Channel_Accept, Channel_Accept) {
	switch space {
	case .Hsl, .Hwb:
		return .Hue, .Num_Or_Pct, .Num_Or_Pct
	case .Lch, .Oklch:
		return .Num_Or_Pct, .Num_Or_Pct, .Hue
	case .Lab, .Oklab, .Srgb, .Srgb_Linear, .Display_P3, .Display_P3_Linear, .A98_Rgb, .Prophoto_Rgb, .Rec2020, .Xyz_D50, .Xyz_D65:
		return .Num_Or_Pct, .Num_Or_Pct, .Num_Or_Pct
	}
	return .Num_Or_Pct, .Num_Or_Pct, .Num_Or_Pct
}

// Parse `rgb(...)` / `rgba(...)` in legacy comma or modern space+`/` syntax.
@(private = "file", require_results)
_parse_rgb_func :: proc(
	fn: ^css_ast.Function_Value,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag,
) -> (
	Css_Color,
	bool,
) {
	args := fn.args
	if _has_top_level_comma(args) {
		// Legacy comma syntax: 3 or 4 comma-separated arguments (5 or 7 tokens).
		if len(args) != 5 && len(args) != 7 {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_COLOR, fn.span, "invalid_rgb_comma_args", expected = "rgb(r, g, b [, a])")
			return {}, false
		}
		if !_cv_is_comma(args[1]) || !_cv_is_comma(args[3]) || (len(args) == 7 && !_cv_is_comma(args[5])) {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_COLOR, fn.span, "invalid_rgb_comma_sep", expected = ",")
			return {}, false
		}
		c1, ok1 := _parse_channel(args[0], .Num_Or_Pct, sf, allow_none = false)
		c2, ok2 := _parse_channel(args[2], .Num_Or_Pct, sf, allow_none = false)
		c3, ok3 := _parse_channel(args[4], .Num_Or_Pct, sf, allow_none = false)
		if !(ok1 && ok2 && ok3) {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_COLOR, fn.span, "invalid_rgb_channel", expected = "<number> | <percentage>")
			return {}, false
		}
		// Legacy CSS Color 4 rule: non-calc channels in comma syntax cannot mix <number> and <percentage>.
		if c1.kind != .Calc && c2.kind != .Calc && c1.kind != c2.kind {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_COLOR, fn.span, "mixed_rgb_legacy_channels", expected = "uniform <number> or <percentage>")
			return {}, false
		}
		if c1.kind != .Calc && c3.kind != .Calc && c1.kind != c3.kind {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_COLOR, fn.span, "mixed_rgb_legacy_channels", expected = "uniform <number> or <percentage>")
			return {}, false
		}
		if c2.kind != .Calc && c3.kind != .Calc && c2.kind != c3.kind {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_COLOR, fn.span, "mixed_rgb_legacy_channels", expected = "uniform <number> or <percentage>")
			return {}, false
		}
		alpha: Color_Channel
		has_alpha := false
		if len(args) == 7 {
			a_ok: bool
			alpha, a_ok = _parse_channel(args[6], .Num_Or_Pct, sf, allow_none = false)
			if !a_ok {
				_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_COLOR, args[6].span, "invalid_rgb_alpha", expected = "<alpha-value>")
				return {}, false
			}
			has_alpha = true
		}
		return Css_Color{
			span      = fn.span,
			kind      = .Function,
			space     = .Srgb,
			has_alpha = has_alpha,
			c1        = c1,
			c2        = c2,
			c3        = c3,
			alpha     = alpha,
			name      = fn.name,
		}, true
	}

	return _parse_modern_3ch_func(fn, .Srgb, sf, bag)
}

// Parse `hsl(...)` / `hsla(...)` in legacy comma or modern space+`/` syntax.
@(private = "file", require_results)
_parse_hsl_func :: proc(
	fn: ^css_ast.Function_Value,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag,
) -> (
	Css_Color,
	bool,
) {
	args := fn.args
	if _has_top_level_comma(args) {
		if len(args) != 5 && len(args) != 7 {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_COLOR, fn.span, "invalid_hsl_comma_args", expected = "hsl(h, s%, l% [, a])")
			return {}, false
		}
		if !_cv_is_comma(args[1]) || !_cv_is_comma(args[3]) || (len(args) == 7 && !_cv_is_comma(args[5])) {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_COLOR, fn.span, "invalid_hsl_comma_sep", expected = ",")
			return {}, false
		}
		c1, ok1 := _parse_channel(args[0], .Hue, sf, allow_none = false)
		c2, ok2 := _parse_channel(args[2], .Pct_Only, sf, allow_none = false)
		c3, ok3 := _parse_channel(args[4], .Pct_Only, sf, allow_none = false)
		if !(ok1 && ok2 && ok3) {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_COLOR, fn.span, "invalid_hsl_channel", expected = "hsl(<hue>, <percentage>, <percentage>)")
			return {}, false
		}
		alpha: Color_Channel
		has_alpha := false
		if len(args) == 7 {
			a_ok: bool
			alpha, a_ok = _parse_channel(args[6], .Num_Or_Pct, sf, allow_none = false)
			if !a_ok {
				_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_COLOR, args[6].span, "invalid_hsl_alpha", expected = "<alpha-value>")
				return {}, false
			}
			has_alpha = true
		}
		return Css_Color{
			span      = fn.span,
			kind      = .Function,
			space     = .Hsl,
			has_alpha = has_alpha,
			c1        = c1,
			c2        = c2,
			c3        = c3,
			alpha     = alpha,
			name      = fn.name,
		}, true
	}

	return _parse_modern_3ch_func(fn, .Hsl, sf, bag)
}

// Parse modern space-separated 3-channel color function `fn(c1 c2 c3 [/ alpha])`.
@(private = "file", require_results)
_parse_modern_3ch_func :: proc(
	fn: ^css_ast.Function_Value,
	space: Color_Space,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag,
) -> (
	Css_Color,
	bool,
) {
	c1, c2, c3, alpha, has_alpha, ok := _parse_3ch_and_alpha(fn.args, space, sf, is_relative = false)
	if !ok {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_COLOR, fn.span, "invalid_color_channels", expected = "c1 c2 c3 [/ alpha]")
		return {}, false
	}
	return Css_Color{
		span      = fn.span,
		kind      = .Function,
		space     = space,
		has_alpha = has_alpha,
		c1        = c1,
		c2        = c2,
		c3        = c3,
		alpha     = alpha,
		name      = fn.name,
	}, true
}

@(private = "file", require_results)
_parse_3ch_and_alpha :: proc "contextless" (
	args: []css_ast.Component_Value,
	space: Color_Space,
	sf: ^source.Source_File,
	is_relative: bool,
) -> (
	c1, c2, c3, alpha: Color_Channel,
	has_alpha: bool,
	ok: bool,
) {
	if len(args) != 3 && len(args) != 5 {
		return {}, {}, {}, {}, false, false
	}
	a1, a2, a3 := _space_channel_accepts(space)
	ok1, ok2, ok3: bool
	c1, ok1 = _parse_channel(args[0], a1, sf, allow_none = true, relative_space = space, is_relative = is_relative)
	c2, ok2 = _parse_channel(args[1], a2, sf, allow_none = true, relative_space = space, is_relative = is_relative)
	c3, ok3 = _parse_channel(args[2], a3, sf, allow_none = true, relative_space = space, is_relative = is_relative)
	if !(ok1 && ok2 && ok3) {
		return {}, {}, {}, {}, false, false
	}
	if len(args) == 5 {
		if !_cv_is_slash(args[3]) {
			return {}, {}, {}, {}, false, false
		}
		a_ok: bool
		alpha, a_ok = _parse_channel(args[4], .Num_Or_Pct, sf, allow_none = true, relative_space = space, is_relative = is_relative)
		if !a_ok {
			return {}, {}, {}, {}, false, false
		}
		has_alpha = true
	}
	return c1, c2, c3, alpha, has_alpha, true
}

// Parse `color(<predefined-space> c1 c2 c3 [/ alpha])` and `color(from <color> <predefined-space> c1 c2 c3 [/ alpha])`.
@(private = "file", require_results)
_parse_color_space_func :: proc(
	a: ^arena.Arena,
	fn: ^css_ast.Function_Value,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag,
	depth: u32,
) -> (
	Css_Color,
	bool,
) {
	args := fn.args
	if _starts_with_from(args, sf) {
		if len(args) < 6 {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_COLOR, fn.span, "invalid_relative_color_func", expected = "color(from <color> <space> c1 c2 c3 [/ alpha])")
			return {}, false
		}
		origin, ok_orig := _parse_color_token_inner(a, args[1], sf, bag, allow_var = true, depth = depth)
		if !ok_orig {
			return {}, false
		}
		if args[2].kind != .Ident {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_COLOR, args[2].span, "expected_color_space", expected = "<predefined-rgb-space> | xyz*")
			return {}, false
		}
		space_name := _cv_ident_text(args[2], sf)
		space, ok_sp := _lookup_predefined_color_fn_space(space_name)
		if !ok_sp {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_COLOR, args[2].span, "unknown_predefined_color_space", expected = "srgb | display-p3 | ...", found = space_name)
			return {}, false
		}
		c1, c2, c3, alpha, has_alpha, ok_ch := _parse_3ch_and_alpha(args[3:], space, sf, is_relative = true)
		if !ok_ch {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_COLOR, fn.span, "invalid_relative_color_channels", expected = "c1 c2 c3 [/ alpha]")
			return {}, false
		}
		rel_ptr: ^Relative_Color
		if a != nil {
			ptr, alloc_err := arena.alloc_clone(a, Relative_Color{
				origin    = origin,
				space     = space,
				has_alpha = has_alpha,
				c1        = c1,
				c2        = c2,
				c3        = c3,
				alpha     = alpha,
			})
			if alloc_err != nil {
				return {}, false
			}
			rel_ptr = ptr
		}
		return Css_Color{
			span      = fn.span,
			kind      = .Relative,
			space     = space,
			has_alpha = has_alpha,
			name      = fn.name,
			relative  = rel_ptr,
		}, true
	}

	if len(args) < 4 || args[0].kind != .Ident {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_COLOR, fn.span, "invalid_color_func", expected = "color(<space> c1 c2 c3 [/ alpha])")
		return {}, false
	}
	space_name := _cv_ident_text(args[0], sf)
	space, ok_sp := _lookup_predefined_color_fn_space(space_name)
	if !ok_sp {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_COLOR, args[0].span, "unknown_predefined_color_space", expected = "srgb | display-p3 | ...", found = space_name)
		return {}, false
	}
	c1, c2, c3, alpha, has_alpha, ok_ch := _parse_3ch_and_alpha(args[1:], space, sf, is_relative = false)
	if !ok_ch {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_COLOR, fn.span, "invalid_color_func_channels", expected = "c1 c2 c3 [/ alpha]")
		return {}, false
	}
	return Css_Color{
		span      = fn.span,
		kind      = .Function,
		space     = space,
		has_alpha = has_alpha,
		c1        = c1,
		c2        = c2,
		c3        = c3,
		alpha     = alpha,
		name      = fn.name,
	}, true
}

@(private = "file", require_results)
_lookup_predefined_color_fn_space :: proc "contextless" (name: string) -> (Color_Space, bool) {
	sp_val, ok := lookup_color_space(name)
	if !ok {
		return .Srgb, false
	}
	#partial switch sp_val {
	case .Srgb, .Srgb_Linear, .Display_P3, .Display_P3_Linear, .A98_Rgb, .Prophoto_Rgb, .Rec2020, .Xyz_D50, .Xyz_D65:
		return sp_val, true
	}
	return .Srgb, false
}

@(private = "file", require_results)
_is_polar_color_space :: #force_inline proc "contextless" (space: Color_Space) -> bool {
	#partial switch space {
	case .Hsl, .Hwb, .Lch, .Oklch:
		return true
	}
	return false
}

// Parse relative color syntax `<fn>(from <color> c1 c2 c3 [/ alpha])`.
@(private = "file", require_results)
_parse_relative_color_fn :: proc(
	a: ^arena.Arena,
	fn: ^css_ast.Function_Value,
	space: Color_Space,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag,
	depth: u32,
) -> (
	Css_Color,
	bool,
) {
	args := fn.args
	if len(args) < 5 {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_COLOR, fn.span, "invalid_relative_color", expected = "from <color> c1 c2 c3 [/ alpha]")
		return {}, false
	}
	origin, ok_orig := _parse_color_token_inner(a, args[1], sf, bag, allow_var = true, depth = depth)
	if !ok_orig {
		return {}, false
	}
	c1, c2, c3, alpha, has_alpha, ok_ch := _parse_3ch_and_alpha(args[2:], space, sf, is_relative = true)
	if !ok_ch {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_COLOR, fn.span, "invalid_relative_color_channels", expected = "c1 c2 c3 [/ alpha]")
		return {}, false
	}
	rel_ptr: ^Relative_Color
	if a != nil {
		ptr, err := arena.alloc_clone(a, Relative_Color{
			origin    = origin,
			space     = space,
			has_alpha = has_alpha,
			c1        = c1,
			c2        = c2,
			c3        = c3,
			alpha     = alpha,
		})
		if err != nil {
			return {}, false
		}
		rel_ptr = ptr
	}
	return Css_Color{
		span      = fn.span,
		kind      = .Relative,
		space     = space,
		has_alpha = has_alpha,
		name      = fn.name,
		relative  = rel_ptr,
	}, true
}

// Parse 2026 `alpha(from <color> [/ <alpha>])`.
@(private = "file", require_results)
_parse_alpha_func :: proc(
	a: ^arena.Arena,
	fn: ^css_ast.Function_Value,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag,
	depth: u32,
) -> (
	Css_Color,
	bool,
) {
	args := fn.args
	if !_starts_with_from(args, sf) || (len(args) != 2 && len(args) != 4) {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_COLOR, fn.span, "invalid_alpha_func", expected = "alpha(from <color> [/ <alpha>])")
		return {}, false
	}
	origin, ok_orig := _parse_color_token_inner(a, args[1], sf, bag, allow_var = true, depth = depth)
	if !ok_orig {
		return {}, false
	}
	alpha: Color_Channel
	has_alpha := false
	if len(args) == 4 {
		if !_cv_is_slash(args[2]) {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_COLOR, args[2].span, "expected_alpha_slash", expected = "/")
			return {}, false
		}
		a_ok: bool
		alpha, a_ok = _parse_channel(args[3], .Num_Or_Pct, sf, allow_none = true, relative_space = .Srgb, is_relative = true, alpha_only = true)
		if !a_ok {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_COLOR, args[3].span, "invalid_alpha_value", expected = "<alpha-value>")
			return {}, false
		}
		has_alpha = true
	}
	rel_ptr: ^Relative_Color
	if a != nil {
		ptr, err := arena.alloc_clone(a, Relative_Color{
			origin        = origin,
			space         = origin.space,
			has_alpha     = has_alpha,
			is_alpha_func = true,
			alpha         = alpha,
		})
		if err != nil {
			return {}, false
		}
		rel_ptr = ptr
	}
	return Css_Color{
		span      = fn.span,
		kind      = .Relative,
		space     = origin.space,
		has_alpha = has_alpha,
		alpha     = alpha,
		name      = fn.name,
		relative  = rel_ptr,
	}, true
}

// Parse `light-dark(<light>, <dark>)`.
@(private = "file", require_results)
_parse_light_dark_func :: proc(
	a: ^arena.Arena,
	fn: ^css_ast.Function_Value,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag,
	depth: u32,
) -> (
	Css_Color,
	bool,
) {
	args := fn.args
	if len(args) != 3 || !_cv_is_comma(args[1]) {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_COLOR, fn.span, "invalid_light_dark", expected = "light-dark(<color>, <color>)")
		return {}, false
	}
	light, ok_l := _parse_color_token_inner(a, args[0], sf, bag, allow_var = true, depth = depth)
	if !ok_l {
		return {}, false
	}
	dark, ok_d := _parse_color_token_inner(a, args[2], sf, bag, allow_var = true, depth = depth)
	if !ok_d {
		return {}, false
	}
	ld_ptr: ^Light_Dark_Color
	if a != nil {
		ptr, err := arena.alloc_clone(a, Light_Dark_Color{light = light, dark = dark})
		if err != nil {
			return {}, false
		}
		ld_ptr = ptr
	}
	return Css_Color{
		span       = fn.span,
		kind       = .Light_Dark,
		name       = fn.name,
		light_dark = ld_ptr,
	}, true
}

// Parse `color-mix(in <space> [<hue-method> hue], <color> [<pct>]?, <color> [<pct>]?, ...)`.
@(private = "file", require_results)
_parse_color_mix_func :: proc(
	a: ^arena.Arena,
	fn: ^css_ast.Function_Value,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag,
	depth: u32,
) -> (
	Css_Color,
	bool,
) {
	args := fn.args
	if len(args) < 5 {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_COLOR, fn.span, "invalid_color_mix", expected = "color-mix(in <space>, <color>, <color>)")
		return {}, false
	}

	// Find first comma separating `in <color-interpolation-method>` from stops.
	first_comma := -1
	for i in 0 ..< len(args) {
		if _cv_is_comma(args[i]) {
			first_comma = i
			break
		}
	}
	if first_comma < 2 {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_COLOR, fn.span, "missing_color_mix_method", expected = "in <color-space>")
		return {}, false
	}

	method_vals := args[:first_comma]
	if method_vals[0].kind != .Ident || !css_syntax.ascii_ieq(_cv_ident_text(method_vals[0], sf), "in") {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_COLOR, method_vals[0].span, "expected_color_mix_in", expected = "in")
		return {}, false
	}
	if method_vals[1].kind != .Ident {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_COLOR, method_vals[1].span, "expected_color_mix_space", expected = "<color-space>")
		return {}, false
	}
	space_name := _cv_ident_text(method_vals[1], sf)
	space, ok_sp := lookup_color_space(space_name)
	if !ok_sp {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_COLOR, method_vals[1].span, "unknown_color_mix_space", expected = "<color-space>", found = space_name)
		return {}, false
	}

	hue_mode := Hue_Interpolation.Shorter
	has_hue := false
	if len(method_vals) == 4 {
		if !_is_polar_color_space(space) {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_COLOR, method_vals[2].span, "hue_method_on_rectangular_space", expected = "polar color space")
			return {}, false
		}
		if method_vals[2].kind != .Ident || method_vals[3].kind != .Ident || !css_syntax.ascii_ieq(_cv_ident_text(method_vals[3], sf), "hue") {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_COLOR, method_vals[2].span, "invalid_hue_interpolation", expected = "<shorter|longer|increasing|decreasing> hue")
			return {}, false
		}
		hm_txt := _cv_ident_text(method_vals[2], sf)
		if css_syntax.ascii_ieq(hm_txt, "shorter") {
			hue_mode = .Shorter
		} else if css_syntax.ascii_ieq(hm_txt, "longer") {
			hue_mode = .Longer
		} else if css_syntax.ascii_ieq(hm_txt, "increasing") {
			hue_mode = .Increasing
		} else if css_syntax.ascii_ieq(hm_txt, "decreasing") {
			hue_mode = .Decreasing
		} else {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_COLOR, method_vals[2].span, "unknown_hue_interpolation", expected = "shorter | longer | increasing | decreasing", found = hm_txt)
			return {}, false
		}
		has_hue = true
	} else if len(method_vals) != 2 {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_COLOR, _values_span(method_vals), "invalid_color_mix_method", expected = "in <space> [<hue-method> hue]")
		return {}, false
	}

	// Count comma-separated color stops (supports 2+ stops including 2026 multi-color 3+ stops).
	rest := args[first_comma + 1:]
	if len(rest) == 0 {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_COLOR, fn.span, "missing_color_mix_stops", expected = "at least 2 color stops")
		return {}, false
	}

	stop_count := 1
	for cv in rest {
		if _cv_is_comma(cv) {
			stop_count += 1
		}
	}
	if stop_count < 2 {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_COLOR, fn.span, "too_few_color_mix_stops", expected = "at least 2 color stops")
		return {}, false
	}

	stops: []Color_Mix_Stop
	if a != nil {
		alloc_stops, err := arena.alloc_slice(a, Color_Mix_Stop, stop_count)
		if err != nil {
			return {}, false
		}
		stops = alloc_stops
	}

	stop_idx := 0
	seg_start := 0
	all_static_pct := true
	static_pct_sum: f64 = 0
	for i := 0; i <= len(rest); i += 1 {
		if i < len(rest) && !_cv_is_comma(rest[i]) {
			continue
		}
		seg := rest[seg_start:i]
		seg_start = i + 1
		stop, is_dynamic_pct, ok_stop := _parse_color_mix_stop(a, seg, sf, bag, depth)
		if !ok_stop {
			return {}, false
		}
		if !stop.has_percentage || is_dynamic_pct {
			all_static_pct = false
		} else {
			static_pct_sum += stop.percentage
		}
		if a != nil {
			stops[stop_idx] = stop
		}
		stop_idx += 1
	}

	// CSS Color 5 §2.2: if all stops specify percentages summing to 0%, color-mix() is invalid.
	if all_static_pct && static_pct_sum == 0 {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_COLOR, fn.span, "color_mix_zero_sum_percentages", expected = "non-zero percentage sum")
		return {}, false
	}

	mix_ptr: ^Color_Mix
	if a != nil {
		ptr, err := arena.alloc_clone(a, Color_Mix{
			space    = space,
			hue_mode = hue_mode,
			has_hue  = has_hue,
			stops    = stops,
		})
		if err != nil {
			return {}, false
		}
		mix_ptr = ptr
	}

	return Css_Color{
		span  = fn.span,
		kind  = .Color_Mix,
		space = space,
		name  = fn.name,
		mix   = mix_ptr,
	}, true
}

@(private = "file", require_results)
_parse_color_mix_pct :: proc(
	a: ^arena.Arena,
	cv: css_ast.Component_Value,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag,
) -> (
	pct: f64,
	is_dynamic: bool,
	ok: bool,
) {
	if cv.kind == .Percentage {
		v := cv.payload.num
		if v < 0 || v > 100 {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_COLOR, cv.span, "color_mix_percentage_out_of_range", expected = "0%..100%")
			return 0, false, false
		}
		return v, false, true
	}
	if cv.kind == .Function && cv.payload.func != nil {
		if _, is_math := lookup_math_func(cv.payload.func.name); is_math {
			if a != nil {
				expr, ok_m := parse_math_expr(a, cv, sf, bag)
				if !ok_m {
					return 0, false, false
				}
				if sv, ok_s := simplify_math_expr(expr); ok_s {
					if sv.kind != .Percentage || sv.value < 0 || sv.value > 100 {
						_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_COLOR, cv.span, "color_mix_percentage_out_of_range", expected = "0%..100%")
						return 0, false, false
					}
					return sv.value, false, true
				}
			}
			return 0, true, true
		}
	}
	return 0, false, false
}

@(private = "file", require_results)
_parse_color_mix_stop :: proc(
	a: ^arena.Arena,
	seg: []css_ast.Component_Value,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag,
	depth: u32,
) -> (
	stop: Color_Mix_Stop,
	is_dynamic_pct: bool,
	ok: bool,
) {
	if len(seg) == 1 {
		col, col_ok := _parse_color_token_inner(a, seg[0], sf, bag, allow_var = true, depth = depth)
		if !col_ok {
			return {}, false, false
		}
		return Color_Mix_Stop{color = col}, false, true
	}
	if len(seg) == 2 {
		// `<color> <percentage>` or `<percentage> <color>` (including math functions like `calc(...)`).
		seg1_is_pct := seg[1].kind == .Percentage || (seg[1].kind == .Function && seg[1].payload.func != nil && _is_pure_math_fn(seg[1].payload.func.name))
		if seg1_is_pct {
			pct, is_dyn, pct_ok := _parse_color_mix_pct(a, seg[1], sf, bag)
			if !pct_ok {
				return {}, false, false
			}
			col, col_ok := _parse_color_token_inner(a, seg[0], sf, bag, allow_var = true, depth = depth)
			if !col_ok {
				return {}, false, false
			}
			return Color_Mix_Stop{color = col, percentage = pct, has_percentage = true}, is_dyn, true
		}
		seg0_is_pct := seg[0].kind == .Percentage || (seg[0].kind == .Function && seg[0].payload.func != nil && _is_pure_math_fn(seg[0].payload.func.name))
		if seg0_is_pct {
			pct, is_dyn, pct_ok := _parse_color_mix_pct(a, seg[0], sf, bag)
			if !pct_ok {
				return {}, false, false
			}
			col, col_ok := _parse_color_token_inner(a, seg[1], sf, bag, allow_var = true, depth = depth)
			if !col_ok {
				return {}, false, false
			}
			return Color_Mix_Stop{color = col, percentage = pct, has_percentage = true}, is_dyn, true
		}
	}
	_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_COLOR, _values_span(seg), "invalid_color_mix_stop", expected = "<color> [<percentage>]?")
	return {}, false, false
}

@(private = "file", require_results)
_is_pure_math_fn :: #force_inline proc "contextless" (name: string) -> bool {
	_, ok := lookup_math_func(name)
	return ok
}
