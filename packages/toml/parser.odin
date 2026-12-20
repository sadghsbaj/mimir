#+vet explicit-allocators
package mimir_toml

import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"

// Parse a TOML v1.0.0 Source_File into arena `a`, pushing any diagnostics to `bag`.
// Preserves host-coordinate byte spans via `sf.desc.base_offset` and skips UTF-8 BOM at offset 0.
@(require_results)
parse :: proc(
	a: ^arena.Arena,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag = nil,
	opts: Parse_Options = {},
) -> Parse_Result {
	src := sf.text if sf != nil else ""
	source_id := sf.id if sf != nil else sp.SOURCE_ID_NONE
	base_offset := sf.desc.base_offset if sf != nil else 0

	if uint(len(src)) > uint(sp.MAX_SOURCE_LEN) ||
	   u64(base_offset) + u64(len(src)) > u64(max(u32) - 1) {
		if bag != nil {
			err_span := sp.empty_at(base_offset) if base_offset < max(u32) else sp.SPAN_EMPTY
			tag := "toml.file_too_large" if uint(len(src)) > uint(sp.MAX_SOURCE_LEN) else "toml.span_overflow"
			diag.bag_push(bag, diag.Diagnostic{
				span      = err_span,
				source_id = source_id,
				code      = DIAG_M_UNEXPECTED_TOKEN,
				severity  = .Error,
				flags     = {.Fatal},
				tag       = tag,
				hint      = "input length or base_offset exceeds 32-bit span bounds",
			})
		}
		return Parse_Result{
			doc        = nil,
			has_errors = true,
			oom_hit    = false,
		}
	}

	elem_stage: [ELEM_STAGE_CAP]Value = ---
	key_stage: [KEY_STAGE_CAP]Key_Seg = ---

	p: Parser
	parser_init(&p, a, src, source_id, base_offset, bag, opts, elem_stage[:], key_stage[:])

	doc_span := sp.from_bounds(base_offset, base_offset + u32(len(src)))
	if a == nil {
		lexer_emit_oom(&p.lex)
		return Parse_Result{
			doc        = nil,
			has_errors = true,
			oom_hit    = true,
		}
	}

	doc, doc_err := arena.alloc_clone(a, Document{
		span      = doc_span,
		source_id = source_id,
	})
	if doc_err != nil {
		lexer_emit_oom(&p.lex)
		return Parse_Result{
			doc        = nil,
			has_errors = true,
			oom_hit    = true,
		}
	}

	root := parser_alloc_table(&p, .Root, doc_span, sp.SPAN_NONE)
	if root == nil {
		doc.has_errors = true
		doc.oom_hit = true
		return Parse_Result{
			doc        = doc,
			has_errors = true,
			oom_hit    = true,
		}
	}

	doc.root = root
	p.root = root
	p.active_table = root

	parse_document(&p)

	doc.comments = p.lex.comments
	doc.has_errors = p.lex.has_errors
	doc.oom_hit = p.lex.oom_hit

	return Parse_Result{
		doc        = doc,
		has_errors = p.lex.has_errors,
		oom_hit    = p.lex.oom_hit,
	}
}

// Convenience wrapper that parses an in-memory TOML v1.0.0 string into arena `a`.
@(require_results)
parse_string :: proc(
	a: ^arena.Arena,
	text: string,
	bag: ^diag.Diag_Bag = nil,
	opts: Parse_Options = {},
) -> Parse_Result {
	sf, err := source.from_string(sp.SOURCE_ID_FIRST, "<string>", text, {})
	if err != nil {
		if bag != nil {
			diag.bag_push(bag, diag.Diagnostic{
				span      = sp.SPAN_EMPTY,
				source_id = sp.SOURCE_ID_FIRST,
				code      = DIAG_M_UNEXPECTED_TOKEN,
				severity  = .Error,
				flags     = {.Fatal},
				tag       = "toml.file_too_large",
				hint      = "input exceeds maximum supported source length",
			})
		}
		return Parse_Result{
			doc        = nil,
			has_errors = true,
			oom_hit    = false,
		}
	}
	return parse(a, &sf, bag, opts)
}

// =============================================================================
// Internal Parser State & Top-Level Loop
// =============================================================================

@(private = "file")
ELEM_STAGE_CAP :: 64

@(private = "file")
KEY_STAGE_CAP :: 32

@(private = "file")
Parser :: struct {
	lex:                Lexer,
	root:               ^Table,
	active_table:       ^Table,
	depth:              u32,
	active_table_depth: u32,
	max_depth:          u32,
	hash_seed:          u64,
	table_seq:          u64,
	elem_stage:         []Value,
	elem_stage_len:     u32,
	key_stage:          []Key_Seg,
	key_stage_len:      u32,
}

@(private = "file")
Key_Seg :: struct {
	key:  string,
	span: sp.Span,
}

@(private = "file")
parser_init :: proc(
	p: ^Parser,
	a: ^arena.Arena,
	src: string,
	source_id: sp.Source_Id,
	base_offset: u32,
	bag: ^diag.Diag_Bag,
	opts: Parse_Options,
	elem_stage: []Value,
	key_stage: []Key_Seg,
) {
	p^ = {}
	req_depth := opts.max_depth if opts.max_depth > 0 else DEFAULT_MAX_DEPTH
	p.max_depth = min(req_depth, MAX_ALLOWED_DEPTH)
	p.hash_seed = make_hash_seed(uintptr(p), len(src))
	p.elem_stage = elem_stage
	p.key_stage = key_stage
	lexer_init(&p.lex, a, src, source_id, base_offset, bag, opts)
}

