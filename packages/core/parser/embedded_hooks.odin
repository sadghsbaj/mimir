#+vet explicit-allocators
package parser

import "base:intrinsics"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import "mimir:lexer"
import "mimir:source"
import sp "mimir:span"

// Output of parsing a host-embedded expression prefix without rejecting trailing tokens.
Prefix_Expr_Result :: struct {
	expr:            ast.Expr,
	end_offset:      u32,
	next_tok:        lexer.Token,
	has_errors:      bool,
	has_fatal_error: bool,
}

// Output of parsing a host-embedded JS/TS binding pattern prefix (with optional TS type annotation).
Prefix_Binding_Result :: struct {
	pattern:         ast.Binding_Pattern,
	type_ann:        ^ast.Ts_Type_Annotation,
	end_offset:      u32,
	next_tok:        lexer.Token,
	has_errors:      bool,
	has_fatal_error: bool,
}

// Output of parsing a host-embedded variable declaration (`const`/`let`/`var`/`using`) until a stop delimiter.
Var_Decl_Result :: struct {
	decl:            ^ast.Variable_Declaration,
	end_offset:      u32,
	next_tok:        lexer.Token,
	has_errors:      bool,
	has_fatal_error: bool,
}

// Output of parsing a host-embedded parameterized template header (`name[<T>](params)`).
Snippet_Header_Result :: struct {
	name:            string,
	name_span:       sp.Span,
	type_params:     ^ast.Ts_Type_Parameter_Declaration,
	params:          ^ast.Formal_Parameters,
	end_offset:      u32,
	next_tok:        lexer.Token,
	has_errors:      bool,
	has_fatal_error: bool,
}

// Output of parsing a bare TypeScript type parameter list section (`T extends Foo, U = Bar`).
Ts_Type_Params_Result :: struct {
	type_params:     ^ast.Ts_Type_Parameter_Declaration,
	has_errors:      bool,
	has_fatal_error: bool,
}

// Reusable embedded expression parser session that amortizes the ~1.8 KB Parser+Lexer
// initialization across all `{...}` expressions within a single host file (Astro/Svelte/Vue).
// Re-entrant invocations (e.g. from `host_primary_expr_hook` while an outer expression is live)
// lazily chain to a reusable `nested` session in the same arena so even nested JSX expressions
// avoid full stack-local Parser initialization.
Embedded_Session :: struct {
	p:            Parser,
	sf:           source.Source_File,
	host_sf:      ^source.Source_File,
	section_desc: source.Source_Descriptor,
	a:            ^arena.Arena,
	bag:          ^diag.Diag_Bag,
	opts:         Parse_Options,
	nested:       ^Embedded_Session,
	initialized:  bool,
	in_use:       bool,
}

// Initialize a reusable Embedded_Session once per host file.
embedded_session_init :: proc(
	sess: ^Embedded_Session,
	a: ^arena.Arena,
	host_sf: ^source.Source_File,
	section_desc: source.Source_Descriptor,
	bag: ^diag.Diag_Bag,
	opts: Parse_Options = {},
) {
	sess.a = a
	sess.host_sf = host_sf
	sess.section_desc = section_desc
	sess.bag = bag
	sess.opts = opts
	sess.opts.skip_module_record = true
	sess.nested = nil
	sess.in_use = false
	sess.sf = _make_sub_source_from_offset(host_sf, host_sf.desc.base_offset if host_sf != nil else 0, section_desc)
	_parser_init(&sess.p, a, &sess.sf, bag, sess.opts, {})
	sess.initialized = true
}

@(private = "file", cold, require_results)
_embedded_session_acquire_nested :: #force_no_inline proc(sess: ^Embedded_Session) -> ^Embedded_Session {
	if sess.nested != nil {
		return sess.nested
	}
	sub, err := arena.alloc_uninit(sess.a, Embedded_Session)
	if err != nil {
		return nil
	}
	embedded_session_init(sub, sess.a, sess.host_sf, sess.section_desc, sess.bag, sess.opts)
	sess.nested = sub
	return sub
}

