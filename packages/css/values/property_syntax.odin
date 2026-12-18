#+vet explicit-allocators
package css_values

import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import css_ast "mimir_css:ast"
import css_lexer "mimir_css:lexer"
import css_syntax "mimir_css:syntax"

// Supported `<syntax-component>` type kinds for CSS Properties & Values API (`@property`, `@function`, `attr()`).
Syntax_Component_Kind :: enum u8 {
	Universal = 0,
	Length,
	Number,
	Percentage,
	Length_Percentage,
	Color,
	Image,
	Url,
	Integer,
	Angle,
	Time,
	Resolution,
	Transform_Function,
	Transform_List,
	Custom_Ident,
	String,
	Ident_Literal,
}

// Repetition multiplier attached to a `<syntax-component>`.
Syntax_Multiplier :: enum u8 {
	Single     = 0,
	Space_List = 1, // `+`
	Comma_List = 2, // `#`
}

// Single alternative component inside a parsed `Property_Syntax`.
Syntax_Component :: struct {
	kind:       Syntax_Component_Kind,
	multiplier: Syntax_Multiplier,
	literal:    string,
}

// Parsed CSS Properties & Values L1 `<syntax>` definition (`"*"` or `|`-separated components).
Property_Syntax :: struct {
	is_universal: bool,
	components:   []Syntax_Component,
}

@(private = "file")
Syntax_Type_Entry :: struct {
	name: string,
	kind: Syntax_Component_Kind,
}

// Sorted strictly ascending by lowercase ASCII name.
@(rodata)
SYNTAX_TYPE_TABLE := [?]Syntax_Type_Entry{
	{"angle", .Angle},
	{"color", .Color},
	{"custom-ident", .Custom_Ident},
	{"image", .Image},
	{"integer", .Integer},
	{"length", .Length},
	{"length-percentage", .Length_Percentage},
	{"number", .Number},
	{"percentage", .Percentage},
	{"resolution", .Resolution},
	{"string", .String},
	{"time", .Time},
	{"transform-function", .Transform_Function},
	{"transform-list", .Transform_List},
	{"url", .Url},
}

// Sorted strictly ascending by lowercase ASCII name.
@(rodata)
TRANSFORM_FUNCTION_TABLE := [?]string{
	"matrix",
	"matrix3d",
	"perspective",
	"rotate",
	"rotate3d",
	"rotatex",
	"rotatey",
	"rotatez",
	"scale",
	"scale3d",
	"scalex",
	"scaley",
	"scalez",
	"skew",
	"skewx",
	"skewy",
	"translate",
	"translate3d",
	"translatex",
	"translatey",
	"translatez",
}

// Sorted strictly ascending by lowercase ASCII name.
@(rodata)
IMAGE_FUNCTION_TABLE := [?]string{
	"conic-gradient",
	"cross-fade",
	"element",
	"image",
	"image-set",
	"light-dark",
	"linear-gradient",
	"paint",
	"radial-gradient",
	"repeating-conic-gradient",
	"repeating-linear-gradient",
	"repeating-radial-gradient",
	"url",
}

// Parse a CSS Properties & Values L1 `@property` `syntax:` string (stripping outer quotes if present).
// Accepts `"*"` or `|`-separated `<type>[+|#]` / `<ident>[+|#]` components.
// Rejects invalid combinations such as `* | <color>`, `<transform-list>+`, unknown `<type>`, or CSS-wide keyword literals.
@(require_results)
parse_property_syntax :: proc(
	a: ^arena.Arena,
	raw_syntax_string: string,
	bag: ^diag.Diag_Bag = nil,
	span: sp.Span = {},
	oom_hit: ^bool = nil,
) -> (
	Property_Syntax,
	bool,
) {
	unquoted := css_lexer.strip_css_string_quotes(raw_syntax_string)
	return _parse_property_syntax_unquoted(a, unquoted, nil, bag, span, oom_hit)
}

