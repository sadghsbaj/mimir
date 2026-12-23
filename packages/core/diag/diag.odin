#+vet explicit-allocators
package diag

import "core:io"
import "core:mem"
import "core:strings"
import "mimir:source"
import sp "mimir:span"

// Domain-partitioned diagnostic code (prefix derived from u16(code) / 1000).
Diag_Code :: distinct u16

#assert(size_of(Diag_Code) == 2 && align_of(Diag_Code) == 2)

// Explicit absent diagnostic code sentinel.
DIAG_NONE :: Diag_Code(0)

// Lexer diagnostics (L0001..L0999).
DIAG_L_UNEXPECTED_CHAR        :: Diag_Code(1)
DIAG_L_UNTERMINATED_STRING    :: Diag_Code(104)
DIAG_L_UNTERMINATED_TEMPLATE  :: Diag_Code(105)
DIAG_L_UNTERMINATED_COMMENT   :: Diag_Code(106)
DIAG_L_UNTERMINATED_REGEX     :: Diag_Code(107)
DIAG_L_INVALID_ESCAPE         :: Diag_Code(110)
DIAG_L_INVALID_UNICODE_ESCAPE :: Diag_Code(111)
DIAG_L_INVALID_NUMERIC_SEP    :: Diag_Code(201)
DIAG_L_INVALID_NUMBER         :: Diag_Code(202)
DIAG_L_LEGACY_OCTAL           :: Diag_Code(203)

// Parser JS core diagnostics (P1001..P1999; P1801.. fatal guards).
DIAG_P_UNEXPECTED_TOKEN        :: Diag_Code(1001)
DIAG_P_EXPECTED_TOKEN          :: Diag_Code(1002)
DIAG_P_UNCLOSED_DELIM          :: Diag_Code(1003)
DIAG_P_INVALID_ASSIGN_TARGET   :: Diag_Code(1004)
DIAG_P_INVALID_DESTRUCTURING   :: Diag_Code(1005)
DIAG_P_AUTO_SEMICOLON          :: Diag_Code(1006)
DIAG_P_ILLEGAL_NEWLINE         :: Diag_Code(1007)
DIAG_P_ESCAPED_KEYWORD         :: Diag_Code(1008)
DIAG_P_COVER_INITIALIZED_NAME  :: Diag_Code(1009)
DIAG_P_REST_TRAILING_COMMA     :: Diag_Code(1010)
DIAG_P_SPREAD_LAST_ELEMENT     :: Diag_Code(1011)
DIAG_P_INVALID_REST_TARGET     :: Diag_Code(1012)
DIAG_P_UNARY_EXPONENTIATION    :: Diag_Code(1013)
DIAG_P_MIXED_COALESCE          :: Diag_Code(1014)
DIAG_P_INVALID_OPTIONAL_CHAIN  :: Diag_Code(1015)
DIAG_P_INVALID_SUPER           :: Diag_Code(1016)
DIAG_P_INVALID_NEW_TARGET      :: Diag_Code(1017)
DIAG_P_INVALID_IMPORT_META     :: Diag_Code(1018)
DIAG_P_INVALID_DYNAMIC_IMPORT  :: Diag_Code(1019)
DIAG_P_INVALID_AWAIT           :: Diag_Code(1020)
DIAG_P_INVALID_YIELD           :: Diag_Code(1021)
DIAG_P_INVALID_PRIVATE_IDENT   :: Diag_Code(1022)
DIAG_P_INVALID_TEMPLATE_ESCAPE :: Diag_Code(1023)
DIAG_P_INVALID_FOR_HEAD        :: Diag_Code(1024)
DIAG_P_INVALID_DECL_CONTEXT    :: Diag_Code(1025)
DIAG_P_MISSING_INITIALIZER     :: Diag_Code(1026)
DIAG_P_INVALID_USING_DECL      :: Diag_Code(1027)
DIAG_P_INVALID_CLASS_ELEMENT   :: Diag_Code(1028)
DIAG_P_INVALID_DECORATOR       :: Diag_Code(1029)
DIAG_P_INVALID_GETTER_SETTER   :: Diag_Code(1030)
DIAG_P_DUPLICATE_DEFAULT_CLAUSE :: Diag_Code(1031)
DIAG_P_INVALID_TRY_STMT        :: Diag_Code(1032)
DIAG_P_INVALID_IMPORT_EXPORT   :: Diag_Code(1033)
DIAG_P_UNEXPECTED_RETURN       :: Diag_Code(1034)
DIAG_P_DUPLICATE_EXPORT        :: Diag_Code(1035)
DIAG_P_UNEXPECTED_IDENTIFIER   :: Diag_Code(1036)
DIAG_P_EMPTY_PARENTHESIZED_EXPR :: Diag_Code(1037)
DIAG_P_STRICT_MODE_RESERVED    :: Diag_Code(1101)
// Parser JSX diagnostics (P1201..P1299).
DIAG_P_JSX_ADJACENT_ELEMENTS     :: Diag_Code(1201)
DIAG_P_JSX_MISMATCHED_TAG        :: Diag_Code(1202)
DIAG_P_JSX_EMPTY_ATTR_EXPR       :: Diag_Code(1203)
DIAG_P_JSX_COMMA_EXPR            :: Diag_Code(1204)
DIAG_P_JSX_ESCAPED_IDENT         :: Diag_Code(1205)
DIAG_P_JSX_HYPHEN_IN_MEMBER_EXPR :: Diag_Code(1206)
DIAG_P_JSX_UNEXPECTED_TEXT_CHAR  :: Diag_Code(1207)
DIAG_P_JSX_IN_NON_JSX            :: Diag_Code(1208)
DIAG_P_MERGE_CONFLICT          :: Diag_Code(1801)
DIAG_P_DEPTH_LIMIT             :: Diag_Code(1802)
DIAG_P_RECOVERY_LIMIT          :: Diag_Code(1803)