// Parse an embedded expression prefix using `sess`, resetting only hot cursor state (~80 B)
// instead of re-initializing a full 1.8 KB Parser+Lexer. When `end_offset > start_offset`,
// bounds the sub-source slice at `end_offset` (zero duplicate Source_File construction).
@(require_results)
embedded_session_parse_expression_prefix :: proc(
	sess: ^Embedded_Session,
	start_offset: u32,
	stop_set: lexer.Host_Stop_Set,
	end_offset: u32 = 0,
	allow_sequence := true,
	allow_await := false,
	disallow_ts_as := false,
) -> Prefix_Expr_Result {
	if sess == nil || sess.a == nil || !sess.initialized {
		return Prefix_Expr_Result{
			end_offset      = start_offset,
			has_errors      = true,
			has_fatal_error = true,
		}
	}

	// Re-entrant call from inside `host_primary_expr_hook`: lazily reuse a chained session
	// in the same arena, falling back to stack-local Parser only if arena allocation fails.
	if sess.in_use {
		if sub := _embedded_session_acquire_nested(sess); sub != nil {
			return embedded_session_parse_expression_prefix(
				sub,
				start_offset,
				stop_set,
				end_offset = end_offset,
				allow_sequence = allow_sequence,
				allow_await = allow_await,
				disallow_ts_as = disallow_ts_as,
			)
		}
		if end_offset > start_offset {
			bounded := _make_sub_source_from_range(sess.host_sf, sp.from_bounds(start_offset, end_offset), sess.section_desc)
			return parse_expression_prefix(
				sess.a,
				&bounded,
				start_offset,
				stop_set,
				sess.section_desc,
				sess.bag,
				sess.opts,
				allow_sequence = allow_sequence,
				allow_await = allow_await,
				disallow_ts_as = disallow_ts_as,
			)
		}
		return parse_expression_prefix(
			sess.a,
			sess.host_sf,
			start_offset,
			stop_set,
			sess.section_desc,
			sess.bag,
			sess.opts,
			allow_sequence = allow_sequence,
			allow_await = allow_await,
			disallow_ts_as = disallow_ts_as,
		)
	}

	sess.in_use = true
	defer sess.in_use = false

	host_sf := sess.host_sf
	host_base := host_sf.desc.base_offset if host_sf != nil else 0
	host_text := host_sf.text if host_sf != nil else ""
	text_len := u32(len(host_text))

	local_start: u32 = 0
	if start_offset > host_base {
		local_start = min(start_offset - host_base, text_len)
	}
	local_end := text_len
	if end_offset > start_offset {
		if end_offset > host_base {
			local_end = min(end_offset - host_base, text_len)
		} else {
			local_end = local_start
		}
		if local_end < local_start {
			local_end = local_start
		}
	}

	new_base := host_base + local_start
	sess.sf.text = host_text[local_start:local_end]
	sess.sf.desc.base_offset = new_base

	p := &sess.p
	p.prev_token_end = new_base
	p.next_node_id = 1
	p.depth = 0
	p.base_offset = new_base
	p.ctx = default_context(sess.sf.desc, sess.opts)
	if allow_await {
		p.ctx = (p.ctx | {.Await}) - {.Disallow_Await_Expr}
	}
	if disallow_ts_as {
		p.ctx += {.Disallow_As_Expr}
	}
	p.fatal_error_set = false
	p.initial_diag_len = len(p.bag.items) if p.bag != nil else 0
	p.program_flags = {}
	p.recovery_count = 0
	p.fatal_diag_pos = 0
	p.shared_invalid_expr = nil
	p.shared_invalid_stmt = nil
	p.shared_invalid_binding = nil
	p.shared_invalid_ts_type = nil
	p.oom_hit = false
	state_reset_reuse(&p.state)
	lexer.reset_for_sub_source(&p.lex, &sess.sf, stop_set)

	p.cur_tok = lexer.first_token_without_hashbang(&p.lex)

	prev_ctx := ctx_with(p, {}, {.Decorator, .Disallow_Arrow_Return_Type})
	expr: ast.Expr
	if allow_sequence {
		start := cur_start(p)
		first := parse_assignment_expression_or_higher(p)
		if at(p, .Comma) && !has_fatal_error(p) {
			expr = parse_sequence_expr_rest(p, start, first)
		} else {
			expr = first
		}
	} else {
		expr = parse_assignment_expression_or_higher(p)
	}
	ctx_restore(p, prev_ctx)

	check_unfinished_errors(p)
	end_off := _embedded_end_offset(p)

	if p.oom_hit {
		_rewind_fatal_diag(p, sess.opts)
		return Prefix_Expr_Result{
			expr            = nil,
			end_offset      = end_off,
			next_tok        = p.cur_tok,
			has_errors      = true,
			has_fatal_error = true,
		}
	}

	if p.fatal_error_set && sess.opts.recovery_mode == .Fail_Fast {
		_rewind_fatal_diag(p, sess.opts)
		diag_idx := _last_bag_idx(p.bag)
		if p.shared_invalid_expr != nil {
			p.shared_invalid_expr.diag_index = diag_idx
		}
		return Prefix_Expr_Result{
			expr            = make_invalid_expr(p, sp.empty_at(p.base_offset), diag_idx),
			end_offset      = end_off,
			next_tok        = p.cur_tok,
			has_errors      = true,
			has_fatal_error = true,
		}
	}

	return Prefix_Expr_Result{
		expr            = expr,
		end_offset      = end_off,
		next_tok        = p.cur_tok,
		has_errors      = _embedded_has_new_errors(p),
		has_fatal_error = p.fatal_error_set,
	}
}

