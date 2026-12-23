package parser

import "base:runtime"
import "core:strings"
import "core:testing"
import "core:time"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import "mimir:syntax"

@(private = "file")
_parse_ts :: proc(
	t: ^testing.T,
	a: ^arena.Arena,
	bag: ^diag.Diag_Bag,
	src: string,
	desc: source.Source_Descriptor,
	label: string,
	opts: Parse_Options = {},
) -> (
	Parse_Result,
	source.Source_File,
) {
	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, label, src, desc)
	testing.expect(t, sf_err == nil, "from_string should succeed")

	prev_alloc := context.allocator
	context.allocator = runtime.panic_allocator()
	defer context.allocator = prev_alloc

	res := parse(a, &sf, bag, opts)
	return res, sf
}

@(test)
test_ts_alloc_node_scope_id_sentinels :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&a)), runtime.Allocator_Error.None)

	sf, _ := source.from_string(sp.SOURCE_ID_FIRST, "sentinels.ts", "", source.descriptor_ts(.Module))
	p: Parser
	_parser_init(&p, &a, &sf, &bag, {}, {})

	n1 := alloc_node(&p, ast.Ts_Enum_Declaration{}, .Ts_Enum_Declaration)
	n2 := alloc_node(&p, ast.Ts_Enum_Body{}, .Ts_Enum_Body)
	n3 := alloc_node(&p, ast.Ts_Type_Alias_Declaration{}, .Ts_Type_Alias_Declaration)
	n4 := alloc_node(&p, ast.Ts_Interface_Declaration{}, .Ts_Interface_Declaration)
	n5 := alloc_node(&p, ast.Ts_Module_Declaration{}, .Ts_Module_Declaration)
	n6 := alloc_node(&p, ast.Ts_Call_Signature_Declaration{}, .Ts_Call_Signature_Declaration)
	n7 := alloc_node(&p, ast.Ts_Method_Signature{}, .Ts_Method_Signature)
	n8 := alloc_node(&p, ast.Ts_Construct_Signature_Declaration{}, .Ts_Construct_Signature_Declaration)
	n9 := alloc_node(&p, ast.Ts_Conditional_Type{}, .Ts_Conditional_Type)
	n10 := alloc_node(&p, ast.Ts_Constructor_Type{}, .Ts_Constructor_Type)
	n11 := alloc_node(&p, ast.Ts_Function_Type{}, .Ts_Function_Type)
	n12 := alloc_node(&p, ast.Ts_Mapped_Type{}, .Ts_Mapped_Type)

	testing.expect_value(t, n1.scope_id, syntax.SCOPE_ID_NONE)
	testing.expect_value(t, n2.scope_id, syntax.SCOPE_ID_NONE)
	testing.expect_value(t, n3.scope_id, syntax.SCOPE_ID_NONE)
	testing.expect_value(t, n4.scope_id, syntax.SCOPE_ID_NONE)
	testing.expect_value(t, n5.scope_id, syntax.SCOPE_ID_NONE)
	testing.expect_value(t, n6.scope_id, syntax.SCOPE_ID_NONE)
	testing.expect_value(t, n7.scope_id, syntax.SCOPE_ID_NONE)
	testing.expect_value(t, n8.scope_id, syntax.SCOPE_ID_NONE)
	testing.expect_value(t, n9.scope_id, syntax.SCOPE_ID_NONE)
	testing.expect_value(t, n10.scope_id, syntax.SCOPE_ID_NONE)
	testing.expect_value(t, n11.scope_id, syntax.SCOPE_ID_NONE)
	testing.expect_value(t, n12.scope_id, syntax.SCOPE_ID_NONE)
}

