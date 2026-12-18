#+vet explicit-allocators
package css_parser

import "base:intrinsics"
import sp "mimir:span"
import css_ast "mimir_css:ast"
import css_lexer "mimir_css:lexer"
import css_syntax "mimir_css:syntax"

// Compact 64-bit stop-token mask for parse_component_value_list.
@(private)
Token_Kind_Set :: bit_set[css_syntax.Token_Kind; u64]

#assert(len(css_syntax.Token_Kind) <= 64)

// Parse a single CSS component value (primitive token, Simple_Block_Value, Function_Value,
// 2025/2026 If_Function_Value, or 2025/2026 typed Attr_Function_Value).
@(private, require_results)
parse_component_value :: proc(
	p: ^Parser,
	stop_at_curly := false,
	decl_hints: ^css_ast.Decl_Flags = nil,
) -> css_ast.Component_Value {
	tok := p.cur_tok
	span := css_syntax.token_span(tok)
	base_flags := _token_to_value_flags(tok.flags)

	#partial switch tok.kind {
	case .Ident:
		advance(p)
		cv := css_ast.Component_Value{
			span  = span,
			kind  = .Ident,
			flags = base_flags,
		}
		if intrinsics.unlikely(.Escaped in tok.flags) {
			decoded := decode_ident(p, tok)
			cv.payload.decoded = alloc_decoded_string(p, span, decoded)
		}
		return cv

	case .Dashed_Ident:
		advance(p)
		cv := css_ast.Component_Value{
			span  = span,
			kind  = .Dashed_Ident,
			flags = base_flags,
		}
		if intrinsics.unlikely(.Escaped in tok.flags) {
			decoded := decode_ident(p, tok)
			cv.payload.decoded = alloc_decoded_string(p, span, decoded)
		}
		return cv

	case .Str:
		advance(p)
		cv := css_ast.Component_Value{
			span  = span,
			kind  = .String,
			flags = base_flags,
		}
		if intrinsics.unlikely(.Escaped in tok.flags) {
			decoded := decode_string(p, tok)
			cv.payload.decoded = alloc_decoded_string(p, span, decoded)
		}
		return cv

	case .Number:
		advance(p)
		num_slice := css_lexer.numeric_value_slice(string(p.lex.bytes), tok, p.base_offset)
		val := _parse_token_number(num_slice, tok.flags)
		return css_ast.Component_Value{
			span    = span,
			kind    = .Number,
			flags   = base_flags,
			payload = {num = val},
		}

	case .Percentage:
		advance(p)
		num_slice := css_lexer.numeric_value_slice(string(p.lex.bytes), tok, p.base_offset)
		val := _parse_token_number(num_slice, tok.flags)
		return css_ast.Component_Value{
			span    = span,
			kind    = .Percentage,
			flags   = base_flags,
			payload = {num = val},
		}

	case .Dimension:
		advance(p)
		text := string(p.lex.bytes)
		num_slice := css_lexer.numeric_value_slice(text, tok, p.base_offset)
		val := _parse_token_number(num_slice, tok.flags)
		unit_raw := css_lexer.dimension_unit_slice(text, tok, p.base_offset)
		unit_str := decode_ident_slice(p, unit_raw, .Escaped in tok.flags)
		unit_kind := css_syntax.lookup_unit(unit_str)
		return css_ast.Component_Value{
			span    = span,
			kind    = .Dimension,
			flags   = base_flags,
			unit    = unit_kind,
			aux     = u32(len(num_slice)),
			payload = {num = val},
		}

	case .Hash:
		advance(p)
		cv := css_ast.Component_Value{
			span  = span,
			kind  = .Hash,
			flags = base_flags,
		}
		if intrinsics.unlikely(.Escaped in tok.flags) {
			raw := token_raw(p, tok)
			body := raw[1:] if len(raw) > 1 else ""
			decoded := decode_ident_slice(p, body, true)
			cv.payload.decoded = alloc_decoded_string(p, span, decoded)
		}
		return cv

	case .Url:
		advance(p)
		cv := css_ast.Component_Value{
			span  = span,
			kind  = .Url,
			flags = base_flags,
		}
		if intrinsics.unlikely(.Escaped in tok.flags) {
			decoded := decode_url(p, tok)
			cv.payload.decoded = alloc_decoded_string(p, span, decoded)
		}
		return cv

	case .Unicode_Range:
		advance(p)
		return css_ast.Component_Value{
			span  = span,
			kind  = .Unicode_Range,
			flags = base_flags,
		}

	case .At_Keyword:
		advance(p)
		cv := css_ast.Component_Value{
			span  = span,
			kind  = .At_Keyword,
			flags = base_flags,
		}
		if intrinsics.unlikely(.Escaped in tok.flags) {
			raw := token_raw(p, tok)
			body := raw[1:] if len(raw) > 1 else ""
			decoded := decode_ident_slice(p, body, true)
			cv.payload.decoded = alloc_decoded_string(p, span, decoded)
		}
		return cv

	case .Function:
		return _parse_function_value(p, tok, base_flags, decl_hints)

	case .L_Paren:
		return _parse_simple_block_value(p, .Paren, .R_Paren, base_flags, decl_hints)

	case .L_Brack:
		return _parse_simple_block_value(p, .Brack, .R_Brack, base_flags, decl_hints)

	case .L_Curly:
		if stop_at_curly {
			return css_ast.Component_Value{
				span  = span,
				kind  = .Delim,
				flags = base_flags,
				delim = '{',
				aux   = u32(tok.kind),
			}
		}
		return _parse_simple_block_value(p, .Curly, .R_Curly, base_flags, decl_hints)

	case .Bad_Str, .Bad_Url, .Invalid:
		advance(p)
		return css_ast.Component_Value{
			span  = span,
			kind  = .Bogus,
			flags = base_flags,
			aux   = u32(tok.kind),
		}

	case .Delim:
		advance(p)
		return css_ast.Component_Value{
			span  = span,
			kind  = .Delim,
			flags = base_flags,
			delim = u8(tok.aux),
			aux   = u32(tok.kind),
		}

	case .Eof, .Host_Stop:
		return css_ast.Component_Value{
			span  = span,
			kind  = .Bogus,
			flags = base_flags,
		}
	}

	// Pre-glued punctuators & single-character operators preserved losslessly as .Delim + aux = Token_Kind.
	raw := token_raw(p, tok)
	first_byte: u8 = raw[0] if len(raw) > 0 else 0
	advance(p)
	return css_ast.Component_Value{
		span  = span,
		kind  = .Delim,
		flags = base_flags,
		delim = first_byte,
		aux   = u32(tok.kind),
	}
}

