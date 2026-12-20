#+vet explicit-allocators
package mimir_xml

import "core:mem"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"

@(private = "file")
STACK_ATTR_CAP :: 16

@(private = "file")
STACK_NS_CAP :: 8

@(private = "file")
STACK_FRAME_CAP :: 32

@(private = "file")
STACK_CHILD_CAP :: 64

@(private = "file")
STACK_NS_STACK_CAP :: 16

@(private = "file")
STACK_TEXT_CAP :: 256

@(private = "file")
ATTR_DEDUP_HASH_THRESHOLD :: 16

@(private = "file")
NS_INDEX_THRESHOLD :: 16

@(private = "file")
DTD_ENTITY_INDEX_THRESHOLD :: 16

@(private = "file")
MAX_ENTITY_RECURSION :: 16

@(private = "file")
MAX_ENTITY_EXPANSION_BYTES :: u64(16 * 1024 * 1024)

@(private = "file")
Scratch :: struct($T: typeid) {
	data: [^]T,
	len:  int,
	cap:  int,
}

@(private = "file")
Open_Frame :: struct {
	elem:            ^Element,
	child_base:      int,
	ns_base:         int,
	prev_default_ns: string,
	changed_default: bool,
}

@(private = "file")
Ns_Binding :: struct {
	prefix:    string,
	uri:       string,
	prev_same: i32,
}

@(private = "file")
Parsed_Name :: struct {
	qualified:  string,
	prefix:     string,
	local:      string,
	start:      int,
	end:        int,
	has_prefix: bool,
	ok:         bool,
}

@(private = "file")
Scratch_Buf :: struct {
	stack:   [STACK_TEXT_CAP]u8,
	slen:    int,
	spilled: bool,
}

@(private = "file")
Parser :: struct {
	a:                     ^arena.Arena,
	alloc:                 mem.Allocator,
	src:                   string,
	pos:                   int,
	end:                   int,
	source_id:             sp.Source_Id,
	base_offset:           u32,
	bag:                   ^diag.Diag_Bag,
	opts:                  Parse_Options,
	max_depth:             u32,
	max_errors:            u32,
	max_entity_expansions: u32,
	error_count:           u32,
	next_id:               u32,
	entity_expansions:      u32,
	entity_expanded_bytes:  u64,
	hash_seed:              u64,
	has_errors:             bool,
	oom_hit:                bool,
	stop_parsing:           bool,
	seen_root:              bool,
	seen_doctype:           bool,
	dtd_entity_index_built: bool,
	default_ns_uri:         string,
	dtd_entities:           []Entity_Decl,
	dtd_entity_index:       []u32,
	frames:                 Scratch(Open_Frame),
	child_stage:            Scratch(Node),
	ns_stack:               Scratch(Ns_Binding),
	ns_index:               []u32,
	ns_index_count:         int,
	attr_stage:             [dynamic]Attribute,
	ns_stage:               [dynamic]Namespace_Decl,
	text_buf:               [dynamic]u8,
	dedup_table:            [dynamic]u32,
	small_attrs:            [STACK_ATTR_CAP]Attribute,
	small_ns:               [STACK_NS_CAP]Namespace_Decl,
	scratch:                Scratch_Buf,
}

// =============================================================================
// Core Helpers: Span, Node ID, Diagnostics, OOM, Hashing, Staging
// =============================================================================

@(private = "file", require_results)
parser_span :: #force_inline proc "contextless" (p: ^Parser, start, end: int) -> sp.Span {
	return sp.from_bounds(p.base_offset + u32(start), p.base_offset + u32(end))
}

@(private = "file", require_results)
parser_point_span :: #force_inline proc "contextless" (p: ^Parser, offset: int) -> sp.Span {
	end_pos := offset + 1 if offset < p.end else offset
	return sp.from_bounds(p.base_offset + u32(offset), p.base_offset + u32(end_pos))
}

@(private = "file", require_results)
parser_next_id :: #force_inline proc "contextless" (p: ^Parser) -> Node_Id {
	id := Node_Id(p.next_id)
	p.next_id += 1
	return id
}

@(private = "file")
parser_emit_oom :: proc(p: ^Parser) {
	if p.oom_hit {
		return
	}
	p.oom_hit = true
	p.has_errors = true
	p.stop_parsing = true
	if p.bag != nil {
		diag.bag_push(p.bag, diag.Diagnostic{
			span      = sp.empty_at(p.base_offset) if p.base_offset < max(u32) else sp.SPAN_EMPTY,
			source_id = p.source_id,
			code      = diag.DIAG_X_ENGINE_OOM,
			severity  = .Error,
			flags     = {.Fatal},
			tag       = "xml.oom",
			hint      = "arena exhausted while parsing XML",
		})
	}
}

@(private = "file")
parser_emit_error :: proc(
	p: ^Parser,
	code: diag.Diag_Code,
	span: sp.Span,
	tag: string,
	hint: string,
	expected: string = "",
	found: string = "",
	opened_at: sp.Span = sp.SPAN_NONE,
	opened_text: string = "",
) {
	p.has_errors = true
	p.error_count += 1
	if p.error_count > p.max_errors {
		if p.error_count == p.max_errors + 1 {
			p.stop_parsing = true
			if p.bag != nil {
				diag.bag_push(p.bag, diag.Diagnostic{
					span      = span,
					source_id = p.source_id,
					code      = DIAG_M_XML_ERROR_LIMIT,
					severity  = .Error,
					flags     = {.Fatal},
					tag       = "xml.error_limit",
					hint      = "maximum XML error limit reached",
				})
			}
		}
		return
	}

	if p.bag == nil {
		return
	}

	labels: []diag.Diag_Label
	if opened_at != sp.SPAN_NONE && p.a != nil && !p.oom_hit {
		lbl, err := arena.alloc_slice_clone(p.a, []diag.Diag_Label{
			{
				text      = opened_text,
				span      = opened_at,
				source_id = p.source_id,
				kind      = .Opened_At,
			},
		})
		if err == nil {
			labels = lbl
		}
	}

	diag.bag_push(p.bag, diag.Diagnostic{
		span      = span,
		source_id = p.source_id,
		code      = code,
		severity  = .Error,
		tag       = tag,
		expected  = expected,
		found     = found,
		hint      = hint,
		labels    = labels,
	})
}

// Splitmix64 finalizer for collision-resistant seeded hashing (mirrors packages/yaml/query.odin).
@(private = "file", require_results)
mix_u64 :: #force_inline proc "contextless" (x: u64) -> u64 {
	z := x
	z ~= z >> 30
	z *= 0xbf58476d1ce4e5b9
	z ~= z >> 27
	z *= 0x94d049bb133111eb
	z ~= z >> 31
	return z
}

@(private = "file", require_results)
make_hash_seed :: #force_inline proc "contextless" (ptr_addr: uintptr, src_len: int) -> u64 {
	return mix_u64((u64(ptr_addr) ~ (u64(src_len) << 32)) | 1)
}

@(private = "file", require_results)
hash_string_seeded :: #force_inline proc "contextless" (s: string, seed: u64) -> u64 #no_bounds_check {
	h: u64 = 0xcbf29ce484222325 ~ seed
	for i in 0 ..< len(s) {
		h ~= u64(s[i])
		h *= 0x100000001b3
	}
	return mix_u64(h)
}

@(private = "file", require_results)
hash_pair_seeded :: #force_inline proc "contextless" (a, b: string, seed: u64) -> u64 #no_bounds_check {
	h: u64 = 0xcbf29ce484222325 ~ seed
	for i in 0 ..< len(a) {
		h ~= u64(a[i])
		h *= 0x100000001b3
	}
	h ~= 0xFF
	h *= 0x100000001b3
	for i in 0 ..< len(b) {
		h ~= u64(b[i])
		h *= 0x100000001b3
	}
	return mix_u64(h)
}

@(private = "file", require_results)
next_pow2 :: #force_inline proc "contextless" (n: int) -> int {
	v := 32
	for v < n {
		v <<= 1
	}
	return v
}

@(private = "file", require_results)
scratch_push :: #force_inline proc(p: ^Parser, s: ^Scratch($T), val: T) -> bool #no_bounds_check {
	n := s.len
	if n < s.cap {
		s.data[n] = val
		s.len = n + 1
		return true
	}
	return _scratch_push_grow(p, s, val)
}

@(private = "file", cold, require_results)
_scratch_push_grow :: #force_no_inline proc(p: ^Parser, s: ^Scratch($T), val: T) -> bool #no_bounds_check {
	if p.oom_hit || p.a == nil {
		parser_emit_oom(p)
		return false
	}
	new_cap := max(s.cap * 2, 32)
	dst, err := arena.alloc_slice(p.a, T, new_cap)
	if err != nil {
		parser_emit_oom(p)
		return false
	}
	if s.len > 0 {
		copy(dst[:s.len], s.data[:s.len])
	}
	dst[s.len] = val
	s.data = raw_data(dst)
	s.len += 1
	s.cap = new_cap
	return true
}

@(private = "file")
append_child :: #force_inline proc(p: ^Parser, n: Node) -> bool {
	if p.oom_hit {
		return false
	}
	return scratch_push(p, &p.child_stage, n)
}

@(private = "file")
scratch_reset :: #force_inline proc(p: ^Parser, sb: ^Scratch_Buf) {
	sb.slen = 0
	sb.spilled = false
	non_zero_resize(&p.text_buf, 0)
}

@(private = "file")
scratch_append_byte :: proc(p: ^Parser, sb: ^Scratch_Buf, b: u8) -> bool #no_bounds_check {
	if !sb.spilled {
		if sb.slen < STACK_TEXT_CAP {
			sb.stack[sb.slen] = b
			sb.slen += 1
			return true
		}
		if _, err := append(&p.text_buf, ..sb.stack[:sb.slen]); err != .None {
			parser_emit_oom(p)
			return false
		}
		sb.spilled = true
	}
	if _, err := append(&p.text_buf, b); err != .None {
		parser_emit_oom(p)
		return false
	}
	return true
}

@(private = "file")
scratch_append_slice :: proc(p: ^Parser, sb: ^Scratch_Buf, s: string) -> bool #no_bounds_check {
	if len(s) == 0 {
		return true
	}
	if !sb.spilled {
		if sb.slen + len(s) <= STACK_TEXT_CAP {
			copy(sb.stack[sb.slen:], s)
			sb.slen += len(s)
			return true
		}
		if _, err := append(&p.text_buf, ..sb.stack[:sb.slen]); err != .None {
			parser_emit_oom(p)
			return false
		}
		sb.spilled = true
	}
	if _, err := append(&p.text_buf, ..transmute([]u8)s); err != .None {
		parser_emit_oom(p)
		return false
	}
	return true
}

@(private = "file", require_results)
scratch_commit_string :: proc(p: ^Parser, sb: ^Scratch_Buf) -> (string, bool) {
	src_slice := string(p.text_buf[:]) if sb.spilled else string(sb.stack[:sb.slen])
	if len(src_slice) == 0 {
		return "", true
	}
	s, err := arena.alloc_string(p.a, src_slice)
	if err != nil {
		parser_emit_oom(p)
		return "", false
	}
	return s, true
}

@(private = "file", require_results)
ascii_eq_ignore_case :: #force_inline proc "contextless" (a, b: string) -> bool #no_bounds_check {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		ca := a[i]
		cb := b[i]
		if ca >= 'A' && ca <= 'Z' {
			ca += 32
		}
		if cb >= 'A' && cb <= 'Z' {
			cb += 32
		}
		if ca != cb {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
skip_ws_fast :: #force_inline proc "contextless" (src: string, pos, end: int) -> int #no_bounds_check {
	if pos >= end {
		return end
	}
	raw := raw_data(src)
	b := raw[pos]
	if b != ' ' && b != '\t' && b != '\n' && b != '\r' {
		return pos
	}
	next := pos + 1
	if next < end {
		b2 := raw[next]
		if b2 != ' ' && b2 != '\t' && b2 != '\n' && b2 != '\r' {
			return next
		}
	}
	return simd_skip_xml_ws(src, next, end)
}

// =============================================================================
// Name & QName Scanning
// =============================================================================

