#+vet explicit-allocators
package lexer

import "base:intrinsics"
import "base:runtime"
import "core:mem"
import "core:simd"
import "mimir:diag"
import "mimir:source"
import "mimir:span"
import "mimir:str"

// Lexer configuration; zero value {} is standard fast parser mode (trivia on, tokens not stored).
Lexer_Options :: struct {
	collect_tokens: bool,
	skip_trivia:    bool,
	host_stops:     Host_Stop_Set,
}

// Monotonic entry for a decoded escaped string or identifier token, ordered by host start offset.
Escaped_String_Entry :: struct {
	start: u32,
	value: str.JS_String,
}

// Monotonic entry for a decoded escaped template token, ordered by host start offset.
Escaped_Template_Entry :: struct {
	start: u32,
	value: Template_Cooked,
}

@(private = "file")
ESCAPED_SLAB_DEFAULT_SIZE :: 8 * 1024

@(private = "file")
ESCAPED_SLAB_MAX_IN_SLAB :: 4 * 1024

// POD checkpoint saved and restored across speculative parser lookahead.
Lexer_Checkpoint :: struct {
	pos:                        u32,
	diag_len:                   int,
	deferred_module_errors_len: int,
	tokens_len:                 int,
	escaped_strings_len:        u32,
	escaped_templates_len:      u32,
	host_brace_depth:           u32,
	pending:                    Pending_Flags,
	trivia:                     Trivia_Checkpoint,
}

// Packed 1-byte fast-path mode bitset stored in Cache Line 0 of Lexer.
Lexer_Fast_Flag :: enum u8 {
	Collect_Tokens  = 0,
	Has_Host_Stops  = 1,
	Skip_Trivia     = 2,
	Has_Annotations = 3,
	Has_Base_Offset = 4,
}

Lexer_Fast_Flags :: bit_set[Lexer_Fast_Flag; u8]
#assert(size_of(Lexer_Fast_Flags) == 1 && align_of(Lexer_Fast_Flags) == 1)

@(private = "file", require_results)
_compute_fast_flags :: #force_inline proc "contextless" (
	opts: Lexer_Options,
	base_offset: u32,
) -> Lexer_Fast_Flags {
	ff: Lexer_Fast_Flags
	if opts.collect_tokens {
		ff += {.Collect_Tokens}
	}
	if opts.host_stops != {} {
		ff += {.Has_Host_Stops}
	}
	if opts.skip_trivia {
		ff += {.Skip_Trivia}
	}
	if base_offset != 0 {
		ff += {.Has_Base_Offset}
	}
	return ff
}

@(private)
_clear_annotations :: #force_inline proc "contextless" (l: ^Lexer) {
	if intrinsics.unlikely(.Has_Annotations in l.fast_flags) {
		l.trivia.annotation_comments.ends = {}
		l.fast_flags -= {.Has_Annotations}
	}
}

@(private)
_sync_annotation_fast_flag :: #force_inline proc "contextless" (l: ^Lexer) {
	if intrinsics.unlikely(l.trivia.annotation_comments.ends != {}) {
		l.fast_flags += {.Has_Annotations}
	} else {
		l.fast_flags -= {.Has_Annotations}
	}
}

// High-performance ECMAScript / TypeScript lexer with Cache-Line-0 hot state, inlined fast paths,
// 256-entry fallback dispatch, SIMD scans, 512-slot PHF keyword matching, checkpoint/rewind,
// re-lexing, and embedded host support.
Lexer :: struct {
	// --- Cache Line 0 (bytes 0..63): ALL hot per-token fields ---
	bytes:                  []u8,
	pos:                    u32,
	base_offset:            u32,
	token_start:            u32,
	host_brace_depth:       u32,
	pending:                Pending_Flags,
	opts:                   Lexer_Options,
	fast_flags:             Lexer_Fast_Flags,
	_hot_pad:               [2]u8,
	// `trivia` starts at byte 40: `previous_token` (40..51), `token_comments_start` (52..55),
	// `annotation_comments.ends` (56..63, 8-byte aligned) all fit inside Cache Line 0!
	trivia:                 Trivia_Builder,

	// --- Cold fields (errors, comments, escapes, token collection, regex metadata) ---
	sf:                     ^source.Source_File,
	bag:                    ^diag.Diag_Bag,
	allocator:              mem.Allocator,
	tokens:                 [dynamic]Token,
	deferred_module_errors: [dynamic]diag.Diagnostic,
	escaped_strings:        [dynamic]Escaped_String_Entry,
	escaped_templates:      [dynamic]Escaped_Template_Entry,
	escaped_slabs:          [dynamic][]u8,
	slab_cur:               []u8,
	slab_pos:               int,
	str_builder:            str.JS_String_Builder,
	str_builder_init:       bool,
	last_regex_flags:       RegExp_Flags,
	last_regex_pattern_end: u32,
}

#assert(offset_of(Lexer, bytes) == 0)
#assert(offset_of(Lexer, trivia) == 40)
#assert(offset_of(Trivia_Builder, previous_token) == 0)
#assert(offset_of(Trivia_Builder, annotation_comments) == 16)
#assert(offset_of(Annotation_Comments, ends) == 0)
#assert(offset_of(Lexer, trivia) + offset_of(Trivia_Builder, annotation_comments) + size_of([2]u32) == 64)

// Initialize l over sf with diagnostic sink bag and options opts on allocator.
// Performs zero allocations when opts.collect_tokens == false (backing maps/arrays grow lazily).
@(require_results)
init :: proc(
	l: ^Lexer,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag,
	opts: Lexer_Options = {},
	allocator: mem.Allocator = context.allocator,
) -> mem.Allocator_Error {
	if l == nil {
		return .None
	}

	base_offset := sf.desc.base_offset if sf != nil else 0
	l^ = Lexer{
		sf          = sf,
		bag         = bag,
		allocator   = allocator,
		opts        = opts,
		fast_flags  = _compute_fast_flags(opts, base_offset),
		bytes       = transmute([]u8)sf.text if sf != nil else nil,
		base_offset = base_offset,
		pending     = PENDING_START_OF_FILE,
	}

	l.trivia.previous_token = Token{kind = .Undetermined}
	l.trivia.skip_trivia = opts.skip_trivia
	l.trivia.comments.allocator = allocator
	l.trivia.irregular_whitespaces.allocator = allocator
	l.tokens.allocator = allocator
	l.deferred_module_errors.allocator = allocator
	l.escaped_strings.allocator = allocator
	l.escaped_templates.allocator = allocator
	l.escaped_slabs.allocator = allocator

	if opts.collect_tokens {
		init_cap := min(len(l.bytes) / 8 + 32, 32768)
		if err := non_zero_reserve(&l.tokens, init_cap); err != .None {
			return err
		}
	}

	return .None
}

// Fast lightweight reset of an already-initialized arena-backed Lexer for a new sub-source slice
// (used by parser.Embedded_Session to avoid re-zeroing the 488-byte Lexer struct per expression).
reset_for_sub_source :: proc "contextless" (
	l: ^Lexer,
	sf: ^source.Source_File,
	host_stops: Host_Stop_Set,
) {
	l.sf = sf
	l.opts.host_stops = host_stops
	base_offset := sf.desc.base_offset if sf != nil else 0
	l.fast_flags = _compute_fast_flags(l.opts, base_offset)
	l.bytes = transmute([]u8)sf.text if sf != nil else nil
	l.base_offset = base_offset
	l.pos = 0
	l.token_start = 0
	l.host_brace_depth = 0
	l.pending = PENDING_START_OF_FILE
	l.trivia.token_comments_start = 0
	l.trivia.processed = 0
	l.trivia.previous_token = Token{kind = .Undetermined}
	l.trivia.annotation_comments = {}
	if intrinsics.unlikely(len(l.trivia.comments) > 0) {
		clear(&l.trivia.comments)
	}
	if intrinsics.unlikely(len(l.trivia.irregular_whitespaces) > 0) {
		clear(&l.trivia.irregular_whitespaces)
	}
	if intrinsics.unlikely(len(l.tokens) > 0) {
		clear(&l.tokens)
	}
	if intrinsics.unlikely(len(l.deferred_module_errors) > 0) {
		clear(&l.deferred_module_errors)
	}
	if intrinsics.unlikely(len(l.escaped_strings) > 0) {
		clear(&l.escaped_strings)
	}
	if intrinsics.unlikely(len(l.escaped_templates) > 0) {
		clear(&l.escaped_templates)
	}
	l.last_regex_flags = {}
	l.last_regex_pattern_end = 0
}

// Release all dynamic buffers, slabs, and decoded strings owned by l and zero it.
destroy :: proc(l: ^Lexer) {
	if l == nil {
		return
	}
	trivia_destroy(&l.trivia)
	delete(l.tokens)
	delete(l.deferred_module_errors)
	delete(l.escaped_strings)
	delete(l.escaped_templates)
	if l.allocator.procedure != nil {
		for slab in l.escaped_slabs {
			delete(slab, l.allocator)
		}
	}
	delete(l.escaped_slabs)
	if l.str_builder_init {
		str.js_builder_destroy(&l.str_builder)
	}
	l^ = {}
}

// --- Core token stream API ---

// Lex the first token in the source, recognizing a `#!` hashbang only at byte 0.
@(require_results)
first_token :: proc "contextless" (l: ^Lexer) -> Token {
	if l.pos == 0 && len(l.bytes) >= 2 && l.bytes[0] == '#' && l.bytes[1] == '!' {
		l.token_start = 0
		kind := _read_hashbang(l)
		return _finish_next_inner(l, kind, .Discard)
	}
	return first_token_without_hashbang(l)
}

// Lex the first token without treating `#!` at byte 0 as a hashbang comment.
@(require_results)
first_token_without_hashbang :: proc "contextless" (l: ^Lexer) -> Token {
	kind := _read_next_token_loop(l)
	return _finish_next_inner(l, kind, .Push)
}

// Ultra-compact inlined single-byte punctuator fast path for parser cursor advance.
// Handles `( ) ; , : [ ] { } ~ @ >` (optionally preceded by 1 space) with zero function call
// whenever `l.fast_flags == {}` (no collect_tokens, host_stops, skip_trivia, annotations, or base_offset).
@(require_results)
next_token_inline :: #force_inline proc "contextless" (l: ^Lexer) -> Token #no_bounds_check {
	if intrinsics.likely(l.fast_flags == {}) {
		pos := l.pos
		bytes := l.bytes
		n := u32(len(bytes))
		if intrinsics.likely(pos < n) {
			raw := raw_data(bytes)
			b := raw[pos]
			if b == ' ' {
				pos += 1
				if intrinsics.unlikely(pos >= n) {
					return next_token(l)
				}
				b = raw[pos]
			}
			if single := SINGLE_BYTE_TOKENS[b]; single != .Eof {
				end := pos + 1
				l.pos = end
				tok := Token{
					start = pos,
					end   = end,
					kind  = single,
				}
				l.trivia.previous_token = tok
				return tok
			}
		}
	}
	return next_token(l)
}

// Store a 12-byte Token using a single 64-bit write for [start, end) + a single 32-bit write for
// (flags, kind, pad). Prevents 4B+4B -> 8B Store-to-Load Forwarding stalls (~18 cycles/token on x86_64)
// when callers immediately read `tok := p.cur_tok` or `token_span(p.cur_tok)` as a 64-bit value.
store_token_span :: #force_inline proc "contextless" (dst: ^Token, start, end: u32) {
	when ODIN_ENDIAN == .Little {
		intrinsics.unaligned_store((^u64)(dst), u64(start) | (u64(end) << 32))
	} else {
		dst.start = start
		dst.end = end
	}
}

store_token_meta :: #force_inline proc "contextless" (
	dst: ^Token,
	kind: Token_Kind,
	flags: Token_Flags = {},
) {
	when ODIN_ENDIAN == .Little {
		intrinsics.unaligned_store((^u32)(uintptr(dst) + 8), u32(transmute(u16)flags) | (u32(kind) << 16))
	} else {
		dst.flags = flags
		dst.kind = kind
	}
}

store_token_parts :: #force_inline proc "contextless" (
	dst: ^Token,
	start, end: u32,
	kind: Token_Kind,
	flags: Token_Flags = {},
) {
	store_token_span(dst, start, end)
	store_token_meta(dst, kind, flags)
}

store_token :: #force_inline proc "contextless" (dst: ^Token, tok: Token) {
	store_token_parts(dst, tok.start, tok.end, tok.kind, tok.flags)
}

// Full ASCII IdentifierPartChar (`[a-zA-Z0-9_$]`) 16-byte SIMD mask.
// Uses signed `i8x16` range comparisons (`pcmpgtb` on SSE2, `cmgt` on NEON) + exact `_`/`$` checks
// so identifiers containing digits, `_`, or `$` never mispredict into a scalar fallback loop.
@(private = "file", require_results)
_simd_non_ident_mask :: #force_inline proc "contextless" (v: simd.u8x16) -> u64 {
	// Letters: `(v | 0x20) in 'a'..'z'` <=> `i8((v | 0x20) + 31) < -102`.
	letters := simd.lanes_gt(
		simd.i8x16(-102),
		transmute(simd.i8x16)((v | simd.u8x16(0x20)) + simd.u8x16(31)),
	)
	// Digits: `v in '0'..'9'` <=> `i8(v + 80) < -118`.
	digits := simd.lanes_gt(
		simd.i8x16(-118),
		transmute(simd.i8x16)(v + simd.u8x16(80)),
	)
	extra := simd.lanes_eq(v, simd.u8x16('_')) | simd.lanes_eq(v, simd.u8x16('$'))
	is_id := letters | digits | extra
	when ODIN_ARCH == .arm64 && ODIN_ENDIAN == .Little {
		// ARM64 NEON nibble mask via `shrn v.8b, v.8h, #4` (3 ops vs 9 for extract_msbs).
		return ~transmute(u64)(#simd[8]u8)(simd.shr(transmute(simd.u16x8)is_id, simd.u16x8(4)))
	} else {
		return u64(~transmute(u16)simd.extract_msbs(is_id))
	}
}

@(private = "file", require_results)
_simd_non_ws_nl_mask :: #force_inline proc "contextless" (v: simd.u8x16) -> u64 {
	is_ws :=
		simd.lanes_eq(v, simd.u8x16(' ')) |
		simd.lanes_eq(v, simd.u8x16('\t')) |
		simd.lanes_eq(v, simd.u8x16('\r')) |
		simd.lanes_eq(v, simd.u8x16('\n'))
	when ODIN_ARCH == .arm64 && ODIN_ENDIAN == .Little {
		return ~transmute(u64)(#simd[8]u8)(simd.shr(transmute(simd.u16x8)is_ws, simd.u16x8(4)))
	} else {
		return u64(~transmute(u16)simd.extract_msbs(is_ws))
	}
}

@(private = "file", require_results)
_simd_first_lane :: #force_inline proc "contextless" (m: u64) -> u32 {
	when ODIN_ARCH == .arm64 && ODIN_ENDIAN == .Little {
		return u32(intrinsics.count_trailing_zeros(m) >> 2)
	} else {
		return u32(intrinsics.count_trailing_zeros(m))
	}
}

// Shared `#force_no_inline` 16-byte SIMD loop for long ASCII identifiers (`>= 6` chars on amd64,
// `>= 17` chars on arm64). Single `u32` return avoids multi-return ABI spills in hot callers.
@(private = "file", require_results)
_scan_ident_end_simd_long :: #force_no_inline proc "contextless" (
	raw: [^]u8,
	start: u32,
	n: u32,
) -> u32 #no_bounds_check {
	pos := start
	for pos + 16 <= n {
		m := _simd_non_ident_mask(intrinsics.unaligned_load((^simd.u8x16)(raw[pos:])))
		if m != 0 {
			return pos + _simd_first_lane(m)
		}
		pos += 16
	}
	for pos < n && ASCII_ID_CONTINUE_LUT[raw[pos]] {
		pos += 1
	}
	return pos
}

// Shared `#force_no_inline` tail loop for rare `>= 16`-byte post-newline indentation runs.
@(private = "file", cold, require_results)
_scan_nl_ws_simd_long :: #force_no_inline proc "contextless" (
	raw: [^]u8,
	start: u32,
	n: u32,
) -> u32 #no_bounds_check {
	pos := start
	for pos + 16 <= n {
		m := _simd_non_ws_nl_mask(intrinsics.unaligned_load((^simd.u8x16)(raw[pos:])))
		if m != 0 {
			return pos + _simd_first_lane(m)
		}
		pos += 16
	}
	for pos < n && WS_NL_LUT[raw[pos]] {
		pos += 1
	}
	return pos
}

