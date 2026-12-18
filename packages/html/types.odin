#+vet explicit-allocators
package mimir_html

import "mimir:diag"
import sp "mimir:span"

// HTML diagnostic codes partitioned in mimir:diag bucket M7700..=M7849.
HTML_DIAG_CODE_MIN :: diag.Diag_Code(7700)
HTML_DIAG_CODE_MAX :: diag.Diag_Code(7849)

// Lexical & tokenizer diagnostics (M7700..=M7749).
DIAG_M_HTML_FILE_TOO_LARGE         :: diag.Diag_Code(7700)
DIAG_M_HTML_UNEXPECTED_EOF         :: diag.Diag_Code(7701)
DIAG_M_HTML_UNCLOSED_COMMENT       :: diag.Diag_Code(7702)
DIAG_M_HTML_UNCLOSED_TAG           :: diag.Diag_Code(7703)
DIAG_M_HTML_UNCLOSED_CDATA         :: diag.Diag_Code(7704)
DIAG_M_HTML_UNCLOSED_DOCTYPE       :: diag.Diag_Code(7705)
DIAG_M_HTML_UNCLOSED_PI            :: diag.Diag_Code(7706)
DIAG_M_HTML_UNTERMINATED_ATTR      :: diag.Diag_Code(7707)
DIAG_M_HTML_INVALID_CHAR_REF       :: diag.Diag_Code(7708)
DIAG_M_HTML_INVALID_TAG_NAME       :: diag.Diag_Code(7709)
DIAG_M_HTML_INVALID_ATTR_NAME      :: diag.Diag_Code(7710)
DIAG_M_HTML_MISSING_ATTR_VALUE     :: diag.Diag_Code(7711)
DIAG_M_HTML_UNEXPECTED_ATTR_CHAR   :: diag.Diag_Code(7712)
DIAG_M_HTML_DUPLICATE_ATTR         :: diag.Diag_Code(7713)
DIAG_M_HTML_END_TAG_WITH_ATTRS     :: diag.Diag_Code(7714)
DIAG_M_HTML_END_TAG_SELF_CLOSING   :: diag.Diag_Code(7715)
DIAG_M_HTML_BOGUS_COMMENT          :: diag.Diag_Code(7716)
DIAG_M_HTML_MALFORMED_DOCTYPE      :: diag.Diag_Code(7717)
DIAG_M_HTML_UNEXPECTED_NULL        :: diag.Diag_Code(7718)
DIAG_M_HTML_UNCLOSED_INTERPOLATION :: diag.Diag_Code(7719)

// Tree builder & structural diagnostics (M7750..=M7849).
DIAG_M_HTML_DEPTH_LIMIT            :: diag.Diag_Code(7750)
DIAG_M_HTML_RECOVERY_LIMIT         :: diag.Diag_Code(7751)
DIAG_M_HTML_UNCLOSED_ELEMENT       :: diag.Diag_Code(7752)
DIAG_M_HTML_MISMATCHED_END_TAG     :: diag.Diag_Code(7753)
DIAG_M_HTML_STRAY_END_TAG          :: diag.Diag_Code(7754)
DIAG_M_HTML_VOID_ELEMENT_END_TAG   :: diag.Diag_Code(7755)
DIAG_M_HTML_NON_VOID_SELF_CLOSING  :: diag.Diag_Code(7756)
DIAG_M_HTML_MISPLACED_DOCTYPE      :: diag.Diag_Code(7757)
DIAG_M_HTML_CDATA_IN_HTML          :: diag.Diag_Code(7758)
DIAG_M_HTML_INVALID_PI             :: diag.Diag_Code(7759)

// Return true iff code lies within the HTML diagnostic code bucket (M7700..=M7849).
@(require_results)
is_html_diag_code :: #force_inline proc "contextless" (code: diag.Diag_Code) -> bool {
	return code >= HTML_DIAG_CODE_MIN && code <= HTML_DIAG_CODE_MAX
}

// =============================================================================
// Parse Options & Result
// =============================================================================

// Default limits when corresponding Parse_Options fields are 0.
DEFAULT_MAX_DEPTH      :: u32(256)
MAX_HARD_DEPTH         :: u32(1024)
DEFAULT_MAX_RECOVERIES :: u32(64)

// Optional HTML dialect & tooling extensions; empty bit_set `{}` is standard HTML5.
Html_Dialect_Flag :: enum u8 {
	Template_Expressions   = 0, // Parse `{expr}` interpolations in text content
	Double_Mustache        = 1, // Parse `{{expr}}` interpolations in text content
	Strict_Diagnostics     = 2, // Emit strict WHATWG tokenizer/duplicate/self-closing diagnostics
	Allow_Xml_Self_Closing = 3, // Allow `<div/>` self-closing syntax on non-void HTML elements
	Preserve_PI            = 4, // Parse `<?target data?>` as Processing_Instruction nodes
}

Html_Dialect_Flags :: bit_set[Html_Dialect_Flag; u16]

#assert(size_of(Html_Dialect_Flags) == 2 && align_of(Html_Dialect_Flags) == 2)

// Configuration for HTML parsing.
// Default options via `HTML_OPTIONS_DEFAULT`: standard HTML5, max_depth 256 (ceiling 1024),
// max_recoveries 64, decode_text = true.
Parse_Options :: struct {
	dialects:       Html_Dialect_Flags,
	max_depth:      u32,
	max_recoveries: u32,
	decode_text:    bool,
}

HTML_OPTIONS_DEFAULT :: Parse_Options{
	decode_text = true,
}

HTML_OPTIONS_STRICT :: Parse_Options{
	dialects    = {.Strict_Diagnostics},
	decode_text = true,
}

