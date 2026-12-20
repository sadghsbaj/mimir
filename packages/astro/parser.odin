#+vet explicit-allocators
package mimir_astro

import "base:intrinsics"
import "core:mem"
import "core:strings"
import "mimir:arena"
import js_ast "mimir:ast"
import "mimir:diag"
import js_parser "mimir:parser"
import "mimir:source"
import sp "mimir:span"
import "mimir:syntax"
import css_ast "mimir_css:ast"
import css_parser "mimir_css:parser"
import css_syntax "mimir_css:syntax"
import html "../html"

@(private = "file")
Open_Kind :: enum u8 {
	Element,
	Component,
	Fragment,
	Slot,
}

@(private = "file")
Open_Entry :: struct {
	tag_name:   string,
	lower_name: string,
	open_span:  sp.Span,
	kind:       Open_Kind,
	ns:         Namespace,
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
	has_errors:             bool,
	oom_hit:                bool,
	recovery_limit_emitted: bool,
	depth_limit_emitted:    bool,
	seen_top_markup:        bool,
	no_expr_depth:          u32,
	non_hoistable_depth:    u32,
	expr_embed_depth:       u32,
	matched_close_span:     sp.Span,
	matched_close_valid:    bool,
	open_stack_base:        int,
	open_stack:             Scratch(Open_Entry),
	node_scratch:           Scratch(Node),
	attr_scratch:           Scratch(Attr_Item),
	scripts:                [dynamic]^Script_Block,
	styles:                 [dynamic]^Style_Block,
	js_sess:                ^js_parser.Embedded_Session,
	js_sess_pool:           Scratch(^js_parser.Embedded_Session),
	js_embed_level:         int,
	doc:                    ^Document,
}

// Hard cap on mutual JS <-> Astro expression embedding depth so even when `opts.max_depth == MAX_HARD_DEPTH`,
// mutual recursion across `mimir:parser` and `mimir_astro` cannot exhaust small worker/ASan stacks.
@(private = "file")
MAX_EXPR_EMBED_DEPTH :: u32(96)

// =============================================================================
// Public Entry Points
// =============================================================================

// Parse an Astro component (`Source_File`) into arena `a`.
@(require_results)
parse :: proc(
	a: ^arena.Arena,
	sf: ^source.Source_File,
	bag: ^diag.Diag_Bag = nil,
	opts: Parse_Options = ASTRO_OPTIONS_DEFAULT,
) -> Parse_Result {
	if a == nil {
		if bag != nil {
			diag.bag_push(bag, diag.Diagnostic{
				span      = sp.SPAN_EMPTY,
				source_id = sf.id if sf != nil else sp.SOURCE_ID_NONE,
				code      = diag.DIAG_X_ENGINE_OOM,
				severity  = .Error,
				flags     = {.Fatal},
				tag       = "astro.oom",
				hint      = "nil arena provided to Astro parser",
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
				code      = DIAG_H_ASTRO_FILE_TOO_LARGE,
				severity  = .Error,
				flags     = {.Fatal},
				tag       = "astro.file_too_large",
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
				tag       = "astro.oom",
				hint      = "arena exhausted allocating Astro Document",
			})
		}
		return Parse_Result{doc = nil, has_errors = true, oom_hit = true}
	}

	open_inline: [32]Open_Entry = ---
	node_inline: [64]Node = ---
	attr_inline: [16]Attr_Item = ---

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
		open_stack     = Scratch(Open_Entry){data = &open_inline[0], len = 0, cap = len(open_inline)},
		node_scratch   = Scratch(Node){data = &node_inline[0], len = 0, cap = len(node_inline)},
		attr_scratch   = Scratch(Attr_Item){data = &attr_inline[0], len = 0, cap = len(attr_inline)},
		doc            = doc,
	}
	p.scripts.allocator = alloc
	p.styles.allocator = alloc

	children := parse_document_body(&p)

	doc.children = children
	doc.scripts = p.scripts[:] if len(p.scripts) > 0 else nil
	doc.styles = p.styles[:] if len(p.styles) > 0 else nil
	doc.node_count = p.next_id
	doc.has_errors = p.has_errors
	doc.oom_hit = p.oom_hit

	return Parse_Result{
		doc        = doc,
		has_errors = p.has_errors,
		oom_hit    = p.oom_hit,
	}
}

// Convenience wrapper: parse a raw Astro source string into arena `a`.
@(require_results)
parse_string :: proc(
	a: ^arena.Arena,
	src: string,
	bag: ^diag.Diag_Bag = nil,
	opts: Parse_Options = ASTRO_OPTIONS_DEFAULT,
) -> Parse_Result {
	sf := source.Source_File{
		text = src,
		desc = source.Source_Descriptor{
			language    = .TypeScript,
			module_kind = .Module,
			host        = .Astro,
			extension   = .Astro,
			features    = {.TypeScript, .Embedded_Script},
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

@(private = "file", cold)
emit_oom :: #force_no_inline proc(p: ^Parser) {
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
			tag       = "astro.oom",
			hint      = "arena exhausted while parsing Astro document",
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
		hint      = hint,
		expected  = expected,
		found     = found,
	})
}

// Check if an embedded JS/TS parser hit arena OOM and propagate it into `p.oom_hit`.
@(private = "file")
check_js_oom :: proc(p: ^Parser, has_fatal: bool, bag_len_before: int, nil_ast: bool) {
	if !has_fatal || p.oom_hit {
		return
	}
	if p.bag != nil {
		for idx := len(p.bag.items) - 1; idx >= bag_len_before; idx -= 1 {
			if p.bag.items[idx].code == diag.DIAG_X_ENGINE_OOM {
				p.oom_hit = true
				p.has_errors = true
				return
			}
		}
	} else if nil_ast {
		emit_oom(p)
	}
}

// Record a syntax recovery step; returns false once `max_recoveries` is exhausted.
@(private = "file", require_results)
record_recovery :: proc(p: ^Parser, span: sp.Span) -> bool {
	p.recoveries += 1
	if p.recoveries > p.max_recoveries {
		if !p.recovery_limit_emitted {
			p.recovery_limit_emitted = true
			emit_error(p, DIAG_H_ASTRO_RECOVERY_LIMIT, span, "astro.recovery_limit", "maximum error recovery limit reached")
		}
		return false
	}
	return true
}

@(private = "file", require_results)
active_bag :: #force_inline proc "contextless" (p: ^Parser) -> ^diag.Diag_Bag {
	return nil if p.opts.loose else p.bag
}

@(private = "file", require_results)
alloc_node_raw :: #force_inline proc(p: ^Parser, $T: typeid, kind: Node_Kind, span: sp.Span, flags: Node_Flags = {}) -> ^T {
	if intrinsics.unlikely(p.oom_hit) {
		return nil
	}
	ptr, err := arena.alloc_uninit(p.a, T)
	if intrinsics.unlikely(err != nil) {
		emit_oom(p)
		return nil
	}
	ptr.header = Node_Header{
		span  = span,
		id    = next_node_id(p),
		kind  = kind,
		flags = flags,
	}
	return ptr
}

@(private = "file", require_results)
alloc_struct_raw :: #force_inline proc(p: ^Parser, $T: typeid) -> ^T {
	if intrinsics.unlikely(p.oom_hit) {
		return nil
	}
	ptr, err := arena.alloc_uninit(p.a, T)
	if intrinsics.unlikely(err != nil) {
		emit_oom(p)
		return nil
	}
	return ptr
}

@(private = "file", require_results)
alloc_node :: #force_inline proc(p: ^Parser, val: $T, kind: Node_Kind) -> ^T {
	if intrinsics.unlikely(p.oom_hit) {
		return nil
	}
	ptr, err := arena.alloc_uninit(p.a, T)
	if intrinsics.unlikely(err != nil) {
		emit_oom(p)
		return nil
	}
	ptr^ = val
	ptr.header.id = next_node_id(p)
	ptr.header.kind = kind
	return ptr
}

@(private = "file", require_results)
alloc_struct :: #force_inline proc(p: ^Parser, val: $T) -> ^T {
	if intrinsics.unlikely(p.oom_hit) {
		return nil
	}
	ptr, err := arena.alloc_uninit(p.a, T)
	if intrinsics.unlikely(err != nil) {
		emit_oom(p)
		return nil
	}
	ptr^ = val
	return ptr
}

@(private = "file", require_results)
clone_nodes :: #force_inline proc(p: ^Parser, items: []Node) -> []Node #no_bounds_check {
	n := len(items)
	if n == 0 || intrinsics.unlikely(p.oom_hit) {
		return nil
	}
	dst, err := arena.alloc_slice(p.a, Node, n)
	if intrinsics.unlikely(err != nil) {
		emit_oom(p)
		return nil
	}
	if n <= 4 {
		for i in 0 ..< n {
			dst[i] = items[i]
		}
	} else {
		copy(dst, items)
	}
	return dst
}

@(private = "file", require_results)
clone_attrs :: #force_inline proc(p: ^Parser, items: []Attr_Item) -> []Attr_Item #no_bounds_check {
	n := len(items)
	if n == 0 || intrinsics.unlikely(p.oom_hit) {
		return nil
	}
	dst, err := arena.alloc_slice(p.a, Attr_Item, n)
	if intrinsics.unlikely(err != nil) {
		emit_oom(p)
		return nil
	}
	if n <= 4 {
		for i in 0 ..< n {
			dst[i] = items[i]
		}
	} else {
		copy(dst, items)
	}
	return dst
}

@(private = "file", require_results)
ensure_js_session :: #force_inline proc(p: ^Parser) -> ^js_parser.Embedded_Session {
	if intrinsics.likely(p.js_embed_level == 0 && p.js_sess != nil) {
		return p.js_sess
	}
	return _init_js_session_slow(p)
}

@(private = "file", cold, require_results)
_init_js_session_slow :: #force_no_inline proc(p: ^Parser) -> ^js_parser.Embedded_Session {
	level := p.js_embed_level
	if level == 0 {
		if p.js_sess != nil {
			return p.js_sess
		}
		sess, err := arena.alloc_uninit(p.a, js_parser.Embedded_Session)
		if err != nil {
			emit_oom(p)
			return nil
		}
		js_parser.embedded_session_init(sess, p.a, p.host_sf, astro_expr_desc(), active_bag(p), astro_expr_parse_opts(p))
		p.js_sess = sess
		return sess
	}

	idx := level - 1
	if idx < p.js_sess_pool.len {
		return p.js_sess_pool.data[idx]
	}

	// Ensure every slot up to `idx` has a dedicated non-in-use Embedded_Session (O(1) re-entrancy,
	// avoiding recursive linked-list chaining inside `embedded_session_parse_expression_prefix`).
	for p.js_sess_pool.len <= idx {
		sess, err := arena.alloc_uninit(p.a, js_parser.Embedded_Session)
		if err != nil {
			emit_oom(p)
			return nil
		}
		js_parser.embedded_session_init(sess, p.a, p.host_sf, astro_expr_desc(), active_bag(p), astro_expr_parse_opts(p))
		if !scratch_push(p, &p.js_sess_pool, sess) {
			return nil
		}
	}
	return p.js_sess_pool.data[idx]
}

@(private = "file", require_results)
clamp_local_pos :: #force_inline proc "contextless" (p: ^Parser, host_off: u32) -> int {
	if host_off <= p.sc.base_offset {
		return 0
	}
	rel := int(host_off - p.sc.base_offset)
	if rel > p.sc.end {
		return p.sc.end
	}
	return rel
}

@(private = "file", require_results)
astro_expr_desc :: proc "contextless" () -> source.Source_Descriptor {
	return source.Source_Descriptor{
		language    = .TypeScript,
		module_kind = .Module,
		host        = .Astro,
		extension   = .Astro,
		features    = {.TypeScript, .Embedded_Expression},
	}
}

@(private = "file", require_results)
astro_expr_parse_opts :: proc "contextless" (p: ^Parser) -> js_parser.Parse_Options {
	return js_parser.Parse_Options{
		skip_module_record          = true,
		recovery_mode               = .Fail_Fast,
		host_primary_expr_hook      = _astro_host_expr_hook,
		host_primary_expr_user_data = rawptr(p),
	}
}

// =============================================================================
// Duplicate Attribute Set (Zero-Heap Inline <= 16, Arena Map Overflow)
// =============================================================================

@(private = "file", require_results)
seen_attrs_insert :: #force_inline proc(p: ^Parser, s: ^Seen_Attrs, key: string) -> (is_dup: bool) #no_bounds_check {
	if intrinsics.likely(s.overflow == nil) {
		n := s.inline_len
		if n == 0 {
			s.inline_buf[0] = key
			s.inline_len = 1
			return false
		}
		if n == 1 {
			if s.inline_buf[0] == key {
				return true
			}
			s.inline_buf[1] = key
			s.inline_len = 2
			return false
		}
		for i in 0 ..< n {
			if s.inline_buf[i] == key {
				return true
			}
		}
		if intrinsics.likely(n < SEEN_ATTRS_INLINE_CAP) {
			s.inline_buf[n] = key
			s.inline_len = n + 1
			return false
		}
		return _seen_attrs_insert_overflow(p, s, key)
	}
	return _seen_attrs_insert_map(p, s.overflow, key)
}

@(private = "file", cold, require_results)
_seen_attrs_insert_overflow :: #force_no_inline proc(p: ^Parser, s: ^Seen_Attrs, key: string) -> bool {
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
	for i in 0 ..< s.inline_len {
		_, _, _, ierr := map_entry(&m, s.inline_buf[i])
		if ierr != .None {
			emit_oom(p)
			return false
		}
	}
	mp^ = m
	s.overflow = mp
	return _seen_attrs_insert_map(p, mp, key)
}

@(private = "file", cold, require_results)
_seen_attrs_insert_map :: #force_no_inline proc(p: ^Parser, m: ^map[string]struct{}, key: string) -> bool {
	_, _, just_inserted, aerr := map_entry(m, key)
	if aerr != .None {
		emit_oom(p)
		return false
	}
	return !just_inserted
}

// =============================================================================
// Document Top-Level & Frontmatter Parsing
// =============================================================================

