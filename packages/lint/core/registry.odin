#+vet explicit-allocators
package lint_core

import "core:io"
import "core:strings"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"

// Canonical read-only metadata table for all 113 built-in rules.
@(rodata)
ALL_RULES := [Rule_Id]Rule_Meta {
	// JS/TS Correctness (10001..=10018): all Error.
	.No_Undef = {
		id               = .No_Undef,
		name             = "no-undef",
		code             = u16(DIAG_X_LINT_NO_UNDEF),
		domain           = .JS,
		category         = .Correctness,
		default_severity = .Error,
		fixable          = .None,
		summary          = "disallow undeclared identifiers",
	},
	.No_Unreachable = {
		id               = .No_Unreachable,
		name             = "no-unreachable",
		code             = u16(DIAG_X_LINT_NO_UNREACHABLE),
		domain           = .JS,
		category         = .Correctness,
		default_severity = .Error,
		fixable          = .None,
		summary          = "disallow unreachable statements after terminating control flow",
	},
	.No_Constant_Condition = {
		id               = .No_Constant_Condition,
		name             = "no-constant-condition",
		code             = u16(DIAG_X_LINT_NO_CONSTANT_CONDITION),
		domain           = .JS,
		category         = .Correctness,
		default_severity = .Error,
		fixable          = .None,
		summary          = "disallow constant expressions in conditions",
	},
	.No_Compare_Neg_Zero = {
		id               = .No_Compare_Neg_Zero,
		name             = "no-compare-neg-zero",
		code             = u16(DIAG_X_LINT_NO_COMPARE_NEG_ZERO),
		domain           = .JS,
		category         = .Correctness,
		default_severity = .Error,
		fixable          = .Suggestion,
		summary          = "disallow comparing against -0",
	},
	.Use_Isnan = {
		id               = .Use_Isnan,
		name             = "use-isnan",
		code             = u16(DIAG_X_LINT_USE_ISNAN),
		domain           = .JS,
		category         = .Correctness,
		default_severity = .Error,
		fixable          = .Suggestion,
		summary          = "require Number.isNaN() instead of comparing with NaN",
	},
	.Valid_Typeof = {
		id               = .Valid_Typeof,
		name             = "valid-typeof",
		code             = u16(DIAG_X_LINT_VALID_TYPEOF),
		domain           = .JS,
		category         = .Correctness,
		default_severity = .Error,
		fixable          = .None,
		summary          = "enforce comparing typeof expressions against valid strings",
	},
	.No_Self_Assign = {
		id               = .No_Self_Assign,
		name             = "no-self-assign",
		code             = u16(DIAG_X_LINT_NO_SELF_ASSIGN),
		domain           = .JS,
		category         = .Correctness,
		default_severity = .Error,
		fixable          = .None,
		summary          = "disallow assignments where both sides are identical",
	},
	.No_Self_Compare = {
		id               = .No_Self_Compare,
		name             = "no-self-compare",
		code             = u16(DIAG_X_LINT_NO_SELF_COMPARE),
		domain           = .JS,
		category         = .Correctness,
		default_severity = .Error,
		fixable          = .None,
		summary          = "disallow comparisons where both sides are identical",
	},
	.No_Dupe_Keys = {
		id               = .No_Dupe_Keys,
		name             = "no-dupe-keys",
		code             = u16(DIAG_X_LINT_NO_DUPE_KEYS),
		domain           = .JS,
		category         = .Correctness,
		default_severity = .Error,
		fixable          = .None,
		summary          = "disallow duplicate keys in object literals",
	},
	.No_Dupe_Case = {
		id               = .No_Dupe_Case,
		name             = "no-dupe-case",
		code             = u16(DIAG_X_LINT_NO_DUPE_CASE),
		domain           = .JS,
		category         = .Correctness,
		default_severity = .Error,
		fixable          = .None,
		summary          = "disallow duplicate case labels in switch statements",
	},
	.No_Fallthrough = {
		id               = .No_Fallthrough,
		name             = "no-fallthrough",
		code             = u16(DIAG_X_LINT_NO_FALLTHROUGH),
		domain           = .JS,
		category         = .Correctness,
		default_severity = .Error,
		fixable          = .None,
		summary          = "disallow unintentional fallthrough of switch cases",
	},
	.No_Unsafe_Finally = {
		id               = .No_Unsafe_Finally,
		name             = "no-unsafe-finally",
		code             = u16(DIAG_X_LINT_NO_UNSAFE_FINALLY),
		domain           = .JS,
		category         = .Correctness,
		default_severity = .Error,
		fixable          = .None,
		summary          = "disallow control flow statements in finally blocks",
	},
	.No_Unsafe_Negation = {
		id               = .No_Unsafe_Negation,
		name             = "no-unsafe-negation",
		code             = u16(DIAG_X_LINT_NO_UNSAFE_NEGATION),
		domain           = .JS,
		category         = .Correctness,
		default_severity = .Error,
		fixable          = .Suggestion,
		summary          = "disallow negating left operand of relational operators",
	},
	.No_Async_Promise_Executor = {
		id               = .No_Async_Promise_Executor,
		name             = "no-async-promise-executor",
		code             = u16(DIAG_X_LINT_NO_ASYNC_PROMISE_EXECUTOR),
		domain           = .JS,
		category         = .Correctness,
		default_severity = .Error,
		fixable          = .None,
		summary          = "disallow using an async function as a Promise executor",
	},
	.No_Cond_Assign = {
		id               = .No_Cond_Assign,
		name             = "no-cond-assign",
		code             = u16(DIAG_X_LINT_NO_COND_ASSIGN),
		domain           = .JS,
		category         = .Correctness,
		default_severity = .Error,
		fixable          = .None,
		summary          = "disallow assignment operators in conditional expressions",
	},
	.No_Empty_Character_Class = {
		id               = .No_Empty_Character_Class,
		name             = "no-empty-character-class",
		code             = u16(DIAG_X_LINT_NO_EMPTY_CHARACTER_CLASS),
		domain           = .JS,
		category         = .Correctness,
		default_severity = .Error,
		fixable          = .None,
		summary          = "disallow empty character classes in regular expressions",
	},
	.No_Invalid_Remove_Event_Listener = {
		id               = .No_Invalid_Remove_Event_Listener,
		name             = "no-invalid-remove-event-listener",
		code             = u16(DIAG_X_LINT_NO_INVALID_REMOVE_EVENT_LISTENER),
		domain           = .JS,
		category         = .Correctness,
		default_severity = .Error,
		fixable          = .None,
		summary          = "disallow inline functions or .bind() calls in removeEventListener()",
	},
	.Throw_New_Error = {
		id               = .Throw_New_Error,
		name             = "throw-new-error",
		code             = u16(DIAG_X_LINT_THROW_NEW_ERROR),
		domain           = .JS,
		category         = .Correctness,
		default_severity = .Error,
		fixable          = .Safe,
		summary          = "require new when throwing built-in Error constructors",
	},

	// Security (11001..=11008): all Error.
	.Security_No_Eval = {
		id               = .Security_No_Eval,
		name             = "security/no-eval",
		code             = u16(DIAG_X_LINT_SECURITY_NO_EVAL),
		domain           = .JS,
		category         = .Security,
		default_severity = .Error,
		fixable          = .None,
		summary          = "disallow eval(), new Function(), and string timer evaluation",
	},
	.Security_No_Redos = {
		id               = .Security_No_Redos,
		name             = "security/no-redos",
		code             = u16(DIAG_X_LINT_SECURITY_NO_REDOS),
		domain           = .JS,
		category         = .Security,
		default_severity = .Error,
		fixable          = .None,
		summary          = "disallow regular expressions vulnerable to catastrophic backtracking",
	},
	.Security_No_Hardcoded_Secret = {
		id               = .Security_No_Hardcoded_Secret,
		name             = "security/no-hardcoded-secret",
		code             = u16(DIAG_X_LINT_SECURITY_NO_HARDCODED_SECRET),
		domain           = .JS,
		category         = .Security,
		default_severity = .Error,
		fixable          = .None,
		summary          = "disallow hardcoded API keys, tokens, and private secrets",
	},
	.Security_No_Inner_Html = {
		id               = .Security_No_Inner_Html,
		name             = "security/no-inner-html",
		code             = u16(DIAG_X_LINT_SECURITY_NO_INNER_HTML),
		domain           = .JS,
		category         = .Security,
		default_severity = .Error,
		fixable          = .None,
		summary          = "disallow unsanitized innerHTML, outerHTML, and document.write sinks",
	},
	.Security_No_Unsafe_Href = {
		id               = .Security_No_Unsafe_Href,
		name             = "security/no-unsafe-href",
		code             = u16(DIAG_X_LINT_SECURITY_NO_UNSAFE_HREF),
		domain           = .JS,
		category         = .Security,
		default_severity = .Error,
		fixable          = .None,
		summary          = "disallow javascript: and vbscript: URLs in href or src sinks",
	},
	.Security_No_Proto_Pollution = {
		id               = .Security_No_Proto_Pollution,
		name             = "security/no-proto-pollution",
		code             = u16(DIAG_X_LINT_SECURITY_NO_PROTO_POLLUTION),
		domain           = .JS,
		category         = .Security,
		default_severity = .Error,
		fixable          = .None,
		summary          = "disallow writes to __proto__, constructor.prototype, or prototype",
	},
	.Security_No_Shell_Injection = {
		id               = .Security_No_Shell_Injection,
		name             = "security/no-shell-injection",
		code             = u16(DIAG_X_LINT_SECURITY_NO_SHELL_INJECTION),
		domain           = .JS,
		category         = .Security,
		default_severity = .Error,
		fixable          = .None,
		summary          = "disallow dynamic command strings in child_process exec calls",
	},
	.Security_No_Target_Blank = {
		id               = .Security_No_Target_Blank,
		name             = "security/no-target-blank",
		code             = u16(DIAG_X_LINT_SECURITY_NO_TARGET_BLANK),
		domain           = .JS,
		category         = .Security,
		default_severity = .Error,
		fixable          = .Safe,
		summary          = "require rel=\"noopener noreferrer\" on target=\"_blank\" links",
	},

	// JS/TS Suspicious (12001..=12015).
	.No_Unused_Vars = {
		id               = .No_Unused_Vars,
		name             = "no-unused-vars",
		code             = u16(DIAG_X_LINT_NO_UNUSED_VARS),
		domain           = .JS,
		category         = .Suspicious,
		default_severity = .Warning,
		fixable          = .None,
		summary          = "disallow unused variables, parameters, and imports",
	},
	.No_Debugger = {
		id               = .No_Debugger,
		name             = "no-debugger",
		code             = u16(DIAG_X_LINT_NO_DEBUGGER),
		domain           = .JS,
		category         = .Suspicious,
		default_severity = .Warning,
		fixable          = .Safe,
		summary          = "disallow debugger statements",
	},
	.Eqeqeq = {
		id               = .Eqeqeq,
		name             = "eqeqeq",
		code             = u16(DIAG_X_LINT_EQEQEQ),
		domain           = .JS,
		category         = .Suspicious,
		default_severity = .Warning,
		fixable          = .Safe,
		summary          = "require === and !== instead of == and != (safe for typeof/same literals; suggestion otherwise)",
	},
	.No_Var = {
		id               = .No_Var,
		name             = "no-var",
		code             = u16(DIAG_X_LINT_NO_VAR),
		domain           = .JS,
		category         = .Suspicious,
		default_severity = .Warning,
		fixable          = .Suggestion,
		summary          = "require let or const instead of var",
	},
	.No_Empty = {
		id               = .No_Empty,
		name             = "no-empty",
		code             = u16(DIAG_X_LINT_NO_EMPTY),
		domain           = .JS,
		category         = .Suspicious,
		default_severity = .Warning,
		fixable          = .None,
		summary          = "disallow empty block statements",
	},
	.No_Explicit_Any = {
		id               = .No_Explicit_Any,
		name             = "no-explicit-any",
		code             = u16(DIAG_X_LINT_NO_EXPLICIT_ANY),
		domain           = .JS,
		category         = .Suspicious,
		default_severity = .Warning,
		fixable          = .Suggestion,
		summary          = "disallow explicit any type annotations",
	},
	.No_Unused_Labels = {
		id               = .No_Unused_Labels,
		name             = "no-unused-labels",
		code             = u16(DIAG_X_LINT_NO_UNUSED_LABELS),
		domain           = .JS,
		category         = .Suspicious,
		default_severity = .Warning,
		fixable          = .None,
		summary          = "disallow unused statement labels",
	},
	.No_Shadow_Restricted_Names = {
		id               = .No_Shadow_Restricted_Names,
		name             = "no-shadow-restricted-names",
		code             = u16(DIAG_X_LINT_NO_SHADOW_RESTRICTED_NAMES),
		domain           = .JS,
		category         = .Suspicious,
		default_severity = .Error,
		fixable          = .None,
		summary          = "disallow shadowing restricted global names",
	},
	.No_Duplicate_Imports = {
		id               = .No_Duplicate_Imports,
		name             = "no-duplicate-imports",
		code             = u16(DIAG_X_LINT_NO_DUPLICATE_IMPORTS),
		domain           = .JS,
		category         = .Suspicious,
		default_severity = .Warning,
		fixable          = .None,
		summary          = "disallow duplicate module imports",
	},
	.No_Non_Null_Assertion = {
		id               = .No_Non_Null_Assertion,
		name             = "no-non-null-assertion",
		code             = u16(DIAG_X_LINT_NO_NON_NULL_ASSERTION),
		domain           = .JS,
		category         = .Suspicious,
		default_severity = .Warning,
		fixable          = .None,
		summary          = "disallow non-null assertions (!) in TypeScript",
	},
	.Prefer_Const = {
		id               = .Prefer_Const,
		name             = "prefer-const",
		code             = u16(DIAG_X_LINT_PREFER_CONST),
		domain           = .JS,
		category         = .Suspicious,
		default_severity = .Warning,
		fixable          = .Safe,
		summary          = "require const for variables that are never reassigned",
	},
	.No_Console = {
		id               = .No_Console,
		name             = "no-console",
		code             = u16(DIAG_X_LINT_NO_CONSOLE),
		domain           = .JS,
		category         = .Suspicious,
		default_severity = .Warning,
		fixable          = .None,
		summary          = "disallow console debug/logging calls (allows console.warn and console.error)",
	},
	.Explicit_Function_Return_Type = {
		id               = .Explicit_Function_Return_Type,
		name             = "explicit-function-return-type",
		code             = u16(DIAG_X_LINT_EXPLICIT_FUNCTION_RETURN_TYPE),
		domain           = .JS,
		category         = .Suspicious,
		default_severity = .Warning,
		fixable          = .None,
		summary          = "require explicit return types on named functions, methods, and exported arrows in TypeScript",
	},
	.Prefer_Node_Protocol = {
		id               = .Prefer_Node_Protocol,
		name             = "prefer-node-protocol",
		code             = u16(DIAG_X_LINT_PREFER_NODE_PROTOCOL),
		domain           = .JS,
		category         = .Suspicious,
		default_severity = .Warning,
		fixable          = .Safe,
		summary          = "require the node: protocol prefix for Node.js built-in module imports",
	},
	.No_Useless_Promise_Resolve_Reject = {
		id               = .No_Useless_Promise_Resolve_Reject,
		name             = "no-useless-promise-resolve-reject",
		code             = u16(DIAG_X_LINT_NO_USELESS_PROMISE_RESOLVE_REJECT),
		domain           = .JS,
		category         = .Suspicious,
		default_severity = .Warning,
		fixable          = .None,
		summary          = "disallow returning Promise.resolve() or Promise.reject() inside async functions",
	},

	// Suppression Meta (12998..=12999).
	.Lint_Unknown_Suppression = {
		id               = .Lint_Unknown_Suppression,
		name             = "lint/unknown-suppression",
		code             = u16(DIAG_X_LINT_UNKNOWN_SUPPRESSION),
		domain           = .Meta,
		category         = .Meta,
		default_severity = .Warning,
		fixable          = .Suggestion,
		summary          = "disallow unknown rule names in suppression directives",
	},
	.Lint_Unused_Suppression = {
		id               = .Lint_Unused_Suppression,
		name             = "lint/unused-suppression",
		code             = u16(DIAG_X_LINT_UNUSED_SUPPRESSION),
		domain           = .Meta,
		category         = .Meta,
		default_severity = .Warning,
		fixable          = .Safe,
		summary          = "disallow suppression directives that do not suppress any diagnostic",
	},

	// Performance (13001..=13005): all Warning.
	.Perf_No_Await_In_Loop = {
		id               = .Perf_No_Await_In_Loop,
		name             = "perf/no-await-in-loop",
		code             = u16(DIAG_X_LINT_PERF_NO_AWAIT_IN_LOOP),
		domain           = .JS,
		category         = .Perf,
		default_severity = .Warning,
		fixable          = .None,
		summary          = "disallow await inside loops where Promise.all may batch work",
	},
	.Perf_No_Accumulating_Spread = {
		id               = .Perf_No_Accumulating_Spread,
		name             = "perf/no-accumulating-spread",
		code             = u16(DIAG_X_LINT_PERF_NO_ACCUMULATING_SPREAD),
		domain           = .JS,
		category         = .Perf,
		default_severity = .Warning,
		fixable          = .None,
		summary          = "disallow quadratic spread accumulation inside reduce or loops",
	},
	.Perf_No_Regex_In_Loop = {
		id               = .Perf_No_Regex_In_Loop,
		name             = "perf/no-regex-in-loop",
		code             = u16(DIAG_X_LINT_PERF_NO_REGEX_IN_LOOP),
		domain           = .JS,
		category         = .Perf,
		default_severity = .Warning,
		fixable          = .None,
		summary          = "disallow constructing new RegExp() inside loops",
	},
	.Perf_No_Delete = {
		id               = .Perf_No_Delete,
		name             = "perf/no-delete",
		code             = u16(DIAG_X_LINT_PERF_NO_DELETE),
		domain           = .JS,
		category         = .Perf,
		default_severity = .Warning,
		fixable          = .Suggestion,
		summary          = "disallow delete operator on object properties (deoptimizes hidden classes)",
	},
	.Perf_No_Sync_Fs_In_Async = {
		id               = .Perf_No_Sync_Fs_In_Async,
		name             = "perf/no-sync-fs-in-async",
		code             = u16(DIAG_X_LINT_PERF_NO_SYNC_FS_IN_ASYNC),
		domain           = .JS,
		category         = .Perf,
		default_severity = .Warning,
		fixable          = .None,
		summary          = "disallow synchronous fs.*Sync calls inside async functions",
	},

	// Complexity (13501..=13502): Warning (2-tier auto-escalation to Error when not explicitly overridden).
	.Complexity_Max_Cognitive = {
		id               = .Complexity_Max_Cognitive,
		name             = "complexity/max-cognitive",
		code             = u16(DIAG_X_LINT_COMPLEXITY_MAX_COGNITIVE),
		domain           = .JS,
		category         = .Complexity,
		default_severity = .Warning,
		fixable          = .None,
		summary          = "enforce maximum cognitive complexity per function",
	},
	.Complexity_Max_Nesting = {
		id               = .Complexity_Max_Nesting,
		name             = "complexity/max-nesting",
		code             = u16(DIAG_X_LINT_COMPLEXITY_MAX_NESTING),
		domain           = .JS,
		category         = .Complexity,
		default_severity = .Warning,
		fixable          = .None,
		summary          = "enforce maximum control-flow nesting depth per function",
	},

	// Web (14001..=14608).
	.Html_Require_Img_Alt = {
		id               = .Html_Require_Img_Alt,
		name             = "html/require-img-alt",
		code             = u16(DIAG_X_LINT_HTML_REQUIRE_IMG_ALT),
		domain           = .Web,
		category         = .Web,
		default_severity = .Warning,
		fixable          = .None,
		summary          = "require alt attribute on img elements",
	},
	.Html_No_Duplicate_Id = {
		id               = .Html_No_Duplicate_Id,
		name             = "html/no-duplicate-id",
		code             = u16(DIAG_X_LINT_HTML_NO_DUPLICATE_ID),
		domain           = .Web,
		category         = .Web,
		default_severity = .Error,
		fixable          = .None,
		summary          = "disallow duplicate id attribute values in HTML documents",
	},
	.Css_No_Duplicate_Declarations = {
		id               = .Css_No_Duplicate_Declarations,
		name             = "css/no-duplicate-declarations",
		code             = u16(DIAG_X_LINT_CSS_NO_DUPLICATE_DECLARATIONS),
		domain           = .Web,
		category         = .Web,
		default_severity = .Warning,
		fixable          = .None,
		summary          = "disallow duplicate CSS property declarations in the same block",
	},
	.Css_No_Empty_Block = {
		id               = .Css_No_Empty_Block,
		name             = "css/no-empty-block",
		code             = u16(DIAG_X_LINT_CSS_NO_EMPTY_BLOCK),
		domain           = .Web,
		category         = .Web,
		default_severity = .Warning,
		fixable          = .Safe,
		summary          = "disallow empty CSS rule blocks",
	},
	.Css_No_Unknown_Property = {
		id               = .Css_No_Unknown_Property,
		name             = "css/no-unknown-property",
		code             = u16(DIAG_X_LINT_CSS_NO_UNKNOWN_PROPERTY),
		domain           = .Web,
		category         = .Web,
		default_severity = .Warning,
		fixable          = .None,
		summary          = "disallow unknown CSS property names",
	},
	.Svelte_Require_Each_Key = {
		id               = .Svelte_Require_Each_Key,
		name             = "svelte/require-each-key",
		code             = u16(DIAG_X_LINT_SVELTE_REQUIRE_EACH_KEY),
		domain           = .Web,
		category         = .Web,
		default_severity = .Warning,
		fixable          = .None,
		summary          = "require key expression in Svelte {#each} blocks",
	},
	.Svelte_No_State_Mutated_In_Derived = {
		id               = .Svelte_No_State_Mutated_In_Derived,
		name             = "svelte/no-state-mutated-in-derived",
		code             = u16(DIAG_X_LINT_SVELTE_NO_STATE_MUTATED_IN_DERIVED),
		domain           = .Web,
		category         = .Web,
		default_severity = .Error,
		fixable          = .None,
		summary          = "disallow mutating $state variables inside $derived computations",
	},
	.Svelte_No_Debug_Tag = {
		id               = .Svelte_No_Debug_Tag,
		name             = "svelte/no-debug-tag",
		code             = u16(DIAG_X_LINT_SVELTE_NO_DEBUG_TAG),
		domain           = .Web,
		category         = .Web,
		default_severity = .Warning,
		fixable          = .Safe,
		summary          = "disallow {@debug} tags in Svelte templates",
	},
	.Svelte_No_Class_Directive = {
		id               = .Svelte_No_Class_Directive,
		name             = "svelte/no-class-directive",
		code             = u16(DIAG_X_LINT_SVELTE_NO_CLASS_DIRECTIVE),
		domain           = .Web,
		category         = .Web,
		default_severity = .Warning,
		fixable          = .None,
		summary          = "disallow deprecated class: directive in favor of class object/array syntax",
	},
	.Svelte_No_Use_Action = {
		id               = .Svelte_No_Use_Action,
		name             = "svelte/no-use-action",
		code             = u16(DIAG_X_LINT_SVELTE_NO_USE_ACTION),
		domain           = .Web,
		category         = .Web,
		default_severity = .Warning,
		fixable          = .None,
		summary          = "disallow deprecated use:action directive in favor of {@attach}",
	},
	.Svelte_No_Legacy_Context = {
		id               = .Svelte_No_Legacy_Context,
		name             = "svelte/no-legacy-context",
		code             = u16(DIAG_X_LINT_SVELTE_NO_LEGACY_CONTEXT),
		domain           = .Web,
		category         = .Web,
		default_severity = .Warning,
		fixable          = .None,
		summary          = "disallow legacy getContext/setContext/hasContext imports from svelte in favor of createContext",
	},
	.Svelte_No_Document_Query = {
		id               = .Svelte_No_Document_Query,
		name             = "svelte/no-document-query",
		code             = u16(DIAG_X_LINT_SVELTE_NO_DOCUMENT_QUERY),
		domain           = .Web,
		category         = .Web,
		default_severity = .Warning,
		fixable          = .None,
		summary          = "disallow direct document DOM queries inside Svelte components",
	},
	.Svelte_No_Const_Tag = {
		id               = .Svelte_No_Const_Tag,
		name             = "svelte/no-const-tag",
		code             = u16(DIAG_X_LINT_SVELTE_NO_CONST_TAG),
		domain           = .Web,
		category         = .Web,
		default_severity = .Warning,
		fixable          = .None,
		summary          = "disallow legacy {@const} tags in favor of {const} or {let ... = $derived(...)}",
	},
	.Svelte_No_Reactive_Template_Const = {
		id               = .Svelte_No_Reactive_Template_Const,
		name             = "svelte/no-reactive-template-const",
		code             = u16(DIAG_X_LINT_SVELTE_NO_REACTIVE_TEMPLATE_CONST),
		domain           = .Web,
		category         = .Web,
		default_severity = .Error,
		fixable          = .None,
		summary          = "disallow $derived or $state runes inside template {const} declarations",
	},
	.Svelte_Require_Rune_In_Template_Let = {
		id               = .Svelte_Require_Rune_In_Template_Let,
		name             = "svelte/require-rune-in-template-let",
		code             = u16(DIAG_X_LINT_SVELTE_REQUIRE_RUNE_IN_TEMPLATE_LET),
		domain           = .Web,
		category         = .Web,
		default_severity = .Error,
		fixable          = .None,
		summary          = "require template {let} declarations to initialize with $derived or $state runes",
	},
	.Svelte_No_Event_Directive = {
		id               = .Svelte_No_Event_Directive,
		name             = "svelte/no-event-directive",
		code             = u16(DIAG_X_LINT_SVELTE_NO_EVENT_DIRECTIVE),
		domain           = .Web,
		category         = .Web,
		default_severity = .Warning,
		fixable          = .None,
		summary          = "disallow deprecated on: event directives in favor of event attributes",
	},
	.Svelte_No_Let_Directive = {
		id               = .Svelte_No_Let_Directive,
		name             = "svelte/no-let-directive",
		code             = u16(DIAG_X_LINT_SVELTE_NO_LET_DIRECTIVE),
		domain           = .Web,
		category         = .Web,
		default_severity = .Warning,
		fixable          = .None,
		summary          = "disallow deprecated let: slot directives in favor of snippet parameters",
	},
	.Svelte_No_Script_Context_Module = {
		id               = .Svelte_No_Script_Context_Module,
		name             = "svelte/no-script-context-module",
		code             = u16(DIAG_X_LINT_SVELTE_NO_SCRIPT_CONTEXT_MODULE),
		domain           = .Web,
		category         = .Web,
		default_severity = .Warning,
		fixable          = .Safe,
		summary          = "disallow deprecated <script context=\"module\"> in favor of <script module>",
	},
	.Svelte_No_Legacy_Slots = {
		id               = .Svelte_No_Legacy_Slots,
		name             = "svelte/no-legacy-slots",
		code             = u16(DIAG_X_LINT_SVELTE_NO_LEGACY_SLOTS),
		domain           = .Web,
		category         = .Web,
		default_severity = .Warning,
		fixable          = .None,
		summary          = "disallow legacy <slot>, slot=\"...\", <svelte:fragment>, and $$slots in favor of snippets",
	},
	.Svelte_No_Svelte_Component = {
		id               = .Svelte_No_Svelte_Component,
		name             = "svelte/no-svelte-component",
		code             = u16(DIAG_X_LINT_SVELTE_NO_SVELTE_COMPONENT),
		domain           = .Web,
		category         = .Web,
		default_severity = .Warning,
		fixable          = .None,
		summary          = "disallow deprecated <svelte:component> in favor of dynamic component tags",
	},
	.Svelte_No_Svelte_Self = {
		id               = .Svelte_No_Svelte_Self,
		name             = "svelte/no-svelte-self",
		code             = u16(DIAG_X_LINT_SVELTE_NO_SVELTE_SELF),
		domain           = .Web,
		category         = .Web,
		default_severity = .Warning,
		fixable          = .None,
		summary          = "disallow deprecated <svelte:self> in favor of self-importing the component",
	},
	.Svelte_No_Legacy_Options = {
		id               = .Svelte_No_Legacy_Options,
		name             = "svelte/no-legacy-options",
		code             = u16(DIAG_X_LINT_SVELTE_NO_LEGACY_OPTIONS),
		domain           = .Web,
		category         = .Web,
		default_severity = .Warning,
		fixable          = .None,
		summary          = "disallow deprecated accessors, immutable, and runes={false} in <svelte:options>",
	},
	.Astro_No_Unused_Define_Vars = {
		id               = .Astro_No_Unused_Define_Vars,
		name             = "astro/no-unused-define-vars",
		code             = u16(DIAG_X_LINT_ASTRO_NO_UNUSED_DEFINE_VARS),
		domain           = .Web,
		category         = .Web,
		default_severity = .Warning,
		fixable          = .None,
		summary          = "disallow unused variables passed via Astro define:vars",
	},
	.Astro_No_Non_Serializable_Client_Prop = {
		id               = .Astro_No_Non_Serializable_Client_Prop,
		name             = "astro/no-non-serializable-client-prop",
		code             = u16(DIAG_X_LINT_ASTRO_NO_NON_SERIALIZABLE_CLIENT_PROP),
		domain           = .Web,
		category         = .Web,
		default_severity = .Error,
		fixable          = .None,
		summary          = "disallow non-serializable props on Astro client:* island components",
	},
	.Astro_No_Deprecated_Astro_Glob = {
		id               = .Astro_No_Deprecated_Astro_Glob,
		name             = "astro/no-deprecated-astro-glob",
		code             = u16(DIAG_X_LINT_ASTRO_NO_DEPRECATED_ASTRO_GLOB),
		domain           = .Web,
		category         = .Web,
		default_severity = .Warning,
		fixable          = .None,
		summary          = "disallow removed Astro.glob() in favor of import.meta.glob() or Content Layer glob()",
	},
	.Astro_No_Deprecated_View_Transitions = {
		id               = .Astro_No_Deprecated_View_Transitions,
		name             = "astro/no-deprecated-view-transitions",
		code             = u16(DIAG_X_LINT_ASTRO_NO_DEPRECATED_VIEW_TRANSITIONS),
		domain           = .Web,
		category         = .Web,
		default_severity = .Warning,
		fixable          = .Safe,
		summary          = "disallow deprecated ViewTransitions import from astro:transitions in favor of ClientRouter",
	},
	.Astro_No_Deprecated_Zod_Import = {
		id               = .Astro_No_Deprecated_Zod_Import,
		name             = "astro/no-deprecated-zod-import",
		code             = u16(DIAG_X_LINT_ASTRO_NO_DEPRECATED_ZOD_IMPORT),
		domain           = .Web,
		category         = .Web,
		default_severity = .Warning,
		fixable          = .Safe,
		summary          = "disallow deprecated z import from astro:content or astro:schema in favor of astro/zod",
	},
	.Astro_No_Deprecated_Entry_Render = {
		id               = .Astro_No_Deprecated_Entry_Render,
		name             = "astro/no-deprecated-entry-render",
		code             = u16(DIAG_X_LINT_ASTRO_NO_DEPRECATED_ENTRY_RENDER),
		domain           = .Web,
		category         = .Web,
		default_severity = .Warning,
		fixable          = .None,
		summary          = "disallow removed entry.render() in favor of render(entry) from astro:content",
	},
	.Astro_No_Set_Html_Directive = {
		id               = .Astro_No_Set_Html_Directive,
		name             = "astro/no-set-html-directive",
		code             = u16(DIAG_X_LINT_ASTRO_NO_SET_HTML_DIRECTIVE),
		domain           = .Web,
		category         = .Web,
		default_severity = .Error,
		fixable          = .None,
		summary          = "disallow set:html directive in Astro templates to prevent XSS",
	},
	.Astro_No_Conflict_Set_Directives = {
		id               = .Astro_No_Conflict_Set_Directives,
		name             = "astro/no-conflict-set-directives",
		code             = u16(DIAG_X_LINT_ASTRO_NO_CONFLICT_SET_DIRECTIVES),
		domain           = .Web,
		category         = .Web,
		default_severity = .Error,
		fixable          = .None,
		summary          = "disallow conflicting set:html and set:text directives or children on tags using set:*",
	},

	// React (14801..=14814).
	.React_Rules_Of_Hooks = {
		id               = .React_Rules_Of_Hooks,
		name             = "react/rules-of-hooks",
		code             = u16(DIAG_X_LINT_REACT_RULES_OF_HOOKS),
		domain           = .Web,
		category         = .Web,
		default_severity = .Error,
		fixable          = .None,
		summary          = "enforce Rules of Hooks (top-level in components/hooks; React 19 use() disallowed in try/catch)",
	},
	.React_Jsx_Key = {
		id               = .React_Jsx_Key,
		name             = "react/jsx-key",
		code             = u16(DIAG_X_LINT_REACT_JSX_KEY),
		domain           = .Web,
		category         = .Web,
		default_severity = .Error,
		fixable          = .None,
		summary          = "require unique key props on JSX elements in iterators, arrays, and sibling lists",
	},
	.React_Jsx_No_Duplicate_Props = {
		id               = .React_Jsx_No_Duplicate_Props,
		name             = "react/jsx-no-duplicate-props",
		code             = u16(DIAG_X_LINT_REACT_JSX_NO_DUPLICATE_PROPS),
		domain           = .Web,
		category         = .Web,
		default_severity = .Error,
		fixable          = .None,
		summary          = "disallow duplicate prop names on the same JSX element",
	},
	.React_No_Nested_Component_Definitions = {
		id               = .React_No_Nested_Component_Definitions,
		name             = "react/no-nested-component-definitions",
		code             = u16(DIAG_X_LINT_REACT_NO_NESTED_COMPONENT_DEFINITIONS),
		domain           = .Web,
		category         = .Web,
		default_severity = .Error,
		fixable          = .None,
		summary          = "disallow defining React components inside other components or custom hooks",
	},
	.React_No_Danger_With_Children = {
		id               = .React_No_Danger_With_Children,
		name             = "react/no-danger-with-children",
		code             = u16(DIAG_X_LINT_REACT_NO_DANGER_WITH_CHILDREN),
		domain           = .Web,
		category         = .Web,
		default_severity = .Error,
		fixable          = .None,
		summary          = "disallow combining dangerouslySetInnerHTML with children on a JSX element",
	},
	.React_Void_Dom_Elements_No_Children = {
		id               = .React_Void_Dom_Elements_No_Children,
		name             = "react/void-dom-elements-no-children",
		code             = u16(DIAG_X_LINT_REACT_VOID_DOM_ELEMENTS_NO_CHILDREN),
		domain           = .Web,
		category         = .Web,
		default_severity = .Error,
		fixable          = .None,
		summary          = "disallow children or dangerouslySetInnerHTML on HTML void elements",
	},
	.React_No_Set_State_In_Render = {
		id               = .React_No_Set_State_In_Render,
		name             = "react/no-set-state-in-render",
		code             = u16(DIAG_X_LINT_REACT_NO_SET_STATE_IN_RENDER),
		domain           = .Web,
		category         = .Web,
		default_severity = .Error,
		fixable          = .None,
		summary          = "disallow unconditional setState or dispatch calls directly during render",
	},
	.React_Exhaustive_Deps = {
		id               = .React_Exhaustive_Deps,
		name             = "react/exhaustive-deps",
		code             = u16(DIAG_X_LINT_REACT_EXHAUSTIVE_DEPS),
		domain           = .Web,
		category         = .Web,
		default_severity = .Warning,
		fixable          = .None,
		summary          = "enforce complete and valid dependency arrays in React effect, memo, and callback hooks",
	},
	.React_No_Set_State_In_Effect = {
		id               = .React_No_Set_State_In_Effect,
		name             = "react/no-set-state-in-effect",
		code             = u16(DIAG_X_LINT_REACT_NO_SET_STATE_IN_EFFECT),
		domain           = .Web,
		category         = .Web,
		default_severity = .Warning,
		fixable          = .None,
		summary          = "disallow synchronous setState or dispatch calls directly in useEffect bodies",
	},
	.React_No_Refs_During_Render = {
		id               = .React_No_Refs_During_Render,
		name             = "react/no-refs-during-render",
		code             = u16(DIAG_X_LINT_REACT_NO_REFS_DURING_RENDER),
		domain           = .Web,
		category         = .Web,
		default_severity = .Warning,
		fixable          = .None,
		summary          = "disallow reading or writing ref.current synchronously during render (allows lazy init)",
	},
	.React_No_Leaked_Conditional_Rendering = {
		id               = .React_No_Leaked_Conditional_Rendering,
		name             = "react/no-leaked-conditional-rendering",
		code             = u16(DIAG_X_LINT_REACT_NO_LEAKED_CONDITIONAL_RENDERING),
		domain           = .Type_Aware,
		category         = .Type_Aware,
		default_severity = .Warning,
		fixable          = .Suggestion,
		summary          = "disallow potentially falsy numeric/bigint/NaN left operands in JSX && expressions",
	},
	.React_No_Array_Index_Key = {
		id               = .React_No_Array_Index_Key,
		name             = "react/no-array-index-key",
		code             = u16(DIAG_X_LINT_REACT_NO_ARRAY_INDEX_KEY),
		domain           = .Web,
		category         = .Web,
		default_severity = .Warning,
		fixable          = .None,
		summary          = "disallow using bare array iterator index parameters as JSX key props",
	},
	.React_No_Unstable_Default_Props = {
		id               = .React_No_Unstable_Default_Props,
		name             = "react/no-unstable-default-props",
		code             = u16(DIAG_X_LINT_REACT_NO_UNSTABLE_DEFAULT_PROPS),
		domain           = .Web,
		category         = .Web,
		default_severity = .Warning,
		fixable          = .None,
		summary          = "disallow unstable object, array, function, or class defaults in component prop destructuring",
	},
	.React_No_Children_Prop = {
		id               = .React_No_Children_Prop,
		name             = "react/no-children-prop",
		code             = u16(DIAG_X_LINT_REACT_NO_CHILDREN_PROP),
		domain           = .Web,
		category         = .Web,
		default_severity = .Warning,
		fixable          = .None,
		summary          = "disallow passing children as a JSX prop instead of nesting JSX children",
	},

	// Type-Aware (15001..=15008).
	.Ts_No_Floating_Promises = {
		id               = .Ts_No_Floating_Promises,
		name             = "ts/no-floating-promises",
		code             = u16(DIAG_X_LINT_TS_NO_FLOATING_PROMISES),
		domain           = .Type_Aware,
		category         = .Type_Aware,
		default_severity = .Error,
		fixable          = .Suggestion,
		summary          = "require Promise-like statements to be awaited, returned, or handled",
	},
	.Ts_No_Misused_Promises = {
		id               = .Ts_No_Misused_Promises,
		name             = "ts/no-misused-promises",
		code             = u16(DIAG_X_LINT_TS_NO_MISUSED_PROMISES),
		domain           = .Type_Aware,
		category         = .Type_Aware,
		default_severity = .Error,
		fixable          = .None,
		summary          = "disallow Promises in conditional checks or void-returning callbacks",
	},
	.Ts_Await_Thenable = {
		id               = .Ts_Await_Thenable,
		name             = "ts/await-thenable",
		code             = u16(DIAG_X_LINT_TS_AWAIT_THENABLE),
		domain           = .Type_Aware,
		category         = .Type_Aware,
		default_severity = .Error,
		fixable          = .Suggestion,
		summary          = "disallow awaiting a value that is not a Thenable",
	},
	.Ts_No_Unnecessary_Condition = {
		id               = .Ts_No_Unnecessary_Condition,
		name             = "ts/no-unnecessary-condition",
		code             = u16(DIAG_X_LINT_TS_NO_UNNECESSARY_CONDITION),
		domain           = .Type_Aware,
		category         = .Type_Aware,
		default_severity = .Warning,
		fixable          = .None,
		summary          = "disallow conditionals where types are always truthy or always falsy",
	},
	.Ts_Switch_Exhaustiveness = {
		id               = .Ts_Switch_Exhaustiveness,
		name             = "ts/switch-exhaustiveness",
		code             = u16(DIAG_X_LINT_TS_SWITCH_EXHAUSTIVENESS),
		domain           = .Type_Aware,
		category         = .Type_Aware,
		default_severity = .Error,
		fixable          = .None,
		summary          = "require switch statements over union types to be exhaustive",
	},
	.Ts_No_Base_To_String = {
		id               = .Ts_No_Base_To_String,
		name             = "ts/no-base-to-string",
		code             = u16(DIAG_X_LINT_TS_NO_BASE_TO_STRING),
		domain           = .Type_Aware,
		category         = .Type_Aware,
		default_severity = .Error,
		fixable          = .None,
		summary          = "disallow stringifying objects that evaluate to [object Object]",
	},
	.Ts_Return_Await = {
		id               = .Ts_Return_Await,
		name             = "ts/return-await",
		code             = u16(DIAG_X_LINT_TS_RETURN_AWAIT),
		domain           = .Type_Aware,
		category         = .Type_Aware,
		default_severity = .Warning,
		fixable          = .Safe,
		summary          = "enforce consistent return await (safe outside try; suggestion in try/catch)",
	},
	.Ts_No_Unnecessary_Type_Assertion = {
		id               = .Ts_No_Unnecessary_Type_Assertion,
		name             = "ts/no-unnecessary-type-assertion",
		code             = u16(DIAG_X_LINT_TS_NO_UNNECESSARY_TYPE_ASSERTION),
		domain           = .Type_Aware,
		category         = .Type_Aware,
		default_severity = .Warning,
		fixable          = .Safe,
		summary          = "disallow type assertions that do not change the expression type",
	},

	// Typos (16001).
	.Typos_No_Misspelling = {
		id               = .Typos_No_Misspelling,
		name             = "typos/no-misspelling",
		code             = u16(DIAG_X_LINT_TYPOS_NO_MISSPELLING),
		domain           = .Typos,
		category         = .Typos,
		default_severity = .Warning,
		fixable          = .Suggestion,
		summary          = "flag common misspellings in identifiers, strings, and comments",
	},

	// Unused / Knip (17001..=17008).
	.Unused_Files = {
		id               = .Unused_Files,
		name             = "unused/files",
		code             = u16(DIAG_X_LINT_UNUSED_FILES),
		domain           = .Unused,
		category         = .Unused,
		default_severity = .Warning,
		fixable          = .None,
		summary          = "report source files unreachable from project entry points",
	},
	.Unused_Exports = {
		id               = .Unused_Exports,
		name             = "unused/exports",
		code             = u16(DIAG_X_LINT_UNUSED_EXPORTS),
		domain           = .Unused,
		category         = .Unused,
		default_severity = .Warning,
		fixable          = .None,
		summary          = "report exported runtime symbols never imported by other modules",
	},
	.Unused_Types = {
		id               = .Unused_Types,
		name             = "unused/types",
		code             = u16(DIAG_X_LINT_UNUSED_TYPES),
		domain           = .Unused,
		category         = .Unused,
		default_severity = .Warning,
		fixable          = .None,
		summary          = "report exported types and interfaces never referenced externally",
	},
	.Unused_Dependencies = {
		id               = .Unused_Dependencies,
		name             = "unused/dependencies",
		code             = u16(DIAG_X_LINT_UNUSED_DEPENDENCIES),
		domain           = .Unused,
		category         = .Unused,
		default_severity = .Warning,
		fixable          = .None,
		summary          = "report package.json dependencies never imported in source",
	},
	.Unused_Unlisted_Dependencies = {
		id               = .Unused_Unlisted_Dependencies,
		name             = "unused/unlisted-dependencies",
		code             = u16(DIAG_X_LINT_UNUSED_UNLISTED_DEPENDENCIES),
		domain           = .Unused,
		category         = .Unused,
		default_severity = .Error,
		fixable          = .None,
		summary          = "report imported packages missing from package.json dependencies",
	},
	.Unused_Binaries = {
		id               = .Unused_Binaries,
		name             = "unused/binaries",
		code             = u16(DIAG_X_LINT_UNUSED_BINARIES),
		domain           = .Unused,
		category         = .Unused,
		default_severity = .Warning,
		fixable          = .None,
		summary          = "report unlisted CLI binaries invoked in package.json scripts",
	},
	.Unused_Duplicate_Exports = {
		id               = .Unused_Duplicate_Exports,
		name             = "unused/duplicate-exports",
		code             = u16(DIAG_X_LINT_UNUSED_DUPLICATE_EXPORTS),
		domain           = .Unused,
		category         = .Unused,
		default_severity = .Warning,
		fixable          = .None,
		summary          = "report symbols exported multiple times from the same module",
	},
	.Unused_Unresolved_Imports = {
		id               = .Unused_Unresolved_Imports,
		name             = "unused/unresolved-imports",
		code             = u16(DIAG_X_LINT_UNUSED_UNRESOLVED_IMPORTS),
		domain           = .Unused,
		category         = .Unused,
		default_severity = .Error,
		fixable          = .None,
		summary          = "report module import specifiers that cannot be resolved",
	},

	// Architecture Guardrails (17501..=17502).
	.Arch_No_Cycles = {
		id               = .Arch_No_Cycles,
		name             = "arch/no-cycles",
		code             = u16(DIAG_X_LINT_ARCH_NO_CYCLES),
		domain           = .Arch,
		category         = .Arch,
		default_severity = .Error,
		fixable          = .None,
		summary          = "disallow circular runtime module dependencies",
	},
	.Arch_No_Boundary_Violation = {
		id               = .Arch_No_Boundary_Violation,
		name             = "arch/no-boundary-violation",
		code             = u16(DIAG_X_LINT_ARCH_NO_BOUNDARY_VIOLATION),
		domain           = .Arch,
		category         = .Arch,
		default_severity = .Error,
		fixable          = .None,
		summary          = "enforce declarative [[boundaries]] module import rules",
	},
}