@(private = "file", require_results)
parse_name :: proc(p: ^Parser, allow_colon: bool = true) -> Parsed_Name #no_bounds_check {
	start := p.pos
	if start >= p.end {
		return Parsed_Name{start = start, end = start, ok = false}
	}

	raw := raw_data(p.src)
	b0 := raw[start]
	first_colon := -1
	colon_count := 0
	pos := start

	if b0 < 0x80 {
		if !is_ascii_name_start(b0) {
			return Parsed_Name{start = start, end = start, ok = false}
		}
		// Fast NEON scan across ASCII NameChar run + simultaneous colon tracking.
		name_end, fc, cc := simd_scan_ascii_qname(p.src, start, p.end)
		pos = name_end
		first_colon = fc
		colon_count = cc
	} else {
		cp, width, utf8_ok := decode_utf8_strict(p.src, start, p.end)
		if !utf8_ok {
			parser_emit_error(
				p,
				DIAG_M_XML_INVALID_UTF8,
				parser_span(p, start, start + max(width, 1)),
				"xml.invalid_utf8",
				"invalid UTF-8 byte sequence in XML name",
			)
			return Parsed_Name{start = start, end = start, ok = false}
		}
		if !is_xml_name_start_char(cp, true) {
			return Parsed_Name{start = start, end = start, ok = false}
		}
		pos = start + width
	}

	// Continue scanning if a non-ASCII UTF-8 NameChar follows.
	for pos < p.end {
		b := raw[pos]
		if b < 0x80 {
			if !is_ascii_name_char(b) {
				break
			}
			if b == ':' {
				if first_colon < 0 {
					first_colon = pos
				}
				colon_count += 1
			}
			pos += 1
		} else {
			cp, width, utf8_ok := decode_utf8_strict(p.src, pos, p.end)
			if !utf8_ok {
				parser_emit_error(
					p,
					DIAG_M_XML_INVALID_UTF8,
					parser_span(p, pos, pos + max(width, 1)),
					"xml.invalid_utf8",
					"invalid UTF-8 byte sequence in XML name",
				)
				break
			}
			if !is_xml_name_char(cp, true) {
				break
			}
			pos += width
		}
	}

	p.pos = pos
	qname := p.src[start:pos]
	res := Parsed_Name{
		qualified = qname,
		local     = qname,
		start     = start,
		end       = pos,
		ok        = true,
	}

	if p.opts.resolve_namespaces {
		if !allow_colon {
			if colon_count > 0 {
				parser_emit_error(
					p,
					DIAG_M_XML_INVALID_QNAME,
					parser_span(p, start, pos),
					"xml.invalid_qname",
					"colon is not allowed in NCName",
					found = qname,
				)
			}
		} else if colon_count > 0 {
			valid_qname := colon_count == 1 && first_colon > start && first_colon + 1 < pos
			if valid_qname {
				// First char of local part must be NCNameStartChar (e.g. reject `a:1` or `a:-b`).
				lb := raw[first_colon + 1]
				if lb < 0x80 {
					valid_qname = is_ascii_name_start(lb) && lb != ':'
				} else {
					lcp, _, lok := decode_utf8_strict(p.src, first_colon + 1, pos)
					valid_qname = lok && is_xml_name_start_char(lcp, false)
				}
			}
			if !valid_qname {
				parser_emit_error(
					p,
					DIAG_M_XML_INVALID_QNAME,
					parser_span(p, start, pos),
					"xml.invalid_qname",
					"invalid XML QName (expected prefix:local with valid NCName parts)",
					found = qname,
				)
			} else {
				res.prefix = p.src[start:first_colon]
				res.local = p.src[first_colon + 1:pos]
				res.has_prefix = true
			}
		}
	}

	return res
}

// =============================================================================
// Entity & Character Reference Decoding
// =============================================================================

@(private = "file", cold)
ensure_dtd_entity_index :: #force_no_inline proc(p: ^Parser) #no_bounds_check {
	p.dtd_entity_index_built = true
	if p.oom_hit || p.a == nil || len(p.dtd_entities) < DTD_ENTITY_INDEX_THRESHOLD {
		return
	}
	cap_needed := next_pow2(len(p.dtd_entities) * 2)
	tbl, err := arena.alloc_slice(p.a, u32, cap_needed)
	if err != nil {
		parser_emit_oom(p)
		return
	}
	mask := u32(cap_needed - 1)
	for i in 0 ..< len(p.dtd_entities) {
		e := &p.dtd_entities[i]
		if e.is_param {
			continue
		}
		slot := u32(hash_string_seeded(e.name, p.hash_seed)) & mask
		for {
			entry := tbl[slot]
			if entry == 0 {
				tbl[slot] = u32(i + 1)
				break
			}
			// XML 1.0 §4.2: first entity declaration wins.
			if p.dtd_entities[entry - 1].name == e.name {
				break
			}
			slot = (slot + 1) & mask
		}
	}
	p.dtd_entity_index = tbl
}

@(private = "file", require_results)
find_dtd_entity :: proc(p: ^Parser, name: string) -> (^Entity_Decl, bool) #no_bounds_check {
	n := len(p.dtd_entities)
	if n == 0 {
		return nil, false
	}
	if n >= DTD_ENTITY_INDEX_THRESHOLD {
		if !p.dtd_entity_index_built {
			ensure_dtd_entity_index(p)
		}
		if len(p.dtd_entity_index) > 0 {
			mask := u32(len(p.dtd_entity_index) - 1)
			slot := u32(hash_string_seeded(name, p.hash_seed)) & mask
			for {
				entry := p.dtd_entity_index[slot]
				if entry == 0 {
					return nil, false
				}
				e := &p.dtd_entities[entry - 1]
				if e.name == name {
					return e, true
				}
				slot = (slot + 1) & mask
			}
		}
		if p.oom_hit {
			return nil, false
		}
	}
	for i in 0 ..< n {
		e := &p.dtd_entities[i]
		if !e.is_param && e.name == name {
			return e, true
		}
	}
	return nil, false
}

// Expand a DTD internal entity value with cycle detection and billion-laughs byte/count caps.
@(private = "file")
expand_dtd_entity_value :: proc(
	p: ^Parser,
	sb: ^Scratch_Buf,
	ent: ^Entity_Decl,
	ref_span: sp.Span,
	in_attr: bool,
	active_stack: ^[MAX_ENTITY_RECURSION]string,
	depth: int,
) -> bool #no_bounds_check {
	if depth >= MAX_ENTITY_RECURSION {
		parser_emit_error(
			p,
			DIAG_M_XML_ENTITY_CYCLE,
			ref_span,
			"xml.entity_cycle",
			"maximum DTD entity recursion depth exceeded",
			found = ent.name,
		)
		return false
	}
	for i in 0 ..< depth {
		if active_stack[i] == ent.name {
			parser_emit_error(
				p,
				DIAG_M_XML_ENTITY_CYCLE,
				ref_span,
				"xml.entity_cycle",
				"cyclic DTD entity reference detected",
				found = ent.name,
			)
			return false
		}
	}

	p.entity_expansions += 1
	if p.entity_expansions > p.max_entity_expansions {
		parser_emit_error(
			p,
			DIAG_M_XML_ENTITY_EXPANSION_LIMIT,
			ref_span,
			"xml.entity_expansion_limit",
			"maximum entity expansion count exceeded",
		)
		p.stop_parsing = true
		return false
	}

	active_stack[depth] = ent.name
	val := ent.value
	vlen := len(val)
	i := 0
	for i < vlen {
		b := val[i]
		if b == '&' {
			semi := -1
			for j := i + 1; j < vlen && j < i + 128; j += 1 {
				if val[j] == ';' {
					semi = j
					break
				}
			}
			if semi < 0 {
				parser_emit_error(
					p,
					DIAG_M_XML_INVALID_ENTITY_REF,
					ref_span,
					"xml.invalid_entity_ref",
					"unterminated entity reference in DTD entity expansion",
				)
				return false
			}
			inner := val[i + 1:semi]
			i = semi + 1
			if len(inner) > 0 && inner[0] == '#' {
				cp, ok := parse_char_ref_body(inner[1:])
				if !ok || !is_xml_char(cp) {
					parser_emit_error(
						p,
						DIAG_M_XML_INVALID_CHAR_REF,
						ref_span,
						"xml.invalid_char_ref",
						"invalid character reference inside DTD entity",
					)
					return false
				}
				utf8_buf: [4]u8
				n := encode_utf8(cp, &utf8_buf)
				p.entity_expanded_bytes += u64(n)
				if p.entity_expanded_bytes > MAX_ENTITY_EXPANSION_BYTES {
					parser_emit_error(
						p,
						DIAG_M_XML_ENTITY_EXPANSION_LIMIT,
						ref_span,
						"xml.entity_expansion_limit",
						"maximum entity expansion byte limit exceeded",
					)
					p.stop_parsing = true
					return false
				}
				if !scratch_append_slice(p, sb, string(utf8_buf[:n])) {
					return false
				}
			} else if builtin, is_builtin := lookup_builtin_entity(inner); is_builtin {
				p.entity_expanded_bytes += 1
				if p.entity_expanded_bytes > MAX_ENTITY_EXPANSION_BYTES {
					parser_emit_error(
						p,
						DIAG_M_XML_ENTITY_EXPANSION_LIMIT,
						ref_span,
						"xml.entity_expansion_limit",
						"maximum entity expansion byte limit exceeded",
					)
					p.stop_parsing = true
					return false
				}
				if !scratch_append_byte(p, sb, builtin) {
					return false
				}
			} else if nested, found := find_dtd_entity(p, inner); found {
				if nested.is_external {
					parser_emit_error(
						p,
						DIAG_M_XML_DTD_ENTITY_DISALLOWED,
						ref_span,
						"xml.dtd_entity_disallowed",
						"external DTD entities are disallowed (XXE protection)",
						found = inner,
					)
					return false
				}
				if !expand_dtd_entity_value(p, sb, nested, ref_span, in_attr, active_stack, depth + 1) {
					return false
				}
			} else {
				parser_emit_error(
					p,
					DIAG_M_XML_UNKNOWN_ENTITY,
					ref_span,
					"xml.unknown_entity",
					"unknown entity reference in DTD entity expansion",
					found = inner,
				)
				return false
			}
			continue
		}
		if in_attr && b == '<' {
			parser_emit_error(
				p,
				DIAG_M_XML_LT_IN_ATTR,
				ref_span,
				"xml.lt_in_attr",
				"expanded entity in attribute value cannot contain '<'",
			)
			return false
		}
		out_b := b
		if in_attr && (b == '\r' || b == '\n' || b == '\t') {
			if b == '\r' && i + 1 < vlen && val[i + 1] == '\n' {
				i += 1
			}
			out_b = ' '
		} else if !in_attr && b == '\r' {
			if i + 1 < vlen && val[i + 1] == '\n' {
				i += 1
			}
			out_b = '\n'
		}
		p.entity_expanded_bytes += 1
		if p.entity_expanded_bytes > MAX_ENTITY_EXPANSION_BYTES {
			parser_emit_error(
				p,
				DIAG_M_XML_ENTITY_EXPANSION_LIMIT,
				ref_span,
				"xml.entity_expansion_limit",
				"maximum entity expansion byte limit exceeded",
			)
			p.stop_parsing = true
			return false
		}
		if !scratch_append_byte(p, sb, out_b) {
			return false
		}
		i += 1
	}
	return true
}

@(private = "file", require_results)
lookup_builtin_entity :: #force_inline proc "contextless" (name: string) -> (u8, bool) #no_bounds_check {
	switch len(name) {
	case 2:
		if name[0] == 'l' && name[1] == 't' {
			return '<', true
		}
		if name[0] == 'g' && name[1] == 't' {
			return '>', true
		}
	case 3:
		if name == "amp" {
			return '&', true
		}
	case 4:
		if name == "quot" {
			return '"', true
		}
		if name == "apos" {
			return '\'', true
		}
	}
	return 0, false
}

@(private = "file", require_results)
parse_char_ref_body :: proc "contextless" (body: string) -> (rune, bool) #no_bounds_check {
	if len(body) == 0 {
		return 0, false
	}
	val: u32 = 0
	if body[0] == 'x' {
		if len(body) == 1 {
			return 0, false
		}
		for i in 1 ..< len(body) {
			c := body[i]
			digit: u32
			if c >= '0' && c <= '9' {
				digit = u32(c - '0')
			} else if c >= 'a' && c <= 'f' {
				digit = u32(c - 'a' + 10)
			} else if c >= 'A' && c <= 'F' {
				digit = u32(c - 'A' + 10)
			} else {
				return 0, false
			}
			if val <= 0x10FFFF {
				val = (val << 4) | digit
			}
		}
	} else {
		for i in 0 ..< len(body) {
			c := body[i]
			if c < '0' || c > '9' {
				return 0, false
			}
			if val <= 0x10FFFF {
				val = val * 10 + u32(c - '0')
			}
		}
	}
	if val > 0x10FFFF {
		return 0, false
	}
	return rune(val), true
}

