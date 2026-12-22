#+vet explicit-allocators
package test_mutate

import "core:fmt"
import "core:mem"
import "core:strings"
import "mimir:arena"
import "mimir:ast"
import "mimir:regex"
import sp "mimir:span"
import "mimir:syntax"

// =============================================================================
// StrykerJS v8+ & Beyond Mutator Family Catalog (17 Canonical Families)
// =============================================================================

Mutator_Family :: enum u8 {
	Arithmetic = 0,
	Equality,
	Logical,
	Conditional,
	Boolean,
	Block,
	String,
	Array,
	Object,
	Optional_Chain,
	Method_Expr,
	Assignment,
	Update,
	Regex,
	Arrow,
	Unary,
	Bitwise,
}

Mutator_Set :: bit_set[Mutator_Family; u32]

ALL_MUTATORS :: Mutator_Set{
	.Arithmetic,
	.Equality,
	.Logical,
	.Conditional,
	.Boolean,
	.Block,
	.String,
	.Array,
	.Object,
	.Optional_Chain,
	.Method_Expr,
	.Assignment,
	.Update,
	.Regex,
	.Arrow,
	.Unary,
	.Bitwise,
}

@(rodata)
MUTATOR_FAMILY_NAMES := [Mutator_Family]string{
	.Arithmetic     = "arithmetic",
	.Equality       = "equality",
	.Logical        = "logical",
	.Conditional    = "conditional",
	.Boolean        = "boolean",
	.Block          = "block",
	.String         = "string",
	.Array          = "array",
	.Object         = "object",
	.Optional_Chain = "optional_chain",
	.Method_Expr    = "method_expr",
	.Assignment     = "assignment",
	.Update         = "update",
	.Regex          = "regex",
	.Arrow          = "arrow",
	.Unary          = "unary",
	.Bitwise        = "bitwise",
}

@(require_results)
mutator_family_name :: #force_inline proc "contextless" (f: Mutator_Family) -> string {
	return MUTATOR_FAMILY_NAMES[f]
}

// Parses a single mutator family name (ASCII case-insensitive, supports hyphens, underscores, and Stryker aliases).
@(require_results)
mutator_family_from_name :: proc "contextless" (raw: string) -> (Mutator_Family, bool) {
	if len(raw) == 0 || len(raw) > 32 {
		return .Arithmetic, false
	}
	buf: [32]u8 = ---
	for i in 0 ..< len(raw) {
		ch := raw[i]
		if ch >= 'A' && ch <= 'Z' {
			ch += 'a' - 'A'
		}
		buf[i] = ch
	}
	lower := string(buf[:len(raw)])
	switch lower {
	case "arithmetic":
		return .Arithmetic, true
	case "equality":
		return .Equality, true
	case "logical":
		return .Logical, true
	case "conditional":
		return .Conditional, true
	case "boolean":
		return .Boolean, true
	case "block":
		return .Block, true
	case "string":
		return .String, true
	case "array":
		return .Array, true
	case "object":
		return .Object, true
	case "optional_chain", "optional-chain", "optional_chaining", "optional-chaining":
		return .Optional_Chain, true
	case "method_expr", "method-expr", "method_expression", "method-expression":
		return .Method_Expr, true
	case "assignment":
		return .Assignment, true
	case "update":
		return .Update, true
	case "regex":
		return .Regex, true
	case "arrow", "arrow-function", "arrow_function":
		return .Arrow, true
	case "unary", "unary-operator", "unary_operator":
		return .Unary, true
	case "bitwise", "bitwise-operator", "bitwise_operator":
		return .Bitwise, true
	}
	return .Arithmetic, false
}