// Look up a built-in rule by canonical kebab/scoped name.
@(require_results)
find_rule_by_name :: proc "contextless" (name: string) -> (Rule_Id, bool) {
	n := len(name)
	if n == 0 {
		return Rule_Id(0), false
	}
	b0 := name[0]
	for id in Rule_Id {
		cand := ALL_RULES[id].name
		if len(cand) == n && cand[0] == b0 && cand == name {
			return id, true
		}
	}
	return Rule_Id(0), false
}

// Look up a built-in rule by numeric diagnostic code.
@(require_results)
find_rule_by_code :: proc "contextless" (code: u16) -> (Rule_Id, bool) {
	if code < LINT_CODE_MIN || code > u16(DIAG_X_LINT_ARCH_NO_BOUNDARY_VIOLATION) {
		return Rule_Id(0), false
	}
	for id in Rule_Id {
		if ALL_RULES[id].code == code {
			return id, true
		}
	}
	return Rule_Id(0), false
}

// Return true iff code is within the lint diagnostic range 10001..=18999.
@(require_results)
is_lint_code :: #force_inline proc "contextless" (code: u16) -> bool {
	return code >= LINT_CODE_MIN && code <= LINT_CODE_MAX
}

// Return true iff code is within the plugin user-emit diagnostic range 18001..=18999.
@(require_results)
is_plugin_code :: #force_inline proc "contextless" (code: u16) -> bool {
	return code >= PLUGIN_CODE_MIN && code <= PLUGIN_CODE_MAX
}

