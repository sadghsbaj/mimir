#+vet explicit-allocators
package parser

import "core:mem"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import "mimir:lexer"
import "mimir:source"
import sp "mimir:span"
import "mimir:syntax"

// Default recursion nesting guard when Parse_Options.max_recursion_depth == 0.
DEFAULT_MAX_RECURSION_DEPTH :: u32(512)

// Default statement-sync recovery limit when Parse_Options.max_recoveries == 0.
DEFAULT_MAX_RECOVERIES :: u32(64)

// Error recovery strategy for malformed syntax.
Recovery_Mode :: enum u8 {
	Fail_Fast       = 0,
	Sync_Statements = 1,
}

// Parser configuration; zero value {} is the canonical default (parens preserved,
// module record built, regex literals validated, fail-fast recovery, token retention and comment attachment off).
Parse_Options :: struct {
	omit_parens:                   bool,
	retain_tokens:                 bool,
	attach_comments:               bool,
	skip_module_record:            bool,
	skip_regex_validation:         bool,
	allow_return_outside_function: bool,
	allow_v8_intrinsics:           bool,
	recovery_mode:                 Recovery_Mode,
	max_recursion_depth:           u32,
	max_recoveries:                u32,
}

// Complete output of parsing a source file or embedded script section.
// All AST nodes, slices, comments, tokens, and Module_Record containers live in the parse arena.
Parse_Result :: struct {
	program:               ^ast.Program,
	module_record:         syntax.Module_Record,
	has_module_record:     bool,
	tokens:                []lexer.Token,
	irregular_whitespaces: []sp.Span,
	has_errors:            bool,
	has_fatal_error:       bool,
}

// Complete output of parsing a standalone or embedded host expression.
Expr_Parse_Result :: struct {
	expr:            ast.Expr,
	end_offset:      u32,
	stop_token:      lexer.Token_Kind,
	has_errors:      bool,
	has_fatal_error: bool,
}

// Internal recursive-descent parser state allocated on stack; all AST/scratch allocations live in `a`.
@(private)
Parser :: struct {
	a:                      ^arena.Arena,
	alloc:                  mem.Allocator,
	sf:                     ^source.Source_File,
	bag:                    ^diag.Diag_Bag,
	lex:                    lexer.Lexer,
	cur_tok:                lexer.Token,
	prev_token_end:         u32,
	base_offset:            u32,
	ctx:                    Context,
	state:                  Parser_State,
	module_builder:         Module_Record_Builder,
	opts:                   Parse_Options,
	next_node_id:           u32,
	present_kinds:          ast.Ast_Kind_Set,
	program_flags:          syntax.Program_Flags,
	depth:                  u32,
	max_depth:              u32,
	recovery_count:         u32,
	max_recoveries:         u32,
	fatal_error_set:        bool,
	fatal_diag:             diag.Diagnostic,
	fatal_diag_pos:         int,
	initial_diag_len:       int,
	shared_invalid_expr:    ^ast.Invalid_Expr,
	shared_invalid_stmt:    ^ast.Invalid_Stmt,
	shared_invalid_binding: ^ast.Invalid_Binding,
	shared_invalid_ts_type: ^ast.Invalid_Ts_Type,
	is_ts_flag:             bool,
	is_dts_flag:            bool,
	is_jsx_flag:            bool,
}