// Parse an entity or character reference starting at `p.src[start] == '&'` and append decoded bytes to `sb`.
// Advances `p.pos` past the `;` (or to the recovery boundary on error).
@(private = "file")
parse_reference_into :: proc(p: ^Parser, sb: ^Scratch_Buf, start: int, in_attr: bool) -> bool #no_bounds_check {
	raw := raw_data(p.src)
	pos := start + 1
	if pos >= p.end {
		parser_emit_error(
			p,
			DIAG_M_XML_INVALID_ENTITY_REF,
			parser_point_span(p, start),
			"xml.invalid_entity_ref",
			"unexpected EOF inside entity reference",
		)
		p.pos = p.end
		return true
	}

	// Character reference: `&#...;` or `&#x...;`
	if raw[pos] == '#' {
		body_start := pos + 1
		scan := body_start
		for scan < p.end && scan < body_start + 32 {
			b := raw[scan]
			if b == ';' {
				break
			}
			if b == '<' || b == '&' || b == '"' || b == '\'' || is_xml_whitespace(b) {
				break
			}
			scan += 1
		}
		if scan >= p.end || raw[scan] != ';' {
			parser_emit_error(
				p,
				DIAG_M_XML_INVALID_CHAR_REF,
				parser_span(p, start, scan),
				"xml.invalid_char_ref",
				"unterminated character reference (expected ';')",
			)
			p.pos = scan
			return true
		}
		body := p.src[body_start:scan]
		p.pos = scan + 1
		cp, ok := parse_char_ref_body(body)
		if !ok || !is_xml_char(cp) {
			parser_emit_error(
				p,
				DIAG_M_XML_INVALID_CHAR_REF,
				parser_span(p, start, p.pos),
				"xml.invalid_char_ref",
				"invalid or disallowed XML 1.0 character reference",
				found = p.src[start:p.pos],
			)
			return true
		}
		utf8_buf: [4]u8
		n := encode_utf8(cp, &utf8_buf)
		return scratch_append_slice(p, sb, string(utf8_buf[:n]))
	}

	// Named entity reference: `&Name;`
	// Fast path for the 5 built-in ASCII entities (`&amp;`, `&lt;`, `&gt;`, `&quot;`, `&apos;`).
	if pos + 2 < p.end {
		c0 := raw[pos]
		if c0 == 'l' && raw[pos + 1] == 't' && raw[pos + 2] == ';' {
			p.pos = pos + 3
			return scratch_append_byte(p, sb, '<')
		}
		if c0 == 'g' && raw[pos + 1] == 't' && raw[pos + 2] == ';' {
			p.pos = pos + 3
			return scratch_append_byte(p, sb, '>')
		}
		if pos + 3 < p.end && c0 == 'a' && raw[pos + 1] == 'm' && raw[pos + 2] == 'p' && raw[pos + 3] == ';' {
			p.pos = pos + 4
			return scratch_append_byte(p, sb, '&')
		}
		if pos + 4 < p.end {
			if c0 == 'q' && raw[pos + 1] == 'u' && raw[pos + 2] == 'o' && raw[pos + 3] == 't' && raw[pos + 4] == ';' {
				p.pos = pos + 5
				return scratch_append_byte(p, sb, '"')
			}
			if c0 == 'a' && raw[pos + 1] == 'p' && raw[pos + 2] == 'o' && raw[pos + 3] == 's' && raw[pos + 4] == ';' {
				p.pos = pos + 5
				return scratch_append_byte(p, sb, '\'')
			}
		}
	}

	// General entity name scan.
	p.pos = pos
	name_info := parse_name(p, allow_colon = false)
	if !name_info.ok || p.pos >= p.end || raw[p.pos] != ';' {
		end_pos := p.pos
		if end_pos == pos {
			end_pos = min(pos + 1, p.end)
			p.pos = end_pos
		}
		parser_emit_error(
			p,
			DIAG_M_XML_INVALID_ENTITY_REF,
			parser_span(p, start, end_pos),
			"xml.invalid_entity_ref",
			"malformed entity reference (expected '&Name;')",
		)
		return true
	}
	p.pos += 1 // consume ';'
	ref_span := parser_span(p, start, p.pos)
	ent_name := name_info.qualified

	if builtin, is_b := lookup_builtin_entity(ent_name); is_b {
		return scratch_append_byte(p, sb, builtin)
	}

	if ent, found := find_dtd_entity(p, ent_name); found {
		if !p.opts.allow_dtd_entities || ent.is_external {
			parser_emit_error(
				p,
				DIAG_M_XML_DTD_ENTITY_DISALLOWED,
				ref_span,
				"xml.dtd_entity_disallowed",
				"DTD entity expansion is disabled (XXE / billion-laughs protection)",
				found = ent_name,
			)
			return true
		}
		active_stack: [MAX_ENTITY_RECURSION]string
		return expand_dtd_entity_value(p, sb, ent, ref_span, in_attr, &active_stack, 0)
	}

	parser_emit_error(
		p,
		DIAG_M_XML_UNKNOWN_ENTITY,
		ref_span,
		"xml.unknown_entity",
		"unknown XML entity reference",
		found = ent_name,
	)
	return true
}

// =============================================================================
// Namespace Stack & Validation (XML Namespaces 1.0)
// =============================================================================

@(private = "file", cold, require_results)
ns_index_rebuild :: #force_no_inline proc(p: ^Parser, cap_needed: int) -> bool #no_bounds_check {
	if p.oom_hit || p.a == nil {
		parser_emit_oom(p)
		return false
	}
	tbl, err := arena.alloc_slice(p.a, u32, cap_needed)
	if err != nil {
		parser_emit_oom(p)
		return false
	}
	mask := u32(cap_needed - 1)
	unique_count := 0
	for i in 0 ..< p.ns_stack.len {
		b := &p.ns_stack.data[i]
		slot := u32(hash_string_seeded(b.prefix, p.hash_seed)) & mask
		for {
			entry := tbl[slot]
			if entry == 0 {
				b.prev_same = -1
				tbl[slot] = u32(i + 1)
				unique_count += 1
				break
			}
			prev_idx := int(entry - 1)
			if p.ns_stack.data[prev_idx].prefix == b.prefix {
				b.prev_same = i32(prev_idx)
				tbl[slot] = u32(i + 1)
				break
			}
			slot = (slot + 1) & mask
		}
	}
	p.ns_index = tbl
	p.ns_index_count = unique_count
	return true
}

@(private = "file", cold, require_results)
ns_index_insert :: #force_no_inline proc(p: ^Parser, idx: int) -> bool #no_bounds_check {
	b := &p.ns_stack.data[idx]
	mask := u32(len(p.ns_index) - 1)
	slot := u32(hash_string_seeded(b.prefix, p.hash_seed)) & mask
	for {
		entry := p.ns_index[slot]
		if entry == 0 {
			if (p.ns_index_count + 1) * 2 > len(p.ns_index) {
				return ns_index_rebuild(p, len(p.ns_index) * 2)
			}
			b.prev_same = -1
			p.ns_index[slot] = u32(idx + 1)
			p.ns_index_count += 1
			return true
		}
		prev_idx := int(entry - 1)
		if p.ns_stack.data[prev_idx].prefix == b.prefix {
			b.prev_same = i32(prev_idx)
			p.ns_index[slot] = u32(idx + 1)
			return true
		}
		slot = (slot + 1) & mask
	}
}

@(private = "file", require_results)
ns_stack_push :: proc(p: ^Parser, prefix, uri: string) -> bool #no_bounds_check {
	if !scratch_push(p, &p.ns_stack, Ns_Binding{prefix = prefix, uri = uri, prev_same = -1}) {
		return false
	}
	if len(p.ns_index) > 0 {
		if !ns_index_insert(p, p.ns_stack.len - 1) {
			p.ns_stack.len -= 1
			return false
		}
	} else if p.ns_stack.len >= NS_INDEX_THRESHOLD {
		if !ns_index_rebuild(p, next_pow2(p.ns_stack.len * 2)) {
			p.ns_stack.len -= 1
			return false
		}
	}
	return true
}

@(private = "file", cold)
_ns_stack_pop_indexed :: #force_no_inline proc "contextless" (p: ^Parser, target_len: int) #no_bounds_check {
	tbl := p.ns_index
	mask := u32(len(tbl) - 1)
	for i := p.ns_stack.len - 1; i >= target_len; i -= 1 {
		b := p.ns_stack.data[i]
		slot := u32(hash_string_seeded(b.prefix, p.hash_seed)) & mask
		for {
			entry := tbl[slot]
			if entry == 0 {
				break
			}
			if p.ns_stack.data[entry - 1].prefix == b.prefix {
				if b.prev_same >= 0 {
					tbl[slot] = u32(b.prev_same + 1)
				} else {
					// Backward-shift deletion preserves open-addressing probe chains with zero tombstones.
					del := slot
					tbl[del] = 0
					cur := del
					for {
						cur = (cur + 1) & mask
						next_entry := tbl[cur]
						if next_entry == 0 {
							break
						}
						home := u32(hash_string_seeded(p.ns_stack.data[next_entry - 1].prefix, p.hash_seed)) & mask
						if ((del - home) & mask) < ((cur - home) & mask) {
							tbl[del] = next_entry
							tbl[cur] = 0
							del = cur
						}
					}
					p.ns_index_count -= 1
				}
				break
			}
			slot = (slot + 1) & mask
		}
	}
	p.ns_stack.len = target_len
}

@(private = "file")
ns_stack_pop :: #force_inline proc "contextless" (p: ^Parser, target_len: int) {
	if p.ns_stack.len <= target_len {
		return
	}
	if len(p.ns_index) == 0 {
		p.ns_stack.len = target_len
		return
	}
	_ns_stack_pop_indexed(p, target_len)
}

@(private = "file", require_results)
resolve_prefix :: proc "contextless" (p: ^Parser, prefix: string) -> (string, bool) #no_bounds_check {
	if prefix == XML_NS_PREFIX {
		return XML_NS_URI, true
	}
	if len(p.ns_index) > 0 {
		mask := u32(len(p.ns_index) - 1)
		slot := u32(hash_string_seeded(prefix, p.hash_seed)) & mask
		for {
			entry := p.ns_index[slot]
			if entry == 0 {
				return "", false
			}
			b := p.ns_stack.data[entry - 1]
			if b.prefix == prefix {
				return b.uri, true
			}
			slot = (slot + 1) & mask
		}
	}
	for i := p.ns_stack.len - 1; i >= 0; i -= 1 {
		if p.ns_stack.data[i].prefix == prefix {
			return p.ns_stack.data[i].uri, true
		}
	}
	return "", false
}

@(private = "file")
validate_namespace_decl :: proc(p: ^Parser, prefix, uri: string, decl_span: sp.Span) -> bool {
	if prefix == XMLNS_NS_PREFIX {
		parser_emit_error(
			p,
			DIAG_M_XML_INVALID_NS_DECL,
			decl_span,
			"xml.invalid_ns_decl",
			"prefix 'xmlns' cannot be declared",
		)
		return false
	}
	if uri == XMLNS_NS_URI {
		parser_emit_error(
			p,
			DIAG_M_XML_INVALID_NS_DECL,
			decl_span,
			"xml.invalid_ns_decl",
			"the 'http://www.w3.org/2000/xmlns/' URI must not be declared",
		)
		return false
	}
	if prefix == XML_NS_PREFIX {
		if uri != XML_NS_URI {
			parser_emit_error(
				p,
				DIAG_M_XML_INVALID_NS_DECL,
				decl_span,
				"xml.invalid_ns_decl",
				"prefix 'xml' may only be bound to 'http://www.w3.org/XML/1998/namespace'",
				expected = XML_NS_URI,
				found    = uri,
			)
			return false
		}
		return true
	}
	if uri == XML_NS_URI {
		parser_emit_error(
			p,
			DIAG_M_XML_INVALID_NS_DECL,
			decl_span,
			"xml.invalid_ns_decl",
			"the 'http://www.w3.org/XML/1998/namespace' URI may only be bound to prefix 'xml'",
		)
		return false
	}
	if len(prefix) > 0 && len(uri) == 0 {
		parser_emit_error(
			p,
			DIAG_M_XML_INVALID_NS_DECL,
			decl_span,
			"xml.invalid_ns_decl",
			"XML Namespaces 1.0 forbids unbinding a prefixed namespace with an empty URI",
			found = prefix,
		)
		return false
	}
	return true
}

// =============================================================================
// Attribute Value Parsing (Zero-Copy Fast Path + §3.3.3 Normalization)
// =============================================================================

@(private = "file", require_results)
parse_attr_value :: proc(p: ^Parser, quote: u8) -> (value: string, raw_value: string, val_span: sp.Span, has_entities: bool, ok: bool) #no_bounds_check {
	raw := raw_data(p.src)
	val_start := p.pos
	cur := val_start

	// Fast NEON scan to first interesting byte.
	stop := simd_find_attr_stop(p.src, cur, p.end, quote)
	if stop < p.end && raw[stop] == quote {
		// 99% zero-copy ASCII fast path: no entities, no whitespace normalization, no invalid chars.
		s := p.src[val_start:stop]
		p.pos = stop + 1
		return s, s, parser_span(p, val_start, stop), false, true
	}

	sb := &p.scratch
	needs_copy := false
	seg_start := val_start
	cur = stop

	for {
		if cur >= p.end {
			p.pos = p.end
			parser_emit_error(
				p,
				DIAG_M_XML_UNTERMINATED_ATTR,
				parser_span(p, val_start, p.end),
				"xml.unterminated_attr",
				"unterminated attribute value",
			)
			return "", p.src[val_start:p.end], parser_span(p, val_start, p.end), has_entities, false
		}

		b := raw[cur]
		if b == quote {
			raw_val := p.src[val_start:cur]
			vspan := parser_span(p, val_start, cur)
			p.pos = cur + 1
			if !needs_copy {
				return raw_val, raw_val, vspan, has_entities, true
			}
			if !scratch_append_slice(p, sb, p.src[seg_start:cur]) {
				return "", raw_val, vspan, has_entities, false
			}
			out_s, cok := scratch_commit_string(p, sb)
			return out_s, raw_val, vspan, has_entities, cok
		}

		if b >= 0x80 {
			cp, width, utf8_ok := decode_utf8_strict(p.src, cur, p.end)
			if !utf8_ok {
				parser_emit_error(
					p,
					DIAG_M_XML_INVALID_UTF8,
					parser_span(p, cur, cur + max(width, 1)),
					"xml.invalid_utf8",
					"invalid UTF-8 byte sequence in attribute value",
				)
				cur += max(width, 1)
			} else {
				if !is_xml_char(cp) {
					parser_emit_error(
						p,
						DIAG_M_XML_INVALID_CHAR,
						parser_span(p, cur, cur + width),
						"xml.invalid_char",
						"disallowed XML 1.0 character in attribute value",
					)
				}
				cur += width
			}
			cur = simd_find_attr_stop(p.src, cur, p.end, quote)
			continue
		}

		if b == '<' {
			parser_emit_error(
				p,
				DIAG_M_XML_LT_IN_ATTR,
				parser_point_span(p, cur),
				"xml.lt_in_attr",
				"literal '<' is not allowed inside an XML attribute value",
			)
			cur += 1
			cur = simd_find_attr_stop(p.src, cur, p.end, quote)
			continue
		}

		if b == '&' {
			if !needs_copy {
				scratch_reset(p, sb)
				needs_copy = true
			}
			if !scratch_append_slice(p, sb, p.src[seg_start:cur]) {
				return "", "", sp.SPAN_NONE, has_entities, false
			}
			has_entities = true
			if !parse_reference_into(p, sb, cur, in_attr = true) {
				return "", "", sp.SPAN_NONE, has_entities, false
			}
			if p.stop_parsing {
				return "", "", sp.SPAN_NONE, has_entities, false
			}
			cur = p.pos
			seg_start = cur
			cur = simd_find_attr_stop(p.src, cur, p.end, quote)
			continue
		}

		// Byte < 0x20: either §3.3.3 whitespace normalization (`\r`, `\n`, `\t` -> `' '`) or illegal control char.
		if b == '\r' || b == '\n' || b == '\t' {
			if !needs_copy {
				scratch_reset(p, sb)
				needs_copy = true
			}
			if !scratch_append_slice(p, sb, p.src[seg_start:cur]) {
				return "", "", sp.SPAN_NONE, has_entities, false
			}
			if !scratch_append_byte(p, sb, ' ') {
				return "", "", sp.SPAN_NONE, has_entities, false
			}
			if b == '\r' && cur + 1 < p.end && raw[cur + 1] == '\n' {
				cur += 2
			} else {
				cur += 1
			}
			seg_start = cur
			cur = simd_find_attr_stop(p.src, cur, p.end, quote)
			continue
		}

		// Illegal control character (< 0x20 other than \t, \n, \r).
		parser_emit_error(
			p,
			DIAG_M_XML_INVALID_CHAR,
			parser_point_span(p, cur),
			"xml.invalid_char",
			"illegal XML 1.0 control character in attribute value",
		)
		cur += 1
		cur = simd_find_attr_stop(p.src, cur, p.end, quote)
	}
}