// Resolves a list of mutator names (e.g. `{"all"}`, `{"arithmetic", "equality"}`, or `{"!block"}`)
// into a `Mutator_Set`. Empty input defaults to `ALL_MUTATORS`.
// Tracks explicit initialization so negating all selected families (e.g. `{"arithmetic", "!arithmetic", "!equality"}`)
// does not resurrect unselected families, and returns `(set={}, bad_name="", ok=false)` if the final set is empty.
@(require_results)
resolve_mutator_set :: proc "contextless" (names: []string) -> (set: Mutator_Set, bad_name: string, ok: bool) {
	if len(names) == 0 {
		return ALL_MUTATORS, "", true
	}
	initialized := false
	for raw in names {
		if len(raw) == 0 {
			continue
		}
		if raw == "*" ||
		   (len(raw) == 3 &&
		    (raw[0] == 'a' || raw[0] == 'A') &&
		    (raw[1] == 'l' || raw[1] == 'L') &&
		    (raw[2] == 'l' || raw[2] == 'L')) {
			set = ALL_MUTATORS
			initialized = true
			continue
		}
		if len(raw) > 1 && (raw[0] == '!' || raw[0] == '-') {
			if fam, found := mutator_family_from_name(raw[1:]); found {
				if !initialized {
					set = ALL_MUTATORS
					initialized = true
				}
				set -= {fam}
				continue
			}
			return {}, raw, false
		}
		fam, found := mutator_family_from_name(raw)
		if !found {
			return {}, raw, false
		}
		set += {fam}
		initialized = true
	}
	if set == {} {
		return {}, "", false
	}
	return set, "", true
}

// =============================================================================
// Operator & Method Inversion Tables
// =============================================================================

Op_Replacements :: struct {
	ops:   [2]string,
	count: int,
}

// Arithmetic binary operator mutations: `+`<->`-`, `*`<->`/`, `%`->`*`, `**`->`*`.
@(require_results)
arithmetic_binary_mutations :: proc "contextless" (op: syntax.Binary_Op) -> Op_Replacements {
	#partial switch op {
	case .Addition:
		return Op_Replacements{ops = {"-", ""}, count = 1}
	case .Subtraction:
		return Op_Replacements{ops = {"+", ""}, count = 1}
	case .Multiplication:
		return Op_Replacements{ops = {"/", ""}, count = 1}
	case .Division:
		return Op_Replacements{ops = {"*", ""}, count = 1}
	case .Remainder:
		return Op_Replacements{ops = {"*", ""}, count = 1}
	case .Exponential:
		return Op_Replacements{ops = {"*", ""}, count = 1}
	}
	return {}
}

// Bitwise binary operator mutations: `&`<->`|`, `<<`<->`>>`, `>>>`->`>>`, `^`->`&`.
@(require_results)
bitwise_binary_mutations :: proc "contextless" (op: syntax.Binary_Op) -> Op_Replacements {
	#partial switch op {
	case .Bitwise_And:
		return Op_Replacements{ops = {"|", ""}, count = 1}
	case .Bitwise_Or:
		return Op_Replacements{ops = {"&", ""}, count = 1}
	case .Shift_Left:
		return Op_Replacements{ops = {">>", ""}, count = 1}
	case .Shift_Right:
		return Op_Replacements{ops = {"<<", ""}, count = 1}
	case .Shift_Right_Zero_Fill:
		return Op_Replacements{ops = {">>", ""}, count = 1}
	case .Bitwise_Xor:
		return Op_Replacements{ops = {"&", ""}, count = 1}
	}
	return {}
}

// Equality & relational operator mutations (StrykerJS v8 spec).
@(require_results)
equality_binary_mutations :: proc "contextless" (op: syntax.Binary_Op) -> Op_Replacements {
	#partial switch op {
	case .Strict_Equality:
		return Op_Replacements{ops = {"!==", ""}, count = 1}
	case .Strict_Inequality:
		return Op_Replacements{ops = {"===", ""}, count = 1}
	case .Equality:
		return Op_Replacements{ops = {"!=", ""}, count = 1}
	case .Inequality:
		return Op_Replacements{ops = {"==", ""}, count = 1}
	case .Less_Than:
		return Op_Replacements{ops = {"<=", ">="}, count = 2}
	case .Greater_Than:
		return Op_Replacements{ops = {">=", "<="}, count = 2}
	case .Less_Equal_Than:
		return Op_Replacements{ops = {"<", ">"}, count = 2}
	case .Greater_Equal_Than:
		return Op_Replacements{ops = {">", "<"}, count = 2}
	}
	return {}
}

// Logical operator mutations: `&&`<->`||`, `??`->`&&`.
@(require_results)
logical_op_mutations :: proc "contextless" (op: syntax.Logical_Op) -> Op_Replacements {
	switch op {
	case .And:
		return Op_Replacements{ops = {"||", ""}, count = 1}
	case .Or:
		return Op_Replacements{ops = {"&&", ""}, count = 1}
	case .Coalesce:
		return Op_Replacements{ops = {"&&", ""}, count = 1}
	}
	return {}
}