// Semantic JS diagnostics (S2001..S2999).
DIAG_S_REDECLARATION          :: Diag_Code(2001)
DIAG_S_DUPLICATE_EXPORT       :: Diag_Code(2002)
DIAG_S_INVALID_BREAK_CONTINUE :: Diag_Code(2003)
DIAG_S_ILLEGAL_RETURN         :: Diag_Code(2004)
DIAG_S_UNDECLARED_PRIVATE_ID  :: Diag_Code(2005)
DIAG_S_CONST_REASSIGNMENT     :: Diag_Code(2006)
DIAG_S_UNDEFINED_EXPORT       :: Diag_Code(2007)
DIAG_S_RESERVED_KEYWORD       :: Diag_Code(2008)
DIAG_S_STRICT_MODE_ASSIGN     :: Diag_Code(2009)
DIAG_S_INVALID_LET_DECL       :: Diag_Code(2010)
DIAG_S_UNEXPECTED_ARGUMENTS   :: Diag_Code(2011)
DIAG_S_PRIVATE_NOT_IN_CLASS   :: Diag_Code(2012)
DIAG_S_STRICT_LITERAL         :: Diag_Code(2013)
DIAG_S_ILLEGAL_USE_STRICT     :: Diag_Code(2014)
DIAG_S_INVALID_USING_DECL     :: Diag_Code(2015)
DIAG_S_INVALID_FUNC_DECL      :: Diag_Code(2016)
DIAG_S_WITH_IN_STRICT         :: Diag_Code(2017)
DIAG_S_INVALID_LABEL          :: Diag_Code(2018)
DIAG_S_INVALID_FOR_INIT       :: Diag_Code(2019)
DIAG_S_INVALID_CLASS          :: Diag_Code(2020)
DIAG_S_INVALID_SUPER          :: Diag_Code(2021)
DIAG_S_INVALID_DELETE         :: Diag_Code(2022)
DIAG_S_AWAIT_YIELD_CONTEXT    :: Diag_Code(2023)
DIAG_S_JSX_DUPLICATE_ATTR     :: Diag_Code(2024)