@(test)
test_ts_types_interfaces_aliases_and_invariants :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&a)), runtime.Allocator_Error.None)

	src := `
type Keywords = any | bigint | boolean | never | null | number | object | string | symbol | undefined | unknown | void;
type IntrinsicUpper<S extends string> = intrinsic;
type Literals = "a" | 'b' | 1 | -1 | +2 | -3n | true | false | ` + "`raw`" + ` | ` + "`pre_${string}_post`" + `;
type LeadingUnion = | string | number;
type LeadingInter = & { a: number } & { b: string };
type Ops<T> = keyof T | readonly string[] | readonly [number, string?];
type UniqueSym = unique symbol;
type Cond<T> = T extends Array<infer U extends number> ? U : never;
type Fn<T> = <U extends T>(this: T, a: U, b?: string, ...rest: number[]) => a is U;
type Ctor = abstract new <T>(x: T) => T;
type Indexed<T, K extends keyof T> = T[K][];
type Tuple = [first: string, second?: number, ...rest: boolean[]];
type Mapped<T> = { -readonly [K in keyof T as ` + "`get_${string & K}`" + `]+?: T[K] };
type Query = typeof globalThis.Array<number>;
type ImpType = import("pkg", { with: { type: "json" } }).Sub.Item<string>;
type Jsdoc = ?string | !number | (boolean?) | symbol! | *;

interface Base<in T, out U = T> {
	(x: T): U;
	new <V>(v: V): Base<T, U>;
	readonly [key: string]: unknown;
	readonly prop?: U;
	method<W>(this: this, arg: W): asserts arg is W;
	get value(): U;
	set value(v: U);
}

interface Derived<T> extends Base<T, string>, Iterable<T> {
	check(): this is Derived<T>;
	assertSelf(): asserts this is Derived<T>;
}
`

	res, sf := _parse_ts(t, &a, &bag, src, source.descriptor_ts(.Module), "types.ts")
	if len(bag.items) > 0 {
		d := bag.items[0]
		testing.expectf(t, !res.has_errors, "expected 0 errors, got %d: code=%v tag=%s span=[%d,%d) text=%q", len(bag.items), d.code, d.tag, d.span.start, d.span.end, src[d.span.start:min(int(d.span.end), len(src))])
	} else {
		testing.expectf(t, !res.has_errors, "expected 0 errors, got %d", len(bag.items))
	}
	testing.expect(t, !res.has_fatal_error, "no fatal error")
	testing.expect(t, !(.Has_Non_Erasable_Ts in res.program.flags), "pure type declarations are erasable")
	verify_ast_invariants(t, res.program, &sf, "types.ts", arena.allocator(&a))
}

@(test)
test_ts_expressions_arrows_classes_and_functions :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&a)), runtime.Allocator_Error.None)

	src := `
const x: number = 1 as number;
const y = { a: 1 } satisfies Record<string, number>;
let z!: string;
z = x!.toString();
const opt = obj?.prop!.method<number>(1);
const optCall = fn?.<string>("hi");
const inst = Map<string, number>;
const created = new Map<string, number>();
const tagged = sql<User>` + "`select * from users where id = ${1}`" + `;
const nested = apply<<T>(x: T) => T>(id);
(x as any) = 2;
z! = "ok";

const a1 = <T>(v: T): T => v;
const a2 = async <T, U>(a: T, b?: U): Promise<T> => a;
const a3 = (a: number, b?: string, ...r: boolean[]): boolean => true;
const a4 = (): void => {};
const a5 = async (): Promise<number> => 42;
const a6 = async (x: number): Promise<number> => x + 1;
const tern1 = cond ? (x) : y;
const tern2 = cond ? (v: number): number => v + 1 : (v: number) => v - 1;

function overload(x: string): string;
function overload(x: number): number;
function overload(this: unknown, x: string | number): string | number {
	try {
		return x;
	} catch (err: unknown) {
		throw err;
	}
}

abstract class Service<in Req, out Res> extends Base<Req> implements Runner<Res> {
	static readonly [k: string]: unknown;
	public readonly id: string;
	protected override count?: number;
	private flag!: boolean;
	declare ambientField: string;
	accessor value: number = 0;
	abstract run(req: Req): Res;
	constructor(id: string);
	constructor(id: string) {
		super();
		this.id = id;
	}
	async fetch<T>(url: string): Promise<T> {
		return (await get(url)) as T;
	}
}
`

	res, sf := _parse_ts(t, &a, &bag, src, source.descriptor_ts(.Module), "expr_class.ts")
	if len(bag.items) > 0 {
		d := bag.items[0]
		testing.expectf(t, !res.has_errors, "expected 0 errors, got %d: code=%v tag=%s span=[%d,%d) text=%q", len(bag.items), d.code, d.tag, d.span.start, d.span.end, src[d.span.start:min(int(d.span.end), len(src))])
	} else {
		testing.expectf(t, !res.has_errors, "expected 0 errors, got %d", len(bag.items))
	}
	testing.expect(t, !res.has_fatal_error, "no fatal error")
	testing.expect(t, !(.Has_Non_Erasable_Ts in res.program.flags), "no non-erasable TS in this file")
	verify_ast_invariants(t, res.program, &sf, "expr_class.ts", arena.allocator(&a))
}

