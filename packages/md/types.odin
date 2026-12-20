#+vet explicit-allocators
package mimir_md

import "mimir:diag"
import sp "mimir:span"

// Markdown diagnostic codes partitioned in mimir:diag bucket M7500..=M7649.
MD_DIAG_CODE_MIN :: diag.Diag_Code(7500)
MD_DIAG_CODE_MAX :: diag.Diag_Code(7649)

DIAG_M_MD_DEPTH_LIMIT          :: diag.Diag_Code(7500)
DIAG_M_MD_REF_EXPANSION_LIMIT  :: diag.Diag_Code(7501)
DIAG_M_MD_UNCLOSED_FENCE       :: diag.Diag_Code(7502)
DIAG_M_MD_DUPLICATE_LINK_REF   :: diag.Diag_Code(7503)
DIAG_M_MD_UNDEFINED_LINK_REF   :: diag.Diag_Code(7504)
DIAG_M_MD_FILE_TOO_LARGE       :: diag.Diag_Code(7505)
DIAG_M_MD_INVALID_UTF8         :: diag.Diag_Code(7506)
DIAG_M_MD_LINK_PAREN_DEPTH     :: diag.Diag_Code(7507)
DIAG_M_MD_UNCLOSED_FRONTMATTER :: diag.Diag_Code(7508)
DIAG_M_MD_INVALID_FRONTMATTER  :: diag.Diag_Code(7509)

#assert(DIAG_M_MD_DEPTH_LIMIT >= MD_DIAG_CODE_MIN && DIAG_M_MD_DEPTH_LIMIT <= MD_DIAG_CODE_MAX)
#assert(DIAG_M_MD_REF_EXPANSION_LIMIT >= MD_DIAG_CODE_MIN && DIAG_M_MD_REF_EXPANSION_LIMIT <= MD_DIAG_CODE_MAX)
#assert(DIAG_M_MD_UNCLOSED_FENCE >= MD_DIAG_CODE_MIN && DIAG_M_MD_UNCLOSED_FENCE <= MD_DIAG_CODE_MAX)
#assert(DIAG_M_MD_DUPLICATE_LINK_REF >= MD_DIAG_CODE_MIN && DIAG_M_MD_DUPLICATE_LINK_REF <= MD_DIAG_CODE_MAX)
#assert(DIAG_M_MD_UNDEFINED_LINK_REF >= MD_DIAG_CODE_MIN && DIAG_M_MD_UNDEFINED_LINK_REF <= MD_DIAG_CODE_MAX)
#assert(DIAG_M_MD_FILE_TOO_LARGE >= MD_DIAG_CODE_MIN && DIAG_M_MD_FILE_TOO_LARGE <= MD_DIAG_CODE_MAX)
#assert(DIAG_M_MD_INVALID_UTF8 >= MD_DIAG_CODE_MIN && DIAG_M_MD_INVALID_UTF8 <= MD_DIAG_CODE_MAX)
#assert(DIAG_M_MD_LINK_PAREN_DEPTH >= MD_DIAG_CODE_MIN && DIAG_M_MD_LINK_PAREN_DEPTH <= MD_DIAG_CODE_MAX)
#assert(DIAG_M_MD_UNCLOSED_FRONTMATTER >= MD_DIAG_CODE_MIN && DIAG_M_MD_UNCLOSED_FRONTMATTER <= MD_DIAG_CODE_MAX)
#assert(DIAG_M_MD_INVALID_FRONTMATTER >= MD_DIAG_CODE_MIN && DIAG_M_MD_INVALID_FRONTMATTER <= MD_DIAG_CODE_MAX)

// Return true iff code lies within the Markdown diagnostic code bucket (M7500..=M7649).
@(require_results)
is_md_diag_code :: #force_inline proc "contextless" (code: diag.Diag_Code) -> bool {
	return code >= MD_DIAG_CODE_MIN && code <= MD_DIAG_CODE_MAX
}

