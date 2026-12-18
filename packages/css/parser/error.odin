#+vet explicit-allocators
package css_parser

import "mimir:diag"
import sp "mimir:span"
import css_ast "mimir_css:ast"
import css_syntax "mimir_css:syntax"

// Push a structured CSS parser error diagnostic (suppressed during speculative lookahead or after OOM).
@(private)
emit_error :: proc(
	p: ^Parser,
	code: diag.Diag_Code,
	span: sp.Span,
	msg: string,
	expected := "",
	found := "",
	hint := "",
) -> u32 {
	if p.speculative || p.oom_hit {
		return 0
	}
	flush_lookahead(p)
	p.sheet_flags += {.Has_Errors}
	if p.bag == nil {
		return 0
	}
	d := diag.Diagnostic{
		span      = span,
		source_id = p.sf.id if p.sf != nil else sp.SOURCE_ID_NONE,
		code      = code,
		severity  = .Error,
		tag       = msg,
		expected  = expected,
		found     = found,
		hint      = hint,
	}
	if p.base_offset != 0 {
		d.flags += {.Host_Span_Adjusted}
	}
	idx := u32(len(p.bag.items))
	diag.bag_push(p.bag, d)
	return idx
}

// Consume one recovery slot from p.max_recoveries; on exhaustion emits DIAG_C_RECOVERY_LIMIT and halts cleanly.
@(private, require_results)
check_recovery_budget :: proc(p: ^Parser) -> bool {
	if p.oom_hit || p.fatal_error_set {
		return false
	}
	if p.speculative {
		return false
	}
	if p.recovery_count >= p.max_recoveries {
		_ = emit_error(
			p,
			css_syntax.DIAG_C_RECOVERY_LIMIT,
			cur_span(p),
			"recovery_limit_reached",
			hint = "fix_earlier_syntax_errors",
		)
		p.fatal_error_set = true
		flush_lookahead(p)
		eof_off := p.base_offset + u32(len(p.lex.bytes))
		p.cur_tok = css_syntax.Token{
			start = eof_off,
			end   = eof_off,
			kind  = .Eof,
		}
		return false
	}
	p.recovery_count += 1
	return true
}

// Skip tokens across balanced {}, (), [] until a depth-0 `;` (consumed), depth-0 `}` (NOT consumed), or EOF.
// Guarantees strict forward progress on every iteration and returns the exact skipped span.
@(private, require_results)
recover_until_semicolon_or_block_end :: proc(p: ^Parser) -> sp.Span {
	start := p.cur_tok.start
	curly_depth := 0
	paren_depth := 0
	brack_depth := 0

	for !at_eof(p) {
		k := p.cur_tok.kind
		if curly_depth == 0 && paren_depth == 0 && brack_depth == 0 {
			if k == .Semicolon {
				advance(p)
				break
			}
			if k == .R_Curly {
				break
			}
		}

		switch k {
		case .L_Curly:
			curly_depth += 1
		case .R_Curly:
			if curly_depth > 0 {
				curly_depth -= 1
			}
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
		case .Eof, .Host_Stop:
			return end_span(p, start)
		case .Whitespace, .Invalid, .Ident, .Dashed_Ident, .At_Keyword, .Hash, .Str, .Bad_Str,
		     .Url, .Bad_Url, .Unicode_Range, .Number, .Percentage, .Dimension, .Delim,
		     .Colon, .Colon2, .Semicolon, .Comma, .Cdo, .Cdc, .Dot, .Star, .Plus, .Minus,
		     .Slash, .Percent, .Bang, .Amp, .Tilde, .Pipe, .Pipe2, .Caret, .Dollar, .Question,
		     .At, .Eq, .Tilde_Eq, .Pipe_Eq, .Caret_Eq, .Dollar_Eq, .Star_Eq, .L_Angle, .Lt_Eq,
		     .R_Angle, .Gt_Eq, .Nth_N, .Nth_Keyword:
		}

		prev_start := p.cur_tok.start
		advance(p)
		if !at_eof(p) && p.cur_tok.start <= prev_start {
			break
		}
	}

	return end_span(p, start)
}