@(test)
test_ts_modules_enums_namespaces_and_ambient_dts :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&a)), runtime.Allocator_Error.None)

	mod_src := `
import type { Foo, Bar as Baz } from "./types";
import type DefaultType from "./types";
import type * as TypeNS from "./types";
import { type, type as TVal, type OnlyType, type as as AliasAs } from "./mixed";
import type ReqMod = require("./cjs");
import LocalAlias = NS.Sub;
export type { Foo, Bar as Baz } from "./types";
export type * as AllTypes from "./types";
export { type, type as TVal2, type OnlyType, type as as ExportAs };
export default interface DefaultIface { id: string; }
export interface Merged { a: number; }
export interface Merged { b: string; }
export namespace TypeOnlyNS {
	export type Inner = number;
}
`
	res1, sf1 := _parse_ts(t, &a, &bag, mod_src, source.descriptor_ts(.Module), "modules.ts")
	testing.expectf(t, !res1.has_errors, "modules.ts expected 0 errors, got %d", len(bag.items))
	testing.expect(t, !(.Has_Non_Erasable_Ts in res1.program.flags), "type-only modules/namespaces are erasable")
	verify_ast_invariants(t, res1.program, &sf1, "modules.ts", arena.allocator(&a))
	testing.expect_value(t, len(res1.module_record.ts_import_equals), 2)

	dts_src := `
declare const VERSION: string;
declare const COUNT = 42;
declare function log(msg: string, ...args: any[],): void;
declare class Client {
	readonly host: string;
	connect(timeout?: number): Promise<void>;
}
declare enum Status { Ok = 0, Err = 1 }
declare const enum Flags { None = 0, Read = 1 }
declare namespace MyLib.Core {
	export interface Config { debug: boolean; }
	export function init(cfg: Config): void;
}
declare module "virtual:mod" {
	import type { Config } from "./cfg";
	export const cfg: Config;
}
declare global {
	interface Window { __MY_LIB__: true; }
}
export as namespace MyLib;
`
	res2, sf2 := _parse_ts(t, &a, &bag, dts_src, source.descriptor_dts(.Module), "ambient.d.ts")
	testing.expectf(t, !res2.has_errors, "ambient.d.ts expected 0 errors, got %d", len(bag.items))
	testing.expect(t, !(.Has_Non_Erasable_Ts in res2.program.flags), "ambient .d.ts declarations are erasable")
	verify_ast_invariants(t, res2.program, &sf2, "ambient.d.ts", arena.allocator(&a))
}

