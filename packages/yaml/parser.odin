#+vet explicit-allocators
package mimir_yaml

import "core:math"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"

// Parse a YAML 1.2.2 Source_File into arena `a`, pushing diagnostics to `bag`.
// Preserves exact host-coordinate byte spans via `sf.desc.base_offset`.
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
	return parse_embedded(a, src, source_id, base_offset, bag, opts)
}

// Convenience wrapper that parses an in-memory YAML 1.2.2 string into arena `a`.
@(require_results)
parse_string :: proc(
	a: ^arena.Arena,
	src: string,
	bag: ^diag.Diag_Bag = nil,
	opts: Parse_Options = {},
) -> Parse_Result {
	return parse_embedded(a, src, sp.SOURCE_ID_FIRST, 0, bag, opts)
}

// Parse an embedded YAML 1.2.2 slice (e.g. Markdown frontmatter) while preserving exact host
// file spans via `source_id` and `base_offset`.
@(require_results)
parse_embedded :: proc(
	a: ^arena.Arena,
	src: string,
	source_id: sp.Source_Id,
	base_offset: u32,
	bag: ^diag.Diag_Bag = nil,
	opts: Parse_Options = {},
) -> Parse_Result {
	if uint(len(src)) > uint(sp.MAX_SOURCE_LEN) ||
	   u64(base_offset) + u64(len(src)) > u64(max(u32) - 1) {
		if bag != nil {
			err_span := sp.empty_at(base_offset) if base_offset < max(u32) else sp.SPAN_EMPTY
			tag := "yaml.file_too_large" if uint(len(src)) > uint(sp.MAX_SOURCE_LEN) else "yaml.span_overflow"
			diag.bag_push(bag, diag.Diagnostic{
				span      = err_span,
				source_id = source_id,
				code      = DIAG_M_YAML_FILE_TOO_LARGE,
				severity  = .Error,
				flags     = {.Fatal},
				tag       = tag,
				hint      = "input length or base_offset exceeds 32-bit span bounds",
			})
		}
		return Parse_Result{
			stream     = nil,
			doc        = nil,
			has_errors = true,
			oom_hit    = false,
		}
	}

	return parse_internal(a, src, source_id, base_offset, bag, opts, false)
}

// Parse a single YAML 1.2.2 document from `src`. Emits DIAG_M_YAML_MULTIPLE_DOCUMENTS if the
// stream contains more than one document.
@(require_results)
parse_document :: proc(
	a: ^arena.Arena,
	src: string,
	bag: ^diag.Diag_Bag = nil,
	opts: Parse_Options = {},
) -> Parse_Result {
	if uint(len(src)) > uint(sp.MAX_SOURCE_LEN) {
		if bag != nil {
			diag.bag_push(bag, diag.Diagnostic{
				span      = sp.SPAN_EMPTY,
				source_id = sp.SOURCE_ID_FIRST,
				code      = DIAG_M_YAML_FILE_TOO_LARGE,
				severity  = .Error,
				flags     = {.Fatal},
				tag       = "yaml.file_too_large",
				hint      = "input length exceeds 32-bit span bounds",
			})
		}
		return Parse_Result{
			stream     = nil,
			doc        = nil,
			has_errors = true,
			oom_hit    = false,
		}
	}
	return parse_internal(a, src, sp.SOURCE_ID_FIRST, 0, bag, opts, true)
}

// =============================================================================
// Internal Parser State & Anchor / Staging Tables
// =============================================================================

@(private = "file")
ELEM_STAGE_CAP :: 64
@(private = "file")
ENTRY_STAGE_CAP :: 32
@(private = "file")
ANCHOR_STACK_CAP :: 16
@(private = "file")
ANCHOR_INDEX_THRESHOLD :: 16
@(private = "file")
TAG_HANDLE_STACK_CAP :: 8
@(private = "file")
DOC_STACK_CAP :: 4

@(private = "file")
Anchor_Entry :: struct {
	name:        string,
	slot:        ^Value,
	weight:      u64,
	in_progress: bool,
}

@(private = "file")
Tag_Cache_Entry :: struct {
	handle:   string,
	suffix:   string,
	resolved: string,
}

@(private = "file")
Parser :: struct {
	s:                        Scanner,
	opts:                     Parse_Options,
	depth:                    u32,
	max_depth:                u32,
	max_alias_expansions:     u64,
	doc_alias_expansions:     u64,
	stream_alias_expansions:  u64,
	max_tag_uri_bytes:        u64,
	tag_uri_bytes:            u64,
	expansion_limit_emitted:  bool,
	tag_limit_emitted:        bool,
	single_doc_mode:          bool,

	// Document-scoped anchor table (stack-backed, spills to arena; O(1) hash index at >= 16).
	anchors:                  []Anchor_Entry,
	anchors_len:              u32,
	anchor_index:             []u32,
	anchor_hash_seed:         u64,

	// Document-scoped %TAG handle table (stack-backed, spills to arena; O(1) hash index at >= 16).
	tag_handles:              []Tag_Handle_Entry,
	tag_handles_len:          u32,
	tag_handle_index:         []u32,
	tag_hash_seed:            u64,

	// Document-scoped cache of resolved non-static `(handle, suffix) -> resolved` URIs.
	// Lazily arena-allocated on first non-static tag resolution so untagged YAML pays 0 bytes.
	tag_cache:                []Tag_Cache_Entry,
	tag_cache_len:            u32,
	tag_cache_index:          []u32,

	// Reusable stack staging slices for sequence elements and mapping entries.
	elem_stage:               []Value,
	elem_stage_len:           u32,
	entry_stage:              []Mapping_Entry,
	entry_stage_len:          u32,
}

@(private = "file", require_results)
parse_internal :: proc(
	a: ^arena.Arena,
	src: string,
	source_id: sp.Source_Id,
	base_offset: u32,
	bag: ^diag.Diag_Bag,
	opts: Parse_Options,
	single_doc_mode: bool,
) -> Parse_Result {
	token_buf: [TOKEN_QUEUE_STACK_CAP]Token = ---
	indent_buf: [INDENT_STACK_CAP]i32 = ---
	simple_key_buf: [INDENT_STACK_CAP]Simple_Key = ---
	flow_map_buf: [INDENT_STACK_CAP]bool = ---
	elem_stage: [ELEM_STAGE_CAP]Value = ---
	entry_stage: [ENTRY_STAGE_CAP]Mapping_Entry = ---
	anchor_buf: [ANCHOR_STACK_CAP]Anchor_Entry = ---
	tag_handle_buf: [TAG_HANDLE_STACK_CAP]Tag_Handle_Entry = ---

	p: Parser
	scanner_init(
		&p.s,
		a,
		src,
		source_id,
		base_offset,
		bag,
		opts,
		token_buf[:],
		indent_buf[:],
		simple_key_buf[:],
		flow_map_buf[:],
	)
	p.opts = opts
	req_depth := opts.max_depth if opts.max_depth > 0 else DEFAULT_MAX_DEPTH
	p.max_depth = min(req_depth, MAX_ALLOWED_DEPTH)
	p.max_alias_expansions = u64(opts.max_alias_expansions if opts.max_alias_expansions > 0 else DEFAULT_MAX_ALIAS_EXPANSIONS)
	req_tag_bytes := opts.max_tag_uri_bytes if opts.max_tag_uri_bytes > 0 else DEFAULT_MAX_TAG_URI_BYTES
	p.max_tag_uri_bytes = u64(min(req_tag_bytes, MAX_ALLOWED_TAG_URI_BYTES))
	p.single_doc_mode = single_doc_mode

	p.anchors = anchor_buf[:]
	p.anchor_hash_seed = make_hash_seed(uintptr(&p), len(src))
	p.tag_handles = tag_handle_buf[:]
	p.tag_hash_seed = mix_u64(p.anchor_hash_seed ~ 0x9e3779b97f4a7c15)
	p.elem_stage = elem_stage[:]
	p.entry_stage = entry_stage[:]

	stream_span := sp.from_bounds(base_offset, base_offset + u32(len(src)))
	if a == nil {
		scanner_emit_oom(&p.s)
		return Parse_Result{
			stream     = nil,
			doc        = nil,
			has_errors = true,
			oom_hit    = true,
		}
	}

	stream, stream_err := arena.alloc_clone(a, Stream{
		span      = stream_span,
		source_id = source_id,
	})
	if stream_err != nil {
		scanner_emit_oom(&p.s)
		return Parse_Result{
			stream     = nil,
			doc        = nil,
			has_errors = true,
			oom_hit    = true,
		}
	}

	// Consume Stream_Start.
	if tok, ok := scanner_peek(&p.s); ok && tok.kind == .Stream_Start {
		_ = scanner_pop(&p.s)
	}

	// Parse zero or more documents in the stream.
	doc_stack: [DOC_STACK_CAP]Document = ---
	docs := doc_stack[:]
	docs_len: u32 = 0
	docs_on_stack := true

	prev_doc_explicit_end := true // Before first doc, directives and implicit doc are allowed.
	doc_count: u32 = 0

	for !p.s.stopped && !p.s.oom_hit {
		tok, ok := scanner_peek(&p.s)
		if !ok || tok.kind == .Stream_End {
			break
		}

		// Skip standalone `...` markers between documents.
		if tok.kind == .Document_End {
			_ = scanner_pop(&p.s)
			prev_doc_explicit_end = true
			continue
		}

		if single_doc_mode && doc_count > 0 {
			scanner_emit_error(
				&p.s,
				DIAG_M_YAML_MULTIPLE_DOCUMENTS,
				tok.span,
				"yaml.multiple_documents",
				"EOF",
				"",
				"multiple YAML documents are not allowed in single-document mode",
			)
			break
		}

		doc, doc_ok := parse_one_document(&p, prev_doc_explicit_end, doc_count == 0)
		if !doc_ok {
			if p.s.oom_hit || p.s.stopped {
				break
			}
			// Guard against infinite loops on malformed input.
			if cur, cur_ok := scanner_peek(&p.s); cur_ok && cur.kind != .Stream_End {
				_ = scanner_pop(&p.s)
			} else {
				break
			}
			continue
		}

		prev_doc_explicit_end = doc.has_explicit_end
		doc_count += 1

		if int(docs_len) >= len(docs) {
			new_cap := max(len(docs) * 2, 16)
			dst, err := arena.alloc_slice(a, Document, new_cap)
			if err != nil {
				scanner_emit_oom(&p.s)
				break
			}
			copy(dst[:docs_len], docs[:docs_len])
			docs = dst
			docs_on_stack = false
		}
		docs[docs_len] = doc
		docs_len += 1
	}

	if docs_len > 0 && !p.s.oom_hit {
		if docs_on_stack {
			dst, err := arena.alloc_slice(a, Document, int(docs_len))
			if err != nil {
				scanner_emit_oom(&p.s)
			} else {
				copy(dst, docs[:docs_len])
				stream.documents = dst
			}
		} else {
			stream.documents = docs[:docs_len]
		}
	}

	if p.s.comments_len > 0 {
		stream.comments = p.s.comments[:p.s.comments_len]
	}
	stream.has_errors = p.s.has_errors
	stream.oom_hit = p.s.oom_hit

	first_doc: ^Document = nil
	if len(stream.documents) > 0 {
		first_doc = &stream.documents[0]
	}

	return Parse_Result{
		stream     = stream,
		doc        = first_doc,
		has_errors = p.s.has_errors,
		oom_hit    = p.s.oom_hit,
	}
}