@(private = "file", require_results)
parse_document_body :: proc(p: ^Parser) -> []Node {
	base := p.node_scratch.len
	defer scratch_truncate(&p.node_scratch, base)

	// Phase 1: Check for optional leading frontmatter `--- ... ---`.
	// Leading whitespace and HTML comments (`<!-- ... -->`) are allowed before the opening fence.
	for !sc_at_eof(&p.sc) && !p.oom_hit {
		ws_start := p.sc.pos
		sc_skip_ws(&p.sc)
		if sc_at_eof(&p.sc) {
			if p.sc.pos > ws_start {
				if txt := make_text_node(p, ws_start, p.sc.pos, decode = false); txt != nil {
					_ = scratch_push(p, &p.node_scratch, Node(txt))
				}
			}
			break
		}

		// HTML comment before frontmatter.
		if sc_starts_with(&p.sc, "<!--") {
			if p.sc.pos > ws_start {
				if txt := make_text_node(p, ws_start, p.sc.pos, decode = false); txt != nil {
					_ = scratch_push(p, &p.node_scratch, Node(txt))
				}
			}
			if cmt := parse_html_comment(p); cmt != nil {
				_ = scratch_push(p, &p.node_scratch, Node(cmt))
			}
			continue
		}

		// Opening frontmatter fence `---`.
		if is_exact_fence_at(p.sc.src, p.sc.pos, p.sc.end) {
			parse_frontmatter(p)
			break
		}

		// Not frontmatter: rewind to before leading whitespace so template children preserve exact text.
		p.sc.pos = ws_start
		break
	}

	// Phase 2: Parse template children until EOF.
	parse_children_into_scratch(p, 0, .HTML, allow_top_missing_fm_check = (p.doc.frontmatter == nil))
	return clone_nodes(p, scratch_slice(&p.node_scratch, base))
}

@(private = "file")
parse_frontmatter :: proc(p: ^Parser) {
	open_start := p.sc.pos
	open_end := open_start + 3
	p.sc.pos = open_end

	scan := scan_frontmatter_body(p.sc.src, open_end, p.sc.end)
	p.sc.pos = scan.close_end

	open_fence_span := sc_span(&p.sc, open_start, open_end)
	content_span := sc_span(&p.sc, scan.content_start, scan.content_end)
	close_fence_span := sc_span(&p.sc, scan.close_start, scan.close_end) if scan.has_close else sp.SPAN_NONE
	raw := p.sc.src[scan.content_start:scan.content_end]

	node_flags: Node_Flags
	if scan.unterminated_comment {
		emit_error(
			p,
			DIAG_H_ASTRO_UNTERMINATED_JS_COMMENT,
			sc_span(&p.sc, scan.unterminated_comment_pos, scan.close_end),
			"astro.unterminated_js_comment",
			"unterminated /* block comment inside frontmatter",
			expected = "*/",
		)
	}
	if !scan.has_close {
		node_flags += {.Unclosed}
		emit_error(
			p,
			DIAG_H_ASTRO_UNCLOSED_FRONTMATTER,
			open_fence_span,
			"astro.unclosed_frontmatter",
			"frontmatter block is missing closing `---` fence",
			expected = "---",
		)
	}

	prog: ^js_ast.Program
	if p.opts.parse_frontmatter && !p.oom_hit {
		bag_before := len(p.bag.items) if p.bag != nil else 0
		fm_desc := source.descriptor_ts(.Module)
		fm_desc.host = .Astro
		fm_desc.extension = .Astro
		fm_desc.features = {.TypeScript, .Embedded_Script}
		js_res := js_parser.parse_section(
			p.a,
			p.host_sf,
			content_span,
			fm_desc,
			active_bag(p),
			js_parser.Parse_Options{
				skip_module_record            = true,
				allow_return_outside_function = true,
				recovery_mode                 = .Sync_Statements if p.opts.loose else .Fail_Fast,
			},
		)
		check_js_oom(p, js_res.has_fatal_error, bag_before, js_res.program == nil)
		prog = js_res.program
		if js_res.has_errors && !p.opts.loose {
			p.has_errors = true
		}
	}

	fm := alloc_node(p, Frontmatter{
		header           = Node_Header{span = sc_span(&p.sc, open_start, scan.close_end), flags = node_flags},
		open_fence_span  = open_fence_span,
		close_fence_span = close_fence_span,
		content_span     = content_span,
		raw              = raw,
		program          = prog,
		has_close_fence  = scan.has_close,
	}, .Frontmatter)
	if fm != nil {
		p.doc.frontmatter = fm
		p.doc.doc_flags += {.Has_Frontmatter}
	}
}

// =============================================================================
// Template Children Loop
// =============================================================================

// Check if `text` (at top-level before any markup when no frontmatter exists) contains a
// standalone `---` fence line indicating a missing opening frontmatter fence.
@(private = "file")
check_missing_frontmatter_open :: proc(p: ^Parser, text_start, text_end: int) {
	if p.doc.frontmatter != nil || p.seen_top_markup {
		return
	}
	src := p.sc.src
	seen_non_ws := false
	i := text_start
	for i < text_end {
		line_start := i
		// Skip leading spaces/tabs on this line.
		for i < text_end && (src[i] == ' ' || src[i] == '\t') {
			i += 1
		}
		if seen_non_ws && is_exact_fence_at(src, i, text_end) {
			after := i + 3
			for after < text_end && (src[after] == ' ' || src[after] == '\t') {
				after += 1
			}
			if after == text_end || src[after] == '\n' || src[after] == '\r' {
				emit_error(
					p,
					DIAG_H_ASTRO_MISSING_FRONTMATTER_OPEN,
					sc_span(&p.sc, i, i + 3),
					"astro.missing_frontmatter_open",
					"closing frontmatter fence `---` is missing an opening `---` fence",
					expected = "---",
				)
				// Mark so we only report once per file.
				p.seen_top_markup = true
				return
			}
		}
		// Advance to end of line, tracking if any non-ws byte appeared.
		for i < text_end && src[i] != '\n' && src[i] != '\r' {
			if !html.is_html_whitespace(src[i]) {
				seen_non_ws = true
			}
			i += 1
		}
		_ = line_start
		if i < text_end && src[i] == '\r' {
			i += 1
		}
		if i < text_end && src[i] == '\n' {
			i += 1
		}
	}
}

@(private = "file")
parse_children_into_scratch :: proc(
	p: ^Parser,
	depth: u32,
	ns: Namespace,
	allow_top_missing_fm_check := false,
) {
	allow_expr := p.no_expr_depth == 0
	stop_on_rbrace := p.expr_embed_depth > 0

	for !sc_at_eof(&p.sc) && !p.oom_hit {
		b := sc_peek(&p.sc)

		// Inside embedded `{ ... <tag> ... }` markup, an unescaped `}` terminates the
		// embedded markup cleanly so `js_parser` sees `Host_Stop` and outer tags stay intact.
		if stop_on_rbrace && b == '}' {
			break
		}

		// Expression `{...}` (disabled inside `<math>`).
		if b == '{' && allow_expr {
			if depth == 0 {
				p.seen_top_markup = true
			}
			if expr_node := parse_expression(p, depth); expr_node != nil {
				if !scratch_push(p, &p.node_scratch, Node(expr_node)) {
					break
				}
			}
			continue
		}

		// Markup starting with `<` (most common cases first: `</`, `<tag`, `<!`, `<>`).
		if b == '<' {
			b1 := sc_peek(&p.sc, 1)

			// Closing tag `</...>`.
			if b1 == '/' {
				if handle_end_tag(p, depth) {
					break
				}
				continue
			}

			// Start tag `<tagname ...>` (>95% of non-closing `<`).
			if intrinsics.likely(html.is_ascii_alpha(b1) || b1 == '_' || b1 == '$') {
				if depth == 0 {
					p.seen_top_markup = true
				}
				if node, ok := parse_start_tag(p, depth, ns); ok {
					if !scratch_push(p, &p.node_scratch, node) {
						break
					}
				}
				continue
			}

			// Comment `<!-- ... -->` or Doctype `<!DOCTYPE ...>` or bogus `<!...>`.
			if b1 == '!' {
				if sc_starts_with(&p.sc, "<!--") {
					if cmt := parse_html_comment(p); cmt != nil {
						if !scratch_push(p, &p.node_scratch, Node(cmt)) {
							break
						}
					}
					continue
				}
				if sc_starts_with_ci(&p.sc, "<!doctype") {
					if depth == 0 {
						p.seen_top_markup = true
					}
					if dt := parse_doctype(p); dt != nil {
						if !scratch_push(p, &p.node_scratch, Node(dt)) {
							break
						}
					}
					continue
				}
			}

			// Fragment shorthand `<>`.
			if b1 == '>' {
				if depth == 0 {
					p.seen_top_markup = true
				}
				if frag := parse_fragment_shorthand(p, depth, ns, has_erroneous_attrs = false); frag != nil {
					if !scratch_push(p, &p.node_scratch, Node(frag)) {
						break
					}
				}
				continue
			}

			// Fragment shorthand with erroneous attributes `< slot="named">...`
			if html.is_html_whitespace(b1) && _looks_like_fragment_shorthand_with_attrs(p.sc.src, p.sc.pos, p.sc.end) {
				if depth == 0 {
					p.seen_top_markup = true
				}
				if frag := parse_fragment_shorthand(p, depth, ns, has_erroneous_attrs = true); frag != nil {
					if !scratch_push(p, &p.node_scratch, Node(frag)) {
						break
					}
				}
				continue
			}

			// Stray `<` (e.g. `1 < 2`): scan as part of a text node.
		}

		// Plain text run (consume at least 1 byte to guarantee progress; fused SIMD `&`/`\r` check).
		text_start := p.sc.pos
		if b == '<' || (b == '{' && !allow_expr) {
			p.sc.pos += 1
		}
		stop_pos, needs_decode := simd_find_astro_text_stop_with_ent(p.sc.src, p.sc.pos, p.sc.end, allow_expr, stop_on_rbrace)
		if stop_pos == text_start {
			stop_pos += 1
			c0 := p.sc.src[text_start]
			needs_decode = c0 == '&' || c0 == '\r'
		}
		p.sc.pos = stop_pos
		if allow_top_missing_fm_check && depth == 0 {
			check_missing_frontmatter_open(p, text_start, p.sc.pos)
		}
		if txt := make_text_node(p, text_start, p.sc.pos, decode = needs_decode); txt != nil {
			if !scratch_push(p, &p.node_scratch, Node(txt)) {
				break
			}
		}
	}
}

@(private = "file", require_results)
make_text_node :: #force_inline proc(p: ^Parser, start, end: int, decode: bool) -> ^Text {
	raw := p.sc.src[start:end]
	decoded := raw
	has_entities := false
	flags: Node_Flags
	if intrinsics.unlikely(decode) && !p.oom_hit {
		dec, had_ent, derr := html.decode_html_entities(raw, in_attr = false, allocator = p.alloc)
		if derr != .None {
			emit_oom(p)
		} else {
			decoded = dec
			has_entities = had_ent
			if had_ent {
				flags += {.Has_Entities}
			}
		}
	}
	txt := alloc_node_raw(p, Text, .Text, sc_span(&p.sc, start, end), flags)
	if intrinsics.likely(txt != nil) {
		txt.raw = raw
		txt.decoded = decoded
		txt.has_entities = has_entities
	}
	return txt
}

@(private = "file", require_results)
parse_html_comment :: proc(p: ^Parser) -> ^Comment {
	start := p.sc.pos
	p.sc.pos += 4 // skip `<!--`
	data_start := p.sc.pos
	closed := false
	data_end := p.sc.end

	for p.sc.pos + 2 < p.sc.end {
		p.sc.pos = html.simd_find_comment_dash(p.sc.src, p.sc.pos, p.sc.end)
		if p.sc.pos + 2 < p.sc.end &&
		   p.sc.src[p.sc.pos] == '-' &&
		   p.sc.src[p.sc.pos + 1] == '-' &&
		   p.sc.src[p.sc.pos + 2] == '>' {
			data_end = p.sc.pos
			p.sc.pos += 3
			closed = true
			break
		}
		p.sc.pos += 1
	}

	flags: Node_Flags
	if !closed {
		p.sc.pos = p.sc.end
		flags += {.Unclosed}
		emit_error(
			p,
			DIAG_H_ASTRO_UNCLOSED_COMMENT,
			sc_span(&p.sc, start, p.sc.pos),
			"astro.unclosed_comment",
			"unclosed HTML comment",
			expected = "-->",
		)
	}

	return alloc_node(p, Comment{
		header       = Node_Header{span = sc_span(&p.sc, start, p.sc.pos), flags = flags},
		raw          = p.sc.src[data_start:data_end],
		comment_kind = .Html,
	}, .Comment)
}

@(private = "file", require_results)
parse_doctype :: proc(p: ^Parser) -> ^Doctype {
	start := p.sc.pos
	p.sc.pos += 9 // skip `<!doctype`
	sc_skip_ws(&p.sc)
	name_start := p.sc.pos
	for !sc_at_eof(&p.sc) && !html.is_html_whitespace(sc_peek(&p.sc)) && sc_peek(&p.sc) != '>' {
		p.sc.pos += 1
	}
	name := p.sc.src[name_start:p.sc.pos]

	closed := false
	for !sc_at_eof(&p.sc) {
		if sc_peek(&p.sc) == '>' {
			p.sc.pos += 1
			closed = true
			break
		}
		p.sc.pos += 1
	}

	flags: Node_Flags
	if !closed {
		flags += {.Unclosed}
		emit_error(p, DIAG_H_ASTRO_UNCLOSED_TAG, sc_span(&p.sc, start, p.sc.pos), "astro.unclosed_doctype", "unclosed <!DOCTYPE> declaration", expected = ">")
	}

	dt := alloc_node(p, Doctype{
		header = Node_Header{span = sc_span(&p.sc, start, p.sc.pos), flags = flags},
		name   = name,
		raw    = p.sc.src[start:p.sc.pos],
	}, .Doctype)
	if dt != nil && p.doc.doctype == nil {
		p.doc.doctype = dt
	}
	return dt
}

// =============================================================================
// Start Tag, Fragment, Slot, Script, Style, Component & Element Parsing
// =============================================================================