// Return true iff pattern is a valid exact rule name, "*", supported domain glob, or "plugin/<id>".
@(require_results)
is_valid_rule_pattern :: proc "contextless" (pattern: string) -> bool {
	if len(pattern) == 0 {
		return false
	}
	if pattern == "*" {
		return true
	}
	if _, ok := find_rule_by_name(pattern); ok {
		return true
	}
	switch pattern {
	case "security/*",
	     "ts/*",
	     "html/*",
	     "css/*",
	     "svelte/*",
	     "astro/*",
	     "react/*",
	     "perf/*",
	     "complexity/*",
	     "unused/*",
	     "arch/*",
	     "typos/*",
	     "lint/*",
	     "plugin/*":
		return true
	}
	if str_has_prefix(pattern, "plugin/") && len(pattern) > len("plugin/") {
		rest := pattern[len("plugin/"):]
		for i in 0 ..< len(rest) {
			c := rest[i]
			valid :=
				(c >= 'a' && c <= 'z') ||
				(c >= 'A' && c <= 'Z') ||
				(c >= '0' && c <= '9') ||
				c == '-' ||
				c == '_' ||
				c == '/'
			if !valid {
				return false
			}
		}
		return true
	}
	return false
}

// Return true iff a diagnostic matches a validated rule pattern (empty pattern matches all lint codes).
@(require_results)
diag_matches_pattern :: proc "contextless" (d: ^diag.Diagnostic, pattern: string) -> bool {
	if d == nil {
		return false
	}
	raw := u16(d.code)
	if !is_lint_code(raw) {
		return false
	}
	if len(pattern) == 0 || pattern == "*" {
		return true
	}
	if id, ok := find_rule_by_code(raw); ok {
		return rule_name_matches_pattern(ALL_RULES[id].name, pattern)
	}
	if is_plugin_code(raw) {
		if pattern == "plugin/*" {
			return true
		}
		if str_has_prefix(pattern, "plugin/") {
			if d.tag == pattern {
				return true
			}
			if len(d.tag) > 0 && d.tag == pattern[len("plugin/"):] {
				return true
			}
		}
	}
	return false
}

