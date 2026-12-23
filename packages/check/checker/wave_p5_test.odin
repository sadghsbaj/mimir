package checker

import "core:log"
import "core:testing"
import "mimir:diag"
import program "mimir_check:program"
import tsconfig "mimir_check:tsconfig"

// =============================================================================
// Local Test Helpers
// =============================================================================

@(private = "file")
_p5_check :: proc(
	src: string,
	cfg: program.Load_Config = program.DEFAULT_LOAD_CONFIG,
) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	return check_memory_files(files[:], roots[:], cfg)
}

@(private = "file")
_p5_strict_cfg :: proc() -> program.Load_Config {
	cfg := program.DEFAULT_LOAD_CONFIG
	opts := tsconfig.default_compiler_options()
	opts.strict = true
	opts.strict_null_checks = true
	opts.no_implicit_any = true
	opts.strict_function_types = true
	cfg.options = opts
	return cfg
}

@(private = "file")
_p5_has_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> bool {
	for d in res.diags.items {
		if d.code == code {
			return true
		}
	}
	return false
}

@(private = "file")
_p5_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result, label: string = "") {
	if res.has_errors {
		for d in res.diags.items {
			log.errorf("[%s] unexpected diag code=%v tag=%s expected=%q found=%q hint=%q span=%v..%v", label, d.code, d.tag, d.expected, d.found, d.hint, d.span.start, d.span.end)
		}
	}
	testing.expect(t, res.ok, "expected 0 typechecker errors")
}