// Parse a sequence of Component_Value items until EOF, any token in stop_kinds, or `{` when stop_at_curly is true.
@(private, require_results)
parse_component_value_list :: proc(
	p: ^Parser,
	stop_kinds: Token_Kind_Set,
	stop_at_curly := false,
	decl_hints: ^css_ast.Decl_Flags = nil,
) -> []css_ast.Component_Value {
	buf: Small_Buf(css_ast.Component_Value, 8) = ---
	small_buf_init(&buf)

	for !at_eof(p) {
		k := p.cur_tok.kind
		if k in stop_kinds {
			break
		}
		if stop_at_curly && k == .L_Curly {
			break
		}

		prev_start := p.cur_tok.start
		cv := parse_component_value(p, stop_at_curly, decl_hints)
		small_buf_push(p, &buf, cv)

		// Early abort during speculative lookahead if if() was encountered (guaranteed Declaration).
		if intrinsics.unlikely(p.speculative && p.state.encountered_if_function) {
			break
		}
		if !at_eof(p) && p.cur_tok.start <= prev_start {
			advance(p)
		}
	}

	return small_buf_finish(p, &buf)
}

// Extract the decoded/raw identifier string of a .Ident or .Dashed_Ident Component_Value.
@(private, require_results)
component_value_ident_text :: proc "contextless" (p: ^Parser, cv: css_ast.Component_Value) -> string {
	if cv.kind != .Ident && cv.kind != .Dashed_Ident {
		return ""
	}
	if .Escaped in cv.flags && cv.payload.decoded != nil {
		return cv.payload.decoded.text
	}
	local, ok := sp.unshift(cv.span, p.base_offset)
	if !ok {
		return ""
	}
	res, slice_ok := sp.slice(local, string(p.lex.bytes))
	if !slice_ok {
		return ""
	}
	return res
}

// --- Internal value parsing helpers ---

