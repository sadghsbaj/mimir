#+vet explicit-allocators
package css_parser

import sp "mimir:span"
import css_ast "mimir_css:ast"
import css_syntax "mimir_css:syntax"

// Parse a single CSS declaration `name: values [!important] [;]`.
// When allow_curly_stop is true (default), non-custom declarations stop before `{` per CSS Nesting L1
// so nested style rules like `a:hover { ... }` are never misparsed as declarations.
@(private, require_results)
parse_declaration :: proc(
	p: ^Parser,
	allow_curly_stop := true,
) -> (
	^css_ast.Declaration,
	bool,
) {
	if !css_syntax.kind_is_ident(p.cur_tok.kind) {
		return nil, false
	}

	start := p.cur_tok.start
	name_tok := p.cur_tok
	is_custom := name_tok.kind == .Dashed_Ident
	name_span := css_syntax.token_span(name_tok)
	name := decode_ident(p, name_tok)

	flags: css_ast.Decl_Flags
	if is_custom {
		flags += {.Is_Custom_Property}
		if !p.speculative {
			p.sheet_flags += {.Has_Custom_Props}
		}
	}
	if .Escaped in name_tok.flags {
		flags += {.Name_Escaped}
	}
	if !is_custom {
		if has_dialect(p, .Css_Modules) && css_syntax.ascii_ieq(name, "composes") {
			flags += {.Is_Composes}
		}
		if p.in_function_rule && css_syntax.ascii_ieq(name, "result") {
			flags += {.Is_Result_Descriptor}
		}
	}

	advance(p) // consume property name

	// Tailwind v4 wildcard custom properties (`--*: initial;`, `--color-*: initial;`).
	if is_custom && has_dialect(p, .Tailwind_V4) && at(p, .Star) && !(.Preceding_Whitespace in p.cur_tok.flags) {
		star_tok := p.cur_tok
		advance(p)
		name_span = sp.merge(name_span, css_syntax.token_span(star_tok))
		if .Name_Escaped in flags {
			buf := make([]u8, len(name) + 1, p.alloc)
			if len(buf) == len(name) + 1 {
				copy(buf, name)
				buf[len(name)] = '*'
				name = string(buf)
			} else {
				handle_oom(p)
			}
		} else if p.sf != nil {
			raw_start := name_span.start - p.base_offset
			raw_end := name_span.end - p.base_offset
			if raw_end <= u32(len(p.sf.text)) {
				name = p.sf.text[raw_start:raw_end]
			}
		}
	}

	if !eat(p, .Colon) {
		_ = emit_error(
			p,
			css_syntax.DIAG_C_EXPECTED_TOKEN,
			cur_span(p),
			"expected_declaration_colon",
			expected = ":",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
		return nil, false
	}

	stop_curly := allow_curly_stop && !is_custom
	values := parse_component_value_list(
		p,
		{.Semicolon, .R_Curly},
		stop_at_curly = stop_curly,
		decl_hints = &flags,
	)

	// Abort early if speculative lookahead encountered if() (caller will rewind & parse non-speculatively).
	if p.speculative && p.state.encountered_if_function {
		return nil, false
	}

	// If a non-custom declaration stopped at `{`, this is NOT a cleanly terminated declaration.
	if stop_curly && at(p, .L_Curly) {
		if !p.speculative {
			_ = emit_error(
				p,
				css_syntax.DIAG_C_INVALID_DECLARATION,
				cur_span(p),
				"unexpected_block_in_declaration",
				found = "{",
			)
		}
		return nil, false
	}

	// Detect and strip trailing `!important` (exact span preserved in important_span).
	important_span := sp.SPAN_NONE
	if len(values) >= 2 {
		v_imp := values[len(values) - 1]
		v_bang := values[len(values) - 2]
		if v_bang.kind == .Delim && v_bang.delim == '!' && v_imp.kind == .Ident {
			if css_syntax.ascii_ieq(component_value_ident_text(p, v_imp), "important") {
				flags += {.Is_Important}
				important_span = sp.merge(v_bang.span, v_imp.span)
				if len(values) == 2 {
					values = nil
				} else {
					values = values[:len(values) - 2]
				}
			}
		}
	}

	if eat(p, .Semicolon) {
		flags += {.Has_Semicolon}
	}

	decl := alloc_node(p, css_ast.Declaration{
		span           = end_span(p, start),
		flags          = flags,
		name_span      = name_span,
		important_span = important_span,
		name           = name,
		values         = values,
	}, .Declaration)

	return decl, true
}