@(private = "file")
parse_document :: proc(p: ^Parser) {
	for !lexer_at_eof(&p.lex) && !lexer_stopped(&p.lex) {
		lexer_skip_ws_comments_newlines(&p.lex)
		if lexer_at_eof(&p.lex) || lexer_stopped(&p.lex) {
			break
		}

		b := lexer_peek(&p.lex)
		if b == '[' {
			parse_table_header(p)
			continue
		}

		parse_top_level_keyval(p)
	}
}

// =============================================================================
// Table Headers: [a.b.c] and [[a.b.c]]
// =============================================================================

@(private = "file")
parse_table_header :: proc(p: ^Parser) {
	header_start := p.lex.pos
	is_array := false
	if lexer_peek_at(&p.lex, 1) == '[' {
		is_array = true
		p.lex.pos += 2
	} else {
		p.lex.pos += 1
	}

	key_base := p.key_stage_len
	defer p.key_stage_len = key_base
	k_start, k_count, k_ok := parse_key_path(p, base_depth = 0, is_header = true)
	if !k_ok {
		if !lexer_stopped(&p.lex) {
			lexer_skip_to_next_line(&p.lex)
		}
		return
	}

	lexer_skip_ws(&p.lex)
	if is_array {
		if lexer_peek(&p.lex) != ']' || lexer_peek_at(&p.lex, 1) != ']' {
			err_pos := p.lex.pos
			lexer_emit_error(
				&p.lex,
				DIAG_M_UNCLOSED_DELIM,
				lexer_span(&p.lex, header_start, max(err_pos, header_start + 2)),
				"toml.expected_array_table_close",
				"']]'",
				"",
				"array-of-tables header must close with ']]'",
			)
			lexer_skip_to_next_line(&p.lex)
			return
		}
		p.lex.pos += 2
	} else {
		if lexer_peek(&p.lex) != ']' {
			err_pos := p.lex.pos
			lexer_emit_error(
				&p.lex,
				DIAG_M_UNCLOSED_DELIM,
				lexer_span(&p.lex, header_start, max(err_pos, header_start + 1)),
				"toml.expected_table_close",
				"']'",
				"",
				"table header must close with ']'",
			)
			lexer_skip_to_next_line(&p.lex)
			return
		}
		p.lex.pos += 1
	}

	header_span := lexer_span(&p.lex, header_start, p.lex.pos)
	expect_end_of_line(p, "table header")
	if lexer_stopped(&p.lex) {
		return
	}

	segs := p.key_stage[k_start:k_start + k_count]
	target: ^Table
	if is_array {
		target = resolve_array_table_header(p, segs, header_span)
	} else {
		target = resolve_standard_table_header(p, segs, header_span)
	}

	if target != nil {
		p.active_table = target
		p.active_table_depth = k_count
	} else if !lexer_stopped(&p.lex) {
		// Isolate subsequent keys in this invalid section from unrelated earlier tables.
		scratch := parser_alloc_table(p, .Standard, header_span, header_span)
		if scratch != nil {
			p.active_table = scratch
			p.active_table_depth = 0
		}
	}
}

@(private = "file", require_results)
resolve_header_parent :: proc(
	p: ^Parser,
	segs: []Key_Seg,
	header_span: sp.Span,
) -> (^Table, bool) {
	cur := p.root
	for i in 0 ..< len(segs) - 1 {
		seg := segs[i]
		idx, found := table_find_index(cur, seg.key)
		if !found {
			sub := parser_alloc_table(p, .Implicit_Super, header_span, sp.SPAN_NONE)
			if sub == nil {
				return nil, false
			}
			v := Value{span = header_span, kind = .Table}
			v.table = sub
			if !table_insert(p, cur, Entry{
				key      = seg.key,
				key_span = seg.span,
				value    = v,
				span     = header_span,
			}) {
				return nil, false
			}
			cur = sub
			continue
		}

		entry := &cur.entries[idx]
		if entry.value.kind == .Table && entry.value.table != nil {
			sub := entry.value.table
			if sub.closed || sub.kind == .Inline {
				lexer_emit_error_with_label(
					&p.lex,
					DIAG_M_INLINE_TABLE_IMMUTABLE,
					seg.span,
					"toml.inline_table_immutable",
					"mutable table",
					seg.key,
					"cannot define sub-table inside an inline table",
					entry.key_span,
					.Prev_Decl,
				)
				return nil, false
			}
			cur = sub
			continue
		}

		if entry.value.kind == .Array {
			if entry.value.is_array_of_tables && len(entry.value.array) > 0 {
				last := &entry.value.array[len(entry.value.array) - 1]
				if last.kind == .Table && last.table != nil {
					cur = last.table
					continue
				}
			}
			lexer_emit_error_with_label(
				&p.lex,
				DIAG_M_STATIC_ARRAY_MUTATION,
				seg.span,
				"toml.static_array_table",
				"table or array of tables",
				seg.key,
				"cannot define table inside a static array",
				entry.key_span,
				.Prev_Decl,
			)
			return nil, false
		}

		lexer_emit_error_with_label(
			&p.lex,
			DIAG_M_REDEFINED_TABLE,
			seg.span,
			"toml.key_not_table",
			"table",
			seg.key,
			"key is already defined as a non-table value",
			entry.key_span,
			.Prev_Decl,
		)
		return nil, false
	}
	return cur, true
}

