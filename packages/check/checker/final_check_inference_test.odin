package checker

import "core:log"
import "core:testing"
import "mimir:diag"
import binder "mimir_check:binder"
import program "mimir_check:program"
import ct "mimir_check:types"

@(private = "file")
_fc4_check :: proc(
	src: string,
	cfg: program.Load_Config = program.DEFAULT_LOAD_CONFIG,
) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	return check_memory_files(files[:], roots[:], cfg)
}

@(private = "file")
_fc4_error_count :: proc(res: ^Check_Memory_Result) -> int {
	n := 0
	for d in res.diags.items {
		if d.severity == .Error {
			n += 1
		}
	}
	return n
}

@(private = "file")
_fc4_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result, label: string) {
	if _fc4_error_count(res) != 0 {
		for d in res.diags.items {
			log.errorf("[%s] unexpected diag code=%v tag=%s exp=%q got=%q hint=%q", label, d.code, d.tag, d.expected, d.found, d.hint)
		}
		testing.expect_value(t, _fc4_error_count(res), 0)
	}
}

@(private = "file")
_fc4_expect_code :: proc(t: ^testing.T, res: ^Check_Memory_Result, want: diag.Diag_Code, label: string) {
	found := false
	for d in res.diags.items {
		if d.code == want {
			found = true
			break
		}
	}
	if !found {
		for d in res.diags.items {
			log.errorf("[%s] saw diag code=%v tag=%s exp=%q got=%q", label, d.code, d.tag, d.expected, d.found)
		}
	}
	testing.expect(t, found, label)
}

// =============================================================================
// 1. P1-4 OOM/Safety: Walk-Step Budget & Visit Table Capacity Cap
// =============================================================================

