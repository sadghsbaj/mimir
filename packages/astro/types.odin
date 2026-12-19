#+vet explicit-allocators
package mimir_astro

import js_ast "mimir:ast"
import "mimir:diag"
import sp "mimir:span"
import css_ast "mimir_css:ast"

// =============================================================================
// Astro Diagnostic Code Partition (H5600..=H5899)
// =============================================================================

ASTRO_DIAG_CODE_MIN :: diag.Diag_Code(5600)
ASTRO_DIAG_CODE_MAX :: diag.Diag_Code(5899)

// Lexer, frontmatter, tag, attribute & expression syntax diagnostics (H5600..=H5649).
DIAG_H_ASTRO_FILE_TOO_LARGE            :: diag.Diag_Code(5600)
DIAG_H_ASTRO_UNEXPECTED_EOF            :: diag.Diag_Code(5601)
DIAG_H_ASTRO_UNCLOSED_FRONTMATTER      :: diag.Diag_Code(5602)
DIAG_H_ASTRO_MISSING_FRONTMATTER_OPEN  :: diag.Diag_Code(5603)
DIAG_H_ASTRO_UNCLOSED_COMMENT          :: diag.Diag_Code(5604)
DIAG_H_ASTRO_UNCLOSED_TAG              :: diag.Diag_Code(5605)
DIAG_H_ASTRO_UNTERMINATED_ATTR         :: diag.Diag_Code(5606)
DIAG_H_ASTRO_INVALID_TAG_NAME          :: diag.Diag_Code(5607)
DIAG_H_ASTRO_INVALID_ATTR_NAME         :: diag.Diag_Code(5608)
DIAG_H_ASTRO_MISSING_ATTR_VALUE        :: diag.Diag_Code(5609)
DIAG_H_ASTRO_UNCLOSED_EXPRESSION       :: diag.Diag_Code(5610)
DIAG_H_ASTRO_INVALID_SPREAD            :: diag.Diag_Code(5611)
DIAG_H_ASTRO_INVALID_SHORTHAND         :: diag.Diag_Code(5612)
DIAG_H_ASTRO_UNTERMINATED_TAG_COMMENT  :: diag.Diag_Code(5613)
DIAG_H_ASTRO_FRAGMENT_SHORTHAND_ATTRS  :: diag.Diag_Code(5614)
DIAG_H_ASTRO_UNTERMINATED_TEMPLATE_ATTR :: diag.Diag_Code(5615)
DIAG_H_ASTRO_UNTERMINATED_JS_COMMENT   :: diag.Diag_Code(5616)

// Structural & tag-matching diagnostics (H5650..=H5749).
DIAG_H_ASTRO_DEPTH_LIMIT               :: diag.Diag_Code(5650)
DIAG_H_ASTRO_RECOVERY_LIMIT            :: diag.Diag_Code(5651)
DIAG_H_ASTRO_UNCLOSED_ELEMENT          :: diag.Diag_Code(5652)
DIAG_H_ASTRO_MISMATCHED_END_TAG        :: diag.Diag_Code(5653)
DIAG_H_ASTRO_STRAY_END_TAG             :: diag.Diag_Code(5654)
DIAG_H_ASTRO_VOID_ELEMENT_END_TAG      :: diag.Diag_Code(5655)
DIAG_H_ASTRO_DUPLICATE_ATTR            :: diag.Diag_Code(5656)
DIAG_H_ASTRO_DUPLICATE_FRONTMATTER     :: diag.Diag_Code(5657)

// Reserved semantic analysis diagnostics partition (H5750..=H5849).
ASTRO_SEMANTIC_DIAG_CODE_MIN :: diag.Diag_Code(5750)
ASTRO_SEMANTIC_DIAG_CODE_MAX :: diag.Diag_Code(5849)

// Reserved scoped CSS diagnostics partition (H5850..=H5899).
ASTRO_CSS_DIAG_CODE_MIN :: diag.Diag_Code(5850)
ASTRO_CSS_DIAG_CODE_MAX :: diag.Diag_Code(5899)

// Return true iff code lies within the Astro diagnostic code bucket (H5600..=H5899).
@(require_results)
is_astro_diag_code :: #force_inline proc "contextless" (code: diag.Diag_Code) -> bool {
	return code >= ASTRO_DIAG_CODE_MIN && code <= ASTRO_DIAG_CODE_MAX
}

// =============================================================================
// Parse Options & Result
// =============================================================================

DEFAULT_MAX_DEPTH      :: u32(256)
MAX_HARD_DEPTH         :: u32(1024)
DEFAULT_MAX_RECOVERIES :: u32(64)

// Configuration for Astro component parsing.
Parse_Options :: struct {
	loose:               bool, // Error-tolerant mode (suppresses non-fatal error flag while still recovering)
	parse_frontmatter:   bool, // Parse `--- ... ---` frontmatter TypeScript via mimir:parser
	parse_expressions:   bool, // Parse `{...}` and `` `...` `` expressions via mimir:parser
	parse_scripts:       bool, // Parse `<script>` bodies via mimir:parser
	parse_styles:        bool, // Parse `<style>` bodies (CSS) via mimir_css:parser
	parse_inline_styles: bool, // Parse static inline `style="..."` via mimir_css:parser
	max_depth:           u32,  // 0 defaults to 256; hard ceiling 1024
	max_recoveries:      u32,  // 0 defaults to 64
}