// Return true iff a canonical rule name matches an exact rule name, "*", or "<domain>/*" glob.
@(require_results)
rule_name_matches_pattern :: proc "contextless" (rule_name, pattern: string) -> bool {
	if pattern == "*" || rule_name == pattern {
		return true
	}
	if len(pattern) >= 2 && pattern[len(pattern) - 1] == '*' && pattern[len(pattern) - 2] == '/' {
		prefix := pattern[:len(pattern) - 1]
		return str_has_prefix(rule_name, prefix)
	}
	return false
}

// Map a validated rule pattern to its required Lint_Domain_Mask for unused-suppression checks.
@(require_results)
pattern_required_parts :: proc "contextless" (pattern: string) -> Lint_Domain_Mask {
	if len(pattern) == 0 || pattern == "*" {
		return LINT_PARTS_ALL
	}
	if id, ok := find_rule_by_name(pattern); ok {
		return {rule_domain_part(ALL_RULES[id].domain)}
	}
	switch pattern {
	case "ts/*":
		return {.Type_Aware}
	case "react/*":
		return {.Rules, .Type_Aware}
	case "typos/*":
		return {.Typos}
	case "unused/*":
		return {.Unused}
	case "arch/*":
		return {.Arch}
	case "plugin/*":
		return {.Plugins}
	case "security/*", "perf/*", "complexity/*", "html/*", "css/*", "svelte/*", "astro/*", "lint/*":
		return {.Rules}
	}
	if str_has_prefix(pattern, "plugin/") {
		return {.Plugins}
	}
	return {.Rules}
}

