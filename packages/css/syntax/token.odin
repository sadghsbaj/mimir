#+vet explicit-allocators
package css_syntax

import "mimir:span"

// Per-token metadata flags packed into 1 byte on Token.
Token_Flag :: enum u8 {
	Preceding_Whitespace = 0,
	Preceding_Newline    = 1,
	Escaped              = 2,
	Hash_Id_Type         = 3,
	Number_Is_Float      = 4,
	Number_Has_Sign      = 5,
	Follows_Comment      = 6,
	Has_Non_Ascii        = 7,
}

Token_Flags :: bit_set[Token_Flag; u8]
#assert(size_of(Token_Flags) == 1 && align_of(Token_Flags) == 1)

// CSS Syntax Level 3 tokens, pre-glued selector/range/value punctuators, An+B microsyntax, and host stops.
Token_Kind :: enum u8 {
	Eof = 0,
	Whitespace,
	Invalid,

	// --- Identifiers & CSS lexical tokens ---
	Ident,
	Dashed_Ident,
	At_Keyword,
	Hash,
	Function,
	Str,
	Bad_Str,
	Url,
	Bad_Url,
	Unicode_Range,

	// --- Numeric tokens (contiguous: Number..=Dimension) ---
	Number,
	Percentage,
	Dimension,

	// --- Generic delimiter fallback (ASCII byte stored in Token.aux) ---
	Delim,

	// --- Structural & grouping punctuators ---
	L_Paren,
	R_Paren,
	L_Brack,
	R_Brack,
	L_Curly,
	R_Curly,
	Colon,
	Colon2,
	Semicolon,
	Comma,

	// --- HTML comment delimiters (CSS Syntax L3) ---
	Cdo,
	Cdc,

	// --- Selector, value, and combinator punctuators ---
	Dot,
	Star,
	Plus,
	Minus,
	Slash,
	Percent,
	Bang,
	Amp,
	Tilde,
	Pipe,
	Pipe2,
	Caret,
	Dollar,
	Question,
	At,

	// --- Attribute matcher operators (contiguous: Eq..=Star_Eq) ---
	Eq,
	Tilde_Eq,
	Pipe_Eq,
	Caret_Eq,
	Dollar_Eq,
	Star_Eq,

	// --- Range / comparison operators (contiguous: L_Angle..=Gt_Eq, plus Eq) ---
	L_Angle,
	Lt_Eq,
	R_Angle,
	Gt_Eq,

	// --- An+B microsyntax tokens ---
	Nth_N,
	Nth_Keyword,

	// --- Embedded host boundary sentinel (e.g., </style>, template interpolation) ---
	Host_Stop,
}

#assert(size_of(Token_Kind) == 1)
#assert(int(Token_Kind.Dimension) - int(Token_Kind.Number) + 1 == 3)
#assert(int(Token_Kind.Star_Eq) - int(Token_Kind.Eq) + 1 == 6)
#assert(int(Token_Kind.Gt_Eq) - int(Token_Kind.L_Angle) + 1 == 4)

// Compact 12-byte CSS token record with host-file half-open byte span [start, end).
// `aux` carries kind-specific payload (e.g., delim byte for .Delim, unit byte offset for .Dimension).
Token :: struct {
	start: u32,
	end:   u32,
	kind:  Token_Kind,
	flags: Token_Flags,
	aux:   u16,
}

#assert(size_of(Token) == 12 && align_of(Token) == 4)

@(rodata)
TOKEN_KIND_NAMES := [Token_Kind]string{
	.Eof           = "eof",
	.Whitespace    = "whitespace",
	.Invalid       = "invalid",
	.Ident         = "ident",
	.Dashed_Ident  = "dashed-ident",
	.At_Keyword    = "at-keyword",
	.Hash          = "hash",
	.Function      = "function",
	.Str           = "string",
	.Bad_Str       = "bad-string",
	.Url           = "url",
	.Bad_Url       = "bad-url",
	.Unicode_Range = "unicode-range",
	.Number        = "number",
	.Percentage    = "percentage",
	.Dimension     = "dimension",
	.Delim         = "delim",
	.L_Paren       = "(",
	.R_Paren       = ")",
	.L_Brack       = "[",
	.R_Brack       = "]",
	.L_Curly       = "{",
	.R_Curly       = "}",
	.Colon         = ":",
	.Colon2        = "::",
	.Semicolon     = ";",
	.Comma         = ",",
	.Cdo           = "<!--",
	.Cdc           = "-->",
	.Dot           = ".",
	.Star          = "*",
	.Plus          = "+",
	.Minus         = "-",
	.Slash         = "/",
	.Percent       = "%",
	.Bang          = "!",
	.Amp           = "&",
	.Tilde         = "~",
	.Pipe          = "|",
	.Pipe2         = "||",
	.Caret         = "^",
	.Dollar        = "$",
	.Question      = "?",
	.At            = "@",
	.Eq            = "=",
	.Tilde_Eq      = "~=",
	.Pipe_Eq       = "|=",
	.Caret_Eq      = "^=",
	.Dollar_Eq     = "$=",
	.Star_Eq       = "*=",
	.L_Angle       = "<",
	.Lt_Eq         = "<=",
	.R_Angle       = ">",
	.Gt_Eq         = ">=",
	.Nth_N         = "nth-n",
	.Nth_Keyword   = "nth-keyword",
	.Host_Stop     = "host-stop",
}