@(private = "file", require_results)
_parse_property_syntax_unquoted :: proc(
	a: ^arena.Arena,
	unquoted: string,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag,
	span: sp.Span,
	oom_hit: ^bool,
) -> (
	Property_Syntax,
	bool,
) {
	s := _trim_css_ws(unquoted)
	if len(s) == 0 {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_PROPERTY_SYNTAX, span, "empty_property_syntax", expected = "\"*\" | <syntax-component>")
		return {}, false
	}

	// Universal syntax `"*"`.
	if s == "*" {
		comps: []Syntax_Component
		if a != nil {
			alloc_comps, err := arena.alloc_slice(a, Syntax_Component, 1)
			if err != nil {
				if oom_hit != nil {
					oom_hit^ = true
				}
				return {}, false
			}
			alloc_comps[0] = Syntax_Component{kind = .Universal, multiplier = .Single}
			comps = alloc_comps
		}
		return Property_Syntax{
			is_universal = true,
			components   = comps,
		}, true
	}

	// Count `|`-separated components in a single O(N) pass.
	comp_count := 1
	for i in 0 ..< len(s) {
		if s[i] == '|' {
			comp_count += 1
		}
	}

	comps: []Syntax_Component
	if a != nil {
		alloc_comps, err := arena.alloc_slice(a, Syntax_Component, comp_count)
		if err != nil {
			if oom_hit != nil {
				oom_hit^ = true
			}
			return {}, false
		}
		comps = alloc_comps
	}

	comp_idx := 0
	seg_start := 0
	for i := 0; i <= len(s); i += 1 {
		if i < len(s) && s[i] != '|' {
			continue
		}
		seg := _trim_css_ws(s[seg_start:i])
		seg_start = i + 1
		if len(seg) == 0 {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_PROPERTY_SYNTAX, span, "empty_syntax_combinator", expected = "<syntax-component>")
			return {}, false
		}
		comp, ok := _parse_single_syntax_component(seg, sf, bag, span)
		if !ok {
			return {}, false
		}
		if a != nil {
			comps[comp_idx] = comp
		}
		comp_idx += 1
	}

	return Property_Syntax{
		is_universal = false,
		components   = comps,
	}, true
}

// Parse a unified `<css-type>` from Component_Value tokens (e.g., `@property` string value,
// `attr(x type(<length> | <percentage>))`, or `@function` parameter/return type tokens).
@(require_results)
parse_css_type_values :: proc(
	a: ^arena.Arena,
	vals: []css_ast.Component_Value,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag = nil,
	oom_hit: ^bool = nil,
) -> (
	Property_Syntax,
	bool,
) {
	if len(vals) == 0 {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_PROPERTY_SYNTAX, sp.SPAN_NONE, "empty_css_type", expected = "<css-type>")
		return {}, false
	}
	if len(vals) == 1 && vals[0].kind == .String {
		// `_cv_string_text` already strips the single outer quote pair; do NOT double-strip.
		return _parse_property_syntax_unquoted(a, _cv_string_text(vals[0], sf), sf, bag, vals[0].span, oom_hit)
	}
	target := vals
	if len(vals) == 1 && vals[0].kind == .Function && vals[0].payload.func != nil && css_syntax.ascii_ieq(vals[0].payload.func.name, "type") {
		target = vals[0].payload.func.args
	}
	span := _values_span(target)
	if sf == nil || len(target) == 0 {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_PROPERTY_SYNTAX, span, "invalid_css_type", expected = "<css-type>")
		return {}, false
	}
	raw, ok := source.slice(sf, span)
	if !ok {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_PROPERTY_SYNTAX, span, "invalid_css_type_span", expected = "<css-type>")
		return {}, false
	}
	return _parse_property_syntax_unquoted(a, raw, sf, bag, span, oom_hit)
}

