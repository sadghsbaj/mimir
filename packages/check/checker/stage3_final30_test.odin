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
_s3_check :: proc(
	src: string,
	cfg: program.Load_Config = program.DEFAULT_LOAD_CONFIG,
) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	return check_memory_files(files[:], roots[:], cfg)
}

@(private = "file")
_s3_strict_cfg :: proc(exact_optional := false) -> program.Load_Config {
	cfg := program.DEFAULT_LOAD_CONFIG
	opts := tsconfig.default_compiler_options()
	opts.strict = true
	opts.strict_null_checks = true
	opts.no_implicit_any = true
	opts.strict_function_types = true
	opts.exact_optional_property_types = exact_optional
	cfg.options = opts
	return cfg
}

@(private = "file")
_s3_has_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> bool {
	for d in res.diags.items {
		if d.code == code {
			return true
		}
	}
	return false
}

@(private = "file")
_s3_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result, label: string = "") {
	if res.has_errors {
		for d in res.diags.items {
			log.errorf(
				"[%s] unexpected diag code=%v tag=%s expected=%q found=%q hint=%q span=%v..%v",
				label,
				d.code,
				d.tag,
				d.expected,
				d.found,
				d.hint,
				d.span.start,
				d.span.end,
			)
		}
	}
	testing.expect(t, res.ok, "expected 0 typechecker errors")
}