// Parse an embedded expression prefix starting at host byte start_offset without emitting
// unexpected-token diagnostics on trailing host tokens (e.g. `as`, `,`, `then`, `}`).
// When allow_sequence is false, parses AssignmentExpression; when allow_await is true, enables
// `await` expressions; when disallow_ts_as is true, stops before top-level TS `as` assertions.
@(require_results)
parse_expression_prefix :: proc(
	a: ^arena.Arena,
	host_sf: ^source.Source_File,
	start_offset: u32,
	stop_set: lexer.Host_Stop_Set,
	section_desc: source.Source_Descriptor,
	bag: ^diag.Diag_Bag,
	opts: Parse_Options = {},
	allow_sequence := true,
	allow_await := false,
	disallow_ts_as := false,
) -> Prefix_Expr_Result {
	if a == nil {
		return Prefix_Expr_Result{
			end_offset      = start_offset,
			has_errors      = true,
			has_fatal_error = true,
		}
	}

	sec_sf := _make_sub_source_from_offset(host_sf, start_offset, section_desc)

	p: Parser = ---
	_parser_init(&p, a, &sec_sf, bag, opts, stop_set)
	if allow_await {
		p.ctx = (p.ctx | {.Await}) - {.Disallow_Await_Expr}
	}
	if disallow_ts_as {
		p.ctx += {.Disallow_As_Expr}
	}

	p.cur_tok = lexer.first_token_without_hashbang(&p.lex)

	prev_ctx := ctx_with(&p, {}, {.Decorator, .Disallow_Arrow_Return_Type})
	expr: ast.Expr
	if allow_sequence {
		start := cur_start(&p)
		first := parse_assignment_expression_or_higher(&p)
		if at(&p, .Comma) && !has_fatal_error(&p) {
			expr = parse_sequence_expr_rest(&p, start, first)
		} else {
			expr = first
		}
	} else {
		expr = parse_assignment_expression_or_higher(&p)
	}
	ctx_restore(&p, prev_ctx)

	check_unfinished_errors(&p)
	end_off := _embedded_end_offset(&p)

	if p.oom_hit {
		_rewind_fatal_diag(&p, opts)
		return Prefix_Expr_Result{
			expr            = nil,
			end_offset      = end_off,
			next_tok        = p.cur_tok,
			has_errors      = true,
			has_fatal_error = true,
		}
	}

	if p.fatal_error_set && opts.recovery_mode == .Fail_Fast {
		_rewind_fatal_diag(&p, opts)
		diag_idx := _last_bag_idx(p.bag)
		if p.shared_invalid_expr != nil {
			p.shared_invalid_expr.diag_index = diag_idx
		}
		return Prefix_Expr_Result{
			expr            = make_invalid_expr(&p, sp.empty_at(p.base_offset), diag_idx),
			end_offset      = end_off,
			next_tok        = p.cur_tok,
			has_errors      = true,
			has_fatal_error = true,
		}
	}

	return Prefix_Expr_Result{
		expr            = expr,
		end_offset      = end_off,
		next_tok        = p.cur_tok,
		has_errors      = _embedded_has_new_errors(&p),
		has_fatal_error = p.fatal_error_set,
	}
}

