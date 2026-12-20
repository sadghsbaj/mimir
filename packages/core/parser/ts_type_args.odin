#+vet explicit-allocators
#+private
package parser

import "mimir:arena"
import "mimir:ast"
import "mimir:lexer"

// Depth threshold before triggering the O(N) single-pass delimiter lookahead scanner.
TYPE_ARGUMENT_LOOKAHEAD_DEPTH :: u32(16)

// Depth threshold before lazily allocating the failure cache in the parse arena.
TYPE_ARG_FAILURE_CACHE_DEPTH :: u32(4)

Type_Arg_Failure :: enum u8 {
	None       = 0,
	Type       = 1,
	Expression = 2,
}

// Packed 8-byte open-addressing slot for `Type_Argument_Lookahead.failed` (`rule == .None` marks empty).
@(private = "file")
_Failed_Slot :: struct {
	offset: u32,
	ctx:    Context,
	rule:   Type_Arg_Failure,
	_pad:   u8,
}

// Lazy 4-layer anti-quadratic lookahead cache for nested `<...>` disambiguation (allocated in p.a only on deep chains).
// Uses arena-backed open-addressing tables (`0` = empty sentinel) so every insert/lookup is 100% contextless.
Type_Argument_Lookahead :: struct {
	scanned_until: u32,
	unclosed:      []u32, // stores `offset + 1`; `0` = empty
	unclosed_len:  int,
	failed:        []_Failed_Slot, // `rule == .None` = empty
	failed_len:    int,
}

@(private = "file")
_Lookahead_Group :: struct {
	opening:     lexer.Token_Kind,
	first_angle: int,
}

// --- Cache helpers ---

@(private = "file", require_results)
_hash_u32 :: #force_inline proc "contextless" (v: u32) -> u32 {
	x := v
	x ~= x >> 16
	x *= 0x7FEB352D
	x ~= x >> 15
	return x
}

@(private = "file", require_results)
_hash_failed_key :: #force_inline proc "contextless" (offset: u32, ctx: Context) -> u32 {
	k := (u64(offset) << 16) | u64(transmute(u16)ctx)
	return u32((k * 0x9E3779B97F4A7C15) >> 32)
}

@(private = "file", require_results)
_ensure_type_arg_lookahead :: proc "contextless" (p: ^Parser) -> ^Type_Argument_Lookahead {
	if p.state.type_argument_lookahead != nil {
		return p.state.type_argument_lookahead
	}
	la, _ := arena.alloc(p.a, Type_Argument_Lookahead)
	if la == nil {
		handle_oom(p)
		return nil
	}
	la^ = {}
	p.state.type_argument_lookahead = la
	return la
}

@(private = "file", cold)
_unclosed_grow :: #force_no_inline proc "contextless" (p: ^Parser, la: ^Type_Argument_Lookahead) #no_bounds_check {
	new_cap := max(len(la.unclosed) * 2, 32)
	next, err := arena.alloc_slice(p.a, u32, new_cap)
	if err != nil {
		handle_oom(p)
		return
	}
	mask := u32(new_cap - 1)
	for entry in la.unclosed {
		if entry == 0 {
			continue
		}
		idx := _hash_u32(entry) & mask
		for next[idx] != 0 {
			idx = (idx + 1) & mask
		}
		next[idx] = entry
	}
	la.unclosed = next
}

@(private = "file")
_unclosed_insert :: #force_inline proc "contextless" (
	p: ^Parser,
	la: ^Type_Argument_Lookahead,
	offset: u32,
) #no_bounds_check {
	encoded := offset + 1
	if encoded == 0 {
		return
	}
	if la.unclosed_len * 2 >= len(la.unclosed) {
		_unclosed_grow(p, la)
		if len(la.unclosed) == 0 {
			return
		}
	}
	mask := u32(len(la.unclosed) - 1)
	idx := _hash_u32(encoded) & mask
	for {
		cur := la.unclosed[idx]
		if cur == encoded {
			return
		}
		if cur == 0 {
			la.unclosed[idx] = encoded
			la.unclosed_len += 1
			return
		}
		idx = (idx + 1) & mask
	}
}

@(require_results)
lookahead_cannot_close :: #force_inline proc "contextless" (
	la: ^Type_Argument_Lookahead,
	start: u32,
) -> bool #no_bounds_check {
	if la == nil || la.unclosed_len == 0 {
		return false
	}
	encoded := start + 1
	mask := u32(len(la.unclosed) - 1)
	idx := _hash_u32(encoded) & mask
	for {
		cur := la.unclosed[idx]
		if cur == encoded {
			return true
		}
		if cur == 0 {
			return false
		}
		idx = (idx + 1) & mask
	}
}

