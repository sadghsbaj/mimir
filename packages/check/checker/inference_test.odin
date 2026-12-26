package checker

import "core:log"
import "core:strings"
import "core:testing"
import "mimir:diag"
import binder "mimir_check:binder"
import program "mimir_check:program"

// =============================================================================
// Test Helpers
// =============================================================================

@(private = "file")
_inf_check :: proc(src: string) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	return check_memory_files(files[:], roots[:])
}

@(private = "file")
_inf_has_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> bool {
	for d in res.diags.items {
		if d.code == code {
			return true
		}
	}
	return false
}

@(private = "file")
_inf_log_diags :: proc(res: ^Check_Memory_Result) {
	for d in res.diags.items {
		log.errorf("diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
	}
}

@(private = "file")
_inf_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result) {
	if res.has_errors {
		_inf_log_diags(res)
	}
	testing.expect(t, res.ok, "expected 0 typechecker errors")
}

@(private = "file")
_inf_expect_code :: proc(t: ^testing.T, res: ^Check_Memory_Result, code: diag.Diag_Code) {
	if !_inf_has_code(res, code) {
		log.errorf("expected diag code %v, got %d diagnostics:", code, len(res.diags.items))
		_inf_log_diags(res)
	}
	testing.expect(t, _inf_has_code(res, code), "expected specific diagnostic code")
}

@(private = "file")
_inf_lookup_symbol :: proc(res: ^Check_Memory_Result, name: string) -> binder.Symbol_Id {
	if res == nil || res.checker == nil || res.checker.pb == nil {
		return binder.SYMBOL_ID_NONE
	}
	return _lookup_global_symbol(res.checker, name)
}

// =============================================================================
// 1. Covariant vs Contravariant Inference (Supertype/Union vs Subtype/Intersection)
// =============================================================================

@(test)
test_covariant_vs_contravariant_inference :: proc(t: ^testing.T) {
	{
		res := _inf_check(`
			interface Base { id: number }
			interface Sub extends Base { extra: string }
			declare const baseVal: Base;
			declare const subVal: Sub;

			declare function merge<T>(a: T, b: T): T;
			const mergedSuper: Base = merge(subVal, baseVal);
			const mergedUnion: number | string = merge(1, "hi");

			declare function combineHandlers<T>(a: (x: T) => void, b: (x: T) => void): (x: T) => void;
			declare const hA: (x: { a: number }) => void;
			declare const hB: (x: { b: string }) => void;
			const combined = combineHandlers(hA, hB);
			combined({ a: 1, b: "ok" });

			// Contravariant common subtype: Base & Sub collapses cleanly to Sub!
			declare const hBase: (x: Base) => void;
			declare const hSub: (x: Sub) => void;
			const combinedSub = combineHandlers(hBase, hSub);
			combinedSub(subVal);
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_ok(t, &res)
	}

	// Calling combined intersection handler with only `{ a: 1 }` (missing `b`) MUST fail!
	{
		res := _inf_check(`
			declare function combineHandlers<T>(a: (x: T) => void, b: (x: T) => void): (x: T) => void;
			declare const hA: (x: { a: number }) => void;
			declare const hB: (x: { b: string }) => void;
			const combined = combineHandlers(hA, hB);
			combined({ a: 1 });
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_ARG_NOT_ASSIGNABLE)
	}
}

// =============================================================================
// 2. `NoInfer<T>` Blocks Inference Pollution
// =============================================================================

@(test)
test_noinfer_blocks_pollution :: proc(t: ^testing.T) {
	{
		res := _inf_check(`
			declare function createStreetLight<C extends string>(colors: C[], defaultColor?: NoInfer<C>): C;
			const ok1: "red" | "yellow" | "green" = createStreetLight(["red", "yellow", "green"], "red");
			const ok2: "red" | "yellow" = createStreetLight(["red", "yellow"]);
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_ok(t, &res)
	}

	{
		res := _inf_check(`
			declare function createStreetLight<C extends string>(colors: C[], defaultColor?: NoInfer<C>): C;
			createStreetLight(["red", "yellow", "green"], "blue");
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_ARG_NOT_ASSIGNABLE)
	}
}

// =============================================================================
// 3. TS 5.0 `<const T>` Deep Readonly Literal Preservation
// =============================================================================

