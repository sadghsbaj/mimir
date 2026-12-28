#+vet explicit-allocators
package lint_core

import "mimir:diag"
import sp "mimir:span"

// Inclusive numeric bounds for lint diagnostic codes (X10001..=X18999).
LINT_CODE_MIN   :: u16(10001)
LINT_CODE_MAX   :: u16(18999)
PLUGIN_CODE_MIN :: u16(18001)
PLUGIN_CODE_MAX :: u16(18999)

// JS/TS Correctness (10001..=10018).
DIAG_X_LINT_NO_UNDEF                         :: diag.Diag_Code(10001)
DIAG_X_LINT_NO_UNREACHABLE                   :: diag.Diag_Code(10002)
DIAG_X_LINT_NO_CONSTANT_CONDITION            :: diag.Diag_Code(10003)
DIAG_X_LINT_NO_COMPARE_NEG_ZERO              :: diag.Diag_Code(10004)
DIAG_X_LINT_USE_ISNAN                        :: diag.Diag_Code(10005)
DIAG_X_LINT_VALID_TYPEOF                     :: diag.Diag_Code(10006)
DIAG_X_LINT_NO_SELF_ASSIGN                   :: diag.Diag_Code(10007)
DIAG_X_LINT_NO_SELF_COMPARE                  :: diag.Diag_Code(10008)
DIAG_X_LINT_NO_DUPE_KEYS                     :: diag.Diag_Code(10009)
DIAG_X_LINT_NO_DUPE_CASE                     :: diag.Diag_Code(10010)
DIAG_X_LINT_NO_FALLTHROUGH                   :: diag.Diag_Code(10011)
DIAG_X_LINT_NO_UNSAFE_FINALLY                :: diag.Diag_Code(10012)
DIAG_X_LINT_NO_UNSAFE_NEGATION               :: diag.Diag_Code(10013)
DIAG_X_LINT_NO_ASYNC_PROMISE_EXECUTOR        :: diag.Diag_Code(10014)
DIAG_X_LINT_NO_COND_ASSIGN                   :: diag.Diag_Code(10015)
DIAG_X_LINT_NO_EMPTY_CHARACTER_CLASS         :: diag.Diag_Code(10016)
DIAG_X_LINT_NO_INVALID_REMOVE_EVENT_LISTENER :: diag.Diag_Code(10017)
DIAG_X_LINT_THROW_NEW_ERROR                  :: diag.Diag_Code(10018)

// Security (11001..=11008).
DIAG_X_LINT_SECURITY_NO_EVAL             :: diag.Diag_Code(11001)
DIAG_X_LINT_SECURITY_NO_REDOS            :: diag.Diag_Code(11002)
DIAG_X_LINT_SECURITY_NO_HARDCODED_SECRET :: diag.Diag_Code(11003)
DIAG_X_LINT_SECURITY_NO_INNER_HTML       :: diag.Diag_Code(11004)
DIAG_X_LINT_SECURITY_NO_UNSAFE_HREF      :: diag.Diag_Code(11005)
DIAG_X_LINT_SECURITY_NO_PROTO_POLLUTION  :: diag.Diag_Code(11006)
DIAG_X_LINT_SECURITY_NO_SHELL_INJECTION  :: diag.Diag_Code(11007)
DIAG_X_LINT_SECURITY_NO_TARGET_BLANK     :: diag.Diag_Code(11008)

// JS/TS Suspicious (12001..=12015) and suppression meta (12998..=12999).
DIAG_X_LINT_NO_UNUSED_VARS                   :: diag.Diag_Code(12001)
DIAG_X_LINT_NO_DEBUGGER                      :: diag.Diag_Code(12002)
DIAG_X_LINT_EQEQEQ                           :: diag.Diag_Code(12003)
DIAG_X_LINT_NO_VAR                           :: diag.Diag_Code(12004)
DIAG_X_LINT_NO_EMPTY                         :: diag.Diag_Code(12005)
DIAG_X_LINT_NO_EXPLICIT_ANY                  :: diag.Diag_Code(12006)
DIAG_X_LINT_NO_UNUSED_LABELS                 :: diag.Diag_Code(12007)
DIAG_X_LINT_NO_SHADOW_RESTRICTED_NAMES       :: diag.Diag_Code(12008)
DIAG_X_LINT_NO_DUPLICATE_IMPORTS             :: diag.Diag_Code(12009)
DIAG_X_LINT_NO_NON_NULL_ASSERTION            :: diag.Diag_Code(12010)
DIAG_X_LINT_PREFER_CONST                     :: diag.Diag_Code(12011)
DIAG_X_LINT_NO_CONSOLE                       :: diag.Diag_Code(12012)
DIAG_X_LINT_EXPLICIT_FUNCTION_RETURN_TYPE    :: diag.Diag_Code(12013)
DIAG_X_LINT_PREFER_NODE_PROTOCOL             :: diag.Diag_Code(12014)
DIAG_X_LINT_NO_USELESS_PROMISE_RESOLVE_REJECT :: diag.Diag_Code(12015)
DIAG_X_LINT_UNKNOWN_SUPPRESSION              :: diag.Diag_Code(12998)
DIAG_X_LINT_UNUSED_SUPPRESSION               :: diag.Diag_Code(12999)

// Performance (13001..=13005).
DIAG_X_LINT_PERF_NO_AWAIT_IN_LOOP       :: diag.Diag_Code(13001)
DIAG_X_LINT_PERF_NO_ACCUMULATING_SPREAD :: diag.Diag_Code(13002)
DIAG_X_LINT_PERF_NO_REGEX_IN_LOOP       :: diag.Diag_Code(13003)
DIAG_X_LINT_PERF_NO_DELETE              :: diag.Diag_Code(13004)
DIAG_X_LINT_PERF_NO_SYNC_FS_IN_ASYNC    :: diag.Diag_Code(13005)

