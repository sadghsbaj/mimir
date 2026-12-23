package checker

import "core:log"
import "core:os"
import "core:strings"
import "core:testing"
import "mimir:diag"
import binder "mimir_check:binder"
import program "mimir_check:program"
import ct "mimir_check:types"

// =============================================================================
// Local Test Helpers
// =============================================================================

@(private = "file")
_alg_check :: proc(
	src: string,
	cfg: program.Load_Config = program.DEFAULT_LOAD_CONFIG,
) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	return check_memory_files(files[:], roots[:], cfg)
}

@(private = "file")
_alg_has_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> bool {
	for d in res.diags.items {
		if d.code == code {
			return true
		}
	}
	return false
}

@(private = "file")
_alg_count_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> int {
	n := 0
	for d in res.diags.items {
		if d.code == code {
			n += 1
		}
	}
	return n
}

@(private = "file")
_alg_log_diags :: proc(res: ^Check_Memory_Result) {
	for d in res.diags.items {
		log.errorf("diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
	}
}

@(private = "file")
_alg_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result) {
	if res.has_errors {
		_alg_log_diags(res)
	}
	testing.expect(t, res.ok, "expected 0 typechecker errors")
}

@(private = "file")
_alg_expect_code :: proc(t: ^testing.T, res: ^Check_Memory_Result, code: diag.Diag_Code) {
	if !_alg_has_code(res, code) {
		log.errorf("expected diag code %v, got %d diagnostics:", code, len(res.diags.items))
		_alg_log_diags(res)
	}
	testing.expect(t, _alg_has_code(res, code), "expected specific diagnostic code")
}

@(private = "file")
_find_ts_lib_dir :: proc() -> (dir: string, owned: bool, ok: bool) {
	candidates := [?]string{
		"references/typescript/src/lib",
		"../../../references/typescript/src/lib",
	}
	for c in candidates {
		if os.is_dir(c) {
			return c, false, true
		}
	}
	env_dir, env_found := os.lookup_env("MIMIR_TS_LIB_DIR", context.allocator)
	if env_found {
		if len(env_dir) > 0 && os.is_dir(env_dir) {
			return env_dir, true, true
		}
		delete(env_dir, context.allocator)
	}
	env_refs, refs_found := os.lookup_env("MIMIR_REFERENCES_DIR", context.allocator)
	if refs_found {
		defer delete(env_refs, context.allocator)
		if len(env_refs) > 0 {
			joined, _ := strings.concatenate({env_refs, "/typescript/src/lib"}, context.allocator)
			if os.is_dir(joined) {
				return joined, true, true
			}
			delete(joined, context.allocator)
		}
	}
	return "", false, false
}

// =============================================================================
// 1. All Built-in Utility Types End-to-End
// =============================================================================

@(test)
test_algebra_all_builtin_utility_types :: proc(t: ^testing.T) {
	// Positive coverage of every built-in utility type in prelude.
	{
		res := _alg_check(`
			interface User {
				id: number;
				name?: string;
				readonly role: "admin" | "guest";
			}

			// Partial, Required, Readonly, Pick, Omit, Record
			const p1: Partial<User> = {};
			const p2: Partial<User> = { id: 1 };
			const req: Required<User> = { id: 1, name: "Ada", role: "admin" };
			const reqName: string = req.name;
			const ro: Readonly<User> = { id: 1, role: "guest" };
			const picked: Pick<User, "id" | "name"> = { id: 42 };
			const omitted: Omit<User, "role"> = { id: 7 };
			const recLit: Record<"x" | "y", number> = { x: 1, y: 2 };
			const recStr: Record<string, boolean> = { a: true, b: false };
			const recVal: boolean = recStr["anything"];

			// Exclude, Extract, NonNullable
			type E1 = Exclude<"a" | "b" | "c", "a" | "c">;
			const e1: E1 = "b";
			type E2 = Extract<string | number | boolean, string | boolean>;
			const e2a: E2 = "ok";
			const e2b: E2 = true;
			type NN = NonNullable<string | number | null | undefined>;
			const nn1: NN = "hi";
			const nn2: NN = 42;

			// Parameters, ReturnType, ConstructorParameters, InstanceType
			type Fn = (a: string, b: number, c?: boolean) => { ok: true };
			const params: Parameters<Fn> = ["hi", 10];
			const paramsFull: Parameters<Fn> = ["hi", 10, true];
			const ret: ReturnType<Fn> = { ok: true };

			class Widget {
				constructor(public label: string, public count: number) {}
				render(): string { return this.label; }
			}
			const cparams: ConstructorParameters<typeof Widget> = ["btn", 3];
			declare const inst: InstanceType<typeof Widget>;
			const lbl: string = inst.label;
			const rendered: string = inst.render();

			// Awaited (single, deeply nested, union, non-promise)
			type Aw1 = Awaited<Promise<number>>;
			const aw1: Aw1 = 42;
			type Aw2 = Awaited<Promise<Promise<Promise<string>>>>;
			const aw2: Aw2 = "deep";
			type Aw3 = Awaited<Promise<boolean> | number>;
			const aw3a: Aw3 = true;
			const aw3b: Aw3 = 99;
			type Aw4 = Awaited<null | undefined>;
			const aw4: Aw4 = null;

			// Intrinsic string mappings
			const up: Uppercase<"hello"> = "HELLO";
			const lo: Lowercase<"WORLD"> = "world";
			const cap: Capitalize<"click"> = "Click";
			const uncap: Uncapitalize<"OnClick"> = "onClick";

			// NoInfer<T>
			declare function createFSM<S extends string>(states: S[], initial: NoInfer<S>): S;
			const state: "idle" | "running" = createFSM(["idle", "running"], "idle");
		`)
		defer check_memory_result_destroy(&res)
		_alg_expect_ok(t, &res)
	}

	// Negative tests proving every utility type actually catches violations!
	{
		res := _alg_check(`
			interface User { id: number; name?: string; role: string }
			const badReq: Required<User> = { id: 1, role: "a" };
			const badOmit: Omit<User, "role"> = { id: 1, role: "a" };
			const ro: Readonly<User> = { id: 1, role: "a" };
			ro.id = 2;

			type E1 = Exclude<"a" | "b" | "c", "b">;
			const badExcl: E1 = "b";

			type E2 = Extract<"a" | "b", "b" | "c">;
			const badExtr: E2 = "a";

			type NN = NonNullable<string | null | undefined>;
			const badNN1: NN = null;
			const badNN2: NN = undefined;

			type Aw = Awaited<Promise<Promise<number>>>;
			const badAw: Aw = "not a number";

			type Ret = ReturnType<() => number>;
			const badRet: Ret = "nope";

			type P = Parameters<(x: string, y: number) => void>;
			const badParams: P = [123, "wrong"];

			const badUp: Uppercase<"hi"> = "hi";

			// NoInfer must reject unknown initial state instead of widening S!
			declare function createFSM<S extends string>(states: S[], initial: NoInfer<S>): S;
			createFSM(["idle", "running"], "bogus");
		`)
		defer check_memory_result_destroy(&res)
		_alg_expect_code(t, &res, diag.DIAG_T_EXCESS_PROPERTY)
		_alg_expect_code(t, &res, diag.DIAG_T_READONLY_ASSIGN)
		_alg_expect_code(t, &res, diag.DIAG_T_ARG_NOT_ASSIGNABLE)
		testing.expect(t, _alg_count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE) >= 8, "expected multiple assignability failures")
	}
}

// =============================================================================
// 2. `keyof T` & `T[K]` Indexed Access
// =============================================================================

