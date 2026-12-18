#+vet explicit-allocators
package css_parser

import "base:intrinsics"
import "core:mem"
import "mimir:arena"
import "mimir:diag"
import sp "mimir:span"
import css_ast "mimir_css:ast"
import css_lexer "mimir_css:lexer"
import css_syntax "mimir_css:syntax"

// Immutable 256-byte zeroed unwind sink returned by alloc_node ONLY after p.oom_hit is set so
// in-flight recursive frames can unwind without nil dereferences; never written to and never escapes parse.
@(private = "file", rodata)
_OOM_ZERO_SINK := [32]u64{}

#assert(size_of(_OOM_ZERO_SINK) == 256 && align_of(_OOM_ZERO_SINK) == 8)

// Stack-backed list buffer for common short AST lists (<= N items: zero intermediate arena allocations;
// > N items spills seamlessly into an arena-backed [dynamic]T with OOM checking).
@(private)
Small_Buf :: struct($T: typeid, $N: int = 8) {
	len:      int,
	spilled:  bool,
	overflow: [dynamic]T,
	inline:   [N]T,
}

@(private)
small_buf_init :: #force_inline proc "contextless" (b: ^Small_Buf($T, $N)) {
	b.len = 0
	b.spilled = false
	b.overflow = {}
}

@(private)
small_buf_push :: #force_inline proc(p: ^Parser, b: ^Small_Buf($T, $N), item: T) {
	if intrinsics.unlikely(p.oom_hit) {
		return
	}
	if intrinsics.likely(!b.spilled) {
		if intrinsics.likely(b.len < N) {
			b.inline[b.len] = item
			b.len += 1
			return
		}
		_small_buf_spill(p, b, item)
		return
	}
	if _, err := append(&b.overflow, item); err != .None {
		handle_oom(p)
	}
}

@(private = "file", cold)
_small_buf_spill :: proc(p: ^Parser, b: ^Small_Buf($T, $N), item: T) {
	ov, err := make([dynamic]T, 0, max(N * 2, 8), p.alloc)
	if err != .None {
		handle_oom(p)
		return
	}
	if _, app_err := append(&ov, ..b.inline[:b.len]); app_err != .None {
		handle_oom(p)
		return
	}
	if _, app_err := append(&ov, item); app_err != .None {
		handle_oom(p)
		return
	}
	b.overflow = ov
	b.spilled = true
}

@(private, require_results)
small_buf_len :: #force_inline proc "contextless" (b: ^Small_Buf($T, $N)) -> int {
	if intrinsics.unlikely(b.spilled) {
		return len(b.overflow)
	}
	return b.len
}

@(private, require_results)
small_buf_slice :: #force_inline proc "contextless" (b: ^Small_Buf($T, $N)) -> []T {
	if intrinsics.unlikely(b.spilled) {
		return b.overflow[:]
	}
	return b.inline[:b.len]
}

@(private, require_results)
small_buf_finish :: #force_inline proc(p: ^Parser, b: ^Small_Buf($T, $N)) -> []T {
	if intrinsics.unlikely(p.oom_hit) {
		return nil
	}
	if intrinsics.unlikely(b.spilled) {
		if len(b.overflow) == 0 {
			return nil
		}
		return b.overflow[:]
	}
	if b.len == 0 {
		return nil
	}
	return alloc_slice_clone(p, b.inline[:b.len])
}

// Allocate the next dense CSS AST Node_Id (0 is reserved for Stylesheet; subsequent nodes are 1..node_count-1).
@(private, require_results)
next_id :: #force_inline proc "contextless" (p: ^Parser) -> css_syntax.Node_Id {
	id := css_syntax.Node_Id(p.next_node_id)
	p.next_node_id += 1
	return id
}

// Record arena exhaustion (idempotent): marks p.oom_hit, pushes DIAG_X_ENGINE_OOM once, and advances to EOF.
@(private, cold)
handle_oom :: #force_no_inline proc(p: ^Parser) {
	if p.oom_hit {
		return
	}
	p.oom_hit = true
	p.fatal_error_set = true
	p.sheet_flags += {.Has_Errors}
	flush_lookahead(p)

	if p.bag != nil {
		d := diag.Diagnostic{
			span      = css_syntax.token_span(p.cur_tok),
			source_id = p.sf.id if p.sf != nil else sp.SOURCE_ID_NONE,
			code      = diag.DIAG_X_ENGINE_OOM,
			severity  = .Error,
			flags     = {.Fatal},
			tag       = "engine_oom",
		}
		if p.base_offset != 0 {
			d.flags += {.Host_Span_Adjusted}
		}
		diag.bag_push(p.bag, d)
	}

	eof_off := p.base_offset + u32(len(p.lex.bytes))
	p.cur_tok = css_syntax.Token{
		start = eof_off,
		end   = eof_off,
		kind  = .Eof,
	}
}

// Allocate a CSS AST node in p.a, assign dense Node_Id, and record kind in p.present_kinds.
// On arena exhaustion, triggers handle_oom(p) and returns a typed pointer to _OOM_ZERO_SINK (never nil).
@(private, require_results)
alloc_node :: #force_inline proc(p: ^Parser, val: $T, kind: css_ast.Css_Node_Kind) -> ^T {
	#assert(size_of(T) <= size_of(_OOM_ZERO_SINK))
	#assert(align_of(T) <= align_of(type_of(_OOM_ZERO_SINK)))

	if intrinsics.unlikely(p.oom_hit || p.a == nil) {
		handle_oom(p)
		return (^T)(&_OOM_ZERO_SINK[0])
	}

	node, err := arena.alloc_uninit(p.a, T)
	if intrinsics.unlikely(err != nil || node == nil) {
		handle_oom(p)
		return (^T)(&_OOM_ZERO_SINK[0])
	}

	node^ = val
	node.id = next_id(p)
	p.present_kinds += {kind}
	return node
}