// =============================================================================
// Document-Scoped Anchor & %TAG Helpers
// =============================================================================

@(private = "file")
parser_reset_doc_state :: proc(p: ^Parser) {
	p.anchors_len = 0
	p.anchor_index = nil
	p.tag_handles_len = 0
	p.tag_handle_index = nil
	p.tag_cache_len = 0
	p.tag_cache_index = nil
	p.doc_alias_expansions = 0
}

@(private = "file", require_results)
hash_tag_pair_seeded :: #force_inline proc "contextless" (handle, suffix: string, seed: u64) -> u64 #no_bounds_check {
	h: u64 = 0xcbf29ce484222325 ~ seed
	for i in 0 ..< len(handle) {
		h ~= u64(handle[i])
		h *= 0x100000001b3
	}
	h ~= 0xFF
	h *= 0x100000001b3
	for i in 0 ..< len(suffix) {
		h ~= u64(suffix[i])
		h *= 0x100000001b3
	}
	return mix_u64(h)
}

@(private = "file", require_results)
parser_tag_cache_get :: proc "contextless" (p: ^Parser, handle, suffix: string) -> (string, bool) {
	if len(p.tag_cache_index) == 0 || p.tag_cache_len == 0 {
		return "", false
	}
	mask := u32(len(p.tag_cache_index) - 1)
	slot := u32(hash_tag_pair_seeded(handle, suffix, p.tag_hash_seed)) & mask
	for {
		v := p.tag_cache_index[slot]
		if v == 0 {
			return "", false
		}
		e := p.tag_cache[v - 1]
		if e.handle == handle && e.suffix == suffix {
			return e.resolved, true
		}
		slot = (slot + 1) & mask
	}
}

@(private = "file", require_results)
parser_tag_cache_rebuild :: proc(p: ^Parser, min_entries: int) -> bool {
	if p.s.oom_hit || p.s.a == nil {
		scanner_emit_oom(&p.s)
		return false
	}
	cap := 64
	for cap < min_entries * 2 {
		cap <<= 1
	}
	idx_mem, err := arena.alloc_slice(p.s.a, u32, cap)
	if err != nil {
		scanner_emit_oom(&p.s)
		return false
	}
	mask := u32(cap - 1)
	for i in u32(0) ..< p.tag_cache_len {
		e := p.tag_cache[i]
		slot := u32(hash_tag_pair_seeded(e.handle, e.suffix, p.tag_hash_seed)) & mask
		for idx_mem[slot] != 0 {
			slot = (slot + 1) & mask
		}
		idx_mem[slot] = i + 1
	}
	p.tag_cache_index = idx_mem
	return true
}

@(private = "file", require_results)
parser_tag_cache_put :: proc(p: ^Parser, handle, suffix, resolved: string) -> bool {
	if p.s.oom_hit || p.s.a == nil {
		scanner_emit_oom(&p.s)
		return false
	}
	if int(p.tag_cache_len) >= len(p.tag_cache) {
		new_cap := max(len(p.tag_cache) * 2, 32)
		dst, err := arena.alloc_slice(p.s.a, Tag_Cache_Entry, new_cap)
		if err != nil {
			scanner_emit_oom(&p.s)
			return false
		}
		if p.tag_cache_len > 0 {
			copy(dst[:p.tag_cache_len], p.tag_cache[:p.tag_cache_len])
		}
		p.tag_cache = dst
	}
	entry_idx := p.tag_cache_len
	p.tag_cache[entry_idx] = Tag_Cache_Entry{
		handle   = handle,
		suffix   = suffix,
		resolved = resolved,
	}
	p.tag_cache_len += 1

	if len(p.tag_cache_index) == 0 || int(p.tag_cache_len) * 2 > len(p.tag_cache_index) {
		return parser_tag_cache_rebuild(p, int(p.tag_cache_len))
	}
	mask := u32(len(p.tag_cache_index) - 1)
	slot := u32(hash_tag_pair_seeded(handle, suffix, p.tag_hash_seed)) & mask
	for p.tag_cache_index[slot] != 0 {
		slot = (slot + 1) & mask
	}
	p.tag_cache_index[slot] = entry_idx + 1
	return true
}

@(private = "file", require_results)
parser_rebuild_tag_handle_index :: proc(p: ^Parser, min_entries: int) -> bool {
	if p.s.oom_hit || p.s.a == nil {
		scanner_emit_oom(&p.s)
		return false
	}
	cap := 32
	for cap < min_entries * 2 {
		cap <<= 1
	}
	idx_mem, err := arena.alloc_slice(p.s.a, u32, cap)
	if err != nil {
		scanner_emit_oom(&p.s)
		return false
	}
	mask := u32(cap - 1)
	for i in u32(0) ..< p.tag_handles_len {
		slot := u32(hash_string_seeded(p.tag_handles[i].handle, p.tag_hash_seed)) & mask
		for idx_mem[slot] != 0 {
			slot = (slot + 1) & mask
		}
		idx_mem[slot] = i + 1
	}
	p.tag_handle_index = idx_mem
	return true
}

@(private = "file")
parser_register_tag_handle :: proc(p: ^Parser, handle: string, prefix: string, span: sp.Span) {
	// Duplicate %TAG for same handle in same document is an error per YAML 1.2.2 §6.8.2.
	if len(p.tag_handle_index) > 0 {
		mask := u32(len(p.tag_handle_index) - 1)
		slot := u32(hash_string_seeded(handle, p.tag_hash_seed)) & mask
		for {
			v := p.tag_handle_index[slot]
			if v == 0 {
				break
			}
			idx := v - 1
			if p.tag_handles[idx].handle == handle {
				scanner_emit_error(
					&p.s,
					DIAG_M_YAML_INVALID_DIRECTIVE,
					span,
					"yaml.duplicate_tag_directive",
					"unique %TAG handle",
					handle,
					"duplicate %TAG directive for the same handle in a single document",
				)
				p.tag_handles[idx].prefix = prefix
				return
			}
			slot = (slot + 1) & mask
		}
	} else {
		for i in u32(0) ..< p.tag_handles_len {
			if p.tag_handles[i].handle == handle {
				scanner_emit_error(
					&p.s,
					DIAG_M_YAML_INVALID_DIRECTIVE,
					span,
					"yaml.duplicate_tag_directive",
					"unique %TAG handle",
					handle,
					"duplicate %TAG directive for the same handle in a single document",
				)
				p.tag_handles[i].prefix = prefix
				return
			}
		}
	}

	if int(p.tag_handles_len) >= len(p.tag_handles) {
		new_cap := max(len(p.tag_handles) * 2, 16)
		dst, err := arena.alloc_slice(p.s.a, Tag_Handle_Entry, new_cap)
		if err != nil {
			scanner_emit_oom(&p.s)
			return
		}
		copy(dst[:p.tag_handles_len], p.tag_handles[:p.tag_handles_len])
		p.tag_handles = dst
	}
	entry_idx := p.tag_handles_len
	p.tag_handles[entry_idx] = Tag_Handle_Entry{handle = handle, prefix = prefix}
	p.tag_handles_len += 1

	if len(p.tag_handle_index) > 0 {
		if int(p.tag_handles_len) * 2 > len(p.tag_handle_index) {
			_ = parser_rebuild_tag_handle_index(p, int(p.tag_handles_len))
		} else {
			mask := u32(len(p.tag_handle_index) - 1)
			slot := u32(hash_string_seeded(handle, p.tag_hash_seed)) & mask
			for p.tag_handle_index[slot] != 0 {
				slot = (slot + 1) & mask
			}
			p.tag_handle_index[slot] = entry_idx + 1
		}
	} else if p.tag_handles_len >= TAG_HANDLE_INDEX_THRESHOLD {
		_ = parser_rebuild_tag_handle_index(p, int(p.tag_handles_len))
	}
}

