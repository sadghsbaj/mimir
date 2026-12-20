#+vet explicit-allocators
package mimir_yaml

import "mimir:diag"
import sp "mimir:span"

// YAML 1.2.2 diagnostic codes partitioned in mimir:diag bucket M7850..=M7999.
YAML_DIAG_CODE_MIN :: diag.Diag_Code(7850)
YAML_DIAG_CODE_MAX :: diag.Diag_Code(7999)

// Scanner & lexical diagnostics (M7850..=M7899).
DIAG_M_YAML_UNEXPECTED_CHAR          :: diag.Diag_Code(7850)
DIAG_M_YAML_TAB_INDENT               :: diag.Diag_Code(7851)
DIAG_M_YAML_UNTERMINATED_STRING      :: diag.Diag_Code(7852)
DIAG_M_YAML_INVALID_ESCAPE           :: diag.Diag_Code(7853)
DIAG_M_YAML_INVALID_UNICODE_ESCAPE   :: diag.Diag_Code(7854)
DIAG_M_YAML_LONE_SURROGATE           :: diag.Diag_Code(7855)
DIAG_M_YAML_INVALID_BLOCK_HEADER     :: diag.Diag_Code(7856)
DIAG_M_YAML_INVALID_BLOCK_INDENT     :: diag.Diag_Code(7857)
DIAG_M_YAML_INVALID_DIRECTIVE        :: diag.Diag_Code(7858)
DIAG_M_YAML_DUPLICATE_YAML_DIRECTIVE :: diag.Diag_Code(7859)
DIAG_M_YAML_INVALID_ANCHOR           :: diag.Diag_Code(7860)
DIAG_M_YAML_INVALID_ALIAS            :: diag.Diag_Code(7861)
DIAG_M_YAML_INVALID_TAG              :: diag.Diag_Code(7862)
DIAG_M_YAML_SIMPLE_KEY_TOO_LONG      :: diag.Diag_Code(7863)
DIAG_M_YAML_INVALID_COMMENT          :: diag.Diag_Code(7864)
DIAG_M_YAML_INVALID_BOM              :: diag.Diag_Code(7865)
DIAG_M_YAML_INVALID_UTF8             :: diag.Diag_Code(7866)
DIAG_M_YAML_INVALID_CONTROL_CHAR     :: diag.Diag_Code(7867)

// Parser, structural & semantic diagnostics (M7900..=M7949).
DIAG_M_YAML_UNEXPECTED_TOKEN       :: diag.Diag_Code(7900)
DIAG_M_YAML_EXPECTED_TOKEN         :: diag.Diag_Code(7901)
DIAG_M_YAML_UNCLOSED_DELIM         :: diag.Diag_Code(7902)
DIAG_M_YAML_INVALID_INDENT         :: diag.Diag_Code(7903)
DIAG_M_YAML_DUPLICATE_KEY          :: diag.Diag_Code(7904)
DIAG_M_YAML_DUPLICATE_ANCHOR_PROP  :: diag.Diag_Code(7905)
DIAG_M_YAML_DUPLICATE_TAG_PROP     :: diag.Diag_Code(7906)
DIAG_M_YAML_ALIAS_WITH_PROPERTIES  :: diag.Diag_Code(7907)
DIAG_M_YAML_UNDEFINED_ALIAS        :: diag.Diag_Code(7908)
DIAG_M_YAML_CYCLIC_ALIAS           :: diag.Diag_Code(7909)
DIAG_M_YAML_ALIAS_EXPANSION_LIMIT  :: diag.Diag_Code(7910)
DIAG_M_YAML_UNDEFINED_TAG_HANDLE   :: diag.Diag_Code(7911)
DIAG_M_YAML_INVALID_DOC_MARKER     :: diag.Diag_Code(7912)
DIAG_M_YAML_EXPECTED_DOC_START     :: diag.Diag_Code(7913)
DIAG_M_YAML_MULTIPLE_DOCUMENTS     :: diag.Diag_Code(7914)
DIAG_M_YAML_DEPTH_LIMIT            :: diag.Diag_Code(7915)
DIAG_M_YAML_ERROR_LIMIT            :: diag.Diag_Code(7916)
DIAG_M_YAML_FILE_TOO_LARGE         :: diag.Diag_Code(7917)
DIAG_M_YAML_TAG_EXPANSION_LIMIT    :: diag.Diag_Code(7918)

