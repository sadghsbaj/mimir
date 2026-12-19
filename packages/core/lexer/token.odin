#+vet explicit-allocators
package lexer

import "mimir:span"

// Per-token metadata flags packed into 2 bytes on Token.
// Bits 0..=7 match Pending_Flag 1-to-1; bits 8+ are token-specific (e.g. JSX text metadata).
Token_Flag :: enum u8 {
	On_New_Line        = 0,
	Escaped            = 1,
	Has_Separator      = 2,
	Follows_Comment    = 3,
	Has_Non_Ascii      = 4,
	Has_Lone_Surrogate = 5,
	Has_Legacy_Octal   = 6,
	Has_Exponent       = 7,
	Jsx_Trivia_Ws      = 8,
}

Token_Flags :: bit_set[Token_Flag; u16]
#assert(size_of(Token_Flags) == 2 && align_of(Token_Flags) == 2)

// 16-byte 8-byte-aligned token record with host-file half-open byte span [start, end).
// 8-byte alignment ensures single 64-bit load/store of [start, end) without x86 STLF stalls.
Token :: struct #align(8) {
	start: u32,
	end:   u32,
	flags: Token_Flags,
	kind:  Token_Kind,
}

#assert(size_of(Token) == 16 && align_of(Token) == 8)

// Token kind enum with contiguous ranges verified by compile-time assertions.
Token_Kind :: enum u8 {
	Eof = 0,
	Undetermined,
	Skip,
	Hashbang,
	Private_Ident,
	Ident,

	// --- Contiguous 87 keywords immediately after Ident ---

	// Reserved keywords (38): Await..=Null
	Await,
	Break,
	Case,
	Catch,
	Class,
	Const,
	Continue,
	Debugger,
	Default,
	Delete,
	Do,
	Else,
	Enum,
	Export,
	Extends,
	Finally,
	For,
	Function,
	If,
	Import,
	In,
	Instanceof,
	New,
	Return,
	Super,
	Switch,
	This,
	Throw,
	Try,
	Typeof,
	Var,
	Void,
	While,
	With,
	Yield,
	True,
	False,
	Null,

	// Strict-mode reserved keywords (8): Let..=Static
	// Future-reserved subset (7): Implements..=Static
	Let,
	Implements,
	Interface,
	Package,
	Private,
	Protected,
	Public,
	Static,

	// JS contextual keywords (10): Accessor..=Target
	Accessor,
	Async,
	Defer,
	From,
	Get,
	Meta,
	Of,
	Set,
	Source,
	Target,

	// TS contextual keywords (31): Abstract..=Using
	Abstract,
	Any,
	As,
	Assert,
	Asserts,
	Bigint,
	Boolean,
	Constructor,
	Declare,
	Global,
	Infer,
	Intrinsic,
	Is,
	Keyof,
	Module,
	Namespace,
	Never,
	Number,
	Object,
	Out,
	Override,
	Readonly,
	Require,
	Satisfies,
	String,
	Symbol,
	Type,
	Undefined,
	Unique,
	Unknown,
	Using,

	// --- Punctuators ---
	L_Paren,
	R_Paren,
	L_Brack,
	R_Brack,
	L_Curly,
	R_Curly,
	Dot,
	Dot3,
	Semicolon,
	Comma,
	Colon,
	At,
	Tilde,
	Bang,
	Question,
	Question2,
	Question_Dot,
	Arrow,
	Eq,
	Eq2,
	Eq3,
	Neq,
	Neq2,
	L_Angle,
	Lt_Eq,
	R_Angle,
	Gt_Eq,
	Shift_Left,
	Shift_Right,
	Shift_Right3,
	Plus,
	Plus2,
	Minus,
	Minus2,
	Star,
	Star2,
	Slash,
	Percent,
	Amp,
	Amp2,
	Pipe,
	Pipe2,
	Caret,
	Plus_Eq,
	Minus_Eq,
	Star_Eq,
	Star2_Eq,
	Slash_Eq,
	Percent_Eq,
	Shift_Left_Eq,
	Shift_Right_Eq,
	Shift_Right3_Eq,
	Amp_Eq,
	Amp2_Eq,
	Pipe_Eq,
	Pipe2_Eq,
	Caret_Eq,
	Question2_Eq,

	// --- Numbers (contiguous 11): Decimal..=Hex_BigInt ---
	Decimal,
	Float,
	Binary,
	Octal,
	Hex,
	Pos_Exp,
	Neg_Exp,
	Decimal_BigInt,
	Binary_BigInt,
	Octal_BigInt,
	Hex_BigInt,

	// --- Strings / RegExp / Templates ---
	Str,
	RegExp,
	No_Sub_Template,
	Template_Head,
	Template_Middle,
	Template_Tail,

	// --- Future dialect extensions ---
	JSX_Text,
	Host_Stop,
}

