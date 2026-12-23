package checker

import "core:fmt"
import "core:log"
import "core:strings"
import "core:testing"
import "mimir:diag"
import binder "mimir_check:binder"
import program "mimir_check:program"
import ct "mimir_check:types"

// =============================================================================
// Test Helpers
// =============================================================================

@(private = "file")
_check_single :: proc(
	src: string,
	cfg: program.Load_Config = program.DEFAULT_LOAD_CONFIG,
) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	return check_memory_files(files[:], roots[:], cfg)
}

@(private = "file")
_has_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> bool {
	for d in res.diags.items {
		if d.code == code {
			return true
		}
	}
	return false
}

@(private = "file")
_count_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> int {
	n := 0
	for d in res.diags.items {
		if d.code == code {
			n += 1
		}
	}
	return n
}

@(private = "file")
_log_diags :: proc(res: ^Check_Memory_Result) {
	for d in res.diags.items {
		log.errorf("diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
	}
}

@(private = "file")
_expect_no_errors :: proc(t: ^testing.T, res: ^Check_Memory_Result) {
	if res.has_errors {
		_log_diags(res)
	}
	testing.expect(t, res.ok, "expected 0 typechecker errors")
}

@(private = "file")
_expect_code :: proc(t: ^testing.T, res: ^Check_Memory_Result, code: diag.Diag_Code) {
	if !_has_code(res, code) {
		log.errorf("expected diag code %v, got %d diagnostics:", code, len(res.diags.items))
		_log_diags(res)
	}
	testing.expect(t, _has_code(res, code), "expected specific diagnostic code")
}

// =============================================================================
// 1. Primitives, Literals, Widening & Const Reassignment
// =============================================================================

@(test)
test_primitives_literals_and_widening :: proc(t: ^testing.T) {
	{
		res := _check_single(`
			let n = 1;
			n = 42;
			let s = "hello";
			s = "world";
			let b = true;
			b = false;
			const lit = "ok";
			const u: "ok" | "err" = lit;
			const anyVal: any = 123;
			const numFromAny: number = anyVal;
			const unk: unknown = "anything";
			const obj1: object = { a: 1 };
			const empty1: {} = 42;
			const empty2: {} = "str";
			const v: void = undefined;
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}

	// Widened `let` rejects mismatched primitive assignment.
	{
		res := _check_single(`
			let x = 1;
			x = "nope";
		`)
		defer check_memory_result_destroy(&res)
		_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}

	// `const` preserves narrow literal type and rejects reassignment.
	{
		res := _check_single(`
			const c = 1;
			const wrong: 2 = c;
			c = 2;
		`)
		defer check_memory_result_destroy(&res)
		_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
		_expect_code(t, &res, diag.DIAG_T_READONLY_ASSIGN)
	}

	// `unknown` is NOT assignable to `string`, `null` is NOT assignable to `number` under strictNullChecks,
	// `object` rejects primitives, `any` is NOT assignable to `never`.
	{
		res := _check_single(`
			declare const u: unknown;
			const s: string = u;
			const n: number = null;
			const o: object = 42;
			declare const a: any;
			const nv: never = a;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 4)
	}
}

// =============================================================================
// 2. Unions & Intersections
// =============================================================================

@(test)
test_unions_and_intersections :: proc(t: ^testing.T) {
	{
		res := _check_single(`
			type Id = string | number;
			const a: Id = "abc";
			const b: Id = 123;
			type AB = { a: number } & { b: string };
			const ab: AB = { a: 1, b: "x" };
			const justA: { a: number } = ab;
			const merged: { a: number; b: string } = ab;
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}

	{
		res := _check_single(`
			type Id = string | number;
			const bad: Id = true;
			const u: string | number = 1;
			const onlyStr: string = u;
			type AB = { a: number } & { b: string };
			const missingB: AB = { a: 1 };
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 3)
	}
}

// =============================================================================
// 3. Objects, Excess Properties, Weak Types & Readonly
// =============================================================================

@(test)
test_objects_excess_props_and_weak_types :: proc(t: ^testing.T) {
	// Fresh literal excess property vs non-fresh variable with extra prop.
	{
		res := _check_single(`
			interface Point { x: number; y: number }
			const extra = { x: 1, y: 2, z: 3 };
			const okFromVar: Point = extra;
			const dict: { [k: string]: number } = { a: 1, b: 2 };
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}

	{
		res := _check_single(`
			interface Point { x: number; y: number }
			const bad: Point = { x: 1, y: 2, z: 3 };
		`)
		defer check_memory_result_destroy(&res)
		_expect_code(t, &res, diag.DIAG_T_EXCESS_PROPERTY)
	}

	// Weak-type detection: all-optional target rejects object with 0 common properties.
	{
		res := _check_single(`
			interface Options { timeout?: number; retries?: number }
			const unrelated = { debug: true };
			const bad: Options = unrelated;
		`)
		defer check_memory_result_destroy(&res)
		_expect_code(t, &res, diag.DIAG_T_WEAK_TYPE)
	}

	// Readonly property cannot be written.
	{
		res := _check_single(`
			interface Config { readonly host: string; port: number }
			const cfg: Config = { host: "localhost", port: 8080 };
			cfg.port = 9090;
			cfg.host = "other";
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_READONLY_ASSIGN), 1)
		testing.expect_value(t, len(res.diags.items), 1)
	}
}

// =============================================================================
// 4. Coinductive Recursive Interfaces
// =============================================================================