// Unified 256-byte fast-path dispatch table for `advance_token_into` and `_next_token_nl_into`:
// values >= FAST_SINGLE_MIN directly encode the single-byte `Token_Kind`; values < FAST_SINGLE_MIN
// encode fast class tags. Lowercase letters `h`, `j`, `q`, `x`, `z` (which can never start any JS/TS
// keyword) route directly to `FAST_IDENT`, bypassing `match_keyword` completely.
@(private = "file")
FAST_SLOW :: u8(0)
@(private = "file")
FAST_KW_LOWER :: u8(1)
@(private = "file")
FAST_IDENT :: u8(2)
@(private = "file")
FAST_NL :: u8(3)
@(private = "file")
FAST_DOT :: u8(4)
@(private = "file")
FAST_EQ :: u8(5)
@(private = "file")
FAST_LT :: u8(6)
@(private = "file")
FAST_SLASH :: u8(7)
@(private = "file")
FAST_SINGLE_MIN :: u8(8)

#assert(u8(Token_Kind.L_Paren) >= FAST_SINGLE_MIN)
#assert(u8(Token_Kind.R_Paren) >= FAST_SINGLE_MIN)
#assert(u8(Token_Kind.Semicolon) >= FAST_SINGLE_MIN)
#assert(u8(Token_Kind.Comma) >= FAST_SINGLE_MIN)
#assert(u8(Token_Kind.Colon) >= FAST_SINGLE_MIN)
#assert(u8(Token_Kind.L_Brack) >= FAST_SINGLE_MIN)
#assert(u8(Token_Kind.R_Brack) >= FAST_SINGLE_MIN)
#assert(u8(Token_Kind.L_Curly) >= FAST_SINGLE_MIN)
#assert(u8(Token_Kind.R_Curly) >= FAST_SINGLE_MIN)
#assert(u8(Token_Kind.Tilde) >= FAST_SINGLE_MIN)
#assert(u8(Token_Kind.At) >= FAST_SINGLE_MIN)
#assert(u8(Token_Kind.R_Angle) >= FAST_SINGLE_MIN)

@(private = "file", rodata, align = 64)
FAST_DISPATCH_LUT := [256]u8{
	'\n'        = FAST_NL,
	'\r'        = FAST_NL,
	'$'         = FAST_IDENT,
	'('         = u8(Token_Kind.L_Paren),
	')'         = u8(Token_Kind.R_Paren),
	','         = u8(Token_Kind.Comma),
	'.'         = FAST_DOT,
	'/'         = FAST_SLASH,
	':'         = u8(Token_Kind.Colon),
	';'         = u8(Token_Kind.Semicolon),
	'<'         = FAST_LT,
	'='         = FAST_EQ,
	'>'         = u8(Token_Kind.R_Angle),
	'@'         = u8(Token_Kind.At),
	'A' ..= 'Z' = FAST_IDENT,
	'['         = u8(Token_Kind.L_Brack),
	']'         = u8(Token_Kind.R_Brack),
	'_'         = FAST_IDENT,
	'a' ..= 'g' = FAST_KW_LOWER,
	'h'         = FAST_IDENT,
	'i'         = FAST_KW_LOWER,
	'j'         = FAST_IDENT,
	'k' ..= 'p' = FAST_KW_LOWER,
	'q'         = FAST_IDENT,
	'r' ..= 'w' = FAST_KW_LOWER,
	'x'         = FAST_IDENT,
	'y'         = FAST_KW_LOWER,
	'z'         = FAST_IDENT,
	'{'         = u8(Token_Kind.L_Curly),
	'}'         = u8(Token_Kind.R_Curly),
	'~'         = u8(Token_Kind.Tilde),
}

// Packed 16-byte parser cursor (current Token + previous token end) passed as a single pointer
// to `advance_*_into` procedures so hot parser call sites avoid a 3rd register argument.
Token_Cursor :: struct {
	tok:      Token,
	prev_end: u32,
}
#assert(size_of(Token_Cursor) == 16 && offset_of(Token_Cursor, tok) == 0 && offset_of(Token_Cursor, prev_end) == 12)

@(private = "file", cold)
_advance_token_flagged_into :: #force_no_inline proc "contextless" (l: ^Lexer, out_cur: ^Token_Cursor) {
	l.trivia.previous_token = out_cur.tok
	store_token(&out_cur.tok, _next_token_flagged(l))
}

@(private = "file", cold)
_advance_token_eof_edge_into :: #force_no_inline proc "contextless" (l: ^Lexer, pos_in: u32, n: u32, out_cur: ^Token_Cursor) #no_bounds_check {
	l.trivia.previous_token = out_cur.tok
	pos := pos_in
	if pos >= n {
		l.token_start = n
		store_token_parts(&l.trivia.previous_token, n, n, .Eof)
		store_token_parts(&out_cur.tok, n, n, .Eof)
		return
	}
	raw := raw_data(l.bytes)
	b := raw[pos]
	if b == ' ' {
		pos += 1
		if pos >= n {
			l.pos = n
			l.token_start = n
			store_token_parts(&l.trivia.previous_token, n, n, .Eof)
			store_token_parts(&out_cur.tok, n, n, .Eof)
			return
		}
		b = raw[pos]
	}
	if single := SINGLE_BYTE_TOKENS[b]; single != .Eof {
		end := pos + 1
		l.pos = end
		store_token_parts(&l.trivia.previous_token, pos, end, single)
		store_token_parts(&out_cur.tok, pos, end, single)
		return
	}
	l.pos = pos
	store_token(&out_cur.tok, TOKEN_HANDLERS[b](l, pos))
}

@(private = "file")
_advance_token_handler_into :: #force_no_inline proc "contextless" (l: ^Lexer, pos: u32, b: u8, out_cur: ^Token_Cursor) #no_bounds_check {
	l.trivia.previous_token = out_cur.tok
	l.pos = pos
	store_token(&out_cur.tok, TOKEN_HANDLERS[b](l, pos))
}

@(private = "file", cold)
_advance_kwd_slow_into :: #force_no_inline proc "contextless" (l: ^Lexer, pos: u32, out_cur: ^Token_Cursor) {
	l.trivia.previous_token = out_cur.tok
	store_token(&out_cur.tok, _th_kwd_slow(l, pos))
}

@(private = "file", cold)
_advance_idt_slow_into :: #force_no_inline proc "contextless" (l: ^Lexer, pos: u32, out_cur: ^Token_Cursor) {
	l.trivia.previous_token = out_cur.tok
	store_token(&out_cur.tok, _th_idt_slow(l, pos))
}

@(private = "file", cold)
_advance_lin_slow_into :: #force_no_inline proc "contextless" (l: ^Lexer, next_pos: u32, out_cur: ^Token_Cursor) {
	l.trivia.previous_token = out_cur.tok
	store_token(&out_cur.tok, _th_lin_slow(l, next_pos))
}

// Tail-called SIMD finish for long non-keyword identifiers (`>= 6` chars on amd64, `>= 17` on arm64)
// so `advance_ident_name_token_into`, `_next_token_upper_into`, and `_advance_ident_name_nl_into`
// stay zero-push leaf procs (5 args fit in ABI registers for true sibcall tail-jumps on amd64).
@(private = "file")
_finish_ident_long_into :: #force_no_inline proc "contextless" (
	l: ^Lexer,
	tok_start: u32,
	scan_pos: u32,
	out_cur: ^Token_Cursor,
	flags: Token_Flags,
) #no_bounds_check {
	bytes := l.bytes
	raw := raw_data(bytes)
	n := u32(len(bytes))
	end := _scan_ident_end_simd_long(raw, scan_pos, n)
	if intrinsics.unlikely(end < n && (raw[end] >= 0x80 || raw[end] == '\\')) {
		if flags != {} {
			_advance_lin_slow_into(l, tok_start, out_cur)
		} else {
			_advance_idt_slow_into(l, tok_start, out_cur)
		}
		return
	}
	l.pos = end
	store_token_parts(&out_cur.tok, tok_start, end, .Ident, flags)
}

// Cold tail-called finish for lowercase identifiers within 16 bytes of EOF (`scan + 16 > n`).
// Long lowercase identifiers (`>= 17` chars, `m == 0`) can never be keywords (max keyword len = 11)
// and route directly to `_finish_ident_long_into`.
@(private = "file", cold)
_finish_lower_eof_into :: #force_no_inline proc "contextless" (
	l: ^Lexer,
	tok_start: u32,
	scan_pos: u32,
	out_cur: ^Token_Cursor,
	flags: Token_Flags,
) #no_bounds_check {
	bytes := l.bytes
	raw := raw_data(bytes)
	n := u32(len(bytes))
	end := _scan_ident_end_simd_long(raw, scan_pos, n)
	if intrinsics.unlikely(end < n && (raw[end] >= 0x80 || raw[end] == '\\')) {
		if flags != {} {
			_advance_lin_slow_into(l, tok_start, out_cur)
		} else {
			_advance_kwd_slow_into(l, tok_start, out_cur)
		}
		return
	}
	l.pos = end
	ident_len := end - tok_start
	if ident_len < 2 || ident_len > 11 {
		store_token_parts(&out_cur.tok, tok_start, end, .Ident, flags)
		return
	}
	store_token_span(&out_cur.tok, tok_start, end)
	store_token_meta(&out_cur.tok, match_keyword_ptr(raw[tok_start:], ident_len), flags)
}

// Void-return zero-push in-place parser advance: records `out_cur.prev_end = out_cur.tok.end`
// and writes the next token directly into `out_cur.tok` using 64-bit+32-bit stores.
// On the `l.fast_flags == {}` fast path, `l.trivia.previous_token` is lazily synced only when
// entering slow/comment/re-lex/checkpoint paths (saving 2 stores per fast-path token).
advance_token_into :: #force_no_inline proc "contextless" (l: ^Lexer, out_cur: ^Token_Cursor) #no_bounds_check {
	out_cur.prev_end = out_cur.tok.end
	if intrinsics.unlikely(l.fast_flags != {}) {
		_advance_token_flagged_into(l, out_cur)
		return
	}

	pos := l.pos
	bytes := l.bytes
	n := u32(len(bytes))
	if intrinsics.unlikely(pos + 3 > n) {
		_advance_token_eof_edge_into(l, pos, n, out_cur)
		return
	}

	raw := raw_data(bytes)
	b := raw[pos]
	if b == ' ' {
		pos += 1
		b = raw[pos]
	}

	tag := FAST_DISPATCH_LUT[b]
	if tag >= FAST_SINGLE_MIN {
		end := pos + 1
		l.pos = end
		store_token_parts(&out_cur.tok, pos, end, Token_Kind(tag))
		return
	}

	if intrinsics.likely(tag == FAST_KW_LOWER) {
		_next_token_lower_into(l, raw, pos, n, out_cur)
		return
	}

	if tag == FAST_NL {
		_next_token_nl_into(l, raw, pos, n, out_cur)
		return
	}
	if tag == FAST_IDENT {
		_next_token_upper_into(l, raw, pos, n, out_cur)
		return
	}
	if tag == FAST_DOT {
		end := pos + 1
		nb := raw[end]
		if intrinsics.likely(nb != '.' && (nb < '0' || nb > '9')) {
			l.pos = end
			store_token_parts(&out_cur.tok, pos, end, .Dot)
			return
		}
	} else if tag == FAST_EQ {
		end := pos + 1
		nb := raw[end]
		if intrinsics.likely(nb != '=' && nb != '>') {
			l.pos = end
			store_token_parts(&out_cur.tok, pos, end, .Eq)
			return
		}
	} else if tag == FAST_LT {
		end := pos + 1
		nb := raw[end]
		if intrinsics.likely(nb != '=' && nb != '<' && nb != '!') {
			l.pos = end
			store_token_parts(&out_cur.tok, pos, end, .L_Angle)
			return
		}
	}

	_advance_token_handler_into(l, pos, b, out_cur)
}

@(private = "file")
_next_token_lower_into :: #force_no_inline proc "contextless" (l: ^Lexer, raw: [^]u8, pos: u32, n: u32, out_cur: ^Token_Cursor) #no_bounds_check {
	scan := pos + 1
	if intrinsics.unlikely(scan + 16 > n) {
		_finish_lower_eof_into(l, pos, scan, out_cur, {})
		return
	}
	m := _simd_non_ident_mask(intrinsics.unaligned_load((^simd.u8x16)(raw[scan:])))
	if intrinsics.unlikely(m == 0) {
		_finish_ident_long_into(l, pos, scan + 16, out_cur, {})
		return
	}
	lane := _simd_first_lane(m)
	end := scan + lane
	stop := raw[end]
	if intrinsics.unlikely(stop >= 0x80 || stop == '\\') {
		_advance_kwd_slow_into(l, pos, out_cur)
		return
	}
	l.pos = end
	ident_len := lane + 1
	store_token_span(&out_cur.tok, pos, end)
	if ident_len < 2 || ident_len > 11 {
		store_token_meta(&out_cur.tok, .Ident)
		return
	}
	store_token_meta(&out_cur.tok, match_keyword_ptr_padded16(raw[pos:], ident_len))
}

@(private = "file")
_next_token_upper_into :: #force_no_inline proc "contextless" (l: ^Lexer, raw: [^]u8, pos: u32, n: u32, out_cur: ^Token_Cursor) #no_bounds_check {
	scan := pos + 1
	if intrinsics.unlikely(scan + 16 > n) {
		_finish_ident_long_into(l, pos, scan, out_cur, {})
		return
	}
	m := _simd_non_ident_mask(intrinsics.unaligned_load((^simd.u8x16)(raw[scan:])))
	if intrinsics.unlikely(m == 0) {
		_finish_ident_long_into(l, pos, scan + 16, out_cur, {})
		return
	}
	end := scan + _simd_first_lane(m)
	stop := raw[end]
	if intrinsics.unlikely(stop >= 0x80 || stop == '\\') {
		_advance_idt_slow_into(l, pos, out_cur)
		return
	}
	l.pos = end
	store_token_parts(&out_cur.tok, pos, end, .Ident)
}

@(private = "file", cold)
_next_token_nl_long_ws_into :: #force_no_inline proc "contextless" (
	l: ^Lexer,
	raw: [^]u8,
	ws_pos: u32,
	n: u32,
	out_cur: ^Token_Cursor,
) #no_bounds_check {
	next_pos := _scan_nl_ws_simd_long(raw, ws_pos, n)
	if intrinsics.unlikely(next_pos >= n) {
		l.pos = n
		store_token_parts(&out_cur.tok, n, n, .Eof, {.On_New_Line})
		return
	}
	nb := raw[next_pos]
	tag := FAST_DISPATCH_LUT[nb]
	if tag >= FAST_SINGLE_MIN {
		end := next_pos + 1
		l.pos = end
		store_token_parts(&out_cur.tok, next_pos, end, Token_Kind(tag), {.On_New_Line})
		return
	}
	if tag == FAST_KW_LOWER {
		_finish_lower_eof_into(l, next_pos, next_pos + 1, out_cur, {.On_New_Line})
		return
	}
	if tag == FAST_IDENT {
		_finish_ident_long_into(l, next_pos, next_pos + 1, out_cur, {.On_New_Line})
		return
	}
	_advance_lin_slow_into(l, next_pos, out_cur)
}