ASTRO_OPTIONS_DEFAULT :: Parse_Options{
	loose               = false,
	parse_frontmatter   = true,
	parse_expressions   = true,
	parse_scripts       = true,
	parse_styles        = true,
	parse_inline_styles = true,
}

ASTRO_OPTIONS_LOOSE :: Parse_Options{
	loose               = true,
	parse_frontmatter   = true,
	parse_expressions   = true,
	parse_scripts       = true,
	parse_styles        = true,
	parse_inline_styles = true,
}

@(require_results)
default_options :: #force_inline proc "contextless" (loose := false) -> Parse_Options {
	opts := ASTRO_OPTIONS_DEFAULT
	opts.loose = loose
	return opts
}

// Complete output of parsing an Astro component document.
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

Node_Kind :: enum u8 {
	Invalid      = 0,
	Document     = 1,
	Frontmatter  = 2,
	Doctype      = 3,
	Element      = 4,
	Component    = 5,
	Fragment     = 6,
	Slot         = 7,
	Script_Block = 8,
	Style_Block  = 9,
	Text         = 10,
	Comment      = 11,
	Expression   = 12,
	Bogus        = 13,
}

Node_Flag :: enum u8 {
	Synthetic      = 0,
	Unclosed       = 1,
	Self_Closing   = 2,
	Has_Entities   = 3,
	Raw_Text       = 4,
	Foreign        = 5,
	No_Expressions = 6,
	Implicit       = 7,
}

Node_Flags :: bit_set[Node_Flag; u8]

#assert(size_of(Node_Flags) == 1 && align_of(Node_Flags) == 1)

// Common 16-byte prefix embedded at byte offset 0 of every concrete Astro AST node.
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
// 16-Byte All-Pointer AST Unions (Zero Heap Containers)
// =============================================================================

Node :: union {
	^Document,
	^Frontmatter,
	^Doctype,
	^Element,
	^Component,
	^Fragment,
	^Slot,
	^Script_Block,
	^Style_Block,
	^Text,
	^Comment,
	^Expression,
	^Bogus,
}

#assert(size_of(Node) == 16 && align_of(Node) == 8)

Attr_Item :: union {
	^Attribute,
	^Directive,
	^Spread_Attribute,
	^Shorthand_Attribute,
	^Tag_Comment,
}

#assert(size_of(Attr_Item) == 16 && align_of(Attr_Item) == 8)

// =============================================================================
// Supporting Enums & Flag Sets
// =============================================================================

Doc_Flag :: enum u8 {
	Has_Frontmatter      = 0,
	Has_Scoped_Style     = 1,
	Has_Global_Style     = 2,
	Has_Client_Directive = 3,
	Has_Server_Defer     = 4,
	Has_Transitions      = 5,
	Has_Slot             = 6,
	Has_Define_Vars      = 7,
	Has_Template_Element = 8,
}

Doc_Flags :: bit_set[Doc_Flag; u16]

#assert(size_of(Doc_Flags) == 2 && align_of(Doc_Flags) == 2)

Namespace :: enum u8 {
	HTML   = 0,
	SVG    = 1,
	MathML = 2,
}

Script_Kind :: enum u8 {
	Processed_Module = 0, // Hoisted Astro TS/ESM module (`<script>` or `<script src="...">`)
	Module_JS        = 1, // `<script type="module">`
	Inline_JS        = 2, // Classic inline `<script is:inline>`, `<script define:vars>`, etc.
	Json             = 3, // `<script type="application/json|application/ld+json|importmap|speculationrules">`
	Raw              = 4, // `<script is:raw>`
	Unknown          = 5, // Unknown non-JS MIME type
}

Comment_Kind :: enum u8 {
	Html     = 0, // `<!-- ... -->`
	Js_Block = 1, // `/* ... */`
	Js_Line  = 2, // `// ...`
}

Attr_Value_Kind :: enum u8 {
	Boolean          = 0, // `disabled` (no `=`)
	Quoted           = 1, // `attr="val"` or `attr='val'`
	Unquoted         = 2, // `attr=val`
	Expression       = 3, // `attr={expr}`
	Template_Literal = 4, // `` attr=`a ${b}` ``
}

Directive_Prefix :: enum u8 {
	Class_List   = 0, // `class:list`
	Set_Html     = 1, // `set:html`
	Set_Text     = 2, // `set:text`
	Client       = 3, // `client:*` (`load`, `idle`, `visible`, `media`, `only`, custom)
	Server_Defer = 4, // `server:defer`
	Transition   = 5, // `transition:*` (`name`, `animate`, `persist`, `persist-props`, etc.)
	Is_Raw       = 6, // `is:raw`
	Is_Inline    = 7, // `is:inline`
	Is_Global    = 8, // `is:global`
	Define_Vars  = 9, // `define:vars`
}

