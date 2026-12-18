#+vet explicit-allocators
package css_values

import "core:math"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import css_ast "mimir_css:ast"
import css_syntax "mimir_css:syntax"

// Generic typed CSS dimension (value + unit + source span).
Dimension :: struct {
	value: f64,
	span:  sp.Span,
	unit:  css_syntax.Unit_Kind,
	_pad:  [7]u8,
}

// CSS `<length>` value (absolute, font-relative, viewport, or container query unit).
Length :: struct {
	value: f64,
	span:  sp.Span,
	unit:  css_syntax.Unit_Kind,
	_pad:  [7]u8,
}

// CSS `<angle>` value (`deg`, `grad`, `rad`, `turn`).
Angle :: struct {
	value: f64,
	span:  sp.Span,
	unit:  css_syntax.Unit_Kind,
	_pad:  [7]u8,
}

// CSS `<time>` value (`s`, `ms`).
Time :: struct {
	value: f64,
	span:  sp.Span,
	unit:  css_syntax.Unit_Kind,
	_pad:  [7]u8,
}

// CSS `<resolution>` value (`dpi`, `dpcm`, `dppx`, `x`).
Resolution :: struct {
	value: f64,
	span:  sp.Span,
	unit:  css_syntax.Unit_Kind,
	_pad:  [7]u8,
}

// CSS `<flex>` value (`fr`).
Flex :: struct {
	value: f64,
	span:  sp.Span,
	unit:  css_syntax.Unit_Kind,
	_pad:  [7]u8,
}

// CSS `<percentage>` value (raw percentage number, e.g. `50%` -> `value = 50.0`).
Percentage :: struct {
	value: f64,
	span:  sp.Span,
}

// Discriminant for `Length_Percentage`.
Length_Percentage_Kind :: enum u8 {
	Length     = 0,
	Percentage = 1,
}

// CSS `<length-percentage>` value.
Length_Percentage :: struct {
	value: f64,
	span:  sp.Span,
	kind:  Length_Percentage_Kind,
	unit:  css_syntax.Unit_Kind,
	_pad:  [6]u8,
}

// CSS Values L4 `<ratio>` (`<number [0,∞]> [ / <number [0,∞]> ]?`).
Ratio :: struct {
	width:  f64,
	height: f64,
	span:   sp.Span,
}

#assert(size_of(Dimension) == 24)
#assert(size_of(Length) == 24)
#assert(size_of(Angle) == 24)
#assert(size_of(Time) == 24)
#assert(size_of(Resolution) == 24)
#assert(size_of(Flex) == 24)
#assert(size_of(Percentage) == 16)
#assert(size_of(Length_Percentage) == 24)
#assert(size_of(Ratio) == 24)

// Parse any recognized CSS `<dimension>` token.
@(require_results)
parse_dimension :: proc(
	cv: css_ast.Component_Value,
	sf: ^source.Source_File = nil,
	bag: ^diag.Diag_Bag = nil,
) -> (
	Dimension,
	bool,
) {
	if cv.kind == .Dimension && cv.unit != .Unknown {
		return Dimension{
			value = cv.payload.num,
			span  = cv.span,
			unit  = cv.unit,
		}, true
	}
	_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_DIMENSION, cv.span, "invalid_dimension", expected = "<dimension>")
	return {}, false
}

// Parse a CSS `<length>` token (optionally accepting unitless `0`, which canonicalizes to `0px`).
@(require_results)
parse_length :: proc(
	cv: css_ast.Component_Value,
	sf: ^source.Source_File = nil,
	bag: ^diag.Diag_Bag = nil,
	allow_unitless_zero := true,
) -> (
	Length,
	bool,
) {
	if cv.kind == .Dimension && css_syntax.unit_category(cv.unit) == .Length {
		return Length{
			value = cv.payload.num,
			span  = cv.span,
			unit  = cv.unit,
		}, true
	}
	if allow_unitless_zero && cv.kind == .Number && cv.payload.num == 0 {
		return Length{
			value = 0,
			span  = cv.span,
			unit  = .Px,
		}, true
	}
	_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_DIMENSION, cv.span, "invalid_length", expected = "<length>")
	return {}, false
}