// =============================================================================
// XML Declaration (`<?xml ...?>`)
// =============================================================================

@(private = "file", require_results)
parse_decl_pseudo_attr :: proc(p: ^Parser, expected_name: string) -> (val: string, ok: bool) #no_bounds_check {
	raw := raw_data(p.src)
	nlen := len(expected_name)
	if p.pos + nlen > p.end || p.src[p.pos:p.pos + nlen] != expected_name {
		return "", false
	}
	p.pos += nlen
	p.pos = simd_skip_xml_ws(p.src, p.pos, p.end)
	if p.pos >= p.end || raw[p.pos] != '=' {
		return "", false
	}
	p.pos += 1
	p.pos = simd_skip_xml_ws(p.src, p.pos, p.end)
	if p.pos >= p.end || (raw[p.pos] != '"' && raw[p.pos] != '\'') {
		return "", false
	}
	quote := raw[p.pos]
	p.pos += 1
	vstart := p.pos
	for p.pos < p.end && raw[p.pos] != quote {
		p.pos += 1
	}
	if p.pos >= p.end {
		return "", false
	}
	val = p.src[vstart:p.pos]
	p.pos += 1
	return val, true
}

@(private = "file", require_results)
is_valid_xml_version :: proc "contextless" (v: string) -> bool #no_bounds_check {
	if len(v) < 3 || v[0] != '1' || v[1] != '.' {
		return false
	}
	for i in 2 ..< len(v) {
		if v[i] < '0' || v[i] > '9' {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
is_valid_xml_encoding :: proc "contextless" (enc: string) -> bool #no_bounds_check {
	if len(enc) == 0 {
		return false
	}
	b0 := enc[0]
	if !((b0 >= 'A' && b0 <= 'Z') || (b0 >= 'a' && b0 <= 'z')) {
		return false
	}
	for i in 1 ..< len(enc) {
		b := enc[i]
		if !((b >= 'A' && b <= 'Z') || (b >= 'a' && b <= 'z') || (b >= '0' && b <= '9') || b == '.' || b == '_' || b == '-') {
			return false
		}
	}
	return true
}

@(private = "file")
parse_xml_decl :: proc(p: ^Parser, doc: ^Document) #no_bounds_check {
	raw := raw_data(p.src)
	decl_start := p.pos
	p.pos += 5 // skip "<?xml"

	version := ""
	encoding := ""
	standalone := Standalone_Kind.Unspecified
	decl_ok := true

	ws_before := p.pos
	p.pos = simd_skip_xml_ws(p.src, p.pos, p.end)
	if p.pos == ws_before {
		decl_ok = false
	} else {
		v, vok := parse_decl_pseudo_attr(p, "version")
		if !vok || !is_valid_xml_version(v) {
			decl_ok = false
		} else {
			version = v
		}
	}

	if decl_ok {
		ws_after_ver := p.pos
		p.pos = simd_skip_xml_ws(p.src, p.pos, p.end)
		if p.pos < p.end && raw[p.pos] != '?' {
			if p.pos == ws_after_ver {
				decl_ok = false
			} else if p.pos + 8 <= p.end && p.src[p.pos:p.pos + 8] == "encoding" {
				enc, eok := parse_decl_pseudo_attr(p, "encoding")
				if !eok || !is_valid_xml_encoding(enc) {
					decl_ok = false
				} else {
					encoding = enc
					ws_after_enc := p.pos
					p.pos = simd_skip_xml_ws(p.src, p.pos, p.end)
					if p.pos < p.end && raw[p.pos] != '?' {
						if p.pos == ws_after_enc {
							decl_ok = false
						}
					}
				}
			}
			if decl_ok && p.pos < p.end && raw[p.pos] != '?' {
				st, sok := parse_decl_pseudo_attr(p, "standalone")
				if !sok || (st != "yes" && st != "no") {
					decl_ok = false
				} else {
					standalone = .Yes if st == "yes" else .No
					p.pos = simd_skip_xml_ws(p.src, p.pos, p.end)
				}
			}
		}
	}

	if !decl_ok || p.pos + 1 >= p.end || raw[p.pos] != '?' || raw[p.pos + 1] != '>' {
		// Recover to `?>` if present.
		for p.pos + 1 < p.end {
			if raw[p.pos] == '?' && raw[p.pos + 1] == '>' {
				p.pos += 2
				break
			}
			p.pos += 1
		}
		if p.pos < p.end && (p.pos < 2 || raw[p.pos - 2] != '?' || raw[p.pos - 1] != '>') {
			p.pos = p.end
		}
		parser_emit_error(
			p,
			DIAG_M_XML_INVALID_XML_DECL,
			parser_span(p, decl_start, p.pos),
			"xml.invalid_xml_decl",
			"malformed XML declaration (expected <?xml version=\"1.0\" [encoding=\"...\"] [standalone=\"yes|no\"]?>)",
		)
	} else {
		p.pos += 2 // consume "?>"
	}

	node, err := arena.alloc_clone(p.a, Xml_Decl{
		header = Node_Header{
			span = parser_span(p, decl_start, p.pos),
			id   = parser_next_id(p),
			kind = .Xml_Decl,
		},
		version    = version,
		encoding   = encoding,
		standalone = standalone,
	})
	if err != nil {
		parser_emit_oom(p)
		return
	}
	doc.xml_decl = node
	_ = append_child(p, node)
}

// =============================================================================
// Comments (`<!-- ... -->`), CDATA (`<![CDATA[ ... ]]>`), PIs (`<?target data?>`)
// =============================================================================

@(private = "file")
parse_comment :: proc(p: ^Parser) #no_bounds_check {
	raw := raw_data(p.src)
	start := p.pos
	p.pos += 4 // consume "<!--"
	data_start := p.pos
	cur := data_start

	sb := &p.scratch
	needs_copy := false
	seg_start := data_start
	flags := Node_Flags{}

	for {
		cur = simd_find_comment_dash(p.src, cur, p.end)
		if cur >= p.end {
			p.pos = p.end
			parser_emit_error(
				p,
				DIAG_M_XML_UNCLOSED_COMMENT,
				parser_span(p, start, p.end),
				"xml.unclosed_comment",
				"unterminated XML comment (expected '-->')",
			)
			return
		}

		b := raw[cur]
		if b == '-' {
			if cur + 1 < p.end && raw[cur + 1] == '-' {
				if cur + 2 < p.end && raw[cur + 2] == '>' {
					data_end := cur
					p.pos = cur + 3
					data_str: string
					if !needs_copy {
						data_str = p.src[data_start:data_end]
					} else {
						if !scratch_append_slice(p, sb, p.src[seg_start:data_end]) {
							return
						}
						ok: bool
						data_str, ok = scratch_commit_string(p, sb)
						if !ok {
							return
						}
					}
					node, err := arena.alloc_clone(p.a, Comment{
						header = Node_Header{
							span  = parser_span(p, start, p.pos),
							id    = parser_next_id(p),
							kind  = .Comment,
							flags = flags,
						},
						data      = data_str,
						data_span = parser_span(p, data_start, data_end),
					})
					if err != nil {
						parser_emit_oom(p)
						return
					}
					_ = append_child(p, node)
					return
				}
				// XML 1.0 §2.5 strictly forbids `--` inside comment body (including `--->`).
				parser_emit_error(
					p,
					DIAG_M_XML_DOUBLE_DASH_IN_COMMENT,
					parser_span(p, cur, cur + 2),
					"xml.double_dash_in_comment",
					"'--' is not allowed inside an XML comment",
				)
				cur += 2
				continue
			}
			cur += 1
			continue
		}

		if b >= 0x80 {
			cp, width, utf8_ok := decode_utf8_strict(p.src, cur, p.end)
			if !utf8_ok {
				parser_emit_error(
					p,
					DIAG_M_XML_INVALID_UTF8,
					parser_span(p, cur, cur + max(width, 1)),
					"xml.invalid_utf8",
					"invalid UTF-8 byte sequence in comment",
				)
				cur += max(width, 1)
			} else {
				if !is_xml_char(cp) {
					parser_emit_error(
						p,
						DIAG_M_XML_INVALID_CHAR,
						parser_span(p, cur, cur + width),
						"xml.invalid_char",
						"disallowed XML 1.0 character in comment",
					)
				}
				cur += width
			}
			continue
		}

		if b == '\r' {
			if !needs_copy {
				scratch_reset(p, sb)
				needs_copy = true
				flags += {.Normalized_Eol}
			}
			if !scratch_append_slice(p, sb, p.src[seg_start:cur]) {
				return
			}
			if !scratch_append_byte(p, sb, '\n') {
				return
			}
			if cur + 1 < p.end && raw[cur + 1] == '\n' {
				cur += 2
			} else {
				cur += 1
			}
			seg_start = cur
			continue
		}

		parser_emit_error(
			p,
			DIAG_M_XML_INVALID_CHAR,
			parser_point_span(p, cur),
			"xml.invalid_char",
			"illegal XML 1.0 control character in comment",
		)
		cur += 1
	}
}

@(private = "file")
parse_cdata :: proc(p: ^Parser) #no_bounds_check {
	raw := raw_data(p.src)
	start := p.pos
	p.pos += 9 // consume "<![CDATA["
	data_start := p.pos

	if p.frames.len == 0 && !p.opts.allow_fragment {
		parser_emit_error(
			p,
			DIAG_M_XML_CONTENT_OUTSIDE_ROOT,
			parser_span(p, start, p.pos),
			"xml.content_outside_root",
			"CDATA section is not allowed outside the root element",
		)
	}

	cur := data_start
	sb := &p.scratch
	needs_copy := false
	seg_start := data_start
	flags := Node_Flags{}

	for {
		cur = simd_find_cdata_end(p.src, cur, p.end)
		if cur >= p.end {
			p.pos = p.end
			parser_emit_error(
				p,
				DIAG_M_XML_UNCLOSED_CDATA,
				parser_span(p, start, p.end),
				"xml.unclosed_cdata",
				"unterminated CDATA section (expected ']]>')",
			)
			return
		}

		b := raw[cur]
		if b == ']' {
			if cur + 2 < p.end && raw[cur + 1] == ']' && raw[cur + 2] == '>' {
				data_end := cur
				p.pos = cur + 3
				val_str: string
				if !needs_copy {
					val_str = p.src[data_start:data_end]
				} else {
					if !scratch_append_slice(p, sb, p.src[seg_start:data_end]) {
						return
					}
					ok: bool
					val_str, ok = scratch_commit_string(p, sb)
					if !ok {
						return
					}
				}
				node, err := arena.alloc_clone(p.a, Cdata{
					header = Node_Header{
						span  = parser_span(p, start, p.pos),
						id    = parser_next_id(p),
						kind  = .Cdata,
						flags = flags,
					},
					value     = val_str,
					data_span = parser_span(p, data_start, data_end),
				})
				if err != nil {
					parser_emit_oom(p)
					return
				}
				_ = append_child(p, node)
				return
			}
			cur += 1
			continue
		}

		if b >= 0x80 {
			cp, width, utf8_ok := decode_utf8_strict(p.src, cur, p.end)
			if !utf8_ok {
				parser_emit_error(
					p,
					DIAG_M_XML_INVALID_UTF8,
					parser_span(p, cur, cur + max(width, 1)),
					"xml.invalid_utf8",
					"invalid UTF-8 byte sequence in CDATA section",
				)
				cur += max(width, 1)
			} else {
				if !is_xml_char(cp) {
					parser_emit_error(
						p,
						DIAG_M_XML_INVALID_CHAR,
						parser_span(p, cur, cur + width),
						"xml.invalid_char",
						"disallowed XML 1.0 character in CDATA section",
					)
				}
				cur += width
			}
			continue
		}

		if b == '\r' {
			if !needs_copy {
				scratch_reset(p, sb)
				needs_copy = true
				flags += {.Normalized_Eol}
			}
			if !scratch_append_slice(p, sb, p.src[seg_start:cur]) {
				return
			}
			if !scratch_append_byte(p, sb, '\n') {
				return
			}
			if cur + 1 < p.end && raw[cur + 1] == '\n' {
				cur += 2
			} else {
				cur += 1
			}
			seg_start = cur
			continue
		}

		parser_emit_error(
			p,
			DIAG_M_XML_INVALID_CHAR,
			parser_point_span(p, cur),
			"xml.invalid_char",
			"illegal XML 1.0 control character in CDATA section",
		)
		cur += 1
	}
}