@(test)
test_recursive_coinductive_interfaces :: proc(t: ^testing.T) {
	{
		res := _check_single(`
			interface ListA { value: number; next?: ListA }
			interface ListB { value: number; next?: ListB }
			declare const a: ListA;
			const b: ListB = a;
			const a2: ListA = b;
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}

	{
		res := _check_single(`
			interface ListNum { value: number; next?: ListNum }
			interface ListStr { value: string; next?: ListStr }
			declare const a: ListNum;
			const b: ListStr = a;
		`)
		defer check_memory_result_destroy(&res)
		_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}

// =============================================================================
// 5. Interface Merging & Heritage (+ Circular Base Guard)
// =============================================================================

@(test)
test_interface_merging_and_heritage :: proc(t: ^testing.T) {
	{
		res := _check_single(`
			interface Box { a: number }
			interface Box { b: string }
			interface NamedBox extends Box { name: string }
			const nb: NamedBox = { a: 1, b: "x", name: "n" };
			const x: number = nb.a;
			const y: string = nb.b;
			const z: string = nb.name;
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}

	// Circular interface inheritance must emit DIAG_T_CIRCULAR_BASE and terminate cleanly.
	{
		res := _check_single(`
			interface A extends B { a: number }
			interface B extends A { b: string }
		`)
		defer check_memory_result_destroy(&res)
		_expect_code(t, &res, diag.DIAG_T_CIRCULAR_BASE)
	}
}

// =============================================================================
// 6. Functions, Contravariance, Contextual Typing, Overloads & Missing Return
// =============================================================================

@(test)
test_functions_contravariance_and_overloads :: proc(t: ^testing.T) {
	// Valid: fewer params, void return target, contextual arrow param, method bivariance, overloads.
	{
		res := _check_single(`
			const fewer: (x: string, y: number) => number = () => 42;
			const voidTarget: () => void = () => 123;
			const ctxArrow: (x: number) => number = x => x + 1;

			interface Animal { name: string }
			interface Dog extends Animal { bark(): void }
			const wideFn: (a: Animal) => void = (a) => {};
			const narrowTarget: (d: Dog) => void = wideFn;

			interface MethodBox<T> { handle(x: T): void }
			declare const dogBox: MethodBox<Dog>;
			const animalBox: MethodBox<Animal> = dogBox;

			function parse(x: string): number;
			function parse(x: number): string;
			function parse(x: string | number): string | number {
				return x;
			}
			const r1: number = parse("123");
			const r2: string = parse(123);
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}

	// Strict function parameter contravariance rejects Dog-only handler assigned to Animal handler.
	{
		res := _check_single(`
			interface Animal { name: string }
			interface Dog extends Animal { bark(): void }
			const dogFn: (d: Dog) => void = (d) => {};
			const bad: (a: Animal) => void = dogFn;
		`)
		defer check_memory_result_destroy(&res)
		_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}

	// Overload failure, arg count, arg type, not callable, implicit any, missing return.
	{
		res := _check_single(`
			function parse(x: string): number;
			function parse(x: number): string;
			function parse(x: string | number): string | number { return x; }
			parse(true);

			function add(a: number, b: number): number { return a + b; }
			add(1);
			add(1, "two");

			const notFn = 42;
			notFn();

			function implicitAny(x) { return x; }

			function missingReturn(flag: boolean): number {
				if (flag) {
					return 1;
				}
			}
		`)
		defer check_memory_result_destroy(&res)
		_expect_code(t, &res, diag.DIAG_T_NO_OVERLOAD_MATCHES)
		_expect_code(t, &res, diag.DIAG_T_ARG_COUNT_MISMATCH)
		_expect_code(t, &res, diag.DIAG_T_ARG_NOT_ASSIGNABLE)
		_expect_code(t, &res, diag.DIAG_T_NOT_CALLABLE)
		_expect_code(t, &res, diag.DIAG_T_IMPLICIT_ANY)
		_expect_code(t, &res, diag.DIAG_T_RETURN_MISSING)
	}
}

// =============================================================================
// 7. Classes, Inheritance, Accessibility, Implements, Abstract & Override
// =============================================================================

@(test)
test_classes_inheritance_accessibility_abstract_override :: proc(t: ^testing.T) {
	// Valid class hierarchy with constructor param properties, protected access, implements, abstract, static.
	{
		res := _check_single(`
			interface Greeter { greet(): string }
			abstract class Base {
				protected tag: string = "base";
				abstract id(): number;
				static kind = "Base";
			}
			class Derived extends Base implements Greeter {
				constructor(public name: string, private secret: number) {
					super();
				}
				override id(): number {
					return this.secret + this.tag.length;
				}
				greet(): string {
					return this.name;
				}
			}
			const d = new Derived("Mimir", 7);
			const s: string = d.greet();
			const n: number = d.id();
			const k: string = Derived.kind;
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}

	// Errors: private/protected access outside class, nominal private mismatch, implements fail,
	// new Abstract, missing abstract member, invalid override.
	{
		res := _check_single(`
			interface NeedFoo { foo: number }
			class BadImpl implements NeedFoo { bar = 1; }

			abstract class Abs {
				abstract run(): void;
			}
			const a = new Abs();
			class Incomplete extends Abs {}

			class Base {
				private p: number = 1;
				protected q: number = 2;
				ok(): void {}
			}
			class Other {
				private p: number = 1;
				protected q: number = 2;
				ok(): void {}
			}
			const b = new Base();
			const x = b.p;
			const y = b.q;
			const wrongNominal: Base = new Other();

			class BadOverride extends Base {
				override nope(): void {}
			}
		`)
		defer check_memory_result_destroy(&res)
		_expect_code(t, &res, diag.DIAG_T_CLASS_IMPLEMENTS)
		_expect_code(t, &res, diag.DIAG_T_ABSTRACT_CLASS_NEW)
		_expect_code(t, &res, diag.DIAG_T_ACCESSIBILITY)
		_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
		_expect_code(t, &res, diag.DIAG_T_OVERRIDE_ERROR)
	}
}

// =============================================================================
// 8. Arrays, Tuples & `as const`
// =============================================================================

@(test)
test_arrays_tuples_and_as_const :: proc(t: ^testing.T) {
	{
		res := _check_single(`
			const nums: number[] = [1, 2, 3];
			const roNums: readonly number[] = nums;
			const pair: [string, number] = ["age", 30];
			const first: string = pair[0];
			const second: number = pair[1];
			const roPair: readonly [string, number] = pair;
			const optTup: [number, string?] = [1];

			const cfg = { mode: "prod", ports: [80, 443] } as const;
			const m: "prod" = cfg.mode;
			const p0: 80 = cfg.ports[0];
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}

	// ReadonlyArray not assignable to mutable Array; readonly tuple not assignable to mutable tuple;
	// writing to `as const` property rejected.
	{
		res := _check_single(`
			declare const ro: readonly number[];
			const mut: number[] = ro;

			const cfg = { mode: "prod", ports: [80, 443] } as const;
			const mutPorts: [number, number] = cfg.ports;
			cfg.mode = "prod";
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 2)
		_expect_code(t, &res, diag.DIAG_T_READONLY_ASSIGN)
	}
}

// =============================================================================
// 9. Enums & Constant Folding
// =============================================================================

@(test)
test_enums_constant_folding :: proc(t: ^testing.T) {
	{
		res := _check_single(`
			enum Flags {
				None = 0,
				Read = 1 << 0,
				Write = 1 << 1,
				ReadWrite = Read | Write,
			}
			enum Color {
				Red = "RED",
				Blue = "BLUE",
			}
			const f: Flags = Flags.ReadWrite;
			const n: number = Flags.Write;
			const c: Color = Color.Red;
			const s: string = Color.Blue;
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}

	{
		res := _check_single(`
			enum Color {
				Red = "RED",
				Blue = "BLUE",
			}
			const bad: Color = "GREEN";
		`)
		defer check_memory_result_destroy(&res)
		_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}

// =============================================================================
// 10. Operators, Nullish Checks, Optional Chaining, `as`, `satisfies`
// =============================================================================

@(test)
test_expressions_operators_and_assertions :: proc(t: ^testing.T) {
	{
		res := _check_single(`
			declare const maybe: { name: string } | null | undefined;
			const optName: string | undefined = maybe?.name;
			const forcedName: string = maybe!.name;
			const fallback: { name: string } = maybe ?? { name: "anon" };

			const palette = { red: [255, 0, 0], green: "#00ff00" } satisfies Record<string, string | number[]>;
			const g: string = palette.green.toUpperCase();

			const okCast: number = ("42" as unknown) as number;
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}

	{
		res := _check_single(`
			declare const maybe: { name: string } | null;
			const boom = maybe.name;

			const arithBad = "hello" - 1;
			declare const n: number;
			declare const s: string;
			const cmpBad = n === s;

			const badCast = "hi" as number;
			const missingProp = maybe!.nope;
			const missingName = doesNotExist;

			interface OnlyType { a: number }
			const typeAsVal = OnlyType;
			const val = 123;
			type ValAsType = val;
		`)
		defer check_memory_result_destroy(&res)
		_expect_code(t, &res, diag.DIAG_T_POSSIBLY_NULLISH)
		_expect_code(t, &res, diag.DIAG_T_INVALID_OPERATOR)
		_expect_code(t, &res, diag.DIAG_T_INVALID_ASSERTION)
		_expect_code(t, &res, diag.DIAG_T_PROPERTY_NOT_EXIST)
		_expect_code(t, &res, diag.DIAG_T_CANNOT_FIND_NAME)
		_expect_code(t, &res, diag.DIAG_T_TYPE_ONLY_VALUE)
		_expect_code(t, &res, diag.DIAG_T_VALUE_ONLY_TYPE)
	}
}

// =============================================================================
// 11. Destructuring, `for..of`, and `try / catch (e)`
// =============================================================================

@(test)
test_destructuring_and_control_flow :: proc(t: ^testing.T) {
	{
		res := _check_single(`
			const obj = { a: 1, b: "hi", c: true };
			const { a, b, ...rest } = obj;
			const n: number = a;
			const s: string = b;
			const flag: boolean = rest.c;

			const pair: [string, number] = ["k", 9];
			const [k, v] = pair;
			const ks: string = k;
			const vn: number = v;

			for (const item of [1, 2, 3]) {
				const doubled: number = item * 2;
			}
			for (const ch of "abc") {
				const up: string = ch.toUpperCase();
			}
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}

	// Non-iterable `for..of` and `catch (e)` unknown error access.
	{
		res := _check_single(`
			for (const x of 42) {}
			try {
				throw new Error("boom");
			} catch (e) {
				const m = e.message;
			}
		`)
		defer check_memory_result_destroy(&res)
		_expect_code(t, &res, diag.DIAG_T_NOT_ITERABLE)
		_expect_code(t, &res, diag.DIAG_T_POSSIBLY_NULLISH)
	}
}

// =============================================================================
// 12. Generics, Type-Level Operators & Built-in Utility Types
// =============================================================================

@(test)
test_generics_and_utility_types :: proc(t: ^testing.T) {
	{
		res := _check_single(`
			interface Box<T> { value: T }
			const numBox: Box<number> = { value: 10 };
			const extracted: number = numBox.value;

			function identity<T>(x: T): T { return x; }
			const s: string = identity("hello");
			const n: number = identity<number>(42);

			interface User { id: number; name: string; active: boolean }
			type UserKeys = keyof User;
			const k: UserKeys = "name";
			type UserName = User["name"];
			const uname: UserName = "Alice";

			const partial: Partial<User> = { name: "Bob" };
			const picked: Pick<User, "id" | "name"> = { id: 1, name: "Bob" };
			const rec: Record<"a" | "b", number> = { a: 1, b: 2 };
			const excl: Exclude<"a" | "b" | "c", "a"> = "b";
			const up: Uppercase<"hello"> = "HELLO";

			const sample = { x: 1, y: "ok" };
			type SampleType = typeof sample;
			const copySample: SampleType = { x: 2, y: "yes" };
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}

	// Generic constraint violation & type argument count mismatch.
	{
		res := _check_single(`
			interface HasLen<T extends { length: number }> { item: T }
			type BadConstraint = HasLen<number>;
			type BadCount = HasLen<string, number>;
		`)
		defer check_memory_result_destroy(&res)
		_expect_code(t, &res, diag.DIAG_T_TYPE_ARG_CONSTRAINT)
		_expect_code(t, &res, diag.DIAG_T_TYPE_ARG_COUNT)
	}
}

// =============================================================================
// 13. Async / Await & Built-in Prelude Globals + Apparent Types
// =============================================================================

@(test)
test_async_await_and_builtin_prelude :: proc(t: ^testing.T) {
	{
		res := _check_single(`
			async function fetchNumber(): Promise<number> {
				return 42;
			}
			async function run(): Promise<string> {
				const n: number = await fetchNumber();
				const len: number = "hello".length;
				const fixed: string = n.toFixed(2);
				const mapped: number[] = [1, 2, 3].map(x => x * 2);
				const mx: number = Math.max(len, mapped.length);
				const m = new Map<string, number>();
				m.set("k", mx);
				console.log(fixed);
				return fixed;
			}
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}

	{
		res := _check_single(`
			async function badAsync(): Promise<number> {
				return "not a number";
			}
		`)
		defer check_memory_result_destroy(&res)
		_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}

// =============================================================================
// 14. Multi-File Imports, Exports, Re-Exports & `check_program`
// =============================================================================

@(test)
test_multifile_imports_exports :: proc(t: ^testing.T) {
	// Valid multi-file program with named, default, namespace, type-only imports, and `export *`.
	{
		files := []program.Memory_File{
			{
				path = "/app/types.ts",
				content = `
					export interface User { id: number; name: string }
					export function formatUser(u: User): string { return u.name; }
				`,
			},
			{
				path = "/app/barrel.ts",
				content = `
					export * from "./types";
					export default function version(): number { return 1; }
				`,
			},
			{
				path = "/app/main.ts",
				content = `
					import version, { formatUser, type User } from "./barrel";
					import * as ns from "./types";
					const u: User = { id: version(), name: "Ada" };
					const s1: string = formatUser(u);
					const s2: string = ns.formatUser(u);
				`,
			},
		}
		roots := []string{"/app/main.ts"}
		res := check_memory_files(files, roots)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)

		// Also verify `check_program` standalone API and `get_type_at_node`.
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag)
		defer diag.bag_destroy(&bag)
		ok := check_program(res.prog, &bag)
		testing.expect(t, ok, "check_program should succeed with 0 errors")
		testing.expect_value(t, len(bag.items), 0)

		main_meta, found := program.program_file_by_path(res.prog, "/app/main.ts")
		testing.expect(t, found)
		if found {
			f := binder.get_file(&res.prog.pb, main_meta.file_id)
			testing.expect(t, f != nil && len(f.program.body) > 0)
			// Verify we can query a cached node type cleanly.
			s1_atom, a_ok := lookup_pb_atom(res.checker, "s1")
			testing.expect(t, a_ok)
			s1_sym := binder.resolve_name(&res.prog.pb, main_meta.file_id, f.program.id, s1_atom)
			testing.expect(t, s1_sym != binder.SYMBOL_ID_NONE)
			testing.expect_value(t, get_type_of_symbol(res.checker, s1_sym), ct.TYPE_STRING)
		}
	}

	// Missing export & type-only import used as value.
	{
		files := []program.Memory_File{
			{
				path = "/app/mod.ts",
				content = `
					export const exists = 1;
					export interface Foo { x: number }
				`,
			},
			{
				path = "/app/main.ts",
				content = `
					import { exists, missingName } from "./mod";
					import type { Foo } from "./mod";
					export { alsoMissing } from "./mod";
					const a = exists;
					const b = Foo;
				`,
			},
		}
		roots := []string{"/app/main.ts"}
		res := check_memory_files(files, roots)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_MODULE_NO_EXPORT), 2)
		_expect_code(t, &res, diag.DIAG_T_TYPE_ONLY_VALUE)
	}
}

// =============================================================================
// 15. Circular Type Alias Safety
// =============================================================================

@(test)
test_circular_type_alias_safety :: proc(t: ^testing.T) {
	// Direct circular alias emits DIAG_T_CIRCULAR_TYPE and does not crash.
	{
		res := _check_single(`
			type Loop = Loop;
			const x: Loop = 1;
		`)
		defer check_memory_result_destroy(&res)
		_expect_code(t, &res, diag.DIAG_T_CIRCULAR_TYPE)
	}

	// Valid recursive object/interface alias compiles cleanly.
	{
		res := _check_single(`
			interface Tree {
				val: number;
				children: Tree[];
			}
			const root: Tree = { val: 1, children: [{ val: 2, children: [] }] };
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}
}

// =============================================================================
// 16. Strictness Flags (`noUncheckedIndexedAccess`, `exactOptionalPropertyTypes`)
// =============================================================================

@(test)
test_strictness_compiler_options :: proc(t: ^testing.T) {
	// `noUncheckedIndexedAccess` adds `| undefined` to array & dictionary indexing.
	{
		cfg := program.default_load_config()
		cfg.options.no_unchecked_indexed_access = true
		cfg.options.present += {.No_Unchecked_Indexed_Access}
		res := _check_single(`
			const arr: number[] = [1, 2, 3];
			const ok: number | undefined = arr[0];
			const bad: number = arr[0];
		`, cfg)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 1)
	}

	// `exactOptionalPropertyTypes` rejects explicit `undefined` on optional property.
	{
		cfg := program.default_load_config()
		cfg.options.exact_optional_property_types = true
		cfg.options.present += {.Exact_Optional_Property_Types}
		res := _check_single(`
			interface Settings { theme?: string }
			const ok: Settings = {};
			const bad: Settings = { theme: undefined };
		`, cfg)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 1)
	}
}

// =============================================================================
// 17. `skipLibCheck` for `node_modules/**/*.d.ts` & Generic Constraint / Merge Regressions
// =============================================================================

@(test)
test_skip_lib_check_suppresses_node_modules_dts_diagnostics :: proc(t: ^testing.T) {
	pkg_json := `{"name":"broken-lib","types":"./index.d.ts"}`
	// Deliberately contains a type-arg constraint error (T3144) and arg-count error (T3143)
	// inside an exported function signature lazily resolved when user code calls `run()`.
	lib_dts := `
export interface NeedStr<T extends string> { val: T; }
export interface Pair<A> { a: A; }
export function run(x: number, bad1?: NeedStr<number>, bad2?: Pair<string, number>): string;
`
	user_ok := `
import { run } from "broken-lib";
const out: string = run(42);
void out;
`
	user_bad := `
import { run } from "broken-lib";
const out: string = run("not-a-number");
void out;
`
	files_ok := [?]program.Memory_File{
		{path = "/ws/node_modules/.pnpm/broken-lib@1.0.0/node_modules/broken-lib/package.json", content = pkg_json},
		{path = "/ws/node_modules/.pnpm/broken-lib@1.0.0/node_modules/broken-lib/index.d.ts", content = lib_dts},
		{path = "/ws/node_modules/broken-lib/package.json", content = pkg_json},
		{path = "/ws/node_modules/broken-lib/index.d.ts", content = lib_dts},
		{path = "/ws/src/main.ts", content = user_ok},
	}
	roots := [1]string{"/ws/src/main.ts"}

	// 1. skip_lib_check = true suppresses all diagnostics in node_modules/.../*.d.ts.
	{
		cfg := program.default_load_config()
		cfg.base_dir = "/ws"
		cfg.options.skip_lib_check = true
		cfg.options.present += {.Skip_Lib_Check}
		res := check_memory_files(files_ok[:], roots[:], cfg, context.allocator)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}

	// 2. skip_lib_check = true STILL catches type errors in user code against the `.d.ts` types!
	{
		files_bad := files_ok
		files_bad[len(files_bad) - 1].content = user_bad
		cfg := program.default_load_config()
		cfg.base_dir = "/ws"
		cfg.options.skip_lib_check = true
		cfg.options.present += {.Skip_Lib_Check}
		res := check_memory_files(files_bad[:], roots[:], cfg, context.allocator)
		defer check_memory_result_destroy(&res)
		testing.expect(t, !res.ok)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_ARG_NOT_ASSIGNABLE), 1)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_TYPE_ARG_CONSTRAINT), 0)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_TYPE_ARG_COUNT), 0)
	}

	// 3. skip_lib_check = false reports the T3144 and T3143 diagnostics inside the `.d.ts` file.
	{
		cfg := program.default_load_config()
		cfg.base_dir = "/ws"
		cfg.options.skip_lib_check = false
		cfg.options.present += {.Skip_Lib_Check}
		res := check_memory_files(files_ok[:], roots[:], cfg, context.allocator)
		defer check_memory_result_destroy(&res)
		testing.expect(t, !res.ok)
		testing.expect(t, _count_code(&res, diag.DIAG_T_TYPE_ARG_CONSTRAINT) >= 1)
		testing.expect(t, _count_code(&res, diag.DIAG_T_TYPE_ARG_COUNT) >= 1)
	}
}

@(test)
test_generic_class_constraint_and_merged_interface_defaults :: proc(t: ^testing.T) {
	res := _check_single(`
		class Comp<
			Props extends Record<string, any> = Record<string, any>,
			Events extends Record<string, any> = any,
			Slots extends Record<string, any> = any,
		> {
			[prop: string]: any;
			$set(props: Partial<Props>): void { void props; }
			$on<K extends Extract<keyof Events, string>>(type: K, cb: (e: Events[K]) => void): void {
				void type;
				void cb;
			}
			$$prop_def!: Props;
			$$events_def!: Events;
			$$slot_def!: Slots;
		}
		type CompType<C extends Comp = Comp> = new (opts: { props?: C extends Comp<infer P> ? P : never }) => C;

		interface Opts<Props extends Record<string, any> = Record<string, any>> {
			target: string;
			props?: Props;
		}
		interface Opts<Props extends Record<string, any> = Record<string, any>, Renderer = undefined> {
			renderer?: Renderer;
		}

		declare function mount<
			Props extends Record<string, any>,
			Exports extends Record<string, any>,
			Renderer = undefined,
		>(
			component: CompType<Comp<Props>>,
			options: Opts<Props, Renderer>,
		): Exports;

		const o1: Opts<{ a: number }> = { target: "#app" };
		const o2: Opts<{ a: number }, string> = { target: "#app", renderer: "dom" };
		void o1;
		void o2;
		void mount;
	`)
	defer check_memory_result_destroy(&res)
	_expect_no_errors(t, &res)
}

@(test)
test_indexed_access_subtyping_dom_event_map_and_record_any :: proc(t: ^testing.T) {
	// 1. lib.dom.d.ts EventMap pattern: HTMLElement <: Element and HTMLInputElement <: Element,
	//    while Element is NOT assignable to HTMLElement.
	{
		res := _check_single(`
			interface BaseMap { a: { x: number }; }
			interface SubMap extends BaseMap { b: { y: string }; }
			interface BaseEl {
				tag: string;
				addEventListener<K extends keyof BaseMap>(type: K, fn: (this: BaseEl, ev: BaseMap[K]) => any): void;
			}
			interface SubEl extends BaseEl {
				hidden: boolean;
				addEventListener<K extends keyof SubMap>(type: K, fn: (this: SubEl, ev: SubMap[K]) => any): void;
			}
			interface InputEl extends SubEl {
				value: string;
				addEventListener<K extends keyof SubMap>(type: K, fn: (this: InputEl, ev: SubMap[K]) => any): void;
			}

			declare const sub: SubEl;
			declare const inp: InputEl;
			const e1: BaseEl = sub;
			const e2: BaseEl = inp;
			const e3: SubEl = inp;
			void e1;
			void e2;
			void e3;

			// Interface satisfies Record<string, any> (TS spec), and nested union-in-intersection excess check works!
			interface MyProps { title?: string; }
			declare const mp: MyProps;
			const r1: Record<string, any> = mp;
			type Opts = ({ target: BaseEl } | { renderer: string; target: number }) & { intro?: boolean };
			const o1: Opts = { target: sub };
			const o2: Opts = { renderer: "custom", target: 1, intro: true };
			void r1;
			void o1;
			void o2;
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}

	// 2. Negative checks: BaseEl -> SubEl fails; interface -> Record<string, unknown> fails;
	//    unknown excess property on `(A | B) & C` fails.
	{
		res := _check_single(`
			interface BaseEl { tag: string; }
			interface SubEl extends BaseEl { hidden: boolean; }
			declare const base: BaseEl;
			const badSub: SubEl = base;
			void badSub;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, !res.ok)
	}
	{
		res := _check_single(`
			interface MyProps { title?: string; }
			declare const mp: MyProps;
			const badRec: Record<string, unknown> = mp;
			void badRec;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, !res.ok)
	}
	{
		res := _check_single(`
			type Opts = ({ target: string } | { renderer: string; target: number }) & { intro?: boolean };
			const badOpts: Opts = { target: "#app", bogus: 123 };
			void badOpts;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, !res.ok)
	}
}

