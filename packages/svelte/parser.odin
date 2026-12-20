#+vet explicit-allocators
package mimir_svelte

import "base:intrinsics"
import "core:mem"
import "core:unicode/utf8"
import "mimir:arena"
import js_ast "mimir:ast"
import "mimir:diag"
import js_parser "mimir:parser"
import "mimir:source"
import sp "mimir:span"
import "mimir:syntax"
import css_parser "mimir_css:parser"
import css_syntax "mimir_css:syntax"
import html "../html"

@(private = "file")
Open_Kind :: enum u8 {
	Element,
	Component,
	Svelte_Element,
	Slot_Element,
	If_Block,
	Each_Block,
	Await_Block,
	Key_Block,
	Snippet_Block,
}

@(private = "file")
Open_Entry :: struct {
	kind:       Open_Kind,
	tag_name:   string,
	lower_name: string,
	known_tag:  html.Known_Tag,
	namespace:  Namespace,
	bucket:     u8,
	is_comp:    bool,
}

@(private = "file")
SEEN_ATTRS_INLINE_CAP :: 16

@(private = "file")
Seen_Attrs :: struct {
	inline_buf: [SEEN_ATTRS_INLINE_CAP]string,
	overflow:   ^map[string]struct{},
	inline_len: int,
}

@(private = "file")
Scratch :: struct($T: typeid) {
	data: [^]T,
	len:  int,
	cap:  int,
}

@(private = "file", require_results)
scratch_push :: #force_inline proc(p: ^Parser, s: ^Scratch($T), val: T) -> bool #no_bounds_check {
	n := s.len
	if intrinsics.likely(n < s.cap) {
		s.data[n] = val
		s.len = n + 1
		return true
	}
	return _scratch_push_grow(p, s, val)
}

@(private = "file", cold, require_results)
_scratch_push_grow :: #force_no_inline proc(p: ^Parser, s: ^Scratch($T), val: T) -> bool #no_bounds_check {
	new_cap := max(s.cap * 2, 32)
	buf, err := arena.alloc_slice(p.a, T, new_cap)
	if err != nil {
		emit_oom(p)
		return false
	}
	if s.len > 0 {
		copy(buf[:s.len], s.data[:s.len])
	}
	s.data = raw_data(buf)
	s.cap = new_cap
	s.data[s.len] = val
	s.len += 1
	return true
}

@(private = "file")
scratch_truncate :: #force_inline proc "contextless" (s: ^Scratch($T), new_len: int) {
	s.len = new_len
}

@(private = "file", require_results)
scratch_slice :: #force_inline proc "contextless" (s: ^Scratch($T), base: int) -> []T #no_bounds_check {
	if s.len <= base {
		return nil
	}
	return s.data[base:s.len]
}

@(private = "file")
Parser :: struct {
	a:                      ^arena.Arena,
	alloc:                  mem.Allocator,
	host_sf:                ^source.Source_File,
	sc:                     Scanner,
	source_id:              sp.Source_Id,
	orig_base:              u32,
	orig_len:               u32,
	bag:                    ^diag.Diag_Bag,
	opts:                   Parse_Options,
	max_depth:              u32,
	max_recoveries:         u32,
	recoveries:             u32,
	next_id:                u32,
	dsd_depth:              u32,
	is_ts:                  bool,
	has_errors:             bool,
	oom_hit:                bool,
	recovery_limit_emitted: bool,
	depth_limit_emitted:    bool,
	open_block_counts:      [5]u32,
	open_tag_buckets:       [128]u16,
	open_stack:             Scratch(Open_Entry),
	node_scratch:           Scratch(Node),
	attr_scratch:           Scratch(Attr_Item),
	part_scratch:           Scratch(Attribute_Part),
	js_sess:                ^js_parser.Embedded_Session,
	doc:                    ^Document,
	extra_scripts:          [dynamic]^Script_Block,
	extra_styles:           [dynamic]^Style_Block,
}

// =============================================================================
// Public Entry Points
// =============================================================================

// Parse a Svelte Single File Component (`Source_File`) into arena `a`.
@(require_results)
parse :: proc(
	a: ^arena.Arena,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag = nil,
	opts: Parse_Options = SVELTE_OPTIONS_DEFAULT,
) -> Parse_Result {
	if a == nil {
		if bag != nil {
			diag.bag_push(bag, diag.Diagnostic{
				span      = sp.SPAN_EMPTY,
				source_id = sf.id if sf != nil else sp.SOURCE_ID_NONE,
				code      = diag.DIAG_X_ENGINE_OOM,
				severity  = .Error,
				flags     = {.Fatal},
				tag       = "svelte.oom",
				hint      = "nil arena provided to Svelte parser",
			})
		}
		return Parse_Result{doc = nil, has_errors = true, oom_hit = true}
	}

	orig_text := sf.text if sf != nil else ""
	orig_base := sf.desc.base_offset if sf != nil else 0
	source_id := sf.id if sf != nil else sp.SOURCE_ID_NONE

	// Checked u32 span bounds guard.
	max_avail := uint(max(u32) - 1 - orig_base) if orig_base < max(u32) - 1 else 0
	if uint(len(orig_text)) > max_avail {
		if bag != nil {
			diag.bag_push(bag, diag.Diagnostic{
				span      = sp.empty_at(orig_base),
				source_id = source_id,
				code      = DIAG_H_SVELTE_FILE_TOO_LARGE,
				severity  = .Error,
				flags     = {.Fatal},
				tag       = "svelte.file_too_large",
				hint      = "source exceeds 4 GiB u32 span limit",
			})
		}
		doc, derr := arena.alloc_clone(a, Document{
			header = Node_Header{
				span = sp.empty_at(orig_base),
				id   = 0,
				kind = .Document,
			},
			source_id  = source_id,
			node_count = 1,
			has_errors = true,
		})
		return Parse_Result{
			doc        = doc,
			has_errors = true,
			oom_hit    = derr != nil,
		}
	}

	// Strip leading UTF-8 BOM only at byte offset 0 while preserving exact host byte coordinates.
	work_text := orig_text
	work_base := orig_base
	if orig_base == 0 && len(work_text) >= 3 &&
	   work_text[0] == 0xEF && work_text[1] == 0xBB && work_text[2] == 0xBF {
		work_text = work_text[3:]
		work_base = 3
	}

	local_sf: source.Source_File
	host_sf := sf
	if host_sf == nil {
		local_sf = source.Source_File{
			text = orig_text,
			id   = source_id,
		}
		host_sf = &local_sf
	}

	max_depth := opts.max_depth
	if max_depth == 0 {
		max_depth = DEFAULT_MAX_DEPTH
	}
	if max_depth > MAX_HARD_DEPTH {
		max_depth = MAX_HARD_DEPTH
	}
	max_rec := opts.max_recoveries if opts.max_recoveries > 0 else DEFAULT_MAX_RECOVERIES

	alloc := arena.allocator(a)

	doc, doc_err := arena.alloc_clone(a, Document{
		header = Node_Header{
			span = sp.from_bounds(orig_base, orig_base + u32(len(orig_text))),
			id   = 0,
			kind = .Document,
		},
		source_id = source_id,
	})
	if doc_err != nil || doc == nil {
		if bag != nil {
			diag.bag_push(bag, diag.Diagnostic{
				span      = sp.empty_at(orig_base),
				source_id = source_id,
				code      = diag.DIAG_X_ENGINE_OOM,
				severity  = .Error,
				flags     = {.Fatal},
				tag       = "svelte.oom",
				hint      = "arena exhausted allocating Svelte Document",
			})
		}
		return Parse_Result{doc = nil, has_errors = true, oom_hit = true}
	}

	open_inline: [32]Open_Entry = ---
	node_inline: [64]Node = ---
	attr_inline: [16]Attr_Item = ---
	part_inline: [16]Attribute_Part = ---

	p := Parser{
		a              = a,
		alloc          = alloc,
		host_sf        = host_sf,
		sc             = scanner_init(work_text, work_base),
		source_id      = source_id,
		orig_base      = orig_base,
		orig_len       = u32(len(orig_text)),
		bag            = bag,
		opts           = opts,
		max_depth      = max_depth,
		max_recoveries = max_rec,
		next_id        = 1,
		is_ts          = (sf != nil && source.descriptor_is_ts(sf.desc)) || prescan_has_typescript(work_text),
		open_stack     = Scratch(Open_Entry){data = raw_data(open_inline[:]), cap = len(open_inline)},
		node_scratch   = Scratch(Node){data = raw_data(node_inline[:]), cap = len(node_inline)},
		attr_scratch   = Scratch(Attr_Item){data = raw_data(attr_inline[:]), cap = len(attr_inline)},
		part_scratch   = Scratch(Attribute_Part){data = raw_data(part_inline[:]), cap = len(part_inline)},
		doc            = doc,
	}
	p.extra_scripts.allocator = alloc
	p.extra_styles.allocator = alloc

	children := parse_fragment(&p, 0, .Html)

	doc.children = children
	doc.extra_scripts = p.extra_scripts[:] if len(p.extra_scripts) > 0 else nil
	doc.extra_styles = p.extra_styles[:] if len(p.extra_styles) > 0 else nil
	doc.node_count = p.next_id
	doc.is_ts = p.is_ts
	doc.has_errors = p.has_errors
	doc.oom_hit = p.oom_hit

	return Parse_Result{
		doc        = doc,
		has_errors = p.has_errors,
		oom_hit    = p.oom_hit,
	}
}

// Convenience wrapper: parse a raw Svelte source string into arena `a`.
@(require_results)
parse_string :: proc(
	a: ^arena.Arena,
	src: string,
	bag: ^diag.Diag_Bag = nil,
	opts: Parse_Options = SVELTE_OPTIONS_DEFAULT,
) -> Parse_Result {
	sf := source.Source_File{
		text = src,
		desc = source.Source_Descriptor{
			language    = .JavaScript,
			module_kind = .Module,
			host        = .Svelte,
			extension   = .Svelte,
			features    = {.Embedded_Script, .Svelte_Runes},
		},
		id   = sp.SOURCE_ID_FIRST,
	}
	return parse(a, &sf, bag, opts)
}

// =============================================================================
// Diagnostics, OOM & Arena Allocation Helpers
// =============================================================================

@(private = "file", require_results)
next_node_id :: #force_inline proc "contextless" (p: ^Parser) -> Node_Id {
	id := Node_Id(p.next_id)
	p.next_id += 1
	return id
}

@(private = "file")
emit_oom :: proc(p: ^Parser) {
	if p.oom_hit {
		return
	}
	p.oom_hit = true
	p.has_errors = true
	if p.bag != nil {
		diag.bag_push(p.bag, diag.Diagnostic{
			span      = sp.empty_at(p.orig_base),
			source_id = p.source_id,
			code      = diag.DIAG_X_ENGINE_OOM,
			severity  = .Error,
			flags     = {.Fatal},
			tag       = "svelte.oom",
			hint      = "arena exhausted while parsing Svelte document",
		})
	}
}

@(private = "file")
emit_error :: proc(
	p: ^Parser,
	code: diag.Diag_Code,
	span: sp.Span,
	tag: string,
	hint: string,
	expected: string = "",
	found: string = "",
) {
	if p.opts.loose {
		return
	}
	p.has_errors = true
	if p.bag == nil {
		return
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
	})
}

@(private = "file", require_results)
check_recovery :: proc(p: ^Parser, span: sp.Span) -> bool {
	if p.recoveries < p.max_recoveries {
		p.recoveries += 1
		return true
	}
	if !p.recovery_limit_emitted {
		p.recovery_limit_emitted = true
		emit_error(p, DIAG_H_SVELTE_RECOVERY_LIMIT, span, "svelte.recovery_limit", "maximum error recoveries exceeded")
	}
	return false
}

@(private = "file", require_results)
alloc_node :: proc(p: ^Parser, val: $T, kind: Node_Kind) -> ^T {
	if p.oom_hit || p.a == nil {
		return nil
	}
	v := val
	v.header.id = next_node_id(p)
	v.header.kind = kind
	ptr, err := arena.alloc_clone(p.a, v)
	if err != nil {
		emit_oom(p)
		return nil
	}
	return ptr
}

@(private = "file", require_results)
alloc_struct :: proc(p: ^Parser, val: $T) -> ^T {
	if p.oom_hit || p.a == nil {
		return nil
	}
	ptr, err := arena.alloc_clone(p.a, val)
	if err != nil {
		emit_oom(p)
		return nil
	}
	return ptr
}

@(private = "file", require_results)
append_node :: #force_inline proc(p: ^Parser, list: ^Scratch(Node), n: Node) -> bool {
	if n == nil || intrinsics.unlikely(p.oom_hit) {
		return !p.oom_hit
	}
	return scratch_push(p, list, n)
}

@(private = "file", require_results)
make_bogus :: proc(p: ^Parser, start, end: int, code: diag.Diag_Code) -> Node {
	if p.oom_hit {
		return nil
	}
	lo := min(start, p.sc.end)
	hi := min(max(end, lo), p.sc.end)
	b := alloc_node(p, Bogus{
		header    = Node_Header{span = sc_span(&p.sc, lo, hi)},
		raw       = p.sc.src[lo:hi],
		diag_code = code,
	}, .Bogus)
	if b == nil {
		return nil
	}
	return b
}

@(private = "file", require_results)
js_section_desc :: proc "contextless" (p: ^Parser, force_ts := false) -> source.Source_Descriptor {
	desc := source.descriptor_ts(.Module) if (p.is_ts || force_ts) else source.descriptor_js(.Module)
	desc.host = .Svelte
	desc.extension = .Svelte
	desc.features += {.Embedded_Expression, .Svelte_Runes}
	return desc
}

@(private = "file", require_results)
js_parse_opts :: proc "contextless" (p: ^Parser) -> js_parser.Parse_Options {
	return js_parser.Parse_Options{
		skip_module_record = true,
		recovery_mode      = .Sync_Statements if p.opts.loose else .Fail_Fast,
	}
}

@(private = "file")
check_js_oom :: proc(p: ^Parser, has_fatal: bool, bag_before: int, nil_result: bool) {
	if !has_fatal || p.oom_hit {
		return
	}
	if !p.opts.loose && p.bag != nil {
		for i := bag_before; i < len(p.bag.items); i += 1 {
			if p.bag.items[i].code == diag.DIAG_X_ENGINE_OOM {
				emit_oom(p)
				return
			}
		}
		if nil_result && p.a != nil && p.a.mode == .Static_VM && p.a.curr_block != nil && p.a.curr_block.committed >= p.a.curr_block.reserved {
			emit_oom(p)
		}
		return
	}
	if nil_result {
		emit_oom(p)
		return
	}
	if p.a != nil && p.a.mode == .Static_VM && p.a.curr_block != nil && p.a.curr_block.committed >= p.a.curr_block.reserved {
		emit_oom(p)
	}
}

@(private = "file", require_results)
active_bag :: proc "contextless" (p: ^Parser) -> ^diag.Diag_Bag {
	return nil if p.opts.loose else p.bag
}

@(private = "file", require_results)
ensure_js_session :: #force_inline proc(p: ^Parser) -> ^js_parser.Embedded_Session {
	if intrinsics.likely(p.js_sess != nil) {
		return p.js_sess
	}
	return _init_js_session_slow(p)
}

@(private = "file", cold, require_results)
_init_js_session_slow :: #force_no_inline proc(p: ^Parser) -> ^js_parser.Embedded_Session {
	sess, err := arena.alloc_uninit(p.a, js_parser.Embedded_Session)
	if err != nil {
		emit_oom(p)
		return nil
	}
	js_parser.embedded_session_init(sess, p.a, p.host_sf, js_section_desc(p), active_bag(p), js_parse_opts(p))
	p.js_sess = sess
	return sess
}

// =============================================================================
// Open Stack & Closing-Tag / Block-Delimiter Inspection
// =============================================================================

@(private = "file", require_results)
tag_hash_bucket_ci :: #force_inline proc "contextless" (name: string) -> u8 #no_bounds_check {
	h := u32(2166136261)
	for i in 0 ..< len(name) {
		b := name[i]
		if b >= 'A' && b <= 'Z' {
			b += 32
		}
		h = (h ~ u32(b)) * 16777619
	}
	return u8(h & 127)
}

@(private = "file", require_results)
is_svelte_void_element_ci :: proc "contextless" (raw_tag: string) -> bool #no_bounds_check {
	n := len(raw_tag)
	if n == 0 || n > 10 {
		return false
	}
	buf: [10]u8 = ---
	for i in 0 ..< n {
		b := raw_tag[i]
		if b >= 'A' && b <= 'Z' {
			b += 32
		}
		buf[i] = b
	}
	return is_svelte_void_element(string(buf[:n]))
}

@(private = "file", require_results)
_open_kind_block_idx :: #force_inline proc "contextless" (k: Open_Kind) -> (idx: int, is_block: bool) {
	#partial switch k {
	case .If_Block:      return 0, true
	case .Each_Block:    return 1, true
	case .Await_Block:   return 2, true
	case .Key_Block:     return 3, true
	case .Snippet_Block: return 4, true
	}
	return 0, false
}

@(private = "file", require_results)
push_open :: #force_inline proc(p: ^Parser, entry: Open_Entry) -> bool #no_bounds_check {
	e := entry
	idx, is_block := _open_kind_block_idx(e.kind)
	if !is_block {
		name := e.lower_name if len(e.lower_name) > 0 else e.tag_name
		e.bucket = tag_hash_bucket_ci(name)
	}
	if !scratch_push(p, &p.open_stack, e) {
		return false
	}
	if is_block {
		p.open_block_counts[idx] += 1
	} else {
		p.open_tag_buckets[e.bucket] += 1
	}
	return true
}

@(private = "file")
pop_open :: #force_inline proc "contextless" (p: ^Parser) #no_bounds_check {
	if p.open_stack.len > 0 {
		p.open_stack.len -= 1
		entry := p.open_stack.data[p.open_stack.len]
		if idx, ok := _open_kind_block_idx(entry.kind); ok {
			p.open_block_counts[idx] -= 1
		} else {
			p.open_tag_buckets[entry.bucket] -= 1
		}
	}
}

@(private = "file", require_results)
tag_names_match :: proc(open: Open_Entry, close_raw: string) -> bool {
	if open.kind == .Component {
		return open.tag_name == close_raw
	}
	if open.kind == .Svelte_Element {
		return open.tag_name == close_raw
	}
	if open.kind == .Slot_Element {
		return html.ascii_eq_ignore_case(close_raw, "slot")
	}
	if open.kind != .Element {
		return false
	}
	// Closing tags starting with uppercase are component closing tags (e.g. `<div></Div>` mismatches!).
	close_comp, _, _ := classify_component_name(close_raw)
	if close_comp {
		return false
	}
	// Custom elements containing uppercase (e.g. `<custom-Tag></custom-tag>`) require exact match when mixed-case with hyphen.
	if open.tag_name != open.lower_name {
		has_dash := false
		for i in 0 ..< len(open.tag_name) {
			if open.tag_name[i] == '-' {
				has_dash = true
				break
			}
		}
		if has_dash {
			return open.tag_name == close_raw
		}
	}
	return html.ascii_eq_ignore_case(open.lower_name, close_raw)
}

// Return index on `p.open_stack` of the nearest enclosing open element matching `close_raw`
// without crossing a control-flow block boundary. Returns -1 if not found.
@(private = "file", require_results)
find_matching_open_element :: proc(p: ^Parser, close_raw: string, bucket: u8) -> int #no_bounds_check {
	if p.open_tag_buckets[bucket] == 0 {
		return -1
	}
	for i := p.open_stack.len - 1; i >= 0; i -= 1 {
		e := p.open_stack.data[i]
		#partial switch e.kind {
		case .If_Block, .Each_Block, .Await_Block, .Key_Block, .Snippet_Block:
			return -1
		}
		if e.bucket == bucket && tag_names_match(e, close_raw) {
			return i
		}
	}
	return -1
}

// Peek ahead at `</name` without advancing `p.sc.pos`.
@(private = "file", require_results)
peek_close_tag_name :: proc "contextless" (s: ^Scanner) -> (name: string, ok: bool) #no_bounds_check {
	if s.pos + 2 >= s.end || s.src[s.pos] != '<' || s.src[s.pos + 1] != '/' {
		return "", false
	}
	i := s.pos + 2
	start := i
	for i < s.end && !is_tag_name_stop(s.src[i]) {
		i += 1
	}
	if i == start {
		return "", false
	}
	return s.src[start:i], true
}

// Peek ahead at `{:` clause keyword without advancing `p.sc.pos`.
@(private = "file", require_results)
peek_block_clause :: proc(s: ^Scanner) -> (kw: string, ok: bool) #no_bounds_check {
	if s.pos >= s.end || s.src[s.pos] != '{' {
		return "", false
	}
	i := html.simd_skip_html_ws(s.src, s.pos + 1, s.end)
	if i >= s.end || s.src[i] != ':' {
		return "", false
	}
	i = html.simd_skip_html_ws(s.src, i + 1, s.end)
	start := i
	for i < s.end && html.is_ascii_alpha(s.src[i]) {
		i += 1
	}
	if i < s.end && is_js_ident_continue_at(s.src, i) {
		return "", false
	}
	return s.src[start:i], true
}

// Peek ahead at `{/block_kw` without advancing `p.sc.pos`.
// Distinguishes `{/if}`, `{/ if }`, `{/each}` from RegExp expressions like `{/a/.test(x)}` and `{// comment}`.
@(private = "file", require_results)
peek_block_close :: proc(s: ^Scanner) -> (kw: string, ok: bool) #no_bounds_check {
	if s.pos >= s.end || s.src[s.pos] != '{' {
		return "", false
	}
	i := html.simd_skip_html_ws(s.src, s.pos + 1, s.end)
	if i >= s.end || s.src[i] != '/' {
		return "", false
	}
	if i + 1 < s.end && (s.src[i + 1] == '/' || s.src[i + 1] == '*') {
		return "", false
	}
	i = html.simd_skip_html_ws(s.src, i + 1, s.end)
	start := i
	for i < s.end && html.is_ascii_alpha(s.src[i]) {
		i += 1
	}
	word := s.src[start:i]
	if word != "if" && word != "each" && word != "await" && word != "key" && word != "snippet" {
		return "", false
	}
	// Must be followed by whitespace, `}`, `<`, or EOF (NOT `/` as in `{/if/.test(x)}`).
	if i < s.end {
		next := s.src[i]
		if !html.is_html_whitespace(next) && next != '}' && next != '<' {
			return "", false
		}
	}
	return word, true
}

