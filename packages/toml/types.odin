#+vet explicit-allocators
package mimir_toml

import "mimir:diag"
import sp "mimir:span"

// TOML diagnostic codes partitioned in mimir:diag bucket M7001..=M7299.
TOML_DIAG_CODE_MIN :: diag.Diag_Code(7001)
TOML_DIAG_CODE_MAX :: diag.Diag_Code(7299)

// Lexer & literal diagnostics (M7001..=M7099).
DIAG_M_UNEXPECTED_CHAR        :: diag.Diag_Code(7001)
DIAG_M_INVALID_CONTROL_CHAR   :: diag.Diag_Code(7002)
DIAG_M_UNTERMINATED_STRING    :: diag.Diag_Code(7003)
DIAG_M_INVALID_ESCAPE         :: diag.Diag_Code(7004)
DIAG_M_INVALID_UNICODE_ESCAPE :: diag.Diag_Code(7005)
DIAG_M_INVALID_NUMBER         :: diag.Diag_Code(7006)
DIAG_M_INTEGER_OVERFLOW       :: diag.Diag_Code(7007)
DIAG_M_INVALID_DATETIME       :: diag.Diag_Code(7008)
DIAG_M_INVALID_UTF8           :: diag.Diag_Code(7009)

// Parser & semantic diagnostics (M7200..=M7299).
DIAG_M_UNEXPECTED_TOKEN           :: diag.Diag_Code(7200)
DIAG_M_EXPECTED_TOKEN             :: diag.Diag_Code(7201)
DIAG_M_INVALID_KEY                :: diag.Diag_Code(7202)
DIAG_M_DUPLICATE_KEY              :: diag.Diag_Code(7203)
DIAG_M_REDEFINED_TABLE            :: diag.Diag_Code(7204)
DIAG_M_INLINE_TABLE_NEWLINE       :: diag.Diag_Code(7205)
DIAG_M_INLINE_TABLE_TRAILING_COMMA :: diag.Diag_Code(7206)
DIAG_M_INLINE_TABLE_IMMUTABLE     :: diag.Diag_Code(7207)
DIAG_M_STATIC_ARRAY_MUTATION      :: diag.Diag_Code(7208)
DIAG_M_EXPECTED_NEWLINE           :: diag.Diag_Code(7209)
DIAG_M_UNCLOSED_DELIM             :: diag.Diag_Code(7210)
DIAG_M_DEPTH_LIMIT                :: diag.Diag_Code(7211)
DIAG_M_ERROR_LIMIT                :: diag.Diag_Code(7212)