// --- Token helpers ---

// Return the host-file half-open Span [tok.start, tok.end).
@(require_results)
token_span :: #force_inline proc "contextless" (tok: Token) -> span.Span {
	return span.from_bounds(tok.start, tok.end)
}

// Return byte length of tok (0 if tok.end < tok.start).
@(require_results)
token_len :: #force_inline proc "contextless" (tok: Token) -> u32 {
	if tok.end <= tok.start {
		return 0
	}
	return tok.end - tok.start
}

// Return true iff tok is a .Delim token whose ASCII byte equals ch.
@(require_results)
token_is_delim :: #force_inline proc "contextless" (tok: Token, ch: u8) -> bool {
	return tok.kind == .Delim && tok.aux == u16(ch)
}

// Return the canonical compact display name for k.
@(require_results)
token_kind_name :: #force_inline proc "contextless" (k: Token_Kind) -> string {
	return TOKEN_KIND_NAMES[k]
}

// Return true iff k is an identifier token (.Ident or .Dashed_Ident).
@(require_results)
kind_is_ident :: #force_inline proc "contextless" (k: Token_Kind) -> bool {
	return k == .Ident || k == .Dashed_Ident
}

// Return true iff k is a numeric token (.Number, .Percentage, or .Dimension).
@(require_results)
kind_is_numeric :: #force_inline proc "contextless" (k: Token_Kind) -> bool {
	return k >= .Number && k <= .Dimension
}

// Return true iff k is a CSS attribute selector matcher (=, ~=, |=, ^=, $=, *=).
@(require_results)
kind_is_attr_matcher :: #force_inline proc "contextless" (k: Token_Kind) -> bool {
	return k >= .Eq && k <= .Star_Eq
}

// Return true iff k is a range/comparison operator (=, <, <=, >, >=).
@(require_results)
kind_is_comparison_op :: #force_inline proc "contextless" (k: Token_Kind) -> bool {
	return k == .Eq || (k >= .L_Angle && k <= .Gt_Eq)
}

// Return true iff tok was preceded by whitespace since the previous token.
@(require_results)
token_has_preceding_whitespace :: #force_inline proc "contextless" (tok: Token) -> bool {
	return .Preceding_Whitespace in tok.flags
}

// Return true iff tok was preceded by a line break since the previous token.
@(require_results)
token_has_preceding_newline :: #force_inline proc "contextless" (tok: Token) -> bool {
	return .Preceding_Newline in tok.flags
}

// Return true iff tok contains CSS backslash escape sequences.
@(require_results)
token_is_escaped :: #force_inline proc "contextless" (tok: Token) -> bool {
	return .Escaped in tok.flags
}

// Return true iff a .Hash token has the CSS Syntax L3 "id" type flag.
@(require_results)
token_is_hash_id :: #force_inline proc "contextless" (tok: Token) -> bool {
	return .Hash_Id_Type in tok.flags
}

// Return true iff a numeric token has fractional or exponent syntax (type = "number" vs "integer").
@(require_results)
token_is_float :: #force_inline proc "contextless" (tok: Token) -> bool {
	return .Number_Is_Float in tok.flags
}

// Return true iff a numeric token began with an explicit '+' or '-' sign.
@(require_results)
token_has_sign :: #force_inline proc "contextless" (tok: Token) -> bool {
	return .Number_Has_Sign in tok.flags
}

// Return true iff tok was preceded by at least one comment since the previous token.
@(require_results)
token_follows_comment :: #force_inline proc "contextless" (tok: Token) -> bool {
	return .Follows_Comment in tok.flags
}

// Return true iff tok contains non-ASCII UTF-8 bytes.
@(require_results)
token_has_non_ascii :: #force_inline proc "contextless" (tok: Token) -> bool {
	return .Has_Non_Ascii in tok.flags
}