// Parse a host-embedded JS/TS binding pattern prefix (e.g. `{ a, b = 1 }: Foo`, `[x, ...rest]`, `item`)
// starting at host byte start_offset without rejecting trailing host tokens.
@(require_results)
parse_binding_pattern_prefix :: proc(
	a: ^arena.Arena,
	host_sf: ^source.Source_File,
	start_offset: u32,
	stop_set: lexer.Host_Stop_Set,
	section_desc: source.Source_Descriptor,
	bag: ^diag.Diag_Bag,
	opts: Parse_Options = {},
) -> Prefix_Binding_Result {
	if a == nil {
		return Prefix_Binding_Result{
			end_offset      = start_offset,
			has_errors      = true,
			has_fatal_error = true,
		}
	}

	sec_sf := _make_sub_source_from_offset(host_sf, start_offset, section_desc)

	p: Parser = ---
	_parser_init(&p, a, &sec_sf, bag, opts, stop_set)
	p.cur_tok = lexer.first_token_without_hashbang(&p.lex)

	pat := parse_binding_pattern(&p)
	type_ann: ^ast.Ts_Type_Annotation
	if !has_fatal_error(&p) && is_ts(&p) {
		type_ann = parse_ts_type_annotation(&p)
	}

	check_unfinished_errors(&p)
	end_off := _embedded_end_offset(&p)

	if p.oom_hit {
		_rewind_fatal_diag(&p, opts)
		return Prefix_Binding_Result{
			pattern         = nil,
			type_ann        = nil,
			end_offset      = end_off,
			next_tok        = p.cur_tok,
			has_errors      = true,
			has_fatal_error = true,
		}
	}

	if p.fatal_error_set && opts.recovery_mode == .Fail_Fast {
		_rewind_fatal_diag(&p, opts)
		diag_idx := _last_bag_idx(p.bag)
		if p.shared_invalid_binding != nil {
			p.shared_invalid_binding.diag_index = diag_idx
		}
		return Prefix_Binding_Result{
			pattern         = make_invalid_binding(&p, sp.empty_at(p.base_offset), diag_idx),
			type_ann        = nil,
			end_offset      = end_off,
			next_tok        = p.cur_tok,
			has_errors      = true,
			has_fatal_error = true,
		}
	}

	return Prefix_Binding_Result{
		pattern         = pat,
		type_ann        = type_ann,
		end_offset      = end_off,
		next_tok        = p.cur_tok,
		has_errors      = _embedded_has_new_errors(&p),
		has_fatal_error = p.fatal_error_set,
	}
}

// Parse a host-embedded variable declaration (`const ...`, `let ...`, `var ...`, `using ...`,
// or post-keyword declarator list when has_keyword is false) starting at host byte start_offset,
// stopping cleanly at stop_set or EOF without requiring a trailing semicolon.
@(require_results)
parse_var_decl_until :: proc(
	a: ^arena.Arena,
	host_sf: ^source.Source_File,
	start_offset: u32,
	stop_set: lexer.Host_Stop_Set,
	section_desc: source.Source_Descriptor,
	bag: ^diag.Diag_Bag,
	opts: Parse_Options = {},
	allow_await := false,
	has_keyword := true,
	kind: ast.Variable_Decl_Kind = .Const,
) -> Var_Decl_Result {
	if a == nil {
		return Var_Decl_Result{
			end_offset      = start_offset,
			has_errors      = true,
			has_fatal_error = true,
		}
	}

	sec_sf := _make_sub_source_from_offset(host_sf, start_offset, section_desc)

	p: Parser = ---
	_parser_init(&p, a, &sec_sf, bag, opts, stop_set)
	if allow_await {
		p.ctx = (p.ctx | {.Await}) - {.Disallow_Await_Expr}
	}

	p.cur_tok = lexer.first_token_without_hashbang(&p.lex)

	decl: ^ast.Variable_Declaration
	if has_keyword {
		decl_kind: ast.Variable_Decl_Kind
		valid_kw := true
		#partial switch cur_kind(&p) {
		case .Const:
			decl_kind = .Const
		case .Let:
			decl_kind = .Let
		case .Var:
			decl_kind = .Var
		case .Using:
			decl_kind = .Using
		case .Await:
			if is_await_using_declaration(&p) {
				decl_kind = .Await_Using
			} else {
				valid_kw = false
			}
		case:
			valid_kw = false
		}

		if valid_kw {
			decl = parse_variable_declaration(&p, decl_kind, false)
		} else {
			_ = _fail_or_error(
				&p,
				diag.Diagnostic{
					span     = lexer.token_span(p.cur_tok),
					code     = diag.DIAG_P_EXPECTED_TOKEN,
					severity = .Error,
					tag      = "expected_variable_declaration",
					expected = "const",
					found    = token_display_name(&p, p.cur_tok),
				},
			)
		}
	} else {
		decl = parse_variable_declaration_after_keyword(&p, kind, false, false, cur_start(&p))
	}

	if !has_fatal_error(&p) && eat(&p, .Semicolon) {
		if decl != nil && !p.oom_hit {
			decl.span = enclose_span(end_span(&p, decl.span.start), decl.span)
		}
	}

	check_unfinished_errors(&p)

	if p.cur_tok.kind != .Host_Stop && p.cur_tok.kind != .Eof && !p.fatal_error_set {
		unexpected(&p)
	}

	end_off := _embedded_end_offset(&p)

	if p.oom_hit || (p.fatal_error_set && opts.recovery_mode == .Fail_Fast) {
		_rewind_fatal_diag(&p, opts)
		return Var_Decl_Result{
			decl            = nil,
			end_offset      = end_off,
			next_tok        = p.cur_tok,
			has_errors      = true,
			has_fatal_error = true,
		}
	}

	return Var_Decl_Result{
		decl            = decl,
		end_offset      = end_off,
		next_tok        = p.cur_tok,
		has_errors      = _embedded_has_new_errors(&p),
		has_fatal_error = p.fatal_error_set,
	}
}