// Parse a CSS `<angle>` token (optionally accepting unitless `0`, which canonicalizes to `0deg`).
@(require_results)
parse_angle :: proc(
	cv: css_ast.Component_Value,
	sf: ^source.Source_File = nil,
	bag: ^diag.Diag_Bag = nil,
	allow_unitless_zero := true,
) -> (
	Angle,
	bool,
) {
	if cv.kind == .Dimension && css_syntax.unit_category(cv.unit) == .Angle {
		return Angle{
			value = cv.payload.num,
			span  = cv.span,
			unit  = cv.unit,
		}, true
	}
	if allow_unitless_zero && cv.kind == .Number && cv.payload.num == 0 {
		return Angle{
			value = 0,
			span  = cv.span,
			unit  = .Deg,
		}, true
	}
	_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_DIMENSION, cv.span, "invalid_angle", expected = "<angle>")
	return {}, false
}

// Parse a CSS `<time>` token (`s` or `ms`; unitless `0` is disallowed per CSS Values L4).
@(require_results)
parse_time :: proc(
	cv: css_ast.Component_Value,
	sf: ^source.Source_File = nil,
	bag: ^diag.Diag_Bag = nil,
) -> (
	Time,
	bool,
) {
	if cv.kind == .Dimension && css_syntax.unit_category(cv.unit) == .Time {
		return Time{
			value = cv.payload.num,
			span  = cv.span,
			unit  = cv.unit,
		}, true
	}
	_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_DIMENSION, cv.span, "invalid_time", expected = "<time>")
	return {}, false
}

// Parse a CSS `<resolution>` token (`dpi`, `dpcm`, `dppx`, `x`; negative values rejected per spec).
@(require_results)
parse_resolution :: proc(
	cv: css_ast.Component_Value,
	sf: ^source.Source_File = nil,
	bag: ^diag.Diag_Bag = nil,
) -> (
	Resolution,
	bool,
) {
	if cv.kind == .Dimension &&
		css_syntax.unit_category(cv.unit) == .Resolution &&
		cv.payload.num >= 0 {
		return Resolution{
			value = cv.payload.num,
			span  = cv.span,
			unit  = cv.unit,
		}, true
	}
	_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_DIMENSION, cv.span, "invalid_resolution", expected = "<resolution>")
	return {}, false
}

// Parse a CSS `<flex>` token (`fr`).
@(require_results)
parse_flex :: proc(
	cv: css_ast.Component_Value,
	sf: ^source.Source_File = nil,
	bag: ^diag.Diag_Bag = nil,
) -> (
	Flex,
	bool,
) {
	if cv.kind == .Dimension && css_syntax.unit_category(cv.unit) == .Flex {
		return Flex{
			value = cv.payload.num,
			span  = cv.span,
			unit  = cv.unit,
		}, true
	}
	_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_DIMENSION, cv.span, "invalid_flex", expected = "<flex>")
	return {}, false
}

// Parse a CSS `<percentage>` token.
@(require_results)
parse_percentage :: proc(
	cv: css_ast.Component_Value,
	sf: ^source.Source_File = nil,
	bag: ^diag.Diag_Bag = nil,
) -> (
	Percentage,
	bool,
) {
	if cv.kind == .Percentage {
		return Percentage{
			value = cv.payload.num,
			span  = cv.span,
		}, true
	}
	_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_DIMENSION, cv.span, "invalid_percentage", expected = "<percentage>")
	return {}, false
}

// Parse a CSS `<length-percentage>` token (accepting `<percentage>`, `<length>`, or unitless `0` when enabled).
@(require_results)
parse_length_percentage :: proc(
	cv: css_ast.Component_Value,
	sf: ^source.Source_File = nil,
	bag: ^diag.Diag_Bag = nil,
	allow_unitless_zero := true,
) -> (
	Length_Percentage,
	bool,
) {
	if cv.kind == .Percentage {
		return Length_Percentage{
			value = cv.payload.num,
			span  = cv.span,
			kind  = .Percentage,
		}, true
	}
	if l, ok := parse_length(cv, sf, nil, allow_unitless_zero); ok {
		return Length_Percentage{
			value = l.value,
			span  = l.span,
			kind  = .Length,
			unit  = l.unit,
		}, true
	}
	_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_DIMENSION, cv.span, "invalid_length_percentage", expected = "<length-percentage>")
	return {}, false
}

