#+vet explicit-allocators
package mimir_md

import "core:mem"
import "core:strings"

// Default traversal recursion depth guard when Visitor.max_depth == 0.
MAX_WALK_DEPTH :: u32(256)

// Control signal returned from pre-order Visitor callbacks.
Walk_Action :: enum u8 {
	Continue      = 0,
	Skip_Children = 1,
	Stop          = 2,
}

// Pre-order / post-order AST visitor with explicit depth guard and stop flag.
Visitor :: struct {
	user_data:    rawptr,
	enter_block:  proc(v: ^Visitor, node: Block_Node) -> Walk_Action,
	leave_block:  proc(v: ^Visitor, node: Block_Node),
	enter_inline: proc(v: ^Visitor, node: Inline_Node) -> Walk_Action,
	leave_inline: proc(v: ^Visitor, node: Inline_Node),
	max_depth:    u32,
	stopped:      bool,
	depth_hit:    bool,
}

// Walk an entire parsed Markdown Document in pre-order / post-order.
walk_document :: proc(doc: ^Document, v: ^Visitor) {
	if doc == nil || v == nil {
		return
	}
	v.stopped = false
	v.depth_hit = false
	limit := v.max_depth if v.max_depth > 0 else MAX_WALK_DEPTH
	if limit > MAX_HARD_DEPTH {
		limit = MAX_HARD_DEPTH
	}
	walk_block_depth(doc, v, 0, limit)
}

// Walk a single Block_Node subtree in pre-order / post-order.
walk_block :: proc(node: Block_Node, v: ^Visitor) {
	if node == nil || v == nil {
		return
	}
	v.stopped = false
	v.depth_hit = false
	limit := v.max_depth if v.max_depth > 0 else MAX_WALK_DEPTH
	if limit > MAX_HARD_DEPTH {
		limit = MAX_HARD_DEPTH
	}
	walk_block_depth(node, v, 0, limit)
}

// Walk a single Inline_Node subtree in pre-order / post-order.
walk_inline :: proc(node: Inline_Node, v: ^Visitor) {
	if node == nil || v == nil {
		return
	}
	v.stopped = false
	v.depth_hit = false
	limit := v.max_depth if v.max_depth > 0 else MAX_WALK_DEPTH
	if limit > MAX_HARD_DEPTH {
		limit = MAX_HARD_DEPTH
	}
	walk_inline_depth(node, v, 0, limit)
}

@(private = "file")
walk_block_depth :: proc(node: Block_Node, v: ^Visitor, depth: u32, max_depth: u32) {
	if node == nil || v.stopped {
		return
	}
	if depth >= max_depth {
		v.depth_hit = true
		return
	}

	action := Walk_Action.Continue
	if v.enter_block != nil {
		action = v.enter_block(v, node)
		if action == .Stop {
			v.stopped = true
			return
		}
	}

	if action == .Continue {
		switch n in node {
		case ^Document:
			for ch in n.blocks {
				walk_block_depth(ch, v, depth + 1, max_depth)
				if v.stopped {
					break
				}
			}

		case ^Heading:
			walk_inlines_depth(n.inlines, v, depth + 1, max_depth)

		case ^Paragraph:
			walk_inlines_depth(n.inlines, v, depth + 1, max_depth)

		case ^Block_Quote:
			for ch in n.blocks {
				walk_block_depth(ch, v, depth + 1, max_depth)
				if v.stopped {
					break
				}
			}

		case ^List:
			for item in n.items {
				walk_block_depth(item, v, depth + 1, max_depth)
				if v.stopped {
					break
				}
			}

		case ^List_Item:
			for ch in n.blocks {
				walk_block_depth(ch, v, depth + 1, max_depth)
				if v.stopped {
					break
				}
			}

		case ^Table:
			for row in n.rows {
				walk_block_depth(row, v, depth + 1, max_depth)
				if v.stopped {
					break
				}
			}

		case ^Table_Row:
			for cell in n.cells {
				walk_block_depth(cell, v, depth + 1, max_depth)
				if v.stopped {
					break
				}
			}

		case ^Table_Cell:
			walk_inlines_depth(n.inlines, v, depth + 1, max_depth)

		case ^Footnote_Def:
			for ch in n.blocks {
				walk_block_depth(ch, v, depth + 1, max_depth)
				if v.stopped {
					break
				}
			}

		case ^Code_Block, ^Html_Block, ^Thematic_Break, ^Link_Ref_Def, ^Frontmatter:
			// Leaf blocks have no AST children.
		}
	}

	if !v.stopped && v.leave_block != nil {
		v.leave_block(v, node)
	}
}

