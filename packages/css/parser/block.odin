#+vet explicit-allocators
package css_parser

import "core:mem"
import sp "mimir:span"
import css_ast "mimir_css:ast"
import css_lexer "mimir_css:lexer"
import css_syntax "mimir_css:syntax"

// Parse top-level stylesheet items (CDO/CDC ignored, @-rules, qualified Style_Rules, Empty_Stmt, Bogus_Rule).
@(private, require_results)
parse_top_level_items :: proc(p: ^Parser) -> []css_ast.Block_Item {
	items: Small_Buf(css_ast.Block_Item, 16) = ---
	small_buf_init(&items)
	// Pre-size overflow buffer for large stylesheets to eliminate arena growth churn (32->64->...->16384).
	if est_cap := min(len(p.lex.bytes) / 96, 16384); est_cap > 16 && !p.oom_hit && p.a != nil {
		if ov, err := make([dynamic]css_ast.Block_Item, 0, est_cap, p.alloc); err == .None {
			items.overflow = ov
			items.spilled = true
		}
	}

	for !at_eof(p) && !p.fatal_error_set {
		loop_start := p.cur_tok.start

		#partial switch p.cur_tok.kind {
		case .Cdo, .Cdc:
			advance(p)
			continue

		case .Semicolon:
			stmt := alloc_node(p, css_ast.Empty_Stmt{
				span = cur_span(p),
			}, .Empty_Stmt)
			advance(p)
			small_buf_push(p, &items, stmt)
			continue

		case .At_Keyword:
			item := parse_at_rule(p)
			if item != nil {
				small_buf_push(p, &items, item)
			}
			continue

		case .R_Curly:
			// Stray top-level `}`: record error and consume to guarantee strict forward progress.
			if !check_recovery_budget(p) {
				break
			}
			diag_idx := emit_error(
				p,
				css_syntax.DIAG_C_UNEXPECTED_TOKEN,
				cur_span(p),
				"unexpected_closing_brace",
				found = "}",
			)
			bad_span := cur_span(p)
			advance(p)
			small_buf_push(p, &items, make_bogus_rule(p, bad_span, diag_idx))
			continue
		}

		rule := parse_style_rule(p, allow_relative = false)
		if rule != nil {
			small_buf_push(p, &items, rule)
		} else if !p.oom_hit && !p.fatal_error_set {
			if !check_recovery_budget(p) {
				break
			}
			diag_idx := u32(len(p.bag.items) - 1) if (p.bag != nil && len(p.bag.items) > 0) else 0
			rec_span := recover_rule(p, stop_at_r_curly = false)
			bad_span := sp.from_bounds(loop_start, max(loop_start, rec_span.end))
			small_buf_push(p, &items, make_bogus_rule(p, bad_span, diag_idx))
		}

		if !at_eof(p) && !p.fatal_error_set && p.cur_tok.start <= loop_start {
			advance(p)
		}
	}

	return small_buf_finish(p, &items)
}