@(private = "file", cold)
_failed_grow :: #force_no_inline proc "contextless" (p: ^Parser, la: ^Type_Argument_Lookahead) #no_bounds_check {
	new_cap := max(len(la.failed) * 2, 32)
	next, err := arena.alloc_slice(p.a, _Failed_Slot, new_cap)
	if err != nil {
		handle_oom(p)
		return
	}
	mask := u32(new_cap - 1)
	for slot in la.failed {
		if slot.rule == .None {
			continue
		}
		idx := _hash_failed_key(slot.offset, slot.ctx) & mask
		for next[idx].rule != .None {
			idx = (idx + 1) & mask
		}
		next[idx] = slot
	}
	la.failed = next
}

@(require_results)
lookahead_has_failed :: #force_inline proc "contextless" (
	la: ^Type_Argument_Lookahead,
	start: u32,
	ctx: Context,
	rule: Type_Arg_Failure,
) -> bool #no_bounds_check {
	if la == nil || la.failed_len == 0 {
		return false
	}
	mask := u32(len(la.failed) - 1)
	idx := _hash_failed_key(start, ctx) & mask
	for {
		slot := la.failed[idx]
		if slot.rule == .None {
			return false
		}
		if slot.offset == start && slot.ctx == ctx {
			return slot.rule == .Type || slot.rule == rule
		}
		idx = (idx + 1) & mask
	}
}

record_type_argument_failure :: proc "contextless" (
	p: ^Parser,
	start: u32,
	ctx: Context,
	rule: Type_Arg_Failure,
	depth: u32,
) #no_bounds_check {
	la := p.state.type_argument_lookahead
	if la == nil {
		if depth < TYPE_ARG_FAILURE_CACHE_DEPTH {
			return
		}
		la = _ensure_type_arg_lookahead(p)
		if la == nil {
			return
		}
	}
	if la.failed_len * 2 >= len(la.failed) {
		_failed_grow(p, la)
		if len(la.failed) == 0 {
			return
		}
	}
	mask := u32(len(la.failed) - 1)
	idx := _hash_failed_key(start, ctx) & mask
	for {
		slot := &la.failed[idx]
		if slot.rule == .None {
			slot.offset = start
			slot.ctx = ctx
			slot.rule = rule
			la.failed_len += 1
			return
		}
		if slot.offset == start && slot.ctx == ctx {
			if rule == .Type {
				slot.rule = .Type
			}
			return
		}
		idx = (idx + 1) & mask
	}
}

// --- Layer 3: Single-pass O(N) delimiter scanner ---

// Return false iff the opening `<` / `<<` at cur_start(p) provably cannot close before its enclosing construct ends.
// Marks every unclosed opening `<` encountered along the scan in `unclosed` in a single O(N) pass.
@(require_results)
speculative_type_arguments_can_close :: proc "contextless" (p: ^Parser) -> bool {
	start := cur_start(p)
	if la := p.state.type_argument_lookahead; la != nil {
		if lookahead_cannot_close(la, start) {
			return false
		}
		if start < la.scanned_until {
			return true
		}
	}

	lex_cp := lex_checkpoint(p)
	diag_len := len(p.bag.items) if p.bag != nil else 0

	angles: Small_Buf(u32, 32) = ---
	small_buf_init(&angles)
	small_buf_push(&angles, start, p.a)
	if cur_kind(p) == .Shift_Left || cur_kind(p) == .Shift_Left_Eq {
		small_buf_push(&angles, start + 1, p.a)
	}

	groups: Small_Buf(_Lookahead_Group, 16) = ---
	small_buf_init(&groups)

	jsx := is_jsx(p)
	la := _ensure_type_arg_lookahead(p)
	if la == nil {
		return false
	}
	scanned_until := start
	can_close := true

	for {
		tok := lex_next_token(p)
		scanned_until = tok.start
		if p.bag != nil && len(p.bag.items) != diag_len {
			can_close = true
			break
		}

		#partial switch tok.kind {
		case .Slash, .Slash_Eq, .Template_Head, .Undetermined:
			can_close = true
			break

		case .L_Angle, .Shift_Left, .Shift_Left_Eq:
			if jsx && _sb_len(&groups) > 0 {
				can_close = true
				break
			}
			small_buf_push(&angles, tok.start, p.a)
			if tok.kind == .Shift_Left || tok.kind == .Shift_Left_Eq {
				small_buf_push(&angles, tok.start + 1, p.a)
			}
			continue

		case .L_Paren, .L_Brack, .L_Curly:
			small_buf_push(&groups, _Lookahead_Group{
				opening     = tok.kind,
				first_angle = _sb_len(&angles),
			}, p.a)
			continue

		case .R_Paren, .R_Brack, .R_Curly:
			if _sb_len(&groups) == 0 {
				can_close = false
				break
			}
			grp := _sb_pop(&groups)
			matched :=
				(grp.opening == .L_Paren && tok.kind == .R_Paren) ||
				(grp.opening == .L_Brack && tok.kind == .R_Brack) ||
				(grp.opening == .L_Curly && tok.kind == .R_Curly)
			if !matched {
				can_close = true
				break
			}
			_drain_angles_into_unclosed(p, &angles, grp.first_angle, la)
			continue

		case .Semicolon:
			first_angle := _sb_last_first_angle(&groups)
			_drain_angles_into_unclosed(p, &angles, first_angle, la)
			if _sb_len(&groups) == 0 {
				can_close = false
				break
			}
			continue

		case .R_Angle:
			first_angle := _sb_last_first_angle(&groups)
			if _sb_len(&angles) > first_angle {
				_ = _sb_pop(&angles)
			}
			if _sb_len(&angles) == 0 {
				can_close = true
				break
			}
			continue

		case .Eof, .Host_Stop:
			can_close = false
			break

		case:
			continue
		}
		break
	}

	if scanned_until > la.scanned_until {
		la.scanned_until = scanned_until
	}
	if !can_close {
		_drain_angles_into_unclosed(p, &angles, 0, la)
	}
	lex_rewind(p, lex_cp)
	return can_close
}