@(private = "file", require_results)
_looks_like_fragment_shorthand_with_attrs :: proc "contextless" (src: string, lt_pos, end: int) -> bool #no_bounds_check {
	if lt_pos + 2 >= end || src[lt_pos] != '<' || !html.is_html_whitespace(src[lt_pos + 1]) {
		return false
	}
	i := html.simd_skip_html_ws(src, lt_pos + 1, end)
	if i >= end {
		return false
	}
	b := src[i]
	if !(html.is_ascii_alpha(b) || b == '{' || b == '@' || b == ':') {
		return false
	}
	saw_attr_marker := false
	for i < end {
		c := src[i]
		if c == '<' {
			return false
		}
		if c == '>' {
			return saw_attr_marker
		}
		if c == '=' || c == '{' {
			saw_attr_marker = true
		}
		if c == '"' || c == '\'' {
			q := c
			i += 1
			for i < end && src[i] != q {
				i += 1
			}
			if i < end {
				i += 1
			}
			continue
		}
		i += 1
	}
	return false
}

@(private = "file", require_results)
parse_fragment_shorthand :: proc(
	p: ^Parser,
	depth: u32,
	ns: Namespace,
	has_erroneous_attrs: bool,
) -> ^Fragment {
	open_start := p.sc.pos
	p.sc.pos += 1 // skip `<`

	self_closing := false
	open_unclosed := false
	if has_erroneous_attrs {
		_, self_closing, open_unclosed, _ = parse_tag_attrs(p, is_component = true)
		emit_error(
			p,
			DIAG_H_ASTRO_FRAGMENT_SHORTHAND_ATTRS,
			sc_span(&p.sc, open_start, p.sc.pos),
			"astro.fragment_shorthand_attrs",
			"<> fragment shorthand cannot have attributes; use <Fragment ...> instead",
			expected = "<Fragment>",
		)
	} else {
		p.sc.pos += 1 // skip `>`
	}
	open_span := sc_span(&p.sc, open_start, p.sc.pos)

	if depth + 1 > p.max_depth {
		if !p.depth_limit_emitted {
			p.depth_limit_emitted = true
			emit_error(p, DIAG_H_ASTRO_DEPTH_LIMIT, open_span, "astro.depth_limit", "maximum nesting depth exceeded")
		}
		return alloc_node(p, Fragment{
			header      = Node_Header{span = open_span, flags = {.Unclosed}},
			open_span   = open_span,
			close_span  = sp.SPAN_NONE,
			is_implicit = false,
		}, .Fragment)
	}

	flags: Node_Flags
	close_span := sp.SPAN_NONE
	children: []Node

	if self_closing {
		flags += {.Self_Closing}
	} else if open_unclosed {
		flags += {.Unclosed}
	} else {
		stack_idx := p.open_stack.len
		if !scratch_push(p, &p.open_stack, Open_Entry{
			kind       = .Fragment,
			tag_name   = "",
			lower_name = "",
			ns         = ns,
			open_span  = open_span,
		}) {
			return nil
		}

		cbase := p.node_scratch.len
		parse_children_into_scratch(p, depth + 1, ns)
		children = clone_nodes(p, scratch_slice(&p.node_scratch, cbase))
		scratch_truncate(&p.node_scratch, cbase)

		// Check if matching `</>` closed us.
		if p.open_stack.len == stack_idx + 1 {
			if intrinsics.likely(p.matched_close_valid) {
				close_span = p.matched_close_span
				p.matched_close_valid = false
			} else if sc_starts_with(&p.sc, "</>") {
				cstart := p.sc.pos
				p.sc.pos += 3
				close_span = sc_span(&p.sc, cstart, p.sc.pos)
			} else {
				flags += {.Unclosed}
				emit_error(p, DIAG_H_ASTRO_UNCLOSED_ELEMENT, open_span, "astro.unclosed_fragment", "unclosed <> fragment", expected = "</>")
			}
			scratch_truncate(&p.open_stack, stack_idx)
		} else {
			// Already unwound by an enclosing mismatched end tag; emit unclosed diagnostic.
			flags += {.Unclosed}
			emit_error(p, DIAG_H_ASTRO_UNCLOSED_ELEMENT, open_span, "astro.unclosed_fragment", "unclosed <> fragment", expected = "</>")
		}
	}

	return alloc_node(p, Fragment{
		header      = Node_Header{span = sc_span(&p.sc, open_start, p.sc.pos), flags = flags},
		open_span   = open_span,
		close_span  = close_span,
		children    = children,
		is_implicit = false,
	}, .Fragment)
}

@(private = "file", require_results)
parse_start_tag :: proc(p: ^Parser, depth: u32, ns: Namespace) -> (Node, bool) {
	open_start := p.sc.pos
	p.sc.pos += 1 // skip `<`
	name_start := p.sc.pos
	name_end, nflags := scan_tag_name_fast(p.sc.src, name_start, p.sc.end)
	p.sc.pos = name_end
	if intrinsics.unlikely(name_end == name_start) {
		emit_error(p, DIAG_H_ASTRO_INVALID_TAG_NAME, sc_span(&p.sc, open_start, name_end), "astro.invalid_tag_name", "expected tag name after `<`")
		return nil, false
	}

	name := p.sc.src[name_start:name_end]
	name_span := sc_span(&p.sc, name_start, name_end)

	b0 := name[0]
	is_comp := false
	is_frag_named := false
	is_member := false
	if intrinsics.unlikely((b0 >= 'A' && b0 <= 'Z') || (nflags & (NAME_FLAG_DOT | NAME_FLAG_COLON)) != 0) {
		is_comp, is_frag_named, is_member = classify_component_name(name)
	}

	if is_comp {
		comp := parse_component(p, depth, ns, open_start, name_span, name, is_frag_named, is_member)
		if comp != nil {
			return comp, true
		}
		return nil, false
	}

	name_lower := name
	if intrinsics.unlikely((nflags & NAME_FLAG_UPPER) != 0) {
		low, oom := ascii_lower_in_arena(p.a, name)
		if oom {
			emit_oom(p)
		}
		name_lower = low
	}

	// Single-length-gated dispatch for special Astro blocks (`<script>`, `<style>`, `<slot>`).
	if len(name_lower) == 6 && name_lower == "script" {
		blk := parse_script_block(p, open_start, name_span)
		if blk != nil {
			return blk, true
		}
		return nil, false
	}
	if len(name_lower) == 5 && name_lower == "style" {
		blk := parse_style_block(p, open_start, name_span)
		if blk != nil {
			return blk, true
		}
		return nil, false
	}
	if len(name_lower) == 4 && name_lower == "slot" {
		sl := parse_slot_element(p, depth, ns, open_start, name_span)
		if sl != nil {
			return sl, true
		}
		return nil, false
	}

	// Standard HTML / SVG / MathML / Custom Element
	el := parse_element(p, depth, ns, open_start, name_span, name, name_lower, (nflags & NAME_FLAG_HYPHEN) != 0)
	if el != nil {
		return el, true
	}
	return nil, false
}

// =============================================================================
// `<script>` Block Parsing & Classification
// =============================================================================

@(private = "file", require_results)
_is_js_mime :: proc "contextless" (mime: string) -> bool {
	if len(mime) == 0 {
		return true
	}
	return html.ascii_eq_ignore_case(mime, "text/javascript") ||
		html.ascii_eq_ignore_case(mime, "application/javascript") ||
		html.ascii_eq_ignore_case(mime, "text/ecmascript") ||
		html.ascii_eq_ignore_case(mime, "application/ecmascript")
}

@(private = "file", require_results)
_is_json_mime :: proc "contextless" (mime: string) -> bool {
	return html.ascii_eq_ignore_case(mime, "application/json") ||
		html.ascii_eq_ignore_case(mime, "application/ld+json") ||
		html.ascii_eq_ignore_case(mime, "importmap") ||
		html.ascii_eq_ignore_case(mime, "speculationrules")
}

@(private = "file", require_results)
parse_script_block :: proc(p: ^Parser, open_start: int, name_span: sp.Span) -> ^Script_Block {
	_ = name_span
	attrs, self_closing, open_unclosed, _ := parse_tag_attrs(p, is_component = false)
	open_span := sc_span(&p.sc, open_start, p.sc.pos)

	has_is_raw := false
	has_is_inline := false
	has_define_vars := false
	has_rerun := false
	has_set_html_or_text := false
	has_type := false
	type_val := ""
	type_is_dynamic := false
	src_static := ""
	has_src := false
	src_is_static := false
	non_comment_attr_count := 0

	for item in attrs {
		switch it in item {
		case ^Tag_Comment:
			continue
		case ^Directive:
			if it == nil {
				continue
			}
			non_comment_attr_count += 1
			#partial switch it.prefix {
			case .Is_Raw:
				has_is_raw = true
			case .Is_Inline:
				has_is_inline = true
			case .Define_Vars:
				has_define_vars = true
			case .Set_Html, .Set_Text:
				has_set_html_or_text = true
			}
		case ^Attribute:
			if it == nil {
				continue
			}
			non_comment_attr_count += 1
			if it.name_lower == "type" {
				has_type = true
				if it.value_kind == .Quoted || it.value_kind == .Unquoted {
					type_val = strings.trim_space(it.decoded_value)
				} else {
					type_is_dynamic = true
				}
			} else if it.name_lower == "src" {
				has_src = true
				if it.value_kind == .Quoted || it.value_kind == .Unquoted {
					src_static = it.decoded_value
					src_is_static = true
				}
			} else if it.name_lower == "data-astro-rerun" {
				has_rerun = true
			}
		case ^Spread_Attribute, ^Shorthand_Attribute:
			non_comment_attr_count += 1
		}
	}

	in_non_hoist := p.non_hoistable_depth > 0
	script_kind := Script_Kind.Inline_JS
	is_hoisted := false
	is_inline_explicit := has_is_inline
	is_inline_implicit := false

	if has_is_raw {
		script_kind = .Raw
	} else if has_is_inline {
		if has_type && !type_is_dynamic {
			if html.ascii_eq_ignore_case(type_val, "module") {
				script_kind = .Module_JS
			} else if _is_json_mime(type_val) {
				script_kind = .Json
			} else if _is_js_mime(type_val) {
				script_kind = .Inline_JS
			} else {
				script_kind = .Unknown
			}
		} else {
			script_kind = .Inline_JS
		}
	} else if has_type && !type_is_dynamic {
		if _is_json_mime(type_val) {
			script_kind = .Json
			is_inline_implicit = true
		} else if html.ascii_eq_ignore_case(type_val, "module") {
			script_kind = .Module_JS
			if non_comment_attr_count == 1 && !in_non_hoist {
				is_hoisted = true
			} else {
				is_inline_implicit = true
			}
		} else if _is_js_mime(type_val) {
			script_kind = .Inline_JS
			is_inline_implicit = true
		} else {
			script_kind = .Unknown
			is_inline_implicit = true
		}
	} else if has_define_vars || has_rerun || has_set_html_or_text {
		script_kind = .Inline_JS
		is_inline_implicit = true
	} else if non_comment_attr_count == 0 {
		script_kind = .Processed_Module
		if !in_non_hoist {
			is_hoisted = true
		} else {
			is_inline_implicit = true
		}
	} else if non_comment_attr_count == 1 && has_src && src_is_static {
		script_kind = .Processed_Module
		if !in_non_hoist {
			is_hoisted = true
		} else {
			is_inline_implicit = true
		}
	} else {
		script_kind = .Inline_JS
		is_inline_implicit = true
	}

	body_start := p.sc.pos
	body_end := body_start
	close_span := sp.SPAN_NONE
	flags: Node_Flags

	if self_closing {
		flags += {.Self_Closing}
	} else if open_unclosed {
		flags += {.Unclosed}
	} else {
		cstart, cend: int
		found: bool
		if has_is_raw || script_kind == .Json || script_kind == .Unknown {
			cstart, cend, found = scan_rawtext_close_tag(p.sc.src, body_start, p.sc.end, "script")
		} else {
			cstart, cend, found = scan_script_close_tag(p.sc.src, body_start, p.sc.end)
		}
		body_end = cstart
		if found {
			p.sc.pos = cend
			close_span = sc_span(&p.sc, cstart, cend)
		} else {
			p.sc.pos = p.sc.end
			flags += {.Unclosed}
			emit_error(p, DIAG_H_ASTRO_UNCLOSED_ELEMENT, open_span, "astro.unclosed_script", "unclosed <script> tag", expected = "</script>")
		}
	}

	body_span := sc_span(&p.sc, body_start, body_end)
	raw := p.sc.src[body_start:body_end]

	prog: ^js_ast.Program
	should_parse_js := p.opts.parse_scripts && !self_closing && !has_set_html_or_text && !p.oom_hit &&
		(script_kind == .Processed_Module || script_kind == .Module_JS || script_kind == .Inline_JS)
	if should_parse_js && body_end > body_start {
		bag_before := len(p.bag.items) if p.bag != nil else 0
		sec_desc: source.Source_Descriptor
		switch script_kind {
		case .Processed_Module:
			sec_desc = source.descriptor_ts(.Module)
			sec_desc.features = {.TypeScript, .Embedded_Script}
		case .Module_JS:
			sec_desc = source.descriptor_js(.Module)
			sec_desc.features = {.Embedded_Script}
		case .Inline_JS, .Json, .Raw, .Unknown:
			// Note: `define:vars` scripts can be typed TypeScript in Astro check mode,
			// while classic inline JS scripts are a strict subset of TypeScript in `.Script` mode.
			if has_define_vars {
				sec_desc = source.descriptor_ts(.Script)
				sec_desc.features = {.TypeScript, .Embedded_Script}
			} else {
				sec_desc = source.descriptor_js(.Script)
				sec_desc.features = {.Embedded_Script}
			}
		}
		sec_desc.host = .Astro
		sec_desc.extension = .Astro

		js_res := js_parser.parse_section(
			p.a,
			p.host_sf,
			body_span,
			sec_desc,
			active_bag(p),
			js_parser.Parse_Options{
				skip_module_record = true,
				recovery_mode      = .Sync_Statements if p.opts.loose else .Fail_Fast,
			},
		)
		check_js_oom(p, js_res.has_fatal_error, bag_before, js_res.program == nil)
		prog = js_res.program
		if js_res.has_errors && !p.opts.loose {
			p.has_errors = true
		}
	}

	blk := alloc_node(p, Script_Block{
		header                   = Node_Header{span = sc_span(&p.sc, open_start, p.sc.pos), flags = flags},
		open_span                = open_span,
		close_span               = close_span,
		body_span                = body_span,
		raw                      = raw,
		attrs                    = attrs,
		program                  = prog,
		script_kind              = script_kind,
		src_static               = src_static,
		is_hoisted               = is_hoisted,
		is_inline_explicit       = is_inline_explicit,
		is_inline_implicit       = is_inline_implicit,
		has_define_vars          = has_define_vars,
		has_rerun                = has_rerun,
		in_non_hoistable_context = in_non_hoist,
	}, .Script_Block)
	if blk != nil {
		if _, aerr := append(&p.scripts, blk); aerr != nil {
			emit_oom(p)
		}
	}
	return blk
}