// Parse a host-embedded parameterized template header `name[<T extends Foo>](param1: T, param2 = 1)`
// starting at host byte start_offset until stop_set or EOF.
@(require_results)
parse_snippet_header_until :: proc(
	a: ^arena.Arena,
	host_sf: ^source.Source_File,
	start_offset: u32,
	stop_set: lexer.Host_Stop_Set,
	section_desc: source.Source_Descriptor,
	bag: ^diag.Diag_Bag,
	opts: Parse_Options = {},
) -> Snippet_Header_Result {
	if a == nil {
		return Snippet_Header_Result{
			end_offset      = start_offset,
			has_errors      = true,
			has_fatal_error = true,
		}
	}

	sec_sf := _make_sub_source_from_offset(host_sf, start_offset, section_desc)

	p: Parser = ---
	_parser_init(&p, a, &sec_sf, bag, opts, stop_set)
	p.cur_tok = lexer.first_token_without_hashbang(&p.lex)

	name_ident := parse_binding_identifier(&p)
	name := name_ident.name if name_ident != nil else ""
	name_span := name_ident.span if name_ident != nil else sp.empty_at(p.base_offset)

	type_params: ^ast.Ts_Type_Parameter_Declaration
	if !has_fatal_error(&p) && is_ts(&p) && at(&p, .L_Angle) {
		type_params = parse_ts_type_parameters(&p, false, true)
	}

	params: ^ast.Formal_Parameters
	if !has_fatal_error(&p) {
		params = parse_formal_parameters(&p, .Unique_Formal)
	}

	check_unfinished_errors(&p)

	if p.cur_tok.kind != .Host_Stop && p.cur_tok.kind != .Eof && !p.fatal_error_set {
		unexpected(&p)
	}

	end_off := _embedded_end_offset(&p)

	if p.oom_hit || (p.fatal_error_set && opts.recovery_mode == .Fail_Fast) {
		_rewind_fatal_diag(&p, opts)
		return Snippet_Header_Result{
			name            = "",
			name_span       = sp.empty_at(p.base_offset),
			type_params     = nil,
			params          = nil,
			end_offset      = end_off,
			next_tok        = p.cur_tok,
			has_errors      = true,
			has_fatal_error = true,
		}
	}

	return Snippet_Header_Result{
		name            = name,
		name_span       = name_span,
		type_params     = type_params,
		params          = params,
		end_offset      = end_off,
		next_tok        = p.cur_tok,
		has_errors      = _embedded_has_new_errors(&p),
		has_fatal_error = p.fatal_error_set,
	}
}