@(private = "file")
_s3_expect_code :: proc(t: ^testing.T, res: ^Check_Memory_Result, code: diag.Diag_Code) {
	if !_s3_has_code(res, code) {
		log.errorf("expected diag code %v, got %d diagnostics:", code, len(res.diags.items))
		for d in res.diags.items {
			log.errorf("  diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, _s3_has_code(res, code), "expected specific diagnostic code")
}

// =============================================================================
// 1. Deferred Conditional Restrictive Instantiation (Mutually Recursive Paths)
// =============================================================================

@(test)
test_s3_deferred_conditional_restrictive_instantiation :: proc(t: ^testing.T) {
	PREFIX ::
		"type PathValue<T, P extends string> =\n" +
		"\tP extends `${infer Head}.${infer Rest}`\n" +
		"\t\t? Head extends keyof T\n" +
		"\t\t\t? PathValue<NonNullable<T[Head]>, Rest>\n" +
		"\t\t\t: never\n" +
		"\t\t: P extends keyof T\n" +
		"\t\t\t? T[P]\n" +
		"\t\t\t: never;\n" + `
		type SafePathValue<T, P extends string> =
			PathValue<T, P> extends never
				? unknown
				: PathValue<T, P>;

		interface Store<T extends Record<string, unknown>> {
			setKey<K extends string>(key: K, value: SafePathValue<T, K>): void;
		}

		type State = {
			user: { name: string; age: number };
			active: boolean;
		};

		declare const store: Store<State>;
	`
	// Positive: nested conditional `PathValue<T, K> extends never` must NOT eagerly fold to `never`
	// when `Store<State>` is instantiated with an open method type parameter `K`.
	{
		res := _s3_check(
			PREFIX + `
			store.setKey("user.name", "Alice");
			store.setKey("user.age", 42);
			store.setKey("active", true);
		`,
			_s3_strict_cfg(),
		)
		defer check_memory_result_destroy(&res)
		_s3_expect_ok(t, &res, "deferred conditional positive")
	}

	// Negative: mismatched value type for a resolved path must still fail assignability.
	{
		res := _s3_check(
			PREFIX + `
			store.setKey("user.age", "not-a-number");
		`,
			_s3_strict_cfg(),
		)
		defer check_memory_result_destroy(&res)
		_s3_expect_code(t, &res, diag.DIAG_T_ARG_NOT_ASSIGNABLE)
	}
}

// =============================================================================
// 2. Variadic Tuple `["length"]` Stays Deferred Until Instantiation
// =============================================================================

@(test)
test_s3_variadic_tuple_length_deferred :: proc(t: ^testing.T) {
	PREFIX :: `
		type Mutate<S, Ms> = Ms extends []
			? S
			: Ms extends [[infer Tag, infer Payload], ...infer Rest]
				? Mutate<S & { tag: Tag; payload: Payload }, Rest>
				: never;

		type CheckNonVariadic<T extends unknown[]> = number extends T["length"] ? never : T;

		type Wrap = <T, Mps extends [string, unknown][] = []>(
			fn: (api: Mutate<{ state: T }, CheckNonVariadic<[...Mps, ["v1", number]]>>) => T,
		) => T;

		declare const wrap: Wrap;
	`
	// Positive: `[...Mps, ["v1", number]]["length"]` stays deferred at declaration time so
	// `Mps = []` evaluates to tuple length `1` (not `number`), avoiding collapse to `never`.
	{
		res := _s3_check(
			PREFIX + `
			const out = wrap((api) => {
				const tag: "v1" = api.tag;
				const p: number = api.payload;
				void tag;
				void p;
				return { count: 1 };
			});
			const c: number = out.count;
			void c;
		`,
			_s3_strict_cfg(),
		)
		defer check_memory_result_destroy(&res)
		_s3_expect_ok(t, &res, "variadic tuple length positive")
	}

	// Negative: incompatible usage of the mutated property must still be rejected.
	{
		res := _s3_check(
			PREFIX + `
			wrap((api) => {
				const bad: string = api.payload;
				void bad;
				return { count: 1 };
			});
		`,
			_s3_strict_cfg(),
		)
		defer check_memory_result_destroy(&res)
		_s3_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}

// =============================================================================
// 3. `exactOptionalPropertyTypes` Preserved Through Homomorphic Mapped Types
// =============================================================================

@(test)
test_s3_exact_optional_homomorphic_mapped :: proc(t: ^testing.T) {
	PREFIX :: `
		interface Config {
			version?: number;
			storage?: string | undefined;
			name: string;
		}
		type PartCfg = Partial<Config>;
		type PickCfg = Pick<Config, "version" | "storage">;
		type OmitCfg = Omit<Config, "name">;
	`
	// Positive: optional `version?: number` keeps exact `number` (not `number | undefined`),
	// while explicit `storage?: string | undefined` keeps `undefined`.
	{
		res := _s3_check(
			PREFIX + `
			declare const pickCfg: PickCfg;
			declare const omitCfg: OmitCfg;
			const toOmit: OmitCfg = pickCfg;
			const toPick: PickCfg = omitCfg;
			const explicitUndef: PickCfg = { storage: undefined };
			const partOk: PartCfg = { version: 1, storage: undefined };
			void toOmit;
			void toPick;
			void explicitUndef;
			void partOk;
		`,
			_s3_strict_cfg(exact_optional = true),
		)
		defer check_memory_result_destroy(&res)
		_s3_expect_ok(t, &res, "exactOptionalPropertyTypes homomorphic positive")
	}

	// Negative: assigning explicit `undefined` to `version?: number` through `Pick` must fail
	// under `exactOptionalPropertyTypes: true`.
	{
		res := _s3_check(
			PREFIX + `
			const bad: PickCfg = { version: undefined };
			void bad;
		`,
			_s3_strict_cfg(exact_optional = true),
		)
		defer check_memory_result_destroy(&res)
		_s3_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}

// =============================================================================
// 4. Non-Top-Level Fresh Literal Widening & Pass-2 Parameter Fixing Guard
// =============================================================================

@(test)
test_s3_literal_widening_and_pass2_param_guard :: proc(t: ^testing.T) {
	// Positive:
	//  - `create(() => 1)` widens fresh `1` to `number` because `T` is NOT top-level in return `Box<T>`.
	//  - `id(1)` keeps fresh literal `1` because `T` IS top-level in return `T`.
	//  - `select(store, (s) => ({ x: s.n }), shallow)` does NOT prematurely fix `U` to `unknown`
	//    from polymorphic `shallow<T>(a: T, b: T)` before Pass 2 evaluates `selector`.
	{
		res := _s3_check(`
			interface Box<T> {
				get: () => T;
				set: (v: T) => void;
			}
			declare function makeBox<T>(init: () => T): Box<T>;
			declare function id<T>(x: T): T;
			declare function shallow<T>(a: T, b: T): boolean;
			declare function select<S, U>(
				box: Box<S>,
				selector: (state: S) => U,
				eq?: (a: U, b: U) => boolean,
			): U;

			const b = makeBox(() => 1);
			b.set(2);
			const lit: 1 = id(1);

			const stateBox = makeBox(() => ({ n: 10, label: "ok" }));
			const slice = select(stateBox, (s) => ({ doubled: s.n * 2 }), shallow);
			const doubled: number = slice.doubled;
			void lit;
			void doubled;
		`, _s3_strict_cfg())
		defer check_memory_result_destroy(&res)
		_s3_expect_ok(t, &res, "literal widening and pass2 guard positive")
	}

	// Negative: `slice.doubled` is `number` (not `unknown`/`any`), so assigning to `string` must fail.
	{
		res := _s3_check(`
			interface Box<T> {
				get: () => T;
				set: (v: T) => void;
			}
			declare function makeBox<T>(init: () => T): Box<T>;
			declare function shallow<T>(a: T, b: T): boolean;
			declare function select<S, U>(
				box: Box<S>,
				selector: (state: S) => U,
				eq?: (a: U, b: U) => boolean,
			): U;

			const stateBox = makeBox(() => ({ n: 10 }));
			const slice = select(stateBox, (s) => ({ doubled: s.n * 2 }), shallow);
			const bad: string = slice.doubled;
			void bad;
		`, _s3_strict_cfg())
		defer check_memory_result_destroy(&res)
		_s3_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}

// =============================================================================
// 5. Generic Intersection Alias Origin Propagation (Curried Higher-Order Creators)
// =============================================================================

@(test)
test_s3_intersection_alias_origin_propagation :: proc(t: ^testing.T) {
	PREFIX :: `
		interface StoreApi<T> {
			setState: (partial: Partial<T>) => void;
			getState: () => T;
		}
		interface StoreMutators<S, A> {
			"persist": S & {
				persist: {
					setOptions: (opts: { partialize?: (state: S extends StoreApi<infer T> ? T : never) => A }) => void;
				};
			};
			"tag": S & { tag: A };
		}
		type MutatorId = keyof StoreMutators<unknown, unknown>;
		type Write<T, U> = Omit<T, keyof U> & U;
		type Mutate<S, Ms> = Ms extends []
			? S
			: Ms extends [[infer Id, infer A], ...infer Rest]
				? Id extends MutatorId
					? Mutate<StoreMutators<S, A>[Id], Rest>
					: never
				: never;

		type Creator<
			T,
			Mis extends [MutatorId, unknown][] = [],
			Mos extends [MutatorId, unknown][] = [],
			U = T,
		> = ((
			set: Mutate<StoreApi<T>, Mis>["setState"],
			get: Mutate<StoreApi<T>, Mis>["getState"],
		) => U) & { $$mutators?: Mos };

		type Create = {
			<T, Mos extends [MutatorId, unknown][] = []>(
				init: Creator<T, [], Mos>,
			): Mutate<StoreApi<T>, Mos>;
			<T>(): <Mos extends [MutatorId, unknown][] = []>(
				init: Creator<T, [], Mos>,
			) => Mutate<StoreApi<T>, Mos>;
		};

		interface PersistOpts<S, P = S> {
			name: string;
			partialize?: (state: S) => P;
		}

		type Persist = <
			T,
			Mps extends [MutatorId, unknown][] = [],
			Mcs extends [MutatorId, unknown][] = [],
			U = T,
		>(
			init: Creator<T, [...Mps, ["persist", unknown]], Mcs>,
			options: PersistOpts<T, U>,
		) => Creator<T, Mps, [["persist", U], ...Mcs]>;

		type Combine = <T extends object, U extends object>(
			initial: T,
			extra: Creator<T, [], [], U>,
		) => Creator<Write<T, U>, [], []>;

		type CustomCreator<T, A> = <
			Mps extends [MutatorId, unknown][] = [],
			Mcs extends [MutatorId, unknown][] = [],
			U = T,
		>(
			f: Creator<T, [...Mps, ["tag", A]], Mcs>,
		) => Creator<T, Mps, [["tag", A], ...Mcs], U & A>;

		declare const create: Create;
		declare const persist: Persist;
		declare const combine: Combine;
		declare const customWrap: CustomCreator<CounterState, { extra: boolean }>;

		interface CounterState {
			count: number;
			inc: () => void;
		}
	`

	// Positive:
	//  - Curried `create<CounterState>()(persist(..., { name: "x", partialize: (s) => s.count }))`
	//    propagates `T = CounterState` top-down into `persist` and `U = number` bottom-up into `Mos`.
	//  - `create(combine({ count: 1 }, (set, get) => ({ inc: () => set({ count: get().count + 1 }) })))`
	//    infers `U` from return type before contravariant parameter walk.
	//  - Generic enclosing alias `CustomCreator<CounterState, { extra: boolean }>` recovers its
	//    outer alias type arguments when called inside `create<CounterState>()(customWrap(...))`.
	{
		res := _s3_check(
			PREFIX + `
			const store = create<CounterState>()(
				persist(
					(set, get) => ({
						count: 1,
						inc: () => set({ count: get().count + 1 }),
					}),
					{ name: "counter", partialize: (s) => s.count },
				),
			);
			const n: number = store.getState().count;
			store.persist.setOptions({ partialize: (s) => s.count + 1 });

			const combined = create(
				combine({ count: 1 }, (set, get) => ({
					inc: () => set({ count: get().count + 1 }),
				})),
			);
			const cn: number = combined.getState().count;
			combined.getState().inc();

			const tagged = create<CounterState>()(
				customWrap((set, get) => ({
					count: 1,
					inc: () => set({ count: get().count + 1 }),
				})),
			);
			const flag: boolean = tagged.tag.extra;
			void n;
			void cn;
			void flag;
		`,
			_s3_strict_cfg(),
		)
		defer check_memory_result_destroy(&res)
		_s3_expect_ok(t, &res, "intersection alias origin positive")
	}

	// Negative: `partialize` was inferred as `(s: CounterState) => number` (NOT `unknown`!),
	// so passing `() => "not-a-number"` to `setOptions` MUST report `DIAG_T_ARG_NOT_ASSIGNABLE`.
	{
		res := _s3_check(
			PREFIX + `
			const store = create<CounterState>()(
				persist(
					(set, get) => ({
						count: 1,
						inc: () => set({ count: get().count + 1 }),
					}),
					{ name: "counter", partialize: (s) => s.count },
				),
			);
			store.persist.setOptions({
				partialize: () => "not-a-number",
			});
		`,
			_s3_strict_cfg(),
		)
		defer check_memory_result_destroy(&res)
		_s3_expect_code(t, &res, diag.DIAG_T_ARG_NOT_ASSIGNABLE)
	}
}

@(test)
test_s3_polymorphic_this_preserved_on_resolved_ref_intersection :: proc(t: ^testing.T) {
	PREFIX :: `
		interface MockInstance<T extends (...args: any[]) => any> {
			mockReturnValueOnce(val: ReturnType<T>): this;
			mockReturnValue(val: ReturnType<T>): this;
		}
		type Mock<T extends (...args: any[]) => any = (...args: any[]) => any> = MockInstance<T> & {
			(...args: Parameters<T>): ReturnType<T>;
		};
		declare function makeMock<T extends (...args: any[]) => any>(): Mock<T>;
	`

	// Positive: even after `MockInstance<T>` is materialized, chaining polymorphic-`this` methods
	// through `Mock<T>` MUST preserve the full callable intersection `Mock<T>`.
	{
		res := _s3_check(
			PREFIX + `
			const fn1 = makeMock<(k: string) => string | null>();
			// Force MockInstance<T> member materialization first via structural check:
			const inst: MockInstance<(k: string) => string | null> = fn1;
			void inst;
			const chained = fn1.mockReturnValueOnce("a").mockReturnValue(null);
			const callable: (k: string) => string | null = chained;
			void callable;
		`,
			_s3_strict_cfg(),
		)
		defer check_memory_result_destroy(&res)
		_s3_expect_ok(t, &res, "polymorphic this on resolved ref intersection")
	}

	// Negative: return value type mismatch MUST still be rejected.
	{
		res := _s3_check(
			PREFIX + `
			const fn1 = makeMock<(k: string) => string | null>();
			const chained = fn1.mockReturnValueOnce("a").mockReturnValue(null);
			const wrong: (k: string) => number = chained;
			void wrong;
		`,
			_s3_strict_cfg(),
		)
		defer check_memory_result_destroy(&res)
		_s3_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}