// =============================================================================
// Attribute & Directive Arena Structs
// =============================================================================

Attribute :: struct {
	span:          sp.Span,
	name_span:     sp.Span,
	value_span:    sp.Span,
	name:          string,
	name_lower:    string,
	value_kind:    Attr_Value_Kind,
	raw_value:     string,
	decoded_value: string,
	expr:          js_ast.Expr,
	inline_style:  ^css_ast.Stylesheet,
	quote:         u8,
	is_duplicate:  bool,
}

Directive :: struct {
	span:          sp.Span,
	name_span:     sp.Span,
	value_span:    sp.Span,
	prefix:        Directive_Prefix,
	full_name:     string,
	sub_name:      string,
	value_kind:    Attr_Value_Kind,
	raw_value:     string,
	decoded_value: string,
	expr:          js_ast.Expr,
	quote:         u8,
	is_duplicate:  bool,
}

Spread_Attribute :: struct {
	span:      sp.Span,
	expr_span: sp.Span,
	expr:      js_ast.Expr,
}

Shorthand_Attribute :: struct {
	span:      sp.Span,
	name_span: sp.Span,
	name:      string,
	expr:      js_ast.Expr,
}

Tag_Comment :: struct {
	span:    sp.Span,
	raw:     string,
	is_line: bool,
}

// =============================================================================
// Concrete Arena-Only AST Nodes (Zero Heap Containers)
// =============================================================================

Document :: struct {
	using header: Node_Header,
	frontmatter:  ^Frontmatter,
	doctype:      ^Doctype,
	scripts:      []^Script_Block,
	styles:       []^Style_Block,
	children:     []Node,
	source_id:    sp.Source_Id,
	node_count:   u32,
	doc_flags:    Doc_Flags,
	has_errors:   bool,
	oom_hit:      bool,
}

Frontmatter :: struct {
	using header:     Node_Header,
	open_fence_span:  sp.Span,
	close_fence_span: sp.Span,
	content_span:     sp.Span,
	raw:              string,
	program:          ^js_ast.Program,
	has_close_fence:  bool,
}

Doctype :: struct {
	using header: Node_Header,
	name:         string,
	raw:          string,
}

Element :: struct {
	using header:      Node_Header,
	open_span:         sp.Span,
	close_span:        sp.Span,
	name:              string,
	name_lower:        string,
	name_span:         sp.Span,
	attrs:             []Attr_Item,
	children:          []Node,
	ns:                Namespace,
	is_void:           bool,
	is_self_closing:   bool,
	is_custom_element: bool,
	is_raw:            bool,
}

Component :: struct {
	using header:      Node_Header,
	open_span:         sp.Span,
	close_span:        sp.Span,
	name:              string,
	name_span:         sp.Span,
	attrs:             []Attr_Item,
	children:          []Node,
	is_self_closing:   bool,
	is_fragment_named: bool,
	is_member_expr:    bool,
	is_raw:            bool,
}

Fragment :: struct {
	using header: Node_Header,
	open_span:    sp.Span,
	close_span:   sp.Span,
	children:     []Node,
	is_implicit:  bool,
}

Slot :: struct {
	using header:     Node_Header,
	open_span:        sp.Span,
	close_span:       sp.Span,
	name_span:        sp.Span,
	name_attr:        string,
	has_dynamic_name: bool,
	attrs:            []Attr_Item,
	children:         []Node,
	is_self_closing:  bool,
	is_inline:        bool,
}

Script_Block :: struct {
	using header:            Node_Header,
	open_span:               sp.Span,
	close_span:              sp.Span,
	body_span:               sp.Span,
	raw:                     string,
	attrs:                   []Attr_Item,
	program:                 ^js_ast.Program,
	script_kind:             Script_Kind,
	src_static:              string,
	is_hoisted:              bool,
	is_inline_explicit:      bool,
	is_inline_implicit:      bool,
	has_define_vars:         bool,
	has_rerun:               bool,
	in_non_hoistable_context: bool,
}

Style_Block :: struct {
	using header:             Node_Header,
	open_span:                sp.Span,
	close_span:               sp.Span,
	body_span:                sp.Span,
	raw:                      string,
	lang:                     string,
	lang_is_dynamic:          bool,
	attrs:                    []Attr_Item,
	stylesheet:               ^css_ast.Stylesheet,
	is_scoped:                bool,
	is_global:                bool,
	is_inline:                bool,
	is_extracted:             bool,
	has_define_vars:          bool,
	in_non_hoistable_context: bool,
}

Text :: struct {
	using header: Node_Header,
	raw:          string,
	decoded:      string,
	has_entities: bool,
}

Comment :: struct {
	using header: Node_Header,
	raw:          string,
	comment_kind: Comment_Kind,
}

Expression :: struct {
	using header:      Node_Header,
	expr_span:         sp.Span,
	raw:               string,
	expr:              js_ast.Expr,
	implicit_children: []Node,
	is_empty:          bool,
	is_comment_only:   bool,
}

Bogus :: struct {
	using header: Node_Header,
	raw:          string,
	diag_code:    diag.Diag_Code,
}