// Validate a CSS declaration / `@property` `initial-value` token list against a parsed `Property_Syntax`.
// Rejects `var(...)` anywhere in `vals` (per CSS Properties & Values L1 `initial-value` rules).
@(require_results)
validate_property_value :: proc(
	syntax: Property_Syntax,
	vals: []css_ast.Component_Value,
	sf: ^source.Source_File,
) -> bool {
	if _contains_var_function(vals) {
		return false
	}

	if syntax.is_universal {
		return true
	}

	if len(vals) == 0 || len(syntax.components) == 0 {
		return false
	}

	for comp in syntax.components {
		if _match_syntax_component(comp, vals, sf) {
			return true
		}
	}
	return false
}

// --- Internal syntax parser & validator helpers ---

@(private = "file", require_results)
_lookup_syntax_type :: proc "contextless" (name: string) -> (Syntax_Component_Kind, bool) {
	if len(name) < 3 || len(name) > 18 {
		return .Universal, false
	}
	lo := 0
	hi := len(SYNTAX_TYPE_TABLE)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		cmp := _ascii_icmp_lower_key(name, SYNTAX_TYPE_TABLE[mid].name)
		if cmp == 0 {
			return SYNTAX_TYPE_TABLE[mid].kind, true
		}
		if cmp < 0 {
			hi = mid
		} else {
			lo = mid + 1
		}
	}
	return .Universal, false
}

@(private = "file", require_results)
_lookup_sorted_name :: proc "contextless" (table: []string, name: string) -> bool {
	if len(name) == 0 {
		return false
	}
	lo := 0
	hi := len(table)
	for lo < hi {
		mid := lo + (hi - lo) / 2
		cmp := _ascii_icmp_lower_key(name, table[mid])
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

@(private = "file", require_results)
_parse_single_syntax_component :: proc(
	seg: string,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag,
	span: sp.Span,
) -> (
	Syntax_Component,
	bool,
) {
	if len(seg) == 0 {
		return {}, false
	}

	// Reject `*` anywhere inside an alternation or with multipliers.
	if seg[0] == '*' {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_PROPERTY_SYNTAX, span, "universal_syntax_must_be_alone", expected = "\"*\"")
		return {}, false
	}

	// Trailing multiplier (`+` or `#`) must attach directly with no preceding whitespace.
	mult := Syntax_Multiplier.Single
	body := seg
	last := seg[len(seg) - 1]
	if last == '+' {
		mult = .Space_List
		body = seg[:len(seg) - 1]
	} else if last == '#' {
		mult = .Comma_List
		body = seg[:len(seg) - 1]
	}

	if len(body) == 0 || _is_css_ws(body[len(body) - 1]) {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_PROPERTY_SYNTAX, span, "invalid_syntax_multiplier", expected = "<type>[+|#]")
		return {}, false
	}

	// Typed `<type-name>` form.
	if body[0] == '<' {
		if len(body) < 3 || body[len(body) - 1] != '>' {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_PROPERTY_SYNTAX, span, "unclosed_syntax_type", expected = "<type-name>")
			return {}, false
		}
		type_name := body[1:len(body) - 1]
		// Reject inner whitespace or nested angle brackets.
		for i in 0 ..< len(type_name) {
			b := type_name[i]
			if _is_css_ws(b) || b == '<' || b == '>' {
				_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_PROPERTY_SYNTAX, span, "invalid_syntax_type_name", found = type_name)
				return {}, false
			}
		}
		kind, ok := _lookup_syntax_type(type_name)
		if !ok {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_PROPERTY_SYNTAX, span, "unknown_syntax_type", found = type_name)
			return {}, false
		}
		// CSS Properties & Values L1 §3: `<transform-list>` cannot be combined with `+` or `#`.
		if kind == .Transform_List && mult != .Single {
			_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_PROPERTY_SYNTAX, span, "transform_list_multiplier_forbidden", expected = "<transform-list>")
			return {}, false
		}
		return Syntax_Component{
			kind       = kind,
			multiplier = mult,
		}, true
	}

	// Custom identifier literal (`auto`, `none`, `small`, etc.).
	if !_is_valid_syntax_ident(body) {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_PROPERTY_SYNTAX, span, "invalid_syntax_ident", found = body)
		return {}, false
	}
	if css_syntax.lookup_css_wide_keyword(body) != .None || css_syntax.ascii_ieq(body, "default") {
		_emit_diag(bag, sf, css_syntax.DIAG_C_INVALID_PROPERTY_SYNTAX, span, "reserved_keyword_in_syntax", found = body)
		return {}, false
	}

	return Syntax_Component{
		kind       = .Ident_Literal,
		multiplier = mult,
		literal    = body,
	}, true
}