@(private = "file", require_results)
resolve_standard_table_header :: proc(
	p: ^Parser,
	segs: []Key_Seg,
	header_span: sp.Span,
) -> ^Table {
	parent, ok := resolve_header_parent(p, segs, header_span)
	if !ok {
		return nil
	}

	leaf := segs[len(segs) - 1]
	idx, found := table_find_index(parent, leaf.key)
	if !found {
		sub := parser_alloc_table(p, .Standard, header_span, header_span)
		if sub == nil {
			return nil
		}
		v := Value{span = header_span, kind = .Table}
		v.table = sub
		if !table_insert(p, parent, Entry{
			key      = leaf.key,
			key_span = leaf.span,
			value    = v,
			span     = header_span,
		}) {
			return nil
		}
		return sub
	}

	entry := &parent.entries[idx]
	if entry.value.kind == .Table && entry.value.table != nil {
		sub := entry.value.table
		if sub.kind == .Implicit_Super && !sub.closed {
			sub.kind = .Standard
			sub.header_span = header_span
			sub.span = sp.merge(header_span, sub.span)
			entry.key_span = leaf.span
			entry.value.span = sp.merge(header_span, entry.value.span)
			entry.span = sp.merge(header_span, entry.span)
			return sub
		}
		if sub.kind == .Inline || sub.closed {
			lexer_emit_error_with_label(
				&p.lex,
				DIAG_M_INLINE_TABLE_IMMUTABLE,
				header_span,
				"toml.inline_table_immutable",
				"undefined table",
				leaf.key,
				"cannot redefine inline table with [table] header",
				entry.key_span,
				.Prev_Decl,
			)
			return nil
		}
		prev_span := sub.header_span if !sp.is_none(sub.header_span) else entry.key_span
		lexer_emit_error_with_label(
			&p.lex,
			DIAG_M_REDEFINED_TABLE,
			header_span,
			"toml.redefined_table",
			"unique table header",
			leaf.key,
			"table cannot be defined more than once",
			prev_span,
			.Prev_Decl,
		)
		return nil
	}

	lexer_emit_error_with_label(
		&p.lex,
		DIAG_M_REDEFINED_TABLE,
		header_span,
		"toml.redefined_table",
		"unique table header",
		leaf.key,
		"key is already defined as a non-table value",
		entry.key_span,
		.Prev_Decl,
	)
	return nil
}

@(private = "file", require_results)
resolve_array_table_header :: proc(
	p: ^Parser,
	segs: []Key_Seg,
	header_span: sp.Span,
) -> ^Table {
	parent, ok := resolve_header_parent(p, segs, header_span)
	if !ok {
		return nil
	}

	leaf := segs[len(segs) - 1]
	idx, found := table_find_index(parent, leaf.key)
	if !found {
		elem := parser_alloc_table(p, .Array_Element, header_span, header_span)
		if elem == nil {
			return nil
		}
		backing, err := arena.alloc_slice(p.lex.a, Value, 4)
		if err != nil {
			lexer_emit_oom(&p.lex)
			return nil
		}
		elem_val := Value{span = header_span, kind = .Table}
		elem_val.table = elem
		backing[0] = elem_val

		arr_val := Value{
			span               = header_span,
			kind               = .Array,
			is_array_of_tables = true,
		}
		arr_val.array = backing[:1]

		if !table_insert(p, parent, Entry{
			key      = leaf.key,
			key_span = leaf.span,
			value    = arr_val,
			span     = header_span,
		}) {
			return nil
		}
		return elem
	}

	entry := &parent.entries[idx]
	if entry.value.kind == .Array {
		if !entry.value.is_array_of_tables {
			lexer_emit_error_with_label(
				&p.lex,
				DIAG_M_STATIC_ARRAY_MUTATION,
				header_span,
				"toml.static_array_append",
				"array of tables",
				leaf.key,
				"cannot append [[table]] to a statically defined array",
				entry.key_span,
				.Prev_Decl,
			)
			return nil
		}

		elem := parser_alloc_table(p, .Array_Element, header_span, header_span)
		if elem == nil {
			return nil
		}
		elem_val := Value{span = header_span, kind = .Table}
		elem_val.table = elem

		if !aot_append(p, &entry.value.array, elem_val) {
			return nil
		}
		entry.value.span = sp.merge(entry.value.span, header_span)
		entry.span = sp.merge(entry.span, header_span)
		return elem
	}

	lexer_emit_error_with_label(
		&p.lex,
		DIAG_M_REDEFINED_TABLE,
		header_span,
		"toml.redefined_table",
		"array of tables",
		leaf.key,
		"cannot redefine existing key as an array of tables",
		entry.key_span,
		.Prev_Decl,
	)
	return nil
}

// =============================================================================
// Key-Value Pairs & Dotted Keys
// =============================================================================

@(private = "file")
parse_top_level_keyval :: proc(p: ^Parser) {
	if !parse_keyval(p, p.active_table, in_inline = false) {
		if !lexer_stopped(&p.lex) {
			lexer_skip_to_next_line(&p.lex)
		}
		return
	}
	expect_end_of_line(p, "key-value pair")
}