// Find the closest built-in rule name within max_dist edits using zero-allocation stack DP.
@(require_results)
closest_rule_name :: proc "contextless" (input: string, max_dist: int = 2) -> (string, bool) {
	MAX_LEN :: 120
	m := len(input)
	if m == 0 || m > MAX_LEN || max_dist < 0 {
		return "", false
	}

	best_name := ""
	best_dist := max_dist + 1

	prev: [MAX_LEN + 1]u8 = ---
	curr: [MAX_LEN + 1]u8 = ---

	for id in Rule_Id {
		cand := ALL_RULES[id].name
		n := len(cand)
		if n > MAX_LEN {
			continue
		}
		diff := m - n
		if diff < 0 {
			diff = -diff
		}
		if diff >= best_dist {
			continue
		}

		for j in 0 ..= n {
			prev[j] = u8(j)
		}

		for i in 1 ..= m {
			curr[0] = u8(i)
			row_min := curr[0]
			ci := input[i - 1]
			for j in 1 ..= n {
				cost := u8(0) if ci == cand[j - 1] else u8(1)
				del_cost := prev[j] + 1
				ins_cost := curr[j - 1] + 1
				sub_cost := prev[j - 1] + cost
				v := min(del_cost, min(ins_cost, sub_cost))
				curr[j] = v
				if v < row_min {
					row_min = v
				}
			}
			if int(row_min) >= best_dist {
				curr[n] = u8(best_dist)
				break
			}
			for j in 0 ..= n {
				prev[j] = curr[j]
			}
		}

		dist := int(prev[n])
		if dist < best_dist {
			best_dist = dist
			best_name = cand
			if best_dist == 0 {
				break
			}
		}
	}

	if best_dist <= max_dist {
		return best_name, true
	}
	return "", false
}