@(test)
test_mutually_recursive_interface_heritage_and_constraints :: proc(t: ^testing.T) {
	// Mirrors real `lib.dom.d.ts`: `Element` references `HTMLCollectionOf<HTMLElement>` mid-body
	// BEFORE `Element` finishes its remaining properties and `extends Node` heritage.
	// Previously, eager constraint checking triggered `ensure_object_members_resolved(HTMLElement)`
	// mid-`Element`, permanently truncating `HTMLElement` & `HTMLInputElement` and breaking
	// `HTMLElement <: Element` and `HTMLInputElement <: Element`.
	{
		res := _check_single(`
			interface NodeBase {
				readonly parent: SubEl | null;
				readonly nodeType: number;
			}
			interface Col<T extends ElBase> {
				readonly length: number;
				item(i: number): T | null;
			}
			interface ElBase extends NodeBase {
				id: string;
				getList(): Col<SubEl>;
				matches(sel: string): boolean;
				textContent: string;
			}
			interface SubEl extends ElBase {
				focus(): void;
			}
			interface LeafEl extends SubEl {
				value: string;
			}

			declare const sub: SubEl;
			declare const leaf: LeafEl;
			const e1: ElBase = sub;
			const e2: ElBase = leaf;
			const s1: SubEl = leaf;
			const m1: boolean = sub.matches("div");
			const m2: boolean = leaf.matches("input");
			const nt1: number = sub.nodeType;
			const nt2: number = leaf.nodeType;
			const tc: string = leaf.textContent;
			void [e1, e2, s1, m1, m2, nt1, nt2, tc];
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}

	// Deferred constraint checks inside interface bodies must STILL report actual violations!
	{
		res := _check_single(`
			interface ElBase { id: string; }
			interface Col<T extends ElBase> { item(i: number): T | null; }
			interface Bad { items: Col<string>; }
			declare const b: Bad;
			void b;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, !res.ok)
		testing.expect(t, _count_code(&res, diag.DIAG_T_TYPE_ARG_CONSTRAINT) >= 1)
	}
}

@(test)
test_reentrant_heritage_merge_transitive_propagation :: proc(t: ^testing.T) {
	// Even when `Base` forces `Derived` and `Leaf` to resolve via `keyof` mid-`Base`,
	// pending heritage merges replay transitively once `Base` finishes so `Derived` and `Leaf`
	// both inherit `Base`'s later properties and `Base`'s own base interface `Root`.
	res := _check_single(`
		interface Root {
			rootFlag: boolean;
		}
		interface DerivedMap {
			d: Derived;
			l: Leaf;
		}
		interface Base extends Root {
			lookup<K extends keyof DerivedMap>(k: K): DerivedMap[K];
			laterProp: number;
		}
		interface Derived extends Base {
			own: string;
		}
		interface Leaf extends Derived {
			leafVal: boolean;
		}

		declare const d: Derived;
		declare const l: Leaf;
		const b1: Base = d;
		const b2: Base = l;
		const n1: number = d.laterProp;
		const n2: number = l.laterProp;
		const r1: boolean = d.rootFlag;
		const r2: boolean = l.rootFlag;
		void [b1, b2, n1, n2, r1, r2];
	`)
	defer check_memory_result_destroy(&res)
	_expect_no_errors(t, &res)
}

@(test)
test_builtin_dom_prelude_storage_dataset_and_window :: proc(t: ^testing.T) {
	// Positive: built-in DOM fallback prelude covers Storage (sessionStorage / localStorage),
	// HTMLElement.dataset (DOMStringMap), classList (DOMTokenList), Location, History, Navigator.
	{
		res := _check_single(`
			const s1: string | null = window.sessionStorage.getItem("k");
			sessionStorage.setItem("k", "v");
			sessionStorage.removeItem("k");
			const sk: string | null = sessionStorage.key(0);
			const slen: number = sessionStorage.length;
			sessionStorage.clear();

			const l1: string | null = window.localStorage.getItem("k");
			localStorage.setItem("k", "v");

			declare const el: HTMLElement;
			const st: string | undefined = el.dataset.state;
			const foo: string | undefined = el.dataset["foo"];
			el.dataset.theme = "dark";
			const rootTheme: string | undefined = document.documentElement.dataset.theme;
			const cl = document.body.classList;
			cl.add("dark", "compact");
			cl.remove("compact");
			const hasDark: boolean = cl.contains("dark");
			const replaced: boolean = cl.replace("dark", "light");
			const toggled: boolean = cl.toggle("dark", true);
			const firstCls: string | null = cl.item(0);
			const clsCount: number = cl.length;

			const card: Element | null = el.closest(".card");
			const htmlCard: HTMLElement | null = el.closest<HTMLElement>(".card");
			const isMatch: boolean = el.matches(".active");
			const toggledAttr: boolean = el.toggleAttribute("data-open", true);
			const outer: string = el.outerHTML;
			const local: string = el.localName;
			const firstChildEl: Element | null = el.firstElementChild;
			const nextSibEl: Element | null = el.nextElementSibling;
			el.remove();

			const headEl: HTMLElement = document.head;
			const activeEl: Element | null = document.activeElement;
			const ready: "loading" | "interactive" | "complete" = document.readyState;
			const vis: "hidden" | "visible" = document.visibilityState;
			const txtNode: Node = document.createTextNode("hi");
			document.location = "/home";
			const docHref: string = document.location.href;

			const href: string = window.location.href;
			window.location = "/next";
			const path: string = location.pathname;
			window.history.pushState(null, "", "/next");
			history.back();

			const ua: string = window.navigator.userAgent;
			const online: boolean = navigator.onLine;
			const lang: string = navigator.language;
			const langs: readonly string[] = navigator.languages;
			const cores: number = navigator.hardwareConcurrency;
			const touches: number = navigator.maxTouchPoints;

			const vw: number = window.innerWidth;
			const vh: number = window.innerHeight;
			const dpr: number = window.devicePixelRatio;
			const sx: number = window.scrollX;
			const sy: number = window.scrollY;

			const rafId: number = requestAnimationFrame((ts) => { void ts; });
			cancelAnimationFrame(rafId);
			const winRaf: number = window.requestAnimationFrame((ts) => { void ts; });
			window.cancelAnimationFrame(winRaf);
			const ivId: number = window.setInterval(() => {}, 100);
			window.clearInterval(ivId);

			const mql1: MediaQueryList = window.matchMedia("(prefers-color-scheme: dark)");
			const mql2: MediaQueryList = matchMedia("(min-width: 640px)");
			const prefersDark: boolean = mql1.matches && mql2.media.length > 0;

			void [
				s1, sk, slen, l1, st, foo, rootTheme, hasDark, replaced, toggled, firstCls, clsCount,
				card, htmlCard, isMatch, toggledAttr, outer, local, firstChildEl, nextSibEl,
				headEl, activeEl, ready, vis, txtNode, docHref, href, path, ua, online,
				lang, langs, cores, touches, vw, vh, dpr, sx, sy, prefersDark,
			];
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}

	// Negative: signatures are strictly typed (not `any`), catching nullability, arg types, and readonly.
	{
		res := _check_single(`
			const mustBeStr: string = window.sessionStorage.getItem("k");
			sessionStorage.setItem(123, "v");
			declare const el: HTMLElement;
			const dsMustBeStr: string = el.dataset.state;
			el.dataset = {};
			window.location = 42;
			void [mustBeStr, dsMustBeStr];
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 3)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_ARG_NOT_ASSIGNABLE), 1)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_READONLY_ASSIGN), 1)
		testing.expect_value(t, len(res.diags.items), 5)
	}
}

// =============================================================================
// Wave-2 Track A Systemic Invariant Tests (Items 2-13)
// =============================================================================

@(test)
test_import_type_and_typeof_import_multi_file :: proc(t: ^testing.T) {
	// Positive: `import("./user").User`, generic `import("./user").Box<number>`, `typeof import("./user").VERSION`.
	{
		files := []program.Memory_File{
			{
				path    = "/proj/user.ts",
				content = `
					export interface User { id: number; name: string; }
					export interface Box<T> { value: T; }
					export const VERSION = "2.0.0";
					export const CONFIG = { port: 8080 };
				`,
			},
			{
				path    = "/proj/main.ts",
				content = `
					type U = import("./user").User;
					type NumBox = import("./user").Box<number>;
					type Ver = typeof import("./user").VERSION;
					type Port = typeof import("./user").CONFIG.port;

					const u: U = { id: 1, name: "Ada" };
					const b: NumBox = { value: 42 };
					const v: Ver = "2.0.0";
					const p: Port = 3000;
					void [u, b, v, p];
				`,
			},
		}
		res := check_memory_files(files, []string{"/proj/main.ts"}, program.default_load_config(), context.allocator)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}

	// Negative: bad assignments MUST be caught (proving resolved types are NOT `any`!).
	{
		files := []program.Memory_File{
			{
				path    = "/proj/user.ts",
				content = `
					export interface User { id: number; name: string; }
					export interface Box<T> { value: T; }
					export const VERSION = "2.0.0";
				`,
			},
			{
				path    = "/proj/main.ts",
				content = `
					const badUser: import("./user").User = { id: "wrong", name: "Ada" };
					const badBox: import("./user").Box<number> = { value: "not-a-num" };
					const badVer: typeof import("./user").VERSION = "9.9.9";
					void [badUser, badBox, badVer];
				`,
			},
		}
		res := check_memory_files(files, []string{"/proj/main.ts"}, program.default_load_config(), context.allocator)
		defer check_memory_result_destroy(&res)
		testing.expect(t, !res.ok)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 3)
	}

	// Missing module target emits exact 1 T3102 module-not-found error.
	{
		files := []program.Memory_File{
			{
				path    = "/proj/main.ts",
				content = `type Missing = import("./nope").Thing; const x: Missing | null = null; void x;`,
			},
		}
		res := check_memory_files(files, []string{"/proj/main.ts"}, program.default_load_config(), context.allocator)
		defer check_memory_result_destroy(&res)
		testing.expect(t, !res.ok)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_CANNOT_FIND_MODULE), 1)
	}

	// Missing export on existing module (`import("./user").DoesNotExist`) emits `DIAG_T_MODULE_NO_EXPORT`.
	{
		files := []program.Memory_File{
			{
				path    = "/proj/user.ts",
				content = `export interface User { id: number; }`,
			},
			{
				path    = "/proj/main.ts",
				content = `type Ghost = import("./user").DoesNotExist; const g: Ghost | null = null; void g;`,
			},
		}
		res := check_memory_files(files, []string{"/proj/main.ts"}, program.default_load_config(), context.allocator)
		defer check_memory_result_destroy(&res)
		testing.expect(t, !res.ok)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_MODULE_NO_EXPORT), 1)
	}

	// Multi-segment `typeof import("./mod").ns.fn` & malformed `import(123)` no-crash.
	{
		files := []program.Memory_File{
			{
				path    = "/proj/mod.ts",
				content = `
					export namespace ns {
						export function fn(x: number): string { return String(x); }
					}
				`,
			},
			{
				path    = "/proj/main.ts",
				content = `
					type Fn = typeof import("./mod").ns.fn;
					const f: Fn = (n: number) => String(n);
					const ok: string = f(42);
					void ok;
				`,
			},
		}
		res := check_memory_files(files, []string{"/proj/main.ts"}, program.default_load_config(), context.allocator)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}
	{
		res := _check_single(`type Malformed = import(123);`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, res.checker != nil)
	}
}