#assert(size_of(Token_Kind) == 1)
#assert(int(Token_Kind.Await) == int(Token_Kind.Ident) + 1)
#assert(int(Token_Kind.Null) - int(Token_Kind.Await) + 1 == 38)
#assert(int(Token_Kind.Static) - int(Token_Kind.Let) + 1 == 8)
#assert(int(Token_Kind.Static) - int(Token_Kind.Implements) + 1 == 7)
#assert(int(Token_Kind.Target) - int(Token_Kind.Accessor) + 1 == 10)
#assert(int(Token_Kind.Using) - int(Token_Kind.Abstract) + 1 == 31)
#assert(int(Token_Kind.Using) - int(Token_Kind.Accessor) + 1 == 41)
#assert(int(Token_Kind.Using) - int(Token_Kind.Await) + 1 == 87)
#assert(int(Token_Kind.Hex_BigInt) - int(Token_Kind.Decimal) + 1 == 11)
#assert(int(Token_Kind.Hex_BigInt) - int(Token_Kind.Decimal_BigInt) + 1 == 4)
#assert(int(Token_Kind.Question2_Eq) - int(Token_Kind.Plus_Eq) + 1 == 15)

// RegExp literal flags bitset (ECMAScript d, g, i, m, s, u, v, y).
RegExp_Flag :: enum u8 {
	G = 0,
	I = 1,
	M = 2,
	S = 3,
	U = 4,
	Y = 5,
	D = 6,
	V = 7,
}

RegExp_Flags :: bit_set[RegExp_Flag; u8]
#assert(size_of(RegExp_Flags) == 1 && align_of(RegExp_Flags) == 1)

// Host-format expression/script stop delimiters for embedded dialects (Svelte, Vue, JSX).
Host_Stop :: enum u8 {
	R_Curly        = 0,
	Script_Close   = 1,
	Mustache_Close = 2,
}

Host_Stop_Set :: bit_set[Host_Stop; u8]
#assert(size_of(Host_Stop_Set) == 1 && align_of(Host_Stop_Set) == 1)

// Internal pending token and trivia state accumulated between tokens.
// Bits 0..=7 match Token_Flag 1-to-1 for zero-mask low-byte transfer in pending_to_token_flags.
Pending_Flag :: enum u8 {
	On_New_Line             = 0,
	Escaped                 = 1,
	Has_Separator           = 2,
	Follows_Comment         = 3,
	Has_Non_Ascii           = 4,
	Has_Lone_Surrogate      = 5,
	Has_Legacy_Octal        = 6,
	Has_Exponent            = 7,
	Saw_Newline             = 8,
	Saw_Newline_For_Comment = 9,
	Has_Pending_Comments    = 10,
}

Pending_Flags :: bit_set[Pending_Flag; u16]
#assert(size_of(Pending_Flags) == 2 && align_of(Pending_Flags) == 2)
#assert(u8(Pending_Flag.On_New_Line) == u8(Token_Flag.On_New_Line))
#assert(u8(Pending_Flag.Escaped) == u8(Token_Flag.Escaped))
#assert(u8(Pending_Flag.Has_Separator) == u8(Token_Flag.Has_Separator))
#assert(u8(Pending_Flag.Follows_Comment) == u8(Token_Flag.Follows_Comment))
#assert(u8(Pending_Flag.Has_Non_Ascii) == u8(Token_Flag.Has_Non_Ascii))
#assert(u8(Pending_Flag.Has_Lone_Surrogate) == u8(Token_Flag.Has_Lone_Surrogate))
#assert(u8(Pending_Flag.Has_Legacy_Octal) == u8(Token_Flag.Has_Legacy_Octal))
#assert(u8(Pending_Flag.Has_Exponent) == u8(Token_Flag.Has_Exponent))

PENDING_START_OF_FILE :: Pending_Flags{.On_New_Line, .Saw_Newline, .Saw_Newline_For_Comment}
PENDING_AFTER_LINE_BREAK :: Pending_Flags{.On_New_Line, .Saw_Newline, .Saw_Newline_For_Comment}

// Extract all 8 shared token flag bits (low byte) from Pending_Flags.
@(private, require_results)
pending_to_token_flags :: #force_inline proc "contextless" (p: Pending_Flags) -> Token_Flags {
	raw := transmute(u16)p
	return transmute(Token_Flags)(raw & 0x00FF)
}

// --- Token_Kind range predicates ---

// Return true iff k is Ident or any keyword (ECMAScript IdentifierName).
@(require_results)
kind_is_identifier_name :: #force_inline proc "contextless" (k: Token_Kind) -> bool {
	return k >= .Ident && k <= .Using
}

// Return true iff k is any of the 87 reserved, strict-reserved, or contextual keywords.
@(require_results)
kind_is_any_keyword :: #force_inline proc "contextless" (k: Token_Kind) -> bool {
	return k >= .Await && k <= .Using
}

// Return true iff k is one of the 38 ECMAScript ReservedWord keywords (including true/false/null).
@(require_results)
kind_is_reserved_keyword :: #force_inline proc "contextless" (k: Token_Kind) -> bool {
	return k >= .Await && k <= .Null
}

// Return true iff k is one of the 8 strict-mode reserved keywords (let + 7 future-reserved).
@(require_results)
kind_is_strict_reserved_keyword :: #force_inline proc "contextless" (k: Token_Kind) -> bool {
	return k >= .Let && k <= .Static
}

