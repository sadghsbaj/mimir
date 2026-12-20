#+vet explicit-allocators
package mimir_xml

import "mimir:diag"
import sp "mimir:span"

// XML 1.0 + Namespaces 1.0 diagnostic codes partitioned in mimir:diag bucket M7650..=M7699.
XML_DIAG_CODE_MIN :: diag.Diag_Code(7650)
XML_DIAG_CODE_MAX :: diag.Diag_Code(7699)

// Lexical & encoding diagnostics (M7650..=M7659).
DIAG_M_XML_FILE_TOO_LARGE        :: diag.Diag_Code(7650)
DIAG_M_XML_INVALID_UTF8          :: diag.Diag_Code(7651)
DIAG_M_XML_INVALID_CHAR          :: diag.Diag_Code(7652)
DIAG_M_XML_UNEXPECTED_EOF        :: diag.Diag_Code(7653)
DIAG_M_XML_UNEXPECTED_CHAR       :: diag.Diag_Code(7654)
DIAG_M_XML_INVALID_XML_DECL      :: diag.Diag_Code(7655)
DIAG_M_XML_MISPLACED_XML_DECL    :: diag.Diag_Code(7656)
DIAG_M_XML_INVALID_NAME          :: diag.Diag_Code(7657)
DIAG_M_XML_INVALID_QNAME         :: diag.Diag_Code(7658)
DIAG_M_XML_UNCLOSED_TAG          :: diag.Diag_Code(7659)

// Structural & tag diagnostics (M7660..=M7669).
DIAG_M_XML_MISMATCHED_TAG        :: diag.Diag_Code(7660)
DIAG_M_XML_STRAY_END_TAG         :: diag.Diag_Code(7661)
DIAG_M_XML_UNCLOSED_ELEMENT      :: diag.Diag_Code(7662)
DIAG_M_XML_MISSING_ROOT          :: diag.Diag_Code(7663)
DIAG_M_XML_MULTIPLE_ROOTS        :: diag.Diag_Code(7664)
DIAG_M_XML_CONTENT_OUTSIDE_ROOT  :: diag.Diag_Code(7665)
DIAG_M_XML_INVALID_ATTR          :: diag.Diag_Code(7666)
DIAG_M_XML_UNTERMINATED_ATTR     :: diag.Diag_Code(7667)
DIAG_M_XML_LT_IN_ATTR            :: diag.Diag_Code(7668)
DIAG_M_XML_DUPLICATE_ATTR        :: diag.Diag_Code(7669)

// Entity, comment, CDATA, PI, DOCTYPE & namespace diagnostics (M7670..=M7688).
DIAG_M_XML_INVALID_ENTITY_REF    :: diag.Diag_Code(7670)
DIAG_M_XML_UNKNOWN_ENTITY        :: diag.Diag_Code(7671)
DIAG_M_XML_INVALID_CHAR_REF      :: diag.Diag_Code(7672)
DIAG_M_XML_ENTITY_EXPANSION_LIMIT :: diag.Diag_Code(7673)
DIAG_M_XML_ENTITY_CYCLE          :: diag.Diag_Code(7674)
DIAG_M_XML_DTD_ENTITY_DISALLOWED :: diag.Diag_Code(7675)
DIAG_M_XML_CDATA_END_IN_TEXT     :: diag.Diag_Code(7676)
DIAG_M_XML_UNCLOSED_COMMENT      :: diag.Diag_Code(7677)
DIAG_M_XML_DOUBLE_DASH_IN_COMMENT :: diag.Diag_Code(7678)
DIAG_M_XML_UNCLOSED_CDATA        :: diag.Diag_Code(7679)
DIAG_M_XML_UNCLOSED_PI           :: diag.Diag_Code(7680)
DIAG_M_XML_RESERVED_PI_TARGET    :: diag.Diag_Code(7681)
DIAG_M_XML_INVALID_DOCTYPE       :: diag.Diag_Code(7682)
DIAG_M_XML_MISPLACED_DOCTYPE     :: diag.Diag_Code(7683)
DIAG_M_XML_UNCLOSED_DOCTYPE      :: diag.Diag_Code(7684)
DIAG_M_XML_UNBOUND_PREFIX        :: diag.Diag_Code(7685)
DIAG_M_XML_INVALID_NS_DECL       :: diag.Diag_Code(7686)
DIAG_M_XML_DEPTH_LIMIT           :: diag.Diag_Code(7687)
DIAG_M_XML_ERROR_LIMIT           :: diag.Diag_Code(7688)

// Return true iff code lies within the XML diagnostic code bucket (M7650..=M7699).
@(require_results)
is_xml_diag_code :: #force_inline proc "contextless" (code: diag.Diag_Code) -> bool {
	return code >= XML_DIAG_CODE_MIN && code <= XML_DIAG_CODE_MAX
}

// =============================================================================
// Standard XML Namespace Constants
// =============================================================================

XML_NS_PREFIX   :: "xml"
XMLNS_NS_PREFIX :: "xmlns"
XML_NS_URI      :: "http://www.w3.org/XML/1998/namespace"
XMLNS_NS_URI    :: "http://www.w3.org/2000/xmlns/"

// =============================================================================
// Parse Options & Limits
// =============================================================================

DEFAULT_MAX_DEPTH             :: u32(256)
MAX_HARD_DEPTH                :: u32(1024)
DEFAULT_MAX_ERRORS            :: u32(64)
DEFAULT_MAX_ENTITY_EXPANSIONS :: u32(10_000)
MAX_ALLOWED_ENTITY_EXPANSIONS :: u32(100_000)