// Compound assignment mutations:
// `+=`<->`-=`, `*=`<->`/=`, `%=`->`*=`, `**=`->`*=`,
// `&=`<->`|=`, `<<=`<->`>>=`, `>>>=`->`>>=`, `^=`->`&=`,
// `&&=`<->`||=`, `??=`->`=`.
@(require_results)
assignment_op_mutations :: proc "contextless" (op: syntax.Assignment_Op) -> Op_Replacements {
	#partial switch op {
	case .Addition:
		return Op_Replacements{ops = {"-=", ""}, count = 1}
	case .Subtraction:
		return Op_Replacements{ops = {"+=", ""}, count = 1}
	case .Multiplication:
		return Op_Replacements{ops = {"/=", ""}, count = 1}
	case .Division:
		return Op_Replacements{ops = {"*=", ""}, count = 1}
	case .Remainder:
		return Op_Replacements{ops = {"*=", ""}, count = 1}
	case .Exponential:
		return Op_Replacements{ops = {"*=", ""}, count = 1}
	case .Bitwise_And:
		return Op_Replacements{ops = {"|=", ""}, count = 1}
	case .Bitwise_Or:
		return Op_Replacements{ops = {"&=", ""}, count = 1}
	case .Bitwise_Xor:
		return Op_Replacements{ops = {"&=", ""}, count = 1}
	case .Shift_Left:
		return Op_Replacements{ops = {">>=", ""}, count = 1}
	case .Shift_Right:
		return Op_Replacements{ops = {"<<=", ""}, count = 1}
	case .Shift_Right_Zero_Fill:
		return Op_Replacements{ops = {">>=", ""}, count = 1}
	case .Logical_And:
		return Op_Replacements{ops = {"||=", ""}, count = 1}
	case .Logical_Or:
		return Op_Replacements{ops = {"&&=", ""}, count = 1}
	case .Logical_Nullish:
		return Op_Replacements{ops = {"=", ""}, count = 1}
	}
	return {}
}

// Update operator mutations: `++`<->`--`.
@(require_results)
update_op_inverse :: proc "contextless" (op: syntax.Update_Op) -> string {
	switch op {
	case .Increment:
		return "--"
	case .Decrement:
		return "++"
	}
	return ""
}

// Safe known inverse method name pairs for `method_expr` (10 bidirectional pairs = 20 entries).
@(require_results)
method_expr_inverse :: proc "contextless" (name: string) -> (replacement: string, ok: bool) {
	switch name {
	case "startsWith":
		return "endsWith", true
	case "endsWith":
		return "startsWith", true
	case "toUpperCase":
		return "toLowerCase", true
	case "toLowerCase":
		return "toUpperCase", true
	case "toLocaleUpperCase":
		return "toLocaleLowerCase", true
	case "toLocaleLowerCase":
		return "toLocaleUpperCase", true
	case "some":
		return "every", true
	case "every":
		return "some", true
	case "min":
		return "max", true
	case "max":
		return "min", true
	case "trimStart":
		return "trimEnd", true
	case "trimEnd":
		return "trimStart", true
	case "trimLeft":
		return "trimRight", true
	case "trimRight":
		return "trimLeft", true
	case "shift":
		return "pop", true
	case "pop":
		return "shift", true
	case "indexOf":
		return "lastIndexOf", true
	case "lastIndexOf":
		return "indexOf", true
	case "padStart":
		return "padEnd", true
	case "padEnd":
		return "padStart", true
	}
	return "", false
}

// Returns true iff `obj.<name>(...)` should also be mutated to `obj` (StrykerJS v8+ passthrough catalog).
@(require_results)
method_expr_is_receiver_passthrough :: proc "contextless" (name: string) -> bool {
	switch name {
	case "filter",
	     "slice",
	     "sort",
	     "toSorted",
	     "reverse",
	     "toReversed",
	     "trim",
	     "trimStart",
	     "trimEnd",
	     "trimLeft",
	     "trimRight",
	     "substring",
	     "substr",
	     "flat":
		return true
	}
	return false
}

// =============================================================================
// Svelte 5 Rune & Astro Hard Guards
// =============================================================================

// Returns true iff `call` is a Svelte 5 rune invocation (`$state`, `$state.raw`, `$state.snapshot`,
// `$derived`, `$derived.by`, `$props`, `$bindable`, `$effect`, `$effect.pre`, `$effect.root`,
// `$inspect`, `$inspect.trace`, `$host`).
@(require_results)
is_svelte_rune_call :: proc "contextless" (call: ^ast.Call_Expr) -> bool {
	if call == nil {
		return false
	}
	return is_svelte_rune_callee(call.callee)
}