@(private = "file")
_next_token_nl_into :: #force_no_inline proc "contextless" (l: ^Lexer, raw: [^]u8, pos: u32, n: u32, out_cur: ^Token_Cursor) #no_bounds_check {
	ws_start := pos + 1
	if intrinsics.unlikely(ws_start + 16 > n) {
		_next_token_nl_long_ws_into(l, raw, ws_start, n, out_cur)
		return
	}
	ws_m := _simd_non_ws_nl_mask(intrinsics.unaligned_load((^simd.u8x16)(raw[ws_start:])))
	if intrinsics.unlikely(ws_m == 0) {
		_next_token_nl_long_ws_into(l, raw, ws_start + 16, n, out_cur)
		return
	}
	next_pos := ws_start + _simd_first_lane(ws_m)
	nb := raw[next_pos]
	tag := FAST_DISPATCH_LUT[nb]
	if tag >= FAST_SINGLE_MIN {
		end := next_pos + 1
		l.pos = end
		store_token_parts(&out_cur.tok, next_pos, end, Token_Kind(tag), {.On_New_Line})
		return
	}
	if tag == FAST_KW_LOWER || tag == FAST_IDENT {
		scan := next_pos + 1
		if intrinsics.unlikely(scan + 16 > n) {
			if tag == FAST_KW_LOWER {
				_finish_lower_eof_into(l, next_pos, scan, out_cur, {.On_New_Line})
			} else {
				_finish_ident_long_into(l, next_pos, scan, out_cur, {.On_New_Line})
			}
			return
		}
		m := _simd_non_ident_mask(intrinsics.unaligned_load((^simd.u8x16)(raw[scan:])))
		if intrinsics.unlikely(m == 0) {
			_finish_ident_long_into(l, next_pos, scan + 16, out_cur, {.On_New_Line})
			return
		}
		lane := _simd_first_lane(m)
		end := scan + lane
		stop := raw[end]
		if intrinsics.unlikely(stop >= 0x80 || stop == '\\') {
			_advance_lin_slow_into(l, next_pos, out_cur)
			return
		}
		l.pos = end
		store_token_span(&out_cur.tok, next_pos, end)
		if tag == FAST_KW_LOWER {
			ident_len := lane + 1
			if ident_len >= 2 && ident_len <= 11 {
				store_token_meta(&out_cur.tok, match_keyword_ptr_padded16(raw[next_pos:], ident_len), {.On_New_Line})
				return
			}
		}
		store_token_meta(&out_cur.tok, .Ident, {.On_New_Line})
		return
	}
	if tag == FAST_LT {
		end := next_pos + 1
		if intrinsics.likely(end >= n || (raw[end] != '=' && raw[end] != '<' && raw[end] != '!')) {
			l.pos = end
			store_token_parts(&out_cur.tok, next_pos, end, .L_Angle, {.On_New_Line})
			return
		}
	} else if tag == FAST_DOT {
		end := next_pos + 1
		if intrinsics.likely(end >= n || (raw[end] != '.' && (raw[end] < '0' || raw[end] > '9'))) {
			l.pos = end
			store_token_parts(&out_cur.tok, next_pos, end, .Dot, {.On_New_Line})
			return
		}
	}
	_advance_lin_slow_into(l, next_pos, out_cur)
}

@(private = "file", cold)
_advance_ident_name_flagged_into :: #force_no_inline proc "contextless" (l: ^Lexer, out_cur: ^Token_Cursor) {
	l.trivia.previous_token = out_cur.tok
	store_token(&out_cur.tok, _next_ident_name_token_flagged(l))
}

@(private = "file", cold)
_advance_ident_name_nl_long_ws_into :: #force_no_inline proc "contextless" (
	l: ^Lexer,
	raw: [^]u8,
	ws_pos: u32,
	n: u32,
	out_cur: ^Token_Cursor,
) #no_bounds_check {
	next_pos := _scan_nl_ws_simd_long(raw, ws_pos, n)
	if intrinsics.unlikely(next_pos >= n) {
		l.pos = n
		store_token_parts(&out_cur.tok, n, n, .Eof, {.On_New_Line})
		return
	}
	nb := raw[next_pos]
	tag := FAST_DISPATCH_LUT[nb]
	if tag == FAST_KW_LOWER || tag == FAST_IDENT {
		_finish_ident_long_into(l, next_pos, next_pos + 1, out_cur, {.On_New_Line})
		return
	}
	if tag >= FAST_SINGLE_MIN {
		end := next_pos + 1
		l.pos = end
		store_token_parts(&out_cur.tok, next_pos, end, Token_Kind(tag), {.On_New_Line})
		return
	}
	_advance_lin_slow_into(l, next_pos, out_cur)
}

@(private = "file")
_advance_ident_name_nl_into :: #force_no_inline proc "contextless" (l: ^Lexer, raw: [^]u8, pos: u32, n: u32, out_cur: ^Token_Cursor) #no_bounds_check {
	ws_start := pos + 1
	if intrinsics.unlikely(ws_start + 16 > n) {
		_advance_ident_name_nl_long_ws_into(l, raw, ws_start, n, out_cur)
		return
	}
	ws_m := _simd_non_ws_nl_mask(intrinsics.unaligned_load((^simd.u8x16)(raw[ws_start:])))
	if intrinsics.unlikely(ws_m == 0) {
		_advance_ident_name_nl_long_ws_into(l, raw, ws_start + 16, n, out_cur)
		return
	}
	next_pos := ws_start + _simd_first_lane(ws_m)
	nb := raw[next_pos]
	tag := FAST_DISPATCH_LUT[nb]
	if tag == FAST_KW_LOWER || tag == FAST_IDENT {
		scan := next_pos + 1
		if intrinsics.unlikely(scan + 16 > n) {
			_finish_ident_long_into(l, next_pos, scan, out_cur, {.On_New_Line})
			return
		}
		m := _simd_non_ident_mask(intrinsics.unaligned_load((^simd.u8x16)(raw[scan:])))
		if intrinsics.unlikely(m == 0) {
			_finish_ident_long_into(l, next_pos, scan + 16, out_cur, {.On_New_Line})
			return
		}
		end := scan + _simd_first_lane(m)
		stop := raw[end]
		if intrinsics.unlikely(stop >= 0x80 || stop == '\\') {
			_advance_lin_slow_into(l, next_pos, out_cur)
			return
		}
		l.pos = end
		store_token_parts(&out_cur.tok, next_pos, end, .Ident, {.On_New_Line})
		return
	}
	if tag >= FAST_SINGLE_MIN {
		end := next_pos + 1
		l.pos = end
		store_token_parts(&out_cur.tok, next_pos, end, Token_Kind(tag), {.On_New_Line})
		return
	}
	if tag == FAST_SLASH && (next_pos + 1 >= n || (raw[next_pos + 1] != '/' && raw[next_pos + 1] != '*' && raw[next_pos + 1] != '=')) {
		end := next_pos + 1
		l.pos = end
		store_token_parts(&out_cur.tok, next_pos, end, .Slash, {.On_New_Line})
		return
	}
	_advance_lin_slow_into(l, next_pos, out_cur)
}

// Void-return zero-push in-place IdentifierName advance (property names after `.`, JSX tags/attributes).
advance_ident_name_token_into :: #force_no_inline proc "contextless" (l: ^Lexer, out_cur: ^Token_Cursor) #no_bounds_check {
	out_cur.prev_end = out_cur.tok.end
	if intrinsics.unlikely(l.fast_flags != {}) {
		_advance_ident_name_flagged_into(l, out_cur)
		return
	}

	pos := l.pos
	bytes := l.bytes
	n := u32(len(bytes))
	if intrinsics.unlikely(pos + 3 > n) {
		_advance_token_eof_edge_into(l, pos, n, out_cur)
		return
	}

	raw := raw_data(bytes)
	b := raw[pos]
	if b == ' ' {
		pos += 1
		b = raw[pos]
	}

	tag := FAST_DISPATCH_LUT[b]
	if tag == FAST_KW_LOWER || tag == FAST_IDENT {
		scan := pos + 1
		if intrinsics.unlikely(scan + 16 > n) {
			_finish_ident_long_into(l, pos, scan, out_cur, {})
			return
		}
		m := _simd_non_ident_mask(intrinsics.unaligned_load((^simd.u8x16)(raw[scan:])))
		if intrinsics.unlikely(m == 0) {
			_finish_ident_long_into(l, pos, scan + 16, out_cur, {})
			return
		}
		end := scan + _simd_first_lane(m)
		stop := raw[end]
		if intrinsics.unlikely(stop >= 0x80 || stop == '\\') {
			_advance_idt_slow_into(l, pos, out_cur)
			return
		}
		l.pos = end
		store_token_parts(&out_cur.tok, pos, end, .Ident)
		return
	}

	if tag >= FAST_SINGLE_MIN {
		end := pos + 1
		l.pos = end
		store_token_parts(&out_cur.tok, pos, end, Token_Kind(tag))
		return
	}

	// JSX attribute `=` (e.g. `className="btn"`), multiline props `\n`, self-closing `/>`, and member `.` fast paths.
	switch tag {
	case FAST_EQ:
		end := pos + 1
		nb := raw[end]
		if intrinsics.likely(nb != '=' && nb != '>') {
			l.pos = end
			store_token_parts(&out_cur.tok, pos, end, .Eq)
			return
		}
	case FAST_NL:
		_advance_ident_name_nl_into(l, raw, pos, n, out_cur)
		return
	case FAST_SLASH:
		end := pos + 1
		nb := raw[end]
		if intrinsics.likely(nb != '/' && nb != '*' && nb != '=') {
			l.pos = end
			store_token_parts(&out_cur.tok, pos, end, .Slash)
			return
		}
	case FAST_DOT:
		end := pos + 1
		nb := raw[end]
		if intrinsics.likely(nb != '.' && (nb < '0' || nb > '9')) {
			l.pos = end
			store_token_parts(&out_cur.tok, pos, end, .Dot)
			return
		}
	}

	_advance_token_handler_into(l, pos, b, out_cur)
}

// Ultra-compact zero-push leaf fast path for standard parsing (`l.fast_flags == {}`: no
// collect_tokens, host_stops, skip_trivia, annotations, or base_offset).
// Single-byte punctuators (35-55% of all tokens) execute in ~15 instructions with ZERO
// callee-saved spills; identifiers, newlines, operators/literals, and flagged modes tail-call
// dedicated handlers so the hot entry frame stays completely stack-free.
@(require_results)
next_token :: #force_no_inline proc "contextless" (l: ^Lexer) -> Token #no_bounds_check {
	if intrinsics.unlikely(l.fast_flags != {}) {
		return _next_token_flagged(l)
	}

	pos := l.pos
	bytes := l.bytes
	n := u32(len(bytes))
	if intrinsics.unlikely(pos >= n) {
		l.token_start = n
		tok := Token{start = n, end = n, kind = .Eof}
		l.trivia.previous_token = tok
		return tok
	}

	raw := raw_data(bytes)
	b := raw[pos]
	if b == ' ' {
		pos += 1
		if intrinsics.unlikely(pos >= n) {
			l.pos = n
			l.token_start = n
			tok := Token{start = n, end = n, kind = .Eof}
			l.trivia.previous_token = tok
			return tok
		}
		b = raw[pos]
	}

	// 1. Single-byte punctuators (35-55% of tokens) — zero pushes/pops, zero flag checks.
	if single := SINGLE_BYTE_TOKENS[b]; single != .Eof {
		end := pos + 1
		l.pos = end
		tok := Token{start = pos, end = end, kind = single}
		l.trivia.previous_token = tok
		return tok
	}

	// 2. Lowercase ASCII identifier / keyword (25-35% of tokens).
	if b >= 'a' && b <= 'z' {
		return _next_token_lower_fast(l, pos)
	}

	// 3. Newline + indentation + immediate next token.
	if b == '\n' || b == '\r' {
		return _next_token_nl_fast(l, pos)
	}

	// 4. Uppercase / `_` / `$` ASCII identifier (never a keyword).
	if (b >= 'A' && b <= 'Z') || b == '_' || b == '$' {
		return _next_token_upper_fast(l, pos)
	}

	// 5. Operators, numbers, strings, multi-space, comments, rare bytes.
	l.pos = pos
	return TOKEN_HANDLERS[b](l, pos)
}

@(private = "file", require_results)
_next_token_lower_fast :: #force_no_inline proc "contextless" (l: ^Lexer, pos: u32) -> Token #no_bounds_check {
	bytes := l.bytes
	raw := raw_data(bytes)
	n := u32(len(bytes))
	end := pos + 1
	for end < n && ASCII_ID_CONTINUE_LUT[raw[end]] {
		end += 1
	}
	if intrinsics.unlikely(end < n && (raw[end] >= 0x80 || raw[end] == '\\')) {
		return _th_kwd_slow(l, pos)
	}
	ident_len := end - pos
	kind: Token_Kind = .Ident
	if ident_len >= 2 && ident_len <= 11 {
		if intrinsics.likely(pos + 16 <= n) {
			kind = match_keyword_ptr_padded16(raw[pos:], ident_len)
		} else {
			kind = match_keyword_ptr(raw[pos:], ident_len)
		}
	}
	l.pos = end
	tok := Token{start = pos, end = end, kind = kind}
	l.trivia.previous_token = tok
	return tok
}

@(private = "file", require_results)
_next_token_upper_fast :: #force_no_inline proc "contextless" (l: ^Lexer, pos: u32) -> Token #no_bounds_check {
	bytes := l.bytes
	raw := raw_data(bytes)
	n := u32(len(bytes))
	end := pos + 1
	for end < n && ASCII_ID_CONTINUE_LUT[raw[end]] {
		end += 1
	}
	if intrinsics.unlikely(end < n && (raw[end] >= 0x80 || raw[end] == '\\')) {
		return _th_idt_slow(l, pos)
	}
	l.pos = end
	tok := Token{start = pos, end = end, kind = .Ident}
	l.trivia.previous_token = tok
	return tok
}

@(private = "file", require_results)
_next_token_nl_fast :: #force_no_inline proc "contextless" (l: ^Lexer, pos: u32) -> Token #no_bounds_check {
	bytes := l.bytes
	raw := raw_data(bytes)
	n := u32(len(bytes))
	next_pos := pos + 1
	for next_pos < n && WS_NL_LUT[raw[next_pos]] {
		next_pos += 1
	}
	if intrinsics.unlikely(next_pos >= n) {
		l.pos = n
		tok := Token{start = n, end = n, flags = {.On_New_Line}, kind = .Eof}
		l.trivia.previous_token = tok
		return tok
	}
	nb := raw[next_pos]
	if single_nl := SINGLE_BYTE_TOKENS[nb]; single_nl != .Eof {
		end := next_pos + 1
		l.pos = end
		tok := Token{start = next_pos, end = end, flags = {.On_New_Line}, kind = single_nl}
		l.trivia.previous_token = tok
		return tok
	}
	if nb >= 'a' && nb <= 'z' {
		end := next_pos + 1
		for end < n && ASCII_ID_CONTINUE_LUT[raw[end]] {
			end += 1
		}
		if intrinsics.unlikely(end < n && (raw[end] >= 0x80 || raw[end] == '\\')) {
			return _th_lin_slow(l, next_pos)
		}
		ident_len := end - next_pos
		kind: Token_Kind = .Ident
		if ident_len >= 2 && ident_len <= 11 {
			if intrinsics.likely(next_pos + 16 <= n) {
				kind = match_keyword_ptr_padded16(raw[next_pos:], ident_len)
			} else {
				kind = match_keyword_ptr(raw[next_pos:], ident_len)
			}
		}
		l.pos = end
		tok := Token{start = next_pos, end = end, flags = {.On_New_Line}, kind = kind}
		l.trivia.previous_token = tok
		return tok
	}
	if (nb >= 'A' && nb <= 'Z') || nb == '_' || nb == '$' {
		end := next_pos + 1
		for end < n && ASCII_ID_CONTINUE_LUT[raw[end]] {
			end += 1
		}
		if intrinsics.unlikely(end < n && (raw[end] >= 0x80 || raw[end] == '\\')) {
			return _th_lin_slow(l, next_pos)
		}
		l.pos = end
		tok := Token{start = next_pos, end = end, flags = {.On_New_Line}, kind = .Ident}
		l.trivia.previous_token = tok
		return tok
	}
	if nb == '<' && (next_pos + 1 >= n || (raw[next_pos + 1] != '=' && raw[next_pos + 1] != '<' && raw[next_pos + 1] != '!')) {
		end := next_pos + 1
		l.pos = end
		tok := Token{start = next_pos, end = end, flags = {.On_New_Line}, kind = .L_Angle}
		l.trivia.previous_token = tok
		return tok
	}
	if nb == '.' && (next_pos + 1 >= n || (raw[next_pos + 1] != '.' && (raw[next_pos + 1] < '0' || raw[next_pos + 1] > '9'))) {
		end := next_pos + 1
		l.pos = end
		tok := Token{start = next_pos, end = end, flags = {.On_New_Line}, kind = .Dot}
		l.trivia.previous_token = tok
		return tok
	}
	return _th_lin_slow(l, next_pos)
}