// TypeScript diagnostics (T3001..T3999).
DIAG_T_UNEXPECTED_TS_SYNTAX         :: Diag_Code(3001)
DIAG_T_INVALID_MODIFIER             :: Diag_Code(3002)
DIAG_T_DUPLICATE_MODIFIER           :: Diag_Code(3003)
DIAG_T_INVALID_TYPE_ANNOTATION      :: Diag_Code(3004)
DIAG_T_INVALID_TYPE_PARAM           :: Diag_Code(3005)
DIAG_T_INVALID_MODIFIER_ORDER       :: Diag_Code(3006)
DIAG_T_INVALID_AMBIENT_CONTEXT      :: Diag_Code(3007)
DIAG_T_INVALID_INTERFACE            :: Diag_Code(3008)
DIAG_T_INVALID_ENUM                 :: Diag_Code(3009)
DIAG_T_INVALID_NAMESPACE            :: Diag_Code(3010)
DIAG_T_INVALID_IMPORT_EXPORT        :: Diag_Code(3011)
DIAG_T_INVALID_PARAM_PROPERTY       :: Diag_Code(3012)
DIAG_T_INVALID_THIS_PARAM           :: Diag_Code(3013)
DIAG_T_INVALID_OPTIONAL_OR_DEFINITE :: Diag_Code(3014)
DIAG_T_INVALID_DECORATOR_TARGET     :: Diag_Code(3015)
DIAG_T_INVALID_TUPLE_ELEMENT        :: Diag_Code(3016)
DIAG_T_INVALID_MAPPED_TYPE          :: Diag_Code(3017)
DIAG_T_INVALID_TYPE_PREDICATE       :: Diag_Code(3018)
DIAG_T_NON_ERASABLE_SYNTAX          :: Diag_Code(3019)

