package test_mutate

import "core:fmt"
import "core:io"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:unicode/utf8"
import "mimir:arena"
import "mimir:ast"
import sqlite "mimir_sqlite:."
import test_core "mimir_test:core"
import json "../../json"

@(private = "file")
_make_temp_test_dir :: proc(t: ^testing.T, label: string, alloc: mem.Allocator) -> string {
	tmp_root, terr := os.temp_directory(alloc)
	testing.expect(t, terr == nil && len(tmp_root) > 0, "temp_directory failed")
	defer delete(tmp_root, alloc)

	sub := fmt.aprintf("mimir-mutate-test-%s-%d", label, test_core.current_pid(), allocator = alloc)
	defer delete(sub, alloc)

	dir, dok := _join_path_alloc(tmp_root, sub, alloc)
	testing.expect(t, dok, "join temp dir failed")
	_ = os.remove_all(dir)
	mk_err := os.make_directory_all(dir)
	testing.expect(t, mk_err == nil || os.is_directory(dir), "mkdir temp dir failed")
	return dir
}

@(private = "file")
_has_mutant :: proc(mutants: []Mutant, mutator: string, orig_sub: string, repl_sub: string) -> bool {
	for m in mutants {
		if m.mutator == mutator &&
		   strings.contains(m.original, orig_sub) &&
		   strings.contains(m.replacement, repl_sub) {
			return true
		}
	}
	return false
}

@(private = "file")
_has_exact_mutant :: proc(mutants: []Mutant, mutator: string, orig: string, repl: string) -> bool {
	for m in mutants {
		if m.mutator == mutator && m.original == orig && m.replacement == repl {
			return true
		}
	}
	return false
}

// =============================================================================
// 1. All 14 Mutator Families + Excluded Context Guards (JS/TS/JSX/TSX)
// =============================================================================

@(test)
test_all_14_mutator_families_and_exclusions :: proc(t: ^testing.T) {
	alloc := context.allocator
	out_arena: arena.Arena
	testing.expect(t, arena.init(&out_arena, {mode = .Growing_VM, reserve_size = 2 * mem.Megabyte}) == nil, "arena init")
	defer arena.destroy(&out_arena)

	src := `
"use strict";
"use client";
import { helper } from "./helper";
export { helper } from "./helper";
type LiteralAlias = "never_mutate_type" | true | false;
interface Config {
	mode: "strict";
	flag: boolean;
}

class Base {
	x: number;
	constructor(v: number) {
		this.x = v;
	}
}

class Derived extends Base {
	"propKey" = "propVal";
	constructor(v: number) {
		super(v);
	}
	emptyMethod() {}
	compute(a: number, b: number, s: string, obj?: { fn?: (x: number) => number; arr?: number[] }): number {
		const t1 = typeof s === "string";
		const t2 = "number" !== typeof a;
		const sum = a + b;
		const diff = a - b;
		const prod = a * b;
		const quot = a / b;
		const rem = a % b;
		const pow = a ** b;
		const neg = -a;
		const eq1 = a === b;
		const eq2 = a !== b;
		const eq3 = a == b;
		const eq4 = a != b;
		const cmp1 = a < b;
		const cmp2 = a > b;
		const cmp3 = a <= b;
		const cmp4 = a >= b;
		const log1 = t1 && t2;
		const log2 = t1 || t2;
		const log3 = s ?? "fallback";
		const log4 = !t1;
		const tern = cmp1 ? sum : diff;
		const flag = true;
		const flag2 = false;
		const emptyStr = "";
		const nonEmptyStr = "hello";
		const arr = [1, 2, 3];
		const emptyArr: number[] = [];
		const mapObj = { "keyStr": 42, a: 1 };
		const emptyObj = {};
		const oc1 = obj?.fn;
		const oc2 = obj?.fn?.(a);
		const oc3 = obj?.arr?.[0];
		const m1 = s.startsWith("a");
		const m2 = s.toUpperCase();
		const m3 = arr.some((x) => x > 0);
		const m4 = Math.min(a, b);
		const m5 = s.trimStart();
		const m6 = arr.shift();
		const m7 = arr.slice(1);
		let acc = 0;
		acc += 1;
		acc -= 1;
		acc *= 2;
		acc /= 2;
		let opt: any = null;
		opt &&= 1;
		opt ||= 2;
		opt ??= 3;
		acc++;
		++acc;
		acc--;
		--acc;
		const re = /^\d+\w+\s+$/;
		if (cmp2) {
			acc = acc + 1;
		}
		while (acc < 10) {
			acc++;
		}
		do {
			acc--;
		} while (acc > 0);
		while (false) {
			acc++;
		}
		return sum + diff + prod + quot + rem + pow + neg + tern + (eq1 || eq2 || eq3 || eq4 || cmp3 || cmp4 || log1 || log2 || log4 || flag || flag2 || m1 || m3 ? 1 : 0) + (log3.length + emptyStr.length + nonEmptyStr.length + mapObj.a + emptyArr.length + (oc1 ? 1 : 0) + (oc2 ?? 0) + (oc3 ?? 0) + m2.length + m4 + m5.length + (m6 ?? 0) + m7.length + (re.test(s) ? 1 : 0) + Object.keys(emptyObj).length);
	}
}
`

	mutants := make([dynamic]Mutant, 0, 128, alloc)
	defer delete(mutants)

	next_id: u32 = 1
	ok := collect_mutants_for_source(
		&out_arena,
		"src/sample.ts",
		"/tmp/src/sample.ts",
		src,
		.TS,
		ALL_MUTATORS,
		&next_id,
		&mutants,
		alloc,
	)
	testing.expect(t, ok, "collect_mutants_for_source should succeed")
	testing.expect(t, len(mutants) > 50, "expected rich set of mutants across all 14 families")

	// Verify all 14 mutator families fired.
	testing.expect(t, _has_exact_mutant(mutants[:], "arithmetic", "a + b", "a - b"), "arithmetic + -> -")
	testing.expect(t, _has_exact_mutant(mutants[:], "arithmetic", "a - b", "a + b"), "arithmetic - -> +")
	testing.expect(t, _has_exact_mutant(mutants[:], "arithmetic", "a * b", "a / b"), "arithmetic * -> /")
	testing.expect(t, _has_exact_mutant(mutants[:], "arithmetic", "a / b", "a * b"), "arithmetic / -> *")
	testing.expect(t, _has_exact_mutant(mutants[:], "arithmetic", "a % b", "a * b"), "arithmetic % -> *")
	testing.expect(t, _has_exact_mutant(mutants[:], "arithmetic", "a ** b", "a * b"), "arithmetic ** -> *")
	testing.expect(t, _has_exact_mutant(mutants[:], "unary", "-a", "+a"), "unary -a -> +a")

	testing.expect(t, _has_exact_mutant(mutants[:], "equality", "a === b", "a !== b"), "equality === -> !==")
	testing.expect(t, _has_exact_mutant(mutants[:], "equality", "a !== b", "a === b"), "equality !== -> ===")
	testing.expect(t, _has_exact_mutant(mutants[:], "equality", "a == b", "a != b"), "equality == -> !=")
	testing.expect(t, _has_exact_mutant(mutants[:], "equality", "a != b", "a == b"), "equality != -> ==")
	testing.expect(t, _has_exact_mutant(mutants[:], "equality", "a < b", "a <= b"), "equality < -> <=")
	testing.expect(t, _has_exact_mutant(mutants[:], "equality", "a < b", "a >= b"), "equality < -> >=")
	testing.expect(t, _has_exact_mutant(mutants[:], "equality", "a > b", "a >= b"), "equality > -> >=")
	testing.expect(t, _has_exact_mutant(mutants[:], "equality", "a > b", "a <= b"), "equality > -> <=")
	testing.expect(t, _has_exact_mutant(mutants[:], "equality", "a <= b", "a < b"), "equality <= -> <")
	testing.expect(t, _has_exact_mutant(mutants[:], "equality", "a <= b", "a > b"), "equality <= -> >")
	testing.expect(t, _has_exact_mutant(mutants[:], "equality", "a >= b", "a > b"), "equality >= -> >")
	testing.expect(t, _has_exact_mutant(mutants[:], "equality", "a >= b", "a < b"), "equality >= -> <")

	testing.expect(t, _has_exact_mutant(mutants[:], "logical", "t1 && t2", "t1 || t2"), "logical && -> ||")
	testing.expect(t, _has_exact_mutant(mutants[:], "logical", "t1 || t2", "t1 && t2"), "logical || -> &&")
	testing.expect(t, _has_exact_mutant(mutants[:], "logical", `s ?? "fallback"`, `s && "fallback"`), "logical ?? -> &&")
	testing.expect(t, _has_exact_mutant(mutants[:], "unary", "!t1", "t1"), "unary !x -> x")

	testing.expect(t, _has_exact_mutant(mutants[:], "conditional", "cmp2", "true"), "conditional if -> true")
	testing.expect(t, _has_exact_mutant(mutants[:], "conditional", "cmp2", "false"), "conditional if -> false")
	testing.expect(t, _has_exact_mutant(mutants[:], "conditional", "cmp1", "true"), "conditional ternary -> true")
	testing.expect(t, _has_exact_mutant(mutants[:], "conditional", "cmp1", "false"), "conditional ternary -> false")
	testing.expect(t, _has_exact_mutant(mutants[:], "conditional", "acc < 10", "false"), "conditional while -> false")
	testing.expect(t, !_has_exact_mutant(mutants[:], "conditional", "acc < 10", "true"), "NEVER mutate while condition to true")
	testing.expect(t, _has_exact_mutant(mutants[:], "conditional", "acc > 0", "false"), "conditional do-while -> false")
	testing.expect(t, !_has_exact_mutant(mutants[:], "conditional", "acc > 0", "true"), "NEVER mutate do-while condition to true")

	testing.expect(t, _has_exact_mutant(mutants[:], "boolean", "true", "false"), "boolean true -> false")
	testing.expect(t, _has_exact_mutant(mutants[:], "boolean", "false", "true"), "boolean false -> true")

	testing.expect(t, _has_mutant(mutants[:], "block", "acc = acc + 1", "{}"), "block non-empty -> {}")
	// Derived constructor with `super(v)` MUST NOT have a block mutant!
	testing.expect(t, !_has_mutant(mutants[:], "block", "super(v)", "{}"), "constructor with super() MUST NOT be block-mutated")
	// Empty method block MUST NOT be mutated!
	for m in mutants {
		if m.mutator == "block" {
			testing.expect(t, m.original != "{}", "empty block must never be mutated")
		}
	}

	testing.expect(t, _has_exact_mutant(mutants[:], "string", `"hello"`, `""`), "string non-empty -> empty")
	testing.expect(t, _has_exact_mutant(mutants[:], "string", `""`, `"__mimir_mut__"`), "string empty -> __mimir_mut__")
	testing.expect(t, _has_exact_mutant(mutants[:], "string", `"propVal"`, `""`), "class property value string mutated")
	// Excluded string contexts!
	testing.expect(t, !_has_mutant(mutants[:], "string", "use strict", ""), "never mutate 'use strict'")
	testing.expect(t, !_has_mutant(mutants[:], "string", "use client", ""), "never mutate 'use client'")
	testing.expect(t, !_has_mutant(mutants[:], "string", "./helper", ""), "never mutate import/export specifier")
	testing.expect(t, !_has_mutant(mutants[:], "string", "never_mutate_type", ""), "never mutate TS type string")
	testing.expect(t, !_has_mutant(mutants[:], "string", "strict", ""), "never mutate TS interface string")
	testing.expect(t, !_has_mutant(mutants[:], "string", "propKey", ""), "never mutate class property key")
	testing.expect(t, !_has_mutant(mutants[:], "string", "keyStr", ""), "never mutate object property key")
	testing.expect(t, !_has_mutant(mutants[:], "string", `"string"`, ""), "never mutate typeof === 'string'")
	testing.expect(t, !_has_mutant(mutants[:], "string", `"number"`, ""), "never mutate 'number' !== typeof")

	testing.expect(t, _has_exact_mutant(mutants[:], "array", "[1, 2, 3]", "[]"), "array non-empty -> []")
	testing.expect(t, _has_exact_mutant(mutants[:], "array", "[]", `["__mimir_mut__"]`), "array empty -> sentinel")
	testing.expect(t, !_has_exact_mutant(mutants[:], "array", "[]", "[]"), "empty array not mutated to self")

	testing.expect(t, _has_exact_mutant(mutants[:], "object", `{ "keyStr": 42, a: 1 }`, "{}"), "object non-empty -> {}")
	testing.expect(t, !_has_exact_mutant(mutants[:], "object", "{}", "{}"), "empty object skipped")

	testing.expect(t, _has_exact_mutant(mutants[:], "optional_chain", "obj?.fn", "obj.fn"), "optional_chain a?.b")
	testing.expect(t, _has_exact_mutant(mutants[:], "optional_chain", "obj?.fn?.(a)", "obj?.fn(a)"), "optional_chain a?.()")
	testing.expect(t, _has_exact_mutant(mutants[:], "optional_chain", "obj?.fn?.(a)", "obj.fn?.(a)"), "optional_chain outer link")
	testing.expect(t, _has_exact_mutant(mutants[:], "optional_chain", "obj?.arr?.[0]", "obj?.arr[0]"), "optional_chain a?.[k]")

	testing.expect(t, _has_exact_mutant(mutants[:], "method_expr", "startsWith", "endsWith"), "method_expr startsWith")
	testing.expect(t, _has_exact_mutant(mutants[:], "method_expr", "toUpperCase", "toLowerCase"), "method_expr toUpperCase")
	testing.expect(t, _has_exact_mutant(mutants[:], "method_expr", "some", "every"), "method_expr some")
	testing.expect(t, _has_exact_mutant(mutants[:], "method_expr", "min", "max"), "method_expr min")
	testing.expect(t, _has_exact_mutant(mutants[:], "method_expr", "trimStart", "trimEnd"), "method_expr trimStart")
	testing.expect(t, _has_exact_mutant(mutants[:], "method_expr", "shift", "pop"), "method_expr shift")
	testing.expect(t, _has_exact_mutant(mutants[:], "method_expr", "arr.slice(1)", "arr"), "method_expr slice")

	testing.expect(t, _has_exact_mutant(mutants[:], "assignment", "acc += 1", "acc -= 1"), "assignment +=")
	testing.expect(t, _has_exact_mutant(mutants[:], "assignment", "acc -= 1", "acc += 1"), "assignment -=")
	testing.expect(t, _has_exact_mutant(mutants[:], "assignment", "acc *= 2", "acc /= 2"), "assignment *=")
	testing.expect(t, _has_exact_mutant(mutants[:], "assignment", "acc /= 2", "acc *= 2"), "assignment /=")
	testing.expect(t, _has_exact_mutant(mutants[:], "assignment", "opt &&= 1", "opt ||= 1"), "assignment &&=")
	testing.expect(t, _has_exact_mutant(mutants[:], "assignment", "opt ||= 2", "opt &&= 2"), "assignment ||=")
	testing.expect(t, _has_exact_mutant(mutants[:], "assignment", "opt ??= 3", "opt = 3"), "assignment ??=")

	testing.expect(t, _has_exact_mutant(mutants[:], "update", "acc++", "acc--"), "update x++")
	testing.expect(t, _has_exact_mutant(mutants[:], "update", "++acc", "--acc"), "update ++x")
	testing.expect(t, _has_exact_mutant(mutants[:], "update", "acc--", "acc++"), "update x--")
	testing.expect(t, _has_exact_mutant(mutants[:], "update", "--acc", "++acc"), "update --x")

	testing.expect(t, _has_exact_mutant(mutants[:], "regex", `/^\d+\w+\s+$/`, `/\d+\w+\s+$/`), "regex strip ^")
	testing.expect(t, _has_exact_mutant(mutants[:], "regex", `/^\d+\w+\s+$/`, `/^\d+\w+\s+/`), "regex strip $")
	testing.expect(t, _has_exact_mutant(mutants[:], "regex", `/^\d+\w+\s+$/`, `/^\D+\w+\s+$/`), "regex flip \\d")
	testing.expect(t, _has_exact_mutant(mutants[:], "regex", `/^\d+\w+\s+$/`, `/^\d+\W+\s+$/`), "regex flip \\w")
	testing.expect(t, _has_exact_mutant(mutants[:], "regex", `/^\d+\w+\s+$/`, `/^\d+\w+\S+$/`), "regex flip \\s")

	// Guard: `while (false)` must NEVER produce a `false -> true` mutant on that line!
	while_false_line: u32 = 0
	{
		ln: u32 = 1
		s := src
		for line in strings.split_lines_iterator(&s) {
			if strings.contains(line, "while (false)") {
				while_false_line = ln
				break
			}
			ln += 1
		}
	}
	testing.expect(t, while_false_line > 0, "found while(false) line")
	for m in mutants {
		if m.line == while_false_line {
			testing.expect(t, m.replacement != "true", "while(false) must NEVER mutate to true")
		}
	}

	// O(N) Recursive Span-Tree schemata generation + parser roundtrip verification!
	schemata, active_cnt, sch_ok := generate_schemata(src, mutants[:], alloc)
	defer delete(schemata, alloc)
	testing.expect(t, sch_ok && active_cnt == len(mutants), "schemata generation succeeded")
	testing.expect(t, !strings.contains(schemata, "const __mm"), "NEVER emit local const __mm")
	testing.expect(t, strings.contains(schemata, "globalThis.__mm("), "uses globalThis.__mm")
	testing.expect(t, validate_schemata_syntax("src/sample.ts", schemata, .TS, alloc), "generated TS schemata MUST parse with 0 errors")
}

// =============================================================================
// 2. Svelte 5 Multi-Script + Rune Hard Guards + Schemata Validation
// =============================================================================

@(test)
test_svelte5_dual_scripts_and_rune_guards :: proc(t: ^testing.T) {
	alloc := context.allocator
	out_arena: arena.Arena
	testing.expect(t, arena.init(&out_arena, {mode = .Growing_VM, reserve_size = 1 * mem.Megabyte}) == nil, "arena init")
	defer arena.destroy(&out_arena)

	src := `<script module lang="ts">
export function sharedAdd(a: number, b: number): number {
	return a + b;
}
</script>

<script lang="ts">
type Props = { label: "ok" | "fail"; initial: number };
let { label = "ok", initial = 0 }: Props = $props();
let count = $state(initial + 1);
let rawList = $state.raw([1, 2]);
let doubled = $derived(count * 2);
let computed = $derived.by(() => {
	return count + 10;
});
$effect(() => {
	if (count > 5) {
		count = 0;
	}
});
$inspect(count, "debug_ignored");
</script>

<button>{label}: {doubled}</button>
`

	mutants := make([dynamic]Mutant, 0, 32, alloc)
	defer delete(mutants)

	next_id: u32 = 1
	ok := collect_mutants_for_source(
		&out_arena,
		"src/Counter.svelte",
		"/tmp/src/Counter.svelte",
		src,
		.Svelte,
		ALL_MUTATORS,
		&next_id,
		&mutants,
		alloc,
	)
	testing.expect(t, ok, "svelte collect succeeded")

	// Both `<script module>` and `<script>` collected with exact file-relative byte spans!
	testing.expect(t, _has_exact_mutant(mutants[:], "arithmetic", "a + b", "a - b"), "module script collected")
	testing.expect(t, _has_exact_mutant(mutants[:], "arithmetic", "initial + 1", "initial - 1"), "inside $state(...) arg mutated")
	testing.expect(t, _has_exact_mutant(mutants[:], "arithmetic", "count * 2", "count / 2"), "inside $derived(...) arg mutated")
	testing.expect(t, _has_exact_mutant(mutants[:], "arithmetic", "count + 10", "count - 10"), "inside $derived.by(...) body mutated")
	testing.expect(t, _has_exact_mutant(mutants[:], "array", "[1, 2]", "[]"), "inside $state.raw(...) arg mutated")

	// Verify exact host byte offsets match `src[span.start:span.end]`.
	for m in mutants {
		testing.expect_value(t, src[m.span.start:m.span.end], m.original)
		// Rune heads and TS types and $inspect MUST NEVER be mutated!
		testing.expect(t, !strings.contains(m.original, "$state"), "never mutate $state rune head")
		testing.expect(t, !strings.contains(m.original, "$derived"), "never mutate $derived rune head")
		testing.expect(t, !strings.contains(m.original, "$props"), "never mutate $props rune head")
		testing.expect(t, !strings.contains(m.original, "$effect"), "never mutate $effect rune head")
		testing.expect(t, !strings.contains(m.original, "$inspect"), "never mutate $inspect")
		testing.expect(t, !strings.contains(m.original, "debug_ignored"), "never mutate $inspect args")
		testing.expect(t, m.original != `"fail"`, "never mutate TS type annotation")
	}

	schemata, active_cnt, sch_ok := generate_schemata(src, mutants[:], alloc)
	defer delete(schemata, alloc)
	testing.expect(t, sch_ok && active_cnt > 0, "svelte schemata generated")
	testing.expect(t, !strings.contains(schemata, "const __mm"), "NEVER emit const __mm in Svelte")
	testing.expect(t, strings.contains(schemata, "globalThis.__mm("), "uses globalThis.__mm in Svelte")
	testing.expect(t, strings.contains(schemata, "<button>{label}: {doubled}</button>"), "markup untouched")
	testing.expect(t, validate_schemata_syntax("src/Counter.svelte", schemata, .Svelte, alloc), "Svelte schemata parses cleanly")
}

// =============================================================================
// 3. Astro Frontmatter + `prerender`/`partial` Hard Guards + Schemata Validation
// =============================================================================

@(test)
test_astro_frontmatter_and_hard_guards :: proc(t: ^testing.T) {
	alloc := context.allocator
	out_arena: arena.Arena
	testing.expect(t, arena.init(&out_arena, {mode = .Growing_VM, reserve_size = 1 * mem.Megabyte}) == nil, "arena init")
	defer arena.destroy(&out_arena)

	src := `---
export const prerender = true;
export const partial = false;

type PageMode = "static" | "dynamic";

export function getStaticPaths() {
	const items = [1, 2, 3];
	return items.filter((n) => n > 1);
}

const total = 10 + 20;
const mode: PageMode = "static";
---
<main>{total} - {mode}</main>
`

	mutants := make([dynamic]Mutant, 0, 32, alloc)
	defer delete(mutants)

	next_id: u32 = 1
	ok := collect_mutants_for_source(
		&out_arena,
		"src/pages/index.astro",
		"/tmp/src/pages/index.astro",
		src,
		.Astro,
		ALL_MUTATORS,
		&next_id,
		&mutants,
		alloc,
	)
	testing.expect(t, ok, "astro collect succeeded")
	testing.expect(t, _has_exact_mutant(mutants[:], "arithmetic", "10 + 20", "10 - 20"), "frontmatter arithmetic mutated")
	testing.expect(t, _has_exact_mutant(mutants[:], "equality", "n > 1", "n >= 1"), "getStaticPaths body mutated")

	for m in mutants {
		testing.expect_value(t, src[m.span.start:m.span.end], m.original)
		// `prerender` (line 2) and `partial` (line 3) MUST NEVER be mutated!
		testing.expect(t, m.line != 2, "export const prerender MUST NOT be mutated")
		testing.expect(t, m.line != 3, "export const partial MUST NOT be mutated")
		testing.expect(t, m.original != `"dynamic"`, "TS type annotation in frontmatter MUST NOT be mutated")
	}

	schemata, active_cnt, sch_ok := generate_schemata(src, mutants[:], alloc)
	defer delete(schemata, alloc)
	testing.expect(t, sch_ok && active_cnt > 0, "astro schemata generated")
	testing.expect(t, !strings.contains(schemata, "const __mm"), "NEVER emit const __mm in Astro (getStaticPaths hoisting!)")
	testing.expect(t, strings.contains(schemata, "globalThis.__mm("), "uses globalThis.__mm in Astro")
	testing.expect(t, strings.contains(schemata, "<main>{total} - {mode}</main>"), "template untouched")
	testing.expect(t, validate_schemata_syntax("src/pages/index.astro", schemata, .Astro, alloc), "Astro schemata parses cleanly")
}

// =============================================================================
// 4. Inline Suppression Comments & Deterministic Content Hashing
// =============================================================================