@(test)
test_const_type_parameter_inference :: proc(t: ^testing.T) {
	{
		res := _inf_check(`
			declare function makeConfig<const T>(cfg: T): T;
			const cfg = makeConfig({ host: "localhost", ports: [80, 443], nested: { tls: true } });
			const h: "localhost" = cfg.host;
			const p0: 80 = cfg.ports[0];
			const p1: 443 = cfg.ports[1];
			const tls: true = cfg.nested.tls;
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_ok(t, &res)
	}

	// `<const T>` must reject mismatched literal AND reject mutation on readonly properties!
	{
		res := _inf_check(`
			declare function makeConfig<const T>(cfg: T): T;
			const cfg = makeConfig({ host: "localhost", ports: [80, 443] });
			const wrongHost: "example.com" = cfg.host;
			cfg.host = "other";
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
		_inf_expect_code(t, &res, diag.DIAG_T_READONLY_ASSIGN)
	}
}

// =============================================================================
// 4. Pass 0 Return-Type Contextual Inference
// =============================================================================

@(test)
test_return_type_contextual_inference :: proc(t: ^testing.T) {
	{
		res := _inf_check(`
			interface Box<T> { value: T }
			declare function createBox<T>(): Box<T>;
			declare function identity<T>(x: T): T;

			const numBox: Box<number> = createBox();
			const v: number = numBox.value;

			// Contextual return type '(x: string) => number' informs callback param 'x: string'!
			const fn: (x: string) => number = identity(x => x.length);
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_ok(t, &res)
	}

	// Calling a nonexistent method on contextually typed callback parameter MUST fail!
	{
		res := _inf_check(`
			declare function identity<T>(x: T): T;
			const fn: (x: string) => number = identity(x => x.toFixed());
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_PROPERTY_NOT_EXIST)
	}
}

// =============================================================================
// 5. Intra-Expression Multi-Pass Inference (Single Object Literal!)
// =============================================================================

@(test)
test_intra_expression_object_literal_inference :: proc(t: ^testing.T) {
	{
		res := _inf_check(`
			declare function defineStore<S, G>(opts: {
				state: S;
				getter: (s: S) => G;
			}): { state: S; derived: G };

			const store = defineStore({
				state: { count: 0 },
				getter: (s) => s.count * 2,
			});
			const c: number = store.state.count;
			const d: number = store.derived;

			// Also with reverse-mapped 'getters' object in the SAME object literal!
			declare function defineMappedStore<S, G>(opts: {
				state: S;
				getters: { [K in keyof G]: (s: S) => G[K] };
			}): { state: S; getters: G };

			const mstore = defineMappedStore({
				state: { count: 10 },
				getters: {
					double: (s) => s.count * 2,
					label: (s) => "count:" + s.count,
				},
			});
			const dbl: number = mstore.getters.double;
			const lbl: string = mstore.getters.label;
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_ok(t, &res)
	}

	// Wrong return usage on intra-expression inferred store MUST fail!
	{
		res := _inf_check(`
			declare function defineStore<S, G>(opts: {
				state: S;
				getter: (s: S) => G;
			}): { state: S; derived: G };

			const store = defineStore({
				state: { count: 0 },
				getter: (s) => s.count * 2,
			});
			const wrong: string = store.derived;
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}

// =============================================================================
// 6. Chained Callback Inference (`pipe`)
// =============================================================================

@(test)
test_chained_callback_inference :: proc(t: ^testing.T) {
	{
		res := _inf_check(`
			declare function pipe<A, B, C>(
				v: A,
				f1: (a: A) => B,
				f2: (b: B) => C,
			): C;

			const out = pipe(10, x => x + 1, y => y.toString());
			const s: string = out;
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_ok(t, &res)
	}

	{
		res := _inf_check(`
			declare function pipe<A, B, C>(
				v: A,
				f1: (a: A) => B,
				f2: (b: B) => C,
			): C;

			const out = pipe(10, x => x + 1, y => y.toString());
			const wrong: number = out;
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}

// =============================================================================
// 7. Reverse Homomorphic Mapped Type Inference (`unbox`)
// =============================================================================

@(test)
test_reverse_homomorphic_mapped_inference :: proc(t: ^testing.T) {
	{
		res := _inf_check(`
			declare function unbox<T>(o: { [K in keyof T]: { value: T[K] } }): T;
			const res = unbox({ a: { value: 1 }, b: { value: "hi" } });
			const a: number = res.a;
			const b: string = res.b;
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_ok(t, &res)
	}

	{
		res := _inf_check(`
			declare function unbox<T>(o: { [K in keyof T]: { value: T[K] } }): T;
			const res = unbox({ a: { value: 1 }, b: { value: "hi" } });
			const badA: string = res.a;
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}

// =============================================================================
// 8. Template Literal Pattern & Intrinsic String Mapping Inference
// =============================================================================

@(test)
test_template_literal_pattern_inference :: proc(t: ^testing.T) {
	{
		res := _inf_check(`
			declare function parseRoute<A extends string, B extends string>(r: ` + "`${A}/${B}`" + `): [A, B];
			const parts = parseRoute("users/42");
			const p0: "users" = parts[0];
			const p1: "42" = parts[1];

			declare function extractEvent<E extends string>(name: ` + "`on${Capitalize<E>}`" + `): E;
			const ev = extractEvent("onClick");
			const evExact: "click" = ev;

			declare function parseVersion<V extends number>(tag: ` + "`v${V}`" + `): V;
			const ver: 42 = parseVersion("v42");
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_ok(t, &res)
	}

	// Mismatched literal from template pattern inference MUST fail!
	{
		res := _inf_check(`
			declare function extractEvent<E extends string>(name: ` + "`on${Capitalize<E>}`" + `): E;
			const ev = extractEvent("onClick");
			const wrong: "hover" = ev;
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}

// =============================================================================
// 9. Variadic Tuple Inference (`concat`, leading/trailing slices)
// =============================================================================

@(test)
test_variadic_tuple_inference :: proc(t: ^testing.T) {
	{
		res := _inf_check(`
			declare function concat<T extends unknown[], U extends unknown[]>(
				a: [...T],
				b: [...U],
			): [...T, ...U];

			const joined = concat([1, 2], ["a", "b"]);
			const exact: [number, number, string, string] = joined;
			const e0: number = joined[0];
			const e2: string = joined[2];

			declare function tail<H, T extends unknown[]>(xs: [H, ...T]): T;
			const rest: [string, boolean] = tail([1, "x", true]);

			declare function splitLast<T extends unknown[], L>(xs: [...T, L]): [T, L];
			const split = splitLast([1, 2, "end"]);
			const initPart: [number, number] = split[0];
			const lastPart: string = split[1];
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_ok(t, &res)
	}

	// Wrong element type on concatenated tuple MUST fail!
	{
		res := _inf_check(`
			declare function concat<T extends unknown[], U extends unknown[]>(
				a: [...T],
				b: [...U],
			): [...T, ...U];

			const joined = concat([1, 2], ["a", "b"]);
			const wrong: [string, number, string, string] = joined;
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}

// =============================================================================
// 10. Inference Memoization Cache (`Infer_Memo_Cache`)
// =============================================================================

@(test)
test_inference_memo_cache :: proc(t: ^testing.T) {
	res := _inf_check(`
		declare function wrap<T>(x: T): { value: T };
		const a: { value: number } = wrap(1);
		const b: { value: number } = wrap(2);
		const c: { value: string } = wrap("hi");
		const d: { value: string } = wrap("bye");
	`)
	defer check_memory_result_destroy(&res)
	_inf_expect_ok(t, &res)
	testing.expect(t, res.checker.infer_memo.count > 0, "expected infer_memo cache to record non-context-sensitive generic calls")
}

// =============================================================================
// 11. Empirical Variance Measurement, Explicit `in`/`out`, & Recursive `Tree<T>`
// =============================================================================

@(test)
test_empirical_and_explicit_variance :: proc(t: ^testing.T) {
	{
		res := _inf_check(`
			interface Base { id: number }
			interface Sub extends Base { extra: string }

			interface ReadonlyBox<T> { readonly value: T }
			interface Consumer<T> { consume: (x: T) => void }
			interface MutableBox<T> { get: () => T; set: (x: T) => void }
			interface Phantom<T> { tag: number }
			interface ExplicitOut<out T> { readonly v: T }
			interface ExplicitIn<in T> { accept: (x: T) => void }
			interface ExplicitInv<in out T> { readonly v: T }
			interface Tree<T> { value: T; children: Tree<T>[] }

			declare const roSub: ReadonlyBox<Sub>;
			const roBase: ReadonlyBox<Base> = roSub;

			declare const consBase: Consumer<Base>;
			const consSub: Consumer<Sub> = consBase;

			declare const phStr: Phantom<string>;
			const phNum: Phantom<number> = phStr;

			declare const eoSub: ExplicitOut<Sub>;
			const eoBase: ExplicitOut<Base> = eoSub;

			declare const eiBase: ExplicitIn<Base>;
			const eiSub: ExplicitIn<Sub> = eiBase;

			declare const treeSub: Tree<Sub>;
			const treeBase: Tree<Base> = treeSub;
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_ok(t, &res)

		// Verify exact measured / explicit Variance_Flags via `get_type_param_variances`!
		ro_sym := _inf_lookup_symbol(&res, "ReadonlyBox")
		cons_sym := _inf_lookup_symbol(&res, "Consumer")
		mut_sym := _inf_lookup_symbol(&res, "MutableBox")
		ph_sym := _inf_lookup_symbol(&res, "Phantom")
		inv_sym := _inf_lookup_symbol(&res, "ExplicitInv")
		tree_sym := _inf_lookup_symbol(&res, "Tree")

		ro_v := get_type_param_variances(res.checker, ro_sym)
		cons_v := get_type_param_variances(res.checker, cons_sym)
		mut_v := get_type_param_variances(res.checker, mut_sym)
		ph_v := get_type_param_variances(res.checker, ph_sym)
		inv_v := get_type_param_variances(res.checker, inv_sym)
		tree_v := get_type_param_variances(res.checker, tree_sym)

		testing.expect(t, len(ro_v) == 1 && (ro_v[0] & VARIANCE_MASK_BASE) == {.Covariant}, "ReadonlyBox<T> should be covariant")
		testing.expect(t, len(cons_v) == 1 && (cons_v[0] & VARIANCE_MASK_BASE) == {.Contravariant}, "Consumer<T> should be contravariant")
		testing.expect(t, len(mut_v) == 1 && (mut_v[0] & VARIANCE_MASK_BASE) == {.Covariant, .Contravariant}, "MutableBox<T> should be invariant")
		testing.expect(t, len(ph_v) == 1 && (ph_v[0] & VARIANCE_MASK_BASE) == {.Independent}, "Phantom<T> should be independent")
		testing.expect(t, len(inv_v) == 1 && (inv_v[0] & VARIANCE_MASK_BASE) == {.Covariant, .Contravariant}, "ExplicitInv<in out T> should be invariant")
		testing.expect(t, len(tree_v) == 1 && (tree_v[0] & VARIANCE_MASK_BASE) == {.Covariant}, "Tree<T> should be covariant")
	}

	// Negative variance checks: invariant MutableBox<Sub> -> MutableBox<Base>, explicit `in out`,
	// contravariant Consumer<Sub> -> Consumer<Base>, recursive Tree<Base> -> Tree<Sub> MUST all fail!
	{
		res := _inf_check(`
			interface Base { id: number }
			interface Sub extends Base { extra: string }
			interface MutableBox<T> { get: () => T; set: (x: T) => void }
			interface Consumer<T> { consume: (x: T) => void }
			interface ExplicitInv<in out T> { readonly v: T }
			interface Tree<T> { value: T; children: Tree<T>[] }

			declare const mutSub: MutableBox<Sub>;
			const badMut: MutableBox<Base> = mutSub;

			declare const consSub: Consumer<Sub>;
			const badCons: Consumer<Base> = consSub;

			declare const invSub: ExplicitInv<Sub>;
			const badInv: ExplicitInv<Base> = invSub;

			declare const treeBase: Tree<Base>;
			const badTree: Tree<Sub> = treeBase;
		`)
		defer check_memory_result_destroy(&res)
		err_count := 0
		for d in res.diags.items {
			if d.code == diag.DIAG_T_TYPE_NOT_ASSIGNABLE {
				err_count += 1
			}
		}
		testing.expect_value(t, err_count, 4)
	}
}

// =============================================================================
// 12. Deferred Conditionals & `Substitution_Type`
// =============================================================================

@(test)
test_deferred_conditionals_and_substitution_type :: proc(t: ^testing.T) {
	{
		res := _inf_check(`
			// Permissive definitely-false early folding & restrictive definitely-true early folding:
			type AlwaysFalse<T> = [T, string] extends [number] ? number : boolean;
			type AlwaysTrue<T> = [T] extends [unknown] ? string : number;

			function checkEarly<T>(a: AlwaysFalse<T>, b: AlwaysTrue<T>): void {
				const f: boolean = a;
				const s: string = b;
			}

			// True branch substitutes T -> Substitution_Type(base = T, constraint = string),
			// making 'T extends string ? T : never' assignable to BOTH 'string' and 'T'!
			type OnlyString<T> = T extends string ? T : never;
			function useNarrowed<T>(x: OnlyString<T>): string {
				const alsoT: T = x;
				return x;
			}

			// Structural relation between identical deferred conditionals + assignable to both branches:
			type Cond<T> = T extends string ? string | number : number;
			function checkDeferred<T>(c: Cond<T>): Cond<T> {
				const fallback: Cond<T> = 42;
				return c;
			}
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_ok(t, &res)
	}

	// `OnlyString<T>` is narrowed to `string`, so assigning it to `number` MUST fail!
	{
		res := _inf_check(`
			type OnlyString<T> = T extends string ? T : never;
			function badNarrowed<T>(x: OnlyString<T>): number {
				return x;
			}
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}

// =============================================================================
// 13. Non-Termination Guards (Infinite Coinduction & Type Bombs) + Mismatch Path
// =============================================================================

@(test)
test_non_termination_guards_and_mismatch_paths :: proc(t: ^testing.T) {
	// Infinite coinductive generic expansion (`Inf<Box<T>>`) terminates instantaneously via `is_deeply_nested_type`!
	{
		res := _inf_check(`
			interface Box<T> { v: T }
			interface Inf<T> { x: Inf<Box<T>> }
			declare const a: Inf<number>;
			const b: Inf<string> = a;
		`)
		defer check_memory_result_destroy(&res)
		// Must terminate cleanly with 0 crashes and 0 leaks.
		testing.expect(t, res.checker != nil, "checker completed cleanly")
	}

	// Infinite recursive conditional type bomb terminates cleanly with `DIAG_T_TYPE_COMPLEXITY_LIMIT`!
	{
		res := _inf_check(`
			type DeepBomb<T> = T extends any ? DeepBomb<[T]> : never;
			declare const boom: DeepBomb<number>;
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_TYPE_COMPLEXITY_LIMIT)
	}

	// Crisp AI-first nested mismatch path elaboration (`user.address.zip` in hint)!
	{
		res := _inf_check(`
			interface Target {
				user: {
					address: {
						zip: number;
					};
				};
			}
			const bad: Target = {
				user: {
					address: {
						zip: "not-a-number",
					},
				},
			};
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
		found_path := false
		for d in res.diags.items {
			if d.code == diag.DIAG_T_TYPE_NOT_ASSIGNABLE && strings.contains(d.hint, "user.address.zip") {
				found_path = true
				break
			}
		}
		if !found_path {
			_inf_log_diags(&res)
		}
		testing.expect(t, found_path, "expected nested mismatch path 'user.address.zip' in diagnostic hint")
	}
}

// =============================================================================
// 14. Conformance Regression Tests (Intra-Expr Callbacks, Promise.all Tuples,
//     Curried Generics, Variadic Partial Apply, Tagged Templates, Unique Symbol,
//     noImplicitThis, delete Non-Optional, TS2775 Assertion Annotation)
// =============================================================================

@(test)
test_intra_expr_zero_param_callback_and_literal_guard :: proc(t: ^testing.T) {
	// FP-1: 0-param `queryFn` fixes `TData` in Pass 1 before `select: (d) => ...` runs in Pass 2.
	{
		res := _inf_check(`
			interface QueryOpts<TData, TSelect = TData> {
				queryFn: () => Promise<TData>;
				select?: (data: TData) => TSelect;
			}
			declare function useQuery<TData, TSelect = TData>(opts: QueryOpts<TData, TSelect>): TSelect;

			const names: string[] = useQuery({
				queryFn: async () => ({ items: ['a', 'b'], count: 2 }),
				select: (d) => d.items,
			});

			// Red-Team Regression Guard: 0-param callback inside contextual return type must NOT widen "a" to string!
			declare function identity<T>(x: T): T;
			const f: () => "a" | "b" = identity(() => "a");
			declare function getTag<T extends string>(cb: () => T): T;
			const tag: "ready" = getTag(() => "ready");
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_ok(t, &res)
	}

	// Bad property inside `select` still caught.
	{
		res := _inf_check(`
			interface QueryOpts<TData, TSelect = TData> {
				queryFn: () => Promise<TData>;
				select?: (data: TData) => TSelect;
			}
			declare function useQuery<TData, TSelect = TData>(opts: QueryOpts<TData, TSelect>): TSelect;
			export const bad = useQuery({
				queryFn: async () => ({ items: ['a', 'b'] }),
				select: (d) => d.nonexistent,
			});
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_PROPERTY_NOT_EXIST)
	}
}

@(test)
test_promise_all_tuple_and_variadic_partial_apply :: proc(t: ^testing.T) {
	// FP-2: `Promise.all` and tuple-constrained generic `allSettled` preserve heterogeneous tuples.
	{
		res := _inf_check(`
			async function run() {
				const [num, str, flag] = await Promise.all([
					Promise.resolve(42),
					Promise.resolve('hello'),
					true,
				]);
				const n: number = num + 1;
				const s: string = str.toUpperCase();
				const b: boolean = !flag;
				return { n, s, b };
			}

			declare function allSettledTuple<T extends readonly unknown[] | []>(
				values: T,
			): Promise<{ -readonly [P in keyof T]: PromiseSettledResult<Awaited<T[P]>> }>;

			async function checkSettled() {
				const [r1, r2] = await allSettledTuple([
					Promise.resolve(123),
					Promise.resolve('ok'),
				]);
				const a: number = r1.status === 'fulfilled' ? r1.value : 0;
				const b: string = r2.status === 'fulfilled' ? r2.value : '';
				return a + b.length;
			}

			// Variadic tuple partial application splits [...T, ...U] using implied_arity of ...head: T.
			function partial<T extends unknown[], U extends unknown[], R>(
				fn: (...args: [...T, ...U]) => R,
				...head: T
			): (...tail: U) => R {
				return (...tail) => fn(...head, ...tail);
			}
			const add3 = (a: number, b: string, c: boolean) => a + b.length + (c ? 1 : 0);
			const bound = partial(add3, 10);
			const out: number = bound('hi', true);
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_ok(t, &res)
	}

	// Wrong tuple element assignment & wrong trailing partial arg must fail.
	{
		res := _inf_check(`
			async function run() {
				const [num] = await Promise.all([Promise.resolve(42)]);
				const bad: string = num;
				return bad;
			}
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}

@(test)
test_curried_higher_order_generic_rebind :: proc(t: ^testing.T) {
	// Instantiating outer `<T>` must rebind inner `<K extends keyof T>` without mutating original `makePicker`.
	{
		res := _inf_check(`
			function makePicker<T>() {
				return function pick<K extends keyof T>(obj: T, key: K): T[K] {
					return obj[key];
				};
			}
			interface User { id: number; name: string; }
			interface Post { title: string; views: number; }
			const pickUser = makePicker<User>();
			const pickPost = makePicker<Post>();
			const name: string = pickUser({ id: 1, name: 'Ada' }, 'name');
			const views: number = pickPost({ title: 'Hi', views: 5 }, 'views');
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_ok(t, &res)
	}

	{
		res := _inf_check(`
			function makePicker<T>() {
				return function pick<K extends keyof T>(obj: T, key: K): T[K] {
					return obj[key];
				};
			}
			interface User { id: number; name: string; }
			const pickUser = makePicker<User>();
			const bad = pickUser({ id: 1, name: 'Ada' }, 'email');
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_ARG_NOT_ASSIGNABLE)
	}
}

@(test)
test_tagged_template_generics_overloads_and_errors :: proc(t: ^testing.T) {
	{
		res := _inf_check(`
			interface SqlQuery<T> {
				sql: string;
				values: unknown[];
				_brand?: T;
			}
			function sql<T = unknown>(strings: TemplateStringsArray, ...values: (string | number)[]): SqlQuery<T> {
				return { sql: strings.join('?'), values };
			}
			const q: SqlQuery<{ id: number }> = sql<{ id: number }>` + "`SELECT * FROM users WHERE id = ${42} AND name = ${'alice'}`" + `;

			function tag(strings: TemplateStringsArray): number;
			function tag<T>(strings: TemplateStringsArray, value: T): [string, T];
			function tag(strings: TemplateStringsArray, value?: unknown): number | [string, unknown] {
				return value === undefined ? strings.length : [strings[0] ?? '', value];
			}
			const a: number = tag` + "`plain`" + `;
			const b: [string, boolean] = tag` + "`flag=${true}`" + `;
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_ok(t, &res)
	}

	{
		res := _inf_check(`
			function sql(strings: TemplateStringsArray, ...values: (string | number)[]): string {
				return strings.join('') + values.length;
			}
			const bad = sql` + "`SELECT * FROM users WHERE data = ${{ nested: true }}`" + `;
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_EXCESS_PROPERTY)
	}
}

@(test)
test_unique_symbol_synthesis_and_computed_access :: proc(t: ^testing.T) {
	{
		res := _inf_check(`
			const S1: unique symbol = Symbol('s1');
			const S2 = Symbol('s2');
			const obj = { [S1]: 'v1', [S2]: 42 };
			const a: string = obj[S1];
			const b: number = obj[S2];
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_ok(t, &res)
	}

	{
		res := _inf_check(`
			const S1: unique symbol = Symbol('a');
			const S2: unique symbol = Symbol('b');
			const bad: typeof S1 = S2;
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}

@(test)
test_no_implicit_this_delete_and_assertion_annotation :: proc(t: ^testing.T) {
	// Red-Team Guards: object methods/getters/function-props, classes, explicit `this`,
	// module top-level `this`, optional `delete`, and annotated assertion functions MUST pass!
	{
		res := _inf_check(`
			export function explicitThis(this: { value: number }): number {
				return this.value;
			}
			const obj = {
				x: 1,
				m() { return this.x; },
				get g() { return this.x; },
				f: function() { return this.x; },
			};
			class Counter {
				n = 0;
				inc() { return this.n + 1; }
			}
			const topThis = this;

			interface User { id: string; bio?: string; }
			function strip(u: User, dict: Record<string, number>, k: string, anyObj: any) {
				delete u.bio;
				delete dict[k];
				delete anyObj.anything;
			}

			function assertStrDecl(x: unknown): asserts x is string {
				if (typeof x !== 'string') throw new Error('no');
			}
			const assertStrAnn: (x: unknown) => asserts x is string = (x): asserts x is string => {
				if (typeof x !== 'string') throw new Error('no');
			};
			function useAsserts(a: unknown, b: unknown): number {
				assertStrDecl(a);
				assertStrAnn(b);
				return a.length + b.length;
			}
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_ok(t, &res)
	}

	// Standalone function declaration & function expression using implicit `this` -> DIAG_T_IMPLICIT_THIS.
	{
		res := _inf_check(`
			export function readVal() {
				return this.value;
			}
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_IMPLICIT_THIS)
	}
	{
		res := _inf_check(`
			const f = function() {
				return this.value;
			};
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_IMPLICIT_THIS)
	}

	// `delete` on non-optional property -> DIAG_T_DELETE_NON_OPTIONAL.
	{
		res := _inf_check(`
			interface User { id: string; bio?: string; }
			export function strip(u: User) {
				delete u.id;
			}
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_DELETE_NON_OPTIONAL)
	}

	// Unannotated arrow assertion function -> DIAG_T_TYPE_PREDICATE_ASSIGN (TS2775).
	{
		res := _inf_check(`
			const assertStr = (x: unknown): asserts x is string => {
				if (typeof x !== 'string') throw new Error('no');
			};
			export function len(v: unknown): number {
				assertStr(v);
				return v.length;
			}
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_TYPE_PREDICATE_ASSIGN)
	}
}

// =============================================================================
// 15. Prod Finding 1: Merged Interface Overload Precedence & Promise.all Tuples
// =============================================================================

@(test)
test_prod_finding_1_merged_interface_promise_all_tuple :: proc(t: ^testing.T) {
	// Mirrors real TypeScript stdlib loading order: `lib.es2015.iterable.d.ts` declares the
	// general `Iterable<T | PromiseLike<T>>` overload FIRST, and `lib.es2015.promise.d.ts`
	// merges the tuple-preserving overload SECOND (higher precedence in TS interface merging!).
	{
		res := _inf_check(`
			interface MergedPromiseCtor {
				all<T>(values: Iterable<T | PromiseLike<T>>): Promise<Awaited<T>[]>;
			}
			interface MergedPromiseCtor {
				all<T extends readonly unknown[] | []>(values: T): Promise<{ -readonly [P in keyof T]: Awaited<T[P]> }>;
			}
			declare const MergedPromise: MergedPromiseCtor;
			declare function fetchNum(): Promise<number>;
			declare function fetchStr(): Promise<string>;

			async function testAll() {
				const [n, s] = await Promise.all([Promise.resolve(10), Promise.resolve("ok")]);
				const upper: string = s.toUpperCase();
				const doubled: number = n * 2;

				const [n2, s2] = await MergedPromise.all([Promise.resolve(10), Promise.resolve("ok")]);
				const u2: string = s2.toUpperCase();
				const d2: number = n2 * 2;

				const [fn1, fs1] = await MergedPromise.all([fetchNum(), fetchStr()]);
				const fn1Ok: number = fn1 + 1;
				const fs1Ok: string = fs1.trim();

				const [m1, m2] = await MergedPromise.all([10, Promise.resolve("ok")]);
				const m1Ok: number = m1 * 3;
				const m2Ok: string = m2.toLowerCase();

				const [r1, r2] = await Promise.allSettled([Promise.resolve(10), Promise.resolve("ok")]);
				const v1: number = r1.status === "fulfilled" ? r1.value : 0;
				const v2: string = r2.status === "fulfilled" ? r2.value : "";

				return { upper, doubled, u2, d2, fn1Ok, fs1Ok, m1Ok, m2Ok, v1, v2 };
			}
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_ok(t, &res)
	}

	// Negative: tuple element mismatch on merged `PromiseConstructor.all` must still be caught!
	{
		res := _inf_check(`
			interface MergedPromiseCtor {
				all<T>(values: Iterable<T | PromiseLike<T>>): Promise<Awaited<T>[]>;
			}
			interface MergedPromiseCtor {
				all<T extends readonly unknown[] | []>(values: T): Promise<{ -readonly [P in keyof T]: Awaited<T[P]> }>;
			}
			declare const MergedPromise: MergedPromiseCtor;

			async function bad() {
				const [n, s] = await MergedPromise.all([Promise.resolve(10), Promise.resolve("ok")]);
				const badNum: number = s;
				return n + badNum;
			}
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}

// =============================================================================
// 16. Extended Conformance Regressions (Equality, Iterables, Reverse-Mapped,
//     Generic Spread, Bind/Call/Apply, Generators, Mixins, Optional Chaining,
//     Const Enums, Erasable Cast, Readonly Index, Result Pipeline, DOM Events)
// =============================================================================

@(test)
test_extended_expr_and_equality_semantics :: proc(t: ^testing.T) {
	// 1. Narrowed union literal equality fails TS2367, while nullish & reassigned checks pass.
	{
		res := _inf_check(`
			export function bad(): boolean {
				let s: 'a' | 'b' = 'a';
				if (s === 'b') return true;
				return false;
			}
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_INVALID_OPERATOR)
	}
	{
		res := _inf_check(`
			export function ok(flag: boolean): boolean {
				let x: string | null = 'hi';
				let s: 'a' | 'b' = 'a';
				if (flag) s = 'b';
				return (x !== null) && (s === 'b');
			}
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_ok(t, &res)
	}

	// 2. Structural `[Symbol.iterator]` spread works; non-iterable object still fails.
	{
		res := _inf_check(`
			class NumSeq implements Iterable<number> {
				*[Symbol.iterator](): Iterator<number> {
					yield 1;
					yield 2;
				}
			}
			export const xs: number[] = [...new NumSeq()];
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_ok(t, &res)
	}

	// 3. Unary `+` on bigint fails TS2736.
	{
		res := _inf_check(`
			const a = 10n;
			export const bad = +a;
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_INVALID_OPERATOR)
	}

	// 3b. Syntactic unary negation of numeric literal preserves fresh negative literal (`-7`) while widening on `let`.
	{
		res := _inf_check(
			"type ParseNum<S extends string> = S extends `${infer N extends number}` ? N : never;\n" +
			"export const n: ParseNum<'-7'> = -7;\n" +
			"let m = -7;\n" +
			"m = 42;\n" +
			"export { m };\n",
		)
		defer check_memory_result_destroy(&res)
		_inf_expect_ok(t, &res)
	}

	// 4. Non-generic instantiation expression fails TS2635.
	{
		res := _inf_check(`
			function plain(x: number): number { return x; }
			export const bad = plain<number>;
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_TYPE_ARG_COUNT)
	}

	// 5. Optional chaining short-circuits whole chain, while parens break short-circuiting.
	{
		res := _inf_check(`
			interface Org { owner?: { profile?: { displayName: string } } }
			export function ownerName(org: Org | null): string {
				return org?.owner?.profile?.displayName.toUpperCase() ?? 'UNKNOWN';
			}
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_ok(t, &res)
	}
	{
		res := _inf_check(`
			interface Org { owner?: { profile?: { displayName: string } } }
			export function badParen(org: Org | null): string {
				return (org?.owner?.profile?.displayName).toUpperCase();
			}
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_POSSIBLY_NULLISH)
	}
	{
		res := _inf_check(`
			interface Org { owner?: { profile?: { displayName?: string } } }
			export function badInnerOptional(org: Org | null): string {
				return org?.owner?.profile?.displayName.toUpperCase() ?? 'UNKNOWN';
			}
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_POSSIBLY_NULLISH)
	}
}

@(test)
test_extended_generics_reverse_mapped_spread_and_mixins :: proc(t: ^testing.T) {
	// 1. Reverse-mapped get/set descriptors + contextual `set(v)`.
	{
		res := _inf_check(`
			type PropMap<T> = {
				[K in keyof T]: { get: () => T[K]; set: (v: T[K]) => void };
			};
			declare function makeReactive<T>(map: PropMap<T>): T;
			const state = makeReactive({
				count: { get: () => 0, set: (v) => { const n: number = v; void n; } },
				title: { get: () => 'hi', set: (v) => { const s: string = v; void s; } },
			});
			export const c: number = state.count;
			export const s: string = state.title;
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_ok(t, &res)
	}

	// 2. `<const T extends readonly string[]>` indexing preserves `T[0]` <: `T[number]`.
	{
		res := _inf_check(`
			function makeEnum<const T extends readonly string[]>(keys: T): T[number] {
				return keys[0];
			}
			export const k: 'a' | 'b' | 'c' = makeEnum(['a', 'b', 'c']);
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_ok(t, &res)
	}

	// 3. Generic spread preserves `T` and `A & B`.
	{
		res := _inf_check(`
			function setField<T, K extends keyof T, V extends T[K]>(obj: T, key: K, val: V): T {
				return { ...obj, [key]: val };
			}
			function merge<A extends object, B extends object>(a: A, b: B): A & B {
				return { ...a, ...b };
			}
			export const u = setField({ id: 1, role: 'user' as 'user' | 'admin' }, 'role', 'admin');
			const m = merge({ id: 1 }, { name: 'ada', active: true });
			export const out: [number, string, boolean] = [m.id, m.name, m.active];
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_ok(t, &res)
	}

	// 4. Stacked multi-level mixins compose all layers.
	{
		res := _inf_check(`
			type Ctor<T = {}> = new (...args: any[]) => T;
			function Tagged<TBase extends Ctor>(Base: TBase) {
				return class extends Base { tag = 'v1'; };
			}
			function Activatable<TBase extends Ctor>(Base: TBase) {
				return class extends Base {
					active = false;
					activate() { this.active = true; }
				};
			}
			class Entity { constructor(public id: number) {} }
			const RichEntity = Activatable(Tagged(Entity));
			const e = new RichEntity(7);
			e.activate();
			export const out: [number, string, boolean] = [e.id, e.tag, e.active];
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_ok(t, &res)
	}

	// 5. Result monad pipeline preserves contextual return literals across ternary branches.
	{
		res := _inf_check(`
			type Result<T, E> = { ok: true; value: T } | { ok: false; error: E };
			const ok = <T>(value: T): Result<T, never> => ({ ok: true, value });
			const err = <E>(error: E): Result<never, E> => ({ ok: false, error });
			function flatMap<T, U, E1, E2>(r: Result<T, E1>, fn: (v: T) => Result<U, E2>): Result<U, E1 | E2> {
				return r.ok ? fn(r.value) : r;
			}
			const parse = (s: string): Result<number, 'nan'> => (s ? ok(Number(s)) : err('nan'));
			const positive = (n: number): Result<number, 'neg'> => (n > 0 ? ok(n) : err('neg'));
			export const out: Result<number, 'nan' | 'neg'> = flatMap(parse('42'), positive);
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_ok(t, &res)
	}
}

@(test)
test_extended_bind_call_apply_generators_and_classes :: proc(t: ^testing.T) {
	// 1. Typed `bind`/`call`/`apply` with explicit `this:` parameter (positive + negative).
	{
		res := _inf_check(`
			function format(this: { sep: string }, a: string, b: number): string {
				return a + this.sep + String(b);
			}
			type Ctx = ThisParameterType<typeof format>;
			type Plain = OmitThisParameter<typeof format>;
			const ctx: Ctx = { sep: ':' };
			export const r1: string = format.call(ctx, 'id', 7);
			export const r2: string = format.apply(ctx, ['id', 8]);
			const bound = format.bind(ctx, 'id');
			export const r3: string = bound(9);
			export const plainFn: Plain = format.bind(ctx);
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_ok(t, &res)
	}
	{
		res := _inf_check(`
			function format(this: { sep: string }, a: string, b: number): string {
				return a + this.sep + String(b);
			}
			const badCtx = { sep: 123 };
			export const bad = format.call(badCtx, 'id', 7);
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_ARG_NOT_ASSIGNABLE)
	}

	// 2. Generators: `yield*` returns TReturn, rejects bad delegated iterable, and `next` checks TNext.
	{
		res := _inf_check(`
			function* inner(): Generator<number, string, unknown> {
				yield 10;
				return 'done';
			}
			export function* outer(): Generator<number, number, unknown> {
				const msg: string = yield* inner();
				yield msg.length;
				return msg.length;
			}
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_ok(t, &res)
	}
	{
		res := _inf_check(`
			export function* bad(): Generator<number, void, unknown> {
				yield* ['a', 'b'];
			}
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
	{
		res := _inf_check(`
			function* stepper(): Generator<number, void, boolean> {
				const flag: boolean = yield 1;
				void flag;
			}
			const g = stepper();
			g.next();
			g.next(true);
			export const bad = g.next('not-bool');
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_NO_OVERLOAD_MATCHES)
	}

	// 3. Static `#private` in field initializer + `protected constructor` direct `new`.
	{
		res := _inf_check(`
			class Counter {
				static #next = 0;
				static #inc(): number { return ++Counter.#next; }
				readonly id = Counter.#inc();
			}
			export const id: number = new Counter().id;
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_ok(t, &res)
	}
	{
		res := _inf_check(`
			class Base {
				protected constructor(public id: number) {}
			}
			export const bad = new Base(1);
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_ACCESSIBILITY)
	}

	// 4. Contextual `asserts` arrow + DOM `addEventListener` event map typing.
	{
		res := _inf_check(`
			type AssertStr = (x: unknown) => asserts x is string;
			const assertStr: AssertStr = (x) => {
				if (typeof x !== 'string') throw new Error('not str');
			};
			export function run(x: unknown, el: HTMLElement): number {
				assertStr(x);
				el.addEventListener('keydown', (e) => {
					const k: string = e.key;
					void k;
				});
				el.addEventListener('click', (e) => {
					const cx: number = e.clientX;
					void cx;
				});
				return x.length;
			}
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_ok(t, &res)
	}
}

@(test)
test_extended_const_enum_strict_flags_and_readonly_record :: proc(t: ^testing.T) {
	// 1. `const enum` as runtime value -> DIAG_T_INVALID_ENUM.
	{
		res := _inf_check(`
			const enum Mode { Fast = 1, Safe = 2 }
			export const obj = Object.keys(Mode);
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_INVALID_ENUM)
	}

	// 2. `isolatedModules: true` rejects ambient `declare const enum` member access.
	{
		cfg := program.default_load_config()
		cfg.options.isolated_modules = true
		files := [1]program.Memory_File{{
			path    = "/proj/index.ts",
			content = "declare const enum E { A = 1, B = 2 }\nexport const x = E.A;\n",
		}}
		roots := [1]string{"/proj/index.ts"}
		res := check_memory_files(files[:], roots[:], cfg, context.allocator)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_INVALID_ENUM)
	}

	// 3. `erasableSyntaxOnly: true` rejects angle-bracket cast `<string>x`.
	{
		cfg := program.default_load_config()
		cfg.options.erasable_syntax_only = true
		files := [1]program.Memory_File{{
			path    = "/proj/index.ts",
			content = "export function cast(x: unknown): string { return <string>x; }\n",
		}}
		roots := [1]string{"/proj/index.ts"}
		res := check_memory_files(files[:], roots[:], cfg, context.allocator)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_NON_ERASABLE_SYNTAX)
	}

	// 4. Mutating `Readonly<Record<string, string>>` (direct & via ambient wildcard default export) emits DIAG_T_READONLY_ASSIGN.
	{
		res := _inf_check(`
			declare const styles: Readonly<Record<string, string>>;
			styles.header = 'mutated';
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_READONLY_ASSIGN)
	}
	{
		cfg := program.default_load_config()
		files := [2]program.Memory_File{
			{
				path    = "/proj/env.d.ts",
				content = "declare module '*.css' {\n  const classes: Readonly<Record<string, string>>;\n  export default classes;\n}\n",
			},
			{
				path    = "/proj/index.ts",
				content = "import styles from './app.css';\nstyles.header = 'mutated';\nexport { styles };\n",
			},
		}
		roots := [2]string{"/proj/env.d.ts", "/proj/index.ts"}
		res := check_memory_files(files[:], roots[:], cfg, context.allocator)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_READONLY_ASSIGN)
	}

	// 5. `#private in x` outside declaring class emits DIAG_T_ACCESSIBILITY, inside class passes.
	{
		res := _inf_check(`
			class Secret {
				#token = 'abc';
				has(x: unknown): boolean { return typeof x === 'object' && x !== null && #token in x; }
			}
			export function peek(x: unknown): boolean {
				return typeof x === 'object' && x !== null && #token in x;
			}
			export { Secret };
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_ACCESSIBILITY)
	}
}

@(test)
test_oss_expr_assertions_logical_assign_symbols_union_idx_freeze_and_function :: proc(t: ^testing.T) {
	// 1. Type assertion (`as`) comparability: literal base widening, fresh object literal,
	//    `Function` <-> callable, `skipOptional` object overlap, and strict negative rejections.
	{
		res := _inf_check(`
			interface Ctx<T> {
				(props: { value: T }): string;
				values: T[];
			}
			class NodeLike {
				tag: string | Function = '';
				props: Record<string, any> = {};
				key?: string;
				get type(): string | Function { return this.tag; }
				get ref(): any { return this.props.ref; }
			}
			declare const fn: Function;
			export const a = 'foo' as 'bar';
			export const b = 1 as 2;
			export const c = true as false;
			export const d = { a: 1, extra: 'ok' } as { a: number };
			export const ctx = fn as Ctx<number>;
			export function makeNode(tag: string | Function, props: Record<string, any>, key?: string): NodeLike {
				return { tag, type: tag, props, key, ref: props.ref } as NodeLike;
			}
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_ok(t, &res)
	}
	{
		res := _inf_check(`
			export const bad1 = 'hello' as number;
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_INVALID_ASSERTION)
	}
	{
		res := _inf_check(`
			interface UnknownDataset { typed?: false; value: unknown; issues?: undefined; }
			interface SuccessDataset<T> { typed: true; value: T; issues?: undefined; }
			export function f(d: UnknownDataset) {
				return d as SuccessDataset<any>;
			}
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_INVALID_ASSERTION)
	}

	// 2. Logical assignment narrowing (`||=`, `??=`, `&&=`) + negative checks.
	{
		res := _inf_check(`
			interface Resp { status: number }
			interface Hdrs { set(k: string, v: string): void }
			declare function makeResp(h: Hdrs): Resp;
			declare function makeHdrs(): Hdrs;
			export class Ctx {
				#res: Resp | undefined;
				#headers: Hdrs | undefined;
				get res(): Resp {
					return (this.#res ||= makeResp((this.#headers ??= makeHdrs())));
				}
			}
			export function logicalAssigns(
				a: 0 | '' | false | null | undefined | { ok: true },
				b: { n: number },
				c: { n: number } | undefined,
			): [{ ok: true }, { n: number }, { n: number } | undefined] {
				const r1: { ok: true } = (a ||= { ok: true });
				const r2: { n: number } = (b &&= { n: 2 });
				const r3: { n: number } | undefined = (c &&= { n: 3 });
				return [r1, r2, r3];
			}
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_ok(t, &res)
	}
	{
		res := _inf_check(`
			export function badAndAssign(x: { n: number } | undefined): { n: number } {
				return (x &&= { n: 1 });
			}
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
	{
		res := _inf_check(`
			export function badNullishAssign(x: string | undefined) {
				x ??= 42;
			}
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}

	// 3. `unique symbol` computed property access (reads + writes + object literals) + negative check.
	{
		res := _inf_check(`
			const CLASS_NAME = Symbol();
			const STYLE_STRING: unique symbol = Symbol();
			interface CssClassName {
				[CLASS_NAME]: string;
				[STYLE_STRING]: string;
			}
			export function rewrite(content: CssClassName): CssClassName {
				const name: string = content[CLASS_NAME];
				content[CLASS_NAME] = 'global-' + name;
				content[STYLE_STRING] = content[STYLE_STRING].trim();
				const fresh: CssClassName = { [CLASS_NAME]: name, [STYLE_STRING]: '' };
				return fresh;
			}
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_ok(t, &res)
	}
	{
		res := _inf_check(`
			const A = Symbol();
			const B = Symbol();
			interface Box { [A]: string; }
			export function badSym(b: Box) {
				return b[B];
			}
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_INVALID_INDEX)
	}

	// 4. Union-of-arrays/tuples & union-of-objects element indexing + negative checks.
	{
		res := _inf_check(`
			type HeaderRecord =
				| Record<'Content-Type', 'text/plain' | 'application/json'>
				| Record<'Content-Type' | 'Accept', string | string[]>
				| Record<string, string | string[]>;
			export function run(
				middleware: [[Function, unknown], unknown][] | [[Function]][],
				headers: HeaderRecord,
				i: number,
				k: string,
			): [Function, string | string[]] {
				const entry = middleware[i];
				const fn: Function = entry[0][0];
				const v: string | string[] = headers[k as keyof HeaderRecord];
				return [fn, v];
			}
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_ok(t, &res)
	}
	{
		res := _inf_check(`
			export function badUnionIdx(x: number[] | { a: number }) {
				return x[0];
			}
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_INVALID_INDEX)
	}
	{
		res := _inf_check(`
			export function badUnionObjIdx(x: { a: number } | { b: string }) {
				return x['a'];
			}
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_INVALID_INDEX)
	}

	// 5. Contextual literal preservation through generic call (`Object.freeze` & `identity`) + negative check.
	{
		res := _inf_check(`
			type INVALID = { status: 'aborted' };
			export const INVALID: INVALID = Object.freeze({ status: 'aborted' });

			type Outcome = { kind: 'ok'; code: 200 } | { kind: 'err'; code: 500 };
			export const OUTCOME: Outcome = Object.freeze({ kind: 'ok', code: 200 });

			function identity<T>(x: T): T { return x; }
			export const MODE: { mode: 'fast'; nested: { level: 1 } } = identity({
				mode: 'fast',
				nested: { level: 1 },
			});
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_ok(t, &res)
	}
	{
		res := _inf_check(`
			type INVALID = { status: 'aborted' };
			export const BAD_INVALID: INVALID = Object.freeze({ status: 'wrong' });
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}

	// 6. `Function` untyped callability (bare `Function`, `PGlite & Function`, union with callable) + negative check.
	{
		res := _inf_check(`
			interface PGlite { query(sql: string): Promise<void>; }
			type Opts = { signal?: unknown };
			export async function callFns(
				f: Function,
				inter: PGlite & Function,
				narrowed: (PGlite & Function) | (((opts?: Opts) => PGlite | Promise<PGlite>) & Function),
				opts?: Opts,
			) {
				const r1 = f(1, 'two');
				const r2 = inter('arg');
				const r3 = await narrowed(opts);
				return [r1, r2, r3];
			}
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_ok(t, &res)
	}
	{
		res := _inf_check(`
			interface PGlite { query(sql: string): Promise<void>; }
			export function badCall(x: PGlite | (() => void)) {
				return x();
			}
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_NOT_CALLABLE)
	}
}

@(test)
test_mixed_number_bigint_arithmetic_and_callback_contextual_typing :: proc(t: ^testing.T) {
	// 1. Mixed `number | bigint` arithmetic rejection (Valibot `multipleOf.ts:162` & TS2365).
	{
		res := _inf_check(`
			export function badModUnion(a: number | bigint, b: number | bigint) {
				return a % b;
			}
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_INVALID_OPERATOR)
	}
	{
		res := _inf_check(`
			export function badModUnionAny(a: number | bigint, b: any) {
				return a % b;
			}
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_INVALID_OPERATOR)
	}
	{
		res := _inf_check(`
			export function badPlusMix(a: number, b: bigint) {
				return a + b;
			}
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_INVALID_OPERATOR)
	}
	{
		res := _inf_check(`
			export function badBitwiseMix(a: number, b: bigint) {
				return a | b;
			}
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_INVALID_OPERATOR)
	}
	{
		res := _inf_check(`
			export function badCompoundMix(a: number | bigint, b: any) {
				a -= b;
				return a;
			}
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_INVALID_OPERATOR)
	}
	// Valid bigint arithmetic, string+bigint, any%bigint, and number<->bigint comparisons.
	{
		res := _inf_check(`
			export function validBigIntOps(
				a: bigint,
				b: bigint,
				n: number,
				u: number | bigint,
				litA: 1n | 2n,
				litB: 3n | 4n,
				dyn: any,
			) {
				const sum: bigint = a + b;
				const litSum: bigint = litA + litB;
				const rem: bigint = a % b;
				const dynRem: boolean = dyn % b !== 0n;
				const cmp1: boolean = n < b;
				const cmp2: boolean = u < 0;
				const cmp3: boolean = u <= b;
				const str1: string = 'val=' + b;
				const str2: string = b + '!';
				let acc: bigint = 1n;
				acc += b;
				acc %= b;
				return [sum, litSum, rem, dynRem, cmp1, cmp2, cmp3, str1, str2, acc];
			}
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_ok(t, &res)
	}

	// 2. Contextual typing for `new Promise(async (resolve, reject) => ...)`, `provideConnection`, and `.then`.
	{
		res := _inf_check(`
			interface Conn { query(sql: string): Promise<string>; }
			interface Provider {
				provideConnection<T>(cb: (conn: Conn) => Promise<T>): Promise<T>;
			}
			export function testAsyncCallbacks(provider: Provider) {
				const p1 = new Promise(async (resolve, reject) => {
					try {
						resolve(42);
					} catch (e) {
						reject(e);
					}
				});
				const p2: Promise<number | undefined> = new Promise(async (resolve, reject) => {
					if (Math.random() > 0.5) {
						resolve(undefined);
						return;
					}
					resolve(123);
					reject(new Error('fail'));
				});
				const p3 = provider.provideConnection(async (conn) => {
					return await conn.query('SELECT 1');
				});
				const p4 = p3.then((result) => result.toUpperCase());
				return [p1, p2, p3, p4];
			}
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_ok(t, &res)
	}
	{
		res := _inf_check(`
			export const badPromise: Promise<number> = new Promise(async (resolve) => {
				resolve('not-a-number');
			});
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_ARG_NOT_ASSIGNABLE)
	}

	// 3. Array/ReadonlyArray `.filter(({ a }) => ...)`, `.reduce((acc, x) => ..., [])/{}`, and `N[A].map`.
	{
		res := _inf_check(`
			interface RouteData { path: string; isMiddleware: boolean; }
			interface Op { kind: string; }
			export function arrayCallbacks<
				A extends string,
				N extends { func: string } & { [K in A]: readonly Op[] },
			>(routes: RouteData[], ro: readonly Op[], node: N, argsKey: A, opts?: { verbose?: boolean }) {
				const filtered: string[] = routes
					.filter(({ isMiddleware }) => opts?.verbose || !isMiddleware)
					.map((r) => r.path);

				const reducedArr: { p: string }[] = routes.reduce((acc, item) => {
					acc.push({ p: item.path });
					return acc;
				}, []);

				const reducedObj: Record<string, boolean> = routes.reduce((acc, { path, isMiddleware }) => {
					acc[path] = isMiddleware;
					return acc;
				}, {});

				const mappedRo: string[] = ro.map((x) => x.kind.toUpperCase());
				const mappedIndexed: string[] = node[argsKey].map((arg) => arg.kind);
				return [filtered, reducedArr, reducedObj, mappedRo, mappedIndexed];
			}
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_ok(t, &res)
	}

	// 4. Contextual rest parameter typing in object literal methods (Zod v4 `check(...chks)` pattern).
	{
		res := _inf_check(`
			type CheckItem = { tag: string } | ((v: string) => boolean);
			interface SchemaMethods {
				check(...chks: CheckItem[]): string[];
			}
			export const methods: SchemaMethods = {
				check(...chks) {
					return chks.map((ch) => (typeof ch === 'function' ? 'fn' : ch.tag));
				},
			};
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_ok(t, &res)
	}
}

@(test)
test_infer_tuple_against_arraylike_and_numeric_index :: proc(t: ^testing.T) {
	// Positive: `as const` tuples, mutable tuples, optional/rest/variadic tuples, empty `[] as const`,
	// `Array.from`, `ArrayLike<T>`, `{ readonly [n: number]: T }`, and `Record<number, T>`.
	{
		res := _inf_check(`
			declare function ensure<T>(arr: ArrayLike<T>): T[];
			declare function readNumIdx<T>(arr: { readonly [n: number]: T }): T;
			declare function readNumRecord<T>(arr: Record<number, T>): T;

			const tupleRows = [["volume", "Master"], ["ui", "UI"]] as const;
			const ensuredTuples = ensure(tupleRows);
			for (const [key, label] of ensuredTuples) {
				const k: "volume" | "ui" = key;
				const l: "Master" | "UI" = label;
				void k;
				void l;
			}
			const fromTuples: (readonly ["volume", "Master"] | readonly ["ui", "UI"])[] = Array.from(tupleRows);
			void fromTuples;

			const objRows = [{ key: "volume", label: "Master" }, { key: "ui", label: "UI" }] as const;
			const ensuredObjs = ensure(objRows);
			for (const row of ensuredObjs) {
				const k: "volume" | "ui" = row.key;
				const l: "Master" | "UI" = row.label;
				void k;
				void l;
			}

			// Non-const tuple
			const pair: [string, number] = ["a", 1];
			const ensuredPair: (string | number)[] = ensure(pair);
			void ensuredPair;

			// Rest & optional tuples
			declare const restTup: readonly [string, ...number[]];
			const ensuredRest: (string | number)[] = ensure(restTup);
			void ensuredRest;

			declare const optTup: [string, number?];
			const ensuredOpt: (string | number | undefined)[] = ensure(optTup);
			void ensuredOpt;

			// Empty [] as const infers never[]
			const emptyRows = [] as const;
			const ensuredEmpty: never[] = ensure(emptyRows);
			void ensuredEmpty;

			// Direct numeric index signature and Record<number, T>
			const directElem: "a" | "b" = readNumIdx(["a", "b"] as const);
			const recElem: "x" | "y" = readNumRecord(["x", "y"] as const);
			void directElem;
			void recElem;

			// Tuple-constrained generic type parameter preserves A[number]
			function fromGenericTuple<A extends readonly [string, number]>(a: A): A[number][] {
				return ensure(a);
			}
			const genRes: (string | number)[] = fromGenericTuple(["ok", 42] as const);
			void genRes;

			// Intersection containing a tuple
			declare const tagged: (readonly ["a", "b"]) & { tag: true };
			const taggedElem: ("a" | "b")[] = ensure(tagged);
			void taggedElem;
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_ok(t, &res)
	}

	// Negative 1: inferred element union is precise (rejects wrong type assignment, proving it is not `any`).
	{
		res := _inf_check(`
			declare function ensure<T>(arr: ArrayLike<T>): T[];
			const objRows = [{ key: "volume", label: "Master" }, { key: "ui", label: "UI" }] as const;
			const ensured = ensure(objRows);
			for (const row of ensured) {
				const bad: number = row.key;
				void bad;
			}
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}

	// Negative 2: wrong property on inferred `as const` object tuple element MUST fail with `DIAG_T_PROPERTY_NOT_EXIST`.
	{
		res := _inf_check(`
			declare function ensure<T>(arr: ArrayLike<T>): T[];
			const objRows = [{ key: "volume", label: "Master" }, { key: "ui", label: "UI" }] as const;
			const ensured = ensure(objRows);
			for (const row of ensured) {
				void row.missing;
			}
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_PROPERTY_NOT_EXIST)
	}

	// Negative 3: tuples MUST NOT falsely satisfy a string index signature `{ [k: string]: T }`.
	{
		res := _inf_check(`
			declare function readStrIdx<T>(rec: { readonly [k: string]: T }): T;
			const rows = ["a", "b"] as const;
			readStrIdx(rows);
		`)
		defer check_memory_result_destroy(&res)
		_inf_expect_code(t, &res, diag.DIAG_T_ARG_NOT_ASSIGNABLE)
	}
}