// TypeScript typechecker diagnostics (T3101..T3199).
DIAG_T_TSCONFIG_ERROR               :: Diag_Code(3101)
DIAG_T_CANNOT_FIND_MODULE           :: Diag_Code(3102)
DIAG_T_CANNOT_FIND_LIB              :: Diag_Code(3103)
DIAG_T_CANNOT_FIND_TYPE_DEF         :: Diag_Code(3104)
DIAG_T_CIRCULAR_BASE                :: Diag_Code(3105)
DIAG_T_CANNOT_FIND_NAME             :: Diag_Code(3116)
DIAG_T_MODULE_NO_EXPORT             :: Diag_Code(3117)
DIAG_T_DUPLICATE_IDENTIFIER         :: Diag_Code(3118)
DIAG_T_TYPE_ONLY_VALUE              :: Diag_Code(3119)
DIAG_T_VALUE_ONLY_TYPE              :: Diag_Code(3120)
DIAG_T_AMBIGUOUS_EXPORT_STAR        :: Diag_Code(3121)
DIAG_T_CANNOT_FIND_NAMESPACE        :: Diag_Code(3122)
DIAG_T_TYPE_NOT_ASSIGNABLE          :: Diag_Code(3131)
DIAG_T_ARG_NOT_ASSIGNABLE           :: Diag_Code(3132)
DIAG_T_ARG_COUNT_MISMATCH           :: Diag_Code(3133)
DIAG_T_NOT_CALLABLE                 :: Diag_Code(3134)
DIAG_T_NOT_CONSTRUCTABLE            :: Diag_Code(3135)
DIAG_T_NO_OVERLOAD_MATCHES          :: Diag_Code(3136)
DIAG_T_PROPERTY_NOT_EXIST           :: Diag_Code(3137)
DIAG_T_EXCESS_PROPERTY              :: Diag_Code(3138)
DIAG_T_READONLY_ASSIGN              :: Diag_Code(3139)
DIAG_T_POSSIBLY_NULLISH             :: Diag_Code(3140)
DIAG_T_INVALID_OPERATOR             :: Diag_Code(3141)
DIAG_T_INVALID_INDEX                :: Diag_Code(3142)
DIAG_T_TYPE_ARG_COUNT               :: Diag_Code(3143)
DIAG_T_TYPE_ARG_CONSTRAINT          :: Diag_Code(3144)
DIAG_T_IMPLICIT_ANY                 :: Diag_Code(3145)
DIAG_T_RETURN_MISSING               :: Diag_Code(3146)
DIAG_T_DEFINITE_ASSIGNMENT          :: Diag_Code(3147)
DIAG_T_ACCESSIBILITY                :: Diag_Code(3148)
DIAG_T_CLASS_IMPLEMENTS             :: Diag_Code(3149)
DIAG_T_ABSTRACT_CLASS_NEW           :: Diag_Code(3150)
DIAG_T_OVERRIDE_ERROR               :: Diag_Code(3151)
DIAG_T_INVALID_ASSERTION            :: Diag_Code(3152)
DIAG_T_THIS_CONTEXT                 :: Diag_Code(3153)
DIAG_T_SPREAD_TYPE                  :: Diag_Code(3154)
DIAG_T_UNREACHABLE_CODE             :: Diag_Code(3155)
DIAG_T_TYPE_COMPLEXITY_LIMIT        :: Diag_Code(3156)
DIAG_T_CIRCULAR_TYPE                :: Diag_Code(3157)
DIAG_T_WEAK_TYPE                    :: Diag_Code(3158)
DIAG_T_NOT_ITERABLE                 :: Diag_Code(3159)
DIAG_T_TYPE_PREDICATE_ASSIGN        :: Diag_Code(3160)
// JSX/TSX typechecker diagnostics (T3161..T3175).
DIAG_T_JSX_REQUIRES_FLAG            :: Diag_Code(3161)
DIAG_T_JSX_MISSING_ELEMENT_TYPE     :: Diag_Code(3162)
DIAG_T_JSX_UNKNOWN_INTRINSIC        :: Diag_Code(3163)
DIAG_T_JSX_INVALID_COMPONENT        :: Diag_Code(3164)
DIAG_T_JSX_RETURN_TYPE_NOT_ASSIGNABLE :: Diag_Code(3165)
DIAG_T_JSX_DUPLICATE_ATTR           :: Diag_Code(3166)
DIAG_T_JSX_SPREAD_CHILD_NOT_ARRAY   :: Diag_Code(3167)
DIAG_T_JSX_CHILDREN_SPECIFIED_TWICE :: Diag_Code(3168)
DIAG_T_JSX_NO_TYPE_ARGS_ON_INTRINSIC :: Diag_Code(3169)
DIAG_T_JSX_FRAGMENT_NO_FACTORY      :: Diag_Code(3170)
// Extended TypeScript strict/conformance diagnostics (T3171..T3185).
DIAG_T_IMPLICIT_THIS                :: Diag_Code(3171)
DIAG_T_DELETE_NON_OPTIONAL          :: Diag_Code(3172)
DIAG_T_FALLTHROUGH_CASE             :: Diag_Code(3173)
DIAG_T_ASYNC_RETURN_NOT_PROMISE     :: Diag_Code(3174)
DIAG_T_OVERLOAD_INCOMPATIBLE        :: Diag_Code(3175)
DIAG_T_SUPER_CALL_REQUIRED          :: Diag_Code(3176)
DIAG_T_VERBATIM_TYPE_IMPORT         :: Diag_Code(3177)
DIAG_T_UNUSED_BINDING               :: Diag_Code(3178)