// Parse a `{ <declaration-or-rule-list> }` block (used by Style_Rule and conditional/grouping at-rules).
// Implements 0-backtrack fast paths (~99% of items), bounded speculative backtracking for tight `ident:ident`
// / `ident:func(`, and CSS Nesting L1 `Nested_Declarations` interleaving order preservation.
@(private, require_results)
parse_declaration_or_rule_block :: proc(
	p: ^Parser,
	in_style_rule := true,
) -> (
	[]css_ast.Block_Item,
	sp.Span,
) {
	block_start := p.cur_tok.start
	if !eat(p, .L_Curly) {
		_ = emit_error(
			p,
			css_syntax.DIAG_C_EXPECTED_TOKEN,
			cur_span(p),
			"expected_block_open",
			expected = "{",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
		return nil, sp.empty_at(block_start)
	}

	if !enter_depth(p) {
		_ = recover_until_block_end(p)
		_ = eat(p, .R_Curly)
		return nil, end_span(p, block_start)
	}
	defer leave_depth(p)

	items := _parse_mixed_block_items(p, stop_at_r_curly = true, in_style_rule = in_style_rule)

	if !eat(p, .R_Curly) && !p.oom_hit && !p.fatal_error_set {
		_ = emit_error(
			p,
			css_syntax.DIAG_C_UNCLOSED_BLOCK,
			cur_span(p),
			"unclosed_block",
			expected = "}",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
	}

	return items, end_span(p, block_start)
}

// Parse a `.Styled_Snippet` root body (mixed declarations, nested rules, and at-rules without outer `{}`).
@(private, require_results)
parse_styled_snippet_items :: proc(p: ^Parser) -> []css_ast.Block_Item {
	return _parse_mixed_block_items(p, stop_at_r_curly = false, in_style_rule = true)
}

// Parse a `{ <declaration-list> }` descriptor-only block (used by @font-face, @property, @position-try,
// @view-transition, @counter-style, @color-profile, @font-palette-values, @viewport, @page margin boxes).
@(private, require_results)
parse_declaration_only_block :: proc(p: ^Parser) -> ([]^css_ast.Declaration, sp.Span) {
	block_start := p.cur_tok.start
	if !eat(p, .L_Curly) {
		_ = emit_error(
			p,
			css_syntax.DIAG_C_EXPECTED_TOKEN,
			cur_span(p),
			"expected_block_open",
			expected = "{",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
		return nil, sp.empty_at(block_start)
	}

	if !enter_depth(p) {
		_ = recover_until_block_end(p)
		_ = eat(p, .R_Curly)
		return nil, end_span(p, block_start)
	}
	defer leave_depth(p)

	decls: Small_Buf(^css_ast.Declaration, 8) = ---
	small_buf_init(&decls)

	for !at_eof(p) && !at(p, .R_Curly) && !p.fatal_error_set {
		loop_start := p.cur_tok.start
		if eat(p, .Semicolon) {
			continue
		}

		decl, ok := parse_declaration(p, allow_curly_stop = false)
		if ok && decl != nil {
			small_buf_push(p, &decls, decl)
		} else if !p.oom_hit && !p.fatal_error_set {
			if !check_recovery_budget(p) {
				break
			}
			_ = emit_error(
				p,
				css_syntax.DIAG_C_INVALID_DECLARATION,
				cur_span(p),
				"invalid_declaration",
				found = css_syntax.token_kind_name(p.cur_tok.kind),
			)
			_ = recover_until_semicolon_or_block_end(p)
		}

		if !at_eof(p) && !at(p, .R_Curly) && !p.fatal_error_set && p.cur_tok.start <= loop_start {
			advance(p)
		}
	}

	if !eat(p, .R_Curly) && !p.oom_hit && !p.fatal_error_set {
		_ = emit_error(
			p,
			css_syntax.DIAG_C_UNCLOSED_BLOCK,
			cur_span(p),
			"unclosed_declaration_block",
			expected = "}",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
	}

	return small_buf_finish(p, &decls), end_span(p, block_start)
}

// Parse inline declarations without outer `{}` (e.g., HTML `style="color: red; padding: 4px"`).
@(private, require_results)
parse_inline_declarations :: proc(p: ^Parser) -> []css_ast.Block_Item {
	items: Small_Buf(css_ast.Block_Item, 8) = ---
	small_buf_init(&items)

	for !at_eof(p) && !p.fatal_error_set {
		loop_start := p.cur_tok.start
		if at(p, .Semicolon) {
			stmt := alloc_node(p, css_ast.Empty_Stmt{
				span = cur_span(p),
			}, .Empty_Stmt)
			advance(p)
			small_buf_push(p, &items, stmt)
			continue
		}

		decl, ok := parse_declaration(p, allow_curly_stop = false)
		if ok && decl != nil {
			small_buf_push(p, &items, decl)
		} else if !p.oom_hit && !p.fatal_error_set {
			if !check_recovery_budget(p) {
				break
			}
			diag_idx := emit_error(
				p,
				css_syntax.DIAG_C_INVALID_DECLARATION,
				cur_span(p),
				"invalid_inline_declaration",
				found = css_syntax.token_kind_name(p.cur_tok.kind),
			)
			rec_span := recover_until_semicolon_or_block_end(p)
			if at(p, .R_Curly) {
				advance(p)
				rec_span = end_span(p, loop_start)
			}
			bad_span := sp.from_bounds(loop_start, max(loop_start, rec_span.end))
			small_buf_push(p, &items, make_bogus_decl(p, bad_span, diag_idx))
		}

		if !at_eof(p) && !p.fatal_error_set && p.cur_tok.start <= loop_start {
			advance(p)
		}
	}

	return small_buf_finish(p, &items)
}

// Parse a qualified Style_Rule `<selector-list> { <block-contents> }`.
@(private, require_results)
parse_style_rule :: proc(p: ^Parser, allow_relative := false) -> ^css_ast.Style_Rule {
	start := p.cur_tok.start
	selectors := parse_selector_list(p, allow_relative = allow_relative, forgiving = false, stop_at_r_paren = false)
	prelude_span := end_span(p, start)

	if len(selectors) == 0 || !at(p, .L_Curly) {
		if !p.speculative && !p.oom_hit {
			if len(selectors) == 0 {
				_ = emit_error(
					p,
					css_syntax.DIAG_C_INVALID_SELECTOR,
					cur_span(p),
					"expected_selector",
					found = css_syntax.token_kind_name(p.cur_tok.kind),
				)
			} else {
				_ = emit_error(
					p,
					css_syntax.DIAG_C_EXPECTED_TOKEN,
					cur_span(p),
					"expected_rule_block",
					expected = "{",
					found = css_syntax.token_kind_name(p.cur_tok.kind),
				)
			}
		}
		return nil
	}

	items, block_span := parse_declaration_or_rule_block(p, in_style_rule = true)

	rule_flags: css_ast.Style_Rule_Flags
	for sel in selectors {
		if .Has_Nesting in sel.flags {
			rule_flags += {.Has_Nesting_Sel}
		}
		if .Has_Bogus in sel.flags {
			rule_flags += {.Has_Bogus_Sel}
		}
	}
	for item in items {
		#partial switch _ in item {
		case ^css_ast.Declaration, ^css_ast.Nested_Declarations:
			rule_flags += {.Has_Declarations}
		case ^css_ast.Style_Rule:
			rule_flags += {.Has_Nested_Rules}
			if !p.speculative {
				p.sheet_flags += {.Has_Nesting}
			}
		case ^css_ast.Media_Rule,
		     ^css_ast.Supports_Rule,
		     ^css_ast.Container_Rule,
		     ^css_ast.Scope_Rule,
		     ^css_ast.Starting_Style_Rule,
		     ^css_ast.Layer_Block_Rule,
		     ^css_ast.Document_Rule,
		     ^css_ast.Unknown_At_Rule:
			rule_flags += {.Has_Nested_Rules}
		}
	}

	return alloc_node(p, css_ast.Style_Rule{
		span         = end_span(p, start),
		flags        = rule_flags,
		prelude_span = prelude_span,
		block_span   = block_span,
		selectors    = selectors,
		items        = items,
	}, .Style_Rule)
}

// --- Internal mixed block parser & CSS Nesting L1 disambiguator ---

@(private = "file", require_results)
_parse_mixed_block_items :: proc(
	p: ^Parser,
	stop_at_r_curly: bool,
	in_style_rule: bool,
) -> []css_ast.Block_Item {
	items: Small_Buf(css_ast.Block_Item, 8) = ---
	small_buf_init(&items)

	pending_nested_decls: Small_Buf(^css_ast.Declaration, 4) = ---
	small_buf_init(&pending_nested_decls)
	seen_nested_rule := false

	for !at_eof(p) && !p.fatal_error_set {
		if stop_at_r_curly && at(p, .R_Curly) {
			break
		}
		loop_start := p.cur_tok.start
		k := p.cur_tok.kind

		// --- 0-backtrack fast paths (~99% of items) ---

		// 1. Empty statement `;`.
		if k == .Semicolon {
			_flush_nested_decls(p, &items, &pending_nested_decls)
			stmt := alloc_node(p, css_ast.Empty_Stmt{
				span = cur_span(p),
			}, .Empty_Stmt)
			advance(p)
			small_buf_push(p, &items, stmt)
			continue
		}

		// 2. Nested at-rule `@...`.
		if k == .At_Keyword {
			_flush_nested_decls(p, &items, &pending_nested_decls)
			at_item := parse_at_rule(p)
			if at_item != nil {
				seen_nested_rule = true
				small_buf_push(p, &items, at_item)
			}
			continue
		}

		// 3. Unambiguous nested selector starters (`&`, `.`, `#`, `[`, `*`, `::`, `>`, `+`, `~`, `||`, `:`).
		if _is_unambiguous_nested_rule_start(k) {
			_flush_nested_decls(p, &items, &pending_nested_decls)
			rule := parse_style_rule(p, allow_relative = true)
			if rule != nil {
				seen_nested_rule = true
				if !p.speculative {
					p.sheet_flags += {.Has_Nesting}
				}
				small_buf_push(p, &items, rule)
			} else if !p.oom_hit && !p.fatal_error_set {
				if !check_recovery_budget(p) {
					break
				}
				diag_idx := u32(len(p.bag.items) - 1) if (p.bag != nil && len(p.bag.items) > 0) else 0
				rec_span := recover_rule(p, stop_at_r_curly = stop_at_r_curly)
				bad_span := sp.from_bounds(loop_start, max(loop_start, rec_span.end))
				small_buf_push(p, &items, make_bogus_rule(p, bad_span, diag_idx))
			}
			continue
		}

		// 4. Custom property `--foo: ...` (always a Declaration when followed by `:`).
		if k == .Dashed_Ident {
			decl, ok := parse_declaration(p, allow_curly_stop = false)
			if ok && decl != nil {
				_emit_block_decl(p, &items, &pending_nested_decls, decl, in_style_rule && seen_nested_rule)
			} else if !p.oom_hit && !p.fatal_error_set {
				if !check_recovery_budget(p) {
					break
				}
				diag_idx := u32(len(p.bag.items) - 1) if (p.bag != nil && len(p.bag.items) > 0) else 0
				rec_span := recover_until_semicolon_or_block_end(p)
				bad_span := sp.from_bounds(loop_start, max(loop_start, rec_span.end))
				_flush_nested_decls(p, &items, &pending_nested_decls)
				small_buf_push(p, &items, make_bogus_decl(p, bad_span, diag_idx))
			}
			continue
		}

		// 5. `.Ident`: fast-path classify via 2-slot cached lookahead, falling back to zero-allocation
		// token lookahead classification ONLY for ambiguous `ident:ident` / `ident:func(` or spaced `ident :pseudo`.
		if k == .Ident {
			t1 := peek(p)
			if t1.kind != .Colon {
				// Cannot be a declaration (`div { }`, `div > span { }`, `svg|a { }`, `div.card { }`).
				_flush_nested_decls(p, &items, &pending_nested_decls)
				rule := parse_style_rule(p, allow_relative = true)
				if rule != nil {
					seen_nested_rule = true
					if !p.speculative {
						p.sheet_flags += {.Has_Nesting}
					}
					small_buf_push(p, &items, rule)
				} else if !p.oom_hit && !p.fatal_error_set {
					if !check_recovery_budget(p) {
						break
					}
					diag_idx := u32(len(p.bag.items) - 1) if (p.bag != nil && len(p.bag.items) > 0) else 0
					rec_span := recover_rule(p, stop_at_r_curly = stop_at_r_curly)
					bad_span := sp.from_bounds(loop_start, max(loop_start, rec_span.end))
					small_buf_push(p, &items, make_bogus_rule(p, bad_span, diag_idx))
				}
				continue
			}

			t2 := peek2(p)

			// `ident:` followed by whitespace OR followed by a token that cannot start a pseudo-class
			// (numbers, dimensions, hashes, strings, urls, dashed-idents, delimiters, etc.): 0-backtrack Declaration!
			colon_has_ws := .Preceding_Whitespace in t1.flags
			val_has_ws := .Preceding_Whitespace in t2.flags
			val_could_be_pseudo := t2.kind == .Ident || t2.kind == .Function

			if !colon_has_ws && (val_has_ws || !val_could_be_pseudo) {
				decl, ok := parse_declaration(p, allow_curly_stop = true)
				if ok && decl != nil {
					_emit_block_decl(p, &items, &pending_nested_decls, decl, in_style_rule && seen_nested_rule)
				} else if !p.oom_hit && !p.fatal_error_set {
					if !check_recovery_budget(p) {
						break
					}
					diag_idx := u32(len(p.bag.items) - 1) if (p.bag != nil && len(p.bag.items) > 0) else 0
					rec_span := recover_until_semicolon_or_block_end(p)
					bad_span := sp.from_bounds(loop_start, max(loop_start, rec_span.end))
					_flush_nested_decls(p, &items, &pending_nested_decls)
					small_buf_push(p, &items, make_bogus_decl(p, bad_span, diag_idx))
				}
				continue
			}

			// Zero-allocation token lookahead disambiguation for tight `ident:ident` / `ident:func(` or `ident :pseudo`.
			_parse_ambiguous_ident_colon(
				p,
				t2,
				&items,
				&pending_nested_decls,
				&seen_nested_rule,
				in_style_rule,
				stop_at_r_curly,
			)
			continue
		}

		// 6. Unexpected token inside block: recover cleanly into Bogus_Decl.
		if !check_recovery_budget(p) {
			break
		}
		_flush_nested_decls(p, &items, &pending_nested_decls)
		diag_idx := emit_error(
			p,
			css_syntax.DIAG_C_UNEXPECTED_TOKEN,
			cur_span(p),
			"unexpected_token_in_block",
			found = css_syntax.token_kind_name(k),
		)
		rec_span := recover_until_semicolon_or_block_end(p)
		if !stop_at_r_curly && at(p, .R_Curly) {
			advance(p)
			rec_span = end_span(p, loop_start)
		}
		bad_span := sp.from_bounds(loop_start, max(loop_start, rec_span.end))
		small_buf_push(p, &items, make_bogus_decl(p, bad_span, diag_idx))

		if !at_eof(p) && !(stop_at_r_curly && at(p, .R_Curly)) && !p.fatal_error_set && p.cur_tok.start <= loop_start {
			advance(p)
		}
	}

	_flush_nested_decls(p, &items, &pending_nested_decls)
	return small_buf_finish(p, &items)
}

@(private = "file")
_Ident_Colon_Kind :: enum u8 {
	Declaration = 0,
	Style_Rule  = 1,
}

@(private = "file")
_MAX_CLASSIFY_TOKENS :: 65536

// Zero-allocation token lookahead classifier for ambiguous `ident:ident` / `ident:func(` / `ident :pseudo`.
// Never parses a rule body speculatively, never allocates in the parse arena, never mutates diagnostics/comments,
// and guarantees O(N) parsing even under deep CSS nesting with comments and retain_tokens enabled.
@(private = "file", require_results)
_classify_ident_colon_item :: proc(p: ^Parser, t2: css_syntax.Token) -> _Ident_Colon_Kind {
	tk2 := t2.kind
	if tk2 == .Eof || tk2 == .Host_Stop || tk2 == .Semicolon || tk2 == .R_Curly {
		return .Declaration
	}
	if tk2 == .L_Curly {
		return .Style_Rule
	}
	if tk2 == .Function && _is_if_function_tok(p, t2) {
		return .Declaration
	}

	paren_depth := 0
	brack_depth := 0
	if tk2 == .L_Paren || tk2 == .Function {
		paren_depth = 1
	} else if tk2 == .L_Brack {
		brack_depth = 1
	}

	lex_cp := css_lexer.checkpoint(&p.lex)
	saved_skip_comments := p.lex.opts.skip_comments
	saved_bag := p.lex.bag
	p.lex.opts.skip_comments = true
	p.lex.bag = nil

	result := _Ident_Colon_Kind.Declaration
	for _ in 0 ..< _MAX_CLASSIFY_TOKENS {
		tok := css_lexer.next_token(&p.lex)
		tk := tok.kind
		if tk == .Eof || tk == .Host_Stop {
			result = .Declaration
			break
		}
		if paren_depth == 0 && brack_depth == 0 {
			if tk == .Semicolon || tk == .R_Curly {
				result = .Declaration
				break
			}
			if tk == .L_Curly {
				result = .Style_Rule
				break
			}
			if tk == .Function && _is_if_function_tok(p, tok) {
				result = .Declaration
				break
			}
		}
		#partial switch tk {
		case .L_Paren, .Function:
			paren_depth += 1
		case .R_Paren:
			if paren_depth > 0 {
				paren_depth -= 1
			}
		case .L_Brack:
			brack_depth += 1
		case .R_Brack:
			if brack_depth > 0 {
				brack_depth -= 1
			}
		}
	}

	p.lex.opts.skip_comments = saved_skip_comments
	p.lex.bag = saved_bag
	css_lexer.rewind(&p.lex, lex_cp)
	return result
}

@(private = "file", require_results)
_is_if_function_tok :: proc(p: ^Parser, tok: css_syntax.Token) -> bool {
	if tok.kind != .Function || css_lexer.token_is_dashed_function(tok) {
		return false
	}
	raw := token_raw(p, tok)
	if !(.Escaped in tok.flags) {
		return len(raw) == 3 && (raw[0] | 0x20) == 'i' && (raw[1] | 0x20) == 'f' && raw[2] == '('
	}
	raw_name := raw[:len(raw) - 1] if len(raw) > 0 && raw[len(raw) - 1] == '(' else raw
	if len(raw_name) > 32 {
		return false
	}
	stack_buf: [64]u8 = ---
	stack_arena: mem.Arena
	mem.arena_init(&stack_arena, stack_buf[:])
	decoded, err := css_lexer.decode_css_ident(raw_name, mem.arena_allocator(&stack_arena))
	if err != .None {
		return false
	}
	return css_syntax.ascii_ieq(decoded, "if")
}

@(private = "file")
_parse_ambiguous_ident_colon :: proc(
	p: ^Parser,
	t2: css_syntax.Token,
	items: ^Small_Buf(css_ast.Block_Item, 8),
	pending_nested_decls: ^Small_Buf(^css_ast.Declaration, 4),
	seen_nested_rule: ^bool,
	in_style_rule: bool,
	stop_at_r_curly: bool,
) {
	start_off := p.cur_tok.start
	// O(1) raw-byte fast path for tight `prop:ident;`, `prop:ident}`, `prop:ident<EOF>`, and `sel:pseudo{`:
	// avoids lexer checkpoint/rewind and double-lexing on minified CSS.
	kind: _Ident_Colon_Kind
	if t2.kind == .Ident && t2.end >= p.base_offset {
		local_end := t2.end - p.base_offset
		if local_end >= u32(len(p.lex.bytes)) {
			_parse_decl_with_recovery(p, items, pending_nested_decls, in_style_rule && seen_nested_rule^, start_off)
			return
		}
		next_b := p.lex.bytes[local_end]
		if next_b == ';' || next_b == '}' {
			_parse_decl_with_recovery(p, items, pending_nested_decls, in_style_rule && seen_nested_rule^, start_off)
			return
		}
		if next_b == '{' {
			kind = .Style_Rule
		} else {
			kind = _classify_ident_colon_item(p, t2)
		}
	} else {
		kind = _classify_ident_colon_item(p, t2)
	}

	if kind == .Style_Rule {
		_flush_nested_decls(p, items, pending_nested_decls)
		rule := parse_style_rule(p, allow_relative = true)
		if rule != nil {
			seen_nested_rule^ = true
			p.sheet_flags += {.Has_Nesting}
			small_buf_push(p, items, rule)
			return
		}
		if !p.oom_hit && !p.fatal_error_set {
			if !check_recovery_budget(p) {
				return
			}
			diag_idx := u32(len(p.bag.items) - 1) if (p.bag != nil && len(p.bag.items) > 0) else 0
			rec_span := recover_rule(p, stop_at_r_curly = stop_at_r_curly)
			bad_span := sp.from_bounds(start_off, max(start_off, rec_span.end))
			small_buf_push(p, items, make_bogus_rule(p, bad_span, diag_idx))
		}
		return
	}

	_parse_decl_with_recovery(p, items, pending_nested_decls, in_style_rule && seen_nested_rule^, start_off)
}

@(private = "file")
_parse_decl_with_recovery :: proc(
	p: ^Parser,
	items: ^Small_Buf(css_ast.Block_Item, 8),
	pending_nested_decls: ^Small_Buf(^css_ast.Declaration, 4),
	wrap_as_nested: bool,
	start_off: u32,
) {
	decl, ok := parse_declaration(p, allow_curly_stop = true)
	if ok && decl != nil {
		_emit_block_decl(p, items, pending_nested_decls, decl, wrap_as_nested)
		return
	}
	if p.oom_hit || p.fatal_error_set {
		return
	}
	if !check_recovery_budget(p) {
		return
	}
	diag_idx := u32(len(p.bag.items) - 1) if (p.bag != nil && len(p.bag.items) > 0) else 0
	rec_span := recover_until_semicolon_or_block_end(p)
	bad_span := sp.from_bounds(start_off, max(start_off, rec_span.end))
	_flush_nested_decls(p, items, pending_nested_decls)
	small_buf_push(p, items, make_bogus_decl(p, bad_span, diag_idx))
}

@(private = "file")
_emit_block_decl :: proc(
	p: ^Parser,
	items: ^Small_Buf(css_ast.Block_Item, 8),
	pending_nested_decls: ^Small_Buf(^css_ast.Declaration, 4),
	decl: ^css_ast.Declaration,
	wrap_as_nested: bool,
) {
	if wrap_as_nested {
		small_buf_push(p, pending_nested_decls, decl)
	} else {
		small_buf_push(p, items, decl)
	}
}

@(private = "file")
_flush_nested_decls :: proc(
	p: ^Parser,
	items: ^Small_Buf(css_ast.Block_Item, 8),
	pending: ^Small_Buf(^css_ast.Declaration, 4),
) {
	if small_buf_len(pending) == 0 {
		return
	}
	decls := small_buf_finish(p, pending)
	small_buf_init(pending)
	if len(decls) == 0 {
		return
	}
	span := decls[0].span
	for i in 1 ..< len(decls) {
		span = sp.merge(span, decls[i].span)
	}
	nested := alloc_node(p, css_ast.Nested_Declarations{
		span         = span,
		flags        = {.Implicit},
		declarations = decls,
	}, .Nested_Declarations)
	small_buf_push(p, items, nested)
}

@(private = "file", require_results)
_is_unambiguous_nested_rule_start :: #force_inline proc "contextless" (k: css_syntax.Token_Kind) -> bool {
	#partial switch k {
	case .Amp, .Dot, .Hash, .L_Brack, .Star, .Colon2, .R_Angle, .Plus, .Tilde, .Pipe2, .Colon:
		return true
	}
	return false
}