// =============================================================================
// `<style>` Block Parsing & Classification
// =============================================================================

@(private = "file", require_results)
parse_style_block :: proc(p: ^Parser, open_start: int, name_span: sp.Span) -> ^Style_Block {
	_ = name_span
	attrs, self_closing, open_unclosed, _ := parse_tag_attrs(p, is_component = false)
	open_span := sc_span(&p.sc, open_start, p.sc.pos)

	is_global := false
	is_inline := false
	has_define_vars := false
	has_set_html_or_text := false
	lang := ""
	lang_is_dynamic := false

	for item in attrs {
		#partial switch it in item {
		case ^Directive:
			if it == nil {
				continue
			}
			#partial switch it.prefix {
			case .Is_Global:
				is_global = true
			case .Is_Inline:
				is_inline = true
			case .Define_Vars:
				has_define_vars = true
			case .Set_Html, .Set_Text:
				has_set_html_or_text = true
			}
		case ^Attribute:
			if it == nil {
				continue
			}
			if it.name_lower == "lang" {
				if it.value_kind == .Quoted || it.value_kind == .Unquoted {
					lang = strings.trim_space(it.decoded_value)
				} else if it.value_kind == .Expression || it.value_kind == .Template_Literal {
					lang_is_dynamic = true
				}
			}
		}
	}

	in_non_hoist := p.non_hoistable_depth > 0
	is_extracted := !is_inline && !has_set_html_or_text && !in_non_hoist
	is_scoped := is_extracted && !is_global

	if is_scoped {
		p.doc.doc_flags += {.Has_Scoped_Style}
	}
	if is_global {
		p.doc.doc_flags += {.Has_Global_Style}
	}

	body_start := p.sc.pos
	body_end := body_start
	close_span := sp.SPAN_NONE
	flags: Node_Flags

	if self_closing {
		flags += {.Self_Closing}
	} else if open_unclosed {
		flags += {.Unclosed}
	} else {
		cstart, cend, found := scan_style_close_tag(p.sc.src, body_start, p.sc.end)
		body_end = cstart
		if found {
			p.sc.pos = cend
			close_span = sc_span(&p.sc, cstart, cend)
		} else {
			p.sc.pos = p.sc.end
			flags += {.Unclosed}
			emit_error(p, DIAG_H_ASTRO_UNCLOSED_ELEMENT, open_span, "astro.unclosed_style", "unclosed <style> tag", expected = "</style>")
		}
	}

	body_span := sc_span(&p.sc, body_start, body_end)
	raw := p.sc.src[body_start:body_end]

	sheet: ^css_ast.Stylesheet
	is_plain_css := !lang_is_dynamic && (len(lang) == 0 || html.ascii_eq_ignore_case(lang, "css"))
	if p.opts.parse_styles && is_plain_css && !self_closing && !has_set_html_or_text && !p.oom_hit {
		css_opts := css_parser.Css_Parse_Options{
			source_opts = css_syntax.Css_Source_Options{
				embedding = .Embedded_Style,
				dialects  = {.Svelte_Compat},
			},
			host_stop_tag = "</style>",
		}
		css_res := css_parser.parse_section(p.a, p.host_sf, body_span, active_bag(p), css_opts)
		sheet = css_res.sheet
		if css_res.oom_hit {
			emit_oom(p)
		} else if css_res.has_errors && !p.opts.loose {
			p.has_errors = true
		}
	}

	blk := alloc_node(p, Style_Block{
		header                   = Node_Header{span = sc_span(&p.sc, open_start, p.sc.pos), flags = flags},
		open_span                = open_span,
		close_span               = close_span,
		body_span                = body_span,
		raw                      = raw,
		lang                     = lang,
		lang_is_dynamic          = lang_is_dynamic,
		attrs                    = attrs,
		stylesheet               = sheet,
		is_scoped                = is_scoped,
		is_global                = is_global,
		is_inline                = is_inline,
		is_extracted             = is_extracted,
		has_define_vars          = has_define_vars,
		in_non_hoistable_context = in_non_hoist,
	}, .Style_Block)
	if blk != nil {
		if _, aerr := append(&p.styles, blk); aerr != nil {
			emit_oom(p)
		}
	}
	return blk
}

// =============================================================================
// `<slot>`, `<Component>`, and `<Element>` Parsing
// =============================================================================

@(private = "file", require_results)
parse_slot_element :: proc(
	p: ^Parser,
	depth: u32,
	ns: Namespace,
	open_start: int,
	name_span: sp.Span,
) -> ^Slot {
	attrs, self_closing, open_unclosed, _ := parse_tag_attrs(p, is_component = false)
	open_span := sc_span(&p.sc, open_start, p.sc.pos)
	p.doc.doc_flags += {.Has_Slot}

	name_attr := ""
	has_dynamic_name := false
	is_inline := false
	for item in attrs {
		#partial switch it in item {
		case ^Directive:
			if it != nil && it.prefix == .Is_Inline {
				is_inline = true
			}
		case ^Attribute:
			if it != nil && it.name_lower == "name" {
				if it.value_kind == .Quoted || it.value_kind == .Unquoted {
					name_attr = it.decoded_value
				} else if it.value_kind == .Expression || it.value_kind == .Template_Literal {
					has_dynamic_name = true
				}
			}
		}
	}

	flags: Node_Flags
	close_span := sp.SPAN_NONE
	children: []Node

	if self_closing {
		flags += {.Self_Closing}
	} else if open_unclosed {
		flags += {.Unclosed}
	} else if depth + 1 > p.max_depth {
		if !p.depth_limit_emitted {
			p.depth_limit_emitted = true
			emit_error(p, DIAG_H_ASTRO_DEPTH_LIMIT, open_span, "astro.depth_limit", "maximum nesting depth exceeded")
		}
		flags += {.Unclosed}
	} else {
		children, close_span, flags = parse_element_children(p, depth, ns, Open_Entry{
			kind       = .Slot,
			tag_name   = "slot",
			lower_name = "slot",
			ns         = ns,
			open_span  = open_span,
		})
	}

	return alloc_node(p, Slot{
		header           = Node_Header{span = sc_span(&p.sc, open_start, p.sc.pos), flags = flags},
		open_span        = open_span,
		close_span       = close_span,
		name_span        = name_span,
		name_attr        = name_attr,
		has_dynamic_name = has_dynamic_name,
		attrs            = attrs,
		children         = children,
		is_self_closing  = self_closing,
		is_inline        = is_inline,
	}, .Slot)
}

@(private = "file", require_results)
parse_component :: proc(
	p: ^Parser,
	depth: u32,
	ns: Namespace,
	open_start: int,
	name_span: sp.Span,
	name: string,
	is_frag_named: bool,
	is_member: bool,
) -> ^Component {
	attrs, self_closing, open_unclosed, is_raw := parse_tag_attrs(p, is_component = true)
	open_span := sc_span(&p.sc, open_start, p.sc.pos)

	flags: Node_Flags
	close_span := sp.SPAN_NONE
	children: []Node

	if self_closing {
		flags += {.Self_Closing}
	} else if open_unclosed {
		flags += {.Unclosed}
	} else if is_raw {
		flags += {.Raw_Text}
		children, close_span, flags = parse_raw_children(p, open_span, name, case_sensitive = true, base_flags = flags)
	} else if depth + 1 > p.max_depth {
		if !p.depth_limit_emitted {
			p.depth_limit_emitted = true
			emit_error(p, DIAG_H_ASTRO_DEPTH_LIMIT, open_span, "astro.depth_limit", "maximum nesting depth exceeded")
		}
		flags += {.Unclosed}
	} else {
		children, close_span, flags = parse_element_children(p, depth, ns, Open_Entry{
			kind       = .Component,
			tag_name   = name,
			lower_name = name,
			ns         = ns,
			open_span  = open_span,
		})
	}

	comp := alloc_node_raw(p, Component, .Component, sc_span(&p.sc, open_start, p.sc.pos), flags)
	if intrinsics.likely(comp != nil) {
		comp.open_span = open_span
		comp.close_span = close_span
		comp.name = name
		comp.name_span = name_span
		comp.attrs = attrs
		comp.children = children
		comp.is_self_closing = self_closing
		comp.is_fragment_named = is_frag_named
		comp.is_member_expr = is_member
		comp.is_raw = is_raw
	}
	return comp
}

@(private = "file", require_results)
parse_element :: proc(
	p: ^Parser,
	depth: u32,
	parent_ns: Namespace,
	open_start: int,
	name_span: sp.Span,
	name: string,
	name_lower: string,
	is_custom: bool,
) -> ^Element {
	attrs, self_closing, open_unclosed, has_is_raw := parse_tag_attrs(p, is_component = false)
	open_span := sc_span(&p.sc, open_start, p.sc.pos)

	// Single O(1) HTML tag classification instead of ~10 sequential string compares per element.
	known := html.classify_known_tag(name_lower)
	ns := parent_ns
	if intrinsics.unlikely(known == .Svg) {
		ns = .SVG
	} else if intrinsics.unlikely(known == .Math) {
		ns = .MathML
	}

	if intrinsics.unlikely(known == .Template) {
		p.doc.doc_flags += {.Has_Template_Element}
	}

	is_void := false
	is_raw := has_is_raw
	is_rcdata := false
	if ns == .HTML {
		if known != .Unknown {
			cm := html.KNOWN_CONTENT_MODEL[known]
			is_void = cm == .Void
			if !is_raw {
				is_raw = cm == .Raw_Text || cm == .Plaintext
				is_rcdata = cm == .Rcdata
			}
		} else if len(name_lower) >= 6 {
			is_void = name_lower == "command" || name_lower == "keygen" || name_lower == "selectedcontent"
		}
	}

	flags: Node_Flags
	if intrinsics.unlikely(ns != .HTML) {
		flags += {.Foreign}
	}
	if intrinsics.unlikely(known == .Math) {
		flags += {.No_Expressions}
	}

	close_span := sp.SPAN_NONE
	children: []Node

	if self_closing {
		flags += {.Self_Closing}
	} else if is_void {
		// Void elements have no children and no closing tag.
	} else if intrinsics.unlikely(open_unclosed) {
		flags += {.Unclosed}
	} else if intrinsics.unlikely(is_raw) {
		flags += {.Raw_Text}
		children, close_span, flags = parse_raw_children(p, open_span, name_lower, case_sensitive = false, base_flags = flags)
	} else if intrinsics.unlikely(is_rcdata) {
		children, close_span, flags = parse_rcdata_children(p, depth, open_span, name_lower, base_flags = flags)
	} else if intrinsics.unlikely(depth + 1 > p.max_depth) {
		if !p.depth_limit_emitted {
			p.depth_limit_emitted = true
			emit_error(p, DIAG_H_ASTRO_DEPTH_LIMIT, open_span, "astro.depth_limit", "maximum nesting depth exceeded")
		}
		flags += {.Unclosed}
	} else {
		child_ns := ns
		if intrinsics.unlikely(parent_ns == .SVG && name_lower == "foreignobject") {
			child_ns = .HTML
		}
		entered_math := known == .Math
		entered_non_hoist := known == .Svg || known == .Noscript || known == .Template
		if intrinsics.unlikely(entered_math) {
			p.no_expr_depth += 1
		}
		if intrinsics.unlikely(entered_non_hoist) {
			p.non_hoistable_depth += 1
		}

		children, close_span, flags = parse_element_children(p, depth, child_ns, Open_Entry{
			tag_name   = name,
			lower_name = name_lower,
			open_span  = open_span,
			kind       = .Element,
			ns         = ns,
		}, base_flags = flags)

		if intrinsics.unlikely(entered_math) {
			p.no_expr_depth -= 1
		}
		if intrinsics.unlikely(entered_non_hoist) {
			p.non_hoistable_depth -= 1
		}
	}

	el := alloc_node_raw(p, Element, .Element, sc_span(&p.sc, open_start, p.sc.pos), flags)
	if intrinsics.likely(el != nil) {
		el.open_span = open_span
		el.close_span = close_span
		el.name = name
		el.name_lower = name_lower
		el.name_span = name_span
		el.attrs = attrs
		el.children = children
		el.ns = ns
		el.is_void = is_void
		el.is_self_closing = self_closing
		el.is_custom_element = is_custom
		el.is_raw = is_raw
	}
	return el
}

@(private = "file", require_results)
parse_raw_children :: proc(
	p: ^Parser,
	open_span: sp.Span,
	tag_name: string,
	case_sensitive: bool,
	base_flags: Node_Flags = {},
) -> (children: []Node, close_span: sp.Span, flags: Node_Flags) {
	flags = base_flags
	close_span = sp.SPAN_NONE
	body_start := p.sc.pos

	cstart, cend, found := scan_rawtext_close_tag(p.sc.src, body_start, p.sc.end, tag_name, case_sensitive)
	if cstart > body_start {
		txt := alloc_node(p, Text{
			header       = Node_Header{span = sc_span(&p.sc, body_start, cstart), flags = {.Raw_Text}},
			raw          = p.sc.src[body_start:cstart],
			decoded      = p.sc.src[body_start:cstart],
			has_entities = false,
		}, .Text)
		if txt != nil {
			one := [1]Node{txt}
			children = clone_nodes(p, one[:])
		}
	}

	if found {
		p.sc.pos = cend
		close_span = sc_span(&p.sc, cstart, cend)
	} else {
		p.sc.pos = p.sc.end
		if tag_name != "plaintext" {
			flags += {.Unclosed}
			emit_error(p, DIAG_H_ASTRO_UNCLOSED_ELEMENT, open_span, "astro.unclosed_element", "unclosed raw element", expected = tag_name)
		}
	}
	return children, close_span, flags
}