// Check if `kw` closes an active enclosing block on `p.open_stack` in O(1).
@(private = "file", require_results)
has_enclosing_block :: #force_inline proc "contextless" (p: ^Parser, kw: string) -> bool {
	switch kw {
	case "if":      return p.open_block_counts[0] > 0
	case "each":    return p.open_block_counts[1] > 0
	case "await":   return p.open_block_counts[2] > 0
	case "key":     return p.open_block_counts[3] > 0
	case "snippet": return p.open_block_counts[4] > 0
	}
	return false
}

// Check if `{:kw` belongs to an active enclosing block on `p.open_stack` in O(1).
@(private = "file", require_results)
has_enclosing_clause_owner :: #force_inline proc "contextless" (p: ^Parser, kw: string) -> bool {
	if kw == "else" || kw == "elseif" {
		return p.open_block_counts[0] > 0 || p.open_block_counts[1] > 0
	}
	if kw == "then" || kw == "catch" {
		return p.open_block_counts[2] > 0
	}
	return false
}

// =============================================================================
// Fragment Parsing Loop
// =============================================================================

@(private = "file", require_results)
parse_fragment :: proc(p: ^Parser, depth: u32, ns: Namespace) -> []Node {
	if p.oom_hit {
		return nil
	}
	if depth > p.max_depth {
		if !p.depth_limit_emitted {
			p.depth_limit_emitted = true
			emit_error(p, DIAG_H_SVELTE_DEPTH_LIMIT, sc_span(&p.sc, p.sc.pos, p.sc.pos), "svelte.depth_limit", "maximum template nesting depth exceeded")
		}
		return nil
	}

	mark := p.node_scratch.len
	defer scratch_truncate(&p.node_scratch, mark)

	for !sc_at_eof(&p.sc) && !p.oom_hit && !p.recovery_limit_emitted {
		loop_start := p.sc.pos
		b := sc_peek(&p.sc)

		if b == '<' {
			// Comment `<!-- ... -->`
			if sc_starts_with(&p.sc, "<!--") {
				cm := parse_html_comment(p)
				if !append_node(p, &p.node_scratch, cm) {
					break
				}
				continue
			}

			// Closing tag `</...>`
			if sc_starts_with(&p.sc, "</") {
				if close_raw, has_name := peek_close_tag_name(&p.sc); has_name {
					// O(1) hash-bucket filter rejects stray closing tags without scanning `open_stack` or allocating.
					bucket := tag_hash_bucket_ci(close_raw)
					if find_matching_open_element(p, close_raw, bucket) >= 0 {
						break
					}
					// Otherwise check HTML implicit-close on end tag (e.g. `<p>text</div>`).
					// Already covered if ancestor is on stack! If NOT on stack, this is a stray/mismatched closing tag.
					end_start := p.sc.pos
					consume_closing_tag(p)
					end_span := sc_span(&p.sc, end_start, p.sc.pos)
					if !check_recovery(p, end_span) {
						p.sc.pos = p.sc.end
						break
					}
					if is_svelte_void_element_ci(close_raw) {
						emit_error(
							p,
							DIAG_H_SVELTE_VOID_ELEMENT_END_TAG,
							end_span,
							"svelte.void_element_end_tag",
							"void element cannot have a closing tag",
							found = close_raw,
						)
					} else if p.open_stack.len > 0 {
						emit_error(
							p,
							DIAG_H_SVELTE_MISMATCHED_END_TAG,
							end_span,
							"svelte.mismatched_end_tag",
							"closing tag does not match any open element",
							found = close_raw,
						)
					} else {
						emit_error(
							p,
							DIAG_H_SVELTE_STRAY_END_TAG,
							end_span,
							"svelte.stray_end_tag",
							"unexpected stray closing tag",
							found = close_raw,
						)
					}
					if !append_node(p, &p.node_scratch, make_bogus(p, end_start, p.sc.pos, DIAG_H_SVELTE_STRAY_END_TAG)) {
						break
					}
					continue
				}
				// Bare `</` with no valid tag name: treat as stray bogus.
				end_start := p.sc.pos
				consume_closing_tag(p)
				end_span := sc_span(&p.sc, end_start, p.sc.pos)
				if !check_recovery(p, end_span) {
					p.sc.pos = p.sc.end
					break
				}
				emit_error(p, DIAG_H_SVELTE_STRAY_END_TAG, end_span, "svelte.stray_end_tag", "malformed closing tag")
				if !append_node(p, &p.node_scratch, make_bogus(p, end_start, p.sc.pos, DIAG_H_SVELTE_STRAY_END_TAG)) {
					break
				}
				continue
			}

			// DOCTYPE `<!DOCTYPE ...>`
			if sc_starts_with_ci(&p.sc, "<!doctype") {
				dt := parse_doctype_element(p)
				if !append_node(p, &p.node_scratch, dt) {
					break
				}
				continue
			}

			// XML Processing Instruction `<? ... ?>`
			if sc_starts_with(&p.sc, "<?") {
				pi := parse_processing_instruction(p)
				if !append_node(p, &p.node_scratch, pi) {
					break
				}
				continue
			}

			// CDATA `<![CDATA[ ... ]]>`
			if sc_starts_with(&p.sc, "<![CDATA[") {
				cd := parse_cdata_text(p)
				if !append_node(p, &p.node_scratch, cd) {
					break
				}
				continue
			}

			// Start tag `<name ...>` (must start with ASCII alpha, `$`, `_`, or non-ASCII UTF-8).
			next_b := sc_peek(&p.sc, 1)
			if html.is_ascii_alpha(next_b) || next_b == '$' || next_b == '_' || next_b >= 0x80 {
				// Check HTML implicit closing on start tag (e.g. `<p>a<p>b`, `<li>a<li>b`) when top of stack is an HTML element.
				if p.open_stack.len > 0 {
					top := p.open_stack.data[p.open_stack.len - 1]
					if top.kind == .Element && top.namespace == .Html && top.known_tag != .Unknown {
						next_tag := peek_open_tag_name(&p.sc)
						if len(next_tag) > 0 {
							next_lower, oom := ascii_lower_in_arena(p.a, next_tag)
							if oom {
								emit_oom(p)
								break
							}
							next_known := html.classify_known_tag(next_lower)
							if html.should_implicitly_close_on_start_known(top.known_tag, next_known) {
								break
							}
						}
					}
				}

				n := parse_element_or_special(p, depth, ns)
				if n != nil {
					if !append_node(p, &p.node_scratch, n) {
						break
					}
				}
				continue
			}

			// Lone `<` in text (e.g. `a < b`).
			txt := parse_text(p, consume_leading_lt = true)
			if !append_node(p, &p.node_scratch, txt) {
				break
			}
			continue
		}

		if b == '{' {
			// Check if this `{:` clause belongs to an enclosing block.
			if clause_kw, is_clause := peek_block_clause(&p.sc); is_clause {
				if has_enclosing_clause_owner(p, clause_kw) {
					break
				}
			}
			// Check if this `{/block` closes an enclosing block.
			if close_kw, is_bclose := peek_block_close(&p.sc); is_bclose {
				if has_enclosing_block(p, close_kw) {
					break
				}
			}

			n := parse_mustache(p, depth, ns)
			if !append_node(p, &p.node_scratch, n) {
				break
			}
			continue
		}

		// Regular text run.
		txt := parse_text(p, consume_leading_lt = false)
		if !append_node(p, &p.node_scratch, txt) {
			break
		}

		// Forward-progress guarantee.
		if p.sc.pos <= loop_start && !sc_at_eof(&p.sc) {
			p.sc.pos += 1
		}
	}

	if p.node_scratch.len == mark {
		return nil
	}
	out, serr := arena.alloc_slice_clone_fast(p.a, scratch_slice(&p.node_scratch, mark))
	if serr != nil {
		emit_oom(p)
		return nil
	}
	return out
}

@(private = "file", require_results)
peek_open_tag_name :: proc "contextless" (s: ^Scanner) -> string #no_bounds_check {
	if s.pos + 1 >= s.end || s.src[s.pos] != '<' {
		return ""
	}
	i := s.pos + 1
	start := i
	for i < s.end && !is_tag_name_stop(s.src[i]) {
		i += 1
	}
	return s.src[start:i]
}

// =============================================================================
// Text, Comments, Doctype, Processing Instruction & CDATA
// =============================================================================

@(private = "file", require_results)
parse_text :: proc(p: ^Parser, consume_leading_lt: bool) -> Node {
	start := p.sc.pos
	if consume_leading_lt && p.sc.pos < p.sc.end && p.sc.src[p.sc.pos] == '<' {
		p.sc.pos += 1
	}

	for p.sc.pos < p.sc.end {
		stop := html.simd_find_text_stop_template(p.sc.src, p.sc.pos, p.sc.end)
		p.sc.pos = stop
		if p.sc.pos >= p.sc.end {
			break
		}
		c := p.sc.src[p.sc.pos]
		if c == '<' {
			// Stop only if `<` begins a tag, comment, doctype, PI, CDATA, or closing tag.
			if p.sc.pos + 1 < p.sc.end {
				nb := p.sc.src[p.sc.pos + 1]
				if html.is_ascii_alpha(nb) || nb == '/' || nb == '!' || nb == '?' || nb == '$' || nb == '_' || nb >= 0x80 {
					break
				}
			}
			p.sc.pos += 1
			continue
		}
		if c == '{' {
			break
		}
		// `'&'`, `'\r'`, or `'\x00'`: advance past and continue scanning text run.
		p.sc.pos += 1
	}

	raw := p.sc.src[start:p.sc.pos]
	decoded, had_entities, derr := html.decode_html_entities(raw, in_attr = false, allocator = p.alloc)
	if derr != .None {
		emit_oom(p)
		return nil
	}

	flags: Node_Flags
	if had_entities {
		flags += {.Has_Entities}
	}

	return alloc_node(p, Text{
		header = Node_Header{
			span  = sc_span(&p.sc, start, p.sc.pos),
			flags = flags,
		},
		raw   = raw,
		value = decoded,
	}, .Text)
}

@(private = "file", require_results)
parse_html_comment :: proc(p: ^Parser) -> Node {
	start := p.sc.pos
	p.sc.pos += 4 // skip `<!--`
	data_start := p.sc.pos
	data_end := p.sc.end
	closed := false

	for p.sc.pos < p.sc.end {
		p.sc.pos = html.simd_find_comment_dash(p.sc.src, p.sc.pos, p.sc.end)
		if p.sc.pos + 2 < p.sc.end && p.sc.src[p.sc.pos] == '-' && p.sc.src[p.sc.pos + 1] == '-' && p.sc.src[p.sc.pos + 2] == '>' {
			data_end = p.sc.pos
			p.sc.pos += 3
			closed = true
			break
		}
		if p.sc.pos < p.sc.end {
			p.sc.pos += 1
		}
	}

	flags: Node_Flags
	if !closed {
		flags += {.Unclosed}
		emit_error(p, DIAG_H_SVELTE_UNCLOSED_COMMENT, sc_span(&p.sc, start, p.sc.pos), "svelte.unclosed_comment", "unterminated HTML comment")
	}

	return alloc_node(p, Comment{
		header = Node_Header{
			span  = sc_span(&p.sc, start, p.sc.pos),
			flags = flags,
		},
		data_span = sc_span(&p.sc, data_start, data_end),
		data      = p.sc.src[data_start:data_end],
	}, .Comment)
}

@(private = "file", require_results)
parse_doctype_element :: proc(p: ^Parser) -> Node {
	start := p.sc.pos
	name_start := start + 1
	name_end := start + 9 // `!DOCTYPE`
	p.sc.pos = name_end
	for p.sc.pos < p.sc.end && p.sc.src[p.sc.pos] != '>' {
		p.sc.pos += 1
	}
	if p.sc.pos < p.sc.end {
		p.sc.pos += 1
	}
	raw_name := p.sc.src[name_start:name_end]
	return alloc_node(p, Element{
		header         = Node_Header{span = sc_span(&p.sc, start, p.sc.pos)},
		tag_name       = raw_name,
		lower_tag_name = "!doctype",
		open_span      = sc_span(&p.sc, start, p.sc.pos),
		open_name_span = sc_span(&p.sc, name_start, name_end),
		close_span     = sp.SPAN_NONE,
		close_name_span = sp.SPAN_NONE,
		body_span      = sp.SPAN_NONE,
		namespace      = .Html,
		tag_kind       = .Void,
	}, .Element)
}

@(private = "file", require_results)
parse_processing_instruction :: proc(p: ^Parser) -> Node {
	start := p.sc.pos
	p.sc.pos += 2 // skip `<?`
	data_start := p.sc.pos
	data_end := p.sc.end
	closed := false
	for p.sc.pos + 1 < p.sc.end {
		if p.sc.src[p.sc.pos] == '?' && p.sc.src[p.sc.pos + 1] == '>' {
			data_end = p.sc.pos
			p.sc.pos += 2
			closed = true
			break
		}
		p.sc.pos += 1
	}
	flags: Node_Flags
	if !closed {
		p.sc.pos = p.sc.end
		flags += {.Unclosed}
	}
	return alloc_node(p, Comment{
		header    = Node_Header{span = sc_span(&p.sc, start, p.sc.pos), flags = flags},
		data_span = sc_span(&p.sc, data_start, data_end),
		data      = p.sc.src[data_start:data_end],
	}, .Comment)
}

@(private = "file", require_results)
parse_cdata_text :: proc(p: ^Parser) -> Node {
	start := p.sc.pos
	p.sc.pos += 9 // skip `<![CDATA[`
	data_start := p.sc.pos
	data_end := p.sc.end
	for p.sc.pos < p.sc.end {
		p.sc.pos = html.simd_find_cdata_stop(p.sc.src, p.sc.pos, p.sc.end)
		if p.sc.pos + 2 < p.sc.end && p.sc.src[p.sc.pos] == ']' && p.sc.src[p.sc.pos + 1] == ']' && p.sc.src[p.sc.pos + 2] == '>' {
			data_end = p.sc.pos
			p.sc.pos += 3
			break
		}
		if p.sc.pos < p.sc.end {
			p.sc.pos += 1
		}
	}
	raw := p.sc.src[data_start:data_end]
	return alloc_node(p, Text{
		header = Node_Header{span = sc_span(&p.sc, start, p.sc.pos)},
		raw    = raw,
		value  = raw,
	}, .Text)
}

// =============================================================================
// Elements, Components, `<svelte:*>`, `<slot>`, Top-Level `<script>` & `<style>`
// =============================================================================

@(private = "file", require_results)
parse_element_or_special :: proc(p: ^Parser, depth: u32, ns: Namespace) -> Node {
	open_start := p.sc.pos
	p.sc.pos += 1 // skip `<`

	name_start := p.sc.pos
	for p.sc.pos < p.sc.end && !is_tag_name_stop(p.sc.src[p.sc.pos]) {
		p.sc.pos += 1
	}
	name_end := p.sc.pos
	tag_name := p.sc.src[name_start:name_end]
	open_name_span := sc_span(&p.sc, name_start, name_end)

	lower_name, lower_oom := ascii_lower_in_arena(p.a, tag_name)
	if lower_oom {
		emit_oom(p)
		return nil
	}

	// Top-level `<script>` and `<style>` blocks (depth == 0 and open_stack empty).
	is_top_level := depth == 0 && p.open_stack.len == 0
	if is_top_level && lower_name == "script" {
		parse_top_level_script(p, open_start, open_name_span)
		return nil
	}
	if is_top_level && lower_name == "style" {
		parse_top_level_style(p, open_start, open_name_span)
		return nil
	}

	// Parse attributes, directives, spreads, attachments & opening-tag JS comments.
	attrs, self_closing, open_unclosed := parse_tag_attrs(p, is_static_only = false)
	open_end := p.sc.pos
	open_span := sc_span(&p.sc, open_start, open_end)

	// 1. `<svelte:*>` special elements
	if svelte_kind, is_meta := classify_svelte_meta_tag(tag_name); is_meta {
		if svelte_kind == .Unknown {
			emit_error(
				p,
				DIAG_H_SVELTE_INVALID_META_TAG,
				open_name_span,
				"svelte.invalid_meta_tag",
				"unknown <svelte:*> special element",
				found = tag_name,
			)
		}

		// Extract `this={expr}` for `<svelte:element>` and `<svelte:component>`.
		tag_expr: js_ast.Expr
		tag_expr_span := sp.SPAN_NONE
		if svelte_kind == .Element || svelte_kind == .Component {
			for item in attrs {
				if attr, ok := item.(^Attribute); ok && attr != nil && attr.lower_name == "this" {
					if len(attr.parts) == 1 {
						if et, is_et := attr.parts[0].(^Expression_Tag); is_et && et != nil {
							tag_expr = et.expr
							tag_expr_span = et.expr_span
						}
					}
					break
				}
			}
		}

		node_flags: Node_Flags
		tag_kind := Tag_Kind.Normal
		children: []Node
		close_span := sp.SPAN_NONE
		close_name_span := sp.SPAN_NONE

		if self_closing {
			tag_kind = .Self_Closing
			node_flags += {.Self_Closing}
		} else if open_unclosed {
			tag_kind = .Unclosed
			node_flags += {.Unclosed}
		} else {
			if push_open(p, Open_Entry{
				kind       = .Svelte_Element,
				tag_name   = tag_name,
				lower_name = lower_name,
				namespace  = ns,
			}) {
				children = parse_fragment(p, depth + 1, ns)
				pop_open(p)
				matched_close, c_span, cn_span := try_consume_matching_close(p, Open_Entry{
					kind       = .Svelte_Element,
					tag_name   = tag_name,
					lower_name = lower_name,
				})
				if matched_close {
					close_span = c_span
					close_name_span = cn_span
				} else {
					tag_kind = .Unclosed
					node_flags += {.Unclosed}
					emit_error(p, DIAG_H_SVELTE_UNCLOSED_ELEMENT, open_span, "svelte.unclosed_element", "unclosed <svelte:*> element", expected = tag_name)
				}
			}
		}

		return alloc_node(p, Svelte_Element{
			header          = Node_Header{span = sc_span(&p.sc, open_start, p.sc.pos), flags = node_flags},
			element_kind    = svelte_kind,
			tag_name        = tag_name,
			open_span       = open_span,
			open_name_span  = open_name_span,
			close_span      = close_span,
			close_name_span = close_name_span,
			attrs           = attrs,
			children        = children,
			tag_expr        = tag_expr,
			tag_expr_span   = tag_expr_span,
			tag_kind        = tag_kind,
		}, .Svelte_Element)
	}

	// 2. Svelte Component (`<Widget>`, `<a.b.c>`, `<$store.Comp>`)
	if is_comp, is_member, is_store := classify_component_name(tag_name); is_comp {
		// Validate member expression dots in strict mode (`<Comp.>` or `<Comp..Sub>`).
		if is_member && !validate_member_name(tag_name) {
			emit_error(p, DIAG_H_SVELTE_INVALID_TAG_NAME, open_name_span, "svelte.invalid_component_name", "malformed component member name", found = tag_name)
		}

		name_parts := split_member_parts(p, tag_name)
		node_flags: Node_Flags
		tag_kind := Tag_Kind.Normal
		children: []Node
		close_span := sp.SPAN_NONE
		close_name_span := sp.SPAN_NONE

		if self_closing {
			tag_kind = .Self_Closing
			node_flags += {.Self_Closing}
		} else if open_unclosed {
			tag_kind = .Unclosed
			node_flags += {.Unclosed}
		} else {
			if push_open(p, Open_Entry{
				kind       = .Component,
				tag_name   = tag_name,
				lower_name = lower_name,
				namespace  = ns,
				is_comp    = true,
			}) {
				children = parse_fragment(p, depth + 1, ns)
				pop_open(p)
				matched_close, c_span, cn_span := try_consume_matching_close(p, Open_Entry{
					kind       = .Component,
					tag_name   = tag_name,
					lower_name = lower_name,
					is_comp    = true,
				})
				if matched_close {
					close_span = c_span
					close_name_span = cn_span
				} else {
					tag_kind = .Unclosed
					node_flags += {.Unclosed}
					emit_error(p, DIAG_H_SVELTE_UNCLOSED_ELEMENT, open_span, "svelte.unclosed_element", "unclosed component tag", expected = tag_name)
				}
			}
		}

		return alloc_node(p, Component{
			header          = Node_Header{span = sc_span(&p.sc, open_start, p.sc.pos), flags = node_flags},
			name            = tag_name,
			name_parts      = name_parts,
			open_span       = open_span,
			open_name_span  = open_name_span,
			close_span      = close_span,
			close_name_span = close_name_span,
			attrs           = attrs,
			children        = children,
			tag_kind        = tag_kind,
			is_member_expr  = is_member,
			is_store        = is_store,
		}, .Component)
	}

	// 3. Legacy `<slot>` vs Declarative Shadow DOM `<slot>` inside `<template shadowrootmode="...">`
	if lower_name == "slot" && p.dsd_depth == 0 {
		node_flags: Node_Flags
		tag_kind := Tag_Kind.Normal
		children: []Node
		close_span := sp.SPAN_NONE
		close_name_span := sp.SPAN_NONE

		if self_closing {
			tag_kind = .Self_Closing
			node_flags += {.Self_Closing}
		} else if open_unclosed {
			tag_kind = .Unclosed
			node_flags += {.Unclosed}
		} else {
			if push_open(p, Open_Entry{
				kind       = .Slot_Element,
				tag_name   = tag_name,
				lower_name = "slot",
				namespace  = ns,
			}) {
				children = parse_fragment(p, depth + 1, ns)
				pop_open(p)
				matched_close, c_span, cn_span := try_consume_matching_close(p, Open_Entry{
					kind       = .Slot_Element,
					tag_name   = tag_name,
					lower_name = "slot",
				})
				if matched_close {
					close_span = c_span
					close_name_span = cn_span
				} else {
					tag_kind = .Unclosed
					node_flags += {.Unclosed}
					emit_error(p, DIAG_H_SVELTE_UNCLOSED_ELEMENT, open_span, "svelte.unclosed_element", "unclosed <slot> element", expected = "slot")
				}
			}
		}

		return alloc_node(p, Slot_Element{
			header          = Node_Header{span = sc_span(&p.sc, open_start, p.sc.pos), flags = node_flags},
			open_span       = open_span,
			open_name_span  = open_name_span,
			close_span      = close_span,
			close_name_span = close_name_span,
			attrs           = attrs,
			children        = children,
			tag_kind        = tag_kind,
		}, .Slot_Element)
	}

	// 4. Regular HTML / SVG / MathML / Custom Element (including DSD `<slot>`)
	known := html.classify_known_tag(lower_name)
	elem_ns := ns
	child_ns := ns
	if known == .Svg {
		elem_ns = .Svg
		child_ns = .Svg
	} else if known == .Math {
		elem_ns = .MathML
		child_ns = .MathML
	} else if ns == .Svg && html.is_svg_html_integration_known(known) {
		child_ns = .Html
	} else if ns == .MathML {
		if html.is_mathml_text_integration_known(known) {
			child_ns = .Html
		} else if known == .Annotation_Xml && attrs_have_html_encoding(attrs) {
			child_ns = .Html
		}
	}

	is_dsd_template := lower_name == "template" && attrs_has_name(attrs, "shadowrootmode")
	node_flags: Node_Flags
	if elem_ns != .Html {
		node_flags += {.Foreign}
	}
	if lower_name == "slot" && p.dsd_depth > 0 {
		node_flags += {.Dsd_Slot}
	}

	tag_kind := Tag_Kind.Normal
	children: []Node
	close_span := sp.SPAN_NONE
	close_name_span := sp.SPAN_NONE
	body_span := sp.SPAN_NONE

	if elem_ns == .Html && is_svelte_void_element(lower_name) {
		tag_kind = .Void
		if self_closing {
			node_flags += {.Self_Closing}
		}
	} else if self_closing {
		tag_kind = .Self_Closing
		node_flags += {.Self_Closing}
	} else if open_unclosed {
		tag_kind = .Unclosed
		node_flags += {.Unclosed}
	} else if elem_ns == .Html && (lower_name == "textarea" || lower_name == "title") {
		// Svelte `<textarea>` / `<title>`: rawtext with `{expr}` interpolation until `</textarea>` / `</title>`.
		node_flags += {.Raw_Text}
		body_start := p.sc.pos
		children = parse_interpolated_rawtext(p, lower_name)
		body_end := p.sc.pos
		body_span = sc_span(&p.sc, body_start, body_end)
		matched_close, c_span, cn_span := try_consume_matching_close(p, Open_Entry{
			kind       = .Element,
			tag_name   = tag_name,
			lower_name = lower_name,
			known_tag  = known,
			namespace  = elem_ns,
		})
		if matched_close {
			close_span = c_span
			close_name_span = cn_span
		} else {
			tag_kind = .Unclosed
			node_flags += {.Unclosed}
			emit_error(p, DIAG_H_SVELTE_UNCLOSED_ELEMENT, open_span, "svelte.unclosed_element", "unclosed rawtext element", expected = tag_name)
		}
	} else if elem_ns == .Html && (lower_name == "script" || lower_name == "style" || lower_name == "xmp" || lower_name == "iframe" || lower_name == "noembed" || lower_name == "noframes") {
		// Nested rawtext elements (non-top-level `<script>`, `<style>`, etc.).
		node_flags += {.Raw_Text}
		body_start := p.sc.pos
		close_start, close_end, found := scan_rawtext_close_tag(p.sc.src, body_start, p.sc.end, lower_name)
		body_span = sc_span(&p.sc, body_start, close_start)
		if close_start > body_start {
			raw := p.sc.src[body_start:close_start]
			t_node := alloc_node(p, Text{
				header = Node_Header{span = body_span},
				raw    = raw,
				value  = raw,
			}, .Text)
			if t_node != nil {
				sl, serr := arena.alloc_slice_clone(p.a, []Node{t_node})
				if serr == nil {
					children = sl
				} else {
					emit_oom(p)
				}
			}
		}
		if found {
			p.sc.pos = close_end
			close_span = sc_span(&p.sc, close_start, close_end)
			close_name_span = sc_span(&p.sc, close_start + 2, close_start + 2 + len(lower_name))
		} else {
			p.sc.pos = p.sc.end
			tag_kind = .Unclosed
			node_flags += {.Unclosed}
			emit_error(p, DIAG_H_SVELTE_UNCLOSED_ELEMENT, open_span, "svelte.unclosed_element", "unclosed rawtext element", expected = tag_name)
		}
	} else {
		// Normal container element.
		if is_dsd_template {
			p.dsd_depth += 1
		}
		if push_open(p, Open_Entry{
			kind       = .Element,
			tag_name   = tag_name,
			lower_name = lower_name,
			known_tag  = known,
			namespace  = elem_ns,
		}) {
			body_start := p.sc.pos
			children = parse_fragment(p, depth + 1, child_ns)
			body_end := p.sc.pos
			body_span = sc_span(&p.sc, body_start, body_end)
			pop_open(p)

			matched_close, c_span, cn_span := try_consume_matching_close(p, Open_Entry{
				kind       = .Element,
				tag_name   = tag_name,
				lower_name = lower_name,
				known_tag  = known,
				namespace  = elem_ns,
			})
			if matched_close {
				close_span = c_span
				close_name_span = cn_span
			} else if elem_ns == .Html && can_implicitly_close_element(p, known) {
				tag_kind = .Implicitly_Closed
				node_flags += {.Implicit_Close}
			} else {
				tag_kind = .Unclosed
				node_flags += {.Unclosed}
				emit_error(p, DIAG_H_SVELTE_UNCLOSED_ELEMENT, open_span, "svelte.unclosed_element", "unclosed HTML element", expected = tag_name)
			}
		}
		if is_dsd_template {
			p.dsd_depth -= 1
		}
	}

	return alloc_node(p, Element{
		header          = Node_Header{span = sc_span(&p.sc, open_start, p.sc.pos), flags = node_flags},
		tag_name        = tag_name,
		lower_tag_name  = lower_name,
		open_span       = open_span,
		open_name_span  = open_name_span,
		close_span      = close_span,
		close_name_span = close_name_span,
		body_span       = body_span,
		attrs           = attrs,
		children        = children,
		namespace       = elem_ns,
		tag_kind        = tag_kind,
	}, .Element)
}