@(test)
test_generic_fn_assigned_to_concrete_signature :: proc(t: ^testing.T) {
	// Positive: `const fn: (x: number) => number = identity`, `[1,2,3].map(identity)`, constrained `<T extends string>`.
	{
		res := _check_single(`
			function identity<T>(x: T): T { return x; }
			function strId<T extends string>(x: T): T { return x; }

			const fn: (x: number) => number = identity;
			const mapped: number[] = [1, 2, 3].map(identity);
			const okStr: (x: "a") => "a" = strId;

			// Differing generic arity: <T, U>(a: T, b: U) => T assigned to <A>(a: A, b: number) => A.
			function first<T, U>(a: T, b: U): T { void b; return a; }
			const monoFirst: <A>(a: A, b: number) => A = first;

			// Generic function assigned to rest-tuple signature (...args: [number, (x: number) => void]) => void.
			function runWith<T>(a: T, cb: (x: T) => void): void { cb(a); }
			const tupleTarget: (...args: [number, (x: number) => void]) => void = runWith;
			void [fn, mapped, okStr, monoFirst, tupleTarget];
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}

	// `.Identity` rejects differing generic type-parameter counts!
	{
		res := _check_single(`
			declare const gen1: <T>(x: T) => T;
			declare const conc1: (x: number) => number;
			declare const gen2: <T, U>(a: T, b: U) => T;
			declare const gen1b: <A>(a: A, b: number) => A;
			void [gen1, conc1, gen2, gen1b];
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)

		fid := res.prog.root_file_ids[0]
		sym_gen1 := binder.resolve_name(&res.prog.pb, fid, res.prog.files[fid].prog.id, intern_str(res.checker, "gen1"), binder.SYMBOL_VALUE_MASK)
		sym_conc1 := binder.resolve_name(&res.prog.pb, fid, res.prog.files[fid].prog.id, intern_str(res.checker, "conc1"), binder.SYMBOL_VALUE_MASK)
		sym_gen2 := binder.resolve_name(&res.prog.pb, fid, res.prog.files[fid].prog.id, intern_str(res.checker, "gen2"), binder.SYMBOL_VALUE_MASK)
		sym_gen1b := binder.resolve_name(&res.prog.pb, fid, res.prog.files[fid].prog.id, intern_str(res.checker, "gen1b"), binder.SYMBOL_VALUE_MASK)
		t_gen1 := get_type_of_symbol(res.checker, sym_gen1)
		t_conc1 := get_type_of_symbol(res.checker, sym_conc1)
		t_gen2 := get_type_of_symbol(res.checker, sym_gen2)
		t_gen1b := get_type_of_symbol(res.checker, sym_gen1b)
		testing.expect(t, !is_type_related_to(res.checker, t_gen1, t_conc1, .Identity))
		testing.expect(t, !is_type_related_to(res.checker, t_gen2, t_gen1b, .Identity))
	}

	// Negative: constraint violation and return-type mismatch MUST fail!
	{
		res := _check_single(`
			function identity<T>(x: T): T { return x; }
			function strId<T extends string>(x: T): T { return x; }

			const badConstraint: (x: number) => number = strId;
			const badReturn: (x: number) => string = identity;
			const badMap: string[] = [1, 2, 3].map(identity);
			void [badConstraint, badReturn, badMap];
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, !res.ok)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 3)
	}
}

@(test)
test_async_function_returning_promise_void :: proc(t: ^testing.T) {
	// Positive: `Promise<void>`, `Promise<undefined>`, `Promise<Promise<void>>`, `undefined`.
	{
		res := _check_single(`
			declare function stepVoid(): Promise<void>;
			declare function stepUndef(): Promise<undefined>;
			declare function stepNested(): Promise<Promise<void>>;

			async function r1(): Promise<void> { return stepVoid(); }
			async function r2(): Promise<void> { return stepUndef(); }
			async function r3(): Promise<void> { return stepNested(); }
			async function r4(): Promise<void> { return undefined; }
			void [r1, r2, r3, r4];
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}

	// Negative: returning `Promise<number>` or `42` from `async (): Promise<void>` MUST error!
	{
		res := _check_single(`
			async function bad1(): Promise<void> { return Promise.resolve(42); }
			async function bad2(): Promise<void> { return 42; }
			void [bad1, bad2];
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, !res.ok)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 2)
	}
}

@(test)
test_default_import_export_equals_es_module_interop :: proc(t: ^testing.T) {
	files := []program.Memory_File{
		{
			path    = "/proj/cjs.d.ts",
			content = `
				declare namespace cjsLib {
					function add(a: number, b: number): number;
				}
				export = cjsLib;
			`,
		},
		{
			path    = "/proj/ambient.d.ts",
			content = `
				declare module "amb-cjs" {
					function greet(name: string): string;
					export = greet;
				}
			`,
		},
		{
			path    = "/proj/ok.ts",
			content = `
				import cjs from "./cjs";
				import greet from "amb-cjs";
				const n: number = cjs.add(1, 2);
				const s: string = greet("world");
				void [n, s];
			`,
		},
		{
			path    = "/proj/bad.ts",
			content = `
				import cjs from "./cjs";
				import greet from "amb-cjs";
				cjs.add("wrong", 2);
				cjs.missing();
				greet(123);
			`,
		},
	}

	// 1. With `esModuleInterop: true`: valid usage passes; bad arg types & missing methods are caught (NOT TYPE_ERROR!).
	{
		cfg := program.default_load_config()
		cfg.options.es_module_interop = true
		res_ok := check_memory_files(files[:3], []string{"/proj/ok.ts", "/proj/ambient.d.ts"}, cfg, context.allocator)
		defer check_memory_result_destroy(&res_ok)
		_expect_no_errors(t, &res_ok)

		bad_files := []program.Memory_File{files[0], files[1], files[3]}
		res_bad := check_memory_files(bad_files, []string{"/proj/bad.ts", "/proj/ambient.d.ts"}, cfg, context.allocator)
		defer check_memory_result_destroy(&res_bad)
		testing.expect(t, !res_bad.ok)
		testing.expect_value(t, _count_code(&res_bad, diag.DIAG_T_ARG_NOT_ASSIGNABLE), 2)
		testing.expect_value(t, _count_code(&res_bad, diag.DIAG_T_PROPERTY_NOT_EXIST), 1)
	}

	// 2. With `esModuleInterop: false` & `allowSyntheticDefaultImports: false`: MUST error on both default imports!
	{
		cfg := program.default_load_config()
		cfg.options.es_module_interop = false
		cfg.options.allow_synthetic_default_imports = false
		res_no := check_memory_files(files[:3], []string{"/proj/ok.ts", "/proj/ambient.d.ts"}, cfg, context.allocator)
		defer check_memory_result_destroy(&res_no)
		testing.expect(t, !res_no.ok)
		testing.expect_value(t, _count_code(&res_no, diag.DIAG_T_MODULE_NO_EXPORT), 2)
	}

	// 3. Ambient `typeof import("amb-cjs")` resolves `export =`, `import * as ns` never exposes `"export="`,
	//    and cyclic `export =` alias terminates cleanly without crashing.
	{
		extra_files := []program.Memory_File{
			files[1],
			{
				path    = "/proj/ns_and_typeof.ts",
				content = `
					import * as ambNs from "amb-cjs";
					type GreetFn = typeof import("amb-cjs");
					const g: GreetFn = (s: string) => s;
					const ok: string = g("hi");
					const bogus = ambNs["export="];
					void [ok, bogus];
				`,
			},
		}
		cfg := program.default_load_config()
		cfg.options.es_module_interop = true
		res := check_memory_files(extra_files, []string{"/proj/ns_and_typeof.ts", "/proj/ambient.d.ts"}, cfg, context.allocator)
		defer check_memory_result_destroy(&res)
		testing.expect(t, !res.ok)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_INVALID_INDEX), 1)
		testing.expect_value(t, len(res.diags.items), 1)
	}
	{
		cyc_files := []program.Memory_File{
			{
				path    = "/proj/a.d.ts",
				content = `import b from "./b"; export = b;`,
			},
			{
				path    = "/proj/b.d.ts",
				content = `import a from "./a"; export = a;`,
			},
			{
				path    = "/proj/main.ts",
				content = `import a from "./a"; void a;`,
			},
		}
		cfg := program.default_load_config()
		cfg.options.es_module_interop = true
		res := check_memory_files(cyc_files, []string{"/proj/main.ts"}, cfg, context.allocator)
		defer check_memory_result_destroy(&res)
		testing.expect(t, res.checker != nil)
	}
}

@(test)
test_tuple_spread_arguments_inference_and_arity :: proc(t: ^testing.T) {
	// Positive: tuple spread advancing `param_idx`, generic inference through tuple spread,
	// rest-tuple param exact match, variadic tuple into rest param, optional tuple element, rest array spread.
	{
		res := _check_single(`
			function pair(a: string, b: number): [string, number] { return [a, b]; }
			function makePair<A, B>(a: A, b: B): [A, B] { return [a, b]; }
			function sum(...xs: number[]): number { return xs.length; }
			declare function restTuple(...args: [string, number]): void;
			declare function withRest(a: string, ...xs: number[]): void;
			declare function optSecond(a: string, b?: number): void;

			const head: [string] = ["hi"];
			const p1: [string, number] = pair(...head, 42);
			const p2: [string, number] = makePair(...head, 42);
			const nums: number[] = [1, 2, 3];
			const total: number = sum(...nums);
			const exact: [string, number] = ["a", 1];
			restTuple(...exact);
			const varTup: [string, ...number[]] = ["a", 1, 2];
			withRest(...varTup);
			const optTup: [string, number?] = ["a"];
			optSecond(...optTup);
			void [p1, p2, total];
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}

	// Negative: bad element type, too few/many args, rest-tuple arity under/over, variadic spread into non-rest,
	// optional tuple element into required param, bad generic assignment.
	{
		res := _check_single(`
			function pair(a: string, b: number): [string, number] { return [a, b]; }
			function makePair<A, B>(a: A, b: B): [A, B] { return [a, b]; }
			declare function restTuple(...args: [string, number]): void;
			declare function triple(a: string, b: number, c: boolean): void;

			const badTuple: [number] = [1];
			pair(...badTuple, 42);

			const tooFew: [string] = ["hi"];
			pair(...tooFew);

			const tooMany: [string, number, boolean] = ["hi", 1, true];
			pair(...tooMany);

			restTuple(...([] as []));
			restTuple(...(["a"] as [string]));
			restTuple(...(["a", 1] as [string, number]), "EXTRA");

			declare const varTup: [string, ...number[]];
			triple(...varTup);

			declare const optTup: [string, number?];
			pair(...optTup);

			const head: [string] = ["hi"];
			const wrongPair: [number, string] = makePair(...head, 42);
			void wrongPair;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, !res.ok)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_ARG_NOT_ASSIGNABLE), 2)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_ARG_COUNT_MISMATCH), 6)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 1)
	}
}

@(test)
test_instanceof_generic_constructors :: proc(t: ^testing.T) {
	{
		res := _check_single(`
			class Box<T> {
				value!: T;
				set(v: T): void { this.value = v; }
			}
			function test(x: unknown): void {
				if (x instanceof Set) {
					const hasA: boolean = x.has("a");
					x.add(123);
					void hasA;
				}
				if (x instanceof Box) {
					x.set(123);
				}
			}
			void test;
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}

	// Still catches non-existent methods on narrowed generic instance (not `any`!).
	{
		res := _check_single(`
			class Box<T> { set(v: T): void { void v; } }
			function bad(x: unknown): void {
				if (x instanceof Box) {
					x.doesNotExist();
				}
			}
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, !res.ok)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_PROPERTY_NOT_EXIST), 1)
	}
}

@(test)
test_template_literal_matching_redos_bounded :: proc(t: ^testing.T) {
	// Exponential backtracking pattern `${string}` x 10 + `X` must finish in microseconds (never hang!).
	{
		res := _check_single(`
			type Many = ` + "`${string}${string}${string}${string}${string}${string}${string}${string}${string}${string}X`" + `;
			const good: Many = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaX";
			const bad: Many = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaY";
			void [good, bad];
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, !res.ok)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 1)
	}
}

@(test)
test_relater_identity_arrays_and_index_signatures :: proc(t: ^testing.T) {
	// 1. `.Identity` distinguishes `number[]` from `readonly number[]`!
	{
		res := _check_single(`
			declare const mutArr: number[];
			declare const roArr: readonly number[];
			void [mutArr, roArr];
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
		mut_t := make_array_type(res.checker, ct.TYPE_NUMBER, false)
		ro_t := make_array_type(res.checker, ct.TYPE_NUMBER, true)
		testing.expect(t, !is_type_related_to(res.checker, mut_t, ro_t, .Identity))
		testing.expect(t, !is_type_related_to(res.checker, ro_t, mut_t, .Identity))
		testing.expect(t, is_type_related_to(res.checker, mut_t, ro_t, .Assignable))
		testing.expect(t, !is_type_related_to(res.checker, ro_t, mut_t, .Assignable))
	}

	// 2. Template-literal & `symbol` index signatures filter properties accurately.
	{
		res := _check_single(`
			type DataMap = { [k: ` + "`data-${string}`" + `]: number };
			type SymMap = { [k: symbol]: number };
			type GoodObj = { "data-id": number; label: string };
			declare const goodObj: GoodObj;
			const dm: DataMap = goodObj;
			const sm: SymMap = goodObj;
			void [dm, sm];
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}
	{
		res := _check_single(`
			type DataMap = { [k: ` + "`data-${string}`" + `]: number };
			type BadObj = { "data-id": string; label: string };
			declare const badObj: BadObj;
			const dm: DataMap = badObj;
			void dm;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, !res.ok)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 1)
	}
}

@(test)
test_tuple_destructure_rest_and_stale_pointer_safety :: proc(t: ^testing.T) {
	// Positive: `[first, ...rest]` preserves tuple element types, yields mutable rest tuple even from readonly source,
	// handles trailing rest, and handles nested destructuring safely.
	{
		res := _check_single(`
			declare const tup: [string, number, boolean];
			const [first, ...rest] = tup;
			const f: string = first;
			const r0: number = rest[0];
			const r1: boolean = rest[1];

			// Destructured rest creates a fresh mutable tuple even from a readonly tuple!
			declare const roTup: readonly [string, number, boolean];
			const [, ...roRest] = roTup;
			const okMut: [number, boolean] = roRest;
			const rr0: number = roRest[0];

			declare const variadicTup: [string, ...number[]];
			const [head, ...tail] = variadicTup;
			const tailNums: number[] = tail;

			// Nested tuples force tuple-store allocations mid-destructure loop (exercises stale-pointer fix under ASan).
			declare const nested: [[number, string], [boolean, number], [string, boolean], [number, number]];
			const [[a0, a1], [b0, b1], [c0, c1], ...lastRest] = nested;
			void [f, r0, r1, okMut, rr0, head, tailNums, a0, a1, b0, b1, c0, c1, lastRest];
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}

	// Negative: wrong element type on sliced rest tuple & out-of-bounds destructure with `...rest` -> `[]`.
	{
		res := _check_single(`
			declare const tup: [string, number, boolean];
			const [, ...rest] = tup;
			const wrong: string = rest[0];

			declare const shortTup: [string, number];
			const [x0, x1, x2, ...emptyRest] = shortTup;
			const emptyCheck: [] = emptyRest;
			void [wrong, x0, x1, x2, emptyCheck];
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, !res.ok)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 1)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_INVALID_INDEX), 1)
	}
}

@(test)
test_intra_expression_pass1_preserves_literal :: proc(t: ^testing.T) {
	{
		res := _check_single(`
			declare function defineOpt<K extends string>(opt: { key: K; onChange: (x: K) => void }): K;
			const k: "theme" = defineOpt({
				key: "theme",
				onChange: (x) => {
					const exact: "theme" = x;
					void exact;
				},
			});
			void k;
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}

	// Negative: `x` is `"theme"`, NOT `string` or `"other"`.
	{
		res := _check_single(`
			declare function defineOpt<K extends string>(opt: { key: K; onChange: (x: K) => void }): K;
			defineOpt({
				key: "theme",
				onChange: (x) => {
					const wrong: "other" = x;
					void wrong;
				},
			});
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, !res.ok)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 1)
	}
}

@(test)
test_check_program_unlimited_diagnostics_parity :: proc(t: ^testing.T) {
	// Generate 150 distinct type errors (> default bag cap of 100) and verify `check_program` reports all 150.
	b, b_err := strings.builder_make(0, 4096, context.allocator)
	testing.expect_value(t, b_err, nil)
	defer strings.builder_destroy(&b)
	for i in 0 ..< 150 {
		fmt.sbprintf(&b, "const e%d: number = \"bad\";\n", i)
	}

	files := []program.Memory_File{{path = "/proj/many_errs.ts", content = strings.to_string(b)}}
	prog, _ := program.program_load_memory(files, []string{"/proj/many_errs.ts"}, program.default_load_config(), context.allocator)
	defer program.program_destroy(prog)
	testing.expect(t, prog != nil)

	diags: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&diags, diag.Bag_Options{unlimited = true}, context.allocator), .None)
	defer diag.bag_destroy(&diags)

	ok := check_program(prog, &diags, context.allocator)
	testing.expect(t, !ok)
	testing.expect_value(t, len(diags.items), 150)
}

@(test)
test_builtin_prelude_zero_node_modules_web_app_smoke :: proc(t: ^testing.T) {
	// Positive: comprehensive zero-node_modules web app exercising every new DOM & ES prelude addition.
	{
		res := _check_single(`
			// Generic querySelector / querySelectorAll + NodeListOf
			const root = document.querySelector<HTMLElement>("#app");
			const buttons: NodeListOf<HTMLElement> = document.querySelectorAll<HTMLElement>("button");
			buttons.forEach((btn, idx) => {
				btn.style.display = "flex";
				btn.style.opacity = "0.9";
				btn.style.setProperty("--idx", String(idx));
				const rect: DOMRect = btn.getBoundingClientRect();
				const area: number = rect.width * rect.height;
				void area;
			});
			if (root) {
				const child = root.querySelector<HTMLElement>(".item");
				const childAll: NodeListOf<HTMLElement> = root.querySelectorAll<HTMLElement>(".item");
				void [child, childAll];
			}
			const frag = new DocumentFragment();
			const fragEl = frag.querySelector<HTMLElement>("span");
			const fragList: NodeListOf<HTMLElement> = frag.querySelectorAll<HTMLElement>("span");

			// AbortController + AbortSignal + FormData + fetch
			const ctrl = new AbortController();
			ctrl.signal.throwIfAborted();
			const fd = new FormData();
			fd.append("name", "mimir");
			const got = fd.get("name");
			const reqPromise: Promise<Response> = fetch("/api/upload", {
				method: "POST",
				body: fd,
				signal: ctrl.signal,
			});
			ctrl.abort("cancelled");

			// CustomEvent<T>
			const ev = new CustomEvent<{ count: number }>("tick", { detail: { count: 7 }, bubbles: true });
			const count: number = ev.detail.count;

			// TemplateStringsArray
			function tag(strings: TemplateStringsArray, ...vals: number[]): string {
				return strings.raw[0] + vals.join(",");
			}
			const tagged: string = tag` + "`a=${1}b=${2}`" + `;

			// Global URI & Base64 helpers
			const enc1: string = encodeURIComponent("a b");
			const dec1: string = decodeURIComponent(enc1);
			const enc2: string = encodeURI("https://example.com/a b");
			const dec2: string = decodeURI(enc2);
			const b64: string = btoa("hello");
			const raw: string = atob(b64);

			// Array.prototype.flat (default, depth 0, depth 2, Infinity, recursive interface array) & reduceRight
			const flat0: number[][] = [[1, 2], [3, 4]].flat(0);
			const flat1: number[] = [[1, 2], [3, 4]].flat();
			const flat2: number[] = [[[1]]].flat(2);
			const flatInf = [[[1]]].flat(Infinity);
			interface NestedArr extends Array<number | NestedArr> {}
			declare const nestedArr: NestedArr;
			const flatNested1 = nestedArr.flat();
			const flatNestedInf = nestedArr.flat(Infinity);
			const revSum: number = [1, 2, 3].reduceRight((acc, x) => acc + x, 0);
			const revStr: string = ["a", "b"].reduceRight((acc, x) => acc + x);

			// String.prototype.replaceAll with replacer callback
			const replaced: string = "foo bar foo".replaceAll("foo", (m) => m.toUpperCase());

			void [fragEl, fragList, got, reqPromise, count, tagged, dec1, dec2, raw, flat0, flat1, flat2, flatInf, flatNested1, flatNestedInf, revSum, revStr, replaced];
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}

	// Recursive type alias `type Nested = number | Nested[]` with `.flat()` / `.flat(Infinity)` must terminate cleanly.
	{
		res := _check_single(`
			type Nested = number | Nested[];
			declare const n: Nested[];
			const f1 = n.flat();
			const fInf = n.flat(Infinity);
			void [f1, fInf];
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, res.checker != nil)
	}

	// Negative: strict typing catches mismatches on new prelude declarations (NOT `any`!).
	{
		res := _check_single(`
			const ev = new CustomEvent<{ count: number }>("tick", { detail: { count: 7 } });
			const badCount: string = ev.detail.count;
			const rect = document.body.getBoundingClientRect();
			const badW: string = rect.width;
			document.body.style.opacity = 123;
			const badBtoa: number = btoa("hi");
			const badFlat: string[] = [[1, 2]].flat();
			void [badCount, badW, badBtoa, badFlat];
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, !res.ok)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 5)
	}
}

@(test)
test_imported_and_qualified_value_only_type_ts2749 :: proc(t: ^testing.T) {
	mod_ts := `
		export const answer = 42;
		export function makeLabel(n: number): string { return String(n); }
		export class Box { value = 1; }
		export enum Color { Red, Blue }
		export interface Dual { x: number }
		export const Dual = { x: 1 };
	`

	// 1. Positive: imported dual value+type symbols (class, enum, merged interface+const) work in type position.
	{
		main_ts := `
			import { Box, Color, Dual } from "./mod";
			import * as ns from "./mod";
			const a: Box = new Box();
			const b: Color = Color.Red;
			const c: Dual = Dual;
			const d: ns.Box = new ns.Box();
			const e: ns.Dual = ns.Dual;
			void [a, b, c, d, e];
		`
		files := [?]program.Memory_File{
			{path = "/ts2749/mod.ts", content = mod_ts},
			{path = "/ts2749/main.ts", content = main_ts},
		}
		roots := [1]string{"/ts2749/main.ts"}
		res := check_memory_files(files[:], roots[:], program.default_load_config(), context.allocator)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}

	// 2. Negative: imported const, imported function, aliased import, and namespace-qualified value-only export
	//    used in type position MUST emit DIAG_T_VALUE_ONLY_TYPE (TS2749).
	{
		main_ts := `
			import { answer, makeLabel, makeLabel as lblFn } from "./mod";
			import * as ns from "./mod";
			const x: answer = 42;
			const y: makeLabel = "hi";
			const z: lblFn = "hi";
			const w: ns.makeLabel = "hi";
			void [x, y, z, w];
		`
		files := [?]program.Memory_File{
			{path = "/ts2749/mod.ts", content = mod_ts},
			{path = "/ts2749/bad.ts", content = main_ts},
		}
		roots := [1]string{"/ts2749/bad.ts"}
		res := check_memory_files(files[:], roots[:], program.default_load_config(), context.allocator)
		defer check_memory_result_destroy(&res)
		testing.expect(t, !res.ok)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_VALUE_ONLY_TYPE), 4)
	}

	// 3. Unresolved import from missing module must NOT emit a spurious cascading TS2749.
	{
		main_ts := `
			import { Ghost } from "./does-not-exist";
			const g: Ghost = 1;
			void g;
		`
		files := [1]program.Memory_File{{path = "/ts2749/missing.ts", content = main_ts}}
		roots := [1]string{"/ts2749/missing.ts"}
		res := check_memory_files(files[:], roots[:], program.default_load_config(), context.allocator)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_VALUE_ONLY_TYPE), 0)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_CANNOT_FIND_MODULE), 1)
	}
}