@(private = "file", require_results)
_is_valid_syntax_ident :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	for i in 0 ..< len(s) {
		b := s[i]
		is_alpha := (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z')
		is_digit := b >= '0' && b <= '9'
		is_extra := b == '-' || b == '_' || b >= 0x80
		if !(is_alpha || is_digit || is_extra) {
			return false
		}
	}
	// Leading digit or `-<digit>` is not a valid CSS ident.
	b0 := s[0]
	if b0 >= '0' && b0 <= '9' {
		return false
	}
	if b0 == '-' && len(s) >= 2 && s[1] >= '0' && s[1] <= '9' {
		return false
	}
	if s == "-" {
		return false
	}
	return true
}

@(private = "file", require_results)
_match_syntax_component :: proc(
	comp: Syntax_Component,
	vals: []css_ast.Component_Value,
	sf: ^source.Source_File,
) -> bool {
	switch comp.multiplier {
	case .Single:
		return _match_single_value(comp, vals, sf)

	case .Space_List:
		if len(vals) == 0 {
			return false
		}
		for i in 0 ..< len(vals) {
			if !_match_single_value(comp, vals[i:i + 1], sf) {
				return false
			}
		}
		return true

	case .Comma_List:
		if len(vals) == 0 {
			return false
		}
		seg_start := 0
		for i := 0; i <= len(vals); i += 1 {
			if i < len(vals) && !_cv_is_comma(vals[i]) {
				continue
			}
			seg := vals[seg_start:i]
			seg_start = i + 1
			if len(seg) == 0 || !_match_single_value(comp, seg, sf) {
				return false
			}
		}
		return true
	}
	return false
}

@(private = "file", require_results)
_match_single_value :: proc(
	comp: Syntax_Component,
	vals: []css_ast.Component_Value,
	sf: ^source.Source_File,
) -> bool {
	if len(vals) == 0 {
		return false
	}

	if comp.kind == .Universal {
		return true
	}

	if comp.kind == .Transform_List {
		for cv in vals {
			if !_is_transform_function(cv) {
				return false
			}
		}
		return true
	}

	if len(vals) != 1 {
		return false
	}
	cv := vals[0]

	switch comp.kind {
	case .Universal, .Transform_List:
		return true

	case .Length:
		if _, ok := parse_length(cv, sf, nil, allow_unitless_zero = true); ok {
			return true
		}
		return _match_math_fn_for_kind(cv, .Length, sf)

	case .Number:
		return cv.kind == .Number || _match_math_fn_for_kind(cv, .Number, sf)

	case .Integer:
		return _cv_is_integer(cv) || _match_math_fn_for_kind(cv, .Integer, sf)

	case .Percentage:
		return cv.kind == .Percentage || _match_math_fn_for_kind(cv, .Percentage, sf)

	case .Length_Percentage:
		if _, ok := parse_length_percentage(cv, sf, nil, allow_unitless_zero = true); ok {
			return true
		}
		return _match_math_fn_for_kind(cv, .Length_Percentage, sf)

	case .Color:
		_, ok := parse_color_token(nil, cv, sf, nil)
		return ok

	case .Angle:
		if _, ok := parse_angle(cv, sf, nil, allow_unitless_zero = true); ok {
			return true
		}
		return _match_math_fn_for_kind(cv, .Angle, sf)

	case .Time:
		if _, ok := parse_time(cv, sf, nil); ok {
			return true
		}
		return _match_math_fn_for_kind(cv, .Time, sf)

	case .Resolution:
		_, ok := parse_resolution(cv, sf, nil)
		return ok

	case .Url:
		return _is_url_cv(cv)

	case .Image:
		if _is_url_cv(cv) {
			return true
		}
		if cv.kind == .Function && cv.payload.func != nil {
			return _lookup_sorted_name(IMAGE_FUNCTION_TABLE[:], cv.payload.func.name)
		}
		return false

	case .Transform_Function:
		return _is_transform_function(cv)

	case .String:
		return cv.kind == .String

	case .Custom_Ident:
		if cv.kind != .Ident && cv.kind != .Dashed_Ident {
			return false
		}
		ident := _cv_ident_text(cv, sf)
		if len(ident) == 0 {
			return false
		}
		return css_syntax.lookup_css_wide_keyword(ident) == .None && !css_syntax.ascii_ieq(ident, "default")

	case .Ident_Literal:
		if cv.kind != .Ident && cv.kind != .Dashed_Ident {
			return false
		}
		// CSS Properties & Values L1 §3: custom ident literals in syntax definitions are case-sensitive.
		return _cv_ident_text(cv, sf) == comp.literal
	}

	return false
}