// --- Layer 1: Zero-alloc token pre-filter ---

@(require_results)
can_start_type_arguments_in_expression :: proc "contextless" (p: ^Parser) -> bool {
	lex_cp := lex_checkpoint(p)
	first := lex_next_token(p).kind
	ok := false
	if at(p, .Shift_Left) {
		ok = _can_start_type_parameters_after(p, first)
	} else {
		ok = _can_start_type_argument_after(p, first)
	}
	lex_rewind(p, lex_cp)
	return ok
}

@(private = "file", require_results)
_can_start_type_argument_after :: proc "contextless" (p: ^Parser, first: lexer.Token_Kind) -> bool {
	is_name := false
	#partial switch first {
	case .Ident,
	     .Any,
	     .Unknown,
	     .String,
	     .Number,
	     .Bigint,
	     .Symbol,
	     .Boolean,
	     .Undefined,
	     .Never,
	     .Object:
		is_name = true
	}

	if !is_name &&
		first != .Null &&
		first != .This &&
		first != .Str &&
		first != .True &&
		first != .False &&
		!lexer.kind_is_number(first) {
		return !is_reserved_type_argument_start(p, first)
	}

	next := lex_next_token(p).kind
	for is_name && next == .Dot {
		if !lexer.kind_is_identifier_name(lex_next_token(p).kind) {
			return false
		}
		next = lex_next_token(p).kind
	}

	#partial switch next {
	case .R_Angle,
	     .Comma,
	     .L_Angle,
	     .Shift_Left,
	     .Shift_Left_Eq,
	     .L_Brack,
	     .Bang,
	     .Amp,
	     .Pipe,
	     .Extends,
	     .Is:
		return true
	case .Question:
		after_q := lex_next_token(p).kind
		return after_q == .R_Angle || after_q == .Comma || after_q == .Extends
	}
	return false
}

@(private = "file", require_results)
_can_start_type_parameters_after :: proc "contextless" (p: ^Parser, first: lexer.Token_Kind) -> bool {
	#partial switch first {
	case .Ident:
		next := lex_next_token(p).kind
		return next == .Extends || next == .Eq || next == .Comma || next == .R_Angle
	case .R_Angle:
		return true
	}
	return lexer.kind_is_identifier_name(first)
}

// --- Layer 4: Follow-token check & main speculative entry point ---

@(require_results)
can_follow_type_arguments_in_expr :: proc "contextless" (p: ^Parser) -> bool {
	#partial switch cur_kind(p) {
	case .L_Paren, .No_Sub_Template, .Template_Head:
		return true
	case .L_Angle, .R_Angle, .Plus, .Minus:
		return false
	}
	return(
		lexer.token_is_on_new_line(p.cur_tok) ||
		_is_binary_operator(p) ||
		!_is_start_of_expression(p) \
	)
}

// Speculatively parse `<T, U>` type arguments in expression position (`foo<T>(x)`, `f<T>`).
// Returns nil and rewinds cleanly if the `<` belongs to a relational/shift expression.
@(require_results)
try_parse_type_arguments_in_expression :: proc "contextless" (p: ^Parser) -> ^ast.Ts_Type_Parameter_Instantiation {
	if !at(p, .L_Angle) && !at(p, .Shift_Left) {
		return nil
	}
	if !can_start_type_arguments_in_expression(p) {
		return nil
	}
	start := cur_start(p)
	ctx := p.ctx
	if la := p.state.type_argument_lookahead; la != nil {
		if lookahead_cannot_close(la, start) || lookahead_has_failed(la, start, ctx, .Expression) {
			return nil
		}
	}
	depth := p.state.type_argument_depth
	if depth >= TYPE_ARGUMENT_LOOKAHEAD_DEPTH && !speculative_type_arguments_can_close(p) {
		return nil
	}

	p.state.type_argument_depth = depth + 1
	result := _parse_type_arguments_in_expression_worker(p)
	p.state.type_argument_depth = depth

	if result == nil {
		record_type_argument_failure(p, start, ctx, .Expression, depth)
	}
	return result
}