@(private = "file")
_p5_expect_code :: proc(t: ^testing.T, res: ^Check_Memory_Result, code: diag.Diag_Code) {
	if !_p5_has_code(res, code) {
		log.errorf("expected diag code %v, got %d diagnostics:", code, len(res.diags.items))
		for d in res.diags.items {
			log.errorf("  diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, _p5_has_code(res, code), "expected specific diagnostic code")
}

// =============================================================================
// 1. Intra-Loop Shared-Flow Memoization & Mid-Pass Fixed-Point Soundness
// =============================================================================

@(test)
test_p5_loop_shared_flow_memo_and_soundness :: proc(t: ^testing.T) {
	// Positive: 20 sequential if/else diamonds inside a loop must stay O(K) without exponential
	// blowup, AND multi-step loop state transitions ("a" -> "b" -> "c") and evolving arrays must
	// still converge soundly!
	{
		res := _p5_check(`
			declare const c: boolean;
			function diamondsInLoop(x: string | number | null): string | number | null {
				let cur = x;
				while (c) {
					if (c) { cur = "s1"; } else { cur = 1; }
					if (c) { cur = "s2"; } else { cur = 2; }
					if (c) { cur = "s3"; } else { cur = 3; }
					if (c) { cur = "s4"; } else { cur = 4; }
					if (c) { cur = "s5"; } else { cur = 5; }
					if (c) { cur = "s6"; } else { cur = 6; }
					if (c) { cur = "s7"; } else { cur = 7; }
					if (c) { cur = "s8"; } else { cur = 8; }
					if (c) { cur = "s9"; } else { cur = 9; }
					if (c) { cur = "s10"; } else { cur = 10; }
					if (c) { cur = "s11"; } else { cur = 11; }
					if (c) { cur = "s12"; } else { cur = 12; }
					if (c) { cur = "s13"; } else { cur = 13; }
					if (c) { cur = "s14"; } else { cur = 14; }
					if (c) { cur = "s15"; } else { cur = 15; }
					if (c) { cur = "s16"; } else { cur = 16; }
					if (c) { cur = "s17"; } else { cur = 17; }
					if (c) { cur = "s18"; } else { cur = 18; }
					if (c) { cur = "s19"; } else { cur = 19; }
					if (c) { cur = "s20"; } else { cur = 20; }
					const check: string | number = cur;
					void check;
				}
				return cur;
			}

			function stateMachineInLoop(): "a" | "b" | "c" {
				let state: "a" | "b" | "c" = "a";
				while (c) {
					if (c) {
						if (state === "a") {
							state = "b";
							continue;
						}
					}
					if (state === "b") {
						state = "c";
					}
				}
				return state;
			}

			function evolvingArrayInLoop(): (string | number)[] {
				const arr = [];
				while (c) {
					if (c) {
						arr.push("hi");
					} else {
						arr.push(42);
					}
				}
				return arr;
			}
		`, _p5_strict_cfg())
		defer check_memory_result_destroy(&res)
		_p5_expect_ok(t, &res)
	}

	// Negative: loop state machine transitions from "a" -> "b" -> "c" across back-edges,
	// so assuming `state` is still only `"a" | "b"` after the loop MUST fail!
	{
		res := _p5_check(`
			declare const c: boolean;
			function badStateNarrow(): "a" | "b" {
				let state: "a" | "b" | "c" = "a";
				while (c) {
					if (state === "a") {
						state = "b";
						continue;
					}
					if (state === "b") {
						state = "c";
					}
				}
				return state;
			}
		`, _p5_strict_cfg())
		defer check_memory_result_destroy(&res)
		_p5_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}

// =============================================================================
// 2. Lazy Base-Class Override Compatibility (`_check_extends_member_compat`)
// =============================================================================

@(test)
test_p5_lazy_extends_member_compat :: proc(t: ^testing.T) {
	// Positive: derived class overriding a subset of generic base methods with polymorphic `this`.
	{
		res := _p5_check(`
			class QueryCreator<DB> {
				select(k: keyof DB): this { return this; }
				where(col: string): this { return this; }
				limit(n: number): this { return this; }
				execute(): DB[] { return []; }
			}
			class Transaction<DB> extends QueryCreator<DB> {
				override select(k: keyof DB): this { return this; }
				commit(): void {}
			}
		`, _p5_strict_cfg())
		defer check_memory_result_destroy(&res)
		_p5_expect_ok(t, &res)
	}

	// Negative: incompatible override return type on generic base class still emits DIAG_T_CLASS_IMPLEMENTS!
	{
		res := _p5_check(`
			class QueryCreator<DB> {
				select(k: keyof DB): this { return this; }
				execute(): DB[] { return []; }
			}
			class BadTransaction<DB> extends QueryCreator<DB> {
				execute(): string { return "wrong"; }
			}
		`, _p5_strict_cfg())
		defer check_memory_result_destroy(&res)
		_p5_expect_code(t, &res, diag.DIAG_T_CLASS_IMPLEMENTS)
	}
}

// =============================================================================
// 3. Annotated Arrow/Fn Contextual-Sig Fast Path & Single-Sig Fast Path
// =============================================================================

@(test)
test_p5_annotated_arrow_contextual_fast_path :: proc(t: ^testing.T) {
	// Positive: fully annotated arrow assigned to heavily overloaded interface does not degrade;
	// unannotated arrow still receives single-sig contextual param & literal return typing;
	// contextual `asserts` predicate propagation still works!
	{
		res := _p5_check(`
			interface Overloaded {
				(a: string): number;
				(a: number, b: boolean): string;
				(a: string, b: number, c: boolean): void;
				(...args: any[]): any;
			}
			const handler: Overloaded = (...args: any[]) => {
				return args[0];
			};
			const singleSig: (x: number) => "ok" | "err" = (x) => {
				const n: number = x + 1;
				void n;
				return "ok";
			};
			const assertStr: (v: unknown) => asserts v is string = (v: unknown) => {
				if (typeof v !== "string") {
					throw new Error("not string");
				}
			};
			function useAssert(x: unknown): string {
				assertStr(x);
				return x;
			}
		`, _p5_strict_cfg())
		defer check_memory_result_destroy(&res)
		_p5_expect_ok(t, &res)
	}

	// Negative: single-sig contextual param mismatch inside arrow body still caught!
	{
		res := _p5_check(`
			const f: (x: number) => string = (x) => {
				const bad: string = x;
				return bad;
			};
		`, _p5_strict_cfg())
		defer check_memory_result_destroy(&res)
		_p5_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}

// =============================================================================
// 4. Contextual Property Unwrapping (.Indexed_Access, .Mapped, .Intersection)
// =============================================================================

@(test)
test_p5_contextual_property_unwrapping :: proc(t: ^testing.T) {
	// Positive: contextual typing through Readonly<{...}>, Omit<{...}, ...>, Intersection + ThisType,
	// and generic Indexed_Access T["def"] preserves callback param types and string literals!
	{
		res := _p5_check(`
			type Cfg = Readonly<{
				kind: "fast" | "slow";
				run: (n: number) => string;
			}>;
			const c1: Cfg = {
				kind: "fast",
				run: (n) => n.toFixed(2),
			};

			type Base = { drop: boolean; mode: "a" | "b"; fn: (s: string) => number };
			const c2: Omit<Base, "drop"> = {
				mode: "b",
				fn: (s) => s.length,
			};

			type WithThis = { tag: "x" | "y"; cb: (v: number) => number } & ThisType<{ flag: boolean }>;
			const c3: WithThis = {
				tag: "x",
				cb: (v) => v + 1,
			};

			interface Holder {
				def: { status: "open" | "closed"; onClose: (code: number) => void };
			}
			function makeDef<T extends Holder>(): T["def"] {
				const d: Holder["def"] = {
					status: "open",
					onClose: (code) => {
						const n: number = code;
						void n;
					},
				};
				return d as unknown as T["def"];
			}
		`, _p5_strict_cfg())
		defer check_memory_result_destroy(&res)
		_p5_expect_ok(t, &res)
	}

	// Negative: invalid literal inside Readonly<{...}> still rejected!
	{
		res := _p5_check(`
			type Cfg = Readonly<{ kind: "fast" | "slow" }>;
			const bad: Cfg = { kind: "medium" };
		`, _p5_strict_cfg())
		defer check_memory_result_destroy(&res)
		_p5_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}

// =============================================================================
// 5. Union-of-Tuples Array_Pattern Destructuring (Positional & ...rest)
// =============================================================================

@(test)
test_p5_union_of_tuples_destructuring :: proc(t: ^testing.T) {
	// Positive: positional elements and ...rest on union of tuples produce exact per-slot unions!
	{
		res := _p5_check(`
			declare const u1: [string, number] | [string, boolean];
			const [k1, v1] = u1;
			const checkK1: string = k1;
			const checkV1: number | boolean = v1;

			declare const u2: [string, number, boolean] | [number, string];
			const [head, ...tail] = u2;
			const checkHead: string | number = head;
			const checkTail: [number, boolean] | [string] = tail;

			declare const u3: [string] | [string, number];
			const [a3, b3] = u3;
			const checkA3: string = a3;
			const checkB3: number | undefined = b3;
		`, _p5_strict_cfg())
		defer check_memory_result_destroy(&res)
		_p5_expect_ok(t, &res)
	}

	// Negative: slot 0 is string (not number), and out-of-bounds across ALL tuple members errors!
	{
		res := _p5_check(`
			declare const u: [string, number] | [string, boolean];
			const [k, v] = u;
			const bad: number = k;
			void v;
		`, _p5_strict_cfg())
		defer check_memory_result_destroy(&res)
		_p5_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
	{
		res := _p5_check(`
			declare const u: [string] | [number, boolean];
			const [a, b, c] = u;
			void a; void b; void c;
		`, _p5_strict_cfg())
		defer check_memory_result_destroy(&res)
		_p5_expect_code(t, &res, diag.DIAG_T_INVALID_INDEX)
	}
}

// =============================================================================
// 6. Contextual Typing for IIFEs, `as` Type Assertions, and `||`/`??` Fallbacks
// =============================================================================

@(test)
test_p5_contextual_iife_as_and_logical_fallback :: proc(t: ^testing.T) {
	// Positive: IIFE infers param types from args + preserves outer contextual return type;
	// `as` provides contextual type to inner arrow/literal/array;
	// `||` and `??` provide LHS non-nullable type as contextual type to RHS!
	{
		res := _p5_check(`
			const sum: number = ((a, b) => a + b)(1, 2);
			const tagged: { kind: "a" | "b"; n: number } = ((n) => ({ kind: "a", n }))(42);
			const fnAs = ((x) => x + 1) as (x: number) => number;
			const objAs = { k: "a" } as { k: "a" | "b" };
			const arrAs = [] as string[];

			declare const maybeFn: ((x: number) => number) | undefined;
			const fn1 = maybeFn ?? ((x) => x * 2);
			const fn2 = maybeFn || ((x) => x + 1);
			declare const maybeArr: string[] | null;
			const arr1: string[] = maybeArr ?? [];
			void sum; void tagged; void fnAs; void objAs; void arrAs; void fn1; void fn2; void arr1;
		`, _p5_strict_cfg())
		defer check_memory_result_destroy(&res)
		_p5_expect_ok(t, &res)
	}

	// Negative: IIFE with explicitly annotated param still rejects mismatched arg!
	{
		res := _p5_check(`
			const bad = ((a: number, b) => a + b)("nope", 2);
			void bad;
		`, _p5_strict_cfg())
		defer check_memory_result_destroy(&res)
		_p5_expect_code(t, &res, diag.DIAG_T_ARG_NOT_ASSIGNABLE)
	}

	// Negative: impossible `as` assertion still emits DIAG_T_INVALID_ASSERTION!
	{
		res := _p5_check(`
			const bad = "hello" as number;
			void bad;
		`, _p5_strict_cfg())
		defer check_memory_result_destroy(&res)
		_p5_expect_code(t, &res, diag.DIAG_T_INVALID_ASSERTION)
	}
}

// =============================================================================
// 7. Object Rest Index Signatures & Fresh `{}` in Union Indexing
// =============================================================================

@(test)
test_p5_object_rest_indexers_and_empty_obj_union_indexing :: proc(t: ^testing.T) {
	// Positive: object rest copies index signatures (and handles intersections/unions/mapped);
	// indexing `Record<string, V> | {}` where `{}` is a fresh empty object literal yields `V | undefined`!
	{
		res := _p5_check(`
			interface WithIndex {
				strict?: boolean;
				[key: string]: unknown;
			}
			declare const opts: WithIndex;
			const { strict, ...rest } = opts;
			const val: unknown = rest["dynamicKey"];
			void strict; void val;

			declare const interOpts: { a: number } & Record<string, number>;
			const { a, ...interRest } = interOpts;
			const n: number = interRest["other"];
			void a; void n;

			declare function lookup(): Record<string, string> | undefined;
			const mapOrEmpty = lookup() || {};
			const entry: string | undefined = mapOrEmpty["foo"];
			void entry;
		`, _p5_strict_cfg())
		defer check_memory_result_destroy(&res)
		_p5_expect_ok(t, &res)
	}

	// Negative: indexing standalone `{}` or explicit non-literal `{}` in union still errors!
	{
		res := _p5_check(`
			const empty = {};
			const bad = empty["foo"];
			void bad;
		`, _p5_strict_cfg())
		defer check_memory_result_destroy(&res)
		_p5_expect_code(t, &res, diag.DIAG_T_INVALID_INDEX)
	}
}

// =============================================================================
// 8. `'prop' in T` Narrowing for Union-Constrained Type Parameters
// =============================================================================

@(test)
test_p5_in_narrowing_union_constrained_tparam :: proc(t: ^testing.T) {
	// Positive: `'entries' in schema` narrows TSchema via its union constraint to ObjectSchema
	// (preserving `schema.entries` as `Record<string, number>` instead of `unknown`)!
	{
		res := _p5_check(`
			interface BaseSchema { type: string }
			interface ObjectSchema extends BaseSchema { entries: Record<string, number> }
			interface TupleSchema extends BaseSchema { items: string[] }

			function inspect<TSchema extends BaseSchema | ObjectSchema | TupleSchema>(schema: TSchema): number {
				if ("entries" in schema) {
					const e: Record<string, number> = schema.entries;
					return e["x"];
				}
				return 0;
			}
		`, _p5_strict_cfg())
		defer check_memory_result_destroy(&res)
		_p5_expect_ok(t, &res)
	}

	// Negative: narrowed `schema.entries` has type `Record<string, number>`, NOT `string`!
	{
		res := _p5_check(`
			interface BaseSchema { type: string }
			interface ObjectSchema extends BaseSchema { entries: Record<string, number> }
			interface TupleSchema extends BaseSchema { items: string[] }

			function badInspect<TSchema extends BaseSchema | ObjectSchema | TupleSchema>(schema: TSchema): string {
				if ("entries" in schema) {
					return schema.entries;
				}
				return "";
			}
		`, _p5_strict_cfg())
		defer check_memory_result_destroy(&res)
		_p5_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}

// =============================================================================
// 9. Valibot T3152 Parity: Overloads (C), Union Callables (D), Obj Return Elaboration (E), Omit Indexing (F)
// =============================================================================

@(test)
test_p5_valibot_t3152_parity_c_d_e_f :: proc(t: ^testing.T) {
	// 9C: Generic overload with Omit<T, ...> & { cfg: undefined } vs wider implementation emits TS2394!
	{
		res := _p5_check(`
			type Base = { a: string; b: number; c: boolean };
			type Wrap<T extends Base, C extends number | undefined> = Omit<T, "b"> & { cfg: C };

			// @ts-expect-error
			function wrap<const T extends Base>(x: T): Wrap<T, undefined>;
			function wrap<const T extends Base, const C extends number | undefined>(x: T, c: C): Wrap<T, C>;
			function wrap(x: Base, c?: number): Wrap<Base, number | undefined> {
				return { a: x.a, c: x.c, cfg: c };
			}
		`, _p5_strict_cfg())
		defer check_memory_result_destroy(&res)
		_p5_expect_ok(t, &res, "9C")
	}

	// 9C negative (without @ts-expect-error): must emit DIAG_T_OVERLOAD_INCOMPATIBLE!
	{
		res := _p5_check(`
			function mismatch(x: string): { a: "x"; b: "y" | "z" };
			function mismatch(x: string): { a: "x" | "w"; b: "y" } {
				return { a: "x", b: "y" };
			}
		`, _p5_strict_cfg())
		defer check_memory_result_destroy(&res)
		_p5_expect_code(t, &res, diag.DIAG_T_OVERLOAD_INCOMPATIBLE)
	}

	// 9D: Rest tuple param + callable union with incompatible parameter types emits DIAG_T_ARG_NOT_ASSIGNABLE!
	{
		res := _p5_check(`
			interface UnknownDs { typed?: false; value: unknown }
			interface SuccessDs { typed: true; value: unknown }
			interface SchemaItem { kind: "schema"; run: (d: UnknownDs) => SuccessDs }
			interface TransItem { kind: "trans"; run: (d: SuccessDs) => SuccessDs }
			type PipeItem = SchemaItem | TransItem;

			function runPipe<TS extends SchemaItem, TI extends readonly PipeItem[]>(...pipe: [TS, ...TI]) {
				let ds: UnknownDs | SuccessDs = { value: 1 };
				for (const item of pipe) {
					// @ts-expect-error
					ds = item.run(ds);
				}
			}
		`, _p5_strict_cfg())
		defer check_memory_result_destroy(&res)
		_p5_expect_ok(t, &res, "9D")
	}

	// 9E: Object literal return mismatch elaborates diagnostic to offending property span (`issues`)!
	{
		res := _p5_check(`
			interface SuccessDs { typed: true; value: string; issues?: undefined }
			interface PartialDs { typed: true; value: string; issues: [string, ...string[]] }
			interface FailureDs { typed: false; value: unknown; issues: [string, ...string[]] }
			type OutDs = SuccessDs | PartialDs | FailureDs;

			function cloneDs(ds: OutDs): OutDs {
				return {
					typed: ds.typed,
					value: ds.value,
					// @ts-expect-error
					issues: ds.issues?.map((x) => x),
				};
			}
		`, _p5_strict_cfg())
		defer check_memory_result_destroy(&res)
		_p5_expect_ok(t, &res, "9E")
	}

	// 9F: Indexing/deleting an explicitly omitted key K on deferred Omit<Obj, K> emits DIAG_T_INVALID_INDEX!
	{
		res := _p5_check(`
			function omitKeys<
				T extends Record<string, unknown>,
				K extends readonly (keyof T)[],
			>(obj: T, keys: K) {
				const entries = { ...obj } as Omit<T, K[number]>;
				for (const key of keys) {
					// @ts-expect-error
					delete entries[key];
				}
			}
		`, _p5_strict_cfg())
		defer check_memory_result_destroy(&res)
		_p5_expect_ok(t, &res, "9F")
	}

	// 9F negative (without @ts-expect-error): must emit DIAG_T_INVALID_INDEX!
	{
		res := _p5_check(`
			function omitKeysErr<
				T extends Record<string, unknown>,
				K extends readonly (keyof T)[],
			>(entries: Omit<T, K[number]>, key: K[number]) {
				return entries[key];
			}
		`, _p5_strict_cfg())
		defer check_memory_result_destroy(&res)
		_p5_expect_code(t, &res, diag.DIAG_T_INVALID_INDEX)
	}
}