// Parse RCDATA element children (`<title>`, `<textarea>`): HTML tags inside are literal text,
// `{expr}` expressions ARE parsed, and matching `</title>` / `</textarea>` closes the element.
@(private = "file", require_results)
parse_rcdata_children :: proc(
	p: ^Parser,
	depth: u32,
	open_span: sp.Span,
	lower_tag: string,
	base_flags: Node_Flags = {},
) -> (children: []Node, close_span: sp.Span, flags: Node_Flags) {
	flags = base_flags
	close_span = sp.SPAN_NONE
	cbase := p.node_scratch.len
	defer scratch_truncate(&p.node_scratch, cbase)

	allow_expr := p.no_expr_depth == 0
	stop_on_rbrace := p.expr_embed_depth > 0
	tlen := len(lower_tag)
	closed := false

	for !sc_at_eof(&p.sc) && !p.oom_hit {
		b := sc_peek(&p.sc)
		if stop_on_rbrace && b == '}' {
			break
		}
		if b == '{' && allow_expr {
			if expr_node := parse_expression(p, depth + 1); expr_node != nil {
				if !scratch_push(p, &p.node_scratch, Node(expr_node)) {
					break
				}
			}
			continue
		}
		// Check for matching `</title>` or `</textarea>`.
		if b == '<' && p.sc.pos + 2 + tlen <= p.sc.end && p.sc.src[p.sc.pos + 1] == '/' &&
		   html.ascii_eq_ignore_case(p.sc.src[p.sc.pos + 2:p.sc.pos + 2 + tlen], lower_tag) {
			j := p.sc.pos + 2 + tlen
			if j < p.sc.end && (html.is_html_whitespace(p.sc.src[j]) || p.sc.src[j] == '>' || p.sc.src[j] == '/') {
				j = html.simd_skip_html_ws(p.sc.src, j, p.sc.end)
				if j < p.sc.end && p.sc.src[j] == '>' {
					cstart := p.sc.pos
					p.sc.pos = j + 1
					close_span = sc_span(&p.sc, cstart, p.sc.pos)
					closed = true
					break
				}
			}
		}

		// Accumulate literal text (including non-matching `<...>`).
		text_start := p.sc.pos
		if b == '<' || (b == '{' && !allow_expr) {
			p.sc.pos += 1
		}
		stop_pos, needs_decode := simd_find_astro_text_stop_with_ent(p.sc.src, p.sc.pos, p.sc.end, allow_expr, stop_on_rbrace)
		if stop_pos == text_start {
			stop_pos += 1
			c0 := p.sc.src[text_start]
			needs_decode = c0 == '&' || c0 == '\r'
		}
		p.sc.pos = stop_pos
		if txt := make_text_node(p, text_start, p.sc.pos, decode = needs_decode); txt != nil {
			if !scratch_push(p, &p.node_scratch, Node(txt)) {
				break
			}
		}
	}

	if !closed {
		flags += {.Unclosed}
		emit_error(p, DIAG_H_ASTRO_UNCLOSED_ELEMENT, open_span, "astro.unclosed_element", "unclosed RCDATA element", expected = lower_tag)
	}

	children = clone_nodes(p, scratch_slice(&p.node_scratch, cbase))
	return children, close_span, flags
}

@(private = "file", require_results)
parse_element_children :: proc(
	p: ^Parser,
	depth: u32,
	child_ns: Namespace,
	entry: Open_Entry,
	base_flags: Node_Flags = {},
) -> (children: []Node, close_span: sp.Span, flags: Node_Flags) {
	flags = base_flags
	close_span = sp.SPAN_NONE

	stack_idx := p.open_stack.len
	if !scratch_push(p, &p.open_stack, entry) {
		return nil, sp.SPAN_NONE, flags
	}

	cbase := p.node_scratch.len
	parse_children_into_scratch(p, depth + 1, child_ns)
	children = clone_nodes(p, scratch_slice(&p.node_scratch, cbase))
	scratch_truncate(&p.node_scratch, cbase)

	if p.open_stack.len == stack_idx + 1 {
		// Fast path: `handle_end_tag` already matched and consumed our closing tag!
		if intrinsics.likely(p.matched_close_valid) {
			close_span = p.matched_close_span
			p.matched_close_valid = false
		} else if cspan, matched := try_consume_matching_end_tag(p, entry); matched {
			close_span = cspan
		} else {
			flags += {.Unclosed}
			emit_error(
				p,
				DIAG_H_ASTRO_UNCLOSED_ELEMENT,
				entry.open_span,
				"astro.unclosed_element",
				"unclosed element",
				expected = entry.tag_name,
			)
		}
		scratch_truncate(&p.open_stack, stack_idx)
	} else {
		// Already unwound by an enclosing mismatched end tag; emit unclosed diagnostic for this element.
		flags += {.Unclosed}
		emit_error(
			p,
			DIAG_H_ASTRO_UNCLOSED_ELEMENT,
			entry.open_span,
			"astro.unclosed_element",
			"unclosed element",
			expected = entry.tag_name,
		)
	}
	return children, close_span, flags
}

@(private = "file", require_results)
end_tag_matches_entry :: #force_inline proc "contextless" (entry: Open_Entry, close_name: string) -> bool {
	switch entry.kind {
	case .Element:
		if intrinsics.likely(close_name == entry.lower_name) {
			return true
		}
		return html.ascii_eq_ignore_case(close_name, entry.lower_name)
	case .Component:
		return entry.tag_name == close_name
	case .Fragment:
		return len(close_name) == 0
	case .Slot:
		if close_name == "slot" {
			return true
		}
		return html.ascii_eq_ignore_case(close_name, "slot")
	}
	return false
}

@(private = "file", require_results)
try_consume_matching_end_tag :: proc(p: ^Parser, entry: Open_Entry) -> (close_span: sp.Span, matched: bool) {
	if !sc_starts_with(&p.sc, "</") {
		return sp.SPAN_NONE, false
	}
	start := p.sc.pos
	name_start := start + 2
	i, _ := scan_tag_name_fast(p.sc.src, name_start, p.sc.end)
	close_name := p.sc.src[name_start:i]
	if !end_tag_matches_entry(entry, close_name) {
		return sp.SPAN_NONE, false
	}
	i = fast_skip_ws_at(p.sc.src, i, p.sc.end)
	for i < p.sc.end && p.sc.src[i] != '>' && p.sc.src[i] != '<' {
		i += 1
	}
	if i < p.sc.end && p.sc.src[i] == '>' {
		i += 1
	}
	p.sc.pos = i
	return sc_span(&p.sc, start, i), true
}

// Inspect a closing tag `</...>` at `p.sc.pos`.
// Consumes the closing tag directly on exact top-of-stack match (zero double-scanning!).
@(private = "file", require_results)
handle_end_tag :: proc(p: ^Parser, depth: u32) -> (should_break: bool) {
	_ = depth
	start := p.sc.pos
	name_start := start + 2
	i, _ := scan_tag_name_fast(p.sc.src, name_start, p.sc.end)
	close_name := p.sc.src[name_start:i]

	// Fast path for `</name>` with no trailing whitespace.
	tag_end := i
	if intrinsics.likely(tag_end < p.sc.end && p.sc.src[tag_end] == '>') {
		tag_end += 1
	} else {
		tag_end = fast_skip_ws_at(p.sc.src, tag_end, p.sc.end)
		for tag_end < p.sc.end && p.sc.src[tag_end] != '>' && p.sc.src[tag_end] != '<' {
			tag_end += 1
		}
		if tag_end < p.sc.end && p.sc.src[tag_end] == '>' {
			tag_end += 1
		}
	}
	close_span := sc_span(&p.sc, start, tag_end)

	// 1. Check if it matches the innermost open element (within current open_stack_base scope).
	if p.open_stack.len > p.open_stack_base {
		top := p.open_stack.data[p.open_stack.len - 1]
		if intrinsics.likely(end_tag_matches_entry(top, close_name)) {
			p.sc.pos = tag_end
			p.matched_close_span = close_span
			p.matched_close_valid = true
			return true
		}
	}

	// 2. Check if it's a closing tag for a void HTML element (`</br>`, `</img>`, etc.).
	// `<selectedcontent>` is allowed to have an optional empty `</selectedcontent>` closing tag
	// in customizable `<select>` markup (per Astro's `selectedcontent_element_in_customizable_select`).
	if len(close_name) > 0 {
		low, oom := ascii_lower_in_arena(p.a, close_name)
		if oom {
			emit_oom(p)
		}
		if low == "selectedcontent" {
			p.sc.pos = tag_end
			return false
		}
		if is_astro_void_element(low) {
			emit_error(
				p,
				DIAG_H_ASTRO_VOID_ELEMENT_END_TAG,
				close_span,
				"astro.void_element_end_tag",
				"void element cannot have a closing tag",
				found = close_name,
			)
			p.sc.pos = tag_end
			_ = record_recovery(p, close_span)
			return false
		}
	}

	// 3. Search open_stack[open_stack_base ..< len-1] for a matching ancestor.
	match_idx := -1
	for idx := p.open_stack.len - 2; idx >= p.open_stack_base; idx -= 1 {
		if end_tag_matches_entry(p.open_stack.data[idx], close_name) {
			match_idx = idx
			break
		}
	}

	if match_idx >= 0 {
		// Mismatched end tag closes an outer ancestor: emit diagnostic and unwind inner entries.
		top := p.open_stack.data[p.open_stack.len - 1]
		emit_error(
			p,
			DIAG_H_ASTRO_MISMATCHED_END_TAG,
			close_span,
			"astro.mismatched_end_tag",
			"mismatched closing tag",
			expected = top.tag_name,
			found = close_name,
		)
		// Unwind down to `match_idx + 1` so `match_idx` remains on top to consume `</...>`.
		scratch_truncate(&p.open_stack, match_idx + 1)
		_ = record_recovery(p, close_span)
		return true
	}

	// 4. No matching open ancestor in current scope: stray closing tag (consume & continue).
	emit_error(
		p,
		DIAG_H_ASTRO_STRAY_END_TAG,
		close_span,
		"astro.stray_end_tag",
		"stray closing tag with no matching open element",
		found = close_name,
	)
	p.sc.pos = tag_end
	if !record_recovery(p, close_span) {
		p.sc.pos = p.sc.end
		return true
	}
	return false
}

// =============================================================================
// Tag Attribute, Directive, Spread, Shorthand & Tag Comment Parsing
// =============================================================================