@(private = "file", require_results)
parse_keyval :: proc(p: ^Parser, target: ^Table, in_inline: bool) -> bool {
	key_base := p.key_stage_len
	defer p.key_stage_len = key_base

	base_depth := p.depth if in_inline else p.active_table_depth
	k_start, k_count, k_ok := parse_key_path(p, base_depth = base_depth, is_header = false)
	if !k_ok {
		return false
	}

	lexer_skip_ws(&p.lex)
	if lexer_peek(&p.lex) != '=' {
		err_pos := p.lex.pos
		lexer_emit_error(
			&p.lex,
			DIAG_M_EXPECTED_TOKEN,
			lexer_span(&p.lex, err_pos, min(err_pos + 1, u32(len(p.lex.src)))),
			"toml.expected_equals",
			"'='",
			"",
			"expected '=' after key",
		)
		return false
	}
	p.lex.pos += 1 // consume '='

	extra_depth := k_count - 1
	p.depth += extra_depth
	defer p.depth -= extra_depth

	lexer_skip_ws(&p.lex)
	val, val_ok := parse_value(p, in_inline = in_inline)
	if !val_ok {
		return false
	}

	segs := p.key_stage[k_start:k_start + k_count]
	insert_dotted_keyval(p, target, segs, val)
	return true
}

@(private = "file")
insert_dotted_keyval :: proc(p: ^Parser, target: ^Table, segs: []Key_Seg, val: Value) {
	if target == nil || len(segs) == 0 {
		return
	}

	full_span := sp.merge(segs[0].span, val.span)
	cur := target

	// Resolve intermediate dotted segments.
	for i in 0 ..< len(segs) - 1 {
		seg := segs[i]
		idx, found := table_find_index(cur, seg.key)
		if !found {
			sub_span := sp.merge(seg.span, val.span)
			sub := parser_alloc_table(p, .Implicit_Dotted, sub_span, sp.SPAN_NONE)
			if sub == nil {
				return
			}
			v := Value{span = sub_span, kind = .Table}
			v.table = sub
			if !table_insert(p, cur, Entry{
				key      = seg.key,
				key_span = seg.span,
				value    = v,
				span     = sub_span,
			}) {
				return
			}
			cur = sub
			continue
		}

		entry := &cur.entries[idx]
		if entry.value.kind != .Table || entry.value.table == nil {
			lexer_emit_error_with_label(
				&p.lex,
				DIAG_M_DUPLICATE_KEY,
				seg.span,
				"toml.key_conflict",
				"table",
				seg.key,
				"cannot use dotted key on existing non-table value",
				entry.key_span,
				.Prev_Decl,
			)
			return
		}

		sub := entry.value.table
		if sub.closed || sub.kind == .Inline {
			lexer_emit_error_with_label(
				&p.lex,
				DIAG_M_INLINE_TABLE_IMMUTABLE,
				seg.span,
				"toml.inline_table_immutable",
				"mutable table",
				seg.key,
				"inline tables are immutable and cannot be modified via dotted keys",
				entry.key_span,
				.Prev_Decl,
			)
			return
		}
		if sub.kind == .Standard || sub.kind == .Array_Element {
			prev_span := sub.header_span if !sp.is_none(sub.header_span) else entry.key_span
			lexer_emit_error_with_label(
				&p.lex,
				DIAG_M_REDEFINED_TABLE,
				seg.span,
				"toml.reopen_table_dotted",
				"unique key",
				seg.key,
				"cannot add keys to an explicitly defined [table] via dotted keys",
				prev_span,
				.Prev_Decl,
			)
			return
		}

		// Writing into an implicit super-table via dotted keys marks it as dotted-defined
		// so a subsequent [table] header targeting it will be rejected.
		if sub.kind == .Implicit_Super {
			sub.kind = .Implicit_Dotted
		}

		sub_span := sp.merge(seg.span, val.span)
		sub.span = sp.merge(sub.span, sub_span)
		entry.value.span = sp.merge(entry.value.span, sub_span)
		entry.span = sp.merge(entry.span, sub_span)
		cur = sub
	}

	leaf := segs[len(segs) - 1]
	if prev_idx, exists := table_find_index(cur, leaf.key); exists {
		prev := &cur.entries[prev_idx]
		lexer_emit_error_with_label(
			&p.lex,
			DIAG_M_DUPLICATE_KEY,
			leaf.span,
			"toml.duplicate_key",
			"unique key",
			leaf.key,
			"duplicate key in table",
			prev.key_span,
			.Prev_Decl,
		)
		return
	}

	leaf_span := sp.merge(leaf.span, val.span)
	_ = table_insert(p, cur, Entry{
		key      = leaf.key,
		key_span = leaf.span,
		value    = val,
		span     = leaf_span,
	})

	if target.kind != .Root {
		target.span = sp.merge(target.span, full_span)
	}
}

