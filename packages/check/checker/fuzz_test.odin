package checker

import "core:fmt"
import "core:strings"
import "core:testing"
import "core:time"
import "mimir:diag"
import program "mimir_check:program"

@(private = "file", require_results)
_fuzz_check_single :: proc(t: ^testing.T, src: string) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/fuzz.ts", content = src}}
	roots := [1]string{"/fuzz.ts"}
	res := check_memory_files(files[:], roots[:])
	testing.expect(t, res.prog != nil && res.checker != nil, "check_memory_files failed to allocate/load")
	return res
}

@(private = "file")
_fuzz_expect_no_errors :: proc(t: ^testing.T, res: ^Check_Memory_Result) {
	if res.has_errors {
		for d in res.diags.items {
			fmt.printf("  unexpected fuzz diag: code=%v tag=%s exp=%q found=%q\n", d.code, d.tag, d.expected, d.found)
		}
	}
	testing.expectf(t, !res.has_errors, "expected 0 errors, got %d", len(res.diags.items))
}

@(private = "file")
_fuzz_expect_code :: proc(t: ^testing.T, res: ^Check_Memory_Result, code: diag.Diag_Code) {
	for d in res.diags.items {
		if d.code == code {
			return
		}
	}
	testing.expectf(t, false, "expected diag code %v, got %d diags", code, len(res.diags.items))
}

@(test)
test_fuzz_type_bombs :: proc(t: ^testing.T) {
	t0 := time.now()

	// 1. Infinitely expanding coinductive generic + mutual recursive generics.
	{
		res := _fuzz_check_single(
			t,
			`interface Box<T> { v: T; }
type Inf<T> = { next: Inf<Box<T>> };
declare const a: Inf<string>;
declare const b: Inf<number>;
const bad: Inf<number> = a;
type MutA<T> = { b: MutB<T[]> };
type MutB<T> = { a: MutA<T[]> };
declare const ma: MutA<string>;
const mb: MutA<number> = ma;
`,
		)
		defer check_memory_result_destroy(&res)
		testing.expect(t, res.prog != nil && res.checker != nil, "coinductive type bombs must not fail fatally")
	}

	// 2. Deep recursive conditional exceeding 1000-step tail cap -> DIAG_T_TYPE_COMPLEXITY_LIMIT.
	{
		res := _fuzz_check_single(
			t,
			`type CountDown<S extends string> = S extends "" ? "done" : CountDown<S>;
type Boom = CountDown<"infinite">;
const x: Boom = "done";
`,
		)
		defer check_memory_result_destroy(&res)
		testing.expect(t, res.prog != nil && res.checker != nil, "recursive conditional bomb must terminate cleanly")
		_fuzz_expect_code(t, &res, diag.DIAG_T_TYPE_COMPLEXITY_LIMIT)
	}

	// 3. Template literal cartesian explosion (20^5 = 3,200,000 combinations -> stopped at 100k cap!).
	{
		res := _fuzz_check_single(
			t,
			`type U = "a0"|"a1"|"a2"|"a3"|"a4"|"a5"|"a6"|"a7"|"a8"|"a9"|"b0"|"b1"|"b2"|"b3"|"b4"|"b5"|"b6"|"b7"|"b8"|"b9";
type Huge = ` + "`${U}-${U}-${U}-${U}-${U}`" + `;
const s: Huge = "a0-a0-a0-a0-a0";
`,
		)
		defer check_memory_result_destroy(&res)
		testing.expect(t, res.prog != nil && res.checker != nil, "template cartesian bomb must terminate cleanly")
		_fuzz_expect_code(t, &res, diag.DIAG_T_TYPE_COMPLEXITY_LIMIT)
	}

	// 4. 64-variant discriminated union across switch + exhaustiveness.
	{
		sb: strings.Builder
		strings.builder_init(&sb)
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "type BigUnion =\n")
		for i in 0 ..< 64 {
			fmt.sbprintf(&sb, "  | {{ kind: \"k%d\"; payload: number; tag%d: string }}\n", i, i)
		}
		strings.write_string(&sb, ";\nfunction handle(u: BigUnion): number {\n  switch (u.kind) {\n")
		for i in 0 ..< 64 {
			fmt.sbprintf(&sb, "    case \"k%d\": return u.payload + u.tag%d.length;\n", i, i)
		}
		strings.write_string(&sb, "    default: { const _ex: never = u; return _ex; }\n  }\n}\n")

		res := _fuzz_check_single(t, strings.to_string(sb))
		defer check_memory_result_destroy(&res)
		_fuzz_expect_no_errors(t, &res)
	}

	// 5. 60-level diamond if/else CFA chain + nested loops & closures (2^60 paths -> O(N) via memo!).
	{
		sb: strings.Builder
		strings.builder_init(&sb)
		defer strings.builder_destroy(&sb)
		strings.write_string(&sb, "function diamond(cond: boolean, init: string | number | null): number {\n  let x: string | number | null = init;\n")
		for i in 0 ..< 60 {
			fmt.sbprintf(&sb, "  if (cond) {{ x = %d; }} else {{ x = \"s%d\"; }}\n", i, i)
		}
		strings.write_string(&sb, "  while (cond) { if (typeof x === \"string\") { const s = x; const fn = () => s.length; fn(); } }\n")
		strings.write_string(&sb, "  if (typeof x === \"string\") return x.length;\n  return x;\n}\n")

		res := _fuzz_check_single(t, strings.to_string(sb))
		defer check_memory_result_destroy(&res)
		_fuzz_expect_no_errors(t, &res)
	}

	// 6. Circular interfaces, classes, type aliases, and circular `export *`.
	{
		files := [2]program.Memory_File{
			{
				path = "/a.ts",
				content = `export * from "./b";
export interface IA extends IB { a: number; }
export interface IB extends IA { b: string; }
export class CA extends CB { x = 1; }
export class CB extends CA { y = 2; }
export type TX = TY;
export type TY = TX;
export const v: IA = { a: 1, b: "s" };
`,
			},
			{
				path = "/b.ts",
				content = `export * from "./a";
export const fromB = 42;
`,
			},
		}
		roots := [2]string{"/a.ts", "/b.ts"}
		res := check_memory_files(files[:], roots[:])
		defer check_memory_result_destroy(&res)
		testing.expect(t, res.prog != nil && res.checker != nil, "circular declarations + export* must not hang or crash")
	}

	// 7. 20-overload generic function with unannotated callbacks.
	{
		sb: strings.Builder
		strings.builder_init(&sb)
		defer strings.builder_destroy(&sb)
		for i in 0 ..< 20 {
			fmt.sbprintf(&sb, "declare function dispatch<T>(ev: \"e%d\", cb: (x: T) => number, seed: T): number;\n", i)
		}
		strings.write_string(&sb, "const r1: number = dispatch(\"e19\", x => x + 1, 42);\n")
		strings.write_string(&sb, "const r2: number = dispatch(\"e0\", x => x.length, \"hello\");\n")
		res := _fuzz_check_single(t, strings.to_string(sb))
		defer check_memory_result_destroy(&res)
		_fuzz_expect_no_errors(t, &res)
	}

	elapsed := time.since(t0)
	testing.expectf(t, elapsed < 5 * time.Second, "type-bomb suite must finish fast, took %v", elapsed)
}