@(private = "file", require_results)
parser_rebuild_anchor_index :: proc(p: ^Parser, min_entries: int) -> bool {
	if p.s.oom_hit || p.s.a == nil {
		scanner_emit_oom(&p.s)
		return false
	}
	cap := 32
	for cap < min_entries * 2 {
		cap <<= 1
	}
	idx_mem, err := arena.alloc_slice(p.s.a, u32, cap)
	if err != nil {
		scanner_emit_oom(&p.s)
		return false
	}
	mask := u32(cap - 1)
	for i in u32(0) ..< p.anchors_len {
		slot := u32(hash_string_seeded(p.anchors[i].name, p.anchor_hash_seed)) & mask
		for idx_mem[slot] != 0 {
			slot = (slot + 1) & mask
		}
		idx_mem[slot] = i + 1
	}
	p.anchor_index = idx_mem
	return true
}

@(private = "file", require_results)
parser_begin_anchor :: proc(p: ^Parser, name: string) -> (slot: ^Value, idx: int, ok: bool) {
	if p.s.oom_hit || p.s.a == nil {
		scanner_emit_oom(&p.s)
		return nil, -1, false
	}
	s, err := arena.alloc_clone(p.s.a, Value{})
	if err != nil {
		scanner_emit_oom(&p.s)
		return nil, -1, false
	}
	// If the anchor name was already defined earlier in this document, update its slot so
	// future aliases point to the latest definition while older aliases retain their old slot!
	if len(p.anchor_index) > 0 {
		mask := u32(len(p.anchor_index) - 1)
		hslot := u32(hash_string_seeded(name, p.anchor_hash_seed)) & mask
		for {
			v := p.anchor_index[hslot]
			if v == 0 {
				break
			}
			i := v - 1
			if p.anchors[i].name == name {
				p.anchors[i] = Anchor_Entry{
					name        = name,
					slot        = s,
					weight      = 1,
					in_progress = true,
				}
				return s, int(i), true
			}
			hslot = (hslot + 1) & mask
		}
	} else {
		for i in u32(0) ..< p.anchors_len {
			if p.anchors[i].name == name {
				p.anchors[i] = Anchor_Entry{
					name        = name,
					slot        = s,
					weight      = 1,
					in_progress = true,
				}
				return s, int(i), true
			}
		}
	}

	if int(p.anchors_len) >= len(p.anchors) {
		new_cap := max(len(p.anchors) * 2, 32)
		dst, derr := arena.alloc_slice(p.s.a, Anchor_Entry, new_cap)
		if derr != nil {
			scanner_emit_oom(&p.s)
			return nil, -1, false
		}
		copy(dst[:p.anchors_len], p.anchors[:p.anchors_len])
		p.anchors = dst
	}
	entry_idx := int(p.anchors_len)
	p.anchors[entry_idx] = Anchor_Entry{
		name        = name,
		slot        = s,
		weight      = 1,
		in_progress = true,
	}
	p.anchors_len += 1

	if len(p.anchor_index) > 0 {
		if int(p.anchors_len) * 2 > len(p.anchor_index) {
			if !parser_rebuild_anchor_index(p, int(p.anchors_len)) {
				return nil, -1, false
			}
		} else {
			mask := u32(len(p.anchor_index) - 1)
			hslot := u32(hash_string_seeded(name, p.anchor_hash_seed)) & mask
			for p.anchor_index[hslot] != 0 {
				hslot = (hslot + 1) & mask
			}
			p.anchor_index[hslot] = u32(entry_idx + 1)
		}
	} else if p.anchors_len >= ANCHOR_INDEX_THRESHOLD {
		if !parser_rebuild_anchor_index(p, int(p.anchors_len)) {
			return nil, -1, false
		}
	}

	return s, entry_idx, true
}

@(private = "file", require_results)
parser_find_anchor :: proc(p: ^Parser, name: string) -> (^Anchor_Entry, bool) {
	if len(p.anchor_index) > 0 {
		mask := u32(len(p.anchor_index) - 1)
		slot := u32(hash_string_seeded(name, p.anchor_hash_seed)) & mask
		for {
			v := p.anchor_index[slot]
			if v == 0 {
				return nil, false
			}
			idx := v - 1
			if p.anchors[idx].name == name {
				return &p.anchors[idx], true
			}
			slot = (slot + 1) & mask
		}
	}
	for i in u32(0) ..< p.anchors_len {
		if p.anchors[i].name == name {
			return &p.anchors[i], true
		}
	}
	return nil, false
}

// =============================================================================
// Document Parsing
// =============================================================================

@(private = "file", require_results)
parse_one_document :: proc(p: ^Parser, prev_explicit_end: bool, is_first: bool) -> (Document, bool) {
	parser_reset_doc_state(p)

	doc: Document
	dir_stack: [16]Directive = ---
	dir_overflow: []Directive = nil
	dirs_len: u32 = 0

	has_directives := false
	doc_start_set := false
	doc_start: u32 = 0
	doc_end: u32 = 0

	// 1. Parse optional directives (%YAML, %TAG, reserved).
	for !p.s.stopped && !p.s.oom_hit {
		tok, ok := scanner_peek(&p.s)
		if !ok {
			break
		}
		if tok.kind != .Version_Directive && tok.kind != .Tag_Directive && tok.kind != .Reserved_Directive {
			break
		}
		t := scanner_pop(&p.s)
		if !has_directives && !prev_explicit_end {
			scanner_emit_error(
				&p.s,
				DIAG_M_YAML_INVALID_DIRECTIVE,
				t.span,
				"yaml.directive_without_doc_end",
				"'...' before directive",
				t.text,
				"directive requires previous document to be terminated with '...'",
			)
		}
		has_directives = true
		if !doc_start_set {
			doc_start = t.span.start
			doc_start_set = true
		}
		doc_end = t.span.end

		d: Directive
		switch t.kind {
		case .Version_Directive:
			if doc.has_yaml_directive {
				scanner_emit_error(
					&p.s,
					DIAG_M_YAML_DUPLICATE_YAML_DIRECTIVE,
					t.span,
					"yaml.duplicate_yaml_directive",
					"single %YAML directive",
					t.text,
					"duplicate %YAML directive in the same document",
				)
			}
			doc.has_yaml_directive = true
			maj, min_v := parse_yaml_version(t.text)
			doc.version_major = maj
			doc.version_minor = min_v
			d = Directive{
				kind   = .YAML,
				name   = "YAML",
				prefix = t.text,
				span   = t.span,
			}
		case .Tag_Directive:
			raw_dir := token_source_slice(&p.s, t.span)
			p_start := len(raw_dir)
			for p_start > 0 && !is_blank_byte(raw_dir[p_start - 1]) {
				p_start -= 1
			}
			tag_prefix := raw_dir[p_start:]
			parser_register_tag_handle(p, t.text, tag_prefix, t.span)
			d = Directive{
				kind   = .TAG,
				name   = "TAG",
				handle = t.text,
				prefix = tag_prefix,
				span   = t.span,
			}
		case .Reserved_Directive:
			d = Directive{
				kind = .Reserved,
				name = t.text,
				span = t.span,
			}
		case .None, .Stream_Start, .Stream_End, .Document_Start, .Document_End,
		     .Block_Seq_Start, .Block_Map_Start, .Block_End,
		     .Flow_Seq_Start, .Flow_Seq_End, .Flow_Map_Start, .Flow_Map_End,
		     .Block_Entry, .Flow_Entry, .Key, .Value, .Alias, .Anchor, .Tag, .Scalar:
		}

		if dir_overflow == nil && int(dirs_len) < len(dir_stack) {
			dir_stack[dirs_len] = d
			dirs_len += 1
		} else {
			if dir_overflow == nil {
				new_cap := max(int(dirs_len) * 2, 32)
				dst, err := arena.alloc_slice(p.s.a, Directive, new_cap)
				if err != nil {
					scanner_emit_oom(&p.s)
					return {}, false
				}
				copy(dst[:dirs_len], dir_stack[:dirs_len])
				dir_overflow = dst
			} else if int(dirs_len) >= len(dir_overflow) {
				new_cap := max(len(dir_overflow) * 2, 32)
				dst, err := arena.alloc_slice(p.s.a, Directive, new_cap)
				if err != nil {
					scanner_emit_oom(&p.s)
					return {}, false
				}
				copy(dst[:dirs_len], dir_overflow[:dirs_len])
				dir_overflow = dst
			}
			dir_overflow[dirs_len] = d
			dirs_len += 1
		}
	}

	if dirs_len > 0 {
		if dir_overflow == nil {
			dst, err := arena.alloc_slice(p.s.a, Directive, int(dirs_len))
			if err != nil {
				scanner_emit_oom(&p.s)
				return {}, false
			}
			copy(dst, dir_stack[:dirs_len])
			doc.directives = dst
		} else {
			doc.directives = dir_overflow[:dirs_len]
		}
	}

	tok, ok := scanner_peek(&p.s)
	if !ok || tok.kind == .Stream_End {
		if has_directives {
			err_span := sp.from_bounds(doc_start, doc_end) if doc_start_set else scanner_span(&p.s, p.s.pos, p.s.pos)
			scanner_emit_error(
				&p.s,
				DIAG_M_YAML_EXPECTED_DOC_START,
				err_span,
				"yaml.directive_without_doc_start",
				"'---'",
				"EOF",
				"directives must be followed by '---' document start marker",
			)
		}
		return {}, false
	}

	// 2. Check explicit `---` vs implicit document start.
	if tok.kind == .Document_Start {
		ds := scanner_pop(&p.s)
		doc.has_explicit_start = true
		if !doc_start_set {
			doc_start = ds.span.start
			doc_start_set = true
		}
		doc_end = ds.span.end
	} else {
		if has_directives {
			scanner_emit_error(
				&p.s,
				DIAG_M_YAML_EXPECTED_DOC_START,
				tok.span,
				"yaml.directive_without_doc_start",
				"'---'",
				"",
				"directives must be followed by '---' document start marker",
			)
		} else if !is_first && !prev_explicit_end {
			scanner_emit_error(
				&p.s,
				DIAG_M_YAML_EXPECTED_DOC_START,
				tok.span,
				"yaml.expected_doc_start",
				"'---' or '...'",
				"",
				"expected document marker between consecutive YAML documents",
			)
		}
		if !doc_start_set {
			doc_start = tok.span.start
			doc_start_set = true
		}
	}

	// 3. Parse root value (or empty null document if immediately terminated).
	next_tok, next_ok := scanner_peek(&p.s)
	if !next_ok ||
	   next_tok.kind == .Stream_End ||
	   next_tok.kind == .Document_Start ||
	   next_tok.kind == .Document_End ||
	   next_tok.kind == .Version_Directive ||
	   next_tok.kind == .Tag_Directive ||
	   next_tok.kind == .Reserved_Directive {
		empty_pos := next_tok.span.start if next_ok else doc_end
		doc.root = make_scalar_value("", .Plain, sp.empty_at(empty_pos), nil, false, true)
		doc.has_root = true
	} else {
		root_val, _ := parse_node(p, true, false)
		doc.root = root_val
		doc.has_root = true
		if root_val.span.end > doc_end {
			doc_end = root_val.span.end
		}
	}

	// 4. Consume optional `...` document end marker and validate no trailing garbage.
	if end_tok, end_ok := scanner_peek(&p.s); end_ok && !p.s.stopped && !p.s.oom_hit {
		if end_tok.kind == .Document_End {
			de := scanner_pop(&p.s)
			doc.has_explicit_end = true
			if de.span.end > doc_end {
				doc_end = de.span.end
			}
		} else if end_tok.kind != .Stream_End && end_tok.kind != .Document_Start &&
		          end_tok.kind != .Version_Directive && end_tok.kind != .Tag_Directive &&
		          end_tok.kind != .Reserved_Directive {
			scanner_emit_error(
				&p.s,
				DIAG_M_YAML_UNEXPECTED_TOKEN,
				end_tok.span,
				"yaml.unexpected_trailing_token",
				"document end or EOF",
				end_tok.text,
				"unexpected token after document root node",
			)
			// Skip until document boundary or EOF to recover cleanly.
			for !p.s.stopped && !p.s.oom_hit {
				rt, rok := scanner_peek(&p.s)
				if !rok || rt.kind == .Stream_End || rt.kind == .Document_Start || rt.kind == .Document_End {
					break
				}
				_ = scanner_pop(&p.s)
			}
		}
	}

	if doc_end < doc_start {
		doc_end = doc_start
	}
	doc.span = sp.from_bounds(doc_start, doc_end)
	return doc, true
}