@(private = "file", require_results)
parse_key_path :: proc(
	p: ^Parser,
	base_depth: u32,
	is_header: bool,
) -> (
	start_idx: u32,
	count: u32,
	ok: bool,
) {
	start_idx = p.key_stage_len
	key, span, key_ok := lexer_scan_key(&p.lex)
	if !key_ok {
		if !lexer_stopped(&p.lex) && !p.lex.has_errors {
			pos := p.lex.pos
			lexer_emit_error(
				&p.lex,
				DIAG_M_INVALID_KEY,
				lexer_span(&p.lex, pos, min(pos + 1, u32(len(p.lex.src)))),
				"toml.expected_key",
				"bare or quoted key",
				"",
				"expected a TOML key",
			)
		} else if !lexer_stopped(&p.lex) && sp.is_none(span) {
			pos := p.lex.pos
			lexer_emit_error(
				&p.lex,
				DIAG_M_INVALID_KEY,
				lexer_span(&p.lex, pos, min(pos + 1, u32(len(p.lex.src)))),
				"toml.expected_key",
				"bare or quoted key",
				"",
				"expected a TOML key",
			)
		}
		return 0, 0, false
	}

	if is_header && p.max_depth == 0 {
		lexer_emit_error(
			&p.lex,
			DIAG_M_DEPTH_LIMIT,
			span,
			"toml.depth_limit",
			"",
			key,
			"maximum table nesting depth exceeded",
		)
		return 0, 0, false
	}

	if !key_stage_push(p, Key_Seg{key = key, span = span}) {
		return 0, 0, false
	}
	count = 1

	for !lexer_at_eof(&p.lex) && !lexer_stopped(&p.lex) {
		lexer_skip_ws(&p.lex)
		if lexer_at_eof(&p.lex) || p.lex.src[p.lex.pos] != '.' {
			break
		}
		dot_pos := p.lex.pos
		p.lex.pos += 1 // consume '.'

		next_key, next_span, next_ok := lexer_scan_key(&p.lex)
		if !next_ok {
			if !lexer_stopped(&p.lex) && sp.is_none(next_span) {
				lexer_emit_error(
					&p.lex,
					DIAG_M_INVALID_KEY,
					lexer_span(&p.lex, dot_pos, p.lex.pos),
					"toml.expected_key_after_dot",
					"key segment",
					"",
					"expected key segment after '.'",
				)
			}
			return 0, 0, false
		}

		next_count := count + 1
		exceeds := next_count > p.max_depth if is_header else (base_depth + (next_count - 1) > p.max_depth)
		if exceeds {
			lexer_emit_error(
				&p.lex,
				DIAG_M_DEPTH_LIMIT,
				next_span,
				"toml.depth_limit",
				"",
				next_key,
				"maximum dotted-key / table nesting depth exceeded",
			)
			return 0, 0, false
		}

		if !key_stage_push(p, Key_Seg{key = next_key, span = next_span}) {
			return 0, 0, false
		}
		count = next_count
	}

	return start_idx, count, true
}

// =============================================================================
// Values: Strings, Scalars, Arrays, Inline Tables
// =============================================================================

@(private = "file", require_results)
parse_value :: proc(p: ^Parser, in_inline: bool) -> (Value, bool) {
	if lexer_at_eof(&p.lex) {
		pos := p.lex.pos
		lexer_emit_error(
			&p.lex,
			DIAG_M_EXPECTED_TOKEN,
			lexer_span(&p.lex, pos, pos),
			"toml.expected_value",
			"TOML value",
			"EOF",
			"expected a TOML value",
		)
		return {}, false
	}

	b := p.lex.src[p.lex.pos]
	switch b {
	case '"':
		str: string
		span: sp.Span
		ok: bool
		if lexer_peek_at(&p.lex, 1) == '"' && lexer_peek_at(&p.lex, 2) == '"' {
			str, span, ok = lexer_scan_multiline_basic_string(&p.lex)
		} else {
			str, span, ok = lexer_scan_basic_string(&p.lex)
		}
		v := Value{span = span, kind = .String}
		v.str_val = str
		return v, ok

	case '\'':
		str: string
		span: sp.Span
		ok: bool
		if lexer_peek_at(&p.lex, 1) == '\'' && lexer_peek_at(&p.lex, 2) == '\'' {
			str, span, ok = lexer_scan_multiline_literal_string(&p.lex)
		} else {
			str, span, ok = lexer_scan_literal_string(&p.lex)
		}
		v := Value{span = span, kind = .String}
		v.str_val = str
		return v, ok

	case '[':
		return parse_array(p)

	case '{':
		return parse_inline_table(p)

	case '\n', '\r':
		pos := p.lex.pos
		if in_inline {
			lexer_emit_error(
				&p.lex,
				DIAG_M_INLINE_TABLE_NEWLINE,
				lexer_span(&p.lex, pos, pos + 1),
				"toml.inline_table_newline",
				"TOML value",
				"newline",
				"newlines are not allowed inside inline tables in TOML 1.0",
			)
		} else {
			lexer_emit_error(
				&p.lex,
				DIAG_M_EXPECTED_TOKEN,
				lexer_span(&p.lex, pos, pos),
				"toml.expected_value",
				"TOML value",
				"newline",
				"expected a value after '='",
			)
		}
		return {}, false

	case '#', ',', ']', '}':
		pos := p.lex.pos
		lexer_emit_error(
			&p.lex,
			DIAG_M_EXPECTED_TOKEN,
			lexer_span(&p.lex, pos, pos + 1),
			"toml.expected_value",
			"TOML value",
			p.lex.src[pos:pos + 1],
			"expected a TOML value",
		)
		return {}, false
	}

	return lexer_scan_scalar(&p.lex)
}

