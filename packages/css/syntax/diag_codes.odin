#+vet explicit-allocators
package css_syntax

import "mimir:diag"

// CSS diagnostic codes partitioned in mimir:diag bucket C8001..=C8999.
CSS_DIAG_CODE_MIN :: diag.Diag_Code(8001)
CSS_DIAG_CODE_MAX :: diag.Diag_Code(8999)

// Lexer diagnostics (C8001..=C8199).
DIAG_C_UNTERMINATED_STRING   :: diag.Diag_Code(8001)
DIAG_C_UNTERMINATED_COMMENT  :: diag.Diag_Code(8002)
DIAG_C_BAD_URL               :: diag.Diag_Code(8003)
DIAG_C_INVALID_ESCAPE        :: diag.Diag_Code(8004)
DIAG_C_INVALID_UNICODE_RANGE :: diag.Diag_Code(8005)
DIAG_C_INVALID_NUMBER        :: diag.Diag_Code(8006)
DIAG_C_UNEXPECTED_CHAR       :: diag.Diag_Code(8007)

// Parser diagnostics (C8200..=C8599).
DIAG_C_UNEXPECTED_TOKEN      :: diag.Diag_Code(8200)
DIAG_C_EXPECTED_TOKEN        :: diag.Diag_Code(8201)
DIAG_C_UNCLOSED_BLOCK        :: diag.Diag_Code(8202)
DIAG_C_INVALID_SELECTOR      :: diag.Diag_Code(8203)
DIAG_C_INVALID_AT_RULE       :: diag.Diag_Code(8204)
DIAG_C_INVALID_DECLARATION   :: diag.Diag_Code(8205)
DIAG_C_DIALECT_DISABLED      :: diag.Diag_Code(8206)
DIAG_C_DEPTH_LIMIT           :: diag.Diag_Code(8207)
DIAG_C_RECOVERY_LIMIT        :: diag.Diag_Code(8208)
DIAG_C_INVALID_IF_FUNCTION   :: diag.Diag_Code(8209)
DIAG_C_INVALID_FUNCTION_RULE :: diag.Diag_Code(8210)

// Value & micro-grammar diagnostics (C8600..=C8799).
DIAG_C_INVALID_COLOR              :: diag.Diag_Code(8600)
DIAG_C_INVALID_CALC               :: diag.Diag_Code(8601)
DIAG_C_INVALID_MEDIA_QUERY        :: diag.Diag_Code(8602)
DIAG_C_INVALID_CONTAINER_QUERY    :: diag.Diag_Code(8603)
DIAG_C_INVALID_SUPPORTS_CONDITION :: diag.Diag_Code(8604)
DIAG_C_INVALID_PROPERTY_SYNTAX    :: diag.Diag_Code(8605)
DIAG_C_INVALID_AN_PLUS_B          :: diag.Diag_Code(8606)
DIAG_C_INVALID_DIMENSION          :: diag.Diag_Code(8607)

// Semantic diagnostics (C8800..=C8999).
DIAG_C_INVALID_AT_PROPERTY    :: diag.Diag_Code(8800)
DIAG_C_UNDEFINED_CUSTOM_PROP  :: diag.Diag_Code(8801)
DIAG_C_INVALID_NESTING        :: diag.Diag_Code(8802)
DIAG_C_DUPLICATE_LAYER        :: diag.Diag_Code(8803)
DIAG_C_UNKNOWN_KEYFRAMES      :: diag.Diag_Code(8804)
DIAG_C_DESCENDING_SPECIFICITY :: diag.Diag_Code(8805)
DIAG_C_DUPLICATE_SELECTOR     :: diag.Diag_Code(8806)

// Return true iff code lies within the CSS diagnostic code bucket (C8001..=C8999).
@(require_results)
is_css_diag_code :: #force_inline proc "contextless" (code: diag.Diag_Code) -> bool {
	return code >= CSS_DIAG_CODE_MIN && code <= CSS_DIAG_CODE_MAX
}