@(private = "file", require_results)
parse_yaml_version :: proc "contextless" (s: string) -> (major: u8, minor: u8) {
	dot := -1
	for i in 0 ..< len(s) {
		if s[i] == '.' {
			dot = i
			break
		}
	}
	if dot <= 0 || dot + 1 >= len(s) {
		return 1, 2
	}
	maj: u32 = 0
	for i in 0 ..< dot {
		maj = min(maj * 10 + u32(s[i] - '0'), 255)
	}
	min_v: u32 = 0
	for i in dot + 1 ..< len(s) {
		min_v = min(min_v * 10 + u32(s[i] - '0'), 255)
	}
	return u8(maj), u8(min_v)
}

// =============================================================================
// Node Parsing (Properties, Anchors, Aliases, Scalars & Collections)
// =============================================================================

@(private = "file", require_results)
parse_node :: proc(p: ^Parser, block: bool, indentless_seq: bool) -> (val: Value, weight: u64) {
	if p.s.stopped || p.s.oom_hit {
		return make_scalar_value("", .Plain, scanner_span(&p.s, p.s.pos, p.s.pos), nil, false, true), 1
	}

	if p.depth >= p.max_depth {
		scanner_emit_error(
			&p.s,
			DIAG_M_YAML_DEPTH_LIMIT,
			scanner_span(&p.s, p.s.pos, p.s.pos),
			"yaml.depth_limit",
			"",
			"",
			"YAML nesting depth exceeds maximum allowed depth",
		)
		p.s.stopped = true
		return make_scalar_value("", .Plain, scanner_span(&p.s, p.s.pos, p.s.pos), nil, false, true), 1
	}
	p.depth += 1
	defer p.depth -= 1

	tok, ok := scanner_peek(&p.s)
	if !ok {
		return make_scalar_value("", .Plain, scanner_span(&p.s, p.s.pos, p.s.pos), nil, false, true), 1
	}

	// Alias node (`*name`): cannot have preceding anchor/tag properties.
	if tok.kind == .Alias {
		at := scanner_pop(&p.s)
		return build_alias_value(p, at)
	}

	// Fast path: untagged, unanchored scalar (~90% of all YAML nodes) — skips properties loop
	// and two redundant scanner_peek calls!
	if tok.kind == .Scalar {
		st := scanner_pop(&p.s)
		return make_scalar_value(st.text, st.style, st.span, nil, .Escaped in st.flags, false), 1
	}

	// Parse optional node properties (`&anchor` and `!tag` in either order).
	has_anchor := false
	has_tag := false
	anchor_name := ""
	anchor_span := sp.SPAN_EMPTY
	tag_resolved := ""
	tag_raw := ""
	tag_span := sp.SPAN_EMPTY
	prop_start_span := sp.SPAN_EMPTY
	prop_end_line: u32 = 0

	ct := tok
	cok := true
	if tok.kind == .Anchor || tok.kind == .Tag {
		for !p.s.stopped && !p.s.oom_hit {
			pt, pok := scanner_peek(&p.s)
			if !pok {
				break
			}
			if pt.kind == .Anchor {
				t := scanner_pop(&p.s)
				if !has_anchor && !has_tag {
					prop_start_span = t.span
				}
				prop_end_line = t.line
				if has_anchor {
					scanner_emit_error(
						&p.s,
						DIAG_M_YAML_DUPLICATE_ANCHOR_PROP,
						t.span,
						"yaml.duplicate_anchor",
						"single anchor per node",
						t.text,
						"node cannot have more than one anchor property",
					)
				} else {
					has_anchor = true
					anchor_name = t.text
					anchor_span = t.span
				}
				continue
			}
			if pt.kind == .Tag {
				t := scanner_pop(&p.s)
				if !has_anchor && !has_tag {
					prop_start_span = t.span
				}
				prop_end_line = t.line
				raw_tag := token_source_slice(&p.s, t.span)
				if has_tag {
					scanner_emit_error(
						&p.s,
						DIAG_M_YAML_DUPLICATE_TAG_PROP,
						t.span,
						"yaml.duplicate_tag",
						"single tag per node",
						raw_tag,
						"node cannot have more than one tag property",
					)
				} else {
					has_tag = true
					tag_raw = raw_tag
					tag_span = t.span
					is_verb := .Verbatim_Tag in t.flags
					handle := ""
					if !is_verb && len(raw_tag) >= len(t.text) {
						handle = raw_tag[:len(raw_tag) - len(t.text)]
					}
					if !is_verb && !(handle == "!" && len(t.text) == 0) {
						if cached, hit := parser_tag_cache_get(p, handle, t.text); hit {
							tag_resolved = cached
							continue
						}
					}
					budget_rem := p.max_tag_uri_bytes - p.tag_uri_bytes if p.tag_uri_bytes < p.max_tag_uri_bytes else 0
					resolved, res_status, alloc_bytes := resolve_tag_uri(
						p.s.a,
						handle,
						t.text,
						raw_tag,
						is_verb,
						Tag_Handle_Table{
							entries = p.tag_handles[:p.tag_handles_len],
							index   = p.tag_handle_index,
							seed    = p.tag_hash_seed,
						},
						budget_rem,
					)
					switch res_status {
					case .Ok:
						tag_resolved = resolved
						if alloc_bytes > 0 {
							p.tag_uri_bytes += alloc_bytes
							if !is_verb {
								if !parser_tag_cache_put(p, handle, t.text, resolved) {
									return {}, 1
								}
							}
						}
					case .Oom:
						scanner_emit_oom(&p.s)
						return {}, 1
					case .Undefined_Handle:
						scanner_emit_error(
							&p.s,
							DIAG_M_YAML_UNDEFINED_TAG_HANDLE,
							t.span,
							"yaml.undefined_tag_handle",
							"declared %TAG handle",
							handle,
							"tag uses an undeclared %TAG handle",
						)
						tag_resolved = raw_tag
					case .Invalid_Tag:
						scanner_emit_error(
							&p.s,
							DIAG_M_YAML_INVALID_TAG,
							t.span,
							"yaml.invalid_tag",
							"valid percent-encoded tag URI",
							raw_tag,
							"tag contains invalid URI percent-encoding",
						)
						tag_resolved = raw_tag
					case .Budget_Exceeded:
						if !p.tag_limit_emitted {
							p.tag_limit_emitted = true
							scanner_emit_error(
								&p.s,
								DIAG_M_YAML_TAG_EXPANSION_LIMIT,
								t.span,
								"yaml.tag_expansion_limit",
								"",
								handle,
								"resolved %TAG URI byte budget exceeded (potential memory-amplification DoS)",
							)
						}
						tag_resolved = raw_tag
					}
				}
				continue
			}
			break
		}
		ct, cok = scanner_peek(&p.s)
	}

	has_props := has_anchor || has_tag
	props: ^Node_Props = nil
	if has_props {
		np, np_err := arena.alloc_clone(p.s.a, Node_Props{
			anchor      = anchor_name,
			anchor_span = anchor_span,
			tag         = tag_resolved,
			tag_raw     = tag_raw,
			tag_span    = tag_span,
		})
		if np_err != nil {
			scanner_emit_oom(&p.s)
			return {}, 1
		}
		props = np
	}

	if !cok {
		// Empty node at EOF with optional properties.
		v := make_scalar_value("", .Plain, prop_start_span if has_props else scanner_span(&p.s, p.s.pos, p.s.pos), props, false, true)
		if has_tag && v.kind == .String &&
		   (tag_resolved == TAG_YAML_BOOL || tag_resolved == TAG_YAML_INT || tag_resolved == TAG_YAML_FLOAT) {
			scanner_emit_error(
				&p.s,
				DIAG_M_YAML_INVALID_TAG,
				v.span,
				"yaml.invalid_core_tag_value",
				tag_resolved,
				"",
				"scalar value does not match explicit YAML Core Schema tag",
			)
		}
		if has_anchor {
			if slot, idx, aok := parser_begin_anchor(p, anchor_name); aok {
				slot^ = v
				if idx >= 0 && idx < int(p.anchors_len) && p.anchors[idx].slot == slot {
					p.anchors[idx].in_progress = false
					p.anchors[idx].weight = 1
				}
			}
		}
		return v, 1
	}

	// YAML 1.2.2 forbids properties on an alias node (`&b *a` or `!t *a` -> SR86, SU74).
	if ct.kind == .Alias && has_props {
		at := scanner_pop(&p.s)
		scanner_emit_error(
			&p.s,
			DIAG_M_YAML_ALIAS_WITH_PROPERTIES,
			at.span,
			"yaml.alias_with_properties",
			"scalar or collection",
			at.text,
			"alias nodes cannot have anchor or tag properties",
		)
		return build_alias_value(p, at)
	}

	// Register anchor slot BEFORE parsing body so cyclic `*alias` inside collections is detected!
	anchor_slot: ^Value = nil
	anchor_idx := -1
	if has_anchor {
		slot, idx, aok := parser_begin_anchor(p, anchor_name)
		if !aok {
			return {}, 1
		}
		anchor_slot = slot
		anchor_idx = idx
	}

	node_val: Value
	node_weight: u64 = 1

	#partial switch ct.kind {
	case .Scalar:
		st := scanner_pop(&p.s)
		escaped := .Escaped in st.flags
		node_val = make_scalar_value(st.text, st.style, st.span, props, escaped, false)
		node_weight = 1

	case .Flow_Seq_Start:
		node_val, node_weight = parse_flow_sequence(p, props)

	case .Flow_Map_Start:
		node_val, node_weight = parse_flow_mapping(p, props)

	case .Block_Seq_Start:
		if block {
			if has_props && prop_end_line == ct.line {
				scanner_emit_error(
					&p.s,
					DIAG_M_YAML_UNEXPECTED_TOKEN,
					ct.span,
					"yaml.prop_same_line_block_seq",
					"line break before block sequence",
					"-",
					"node properties cannot appear on the same line as a block sequence",
				)
			}
			node_val, node_weight = parse_block_sequence(p, props, false)
		} else {
			node_val = make_scalar_value("", .Plain, prop_start_span if has_props else ct.span, props, false, true)
		}

	case .Block_Entry:
		if indentless_seq {
			if has_props && prop_end_line == ct.line {
				scanner_emit_error(
					&p.s,
					DIAG_M_YAML_UNEXPECTED_TOKEN,
					ct.span,
					"yaml.prop_same_line_block_seq",
					"line break before block sequence",
					"-",
					"node properties cannot appear on the same line as a block sequence",
				)
			}
			node_val, node_weight = parse_block_sequence(p, props, true)
		} else {
			empty_sp := prop_start_span if has_props else sp.empty_at(ct.span.start)
			node_val = make_scalar_value("", .Plain, empty_sp, props, false, true)
		}

	case .Block_Map_Start:
		if block {
			if has_props && prop_end_line == ct.line {
				scanner_emit_error(
					&p.s,
					DIAG_M_YAML_UNEXPECTED_TOKEN,
					ct.span,
					"yaml.prop_same_line_block_map",
					"line break before block mapping",
					"",
					"node properties cannot appear on the same line as a block mapping",
				)
			}
			node_val, node_weight = parse_block_mapping(p, props)
		} else {
			node_val = make_scalar_value("", .Plain, prop_start_span if has_props else ct.span, props, false, true)
		}

	case:
		// Empty node (e.g. `key:`, `- `, `&a\n`, `!str`).
		empty_sp := prop_start_span if has_props else sp.empty_at(ct.span.start)
		node_val = make_scalar_value("", .Plain, empty_sp, props, false, true)
		node_weight = 1
	}

	if has_tag && node_val.kind == .String &&
	   (tag_resolved == TAG_YAML_BOOL || tag_resolved == TAG_YAML_INT || tag_resolved == TAG_YAML_FLOAT) {
		found_text, _ := value_string(&node_val)
		scanner_emit_error(
			&p.s,
			DIAG_M_YAML_INVALID_TAG,
			node_val.span,
			"yaml.invalid_core_tag_value",
			tag_resolved,
			found_text,
			"scalar value does not match explicit YAML Core Schema tag",
		)
	}

	if anchor_slot != nil {
		anchor_slot^ = node_val
		if anchor_idx >= 0 && anchor_idx < int(p.anchors_len) && p.anchors[anchor_idx].slot == anchor_slot {
			p.anchors[anchor_idx].in_progress = false
			p.anchors[anchor_idx].weight = saturating_cap(node_weight, p.max_alias_expansions + 1)
		}
	}

	return node_val, node_weight
}

