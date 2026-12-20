#+vet explicit-allocators
package fmt_ir

import "mimir:arena"
import "mimir:diag"

// Formatter diagnostics strictly occupy F6000..=F6999 (prefix 'F').
FMT_DIAG_CODE_MIN :: diag.Diag_Code(6000)
FMT_DIAG_CODE_MAX :: diag.Diag_Code(6999)

DIAG_F_PARSE_ERROR         :: diag.Diag_Code(6001)
DIAG_F_UNSUPPORTED_DIALECT :: diag.Diag_Code(6002)
DIAG_F_COMMENT_LOSS        :: diag.Diag_Code(6003)
DIAG_F_DEPTH_LIMIT         :: diag.Diag_Code(6004)
DIAG_F_OOM                 :: diag.Diag_Code(6005)
DIAG_F_NOT_FORMATTED       :: diag.Diag_Code(6006)

#assert(u16(FMT_DIAG_CODE_MIN) / 1000 == 6 && u16(FMT_DIAG_CODE_MAX) / 1000 == 6)
#assert(DIAG_F_PARSE_ERROR >= FMT_DIAG_CODE_MIN && DIAG_F_PARSE_ERROR <= FMT_DIAG_CODE_MAX)
#assert(DIAG_F_UNSUPPORTED_DIALECT >= FMT_DIAG_CODE_MIN && DIAG_F_UNSUPPORTED_DIALECT <= FMT_DIAG_CODE_MAX)
#assert(DIAG_F_COMMENT_LOSS >= FMT_DIAG_CODE_MIN && DIAG_F_COMMENT_LOSS <= FMT_DIAG_CODE_MAX)
#assert(DIAG_F_DEPTH_LIMIT >= FMT_DIAG_CODE_MIN && DIAG_F_DEPTH_LIMIT <= FMT_DIAG_CODE_MAX)
#assert(DIAG_F_OOM >= FMT_DIAG_CODE_MIN && DIAG_F_OOM <= FMT_DIAG_CODE_MAX)
#assert(DIAG_F_NOT_FORMATTED >= FMT_DIAG_CODE_MIN && DIAG_F_NOT_FORMATTED <= FMT_DIAG_CODE_MAX)

DEFAULT_LINE_WIDTH   :: u16(100)
MIN_LINE_WIDTH       :: u16(40)
MAX_LINE_WIDTH       :: u16(200)
DEFAULT_INDENT_WIDTH :: u8(2)
MIN_INDENT_WIDTH     :: u8(1)
MAX_INDENT_WIDTH     :: u8(8)

Indent_Style :: enum u8 {
	Space = 0,
	Tab   = 1,
}

Quote_Style :: enum u8 {
	Double = 0,
	Single = 1,
}

Semicolon_Style :: enum u8 {
	Always    = 0,
	As_Needed = 1,
}

Trailing_Comma_Style :: enum u8 {
	All  = 0,
	None = 1,
}

Html_Whitespace_Mode :: enum u8 {
	Css    = 0,
	Strict = 1,
	Ignore = 2,
}

Format_Options :: struct {
	line_width:      u16,
	indent_width:    u8,
	indent_style:    Indent_Style,
	quotes:          Quote_Style,
	semicolons:      Semicolon_Style,
	trailing_commas: Trailing_Comma_Style,
	html_whitespace: Html_Whitespace_Mode,
}

#assert(size_of(Format_Options) == 8 && align_of(Format_Options) == 2)

DEFAULT_FORMAT_OPTIONS :: Format_Options{
	line_width      = DEFAULT_LINE_WIDTH,
	indent_width    = DEFAULT_INDENT_WIDTH,
	indent_style    = .Space,
	quotes          = .Double,
	semicolons      = .Always,
	trailing_commas = .All,
	html_whitespace = .Css,
}

@(require_results)
default_format_options :: proc "contextless" () -> Format_Options {
	return DEFAULT_FORMAT_OPTIONS
}

// Normalizes user/config options: line_width 0 -> 100 else clamp 40..=200; indent_width 0 -> 2 else clamp 1..=8.
@(require_results)
normalize_format_options :: proc "contextless" (opts: Format_Options) -> Format_Options {
	out := opts
	if out.line_width == 0 {
		out.line_width = DEFAULT_LINE_WIDTH
	} else {
		out.line_width = clamp(out.line_width, MIN_LINE_WIDTH, MAX_LINE_WIDTH)
	}
	if out.indent_width == 0 {
		out.indent_width = DEFAULT_INDENT_WIDTH
	} else {
		out.indent_width = clamp(out.indent_width, MIN_INDENT_WIDTH, MAX_INDENT_WIDTH)
	}
	return out
}

// Language identifier for embedded formatter delegation without circular imports.
Embedded_Lang :: enum u8 {
	JS = 0,
	TS,
	JSX,
	TSX,
	CSS,
	HTML,
	JSON,
	JSONC,
	TOML,
	YAML,
	XML,
	MD,
	Svelte,
	Astro,
}

Embedded_Format_Proc :: #type proc(
	user_data: rawptr,
	lang: Embedded_Lang,
	src: string,
	opts: Format_Options,
	a: ^arena.Arena,
) -> (
	formatted: string,
	ok: bool,
)

Embedded_Hook :: struct {
	proc_:     Embedded_Format_Proc,
	user_data: rawptr,
}

Format_Result :: struct {
	output:               string,
	comments_in:          u32,
	comments_out:         u32,
	changed:              bool,
	ok:                   bool,
	skipped_syntax_error: bool,
}
