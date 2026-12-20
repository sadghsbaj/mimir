#+vet explicit-allocators
package mimir_json

import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"

// Parse an RFC 8259 JSON or JSONC Source_File into arena `a`, pushing diagnostics to `bag`.
// Preserves host-coordinate byte spans via `sf.desc.base_offset`.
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
			tag := "json.file_too_large" if uint(len(src)) > uint(sp.MAX_SOURCE_LEN) else "json.span_overflow"
			diag.bag_push(bag, diag.Diagnostic{
				span      = err_span,
				source_id = source_id,
				code      = DIAG_M_JSON_UNEXPECTED_TOKEN,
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
	member_stage: [MEMBER_STAGE_CAP]Member = ---

	p: Parser
	parser_init(&p, a, src, source_id, base_offset, bag, opts, elem_stage[:], member_stage[:])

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

	lexer_skip_trivia(&p.lex)
	if !lexer_stopped(&p.lex) {
		if lexer_at_eof(&p.lex) {
			pos := p.lex.pos
			lexer_emit_error(
				&p.lex,
				DIAG_M_JSON_EXPECTED_TOKEN,
				lexer_span(&p.lex, pos, pos),
				"json.expected_value",
				"JSON value",
				"EOF",
				"expected a JSON value",
			)
		} else {
			root_val, ok := parse_value(&p)
			doc.root = root_val
			doc.has_root = ok

			if !lexer_stopped(&p.lex) {
				lexer_skip_trivia(&p.lex)
				if !lexer_at_eof(&p.lex) && !lexer_stopped(&p.lex) {
					rem_start := p.lex.pos
					lexer_emit_error(
						&p.lex,
						DIAG_M_JSON_TRAILING_CONTENT,
						lexer_span(&p.lex, rem_start, u32(len(p.lex.bytes))),
						"json.trailing_content",
						"EOF",
						"",
						"unexpected trailing content after root JSON value",
					)
				}
			}
		}
	}

	doc.comments = p.lex.comments
	doc.has_errors = p.lex.has_errors
	doc.oom_hit = p.lex.oom_hit

	return Parse_Result{
		doc        = doc,
		has_errors = p.lex.has_errors,
		oom_hit    = p.lex.oom_hit,
	}
}

// Convenience wrapper that parses an in-memory JSON or JSONC string into arena `a`.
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
				code      = DIAG_M_JSON_UNEXPECTED_TOKEN,
				severity  = .Error,
				flags     = {.Fatal},
				tag       = "json.file_too_large",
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
// Internal Parser State & Recursive Descent
// =============================================================================

@(private = "file")
ELEM_STAGE_CAP :: 256
@(private = "file")
MEMBER_STAGE_CAP :: 128
@(private = "file")
MAX_INLINE_ARRAY_STAGE :: 32
@(private = "file")
MAX_INLINE_OBJECT_STAGE :: 32

@(private = "file")
Parser :: struct {
	lex:                   Lexer,
	elem_stage:            []Value,
	elem_stage_len:        u32,
	member_stage:          []Member,
	member_stage_len:      u32,
	hash_seed:             u64,
	depth:                 u32,
	max_depth:             u32,
	allow_trailing_commas: bool,
	reject_duplicate_keys: bool,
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
	member_stage: []Member,
) {
	p^ = {}
	p.elem_stage = elem_stage
	p.member_stage = member_stage
	req_depth := opts.max_depth if opts.max_depth > 0 else DEFAULT_MAX_DEPTH
	p.max_depth = min(req_depth, MAX_ALLOWED_DEPTH)
	p.allow_trailing_commas = opts.allow_trailing_commas
	p.reject_duplicate_keys = opts.reject_duplicate_keys
	p.hash_seed = make_hash_seed(uintptr(p) ~ uintptr(a), len(src))
	lexer_init(&p.lex, a, src, source_id, base_offset, bag, opts)
}

@(private = "file", require_results)
parse_value :: proc(p: ^Parser) -> (Value, bool) #no_bounds_check {
	if lexer_stopped(&p.lex) {
		return {}, false
	}
	n := len(p.lex.bytes)
	pos := int(p.lex.pos)
	if pos >= n {
		lexer_emit_error(
			&p.lex,
			DIAG_M_JSON_EXPECTED_TOKEN,
			lexer_span(&p.lex, p.lex.pos, p.lex.pos),
			"json.expected_value",
			"JSON value",
			"EOF",
			"expected a JSON value",
		)
		return {}, false
	}

	raw := raw_data(p.lex.bytes)
	b := raw[pos]
	switch b {
	case '"':
		s, span, escaped, ok := lexer_scan_string(&p.lex)
		v := Value{
			span  = span,
			_len  = u32(len(s)),
			kind  = .String,
			flags = {.Escaped} if escaped else {},
		}
		v.payload.str_ptr = raw_data(s)
		return v, ok

	case '{':
		return parse_object(p)

	case '[':
		return parse_array(p)

	case 't':
		if pos + 4 <= n && raw[pos + 1] == 'r' && raw[pos + 2] == 'u' && raw[pos + 3] == 'e' {
			start := p.lex.pos
			p.lex.pos = start + 4
			v := Value{
				span = lexer_span(&p.lex, start, p.lex.pos),
				kind = .Bool,
			}
			v.payload.bool_val = true
			return v, true
		}
		lexer_emit_error(
			&p.lex,
			DIAG_M_JSON_UNEXPECTED_TOKEN,
			lexer_span(&p.lex, p.lex.pos, u32(min(pos + 4, n))),
			"json.invalid_literal",
			"'true'",
			"",
			"invalid literal; expected 'true'",
		)
		return {}, false

	case 'f':
		if pos + 5 <= n &&
		   raw[pos + 1] == 'a' &&
		   raw[pos + 2] == 'l' &&
		   raw[pos + 3] == 's' &&
		   raw[pos + 4] == 'e' {
			start := p.lex.pos
			p.lex.pos = start + 5
			v := Value{
				span = lexer_span(&p.lex, start, p.lex.pos),
				kind = .Bool,
			}
			v.payload.bool_val = false
			return v, true
		}
		lexer_emit_error(
			&p.lex,
			DIAG_M_JSON_UNEXPECTED_TOKEN,
			lexer_span(&p.lex, p.lex.pos, u32(min(pos + 5, n))),
			"json.invalid_literal",
			"'false'",
			"",
			"invalid literal; expected 'false'",
		)
		return {}, false

	case 'n':
		if pos + 4 <= n && raw[pos + 1] == 'u' && raw[pos + 2] == 'l' && raw[pos + 3] == 'l' {
			start := p.lex.pos
			p.lex.pos = start + 4
			return Value{
				span = lexer_span(&p.lex, start, p.lex.pos),
				kind = .Null,
			}, true
		}
		lexer_emit_error(
			&p.lex,
			DIAG_M_JSON_UNEXPECTED_TOKEN,
			lexer_span(&p.lex, p.lex.pos, u32(min(pos + 4, n))),
			"json.invalid_literal",
			"'null'",
			"",
			"invalid literal; expected 'null'",
		)
		return {}, false

	case '-', '0' ..= '9':
		return lexer_scan_number(&p.lex)

	case:
		lexer_emit_error(
			&p.lex,
			DIAG_M_JSON_UNEXPECTED_CHAR,
			lexer_span(&p.lex, p.lex.pos, u32(min(pos + 1, n))),
			"json.unexpected_char",
			"JSON value",
			"",
			"unexpected character where a JSON value was expected",
		)
		return {}, false
	}
}