@(private = "file", require_results)
_next_token_flagged :: #force_no_inline proc "contextless" (l: ^Lexer) -> Token #no_bounds_check {
	_clear_annotations(l)

	pos := l.pos
	bytes := l.bytes
	n := u32(len(bytes))

	kind: Token_Kind
	tok_start: u32
	tok_end: u32
	tok_flags: Token_Flags

	if intrinsics.likely(pos < n) {
		raw := raw_data(bytes)
		b := raw[pos]
		if b == ' ' {
			pos += 1
			if intrinsics.unlikely(pos >= n) {
				l.pos = n
				l.token_start = n
				return _finish_next_leaf(l, .Eof, n, n, {})
			}
			b = raw[pos]
		}

		if intrinsics.unlikely(.Has_Host_Stops in l.fast_flags && (b == '}' || b == '{' || b == '<')) {
			return _next_token_with_host_stops(l, pos, b)
		}

		if single := SINGLE_BYTE_TOKENS[b]; single != .Eof {
			kind = single
			tok_start = pos
			tok_end = pos + 1
		} else if b >= 'a' && b <= 'z' {
			end := pos + 1
			for end < n && ASCII_ID_CONTINUE_LUT[raw[end]] {
				end += 1
			}
			if intrinsics.unlikely(end < n && (raw[end] >= 0x80 || raw[end] == '\\')) {
				return _th_kwd_slow(l, pos)
			}
			kind = match_keyword(bytes[pos:end])
			tok_start = pos
			tok_end = end
		} else if b == '\n' || b == '\r' {
			next_pos := pos + 1
			for next_pos < n && WS_NL_LUT[raw[next_pos]] {
				next_pos += 1
			}
			if intrinsics.unlikely(next_pos >= n) {
				l.pos = n
				return _finish_next_leaf(l, .Eof, n, n, {.On_New_Line})
			}
			nb := raw[next_pos]

			if intrinsics.unlikely(.Has_Host_Stops in l.fast_flags) {
				return _th_lin_host_stops(l, next_pos)
			}
			if single_nl := SINGLE_BYTE_TOKENS[nb]; single_nl != .Eof {
				kind = single_nl
				tok_start = next_pos
				tok_end = next_pos + 1
				tok_flags = {.On_New_Line}
			} else if nb >= 'a' && nb <= 'z' {
				end := next_pos + 1
				for end < n && ASCII_ID_CONTINUE_LUT[raw[end]] {
					end += 1
				}
				if intrinsics.unlikely(end < n && (raw[end] >= 0x80 || raw[end] == '\\')) {
					return _th_lin_slow(l, next_pos)
				}
				kind = match_keyword(bytes[next_pos:end])
				tok_start = next_pos
				tok_end = end
				tok_flags = {.On_New_Line}
			} else if (nb >= 'A' && nb <= 'Z') || nb == '_' || nb == '$' {
				end := next_pos + 1
				for end < n && ASCII_ID_CONTINUE_LUT[raw[end]] {
					end += 1
				}
				if intrinsics.unlikely(end < n && (raw[end] >= 0x80 || raw[end] == '\\')) {
					return _th_lin_slow(l, next_pos)
				}
				kind = .Ident
				tok_start = next_pos
				tok_end = end
				tok_flags = {.On_New_Line}
			} else if nb == '<' && (next_pos + 1 >= n || (raw[next_pos + 1] != '=' && raw[next_pos + 1] != '<' && raw[next_pos + 1] != '!')) {
				kind = .L_Angle
				tok_start = next_pos
				tok_end = next_pos + 1
				tok_flags = {.On_New_Line}
			} else if nb == '.' && (next_pos + 1 >= n || (raw[next_pos + 1] != '.' && (raw[next_pos + 1] < '0' || raw[next_pos + 1] > '9'))) {
				kind = .Dot
				tok_start = next_pos
				tok_end = next_pos + 1
				tok_flags = {.On_New_Line}
			} else {
				return _th_lin_slow(l, next_pos)
			}
		} else if (b >= 'A' && b <= 'Z') || b == '_' || b == '$' {
			end := pos + 1
			for end < n && ASCII_ID_CONTINUE_LUT[raw[end]] {
				end += 1
			}
			if intrinsics.unlikely(end < n && (raw[end] >= 0x80 || raw[end] == '\\')) {
				return _th_idt_slow(l, pos)
			}
			kind = .Ident
			tok_start = pos
			tok_end = end
		} else {
			l.pos = pos
			return TOKEN_HANDLERS[b](l, pos)
		}

		l.pos = tok_end
		return _finish_next_leaf(l, kind, tok_start, tok_end, tok_flags)
	}

	l.token_start = n
	return _finish_next_leaf(l, .Eof, n, n, {})
}

@(private = "file", require_results)
_finish_next_leaf :: #force_inline proc "contextless" (
	l: ^Lexer,
	kind: Token_Kind,
	local_start, local_end: u32,
	flags: Token_Flags,
) -> Token #no_bounds_check {
	base := l.base_offset
	tok := Token{
		start = local_start + base,
		end   = local_end + base,
		flags = flags,
		kind  = kind,
	}
	ff := l.fast_flags
	if !(.Skip_Trivia in ff) {
		l.trivia.previous_token = tok
	}
	if intrinsics.unlikely(.Collect_Tokens in ff) {
		raw_toks := (^runtime.Raw_Dynamic_Array)(&l.tokens)
		cur_len := raw_toks.len
		if intrinsics.likely(cur_len < raw_toks.cap) {
			([^]Token)(raw_toks.data)[cur_len] = tok
			raw_toks.len = cur_len + 1
			return tok
		}
		return _push_collected_token_grow_tail(l, tok)
	}
	return tok
}

@(private = "file", cold, require_results)
_push_collected_token_grow_tail :: #force_no_inline proc "contextless" (l: ^Lexer, tok: Token) -> Token {
	context = runtime.default_context()
	_, _ = non_zero_append(&l.tokens, tok)
	return tok
}

@(private = "file", cold, require_results)
_th_lin_host_stops :: #force_no_inline proc "contextless" (l: ^Lexer, next_pos: u32) -> Token #no_bounds_check {
	if _is_host_stop_at(l, next_pos) {
		l.pos = next_pos
		return _finish_next_leaf(l, .Host_Stop, next_pos, next_pos, {.On_New_Line})
	}
	b := raw_data(l.bytes)[next_pos]
	if single := SINGLE_BYTE_TOKENS[b]; single != .Eof {
		_update_host_brace_depth(l, single)
		end := next_pos + 1
		l.pos = end
		return _finish_next_leaf(l, single, next_pos, end, {.On_New_Line})
	}
	return _th_lin_slow(l, next_pos)
}

// Zero-push leaf fast path for ECMAScript IdentifierName positions (property names after `.`,
// JSX tag/attribute names): skips the 8 KiB PHF keyword table probe and emits `.Ident` directly.
@(require_results)
next_ident_name_token :: #force_no_inline proc "contextless" (l: ^Lexer) -> Token #no_bounds_check {
	if intrinsics.unlikely(l.fast_flags != {}) {
		return _next_ident_name_token_flagged(l)
	}

	pos := l.pos
	bytes := l.bytes
	n := u32(len(bytes))
	if intrinsics.unlikely(pos >= n) {
		l.token_start = n
		tok := Token{start = n, end = n, kind = .Eof}
		l.trivia.previous_token = tok
		return tok
	}

	raw := raw_data(bytes)
	b := raw[pos]
	if b == ' ' {
		pos += 1
		if intrinsics.unlikely(pos >= n) {
			l.pos = n
			l.token_start = n
			tok := Token{start = n, end = n, kind = .Eof}
			l.trivia.previous_token = tok
			return tok
		}
		b = raw[pos]
	}

	if (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || b == '_' || b == '$' {
		end := pos + 1
		for end < n && ASCII_ID_CONTINUE_LUT[raw[end]] {
			end += 1
		}
		if intrinsics.unlikely(end < n && (raw[end] >= 0x80 || raw[end] == '\\')) {
			return _th_idt_slow(l, pos)
		}
		l.pos = end
		tok := Token{start = pos, end = end, kind = .Ident}
		l.trivia.previous_token = tok
		return tok
	}

	if single := SINGLE_BYTE_TOKENS[b]; single != .Eof {
		end := pos + 1
		l.pos = end
		tok := Token{start = pos, end = end, kind = single}
		l.trivia.previous_token = tok
		return tok
	}

	if b == '\n' || b == '\r' {
		return _next_ident_name_nl_fast(l, pos)
	}

	l.pos = pos
	return TOKEN_HANDLERS[b](l, pos)
}

@(private = "file", require_results)
_next_ident_name_nl_fast :: #force_no_inline proc "contextless" (l: ^Lexer, pos: u32) -> Token #no_bounds_check {
	bytes := l.bytes
	raw := raw_data(bytes)
	n := u32(len(bytes))
	next_pos := pos + 1
	for next_pos < n && WS_NL_LUT[raw[next_pos]] {
		next_pos += 1
	}
	if intrinsics.likely(next_pos < n) {
		nb := raw[next_pos]
		if (nb >= 'a' && nb <= 'z') || (nb >= 'A' && nb <= 'Z') || nb == '_' || nb == '$' {
			end := next_pos + 1
			for end < n && ASCII_ID_CONTINUE_LUT[raw[end]] {
				end += 1
			}
			if intrinsics.likely(end >= n || (raw[end] < 0x80 && raw[end] != '\\')) {
				l.pos = end
				tok := Token{start = next_pos, end = end, flags = {.On_New_Line}, kind = .Ident}
				l.trivia.previous_token = tok
				return tok
			}
		} else if single := SINGLE_BYTE_TOKENS[nb]; single != .Eof {
			end := next_pos + 1
			l.pos = end
			tok := Token{start = next_pos, end = end, flags = {.On_New_Line}, kind = single}
			l.trivia.previous_token = tok
			return tok
		}
	}
	return _next_token_nl_fast(l, pos)
}

@(private = "file", require_results)
_next_ident_name_token_flagged :: #force_no_inline proc "contextless" (l: ^Lexer) -> Token #no_bounds_check {
	if intrinsics.unlikely(.Collect_Tokens in l.fast_flags) {
		return _next_token_flagged(l)
	}
	_clear_annotations(l)

	pos := l.pos
	bytes := l.bytes
	n := u32(len(bytes))

	if intrinsics.likely(pos < n) {
		raw := raw_data(bytes)
		b := raw[pos]
		if b == ' ' {
			pos += 1
			if intrinsics.unlikely(pos >= n) {
				l.pos = n
				l.token_start = n
				return _finish_fresh_token(l, .Eof, n, n)
			}
			b = raw[pos]
			if b == ' ' || b == '\t' {
				pos = _scan_spaces_tabs(bytes, pos + 1)
				if intrinsics.unlikely(pos >= n) {
					l.pos = n
					l.token_start = n
					return _finish_fresh_token(l, .Eof, n, n)
				}
				b = raw[pos]
			}
		}

		if (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || b == '_' || b == '$' {
			end := _scan_ascii_id_continue(bytes, pos + 1)
			if intrinsics.likely(end >= n || (raw[end] < 0x80 && raw[end] != '\\')) {
				l.pos = end
				return _finish_fresh_token(l, .Ident, pos, end)
			}
			return _th_idt_slow(l, pos)
		}

		if b == '\n' || b == '\r' {
			next_pos := _scan_ws_and_newlines(bytes, pos + 1)
			if intrinsics.likely(next_pos < n) {
				nb := raw[next_pos]
				if (nb >= 'a' && nb <= 'z') || (nb >= 'A' && nb <= 'Z') || nb == '_' || nb == '$' {
					end := _scan_ascii_id_continue(bytes, next_pos + 1)
					if intrinsics.likely(end >= n || (raw[end] < 0x80 && raw[end] != '\\')) {
						l.pos = end
						return _finish_fresh_token_on_new_line(l, .Ident, next_pos, end)
					}
				}
			}
			return _next_token_flagged(l)
		}

		if intrinsics.likely(!(.Has_Host_Stops in l.fast_flags)) {
			if single := SINGLE_BYTE_TOKENS[b]; single != .Eof {
				end := pos + 1
				l.pos = end
				return _finish_fresh_token(l, single, pos, end)
			}
		}
	}

	return _next_token_flagged(l)
}

@(private = "file", require_results)
_next_token_with_host_stops :: #force_no_inline proc "contextless" (l: ^Lexer, pos: u32, b: u8) -> Token #no_bounds_check {
	if _is_host_stop_at(l, pos) {
		l.pos = pos
		l.token_start = pos
		return _finish_fresh_token(l, .Host_Stop, pos, pos)
	}

	if single := SINGLE_BYTE_TOKENS[b]; single != .Eof {
		_update_host_brace_depth(l, single)
		end := pos + 1
		l.pos = end
		return _finish_fresh_token(l, single, pos, end)
	}

	l.pos = pos
	return TOKEN_HANDLERS[b](l, pos)
}

// Speculatively peek the next token without mutating lexer state or diagnostics.
@(require_results)
peek_token :: proc "contextless" (l: ^Lexer) -> Token {
	cp := checkpoint(l)
	tok := next_token(l)
	rewind(l, cp)
	return tok
}

// Save a lightweight checkpoint of the lexer, trivia, tokens, and diagnostic sink.
@(require_results)
checkpoint :: proc "contextless" (l: ^Lexer) -> Lexer_Checkpoint {
	diag_len := len(l.bag.items) if l.bag != nil else 0
	return Lexer_Checkpoint{
		pos                        = l.pos,
		diag_len                   = diag_len,
		deferred_module_errors_len = len(l.deferred_module_errors),
		tokens_len                 = len(l.tokens),
		escaped_strings_len        = u32(len(l.escaped_strings)),
		escaped_templates_len      = u32(len(l.escaped_templates)),
		host_brace_depth           = l.host_brace_depth,
		pending                    = l.pending,
		trivia                     = trivia_checkpoint(&l.trivia),
	}
}

// Rewind lexer, trivia, collected tokens, deferred module errors, and diagnostic bag back to cp.
rewind :: proc "contextless" (l: ^Lexer, cp: Lexer_Checkpoint) {
	l.pos = cp.pos
	l.host_brace_depth = cp.host_brace_depth
	l.pending = cp.pending
	if intrinsics.likely(
		l.fast_flags == {} &&
		len(l.trivia.comments) == cp.trivia.comments_len &&
		len(l.trivia.irregular_whitespaces) == cp.trivia.irregular_whitespaces_len &&
		(l.bag == nil || len(l.bag.items) == cp.diag_len) &&
		len(l.escaped_strings) == int(cp.escaped_strings_len) &&
		len(l.escaped_templates) == int(cp.escaped_templates_len) &&
		len(l.deferred_module_errors) == cp.deferred_module_errors_len &&
		cp.trivia.annotation_comments.ends == {},
	) {
		l.trivia.token_comments_start = cp.trivia.token_comments_start
		l.trivia.processed = cp.trivia.comments_len
		l.trivia.previous_token = cp.trivia.previous_token
		l.trivia.annotation_comments = cp.trivia.annotation_comments
		return
	}
	_rewind_slow(l, cp)
}

@(private = "file", cold)
_rewind_slow :: #force_no_inline proc "contextless" (l: ^Lexer, cp: Lexer_Checkpoint) {
	context = runtime.default_context()
	if l.bag != nil && len(l.bag.items) > cp.diag_len {
		diag.bag_rewind(l.bag, cp.diag_len)
	}
	if len(l.deferred_module_errors) > cp.deferred_module_errors_len {
		resize(&l.deferred_module_errors, cp.deferred_module_errors_len)
	}
	if len(l.tokens) > cp.tokens_len {
		resize(&l.tokens, cp.tokens_len)
	}
	if len(l.escaped_strings) > int(cp.escaped_strings_len) {
		resize(&l.escaped_strings, int(cp.escaped_strings_len))
	}
	if len(l.escaped_templates) > int(cp.escaped_templates_len) {
		resize(&l.escaped_templates, int(cp.escaped_templates_len))
	}
	trivia_rewind(&l.trivia, cp.trivia)
	_sync_annotation_fast_flag(l)
}

// Resume lexing from cp while retaining already-collected trivia.
resume :: proc "contextless" (l: ^Lexer, cp: Lexer_Checkpoint) {
	l.pos = cp.pos
	l.host_brace_depth = cp.host_brace_depth
	l.pending = {}
	if len(l.escaped_strings) > int(cp.escaped_strings_len) {
		((^runtime.Raw_Dynamic_Array)(&l.escaped_strings)).len = int(cp.escaped_strings_len)
	}
	if len(l.escaped_templates) > int(cp.escaped_templates_len) {
		((^runtime.Raw_Dynamic_Array)(&l.escaped_templates)).len = int(cp.escaped_templates_len)
	}
	trivia_resume(&l.trivia, cp.trivia)
	_sync_annotation_fast_flag(l)
}

// Advance the lexer cursor directly to EOF (used by fail-fast fatal error unwinding).
advance_to_end :: #force_inline proc "contextless" (l: ^Lexer) {
	if l != nil {
		l.pos = u32(len(l.bytes))
	}
}

// Seek the lexer cursor directly to local byte offset `offset` (clamped to len(l.bytes)).
seek_offset :: proc "contextless" (l: ^Lexer, offset: u32) {
	if l == nil {
		return
	}
	clamped := min(offset, u32(len(l.bytes)))
	l.pos = clamped
	l.token_start = clamped
	l.pending = {}
}