@(private = "file", require_results)
parse_array :: proc(p: ^Parser) -> (Value, bool) {
	start := p.lex.pos
	if p.depth >= p.max_depth {
		p.lex.pos += 1
		lexer_emit_error(
			&p.lex,
			DIAG_M_DEPTH_LIMIT,
			lexer_span(&p.lex, start, p.lex.pos),
			"toml.depth_limit",
			"",
			"[",
			"maximum container nesting depth exceeded",
		)
		return Value{span = lexer_span(&p.lex, start, p.lex.pos), kind = .Array}, false
	}

	p.depth += 1
	defer p.depth -= 1

	p.lex.pos += 1 // consume '['

	elem_base := p.elem_stage_len
	defer p.elem_stage_len = elem_base
	closed := false

	for !lexer_stopped(&p.lex) {
		lexer_skip_ws_comments_newlines(&p.lex)
		if lexer_stopped(&p.lex) {
			break
		}
		if lexer_at_eof(&p.lex) {
			lexer_emit_error(
				&p.lex,
				DIAG_M_UNCLOSED_DELIM,
				lexer_span(&p.lex, start, p.lex.pos),
				"toml.unclosed_array",
				"']'",
				"EOF",
				"unterminated array literal",
			)
			break
		}

		b := p.lex.src[p.lex.pos]
		if b == ']' {
			p.lex.pos += 1
			closed = true
			break
		}
		if b == ',' {
			err_pos := p.lex.pos
			p.lex.pos += 1
			lexer_emit_error(
				&p.lex,
				DIAG_M_UNEXPECTED_TOKEN,
				lexer_span(&p.lex, err_pos, p.lex.pos),
				"toml.unexpected_comma",
				"array element or ']'",
				",",
				"unexpected ',' in array",
			)
			continue
		}

		before_pos := p.lex.pos
		elem, elem_ok := parse_value(p, in_inline = false)
		if lexer_stopped(&p.lex) {
			break
		}
		if p.lex.pos == before_pos && !lexer_at_eof(&p.lex) {
			p.lex.pos += 1
		}
		if elem_ok {
			if !elem_stage_push(p, elem) {
				break
			}
		}

		lexer_skip_ws_comments_newlines(&p.lex)
		if lexer_stopped(&p.lex) {
			break
		}
		if lexer_at_eof(&p.lex) {
			lexer_emit_error(
				&p.lex,
				DIAG_M_UNCLOSED_DELIM,
				lexer_span(&p.lex, start, p.lex.pos),
				"toml.unclosed_array",
				"']'",
				"EOF",
				"unterminated array literal",
			)
			break
		}

		sep := p.lex.src[p.lex.pos]
		if sep == ']' {
			p.lex.pos += 1
			closed = true
			break
		}
		if sep == ',' {
			p.lex.pos += 1
			continue
		}

		err_pos := p.lex.pos
		lexer_emit_error(
			&p.lex,
			DIAG_M_EXPECTED_TOKEN,
			lexer_span(&p.lex, err_pos, min(err_pos + 1, u32(len(p.lex.src)))),
			"toml.expected_array_sep",
			"',' or ']'",
			p.lex.src[err_pos:min(err_pos + 1, u32(len(p.lex.src)))],
			"expected ',' or ']' after array element",
		)
	}

	span := lexer_span(&p.lex, start, p.lex.pos)
	arr_slice: []Value
	count := p.elem_stage_len - elem_base
	if count > 0 && !p.lex.oom_hit {
		cloned, err := arena.alloc_slice_clone_fast(p.lex.a, p.elem_stage[elem_base:p.elem_stage_len])
		if err != nil {
			lexer_emit_oom(&p.lex)
			return Value{span = span, kind = .Array}, false
		}
		arr_slice = cloned
	}

	v := Value{span = span, kind = .Array}
	v.array = arr_slice
	return v, closed && !p.lex.oom_hit
}