@(test)
test_inline_suppression_and_deterministic_hashes :: proc(t: ^testing.T) {
	alloc := context.allocator
	out_arena: arena.Arena
	testing.expect(t, arena.init(&out_arena, {mode = .Growing_VM, reserve_size = 1 * mem.Megabyte}) == nil, "arena init")
	defer arena.destroy(&out_arena)

	src := `export function demo(a: number, b: number) {
	// mimir-mutate-disable-next-line
	const suppressed1 = a + b;
	const active1 = a + b;
	// mimir-mutate-disable
	const suppressed2 = a * b;
	const suppressed3 = a - b;
	// mimir-mutate-enable
	const active2 = (a + 1) + (a + 1);
	return suppressed1 + active1 + suppressed2 + suppressed3 + active2;
}
`

	mutants := make([dynamic]Mutant, 0, 32, alloc)
	defer delete(mutants)

	next_id: u32 = 1
	ok := collect_mutants_for_source(&out_arena, "src/sup.ts", "/tmp/src/sup.ts", src, .TS, {.Arithmetic}, &next_id, &mutants, alloc)
	testing.expect(t, ok, "collect succeeded")

	ignored_cnt := 0
	pending_cnt := 0
	dup_hashes := make([dynamic]u64, 0, 4, alloc)
	defer delete(dup_hashes)

	for m in mutants {
		if m.line == 3 || m.line == 6 || m.line == 7 {
			testing.expect_value(t, m.status, Mutant_Status.Ignored)
			ignored_cnt += 1
		} else {
			testing.expect_value(t, m.status, Mutant_Status.Pending)
			pending_cnt += 1
		}
		if m.line == 9 && m.original == "a + 1" {
			_, _ = append(&dup_hashes, m.hash)
		}
	}
	testing.expect_value(t, ignored_cnt, 3)
	testing.expect(t, pending_cnt >= 4, "active lines stay pending")
	testing.expect_value(t, len(dup_hashes), 2)
	testing.expect(t, dup_hashes[0] != dup_hashes[1], "same-line identical mutations get distinct ordinal hashes")

	// Shifting code down by blank lines must keep hash identical!
	shifted_src, _ := strings.concatenate({"\n\n\n", src}, alloc)
	defer delete(shifted_src, alloc)
	mutants2 := make([dynamic]Mutant, 0, 32, alloc)
	defer delete(mutants2)
	next_id2: u32 = 1
	ok2 := collect_mutants_for_source(&out_arena, "src/sup.ts", "/tmp/src/sup.ts", shifted_src, .TS, {.Arithmetic}, &next_id2, &mutants2, alloc)
	testing.expect(t, ok2, "shifted collect succeeded")
	testing.expect_value(t, len(mutants2), len(mutants))
	for i in 0 ..< len(mutants) {
		testing.expect_value(t, mutants2[i].hash, mutants[i].hash)
	}

	// Ignored mutants MUST NOT appear in generated schemata!
	schemata, active_cnt, sch_ok := generate_schemata(src, mutants[:], alloc)
	defer delete(schemata, alloc)
	testing.expect(t, sch_ok, "schemata ok")
	testing.expect_value(t, active_cnt, pending_cnt)
	testing.expect(t, validate_schemata_syntax("src/sup.ts", schemata, .TS, alloc), "schemata valid")
}

// =============================================================================
// 5. Complex Nested Schemata + Semicolon-less ASI + JSX/TSX Parse Verification
// =============================================================================

@(test)
test_schemata_asi_nested_and_tsx_syntax_valid :: proc(t: ^testing.T) {
	alloc := context.allocator
	out_arena: arena.Arena
	testing.expect(t, arena.init(&out_arena, {mode = .Growing_VM, reserve_size = 1 * mem.Megabyte}) == nil, "arena init")
	defer arena.destroy(&out_arena)

	// Semicolon-less JS with directives, arrow concise bodies, optional chains, method chains!
	js_src := `export function tricky(a, b, obj) {
	"use strict"
	const f = (x) => x + 1
	const g = () => ({ k: a + b })
	let n = 0
	const fn = () => 1
	n += 2
	n++
	const r = obj?.items?.startsWith("hi") && a + b > 10
	return f(n) + g().k + (r ? 1 : 0) + fn()
}
`
	m_js := make([dynamic]Mutant, 0, 64, alloc)
	defer delete(m_js)
	nid: u32 = 1
	testing.expect(t, collect_mutants_for_source(&out_arena, "src/tricky.js", "/tmp/src/tricky.js", js_src, .JS, ALL_MUTATORS, &nid, &m_js, alloc), "js collect")
	sch_js, cnt_js, ok_js := generate_schemata(js_src, m_js[:], alloc)
	defer delete(sch_js, alloc)
	testing.expect(t, ok_js && cnt_js > 10, "js schemata generated")
	testing.expect(t, validate_schemata_syntax("src/tricky.js", sch_js, .JS, alloc), "semicolon-less JS schemata must parse with 0 errors")

	// TSX component with JSX string attributes (untouched) and expression attributes (mutated)!
	tsx_src := `export function Badge({ count, active }: { count: number; active: boolean }) {
	const label = count > 0 ? "many" : "none";
	return (
		<div className="badge" data-active={active && count > 0}>
			<span>{label}</span>
		</div>
	);
}
`
	m_tsx := make([dynamic]Mutant, 0, 32, alloc)
	defer delete(m_tsx)
	testing.expect(t, collect_mutants_for_source(&out_arena, "src/Badge.tsx", "/tmp/src/Badge.tsx", tsx_src, .TSX, ALL_MUTATORS, &nid, &m_tsx, alloc), "tsx collect")
	sch_tsx, cnt_tsx, ok_tsx := generate_schemata(tsx_src, m_tsx[:], alloc)
	defer delete(sch_tsx, alloc)
	testing.expect(t, ok_tsx && cnt_tsx > 5, "tsx schemata generated")
	testing.expect(t, strings.contains(sch_tsx, `className="badge"`), "JSX string attr preserved verbatim")
	testing.expect(t, validate_schemata_syntax("src/Badge.tsx", sch_tsx, .TSX, alloc), "TSX schemata must parse with 0 errors")
}

// =============================================================================
// 6. Single-File Overlay_FS Type-Check Pre-Filter (`packages/check`)
// =============================================================================

@(test)
test_overlay_fs_type_filter_compile_error_and_baseline_isolation :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_dir := _make_temp_test_dir(t, "typefilter", alloc)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	ts_path, pok := _join_path_alloc(tmp_dir, "calc.ts", alloc)
	testing.expect(t, pok, "join ts path")
	defer delete(ts_path, alloc)

	// Contains:
	// - Line 2: pre-existing baseline TS error (`const baselineErr: number = "oops";`)
	// - Line 4: `greet(a, b)`: `a + b` -> `a - b` on strings is a TS Compile_Error!
	// - Line 7: `add(x, y)`: `x + y` -> `x - y` on numbers is type-VALID -> stays Pending!
	ts_src := `// baseline error must NOT taint valid mutants!
export const baselineErr: number = "oops";
export function greet(a: string, b: string): string {
	return a + b;
}
export function add(x: number, y: number): number {
	return x + y;
}
`
	testing.expect(t, os.write_entire_file(ts_path, ts_src) == nil, "write calc.ts")

	out_arena: arena.Arena
	testing.expect(t, arena.init(&out_arena, {mode = .Growing_VM, reserve_size = 1 * mem.Megabyte}) == nil, "arena init")
	defer arena.destroy(&out_arena)

	mutants := make([dynamic]Mutant, 0, 16, alloc)
	defer delete(mutants)
	next_id: u32 = 1
	testing.expect(t, collect_mutants_for_source(&out_arena, "calc.ts", ts_path, ts_src, .TS, {.Arithmetic}, &next_id, &mutants, alloc), "collect ts")
	testing.expect_value(t, len(mutants), 2)

	tf_ctx: Type_Filter_Context
	testing.expect(t, type_filter_init(&tf_ctx, tmp_dir, alloc), "type_filter_init")
	defer type_filter_destroy(&tf_ctx)

	filtered := type_filter_file_mutants(&tf_ctx, ts_path, ts_src, .TS, mutants[:], alloc)
	testing.expect_value(t, filtered, 1)

	// `a + b` -> `a - b` (string subtraction) MUST be marked Compile_Error.
	// `x + y` -> `x - y` (number subtraction) MUST remain Pending despite pre-existing baseline error!
	for m in mutants {
		if m.original == "a + b" {
			testing.expect_value(t, m.status, Mutant_Status.Compile_Error)
		} else if m.original == "x + y" {
			testing.expect_value(t, m.status, Mutant_Status.Pending)
		}
	}
}

// =============================================================================
// 7. Incremental SQLite Cache: Roundtrip, Forward-Dep Invalidation, LRU, RO Dir
// =============================================================================

@(test)
test_sqlite_cache_roundtrip_invalidation_lru_and_readonly :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_dir := _make_temp_test_dir(t, "cache", alloc)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	cache_dir, cok := _join_path_alloc(tmp_dir, ".mimir/cache", alloc)
	testing.expect(t, cok, "join cache dir")
	defer delete(cache_dir, alloc)

	// 1. Open cache with small max_entries=5 to test LRU pruning deterministically.
	c := mutate_cache_open(cache_dir, tmp_dir, alloc, max_entries = 5)
	testing.expect(t, c.opened && c.writable, "cache opened writable")

	// Verify `<cache_dir>/.gitignore` was auto-created with exact `"*\n"`,
	// `<cache_dir>/mutate/mutate.v1.sqlite` exists, and `.mimir/.gitignore` was NOT created!
	gi_path, gi_ok := _join_path_alloc(cache_dir, ".gitignore", alloc)
	testing.expect(t, gi_ok, "join gitignore")
	defer delete(gi_path, alloc)
	gi_data, gi_err := os.read_entire_file(gi_path, alloc)
	testing.expect(t, gi_err == nil, "<cache_dir>/.gitignore exists")
	defer delete(gi_data, alloc)
	testing.expect_value(t, string(gi_data), "*\n")

	mimir_gi, _ := _join_path_alloc(tmp_dir, ".mimir/.gitignore", alloc)
	defer delete(mimir_gi, alloc)
	testing.expect(t, !os.exists(mimir_gi), ".mimir/.gitignore must NOT be created")

	mut_db_path, _ := _join_path_alloc(cache_dir, "mutate/mutate.v1.sqlite", alloc)
	defer delete(mut_db_path, alloc)
	testing.expect(t, os.is_file(mut_db_path), "mutate.v1.sqlite must live under <cache_dir>/mutate/")

	// Roundtrip put/get.
	env_h := u64(0x1111_2222_3333_4444)
	cls_h := u64(0x5555_6666_7777_8888)
	testing.expect(t, mutate_cache_put(&c, 1001, env_h, cls_h, .Killed, "math > adds", 14, 100), "cache put")

	got, hit := mutate_cache_get(&c, 1001, env_h, cls_h, alloc)
	testing.expect(t, hit, "cache hit")
	testing.expect_value(t, got.status, Mutant_Status.Killed)
	testing.expect_value(t, got.killing_test, "math > adds")
	testing.expect_value(t, got.duration_ms, i64(14))
	delete(got.killing_test, alloc)

	// LRU pruning: insert 9 more rows (total 10, timestamps 100..1000) -> prune keeps 5 newest (600..1000).
	for i in u64(2) ..= 10 {
		testing.expect(t, mutate_cache_put(&c, 1000 + i, env_h, cls_h, .Survived, "", 5, i64(i * 100)), "put row")
	}
	pruned := mutate_cache_prune(&c)
	testing.expect_value(t, pruned, i64(5))

	// Oldest row (1001, ts=100) must be evicted; newest row (1010, ts=1000) must survive.
	_, hit_old := mutate_cache_get(&c, 1001, env_h, cls_h, alloc)
	testing.expect(t, !hit_old, "evicted oldest entry")
	newest, hit_new := mutate_cache_get(&c, 1010, env_h, cls_h, alloc)
	testing.expect(t, hit_new, "kept newest entry")
	testing.expect_value(t, newest.status, Mutant_Status.Survived)
	mutate_cache_close(&c)

	// 2. Transitive forward-dependency invalidation via read-only `index.v1.sqlite`!
	src_dir, _ := _join_path_alloc(tmp_dir, "src", alloc)
	defer delete(src_dir, alloc)
	testing.expect(t, os.make_directory_all(src_dir) == nil, "mkdir src")

	f_test, _ := _join_path_alloc(tmp_dir, "src/math.test.ts", alloc)
	f_sut, _ := _join_path_alloc(tmp_dir, "src/math.ts", alloc)
	f_helper, _ := _join_path_alloc(tmp_dir, "src/helper.ts", alloc)
	f_other, _ := _join_path_alloc(tmp_dir, "src/other.ts", alloc)
	defer {
		delete(f_test, alloc)
		delete(f_sut, alloc)
		delete(f_helper, alloc)
		delete(f_other, alloc)
	}
	testing.expect(t, os.write_entire_file(f_test, "import { add } from './math';") == nil, "write test")
	testing.expect(t, os.write_entire_file(f_sut, "import { h } from './helper'; export const add = (a,b)=>a+b+h();") == nil, "write sut")
	testing.expect(t, os.write_entire_file(f_helper, "export const h = () => 1;") == nil, "write helper")
	testing.expect(t, os.write_entire_file(f_other, "export const unrelated = 1;") == nil, "write other")

	// Fallback hash when `index.v1.sqlite` does NOT exist yet.
	cov_tests := [1]string{"src/math.test.ts"}
	h_fallback := compute_test_closure_hash(tmp_dir, cache_dir, "src/math.ts", cov_tests[:], alloc)
	testing.expect(t, h_fallback != 0, "fallback closure hash non-zero")

	// Build minimal `<cache_dir>/map/index.v1.sqlite` with edge chain: math.test.ts -> math.ts -> helper.ts.
	map_dir, _ := _join_path_alloc(cache_dir, "map", alloc)
	defer delete(map_dir, alloc)
	testing.expect(t, os.make_directory_all(map_dir) == nil, "mkdir map cache dir")
	idx_path, _ := _join_path_alloc(map_dir, "index.v1.sqlite", alloc)
	defer delete(idx_path, alloc)
	idx_db, idx_rc := sqlite.open(idx_path, {.Read_Write, .Create, .No_Follow, .Ex_Res_Code}, alloc)
	testing.expect_value(t, idx_rc, sqlite.Result_Code.OK)
	setup_sql := `
		PRAGMA user_version = 2;
		CREATE TABLE files (id INTEGER PRIMARY KEY, rel_path TEXT NOT NULL UNIQUE);
		CREATE TABLE edges (
			id INTEGER PRIMARY KEY,
			src_file_id INTEGER NOT NULL,
			dst_file_id INTEGER,
			target_kind TEXT NOT NULL
		);
		INSERT INTO files(id, rel_path) VALUES (1, 'src/math.test.ts'), (2, 'src/math.ts'), (3, 'src/helper.ts'), (4, 'src/other.ts');
		INSERT INTO edges(id, src_file_id, dst_file_id, target_kind) VALUES
			(1, 1, 2, 'workspace_file'),
			(2, 2, 3, 'workspace_file');
	`
	testing.expect_value(t, sqlite.exec(&idx_db, setup_sql, alloc), sqlite.Result_Code.OK)
	_ = sqlite.close(&idx_db)

	h_before := compute_test_closure_hash(tmp_dir, cache_dir, "src/math.ts", cov_tests[:], alloc)

	// Editing UNRELATED file `src/other.ts` must NOT change closure hash!
	testing.expect(t, os.write_entire_file(f_other, "export const unrelated = 999;") == nil, "edit other")
	h_after_other := compute_test_closure_hash(tmp_dir, cache_dir, "src/math.ts", cov_tests[:], alloc)
	testing.expect_value(t, h_after_other, h_before)

	// Editing TRANSITIVE forward dependency `src/helper.ts` MUST invalidate closure hash!
	testing.expect(t, os.write_entire_file(f_helper, "export const h = () => 42;") == nil, "edit helper")
	h_after_helper := compute_test_closure_hash(tmp_dir, cache_dir, "src/math.ts", cov_tests[:], alloc)
	testing.expect(t, h_after_helper != h_before, "transitive forward-dep edit MUST invalidate test_closure_hash")

	// 3. Read-only cache directory graceful fallback (never crashes or fails).
	ro_dir, _ := _join_path_alloc(tmp_dir, "ro-cache", alloc)
	defer delete(ro_dir, alloc)
	testing.expect(t, os.make_directory_all(ro_dir) == nil, "mkdir ro-cache")
	// Pre-populate a DB then make the directory read-only.
	c_pre := mutate_cache_open(ro_dir, "", alloc)
	testing.expect(t, c_pre.opened && c_pre.writable, "pre-populate ro cache")
	testing.expect(t, mutate_cache_put(&c_pre, 77, env_h, cls_h, .Timeout, "", 500, 1), "pre-put")
	mutate_cache_close(&c_pre)

	ro_mut_dir, _ := _join_path_alloc(ro_dir, "mutate", alloc)
	defer delete(ro_mut_dir, alloc)
	_ = os.chmod(ro_mut_dir, os.perm(0o555))
	defer _ = os.chmod(ro_mut_dir, os.perm(0o755))
	_ = os.chmod(ro_dir, os.perm(0o555))
	defer _ = os.chmod(ro_dir, os.perm(0o755))

	c_ro := mutate_cache_open(ro_dir, "", alloc)
	defer mutate_cache_close(&c_ro)
	// When running as non-root, directory is unwritable -> graceful read-only fallback;
	// writing returns false safely without crashing.
	if os.get_euid() != 0 {
		testing.expect(t, !c_ro.writable, "read-only cache dir must not be marked writable")
		testing.expect(t, !mutate_cache_put(&c_ro, 88, env_h, cls_h, .Killed, "", 1, 2), "put degrades cleanly")
		if c_ro.opened {
			ro_ent, ro_hit := mutate_cache_get(&c_ro, 77, env_h, cls_h, alloc)
			if ro_hit {
				testing.expect_value(t, ro_ent.status, Mutant_Status.Timeout)
				delete(ro_ent.killing_test, alloc)
			}
		}
	}
}

// =============================================================================
// 8. Stryker Score Formula, Compact & Strict JSONL Formatting, Dry-Run Parser
// =============================================================================

@(test)
test_score_formatting_and_dry_run_parser :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Stryker formula: (killed + timeout) * 100 / (killed + timeout + survived + no_coverage)
	score, has_score := compute_mutation_score(killed = 6, timeout = 2, survived = 1, no_coverage = 1)
	testing.expect(t, has_score, "has score")
	testing.expect_value(t, score, 80.0)

	_, no_score := compute_mutation_score(0, 0, 0, 0)
	testing.expect(t, !no_score, "zero denominator -> no score (n/a)")

	// Adaptive timeout formula.
	testing.expect_value(t, compute_adaptive_timeout_ms(5000, 3, 400), i64(5000))
	testing.expect_value(t, compute_adaptive_timeout_ms(5000, 3, 3000), i64(9000))

	// Dry-run coverage NDJSON parsing + No_Coverage marking.
	tmp_dir := _make_temp_test_dir(t, "drycov", alloc)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}
	cov_file, _ := _join_path_alloc(tmp_dir, "cov-1-0-abcd.ndjson", alloc)
	defer delete(cov_file, alloc)
	cov_ndjson := `{"type":"static","ids":[1]}
{"type":"test","file":"src/math.test.ts","name":"adds","duration_ms":25,"ids":[2,3]}
`
	testing.expect(t, os.write_entire_file(cov_file, cov_ndjson) == nil, "write cov ndjson")

	dry_cov, cov_ok := parse_dry_run_coverage_dir(tmp_dir, tmp_dir, alloc)
	defer dry_run_coverage_destroy(&dry_cov)
	testing.expect(t, cov_ok, "parse dry run cov")

	res: Mutate_Result
	testing.expect(t, _mutate_result_init_arena(&res, alloc), "init result arena")
	defer mutate_result_destroy(&res)

	muts := [4]Mutant{
		{id = 1, hash = 0xa1, file_rel = "src/math.ts", line = 1, col = 1, mutator = "arithmetic", original = "2 + 3", replacement = "2 - 3", status = .Pending},
		{id = 2, hash = 0xa2, file_rel = "src/math.ts", line = 4, col = 9, mutator = "arithmetic", original = "a + b", replacement = "a - b", status = .Pending},
		{id = 3, hash = 0xa3, file_rel = "src/math.ts", line = 7, col = 9, mutator = "equality", original = "n > 0", replacement = "n >= 0", status = .Pending},
		{id = 4, hash = 0xa4, file_rel = "src/math.ts", line = 11, col = 9, mutator = "arithmetic", original = "x * 2", replacement = "x / 2", status = .Pending},
	}
	cov_ms := apply_dry_run_coverage(res._arena, muts[:], &dry_cov, alloc)
	defer delete(cov_ms, alloc)

	testing.expect(t, muts[0].is_static_hit, "id=1 static hit")
	testing.expect_value(t, len(muts[0].covering_tests), 1)
	testing.expect_value(t, muts[1].status, Mutant_Status.Pending)
	testing.expect_value(t, cov_ms[1], i64(25))
	testing.expect_value(t, muts[3].status, Mutant_Status.No_Coverage)

	// Mark statuses & verify compact + strict RFC 8259 JSONL formatters!
	muts[0].status = .Killed
	muts[1].status = .Timeout
	muts[2].status = .Survived
	res.mutants = muts[:]
	res.ok = true
	res.summary = compute_mutate_summary(res.mutants, files_analyzed = 1, duration_ms = 123)
	testing.expect(t, res.summary.has_score, "summary has score")
	testing.expect_value(t, res.summary.score, 50.0) // (1+1)/(1+1+1+1) = 50%

	b_compact, _ := strings.builder_make(0, 512, alloc)
	defer strings.builder_destroy(&b_compact)
	format_mutate_result(strings.to_writer(&b_compact), &res, false)
	compact_str := strings.to_string(b_compact)
	testing.expect(t, strings.contains(compact_str, "mutate: score=50.0%"), "compact summary header")
	testing.expect(t, strings.contains(compact_str, "SURVIVED src/math.ts:7:9 [equality] n > 0 -> n >= 0 (tests=1)"), "compact survived line")
	testing.expect(t, strings.contains(compact_str, "NO_COVERAGE src/math.ts:11:9 [arithmetic] x * 2 -> x / 2 (tests=0)"), "compact no_coverage line")
	testing.expect(t, !strings.contains(compact_str, "2 + 3"), "killed mutants omitted from compact actionable list")

	b_jsonl, _ := strings.builder_make(0, 1024, alloc)
	defer strings.builder_destroy(&b_jsonl)
	format_mutate_result(strings.to_writer(&b_jsonl), &res, true)
	jsonl_str := strings.to_string(b_jsonl)

	// Parse EVERY JSONL line strictly with `packages/json`!
	parse_a: arena.Arena
	testing.expect(t, arena.init(&parse_a, {mode = .Growing_VM, reserve_size = 256 * mem.Kilobyte}) == nil, "parse arena")
	defer arena.destroy(&parse_a)

	mutant_lines := 0
	summary_lines := 0
	it := jsonl_str
	for line in strings.split_lines_iterator(&it) {
		trimmed := strings.trim_space(line)
		if len(trimmed) == 0 {
			continue
		}
		arena.reset(&parse_a)
		p := json.parse_string(&parse_a, trimmed, nil, json.Parse_Options{max_depth = 32})
		testing.expect(t, !p.has_errors && p.doc != nil && p.doc.has_root, "every JSONL line must be strict valid JSON")
		obj, is_obj := json.value_object(&p.doc.root)
		testing.expect(t, is_obj, "JSONL line is object")
		typ, _ := json.object_get_string(obj, "type")
		if typ == "mutate_mutant" {
			mutant_lines += 1
		} else if typ == "mutate_summary" {
			summary_lines += 1
		}
	}
	testing.expect_value(t, mutant_lines, 4)
	testing.expect_value(t, summary_lines, 1)
}

// =============================================================================
// 9. Live Node v22 E2E: Generated Scripts Syntax + Real Schemata Execution +
//    Dry-Run staticHits + Kill + Survive + Infinite-Loop PGID Kill (Zero Zombies!)
// =============================================================================

