#+vet explicit-allocators
package css_parser

import "core:mem"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import css_ast "mimir_css:ast"
import css_lexer "mimir_css:lexer"
import css_syntax "mimir_css:syntax"

// Default recursion nesting guard when Css_Parse_Options.max_recursion_depth == 0.
DEFAULT_MAX_RECURSION_DEPTH :: u32(512)

// Default error-recovery limit when Css_Parse_Options.max_recoveries == 0.
DEFAULT_MAX_RECOVERIES :: u32(64)

// Configuration for CSS parsing; zero value {} is a standard `.css` stylesheet with
// max_recursion_depth = 512, max_recoveries = 64, comment collection enabled, and token retention off.
Css_Parse_Options :: struct {
	source_opts:         css_syntax.Css_Source_Options,
	retain_tokens:       bool,
	attach_comments:     bool,
	skip_comments:       bool,
	host_stop_tag:       string,
	max_recursion_depth: u32,
	max_recoveries:      u32,
}

// Complete output of parsing a CSS stylesheet or embedded style fragment.
// All AST nodes, slices, comments, and tokens live in the parse arena.
Parse_Result :: struct {
	sheet:           ^css_ast.Stylesheet,
	tokens:          []css_syntax.Token,
	has_errors:      bool,
	has_fatal_error: bool,
	oom_hit:         bool,
}

// Output of parse_selector_list_string convenience helper.
Selector_Parse_Result :: struct {
	selectors:  []css_ast.Complex_Selector,
	has_errors: bool,
	oom_hit:    bool,
}

// Output of parse_declaration_list_string convenience helper.
Declaration_List_Parse_Result :: struct {
	declarations: []^css_ast.Declaration,
	has_errors:   bool,
	oom_hit:      bool,
}

// Internal recursive-descent CSS parser allocated on stack; all AST/scratch allocations live in `a`.
// Cache line 0 (bytes 0..63) packs the hottest cursor, arena, allocator, depth, and dialect fields.
@(private)
Parser :: struct {
	// Cache line 0 (bytes 0..63)
	cur_tok:          css_syntax.Token,
	prev_token_end:   u32,
	a:                ^arena.Arena,
	alloc:            mem.Allocator,
	next_node_id:     u32,
	depth:            u32,
	max_depth:        u32,
	base_offset:      u32,
	source_opts:      css_syntax.Css_Source_Options,
	lookahead_len:    u8,
	in_function_rule: bool,
	fatal_error_set:  bool,
	oom_hit:          bool,

	// Cache line 1+: warm metadata, diagnostic sink, options, lookahead cache, and token retention
	present_kinds:    css_ast.Css_Node_Kind_Set,
	speculative:      bool,
	bag:              ^diag.Diag_Bag,
	sf:               ^source.Source_File,
	initial_diag_len: int,
	sheet_flags:      css_ast.Stylesheet_Flags,
	recovery_count:   u32,
	max_recoveries:   u32,
	opts:             Css_Parse_Options,
	lookahead:        [2]css_syntax.Token,
	lookahead_cp:     [2]css_lexer.Lexer_Checkpoint,
	tokens:           [dynamic]css_syntax.Token,

	// Embedded CSS lexer & auxiliary parser state
	lex:              css_lexer.Lexer,
	state:            Parser_State,
}

#assert(offset_of(Parser, present_kinds) <= 64)