// Skip tokens across balanced {}, (), [] until a depth-0 `}` (NOT consumed) or EOF.
// Guarantees strict forward progress on every iteration and returns the exact skipped span.
@(private, require_results)
recover_until_block_end :: proc(p: ^Parser) -> sp.Span {
	start := p.cur_tok.start
	curly_depth := 0
	paren_depth := 0
	brack_depth := 0

	for !at_eof(p) {
		k := p.cur_tok.kind
		if curly_depth == 0 && paren_depth == 0 && brack_depth == 0 && k == .R_Curly {
			break
		}

		#partial switch k {
		case .L_Curly:
			curly_depth += 1
		case .R_Curly:
			if curly_depth > 0 {
				curly_depth -= 1
			}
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

		prev_start := p.cur_tok.start
		advance(p)
		if !at_eof(p) && p.cur_tok.start <= prev_start {
			break
		}
	}

	return end_span(p, start)
}

// Skip a malformed rule across balanced delimiters until a depth-0 `{ ... }` block (consumed),
// a depth-0 `;` (consumed), a depth-0 `}` (not consumed when stop_at_r_curly is true), or EOF.
// Guarantees strict forward progress whenever !at_eof(p).
@(private, require_results)
recover_rule :: proc(p: ^Parser, stop_at_r_curly := false) -> sp.Span {
	start := p.cur_tok.start
	curly_depth := 0
	paren_depth := 0
	brack_depth := 0

	for !at_eof(p) {
		k := p.cur_tok.kind
		if curly_depth == 0 && paren_depth == 0 && brack_depth == 0 {
			if k == .Semicolon {
				advance(p)
				break
			}
			if k == .R_Curly {
				if stop_at_r_curly {
					break
				}
				// Top-level stray `}`: consume once so outer loop always advances.
				advance(p)
				break
			}
		}

		if k == .L_Curly && paren_depth == 0 && brack_depth == 0 {
			curly_depth += 1
			prev_start := p.cur_tok.start
			advance(p)
			if !at_eof(p) && p.cur_tok.start <= prev_start {
				break
			}
			continue
		}

		if k == .R_Curly && curly_depth > 0 {
			curly_depth -= 1
			prev_start := p.cur_tok.start
			advance(p)
			if curly_depth == 0 && paren_depth == 0 && brack_depth == 0 {
				break
			}
			if !at_eof(p) && p.cur_tok.start <= prev_start {
				break
			}
			continue
		}

		#partial switch k {
		case .L_Curly:
			curly_depth += 1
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

		prev_start := p.cur_tok.start
		advance(p)
		if !at_eof(p) && p.cur_tok.start <= prev_start {
			break
		}
	}

	return end_span(p, start)
}

// --- 16-byte Bogus AST node constructors ---

@(private, require_results)
make_bogus_rule :: proc(p: ^Parser, span: sp.Span, diag_idx: u32) -> ^css_ast.Bogus_Rule {
	return alloc_node(p, css_ast.Bogus_Rule{
		span       = span,
		diag_index = diag_idx,
	}, .Bogus_Rule)
}

@(private, require_results)
make_bogus_decl :: proc(p: ^Parser, span: sp.Span, diag_idx: u32) -> ^css_ast.Bogus_Decl {
	return alloc_node(p, css_ast.Bogus_Decl{
		span       = span,
		diag_index = diag_idx,
	}, .Bogus_Decl)
}

@(private, require_results)
make_bogus_selector :: proc(p: ^Parser, span: sp.Span, diag_idx: u32) -> ^css_ast.Bogus_Selector {
	return alloc_node(p, css_ast.Bogus_Selector{
		span       = span,
		diag_index = diag_idx,
	}, .Bogus_Selector)
}

@(private, require_results)
make_bogus_sub_selector :: proc(p: ^Parser, span: sp.Span, diag_idx: u32) -> ^css_ast.Bogus_Sub_Selector {
	return alloc_node(p, css_ast.Bogus_Sub_Selector{
		span       = span,
		diag_index = diag_idx,
	}, .Bogus_Sub_Selector)
}

@(private, require_results)
make_bogus_at_rule :: proc(p: ^Parser, span: sp.Span, diag_idx: u32) -> ^css_ast.Bogus_At_Rule {
	return alloc_node(p, css_ast.Bogus_At_Rule{
		span       = span,
		diag_index = diag_idx,
	}, .Bogus_At_Rule)
}
