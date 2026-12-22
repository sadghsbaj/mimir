#+vet explicit-allocators
package test_mutate

import "core:mem"
import "core:strings"
import "mimir:arena"
import "mimir:ast"
import "mimir:regex"
import "mimir:syntax"

// =============================================================================
// StrykerJS v8+ Inspired Mutator Family Catalog (14 Families)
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
}

@(require_results)
mutator_family_name :: #force_inline proc "contextless" (f: Mutator_Family) -> string {
	return MUTATOR_FAMILY_NAMES[f]
}

// Parses a single mutator family name (ASCII case-insensitive, supports hyphens or underscores).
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
	case "optional_chain", "optional-chain", "optional_chaining":
		return .Optional_Chain, true
	case "method_expr", "method-expr", "method_expression":
		return .Method_Expr, true
	case "assignment":
		return .Assignment, true
	case "update":
		return .Update, true
	case "regex":
		return .Regex, true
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

// Compound assignment mutations: `+=`<->`-=`, `*=`<->`/=`, `&&=`<->`||=`, `??=`->`=`.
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

// Safe known inverse method name pairs for `method_expr`.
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
// RegExp Mutation & Validation (`mimir:regex`)
// =============================================================================

// Generates validated mutated regex literal strings (including `/.../flags`) from `lit`.
// Rules:
// - Flip `\d`<->`\D`, `\w`<->`\W`, `\s`<->`\S` (respecting escaped `\\`)
// - Strip leading `^` anchor
// - Strip trailing unescaped `$` anchor
// Every candidate is validated via `mimir:regex.validate_pattern`; invalid patterns are dropped.
@(require_results)
generate_regex_mutations :: proc(
	lit: ^ast.RegExp_Literal,
	alloc: mem.Allocator,
) -> (
	out: [dynamic]string,
) {
	out = make([dynamic]string, 0, 4, alloc)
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

	val_arena: arena.Arena
	if arena.init(&val_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 256 * mem.Kilobyte,
		commit_size  = 16 * mem.Kilobyte,
	}) != nil {
		return out
	}
	defer arena.destroy(&val_arena)

	try_push_pattern :: proc(
		dst: ^[dynamic]string,
		val_arena: ^arena.Arena,
		cand_pattern: string,
		flags_str: string,
		parsed_flags: regex.Flags,
		orig_raw: string,
		alloc: mem.Allocator,
	) {
		eff_pat := cand_pattern if len(cand_pattern) > 0 else "(?:)"
		// P2-1: Never allow leading `*` (e.g. stripping `^` from Annex-B `/^*a/` -> `/*a/` block comment opener!).
		if len(eff_pat) > 0 && eff_pat[0] == '*' {
			return
		}
		// Never produce an unescaped `/` that terminates the regex literal prematurely.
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

	// 1. Strip leading `^` anchor.
	if len(pattern) > 0 && pattern[0] == '^' {
		try_push_pattern(&out, &val_arena, pattern[1:], flags_str, parsed_flags, lit.raw, alloc)
	}

	// 2. Strip trailing unescaped `$` anchor.
	if len(pattern) > 0 && pattern[len(pattern) - 1] == '$' {
		// Count preceding consecutive backslashes; even count means `$` is unescaped.
		bs := 0
		for j := len(pattern) - 2; j >= 0 && pattern[j] == '\\'; j -= 1 {
			bs += 1
		}
		if bs % 2 == 0 {
			try_push_pattern(&out, &val_arena, pattern[:len(pattern) - 1], flags_str, parsed_flags, lit.raw, alloc)
		}
	}

	// 3. Flip `\d`<->`\D`, `\w`<->`\W`, `\s`<->`\S` outside escaped backslashes.
	MAX_SHORTHAND_MUTANTS :: 8
	shorthand_count := 0
	i := 0
	for i + 1 < len(pattern) && shorthand_count < MAX_SHORTHAND_MUTANTS {
		if pattern[i] != '\\' {
			i += 1
			continue
		}
		next := pattern[i + 1]
		flipped: u8 = 0
		switch next {
		case 'd':
			flipped = 'D'
		case 'D':
			flipped = 'd'
		case 'w':
			flipped = 'W'
		case 'W':
			flipped = 'w'
		case 's':
			flipped = 'S'
		case 'S':
			flipped = 's'
		}
		if flipped != 0 {
			buf, berr := make([]u8, len(pattern), alloc)
			if berr == .None {
				copy(buf, pattern)
				buf[i + 1] = flipped
				try_push_pattern(&out, &val_arena, string(buf), flags_str, parsed_flags, lit.raw, alloc)
				delete(buf, alloc)
				shorthand_count += 1
			}
		}
		i += 2
	}

	return out
}
