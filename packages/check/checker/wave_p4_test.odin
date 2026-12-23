#+vet explicit-allocators
package checker

import "core:log"
import "core:testing"
import "mimir:diag"
import binder "mimir_check:binder"
import program "mimir_check:program"
import ct "mimir_check:types"

// =============================================================================
// Polish Track P4 Test Helpers
// =============================================================================

@(private = "file")
_p4_check :: proc(
	src: string,
	cfg: program.Load_Config = program.DEFAULT_LOAD_CONFIG,
) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	return check_memory_files(files[:], roots[:], cfg, context.allocator)
}

@(private = "file")
_p4_has_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> bool {
	for d in res.diags.items {
		if d.code == code {
			return true
		}
	}
	return false
}

@(private = "file")
_p4_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result) {
	if res.has_errors {
		for d in res.diags.items {
			log.errorf("unexpected diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, res.ok, "expected 0 typechecker errors")
}

@(private = "file")
_p4_expect_code :: proc(t: ^testing.T, res: ^Check_Memory_Result, code: diag.Diag_Code) {
	if !_p4_has_code(res, code) {
		log.errorf("expected diag code %v, got %d diagnostics:", code, len(res.diags.items))
		for d in res.diags.items {
			log.errorf("  diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, _p4_has_code(res, code), "expected specific diagnostic code")
}

// =============================================================================
// 1. Hot-Path Micro-Flags: Polymorphic `this`, `has_const_type_param`, `literal_param_state`
// =============================================================================

@(test)
test_p4_micro_flags_polymorphic_this_const_tp_and_sig_literal_state :: proc(t: ^testing.T) {
	// Layout invariants: micro-flags must NOT bloat Object_Flags or Signature.
	testing.expect_value(t, size_of(ct.Object_Flags), 4)
	testing.expect_value(t, size_of(ct.Signature), 88)

	// 1A. Polymorphic `this` 1-bit flag on Object_Flags + fluent inheritance.
	{
		res := _p4_check(`
			interface PlainBox<T> {
				value: T;
				map<U>(fn: (x: T) => U): PlainBox<U>;
			}
			class BaseBuilder {
				tag: string = "";
				setTag(t: string): this {
					this.tag = t;
					return this;
				}
			}
			class SubBuilder extends BaseBuilder {
				count: number = 0;
				inc(): this {
					this.count += 1;
					return this;
				}
			}
			declare const box: PlainBox<number>;
			const v: number = box.value;
			const sub: SubBuilder = new SubBuilder().setTag("a").inc();
			const n: number = sub.count;
		`)
		defer check_memory_result_destroy(&res)
		_p4_expect_ok(t, &res)

		// No `<const T>` in this file -> `has_const_type_param` must remain false!
		testing.expect(t, !res.checker.store.has_const_type_param, "expected has_const_type_param == false without <const T>")

		main_meta, found := program.program_file_by_path(res.prog, "/app/main.ts")
		testing.expect(t, found)
		if found {
			f := binder.get_file(&res.prog.pb, main_meta.file_id)

			plain_atom, p_ok := lookup_pb_atom(res.checker, "PlainBox")
			testing.expect(t, p_ok)
			plain_sym := binder.resolve_name(&res.prog.pb, main_meta.file_id, f.program.id, plain_atom, binder.SYMBOL_TYPE_MASK)
			plain_t := get_declared_type_of_symbol(res.checker, plain_sym)
			_, has_val := get_property_of_type(res.checker, plain_t, intern_str(res.checker, "value"))
			testing.expect(t, has_val)
			p_flags := ct.store_object_flags(&res.checker.store, plain_t)
			testing.expect(t, .Polymorphic_This_Checked in p_flags, "PlainBox should have Polymorphic_This_Checked set")
			testing.expect(t, .Has_Polymorphic_This not_in p_flags, "PlainBox must NOT have Has_Polymorphic_This set")

			sub_atom, s_ok := lookup_pb_atom(res.checker, "SubBuilder")
			testing.expect(t, s_ok)
			sub_sym := binder.resolve_name(&res.prog.pb, main_meta.file_id, f.program.id, sub_atom, binder.SYMBOL_TYPE_MASK)
			sub_t := get_declared_type_of_symbol(res.checker, sub_sym)
			_, has_tag := get_property_of_type(res.checker, sub_t, intern_str(res.checker, "setTag"))
			testing.expect(t, has_tag)
			s_flags := ct.store_object_flags(&res.checker.store, sub_t)
			testing.expect(t, .Polymorphic_This_Checked in s_flags, "SubBuilder should have Polymorphic_This_Checked set")
			testing.expect(t, .Has_Polymorphic_This in s_flags, "SubBuilder must have Has_Polymorphic_This set")
		}
	}

	// Negative check for fluent `this`: assigning BaseBuilder (returned from BaseBuilder.setTag) to SubBuilder fails.
	{
		res := _p4_check(`
			class BaseBuilder {
				setTag(t: string): this { return this; }
			}
			class SubBuilder extends BaseBuilder {
				count: number = 0;
			}
			const wrong: SubBuilder = new BaseBuilder().setTag("x");
		`)
		defer check_memory_result_destroy(&res)
		_p4_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}

	// 1B. `has_const_type_param` flips to true when `<const T>` is declared.
	{
		res := _p4_check(`
			function freeze<const T>(x: T): T { return x; }
			const out: { readonly a: 1 } = freeze({ a: 1 });
		`)
		defer check_memory_result_destroy(&res)
		_p4_expect_ok(t, &res)
		testing.expect(t, res.checker.store.has_const_type_param, "expected has_const_type_param == true when <const T> exists")
	}

	// 1C. Precomputed `Signature.literal_param_state` on declared and instantiated signatures.
	{
		res := _p4_check(`
			type EventName = "click";
			interface Emitter {
				on(ev: string): void;
				on(ev: "click"): number;
				on(ev: EventName): boolean;
			}
			declare const em: Emitter;
			const r1: number = em.on("click");
			const r2: void = em.on("other");
		`)
		defer check_memory_result_destroy(&res)
		_p4_expect_ok(t, &res)

		main_meta, found := program.program_file_by_path(res.prog, "/app/main.ts")
		testing.expect(t, found)
		if found {
			f := binder.get_file(&res.prog.pb, main_meta.file_id)
			em_atom, ok := lookup_pb_atom(res.checker, "Emitter")
			testing.expect(t, ok)
			em_sym := binder.resolve_name(&res.prog.pb, main_meta.file_id, f.program.id, em_atom, binder.SYMBOL_TYPE_MASK)
			em_t := get_declared_type_of_symbol(res.checker, em_sym)
			on_prop, has_on := get_property_of_type(res.checker, em_t, intern_str(res.checker, "on"))
			testing.expect(t, has_on)
			if has_on {
				on_obj := ct.store_object(&res.checker.store, on_prop.type_id)
				sigs := ct.object_call_sigs(&res.checker.store, on_obj)
				testing.expect_value(t, len(sigs), 3)
				if len(sigs) == 3 {
					s0 := ct.store_signature(&res.checker.store, sigs[0])
					s1 := ct.store_signature(&res.checker.store, sigs[1])
					s2 := ct.store_signature(&res.checker.store, sigs[2])
					testing.expect_value(t, s0.literal_param_state, ct.Literal_Param_State.False)
					testing.expect_value(t, s1.literal_param_state, ct.Literal_Param_State.True)
					testing.expect_value(t, s2.literal_param_state, ct.Literal_Param_State.False)
				}
			}
		}
	}
}

// =============================================================================
// 2. Union Index-Signature & Property Lookup (Zod Locales Pattern)
// =============================================================================

@(test)
test_p4_union_index_signature_and_property_lookup :: proc(t: ^testing.T) {
	// Positive: union where every constituent has a matching index signature, and union
	// where one constituent declares an explicit property while another has a string index signature.
	{
		res := _p4_check(`
			type NumDict = { [k: string]: number };
			type StrDict = { [k: string]: string };
			declare const dict: NumDict | StrDict;
			const v1: number | string = dict["anything"];
			const v2: number | string = dict.foo;

			type NumArrDict = { [k: number]: boolean } | { [k: number]: string };
			declare const nd: NumArrDict;
			const nv: boolean | string = nd[0];

			// Zod v4 locale pattern: issue union with explicit optional prop on one branch + string index sig on all branches.
			interface IssueA {
				readonly code: "invalid_union";
				readonly options?: string[];
				[k: string]: unknown;
			}
			interface IssueB {
				readonly code: "invalid_union";
				readonly matches: number[];
				[k: string]: unknown;
			}
			declare const issue: IssueA | IssueB;
			const opts: unknown = issue.options;
			const matches: unknown = issue.matches;
		`)
		defer check_memory_result_destroy(&res)
		_p4_expect_ok(t, &res)
	}

	// Negative 1: union where one constituent lacks a matching string index signature cannot be indexed.
	{
		res := _p4_check(`
			type A = { [k: string]: number };
			type B = { x: string };
			declare const u: A | B;
			const bad = u.nonexistent;
		`)
		defer check_memory_result_destroy(&res)
		_p4_expect_code(t, &res, diag.DIAG_T_PROPERTY_NOT_EXIST)
	}

	// Negative 2: index-only union must NOT synthesize an explicit property in `get_property_of_type`
	// (property lookup returns false; index lookup returns the union of index value types).
	{
		res := _p4_check(`
			type U = { [k: string]: number } | { [k: string]: string };
			declare const u: U;
			const v: number | string = u["anyKey"];
		`)
		defer check_memory_result_destroy(&res)
		_p4_expect_ok(t, &res)

		main_meta, found := program.program_file_by_path(res.prog, "/app/main.ts")
		testing.expect(t, found)
		if found {
			f := binder.get_file(&res.prog.pb, main_meta.file_id)
			u_atom, ok := lookup_pb_atom(res.checker, "U")
			testing.expect(t, ok)
			u_sym := binder.resolve_name(&res.prog.pb, main_meta.file_id, f.program.id, u_atom, binder.SYMBOL_TYPE_MASK)
			u_t := get_declared_type_of_symbol(res.checker, u_sym)
			_, prop_ok := get_property_of_type(res.checker, u_t, intern_str(res.checker, "requiredProp"))
			testing.expect(t, !prop_ok, "index-only union must not synthesize an explicit property")
			idx_v, idx_ok := get_index_value_of_type(res.checker, u_t, ct.TYPE_STRING)
			testing.expect(t, idx_ok, "index-only union must resolve string index value type")
			testing.expect(t, idx_v != ct.TYPE_NONE && idx_v != ct.TYPE_ERROR)
		}
	}

	// Negative 3: disjoint explicit-property union without indexers still emits property_not_exist.
	{
		res := _p4_check(`
			declare const u: { a: number } | { b: string };
			const bad = u.a;
		`)
		defer check_memory_result_destroy(&res)
		_p4_expect_code(t, &res, diag.DIAG_T_PROPERTY_NOT_EXIST)
	}
}

// =============================================================================
// 3. Fresh Empty Object Literal `{}` in Unions (TS 3.5+)
// =============================================================================

@(test)
test_p4_empty_object_literal_in_unions :: proc(t: ^testing.T) {
	// Positive: `const { signal } = maybeObj ?? {}` and `const opts = maybeAllOpt || {}; opts.typ`.
	{
		res := _p4_check(`
			interface Opts {
				signal: string;
				timeout?: number;
			}
			interface AllOptional {
				iss?: string;
				typ?: string;
			}
			declare const maybeOpts: Opts | undefined;
			const { signal, timeout } = maybeOpts ?? {};
			const s: string | undefined = signal;
			const tm: number | undefined = timeout;

			declare const maybeAllOpt: AllOptional | undefined;
			const verifyOpts = maybeAllOpt || {};
			const typ: string | undefined = verifyOpts.typ;
		`)
		defer check_memory_result_destroy(&res)
		_p4_expect_ok(t, &res)
	}

	// Negative 1: type-annotation `{}` (NOT an object literal) MUST still reject property access.
	{
		res := _p4_check(`
			declare const x: { signal: string } | {};
			const s = x.signal;
		`)
		defer check_memory_result_destroy(&res)
		_p4_expect_code(t, &res, diag.DIAG_T_PROPERTY_NOT_EXIST)
	}

	// Negative 2: non-fresh empty object literal variable with a required-property union MUST reject.
	{
		res := _p4_check(`
			const empty = {};
			declare const o: { signal: string } | undefined;
			const x = o ?? empty;
			const s = x.signal;
		`)
		defer check_memory_result_destroy(&res)
		_p4_expect_code(t, &res, diag.DIAG_T_PROPERTY_NOT_EXIST)
	}

	// Negative 3: standalone empty object literal MUST reject arbitrary property access.
	{
		res := _p4_check(`
			const x = {};
			const bad = x.signal;
		`)
		defer check_memory_result_destroy(&res)
		_p4_expect_code(t, &res, diag.DIAG_T_PROPERTY_NOT_EXIST)
	}
}

// =============================================================================
// 4. Type-Only Namespace in `interface extends` (Hono JSX Pattern)
// =============================================================================

@(test)
test_p4_type_only_namespace_in_interface_extends :: proc(t: ^testing.T) {
	// Positive: `interface extends JSX.IntrinsicElements` where `JSX` is a type-only namespace.
	{
		res := _p4_check(`
			export namespace JSX {
				export interface IntrinsicElements {
					script: { src?: string; ref?: string };
					link: { rel?: string; href?: string };
				}
			}
			namespace Outer {
				export namespace Inner {
					export interface Base {
						ok: boolean;
					}
				}
			}
			interface DomElements extends JSX.IntrinsicElements {
				custom: { value: number };
			}
			interface Sub extends Outer.Inner.Base {
				extra: string;
			}
			declare const sProps: DomElements["script"];
			const r: string | undefined = sProps.ref;
			declare const lProps: DomElements["link"];
			const rel: string | undefined = lProps.rel;
			declare const sub: Sub;
			const flag: boolean = sub.ok;
		`)
		defer check_memory_result_destroy(&res)
		_p4_expect_ok(t, &res)
	}

	// Negative: missing property on interface extending a type-only namespace interface still errors.
	{
		res := _p4_check(`
			export namespace JSX {
				export interface Base {
					id: string;
				}
			}
			interface Derived extends JSX.Base {}
			declare const d: Derived;
			const bad = d.missing;
		`)
		defer check_memory_result_destroy(&res)
		_p4_expect_code(t, &res, diag.DIAG_T_PROPERTY_NOT_EXIST)
	}
}

// =============================================================================
// 5. Deferred `.Mapped` Alias Cycle Guard & Mutual Alias Recursion
// =============================================================================

@(test)
test_p4_deferred_mapped_alias_and_recursive_cycles :: proc(t: ^testing.T) {
	// Positive 1: `type-fest` JsonObject / JsonValue (mapped first, union second) + DependencyOverrides + JsonifiableObject.
	{
		res := _p4_check(`
			export type JsonObject = { [Key in string]: JsonValue };
			export type JsonArray = JsonValue[] | readonly JsonValue[];
			export type JsonPrimitive = string | number | boolean | null;
			export type JsonValue = JsonPrimitive | JsonObject | JsonArray;

			export type DependencyOverrides = {
				[packageName in string]: string | undefined | DependencyOverrides;
			};

			export type JsonifiableObject =
				| { [Key in string]: Jsonifiable | undefined }
				| { toJSON: () => Jsonifiable };
			export type Jsonifiable = string | number | boolean | null | JsonifiableObject | Jsonifiable[];

			const jObj: JsonObject = { a: 1, b: "ok", nested: { arr: [true, null] } };
			const jVal: JsonValue = jObj["nested"];
			const deps: DependencyOverrides = { pkg: "1.0.0", sub: { inner: "2.0.0" } };
			const jf: Jsonifiable = { ok: true, sub: { toJSON: () => "x" } };
		`)
		defer check_memory_result_destroy(&res)
		_p4_expect_ok(t, &res)
	}

	// Positive 2: Reverse order (`JsonValue` declared before `JsonObject`) + mutual collection recursion (`StructuredCloneable`).
	{
		res := _p4_check(`
			export type Val = string | Obj | Val[];
			export type Obj = { [K in string]: Val };

			type Collection = readonly Cloneable[] | ReadonlyMap<Cloneable, Cloneable> | { readonly [k: string]: Cloneable };
			export type Cloneable = string | number | Collection;

			const o: Obj = { k: ["a", { m: "b" }] };
			const c: Cloneable = ["hello", { x: 42 }];
		`)
		defer check_memory_result_destroy(&res)
		_p4_expect_ok(t, &res)
	}

	// Positive 3: Zod `_ZodJSONSchema` pattern (interface extending alias referencing generic constrained type with the interface).
	{
		res := _p4_check(`
			interface SomeType {
				_zod: { output: unknown };
			}
			interface ZArray<T extends SomeType> extends SomeType {
				elem: T;
			}
			interface ZUnion<T extends readonly SomeType[]> extends SomeType {
				options: T;
			}
			interface ZString extends SomeType {
				kind: "string";
			}
			type _JSONSchema = ZUnion<[ZString, ZArray<JSONSchema>]>;
			type _JSONSchemaInternals = _JSONSchema["_zod"];
			interface JSONSchemaInternals extends _JSONSchemaInternals {
				output: string;
			}
			interface JSONSchema extends _JSONSchema {
				_zod: JSONSchemaInternals;
			}
			declare const js: JSONSchema;
			const out: string = js._zod.output;
		`)
		defer check_memory_result_destroy(&res)
		_p4_expect_ok(t, &res)
	}

	// Negative 1: Genuine direct circular type alias MUST still emit T3157.
	{
		res := _p4_check(`
			type Direct = Direct;
		`)
		defer check_memory_result_destroy(&res)
		_p4_expect_code(t, &res, diag.DIAG_T_CIRCULAR_TYPE)
	}

	// Negative 2: Circular mapped constraint (`[K in Bad]`) MUST still emit T3157.
	{
		res := _p4_check(`
			type Bad = { [K in Bad]: number };
		`)
		defer check_memory_result_destroy(&res)
		_p4_expect_code(t, &res, diag.DIAG_T_CIRCULAR_TYPE)
	}

	// Negative 3: Deferred type-arg constraint checks inside type aliases MUST still emit T3144.
	{
		res := _p4_check(`
			type PropOf<T, K extends keyof T> = T[K];
			type Bad = PropOf<{ a: number }, "missing">;
		`)
		defer check_memory_result_destroy(&res)
		_p4_expect_code(t, &res, diag.DIAG_T_TYPE_ARG_CONSTRAINT)
	}
}

// =============================================================================
// 6. Inherited Generic Method Type-Parameter Rebinding (Kysely Pattern)
// =============================================================================

@(test)
test_p4_inherited_generic_method_tparam_rebinding :: proc(t: ^testing.T) {
	// Positive: `class Kysely<DB> extends QueryCreator<DB>` rebinds inherited generic method
	// type-parameter constraints (`TE extends keyof DB & string`) from `QueryCreator.DB` to `Kysely.DB`.
	{
		res := _p4_check(`
			interface SelectResult<DB, TB extends keyof DB> {
				row: DB[TB];
			}
			class QueryCreator<DB> {
				selectFrom<TE extends keyof DB & string>(table: TE): SelectResult<DB, TE> {
					return {} as any;
				}
			}
			class Kysely<DB> extends QueryCreator<DB> {
				destroy(): void {}
			}
			interface MyDB {
				users: { id: number; name: string };
				posts: { title: string };
			}
			declare const anyDb: Kysely<any>;
			const anyRes = anyDb.selectFrom("pg_catalog.pg_namespace");

			declare const typedDb: Kysely<MyDB>;
			const userRes = typedDb.selectFrom("users");
			const id: number = userRes.row.id;
		`)
		defer check_memory_result_destroy(&res)
		_p4_expect_ok(t, &res)
	}

	// Negative: invalid table name on `Kysely<MyDB>.selectFrom` MUST fail constraint check,
	// AND instantiating `Kysely<any>` MUST NOT corrupt `QueryCreator<MyDB>.selectFrom`!
	{
		res := _p4_check(`
			class QueryCreator<DB> {
				selectFrom<TE extends keyof DB & string>(table: TE): DB[TE] {
					return {} as any;
				}
			}
			class Kysely<DB> extends QueryCreator<DB> {}
			interface MyDB {
				users: { id: number };
			}
			declare const anyDb: Kysely<any>;
			anyDb.selectFrom("anything");

			declare const typedDb: Kysely<MyDB>;
			typedDb.selectFrom("not_a_table");
		`)
		defer check_memory_result_destroy(&res)
		_p4_expect_code(t, &res, diag.DIAG_T_ARG_NOT_ASSIGNABLE)
	}

	// Negative 2: verify `QueryCreator<MyDB>` itself stays intact after `Kysely<any>` inherits from it.
	{
		res := _p4_check(`
			class QueryCreator<DB> {
				selectFrom<TE extends keyof DB & string>(table: TE): DB[TE] {
					return {} as any;
				}
			}
			class Kysely<DB> extends QueryCreator<DB> {}
			interface MyDB {
				users: { id: number };
			}
			declare const anyDb: Kysely<any>;
			anyDb.selectFrom("anything");

			declare const qc: QueryCreator<MyDB>;
			qc.selectFrom("not_a_table");
		`)
		defer check_memory_result_destroy(&res)
		_p4_expect_code(t, &res, diag.DIAG_T_ARG_NOT_ASSIGNABLE)
	}
}

// =============================================================================
// 7. Overload Union Parameter Check (`JSON.stringify` Dual-Overload Verification)
// =============================================================================

@(test)
test_p4_dual_overload_rejects_union_argument :: proc(t: ^testing.T) {
	// With real ES5 two-overload `JSON.stringify`, passing a union of replacer fn | array
	// MUST emit T3135 `no_overload_matches` (matching TS2769 in Valibot stringifyJson.ts).
	{
		res := _p4_check(`
			interface StrictJSON {
				stringify(value: any, replacer?: (this: any, key: string, value: any) => any, space?: string | number): string;
				stringify(value: any, replacer?: (number | string)[] | null, space?: string | number): string;
			}
			declare const strictJson: StrictJSON;
			declare const replacer: (((this: any, key: string, value: any) => any) | (number | string)[]) | undefined;
			declare const space: string | number | undefined;
			const out = strictJson.stringify({}, replacer, space);
		`)
		defer check_memory_result_destroy(&res)
		_p4_expect_code(t, &res, diag.DIAG_T_NO_OVERLOAD_MATCHES)
	}
}