// =============================================================================
// Parse Options & Result
// =============================================================================

// Default limits when corresponding Parse_Options fields are 0.
DEFAULT_MAX_DEPTH               :: u32(128)
MAX_HARD_DEPTH                  :: u32(512)
DEFAULT_MAX_LINK_PAREN_DEPTH    :: u32(32)
DEFAULT_MAX_REF_EXPANSION_BYTES :: u32(16 * 1024 * 1024)

// Optional Markdown dialect extensions; empty bit_set `{}` is pure CommonMark 0.31.2.
Dialect_Flag :: enum u8 {
	Tables            = 0,
	Task_Lists        = 1,
	Strikethrough     = 2,
	Autolinks         = 3,
	Footnotes         = 4,
	Frontmatter       = 5,
	Blockquote_Alerts = 6,
}

Dialect_Flags :: bit_set[Dialect_Flag; u16]

// Standard dialect preset bitsets.
DIALECTS_COMMONMARK :: Dialect_Flags{}
DIALECTS_GFM :: Dialect_Flags{
	.Tables,
	.Task_Lists,
	.Strikethrough,
	.Autolinks,
	.Footnotes,
	.Blockquote_Alerts,
}
DIALECTS_DOCS :: Dialect_Flags{
	.Tables,
	.Task_Lists,
	.Strikethrough,
	.Autolinks,
	.Footnotes,
	.Frontmatter,
	.Blockquote_Alerts,
}

// Configuration for Markdown parsing; zero value `{}` selects pure CommonMark 0.31.2 with default limits.
Parse_Options :: struct {
	dialects:                Dialect_Flags,
	max_depth:               u32,
	max_link_paren_depth:    u32,
	max_ref_expansion_bytes: u32,
	strict_diagnostics:      bool,
}

// Preset Parse_Options configurations for CommonMark, GFM, and documentation pipelines (GFM + Frontmatter).
MD_OPTIONS_COMMONMARK :: Parse_Options{
	dialects = DIALECTS_COMMONMARK,
}

MD_OPTIONS_GFM :: Parse_Options{
	dialects = DIALECTS_GFM,
}

MD_OPTIONS_DOCS :: Parse_Options{
	dialects = DIALECTS_DOCS,
}

// Complete output of parsing a Markdown document.
Parse_Result :: struct {
	doc:        ^Document,
	has_errors: bool,
	oom_hit:    bool,
}

// =============================================================================
// Compact 16-Byte Node Header & Discriminants
// =============================================================================

// Dense 0-based AST node identifier within a parsed Document; max(u32) is NODE_ID_NONE.
Node_Id :: distinct u32

#assert(size_of(Node_Id) == 4 && align_of(Node_Id) == 4)

NODE_ID_NONE :: Node_Id(max(u32))

// Unified discriminant for all Markdown block and inline AST nodes (Phase 1 + Phase 2 slots).
Node_Kind :: enum u8 {
	Invalid        = 0,

	// Block nodes (Phase 1 CommonMark 0.31.2)
	Document       = 1,
	Heading        = 2,
	Paragraph      = 3,
	Block_Quote    = 4,
	List           = 5,
	List_Item      = 6,
	Code_Block     = 7,
	Html_Block     = 8,
	Thematic_Break = 9,
	Link_Ref_Def   = 10,

	// Block nodes (Phase 2 forward-ready slots)
	Frontmatter    = 11,
	Table          = 12,
	Table_Row      = 13,
	Table_Cell     = 14,
	Footnote_Def   = 15,

	// Inline nodes (Phase 1 CommonMark 0.31.2)
	Text           = 32,
	Soft_Break     = 33,
	Hard_Break     = 34,
	Code_Span      = 35,
	Emphasis       = 36,
	Strong         = 37,
	Link           = 38,
	Image          = 39,
	Autolink       = 40,
	Html_Inline    = 41,

	// Inline nodes (Phase 2 forward-ready slots)
	Strikethrough  = 42,
	Footnote_Ref   = 43,
	Task_Marker    = 44,
}