@(private = "file", require_results)
_match_math_fn_for_kind :: proc(
	cv: css_ast.Component_Value,
	kind: Syntax_Component_Kind,
	sf: ^source.Source_File,
) -> bool {
	if !_is_math_fn_cv(cv) {
		return false
	}
	tmp: arena.Arena
	if arena.init(&tmp, arena.Arena_Options{mode = .Static_VM, reserve_size = 64 * 1024, commit_size = 16 * 1024}) != nil {
		return false
	}
	defer arena.destroy(&tmp)

	expr, ok := parse_math_expr(&tmp, cv, sf, nil)
	if !ok {
		return false
	}
	if sv, sv_ok := simplify_math_expr(expr); sv_ok {
		#partial switch kind {
		case .Length:
			return sv.kind == .Dimension && css_syntax.unit_category(sv.unit) == .Length
		case .Number, .Integer:
			return sv.kind == .Number
		case .Percentage:
			return sv.kind == .Percentage
		case .Length_Percentage:
			return sv.kind == .Percentage || (sv.kind == .Dimension && css_syntax.unit_category(sv.unit) == .Length)
		case .Angle:
			return sv.kind == .Dimension && css_syntax.unit_category(sv.unit) == .Angle
		case .Time:
			return sv.kind == .Dimension && css_syntax.unit_category(sv.unit) == .Time
		}
	}
	return true
}

@(private = "file", require_results)
_is_math_fn_cv :: #force_inline proc "contextless" (cv: css_ast.Component_Value) -> bool {
	if cv.kind != .Function || cv.payload.func == nil {
		return false
	}
	_, ok := lookup_math_func(cv.payload.func.name)
	return ok
}

@(private = "file", require_results)
_is_url_cv :: proc "contextless" (cv: css_ast.Component_Value) -> bool {
	if cv.kind == .Url {
		return true
	}
	if cv.kind == .Function && cv.payload.func != nil && css_syntax.ascii_ieq(cv.payload.func.name, "url") {
		args := cv.payload.func.args
		return len(args) >= 1 && args[0].kind == .String
	}
	return false
}

@(private = "file", require_results)
_is_transform_function :: proc "contextless" (cv: css_ast.Component_Value) -> bool {
	if cv.kind != .Function || cv.payload.func == nil {
		return false
	}
	return _lookup_sorted_name(TRANSFORM_FUNCTION_TABLE[:], cv.payload.func.name)
}