@(private = "file")
parse_pi :: proc(p: ^Parser) #no_bounds_check {
	raw := raw_data(p.src)
	start := p.pos
	p.pos += 2 // consume "<?"

	target_info := parse_name(p, allow_colon = false)
	if !target_info.ok {
		parser_emit_error(
			p,
			DIAG_M_XML_INVALID_NAME,
			parser_point_span(p, p.pos),
			"xml.invalid_pi_target",
			"expected valid processing instruction target name",
		)
	} else if ascii_eq_ignore_case(target_info.qualified, "xml") {
		if target_info.qualified == "xml" {
			parser_emit_error(
				p,
				DIAG_M_XML_MISPLACED_XML_DECL,
				parser_span(p, start, target_info.end),
				"xml.misplaced_xml_decl",
				"XML declaration is only permitted at the very beginning of the document",
			)
		} else {
			parser_emit_error(
				p,
				DIAG_M_XML_RESERVED_PI_TARGET,
				parser_span(p, target_info.start, target_info.end),
				"xml.reserved_pi_target",
				"processing instruction target 'xml' (case-insensitive) is reserved",
				found = target_info.qualified,
			)
		}
	}

	target_span := parser_span(p, target_info.start, target_info.end)
	data_start := p.pos
	has_data := false

	if p.pos + 1 < p.end && raw[p.pos] == '?' && raw[p.pos + 1] == '>' {
		p.pos += 2
		node, err := arena.alloc_clone(p.a, Processing_Instruction{
			header = Node_Header{
				span = parser_span(p, start, p.pos),
				id   = parser_next_id(p),
				kind = .Processing_Instruction,
			},
			target      = target_info.qualified,
			target_span = target_span,
			data_span   = sp.empty_at(p.base_offset + u32(data_start)),
		})
		if err != nil {
			parser_emit_oom(p)
			return
		}
		_ = append_child(p, node)
		return
	}

	// Non-empty PI requires XML whitespace after target.
	if p.pos < p.end {
		if !is_xml_whitespace(raw[p.pos]) {
			parser_emit_error(
				p,
				DIAG_M_XML_UNEXPECTED_CHAR,
				parser_point_span(p, p.pos),
				"xml.pi_whitespace",
				"expected whitespace or '?>' after processing instruction target",
			)
		} else {
			p.pos = simd_skip_xml_ws(p.src, p.pos, p.end)
		}
	}
	data_start = p.pos
	cur := data_start

	sb := &p.scratch
	needs_copy := false
	seg_start := data_start
	flags := Node_Flags{}

	for {
		cur = simd_find_pi_end(p.src, cur, p.end)
		if cur >= p.end {
			p.pos = p.end
			parser_emit_error(
				p,
				DIAG_M_XML_UNCLOSED_PI,
				parser_span(p, start, p.end),
				"xml.unclosed_pi",
				"unterminated processing instruction (expected '?>')",
			)
			return
		}

		b := raw[cur]
		if b == '?' {
			if cur + 1 < p.end && raw[cur + 1] == '>' {
				data_end := cur
				p.pos = cur + 2
				data_str: string
				if !needs_copy {
					data_str = p.src[data_start:data_end]
				} else {
					if !scratch_append_slice(p, sb, p.src[seg_start:data_end]) {
						return
					}
					ok: bool
					data_str, ok = scratch_commit_string(p, sb)
					if !ok {
						return
					}
				}
				has_data = data_end > data_start
				_ = has_data
				node, err := arena.alloc_clone(p.a, Processing_Instruction{
					header = Node_Header{
						span  = parser_span(p, start, p.pos),
						id    = parser_next_id(p),
						kind  = .Processing_Instruction,
						flags = flags,
					},
					target      = target_info.qualified,
					data        = data_str,
					target_span = target_span,
					data_span   = parser_span(p, data_start, data_end),
				})
				if err != nil {
					parser_emit_oom(p)
					return
				}
				_ = append_child(p, node)
				return
			}
			cur += 1
			continue
		}

		if b >= 0x80 {
			cp, width, utf8_ok := decode_utf8_strict(p.src, cur, p.end)
			if !utf8_ok {
				parser_emit_error(
					p,
					DIAG_M_XML_INVALID_UTF8,
					parser_span(p, cur, cur + max(width, 1)),
					"xml.invalid_utf8",
					"invalid UTF-8 byte sequence in processing instruction",
				)
				cur += max(width, 1)
			} else {
				if !is_xml_char(cp) {
					parser_emit_error(
						p,
						DIAG_M_XML_INVALID_CHAR,
						parser_span(p, cur, cur + width),
						"xml.invalid_char",
						"disallowed XML 1.0 character in processing instruction",
					)
				}
				cur += width
			}
			continue
		}

		if b == '\r' {
			if !needs_copy {
				scratch_reset(p, sb)
				needs_copy = true
				flags += {.Normalized_Eol}
			}
			if !scratch_append_slice(p, sb, p.src[seg_start:cur]) {
				return
			}
			if !scratch_append_byte(p, sb, '\n') {
				return
			}
			if cur + 1 < p.end && raw[cur + 1] == '\n' {
				cur += 2
			} else {
				cur += 1
			}
			seg_start = cur
			continue
		}

		parser_emit_error(
			p,
			DIAG_M_XML_INVALID_CHAR,
			parser_point_span(p, cur),
			"xml.invalid_char",
			"illegal XML 1.0 control character in processing instruction",
		)
		cur += 1
	}
}

// =============================================================================
// DOCTYPE & Safe Internal Subset Entity Declaration Parsing
// =============================================================================

@(private = "file", require_results)
parse_quoted_literal :: proc(p: ^Parser) -> (val: string, ok: bool) #no_bounds_check {
	raw := raw_data(p.src)
	if p.pos >= p.end || (raw[p.pos] != '"' && raw[p.pos] != '\'') {
		return "", false
	}
	quote := raw[p.pos]
	p.pos += 1
	start := p.pos
	for p.pos < p.end && raw[p.pos] != quote {
		p.pos += 1
	}
	if p.pos >= p.end {
		return "", false
	}
	val = p.src[start:p.pos]
	p.pos += 1
	return val, true
}

@(private = "file")
skip_dtd_decl_tail :: proc(p: ^Parser) #no_bounds_check {
	raw := raw_data(p.src)
	for p.pos < p.end {
		b := raw[p.pos]
		if b == '>' {
			p.pos += 1
			return
		}
		if b == '"' || b == '\'' {
			q := b
			p.pos += 1
			for p.pos < p.end && raw[p.pos] != q {
				p.pos += 1
			}
			if p.pos < p.end {
				p.pos += 1
			}
			continue
		}
		p.pos += 1
	}
}

@(private = "file")
parse_doctype :: proc(p: ^Parser, doc: ^Document) #no_bounds_check {
	raw := raw_data(p.src)
	start := p.pos
	p.pos += 9 // consume "<!DOCTYPE"

	if p.seen_root || p.seen_doctype || p.frames.len > 0 {
		parser_emit_error(
			p,
			DIAG_M_XML_MISPLACED_DOCTYPE,
			parser_span(p, start, p.pos),
			"xml.misplaced_doctype",
			"DOCTYPE is only allowed once in the prolog before the root element",
		)
	}
	p.seen_doctype = true

	ws0 := p.pos
	p.pos = simd_skip_xml_ws(p.src, p.pos, p.end)
	if p.pos == ws0 {
		parser_emit_error(
			p,
			DIAG_M_XML_INVALID_DOCTYPE,
			parser_point_span(p, p.pos),
			"xml.invalid_doctype",
			"expected whitespace after <!DOCTYPE",
		)
	}

	name_info := parse_name(p, allow_colon = true)
	if !name_info.ok {
		parser_emit_error(
			p,
			DIAG_M_XML_INVALID_DOCTYPE,
			parser_point_span(p, p.pos),
			"xml.invalid_doctype",
			"expected root name in DOCTYPE declaration",
		)
	}

	public_id := ""
	system_id := ""

	p.pos = simd_skip_xml_ws(p.src, p.pos, p.end)
	if p.pos + 6 <= p.end && p.src[p.pos:p.pos + 6] == "SYSTEM" {
		p.pos += 6
		p.pos = simd_skip_xml_ws(p.src, p.pos, p.end)
		sid, sok := parse_quoted_literal(p)
		if !sok {
			parser_emit_error(
				p,
				DIAG_M_XML_INVALID_DOCTYPE,
				parser_point_span(p, p.pos),
				"xml.invalid_doctype",
				"expected quoted system literal in DOCTYPE",
			)
		} else {
			system_id = sid
		}
		p.pos = simd_skip_xml_ws(p.src, p.pos, p.end)
	} else if p.pos + 6 <= p.end && p.src[p.pos:p.pos + 6] == "PUBLIC" {
		p.pos += 6
		p.pos = simd_skip_xml_ws(p.src, p.pos, p.end)
		pid, pok := parse_quoted_literal(p)
		if !pok {
			parser_emit_error(
				p,
				DIAG_M_XML_INVALID_DOCTYPE,
				parser_point_span(p, p.pos),
				"xml.invalid_doctype",
				"expected quoted public literal in DOCTYPE",
			)
		} else {
			public_id = pid
		}
		p.pos = simd_skip_xml_ws(p.src, p.pos, p.end)
		sid, sok := parse_quoted_literal(p)
		if !sok {
			parser_emit_error(
				p,
				DIAG_M_XML_INVALID_DOCTYPE,
				parser_point_span(p, p.pos),
				"xml.invalid_doctype",
				"expected quoted system literal after PUBLIC id in DOCTYPE",
			)
		} else {
			system_id = sid
		}
		p.pos = simd_skip_xml_ws(p.src, p.pos, p.end)
	}

	entities_dyn, ent_err := make([dynamic]Entity_Decl, 0, 0, p.alloc)
	_ = ent_err

	// Optional internal subset `[ ... ]`.
	if p.pos < p.end && raw[p.pos] == '[' {
		p.pos += 1
		for p.pos < p.end && !p.stop_parsing {
			p.pos = simd_skip_xml_ws(p.src, p.pos, p.end)
			if p.pos >= p.end {
				break
			}
			b := raw[p.pos]
			if b == ']' {
				p.pos += 1
				break
			}
			if b == '%' {
				// Parameter entity ref `%name;`
				p.pos += 1
				for p.pos < p.end && raw[p.pos] != ';' && !is_xml_whitespace(raw[p.pos]) {
					p.pos += 1
				}
				if p.pos < p.end && raw[p.pos] == ';' {
					p.pos += 1
				}
				continue
			}
			if b == '<' {
				if p.pos + 4 <= p.end && p.src[p.pos:p.pos + 4] == "<!--" {
					// Skip comment inside DTD.
					cstart := p.pos
					p.pos += 4
					closed := false
					for p.pos + 2 < p.end {
						if raw[p.pos] == '-' && raw[p.pos + 1] == '-' {
							if raw[p.pos + 2] == '>' {
								p.pos += 3
								closed = true
								break
							}
							parser_emit_error(
								p,
								DIAG_M_XML_DOUBLE_DASH_IN_COMMENT,
								parser_span(p, p.pos, p.pos + 2),
								"xml.double_dash_in_comment",
								"'--' is not allowed inside a DTD comment",
							)
							p.pos += 2
							continue
						}
						p.pos += 1
					}
					if !closed {
						p.pos = p.end
						parser_emit_error(
							p,
							DIAG_M_XML_UNCLOSED_COMMENT,
							parser_span(p, cstart, p.end),
							"xml.unclosed_comment",
							"unterminated comment inside DOCTYPE internal subset",
						)
					}
					continue
				}
				if p.pos + 2 <= p.end && raw[p.pos + 1] == '?' {
					pstart := p.pos
					p.pos += 2
					closed := false
					for p.pos + 1 < p.end {
						if raw[p.pos] == '?' && raw[p.pos + 1] == '>' {
							p.pos += 2
							closed = true
							break
						}
						p.pos += 1
					}
					if !closed {
						p.pos = p.end
						parser_emit_error(
							p,
							DIAG_M_XML_UNCLOSED_PI,
							parser_span(p, pstart, p.end),
							"xml.unclosed_pi",
							"unterminated processing instruction inside DOCTYPE internal subset",
						)
					}
					continue
				}
				if p.pos + 8 <= p.end && p.src[p.pos:p.pos + 8] == "<!ENTITY" {
					estart := p.pos
					p.pos += 8
					p.pos = simd_skip_xml_ws(p.src, p.pos, p.end)
					is_param := false
					if p.pos < p.end && raw[p.pos] == '%' {
						is_param = true
						p.pos += 1
						p.pos = simd_skip_xml_ws(p.src, p.pos, p.end)
					}
					ename := parse_name(p, allow_colon = false)
					p.pos = simd_skip_xml_ws(p.src, p.pos, p.end)
					edecl := Entity_Decl{
						name     = ename.qualified,
						is_param = is_param,
					}
					if p.pos < p.end && (raw[p.pos] == '"' || raw[p.pos] == '\'') {
						eval, _ := parse_quoted_literal(p)
						edecl.value = eval
					} else if p.pos + 6 <= p.end && p.src[p.pos:p.pos + 6] == "SYSTEM" {
						edecl.is_external = true
						p.pos += 6
						p.pos = simd_skip_xml_ws(p.src, p.pos, p.end)
						edecl.system_id, _ = parse_quoted_literal(p)
					} else if p.pos + 6 <= p.end && p.src[p.pos:p.pos + 6] == "PUBLIC" {
						edecl.is_external = true
						p.pos += 6
						p.pos = simd_skip_xml_ws(p.src, p.pos, p.end)
						edecl.public_id, _ = parse_quoted_literal(p)
						p.pos = simd_skip_xml_ws(p.src, p.pos, p.end)
						edecl.system_id, _ = parse_quoted_literal(p)
					}
					skip_dtd_decl_tail(p)
					edecl.span = parser_span(p, estart, p.pos)
					if ename.ok {
						if _, aerr := append(&entities_dyn, edecl); aerr != .None {
							parser_emit_oom(p)
							return
						}
					}
					continue
				}
				// Other DTD declarations (`<!ELEMENT`, `<!ATTLIST`, `<!NOTATION`).
				skip_dtd_decl_tail(p)
				continue
			}
			// Unexpected token inside internal subset.
			parser_emit_error(
				p,
				DIAG_M_XML_INVALID_DOCTYPE,
				parser_point_span(p, p.pos),
				"xml.invalid_doctype",
				"unexpected character inside DOCTYPE internal subset",
			)
			p.pos += 1
		}
		p.pos = simd_skip_xml_ws(p.src, p.pos, p.end)
	}

	if p.pos >= p.end || raw[p.pos] != '>' {
		parser_emit_error(
			p,
			DIAG_M_XML_UNCLOSED_DOCTYPE,
			parser_span(p, start, p.pos),
			"xml.unclosed_doctype",
			"unterminated DOCTYPE declaration (expected '>')",
		)
	} else {
		p.pos += 1
	}

	entities_slice: []Entity_Decl
	if len(entities_dyn) > 0 {
		cloned, cerr := arena.alloc_slice_clone_fast(p.a, entities_dyn[:])
		if cerr != nil {
			parser_emit_oom(p)
			return
		}
		entities_slice = cloned
		if len(p.dtd_entities) == 0 {
			p.dtd_entities = cloned
		}
	}

	dt, err := arena.alloc_clone(p.a, Doctype{
		header = Node_Header{
			span = parser_span(p, start, p.pos),
			id   = parser_next_id(p),
			kind = .Doctype,
		},
		name      = name_info.qualified,
		public_id = public_id,
		system_id = system_id,
		entities  = entities_slice,
	})
	if err != nil {
		parser_emit_oom(p)
		return
	}
	if doc.doctype == nil {
		doc.doctype = dt
	}
	_ = append_child(p, dt)
}