@(private = "file", require_results)
parse_inline_table :: proc(p: ^Parser) -> (Value, bool) {
	start := p.lex.pos
	if p.depth >= p.max_depth {
		p.lex.pos += 1
		lexer_emit_error(
			&p.lex,
			DIAG_M_DEPTH_LIMIT,
			lexer_span(&p.lex, start, p.lex.pos),
			"toml.depth_limit",
			"",
			"{",
			"maximum container nesting depth exceeded",
		)
		return Value{span = lexer_span(&p.lex, start, p.lex.pos), kind = .Table}, false
	}

	p.depth += 1
	defer p.depth -= 1

	p.lex.pos += 1 // consume '{'
	tbl := parser_alloc_table(p, .Inline, lexer_span(&p.lex, start, p.lex.pos), sp.SPAN_NONE)
	if tbl == nil {
		return Value{span = lexer_span(&p.lex, start, p.lex.pos), kind = .Table}, false
	}

	closed := false
	lexer_skip_ws(&p.lex)
	if !lexer_at_eof(&p.lex) && p.lex.src[p.lex.pos] == '}' {
		p.lex.pos += 1
		closed = true
	} else {
		for !lexer_stopped(&p.lex) {
			lexer_skip_ws(&p.lex)
			if lexer_at_eof(&p.lex) {
				lexer_emit_error(
					&p.lex,
					DIAG_M_UNCLOSED_DELIM,
					lexer_span(&p.lex, start, p.lex.pos),
					"toml.unclosed_inline_table",
					"'}'",
					"EOF",
					"unterminated inline table",
				)
				break
			}

			b := p.lex.src[p.lex.pos]
			if b == '}' {
				p.lex.pos += 1
				closed = true
				break
			}
			if b == '\n' || b == '\r' {
				nl_pos := p.lex.pos
				_ = lexer_consume_newline(&p.lex)
				lexer_emit_error(
					&p.lex,
					DIAG_M_INLINE_TABLE_NEWLINE,
					lexer_span(&p.lex, nl_pos, p.lex.pos),
					"toml.inline_table_newline",
					"key or '}'",
					"newline",
					"newlines are not allowed inside inline tables in TOML 1.0",
				)
				continue
			}
			if b == '#' {
				c_pos := p.lex.pos
				lexer_scan_comment(&p.lex)
				lexer_emit_error(
					&p.lex,
					DIAG_M_INLINE_TABLE_NEWLINE,
					lexer_span(&p.lex, c_pos, p.lex.pos),
					"toml.inline_table_comment",
					"key or '}'",
					"comment",
					"comments are not allowed inside inline tables in TOML 1.0",
				)
				continue
			}

			before_pos := p.lex.pos
			kv_ok := parse_keyval(p, tbl, in_inline = true)
			if lexer_stopped(&p.lex) {
				break
			}
			if !kv_ok {
				// Recover within inline table to ',', '}', or newline.
				if p.lex.pos == before_pos && !lexer_at_eof(&p.lex) {
					p.lex.pos += 1
				}
				for !lexer_at_eof(&p.lex) {
					ch := p.lex.src[p.lex.pos]
					if ch == ',' || ch == '}' || ch == '\n' || ch == '\r' {
						break
					}
					p.lex.pos += 1
				}
			}

			lexer_skip_ws(&p.lex)
			if lexer_at_eof(&p.lex) {
				lexer_emit_error(
					&p.lex,
					DIAG_M_UNCLOSED_DELIM,
					lexer_span(&p.lex, start, p.lex.pos),
					"toml.unclosed_inline_table",
					"'}'",
					"EOF",
					"unterminated inline table",
				)
				break
			}

			sep := p.lex.src[p.lex.pos]
			if sep == '}' {
				p.lex.pos += 1
				closed = true
				break
			}
			if sep == ',' {
				comma_pos := p.lex.pos
				p.lex.pos += 1
				lexer_skip_ws(&p.lex)
				if !lexer_at_eof(&p.lex) && p.lex.src[p.lex.pos] == '}' {
					lexer_emit_error(
						&p.lex,
						DIAG_M_INLINE_TABLE_TRAILING_COMMA,
						lexer_span(&p.lex, comma_pos, comma_pos + 1),
						"toml.inline_table_trailing_comma",
						"key after ','",
						"}",
						"trailing commas are not allowed in TOML 1.0 inline tables",
					)
					p.lex.pos += 1
					closed = true
					break
				}
				continue
			}
			if sep == '\n' || sep == '\r' {
				nl_pos := p.lex.pos
				_ = lexer_consume_newline(&p.lex)
				lexer_emit_error(
					&p.lex,
					DIAG_M_INLINE_TABLE_NEWLINE,
					lexer_span(&p.lex, nl_pos, p.lex.pos),
					"toml.inline_table_newline",
					"',' or '}'",
					"newline",
					"newlines are not allowed inside inline tables in TOML 1.0",
				)
				continue
			}
			if sep == '#' {
				c_pos := p.lex.pos
				lexer_scan_comment(&p.lex)
				lexer_emit_error(
					&p.lex,
					DIAG_M_INLINE_TABLE_NEWLINE,
					lexer_span(&p.lex, c_pos, p.lex.pos),
					"toml.inline_table_comment",
					"',' or '}'",
					"comment",
					"comments are not allowed inside inline tables in TOML 1.0",
				)
				continue
			}

			err_pos := p.lex.pos
			lexer_emit_error(
				&p.lex,
				DIAG_M_EXPECTED_TOKEN,
				lexer_span(&p.lex, err_pos, min(err_pos + 1, u32(len(p.lex.src)))),
				"toml.expected_inline_table_sep",
				"',' or '}'",
				p.lex.src[err_pos:min(err_pos + 1, u32(len(p.lex.src)))],
				"expected ',' or '}' in inline table",
			)
			// Advance to next delimiter to ensure forward progress.
			for !lexer_at_eof(&p.lex) {
				ch := p.lex.src[p.lex.pos]
				if ch == ',' || ch == '}' || ch == '\n' || ch == '\r' {
					break
				}
				p.lex.pos += 1
			}
		}
	}

	span := lexer_span(&p.lex, start, p.lex.pos)
	tbl.span = span
	close_table_recursive(tbl, 0, p.max_depth + 16)

	v := Value{span = span, kind = .Table}
	v.table = tbl
	return v, closed && !p.lex.oom_hit
}

// =============================================================================
// Internal Helpers: Line Endings, Table Storage, Hash Index, Buffers
// =============================================================================

@(private = "file")
expect_end_of_line :: proc(p: ^Parser, after_what: string) {
	lexer_skip_ws_and_comment(&p.lex)
	if lexer_at_eof(&p.lex) || lexer_stopped(&p.lex) {
		return
	}
	if lexer_consume_newline(&p.lex) {
		return
	}
	err_pos := p.lex.pos
	lexer_skip_to_next_line(&p.lex)
	lexer_emit_error(
		&p.lex,
		DIAG_M_EXPECTED_NEWLINE,
		lexer_span(&p.lex, err_pos, min(err_pos + 1, u32(len(p.lex.src)))),
		"toml.expected_newline",
		"newline or EOF",
		after_what,
		"expected newline or comment after expression",
	)
}

@(private = "file")
close_table_recursive :: proc "contextless" (t: ^Table, depth, limit: u32) {
	if t == nil || t.closed || depth > limit {
		return
	}
	t.closed = true
	for i in 0 ..< len(t.entries) {
		if t.entries[i].value.kind == .Table && t.entries[i].value.table != nil {
			close_table_recursive(t.entries[i].value.table, depth + 1, limit)
		}
	}
}

@(private = "file", require_results)
parser_alloc_table :: proc(
	p: ^Parser,
	kind: Table_Kind,
	span: sp.Span,
	header_span: sp.Span,
) -> ^Table {
	if p.lex.a == nil {
		lexer_emit_oom(&p.lex)
		return nil
	}
	p.table_seq += 1
	seed := mix_u64(p.hash_seed ~ p.table_seq)
	t, err := arena.alloc_clone(p.lex.a, Table{
		span        = span,
		header_span = header_span,
		_hash_seed  = seed,
		kind        = kind,
	})
	if err != nil {
		lexer_emit_oom(&p.lex)
		return nil
	}
	return t
}