@(private = "file", require_results)
saturating_add_cap :: #force_inline proc "contextless" (a: u64, b: u64, limit: u64) -> u64 {
	if a >= limit || b >= limit || a > limit - b {
		return limit
	}
	return a + b
}

@(private = "file", require_results)
saturating_cap :: #force_inline proc "contextless" (v: u64, limit: u64) -> u64 {
	return min(v, limit)
}

@(private = "file", require_results)
build_alias_value :: proc(p: ^Parser, at: Token) -> (Value, u64) {
	target: ^Value = nil
	is_cycle := false
	weight: u64 = 1

	if entry, found := parser_find_anchor(p, at.text); found {
		target = entry.slot
		if entry.in_progress {
			is_cycle = true
			if !p.opts.allow_cyclic_aliases {
				scanner_emit_error(
					&p.s,
					DIAG_M_YAML_CYCLIC_ALIAS,
					at.span,
					"yaml.cyclic_alias",
					"acyclic alias target",
					at.text,
					"cyclic alias references an ancestor node currently being parsed",
				)
			}
		} else {
			weight = entry.weight
			cap_val := p.max_alias_expansions + 1
			p.doc_alias_expansions = saturating_add_cap(p.doc_alias_expansions, weight, cap_val)
			p.stream_alias_expansions = saturating_add_cap(p.stream_alias_expansions, weight, cap_val)
			if p.doc_alias_expansions > p.max_alias_expansions || p.stream_alias_expansions > p.max_alias_expansions {
				target = nil
				if !p.expansion_limit_emitted {
					p.expansion_limit_emitted = true
					scanner_emit_error(
						&p.s,
						DIAG_M_YAML_ALIAS_EXPANSION_LIMIT,
						at.span,
						"yaml.alias_expansion_limit",
						"",
						at.text,
						"alias expansion budget exceeded (potential billion-laughs YAML DoS)",
					)
				}
			}
		}
	} else {
		if !p.opts.allow_undefined_aliases {
			scanner_emit_error(
				&p.s,
				DIAG_M_YAML_UNDEFINED_ALIAS,
				at.span,
				"yaml.undefined_alias",
				"defined anchor",
				at.text,
				"alias references an anchor not defined earlier in this document",
			)
		}
	}

	aref, err := arena.alloc_clone(p.s.a, Alias_Ref{
		name      = at.text,
		name_span = at.span,
		target    = target,
		is_cycle  = is_cycle,
	})
	if err != nil {
		scanner_emit_oom(&p.s)
		return {}, 1
	}

	v := Value{
		span  = at.span,
		kind  = .Alias,
	}
	v.payload.alias_ptr = aref
	return v, weight
}

// =============================================================================
// Block & Flow Sequence Parsing
// =============================================================================

@(private = "file", require_results)
parse_block_sequence :: proc(p: ^Parser, props: ^Node_Props, indentless: bool) -> (Value, u64) {
	start_span := sp.SPAN_EMPTY
	end_pos: u32 = 0
	if !indentless {
		st := scanner_pop(&p.s) // Block_Seq_Start
		start_span = st.span
		end_pos = st.span.end
	}

	elem_base := p.elem_stage_len
	overflow: []Value = nil
	overflow_len: u32 = 0
	total_weight: u64 = 1
	weight_cap := p.max_alias_expansions + 1

	for !p.s.stopped && !p.s.oom_hit {
		tok, ok := scanner_peek(&p.s)
		if !ok {
			break
		}
		if !indentless && tok.kind == .Block_End {
			et := scanner_pop(&p.s)
			if et.span.end > end_pos {
				end_pos = et.span.end
			}
			break
		}
		if tok.kind != .Block_Entry {
			if indentless {
				break
			}
			scanner_emit_error(
				&p.s,
				DIAG_M_YAML_EXPECTED_TOKEN,
				tok.span,
				"yaml.expected_block_entry",
				"'-' or block end",
				tok.text,
				"expected '-' sequence entry or end of block sequence",
			)
			_ = scanner_pop(&p.s)
			continue
		}

		entry_tok := scanner_pop(&p.s)
		if start_span.start == 0 && start_span.end == 0 {
			start_span = entry_tok.span
		}
		if entry_tok.span.end > end_pos {
			end_pos = entry_tok.span.end
		}

		nt, nok := scanner_peek(&p.s)
		elem: Value
		ew: u64 = 1
		if !nok || nt.kind == .Block_Entry || nt.kind == .Block_End ||
		   nt.kind == .Document_Start || nt.kind == .Document_End || nt.kind == .Stream_End {
			elem = make_scalar_value("", .Plain, sp.empty_at(entry_tok.span.end), nil, false, true)
		} else {
			elem, ew = parse_node(p, true, false)
			if elem.span.end > end_pos {
				end_pos = elem.span.end
			}
		}

		total_weight = saturating_add_cap(total_weight, ew, weight_cap)
		if !stage_push_elem(p, elem_base, &overflow, &overflow_len, elem) {
			break
		}
	}

	seq_slice := stage_finish_elems(p, elem_base, overflow, overflow_len)
	if end_pos < start_span.start {
		end_pos = start_span.start
	}
	v := Value{
		props = props,
		span  = sp.from_bounds(start_span.start, end_pos),
		_len  = u32(len(seq_slice)),
		kind  = .Sequence,
	}
	v.payload.seq_ptr = raw_data(seq_slice)
	return v, total_weight
}