// Return true iff k is one of the 7 future-reserved keywords (implements..static).
@(require_results)
kind_is_future_reserved_keyword :: #force_inline proc "contextless" (k: Token_Kind) -> bool {
	return k >= .Implements && k <= .Static
}

// Return true iff k is one of the 41 JS/TS contextual keywords (accessor..using).
@(require_results)
kind_is_contextual_keyword :: #force_inline proc "contextless" (k: Token_Kind) -> bool {
	return k >= .Accessor && k <= .Using
}

// Return true iff k is an Identifier (IdentifierName excluding ReservedWord).
@(require_results)
kind_is_identifier :: #force_inline proc "contextless" (k: Token_Kind) -> bool {
	return k == .Ident || (k >= .Let && k <= .Using)
}

// Return true iff k is any numeric literal token (including BigInt).
@(require_results)
kind_is_number :: #force_inline proc "contextless" (k: Token_Kind) -> bool {
	return k >= .Decimal && k <= .Hex_BigInt
}

// Return true iff k is a BigInt literal token.
@(require_results)
kind_is_bigint :: #force_inline proc "contextless" (k: Token_Kind) -> bool {
	return k >= .Decimal_BigInt && k <= .Hex_BigInt
}

// Return true iff k is a literal token (null, boolean, numeric, string, or regexp).
@(require_results)
kind_is_literal :: #force_inline proc "contextless" (k: Token_Kind) -> bool {
	return (k >= .True && k <= .Null) || (k >= .Decimal && k <= .RegExp)
}

// Return true iff k is a binary operator token (including in/instanceof).
@(require_results)
kind_is_binary_op :: #force_inline proc "contextless" (k: Token_Kind) -> bool {
	#partial switch k {
	case .Eq2,
	     .Eq3,
	     .Neq,
	     .Neq2,
	     .L_Angle,
	     .Lt_Eq,
	     .R_Angle,
	     .Gt_Eq,
	     .Shift_Left,
	     .Shift_Right,
	     .Shift_Right3,
	     .Plus,
	     .Minus,
	     .Star,
	     .Star2,
	     .Slash,
	     .Percent,
	     .Amp,
	     .Pipe,
	     .Caret,
	     .In,
	     .Instanceof:
		return true
	}
	return false
}

// Return true iff k is a logical operator token (&&, ||, ??).
@(require_results)
kind_is_logical_op :: #force_inline proc "contextless" (k: Token_Kind) -> bool {
	return k == .Amp2 || k == .Pipe2 || k == .Question2
}

// Return true iff k is an assignment operator token (= or compound assignment).
@(require_results)
kind_is_assignment_op :: #force_inline proc "contextless" (k: Token_Kind) -> bool {
	return k == .Eq || (k >= .Plus_Eq && k <= .Question2_Eq)
}

// --- Token field helpers ---

// Return the host-file half-open Span [tok.start, tok.end).
@(require_results)
token_span :: #force_inline proc "contextless" (tok: Token) -> span.Span {
	return span.from_bounds(tok.start, tok.end)
}

// Return true iff tok is preceded by a line terminator (or is at start of file).
@(require_results)
token_is_on_new_line :: #force_inline proc "contextless" (tok: Token) -> bool {
	return .On_New_Line in tok.flags
}

// Return true iff tok contains escape sequences (or CR normalization for templates).
@(require_results)
token_is_escaped :: #force_inline proc "contextless" (tok: Token) -> bool {
	return .Escaped in tok.flags
}

// Return true iff a numeric token contains `_` numeric separators.
@(require_results)
token_has_separator :: #force_inline proc "contextless" (tok: Token) -> bool {
	return .Has_Separator in tok.flags
}

// Return true iff tok is preceded by at least one comment since the previous token.
@(require_results)
token_follows_comment :: #force_inline proc "contextless" (tok: Token) -> bool {
	return .Follows_Comment in tok.flags
}

// Return true iff a string or template token contains a lone UTF-16 surrogate escape.
@(require_results)
token_has_lone_surrogate :: #force_inline proc "contextless" (tok: Token) -> bool {
	return .Has_Lone_Surrogate in tok.flags
}

// Return true iff a string token contains a legacy octal or non-octal decimal escape (\1..\7, \00..\09, \8, \9).
@(require_results)
token_has_legacy_octal :: #force_inline proc "contextless" (tok: Token) -> bool {
	return .Has_Legacy_Octal in tok.flags
}

// Return true iff a numeric token contains an exponent part ('e' or 'E').
@(require_results)
token_has_exponent :: #force_inline proc "contextless" (tok: Token) -> bool {
	return .Has_Exponent in tok.flags
}

// Return true iff a JSX_Text token consists solely of ECMAScript trivia whitespace with >= 1 line terminator.
@(require_results)
token_jsx_is_trivia_ws :: #force_inline proc "contextless" (tok: Token) -> bool {
	return .Jsx_Trivia_Ws in tok.flags
}
