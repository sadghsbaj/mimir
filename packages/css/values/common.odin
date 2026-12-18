#+vet explicit-allocators
package css_values

import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import css_ast "mimir_css:ast"
import css_lexer "mimir_css:lexer"
import css_syntax "mimir_css:syntax"

// Maximum recursion depth for nested CSS value/query expressions.
@(private)
MAX_VALUE_DEPTH :: u32(128)

// Maximum recursion depth for AST condition lowering & static evaluation (`@supports` / `@container`).
@(private)
MAX_EVAL_DEPTH :: u32(512)

// Push a CSS value diagnostic into bag if bag != nil.
@(private)
_emit_diag :: proc(
	bag: ^diag.Diag_Bag,
	sf: ^source.Source_File,
	code: diag.Diag_Code,
	span: sp.Span,
	tag: string,
	expected := "",
	found := "",
	hint := "",
) {
	if bag == nil {
		return
	}
	src_id := sf.id if sf != nil else sp.SOURCE_ID_NONE
	diag.bag_push(bag, diag.Diagnostic{
		span      = span,
		source_id = src_id,
		code      = code,
		severity  = .Error,
		tag       = tag,
		expected  = expected,
		found     = found,
		hint      = hint,
	})
}

// Compute the enclosing span across a slice of Component_Value items (SPAN_NONE if empty).
@(private, require_results)
_values_span :: #force_inline proc "contextless" (vals: []css_ast.Component_Value) -> sp.Span {
	if len(vals) == 0 {
		return sp.SPAN_NONE
	}
	return sp.merge(vals[0].span, vals[len(vals) - 1].span)
}

// Return raw source text slice for cv, or "" if sf is nil or span is out of bounds.
@(private, require_results)
_cv_raw_text :: #force_inline proc "contextless" (
	cv: css_ast.Component_Value,
	sf: ^source.Source_File,
) -> string {
	if sf == nil {
		return ""
	}
	text, ok := source.slice(sf, cv.span)
	if !ok {
		return ""
	}
	return text
}

// Return decoded/raw identifier text for .Ident or .Dashed_Ident (zero-copy when unescaped).
@(private, require_results)
_cv_ident_text :: proc "contextless" (
	cv: css_ast.Component_Value,
	sf: ^source.Source_File,
) -> string {
	if cv.kind != .Ident && cv.kind != .Dashed_Ident {
		return ""
	}
	if .Escaped in cv.flags && cv.payload.decoded != nil {
		return cv.payload.decoded.text
	}
	return _cv_raw_text(cv, sf)
}

// Return hash body text without leading '#' for .Hash.
@(private, require_results)
_cv_hash_text :: proc "contextless" (
	cv: css_ast.Component_Value,
	sf: ^source.Source_File,
) -> string {
	if cv.kind != .Hash {
		return ""
	}
	if .Escaped in cv.flags && cv.payload.decoded != nil {
		return cv.payload.decoded.text
	}
	raw := _cv_raw_text(cv, sf)
	if len(raw) > 0 && raw[0] == '#' {
		return raw[1:]
	}
	return raw
}

// Return unquoted string text for .String.
@(private, require_results)
_cv_string_text :: proc "contextless" (
	cv: css_ast.Component_Value,
	sf: ^source.Source_File,
) -> string {
	if cv.kind != .String {
		return ""
	}
	if .Escaped in cv.flags && cv.payload.decoded != nil {
		return cv.payload.decoded.text
	}
	return css_lexer.strip_css_string_quotes(_cv_raw_text(cv, sf))
}

// Return at-keyword name without leading '@' for .At_Keyword.
@(private, require_results)
_cv_at_keyword_text :: proc "contextless" (
	cv: css_ast.Component_Value,
	sf: ^source.Source_File,
) -> string {
	if cv.kind != .At_Keyword {
		return ""
	}
	if .Escaped in cv.flags && cv.payload.decoded != nil {
		return cv.payload.decoded.text
	}
	raw := _cv_raw_text(cv, sf)
	if len(raw) > 0 && raw[0] == '@' {
		return raw[1:]
	}
	return raw
}

// Return true iff cv is a single-character .Delim matching ch and its pre-glued Token_Kind (or generic .Delim / 0).
@(private, require_results)
_cv_is_delim :: #force_inline proc "contextless" (
	cv: css_ast.Component_Value,
	ch: u8,
	expected_tok: css_syntax.Token_Kind,
) -> bool {
	if cv.kind != .Delim || cv.delim != ch {
		return false
	}
	if cv.aux == 0 {
		return true
	}
	tk := css_syntax.Token_Kind(cv.aux)
	return tk == expected_tok || tk == .Delim
}

