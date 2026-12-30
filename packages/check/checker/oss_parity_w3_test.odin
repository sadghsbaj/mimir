#+vet explicit-allocators
package checker

import "core:testing"
import "mimir:diag"
import binder "mimir_check:binder"
import program "mimir_check:program"
import tsconfig "mimir_check:tsconfig"
import ct "mimir_check:types"

@(private = "file")
_w3_strict_cfg :: proc() -> program.Load_Config {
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
_w3_check :: proc(src: string) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	return check_memory_files(files[:], roots[:], _w3_strict_cfg(), context.allocator)
}

@(private = "file")
_w3_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result, label: string) {
	if res.has_errors {
		for d in res.diags.items {
			if d.severity == .Error {
				testing.expectf(
					t,
					false,
					"[%s] unexpected error code=%v tag=%s exp=%q got=%q hint=%q",
					label,
					d.code,
					d.tag,
					d.expected,
					d.found,
					d.hint,
				)
			}
		}
	}
	testing.expectf(t, !res.has_errors, "[%s] expected 0 errors", label)
}

@(private = "file")
_w3_count_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> int {
	n := 0
	for d in res.diags.items {
		if d.severity == .Error && d.code == code {
			n += 1
		}
	}
	return n
}

@(private = "file")
_w3_has_tag :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code, tag: string) -> bool {
	for d in res.diags.items {
		if d.severity == .Error && d.code == code && d.tag == tag {
			return true
		}
	}
	return false
}

// =============================================================================
// 1. Late-bound computed property index signatures (type literals, interfaces, classes)
// =============================================================================