DIAG_T_STATIC_INSTANCE_PRIVATE      :: Diag_Code(3601)
DIAG_T_ABSTRACT_IN_CONCRETE         :: Diag_Code(3602)
DIAG_T_JSDOC_TYPE_SYNTAX            :: Diag_Code(3603)
DIAG_T_TYPE_PREDICATE_POSITION      :: Diag_Code(3604)
DIAG_T_INFER_OUTSIDE_EXTENDS        :: Diag_Code(3605)
DIAG_T_INVALID_NAMESPACE_CONTEXT    :: Diag_Code(3606)
DIAG_T_ENUM_MEMBER_INITIALIZER      :: Diag_Code(3607)
DIAG_T_MISSING_IMPLEMENTATION       :: Diag_Code(3608)
DIAG_T_PARAM_PROP_NO_IMPL           :: Diag_Code(3609)
DIAG_T_FOR_LEFT_TYPE_ANNOTATION     :: Diag_Code(3610)
DIAG_T_EXPORT_ASSIGNMENT_CONFLICT   :: Diag_Code(3611)

// RegExp diagnostics (R4001..R4999).
DIAG_R_INVALID_FLAGS        :: Diag_Code(4001)
DIAG_R_INVALID_PATTERN      :: Diag_Code(4002)
DIAG_R_UNCLOSED_GROUP       :: Diag_Code(4003)
DIAG_R_DUPLICATE_GROUP_NAME :: Diag_Code(4004)
DIAG_R_TOO_MANY_GROUPS      :: Diag_Code(4005)
DIAG_R_INVALID_QUANTIFIER   :: Diag_Code(4006)
DIAG_R_INVALID_ESCAPE       :: Diag_Code(4007)
DIAG_R_INVALID_REFERENCE    :: Diag_Code(4008)
DIAG_R_INVALID_PROPERTY     :: Diag_Code(4009)
DIAG_R_INVALID_CHAR_CLASS   :: Diag_Code(4010)
DIAG_R_INVALID_CLASS_SET    :: Diag_Code(4011)
DIAG_R_INVALID_MODIFIER     :: Diag_Code(4012)
DIAG_R_INVALID_SURROGATE    :: Diag_Code(4013)
DIAG_R_DEPTH_LIMIT          :: Diag_Code(4014)
DIAG_R_INVALID_INPUT        :: Diag_Code(4015)

// Downstream / custom rule diagnostics (X9000..X65535).
DIAG_CUSTOM       :: Diag_Code(9000)
DIAG_X_ENGINE_OOM :: Diag_Code(9001)

// Diagnostic severity level ordered from most severe (0) to least severe (3).
Severity :: enum u8 {
	Error   = 0,
	Warning = 1,
	Hint    = 2,
	Info    = 3,
}

// Compact bit flags describing fatality, fix storage/safety, and host adjustments.
Diag_Flag :: enum u8 {
	Fatal              = 0,
	Fix_Inline         = 1,
	Fix_Multi          = 2,
	Fix_Safe           = 3,
	Fix_Suggestion     = 4,
	Fix_Dangerous      = 5,
	Deferred_Script    = 6,
	Host_Span_Adjusted = 7,
}

Diag_Flags :: bit_set[Diag_Flag; u8]

#assert(size_of(Diag_Flags) == 1 && align_of(Diag_Flags) == 1)

// Autofix applicability safety level.
Fix_Safety :: enum u8 {
	Safe       = 0,
	Suggestion = 1,
	Dangerous  = 2,
}

// Semantic role of a secondary diagnostic label.
Label_Kind :: enum u8 {
	Related      = 0,
	Prev_Decl    = 1,
	Opened_At    = 2,
	Primary_Note = 3,
	Conflict     = 4,
}

// Secondary location annotation attached to a Diagnostic.
Diag_Label :: struct {
	text:      string,
	span:      sp.Span,
	source_id: sp.Source_Id,
	kind:      Label_Kind,
	_pad:      [3]u8,
}