// Parse a CSS Values L4 `<ratio>` (`<number [0,∞]> [ / <number [0,∞]> ]?`).
@(require_results)
parse_ratio :: proc(
	vals: []css_ast.Component_Value,
	sf: ^source.Source_File = nil,
	bag: ^diag.Diag_Bag = nil,
) -> (
	Ratio,
	bool,
) {
	if len(vals) == 1 {
		v0 := vals[0]
		if v0.kind == .Number && v0.payload.num >= 0 && !math.is_nan(v0.payload.num) {
			return Ratio{
				width  = v0.payload.num,
				height = 1,
				span   = v0.span,
			}, true
		}
	} else if len(vals) == 3 {
		v0 := vals[0]
		v1 := vals[1]
		v2 := vals[2]
		if v0.kind == .Number &&
			_cv_is_slash(v1) &&
			v2.kind == .Number &&
			v0.payload.num >= 0 &&
			v2.payload.num >= 0 &&
			!math.is_nan(v0.payload.num) &&
			!math.is_nan(v2.payload.num) {
			return Ratio{
				width  = v0.payload.num,
				height = v2.payload.num,
				span   = sp.merge(v0.span, v2.span),
			}, true
		}
	}
	_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_DIMENSION, _values_span(vals), "invalid_ratio", expected = "<ratio>")
	return {}, false
}

// --- Exact CSS Values Level 4 Unit Conversion Helpers ---

// Convert an absolute CSS `<length>` (`px`, `cm`, `mm`, `q`, `in`, `pc`, `pt`) to CSS pixels.
// Returns (0, false) for relative units (`em`, `rem`, `vw`, `cqi`, etc.).
@(require_results)
length_to_px :: proc "contextless" (l: Length) -> (f64, bool) {
	#partial switch l.unit {
	case .Px:
		return l.value, true
	case .In:
		return l.value * 96.0, true
	case .Cm:
		return l.value * (96.0 / 2.54), true
	case .Mm:
		return l.value * (96.0 / 25.4), true
	case .Q:
		return l.value * (96.0 / 101.6), true
	case .Pt:
		return l.value * (96.0 / 72.0), true
	case .Pc:
		return l.value * 16.0, true
	}
	return 0, false
}

// Convert any CSS `<angle>` (`deg`, `grad`, `rad`, `turn`) to degrees.
@(require_results)
angle_to_deg :: proc "contextless" (a: Angle) -> (f64, bool) {
	#partial switch a.unit {
	case .Deg:
		return a.value, true
	case .Grad:
		return a.value * 0.9, true
	case .Rad:
		return a.value * (180.0 / math.PI), true
	case .Turn:
		return a.value * 360.0, true
	}
	return 0, false
}

// Convert any CSS `<time>` (`s`, `ms`) to milliseconds.
@(require_results)
time_to_ms :: proc "contextless" (t: Time) -> (f64, bool) {
	#partial switch t.unit {
	case .Ms:
		return t.value, true
	case .S:
		return t.value * 1000.0, true
	}
	return 0, false
}

// Convert any CSS `<resolution>` (`dpi`, `dpcm`, `dppx`, `x`) to dots-per-pixel (`dppx`).
@(require_results)
resolution_to_dppx :: proc "contextless" (r: Resolution) -> (f64, bool) {
	#partial switch r.unit {
	case .Dppx, .X:
		return r.value, true
	case .Dpi:
		return r.value / 96.0, true
	case .Dpcm:
		return r.value * (2.54 / 96.0), true
	}
	return 0, false
}

// Convert a value+unit into its canonical convertible unit (`px`, `deg`, `ms`, `hz`, `dppx`), if convertible.
@(private, require_results)
_to_canonical_unit :: proc "contextless" (
	val: f64,
	unit: css_syntax.Unit_Kind,
) -> (
	canon_val: f64,
	canon_unit: css_syntax.Unit_Kind,
	ok: bool,
) {
	switch css_syntax.unit_category(unit) {
	case .Length:
		if px, px_ok := length_to_px(Length{value = val, unit = unit}); px_ok {
			return px, .Px, true
		}
		return val, unit, false
	case .Angle:
		if deg, deg_ok := angle_to_deg(Angle{value = val, unit = unit}); deg_ok {
			return deg, .Deg, true
		}
		return val, unit, false
	case .Time:
		if ms, ms_ok := time_to_ms(Time{value = val, unit = unit}); ms_ok {
			return ms, .Ms, true
		}
		return val, unit, false
	case .Frequency:
		#partial switch unit {
		case .Hz:
			return val, .Hz, true
		case .Khz:
			return val * 1000.0, .Hz, true
		}
		return val, unit, false
	case .Resolution:
		if dppx, r_ok := resolution_to_dppx(Resolution{value = val, unit = unit}); r_ok {
			return dppx, .Dppx, true
		}
		return val, unit, false
	case .Flex, .Unknown:
		return val, unit, false
	}
	return val, unit, false
}