@(test)
test_live_node_v22_schemata_execution_and_pgid_timeout :: proc(t: ^testing.T) {
	alloc := context.allocator
	node_bin, has_node := _resolve_node_executable("", alloc)
	if !has_node {
		return
	}
	defer delete(node_bin, alloc)

	tmp_dir := _make_temp_test_dir(t, "node_e2e", alloc)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	// 1. Verify all 3 generated ESM helper scripts pass `node --check` cleanly!
	sb_files, sbf_ok := write_mutate_sandbox_files(tmp_dir, tmp_dir, "", nil, alloc)
	testing.expect(t, sbf_ok, "write_mutate_sandbox_files")
	defer mutate_sandbox_files_destroy(&sb_files)

	scripts_to_check := [3]string{sb_files.setup_path, sb_files.config_path, sb_files.worker_path}
	for sc_path in scripts_to_check {
		argv := [3]string{node_bin, "--check", sc_path}
		pr := test_core.run_command_with_pgid_timeout(test_core.Proc_Options{
			argv       = argv[:],
			timeout_ms = 5000,
		}, alloc)
		testing.expect(t, pr.err == .None && pr.exit_code == 0, "generated .mjs script must pass `node --check`")
	}

	// 2. Collect real AST mutants & generate REAL schemata for a JS module under test!
	sut_src := `const STATIC_BASE = 2 + 3;

export function add(a, b) {
	return a + b + STATIC_BASE;
}

export function isPositive(n) {
	return n > 0;
}

export function neverCalled(x) {
	return x * 2;
}

export function sumTo(n) {
	let total = 0;
	for (let i = 0; i < n; i++) {
		total += i;
	}
	return total;
}
`
	out_arena: arena.Arena
	testing.expect(t, arena.init(&out_arena, {mode = .Growing_VM, reserve_size = 1 * mem.Megabyte}) == nil, "arena")
	defer arena.destroy(&out_arena)

	mutants := make([dynamic]Mutant, 0, 32, alloc)
	defer delete(mutants)
	next_id: u32 = 1
	testing.expect(
		t,
		collect_mutants_for_source(
			&out_arena,
			"sut.mjs",
			"/tmp/sut.mjs",
			sut_src,
			.MJS,
			{.Arithmetic, .Equality, .Update},
			&next_id,
			&mutants,
			alloc,
		),
		"collect sut mutants",
	)

	// Locate specific mutant IDs to exercise every execution outcome!
	id_static: u32 = 0      // `2 + 3` -> `2 - 3` (static module-load hit!)
	id_kill: u32 = 0        // `a + b` -> `a - b` (killed by add test!)
	id_survive: u32 = 0     // `n > 0` -> `n >= 0` (survives weak test isPositive(5) === true!)
	id_uncovered: u32 = 0   // `x * 2` -> `x / 2` (neverCalled -> No_Coverage!)
	id_inf_loop: u32 = 0    // `i++` -> `i--` (infinite loop -> PGID timeout kill!)

	for m in mutants {
		if m.original == "2 + 3" && m.replacement == "2 - 3" {
			id_static = m.id
		} else if m.original == "a + b" && m.replacement == "a - b" {
			id_kill = m.id
		} else if m.original == "n > 0" && m.replacement == "n >= 0" {
			id_survive = m.id
		} else if m.original == "x * 2" && m.replacement == "x / 2" {
			id_uncovered = m.id
		} else if m.original == "i++" && m.replacement == "i--" {
			id_inf_loop = m.id
		}
	}
	testing.expect(t, id_static > 0 && id_kill > 0 && id_survive > 0 && id_uncovered > 0 && id_inf_loop > 0, "located all 5 target mutants")

	schemata, active_cnt, sch_ok := generate_schemata(sut_src, mutants[:], alloc)
	defer delete(schemata, alloc)
	testing.expect(t, sch_ok && active_cnt == len(mutants), "schemata generated")
	testing.expect(t, validate_schemata_syntax("sut.mjs", schemata, .MJS, alloc), "schemata parses cleanly")

	sut_file, _ := _join_path_alloc(tmp_dir, "sut.schemata.mjs", alloc)
	defer delete(sut_file, alloc)
	testing.expect(t, os.write_entire_file(sut_file, schemata) == nil, "write sut.schemata.mjs")

	// 3. Run real dry-run in Node v22 verifying `globalThis.__mm` captures staticHits & perTestHits!
	dry_driver_path, _ := _join_path_alloc(tmp_dir, "dry-driver.mjs", alloc)
	defer delete(dry_driver_path, alloc)
	dry_cov_out, _ := _join_path_alloc(tmp_dir, "dry-cov.ndjson", alloc)
	defer delete(dry_cov_out, alloc)

	db, _ := strings.builder_make(0, 1024, alloc)
	defer strings.builder_destroy(&db)
	dw := strings.to_writer(&db)
	_, _ = strings.write_string(&db, `import assert from 'node:assert/strict';
import fs from 'node:fs';
const staticHits = new Set();
const perTest = new Map();
let cur = null;
globalThis.__mm = (id) => {
	if (cur === null) staticHits.add(id);
	else {
		if (!perTest.has(cur)) perTest.set(cur, new Set());
		perTest.get(cur).add(id);
	}
	return false;
};
const sut = await import(`)
	_ = test_core.write_json_string(dw, sut_file)
	_, _ = strings.write_string(&db, `);
cur = 'adds';
assert.equal(sut.add(2, 3), 10);
cur = null;
cur = 'positive';
assert.equal(sut.isPositive(5), true);
cur = null;
cur = 'sum';
assert.equal(sut.sumTo(4), 6);
cur = null;
const lines = [JSON.stringify({ type: 'static', ids: Array.from(staticHits) })];
for (const [name, set] of perTest.entries()) {
	lines.push(JSON.stringify({ type: 'test', file: 'sut.test.mjs', name, duration_ms: 5, ids: Array.from(set) }));
}
fs.writeFileSync(`)
	_ = test_core.write_json_string(dw, dry_cov_out)
	_, _ = strings.write_string(&db, `, lines.join('\n') + '\n');` + "\n")
	testing.expect(t, os.write_entire_file(dry_driver_path, strings.to_string(db)) == nil, "write dry driver")

	dry_argv := [2]string{node_bin, dry_driver_path}
	dry_pr := test_core.run_command_with_pgid_timeout(test_core.Proc_Options{
		argv       = dry_argv[:],
		timeout_ms = 5000,
	}, alloc)
	testing.expect(t, dry_pr.err == .None && dry_pr.exit_code == 0, "live Node dry-run passed")

	dry_cov, cov_ok := parse_dry_run_coverage_dir(dry_cov_out, tmp_dir, alloc)
	defer dry_run_coverage_destroy(&dry_cov)
	testing.expect(t, cov_ok, "parsed live Node dry-run coverage")

	cov_ms := apply_dry_run_coverage(&out_arena, mutants[:], &dry_cov, alloc)
	defer delete(cov_ms, alloc)

	for m in mutants {
		if m.id == id_static {
			testing.expect(t, m.is_static_hit, "STATIC_BASE mutant recorded in staticHits")
		} else if m.id == id_kill || m.id == id_survive || m.id == id_inf_loop {
			testing.expect_value(t, m.status, Mutant_Status.Pending)
			testing.expect(t, len(m.covering_tests) > 0, "covered mutant has covering_tests")
		} else if m.id == id_uncovered {
			testing.expect_value(t, m.status, Mutant_Status.No_Coverage)
		}
	}

	// 4. Exercise Warm_Worker_Proc PGID runner on live Node v22:
	//    - Mutant kill (id_kill) -> status="killed"
	//    - Mutant survive (id_survive) -> status="survived"
	//    - Infinite-loop mutant (id_inf_loop) + grandchild sleep -> Timeout -> warm_worker_kill_pgid -> ZERO zombies/orphans!
	//    - Respawn fresh warm worker and verify subsequent mutant still runs cleanly!
	warm_driver_path, _ := _join_path_alloc(tmp_dir, "warm-driver.mjs", alloc)
	defer delete(warm_driver_path, alloc)
	warm_stderr, _ := _join_path_alloc(tmp_dir, "warm.stderr.log", alloc)
	defer delete(warm_stderr, alloc)

	wb, _ := strings.builder_make(0, 1024, alloc)
	defer strings.builder_destroy(&wb)
	ww := strings.to_writer(&wb)
	_, _ = strings.write_string(&wb, `import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import readline from 'node:readline';
const PROTO = `)
	_ = test_core.write_json_string(ww, WARM_PROTO_PREFIX)
	_, _ = strings.write_string(&wb, `;
let activeId = 0;
globalThis.__mm = (id) => id === activeId;
const sut = await import(`)
	_ = test_core.write_json_string(ww, sut_file)
	_, _ = strings.write_string(&wb, `);
process.stdout.write(PROTO + JSON.stringify({ ready: true }) + '\n');
const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
for await (const raw of rl) {
	const line = raw.trim();
	if (!line) continue;
	const task = JSON.parse(line);
	if (task.quit) break;
	activeId = task.id;
	console.log('running mutant', activeId);
	if (task.spawn_grandchild) {
		spawn(process.execPath, ['-e', 'setInterval(() => {}, 1000)'], { stdio: 'ignore' });
	}
	try {
		assert.equal(sut.add(2, 3), 10);
		assert.equal(sut.isPositive(5), true);
		assert.equal(sut.sumTo(4), 6);
		process.stdout.write(PROTO + JSON.stringify({ id: activeId, status: 'survived', killing_test: '', duration_ms: 2 }) + '\n');
	} catch (err) {
		process.stdout.write(PROTO + JSON.stringify({ id: activeId, status: 'killed', killing_test: 'sut_assert', duration_ms: 2 }) + '\n');
	}
}
process.exit(0);
`)
	testing.expect(t, os.write_entire_file(warm_driver_path, strings.to_string(wb)) == nil, "write warm driver")

	warm_argv := [2]string{node_bin, warm_driver_path}
	w, w_ok := warm_worker_start(Warm_Worker_Options{
		argv        = warm_argv[:],
		working_dir = tmp_dir,
		stderr_path = warm_stderr,
	}, alloc)
	testing.expect(t, w_ok && w.alive && w.pgid > 0, "warm worker started")

	ready_payload, r_st := warm_worker_read_proto_line(&w, 5000, alloc)
	testing.expect_value(t, r_st, Warm_Read_Status.Ok)
	testing.expect(t, _parse_worker_ready_flag(ready_payload), "worker ready")
	delete(ready_payload, alloc)

	// (a) Kill mutant (`a + b` -> `a - b`).
	req_kill := fmt.aprintf("%s%d%s", `{"id":`, id_kill, "}\n", allocator = alloc)
	defer delete(req_kill, alloc)
	testing.expect(t, warm_worker_write_line(&w, req_kill), "send kill task")
	rep_kill, st_kill := warm_worker_read_proto_line(&w, 5000, alloc)
	testing.expect_value(t, st_kill, Warm_Read_Status.Ok)
	mst_k, kt_k, em_k, _, ok_k := _parse_worker_mutant_reply(rep_kill, alloc)
	delete(rep_kill, alloc)
	testing.expect(t, ok_k, "parsed kill reply")
	testing.expect_value(t, mst_k, Mutant_Status.Killed)
	testing.expect_value(t, kt_k, "sut_assert")
	delete(kt_k, alloc)
	if len(em_k) > 0 {
		delete(em_k, alloc)
	}

	// (b) Survive mutant (`n > 0` -> `n >= 0`) on the SAME warm worker!
	req_surv := fmt.aprintf("%s%d%s", `{"id":`, id_survive, "}\n", allocator = alloc)
	defer delete(req_surv, alloc)
	testing.expect(t, warm_worker_write_line(&w, req_surv), "send survive task")
	rep_surv, st_surv := warm_worker_read_proto_line(&w, 5000, alloc)
	testing.expect_value(t, st_surv, Warm_Read_Status.Ok)
	mst_s, kt_s, em_s, _, ok_s := _parse_worker_mutant_reply(rep_surv, alloc)
	delete(rep_surv, alloc)
	testing.expect(t, ok_s, "parsed survive reply")
	testing.expect_value(t, mst_s, Mutant_Status.Survived)
	if len(kt_s) > 0 {
		delete(kt_s, alloc)
	}
	if len(em_s) > 0 {
		delete(em_s, alloc)
	}

	// (c) Infinite-loop mutant (`i++` -> `i--`) + orphan grandchild -> Timeout -> PGID kill -> ZERO zombies!
	killed_pgid := w.pgid
	req_inf := fmt.aprintf("%s%d%s", `{"id":`, id_inf_loop, `,"spawn_grandchild":true}` + "\n", allocator = alloc)
	defer delete(req_inf, alloc)
	testing.expect(t, warm_worker_write_line(&w, req_inf), "send inf-loop task")
	_, st_inf := warm_worker_read_proto_line(&w, 250, alloc)
	testing.expect_value(t, st_inf, Warm_Read_Status.Timeout)

	warm_worker_kill_pgid(&w, 100)
	warm_worker_close(&w)

	testing.expect(t, !test_core.pgid_is_alive(killed_pgid), "PGID kill must leave ZERO live processes or zombies")

	// (d) Respawn fresh warm worker and confirm clean continuation + graceful quit!
	w2, w2_ok := warm_worker_start(Warm_Worker_Options{
		argv        = warm_argv[:],
		working_dir = tmp_dir,
		stderr_path = warm_stderr,
	}, alloc)
	testing.expect(t, w2_ok && w2.alive, "respawned fresh warm worker")
	ready2, r2_st := warm_worker_read_proto_line(&w2, 5000, alloc)
	testing.expect_value(t, r2_st, Warm_Read_Status.Ok)
	testing.expect(t, _parse_worker_ready_flag(ready2), "respawned worker ready")
	delete(ready2, alloc)

	testing.expect(t, warm_worker_write_line(&w2, req_kill), "send task to respawned worker")
	rep_k2, st_k2 := warm_worker_read_proto_line(&w2, 5000, alloc)
	testing.expect_value(t, st_k2, Warm_Read_Status.Ok)
	mst_k2, kt_k2, em_k2, _, ok_k2 := _parse_worker_mutant_reply(rep_k2, alloc)
	delete(rep_k2, alloc)
	testing.expect(t, ok_k2 && mst_k2 == .Killed, "respawned worker killed mutant")
	delete(kt_k2, alloc)
	if len(em_k2) > 0 {
		delete(em_k2, alloc)
	}

	_ = warm_worker_write_line(&w2, `{"quit":true}` + "\n")
	warm_worker_close(&w2)
}

// =============================================================================
// 10. Target Discovery (Include/Exclude/Changed-Only) + Error Diagnostics
// =============================================================================

@(test)
test_target_discovery_and_diagnostics :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_dir := _make_temp_test_dir(t, "discover", alloc)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	src_dir, _ := _join_path_alloc(tmp_dir, "src", alloc)
	defer delete(src_dir, alloc)
	testing.expect(t, os.make_directory_all(src_dir) == nil, "mkdir src")

	f_a, _ := _join_path_alloc(tmp_dir, "src/a.ts", alloc)
	f_b, _ := _join_path_alloc(tmp_dir, "src/b.svelte", alloc)
	f_test, _ := _join_path_alloc(tmp_dir, "src/a.test.ts", alloc)
	f_dts, _ := _join_path_alloc(tmp_dir, "src/types.d.ts", alloc)
	defer {
		delete(f_a, alloc)
		delete(f_b, alloc)
		delete(f_test, alloc)
		delete(f_dts, alloc)
	}
	testing.expect(t, os.write_entire_file(f_a, "export const x = 1 + 2;\n") == nil, "write a.ts")
	testing.expect(t, os.write_entire_file(f_b, "<script>const y = 3 + 4;</script>\n") == nil, "write b.svelte")
	testing.expect(t, os.write_entire_file(f_test, "test('a', () => {});\n") == nil, "write a.test.ts")
	testing.expect(t, os.write_entire_file(f_dts, "export type T = number;\n") == nil, "write types.d.ts")

	// Default include `src/**` + exclude tests & .d.ts -> finds `src/a.ts` and `src/b.svelte`.
	tgts, tok := discover_target_files(tmp_dir, nil, nil, nil, false, nil, alloc)
	defer destroy_target_files(&tgts, alloc)
	testing.expect(t, tok, "discover ok")
	testing.expect_value(t, len(tgts), 2)
	testing.expect_value(t, tgts[0].rel_path, "src/a.ts")
	testing.expect_value(t, tgts[1].rel_path, "src/b.svelte")

	// Changed-only filter keeps only `src/b.svelte`.
	changed := [1]string{"src/b.svelte"}
	tgts_ch, tok_ch := discover_target_files(tmp_dir, nil, nil, nil, true, changed[:], alloc)
	defer destroy_target_files(&tgts_ch, alloc)
	testing.expect(t, tok_ch, "discover changed ok")
	testing.expect_value(t, len(tgts_ch), 1)
	testing.expect_value(t, tgts_ch[0].rel_path, "src/b.svelte")

	// Invalid mutator returns X9425 cleanly.
	bad_muts := [1]string{"nonexistent_mutator"}
	bad_opts := default_mutate_options()
	bad_opts.project_root = tmp_dir
	bad_opts.mutators = bad_muts[:]
	bad_res := run_mutate(bad_opts, alloc)
	defer mutate_result_destroy(&bad_res)
	testing.expect(t, !bad_res.ok, "invalid mutator fails")
	testing.expect_value(t, len(bad_res.diagnostics), 1)
	testing.expect_value(t, bad_res.diagnostics[0].code, DIAG_X_MUTATE_INVALID_OPTS)

	// Missing runner returns X9422 cleanly (zero disk pollution).
	no_runner_opts := default_mutate_options()
	no_runner_opts.project_root = tmp_dir
	no_runner_opts.type_check = false
	no_runner_opts.use_cache = false
	nr_res := run_mutate(no_runner_opts, alloc)
	defer mutate_result_destroy(&nr_res)
	testing.expect(t, !nr_res.ok, "missing runner fails")
	testing.expect(t, len(nr_res.diagnostics) >= 1, "has runner diagnostic")
	testing.expect_value(t, nr_res.diagnostics[0].code, DIAG_X_MUTATE_RUNNER_UNAVAIL)
	testing.expect(t, len(nr_res.mutants) >= 2, "mutants were still collected before runner check")
}

// =============================================================================
// 11. Red-Team Regression: AST Edge Cases, Token Merging, Delete, Enum, Regex,
//     Numeric Optional Chain, Case-Insensitive Mutator Names, Duplicate Bool,
//     Type-Only Block, and Parse-Error Guard (P0-4/5/6, P2-1/2/3/4/8)
// =============================================================================

@(test)
test_redteam_ast_and_schemata_edge_cases :: proc(t: ^testing.T) {
	alloc := context.allocator
	out_arena: arena.Arena
	testing.expect(t, arena.init(&out_arena, {mode = .Growing_VM, reserve_size = 2 * mem.Megabyte}) == nil, "arena init")
	defer arena.destroy(&out_arena)

	// P0-4, P0-5, P0-6, P2-1, P2-2, P2-4 combined in one realistic TypeScript fixture.
	src := `
enum Color {
	Red = 1,
	Blue = 2 + 3,
}

const enum ConstColor {
	A = 1 + 1,
}

class Parent {
	slice(n: number) { return [n]; }
}

class Child extends Parent {
	run(a: number, b: number, c: number, obj: any) {
		const coal = a ?? b ?? c;
		const m1 = a+-b;
		const m2 = a-+b;
		const m3 = a*/*c*/b;
		const m4 = a*/re/.source.length;
		const m5 = -+a;
		const sup = super.slice(1);
		delete obj?.prop;
		delete (obj?.nested?.prop);
		const keepOpt = obj?.prop;
		const numOpt = 1?.toString();
		const validRe = /^\d+$/;
		if (true) {
			type LocalOnly = number;
			interface UnusedLocal { k: string }
		}
		const ternTrue = true ? a : b;
		return [coal, m1, m2, m3, m4, m5, sup, keepOpt, numOpt, validRe, ternTrue, Color.Red, ConstColor.A];
	}
	typeOnlyMethod() {
		type OnlyAlias = string;
		interface OnlyIface { v: number }
	}
}
`
	mutants := make([dynamic]Mutant, 0, 128, alloc)
	defer delete(mutants)

	next_id: u32 = 1
	ok := collect_mutants_for_source(&out_arena, "src/edge.ts", "/tmp/src/edge.ts", src, .TS, ALL_MUTATORS, &next_id, &mutants, alloc)
	testing.expect(t, ok, "collect edge.ts")

	// P0-4: `a ?? b ?? c` MUST parenthesize `a ?? b` -> `(a ?? b) && c` (NEVER `a ?? b && c`!).
	testing.expect(t, _has_exact_mutant(mutants[:], "logical", "a ?? b ?? c", "(a ?? b) && c"), "P0-4 chained ?? parenthesized")
	testing.expect(t, !_has_exact_mutant(mutants[:], "logical", "a ?? b ?? c", "a ?? b && c"), "P0-4 unparenthesized ?? && forbidden")

	// P0-5: Regular TS `enum Color` MUST be skipped unconditionally (0 mutants on `2 + 3` or `1 + 1`).
	testing.expect(t, !_has_mutant(mutants[:], "arithmetic", "2 + 3", ""), "P0-5 regular TS enum skipped")
	testing.expect(t, !_has_mutant(mutants[:], "arithmetic", "1 + 1", ""), "P0-5 const TS enum skipped")

	// P0-5: `super.slice(1)` MUST NOT produce `(super)` mutant.
	for m in mutants {
		if m.mutator == "method_expr" {
			testing.expect(t, !strings.contains(m.original, "super.slice"), "P0-5 super.slice(1) must be skipped")
		}
	}

	// P0-5: Token-merging checks — no `--`, `++`, or `//` created from `a+-b`, `a-+b`, `a*/*c*/b`, `a*/re/`, `-+a`.
	for m in mutants {
		if m.mutator == "arithmetic" {
			if m.original == "a+-b" {
				testing.expect(t, !strings.contains(m.replacement, "--"), "P0-5 a+-b must not merge to --")
			}
			if m.original == "a-+b" {
				testing.expect(t, !strings.contains(m.replacement, "++"), "P0-5 a-+b must not merge to ++")
			}
			if m.original == "a*/*c*/b" {
				testing.expect(t, !strings.contains(m.replacement, "//"), "P0-5 a*/*c*/b must not merge to //")
			}
		} else if m.mutator == "unary" {
			if m.original == "-+a" {
				testing.expect(t, !strings.contains(m.replacement, "++"), "P0-5 -+a must not merge to ++")
			}
		}
	}

	// P0-6: `delete obj?.prop` & `delete (obj?.nested?.prop)` MUST NOT get optional_chain mutants,
	// while `const keepOpt = obj?.prop` MUST still be mutated!
	delete_line_1: u32 = 0
	delete_line_2: u32 = 0
	keep_line: u32 = 0
	{
		ln: u32 = 1
		s := src
		for line in strings.split_lines_iterator(&s) {
			if strings.contains(line, "delete obj?.prop") {
				delete_line_1 = ln
			} else if strings.contains(line, "delete (obj?.nested?.prop)") {
				delete_line_2 = ln
			} else if strings.contains(line, "const keepOpt = obj?.prop") {
				keep_line = ln
			}
			ln += 1
		}
	}
	testing.expect(t, delete_line_1 > 0 && delete_line_2 > 0 && keep_line > 0, "found delete/keep lines")
	found_keep_opt := false
	for m in mutants {
		if m.mutator == "optional_chain" {
			testing.expect(t, m.line != delete_line_1, "P0-6 delete obj?.prop skipped")
			testing.expect(t, m.line != delete_line_2, "P0-6 delete (obj?.nested?.prop) skipped")
			if m.line == keep_line {
				found_keep_opt = true
			}
		}
	}
	testing.expect(t, found_keep_opt, "non-delete optional chain still collected")

	// P2-1: Annex-B `/^*a/` MUST NOT strip `^` into `/*a/`!
	{
		annex_lit := ast.RegExp_Literal{raw = "/^*a/"}
		re_muts := generate_regex_mutations(&annex_lit, alloc)
		defer {
			for r in re_muts {
				delete(r, alloc)
			}
			delete(re_muts)
		}
		for r in re_muts {
			testing.expect(t, !strings.has_prefix(r, "/*"), "P2-1 Annex-B /^*a/ must not turn into /*a/")
		}
	}

	// P2-2: `1?.toString()` -> `1 .toString()` (space before dot prevents number literal SyntaxError).
	testing.expect(t, _has_exact_mutant(mutants[:], "optional_chain", "1?.toString()", "1 .toString()"), "P2-2 1?.toString() -> 1 .toString()")

	// P2-4: Type-only blocks (`if (true) { type LocalOnly... }` and `typeOnlyMethod() { ... }`)
	// MUST NOT emit `.Block` mutants!
	for m in mutants {
		if m.mutator == "block" {
			testing.expect(t, !strings.contains(m.original, "OnlyAlias"), "P2-4 type-only method block skipped")
		}
	}

	// P2-4: `if (true)` and `true ? a : b` MUST NOT emit duplicate `.Boolean` mutants alongside `.Conditional`,
	// and the type-only `if (true)` body block MUST NOT emit a `.Block` mutant.
	if_true_line: u32 = 0
	tern_true_line: u32 = 0
	{
		ln: u32 = 1
		s := src
		for line in strings.split_lines_iterator(&s) {
			if strings.contains(line, "if (true)") {
				if_true_line = ln
			} else if strings.contains(line, "const ternTrue = true ?") {
				tern_true_line = ln
			}
			ln += 1
		}
	}
	for m in mutants {
		if m.line == if_true_line {
			testing.expect(t, m.mutator != "boolean", "P2-4 no duplicate boolean mutant on if (true)")
			testing.expect(t, m.mutator != "block", "P2-4 type-only if-body block skipped")
		}
		if m.line == tern_true_line {
			testing.expect(t, m.mutator != "boolean", "P2-4 no duplicate boolean mutant on direct ternary test")
		}
	}

	// Entire generated schemata MUST re-parse cleanly with 0 errors!
	schemata, active_cnt, sch_ok := generate_schemata(src, mutants[:], alloc)
	defer delete(schemata, alloc)
	testing.expect(t, sch_ok && active_cnt == len(mutants), "edge schemata generated")
	testing.expect(t, validate_schemata_syntax("src/edge.ts", schemata, .TS, alloc), "P0-4/5/6/P2-1/2 edge schemata parses with 0 errors")

	// P2-3: Case-insensitive `mutator_family_from_name` & `parse_mutator_filter`.
	f1, ok1 := mutator_family_from_name("Arithmetic")
	testing.expect(t, ok1 && f1 == .Arithmetic, "P2-3 Arithmetic case-insensitive")
	f2, ok2 := mutator_family_from_name("OPTIONAL_CHAIN")
	testing.expect(t, ok2 && f2 == .Optional_Chain, "P2-3 OPTIONAL_CHAIN case-insensitive")
	f3, ok3 := mutator_family_from_name("Method_Expr")
	testing.expect(t, ok3 && f3 == .Method_Expr, "P2-3 Method_Expr case-insensitive")
	names := [2]string{"ALL", "Boolean"}
	fset, bad, f_ok := resolve_mutator_set(names[:])
	testing.expect(t, f_ok && bad == "" && fset == ALL_MUTATORS, "P2-3 ALL case-insensitive")

	// P2-8: Source with non-fatal syntax error (`has_errors == true`) MUST skip collection cleanly.
	broken_src := "export function broken( { return 1 + 2; }\n"
	broken_muts := make([dynamic]Mutant, 0, 8, alloc)
	defer delete(broken_muts)
	bnid: u32 = 1
	testing.expect(t, !collect_mutants_for_source(&out_arena, "src/broken.ts", "/tmp/src/broken.ts", broken_src, .TS, ALL_MUTATORS, &bnid, &broken_muts, alloc), "P2-8 parse error returns false")
	testing.expect_value(t, len(broken_muts), 0)
}