// Parse sf as a CSS stylesheet or embedded style fragment into arena a, pushing diagnostics to bag.
@(require_results)
parse :: proc(
	a: ^arena.Arena,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag,
	opts: Css_Parse_Options = {},
) -> Parse_Result {
	p: Parser = ---
	_parser_init(&p, a, sf, bag, opts)

	text_len := u32(len(p.lex.bytes))
	sheet_span := sp.from_bounds(p.base_offset, p.base_offset + text_len)

	sheet: ^css_ast.Stylesheet
	if a != nil {
		sheet, _ = arena.alloc_clone(a, css_ast.Stylesheet{
			span      = sheet_span,
			id        = css_syntax.NODE_ID_ROOT,
			source_id = sf.id if sf != nil else sp.SOURCE_ID_NONE,
			embedding = opts.source_opts.embedding,
		})
	}
	p.present_kinds += {.Stylesheet}

	p.cur_tok = css_lexer.next_token(&p.lex)

	if sheet == nil {
		handle_oom(&p)
		return Parse_Result{
			sheet           = nil,
			tokens          = nil,
			has_errors      = true,
			has_fatal_error = true,
			oom_hit         = true,
		}
	}

	items: []css_ast.Block_Item
	switch opts.source_opts.embedding {
	case .Stylesheet, .Embedded_Style:
		items = parse_top_level_items(&p)
	case .Inline_Declarations:
		items = parse_inline_declarations(&p)
	case .Styled_Snippet:
		items = parse_styled_snippet_items(&p)
	}

	if p.oom_hit {
		// Ensure no pointers to _OOM_ZERO_SINK can ever escape into the returned Stylesheet.
		sheet.span = sheet_span
		sheet.node_count = 1
		sheet.flags = p.sheet_flags + {.Has_Errors}
		sheet.present_kinds = {.Stylesheet}
		sheet.items = nil
		sheet.comments = nil
		sheet.comment_table = {}
		return Parse_Result{
			sheet           = sheet,
			tokens          = nil,
			has_errors      = true,
			has_fatal_error = true,
			oom_hit         = true,
		}
	}

	// For Embedded_Style stopped at a host tag (e.g. `</style>`), clamp stylesheet end to host stop offset.
	if opts.source_opts.embedding == .Embedded_Style && p.cur_tok.kind == .Host_Stop {
		sheet_span = sp.from_bounds(p.base_offset, p.cur_tok.start)
	}

	has_errs := _has_new_errors(&p)
	if has_errs {
		p.sheet_flags += {.Has_Errors}
	}

	sheet.span = sheet_span
	sheet.node_count = p.next_node_id
	sheet.flags = p.sheet_flags
	sheet.present_kinds = p.present_kinds
	sheet.items = items

	if !opts.skip_comments {
		flush_lookahead(&p)
		trivia := css_lexer.lexer_comments(&p.lex)
		if opts.attach_comments {
			if !attach_comments(a, sf, sheet, trivia) {
				handle_oom(&p)
				sheet.flags = p.sheet_flags
			}
		} else if len(trivia) > 0 {
			converted, ok := to_ast_comments(a, sf, trivia)
			if ok {
				sheet.comments = converted
			} else {
				handle_oom(&p)
				sheet.flags = p.sheet_flags
			}
		}
	}

	return Parse_Result{
		sheet           = sheet,
		tokens          = p.tokens[:] if opts.retain_tokens else nil,
		has_errors      = has_errs || p.oom_hit,
		has_fatal_error = p.fatal_error_set,
		oom_hit         = p.oom_hit,
	}
}

// Parse an embedded CSS section [range.start, range.end) of host_sf, preserving exact host-file byte offsets.
@(require_results)
parse_section :: proc(
	a: ^arena.Arena,
	host_sf: ^source.Source_File,
	range: sp.Span,
	bag: ^diag.Diag_Bag,
	opts: Css_Parse_Options = {},
) -> Parse_Result {
	host_base := host_sf.desc.base_offset if host_sf != nil else 0
	host_text := host_sf.text if host_sf != nil else ""
	max_host_len := uint(max(u32) - 1 - host_base) if host_base < max(u32) - 1 else 0
	text_len := u32(min(uint(len(host_text)), max_host_len))

	local_start: u32 = 0
	if range.start > host_base {
		local_start = min(range.start - host_base, text_len)
	}
	local_end: u32 = 0
	if range.end > host_base {
		local_end = min(range.end - host_base, text_len)
	}
	if local_end < local_start {
		local_end = local_start
	}

	desc := host_sf.desc if host_sf != nil else {}
	desc.base_offset = host_base + local_start

	sec_sf := source.Source_File{
		text = host_text[local_start:local_end],
		path = host_sf.path if host_sf != nil else "",
		desc = desc,
		id   = host_sf.id if host_sf != nil else sp.SOURCE_ID_NONE,
	}
	return parse(a, &sec_sf, bag, opts)
}