@(test)
test_ts_erasable_span_invariants :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&a)), runtime.Allocator_Error.None)

	src := "const x: number = foo<string>(1) as number;\nfunction id<T>(v: T): T { return v; }\n"
	res, sf := _parse_ts(t, &a, &bag, src, source.descriptor_ts(.Module), "spans.ts")
	testing.expect(t, !res.has_errors, "spans.ts must parse cleanly")
	verify_ast_invariants(t, res.program, &sf, "spans.ts", arena.allocator(&a))

	testing.expect_value(t, len(res.program.body), 2)

	// 1. Variable_Declaration: `const x: number = foo<string>(1) as number;`
	vd, is_vd := res.program.body[0].(^ast.Variable_Declaration)
	testing.expect(t, is_vd && vd != nil, "stmt 0 is Variable_Declaration")
	if is_vd && vd != nil && len(vd.declarations) == 1 {
		d := vd.declarations[0]
		testing.expect(t, d.type_annotation != nil, "declarator has type annotation")
		if d.type_annotation != nil {
			ann_sp := ast.ts_type_span(d.type_annotation)
			ann_src := src[ann_sp.start:ann_sp.end]
			testing.expect_value(t, ann_src, "number")
		}
		as_expr, is_as := d.init.(^ast.Ts_As_Expr)
		testing.expect(t, is_as && as_expr != nil, "init is Ts_As_Expr")
		if is_as && as_expr != nil {
			as_src := src[as_expr.span.start:as_expr.span.end]
			testing.expect_value(t, as_src, "foo<string>(1) as number")
			call, is_call := as_expr.expression.(^ast.Call_Expr)
			testing.expect(t, is_call && call != nil && call.type_arguments != nil, "call has type_arguments")
			if is_call && call != nil && call.type_arguments != nil {
				ta_src := src[call.type_arguments.span.start:call.type_arguments.span.end]
				testing.expect_value(t, ta_src, "<string>")
			}
		}
	}

	// 2. Function_Node: `function id<T>(v: T): T { return v; }`
	fn, is_fn := res.program.body[1].(^ast.Function_Node)
	testing.expect(t, is_fn && fn != nil, "stmt 1 is Function_Node")
	if is_fn && fn != nil {
		testing.expect(t, fn.type_parameters != nil, "fn has type_parameters")
		if fn.type_parameters != nil {
			tp_src := src[fn.type_parameters.span.start:fn.type_parameters.span.end]
			testing.expect_value(t, tp_src, "<T>")
		}
		testing.expect(t, fn.return_type != nil, "fn has return_type")
		if fn.return_type != nil {
			rt_sp := ast.ts_type_span(fn.return_type)
			rt_src := src[rt_sp.start:rt_sp.end]
			testing.expect_value(t, rt_src, "T")
		}
	}
}

@(test)
test_ts_non_erasable_flags :: proc(t: ^testing.T) {
	cases := [?]struct {
		name: string,
		src:  string,
	}{
		{"enum", "enum Color { Red, Blue }"},
		{"const_enum", "const enum Dir { Up = 1 }"},
		{"instantiated_namespace", "namespace A.B { export const x = 1; }"},
		{"param_property", "class C { constructor(public readonly x: number) {} }"},
		{"value_import_equals", `import fs = require("fs");`},
		{"export_assignment", "export = 42;"},
		{"angle_type_assertion", "const v = <number>x;"},
	}

	for tc in cases {
		a: arena.Arena
		testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
		defer arena.destroy(&a)

		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&a)), runtime.Allocator_Error.None)

		res, sf := _parse_ts(t, &a, &bag, tc.src, source.descriptor_ts(.Module), tc.name)
		testing.expectf(t, !res.has_errors, "[%s] expected 0 errors, got %d", tc.name, len(bag.items))
		testing.expectf(
			t,
			.Has_Non_Erasable_Ts in res.program.flags,
			"[%s] expected Has_Non_Erasable_Ts flag to be set",
			tc.name,
		)
		verify_ast_invariants(t, res.program, &sf, tc.name, arena.allocator(&a))
	}
}