// =============================================================================
// 12. Red-Team Regression: Svelte 5 `$effect.pending`, `$props.id`, `$inspect(...).with(...)` (P1-7)
// =============================================================================

@(test)
test_redteam_svelte5_runes_and_inspect_with :: proc(t: ^testing.T) {
	alloc := context.allocator
	out_arena: arena.Arena
	testing.expect(t, arena.init(&out_arena, {mode = .Growing_VM, reserve_size = 1 * mem.Megabyte}) == nil, "arena init")
	defer arena.destroy(&out_arena)

	src := `<script lang="ts">
const uid = $props.id();
let count = $state(1 + 2);
const pending = $effect.pending();
$inspect(count).with((type, value) => {
	if (type === "update" && value > 0) {
		return value + 99;
	}
	return 0;
});
$inspect.trace("debug_trace");
const out = count * 3;
</script>
<p>{uid}:{pending}:{out}</p>
`
	mutants := make([dynamic]Mutant, 0, 32, alloc)
	defer delete(mutants)
	next_id: u32 = 1
	testing.expect(t, collect_mutants_for_source(&out_arena, "src/Runes.svelte", "/tmp/src/Runes.svelte", src, .Svelte, ALL_MUTATORS, &next_id, &mutants, alloc), "collect runes.svelte")

	// Regular expressions outside `$inspect` MUST still be collected.
	testing.expect(t, _has_exact_mutant(mutants[:], "arithmetic", "1 + 2", "1 - 2"), "$state arg mutated")
	testing.expect(t, _has_exact_mutant(mutants[:], "arithmetic", "count * 3", "count / 3"), "regular arithmetic mutated")

	// Rune heads (`$props.id`, `$effect.pending`, `$inspect`, `$inspect.trace`) AND entire `$inspect(...).with(...)` callback MUST NEVER be mutated!
	for m in mutants {
		testing.expect(t, !strings.contains(m.original, "$props"), "P1-7 never mutate $props.id")
		testing.expect(t, !strings.contains(m.original, "$effect"), "P1-7 never mutate $effect.pending")
		testing.expect(t, !strings.contains(m.original, "$inspect"), "P1-7 never mutate $inspect")
		testing.expect(t, !strings.contains(m.original, "debug_trace"), "P1-7 never mutate $inspect.trace arg")
		testing.expect(t, !strings.contains(m.original, "value + 99"), "P1-7 never mutate inside $inspect().with() callback")
		testing.expect(t, !strings.contains(m.original, "update"), "P1-7 never mutate string inside $inspect().with() callback")
	}

	sch, cnt, sch_ok := generate_schemata(src, mutants[:], alloc)
	defer delete(sch, alloc)
	testing.expect(t, sch_ok && cnt > 0, "runes schemata ok")
	testing.expect(t, validate_schemata_syntax("src/Runes.svelte", sch, .Svelte, alloc), "runes schemata valid")
}

// =============================================================================
// 13. Red-Team Regression: Type-Filter Multi-Line Shift Remapping, Expr Paren
//     Wrapping (`return!flag`), and `.svelte` / `.astro` SFC Support (P0-4/10, P1-4/8)
// =============================================================================

@(test)
test_redteam_type_filter_multiline_and_sfc :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_dir := _make_temp_test_dir(t, "tf_redteam", alloc)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	tf_ctx: Type_Filter_Context
	testing.expect(t, type_filter_init(&tf_ctx, tmp_dir, alloc), "type_filter_init")
	defer type_filter_destroy(&tf_ctx)

	out_arena: arena.Arena
	testing.expect(t, arena.init(&out_arena, {mode = .Growing_VM, reserve_size = 2 * mem.Megabyte}) == nil, "arena init")
	defer arena.destroy(&out_arena)

	// 1. Multi-line mutants ABOVE a pre-existing baseline TS error + `return!flag` keyword spacing!
	ts_path, _ := _join_path_alloc(tmp_dir, "multiline.ts", alloc)
	defer delete(ts_path, alloc)
	ts_src := `export function makeObj(): Record<string, number> {
	return {
		a: 1,
		b: 2,
		c: 3,
	};
}
export function invert(flag: boolean): boolean {
	return!flag;
}
export function badConcat(a: string, b: string): string {
	return a + b;
}
// Pre-existing baseline error BELOW multi-line object mutant!
export const preExistingErr: number = "still_broken";
`
	testing.expect(t, os.write_entire_file(ts_path, ts_src) == nil, "write multiline.ts")

	ts_muts := make([dynamic]Mutant, 0, 16, alloc)
	defer delete(ts_muts)
	nid: u32 = 1
	testing.expect(t, collect_mutants_for_source(&out_arena, "multiline.ts", ts_path, ts_src, .TS, {.Object, .Unary, .Arithmetic}, &nid, &ts_muts, alloc), "collect multiline.ts")

	filtered := type_filter_file_mutants(&tf_ctx, ts_path, ts_src, .TS, ts_muts[:], alloc)
	testing.expect_value(t, filtered, 1)

	found_obj := false
	found_inv := false
	found_bad := false
	for m in ts_muts {
		if m.mutator == "object" {
			found_obj = true
			testing.expect_value(t, m.status, Mutant_Status.Pending)
		} else if m.mutator == "unary" && m.original == "!flag" {
			found_inv = true
			testing.expect_value(t, m.status, Mutant_Status.Pending)
		} else if m.mutator == "arithmetic" && m.original == "a + b" {
			found_bad = true
			testing.expect_value(t, m.status, Mutant_Status.Compile_Error)
		}
	}
	testing.expect(t, found_obj && found_inv && found_bad, "verified multi-line object, return!flag, and string arithmetic")

	// 2. P1-8: Svelte `<script lang="ts">` type-filter support!
	sv_path, _ := _join_path_alloc(tmp_dir, "Comp.svelte", alloc)
	defer delete(sv_path, alloc)
	sv_src := `<script lang="ts">
export function joinStr(a: string, b: string): string {
	return a + b;
}
export function addNum(x: number, y: number): number {
	return x + y;
}
</script>
<div>{joinStr("a", "b")}:{addNum(1, 2)}</div>
`
	testing.expect(t, os.write_entire_file(sv_path, sv_src) == nil, "write Comp.svelte")

	sv_muts := make([dynamic]Mutant, 0, 16, alloc)
	defer delete(sv_muts)
	testing.expect(t, collect_mutants_for_source(&out_arena, "Comp.svelte", sv_path, sv_src, .Svelte, {.Arithmetic}, &nid, &sv_muts, alloc), "collect Comp.svelte")
	testing.expect_value(t, len(sv_muts), 2)

	sv_filtered := type_filter_file_mutants(&tf_ctx, sv_path, sv_src, .Svelte, sv_muts[:], alloc)
	testing.expect_value(t, sv_filtered, 1)
	for m in sv_muts {
		if m.original == "a + b" {
			testing.expect_value(t, m.status, Mutant_Status.Compile_Error)
		} else if m.original == "x + y" {
			testing.expect_value(t, m.status, Mutant_Status.Pending)
		}
	}

	// Plain JS `.svelte` (no `lang="ts"`) must safely skip type-filtering (returns 0).
	sv_js_path, _ := _join_path_alloc(tmp_dir, "Plain.svelte", alloc)
	defer delete(sv_js_path, alloc)
	sv_js_src := "<script>\nexport const x = 1 + 2;\n</script>\n<p>{x}</p>\n"
	testing.expect(t, os.write_entire_file(sv_js_path, sv_js_src) == nil, "write Plain.svelte")
	sv_js_muts := make([dynamic]Mutant, 0, 4, alloc)
	defer delete(sv_js_muts)
	testing.expect(t, collect_mutants_for_source(&out_arena, "Plain.svelte", sv_js_path, sv_js_src, .Svelte, {.Arithmetic}, &nid, &sv_js_muts, alloc), "collect Plain.svelte")
	testing.expect_value(t, type_filter_file_mutants(&tf_ctx, sv_js_path, sv_js_src, .Svelte, sv_js_muts[:], alloc), 0)

	// 3. P1-8: Astro TypeScript frontmatter type-filter support!
	as_path, _ := _join_path_alloc(tmp_dir, "Page.astro", alloc)
	defer delete(as_path, alloc)
	as_src := `---
function concat(a: string, b: string): string {
	return a + b;
}
function sum(x: number, y: number): number {
	return x + y;
}
const s = concat("hi", "!");
const n = sum(1, 2);
---
<p>{s}:{n}</p>
`
	testing.expect(t, os.write_entire_file(as_path, as_src) == nil, "write Page.astro")

	as_muts := make([dynamic]Mutant, 0, 16, alloc)
	defer delete(as_muts)
	testing.expect(t, collect_mutants_for_source(&out_arena, "Page.astro", as_path, as_src, .Astro, {.Arithmetic}, &nid, &as_muts, alloc), "collect Page.astro")
	testing.expect_value(t, len(as_muts), 2)

	as_filtered := type_filter_file_mutants(&tf_ctx, as_path, as_src, .Astro, as_muts[:], alloc)
	testing.expect_value(t, as_filtered, 1)
	for m in as_muts {
		if m.original == "a + b" {
			testing.expect_value(t, m.status, Mutant_Status.Compile_Error)
		} else if m.original == "x + y" {
			testing.expect_value(t, m.status, Mutant_Status.Pending)
		}
	}
}

// =============================================================================
// 14. Red-Team Regression: FD 0 Close Safety (P0-7) + Leading-`\n` Framing
//     After Unterminated `process.stdout.write('.')` (P0-9)
// =============================================================================

@(test)
test_redteam_worker_fd0_safety_and_stdout_framing :: proc(t: ^testing.T) {
	alloc := context.allocator

	// P0-7: Closing a zero-initialized `Warm_Worker_Proc{}` MUST NOT close FD 0!
	zero_w: Warm_Worker_Proc
	warm_worker_close(&zero_w)
	warm_worker_close(&zero_w)
	testing.expect(t, !zero_w.stdin_open && !zero_w.stdout_open && !zero_w.alive, "zero-init close safe")

	node_bin, has_node := _resolve_node_executable("", alloc)
	if !has_node {
		return
	}
	defer delete(node_bin, alloc)

	tmp_dir := _make_temp_test_dir(t, "framing", alloc)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	// P0-9: Worker writes unterminated progress dots `process.stdout.write('.')`
	// immediately before emitting the protocol line with leading `\n`.
	drv_path, _ := _join_path_alloc(tmp_dir, "noisy-worker.mjs", alloc)
	defer delete(drv_path, alloc)
	err_path, _ := _join_path_alloc(tmp_dir, "noisy.stderr.log", alloc)
	defer delete(err_path, alloc)

	sb, _ := strings.builder_make(0, 512, alloc)
	defer strings.builder_destroy(&sb)
	sw := strings.to_writer(&sb)
	_, _ = strings.write_string(&sb, "import readline from 'node:readline';\nconst PROTO = ")
	_ = test_core.write_json_string(sw, WARM_PROTO_PREFIX)
	_, _ = strings.write_string(&sb, `;
function emitProto(obj) { process.stdout.write('\n' + PROTO + JSON.stringify(obj) + '\n'); }
process.stdout.write('...startup-dots-no-newline...');
emitProto({ ready: true });
const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
for await (const raw of rl) {
	const t = JSON.parse(raw.trim());
	if (t.quit) break;
	process.stdout.write('.');
	emitProto({ id: t.id, status: 'killed', killing_test: 'dot_test', duration_ms: 3 });
}
process.exit(0);
`)
	testing.expect(t, os.write_entire_file(drv_path, strings.to_string(sb)) == nil, "write noisy worker")

	argv := [2]string{node_bin, drv_path}
	w, w_ok := warm_worker_start(Warm_Worker_Options{
		argv        = argv[:],
		working_dir = tmp_dir,
		stderr_path = err_path,
	}, alloc)
	testing.expect(t, w_ok && w.alive && w.stdin_open && w.stdout_open, "noisy worker started")

	ready, rst := warm_worker_read_proto_line(&w, 5000, alloc)
	testing.expect_value(t, rst, Warm_Read_Status.Ok)
	testing.expect(t, _parse_worker_ready_flag(ready), "P0-9 ready parsed cleanly after unterminated stdout write")
	delete(ready, alloc)

	testing.expect(t, warm_worker_write_line(&w, `{"id":7}` + "\n"), "write task")
	rep, st := warm_worker_read_proto_line(&w, 5000, alloc)
	testing.expect_value(t, st, Warm_Read_Status.Ok)
	mst, kt, em, _, ok_rep := _parse_worker_mutant_reply(rep, alloc)
	delete(rep, alloc)
	testing.expect(t, ok_rep && mst == .Killed && kt == "dot_test", "P0-9 reply parsed cleanly after '.' write")
	delete(kt, alloc)
	if len(em) > 0 {
		delete(em, alloc)
	}

	_ = warm_worker_write_line(&w, `{"quit":true}` + "\n")
	// P0-7: Double close must be completely idempotent and leave host FD 0 intact!
	warm_worker_close(&w)
	warm_worker_close(&w)
	testing.expect(t, !w.stdin_open && !w.stdout_open && !w.alive, "P0-7 double close idempotent")

	// Prove host stdin FD 0 wasn't corrupted by spawning a second worker successfully.
	w2, w2_ok := warm_worker_start(Warm_Worker_Options{
		argv        = argv[:],
		working_dir = tmp_dir,
		stderr_path = err_path,
	}, alloc)
	testing.expect(t, w2_ok && w2.alive, "second worker spawns cleanly after double close")
	r2, r2_st := warm_worker_read_proto_line(&w2, 5000, alloc)
	testing.expect_value(t, r2_st, Warm_Read_Status.Ok)
	delete(r2, alloc)
	_ = warm_worker_write_line(&w2, `{"quit":true}` + "\n")
	warm_worker_close(&w2)
}

// =============================================================================
// 15. Red-Team Regression: Cache Policy, Env Hash Inputs, Absolute Paths,
//     UTF-8 Safe Snippets, and Static+Per-Test Coverage Union (P1-3, P2-7/8)
// =============================================================================

@(test)
test_redteam_cache_policy_utf8_and_static_union :: proc(t: ^testing.T) {
	alloc := context.allocator

	// P1-3: `.Runtime_Error` (plus `.Pending` / `.Ignored`) MUST NEVER be cacheable!
	testing.expect(t, !is_cacheable_status(.Runtime_Error), "P1-3 Runtime_Error must NOT be cached")
	testing.expect(t, !is_cacheable_status(.Pending), "Pending not cached")
	testing.expect(t, !is_cacheable_status(.Ignored), "Ignored not cached")
	testing.expect(t, is_cacheable_status(.Killed), "Killed cacheable")
	testing.expect(t, is_cacheable_status(.Survived), "Survived cacheable")
	testing.expect(t, is_cacheable_status(.Timeout), "Timeout cacheable")
	testing.expect(t, is_cacheable_status(.No_Coverage), "No_Coverage cacheable")
	testing.expect(t, is_cacheable_status(.Compile_Error), "Compile_Error cacheable")

	tmp_dir := _make_temp_test_dir(t, "cache_redteam", alloc)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	// P1-3: `compute_env_hash` changes with timeout_ms, timeout_factor, vitest.config.mts, and explicit config_path.
	h_base := compute_env_hash(tmp_dir, "vitest", alloc, config_path = "", timeout_ms = 5000, timeout_factor = 3)
	h_tm := compute_env_hash(tmp_dir, "vitest", alloc, config_path = "", timeout_ms = 9000, timeout_factor = 3)
	h_tf := compute_env_hash(tmp_dir, "vitest", alloc, config_path = "", timeout_ms = 5000, timeout_factor = 6)
	testing.expect(t, h_base != h_tm, "P1-3 env hash reflects timeout_ms")
	testing.expect(t, h_base != h_tf, "P1-3 env hash reflects timeout_factor")

	vc_mts, _ := _join_path_alloc(tmp_dir, "vitest.config.mts", alloc)
	defer delete(vc_mts, alloc)
	testing.expect(t, os.write_entire_file(vc_mts, "export default {};\n") == nil, "write vitest.config.mts")
	h_with_cfg := compute_env_hash(tmp_dir, "vitest", alloc, config_path = "", timeout_ms = 5000, timeout_factor = 3)
	testing.expect(t, h_with_cfg != h_base, "P1-3 env hash covers vitest.config.mts")

	// P1-3: `compute_test_closure_hash` handles already-absolute paths without corrupting them.
	ext_test, _ := _join_path_alloc(tmp_dir, "abs.test.ts", alloc)
	defer delete(ext_test, alloc)
	testing.expect(t, os.write_entire_file(ext_test, "export const v = 1;\n") == nil, "write abs.test.ts")
	abs_arr := [1]string{ext_test}
	cls1 := compute_test_closure_hash(tmp_dir, "", "sut.ts", abs_arr[:], alloc)
	testing.expect(t, os.write_entire_file(ext_test, "export const v = 2;\n") == nil, "edit abs.test.ts")
	cls2 := compute_test_closure_hash(tmp_dir, "", "sut.ts", abs_arr[:], alloc)
	testing.expect(t, cls1 != cls2, "P1-3 absolute covering test path hashed directly")

	// P2-7: UTF-8 multi-byte snippet truncation MUST produce valid UTF-8 (zero mid-codepoint splits!).
	mb_str := `"äöü🚀🔥日本語テスト_extremely_long_utf8_snippet_that_exceeds_48_bytes_easily"`
	res: Mutate_Result
	testing.expect(t, _mutate_result_init_arena(&res, alloc), "init res arena")
	defer mutate_result_destroy(&res)
	utf8_muts := [1]Mutant{
		{id = 1, file_rel = "src/i18n.ts", line = 1, col = 1, mutator = "string", original = mb_str, replacement = `""`, status = .Survived},
	}
	res.mutants = utf8_muts[:]
	res.ok = true
	res.summary = compute_mutate_summary(res.mutants, 1, false, 10, 0)
	fb, _ := strings.builder_make(0, 256, alloc)
	defer strings.builder_destroy(&fb)
	format_mutate_result(strings.to_writer(&fb), &res, false)
	formatted := strings.to_string(fb)
	testing.expect(t, utf8.valid_string(formatted), "P2-7 compact snippet truncation must remain valid UTF-8")
	testing.expect(t, strings.contains(formatted, "..."), "P2-7 long UTF-8 snippet truncated with ellipsis")

	// P2-8: Mutant present in BOTH `staticHits` AND only 1 of 2 per-test files MUST run ALL test files!
	cov_file, _ := _join_path_alloc(tmp_dir, "union.ndjson", alloc)
	defer delete(cov_file, alloc)
	nd := `{"type":"static","ids":[1]}
{"type":"test","file":"a.test.ts","name":"t1","duration_ms":10,"ids":[1]}
{"type":"test","file":"b.test.ts","name":"t2","duration_ms":20,"ids":[2]}
`
	testing.expect(t, os.write_entire_file(cov_file, nd) == nil, "write union ndjson")
	dcov, dc_ok := parse_dry_run_coverage_dir(cov_file, tmp_dir, alloc)
	defer dry_run_coverage_destroy(&dcov)
	testing.expect(t, dc_ok, "parse union ndjson")

	union_muts := [2]Mutant{
		{id = 1, file_rel = "src/m.ts", line = 1, col = 1, mutator = "arithmetic", original = "1+2", replacement = "1-2", status = .Pending},
		{id = 2, file_rel = "src/m.ts", line = 2, col = 1, mutator = "arithmetic", original = "3+4", replacement = "3-4", status = .Pending},
	}
	cms := apply_dry_run_coverage(res._arena, union_muts[:], &dcov, alloc)
	defer delete(cms, alloc)
	testing.expect(t, union_muts[0].is_static_hit, "id=1 static hit")
	testing.expect_value(t, len(union_muts[0].covering_tests), 2)
	testing.expect_value(t, cms[0], i64(30))
	testing.expect_value(t, len(union_muts[1].covering_tests), 1)
}

// =============================================================================
// 16. Red-Team Regression: Generated `.mjs` Script Contracts + Live Node v22
//     Multi-File `staticHits` Flush & Single Exit-Listener Check (P0-1/2/3/9, P1-1/2/9)
// =============================================================================