@(private = "file", require_results)
can_implicitly_close_element :: proc(p: ^Parser, open_known: html.Known_Tag) -> bool {
	if open_known == .Unknown {
		return false
	}
	if sc_at_eof(&p.sc) {
		return html.can_implicitly_close_at_eof_known(open_known)
	}
	if sc_starts_with(&p.sc, "</") {
		if close_raw, ok := peek_close_tag_name(&p.sc); ok {
			close_lower, oom := ascii_lower_in_arena(p.a, close_raw)
			if oom {
				emit_oom(p)
				return false
			}
			return html.can_implicitly_close_on_end_known(open_known, html.classify_known_tag(close_lower))
		}
		return false
	}
	if sc_peek(&p.sc) == '<' {
		next_tag := peek_open_tag_name(&p.sc)
		if len(next_tag) > 0 {
			next_lower, oom := ascii_lower_in_arena(p.a, next_tag)
			if oom {
				emit_oom(p)
				return false
			}
			return html.should_implicitly_close_on_start_known(open_known, html.classify_known_tag(next_lower))
		}
	}
	return false
}

@(private = "file", require_results)
try_consume_matching_close :: proc(p: ^Parser, open: Open_Entry) -> (matched: bool, close_span: sp.Span, close_name_span: sp.Span) {
	if !sc_starts_with(&p.sc, "</") {
		return false, sp.SPAN_NONE, sp.SPAN_NONE
	}
	close_raw, ok := peek_close_tag_name(&p.sc)
	if !ok {
		return false, sp.SPAN_NONE, sp.SPAN_NONE
	}
	if !tag_names_match(open, close_raw) {
		return false, sp.SPAN_NONE, sp.SPAN_NONE
	}

	c_start := p.sc.pos
	name_start := c_start + 2
	name_end := name_start + len(close_raw)
	p.sc.pos = name_end
	sc_skip_ws(&p.sc)
	if p.sc.pos < p.sc.end && p.sc.src[p.sc.pos] == '>' {
		p.sc.pos += 1
	} else {
		emit_error(p, DIAG_H_SVELTE_UNCLOSED_TAG, sc_span(&p.sc, c_start, p.sc.pos), "svelte.unclosed_end_tag", "expected '>' to close end tag")
	}
	return true, sc_span(&p.sc, c_start, p.sc.pos), sc_span(&p.sc, name_start, name_end)
}

@(private = "file")
consume_closing_tag :: proc(p: ^Parser) {
	if p.sc.pos + 2 <= p.sc.end {
		p.sc.pos += 2
	}
	for p.sc.pos < p.sc.end && p.sc.src[p.sc.pos] != '>' && p.sc.src[p.sc.pos] != '<' {
		p.sc.pos += 1
	}
	if p.sc.pos < p.sc.end && p.sc.src[p.sc.pos] == '>' {
		p.sc.pos += 1
	}
}

@(private = "file", require_results)
parse_interpolated_rawtext :: proc(p: ^Parser, lower_tag: string) -> []Node {
	mark := p.node_scratch.len
	defer scratch_truncate(&p.node_scratch, mark)
	tlen := len(lower_tag)

	for !sc_at_eof(&p.sc) && !p.oom_hit && !p.recovery_limit_emitted {
		// Stop before matching `</lower_tag\s*>`.
		if p.sc.pos + 2 + tlen <= p.sc.end && p.sc.src[p.sc.pos] == '<' && p.sc.src[p.sc.pos + 1] == '/' {
			if html.ascii_eq_ignore_case(p.sc.src[p.sc.pos + 2:p.sc.pos + 2 + tlen], lower_tag) {
				j := html.simd_skip_html_ws(p.sc.src, p.sc.pos + 2 + tlen, p.sc.end)
				if j < p.sc.end && p.sc.src[j] == '>' {
					break
				}
			}
		}

		if sc_peek(&p.sc) == '{' {
			// Blocks `{#` and special tags `{@` inside `<textarea>`/`<title>` are invalid.
			next := html.simd_skip_html_ws(p.sc.src, p.sc.pos + 1, p.sc.end)
			if next < p.sc.end && (p.sc.src[next] == '#' || p.sc.src[next] == '@' || p.sc.src[next] == ':') {
				bstart := p.sc.pos
				rbrace, found := find_matching_rbrace(p.sc.src, p.sc.pos + 1, p.sc.end)
				p.sc.pos = rbrace + 1 if found else p.sc.end
				emit_error(p, DIAG_H_SVELTE_BLOCK_IN_RAWTEXT, sc_span(&p.sc, bstart, p.sc.pos), "svelte.block_in_rawtext", "blocks and special tags are not allowed inside rawtext elements")
				if !append_node(p, &p.node_scratch, make_bogus(p, bstart, p.sc.pos, DIAG_H_SVELTE_BLOCK_IN_RAWTEXT)) {
					break
				}
				continue
			}
			expr_node := parse_expression_tag(p, p.sc.pos)
			if !append_node(p, &p.node_scratch, expr_node) {
				break
			}
			continue
		}

		// Scan text until `{` or `</lower_tag`.
		tstart := p.sc.pos
		for p.sc.pos < p.sc.end {
			b := p.sc.src[p.sc.pos]
			if b == '{' {
				break
			}
			if b == '<' && p.sc.pos + 2 + tlen <= p.sc.end && p.sc.src[p.sc.pos + 1] == '/' {
				if html.ascii_eq_ignore_case(p.sc.src[p.sc.pos + 2:p.sc.pos + 2 + tlen], lower_tag) {
					j := html.simd_skip_html_ws(p.sc.src, p.sc.pos + 2 + tlen, p.sc.end)
					if j < p.sc.end && p.sc.src[j] == '>' {
						break
					}
				}
			}
			p.sc.pos += 1
		}
		raw := p.sc.src[tstart:p.sc.pos]
		decoded, had_ent, derr := html.decode_html_entities(raw, in_attr = false, allocator = p.alloc)
		if derr != .None {
			emit_oom(p)
			break
		}
		flags: Node_Flags
		if had_ent {
			flags += {.Has_Entities}
		}
		tn := alloc_node(p, Text{
			header = Node_Header{span = sc_span(&p.sc, tstart, p.sc.pos), flags = flags},
			raw    = raw,
			value  = decoded,
		}, .Text)
		if !append_node(p, &p.node_scratch, tn) {
			break
		}
	}

	if p.node_scratch.len == mark {
		return nil
	}
	out, serr := arena.alloc_slice_clone_fast(p.a, scratch_slice(&p.node_scratch, mark))
	if serr != nil {
		emit_oom(p)
		return nil
	}
	return out
}

// =============================================================================
// Top-Level `<script>` & `<style>` Parsing
// =============================================================================

@(private = "file")
parse_top_level_script :: proc(p: ^Parser, open_start: int, open_name_span: sp.Span) {
	_ = open_name_span
	attrs, self_closing, open_unclosed := parse_tag_attrs(p, is_static_only = true)
	open_span := sc_span(&p.sc, open_start, p.sc.pos)

	ctx := Script_Context.Instance
	lang := ""
	is_ts := false
	generics_span := sp.SPAN_NONE

	for item in attrs {
		attr, ok := item.(^Attribute)
		if !ok || attr == nil {
			continue
		}
		switch attr.lower_name {
		case "module":
			ctx = .Module
			if attr.has_value {
				emit_error(p, DIAG_H_SVELTE_INVALID_SCRIPT_ATTR, attr.span, "svelte.invalid_script_attr", "`module` script attribute must be boolean")
			}
		case "context":
			if val, has_val := attr_static_text(attr); has_val && val == "module" {
				ctx = .Module
			} else {
				emit_error(p, DIAG_H_SVELTE_INVALID_SCRIPT_ATTR, attr.span, "svelte.invalid_script_attr", "only `context=\"module\"` is valid on <script>")
			}
		case "lang":
			if val, has_val := attr_static_text(attr); has_val {
				lang = val
				if html.ascii_eq_ignore_case(val, "ts") || html.ascii_eq_ignore_case(val, "typescript") {
					is_ts = true
					if !p.is_ts {
						p.is_ts = true
						p.js_sess = nil
					}
				}
			}
		case "generics":
			if attr.has_value && len(attr.parts) == 1 {
				if txt, is_txt := attr.parts[0].(^Text); is_txt && txt != nil {
					generics_span = txt.span
				}
			}
		case "server", "client", "worker", "test", "default":
			emit_error(p, DIAG_H_SVELTE_RESERVED_SCRIPT_ATTR, attr.name_span, "svelte.reserved_script_attr", "reserved <script> attribute name", found = attr.name)
		}
	}

	body_start := p.sc.pos
	body_end := body_start
	close_span := sp.SPAN_NONE
	node_flags: Node_Flags

	if self_closing {
		node_flags += {.Self_Closing}
	} else if open_unclosed {
		node_flags += {.Unclosed}
	} else {
		close_start, close_end, found := scan_rawtext_close_tag(p.sc.src, body_start, p.sc.end, "script")
		body_end = close_start
		if found {
			p.sc.pos = close_end
			close_span = sc_span(&p.sc, close_start, close_end)
		} else {
			p.sc.pos = p.sc.end
			node_flags += {.Unclosed}
			emit_error(p, DIAG_H_SVELTE_UNCLOSED_ELEMENT, open_span, "svelte.unclosed_script", "unclosed <script> tag", expected = "</script>")
		}
	}

	body_span := sc_span(&p.sc, body_start, body_end)

	// Parse `generics="..."` type parameter list via Phase 0 hook.
	generics_decl: ^js_ast.Ts_Type_Parameter_Declaration
	if generics_span != sp.SPAN_NONE && !sp.is_empty(generics_span) && !p.oom_hit {
		g_bag_before := len(p.bag.items) if p.bag != nil else 0
		gres := js_parser.parse_ts_type_params_section(p.a, p.host_sf, generics_span, active_bag(p), js_parse_opts(p))
		check_js_oom(p, gres.has_fatal_error, g_bag_before, gres.type_params == nil)
		generics_decl = gres.type_params
		if gres.has_errors && !p.opts.loose {
			p.has_errors = true
		}
	}

	// Parse script body via mimir:parser.parse_section with exact host spans.
	parse_res: js_parser.Parse_Result
	parsed := false
	if p.opts.parse_scripts && !p.oom_hit {
		s_bag_before := len(p.bag.items) if p.bag != nil else 0
		sec_desc := source.descriptor_ts(.Module) if is_ts else source.descriptor_js(.Module)
		sec_desc.host = .Svelte
		sec_desc.extension = .Svelte
		sec_desc.features += {.Embedded_Script, .Svelte_Runes}
		parse_res = js_parser.parse_section(p.a, p.host_sf, body_span, sec_desc, active_bag(p), js_parser.Parse_Options{
			recovery_mode = .Sync_Statements if p.opts.loose else .Fail_Fast,
		})
		check_js_oom(p, parse_res.has_fatal_error, s_bag_before, parse_res.program == nil)
		parsed = true
		if parse_res.has_errors && !p.opts.loose {
			p.has_errors = true
		}
	}

	blk := alloc_node(p, Script_Block{
		header         = Node_Header{span = sc_span(&p.sc, open_start, p.sc.pos), flags = node_flags},
		open_span      = open_span,
		close_span     = close_span,
		attrs          = attrs,
		script_context = ctx,
		is_ts          = is_ts,
		lang          = lang,
		generics_span = generics_span,
		generics      = generics_decl,
		body_span     = body_span,
		parse         = parse_res,
		parsed        = parsed,
	}, .Script_Block)
	if blk == nil {
		return
	}

	if ctx == .Module {
		if p.doc.module_script == nil {
			p.doc.module_script = blk
		} else {
			emit_error(p, DIAG_H_SVELTE_DUPLICATE_SCRIPT, open_span, "svelte.duplicate_script", "a component can only have one <script module>")
			if _, aerr := append(&p.extra_scripts, blk); aerr != nil {
				emit_oom(p)
			}
		}
	} else {
		if p.doc.instance_script == nil {
			p.doc.instance_script = blk
		} else {
			emit_error(p, DIAG_H_SVELTE_DUPLICATE_SCRIPT, open_span, "svelte.duplicate_script", "a component can only have one instance <script>")
			if _, aerr := append(&p.extra_scripts, blk); aerr != nil {
				emit_oom(p)
			}
		}
	}
}

@(private = "file")
parse_top_level_style :: proc(p: ^Parser, open_start: int, open_name_span: sp.Span) {
	_ = open_name_span
	attrs, self_closing, open_unclosed := parse_tag_attrs(p, is_static_only = true)
	open_span := sc_span(&p.sc, open_start, p.sc.pos)

	lang := ""
	for item in attrs {
		if attr, ok := item.(^Attribute); ok && attr != nil && attr.lower_name == "lang" {
			if val, has_val := attr_static_text(attr); has_val {
				lang = val
			}
			break
		}
	}

	body_start := p.sc.pos
	body_end := body_start
	close_span := sp.SPAN_NONE
	node_flags: Node_Flags

	if self_closing {
		node_flags += {.Self_Closing}
	} else if open_unclosed {
		node_flags += {.Unclosed}
	} else {
		close_start, close_end, found := scan_style_close_tag(p.sc.src, body_start, p.sc.end)
		body_end = close_start
		if found {
			p.sc.pos = close_end
			close_span = sc_span(&p.sc, close_start, close_end)
		} else {
			p.sc.pos = p.sc.end
			node_flags += {.Unclosed}
			emit_error(p, DIAG_H_SVELTE_UNCLOSED_ELEMENT, open_span, "svelte.unclosed_style", "unclosed <style> tag", expected = "</style>")
		}
	}

	body_span := sc_span(&p.sc, body_start, body_end)

	css_res: css_parser.Parse_Result
	parsed := false
	is_plain_css := len(lang) == 0 || html.ascii_eq_ignore_case(lang, "css")
	if p.opts.parse_styles && is_plain_css && !p.oom_hit {
		css_opts := css_parser.Css_Parse_Options{
			source_opts = css_syntax.Css_Source_Options{
				embedding = .Embedded_Style,
				dialects  = {.Svelte_Compat},
			},
			host_stop_tag = "</style>",
		}
		css_res = css_parser.parse_section(p.a, p.host_sf, body_span, active_bag(p), css_opts)
		parsed = true
		if css_res.oom_hit {
			emit_oom(p)
		} else if css_res.has_errors && !p.opts.loose {
			p.has_errors = true
		}
	}

	blk := alloc_node(p, Style_Block{
		header     = Node_Header{span = sc_span(&p.sc, open_start, p.sc.pos), flags = node_flags},
		open_span  = open_span,
		close_span = close_span,
		attrs      = attrs,
		lang       = lang,
		body_span  = body_span,
		parse      = css_res,
		parsed     = parsed,
	}, .Style_Block)
	if blk == nil {
		return
	}

	if p.doc.style == nil {
		p.doc.style = blk
	} else {
		emit_error(p, DIAG_H_SVELTE_DUPLICATE_STYLE, open_span, "svelte.duplicate_style", "a component can only have one top-level <style>")
		if _, aerr := append(&p.extra_styles, blk); aerr != nil {
			emit_oom(p)
		}
	}
}

// =============================================================================
// Opening-Tag Attribute, Directive, Spread, Attachment & JS Comment Parser
// =============================================================================