@(private = "file", require_results)
_parse_type_arguments_in_expression_worker :: proc "contextless" (
	p: ^Parser,
) -> ^ast.Ts_Type_Parameter_Instantiation {
	cp := checkpoint(p)
	start := cur_start(p)
	if !re_lex_ts_l_angle(p) {
		rewind(p, cp)
		return nil
	}
	open_span := lexer.token_span(p.cur_tok)
	bump_any(p) // consume `.L_Angle`

	params, trailing_comma_pos, has_trailing_comma := parse_ts_type_argument_list(p, open_span)

	// Re-lex `>` before consuming: contiguous `>=` stays relational (`a < b >= c`).
	if at(p, .R_Angle) {
		if re_lex_right_angle(p) == .Gt_Eq {
			rewind(p, cp)
			return nil
		}
	}
	_ = re_lex_ts_r_angle(p)
	_ = expect(p, .R_Angle)

	failed := has_fatal_error(p)
	if !failed && p.opts.recovery_mode == .Sync_Statements && p.bag != nil && len(p.bag.items) > cp.lex_cp.diag_len {
		failed = true
	}
	if failed || !can_follow_type_arguments_in_expr(p) {
		rewind(p, cp)
		return nil
	}

	return finish_ts_type_arguments(p, start, params, trailing_comma_pos, has_trailing_comma)
}

// --- Small_Buf stack helpers for delimiter scanner ---

@(private = "file", require_results)
_sb_len :: #force_inline proc "contextless" (b: ^Small_Buf($T, $N)) -> int {
	return b.len
}

@(private = "file", require_results)
_sb_pop :: #force_inline proc "contextless" (b: ^Small_Buf($T, $N)) -> T #no_bounds_check {
	b.len -= 1
	if b.overflow_ptr != nil {
		return b.overflow_ptr[b.len]
	}
	return b.inline_buf[b.len]
}

@(private = "file", require_results)
_sb_last_first_angle :: #force_inline proc "contextless" (b: ^Small_Buf(_Lookahead_Group, $N)) -> int #no_bounds_check {
	n := b.len
	if n == 0 {
		return 0
	}
	if b.overflow_ptr != nil {
		return b.overflow_ptr[n - 1].first_angle
	}
	return b.inline_buf[n - 1].first_angle
}

@(private = "file")
_drain_angles_into_unclosed :: proc "contextless" (
	p: ^Parser,
	b: ^Small_Buf(u32, $N),
	from_idx: int,
	la: ^Type_Argument_Lookahead,
) {
	s := small_buf_slice(b)
	for i in from_idx ..< len(s) {
		_unclosed_insert(p, la, s[i])
	}
	b.len = from_idx
}

// --- Expression / binary operator predicates for follow check ---

@(private = "file", require_results)
_is_binary_operator :: #force_inline proc "contextless" (p: ^Parser) -> bool {
	k := cur_kind(p)
	if k == .In && !ctx_has_in(p.ctx) {
		return false
	}
	if is_ts(p) && (k == .As || k == .Satisfies) && !lexer.token_is_escaped(p.cur_tok) {
		return true
	}
	return token_precedence(k) != .Lowest
}

@(private = "file", require_results)
_is_start_of_expression :: proc "contextless" (p: ^Parser) -> bool {
	if _is_start_of_lhs_expression(p) {
		return true
	}
	k := cur_kind(p)
	_, is_un := token_to_unary_op(k)
	_, is_upd := token_to_update_op(k)
	if is_un || is_upd {
		return true
	}
	#partial switch k {
	case .L_Angle, .Await, .Yield, .Private_Ident, .At:
		return true
	}
	return false
}

@(private = "file", require_results)
_is_start_of_lhs_expression :: proc "contextless" (p: ^Parser) -> bool {
	k := cur_kind(p)
	if lexer.kind_is_literal(k) {
		return true
	}
	#partial switch k {
	case .No_Sub_Template,
	     .Template_Head,
	     .This,
	     .Super,
	     .L_Paren,
	     .L_Brack,
	     .L_Curly,
	     .Function,
	     .Class,
	     .New,
	     .Slash,
	     .Slash_Eq:
		return true
	case .Import:
		next := peek_token(p).kind
		return next == .L_Paren || next == .L_Angle || next == .Dot
	}
	return is_identifier_reference(p, k)
}
