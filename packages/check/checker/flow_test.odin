package checker

import "core:fmt"
import "core:log"
import "core:strings"
import "core:testing"
import "mimir:diag"
import program "mimir_check:program"

// =============================================================================
// Local Test Helpers
// =============================================================================

@(private = "file")
_flow_check :: proc(
	src: string,
	cfg: program.Load_Config = program.DEFAULT_LOAD_CONFIG,
) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/flow.ts", content = src}}
	roots := [1]string{"/app/flow.ts"}
	return check_memory_files(files[:], roots[:], cfg)
}

@(private = "file")
_flow_has_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> bool {
	for d in res.diags.items {
		if d.code == code {
			return true
		}
	}
	return false
}

@(private = "file")
_flow_count_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> int {
	n := 0
	for d in res.diags.items {
		if d.code == code {
			n += 1
		}
	}
	return n
}

@(private = "file")
_flow_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result) {
	if res.has_errors {
		for d in res.diags.items {
			log.errorf("unexpected diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, res.ok, "expected 0 typechecker errors")
}

@(private = "file")
_flow_expect_code :: proc(t: ^testing.T, res: ^Check_Memory_Result, code: diag.Diag_Code) {
	if !_flow_has_code(res, code) {
		log.errorf("expected diag code %v, got %d diagnostics:", code, len(res.diags.items))
		for d in res.diags.items {
			log.errorf("  diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, _flow_has_code(res, code), "expected specific diagnostic code")
}

// =============================================================================
// 1. `typeof` Guards (All 8 JS typeof Strings + `typeof null === "object"`)
// =============================================================================

@(test)
test_flow_typeof_guards :: proc(t: ^testing.T) {
	// Valid narrowing across all 8 typeof strings, reversed operand order, and `!==`.
	{
		res := _flow_check(`
			type All = string | number | boolean | bigint | symbol | undefined | null | { a: number } | ((n: number) => number);

			function checkAll(x: All): void {
				if (typeof x === "string") {
					const s: string = x.toUpperCase();
				} else if ("number" === typeof x) {
					const n: string = x.toFixed(2);
				} else if (typeof x === "boolean") {
					const b: boolean = x;
				} else if (typeof x === "bigint") {
					const bi: bigint = x + 1n;
				} else if (typeof x === "symbol") {
					const sy: symbol = x;
				} else if (typeof x === "undefined") {
					const u: undefined = x;
				} else if (typeof x === "function") {
					const res: number = x(10);
				} else if (typeof x === "object") {
					if (x !== null) {
						const a: number = x.a;
					} else {
						const nl: null = x;
					}
				}
			}

			// typeof x !== "object" strips BOTH objects AND null!
			function stripObjAndNull(x: string | null | { a: number }): string {
				if (typeof x !== "object") {
					return x.toUpperCase();
				}
				return "fallback";
			}

			// Narrowing from unknown.
			function fromUnknown(u: unknown): number {
				if (typeof u === "string") {
					return u.length;
				}
				if (typeof u === "number") {
					return u + 1;
				}
				return 0;
			}
		`)
		defer check_memory_result_destroy(&res)
		_flow_expect_ok(t, &res)
	}

	// `typeof x === "object"` keeps `null` -> accessing property without null check MUST fail!
	{
		res := _flow_check(`
			function badNullObj(x: string | null | { a: number }): number {
				if (typeof x === "object") {
					return x.a;
				}
				return 0;
			}
		`)
		defer check_memory_result_destroy(&res)
		_flow_expect_code(t, &res, diag.DIAG_T_POSSIBLY_NULLISH)
	}

	// Wrong-branch usage after typeof narrowing MUST fail.
	{
		res := _flow_check(`
			function wrongBranch(x: string | number): void {
				if (typeof x === "string") {
					const bad: number = x;
				} else {
					const bad2: string = x;
				}
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _flow_count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 2)
	}
}

// =============================================================================
// 2. Null / Undefined / Loose `== null` / Literal / Enum Equality
// =============================================================================

@(test)
test_flow_null_undefined_and_literal_equality :: proc(t: ^testing.T) {
	{
		res := _flow_check(`
			enum Kind { A = "A", B = "B", C = "C" }

			function checkNulls(x: string | null | undefined): number {
				if (x != null) {
					return x.length;
				}
				const nl: null | undefined = x;
				if (x === null) {
					const onlyNull: null = x;
				} else {
					const onlyUndef: undefined = x;
				}
				return 0;
			}

			function checkLooseEqNull(x: string | null | undefined): string {
				if (x == undefined) {
					const nu: null | undefined = x;
					return "empty";
				}
				return x.toUpperCase();
			}

			function checkLiterals(status: "ok" | "err" | "pending", k: Kind, n: number): void {
				if (status === "ok") {
					const s: "ok" = status;
				} else if (status !== "err") {
					const p: "pending" = status;
				}
				if (k === Kind.A) {
					const ka: Kind.A = k;
				} else if (k !== Kind.B) {
					const kc: Kind.C = k;
				}
				if (n === 0) {
					const z: 0 = n;
				}
			}
		`)
		defer check_memory_result_destroy(&res)
		_flow_expect_ok(t, &res)
	}

	// Strict `!== null` leaves `undefined` -> accessing `.length` MUST fail!
	{
		res := _flow_check(`
			function stillUndefined(x: string | null | undefined): number {
				if (x !== null) {
					return x.length;
				}
				return 0;
			}
		`)
		defer check_memory_result_destroy(&res)
		_flow_expect_code(t, &res, diag.DIAG_T_POSSIBLY_NULLISH)
	}
}

// =============================================================================
// 3. Truthiness Narrowing (`if (x)` / `if (!x)`)
// =============================================================================

@(test)
test_flow_truthiness :: proc(t: ^testing.T) {
	{
		res := _flow_check(`
			function checkTruthiness(
				s: string | null | undefined,
				obj: { name: string } | null,
				flag: boolean,
				litStr: "" | "a" | "b",
				litNum: 0 | 1 | 2,
			): void {
				if (s) {
					const len: number = s.length;
				}
				if (obj) {
					const n: string = obj.name;
				} else {
					const nl: null = obj;
				}
				if (flag) {
					const tr: true = flag;
				} else {
					const fl: false = flag;
				}
				if (litStr) {
					const nonEmpty: "a" | "b" = litStr;
				} else {
					const empty: "" = litStr;
				}
				if (litNum) {
					const nonZero: 1 | 2 = litNum;
				} else {
					const zero: 0 = litNum;
				}
			}
		`)
		defer check_memory_result_destroy(&res)
		_flow_expect_ok(t, &res)
	}

	// Inside `if (!obj)`, `obj` is `null` -> accessing `.name` MUST fail!
	{
		res := _flow_check(`
			function falsyAccess(obj: { name: string } | null): string {
				if (!obj) {
					return obj.name;
				}
				return obj.name;
			}
		`)
		defer check_memory_result_destroy(&res)
		_flow_expect_code(t, &res, diag.DIAG_T_POSSIBLY_NULLISH)
		testing.expect_value(t, len(res.diags.items), 1)
	}
}

// =============================================================================
// 4. Discriminated Unions, Switch Exhaustiveness & Dotted Property Narrowing
// =============================================================================

@(test)
test_flow_discriminated_unions_and_member_narrowing :: proc(t: ^testing.T) {
	{
		res := _flow_check(`
			type Shape =
				| { kind: "circle"; radius: number }
				| { kind: "square"; side: number }
				| { kind: "rect"; w: number; h: number };

			function areaIf(s: Shape): number {
				if (s.kind === "circle") {
					return s.radius * s.radius;
				}
				if (s.kind === "square") {
					return s.side * s.side;
				}
				return s.w * s.h;
			}

			function areaSwitch(s: Shape): number {
				switch (s.kind) {
					case "circle":
						return s.radius * s.radius;
					case "square":
						return s.side * s.side;
					case "rect":
						return s.w * s.h;
					default: {
						const _exhaustive: never = s;
						return _exhaustive;
					}
				}
			}

			// Fallthrough switch cases.
			function hasDimension(s: Shape): number {
				switch (s.kind) {
					case "circle":
					case "square":
						return 1;
					case "rect":
						return s.w + s.h;
				}
			}

			// Boolean discriminant truthiness (if (r.ok)).
			type Result = { ok: true; value: string } | { ok: false; error: number };
			function unwrapResult(r: Result): string {
				if (r.ok) {
					return r.value.toUpperCase();
				}
				return r.error.toFixed(0);
			}

			// Dotted / bracket / this member narrowing.
			interface Box { val: string | null }
			function checkMember(box: Box): number {
				if (box.val !== null) {
					return box.val.length;
				}
				if (box["val"] !== null) {
					return box.val.length;
				}
				return 0;
			}

			class Holder {
				val: string | null = null;
				len(): number {
					if (this.val !== null) {
						return this.val.length;
					}
					return 0;
				}
			}
		`)
		defer check_memory_result_destroy(&res)
		_flow_expect_ok(t, &res)
	}

	// Missing case in `switch` makes `default: const _: never = s` FAIL!
	{
		res := _flow_check(`
			type Shape =
				| { kind: "circle"; radius: number }
				| { kind: "square"; side: number };

			function badExhaustive(s: Shape): number {
				switch (s.kind) {
					case "circle":
						return s.radius;
					default: {
						const _exhaustive: never = s;
						return _exhaustive;
					}
				}
			}
		`)
		defer check_memory_result_destroy(&res)
		_flow_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}

	// Reassigning parent object `box` resets narrowing of `box.val`!
	{
		res := _flow_check(`
			interface Box { val: string | null }
			function resetOnParentAssign(box: Box, other: Box): number {
				if (box.val !== null) {
					box = other;
					return box.val.length;
				}
				return 0;
			}
		`)
		defer check_memory_result_destroy(&res)
		_flow_expect_code(t, &res, diag.DIAG_T_POSSIBLY_NULLISH)
	}
}

// =============================================================================
// 5. `"prop" in x`, `x instanceof Foo`, and `Array.isArray(x)`
// =============================================================================

@(test)
test_flow_in_instanceof_and_array_is_array :: proc(t: ^testing.T) {
	{
		res := _flow_check(`
			interface Fish { swim(): number }
			interface Bird { fly(): string }

			function move(pet: Fish | Bird): number {
				if ("swim" in pet) {
					return pet.swim();
				}
				return pet.fly().length;
			}

			class Animal { name: string = "a"; }
			class Dog extends Animal { bark(): string { return "woof"; } }
			class Cat extends Animal { meow(): number { return 1; } }

			function speak(pet: Dog | Cat): string {
				if (pet instanceof Dog) {
					return pet.bark();
				}
				return pet.meow().toFixed(0);
			}

			function narrowSuper(a: Animal | string): string {
				if (a instanceof Dog) {
					return a.bark();
				}
				if (typeof a === "string") {
					return a;
				}
				return a.name;
			}

			function handleArr(
				x: string | number[],
				ro: string | readonly number[],
				tup: string | [number, string],
			): number {
				let total = 0;
				if (Array.isArray(x)) {
					total += x[0];
				} else {
					total += x.toUpperCase().length;
				}
				if (Array.isArray(ro)) {
					total += ro[0];
				} else {
					total += ro.toUpperCase().length;
				}
				if (Array.isArray(tup)) {
					total += tup[0];
				} else {
					total += tup.toUpperCase().length;
				}
				return total;
			}
		`)
		defer check_memory_result_destroy(&res)
		_flow_expect_ok(t, &res)
	}

	// Wrong-branch calls for `in`, `instanceof`, `Array.isArray` MUST fail!
	{
		res := _flow_check(`
			interface Fish { swim(): number }
			interface Bird { fly(): string }
			function badIn(pet: Fish | Bird): void {
				if ("swim" in pet) {
					pet.fly();
				}
			}

			class Dog { bark(): void {} }
			class Cat { meow(): void {} }
			function badInst(pet: Dog | Cat): void {
				if (pet instanceof Dog) {
					pet.meow();
				}
			}

			function badArr(x: string | number[]): void {
				if (Array.isArray(x)) {
					x.toUpperCase();
				}
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _flow_count_code(&res, diag.DIAG_T_PROPERTY_NOT_EXIST), 3)
	}
}

// =============================================================================
// 6. Logical `&&` / `||` / `??`, Ternary `?:`, and Compound Conditions
// =============================================================================

@(test)
test_flow_logical_ternary_and_compound_conditions :: proc(t: ^testing.T) {
	{
		res := _flow_check(`
			function checkOps(x: string | null, y: string | number | boolean): number {
				const okAnd = x && x.length;
				const okTernary: number = x !== null ? x.length : 0;
				const okCoal: string = x ?? "fallback";
				const okCompound: boolean = typeof x === "string" && x.length > 0;

				if (!(typeof y === "string" || typeof y === "number")) {
					const b: boolean = y;
				}
				if (typeof y === "string" || typeof y === "number") {
					const sn: string | number = y;
				} else {
					const b2: boolean = y;
				}
				return okTernary + okCoal.length + (okCompound ? 1 : 0);
			}

			// False branch of a && b preserves union of (!a) and (a && !b).
			function checkFalseOfAnd(x: string | number | null): void {
				if (x !== null && typeof x === "string") {
					const s: string = x;
				} else {
					const rest: number | null = x;
				}
			}
		`)
		defer check_memory_result_destroy(&res)
		_flow_expect_ok(t, &res)
	}

	// False branch of `x !== null && typeof x === "string"` still allows `null`, so `const n: number = x` MUST fail!
	{
		res := _flow_check(`
			function badFalseOfAnd(x: string | number | null): void {
				if (x !== null && typeof x === "string") {
					return;
				}
				const n: number = x;
			}
		`)
		defer check_memory_result_destroy(&res)
		_flow_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}

// =============================================================================
// 7. Sequential Assignments & Compound Logical Assignment (`??=`)
// =============================================================================

@(test)
test_flow_assignments_and_nullish_assign :: proc(t: ^testing.T) {
	{
		res := _flow_check(`
			declare function getStr(): string;

			function sequential(): void {
				let x: string | number;
				x = "hello";
				const up: string = x.toUpperCase();
				x = 42;
				const fix: string = x.toFixed(1);

				let tag: "a" | "b" | number;
				tag = "a";
				const exact: "a" = tag;

				let maybe: string | undefined;
				maybe = getStr();
				const sure: string = maybe;

				let opt: string | null | undefined = null;
				opt ??= "default";
				const filled: string = opt;
			}
		`)
		defer check_memory_result_destroy(&res)
		_flow_expect_ok(t, &res)
	}

	// Using number method when assigned string MUST fail!
	{
		res := _flow_check(`
			function badSeq(): void {
				let x: string | number;
				x = "hello";
				x.toFixed(2);
			}
		`)
		defer check_memory_result_destroy(&res)
		_flow_expect_code(t, &res, diag.DIAG_T_PROPERTY_NOT_EXIST)
	}
}

// =============================================================================
// 8. Definite Assignment (`let x: T`) & `strictPropertyInitialization`
// =============================================================================

@(test)
test_flow_definite_assignment_and_class_props :: proc(t: ^testing.T) {
	// Valid definite assignment patterns (both branches, `let x!: T`, nullable, `do..while`, class ctor).
	{
		res := _flow_check(`
			declare let ambient: number;

			function validDA(cond: boolean): number {
				let a: number;
				if (cond) {
					a = 1;
				} else {
					a = 2;
				}
				let b!: number;
				let c: number | undefined;
				let d: number;
				do {
					d = 3;
				} while (cond);
				return a + b + (c ?? 0) + d + ambient;
			}

			class GoodClass {
				initField: number = 1;
				ctorField: string;
				definiteField!: boolean;
				optField?: number;
				undefField: string | undefined;
				branchField: number;

				constructor(flag: boolean) {
					this.ctorField = "ok";
					if (flag) {
						this.branchField = 10;
					} else {
						this.branchField = 20;
					}
				}
			}
		`)
		defer check_memory_result_destroy(&res)
		_flow_expect_ok(t, &res)
	}

	// Uninitialized read before assignment, partial-branch assignment, while-loop-only assignment -> DIAG_T_DEFINITE_ASSIGNMENT!
	{
		res := _flow_check(`
			function badUninit(): number {
				let x: number;
				return x + 1;
			}

			function badPartialBranch(cond: boolean): number {
				let y: number;
				if (cond) {
					y = 10;
				}
				return y;
			}

			function badWhileOnly(cond: boolean): number {
				let z: number;
				while (cond) {
					z = 5;
				}
				return z;
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _flow_count_code(&res, diag.DIAG_T_DEFINITE_ASSIGNMENT), 3)
	}

	// Class `strictPropertyInitialization`: uninitialized field and partial-branch ctor -> DIAG_T_DEFINITE_ASSIGNMENT!
	{
		res := _flow_check(`
			class BadClass {
				missing: number;
				partial: string;

				constructor(flag: boolean) {
					if (flag) {
						this.partial = "only-true";
					}
				}
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _flow_count_code(&res, diag.DIAG_T_DEFINITE_ASSIGNMENT), 2)
	}
}

// =============================================================================
// 9. Type Predicates, Assertion Functions & `never`-Returning Calls
// =============================================================================

@(test)
test_flow_predicates_assertions_and_never :: proc(t: ^testing.T) {
	{
		res := _flow_check(`
			function isStr(x: unknown): x is string {
				return typeof x === "string";
			}

			const isNum = (x: unknown): x is number => typeof x === "number";

			function assertStr(x: unknown): asserts x is string {
				if (typeof x !== "string") {
					throw new Error("not string");
				}
			}

			function assertCond(cond: unknown): asserts cond {
				if (!cond) {
					throw new Error("assertion failed");
				}
			}

			function fail(msg: string): never {
				throw new Error(msg);
			}

			function usePredicates(v: string | number): number {
				if (isStr(v)) {
					return v.length;
				}
				return v + 1;
			}

			function useArrowPred(v: string | number): string {
				if (isNum(v)) {
					return v.toFixed(0);
				}
				return v.toUpperCase();
			}

			function useAssert(v: string | number): number {
				assertStr(v);
				return v.length;
			}

			function useAssertCond(v: string | null): number {
				assertCond(v !== null);
				return v.length;
			}

			function useNever(v: string | null): string {
				if (v === null) {
					fail("was null");
				}
				return v.toUpperCase();
			}
		`)
		defer check_memory_result_destroy(&res)
		_flow_expect_ok(t, &res)
	}

	// Using wrong type after `assertStr` or inside `isStr` MUST fail!
	{
		res := _flow_check(`
			function assertStr(x: unknown): asserts x is string {
				if (typeof x !== "string") {
					throw new Error("not string");
				}
			}
			function badAfterAssert(v: string | number): number {
				assertStr(v);
				return v * 2;
			}
		`)
		defer check_memory_result_destroy(&res)
		_flow_expect_code(t, &res, diag.DIAG_T_INVALID_OPERATOR)
	}
}

// =============================================================================
// 10. Flow-Aware Missing Return (`if/else`, Exhaustive `switch`, `never` Call)
// =============================================================================

@(test)
test_flow_missing_return_and_exhaustiveness :: proc(t: ^testing.T) {
	{
		res := _flow_check(`
			type Mode = "a" | "b";
			function fail(): never { throw new Error("boom"); }

			function okIfElse(cond: boolean): number {
				if (cond) {
					return 1;
				} else {
					return 2;
				}
			}

			function okExhaustiveSwitch(m: Mode): number {
				switch (m) {
					case "a":
						return 1;
					case "b":
						return 2;
				}
			}

			function okEndsWithNever(cond: boolean): number {
				if (cond) {
					return 1;
				}
				fail();
			}
		`)
		defer check_memory_result_destroy(&res)
		_flow_expect_ok(t, &res)
	}

	// Non-exhaustive switch and missing branch return MUST emit DIAG_T_RETURN_MISSING!
	{
		res := _flow_check(`
			type Mode = "a" | "b" | "c";

			function badIf(cond: boolean): number {
				if (cond) {
					return 1;
				}
			}

			function badNonExhaustiveSwitch(m: Mode): number {
				switch (m) {
					case "a":
						return 1;
					case "b":
						return 2;
				}
			}

			function badSwitchWithBreak(m: "a" | "b"): number {
				switch (m) {
					case "a":
						return 1;
					case "b":
						break;
				}
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _flow_count_code(&res, diag.DIAG_T_RETURN_MISSING), 3)
	}
}

// =============================================================================
// 11. Deep Diamond Memoization (30 Sequential `if/else` -> O(N)) & Loop Safety
// =============================================================================

@(test)
test_flow_diamond_memoization_and_loop_safety :: proc(t: ^testing.T) {
	// 30 sequential `if (c) x = "a"; else x = "b";` diamonds AND 30 full-traversal diamonds
	// touching another variable `y` (2^30 = 1B paths without shared_flows / bool_memo memoization!).
	{
		b: strings.Builder
		strings.builder_init(&b)
		defer strings.builder_destroy(&b)

		strings.write_string(&b, "function diamondAssign(c: boolean): number {\n")
		strings.write_string(&b, "  let x: string | number = 0;\n")
		for _ in 0 ..< 30 {
			strings.write_string(&b, "  if (c) { x = \"a\"; } else { x = \"b\"; }\n")
		}
		strings.write_string(&b, "  return x.length;\n")
		strings.write_string(&b, "}\n")

		strings.write_string(&b, "function diamondFullWalk(x: string | number, c: boolean): number {\n")
		strings.write_string(&b, "  let da: number;\n")
		strings.write_string(&b, "  da = 1;\n")
		strings.write_string(&b, "  if (typeof x !== \"string\") { return 0; }\n")
		strings.write_string(&b, "  let y = 0;\n")
		for _ in 0 ..< 30 {
			strings.write_string(&b, "  if (c) { y = 1; } else { y = 2; }\n")
		}
		strings.write_string(&b, "  return x.length + y + da;\n")
		strings.write_string(&b, "}\n")

		res := _flow_check(strings.to_string(b))
		defer check_memory_result_destroy(&res)
		_flow_expect_ok(t, &res)
	}

	// Loops: cycle-safe when unmodified (stays narrowed) AND when reassigned on backedge (widens to union)!
	{
		res := _flow_check(`
			function loopPreserved(cond: boolean): number {
				let x: string | number = "hello";
				while (cond) {
					while (cond) {
						const len: number = x.length;
					}
				}
				return x.length;
			}

			function loopReassigned(cond: boolean): void {
				let x: string | number = "hello";
				while (cond) {
					if (typeof x === "string") {
						const s: string = x;
					} else {
						const n: number = x;
					}
					x = 42;
				}
			}
		`)
		defer check_memory_result_destroy(&res)
		_flow_expect_ok(t, &res)
	}

	// Reassigning `x = 42` inside loop widens `x` inside loop body -> `x.length` MUST fail!
	{
		res := _flow_check(`
			function loopWidensBad(cond: boolean): void {
				let x: string | number = "hello";
				while (cond) {
					const bad = x.length;
					x = 42;
				}
			}
		`)
		defer check_memory_result_destroy(&res)
		_flow_expect_code(t, &res, diag.DIAG_T_PROPERTY_NOT_EXIST)
	}
}

// =============================================================================
// 12. Advanced Guards: `switch (typeof x)`, `switch (true)`, `try/finally`,
//     Optional Chain, `this is Sub`, Unknown `"prop" in obj`, Compound Assign
// =============================================================================

@(test)
test_flow_advanced_edge_cases :: proc(t: ^testing.T) {
	{
		res := _flow_check(`
			function switchTypeof(x: string | number | boolean): number {
				switch (typeof x) {
					case "string":
						return x.length;
					case "number":
						return x + 1;
					case "boolean":
						return x ? 1 : 0;
				}
			}

			function switchTrue(x: string | number): number {
				switch (true) {
					case typeof x === "string":
						return x.length;
					default:
						return x + 1;
				}
			}

			function tryFinallyNarrow(cond: boolean): number {
				let x: string | number = 0;
				try {
					x = "hello";
				} finally {
					const noop = 1;
				}
				const len: number = x.length;

				let y: number;
				try {
					y = 1;
				} catch (e) {
					y = 2;
				} finally {
					const done = true;
				}
				return len + y;
			}

			function optionalChainAndAlias(obj: { name: string } | null, v: string | number): number {
				let n = 0;
				if (obj?.name) {
					n += obj.name.length;
				}
				const isStr = typeof v === "string";
				if (isStr) {
					n += v.length;
				}
				return n;
			}

			function unknownPropInAndArray(o: object, u: unknown): number {
				let n = 0;
				if ("tag" in o) {
					const tv: unknown = o.tag;
				}
				if (Array.isArray(u)) {
					n += u.length;
				}
				return n;
			}

			class Base {
				isSub(): this is Sub { return false; }
			}
			class Sub extends Base {
				extra: number = 42;
			}
			function checkThisPred(b: Base): number {
				if (b.isSub()) {
					return b.extra;
				}
				return 0;
			}

			function compoundNarrow(): number {
				let x: string | number;
				x = 10;
				x += 5;
				return x;
			}
		`)
		defer check_memory_result_destroy(&res)
		_flow_expect_ok(t, &res)
	}

	// Compound assignment `x += 1` before initialization MUST emit DIAG_T_DEFINITE_ASSIGNMENT!
	{
		res := _flow_check(`
			function badCompoundUninit(): number {
				let x: number;
				x += 1;
				return x;
			}
		`)
		defer check_memory_result_destroy(&res)
		_flow_expect_code(t, &res, diag.DIAG_T_DEFINITE_ASSIGNMENT)
	}
}

@(test)
test_flow_mutated_symbols_heap_spill_sort_dedup :: proc(t: ^testing.T) {
	// Generate > 32 mutated symbols (64 distinct symbols, each mutated twice in non-monotonic order)
	// to exercise `_Mutated_Sym_Collector` heap spill, O(m log m) sort+dedup, and binary search lookup.
	build_many_mutated :: proc(capture_check: string, allocator := context.allocator) -> string {
		b: strings.Builder
		strings.builder_init(&b, allocator)
		strings.write_string(&b, "function manyMutated(cond: boolean, unmut: string | number): () => number {\n")
		for i in 0 ..< 64 {
			fmt.sbprintf(&b, "\tlet m%d: string | number = \"init\";\n", i)
		}
		// Mutate in reverse order and twice each to stress unsorted + duplicate heap collection.
		for i := 63; i >= 0; i -= 1 {
			fmt.sbprintf(&b, "\tif (cond) {{ m%d = %d; m%d = \"again\"; }}\n", i, i, i)
		}
		strings.write_string(&b, capture_check)
		strings.write_string(&b, "}\n")
		return strings.to_string(b)
	}

	// 1. Unmutated parameter `unmut` stays narrowed inside closure even when 64 other symbols are mutated.
	{
		src := build_many_mutated(`
	if (typeof unmut === "string") {
		return () => unmut.length;
	}
	return () => 0;
`)
		defer delete(src, context.allocator)
		res := _flow_check(src)
		defer check_memory_result_destroy(&res)
		_flow_expect_ok(t, &res)
	}

	// 2. First mutated symbol `m0` must NOT retain narrowing across closure boundary.
	{
		src := build_many_mutated(`
	if (typeof m0 === "string") {
		return () => m0.length;
	}
	return () => 0;
`)
		defer delete(src, context.allocator)
		res := _flow_check(src)
		defer check_memory_result_destroy(&res)
		_flow_expect_code(t, &res, diag.DIAG_T_PROPERTY_NOT_EXIST)
	}

	// 3. Last mutated symbol `m63` (well past inline 32 spill) must NOT retain narrowing across closure boundary.
	{
		src := build_many_mutated(`
	if (typeof m63 === "string") {
		return () => m63.length;
	}
	return () => 0;
`)
		defer delete(src, context.allocator)
		res := _flow_check(src)
		defer check_memory_result_destroy(&res)
		_flow_expect_code(t, &res, diag.DIAG_T_PROPERTY_NOT_EXIST)
	}
}

@(test)
test_flow_var_indexed_access_and_private_in_brand_and_predicates :: proc(t: ^testing.T) {
	// 1. TS 5.5 variable-indexed access `obj[k]` narrowing with unmutated param or const key.
	{
		res := _flow_check(`
			export function upperParam(obj: Record<string, unknown>, key: string): string {
				if (typeof obj[key] === "string") {
					return obj[key].toUpperCase();
				}
				return "";
			}
			export function upperConst(obj: Record<string, unknown>, raw: string): string {
				const k = raw;
				if (typeof obj[k] === "string") {
					return obj[k].toUpperCase();
				}
				return "";
			}
		`)
		defer check_memory_result_destroy(&res)
		_flow_expect_ok(t, &res)
	}

	// 2. Mutable `let` key must NOT narrow `obj[key]`.
	{
		res := _flow_check(`
			export function badLet(obj: Record<string, unknown>, k: string): string {
				let key = k;
				if (typeof obj[key] === "string") {
					key = "other";
					return obj[key].toUpperCase();
				}
				return "";
			}
		`)
		defer check_memory_result_destroy(&res)
		_flow_expect_code(t, &res, diag.DIAG_T_POSSIBLY_NULLISH)
	}

	// 3. Ergonomic `#private in x` class-brand narrowing narrows `unknown` to declaring class.
	{
		res := _flow_check(`
			export class Secret {
				#token: string;
				constructor(t: string) { this.#token = t; }
				static read(x: unknown): string | null {
					if (typeof x === "object" && x !== null && #token in x) {
						return x.#token;
					}
					return null;
				}
			}
		`)
		defer check_memory_result_destroy(&res)
		_flow_expect_ok(t, &res)
	}

	// 4. TS2677: type predicate target must be assignable to parameter type.
	{
		res := _flow_check(`
			export function isNum(x: string): x is number {
				return typeof x === "number";
			}
		`)
		defer check_memory_result_destroy(&res)
		_flow_expect_code(t, &res, diag.DIAG_T_TYPE_PREDICATE_ASSIGN)
	}

	// 5. TS2775: unannotated arrow assertion function variable must NOT narrow CFA; explicitly annotated DOES narrow.
	{
		res := _flow_check(`
			const assertStr = (x: unknown): asserts x is string => {
				if (typeof x !== "string") throw new Error("no");
			};
			export function badLen(v: unknown): number {
				assertStr(v);
				return v.length;
			}
		`)
		defer check_memory_result_destroy(&res)
		_flow_expect_code(t, &res, diag.DIAG_T_POSSIBLY_NULLISH)
	}
	{
		res := _flow_check(`
			const assertStr: (x: unknown) => asserts x is string = (x: unknown): asserts x is string => {
				if (typeof x !== "string") throw new Error("no");
			};
			export function goodLen(v: unknown): number {
				assertStr(v);
				return v.length;
			}
		`)
		defer check_memory_result_destroy(&res)
		_flow_expect_ok(t, &res)
	}
}

@(test)
test_flow_unique_symbol_in_this_pred_let_alias_and_nested_discrim :: proc(t: ^testing.T) {
	// 1. Unique symbol `TAG_A in c` narrows discriminated union cleanly.
	{
		res := _flow_check(`
			const TAG_A = Symbol('a');
			const TAG_B = Symbol('b');
			type SymDU = { [TAG_A]: true; v: number } | { [TAG_B]: true; s: string };
			export function use(c: SymDU): number {
				return TAG_A in c ? c.v : c.s.length;
			}
		`)
		defer check_memory_result_destroy(&res)
		_flow_expect_ok(t, &res)
	}

	// 2. `this is { value: T }` on generic class narrows receiver without false TS2677.
	{
		res := _flow_check(`
			class Box<T> {
				value?: T;
				hasValue(): this is { value: T } {
					return this.value !== undefined;
				}
			}
			export function read(b: Box<string>): string {
				return b.hasValue() ? b.value.toUpperCase() : '';
			}
		`)
		defer check_memory_result_destroy(&res)
		_flow_expect_ok(t, &res)
	}

	// 3. Mutable `let` alias must NOT narrow discriminated union; `const` alias DOES narrow.
	{
		res := _flow_check(`
			type Res = { ok: true; value: string } | { ok: false; code: number };
			export function bad(r: Res): string {
				let isOk = r.ok;
				if (isOk) {
					return r.value;
				}
				return '';
			}
		`)
		defer check_memory_result_destroy(&res)
		_flow_expect_code(t, &res, diag.DIAG_T_PROPERTY_NOT_EXIST)
	}
	{
		res := _flow_check(`
			type Res = { ok: true; value: string } | { ok: false; code: number };
			export function good(r: Res): string {
				const isOk = r.ok;
				if (isOk) {
					return r.value;
				}
				return '';
			}
		`)
		defer check_memory_result_destroy(&res)
		_flow_expect_ok(t, &res)
	}

	// 4. Deeply nested discriminant `w.meta.type === 'a'` must NOT narrow outer union `w`.
	{
		res := _flow_check(`
			type Wrapper =
				| { meta: { type: 'a' }; aVal: number }
				| { meta: { type: 'b' }; bVal: string };
			export function read(w: Wrapper): number {
				if (w.meta.type === 'a') {
					return w.aVal + 1;
				}
				return 0;
			}
		`)
		defer check_memory_result_destroy(&res)
		_flow_expect_code(t, &res, diag.DIAG_T_PROPERTY_NOT_EXIST)
	}
}

@(test)
test_flow_deep_elseif_discriminated_union_and_generic_narrowing :: proc(t: ^testing.T) {
	// 1. 40-branch `if / else if / ... / else { assertNever(check); }` chain (Zod v3/types.ts pattern).
	{
		b := strings.builder_make(context.allocator)
		defer strings.builder_destroy(&b)
		strings.write_string(&b, "function assertNever(x: never): never { throw new Error(String(x)); }\n")
		strings.write_string(&b, "type Check =\n")
		for i in 0 ..< 40 {
			fmt.sbprintf(&b, "\t| {{ kind: 'k%d'; payload%d: number }}\n", i, i)
		}
		strings.write_string(&b, ";\nexport function exhaust(check: Check): number {\n")
		for i in 0 ..< 40 {
			kw := "if" if i == 0 else "} else if"
			fmt.sbprintf(&b, "\t%s (check.kind === 'k%d') {{\n\t\treturn check.payload%d;\n", kw, i, i)
		}
		strings.write_string(&b, "\t} else {\n\t\treturn assertNever(check);\n\t}\n}\n")

		res := _flow_check(strings.to_string(b))
		defer check_memory_result_destroy(&res)
		_flow_expect_ok(t, &res)
	}

	// 2. Negative 40-branch check: omitting the final branch leaves 1 constituent -> `assertNever` must fail!
	{
		b := strings.builder_make(context.allocator)
		defer strings.builder_destroy(&b)
		strings.write_string(&b, "function assertNever(x: never): never { throw new Error(String(x)); }\n")
		strings.write_string(&b, "type Check =\n")
		for i in 0 ..< 40 {
			fmt.sbprintf(&b, "\t| {{ kind: 'k%d'; payload%d: number }}\n", i, i)
		}
		strings.write_string(&b, ";\nexport function missingLast(check: Check): number {\n")
		for i in 0 ..< 39 {
			kw := "if" if i == 0 else "} else if"
			fmt.sbprintf(&b, "\t%s (check.kind === 'k%d') {{\n\t\treturn check.payload%d;\n", kw, i, i)
		}
		strings.write_string(&b, "\t} else {\n\t\treturn assertNever(check);\n\t}\n}\n")

		res := _flow_check(strings.to_string(b))
		defer check_memory_result_destroy(&res)
		_flow_expect_code(t, &res, diag.DIAG_T_ARG_NOT_ASSIGNABLE)
	}

	// 3. Single-constituent discriminant truthiness & `typeof` exhaustion to `never`.
	{
		res := _flow_check(`
			function assertNever(x: never): never { throw new Error(String(x)); }
			type Flag = { ok: true; a: number } | { ok: false; b: string };
			export function byBool(f: Flag): number {
				if (f.ok) {
					return f.a;
				} else if (!f.ok) {
					return f.b.length;
				} else {
					return assertNever(f);
				}
			}
			type Val = { v: string } | { v: number };
			export function byTypeof(x: Val): number {
				if (typeof x.v === 'string') {
					return x.v.length;
				} else if (typeof x.v === 'number') {
					return x.v;
				} else {
					return assertNever(x);
				}
			}
		`)
		defer check_memory_result_destroy(&res)
		_flow_expect_ok(t, &res)
	}

	// 4. Generic type-parameter truthiness narrowing (`T extends ReadonlyArray<Op> | undefined`, Kysely pattern).
	{
		res := _flow_check(`
			interface Op { kind: string; }
			export function transformList<T extends ReadonlyArray<Op> | undefined>(list: T): T {
				if (!list) {
					return list;
				}
				return list.map((node) => ({ kind: node.kind.toUpperCase() })) as unknown as T;
			}
		`)
		defer check_memory_result_destroy(&res)
		_flow_expect_ok(t, &res)
	}
	{
		res := _flow_check(`
			interface Op { kind: string; }
			export function unguarded<T extends ReadonlyArray<Op> | undefined>(list: T) {
				return list.map((node) => node);
			}
		`)
		defer check_memory_result_destroy(&res)
		_flow_expect_code(t, &res, diag.DIAG_T_PROPERTY_NOT_EXIST)
	}

	// 5. `isFunction(x): x is Function` + `isReadonlyArray(x)` narrowing on union (Kysely set-operation-parser pattern).
	{
		res := _flow_check(`
			interface Expr { tag: string; }
			function isFunction(obj: unknown): obj is Function {
				return typeof obj === 'function';
			}
			function isReadonlyArray(arg: unknown): arg is ReadonlyArray<unknown> {
				return Array.isArray(arg);
			}
			type Operand = Expr | ReadonlyArray<Expr> | (() => Expr | ReadonlyArray<Expr>);
			export function normalize(expression: Operand): string[] {
				if (isFunction(expression)) {
					expression = expression();
				}
				if (!isReadonlyArray(expression)) {
					expression = [expression];
				}
				return expression.map((expr) => expr.tag);
			}
		`)
		defer check_memory_result_destroy(&res)
		_flow_expect_ok(t, &res)
	}
}

@(test)
test_flow_non_union_defensive_guards_do_not_narrow_to_never :: proc(t: ^testing.T) {
	// 1. Plain non-union object under equality guard (`== null`) MUST NOT narrow to `never`!
	{
		res := _flow_check(`
			function validateEq(user: { name: string; age: number }) {
				if (user.name == null) {
					const typo = user.doesNotExist;
					const bad: boolean = user;
					return [typo, bad];
				}
				return null;
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _flow_count_code(&res, diag.DIAG_T_PROPERTY_NOT_EXIST), 1)
		testing.expect_value(t, _flow_count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 1)
	}

	// 2. Plain non-union object under `typeof` guard MUST NOT narrow to `never`!
	{
		res := _flow_check(`
			function validateTypeof(user: { name: string; age: number }) {
				if (typeof user.name !== "string") {
					const typo = user.doesNotExist;
					const bad: boolean = user;
					return [typo, bad];
				}
				return null;
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _flow_count_code(&res, diag.DIAG_T_PROPERTY_NOT_EXIST), 1)
		testing.expect_value(t, _flow_count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 1)
	}

	// 3. Plain non-union object under truthiness guard (`!user.obj`) MUST NOT narrow to `never`!
	{
		res := _flow_check(`
			function validateTruthy(user: { obj: { x: number }; age: number }) {
				if (!user.obj) {
					const typo = user.doesNotExist;
					const bad: boolean = user;
					return [typo, bad];
				}
				return null;
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _flow_count_code(&res, diag.DIAG_T_PROPERTY_NOT_EXIST), 1)
		testing.expect_value(t, _flow_count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 1)
	}

	// 4. Plain non-union object under type-predicate guard (`!isStr(user.name)`) MUST NOT narrow to `never`!
	{
		res := _flow_check(`
			function isStr(v: unknown): v is string {
				return typeof v === "string";
			}
			function validatePred(user: { name: string; age: number }) {
				if (!isStr(user.name)) {
					const typo = user.doesNotExist;
					const bad: boolean = user;
					return [typo, bad];
				}
				return null;
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _flow_count_code(&res, diag.DIAG_T_PROPERTY_NOT_EXIST), 1)
		testing.expect_value(t, _flow_count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 1)
	}

	// 5. Exhausted declared union STILL narrows to `never` across equality, typeof, truthiness, and predicates!
	{
		res := _flow_check(`
			function assertNever(x: never): never { throw new Error(String(x)); }
			function isStr(v: unknown): v is string { return typeof v === "string"; }
			type U = { v: string; a: number } | { v: number; b: boolean };
			export function exhaustWithPred(u: U): number {
				if (isStr(u.v)) {
					return u.a;
				} else if (typeof u.v === "number") {
					return u.b ? 1 : 0;
				} else {
					return assertNever(u);
				}
			}
		`)
		defer check_memory_result_destroy(&res)
		_flow_expect_ok(t, &res)
	}
}