@(private = "file")
walk_inlines_depth :: proc(nodes: []Inline_Node, v: ^Visitor, depth: u32, max_depth: u32) {
	for n in nodes {
		walk_inline_depth(n, v, depth, max_depth)
		if v.stopped {
			return
		}
	}
}

@(private = "file")
walk_inline_depth :: proc(node: Inline_Node, v: ^Visitor, depth: u32, max_depth: u32) {
	if node == nil || v.stopped {
		return
	}
	if depth >= max_depth {
		v.depth_hit = true
		return
	}

	action := Walk_Action.Continue
	if v.enter_inline != nil {
		action = v.enter_inline(v, node)
		if action == .Stop {
			v.stopped = true
			return
		}
	}

	if action == .Continue {
		switch n in node {
		case ^Emphasis:
			walk_inlines_depth(n.children, v, depth + 1, max_depth)
		case ^Strong:
			walk_inlines_depth(n.children, v, depth + 1, max_depth)
		case ^Link:
			walk_inlines_depth(n.children, v, depth + 1, max_depth)
		case ^Image:
			walk_inlines_depth(n.children, v, depth + 1, max_depth)
		case ^Strikethrough:
			walk_inlines_depth(n.children, v, depth + 1, max_depth)
		case ^Text, ^Soft_Break, ^Hard_Break, ^Code_Span, ^Autolink, ^Html_Inline, ^Footnote_Ref, ^Task_Marker:
			// Leaf inlines have no children.
		}
	}

	if !v.stopped && v.leave_inline != nil {
		v.leave_inline(v, node)
	}
}

// =============================================================================
// High-Signal AI-Agent Query API (Explicit Allocator, Zero Implicit Heap)
// =============================================================================

// Return the leading Frontmatter block of `doc`, or nil if absent (O(1)).
@(require_results)
document_frontmatter :: proc "contextless" (doc: ^Document) -> ^Frontmatter {
	if doc == nil || len(doc.blocks) == 0 {
		return nil
	}
	fm, _ := doc.blocks[0].(^Frontmatter)
	return fm
}

// Look up a Footnote_Def by label (ASCII case-insensitive) in `doc.footnote_defs`.
// First definition wins; returns nil if not found.
@(require_results)
find_footnote_def :: proc "contextless" (doc: ^Document, label: string) -> ^Footnote_Def {
	if doc == nil || len(label) == 0 {
		return nil
	}
	for def in doc.footnote_defs {
		if def != nil && ascii_eq_ci(def.label, label) {
			return def
		}
	}
	return nil
}

@(private = "file")
Heading_Collector :: struct {
	items: [dynamic]^Heading,
	err:   mem.Allocator_Error,
}

// Collect all Heading nodes in `doc` in document pre-order using `allocator`.
@(require_results)
find_headings :: proc(doc: ^Document, allocator: mem.Allocator) -> ([]^Heading, mem.Allocator_Error) {
	if doc == nil {
		return nil, .None
	}
	items, err := make([dynamic]^Heading, 0, 16, allocator)
	if err != .None {
		return nil, err
	}
	c := Heading_Collector{items = items}
	v := Visitor{
		user_data = &c,
		enter_block = proc(v: ^Visitor, node: Block_Node) -> Walk_Action {
			col := (^Heading_Collector)(v.user_data)
			if h, ok := node.(^Heading); ok {
				_, aerr := append(&col.items, h)
				if aerr != .None {
					col.err = aerr
					return .Stop
				}
				return .Skip_Children
			}
			return .Continue
		},
	}
	walk_document(doc, &v)
	if c.err != .None {
		delete(c.items)
		return nil, c.err
	}
	return c.items[:], .None
}

@(private = "file")
Link_Collector :: struct {
	items: [dynamic]^Link,
	err:   mem.Allocator_Error,
}

// Collect all Link nodes in `doc` in document pre-order using `allocator`.
@(require_results)
find_links :: proc(doc: ^Document, allocator: mem.Allocator) -> ([]^Link, mem.Allocator_Error) {
	if doc == nil {
		return nil, .None
	}
	items, err := make([dynamic]^Link, 0, 16, allocator)
	if err != .None {
		return nil, err
	}
	c := Link_Collector{items = items}
	v := Visitor{
		user_data = &c,
		enter_inline = proc(v: ^Visitor, node: Inline_Node) -> Walk_Action {
			col := (^Link_Collector)(v.user_data)
			if lnk, ok := node.(^Link); ok {
				_, aerr := append(&col.items, lnk)
				if aerr != .None {
					col.err = aerr
					return .Stop
				}
			}
			return .Continue
		},
	}
	walk_document(doc, &v)
	if c.err != .None {
		delete(c.items)
		return nil, c.err
	}
	return c.items[:], .None
}