@(require_results)
is_svelte_rune_callee :: proc "contextless" (callee: ast.Expr) -> bool {
	#partial switch c in callee {
	case ^ast.Ident_Ref:
		return is_svelte_rune_root_name(c.name)
	case ^ast.Static_Member_Expr:
		if obj_id, ok := c.object.(^ast.Ident_Ref); ok {
			return is_svelte_rune_member(obj_id.name, c.property.name)
		}
		// Handle nested `$inspect(...).with(...)` or `$state.raw` chains defensively.
		if inner_call, ok := c.object.(^ast.Call_Expr); ok {
			return is_svelte_rune_call(inner_call)
		}
	case ^ast.Paren_Expr:
		return is_svelte_rune_callee(c.expression)
	}
	return false
}

@(require_results)
is_svelte_rune_root_name :: proc "contextless" (name: string) -> bool {
	switch name {
	case "$state", "$derived", "$props", "$bindable", "$effect", "$inspect", "$host":
		return true
	}
	return false
}

@(require_results)
is_svelte_rune_member :: proc "contextless" (root: string, prop: string) -> bool {
	switch root {
	case "$state":
		return prop == "raw" || prop == "snapshot" || prop == "eager"
	case "$derived":
		return prop == "by"
	case "$props":
		return prop == "id"
	case "$effect":
		return prop == "pre" || prop == "root" || prop == "tracking" || prop == "pending"
	case "$inspect":
		return prop == "trace" || prop == "with"
	}
	return false
}

// Returns true iff `name` is an Astro build/rendering directive export whose initializer
// MUST NEVER be mutated (`export const prerender`, `export const partial`).
@(require_results)
is_astro_protected_export :: proc "contextless" (name: string) -> bool {
	return name == "prerender" || name == "partial"
}

// Returns true iff `s` is a directive prologue string that must never be mutated.
@(require_results)
is_protected_directive_string :: proc "contextless" (s: string) -> bool {
	switch s {
	case "use strict", "use client", "use server", "use cache", "use asm":
		return true
	}
	return false
}

// =============================================================================
// Deep Native `mimir:regex` AST RegExp Mutator & Validator
// =============================================================================

// Cap mutants generated per single regex literal so pathological 500-char regexes stay bounded.
MAX_REGEX_MUTANTS_PER_LITERAL :: 16

@(private = "file")
_Regex_Mutate_Ctx :: struct {
	pattern:      string,
	flags_str:    string,
	parsed_flags: regex.Flags,
	orig_raw:     string,
	val_arena:    ^arena.Arena,
	out:          ^[dynamic]string,
	alloc:        mem.Allocator,
	max_ast_muts: int,
}

@(private = "file")
_regex_try_push :: proc(
	dst: ^[dynamic]string,
	val_arena: ^arena.Arena,
	cand_pattern: string,
	flags_str: string,
	parsed_flags: regex.Flags,
	orig_raw: string,
	max_total: int,
	alloc: mem.Allocator,
) {
	if len(dst^) >= max_total {
		return
	}
	eff_pat := cand_pattern if len(cand_pattern) > 0 else "(?:)"
	// Never allow leading `*` (e.g. stripping `^` from `/^*a/` -> `/*a/` block comment opener!).
	if len(eff_pat) > 0 && eff_pat[0] == '*' {
		return
	}
	arena.reset(val_arena)
	if !regex.validate_pattern(val_arena, eff_pat, parsed_flags) {
		return
	}
	b, berr := strings.builder_make(0, len(eff_pat) + len(flags_str) + 2, alloc)
	if berr != .None {
		return
	}
	_ = strings.write_byte(&b, '/')
	_ = strings.write_string(&b, eff_pat)
	_ = strings.write_byte(&b, '/')
	_ = strings.write_string(&b, flags_str)
	full := strings.to_string(b)
	if full == orig_raw {
		delete(full, alloc)
		return
	}
	for existing in dst^ {
		if existing == full {
			delete(full, alloc)
			return
		}
	}
	if _, aerr := append(dst, full); aerr != .None {
		delete(full, alloc)
	}
}