@(test)
test_redteam_generated_mjs_contracts_and_live_setup :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_dir := _make_temp_test_dir(t, "mjs_contracts", alloc)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	sf, sf_ok := write_mutate_sandbox_files(tmp_dir, tmp_dir, "", nil, alloc)
	testing.expect(t, sf_ok, "write_mutate_sandbox_files")
	defer mutate_sandbox_files_destroy(&sf)

	setup_bytes, e1 := os.read_entire_file(sf.setup_path, alloc)
	cfg_bytes, e2 := os.read_entire_file(sf.config_path, alloc)
	wrk_bytes, e3 := os.read_entire_file(sf.worker_path, alloc)
	testing.expect(t, e1 == nil && e2 == nil && e3 == nil, "read generated .mjs files")
	defer {
		delete(setup_bytes, alloc)
		delete(cfg_bytes, alloc)
		delete(wrk_bytes, alloc)
	}

	setup_s := string(setup_bytes)
	cfg_s := string(cfg_bytes)
	wrk_s := string(wrk_bytes)

	// P0-2 & P1-9 in mutate-setup.mjs
	testing.expect(t, !strings.contains(setup_s, "flushedStatic"), "P0-2 no permanent flushedStatic flag")
	testing.expect(t, strings.contains(setup_s, "state.staticHits.clear()"), "P0-2 clears staticHits on flush")
	testing.expect(t, strings.contains(setup_s, "ctx.task.id"), "P1-9 prefers unique ctx.task.id")

	// P0-3 & P1-1 in vitest.mutate.mjs
	testing.expect(t, strings.contains(cfg_s, "fileURLToPath"), "P1-1 uses fileURLToPath")
	testing.expect(t, strings.contains(cfg_s, "fs.realpathSync"), "P1-1 realpathSync fallback")
	testing.expect(t, strings.contains(cfg_s, "next.isolate = true"), "P0-3 forces isolate=true")
	testing.expect(t, strings.contains(cfg_s, "searchForWorkspaceRoot"), "P1-1 seeds server.fs.allow")
	testing.expect(t, strings.contains(cfg_s, "fsModuleCache = false"), "disables fsModuleCache")

	// P0-1, P0-3, P0-9, P1-2, H1 Vitest 3.2.7 warm init in mutate-worker.mjs
	testing.expect(t, strings.contains(wrk_s, "reporters: [{}]"), "H1 silent no-op inline reporter avoids DefaultReporter injection")
	testing.expect(t, strings.contains(wrk_s, "await vitest.init()"), "H1 vitest.init() initializes reporters and specs cache")
	testing.expect(t, strings.contains(wrk_s, "cache: false"), "H1 disables per-mutant results cache disk writes")
	testing.expect(t, strings.contains(wrk_s, "error_message:"), "H1 emits error_message on runtime_error")
	testing.expect(t, strings.contains(wrk_s, "process.exitCode = 0"), "H1 resets process.exitCode after failed runs")
	testing.expect(t, strings.contains(wrk_s, "filesMap.clear()"), "P0-1 clears filesMap")
	testing.expect(t, strings.contains(wrk_s, "idMap.clear()"), "P0-1 clears idMap")
	testing.expect(t, strings.contains(wrk_s, "errorsSet.clear()"), "P0-1 clears errorsSet")
	testing.expect(t, strings.contains(wrk_s, "isCancelling = false"), "P0-1 resets isCancelling")
	testing.expect(t, strings.contains(wrk_s, "runTestSpecifications(specs, false)"), "P0-1/P1-2 allTestsRun=false")
	testing.expect(t, strings.contains(wrk_s, "status: 'no_coverage'"), "P1-2 empty specs emits no_coverage")
	testing.expect(t, strings.contains(wrk_s, "isolate: true"), "P0-3 warm worker forces isolate=true")
	testing.expect(t, strings.contains(wrk_s, "invalidateFile"), "P0-3 invalidates manifest files on static hit transitions")
	testing.expect(t, strings.contains(wrk_s, `'\n' + PROTO_PREFIX`), "P0-9 leading newline on emitProto")

	node_bin, has_node := _resolve_node_executable("", alloc)
	if !has_node {
		return
	}
	defer delete(node_bin, alloc)

	// Verify all 3 generated `.mjs` files pass `node --check`!
	for sc in ([3]string{sf.setup_path, sf.config_path, sf.worker_path}) {
		argv := [3]string{node_bin, "--check", sc}
		pr := test_core.run_command_with_pgid_timeout(test_core.Proc_Options{argv = argv[:], timeout_ms = 5000}, alloc)
		testing.expect(t, pr.err == .None && pr.exit_code == 0, "node --check passes on generated .mjs")
	}

	// Live Node v22 test of `mutate-setup.mjs` in dry-run mode:
	// - Verifies P0-2: staticHits recorded BEFORE file 1 flush AND BEFORE file 2 flush are BOTH serialized!
	// - Verifies P1-9: importing setup twice (with query busting) does NOT register duplicate `exit` listeners!
	probe_path, _ := _join_path_alloc(tmp_dir, "setup-probe.mjs", alloc)
	defer delete(probe_path, alloc)
	pb, _ := strings.builder_make(0, 1024, alloc)
	defer strings.builder_destroy(&pb)
	pw := strings.to_writer(&pb)
	_, _ = strings.write_string(&pb, `import assert from 'node:assert/strict';
import { pathToFileURL } from 'node:url';
process.env.MIMIR_MUTATE_MODE = 'dry-run';
const setupUrl = pathToFileURL(`)
	_ = test_core.write_json_string(pw, sf.setup_path)
	_, _ = strings.write_string(&pb, `).href;
const beforeExitCount = process.listenerCount('exit');
await import(setupUrl + '?run=1');
const afterFirstCount = process.listenerCount('exit');
await import(setupUrl + '?run=2');
const afterSecondCount = process.listenerCount('exit');
assert.equal(afterFirstCount, beforeExitCount + 1, 'exit listener added once');
assert.equal(afterSecondCount, afterFirstCount, 'P1-9 second import must NOT add duplicate exit listener');
const st = process[Symbol.for('mimir.mutate.runtime')];
// File 1 module-load static hit #101 -> flush
globalThis.__mm(101);
st.flush();
// File 2 module-load static hit #202 -> flush (P0-2: MUST NOT be dropped!)
globalThis.__mm(202);
st.flush();
`)
	testing.expect(t, os.write_entire_file(probe_path, strings.to_string(pb)) == nil, "write setup-probe.mjs")

	p_argv := [2]string{node_bin, probe_path}
	p_pr := test_core.run_command_with_pgid_timeout(test_core.Proc_Options{argv = p_argv[:], timeout_ms = 5000}, alloc)
	testing.expect(t, p_pr.err == .None && p_pr.exit_code == 0, "live setup-probe.mjs passed")

	// Parse `sf.cov_dir` and confirm BOTH static hits 101 AND 202 were persisted!
	cov, cok := parse_dry_run_coverage_dir(sf.cov_dir, tmp_dir, alloc)
	defer dry_run_coverage_destroy(&cov)
	testing.expect(t, cok, "parsed live setup cov_dir")
	_, has_101 := cov.static_hits[101]
	_, has_202 := cov.static_hits[202]
	testing.expect(t, has_101 && has_202, "P0-2 BOTH file 1 (101) and file 2 (202) staticHits captured!")
}

// =============================================================================
// 17. Hardening Track H1 Regressions: T7 P1-9 Negation Bug, Runtime_Error
//     Formatting & io.Error Propagation, and `--changed` 0-Target Clean Pass
// =============================================================================

@(private = "file")
_fail_writer_proc :: proc(
	stream_data: rawptr,
	mode: io.Stream_Mode,
	p: []byte,
	offset: i64,
	whence: io.Seek_From,
) -> (
	n: i64,
	err: io.Error,
) {
	_ = stream_data
	_ = p
	_ = offset
	_ = whence
	#partial switch mode {
	case .Write:
		return 0, .Short_Write
	case .Query:
		return io.query_utility({.Write})
	}
	return 0, .Empty
}

@(test)
test_h1_mutator_negation_runtime_error_format_and_changed_zero_targets :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. T7 P1-9: Negating all explicitly selected families MUST NOT resurrect unselected families!
	{
		seq1 := [3]string{"arithmetic", "!arithmetic", "!equality"}
		s1, b1, ok1 := resolve_mutator_set(seq1[:])
		testing.expect(t, !ok1 && s1 == {} && b1 == "", "arithmetic,!arithmetic,!equality must fail with empty set")

		seq2 := [2]string{"arithmetic", "!arithmetic"}
		s2, b2, ok2 := resolve_mutator_set(seq2[:])
		testing.expect(t, !ok2 && s2 == {} && b2 == "", "arithmetic,!arithmetic must fail with empty set")

		seq3 := [1]string{"!block"}
		s3, b3, ok3 := resolve_mutator_set(seq3[:])
		testing.expect(t, ok3 && b3 == "" && s3 == (ALL_MUTATORS - {.Block}), "!block starts from ALL_MUTATORS")

		seq4 := [3]string{"all", "!block", "!string"}
		s4, b4, ok4 := resolve_mutator_set(seq4[:])
		testing.expect(t, ok4 && b4 == "" && s4 == (ALL_MUTATORS - {.Block, .String}), "all,!block,!string excludes both")

		seq5 := [1]string{"!all"}
		_, b5, ok5 := resolve_mutator_set(seq5[:])
		testing.expect(t, !ok5 && b5 == "!all", "!all rejected")

		seq6 := [1]string{"!"}
		_, b6, ok6 := resolve_mutator_set(seq6[:])
		testing.expect(t, !ok6 && b6 == "!", "bare ! rejected")
	}

	// 2. `_parse_worker_mutant_reply` extracts `error_message` (and supports legacy `killing_test` fallback).
	{
		st, kt, em, dur, ok := _parse_worker_mutant_reply(
			`{"id":1,"status":"runtime_error","killing_test":"","error_message":"worker boom","duration_ms":42}`,
			alloc,
		)
		testing.expect(t, ok && st == .Runtime_Error && kt == "" && em == "worker boom" && dur == 42, "explicit error_message parsed")
		delete(em, alloc)

		st2, kt2, em2, _, ok2 := _parse_worker_mutant_reply(
			`{"id":2,"status":"runtime_error","killing_test":"legacy err","duration_ms":10}`,
			alloc,
		)
		testing.expect(t, ok2 && st2 == .Runtime_Error && kt2 == "" && em2 == "legacy err", "legacy fallback error_message parsed")
		delete(em2, alloc)
	}

	// 3. `format_mutate_result` surfaces `runtime_error=<N>` + `RUNTIME_ERROR` lines + JSONL `error_message`,
	//    and propagates `io.Error` when the underlying writer fails!
	{
		res: Mutate_Result
		testing.expect(t, _mutate_result_init_arena(&res, alloc), "init res arena")
		defer mutate_result_destroy(&res)

		muts := [2]Mutant{
			{id = 1, hash = 0x11, file_rel = "src/a.ts", line = 3, col = 5, mutator = "arithmetic", original = "a + b", replacement = "a - b", status = .Killed, killing_test = "adds"},
			{id = 2, hash = 0x22, file_rel = "src/a.ts", line = 8, col = 9, mutator = "equality", original = "x < y", replacement = "x <= y", status = .Runtime_Error, error_message = "TypeError: boom\nstack"},
		}
		res.mutants = muts[:]
		res.summary = compute_mutate_summary(res.mutants, files_analyzed = 1, duration_ms = 55)
		res.ok = false

		b_c, _ := strings.builder_make(0, 512, alloc)
		defer strings.builder_destroy(&b_c)
		err_c := format_mutate_result(strings.to_writer(&b_c), &res, false)
		testing.expect_value(t, err_c, io.Error.None)
		cs := strings.to_string(b_c)
		testing.expect(t, strings.contains(cs, "runtime_error=1"), "compact summary surfaces runtime_error=1")
		testing.expect(t, strings.contains(cs, "RUNTIME_ERROR src/a.ts:8:9 [equality] x < y -> x <= y (error=TypeError: boom stack)"), "compact lists RUNTIME_ERROR with single-line error_message")

		b_j, _ := strings.builder_make(0, 512, alloc)
		defer strings.builder_destroy(&b_j)
		err_j := format_mutate_result(strings.to_writer(&b_j), &res, true)
		testing.expect_value(t, err_j, io.Error.None)
		js := strings.to_string(b_j)
		testing.expect(t, strings.contains(js, `"error_message":"TypeError: boom\nstack"`), "JSONL includes error_message")
		testing.expect(t, strings.contains(js, `"ok":false`), "JSONL summary emits ok:false")
		testing.expect(t, strings.contains(js, `"runtime_error":1`), "JSONL summary emits runtime_error:1")

		fail_w := io.Writer{procedure = _fail_writer_proc}
		testing.expect_value(t, format_mutate_result(fail_w, &res, false), io.Error.Short_Write)
		testing.expect_value(t, format_mutate_result(fail_w, &res, true), io.Error.Short_Write)
	}

	// 4. T7 P0-3: `changed_only = true` with 0 matching mutable targets returns clean ok=true summary (no X9421!).
	{
		tmp_dir := _make_temp_test_dir(t, "changed_zero", alloc)
		defer {
			_ = os.remove_all(tmp_dir)
			delete(tmp_dir, alloc)
		}
		src_dir, _ := _join_path_alloc(tmp_dir, "src", alloc)
		defer delete(src_dir, alloc)
		testing.expect(t, os.make_directory_all(src_dir) == nil, "mkdir src")
		a_path, _ := _join_path_alloc(tmp_dir, "src/a.ts", alloc)
		defer delete(a_path, alloc)
		testing.expect(t, os.write_entire_file(a_path, "export const v = 1 + 2;\n") == nil, "write a.ts")

		opts := default_mutate_options()
		opts.project_root = tmp_dir
		opts.changed_only = true
		docs_only := [1]string{"README.md"}
		opts.changed_files = docs_only[:]
		res := run_mutate(opts, alloc)
		defer mutate_result_destroy(&res)
		testing.expect(t, res.ok, "changed_only with 0 mutable targets must return ok=true")
		testing.expect_value(t, len(res.diagnostics), 0)
		testing.expect_value(t, res.summary.total, 0)
		testing.expect_value(t, res.summary.files_analyzed, 0)
	}
}

// =============================================================================
// 18. Upgrade Track U3: 17 Mutator Families, Aliases, Resolution & Unary Split
// =============================================================================

@(test)
test_u3_17_mutator_families_aliases_and_unary_split :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Verify exact count of 17 canonical mutator families.
	testing.expect_value(t, len(Mutator_Family), 17)
	testing.expect_value(t, card(ALL_MUTATORS), 17)

	// Verify canonical names and Stryker aliases (case-insensitive).
	alias_cases := [?][2]string{
		{"arrow", "arrow"},
		{"ARROW", "arrow"},
		{"arrow-function", "arrow"},
		{"arrow_function", "arrow"},
		{"Arrow_Function", "arrow"},
		{"unary", "unary"},
		{"unary-operator", "unary"},
		{"unary_operator", "unary"},
		{"bitwise", "bitwise"},
		{"bitwise-operator", "bitwise"},
		{"bitwise_operator", "bitwise"},
		{"optional-chain", "optional_chain"},
		{"optional_chaining", "optional_chain"},
		{"optional-chaining", "optional_chain"},
		{"method-expr", "method_expr"},
		{"method_expression", "method_expr"},
		{"method-expression", "method_expr"},
	}
	for tc in alias_cases {
		fam, ok := mutator_family_from_name(tc[0])
		testing.expectf(t, ok && mutator_family_name(fam) == tc[1], "alias %q -> %q", tc[0], tc[1])
	}

	// Verify negation with new families and aliases.
	{
		seq := [3]string{"!arrow-function", "!unary_operator", "!bitwise-operator"}
		s, bad, ok := resolve_mutator_set(seq[:])
		testing.expect(t, ok && bad == "" && s == (ALL_MUTATORS - {.Arrow, .Unary, .Bitwise}), "negating new aliases works")
	}

	// Verify `-x` and `!x` moved cleanly out of `arithmetic`/`logical` into `unary`.
	out_arena: arena.Arena
	testing.expect(t, arena.init(&out_arena, {mode = .Growing_VM, reserve_size = 512 * mem.Kilobyte}) == nil, "arena init")
	defer arena.destroy(&out_arena)

	src := "export const f = (a: number, b: boolean) => [-a, +a, ~a, !b];\n"
	{
		m_arith := make([dynamic]Mutant, 0, 8, alloc)
		defer delete(m_arith)
		nid: u32 = 1
		testing.expect(t, collect_mutants_for_source(&out_arena, "u.ts", "/tmp/u.ts", src, .TS, {.Arithmetic, .Logical}, &nid, &m_arith, alloc), "collect arith+logical")
		testing.expect_value(t, len(m_arith), 0)
	}
	{
		m_unary := make([dynamic]Mutant, 0, 8, alloc)
		defer delete(m_unary)
		nid: u32 = 1
		testing.expect(t, collect_mutants_for_source(&out_arena, "u.ts", "/tmp/u.ts", src, .TS, {.Unary}, &nid, &m_unary, alloc), "collect unary")
		testing.expect_value(t, len(m_unary), 4)
		testing.expect(t, _has_exact_mutant(m_unary[:], "unary", "-a", "+a"), "unary -a -> +a")
		testing.expect(t, _has_exact_mutant(m_unary[:], "unary", "+a", "-a"), "unary +a -> -a")
		testing.expect(t, _has_exact_mutant(m_unary[:], "unary", "~a", "a"), "unary ~a -> a")
		testing.expect(t, _has_exact_mutant(m_unary[:], "unary", "!b", "b"), "unary !b -> b")
	}
}

// =============================================================================
// 19. Upgrade Track U3: Arrow, Template Literals, Array/new Array, Switch Case
//     & Standalone Logical Conditional + Multi-Dialect Schemata Validation
// =============================================================================