HTML_OPTIONS_TEMPLATE :: Parse_Options{
	dialects    = {.Template_Expressions, .Allow_Xml_Self_Closing},
	decode_text = true,
}

// Convenience builder returning default Parse_Options with custom dialect flags.
@(require_results)
default_options :: #force_inline proc "contextless" (dialects: Html_Dialect_Flags = {}) -> Parse_Options {
	return Parse_Options{
		dialects    = dialects,
		decode_text = true,
	}
}

// Complete output of parsing an HTML document or embedded section.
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

// Unified discriminant for all HTML AST nodes (core HTML5 + forward-ready template slots).
Node_Kind :: enum u8 {
	Invalid                = 0,
	Document               = 1,
	Doctype                = 2,
	Element                = 3,
	Text                   = 4,
	Comment                = 5,
	Cdata                  = 6,
	Processing_Instruction = 7,
	Bogus                  = 8,
	Interpolation          = 9,
	Directive_Block        = 10,
}

// Compact per-node flags stored in Node_Header.
Node_Flag :: enum u8 {
	Synthetic      = 0,
	Unclosed       = 1,
	Self_Closing   = 2,
	Implicit_Close = 3,
	Has_Entities   = 4,
	Quirks         = 5,
	Raw_Text       = 6,
	Foreign        = 7,
}

Node_Flags :: bit_set[Node_Flag; u8]

#assert(size_of(Node_Flags) == 1 && align_of(Node_Flags) == 1)

// Common 16-byte prefix embedded at byte offset 0 of every concrete HTML AST struct.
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
// 16-Byte All-Pointer AST Union
// =============================================================================

Node :: union {
	^Document,
	^Doctype,
	^Element,
	^Text,
	^Comment,
	^Cdata,
	^Processing_Instruction,
	^Bogus,
	^Interpolation,
	^Directive_Block,
}

#assert(size_of(Node) == 16 && align_of(Node) == 8)

// =============================================================================
// Supporting Enums & Arena-Only Attribute Struct
// =============================================================================

Namespace :: enum u8 {
	Html   = 0,
	Svg    = 1,
	MathML = 2,
}

Content_Model :: enum u8 {
	Normal      = 0,
	Void        = 1,
	Raw_Text    = 2,
	Rcdata      = 3,
	Script_Data = 4,
	Plaintext   = 5,
	Foreign     = 6,
}

Tag_Kind :: enum u8 {
	Normal            = 0,
	Void              = 1,
	Self_Closing      = 2,
	Implicitly_Closed = 3,
	Unclosed          = 4,
}

Quote_Kind :: enum u8 {
	None     = 0,
	Unquoted = 1,
	Single   = 2,
	Double   = 3,
}

Script_Kind :: enum u8 {
	None          = 0,
	Classic_Js    = 1,
	Module_Js     = 2,
	Import_Map    = 3,
	Json          = 4,
	TypeScript    = 5,
	Other         = 6,
}

// Arena-only attribute record preserving exact source slices, host-coordinate spans,
// zero-copy lowercase names (when already lowercase), and decoded values.
Attribute :: struct {
	span:           sp.Span,
	name_span:      sp.Span,
	value_span:     sp.Span,
	raw_value_span: sp.Span,
	name:           string,
	lower_name:     string,
	raw_value:      string,
	value:          string,
	quote:          Quote_Kind,
	has_value:      bool,
	has_entities:   bool,
	is_duplicate:   bool,
}

// =============================================================================
// Concrete Arena-Only AST Nodes (Zero Heap Containers)
// =============================================================================

Document :: struct {
	using header: Node_Header,
	children:     []Node,
	doctype:      ^Doctype,
	source_id:    sp.Source_Id,
	node_count:   u32,
	has_errors:   bool,
	oom_hit:      bool,
}

Doctype :: struct {
	using header:   Node_Header,
	name_span:      sp.Span,
	public_id_span: sp.Span,
	system_id_span: sp.Span,
	name:           string,
	public_id:      string,
	system_id:      string,
	has_name:       bool,
	has_public_id:  bool,
	has_system_id:  bool,
	force_quirks:   bool,
}

Element :: struct {
	using header:    Node_Header,
	tag_name:        string,
	lower_tag_name:  string,
	open_span:       sp.Span,
	open_name_span:  sp.Span,
	close_span:      sp.Span,
	close_name_span: sp.Span,
	body_span:       sp.Span,
	attrs:           []Attribute,
	children:        []Node,
	namespace:       Namespace,
	content_model:   Content_Model,
	tag_kind:        Tag_Kind,
}

Text :: struct {
	using header: Node_Header,
	raw:          string,
	value:        string,
}

#assert(size_of(Text) == 48 && align_of(Text) == 8)

Comment :: struct {
	using header: Node_Header,
	data_span:    sp.Span,
	data:         string,
	is_bogus:     bool,
}

Cdata :: struct {
	using header: Node_Header,
	data_span:    sp.Span,
	data:         string,
}

Processing_Instruction :: struct {
	using header: Node_Header,
	target_span:  sp.Span,
	data_span:    sp.Span,
	target:       string,
	data:         string,
}

Bogus :: struct {
	using header: Node_Header,
	raw:          string,
	diag_code:    diag.Diag_Code,
}

// Forward-ready template interpolation node (`{expr}` or `{{expr}}`).
Interpolation :: struct {
	using header: Node_Header,
	expr_span:    sp.Span,
	expr:         string,
	is_double:    bool,
}

// Forward-ready template directive block node (`{#if cond}...{/if}`).
Directive_Block :: struct {
	using header: Node_Header,
	name_span:    sp.Span,
	expr_span:    sp.Span,
	name:         string,
	expr:         string,
	children:     []Node,
}