@(private = "file")
_regex_emit_replace :: proc(ctx: ^_Regex_Mutate_Ctx, span: sp.Span, repl: string) {
	if len(ctx.out^) >= ctx.max_ast_muts {
		return
	}
	if !sp.is_valid(span) || int(span.end) > len(ctx.pattern) {
		return
	}
	prefix := ctx.pattern[:span.start]
	suffix := ctx.pattern[span.end:]
	buf, err := make([]u8, len(prefix) + len(repl) + len(suffix), ctx.alloc)
	if err != .None {
		return
	}
	defer delete(buf, ctx.alloc)
	copy(buf[:len(prefix)], prefix)
	off := len(prefix)
	copy(buf[off:off + len(repl)], repl)
	off += len(repl)
	copy(buf[off:], suffix)
	_regex_try_push(ctx.out, ctx.val_arena, string(buf), ctx.flags_str, ctx.parsed_flags, ctx.orig_raw, ctx.max_ast_muts, ctx.alloc)
}

@(private = "file")
_regex_emit_insert :: proc(ctx: ^_Regex_Mutate_Ctx, offset: u32, ins: string) {
	_regex_emit_replace(ctx, sp.empty_at(offset), ins)
}

@(private = "file")
_regex_walk_enter :: proc(v: ^regex.Visitor, node: regex.Node) -> regex.Walk_Control {
	ctx := (^_Regex_Mutate_Ctx)(v.user_data)
	if len(ctx.out^) >= ctx.max_ast_muts {
		return .Stop
	}

	#partial switch n in node {
	case ^regex.Boundary_Assertion:
		switch n.kind {
		case .Start, .End:
			// Strip `^` and `$` anchors at any assertion position (guarding empty & `/*`).
			_regex_emit_replace(ctx, n.span, "")
		case .Boundary:
			// `\b` -> `\B`
			if sp.length(n.span) == 2 && int(n.span.end) <= len(ctx.pattern) && ctx.pattern[n.span.start] == '\\' {
				_regex_emit_replace(ctx, n.span, `\B`)
			}
		case .Negative_Boundary:
			// `\B` -> `\b`
			if sp.length(n.span) == 2 && int(n.span.end) <= len(ctx.pattern) && ctx.pattern[n.span.start] == '\\' {
				_regex_emit_replace(ctx, n.span, `\b`)
			}
		case .Start_Buffer, .End_Buffer, .End_Buffer_Optional_Newline:
			// Strip buffer boundary anchors (`\A`, `\z`, `\Z`).
			_regex_emit_replace(ctx, n.span, "")
		}

	case ^regex.Character_Class_Escape:
		if sp.length(n.span) == 2 && int(n.span.end) <= len(ctx.pattern) && ctx.pattern[n.span.start] == '\\' {
			switch n.kind {
			case .D:
				_regex_emit_replace(ctx, n.span, `\D`)
			case .Negative_D:
				_regex_emit_replace(ctx, n.span, `\d`)
			case .W:
				_regex_emit_replace(ctx, n.span, `\W`)
			case .Negative_W:
				_regex_emit_replace(ctx, n.span, `\w`)
			case .S:
				_regex_emit_replace(ctx, n.span, `\S`)
			case .Negative_S:
				_regex_emit_replace(ctx, n.span, `\s`)
			}
		}

	case ^regex.Character_Class:
		// Negate character class: `[a-z]` <-> `[^a-z]` (skip v-mode classes containing multi-char strings).
		if sp.length(n.span) >= 2 &&
		   int(n.span.end) <= len(ctx.pattern) &&
		   ctx.pattern[n.span.start] == '[' &&
		   ctx.pattern[n.span.end - 1] == ']' {
			if n.negative {
				if n.span.start + 1 < n.span.end && ctx.pattern[n.span.start + 1] == '^' {
					// P1-2: `/[^^]/` & `/[^^a]/` must escape the leading literal `^` (`[\^]`, `[\^a]`)
					// so stripping the negation caret does not keep the class negated!
					if n.span.start + 2 < n.span.end && ctx.pattern[n.span.start + 2] == '^' {
						_regex_emit_replace(ctx, sp.from_bounds(n.span.start + 1, n.span.start + 3), `\^`)
					} else {
						_regex_emit_replace(ctx, sp.from_bounds(n.span.start + 1, n.span.start + 2), "")
					}
				}
			} else if !n.strings {
				_regex_emit_insert(ctx, n.span.start + 1, "^")
			}
		}

	case ^regex.Look_Around_Assertion:
		// Flip positive <-> negative lookahead and lookbehind: `(?=...)`<->`(?!...)`, `(?<=...)`<->`(?<!...)`.
		if int(n.span.end) <= len(ctx.pattern) {
			switch n.kind {
			case .Lookahead:
				if n.span.start + 3 <= n.span.end && ctx.pattern[n.span.start:n.span.start + 3] == "(?=" {
					_regex_emit_replace(ctx, sp.from_bounds(n.span.start + 2, n.span.start + 3), "!")
				}
			case .Negative_Lookahead:
				if n.span.start + 3 <= n.span.end && ctx.pattern[n.span.start:n.span.start + 3] == "(?!" {
					_regex_emit_replace(ctx, sp.from_bounds(n.span.start + 2, n.span.start + 3), "=")
				}
			case .Lookbehind:
				if n.span.start + 4 <= n.span.end && ctx.pattern[n.span.start:n.span.start + 4] == "(?<=" {
					_regex_emit_replace(ctx, sp.from_bounds(n.span.start + 3, n.span.start + 4), "!")
				}
			case .Negative_Lookbehind:
				if n.span.start + 4 <= n.span.end && ctx.pattern[n.span.start:n.span.start + 4] == "(?<!" {
					_regex_emit_replace(ctx, sp.from_bounds(n.span.start + 3, n.span.start + 4), "=")
				}
			}
		}

	case ^regex.Quantifier:
		body_span := regex.term_span(n.body)
		if !sp.is_valid(body_span) || !sp.contains(n.span, body_span) || body_span.end >= n.span.end || int(n.span.end) > len(ctx.pattern) {
			return .Continue
		}
		q_span := sp.from_bounds(body_span.end, n.span.end)
		q_suffix := ctx.pattern[q_span.start:q_span.end]

		// 1. Remove quantifier (`x+`->`x`, `x*`->`x`, `x?`->`x`, `x{n,m}`->`x`, `x{n,}`->`x`, `x{n}`->`x` for n!=1).
		if !(n.min == 1 && n.max == 1) {
			_regex_emit_replace(ctx, q_span, "")
		}

		// 2. Braced range quantifiers: `x{n,m}` -> `x{n}` (when n!=1) & `x{0,m}`/`x{0,m}?` (when n>0), `x{n,}` -> `x{n}` (when n!=1).
		if len(q_suffix) >= 3 && q_suffix[0] == '{' {
			if n.max == regex.QUANTIFIER_UNBOUNDED {
				if n.min != 1 {
					buf: [32]u8 = ---
					exact_q := fmt.bprintf(buf[:], "{{%d}}", n.min)
					_regex_emit_replace(ctx, q_span, exact_q)
				}
			} else if n.min != n.max {
				if n.min != 1 {
					buf1: [32]u8 = ---
					min_q := fmt.bprintf(buf1[:], "{{%d}}", n.min)
					_regex_emit_replace(ctx, q_span, min_q)
				}
				if n.min > 0 {
					buf2: [48]u8 = ---
					zero_max_q := fmt.bprintf(buf2[:], "{{0,%d}}?" if !n.greedy else "{{0,%d}}", n.max)
					_regex_emit_replace(ctx, q_span, zero_max_q)
				}
			}
		}

		// 3. Greedy <-> Lazy toggle (`+`<->`+?`, `*`<->`*?`, `?`<->`??`, `{n,m}`<->`{n,m}?`, `{n,}`<->`{n,}?`).
		// Skip fixed exact `{n}` (`min == max`) because `{n}` and `{n}?` are semantically identical.
		if n.min != n.max {
			if n.greedy {
				_regex_emit_insert(ctx, n.span.end, "?")
			} else if n.span.end > body_span.end && ctx.pattern[n.span.end - 1] == '?' {
				_regex_emit_replace(ctx, sp.from_bounds(n.span.end - 1, n.span.end), "")
			}
		}
	}

	return .Stop if len(ctx.out^) >= ctx.max_ast_muts else .Continue
}