// Convenience helper: parse a standalone CSS selector list from a string into arena a.
@(require_results)
parse_selector_list_string :: proc(
	a: ^arena.Arena,
	text: string,
	bag: ^diag.Diag_Bag = nil,
	opts: Css_Parse_Options = {},
	allow_relative := false,
) -> Selector_Parse_Result {
	sf := source.Source_File{
		text = text,
		id   = sp.SOURCE_ID_NONE,
	}
	p: Parser = ---
	_parser_init(&p, a, &sf, bag, opts)
	p.cur_tok = css_lexer.next_token(&p.lex)

	sels := parse_selector_list(&p, allow_relative = allow_relative, forgiving = false, stop_at_r_paren = false)
	if !at_eof(&p) && !p.oom_hit {
		_ = emit_error(
			&p,
			css_syntax.DIAG_C_UNEXPECTED_TOKEN,
			cur_span(&p),
			"trailing_tokens_in_selector_list",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
	}

	if p.oom_hit {
		return Selector_Parse_Result{
			selectors  = nil,
			has_errors = true,
			oom_hit    = true,
		}
	}

	return Selector_Parse_Result{
		selectors  = sels,
		has_errors = _has_new_errors(&p),
		oom_hit    = false,
	}
}

// Convenience helper: parse a standalone CSS declaration list from a string into arena a.
@(require_results)
parse_declaration_list_string :: proc(
	a: ^arena.Arena,
	text: string,
	bag: ^diag.Diag_Bag = nil,
	opts: Css_Parse_Options = {},
) -> Declaration_List_Parse_Result {
	sf := source.Source_File{
		text = text,
		id   = sp.SOURCE_ID_NONE,
	}
	p: Parser = ---
	_parser_init(&p, a, &sf, bag, opts)
	p.cur_tok = css_lexer.next_token(&p.lex)

	decls: Small_Buf(^css_ast.Declaration, 8) = ---
	small_buf_init(&decls)

	for !at_eof(&p) && !p.fatal_error_set {
		loop_start := p.cur_tok.start
		if eat(&p, .Semicolon) {
			continue
		}
		decl, ok := parse_declaration(&p, allow_curly_stop = false)
		if ok && decl != nil {
			small_buf_push(&p, &decls, decl)
		} else if !p.oom_hit && !p.fatal_error_set {
			if !check_recovery_budget(&p) {
				break
			}
			_ = emit_error(
				&p,
				css_syntax.DIAG_C_INVALID_DECLARATION,
				cur_span(&p),
				"invalid_declaration",
				found = css_syntax.token_kind_name(p.cur_tok.kind),
			)
			_ = recover_until_semicolon_or_block_end(&p)
		}
		if !at_eof(&p) && !p.fatal_error_set && p.cur_tok.start <= loop_start {
			advance(&p)
		}
	}

	if p.oom_hit {
		return Declaration_List_Parse_Result{
			declarations = nil,
			has_errors   = true,
			oom_hit      = true,
		}
	}

	return Declaration_List_Parse_Result{
		declarations = small_buf_finish(&p, &decls),
		has_errors   = _has_new_errors(&p),
		oom_hit      = false,
	}
}

// --- Internal helpers ---

@(private)
_parser_init :: proc(
	p: ^Parser,
	a: ^arena.Arena,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag,
	opts: Css_Parse_Options,
) {
	alloc := arena.allocator(a) if a != nil else {}
	base := sf.desc.base_offset if sf != nil else 0

	p.cur_tok = {}
	p.prev_token_end = base
	p.a = a
	p.alloc = alloc
	p.next_node_id = 1
	p.depth = 0
	p.max_depth = opts.max_recursion_depth if opts.max_recursion_depth > 0 else DEFAULT_MAX_RECURSION_DEPTH
	p.base_offset = base
	p.source_opts = opts.source_opts
	p.lookahead_len = 0
	p.speculative = false
	p.in_function_rule = false
	p.fatal_error_set = false
	p.oom_hit = false

	p.present_kinds = {}
	p.bag = bag
	p.sf = sf
	p.initial_diag_len = len(bag.items) if bag != nil else 0
	p.sheet_flags = {}
	if sf != nil && sf.has_bom {
		p.sheet_flags += {.Has_Bom}
	}
	p.recovery_count = 0
	p.max_recoveries = opts.max_recoveries if opts.max_recoveries > 0 else DEFAULT_MAX_RECOVERIES
	p.opts = opts
	p.tokens = {}
	p.tokens.allocator = alloc

	state_init(&p.state)

	lex_opts := css_lexer.Lexer_Options{
		source_opts   = opts.source_opts,
		skip_comments = opts.skip_comments,
		host_stop_tag = opts.host_stop_tag,
	}
	css_lexer.init(&p.lex, sf, bag, lex_opts, alloc)
}

@(private = "file", require_results)
_has_new_errors :: proc "contextless" (p: ^Parser) -> bool {
	if p.fatal_error_set || p.oom_hit {
		return true
	}
	if p.bag == nil {
		return false
	}
	for i in p.initial_diag_len ..< len(p.bag.items) {
		if p.bag.items[i].severity == .Error {
			return true
		}
	}
	return false
}