// Compact per-node flags stored in Node_Header.
Node_Flag :: enum u8 {
	Synthetic      = 0,
	Unclosed       = 1,
	Tight          = 2,
	Ordered        = 3,
	Fenced         = 4,
	Contiguous     = 5,
	Backslash_Esc  = 6,
	Has_Escapes    = 7,
}

Node_Flags :: bit_set[Node_Flag; u8]

#assert(size_of(Node_Flags) == 1 && align_of(Node_Flags) == 1)

// Common 16-byte prefix embedded at byte offset 0 of every concrete Markdown AST struct.
Node_Header :: struct {
	span:  sp.Span,
	id:    Node_Id,
	kind:  Node_Kind,
	flags: Node_Flags,
	meta:  u16,
}

#assert(size_of(Node_Header) == 16 && align_of(Node_Header) == 8)
#assert(offset_of(Node_Header, span) == 0 && offset_of(Node_Header, id) == 8)
#assert(offset_of(Node_Header, kind) == 12 && offset_of(Node_Header, flags) == 13 && offset_of(Node_Header, meta) == 14)

// =============================================================================
// 16-Byte All-Pointer AST Unions
// =============================================================================

Block_Node :: union {
	^Document,
	^Heading,
	^Paragraph,
	^Block_Quote,
	^List,
	^List_Item,
	^Code_Block,
	^Html_Block,
	^Thematic_Break,
	^Link_Ref_Def,
	^Frontmatter,
	^Table,
	^Table_Row,
	^Table_Cell,
	^Footnote_Def,
}

#assert(size_of(Block_Node) == 16 && align_of(Block_Node) == 8)

Inline_Node :: union {
	^Text,
	^Soft_Break,
	^Hard_Break,
	^Code_Span,
	^Emphasis,
	^Strong,
	^Link,
	^Image,
	^Autolink,
	^Html_Inline,
	^Strikethrough,
	^Footnote_Ref,
	^Task_Marker,
}

#assert(size_of(Inline_Node) == 16 && align_of(Inline_Node) == 8)

// =============================================================================
// Supporting Enums
// =============================================================================

Heading_Style :: enum u8 {
	ATX    = 0,
	Setext = 1,
}

Link_Kind :: enum u8 {
	Inline        = 0,
	Full_Ref      = 1,
	Collapsed_Ref = 2,
	Shortcut_Ref  = 3,
	Autolink      = 4,
}

// Phase 2 forward-ready enums.
Alert_Kind :: enum u8 {
	None      = 0,
	Note      = 1,
	Tip       = 2,
	Important = 3,
	Warning   = 4,
	Caution   = 5,
}

Task_State :: enum u8 {
	None      = 0,
	Unchecked = 1,
	Checked   = 2,
}

Table_Align :: enum u8 {
	None   = 0,
	Left   = 1,
	Center = 2,
	Right  = 3,
}

Frontmatter_Format :: enum u8 {
	YAML = 0,
	TOML = 1,
}

Frontmatter_Entry :: struct {
	key:        string,
	key_span:   sp.Span,
	value:      string,
	value_span: sp.Span,
	span:       sp.Span,
}

// =============================================================================
// Concrete Arena-Only Block AST Nodes (Zero Heap Containers)
// =============================================================================

Document :: struct {
	using header:  Node_Header,
	blocks:        []Block_Node,
	link_defs:     []^Link_Ref_Def,
	footnote_defs: []^Footnote_Def,
	source_id:     sp.Source_Id,
	has_errors:    bool,
	oom_hit:       bool,
}

Heading :: struct {
	using header: Node_Header,
	inlines:      []Inline_Node,
	content_span: sp.Span,
	level:        u8,
	style:        Heading_Style,
}