// Complexity (13501..=13502).
DIAG_X_LINT_COMPLEXITY_MAX_COGNITIVE    :: diag.Diag_Code(13501)
DIAG_X_LINT_COMPLEXITY_MAX_NESTING      :: diag.Diag_Code(13502)

// Web (14001..=14608).
DIAG_X_LINT_HTML_REQUIRE_IMG_ALT                  :: diag.Diag_Code(14001)
DIAG_X_LINT_HTML_NO_DUPLICATE_ID                  :: diag.Diag_Code(14002)
DIAG_X_LINT_CSS_NO_DUPLICATE_DECLARATIONS         :: diag.Diag_Code(14201)
DIAG_X_LINT_CSS_NO_EMPTY_BLOCK                    :: diag.Diag_Code(14202)
DIAG_X_LINT_CSS_NO_UNKNOWN_PROPERTY               :: diag.Diag_Code(14203)
DIAG_X_LINT_SVELTE_REQUIRE_EACH_KEY               :: diag.Diag_Code(14401)
DIAG_X_LINT_SVELTE_NO_STATE_MUTATED_IN_DERIVED    :: diag.Diag_Code(14402)
DIAG_X_LINT_SVELTE_NO_DEBUG_TAG                   :: diag.Diag_Code(14403)
DIAG_X_LINT_SVELTE_NO_CLASS_DIRECTIVE             :: diag.Diag_Code(14404)
DIAG_X_LINT_SVELTE_NO_USE_ACTION                  :: diag.Diag_Code(14405)
DIAG_X_LINT_SVELTE_NO_LEGACY_CONTEXT              :: diag.Diag_Code(14406)
DIAG_X_LINT_SVELTE_NO_DOCUMENT_QUERY              :: diag.Diag_Code(14407)
DIAG_X_LINT_SVELTE_NO_CONST_TAG                   :: diag.Diag_Code(14408)
DIAG_X_LINT_SVELTE_NO_REACTIVE_TEMPLATE_CONST     :: diag.Diag_Code(14409)
DIAG_X_LINT_SVELTE_REQUIRE_RUNE_IN_TEMPLATE_LET   :: diag.Diag_Code(14410)
DIAG_X_LINT_SVELTE_NO_EVENT_DIRECTIVE             :: diag.Diag_Code(14411)
DIAG_X_LINT_SVELTE_NO_LET_DIRECTIVE               :: diag.Diag_Code(14412)
DIAG_X_LINT_SVELTE_NO_SCRIPT_CONTEXT_MODULE       :: diag.Diag_Code(14413)
DIAG_X_LINT_SVELTE_NO_LEGACY_SLOTS                :: diag.Diag_Code(14414)
DIAG_X_LINT_SVELTE_NO_SVELTE_COMPONENT            :: diag.Diag_Code(14415)
DIAG_X_LINT_SVELTE_NO_SVELTE_SELF                 :: diag.Diag_Code(14416)
DIAG_X_LINT_SVELTE_NO_LEGACY_OPTIONS              :: diag.Diag_Code(14417)
DIAG_X_LINT_ASTRO_NO_UNUSED_DEFINE_VARS           :: diag.Diag_Code(14601)
DIAG_X_LINT_ASTRO_NO_NON_SERIALIZABLE_CLIENT_PROP :: diag.Diag_Code(14602)
DIAG_X_LINT_ASTRO_NO_DEPRECATED_ASTRO_GLOB        :: diag.Diag_Code(14603)
DIAG_X_LINT_ASTRO_NO_DEPRECATED_VIEW_TRANSITIONS  :: diag.Diag_Code(14604)
DIAG_X_LINT_ASTRO_NO_DEPRECATED_ZOD_IMPORT        :: diag.Diag_Code(14605)
DIAG_X_LINT_ASTRO_NO_DEPRECATED_ENTRY_RENDER      :: diag.Diag_Code(14606)
DIAG_X_LINT_ASTRO_NO_SET_HTML_DIRECTIVE           :: diag.Diag_Code(14607)
DIAG_X_LINT_ASTRO_NO_CONFLICT_SET_DIRECTIVES      :: diag.Diag_Code(14608)

// React (14801..=14814).
DIAG_X_LINT_REACT_RULES_OF_HOOKS                  :: diag.Diag_Code(14801)
DIAG_X_LINT_REACT_JSX_KEY                         :: diag.Diag_Code(14802)
DIAG_X_LINT_REACT_JSX_NO_DUPLICATE_PROPS          :: diag.Diag_Code(14803)
DIAG_X_LINT_REACT_NO_NESTED_COMPONENT_DEFINITIONS :: diag.Diag_Code(14804)
DIAG_X_LINT_REACT_NO_DANGER_WITH_CHILDREN         :: diag.Diag_Code(14805)
DIAG_X_LINT_REACT_VOID_DOM_ELEMENTS_NO_CHILDREN   :: diag.Diag_Code(14806)
DIAG_X_LINT_REACT_NO_SET_STATE_IN_RENDER          :: diag.Diag_Code(14807)
DIAG_X_LINT_REACT_EXHAUSTIVE_DEPS                 :: diag.Diag_Code(14808)
DIAG_X_LINT_REACT_NO_SET_STATE_IN_EFFECT          :: diag.Diag_Code(14809)
DIAG_X_LINT_REACT_NO_REFS_DURING_RENDER           :: diag.Diag_Code(14810)
DIAG_X_LINT_REACT_NO_LEAKED_CONDITIONAL_RENDERING :: diag.Diag_Code(14811)
DIAG_X_LINT_REACT_NO_ARRAY_INDEX_KEY              :: diag.Diag_Code(14812)
DIAG_X_LINT_REACT_NO_UNSTABLE_DEFAULT_PROPS       :: diag.Diag_Code(14813)
DIAG_X_LINT_REACT_NO_CHILDREN_PROP                :: diag.Diag_Code(14814)