// =============================================================================
// Start Tag & End Tag Parsing (Fast Path + O(1) Large Attr Dedup)
// =============================================================================

@(private = "file")
check_duplicate_attrs_hash :: proc(p: ^Parser, attrs: []Attribute, prefixed_count: int) #no_bounds_check {
	cap_needed := next_pow2(len(attrs) * 2)
	if len(p.dedup_table) < cap_needed {
		if err := resize(&p.dedup_table, cap_needed); err != .None {
			parser_emit_oom(p)
			return
		}
	}
	table := p.dedup_table[:cap_needed]
	mask := u32(cap_needed - 1)

	// Pass 1: Duplicate raw qualified names in O(N).
	mem.zero_slice(table)
	for i in 0 ..< len(attrs) {
		qname := attrs[i].qualified_name
		slot := u32(hash_string_seeded(qname, p.hash_seed)) & mask
		for {
			entry := table[slot]
			if entry == 0 {
				table[slot] = u32(i + 1)
				break
			}
			prev_idx := int(entry - 1)
			if attrs[prev_idx].qualified_name == qname {
				parser_emit_error(
					p,
					DIAG_M_XML_DUPLICATE_ATTR,
					attrs[i].name_span,
					"xml.duplicate_attr",
					"duplicate attribute name on element",
					found = qname,
				)
				break
			}
			slot = (slot + 1) & mask
		}
	}

	// Pass 2: Duplicate resolved `(namespace_uri, local_name)` among prefixed attributes in O(N).
	if p.opts.resolve_namespaces && prefixed_count >= 2 {
		mem.zero_slice(table)
		for i in 0 ..< len(attrs) {
			a := &attrs[i]
			if len(a.namespace_uri) == 0 {
				continue
			}
			slot := u32(hash_pair_seeded(a.namespace_uri, a.local_name, p.hash_seed)) & mask
			for {
				entry := table[slot]
				if entry == 0 {
					table[slot] = u32(i + 1)
					break
				}
				prev := &attrs[int(entry - 1)]
				if prev.local_name == a.local_name && prev.namespace_uri == a.namespace_uri {
					// Avoid double-reporting if raw qualified name was identical (already emitted in Pass 1).
					if prev.qualified_name != a.qualified_name {
						parser_emit_error(
							p,
							DIAG_M_XML_DUPLICATE_ATTR,
							a.name_span,
							"xml.duplicate_attr",
							"duplicate expanded attribute name (same namespace URI and local name)",
							found = a.qualified_name,
						)
					}
					break
				}
				slot = (slot + 1) & mask
			}
		}
	}
}

@(private = "file")
check_duplicate_ns_hash :: proc(p: ^Parser, ns_list: []Namespace_Decl) #no_bounds_check {
	cap_needed := next_pow2(len(ns_list) * 2)
	if len(p.dedup_table) < cap_needed {
		if err := resize(&p.dedup_table, cap_needed); err != .None {
			parser_emit_oom(p)
			return
		}
	}
	table := p.dedup_table[:cap_needed]
	mask := u32(cap_needed - 1)
	mem.zero_slice(table)
	for i in 0 ..< len(ns_list) {
		pref := ns_list[i].prefix
		slot := u32(hash_string_seeded(pref, p.hash_seed)) & mask
		for {
			entry := table[slot]
			if entry == 0 {
				table[slot] = u32(i + 1)
				break
			}
			if ns_list[int(entry - 1)].prefix == pref {
				parser_emit_error(
					p,
					DIAG_M_XML_DUPLICATE_ATTR,
					ns_list[i].span,
					"xml.duplicate_ns_decl",
					"duplicate namespace declaration on element",
					found = pref,
				)
				break
			}
			slot = (slot + 1) & mask
		}
	}
}

@(private = "file")
parse_start_tag :: proc(p: ^Parser, doc: ^Document) #no_bounds_check {
	raw := raw_data(p.src)
	tag_start := p.pos
	p.pos += 1 // consume '<'

	name_info := parse_name(p, allow_colon = true)
	if !name_info.ok {
		parser_emit_error(
			p,
			DIAG_M_XML_INVALID_NAME,
			parser_point_span(p, tag_start),
			"xml.invalid_name",
			"expected valid XML element name after '<'",
		)
		// Advance at least 1 byte to guarantee progress.
		if p.pos <= tag_start + 1 && p.pos < p.end {
			p.pos += 1
		}
		return
	}

	// Enforce single-root rule in strict mode.
	if p.frames.len == 0 {
		if p.seen_root && !p.opts.allow_fragment {
			parser_emit_error(
				p,
				DIAG_M_XML_MULTIPLE_ROOTS,
				parser_span(p, tag_start, name_info.end),
				"xml.multiple_roots",
				"XML document cannot have multiple root elements",
				found = name_info.qualified,
			)
		}
		p.seen_root = true
	}

	// Reusable inline staging on Parser for common <= 16 attrs & <= 8 namespace declarations (zero per-tag memset!).
	attr_count := 0
	ns_count := 0
	attr_spilled := false
	ns_spilled := false
	prefixed_attr_count := 0

	self_closing := false

	// Ultra-fast check for zero-attribute tag (`<tag>` or `<tag/>`).
	if p.pos < p.end {
		b := raw[p.pos]
		if b == '>' {
			p.pos += 1
		} else if b == '/' && p.pos + 1 < p.end && raw[p.pos + 1] == '>' {
			self_closing = true
			p.pos += 2
		} else {
			// Parse attributes.
			for p.pos < p.end && !p.stop_parsing {
				ws_start := p.pos
				p.pos = skip_ws_fast(p.src, p.pos, p.end)
				if p.pos >= p.end {
					parser_emit_error(
						p,
						DIAG_M_XML_UNCLOSED_TAG,
						parser_span(p, tag_start, p.end),
						"xml.unclosed_tag",
						"unterminated start tag (expected '>')",
					)
					break
				}
				cb := raw[p.pos]
				if cb == '>' {
					p.pos += 1
					break
				}
				if cb == '/' {
					if p.pos + 1 < p.end && raw[p.pos + 1] == '>' {
						self_closing = true
						p.pos += 2
						break
					}
					parser_emit_error(
						p,
						DIAG_M_XML_UNEXPECTED_CHAR,
						parser_point_span(p, p.pos),
						"xml.unexpected_char",
						"expected '>' after '/' in self-closing tag",
					)
					p.pos += 1
					continue
				}

				// XML 1.0 §3.1 requires whitespace before every attribute name.
				if p.pos == ws_start {
					parser_emit_error(
						p,
						DIAG_M_XML_INVALID_ATTR,
						parser_point_span(p, p.pos),
						"xml.missing_attr_ws",
						"expected whitespace between attributes",
					)
				}

				attr_start := p.pos
				aname := parse_name(p, allow_colon = true)
				if !aname.ok {
					parser_emit_error(
						p,
						DIAG_M_XML_INVALID_ATTR,
						parser_point_span(p, p.pos),
						"xml.invalid_attr_name",
						"expected valid attribute name",
					)
					// Skip bad byte to recover.
					if p.pos < p.end && raw[p.pos] != '>' && raw[p.pos] != '<' {
						p.pos += 1
					} else {
						break
					}
					continue
				}

				p.pos = skip_ws_fast(p.src, p.pos, p.end)
				if p.pos >= p.end || raw[p.pos] != '=' {
					parser_emit_error(
						p,
						DIAG_M_XML_INVALID_ATTR,
						parser_span(p, attr_start, p.pos),
						"xml.missing_attr_eq",
						"expected '=' after attribute name",
						found = aname.qualified,
					)
					continue
				}
				p.pos += 1 // consume '='
				p.pos = skip_ws_fast(p.src, p.pos, p.end)
				if p.pos >= p.end || (raw[p.pos] != '"' && raw[p.pos] != '\'') {
					parser_emit_error(
						p,
						DIAG_M_XML_INVALID_ATTR,
						parser_point_span(p, p.pos),
						"xml.missing_attr_quote",
						"expected '\"' or '\\'' to begin attribute value",
					)
					continue
				}
				quote_byte := raw[p.pos]
				quote_kind := Quote_Kind.Double if quote_byte == '"' else .Single
				p.pos += 1 // consume opening quote

				val, raw_val, val_span, has_ent, val_ok := parse_attr_value(p, quote_byte)
				if p.oom_hit || p.stop_parsing {
					return
				}
				_ = val_ok
				attr_span := parser_span(p, attr_start, p.pos)
				name_span := parser_span(p, aname.start, aname.end)

				// Intercept XML namespace declarations when namespace resolution is enabled.
				if p.opts.resolve_namespaces && (aname.qualified == XMLNS_NS_PREFIX || (aname.has_prefix && aname.prefix == XMLNS_NS_PREFIX)) {
					ns_prefix := aname.local if aname.has_prefix else ""
					_ = validate_namespace_decl(p, ns_prefix, val, attr_span)
					decl := Namespace_Decl{
						prefix = ns_prefix,
						uri    = val,
						span   = attr_span,
					}
					if !ns_spilled {
						if ns_count < STACK_NS_CAP {
							p.small_ns[ns_count] = decl
							ns_count += 1
						} else {
							non_zero_resize(&p.ns_stage, 0)
							if _, aerr := append(&p.ns_stage, ..p.small_ns[:ns_count]); aerr != .None {
								parser_emit_oom(p)
								return
							}
							if _, aerr := append(&p.ns_stage, decl); aerr != .None {
								parser_emit_oom(p)
								return
							}
							ns_spilled = true
							ns_count += 1
						}
					} else {
						if _, aerr := append(&p.ns_stage, decl); aerr != .None {
							parser_emit_oom(p)
							return
						}
						ns_count += 1
					}
					continue
				}

				if aname.has_prefix {
					prefixed_attr_count += 1
				}

				attr := Attribute{
					prefix         = aname.prefix,
					local_name     = aname.local,
					qualified_name = aname.qualified,
					value          = val,
					raw_value      = raw_val,
					span           = attr_span,
					name_span      = name_span,
					value_span     = val_span,
					quote          = quote_kind,
					has_entities   = has_ent,
				}
				if !attr_spilled {
					if attr_count < STACK_ATTR_CAP {
						p.small_attrs[attr_count] = attr
						attr_count += 1
					} else {
						non_zero_resize(&p.attr_stage, 0)
						if _, aerr := append(&p.attr_stage, ..p.small_attrs[:attr_count]); aerr != .None {
							parser_emit_oom(p)
							return
						}
						if _, aerr := append(&p.attr_stage, attr); aerr != .None {
							parser_emit_oom(p)
							return
						}
						attr_spilled = true
						attr_count += 1
					}
				} else {
					if _, aerr := append(&p.attr_stage, attr); aerr != .None {
						parser_emit_oom(p)
						return
					}
					attr_count += 1
				}
			}
		}
	} else {
		parser_emit_error(
			p,
			DIAG_M_XML_UNCLOSED_TAG,
			parser_span(p, tag_start, p.end),
			"xml.unclosed_tag",
			"unterminated start tag at EOF",
		)
	}

	if p.oom_hit || p.stop_parsing {
		return
	}

	open_end := p.pos
	open_span := parser_span(p, tag_start, open_end)

	// Push scoped namespace bindings BEFORE resolving this element's name and attributes.
	ns_base := p.ns_stack.len
	prev_default_ns := p.default_ns_uri
	changed_default := false
	ns_slice: []Namespace_Decl

	if ns_count > 0 {
		staged_ns := p.ns_stage[:ns_count] if ns_spilled else p.small_ns[:ns_count]
		// Check duplicate namespace declarations on this element.
		if ns_count < ATTR_DEDUP_HASH_THRESHOLD {
			for i in 1 ..< ns_count {
				for j in 0 ..< i {
					if staged_ns[j].prefix == staged_ns[i].prefix {
						parser_emit_error(
							p,
							DIAG_M_XML_DUPLICATE_ATTR,
							staged_ns[i].span,
							"xml.duplicate_ns_decl",
							"duplicate namespace declaration on element",
							found = staged_ns[i].prefix,
						)
						break
					}
				}
			}
		} else {
			check_duplicate_ns_hash(p, staged_ns)
		}

		for d in staged_ns {
			if len(d.prefix) == 0 {
				if !changed_default {
					changed_default = true
				}
				p.default_ns_uri = d.uri
			} else if d.prefix != XML_NS_PREFIX && d.prefix != XMLNS_NS_PREFIX {
				if !ns_stack_push(p, d.prefix, d.uri) {
					return
				}
			}
		}

		cloned_ns, nerr := arena.alloc_slice_clone_fast(p.a, staged_ns)
		if nerr != nil {
			parser_emit_oom(p)
			return
		}
		ns_slice = cloned_ns
	}

	// Resolve element namespace URI.
	elem_ns_uri := ""
	if p.opts.resolve_namespaces {
		if name_info.has_prefix {
			if name_info.prefix == XMLNS_NS_PREFIX {
				parser_emit_error(
					p,
					DIAG_M_XML_INVALID_NS_DECL,
					parser_span(p, name_info.start, name_info.end),
					"xml.invalid_element_prefix",
					"prefix 'xmlns' cannot be used on an element name",
					found = name_info.qualified,
				)
			} else if resolved, ok := resolve_prefix(p, name_info.prefix); ok {
				elem_ns_uri = resolved
			} else {
				parser_emit_error(
					p,
					DIAG_M_XML_UNBOUND_PREFIX,
					parser_span(p, name_info.start, name_info.end),
					"xml.unbound_prefix",
					"undeclared namespace prefix on element",
					found = name_info.prefix,
				)
			}
		} else {
			elem_ns_uri = p.default_ns_uri
		}
	}

	// Resolve attribute namespaces and detect raw & expanded duplicates.
	attrs_slice: []Attribute
	if attr_count > 0 {
		staged_attrs := p.attr_stage[:attr_count] if attr_spilled else p.small_attrs[:attr_count]

		if p.opts.resolve_namespaces && prefixed_attr_count > 0 {
			for i in 0 ..< attr_count {
				a := &staged_attrs[i]
				if len(a.prefix) > 0 {
					if resolved, ok := resolve_prefix(p, a.prefix); ok {
						a.namespace_uri = resolved
					} else {
						parser_emit_error(
							p,
							DIAG_M_XML_UNBOUND_PREFIX,
							a.name_span,
							"xml.unbound_prefix",
							"undeclared namespace prefix on attribute",
							found = a.prefix,
						)
					}
				}
			}
		}

		if attr_count < ATTR_DEDUP_HASH_THRESHOLD {
			for i in 1 ..< attr_count {
				ai := &staged_attrs[i]
				for j in 0 ..< i {
					aj := &staged_attrs[j]
					if aj.qualified_name == ai.qualified_name {
						parser_emit_error(
							p,
							DIAG_M_XML_DUPLICATE_ATTR,
							ai.name_span,
							"xml.duplicate_attr",
							"duplicate attribute name on element",
							found = ai.qualified_name,
						)
						break
					}
					if prefixed_attr_count >= 2 &&
					   len(ai.namespace_uri) > 0 &&
					   ai.local_name == aj.local_name &&
					   ai.namespace_uri == aj.namespace_uri {
						parser_emit_error(
							p,
							DIAG_M_XML_DUPLICATE_ATTR,
							ai.name_span,
							"xml.duplicate_attr",
							"duplicate expanded attribute name (same namespace URI and local name)",
							found = ai.qualified_name,
						)
						break
					}
				}
			}
		} else {
			check_duplicate_attrs_hash(p, staged_attrs, prefixed_attr_count)
			if p.oom_hit {
				return
			}
		}

		cloned_attrs, aerr := arena.alloc_slice_clone_fast(p.a, staged_attrs)
		if aerr != nil {
			parser_emit_oom(p)
			return
		}
		attrs_slice = cloned_attrs
	}

	flags := Node_Flags{}
	if self_closing {
		flags += {.Self_Closing}
	}
	if len(ns_slice) > 0 {
		flags += {.Has_Namespaces}
	}

	elem, elem_err := arena.alloc_clone(p.a, Element{
		header = Node_Header{
			span  = open_span,
			id    = parser_next_id(p),
			kind  = .Element,
			flags = flags,
		},
		prefix         = name_info.prefix,
		local_name     = name_info.local,
		qualified_name = name_info.qualified,
		namespace_uri  = elem_ns_uri,
		open_span      = open_span,
		close_span     = sp.SPAN_NONE,
		body_span      = sp.empty_at(open_span.end),
		attrs          = attrs_slice,
		namespaces     = ns_slice,
	})
	if elem_err != nil {
		parser_emit_oom(p)
		return
	}

	if p.frames.len == 0 && doc.root == nil {
		doc.root = elem
	}

	if !append_child(p, elem) {
		return
	}

	if self_closing {
		// Restore namespace scope immediately for self-closing element.
		ns_stack_pop(p, ns_base)
		if changed_default {
			p.default_ns_uri = prev_default_ns
		}
		return
	}

	// Enforce hard element nesting depth limit.
	if u32(p.frames.len) >= p.max_depth {
		parser_emit_error(
			p,
			DIAG_M_XML_DEPTH_LIMIT,
			open_span,
			"xml.depth_limit",
			"maximum XML element nesting depth exceeded",
		)
		// Restore namespace scope and stop parsing deeper.
		ns_stack_pop(p, ns_base)
		if changed_default {
			p.default_ns_uri = prev_default_ns
		}
		p.stop_parsing = true
		return
	}

	if !scratch_push(p, &p.frames, Open_Frame{
		elem            = elem,
		child_base      = p.child_stage.len,
		ns_base         = ns_base,
		prev_default_ns = prev_default_ns,
		changed_default = changed_default,
	}) {
		return
	}
}