#assert(size_of(Diag_Label) == 32 && align_of(Diag_Label) == 8)

// Unified text edit aliased directly from mimir:source.
Fix_Edit :: source.Text_Edit

#assert(size_of(Fix_Edit) == 24 && align_of(Fix_Edit) == 8)

// Hybrid fix payload: 0-alloc single inline edit or slice of sorted non-overlapping edits.
Fix_Payload :: struct #raw_union {
	single: Fix_Edit,
	multi:  []Fix_Edit,
}

#assert(size_of(Fix_Payload) == 24 && align_of(Fix_Payload) == 8)

// Flat 120-byte, zero-padding AI-agent-first diagnostic record.
Diagnostic :: struct {
	span:      sp.Span,
	source_id: sp.Source_Id,
	code:      Diag_Code,
	severity:  Severity,
	flags:     Diag_Flags,
	tag:       string,
	expected:  string,
	found:     string,
	hint:      string,
	labels:    []Diag_Label,
	fix:       Fix_Payload,
}

#assert(size_of(Diagnostic) == 120 && align_of(Diagnostic) == 8)

@(private = "file")
FIX_ALL_FLAGS :: Diag_Flags{
	.Fix_Inline,
	.Fix_Multi,
	.Fix_Safe,
	.Fix_Suggestion,
	.Fix_Dangerous,
}

@(private = "file")
@(rodata)
CODE_PREFIXES := [9]u8{'L', 'P', 'S', 'T', 'R', 'H', 'F', 'M', 'C'}

// Return ASCII domain prefix byte for code (0 for DIAG_NONE).
@(require_results)
code_prefix :: #force_inline proc "contextless" (code: Diag_Code) -> u8 {
	if code == DIAG_NONE {
		return 0
	}
	d := u16(code) / 1000
	if d < 9 {
		return CODE_PREFIXES[d]
	}
	return 'X'
}

// Write canonical code representation to w ("%c%04d" for < 9000, "X%d" for >= 9000; empty for DIAG_NONE).
@(require_results)
code_write :: proc(w: io.Writer, code: Diag_Code) -> io.Error {
	if code == DIAG_NONE {
		return .None
	}
	prefix := code_prefix(code)
	raw := u16(code)
	if raw < 9000 {
		buf: [5]u8 = {
			prefix,
			u8('0' + (raw / 1000) % 10),
			u8('0' + (raw / 100) % 10),
			u8('0' + (raw / 10) % 10),
			u8('0' + raw % 10),
		}
		_, err := io.write(w, buf[:])
		return err
	}

	buf: [6]u8 = ---
	pos := 6
	v := raw
	for v > 0 {
		pos -= 1
		buf[pos] = u8('0' + v % 10)
		v /= 10
	}
	pos -= 1
	buf[pos] = prefix
	_, err := io.write(w, buf[pos:])
	return err
}

// Return canonical single-letter severity code ('E', 'W', 'H', 'I').
@(require_results)
severity_char :: #force_inline proc "contextless" (s: Severity) -> u8 {
	switch s {
	case .Error:
		return 'E'
	case .Warning:
		return 'W'
	case .Hint:
		return 'H'
	case .Info:
		return 'I'
	}
	return 'E'
}

// Return canonical short slug for a Label_Kind when Diag_Label.text is empty.
@(require_results)
label_kind_name :: #force_inline proc "contextless" (kind: Label_Kind) -> string {
	switch kind {
	case .Related:
		return "related"
	case .Prev_Decl:
		return "prev_decl"
	case .Opened_At:
		return "opened_at"
	case .Primary_Note:
		return "note"
	case .Conflict:
		return "conflict"
	}
	return "related"
}

// Attach a single zero-allocation inline fix to d, enforcing mutual exclusion with .Fix_Multi.
diag_set_fix :: proc "contextless" (d: ^Diagnostic, edit: Fix_Edit, safety: Fix_Safety = .Safe) {
	if d == nil {
		return
	}
	d.flags -= FIX_ALL_FLAGS
	d.flags += {.Fix_Inline, fix_safety_flag(safety)}
	d.fix = {}
	d.fix.single = edit
}