@(private = "file")
Autolink_Collector :: struct {
	items: [dynamic]^Autolink,
	err:   mem.Allocator_Error,
}

// Collect all Autolink nodes (both CommonMark `<...>` and GFM extended autolinks) in `doc`.
@(require_results)
find_autolinks :: proc(doc: ^Document, allocator: mem.Allocator) -> ([]^Autolink, mem.Allocator_Error) {
	if doc == nil {
		return nil, .None
	}
	items, err := make([dynamic]^Autolink, 0, 16, allocator)
	if err != .None {
		return nil, err
	}
	c := Autolink_Collector{items = items}
	v := Visitor{
		user_data = &c,
		enter_inline = proc(v: ^Visitor, node: Inline_Node) -> Walk_Action {
			col := (^Autolink_Collector)(v.user_data)
			if al, ok := node.(^Autolink); ok {
				_, aerr := append(&col.items, al)
				if aerr != .None {
					col.err = aerr
					return .Stop
				}
			}
			return .Continue
		},
	}
	walk_document(doc, &v)
	if c.err != .None {
		delete(c.items)
		return nil, c.err
	}
	return c.items[:], .None
}

@(private = "file")
Code_Block_Collector :: struct {
	items:       [dynamic]^Code_Block,
	lang_filter: string,
	filter_lang: bool,
	err:         mem.Allocator_Error,
}

// Collect all Code_Block nodes in `doc` in document pre-order using `allocator`.
@(require_results)
find_code_blocks :: proc(doc: ^Document, allocator: mem.Allocator) -> ([]^Code_Block, mem.Allocator_Error) {
	return collect_code_blocks(doc, "", filter = false, allocator = allocator)
}

// Collect all Code_Block nodes whose `lang` matches `lang` (ASCII case-insensitive) using `allocator`.
@(require_results)
find_code_blocks_by_lang :: proc(
	doc: ^Document,
	lang: string,
	allocator: mem.Allocator,
) -> (
	[]^Code_Block,
	mem.Allocator_Error,
) {
	return collect_code_blocks(doc, lang, filter = true, allocator = allocator)
}

@(private = "file", require_results)
collect_code_blocks :: proc(
	doc: ^Document,
	lang: string,
	filter: bool,
	allocator: mem.Allocator,
) -> (
	[]^Code_Block,
	mem.Allocator_Error,
) {
	if doc == nil {
		return nil, .None
	}
	items, err := make([dynamic]^Code_Block, 0, 8, allocator)
	if err != .None {
		return nil, err
	}
	c := Code_Block_Collector{
		items       = items,
		lang_filter = lang,
		filter_lang = filter,
	}
	v := Visitor{
		user_data = &c,
		enter_block = proc(v: ^Visitor, node: Block_Node) -> Walk_Action {
			col := (^Code_Block_Collector)(v.user_data)
			if cb, ok := node.(^Code_Block); ok {
				if !col.filter_lang || ascii_eq_ci(cb.lang, col.lang_filter) {
					_, aerr := append(&col.items, cb)
					if aerr != .None {
						col.err = aerr
						return .Stop
					}
				}
				return .Skip_Children
			}
			return .Continue
		},
	}
	walk_document(doc, &v)
	if c.err != .None {
		delete(c.items)
		return nil, c.err
	}
	return c.items[:], .None
}

// =============================================================================
// Plain-Text Extraction (Inline Slice, Block_Node, or Document)
// =============================================================================

extract_plain_text :: proc {
	extract_inlines_plain_text,
	extract_block_plain_text,
	extract_document_plain_text,
}

@(private = "file")
Plain_Text_Writer :: struct {
	sb:  strings.Builder,
	err: mem.Allocator_Error,
}

@(private = "file")
ptw_str :: #force_inline proc(w: ^Plain_Text_Writer, s: string) {
	if w.err != .None || len(s) == 0 {
		return
	}
	_, err := append(&w.sb.buf, s)
	if err != .None {
		w.err = err
	}
}

@(private = "file")
ptw_byte :: #force_inline proc(w: ^Plain_Text_Writer, c: u8) {
	if w.err != .None {
		return
	}
	_, err := append(&w.sb.buf, c)
	if err != .None {
		w.err = err
	}
}