// =============================================================================
// Readonly Property Assignment in Class Constructor (T3139)
// =============================================================================

@(test)
test_readonly_property_assign_in_constructor :: proc(t: ^testing.T) {
	// 1. Positive: own `readonly` fields (public, private, #private, subclass extending Error)
	//    assigned via `this.<prop>` directly inside the declaring class `constructor` succeed with 0 errors.
	{
		res := _check_single(`
			export class QueryParseError extends Error {
				readonly pos: number;
				private readonly tokens: string[];
				readonly #secret: boolean;

				constructor(message: string, pos: number, tokens: string[]) {
					super(message);
					this.pos = pos;
					this.tokens = tokens;
					this.#secret = true;
				}

				inspect(): string {
					return this.tokens.join(",") + String(this.#secret);
				}
			}

			const Anon = class {
				readonly id: number;
				constructor(id: number) {
					this.id = id;
				}
			};
			void Anon;
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}

	// 2. Negative: assigning to `readonly` property on ANOTHER instance (`other.pos = 1`)
	//    inside the constructor STILL emits DIAG_T_READONLY_ASSIGN.
	{
		res := _check_single(`
			class Box {
				readonly pos: number;
				constructor(pos: number, other?: Box) {
					this.pos = pos;
					if (other) {
						other.pos = 1;
					}
				}
			}
			void Box;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_READONLY_ASSIGN), 1)
	}

	// 3. Negative: assigning inside a regular method, inside an arrow callback in the constructor,
	//    or inside a nested function expression in the constructor STILL emits DIAG_T_READONLY_ASSIGN.
	{
		res := _check_single(`
			class Parser {
				readonly pos: number;
				readonly #flag: boolean;
				constructor(pos: number) {
					this.pos = pos;
					this.#flag = false;
					const cb = () => {
						this.pos = 2;
					};
					const fn = function (this: Parser) {
						this.pos = 3;
					};
					void cb;
					void fn;
				}
				mutate() {
					this.pos = 4;
					this.#flag = true;
				}
			}
			void Parser;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_READONLY_ASSIGN), 4)
	}

	// 4. Negative: assigning to an INHERITED readonly property or a getter-only property
	//    inside a constructor STILL emits DIAG_T_READONLY_ASSIGN (TS2540).
	{
		res := _check_single(`
			class Base {
				readonly baseId: number;
				constructor(id: number) {
					this.baseId = id;
				}
			}
			class Derived extends Base {
				readonly ownId: number;
				get computed(): number {
					return this.ownId;
				}
				constructor(id: number) {
					super(id);
					this.ownId = id;
					this.baseId = 99;
					this.computed = 100;
				}
			}
			void Derived;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_READONLY_ASSIGN), 2)
	}
}

// =============================================================================
// Recursive Type Aliases & Circular Type Detection (T3157)
// =============================================================================

@(test)
test_recursive_type_aliases_and_circular_detection :: proc(t: ^testing.T) {
	// 1. Positive: recursive discriminated union with inline object members, JSON type,
	//    Record<string, Json>, recursive tuples, recursive function types, mutual recursion,
	//    and generic recursive aliases all compile with 0 errors and preserve full type checking.
	{
		res := _check_single(`
			export type QueryNode =
				| { kind: "literal"; value: number }
				| { kind: "binary"; op: "+" | "-"; left: QueryNode; right: QueryNode };

			function evalNode(n: QueryNode): number {
				if (n.kind === "literal") {
					return n.value;
				}
				return evalNode(n.left) + evalNode(n.right);
			}

			const q: QueryNode = {
				kind: "binary",
				op: "+",
				left: { kind: "literal", value: 1 },
				right: { kind: "literal", value: 2 },
			};
			const ans: number = evalNode(q);

			type Json = string | number | boolean | null | Json[] | { [k: string]: Json };
			const j: Json = { a: [1, "ok", true, null, { b: [2, 3] }] };

			type JsonRec = string | number | boolean | null | JsonRec[] | Record<string, JsonRec>;
			const jr: JsonRec = { nested: { list: [1, "x"] } };

			type NestedTuple = number | [NestedTuple, NestedTuple];
			const nt: NestedTuple = [1, [2, 3]];

			type RecFn = (x: RecFn) => RecFn;
			const rf: RecFn = (x) => x;

			type MutA = { b: MutB };
			type MutB = { a: MutA | null };
			const ma: MutA = { b: { a: null } };

			type Tree<T> = { value: T; children: Tree<T>[] };
			const tree: Tree<string> = { value: "root", children: [{ value: "leaf", children: [] }] };

			// Distinct structurally equivalent recursive array & tuple aliases must relate cleanly without looping.
			type JsonArrA = string | JsonArrA[];
			type JsonArrB = string | JsonArrB[];
			declare const ja: JsonArrA;
			const jb: JsonArrB = ja;

			type TupA = number | [TupA, TupA];
			type TupB = number | [TupB, TupB];
			declare const ta: TupA;
			const tb: TupB = ta;

			void [ans, j, jr, nt, rf, ma, tree, jb, tb];
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}

	// 2. Type errors inside recursive discriminated unions are still accurately caught.
	{
		res := _check_single(`
			type QueryNode =
				| { kind: "literal"; value: number }
				| { kind: "binary"; left: QueryNode; right: QueryNode };

			const bad: QueryNode = {
				kind: "binary",
				left: { kind: "literal", value: "not-a-number" },
				right: { kind: "literal", value: 2 },
			};
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, !res.ok)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_CIRCULAR_TYPE), 0)
		testing.expect(t, _count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE) >= 1)
	}

	// 3. Direct circular aliases STILL emit DIAG_T_CIRCULAR_TYPE (T3157) without infinite looping.
	{
		res := _check_single(`
			type Direct = Direct;
			declare const a: Direct;
			void a;
		`)
		defer check_memory_result_destroy(&res)
		_expect_code(t, &res, diag.DIAG_T_CIRCULAR_TYPE)
	}
	{
		res := _check_single(`
			type MutualA = MutualB;
			type MutualB = MutualA;
			declare const a: MutualA;
			void a;
		`)
		defer check_memory_result_destroy(&res)
		_expect_code(t, &res, diag.DIAG_T_CIRCULAR_TYPE)
	}
	{
		res := _check_single(`
			type UnionLoop = UnionLoop | string;
			declare const a: UnionLoop;
			void a;
		`)
		defer check_memory_result_destroy(&res)
		_expect_code(t, &res, diag.DIAG_T_CIRCULAR_TYPE)
	}
	{
		res := _check_single(`
			type Id<T> = T;
			type GenLoop = Id<GenLoop>;
			declare const a: GenLoop;
			void a;
		`)
		defer check_memory_result_destroy(&res)
		_expect_code(t, &res, diag.DIAG_T_CIRCULAR_TYPE)
	}
}

// =============================================================================
// DOM HTMLElementTagNameMap & Tag-Narrowed querySelector / createElement
// =============================================================================

@(test)
test_dom_query_selector_tag_name_map :: proc(t: ^testing.T) {
	res := _check_single(`
		const heading: HTMLHeadingElement | null = document.querySelector("h1");
		const dataVal: string | undefined = document.querySelector("h1")?.dataset.role;
		const inputEl: HTMLInputElement | null = document.querySelector("input");
		const val: string | undefined = inputEl?.value;
		const buttons: NodeListOf<HTMLButtonElement> = document.querySelectorAll("button");
		const created: HTMLInputElement = document.createElement("input");
		const checked: boolean = created.checked;
		const formEl: HTMLFormElement | null = created.closest("form");
		formEl?.submit();

		// Fallback selector & explicit generic override continue to work cleanly.
		const genericEl: Element | null = document.querySelector(".card");
		const typedEl: HTMLElement | null = document.querySelector<HTMLElement>("#app");
		declare const dynSelector: string;
		const dynEl: Element | null = document.querySelector(dynSelector);
		void [heading, dataVal, val, buttons, checked, genericEl, typedEl, dynEl];
	`)
	defer check_memory_result_destroy(&res)
	_expect_no_errors(t, &res)
}

// =============================================================================
// Scoped Single-File Typecheck with Project Ambient .d.ts (env.d.ts / global.d.ts)
// =============================================================================

@(test)
test_scoped_check_resolves_ambient_env_dts :: proc(t: ^testing.T) {
	files := [?]program.Memory_File{
		{
			path = "/proj/src/env.d.ts",
			content = `
				export {};
				declare global {
					type AppMode = "dev" | "prod";
					const __APP_MODE__: AppMode;
				}
				declare module "virtual:config" {
					export const apiBase: string;
				}
				declare module "*.svg" {
					const url: string;
					export default url;
				}
			`,
		},
		{
			path = "/proj/src/foo.ts",
			content = `
				import { apiBase } from "virtual:config";
				import logoUrl from "./logo.svg";

				export function describeApp(mode: AppMode = __APP_MODE__): string {
					return mode + ":" + apiBase + ":" + logoUrl;
				}
			`,
		},
		{
			path = "/proj/src/bad.ts",
			content = `
				import { apiBase } from "virtual:config";
				export const wrong: number = apiBase;
			`,
		},
	}

	// 1. Positive: checking ONLY `src/foo.ts` with `discover_ambient_dts = true` resolves
	//    ambient globals + ambient modules from `src/env.d.ts` with 0 errors (zero T3102 / T3116).
	{
		cfg := program.default_load_config()
		cfg.base_dir = "/proj"
		cfg.discover_ambient_dts = true
		roots := [1]string{"/proj/src/foo.ts"}
		res := check_memory_files(files[:], roots[:], cfg, context.allocator)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}

	// 2. Negative: real type mismatch against ambient module export is still caught accurately.
	{
		cfg := program.default_load_config()
		cfg.base_dir = "/proj"
		cfg.discover_ambient_dts = true
		roots := [1]string{"/proj/src/bad.ts"}
		res := check_memory_files(files[:], roots[:], cfg, context.allocator)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_CANNOT_FIND_MODULE), 0)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 1)
	}
}

// =============================================================================
// Recursive Type Instantiation, Alias Memoization & Coinductive Relation Guards
// =============================================================================