@(private = "file", require_results)
parse_flow_sequence :: proc(p: ^Parser, props: ^Node_Props) -> (Value, u64) {
	open_tok := scanner_pop(&p.s) // Flow_Seq_Start '['
	end_pos := open_tok.span.end

	elem_base := p.elem_stage_len
	overflow: []Value = nil
	overflow_len: u32 = 0
	total_weight: u64 = 1
	weight_cap := p.max_alias_expansions + 1

	first := true
	closed := false

	for !p.s.stopped && !p.s.oom_hit {
		tok, ok := scanner_peek(&p.s)
		if !ok || tok.kind == .Stream_End || tok.kind == .Document_Start || tok.kind == .Document_End {
			break
		}
		if tok.kind == .Flow_Seq_End {
			ct := scanner_pop(&p.s)
			end_pos = ct.span.end
			closed = true
			break
		}
		if !first {
			if tok.kind == .Flow_Entry {
				_ = scanner_pop(&p.s)
				// Allow trailing comma before `]`.
				if nt, nok := scanner_peek(&p.s); nok && nt.kind == .Flow_Seq_End {
					ct := scanner_pop(&p.s)
					end_pos = ct.span.end
					closed = true
					break
				}
			} else {
				scanner_emit_error(
					&p.s,
					DIAG_M_YAML_EXPECTED_TOKEN,
					tok.span,
					"yaml.expected_comma_or_rbracket",
					"',' or ']'",
					tok.text,
					"expected ',' or ']' in flow sequence",
				)
				if tok.kind == .Flow_Map_End {
					break
				}
				_ = scanner_pop(&p.s)
				continue
			}
		}
		first = false

		et, eok := scanner_peek(&p.s)
		if !eok || et.kind == .Stream_End || et.kind == .Document_Start || et.kind == .Document_End {
			break
		}
		if et.kind == .Flow_Entry {
			scanner_emit_error(
				&p.s,
				DIAG_M_YAML_UNEXPECTED_TOKEN,
				et.span,
				"yaml.empty_flow_seq_entry",
				"sequence element",
				",",
				"empty element before ',' in flow sequence",
			)
			continue
		}

		elem: Value
		ew: u64 = 1
		// Single-pair flow mapping inside flow sequence (`[a: b]`, `[? a : b]`, `[: b]`).
		if et.kind == .Key || et.kind == .Value {
			elem, ew = parse_flow_single_pair(p)
		} else {
			elem, ew = parse_node(p, false, false)
		}

		if elem.span.end > end_pos {
			end_pos = elem.span.end
		}
		total_weight = saturating_add_cap(total_weight, ew, weight_cap)
		if !stage_push_elem(p, elem_base, &overflow, &overflow_len, elem) {
			break
		}
	}

	if !closed {
		scanner_emit_error(
			&p.s,
			DIAG_M_YAML_UNCLOSED_DELIM,
			open_tok.span,
			"yaml.unclosed_flow_seq",
			"']'",
			"EOF",
			"unclosed flow sequence '['",
		)
	}

	seq_slice := stage_finish_elems(p, elem_base, overflow, overflow_len)
	v := Value{
		props = props,
		span  = sp.from_bounds(open_tok.span.start, end_pos),
		_len  = u32(len(seq_slice)),
		kind  = .Sequence,
		flags = {.Flow},
	}
	v.payload.seq_ptr = raw_data(seq_slice)
	return v, total_weight
}

// Parse a single-pair mapping inside a flow sequence (`[k: v]`, `[? k : v]`, `[: v]`).
@(private = "file", require_results)
parse_flow_single_pair :: proc(p: ^Parser) -> (Value, u64) {
	first_tok, _ := scanner_peek(&p.s)
	pair_start := first_tok.span.start
	pair_end := first_tok.span.end

	key_val: Value
	kw: u64 = 1
	val_val: Value
	vw: u64 = 1

	if first_tok.kind == .Key {
		kt := scanner_pop(&p.s)
		nt, nok := scanner_peek(&p.s)
		if !nok || nt.kind == .Value || nt.kind == .Flow_Entry || nt.kind == .Flow_Seq_End {
			key_val = make_scalar_value("", .Plain, sp.empty_at(kt.span.end), nil, false, true)
		} else {
			key_val, kw = parse_node(p, false, false)
			if key_val.span.end > pair_end {
				pair_end = key_val.span.end
			}
		}
		if vt, vok := scanner_peek(&p.s); vok && vt.kind == .Value {
			vtok := scanner_pop(&p.s)
			if vtok.span.end > pair_end {
				pair_end = vtok.span.end
			}
			at, aok := scanner_peek(&p.s)
			if !aok || at.kind == .Flow_Entry || at.kind == .Flow_Seq_End {
				val_val = make_scalar_value("", .Plain, sp.empty_at(vtok.span.end), nil, false, true)
			} else {
				val_val, vw = parse_node(p, false, false)
				if val_val.span.end > pair_end {
					pair_end = val_val.span.end
				}
			}
		} else {
			val_val = make_scalar_value("", .Plain, sp.empty_at(pair_end), nil, false, true)
		}
	} else {
		// Starts with `.Value` (`[: v]`) -> empty key!
		vtok := scanner_pop(&p.s)
		key_val = make_scalar_value("", .Plain, sp.empty_at(vtok.span.start), nil, false, true)
		at, aok := scanner_peek(&p.s)
		if !aok || at.kind == .Flow_Entry || at.kind == .Flow_Seq_End {
			val_val = make_scalar_value("", .Plain, sp.empty_at(vtok.span.end), nil, false, true)
		} else {
			val_val, vw = parse_node(p, false, false)
			if val_val.span.end > pair_end {
				pair_end = val_val.span.end
			}
		}
	}

	entries, err := arena.alloc_slice(p.s.a, Mapping_Entry, 1)
	if err != nil {
		scanner_emit_oom(&p.s)
		return {}, 1
	}
	pair_span := sp.from_bounds(pair_start, pair_end)
	entries[0] = Mapping_Entry{
		key   = key_val,
		value = val_val,
		span  = pair_span,
	}
	m, merr := arena.alloc_clone(p.s.a, Mapping{
		entries = entries,
		span    = pair_span,
	})
	if merr != nil {
		scanner_emit_oom(&p.s)
		return {}, 1
	}
	v := Value{
		span  = pair_span,
		kind  = .Mapping,
		flags = {.Flow, .Single_Pair},
	}
	v.payload.map_ptr = m
	return v, saturating_add_cap(1, saturating_add_cap(kw, vw, p.max_alias_expansions + 1), p.max_alias_expansions + 1)
}

// =============================================================================
// Block & Flow Mapping Parsing
// =============================================================================

@(private = "file", require_results)
parse_block_mapping :: proc(p: ^Parser, props: ^Node_Props) -> (Value, u64) {
	start_tok := scanner_pop(&p.s) // Block_Map_Start
	start_pos := start_tok.span.start
	end_pos := start_tok.span.end

	entry_base := p.entry_stage_len
	overflow: []Mapping_Entry = nil
	overflow_len: u32 = 0
	total_weight: u64 = 1
	weight_cap := p.max_alias_expansions + 1

	for !p.s.stopped && !p.s.oom_hit {
		tok, ok := scanner_peek(&p.s)
		if !ok {
			break
		}
		if tok.kind == .Block_End {
			et := scanner_pop(&p.s)
			if et.span.end > end_pos {
				end_pos = et.span.end
			}
			break
		}

		entry_start := tok.span.start
		entry_end := tok.span.end
		key_val: Value
		val_val: Value
		kw: u64 = 1
		vw: u64 = 1

		if tok.kind == .Key {
			kt := scanner_pop(&p.s)
			nt, nok := scanner_peek(&p.s)
			if !nok || nt.kind == .Key || nt.kind == .Value || nt.kind == .Block_End {
				key_val = make_scalar_value("", .Plain, sp.empty_at(kt.span.end), nil, false, true)
			} else {
				key_val, kw = parse_node(p, true, true)
				if key_val.span.end > entry_end {
					entry_end = key_val.span.end
				}
			}

			// Optional `.Value` (`:`).
			if vt, vok := scanner_peek(&p.s); vok && vt.kind == .Value {
				vtok := scanner_pop(&p.s)
				if vtok.span.end > entry_end {
					entry_end = vtok.span.end
				}
				at, aok := scanner_peek(&p.s)
				if !aok || at.kind == .Key || at.kind == .Value || at.kind == .Block_End {
					val_val = make_scalar_value("", .Plain, sp.empty_at(vtok.span.end), nil, false, true)
				} else {
					// Block mapping value allows indentless block sequence (`key:\n- a`)!
					val_val, vw = parse_node(p, true, true)
					if val_val.span.end > entry_end {
						entry_end = val_val.span.end
					}
				}
			} else {
				val_val = make_scalar_value("", .Plain, sp.empty_at(entry_end), nil, false, true)
			}
		} else if tok.kind == .Value {
			// Empty implicit key (`: value`).
			vtok := scanner_pop(&p.s)
			key_val = make_scalar_value("", .Plain, sp.empty_at(vtok.span.start), nil, false, true)
			at, aok := scanner_peek(&p.s)
			if !aok || at.kind == .Key || at.kind == .Value || at.kind == .Block_End {
				val_val = make_scalar_value("", .Plain, sp.empty_at(vtok.span.end), nil, false, true)
			} else {
				val_val, vw = parse_node(p, true, true)
				if val_val.span.end > entry_end {
					entry_end = val_val.span.end
				}
			}
		} else {
			scanner_emit_error(
				&p.s,
				DIAG_M_YAML_EXPECTED_TOKEN,
				tok.span,
				"yaml.expected_mapping_key",
				"mapping key or block end",
				tok.text,
				"expected mapping key or end of block mapping",
			)
			_ = scanner_pop(&p.s)
			continue
		}

		if entry_end > end_pos {
			end_pos = entry_end
		}
		me := Mapping_Entry{
			key   = key_val,
			value = val_val,
			span  = sp.from_bounds(entry_start, entry_end),
		}
		total_weight = saturating_add_cap(total_weight, saturating_add_cap(kw, vw, weight_cap), weight_cap)
		if !stage_push_entry(p, entry_base, &overflow, &overflow_len, me) {
			break
		}
	}

	entries := stage_finish_entries(p, entry_base, overflow, overflow_len)
	if end_pos < start_pos {
		end_pos = start_pos
	}
	map_span := sp.from_bounds(start_pos, end_pos)
	m := finalize_mapping(p, entries, map_span)
	v := Value{
		props = props,
		span  = map_span,
		kind  = .Mapping,
	}
	v.payload.map_ptr = m
	return v, total_weight
}