// Type-Aware (15001..=15008).
DIAG_X_LINT_TS_NO_FLOATING_PROMISES          :: diag.Diag_Code(15001)
DIAG_X_LINT_TS_NO_MISUSED_PROMISES           :: diag.Diag_Code(15002)
DIAG_X_LINT_TS_AWAIT_THENABLE                :: diag.Diag_Code(15003)
DIAG_X_LINT_TS_NO_UNNECESSARY_CONDITION      :: diag.Diag_Code(15004)
DIAG_X_LINT_TS_SWITCH_EXHAUSTIVENESS         :: diag.Diag_Code(15005)
DIAG_X_LINT_TS_NO_BASE_TO_STRING             :: diag.Diag_Code(15006)
DIAG_X_LINT_TS_RETURN_AWAIT                  :: diag.Diag_Code(15007)
DIAG_X_LINT_TS_NO_UNNECESSARY_TYPE_ASSERTION :: diag.Diag_Code(15008)

// Typos (16001).
DIAG_X_LINT_TYPOS_NO_MISSPELLING :: diag.Diag_Code(16001)

// Unused / Knip (17001..=17008).
DIAG_X_LINT_UNUSED_FILES                 :: diag.Diag_Code(17001)
DIAG_X_LINT_UNUSED_EXPORTS               :: diag.Diag_Code(17002)
DIAG_X_LINT_UNUSED_TYPES                 :: diag.Diag_Code(17003)
DIAG_X_LINT_UNUSED_DEPENDENCIES          :: diag.Diag_Code(17004)
DIAG_X_LINT_UNUSED_UNLISTED_DEPENDENCIES :: diag.Diag_Code(17005)
DIAG_X_LINT_UNUSED_BINARIES              :: diag.Diag_Code(17006)
DIAG_X_LINT_UNUSED_DUPLICATE_EXPORTS     :: diag.Diag_Code(17007)
DIAG_X_LINT_UNUSED_UNRESOLVED_IMPORTS    :: diag.Diag_Code(17008)

// Plugin Infrastructure (17101..=17106), Architecture Guardrails (17501..=17502), and Plugin User Emits (18001..=18999).
DIAG_X_LINT_UNREGISTERED_PLUGIN        :: diag.Diag_Code(17101)
DIAG_X_LINT_PLUGIN_PATH_ESCAPE         :: diag.Diag_Code(17102)
DIAG_X_LINT_PLUGIN_NOT_FOUND           :: diag.Diag_Code(17103)
DIAG_X_LINT_PLUGIN_BUILD_FAILED        :: diag.Diag_Code(17104)
DIAG_X_LINT_PLUGIN_LOAD_FAILED         :: diag.Diag_Code(17105)
DIAG_X_LINT_PLUGIN_ABI_MISMATCH        :: diag.Diag_Code(17106)
DIAG_X_LINT_ARCH_NO_CYCLES             :: diag.Diag_Code(17501)
DIAG_X_LINT_ARCH_NO_BOUNDARY_VIOLATION :: diag.Diag_Code(17502)
DIAG_X_LINT_PLUGIN_DEFAULT             :: diag.Diag_Code(18001)
DIAG_X_LINT_PLUGIN_MAX                 :: diag.Diag_Code(18999)