// =============================================================================
// Array Parsing (Flat Parser Staging Stack + Arena Spill)
// =============================================================================

@(private = "file", require_results)
parse_array :: proc(p: ^Parser) -> (Value, bool) #no_bounds_check {
	start := p.lex.pos
	if p.depth >= p.max_depth {
		lexer_emit_error(
			&p.lex,
			DIAG_M_JSON_DEPTH_LIMIT,
			lexer_span(&p.lex, start, start + 1),
			"json.depth_limit",
			"",
			"",
			"maximum JSON nesting depth exceeded",
		)
		p.lex.error_limit_hit = true
		return {}, false
	}
	p.depth += 1
	defer p.depth -= 1

	p.lex.pos += 1 // consume '['
	lexer_skip_trivia(&p.lex)
	if lexer_stopped(&p.lex) {
		return {}, false
	}

	// Empty array fast path: zero arena allocations.
	if lexer_peek(&p.lex) == ']' {
		p.lex.pos += 1
		return Value{
			span = lexer_span(&p.lex, start, p.lex.pos),
			kind = .Array,
		}, true
	}

	base := p.elem_stage_len
	stage_data := raw_data(p.elem_stage)
	stage_limit := min(u32(MAX_INLINE_ARRAY_STAGE), u32(len(p.elem_stage)) - base)
	defer p.elem_stage_len = base

	heap_elems: []Value
	count: u32 = 0
	on_heap := false
	flags: Value_Flags = {}

	for !lexer_stopped(&p.lex) {
		elem, elem_ok := parse_value(p)
		if elem_ok {
			if !on_heap {
				if count < stage_limit {
					stage_data[base + count] = elem
					count += 1
					p.elem_stage_len = base + count
				} else {
					new_cap := max(int(count) * 2, 16)
					buf, err := arena.alloc_slice(p.lex.a, Value, new_cap)
					if err != nil {
						lexer_emit_oom(&p.lex)
						return {}, false
					}
					if count > 0 {
						copy(buf[:count], stage_data[base : base + count])
					}
					buf[count] = elem
					heap_elems = buf
					count += 1
					on_heap = true
					p.elem_stage_len = base
				}
			} else {
				if int(count) >= len(heap_elems) {
					buf, err := arena.alloc_slice(p.lex.a, Value, len(heap_elems) * 2)
					if err != nil {
						lexer_emit_oom(&p.lex)
						return {}, false
					}
					copy(buf[:count], heap_elems[:count])
					heap_elems = buf
				}
				heap_elems[count] = elem
				count += 1
			}
		} else {
			if lexer_stopped(&p.lex) {
				break
			}
			// Error recovery: advance to next comma or closing delimiter.
			if !recover_to_delim(&p.lex, ']') {
				break
			}
			b := lexer_peek(&p.lex)
			if b == ',' {
				p.lex.pos += 1
				lexer_skip_trivia(&p.lex)
				if lexer_stopped(&p.lex) {
					break
				}
				if lexer_peek(&p.lex) == ']' {
					p.lex.pos += 1
					break
				}
				continue
			}
			if b == ']' {
				p.lex.pos += 1
				break
			}
			break
		}

		lexer_skip_trivia(&p.lex)
		if lexer_stopped(&p.lex) {
			break
		}

		b := lexer_peek(&p.lex)
		if b == ',' {
			comma_pos := p.lex.pos
			p.lex.pos += 1
			lexer_skip_trivia(&p.lex)
			if lexer_stopped(&p.lex) {
				break
			}
			if lexer_peek(&p.lex) == ']' {
				flags += {.Has_Trailing_Comma}
				if !p.allow_trailing_commas {
					lexer_emit_error(
						&p.lex,
						DIAG_M_JSON_TRAILING_COMMA,
						lexer_span(&p.lex, comma_pos, comma_pos + 1),
						"json.trailing_comma",
						"JSON value",
						"']'",
						"trailing comma is not allowed in strict JSON array",
					)
				}
				p.lex.pos += 1
				break
			}
			continue
		}

		if b == ']' {
			p.lex.pos += 1
			break
		}

		if lexer_at_eof(&p.lex) {
			lexer_emit_error(
				&p.lex,
				DIAG_M_JSON_UNCLOSED_DELIM,
				lexer_span(&p.lex, start, p.lex.pos),
				"json.unclosed_array",
				"']'",
				"EOF",
				"unclosed array; expected ']'",
			)
			break
		}

		lexer_emit_error(
			&p.lex,
			DIAG_M_JSON_EXPECTED_TOKEN,
			lexer_span(&p.lex, p.lex.pos, min(p.lex.pos + 1, u32(len(p.lex.bytes)))),
			"json.expected_comma_or_rbracket",
			"',' or ']'",
			"",
			"expected ',' or ']' after array element",
		)
		if !recover_to_delim(&p.lex, ']') {
			break
		}
		rb := lexer_peek(&p.lex)
		if rb == ',' {
			p.lex.pos += 1
			lexer_skip_trivia(&p.lex)
			if lexer_stopped(&p.lex) {
				break
			}
			if lexer_peek(&p.lex) == ']' {
				p.lex.pos += 1
				break
			}
			continue
		}
		if rb == ']' {
			p.lex.pos += 1
			break
		}
		break
	}

	if p.lex.oom_hit {
		return {}, false
	}

	elems: []Value
	if count > 0 {
		if !on_heap {
			dst, err := arena.alloc_slice_clone_fast(p.lex.a, stage_data[base : base + count])
			if err != nil {
				lexer_emit_oom(&p.lex)
				return {}, false
			}
			elems = dst
		} else {
			elems = heap_elems[:count]
		}
	}

	v := Value{
		span  = lexer_span(&p.lex, start, p.lex.pos),
		_len  = count,
		kind  = .Array,
		flags = flags,
	}
	v.payload.arr_ptr = raw_data(elems)
	return v, true
}

