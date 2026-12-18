#+vet explicit-allocators
package regex

import sp "mimir:span"

// ECMAScript RegExp flags with exact 1:1 bit layout matching `ast.RegExp_Flag`.
Flag :: enum u8 {
	Global       = 0, // g
	Ignore_Case  = 1, // i
	Multiline    = 2, // m
	Dot_All      = 3, // s
	Unicode      = 4, // u
	Sticky       = 5, // y
	Has_Indices  = 6, // d
	Unicode_Sets = 7, // v
}

Flags :: bit_set[Flag; u8]

#assert(size_of(Flags) == 1 && align_of(Flags) == 1)

// ES2025 inline pattern modifier flags (`(?ims-ims:...)`).
Modifier_Flag :: enum u8 {
	Ignore_Case = 0, // i
	Multiline   = 1, // m
	Dot_All     = 2, // s
}

Modifier_Flags :: bit_set[Modifier_Flag; u8]

#assert(size_of(Modifier_Flags) == 1 && align_of(Modifier_Flags) == 1)

// Sentinel value for an unbounded quantifier upper limit (`*`, `+`, `{n,}`).
QUANTIFIER_UNBOUNDED :: max(u64)

// Maximum finite quantifier count permitted by ECMA-262 (2^53 - 1).
MAX_QUANTIFIER :: u64(9_007_199_254_740_991)

// Boundary assertion kind (`^`, `$`, `\b`, `\B`, `\A`, `\z`, `\Z`).
Boundary_Kind :: enum u8 {
	Start                      = 0, // ^
	End                        = 1, // $
	Boundary                   = 2, // \b
	Negative_Boundary          = 3, // \B
	Start_Buffer               = 4, // \A (u/v mode)
	End_Buffer                 = 5, // \z (u/v mode)
	End_Buffer_Optional_Newline = 6, // \Z (u/v mode)
}

// Lookaround assertion kind (`(?=...)`, `(?!...)`, `(?<=...)`, `(?<!...)`).
Look_Around_Kind :: enum u8 {
	Lookahead          = 0,
	Negative_Lookahead = 1,
	Lookbehind         = 2,
	Negative_Lookbehind = 3,
}

// Source representation kind of a `Character` atom.
Character_Kind :: enum u8 {
	Control_Letter     = 0, // \cA
	Hexadecimal_Escape = 1, // \x41
	Identifier         = 2, // \.
	Null               = 3, // \0
	Octal1             = 4, // \1
	Octal2             = 5, // \00
	Octal3             = 6, // \000
	Single_Escape      = 7, // \n, \r, \t, \v, \f, \b, \-
	Symbol             = 8, // literal code point
	Unicode_Escape     = 9, // \uXXXX, \u{XXXXX}
}

// Built-in character class escape kind (`\d`, `\D`, `\s`, `\S`, `\w`, `\W`).
Class_Escape_Kind :: enum u8 {
	D          = 0,
	Negative_D = 1,
	S          = 2,
	Negative_S = 3,
	W          = 4,
	Negative_W = 5,
}

// Operation combining elements inside a `Character_Class`.
Class_Contents_Kind :: enum u8 {
	Union        = 0,
	Intersection = 1, // v mode only (&&)
	Subtraction  = 2, // v mode only (--)
}

// Root node of a parsed regular expression pattern.
Pattern :: struct {
	span: sp.Span,
	body: Disjunction,
}

// Sequence of `|`-separated alternatives.
Disjunction :: struct {
	span: sp.Span,
	body: []Alternative,
}

// Concatenated sequence of terms within a single alternative.
Alternative :: struct {
	span: sp.Span,
	body: []Term,
}

// Compact 16-byte tagged union of all pattern terms.
Term :: union {
	^Boundary_Assertion,
	^Look_Around_Assertion,
	^Quantifier,
	^Character,
	^Dot,
	^Character_Class_Escape,
	^Unicode_Property_Escape,
	^Character_Class,
	^Capturing_Group,
	^Ignore_Group,
	^Indexed_Reference,
	^Named_Reference,
}

#assert(size_of(Term) == 16 && align_of(Term) == 8)

// Compact 16-byte tagged union of all character class content items.
Class_Content :: union {
	^Character_Class_Range,
	^Character_Class_Escape,
	^Unicode_Property_Escape,
	^Character,
	^Character_Class,
	^Class_String_Disjunction,
}

#assert(size_of(Class_Content) == 16 && align_of(Class_Content) == 8)

// Simple zero-width boundary assertion (`^`, `$`, `\b`, `\B`, `\A`, `\z`, `\Z`).
Boundary_Assertion :: struct {
	span: sp.Span,
	kind: Boundary_Kind,
}

// Lookahead or lookbehind assertion.
Look_Around_Assertion :: struct {
	span: sp.Span,
	body: Disjunction,
	kind: Look_Around_Kind,
}

// Quantifier repeating `body` between `min` and `max` (`QUANTIFIER_UNBOUNDED` for unbounded).
Quantifier :: struct {
	span:   sp.Span,
	min:    u64,
	max:    u64,
	body:   Term,
	greedy: bool,
}

// Single code point or UTF-16 code unit character atom.
Character :: struct {
	span:  sp.Span,
	value: u32,
	kind:  Character_Kind,
}

// Wildcard `.` atom.
Dot :: struct {
	span: sp.Span,
}

