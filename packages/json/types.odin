#+vet explicit-allocators
package mimir_json

import "mimir:diag"
import sp "mimir:span"

// JSON / JSONC diagnostic codes partitioned in mimir:diag bucket M7300..=M7499.
JSON_DIAG_CODE_MIN :: diag.Diag_Code(7300)
JSON_DIAG_CODE_MAX :: diag.Diag_Code(7499)

// Lexer & literal diagnostics (M7300..=M7309).
DIAG_M_JSON_UNEXPECTED_CHAR        :: diag.Diag_Code(7300)
DIAG_M_JSON_UNTERMINATED_STRING    :: diag.Diag_Code(7301)
DIAG_M_JSON_INVALID_CONTROL_CHAR   :: diag.Diag_Code(7302)
DIAG_M_JSON_INVALID_ESCAPE         :: diag.Diag_Code(7303)
DIAG_M_JSON_INVALID_UNICODE_ESCAPE :: diag.Diag_Code(7304)
DIAG_M_JSON_LONE_SURROGATE         :: diag.Diag_Code(7305)
DIAG_M_JSON_INVALID_UTF8           :: diag.Diag_Code(7306)
DIAG_M_JSON_INVALID_NUMBER         :: diag.Diag_Code(7307)
DIAG_M_JSON_NUMBER_OVERFLOW        :: diag.Diag_Code(7308)
DIAG_M_JSON_UNTERMINATED_COMMENT   :: diag.Diag_Code(7309)

// Parser & structural diagnostics (M7400..=M7407).
DIAG_M_JSON_UNEXPECTED_TOKEN :: diag.Diag_Code(7400)
DIAG_M_JSON_EXPECTED_TOKEN   :: diag.Diag_Code(7401)
DIAG_M_JSON_UNCLOSED_DELIM   :: diag.Diag_Code(7402)
DIAG_M_JSON_TRAILING_COMMA   :: diag.Diag_Code(7403)
DIAG_M_JSON_DUPLICATE_KEY    :: diag.Diag_Code(7404)
DIAG_M_JSON_TRAILING_CONTENT :: diag.Diag_Code(7405)
DIAG_M_JSON_DEPTH_LIMIT      :: diag.Diag_Code(7406)
DIAG_M_JSON_ERROR_LIMIT      :: diag.Diag_Code(7407)

// Default nesting guard when Parse_Options.max_depth == 0.
DEFAULT_MAX_DEPTH :: u32(128)

// Hard upper ceiling for Parse_Options.max_depth to guarantee stack safety.
MAX_ALLOWED_DEPTH :: u32(1024)

// Default diagnostic cap per parse when Parse_Options.max_errors == 0.
DEFAULT_MAX_ERRORS :: u32(64)

// Configuration for RFC 8259 JSON / JSONC parsing.
// Zero value {} is strict RFC 8259 with DEFAULT_MAX_DEPTH and DEFAULT_MAX_ERRORS.
Parse_Options :: struct {
	allow_comments:        bool,
	allow_trailing_commas: bool,
	reject_duplicate_keys: bool,
	retain_comments:       bool,
	allow_lone_surrogates: bool,
	disallow_bom:          bool,
	max_depth:             u32,
	max_errors:            u32,
}

// Strict RFC 8259 JSON preset (no comments, no trailing commas).
JSON_OPTIONS_STRICT :: Parse_Options{}

// JSONC preset (allows // and /* */ comments plus trailing commas in arrays and objects).
JSON_OPTIONS_JSONC :: Parse_Options{
	allow_comments        = true,
	allow_trailing_commas = true,
}

// Discriminant for a JSON Value.
Value_Kind :: enum u8 {
	Null   = 0,
	Bool   = 1,
	Int    = 2,
	Float  = 3,
	String = 4,
	Array  = 5,
	Object = 6,
}

// Bit flags storing lexical metadata on a Value without inflating its 24-byte layout.
Value_Flag :: enum u8 {
	Escaped            = 0, // String contained at least one escape sequence and was unescaped into arena.
	Negative_Zero      = 1, // Number had negative sign and evaluated to -0.0.
	Has_Trailing_Comma = 2, // Array or Object had a trailing comma before its closing delimiter.
}

Value_Flags :: bit_set[Value_Flag; u8]

// Compact 8-byte tagged-value payload union; active field is determined by Value.kind.
// For String and Array, the element/byte count is stored in Value._len.
Value_Payload :: struct #raw_union {
	bool_val:  bool,
	int_val:   i64,
	float_val: f64,
	str_ptr:   [^]u8,
	arr_ptr:   [^]Value,
	obj:       ^Object,
}

#assert(size_of(Value_Payload) == 8 && align_of(Value_Payload) == 8)

// Compact 24-byte JSON value with exact host-coordinate byte span.
Value :: struct {
	payload: Value_Payload,
	span:    sp.Span,
	_len:    u32,
	kind:    Value_Kind,
	flags:   Value_Flags,
}

#assert(size_of(Value) == 24 && align_of(Value) == 8)

// Ordered key-value member inside a JSON Object with exact key and full-member spans.
Member :: struct {
	key:      string,
	key_span: sp.Span,
	value:    Value,
	span:     sp.Span,
}

#assert(size_of(Member) == 56 && align_of(Member) == 8)

// Ordered JSON object preserving source-order members plus an optional seeded open-addressing
// lookup index (built when len(members) >= 16, last-write-wins).
Object :: struct {
	members:    []Member,
	_index:     []u32,
	span:       sp.Span,
	_hash_seed: u64,
}

// Discriminant for retained JSONC comments.
Comment_Kind :: enum u8 {
	Line  = 0, // `// ...`
	Block = 1, // `/* ... */`
}

// Retained JSONC comment with full delimiter span and inner content span.
Comment :: struct {
	span:         sp.Span,
	content_span: sp.Span,
	kind:         Comment_Kind,
}

#assert(size_of(Comment) == 24 && align_of(Comment) == 8)

// Arena-allocated JSON / JSONC document root.
Document :: struct {
	root:       Value,
	comments:   []Comment,
	span:       sp.Span,
	source_id:  sp.Source_Id,
	has_errors: bool,
	oom_hit:    bool,
	has_root:   bool,
}

// Complete output of parsing a JSON / JSONC document.
Parse_Result :: struct {
	doc:        ^Document,
	has_errors: bool,
	oom_hit:    bool,
}

// Return true iff code lies within the JSON diagnostic code bucket (M7300..=M7499).
@(require_results)
is_json_diag_code :: #force_inline proc "contextless" (code: diag.Diag_Code) -> bool {
	return code >= JSON_DIAG_CODE_MIN && code <= JSON_DIAG_CODE_MAX
}