// Generates validated mutated regex literal strings (including `/.../flags`) from `lit` using
// Mimir's native `mimir:regex` AST parser & validator:
// 1. Character class escapes & word boundaries: `\d`<->`\D`, `\w`<->`\W`, `\s`<->`\S`, `\b`<->`\B`
// 2. Anchors: strip `^` and `$` at any assertion span (guarding empty `//` and `/*` comments)
// 3. Quantifiers: `x+`->`x`, `x*`->`x`, `x?`->`x`, `x{n,m}`->`x{n}`/`x{0,m}`/`x`, `x{n,}`->`x{n}`/`x`, `x{n}`->`x`
// 4. Greedy <-> Lazy quantifiers: `+?`<->`+`, `*?`<->`*`, `??`<->`?`, `{n,m}?`<->`{n,m}`, `{n,}?`<->`{n,}`
// 5. Character class negation: `[a-z]` <-> `[^a-z]`
// 6. Lookarounds: `(?=...)` <-> `(?!...)`, `(?<=...)` <-> `(?<!...)`
// 7. Flags: strip individual `i`, `m`, `s` flags (`/[a-z]/gi` -> `/[a-z]/g`)
// Capped at `MAX_REGEX_MUTANTS_PER_LITERAL` (16) per regex literal.
@(require_results)
generate_regex_mutations :: proc(
	lit: ^ast.RegExp_Literal,
	alloc: mem.Allocator,
) -> (
	out: [dynamic]string,
) {
	out = make([dynamic]string, 0, 8, alloc)
	if lit == nil || len(lit.raw) < 2 || lit.raw[0] != '/' {
		return out
	}

	// Split raw literal `/<pattern>/<flags>` at final `/`.
	last_slash := -1
	for i := len(lit.raw) - 1; i > 0; i -= 1 {
		if lit.raw[i] == '/' {
			last_slash = i
			break
		}
	}
	if last_slash <= 0 {
		return out
	}
	pattern := lit.raw[1:last_slash]
	flags_str := lit.raw[last_slash + 1:]

	parsed_flags, flags_ok := regex.parse_flags(flags_str)
	if !flags_ok {
		return out
	}

	parse_arena: arena.Arena
	if arena.init(&parse_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 256 * mem.Kilobyte,
		commit_size  = 16 * mem.Kilobyte,
	}) != nil {
		return out
	}
	defer arena.destroy(&parse_arena)

	val_arena: arena.Arena
	if arena.init(&val_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 256 * mem.Kilobyte,
		commit_size  = 16 * mem.Kilobyte,
	}) != nil {
		return out
	}
	defer arena.destroy(&val_arena)

	// Reserve slots for removable `i`/`m`/`s` flags so flag mutations are never starved by the cap.
	removable_flags := 0
	for i in 0 ..< len(flags_str) {
		ch := flags_str[i]
		if ch == 'i' || ch == 'm' || ch == 's' {
			removable_flags += 1
		}
	}
	max_ast_muts := max(0, MAX_REGEX_MUTANTS_PER_LITERAL - removable_flags)

	if len(pattern) > 0 && max_ast_muts > 0 {
		parse_res := regex.parse_pattern(&parse_arena, pattern, parsed_flags)
		if !parse_res.has_errors && parse_res.pattern != nil {
			mctx := _Regex_Mutate_Ctx{
				pattern      = pattern,
				flags_str    = flags_str,
				parsed_flags = parsed_flags,
				orig_raw     = lit.raw,
				val_arena    = &val_arena,
				out          = &out,
				alloc        = alloc,
				max_ast_muts = max_ast_muts,
			}
			vis := regex.Visitor{
				user_data  = &mctx,
				enter_node = _regex_walk_enter,
			}
			regex.walk_pattern(parse_res.pattern, &vis)
		}
	}

	// Category 7: Strip individual `i`, `m`, `s` flags (never strip `g`/`y`/`u`/`v`/`d`).
	if removable_flags > 0 && len(flags_str) <= 16 {
		for i in 0 ..< len(flags_str) {
			if len(out) >= MAX_REGEX_MUTANTS_PER_LITERAL {
				break
			}
			ch := flags_str[i]
			if ch != 'i' && ch != 'm' && ch != 's' {
				continue
			}
			fbuf: [16]u8 = ---
			w := 0
			for j in 0 ..< len(flags_str) {
				if j != i {
					fbuf[w] = flags_str[j]
					w += 1
				}
			}
			cand_flags_str := string(fbuf[:w])
			cand_flags, cand_ok := regex.parse_flags(cand_flags_str)
			if !cand_ok {
				continue
			}
			_regex_try_push(&out, &val_arena, pattern, cand_flags_str, cand_flags, lit.raw, MAX_REGEX_MUTANTS_PER_LITERAL, alloc)
		}
	}

	return out
}