// Compile-time guarantee that every TOML diagnostic code stays strictly inside M7001..=M7299
// (disjoint from JSON 7300..=7499, MD 7500..=7649, XML 7650..=7699, YAML 7850..=7999).
#assert(DIAG_M_UNEXPECTED_CHAR        >= TOML_DIAG_CODE_MIN && DIAG_M_UNEXPECTED_CHAR        <= TOML_DIAG_CODE_MAX)
#assert(DIAG_M_INVALID_CONTROL_CHAR   >= TOML_DIAG_CODE_MIN && DIAG_M_INVALID_CONTROL_CHAR   <= TOML_DIAG_CODE_MAX)
#assert(DIAG_M_UNTERMINATED_STRING    >= TOML_DIAG_CODE_MIN && DIAG_M_UNTERMINATED_STRING    <= TOML_DIAG_CODE_MAX)
#assert(DIAG_M_INVALID_ESCAPE         >= TOML_DIAG_CODE_MIN && DIAG_M_INVALID_ESCAPE         <= TOML_DIAG_CODE_MAX)
#assert(DIAG_M_INVALID_UNICODE_ESCAPE >= TOML_DIAG_CODE_MIN && DIAG_M_INVALID_UNICODE_ESCAPE <= TOML_DIAG_CODE_MAX)
#assert(DIAG_M_INVALID_NUMBER         >= TOML_DIAG_CODE_MIN && DIAG_M_INVALID_NUMBER         <= TOML_DIAG_CODE_MAX)
#assert(DIAG_M_INTEGER_OVERFLOW       >= TOML_DIAG_CODE_MIN && DIAG_M_INTEGER_OVERFLOW       <= TOML_DIAG_CODE_MAX)
#assert(DIAG_M_INVALID_DATETIME       >= TOML_DIAG_CODE_MIN && DIAG_M_INVALID_DATETIME       <= TOML_DIAG_CODE_MAX)
#assert(DIAG_M_INVALID_UTF8           >= TOML_DIAG_CODE_MIN && DIAG_M_INVALID_UTF8           <= TOML_DIAG_CODE_MAX)
#assert(DIAG_M_UNEXPECTED_TOKEN           >= TOML_DIAG_CODE_MIN && DIAG_M_UNEXPECTED_TOKEN           <= TOML_DIAG_CODE_MAX)
#assert(DIAG_M_EXPECTED_TOKEN             >= TOML_DIAG_CODE_MIN && DIAG_M_EXPECTED_TOKEN             <= TOML_DIAG_CODE_MAX)
#assert(DIAG_M_INVALID_KEY                >= TOML_DIAG_CODE_MIN && DIAG_M_INVALID_KEY                <= TOML_DIAG_CODE_MAX)
#assert(DIAG_M_DUPLICATE_KEY              >= TOML_DIAG_CODE_MIN && DIAG_M_DUPLICATE_KEY              <= TOML_DIAG_CODE_MAX)
#assert(DIAG_M_REDEFINED_TABLE            >= TOML_DIAG_CODE_MIN && DIAG_M_REDEFINED_TABLE            <= TOML_DIAG_CODE_MAX)
#assert(DIAG_M_INLINE_TABLE_NEWLINE       >= TOML_DIAG_CODE_MIN && DIAG_M_INLINE_TABLE_NEWLINE       <= TOML_DIAG_CODE_MAX)
#assert(DIAG_M_INLINE_TABLE_TRAILING_COMMA >= TOML_DIAG_CODE_MIN && DIAG_M_INLINE_TABLE_TRAILING_COMMA <= TOML_DIAG_CODE_MAX)
#assert(DIAG_M_INLINE_TABLE_IMMUTABLE     >= TOML_DIAG_CODE_MIN && DIAG_M_INLINE_TABLE_IMMUTABLE     <= TOML_DIAG_CODE_MAX)
#assert(DIAG_M_STATIC_ARRAY_MUTATION      >= TOML_DIAG_CODE_MIN && DIAG_M_STATIC_ARRAY_MUTATION      <= TOML_DIAG_CODE_MAX)
#assert(DIAG_M_EXPECTED_NEWLINE           >= TOML_DIAG_CODE_MIN && DIAG_M_EXPECTED_NEWLINE           <= TOML_DIAG_CODE_MAX)
#assert(DIAG_M_UNCLOSED_DELIM             >= TOML_DIAG_CODE_MIN && DIAG_M_UNCLOSED_DELIM             <= TOML_DIAG_CODE_MAX)
#assert(DIAG_M_DEPTH_LIMIT                >= TOML_DIAG_CODE_MIN && DIAG_M_DEPTH_LIMIT                <= TOML_DIAG_CODE_MAX)
#assert(DIAG_M_ERROR_LIMIT                >= TOML_DIAG_CODE_MIN && DIAG_M_ERROR_LIMIT                <= TOML_DIAG_CODE_MAX)

// Default nesting guard when Parse_Options.max_depth == 0.
DEFAULT_MAX_DEPTH :: u32(128)

// Hard upper ceiling for Parse_Options.max_depth to guarantee stack safety.
MAX_ALLOWED_DEPTH :: u32(1024)

// Default diagnostic cap per parse when Parse_Options.max_errors == 0.
DEFAULT_MAX_ERRORS :: u32(64)