// Validate a built-in rule name; on failure, returns the closest rule suggestion if within edit distance 2.
@(require_results)
validate_rule_name :: proc "contextless" (name: string) -> (id: Rule_Id, closest_suggestion: string, ok: bool) {
	if found_id, found := find_rule_by_name(name); found {
		return found_id, "", true
	}
	suggestion, _ := closest_rule_name(name, 2)
	return Rule_Id(0), suggestion, false
}

// Apply config/CLI severity overrides to cfg, emitting diagnostics with Levenshtein fixes for unknown patterns.
apply_rule_overrides :: proc(
	cfg: ^Rule_Config,
	entries: []Rule_Override,
	bag: ^diag.Diag_Bag = nil,
	sf: ^source.Source_File = nil,
) {
	if cfg == nil {
		return
	}
	source_id := sf.id if sf != nil else sp.SOURCE_ID_NONE
	for entry in entries {
		if entry.pattern == "*" {
			for id in Rule_Id {
				cfg.severities[id] = entry.severity
				cfg.explicit_overrides[id] = true
			}
			continue
		}
		if id, ok := find_rule_by_name(entry.pattern); ok {
			cfg.severities[id] = entry.severity
			cfg.explicit_overrides[id] = true
			continue
		}
		if is_valid_rule_pattern(entry.pattern) {
			if strings.has_suffix(entry.pattern, "/*") {
				prefix := entry.pattern[:len(entry.pattern) - 1]
				for id in Rule_Id {
					if strings.has_prefix(ALL_RULES[id].name, prefix) {
						cfg.severities[id] = entry.severity
						cfg.explicit_overrides[id] = true
					}
				}
			}
			continue
		}
		if bag != nil {
			suggestion, has_sugg := closest_rule_name(entry.pattern, 2)
			d := diag.Diagnostic{
				span      = entry.span,
				source_id = source_id,
				code      = DIAG_X_LINT_UNKNOWN_SUPPRESSION,
				severity  = .Error,
				tag       = "lint/unknown-rule",
				found     = entry.pattern,
				expected  = suggestion if has_sugg else "valid rule name or domain/*",
				hint      = "replace with closest rule name" if has_sugg else "run 'mimir lint --list-rules' to view valid rules",
			}
			if has_sugg && sp.is_valid(entry.span) {
				diag.diag_set_fix(&d, diag.Fix_Edit{span = entry.span, replacement = suggestion}, .Suggestion)
			}
			diag.bag_push(bag, d)
		}
	}
}