@(test)
test_fuzz_malformed_ts_error_recovery :: proc(t: ^testing.T) {
	snippets := [?]string{
		``,
		`;;;`,
		`const`,
		`const x:`,
		`const x: = 1;`,
		`const x: number = ;`,
		`let a: Array< = [];`,
		`type T< = number;`,
		`type T<A extends> = A;`,
		`type T = { [K in ]: number };`,
		`type T = A extends B ? : C;`,
		`type T = infer U;`,
		`type T = keyof;`,
		`type T = string[;`,
		`type T = ` + "`${}`" + `;`,
		`type T = [string, ...];`,
		`interface {}`,
		`interface A extends {}`,
		`interface A extends B, { x: ; }`,
		`class {}`,
		`class C extends { constructor(public ) {} }`,
		`class C implements { get x() {} set x() {} }`,
		`enum {}`,
		`enum E { A = , B = 1 + }`,
		`namespace { export }`,
		`declare module {}`,
		`declare module "" { export const x: ; }`,
		`function f(a:, b?:): { return; }`,
		`function f<T extends T>(x: T): x is { return true; }`,
		`function f(x: unknown): asserts { }`,
		`const fn = <T,>(x: T) => ;`,
		`const o = { a:, ... , [ ]: 1 };`,
		`const a = [1, ... , ];`,
		`a?.b?.()?.[];`,
		`x as ;`,
		`x satisfies ;`,
		`x!;`,
		`await;`,
		`new ();`,
		`if () {} else if () {}`,
		`switch () { case : break; default }`,
		`for (const of ) {}`,
		`for (const in ) {}`,
		`try {} catch () {} finally`,
		`import { from "./missing";`,
		`export { a as } from "./missing";`,
		`export * from ;`,
		`export default ;`,
		`export = ;`,
		`import x = require();`,
		`const { a: { b = } } = ;`,
		`const [ , , ... ] = 123;`,
		`)))((({{{}}}[[[]]]`,
		`class A extends A { override m() { super.m(); this.missing(); } }`,
		`type Rec<T> = Rec<Rec<T>>; const z: Rec<number> = 1;`,
	}

	for src in snippets {
		res := _fuzz_check_single(t, src)
		check_memory_result_destroy(&res)
	}
}