// Default nesting guard when Parse_Options.max_depth == 0.
DEFAULT_MAX_DEPTH :: u32(128)

// Hard upper ceiling for Parse_Options.max_depth to guarantee stack safety.
MAX_ALLOWED_DEPTH :: u32(1024)

// Default diagnostic cap per parse when Parse_Options.max_errors == 0.
DEFAULT_MAX_ERRORS :: u32(64)

// Default alias expansion budget (billion-laughs DoS guard) when Parse_Options.max_alias_expansions == 0.
DEFAULT_MAX_ALIAS_EXPANSIONS :: u32(10_000)

// Default cumulative byte budget for allocated resolved %TAG URIs per parse (DoS guard)
// when Parse_Options.max_tag_uri_bytes == 0.
DEFAULT_MAX_TAG_URI_BYTES :: u32(1 * 1024 * 1024)

// Hard upper ceiling for Parse_Options.max_tag_uri_bytes to bound worst-case arena amplification.
MAX_ALLOWED_TAG_URI_BYTES :: u32(16 * 1024 * 1024)

// Configuration for YAML 1.2.2 parsing.
// Zero value {} selects strict YAML 1.2.2 Core Schema with default safety bounds.
Parse_Options :: struct {
	retain_comments:         bool,
	reject_duplicate_keys:   bool,
	allow_cyclic_aliases:    bool,
	allow_undefined_aliases: bool,
	max_depth:               u32,
	max_errors:              u32,
	max_alias_expansions:    u32,
	max_tag_uri_bytes:       u32,
}

// Discriminant for a YAML 1.2.2 Value.
Value_Kind :: enum u8 {
	Null     = 0,
	Bool     = 1,
	Int      = 2,
	Float    = 3,
	String   = 4,
	Sequence = 5,
	Mapping  = 6,
	Alias    = 7,
}

// Lexical style of a YAML scalar node (preserved for tooling and canonical event output).
Scalar_Style :: enum u8 {
	Plain         = 0,
	Single_Quoted = 1,
	Double_Quoted = 2,
	Literal       = 3,
	Folded        = 4,
}

// Compact bit flags storing lexical and structural metadata without inflating the 32-byte Value.
Value_Flag :: enum u8 {
	Flow          = 0, // Sequence or Mapping was written in flow style (`[]` or `{}`).
	Escaped       = 1, // Scalar text was unescaped/unfolded into arena memory rather than zero-copy sliced.
	Negative_Zero = 2, // Float value is -0.0.
	Implicit_Null = 3, // Synthesized empty plain scalar (e.g. missing value after `:` or empty `-` entry).
	Single_Pair   = 4, // Implicit single-pair flow mapping inside a flow sequence (`[a: b]`).
}

Value_Flags :: bit_set[Value_Flag; u8]

// Optional node properties (anchor, tag, or raw scalar text for tagged non-string values).
// Nil for ~99% of YAML nodes to keep the hot Value layout compact at 32 bytes.
Node_Props :: struct {
	anchor:       string,
	anchor_span:  sp.Span,
	tag:          string, // Resolved tag URI/local tag (e.g. "tag:yaml.org,2002:str", "!local", "!").
	tag_raw:      string, // Raw tag token as written in source (e.g. "!!str").
	tag_span:     sp.Span,
	raw_text:     string, // Decoded scalar text when a non-String value was quoted or had escapes.
	has_raw_text: bool,   // True iff raw_text was explicitly captured (including empty block scalars).
}