// Configuration for XML 1.0 (Fifth Edition) + XML Namespaces 1.0 parsing.
// Prefer `XML_OPTIONS_DEFAULT` (or `default_options()`) so `resolve_namespaces` defaults to `true`.
Parse_Options :: struct {
	allow_dtd_entities:       bool,
	allow_fragment:           bool,
	preserve_whitespace_text: bool,
	resolve_namespaces:       bool,
	max_depth:                u32,
	max_errors:               u32,
	max_entity_expansions:    u32,
}

// Standard XML 1.0 + Namespaces 1.0 preset (XXE/billion-laughs safe, whitespace text preserved).
XML_OPTIONS_DEFAULT :: Parse_Options{
	allow_dtd_entities       = false,
	allow_fragment           = false,
	preserve_whitespace_text = true,
	resolve_namespaces       = true,
}

// Compact XML preset that drops indentation/whitespace-only text nodes between elements.
XML_OPTIONS_COMPACT :: Parse_Options{
	allow_dtd_entities       = false,
	allow_fragment           = false,
	preserve_whitespace_text = false,
	resolve_namespaces       = true,
}

// Fragment preset allowing multiple top-level elements and top-level text (e.g. AI prompt tags).
XML_OPTIONS_FRAGMENT :: Parse_Options{
	allow_dtd_entities       = false,
	allow_fragment           = true,
	preserve_whitespace_text = true,
	resolve_namespaces       = true,
}

// Convenience builder returning `XML_OPTIONS_DEFAULT`.
@(require_results)
default_options :: #force_inline proc "contextless" () -> Parse_Options {
	return XML_OPTIONS_DEFAULT
}

// Complete output of parsing an XML document or embedded section.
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

// Unified discriminant for all XML AST nodes.
Node_Kind :: enum u8 {
	Invalid                = 0,
	Document               = 1,
	Element                = 2,
	Text                   = 3,
	Cdata                  = 4,
	Comment                = 5,
	Processing_Instruction = 6,
	Doctype                = 7,
	Xml_Decl               = 8,
}

// Compact per-node flags stored in Node_Header.
Node_Flag :: enum u8 {
	Self_Closing    = 0,
	Unclosed        = 1,
	Has_Entities    = 2,
	Whitespace_Only = 3,
	Normalized_Eol  = 4,
	Has_Namespaces  = 5,
}

Node_Flags :: bit_set[Node_Flag; u8]

#assert(size_of(Node_Flags) == 1 && align_of(Node_Flags) == 1)

// Common 16-byte prefix embedded at byte offset 0 of every concrete XML AST struct.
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
	^Element,
	^Text,
	^Cdata,
	^Comment,
	^Processing_Instruction,
	^Doctype,
	^Xml_Decl,
}

#assert(size_of(Node) == 16 && align_of(Node) == 8)

// =============================================================================
// Supporting Enums & Arena-Only Sub-Structs (Zero Heap Containers)
// =============================================================================

Quote_Kind :: enum u8 {
	None   = 0,
	Single = 1,
	Double = 2,
}

Standalone_Kind :: enum u8 {
	Unspecified = 0,
	Yes         = 1,
	No          = 2,
}

// Scoped XML namespace declaration (`xmlns="..."` has empty `prefix`; `xmlns:p="..."` has `prefix = "p"`).
Namespace_Decl :: struct {
	prefix: string,
	uri:    string,
	span:   sp.Span,
}

// Arena-only attribute record preserving raw and normalized/decoded values, namespace info, and exact spans.
Attribute :: struct {
	prefix:         string,
	local_name:     string,
	qualified_name: string,
	namespace_uri:  string,
	value:          string,
	raw_value:      string,
	span:           sp.Span,
	name_span:      sp.Span,
	value_span:     sp.Span,
	quote:          Quote_Kind,
	has_entities:   bool,
}

// Internal subset `<!ENTITY ...>` declaration recorded on a `Doctype` node.
Entity_Decl :: struct {
	name:        string,
	value:       string,
	public_id:   string,
	system_id:   string,
	span:        sp.Span,
	is_external: bool,
	is_param:    bool,
}

// =============================================================================
// Concrete Arena-Only AST Nodes (Zero Heap Containers)
// =============================================================================

Document :: struct {
	using header: Node_Header,
	xml_decl:     ^Xml_Decl,
	doctype:      ^Doctype,
	root:         ^Element,
	children:     []Node,
	source_id:    sp.Source_Id,
	node_count:   u32,
	has_errors:   bool,
	oom_hit:      bool,
}

Xml_Decl :: struct {
	using header: Node_Header,
	version:      string,
	encoding:     string,
	standalone:   Standalone_Kind,
}

Doctype :: struct {
	using header: Node_Header,
	name:         string,
	public_id:    string,
	system_id:    string,
	entities:     []Entity_Decl,
}

Element :: struct {
	using header:   Node_Header,
	prefix:         string,
	local_name:     string,
	qualified_name: string,
	namespace_uri:  string,
	open_span:      sp.Span,
	close_span:     sp.Span,
	body_span:      sp.Span,
	attrs:          []Attribute,
	namespaces:     []Namespace_Decl,
	children:       []Node,
}

Text :: struct {
	using header: Node_Header,
	value:        string,
	raw:          string,
	has_entities: bool,
}

Cdata :: struct {
	using header: Node_Header,
	value:        string,
	data_span:    sp.Span,
}

Comment :: struct {
	using header: Node_Header,
	data:         string,
	data_span:    sp.Span,
}

Processing_Instruction :: struct {
	using header: Node_Header,
	target:       string,
	data:         string,
	target_span:  sp.Span,
	data_span:    sp.Span,
}