@(private = "file")
ptw_inlines :: proc(w: ^Plain_Text_Writer, inlines: []Inline_Node, depth: u32) {
	if w.err != .None || depth >= MAX_WALK_DEPTH {
		return
	}
	for node in inlines {
		if w.err != .None {
			return
		}
		switch n in node {
		case ^Text:
			ptw_str(w, n.text)
		case ^Soft_Break:
			ptw_byte(w, ' ')
		case ^Hard_Break:
			ptw_byte(w, '\n')
		case ^Code_Span:
			ptw_str(w, n.code)
		case ^Emphasis:
			ptw_inlines(w, n.children, depth + 1)
		case ^Strong:
			ptw_inlines(w, n.children, depth + 1)
		case ^Link:
			ptw_inlines(w, n.children, depth + 1)
		case ^Image:
			ptw_inlines(w, n.children, depth + 1)
		case ^Autolink:
			ptw_str(w, n.label)
		case ^Strikethrough:
			ptw_inlines(w, n.children, depth + 1)
		case ^Html_Inline, ^Footnote_Ref, ^Task_Marker:
		}
	}
}

@(private = "file")
ptw_block :: proc(w: ^Plain_Text_Writer, bn: Block_Node, depth: u32) {
	if bn == nil || w.err != .None || depth >= MAX_WALK_DEPTH {
		return
	}
	switch n in bn {
	case ^Document:
		for ch in n.blocks {
			ptw_block(w, ch, depth + 1)
		}
	case ^Heading:
		if strings.builder_len(w.sb) > 0 {
			ptw_byte(w, '\n')
		}
		ptw_inlines(w, n.inlines, depth + 1)
	case ^Paragraph:
		if strings.builder_len(w.sb) > 0 {
			ptw_byte(w, '\n')
		}
		ptw_inlines(w, n.inlines, depth + 1)
	case ^Block_Quote:
		for ch in n.blocks {
			ptw_block(w, ch, depth + 1)
		}
	case ^List:
		for item in n.items {
			ptw_block(w, item, depth + 1)
		}
	case ^List_Item:
		for ch in n.blocks {
			ptw_block(w, ch, depth + 1)
		}
	case ^Code_Block:
		if strings.builder_len(w.sb) > 0 {
			ptw_byte(w, '\n')
		}
		ptw_str(w, n.body)
	case ^Table:
		for row in n.rows {
			ptw_block(w, row, depth + 1)
		}
	case ^Table_Row:
		if strings.builder_len(w.sb) > 0 {
			ptw_byte(w, '\n')
		}
		for cell, i in n.cells {
			if i > 0 {
				ptw_byte(w, '\t')
			}
			if cell != nil {
				ptw_inlines(w, cell.inlines, depth + 1)
			}
		}
	case ^Table_Cell:
		ptw_inlines(w, n.inlines, depth + 1)
	case ^Footnote_Def:
		for ch in n.blocks {
			ptw_block(w, ch, depth + 1)
		}
	case ^Html_Block, ^Thematic_Break, ^Link_Ref_Def, ^Frontmatter:
	}
}

// Extract plain text from a slice of inline nodes using `allocator`.
@(require_results)
extract_inlines_plain_text :: proc(
	inlines: []Inline_Node,
	allocator: mem.Allocator,
) -> (
	string,
	mem.Allocator_Error,
) {
	if len(inlines) == 0 {
		return "", .None
	}
	b, err := strings.builder_make_len_cap(0, 64, allocator)
	if err != .None {
		return "", err
	}
	w := Plain_Text_Writer{sb = b}
	ptw_inlines(&w, inlines, 0)
	if w.err != .None {
		strings.builder_destroy(&w.sb)
		return "", w.err
	}
	return strings.to_string(w.sb), .None
}

// Extract plain text from a single Block_Node subtree using `allocator`.
@(require_results)
extract_block_plain_text :: proc(
	node: Block_Node,
	allocator: mem.Allocator,
) -> (
	string,
	mem.Allocator_Error,
) {
	if node == nil {
		return "", .None
	}
	b, err := strings.builder_make_len_cap(0, 128, allocator)
	if err != .None {
		return "", err
	}
	w := Plain_Text_Writer{sb = b}
	ptw_block(&w, node, 0)
	if w.err != .None {
		strings.builder_destroy(&w.sb)
		return "", w.err
	}
	return strings.to_string(w.sb), .None
}

// Extract plain text from an entire parsed Document using `allocator`.
@(require_results)
extract_document_plain_text :: proc(
	doc: ^Document,
	allocator: mem.Allocator,
) -> (
	string,
	mem.Allocator_Error,
) {
	if doc == nil {
		return "", .None
	}
	return extract_block_plain_text(doc, allocator)
}