@(private = "file", require_results)
parse_tag_attrs :: proc(
	p: ^Parser,
	is_component: bool,
) -> (attrs: []Attr_Item, self_closing: bool, open_unclosed: bool, has_is_raw: bool) {
	// Zero-attribute fast-exit before touching `Seen_Attrs` or `p.attr_scratch`.
	sc_skip_ws(&p.sc)
	if !sc_at_eof(&p.sc) {
		b0 := sc_peek(&p.sc)
		if b0 == '>' {
			p.sc.pos += 1
			return nil, false, false, false
		}
		if b0 == '/' && sc_peek(&p.sc, 1) == '>' {
			p.sc.pos += 2
			return nil, true, false, false
		}
	}

	abase := p.attr_scratch.len
	defer scratch_truncate(&p.attr_scratch, abase)

	// Uninitialized inline buffer with zero map value on stack (eliminates 304-byte memset!).
	seen: Seen_Attrs = ---
	seen.overflow = nil
	seen.inline_len = 0

	for !sc_at_eof(&p.sc) && !p.oom_hit {
		sc_skip_ws(&p.sc)
		if sc_at_eof(&p.sc) {
			open_unclosed = true
			emit_error(p, DIAG_H_ASTRO_UNCLOSED_TAG, sc_span(&p.sc, p.sc.pos, p.sc.pos), "astro.unclosed_tag", "unexpected EOF inside opening tag", expected = ">")
			break
		}

		b := sc_peek(&p.sc)
		if b == '>' {
			p.sc.pos += 1
			break
		}
		if b == '/' {
			if sc_peek(&p.sc, 1) == '>' {
				p.sc.pos += 2
				self_closing = true
				break
			}
			// Bare JS comments between attributes: `<div /* block */ class="a">` or `<div // line\n class="a">`.
			if sc_peek(&p.sc, 1) == '*' {
				c_start := p.sc.pos
				p.sc.pos += 2
				closed := false
				for p.sc.pos + 1 < p.sc.end {
					if p.sc.src[p.sc.pos] == '*' && p.sc.src[p.sc.pos + 1] == '/' {
						p.sc.pos += 2
						closed = true
						break
					}
					p.sc.pos += 1
				}
				if !closed {
					p.sc.pos = p.sc.end
					emit_error(p, DIAG_H_ASTRO_UNTERMINATED_TAG_COMMENT, sc_span(&p.sc, c_start, p.sc.pos), "astro.unterminated_tag_comment", "unterminated block comment inside opening tag", expected = "*/")
				} else if tc := alloc_struct(p, Tag_Comment{
					span    = sc_span(&p.sc, c_start, p.sc.pos),
					raw     = p.sc.src[c_start:p.sc.pos],
					is_line = false,
				}); tc != nil {
					if !scratch_push(p, &p.attr_scratch, Attr_Item(tc)) {
						break
					}
				}
				continue
			}
			if sc_peek(&p.sc, 1) == '/' {
				c_start := p.sc.pos
				p.sc.pos += 2
				for !sc_at_eof(&p.sc) && sc_peek(&p.sc) != '\n' && sc_peek(&p.sc) != '\r' {
					p.sc.pos += 1
				}
				if tc := alloc_struct(p, Tag_Comment{
					span    = sc_span(&p.sc, c_start, p.sc.pos),
					raw     = p.sc.src[c_start:p.sc.pos],
					is_line = true,
				}); tc != nil {
					if !scratch_push(p, &p.attr_scratch, Attr_Item(tc)) {
						break
					}
				}
				continue
			}
			// Stray `/` inside tag: skip and continue.
			p.sc.pos += 1
			continue
		}

		// `{...}` inside tag: Tag Comment `{/* */}`, Spread `{...props}`, or Shorthand `{prop}`.
		if b == '{' {
			if item, ok := parse_brace_attr_item(p, &seen); ok {
				if !scratch_push(p, &p.attr_scratch, item) {
					break
				}
			}
			continue
		}

		// Standard attribute or Astro directive (`name`, `name="val"`, `name={expr}`, `` name=`tpl` ``, `name=unquoted`).
		attr_start := p.sc.pos
		name_start := p.sc.pos
		name_end, aflags := scan_attr_name_fast(p.sc.src, name_start, p.sc.end)
		p.sc.pos = name_end
		if intrinsics.unlikely(name_end == name_start) {
			bad_span := sc_span(&p.sc, p.sc.pos, p.sc.pos + 1)
			emit_error(p, DIAG_H_ASTRO_INVALID_ATTR_NAME, bad_span, "astro.invalid_attr_name", "unexpected character in attribute list")
			p.sc.pos += 1
			if !record_recovery(p, bad_span) {
				open_unclosed = true
				break
			}
			continue
		}

		raw_name := p.sc.src[name_start:name_end]
		name_span := sc_span(&p.sc, name_start, name_end)

		dir_prefix: Directive_Prefix
		dir_sub := ""
		is_dir := false
		if intrinsics.unlikely((aflags & NAME_FLAG_COLON) != 0) {
			dir_prefix, dir_sub, is_dir = classify_astro_directive(raw_name)
		}
		name_lower := raw_name
		if !is_dir && !is_component && intrinsics.unlikely((aflags & NAME_FLAG_UPPER) != 0) {
			low, oom := ascii_lower_in_arena(p.a, raw_name)
			if oom {
				emit_oom(p)
			}
			name_lower = low
		}

		dup_key := raw_name if (is_dir || is_component) else name_lower
		is_dup := seen_attrs_insert(p, &seen, dup_key)
		if intrinsics.unlikely(is_dup) {
			emit_error(p, DIAG_H_ASTRO_DUPLICATE_ATTR, name_span, "astro.duplicate_attr", "duplicate attribute", found = raw_name)
		}

		// Optional `= value` (fast-path immediate `=` without ws skip).
		ws_after_name := p.sc.pos
		has_eq := false
		if p.sc.pos < p.sc.end && p.sc.src[p.sc.pos] == '=' {
			has_eq = true
		} else {
			sc_skip_ws(&p.sc)
			has_eq = p.sc.pos < p.sc.end && p.sc.src[p.sc.pos] == '='
		}

		val_kind := Attr_Value_Kind.Boolean
		val_span := sp.SPAN_NONE
		raw_val := ""
		decoded_val := ""
		val_expr: js_ast.Expr
		quote: u8 = 0

		if has_eq {
			p.sc.pos += 1 // skip `=`
			had_ws_after_eq := false
			if p.sc.pos < p.sc.end {
				nb := p.sc.src[p.sc.pos]
				if nb != '"' && nb != '{' && nb != '\'' {
					after_eq := p.sc.pos
					sc_skip_ws(&p.sc)
					had_ws_after_eq = p.sc.pos > after_eq
				}
			}
			if sc_at_eof(&p.sc) || sc_peek(&p.sc) == '>' || (had_ws_after_eq && sc_peek(&p.sc) == '/' && sc_peek(&p.sc, 1) == '>') {
				emit_error(p, DIAG_H_ASTRO_MISSING_ATTR_VALUE, sc_span(&p.sc, attr_start, p.sc.pos), "astro.missing_attr_value", "expected attribute value after `=`")
			} else {
				vb := sc_peek(&p.sc)
				switch vb {
				case '"', '\'':
					quote = vb
					val_kind = .Quoted
					q_open := p.sc.pos
					v_start := q_open + 1
					v_end, closed, needs_decode := simd_scan_quoted_attr(p.sc.src, v_start, p.sc.end, quote)
					if intrinsics.likely(closed) {
						p.sc.pos = v_end + 1
					} else {
						p.sc.pos = v_end
						emit_error(p, DIAG_H_ASTRO_UNTERMINATED_ATTR, sc_span(&p.sc, q_open, p.sc.pos), "astro.unterminated_attr", "unterminated quoted attribute value")
					}
					val_span = sc_span(&p.sc, v_start, v_end)
					raw_val = p.sc.src[v_start:v_end]
					if intrinsics.unlikely(needs_decode) {
						dec, _, derr := html.decode_html_entities(raw_val, in_attr = true, allocator = p.alloc)
						if derr != .None {
							emit_oom(p)
							decoded_val = raw_val
						} else {
							decoded_val = dec
						}
					} else {
						decoded_val = raw_val
					}

				case '`':
					quote = '`'
					val_kind = .Template_Literal
					tpl_start := p.sc.pos
					tpl_end, closed := scan_template_literal(p.sc.src, tpl_start, p.sc.end, 0)
					if !closed {
						emit_error(p, DIAG_H_ASTRO_UNTERMINATED_TEMPLATE_ATTR, sc_span(&p.sc, tpl_start, p.sc.end), "astro.unterminated_template_attr", "unterminated template literal attribute value", expected = "`")
						p.sc.pos = p.sc.end
						val_span = sc_span(&p.sc, tpl_start, p.sc.pos)
						raw_val = p.sc.src[tpl_start:p.sc.pos]
						decoded_val = raw_val
					} else {
						p.sc.pos = tpl_end
						val_span = sc_span(&p.sc, tpl_start, tpl_end)
						raw_val = p.sc.src[tpl_start:tpl_end]
						decoded_val = raw_val
						if p.opts.parse_expressions && !p.oom_hit {
							val_expr = parse_template_literal_attr_expr(p, tpl_start, tpl_end)
						}
					}

				case '{':
					val_kind = .Expression
					brace_start := p.sc.pos
					p.sc.pos += 1 // skip `{`
					val_expr, val_span, raw_val = parse_attr_brace_expr(p, brace_start)
					decoded_val = raw_val

				case:
					val_kind = .Unquoted
					v_start := p.sc.pos
					needs_decode := false
					raw_bytes := raw_data(p.sc.src)
					pos := v_start
					for pos < p.sc.end {
						c := raw_bytes[pos]
						if html.is_html_whitespace(c) || c == '>' {
							break
						}
						if c == '&' || c == '\r' {
							needs_decode = true
						}
						pos += 1
					}
					v_end := pos
					p.sc.pos = pos
					// Handle trailing `/>`: keep `/` in URLs (`https://.../` or `/path/`),
					// otherwise back up so `<img src=foo.png/>` self-closes cleanly.
					if v_end > v_start && raw_bytes[v_end - 1] == '/' && sc_peek(&p.sc) == '>' {
						cand := p.sc.src[v_start:v_end]
						is_url_or_path := strings.contains(cand, "://") || cand[0] == '/'
						if !is_url_or_path {
							v_end -= 1
							p.sc.pos = v_end
						}
					}
					val_span = sc_span(&p.sc, v_start, v_end)
					raw_val = p.sc.src[v_start:v_end]
					if intrinsics.unlikely(needs_decode) {
						dec, _, derr := html.decode_html_entities(raw_val, in_attr = true, allocator = p.alloc)
						if derr != .None {
							emit_oom(p)
							decoded_val = raw_val
						} else {
							decoded_val = dec
						}
					} else {
						decoded_val = raw_val
					}
				}
			}
		} else {
			p.sc.pos = ws_after_name
		}

		attr_span := sc_span(&p.sc, attr_start, p.sc.pos)

		if intrinsics.unlikely(is_dir) {
			#partial switch dir_prefix {
			case .Client:
				p.doc.doc_flags += {.Has_Client_Directive}
			case .Server_Defer:
				p.doc.doc_flags += {.Has_Server_Defer}
			case .Transition:
				p.doc.doc_flags += {.Has_Transitions}
			case .Define_Vars:
				p.doc.doc_flags += {.Has_Define_Vars}
			case .Is_Raw:
				has_is_raw = true
			}
			d := alloc_struct_raw(p, Directive)
			if intrinsics.likely(d != nil) {
				d.span = attr_span
				d.name_span = name_span
				d.value_span = val_span
				d.full_name = raw_name
				d.sub_name = dir_sub
				d.raw_value = raw_val
				d.decoded_value = decoded_val
				d.expr = val_expr
				d.prefix = dir_prefix
				d.value_kind = val_kind
				d.quote = quote
				d.is_duplicate = is_dup
				if !scratch_push(p, &p.attr_scratch, Attr_Item(d)) {
					break
				}
			}
		} else {
			inline_sheet: ^css_ast.Stylesheet
			if intrinsics.unlikely(p.opts.parse_inline_styles && !is_component && len(name_lower) == 5 && name_lower == "style" &&
			   (val_kind == .Quoted || val_kind == .Unquoted) && len(raw_val) > 0 && !p.oom_hit) {
				inline_opts := css_parser.Css_Parse_Options{
					source_opts = css_syntax.Css_Source_Options{
						embedding = .Inline_Declarations,
						dialects  = {.Html_Quote_Entities},
					},
					skip_comments = true,
				}
				css_res := css_parser.parse_section(p.a, p.host_sf, val_span, active_bag(p), inline_opts)
				inline_sheet = css_res.sheet
				if css_res.oom_hit {
					emit_oom(p)
				} else if css_res.has_errors && !p.opts.loose {
					p.has_errors = true
				}
			}

			a := alloc_struct_raw(p, Attribute)
			if intrinsics.likely(a != nil) {
				a.span = attr_span
				a.name_span = name_span
				a.value_span = val_span
				a.name = raw_name
				a.name_lower = name_lower
				a.raw_value = raw_val
				a.decoded_value = decoded_val
				a.expr = val_expr
				a.inline_style = inline_sheet
				a.value_kind = val_kind
				a.quote = quote
				a.is_duplicate = is_dup
				if !scratch_push(p, &p.attr_scratch, Attr_Item(a)) {
					break
				}
			}
		}

		// Fast-path immediate closing `>` right after attribute value (avoids loop-top ws skip).
		if p.sc.pos < p.sc.end && p.sc.src[p.sc.pos] == '>' {
			p.sc.pos += 1
			break
		}
	}

	attrs = clone_attrs(p, scratch_slice(&p.attr_scratch, abase))
	return attrs, self_closing, open_unclosed, has_is_raw
}

// Parse a template-literal attribute value `` `hello ${expr}` `` via reusable Embedded_Session
// bounded to `[tpl_start, tpl_end)` so `/>` right after `` ` `` is never misparsed as division.
@(private = "file", require_results)
parse_template_literal_attr_expr :: proc(p: ^Parser, tpl_start, tpl_end: int) -> js_ast.Expr {
	sess := ensure_js_session(p)
	if sess == nil {
		return nil
	}
	p.js_embed_level += 1
	defer p.js_embed_level -= 1

	bag_before := len(p.bag.items) if p.bag != nil else 0
	res := js_parser.embedded_session_parse_expression_prefix(
		sess,
		sc_host_offset(&p.sc, tpl_start),
		{},
		end_offset = sc_host_offset(&p.sc, tpl_end),
		allow_sequence = false,
		allow_await = true,
	)
	check_js_oom(p, res.has_fatal_error, bag_before, res.expr == nil)
	if res.has_errors && !p.opts.loose {
		p.has_errors = true
	}
	return res.expr
}

// Parse `{...}` attribute value after `{` has been consumed.
@(private = "file", require_results)
parse_attr_brace_expr :: proc(
	p: ^Parser,
	brace_start: int,
) -> (expr: js_ast.Expr, expr_span: sp.Span, raw: string) {
	inner_start := p.sc.pos
	sc_skip_ws(&p.sc)
	if !sc_at_eof(&p.sc) && sc_peek(&p.sc) == '}' {
		// Empty attribute expression `attr={}`.
		end_pos := p.sc.pos
		p.sc.pos += 1
		return nil, sc_span(&p.sc, inner_start, end_pos), p.sc.src[inner_start:end_pos]
	}

	if !p.opts.parse_expressions {
		close_pos, found := recover_to_rbrace_or_stop(p.sc.src, p.sc.pos, p.sc.end, in_tag = true)
		raw = p.sc.src[inner_start:close_pos]
		expr_span = sc_span(&p.sc, inner_start, close_pos)
		if found {
			p.sc.pos = close_pos + 1
		} else {
			p.sc.pos = close_pos
			emit_error(p, DIAG_H_ASTRO_UNCLOSED_EXPRESSION, sc_span(&p.sc, brace_start, close_pos), "astro.unclosed_expression", "unclosed `{...}` attribute expression", expected = "}")
		}
		return nil, expr_span, raw
	}

	e, espan, eraw, closed := parse_js_expr_in_braces(p, brace_start, inner_start, in_tag = true, allow_sequence = true)
	if !closed {
		emit_error(p, DIAG_H_ASTRO_UNCLOSED_EXPRESSION, sc_span(&p.sc, brace_start, p.sc.pos), "astro.unclosed_expression", "unclosed `{...}` attribute expression", expected = "}")
	}
	return e, espan, eraw
}