// --- Contextual re-lexing (JS & TypeScript) ---

// Re-lex a single `>` (.R_Angle) into `>`, `>=`, `>>`, `>>=`, `>>>`, or `>>>=`.
@(require_results)
re_lex_right_angle :: proc "contextless" (l: ^Lexer) -> Token {
	l.token_start = l.pos - 1
	kind := Token_Kind.R_Angle
	if _next_byte_eq(l, '>') {
		if _next_byte_eq(l, '>') {
			if _next_byte_eq(l, '=') {
				kind = .Shift_Right3_Eq
			} else {
				kind = .Shift_Right3
			}
		} else if _next_byte_eq(l, '=') {
			kind = .Shift_Right_Eq
		} else {
			kind = .Shift_Right
		}
	} else if _next_byte_eq(l, '=') {
		kind = .Gt_Eq
	}
	return _finish_next_retokenized(l, kind)
}

// Split a compound `<<` (offset=2) or `<<=` (offset=3) into a single `<` for TS generic disambiguation.
@(require_results)
re_lex_as_typescript_l_angle :: proc "contextless" (l: ^Lexer, offset: u32) -> Token {
	l.token_start = l.pos - offset
	l.pos = l.token_start + 1
	tok := _finish_re_lex(l, .L_Angle)
	rewrite_last_collected_token(l, tok)
	return tok
}

// Split a compound `>>` (offset=2), `>>>` / `>>=` (offset=3), or `>>>=` (offset=4) into a single `>`.
@(require_results)
re_lex_as_typescript_r_angle :: proc "contextless" (l: ^Lexer, offset: u32) -> Token {
	l.token_start = l.pos - offset
	l.pos = l.token_start + 1
	tok := _finish_re_lex(l, .R_Angle)
	rewrite_last_collected_token(l, tok)
	return tok
}

// Overwrite the last collected token (used when rewinding after re_lex_as_typescript_l_angle).
rewrite_last_collected_token :: proc "contextless" (l: ^Lexer, tok: Token) {
	if l.opts.collect_tokens && len(l.tokens) > 0 {
		l.tokens[len(l.tokens) - 1] = tok
	}
}

// --- Token text & batch helpers ---

// Fast 1-byte peek skipping horizontal ASCII space/tab (`' '` / `'\t'`) at `l.pos`.
// Returns `(byte, true)` if a non-hspace ASCII byte (< 0x80) is available and `host_stops` is empty,
// or `(0, false)` at EOF / non-ASCII / host-stop mode (caller falls back to full lexer checkpoint).
@(require_results)
peek_next_non_hspace_ascii :: #force_inline proc "contextless" (l: ^Lexer) -> (u8, bool) #no_bounds_check {
	if intrinsics.unlikely(.Has_Host_Stops in l.fast_flags) {
		return 0, false
	}
	pos := l.pos
	n := u32(len(l.bytes))
	raw := raw_data(l.bytes)
	for pos < n {
		b := raw[pos]
		if b == ' ' || b == '\t' {
			pos += 1
			continue
		}
		if b < 0x80 {
			return b, true
		}
		return 0, false
	}
	return 0, false
}

// Fast unchecked raw source slice for tokens guaranteed to have been produced by `l`
// (invariant: l != nil && l.base_offset <= tok.start <= tok.end <= l.base_offset + len(l.bytes)).
@(require_results)
token_raw_unchecked :: #force_inline proc "contextless" (l: ^Lexer, tok: Token) -> string #no_bounds_check {
	base := l.base_offset
	lo := tok.start - base
	hi := tok.end - base
	return string(raw_data(l.bytes)[lo:hi])
}

// Fast unchecked identifier string (zero-copy unless escaped; strips leading '#' for Private_Ident).
@(require_results)
token_ident_str_unchecked :: #force_inline proc "contextless" (l: ^Lexer, tok: Token) -> string #no_bounds_check {
	if intrinsics.unlikely(.Escaped in tok.flags) {
		return _token_ident_str_escaped(l, tok)
	}
	raw := token_raw_unchecked(l, tok)
	if intrinsics.unlikely(tok.kind == .Private_Ident) && len(raw) > 0 {
		if raw[0] == '#' {
			return raw[1:]
		}
	}
	return raw
}

// Fast unchecked identifier string when caller already knows `tok.kind != .Private_Ident`.
@(require_results)
token_plain_ident_str_unchecked :: #force_inline proc "contextless" (l: ^Lexer, tok: Token) -> string #no_bounds_check {
	if intrinsics.unlikely(.Escaped in tok.flags) {
		return _token_ident_str_escaped(l, tok)
	}
	return token_raw_unchecked(l, tok)
}

// Return the exact raw source slice covered by tok (zero-copy).
@(require_results)
token_raw :: #force_inline proc "contextless" (l: ^Lexer, tok: Token) -> string {
	if l == nil {
		return ""
	}
	local_start := tok.start - l.base_offset
	local_end := tok.end - l.base_offset
	if tok.start < l.base_offset || tok.end < tok.start || uint(local_end) > uint(len(l.bytes)) {
		return ""
	}
	#no_bounds_check return string(l.bytes[local_start:local_end])
}

// Return the decoded identifier string (zero-copy unless escaped; strips leading '#' for Private_Ident).
@(require_results)
token_ident_str :: #force_inline proc "contextless" (l: ^Lexer, tok: Token) -> string {
	if intrinsics.unlikely(.Escaped in tok.flags) {
		return _token_ident_str_escaped(l, tok)
	}
	raw := token_raw(l, tok)
	if intrinsics.unlikely(tok.kind == .Private_Ident) && len(raw) > 0 {
		#no_bounds_check if raw[0] == '#' {
			return raw[1:]
		}
	}
	return raw
}

@(private = "file", cold, require_results)
_token_ident_str_escaped :: proc "contextless" (l: ^Lexer, tok: Token) -> string {
	if l == nil {
		return ""
	}
	if v, ok := _lookup_escaped_string(l.escaped_strings[:], tok.start); ok {
		return string(v)
	}
	return ""
}

// Lex the entire remaining input into a slice allocated on allocator (terminates on Eof or Host_Stop).
@(require_results)
tokenize_all :: proc(l: ^Lexer, allocator: mem.Allocator) -> ([]Token, mem.Allocator_Error) {
	out, err := make([dynamic]Token, 0, max(len(l.bytes) / 3 + 8, 16), allocator)
	if err != .None {
		return nil, err
	}

	tok := first_token(l)
	if _, app_err := append(&out, tok); app_err != .None {
		delete(out)
		return nil, app_err
	}

	for tok.kind != .Eof && tok.kind != .Host_Stop {
		tok = next_token(l)
		if _, app_err := append(&out, tok); app_err != .None {
			delete(out)
			return nil, app_err
		}
	}

	return out[:], .None
}

// --- Accessors ---

// Return all comments collected by Trivia_Builder in source order.
@(require_results)
lexer_comments :: #force_inline proc "contextless" (l: ^Lexer) -> []Trivia_Comment {
	return l.trivia.comments[:]
}

// Return all irregular whitespace spans (host coordinates) collected by Trivia_Builder.
@(require_results)
lexer_irregular_whitespaces :: #force_inline proc "contextless" (l: ^Lexer) -> []span.Span {
	return l.trivia.irregular_whitespaces[:]
}

// Return HTML-comment diagnostics deferred under Module_Kind.Unambiguous (emit if resolved to Module).
@(require_results)
lexer_deferred_module_errors :: #force_inline proc "contextless" (l: ^Lexer) -> []diag.Diagnostic {
	return l.deferred_module_errors[:]
}

// Return all tokens collected when Lexer_Options.collect_tokens == true.
@(require_results)
lexer_tokens :: #force_inline proc "contextless" (l: ^Lexer) -> []Token {
	return l.tokens[:]
}

// --- Package-internal helpers ---

@(private, require_results)
_peek_byte :: #force_inline proc "contextless" (l: ^Lexer) -> (u8, bool) {
	if l.pos >= u32(len(l.bytes)) {
		return 0, false
	}
	return l.bytes[l.pos], true
}

@(private, require_results)
_peek_byte_at :: #force_inline proc "contextless" (l: ^Lexer, offset: u32) -> (u8, bool) {
	idx := l.pos + offset
	if idx >= u32(len(l.bytes)) {
		return 0, false
	}
	return l.bytes[idx], true
}

@(private, require_results)
_next_byte_eq :: #force_inline proc "contextless" (l: ^Lexer, target: u8) -> bool {
	if l.pos < u32(len(l.bytes)) && l.bytes[l.pos] == target {
		l.pos += 1
		return true
	}
	return false
}

@(private, cold)
_emit_error :: #force_no_inline proc "contextless" (
	l: ^Lexer,
	code: diag.Diag_Code,
	tag: string,
	local_start, local_end: u32,
	found := "",
	expected := "",
) {
	if l.bag == nil {
		return
	}
	context = runtime.default_context()
	d := diag.Diagnostic{
		span      = span.from_bounds(local_start + l.base_offset, local_end + l.base_offset),
		source_id = l.sf.id if l.sf != nil else span.SOURCE_ID_NONE,
		code      = code,
		severity  = .Error,
		tag       = tag,
		expected  = expected,
		found     = found,
	}
	if l.base_offset != 0 {
		d.flags += {.Host_Span_Adjusted}
	}
	diag.bag_push(l.bag, d)
}

@(private, cold)
_defer_module_error :: #force_no_inline proc "contextless" (
	l: ^Lexer,
	code: diag.Diag_Code,
	tag: string,
	local_start, local_end: u32,
) {
	context = runtime.default_context()
	d := diag.Diagnostic{
		span      = span.from_bounds(local_start + l.base_offset, local_end + l.base_offset),
		source_id = l.sf.id if l.sf != nil else span.SOURCE_ID_NONE,
		code      = code,
		severity  = .Error,
		tag       = tag,
	}
	if l.base_offset != 0 {
		d.flags += {.Host_Span_Adjusted}
	}
	_, _ = append(&l.deferred_module_errors, d)
}

@(private, require_results)
_ensure_str_builder :: proc(l: ^Lexer) -> (^str.JS_String_Builder, mem.Allocator_Error) {
	if !l.str_builder_init {
		if err := str.js_builder_init(&l.str_builder, l.allocator, 32); err != .None {
			return nil, err
		}
		l.str_builder_init = true
	}
	return &l.str_builder, .None
}

@(private, require_results)
_slab_alloc :: #force_inline proc(l: ^Lexer, size: int) -> ([]u8, mem.Allocator_Error) {
	if size <= 0 {
		return nil, .None
	}
	if intrinsics.likely(size <= len(l.slab_cur) - l.slab_pos) {
		start := l.slab_pos
		l.slab_pos = start + size
		return l.slab_cur[start:start + size], .None
	}
	return _slab_alloc_slow(l, size)
}

@(private = "file", require_results)
_slab_alloc_slow :: #force_no_inline proc(l: ^Lexer, size: int) -> ([]u8, mem.Allocator_Error) {
	if size > ESCAPED_SLAB_MAX_IN_SLAB {
		big, err := non_zero_make([]u8, size, l.allocator)
		if err != .None {
			return nil, err
		}
		if _, app_err := non_zero_append(&l.escaped_slabs, big); app_err != .None {
			delete(big, l.allocator)
			return nil, app_err
		}
		return big, .None
	}

	slab, err := non_zero_make([]u8, ESCAPED_SLAB_DEFAULT_SIZE, l.allocator)
	if err != .None {
		return nil, err
	}
	if _, app_err := non_zero_append(&l.escaped_slabs, slab); app_err != .None {
		delete(slab, l.allocator)
		return nil, app_err
	}
	l.slab_cur = slab
	l.slab_pos = size
	return slab[:size], .None
}

@(private, require_results)
_slab_ensure_cur :: proc(l: ^Lexer, min_free: int) -> bool {
	if len(l.slab_cur) - l.slab_pos >= min_free {
		return true
	}
	if min_free > ESCAPED_SLAB_MAX_IN_SLAB {
		return false
	}
	slab, err := non_zero_make([]u8, ESCAPED_SLAB_DEFAULT_SIZE, l.allocator)
	if err != .None {
		return false
	}
	if _, app_err := non_zero_append(&l.escaped_slabs, slab); app_err != .None {
		delete(slab, l.allocator)
		return false
	}
	l.slab_cur = slab
	l.slab_pos = 0
	return true
}

@(private, require_results)
_slab_clone_bytes :: #force_inline proc(l: ^Lexer, data: []u8) -> (str.JS_String, mem.Allocator_Error) {
	if len(data) == 0 {
		return str.JS_String(""), .None
	}
	dst, err := _slab_alloc(l, len(data))
	if err != .None {
		return str.JS_String(""), err
	}
	copy(dst, data)
	return str.JS_String(string(dst)), .None
}

@(private, require_results)
_lookup_escaped_string :: #force_inline proc "contextless" (
	entries: []Escaped_String_Entry,
	start: u32,
) -> (
	str.JS_String,
	bool,
) #no_bounds_check {
	n := len(entries)
	if n == 0 {
		return str.JS_String(""), false
	}
	if intrinsics.likely(entries[n - 1].start == start) {
		return entries[n - 1].value, true
	}
	lo := 0
	hi := n - 1
	for lo < hi {
		mid := lo + ((hi - lo) >> 1)
		mid_start := entries[mid].start
		if mid_start < start {
			lo = mid + 1
		} else if mid_start > start {
			hi = mid
		} else {
			return entries[mid].value, true
		}
	}
	return str.JS_String(""), false
}

@(private, require_results)
_lookup_escaped_template :: #force_inline proc "contextless" (
	entries: []Escaped_Template_Entry,
	start: u32,
) -> (
	Template_Cooked,
	bool,
) #no_bounds_check {
	n := len(entries)
	if n == 0 {
		return Template_Cooked{}, false
	}
	if intrinsics.likely(entries[n - 1].start == start) {
		return entries[n - 1].value, true
	}
	lo := 0
	hi := n - 1
	for lo < hi {
		mid := lo + ((hi - lo) >> 1)
		mid_start := entries[mid].start
		if mid_start < start {
			lo = mid + 1
		} else if mid_start > start {
			hi = mid
		} else {
			return entries[mid].value, true
		}
	}
	return Template_Cooked{}, false
}

@(private = "file")
_save_escaped_js_string_grow :: #force_no_inline proc(l: ^Lexer, entry: Escaped_String_Entry) {
	_, _ = non_zero_append(&l.escaped_strings, entry)
}

@(private)
_save_escaped_js_string :: #force_inline proc(l: ^Lexer, js: str.JS_String) #no_bounds_check {
	host_start := l.token_start + l.base_offset
	raw := (^runtime.Raw_Dynamic_Array)(&l.escaped_strings)
	cur_len := raw.len
	if cur_len > 0 {
		ptr := ([^]Escaped_String_Entry)(raw.data)
		if intrinsics.unlikely(ptr[cur_len - 1].start == host_start) {
			ptr[cur_len - 1].value = js
			l.pending += {.Escaped}
			return
		}
	}
	entry := Escaped_String_Entry{start = host_start, value = js}
	if intrinsics.likely(cur_len < raw.cap) {
		([^]Escaped_String_Entry)(raw.data)[cur_len] = entry
		raw.len = cur_len + 1
	} else {
		_save_escaped_js_string_grow(l, entry)
	}
	l.pending += {.Escaped}
}

@(private = "file")
_save_escaped_template_grow :: #force_no_inline proc(l: ^Lexer, entry: Escaped_Template_Entry) {
	_, _ = non_zero_append(&l.escaped_templates, entry)
}

@(private)
_save_escaped_template :: #force_inline proc(l: ^Lexer, tc: Template_Cooked) #no_bounds_check {
	host_start := l.token_start + l.base_offset
	raw := (^runtime.Raw_Dynamic_Array)(&l.escaped_templates)
	cur_len := raw.len
	if cur_len > 0 {
		ptr := ([^]Escaped_Template_Entry)(raw.data)
		if intrinsics.unlikely(ptr[cur_len - 1].start == host_start) {
			ptr[cur_len - 1].value = tc
			l.pending += {.Escaped}
			return
		}
	}
	entry := Escaped_Template_Entry{start = host_start, value = tc}
	if intrinsics.likely(cur_len < raw.cap) {
		([^]Escaped_Template_Entry)(raw.data)[cur_len] = entry
		raw.len = cur_len + 1
	} else {
		_save_escaped_template_grow(l, entry)
	}
	l.pending += {.Escaped}
}