@(private = "file", require_results)
parse_tag_attrs :: proc(p: ^Parser, is_static_only: bool) -> (attrs: []Attr_Item, self_closing: bool, unclosed: bool) {
	// Zero-attribute fast-exit before touching `Seen_Attrs` or `p.attr_scratch`.
	if !sc_at_eof(&p.sc) {
		b0 := sc_peek(&p.sc)
		if b0 == '>' {
			p.sc.pos += 1
			return nil, false, false
		}
		if b0 == '/' && sc_peek(&p.sc, 1) == '>' {
			p.sc.pos += 2
			return nil, true, false
		}
	}

	mark := p.attr_scratch.len
	defer scratch_truncate(&p.attr_scratch, mark)

	seen_attrs: Seen_Attrs = ---
	seen_attrs.overflow = nil
	seen_attrs.inline_len = 0

	for !sc_at_eof(&p.sc) && !p.oom_hit && !p.recovery_limit_emitted {
		loop_start := p.sc.pos
		unterm, c_start := sc_skip_tag_ws_and_comments(&p.sc)
		if unterm {
			emit_error(p, DIAG_H_SVELTE_UNTERMINATED_TAG_COMMENT, sc_span(&p.sc, c_start, p.sc.pos), "svelte.unterminated_tag_comment", "unterminated /* */ comment inside opening tag")
			unclosed = true
			break
		}
		if sc_at_eof(&p.sc) {
			emit_error(p, DIAG_H_SVELTE_UNCLOSED_TAG, sc_span(&p.sc, p.sc.pos, p.sc.pos), "svelte.unclosed_tag", "unexpected EOF inside opening tag")
			unclosed = true
			break
		}

		b := sc_peek(&p.sc)
		if b == '>' {
			p.sc.pos += 1
			break
		}
		if b == '/' && sc_peek(&p.sc, 1) == '>' {
			p.sc.pos += 2
			self_closing = true
			break
		}

		// HTML comment `<!-- ... -->` inside an opening tag is invalid in Svelte.
		if sc_starts_with(&p.sc, "<!--") {
			cstart := p.sc.pos
			p.sc.pos += 4
			closed := false
			for p.sc.pos + 2 < p.sc.end {
				if p.sc.src[p.sc.pos] == '-' && p.sc.src[p.sc.pos + 1] == '-' && p.sc.src[p.sc.pos + 2] == '>' {
					p.sc.pos += 3
					closed = true
					break
				}
				p.sc.pos += 1
			}
			if !closed {
				p.sc.pos = p.sc.end
			}
			emit_error(p, DIAG_H_SVELTE_HTML_COMMENT_IN_TAG, sc_span(&p.sc, cstart, p.sc.pos), "svelte.html_comment_in_tag", "HTML comments are not allowed inside opening tags; use // or /* */ instead")
			continue
		}

		// Unclosed opening tag encountering a new `<` or block tag `{#` / `{/` / `{:`.
		if b == '<' {
			emit_error(p, DIAG_H_SVELTE_UNCLOSED_TAG, sc_span(&p.sc, p.sc.pos, p.sc.pos), "svelte.unclosed_tag", "expected '>' before next tag")
			unclosed = true
			break
		}
		if b == '{' {
			if _, is_cl := peek_block_clause(&p.sc); is_cl {
				emit_error(p, DIAG_H_SVELTE_UNCLOSED_TAG, sc_span(&p.sc, p.sc.pos, p.sc.pos), "svelte.unclosed_tag", "expected '>' before block clause")
				unclosed = true
				break
			}
			if _, is_bc := peek_block_close(&p.sc); is_bc {
				emit_error(p, DIAG_H_SVELTE_UNCLOSED_TAG, sc_span(&p.sc, p.sc.pos, p.sc.pos), "svelte.unclosed_tag", "expected '>' before block close")
				unclosed = true
				break
			}
			after_ws := html.simd_skip_html_ws(p.sc.src, p.sc.pos + 1, p.sc.end)
			if after_ws < p.sc.end && p.sc.src[after_ws] == '#' {
				emit_error(p, DIAG_H_SVELTE_UNCLOSED_TAG, sc_span(&p.sc, p.sc.pos, p.sc.pos), "svelte.unclosed_tag", "expected '>' before block tag")
				unclosed = true
				break
			}

			if is_static_only {
				emit_error(p, DIAG_H_SVELTE_INVALID_SCRIPT_ATTR, sc_span(&p.sc, p.sc.pos, p.sc.pos + 1), "svelte.invalid_static_attr", "dynamic attributes are not allowed on top-level <script>/<style>")
				rbrace, found := recover_to_rbrace_or_stop(p.sc.src, p.sc.pos + 1, p.sc.end, in_tag = true)
				p.sc.pos = rbrace + 1 if found else rbrace
				continue
			}

			item := parse_curly_attr_item(p, &seen_attrs)
			if item != nil {
				if !scratch_push(p, &p.attr_scratch, item) {
					break
				}
			}
			continue
		}

		// Unexpected lone `/`, stray punctuation, or NUL byte inside opening tag.
		if b == '/' || b == '=' || b == '"' || b == '\'' || b == '}' || b == 0 {
			bad_span := sc_span(&p.sc, p.sc.pos, p.sc.pos + 1)
			if !check_recovery(p, bad_span) {
				unclosed = true
				p.sc.pos = p.sc.end
				break
			}
			emit_error(p, DIAG_H_SVELTE_INVALID_ATTR_NAME, bad_span, "svelte.invalid_attr_name", "unexpected character in attribute list")
			p.sc.pos += 1
			continue
		}

		item := parse_named_attr_or_directive(p, is_static_only, &seen_attrs)
		if item != nil {
			if !scratch_push(p, &p.attr_scratch, item) {
				break
			}
		}

		// Forward-progress guarantee.
		if p.sc.pos <= loop_start && !sc_at_eof(&p.sc) {
			p.sc.pos += 1
		}
	}

	if p.attr_scratch.len == mark {
		return nil, self_closing, unclosed
	}
	out, serr := arena.alloc_slice_clone_fast(p.a, scratch_slice(&p.attr_scratch, mark))
	if serr != nil {
		emit_oom(p)
		return nil, self_closing, unclosed
	}
	return out, self_closing, unclosed
}

// Parse `{...spread}`, `{@attach expr}`, or `{prop}` shorthand inside an opening tag.
@(private = "file", require_results)
parse_curly_attr_item :: proc(p: ^Parser, seen_attrs: ^Seen_Attrs) -> Attr_Item {
	start := p.sc.pos
	p.sc.pos += 1 // skip `{`
	sc_skip_ws(&p.sc)

	// 1. `{...spread}`
	if sc_starts_with(&p.sc, "...") {
		p.sc.pos += 3
		sc_skip_ws(&p.sc)
		if sc_at_eof(&p.sc) || sc_peek(&p.sc) == '}' {
			if sc_peek(&p.sc) == '}' {
				p.sc.pos += 1
			}
			emit_error(p, DIAG_H_SVELTE_INVALID_SPREAD, sc_span(&p.sc, start, p.sc.pos), "svelte.invalid_spread", "expected expression after '...' in spread attribute")
			return alloc_struct(p, Spread_Attr{
				span      = sc_span(&p.sc, start, p.sc.pos),
				expr_span = sp.SPAN_NONE,
			})
		}
		expr, expr_span, ok := parse_embedded_expr(p, allow_sequence = true, in_tag = true)
		if !ok {
			emit_error(p, DIAG_H_SVELTE_INVALID_SPREAD, sc_span(&p.sc, start, p.sc.pos), "svelte.invalid_spread", "malformed spread attribute expression")
		}
		return alloc_struct(p, Spread_Attr{
			span      = sc_span(&p.sc, start, p.sc.pos),
			expr_span = expr_span,
			expr      = expr,
		})
	}

	// 2. `{@attach expr}` (Svelte 5.29+)
	if sc_peek(&p.sc) == '@' {
		p.sc.pos += 1
		if !match_keyword_boundary(p.sc.src, p.sc.pos, "attach") {
			rbrace, found := recover_to_rbrace_or_stop(p.sc.src, p.sc.pos, p.sc.end, in_tag = true)
			p.sc.pos = rbrace + 1 if found else rbrace
			emit_error(p, DIAG_H_SVELTE_INVALID_ATTACH, sc_span(&p.sc, start, p.sc.pos), "svelte.invalid_attach", "only {@attach ...} is valid inside an opening tag")
			return nil
		}
		p.sc.pos += len("attach")
		sc_skip_ws(&p.sc)
		if sc_at_eof(&p.sc) || sc_peek(&p.sc) == '}' || sc_peek(&p.sc) == '>' {
			if sc_peek(&p.sc) == '}' {
				p.sc.pos += 1
			}
			emit_error(p, DIAG_H_SVELTE_INVALID_ATTACH, sc_span(&p.sc, start, p.sc.pos), "svelte.invalid_attach", "expected expression in {@attach ...}")
			return alloc_node(p, Attach_Tag{
				header    = Node_Header{span = sc_span(&p.sc, start, p.sc.pos)},
				expr_span = sp.SPAN_NONE,
			}, .Attach_Tag)
		}
		expr, expr_span, ok := parse_embedded_expr(p, allow_sequence = true, in_tag = true)
		if !ok {
			emit_error(p, DIAG_H_SVELTE_INVALID_ATTACH, sc_span(&p.sc, start, p.sc.pos), "svelte.invalid_attach", "malformed {@attach ...} expression")
		}
		return alloc_node(p, Attach_Tag{
			header    = Node_Header{span = sc_span(&p.sc, start, p.sc.pos)},
			expr_span = expr_span,
			expr      = expr,
		}, .Attach_Tag)
	}

	// 3. `{prop}` attribute shorthand (or empty `{}` in loose mode).
	if sc_peek(&p.sc) == '}' {
		p.sc.pos += 1
		emit_error(p, DIAG_H_SVELTE_INVALID_SHORTHAND, sc_span(&p.sc, start, p.sc.pos), "svelte.empty_shorthand", "empty {} shorthand attribute")
		return alloc_struct(p, Attribute{
			span         = sc_span(&p.sc, start, p.sc.pos),
			name_span    = sc_span(&p.sc, start, p.sc.pos),
			value_span   = sp.SPAN_NONE,
			is_shorthand = true,
		})
	}

	name_start := p.sc.pos
	expr, expr_span, ok := parse_embedded_expr(p, allow_sequence = false, in_tag = true)
	if !ok {
		emit_error(p, DIAG_H_SVELTE_INVALID_SHORTHAND, sc_span(&p.sc, start, p.sc.pos), "svelte.invalid_shorthand", "expected identifier in shorthand attribute")
	}
	name := ""
	name_span := expr_span
	if id_ref, is_id := expr.(^js_ast.Ident_Ref); is_id && id_ref != nil {
		name = id_ref.name
		name_span = id_ref.span
	} else if name_start < p.sc.pos {
		// Fallback raw slice before `}`
		hi := p.sc.pos - 1 if (p.sc.pos > name_start && p.sc.src[p.sc.pos - 1] == '}') else p.sc.pos
		name = trim_ascii_ws(p.sc.src[name_start:hi])
	}
	lower_name, oom := ascii_lower_in_arena(p.a, name)
	if oom {
		emit_oom(p)
		return nil
	}

	is_dup := mark_attr_seen(p, seen_attrs, lower_name)
	if is_dup && len(lower_name) > 0 {
		emit_error(p, DIAG_H_SVELTE_DUPLICATE_ATTR, name_span, "svelte.duplicate_attr", "duplicate attribute", found = name)
	}

	et := alloc_node(p, Expression_Tag{
		header    = Node_Header{span = sc_span(&p.sc, start, p.sc.pos)},
		expr_span = expr_span,
		expr      = expr,
	}, .Expression_Tag)

	parts: []Attribute_Part
	if et != nil {
		sl, serr := arena.alloc_slice_clone(p.a, []Attribute_Part{et})
		if serr == nil {
			parts = sl
		} else {
			emit_oom(p)
		}
	}

	return alloc_struct(p, Attribute{
		span         = sc_span(&p.sc, start, p.sc.pos),
		name_span    = name_span,
		value_span   = sc_span(&p.sc, start, p.sc.pos),
		name         = name,
		lower_name   = lower_name,
		parts        = parts,
		quote        = .None,
		has_value    = true,
		is_shorthand = true,
		is_duplicate = is_dup,
	})
}

@(private = "file", require_results)
parse_named_attr_or_directive :: proc(
	p: ^Parser,
	is_static_only: bool,
	seen_attrs: ^Seen_Attrs,
) -> Attr_Item {
	start := p.sc.pos
	for p.sc.pos < p.sc.end && !is_attr_name_stop(p.sc.src[p.sc.pos]) {
		p.sc.pos += 1
	}
	name_end := p.sc.pos
	raw_name := p.sc.src[start:name_end]
	name_span := sc_span(&p.sc, start, name_end)

	// Check for Svelte directive (`prefix:name[|mod]*`).
	if !is_static_only {
		colon_idx := find_byte(raw_name, ':')
		if colon_idx > 0 {
			prefix := raw_name[:colon_idx]
			if dir_kind, is_dir := classify_directive_prefix(prefix); is_dir {
				return parse_directive(p, start, raw_name, colon_idx, dir_kind, seen_attrs)
			}
		}
	}

	// Regular attribute.
	lower_name, oom := ascii_lower_in_arena(p.a, raw_name)
	if oom {
		emit_oom(p)
		return nil
	}

	is_dup := mark_attr_seen(p, seen_attrs, lower_name)
	if is_dup && !is_static_only {
		emit_error(p, DIAG_H_SVELTE_DUPLICATE_ATTR, name_span, "svelte.duplicate_attr", "duplicate attribute", found = raw_name)
	}

	if unterm_pre, c_pre := sc_skip_tag_ws_and_comments(&p.sc); unterm_pre {
		emit_error(p, DIAG_H_SVELTE_UNTERMINATED_TAG_COMMENT, sc_span(&p.sc, c_pre, p.sc.pos), "svelte.unterminated_tag_comment", "unterminated /* */ comment inside opening tag")
		return alloc_struct(p, Attribute{
			span         = sc_span(&p.sc, start, name_end),
			name_span    = name_span,
			value_span   = sp.SPAN_NONE,
			name         = raw_name,
			lower_name   = lower_name,
			quote        = .None,
			has_value    = false,
			is_duplicate = is_dup,
		})
	}
	if sc_at_eof(&p.sc) || sc_peek(&p.sc) != '=' {
		return alloc_struct(p, Attribute{
			span         = sc_span(&p.sc, start, name_end),
			name_span    = name_span,
			value_span   = sp.SPAN_NONE,
			name         = raw_name,
			lower_name   = lower_name,
			quote        = .None,
			has_value    = false,
			is_duplicate = is_dup,
		})
	}

	// Consume `=` and value.
	p.sc.pos += 1
	if unterm_post, c_post := sc_skip_tag_ws_and_comments(&p.sc); unterm_post {
		emit_error(p, DIAG_H_SVELTE_UNTERMINATED_TAG_COMMENT, sc_span(&p.sc, c_post, p.sc.pos), "svelte.unterminated_tag_comment", "unterminated /* */ comment inside opening tag")
		return alloc_struct(p, Attribute{
			span         = sc_span(&p.sc, start, p.sc.pos),
			name_span    = name_span,
			value_span   = sp.SPAN_NONE,
			name         = raw_name,
			lower_name   = lower_name,
			quote        = .None,
			has_value    = false,
			is_duplicate = is_dup,
		})
	}

	if sc_at_eof(&p.sc) || sc_peek(&p.sc) == '>' {
		emit_error(p, DIAG_H_SVELTE_MISSING_ATTR_VALUE, sc_span(&p.sc, start, p.sc.pos), "svelte.missing_attr_value", "expected attribute value after '='")
		return alloc_struct(p, Attribute{
			span         = sc_span(&p.sc, start, p.sc.pos),
			name_span    = name_span,
			value_span   = sp.SPAN_NONE,
			name         = raw_name,
			lower_name   = lower_name,
			quote        = .None,
			has_value    = false,
			is_duplicate = is_dup,
		})
	}

	parts, quote, val_span, has_entities, needs_clsx := parse_attr_value(p, lower_name, is_static_only)

	// Parse static inline `style="..."` via mimir_css:parser.
	inline_css: css_parser.Parse_Result
	has_inline_css := false
	if !is_static_only && p.opts.parse_inline_styles && lower_name == "style" && len(parts) == 1 && !p.oom_hit {
		if txt, is_txt := parts[0].(^Text); is_txt && txt != nil && !sp.is_empty(txt.span) {
			inline_opts := css_parser.Css_Parse_Options{
				source_opts = css_syntax.Css_Source_Options{
					embedding = .Inline_Declarations,
					dialects  = {.Html_Quote_Entities},
				},
				skip_comments = true,
			}
			inline_css = css_parser.parse_section(p.a, p.host_sf, txt.span, active_bag(p), inline_opts)
			has_inline_css = true
			if inline_css.oom_hit {
				emit_oom(p)
			} else if inline_css.has_errors && !p.opts.loose {
				p.has_errors = true
			}
		}
	}

	return alloc_struct(p, Attribute{
		span           = sc_span(&p.sc, start, p.sc.pos),
		name_span      = name_span,
		value_span     = val_span,
		name           = raw_name,
		lower_name     = lower_name,
		parts          = parts,
		inline_style   = inline_css,
		quote          = quote,
		has_value      = true,
		needs_clsx     = needs_clsx,
		has_inline_css = has_inline_css,
		has_entities   = has_entities,
		is_duplicate   = is_dup,
	})
}

@(private = "file", require_results)
parse_directive :: proc(
	p: ^Parser,
	start: int,
	raw_name: string,
	colon_idx: int,
	kind: Directive_Kind,
	seen_attrs: ^Seen_Attrs,
) -> ^Directive {
	rest := raw_name[colon_idx + 1:]
	rest_start := start + colon_idx + 1

	// Split `name|mod1|mod2`.
	pipe_idx := find_byte(rest, '|')
	dir_name := rest[:pipe_idx] if pipe_idx >= 0 else rest
	dir_name_end := rest_start + len(dir_name)
	dir_name_span := sc_span(&p.sc, rest_start, dir_name_end)

	// Validate directive name.
	if len(dir_name) == 0 {
		emit_error(p, DIAG_H_SVELTE_MISSING_DIRECTIVE_NAME, sc_span(&p.sc, start, start + len(raw_name)), "svelte.missing_directive_name", "expected directive name after ':'")
	} else if dir_name[0] == ':' {
		emit_error(p, DIAG_H_SVELTE_INVALID_DIRECTIVE, dir_name_span, "svelte.invalid_directive", "unexpected ':' in directive name", found = dir_name)
	} else if kind != .Style && !validate_directive_name(dir_name) {
		emit_error(p, DIAG_H_SVELTE_INVALID_DIRECTIVE, dir_name_span, "svelte.invalid_directive", "malformed directive member expression", found = dir_name)
	}

	// Parse modifiers if any `|mod`.
	mods: [dynamic]Directive_Modifier
	mods.allocator = p.alloc
	if pipe_idx >= 0 {
		cur := pipe_idx + 1
		for {
			next_pipe := find_byte_from(rest, '|', cur)
			seg_end := next_pipe if next_pipe >= 0 else len(rest)
			mod_name := rest[cur:seg_end]
			mod_span := sc_span(&p.sc, rest_start + cur, rest_start + seg_end)
			if len(mod_name) == 0 {
				emit_error(p, DIAG_H_SVELTE_INVALID_DIRECTIVE_MOD, mod_span, "svelte.empty_directive_modifier", "empty directive modifier after '|'")
			} else {
				if _, aerr := append(&mods, Directive_Modifier{span = mod_span, name = mod_name}); aerr != nil {
					emit_oom(p)
					break
				}
			}
			if next_pipe < 0 {
				break
			}
			cur = next_pipe + 1
		}
	}

	// Duplicate collision check: `bind:x` shares namespace with regular attribute `x` (except `this`).
	if kind == .Bind && len(dir_name) > 0 && dir_name != "this" {
		lower_d, oom := ascii_lower_in_arena(p.a, dir_name)
		if oom {
			emit_oom(p)
		} else if mark_attr_seen(p, seen_attrs, lower_d) {
			emit_error(p, DIAG_H_SVELTE_DUPLICATE_ATTR, dir_name_span, "svelte.duplicate_bind", "attribute collides with bind: directive", found = dir_name)
		}
	}

	if unterm_pre, c_pre := sc_skip_tag_ws_and_comments(&p.sc); unterm_pre {
		emit_error(p, DIAG_H_SVELTE_UNTERMINATED_TAG_COMMENT, sc_span(&p.sc, c_pre, p.sc.pos), "svelte.unterminated_tag_comment", "unterminated /* */ comment inside opening tag")
		return alloc_struct(p, Directive{
			span         = sc_span(&p.sc, start, start + len(raw_name)),
			name_span    = dir_name_span,
			expr_span    = sp.SPAN_NONE,
			kind         = kind,
			name         = dir_name,
			modifiers    = mods[:] if len(mods) > 0 else nil,
			has_value    = false,
			is_shorthand = true,
		})
	}
	if sc_at_eof(&p.sc) || sc_peek(&p.sc) != '=' {
		return alloc_struct(p, Directive{
			span         = sc_span(&p.sc, start, start + len(raw_name)),
			name_span    = dir_name_span,
			expr_span    = sp.SPAN_NONE,
			kind         = kind,
			name         = dir_name,
			modifiers    = mods[:] if len(mods) > 0 else nil,
			has_value    = false,
			is_shorthand = true,
		})
	}

	// Consume `=` and directive value.
	p.sc.pos += 1
	if unterm_post, c_post := sc_skip_tag_ws_and_comments(&p.sc); unterm_post {
		emit_error(p, DIAG_H_SVELTE_UNTERMINATED_TAG_COMMENT, sc_span(&p.sc, c_post, p.sc.pos), "svelte.unterminated_tag_comment", "unterminated /* */ comment inside opening tag")
		return alloc_struct(p, Directive{
			span         = sc_span(&p.sc, start, p.sc.pos),
			name_span    = dir_name_span,
			expr_span    = sp.SPAN_NONE,
			kind         = kind,
			name         = dir_name,
			modifiers    = mods[:] if len(mods) > 0 else nil,
			has_value    = true,
			is_shorthand = false,
		})
	}

	expr: js_ast.Expr
	expr_span := sp.SPAN_NONE
	parts: []Attribute_Part

	if kind == .Style && sc_peek(&p.sc) != '{' {
		val_parts, _, vspan, _, _ := parse_attr_value(p, "style", is_static_only = false)
		parts = val_parts
		expr_span = vspan
	} else if sc_peek(&p.sc) == '{' {
		p.sc.pos += 1 // skip `{`
		sc_skip_ws(&p.sc)
		if sc_at_eof(&p.sc) || sc_peek(&p.sc) == '}' || sc_peek(&p.sc) == '>' {
			if sc_peek(&p.sc) == '}' {
				p.sc.pos += 1
			}
			emit_error(p, DIAG_H_SVELTE_INVALID_DIRECTIVE_VALUE, sc_span(&p.sc, start, p.sc.pos), "svelte.invalid_directive_value", "expected expression in directive value")
		} else {
			e, es, ok := parse_embedded_expr(p, allow_sequence = true, in_tag = true)
			expr = e
			expr_span = es
			if !ok {
				emit_error(p, DIAG_H_SVELTE_INVALID_DIRECTIVE_VALUE, sc_span(&p.sc, start, p.sc.pos), "svelte.invalid_directive_value", "malformed directive expression")
			}
		}
	} else if sc_peek(&p.sc) == '"' || sc_peek(&p.sc) == '\'' {
		// Quoted directive value (e.g. legacy `bind:value="{x}"` or `on:click="{fn}"`).
		val_parts, _, vspan, _, _ := parse_attr_value(p, "", is_static_only = false)
		parts = val_parts
		expr_span = vspan
		if len(parts) == 1 {
			if et, is_et := parts[0].(^Expression_Tag); is_et && et != nil {
				expr = et.expr
				expr_span = et.expr_span
			}
		}
	} else {
		emit_error(p, DIAG_H_SVELTE_INVALID_DIRECTIVE_VALUE, sc_span(&p.sc, start, p.sc.pos), "svelte.invalid_directive_value", "expected '{expr}' for directive value")
	}

	return alloc_struct(p, Directive{
		span         = sc_span(&p.sc, start, p.sc.pos),
		name_span    = dir_name_span,
		expr_span    = expr_span,
		kind         = kind,
		name         = dir_name,
		modifiers    = mods[:] if len(mods) > 0 else nil,
		expr         = expr,
		parts        = parts,
		has_value    = true,
		is_shorthand = false,
	})
}