@(private = "file", require_results)
table_insert :: proc(p: ^Parser, t: ^Table, entry: Entry) -> bool {
	if p.lex.a == nil {
		lexer_emit_oom(&p.lex)
		return false
	}

	cur_len := u32(len(t.entries))
	if cur_len == t._entries_cap {
		new_cap := max(u32(4), t._entries_cap * 2)
		buf, err := arena.alloc_slice(p.lex.a, Entry, int(new_cap))
		if err != nil {
			lexer_emit_oom(&p.lex)
			return false
		}
		if cur_len > 0 {
			copy(buf[:cur_len], t.entries)
		}
		t.entries = buf[:cur_len]
		t._entries_cap = new_cap
	}

	t.entries = ([^]Entry)(raw_data(t.entries))[:cur_len + 1]
	t.entries[cur_len] = entry
	new_len := cur_len + 1

	// Maintain open-addressing hash index once table reaches TABLE_INDEX_THRESHOLD entries.
	if len(t._index) == 0 {
		if int(new_len) >= TABLE_INDEX_THRESHOLD {
			if !table_rebuild_index(p, t, 32) {
				return false
			}
		}
	} else {
		if int(new_len) * 2 >= len(t._index) {
			if !table_rebuild_index(p, t, u32(len(t._index) * 2)) {
				return false
			}
		} else {
			table_index_put(t._index, t.entries, cur_len, t._hash_seed)
		}
	}

	return true
}

@(private = "file", require_results)
table_rebuild_index :: proc(p: ^Parser, t: ^Table, new_cap: u32) -> bool {
	idx_buf, err := arena.alloc_slice(p.lex.a, u32, int(new_cap))
	if err != nil {
		lexer_emit_oom(&p.lex)
		return false
	}
	for i in 0 ..< u32(len(t.entries)) {
		table_index_put(idx_buf, t.entries, i, t._hash_seed)
	}
	t._index = idx_buf
	return true
}

@(private = "file")
table_index_put :: proc "contextless" (index: []u32, entries: []Entry, entry_idx: u32, seed: u64) {
	mask := u32(len(index) - 1)
	slot := u32(hash_string_seeded(entries[entry_idx].key, seed)) & mask
	for index[slot] != 0 {
		slot = (slot + 1) & mask
	}
	index[slot] = entry_idx + 1
}

// Append to an array-of-tables slice backed by power-of-2 arena capacity (initial cap = 4).
@(private = "file", require_results)
aot_append :: proc(p: ^Parser, arr: ^[]Value, elem: Value) -> bool {
	n := len(arr^)
	if n >= 4 && (n & (n - 1)) == 0 {
		new_cap := n * 2
		buf, err := arena.alloc_slice(p.lex.a, Value, new_cap)
		if err != nil {
			lexer_emit_oom(&p.lex)
			return false
		}
		copy(buf[:n], arr^)
		buf[n] = elem
		arr^ = buf[:n + 1]
		return true
	}
	arr^ = ([^]Value)(raw_data(arr^))[:n + 1]
	arr^[n] = elem
	return true
}

@(private = "file", require_results)
key_stage_push :: #force_inline proc(p: ^Parser, seg: Key_Seg) -> bool #no_bounds_check {
	n := p.key_stage_len
	if int(n) < len(p.key_stage) {
		p.key_stage[n] = seg
		p.key_stage_len = n + 1
		return true
	}
	return _key_stage_grow(p, seg)
}

@(private = "file", cold, require_results)
_key_stage_grow :: #force_no_inline proc(p: ^Parser, seg: Key_Seg) -> bool {
	if p.lex.oom_hit || p.lex.a == nil {
		lexer_emit_oom(&p.lex)
		return false
	}
	new_cap := max(len(p.key_stage) * 2, 64)
	dst, err := arena.alloc_slice(p.lex.a, Key_Seg, new_cap)
	if err != nil {
		lexer_emit_oom(&p.lex)
		return false
	}
	if p.key_stage_len > 0 {
		copy(dst[:p.key_stage_len], p.key_stage[:p.key_stage_len])
	}
	dst[p.key_stage_len] = seg
	p.key_stage = dst
	p.key_stage_len += 1
	return true
}

@(private = "file", require_results)
elem_stage_push :: #force_inline proc(p: ^Parser, elem: Value) -> bool #no_bounds_check {
	n := p.elem_stage_len
	if int(n) < len(p.elem_stage) {
		p.elem_stage[n] = elem
		p.elem_stage_len = n + 1
		return true
	}
	return _elem_stage_grow(p, elem)
}

@(private = "file", cold, require_results)
_elem_stage_grow :: #force_no_inline proc(p: ^Parser, elem: Value) -> bool {
	if p.lex.oom_hit || p.lex.a == nil {
		lexer_emit_oom(&p.lex)
		return false
	}
	new_cap := max(len(p.elem_stage) * 2, 128)
	dst, err := arena.alloc_slice(p.lex.a, Value, new_cap)
	if err != nil {
		lexer_emit_oom(&p.lex)
		return false
	}
	if p.elem_stage_len > 0 {
		copy(dst[:p.elem_stage_len], p.elem_stage[:p.elem_stage_len])
	}
	dst[p.elem_stage_len] = elem
	p.elem_stage = dst
	p.elem_stage_len += 1
	return true
}