@(private)
_set_follows_comment :: #force_inline proc "contextless" (l: ^Lexer) {
	already := .Follows_Comment in l.pending
	l.trivia.token_comments_start = l.trivia.token_comments_start if already else u32(len(l.trivia.comments))
	l.pending += {.Follows_Comment}
}

@(private, require_results)
_finish_next_retokenized :: proc "contextless" (l: ^Lexer, kind: Token_Kind) -> Token {
	host_start := l.token_start + l.base_offset
	if l.trivia.previous_token.start == host_start {
		if .On_New_Line in l.trivia.previous_token.flags {
			l.pending += {.On_New_Line}
		}
		if .Follows_Comment in l.trivia.previous_token.flags {
			l.pending += {.Follows_Comment}
		}
	}
	return _finish_next_inner(l, kind, .Replace)
}

@(private, require_results)
_finish_re_lex :: #force_inline proc "contextless" (l: ^Lexer, kind: Token_Kind) -> Token {
	host_start := l.token_start + l.base_offset
	flags: Token_Flags
	if l.trivia.previous_token.start == host_start {
		flags = l.trivia.previous_token.flags & {.On_New_Line, .Follows_Comment}
	}
	return Token{
		start = host_start,
		end   = l.pos + l.base_offset,
		kind  = kind,
		flags = flags,
	}
}

// --- Internal finish & host-stop helpers ---

@(private = "file")
Finish_Mode :: enum u8 {
	Push,
	Replace,
	Discard,
}

@(private = "file")
_push_collected_token :: #force_inline proc "contextless" (l: ^Lexer, tok: Token) #no_bounds_check {
	raw := (^runtime.Raw_Dynamic_Array)(&l.tokens)
	cur_len := raw.len
	if intrinsics.likely(cur_len < raw.cap) {
		([^]Token)(raw.data)[cur_len] = tok
		raw.len = cur_len + 1
		return
	}
	_push_collected_token_grow(l, tok)
}

@(private = "file", cold)
_push_collected_token_grow :: #force_no_inline proc "contextless" (l: ^Lexer, tok: Token) {
	context = runtime.default_context()
	_, _ = non_zero_append(&l.tokens, tok)
}

@(private, require_results)
_finish_fresh_token :: #force_inline proc "contextless" (
	l: ^Lexer,
	kind: Token_Kind,
	local_start, local_end: u32,
) -> Token {
	return _finish_next_leaf(l, kind, local_start, local_end, {})
}

@(private, require_results)
_finish_fresh_token_flags :: #force_inline proc "contextless" (
	l: ^Lexer,
	kind: Token_Kind,
	local_start, local_end: u32,
	flags: Token_Flags,
) -> Token {
	return _finish_next_leaf(l, kind, local_start, local_end, flags)
}

@(private = "file", require_results)
_finish_fresh_token_on_new_line :: #force_inline proc "contextless" (
	l: ^Lexer,
	kind: Token_Kind,
	local_start, local_end: u32,
) -> Token {
	return _finish_next_leaf(l, kind, local_start, local_end, {.On_New_Line})
}

@(private, require_results)
_finish_next_push :: #force_inline proc "contextless" (l: ^Lexer, kind: Token_Kind) -> Token {
	return _finish_next_inner(l, kind, .Push)
}

@(private = "file", require_results)
_finish_next_inner :: proc "contextless" (l: ^Lexer, kind: Token_Kind, mode: Finish_Mode) -> Token {
	pending := l.pending
	l.pending = {}
	tok := Token{
		start = l.token_start + l.base_offset,
		end   = l.pos + l.base_offset,
		kind  = kind,
		flags = pending_to_token_flags(pending),
	}
	if intrinsics.unlikely(l.opts.collect_tokens) {
		switch mode {
		case .Push:
			_push_collected_token(l, tok)
		case .Replace:
			if len(l.tokens) > 0 {
				l.tokens[len(l.tokens) - 1] = tok
			}
		case .Discard:
		}
	}
	trivia_handle_token(&l.trivia, tok, pending)
	return tok
}

@(private)
_update_host_brace_depth :: #force_inline proc "contextless" (l: ^Lexer, kind: Token_Kind) {
	if kind == .L_Curly {
		l.host_brace_depth += 1
	} else if kind == .R_Curly && l.host_brace_depth > 0 {
		l.host_brace_depth -= 1
	}
}

@(private, require_results)
_is_host_stop_at :: proc "contextless" (l: ^Lexer, pos: u32) -> bool {
	bytes := l.bytes
	n := u32(len(bytes))
	if pos >= n {
		return false
	}
	b := bytes[pos]
	stops := l.opts.host_stops

	if b == '}' {
		if .Mustache_Close in stops && pos + 1 < n && bytes[pos + 1] == '}' {
			return true
		}
		if .R_Curly in stops && l.host_brace_depth == 0 {
			return true
		}
	}

	if b == '<' && .Script_Close in stops {
		return _matches_script_close_tag(bytes[pos:])
	}

	return false
}

// Match HTML `</script` (ASCII case-insensitive) followed by `>`, `/`, whitespace, or EOF.
@(private = "file", require_results)
_matches_script_close_tag :: proc "contextless" (rest: []u8) -> bool {
	if len(rest) < 8 || rest[0] != '<' || rest[1] != '/' {
		return false
	}
	tag := [6]u8{'s', 'c', 'r', 'i', 'p', 't'}
	for i in 0 ..< 6 {
		if (rest[2 + i] | 32) != tag[i] {
			return false
		}
	}
	if len(rest) == 8 {
		return true
	}
	after := rest[8]
	return after == '>' || after == '/' || after == ' ' || after == '\t' || after == '\n' || after == '\r' || after == '\f'
}

// --- General token loop (after trivia / comments / start-of-file) ---

@(private = "file", require_results)
_read_next_token_loop :: proc "contextless" (l: ^Lexer) -> Token_Kind {
	bytes := l.bytes
	n := u32(len(bytes))

	for {
		if l.pos >= n {
			l.token_start = n
			return .Eof
		}

		b := bytes[l.pos]
		if b == ' ' {
			l.pos += 1
			if l.pos >= n {
				l.token_start = n
				return .Eof
			}
			b = bytes[l.pos]
		}

		if intrinsics.unlikely(l.opts.host_stops != {}) {
			if _is_host_stop_at(l, l.pos) {
				l.token_start = l.pos
				return .Host_Stop
			}
		}

		l.token_start = l.pos

		if single := SINGLE_BYTE_TOKENS[b]; single != .Eof {
			if intrinsics.unlikely(l.opts.host_stops != {}) {
				_update_host_brace_depth(l, single)
			}
			l.pos += 1
			return single
		}

		kind := BYTE_HANDLERS[b](l)
		if kind != .Skip {
			return kind
		}
	}
}

// --- SIMD whitespace & line-break scanners ---

@(private = "file", require_results)
_scan_spaces_tabs :: #force_inline proc "contextless" (bytes: []u8, start: u32) -> u32 #no_bounds_check {
	n := len(bytes)
	i := int(start)
	raw := raw_data(bytes)

	if i + 16 <= n {
		// Peel first 12 scalar bytes before SIMD so typical 2..12-space indentation never pays SIMD call overhead.
		peel_end := i + 12
		for i < peel_end {
			b := raw[i]
			if b != ' ' && b != '\t' {
				return u32(i)
			}
			i += 1
		}
		if i + 16 <= n {
			return _scan_spaces_tabs_simd(raw, i, n)
		}
	}

	for i < n {
		b := raw[i]
		if b != ' ' && b != '\t' {
			break
		}
		i += 1
	}
	return u32(i)
}

@(private = "file", require_results)
_scan_spaces_tabs_simd :: #force_no_inline proc "contextless" (raw: [^]u8, start, n: int) -> u32 #no_bounds_check {
	i := start
	v_sp := simd.u8x16(' ')
	v_tb := simd.u8x16('\t')
	for i + 16 <= n {
		chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
		ok := simd.lanes_eq(chunk, v_sp) | simd.lanes_eq(chunk, v_tb)
		bad := ~transmute(u16)simd.extract_msbs(ok)
		if bad != 0 {
			return u32(i + int(intrinsics.count_trailing_zeros(bad)))
		}
		i += 16
	}
	for i < n {
		b := raw[i]
		if b != ' ' && b != '\t' {
			break
		}
		i += 1
	}
	return u32(i)
}

@(private = "file", rodata, align = 64)
WS_NL_LUT := [256]bool{
	' '  = true,
	'\t' = true,
	'\r' = true,
	'\n' = true,
}

@(private = "file", require_results)
_scan_ws_and_newlines :: #force_inline proc "contextless" (bytes: []u8, start: u32) -> u32 #no_bounds_check {
	n := len(bytes)
	i := int(start)
	raw := raw_data(bytes)

	if i + 16 <= n {
		// Peel first 12 scalar bytes before SIMD so typical 2..12-space line indentation never pays SIMD call overhead.
		peel_end := i + 12
		for i < peel_end {
			if !WS_NL_LUT[raw[i]] {
				return u32(i)
			}
			i += 1
		}
		if i + 16 <= n {
			return _scan_ws_and_newlines_simd(raw, i, n)
		}
	}

	for i < n && WS_NL_LUT[raw[i]] {
		i += 1
	}
	return u32(i)
}

@(private = "file", require_results)
_scan_ws_and_newlines_simd :: #force_no_inline proc "contextless" (raw: [^]u8, start, n: int) -> u32 #no_bounds_check {
	i := start
	v_sp := simd.u8x16(' ')
	v_tb := simd.u8x16('\t')
	v_cr := simd.u8x16('\r')
	v_lf := simd.u8x16('\n')
	for i + 16 <= n {
		chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
		ok :=
			simd.lanes_eq(chunk, v_sp) |
			simd.lanes_eq(chunk, v_tb) |
			simd.lanes_eq(chunk, v_cr) |
			simd.lanes_eq(chunk, v_lf)
		bad := ~transmute(u16)simd.extract_msbs(ok)
		if bad != 0 {
			return u32(i + int(intrinsics.count_trailing_zeros(bad)))
		}
		i += 16
	}
	for i < n {
		b := raw[i]
		if b != ' ' && b != '\t' && b != '\r' && b != '\n' {
			break
		}
		i += 1
	}
	return u32(i)
}

// --- 12-entry Single-Byte Token LUT ---

@(private, rodata, align = 64)
SINGLE_BYTE_TOKENS := [256]Token_Kind{
	'(' = .L_Paren,
	')' = .R_Paren,
	';' = .Semicolon,
	',' = .Comma,
	':' = .Colon,
	'[' = .L_Brack,
	']' = .R_Brack,
	'{' = .L_Curly,
	'}' = .R_Curly,
	'~' = .Tilde,
	'@' = .At,
	'>' = .R_Angle,
}

// --- 256-entry Byte Handler & Token Handler jump tables ---

@(private)
Byte_Handler :: #type proc "contextless" (l: ^Lexer) -> Token_Kind

@(private = "file")
Token_Handler :: #type proc "contextless" (l: ^Lexer, pos: u32) -> Token

@(private, rodata)
BYTE_HANDLERS := [256]Byte_Handler{
	// 0x00..0x0F
	_bh_err, _bh_err, _bh_err, _bh_err, _bh_err, _bh_err, _bh_err, _bh_err,
	_bh_err, _bh_sps, _bh_lin, _bh_isp, _bh_isp, _bh_lin, _bh_err, _bh_err,
	// 0x10..0x1F
	_bh_err, _bh_err, _bh_err, _bh_err, _bh_err, _bh_err, _bh_err, _bh_err,
	_bh_err, _bh_err, _bh_err, _bh_err, _bh_err, _bh_err, _bh_err, _bh_err,
	// 0x20..0x2F: SP ! " # $ % & ' ( ) * + , - . /
	_bh_sps, _bh_exl, _bh_qod, _bh_has, _bh_idt, _bh_prc, _bh_amp, _bh_qos,
	_bh_err, _bh_err, _bh_atr, _bh_pls, _bh_err, _bh_min, _bh_prd, _bh_slh,
	// 0x30..0x3F: 0 1..9 : ; < = > ?
	_bh_zer, _bh_dig, _bh_dig, _bh_dig, _bh_dig, _bh_dig, _bh_dig, _bh_dig,
	_bh_dig, _bh_dig, _bh_err, _bh_err, _bh_lss, _bh_eql, _bh_err, _bh_qst,
	// 0x40..0x4F: @ A..O
	_bh_err, _bh_idt, _bh_idt, _bh_idt, _bh_idt, _bh_idt, _bh_idt, _bh_idt,
	_bh_idt, _bh_idt, _bh_idt, _bh_idt, _bh_idt, _bh_idt, _bh_idt, _bh_idt,
	// 0x50..0x5F: P..Z [ \ ] ^ _
	_bh_idt, _bh_idt, _bh_idt, _bh_idt, _bh_idt, _bh_idt, _bh_idt, _bh_idt,
	_bh_idt, _bh_idt, _bh_idt, _bh_err, _bh_esc, _bh_err, _bh_crt, _bh_idt,
	// 0x60..0x6F: ` a..o  (no keyword starts with h, j, q, x, z)
	_bh_tpl, _bh_kwd, _bh_kwd, _bh_kwd, _bh_kwd, _bh_kwd, _bh_kwd, _bh_kwd,
	_bh_idt, _bh_kwd, _bh_idt, _bh_kwd, _bh_kwd, _bh_kwd, _bh_kwd, _bh_kwd,
	// 0x70..0x7F: p..z { | } ~ DEL
	_bh_kwd, _bh_idt, _bh_kwd, _bh_kwd, _bh_kwd, _bh_kwd, _bh_kwd, _bh_kwd,
	_bh_idt, _bh_kwd, _bh_idt, _bh_err, _bh_pip, _bh_err, _bh_err, _bh_err,
	// 0x80..0xBF: invalid UTF-8 continuation bytes
	_bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8,
	_bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8,
	_bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8,
	_bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8,
	_bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8,
	_bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8,
	_bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8,
	_bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8,
	// 0xC0..0xCF: C0/C1 invalid, C2..CF valid 2-byte UTF-8 lead
	_bh_bad_utf8, _bh_bad_utf8, _bh_uni, _bh_uni, _bh_uni, _bh_uni, _bh_uni, _bh_uni,
	_bh_uni, _bh_uni, _bh_uni, _bh_uni, _bh_uni, _bh_uni, _bh_uni, _bh_uni,
	// 0xD0..0xDF
	_bh_uni, _bh_uni, _bh_uni, _bh_uni, _bh_uni, _bh_uni, _bh_uni, _bh_uni,
	_bh_uni, _bh_uni, _bh_uni, _bh_uni, _bh_uni, _bh_uni, _bh_uni, _bh_uni,
	// 0xE0..0xEF
	_bh_uni, _bh_uni, _bh_uni, _bh_uni, _bh_uni, _bh_uni, _bh_uni, _bh_uni,
	_bh_uni, _bh_uni, _bh_uni, _bh_uni, _bh_uni, _bh_uni, _bh_uni, _bh_uni,
	// 0xF0..0xFF: F0..F4 valid 4-byte UTF-8 lead, F5..FF invalid
	_bh_uni, _bh_uni, _bh_uni, _bh_uni, _bh_uni, _bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8,
	_bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8, _bh_bad_utf8,
}

@(private = "file", rodata)
TOKEN_HANDLERS := [256]Token_Handler{
	// 0x00..0x0F
	_th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen,
	_th_gen, _th_sps, _th_lin, _th_gen, _th_gen, _th_lin, _th_gen, _th_gen,
	// 0x10..0x1F
	_th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen,
	_th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen,
	// 0x20..0x2F: SP ! " # $ % & ' ( ) * + , - . /
	_th_sps, _th_exl, _th_qod, _th_gen, _th_idt, _th_prc, _th_amp, _th_qos,
	_th_gen, _th_gen, _th_atr, _th_pls, _th_gen, _th_min, _th_prd, _th_slh,
	// 0x30..0x3F: 0 1..9 : ; < = > ?
	_th_zer, _th_dig, _th_dig, _th_dig, _th_dig, _th_dig, _th_dig, _th_dig,
	_th_dig, _th_dig, _th_gen, _th_gen, _th_lss, _th_eql, _th_gen, _th_qst,
	// 0x40..0x4F: @ A..O
	_th_gen, _th_idt, _th_idt, _th_idt, _th_idt, _th_idt, _th_idt, _th_idt,
	_th_idt, _th_idt, _th_idt, _th_idt, _th_idt, _th_idt, _th_idt, _th_idt,
	// 0x50..0x5F: P..Z [ \ ] ^ _
	_th_idt, _th_idt, _th_idt, _th_idt, _th_idt, _th_idt, _th_idt, _th_idt,
	_th_idt, _th_idt, _th_idt, _th_gen, _th_gen, _th_gen, _th_crt, _th_idt,
	// 0x60..0x6F: ` a..o
	_th_tpl, _th_kwd, _th_kwd, _th_kwd, _th_kwd, _th_kwd, _th_kwd, _th_kwd,
	_th_idt, _th_kwd, _th_idt, _th_kwd, _th_kwd, _th_kwd, _th_kwd, _th_kwd,
	// 0x70..0x7F: p..z { | } ~ DEL
	_th_kwd, _th_idt, _th_kwd, _th_kwd, _th_kwd, _th_kwd, _th_kwd, _th_kwd,
	_th_idt, _th_kwd, _th_idt, _th_gen, _th_pip, _th_gen, _th_gen, _th_gen,
	// 0x80..0xFF
	_th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen,
	_th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen,
	_th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen,
	_th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen,
	_th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen,
	_th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen,
	_th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen,
	_th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen,
	_th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen,
	_th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen,
	_th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen,
	_th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen,
	_th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen,
	_th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen,
	_th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen,
	_th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen, _th_gen,
}