@(test)
test_u3_arrow_template_array_switch_and_logical_conditional :: proc(t: ^testing.T) {
	alloc := context.allocator
	out_arena: arena.Arena
	testing.expect(t, arena.init(&out_arena, {mode = .Growing_VM, reserve_size = 2 * mem.Megabyte}) == nil, "arena init")
	defer arena.destroy(&out_arena)

	src := `
type EventName = ` + "`on${string}`" + `;
function sql(s: TemplateStringsArray, ...v: any[]) { return s.join("") + v.join(""); }
function css(s: TemplateStringsArray) { return s.join(""); }
function html(s: TemplateStringsArray, ...v: any[]) { return s.join("") + v.join(""); }

export const inc = (x: number) => x + 1;
export const asyncInc = async (x: number) => await Promise.resolve(x + 1);
export const makePair = (x: number) => ({ k: x + 1 });
export const curried = (x: number) => (y: number) => x + y;
export const alreadyUndef = () => undefined;
export const alreadyParenUndef = () => (undefined);
export const alreadyVoid0 = () => void 0;
export const blockArrow = (x: number) => { return x + 1; };

export function templatesAndArrays(name: string, a: number, b: number) {
	const t1 = ` + "`hello ${name}`" + `;
	const t2 = ` + "`plain`" + `;
	const t3 = ` + "``" + `;
	const tagged1 = sql` + "`SELECT * FROM t WHERE id = ${a + b}`" + `;
	const tagged2 = css` + "`color: red;`" + `;
	const tagged3 = html` + "`<div>${name}</div>`" + `;
	const ev: EventName = "onClick";
	const emptyArr = [];
	const nonEmptyArr = [1, 2];
	const na1 = new Array(a, b);
	const na2 = new Array();
	const na3 = new Array<string>("a", "b");
	const na4 = new Array<string>();
	const otherNew = new Map();
	return { t1, t2, t3, tagged1, tagged2, tagged3, ev, emptyArr, nonEmptyArr, na1, na2, na3, na4, otherNew };
}

export function switchesAndLogical(x: number, a: boolean, b: boolean, c: boolean) {
	let res = 0;
	switch (x) {
		case 0:
		case 1:
			res = 10;
			break;
		case 2:
			break;
		case a ? 3 : 4:
			res = 30 + 1;
			break;
		case 5:
			var hoisted = 50;
			res = hoisted;
			break;
		case 6:
			const lexConst = 60;
			res = lexConst;
			break;
		case 7:
			let lexLet = 70;
			res = lexLet;
			break;
		case 8:
			class LocalCls {}
			res = new LocalCls() ? 8 : 0;
			break;
		case 9:
			function localFn() { return 9; }
			res = localFn();
			break;
		case 10: {
			res = 100;
			break;
		}
		default:
			res = -1;
	}
	switch (x) {
		case 1:
			res += 1;
			break;
		default:
			break;
	}
	const standAnd = a && b;
	const standOr = a || b;
	const standCoal = (a as any) ?? b;
	if (a && b) {
		res += 1;
	}
	if ((a && b) || c) {
		res += 2;
	}
	while (a && b) {
		res += 1;
		break;
	}
	while ((a && b) || c) {
		res += 1;
		break;
	}
	return res + (standAnd || standOr || standCoal ? 1 : 0);
}
`

	mutants := make([dynamic]Mutant, 0, 256, alloc)
	defer delete(mutants)
	nid: u32 = 1
	ok := collect_mutants_for_source(&out_arena, "src/u3_core.ts", "/tmp/src/u3_core.ts", src, .TS, ALL_MUTATORS, &nid, &mutants, alloc)
	testing.expect(t, ok, "collect u3_core.ts")

	// 1. Arrow concise bodies mutated; undefined / void 0 / block arrows skipped!
	testing.expect(t, _has_exact_mutant(mutants[:], "arrow", "x + 1", "undefined"), "arrow concise sync")
	testing.expect(t, _has_exact_mutant(mutants[:], "arrow", "await Promise.resolve(x + 1)", "undefined"), "arrow concise async")
	testing.expect(t, _has_exact_mutant(mutants[:], "arrow", "({ k: x + 1 })", "undefined"), "arrow object body")
	testing.expect(t, _has_exact_mutant(mutants[:], "arrow", "(y: number) => x + y", "undefined"), "arrow curried outer")
	testing.expect(t, _has_exact_mutant(mutants[:], "arrow", "x + y", "undefined"), "arrow curried inner")
	for m in mutants {
		if m.mutator == "arrow" {
			testing.expect(t, m.original != "undefined" && m.original != "(undefined)" && m.original != "void 0", "never mutate already-undefined/void 0 arrow")
			testing.expect(t, !strings.has_prefix(m.original, "{"), "never mutate block-body arrow as arrow family")
		}
	}

	// 2. Template literals mutated; tagged templates & TS template literal types protected!
	testing.expect(t, _has_exact_mutant(mutants[:], "string", "`hello ${name}`", "``"), "template non-empty -> empty")
	testing.expect(t, _has_exact_mutant(mutants[:], "string", "`plain`", "``"), "template plain -> empty")
	testing.expect(t, _has_exact_mutant(mutants[:], "string", "``", "`__mimir_mut__`"), "template empty -> sentinel")
	testing.expect(t, _has_exact_mutant(mutants[:], "arithmetic", "a + b", "a - b"), "interpolation inside tagged template still mutated")
	for m in mutants {
		if m.mutator == "string" {
			testing.expect(t, !strings.contains(m.original, "SELECT"), "NEVER mutate sql tagged template")
			testing.expect(t, !strings.contains(m.original, "color: red"), "NEVER mutate css tagged template")
			testing.expect(t, !strings.contains(m.original, "<div>"), "NEVER mutate html tagged template")
			testing.expect(t, !strings.contains(m.original, "on${string}"), "NEVER mutate TS template literal type")
		}
	}

	// 3. Array & `new Array(...)` mutations!
	testing.expect(t, _has_exact_mutant(mutants[:], "array", "[]", `["__mimir_mut__"]`), "empty array -> sentinel")
	testing.expect(t, _has_exact_mutant(mutants[:], "array", "[1, 2]", "[]"), "non-empty array -> []")
	testing.expect(t, _has_exact_mutant(mutants[:], "array", "new Array(a, b)", "new Array()"), "new Array(a,b) -> new Array()")
	testing.expect(t, _has_exact_mutant(mutants[:], "array", "new Array()", `new Array("__mimir_mut__")`), "new Array() -> sentinel")
	testing.expect(t, _has_exact_mutant(mutants[:], "array", `new Array<string>("a", "b")`, "new Array<string>()"), "new Array<T>(args) preserves type args")
	testing.expect(t, _has_exact_mutant(mutants[:], "array", "new Array<string>()", `new Array<string>("__mimir_mut__")`), "new Array<T>() preserves type args")
	for m in mutants {
		if m.mutator == "array" {
			testing.expect(t, !strings.contains(m.original, "Map"), "never mutate new Map()")
		}
	}

	// 4. Switch_Case mutations & lexical guards!
	testing.expect(t, _has_mutant(mutants[:], "conditional", "case 1:", "case 1:"), "switch case 1 mutated")
	testing.expect(t, _has_mutant(mutants[:], "conditional", "case 2:", "case 2:"), "non-last pure break case mutated (fallthrough)")
	testing.expect(t, _has_mutant(mutants[:], "conditional", "case a ? 3 : 4:", "case a ? 3 : 4:"), "ternary test switch case mutated")
	testing.expect(t, _has_mutant(mutants[:], "conditional", "case 5:", "case 5:"), "var-hoisted switch case mutated")
	testing.expect(t, _has_mutant(mutants[:], "conditional", "default:\n\t\t\tres = -1;", "default:"), "non-empty default case mutated")
	// Lexical cases (6, 7, 8, 9), empty fallthrough (0), block-duplicate (10), and last pure `default: break;` MUST NOT emit Switch_Case_Body!
	for m in mutants {
		if m.schemata_kind == .Switch_Case_Body {
			testing.expect(t, !strings.has_prefix(m.original, "case 0:"), "empty fallthrough case skipped")
			testing.expect(t, !strings.has_prefix(m.original, "case 6:"), "const lexical case skipped")
			testing.expect(t, !strings.has_prefix(m.original, "case 7:"), "let lexical case skipped")
			testing.expect(t, !strings.has_prefix(m.original, "case 8:"), "class lexical case skipped")
			testing.expect(t, !strings.has_prefix(m.original, "case 9:"), "function lexical case skipped")
			testing.expect(t, !strings.has_prefix(m.original, "case 10:"), "block-body case skipped when .Block enabled")
			testing.expect(t, !strings.contains(m.original, "default:\n\t\t\tbreak;"), "final pure break default skipped")
		}
	}

	// 5. Standalone logical conditional short-circuit + no-duplicate/no-loop-true guards!
	find_line :: proc(text: string, needle: string) -> u32 {
		ln: u32 = 1
		s := text
		for line in strings.split_lines_iterator(&s) {
			if strings.contains(line, needle) {
				return ln
			}
			ln += 1
		}
		return 0
	}
	l_stand_and := find_line(src, "const standAnd = a && b;")
	l_stand_or := find_line(src, "const standOr = a || b;")
	l_stand_coal := find_line(src, "const standCoal = (a as any) ?? b;")
	l_if_and := find_line(src, "if (a && b)")
	l_while_and := find_line(src, "while (a && b)")
	l_while_nested := find_line(src, "while ((a && b) || c)")

	if_and_cond_count := 0
	stand_and_true := false
	stand_and_false := false
	stand_or_true := false
	stand_or_false := false
	for m in mutants {
		if m.mutator == "conditional" {
			if m.line == l_stand_and && m.original == "a && b" {
				if m.replacement == "true" { stand_and_true = true }
				if m.replacement == "false" { stand_and_false = true }
			}
			if m.line == l_stand_or && m.original == "a || b" {
				if m.replacement == "true" { stand_or_true = true }
				if m.replacement == "false" { stand_or_false = true }
			}
			if m.line == l_stand_coal {
				testing.expect(t, false, "?? must NOT emit conditional true/false")
			}
			if m.line == l_if_and && m.original == "a && b" {
				if_and_cond_count += 1
			}
			if m.line == l_while_and || m.line == l_while_nested {
				testing.expect(t, m.replacement != "true", "NEVER emit conditional true inside any while test")
			}
		}
	}
	testing.expect(t, stand_and_true && stand_and_false, "standalone a && b emits true and false")
	testing.expect(t, stand_or_true && stand_or_false, "standalone a || b emits true and false")
	testing.expect_value(t, if_and_cond_count, 2) // exactly 1 true + 1 false (zero duplicates!)

	// 6. Schemata generation + arrow concise body format + 0-error parser verification!
	schemata, active_cnt, sch_ok := generate_schemata(src, mutants[:], alloc)
	defer delete(schemata, alloc)
	testing.expect(t, sch_ok && active_cnt == len(mutants), "schemata generated")
	testing.expect(t, strings.contains(schemata, "=> (globalThis.__mm("), "concise arrow body wrapped cleanly in schemata")
	testing.expect(t, validate_schemata_syntax("src/u3_core.ts", schemata, .TS, alloc), "TS u3_core schemata parses with 0 errors")

	// Also validate Svelte 5 & Astro with arrow, template literal, switch, array, unary, bitwise!
	sv_src := `<script lang="ts">
let items = $state<string[]>([]);
const double = (n: number) => n << 1;
const msg = $derived(` + "`count=${items.length}`" + `);
function pick(k: number) {
	switch (k) {
		case 1: return ~k;
		default: return +k;
	}
}
</script>
<p>{msg}:{double(2)}:{pick(1)}</p>
`
	m_sv := make([dynamic]Mutant, 0, 32, alloc)
	defer delete(m_sv)
	testing.expect(t, collect_mutants_for_source(&out_arena, "src/U3.svelte", "/tmp/src/U3.svelte", sv_src, .Svelte, ALL_MUTATORS, &nid, &m_sv, alloc), "svelte collect")
	sch_sv, _, ok_sv := generate_schemata(sv_src, m_sv[:], alloc)
	defer delete(sch_sv, alloc)
	testing.expect(t, ok_sv && validate_schemata_syntax("src/U3.svelte", sch_sv, .Svelte, alloc), "Svelte 5 U3 schemata parses with 0 errors")

	as_src := `---
export const prerender = true;
const fmtItem = (s: string) => ` + "`[${s.trim()}]`" + `;
const mask = (1 << 2) & 7;
---
<div>{fmtItem(" ok ")}:{mask}</div>
`
	m_as := make([dynamic]Mutant, 0, 32, alloc)
	defer delete(m_as)
	testing.expect(t, collect_mutants_for_source(&out_arena, "src/U3.astro", "/tmp/src/U3.astro", as_src, .Astro, ALL_MUTATORS, &nid, &m_as, alloc), "astro collect")
	sch_as, _, ok_as := generate_schemata(as_src, m_as[:], alloc)
	defer delete(sch_as, alloc)
	testing.expect(t, ok_as && validate_schemata_syntax("src/U3.astro", sch_as, .Astro, alloc), "Astro U3 schemata parses with 0 errors")
}

// =============================================================================
// 20. Upgrade Track U3: Full Method_Expr Catalog, Unary, Bitwise & Compound Assignments
// =============================================================================

@(test)
test_u3_method_expr_unary_bitwise_and_compound_assignments :: proc(t: ^testing.T) {
	alloc := context.allocator
	out_arena: arena.Arena
	testing.expect(t, arena.init(&out_arena, {mode = .Growing_VM, reserve_size = 2 * mem.Megabyte}) == nil, "arena init")
	defer arena.destroy(&out_arena)

	src := `
class Base {
	filter(fn: (x: number) => boolean) { return [fn(1) ? 1 : 0]; }
}
export class Sub extends Base {
	run(a: number, b: number, s: string, arr: number[], nested: number[][], opt?: { arr?: number[]; s?: string }) {
		const supKeep = super.filter((x) => x > 0);
		// Method_Expr inverse pairs + 14 passthroughs + charAt + optional chain combos
		const m1 = s.toLocaleUpperCase();
		const m2 = s.toLocaleLowerCase();
		const m3 = s.indexOf("a");
		const m4 = s.padStart(4, "0");
		const m5 = arr.filter((x) => x > 0);
		const m6 = arr.slice(1);
		const m7 = arr.sort();
		const m8 = arr.toSorted();
		const m9 = arr.reverse();
		const m10 = arr.toReversed();
		const m11 = s.trim();
		const m12 = s.trimStart();
		const m13 = s.trimEnd();
		const m14 = s.trimLeft();
		const m15 = s.trimRight();
		const m16 = s.substring(1, 3);
		const m17 = s.substr(1, 2);
		const m18 = nested.flat();
		const m19 = s.charAt(0);
		const m20 = opt?.arr?.filter((x) => x > 0);
		const m21 = opt?.arr?.filter((x) => x > 0).length;
		const m22 = opt?.s?.trimStart();
		const m23 = opt?.s?.charAt(0);
		// Unary operators + token merge guards
		const u1 = +a;
		const u2 = -a;
		const u3 = ~a;
		const u4 = !a;
		const u5 = +-a;
		const u6 = a-+b;
		const u7 = ~~a;
		// Bitwise operators
		const bw1 = a & b;
		const bw2 = a | b;
		const bw3 = a << b;
		const bw4 = a >> b;
		const bw5 = a >>> b;
		const bw6 = a ^ b;
		// Expanded compound assignments
		let v = a;
		v %= b;
		v **= 2;
		v &= b;
		v |= b;
		v <<= 1;
		v >>= 1;
		v >>>= 1;
		v ^= b;
		return [supKeep, m1, m2, m3, m4, m5, m6, m7, m8, m9, m10, m11, m12, m13, m14, m15, m16, m17, m18, m19, m20, m21, m22, m23, u1, u2, u3, u4, u5, u6, u7, bw1, bw2, bw3, bw4, bw5, bw6, v];
	}
	retUnaries(a: number, b: boolean) {
		if (b) return~a;
		return!b;
	}
}
`
	mutants := make([dynamic]Mutant, 0, 256, alloc)
	defer delete(mutants)
	nid: u32 = 1
	testing.expect(t, collect_mutants_for_source(&out_arena, "src/u3_ops.ts", "/tmp/src/u3_ops.ts", src, .TS, ALL_MUTATORS, &nid, &mutants, alloc), "collect u3_ops.ts")

	// Method_Expr inverses + all 14 passthroughs + charAt + optional chains + super guard.
	testing.expect(t, _has_exact_mutant(mutants[:], "method_expr", "toLocaleUpperCase", "toLocaleLowerCase"), "toLocaleUpperCase -> toLocaleLowerCase")
	testing.expect(t, _has_exact_mutant(mutants[:], "method_expr", "toLocaleLowerCase", "toLocaleUpperCase"), "toLocaleLowerCase -> toLocaleUpperCase")
	testing.expect(t, _has_exact_mutant(mutants[:], "method_expr", "indexOf", "lastIndexOf"), "indexOf -> lastIndexOf")
	testing.expect(t, _has_exact_mutant(mutants[:], "method_expr", "padStart", "padEnd"), "padStart -> padEnd")
	testing.expect(t, _has_exact_mutant(mutants[:], "method_expr", "arr.filter((x) => x > 0)", "arr"), "filter passthrough")
	testing.expect(t, _has_exact_mutant(mutants[:], "method_expr", "arr.slice(1)", "arr"), "slice passthrough")
	testing.expect(t, _has_exact_mutant(mutants[:], "method_expr", "arr.sort()", "arr"), "sort passthrough")
	testing.expect(t, _has_exact_mutant(mutants[:], "method_expr", "arr.toSorted()", "arr"), "toSorted passthrough")
	testing.expect(t, _has_exact_mutant(mutants[:], "method_expr", "arr.reverse()", "arr"), "reverse passthrough")
	testing.expect(t, _has_exact_mutant(mutants[:], "method_expr", "arr.toReversed()", "arr"), "toReversed passthrough")
	testing.expect(t, _has_exact_mutant(mutants[:], "method_expr", "s.trim()", "s"), "trim passthrough")
	testing.expect(t, _has_exact_mutant(mutants[:], "method_expr", "s.trimStart()", "s"), "trimStart passthrough")
	testing.expect(t, _has_exact_mutant(mutants[:], "method_expr", "trimStart", "trimEnd"), "trimStart inverse")
	testing.expect(t, _has_exact_mutant(mutants[:], "method_expr", "s.trimEnd()", "s"), "trimEnd passthrough")
	testing.expect(t, _has_exact_mutant(mutants[:], "method_expr", "s.trimLeft()", "s"), "trimLeft passthrough")
	testing.expect(t, _has_exact_mutant(mutants[:], "method_expr", "s.trimRight()", "s"), "trimRight passthrough")
	testing.expect(t, _has_exact_mutant(mutants[:], "method_expr", "s.substring(1, 3)", "s"), "substring passthrough")
	testing.expect(t, _has_exact_mutant(mutants[:], "method_expr", "s.substr(1, 2)", "s"), "substr passthrough")
	testing.expect(t, _has_exact_mutant(mutants[:], "method_expr", "nested.flat()", "nested"), "flat passthrough")
	testing.expect(t, _has_exact_mutant(mutants[:], "method_expr", "s.charAt(0)", `""`), "charAt -> empty string")
	testing.expect(t, _has_exact_mutant(mutants[:], "method_expr", "opt?.arr?.filter((x) => x > 0)", "opt?.arr"), "optional chain filter passthrough")
	testing.expect(t, _has_exact_mutant(mutants[:], "method_expr", "opt?.arr?.filter((x) => x > 0).length", "opt?.arr?.length"), "P0-3 mid-chain optional filter preserves ?.")
	testing.expect(t, _has_exact_mutant(mutants[:], "method_expr", "opt?.s?.trimStart()", "opt?.s"), "optional chain trimStart passthrough")
	testing.expect(t, _has_exact_mutant(mutants[:], "method_expr", "opt?.s?.charAt(0)", `""`), "optional chain charAt -> empty string")
	for m in mutants {
		if m.mutator == "method_expr" {
			testing.expect(t, !strings.contains(m.original, "super.filter"), "super.filter() must NOT produce (super)")
		}
	}

	// Unary + token merge guards.
	testing.expect(t, _has_exact_mutant(mutants[:], "unary", "+a", "-a"), "unary +a -> -a")
	testing.expect(t, _has_exact_mutant(mutants[:], "unary", "-a", "+a"), "unary -a -> +a")
	testing.expect(t, _has_exact_mutant(mutants[:], "unary", "~a", "a"), "unary ~a -> a")
	testing.expect(t, _has_exact_mutant(mutants[:], "unary", "!a", "a"), "unary !a -> a")
	testing.expect(t, _has_exact_mutant(mutants[:], "unary", "~~a", "~a"), "unary ~~a -> ~a")
	for m in mutants {
		if m.mutator == "unary" && m.original == "+-a" {
			testing.expect(t, !strings.contains(m.replacement, "--"), "+-a must not merge to --a")
		}
	}

	// Bitwise operators.
	testing.expect(t, _has_exact_mutant(mutants[:], "bitwise", "a & b", "a | b"), "bitwise & -> |")
	testing.expect(t, _has_exact_mutant(mutants[:], "bitwise", "a | b", "a & b"), "bitwise | -> &")
	testing.expect(t, _has_exact_mutant(mutants[:], "bitwise", "a << b", "a >> b"), "bitwise << -> >>")
	testing.expect(t, _has_exact_mutant(mutants[:], "bitwise", "a >> b", "a << b"), "bitwise >> -> <<")
	testing.expect(t, _has_exact_mutant(mutants[:], "bitwise", "a >>> b", "a >> b"), "bitwise >>> -> >>")
	testing.expect(t, _has_exact_mutant(mutants[:], "bitwise", "a ^ b", "a & b"), "bitwise ^ -> &")

	// Compound assignments.
	testing.expect(t, _has_exact_mutant(mutants[:], "assignment", "v %= b", "v *= b"), "assignment %= -> *=")
	testing.expect(t, _has_exact_mutant(mutants[:], "assignment", "v **= 2", "v *= 2"), "assignment **= -> *=")
	testing.expect(t, _has_exact_mutant(mutants[:], "assignment", "v &= b", "v |= b"), "assignment &= -> |=")
	testing.expect(t, _has_exact_mutant(mutants[:], "assignment", "v |= b", "v &= b"), "assignment |= -> &=")
	testing.expect(t, _has_exact_mutant(mutants[:], "assignment", "v <<= 1", "v >>= 1"), "assignment <<= -> >>=")
	testing.expect(t, _has_exact_mutant(mutants[:], "assignment", "v >>= 1", "v <<= 1"), "assignment >>= -> <<=")
	testing.expect(t, _has_exact_mutant(mutants[:], "assignment", "v >>>= 1", "v >>= 1"), "assignment >>>= -> >>=")
	testing.expect(t, _has_exact_mutant(mutants[:], "assignment", "v ^= b", "v &= b"), "assignment ^= -> &=")

	// Full schemata re-parse verification!
	schemata, active_cnt, sch_ok := generate_schemata(src, mutants[:], alloc)
	defer delete(schemata, alloc)
	testing.expect(t, sch_ok && active_cnt == len(mutants), "u3_ops schemata generated")
	testing.expect(t, validate_schemata_syntax("src/u3_ops.ts", schemata, .TS, alloc), "u3_ops schemata parses with 0 errors")
}

// =============================================================================
// 21. Upgrade Track U3: Deep Native `mimir:regex` AST Mutators (All 7 Categories + Cap)
// =============================================================================

@(test)
test_u3_deep_regex_ast_mutators :: proc(t: ^testing.T) {
	alloc := context.allocator

	has_re :: proc(cands: []string, expected: string) -> bool {
		for s in cands {
			if s == expected {
				return true
			}
		}
		return false
	}

	// 1. Escapes `\d`<->`\D`, `\w`<->`\W`, `\s`<->`\S`, `\b`<->`\B` + guard `[\b]` and `\\d`!
	{
		lit := ast.RegExp_Literal{raw = `/\b\d\W\s\B/`}
		cands := generate_regex_mutations(&lit, alloc)
		defer {
			for s in cands { delete(s, alloc) }
			delete(cands)
		}
		testing.expect(t, has_re(cands[:], `/\B\d\W\s\B/`), "\\b -> \\B")
		testing.expect(t, has_re(cands[:], `/\b\D\W\s\B/`), "\\d -> \\D")
		testing.expect(t, has_re(cands[:], `/\b\d\w\s\B/`), "\\W -> \\w")
		testing.expect(t, has_re(cands[:], `/\b\d\W\S\B/`), "\\s -> \\S")
		testing.expect(t, has_re(cands[:], `/\b\d\W\s\b/`), "\\B -> \\b")
	}
	{
		// `[\b]` is backspace inside char class (NOT word boundary); `\\d` is escaped backslash + 'd'!
		lit := ast.RegExp_Literal{raw = `/[\b]\\d/`}
		cands := generate_regex_mutations(&lit, alloc)
		defer {
			for s in cands { delete(s, alloc) }
			delete(cands)
		}
		testing.expect(t, !has_re(cands[:], `/[\B]\\d/`), "[\\b] backspace must NOT flip to [\\B]")
		testing.expect(t, !has_re(cands[:], `/[\b]\\D/`), "\\\\d literal must NOT flip to \\\\D")
		testing.expect(t, has_re(cands[:], `/[^\b]\\d/`), "char class negation still fires")
	}

	// 2. Anchors `^` and `$` at ANY assertion position (including inside alternations) + empty guard!
	{
		lit := ast.RegExp_Literal{raw = `/foo|^bar$|baz/`}
		cands := generate_regex_mutations(&lit, alloc)
		defer {
			for s in cands { delete(s, alloc) }
			delete(cands)
		}
		testing.expect(t, has_re(cands[:], `/foo|bar$|baz/`), "mid-pattern ^ stripped")
		testing.expect(t, has_re(cands[:], `/foo|^bar|baz/`), "mid-pattern $ stripped")
	}
	{
		lit := ast.RegExp_Literal{raw = `/^/`}
		cands := generate_regex_mutations(&lit, alloc)
		defer {
			for s in cands { delete(s, alloc) }
			delete(cands)
		}
		testing.expect(t, has_re(cands[:], `/(?:)/`), "empty after ^ strip becomes /(?:)/, NEVER //")
		testing.expect(t, !has_re(cands[:], `//`), "NEVER emit // comment")
	}

	// 3. Quantifiers (`+`, `*`, `?`, `{n,m}`, `{n,}`, `{n}`) & 4. Greedy <-> Lazy!
	{
		lit := ast.RegExp_Literal{raw = `/a+b*c?/`}
		cands := generate_regex_mutations(&lit, alloc)
		defer {
			for s in cands { delete(s, alloc) }
			delete(cands)
		}
		testing.expect(t, has_re(cands[:], `/ab*c?/`), "a+ -> a")
		testing.expect(t, has_re(cands[:], `/a+?b*c?/`), "a+ -> a+?")
		testing.expect(t, has_re(cands[:], `/a+bc?/`), "b* -> b")
		testing.expect(t, has_re(cands[:], `/a+b*?c?/`), "b* -> b*?")
		testing.expect(t, has_re(cands[:], `/a+b*c/`), "c? -> c")
		testing.expect(t, has_re(cands[:], `/a+b*c??/`), "c? -> c??")
	}
	{
		lit := ast.RegExp_Literal{raw = `/a+?b*?c??/`}
		cands := generate_regex_mutations(&lit, alloc)
		defer {
			for s in cands { delete(s, alloc) }
			delete(cands)
		}
		testing.expect(t, has_re(cands[:], `/a+b*?c??/`), "a+? -> a+")
		testing.expect(t, has_re(cands[:], `/a+?b*c??/`), "b*? -> b*")
		testing.expect(t, has_re(cands[:], `/a+?b*?c?/`), "c?? -> c?")
	}
	{
		lit := ast.RegExp_Literal{raw = `/x{2,5}/`}
		cands := generate_regex_mutations(&lit, alloc)
		defer {
			for s in cands { delete(s, alloc) }
			delete(cands)
		}
		testing.expect(t, has_re(cands[:], `/x/`), "x{2,5} -> x")
		testing.expect(t, has_re(cands[:], `/x{2}/`), "x{2,5} -> x{2}")
		testing.expect(t, has_re(cands[:], `/x{0,5}/`), "x{2,5} -> x{0,5}")
		testing.expect(t, has_re(cands[:], `/x{2,5}?/`), "x{2,5} -> x{2,5}?")
	}
	{
		lit := ast.RegExp_Literal{raw = `/x{2,5}?/`}
		cands := generate_regex_mutations(&lit, alloc)
		defer {
			for s in cands { delete(s, alloc) }
			delete(cands)
		}
		testing.expect(t, has_re(cands[:], `/x{2,5}/`), "x{2,5}? -> x{2,5}")
		testing.expect(t, has_re(cands[:], `/x/`), "x{2,5}? -> x")
	}
	{
		lit := ast.RegExp_Literal{raw = `/y{3,}/`}
		cands := generate_regex_mutations(&lit, alloc)
		defer {
			for s in cands { delete(s, alloc) }
			delete(cands)
		}
		testing.expect(t, has_re(cands[:], `/y/`), "y{3,} -> y")
		testing.expect(t, has_re(cands[:], `/y{3}/`), "y{3,} -> y{3}")
		testing.expect(t, has_re(cands[:], `/y{3,}?/`), "y{3,} -> y{3,}?")
	}

	// 5. Character class negation `[a-z]` <-> `[^a-z]`!
	{
		lit := ast.RegExp_Literal{raw = `/[a-z][^0-9]/`}
		cands := generate_regex_mutations(&lit, alloc)
		defer {
			for s in cands { delete(s, alloc) }
			delete(cands)
		}
		testing.expect(t, has_re(cands[:], `/[^a-z][^0-9]/`), "[a-z] -> [^a-z]")
		testing.expect(t, has_re(cands[:], `/[a-z][0-9]/`), "[^0-9] -> [0-9]")
	}

	// 6. Lookarounds `(?=...)`<->`(?!...)` and `(?<=...)`<->`(?<!...)`!
	{
		lit := ast.RegExp_Literal{raw = `/(?=a)(?!b)(?<=c)(?<!d)/`}
		cands := generate_regex_mutations(&lit, alloc)
		defer {
			for s in cands { delete(s, alloc) }
			delete(cands)
		}
		testing.expect(t, has_re(cands[:], `/(?!a)(?!b)(?<=c)(?<!d)/`), "(?=a) -> (?!a)")
		testing.expect(t, has_re(cands[:], `/(?=a)(?=b)(?<=c)(?<!d)/`), "(?!b) -> (?=b)")
		testing.expect(t, has_re(cands[:], `/(?=a)(?!b)(?<!c)(?<!d)/`), "(?<=c) -> (?<!c)")
		testing.expect(t, has_re(cands[:], `/(?=a)(?!b)(?<=c)(?<=d)/`), "(?<!d) -> (?<=d)")
	}

	// 7. Flags: strip individual `i`, `m`, `s`; NEVER strip `g`, `u`, `y`, `d`!
	{
		lit := ast.RegExp_Literal{raw = `/[a-z]/gimsu`}
		cands := generate_regex_mutations(&lit, alloc)
		defer {
			for s in cands { delete(s, alloc) }
			delete(cands)
		}
		testing.expect(t, has_re(cands[:], `/[a-z]/gmsu`), "strip i flag")
		testing.expect(t, has_re(cands[:], `/[a-z]/gisu`), "strip m flag")
		testing.expect(t, has_re(cands[:], `/[a-z]/gimu`), "strip s flag")
		testing.expect(t, !has_re(cands[:], `/[a-z]/imsu`), "NEVER strip g flag")
		testing.expect(t, !has_re(cands[:], `/[a-z]/gims`), "NEVER strip u flag")
	}

	// 8. Cap per regex literal (`<= 16`) + flag mutations never starved!
	{
		long_re := `/^\d+\w+\s+[a-z]+\d{2,5}\w{3,}(?=a)(?!b)\d+\w+\s+[0-9]+\bfoo\b$/gi`
		lit := ast.RegExp_Literal{raw = long_re}
		cands := generate_regex_mutations(&lit, alloc)
		defer {
			for s in cands { delete(s, alloc) }
			delete(cands)
		}
		testing.expect(t, len(cands) <= MAX_REGEX_MUTANTS_PER_LITERAL, "regex mutant count strictly capped at 16")
		testing.expect(t, len(cands) == MAX_REGEX_MUTANTS_PER_LITERAL, "complex regex hits cap of 16")
		expected_flag_strip := `/^\d+\w+\s+[a-z]+\d{2,5}\w{3,}(?=a)(?!b)\d+\w+\s+[0-9]+\bfoo\b$/g`
		testing.expect(t, has_re(cands[:], expected_flag_strip), "flag strip not starved even on capped regex")
	}
}