@(private = "file", require_results)
_token_to_value_flags :: #force_inline proc "contextless" (tf: css_syntax.Token_Flags) -> css_ast.Value_Flags {
	out: css_ast.Value_Flags
	if .Preceding_Whitespace in tf {
		out += {.Preceding_Whitespace}
	}
	if .Escaped in tf {
		out += {.Escaped}
	}
	if .Hash_Id_Type in tf {
		out += {.Hash_Id_Type}
	}
	if .Number_Is_Float in tf {
		out += {.Number_Is_Float}
	}
	if .Number_Has_Sign in tf {
		out += {.Number_Has_Sign}
	}
	return out
}

@(private = "file", require_results)
_parse_simple_block_value :: proc(
	p: ^Parser,
	delim: css_ast.Block_Delim,
	close_kind: css_syntax.Token_Kind,
	base_flags: css_ast.Value_Flags,
	decl_hints: ^css_ast.Decl_Flags,
) -> css_ast.Component_Value {
	start := p.cur_tok.start
	if !enter_depth(p) {
		advance(p)
		return css_ast.Component_Value{
			span  = sp.from_bounds(start, p.prev_token_end),
			kind  = .Bogus,
			flags = base_flags,
		}
	}
	defer leave_depth(p)

	advance(p) // consume opening '(', '[', or '{'
	values := parse_component_value_list(p, {close_kind}, stop_at_curly = false, decl_hints = decl_hints)

	if !eat(p, close_kind) && !p.oom_hit && !(p.speculative && p.state.encountered_if_function) {
		_ = emit_error(
			p,
			css_syntax.DIAG_C_UNCLOSED_BLOCK,
			cur_span(p),
			"unclosed_simple_block",
			expected = css_syntax.token_kind_name(close_kind),
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
	}

	block_span := end_span(p, start)
	block := alloc_node(p, css_ast.Simple_Block_Value{
		span   = block_span,
		delim  = delim,
		values = values,
	}, .Simple_Block_Value)

	return css_ast.Component_Value{
		span    = block_span,
		kind    = .Simple_Block,
		flags   = base_flags,
		payload = {block = block},
	}
}

@(private = "file", require_results)
_parse_function_value :: proc(
	p: ^Parser,
	tok: css_syntax.Token,
	base_flags: css_ast.Value_Flags,
	decl_hints: ^css_ast.Decl_Flags,
) -> css_ast.Component_Value {
	start := tok.start
	raw_full := token_raw(p, tok)
	raw_name := raw_full[:len(raw_full) - 1] if len(raw_full) > 0 && raw_full[len(raw_full) - 1] == '(' else raw_full
	name_end := tok.end - 1 if tok.end > tok.start else tok.start
	name_span := sp.from_bounds(tok.start, name_end)
	is_dashed := css_lexer.token_is_dashed_function(tok)
	decoded_name := decode_ident_slice(p, raw_name, .Escaped in tok.flags)

	if !enter_depth(p) {
		advance(p)
		return css_ast.Component_Value{
			span  = css_syntax.token_span(tok),
			kind  = .Bogus,
			flags = base_flags,
		}
	}
	defer leave_depth(p)

	// 2025/2026 CSS Values L5 `if(...)`.
	if !is_dashed && css_syntax.ascii_ieq(decoded_name, "if") {
		p.state.encountered_if_function = true
		if decl_hints != nil {
			decl_hints^ += {.Has_If_Func}
		}
		if p.speculative {
			// Immediately abort speculation so block.odin rewinds and parses non-speculatively in O(N).
			advance(p)
			return css_ast.Component_Value{
				span  = css_syntax.token_span(tok),
				kind  = .Bogus,
				flags = base_flags,
			}
		}
		return _parse_if_function(p, tok, base_flags, decl_hints)
	}

	// 2025/2026 CSS Values L5 typed `attr(...)`.
	if !is_dashed && css_syntax.ascii_ieq(decoded_name, "attr") {
		return _parse_attr_function(p, tok, base_flags, decl_hints)
	}

	fn_flags := base_flags
	if is_dashed {
		fn_flags += {.Is_Custom_Func}
	} else if decl_hints != nil {
		if css_syntax.ascii_ieq(decoded_name, "var") {
			decl_hints^ += {.Has_Var_Ref}
		} else if _is_math_function_name(decoded_name) {
			decl_hints^ += {.Has_Calc}
		}
	}

	advance(p) // consume `name(`
	args := parse_component_value_list(p, {.R_Paren}, stop_at_curly = false, decl_hints = decl_hints)

	if !eat(p, .R_Paren) && !p.oom_hit && !(p.speculative && p.state.encountered_if_function) {
		_ = emit_error(
			p,
			css_syntax.DIAG_C_UNCLOSED_BLOCK,
			cur_span(p),
			"unclosed_function",
			expected = ")",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
	}

	fn_span := end_span(p, start)
	fn_node := alloc_node(p, css_ast.Function_Value{
		span      = fn_span,
		flags     = fn_flags,
		name_span = name_span,
		name      = decoded_name,
		args      = args,
	}, .Function_Value)

	return css_ast.Component_Value{
		span    = fn_span,
		kind    = .Function,
		flags   = fn_flags,
		payload = {func = fn_node},
	}
}

// Parse CSS Values L5 `if( [ <if-branch> ; ]* <if-branch> ;? )`.
// Semicolons inside `if(...)` separate branches and NEVER terminate the enclosing declaration.
@(private = "file", require_results)
_parse_if_function :: proc(
	p: ^Parser,
	fn_tok: css_syntax.Token,
	base_flags: css_ast.Value_Flags,
	decl_hints: ^css_ast.Decl_Flags,
) -> css_ast.Component_Value {
	start := fn_tok.start
	advance(p) // consume `if(`

	branches: Small_Buf(css_ast.If_Branch, 4) = ---
	small_buf_init(&branches)

	for !at_eof(p) && !at(p, .R_Paren) {
		if eat(p, .Semicolon) {
			continue
		}

		branch_start := p.cur_tok.start
		test_values := parse_component_value_list(
			p,
			{.Colon, .Semicolon, .R_Paren},
			stop_at_curly = false,
			decl_hints = nil,
		)
		test_span := end_span(p, branch_start)
		test_kind := _classify_if_test(p, test_values)

		result_values: []css_ast.Component_Value
		if eat(p, .Colon) {
			result_values = parse_component_value_list(
				p,
				{.Semicolon, .R_Paren},
				stop_at_curly = false,
				decl_hints = decl_hints,
			)
		} else {
			_ = emit_error(
				p,
				css_syntax.DIAG_C_INVALID_IF_FUNCTION,
				cur_span(p),
				"expected_if_branch_colon",
				expected = ":",
				found = css_syntax.token_kind_name(p.cur_tok.kind),
			)
		}

		branch_span := end_span(p, branch_start)
		small_buf_push(p, &branches, css_ast.If_Branch{
			span          = branch_span,
			test_span     = test_span,
			test_kind     = test_kind,
			test_values   = test_values,
			result_values = result_values,
		})

		if !eat(p, .Semicolon) {
			if !at(p, .R_Paren) && !at_eof(p) && p.cur_tok.start <= branch_start {
				advance(p)
			}
		}
	}

	if !eat(p, .R_Paren) && !p.oom_hit {
		_ = emit_error(
			p,
			css_syntax.DIAG_C_UNCLOSED_BLOCK,
			cur_span(p),
			"unclosed_if_function",
			expected = ")",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
	}

	fn_span := end_span(p, start)
	if_node := alloc_node(p, css_ast.If_Function_Value{
		span     = fn_span,
		flags    = base_flags,
		branches = small_buf_finish(p, &branches),
	}, .If_Function_Value)

	return css_ast.Component_Value{
		span    = fn_span,
		kind    = .If_Function,
		flags   = base_flags,
		payload = {if_fn = if_node},
	}
}

@(private = "file", require_results)
_classify_if_test :: proc "contextless" (p: ^Parser, test_values: []css_ast.Component_Value) -> css_ast.If_Test_Kind {
	if len(test_values) == 0 {
		return .Unknown
	}
	if len(test_values) == 1 {
		v := test_values[0]
		if v.kind == .Ident {
			if css_syntax.ascii_ieq(component_value_ident_text(p, v), "else") {
				return .Else
			}
			return .Unknown
		}
		if v.kind == .Function && v.payload.func != nil {
			name := v.payload.func.name
			if css_syntax.ascii_ieq(name, "style") {
				return .Style
			}
			if css_syntax.ascii_ieq(name, "media") {
				return .Media
			}
			if css_syntax.ascii_ieq(name, "supports") {
				return .Supports
			}
		}
		return .Unknown
	}
	return .Boolean_Expr
}

// Parse CSS Values L5 typed `attr( <attr-name> [ type(<syntax>) | raw-string | number | <unit> ]? [ , <fallback> ]? )`.
@(private = "file", require_results)
_parse_attr_function :: proc(
	p: ^Parser,
	fn_tok: css_syntax.Token,
	base_flags: css_ast.Value_Flags,
	decl_hints: ^css_ast.Decl_Flags,
) -> css_ast.Component_Value {
	start := fn_tok.start
	advance(p) // consume `attr(`

	ns_span := sp.SPAN_NONE
	name_span := sp.SPAN_NONE
	attr_name := ""

	// Optional namespace prefix: `ns|attr`, `*|attr`, or `|attr`.
	if at(p, .Pipe) {
		ns_span = cur_span(p)
		advance(p)
	} else if (at(p, .Ident) || at(p, .Star)) && !at_eof(p) {
		next := peek(p)
		if next.kind == .Pipe && !(.Preceding_Whitespace in next.flags) {
			ns_span = cur_span(p)
			advance(p) // consume ns / *
			advance(p) // consume |
		}
	}

	if css_syntax.kind_is_ident(p.cur_tok.kind) {
		name_span = cur_span(p)
		attr_name = decode_ident(p, p.cur_tok)
		advance(p)
	}

	type_kind := css_ast.Attr_Type_Kind.None
	unit_kind := css_syntax.Unit_Kind.Unknown
	type_values: []css_ast.Component_Value

	// Optional `<attr-type>` before `,` or `)`.
	if !at(p, .Comma) && !at(p, .R_Paren) && !at_eof(p) {
		if at(p, .Function) {
			t_tok := p.cur_tok
			t_raw_full := token_raw(p, t_tok)
			t_raw_name := t_raw_full[:len(t_raw_full) - 1] if len(t_raw_full) > 0 && t_raw_full[len(t_raw_full) - 1] == '(' else t_raw_full
			t_name := decode_ident_slice(p, t_raw_name, .Escaped in t_tok.flags)
			if css_syntax.ascii_ieq(t_name, "type") {
				type_kind = .Type_Syntax
				advance(p) // consume `type(`
				type_values = parse_component_value_list(p, {.R_Paren}, stop_at_curly = false, decl_hints = nil)
				if !eat(p, .R_Paren) && !p.oom_hit {
					_ = emit_error(
						p,
						css_syntax.DIAG_C_UNCLOSED_BLOCK,
						cur_span(p),
						"unclosed_attr_type",
						expected = ")",
						found = css_syntax.token_kind_name(p.cur_tok.kind),
					)
				}
			} else {
				type_values = parse_component_value_list(p, {.Comma, .R_Paren}, stop_at_curly = false, decl_hints = nil)
			}
		} else if at(p, .Ident) {
			t_tok := p.cur_tok
			t_name := decode_ident(p, t_tok)
			if css_syntax.ascii_ieq(t_name, "raw-string") || css_syntax.ascii_ieq(t_name, "string") {
				type_kind = .Raw_String
				cv := parse_component_value(p, stop_at_curly = false, decl_hints = nil)
				type_values = alloc_slice_clone(p, []css_ast.Component_Value{cv})
			} else if css_syntax.ascii_ieq(t_name, "number") {
				type_kind = .Number
				cv := parse_component_value(p, stop_at_curly = false, decl_hints = nil)
				type_values = alloc_slice_clone(p, []css_ast.Component_Value{cv})
			} else {
				type_kind = .Unit
				unit_kind = css_syntax.lookup_unit(t_name)
				cv := parse_component_value(p, stop_at_curly = false, decl_hints = nil)
				type_values = alloc_slice_clone(p, []css_ast.Component_Value{cv})
			}
		} else if at(p, .Percent) {
			type_kind = .Unit
			unit_kind = .Unknown
			cv := parse_component_value(p, stop_at_curly = false, decl_hints = nil)
			type_values = alloc_slice_clone(p, []css_ast.Component_Value{cv})
		} else {
			type_values = parse_component_value_list(p, {.Comma, .R_Paren}, stop_at_curly = false, decl_hints = nil)
		}
	}

	// Consume any stray tokens before `,` or `)` if present.
	if !at(p, .Comma) && !at(p, .R_Paren) && !at_eof(p) {
		extra := parse_component_value_list(p, {.Comma, .R_Paren}, stop_at_curly = false, decl_hints = nil)
		if len(type_values) == 0 {
			type_values = extra
		}
	}

	fallback: []css_ast.Component_Value
	if eat(p, .Comma) {
		fallback = parse_component_value_list(p, {.R_Paren}, stop_at_curly = false, decl_hints = decl_hints)
	}

	if !eat(p, .R_Paren) && !p.oom_hit && !(p.speculative && p.state.encountered_if_function) {
		_ = emit_error(
			p,
			css_syntax.DIAG_C_UNCLOSED_BLOCK,
			cur_span(p),
			"unclosed_attr_function",
			expected = ")",
			found = css_syntax.token_kind_name(p.cur_tok.kind),
		)
	}

	fn_span := end_span(p, start)
	attr_node := alloc_node(p, css_ast.Attr_Function_Value{
		span        = fn_span,
		flags       = base_flags,
		type_kind   = type_kind,
		unit_kind   = unit_kind,
		ns_span     = ns_span,
		name_span   = name_span,
		name        = attr_name,
		type_values = type_values,
		fallback    = fallback,
	}, .Attr_Function_Value)

	return css_ast.Component_Value{
		span    = fn_span,
		kind    = .Attr_Function,
		flags   = base_flags,
		payload = {attr_fn = attr_node},
	}
}

// Inline ASCII integer fast path for pre-validated lexer numeric tokens (<= 15 digits: exact in f64).
@(private = "file", require_results)
_parse_token_number :: #force_inline proc(num_slice: string, flags: css_syntax.Token_Flags) -> f64 {
	n := len(num_slice)
	if intrinsics.likely(!(.Number_Is_Float in flags) && n > 0 && n <= 16) {
		i := 0
		neg := false
		if .Number_Has_Sign in flags {
			neg = num_slice[0] == '-'
			i = 1
		}
		if n - i <= 15 {
			acc: u64 = 0
			#no_bounds_check for j in i ..< n {
				acc = acc * 10 + u64(num_slice[j] - '0')
			}
			v := f64(acc)
			return -v if neg else v
		}
	}
	val, _ := css_lexer.parse_css_number(num_slice)
	return val
}

@(private = "file", require_results)
_is_math_function_name :: proc "contextless" (name: string) -> bool {
	if len(name) < 3 || len(name) > 9 {
		return false
	}
	switch name[0] | 0x20 {
	case 'a':
		return css_syntax.ascii_ieq(name, "abs") ||
			css_syntax.ascii_ieq(name, "acos") ||
			css_syntax.ascii_ieq(name, "asin") ||
			css_syntax.ascii_ieq(name, "atan") ||
			css_syntax.ascii_ieq(name, "atan2")
	case 'c':
		return css_syntax.ascii_ieq(name, "calc") ||
			css_syntax.ascii_ieq(name, "clamp") ||
			css_syntax.ascii_ieq(name, "cos") ||
			css_syntax.ascii_ieq(name, "calc-size")
	case 'e':
		return css_syntax.ascii_ieq(name, "exp")
	case 'h':
		return css_syntax.ascii_ieq(name, "hypot")
	case 'l':
		return css_syntax.ascii_ieq(name, "log")
	case 'm':
		return css_syntax.ascii_ieq(name, "min") ||
			css_syntax.ascii_ieq(name, "max") ||
			css_syntax.ascii_ieq(name, "mod")
	case 'p':
		return css_syntax.ascii_ieq(name, "pow") ||
			css_syntax.ascii_ieq(name, "progress")
	case 'r':
		return css_syntax.ascii_ieq(name, "round") ||
			css_syntax.ascii_ieq(name, "rem")
	case 's':
		return css_syntax.ascii_ieq(name, "sin") ||
			css_syntax.ascii_ieq(name, "sqrt") ||
			css_syntax.ascii_ieq(name, "sign")
	case 't':
		return css_syntax.ascii_ieq(name, "tan")
	}
	return false
}