@(test)
test_algebra_keyof_and_indexed_access :: proc(t: ^testing.T) {
	{
		res := _alg_check(`
			// keyof Union = Intersection of keys!
			type UKeys = keyof ({ a: 1; b: 2 } | { b: 3; c: 4 });
			const uk: UKeys = "b";

			// keyof Intersection = Union of keys!
			type IKeys = keyof ({ a: 1 } & { b: 2 });
			const ik1: IKeys = "a";
			const ik2: IKeys = "b";

			// keyof any / never / unknown / primitive
			type KAny = keyof any;
			const ka1: KAny = "s";
			const ka2: KAny = 1;
			type KNever = keyof never;
			const kn1: KNever = "x";
			const kn2: KNever = 42;
			type KStr = keyof string;
			const ks1: KStr = "length";
			const ks2: KStr = "toUpperCase";

			// Tuple indexing: T[0], T[1], T[number], T["length"], variadic rest
			type Pair = [string, number, boolean];
			const t0: Pair[0] = "hi";
			const t1: Pair[1] = 123;
			const tLen: Pair["length"] = 3;
			const tElem1: Pair[number] = "a";
			const tElem2: Pair[number] = 1;
			const tElem3: Pair[number] = false;

			// Array indexing
			type Arr = string[];
			const aElem: Arr[number] = "hello";
			const aLen: Arr["length"] = 10;

			// Nested & distributive T[K]
			interface Deep { nested: { x: number; y: string } }
			const deepX: Deep["nested"]["x"] = 5;
			type UnionIdx = Deep["nested"]["x" | "y"];
			const ui1: UnionIdx = 1;
			const ui2: UnionIdx = "s";
			type UnionObj = ({ v: number } | { v: string })["v"];
			const uo1: UnionObj = 1;
			const uo2: UnionObj = "s";

			// Record<string, V>[string]
			type RecVal = Record<string, number>[string];
			const rv: RecVal = 99;
		`)
		defer check_memory_result_destroy(&res)
		_alg_expect_ok(t, &res)
	}

	// Negative tests: keyof union excludes non-common keys; keyof unknown is never; tuple length is exact literal.
	{
		res := _alg_check(`
			type UKeys = keyof ({ a: 1; b: 2 } | { b: 3; c: 4 });
			const badA: UKeys = "a";
			const badC: UKeys = "c";

			type KUnk = keyof unknown;
			const badUnk: KUnk = "anything";

			type Pair = [string, number];
			const badLen: Pair["length"] = 5;
			const badIdx0: Pair[0] = 42;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _alg_count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 5)
	}
}

// =============================================================================
// 3. Mapped Types (Key Remapping `as`, Filtering `as never`, Modifiers, Tuple/Array)
// =============================================================================

@(test)
test_algebra_mapped_types :: proc(t: ^testing.T) {
	{
		res := _alg_check(`
			interface Person {
				readonly id: number;
				name: string;
				secret?: string;
			}

			// Key remapping with template literals + Capitalize
			type Getters<T> = {
				[K in keyof T as ` + "`get${Capitalize<K & string>}`" + `]: () => T[K];
			};
			const g: Getters<{ name: string; age: number }> = {
				getName: () => "Ada",
				getAge: () => 36,
			};
			const gn: string = g.getName();
			const ga: number = g.getAge();

			// Filtering keys via as never
			type StripKey<T, Bad> = {
				[K in keyof T as K extends Bad ? never : K]: T[K];
			};
			const stripped: StripKey<Person, "secret"> = { id: 1, name: "Ada" };

			// -readonly and -? modifier removal
			type MutableRequired<T> = { -readonly [K in keyof T]-?: T[K] };
			const mr: MutableRequired<Person> = { id: 1, name: "Ada", secret: "shh" };
			mr.id = 2;
			const sec: string = mr.secret;

			// Homomorphic Tuple preservation: Partial, Required, Readonly, custom Boxify!
			type Box<T> = { value: T };
			type Boxify<T> = { [K in keyof T]: Box<T[K]> };

			const ptup: Partial<[string, number]> = ["onlyFirst"];
			const ptup2: Partial<[string, number]> = ["a", 1];
			const rtup: Required<[string?, number?]> = ["a", 1];
			const rotup: Readonly<[string, number]> = ["a", 1];
			const btup: Boxify<[string, number]> = [{ value: "hi" }, { value: 42 }];
			const b0: string = btup[0].value;
			const b1: number = btup[1].value;

			// Homomorphic Array preservation
			const roArr: Readonly<number[]> = [1, 2, 3];
			const boxArr: Boxify<string[]> = [{ value: "a" }, { value: "b" }];
			const ba0: string = boxArr[0].value;
		`)
		defer check_memory_result_destroy(&res)
		_alg_expect_ok(t, &res)
	}

	// Negative tests: filtered key rejected as excess, Readonly tuple & array reject writes.
	{
		res := _alg_check(`
			type StripKey<T, Bad> = {
				[K in keyof T as K extends Bad ? never : K]: T[K];
			};
			const bad: StripKey<{ a: number; b: string }, "b"> = { a: 1, b: "nope" };

			const roArr: Readonly<number[]> = [1, 2];
			roArr[0] = 9;

			const roTup: Readonly<[string, number]> = ["x", 1];
			roTup[0] = "y";
		`)
		defer check_memory_result_destroy(&res)
		_alg_expect_code(t, &res, diag.DIAG_T_EXCESS_PROPERTY)
		testing.expect_value(t, _alg_count_code(&res, diag.DIAG_T_READONLY_ASSIGN), 2)
	}
}

// =============================================================================
// 4. Conditional Types, `infer U [extends C]`, & Tail-Recursion (>100 iterations!)
// =============================================================================

@(test)
test_algebra_conditional_types_infer_and_tail_recursion :: proc(t: ^testing.T) {
	{
		res := _alg_check(`
			// Distributive vs non-distributive [T] extends [U]
			type ToArrayDist<T> = T extends any ? T[] : never;
			type ToArrayNonDist<T> = [T] extends [any] ? T[] : never;
			const d1: ToArrayDist<string | number> = ["a", "b"];
			const d2: ToArrayDist<string | number> = [1, 2];
			const nd: ToArrayNonDist<string | number> = ["a", 1];

			type IsNeverDist<T> = T extends never ? true : false;
			type IsNeverBoxed<T> = [T] extends [never] ? true : false;
			const isNvBoxed: IsNeverBoxed<never> = true;
			const notNvBoxed: IsNeverBoxed<string> = false;

			// TS 4.7 infer U extends Constraint
			type FirstIfString<T> = T extends [infer S extends string, ...any[]] ? S : never;
			const fs1: FirstIfString<["hello", 42]> = "hello";
			type NoMatch = FirstIfString<[123, "hello"]>;
			type CheckNoMatch = [NoMatch] extends [never] ? true : false;
			const cnm: CheckNoMatch = true;

			// Generic Type_Reference infer: Map, Array, PromiseLike
			type MapValue<T> = T extends Map<any, infer V> ? V : never;
			const mv: MapValue<Map<string, boolean>> = true;
			type ArrayElem<T> = T extends Array<infer E> ? E : never;
			const ae: ArrayElem<number[]> = 7;

			// Tuple head/tail/init/last infer
			type Head<T extends any[]> = T extends [infer H, ...any[]] ? H : never;
			type Tail<T extends any[]> = T extends [any, ...infer R] ? R : never;
			type Init<T extends any[]> = T extends [...infer I, any] ? I : never;
			type Last<T extends any[]> = T extends [...any[], infer L] ? L : never;

			const h: Head<[1, 2, 3]> = 1;
			const tl: Tail<[1, 2, 3]> = [2, 3];
			const ini: Init<[1, 2, 3]> = [1, 2];
			const lst: Last<[1, 2, 3]> = 3;

			// Template literal infer (including infer N extends number!)
			type SplitDash<S extends string> = S extends ` + "`${infer A}-${infer B}`" + ` ? [A, B] : never;
			const sd: SplitDash<"foo-bar-baz"> = ["foo", "bar-baz"];

			type ExtractNum<S extends string> = S extends ` + "`v${infer N extends number}`" + ` ? N : never;
			const en: ExtractNum<"v42"> = 42;

			// Tail-recursive conditional types: TrimLeft (>120 spaces!) & SplitAcc!
			type TrimLeft<S extends string> = S extends ` + "` ${infer R}`" + ` ? TrimLeft<R> : S;
			type Trimmed120 = TrimLeft<"                                                                                                                        done">;
			const t120: Trimmed120 = "done";

			type SplitAcc<S extends string, D extends string, Acc extends string[] = []> =
				S extends ` + "`${infer H}${D}${infer T}`" + `
					? SplitAcc<T, D, [...Acc, H]>
					: [...Acc, S];
			type Parts = SplitAcc<"a/b/c/d", "/">;
			const parts: Parts = ["a", "b", "c", "d"];
		`)
		defer check_memory_result_destroy(&res)
		_alg_expect_ok(t, &res)
	}

	// Negative tests: non-distributive array rejects mixed vs single, infinite tail recursion hits limit cleanly!
	{
		res := _alg_check(`
			type ToArrayDist<T> = T extends any ? T[] : never;
			const badMixed: ToArrayDist<string | number> = ["a", 1];

			type Inf<T> = T extends any ? Inf<T> : never;
			type Boom = Inf<1>;
		`)
		defer check_memory_result_destroy(&res)
		_alg_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
		_alg_expect_code(t, &res, diag.DIAG_T_TYPE_COMPLEXITY_LIMIT)
	}
}

// =============================================================================
// 5. Template Literal Types, String Mapping Distribution & Complexity Cap
// =============================================================================

@(test)
test_algebra_template_literals_and_cap :: proc(t: ^testing.T) {
	{
		res := _alg_check(`
			// Union cartesian expansion
			type Grid = ` + "`${\"a\" | \"b\"}_${1 | 2}`" + `;
			const g1: Grid = "a_1";
			const g2: Grid = "a_2";
			const g3: Grid = "b_1";
			const g4: Grid = "b_2";

			// Capitalize / Uppercase distribution over unions AND template literals
			type CapTpl = Capitalize<` + "`hello_${string}`" + `>;
			const ct1: CapTpl = "Hello_world";
			type UpUnion = Uppercase<"get" | "post">;
			const uu1: UpUnion = "GET";
			const uu2: UpUnion = "POST";

			// Template literal assignability
			type EventName = ` + "`on${string}`" + `;
			const ev: EventName = "onClick";

			type UserId = ` + "`user_${number}`" + `;
			const uid: UserId = "user_42";
			const uidNeg: UserId = "user_-3.5";

			type Flag = ` + "`flag_${boolean}`" + `;
			const fl1: Flag = "flag_true";
			const fl2: Flag = "flag_false";

			// Template-to-template assignability
			declare const numPrefix: ` + "`prefix_${number}`" + `;
			const strPrefix: ` + "`prefix_${string}`" + ` = numPrefix;
		`)
		defer check_memory_result_destroy(&res)
		_alg_expect_ok(t, &res)
	}

	// Negative template literal assignability + cross-product complexity cap (10^6 > 100,000)!
	{
		res := _alg_check(`
			type EventName = ` + "`on${string}`" + `;
			const badEv: EventName = "bad";

			type UserId = ` + "`user_${number}`" + `;
			const badUid: UserId = "user_abc";

			type Flag = ` + "`flag_${boolean}`" + `;
			const badFlag: Flag = "flag_yes";

			type Grid = ` + "`${\"a\" | \"b\"}_${1 | 2}`" + `;
			const badGrid: Grid = "c_1";

			type CapTpl = Capitalize<` + "`hello_${string}`" + `>;
			const badCap: CapTpl = "hello_world";

			type D = "0" | "1" | "2" | "3" | "4" | "5" | "6" | "7" | "8" | "9";
			type TooBig = ` + "`${D}${D}${D}${D}${D}${D}`" + `;
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _alg_count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 5)
		_alg_expect_code(t, &res, diag.DIAG_T_TYPE_COMPLEXITY_LIMIT)
	}
}

// =============================================================================
// 6. Variadic Tuples (Flattening + Leading/Middle/Trailing Rest Assignability)
// =============================================================================

@(test)
test_algebra_variadic_tuples :: proc(t: ^testing.T) {
	{
		res := _alg_check(`
			// Spread flattening
			type Flat = [...[1, 2], 3, ...[4, 5]];
			const f: Flat = [1, 2, 3, 4, 5];

			type Concat<A extends any[], B extends any[]> = [...A, ...B];
			const c: Concat<[string, number], [boolean]> = ["hi", 1, true];

			// Leading rest assignability: [number, number, string] -> [...number[], string]
			type LeadRest = [...number[], string];
			const lr1: LeadRest = [1, 2, "end"];
			const lr2: LeadRest = ["onlyEnd"];

			// Middle rest assignability: [boolean, number, number, string] -> [boolean, ...number[], string]
			type MidRest = [boolean, ...number[], string];
			const mr1: MidRest = [true, 1, 2, "end"];
			const mr2: MidRest = [false, "end"];

			// Trailing rest assignability
			type TrailRest = [string, ...number[]];
			const tr1: TrailRest = ["head"];
			const tr2: TrailRest = ["head", 1, 2, 3];
		`)
		defer check_memory_result_destroy(&res)
		_alg_expect_ok(t, &res)
	}

	// Negative variadic tuple tests!
	{
		res := _alg_check(`
			type LeadRest = [...number[], string];
			const bad1: LeadRest = ["wrong", 42];
			const bad2: LeadRest = [];

			type MidRest = [boolean, ...number[], string];
			const bad3: MidRest = [true, "notNum", "end"];
			const bad4: MidRest = [123, 1, "end"];
		`)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _alg_count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 4)
	}
}

// =============================================================================
// 7. Generic Constraints, Defaults & Lazy Generic Member Instantiation
// =============================================================================

@(test)
test_algebra_generic_constraints_defaults_and_lazy_refs :: proc(t: ^testing.T) {
	{
		res := _alg_check(`
			// Dependent constraint <T, K extends keyof T> & default <T, U = T[]>
			interface PairBox<T, U = T[]> {
				item: T;
				list: U;
			}
			const pb: PairBox<number> = { item: 1, list: [1, 2, 3] };
			const pItem: number = pb.item;
			const pList: number[] = pb.list;

			type PropOf<T, K extends keyof T> = T[K];
			const age: PropOf<{ name: string; age: number }, "age"> = 30;

			// Lazy member instantiation check on Array<number> & Map<string, number>
			const nums: number[] = [1, 2, 3];
			const len: number = nums.length;
		`)
		defer check_memory_result_destroy(&res)
		_alg_expect_ok(t, &res)

		// Verify `nums` (`Array<number>`) stayed LAZILY materialized (only `length` cached, NOT all 50+ methods!).
		main_meta, found := program.program_file_by_path(res.prog, "/app/main.ts")
		testing.expect(t, found)
		if found {
			f := binder.get_file(&res.prog.pb, main_meta.file_id)
			nums_atom, a_ok := lookup_pb_atom(res.checker, "nums")
			testing.expect(t, a_ok)
			nums_sym := binder.resolve_name(&res.prog.pb, main_meta.file_id, f.program.id, nums_atom)
			nums_t := get_type_of_symbol(res.checker, nums_sym)
			h := ct.store_header(&res.checker.store, nums_t)
			obj := ct.store_object(&res.checker.store, nums_t)
			testing.expect(t, h != nil && (.Reference in h.object_flags), "expected Type_Reference for number[]")
			testing.expect(t, h != nil && (.Members_Resolved not_in h.object_flags), "expected lazy Type_Reference (not eagerly materialized)")
			testing.expect(t, obj != nil && len(ct.object_props(&res.checker.store, obj)) == 1, "expected only `length` lazily cached on number[]")
		}
	}

	// Constraint violations & count mismatches
	{
		res := _alg_check(`
			type PropOf<T, K extends keyof T> = T[K];
			type BadKey = PropOf<{ a: number }, "missing">;

			interface Box<T, U = T[]> { item: T; list: U }
			type TooFew = Box;
			type TooMany = Box<number, number[], string>;
		`)
		defer check_memory_result_destroy(&res)
		_alg_expect_code(t, &res, diag.DIAG_T_TYPE_ARG_CONSTRAINT)
		testing.expect_value(t, _alg_count_code(&res, diag.DIAG_T_TYPE_ARG_COUNT), 2)
	}
}

// =============================================================================
// 8. 2-Phase Overload Resolution & Discriminated Union Contextual Typing
// =============================================================================

@(test)
test_algebra_overloads_and_contextual_unions :: proc(t: ^testing.T) {
	{
		res := _alg_check(`
			interface BaseEv { type: string }
			interface MouseEv extends BaseEv { clientX: number }
			interface KeyEv extends BaseEv { keyCode: number }

			// General string overload declared FIRST — specialized literal overloads MUST win!
			declare function on(ev: string, cb: (e: BaseEv) => void): string;
			declare function on(ev: "click", cb: (e: MouseEv) => void): number;
			declare function on(ev: "keydown", cb: (e: KeyEv) => void): boolean;

			const rClick: number = on("click", e => {
				const x: number = e.clientX;
			});
			const rKey: boolean = on("keydown", e => {
				const k: number = e.keyCode;
			});
			const rOther: string = on("custom", e => {
				const ty: string = e.type;
			});

			// 2-Phase Subtype vs Assignable: void return relaxation happens in Phase 2!
			declare function invoke(cb: () => undefined): 1;
			declare function invoke(cb: () => void): 2;
			const rVoid: 2 = invoke(() => 42);
			const rUndef: 1 = invoke(() => undefined);

			// Overload selection by explicit parameter signature (tsgo parity: unannotated callback selects first applicable overload).
			declare function run(cb: (x: { a: number }) => number): number;
			declare function run(cb: (x: { b: string }) => string): string;
			const rStr: string = run((x: { b: string }) => x.b);
			const rNum: number = run(x => x.a);

			// Discriminated union contextual object literal typing (including callback BEFORE discriminant!)
			type Action =
				| { kind: "num"; value: number; handle: (x: number) => number }
				| { kind: "str"; value: string; handle: (s: string) => number };

			const a1: Action = {
				kind: "str",
				value: "hello",
				handle: s => s.length,
			};
			const a2: Action = {
				handle: x => x + 1,
				kind: "num",
				value: 10,
			};
		`)
		defer check_memory_result_destroy(&res)
		_alg_expect_ok(t, &res)
	}

	// Wrong overload -> DIAG_T_NO_OVERLOAD_MATCHES!
	{
		res := _alg_check(`
			declare function parse(x: "json"): object;
			declare function parse(x: "num"): number;
			parse("xml");
		`)
		defer check_memory_result_destroy(&res)
		_alg_expect_code(t, &res, diag.DIAG_T_NO_OVERLOAD_MATCHES)
	}
}

// =============================================================================
// 9. Real-World `es5.d.ts` + `es2015.d.ts` Smoke Check
// =============================================================================

@(test)
test_algebra_real_es5_es2015_libs_smoke :: proc(t: ^testing.T) {
	lib_dir, owned, found := _find_ts_lib_dir()
	if !found {
		log.info("skipping real es5+es2015 smoke test: references/typescript/src/lib not present")
		return
	}
	defer if owned {
		delete(lib_dir, context.allocator)
	}

	libs := [2]string{"es5", "es2015"}
	cfg := program.default_load_config()
	cfg.use_builtin_prelude = false
	cfg.lib_dir = lib_dir
	cfg.options.lib = libs[:]
	cfg.options.present += {.Lib}

	res := _alg_check(`
		interface User {
			id: number;
			name: string;
			email?: string;
		}

		type UserUpdate = Partial<Omit<User, "id">>;

		function makeUser(id: number, name: string): User {
			return { id, name };
		}
		type Created = ReturnType<typeof makeUser>;

		async function pipeline(users: Created[]): Promise<number[]> {
			const names: string[] = users.map(u => u.name);
			const longNames: string[] = names.filter(n => n.length > 2);
			const lengths: number[] = longNames.map(n => n.length);

			const lookup = new Map<string, UserUpdate>();
			lookup.set("u1", { name: "Ada" });
			const maybe: UserUpdate | undefined = lookup.get("u1");

			const resolved: Promise<number> = Promise.resolve(Promise.resolve(lengths.length));
			declare const nestedP: Promise<Promise<number>>;
			type Unwrapped = Awaited<typeof nestedP>;
			const count: Unwrapped = await resolved;
			const count2: Unwrapped = await nestedP;
			return [count, count2, maybe ? 1 : 0];
		}
	`, cfg)
	defer check_memory_result_destroy(&res)
	_alg_expect_ok(t, &res)
}

// =============================================================================
// 10. Conformance Regression Tests (Pattern Index, Contravariant infer,
//     Variadic Tuples, Recursive Json, Branded Unique Symbols, T[K] Constraints)
// =============================================================================

@(test)
test_conformance_type_algebra_and_relater_fixes :: proc(t: ^testing.T) {
	// 1. FP-5: Template-literal & union pattern index signatures (zero-alloc excess & value check).
	{
		res := _alg_check(`
			interface DataAttrs {
				id: string;
				[k: ` + "`data-${string}`" + `]: string;
			}
			export const ok1: DataAttrs = {
				id: "btn-1",
				"data-testid": "submit",
				"data-state": "open",
			};
			interface AriaOrData {
				[k: ` + "`data-${string}` | `aria-${string}`" + `]: string;
			}
			export const ok2: AriaOrData | { other: number } = {
				"data-id": "1",
				"aria-label": "close",
			};
		`)
		defer check_memory_result_destroy(&res)
		_alg_expect_ok(t, &res)
	}
	{
		res := _alg_check(`
			interface DataAttrs {
				id: string;
				[k: ` + "`data-${string}`" + `]: string;
			}
			export const badVal: DataAttrs = {
				id: "btn-1",
				"data-count": 42,
			};
		`)
		defer check_memory_result_destroy(&res)
		_alg_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
	{
		res := _alg_check(`
			interface DataAttrs {
				id: string;
				[k: ` + "`data-${string}`" + `]: string;
			}
			export const badKey: DataAttrs = {
				id: "btn-1",
				unknownKey: "nope",
			};
		`)
		defer check_memory_result_destroy(&res)
		_alg_expect_code(t, &res, diag.DIAG_T_EXCESS_PROPERTY)
	}

	// 2. FP-6: Contravariant infer U intersection (multi-param & object-wrapped unions).
	{
		res := _alg_check(`
			type UnionToIntersection<U> = (U extends unknown ? (k: U) => void : never) extends (k: infer I) => void ? I : never;
			type Combined = UnionToIntersection<{ a: number } | { b: string }>;
			export const ok1: Combined = { a: 1, b: "ok" };

			type IntersectParams<F> = F extends (a: infer U, b: infer U) => void ? U : never;
			type Both = IntersectParams<(a: { x: number }, b: { y: string }) => void>;
			export const ok2: Both = { x: 1, y: "ok" };

			type MergeHandlers<T> = T extends { on: (x: infer U) => void } ? U : never;
			type Merged = MergeHandlers<{ on: (x: { a: number }) => void } | { on: (x: { b: boolean }) => void }>;
			export const ok3: Merged = { a: 1, b: true };
		`)
		defer check_memory_result_destroy(&res)
		_alg_expect_ok(t, &res)
	}
	{
		res := _alg_check(`
			type IntersectParams<F> = F extends (a: infer U, b: infer U) => void ? U : never;
			type Both = IntersectParams<(a: { x: number }, b: { y: string }) => void>;
			export const bad: Both = { x: 1 };
		`)
		defer check_memory_result_destroy(&res)
		_alg_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}

	// 3. FP-12: Variadic tuple spreads, readonly spreads, and rest tuple callable parameters.
	{
		res := _alg_check(`
			export function g1<T extends readonly unknown[]>(x: T): readonly [...T] { return x; }
			export function g2<T extends unknown[]>(x: T): [...T] { return x; }
			export function g5<T extends string[], U extends string[]>(x: [...T, ...U]): [...string[]] { return x; }
			export function g7<T extends readonly unknown[]>(x: [...T]): readonly unknown[] { return x; }
			const fn1: (a: number, ...rest: string[]) => void = (_a, ..._r) => {};
			export const f1: (...args: [number, ...string[]]) => void = fn1;
			const add3 = (a: number, b: string, c: boolean) => a + b.length + (c ? 1 : 0);
			export const f2: (...args: [number, string, boolean]) => number = add3;
		`)
		defer check_memory_result_destroy(&res)
		_alg_expect_ok(t, &res)
	}
	{
		res := _alg_check(`
			export function badRo<T extends readonly unknown[]>(x: T): [...T] { return x; }
		`)
		defer check_memory_result_destroy(&res)
		_alg_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
	{
		res := _alg_check(`
			export function badDistinct<T extends unknown[], U extends unknown[]>(x: [...T]): [...U] { return x; }
		`)
		defer check_memory_result_destroy(&res)
		_alg_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}

	// 4. Recursive Json rejects nested callables while allowing valid nested JSON and `{ [k: string]: any }`.
	{
		res := _alg_check(`
			type Json = string | number | boolean | null | Json[] | { [key: string]: Json };
			export const ok: Json = { a: 1, nested: { arr: ["x", null, true] } };
			export const anyRec: { [k: string]: any } = () => 1;
		`)
		defer check_memory_result_destroy(&res)
		_alg_expect_ok(t, &res)
	}
	{
		res := _alg_check(`
			type Json = string | number | boolean | null | Json[] | { [key: string]: Json };
			export const bad: Json = { nested: { handler: () => 1 } };
		`)
		defer check_memory_result_destroy(&res)
		_alg_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}

	// 5. Unique-symbol branded nominal types catch mismatched brands and preserve keyof/indexed access.
	{
		res := _alg_check(`
			declare const brand: unique symbol;
			type Brand<T, B extends string> = T & { readonly [brand]: B };
			type UserId = Brand<string, "UserId">;
			function fetchUser(id: UserId): string { return id; }
			declare const uid: UserId;
			export const ok: string = fetchUser(uid);
			type Tag = UserId[typeof brand];
			export const tag: "UserId" = "UserId" as Tag;
		`)
		defer check_memory_result_destroy(&res)
		_alg_expect_ok(t, &res)
	}
	{
		res := _alg_check(`
			declare const brand: unique symbol;
			type Brand<T, B extends string> = T & { readonly [brand]: B };
			type UserId = Brand<string, "UserId">;
			type OrderId = Brand<string, "OrderId">;
			function fetchUser(id: UserId): string { return id; }
			declare const oid: OrderId;
			export const bad = fetchUser(oid);
		`)
		defer check_memory_result_destroy(&res)
		_alg_expect_code(t, &res, diag.DIAG_T_ARG_NOT_ASSIGNABLE)
	}

	// 6. Indexed access T[K] base constraint satisfaction for Record<string, Schema<any, any>>.
	{
		res := _alg_check(`
			interface Schema<Out, In = Out> { readonly _out: Out; readonly _in: In; }
			type Infer<S extends Schema<any, any>> = S["_out"];
			type Shape = Record<string, Schema<any, any>>;
			type ObjectOut<T extends Shape> = { [K in keyof T]: Infer<T[K]> };
			export type Out = ObjectOut<{ a: Schema<number>; b: Schema<string> }>;
			export const ok: Out = { a: 1, b: "hi" };
		`)
		defer check_memory_result_destroy(&res)
		_alg_expect_ok(t, &res)
	}
	{
		res := _alg_check(`
			interface Schema<Out, In = Out> { readonly _out: Out; readonly _in: In; }
			type Infer<S extends Schema<any, any>> = S["_out"];
			type FixedObj = { a: Schema<number>; b: Schema<string> };
			type FixedOut<T extends FixedObj> = { [K in keyof T]: Infer<T[K]> };
			export type Bad = FixedOut<FixedObj>;
		`)
		defer check_memory_result_destroy(&res)
		_alg_expect_code(t, &res, diag.DIAG_T_TYPE_ARG_CONSTRAINT)
	}
}

@(test)
test_algebra_extended_conformance_regressions :: proc(t: ^testing.T) {
	// 1. Recursive template literal infer (`SnakeToCamel` & `Split`) carries implicit `string` constraint
	//    and masks outer `infer` bindings across recursive steps.
	{
		res := _alg_check(
			"type SnakeToCamel<S extends string> =\n" +
			"  S extends `${infer Head}_${infer Tail}`\n" +
			"    ? `${Lowercase<Head>}${Capitalize<SnakeToCamel<Tail>>}`\n" +
			"    : Lowercase<S>;\n" +
			"type Split<S extends string, D extends string> =\n" +
			"  S extends `${infer Head}${D}${infer Tail}` ? [Head, ...Split<Tail, D>] : [S];\n" +
			"export const camel: SnakeToCamel<'USER_FIRST_NAME'> = 'userFirstName';\n" +
			"export const parts: Split<'a.b.c', '.'> = ['a', 'b', 'c'];\n",
		)
		defer check_memory_result_destroy(&res)
		_alg_expect_ok(t, &res)
	}
	{
		res := _alg_check(
			"type SnakeToCamel<S extends string> =\n" +
			"  S extends `${infer Head}_${infer Tail}`\n" +
			"    ? `${Lowercase<Head>}${Capitalize<SnakeToCamel<Tail>>}`\n" +
			"    : Lowercase<S>;\n" +
			"export const bad: SnakeToCamel<'USER_FIRST_NAME'> = 'user_first_name';\n",
		)
		defer check_memory_result_destroy(&res)
		_alg_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}

	// 2. Distributive conditional over `boolean` distributes over `true | false`.
	{
		res := _alg_check(`
			type Flag<B extends boolean> = B extends true ? 'yes' : 'no';
			export const y: Flag<true> = 'yes';
			export const n: Flag<false> = 'no';
			export const both1: Flag<boolean> = 'yes';
			export const both2: Flag<boolean> = 'no';
		`)
		defer check_memory_result_destroy(&res)
		_alg_expect_ok(t, &res)
	}

	// 3. Generic type parameter default constraint check (TS2344) + contravariant `keyof` default.
	{
		res := _alg_check(`
			export type BadBox<T extends string = number> = { value: T };
		`)
		defer check_memory_result_destroy(&res)
		_alg_expect_code(t, &res, diag.DIAG_T_TYPE_ARG_CONSTRAINT)
	}
	{
		res := _alg_check(`
			export interface Comp<Props extends Record<string, any> = {}, Bindings extends keyof Props | '' = string> {
				props: Props;
				bindings?: Bindings;
			}
		`)
		defer check_memory_result_destroy(&res)
		_alg_expect_ok(t, &res)
	}

	// 4. Explicit `in` / `out` variance annotation validation (TS2636).
	{
		res := _alg_check(`
			interface Producer<out T> { get(): T; }
			interface Consumer<in T> { accept(x: T): void; }
			interface Box<in out T> { get(): T; set(v: T): void; }
			export type P = Producer<string>;
			export type C = Consumer<string>;
			export type B = Box<string>;
		`)
		defer check_memory_result_destroy(&res)
		_alg_expect_ok(t, &res)
	}
	{
		res := _alg_check(`
			export interface BrokenOut<out T> { consume: (x: T) => void; }
		`)
		defer check_memory_result_destroy(&res)
		_alg_expect_code(t, &res, diag.DIAG_T_INVALID_TYPE_PARAM)
	}
	{
		res := _alg_check(`
			export interface BrokenIn<in T> { produce: () => T; }
		`)
		defer check_memory_result_destroy(&res)
		_alg_expect_code(t, &res, diag.DIAG_T_INVALID_TYPE_PARAM)
	}

	// 5. Tuple double unbounded rest rejected (TS1262), while variadic spreads stay valid.
	{
		res := _alg_check(`
			export type Bad = [...string[], ...number[]];
		`)
		defer check_memory_result_destroy(&res)
		_alg_expect_code(t, &res, diag.DIAG_T_INVALID_TUPLE_ELEMENT)
	}
	{
		res := _alg_check(`
			export type Concat<T extends readonly unknown[], U extends readonly unknown[]> = [...T, ...U];
			export type Mid = [string, ...number[], boolean];
		`)
		defer check_memory_result_destroy(&res)
		_alg_expect_ok(t, &res)
	}

	// 6. Template literal `infer N extends number` parses negative numeric literals cleanly.
	{
		res := _alg_check(
			"type ParseNum<S extends string> = S extends `${infer N extends number}` ? N : never;\n" +
			"type IsNeg7 = ParseNum<'-7'> extends -7 ? (-7 extends ParseNum<'-7'> ? true : false) : false;\n" +
			"export const ok: IsNeg7 = true;\n" +
			"export const n2: ParseNum<'-7'> = -7 as const;\n",
		)
		defer check_memory_result_destroy(&res)
		_alg_expect_ok(t, &res)
	}

	// 7. Recursive tuple `...infer Tail` carries implicit `readonly unknown[]` constraint.
	{
		res := _alg_check(`
			type Reverse<T extends readonly unknown[]> =
				T extends readonly [infer H, ...infer Tail] ? [...Reverse<Tail>, H] : [];
			export const r: Reverse<[1, 'a', true]> = [true, 'a', 1];
		`)
		defer check_memory_result_destroy(&res)
		_alg_expect_ok(t, &res)
	}

	// 8 & 9. Mapped `as` key filtering with conditional `T[K] extends V ? K : never`.
	{
		res := _alg_check(`
			type PickByType<T, V> = { [K in keyof T as T[K] extends V ? K : never]: T[K] };
			interface Mix { a: number; b: string; c: number; d: boolean; }
			export const ok: PickByType<Mix, number> = { a: 1, c: 2 };
		`)
		defer check_memory_result_destroy(&res)
		_alg_expect_ok(t, &res)
	}
	{
		res := _alg_check(`
			type PickByType<T, V> = { [K in keyof T as T[K] extends V ? K : never]: T[K] };
			interface Mix { a: number; b: string; }
			export const bad: PickByType<Mix, number> = { a: 1, b: 'nope' };
		`)
		defer check_memory_result_destroy(&res)
		_alg_expect_code(t, &res, diag.DIAG_T_EXCESS_PROPERTY)
	}

	// 10. Mapped type `as` remapping over a discriminated union of non-key object types.
	{
		res := _alg_check(`
			type Ev = { kind: 'click'; x: number; y: number } | { kind: 'key'; code: string };
			type Handlers = { [E in Ev as E['kind']]: (e: E) => void };
			export const handlers: Handlers = {
				click: (e) => { const sum: number = e.x + e.y; void sum; },
				key: (e) => { const c: string = e.code; void c; },
			};
		`)
		defer check_memory_result_destroy(&res)
		_alg_expect_ok(t, &res)
	}

	// 11 & 13. Recursive `PathKeys<Tree>` & `OptionalKeys<Config>` (no premature mapped-index collapse).
	{
		res := _alg_check(
			"type PathKeys<T> = T extends object\n" +
			"  ? { [K in keyof T & string]: T[K] extends object ? K | `${K}.${PathKeys<T[K]>}` : K }[keyof T & string]\n" +
			"  : never;\n" +
			"interface Tree { db: { host: string; pool: { max: number } }; debug: boolean; }\n" +
			"export const k1: PathKeys<Tree> = 'db.pool.max';\n" +
			"export const k2: PathKeys<Tree> = 'db.host';\n" +
			"type OptionalKeys<T> = { [K in keyof T]-?: {} extends Pick<T, K> ? K : never }[keyof T];\n" +
			"type RequiredKeys<T> = Exclude<keyof T, OptionalKeys<T>>;\n" +
			"interface Config { host: string; port?: number; debug?: boolean; }\n" +
			"export const o1: OptionalKeys<Config> = 'port';\n" +
			"export const o2: OptionalKeys<Config> = 'debug';\n" +
			"export const r1: RequiredKeys<Config> = 'host';\n",
		)
		defer check_memory_result_destroy(&res)
		_alg_expect_ok(t, &res)
	}

	// 12. Conflicting discriminant object intersection is uninhabited (`never`).
	{
		res := _alg_check(`
			type Conflict = { kind: 'a'; x: number } & { kind: 'b'; y: string };
			export function absorb(c: Conflict): never { return c; }
		`)
		defer check_memory_result_destroy(&res)
		_alg_expect_ok(t, &res)
	}

	// 14. Non-homomorphic mapped type drops `?` optionality, while `Omit<T, K>` preserves it.
	{
		res := _alg_check(`
			interface User { id: number; bio?: string; }
			type Keys = keyof User;
			type NonHomo = { [K in Keys]: User[K] };
			export const bad: NonHomo = { id: 1 };
		`)
		defer check_memory_result_destroy(&res)
		_alg_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
	{
		res := _alg_check(`
			interface User { id: number; bio?: string; extra?: boolean; }
			export const ok: Omit<User, 'extra'> = { id: 1 };
		`)
		defer check_memory_result_destroy(&res)
		_alg_expect_ok(t, &res)
	}

	// 15. Distinct numeric enums are NOT mutually assignable, while numeric literal matches stay allowed.
	{
		res := _alg_check(`
			enum A { X = 0, Y = 1 }
			enum B { X = 0, Y = 1 }
			const a: A = A.X;
			export const bad: B = a;
		`)
		defer check_memory_result_destroy(&res)
		_alg_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
	{
		res := _alg_check(`
			enum Small { A = 0, B = 1 }
			export const ok: Small = 1;
		`)
		defer check_memory_result_destroy(&res)
		_alg_expect_ok(t, &res)
	}

	// 16. Tuple rest element indexing under `noUncheckedIndexedAccess: true` includes `| undefined`.
	{
		cfg := program.default_load_config()
		cfg.options.no_unchecked_indexed_access = true
		cfg.options.present += {.No_Unchecked_Indexed_Access}
		res := _alg_check(`export function bad(t: [string, ...number[]]): number { return t[2]; }`, cfg)
		defer check_memory_result_destroy(&res)
		_alg_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}

// =============================================================================
// 11. ASan Regression Stress Test: Type_Store [dynamic] Pool Reallocation Safety
// =============================================================================

@(test)
test_store_pool_reallocation_asan_stress :: proc(t: ^testing.T) {
	// Part A: Direct Type_Store stress forcing multiple [dynamic] reallocations inside
	// `_instantiate_type_body` and `get_type_param_constraint` for EVERY payload pool
	// (Index, Indexed_Access, String_Mapping, Substitution, Conditional, Mapped,
	// Template_Literal, Tuple, Union, Intersection, Object, Type_Parameter).
	{
		res := _alg_check(`export const seed = 1;`)
		defer check_memory_result_destroy(&res)
		_alg_expect_ok(t, &res)

		c := res.checker
		testing.expect(t, c != nil, "checker should be initialized")

		// Allocate distinct free type parameters so nothing hits interning caches early.
		tp_t, _ := ct.make_type_param(&c.store, binder.SYMBOL_ID_NONE, intern_str(c, "T"))
		tp_k, _ := ct.make_type_param(&c.store, binder.SYMBOL_ID_NONE, intern_str(c, "K"))
		tp_u, _ := ct.make_type_param(&c.store, binder.SYMBOL_ID_NONE, intern_str(c, "U"))

		// Build a 16-element union of distinct nested Indexed_Access / Index / String_Mapping /
		// Substitution types referencing `tp_t`, so instantiating `tp_t -> tp_u` appends >16
		// new entries to each pool in a single recursive `instantiate_type` call (forcing
		// repeated [dynamic] reallocations from cap 0 -> 8 -> 16 -> 32 -> 64+).
		N_BRANCHES :: 24
		ia_branches: [N_BRANCHES]ct.Type_Id
		idx_branches: [N_BRANCHES]ct.Type_Id
		sm_branches: [N_BRANCHES]ct.Type_Id
		sub_branches: [N_BRANCHES]ct.Type_Id

		for i in 0 ..< N_BRANCHES {
			key_lit, _ := ct.make_number_literal(&c.store, f64(i))
			ia_i, _ := ct.make_indexed_access_type(&c.store, tp_t, key_lit)
			ia_branches[i] = ia_i

			obj_i, _ := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
			prop_name := intern_str(c, "p")
			_ = ct.object_add_prop(&c.store, obj_i, ct.Prop_Info{name = prop_name, type_id = ia_i})
			idx_i, _ := ct.make_index_type(&c.store, obj_i)
			idx_branches[i] = idx_i

			sm_kind := ct.String_Mapping_Kind(i % 4)
			sm_inner, _ := ct.make_string_mapping_type(&c.store, sm_kind, tp_k)
			sm_outer, _ := ct.make_string_mapping_type(&c.store, ct.String_Mapping_Kind((i + 1) % 4), sm_inner)
			sm_branches[i] = sm_outer

			sub_i, _ := ct.make_substitution_type(&c.store, tp_t, ia_i, (i % 2) == 0)
			sub_branches[i] = sub_i
		}

		ia_union, _ := ct.make_union(&c.store, ia_branches[:])
		idx_union, _ := ct.make_union(&c.store, idx_branches[:])
		sm_union, _ := ct.make_union(&c.store, sm_branches[:])
		sub_union, _ := ct.make_union(&c.store, sub_branches[:])

		// Outer wrapper nodes whose child instantiation triggers pool reallocations in the
		// EXACT same pool as the outer node!
		outer_ia, _ := ct.make_indexed_access_type(&c.store, ia_union, tp_k)
		outer_idx, _ := ct.make_index_type(&c.store, idx_union)
		outer_sm, _ := ct.make_string_mapping_type(&c.store, .Uppercase, sm_union)
		outer_sub, _ := ct.make_substitution_type(&c.store, sub_union, tp_k, false)

		// Also build Tuple, Template_Literal, Conditional, Mapped, Intersection, and Object wrappers.
		tup_elems := [3]ct.Type_Id{outer_ia, outer_idx, outer_sm}
		outer_tup, _ := ct.make_tuple_type(&c.store, tup_elems[:])

		tpl_texts := [3]string{"pre_", "_mid_", "_post"}
		tpl_types := [2]ct.Type_Id{outer_sm, tp_k}
		outer_tpl, _ := ct.make_template_literal_type(&c.store, tpl_texts[:], tpl_types[:])

		outer_cond, _ := ct.make_conditional_type(&c.store, ct.Conditional_Data{
			check_type      = outer_ia,
			extends_type    = ct.TYPE_STRING,
			true_type       = outer_sm,
			false_type      = outer_sub,
			is_distributive = true,
		})

		map_p, _ := ct.make_type_param(&c.store, binder.SYMBOL_ID_NONE, intern_str(c, "P"))
		outer_mapped, _ := ct.make_mapped_type(&c.store, ct.Mapped_Data{
			type_param      = map_p,
			constraint_type = outer_idx,
			template_type   = outer_ia,
		})

		inter_parts := [2]ct.Type_Id{outer_ia, outer_mapped}
		outer_inter, _ := ct.make_intersection(&c.store, inter_parts[:])

		// Run 20 rounds with fresh target type params to force multiple pool doublings
		// (0 -> 8 -> 16 -> 32 -> 64 -> 128 -> 256+) under ASan!
		for round in 0 ..< 20 {
			r_tp_t, _ := ct.make_type_param(&c.store, binder.SYMBOL_ID_NONE, intern_str(c, "RT"))
			r_tp_k, _ := ct.make_type_param(&c.store, binder.SYMBOL_ID_NONE, intern_str(c, "RK"))
			srcs := [2]ct.Type_Id{tp_t, tp_k}
			tgts := [2]ct.Type_Id{r_tp_t, r_tp_k}
			mapper, _ := ct.make_array_mapper(&c.store, srcs[:], tgts[:])

			inst_ia := instantiate_type(c, outer_ia, mapper)
			inst_idx := instantiate_type(c, outer_idx, mapper)
			inst_sm := instantiate_type(c, outer_sm, mapper)
			inst_sub := instantiate_type(c, outer_sub, mapper)
			inst_tup := instantiate_type(c, outer_tup, mapper)
			inst_tpl := instantiate_type(c, outer_tpl, mapper)
			inst_cond := instantiate_type(c, outer_cond, mapper)
			inst_mapped := instantiate_type(c, outer_mapped, mapper)
			inst_inter := instantiate_type(c, outer_inter, mapper)

			testing.expect(t, inst_ia != ct.TYPE_NONE && inst_ia != ct.TYPE_ERROR, "instantiated indexed access must be valid")
			testing.expect(t, inst_idx != ct.TYPE_NONE && inst_idx != ct.TYPE_ERROR, "instantiated index type must be valid")
			testing.expect(t, inst_sm != ct.TYPE_NONE && inst_sm != ct.TYPE_ERROR, "instantiated string mapping must be valid")
			testing.expect(t, inst_sub != ct.TYPE_NONE && inst_sub != ct.TYPE_ERROR, "instantiated substitution must be valid")
			testing.expect(t, inst_tup != ct.TYPE_NONE && inst_tup != ct.TYPE_ERROR, "instantiated tuple must be valid")
			testing.expect(t, inst_tpl != ct.TYPE_NONE && inst_tpl != ct.TYPE_ERROR, "instantiated template literal must be valid")
			testing.expect(t, inst_cond != ct.TYPE_NONE && inst_cond != ct.TYPE_ERROR, "instantiated conditional must be valid")
			testing.expect(t, inst_mapped != ct.TYPE_NONE && inst_mapped != ct.TYPE_ERROR, "instantiated mapped type must be valid")
			testing.expect(t, inst_inter != ct.TYPE_NONE && inst_inter != ct.TYPE_ERROR, "instantiated intersection must be valid")

			// Exercise `get_type_param_constraint` with a target whose constraint instantiation allocates new type params.
			base_tp, _ := ct.make_type_param(&c.store, binder.SYMBOL_ID_NONE, intern_str(c, "BaseTP"), outer_ia)
			derived_tp, _ := ct.make_type_param(&c.store, binder.SYMBOL_ID_NONE, intern_str(c, "DerivedTP"))
			if dtpd := ct.store_type_param(&c.store, derived_tp); dtpd != nil {
				dtpd.target = base_tp
				dtpd.mapper = mapper
			}
			con := get_type_param_constraint(c, derived_tp)
			testing.expect(t, con != ct.TYPE_NONE && con != ct.TYPE_ERROR, "instantiated type param constraint must be valid")
			_ = round
		}

		// Verify concrete evaluation after pool growth: `Uppercase<"hello">` == `"HELLO"`,
		// `{ a: number }["a"]` == `number`, `NoInfer<string>` == `string`.
		hello_lit, _ := ct.make_string_literal(&c.store, intern_str(c, "hello"), "hello")
		sm_concrete, _ := ct.make_string_mapping_type(&c.store, .Uppercase, tp_k)
		m_hello, _ := ct.make_simple_mapper(&c.store, tp_k, hello_lit)
		upper_res := instantiate_type(c, sm_concrete, m_hello)
		upper_lit := ct.store_literal(&c.store, upper_res)
		testing.expect(t, upper_lit != nil && upper_lit.raw_text == "HELLO", "Uppercase<'hello'> should instantiate to 'HELLO'")

		ni_concrete, _ := ct.make_substitution_type(&c.store, tp_u, ct.TYPE_UNKNOWN, true)
		m_str, _ := ct.make_simple_mapper(&c.store, tp_u, ct.TYPE_STRING)
		testing.expect_value(t, instantiate_type(c, ni_concrete, m_str), ct.TYPE_STRING)
	}

	// Part B: End-to-end Valibot-style schema combinator stress covering mapped indexing,
	// conditional `infer`, fluent `this` heritage, tuple variadic spreads, element access,
	// and generic type predicate calls.
	{
		res := _alg_check(`
			interface BaseSchema<TIn, TOut> {
				readonly _types?: { readonly input: TIn; readonly output: TOut };
				readonly kind: "schema";
			}
			type InferInput<T extends BaseSchema<any, any>> = NonNullable<T["_types"]>["input"];
			type InferOutput<T extends BaseSchema<any, any>> = NonNullable<T["_types"]>["output"];

			type ObjectEntries = Record<string, BaseSchema<any, any>>;
			type ObjectOutput<E extends ObjectEntries> = { [K in keyof E]: InferOutput<E[K]> };
			type ObjectInput<E extends ObjectEntries> = { [K in keyof E]: InferInput<E[K]> };

			interface ObjectSchema<E extends ObjectEntries> extends BaseSchema<ObjectInput<E>, ObjectOutput<E>> {
				readonly entries: E;
			}
			type TupleOutput<T extends readonly BaseSchema<any, any>[]> = {
				[K in keyof T]: T[K] extends BaseSchema<any, any> ? InferOutput<T[K]> : never;
			};

			declare function str(): BaseSchema<string, string>;
			declare function num(): BaseSchema<number, number>;
			declare function bool(): BaseSchema<boolean, boolean>;
			declare function obj<const E extends ObjectEntries>(entries: E): ObjectSchema<E>;
			declare function isSchema<T extends BaseSchema<any, any>>(x: unknown): x is T;

			const s1 = obj({ a: str(), b: num(), c: bool() });
			const s2 = obj({ u: s1, v: obj({ x: str(), y: num() }), z: bool() });
			const s3 = obj({ p: s2, q: s1, r: obj({ k1: str(), k2: num(), k3: bool() }) });

			type Out3 = InferOutput<typeof s3>;
			export const checkOut: Out3 = {
				p: { u: { a: "hi", b: 1, c: true }, v: { x: "ok", y: 2 }, z: false },
				q: { a: "q", b: 3, c: false },
				r: { k1: "1", k2: 2, k3: true },
			};

			type UpperKeys<T> = { [K in keyof T & string as Uppercase<K>]: T[K] };
			export const up: UpperKeys<{ foo: number; bar: string }> = { FOO: 1, BAR: "ok" };

			type DeepPick<T, K extends keyof T> = { [P in K]: T[P] }[K];
			export const dp: DeepPick<{ a: number; b: string }, "a"> = 42;

			type TupOut = TupleOutput<[BaseSchema<string, string>, BaseSchema<number, number>]>;
			export const tupVal: TupOut = ["x", 7];

			class FluentBase<T> {
				self(): this { return this; }
				value!: T;
			}
			class FluentSub extends FluentBase<number> {
				extra!: string;
			}
			export const fs: FluentSub = new FluentSub().self();

			export function narrowCheck(x: unknown): number {
				if (isSchema<typeof s1>(x)) {
					return x.entries.b.kind.length;
				}
				return 0;
			}

			export function spreadVariadic<T extends number[]>(a: [string, ...T]): (string | number)[] {
				return [...a];
			}

			export function deleteOpt(o: { opt?: number; req: string }) {
				delete o["opt"];
			}
		`)
		defer check_memory_result_destroy(&res)
		_alg_expect_ok(t, &res)
	}
}

@(test)
test_deferred_conditionals_lazy_branches_and_printer_no_none :: proc(t: ^testing.T) {
	// 1. Valibot `ContentRequirement<TInput>` + `ExcludesAction`: deferred conditional equivalence
	//    via `Substitution(T, U) <: Substitution(T, U)` and lazy branch resolution.
	// 2. Kysely `ReleaseSavepoint<S, SN>`: implied tuple `infer` base constraints (`S extends string[]`
	//    against `[...infer L, infer R]` implies `L <: string[]`).
	// 3. Valibot `InferIssue<TItem>` = `NonNullable<TItem["~types"]>["issue"]`: intersection base
	//    constraint + concrete property lookup on generic interface references.
	// 4. Kysely `keyof { [C in keyof DB | A]: ... }` + general deferred mapped self-assignability.
	// 5. Zod `DeepPartial<T>`: narrowed conditional true branch does not emit false constraint errors.
	{
		res := _alg_check(`
			// 1. Valibot ContentRequirement + ExcludesAction
			type ContentInput = string | unknown[] | readonly unknown[];
			type ContentRequirement<TInput extends ContentInput> =
				TInput extends readonly unknown[] ? TInput[number] : TInput;
			interface ExcludesAction<
				TInput extends ContentInput,
				TRequirement extends ContentRequirement<TInput>,
				TMessage,
			> {
				readonly requirement: TRequirement;
				readonly message: TMessage;
			}
			export declare function excludes<
				TInput extends ContentInput,
				const TRequirement extends ContentRequirement<TInput>,
			>(requirement: TRequirement): ExcludesAction<TInput, TRequirement, undefined>;

			// 2. Kysely ReleaseSavepoint base constraint assignable to string[]
			type ReleaseSavepoint<
				S extends string[],
				SN extends S[number],
			> = S extends [...infer L, infer R]
				? R extends SN
					? L
					: ReleaseSavepoint<L extends string[] ? L : never, SN>
				: never;
			interface ControlledTx<DB, S extends string[] = []> {
				releaseSavepoint<SN extends S[number]>(
					name: SN,
				): ReleaseSavepoint<S, SN> extends string[]
					? ControlledTx<DB, ReleaseSavepoint<S, SN>>
					: never;
			}
			export type CTx = ControlledTx<{ users: { id: number } }, ["a", "b"]>;

			// 3. Valibot InferIssue / PipeAction constraint through NonNullable<T["~types"]>["issue"]
			interface BaseIssue<TInput> { readonly input: TInput; }
			interface BaseSchema<TInput, TOutput, TIssue extends BaseIssue<unknown>> {
				readonly "~types"?: { readonly input: TInput; readonly output: TOutput; readonly issue: TIssue } | undefined;
			}
			interface BaseValidation<TInput, TOutput, TIssue extends BaseIssue<unknown>> {
				readonly "~types"?: { readonly input: TInput; readonly output: TOutput; readonly issue: TIssue } | undefined;
			}
			type PipeItem<TInput, TOutput, TIssue extends BaseIssue<unknown>> =
				| BaseSchema<TInput, TOutput, TIssue>
				| BaseValidation<TInput, TOutput, TIssue>;
			type InferOutput<TItem extends PipeItem<any, unknown, BaseIssue<unknown>>> =
				NonNullable<TItem["~types"]>["output"];
			type InferIssue<TItem extends PipeItem<any, unknown, BaseIssue<unknown>>> =
				NonNullable<TItem["~types"]>["issue"];
			export declare function pipe1<
				const TSchema extends BaseSchema<unknown, unknown, BaseIssue<unknown>>,
				const TItem1 extends PipeItem<InferOutput<TSchema>, unknown, BaseIssue<unknown>>,
			>(
				schema: TSchema,
				item1: TItem1 | BaseValidation<InferOutput<TSchema>, InferOutput<TItem1>, InferIssue<TItem1>>,
			): TItem1;

			// 4. Kysely keyof deferred mapped type + structural deferred mapped self-assignability
			type AddedTable<DB, A extends string> = { [C in keyof DB | A]: C extends A ? { v: number } : DB[C & keyof DB] };
			interface Builder<DB, TB extends keyof DB> {
				withTable<A extends string>(): Builder<AddedTable<DB, A>, TB | A>;
			}
			type ColRef<DB, TB extends keyof DB> = { [T in TB]: keyof DB[T] }[TB] & string;
			interface ColConsumer<DB, TB extends keyof DB, C extends ColRef<DB, TB>> {
				readonly col: C;
			}
			export declare function useCol<DB, TB extends keyof DB, C extends ColRef<DB, TB>>(
				c: C,
			): ColConsumer<DB, TB, C>;

			// 5. Zod DeepPartial nested T["shape"][k] constraint inside true branch
			interface ZodType<O = any> { readonly _output: O; }
			type ZodRawShape = { [k: string]: ZodType };
			interface ZodOptional<T extends ZodType> extends ZodType<T["_output"] | undefined> { readonly inner: T; }
			interface ZodObject<T extends ZodRawShape> extends ZodType<T> { readonly shape: T; }
			export type DeepPartial<T extends ZodType> = T extends ZodObject<ZodRawShape>
				? ZodObject<{ [k in keyof T["shape"]]: ZodOptional<DeepPartial<T["shape"][k]>> }>
				: T;
		`)
		defer check_memory_result_destroy(&res)
		_alg_expect_ok(t, &res)

		// Verify printer NEVER emits "<none>" for lazy deferred conditional types.
		c := res.checker
		tp_x, _ := ct.make_type_param(&c.store, binder.SYMBOL_ID_NONE, intern_str(c, "X"))
		lazy_cond, _ := ct.make_conditional_type(&c.store, ct.Conditional_Data{
			check_type      = tp_x,
			extends_type    = ct.TYPE_STRING,
			true_type       = ct.TYPE_NONE,
			false_type      = ct.TYPE_NONE,
			is_distributive = true,
		})
		printed := type_string(c, lazy_cond)
		testing.expect(t, !strings.contains(printed, "<none>"), "lazy conditional must never print '<none>'")
		testing.expect(t, strings.contains(printed, "..."), "unresolved lazy conditional branches should print '...'")
	}
}

@(test)
test_overloaded_generic_callable_and_void_param_and_private_brand_overrides :: proc(t: ^testing.T) {
	// 1. Valibot overloaded generic callable override (`typeof base64` <: `(...args: any[]) => BaseValidation<any, any, BaseIssue<unknown>>`)
	// 2. Kysely trailing `void`-accepting parameter optionality (`(v: void | PromiseLike<void>) => void` <: `() => void`)
	// 3. Kysely subclass `#private` brand override covariance (`Kysely.#props` overriding `QueryCreator.#props`)
	{
		res := _alg_check(`
			// 1. Valibot overloaded generic callable override
			interface BaseIssue<TInput> { readonly input: TInput; }
			interface BaseValidation<TInput, TOutput, TIssue extends BaseIssue<unknown>> {
				readonly kind: "validation";
				readonly reference: (...args: any[]) => BaseValidation<any, any, BaseIssue<unknown>>;
				readonly "~types"?: { readonly input: TInput; readonly output: TOutput; readonly issue: TIssue } | undefined;
			}
			interface Base64Issue<TInput extends string> extends BaseIssue<TInput> { readonly type: "base64"; }
			interface Base64Action<TInput extends string, TMessage>
				extends BaseValidation<TInput, TInput, Base64Issue<TInput>> {
				readonly reference: typeof base64;
				readonly message: TMessage;
			}
			export function base64<TInput extends string>(): Base64Action<TInput, undefined>;
			export function base64<TInput extends string, const TMessage>(message: TMessage): Base64Action<TInput, TMessage>;
			export function base64(message?: unknown): Base64Action<string, unknown> {
				return { kind: "validation", reference: base64, message };
			}

			// 2. Trailing void-parameter optionality (Promise<void> resolve callback)
			export class ConnectionMutex {
				#resolve?: () => void;
				obtain(): Promise<void> {
					return new Promise<void>((resolve) => {
						this.#resolve = resolve;
					});
				}
			}
			declare const voidTwoArg: (a: number, b: void) => void;
			export const oneArg: (a: number) => void = voidTwoArg;

			// 3. Subclass #private brand override covariance
			interface BaseProps { a: number; }
			interface SubProps { a: number; b: string; }
			class QueryCreator<DB> {
				readonly #props: BaseProps;
				constructor(props: BaseProps) { this.#props = props; }
				withPlugin(): QueryCreator<DB> { return new QueryCreator(this.#props); }
			}
			export class Kysely<DB> extends QueryCreator<DB> {
				readonly #props: SubProps;
				constructor(props: SubProps) {
					super(props);
					this.#props = props;
				}
				override withPlugin(): Kysely<DB> { return new Kysely(this.#props); }
			}
		`)
		defer check_memory_result_destroy(&res)
		_alg_expect_ok(t, &res)
	}

	// Negative soundness checks:
	// - `<T extends string>(x: T) => number` is NOT assignable to `(x: number) => number`
	// - `(x: string) => void` and `(x: undefined) => void` are NOT assignable to `() => void`
	// - Unrelated classes with `#props` are NOT assignable to each other!
	{
		res_bad_gen := _alg_check(`
			declare function strOnly<T extends string>(x: T): number;
			export const bad: (x: number) => number = strOnly;
		`)
		defer check_memory_result_destroy(&res_bad_gen)
		testing.expect(t, res_bad_gen.has_errors, "constrained generic fn must not assign to incompatible param target")
	}
	{
		res_bad_void := _alg_check(`
			declare const needsUndef: (x: undefined) => void;
			export const bad: () => void = needsUndef;
		`)
		defer check_memory_result_destroy(&res_bad_void)
		testing.expect(t, res_bad_void.has_errors, "(x: undefined) => void must NOT assign to () => void")
	}
	{
		res_bad_priv := _alg_check(`
			class A { readonly #props: number = 1; }
			class B { readonly #props: number = 1; }
			export const bad: A = new B();
		`)
		defer check_memory_result_destroy(&res_bad_priv)
		testing.expect(t, res_bad_priv.has_errors, "unrelated classes with #private fields must NOT be assignable")
	}
}

@(test)
test_valibot_guard_and_deep_readonly_anti_explosion :: proc(t: ^testing.T) {
	// Anti-regression for the 15-second Valibot type explosion:
	// 1. `GuardAction` with `readonly reference: typeof guard` + overloaded `Parameters<TGuard>[0]`
	// 2. Recursive `DeepReadonly<T>` deferred conditional relation
	// Must complete cleanly with zero errors and tiny bounded type-store allocation count.
	res := _alg_check(`
		interface BaseIssue<TInput> { readonly input: TInput; }
		interface BaseTransformation<in out TInput, out TOutput, out TIssue extends BaseIssue<unknown>> {
			readonly kind: "transformation";
			readonly reference: (...args: any[]) => BaseTransformation<any, any, BaseIssue<unknown>>;
			readonly "~types"?: { readonly input: TInput; readonly output: TOutput; readonly issue: TIssue } | undefined;
		}
		type GuardFunction<TInput> = (input: TInput) => input is any;
		type InferGuardOutput<TGuard extends GuardFunction<any>> =
			TGuard extends (input: any) => input is infer TOutput ? TOutput : unknown;
		interface GuardIssue<TInput, TGuard extends GuardFunction<TInput>> extends BaseIssue<TInput> {
			readonly requirement: TGuard;
		}
		type ErrorMessage<TIssue extends BaseIssue<unknown>> = string | ((issue: TIssue) => string);
		interface GuardAction<
			TInput,
			TGuard extends GuardFunction<TInput>,
			TMessage extends ErrorMessage<GuardIssue<TInput, TGuard>> | undefined,
		> extends BaseTransformation<TInput, TInput & InferGuardOutput<TGuard>, GuardIssue<TInput, TGuard>> {
			readonly reference: typeof guard;
			readonly requirement: TGuard;
			readonly message: TMessage;
		}
		export function guard<TInput, const TGuard extends GuardFunction<TInput>>(
			requirement: TGuard,
		): GuardAction<TInput, TGuard, undefined>;
		export function guard<const TGuard extends GuardFunction<any>>(
			requirement: TGuard,
		): GuardAction<Parameters<TGuard>[0], TGuard, undefined>;
		export function guard<
			TInput,
			const TGuard extends GuardFunction<TInput>,
			const TMessage extends ErrorMessage<GuardIssue<TInput, TGuard>> | undefined,
		>(requirement: TGuard, message: TMessage): GuardAction<TInput, TGuard, TMessage>;
		export function guard<
			const TGuard extends GuardFunction<any>,
			const TMessage extends ErrorMessage<GuardIssue<Parameters<TGuard>[0], TGuard>> | undefined,
		>(requirement: TGuard, message: TMessage): GuardAction<Parameters<TGuard>[0], TGuard, TMessage>;
		export function guard(
			requirement: GuardFunction<unknown>,
			message?: ErrorMessage<GuardIssue<unknown, GuardFunction<unknown>>>,
		): GuardAction<unknown, GuardFunction<unknown>, ErrorMessage<GuardIssue<unknown, GuardFunction<unknown>>> | undefined> {
			return { kind: "transformation", reference: guard, requirement, message };
		}

		// Recursive DeepReadonly deferred conditional relation (Valibot optional/nullable pattern)
		type DeepReadonly<TValue> = TValue extends Record<string, unknown> | readonly unknown[]
			? { readonly [TKey in keyof TValue]: DeepReadonly<TValue[TKey]> }
			: TValue;
		type DefaultVal<T> = T | DeepReadonly<T> | undefined | (() => T | DeepReadonly<T> | undefined);
		interface OptionalBox<T, D extends DefaultVal<T>> { readonly def: D; }
		export declare function opt<T, const D extends DefaultVal<T>>(d: D): OptionalBox<T, D>;
	`)
	defer check_memory_result_destroy(&res)
	_alg_expect_ok(t, &res)
	testing.expect(
		t,
		ct.store_type_count(&res.checker.store) < 2000,
		"GuardAction + DeepReadonly must not explode Type_Store allocations",
	)
}

@(test)
test_mapped_open_union_index_signatures :: proc(t: ^testing.T) {
	// Zod v4 locale idiom: `[k in "array" | "bigint" | (string & {})]?: string`
	// must emit BOTH literal properties AND a string index signature `[x: string]: string | undefined`.
	{
		res := _alg_check(`
			type OpenKey = "array" | "bigint" | (string & {});
			const TypeDictionary: {
				[k in OpenKey]?: string;
			} = {
				array: "Array",
				nan: "NaN",
			};
			declare const receivedType: OpenKey;
			export const received: string = TypeDictionary[receivedType] ?? receivedType;
			export const known: string | undefined = TypeDictionary.array;
			export const arbitrary: string | undefined = TypeDictionary["custom_key"];

			// Also verify number & {} and symbol & {} index signatures!
			const NumDict: { [k in 1 | (number & {})]?: boolean } = { 1: true, 42: false };
			export const nVal: boolean | undefined = NumDict[99];

			declare const symA: unique symbol;
			const SymDict: { [k in symbol & {}]: number } = { [symA]: 1 };
			export const sVal: number = SymDict[symA];
		`)
		defer check_memory_result_destroy(&res)
		_alg_expect_ok(t, &res)
	}

	// Negative soundness checks: invalid property values must still be rejected.
	{
		res_bad_str := _alg_check(`
			export const bad: { [k in "a" | (string & {})]?: string } = { nan: 42 };
		`)
		defer check_memory_result_destroy(&res_bad_str)
		_alg_expect_code(t, &res_bad_str, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
	{
		res_bad_num := _alg_check(`
			export const bad: { [k in 1 | (number & {})]?: boolean } = { 42: "nope" };
		`)
		defer check_memory_result_destroy(&res_bad_num)
		_alg_expect_code(t, &res_bad_num, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}

@(test)
test_callable_and_constructable_assignable_to_global_function :: proc(t: ^testing.T) {
	// Hono helper/dev/index.ts:29 + jsx/dom/context.ts: any callable or constructable type is assignable to Function.
	{
		res := _alg_check(`
			declare function findTargetHandler(h: Function): Function;
			declare const handler: ((c: any, next: () => Promise<void>) => any) | (() => void);
			export const h1: Function = findTargetHandler(handler);
			export const h2: Function = () => {};
			export const h3: Function = function <T>(x: T): T { return x; };
			class Ctor { constructor(public x: number) {} }
			export const h4: Function = Ctor;
			interface CallableObj { (x: number): string; tag: string; }
			declare const cobj: CallableObj;
			export const h5: Function = cobj;
		`)
		defer check_memory_result_destroy(&res)
		_alg_expect_ok(t, &res)
	}

	// Negative soundness checks: non-callable objects and primitives MUST be rejected against Function.
	{
		res_obj_lit := _alg_check(`export const bad: Function = { a: 1 };`)
		defer check_memory_result_destroy(&res_obj_lit)
		_alg_expect_code(t, &res_obj_lit, diag.DIAG_T_EXCESS_PROPERTY)
	}
	{
		res_obj := _alg_check(`declare const o: { a: number }; export const bad: Function = o;`)
		defer check_memory_result_destroy(&res_obj)
		_alg_expect_code(t, &res_obj, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
	{
		res_empty := _alg_check(`export const bad: Function = {};`)
		defer check_memory_result_destroy(&res_empty)
		_alg_expect_code(t, &res_empty, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
	{
		res_num := _alg_check(`export const bad: Function = 42;`)
		defer check_memory_result_destroy(&res_num)
		_alg_expect_code(t, &res_num, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
	{
		res_str := _alg_check(`export const bad: Function = "fn";`)
		defer check_memory_result_destroy(&res_str)
		_alg_expect_code(t, &res_str, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}

@(test)
test_generic_class_private_fields_and_coinductive_simplify_intersection :: proc(t: ^testing.T) {
	// Hono context.ts:878 + helper/ssg/middleware.ts:29 + ZodError.ts:272:
	// 1. Generic class with `#private` fields and recursive `Simplify<UnionToIntersection<...>>` method
	//    must preserve `.Maybe` across intersection sources (`{ [K in keyof T]: T[K] } & {}`) so
	//    `this` (`Context<E, P, I>`) and `Context<E, string, {}>` assign cleanly to `Context<E, any, {}>`.
	// 2. Raw generic class shell `this` (`ZodError`) assigns cleanly to `ZodError<any>` via variance fast-path.
	{
		res := _alg_check(`
			type ParamKey<Component> = Component extends ` + "`" + `:${infer NameWithPattern}` + "`" + `
				? NameWithPattern extends ` + "`" + `${infer Name}{${infer Rest}` + "`" + `
					? Rest extends ` + "`" + `${infer _Pattern}?` + "`" + ` ? ` + "`" + `${Name}?` + "`" + ` : Name
					: NameWithPattern
				: never;
			type ParamKeys<Path> = Path extends ` + "`" + `${infer Component}/${infer Rest}` + "`" + `
				? ParamKey<Component> | ParamKeys<Rest>
				: ParamKey<Path>;
			type ParamKeyToRecord<T extends string> = T extends ` + "`" + `${infer R}?` + "`" + `
				? Record<R, string | undefined>
				: { [K in T]: string };
			type UnionToIntersection<U> =
				(U extends any ? (k: U) => void : never) extends (k: infer I) => void ? I : never;
			type Simplify<T> = { [K in keyof T]: T[K] } & {};

			class HonoRequest<P extends string = "/", I = {}> {
				param<P2 extends string = P>(): Simplify<UnionToIntersection<ParamKeyToRecord<ParamKeys<P2>>>> {
					return {} as any;
				}
			}

			class Context<E = any, P extends string = any, I = {}> {
				#req: HonoRequest<P, I> | undefined;
				#notFoundHandler: ((c: Context<E, any, {}>) => string) | undefined;
				get notFound(): () => string {
					return () => {
						return this.#notFoundHandler ? this.#notFoundHandler(this) : "";
					};
				}
			}

			declare function takeCtx<E>(c: Context<E, any, {}>): void;
			declare const ctxStr: Context<any, string, {}>;
			takeCtx(ctxStr);

			// Raw generic class shell 'this' -> 'ZodError<any>' variance fast-path
			class MyError<out T = any> {
				issues: T[] = [];
				process(err: MyError<any>): number { return err.issues.length; }
				run(): number { return this.process(this); }
			}
			export const e = new MyError<string>().run();
		`)
		defer check_memory_result_destroy(&res)
		_alg_expect_ok(t, &res)
	}

	// Negative soundness check: distinct generic classes with `#private` fields must NOT be assignable.
	{
		res_bad := _alg_check(`
			class BoxA<T> { #val: T; constructor(v: T) { this.#val = v; } }
			class BoxB<T> { #val: T; constructor(v: T) { this.#val = v; } }
			declare const b: BoxB<number>;
			export const a: BoxA<any> = b;
		`)
		defer check_memory_result_destroy(&res_bad)
		_alg_expect_code(t, &res_bad, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}