@(test)
test_w3_late_bound_computed_property_index_signatures :: proc(t: ^testing.T) {
	// Type-literal & interface computed keys with number/symbol/string/any types synthesize index infos,
	// optional adds `| undefined` under strictNullChecks, and explicit index signatures take priority.
	{
		res := _w3_check(`
			declare const numKey: number;
			declare const symKey: symbol;
			declare const strKey: string;
			declare const anyKey: any;

			type NumMap = { [numKey]: string };
			type SymMap = { [symKey]?: number };
			type StrMap = { readonly [strKey]: boolean };
			type AnyMap = { [anyKey]: number };
			interface ExplicitWins {
				[x: string]: number;
				[strKey]: string;
			}

			declare const nm: NumMap;
			const okNum: string = nm[0];
			declare const sm: SymMap;
			const okSym: number | undefined = sm[symKey];
			declare const strm: StrMap;
			const okStr: boolean = strm["hello"];
			declare const am: AnyMap;
			const okAny: number = am[42];
			declare const ew: ExplicitWins;
			const okExp: number = ew["abc"];
			void okNum; void okSym; void okStr; void okAny; void okExp;
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_ok(t, &res, "late_bound_index_sigs_positive")
	}

	// Negative: optional computed symbol key includes `undefined`; readonly blocks write; mismatched value type rejected.
	{
		res := _w3_check(`
			declare const symKey: symbol;
			type SymMap = { [symKey]?: number };
			declare const sm: SymMap;
			const bad: number = sm[symKey];
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w3_count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE) >= 1, "optional computed symbol key includes undefined")
	}
	{
		res := _w3_check(`
			declare const numKey: number;
			type NumMap = { [numKey]: string };
			declare const nm: NumMap;
			const bad: number = nm[0];
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w3_count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE) >= 1, "computed number key index sig enforces value type")
	}

	// Class late-bound computed symbol method (symbolProperty61 pattern).
	{
		res := _w3_check(`
			declare const symObj: { readonly obs: symbol };
			const observable: typeof symObj.obs = symObj.obs;

			class MyObservable<T> {
				constructor(private _val: T) {}
				subscribe(next: (val: T) => void) {
					next(this._val);
				}
				[observable]() {
					return this;
				}
			}

			type InteropObservable<T> = {
				[symObj.obs]: () => { subscribe(next: (val: T) => void): void };
			};

			function from<T>(obs: InteropObservable<T>) {
				return obs[symObj.obs]();
			}

			const ok = from(new MyObservable(42));
			void ok;
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_ok(t, &res, "class_late_bound_symbol_method")
	}

	// Non-entity-name computed getter `[1 << 6]` must NOT synthesize an index signature and must still emit TS2411.
	{
		res := _w3_check(`
			class Foo { x = 1; }
			class Foo2 { x = 1; y = 2; }
			class C {
				[s: string]: Foo2;
				get [1 << 6]() { return new Foo(); }
			}
			void C;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w3_count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE) >= 1, "non-entity computed getter still checked against index sig")
	}
}

// =============================================================================
// 2. Distributive `any` with `infer` & homomorphic mapped type on `any`
// =============================================================================

@(test)
test_w3_distributive_any_infer_and_homomorphic_mapped_any :: proc(t: ^testing.T) {
	// Distributive `any`: direct `infer` binds `any`, nested unconstrained binds `unknown`,
	// nested constrained binds instantiated constraint.
	{
		res := _w3_check(`
			type DirectInfer<T> = T extends infer U ? U : never;
			type NestedInfer<T> = T extends { a: infer U } ? U : never;
			type NestedConstrained<T> = T extends { a: infer U extends string } ? U : never;

			type A = DirectInfer<any>;
			type B = NestedInfer<any>;
			type C = NestedConstrained<any>;

			declare const a: A;
			const okA: number = a; // any -> assignable to number
			declare const c: C;
			const okC: string = c; // string -> assignable to string
			declare const b: B;
			const okB: unknown = b;
			void okA; void okB; void okC;
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_ok(t, &res, "distributive_any_infer_positive")
	}
	{
		res := _w3_check(`
			type NestedInfer<T> = T extends { a: infer U } ? U : never;
			declare const b: NestedInfer<any>;
			const bad: string = b; // unknown is NOT assignable to string!
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w3_count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE) >= 1, "nested uninferred param on any resolves to unknown, not any")
	}

	// Homomorphic mapped type on `any` maps over `string | number | symbol` index signatures (not raw `any`).
	{
		res := _w3_check(`
			type NumValues<T> = { [K in keyof T]: number };
			declare const m: NumValues<any>;
			const ok: number = m["foo"];
			const okNum: number = m[0];
			void ok; void okNum;
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_ok(t, &res, "homomorphic_mapped_any_positive")
	}
	{
		res := _w3_check(`
			type NumValues<T> = { [K in keyof T]: number };
			declare const m: NumValues<any>;
			const bad: string = m["foo"]; // number is NOT assignable to string!
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w3_count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE) >= 1, "homomorphic mapped any enforces mapped value type")
	}

	// Homomorphic mapped type with array-constrained type parameter applied to `any` produces an array type.
	{
		res := _w3_check(`
			type StringifyTuple<T extends readonly unknown[]> = { [K in keyof T]: string };
			declare const arr: StringifyTuple<any>;
			const ok: string[] = arr;
			const bad: number[] = arr;
			void ok; void bad;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _w3_count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE) == 1, "homomorphic array-constrained mapped any produces string[]")
	}
}

// =============================================================================
// 3. Conditional constraint soundness, `any`-branch elision & `infer` implied constraints
// =============================================================================

@(test)
test_w3_conditional_constraint_soundness_and_infer_implied :: proc(t: ^testing.T) {
	// Distributive conditional with constrained union check type distributes via `force_dist_union`
	// and rejects `never` constraint; `any`-branch elides in default/base constraints.
	{
		res := _w3_check(`
			type TagOf<T> = T extends string ? "s" : "n";
			function f<T extends string | number>(x: TagOf<T>): "s" | "n" {
				return x;
			}
			type ElideTrue<T> = T extends string ? any : number;
			type ElideFalse<T> = T extends string ? number : any;
			function g<T>(a: ElideTrue<T>, b: ElideFalse<T>): number {
				const x: number = a;
				const y: number = b;
				return x + y;
			}
			void f; void g;
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_ok(t, &res, "distributive_union_and_any_elision_positive")
	}
	{
		// Per TypeScript/tsgo spec, default conditional constraint is `trueBranch | falseBranch`,
		// so `T extends string ? number : any` has constraint `number | any` == `any` (assignable to `string`).
		res := _w3_check(`
			type ElideFalse<T> = T extends string ? number : any;
			function g<T>(x: ElideFalse<T>): string {
				return x;
			}
			void g;
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_ok(t, &res, "any_branch_preserves_any_default_constraint")
	}

	// `infer` in intersection (`infer Underlying & TagBox`) must NOT unsoundly bind `Underlying = base_check`,
	// and recursive identity-base-case `RemoveAllTags` must expose `Step<T>`'s wider `unknown` constraint!
	{
		res := _w3_check(`
			declare const sym: any;
			type TagBox<T> = { readonly [sym]: T };
			type RemoveTag<Value> = Value extends infer Underlying & TagBox<any> ? Underlying : Value;
			type StepTag<Value> = [Value] extends [TagBox<any>] ? unknown : Value;
			type RemoveAllTags<T> = T extends TagBox<any> ? RemoveAllTags<StepTag<T>> : T;

			type NeedString<S extends string> = S;
			type BadDirect<R extends string> = NeedString<RemoveTag<R & TagBox<unknown>>>;
			type ProbeRecursive<R extends string> = RemoveAllTags<R & TagBox<unknown>>;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _w3_count_code(&res, diag.DIAG_T_TYPE_ARG_CONSTRAINT), 1)
		if res.checker != nil && res.checker.pb != nil {
			probe_sym := binder.SYMBOL_ID_NONE
			if atom, ok := lookup_pb_atom(res.checker, "ProbeRecursive"); ok {
				if sid, found := binder.symbol_table_pool_get(&res.checker.pb.tables, res.checker.pb.globals, atom); found {
					probe_sym = sid
				}
			}
			testing.expect(t, probe_sym != binder.SYMBOL_ID_NONE, "ProbeRecursive symbol must resolve")
			if probe_sym != binder.SYMBOL_ID_NONE {
				probe_t := get_declared_type_of_symbol(res.checker, probe_sym)
				testing.expect_value(t, get_conditional_base_constraint(res.checker, probe_t), ct.TYPE_UNKNOWN)
			}
		}
	}

	// `infer` implied constraint `unknown[]` for tuple rest, named tuple rest, and formal rest parameter.
	{
		res := _w3_check(`
			type NeedArr<A extends readonly unknown[]> = A;
			type TupleRest<T> = T extends [any, ...infer Tail] ? NeedArr<Tail> : never;
			type NamedTupleRest<T> = T extends [head: any, ...rest: infer Tail] ? NeedArr<Tail> : never;
			type FnRest<T> = T extends (...args: infer P) => any ? NeedArr<P> : never;

			type A = TupleRest<[1, 2, 3]>;
			type B = NamedTupleRest<[1, 2, 3]>;
			type C = FnRest<(a: string, b: number) => void>;
			declare const a: A;
			declare const b: B;
			declare const c: C;
			const okA: [2, 3] = a;
			const okB: [2, 3] = b;
			const okC: [string, number] = c;
			void okA; void okB; void okC;
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_ok(t, &res, "infer_rest_implied_unknown_array")
	}
}

// =============================================================================
// 4. Intrinsic string-mapping & template literal placeholder checks
// =============================================================================

@(test)
test_w3_intrinsic_string_mapping_and_template_literal_checks :: proc(t: ^testing.T) {
	// Valid string-mapping intrinsics & bare `infer` constraint inference (`Uppercase<infer S>` -> `S extends string`).
	{
		res := _w3_check(`
			type A = Uppercase<string>;
			type B = Lowercase<"HELLO">;
			type C = Capitalize<` + "`a${number}`" + `>;
			type D = Uncapitalize<never>;
			type E = NoInfer<number>;
			type InferUpper<T> = T extends Uppercase<infer S> ? Uppercase<S> : never;
			declare const a: A;
			declare const b: B;
			declare const c: C;
			declare const d: D;
			declare const e: E;
			declare const f: InferUpper<"ABC">;
			void a; void b; void c; void d; void e; void f;
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_ok(t, &res, "intrinsic_string_mapping_positive")
	}

	// Invalid string-mapping type arguments must emit DIAG_T_TYPE_ARG_CONSTRAINT.
	{
		res := _w3_check(`
			type Bad1 = Uppercase<number>;
			type Bad2 = Lowercase<boolean>;
			type Bad3 = Capitalize<{ a: 1 }>;
			type Bad4 = Uncapitalize<symbol>;
			declare const b1: Bad1;
			declare const b2: Bad2;
			declare const b3: Bad3;
			declare const b4: Bad4;
			void b1; void b2; void b3; void b4;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _w3_count_code(&res, diag.DIAG_T_TYPE_ARG_CONSTRAINT), 4)
	}

	// Template literal placeholders: valid primitives/literals/unions pass, objects/symbols fail with exact code & tag.
	{
		res := _w3_check(`
			type Ok1 = ` + "`${string}-${number}-${bigint}-${boolean}-${null}-${undefined}`" + `;
			type Ok2 = ` + "`${\"a\" | 1 | true | never}`" + `;
			type Ok3 = ` + "`${any}`" + `;
			type Ok4 = ` + "`${Uppercase<\"hi\">}`" + `;
			declare const x: Ok1 | Ok2 | Ok3 | Ok4;
			void x;
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_ok(t, &res, "template_literal_placeholder_positive")
	}
	{
		res := _w3_check(`
			type BadObj = ` + "`prefix-${{ a: number }}`" + `;
			type BadSym = ` + "`prefix-${symbol}`" + `;
			declare const a: BadObj;
			declare const b: BadSym;
			void a; void b;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _w3_count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 2)
		testing.expect(t, _w3_has_tag(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "template_placeholder_not_assignable"), "expected template_placeholder_not_assignable tag")
	}
}

// =============================================================================
// 5. Demand-driven conditional branch checker, `Cond_Flow_Entry` narrowing & regressions
// =============================================================================

@(test)
test_w3_deferred_conditional_branch_checker_and_narrowing :: proc(t: ^testing.T) {
	// Positive narrowing cases inside deferred conditional branches:
	// - naked `T extends string`
	// - unary tuple `[T] extends [string]`
	// - non-Type_Parameter expression `T["k"] extends string`
	// - homomorphic mapped array/tuple key tightening (`keyof T & (number | `${number}`)`)
	{
		res := _w3_check(`
			type NakedNarrow<T> = T extends string ? Uppercase<T> : never;
			type TupleNarrow<T> = [T] extends [string] ? Uppercase<T> : never;
			type ExprNarrow<T extends { k: unknown }> = T["k"] extends string ? Uppercase<T["k"]> : never;
			type ArrayMappedKeys<T> = T extends readonly unknown[] ? { [K in keyof T]: ` + "`idx_${K}`" + ` } : never;
			type SafeTemplate<T> = T extends string | number ? ` + "`v_${T}`" + ` : never;

			type R1 = NakedNarrow<"hi">;
			type R2 = TupleNarrow<"hi">;
			type R3 = ExprNarrow<{ k: "hi" }>;
			type R4 = ArrayMappedKeys<[number, string]>;
			type R5 = SafeTemplate<42>;
			declare const r1: R1;
			declare const r2: R2;
			declare const r3: R3;
			declare const r4: R4;
			declare const r5: R5;
			void r1; void r2; void r3; void r4; void r5;
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_ok(t, &res, "deferred_branch_narrowing_positive")
	}

	// Negative deferred branch cases: errors inside uninstantiated conditional branches MUST be caught!
	{
		res := _w3_check(`
			type BadBranch1<T> = T extends number ? Uppercase<T> : never;
			type BadBranch2<T> = [T] extends [number] ? Uppercase<T> : never;
			type BadBranch3<T> = T extends object ? ` + "`${T}`" + ` : never;
			export type Keep = BadBranch1<string> | BadBranch2<string> | BadBranch3<string>;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _w3_count_code(&res, diag.DIAG_T_TYPE_ARG_CONSTRAINT), 2)
		testing.expect_value(t, _w3_count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 1)
	}

	// Concrete conditional branch must NOT double-report when both declaration check and instantiation run.
	{
		res := _w3_check(`
			type ConcreteBad = number extends string ? Uppercase<number> : string;
			declare const x: ConcreteBad;
			void x;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _w3_count_code(&res, diag.DIAG_T_TYPE_ARG_CONSTRAINT), 1)
	}

	// Zod-style `Flatten<Omit<T, U[number]>>` + `DeepPartial` + `PathKeys` regressions must stay 0 errors.
	{
		res := _w3_check(`
			type EnumLike = { readonly [k: string]: string | number };
			type MyOmit<T, K extends keyof T> = Pick<T, Exclude<keyof T, K>>;
			type Flatten<T> = { [k in keyof T]: T[k] };
			interface EnumBox<T extends EnumLike> {
				exclude<const U extends readonly (keyof T)[]>(values: U): EnumBox<Flatten<MyOmit<T, U[number]>>>;
			}

			type PathKeys<T> = T extends object
				? { [K in keyof T & string]: T[K] extends object ? K | ` + "`${K}.${PathKeys<T[K]>}`" + ` : K }[keyof T & string]
				: never;

			type DeepPartial<T> = T extends { shape: infer Shape extends Record<string, unknown> }
				? { [K in keyof Shape]: Shape[K] }
				: T;

			declare const eb: EnumBox<{ A: "a"; B: 1 }>;
			declare const pk: PathKeys<{ a: { b: number }; c: string }>;
			declare const dp: DeepPartial<{ shape: { x: number } }>;
			void eb; void pk; void dp;
		`)
		defer check_memory_result_destroy(&res)
		_w3_expect_ok(t, &res, "zod_flatten_omit_pathkeys_deeppartial_regressions")
	}
}