// =============================================================================
// Object Parsing (Flat Parser Staging Stack + Open-Addressing FNV-1a Index)
// =============================================================================

@(private = "file", require_results)
parse_object :: proc(p: ^Parser) -> (Value, bool) #no_bounds_check {
	start := p.lex.pos
	if p.depth >= p.max_depth {
		lexer_emit_error(
			&p.lex,
			DIAG_M_JSON_DEPTH_LIMIT,
			lexer_span(&p.lex, start, start + 1),
			"json.depth_limit",
			"",
			"",
			"maximum JSON nesting depth exceeded",
		)
		p.lex.error_limit_hit = true
		return {}, false
	}
	p.depth += 1
	defer p.depth -= 1

	p.lex.pos += 1 // consume '{'
	lexer_skip_trivia(&p.lex)
	if lexer_stopped(&p.lex) {
		return {}, false
	}

	// Empty object fast path.
	if lexer_peek(&p.lex) == '}' {
		p.lex.pos += 1
		obj_span := lexer_span(&p.lex, start, p.lex.pos)
		obj, err := arena.alloc_clone(p.lex.a, Object{span = obj_span})
		if err != nil {
			lexer_emit_oom(&p.lex)
			return {}, false
		}
		v := Value{
			span = obj_span,
			kind = .Object,
		}
		v.payload.obj = obj
		return v, true
	}

	base := p.member_stage_len
	stage_data := raw_data(p.member_stage)
	stage_limit := min(u32(MAX_INLINE_OBJECT_STAGE), u32(len(p.member_stage)) - base)
	defer p.member_stage_len = base

	heap_members: []Member
	dup_index: []u32
	obj_seed: u64 = mix_u64(p.hash_seed ~ (u64(start) * 0x9e3779b97f4a7c15)) if p.reject_duplicate_keys else 0
	count: u32 = 0
	on_heap := false
	flags: Value_Flags = {}

	for !lexer_stopped(&p.lex) {
		if lexer_at_eof(&p.lex) {
			lexer_emit_error(
				&p.lex,
				DIAG_M_JSON_UNCLOSED_DELIM,
				lexer_span(&p.lex, start, p.lex.pos),
				"json.unclosed_object",
				"'}'",
				"EOF",
				"unclosed object; expected '}'",
			)
			break
		}

		if lexer_peek(&p.lex) != '"' {
			lexer_emit_error(
				&p.lex,
				DIAG_M_JSON_EXPECTED_TOKEN,
				lexer_span(&p.lex, p.lex.pos, min(p.lex.pos + 1, u32(len(p.lex.bytes)))),
				"json.expected_key",
				"string key",
				"",
				"expected double-quoted string key in object",
			)
			if !recover_to_delim(&p.lex, '}') {
				break
			}
			rb := lexer_peek(&p.lex)
			if rb == ',' {
				p.lex.pos += 1
				lexer_skip_trivia(&p.lex)
				if lexer_stopped(&p.lex) {
					break
				}
				if lexer_peek(&p.lex) == '}' {
					p.lex.pos += 1
					break
				}
				continue
			}
			if rb == '}' {
				p.lex.pos += 1
				break
			}
			break
		}

		key, key_span, _, key_ok := lexer_scan_string(&p.lex)
		if lexer_stopped(&p.lex) {
			break
		}

		lexer_skip_trivia(&p.lex)
		if lexer_stopped(&p.lex) {
			break
		}

		if lexer_peek(&p.lex) != ':' {
			lexer_emit_error(
				&p.lex,
				DIAG_M_JSON_EXPECTED_TOKEN,
				lexer_span(&p.lex, p.lex.pos, min(p.lex.pos + 1, u32(len(p.lex.bytes)))),
				"json.expected_colon",
				"':'",
				"",
				"expected ':' after object key",
			)
			if !recover_to_delim(&p.lex, '}') {
				break
			}
			rb := lexer_peek(&p.lex)
			if rb == ',' {
				p.lex.pos += 1
				lexer_skip_trivia(&p.lex)
				if lexer_stopped(&p.lex) {
					break
				}
				if lexer_peek(&p.lex) == '}' {
					p.lex.pos += 1
					break
				}
				continue
			}
			if rb == '}' {
				p.lex.pos += 1
				break
			}
			break
		}

		p.lex.pos += 1 // consume ':'
		lexer_skip_trivia(&p.lex)
		if lexer_stopped(&p.lex) {
			break
		}

		val, val_ok := parse_value(p)
		if lexer_stopped(&p.lex) {
			break
		}

		member_span := sp.merge(key_span, val.span) if val_ok else key_span
		member := Member{
			key      = key,
			key_span = key_span,
			value    = val,
			span     = member_span,
		}

		// Optional strict duplicate-key check with .Prev_Decl secondary label.
		if p.reject_duplicate_keys && key_ok && count > 0 {
			cur_members := heap_members[:count] if on_heap else stage_data[base : base + count]
			if prev_idx, dup := find_member_index(cur_members, dup_index, obj_seed, key); dup {
				lexer_emit_error_with_label(
					&p.lex,
					DIAG_M_JSON_DUPLICATE_KEY,
					key_span,
					"json.duplicate_key",
					"unique key",
					key,
					"duplicate key in object",
					cur_members[prev_idx].key_span,
					.Prev_Decl,
				)
				if lexer_stopped(&p.lex) {
					break
				}
			}
		}

		if !on_heap {
			if count < stage_limit {
				stage_data[base + count] = member
				count += 1
				p.member_stage_len = base + count
				if p.reject_duplicate_keys && count >= OBJECT_INDEX_THRESHOLD {
					cur_slice := stage_data[base : base + count]
					if len(dup_index) == 0 || int(count) * 2 > len(dup_index) {
						idx_buf, ok_idx := build_object_index(p.lex.a, cur_slice, obj_seed)
						if !ok_idx {
							lexer_emit_oom(&p.lex)
							return {}, false
						}
						dup_index = idx_buf
					} else {
						index_insert_last_wins(dup_index, cur_slice, count - 1, obj_seed)
					}
				}
			} else {
				new_cap := max(int(count) * 2, 16)
				buf, err := arena.alloc_slice(p.lex.a, Member, new_cap)
				if err != nil {
					lexer_emit_oom(&p.lex)
					return {}, false
				}
				if count > 0 {
					copy(buf[:count], stage_data[base : base + count])
				}
				buf[count] = member
				heap_members = buf
				count += 1
				on_heap = true
				p.member_stage_len = base
				if p.reject_duplicate_keys && count >= OBJECT_INDEX_THRESHOLD {
					if len(dup_index) == 0 || int(count) * 2 > len(dup_index) {
						idx_buf, ok_idx := build_object_index(p.lex.a, heap_members[:count], obj_seed)
						if !ok_idx {
							lexer_emit_oom(&p.lex)
							return {}, false
						}
						dup_index = idx_buf
					} else {
						index_insert_last_wins(dup_index, heap_members[:count], count - 1, obj_seed)
					}
				}
			}
		} else {
			if int(count) >= len(heap_members) {
				buf, err := arena.alloc_slice(p.lex.a, Member, len(heap_members) * 2)
				if err != nil {
					lexer_emit_oom(&p.lex)
					return {}, false
				}
				copy(buf[:count], heap_members[:count])
				heap_members = buf
			}
			heap_members[count] = member
			count += 1
			if p.reject_duplicate_keys && count >= OBJECT_INDEX_THRESHOLD {
				if len(dup_index) == 0 || int(count) * 2 > len(dup_index) {
					idx_buf, ok_idx := build_object_index(p.lex.a, heap_members[:count], obj_seed)
					if !ok_idx {
						lexer_emit_oom(&p.lex)
						return {}, false
					}
					dup_index = idx_buf
				} else {
					index_insert_last_wins(dup_index, heap_members[:count], count - 1, obj_seed)
				}
			}
		}

		if !val_ok {
			if !recover_to_delim(&p.lex, '}') {
				break
			}
			rb := lexer_peek(&p.lex)
			if rb == ',' {
				p.lex.pos += 1
				lexer_skip_trivia(&p.lex)
				if lexer_stopped(&p.lex) {
					break
				}
				if lexer_peek(&p.lex) == '}' {
					p.lex.pos += 1
					break
				}
				continue
			}
			if rb == '}' {
				p.lex.pos += 1
				break
			}
			break
		}

		lexer_skip_trivia(&p.lex)
		if lexer_stopped(&p.lex) {
			break
		}

		b := lexer_peek(&p.lex)
		if b == ',' {
			comma_pos := p.lex.pos
			p.lex.pos += 1
			lexer_skip_trivia(&p.lex)
			if lexer_stopped(&p.lex) {
				break
			}
			if lexer_peek(&p.lex) == '}' {
				flags += {.Has_Trailing_Comma}
				if !p.allow_trailing_commas {
					lexer_emit_error(
						&p.lex,
						DIAG_M_JSON_TRAILING_COMMA,
						lexer_span(&p.lex, comma_pos, comma_pos + 1),
						"json.trailing_comma",
						"string key",
						"'}'",
						"trailing comma is not allowed in strict JSON object",
					)
				}
				p.lex.pos += 1
				break
			}
			continue
		}

		if b == '}' {
			p.lex.pos += 1
			break
		}

		if lexer_at_eof(&p.lex) {
			lexer_emit_error(
				&p.lex,
				DIAG_M_JSON_UNCLOSED_DELIM,
				lexer_span(&p.lex, start, p.lex.pos),
				"json.unclosed_object",
				"'}'",
				"EOF",
				"unclosed object; expected '}'",
			)
			break
		}

		lexer_emit_error(
			&p.lex,
			DIAG_M_JSON_EXPECTED_TOKEN,
			lexer_span(&p.lex, p.lex.pos, min(p.lex.pos + 1, u32(len(p.lex.bytes)))),
			"json.expected_comma_or_rbrace",
			"',' or '}'",
			"",
			"expected ',' or '}' after object member",
		)
		if !recover_to_delim(&p.lex, '}') {
			break
		}
		rb := lexer_peek(&p.lex)
		if rb == ',' {
			p.lex.pos += 1
			lexer_skip_trivia(&p.lex)
			if lexer_stopped(&p.lex) {
				break
			}
			if lexer_peek(&p.lex) == '}' {
				p.lex.pos += 1
				break
			}
			continue
		}
		if rb == '}' {
			p.lex.pos += 1
			break
		}
		break
	}

	if p.lex.oom_hit {
		return {}, false
	}

	members: []Member
	if count > 0 {
		if !on_heap {
			dst, err := arena.alloc_slice_clone_fast(p.lex.a, stage_data[base : base + count])
			if err != nil {
				lexer_emit_oom(&p.lex)
				return {}, false
			}
			members = dst
		} else {
			members = heap_members[:count]
		}
	}

	obj_index := dup_index
	if len(members) >= OBJECT_INDEX_THRESHOLD && len(obj_index) == 0 {
		obj_seed = mix_u64(p.hash_seed ~ (u64(start) * 0x9e3779b97f4a7c15))
		idx_buf, ok_idx := build_object_index(p.lex.a, members, obj_seed)
		if !ok_idx {
			lexer_emit_oom(&p.lex)
			return {}, false
		}
		obj_index = idx_buf
	}

	obj_span := lexer_span(&p.lex, start, p.lex.pos)
	obj, err := arena.alloc_clone(p.lex.a, Object{
		members    = members,
		_index     = obj_index,
		span       = obj_span,
		_hash_seed = obj_seed,
	})
	if err != nil {
		lexer_emit_oom(&p.lex)
		return {}, false
	}

	v := Value{
		span  = obj_span,
		kind  = .Object,
		flags = flags,
	}
	v.payload.obj = obj
	return v, true
}