// Parse a bare TypeScript type parameter list section [range.start, range.end) of host_sf
// (e.g. `<script lang="ts" generics="T extends Record<string, unknown>, U = string">`),
// returning a Ts_Type_Parameter_Declaration with exact host-file byte spans.
@(require_results)
parse_ts_type_params_section :: proc(
	a: ^arena.Arena,
	host_sf: ^source.Source_File,
	range: sp.Span,
	bag: ^diag.Diag_Bag,
	opts: Parse_Options = {},
) -> Ts_Type_Params_Result {
	if a == nil {
		return Ts_Type_Params_Result{
			type_params     = nil,
			has_errors      = true,
			has_fatal_error = true,
		}
	}

	sec_sf := _make_sub_source_from_range(host_sf, range, source.descriptor_ts(.Module))

	p: Parser = ---
	_parser_init(&p, a, &sec_sf, bag, opts, {})
	p.cur_tok = lexer.first_token_without_hashbang(&p.lex)

	start := cur_start(&p)
	param_slice, _ := parse_ts_type_parameter_list(&p, false, true)
	check_unfinished_errors(&p)

	if p.cur_tok.kind != .Eof && !p.fatal_error_set {
		unexpected(&p)
	}

	span: sp.Span
	if len(param_slice) == 0 {
		span = sp.from_bounds(p.base_offset, p.base_offset + u32(len(sec_sf.text)))
		if !p.fatal_error_set {
			_ = error_at(
				&p,
				diag.DIAG_T_INVALID_TYPE_PARAM,
				span,
				"empty_type_parameter_list",
				expected = "type_parameter",
			)
		}
	} else {
		span = end_span(&p, start)
		if intrinsics.unlikely(has_any_error(&p)) {
			for pr in param_slice {
				if pr != nil {
					span = enclose_span(span, pr.span)
				}
			}
		}
	}

	decl: ^ast.Ts_Type_Parameter_Declaration
	if !p.oom_hit && !(p.fatal_error_set && opts.recovery_mode == .Fail_Fast) {
		decl = alloc_node(&p, ast.Ts_Type_Parameter_Declaration{
			span   = span,
			params = param_slice,
		}, .Ts_Type_Parameter_Declaration)
	}

	if p.oom_hit || (p.fatal_error_set && opts.recovery_mode == .Fail_Fast) {
		_rewind_fatal_diag(&p, opts)
		return Ts_Type_Params_Result{
			type_params     = nil,
			has_errors      = true,
			has_fatal_error = true,
		}
	}

	return Ts_Type_Params_Result{
		type_params     = decl,
		has_errors      = _embedded_has_new_errors(&p),
		has_fatal_error = p.fatal_error_set,
	}
}

// --- File-private helpers ---

@(private = "file", require_results)
_make_sub_source_from_offset :: proc "contextless" (
	host_sf: ^source.Source_File,
	start_offset: u32,
	section_desc: source.Source_Descriptor,
) -> source.Source_File {
	host_base := host_sf.desc.base_offset if host_sf != nil else 0
	host_text := host_sf.text if host_sf != nil else ""
	text_len := u32(len(host_text))

	local_start: u32 = 0
	if start_offset > host_base {
		local_start = min(start_offset - host_base, text_len)
	}

	desc := section_desc
	desc.base_offset = host_base + local_start

	return source.Source_File{
		text = host_text[local_start:],
		path = host_sf.path if host_sf != nil else "",
		desc = desc,
		id   = host_sf.id if host_sf != nil else sp.SOURCE_ID_NONE,
	}
}

@(private = "file", require_results)
_make_sub_source_from_range :: proc "contextless" (
	host_sf: ^source.Source_File,
	range: sp.Span,
	section_desc: source.Source_Descriptor,
) -> source.Source_File {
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

	return source.Source_File{
		text = host_text[local_start:local_end],
		path = host_sf.path if host_sf != nil else "",
		desc = desc,
		id   = host_sf.id if host_sf != nil else sp.SOURCE_ID_NONE,
	}
}

@(private = "file", require_results)
_embedded_end_offset :: proc "contextless" (p: ^Parser) -> u32 {
	if p.cur_tok.kind == .Host_Stop || p.cur_tok.kind == .Eof {
		return p.cur_tok.start
	}
	return p.prev_token_end
}

@(private = "file")
_rewind_fatal_diag :: proc(p: ^Parser, opts: Parse_Options) {
	if p.bag != nil && opts.recovery_mode == .Fail_Fast {
		diag.bag_rewind(p.bag, p.fatal_diag_pos)
		p.fatal_diag.flags += {.Fatal}
		diag.bag_push(p.bag, p.fatal_diag)
	}
}

@(private = "file", require_results)
_last_bag_idx :: proc "contextless" (bag: ^diag.Diag_Bag) -> u32 {
	if bag != nil && len(bag.items) > 0 {
		return u32(len(bag.items) - 1)
	}
	return 0
}

@(private = "file", require_results)
_embedded_has_new_errors :: proc "contextless" (p: ^Parser) -> bool {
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