// Zero-copy pointer graph entry for an `*alias` node.
Alias_Ref :: struct {
	name:      string,
	name_span: sp.Span,
	target:    ^Value, // Resolved target Value in arena (nil if undefined).
	is_cycle:  bool,   // True iff dereferencing this alias forms a cycle back to an ancestor node.
}

// Compact 8-byte tagged-value payload union; active field is determined by Value.kind.
// For String and Sequence, the byte/element length is stored in Value._len.
Value_Payload :: struct #raw_union {
	bool_val:  bool,
	int_val:   i64,
	float_val: f64,
	str_ptr:   [^]u8,
	seq_ptr:   [^]Value,
	map_ptr:   ^Mapping,
	alias_ptr: ^Alias_Ref,
}

#assert(size_of(Value_Payload) == 8 && align_of(Value_Payload) == 8)

// Compact 32-byte YAML 1.2.2 value with exact host-coordinate byte span.
Value :: struct {
	payload: Value_Payload,
	props:   ^Node_Props,
	span:    sp.Span,
	_len:    u32,
	kind:    Value_Kind,
	style:   Scalar_Style,
	flags:   Value_Flags,
}

#assert(size_of(Value) == 32 && align_of(Value) == 8)

// Ordered key-value entry inside a YAML Mapping supporting full scalar, null, and complex keys.
Mapping_Entry :: struct {
	key:   Value,
	value: Value,
	span:  sp.Span,
}

#assert(size_of(Mapping_Entry) == 72 && align_of(Mapping_Entry) == 8)

// Ordered YAML mapping preserving source-order entries plus an optional seeded open-addressing
// lookup index built when the mapping contains >= 16 string keys (last-write-wins).
Mapping :: struct {
	entries:    []Mapping_Entry,
	_index:     []u32,
	_hash_seed: u64,
	span:       sp.Span,
}

// Retained YAML line comment (`# ...`) with full span and content span (excluding `#`).
Comment :: struct {
	span:         sp.Span,
	content_span: sp.Span,
}

#assert(size_of(Comment) == 16 && align_of(Comment) == 8)

// Discriminant for a YAML document directive (`%YAML`, `%TAG`, or reserved `%...`).
Directive_Kind :: enum u8 {
	YAML     = 0,
	TAG      = 1,
	Reserved = 2,
}

// Parsed YAML directive attached to a Document.
Directive :: struct {
	kind:   Directive_Kind,
	name:   string, // Directive name without `%` (e.g. "YAML", "TAG").
	handle: string, // For %TAG: tag handle (e.g. "!", "!!", "!e!").
	prefix: string, // For %TAG: tag prefix URI; for %YAML: version string (e.g. "1.2").
	span:   sp.Span,
}

// Single YAML document within a Stream.
Document :: struct {
	root:                Value,
	directives:          []Directive,
	span:                sp.Span,
	has_root:            bool,
	has_explicit_start:  bool, // Document opened with `---`.
	has_explicit_end:    bool, // Document closed with `...`.
	version_major:       u8,
	version_minor:       u8,
	has_yaml_directive:  bool,
}

// Complete YAML 1.2.2 stream containing zero or more documents and optional retained comments.
Stream :: struct {
	documents:  []Document,
	comments:   []Comment,
	span:       sp.Span,
	source_id:  sp.Source_Id,
	has_errors: bool,
	oom_hit:    bool,
}

// Complete output of parsing a YAML 1.2.2 stream or single document.
Parse_Result :: struct {
	stream:     ^Stream,
	doc:        ^Document, // Convenience pointer to stream.documents[0] when present, else nil.
	has_errors: bool,
	oom_hit:    bool,
}

// Return true iff code lies within the YAML diagnostic code bucket (M7850..=M7999).
@(require_results)
is_yaml_diag_code :: #force_inline proc "contextless" (code: diag.Diag_Code) -> bool {
	return code >= YAML_DIAG_CODE_MIN && code <= YAML_DIAG_CODE_MAX
}