@(private = "file")
_Rng :: struct {
	state: u64,
}

@(private = "file", require_results)
_rng_next :: proc "contextless" (r: ^_Rng) -> u64 {
	x := r.state
	x ~= x << 13
	x ~= x >> 7
	x ~= x << 17
	r.state = x
	return x
}

@(private = "file", require_results)
_rng_int :: proc "contextless" (r: ^_Rng, n: int) -> int {
	if n <= 1 {
		return 0
	}
	return int(_rng_next(r) % u64(n))
}

@(test)
test_fuzz_seeded_programs :: proc(t: ^testing.T) {
	rng := _Rng{state = 0x9E37_79B9_7F4A_7C15}
	prim_types := [?]string{"string", "number", "boolean", "null", "undefined", "unknown", "never", "\"a\"", "\"b\"", "1", "true"}
	bin_ops := [?]string{"+", "-", "*", "===", "!==", "&&", "||", "??"}

	sb: strings.Builder
	strings.builder_init(&sb)
	defer strings.builder_destroy(&sb)

	for iter in 0 ..< 150 {
		strings.builder_reset(&sb)

		// Emit random interfaces, type aliases, mapped/conditional/template types.
		fmt.sbprintf(&sb, "interface I%d<T = %s> {{\n", iter, prim_types[_rng_int(&rng, len(prim_types))])
		prop_count := 1 + _rng_int(&rng, 4)
		for p in 0 ..< prop_count {
			opt := "?" if _rng_int(&rng, 3) == 0 else ""
			ro := "readonly " if _rng_int(&rng, 3) == 0 else ""
			pt := "T" if _rng_int(&rng, 3) == 0 else prim_types[_rng_int(&rng, len(prim_types))]
			fmt.sbprintf(&sb, "  %sp%d%s: %s;\n", ro, p, opt, pt)
		}
		strings.write_string(&sb, "}\n")

		t1 := prim_types[_rng_int(&rng, len(prim_types))]
		t2 := prim_types[_rng_int(&rng, len(prim_types))]
		switch _rng_int(&rng, 5) {
		case 0:
			fmt.sbprintf(&sb, "type U%d = %s | %s;\n", iter, t1, t2)
		case 1:
			fmt.sbprintf(&sb, "type U%d = Partial<I%d<%s>>;\n", iter, iter, t1)
		case 2:
			fmt.sbprintf(&sb, "type U%d<X> = X extends %s ? %s : %s;\n", iter, t1, t2, t1)
		case 3:
			fmt.sbprintf(&sb, "type U%d = {{ [K in keyof I%d<%s>]: I%d<%s>[K] }};\n", iter, iter, t1, iter, t1)
		case 4:
			fmt.sbprintf(&sb, "type U%d = `pre_${{%s | %s}}`;\n", iter, t1, t2)
		}

		// Emit random function with CFA branches, loops, closures, and calls.
		fmt.sbprintf(&sb, "function f%d<A>(x: %s | %s, y: A) {{\n", iter, t1, t2)
		strings.write_string(&sb, "  let acc: string | number = 0;\n")
		switch _rng_int(&rng, 4) {
		case 0:
			strings.write_string(&sb, "  if (typeof x === \"string\") { acc = x.length; } else if (x != null) { acc = \"ok\"; }\n")
		case 1:
			strings.write_string(&sb, "  switch (x) { case \"a\": acc = 1; break; case \"b\": acc = \"b\"; break; default: acc = 2; }\n")
		case 2:
			strings.write_string(&sb, "  const arr = []; arr.push(acc); arr.push(y); const cb = () => acc;\n")
		case 3:
			op := bin_ops[_rng_int(&rng, len(bin_ops))]
			fmt.sbprintf(&sb, "  const r = (x %s acc); if (r) {{ acc = 42; }}\n", op)
		}
		strings.write_string(&sb, "  return { acc, y };\n}\n")

		// Emit call site.
		fmt.sbprintf(&sb, "const res%d = f%d(\"a\", {{ p0: 1 }});\n", iter, iter)

		res := _fuzz_check_single(t, strings.to_string(sb))
		check_memory_result_destroy(&res)
	}
}