@(test)
test_fc4_p1_4_infer_walk_step_cap_and_visit_cap :: proc(t: ^testing.T) {
	res := _fc4_check(`
		type A = { a: number };
		export const x: A = { a: 1 };
	`)
	defer check_memory_result_destroy(&res)
	_fc4_expect_ok(t, &res, "p1_4_setup")

	c := res.checker
	testing.expect(t, c != nil, "checker must be initialized")
	if c == nil {
		return
	}

	// Build a large 250-member union of distinct anonymous objects and infer against a
	// 250-member union containing a target type parameter so the cross-product walk
	// exceeds INFER_MAX_WALK_STEPS (50_000) and terminates cleanly with hit_depth_limit.
	tp, tp_err := ct.make_type_param(&c.store, binder.SYMBOL_ID_NONE, intern_str(c, "T"))
	testing.expect(t, tp_err == nil, "make_type_param")

	N :: 240
	src_members, _ := make([]ct.Type_Id, N, c.heap_alloc)
	tgt_members, _ := make([]ct.Type_Id, N, c.heap_alloc)
	defer delete(src_members, c.heap_alloc)
	defer delete(tgt_members, c.heap_alloc)

	val_atom := intern_str(c, "val")
	tag_atom := intern_str(c, "tag")
	for i in 0 ..< N {
		num_lit, _ := ct.make_number_literal(&c.store, f64(i))
		so, _ := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
		s_props := [2]ct.Prop_Info{
			{name = tag_atom, type_id = num_lit},
			{name = val_atom, type_id = ct.TYPE_STRING},
		}
		_ = ct.object_freeze_members(&c.store, so, s_props[:])
		src_members[i] = so

		to, _ := ct.make_object_type(&c.store, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
		t_props := [2]ct.Prop_Info{
			{name = tag_atom, type_id = num_lit},
			{name = val_atom, type_id = tp},
		}
		_ = ct.object_freeze_members(&c.store, to, t_props[:])
		tgt_members[i] = to
	}

	src_u, _ := ct.make_union(&c.store, src_members)
	tgt_u, _ := ct.make_union(&c.store, tgt_members)

	infos := [1]Inference_Info{{
		type_param    = tp,
		priority      = INFERENCE_PRIORITY_MAX,
		top_level     = true,
		implied_arity = -1,
	}}
	defer {
		if infos[0].candidates.allocator.procedure != nil {
			delete(infos[0].candidates)
		}
		if infos[0].contra_candidates.allocator.procedure != nil {
			delete(infos[0].contra_candidates)
		}
	}

	steps_before := c.infer_memo.steps
	tainted := false
	_infer_types_entry(c, infos[:], src_u, tgt_u, u16(Inference_Priority.Direct), false, false, false, &tainted)
	steps_delta := c.infer_memo.steps - steps_before

	testing.expect(t, tainted, "large union x union inference must trip INFER_MAX_WALK_STEPS and mark tainted")
	testing.expect(t, steps_delta <= u32(INFER_MAX_WALK_STEPS + 16), "walk steps must stay strictly bounded by INFER_MAX_WALK_STEPS")

	// Directly verify `_infer_visit_grow` refuses to grow past `INFER_VISIT_MAX_CAP`.
	state: Inference_State
	state.visit_keys_heap, _ = make([]u64, int(INFER_VISIT_MAX_CAP), c.heap_alloc)
	state.visit_prios_heap, _ = non_zero_make([]u16, int(INFER_VISIT_MAX_CAP), c.heap_alloc)
	state.visit_mask = INFER_VISIT_MAX_CAP - 1
	state.visit_count = (INFER_VISIT_MAX_CAP * 3) / 4
	defer {
		delete(state.visit_keys_heap, c.heap_alloc)
		delete(state.visit_prios_heap, c.heap_alloc)
	}
	grew := _infer_visit_grow(&state, c.heap_alloc)
	testing.expect(t, !grew, "_infer_visit_grow must cap at INFER_VISIT_MAX_CAP")
	testing.expect_value(t, u32(len(state.visit_keys_heap)), INFER_VISIT_MAX_CAP)

	// Setting a new key when capped must terminate cleanly without growing or looping.
	_infer_visit_set(&state, 0x1234_5678_9ABC_DEF1, u16(Inference_Priority.Direct), c.heap_alloc)
	testing.expect_value(t, u32(len(state.visit_keys_heap)), INFER_VISIT_MAX_CAP)
}

// =============================================================================
// 2. RC-2: Reverse Inference on Deferred `.Mapped` (`Readonly<T>`) & Determinism
// =============================================================================

@(test)
test_fc4_rc2_reverse_infer_deferred_mapped_and_determinism :: proc(t: ^testing.T) {
	// File order A vs File order B: whether `AliasNode` members were resolved before
	// checking `freeze({ kind: 'AliasNode', ... })` must produce identical 0-error results!
	node_file := `
		export interface OpNode { readonly kind: string; }
		export interface AliasNode extends OpNode {
			readonly kind: 'AliasNode';
			readonly x: number;
		}
		export type ProcessedOpts = {
			readonly [K in keyof { mode?: 'fast' | 'safe'; reviver?: (k: string, v: unknown) => unknown }]-?:
				K extends 'skip' ? Record<string, true> : ({ mode?: 'fast' | 'safe'; reviver?: (k: string, v: unknown) => unknown })[K];
		};
	`
	factory_file := `
		import type { AliasNode, OpNode, ProcessedOpts } from './node';
		declare function freeze<T>(obj: T): Readonly<T>;
		type AliasFactory = Readonly<{
			is(node: OpNode): node is AliasNode;
			create(x: number): Readonly<AliasNode>;
		}>;
		export const AliasFactory: AliasFactory = freeze<AliasFactory>({
			is(node): node is AliasNode {
				return node.kind === 'AliasNode';
			},
			create(x) {
				return freeze({
					kind: 'AliasNode',
					x,
				});
			},
		});
		export const opts: ProcessedOpts = freeze({
			mode: 'fast',
			reviver: (k, v) => k.length + (v ? 1 : 0),
		});
	`
	files_ab := [2]program.Memory_File{
		{path = "/app/node.ts", content = node_file},
		{path = "/app/factory.ts", content = factory_file},
	}
	roots_ab := [2]string{"/app/node.ts", "/app/factory.ts"}
	res_ab := check_memory_files(files_ab[:], roots_ab[:])
	defer check_memory_result_destroy(&res_ab)
	_fc4_expect_ok(t, &res_ab, "rc2_order_ab")

	files_ba := [2]program.Memory_File{
		{path = "/app/factory.ts", content = factory_file},
		{path = "/app/node.ts", content = node_file},
	}
	roots_ba := [2]string{"/app/factory.ts", "/app/node.ts"}
	res_ba := check_memory_files(files_ba[:], roots_ba[:])
	defer check_memory_result_destroy(&res_ba)
	_fc4_expect_ok(t, &res_ba, "rc2_order_ba")

	// Negative test: wrong literal kind must still be rejected!
	bad := _fc4_check(`
		interface AliasNode { readonly kind: 'AliasNode'; readonly x: number; }
		declare function freeze<T>(obj: T): Readonly<T>;
		const bad: Readonly<AliasNode> = freeze({ kind: 'WrongKind', x: 1 });
	`)
	defer check_memory_result_destroy(&bad)
	_fc4_expect_code(t, &bad, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "rc2_wrong_kind_rejected")
}

// =============================================================================
// 3. RC-3: Dependent Generic Call Inference (Pass 1/2, Literal Preservation, No Premature Fix)
// =============================================================================

@(test)
test_fc4_rc3_dependent_generic_call_inference :: proc(t: ^testing.T) {
	// 1) Pass 2 dependent constraint (`FN extends JoinCallback<DB, TE>`) + `DrainOuterGeneric`
	//    + no premature fixing in `select(['tables.name', (eb) => ...])`
	//    + object property literal-preferring type param (`c.text('Forbidden', { status: 403 })`)
	//    + array literal against `TE extends Expr | readonly Expr[]` (`selectFrom(['a', expr])`).
	res := _fc4_check(`
		type Drain<T> = [T] extends [unknown] ? T : never;
		interface DB {
			tables: { id: number; name: string; type: 'U' | 'V' };
			comments: { major_id: number; value: string };
		}
		type JoinRef<TE extends string> = Drain<(keyof DB & string) | ` + "`${TE}.${keyof DB[TE & keyof DB] & string}`" + `>;
		interface JoinBuilder<TE extends string> {
			onRef(a: JoinRef<TE>, op: '=', b: JoinRef<TE>): JoinBuilder<TE>;
		}
		type JoinCallback<TE extends string> = (jb: JoinBuilder<TE>) => JoinBuilder<TE>;

		declare function leftJoin<TE extends keyof DB & string, const FN extends JoinCallback<TE>>(
			table: TE,
			cb: FN,
		): TE;

		const j = leftJoin('comments', (jb) => jb.onRef('comments.major_id', '=', 'comments.value'));
		const jCheck: 'comments' = j;

		// Mixed context-sensitive array: ['tables.name', (eb) => ...] must NOT fix SE prematurely!
		interface EB { ref(k: 'tables.type'): { cast<U>(): { alias: 'table_type'; val: U } }; }
		type SelExpr = 'tables.name' | 'tables.id' | ((eb: EB) => { alias: 'table_type'; val: 'U' | 'V' });
		declare function select<SE extends SelExpr>(selections: readonly SE[]): SE;
		const sel = select([
			'tables.name',
			(eb) => eb.ref('tables.type').cast<'U' | 'V'>(),
		]);
		const selOk: SelExpr = sel;

		// Object-property literal preservation (c.text('Forbidden', { status: 403 }))
		type StatusCode = 200 | 403 | 404;
		type ResponseInitLike<U extends StatusCode = StatusCode> = { status?: U; headers?: Record<string, string> } | { ok: true };
		declare function respond<T extends string, U extends StatusCode>(body: T, init?: ResponseInitLike<U>): { body: T; status: U };
		const r = respond('Forbidden', { status: 403 });
		const st: 403 = r.status;

		// Array passed to TE extends TableExpr | readonly TableExpr[]
		type TableExpr = 'table_list' | ` + "`table_list as ${string}`" + ` | { kind: 'expr' };
		declare function selectFrom<TE extends TableExpr | readonly TableExpr[]>(from: TE): TE;
		const sf = selectFrom(['table_list as tl', { kind: 'expr' }]);
		const sfCheck: readonly TableExpr[] = sf;
	`)
	defer check_memory_result_destroy(&res)
	_fc4_expect_ok(t, &res, "rc3_dependent_inference")

	// Negative test: invalid status code literal must still fail!
	bad := _fc4_check(`
		type StatusCode = 200 | 403 | 404;
		declare function respond<T extends string, U extends StatusCode>(body: T, init?: { status?: U }): { body: T; status: U };
		const r = respond('Forbidden', { status: 999 });
	`)
	defer check_memory_result_destroy(&bad)
	_fc4_expect_code(t, &bad, diag.DIAG_T_ARG_NOT_ASSIGNABLE, "rc3_invalid_status_rejected")
}

// =============================================================================
// 4. RC-14: `Object.entries` Value Inference on `Record<string, any>` & `Partial<Record<K, V>>`
// =============================================================================

@(test)
test_fc4_rc14_object_entries_inference :: proc(t: ^testing.T) {
	res := _fc4_check(`
		type Runtime = 'node' | 'bun' | 'deno';
		const known: Partial<Record<Runtime, string>> = { node: 'Node.js', bun: 'Bun' };
		for (const [k, v] of Object.entries(known)) {
			const s: string = v;
			const rk: string = k;
			void s;
			void rk;
		}

		declare const props: Record<string, any>;
		for (const [, v] of Object.entries(props)) {
			if (typeof v === 'object' && v !== null && v.customSignal) {
				const x = v.customSignal;
				void x;
			}
		}

		const lit = { a: 1, b: 2 };
		for (const [, v] of Object.entries(lit)) {
			const n: number = v;
			void n;
		}
	`)
	defer check_memory_result_destroy(&res)
	_fc4_expect_ok(t, &res, "rc14_object_entries")

	// Negative test: `Object.entries({ a: 1 })` produces `[string, number][]`, not `[string, string][]`!
	bad := _fc4_check(`
		const lit = { a: 1, b: 2 };
		for (const [, v] of Object.entries(lit)) {
			const s: string = v;
			void s;
		}
	`)
	defer check_memory_result_destroy(&bad)
	_fc4_expect_code(t, &bad, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "rc14_wrong_value_type_rejected")
}

// =============================================================================
// 5. RC-8 & RC-12: `Array.from(MapIterator)`, `new Map([[a, [b, merged]]])`, `new Set(T)`
// =============================================================================

@(test)
test_fc4_zod_map_iterator_tuple_set_inference :: proc(t: ^testing.T) {
	res := _fc4_check(`
		// 1) Array.from(MapIterator<string>) via union target ArrayLike<T> | Iterable<T>
		const m = new Map<string, number>();
		const keys = Array.from(m.keys());
		const k0: string = keys[0];
		void k0;

		// 2) Contextual new Map([[a, [b, merged]]]) preserves nested tuple [object, object]
		type MergedPairs = Map<object, [object, object] | Map<object, object>>;
		declare const a: object;
		declare const b: object;
		declare const merged: any;
		let seen: MergedPairs | undefined;
		seen = new Map([[a, [b, merged]]]);
		void seen;
	`)
	defer check_memory_result_destroy(&res)
	_fc4_expect_ok(t, &res, "rc8_rc12_zod_inference")

	// 3) Generic tuple `T extends [string, ...string[]]` inferred against `readonly U[]`
	//    preserves `T[number]` (rather than widening to `string`).
	c := res.checker
	testing.expect(t, c != nil, "checker live")
	if c == nil {
		return
	}
	tup_elems := [2]ct.Type_Id{ct.TYPE_STRING, ct.TYPE_STRING}
	tup_flags := [2]ct.Tuple_Elem_Flags{{.Required}, {.Rest}}
	tup_con := eval_tuple_type(c, tup_elems[:], tup_flags[:], nil, false)
	tp_t, _ := ct.make_type_param(&c.store, binder.SYMBOL_ID_NONE, intern_str(c, "T"), tup_con)
	tp_u, _ := ct.make_type_param(&c.store, binder.SYMBOL_ID_NONE, intern_str(c, "U"))
	ro_u_arr := make_array_type(c, tp_u, true)

	infos := [1]Inference_Info{{
		type_param    = tp_u,
		priority      = INFERENCE_PRIORITY_MAX,
		top_level     = true,
		implied_arity = -1,
	}}
	defer {
		if infos[0].candidates.allocator.procedure != nil {
			delete(infos[0].candidates)
		}
		if infos[0].contra_candidates.allocator.procedure != nil {
			delete(infos[0].contra_candidates)
		}
	}
	_infer_types_entry(c, infos[:], tp_t, ro_u_arr, u16(Inference_Priority.Direct), false)
	testing.expect_value(t, len(infos[0].candidates), 1)
	if len(infos[0].candidates) == 1 {
		want_ia, _ := ct.make_indexed_access_type(&c.store, tp_t, ct.TYPE_NUMBER)
		testing.expect_value(t, infos[0].candidates[0], want_ia)
	}
}

// =============================================================================
// 6. Official TS Conformance Inference Cases
// =============================================================================

@(test)
test_fc4_official_ts_inference_cases :: proc(t: ^testing.T) {
	// 1) Promise<ITest> contextual literal preservation through .then(() => ({ name: 'test' }))
	res1 := _fc4_check(`
		interface ITest { name: 'test'; }
		const createTestAsync = (): Promise<ITest> => Promise.resolve().then(() => ({ name: 'test' }));
		void createTestAsync;
	`)
	defer check_memory_result_destroy(&res1)
	_fc4_expect_ok(t, &res1, "official_union_and_intersection_inference1")

	// 2) Multi-arg context-sensitive callback fixing (`foo((x) => 1, (x) => '')`)
	//    plus partially annotated callback preservation (`test((t1: D, t2) => t2.test2)`).
	res2 := _fc4_check(`
		function foo<T>(a: (x: T) => T, b: (x: T) => T) {
			return a;
		}
		const r1 = foo((x) => 1, (x) => '');
		void r1;

		class C { test = ''; }
		class D extends C { test2 = ''; }
		declare function testPartial<T extends C>(a: (t1: T, t2: T) => void): T;
		testPartial((t1: D, t2) => {
			const s: string = t2.test2;
			void s;
		});

		// Type predicate signature inference ((p1) => p1 is B against (p1) => p1 is T)
		class B { propB = 1; }
		declare function isB(p1: unknown): p1 is B;
		declare function funC<T>(p1: (p1: unknown) => p1 is T): T;
		const testB: B = funC(isB);
		void testB;
	`)
	defer check_memory_result_destroy(&res2)
	_fc4_expect_ok(t, &res2, "official_generic_sig_and_predicate_inference")
}

// =============================================================================
// 7. R2-C Inference Parity Regressions (C4, C5, C6, C9, C11)
// =============================================================================

@(test)
test_r2c_inference_parity_fixes :: proc(t: ^testing.T) {
	// C4: Unconstrained type-param fallback is `unknown` even under `!strictNullChecks`
	// (`objectLiteralContextualTyping.ts`), while `.toString()` still works under `!strictNullChecks`.
	{
		cfg := program.DEFAULT_LOAD_CONFIG
		cfg.options.strict_null_checks = false
		cfg.options.present = {.Strict_Null_Checks}
		res_err := _fc4_check(`
			declare function bar<T>(param: { x?: T }): T;
			var b = bar({});
			var b: {};
		`, cfg)
		defer check_memory_result_destroy(&res_err)
		_fc4_expect_code(t, &res_err, diag.DIAG_T_TYPE_NOT_ASSIGNABLE, "c4_unconstrained_unknown_ts2403")

		res_ok := _fc4_check(`
			declare var a: { <T>(): T };
			var r: string = a().toString();
			void r;
		`, cfg)
		defer check_memory_result_destroy(&res_ok)
		_fc4_expect_ok(t, &res_ok, "c4_nonstrict_unknown_tostring")
	}

	// C5: Reverse homomorphic mapped inference over union property types (`isomorphicMappedTypeInference.ts`).
	{
		res := _fc4_check(`
			type Box<T> = { value: T };
			type Boxified<T> = { [P in keyof T]: Box<T[P]> };
			declare function box<T>(x: T): Box<T>;
			declare function unboxify<T extends object>(obj: Boxified<T>): T;
			declare function makeRecord<T, K extends string>(obj: { [P in K]: T }): { [P in K]: T };
			const b = makeRecord({ a: box(42), b: box("hello"), c: box(true) });
			const v = unboxify(b);
			const x: string | number | boolean = v.a;
			void x;
		`)
		defer check_memory_result_destroy(&res)
		_fc4_expect_ok(t, &res, "c5_reverse_homomorphic_union_prop")
	}

	// C6: Preserve non-widened enum literal when `widen_lit == false` (`literalTypeWidening.ts`).
	{
		res := _fc4_check(`
			declare function f<T>(x: T): NonNullable<T>;
			enum E { A, B }
			const a = f(E.A);
			const b: E.A = a;
			void b;
		`)
		defer check_memory_result_destroy(&res)
		_fc4_expect_ok(t, &res, "c6_preserve_non_widened_enum_literal")
	}

	// C9: Higher-order generic contextual signature propagation (`genericContextualTypes1.ts`).
	{
		res := _fc4_check(`
			type Box<T> = { value: T };
			declare function wrap<A, B>(f: (a: A) => B): (a: A) => B;
			declare function compose<A, B, C>(f: (a: A) => B, g: (b: B) => C): (a: A) => C;
			declare function list<T>(a: T): T[];
			declare function box<V>(x: V): Box<V>;
			declare function identity<T>(x: T): T;
			declare function zip<A, B>(a: A, b: B): [A, B];
			declare function flip<X, Y, Z>(f: (x: X, y: Y) => Z): (y: Y, x: X) => Z;
			const arrayMap = <T, U>(f: (x: T) => U) => (a: T[]) => a.map(f);
			const arrayFilter = <T>(f: (x: T) => boolean) => (a: T[]) => a.filter(f);

			const f01: <A>(x: A) => A[] = x => [x];
			const f02: <A>(x: A) => A[] = wrap(list);
			const f03: <A>(x: A) => A[] = wrap(x => [x]);
			const f10: <T>(x: T) => Box<T[]> = compose(a => list(a), b => box(b));
			const f11: <T>(x: T) => Box<T[]> = compose(list, box);
			const f21: <A>(a: A[]) => A[][] = arrayMap(x => [x]);
			const f22: <A>(a: A[]) => A[] = arrayMap(identity);
			const f23: <A>(a: A[]) => Box<A>[] = arrayMap(value => ({ value }));
			const f31: <T extends Box<number>>(a: T[]) => T[] = arrayFilter(x => x.value > 10);
			const f40: <A, B>(b: B, a: A) => [A, B] = flip(zip);
			void [f01, f02, f03, f10, f11, f21, f22, f23, f31, f40];
		`)
		defer check_memory_result_destroy(&res)
		_fc4_expect_ok(t, &res, "c9_generic_contextual_types")
	}

	// C11: Nested `Promise.then` self-referential union stripping (`hono/src/utils/html.ts:188`).
	{
		res := _fc4_check(`
			declare const p1: Promise<(string | undefined)[]>;
			declare const p2: Promise<string>;
			const resStr: Promise<string> = p1.then((_res) => p2.then(() => "ok"));
			void resStr;
		`)
		defer check_memory_result_destroy(&res)
		_fc4_expect_ok(t, &res, "c11_nested_promise_then_self_ref_strip")
	}
}