// Parse `{/* comment */}`, `{// comment\n}`, `{...spread}`, or `{shorthand}` inside an opening tag.
@(private = "file", require_results)
parse_brace_attr_item :: proc(p: ^Parser, seen: ^Seen_Attrs) -> (Attr_Item, bool) {
	start := p.sc.pos
	p.sc.pos += 1 // skip `{`
	sc_skip_ws(&p.sc)

	// 1. Tag comment: `{/* ... */}` or `{// ...\n}`.
	if sc_starts_with(&p.sc, "/*") || sc_starts_with(&p.sc, "//") {
		is_line := sc_starts_with(&p.sc, "//")
		c_body_start := p.sc.pos
		unterminated := false
		for !sc_at_eof(&p.sc) {
			sc_skip_ws(&p.sc)
			if sc_starts_with(&p.sc, "//") {
				p.sc.pos += 2
				for !sc_at_eof(&p.sc) && sc_peek(&p.sc) != '\n' && sc_peek(&p.sc) != '\r' {
					p.sc.pos += 1
				}
				continue
			}
			if sc_starts_with(&p.sc, "/*") {
				p.sc.pos += 2
				closed := false
				for p.sc.pos + 1 < p.sc.end {
					if p.sc.src[p.sc.pos] == '*' && p.sc.src[p.sc.pos + 1] == '/' {
						p.sc.pos += 2
						closed = true
						break
					}
					p.sc.pos += 1
				}
				if !closed {
					p.sc.pos = p.sc.end
					unterminated = true
					break
				}
				continue
			}
			break
		}
		c_body_end := p.sc.pos
		sc_skip_ws(&p.sc)
		if unterminated {
			emit_error(p, DIAG_H_ASTRO_UNTERMINATED_TAG_COMMENT, sc_span(&p.sc, start, p.sc.pos), "astro.unterminated_tag_comment", "unterminated comment inside opening tag", expected = "}")
			return nil, false
		}
		if !sc_at_eof(&p.sc) && sc_peek(&p.sc) == '}' {
			p.sc.pos += 1
			tc := alloc_struct(p, Tag_Comment{
				span    = sc_span(&p.sc, start, p.sc.pos),
				raw     = p.sc.src[c_body_start:c_body_end],
				is_line = is_line,
			})
			if tc != nil {
				return tc, true
			}
			return nil, false
		}
		// Leading comment followed by spread/shorthand (`{/* c */ id /* c */}` or `{/* c */ ...props}`): fall through!
	}

	// 2. Spread attribute: `{...expr}`.
	if sc_starts_with(&p.sc, "...") {
		p.sc.pos += 3
		expr_inner_start := p.sc.pos
		sc_skip_ws(&p.sc)
		if sc_at_eof(&p.sc) || sc_peek(&p.sc) == '}' {
			if !sc_at_eof(&p.sc) && sc_peek(&p.sc) == '}' {
				p.sc.pos += 1
			}
			emit_error(p, DIAG_H_ASTRO_INVALID_SPREAD, sc_span(&p.sc, start, p.sc.pos), "astro.invalid_spread", "empty spread attribute `{...}`")
			return nil, false
		}

		spread_expr: js_ast.Expr
		spread_span: sp.Span
		closed := false
		if p.opts.parse_expressions {
			spread_expr, spread_span, _, closed = parse_js_expr_in_braces(p, start, expr_inner_start, in_tag = true, allow_sequence = false)
		} else {
			close_pos, found := recover_to_rbrace_or_stop(p.sc.src, p.sc.pos, p.sc.end, in_tag = true)
			spread_span = sc_span(&p.sc, expr_inner_start, close_pos)
			closed = found
			p.sc.pos = close_pos + 1 if found else close_pos
		}
		if !closed {
			emit_error(p, DIAG_H_ASTRO_UNCLOSED_EXPRESSION, sc_span(&p.sc, start, p.sc.pos), "astro.unclosed_spread", "unclosed spread attribute", expected = "}")
		}
		sp_attr := alloc_struct(p, Spread_Attribute{
			span      = sc_span(&p.sc, start, p.sc.pos),
			expr_span = spread_span,
			expr      = spread_expr,
		})
		if sp_attr != nil {
			return sp_attr, true
		}
		return nil, false
	}

	// 3. Shorthand attribute: `{prop}` (allowing surrounding comments `{/* c */ prop /* c */}`).
	id_start := p.sc.pos
	if is_js_ident_start_at(p.sc.src, id_start) {
		id_end := id_start + 1
		for id_end < p.sc.end && is_js_ident_continue_at(p.sc.src, id_end) {
			id_end += 1
		}
		saved_after_id := p.sc.pos
		p.sc.pos = id_end
		unterm_trailing := skip_js_ws_and_comments(p)
		if !unterm_trailing && !sc_at_eof(&p.sc) && sc_peek(&p.sc) == '}' {
			name := p.sc.src[id_start:id_end]
			name_span := sc_span(&p.sc, id_start, id_end)
			if seen_attrs_insert(p, seen, name) {
				emit_error(p, DIAG_H_ASTRO_DUPLICATE_ATTR, name_span, "astro.duplicate_attr", "duplicate shorthand attribute", found = name)
			}
			p.sc.pos += 1

			id_expr: js_ast.Expr
			if !p.oom_hit {
				ref_ptr, aerr := arena.alloc_clone(p.a, js_ast.Ident_Ref{
					span         = name_span,
					id           = syntax.Node_Id(1),
					reference_id = syntax.REFERENCE_ID_NONE,
					name         = name,
				})
				if aerr != nil {
					emit_oom(p)
				} else {
					id_expr = ref_ptr
				}
			}

			sh := alloc_struct(p, Shorthand_Attribute{
				span      = sc_span(&p.sc, start, p.sc.pos),
				name_span = name_span,
				name      = name,
				expr      = id_expr,
			})
			if sh != nil {
				return sh, true
			}
			return nil, false
		}
		p.sc.pos = saved_after_id
	}

	// Invalid shorthand / brace construct inside tag: recover to `}` or tag end.
	stop_pos, found := recover_to_rbrace_or_stop(p.sc.src, p.sc.pos, p.sc.end, in_tag = true)
	p.sc.pos = stop_pos + 1 if found else stop_pos
	emit_error(p, DIAG_H_ASTRO_INVALID_SHORTHAND, sc_span(&p.sc, start, p.sc.pos), "astro.invalid_shorthand", "expected shorthand identifier `{prop}`, spread `{...props}`, or tag comment `{/* ... */}`")
	return nil, false
}

// =============================================================================
// Template Expressions `{...}` & Host Primary Expression Hook
// =============================================================================

// Bitmask of first letters ('a'..'z') of JS non-ident keywords: a,b,c,d,e,f,i,n,r,s,t,v,w,y.
@(private = "file")
_JS_KW_FIRST_MASK :: u32(
	(1 << ('a' - 'a')) | (1 << ('b' - 'a')) | (1 << ('c' - 'a')) | (1 << ('d' - 'a')) |
	(1 << ('e' - 'a')) | (1 << ('f' - 'a')) | (1 << ('i' - 'a')) | (1 << ('n' - 'a')) |
	(1 << ('r' - 'a')) | (1 << ('s' - 'a')) | (1 << ('t' - 'a')) | (1 << ('v' - 'a')) |
	(1 << ('w' - 'a')) | (1 << ('y' - 'a')),
)

@(private = "file", require_results)
_is_js_non_ident_expr_keyword :: #force_inline proc "contextless" (name: string) -> bool #no_bounds_check {
	n := len(name)
	if n < 2 || n > 10 {
		return false
	}
	b0 := name[0]
	if b0 < 'a' || b0 > 'z' || (_JS_KW_FIRST_MASK & (u32(1) << (b0 - 'a'))) == 0 {
		return false
	}
	switch n {
	case 2:
		return name == "if" || name == "in" || name == "do"
	case 3:
		return name == "for" || name == "new" || name == "try" || name == "var"
	case 4:
		return name == "case" || name == "else" || name == "enum" || name == "this" || name == "void" || name == "with"
	case 5:
		return name == "await" || name == "break" || name == "catch" || name == "class" || name == "const" ||
		       name == "super" || name == "throw" || name == "while" || name == "yield" || name == "async"
	case 6:
		return name == "delete" || name == "export" || name == "import" || name == "return" || name == "switch" || name == "typeof"
	case 7:
		return name == "default" || name == "extends" || name == "finally"
	case 8:
		return name == "continue" || name == "debugger" || name == "function"
	case 10:
		return name == "instanceof"
	}
	return false
}

// Skip JS whitespace and `//` / `/* */` comments; returns true if an unterminated block comment was hit.
@(private = "file", require_results)
skip_js_ws_and_comments :: proc(p: ^Parser) -> (unterminated: bool) {
	for !sc_at_eof(&p.sc) {
		sc_skip_ws(&p.sc)
		if sc_at_eof(&p.sc) || sc_peek(&p.sc) != '/' {
			break
		}
		b1 := sc_peek(&p.sc, 1)
		if b1 == '/' {
			p.sc.pos += 2
			for !sc_at_eof(&p.sc) && sc_peek(&p.sc) != '\n' && sc_peek(&p.sc) != '\r' {
				p.sc.pos += 1
			}
			continue
		}
		if b1 == '*' {
			c_start := p.sc.pos
			p.sc.pos += 2
			closed := false
			for p.sc.pos + 1 < p.sc.end {
				if p.sc.src[p.sc.pos] == '*' && p.sc.src[p.sc.pos + 1] == '/' {
					p.sc.pos += 2
					closed = true
					break
				}
				p.sc.pos += 1
			}
			if !closed {
				p.sc.pos = p.sc.end
				emit_error(p, DIAG_H_ASTRO_UNTERMINATED_JS_COMMENT, sc_span(&p.sc, c_start, p.sc.pos), "astro.unterminated_js_comment", "unterminated /* comment in expression", expected = "*/")
				return true
			}
			continue
		}
		break
	}
	return false
}

// Parse a template `{...}` expression node.
@(private = "file", require_results)
parse_expression :: proc(p: ^Parser, depth: u32) -> ^Expression {
	brace_start := p.sc.pos
	p.sc.pos += 1 // skip `{`
	inner_start := p.sc.pos

	sc_skip_ws(&p.sc)

	// 1. Empty expression `{}` or `{   }`.
	if !sc_at_eof(&p.sc) && sc_peek(&p.sc) == '}' {
		inner_end := p.sc.pos
		p.sc.pos += 1
		return alloc_node(p, Expression{
			header    = Node_Header{span = sc_span(&p.sc, brace_start, p.sc.pos)},
			expr_span = sc_span(&p.sc, inner_start, inner_end),
			raw       = p.sc.src[inner_start:inner_end],
			is_empty  = true,
		}, .Expression)
	}

	// 2. Comment-only JS expression `{/* ... */}` or `{// ...\n}` (guarded on leading `/`).
	if intrinsics.unlikely(sc_peek(&p.sc) == '/' && (sc_peek(&p.sc, 1) == '*' || sc_peek(&p.sc, 1) == '/')) {
		saved := p.sc.pos
		unterm := skip_js_ws_and_comments(p)
		if !unterm && !sc_at_eof(&p.sc) && sc_peek(&p.sc) == '}' {
			inner_end := p.sc.pos
			p.sc.pos += 1
			return alloc_node(p, Expression{
				header          = Node_Header{span = sc_span(&p.sc, brace_start, p.sc.pos)},
				expr_span       = sc_span(&p.sc, inner_start, inner_end),
				raw             = p.sc.src[inner_start:inner_end],
				is_comment_only = true,
			}, .Expression)
		}
		if unterm {
			emit_error(p, DIAG_H_ASTRO_UNCLOSED_EXPRESSION, sc_span(&p.sc, brace_start, p.sc.pos), "astro.unclosed_expression", "unclosed `{...}` expression", expected = "}")
			return alloc_node(p, Expression{
				header          = Node_Header{span = sc_span(&p.sc, brace_start, p.sc.pos), flags = {.Unclosed}},
				expr_span       = sc_span(&p.sc, inner_start, p.sc.pos),
				raw             = p.sc.src[inner_start:p.sc.pos],
				is_comment_only = true,
			}, .Expression)
		}
		// Comments followed by a real expression: rewind so js_parser sees everything cleanly.
		p.sc.pos = saved
	}

	// 3. Implicit Astro HTML comments (and optional following sibling markup) inside `{ ... }`:
	// e.g. `{<!-- html comment -->}`, `{<!-- c --> <div>1</div>}`.
	// Markup starting with `<tag` or `<>` routes directly to `js_parser` + `_astro_host_expr_hook`
	// (when `parse_expressions` is enabled), which handles single elements, adjacent sibling markup,
	// TS generic arrows, and JS operators (`+ 1`, `&&`, `?`) in a single O(N) pass without backtracking.
	if sc_starts_with(&p.sc, "<!--") {
		if depth + 1 <= p.max_depth {
			if node, handled := try_parse_implicit_markup_expr(p, depth, brace_start, inner_start); handled {
				return node
			}
		}
	}

	// 4. Disabled JS expression parsing mode: scan balanced `{...}` raw span only.
	if !p.opts.parse_expressions {
		close_pos, found := find_matching_rbrace(p.sc.src, p.sc.pos, p.sc.end, 0)
		flags: Node_Flags
		if found {
			p.sc.pos = close_pos + 1
		} else {
			p.sc.pos = close_pos
			flags += {.Unclosed}
			emit_error(p, DIAG_H_ASTRO_UNCLOSED_EXPRESSION, sc_span(&p.sc, brace_start, close_pos), "astro.unclosed_expression", "unclosed `{...}` expression", expected = "}")
		}
		return alloc_node(p, Expression{
			header    = Node_Header{span = sc_span(&p.sc, brace_start, p.sc.pos), flags = flags},
			expr_span = sc_span(&p.sc, inner_start, close_pos),
			raw       = p.sc.src[inner_start:close_pos],
		}, .Expression)
	}

	// 5. Full JS/TS expression path (with fast-path for `{ident}`, `{a.b.c}`, `{true|false|null}`
	// and `host_primary_expr_hook` for nested Astro markup inside JS expressions).
	expr, expr_span, raw, closed := parse_js_expr_in_braces(p, brace_start, inner_start, in_tag = false, allow_sequence = true)
	flags: Node_Flags
	if !closed {
		flags += {.Unclosed}
		emit_error(p, DIAG_H_ASTRO_UNCLOSED_EXPRESSION, sc_span(&p.sc, brace_start, p.sc.pos), "astro.unclosed_expression", "unclosed `{...}` expression", expected = "}")
	}

	en := alloc_node_raw(p, Expression, .Expression, sc_span(&p.sc, brace_start, p.sc.pos), flags)
	if intrinsics.likely(en != nil) {
		en.expr_span = expr_span
		en.raw = raw
		en.expr = expr
		en.implicit_children = nil
		en.is_empty = false
		en.is_comment_only = false
	}
	return en
}