@(private, require_results)
_cv_is_comma :: #force_inline proc "contextless" (cv: css_ast.Component_Value) -> bool {
	return _cv_is_delim(cv, ',', .Comma)
}

@(private, require_results)
_cv_is_slash :: #force_inline proc "contextless" (cv: css_ast.Component_Value) -> bool {
	return _cv_is_delim(cv, '/', .Slash)
}

@(private, require_results)
_cv_is_colon :: #force_inline proc "contextless" (cv: css_ast.Component_Value) -> bool {
	return _cv_is_delim(cv, ':', .Colon)
}

@(private, require_results)
_cv_is_plus :: #force_inline proc "contextless" (cv: css_ast.Component_Value) -> bool {
	return _cv_is_delim(cv, '+', .Plus)
}

@(private, require_results)
_cv_is_minus :: #force_inline proc "contextless" (cv: css_ast.Component_Value) -> bool {
	return _cv_is_delim(cv, '-', .Minus)
}

@(private, require_results)
_cv_is_star :: #force_inline proc "contextless" (cv: css_ast.Component_Value) -> bool {
	return _cv_is_delim(cv, '*', .Star)
}

@(private, require_results)
_cv_is_integer :: #force_inline proc "contextless" (cv: css_ast.Component_Value) -> bool {
	return cv.kind == .Number && !(.Number_Is_Float in cv.flags)
}

@(private, require_results)
_cv_is_var_function :: #force_inline proc "contextless" (cv: css_ast.Component_Value) -> bool {
	return cv.kind == .Function &&
		cv.payload.func != nil &&
		css_syntax.ascii_ieq(cv.payload.func.name, "var")
}

// Return true iff vals recursively contains any `var(...)` function call.
@(private, require_results)
_contains_var_function :: proc "contextless" (
	vals: []css_ast.Component_Value,
	depth: u32 = 0,
) -> bool {
	if depth >= MAX_VALUE_DEPTH {
		return false
	}
	for cv in vals {
		#partial switch cv.kind {
		case .Function:
			fn := cv.payload.func
			if fn != nil {
				if css_syntax.ascii_ieq(fn.name, "var") {
					return true
				}
				if _contains_var_function(fn.args, depth + 1) {
					return true
				}
			}
		case .Simple_Block:
			blk := cv.payload.block
			if blk != nil && _contains_var_function(blk.values, depth + 1) {
				return true
			}
		case .If_Function:
			if_fn := cv.payload.if_fn
			if if_fn != nil {
				for br in if_fn.branches {
					if _contains_var_function(br.test_values, depth + 1) ||
						_contains_var_function(br.result_values, depth + 1) {
						return true
					}
				}
			}
		case .Attr_Function:
			attr_fn := cv.payload.attr_fn
			if attr_fn != nil && _contains_var_function(attr_fn.fallback, depth + 1) {
				return true
			}
		}
	}
	return false
}

// Return true iff byte b is CSS Syntax L3 ASCII whitespace (space, tab, LF, CR, FF).
@(private, require_results)
_is_css_ws :: #force_inline proc "contextless" (b: u8) -> bool {
	return b == ' ' || b == '\t' || b == '\n' || b == '\r' || b == '\f'
}

// Trim leading and trailing CSS ASCII whitespace without allocating.
@(private, require_results)
_trim_css_ws :: proc "contextless" (s: string) -> string {
	lo := 0
	hi := len(s)
	for lo < hi && _is_css_ws(s[lo]) {
		lo += 1
	}
	for hi > lo && _is_css_ws(s[hi - 1]) {
		hi -= 1
	}
	return s[lo:hi]
}

// Compare input (folded to ASCII lowercase) against a pre-lowercased table key: -1, 0, or 1.
@(private, require_results)
_ascii_icmp_lower_key :: proc "contextless" (input, lower_key: string) -> int {
	n := min(len(input), len(lower_key))
	for i in 0 ..< n {
		a := css_syntax.ascii_to_lower(input[i])
		b := lower_key[i]
		if a != b {
			return -1 if a < b else 1
		}
	}
	if len(input) != len(lower_key) {
		return -1 if len(input) < len(lower_key) else 1
	}
	return 0
}