// =============================================================================
// Object Open-Addressing FNV-1a Index Helpers (Last-Write-Wins)
// =============================================================================

@(private = "file", require_results)
next_pow2 :: #force_inline proc "contextless" (v: int) -> int {
	cap := 32
	for cap < v {
		cap <<= 1
	}
	return cap
}

@(private = "file")
index_insert_last_wins :: proc "contextless" (index: []u32, members: []Member, idx: u32, seed: u64) #no_bounds_check {
	mask := u32(len(index) - 1)
	key := members[idx].key
	slot := u32(hash_string_seeded(key, seed)) & mask
	for {
		v := index[slot]
		if v == 0 || members[v - 1].key == key {
			index[slot] = idx + 1
			return
		}
		slot = (slot + 1) & mask
	}
}

@(private = "file", require_results)
build_object_index :: proc(a: ^arena.Arena, members: []Member, seed: u64) -> ([]u32, bool) {
	cap := next_pow2(len(members) * 2)
	index, err := arena.alloc_slice(a, u32, cap)
	if err != nil {
		return nil, false
	}
	for i in 0 ..< len(members) {
		index_insert_last_wins(index, members, u32(i), seed)
	}
	return index, true
}

@(private = "file", require_results)
find_member_index :: proc "contextless" (members: []Member, index: []u32, seed: u64, key: string) -> (int, bool) #no_bounds_check {
	if len(index) > 0 {
		mask := u32(len(index) - 1)
		slot := u32(hash_string_seeded(key, seed)) & mask
		for {
			v := index[slot]
			if v == 0 {
				return -1, false
			}
			idx := int(v - 1)
			if members[idx].key == key {
				return idx, true
			}
			slot = (slot + 1) & mask
		}
	}
	for i := len(members) - 1; i >= 0; i -= 1 {
		if members[i].key == key {
			return i, true
		}
	}
	return -1, false
}

