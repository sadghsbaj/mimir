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