// Allocate a zero-initialized []T of length n in p.a; returns nil and sets p.oom_hit on OOM.
@(private, require_results)
alloc_slice :: #force_inline proc(p: ^Parser, $T: typeid, n: int) -> []T {
	if n <= 0 {
		return nil
	}
	if intrinsics.unlikely(p.oom_hit || p.a == nil) {
		handle_oom(p)
		return nil
	}
	out, err := arena.alloc_slice(p.a, T, n)
	if intrinsics.unlikely(err != nil) {
		handle_oom(p)
		return nil
	}
	return out
}

// Clone src into an exact-sized arena slice in p.a; returns nil if src is empty or on OOM.
@(private, require_results)
alloc_slice_clone :: #force_inline proc(p: ^Parser, src: []$T) -> []T {
	if len(src) == 0 {
		return nil
	}
	if intrinsics.unlikely(p.oom_hit || p.a == nil) {
		handle_oom(p)
		return nil
	}
	out, err := arena.alloc_slice_clone_fast(p.a, src)
	if intrinsics.unlikely(err != nil) {
		handle_oom(p)
		return nil
	}
	return out
}

// Allocate an arena-backed Decoded_String payload for escaped Component_Value tokens.
@(private, require_results)
alloc_decoded_string :: proc(p: ^Parser, span: sp.Span, text: string) -> ^css_ast.Decoded_String {
	if intrinsics.unlikely(p.oom_hit || p.a == nil) {
		handle_oom(p)
		return nil
	}
	ds, err := arena.alloc_clone(p.a, css_ast.Decoded_String{
		span = span,
		text = text,
	})
	if intrinsics.unlikely(err != nil || ds == nil) {
		handle_oom(p)
		return nil
	}
	return ds
}

// Decode a CSS identifier token into p.a ONLY when .Escaped is set; zero-copy fast path otherwise.
@(private, require_results)
decode_ident :: #force_inline proc(p: ^Parser, tok: css_syntax.Token) -> string {
	raw := token_raw(p, tok)
	if intrinsics.likely(!(.Escaped in tok.flags)) {
		return raw
	}
	return _decode_ident_slow(p, raw)
}

// Decode a raw CSS identifier substring into p.a ONLY when escaped is true; zero-copy fast path otherwise.
@(private, require_results)
decode_ident_slice :: #force_inline proc(p: ^Parser, raw: string, escaped: bool) -> string {
	if intrinsics.likely(!escaped) {
		return raw
	}
	return _decode_ident_slow(p, raw)
}

@(private = "file", cold, require_results)
_decode_ident_slow :: proc(p: ^Parser, raw: string) -> string {
	if p.oom_hit || p.a == nil {
		handle_oom(p)
		return raw
	}
	decoded, err := css_lexer.decode_css_ident(raw, p.alloc)
	if err != .None {
		handle_oom(p)
		return raw
	}
	return decoded
}

// Decode a CSS string token (stripping outer quotes) into p.a ONLY when .Escaped is set; zero-copy fast path otherwise.
@(private, require_results)
decode_string :: #force_inline proc(p: ^Parser, tok: css_syntax.Token) -> string {
	raw := token_raw(p, tok)
	inner := css_lexer.strip_css_string_quotes(raw)
	if intrinsics.likely(!(.Escaped in tok.flags)) {
		return inner
	}
	return _decode_string_slow(p, inner)
}

@(private = "file", cold, require_results)
_decode_string_slow :: proc(p: ^Parser, inner: string) -> string {
	if p.oom_hit || p.a == nil {
		handle_oom(p)
		return inner
	}
	decoded, err := css_lexer.decode_css_string(inner, p.alloc)
	if err != .None {
		handle_oom(p)
		return inner
	}
	return decoded
}

// Decode a raw unquoted url(...) token body into p.a ONLY when .Escaped is set.
@(private, require_results)
decode_url :: proc(p: ^Parser, tok: css_syntax.Token) -> string {
	raw := token_raw(p, tok)
	// Locate the opening '(' dynamically to support escaped url prefixes such as `\75 rl(foo.png)`.
	open_idx := -1
	for i in 0 ..< len(raw) {
		if raw[i] == '(' {
			open_idx = i
			break
		}
	}
	if open_idx < 0 {
		return raw
	}
	start := open_idx + 1
	end := len(raw)
	if end > start && raw[end - 1] == ')' {
		bsl_count := 0
		for j := end - 2; j >= start && raw[j] == '\\'; j -= 1 {
			bsl_count += 1
		}
		if (bsl_count & 1) == 0 {
			end -= 1
		}
	}
	for start < end && _is_css_ws(raw[start]) {
		start += 1
	}
	for end > start && _is_css_ws(raw[end - 1]) {
		end -= 1
	}
	inner := raw[start:end]
	if intrinsics.likely(!(.Escaped in tok.flags)) {
		return inner
	}
	return _decode_ident_slow(p, inner)
}

@(private = "file", require_results)
_is_css_ws :: #force_inline proc "contextless" (b: u8) -> bool {
	return b == ' ' || b == '\t' || b == '\n' || b == '\r' || b == '\f'
}

// Ensure mem import is used cleanly across allocators.
@(private = "file")
_ :: mem.Allocator
