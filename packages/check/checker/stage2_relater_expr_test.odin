#+vet explicit-allocators
package checker

import "core:log"
import "core:testing"
import "mimir:diag"
import program "mimir_check:program"

// =============================================================================
// Stage 2B Relater, Expr, Stmt & Type-Node Regression Tests
// =============================================================================

@(private = "file")
_s2b_check :: proc(
	src: string,
	path: string = "/app/main.ts",
	cfg: program.Load_Config = program.DEFAULT_LOAD_CONFIG,
) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = path, content = src}}
	roots := [1]string{path}
	return check_memory_files(files[:], roots[:], cfg, context.allocator)
}

@(private = "file")
_s2b_has_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> bool {
	for d in res.diags.items {
		if d.code == code {
			return true
		}
	}
	return false
}

@(private = "file")
_s2b_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result) {
	if res.has_errors {
		for d in res.diags.items {
			log.errorf("unexpected diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, res.ok, "expected 0 typechecker errors")
}

@(private = "file")
_s2b_expect_code :: proc(t: ^testing.T, res: ^Check_Memory_Result, code: diag.Diag_Code) {
	if !_s2b_has_code(res, code) {
		log.errorf("expected diag code %v, got %d diagnostics:", code, len(res.diags.items))
		for d in res.diags.items {
			log.errorf("  diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, _s2b_has_code(res, code), "expected specific diagnostic code")
}

// =============================================================================
// 1. Weak-Type Checks on Intersections Containing Mapped / Nested Constituents
// =============================================================================

@(test)
test_s2b_weak_type_intersection_with_mapped_constituent :: proc(t: ^testing.T) {
	// Positive: source shares properties (`as`, `elevated`, `children`) with the intersection as a whole,
	// even though it shares zero properties with `IntrinsicAttributes` or `Omit<HtmlAttrs, ...>`.
	{
		res := _s2b_check(`
			interface IntrinsicAttributes { key?: string | number | null; }
			interface HtmlAttrs {
				id?: string;
				title?: string;
				as?: string;
				className?: string;
				children?: unknown;
			}
			type PolymorphicProps<C extends string> =
				IntrinsicAttributes &
				{ as?: C; elevated?: boolean; className?: string } &
				{ children?: unknown } &
				Omit<HtmlAttrs, "as" | "className" | "children">;

			declare const src: { as: "header"; elevated: true; children: string[] };
			const p1: PolymorphicProps<"header"> = src;
			const p2: PolymorphicProps<"section"> = { as: "section", elevated: true, className: "bar", children: [] };
			void p1;
			void p2;
		`)
		defer check_memory_result_destroy(&res)
		_s2b_expect_ok(t, &res)
	}

	// Negative (soundness): when ALL constituents (including mapped Omit) are weak AND source shares
	// zero properties with ANY constituent, T3158 weak_type_no_common_props MUST still fire!
	{
		res := _s2b_check(`
			interface WeakBase { id?: string; title?: string; omitted?: boolean; }
			type AllWeak = { a?: number } & Omit<WeakBase, "omitted">;
			declare const bad: { unrelated: number };
			const x: AllWeak = bad;
			void x;
		`)
		defer check_memory_result_destroy(&res)
		_s2b_expect_code(t, &res, diag.DIAG_T_WEAK_TYPE)
	}
}

// =============================================================================
// 2. Contravariant Tuple/Rest-Parameter Assignability in Generic Interfaces
// =============================================================================

@(test)
test_s2b_contravariant_rest_tuple_assignability :: proc(t: ^testing.T) {
	// Positive: generic interface with rest parameter `(...args: Args) => R` allows
	// `[]` -> `any[]`, `[string]` -> `[string, number]`, and `[string]` -> `any[]`.
	{
		res := _s2b_check(`
			interface MapCreator<Value extends object = any, Args extends any[] = []> {
				(id: string, ...args: Args): { id: string } & Value;
				build(id: string, ...args: Args): { id: string } & Value;
				cache: { [id: string]: { id: string } & Value };
			}
			interface Handler<Args extends any[]> {
				(...args: Args): void;
			}
			declare function cleanStores(...stores: (MapCreator<any, any[]> | undefined)[]): void;
			declare const mc0: MapCreator<any, []>;
			declare const mc1: MapCreator<any, [number]>;
			cleanStores(mc0, mc1);

			declare const h0: Handler<[]>;
			declare const h1: Handler<[string]>;
			const a0: Handler<any[]> = h0;
			const a1: Handler<[string, number]> = h1;
			const a2: Handler<any[]> = h1;
			void a0;
			void a1;
			void a2;
		`)
		defer check_memory_result_destroy(&res)
		_s2b_expect_ok(t, &res)
	}

	// Negative 1: incompatible element type in rest tuple (`[number]` vs `string[]`).
	{
		res := _s2b_check(`
			interface Handler<Args extends any[]> {
				(...args: Args): void;
			}
			declare const hNum: Handler<[number]>;
			const bad: Handler<string[]> = hNum;
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_s2b_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}

	// Negative 2: source requires more args than target (`[number, string]` vs `[number]`).
	{
		res := _s2b_check(`
			interface Handler<Args extends any[]> {
				(...args: Args): void;
			}
			declare const hTwo: Handler<[number, string]>;
			const bad: Handler<[number]> = hTwo;
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_s2b_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}

	// Negative 3: non-rest parameter `put(x: T)` MUST NOT accept `Sink<[]>` as `Sink<any[]>`.
	{
		res := _s2b_check(`
			interface Sink<T> {
				put: (x: T) => void;
			}
			declare const s0: Sink<[]>;
			const bad: Sink<any[]> = s0;
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_s2b_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}

	// Negative 4: explicit `in` variance annotation remains authoritative per TS 4.7.
	{
		res := _s2b_check(`
			interface ExplicitIn<in Args extends any[]> {
				(...args: Args): void;
			}
			declare const e0: ExplicitIn<[]>;
			const bad: ExplicitIn<any[]> = e0;
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_s2b_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}

// =============================================================================
// 3. Self-Referential Generic Constraints (`Fetcher extends Fn<Awaited<ReturnType<Fetcher>>>`)
// =============================================================================

@(test)
test_s2b_self_referential_generic_constraint :: proc(t: ^testing.T) {
	// Positive: self-referential F-bounded callable constraint in functions & overloads.
	{
		res := _s2b_check(`
			type ResourceFetcher<Source, Data, RefetchInfo = unknown> = (
				value: Source,
				prev: Source | undefined,
				info: { data: Data | undefined; refetching: RefetchInfo | boolean }
			) => Promise<Data>;

			function resource<
				Source,
				RefetchInfo = unknown,
				Fetcher extends ResourceFetcher<Source, Awaited<ReturnType<Fetcher>>, RefetchInfo> = ResourceFetcher<Source, any, RefetchInfo>,
			>(source: () => Source, fetcher: Fetcher): Awaited<ReturnType<Fetcher>> | undefined;
			function resource<
				Source,
				RefetchInfo = unknown,
				Fetcher extends ResourceFetcher<Source, Awaited<ReturnType<Fetcher>>, RefetchInfo> = ResourceFetcher<Source, any, RefetchInfo>,
			>(source: () => Source, fetcher: Fetcher): Awaited<ReturnType<Fetcher>> | undefined {
				void source;
				void fetcher;
				return undefined;
			}

			const r = resource(() => 1, async (n) => String(n));
			const check: string | undefined = r;
			void check;
		`)
		defer check_memory_result_destroy(&res)
		_s2b_expect_ok(t, &res)
	}

	// Negative: genuinely invalid constraint inside type parameter bound MUST still emit T3144.
	{
		res := _s2b_check(`
			type OnlyStrings<T extends string> = { v: T };
			function bad<T extends OnlyStrings<number>>(x: T): T {
				return x;
			}
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_s2b_expect_code(t, &res, diag.DIAG_T_TYPE_ARG_CONSTRAINT)
	}
}

// =============================================================================
// 4. Unannotated Class Setter Contextual Parameter Typing from Matching Getter
// =============================================================================

@(test)
test_s2b_class_setter_contextual_type_from_getter :: proc(t: ^testing.T) {
	// Positive: instance & static unannotated setters inherit contextual param type from matching getter
	// (both inferred and explicit, getter-before-setter and setter-before-getter).
	{
		res := _s2b_check(`
			class ScrollBox {
				#x = 0;
				get x() {
					return this.#x;
				}
				set x(v) {
					const n: number = v;
					this.#x = n;
				}

				#label = "";
				set label(v) {
					const s: string = v;
					this.#label = s;
				}
				get label(): string {
					return this.#label;
				}

				static #enabled = true;
				static get enabled() {
					return ScrollBox.#enabled;
				}
				static set enabled(v) {
					const b: boolean = v;
					ScrollBox.#enabled = b;
				}
			}

			const box = new ScrollBox();
			box.x = 42;
			box.label = "ok";
			ScrollBox.enabled = false;
		`)
		defer check_memory_result_destroy(&res)
		_s2b_expect_ok(t, &res)
	}

	// Negative 1: misusing contextually-typed setter parameter MUST emit T3131.
	{
		res := _s2b_check(`
			class Box {
				#x = 0;
				get x() {
					return this.#x;
				}
				set x(v) {
					const bad: string = v;
					void bad;
				}
			}
			void Box;
		`)
		defer check_memory_result_destroy(&res)
		_s2b_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}

	// Negative 2: unannotated setter with NO matching getter MUST still emit T3145 under noImplicitAny.
	{
		res := _s2b_check(`
			class OrphanSetter {
				set onlyWrite(v) {
					void v;
				}
			}
			void OrphanSetter;
		`)
		defer check_memory_result_destroy(&res)
		_s2b_expect_code(t, &res, diag.DIAG_T_IMPLICIT_ANY)
	}
}

// =============================================================================
// 5. `await` on `interface extends Promise<V>` and `Promise<V> & Extra`
// =============================================================================

@(test)
test_s2b_await_inherited_promise_and_intersection :: proc(t: ^testing.T) {
	// Positive: `interface Task<V> extends Promise<V>` and `Promise<V> & Extra` unwrap cleanly under `await`.
	{
		res := _s2b_check(`
			interface Task<Value> extends Promise<Value> {
				t: true;
			}
			declare function task<R>(cb: () => Promise<R> | R): Task<R>;
			declare const tagged: Promise<boolean> & { id: number };

			async function run() {
				const a = await task(() => 1);
				const b = await task(async () => {
					await Promise.resolve();
					return "hello";
				});
				const c = await tagged;
				const n: number = a;
				const s: string = b;
				const flag: boolean = c;
				return [n, s, flag];
			}
			void run;
		`)
		defer check_memory_result_destroy(&res)
		_s2b_expect_ok(t, &res)
	}

	// Negative: awaited value from `Task<number>` MUST NOT assign to `string`.
	{
		res := _s2b_check(`
			interface Task<Value> extends Promise<Value> {
				t: true;
			}
			declare function makeNumTask(): Task<number>;
			async function bad() {
				const a = await makeNumTask();
				const s: string = a;
				return s;
			}
			void bad;
		`)
		defer check_memory_result_destroy(&res)
		_s2b_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}

// =============================================================================
// 6. `Omit`-Complement Intersections (`Write<T, U> = Omit<T, keyof U> & U`)
// =============================================================================

@(test)
test_s2b_omit_complement_with_distributed_exclude_and_conditional_override :: proc(t: ^testing.T) {
	// Positive: `Write<StoreApi<T>, StoreDevtools<StoreApi<T>>>` and recursive `Mutate<StoreApi<T>, Mos>`
	// satisfy `ReadonlyStoreApi<unknown>` when the deferred conditional only overrides non-target keys.
	{
		res := _s2b_check(`
			type SetStateInternal<T> = {
				_(partial: T | Partial<T> | ((state: T) => T | Partial<T>), replace?: false): void;
				_(state: T | ((state: T) => T), replace: true): void;
			}["_"];
			interface StoreApi<T> {
				setState: SetStateInternal<T>;
				getState: () => T;
				getInitialState: () => T;
				subscribe: (listener: (state: T, prevState: T) => void) => () => void;
			}
			type ReadonlyStoreApi<T> = Pick<StoreApi<T>, "getState" | "getInitialState" | "subscribe">;
			type Write<T, U> = Omit<T, keyof U> & U;
			type StoreDevtools<S> = S extends {
				setState: {
					(...args: infer Sa1): infer Sr1;
					(...args: infer Sa2): infer Sr2;
				};
			} ? { setState(...args: Sa1): Sr1; setState(...args: Sa2): Sr2 } : never;
			type WithDevtools<S> = Write<S, StoreDevtools<S>>;
			interface StoreMutators<S, A> {
				"test/devtools": WithDevtools<S>;
			}
			type StoreMutatorIdentifier = keyof StoreMutators<unknown, unknown>;
			type Mutate<S, Ms> = number extends Ms["length" & keyof Ms]
				? S
				: Ms extends []
					? S
					: Ms extends [[infer Mi, infer Ma], ...infer Mrs]
						? Mutate<StoreMutators<S, Ma>[Mi & StoreMutatorIdentifier], Mrs>
						: never;
			type UseBoundStore<S extends ReadonlyStoreApi<unknown>> = S;
			type Create = {
				<T, Mos extends [StoreMutatorIdentifier, unknown][] = []>(): UseBoundStore<Mutate<StoreApi<T>, Mos>>;
			};
			declare const c: Create;
			void c;
		`)
		defer check_memory_result_destroy(&res)
		_s2b_expect_ok(t, &res)
	}

	// Negative (soundness): when `U` overrides a key REQUIRED by `target` with an incompatible type,
	// `Write<X, U>` MUST NOT be assignable to `target`.
	{
		res := _s2b_check(`
			interface Base {
				a: string;
				b: number;
			}
			type Write<T, U> = Omit<T, keyof U> & U;
			type BadOverride<S> = S extends { b: infer B } ? { a: number; b: B } : never;
			function f<T>(x: Write<Base, BadOverride<T>>) {
				const bad: { a: string } = x;
				void bad;
			}
			void f;
		`)
		defer check_memory_result_destroy(&res)
		_s2b_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}