// Write a compact, AI-agent-friendly rule table: "code | rule | domain | default | fix | summary".
@(require_results)
write_rule_list :: proc(w: io.Writer) -> io.Error {
	if _, err := io.write_string(w, "code | rule | domain | default | fix | summary\n"); err != .None {
		return err
	}
	for id in Rule_Id {
		meta := ALL_RULES[id]
		if err := diag.code_write(w, diag.Diag_Code(meta.code)); err != .None {
			return err
		}
		if _, err := io.write_string(w, " | "); err != .None {
			return err
		}
		if _, err := io.write_string(w, meta.name); err != .None {
			return err
		}
		if _, err := io.write_string(w, " | "); err != .None {
			return err
		}
		if _, err := io.write_string(w, rule_domain_name(meta.domain)); err != .None {
			return err
		}
		if _, err := io.write_string(w, " | "); err != .None {
			return err
		}
		if _, err := io.write_string(w, rule_severity_name(meta.default_severity)); err != .None {
			return err
		}
		if _, err := io.write_string(w, " | "); err != .None {
			return err
		}
		if _, err := io.write_string(w, fix_capability_name(meta.fixable)); err != .None {
			return err
		}
		if _, err := io.write_string(w, " | "); err != .None {
			return err
		}
		if _, err := io.write_string(w, meta.summary); err != .None {
			return err
		}
		if err := io.write_byte(w, '\n'); err != .None {
			return err
		}
	}
	return .None
}

@(private = "package")
str_has_prefix :: #force_inline proc "contextless" (s, prefix: string) -> bool {
	return len(s) >= len(prefix) && s[:len(prefix)] == prefix
}

// --- Internal formatting helpers ---

@(private = "file")
rule_domain_name :: #force_inline proc "contextless" (d: Rule_Domain) -> string {
	switch d {
	case .JS:
		return "js"
	case .Web:
		return "web"
	case .Type_Aware:
		return "type-aware"
	case .Typos:
		return "typos"
	case .Unused:
		return "unused"
	case .Arch:
		return "arch"
	case .Meta:
		return "meta"
	}
	return "js"
}

@(private = "file")
rule_severity_name :: #force_inline proc "contextless" (s: Rule_Severity) -> string {
	switch s {
	case .Off:
		return "off"
	case .Warning:
		return "warn"
	case .Error:
		return "error"
	}
	return "off"
}

@(private = "file")
fix_capability_name :: #force_inline proc "contextless" (f: Fix_Capability) -> string {
	switch f {
	case .None:
		return "none"
	case .Safe:
		return "safe"
	case .Suggestion:
		return "suggestion"
	}
	return "none"
}