@(private = "file", require_results)
parse_attr_value :: proc(
	p: ^Parser,
	lower_attr_name: string,
	is_static_only: bool,
) -> (
	parts: []Attribute_Part,
	quote: Quote_Kind,
	val_span: sp.Span,
	has_entities: bool,
	needs_clsx: bool,
) {
	b := sc_peek(&p.sc)

	// 1. Unquoted single expression `attr={expr}`
	if b == '{' && !is_static_only {
		vstart := p.sc.pos
		p.sc.pos += 1
		sc_skip_ws(&p.sc)
		if sc_at_eof(&p.sc) || sc_peek(&p.sc) == '}' {
			if sc_peek(&p.sc) == '}' {
				p.sc.pos += 1
			}
			emit_error(p, DIAG_H_SVELTE_EMPTY_EXPRESSION, sc_span(&p.sc, vstart, p.sc.pos), "svelte.empty_expression", "attribute expression cannot be empty")
			et := alloc_node(p, Expression_Tag{
				header    = Node_Header{span = sc_span(&p.sc, vstart, p.sc.pos)},
				expr_span = sp.SPAN_NONE,
			}, .Expression_Tag)
			if et != nil {
				sl, serr := arena.alloc_slice_clone(p.a, []Attribute_Part{et})
				if serr == nil {
					parts = sl
				} else {
					emit_oom(p)
				}
			}
			return parts, .None, sc_span(&p.sc, vstart, p.sc.pos), false, false
		}

		expr, expr_span, ok := parse_embedded_expr(p, allow_sequence = true, in_tag = true)
		if !ok {
			emit_error(p, DIAG_H_SVELTE_UNCLOSED_EXPRESSION, sc_span(&p.sc, vstart, p.sc.pos), "svelte.invalid_attr_expression", "malformed attribute expression")
		}
		if lower_attr_name == "class" && expr_needs_clsx(expr) {
			needs_clsx = true
		}

		vspan := sc_span(&p.sc, vstart, p.sc.pos)
		et := alloc_node(p, Expression_Tag{
			header    = Node_Header{span = vspan},
			expr_span = expr_span,
			expr      = expr,
		}, .Expression_Tag)
		if et != nil {
			sl, serr := arena.alloc_slice_clone(p.a, []Attribute_Part{et})
			if serr == nil {
				parts = sl
			} else {
				emit_oom(p)
			}
		}
		return parts, .None, vspan, false, needs_clsx
	}

	// 2. Quoted attribute value `"..."` or `'...'` (with optional `{expr}` interpolations).
	if b == '"' || b == '\'' {
		q := b
		quote = .Double if q == '"' else .Single
		vstart := p.sc.pos
		p.sc.pos += 1
		content_start := p.sc.pos

		mark := p.part_scratch.len
		defer scratch_truncate(&p.part_scratch, mark)

		closed := false
		for !sc_at_eof(&p.sc) && !p.oom_hit && !p.recovery_limit_emitted {
			c := sc_peek(&p.sc)
			if c == q {
				p.sc.pos += 1
				closed = true
				break
			}
			if c == '{' && !is_static_only {
				estart := p.sc.pos
				p.sc.pos += 1
				sc_skip_ws(&p.sc)
				if sc_at_eof(&p.sc) || sc_peek(&p.sc) == '}' {
					if sc_peek(&p.sc) == '}' {
						p.sc.pos += 1
					}
					emit_error(p, DIAG_H_SVELTE_EMPTY_EXPRESSION, sc_span(&p.sc, estart, p.sc.pos), "svelte.empty_expression", "empty interpolation inside attribute")
					et := alloc_node(p, Expression_Tag{
						header    = Node_Header{span = sc_span(&p.sc, estart, p.sc.pos)},
						expr_span = sp.SPAN_NONE,
					}, .Expression_Tag)
					if et != nil {
						if !scratch_push(p, &p.part_scratch, Attribute_Part(et)) {
							break
						}
					}
					continue
				}
				expr, expr_span, ok := parse_embedded_expr(p, allow_sequence = true, in_tag = true, stop_quote = q)
				if !ok {
					emit_error(p, DIAG_H_SVELTE_UNCLOSED_EXPRESSION, sc_span(&p.sc, estart, p.sc.pos), "svelte.unclosed_attr_interpolation", "unterminated or invalid interpolation inside quoted attribute")
				}
				et := alloc_node(p, Expression_Tag{
					header    = Node_Header{span = sc_span(&p.sc, estart, p.sc.pos)},
					expr_span = expr_span,
					expr      = expr,
				}, .Expression_Tag)
				if et != nil {
					if !scratch_push(p, &p.part_scratch, Attribute_Part(et)) {
						break
					}
				}
				continue
			}

			// Text chunk inside quoted value.
			tstart := p.sc.pos
			for p.sc.pos < p.sc.end {
				ch := p.sc.src[p.sc.pos]
				if ch == q || (ch == '{' && !is_static_only) {
					break
				}
				p.sc.pos += 1
			}
			raw := p.sc.src[tstart:p.sc.pos]
			decoded, had_ent, derr := html.decode_html_entities(raw, in_attr = true, allocator = p.alloc)
			if derr != .None {
				emit_oom(p)
				break
			}
			if had_ent {
				has_entities = true
			}
			tflags: Node_Flags
			if had_ent {
				tflags += {.Has_Entities}
			}
			tn := alloc_node(p, Text{
				header = Node_Header{span = sc_span(&p.sc, tstart, p.sc.pos), flags = tflags},
				raw    = raw,
				value  = decoded,
			}, .Text)
			if tn != nil {
				if !scratch_push(p, &p.part_scratch, Attribute_Part(tn)) {
					break
				}
			}
		}

		if !closed {
			emit_error(p, DIAG_H_SVELTE_UNTERMINATED_ATTR, sc_span(&p.sc, vstart, p.sc.pos), "svelte.unterminated_attr", "unterminated quoted attribute value")
		}
		// Empty quoted string `""` produces a single empty Text part matching Svelte AST.
		if p.part_scratch.len == mark && !p.oom_hit {
			tn := alloc_node(p, Text{
				header = Node_Header{span = sc_span(&p.sc, content_start, content_start)},
				raw    = "",
				value  = "",
			}, .Text)
			if tn != nil {
				_ = scratch_push(p, &p.part_scratch, Attribute_Part(tn))
			}
		}
		if p.part_scratch.len > mark {
			sl, serr := arena.alloc_slice_clone_fast(p.a, scratch_slice(&p.part_scratch, mark))
			if serr == nil {
				parts = sl
			} else {
				emit_oom(p)
			}
		}
		return parts, quote, sc_span(&p.sc, vstart, p.sc.pos), has_entities, false
	}

	// 3. Unquoted attribute value (`a=foo`, `a=x{y}z`, `<div a=/>`).
	vstart := p.sc.pos
	mark := p.part_scratch.len
	defer scratch_truncate(&p.part_scratch, mark)

	for !sc_at_eof(&p.sc) && !p.oom_hit && !p.recovery_limit_emitted {
		c := sc_peek(&p.sc)
		if html.is_html_whitespace(c) || c == '>' || c == '"' || c == '\'' || c == '=' || c == '<' || c == '`' {
			break
		}
		// `<div a=/>`: if `/` is immediately at `vstart` before `>`, `/` is the value;
		// after value bytes (`a=foo/>`), `/>` self-closes the tag!
		if c == '/' && sc_peek(&p.sc, 1) == '>' && p.sc.pos > vstart {
			break
		}
		if c == '{' && !is_static_only {
			estart := p.sc.pos
			p.sc.pos += 1
			sc_skip_ws(&p.sc)
			expr, expr_span, ok := parse_embedded_expr(p, allow_sequence = true, in_tag = true)
			if !ok {
				emit_error(p, DIAG_H_SVELTE_UNCLOSED_EXPRESSION, sc_span(&p.sc, estart, p.sc.pos), "svelte.invalid_attr_expression", "malformed expression in unquoted attribute")
			}
			et := alloc_node(p, Expression_Tag{
				header    = Node_Header{span = sc_span(&p.sc, estart, p.sc.pos)},
				expr_span = expr_span,
				expr      = expr,
			}, .Expression_Tag)
			if et != nil {
				if !scratch_push(p, &p.part_scratch, Attribute_Part(et)) {
					break
				}
			}
			continue
		}

		tstart := p.sc.pos
		for p.sc.pos < p.sc.end {
			ch := p.sc.src[p.sc.pos]
			if html.is_html_whitespace(ch) || ch == '>' || ch == '"' || ch == '\'' || ch == '=' || ch == '<' || ch == '`' {
				break
			}
			if ch == '{' && !is_static_only {
				break
			}
			if ch == '/' && p.sc.pos + 1 < p.sc.end && p.sc.src[p.sc.pos + 1] == '>' && p.sc.pos > vstart {
				break
			}
			p.sc.pos += 1
		}
		raw := p.sc.src[tstart:p.sc.pos]
		decoded, had_ent, derr := html.decode_html_entities(raw, in_attr = true, allocator = p.alloc)
		if derr != .None {
			emit_oom(p)
			break
		}
		if had_ent {
			has_entities = true
		}
		tflags: Node_Flags
		if had_ent {
			tflags += {.Has_Entities}
		}
		tn := alloc_node(p, Text{
			header = Node_Header{span = sc_span(&p.sc, tstart, p.sc.pos), flags = tflags},
			raw    = raw,
			value  = decoded,
		}, .Text)
		if tn != nil {
			if !scratch_push(p, &p.part_scratch, Attribute_Part(tn)) {
				break
			}
		}
	}

	if p.part_scratch.len > mark {
		sl, serr := arena.alloc_slice_clone_fast(p.a, scratch_slice(&p.part_scratch, mark))
		if serr == nil {
			parts = sl
		} else {
			emit_oom(p)
		}
	}
	return parts, .Unquoted, sc_span(&p.sc, vstart, p.sc.pos), has_entities, false
}

// =============================================================================
// Mustache Tags (`{expr}`, `{const}`, `{let}`, `{#...}`, `{@...}`, `{:...}`, `{/...}`)
// =============================================================================

@(private = "file", require_results)
parse_mustache :: proc(p: ^Parser, depth: u32, ns: Namespace) -> Node {
	start := p.sc.pos
	p.sc.pos += 1 // skip `{`
	sc_skip_ws(&p.sc)

	if sc_at_eof(&p.sc) {
		emit_error(p, DIAG_H_SVELTE_UNCLOSED_EXPRESSION, sc_span(&p.sc, start, p.sc.pos), "svelte.unclosed_mustache", "unexpected EOF after '{'")
		return make_bogus(p, start, p.sc.pos, DIAG_H_SVELTE_UNCLOSED_EXPRESSION)
	}

	b := sc_peek(&p.sc)
	switch b {
	case '#':
		return parse_block_open(p, start, depth, ns)
	case '@':
		return parse_special_tag(p, start)
	case ':':
		rbrace, found := find_matching_rbrace(p.sc.src, p.sc.pos, p.sc.end)
		p.sc.pos = rbrace + 1 if found else p.sc.end
		bspan := sc_span(&p.sc, start, p.sc.pos)
		if !check_recovery(p, bspan) {
			p.sc.pos = p.sc.end
			return nil
		}
		emit_error(p, DIAG_H_SVELTE_UNEXPECTED_BLOCK_CLAUSE, bspan, "svelte.unexpected_clause", "unexpected block continuation clause")
		return make_bogus(p, start, p.sc.pos, DIAG_H_SVELTE_UNEXPECTED_BLOCK_CLAUSE)
	case '/':
		// Distinguish `{/if}` (stray close) from `{/regex/.test(x)}` and `{// comment}` / `{/* comment */}`.
		if !sc_starts_with(&p.sc, "//") && !sc_starts_with(&p.sc, "/*") {
			saved := p.sc.pos
			p.sc.pos = start
			_, is_close := peek_block_close(&p.sc)
			p.sc.pos = saved
			if is_close {
				rbrace, found := find_matching_rbrace(p.sc.src, p.sc.pos, p.sc.end)
				p.sc.pos = rbrace + 1 if found else p.sc.end
				bspan := sc_span(&p.sc, start, p.sc.pos)
				if !check_recovery(p, bspan) {
					p.sc.pos = p.sc.end
					return nil
				}
				emit_error(p, DIAG_H_SVELTE_STRAY_BLOCK_CLOSE, bspan, "svelte.stray_block_close", "stray block closing tag with no matching opening block")
				return make_bogus(p, start, p.sc.pos, DIAG_H_SVELTE_STRAY_BLOCK_CLOSE)
			}
		}
	}

	// Inline Svelte 5.56 declaration tags: `{const ...}` and `{let ...}`.
	if match_keyword_boundary(p.sc.src, p.sc.pos, "const") {
		return parse_inline_decl_tag(p, start, is_const = true)
	}
	if match_keyword_boundary(p.sc.src, p.sc.pos, "let") && is_let_declaration_tag(p) {
		return parse_inline_decl_tag(p, start, is_const = false)
	}
	// Unsupported declaration keywords (`var`, `interface`, `enum`, and TS `type Foo = ...`) in declaration-tag position.
	if match_keyword_boundary(p.sc.src, p.sc.pos, "var") ||
	   match_keyword_boundary(p.sc.src, p.sc.pos, "interface") ||
	   match_keyword_boundary(p.sc.src, p.sc.pos, "enum") ||
	   (match_keyword_boundary(p.sc.src, p.sc.pos, "type") && _is_ts_type_alias_decl_tag(p)) {
		kw_start := p.sc.pos
		rbrace, found := find_matching_rbrace(p.sc.src, p.sc.pos, p.sc.end)
		p.sc.pos = rbrace + 1 if found else p.sc.end
		emit_error(p, DIAG_H_SVELTE_INVALID_DECL_TAG, sc_span(&p.sc, kw_start, p.sc.pos), "svelte.invalid_declaration_tag", "only 'const' and 'let' are supported in template declaration tags")
		return make_bogus(p, start, p.sc.pos, DIAG_H_SVELTE_INVALID_DECL_TAG)
	}

	// Default: `{expr}` expression tag (re-use `start`, `p.sc.pos` is already past `{` and ws).
	return parse_expression_tag_body(p, start)
}

@(private = "file", require_results)
_is_ts_type_alias_decl_tag :: proc(p: ^Parser) -> bool #no_bounds_check {
	// Distinguish `{type Foo = ...}` / `{type Foo<T> = ...}` (invalid declaration tag)
	// from valid expression tags `{type}`, `{type.name}`, `{type + 1}`, `{type ? a : b}`.
	pos := skip_ws_and_comments_from(p.sc.src, p.sc.pos + 4, p.sc.end)
	if pos >= p.sc.end || !is_js_ident_start_at(p.sc.src, pos) {
		return false
	}
	// Avoid matching `{type in obj}` or `{type instanceof C}`.
	if match_keyword_boundary(p.sc.src, pos, "in") || match_keyword_boundary(p.sc.src, pos, "instanceof") || match_keyword_boundary(p.sc.src, pos, "as") || match_keyword_boundary(p.sc.src, pos, "satisfies") {
		return false
	}
	// Advance over the alias identifier.
	pos += 1
	for pos < p.sc.end && is_js_ident_continue_at(p.sc.src, pos) {
		pos += 1
	}
	pos = skip_ws_and_comments_from(p.sc.src, pos, p.sc.end)
	if pos >= p.sc.end {
		return false
	}
	// `type Foo = ...` or `type Foo<...> = ...`
	return p.sc.src[pos] == '=' || p.sc.src[pos] == '<'
}

@(private = "file", require_results)
is_let_declaration_tag :: proc(p: ^Parser) -> bool #no_bounds_check {
	after_let := skip_ws_and_comments_from(p.sc.src, p.sc.pos + 3, p.sc.end)
	if after_let >= p.sc.end {
		return true
	}
	nb := p.sc.src[after_let]
	// `{let x = 1}`, `{let /* c */ x = 1}`, `{let { a } = obj}`, `{let [a] = arr}`, or loose `{let }`!
	if nb == '{' || nb == '[' || nb == '}' {
		return true
	}
	return is_js_ident_start_at(p.sc.src, after_let)
}

@(private = "file", require_results)
parse_expression_tag :: proc(p: ^Parser, start: int) -> Node {
	p.sc.pos = start + 1
	sc_skip_ws(&p.sc)
	return parse_expression_tag_body(p, start)
}

@(private = "file", require_results)
parse_expression_tag_body :: proc(p: ^Parser, start: int) -> Node {
	if sc_peek(&p.sc) == '}' {
		p.sc.pos += 1
		emit_error(p, DIAG_H_SVELTE_EMPTY_EXPRESSION, sc_span(&p.sc, start, p.sc.pos), "svelte.empty_expression", "expression tag cannot be empty")
		return alloc_node(p, Expression_Tag{
			header    = Node_Header{span = sc_span(&p.sc, start, p.sc.pos)},
			expr_span = sp.SPAN_NONE,
		}, .Expression_Tag)
	}

	expr, expr_span, ok := parse_embedded_expr(p, allow_sequence = true, in_tag = false)
	if !ok {
		emit_error(p, DIAG_H_SVELTE_UNCLOSED_EXPRESSION, sc_span(&p.sc, start, p.sc.pos), "svelte.invalid_expression", "invalid or unterminated expression tag")
	}

	return alloc_node(p, Expression_Tag{
		header    = Node_Header{span = sc_span(&p.sc, start, p.sc.pos)},
		expr_span = expr_span,
		expr      = expr,
	}, .Expression_Tag)
}

// Parse `{const ...}` / `{let ...}` inline declaration tag (Svelte 5.56).
@(private = "file", require_results)
parse_inline_decl_tag :: proc(p: ^Parser, start: int, is_const: bool) -> Node {
	decl_start := p.sc.pos
	saved_bag_len := len(p.bag.items) if p.bag != nil else 0

	res := js_parser.parse_var_decl_until(
		p.a,
		p.host_sf,
		sc_host_offset(&p.sc, decl_start),
		{.R_Curly},
		js_section_desc(p),
		active_bag(p),
		js_parse_opts(p),
		allow_await = p.opts.allow_async,
		has_keyword = true,
	)
	check_js_oom(p, res.has_fatal_error, saved_bag_len, res.decl == nil)

	decl_end_local := clamp_local_pos(p, res.end_offset)
	p.sc.pos = max(decl_end_local, decl_start)
	_ = skip_js_ws_and_comments(p)

	if res.has_errors || sc_peek(&p.sc) != '}' {
		if p.opts.loose {
			if p.bag != nil && !p.oom_hit {
				diag.bag_rewind(p.bag, saved_bag_len)
			}
			rbrace, found := find_matching_rbrace(p.sc.src, decl_start, p.sc.end)
			p.sc.pos = rbrace + 1 if found else p.sc.end
		} else {
			if res.has_errors {
				p.has_errors = true
			}
			if sc_peek(&p.sc) == '}' {
				p.sc.pos += 1
			} else {
				rbrace, found := find_matching_rbrace(p.sc.src, p.sc.pos, p.sc.end)
				p.sc.pos = rbrace + 1 if found else p.sc.end
				emit_error(p, DIAG_H_SVELTE_MISSING_CLOSING_BRACE, sc_span(&p.sc, start, p.sc.pos), "svelte.missing_rbrace", "expected '}' to close declaration tag")
			}
		}
	} else {
		p.sc.pos += 1 // consume `}`
	}

	decl_span := res.decl.span if res.decl != nil else sc_span(&p.sc, decl_start, max(decl_end_local, decl_start))
	if is_const {
		return alloc_node(p, Const_Tag{
			header             = Node_Header{span = sc_span(&p.sc, start, p.sc.pos)},
			decl_span          = decl_span,
			decl               = res.decl,
			is_legacy_at_const = false,
		}, .Const_Tag)
	}
	return alloc_node(p, Let_Tag{
		header    = Node_Header{span = sc_span(&p.sc, start, p.sc.pos)},
		decl_span = decl_span,
		decl      = res.decl,
	}, .Let_Tag)
}

// =============================================================================
// Special `{@...}` Tags: `{@html}`, `{@const}`, `{@render}`, `{@debug}`
// =============================================================================