@(test)
test_recursive_plugin_option_and_generic_multi_branch_instantiation :: proc(t: ^testing.T) {
	// 1. Exact Vite 8 / Rolldown `PluginOption` pattern:
	//    Non-generic recursive union with 2 recursive Type_Reference branches (`Array<Self>` + `Promise<Self>`)
	//    instantiated through mapped utility types (`Omit<RolldownOptions, ...>`, `Partial<...>`).
	//    Previously hung indefinitely (`2^50` calls in `instantiate_type` -> `_instantiate_object_type`).
	{
		res := _check_single(`
			interface Plugin { name: string; enforce?: "pre" | "post"; }
			type Thenable<T> = T | Promise<T>;
			type FalsyPlugin = false | null | undefined;
			type PluginOption = Thenable<Plugin | { name: string } | FalsyPlugin | PluginOption[]>;
			interface RolldownOptions {
				input?: string;
				plugins?: PluginOption;
				treeshake?: boolean;
			}
			interface UserConfig {
				plugins?: PluginOption[];
				build?: {
					rolldownOptions?: Omit<RolldownOptions, "input">;
					rollupOptions?: Partial<RolldownOptions>;
				};
			}
			declare function defineConfig(config: UserConfig): UserConfig;
			declare function svelte(): Plugin[];

			const cfg = defineConfig({
				plugins: [svelte(), false, null, Promise.resolve({ name: "inline" })],
				build: {
					rolldownOptions: { plugins: [{ name: "a" }, [svelte()]], treeshake: true },
				},
			});
			void cfg;
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}

	// 2. Negative check on Vite `PluginOption` pattern: invalid plugin shape is still rejected.
	{
		res := _check_single(`
			interface Plugin { name: string; }
			type Thenable<T> = T | Promise<T>;
			type PluginOption = Thenable<Plugin | false | PluginOption[]>;
			const bad: PluginOption = 123;
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 1)
	}

	// 3. Generic multi-branch recursive aliases (`Array<Self>` + `Promise<Self>` + recursive Tuple):
	//    `could_contain_type_variables` is TRUE here, exercising lazy deferred shell cycle breaking
	//    and `(type_id, mapper_id)` memoization in `instantiate_type`.
	{
		res := _check_single(`
			type Nested<T> = T | Nested<T>[] | Promise<Nested<T>>;
			type BinTree<T> = T | [BinTree<T>, BinTree<T>];

			const n1: Nested<number> = [1, [2, Promise.resolve([3, 4])]];
			const t1: BinTree<string> = ["a", ["b", ["c", "d"]]];
			void [n1, t1];
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}

	// 4. Negative check on generic multi-branch recursive alias instantiation.
	{
		res := _check_single(`
			type Nested<T> = T | Nested<T>[] | Promise<Nested<T>>;
			type BinTree<T> = T | [BinTree<T>, BinTree<T>];

			const badN: Nested<number> = ["wrong"];
			const badT: BinTree<number> = [1, ["wrong", 2]];
			void [badN, badT];
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 2)
	}
}

@(test)
test_cyclic_mapped_conditional_alias_and_covariant_recursive_relation :: proc(t: ^testing.T) {
	// 1. Vitest / Chai `VitestAssertion<A, R, T>` pattern:
	//    Mutually recursive mapped+conditional generic alias traversing cyclic interfaces (`ChainA <-> ChainB <-> ChainC`).
	//    Exercises `Alias_Inst_Cache`, `active_alias_insts`, and conditional branch beta-reduction.
	{
		res := _check_single(`
			interface ChainA {
				readonly b: ChainB;
				readonly c: ChainC;
				readonly self: ChainA;
				check(v: number): ChainA;
			}
			interface ChainB {
				readonly c: ChainC;
				readonly a: ChainA;
				readonly b: ChainB;
				equal(v: unknown): void;
			}
			interface ChainC {
				readonly b: ChainB;
				readonly a: ChainA;
				include(v: string): void;
			}
			interface OutBase<R = void, T = unknown> {
				toEqual(expected: T): R;
			}
			type WrapChain<A, R, T = unknown> = {
				[K in keyof A]: A[K] extends ChainA
					? OutBase<R, T>
					: A[K] extends (...args: any[]) => any
						? A[K]
						: WrapChain<A[K], R, T>;
			} & ((msg: string) => OutBase<R, T>);

			declare function expectVal<T>(v: T): WrapChain<ChainA, void, T> & OutBase<void, T>;

			const r1 = expectVal([1, 2, 3]);
			r1.toEqual([1, 2, 3]);
			r1.b.c.b.equal(1);
			r1.c.b.c.include("hi");
			r1("ok").toEqual([4]);
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}

	// 2. Coinductive relation between two distinct covariant recursive generic references
	//    (`Promise<Self>` + `Array<Self>`): exercises cycle stack in `_relate_same_target_via_variance`.
	{
		res := _check_single(`
			type NarrowRec = string | NarrowRec[] | Promise<NarrowRec>;
			type WideRec = string | number | WideRec[] | Promise<WideRec>;

			declare const narrow: NarrowRec;
			declare const wide: WideRec;

			const ok: WideRec = narrow;
			const bad: NarrowRec = wide;
			void [ok, bad];
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 1)
	}
}

// =============================================================================
// Conformance: Generators, Async Return, Overloads, Mixins, Enums, Extends, Super, Strict Flags
// =============================================================================

@(test)
test_generator_treturn_and_async_promise_and_overloads :: proc(t: ^testing.T) {
	// 1. Generator & AsyncGenerator unwrap TReturn (2nd type arg).
	{
		res := _check_single(`
			export function* counter(): Generator<number, string, boolean> {
				const reset = yield 1;
				yield reset ? 0 : 2;
				return "done";
			}
			export async function* stream(): AsyncGenerator<string, number, void> {
				yield await Promise.resolve("a");
				return 2;
			}
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}
	{
		res := _check_single(`
			export function* badGen(): Generator<number, string, void> {
				yield 1;
				return 999;
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 1)
	}

	// 2. TS1064: async non-generator function with non-Promise return annotation.
	{
		res := _check_single(`
			export async function fetchCount(): number {
				return 42;
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_ASYNC_RETURN_NOT_PROMISE), 1)
	}

	// 3. TS2394: function overload compatibility against implementation signature.
	{
		res := _check_single(`
			function parse(input: string): number;
			function parse(input: number): string;
			function parse(input: string | number): number | string {
				return typeof input === "string" ? input.length : input.toFixed();
			}
			export const a: number = parse("abc");
			export const b: string = parse(123);
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}
	{
		res := _check_single(`
			export function convert(x: string): number;
			export function convert(x: boolean): number;
			export function convert(x: string): number {
				return x.length;
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_OVERLOAD_INCOMPATIBLE), 1)
	}
}

@(test)
test_generic_mixin_enum_reverse_extends_compat_and_super :: proc(t: ^testing.T) {
	// 1. Generic class mixin (`class extends Base`) preserves base & mixin members and rejects missing ones.
	{
		res := _check_single(`
			type Ctor<T = {}> = new (...args: any[]) => T;
			function Timestamped<TBase extends Ctor>(Base: TBase) {
				return class extends Base {
					timestamp = 12345;
					getAge(now: number) { return now - this.timestamp; }
				};
			}
			class User { constructor(public name: string) {} }
			const TimedUser = Timestamped(User);
			const u = new TimedUser("Ada");
			export const summary: string = u.name + ":" + u.getAge(20000);
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}
	{
		res := _check_single(`
			type Ctor<T = {}> = new (...args: any[]) => T;
			function Tagged<TBase extends Ctor>(Base: TBase) {
				return class extends Base { tag = "v1"; };
			}
			class User { constructor(public name: string) {} }
			const TaggedUser = Tagged(User);
			const u = new TaggedUser("Ada");
			export const bad = u.missingProp;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_PROPERTY_NOT_EXIST), 1)
	}

	// 2. Numeric enum reverse mapping works; const enum and string enum reject reverse indexing.
	{
		res := _check_single(`
			enum Dir { Up = 1, Down, Left, Right }
			export const name: string = Dir[Dir.Up];
			export const val: Dir = Dir.Down;
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}
	{
		res := _check_single(`
			const enum CDir { Up = 1, Down = 2 }
			const d: CDir = CDir.Up;
			export const bad1 = CDir[d];
			enum Color { Red = "RED", Blue = "BLUE" }
			const c: Color = Color.Red;
			export const bad2 = Color[c];
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_INVALID_INDEX), 2)
	}

	// 3. Class & interface `extends` incompatible member override checks (TS2416 / TS2430).
	{
		res := _check_single(`
			class Base { compute(x: number): string { return x.toFixed(); } }
			export class Derived extends Base { compute(x: number): number { return x * 2; } }
			interface IBase { id: string; }
			export interface IBad extends IBase { id: number; }
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_CLASS_IMPLEMENTS), 2)
	}

	// 4. Derived class constructors require `super()` and forbid `this` before `super()` (TS2377 / TS17009).
	{
		res := _check_single(`
			class Base { constructor(public x: number) {} }
			export class MissingSuper extends Base {
				constructor() { const y = 1; void y; }
			}
			export class ThisBeforeSuper extends Base {
				y: number;
				constructor() {
					this.y = 1;
					super(this.y);
				}
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_SUPER_CALL_REQUIRED), 2)
	}
	{
		res := _check_single(`
			class Base { constructor(public x: number) {} }
			export class ValidDerived extends Base {
				y: number;
				constructor() {
					const fn = () => this.y;
					void fn;
					super(1);
					this.y = 2;
				}
			}
			export class ObjReturn extends Base {
				constructor() { return { x: 1 }; }
			}
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}
}

@(test)
test_strict_flags_returns_fallthrough_verbatim_isolated_erasable :: proc(t: ^testing.T) {
	// 1. `noImplicitReturns` catches fallthrough in `string | undefined` while skipping `: any` / `: void` / `: undefined`.
	{
		cfg := program.default_load_config()
		cfg.options.no_implicit_returns = true
		files := [1]program.Memory_File{{
			path = "/proj/index.ts",
			content = `
				export function classify(n: number): string | undefined {
					if (n > 0) { return "pos"; }
				}
				export default function AstroLike(_props: { x: number }): any {}
				export function okVoid(n: number): void { if (n > 0) return; }
			`,
		}}
		roots := [1]string{"/proj/index.ts"}
		res := check_memory_files(files[:], roots[:], cfg, context.allocator)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_RETURN_MISSING), 1)
	}

	// 2. `noFallthroughCasesInSwitch` flags non-empty fallthrough, allows empty grouped cases.
	{
		cfg := program.default_load_config()
		cfg.options.no_fallthrough_cases_in_switch = true
		files := [1]program.Memory_File{{
			path = "/proj/index.ts",
			content = `
				export function badSwitch(n: number): string {
					let out = "";
					switch (n) {
						case 1:
							out = "one";
						case 2:
							out = "two";
							break;
						default:
							out = "other";
					}
					return out;
				}
				export function okSwitch(day: number): boolean {
					switch (day) {
						case 0:
						case 6:
							return true;
						default:
							return false;
					}
				}
			`,
		}}
		roots := [1]string{"/proj/index.ts"}
		res := check_memory_files(files[:], roots[:], cfg, context.allocator)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_FALLTHROUGH_CASE), 1)
	}

	// 3. `verbatimModuleSyntax` & `isolatedModules`: flag value-side type-only imports & re-exports.
	{
		cfg := program.default_load_config()
		cfg.options.verbatim_module_syntax = true
		cfg.options.isolated_modules = true
		files := [2]program.Memory_File{
			{path = "/proj/types.ts", content = "export interface User { id: string; }\nexport class Account {}\n"},
			{path = "/proj/index.ts", content = "import { User, Account } from './types';\nexport { User } from './types';\nexport const a = new Account();\nexport const u: User = { id: '1' };\n"},
		}
		roots := [1]string{"/proj/index.ts"}
		res := check_memory_files(files[:], roots[:], cfg, context.allocator)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_VERBATIM_TYPE_IMPORT), 2)
	}

	// 4. `erasableSyntaxOnly`: reject runtime enum, param property, runtime namespace; allow type-only namespace & `__mimir_sc*`.
	{
		cfg := program.default_load_config()
		cfg.options.erasable_syntax_only = true
		files := [1]program.Memory_File{{
			path = "/proj/index.ts",
			content = `
				export enum Mode { Fast, Safe }
				export class Box { constructor(public value: number) {} }
				namespace RuntimeNs { export const x = 1; }
				namespace TypeOnlyNs { export interface T { a: number; } }
				namespace __mimir_sc0 { const x = 1; void x; }
				void RuntimeNs;
				export type Ok = TypeOnlyNs.T;
			`,
		}}
		roots := [1]string{"/proj/index.ts"}
		res := check_memory_files(files[:], roots[:], cfg, context.allocator)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_NON_ERASABLE_SYNTAX), 3)
	}
}

// =============================================================================
// Prod Findings 2, 3, 4 Regression Tests
// =============================================================================

