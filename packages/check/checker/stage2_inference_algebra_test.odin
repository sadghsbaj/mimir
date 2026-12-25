package checker

import "core:log"
import "core:testing"
import "mimir:diag"
import program "mimir_check:program"

// =============================================================================
// Local Test Helpers
// =============================================================================

@(private = "file")
_s2a_check :: proc(
	src: string,
	cfg: program.Load_Config = program.DEFAULT_LOAD_CONFIG,
) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	return check_memory_files(files[:], roots[:], cfg)
}

@(private = "file")
_s2a_has_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> bool {
	for d in res.diags.items {
		if d.code == code {
			return true
		}
	}
	return false
}

@(private = "file")
_s2a_log_diags :: proc(res: ^Check_Memory_Result) {
	for d in res.diags.items {
		log.errorf("diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
	}
}

@(private = "file")
_s2a_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result) {
	if res.has_errors {
		_s2a_log_diags(res)
	}
	testing.expect(t, res.ok, "expected 0 typechecker errors")
}

@(private = "file")
_s2a_expect_code :: proc(t: ^testing.T, res: ^Check_Memory_Result, code: diag.Diag_Code) {
	if !_s2a_has_code(res, code) {
		log.errorf("expected diag code %v, got %d diagnostics:", code, len(res.diags.items))
		_s2a_log_diags(res)
	}
	testing.expect(t, _s2a_has_code(res, code), "expected specific diagnostic code")
}

// =============================================================================
// 1. Tuple-to-Object `{ length: N }` in Conditionals (`BuildTuple`, `Subtract`)
// =============================================================================