// --- Fast Token Handlers (zero trivia seen except at most 1 space) ---

@(private = "file")
_th_gen :: proc "contextless" (l: ^Lexer, pos: u32) -> Token {
	l.token_start = pos
	kind := BYTE_HANDLERS[l.bytes[pos]](l)
	if kind == .Skip {
		kind = _read_next_token_loop(l)
	}
	return _finish_next_inner(l, kind, .Push)
}

@(private = "file")
_th_sps :: proc "contextless" (l: ^Lexer, pos: u32) -> Token #no_bounds_check {
	bytes := l.bytes
	next_pos := _scan_spaces_tabs(bytes, pos + 1)
	n := u32(len(bytes))
	if intrinsics.unlikely(next_pos >= n) {
		l.pos = n
		l.token_start = n
		return _finish_fresh_token(l, .Eof, n, n)
	}

	b := raw_data(bytes)[next_pos]
	if intrinsics.unlikely(l.opts.host_stops != {}) {
		return _next_token_with_host_stops(l, next_pos, b)
	}

	if single := SINGLE_BYTE_TOKENS[b]; single != .Eof {
		end := next_pos + 1
		l.pos = end
		return _finish_fresh_token(l, single, next_pos, end)
	}

	l.pos = next_pos
	return TOKEN_HANDLERS[b](l, next_pos)
}

@(private = "file", cold, require_results)
_th_slh_comment_slow :: #force_no_inline proc "contextless" (l: ^Lexer, pos: u32, after: u32, is_line: bool) -> Token {
	l.token_start = pos
	l.pos = after + 1
	if is_line {
		_ = _skip_single_line_comment(l, .Line)
		kind := _read_next_token_loop(l)
		return _finish_next_inner(l, kind, .Push)
	}
	kind := _skip_block_comment(l)
	if kind == .Skip {
		kind = _read_next_token_loop(l)
	}
	return _finish_next_inner(l, kind, .Push)
}

@(private = "file")
_th_slh :: proc "contextless" (l: ^Lexer, pos: u32) -> Token #no_bounds_check {
	after := pos + 1
	bytes := l.bytes
	n := u32(len(bytes))
	if intrinsics.likely(after < n) {
		nb := raw_data(bytes)[after]
		if nb == '/' {
			return _th_slh_comment_slow(l, pos, after, true)
		}
		if nb == '*' {
			return _th_slh_comment_slow(l, pos, after, false)
		}
		if nb == '=' {
			end := after + 1
			l.pos = end
			return _finish_fresh_token(l, .Slash_Eq, pos, end)
		}
	}
	l.pos = after
	return _finish_fresh_token(l, .Slash, pos, after)
}

@(private = "file")
_th_tpl :: proc "contextless" (l: ^Lexer, pos: u32) -> Token {
	l.token_start = pos
	l.pos = pos + 1
	kind := _read_template_literal(l, .Template_Head, .No_Sub_Template)
	pending := l.pending
	if intrinsics.unlikely(pending != {}) {
		l.pending = {}
	}
	return _finish_fresh_token_flags(l, kind, pos, l.pos, pending_to_token_flags(pending))
}

@(private = "file", cold, require_results)
_th_idt_slow :: #force_no_inline proc "contextless" (l: ^Lexer, pos: u32) -> Token {
	l.token_start = pos
	l.pos = pos
	kind := _read_ascii_ident(l, false)
	return _finish_next_inner(l, kind, .Push)
}

@(private = "file", cold, require_results)
_th_kwd_slow :: #force_no_inline proc "contextless" (l: ^Lexer, pos: u32) -> Token {
	l.token_start = pos
	l.pos = pos
	kind := _read_ascii_ident(l, true)
	return _finish_next_inner(l, kind, .Push)
}

@(private = "file", require_results)
_th_lin_slow :: #force_no_inline proc "contextless" (l: ^Lexer, next_pos: u32) -> Token {
	l.pos = next_pos
	l.pending = PENDING_AFTER_LINE_BREAK
	kind := _read_next_token_loop(l)
	return _finish_next_inner(l, kind, .Push)
}

@(private = "file")
_th_idt :: proc "contextless" (l: ^Lexer, pos: u32) -> Token #no_bounds_check {
	bytes := l.bytes
	end := _scan_ascii_id_continue(bytes, pos + 1)
	if end < u32(len(bytes)) {
		next := raw_data(bytes)[end]
		if intrinsics.unlikely(next >= 0x80 || next == '\\') {
			return _th_idt_slow(l, pos)
		}
	}
	l.pos = end
	return _finish_fresh_token(l, .Ident, pos, end)
}

@(private = "file")
_th_kwd :: proc "contextless" (l: ^Lexer, pos: u32) -> Token #no_bounds_check {
	bytes := l.bytes
	end := _scan_ascii_id_continue(bytes, pos + 1)
	if end < u32(len(bytes)) {
		next := raw_data(bytes)[end]
		if intrinsics.unlikely(next >= 0x80 || next == '\\') {
			return _th_kwd_slow(l, pos)
		}
	}
	l.pos = end
	kind := match_keyword(bytes[pos:end])
	return _finish_fresh_token(l, kind, pos, end)
}

@(private = "file")
_th_lin :: proc "contextless" (l: ^Lexer, pos: u32) -> Token #no_bounds_check {
	bytes := l.bytes
	next_pos := _scan_ws_and_newlines(bytes, pos + 1)
	n := u32(len(bytes))
	if intrinsics.unlikely(next_pos >= n) {
		l.pos = n
		return _finish_fresh_token_on_new_line(l, .Eof, n, n)
	}

	raw := raw_data(bytes)
	b := raw[next_pos]

	if intrinsics.unlikely(l.opts.host_stops != {}) {
		if _is_host_stop_at(l, next_pos) {
			l.pos = next_pos
			return _finish_fresh_token_on_new_line(l, .Host_Stop, next_pos, next_pos)
		}
		if single := SINGLE_BYTE_TOKENS[b]; single != .Eof {
			_update_host_brace_depth(l, single)
			end := next_pos + 1
			l.pos = end
			return _finish_fresh_token_on_new_line(l, single, next_pos, end)
		}
	} else if single := SINGLE_BYTE_TOKENS[b]; single != .Eof {
		end := next_pos + 1
		l.pos = end
		return _finish_fresh_token_on_new_line(l, single, next_pos, end)
	}

	if (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') || b == '_' || b == '$' {
		end := _scan_ascii_id_continue(bytes, next_pos + 1)
		if end >= n || (raw[end] < 0x80 && raw[end] != '\\') {
			l.pos = end
			kind := match_keyword(bytes[next_pos:end]) if (b >= 'a' && b <= 'z') else Token_Kind.Ident
			return _finish_fresh_token_on_new_line(l, kind, next_pos, end)
		}
	}

	return _th_lin_slow(l, next_pos)
}

@(private = "file", cold, require_results)
_th_zer_slow :: #force_no_inline proc "contextless" (l: ^Lexer, pos: u32, after: u32) -> Token {
	l.token_start = pos
	l.pos = after
	kind := _read_zero(l)
	pending := l.pending
	if intrinsics.unlikely(pending != {}) {
		l.pending = {}
	}
	return _finish_fresh_token_flags(l, kind, pos, l.pos, pending_to_token_flags(pending))
}

@(private = "file")
_th_zer :: proc "contextless" (l: ^Lexer, pos: u32) -> Token #no_bounds_check {
	after := pos + 1
	bytes := l.bytes
	n := u32(len(bytes))
	if intrinsics.likely(after >= n || ENDS_DECIMAL_INTEGER[raw_data(bytes)[after]]) {
		l.pos = after
		return _finish_fresh_token(l, .Decimal, pos, after)
	}
	return _th_zer_slow(l, pos, after)
}

@(private = "file", cold, require_results)
_th_dig_slow :: #force_no_inline proc "contextless" (l: ^Lexer, pos: u32, end: u32) -> Token {
	kind := _read_decimal_from(l, pos, end)
	pending := l.pending
	if intrinsics.unlikely(pending != {}) {
		l.pending = {}
	}
	return _finish_fresh_token_flags(l, kind, pos, l.pos, pending_to_token_flags(pending))
}

@(private = "file")
_th_dig :: proc "contextless" (l: ^Lexer, pos: u32) -> Token #no_bounds_check {
	bytes := l.bytes
	raw := raw_data(bytes)
	n := u32(len(bytes))
	end := pos + 1
	for end < n {
		b := raw[end]
		if b >= '0' && b <= '9' {
			end += 1
		} else {
			break
		}
	}
	if intrinsics.likely(end >= n || ENDS_DECIMAL_INTEGER[raw[end]]) {
		l.pos = end
		return _finish_fresh_token(l, .Decimal, pos, end)
	}
	return _th_dig_slow(l, pos, end)
}

@(private = "file")
_th_prd :: proc "contextless" (l: ^Lexer, pos: u32) -> Token #no_bounds_check {
	after := pos + 1
	bytes := l.bytes
	if after < u32(len(bytes)) {
		nb := raw_data(bytes)[after]
		if nb == '.' || (nb >= '0' && nb <= '9') {
			return _th_gen(l, pos)
		}
	}
	l.pos = after
	return _finish_fresh_token(l, .Dot, pos, after)
}

@(private = "file")
_th_eql :: proc "contextless" (l: ^Lexer, pos: u32) -> Token #no_bounds_check {
	after := pos + 1
	bytes := l.bytes
	if after < u32(len(bytes)) {
		nb := raw_data(bytes)[after]
		if nb == '=' || nb == '>' {
			kind := _lex_eql_inline(l)
			return _finish_fresh_token(l, kind, pos, l.pos)
		}
	}
	l.pos = after
	return _finish_fresh_token(l, .Eq, pos, after)
}

@(private = "file")
_th_lss :: proc "contextless" (l: ^Lexer, pos: u32) -> Token #no_bounds_check {
	after := pos + 1
	bytes := l.bytes
	n := u32(len(bytes))
	if after < n {
		raw := raw_data(bytes)
		nb := raw[after]
		if nb == '=' {
			end := after + 1
			l.pos = end
			return _finish_fresh_token(l, .Lt_Eq, pos, end)
		}
		if nb == '<' {
			end := after + 1
			if end < n && raw[end] == '=' {
				end += 1
				l.pos = end
				return _finish_fresh_token(l, .Shift_Left_Eq, pos, end)
			}
			l.pos = end
			return _finish_fresh_token(l, .Shift_Left, pos, end)
		}
		if nb == '!' {
			return _th_gen(l, pos)
		}
	}
	l.pos = after
	return _finish_fresh_token(l, .L_Angle, pos, after)
}

@(private = "file")
_th_min :: proc "contextless" (l: ^Lexer, pos: u32) -> Token #no_bounds_check {
	after := pos + 1
	bytes := l.bytes
	if after < u32(len(bytes)) {
		nb := raw_data(bytes)[after]
		if nb == '=' {
			end := after + 1
			l.pos = end
			return _finish_fresh_token(l, .Minus_Eq, pos, end)
		}
		if nb == '-' {
			// Entered from next_token with l.pending == {} (not on new line), so `-->` cannot be HTML close comment.
			end := after + 1
			l.pos = end
			return _finish_fresh_token(l, .Minus2, pos, end)
		}
	}
	l.pos = after
	return _finish_fresh_token(l, .Minus, pos, after)
}

@(private = "file")
_th_qod :: proc "contextless" (l: ^Lexer, pos: u32) -> Token #no_bounds_check {
	l.token_start = pos
	kind := _read_string_literal(l, '"')
	pending := l.pending
	if intrinsics.unlikely(pending != {}) {
		l.pending = {}
	}
	return _finish_fresh_token_flags(l, kind, pos, l.pos, pending_to_token_flags(pending))
}

@(private = "file")
_th_qos :: proc "contextless" (l: ^Lexer, pos: u32) -> Token #no_bounds_check {
	l.token_start = pos
	kind := _read_string_literal(l, '\'')
	pending := l.pending
	if intrinsics.unlikely(pending != {}) {
		l.pending = {}
	}
	return _finish_fresh_token_flags(l, kind, pos, l.pos, pending_to_token_flags(pending))
}

@(private = "file", require_results)
_lex_exl_inline :: #force_inline proc "contextless" (l: ^Lexer) -> Token_Kind {
	l.pos += 1
	if _next_byte_eq(l, '=') {
		if _next_byte_eq(l, '=') {
			return .Neq2
		}
		return .Neq
	}
	return .Bang
}

@(private = "file", require_results)
_lex_prc_inline :: #force_inline proc "contextless" (l: ^Lexer) -> Token_Kind {
	l.pos += 1
	return .Percent_Eq if _next_byte_eq(l, '=') else .Percent
}

@(private = "file", require_results)
_lex_amp_inline :: #force_inline proc "contextless" (l: ^Lexer) -> Token_Kind {
	l.pos += 1
	if _next_byte_eq(l, '&') {
		return .Amp2_Eq if _next_byte_eq(l, '=') else .Amp2
	}
	return .Amp_Eq if _next_byte_eq(l, '=') else .Amp
}

@(private = "file", require_results)
_lex_atr_inline :: #force_inline proc "contextless" (l: ^Lexer) -> Token_Kind {
	l.pos += 1
	if _next_byte_eq(l, '*') {
		return .Star2_Eq if _next_byte_eq(l, '=') else .Star2
	}
	return .Star_Eq if _next_byte_eq(l, '=') else .Star
}

@(private = "file", require_results)
_lex_pls_inline :: #force_inline proc "contextless" (l: ^Lexer) -> Token_Kind {
	l.pos += 1
	if _next_byte_eq(l, '+') {
		return .Plus2
	}
	return .Plus_Eq if _next_byte_eq(l, '=') else .Plus
}

@(private = "file", require_results)
_lex_eql_inline :: #force_inline proc "contextless" (l: ^Lexer) -> Token_Kind {
	l.pos += 1
	if _next_byte_eq(l, '=') {
		return .Eq3 if _next_byte_eq(l, '=') else .Eq2
	}
	if _next_byte_eq(l, '>') {
		return .Arrow
	}
	return .Eq
}

@(private = "file", require_results)
_lex_qst_inline :: #force_inline proc "contextless" (l: ^Lexer) -> Token_Kind {
	l.pos += 1
	b, ok := _peek_byte(l)
	if !ok {
		return .Question
	}
	if b == '?' {
		l.pos += 1
		return .Question2_Eq if _next_byte_eq(l, '=') else .Question2
	}
	if b == '.' {
		// `?.1` must lex as `?` followed by `.1` (not `?.` + `1`).
		if b1, ok1 := _peek_byte_at(l, 1); !ok1 || b1 < '0' || b1 > '9' {
			l.pos += 1
			return .Question_Dot
		}
	}
	return .Question
}

@(private = "file", require_results)
_lex_crt_inline :: #force_inline proc "contextless" (l: ^Lexer) -> Token_Kind {
	l.pos += 1
	return .Caret_Eq if _next_byte_eq(l, '=') else .Caret
}

@(private = "file", require_results)
_lex_pip_inline :: #force_inline proc "contextless" (l: ^Lexer) -> Token_Kind {
	l.pos += 1
	if _next_byte_eq(l, '|') {
		return .Pipe2_Eq if _next_byte_eq(l, '=') else .Pipe2
	}
	return .Pipe_Eq if _next_byte_eq(l, '=') else .Pipe
}