@(test)
test_prod_finding_2_generic_type_param_spread :: proc(t: ^testing.T) {
	// Positive: generic type parameters constrained to readonly arrays, arrays, tuples, and Iterables.
	{
		res := _check_single(`
			export function concatTuples<T extends readonly unknown[], U extends readonly unknown[]>(
				a: T,
				b: U,
			): [...T, ...U] {
				return [...a, ...b];
			}

			export function concatTuplesNoCtx<T extends readonly unknown[], U extends readonly unknown[]>(
				a: T,
				b: U,
			) {
				return [...a, ...b];
			}

			export function cloneStrings<T extends string[]>(a: T): string[] {
				return [...a];
			}

			export function collectIterable<T extends Iterable<number>>(a: T): number[] {
				return [...a];
			}

			export function joinIterable<T extends Iterable<string>>(a: T): string {
				let out = "";
				for (const s of a) {
					out += s.toUpperCase();
				}
				return out;
			}

			const merged = concatTuples([1, "a"] as const, [true] as const);
			const x: 1 = merged[0];
			const y: "a" = merged[1];
			const z: true = merged[2];
			void [x, y, z];
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}

	// Negative: unconstrained generic type parameter MUST still emit DIAG_T_NOT_ITERABLE (E[T3159]).
	{
		res := _check_single(`
			function bad<T>(a: T) {
				return [...a];
			}
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_expect_code(t, &res, diag.DIAG_T_NOT_ITERABLE)
	}

	// Negative: non-iterable constrained generic type parameter MUST still emit DIAG_T_NOT_ITERABLE.
	{
		res := _check_single(`
			function badNum<T extends number>(a: T) {
				return [...a];
			}
			void badNum;
		`)
		defer check_memory_result_destroy(&res)
		_expect_code(t, &res, diag.DIAG_T_NOT_ITERABLE)
	}
}

@(test)
test_prod_finding_3_cfa_narrowed_equality_comparability :: proc(t: ^testing.T) {
	// Positive: CFA-narrowed union `let` variables remain comparable against their declared union members.
	{
		res := _check_single(`
			function demo(): string {
				let x: string | null = "hello";
				if (x !== null) {
					return x.toUpperCase();
				}
				return "";
			}

			function demoReversed(): string {
				let x: string | null = "hello";
				if (null !== x) {
					return x.toUpperCase();
				}
				return "";
			}

			function demoStatus(flag: boolean): number {
				let status: "a" | "b" = "a";
				if (flag) {
					status = "b";
				}
				if (status === "b") {
					return 1;
				}
				switch (status) {
					case "b":
						return 2;
					case "a":
						return 0;
				}
			}

			void [demo, demoReversed, demoStatus];
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}

	// Negative 1: `const s: string = "a"; s === 123` MUST still fail E[T3141].
	{
		res := _check_single(`
			const s: string = "a";
			const b = s === 123;
			void b;
		`)
		defer check_memory_result_destroy(&res)
		_expect_code(t, &res, diag.DIAG_T_INVALID_OPERATOR)
	}

	// Positive 2 (TS/tsgo parity): `let x: string = "hi"; x === null` is always allowed (no TS2367 vs bare null/undefined).
	{
		res := _check_single(`
			let x: string = "hi";
			const b = x === null;
			void b;
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}

	// Negative 2: `let x: string = "hi"; x === (123 as number | null)` MUST still fail E[T3141].
	{
		res := _check_single(`
			let x: string = "hi";
			const y: number | null = 123;
			const b = x === y;
			void b;
		`)
		defer check_memory_result_destroy(&res)
		_expect_code(t, &res, diag.DIAG_T_INVALID_OPERATOR)
	}

	// Negative 3: `let status: "a" | "b" = "a"; status === "c"` MUST still fail E[T3141].
	{
		res := _check_single(`
			let status: "a" | "b" = "a";
			const b = status === "c";
			void b;
		`)
		defer check_memory_result_destroy(&res)
		_expect_code(t, &res, diag.DIAG_T_INVALID_OPERATOR)
	}
}

@(test)
test_prod_finding_4_string_enum_diagnostic_formatting :: proc(t: ^testing.T) {
	// Positive: nominal enum members and nullable enum unions work cleanly.
	{
		res := _check_single(`
			enum Color { Red = "red", Blue = "blue" }
			const c1: Color = Color.Red;
			const c2: Color | undefined = undefined;
			const c3: Color | undefined = Color.Blue;
			void [c1, c2, c3];
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}

	// Negative: string-enum error diagnostics print `Color`, `Color | undefined`, and `Color.Red`
	// instead of expanding confusing `"blue" | "red"` string literals!
	{
		res := _check_single(`
			enum Color { Red = "red", Blue = "blue" }
			const c1: Color = "red";
			const c2: Color | undefined = "red";
			const c3: Color.Red = "red";
			const c4: Color.Red | undefined = "red";
			void [c1, c2, c3, c4];
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 4)
		saw_color, saw_color_undef, saw_member, saw_member_undef := false, false, false, false
		for d in res.diags.items {
			if d.code != diag.DIAG_T_TYPE_NOT_ASSIGNABLE {
				continue
			}
			testing.expect_value(t, d.found, "\"red\"")
			switch d.expected {
			case "Color":
				saw_color = true
			case "Color | undefined":
				saw_color_undef = true
			case "Color.Red":
				saw_member = true
			case "Color.Red | undefined":
				saw_member_undef = true
			}
		}
		testing.expect(t, saw_color, "expected Color in enum mismatch diagnostic")
		testing.expect(t, saw_color_undef, "expected Color | undefined in nullable enum mismatch diagnostic")
		testing.expect(t, saw_member, "expected Color.Red in enum member mismatch diagnostic")
		testing.expect(t, saw_member_undef, "expected Color.Red | undefined in partial enum union mismatch diagnostic")
	}
}

@(test)
test_void_truthiness_and_optional_before_required :: proc(t: ^testing.T) {
	// 1. Testing void expression for truthiness in if/while/do-while/for emits DIAG_T_INVALID_OPERATOR (TS1345).
	{
		res := _check_single(`
			declare function notify(): void;
			export function run(): number {
				if (notify()) { return 1; }
				while (notify()) { break; }
				do { break; } while (notify());
				for (; notify(); ) { break; }
				return 0;
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_INVALID_OPERATOR), 4)
	}

	// 2. Non-void boolean / union truthiness tests remain valid.
	{
		res := _check_single(`
			declare function maybe(): string | undefined;
			export function run(): number {
				if (maybe()) { return 1; }
				return 0;
			}
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}

	// 3. Required parameter after optional parameter emits TS1016 (DIAG_T_INVALID_OPTIONAL_OR_DEFINITE).
	{
		res := _check_single(`
			export function bad(a?: number, b: string) {
				return String(a) + b;
			}
		`)
		defer check_memory_result_destroy(&res)
		_expect_code(t, &res, diag.DIAG_T_INVALID_OPTIONAL_OR_DEFINITE)
	}

	// 4. Default initializer or rest parameter after optional parameter is allowed.
	{
		res := _check_single(`
			export function ok1(a?: number, b = 1, ...rest: string[]) {
				return String(a) + String(b) + String(rest.length);
			}
			export function ok2(a = 1, b: string) {
				return String(a) + b;
			}
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}
}

@(test)
test_checkjs_jsdoc_typedef_template_and_type :: proc(t: ^testing.T) {
	cfg := program.default_load_config()
	cfg.options.allow_js = true
	cfg.options.check_js = true

	// 1. @typedef inline object + @typedef/@property + @param + @returns.
	{
		files := [1]program.Memory_File{{
			path = "/app/index.js",
			content = `/**
 * @typedef {{ id: number, name: string }} User
 */

/**
 * @typedef {Object} Profile
 * @property {string} bio
 * @property {number} [age]
 */

/**
 * @param {User} u
 * @param {Profile} p
 * @returns {string}
 */
export function formatUser(u, p) {
  return String(u.id) + ':' + u.name.toUpperCase() + ':' + p.bio;
}

export const out = formatUser({ id: 1, name: 'ada' }, { bio: 'eng' });
`,
		}}
		roots := [1]string{"/app/index.js"}
		res := check_memory_files(files[:], roots[:], cfg)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}

	// 2. @template T generic function + @type {number[]}.
	{
		files := [1]program.Memory_File{{
			path = "/app/index.js",
			content = `/**
 * @template T
 * @param {T} val
 * @returns {T[]}
 */
export function wrap(val) {
  return [val];
}
/** @type {number[]} */
export const xs = wrap(10);
`,
		}}
		roots := [1]string{"/app/index.js"}
		res := check_memory_files(files[:], roots[:], cfg)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}

	// 3. @type {number} mismatch emits DIAG_T_TYPE_NOT_ASSIGNABLE.
	{
		files := [1]program.Memory_File{{
			path = "/app/index.js",
			content = `/** @type {number} */
export const count = 'forty-two';
`,
		}}
		roots := [1]string{"/app/index.js"}
		res := check_memory_files(files[:], roots[:], cfg)
		defer check_memory_result_destroy(&res)
		_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}

@(test)
test_strict_flags_unused_and_unreachable_and_using_disposable :: proc(t: ^testing.T) {
	// 1. noUnusedLocals catches unused local variable, ignores `_` prefix and exported bindings.
	{
		cfg := program.default_load_config()
		cfg.options.no_unused_locals = true
		res := _check_single(`
			export const exported = 1;
			export function run(): number {
				const _ignored = 0;
				const unused = 123;
				const { omitted, ...kept } = { omitted: 1, a: 2 };
				void kept;
				return 1;
			}
		`, cfg)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_UNUSED_BINDING), 1)
	}

	// 2. noUnusedParameters catches unused param, ignores `_` prefix, `this`, overload/declare/abstract, ctor param props.
	{
		cfg := program.default_load_config()
		cfg.options.no_unused_parameters = true
		res := _check_single(`
			declare function ext(unusedOk: number): void;
			export class C {
				constructor(public keptProp: number) {}
				method(this: C, _ignored: string, used: number): number {
					return used + this.keptProp;
				}
			}
			export function run(ignored: string, used: number): number {
				return used * 2;
			}
			void ext;
		`, cfg)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_UNUSED_BINDING), 1)
	}

	// 3. allowUnreachableCode: false catches dead code after return, allows hoisted function declaration.
	{
		cfg := program.default_load_config()
		cfg.options.allow_unreachable_code = false
		res := _check_single(`
			export function run(): number {
				return 1;
				const dead = 2;
				return dead;
			}
			export function hoistedOk(): number {
				return helper();
				function helper() { return 42; }
			}
		`, cfg)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_UNREACHABLE_CODE), 1)
	}

	// 4. `using` rejects non-disposable and AsyncDisposable-only; accepts Disposable | null and `await using` accepts AsyncDisposable.
	{
		res := _check_single(`
			export function bad(): void {
				using x = { close() {} };
				void x;
			}
		`)
		defer check_memory_result_destroy(&res)
		_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
	{
		res := _check_single(`
			declare function openAsync(): AsyncDisposable;
			export function bad(): void {
				using conn = openAsync();
				void conn;
			}
		`)
		defer check_memory_result_destroy(&res)
		_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
	{
		res := _check_single(`
			declare function openSync(): Disposable | null;
			declare function openAsync(): AsyncDisposable;
			export async function ok(): Promise<void> {
				using a = openSync();
				await using b = openAsync();
				await using c = openSync();
				void [a, b, c];
			}
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}
}

@(test)
test_unused_locals_ambient_namespace_and_reexport_mask :: proc(t: ^testing.T) {
	cfg := program.default_load_config()
	cfg.options.no_unused_locals = true

	// 1. Declarations inside `declare namespace` / `declare module` must not trigger `noUnusedLocals`.
	{
		res := _check_single(`
			declare namespace MyLib {
				const version: string;
				function init(): void;
			}
			declare module "ext-mod" {
				const token: number;
			}
			export {};
		`, cfg)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}

	// 2. Re-exporting `export { foo } from './other'` must NOT mask an unrelated unused local `const foo`.
	{
		files := [2]program.Memory_File{
			{path = "/app/other.ts", content = `export const foo = 42;`},
			{path = "/app/main.ts", content = `const foo = 1; export { foo } from "./other";`},
		}
		roots := [1]string{"/app/main.ts"}
		res := check_memory_files(files[:], roots[:], cfg)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_UNUSED_BINDING), 1)
	}
}

@(test)
test_oss_namespace_import_star_exports :: proc(t: ^testing.T) {
	// 1. Zod-style multi-hop `export *` barrel accessed via `import * as core` in BOTH type and value positions.
	{
		files := [5]program.Memory_File{
			{
				path = "/app/core/schemas.ts",
				content = `
					export interface $ZodStringInternals<T = unknown> { output: T; }
					export interface $ZodStringParams { error?: string; }
					export function _coercedString<T>(ctor: new () => T, params?: string | $ZodStringParams): T {
						void params;
						return new ctor();
					}
				`,
			},
			{
				path = "/app/core/mid.ts",
				content = `export * from "./schemas.js";`,
			},
			{
				path = "/app/core/index.ts",
				content = `
					export * from "./mid.js";
					export * as util from "./util.js";
				`,
			},
			{
				path = "/app/core/util.ts",
				content = `
					export type UtilityFlag = "on" | "off";
					export const FLAG: UtilityFlag = "on";
				`,
			},
			{
				path = "/app/classic/coerce.ts",
				content = `
					import * as core from "../core/index.js";

					export interface BaseString<I> { internals: I; }
					export interface ZodCoercedString<T = unknown> extends BaseString<core.$ZodStringInternals<T>> {}
					export class ZodString { internals: core.$ZodStringInternals<string> = { output: "" }; }

					export function string(params?: string | core.$ZodStringParams): ZodCoercedString<string> {
						const flag: core.util.UtilityFlag = core.util.FLAG;
						void flag;
						return core._coercedString(ZodString, params);
					}
				`,
			},
		}
		roots := [1]string{"/app/classic/coerce.ts"}
		res := check_memory_files(files[:], roots[:])
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}

	// 2. `export type *` exposes types via `ns.Type`, but NOT values via `ns.Value`.
	{
		files := [3]program.Memory_File{
			{path = "/app/a.ts", content = `export class Box { v = 1; }`},
			{path = "/app/barrel.ts", content = `export type * from "./a";`},
			{
				path = "/app/main.ts",
				content = `
					import * as ns from "./barrel";
					export type OkBox = ns.Box;
					export const bad = new ns.Box();
				`,
			},
		}
		roots := [1]string{"/app/main.ts"}
		res := check_memory_files(files[:], roots[:])
		defer check_memory_result_destroy(&res)
		_expect_code(t, &res, diag.DIAG_T_PROPERTY_NOT_EXIST)
	}

	// 3. `export *` must NOT leak exported names into the barrel file's own lexical scope.
	{
		files := [2]program.Memory_File{
			{path = "/app/a.ts", content = `export const secretVal = 123;`},
			{path = "/app/barrel.ts", content = `export * from "./a"; export const bad = secretVal;`},
		}
		roots := [1]string{"/app/barrel.ts"}
		res := check_memory_files(files[:], roots[:])
		defer check_memory_result_destroy(&res)
		_expect_code(t, &res, diag.DIAG_T_CANNOT_FIND_NAME)
	}
}

@(test)
test_oss_ts_comment_directives :: proc(t: ^testing.T) {
	// 1. `// @ts-ignore` and `// @ts-expect-error` suppress errors on the following line (incl. multi-comment gap & block comment).
	{
		res := _check_single(`
			const pathInput: unknown = {};
			const key = "a";
			// @ts-expect-error
			const pathValue: unknown = pathInput[key];
			// @ts-ignore TS2322
			const ignored: number = "not a number";
			/* @ts-expect-error block directive */
			const blockIgnored: string = 123;
			// @ts-expect-error with intervening comment
			// extra comment line
			const gapIgnored: boolean = "nope";
			void [pathValue, ignored, blockIgnored, gapIgnored];
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}

	// 2. Unused `// @ts-expect-error` emits an error diagnostic (`unused_ts_expect_error`).
	{
		res := _check_single(`
			// @ts-expect-error
			const ok: number = 42;
			void ok;
		`)
		defer check_memory_result_destroy(&res)
		_expect_code(t, &res, diag.DIAG_T_INVALID_ASSERTION)
		found_tag := false
		for d in res.diags.items {
			if d.tag == "unused_ts_expect_error" {
				found_tag = true
			}
		}
		testing.expect(t, found_tag, "expected unused_ts_expect_error diagnostic")
	}

	// 3. Unused `// @ts-ignore` does NOT emit an error.
	{
		res := _check_single(`
			// @ts-ignore
			const ok: number = 42;
			void ok;
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}

	// 4. `// @ts-nocheck` suppresses all typechecker diagnostics in the file.
	{
		res := _check_single(`
			// @ts-nocheck
			const a: number = "bad";
			const b: string = 123;
			void [a, b];
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}

	// 5. `// @ts-nocheck` overridden by subsequent `// @ts-check` still checks the file!
	{
		res := _check_single(`
			// @ts-nocheck
			// @ts-check
			const a: number = "bad";
			void a;
		`)
		defer check_memory_result_destroy(&res)
		_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}

	// 6. Directives inside string literals MUST NOT be treated as real directives.
	{
		res := _check_single(`
			const fake = "// @ts-expect-error";
			const fake2 = "// @ts-nocheck";
			const real: number = 1;
			void [fake, fake2, real];
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}
}

@(test)
test_oss_self_referential_classes_closures_and_subclass_this :: proc(t: ^testing.T) {
	// 1. ZodError pattern: `static create = () => new ZodError(...)`, recursive closure `processError`,
	//    and unannotated `toString()` accessing forward `get message()` / inherited `Error.message` via `this`!
	{
		res := _check_single(`
			interface Issue {
				code: string;
				message: string;
				unionErrors?: ZodError[];
			}

			export class ZodError<T = any> extends Error {
				issues: Issue[] = [];
				_marker?: T;

				constructor(issues: Issue[]) {
					super();
					this.issues = issues;
				}

				format(): string[] {
					const out: string[] = [];
					const processError = (error: ZodError) => {
						for (const issue of error.issues) {
							if (issue.unionErrors) {
								issue.unionErrors.map(processError);
							} else {
								out.push(issue.message);
							}
						}
					};
					processError(this);
					return out;
				}

				static create = (issues: Issue[]) => {
					const error = new ZodError(issues);
					return error;
				};

				toString() {
					return this.message;
				}

				override get message() {
					return this.issues.map((i) => i.message).join(",");
				}
			}

			export const err = ZodError.create([{ code: "custom", message: "boom" }]);
			export const text: string = err.toString();
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_CIRCULAR_TYPE), 0)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_PROPERTY_NOT_EXIST), 0)
		_expect_no_errors(t, &res)
	}

	// 2. ZodType / ZodString pattern: generic base class whose methods reference a subclass (`ZodOptional`)
	//    AND subclass unannotated methods accessing inherited `this._def` and `this.refinement(...)`!
	{
		res := _check_single(`
			interface Def { checks: string[]; }
			interface StrDef extends Def { coerce: boolean; }

			export abstract class ZodType<Output = any, D extends Def = Def> {
				readonly _def!: D;
				readonly _output!: Output;

				constructor(def: D) {
					this._def = def;
				}

				optional(): ZodOptional<this> {
					return new ZodOptional({ checks: [], inner: this });
				}

				refinement(check: (data: Output) => boolean): this {
					void check;
					return this;
				}
			}

			export class ZodOptional<T extends ZodType> extends ZodType<T["_output"] | undefined, Def & { inner: T }> {
				unwrap(): T {
					return this._def.inner;
				}
			}

			export class ZodString extends ZodType<string, StrDef> {
				protected _regex(re: RegExp) {
					return this.refinement((data) => re.test(data));
				}

				_addCheck(check: string) {
					return new ZodString({
						...this._def,
						checks: [...this._def.checks, check],
					});
				}

				email() {
					return this._addCheck("email");
				}
			}

			export const s = new ZodString({ checks: [], coerce: false }).email().optional().unwrap();
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_CIRCULAR_TYPE), 0)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_PROPERTY_NOT_EXIST), 0)
		_expect_no_errors(t, &res)
	}

	// 3. Direct recursive function declaration & self-referencing callback variable do NOT emit T3157.
	{
		res := _check_single(`
			function countdown(n: number) {
				if (n <= 0) return 0;
				return countdown(n - 1);
			}
			const makeSelf = (cb: () => unknown) => ({ run: cb });
			const selfRef = makeSelf(() => selfRef);
			void [countdown(3), selfRef];
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_CIRCULAR_TYPE), 0)
		_expect_no_errors(t, &res)
	}
}

@(test)
test_interface_extends_mapped_omit_pick_and_intersection :: proc(t: ^testing.T) {
	// 1. Concrete `extends Omit<Base, K>`, `Pick<Base, K>`, `Partial<Base>`, `Readonly<Base>`, and `A & B`.
	{
		res := _check_single(`
			interface Base {
				readonly kind: "base";
				name: string;
				count: number;
				flag: boolean;
			}

			interface DerivedOmit extends Omit<Base, "count" | "flag"> {
				count: string;
				flag: "yes" | "no";
			}

			interface DerivedPick extends Pick<Base, "kind" | "name"> {
				extra: number;
			}

			interface DerivedPartial extends Partial<Base> {}
			interface DerivedReadonly extends Readonly<Base> {}

			type Pair<T> = { left: T } & { right: string };
			interface DerivedPair<T> extends Pair<T> {
				tag: boolean;
			}

			declare const o: DerivedOmit;
			const okKind: "base" = o.kind;
			const okName: string = o.name;
			const okCount: string = o.count;
			const okFlag: "yes" | "no" = o.flag;

			declare const p: DerivedPick;
			const pKind: "base" = p.kind;
			const pName: string = p.name;
			const pExtra: number = p.extra;

			const part: DerivedPartial = {};
			const pair: DerivedPair<number> = { left: 1, right: "hi", tag: true };
			declare const ro: DerivedReadonly;
			const roName: string = ro.name;
			void [okKind, okName, okCount, okFlag, pKind, pName, pExtra, part, pair, roName];
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}

	// 2. Generic `extends Omit<Base<TInput, TOutput, TIssue>, ...>` with explicit `out` variance annotations
	//    (Valibot `BaseSchema` / `BaseSchemaAsync` pattern).
	{
		res := _check_single(`
			interface BaseIssue<TInput> {
				readonly input: TInput;
				readonly message: string;
			}

			interface BaseSchema<out TInput, out TOutput, out TIssue extends BaseIssue<unknown>> {
				readonly kind: "schema";
				readonly type: string;
				readonly async: false;
				readonly reference: (...args: any[]) => BaseSchema<unknown, unknown, BaseIssue<unknown>>;
				readonly "~types"?: {
					readonly input: TInput;
					readonly output: TOutput;
					readonly issue: TIssue;
				} | undefined;
			}

			interface BaseSchemaAsync<out TInput, out TOutput, out TIssue extends BaseIssue<unknown>>
				extends Omit<BaseSchema<TInput, TOutput, TIssue>, "reference" | "async"> {
				readonly async: true;
				readonly reference: (...args: any[]) =>
					| BaseSchema<unknown, unknown, BaseIssue<unknown>>
					| BaseSchemaAsync<unknown, unknown, BaseIssue<unknown>>;
			}

			type InferIssue<T extends BaseSchema<unknown, unknown, BaseIssue<unknown>> | BaseSchemaAsync<unknown, unknown, BaseIssue<unknown>>> =
				NonNullable<T["~types"]>["issue"];

			interface ArraySchemaAsync<
				TItem extends BaseSchema<unknown, unknown, BaseIssue<unknown>> | BaseSchemaAsync<unknown, unknown, BaseIssue<unknown>>,
			> extends BaseSchemaAsync<unknown[], unknown[], InferIssue<TItem>> {
				readonly type: "array";
				readonly item: TItem;
			}

			declare const arr: ArraySchemaAsync<BaseSchemaAsync<string, number, BaseIssue<string>>>;
			const k: "schema" = arr.kind;
			const a: true = arr.async;
			const tp: "array" = arr.type;
			const iss: BaseIssue<string> | undefined = arr["~types"]?.issue;
			void [k, a, tp, iss];
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}

	// 3. Negative: non-picked properties do not exist, readonly from `Readonly<Base>` is enforced,
	//    and incompatible overrides on non-omitted properties are still caught!
	{
		res := _check_single(`
			interface Base {
				a: string;
				b: number;
			}
			interface OnlyA extends Pick<Base, "a"> {}
			declare const onlyA: OnlyA;
			const missing = onlyA.b;

			interface RoBase extends Readonly<Base> {}
			declare const ro: RoBase;
			ro.a = "nope";

			interface BadOverride extends Omit<Base, "b"> {
				a: number;
			}
			void [missing, BadOverride];
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, !res.ok)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_PROPERTY_NOT_EXIST), 1)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_READONLY_ASSIGN), 1)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_CLASS_IMPLEMENTS), 1)
	}
}

@(test)
test_globalthis_qualified_type_reference :: proc(t: ^testing.T) {
	// 1. Positive: `globalThis.ResponseInit` bypasses local `interface ResponseInit<T>`,
	//    `globalThis.Record<K, V>` instantiates generic global aliases, chained `globalThis.Ns.Type`,
	//    and `interface extends globalThis.ResponseInit` all resolve cleanly.
	{
		files := [?]program.Memory_File{
			{
				path    = "/gt/globals.d.ts",
				content = `
					declare namespace GlobalIntl {
						interface DateFormat {
							locale: string;
						}
					}
				`,
			},
			{
				path    = "/gt/main.ts",
				content = `
					export {};
					interface ResponseInit<T extends number = 200> {
						customStatus: T;
					}

					const makeResp = (body?: string, init?: globalThis.ResponseInit): Response =>
						new Response(body, init);

					interface ExtendedInit extends globalThis.ResponseInit {
						extra?: boolean;
					}

					const rec: globalThis.Record<string, number> = { a: 1 };
					const fmt: globalThis.GlobalIntl.DateFormat = { locale: "en-US" };
					const ext: ExtendedInit = { status: 200, statusText: "OK", extra: true };
					const local: ResponseInit<201> = { customStatus: 201 };
					void [makeResp, rec, fmt, ext, local];
				`,
			},
		}
		roots := [?]string{"/gt/globals.d.ts", "/gt/main.ts"}
		res := check_memory_files(files[:], roots[:], program.default_load_config(), context.allocator)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}

	// 2. Negative: non-existent `globalThis.DoesNotExist` errors, and local `namespace globalThis` shadows globals.
	{
		res := _check_single(`
			const bad1: globalThis.DoesNotExist = 1;
			void bad1;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, !res.ok)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_CANNOT_FIND_NAME), 1)
	}
	{
		res := _check_single(`
			namespace globalThis {
				export type OnlyLocal = string;
			}
			const ok: globalThis.OnlyLocal = "hi";
			const shadowed: globalThis.ResponseInit = {};
			void [ok, shadowed];
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, !res.ok)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_CANNOT_FIND_NAME), 1)
	}
}

@(test)
test_generic_class_polymorphic_this_fluent_chaining :: proc(t: ^testing.T) {
	// 1. Positive: polymorphic `: this` chaining on a generic class and its subclass, plus `asGeneric(): Box<T>`.
	{
		res := _check_single(`
			class Box<T = any> {
				items: T[] = [];

				self(): this {
					const again: this = this;
					return again;
				}

				asGeneric(): Box<T> {
					return this;
				}
			}

			class SubBox extends Box<string> {
				tag = "sub";
			}

			const sub: SubBox = new SubBox().self();
			const tag: string = sub.tag;
			const generic: Box<string> = sub.asGeneric();
			void [sub, tag, generic];
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}

	// 2. Negative: `this` inside `class Box<T>` is NOT assignable to unrelated concrete `Box<number>`.
	{
		res := _check_single(`
			class Box<T> {
				value!: T;
				bad(): Box<number> {
					return this;
				}
			}
			void Box;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, !res.ok)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 1)
	}
}

@(test)
test_ts_comment_directives_cross_file_parallel_and_regex_safety :: proc(t: ^testing.T) {
	// 1. Cross-file single-threaded (`a.ts` checked BEFORE `b.ts`, lazily resolving `b.ts`'s exported type error).
	{
		files := [2]program.Memory_File{
			{
				path = "/app/a.ts",
				content = `
					import { bad, badFn } from "./b";
					export const x: number = bad;
					export const y: number = badFn();
				`,
			},
			{
				path = "/app/b.ts",
				content = `
					// @ts-expect-error intentional cross-file suppressed error
					export const bad: number = "oops";
					export function badFn(): number {
						// @ts-expect-error intentional suppressed return error
						return "nope";
					}
				`,
			},
		}
		roots := [2]string{"/app/a.ts", "/app/b.ts"}
		res := check_memory_files(files[:], roots[:])
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}

	// 2. Cross-file multi-threaded (`check_program_parallel` with 2 workers across partitions).
	{
		files := [4]program.Memory_File{
			{
				path = "/app/a.ts",
				content = `
					import { bad, badObj } from "./b";
					export const x: number = bad + badObj.n;
				`,
			},
			{
				path = "/app/c.ts",
				content = `
					import { bad } from "./b";
					export const cVal: number = bad + 1;
				`,
			},
			{
				path = "/app/d.ts",
				content = `
					export const dVal: string = "ok";
				`,
			},
			{
				path = "/app/b.ts",
				content = `
					// @ts-expect-error suppressed across worker boundaries
					export const bad: number = "oops";
					// @ts-expect-error suppressed object initializer mismatch
					export const badObj: { n: number } = {
						n: "not a number",
					};
				`,
			},
		}
		roots := [4]string{"/app/a.ts", "/app/c.ts", "/app/d.ts", "/app/b.ts"}
		prog, _ := program.program_load_memory(files[:], roots[:])
		testing.expect(t, prog != nil, "expected loaded program")
		defer program.program_destroy(prog)

		diags: diag.Diag_Bag
		_ = diag.bag_init(&diags, diag.Bag_Options{unlimited = true}, context.allocator)
		defer diag.bag_destroy(&diags)

		ok, stats := check_program_parallel(prog, &diags, Check_Pool_Options{
			worker_count            = 2,
			use_fennel_partitioning = false,
		})
		testing.expect(t, stats.workers_used == 2, "expected 2 workers")
		if !ok {
			for d in diags.items {
				log.errorf("unexpected parallel diag code=%v tag=%s expected=%q found=%q", d.code, d.tag, d.expected, d.found)
			}
		}
		testing.expect(t, ok, "expected 0 errors in parallel cross-file @ts-expect-error check")
		testing.expect_value(t, len(diags.items), 0)
	}

	// 3. Regex literal containing backtick (`/`/`) or char-class slashes (`/[//]@ts-expect-error/`) MUST NOT corrupt directive scanning.
	{
		res := _check_single("const re = /`/;\n" +
			"const re2 = /[//]@ts-expect-error/;\n" +
			"const tpl = `${/`/.source}`;\n" +
			"// @ts-expect-error directive after backtick regex must still work\n" +
			"const bad: number = \"oops\";\n" +
			"const ratio = 10 / 2;\n" +
			"// @ts-expect-error directive after division must still work\n" +
			"const bad2: string = 123;\n" +
			"void [re, re2, tpl, bad, ratio, bad2];\n")
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}
}

@(test)
test_hybrid_callable_object_assertion_comparability :: proc(t: ^testing.T) {
	// 1. Negative: hybrid callable objects with incompatible call signatures MUST emit DIAG_T_INVALID_ASSERTION.
	{
		res := _check_single(`
			type A = { (): string; id: number };
			type B = { (): number; id: number };
			declare const a: A;
			const b = a as B;
			void b;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, !res.ok)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_INVALID_ASSERTION), 1)
	}

	// 2. Negative: hybrid constructable objects with incompatible construct signatures MUST emit DIAG_T_INVALID_ASSERTION.
	{
		res := _check_single(`
			type CA = { new (): string; id: number };
			type CB = { new (): number; id: number };
			declare const ca: CA;
			const cb = ca as CB;
			void cb;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, !res.ok)
		testing.expect_value(t, _count_code(&res, diag.DIAG_T_INVALID_ASSERTION), 1)
	}

	// 3. Positive: hybrid callable objects with comparable call signatures and overlapping properties ARE comparable.
	{
		res := _check_single(`
			type A = { (x: string | number): string; id: number; extra?: boolean };
			type B = { (x: string): string; id?: number };
			declare const a: A;
			const b = a as B;
			void b;
		`)
		defer check_memory_result_destroy(&res)
		_expect_no_errors(t, &res)
	}
}