@(private = "file", require_results)
parse_flow_mapping :: proc(p: ^Parser, props: ^Node_Props) -> (Value, u64) {
	open_tok := scanner_pop(&p.s) // Flow_Map_Start '{'
	end_pos := open_tok.span.end

	entry_base := p.entry_stage_len
	overflow: []Mapping_Entry = nil
	overflow_len: u32 = 0
	total_weight: u64 = 1
	weight_cap := p.max_alias_expansions + 1

	first := true
	closed := false

	for !p.s.stopped && !p.s.oom_hit {
		tok, ok := scanner_peek(&p.s)
		if !ok || tok.kind == .Stream_End || tok.kind == .Document_Start || tok.kind == .Document_End {
			break
		}
		if tok.kind == .Flow_Map_End {
			ct := scanner_pop(&p.s)
			end_pos = ct.span.end
			closed = true
			break
		}
		if !first {
			if tok.kind == .Flow_Entry {
				_ = scanner_pop(&p.s)
				if nt, nok := scanner_peek(&p.s); nok && nt.kind == .Flow_Map_End {
					ct := scanner_pop(&p.s)
					end_pos = ct.span.end
					closed = true
					break
				}
			} else {
				scanner_emit_error(
					&p.s,
					DIAG_M_YAML_EXPECTED_TOKEN,
					tok.span,
					"yaml.expected_comma_or_rbrace",
					"',' or '}'",
					tok.text,
					"expected ',' or '}' in flow mapping",
				)
				if tok.kind == .Flow_Seq_End {
					break
				}
				_ = scanner_pop(&p.s)
				continue
			}
		}
		first = false

		et, eok := scanner_peek(&p.s)
		if !eok || et.kind == .Stream_End || et.kind == .Document_Start || et.kind == .Document_End {
			break
		}
		if et.kind == .Flow_Entry {
			scanner_emit_error(
				&p.s,
				DIAG_M_YAML_UNEXPECTED_TOKEN,
				et.span,
				"yaml.empty_flow_map_entry",
				"mapping entry",
				",",
				"empty entry before ',' in flow mapping",
			)
			continue
		}

		entry_start := et.span.start
		entry_end := et.span.end
		key_val: Value
		val_val: Value
		kw: u64 = 1
		vw: u64 = 1

		if et.kind == .Key {
			kt := scanner_pop(&p.s)
			nt, nok := scanner_peek(&p.s)
			if !nok || nt.kind == .Value || nt.kind == .Flow_Entry || nt.kind == .Flow_Map_End {
				key_val = make_scalar_value("", .Plain, sp.empty_at(kt.span.end), nil, false, true)
			} else {
				key_val, kw = parse_node(p, false, false)
				if key_val.span.end > entry_end {
					entry_end = key_val.span.end
				}
			}
			if vt, vok := scanner_peek(&p.s); vok && vt.kind == .Value {
				vtok := scanner_pop(&p.s)
				if vtok.span.end > entry_end {
					entry_end = vtok.span.end
				}
				at, aok := scanner_peek(&p.s)
				if !aok || at.kind == .Flow_Entry || at.kind == .Flow_Map_End {
					val_val = make_scalar_value("", .Plain, sp.empty_at(vtok.span.end), nil, false, true)
				} else {
					val_val, vw = parse_node(p, false, false)
					if val_val.span.end > entry_end {
						entry_end = val_val.span.end
					}
				}
			} else {
				val_val = make_scalar_value("", .Plain, sp.empty_at(entry_end), nil, false, true)
			}
		} else if et.kind == .Value {
			// Empty key (`{: val}` or `{:}`).
			vtok := scanner_pop(&p.s)
			key_val = make_scalar_value("", .Plain, sp.empty_at(vtok.span.start), nil, false, true)
			at, aok := scanner_peek(&p.s)
			if !aok || at.kind == .Flow_Entry || at.kind == .Flow_Map_End {
				val_val = make_scalar_value("", .Plain, sp.empty_at(vtok.span.end), nil, false, true)
			} else {
				val_val, vw = parse_node(p, false, false)
				if val_val.span.end > entry_end {
					entry_end = val_val.span.end
				}
			}
		} else {
			// Key with omitted value (`{a, b}` -> `{a: null, b: null}`).
			key_val, kw = parse_node(p, false, false)
			if key_val.span.end > entry_end {
				entry_end = key_val.span.end
			}
			if vt, vok := scanner_peek(&p.s); vok && vt.kind == .Value {
				vtok := scanner_pop(&p.s)
				if vtok.span.end > entry_end {
					entry_end = vtok.span.end
				}
				at, aok := scanner_peek(&p.s)
				if !aok || at.kind == .Flow_Entry || at.kind == .Flow_Map_End {
					val_val = make_scalar_value("", .Plain, sp.empty_at(vtok.span.end), nil, false, true)
				} else {
					val_val, vw = parse_node(p, false, false)
					if val_val.span.end > entry_end {
						entry_end = val_val.span.end
					}
				}
			} else {
				val_val = make_scalar_value("", .Plain, sp.empty_at(entry_end), nil, false, true)
			}
		}

		if entry_end > end_pos {
			end_pos = entry_end
		}
		me := Mapping_Entry{
			key   = key_val,
			value = val_val,
			span  = sp.from_bounds(entry_start, entry_end),
		}
		total_weight = saturating_add_cap(total_weight, saturating_add_cap(kw, vw, weight_cap), weight_cap)
		if !stage_push_entry(p, entry_base, &overflow, &overflow_len, me) {
			break
		}
	}

	if !closed {
		scanner_emit_error(
			&p.s,
			DIAG_M_YAML_UNCLOSED_DELIM,
			open_tok.span,
			"yaml.unclosed_flow_map",
			"'}'",
			"EOF",
			"unclosed flow mapping '{'",
		)
	}

	entries := stage_finish_entries(p, entry_base, overflow, overflow_len)
	map_span := sp.from_bounds(open_tok.span.start, end_pos)
	m := finalize_mapping(p, entries, map_span)
	v := Value{
		props = props,
		span  = map_span,
		kind  = .Mapping,
		flags = {.Flow},
	}
	v.payload.map_ptr = m
	return v, total_weight
}

// =============================================================================
// Mapping Finalization (Seeded Open-Addressing Index + Scalar Duplicate Guard)
// =============================================================================

@(private = "file", require_results)
scalar_key_hash :: proc "contextless" (v: ^Value, seed: u64) -> (u64, bool) {
	r, ok := resolve_alias(v)
	if !ok {
		return 0, false
	}
	#partial switch r.kind {
	case .Null:
		return mix_u64(0x100000001 ~ seed), true
	case .Bool:
		b: u64 = 0x200000003 if r.payload.bool_val else 0x200000002
		return mix_u64(b ~ seed), true
	case .Int:
		return mix_u64(u64(r.payload.int_val) ~ (seed ~ 0x300000005)), true
	case .Float:
		f := r.payload.float_val
		bits: u64
		if math.is_nan(f) {
			bits = 0x7ff8000000000001
		} else if f == 0.0 {
			bits = 0
		} else {
			bits = transmute(u64)f
		}
		return mix_u64(bits ~ (seed ~ 0x400000007)), true
	case .String:
		s := string(r.payload.str_ptr[:r._len]) if (r._len > 0 && r.payload.str_ptr != nil) else ""
		return hash_string_seeded(s, seed ~ 0x500000009), true
	}
	return 0, false
}

@(private = "file", require_results)
scalar_keys_equal :: proc "contextless" (a: ^Value, b: ^Value) -> bool {
	ra, oka := resolve_alias(a)
	rb, okb := resolve_alias(b)
	if !oka || !okb || ra.kind != rb.kind {
		return false
	}
	#partial switch ra.kind {
	case .Null:
		return true
	case .Bool:
		return ra.payload.bool_val == rb.payload.bool_val
	case .Int:
		return ra.payload.int_val == rb.payload.int_val
	case .Float:
		fa := ra.payload.float_val
		fb := rb.payload.float_val
		if math.is_nan(fa) && math.is_nan(fb) {
			return true
		}
		return fa == fb
	case .String:
		sa := string(ra.payload.str_ptr[:ra._len]) if (ra._len > 0 && ra.payload.str_ptr != nil) else ""
		sb := string(rb.payload.str_ptr[:rb._len]) if (rb._len > 0 && rb.payload.str_ptr != nil) else ""
		return sa == sb
	}
	return false
}