@(private = "file", require_results)
_ident_char_len :: #force_inline proc "contextless" (src: string, pos: int) -> int #no_bounds_check {
	if pos >= len(src) {
		return 0
	}
	if src[pos] < 0x80 {
		return 1
	}
	_, sz := utf8.decode_rune_in_string(src[pos:])
	return sz if sz > 0 else 1
}

@(private = "file", require_results)
parse_special_tag :: proc(p: ^Parser, start: int) -> Node {
	p.sc.pos += 1 // skip `@`
	kw_start := p.sc.pos
	for p.sc.pos < p.sc.end && html.is_ascii_alpha(p.sc.src[p.sc.pos]) {
		p.sc.pos += 1
	}
	if p.sc.pos < p.sc.end && is_js_ident_continue_at(p.sc.src, p.sc.pos) {
		for p.sc.pos < p.sc.end && is_js_ident_continue_at(p.sc.src, p.sc.pos) {
			p.sc.pos += _ident_char_len(p.sc.src, p.sc.pos)
		}
	}
	kw := p.sc.src[kw_start:p.sc.pos]

	switch kw {
	case "html":
		sc_skip_ws(&p.sc)
		if sc_at_eof(&p.sc) || sc_peek(&p.sc) == '}' {
			if sc_peek(&p.sc) == '}' {
				p.sc.pos += 1
			}
			emit_error(p, DIAG_H_SVELTE_INVALID_HTML_TAG, sc_span(&p.sc, start, p.sc.pos), "svelte.invalid_html_tag", "expected expression in {@html ...}")
			return make_bogus(p, start, p.sc.pos, DIAG_H_SVELTE_INVALID_HTML_TAG)
		}
		expr, expr_span, ok := parse_embedded_expr(p, allow_sequence = true, in_tag = false)
		if !ok {
			emit_error(p, DIAG_H_SVELTE_INVALID_HTML_TAG, sc_span(&p.sc, start, p.sc.pos), "svelte.invalid_html_tag", "malformed or unclosed {@html ...} tag")
		}
		return alloc_node(p, Html_Tag{
			header    = Node_Header{span = sc_span(&p.sc, start, p.sc.pos)},
			expr_span = expr_span,
			expr      = expr,
		}, .Html_Tag)

	case "const":
		sc_skip_ws(&p.sc)
		if sc_at_eof(&p.sc) || sc_peek(&p.sc) == '}' {
			if sc_peek(&p.sc) == '}' {
				p.sc.pos += 1
			}
			emit_error(p, DIAG_H_SVELTE_INVALID_CONST_TAG, sc_span(&p.sc, start, p.sc.pos), "svelte.invalid_const_tag", "expected declaration in {@const ...}")
			return make_bogus(p, start, p.sc.pos, DIAG_H_SVELTE_INVALID_CONST_TAG)
		}
		decl_start := p.sc.pos
		c_bag_before := len(p.bag.items) if p.bag != nil else 0
		res := js_parser.parse_var_decl_until(
			p.a,
			p.host_sf,
			sc_host_offset(&p.sc, decl_start),
			{.R_Curly},
			js_section_desc(p),
			active_bag(p),
			js_parse_opts(p),
			allow_await = p.opts.allow_async,
			has_keyword = false,
			kind = .Const,
		)
		check_js_oom(p, res.has_fatal_error, c_bag_before, res.decl == nil)
		decl_end := clamp_local_pos(p, res.end_offset)
		p.sc.pos = max(decl_end, decl_start)
		_ = skip_js_ws_and_comments(p)
		if res.has_errors && !p.opts.loose {
			p.has_errors = true
		}
		if sc_peek(&p.sc) == '}' {
			p.sc.pos += 1
		} else {
			emit_error(p, DIAG_H_SVELTE_MISSING_CLOSING_BRACE, sc_span(&p.sc, start, p.sc.pos), "svelte.missing_rbrace", "expected '}' to close {@const ...}")
			recover_mustache_close(p)
		}
		decl_span := res.decl.span if res.decl != nil else sc_span(&p.sc, decl_start, max(decl_end, decl_start))
		return alloc_node(p, Const_Tag{
			header             = Node_Header{span = sc_span(&p.sc, start, p.sc.pos)},
			decl_span          = decl_span,
			decl               = res.decl,
			is_legacy_at_const = true,
		}, .Const_Tag)

	case "render":
		sc_skip_ws(&p.sc)
		if sc_at_eof(&p.sc) || sc_peek(&p.sc) == '}' {
			if sc_peek(&p.sc) == '}' {
				p.sc.pos += 1
			}
			emit_error(p, DIAG_H_SVELTE_INVALID_RENDER_TAG, sc_span(&p.sc, start, p.sc.pos), "svelte.invalid_render_tag", "expected call expression in {@render ...}")
			return make_bogus(p, start, p.sc.pos, DIAG_H_SVELTE_INVALID_RENDER_TAG)
		}
		expr, expr_span, ok := parse_embedded_expr(p, allow_sequence = false, in_tag = false)
		if !ok {
			emit_error(p, DIAG_H_SVELTE_INVALID_RENDER_TAG, sc_span(&p.sc, start, p.sc.pos), "svelte.invalid_render_tag", "malformed or unclosed {@render ...} tag")
		}
		return alloc_node(p, Render_Tag{
			header    = Node_Header{span = sc_span(&p.sc, start, p.sc.pos)},
			expr_span = expr_span,
			expr      = expr,
		}, .Render_Tag)

	case "debug":
		return parse_debug_tag(p, start)

	case "attach":
		emit_error(p, DIAG_H_SVELTE_INVALID_ATTACH, sc_span(&p.sc, start, p.sc.pos), "svelte.attach_outside_tag", "{@attach ...} is only valid inside an element or component opening tag")
		recover_mustache_close(p)
		return make_bogus(p, start, p.sc.pos, DIAG_H_SVELTE_INVALID_ATTACH)
	}

	emit_error(p, DIAG_H_SVELTE_INVALID_SPECIAL_TAG, sc_span(&p.sc, start, p.sc.pos), "svelte.invalid_special_tag", "expected html, const, render, or debug after '{@'", found = kw)
	recover_mustache_close(p)
	return make_bogus(p, start, p.sc.pos, DIAG_H_SVELTE_INVALID_SPECIAL_TAG)
}

@(private = "file", require_results)
parse_debug_tag :: proc(p: ^Parser, start: int) -> Node {
	idents: [dynamic]Debug_Ident
	idents.allocator = p.alloc

	sc_skip_ws(&p.sc)
	if sc_peek(&p.sc) == '}' {
		p.sc.pos += 1
		return alloc_node(p, Debug_Tag{
			header = Node_Header{span = sc_span(&p.sc, start, p.sc.pos)},
		}, .Debug_Tag)
	}

	for !sc_at_eof(&p.sc) && !p.oom_hit {
		sc_skip_ws(&p.sc)
		if !is_js_ident_start_at(p.sc.src, p.sc.pos) {
			emit_error(p, DIAG_H_SVELTE_INVALID_DEBUG_TAG, sc_span(&p.sc, p.sc.pos, p.sc.pos), "svelte.invalid_debug_tag", "expected identifier in {@debug ...}")
			recover_mustache_close(p)
			break
		}
		id_start := p.sc.pos
		p.sc.pos += 1
		for p.sc.pos < p.sc.end && is_js_ident_continue_at(p.sc.src, p.sc.pos) {
			p.sc.pos += 1
		}
		id_name := p.sc.src[id_start:p.sc.pos]
		if _, aerr := append(&idents, Debug_Ident{
			span = sc_span(&p.sc, id_start, p.sc.pos),
			name = id_name,
		}); aerr != nil {
			emit_oom(p)
			break
		}
		sc_skip_ws(&p.sc)
		if sc_peek(&p.sc) == ',' {
			p.sc.pos += 1
			sc_skip_ws(&p.sc)
			if sc_at_eof(&p.sc) || sc_peek(&p.sc) == '}' {
				emit_error(p, DIAG_H_SVELTE_INVALID_DEBUG_TAG, sc_span(&p.sc, p.sc.pos, p.sc.pos), "svelte.debug_trailing_comma", "trailing comma is not allowed in {@debug ...}")
				if sc_peek(&p.sc) == '}' {
					p.sc.pos += 1
				}
				break
			}
			continue
		}
		if sc_peek(&p.sc) == '}' {
			p.sc.pos += 1
			break
		}
		emit_error(p, DIAG_H_SVELTE_INVALID_DEBUG_TAG, sc_span(&p.sc, start, p.sc.pos), "svelte.invalid_debug_tag", "expected ',' or '}' in {@debug ...}")
		recover_mustache_close(p)
		break
	}

	return alloc_node(p, Debug_Tag{
		header      = Node_Header{span = sc_span(&p.sc, start, p.sc.pos)},
		identifiers = idents[:] if len(idents) > 0 else nil,
	}, .Debug_Tag)
}

// =============================================================================
// Control-Flow & Snippet Blocks: `{#if}`, `{#each}`, `{#await}`, `{#key}`, `{#snippet}`
// =============================================================================

@(private = "file", require_results)
parse_block_open :: proc(p: ^Parser, start: int, depth: u32, ns: Namespace) -> Node {
	p.sc.pos += 1 // skip `#`
	kw_start := p.sc.pos
	for p.sc.pos < p.sc.end && html.is_ascii_alpha(p.sc.src[p.sc.pos]) {
		p.sc.pos += 1
	}
	if p.sc.pos < p.sc.end && is_js_ident_continue_at(p.sc.src, p.sc.pos) {
		for p.sc.pos < p.sc.end && is_js_ident_continue_at(p.sc.src, p.sc.pos) {
			p.sc.pos += _ident_char_len(p.sc.src, p.sc.pos)
		}
	}
	kw := p.sc.src[kw_start:p.sc.pos]

	switch kw {
	case "if":
		return parse_if_block(p, start, depth, ns)
	case "each":
		return parse_each_block(p, start, depth, ns)
	case "await":
		return parse_await_block(p, start, depth, ns)
	case "key":
		return parse_key_block(p, start, depth, ns)
	case "snippet":
		return parse_snippet_block(p, start, depth, ns)
	}

	emit_error(p, DIAG_H_SVELTE_INVALID_BLOCK_NAME, sc_span(&p.sc, start, p.sc.pos), "svelte.invalid_block_name", "expected if, each, await, key, or snippet after '{#'", found = kw)
	recover_mustache_close(p)
	return make_bogus(p, start, p.sc.pos, DIAG_H_SVELTE_INVALID_BLOCK_NAME)
}

@(private = "file", require_results)
parse_if_block :: proc(p: ^Parser, start: int, depth: u32, ns: Namespace) -> Node {
	if p.oom_hit {
		return nil
	}
	if depth > p.max_depth {
		if !p.depth_limit_emitted {
			p.depth_limit_emitted = true
			emit_error(p, DIAG_H_SVELTE_DEPTH_LIMIT, sc_span(&p.sc, start, start), "svelte.depth_limit", "maximum template nesting depth exceeded")
		}
		return nil
	}

	sc_skip_ws(&p.sc)
	test: js_ast.Expr
	test_span := sp.SPAN_NONE

	if sc_at_eof(&p.sc) || sc_peek(&p.sc) == '}' {
		if sc_peek(&p.sc) == '}' {
			p.sc.pos += 1
		}
		emit_error(p, DIAG_H_SVELTE_INVALID_IF_BLOCK, sc_span(&p.sc, start, p.sc.pos), "svelte.missing_if_expr", "expected condition expression in {#if ...}")
	} else {
		e, es, ok := parse_embedded_expr(p, allow_sequence = true, in_tag = false)
		test = e
		test_span = es
		if !ok {
			emit_error(p, DIAG_H_SVELTE_INVALID_IF_BLOCK, sc_span(&p.sc, start, p.sc.pos), "svelte.invalid_if_expr", "malformed or unclosed {#if ...} condition")
		}
	}

	if !push_open(p, Open_Entry{kind = .If_Block}) {
		return nil
	}

	consequent := parse_fragment(p, depth + 1, ns)
	root := alloc_node(p, If_Block{
		header     = Node_Header{span = sc_span(&p.sc, start, p.sc.pos)},
		test_span  = test_span,
		test       = test,
		consequent = consequent,
		close_span = sp.SPAN_NONE,
		is_else_if = false,
		has_else   = false,
	}, .If_Block)
	if root == nil {
		pop_open(p)
		return nil
	}

	cur := root

	// Parse `{:else if ...}` / `{:elseif ...}` / `{:else}` chains iteratively (O(1) C stack).
	for !sc_at_eof(&p.sc) && !p.oom_hit {
		clause_kw, is_clause := peek_block_clause(&p.sc)
		if !is_clause || (clause_kw != "else" && clause_kw != "elseif") {
			break
		}
		c_start := p.sc.pos
		p.sc.pos += 1 // `{`
		sc_skip_ws(&p.sc)
		p.sc.pos += 1 // `:`
		sc_skip_ws(&p.sc)

		is_chained_if := false
		if clause_kw == "elseif" {
			p.sc.pos += len("elseif")
			emit_error(p, DIAG_H_SVELTE_INVALID_ELSEIF, sc_span(&p.sc, c_start, p.sc.pos), "svelte.invalid_elseif", "use '{:else if ...}' instead of '{:elseif ...}'")
			is_chained_if = true
		} else {
			// `else`
			p.sc.pos += len("else")
			sc_skip_ws(&p.sc)
			if match_keyword_boundary(p.sc.src, p.sc.pos, "if") {
				p.sc.pos += len("if")
				is_chained_if = true
			}
		}

		if is_chained_if {
			if cur.has_else {
				emit_error(p, DIAG_H_SVELTE_DUPLICATE_ELSE, sc_span(&p.sc, c_start, p.sc.pos), "svelte.duplicate_else", "duplicate {:else} clause in {#if} block")
			}
			cur.has_else = true

			sc_skip_ws(&p.sc)
			cond: js_ast.Expr
			cond_span := sp.SPAN_NONE
			if sc_at_eof(&p.sc) || sc_peek(&p.sc) == '}' {
				if sc_peek(&p.sc) == '}' {
					p.sc.pos += 1
				}
				emit_error(p, DIAG_H_SVELTE_INVALID_IF_BLOCK, sc_span(&p.sc, c_start, p.sc.pos), "svelte.missing_if_expr", "expected condition expression in {#if ...}")
			} else {
				e, es, ok := parse_embedded_expr(p, allow_sequence = true, in_tag = false)
				cond = e
				cond_span = es
				if !ok {
					emit_error(p, DIAG_H_SVELTE_INVALID_IF_BLOCK, sc_span(&p.sc, c_start, p.sc.pos), "svelte.invalid_if_expr", "malformed or unclosed {#if ...} condition")
				}
			}

			branch_cons := parse_fragment(p, depth + 1, ns)
			next_if := alloc_node(p, If_Block{
				header     = Node_Header{span = sc_span(&p.sc, c_start, p.sc.pos)},
				test_span  = cond_span,
				test       = cond,
				consequent = branch_cons,
				close_span = sp.SPAN_NONE,
				is_else_if = true,
				has_else   = false,
			}, .If_Block)
			if next_if == nil {
				break
			}
			sl, serr := arena.alloc_slice_clone_fast(p.a, []Node{next_if})
			if serr != nil {
				emit_oom(p)
				break
			}
			cur.alternate = sl
			cur = next_if
			continue
		}

		// Plain `{:else}`
		if sc_peek(&p.sc) == '}' {
			p.sc.pos += 1
		} else {
			emit_error(p, DIAG_H_SVELTE_MISSING_CLOSING_BRACE, sc_span(&p.sc, c_start, p.sc.pos), "svelte.missing_rbrace", "expected '}' after ':else'")
			recover_mustache_close(p)
		}
		if cur.has_else {
			emit_error(p, DIAG_H_SVELTE_DUPLICATE_ELSE, sc_span(&p.sc, c_start, p.sc.pos), "svelte.duplicate_else", "duplicate {:else} clause in {#if} block")
		}
		cur.has_else = true
		cur.alternate = parse_fragment(p, depth + 1, ns)
	}

	// Finalize end spans of all chained `{:else if}` nodes iteratively before consuming `{/if}`.
	end_before_close := sc_host_offset(&p.sc, p.sc.pos)
	chain := root
	for len(chain.alternate) == 1 {
		next_if, ok_if := chain.alternate[0].(^If_Block)
		if !ok_if || next_if == nil || !next_if.is_else_if {
			break
		}
		next_if.header.span.end = end_before_close
		chain = next_if
	}

	pop_open(p)
	close_span := sp.SPAN_NONE
	flags: Node_Flags
	ok_close, cspan := try_consume_block_close(p, "if")
	if ok_close {
		close_span = cspan
	} else {
		flags += {.Unclosed}
		emit_error(p, DIAG_H_SVELTE_UNCLOSED_BLOCK, sc_span(&p.sc, start, p.sc.pos), "svelte.unclosed_if", "unclosed {#if} block", expected = "{/if}")
	}

	root.header.span = sc_span(&p.sc, start, p.sc.pos)
	root.header.flags = flags
	root.close_span = close_span
	return root
}