// Compile-time monotonicity & range proof: guarantees every constant lies in 10001..=18999 with zero collisions.
#assert(u16(DIAG_X_LINT_NO_UNDEF) == LINT_CODE_MIN)
#assert(u16(DIAG_X_LINT_NO_UNDEF) < u16(DIAG_X_LINT_NO_UNREACHABLE))
#assert(u16(DIAG_X_LINT_NO_UNREACHABLE) < u16(DIAG_X_LINT_NO_CONSTANT_CONDITION))
#assert(u16(DIAG_X_LINT_NO_CONSTANT_CONDITION) < u16(DIAG_X_LINT_NO_COMPARE_NEG_ZERO))
#assert(u16(DIAG_X_LINT_NO_COMPARE_NEG_ZERO) < u16(DIAG_X_LINT_USE_ISNAN))
#assert(u16(DIAG_X_LINT_USE_ISNAN) < u16(DIAG_X_LINT_VALID_TYPEOF))
#assert(u16(DIAG_X_LINT_VALID_TYPEOF) < u16(DIAG_X_LINT_NO_SELF_ASSIGN))
#assert(u16(DIAG_X_LINT_NO_SELF_ASSIGN) < u16(DIAG_X_LINT_NO_SELF_COMPARE))
#assert(u16(DIAG_X_LINT_NO_SELF_COMPARE) < u16(DIAG_X_LINT_NO_DUPE_KEYS))
#assert(u16(DIAG_X_LINT_NO_DUPE_KEYS) < u16(DIAG_X_LINT_NO_DUPE_CASE))
#assert(u16(DIAG_X_LINT_NO_DUPE_CASE) < u16(DIAG_X_LINT_NO_FALLTHROUGH))
#assert(u16(DIAG_X_LINT_NO_FALLTHROUGH) < u16(DIAG_X_LINT_NO_UNSAFE_FINALLY))
#assert(u16(DIAG_X_LINT_NO_UNSAFE_FINALLY) < u16(DIAG_X_LINT_NO_UNSAFE_NEGATION))
#assert(u16(DIAG_X_LINT_NO_UNSAFE_NEGATION) < u16(DIAG_X_LINT_NO_ASYNC_PROMISE_EXECUTOR))
#assert(u16(DIAG_X_LINT_NO_ASYNC_PROMISE_EXECUTOR) < u16(DIAG_X_LINT_NO_COND_ASSIGN))
#assert(u16(DIAG_X_LINT_NO_COND_ASSIGN) < u16(DIAG_X_LINT_NO_EMPTY_CHARACTER_CLASS))
#assert(u16(DIAG_X_LINT_NO_EMPTY_CHARACTER_CLASS) < u16(DIAG_X_LINT_NO_INVALID_REMOVE_EVENT_LISTENER))
#assert(u16(DIAG_X_LINT_NO_INVALID_REMOVE_EVENT_LISTENER) < u16(DIAG_X_LINT_THROW_NEW_ERROR))
#assert(u16(DIAG_X_LINT_THROW_NEW_ERROR) < u16(DIAG_X_LINT_SECURITY_NO_EVAL))
#assert(u16(DIAG_X_LINT_SECURITY_NO_EVAL) < u16(DIAG_X_LINT_SECURITY_NO_REDOS))
#assert(u16(DIAG_X_LINT_SECURITY_NO_REDOS) < u16(DIAG_X_LINT_SECURITY_NO_HARDCODED_SECRET))
#assert(u16(DIAG_X_LINT_SECURITY_NO_HARDCODED_SECRET) < u16(DIAG_X_LINT_SECURITY_NO_INNER_HTML))
#assert(u16(DIAG_X_LINT_SECURITY_NO_INNER_HTML) < u16(DIAG_X_LINT_SECURITY_NO_UNSAFE_HREF))
#assert(u16(DIAG_X_LINT_SECURITY_NO_UNSAFE_HREF) < u16(DIAG_X_LINT_SECURITY_NO_PROTO_POLLUTION))
#assert(u16(DIAG_X_LINT_SECURITY_NO_PROTO_POLLUTION) < u16(DIAG_X_LINT_SECURITY_NO_SHELL_INJECTION))
#assert(u16(DIAG_X_LINT_SECURITY_NO_SHELL_INJECTION) < u16(DIAG_X_LINT_SECURITY_NO_TARGET_BLANK))
#assert(u16(DIAG_X_LINT_SECURITY_NO_TARGET_BLANK) < u16(DIAG_X_LINT_NO_UNUSED_VARS))
#assert(u16(DIAG_X_LINT_NO_UNUSED_VARS) < u16(DIAG_X_LINT_NO_DEBUGGER))
#assert(u16(DIAG_X_LINT_NO_DEBUGGER) < u16(DIAG_X_LINT_EQEQEQ))
#assert(u16(DIAG_X_LINT_EQEQEQ) < u16(DIAG_X_LINT_NO_VAR))
#assert(u16(DIAG_X_LINT_NO_VAR) < u16(DIAG_X_LINT_NO_EMPTY))
#assert(u16(DIAG_X_LINT_NO_EMPTY) < u16(DIAG_X_LINT_NO_EXPLICIT_ANY))
#assert(u16(DIAG_X_LINT_NO_EXPLICIT_ANY) < u16(DIAG_X_LINT_NO_UNUSED_LABELS))
#assert(u16(DIAG_X_LINT_NO_UNUSED_LABELS) < u16(DIAG_X_LINT_NO_SHADOW_RESTRICTED_NAMES))
#assert(u16(DIAG_X_LINT_NO_SHADOW_RESTRICTED_NAMES) < u16(DIAG_X_LINT_NO_DUPLICATE_IMPORTS))
#assert(u16(DIAG_X_LINT_NO_DUPLICATE_IMPORTS) < u16(DIAG_X_LINT_NO_NON_NULL_ASSERTION))
#assert(u16(DIAG_X_LINT_NO_NON_NULL_ASSERTION) < u16(DIAG_X_LINT_PREFER_CONST))
#assert(u16(DIAG_X_LINT_PREFER_CONST) < u16(DIAG_X_LINT_NO_CONSOLE))
#assert(u16(DIAG_X_LINT_NO_CONSOLE) < u16(DIAG_X_LINT_EXPLICIT_FUNCTION_RETURN_TYPE))
#assert(u16(DIAG_X_LINT_EXPLICIT_FUNCTION_RETURN_TYPE) < u16(DIAG_X_LINT_PREFER_NODE_PROTOCOL))
#assert(u16(DIAG_X_LINT_PREFER_NODE_PROTOCOL) < u16(DIAG_X_LINT_NO_USELESS_PROMISE_RESOLVE_REJECT))
#assert(u16(DIAG_X_LINT_NO_USELESS_PROMISE_RESOLVE_REJECT) < u16(DIAG_X_LINT_UNKNOWN_SUPPRESSION))
#assert(u16(DIAG_X_LINT_UNKNOWN_SUPPRESSION) < u16(DIAG_X_LINT_UNUSED_SUPPRESSION))
#assert(u16(DIAG_X_LINT_UNUSED_SUPPRESSION) < u16(DIAG_X_LINT_PERF_NO_AWAIT_IN_LOOP))
#assert(u16(DIAG_X_LINT_PERF_NO_AWAIT_IN_LOOP) < u16(DIAG_X_LINT_PERF_NO_ACCUMULATING_SPREAD))
#assert(u16(DIAG_X_LINT_PERF_NO_ACCUMULATING_SPREAD) < u16(DIAG_X_LINT_PERF_NO_REGEX_IN_LOOP))
#assert(u16(DIAG_X_LINT_PERF_NO_REGEX_IN_LOOP) < u16(DIAG_X_LINT_PERF_NO_DELETE))
#assert(u16(DIAG_X_LINT_PERF_NO_DELETE) < u16(DIAG_X_LINT_PERF_NO_SYNC_FS_IN_ASYNC))
#assert(u16(DIAG_X_LINT_PERF_NO_SYNC_FS_IN_ASYNC) < u16(DIAG_X_LINT_COMPLEXITY_MAX_COGNITIVE))
#assert(u16(DIAG_X_LINT_COMPLEXITY_MAX_COGNITIVE) < u16(DIAG_X_LINT_COMPLEXITY_MAX_NESTING))
#assert(u16(DIAG_X_LINT_COMPLEXITY_MAX_NESTING) < u16(DIAG_X_LINT_HTML_REQUIRE_IMG_ALT))
#assert(u16(DIAG_X_LINT_HTML_REQUIRE_IMG_ALT) < u16(DIAG_X_LINT_HTML_NO_DUPLICATE_ID))
#assert(u16(DIAG_X_LINT_HTML_NO_DUPLICATE_ID) < u16(DIAG_X_LINT_CSS_NO_DUPLICATE_DECLARATIONS))
#assert(u16(DIAG_X_LINT_CSS_NO_DUPLICATE_DECLARATIONS) < u16(DIAG_X_LINT_CSS_NO_EMPTY_BLOCK))
#assert(u16(DIAG_X_LINT_CSS_NO_EMPTY_BLOCK) < u16(DIAG_X_LINT_CSS_NO_UNKNOWN_PROPERTY))
#assert(u16(DIAG_X_LINT_CSS_NO_UNKNOWN_PROPERTY) < u16(DIAG_X_LINT_SVELTE_REQUIRE_EACH_KEY))
#assert(u16(DIAG_X_LINT_SVELTE_REQUIRE_EACH_KEY) < u16(DIAG_X_LINT_SVELTE_NO_STATE_MUTATED_IN_DERIVED))
#assert(u16(DIAG_X_LINT_SVELTE_NO_STATE_MUTATED_IN_DERIVED) < u16(DIAG_X_LINT_SVELTE_NO_DEBUG_TAG))
#assert(u16(DIAG_X_LINT_SVELTE_NO_DEBUG_TAG) < u16(DIAG_X_LINT_SVELTE_NO_CLASS_DIRECTIVE))
#assert(u16(DIAG_X_LINT_SVELTE_NO_CLASS_DIRECTIVE) < u16(DIAG_X_LINT_SVELTE_NO_USE_ACTION))
#assert(u16(DIAG_X_LINT_SVELTE_NO_USE_ACTION) < u16(DIAG_X_LINT_SVELTE_NO_LEGACY_CONTEXT))
#assert(u16(DIAG_X_LINT_SVELTE_NO_LEGACY_CONTEXT) < u16(DIAG_X_LINT_SVELTE_NO_DOCUMENT_QUERY))
#assert(u16(DIAG_X_LINT_SVELTE_NO_DOCUMENT_QUERY) < u16(DIAG_X_LINT_SVELTE_NO_CONST_TAG))
#assert(u16(DIAG_X_LINT_SVELTE_NO_CONST_TAG) < u16(DIAG_X_LINT_SVELTE_NO_REACTIVE_TEMPLATE_CONST))
#assert(u16(DIAG_X_LINT_SVELTE_NO_REACTIVE_TEMPLATE_CONST) < u16(DIAG_X_LINT_SVELTE_REQUIRE_RUNE_IN_TEMPLATE_LET))
#assert(u16(DIAG_X_LINT_SVELTE_REQUIRE_RUNE_IN_TEMPLATE_LET) < u16(DIAG_X_LINT_SVELTE_NO_EVENT_DIRECTIVE))
#assert(u16(DIAG_X_LINT_SVELTE_NO_EVENT_DIRECTIVE) < u16(DIAG_X_LINT_SVELTE_NO_LET_DIRECTIVE))
#assert(u16(DIAG_X_LINT_SVELTE_NO_LET_DIRECTIVE) < u16(DIAG_X_LINT_SVELTE_NO_SCRIPT_CONTEXT_MODULE))
#assert(u16(DIAG_X_LINT_SVELTE_NO_SCRIPT_CONTEXT_MODULE) < u16(DIAG_X_LINT_SVELTE_NO_LEGACY_SLOTS))
#assert(u16(DIAG_X_LINT_SVELTE_NO_LEGACY_SLOTS) < u16(DIAG_X_LINT_SVELTE_NO_SVELTE_COMPONENT))
#assert(u16(DIAG_X_LINT_SVELTE_NO_SVELTE_COMPONENT) < u16(DIAG_X_LINT_SVELTE_NO_SVELTE_SELF))
#assert(u16(DIAG_X_LINT_SVELTE_NO_SVELTE_SELF) < u16(DIAG_X_LINT_SVELTE_NO_LEGACY_OPTIONS))
#assert(u16(DIAG_X_LINT_SVELTE_NO_LEGACY_OPTIONS) < u16(DIAG_X_LINT_ASTRO_NO_UNUSED_DEFINE_VARS))
#assert(u16(DIAG_X_LINT_ASTRO_NO_UNUSED_DEFINE_VARS) < u16(DIAG_X_LINT_ASTRO_NO_NON_SERIALIZABLE_CLIENT_PROP))
#assert(u16(DIAG_X_LINT_ASTRO_NO_NON_SERIALIZABLE_CLIENT_PROP) < u16(DIAG_X_LINT_ASTRO_NO_DEPRECATED_ASTRO_GLOB))
#assert(u16(DIAG_X_LINT_ASTRO_NO_DEPRECATED_ASTRO_GLOB) < u16(DIAG_X_LINT_ASTRO_NO_DEPRECATED_VIEW_TRANSITIONS))
#assert(u16(DIAG_X_LINT_ASTRO_NO_DEPRECATED_VIEW_TRANSITIONS) < u16(DIAG_X_LINT_ASTRO_NO_DEPRECATED_ZOD_IMPORT))
#assert(u16(DIAG_X_LINT_ASTRO_NO_DEPRECATED_ZOD_IMPORT) < u16(DIAG_X_LINT_ASTRO_NO_DEPRECATED_ENTRY_RENDER))
#assert(u16(DIAG_X_LINT_ASTRO_NO_DEPRECATED_ENTRY_RENDER) < u16(DIAG_X_LINT_ASTRO_NO_SET_HTML_DIRECTIVE))
#assert(u16(DIAG_X_LINT_ASTRO_NO_SET_HTML_DIRECTIVE) < u16(DIAG_X_LINT_ASTRO_NO_CONFLICT_SET_DIRECTIVES))
#assert(u16(DIAG_X_LINT_ASTRO_NO_CONFLICT_SET_DIRECTIVES) < u16(DIAG_X_LINT_REACT_RULES_OF_HOOKS))
#assert(u16(DIAG_X_LINT_REACT_RULES_OF_HOOKS) < u16(DIAG_X_LINT_REACT_JSX_KEY))
#assert(u16(DIAG_X_LINT_REACT_JSX_KEY) < u16(DIAG_X_LINT_REACT_JSX_NO_DUPLICATE_PROPS))
#assert(u16(DIAG_X_LINT_REACT_JSX_NO_DUPLICATE_PROPS) < u16(DIAG_X_LINT_REACT_NO_NESTED_COMPONENT_DEFINITIONS))
#assert(u16(DIAG_X_LINT_REACT_NO_NESTED_COMPONENT_DEFINITIONS) < u16(DIAG_X_LINT_REACT_NO_DANGER_WITH_CHILDREN))
#assert(u16(DIAG_X_LINT_REACT_NO_DANGER_WITH_CHILDREN) < u16(DIAG_X_LINT_REACT_VOID_DOM_ELEMENTS_NO_CHILDREN))
#assert(u16(DIAG_X_LINT_REACT_VOID_DOM_ELEMENTS_NO_CHILDREN) < u16(DIAG_X_LINT_REACT_NO_SET_STATE_IN_RENDER))
#assert(u16(DIAG_X_LINT_REACT_NO_SET_STATE_IN_RENDER) < u16(DIAG_X_LINT_REACT_EXHAUSTIVE_DEPS))
#assert(u16(DIAG_X_LINT_REACT_EXHAUSTIVE_DEPS) < u16(DIAG_X_LINT_REACT_NO_SET_STATE_IN_EFFECT))
#assert(u16(DIAG_X_LINT_REACT_NO_SET_STATE_IN_EFFECT) < u16(DIAG_X_LINT_REACT_NO_REFS_DURING_RENDER))
#assert(u16(DIAG_X_LINT_REACT_NO_REFS_DURING_RENDER) < u16(DIAG_X_LINT_REACT_NO_LEAKED_CONDITIONAL_RENDERING))
#assert(u16(DIAG_X_LINT_REACT_NO_LEAKED_CONDITIONAL_RENDERING) < u16(DIAG_X_LINT_REACT_NO_ARRAY_INDEX_KEY))
#assert(u16(DIAG_X_LINT_REACT_NO_ARRAY_INDEX_KEY) < u16(DIAG_X_LINT_REACT_NO_UNSTABLE_DEFAULT_PROPS))
#assert(u16(DIAG_X_LINT_REACT_NO_UNSTABLE_DEFAULT_PROPS) < u16(DIAG_X_LINT_REACT_NO_CHILDREN_PROP))
#assert(u16(DIAG_X_LINT_REACT_NO_CHILDREN_PROP) < u16(DIAG_X_LINT_TS_NO_FLOATING_PROMISES))
#assert(u16(DIAG_X_LINT_TS_NO_FLOATING_PROMISES) < u16(DIAG_X_LINT_TS_NO_MISUSED_PROMISES))
#assert(u16(DIAG_X_LINT_TS_NO_MISUSED_PROMISES) < u16(DIAG_X_LINT_TS_AWAIT_THENABLE))
#assert(u16(DIAG_X_LINT_TS_AWAIT_THENABLE) < u16(DIAG_X_LINT_TS_NO_UNNECESSARY_CONDITION))
#assert(u16(DIAG_X_LINT_TS_NO_UNNECESSARY_CONDITION) < u16(DIAG_X_LINT_TS_SWITCH_EXHAUSTIVENESS))
#assert(u16(DIAG_X_LINT_TS_SWITCH_EXHAUSTIVENESS) < u16(DIAG_X_LINT_TS_NO_BASE_TO_STRING))
#assert(u16(DIAG_X_LINT_TS_NO_BASE_TO_STRING) < u16(DIAG_X_LINT_TS_RETURN_AWAIT))
#assert(u16(DIAG_X_LINT_TS_RETURN_AWAIT) < u16(DIAG_X_LINT_TS_NO_UNNECESSARY_TYPE_ASSERTION))
#assert(u16(DIAG_X_LINT_TS_NO_UNNECESSARY_TYPE_ASSERTION) < u16(DIAG_X_LINT_TYPOS_NO_MISSPELLING))
#assert(u16(DIAG_X_LINT_TYPOS_NO_MISSPELLING) < u16(DIAG_X_LINT_UNUSED_FILES))
#assert(u16(DIAG_X_LINT_UNUSED_FILES) < u16(DIAG_X_LINT_UNUSED_EXPORTS))
#assert(u16(DIAG_X_LINT_UNUSED_EXPORTS) < u16(DIAG_X_LINT_UNUSED_TYPES))
#assert(u16(DIAG_X_LINT_UNUSED_TYPES) < u16(DIAG_X_LINT_UNUSED_DEPENDENCIES))
#assert(u16(DIAG_X_LINT_UNUSED_DEPENDENCIES) < u16(DIAG_X_LINT_UNUSED_UNLISTED_DEPENDENCIES))
#assert(u16(DIAG_X_LINT_UNUSED_UNLISTED_DEPENDENCIES) < u16(DIAG_X_LINT_UNUSED_BINARIES))
#assert(u16(DIAG_X_LINT_UNUSED_BINARIES) < u16(DIAG_X_LINT_UNUSED_DUPLICATE_EXPORTS))
#assert(u16(DIAG_X_LINT_UNUSED_DUPLICATE_EXPORTS) < u16(DIAG_X_LINT_UNUSED_UNRESOLVED_IMPORTS))
#assert(u16(DIAG_X_LINT_UNUSED_UNRESOLVED_IMPORTS) < u16(DIAG_X_LINT_UNREGISTERED_PLUGIN))
#assert(u16(DIAG_X_LINT_UNREGISTERED_PLUGIN) < u16(DIAG_X_LINT_PLUGIN_PATH_ESCAPE))
#assert(u16(DIAG_X_LINT_PLUGIN_PATH_ESCAPE) < u16(DIAG_X_LINT_PLUGIN_NOT_FOUND))
#assert(u16(DIAG_X_LINT_PLUGIN_NOT_FOUND) < u16(DIAG_X_LINT_PLUGIN_BUILD_FAILED))
#assert(u16(DIAG_X_LINT_PLUGIN_BUILD_FAILED) < u16(DIAG_X_LINT_PLUGIN_LOAD_FAILED))
#assert(u16(DIAG_X_LINT_PLUGIN_LOAD_FAILED) < u16(DIAG_X_LINT_PLUGIN_ABI_MISMATCH))
#assert(u16(DIAG_X_LINT_PLUGIN_ABI_MISMATCH) < u16(DIAG_X_LINT_ARCH_NO_CYCLES))
#assert(u16(DIAG_X_LINT_ARCH_NO_CYCLES) < u16(DIAG_X_LINT_ARCH_NO_BOUNDARY_VIOLATION))
#assert(u16(DIAG_X_LINT_ARCH_NO_BOUNDARY_VIOLATION) < u16(DIAG_X_LINT_PLUGIN_DEFAULT))
#assert(u16(DIAG_X_LINT_PLUGIN_DEFAULT) == PLUGIN_CODE_MIN)
#assert(u16(DIAG_X_LINT_PLUGIN_DEFAULT) < u16(DIAG_X_LINT_PLUGIN_MAX))
#assert(u16(DIAG_X_LINT_PLUGIN_MAX) == LINT_CODE_MAX)