// Parse sf as a full ECMAScript/TypeScript Program into arena a, pushing diagnostics to bag.
@(require_results)
parse :: proc(
	a: ^arena.Arena,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag,
	opts: Parse_Options = {},
) -> Parse_Result {
	p: Parser
	_parser_init(&p, a, sf, bag, opts, {})

	text_len := u32(len(sf.text)) if sf != nil else 0
	prog_span := sp.from_bounds(p.base_offset, p.base_offset + text_len)
	prog, _ := arena.alloc_clone(a, ast.Program{
		span        = prog_span,
		id          = syntax.NODE_ID_ROOT,
		scope_id    = syntax.SCOPE_ID_NONE,
		source_desc = sf.desc if sf != nil else {},
		source_id   = sf.id if sf != nil else sp.SOURCE_ID_NONE,
	})
	p.present_kinds += {.Program}

	p.cur_tok = lexer.first_token(&p.lex)

	hashbang: ^ast.Hashbang
	if p.cur_tok.kind == .Hashbang {
		hb_span := lexer.token_span(p.cur_tok)
		hb_raw := lexer.token_raw(&p.lex, p.cur_tok)
		hb_val := hb_raw[2:] if len(hb_raw) >= 2 else ""
		hashbang = alloc_node(&p, ast.Hashbang{
			span  = hb_span,
			value = hb_val,
		}, .Hashbang)
		p.program_flags += {.Has_Hashbang}
		p.prev_token_end = p.cur_tok.end
		p.cur_tok = lexer.first_token_without_hashbang(&p.lex)
	}

	directives, body := parse_program_body(&p)
	check_unfinished_errors(&p)

	if p.fatal_error_set && opts.recovery_mode == .Fail_Fast {
		if p.bag != nil {
			diag.bag_rewind(p.bag, p.fatal_diag_pos)
			p.fatal_diag.flags += {.Fatal}
			diag.bag_push(p.bag, p.fatal_diag)
		}
		empty_prog := _alloc_empty_program(a, sf, p.base_offset)
		if opts.attach_comments {
			empty_prog.comments = to_ast_comments(&p)
			attach_program_comments(a, sf, empty_prog)
		}
		return Parse_Result{
			program               = empty_prog,
			has_module_record     = false,
			tokens                = lexer.lexer_tokens(&p.lex) if opts.retain_tokens else nil,
			irregular_whitespaces = lexer.lexer_irregular_whitespaces(&p.lex),
			has_errors            = true,
			has_fatal_error       = true,
		}
	}

	is_module := (sf != nil && sf.desc.module_kind == .Module) || p.state.has_module_syntax
	if is_module {
		p.program_flags += {.Is_Module}
	}

	mr: syntax.Module_Record
	has_mr := false
	if !opts.skip_module_record {
		mr = module_builder_build(&p.module_builder, &p)
		has_mr = true
		if len(mr.dynamic_imports) > 0 {
			p.program_flags += {.Has_Dynamic_Import}
		}
	}

	comments := to_ast_comments(&p)

	prog.span = prog_span
	prog.node_count = p.next_node_id
	prog.flags = p.program_flags
	prog.present_kinds = p.present_kinds
	prog.hashbang = hashbang
	prog.directives = directives
	prog.body = body
	prog.comments = comments
	if opts.attach_comments {
		attach_program_comments(a, sf, prog)
	}

	return Parse_Result{
		program               = prog,
		module_record         = mr,
		has_module_record     = has_mr,
		tokens                = lexer.lexer_tokens(&p.lex) if opts.retain_tokens else nil,
		irregular_whitespaces = lexer.lexer_irregular_whitespaces(&p.lex),
		has_errors            = _has_new_errors(&p),
		has_fatal_error       = p.fatal_error_set,
	}
}

// Parse sf as a standalone ECMAScript/TypeScript expression into arena a.
@(require_results)
parse_expression :: proc(
	a: ^arena.Arena,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag,
	opts: Parse_Options = {},
) -> Expr_Parse_Result {
	p: Parser
	_parser_init(&p, a, sf, bag, opts, {})

	p.cur_tok = lexer.first_token_without_hashbang(&p.lex)
	expr := parse_expr(&p)
	check_unfinished_errors(&p)

	if p.cur_tok.kind != .Eof && !p.fatal_error_set {
		unexpected(&p)
	}

	if p.fatal_error_set && opts.recovery_mode == .Fail_Fast {
		if p.bag != nil {
			diag.bag_rewind(p.bag, p.fatal_diag_pos)
			p.fatal_diag.flags += {.Fatal}
			diag.bag_push(p.bag, p.fatal_diag)
		}
		diag_idx := u32(len(p.bag.items) - 1) if (p.bag != nil && len(p.bag.items) > 0) else 0
		if p.shared_invalid_expr != nil {
			p.shared_invalid_expr.diag_index = diag_idx
		}
		return Expr_Parse_Result{
			expr            = make_invalid_expr(&p, sp.empty_at(p.base_offset), diag_idx),
			end_offset      = p.prev_token_end,
			stop_token      = p.cur_tok.kind,
			has_errors      = true,
			has_fatal_error = true,
		}
	}

	return Expr_Parse_Result{
		expr            = expr,
		end_offset      = p.prev_token_end,
		stop_token      = p.cur_tok.kind,
		has_errors      = _has_new_errors(&p),
		has_fatal_error = p.fatal_error_set,
	}
}

// Parse an embedded script section [range.start, range.end) of host_sf, preserving host-file byte offsets.
@(require_results)
parse_section :: proc(
	a: ^arena.Arena,
	host_sf: ^source.Source_File,
	range: sp.Span,
	section_desc: source.Source_Descriptor,
	bag: ^diag.Diag_Bag,
	opts: Parse_Options = {},
) -> Parse_Result {
	host_base := host_sf.desc.base_offset if host_sf != nil else 0
	host_text := host_sf.text if host_sf != nil else ""
	text_len := u32(len(host_text))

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

	desc := section_desc
	desc.base_offset = host_base + local_start

	sec_sf := source.Source_File{
		text = host_text[local_start:local_end],
		path = host_sf.path if host_sf != nil else "",
		desc = desc,
		id   = host_sf.id if host_sf != nil else sp.SOURCE_ID_NONE,
	}
	return parse(a, &sec_sf, bag, opts)
}