// Configuration for TOML v1.0.0 parsing; zero value {} uses DEFAULT_MAX_DEPTH and DEFAULT_MAX_ERRORS.
Parse_Options :: struct {
	retain_comments: bool,
	max_depth:       u32,
	max_errors:      u32,
}

// Discriminant for a TOML v1.0.0 Value.
Value_Kind :: enum u8 {
	String           = 0,
	Integer          = 1,
	Float            = 2,
	Bool             = 3,
	Offset_Date_Time = 4,
	Local_Date_Time  = 5,
	Local_Date       = 6,
	Local_Time       = 7,
	Array            = 8,
	Table            = 9,
}

// Discriminant for RFC 3339 / TOML v1.0.0 temporal values.
Date_Time_Kind :: enum u8 {
	Offset_Date_Time = 0,
	Local_Date_Time  = 1,
	Local_Date       = 2,
	Local_Time       = 3,
}

// Compact 16-byte POD representation of all four TOML v1.0.0 date/time forms.
Date_Time :: struct {
	nanosecond:        u32,
	year:              i16,
	tz_offset_minutes: i16,
	month:             u8,
	day:               u8,
	hour:              u8,
	minute:            u8,
	second:            u8,
	has_offset:        bool,
	kind:              Date_Time_Kind,
}

#assert(size_of(Date_Time) == 16 && align_of(Date_Time) == 4)

// Compact 16-byte tagged-value payload union; active field is determined by Value.kind.
Value_Payload :: struct #raw_union {
	str_val:   string,
	int_val:   i64,
	float_val: f64,
	bool_val:  bool,
	dt_val:    Date_Time,
	array:     []Value,
	table:     ^Table,
}

#assert(size_of(Value_Payload) == 16 && align_of(Value_Payload) == 8)

// Compact 32-byte TOML v1.0.0 value with exact host-coordinate byte span.
Value :: struct {
	using payload:      Value_Payload,
	span:               sp.Span,
	kind:               Value_Kind,
	is_array_of_tables: bool,
}

#assert(size_of(Value) == 32 && align_of(Value) == 8)

// How a Table was introduced in the TOML document (governs redefinition & mutability rules).
Table_Kind :: enum u8 {
	Root            = 0,
	Standard        = 1,
	Inline          = 2,
	Array_Element   = 3,
	Implicit_Dotted = 4,
	Implicit_Super  = 5,
}

// Ordered key-value entry inside a Table with exact key and full-entry byte spans.
Entry :: struct {
	key:      string,
	key_span: sp.Span,
	value:    Value,
	span:     sp.Span,
}

// Ordered TOML table with optional arena-allocated seeded open-addressing index for O(1) lookup on large tables.
Table :: struct {
	span:         sp.Span,
	header_span:  sp.Span,
	entries:      []Entry,
	_index:       []u32,
	_hash_seed:   u64,
	_entries_cap: u32,
	kind:         Table_Kind,
	closed:       bool,
}

// Source comment (`# ...`) with full span and content span (excluding `#`).
Comment :: struct {
	span:         sp.Span,
	content_span: sp.Span,
}

// Arena-allocated TOML v1.0.0 document root.
Document :: struct {
	root:       ^Table,
	comments:   []Comment,
	span:       sp.Span,
	source_id:  sp.Source_Id,
	has_errors: bool,
	oom_hit:    bool,
}

// Complete output of parsing a TOML v1.0.0 document.
Parse_Result :: struct {
	doc:        ^Document,
	has_errors: bool,
	oom_hit:    bool,
}

// Return true iff code lies within the TOML diagnostic code bucket (M7001..=M7299).
@(require_results)
is_toml_diag_code :: #force_inline proc "contextless" (code: diag.Diag_Code) -> bool {
	return code >= TOML_DIAG_CODE_MIN && code <= TOML_DIAG_CODE_MAX
}