Paragraph :: struct {
	using header: Node_Header,
	inlines:      []Inline_Node,
}

Block_Quote :: struct {
	using header: Node_Header,
	blocks:       []Block_Node,
	alert_kind:   Alert_Kind,
}

List :: struct {
	using header: Node_Header,
	items:        []^List_Item,
	start:        u32,
	marker:       u8,
	ordered:      bool,
	tight:        bool,
}

List_Item :: struct {
	using header: Node_Header,
	blocks:       []Block_Node,
	task_state:   Task_State,
}

Code_Block :: struct {
	using header:    Node_Header,
	info_span:       sp.Span,
	meta_span:       sp.Span,
	body_span:       sp.Span,
	info:            string,
	lang:            string,
	body:            string,
	fence_len:       u16,
	fence_char:      u8,
	fenced:          bool,
	body_contiguous: bool,
}

Html_Block :: struct {
	using header: Node_Header,
	raw:          string,
	html_kind:    u8,
}

Thematic_Break :: struct {
	using header: Node_Header,
	marker:       u8,
}

Link_Ref_Def :: struct {
	using header:     Node_Header,
	label_span:       sp.Span,
	dest_span:        sp.Span,
	title_span:       sp.Span,
	label:            string,
	normalized_label: string,
	dest:             string,
	title:            string,
}

// Phase 2 block structs.
Frontmatter :: struct {
	using header: Node_Header,
	body_span:    sp.Span,
	raw:          string,
	delimiter:    string,
	entries:      []Frontmatter_Entry,
	format:       Frontmatter_Format,
	unclosed:     bool,
}

Table :: struct {
	using header: Node_Header,
	alignments:   []Table_Align,
	rows:         []^Table_Row,
}

Table_Row :: struct {
	using header: Node_Header,
	cells:        []^Table_Cell,
	is_header:    bool,
}

Table_Cell :: struct {
	using header: Node_Header,
	inlines:      []Inline_Node,
	align:        Table_Align,
	is_header:    bool,
}

Footnote_Def :: struct {
	using header:     Node_Header,
	label_span:       sp.Span,
	label:            string,
	normalized_label: string,
	blocks:           []Block_Node,
}

// =============================================================================
// Concrete Arena-Only Inline AST Nodes (Zero Heap Containers)
// =============================================================================

Text :: struct {
	using header: Node_Header,
	text:         string,
}

Soft_Break :: struct {
	using header: Node_Header,
}

Hard_Break :: struct {
	using header: Node_Header,
	is_backslash: bool,
}

Code_Span :: struct {
	using header: Node_Header,
	code:         string,
	tick_count:   u16,
}

Emphasis :: struct {
	using header: Node_Header,
	children:     []Inline_Node,
	marker:       u8,
}

Strong :: struct {
	using header: Node_Header,
	children:     []Inline_Node,
	marker:       u8,
}

Link :: struct {
	using header: Node_Header,
	children:     []Inline_Node,
	dest:         string,
	title:        string,
	label:        string,
	dest_span:    sp.Span,
	title_span:   sp.Span,
	link_kind:    Link_Kind,
}

Image :: struct {
	using header: Node_Header,
	children:     []Inline_Node,
	dest:         string,
	title:        string,
	label:        string,
	dest_span:    sp.Span,
	title_span:   sp.Span,
	link_kind:    Link_Kind,
}

Autolink :: struct {
	using header: Node_Header,
	dest:         string,
	label:        string,
	is_email:     bool,
}

Html_Inline :: struct {
	using header: Node_Header,
	raw:          string,
}

// Phase 2 inline structs.
Strikethrough :: struct {
	using header: Node_Header,
	children:     []Inline_Node,
	marker_len:   u8,
}

Footnote_Ref :: struct {
	using header:     Node_Header,
	label:            string,
	normalized_label: string,
}

Task_Marker :: struct {
	using header: Node_Header,
	checked:      bool,
}