@(private = "file", require_results)
parse_each_block :: proc(p: ^Parser, start: int, depth: u32, ns: Namespace) -> Node {
	sc_skip_ws(&p.sc)

	expr: js_ast.Expr
	expr_span := sp.SPAN_NONE
	ctx_pat: js_ast.Binding_Pattern
	ctx_type: js_ast.Ts_Type
	ctx_span := sp.SPAN_NONE
	has_ctx := false
	index_name := ""
	index_span := sp.SPAN_NONE
	has_index := false
	key_expr: js_ast.Expr
	key_span := sp.SPAN_NONE
	has_key := false

	header_ok := true

	if sc_at_eof(&p.sc) || sc_peek(&p.sc) == '}' {
		if sc_peek(&p.sc) == '}' {
			p.sc.pos += 1
		}
		emit_error(p, DIAG_H_SVELTE_INVALID_EACH_CLAUSE, sc_span(&p.sc, start, p.sc.pos), "svelte.missing_each_expr", "expected iterable expression in {#each ...}")
		header_ok = false
	} else if match_keyword_boundary(p.sc.src, p.sc.pos, "as") {
		emit_error(p, DIAG_H_SVELTE_INVALID_EACH_CLAUSE, sc_span(&p.sc, start, p.sc.pos + 2), "svelte.missing_each_expr", "expected iterable expression before 'as' in {#each ...}")
		recover_mustache_close(p)
		header_ok = false
	}

	if header_ok {
		expr_start := p.sc.pos
		saved_bag_len := len(p.bag.items) if p.bag != nil else 0

		// Step 1: Parse iterable expression with `disallow_ts_as = true` and `allow_sequence = false`.
		sess := ensure_js_session(p)
		if sess == nil {
			return nil
		}
		eres := js_parser.embedded_session_parse_expression_prefix(
			sess,
			sc_host_offset(&p.sc, expr_start),
			{.R_Curly},
			allow_sequence = false,
			allow_await = p.opts.allow_async,
			disallow_ts_as = true,
		)
		check_js_oom(p, eres.has_fatal_error, saved_bag_len, eres.expr == nil)
		expr = eres.expr
		expr_end := clamp_local_pos(p, eres.end_offset)
		p.sc.pos = max(expr_end, expr_start)
		_ = skip_js_ws_and_comments(p)

		// Step 2: Check for TS `as` type assertion before Svelte's `as` clause (e.g. `items as const as item` or `items as Item[] as { id = 1 }`).
		if !p.oom_hit && !eres.has_errors && match_keyword_boundary(p.sc.src, p.sc.pos, "as") {
			after_first_as := p.sc.pos + 2
			after_first_as = skip_ws_and_comments_from(p.sc.src, after_first_as, p.sc.end)
			last_as_pos := 0
			has_second_as := false
			if p.is_ts || match_keyword_boundary(p.sc.src, after_first_as, "const") {
				last_as_pos, has_second_as = find_last_as_in_each_header(p.sc.src, after_first_as, p.sc.end)
			}

			if has_second_as && last_as_pos > expr_start {
				if p.bag != nil {
					diag.bag_rewind(p.bag, saved_bag_len)
				}
				// Parse strictly over the bounded slice `[expr_start, last_as_pos)` with exact host offsets
				// so Svelte's destructuring binding pattern (e.g. `{ id = 1 }`) is NEVER fed to TS type parsing!
				bounded_desc := js_section_desc(p, force_ts = true)
				bounded_desc.base_offset = sc_host_offset(&p.sc, expr_start)
				bounded_sf := source.Source_File{
					text = p.sc.src[expr_start:last_as_pos],
					path = p.host_sf.path if p.host_sf != nil else "",
					desc = bounded_desc,
					id   = p.source_id,
				}
				ts_res := js_parser.parse_expression_prefix(
					p.a,
					&bounded_sf,
					bounded_desc.base_offset,
					{.R_Curly},
					bounded_desc,
					active_bag(p),
					js_parse_opts(p),
					allow_sequence = false,
					allow_await = p.opts.allow_async,
					disallow_ts_as = false,
				)
				check_js_oom(p, ts_res.has_fatal_error, saved_bag_len, ts_res.expr == nil)
				if !ts_res.has_errors && ts_res.expr != nil {
					cand_pos := clamp_local_pos(p, ts_res.end_offset)
					cand_pos = skip_ws_and_comments_from(p.sc.src, cand_pos, p.sc.end)
					if cand_pos == last_as_pos {
						expr = ts_res.expr
						p.sc.pos = last_as_pos
					} else if match_keyword_boundary(p.sc.src, cand_pos, "as") {
						expr = ts_res.expr
						p.sc.pos = cand_pos
					} else {
						if p.bag != nil && !p.oom_hit {
							diag.bag_rewind(p.bag, saved_bag_len)
						}
					}
				} else if !p.oom_hit {
					// Fallback: keep original `eres` position.
					if p.bag != nil {
						diag.bag_rewind(p.bag, saved_bag_len)
					}
				}
			}
		}

		expr_span = js_ast.expr_span(expr) if expr != nil else sc_span(&p.sc, expr_start, p.sc.pos)

		if eres.has_errors {
			if p.opts.loose {
				if p.bag != nil && !p.oom_hit {
					diag.bag_rewind(p.bag, saved_bag_len)
				}
				// In loose mode, scan forward to top-level `as`, `,`, `(`, or `}` for `{#each obj. as item}`.
				advance_loose_to_each_delim(p)
			} else {
				p.has_errors = true
			}
		}

		// Optional `as <binding_pattern>`
		if match_keyword_boundary(p.sc.src, p.sc.pos, "as") {
			p.sc.pos += 2
			_ = skip_js_ws_and_comments(p)
			if sc_at_eof(&p.sc) || sc_peek(&p.sc) == '}' || sc_peek(&p.sc) == ',' || sc_peek(&p.sc) == '(' {
				emit_error(p, DIAG_H_SVELTE_INVALID_EACH_CLAUSE, sc_span(&p.sc, p.sc.pos, p.sc.pos), "svelte.missing_each_binding", "expected binding pattern after 'as' in {#each ...}")
			} else {
				pat_start := p.sc.pos
				b_bag_before := len(p.bag.items) if p.bag != nil else 0
				bres := js_parser.parse_binding_pattern_prefix(
					p.a,
					p.host_sf,
					sc_host_offset(&p.sc, pat_start),
					{.R_Curly},
					js_section_desc(p),
					active_bag(p),
					js_parse_opts(p),
				)
				check_js_oom(p, bres.has_fatal_error, b_bag_before, bres.pattern == nil)
				ctx_pat = bres.pattern
				ctx_type = bres.type_ann
				has_ctx = true
				pat_end := clamp_local_pos(p, bres.end_offset)
				p.sc.pos = max(pat_end, pat_start)
				ctx_span = sc_span(&p.sc, pat_start, p.sc.pos)
				if bres.has_errors && !p.opts.loose {
					p.has_errors = true
				}
				_ = skip_js_ws_and_comments(p)
			}
		}

		// Optional `, <index_ident>`
		if sc_peek(&p.sc) == ',' {
			p.sc.pos += 1
			_ = skip_js_ws_and_comments(p)
			if is_js_ident_start_at(p.sc.src, p.sc.pos) {
				idx_start := p.sc.pos
				p.sc.pos += 1
				for p.sc.pos < p.sc.end && is_js_ident_continue_at(p.sc.src, p.sc.pos) {
					p.sc.pos += 1
				}
				index_name = p.sc.src[idx_start:p.sc.pos]
				index_span = sc_span(&p.sc, idx_start, p.sc.pos)
				has_index = true
				_ = skip_js_ws_and_comments(p)
			} else {
				emit_error(p, DIAG_H_SVELTE_INVALID_EACH_CLAUSE, sc_span(&p.sc, p.sc.pos, p.sc.pos), "svelte.invalid_each_index", "expected identifier after ',' in {#each ...}")
			}
		}

		// Optional `(<key_expr>)`
		if sc_peek(&p.sc) == '(' {
			k_open := p.sc.pos
			p.sc.pos += 1
			sc_skip_ws(&p.sc)
			k_saved := len(p.bag.items) if p.bag != nil else 0
			ksess := ensure_js_session(p)
			if ksess == nil {
				return nil
			}
			kres := js_parser.embedded_session_parse_expression_prefix(
				ksess,
				sc_host_offset(&p.sc, p.sc.pos),
				{.R_Curly},
				allow_sequence = true,
				allow_await = p.opts.allow_async,
			)
			check_js_oom(p, kres.has_fatal_error, k_saved, kres.expr == nil)
			key_expr = kres.expr
			has_key = true
			k_end := clamp_local_pos(p, kres.end_offset)
			p.sc.pos = max(k_end, k_open + 1)
			_ = skip_js_ws_and_comments(p)
			if kres.has_errors {
				if p.opts.loose {
					if p.bag != nil && !p.oom_hit {
						diag.bag_rewind(p.bag, k_saved)
					}
					for p.sc.pos < p.sc.end && p.sc.src[p.sc.pos] != ')' && p.sc.src[p.sc.pos] != '}' {
						p.sc.pos += 1
					}
				} else {
					p.has_errors = true
				}
			}
			if sc_peek(&p.sc) == ')' {
				p.sc.pos += 1
			} else {
				emit_error(p, DIAG_H_SVELTE_INVALID_EACH_CLAUSE, sc_span(&p.sc, k_open, p.sc.pos), "svelte.unclosed_each_key", "expected ')' to close {#each} key expression")
			}
			key_span = sc_span(&p.sc, k_open, p.sc.pos)
			_ = skip_js_ws_and_comments(p)
		}

		// Close `{#each ...}` header with `}`.
		if sc_peek(&p.sc) == '}' {
			p.sc.pos += 1
		} else {
			emit_error(p, DIAG_H_SVELTE_MISSING_CLOSING_BRACE, sc_span(&p.sc, start, p.sc.pos), "svelte.missing_rbrace", "expected '}' to close {#each} header")
			// Stop before `<` / newline so body markup still parses cleanly (see `each_unclosed_header.svelte`).
			recover_header_close(p)
		}
	}

	if !push_open(p, Open_Entry{kind = .Each_Block}) {
		return nil
	}
	body := parse_fragment(p, depth + 1, ns)

	fallback: []Node
	has_fallback := false
	for !sc_at_eof(&p.sc) && !p.oom_hit {
		clause_kw, is_clause := peek_block_clause(&p.sc)
		if !is_clause || clause_kw != "else" {
			break
		}
		c_start := p.sc.pos
		p.sc.pos += 1 // `{`
		sc_skip_ws(&p.sc)
		p.sc.pos += 1 // `:`
		sc_skip_ws(&p.sc)
		p.sc.pos += len("else")
		sc_skip_ws(&p.sc)
		if sc_peek(&p.sc) == '}' {
			p.sc.pos += 1
		} else {
			emit_error(p, DIAG_H_SVELTE_MISSING_CLOSING_BRACE, sc_span(&p.sc, c_start, p.sc.pos), "svelte.missing_rbrace", "expected '}' after ':else'")
			recover_mustache_close(p)
		}
		if has_fallback {
			emit_error(p, DIAG_H_SVELTE_DUPLICATE_ELSE, sc_span(&p.sc, c_start, p.sc.pos), "svelte.duplicate_else", "duplicate {:else} clause in {#each} block")
		}
		has_fallback = true
		fallback = parse_fragment(p, depth + 1, ns)
	}

	pop_open(p)
	close_span := sp.SPAN_NONE
	flags: Node_Flags
	ok_close, cspan := try_consume_block_close(p, "each")
	if ok_close {
		close_span = cspan
	} else {
		flags += {.Unclosed}
		emit_error(p, DIAG_H_SVELTE_UNCLOSED_BLOCK, sc_span(&p.sc, start, p.sc.pos), "svelte.unclosed_each", "unclosed {#each} block", expected = "{/each}")
	}

	return alloc_node(p, Each_Block{
		header       = Node_Header{span = sc_span(&p.sc, start, p.sc.pos), flags = flags},
		expr_span    = expr_span,
		expr         = expr,
		binding      = ctx_pat,
		binding_type = ctx_type,
		binding_span = ctx_span,
		index_name   = index_name,
		index_span   = index_span,
		key_expr     = key_expr,
		key_span     = key_span,
		body         = body,
		fallback     = fallback,
		close_span   = close_span,
		has_binding  = has_ctx,
		has_index    = has_index,
		has_key      = has_key,
		has_fallback = has_fallback,
	}, .Each_Block)
}

@(private = "file", require_results)
parse_await_block :: proc(p: ^Parser, start: int, depth: u32, ns: Namespace) -> Node {
	sc_skip_ws(&p.sc)

	expr: js_ast.Expr
	expr_span := sp.SPAN_NONE
	form := Await_Form.Pending_Only
	value_pat: js_ast.Binding_Pattern
	value_type: js_ast.Ts_Type
	value_span := sp.SPAN_NONE
	error_pat: js_ast.Binding_Pattern
	error_type: js_ast.Ts_Type
	error_span := sp.SPAN_NONE
	has_pending := false
	has_then := false
	has_catch := false

	if sc_at_eof(&p.sc) || sc_peek(&p.sc) == '}' {
		if sc_peek(&p.sc) == '}' {
			p.sc.pos += 1
		}
		emit_error(p, DIAG_H_SVELTE_INVALID_AWAIT_CLAUSE, sc_span(&p.sc, start, p.sc.pos), "svelte.missing_await_expr", "expected promise expression in {#await ...}")
		has_pending = true
	} else {
		expr_start := p.sc.pos
		saved_bag_len := len(p.bag.items) if p.bag != nil else 0
		asess := ensure_js_session(p)
		if asess == nil {
			return nil
		}
		eres := js_parser.embedded_session_parse_expression_prefix(
			asess,
			sc_host_offset(&p.sc, expr_start),
			{.R_Curly},
			allow_sequence = true,
			allow_await = p.opts.allow_async,
		)
		check_js_oom(p, eres.has_fatal_error, saved_bag_len, eres.expr == nil)
		expr = eres.expr
		expr_end := clamp_local_pos(p, eres.end_offset)
		p.sc.pos = max(expr_end, expr_start)
		expr_span = js_ast.expr_span(expr) if expr != nil else sc_span(&p.sc, expr_start, p.sc.pos)
		_ = skip_js_ws_and_comments(p)

		if eres.has_errors {
			if p.opts.loose {
				if p.bag != nil && !p.oom_hit {
					diag.bag_rewind(p.bag, saved_bag_len)
				}
				advance_loose_to_await_delim(p)
			} else {
				p.has_errors = true
			}
		}

		// Shorthand `{#await expr then [pat]}` or `{#await expr catch [pat]}`
		if match_keyword_boundary(p.sc.src, p.sc.pos, "then") {
			form = .Short_Then
			has_then = true
			p.sc.pos += len("then")
			_ = skip_js_ws_and_comments(p)
			if !sc_at_eof(&p.sc) && sc_peek(&p.sc) != '}' && sc_peek(&p.sc) != '<' {
				pat_start := p.sc.pos
				t_bag_before := len(p.bag.items) if p.bag != nil else 0
				bres := js_parser.parse_binding_pattern_prefix(p.a, p.host_sf, sc_host_offset(&p.sc, pat_start), {.R_Curly}, js_section_desc(p), active_bag(p), js_parse_opts(p))
				check_js_oom(p, bres.has_fatal_error, t_bag_before, bres.pattern == nil)
				value_pat = bres.pattern
				value_type = bres.type_ann
				p.sc.pos = max(clamp_local_pos(p, bres.end_offset), pat_start)
				value_span = sc_span(&p.sc, pat_start, p.sc.pos)
				if bres.has_errors && !p.opts.loose {
					p.has_errors = true
				}
				_ = skip_js_ws_and_comments(p)
			}
		} else if match_keyword_boundary(p.sc.src, p.sc.pos, "catch") {
			form = .Short_Catch
			has_catch = true
			p.sc.pos += len("catch")
			_ = skip_js_ws_and_comments(p)
			if !sc_at_eof(&p.sc) && sc_peek(&p.sc) != '}' && sc_peek(&p.sc) != '<' {
				pat_start := p.sc.pos
				c_bag_before := len(p.bag.items) if p.bag != nil else 0
				bres := js_parser.parse_binding_pattern_prefix(p.a, p.host_sf, sc_host_offset(&p.sc, pat_start), {.R_Curly}, js_section_desc(p), active_bag(p), js_parse_opts(p))
				check_js_oom(p, bres.has_fatal_error, c_bag_before, bres.pattern == nil)
				error_pat = bres.pattern
				error_type = bres.type_ann
				p.sc.pos = max(clamp_local_pos(p, bres.end_offset), pat_start)
				error_span = sc_span(&p.sc, pat_start, p.sc.pos)
				if bres.has_errors && !p.opts.loose {
					p.has_errors = true
				}
				_ = skip_js_ws_and_comments(p)
			}
		} else {
			has_pending = true
		}

		if sc_peek(&p.sc) == '}' {
			p.sc.pos += 1
		} else {
			emit_error(p, DIAG_H_SVELTE_MISSING_CLOSING_BRACE, sc_span(&p.sc, start, p.sc.pos), "svelte.missing_rbrace", "expected '}' to close {#await} header")
			recover_header_close(p)
		}
	}

	if !push_open(p, Open_Entry{kind = .Await_Block}) {
		return nil
	}

	pending_body: []Node
	then_body: []Node
	catch_body: []Node

	switch form {
	case .Pending_Only, .Full:
		pending_body = parse_fragment(p, depth + 1, ns)
	case .Short_Then:
		then_body = parse_fragment(p, depth + 1, ns)
	case .Short_Catch:
		catch_body = parse_fragment(p, depth + 1, ns)
	}

	for !sc_at_eof(&p.sc) && !p.oom_hit {
		clause_kw, is_clause := peek_block_clause(&p.sc)
		if !is_clause || (clause_kw != "then" && clause_kw != "catch") {
			break
		}
		c_start := p.sc.pos
		p.sc.pos += 1 // `{`
		sc_skip_ws(&p.sc)
		p.sc.pos += 1 // `:`
		sc_skip_ws(&p.sc)

		if clause_kw == "then" {
			p.sc.pos += len("then")
			_ = skip_js_ws_and_comments(p)
			if has_then {
				emit_error(p, DIAG_H_SVELTE_DUPLICATE_AWAIT_CLAUSE, sc_span(&p.sc, c_start, p.sc.pos), "svelte.duplicate_then", "duplicate {:then} clause in {#await} block")
			} else if has_catch {
				emit_error(p, DIAG_H_SVELTE_AWAIT_CLAUSE_ORDER, sc_span(&p.sc, c_start, p.sc.pos), "svelte.then_after_catch", "{:then} cannot appear after {:catch} in {#await} block")
			}
			has_then = true
			if form == .Pending_Only {
				form = .Full
			}
			if !sc_at_eof(&p.sc) && sc_peek(&p.sc) != '}' && sc_peek(&p.sc) != '<' {
				pat_start := p.sc.pos
				t_bag_before := len(p.bag.items) if p.bag != nil else 0
				bres := js_parser.parse_binding_pattern_prefix(p.a, p.host_sf, sc_host_offset(&p.sc, pat_start), {.R_Curly}, js_section_desc(p), active_bag(p), js_parse_opts(p))
				check_js_oom(p, bres.has_fatal_error, t_bag_before, bres.pattern == nil)
				value_pat = bres.pattern
				value_type = bres.type_ann
				p.sc.pos = max(clamp_local_pos(p, bres.end_offset), pat_start)
				value_span = sc_span(&p.sc, pat_start, p.sc.pos)
				if bres.has_errors && !p.opts.loose {
					p.has_errors = true
				}
				_ = skip_js_ws_and_comments(p)
			}
			if sc_peek(&p.sc) == '}' {
				p.sc.pos += 1
			} else {
				emit_error(p, DIAG_H_SVELTE_MISSING_CLOSING_BRACE, sc_span(&p.sc, c_start, p.sc.pos), "svelte.missing_rbrace", "expected '}' to close {:then}")
				recover_header_close(p)
			}
			then_body = parse_fragment(p, depth + 1, ns)
		} else {
			// `catch`
			p.sc.pos += len("catch")
			_ = skip_js_ws_and_comments(p)
			if has_catch {
				emit_error(p, DIAG_H_SVELTE_DUPLICATE_AWAIT_CLAUSE, sc_span(&p.sc, c_start, p.sc.pos), "svelte.duplicate_catch", "duplicate {:catch} clause in {#await} block")
			}
			has_catch = true
			if form == .Pending_Only {
				form = .Full
			}
			if !sc_at_eof(&p.sc) && sc_peek(&p.sc) != '}' && sc_peek(&p.sc) != '<' {
				pat_start := p.sc.pos
				c_bag_before := len(p.bag.items) if p.bag != nil else 0
				bres := js_parser.parse_binding_pattern_prefix(p.a, p.host_sf, sc_host_offset(&p.sc, pat_start), {.R_Curly}, js_section_desc(p), active_bag(p), js_parse_opts(p))
				check_js_oom(p, bres.has_fatal_error, c_bag_before, bres.pattern == nil)
				error_pat = bres.pattern
				error_type = bres.type_ann
				p.sc.pos = max(clamp_local_pos(p, bres.end_offset), pat_start)
				error_span = sc_span(&p.sc, pat_start, p.sc.pos)
				if bres.has_errors && !p.opts.loose {
					p.has_errors = true
				}
				_ = skip_js_ws_and_comments(p)
			}
			if sc_peek(&p.sc) == '}' {
				p.sc.pos += 1
			} else {
				emit_error(p, DIAG_H_SVELTE_MISSING_CLOSING_BRACE, sc_span(&p.sc, c_start, p.sc.pos), "svelte.missing_rbrace", "expected '}' to close {:catch}")
				recover_header_close(p)
			}
			catch_body = parse_fragment(p, depth + 1, ns)
		}
	}

	pop_open(p)
	close_span := sp.SPAN_NONE
	flags: Node_Flags
	ok_close, cspan := try_consume_block_close(p, "await")
	if ok_close {
		close_span = cspan
	} else {
		flags += {.Unclosed}
		emit_error(p, DIAG_H_SVELTE_UNCLOSED_BLOCK, sc_span(&p.sc, start, p.sc.pos), "svelte.unclosed_await", "unclosed {#await} block", expected = "{/await}")
	}

	return alloc_node(p, Await_Block{
		header        = Node_Header{span = sc_span(&p.sc, start, p.sc.pos), flags = flags},
		form          = form,
		expr_span     = expr_span,
		expr          = expr,
		value_pattern = value_pat,
		value_type    = value_type,
		value_span    = value_span,
		error_pattern = error_pat,
		error_type    = error_type,
		error_span    = error_span,
		pending       = pending_body,
		then_body     = then_body,
		catch_body    = catch_body,
		close_span    = close_span,
		has_pending   = has_pending,
		has_then      = has_then,
		has_catch     = has_catch,
	}, .Await_Block)
}

@(private = "file", require_results)
parse_key_block :: proc(p: ^Parser, start: int, depth: u32, ns: Namespace) -> Node {
	sc_skip_ws(&p.sc)
	expr: js_ast.Expr
	expr_span := sp.SPAN_NONE

	if sc_at_eof(&p.sc) || sc_peek(&p.sc) == '}' {
		if sc_peek(&p.sc) == '}' {
			p.sc.pos += 1
		}
		emit_error(p, DIAG_H_SVELTE_INVALID_KEY_BLOCK, sc_span(&p.sc, start, p.sc.pos), "svelte.missing_key_expr", "expected expression in {#key ...}")
	} else {
		e, es, ok := parse_embedded_expr(p, allow_sequence = true, in_tag = false)
		expr = e
		expr_span = es
		if !ok {
			emit_error(p, DIAG_H_SVELTE_INVALID_KEY_BLOCK, sc_span(&p.sc, start, p.sc.pos), "svelte.invalid_key_expr", "malformed or unclosed {#key ...} expression")
		}
	}

	if !push_open(p, Open_Entry{kind = .Key_Block}) {
		return nil
	}
	body := parse_fragment(p, depth + 1, ns)
	pop_open(p)

	close_span := sp.SPAN_NONE
	flags: Node_Flags
	ok_close, cspan := try_consume_block_close(p, "key")
	if ok_close {
		close_span = cspan
	} else {
		flags += {.Unclosed}
		emit_error(p, DIAG_H_SVELTE_UNCLOSED_BLOCK, sc_span(&p.sc, start, p.sc.pos), "svelte.unclosed_key", "unclosed {#key} block", expected = "{/key}")
	}

	return alloc_node(p, Key_Block{
		header     = Node_Header{span = sc_span(&p.sc, start, p.sc.pos), flags = flags},
		expr_span  = expr_span,
		expr       = expr,
		body       = body,
		close_span = close_span,
	}, .Key_Block)
}

@(private = "file", require_results)
parse_snippet_block :: proc(p: ^Parser, start: int, depth: u32, ns: Namespace) -> Node {
	sc_skip_ws(&p.sc)
	name := ""
	name_span := sp.SPAN_NONE
	type_params: ^js_ast.Ts_Type_Parameter_Declaration
	params: ^js_ast.Formal_Parameters

	if sc_at_eof(&p.sc) || sc_peek(&p.sc) == '}' {
		if sc_peek(&p.sc) == '}' {
			p.sc.pos += 1
		}
		emit_error(p, DIAG_H_SVELTE_INVALID_SNIPPET_HEADER, sc_span(&p.sc, start, p.sc.pos), "svelte.missing_snippet_header", "expected snippet name and parameters in {#snippet ...}")
	} else {
		hdr_start := p.sc.pos
		saved_bag_len := len(p.bag.items) if p.bag != nil else 0
		sres := js_parser.parse_snippet_header_until(
			p.a,
			p.host_sf,
			sc_host_offset(&p.sc, hdr_start),
			{.R_Curly},
			js_section_desc(p),
			active_bag(p),
			js_parse_opts(p),
		)
		check_js_oom(p, sres.has_fatal_error, saved_bag_len, sres.params == nil && len(sres.name) == 0)
		name = sres.name
		name_span = sres.name_span
		type_params = sres.type_params
		params = sres.params
		p.sc.pos = max(clamp_local_pos(p, sres.end_offset), hdr_start)
		_ = skip_js_ws_and_comments(p)

		if sres.has_errors || sc_peek(&p.sc) != '}' {
			if p.opts.loose {
				if p.bag != nil && !p.oom_hit {
					diag.bag_rewind(p.bag, saved_bag_len)
				}
				rbrace, found := find_matching_rbrace(p.sc.src, hdr_start, p.sc.end)
				p.sc.pos = rbrace + 1 if found else p.sc.end
			} else {
				if sres.has_errors {
					p.has_errors = true
				}
				if sc_peek(&p.sc) == '}' {
					p.sc.pos += 1
				} else {
					emit_error(p, DIAG_H_SVELTE_INVALID_SNIPPET_HEADER, sc_span(&p.sc, start, p.sc.pos), "svelte.invalid_snippet_header", "expected '}' to close {#snippet} header")
					recover_header_close(p)
				}
			}
		} else {
			p.sc.pos += 1 // consume `}`
		}
	}

	if !push_open(p, Open_Entry{kind = .Snippet_Block}) {
		return nil
	}
	body := parse_fragment(p, depth + 1, ns)
	pop_open(p)

	close_span := sp.SPAN_NONE
	flags: Node_Flags
	ok_close, cspan := try_consume_block_close(p, "snippet")
	if ok_close {
		close_span = cspan
	} else {
		flags += {.Unclosed}
		emit_error(p, DIAG_H_SVELTE_UNCLOSED_BLOCK, sc_span(&p.sc, start, p.sc.pos), "svelte.unclosed_snippet", "unclosed {#snippet} block", expected = "{/snippet}")
	}

	return alloc_node(p, Snippet_Block{
		header      = Node_Header{span = sc_span(&p.sc, start, p.sc.pos), flags = flags},
		name        = name,
		name_span   = name_span,
		type_params = type_params,
		params      = params,
		body        = body,
		close_span  = close_span,
	}, .Snippet_Block)
}