// Dense identifier for all 113 configurable built-in lint rules (111 domain rules + 2 suppression meta rules).
Rule_Id :: enum u16 {
	// JS/TS Correctness (18).
	No_Undef,
	No_Unreachable,
	No_Constant_Condition,
	No_Compare_Neg_Zero,
	Use_Isnan,
	Valid_Typeof,
	No_Self_Assign,
	No_Self_Compare,
	No_Dupe_Keys,
	No_Dupe_Case,
	No_Fallthrough,
	No_Unsafe_Finally,
	No_Unsafe_Negation,
	No_Async_Promise_Executor,
	No_Cond_Assign,
	No_Empty_Character_Class,
	No_Invalid_Remove_Event_Listener,
	Throw_New_Error,

	// Security (8).
	Security_No_Eval,
	Security_No_Redos,
	Security_No_Hardcoded_Secret,
	Security_No_Inner_Html,
	Security_No_Unsafe_Href,
	Security_No_Proto_Pollution,
	Security_No_Shell_Injection,
	Security_No_Target_Blank,

	// JS/TS Suspicious (15).
	No_Unused_Vars,
	No_Debugger,
	Eqeqeq,
	No_Var,
	No_Empty,
	No_Explicit_Any,
	No_Unused_Labels,
	No_Shadow_Restricted_Names,
	No_Duplicate_Imports,
	No_Non_Null_Assertion,
	Prefer_Const,
	No_Console,
	Explicit_Function_Return_Type,
	Prefer_Node_Protocol,
	No_Useless_Promise_Resolve_Reject,

	// Suppression Meta (2).
	Lint_Unknown_Suppression,
	Lint_Unused_Suppression,

	// Performance (5).
	Perf_No_Await_In_Loop,
	Perf_No_Accumulating_Spread,
	Perf_No_Regex_In_Loop,
	Perf_No_Delete,
	Perf_No_Sync_Fs_In_Async,

	// Complexity (2).
	Complexity_Max_Cognitive,
	Complexity_Max_Nesting,

	// Web (30).
	Html_Require_Img_Alt,
	Html_No_Duplicate_Id,
	Css_No_Duplicate_Declarations,
	Css_No_Empty_Block,
	Css_No_Unknown_Property,
	Svelte_Require_Each_Key,
	Svelte_No_State_Mutated_In_Derived,
	Svelte_No_Debug_Tag,
	Svelte_No_Class_Directive,
	Svelte_No_Use_Action,
	Svelte_No_Legacy_Context,
	Svelte_No_Document_Query,
	Svelte_No_Const_Tag,
	Svelte_No_Reactive_Template_Const,
	Svelte_Require_Rune_In_Template_Let,
	Svelte_No_Event_Directive,
	Svelte_No_Let_Directive,
	Svelte_No_Script_Context_Module,
	Svelte_No_Legacy_Slots,
	Svelte_No_Svelte_Component,
	Svelte_No_Svelte_Self,
	Svelte_No_Legacy_Options,
	Astro_No_Unused_Define_Vars,
	Astro_No_Non_Serializable_Client_Prop,
	Astro_No_Deprecated_Astro_Glob,
	Astro_No_Deprecated_View_Transitions,
	Astro_No_Deprecated_Zod_Import,
	Astro_No_Deprecated_Entry_Render,
	Astro_No_Set_Html_Directive,
	Astro_No_Conflict_Set_Directives,

	// React (14).
	React_Rules_Of_Hooks,
	React_Jsx_Key,
	React_Jsx_No_Duplicate_Props,
	React_No_Nested_Component_Definitions,
	React_No_Danger_With_Children,
	React_Void_Dom_Elements_No_Children,
	React_No_Set_State_In_Render,
	React_Exhaustive_Deps,
	React_No_Set_State_In_Effect,
	React_No_Refs_During_Render,
	React_No_Leaked_Conditional_Rendering,
	React_No_Array_Index_Key,
	React_No_Unstable_Default_Props,
	React_No_Children_Prop,

	// Type-Aware (8).
	Ts_No_Floating_Promises,
	Ts_No_Misused_Promises,
	Ts_Await_Thenable,
	Ts_No_Unnecessary_Condition,
	Ts_Switch_Exhaustiveness,
	Ts_No_Base_To_String,
	Ts_Return_Await,
	Ts_No_Unnecessary_Type_Assertion,

	// Typos (1).
	Typos_No_Misspelling,

	// Unused / Knip (8).
	Unused_Files,
	Unused_Exports,
	Unused_Types,
	Unused_Dependencies,
	Unused_Unlisted_Dependencies,
	Unused_Binaries,
	Unused_Duplicate_Exports,
	Unused_Unresolved_Imports,

	// Architecture Guardrails (2).
	Arch_No_Cycles,
	Arch_No_Boundary_Violation,
}