@(test)
test_ts_diagnostics_and_error_cases :: proc(t: ^testing.T) {
	cases := [?]struct {
		name: string,
		src:  string,
		desc: source.Source_Descriptor,
	}{
		{"satisfies_assign_target", "a satisfies number = 1;", source.descriptor_ts(.Module)},
		{"as_assign_target", "a as number = 1;", source.descriptor_ts(.Module)},
		{"unary_as_exponentiation", "const v = -a as number ** 2;", source.descriptor_ts(.Module)},
		{"type_assertion_exponentiation", "const v = <number>a ** 2;", source.descriptor_ts(.Module)},
		{"abstract_in_concrete_class", "class C { abstract foo(): void; }", source.descriptor_ts(.Module)},
		{"modifier_order", "class C { static public x: number; }", source.descriptor_ts(.Module)},
		{"duplicate_accessibility", "class C { public private x: number; }", source.descriptor_ts(.Module)},
		{"interface_builtin_name", "interface string {}", source.descriptor_ts(.Module)},
		{"enum_numeric_member", `enum E { "0" = 1 }`, source.descriptor_ts(.Module)},
		{"import_type_alias_equals", "import type X = A.B;", source.descriptor_ts(.Module)},
		{"namespace_export_default", "namespace N { export default 1; }", source.descriptor_ts(.Module)},
		{"ambient_runtime_stmt", "1 + 1;", source.descriptor_dts(.Module)},
		{"ambient_var_init", "declare let x = 1;", source.descriptor_ts(.Module)},
	}

	for tc in cases {
		a: arena.Arena
		testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
		defer arena.destroy(&a)

		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&a)), runtime.Allocator_Error.None)

		res, _ := _parse_ts(t, &a, &bag, tc.src, tc.desc, tc.name)
		testing.expectf(t, res.has_errors, "[%s] expected diagnostic error", tc.name)
	}
}

@(test)
test_ts_linear_angle_bracket_lookahead_500_deep :: proc(t: ^testing.T) {
	a: arena.Arena
	testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
	defer arena.destroy(&a)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&a)), runtime.Allocator_Error.None)

	// Build a pathological 500-deep relational chain `[a < b, a < b, ...]` and `a < b < c < ... < z`.
	sb: strings.Builder
	strings.builder_init(&sb, arena.allocator(&a))
	strings.write_string(&sb, "const r = [")
	for i in 0 ..< 500 {
		if i > 0 {
			strings.write_string(&sb, ", ")
		}
		strings.write_string(&sb, "a < b")
	}
	strings.write_string(&sb, "];\nconst s = a")
	for _ in 0 ..< 500 {
		strings.write_string(&sb, " < b")
	}
	strings.write_string(&sb, ";\n")
	src := strings.to_string(sb)

	t0 := time.now()
	res, sf := _parse_ts(t, &a, &bag, src, source.descriptor_ts(.Module), "angle_chain.ts", Parse_Options{retain_tokens = true})
	elapsed := time.since(t0)

	testing.expectf(t, !res.has_errors, "angle chain expected 0 errors, got %d", len(bag.items))
	testing.expect(t, !res.has_fatal_error, "no fatal error")
	testing.expectf(t, elapsed < 500 * time.Millisecond, "500-deep angle chain must be O(N), took %v", elapsed)
	verify_ast_invariants(t, res.program, &sf, "angle_chain.ts", arena.allocator(&a))
}