// =============================================================================
// Error Recovery Helper
// =============================================================================

// Advance past malformed bytes until `,`, closing delimiter `close_ch`, or EOF.
// Guarantees forward progress by skipping at least one non-delimiter byte or string.
@(private = "file", require_results)
recover_to_delim :: proc(l: ^Lexer, close_ch: u8) -> bool #no_bounds_check {
	if lexer_stopped(l) {
		return false
	}
	n := u32(len(l.bytes))
	raw := raw_data(l.bytes)
	for l.pos < n {
		if lexer_stopped(l) {
			return false
		}
		b := raw[l.pos]
		if b == ',' || b == close_ch {
			return true
		}
		if b == '"' {
			// Skip over string literal body so delimiters inside quotes don't confuse recovery.
			l.pos += 1
			for l.pos < n {
				c := raw[l.pos]
				if c == '\\' && l.pos + 1 < n {
					l.pos += 2
					continue
				}
				l.pos += 1
				if c == '"' {
					break
				}
			}
			continue
		}
		if b == ' ' || b == '\t' || b == '\n' || b == '\r' || (l.allow_comments && b == '/') {
			prev := l.pos
			lexer_skip_trivia(l)
			if lexer_stopped(l) {
				return false
			}
			if l.pos == prev {
				l.pos += 1
			}
			continue
		}
		l.pos += 1
	}
	return false
}