#assert(len(Rule_Id) == 113)

Rule_Domain :: enum u8 {
	JS,
	Web,
	Type_Aware,
	Typos,
	Unused,
	Arch,
	Meta,
}

Rule_Category :: enum u8 {
	Correctness,
	Security,
	Suspicious,
	Perf,
	Complexity,
	Web,
	Type_Aware,
	Typos,
	Unused,
	Arch,
	Meta,
}

Rule_Severity :: enum u8 {
	Off,
	Warning,
	Error,
}

Fix_Capability :: enum u8 {
	None,
	Safe,
	Suggestion,
}

// Compact 40-byte zero-padding metadata entry for each built-in rule.
Rule_Meta :: struct {
	name:             string,
	summary:          string,
	id:               Rule_Id,
	code:             u16,
	domain:           Rule_Domain,
	category:         Rule_Category,
	default_severity: Rule_Severity,
	fixable:          Fix_Capability,
}

#assert(size_of(Rule_Meta) == 40 && align_of(Rule_Meta) == 8)

// Flat per-rule severity table indexed directly by Rule_Id.
Rule_Config :: struct {
	severities:         [Rule_Id]Rule_Severity,
	explicit_overrides: [Rule_Id]bool,
}

// Config/CLI severity override record for a rule name or domain glob.
Rule_Override :: struct {
	pattern:  string,
	span:     sp.Span,
	severity: Rule_Severity,
}