@(test)
test_ts_modifiers_before_literal_property_names :: proc(t: ^testing.T) {
	valid_cases := [?]struct {
		name: string,
		src:  string,
	}{
		{
			"interface_readonly_string_key",
			`export interface ConcretePragmaSpecs {
				readonly "reference": {
					readonly args: { readonly path: { readonly optional: true } };
				};
				readonly "amd-module"?: string;
			}`,
		},
		{
			"type_literal_readonly_literal_keys",
			`type T = {
				readonly "str": string;
				readonly 0: number;
				readonly 0x10: number;
				readonly 1n: boolean;
			};`,
		},
		{
			"class_modifiers_before_literal_keys",
			`abstract class Base {
				abstract readonly "tag": string;
				abstract "run"(): void;
			}
			class Derived extends Base {
				public "foo": string = "x";
				private readonly "bar": number = 1;
				protected 0 = 1;
				protected 1n = 2n;
				static "baz"() { return 1; }
				static 42() { return 42; }
				declare readonly "env": string;
				accessor "val" = 1;
				async "fetch"() {}
				static async "load"() {}
				override readonly "tag": string = "d";
				override "run"(): void {}
			}`,
		},
		{
			"newline_breaks_non_static_modifier_before_literal",
			`interface I {
				readonly: string;
				readonly(): void;
				readonly
				"after_newline": number;
			}
			class C {
				public
				"field_after_newline" = 1;
			}`,
		},
	}

	for tc in valid_cases {
		a: arena.Arena
		testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
		defer arena.destroy(&a)

		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&a)), runtime.Allocator_Error.None)

		res, sf := _parse_ts(t, &a, &bag, tc.src, source.descriptor_ts(.Module), tc.name)
		testing.expectf(t, !res.has_errors, "[%s] expected 0 errors, got %d", tc.name, len(bag.items))
		verify_ast_invariants(t, res.program, &sf, tc.name, arena.allocator(&a))
	}

	// Verify AST structure directly: `readonly "reference": number` is one readonly Property_Signature
	// with a String_Literal key, whereas `readonly\n"after": number` is two separate signatures.
	{
		a: arena.Arena
		testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
		defer arena.destroy(&a)

		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&a)), runtime.Allocator_Error.None)

		src := `interface I { readonly "reference": number; readonly 0: string; readonly 1n: boolean; readonly` + "\n" + `"after": number; }`
		res, _ := _parse_ts(t, &a, &bag, src, source.descriptor_ts(.Module), "ast_check.ts")
		testing.expect_value(t, res.has_errors, false)
		testing.expect_value(t, len(res.program.body), 1)

		iface, ok := res.program.body[0].(^ast.Ts_Interface_Declaration)
		testing.expect(t, ok, "expected Ts_Interface_Declaration")
		if ok {
			testing.expect_value(t, len(iface.body.body), 5)

			sig0, s0_ok := iface.body.body[0].(^ast.Ts_Property_Signature)
			testing.expect(t, s0_ok, "member 0 must be Ts_Property_Signature")
			if s0_ok {
				testing.expect(t, sig0.readonly, "member 0 must be readonly")
				_, is_str := ast.ts_property_signature_key(sig0).(^ast.String_Literal)
				testing.expect(t, is_str, "member 0 key must be String_Literal")
			}

			sig1, s1_ok := iface.body.body[1].(^ast.Ts_Property_Signature)
			testing.expect(t, s1_ok && sig1.readonly, "member 1 (`readonly 0`) must be readonly")
			sig2, s2_ok := iface.body.body[2].(^ast.Ts_Property_Signature)
			testing.expect(t, s2_ok && sig2.readonly, "member 2 (`readonly 1n`) must be readonly")

			sig3, s3_ok := iface.body.body[3].(^ast.Ts_Property_Signature)
			sig4, s4_ok := iface.body.body[4].(^ast.Ts_Property_Signature)
			testing.expect(t, s3_ok && !sig3.readonly, "member 3 (`readonly` before newline) must NOT be readonly modifier")
			testing.expect(t, s4_ok && !sig4.readonly, "member 4 (`\"after\"` after newline) must NOT be readonly")
		}
	}

	// Invalid modifier combinations before literal property names must still diagnose cleanly.
	invalid_cases := [?]struct {
		name: string,
		src:  string,
		code: diag.Diag_Code,
	}{
		{"readonly_string_method_sig", `interface I { readonly "m"(): void; }`, diag.DIAG_T_INVALID_MODIFIER},
		{"misordered_class_literal_mods", `class C { static public "x": number; }`, diag.DIAG_T_INVALID_MODIFIER_ORDER},
	}

	for tc in invalid_cases {
		a: arena.Arena
		testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
		defer arena.destroy(&a)

		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&a)), runtime.Allocator_Error.None)

		res, _ := _parse_ts(t, &a, &bag, tc.src, source.descriptor_ts(.Module), tc.name)
		testing.expectf(t, res.has_errors, "[%s] expected error", tc.name)
		if len(bag.items) > 0 {
			testing.expect_value(t, bag.items[0].code, tc.code)
		}
	}
}