// =============================================================================
// 22. Upgrade Track U3: Type-Filter Integration & Live Node v22 Execution
// =============================================================================

@(test)
test_u3_type_filter_and_live_node_execution :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_dir := _make_temp_test_dir(t, "u3_tf_node", alloc)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	// 1. Type-filter auto-eliminates Compile_Error on typed `number[]` empty array,
	//    `new Array<number>()`, and explicitly typed `: number` arrow, while keeping valid mutants Pending!
	ts_path, _ := _join_path_alloc(tmp_dir, "typed_u3.ts", alloc)
	defer delete(ts_path, alloc)
	ts_src := `export const nums: number[] = [];
export const strs: string[] = [];
export const newNums = new Array<number>();
export const newStrs = new Array<string>();
export const strictArrow = (x: number): number => x;
export const inferredArrow = (x: number) => x;
`
	testing.expect(t, os.write_entire_file(ts_path, ts_src) == nil, "write typed_u3.ts")

	out_arena: arena.Arena
	testing.expect(t, arena.init(&out_arena, {mode = .Growing_VM, reserve_size = 2 * mem.Megabyte}) == nil, "arena init")
	defer arena.destroy(&out_arena)

	ts_muts := make([dynamic]Mutant, 0, 16, alloc)
	defer delete(ts_muts)
	nid: u32 = 1
	testing.expect(t, collect_mutants_for_source(&out_arena, "typed_u3.ts", ts_path, ts_src, .TS, {.Array, .Arrow}, &nid, &ts_muts, alloc), "collect typed_u3.ts")
	testing.expect_value(t, len(ts_muts), 6)

	tf_ctx: Type_Filter_Context
	testing.expect(t, type_filter_init(&tf_ctx, tmp_dir, alloc), "type_filter_init")
	defer type_filter_destroy(&tf_ctx)

	filtered := type_filter_file_mutants(&tf_ctx, ts_path, ts_src, .TS, ts_muts[:], alloc)
	testing.expect_value(t, filtered, 3)

	for m in ts_muts {
		switch m.line {
		case 1: // `number[] = []` -> Compile_Error
			testing.expect_value(t, m.status, Mutant_Status.Compile_Error)
		case 2: // `string[] = []` -> Pending
			testing.expect_value(t, m.status, Mutant_Status.Pending)
		case 3: // `new Array<number>()` -> Compile_Error
			testing.expect_value(t, m.status, Mutant_Status.Compile_Error)
		case 4: // `new Array<string>()` -> Pending
			testing.expect_value(t, m.status, Mutant_Status.Pending)
		case 5: // `(x: number): number => x` -> Compile_Error
			testing.expect_value(t, m.status, Mutant_Status.Compile_Error)
		case 6: // `(x: number) => x` -> Pending
			testing.expect_value(t, m.status, Mutant_Status.Pending)
		}
	}

	// 2. Live Node v22 execution verifying EVERY new mutator family changes runtime behavior cleanly
	//    and dry-run executes with exact baseline semantics!
	node_bin, has_node := _resolve_node_executable("", alloc)
	if !has_node {
		return
	}
	defer delete(node_bin, alloc)

	sut_src := `export const arrowSync = (x) => x * 2;
export const arrowAsync = async (x) => x + 1;
export function greet(name) { return ` + "`hi ${name}`" + `; }
export function emptyTpl() { return ` + "``" + `; }
export function makeEmptyArr() { return []; }
export function makeNewArr(a, b) { return new Array(a, b); }
export function pickSwitch(k) {
	let out = 0;
	switch (k) {
		case 1:
			out = 10;
			break;
		case 2:
			out = 20;
			break;
		default:
			out = 99;
	}
	return out;
}
export function filterPos(arr) { return arr.filter((x) => x > 0); }
export function optFilter(obj) { return obj?.arr?.filter((x) => x > 0).length; }
export function firstChar(s) { return s.charAt(0); }
export function trimLeftStr(s) { return s.trimStart(); }
export function unaryPlus(x) { return +x; }
export function bitwiseNot(x) { return ~x; }
export function bitAnd(a, b) { return a & b; }
export function shiftLeft(a, b) { return a << b; }
export function remAssign(a, b) { let v = a; v %= b; return v; }
export function matchWord(s) { return /\bfoo\b/i.test(s); }
export function matchQuant(s) { return /^a{2,4}$/.test(s); }
`
	sut_muts := make([dynamic]Mutant, 0, 128, alloc)
	defer delete(sut_muts)
	sut_nid: u32 = 1
	testing.expect(t, collect_mutants_for_source(&out_arena, "u3_sut.mjs", "/tmp/u3_sut.mjs", sut_src, .MJS, ALL_MUTATORS, &sut_nid, &sut_muts, alloc), "collect u3_sut.mjs")

	schemata, active_cnt, sch_ok := generate_schemata(sut_src, sut_muts[:], alloc)
	defer delete(schemata, alloc)
	testing.expect(t, sch_ok && active_cnt == len(sut_muts), "u3_sut schemata generated")
	testing.expect(t, validate_schemata_syntax("u3_sut.mjs", schemata, .MJS, alloc), "u3_sut schemata parses with 0 errors")

	sut_path, _ := _join_path_alloc(tmp_dir, "u3_sut.mjs", alloc)
	defer delete(sut_path, alloc)
	testing.expect(t, os.write_entire_file(sut_path, schemata) == nil, "write u3_sut.mjs")

	find_id :: proc(muts: []Mutant, mutator, orig, repl: string) -> u32 {
		for m in muts {
			if m.mutator == mutator && m.original == orig && m.replacement == repl {
				return m.id
			}
		}
		return 0
	}
	find_id_contains :: proc(muts: []Mutant, mutator, orig_sub, repl: string) -> u32 {
		for m in muts {
			if m.mutator == mutator && strings.contains(m.original, orig_sub) && m.replacement == repl {
				return m.id
			}
		}
		return 0
	}

	id_arrow_sync := find_id(sut_muts[:], "arrow", "x * 2", "undefined")
	id_arrow_async := find_id(sut_muts[:], "arrow", "x + 1", "undefined")
	id_tpl_nonempty := find_id(sut_muts[:], "string", "`hi ${name}`", "``")
	id_tpl_empty := find_id(sut_muts[:], "string", "``", "`__mimir_mut__`")
	id_arr_empty := find_id(sut_muts[:], "array", "[]", `["__mimir_mut__"]`)
	id_new_arr := find_id(sut_muts[:], "array", "new Array(a, b)", "new Array()")
	id_switch_c1 := find_id_contains(sut_muts[:], "conditional", "out = 10;", "case 1:")
	id_filter := find_id(sut_muts[:], "method_expr", "arr.filter((x) => x > 0)", "arr")
	id_char_at := find_id(sut_muts[:], "method_expr", "s.charAt(0)", `""`)
	id_trim_pass := find_id(sut_muts[:], "method_expr", "s.trimStart()", "s")
	id_trim_inv := find_id(sut_muts[:], "method_expr", "trimStart", "trimEnd")
	id_uplus := find_id(sut_muts[:], "unary", "+x", "-x")
	id_bnot := find_id(sut_muts[:], "unary", "~x", "x")
	id_band := find_id(sut_muts[:], "bitwise", "a & b", "a | b")
	id_shl := find_id(sut_muts[:], "bitwise", "a << b", "a >> b")
	id_rem_eq := find_id(sut_muts[:], "assignment", "v %= b", "v *= b")
	id_re_flag := find_id(sut_muts[:], "regex", `/\bfoo\b/i`, `/\bfoo\b/`)
	id_re_quant := find_id(sut_muts[:], "regex", `/^a{2,4}$/`, `/^a{2}$/`)

	testing.expect(
		t,
		id_arrow_sync > 0 && id_arrow_async > 0 && id_tpl_nonempty > 0 && id_tpl_empty > 0 &&
		id_arr_empty > 0 && id_new_arr > 0 && id_switch_c1 > 0 && id_filter > 0 &&
		id_char_at > 0 && id_trim_pass > 0 && id_trim_inv > 0 && id_uplus > 0 &&
		id_bnot > 0 && id_band > 0 && id_shl > 0 && id_rem_eq > 0 &&
		id_re_flag > 0 && id_re_quant > 0,
		"located all 18 live-execution target mutants",
	)

	drv_path, _ := _join_path_alloc(tmp_dir, "u3_driver.mjs", alloc)
	defer delete(drv_path, alloc)
	db, _ := strings.builder_make(0, 2048, alloc)
	defer strings.builder_destroy(&db)
	dw := strings.to_writer(&db)
	_, _ = strings.write_string(&db, "import assert from 'node:assert/strict';\nlet activeId = 0;\nglobalThis.__mm = (id) => id === activeId;\nconst m = await import(")
	_ = test_core.write_json_string(dw, sut_path)
	_, _ = strings.write_string(&db, ");\n")
	_, _ = strings.write_string(&db, `
// Baseline dry-run (activeId === 0)
assert.equal(m.arrowSync(3), 6);
assert.equal(await m.arrowAsync(3), 4);
assert.equal(m.greet('Bob'), 'hi Bob');
assert.equal(m.emptyTpl(), '');
assert.deepEqual(m.makeEmptyArr(), []);
assert.deepEqual(m.makeNewArr(1, 2), [1, 2]);
assert.equal(m.pickSwitch(1), 10);
assert.deepEqual(m.filterPos([-1, 2, -3, 4]), [2, 4]);
assert.equal(m.optFilter(null), undefined);
assert.equal(m.optFilter({ arr: [-1, 5] }), 1);
assert.equal(m.firstChar('abc'), 'a');
assert.equal(m.trimLeftStr('  hi  '), 'hi  ');
assert.equal(m.unaryPlus('7'), 7);
assert.equal(m.bitwiseNot(0), -1);
assert.equal(m.bitAnd(6, 3), 2);
assert.equal(m.shiftLeft(4, 1), 8);
assert.equal(m.remAssign(7, 4), 3);
assert.equal(m.matchWord('FOO'), true);
assert.equal(m.matchQuant('aaa'), true);
`)
	fmt.sbprintf(&db, `
// Active mutant verifications
activeId = %d; assert.equal(m.arrowSync(3), undefined);
activeId = %d; assert.equal(await m.arrowAsync(3), undefined);
activeId = %d; assert.equal(m.greet('Bob'), '');
activeId = %d; assert.equal(m.emptyTpl(), '__mimir_mut__');
activeId = %d; assert.deepEqual(m.makeEmptyArr(), ['__mimir_mut__']);
activeId = %d; assert.deepEqual(m.makeNewArr(1, 2), []);
activeId = %d; assert.equal(m.pickSwitch(1), 20); // case 1 emptied -> falls through to case 2!
activeId = %d; assert.deepEqual(m.filterPos([-1, 2]), [-1, 2]);
activeId = %d; assert.equal(m.firstChar('abc'), '');
activeId = %d; assert.equal(m.trimLeftStr('  hi  '), '  hi  ');
activeId = %d; assert.equal(m.trimLeftStr('  hi  '), '  hi');
activeId = %d; assert.equal(m.unaryPlus('7'), -7);
activeId = %d; assert.equal(m.bitwiseNot(0), 0);
activeId = %d; assert.equal(m.bitAnd(6, 3), 7);
activeId = %d; assert.equal(m.shiftLeft(4, 1), 2);
activeId = %d; assert.equal(m.remAssign(7, 4), 28);
activeId = %d; assert.equal(m.matchWord('FOO'), false);
activeId = %d; assert.equal(m.matchQuant('aaa'), false);
`,
		id_arrow_sync, id_arrow_async, id_tpl_nonempty, id_tpl_empty,
		id_arr_empty, id_new_arr, id_switch_c1, id_filter,
		id_char_at, id_trim_pass, id_trim_inv, id_uplus,
		id_bnot, id_band, id_shl, id_rem_eq,
		id_re_flag, id_re_quant,
	)
	testing.expect(t, os.write_entire_file(drv_path, strings.to_string(db)) == nil, "write u3_driver.mjs")

	argv := [2]string{node_bin, drv_path}
	pr := test_core.run_command_with_pgid_timeout(test_core.Proc_Options{
		argv       = argv[:],
		timeout_ms = 5000,
	}, alloc)
	testing.expectf(t, pr.err == .None && pr.exit_code == 0, "live Node v22 U3 execution failed: err=%v exit=%d", pr.err, pr.exit_code)
}

// =============================================================================
// 23. Upgrade Track U3 Red-Team Regressions (P0-2, P0-3, P1-1/2/3, P2-1/2/3)
// =============================================================================

@(test)
test_u3_redteam_p0_p1_p2_regressions :: proc(t: ^testing.T) {
	alloc := context.allocator
	out_arena: arena.Arena
	testing.expect(t, arena.init(&out_arena, {mode = .Growing_VM, reserve_size = 2 * mem.Megabyte}) == nil, "arena init")
	defer arena.destroy(&out_arena)

	find_line :: proc(text: string, needle: string) -> u32 {
		ln: u32 = 1
		s := text
		for line in strings.split_lines_iterator(&s) {
			if strings.contains(line, needle) {
				return ln
			}
			ln += 1
		}
		return 0
	}

	// 1. P0-2: Loop-test expression ancestor traversal + negation parity (`while (!(a && b))`)!
	loop_src := `export async function loops(a: boolean, b: boolean, c: boolean, arr: number[], check: (v: boolean) => boolean) {
	let x = false;
	while (check(a && b)) { break; }
	for (; c ? (a && b) : false;) { break; }
	while ((x = a && b)) { break; }
	while (await (a && b)) { break; }
	while ((a && b) as boolean) { break; }
	while (!(a && b)) { break; }
	while (!!(a && b)) { break; }
	while (arr.some((z) => a && b)) { break; }
	return x;
}
`
	loop_muts := make([dynamic]Mutant, 0, 64, alloc)
	defer delete(loop_muts)
	nid: u32 = 1
	testing.expect(t, collect_mutants_for_source(&out_arena, "loops.ts", "/tmp/loops.ts", loop_src, .TS, {.Conditional}, &nid, &loop_muts, alloc), "collect loops.ts")

	l_call := find_line(loop_src, "while (check(a && b))")
	l_for_tern := find_line(loop_src, "for (; c ? (a && b) : false;)")
	l_assign := find_line(loop_src, "while ((x = a && b))")
	l_await := find_line(loop_src, "while (await (a && b))")
	l_ts_as := find_line(loop_src, "while ((a && b) as boolean)")
	l_neg := find_line(loop_src, "while (!(a && b))")
	l_dbl_neg := find_line(loop_src, "while (!!(a && b))")
	l_arrow := find_line(loop_src, "while (arr.some((z) => a && b))")

	has_cond_on_line :: proc(muts: []Mutant, ln: u32, orig, repl: string) -> bool {
		for m in muts {
			if m.mutator == "conditional" && m.line == ln && m.original == orig && m.replacement == repl {
				return true
			}
		}
		return false
	}

	for ln in ([?]u32{l_call, l_for_tern, l_assign, l_await, l_ts_as, l_dbl_neg}) {
		testing.expectf(t, !has_cond_on_line(loop_muts[:], ln, "a && b", "true"), "P0-2 line %d must suppress true", ln)
		testing.expectf(t, has_cond_on_line(loop_muts[:], ln, "a && b", "false"), "P0-2 line %d must allow false", ln)
	}
	// Odd negation parity: `while (!(a && b))` suppresses `false` (would become `!false` = `true`), allows `true`!
	testing.expect(t, has_cond_on_line(loop_muts[:], l_neg, "a && b", "true"), "P0-2 while(!(a && b)) allows true")
	testing.expect(t, !has_cond_on_line(loop_muts[:], l_neg, "a && b", "false"), "P0-2 while(!(a && b)) suppresses false")
	// Arrow boundary stops loop-test climb: BOTH `true` and `false` emitted!
	testing.expect(t, has_cond_on_line(loop_muts[:], l_arrow, "a && b", "true"), "P0-2 arrow boundary allows true")
	testing.expect(t, has_cond_on_line(loop_muts[:], l_arrow, "a && b", "false"), "P0-2 arrow boundary allows false")

	// 2. P0-3 & P1-1: Optional-chain `method_expr` preserves `?.` (`opt?.arr?.length`, `arr?.[0]`, `1?.length`)
	//    AND `type_filter` preserves both `opt?.arr?.filter(...).length` AND `var`-hoisted `Switch_Case_Body`!
	tmp_dir := _make_temp_test_dir(t, "u3_rt_tf", alloc)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	tf_path, _ := _join_path_alloc(tmp_dir, "rt_u3.ts", alloc)
	defer delete(tf_path, alloc)
	tf_src := `export function optLen(opt?: { arr?: number[] }): number | undefined {
	return opt?.arr?.filter((x) => x > 0).length;
}
export function optIdx(arr?: number[]): number | undefined {
	return arr?.filter((x) => x > 0)[0];
}
export function optAlready(opt?: { arr?: number[] }): number | undefined {
	return opt?.arr?.filter((x) => x > 0)?.length;
}
export function numOpt(): number | undefined {
	return (1 as any)?.trim().length;
}
export function varHoistSwitch(k: number): number {
	switch (k) {
		case 1:
			var hoisted = 10;
			break;
		case 2:
			hoisted = 20;
			break;
		default:
			hoisted = 30;
	}
	return hoisted;
}
`
	testing.expect(t, os.write_entire_file(tf_path, tf_src) == nil, "write rt_u3.ts")

	tf_muts := make([dynamic]Mutant, 0, 32, alloc)
	defer delete(tf_muts)
	testing.expect(t, collect_mutants_for_source(&out_arena, "rt_u3.ts", tf_path, tf_src, .TS, {.Method_Expr, .Conditional}, &nid, &tf_muts, alloc), "collect rt_u3.ts")

	testing.expect(t, _has_exact_mutant(tf_muts[:], "method_expr", "opt?.arr?.filter((x) => x > 0).length", "opt?.arr?.length"), "P0-3 dot -> ?.")
	testing.expect(t, _has_exact_mutant(tf_muts[:], "method_expr", "arr?.filter((x) => x > 0)[0]", "arr?.[0]"), "P0-3 bracket -> ?.[")
	testing.expect(t, _has_exact_mutant(tf_muts[:], "method_expr", "opt?.arr?.filter((x) => x > 0)?.length", "opt?.arr?.length"), "P0-3 already optional stays ?.")
	testing.expect(t, _has_exact_mutant(tf_muts[:], "method_expr", "(1 as any)?.trim().length", "(1 as any)?.length"), "P0-3 num optional preserves ?.")

	tf_ctx: Type_Filter_Context
	testing.expect(t, type_filter_init(&tf_ctx, tmp_dir, alloc), "type_filter_init")
	defer type_filter_destroy(&tf_ctx)
	_ = type_filter_file_mutants(&tf_ctx, tf_path, tf_src, .TS, tf_muts[:], alloc)

	found_opt_len := false
	found_var_case1 := false
	for m in tf_muts {
		if m.mutator == "method_expr" && m.replacement == "opt?.arr?.length" {
			found_opt_len = true
			testing.expect_value(t, m.status, Mutant_Status.Pending)
		}
		if m.schemata_kind == .Switch_Case_Body && strings.contains(m.original, "var hoisted = 10;") {
			found_var_case1 = true
			testing.expect_value(t, m.status, Mutant_Status.Pending)
		}
	}
	testing.expect(t, found_opt_len, "P0-3 opt?.arr?.length checked and stayed Pending (no false TS18048)")
	testing.expect(t, found_var_case1, "P1-1 var-hoisted switch case checked and stayed Pending (no false TS2304)")

	// Verify bare `1?.trim().length` + `arr?.filter(fn)(1)` parse cleanly in JS schemata!
	js_opt_src := "export const a = 1?.trim().length;\nexport const b = arr?.filter((x) => x > 0)(1);\n"
	js_opt_muts := make([dynamic]Mutant, 0, 16, alloc)
	defer delete(js_opt_muts)
	testing.expect(t, collect_mutants_for_source(&out_arena, "opt.js", "/tmp/opt.js", js_opt_src, .JS, {.Method_Expr}, &nid, &js_opt_muts, alloc), "collect opt.js")
	testing.expect(t, _has_exact_mutant(js_opt_muts[:], "method_expr", "1?.trim().length", "1?.length"), "P0-3 1?.trim().length -> 1?.length (never 1.length)")
	testing.expect(t, _has_exact_mutant(js_opt_muts[:], "method_expr", "arr?.filter((x) => x > 0)(1)", "arr?.(1)"), "P0-3 paren call -> ?.(")
	js_opt_sch, _, js_opt_ok := generate_schemata(js_opt_src, js_opt_muts[:], alloc)
	defer delete(js_opt_sch, alloc)
	testing.expect(t, js_opt_ok && validate_schemata_syntax("opt.js", js_opt_sch, .JS, alloc), "P0-3 JS schemata parses cleanly")

	// 3. P1-2, P1-3 & P2-1: Regex negated caret escaping, `{1,m}`/`{1,}` dedup, and lazy `{2,5}?` -> `{0,5}?`!
	has_re :: proc(cands: []string, expected: string) -> bool {
		for s in cands {
			if s == expected {
				return true
			}
		}
		return false
	}
	{
		lit1 := ast.RegExp_Literal{raw = `/[^^]/`}
		c1 := generate_regex_mutations(&lit1, alloc)
		defer { for s in c1 { delete(s, alloc) }; delete(c1) }
		testing.expect(t, has_re(c1[:], `/[\^]/`), "P1-2 /[^^]/ -> /[\\^]/")
		testing.expect(t, !has_re(c1[:], `/[^]/`), "P1-2 /[^^]/ must NOT emit /[^]/")

		lit2 := ast.RegExp_Literal{raw = `/[^^a]/`}
		c2 := generate_regex_mutations(&lit2, alloc)
		defer { for s in c2 { delete(s, alloc) }; delete(c2) }
		testing.expect(t, has_re(c2[:], `/[\^a]/`), "P1-2 /[^^a]/ -> /[\\^a]/")
		testing.expect(t, !has_re(c2[:], `/[^a]/`), "P1-2 /[^^a]/ must NOT emit /[^a]/")

		lit3 := ast.RegExp_Literal{raw = `/\d{1,4}/`}
		c3 := generate_regex_mutations(&lit3, alloc)
		defer { for s in c3 { delete(s, alloc) }; delete(c3) }
		testing.expect(t, has_re(c3[:], `/\d/`), "P1-3 \\d{1,4} -> \\d")
		testing.expect(t, has_re(c3[:], `/\d{0,4}/`), "P1-3 \\d{1,4} -> \\d{0,4}")
		testing.expect(t, !has_re(c3[:], `/\d{1}/`), "P1-3 \\d{1,4} must NOT emit duplicate \\d{1}")

		lit4 := ast.RegExp_Literal{raw = `/\d{1,}/`}
		c4 := generate_regex_mutations(&lit4, alloc)
		defer { for s in c4 { delete(s, alloc) }; delete(c4) }
		testing.expect(t, has_re(c4[:], `/\d/`), "P1-3 \\d{1,} -> \\d")
		testing.expect(t, !has_re(c4[:], `/\d{1}/`), "P1-3 \\d{1,} must NOT emit duplicate \\d{1}")

		lit5 := ast.RegExp_Literal{raw = `/x{2,5}?/`}
		c5 := generate_regex_mutations(&lit5, alloc)
		defer { for s in c5 { delete(s, alloc) }; delete(c5) }
		testing.expect(t, has_re(c5[:], `/x{0,5}?/`), "P2-1 lazy x{2,5}? preserves lazy ? -> x{0,5}?")
		testing.expect(t, !has_re(c5[:], `/x{0,5}/`), "P2-1 lazy x{2,5}? does not drop ? in {0,5}")
	}

	// 4. P2-2 & P2-3: `void (0)`, nested-paren `typeof`, and trailing switch case with empty following cases!
	p2_src := `export const v1 = () => void (0);
export const v2 = () => (void ((0)));
export function guards(x: any, k: number) {
	const t1 = typeof x === ((("string")));
	const t2 = typeof x === (((` + "`number`" + `)));
	switch (k) {
		case 1:
			break;
		case 2:
		default:
	}
	let r = 0;
	switch (k) {
		case 1:
			break;
		case 2:
		case 3:
			r = 3;
			break;
	}
	return [t1, t2, r];
}
`
	p2_muts := make([dynamic]Mutant, 0, 32, alloc)
	defer delete(p2_muts)
	testing.expect(t, collect_mutants_for_source(&out_arena, "p2.ts", "/tmp/p2.ts", p2_src, .TS, {.Arrow, .String, .Conditional}, &nid, &p2_muts, alloc), "collect p2.ts")

	for m in p2_muts {
		testing.expect(t, m.mutator != "arrow", "P2-2 void (0) and (void ((0))) skipped by arrow")
		testing.expect(t, m.mutator != "string", "P2-2 nested-paren typeof string & template literal skipped")
	}
	// First switch `case 1: break; case 2: default:` is trailing -> skipped;
	// Second switch `case 1: break; case 2: case 3: r = 3; break;` is non-trailing -> mutated!
	l_sw1_c1 := find_line(p2_src, "case 1:")
	sw1_c1_hit := false
	sw2_c1_hit := false
	for m in p2_muts {
		if m.schemata_kind == .Switch_Case_Body && m.replacement == "case 1:" {
			if m.line == l_sw1_c1 {
				sw1_c1_hit = true
			} else {
				sw2_c1_hit = true
			}
		}
	}
	testing.expect(t, !sw1_c1_hit, "P2-3 case 1: break followed only by empty cases skipped")
	testing.expect(t, sw2_c1_hit, "P2-3 case 1: break followed by non-empty case 3 kept")
}