@(private = "file")
check_duplicate_scalar_keys :: proc(p: ^Parser, entries: []Mapping_Entry, skip_strings: bool, seed: u64) {
	n := len(entries)
	if n <= 1 {
		return
	}
	if n < 32 {
		for i in 1 ..< n {
			ri, oki := resolve_alias(&entries[i].key)
			if !oki || ri.kind == .Sequence || ri.kind == .Mapping || (skip_strings && ri.kind == .String) {
				continue
			}
			for j in 0 ..< i {
				if scalar_keys_equal(&entries[i].key, &entries[j].key) {
					found_str := ""
					if ri.kind == .String && ri._len > 0 && ri.payload.str_ptr != nil {
						found_str = string(ri.payload.str_ptr[:ri._len])
					}
					scanner_emit_error(
						&p.s,
						DIAG_M_YAML_DUPLICATE_KEY,
						entries[i].key.span,
						"yaml.duplicate_key",
						"unique mapping key",
						found_str,
						"duplicate key in YAML mapping",
					)
					break
				}
			}
		}
		return
	}

	// O(N) open-addressing hash check for large mappings under reject_duplicate_keys.
	cap := 64
	for cap < n * 2 {
		cap <<= 1
	}
	seen, err := arena.alloc_slice(p.s.a, u32, cap)
	if err != nil {
		scanner_emit_oom(&p.s)
		return
	}
	mask := u32(cap - 1)
	for i in 0 ..< n {
		ri, oki := resolve_alias(&entries[i].key)
		if !oki || ri.kind == .Sequence || ri.kind == .Mapping || (skip_strings && ri.kind == .String) {
			continue
		}
		h, hok := scalar_key_hash(&entries[i].key, seed)
		if !hok {
			continue
		}
		slot := u32(h) & mask
		for {
			existing := seen[slot]
			if existing == 0 {
				seen[slot] = u32(i + 1)
				break
			}
			if scalar_keys_equal(&entries[i].key, &entries[existing - 1].key) {
				found_str := ""
				if ri.kind == .String && ri._len > 0 && ri.payload.str_ptr != nil {
					found_str = string(ri.payload.str_ptr[:ri._len])
				}
				scanner_emit_error(
					&p.s,
					DIAG_M_YAML_DUPLICATE_KEY,
					entries[i].key.span,
					"yaml.duplicate_key",
					"unique mapping key",
					found_str,
					"duplicate key in YAML mapping",
				)
				break
			}
			slot = (slot + 1) & mask
		}
	}
}

@(private = "file", require_results)
finalize_mapping :: proc(p: ^Parser, entries: []Mapping_Entry, span: sp.Span) -> ^Mapping {
	if p.s.oom_hit || p.s.a == nil {
		return nil
	}

	m, err := arena.alloc_clone(p.s.a, Mapping{
		entries = entries,
		span    = span,
	})
	if err != nil {
		scanner_emit_oom(&p.s)
		return nil
	}

	n := len(entries)
	// Hot fast path: skip scanning keys completely for small mappings without duplicate checking!
	if n < MAPPING_INDEX_THRESHOLD && !p.opts.reject_duplicate_keys {
		return m
	}

	seed := make_hash_seed(uintptr(m), len(p.s.src))
	m._hash_seed = seed

	// Count string keys (and non-string scalar keys when duplicate checking is enabled).
	str_keys := 0
	non_str_scalars := 0
	for i in 0 ..< n {
		r, ok := resolve_alias(&entries[i].key)
		if !ok {
			continue
		}
		if r.kind == .String {
			str_keys += 1
		} else if r.kind != .Sequence && r.kind != .Mapping {
			non_str_scalars += 1
		}
	}

	built_str_index := false
	if str_keys >= MAPPING_INDEX_THRESHOLD {
		cap := 32
		for cap < str_keys * 2 {
			cap <<= 1
		}
		idx_mem, ierr := arena.alloc_slice(p.s.a, u32, cap)
		if ierr != nil {
			scanner_emit_oom(&p.s)
			return nil
		}
		mask := u32(cap - 1)
		for i in 0 ..< n {
			ks, ok := value_string(&entries[i].key)
			if !ok {
				continue
			}
			slot := u32(hash_string_seeded(ks, seed)) & mask
			for {
				existing := idx_mem[slot]
				if existing == 0 {
					idx_mem[slot] = u32(i + 1)
					break
				}
				prev_ks, _ := value_string(&entries[existing - 1].key)
				if prev_ks == ks {
					if p.opts.reject_duplicate_keys {
						scanner_emit_error(
							&p.s,
							DIAG_M_YAML_DUPLICATE_KEY,
							entries[i].key.span,
							"yaml.duplicate_key",
							"unique mapping key",
							ks,
							"duplicate key in YAML mapping",
						)
					}
					// Last-write-wins for O(1) lookup.
					idx_mem[slot] = u32(i + 1)
					break
				}
				slot = (slot + 1) & mask
			}
		}
		m._index = idx_mem
		built_str_index = true
	}

	if p.opts.reject_duplicate_keys && n > 1 {
		if built_str_index {
			if non_str_scalars > 1 {
				check_duplicate_scalar_keys(p, entries, true, seed)
			}
		} else if str_keys + non_str_scalars > 1 {
			check_duplicate_scalar_keys(p, entries, false, seed)
		}
	}

	return m
}

// =============================================================================
// Stack + Arena Staging Helpers (Zero context.allocator Usage!)
// =============================================================================

@(private = "file", require_results)
stage_push_elem :: proc(
	p: ^Parser,
	base: u32,
	overflow: ^[]Value,
	overflow_len: ^u32,
	v: Value,
) -> bool {
	if overflow^ == nil && int(p.elem_stage_len) < len(p.elem_stage) {
		p.elem_stage[p.elem_stage_len] = v
		p.elem_stage_len += 1
		return true
	}
	if overflow^ == nil {
		inline_count := p.elem_stage_len - base
		new_cap := max(int(inline_count) * 2, 32)
		dst, err := arena.alloc_slice(p.s.a, Value, new_cap)
		if err != nil {
			scanner_emit_oom(&p.s)
			return false
		}
		if inline_count > 0 {
			copy(dst[:inline_count], p.elem_stage[base:p.elem_stage_len])
		}
		p.elem_stage_len = base
		overflow^ = dst
		overflow_len^ = inline_count
	} else if int(overflow_len^) >= len(overflow^) {
		new_cap := max(len(overflow^) * 2, 32)
		dst, err := arena.alloc_slice(p.s.a, Value, new_cap)
		if err != nil {
			scanner_emit_oom(&p.s)
			return false
		}
		copy(dst[:overflow_len^], overflow^[:overflow_len^])
		overflow^ = dst
	}
	overflow^[overflow_len^] = v
	overflow_len^ += 1
	return true
}

@(private = "file", require_results)
stage_finish_elems :: proc(
	p: ^Parser,
	base: u32,
	overflow: []Value,
	overflow_len: u32,
) -> []Value {
	if overflow != nil {
		return overflow[:overflow_len]
	}
	count := p.elem_stage_len - base
	p.elem_stage_len = base
	if count == 0 || p.s.oom_hit {
		return nil
	}
	dst, err := arena.alloc_slice(p.s.a, Value, int(count))
	if err != nil {
		scanner_emit_oom(&p.s)
		return nil
	}
	copy(dst, p.elem_stage[base:base + count])
	return dst
}

@(private = "file", require_results)
stage_push_entry :: proc(
	p: ^Parser,
	base: u32,
	overflow: ^[]Mapping_Entry,
	overflow_len: ^u32,
	e: Mapping_Entry,
) -> bool {
	if overflow^ == nil && int(p.entry_stage_len) < len(p.entry_stage) {
		p.entry_stage[p.entry_stage_len] = e
		p.entry_stage_len += 1
		return true
	}
	if overflow^ == nil {
		inline_count := p.entry_stage_len - base
		new_cap := max(int(inline_count) * 2, 32)
		dst, err := arena.alloc_slice(p.s.a, Mapping_Entry, new_cap)
		if err != nil {
			scanner_emit_oom(&p.s)
			return false
		}
		if inline_count > 0 {
			copy(dst[:inline_count], p.entry_stage[base:p.entry_stage_len])
		}
		p.entry_stage_len = base
		overflow^ = dst
		overflow_len^ = inline_count
	} else if int(overflow_len^) >= len(overflow^) {
		new_cap := max(len(overflow^) * 2, 32)
		dst, err := arena.alloc_slice(p.s.a, Mapping_Entry, new_cap)
		if err != nil {
			scanner_emit_oom(&p.s)
			return false
		}
		copy(dst[:overflow_len^], overflow^[:overflow_len^])
		overflow^ = dst
	}
	overflow^[overflow_len^] = e
	overflow_len^ += 1
	return true
}

@(private = "file", require_results)
stage_finish_entries :: proc(
	p: ^Parser,
	base: u32,
	overflow: []Mapping_Entry,
	overflow_len: u32,
) -> []Mapping_Entry {
	if overflow != nil {
		return overflow[:overflow_len]
	}
	count := p.entry_stage_len - base
	p.entry_stage_len = base
	if count == 0 || p.s.oom_hit {
		return nil
	}
	dst, err := arena.alloc_slice(p.s.a, Mapping_Entry, int(count))
	if err != nil {
		scanner_emit_oom(&p.s)
		return nil
	}
	copy(dst, p.entry_stage[base:base + count])
	return dst
}