@(test)
test_ts_arrow_cover_optional_and_annotated_non_first_params :: proc(t: ^testing.T) {
	valid_cases := [?]struct {
		name:        string,
		src:         string,
		param_count: int,
		opt_mask:    u32,
	}{
		{"opt_second", `const f = (a, b?) => 1;`, 2, 0b10},
		{"opt_typed_second", `const f = (a, b?: number) => b;`, 2, 0b10},
		{"opt_second_and_third", `const f = (a, b?, c?: string) => {};`, 3, 0b110},
		{"typed_first_opt_rest", `const f = (a: string, b?, c?: boolean) => {};`, 3, 0b110},
		{"default_then_opt", `const f = (a, b = 1, c?: number) => b;`, 3, 0b100},
		{"first_default_then_opt", `const f = (a = 1, b?: string) => a;`, 2, 0b10},
		{"destr_obj_then_opt", `const f = ({ x }, y?: string) => x;`, 2, 0b10},
		{"destr_obj_default_then_opt", `const f = ({ x = 1 }, y?: string) => x;`, 2, 0b10},
		{"destr_arr_then_opt", `const f = ([x], y?) => x;`, 2, 0b10},
		{"opt_destr_second", `const f = (a, { x }?: { x: number }) => a;`, 2, 0b10},
		{"opt_destr_first", `const f = ({ x }?: { x: number }) => x;`, 1, 0b1},
		{"opt_arr_second", `const f = (a, [x]?: number[]) => a;`, 2, 0b10},
		{"async_opt_second", `const f = async (a, b?: string) => a;`, 2, 0b10},
		{"async_opt_untyped_second", `const f = async (a, b?) => a;`, 2, 0b10},
		{"async_destr_then_opt", `const f = async ({ x }, y?: number) => x;`, 2, 0b10},
		{"opt_with_union_type", `const f = (a, b?: string | number) => b;`, 2, 0b10},
		{"opt_with_ret_type", `const f = (a, b?: number): number => 1;`, 2, 0b10},
		{"opt_with_trailing_comma", `const f = (a, b?: number,) => b;`, 2, 0b10},
		{"opt_with_rest", `const f = (a, b?, ...rest: string[]) => rest;`, 2, 0b10},
		{"nested_opt_arrow", `const f = (a, b?: (x, y?: string) => void) => b;`, 2, 0b10},
		{"contextual_kw_first_opt_second", `const f = (type, b?: number) => b;`, 2, 0b10},
	}

	modes := [2]Recovery_Mode{.Fail_Fast, .Sync_Statements}
	for mode in modes {
		for tc in valid_cases {
			a: arena.Arena
			testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
			defer arena.destroy(&a)

			bag: diag.Diag_Bag
			testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&a)), runtime.Allocator_Error.None)

			opts := Parse_Options{recovery_mode = mode}
			res, sf := _parse_ts(t, &a, &bag, tc.src, source.descriptor_ts(.Module), tc.name, opts)
			if len(bag.items) > 0 {
				d := bag.items[0]
				testing.expectf(
					t,
					!res.has_errors,
					"[%s mode=%v] expected 0 errors, got %d: code=%v tag=%s found=%q",
					tc.name,
					mode,
					len(bag.items),
					d.code,
					d.tag,
					d.found,
				)
			} else {
				testing.expectf(t, !res.has_errors, "[%s mode=%v] expected 0 errors", tc.name, mode)
			}
			testing.expect(t, !res.has_fatal_error, "no fatal error expected")
			verify_ast_invariants(t, res.program, &sf, tc.name, arena.allocator(&a))

			testing.expect_value(t, len(res.program.body), 1)
			vd, vd_ok := res.program.body[0].(^ast.Variable_Declaration)
			testing.expectf(t, vd_ok && vd != nil && len(vd.declarations) == 1, "[%s] expected Variable_Declaration", tc.name)
			if vd_ok && vd != nil && len(vd.declarations) == 1 {
				arrow, ar_ok := vd.declarations[0].init.(^ast.Arrow_Function_Expr)
				testing.expectf(t, ar_ok && arrow != nil && arrow.params != nil, "[%s] expected Arrow_Function_Expr", tc.name)
				if ar_ok && arrow != nil && arrow.params != nil {
					testing.expect_value(t, len(arrow.params.items), tc.param_count)
					for item, i in arrow.params.items {
						want_opt := ((tc.opt_mask >> u32(i)) & 1) != 0
						got_opt := .Optional in item.flags
						testing.expectf(t, got_opt == want_opt, "[%s param=%d] optional mismatch: got=%v want=%v", tc.name, i, got_opt, want_opt)
					}
				}
			}
		}
	}

	// Non-arrow conditional ternaries inside parentheses MUST still parse as Sequence/Conditional expressions.
	for mode in modes {
		a: arena.Arena
		testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
		defer arena.destroy(&a)

		bag: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&a)), runtime.Allocator_Error.None)

		src := `
const t1 = (a ? b : c);
const t2 = (a, b ? c : d);
const t3 = ({ x }, b ? c : d);
const t4 = async(a, b ? c : d);
const t5 = cond ? (a, b?: number) => 1 : (a, b?: number) => 2;
`
		res, sf := _parse_ts(t, &a, &bag, src, source.descriptor_ts(.Module), "ternaries.ts", Parse_Options{recovery_mode = mode})
		testing.expectf(t, !res.has_errors, "[ternaries mode=%v] expected 0 errors, got %d", mode, len(bag.items))
		verify_ast_invariants(t, res.program, &sf, "ternaries.ts", arena.allocator(&a))

		if len(res.program.body) >= 2 {
			vd, ok := res.program.body[1].(^ast.Variable_Declaration)
			testing.expect(t, ok && vd != nil && len(vd.declarations) == 1)
			if ok && vd != nil && len(vd.declarations) == 1 {
				paren, p_ok := vd.declarations[0].init.(^ast.Paren_Expr)
				testing.expect(t, p_ok && paren != nil, "(a, b ? c : d) must parse as Paren_Expr")
				if p_ok && paren != nil {
					seq, s_ok := paren.expression.(^ast.Sequence_Expr)
					testing.expect(t, s_ok && seq != nil && len(seq.expressions) == 2, "(a, b ? c : d) inner must be 2-elem Sequence_Expr")
					if s_ok && seq != nil && len(seq.expressions) == 2 {
						_, c_ok := seq.expressions[1].(^ast.Conditional_Expr)
						testing.expect(t, c_ok, "second sequence elem must be Conditional_Expr")
					}
				}
			}
		}
	}

	// Non-arrow invalid `(a, b?: number)` in TS and optional/typed arrows in strict JS mode MUST fail cleanly.
	error_cases := [?]struct {
		name: string,
		src:  string,
		desc: source.Source_Descriptor,
	}{
		{"ts_non_arrow_opt", `const x = (a, b?: number);`, source.descriptor_ts(.Module)},
		{"ts_non_arrow_opt_bare", `const x = (a, b?);`, source.descriptor_ts(.Module)},
		{"js_opt_second", `const f = (a, b?) => 1;`, source.descriptor_js(.Module)},
		{"js_opt_typed_second", `const f = (a, b?: number) => b;`, source.descriptor_js(.Module)},
		{"js_typed_second", `const f = (a, b: number) => b;`, source.descriptor_js(.Module)},
	}
	for mode in modes {
		for tc in error_cases {
			a: arena.Arena
			testing.expect_value(t, arena.init(&a), runtime.Allocator_Error.None)
			defer arena.destroy(&a)

			bag: diag.Diag_Bag
			testing.expect_value(t, diag.bag_init(&bag, {}, arena.allocator(&a)), runtime.Allocator_Error.None)

			res, _ := _parse_ts(t, &a, &bag, tc.src, tc.desc, tc.name, Parse_Options{recovery_mode = mode})
			testing.expectf(t, res.has_errors, "[%s mode=%v] expected parse error", tc.name, mode)
		}
	}
}