@(private = "file")
_Mutate_Cache_Race_Arg :: struct {
	ws_root:   string,
	cache_dir: string,
	barrier:   ^sync.Barrier,
	alloc:     mem.Allocator,
	opened:    bool,
	writable:  bool,
}

@(private = "file")
_mutate_cache_race_worker :: proc(t: ^thread.Thread) {
	arg := (^_Mutate_Cache_Race_Arg)(t.data)
	defer free_all(context.temp_allocator)
	sync.barrier_wait(arg.barrier)
	c := mutate_cache_open(arg.cache_dir, arg.ws_root, arg.alloc)
	arg.opened = c.opened
	arg.writable = c.writable
	mutate_cache_close(&c)
}

@(private = "file")
_mutate_make_symlink :: proc(target: string, link_path: string, alloc: mem.Allocator) -> bool {
	tc, e1 := strings.clone_to_cstring(target, alloc)
	if e1 != .None {
		return false
	}
	defer delete(tc, alloc)
	lc, e2 := strings.clone_to_cstring(link_path, alloc)
	if e2 != .None {
		return false
	}
	defer delete(lc, alloc)
	return posix.symlink(tc, lc) == .OK
}

@(test)
test_f1_mutate_cache_parallel_fresh_and_symlink_confinement :: proc(t: ^testing.T) {
	alloc := context.allocator

	ws := _make_temp_test_dir(t, "f1_mut_ws", alloc)
	defer {
		_ = os.remove_all(ws)
		delete(ws, alloc)
	}
	outside := _make_temp_test_dir(t, "f1_mut_out", alloc)
	defer {
		_ = os.remove_all(outside)
		delete(outside, alloc)
	}

	// 1. 8 threads opening fresh `<ws>/.mimir/cache` simultaneously without race errors!
	cache_dir, _ := _join_path_alloc(ws, ".mimir/cache", alloc)
	defer delete(cache_dir, alloc)

	THREADS :: 8
	barrier: sync.Barrier
	sync.barrier_init(&barrier, THREADS)
	args: [THREADS]_Mutate_Cache_Race_Arg
	threads: [THREADS]^thread.Thread
	for i in 0 ..< THREADS {
		args[i] = _Mutate_Cache_Race_Arg{
			ws_root   = ws,
			cache_dir = cache_dir,
			barrier   = &barrier,
			alloc     = alloc,
		}
		threads[i] = thread.create(_mutate_cache_race_worker)
		threads[i].data = &args[i]
		thread.start(threads[i])
	}
	for i in 0 ..< THREADS {
		thread.join(threads[i])
		thread.destroy(threads[i])
		testing.expectf(t, args[i].opened && args[i].writable, "worker %d mutate_cache_open failed", i)
	}

	gi_path, _ := _join_path_alloc(cache_dir, ".gitignore", alloc)
	defer delete(gi_path, alloc)
	gi_bytes, rerr := os.read_entire_file(gi_path, alloc)
	testing.expect_value(t, rerr, nil)
	if rerr == nil {
		defer delete(gi_bytes, alloc)
		testing.expect_value(t, string(gi_bytes), "*\n")
	}

	// 2. Symlinked cache_dir escaping workspace fails closed (unopened, zero outside writes)!
	esc_link, _ := _join_path_alloc(ws, ".esc-cache", alloc)
	defer delete(esc_link, alloc)
	testing.expect(t, _mutate_make_symlink(outside, esc_link, alloc))

	c_esc := mutate_cache_open(esc_link, ws, alloc)
	defer mutate_cache_close(&c_esc)
	testing.expect(t, !c_esc.opened && !c_esc.writable, "symlink escape must fail closed")

	outside_gi, _ := _join_path_alloc(outside, ".gitignore", alloc)
	defer delete(outside_gi, alloc)
	testing.expect(t, !os.exists(outside_gi), "symlink escape must NEVER write outside/.gitignore")

	// 3. `discover_target_files` with custom `cache_dir` prunes files inside it.
	src_dir, _ := _join_path_alloc(ws, "src", alloc)
	defer delete(src_dir, alloc)
	_ = os.make_directory_all(src_dir)
	good_f, _ := _join_path_alloc(src_dir, "ok.ts", alloc)
	defer delete(good_f, alloc)
	_ = os.write_entire_file(good_f, "export const x = 1;\n")

	custom_c, _ := _join_path_alloc(ws, ".custom-cache/src", alloc)
	defer delete(custom_c, alloc)
	_ = os.make_directory_all(custom_c)
	bad_f, _ := _join_path_alloc(custom_c, "skip.ts", alloc)
	defer delete(bad_f, alloc)
	_ = os.write_entire_file(bad_f, "export const y = 2;\n")

	tgts, tok := discover_target_files(ws, nil, []string{"**/*.ts"}, []string{"**/*.test.*"}, false, nil, alloc, ".custom-cache")
	defer destroy_target_files(&tgts, alloc)
	testing.expect(t, tok)
	testing.expect_value(t, len(tgts), 1)
	if len(tgts) == 1 {
		testing.expect_value(t, tgts[0].rel_path, "src/ok.ts")
	}
}

@(test)
test_mutate_fail_fast_on_node_runner :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_dir, tmp_err := os.make_directory_temp("", "mimir-mutate-node-runner-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	src_dir, _ := _join_path_alloc(tmp_dir, "src", alloc)
	defer delete(src_dir, alloc)
	testing.expect_value(t, os.make_directory_all(src_dir), nil)
	math_f, _ := _join_path_alloc(src_dir, "math.ts", alloc)
	defer delete(math_f, alloc)
	testing.expect_value(t, os.write_entire_file(math_f, "export function add(a: number, b: number): number { return a + b; }\n"), nil)

	opts := default_mutate_options()
	opts.project_root = tmp_dir
	opts.has_test_cfg = true
	opts.test_cfg.runner = .Node

	res := run_mutate(opts, alloc)
	defer mutate_result_destroy(&res)

	testing.expect(t, !res.ok, "runner = .Node must fail fast")
	testing.expect_value(t, len(res.mutants), 0)
	testing.expect_value(t, len(res.diagnostics), 1)
	if len(res.diagnostics) == 1 {
		testing.expect_value(t, res.diagnostics[0].code, DIAG_X_MUTATE_RUNNER_UNAVAIL)
		testing.expect(t, strings.contains(res.diagnostics[0].message, "vitest"), "message must explain vitest requirement")
		testing.expect(t, strings.contains(res.diagnostics[0].message, "'node'"), "message must name configured 'node' runner")
	}
}

@(test)
test_polyglot_root_mutate_discovery_type_filter_env_hash_and_rebase :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_dir, tmp_err := os.make_directory_temp("", "mimir-mutate-polyglot-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	if tmp_err != nil {
		return
	}
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	// Polyglot root layout: NO root `src/`, NO root `package.json`, NO root `tsconfig.json`.
	// Rust crate under `crates/`, JS/TS frontend under `apps/desktop/frontend/`.
	crates_dir, _ := _join_path_alloc(tmp_dir, "crates/core/src", alloc)
	defer delete(crates_dir, alloc)
	testing.expect_value(t, os.make_directory_all(crates_dir), nil)
	rust_f, _ := _join_path_alloc(crates_dir, "lib.rs", alloc)
	defer delete(rust_f, alloc)
	testing.expect_value(t, os.write_entire_file(rust_f, "pub fn add(a: i32, b: i32) -> i32 { a + b }\n"), nil)

	fe_dir, _ := _join_path_alloc(tmp_dir, "apps/desktop/frontend", alloc)
	defer delete(fe_dir, alloc)
	fe_src, _ := _join_path_alloc(fe_dir, "src", alloc)
	defer delete(fe_src, alloc)
	testing.expect_value(t, os.make_directory_all(fe_src), nil)

	pkg_json_p, _ := _join_path_alloc(fe_dir, "package.json", alloc)
	defer delete(pkg_json_p, alloc)
	testing.expect_value(t, os.write_entire_file(pkg_json_p, `{"name":"desktop-frontend","type":"module"}` + "\n"), nil)

	ts_root_p, _ := _join_path_alloc(fe_dir, "tsconfig.json", alloc)
	defer delete(ts_root_p, alloc)
	testing.expect_value(t, os.write_entire_file(ts_root_p, `{"files":[],"references":[{"path":"./tsconfig.app.json"}]}` + "\n"), nil)

	ts_app_p, _ := _join_path_alloc(fe_dir, "tsconfig.app.json", alloc)
	defer delete(ts_app_p, alloc)
	testing.expect_value(t, os.write_entire_file(ts_app_p, `{
	"compilerOptions": {
		"strict": true,
		"target": "ES2022",
		"jsx": "preserve",
		"paths": { "@/*": ["./src/*"] }
	},
	"include": ["src"]
}` + "\n"), nil)

	vitest_cfg_p, _ := _join_path_alloc(fe_dir, "vitest.config.ts", alloc)
	defer delete(vitest_cfg_p, alloc)
	testing.expect_value(t, os.write_entire_file(vitest_cfg_p, "export default { test: { environment: 'node' } };\n"), nil)

	mimir_toml_p, _ := _join_path_alloc(tmp_dir, "mimir.toml", alloc)
	defer delete(mimir_toml_p, alloc)
	testing.expect_value(t, os.write_entire_file(mimir_toml_p, "[workspace]\ninclude = [\"apps/desktop/frontend/**\"]\nignore = [\"crates/**\"]\n"), nil)

	types_p, _ := _join_path_alloc(fe_src, "types.ts", alloc)
	defer delete(types_p, alloc)
	testing.expect_value(t, os.write_entire_file(types_p, "export type Score = number;\n"), nil)

	math_src :: "import type { Score } from \"@/types\";\n" +
		"export function compute(a: Score, b: Score): number {\n" +
		"  const m = new Map<string, number>();\n" +
		"  m.set(\"sum\", a + b);\n" +
		"  return m.get(\"sum\") ?? 0;\n" +
		"}\n" +
		"export function formatLabel(flag: boolean): string {\n" +
		"  return flag ? \"ok\" : \"no\";\n" +
		"}\n"
	math_p, _ := _join_path_alloc(fe_src, "math.ts", alloc)
	defer delete(math_p, alloc)
	testing.expect_value(t, os.write_entire_file(math_p, math_src), nil)

	tsx_src :: "export interface ButtonProps { count: number; disabled: boolean; }\n" +
		"export function renderBadge(p: ButtonProps): number {\n" +
		"  const next = p.count + 1;\n" +
		"  return p.disabled ? 0 : next;\n" +
		"}\n" +
		"export function Button(p: ButtonProps) {\n" +
		"  const active = !p.disabled;\n" +
		"  return <button data-active={active}>{p.count + 1}</button>;\n" +
		"}\n"
	tsx_p, _ := _join_path_alloc(fe_src, "Button.tsx", alloc)
	defer delete(tsx_p, alloc)
	testing.expect_value(t, os.write_entire_file(tsx_p, tsx_src), nil)

	test_p, _ := _join_path_alloc(fe_src, "math.test.ts", alloc)
	defer delete(test_p, alloc)
	testing.expect_value(t, os.write_entire_file(test_p, "export const t = 1;\n"), nil)

	// 1. Default `[test.mutate].include` (`nil` or `["src/**"]`) auto-expands to `<pkg_rel>/src/**`
	//    when `<root>/src` is absent, excludes tests & `crates/**`.
	ws_inc := [1]string{"apps/desktop/frontend/**"}
	ws_ign := [1]string{"crates/**"}
	tgts, tok := discover_target_files(tmp_dir, nil, nil, nil, false, nil, alloc, "", ws_inc[:], ws_ign[:], true)
	defer destroy_target_files(&tgts, alloc)
	testing.expect(t, tok, "polyglot discover_target_files must succeed")
	found_math := false
	found_tsx := false
	found_test := false
	for tf in tgts {
		if tf.rel_path == "apps/desktop/frontend/src/math.ts" {
			found_math = true
		}
		if tf.rel_path == "apps/desktop/frontend/src/Button.tsx" {
			found_tsx = true
		}
		if strings.contains(tf.rel_path, ".test.") {
			found_test = true
		}
	}
	testing.expect(t, found_math, "must discover apps/desktop/frontend/src/math.ts")
	testing.expect(t, found_tsx, "must discover apps/desktop/frontend/src/Button.tsx")
	testing.expect(t, !found_test, "must exclude test files")

	// Default explicit `["src/**"]` intersected with narrower `[workspace].include` stays bounded!
	def_inc := [1]string{"src/**"}
	narrow_ws_inc := [1]string{"apps/desktop/frontend/src/math.ts"}
	tgts_narrow, tok_n := discover_target_files(tmp_dir, nil, def_inc[:], nil, false, nil, alloc, "", narrow_ws_inc[:], ws_ign[:], true)
	defer destroy_target_files(&tgts_narrow, alloc)
	testing.expect(t, tok_n)
	testing.expect_value(t, len(tgts_narrow), 1)
	if len(tgts_narrow) == 1 {
		testing.expect_value(t, tgts_narrow[0].rel_path, "apps/desktop/frontend/src/math.ts")
	}

	// Explicit non-default `[test.mutate].include` stays 100% literal!
	explicit_inc := [1]string{"apps/desktop/frontend/src/Button.tsx"}
	tgts_lit, tok_lit := discover_target_files(tmp_dir, nil, explicit_inc[:], nil, false, nil, alloc, "", ws_inc[:], ws_ign[:], true)
	defer destroy_target_files(&tgts_lit, alloc)
	testing.expect(t, tok_lit)
	testing.expect_value(t, len(tgts_lit), 1)
	if len(tgts_lit) == 1 {
		testing.expect_value(t, tgts_lit[0].rel_path, "apps/desktop/frontend/src/Button.tsx")
	}

	// 2. Per-file owning `tsconfig.json` (solution-style -> `tsconfig.app.json`) + embedded libs
	//    on BOTH TS (`@/*` alias + `Map`) and JSX/TSX (`Button.tsx`) without false `.Compile_Error`!
	mut_arena: arena.Arena
	testing.expect_value(t, arena.init(&mut_arena, arena.Arena_Options{mode = .Growing_VM, reserve_size = 512 * mem.Kilobyte}), nil)
	defer arena.destroy(&mut_arena)

	next_id: u32 = 1
	math_muts := make([dynamic]Mutant, 0, 16, alloc)
	defer delete(math_muts)
	testing.expect(t, collect_mutants_for_source(
		&mut_arena,
		"apps/desktop/frontend/src/math.ts",
		math_p,
		math_src,
		.TS,
		{.Arithmetic, .String},
		&next_id,
		&math_muts,
		alloc,
	))
	testing.expect(t, len(math_muts) > 0, "expected mutants in math.ts")

	tsx_muts := make([dynamic]Mutant, 0, 16, alloc)
	defer delete(tsx_muts)
	testing.expect(t, collect_mutants_for_source(
		&mut_arena,
		"apps/desktop/frontend/src/Button.tsx",
		tsx_p,
		tsx_src,
		.TSX,
		{.Arithmetic, .Unary},
		&next_id,
		&tsx_muts,
		alloc,
	))
	testing.expect(t, len(tsx_muts) > 0, "expected mutants in Button.tsx")

	tf_ctx: Type_Filter_Context
	testing.expect(t, type_filter_init(&tf_ctx, tmp_dir, alloc), "type_filter_init on polyglot root")
	defer type_filter_destroy(&tf_ctx)

	_ = type_filter_file_mutants(&tf_ctx, math_p, math_src, .TS, math_muts[:], alloc)
	math_pending := 0
	for m in math_muts {
		if m.status == .Pending {
			math_pending += 1
		}
	}
	testing.expect(t, math_pending > 0, "valid math.ts mutants using Map + @/types must stay Pending (no false Compile_Error)")

	_ = type_filter_file_mutants(&tf_ctx, tsx_p, tsx_src, .TSX, tsx_muts[:], alloc)
	tsx_pending := 0
	for m in tsx_muts {
		if m.status == .Pending {
			tsx_pending += 1
		}
	}
	testing.expectf(t, tsx_pending == len(tsx_muts), "valid TSX mutants must not falsely become Compile_Error (pending=%d total=%d)", tsx_pending, len(tsx_muts))

	// 3. Per-package `env_hash` hashes `apps/desktop/frontend/{package.json,vitest.config.ts,tsconfig*.json}` AND root `mimir.toml`!
	h1 := compute_env_hash(tmp_dir, "vitest", alloc, pkg_root = fe_dir)
	testing.expect_value(t, os.write_entire_file(vitest_cfg_p, "export default { test: { environment: 'happy-dom' } };\n"), nil)
	h2 := compute_env_hash(tmp_dir, "vitest", alloc, pkg_root = fe_dir)
	testing.expect(t, h2 != h1, "editing apps/desktop/frontend/vitest.config.ts must invalidate env_hash")

	testing.expect_value(t, os.write_entire_file(pkg_json_p, `{"name":"desktop-frontend","version":"1.0.1","type":"module"}` + "\n"), nil)
	h3 := compute_env_hash(tmp_dir, "vitest", alloc, pkg_root = fe_dir)
	testing.expect(t, h3 != h2, "editing apps/desktop/frontend/package.json must invalidate env_hash")

	testing.expect_value(t, os.write_entire_file(mimir_toml_p, "[workspace]\ninclude = [\"apps/desktop/frontend/**\"]\n# changed\n"), nil)
	h4 := compute_env_hash(tmp_dir, "vitest", alloc, pkg_root = fe_dir)
	testing.expect(t, h4 != h3, "editing root mimir.toml must invalidate env_hash")

	// 4. Dry-run coverage normalization (pkg_root-relative & abs -> norm_root-relative) + rebasing back to pkg_root!
	cov_p, _ := _join_path_alloc(tmp_dir, "polyglot-cov.ndjson", alloc)
	defer delete(cov_p, alloc)
	ndjson, nd_err := strings.concatenate({
		`{"type":"test","file":"`, test_p, `","name":"abs","duration_ms":4,"ids":[1]}` + "\n",
		`{"type":"test","file":"src/button.test.tsx","name":"rel","duration_ms":3,"ids":[2]}` + "\n",
	}, alloc)
	testing.expect_value(t, nd_err, mem.Allocator_Error.None)
	defer delete(ndjson, alloc)
	testing.expect_value(t, os.write_entire_file(cov_p, ndjson), nil)

	cov, cok := parse_dry_run_coverage_dir(cov_p, tmp_dir, alloc, fe_dir)
	defer dry_run_coverage_destroy(&cov)
	testing.expect(t, cok)
	testing.expect_value(t, len(cov.mutant_test_files[1]), 1)
	if len(cov.mutant_test_files[1]) == 1 {
		testing.expect_value(t, cov.mutant_test_files[1][0], "apps/desktop/frontend/src/math.test.ts")
	}
	testing.expect_value(t, len(cov.mutant_test_files[2]), 1)
	if len(cov.mutant_test_files[2]) == 1 {
		testing.expect_value(t, cov.mutant_test_files[2][0], "apps/desktop/frontend/src/button.test.tsx")
	}

	norm_cov_tests := [2]string{
		"apps/desktop/frontend/src/math.test.ts",
		"apps/desktop/frontend/src/button.test.tsx",
	}
	rebased := rebase_covering_tests_for_pkg(tmp_dir, fe_dir, norm_cov_tests[:], alloc)
	defer {
		for rt in rebased {
			delete(rt, alloc)
		}
		delete(rebased, alloc)
	}
	testing.expect_value(t, len(rebased), 2)
	if len(rebased) == 2 {
		testing.expect_value(t, rebased[0], "src/math.test.ts")
		testing.expect_value(t, rebased[1], "src/button.test.tsx")
	}

	// 5. `render_vitest_mutate_mjs` includes BOTH `pkg_root` (`projectRoot`) and `norm_root` (`workspaceRoot`) in `server.fs.allow`.
	rendered_cfg, r_ok := render_vitest_mutate_mjs(fe_dir, "/sb/pkg-0/mutate-setup.mjs", "/sb/pkg-0/manifest.json", "", alloc, tmp_dir)
	testing.expect(t, r_ok)
	defer delete(rendered_cfg, alloc)
	testing.expect(t, strings.contains(rendered_cfg, fe_dir), "vitest.mutate.mjs must embed pkg_root")
	testing.expect(t, strings.contains(rendered_cfg, tmp_dir), "vitest.mutate.mjs must embed workspace_root")
	testing.expect(t, strings.contains(rendered_cfg, "[projectRoot, workspaceRoot, path.dirname(setupFile), path.dirname(manifestPath)]"), "server.fs.allow must include both projectRoot and workspaceRoot")
}