@(private = "file")
pop_frame_common :: proc(p: ^Parser, frame: ^Open_Frame) {
	base := frame.child_base
	total := p.child_stage.len
	if total > base {
		cloned, cerr := arena.alloc_slice_clone_fast(p.a, p.child_stage.data[base:total])
		if cerr != nil {
			parser_emit_oom(p)
			frame.elem.children = nil
		} else {
			frame.elem.children = cloned
		}
		p.child_stage.len = base
	}
	ns_stack_pop(p, frame.ns_base)
	if frame.changed_default {
		p.default_ns_uri = frame.prev_default_ns
	}
}

@(private = "file")
parse_end_tag :: proc(p: ^Parser) #no_bounds_check {
	raw := raw_data(p.src)
	close_start := p.pos
	p.pos += 2 // consume "</"

	// Ultra-fast well-formed closing tag path (`</expected>` with zero trailing whitespace).
	if p.frames.len > 0 {
		top := &p.frames.data[p.frames.len - 1]
		exp := top.elem.qualified_name
		elen := len(exp)
		if p.pos + elen < p.end && raw[p.pos + elen] == '>' && p.src[p.pos:p.pos + elen] == exp {
			p.pos += elen + 1
			close_span := parser_span(p, close_start, p.pos)
			e := top.elem
			e.close_span = close_span
			e.body_span = sp.from_bounds(e.open_span.end, close_span.start)
			e.header.span = sp.from_bounds(e.open_span.start, close_span.end)
			pop_frame_common(p, top)
			p.frames.len -= 1
			return
		}
	}

	// General closing tag path (whitespace before '>', mismatch, stray end tag, or invalid name).
	name_info := parse_name(p, allow_colon = true)
	if !name_info.ok {
		parser_emit_error(
			p,
			DIAG_M_XML_INVALID_NAME,
			parser_point_span(p, p.pos),
			"xml.invalid_end_tag",
			"expected valid XML element name after '</'",
		)
	}
	p.pos = simd_skip_xml_ws(p.src, p.pos, p.end)
	if p.pos >= p.end || raw[p.pos] != '>' {
		parser_emit_error(
			p,
			DIAG_M_XML_UNCLOSED_TAG,
			parser_span(p, close_start, p.pos),
			"xml.unclosed_end_tag",
			"expected '>' to close end tag",
		)
	} else {
		p.pos += 1
	}

	close_span := parser_span(p, close_start, p.pos)
	if !name_info.ok {
		return
	}

	if p.frames.len == 0 {
		parser_emit_error(
			p,
			DIAG_M_XML_STRAY_END_TAG,
			close_span,
			"xml.stray_end_tag",
			"unexpected closing tag with no matching open element",
			found = name_info.qualified,
		)
		return
	}

	// Exact case-sensitive match against top open element.
	top_idx := p.frames.len - 1
	top := &p.frames.data[top_idx]
	if top.elem.qualified_name == name_info.qualified {
		e := top.elem
		e.close_span = close_span
		e.body_span = sp.from_bounds(e.open_span.end, close_span.start)
		e.header.span = sp.from_bounds(e.open_span.start, close_span.end)
		pop_frame_common(p, top)
		p.frames.len = top_idx
		return
	}

	// Strict mismatch: emit `DIAG_M_XML_MISMATCHED_TAG` with `Opened_At` label.
	parser_emit_error(
		p,
		DIAG_M_XML_MISMATCHED_TAG,
		close_span,
		"xml.mismatched_tag",
		"closing tag does not match open element (XML tags are case-sensitive)",
		expected    = top.elem.qualified_name,
		found       = name_info.qualified,
		opened_at   = top.elem.open_span,
		opened_text = "element opened here",
	)

	// Recover cleanly if this closing tag matches an ancestor on the open stack.
	match_idx := -1
	for i := top_idx - 1; i >= 0; i -= 1 {
		if p.frames.data[i].elem.qualified_name == name_info.qualified {
			match_idx = i
			break
		}
	}
	if match_idx >= 0 {
		close_start_off := close_span.start
		for i := top_idx; i > match_idx; i -= 1 {
			f := &p.frames.data[i]
			f.elem.header.flags += {.Unclosed}
			f.elem.body_span = sp.from_bounds(f.elem.open_span.end, close_start_off)
			f.elem.header.span = sp.from_bounds(f.elem.open_span.start, close_start_off)
			pop_frame_common(p, f)
		}
		mf := &p.frames.data[match_idx]
		mf.elem.close_span = close_span
		mf.elem.body_span = sp.from_bounds(mf.elem.open_span.end, close_span.start)
		mf.elem.header.span = sp.from_bounds(mf.elem.open_span.start, close_span.end)
		pop_frame_common(p, mf)
		p.frames.len = match_idx
	}
}

// =============================================================================
// Character Data / Text Parsing (NEON Zero-Copy Fast Path + §2.11 EOL + Entities)
// =============================================================================