// High-level lint execution parts controlled by CLI flags (--no-type-aware, etc.).
Lint_Part :: enum u8 {
	Rules,
	Type_Aware,
	Typos,
	Unused,
	Arch,
	Plugins,
}

Lint_Domain_Mask :: bit_set[Lint_Part; u8]

LINT_PARTS_ALL :: Lint_Domain_Mask{.Rules, .Type_Aware, .Typos, .Unused, .Arch, .Plugins}

// Unified lint configuration passed across lint engine passes.
Lint_Options :: struct {
	entry_points:       []string,
	ignore_words:       []string,
	plugins:            []string,
	rules:              Rule_Config,
	parts:              Lint_Domain_Mask,
	warnings_as_errors: bool,
}

// Return strict default rule severities (populated directly from ALL_RULES, zero presets).
@(require_results)
default_rule_config :: proc "contextless" () -> Rule_Config {
	cfg: Rule_Config
	for id in Rule_Id {
		cfg.severities[id] = ALL_RULES[id].default_severity
	}
	return cfg
}

// Return configured severity for id (falls back to ALL_RULES default when cfg == nil).
@(require_results)
rule_severity :: #force_inline proc "contextless" (cfg: ^Rule_Config, id: Rule_Id) -> Rule_Severity {
	if cfg == nil {
		return ALL_RULES[id].default_severity
	}
	return cfg.severities[id]
}