// Attempt to parse `{ <...> }` or `{ <div>1</div> <div>2</div> }` or `{ <!-- comment --> }`
// directly as implicit Astro markup children. If after the first parsed node a JS operator
// follows (e.g. `{<div/> && <span/>}` or `{<div/> ? a : b}`), rewinds and returns `handled = false`
// so `js_parser` handles the full JS expression with `host_primary_expr_hook`.
@(private = "file", require_results)
try_parse_implicit_markup_expr :: proc(
	p: ^Parser,
	depth: u32,
	brace_start: int,
	inner_start: int,
) -> (res: ^Expression, handled: bool) {
	saved_pos := p.sc.pos
	saved_bag_len := len(p.bag.items) if p.bag != nil else 0
	saved_has_errors := p.has_errors
	saved_open_base := p.open_stack_base
	saved_embed := p.expr_embed_depth
	saved_scripts := len(p.scripts)
	saved_styles := len(p.styles)

	p.open_stack_base = p.open_stack.len
	p.expr_embed_depth += 1

	cbase := p.node_scratch.len
	only_comments := true

	// Parse first markup/comment node.
	first_node: Node
	first_ok := false
	if sc_starts_with(&p.sc, "<!--") {
		if cmt := parse_html_comment(p); cmt != nil {
			first_node = cmt
			first_ok = true
		}
	} else if sc_starts_with(&p.sc, "<>") {
		only_comments = false
		if frag := parse_fragment_shorthand(p, depth + 1, .HTML, has_erroneous_attrs = false); frag != nil {
			first_node = frag
			first_ok = true
		}
	} else if b1 := sc_peek(&p.sc, 1); html.is_ascii_alpha(b1) || b1 == '_' || b1 == '$' {
		only_comments = false
		first_node, first_ok = parse_start_tag(p, depth + 1, .HTML)
	}

	if !first_ok {
		scratch_truncate(&p.node_scratch, cbase)
		resize(&p.scripts, saved_scripts)
		resize(&p.styles, saved_styles)
		if p.bag != nil && len(p.bag.items) > saved_bag_len {
			diag.bag_rewind(p.bag, saved_bag_len)
		}
		p.has_errors = saved_has_errors
		p.open_stack_base = saved_open_base
		p.expr_embed_depth = saved_embed
		p.sc.pos = saved_pos
		return nil, false
	}

	_ = scratch_push(p, &p.node_scratch, first_node)

	sc_skip_ws(&p.sc)
	next_b := sc_peek(&p.sc)

	// If followed by a JS operator (not `}`, not `<`, not EOF), fall back to full JS parser!
	if !sc_at_eof(&p.sc) && next_b != '}' && next_b != '<' {
		scratch_truncate(&p.node_scratch, cbase)
		resize(&p.scripts, saved_scripts)
		resize(&p.styles, saved_styles)
		if p.bag != nil && len(p.bag.items) > saved_bag_len {
			diag.bag_rewind(p.bag, saved_bag_len)
		}
		p.has_errors = saved_has_errors
		p.open_stack_base = saved_open_base
		p.expr_embed_depth = saved_embed
		p.sc.pos = saved_pos
		return nil, false
	}

	// Single (`}`) or multi-root (`<...>` siblings) implicit markup!
	for !sc_at_eof(&p.sc) && !p.oom_hit {
		sc_skip_ws(&p.sc)
		if sc_at_eof(&p.sc) || sc_peek(&p.sc) == '}' {
			break
		}
		if sc_starts_with(&p.sc, "<!--") {
			if cmt := parse_html_comment(p); cmt != nil {
				if !scratch_push(p, &p.node_scratch, Node(cmt)) {
					break
				}
			}
			continue
		}
		if sc_starts_with(&p.sc, "<>") {
			only_comments = false
			if frag := parse_fragment_shorthand(p, depth + 1, .HTML, has_erroneous_attrs = false); frag != nil {
				if !scratch_push(p, &p.node_scratch, Node(frag)) {
					break
				}
			}
			continue
		}
		if sc_peek(&p.sc) == '<' {
			b1 := sc_peek(&p.sc, 1)
			if html.is_ascii_alpha(b1) || b1 == '_' || b1 == '$' {
				only_comments = false
				if n, ok := parse_start_tag(p, depth + 1, .HTML); ok {
					if !scratch_push(p, &p.node_scratch, n) {
						break
					}
				}
				continue
			}
		}
		// Unexpected token in multi-root implicit markup: stop and recover to `}`.
		break
	}

	p.open_stack_base = saved_open_base
	p.expr_embed_depth = saved_embed

	inner_end := p.sc.pos
	flags: Node_Flags
	if !sc_at_eof(&p.sc) && sc_peek(&p.sc) == '}' {
		p.sc.pos += 1
	} else {
		close_pos, found := find_matching_rbrace(p.sc.src, p.sc.pos, p.sc.end, 0)
		inner_end = close_pos
		if found {
			p.sc.pos = close_pos + 1
		} else {
			p.sc.pos = close_pos
			flags += {.Unclosed}
			emit_error(p, DIAG_H_ASTRO_UNCLOSED_EXPRESSION, sc_span(&p.sc, brace_start, close_pos), "astro.unclosed_expression", "unclosed `{...}` expression", expected = "}")
		}
	}

	implicit_children := clone_nodes(p, scratch_slice(&p.node_scratch, cbase))
	scratch_truncate(&p.node_scratch, cbase)

	expr_node := alloc_node(p, Expression{
		header            = Node_Header{span = sc_span(&p.sc, brace_start, p.sc.pos), flags = flags},
		expr_span         = sc_span(&p.sc, inner_start, inner_end),
		raw               = p.sc.src[inner_start:inner_end],
		implicit_children = implicit_children,
		is_comment_only   = only_comments,
	}, .Expression)
	return expr_node, true
}

// Parse JS/TS expression inside `{ ... }` with fast-path for `{ident}`, `{a.b.c}`, `{true|false|null}`
// and `mimir:parser.parse_expression_prefix` with `host_primary_expr_hook` for general expressions.
@(private = "file", require_results)
parse_js_expr_in_braces :: proc(
	p: ^Parser,
	brace_start: int,
	inner_start: int,
	in_tag: bool,
	allow_sequence: bool,
) -> (expr: js_ast.Expr, expr_span: sp.Span, raw: string, closed: bool) {
	_ = brace_start
	expr_start := p.sc.pos
	if p.oom_hit {
		return nil, sc_span(&p.sc, expr_start, expr_start), "", false
	}

	// Fast path: bare ASCII identifier (`{foo}`), dotted member chain (`{a.b.c}`),
	// or simple `true` / `false` / `null` literal followed by optional ASCII ws + `}`.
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
			if id_end < p.sc.end && p.sc.src[id_end] < 0x80 && p.sc.src[id_end] != '\\' {
				after_ws := fast_skip_ws_at(p.sc.src, id_end, p.sc.end)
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
								return nil, ident_span, p.sc.src[inner_start:after_ws], true
							}
							return lit_ptr, ident_span, p.sc.src[inner_start:after_ws], true
						} else if name == "null" {
							lit_ptr, aerr := arena.alloc_clone(p.a, js_ast.Null_Literal{
								span = ident_span,
								id   = syntax.Node_Id(1),
							})
							p.sc.pos = after_ws + 1
							if aerr != nil {
								emit_oom(p)
								return nil, ident_span, p.sc.src[inner_start:after_ws], true
							}
							return lit_ptr, ident_span, p.sc.src[inner_start:after_ws], true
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
								return nil, ident_span, p.sc.src[inner_start:after_ws], true
							}
							return ident_ptr, ident_span, p.sc.src[inner_start:after_ws], true
						}
					} else if p.sc.src[after_ws] == '.' && !_is_js_non_ident_expr_keyword(name) {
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
							if cur >= p.sc.end || p.sc.src[cur] == '.' {
								chain_ok = false
								break
							}
							cur = fast_skip_ws_at(p.sc.src, cur, p.sc.end)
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
							cur = fast_skip_ws_at(p.sc.src, s_end, p.sc.end)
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
								return nil, root_span, p.sc.src[inner_start:cur], true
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
									return nil, mspan, p.sc.src[inner_start:cur], true
								}
								nid += 1
								cur_expr = mem_ptr
							}
							p.sc.pos = cur + 1
							full_span := sc_span(&p.sc, expr_start, seg_ends[seg_count - 1])
							return cur_expr, full_span, p.sc.src[inner_start:cur], true
						}
					}
				}
			}
		}
	}

	// Full JS/TS parser path via reusable Embedded_Session with `host_primary_expr_hook`.
	sess := ensure_js_session(p)
	if sess == nil {
		return nil, sc_span(&p.sc, expr_start, expr_start), "", false
	}
	p.js_embed_level += 1
	defer p.js_embed_level -= 1

	saved_bag_len := len(p.bag.items) if p.bag != nil else 0

	res := js_parser.embedded_session_parse_expression_prefix(
		sess,
		sc_host_offset(&p.sc, expr_start),
		{.R_Curly},
		allow_sequence = allow_sequence,
		allow_await = true,
	)
	check_js_oom(p, res.has_fatal_error, saved_bag_len, res.expr == nil)
	if res.has_errors && !p.opts.loose {
		p.has_errors = true
	}

	end_local := clamp_local_pos(p, res.end_offset)
	p.sc.pos = max(end_local, expr_start)
	if !sc_at_eof(&p.sc) && sc_peek(&p.sc) != '}' {
		_ = skip_js_ws_and_comments(p)
	}

	if !sc_at_eof(&p.sc) && sc_peek(&p.sc) == '}' {
		close_pos := p.sc.pos
		p.sc.pos += 1
		e_span := js_ast.expr_span(res.expr) if res.expr != nil else sc_span(&p.sc, expr_start, close_pos)
		return res.expr, e_span, p.sc.src[inner_start:close_pos], true
	}

	// Recovery: scan forward to matching `}` (or tag end if inside an opening tag).
	stop_pos, found := recover_to_rbrace_or_stop(p.sc.src, p.sc.pos, p.sc.end, in_tag = in_tag)
	p.sc.pos = stop_pos + 1 if found else stop_pos
	e_span := js_ast.expr_span(res.expr) if res.expr != nil else sc_span(&p.sc, expr_start, stop_pos)
	return res.expr, e_span, p.sc.src[inner_start:stop_pos], found
}

// Host primary-expression hook invoked by `mimir:parser` whenever `<` appears in primary-expression
// position inside an Astro `{...}` expression (e.g. `items.map(x => <li>{x}</li>)`, `cond && <Card />`).
@(private = "file")
_astro_host_expr_hook :: proc(
	user_data: rawptr,
	host_offset: u32,
) -> (
	end_host_offset: u32,
	payload: rawptr,
	ok: bool,
) {
	p := (^Parser)(user_data)
	if p == nil || p.oom_hit {
		return 0, nil, false
	}
	if host_offset < p.sc.base_offset {
		return 0, nil, false
	}
	local_pos := int(host_offset - p.sc.base_offset)
	if local_pos < 0 || local_pos >= p.sc.end || p.sc.src[local_pos] != '<' {
		return 0, nil, false
	}
	if local_pos + 1 >= p.sc.end {
		return 0, nil, false
	}

	b1 := p.sc.src[local_pos + 1]
	is_frag := b1 == '>'
	is_tag := html.is_ascii_alpha(b1) || b1 == '_' || b1 == '$'
	if !is_frag && !is_tag {
		return 0, nil, false
	}

	// Guard against runaway nesting through JS <-> Astro mutual recursion.
	cur_depth := u32(p.open_stack.len) + p.expr_embed_depth
	if cur_depth >= p.max_depth || p.expr_embed_depth >= MAX_EXPR_EMBED_DEPTH {
		if !p.depth_limit_emitted {
			p.depth_limit_emitted = true
			emit_error(p, DIAG_H_ASTRO_DEPTH_LIMIT, sc_span(&p.sc, local_pos, local_pos + 1), "astro.depth_limit", "maximum nesting depth exceeded")
		}
		return 0, nil, false
	}

	saved_pos := p.sc.pos
	saved_open_base := p.open_stack_base
	saved_embed := p.expr_embed_depth

	p.sc.pos = local_pos
	p.open_stack_base = p.open_stack.len
	p.expr_embed_depth += 1

	node: Node
	parsed := false
	if is_frag {
		if frag := parse_fragment_shorthand(p, cur_depth, .HTML, has_erroneous_attrs = false); frag != nil {
			node = frag
			parsed = true
		}
	} else {
		node, parsed = parse_start_tag(p, cur_depth, .HTML)
	}

	// Astro allows consecutive sibling elements inside parenthesized/expression positions
	// without an explicit `<>...</>` wrapper (e.g. `return (<p>1</p> <h2>2</h2>)` or `cond && (<style>...</style> <div/>)`).
	if parsed && !p.oom_hit {
		after_first := p.sc.pos
		next_pos := fast_skip_ws_at(p.sc.src, after_first, p.sc.end)
		if _looks_like_embedded_sibling_markup(p.sc.src, next_pos, p.sc.end) {
			nbase := p.node_scratch.len
			defer scratch_truncate(&p.node_scratch, nbase)
			if scratch_push(p, &p.node_scratch, node) {
				for !p.oom_hit {
					cand := fast_skip_ws_at(p.sc.src, p.sc.pos, p.sc.end)
					if !_looks_like_embedded_sibling_markup(p.sc.src, cand, p.sc.end) {
						break
					}
					p.sc.pos = cand
					if sc_starts_with(&p.sc, "<!--") {
						if cnode := parse_html_comment(p); cnode != nil {
							if !scratch_push(p, &p.node_scratch, Node(cnode)) {
								break
							}
						}
					} else if p.sc.pos + 1 < p.sc.end && p.sc.src[p.sc.pos + 1] == '>' {
						if frag := parse_fragment_shorthand(p, cur_depth, .HTML, has_erroneous_attrs = false); frag != nil {
							if !scratch_push(p, &p.node_scratch, Node(frag)) {
								break
							}
						} else {
							break
						}
					} else {
						sib, sok := parse_start_tag(p, cur_depth, .HTML)
						if !sok {
							break
						}
						if !scratch_push(p, &p.node_scratch, sib) {
							break
						}
					}
				}
				if p.node_scratch.len > nbase + 1 {
					kids := clone_nodes(p, scratch_slice(&p.node_scratch, nbase))
					if kids != nil {
						if imp_frag := alloc_node(p, Fragment{
							header      = Node_Header{
								span  = sc_span(&p.sc, local_pos, p.sc.pos),
								flags = {.Implicit},
							},
							children    = kids,
							is_implicit = true,
						}, .Fragment); imp_frag != nil {
							node = imp_frag
						}
					}
				}
			}
		}
	}

	end_local := p.sc.pos
	p.open_stack_base = saved_open_base
	p.expr_embed_depth = saved_embed
	p.sc.pos = saved_pos

	if !parsed || end_local <= local_pos {
		return 0, nil, false
	}
	return sc_host_offset(&p.sc, end_local), node_rawptr(node), true
}

@(private = "file", require_results)
_looks_like_embedded_sibling_markup :: #force_inline proc "contextless" (src: string, pos, end: int) -> bool {
	if pos + 1 >= end || src[pos] != '<' {
		return false
	}
	b1 := src[pos + 1]
	if b1 == '>' || html.is_ascii_alpha(b1) || b1 == '_' || b1 == '$' {
		return true
	}
	if b1 == '!' && pos + 3 < end && src[pos + 2] == '-' && src[pos + 3] == '-' {
		return true
	}
	return false
}