// Attach a slice of fixes to d: 0 clears fix, 1 auto-promotes to .Fix_Inline (0 alloc), >=2 sets .Fix_Multi.
diag_set_fixes :: proc "contextless" (d: ^Diagnostic, edits: []Fix_Edit, safety: Fix_Safety = .Safe) {
	if d == nil {
		return
	}
	if len(edits) == 0 {
		diag_clear_fix(d)
		return
	}
	if len(edits) == 1 {
		diag_set_fix(d, edits[0], safety)
		return
	}
	d.flags -= FIX_ALL_FLAGS
	d.flags += {.Fix_Multi, fix_safety_flag(safety)}
	d.fix = {}
	d.fix.multi = edits
}

// Remove any attached fix and clear all fix-related flags on d.
diag_clear_fix :: proc "contextless" (d: ^Diagnostic) {
	if d == nil {
		return
	}
	d.flags -= FIX_ALL_FLAGS
	d.fix = {}
}

// Return the number of fix edits attached to d (0, 1, or len(multi)).
@(require_results)
diag_fix_count :: #force_inline proc "contextless" (d: ^Diagnostic) -> int {
	if d == nil {
		return 0
	}
	if .Fix_Inline in d.flags {
		return 1
	}
	if .Fix_Multi in d.flags {
		return len(d.fix.multi)
	}
	return 0
}

// Return a view of fix edits attached to d (points into d.fix.single for .Fix_Inline).
@(require_results)
diag_fix_edits :: #force_inline proc "contextless" (d: ^Diagnostic) -> []Fix_Edit {
	if d == nil {
		return nil
	}
	if .Fix_Inline in d.flags {
		return ([^]Fix_Edit)(&d.fix.single)[:1]
	}
	if .Fix_Multi in d.flags {
		return d.fix.multi
	}
	return nil
}

// Return the safety level of d's attached fix, or (.Safe, false) if d has no fix.
@(require_results)
diag_fix_safety :: #force_inline proc "contextless" (d: ^Diagnostic) -> (Fix_Safety, bool) {
	if d == nil || (d.flags & {.Fix_Inline, .Fix_Multi}) == {} {
		return .Safe, false
	}
	if .Fix_Dangerous in d.flags {
		return .Dangerous, true
	}
	if .Fix_Suggestion in d.flags {
		return .Suggestion, true
	}
	return .Safe, true
}