@(test)
test_s2a_conditional_tuple_length_build_tuple_and_subtract :: proc(t: ^testing.T) {
	src := `
type Length<T extends any[]> = T extends { length: infer L } ? L : never;
type BuildTuple<L extends number, T extends any[] = []> = T extends { length: L }
  ? T
  : BuildTuple<L, [...T, any]>;
type Subtract<A extends number, B extends number> =
  BuildTuple<A> extends [...infer U, ...BuildTuple<B>] ? Length<U> : never;

type Eq<A, B> = [A] extends [B] ? ([B] extends [A] ? true : false) : false;

const check0: Eq<[] extends { length: 0 } ? "yes" : "no", "yes"> = true;
const check1: Eq<[any] extends { length: 1 } ? "yes" : "no", "yes"> = true;
const checkOpt: Eq<[string, number?] extends { length: 1 | 2 } ? "yes" : "no", "yes"> = true;
const checkSub9: Eq<Subtract<10, 1>, 9> = true;
const checkSub0: Eq<Subtract<3, 3>, 0> = true;
const checkSubNeg: Eq<Subtract<1, 3>, never> = true;
`
	res := _s2a_check(src)
	defer check_memory_result_destroy(&res)
	_s2a_expect_ok(t, &res)

	bad := `
type Length<T extends any[]> = T extends { length: infer L } ? L : never;
type BuildTuple<L extends number, T extends any[] = []> = T extends { length: L }
  ? T
  : BuildTuple<L, [...T, any]>;
type Subtract<A extends number, B extends number> =
  BuildTuple<A> extends [...infer U, ...BuildTuple<B>] ? Length<U> : never;

const wrong: Subtract<10, 1> = 8;
`
	bad_res := _s2a_check(bad)
	defer check_memory_result_destroy(&bad_res)
	_s2a_expect_code(t, &bad_res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
}

// =============================================================================
// 2. Distributive Conditional Early Eval on Non-Variadic Tuples (`TakeTwo`)
// =============================================================================

@(test)
test_s2a_conditional_distributive_non_variadic_tuple_early_eval :: proc(t: ^testing.T) {
	src := `
type TakeTwo<T> = T extends { length: 0 }
  ? [undefined, undefined]
  : T extends { length: 1 }
    ? [T extends [infer A] ? A : never, undefined]
    : T extends { length: 2 }
      ? T
      : T extends { length: 1 | 2 }
        ? T
        : never;

type AddAction<T> = (...args: [...TakeTwo<[partial: T, replace?: false]>, action?: string]) => void;

function useSetter<T>(set: AddAction<T>, value: T) {
  set(value);
  set(value, false);
  set(value, false, "update");
}
`
	res := _s2a_check(src)
	defer check_memory_result_destroy(&res)
	_s2a_expect_ok(t, &res)
}

// =============================================================================
// 3. Intersection Container Early `infer` Resolution (`ReturnType<Fn & Meta>`)
// =============================================================================

@(test)
test_s2a_conditional_intersection_container_early_infer :: proc(t: ^testing.T) {
	src := `
type MyReturnType<T extends (...args: any) => any> = T extends (...args: any) => infer R ? R : any;
type Creator<T, M = []> = ((set: (v: T) => void) => T) & { $$meta?: M };

function makeStore<T, M = []>(createState: Creator<T, M>): () => T {
  type TState = MyReturnType<typeof createState>;
  let state!: TState;
  const getState: () => TState = () => state;
  const checkSame: () => T = getState;
  return checkSame;
}
`
	res := _s2a_check(src)
	defer check_memory_result_destroy(&res)
	_s2a_expect_ok(t, &res)
}

// =============================================================================
// 4. Multi-Overload Call & Construct Signature `infer` Matching
// =============================================================================

@(test)
test_s2a_conditional_multi_overload_signature_infer :: proc(t: ^testing.T) {
	src := `
interface TwoOverloads<T> {
  setState: {
    (partial: T, replace?: false): void;
    (state: T, replace: true): string;
  };
}

type ExtractOverloads<S> = S extends {
  setState: {
    (...args: infer Sa1): infer Sr1;
    (...args: infer Sa2): infer Sr2;
  };
}
  ? {
      setState(...args: [...Sa1, action?: string]): Sr1;
      setState(...args: [...Sa2, action?: string]): Sr2;
    }
  : never;

declare const api: ExtractOverloads<TwoOverloads<{ count: number }>>;
const r1: void = api.setState({ count: 1 }, false, "inc");
const r2: string = api.setState({ count: 2 }, true, "reset");
`
	res := _s2a_check(src)
	defer check_memory_result_destroy(&res)
	_s2a_expect_ok(t, &res)

	bad := `
interface TwoOverloads<T> {
  setState: {
    (partial: T, replace?: false): void;
    (state: T, replace: true): string;
  };
}
type ExtractOverloads<S> = S extends {
  setState: {
    (...args: infer Sa1): infer Sr1;
    (...args: infer Sa2): infer Sr2;
  };
}
  ? {
      setState(...args: [...Sa1, action?: string]): Sr1;
      setState(...args: [...Sa2, action?: string]): Sr2;
    }
  : never;
declare const api: ExtractOverloads<TwoOverloads<{ count: number }>>;
const badR2: number = api.setState({ count: 2 }, true, "reset");
`
	bad_res := _s2a_check(bad)
	defer check_memory_result_destroy(&bad_res)
	_s2a_expect_code(t, &bad_res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
}

// =============================================================================
// 5. Tuple-Rest & Array-Rest Signature Parameter Slicing (`BoundFunction`)
// =============================================================================

@(test)
test_s2a_conditional_signature_tuple_rest_slicing :: proc(t: ^testing.T) {
	src := `
interface Container { tag: "container" }
interface FoundEl { tag: "found" }
type QueryFn<T extends FoundEl = FoundEl> = (
  container: Container,
  id: string,
  options?: { exact?: boolean },
) => T;

type MyParams<F extends (...args: any) => any> = F extends (...args: infer P) => any ? P : never;
type MyRet<F extends (...args: any) => any> = F extends (...args: any) => infer R ? R : any;

declare function getByText<T extends FoundEl = FoundEl>(
  ...args: MyParams<QueryFn<T>>
): MyRet<QueryFn<T>>;

type BoundFunction<T> = T extends (container: Container, ...args: infer P) => infer R
  ? (...args: P) => R
  : never;

declare const boundGetByText: BoundFunction<typeof getByText>;
const el1: FoundEl = boundGetByText("hello");
const el2: FoundEl = boundGetByText("hello", { exact: true });

declare function variadicArr(...args: string[]): number;
declare const boundArr: BoundFunction<(...args: [Container, ...string[]]) => number>;
const n: number = boundArr("a", "b");
`
	res := _s2a_check(src)
	defer check_memory_result_destroy(&res)
	_s2a_expect_ok(t, &res)

	bad := `
interface Container { tag: "container" }
type BoundFunction<T> = T extends (container: Container, ...args: infer P) => infer R
  ? (...args: P) => R
  : never;
declare function q(...args: [Container, string]): number;
declare const bq: BoundFunction<typeof q>;
bq(123);
`
	bad_res := _s2a_check(bad)
	defer check_memory_result_destroy(&bad_res)
	_s2a_expect_code(t, &bad_res, diag.DIAG_T_ARG_NOT_ASSIGNABLE)
}

// =============================================================================
// 6. Restrictive Instantiation Must Not Fold `Record<string, any>[K]` via `any`
// =============================================================================

@(test)
test_s2a_conditional_restrictive_any_constraint_no_premature_fold :: proc(t: ^testing.T) {
	src := `
type OptionalOut = { _zod: { optout: "optional" } };
interface StrSchema {
  _zod: { output: string; optout?: "optional" | undefined };
}
interface OptNumSchema {
  _zod: { output: number | undefined; optout: "optional" };
}
type Prettify<T> = { [K in keyof T]: T[K] } & {};
type InferObj<T extends Record<string, any>> = Prettify<
  { -readonly [k in keyof T as T[k] extends OptionalOut ? never : k]: T[k]["_zod"]["output"] } &
  { -readonly [k in keyof T as T[k] extends OptionalOut ? k : never]?: T[k]["_zod"]["output"] }
>;

declare const out: InferObj<{ title: StrSchema; age: OptNumSchema }>;
const title: string = out.title;
const age: number | undefined = out.age;
`
	res := _s2a_check(src)
	defer check_memory_result_destroy(&res)
	_s2a_expect_ok(t, &res)

	bad := `
type OptionalOut = { _zod: { optout: "optional" } };
interface OptNumSchema {
  _zod: { output: number | undefined; optout: "optional" };
}
type InferObj<T extends Record<string, any>> =
  { -readonly [k in keyof T as T[k] extends OptionalOut ? never : k]: T[k]["_zod"]["output"] } &
  { -readonly [k in keyof T as T[k] extends OptionalOut ? k : never]?: T[k]["_zod"]["output"] };
declare const out: InferObj<{ age: OptNumSchema }>;
const ageStrict: number = out.age;
`
	bad_res := _s2a_check(bad)
	defer check_memory_result_destroy(&bad_res)
	_s2a_expect_code(t, &bad_res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
}

// =============================================================================
// 7. Lazy Conditional Branch `this` Restoration + Type Predicate `infer`
// =============================================================================

@(test)
test_s2a_conditional_lazy_branch_this_type_and_predicate_infer :: proc(t: ^testing.T) {
	src := `
interface Schema<O = unknown> {
  _out: O;
  refine<Ch extends (arg: this["_out"]) => unknown>(
    check: Ch,
  ): Ch extends (arg: any) => arg is infer R ? this & Schema<R> : this;
}

interface ObjSchema extends Schema<{ name: string; tags: string[] }> {
  kind: "object";
}

declare const userSchema: ObjSchema;
const refinedBool = userSchema.refine((u) => u.name.length > 0);
const kindOk: "object" = refinedBool.kind;
const tagsOk: string[] = refinedBool._out.tags;

declare const strSchema: Schema<string>;
const refinedPred = strSchema.refine((s): s is "admin" => s === "admin");
const predOut: "admin" = refinedPred._out;
`
	res := _s2a_check(src)
	defer check_memory_result_destroy(&res)
	_s2a_expect_ok(t, &res)

	bad := `
interface Schema<O = unknown> {
  _out: O;
  refine<Ch extends (arg: this["_out"]) => unknown>(
    check: Ch,
  ): Ch extends (arg: any) => arg is infer R ? this & Schema<R> : this;
}
declare const strSchema: Schema<string>;
const refinedBool = strSchema.refine((s) => s.length > 0);
const badNum: number = refinedBool._out;
`
	bad_res := _s2a_check(bad)
	defer check_memory_result_destroy(&bad_res)
	_s2a_expect_code(t, &bad_res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
}

// =============================================================================
// 8. Conditional & Union Rest-Tuple Generic Inference (`atom`)
// =============================================================================

@(test)
test_s2a_inference_conditional_and_union_rest_tuple_params :: proc(t: ^testing.T) {
	src := `
interface WritableAtom<Value> {
  get(): Value;
  set(v: Value): void;
}

declare function atom<Value>(
  ...args: undefined extends Value ? [] | [Value] : [Value]
): WritableAtom<Value>;

const $num = atom(42);
const n: number = $num.get();
$num.set(100);

const $obj = atom({ id: 1, name: "a" });
const id: number = $obj.get().id;

const $opt = atom<number | undefined>();
const optVal: number | undefined = $opt.get();

declare function optPair<T>(...args: [] | [T]): T;
const p: string = optPair("hello");
`
	res := _s2a_check(src)
	defer check_memory_result_destroy(&res)
	_s2a_expect_ok(t, &res)

	bad := `
interface WritableAtom<Value> {
  get(): Value;
  set(v: Value): void;
}
declare function atom<Value>(
  ...args: undefined extends Value ? [] | [Value] : [Value]
): WritableAtom<Value>;
const $num = atom(42);
$num.set("not a number");
`
	bad_res := _s2a_check(bad)
	defer check_memory_result_destroy(&bad_res)
	_s2a_expect_code(t, &bad_res, diag.DIAG_T_ARG_NOT_ASSIGNABLE)
}

// =============================================================================
// 9. Union Target Unmatched Source Priority (`MaybeGetter<T>` & `extract`)
// =============================================================================

@(test)
test_s2a_inference_union_target_unmatched_sources_priority :: proc(t: ^testing.T) {
	src := `
type Getter<T> = () => T;
type MaybeGetter<T> = T | Getter<T>;

declare function get<T>(value: MaybeGetter<T>): T;
declare function extract<T>(value: MaybeGetter<T>): T;
declare function extract<T>(value: MaybeGetter<T | undefined>, defaultValue: T): T;

declare const capacity: MaybeGetter<number> | undefined;
const capVal: number | undefined = get(capacity);
const capExt: number | undefined = extract(capacity);

const fromGetter: number = get(() => 42);
const fromValue: number = get(42);

declare const styleProp: "height" | "minHeight" | undefined;
const sp: "height" | "minHeight" = extract(styleProp, "height");

declare const maxHeight: number | undefined;
const mh: number | undefined = extract(maxHeight, undefined);
`
	res := _s2a_check(src)
	defer check_memory_result_destroy(&res)
	_s2a_expect_ok(t, &res)

	bad := `
type MaybeGetter<T> = T | (() => T);
declare function get<T>(value: MaybeGetter<T>): T;
declare const capacity: MaybeGetter<number> | undefined;
const strictNum: number = get(capacity);
`
	bad_res := _s2a_check(bad)
	defer check_memory_result_destroy(&bad_res)
	_s2a_expect_code(t, &bad_res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
}

// =============================================================================
// 10. Nested Generic Call Context Non-Leak + Mapped Reverse-Infer + Self-Ref Guard
// =============================================================================

@(test)
test_s2a_inference_pass1_no_outer_tparam_leak_and_mapped_reverse_infer :: proc(t: ^testing.T) {
	src := `
type SetState<T> = {
  _(partial: T | Partial<T> | { _(state: T): T | Partial<T> }["_"], replace?: false): void;
  _(state: T | { _(state: T): T }["_"], replace: true): void;
}["_"];
interface StoreApi<T> {
  setState: SetState<T>;
  getState: () => T;
}
type StateCreator<T, Mos extends [string, unknown][] = [], U = T> = ((
  set: SetState<T>,
  get: () => T,
  store: StoreApi<T>,
) => U) & { $$m?: Mos };

declare function wrap<T, Mos extends [string, unknown][] = [], U = T>(
  init: StateCreator<T, Mos, U>,
): StateCreator<T, [["wrap", never], ...Mos], U>;

declare function createStore<T, Mos extends [string, unknown][] = []>(
  init: StateCreator<T, Mos>,
): StoreApi<T>;
declare function createStore<T>(): <Mos extends [string, unknown][] = []>(
  init: StateCreator<T, Mos>,
) => StoreApi<T>;

const api1 = createStore(wrap(() => ({ count: 0 })));
const c1: number = api1.getState().count;

const api2 = createStore((...args) => {
  return { value: null };
});
const v2: null = api2.getState().value;

function forward<T, Mos extends [string, unknown][] = []>(init: StateCreator<T, Mos>): StoreApi<T> {
  return createStore(init);
}
`
	res := _s2a_check(src)
	defer check_memory_result_destroy(&res)
	_s2a_expect_ok(t, &res)
}
