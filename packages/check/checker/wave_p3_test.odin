#+vet explicit-allocators
package checker

import "core:log"
import "core:testing"
import program "mimir_check:program"

@(private = "file", require_results)
_wp3_check :: proc(src: string) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	return check_memory_files(files[:], roots[:], program.DEFAULT_LOAD_CONFIG, context.allocator)
}

@(private = "file")
_wp3_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result) {
	if res.has_errors {
		for d in res.diags.items {
			log.errorf("unexpected diag code=%d tag=%s exp=%q got=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, !res.has_errors, "expected zero type errors")
}

// =============================================================================
// 1. O(1) `[X] extends [unknown|any] ? True : ...` Fast Path
// =============================================================================

@(test)
test_wave_p3_tuple_unknown_any_fast_path :: proc(t: ^testing.T) {
	// Positive: DrainOuterGeneric<T> (`[T] extends [unknown] ? T : never`), `[T] extends [any]`,
	// mutable -> readonly `[T] extends readonly [unknown]`, and deep nested chaining!
	res := _wp3_check(`
		type Drain<T> = [T] extends [unknown] ? T : never;
		type DrainAny<T> = [T] extends [any] ? T : never;
		type DrainRo<T> = [T] extends readonly [unknown] ? T : never;
		type DrainRoToRo<T> = readonly [T] extends readonly [unknown] ? T : never;

		type Nest<T> = Drain<{ item: T }>;
		type Deep<T> = Nest<Nest<Nest<Nest<Nest<Nest<Nest<Nest<T>>>>>>>>;

		function f<T>(x: Drain<T>, y: DrainAny<T>, z: DrainRo<T>, w: DrainRoToRo<T>, d: Deep<T>) {
			const a: T = x;
			const b: T = y;
			const c: T = z;
			const e: T = w;
			const inner: T = d.item.item.item.item.item.item.item.item;
			return [a, b, c, e, inner];
		}

		// Readonly tuple is NOT assignable to mutable [unknown] -> takes false branch (false).
		type RoNotMut<T> = readonly [T] extends [unknown] ? true : false;
		function checkRoNotMut<T>(v: RoNotMut<T>) {
			const fVal: false = v;
			return fVal;
		}
	`)
	defer check_memory_result_destroy(&res)
	_wp3_expect_ok(t, &res)

	// Negative 1: `readonly [T] extends [unknown] ? true : false` must NOT take true branch!
	neg1 := _wp3_check(`
		type RoNotMut<T> = readonly [T] extends [unknown] ? true : false;
		function bad<T>(v: RoNotMut<T>) {
			const tVal: true = v;
			return tVal;
		}
	`)
	defer check_memory_result_destroy(&neg1)
	testing.expect(t, neg1.has_errors, "readonly [T] must not satisfy mutable [unknown]")

	// Negative 2: `[T] extends [string] ? true : false` must stay deferred (not assignable to true or false).
	neg2 := _wp3_check(`
		type IsStr<T> = [T] extends [string] ? true : false;
		function bad<T>(v: IsStr<T>) {
			const tVal: true = v;
			return tVal;
		}
	`)
	defer check_memory_result_destroy(&neg2)
	testing.expect(t, neg2.has_errors, "[T] extends [string] must stay deferred for unconstrained T")
}

// =============================================================================
// 2. Mapped-Type Linear Construction & `as NameType` Collision Merging
// =============================================================================

@(test)
test_wave_p3_mapped_type_linear_and_as_remap_collision :: proc(t: ^testing.T) {
	// Positive: single-object homomorphic mapped types (no O(N^2) scan) + intersection dedup +
	// colliding `as NameType` key remapping merging value types and optional/readonly flags.
	res := _wp3_check(`
		interface WideObj {
			p01: number; p02: string; p03: boolean; p04: number; p05: string;
			p06: boolean; p07: number; p08: string; p09: boolean; p10: number;
			p11: string; p12: boolean; p13: number; p14: string; p15: boolean;
			readonly p16: number; p17?: string;
		}
		type PWide = Partial<WideObj>;
		type RWide = Required<WideObj>;
		const okP: PWide = { p01: 1, p16: 16 };
		const okR: RWide = {
			p01: 1, p02: "a", p03: true, p04: 4, p05: "b",
			p06: false, p07: 7, p08: "c", p09: true, p10: 10,
			p11: "d", p12: false, p13: 13, p14: "e", p15: true,
			p16: 16, p17: "req",
		};

		// Intersection homomorphic mapped type deduplicates overlapping keys cleanly.
		type InterMap = Partial<{ a: number; b: string } & { b: string; c: boolean }>;
		const okInter: InterMap = { a: 1, c: true };

		// Colliding as NameType remapping unions values and ORs optionality.
		type Collide<T> = { [K in keyof T as "merged"]: T[K] };
		type Merged = Collide<{ a: number; b?: string }>;
		const m1: Merged = {};
		const m2: Merged = { merged: 42 };
		const m3: Merged = { merged: "hi" };
		export { okP, okR, okInter, m1, m2, m3 };
	`)
	defer check_memory_result_destroy(&res)
	_wp3_expect_ok(t, &res)

	// Negative 1: wrong value type on homomorphic mapped object property must error.
	neg1 := _wp3_check(`
		interface WideObj { p01: number; p02: string; }
		const bad: Partial<WideObj> = { p01: "not-a-number" };
		export { bad };
	`)
	defer check_memory_result_destroy(&neg1)
	testing.expect(t, neg1.has_errors, "Partial<WideObj> must reject string for numeric p01")

	// Negative 2: wrong value type on colliding `as`-remapped property must error.
	neg2 := _wp3_check(`
		type Collide<T> = { [K in keyof T as "merged"]: T[K] };
		const bad: Collide<{ a: number; b: string }> = { merged: true };
		export { bad };
	`)
	defer check_memory_result_destroy(&neg2)
	testing.expect(t, neg2.has_errors, "colliding as-remapped prop must reject boolean for number | string")
}

// =============================================================================
// 3. Indexed Access into Deferred Mapped Type `{ [K in C]: Template }[K]`
// =============================================================================

@(test)
test_wave_p3_indexed_mapped_base_constraint :: proc(t: ^testing.T) {
	// Positive: Kysely `AnyCol` / `AnyColWithTbl` union, template literal reduction,
	// narrower `keyof DB[TB]` preservation, and nested mapped indexed access!
	res := _wp3_check(`
		type AnyCol<DB, TB extends keyof DB> = { [T in TB]: keyof DB[T] & string }[TB];
		type AnyColWithTbl<DB, TB extends keyof DB> = {
			[T in TB]: ` + "`${T & string}.${keyof DB[T] & string}`" + `;
		}[TB];
		type AliasedCol<DB, TB extends keyof DB> = ` + "`${AnyColWithTbl<DB, TB>} as ${string}`" + `;

		function parse(s: string) { return s.length; }
		function parseDotted(s: ` + "`${string}.${string}`" + `) { return s; }

		function f<DB, TB extends keyof DB>(
			lhs: AnyCol<DB, TB> | AnyColWithTbl<DB, TB>,
			col: AnyCol<DB, TB>,
			colTbl: AnyColWithTbl<DB, TB>,
			aliased: AliasedCol<DB, TB>,
		) {
			parse(lhs);
			parse(col);
			parse(colTbl);
			parse(aliased);
			parseDotted(colTbl);
			const keyOfTb: keyof DB[TB] = col;
			return keyOfTb;
		}

		// Nested indexed mapped type: { [A in K1]: { [B in K2]: Box<A, B> }[K2] }[K1] -> Box<K1, K2>.
		interface Box<A, B> { a: A; b: B }
		function fNested<K1 extends string, K2 extends number>(
			x: { [A in K1]: { [B in K2]: Box<A, B> }[K2] }[K1],
		) {
			const b: Box<K1, K2> = x;
			const s: string = b.a;
			const n: number = b.b;
			return [s, n];
		}
		export { f, fNested };
	`)
	defer check_memory_result_destroy(&res)
	_wp3_expect_ok(t, &res)

	// Negative 1: `AnyCol<DB, TB>` must NOT be assignable to `number`.
	neg1 := _wp3_check(`
		type AnyCol<DB, TB extends keyof DB> = { [T in TB]: keyof DB[T] & string }[TB];
		function bad<DB, TB extends keyof DB>(c: AnyCol<DB, TB>): number {
			return c;
		}
		export { bad };
	`)
	defer check_memory_result_destroy(&neg1)
	testing.expect(t, neg1.has_errors, "AnyCol<DB, TB> must not be assignable to number")

	// Negative 2: `AnyColWithTbl<DB, TB>` must NOT be assignable to a fixed-prefix template literal.
	neg2 := _wp3_check(`
		type AnyColWithTbl<DB, TB extends keyof DB> = {
			[T in TB]: ` + "`${T & string}.${keyof DB[T] & string}`" + `;
		}[TB];
		function bad<DB, TB extends keyof DB>(c: AnyColWithTbl<DB, TB>): ` + "`fixed.${string}`" + ` {
			return c;
		}
		export { bad };
	`)
	defer check_memory_result_destroy(&neg2)
	testing.expect(t, neg2.has_errors, "AnyColWithTbl<DB, TB> must not be assignable to fixed.${string}")
}

// =============================================================================
// 4. Deep Recursive Conditional `_resolve_branch_base_constraint` Completeness
// =============================================================================

@(test)
test_wave_p3_deep_recursive_conditional_base_constraints :: proc(t: ^testing.T) {
	// Positive: `.Type_Parameter`, `.Index`, `.Tuple`, `.Intersection`, `.Mapped` (array/tuple),
	// deep wrapper chains (16+ conditionals), and distributive conditional with deferred conditional check!
	res := _wp3_check(`
		type UnknownArray = readonly unknown[];
		type IsAny<T> = 0 extends 1 & T ? true : false;
		type IsNever<T> = [T] extends [never] ? true : false;

		// A. Index + Intersection + Type_Parameter -> PropertyKey (RequiredKeysOf / TargetOf pattern).
		type ReqKeys<O extends object> = IsAny<O> extends true
			? keyof O
			: O extends unknown
				? keyof { [K in keyof O as {} extends Pick<O, K> ? never : K]: never } & keyof O
				: never;
		type TargetOf<SourceKey extends PropertyKey, Map extends Record<PropertyKey, PropertyKey>> =
			SourceKey extends unknown
				? IsNever<SourceKey> extends true
					? SourceKey
					: Map[SourceKey]
				: never;
		type NeedPropKey<K extends PropertyKey> = K;
		type CheckReq<O extends object, M extends Record<PropertyKey, PropertyKey>> =
			NeedPropKey<TargetOf<ReqKeys<O>, M>>;

		// B. Tuple + Intersection recursive conditional (SplitMergeTuple pattern).
		type Tail<T extends UnknownArray> = T extends readonly [unknown, ...infer R] ? R : [];
		type SplitRec<T extends UnknownArray, P extends UnknownArray = []> = number extends T["length"]
			? Tail<T> extends infer R extends UnknownArray
				? R extends []
					? [P, T]
					: SplitRec<R, [...P, T[0]]>
				: never
			: [T, []];
		type SplitTuple<T extends UnknownArray> = number extends T["length"]
			? SplitRec<T> & {}
			: [T, []];
		type NeedParts<P extends [UnknownArray, UnknownArray]> = P;
		type CheckSplit<T extends UnknownArray> = NeedParts<SplitTuple<T>>;

		// C. Non-variadic Tuple preserves [U] <: [U] AND [U] <: [number]!
		function checkTupleTP<T, U extends number>(x: T extends string ? [U] : never) {
			const same: [U] = x;
			const wide: [number] = x;
			return [same, wide];
		}

		// D. Mapped over array/tuple inside conditional -> readonly unknown[].
		type MapArrCond<A extends UnknownArray> = number extends A["length"]
			? { [K in keyof A]: string }
			: A;
		type NeedArr<A extends UnknownArray> = A;
		type CheckMapArr<A extends UnknownArray> = NeedArr<MapArrCond<A>>;

		// E. Deep 16-level conditional chain (must NOT hit cutoff and poison number | unknown -> unknown).
		type DeepNum<N extends number> =
			IsAny<N> extends true ? number
			: IsNever<N> extends true ? never
			: N extends 0 ? 0
			: N extends 1 ? 1
			: N extends 2 ? 2
			: N extends 3 ? 3
			: N extends 4 ? 4
			: N extends 5 ? 5
			: N extends 6 ? 6
			: N extends 7 ? 7
			: N extends 8 ? 8
			: N extends 9 ? 9
			: N extends 10 ? 10
			: N extends 11 ? 11
			: N extends 12 ? 12
			: N extends 13 ? 13
			: N extends 14 ? 14
			: number;
		type NeedNum<N extends number> = N;
		type CheckDeepNum<N extends number> = NeedNum<DeepNum<N>>;

		// F. Distributive conditional with deferred conditional check (Absolute<_UnwrapIfBranded<Step>>).
		type UnwrapNum<N extends number | bigint> = N extends number ? N : N;
		type AbsLike<N extends number | bigint> = N extends bigint ? bigint : number;
		type CheckAbs<Step extends number> = NeedNum<AbsLike<UnwrapNum<Step>>>;

		export type T1 = CheckReq<{ a: 1; b?: 2 }, { a: "x" }>;
		export type T2 = CheckSplit<[string, ...number[]]>;
		export type T3 = CheckMapArr<number[]>;
		export type T4 = CheckDeepNum<5>;
		export type T5 = CheckAbs<3>;
		export { checkTupleTP };
	`)
	defer check_memory_result_destroy(&res)
	_wp3_expect_ok(t, &res)

	// Negative 1: deep conditional returning `number | string` must NOT satisfy `extends number`.
	neg1 := _wp3_check(`
		type DeepBad<N extends number> =
			N extends 0 ? 0
			: N extends 1 ? 1
			: N extends 2 ? "oops"
			: number;
		type NeedNum<N extends number> = N;
		export type Bad<N extends number> = NeedNum<DeepBad<N>>;
	`)
	defer check_memory_result_destroy(&neg1)
	testing.expect(t, neg1.has_errors, "conditional with string branch must not satisfy extends number")

	// Negative 2: `SplitTuple<T>` (`[UnknownArray, UnknownArray]`) must NOT satisfy `[string, string]`.
	neg2 := _wp3_check(`
		type UnknownArray = readonly unknown[];
		type SplitSimple<T extends UnknownArray> = number extends T["length"] ? [UnknownArray, T] & {} : [T, []];
		type NeedStrPair<P extends [string, string]> = P;
		export type Bad<T extends UnknownArray> = NeedStrPair<SplitSimple<T>>;
	`)
	defer check_memory_result_destroy(&neg2)
	testing.expect(t, neg2.has_errors, "tuple of arrays must not satisfy [string, string]")
}

// =============================================================================
// 5. `Awaited<T>` Conditional Unwrap on `Promise<X>` & Non-Thenable Unions
// =============================================================================

@(test)
test_wave_p3_awaited_promise_and_non_thenable_unions :: proc(t: ^testing.T) {
	// Positive: Zod v3 `Promise.resolve(result)`, Kysely `Promise.race([abortPromise, transformPromise])`,
	// generic `Awaited<Promise<T>>`, nested `Awaited<Promise<Promise<T>>>`, closed non-thenable `Awaited<Box<T>>`,
	// and distributive union stripping `Exclude<Box<T> | null, null>`.
	res := _wp3_check(`
		type MyAwaited<T> =
			T extends null | undefined ? T :
			T extends object & { then(onfulfilled: infer F, ...args: infer _): any } ?
				F extends ((value: infer V, ...args: infer _) => any) ?
					MyAwaited<V> :
				never :
			T;

		interface MyPromise<T> {
			then<TResult1 = T, TResult2 = never>(
				onfulfilled?: ((value: T) => TResult1 | MyPromise<TResult1>) | undefined | null,
				onrejected?: ((reason: any) => TResult2 | MyPromise<TResult2>) | undefined | null,
			): MyPromise<TResult1 | TResult2>;
		}
		declare function resolveP<T>(v: T): MyPromise<MyAwaited<T>>;
		declare function raceP<T>(values: readonly (T | MyPromise<T>)[]): MyPromise<MyAwaited<T>>;

		// Zod v3 pattern: union of generic anonymous objects + Promise<union>
		type OK<T> = { status: "valid"; value: T };
		type DIRTY<T> = { status: "dirty"; value: T };
		type INVALID = { status: "aborted" };
		type SyncParse<T> = OK<T> | DIRTY<T> | INVALID;
		type ParseRet<T> = SyncParse<T> | MyPromise<SyncParse<T>>;

		function zodParseAsync<Output>(r: ParseRet<Output>): MyPromise<SyncParse<Output>> {
			return resolveP(r);
		}

		// Kysely query-executor-base.ts pattern: Promise.race with unique symbol + generic interface
		declare const ABORTED: unique symbol;
		interface QueryResult<R> { rows: R[] }
		function kyselyRace<R>(
			abortP: MyPromise<typeof ABORTED>,
			queryP: MyPromise<QueryResult<R>>,
		): MyPromise<typeof ABORTED | QueryResult<R>> {
			return raceP([abortP, queryP]);
		}

		// Generic Awaited<Promise<T>> -> Awaited<T> and Awaited<Promise<Promise<T>>> -> Awaited<T>
		function unwrap1<T>(x: MyAwaited<MyPromise<T>>): MyAwaited<T> {
			return x;
		}
		function unwrap2<T>(x: MyAwaited<MyPromise<MyPromise<T>>>): MyAwaited<T> {
			return x;
		}

		// Non-thenable generic object unwraps cleanly to itself.
		interface Box<T> { value: T }
		function unwrapBox<T>(x: MyAwaited<Box<T>>): Box<T> {
			return x;
		}

		// Distributive union with generic container + null strips null immediately.
		type MyNonNull<T> = T extends null | undefined ? never : T;
		function stripNull<T>(x: MyNonNull<Box<T> | null | undefined>): Box<T> {
			return x;
		}

		// Thenable with callable then unwraps to MyAwaited<T> (exact tsgo parity).
		function unwrapCallableThen<T>(x: MyAwaited<{ then: (cb: (v: T) => void) => void }>): MyAwaited<T> {
			return x;
		}

		export { zodParseAsync, kyselyRace, unwrap1, unwrap2, unwrapBox, stripNull, unwrapCallableThen };
	`)
	defer check_memory_result_destroy(&res)
	_wp3_expect_ok(t, &res)

	// Negative 1: `{ then: T }` (ambiguous thenable) must NOT be assignable to `string`,
	// and callable thenable `{ then: (cb: (v: T) => void) => void }` unwraps to `MyAwaited<T>` (NOT itself!).
	neg1 := _wp3_check(`
		type MyAwaited<T> =
			T extends null | undefined ? T :
			T extends object & { then(onfulfilled: infer F, ...args: infer _): any } ?
				F extends ((value: infer V, ...args: infer _) => any) ?
					MyAwaited<V> :
				never :
			T;
		function bad<T>(x: MyAwaited<{ then: T }>): string {
			return x;
		}
		export { bad };
	`)
	defer check_memory_result_destroy(&neg1)
	testing.expect(t, neg1.has_errors, "MyAwaited<{ then: T }> must not be assignable to string")

	neg1b := _wp3_check(`
		type MyAwaited<T> =
			T extends null | undefined ? T :
			T extends object & { then(onfulfilled: infer F, ...args: infer _): any } ?
				F extends ((value: infer V, ...args: infer _) => any) ?
					MyAwaited<V> :
				never :
			T;
		function bad<T>(x: MyAwaited<{ then: (cb: (v: T) => void) => void }>): { then: (cb: (v: T) => void) => void } {
			return x;
		}
		export { bad };
	`)
	defer check_memory_result_destroy(&neg1b)
	testing.expect(t, neg1b.has_errors, "MyAwaited<{ then: (cb: (v: T) => void) => void }> must unwrap to MyAwaited<T>, not itself")

	// Negative 2: `infer U extends string` on unconstrained `Box<T>` must defer (NOT collapse to `never`).
	neg2 := _wp3_check(`
		interface Box<T> { value: T }
		type ExtractStr<T> = Box<T> extends { value: infer U extends string } ? U : never;
		function bad<T>(x: ExtractStr<T>): never {
			return x;
		}
		export { bad };
	`)
	defer check_memory_result_destroy(&neg2)
	testing.expect(t, neg2.has_errors, "Box<T> with infer U extends string must defer, not collapse to never")

	// Negative 3: `MyAwaited<MyPromise<Box<T>>>` must NOT be assignable to `string`.
	neg3 := _wp3_check(`
		type MyAwaited<T> =
			T extends null | undefined ? T :
			T extends object & { then(onfulfilled: infer F, ...args: infer _): any } ?
				F extends ((value: infer V, ...args: infer _) => any) ?
					MyAwaited<V> :
				never :
			T;
		interface MyPromise<T> {
			then<R = T>(onfulfilled?: ((v: T) => R) | null): MyPromise<R>;
		}
		interface Box<T> { value: T }
		function bad<T>(x: MyAwaited<MyPromise<Box<T>>>): string {
			return x;
		}
		export { bad };
	`)
	defer check_memory_result_destroy(&neg3)
	testing.expect(t, neg3.has_errors, "MyAwaited<MyPromise<Box<T>>> must not be assignable to string")
}