// Deep-clone d (strings, labels, and fix edits/replacements) onto allocator so it outlives per-file arenas.
@(require_results)
diag_clone :: proc(d: ^Diagnostic, allocator: mem.Allocator) -> (Diagnostic, mem.Allocator_Error) {
	if d == nil {
		return {}, .None
	}

	out := Diagnostic{
		span      = d.span,
		source_id = d.source_id,
		code      = d.code,
		severity  = d.severity,
		flags     = d.flags - {.Fix_Inline, .Fix_Multi},
	}

	err: mem.Allocator_Error
	out.tag, err = clone_nonempty_string(d.tag, allocator)
	if err != .None {
		diag_destroy_cloned(&out, allocator)
		return {}, err
	}

	out.expected, err = clone_nonempty_string(d.expected, allocator)
	if err != .None {
		diag_destroy_cloned(&out, allocator)
		return {}, err
	}

	out.found, err = clone_nonempty_string(d.found, allocator)
	if err != .None {
		diag_destroy_cloned(&out, allocator)
		return {}, err
	}

	out.hint, err = clone_nonempty_string(d.hint, allocator)
	if err != .None {
		diag_destroy_cloned(&out, allocator)
		return {}, err
	}

	if len(d.labels) > 0 {
		cloned_labels, lbl_err := make([]Diag_Label, len(d.labels), allocator)
		if lbl_err != .None {
			diag_destroy_cloned(&out, allocator)
			return {}, lbl_err
		}
		out.labels = cloned_labels
		for lbl, i in d.labels {
			out.labels[i].span = lbl.span
			out.labels[i].source_id = lbl.source_id
			out.labels[i].kind = lbl.kind
			out.labels[i].text, err = clone_nonempty_string(lbl.text, allocator)
			if err != .None {
				diag_destroy_cloned(&out, allocator)
				return {}, err
			}
		}
	}

	if .Fix_Inline in d.flags {
		repl: string
		repl, err = clone_nonempty_string(d.fix.single.replacement, allocator)
		if err != .None {
			diag_destroy_cloned(&out, allocator)
			return {}, err
		}
		out.fix.single = Fix_Edit{
			replacement = repl,
			span        = d.fix.single.span,
		}
		out.flags += {.Fix_Inline}
	} else if .Fix_Multi in d.flags {
		n := len(d.fix.multi)
		if n == 0 {
			out.flags -= FIX_ALL_FLAGS
		} else if n == 1 {
			repl: string
			repl, err = clone_nonempty_string(d.fix.multi[0].replacement, allocator)
			if err != .None {
				diag_destroy_cloned(&out, allocator)
				return {}, err
			}
			out.fix.single = Fix_Edit{
				replacement = repl,
				span        = d.fix.multi[0].span,
			}
			out.flags += {.Fix_Inline}
		} else {
			cloned_edits, fix_err := make([]Fix_Edit, n, allocator)
			if fix_err != .None {
				diag_destroy_cloned(&out, allocator)
				return {}, fix_err
			}
			out.fix.multi = cloned_edits
			out.flags += {.Fix_Multi}
			for ed, i in d.fix.multi {
				out.fix.multi[i].span = ed.span
				out.fix.multi[i].replacement, err = clone_nonempty_string(ed.replacement, allocator)
				if err != .None {
					diag_destroy_cloned(&out, allocator)
					return {}, err
				}
			}
		}
	}

	return out, .None
}

// Release all heap memory owned by a Diagnostic created via diag_clone and zero d.
diag_destroy_cloned :: proc(d: ^Diagnostic, allocator: mem.Allocator) {
	if d == nil {
		return
	}
	if allocator.procedure != nil {
		delete_nonempty_string(d.tag, allocator)
		delete_nonempty_string(d.expected, allocator)
		delete_nonempty_string(d.found, allocator)
		delete_nonempty_string(d.hint, allocator)

		if d.labels != nil {
			for lbl in d.labels {
				delete_nonempty_string(lbl.text, allocator)
			}
			delete(d.labels, allocator)
		}

		if .Fix_Inline in d.flags {
			delete_nonempty_string(d.fix.single.replacement, allocator)
		} else if .Fix_Multi in d.flags && d.fix.multi != nil {
			for ed in d.fix.multi {
				delete_nonempty_string(ed.replacement, allocator)
			}
			delete(d.fix.multi, allocator)
		}
	}
	d^ = {}
}

// --- Internal helpers ---

@(private = "file")
fix_safety_flag :: #force_inline proc "contextless" (safety: Fix_Safety) -> Diag_Flag {
	switch safety {
	case .Safe:
		return .Fix_Safe
	case .Suggestion:
		return .Fix_Suggestion
	case .Dangerous:
		return .Fix_Dangerous
	}
	return .Fix_Safe
}

@(private = "file")
clone_nonempty_string :: proc(s: string, allocator: mem.Allocator) -> (string, mem.Allocator_Error) {
	if len(s) == 0 {
		return "", .None
	}
	return strings.clone(s, allocator)
}

@(private = "file")
delete_nonempty_string :: proc(s: string, allocator: mem.Allocator) {
	if len(s) > 0 {
		delete(s, allocator)
	}
}