@(private = "file", require_results)
try_consume_block_close :: proc(p: ^Parser, expected_kw: string) -> (matched: bool, close_span: sp.Span) {
	kw, ok := peek_block_close(&p.sc)
	if !ok || kw != expected_kw {
		return false, sp.SPAN_NONE
	}
	c_start := p.sc.pos
	p.sc.pos += 1 // `{`
	sc_skip_ws(&p.sc)
	p.sc.pos += 1 // `/`
	sc_skip_ws(&p.sc)
	p.sc.pos += len(kw)
	sc_skip_ws(&p.sc)
	if sc_peek(&p.sc) == '}' {
		p.sc.pos += 1
	} else {
		emit_error(p, DIAG_H_SVELTE_MISSING_CLOSING_BRACE, sc_span(&p.sc, c_start, p.sc.pos), "svelte.missing_rbrace", "expected '}' to close block end tag", expected = "}")
	}
	return true, sc_span(&p.sc, c_start, p.sc.pos)
}

// =============================================================================
// Embedded Expression Driver & Recovery Helpers
// =============================================================================

// Return true iff `name` is a JS literal, reserved keyword, or contextual keyword that MUST NOT
// be fast-pathed as a bare `js_ast.Ident_Ref`.
@(private = "file", require_results)
_is_js_non_ident_expr_keyword :: proc "contextless" (name: string) -> bool {
	if len(name) < 2 || len(name) > 10 {
		return false
	}
	switch name {
	case "do", "if", "in", "of",
	     "for", "let", "new", "try", "var",
	     "case", "else", "enum", "null", "this", "true", "void", "with",
	     "await", "break", "catch", "class", "const", "false", "super", "throw", "while", "yield",
	     "delete", "export", "import", "public", "return", "static", "switch", "typeof",
	     "default", "extends", "finally", "package", "private",
	     "continue", "debugger", "function",
	     "interface", "protected",
	     "implements", "instanceof":
		return true
	}
	return false
}

// Parse an embedded JS/TS expression starting at `p.sc.pos` until `}`, consuming `}` on success.
@(private = "file", require_results)
parse_embedded_expr :: proc(
	p: ^Parser,
	allow_sequence: bool,
	in_tag: bool,
	stop_quote: u8 = 0,
) -> (expr: js_ast.Expr, expr_span: sp.Span, ok: bool) {
	expr_start := p.sc.pos
	if p.oom_hit {
		return nil, sc_span(&p.sc, expr_start, expr_start), false
	}

	// Fast path: bare ASCII identifier (`{foo}`), dotted member chain (`{a.b.c}`),
	// or simple `true` / `false` / `null` literal followed by optional ASCII ws + `}`.
	// Avoids initializing a >1 KB `js_parser.Parser` for ~60% of Svelte template expressions.
	if expr_start < p.sc.end {
		b0 := p.sc.src[expr_start]
		if html.is_ascii_alpha(b0) || b0 == '_' || b0 == '$' {
			id_end := expr_start + 1
			for id_end < p.sc.end {
				ch := p.sc.src[id_end]
				if html.is_ascii_alnum(ch) || ch == '_' || ch == '$' {
					id_end += 1
				} else {
					break
				}
			}
			// Reject non-ASCII UTF-8 continuation or Unicode escape `\uXXXX` to full JS parser.
			if id_end < p.sc.end && p.sc.src[id_end] < 0x80 && p.sc.src[id_end] != '\\' {
				after_ws := html.simd_skip_html_ws(p.sc.src, id_end, p.sc.end)
				if after_ws < p.sc.end {
					name := p.sc.src[expr_start:id_end]
					if p.sc.src[after_ws] == '}' {
						ident_span := sc_span(&p.sc, expr_start, id_end)
						if name == "true" || name == "false" {
							lit_ptr, aerr := arena.alloc_clone(p.a, js_ast.Boolean_Literal{
								span  = ident_span,
								id    = syntax.Node_Id(1),
								value = name == "true",
							})
							p.sc.pos = after_ws + 1
							if aerr != nil {
								emit_oom(p)
								return nil, ident_span, false
							}
							return lit_ptr, ident_span, true
						} else if name == "null" {
							lit_ptr, aerr := arena.alloc_clone(p.a, js_ast.Null_Literal{
								span = ident_span,
								id   = syntax.Node_Id(1),
							})
							p.sc.pos = after_ws + 1
							if aerr != nil {
								emit_oom(p)
								return nil, ident_span, false
							}
							return lit_ptr, ident_span, true
						} else if !_is_js_non_ident_expr_keyword(name) {
							ident_ptr, aerr := arena.alloc_clone(p.a, js_ast.Ident_Ref{
								span         = ident_span,
								id           = syntax.Node_Id(1),
								reference_id = syntax.REFERENCE_ID_NONE,
								name         = name,
							})
							p.sc.pos = after_ws + 1
							if aerr != nil {
								emit_oom(p)
								return nil, ident_span, false
							}
							return ident_ptr, ident_span, true
						}
					} else if p.sc.src[after_ws] == '.' && !_is_js_non_ident_expr_keyword(name) {
						// Fast dotted ASCII member chain: `a.b`, `a.b.c`, etc. (no optional `?.`, no private `#`, no call `()`).
						seg_starts: [8]int = ---
						seg_ends: [8]int = ---
						seg_count := 0
						cur := after_ws
						chain_ok := true
						for cur < p.sc.end && p.sc.src[cur] == '.' {
							if seg_count >= len(seg_starts) {
								chain_ok = false
								break
							}
							cur += 1
							// Reject `..` or `...`
							if cur >= p.sc.end || p.sc.src[cur] == '.' {
								chain_ok = false
								break
							}
							cur = html.simd_skip_html_ws(p.sc.src, cur, p.sc.end)
							if cur >= p.sc.end {
								chain_ok = false
								break
							}
							sb0 := p.sc.src[cur]
							if !(html.is_ascii_alpha(sb0) || sb0 == '_' || sb0 == '$') {
								chain_ok = false
								break
							}
							s_end := cur + 1
							for s_end < p.sc.end {
								ch := p.sc.src[s_end]
								if html.is_ascii_alnum(ch) || ch == '_' || ch == '$' {
									s_end += 1
								} else {
									break
								}
							}
							if s_end >= p.sc.end || p.sc.src[s_end] >= 0x80 || p.sc.src[s_end] == '\\' {
								chain_ok = false
								break
							}
							seg_starts[seg_count] = cur
							seg_ends[seg_count] = s_end
							seg_count += 1
							cur = html.simd_skip_html_ws(p.sc.src, s_end, p.sc.end)
						}
						if chain_ok && seg_count > 0 && cur < p.sc.end && p.sc.src[cur] == '}' {
							nid := syntax.Node_Id(1)
							root_span := sc_span(&p.sc, expr_start, id_end)
							root_ptr, rerr := arena.alloc_clone(p.a, js_ast.Ident_Ref{
								span         = root_span,
								id           = nid,
								reference_id = syntax.REFERENCE_ID_NONE,
								name         = name,
							})
							if rerr != nil {
								emit_oom(p)
								return nil, root_span, false
							}
							nid += 1
							cur_expr: js_ast.Expr = root_ptr
							for si in 0 ..< seg_count {
								pspan := sc_span(&p.sc, seg_starts[si], seg_ends[si])
								pid := nid
								nid += 1
								mspan := sc_span(&p.sc, expr_start, seg_ends[si])
								mem_ptr, merr := arena.alloc_clone(p.a, js_ast.Static_Member_Expr{
									span     = mspan,
									id       = nid,
									object   = cur_expr,
									property = js_ast.Ident_Name{
										span = pspan,
										id   = pid,
										name = p.sc.src[seg_starts[si]:seg_ends[si]],
									},
								})
								if merr != nil {
									emit_oom(p)
									return nil, mspan, false
								}
								nid += 1
								cur_expr = mem_ptr
							}
							p.sc.pos = cur + 1
							full_span := sc_span(&p.sc, expr_start, seg_ends[seg_count - 1])
							return cur_expr, full_span, true
						}
					}
				}
			}
		}
	}

	sess := ensure_js_session(p)
	if sess == nil {
		return nil, sc_span(&p.sc, expr_start, expr_start), false
	}
	saved_bag_len := len(p.bag.items) if p.bag != nil else 0

	res := js_parser.embedded_session_parse_expression_prefix(
		sess,
		sc_host_offset(&p.sc, expr_start),
		{.R_Curly},
		allow_sequence = allow_sequence,
		allow_await = p.opts.allow_async,
	)
	check_js_oom(p, res.has_fatal_error, saved_bag_len, res.expr == nil)

	end_local := clamp_local_pos(p, res.end_offset)
	p.sc.pos = max(end_local, expr_start)
	_ = skip_js_ws_and_comments(p)

	if !res.has_errors && sc_peek(&p.sc) == '}' {
		p.sc.pos += 1
		e_span := js_ast.expr_span(res.expr) if res.expr != nil else sc_span(&p.sc, expr_start, end_local)
		return res.expr, e_span, true
	}

	// Error / loose recovery path.
	if p.opts.loose {
		if p.bag != nil && !p.oom_hit {
			diag.bag_rewind(p.bag, saved_bag_len)
		}
		stop_pos, found := recover_to_rbrace_or_stop(p.sc.src, expr_start, p.sc.end, in_tag = in_tag, stop_quote = stop_quote)
		p.sc.pos = stop_pos + 1 if found else stop_pos
		return res.expr, sc_span(&p.sc, expr_start, stop_pos), true
	}

	if res.has_errors {
		p.has_errors = true
	}
	if sc_peek(&p.sc) == '}' {
		p.sc.pos += 1
		e_span := js_ast.expr_span(res.expr) if res.expr != nil else sc_span(&p.sc, expr_start, end_local)
		return res.expr, e_span, false
	}

	// Recover to `}` without swallowing enclosing tag `>` or quoted attribute terminator.
	err_end := p.sc.pos
	if !check_recovery(p, sc_span(&p.sc, expr_start, err_end)) {
		p.sc.pos = p.sc.end
		return res.expr, sc_span(&p.sc, expr_start, err_end), false
	}
	stop_pos, found := recover_to_rbrace_or_stop(p.sc.src, p.sc.pos, p.sc.end, in_tag = in_tag, stop_quote = stop_quote)
	if found {
		p.sc.pos = stop_pos + 1
	} else {
		p.sc.pos = stop_pos
	}
	return res.expr, sc_span(&p.sc, expr_start, stop_pos), false
}

@(private = "file")
recover_mustache_close :: proc(p: ^Parser) {
	for p.sc.pos < p.sc.end {
		c := p.sc.src[p.sc.pos]
		if c == '}' {
			p.sc.pos += 1
			return
		}
		if c == '<' || c == '\n' {
			return
		}
		p.sc.pos += 1
	}
}

@(private = "file")
recover_header_close :: proc(p: ^Parser) {
	for p.sc.pos < p.sc.end {
		c := p.sc.src[p.sc.pos]
		if c == '}' {
			p.sc.pos += 1
			return
		}
		if c == '<' || c == '\n' || c == '{' {
			return
		}
		p.sc.pos += 1
	}
}

@(private = "file")
advance_loose_to_each_delim :: proc(p: ^Parser) #no_bounds_check {
	depth := 0
	for p.sc.pos < p.sc.end {
		b := p.sc.src[p.sc.pos]
		if depth == 0 {
			if b == '}' || b == ',' || b == '(' || b == '<' {
				return
			}
			if match_keyword_boundary(p.sc.src, p.sc.pos, "as") {
				return
			}
		}
		switch b {
		case '{', '(', '[':
			depth += 1
		case '}', ')', ']':
			if depth > 0 {
				depth -= 1
			}
		}
		p.sc.pos += 1
	}
}

@(private = "file")
advance_loose_to_await_delim :: proc(p: ^Parser) #no_bounds_check {
	depth := 0
	for p.sc.pos < p.sc.end {
		b := p.sc.src[p.sc.pos]
		if depth == 0 {
			if b == '}' || b == '<' {
				return
			}
			if match_keyword_boundary(p.sc.src, p.sc.pos, "then") || match_keyword_boundary(p.sc.src, p.sc.pos, "catch") {
				return
			}
		}
		switch b {
		case '{', '(', '[':
			depth += 1
		case '}', ')', ']':
			if depth > 0 {
				depth -= 1
			}
		}
		p.sc.pos += 1
	}
}

// Bounded probe (max 4096 bytes) for the last top-level `as` keyword before `}` / `,` / `{#`
// inside a multiline-capable `{#each}` header, allowing TS `as` assertions before Svelte's `as <pat>`.
@(private = "file", require_results)
find_last_as_in_each_header :: proc(src: string, start, end: int) -> (last_as_pos: int, found: bool) #no_bounds_check {
	MAX_PROBE_WINDOW :: 4096
	limit := min(end, start + MAX_PROBE_WINDOW)
	depth := 0
	i := start
	for i < limit {
		b := src[i]
		if depth == 0 {
			if b == '}' || b == ',' {
				break
			}
			if b == '{' {
				after_lbrace := html.simd_skip_html_ws(src, i + 1, limit)
				if after_lbrace < limit && src[after_lbrace] == '#' {
					break
				}
			}
			if b == 'a' && match_keyword_boundary(src, i, "as") {
				last_as_pos = i
				found = true
				i += 2
				continue
			}
		}
		// Do not let arrow `=>` decrement `<...>` generic depth.
		if b == '=' && i + 1 < limit && src[i + 1] == '>' {
			i += 2
			continue
		}
		switch b {
		case '{', '(', '[', '<':
			depth += 1
			i += 1
		case '}', ')', ']', '>':
			if depth > 0 {
				depth -= 1
			}
			i += 1
		case '\'', '"':
			q := b
			i += 1
			for i < limit {
				if src[i] == '\\' && i + 1 < limit {
					i += 2
					continue
				}
				if src[i] == q {
					i += 1
					break
				}
				i += 1
			}
		case '`':
			i += 1
			for i < limit {
				if src[i] == '\\' && i + 1 < limit {
					i += 2
					continue
				}
				if src[i] == '`' {
					i += 1
					break
				}
				i += 1
			}
		case '/':
			if i + 1 < limit && src[i + 1] == '/' {
				i += 2
				for i < limit && src[i] != '\n' && src[i] != '\r' {
					i += 1
				}
			} else if i + 1 < limit && src[i + 1] == '*' {
				i += 2
				closed := false
				for i + 1 < limit {
					if src[i] == '*' && src[i + 1] == '/' {
						i += 2
						closed = true
						break
					}
					i += 1
				}
				if !closed {
					break
				}
			} else {
				i += 1
			}
		case:
			i += 1
		}
	}
	return last_as_pos, found
}

// =============================================================================
// Small Utility Helpers
// =============================================================================

@(private = "file", require_results)
clamp_local_pos :: #force_inline proc "contextless" (p: ^Parser, host_off: u32) -> int {
	if host_off <= p.sc.base_offset {
		return 0
	}
	local := int(host_off - p.sc.base_offset)
	return min(local, p.sc.end)
}

@(private = "file", require_results)
skip_js_ws_and_comments :: proc "contextless" (p: ^Parser) -> bool {
	unterm, _ := sc_skip_tag_ws_and_comments(&p.sc)
	return !unterm
}

@(private = "file", require_results)
skip_ws_and_comments_from :: proc "contextless" (src: string, start, end: int) -> int {
	tmp := Scanner{src = src, pos = start, end = end}
	_, _ = sc_skip_tag_ws_and_comments(&tmp)
	return tmp.pos
}

@(private = "file", require_results)
expr_needs_clsx :: proc "contextless" (expr: js_ast.Expr) -> bool {
	cur := expr
	for {
		#partial switch e in cur {
		case ^js_ast.Paren_Expr:
			if e != nil {
				cur = e.expression
				continue
			}
		case ^js_ast.Ts_As_Expr:
			if e != nil {
				cur = e.expression
				continue
			}
		case ^js_ast.Ts_Satisfies_Expr:
			if e != nil {
				cur = e.expression
				continue
			}
		}
		break
	}
	#partial switch e in cur {
	case ^js_ast.Object_Expr, ^js_ast.Array_Expr:
		return e != nil
	}
	return false
}

@(private = "file", require_results)
attr_static_text :: proc "contextless" (attr: ^Attribute) -> (string, bool) {
	if attr == nil || !attr.has_value || len(attr.parts) != 1 {
		return "", false
	}
	if txt, ok := attr.parts[0].(^Text); ok && txt != nil {
		return txt.value, true
	}
	return "", false
}

@(private = "file", require_results)
attrs_has_name :: proc "contextless" (attrs: []Attr_Item, lower_name: string) -> bool {
	for item in attrs {
		if attr, ok := item.(^Attribute); ok && attr != nil && attr.lower_name == lower_name {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
attrs_have_html_encoding :: proc "contextless" (attrs: []Attr_Item) -> bool {
	for item in attrs {
		if attr, ok := item.(^Attribute); ok && attr != nil && attr.lower_name == "encoding" {
			if val, ok_v := attr_static_text(attr); ok_v {
				return html.ascii_eq_ignore_case(val, "text/html") || html.ascii_eq_ignore_case(val, "application/xhtml+xml")
			}
		}
	}
	return false
}

@(private = "file", require_results)
mark_attr_seen :: #force_inline proc(p: ^Parser, seen: ^Seen_Attrs, lower_name: string) -> bool #no_bounds_check {
	if len(lower_name) == 0 {
		return false
	}
	if intrinsics.likely(seen.overflow == nil) {
		n := seen.inline_len
		if n == 0 {
			seen.inline_buf[0] = lower_name
			seen.inline_len = 1
			return false
		}
		if n == 1 {
			if seen.inline_buf[0] == lower_name {
				return true
			}
			seen.inline_buf[1] = lower_name
			seen.inline_len = 2
			return false
		}
		for i in 0 ..< n {
			if seen.inline_buf[i] == lower_name {
				return true
			}
		}
		if intrinsics.likely(n < SEEN_ATTRS_INLINE_CAP) {
			seen.inline_buf[n] = lower_name
			seen.inline_len = n + 1
			return false
		}
		return _mark_attr_seen_overflow(p, seen, lower_name)
	}
	return _mark_attr_seen_map(p, seen.overflow, lower_name)
}

@(private = "file", cold, require_results)
_mark_attr_seen_overflow :: #force_no_inline proc(p: ^Parser, seen: ^Seen_Attrs, lower_name: string) -> bool {
	mp, aerr := arena.alloc(p.a, map[string]struct{})
	if aerr != nil {
		emit_oom(p)
		return false
	}
	m, merr := make(map[string]struct{}, SEEN_ATTRS_INLINE_CAP * 2, p.alloc)
	if merr != .None {
		emit_oom(p)
		return false
	}
	for i in 0 ..< seen.inline_len {
		_, _, _, ierr := map_entry(&m, seen.inline_buf[i])
		if ierr != .None {
			emit_oom(p)
			return false
		}
	}
	mp^ = m
	seen.overflow = mp
	return _mark_attr_seen_map(p, mp, lower_name)
}

@(private = "file", cold, require_results)
_mark_attr_seen_map :: #force_no_inline proc(p: ^Parser, m: ^map[string]struct{}, lower_name: string) -> bool {
	_, _, just_inserted, aerr := map_entry(m, lower_name)
	if aerr != .None {
		emit_oom(p)
		return false
	}
	return !just_inserted
}

@(private = "file", require_results)
validate_member_name :: proc "contextless" (name: string) -> bool #no_bounds_check {
	if len(name) == 0 || name[0] == '.' || name[len(name) - 1] == '.' {
		return false
	}
	for i := 1; i < len(name); i += 1 {
		if name[i] == '.' && name[i - 1] == '.' {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
validate_directive_name :: proc "contextless" (name: string) -> bool #no_bounds_check {
	if len(name) == 0 || name[0] == '.' || name[len(name) - 1] == '.' {
		return false
	}
	for i := 1; i < len(name); i += 1 {
		if name[i] == '.' && name[i - 1] == '.' {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
split_member_parts :: proc(p: ^Parser, name: string) -> []string #no_bounds_check {
	count := 1
	for i in 0 ..< len(name) {
		if name[i] == '.' {
			count += 1
		}
	}
	parts, err := arena.alloc_slice(p.a, string, count)
	if err != nil {
		emit_oom(p)
		return nil
	}
	idx := 0
	seg_start := 0
	for i := 0; i <= len(name); i += 1 {
		if i == len(name) || name[i] == '.' {
			parts[idx] = name[seg_start:i]
			idx += 1
			seg_start = i + 1
		}
	}
	return parts
}

@(private = "file", require_results)
find_byte :: proc "contextless" (s: string, target: u8) -> int #no_bounds_check {
	for i in 0 ..< len(s) {
		if s[i] == target {
			return i
		}
	}
	return -1
}

@(private = "file", require_results)
find_byte_from :: proc "contextless" (s: string, target: u8, from: int) -> int #no_bounds_check {
	for i := from; i < len(s); i += 1 {
		if s[i] == target {
			return i
		}
	}
	return -1
}

@(private = "file", require_results)
trim_ascii_ws :: proc "contextless" (s: string) -> string #no_bounds_check {
	lo := 0
	hi := len(s)
	for lo < hi && html.is_html_whitespace(s[lo]) {
		lo += 1
	}
	for hi > lo && html.is_html_whitespace(s[hi - 1]) {
		hi -= 1
	}
	return s[lo:hi]
}