// Parse an embedded expression starting at host byte start_offset until a stop_set delimiter or EOF.
// Returns exact host-file end_offset so host template scanners resume cleanly at stop_token.
@(require_results)
parse_expression_until :: proc(
	a: ^arena.Arena,
	host_sf: ^source.Source_File,
	start_offset: u32,
	stop_set: lexer.Host_Stop_Set,
	section_desc: source.Source_Descriptor,
	bag: ^diag.Diag_Bag,
	opts: Parse_Options = {},
) -> Expr_Parse_Result {
	host_base := host_sf.desc.base_offset if host_sf != nil else 0
	host_text := host_sf.text if host_sf != nil else ""
	text_len := u32(len(host_text))

	local_start: u32 = 0
	if start_offset > host_base {
		local_start = min(start_offset - host_base, text_len)
	}

	desc := section_desc
	desc.base_offset = host_base + local_start

	sec_sf := source.Source_File{
		text = host_text[local_start:],
		path = host_sf.path if host_sf != nil else "",
		desc = desc,
		id   = host_sf.id if host_sf != nil else sp.SOURCE_ID_NONE,
	}

	p: Parser
	_parser_init(&p, a, &sec_sf, bag, opts, stop_set)

	p.cur_tok = lexer.first_token_without_hashbang(&p.lex)
	expr := parse_expr(&p)
	check_unfinished_errors(&p)

	if p.cur_tok.kind != .Host_Stop && p.cur_tok.kind != .Eof && !p.fatal_error_set {
		unexpected(&p)
	}

	end_off := p.cur_tok.start
	if p.cur_tok.kind != .Host_Stop && p.cur_tok.kind != .Eof {
		end_off = p.prev_token_end
	}

	if p.fatal_error_set && opts.recovery_mode == .Fail_Fast {
		if p.bag != nil {
			diag.bag_rewind(p.bag, p.fatal_diag_pos)
			p.fatal_diag.flags += {.Fatal}
			diag.bag_push(p.bag, p.fatal_diag)
		}
		diag_idx := u32(len(p.bag.items) - 1) if (p.bag != nil && len(p.bag.items) > 0) else 0
		if p.shared_invalid_expr != nil {
			p.shared_invalid_expr.diag_index = diag_idx
		}
		return Expr_Parse_Result{
			expr            = make_invalid_expr(&p, sp.empty_at(p.base_offset), diag_idx),
			end_offset      = end_off,
			stop_token      = p.cur_tok.kind,
			has_errors      = true,
			has_fatal_error = true,
		}
	}

	return Expr_Parse_Result{
		expr            = expr,
		end_offset      = end_off,
		stop_token      = p.cur_tok.kind,
		has_errors      = _has_new_errors(&p),
		has_fatal_error = p.fatal_error_set,
	}
}

// --- Internal helpers ---

@(private)
_parser_init :: proc(
	p: ^Parser,
	a: ^arena.Arena,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag,
	opts: Parse_Options,
	host_stops: lexer.Host_Stop_Set,
) {
	alloc := arena.allocator(a)
	base := sf.desc.base_offset if sf != nil else 0
	desc := sf.desc if sf != nil else {}

	p^ = Parser{
		a                = a,
		alloc            = alloc,
		sf               = sf,
		bag              = bag,
		prev_token_end   = base,
		base_offset      = base,
		ctx              = default_context(desc, opts),
		opts             = opts,
		next_node_id     = 1,
		max_depth        = opts.max_recursion_depth if opts.max_recursion_depth > 0 else DEFAULT_MAX_RECURSION_DEPTH,
		max_recoveries   = opts.max_recoveries if opts.max_recoveries > 0 else DEFAULT_MAX_RECOVERIES,
		initial_diag_len = len(bag.items) if bag != nil else 0,
		is_ts_flag       = source.descriptor_is_ts(desc),
		is_dts_flag      = source.descriptor_is_dts(desc),
		is_jsx_flag      = source.descriptor_is_jsx(desc),
	}

	state_init(&p.state, alloc)
	if !opts.skip_module_record {
		module_builder_init(&p.module_builder, alloc)
	}

	lex_opts := lexer.Lexer_Options{
		collect_tokens = opts.retain_tokens,
		host_stops     = host_stops,
	}
	_ = lexer.init(&p.lex, sf, bag, lex_opts, alloc)
}

@(private = "file", require_results)
_alloc_empty_program :: proc(
	a: ^arena.Arena,
	sf: ^source.Source_File,
	base_offset: u32,
) -> ^ast.Program {
	prog, _ := arena.alloc_clone(a, ast.Program{
		span          = sp.from_bounds(base_offset, base_offset),
		id            = syntax.NODE_ID_ROOT,
		scope_id      = syntax.SCOPE_ID_NONE,
		node_count    = 1,
		source_desc   = sf.desc if sf != nil else {},
		source_id     = sf.id if sf != nil else sp.SOURCE_ID_NONE,
		present_kinds = {.Program},
	})
	return prog
}

@(private = "file", require_results)
_has_new_errors :: proc "contextless" (p: ^Parser) -> bool {
	if p.fatal_error_set {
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
