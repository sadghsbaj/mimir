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

Type_Arg_Failure_Key :: struct {
	offset: u32,
	ctx:    Context,
}

// Lazy 4-layer anti-quadratic lookahead cache for nested `<...>` disambiguation (allocated in p.a only on deep chains).
Type_Argument_Lookahead :: struct {
	scanned_until: u32,
	unclosed:      map[u32]struct{},
	failed:        map[Type_Arg_Failure_Key]Type_Arg_Failure,
}

@(private = "file")
_Lookahead_Group :: struct {
	opening:     lexer.Token_Kind,
	first_angle: int,
}

// --- Cache helpers ---

@(private = "file", require_results)
_ensure_type_arg_lookahead :: proc(p: ^Parser) -> ^Type_Argument_Lookahead {
	if p.state.type_argument_lookahead != nil {
		return p.state.type_argument_lookahead
	}
	la, _ := arena.alloc(p.a, Type_Argument_Lookahead)
	if la == nil {
		handle_oom(p)
		return nil
	}
	la^ = {}
	la.unclosed.allocator = p.alloc
	la.failed.allocator = p.alloc
	p.state.type_argument_lookahead = la
	return la
}

@(require_results)
lookahead_cannot_close :: #force_inline proc "contextless" (
	la: ^Type_Argument_Lookahead,
	start: u32,
) -> bool {
	if la == nil {
		return false
	}
	_, exists := la.unclosed[start]
	return exists
}

@(require_results)
lookahead_has_failed :: #force_inline proc "contextless" (
	la: ^Type_Argument_Lookahead,
	start: u32,
	ctx: Context,
	rule: Type_Arg_Failure,
) -> bool {
	if la == nil {
		return false
	}
	failure, exists := la.failed[Type_Arg_Failure_Key{offset = start, ctx = ctx}]
	if !exists {
		return false
	}
	return failure == .Type || failure == rule
}

record_type_argument_failure :: proc(
	p: ^Parser,
	start: u32,
	ctx: Context,
	rule: Type_Arg_Failure,
	depth: u32,
) {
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
	key := Type_Arg_Failure_Key{offset = start, ctx = ctx}
	if rule == .Type {
		la.failed[key] = .Type
	} else if _, exists := la.failed[key]; !exists {
		la.failed[key] = rule
	}
}

// --- Layer 3: Single-pass O(N) delimiter scanner ---

// Return false iff the opening `<` / `<<` at cur_start(p) provably cannot close before its enclosing construct ends.
// Marks every unclosed opening `<` encountered along the scan in `unclosed` in a single O(N) pass.
@(require_results)
speculative_type_arguments_can_close :: proc(p: ^Parser) -> bool {
	start := cur_start(p)
	if la := p.state.type_argument_lookahead; la != nil {
		if lookahead_cannot_close(la, start) {
			return false
		}
		if start < la.scanned_until {
			return true
		}
	}

	lex_cp := lexer.checkpoint(&p.lex)
	diag_len := len(p.bag.items) if p.bag != nil else 0

	angles: Small_Buf(u32, 32) = ---
	small_buf_init(&angles)
	small_buf_push(&angles, start, p.alloc)
	if cur_kind(p) == .Shift_Left || cur_kind(p) == .Shift_Left_Eq {
		small_buf_push(&angles, start + 1, p.alloc)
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
		tok := lexer.next_token(&p.lex)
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
			small_buf_push(&angles, tok.start, p.alloc)
			if tok.kind == .Shift_Left || tok.kind == .Shift_Left_Eq {
				small_buf_push(&angles, tok.start + 1, p.alloc)
			}
			continue

		case .L_Paren, .L_Brack, .L_Curly:
			small_buf_push(&groups, _Lookahead_Group{
				opening     = tok.kind,
				first_angle = _sb_len(&angles),
			}, p.alloc)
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
			_drain_angles_into_unclosed(&angles, grp.first_angle, &la.unclosed)
			continue

		case .Semicolon:
			first_angle := _sb_last_first_angle(&groups)
			_drain_angles_into_unclosed(&angles, first_angle, &la.unclosed)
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
		_drain_angles_into_unclosed(&angles, 0, &la.unclosed)
	}
	lexer.rewind(&p.lex, lex_cp)
	return can_close
}

// --- Layer 1: Zero-alloc token pre-filter ---

@(require_results)
can_start_type_arguments_in_expression :: proc(p: ^Parser) -> bool {
	lex_cp := lexer.checkpoint(&p.lex)
	first := lexer.next_token(&p.lex).kind
	ok := false
	if at(p, .Shift_Left) {
		ok = _can_start_type_parameters_after(p, first)
	} else {
		ok = _can_start_type_argument_after(p, first)
	}
	lexer.rewind(&p.lex, lex_cp)
	return ok
}

@(private = "file", require_results)
_can_start_type_argument_after :: proc(p: ^Parser, first: lexer.Token_Kind) -> bool {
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

	next := lexer.next_token(&p.lex).kind
	for is_name && next == .Dot {
		if !lexer.kind_is_identifier_name(lexer.next_token(&p.lex).kind) {
			return false
		}
		next = lexer.next_token(&p.lex).kind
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
		after_q := lexer.next_token(&p.lex).kind
		return after_q == .R_Angle || after_q == .Comma || after_q == .Extends
	}
	return false
}

@(private = "file", require_results)
_can_start_type_parameters_after :: proc(p: ^Parser, first: lexer.Token_Kind) -> bool {
	#partial switch first {
	case .Ident:
		next := lexer.next_token(&p.lex).kind
		return next == .Extends || next == .Eq || next == .Comma || next == .R_Angle
	case .R_Angle:
		return true
	}
	return lexer.kind_is_identifier_name(first)
}

// --- Layer 4: Follow-token check & main speculative entry point ---

@(require_results)
can_follow_type_arguments_in_expr :: proc(p: ^Parser) -> bool {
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
try_parse_type_arguments_in_expression :: proc(p: ^Parser) -> ^ast.Ts_Type_Parameter_Instantiation {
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
_parse_type_arguments_in_expression_worker :: proc(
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
	if !failed && p.opts.recovery_mode == .Sync_Statements && p.bag != nil && len(p.bag.items) > cp.diag_len {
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
	return len(b.overflow) if b.spilled else b.len
}

@(private = "file", require_results)
_sb_pop :: #force_inline proc(b: ^Small_Buf($T, $N)) -> T {
	if b.spilled {
		v := b.overflow[len(b.overflow) - 1]
		pop(&b.overflow)
		return v
	}
	b.len -= 1
	return b.inline[b.len]
}

@(private = "file", require_results)
_sb_last_first_angle :: #force_inline proc "contextless" (b: ^Small_Buf(_Lookahead_Group, $N)) -> int {
	n := _sb_len(b)
	if n == 0 {
		return 0
	}
	if b.spilled {
		return b.overflow[n - 1].first_angle
	}
	return b.inline[n - 1].first_angle
}

@(private = "file")
_drain_angles_into_unclosed :: proc(
	b: ^Small_Buf(u32, $N),
	from_idx: int,
	unclosed: ^map[u32]struct{},
) {
	if b.spilled {
		for i in from_idx ..< len(b.overflow) {
			unclosed[b.overflow[i]] = {}
		}
		resize(&b.overflow, from_idx)
		return
	}
	for i in from_idx ..< b.len {
		unclosed[b.inline[i]] = {}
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
_is_start_of_expression :: proc(p: ^Parser) -> bool {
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
_is_start_of_lhs_expression :: proc(p: ^Parser) -> bool {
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