@(private = "file")
parse_text :: proc(p: ^Parser) #no_bounds_check {
	raw := raw_data(p.src)
	text_start := p.pos
	in_element := p.frames.len > 0

	// Fast NEON scan to first stop byte.
	stop := simd_find_text_stop(p.src, text_start, p.end)
	if stop == p.end || raw[stop] == '<' {
		// Ultra-fast zero-copy ASCII path (no `&`, no `]`, no `\r`, no control chars, no UTF-8 multi-byte).
		p.pos = stop
		if !in_element && !p.opts.allow_fragment {
			ws_end := simd_skip_xml_ws(p.src, text_start, stop)
			if ws_end < stop {
				parser_emit_error(
					p,
					DIAG_M_XML_CONTENT_OUTSIDE_ROOT,
					parser_span(p, ws_end, stop),
					"xml.content_outside_root",
					"character data is not allowed outside the root element",
				)
			}
			return
		}
		ws_only := is_xml_whitespace(raw[text_start]) && simd_skip_xml_ws(p.src, text_start, stop) == stop
		if ws_only && !p.opts.preserve_whitespace_text {
			return
		}
		slice_str := p.src[text_start:stop]
		flags := Node_Flags{.Whitespace_Only} if ws_only else Node_Flags{}
		node, err := arena.alloc_clone(p.a, Text{
			header = Node_Header{
				span  = parser_span(p, text_start, stop),
				id    = parser_next_id(p),
				kind  = .Text,
				flags = flags,
			},
			value        = slice_str,
			raw          = slice_str,
			has_entities = false,
		})
		if err != nil {
			parser_emit_oom(p)
			return
		}
		_ = append_child(p, node)
		return
	}

	// General text path handling entities, `]]>` check, `\r`/`\r\n` normalization, UTF-8, and control chars.
	sb := &p.scratch
	needs_copy := false
	has_entities := false
	flags := Node_Flags{}
	seg_start := text_start
	cur := stop

	for cur < p.end && !p.stop_parsing {
		b := raw[cur]
		if b == '<' {
			break
		}

		if b == ']' {
			if cur + 2 < p.end && raw[cur + 1] == ']' && raw[cur + 2] == '>' {
				parser_emit_error(
					p,
					DIAG_M_XML_CDATA_END_IN_TEXT,
					parser_span(p, cur, cur + 3),
					"xml.cdata_end_in_text",
					"']]>' is not allowed in XML character data",
				)
				cur += 3
			} else {
				cur += 1
			}
			cur = simd_find_text_stop(p.src, cur, p.end)
			continue
		}

		if b >= 0x80 {
			cp, width, utf8_ok := decode_utf8_strict(p.src, cur, p.end)
			if !utf8_ok {
				parser_emit_error(
					p,
					DIAG_M_XML_INVALID_UTF8,
					parser_span(p, cur, cur + max(width, 1)),
					"xml.invalid_utf8",
					"invalid UTF-8 byte sequence in text",
				)
				cur += max(width, 1)
			} else {
				if !is_xml_char(cp) {
					parser_emit_error(
						p,
						DIAG_M_XML_INVALID_CHAR,
						parser_span(p, cur, cur + width),
						"xml.invalid_char",
						"disallowed XML 1.0 character in text",
					)
				}
				cur += width
			}
			cur = simd_find_text_stop(p.src, cur, p.end)
			continue
		}

		if b == '&' {
			if !needs_copy {
				scratch_reset(p, sb)
				needs_copy = true
			}
			if !scratch_append_slice(p, sb, p.src[seg_start:cur]) {
				return
			}
			has_entities = true
			flags += {.Has_Entities}
			if !parse_reference_into(p, sb, cur, in_attr = false) {
				return
			}
			if p.stop_parsing {
				return
			}
			cur = p.pos
			seg_start = cur
			cur = simd_find_text_stop(p.src, cur, p.end)
			continue
		}

		if b == '\r' {
			if !needs_copy {
				scratch_reset(p, sb)
				needs_copy = true
				flags += {.Normalized_Eol}
			}
			if !scratch_append_slice(p, sb, p.src[seg_start:cur]) {
				return
			}
			if !scratch_append_byte(p, sb, '\n') {
				return
			}
			if cur + 1 < p.end && raw[cur + 1] == '\n' {
				cur += 2
			} else {
				cur += 1
			}
			seg_start = cur
			cur = simd_find_text_stop(p.src, cur, p.end)
			continue
		}

		// Illegal control character (< 0x20 other than \t, \n, \r).
		parser_emit_error(
			p,
			DIAG_M_XML_INVALID_CHAR,
			parser_point_span(p, cur),
			"xml.invalid_char",
			"illegal XML 1.0 control character in text",
		)
		cur += 1
		cur = simd_find_text_stop(p.src, cur, p.end)
	}

	text_end := cur
	p.pos = text_end
	if p.oom_hit || p.stop_parsing {
		return
	}

	raw_str := p.src[text_start:text_end]
	preview_str: string
	if !needs_copy {
		preview_str = raw_str
	} else {
		if !scratch_append_slice(p, sb, p.src[seg_start:text_end]) {
			return
		}
		preview_str = string(p.text_buf[:]) if sb.spilled else string(sb.stack[:sb.slen])
	}

	if !in_element && !p.opts.allow_fragment {
		ws_end := simd_skip_xml_ws(preview_str, 0, len(preview_str))
		if ws_end < len(preview_str) || has_entities {
			parser_emit_error(
				p,
				DIAG_M_XML_CONTENT_OUTSIDE_ROOT,
				parser_span(p, text_start, text_end),
				"xml.content_outside_root",
				"character data is not allowed outside the root element",
			)
		}
		return
	}

	ws_only := len(preview_str) > 0 && is_xml_whitespace(preview_str[0]) && simd_skip_xml_ws(preview_str, 0, len(preview_str)) == len(preview_str)
	if ws_only {
		flags += {.Whitespace_Only}
		if !p.opts.preserve_whitespace_text && !has_entities {
			return
		}
	}

	val_str: string
	if !needs_copy {
		val_str = raw_str
	} else {
		ok: bool
		val_str, ok = scratch_commit_string(p, sb)
		if !ok {
			return
		}
	}

	node, err := arena.alloc_clone(p.a, Text{
		header = Node_Header{
			span  = parser_span(p, text_start, text_end),
			id    = parser_next_id(p),
			kind  = .Text,
			flags = flags,
		},
		value        = val_str,
		raw          = raw_str,
		has_entities = has_entities,
	})
	if err != nil {
		parser_emit_oom(p)
		return
	}
	_ = append_child(p, node)
}

// =============================================================================
// Public Entry Points: `parse`, `parse_string`, `parse_section`
// =============================================================================

// Parse an XML 1.0 (Fifth Edition) + XML Namespaces 1.0 Source_File into arena `a`, pushing diagnostics to `bag`.
// Preserves exact host-coordinate byte spans via `sf.desc.base_offset`, skips UTF-8 BOM only at `base_offset == 0`,
// enforces hard nesting ceiling (`MAX_HARD_DEPTH = 1024`), and never allocates from `context.allocator`.
@(require_results)
parse :: proc(
	a: ^arena.Arena,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag = nil,
	opts: Parse_Options = XML_OPTIONS_DEFAULT,
) -> Parse_Result {
	src := sf.text if sf != nil else ""
	source_id := sf.id if sf != nil else sp.SOURCE_ID_NONE
	base_offset := sf.desc.base_offset if sf != nil else 0

	eff_max_depth := opts.max_depth if opts.max_depth > 0 else DEFAULT_MAX_DEPTH
	if eff_max_depth > MAX_HARD_DEPTH {
		eff_max_depth = MAX_HARD_DEPTH
	}
	eff_max_errors := opts.max_errors if opts.max_errors > 0 else DEFAULT_MAX_ERRORS
	eff_max_exp := opts.max_entity_expansions if opts.max_entity_expansions > 0 else DEFAULT_MAX_ENTITY_EXPANSIONS
	if eff_max_exp > MAX_ALLOWED_ENTITY_EXPANSIONS {
		eff_max_exp = MAX_ALLOWED_ENTITY_EXPANSIONS
	}

	frame_buf: [STACK_FRAME_CAP]Open_Frame = ---
	child_buf: [STACK_CHILD_CAP]Node = ---
	ns_buf: [STACK_NS_STACK_CAP]Ns_Binding = ---

	p := Parser{
		a                     = a,
		alloc                 = arena.allocator(a) if a != nil else {},
		src                   = src,
		pos                   = 0,
		end                   = len(src),
		source_id             = source_id,
		base_offset           = base_offset,
		bag                   = bag,
		opts                  = opts,
		max_depth             = eff_max_depth,
		max_errors            = eff_max_errors,
		max_entity_expansions = eff_max_exp,
		frames                = Scratch(Open_Frame){data = raw_data(frame_buf[:]), cap = STACK_FRAME_CAP},
		child_stage           = Scratch(Node){data = raw_data(child_buf[:]), cap = STACK_CHILD_CAP},
		ns_stack              = Scratch(Ns_Binding){data = raw_data(ns_buf[:]), cap = STACK_NS_STACK_CAP},
	}
	p.hash_seed = make_hash_seed(uintptr(&p), len(src))

	if a == nil {
		parser_emit_oom(&p)
		return Parse_Result{
			doc        = nil,
			has_errors = true,
			oom_hit    = true,
		}
	}

	if uint(len(src)) > uint(sp.MAX_SOURCE_LEN) ||
	   u64(base_offset) + u64(len(src)) > u64(max(u32) - 1) {
		if bag != nil {
			err_span := sp.empty_at(base_offset) if base_offset < max(u32) else sp.SPAN_EMPTY
			diag.bag_push(bag, diag.Diagnostic{
				span      = err_span,
				source_id = source_id,
				code      = DIAG_M_XML_FILE_TOO_LARGE,
				severity  = .Error,
				flags     = {.Fatal},
				tag       = "xml.file_too_large",
				hint      = "input length or base_offset exceeds 32-bit span bounds",
			})
		}
		return Parse_Result{
			doc        = nil,
			has_errors = true,
			oom_hit    = false,
		}
	}

	// Skip UTF-8 BOM only at byte offset 0 (`base_offset == 0`).
	if base_offset == 0 && len(src) >= 3 && src[0] == 0xEF && src[1] == 0xBB && src[2] == 0xBF {
		p.pos = 3
	}

	eof_offset := base_offset + u32(len(src))
	doc_span := sp.from_bounds(base_offset, eof_offset)
	doc, doc_err := arena.alloc_clone(a, Document{
		header = Node_Header{
			span = doc_span,
			id   = parser_next_id(&p),
			kind = .Document,
		},
		source_id = source_id,
	})
	if doc_err != nil {
		parser_emit_oom(&p)
		return Parse_Result{
			doc        = nil,
			has_errors = true,
			oom_hit    = true,
		}
	}

	// Initialize arena-backed staging buffers lazily (0 initial cap so tiny OOM arenas still behave cleanly).
	p.attr_stage.allocator = p.alloc
	p.ns_stage.allocator = p.alloc
	p.text_buf.allocator = p.alloc
	p.dedup_table.allocator = p.alloc

	// Optional XML declaration MUST appear at the exact start of the document (after optional BOM).
	if p.pos + 5 <= p.end && src[p.pos:p.pos + 5] == "<?xml" {
		if p.pos + 5 == p.end || is_xml_whitespace(src[p.pos + 5]) || src[p.pos + 5] == '?' {
			parse_xml_decl(&p, doc)
		}
	}

	raw := raw_data(src)
	for p.pos < p.end && !p.stop_parsing && !p.oom_hit {
		if raw[p.pos] != '<' {
			parse_text(&p)
			continue
		}

		if p.pos + 1 >= p.end {
			parser_emit_error(
				&p,
				DIAG_M_XML_UNEXPECTED_EOF,
				parser_point_span(&p, p.pos),
				"xml.unexpected_eof",
				"unexpected '<' at end of input",
			)
			p.pos = p.end
			break
		}

		b1 := raw[p.pos + 1]
		switch b1 {
		case '/':
			parse_end_tag(&p)
		case '!':
			if p.pos + 4 <= p.end && raw[p.pos + 2] == '-' && raw[p.pos + 3] == '-' {
				parse_comment(&p)
			} else if p.pos + 9 <= p.end && src[p.pos:p.pos + 9] == "<![CDATA[" {
				parse_cdata(&p)
			} else if p.pos + 9 <= p.end && src[p.pos:p.pos + 9] == "<!DOCTYPE" {
				parse_doctype(&p, doc)
			} else {
				parser_emit_error(
					&p,
					DIAG_M_XML_UNEXPECTED_CHAR,
					parser_span(&p, p.pos, min(p.pos + 2, p.end)),
					"xml.invalid_markup",
					"unrecognized '<!' markup construct",
				)
				p.pos += 2
			}
		case '?':
			parse_pi(&p)
		case:
			parse_start_tag(&p, doc)
		}
	}

	// Close any unclosed open elements left on the stack at EOF (or after early stop).
	if !p.oom_hit && p.frames.len > 0 {
		for i := p.frames.len - 1; i >= 0; i -= 1 {
			f := &p.frames.data[i]
			if !p.stop_parsing {
				parser_emit_error(
					&p,
					DIAG_M_XML_UNCLOSED_ELEMENT,
					sp.empty_at(eof_offset),
					"xml.unclosed_element",
					"unclosed XML element at end of input",
					expected    = f.elem.qualified_name,
					opened_at   = f.elem.open_span,
					opened_text = "element opened here",
				)
			}
			f.elem.header.flags += {.Unclosed}
			f.elem.body_span = sp.from_bounds(f.elem.open_span.end, eof_offset)
			f.elem.header.span = sp.from_bounds(f.elem.open_span.start, eof_offset)
			pop_frame_common(&p, f)
		}
		p.frames.len = 0
	}

	// Enforce root element presence in strict document mode.
	if !p.oom_hit && !p.stop_parsing && !p.opts.allow_fragment && !p.seen_root {
		parser_emit_error(
			&p,
			DIAG_M_XML_MISSING_ROOT,
			doc_span,
			"xml.missing_root",
			"XML document must contain a root element",
		)
	}

	if !p.oom_hit && p.child_stage.len > 0 {
		top_children, cerr := arena.alloc_slice_clone_fast(a, p.child_stage.data[:p.child_stage.len])
		if cerr != nil {
			parser_emit_oom(&p)
		} else {
			doc.children = top_children
		}
	}

	doc.node_count = p.next_id
	doc.has_errors = p.has_errors
	doc.oom_hit = p.oom_hit

	return Parse_Result{
		doc        = doc,
		has_errors = p.has_errors,
		oom_hit    = p.oom_hit,
	}
}

// Convenience wrapper that parses an in-memory XML string into arena `a`.
@(require_results)
parse_string :: proc(
	a: ^arena.Arena,
	src: string,
	bag: ^diag.Diag_Bag = nil,
	opts: Parse_Options = XML_OPTIONS_DEFAULT,
) -> Parse_Result {
	sf, err := source.from_string(sp.SOURCE_ID_FIRST, "<string>", src, {})
	if err != nil {
		if bag != nil {
			diag.bag_push(bag, diag.Diagnostic{
				span      = sp.SPAN_EMPTY,
				source_id = sp.SOURCE_ID_FIRST,
				code      = DIAG_M_XML_FILE_TOO_LARGE,
				severity  = .Error,
				flags     = {.Fatal},
				tag       = "xml.file_too_large",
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

// Parse an embedded XML section [range.start, range.end) of `host_sf`, preserving exact host-file byte offsets.
@(require_results)
parse_section :: proc(
	a: ^arena.Arena,
	host_sf: ^source.Source_File,
	range: sp.Span,
	bag: ^diag.Diag_Bag = nil,
	opts: Parse_Options = XML_OPTIONS_DEFAULT,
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