@(private = "file")
_th_exl :: proc "contextless" (l: ^Lexer, pos: u32) -> Token {
	kind := _lex_exl_inline(l)
	return _finish_fresh_token(l, kind, pos, l.pos)
}

@(private = "file")
_th_prc :: proc "contextless" (l: ^Lexer, pos: u32) -> Token {
	kind := _lex_prc_inline(l)
	return _finish_fresh_token(l, kind, pos, l.pos)
}

@(private = "file")
_th_amp :: proc "contextless" (l: ^Lexer, pos: u32) -> Token {
	kind := _lex_amp_inline(l)
	return _finish_fresh_token(l, kind, pos, l.pos)
}

@(private = "file")
_th_atr :: proc "contextless" (l: ^Lexer, pos: u32) -> Token {
	kind := _lex_atr_inline(l)
	return _finish_fresh_token(l, kind, pos, l.pos)
}

@(private = "file")
_th_pls :: proc "contextless" (l: ^Lexer, pos: u32) -> Token {
	kind := _lex_pls_inline(l)
	return _finish_fresh_token(l, kind, pos, l.pos)
}

@(private = "file")
_th_qst :: proc "contextless" (l: ^Lexer, pos: u32) -> Token {
	kind := _lex_qst_inline(l)
	return _finish_fresh_token(l, kind, pos, l.pos)
}

@(private = "file")
_th_crt :: proc "contextless" (l: ^Lexer, pos: u32) -> Token {
	kind := _lex_crt_inline(l)
	return _finish_fresh_token(l, kind, pos, l.pos)
}

@(private = "file")
_th_pip :: proc "contextless" (l: ^Lexer, pos: u32) -> Token {
	kind := _lex_pip_inline(l)
	return _finish_fresh_token(l, kind, pos, l.pos)
}

// --- Byte Handlers (used after trivia/comments/start-of-file and by complex token handlers) ---

@(private = "file")
_bh_err :: proc "contextless" (l: ^Lexer) -> Token_Kind {
	l.pos += 1
	_emit_error(l, diag.DIAG_L_UNEXPECTED_CHAR, "unexpected_char", l.token_start, l.pos)
	return .Undetermined
}

@(private = "file")
_bh_bad_utf8 :: proc "contextless" (l: ^Lexer) -> Token_Kind {
	l.pos += 1
	_emit_error(l, diag.DIAG_L_UNEXPECTED_CHAR, "invalid_utf8_byte", l.token_start, l.pos)
	return .Undetermined
}

@(private = "file")
_bh_sps :: proc "contextless" (l: ^Lexer) -> Token_Kind {
	l.pos = _scan_spaces_tabs(l.bytes, l.pos + 1)
	return .Skip
}

@(private = "file")
_bh_isp :: proc "contextless" (l: ^Lexer) -> Token_Kind {
	l.pos += 1
	trivia_add_irregular_whitespace(&l.trivia, l.token_start + l.base_offset, l.pos + l.base_offset)
	return .Skip
}

@(private = "file")
_bh_lin :: proc "contextless" (l: ^Lexer) -> Token_Kind {
	l.pos += 1
	l.pending += {.On_New_Line}
	trivia_handle_newline(&l.trivia, &l.pending)
	l.pos = _scan_ws_and_newlines(l.bytes, l.pos)
	return .Skip
}

@(private = "file")
_bh_exl :: proc "contextless" (l: ^Lexer) -> Token_Kind {
	return _lex_exl_inline(l)
}

@(private = "file")
_bh_qod :: proc "contextless" (l: ^Lexer) -> Token_Kind {
	return _read_string_literal(l, '"')
}

@(private = "file")
_bh_qos :: proc "contextless" (l: ^Lexer) -> Token_Kind {
	return _read_string_literal(l, '\'')
}

@(private = "file")
_bh_has :: proc "contextless" (l: ^Lexer) -> Token_Kind {
	l.pos += 1
	return _read_private_ident(l)
}

@(private = "file")
_bh_idt :: proc "contextless" (l: ^Lexer) -> Token_Kind {
	return _read_ascii_ident(l, false)
}

@(private = "file")
_bh_kwd :: proc "contextless" (l: ^Lexer) -> Token_Kind {
	return _read_ascii_ident(l, true)
}

@(private = "file")
_bh_prc :: proc "contextless" (l: ^Lexer) -> Token_Kind {
	return _lex_prc_inline(l)
}

@(private = "file")
_bh_amp :: proc "contextless" (l: ^Lexer) -> Token_Kind {
	return _lex_amp_inline(l)
}

@(private = "file")
_bh_atr :: proc "contextless" (l: ^Lexer) -> Token_Kind {
	return _lex_atr_inline(l)
}

@(private = "file")
_bh_pls :: proc "contextless" (l: ^Lexer) -> Token_Kind {
	return _lex_pls_inline(l)
}

@(private = "file")
_bh_min :: proc "contextless" (l: ^Lexer) -> Token_Kind {
	l.pos += 1
	if _next_byte_eq(l, '-') {
		// Annex B.1.1 SingleLineHTMLCloseComment `-->` (allowed at line start outside explicit Module).
		is_module := l.sf != nil && source.descriptor_is_module(l.sf.desc)
		if (.On_New_Line in l.pending) && !is_module && _next_byte_eq(l, '>') {
			if l.sf != nil && l.sf.desc.module_kind == .Unambiguous {
				_defer_module_error(l, diag.DIAG_L_UNEXPECTED_CHAR, "html_comment_in_module", l.token_start, l.token_start + 3)
			}
			return _skip_single_line_comment(l, .Html_Close)
		}
		return .Minus2
	}
	return .Minus_Eq if _next_byte_eq(l, '=') else .Minus
}

@(private = "file")
_bh_prd :: proc "contextless" (l: ^Lexer) -> Token_Kind {
	l.pos += 1
	b0, ok0 := _peek_byte(l)
	if !ok0 {
		return .Dot
	}
	if b0 == '.' {
		if b1, ok1 := _peek_byte_at(l, 1); ok1 && b1 == '.' {
			l.pos += 2
			return .Dot3
		}
		return .Dot
	}
	if b0 >= '0' && b0 <= '9' {
		return _read_decimal_after_dot(l)
	}
	return .Dot
}

@(private = "file")
_bh_slh :: proc "contextless" (l: ^Lexer) -> Token_Kind {
	l.pos += 1
	b, ok := _peek_byte(l)
	if ok {
		if b == '/' {
			l.pos += 1
			return _skip_single_line_comment(l, .Line)
		}
		if b == '*' {
			l.pos += 1
			return _skip_block_comment(l)
		}
		if b == '=' {
			l.pos += 1
			return .Slash_Eq
		}
	}
	return .Slash
}

@(private = "file")
_bh_zer :: proc "contextless" (l: ^Lexer) -> Token_Kind {
	l.pos += 1
	return _read_zero(l)
}

@(private = "file")
_bh_dig :: proc "contextless" (l: ^Lexer) -> Token_Kind {
	l.pos += 1
	return _read_decimal(l)
}

@(private = "file")
_bh_lss :: proc "contextless" (l: ^Lexer) -> Token_Kind {
	l.pos += 1
	b, ok := _peek_byte(l)
	if !ok {
		return .L_Angle
	}
	if b == '<' {
		l.pos += 1
		return .Shift_Left_Eq if _next_byte_eq(l, '=') else .Shift_Left
	}
	if b == '=' {
		l.pos += 1
		return .Lt_Eq
	}
	if b == '!' &&
		l.pos + 2 < u32(len(l.bytes)) &&
		l.bytes[l.pos + 1] == '-' &&
		l.bytes[l.pos + 2] == '-' {
		is_module := l.sf != nil && source.descriptor_is_module(l.sf.desc)
		if is_module {
			if .On_New_Line in l.pending {
				_emit_error(l, diag.DIAG_L_UNEXPECTED_CHAR, "html_comment_in_module", l.token_start, l.token_start + 4)
				l.pos += 3
				return _skip_single_line_comment(l, .Html_Open)
			}
			// Mid-line `foo <!--bar` in module mode parses as `<`, `!`, `--`, `bar`.
			return .L_Angle
		}
		if l.sf != nil && l.sf.desc.module_kind == .Unambiguous {
			_defer_module_error(l, diag.DIAG_L_UNEXPECTED_CHAR, "html_comment_in_module", l.token_start, l.token_start + 4)
		}
		l.pos += 3
		return _skip_single_line_comment(l, .Html_Open)
	}
	return .L_Angle
}

@(private = "file")
_bh_eql :: proc "contextless" (l: ^Lexer) -> Token_Kind {
	return _lex_eql_inline(l)
}

@(private = "file")
_bh_qst :: proc "contextless" (l: ^Lexer) -> Token_Kind {
	return _lex_qst_inline(l)
}

@(private = "file")
_bh_esc :: proc "contextless" (l: ^Lexer) -> Token_Kind {
	return _read_ident_backslash(l)
}

@(private = "file")
_bh_crt :: proc "contextless" (l: ^Lexer) -> Token_Kind {
	return _lex_crt_inline(l)
}

@(private = "file")
_bh_tpl :: proc "contextless" (l: ^Lexer) -> Token_Kind {
	l.pos += 1
	return _read_template_literal(l, .Template_Head, .No_Sub_Template)
}

@(private = "file")
_bh_pip :: proc "contextless" (l: ^Lexer) -> Token_Kind {
	return _lex_pip_inline(l)
}

@(private = "file")
_bh_uni :: proc "contextless" (l: ^Lexer) -> Token_Kind {
	return _read_unicode_char(l)
}

@(private = "file", rodata)
_SKIP_CURLY_LUT := [256]u8{
	'{'  = 1,
	'}'  = 2,
	'\'' = 3,
	'"'  = 4,
	'`'  = 5,
	'/'  = 6,
}

// Fast spec-accurate brace-balanced body scanner for lazy `.d.ts` interface/type-literal skipping.
// Scans from local byte offset `start_pos` (immediately after opening `{`) to its matching `}`,
// skipping strings (`'...'`, `"..."`), template literals (including nested `${...}`), and comments
// (`//...`, `/*...*/`). On success advances `l.pos` past the closing `}` and returns the host byte
// end offset, whether the body contained only whitespace/comments, and `ok = true`.
// On unbalanced input or excessive template nesting, leaves `l` untouched and returns `ok = false`.
@(require_results)
skip_balanced_curly_body_from :: proc "contextless" (
	l: ^Lexer,
	start_pos: u32,
) -> (
	close_end_host: u32,
	is_empty: bool,
	ok: bool,
) #no_bounds_check {
	bytes := l.bytes
	n := u32(len(bytes))
	if start_pos >= n {
		return 0, false, false
	}
	raw := raw_data(bytes)

	// Fast empty `{}` check (most common empty interface / empty type literal).
	if raw[start_pos] == '}' {
		end := start_pos + 1
		l.pos = end
		l.token_start = start_pos
		l.pending = {}
		return l.base_offset + end, true, true
	}

	// Skip leading whitespace/comments to detect `{ /* comment */ }` cleanly without slowing main loop.
	i := start_pos
	for i < n {
		b := raw[i]
		if b == ' ' || b == '\t' || b == '\r' || b == '\n' {
			i += 1
			continue
		}
		if b == '/' && i + 1 < n {
			nb := raw[i + 1]
			if nb == '/' {
				i += 2
				for i < n && raw[i] != '\n' {
					i += 1
				}
				continue
			}
			if nb == '*' {
				i += 2
				closed := false
				for i + 1 < n {
					if raw[i] == '*' && raw[i + 1] == '/' {
						i += 2
						closed = true
						break
					}
					i += 1
				}
				if !closed {
					return 0, false, false
				}
				continue
			}
		}
		break
	}
	if i >= n {
		return 0, false, false
	}
	if raw[i] == '}' {
		end := i + 1
		l.pos = end
		l.token_start = i
		l.pending = {}
		return l.base_offset + end, true, true
	}

	// Main tight SIMD + LUT-driven scan for non-empty balanced `{ ... }` body.
	depth: u32 = 1
	tmpl_depths: [32]u32 = ---
	tmpl_sp := 0
	in_template := false

	V_LCURLY :: simd.u8x16{'{', '{', '{', '{', '{', '{', '{', '{', '{', '{', '{', '{', '{', '{', '{', '{'}
	V_RCURLY :: simd.u8x16{'}', '}', '}', '}', '}', '}', '}', '}', '}', '}', '}', '}', '}', '}', '}', '}'}
	V_SQUOTE :: simd.u8x16{'\'', '\'', '\'', '\'', '\'', '\'', '\'', '\'', '\'', '\'', '\'', '\'', '\'', '\'', '\'', '\''}
	V_DQUOTE :: simd.u8x16{'"', '"', '"', '"', '"', '"', '"', '"', '"', '"', '"', '"', '"', '"', '"', '"'}
	V_BTICK  :: simd.u8x16{'`', '`', '`', '`', '`', '`', '`', '`', '`', '`', '`', '`', '`', '`', '`', '`'}
	V_SLASH  :: simd.u8x16{'/', '/', '/', '/', '/', '/', '/', '/', '/', '/', '/', '/', '/', '/', '/', '/'}
	V_STAR   :: simd.u8x16{'*', '*', '*', '*', '*', '*', '*', '*', '*', '*', '*', '*', '*', '*', '*', '*'}
	V_NL     :: simd.u8x16{'\n', '\n', '\n', '\n', '\n', '\n', '\n', '\n', '\n', '\n', '\n', '\n', '\n', '\n', '\n', '\n'}

	for i < n {
		if in_template {
			b := raw[i]
			if b == '\\' {
				i += 2
				continue
			}
			if b == '`' {
				in_template = false
				i += 1
				continue
			}
			if b == '$' && i + 1 < n && raw[i + 1] == '{' {
				if tmpl_sp >= len(tmpl_depths) {
					return 0, false, false
				}
				depth += 1
				tmpl_depths[tmpl_sp] = depth
				tmpl_sp += 1
				in_template = false
				i += 2
				continue
			}
			i += 1
			continue
		}

		// Inner hot SIMD loop: skip 16 bytes at a time until any `{`, `}`, `'`, `"`, `` ` ``, or `/`.
		for i + 16 <= n {
			chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
			hit := simd.lanes_eq(chunk, V_LCURLY) |
			       simd.lanes_eq(chunk, V_RCURLY) |
			       simd.lanes_eq(chunk, V_SQUOTE) |
			       simd.lanes_eq(chunk, V_DQUOTE) |
			       simd.lanes_eq(chunk, V_BTICK) |
			       simd.lanes_eq(chunk, V_SLASH)
			if simd.reduce_or(hit) != 0 {
				break
			}
			i += 16
		}
		for i < n && _SKIP_CURLY_LUT[raw[i]] == 0 {
			i += 1
		}
		if i >= n {
			return 0, false, false
		}

		switch _SKIP_CURLY_LUT[raw[i]] {
		case 1: // `{`
			depth += 1
			i += 1
		case 2: // `}`
			if tmpl_sp > 0 && depth == tmpl_depths[tmpl_sp - 1] {
				tmpl_sp -= 1
				depth -= 1
				in_template = true
				i += 1
			} else {
				depth -= 1
				if depth == 0 {
					end := i + 1
					l.pos = end
					l.token_start = i
					l.pending = {}
					return l.base_offset + end, false, true
				}
				i += 1
			}
		case 3, 4: // `'` or `"`
			quote := raw[i]
			i += 1
			for i < n {
				sb := raw[i]
				if sb == '\\' {
					i += 2
					continue
				}
				if sb == quote {
					i += 1
					break
				}
				if sb == '\n' || sb == '\r' {
					return 0, false, false
				}
				i += 1
			}
		case 5: // `` ` ``
			in_template = true
			i += 1
		case 6: // `/`
			if i + 1 < n {
				nb := raw[i + 1]
				if nb == '/' {
					i += 2
					for i + 16 <= n {
						chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
						if simd.reduce_or(simd.lanes_eq(chunk, V_NL)) != 0 {
							break
						}
						i += 16
					}
					for i < n && raw[i] != '\n' {
						i += 1
					}
					continue
				}
				if nb == '*' {
					i += 2
					closed := false
					for i + 1 < n {
						for i + 17 < n {
							chunk := intrinsics.unaligned_load((^simd.u8x16)(raw[i:]))
							if simd.reduce_or(simd.lanes_eq(chunk, V_STAR)) != 0 {
								break
							}
							i += 16
						}
						if i + 1 < n && raw[i] == '*' && raw[i + 1] == '/' {
							i += 2
							closed = true
							break
						}
						i += 1
					}
					if !closed {
						return 0, false, false
					}
					continue
				}
			}
			i += 1
		}
	}

	return 0, false, false
}