// Return true iff id is enabled (Warning or Error) in cfg.
@(require_results)
rule_enabled :: #force_inline proc "contextless" (cfg: ^Rule_Config, id: Rule_Id) -> bool {
	return rule_severity(cfg, id) != .Off
}

// Return true iff id was explicitly overridden via config/CLI rule overrides.
@(require_results)
rule_has_explicit_override :: #force_inline proc "contextless" (cfg: ^Rule_Config, id: Rule_Id) -> bool {
	if cfg == nil {
		return false
	}
	return cfg.explicit_overrides[id]
}

// Convert Rule_Severity to diag.Severity; returns (.Error, false) when .Off.
@(require_results)
to_diag_severity :: #force_inline proc "contextless" (s: Rule_Severity) -> (diag.Severity, bool) {
	switch s {
	case .Off:
		return .Error, false
	case .Warning:
		return .Warning, true
	case .Error:
		return .Error, true
	}
	return .Error, false
}

// Parse canonical severity string ("off", "warn", "error").
@(require_results)
parse_rule_severity :: proc "contextless" (s: string) -> (Rule_Severity, bool) {
	switch s {
	case "off":
		return .Off, true
	case "warn":
		return .Warning, true
	case "error":
		return .Error, true
	}
	return .Off, false
}

// Return default Lint_Options with strict rule defaults and all lint parts enabled.
@(require_results)
default_lint_options :: proc "contextless" () -> Lint_Options {
	return Lint_Options{
		rules = default_rule_config(),
		parts = LINT_PARTS_ALL,
	}
}

// Map a built-in Rule_Domain to its owning Lint_Part flag.
@(require_results)
rule_domain_part :: #force_inline proc "contextless" (domain: Rule_Domain) -> Lint_Part {
	switch domain {
	case .JS, .Web, .Meta:
		return .Rules
	case .Type_Aware:
		return .Type_Aware
	case .Typos:
		return .Typos
	case .Unused:
		return .Unused
	case .Arch:
		return .Arch
	}
	return .Rules
}