// Built-in character class escape (`\d`, `\D`, `\s`, `\S`, `\w`, `\W`).
Character_Class_Escape :: struct {
	span: sp.Span,
	kind: Class_Escape_Kind,
}

// Unicode property escape (`\p{...}` or `\P{...}`).
Unicode_Property_Escape :: struct {
	span:      sp.Span,
	name:      string,
	value:     string,
	has_value: bool,
	negative:  bool,
	strings:   bool,
}

// Bracketed character class (`[a-z]`, `[^A-Z]`, `[a&&b]`, `[[a-z]--x]`).
Character_Class :: struct {
	span:     sp.Span,
	body:     []Class_Content,
	kind:     Class_Contents_Kind,
	negative: bool,
	strings:  bool,
}

// Inclusive character range `min-max` inside a character class.
Character_Class_Range :: struct {
	span: sp.Span,
	min:  Character,
	max:  Character,
}

// String disjunction `\q{a|bc|}` inside a `v`-mode character class.
Class_String_Disjunction :: struct {
	span:    sp.Span,
	body:    []Class_String,
	strings: bool,
}

// Single string alternative within a `Class_String_Disjunction`.
Class_String :: struct {
	span:    sp.Span,
	body:    []Character,
	strings: bool,
}

// Named (`(?<name>...)`) or unnamed (`(...)`) capturing group.
Capturing_Group :: struct {
	span:     sp.Span,
	name:     string,
	body:     Disjunction,
	has_name: bool,
}

// Inline modifier specification (`i`, `-s`, `im-s`) inside an `Ignore_Group`.
Modifiers :: struct {
	span:      sp.Span,
	enabling:  Modifier_Flags,
	disabling: Modifier_Flags,
}

// Non-capturing group (`(?:...)` or `(?ims-ims:...)`).
Ignore_Group :: struct {
	span:          sp.Span,
	body:          Disjunction,
	modifiers:     Modifiers,
	has_modifiers: bool,
}

// Indexed backreference (`\1`, `\2`, ...).
Indexed_Reference :: struct {
	span:  sp.Span,
	index: u32,
}

// Named backreference (`\k<name>`).
Named_Reference :: struct {
	span: sp.Span,
	name: string,
}

// Compile-time guarantees that every concrete AST node starts with `span: sp.Span` at offset 0.
#assert(offset_of(Pattern, span) == 0)
#assert(offset_of(Disjunction, span) == 0)
#assert(offset_of(Alternative, span) == 0)
#assert(offset_of(Boundary_Assertion, span) == 0)
#assert(offset_of(Look_Around_Assertion, span) == 0)
#assert(offset_of(Quantifier, span) == 0)
#assert(offset_of(Character, span) == 0)
#assert(offset_of(Dot, span) == 0)
#assert(offset_of(Character_Class_Escape, span) == 0)
#assert(offset_of(Unicode_Property_Escape, span) == 0)
#assert(offset_of(Character_Class, span) == 0)
#assert(offset_of(Character_Class_Range, span) == 0)
#assert(offset_of(Class_String_Disjunction, span) == 0)
#assert(offset_of(Class_String, span) == 0)
#assert(offset_of(Capturing_Group, span) == 0)
#assert(offset_of(Modifiers, span) == 0)
#assert(offset_of(Ignore_Group, span) == 0)
#assert(offset_of(Indexed_Reference, span) == 0)
#assert(offset_of(Named_Reference, span) == 0)

// Return the source span of a `Term`, or `sp.SPAN_NONE` if nil.
@(require_results)
term_span :: #force_inline proc "contextless" (t: Term) -> sp.Span {
	switch v in t {
	case ^Boundary_Assertion:
		return v.span if v != nil else sp.SPAN_NONE
	case ^Look_Around_Assertion:
		return v.span if v != nil else sp.SPAN_NONE
	case ^Quantifier:
		return v.span if v != nil else sp.SPAN_NONE
	case ^Character:
		return v.span if v != nil else sp.SPAN_NONE
	case ^Dot:
		return v.span if v != nil else sp.SPAN_NONE
	case ^Character_Class_Escape:
		return v.span if v != nil else sp.SPAN_NONE
	case ^Unicode_Property_Escape:
		return v.span if v != nil else sp.SPAN_NONE
	case ^Character_Class:
		return v.span if v != nil else sp.SPAN_NONE
	case ^Capturing_Group:
		return v.span if v != nil else sp.SPAN_NONE
	case ^Ignore_Group:
		return v.span if v != nil else sp.SPAN_NONE
	case ^Indexed_Reference:
		return v.span if v != nil else sp.SPAN_NONE
	case ^Named_Reference:
		return v.span if v != nil else sp.SPAN_NONE
	}
	return sp.SPAN_NONE
}

// Return the source span of a `Class_Content`, or `sp.SPAN_NONE` if nil.
@(require_results)
class_content_span :: #force_inline proc "contextless" (c: Class_Content) -> sp.Span {
	switch v in c {
	case ^Character_Class_Range:
		return v.span if v != nil else sp.SPAN_NONE
	case ^Character_Class_Escape:
		return v.span if v != nil else sp.SPAN_NONE
	case ^Unicode_Property_Escape:
		return v.span if v != nil else sp.SPAN_NONE
	case ^Character:
		return v.span if v != nil else sp.SPAN_NONE
	case ^Character_Class:
		return v.span if v != nil else sp.SPAN_NONE
	case ^Class_String_Disjunction:
		return v.span if v != nil else sp.SPAN_NONE
	}
	return sp.SPAN_NONE
}
