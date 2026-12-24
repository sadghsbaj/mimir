package checker

import "core:fmt"
import "core:testing"
import "mimir:diag"
import program "mimir_check:program"
import tsconfig "mimir_check:tsconfig"

@(private = "file", require_results)
_fc6_check :: proc(t: ^testing.T, src: string, strict: bool = true) -> Check_Memory_Result {
	opts := tsconfig.default_compiler_options()
	opts.strict = strict
	opts.strict_null_checks = strict
	opts.no_implicit_any = strict
	files := [1]program.Memory_File{{path = "/fc6.ts", content = src}}
	roots := [1]string{"/fc6.ts"}
	cfg := program.default_load_config()
	cfg.options = opts
	res := check_memory_files(files[:], roots[:], cfg)
	testing.expect(t, res.prog != nil && res.checker != nil, "check_memory_files failed")
	return res
}

@(private = "file")
_fc6_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result) {
	if res.has_errors {
		for d in res.diags.items {
			fmt.printf("  unexpected fc6 diag: code=%v tag=%s exp=%q found=%q\n", d.code, d.tag, d.expected, d.found)
		}
	}
	testing.expectf(t, !res.has_errors, "expected 0 errors, got %d", len(res.diags.items))
}

@(private = "file")
_fc6_expect_code :: proc(t: ^testing.T, res: ^Check_Memory_Result, code: diag.Diag_Code) {
	for d in res.diags.items {
		if d.code == code {
			return
		}
	}
	testing.expectf(t, false, "expected diag code %v, got %d diags", code, len(res.diags.items))
}

// 1. Flow: false branch of type predicate / instanceof keeps `any` (never narrows `any` to `never`).
@(test)
test_fc6_flow_false_branch_preserves_any :: proc(t: ^testing.T) {
	res := _fc6_check(t, `
function isPlainObj(x: unknown): x is Record<string, unknown> { return typeof x === "object" && x !== null; }
function clone(o: any): any {
  if (isPlainObj(o)) return { ...o };
  if (Array.isArray(o)) return [...o];
  return o.toString();
}
void clone;
`)
	defer check_memory_result_destroy(&res)
	_fc6_expect_ok(t, &res)
}

// 2. Flow: nominal `instanceof` unwraps `.Reference` (`ZodType<any>`) instead of structural subtype-to-never.
@(test)
test_fc6_flow_instanceof_reference_nominal :: proc(t: ^testing.T) {
	res := _fc6_check(t, `
class Base<O> {
  _out!: O;
}
class SubA extends Base<undefined> {}
class SubB<T> extends Base<T> { unwrap(): T { return this._out; } }
class SubC<T> extends Base<T> { inner(): T { return this._out; } }

function inspect(x: Base<any>): number {
  if (x instanceof SubA) {
    return 1;
  } else if (x instanceof SubB) {
    x.unwrap();
    return 2;
  } else if (x instanceof SubC) {
    x.inner();
    return 3;
  }
  return 0;
}
void inspect;
`)
	defer check_memory_result_destroy(&res)
	_fc6_expect_ok(t, &res)
}

// 3. Flow: optional-chain root narrowing (`a?.b()`, `typeof a?.b === "undefined"`, `Array.isArray(a?.b)`).
@(test)
test_fc6_flow_optional_chain_narrowing :: proc(t: ^testing.T) {
	res := _fc6_check(t, `
function f(
  traits?: { has(k: string): boolean },
  opts?: { precision?: number },
  params?: { input?: unknown },
): number {
  if (traits?.has("ok")) {
    traits.has("next");
  }
  if (typeof opts?.precision !== "undefined") {
    const p: number = opts.precision;
    void p;
  }
  if (Array.isArray(params?.input)) {
    const len: number = params.input.length;
    return len;
  }
  return 0;
}
void f;
`)
	defer check_memory_result_destroy(&res)
	_fc6_expect_ok(t, &res)
}

// 4. Flow: `Array.isArray` on generic tuple-constrained type parameter + generic predicate instantiation.
@(test)
test_fc6_flow_array_is_array_generic_tp_and_generic_predicate :: proc(t: ^testing.T) {
	res := _fc6_check(t, `
function wrapTuple<T extends [number, ...number[]] | []>(items: T): T {
  if (!Array.isArray(items)) {
    throw new Error("bad");
  }
  return items;
}

type SyncRes<T> = { ok: true; value: T };
type AsyncRes<T> = Promise<SyncRes<T>>;
function isAsync<T>(x: SyncRes<T> | AsyncRes<T>): x is AsyncRes<T> {
  return x instanceof Promise;
}
function handle<Output>(r: SyncRes<Output> | AsyncRes<Output>): Promise<Output> | Output {
  if (isAsync(r)) {
    return r.then((v) => v.value);
  }
  return r.value;
}
void wrapTuple; void handle;
`)
	defer check_memory_result_destroy(&res)
	_fc6_expect_ok(t, &res)
}

// 5. Flow: fast-reject targets (Assignment_Expr, Super_Expr, Import_Meta), `this` across arrow,
// `Indexed_Access` narrowing, string enum discriminant, `[0]` on `string | undefined`,
// mutable field alias across `try/catch`, chained constant-indexed element access.
@(test)
test_fc6_flow_targets_this_arrow_enum_and_aliases :: proc(t: ^testing.T) {
	res := _fc6_check(t, `
// Assignment expression narrowing
function assignFlow(next: () => { done: boolean; value?: string }) {
  let o: { done: boolean; value?: string };
  if (!(o = next()).done && o.value) {
    const s: string = o.value;
    void s;
  }
}

// Super property narrowing
class Base { m?(): number { return 1; } }
class Der extends Base {
  run() {
    if (super.m) {
      const n: number = super.m();
      void n;
    }
  }
}

// Narrowed this captured inside arrow function
class Box {
  tag: "a" | "b" = "a";
  getA(this: { tag: "a"; a: number } | { tag: "b"; b: string }): () => number {
    if (this.tag === "a") {
      return () => this.a;
    }
    return () => 0;
  }
}

// Indexed_Access truthiness narrowing
function lookup<K extends string>(rec: Record<K, string | undefined>, k: K): string {
  if (rec[k]) {
    return rec[k];
  }
  return "";
}

// String enum discriminant equality narrowing
enum AnimalType { cat = "cat", dog = "dog" }
type Animal = { type: AnimalType.cat; meow: number } | { type: AnimalType.dog; bark: string };
function sound(a: Animal): number | string {
  if (a.type === AnimalType.cat) {
    return a.meow;
  }
  return a.bark;
}

// [0] on string | undefined must NOT narrow string to never!
function trimSlash(sub: string | undefined): string | undefined {
  return sub?.[0] === "/" ? sub.slice(1) : sub;
}

// Mutable field alias across try/catch must NOT falsely narrow this.#db.inTransaction to true!
class Driver {
  #db = { inTransaction: false as boolean };
  exec() {
    const before = this.#db.inTransaction;
    try {
      this.#db.inTransaction = false;
    } catch {
      if (before && this.#db.inTransaction === false) {
        return;
      }
    }
  }
}

// Chained constant-indexed element access narrowing
const KEY = "__stash";
function stashAccess(node: { [KEY]: [number, number, string[] | undefined] }) {
  node[KEY][2] = node[KEY][2] || [];
  const arr: string[] = node[KEY][2];
  void arr;
}

// Type predicate isFunction excludes non-callable { [key: string]: any } index-signature objects
function isFn(x: unknown): x is Function { return typeof x === "function"; }
function callIfFn(arg: { [key: string]: any } | ((x: number) => string)): string | { [key: string]: any } {
  return isFn(arg) ? arg(1) : arg;
}

void assignFlow; void Der; void Box; void lookup; void sound; void trimSlash; void Driver; void stashAccess; void callIfFn;
`)
	defer check_memory_result_destroy(&res)
	_fc6_expect_ok(t, &res)
}

// 6. Evolving `any` locals (`let x;` and `let x = undefined;`).
@(test)
test_fc6_evolving_any_locals :: proc(t: ^testing.T) {
	res := _fc6_check(t, `
function f(flag: boolean, tags: [string, number][]): string {
  let insertTags;
  if (flag) {
    insertTags = tags.map(([tag]) => tag);
  } else {
    insertTags = tags.map(([tag]) => tag);
  }
  let out = "";
  insertTags.forEach((tag) => {
    out += tag.toUpperCase();
  });
  const lazyJoin = () => insertTags.join("");
  void lazyJoin;

  let userPass = undefined;
  try {
    userPass = /a/.exec(out);
  } catch {}
  if (!userPass) {
    return out;
  }
  const s: string = userPass[0];
  return s;
}
void f;
`)
	defer check_memory_result_destroy(&res)
	_fc6_expect_ok(t, &res)
}

// 7. Expando functions, default-init params stripping `undefined`, `async` PromiseLike context,
// iterable `.Conditional`/`.Mapped` + generic `T[number]`, always-throwing arrow -> `never`,
// polymorphic `this` on `.Intersection` & `.Type_Parameter`, and `object.toString()`.
@(test)
test_fc6_stmt_and_symbols_parity :: proc(t: ^testing.T) {
	res := _fc6_check(t, `
// RC-6: Expando function
interface Parser {
  (x: unknown): number;
  schema: string;
}
function makeParser(schema: string): Parser {
  const fn: Parser = (x: unknown) => (x ? 1 : 0);
  fn.schema = schema;
  return fn;
}

// RC-8: Default-init param strips undefined inside body
function joinItems(xs: string[] | undefined = []): string {
  return xs.map((s) => s).join(",");
}

// RC-7: async return contextual type R | PromiseLike<R>
async function destroy(): Promise<void> {
  return new Promise((resolve) => {
    resolve(undefined);
  });
}

// RC-10 + RC-8: Iterable .Conditional, .Mapped, and generic T[number]
function iterCond<T extends boolean>(xs: T extends true ? string[] : number[]) {
  for (const x of xs) {
    void x;
  }
}
function iterGenericTuple<T extends [string, ...string[]]>(xs: T): T[number][] {
  const out: T[number][] = [];
  for (const item of xs) {
    out.push(item);
  }
  return out;
}

// Always-throwing arrow infers never
const failArrow = () => { throw new Error("boom"); };
const neverVal: () => never = failArrow;

// Polymorphic this on .Intersection and constrained .Type_Parameter
interface Thing1 { a: number; self(): this; }
interface Thing2 { b: string; }
function interThis(t: Thing1 & Thing2): Thing1 & Thing2 {
  return t.self();
}
class BaseSelf {
  self() { return this; }
}
function tpThis<T extends BaseSelf>(x: T) {
  function inner<U extends T>(u: U): U {
    return u.self();
  }
  const r: T = x.self();
  void inner; void r;
}

// object inherits Object.prototype
function objToStr(o: object): string {
  return o.toString();
}

// Ambient declare class private field exempted from TS7008
declare class AmbientCls {
  private hidden;
}

// Generator union return contextual type
function* genUnion(): Generator<number, string> | AsyncGenerator<number, string> {
  yield 1;
  return "done";
}

// Destructuring Assignment_Pattern contextual initializer
interface Show { show?: (v: number) => string; }
function ctxBind({ show = (v) => v.toFixed() }: Show) {
  void show;
}

void makeParser; void joinItems; void destroy; void iterCond; void iterGenericTuple;
void neverVal; void interThis; void tpThis; void objToStr; void genUnion; void ctxBind;
`)
	defer check_memory_result_destroy(&res)
	_fc6_expect_ok(t, &res)
}

// 8. Negative spec checks: destructuring void/private/null-rest, widening tuple TS7031,
// export non-local TS2661, import= non-namespace/conflict, top-level await in CJS TS1309,
// ES class decorator 3+ params TS1238, with { ... } ImportAttributes TS2322,
// top-level await using target TS2854, always-truthy if ([]) TS2872, switch excess prop TS2353.
@(test)
test_fc6_negative_spec_checks :: proc(t: ^testing.T) {
	// 8a. Destructuring `void` under strictNullChecks -> DIAG_T_POSSIBLY_NULLISH
	{
		res := _fc6_check(t, `declare const v: void; const {} = v;`)
		defer check_memory_result_destroy(&res)
		_fc6_expect_code(t, &res, diag.DIAG_T_POSSIBLY_NULLISH)
	}
	// 8b. Destructuring private/protected member -> DIAG_T_ACCESSIBILITY
	{
		res := _fc6_check(t, `class C { private a = 1; } function f({ a }: C) { void a; }`)
		defer check_memory_result_destroy(&res)
		_fc6_expect_code(t, &res, diag.DIAG_T_ACCESSIBILITY)
	}
	// 8c. Rest element with `null` initializer under `!strictNullChecks` -> DIAG_T_NOT_ITERABLE
	{
		res := _fc6_check(t, `function foo([...r] = null) { void r; }`, false)
		defer check_memory_result_destroy(&res)
		_fc6_expect_code(t, &res, diag.DIAG_T_NOT_ITERABLE)
	}
	// 8d. Widening tuple destructuring (`noImplicitAny && !strictNullChecks`) -> DIAG_T_IMPLICIT_ANY
	{
		opts := tsconfig.default_compiler_options()
		opts.strict = false
		opts.strict_null_checks = false
		opts.no_implicit_any = true
		files := [1]program.Memory_File{{path = "/w5.ts", content = `var [a, b] = [undefined, null]; void a; void b;`}}
		roots := [1]string{"/w5.ts"}
		cfg := program.default_load_config()
	cfg.options = opts
	res := check_memory_files(files[:], roots[:], cfg)
		defer check_memory_result_destroy(&res)
		_fc6_expect_code(t, &res, diag.DIAG_T_IMPLICIT_ANY)
	}
	// 8e. `export { string }` -> DIAG_T_INVALID_IMPORT_EXPORT (TS2661)
	{
		res := _fc6_check(t, `export { string };`)
		defer check_memory_result_destroy(&res)
		_fc6_expect_code(t, &res, diag.DIAG_T_INVALID_IMPORT_EXPORT)
	}
	// 8f. `import v = V` on non-namespace -> DIAG_T_CANNOT_FIND_NAMESPACE
	{
		res := _fc6_check(t, `var V = 12; import v = V; void v;`)
		defer check_memory_result_destroy(&res)
		_fc6_expect_code(t, &res, diag.DIAG_T_CANNOT_FIND_NAMESPACE)
	}
	// 8g. `import Y = X.Y; var Y = 12;` conflict -> DIAG_T_DUPLICATE_IDENTIFIER
	{
		res := _fc6_check(t, `namespace X { export namespace Y { export const a = 1; } } namespace Z { import Y = X.Y; var Y = 12; void Y; }`)
		defer check_memory_result_destroy(&res)
		_fc6_expect_code(t, &res, diag.DIAG_T_DUPLICATE_IDENTIFIER)
	}
	// 8h. Top-level `await` in CommonJS -> DIAG_T_INVALID_IMPORT_EXPORT (TS1309)
	{
		opts := tsconfig.default_compiler_options()
		opts.module = .CommonJS
		files := [1]program.Memory_File{{path = "/cjs.ts", content = `const x = await 1; export { x };`}}
		roots := [1]string{"/cjs.ts"}
		cfg := program.default_load_config()
	cfg.options = opts
	res := check_memory_files(files[:], roots[:], cfg)
		defer check_memory_result_destroy(&res)
		_fc6_expect_code(t, &res, diag.DIAG_T_INVALID_IMPORT_EXPORT)
	}
	// 8i. ES class decorator with 3 required params -> DIAG_T_ARG_COUNT_MISMATCH (TS1238)
	{
		res := _fc6_check(t, `@((a: any, b: any, c: any) => {}) class C1 {} void C1;`)
		defer check_memory_result_destroy(&res)
		_fc6_expect_code(t, &res, diag.DIAG_T_ARG_COUNT_MISMATCH)
	}
	// 8j. `with { type: "not-json" }` against global `ImportAttributes` -> DIAG_T_TYPE_NOT_ASSIGNABLE (TS2322)
	{
		opts := tsconfig.default_compiler_options()
		opts.module = .ESNext
		files := [2]program.Memory_File{
			{path = "/a.ts", content = `export default {};`},
			{
				path = "/b.ts",
				content = `
declare global { interface ImportAttributes { type: "json"; } }
import * as ns from "./a" with { type: "not-json" };
void ns;
`,
			},
		}
		roots := [2]string{"/a.ts", "/b.ts"}
		cfg := program.default_load_config()
	cfg.options = opts
	res := check_memory_files(files[:], roots[:], cfg)
		defer check_memory_result_destroy(&res)
		_fc6_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
	// 8k. Top-level `await using` with target < es2017 -> DIAG_T_INVALID_IMPORT_EXPORT (TS2854)
	{
		opts := tsconfig.default_compiler_options()
		opts.target = .ES2015
		opts.module = .ESNext
		files := [1]program.Memory_File{{path = "/au.ts", content = `await using d = { async [Symbol.asyncDispose]() {} }; export {};`}}
		roots := [1]string{"/au.ts"}
		cfg := program.default_load_config()
	cfg.options = opts
	res := check_memory_files(files[:], roots[:], cfg)
		defer check_memory_result_destroy(&res)
		_fc6_expect_code(t, &res, diag.DIAG_T_INVALID_IMPORT_EXPORT)
	}
	// 8l. Always-truthy `if ([]) {}` -> DIAG_T_INVALID_OPERATOR (TS2872)
	{
		res := _fc6_check(t, `if ([]) {}`)
		defer check_memory_result_destroy(&res)
		_fc6_expect_code(t, &res, diag.DIAG_T_INVALID_OPERATOR)
	}
	// 8m. Switch case fresh object literal excess property -> DIAG_T_EXCESS_PROPERTY (TS2353)
	{
		res := _fc6_check(t, `class C { id = 1; } switch (new C()) { case { id: 12, name: "" }: break; }`)
		defer check_memory_result_destroy(&res)
		_fc6_expect_code(t, &res, diag.DIAG_T_EXCESS_PROPERTY)
	}
	// 8n. `globalThis` excludes top-level `let` -> DIAG_T_PROPERTY_NOT_EXIST
	{
		res := _fc6_check(t, `let z = 3; void globalThis.z;`)
		defer check_memory_result_destroy(&res)
		_fc6_expect_code(t, &res, diag.DIAG_T_PROPERTY_NOT_EXIST)
	}
	// 8o. Annotated destructuring default mismatch -> DIAG_T_TYPE_NOT_ASSIGNABLE
	{
		res := _fc6_check(t, `interface StringUnion { prop: "foo" | "bar"; } function h({ prop = "baz" }: StringUnion) { void prop; }`)
		defer check_memory_result_destroy(&res)
		_fc6_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}

// 9. Round-2 D1..D10 parity tests (overloaded predicate arg validation, polymorphic `this` in
// generic method constraints, non-strict union property lookup, interpolated template literal
// switch discriminants, function declaration expando props, destructuring assignment flow order,
// structural iterator TS2490/TS2767, UMD `export as namespace`, mixin accessor TS2611 & circular
// mixin base, self-recursive arrow class fields, overload-vs-impl bivariance).
@(test)
test_r2d_stmt_flow_symbols_parity :: proc(t: ^testing.T) {
	// D1: Overloaded `.every` with plain boolean callback MUST NOT narrow array to `never`!
	{
		res := _fc6_check(t, `
function isOk(x: { flag: boolean }): boolean { return x.flag; }
function process(items: { flag: boolean; name: string }[]): string[] {
  if (items.every(isOk)) {
    return items.map((it) => it.name);
  }
  if (items.every((it) => it.flag)) {
    return [];
  }
  return items.map((it) => it.name);
}
void process;
`)
		defer check_memory_result_destroy(&res)
		_fc6_expect_ok(t, &res)
	}

	// D2: Polymorphic `this` in generic method type-parameter constraint (`<TProp extends this>`)
	{
		res := _fc6_check(t, `
declare class Base {
  check<TProp extends this>(prop: TProp): boolean;
}
class Test extends Base {
  m() {
    this.check(this);
  }
}
void Test;
`, false)
		defer check_memory_result_destroy(&res)
		_fc6_expect_ok(t, &res)
	}

	// D3: Non-strict property lookup skips null/undefined union members
	{
		res := _fc6_check(t, `
let mappedObject: { [K in "foo"]: null | { x: string } } = { foo: { x: "hello" } };
declare function foo<T>(x: T): null | T;
function bar<K extends "foo">(key: K) {
  const element = foo(mappedObject[key]);
  if (element == null) return;
  const x: string = element.x;
  void x;
}
void bar;
`, false)
		defer check_memory_result_destroy(&res)
		_fc6_expect_ok(t, &res)
	}

	// D4: Interpolated template literals in switch discriminant narrowing
	{
		res := _fc6_check(t, `
enum AnimalType { cat = "cat", dog = "dog" }
type Animal = { type: ` + "`${AnimalType.cat}`" + `; meow: string } | { type: ` + "`${AnimalType.dog}`" + `; bark: string };
function check(p: never): never { throw new Error(String(p)); }
function act(animal: Animal): string {
  switch (animal.type) {
    case ` + "`${AnimalType.cat}`" + `: return animal.meow;
    case ` + "`${AnimalType.dog}`" + `: return animal.bark;
    default: return check(animal);
  }
}
void act;
`)
		defer check_memory_result_destroy(&res)
		_fc6_expect_ok(t, &res)
	}

	// D5: Expando properties on Function_Node declarations (`new.target.marked`)
	{
		res := _fc6_check(t, `
function wantTrue(x: true) { void x; }
function f() {
  if (new.target.marked === true) {
    wantTrue(new.target.marked);
  }
}
f.marked = true;
void f;
`)
		defer check_memory_result_destroy(&res)
		_fc6_expect_ok(t, &res)
	}

	// D6: Destructuring assignment pattern narrowing & evaluation order
	{
		res := _fc6_check(t, `
{
  let a: 0 | 1 = 0;
  let b: 0 | 1 | 9;
  [{ [(a = 1)]: b } = [9, a] as const] = [];
  const bb: 0 = b;
  void bb;
}
{
  let a: 0 | 1 = 1;
  let b: 0 | 1 | 9;
  [{ [a]: b } = [9, a = 0] as const] = [];
  const bb: 9 = b;
  void bb;
}
{
  let a: 0 | 1 = 0;
  let b: 0 | 1 | 8 | 9;
  [{ [(a = 1)]: b } = [9, a] as const] = [[9, 8] as const];
  const bb: 0 | 8 = b;
  void bb;
}
{
  let a: 0 | 1 = 1;
  let b: 0 | 1 | 8 | 9;
  [{ [a]: b } = [a = 0, 9] as const] = [[8, 9] as const];
  const bb: 0 | 8 = b;
  void bb;
}
`)
		defer check_memory_result_destroy(&res)
		_fc6_expect_ok(t, &res)
	}

	// D7: Structural iterator TS2490 (missing `value`) & TS2767 (non-callable `return`)
	{
		res := _fc6_check(t, `
class BadNext {
  next() { return ""; }
  [Symbol.iterator]() { return this; }
}
for (const v of new BadNext()) { void v; }
`)
		defer check_memory_result_destroy(&res)
		_fc6_expect_code(t, &res, diag.DIAG_T_NOT_ITERABLE)
	}
	{
		res := _fc6_check(t, `
class BadReturn {
  next() { return { done: false, value: "" }; }
  return = 0;
  [Symbol.iterator]() { return this; }
}
for (const v of new BadReturn()) { void v; }
`)
		defer check_memory_result_destroy(&res)
		_fc6_expect_code(t, &res, diag.DIAG_T_NOT_ITERABLE)
	}

	// D8: UMD `export as namespace` validation (non-.d.ts, script .d.ts, nested in ambient module)
	{
		res := _fc6_check(t, `export var v = 1; export as namespace ImplBad;`)
		defer check_memory_result_destroy(&res)
		_fc6_expect_code(t, &res, diag.DIAG_T_INVALID_IMPORT_EXPORT)
	}
	{
		opts := tsconfig.default_compiler_options()
		opts.skip_lib_check = false
		files := [1]program.Memory_File{{path = "/script.d.ts", content = `export as namespace ScriptBad;`}}
		roots := [1]string{"/script.d.ts"}
		cfg := program.default_load_config()
		cfg.options = opts
		res := check_memory_files(files[:], roots[:], cfg)
		defer check_memory_result_destroy(&res)
		_fc6_expect_code(t, &res, diag.DIAG_T_INVALID_IMPORT_EXPORT)
	}
	{
		opts := tsconfig.default_compiler_options()
		opts.skip_lib_check = false
		files := [1]program.Memory_File{{path = "/amb.d.ts", content = `declare module "Foo" { export as namespace AmbBad; }`}}
		roots := [1]string{"/amb.d.ts"}
		cfg := program.default_load_config()
		cfg.options = opts
		res := check_memory_files(files[:], roots[:], cfg)
		defer check_memory_result_destroy(&res)
		_fc6_expect_code(t, &res, diag.DIAG_T_INVALID_IMPORT_EXPORT)
	}

	// D9a: Mixin accessor override TS2611 (mismatched get+set -> error; matching get+get / accessor+accessor -> ok)
	{
		res := _fc6_check(t, `
function mixin<T extends { new (...args: any[]): {} }>(superclass: T) {
  return class extends superclass {
    get name() { return ""; }
  };
}
class BaseClass {
  set name(v: string) { void v; }
}
class MyClass extends mixin(BaseClass) {
  get name() { return ""; }
}
void MyClass;
`)
		defer check_memory_result_destroy(&res)
		_fc6_expect_code(t, &res, diag.DIAG_T_CLASS_IMPLEMENTS)
	}
	{
		res := _fc6_check(t, `
function mixinGet<T extends { new (...args: any[]): {} }>(superclass: T) {
  return class extends superclass {
    get name() { return ""; }
    accessor tag = "";
  };
}
class BaseGet {
  get name() { return ""; }
  accessor tag = "";
}
class SubGet extends mixinGet(BaseGet) {
  get name() { return ""; }
  accessor tag = "";
}
void SubGet;
`)
		defer check_memory_result_destroy(&res)
		_fc6_expect_ok(t, &res)
	}

	// D9b: Circular mixin base depending on self emits TS2345 (no crash)
	{
		res := _fc6_check(t, `
declare class Document<Parent> {}
declare class BaseItem extends Document<typeof Item> {}
declare function ClientDocumentMixin<BaseClass extends new (...args: any[]) => any>(Base: BaseClass): any;
declare class Item extends ClientDocumentMixin(BaseItem) {}
export {};
`)
		defer check_memory_result_destroy(&res)
		_fc6_expect_code(t, &res, diag.DIAG_T_ARG_NOT_ASSIGNABLE)
	}

	// D10a: Self-recursive class arrow field with explicit param/return annotations
	{
		res := _fc6_check(t, `
interface BodyMap { text: string; bytes: Uint8Array; }
class Req {
  #cached = <K extends keyof BodyMap>(key: K): Promise<BodyMap[K]> => {
    if (key === "text") {
      return this.#cached("bytes").then((buf) => String(buf.byteLength)) as Promise<BodyMap[K]>;
    }
    return Promise.resolve(new Uint8Array()) as Promise<BodyMap[K]>;
  };
  read() { return this.#cached("text"); }
}
void Req;
`)
		defer check_memory_result_destroy(&res)
		_fc6_expect_ok(t, &res)
	}

	// D10b: Overload-vs-impl bivariant parameter compatibility (`ReadonlyArray` vs `Array`)
	{
		res := _fc6_check(t, `
function wrap<const In extends ReadonlyArray<number>>(params: { input: In }): number;
function wrap(params?: { input?: Array<number> }): number {
  return params?.input?.length ?? 0;
}
void wrap;
`)
		defer check_memory_result_destroy(&res)
		_fc6_expect_ok(t, &res)
	}
}

@(test)
test_r3b_official_ts_flow_and_for_of_fixes :: proc(t: ^testing.T) {
	// FN 1 (`typeGuardsWithInstanceOf.ts:8`): `I & RegExp` reduces to real `never` (not silent never),
	// so `result.global` emits TS2339 (`property_not_exist` on `never`).
	{
		res := _fc6_check(t, `
interface I { global: string; }
declare var result: I;
declare var result2: I;
if (!(result instanceof RegExp)) {
  result = result2;
} else if (!result.global) {
}
`)
		defer check_memory_result_destroy(&res)
		_fc6_expect_code(t, &res, diag.DIAG_T_PROPERTY_NOT_EXIST)
	}

	// Intersection of optional property with `undefined` (`intersectionOfUnionNarrowing.ts`):
	// `({ a?: { aProp: string } } & { a: undefined }).a` must be `undefined` (not `never`)!
	{
		res := _fc6_check(t, `
interface X {
  a?: { aProp: string };
  b?: { bProp: string };
}
type AorB = { a: object; b: undefined } | { a: undefined; b: object };
declare const q: X & AorB;
if (q.a !== undefined) {
  const s: string = q.a.aProp;
  void s;
} else {
  const s: string = q.b.bProp;
  void s;
}
`)
		defer check_memory_result_destroy(&res)
		_fc6_expect_ok(t, &res)
	}

	// FN 2 (`ES5For-of31.ts:3`): direct `[]` on `for-of` RHS under `!strictNullChecks` has
	// element type `undefined` (not `any`), so destructuring `{ a: b = 1, b: a = "" }` emits TS2339,
	// while `for (var x of [])` and `var arr = []; for ({ a: b = 1 } of arr)` stay valid.
	{
		cfg := program.DEFAULT_LOAD_CONFIG
		cfg.options = tsconfig.Compiler_Options{
			strict             = false,
			strict_null_checks = false,
			no_implicit_any    = false,
			present            = {.Strict, .Strict_Null_Checks, .No_Implicit_Any},
		}
		files_err := [1]program.Memory_File{{path = "/fc6_forof_err.ts", content = `
var a: string, b: number;
for ({ a: b = 1, b: a = "" } of []) {
  void a;
  void b;
}
`}}
		roots_err := [1]string{"/fc6_forof_err.ts"}
		res_err := check_memory_files(files_err[:], roots_err[:], cfg)
		defer check_memory_result_destroy(&res_err)
		_fc6_expect_code(t, &res_err, diag.DIAG_T_PROPERTY_NOT_EXIST)

		files_ok := [1]program.Memory_File{{path = "/fc6_forof_ok.ts", content = `
var a: string, b: number;
var arr = [];
for ({ a: b = 1, b: a = "" } of arr) {
  void a;
  void b;
}
for (var x of []) {
  var n: number = x;
  void n;
}
`}}
		roots_ok := [1]string{"/fc6_forof_ok.ts"}
		res_ok := check_memory_files(files_ok[:], roots_ok[:], cfg)
		defer check_memory_result_destroy(&res_ok)
		_fc6_expect_ok(t, &res_ok)
	}
}

@(test)
test_bh_b_stmt_flow_symbols_structural_fixes :: proc(t: ^testing.T) {
	// 1. Expando properties on unannotated `const fn = function/arrow`, across non-interfering
	//    sibling statements, and pre-attached for self-references inside `fn`'s own body.
	{
		res := _fc6_check(t, `
interface Cache { has(k: string): boolean; get(k: string): number; set(k: string, v: number): this; }
interface MemoFn { (x: string): number; cache: Cache; }

function makeMemo(fn: (x: string) => number, mkCache: () => Cache): MemoFn {
  const memoized = function (x: string) {
    const cache = memoized.cache;
    if (cache.has(x)) return cache.get(x);
    const v = fn(x);
    memoized.cache = cache.set(x, v) || cache;
    return v;
  };
  const c = mkCache();
  memoized.cache = c;
  return memoized;
}
void makeMemo;
`)
		defer check_memory_result_destroy(&res)
		_fc6_expect_ok(t, &res)
	}

	// 2. Single-intersection `interface extends WithRequired<Base, 'key'>` has no conflict,
	//    while two distinct conflicting heritage clauses still emit `interface_base_conflict`.
	{
		res := _fc6_check(t, `
interface BaseOpts<K> { key?: K; retries?: number; }
type WithRequired<T, K extends keyof T> = T & { [_ in K]: {} };
interface SubOpts<K = readonly unknown[]> extends WithRequired<BaseOpts<K>, "key"> {
  enabled?: boolean;
}
declare const s: SubOpts;
void s;
`)
		defer check_memory_result_destroy(&res)
		_fc6_expect_ok(t, &res)

		bad := _fc6_check(t, `
interface A { x: string; }
interface B { x: number; }
interface C extends A, B {}
declare const c: C;
void c;
`)
		defer check_memory_result_destroy(&bad)
		_fc6_expect_code(t, &bad, diag.DIAG_T_CLASS_IMPLEMENTS)
	}

	// 3. `for..in` key on generic `T` is `Extract<keyof T, string>` (assignable to `string` AND indexable on `T`),
	//    plus `implicit_this` during return-type inference for unannotated fn exprs with `this: unknown`.
	{
		res := _fc6_check(t, `
function forInGeneric<T>(obj: T | null | undefined, cb: (v: T[keyof T], k: string) => void) {
  if (obj == null) return obj;
  for (const key in obj) {
    cb(obj[key], key);
  }
  return obj;
}

function makeCurry(args: any[], thisArg?: unknown) {
  if (args.length > 2) return args;
  const next = function (this: unknown, arg: any) {
    return makeCurry([...args, arg], this);
  };
  return next;
}
void [forInGeneric, makeCurry];
`)
		defer check_memory_result_destroy(&res)
		_fc6_expect_ok(t, &res)
	}

	// 4. Flow: `object` not excluded by `x is Record<PropertyKey, any>`; `Array.isArray` on `readonly T[]`;
	//    `this[SYM] = ...` definite assignment; optional-chain narrowing (`a?.b === 'none'` & `a?.b === nonNullish`);
	//    8-case exhaustive `switch (typeof x)`, `!(obj === null || typeof obj !== 'object')`, and closure `let`.
	{
		res := _fc6_check(t, `
declare function isPlainObj(v: unknown): v is Record<PropertyKey, any>;
declare function isDate(v: unknown): v is Date;
function serializeObj(v: object): string {
  if (isPlainObj(v)) return "{}";
  if (isDate(v)) return v.toISOString();
  return v.toString();
}

function arrReadonly(x: readonly number[]): number[] {
  if (Array.isArray(x)) {
    return x;
  } else {
    // @ts-expect-error
    const bad: number[] = x;
    return bad;
  }
}

const SYM: unique symbol = Symbol("state");
class Box {
  [SYM]: { ok: boolean };
  constructor() {
    this[SYM] = { ok: true };
  }
}

function optChainEq(
  filters?: { refetchType?: "active" | "all" | "none" },
  prev?: { err: unknown; ts: number },
  selErr?: string | null,
): "active" | "all" | number {
  if (filters?.refetchType === "none") return "active";
  const t: "active" | "all" = filters?.refetchType ?? "active";
  let err: string | null = null;
  if (selErr) {
    err = selErr;
    return prev?.err === err ? prev.ts : 0;
  }
  return t;
}

function exhaustiveTypeof(v: unknown): string {
  switch (typeof v) {
    case "string": return v;
    case "number": return String(v);
    case "bigint": return String(v);
    case "boolean": return String(v);
    case "symbol": return String(v);
    case "undefined": return "undefined";
    case "object": return "object";
    case "function": return "function";
  }
}

function deepFreezeObj<T>(obj: T): T {
  if (obj === null || typeof obj !== "object") return obj;
  Object.keys(obj);
  return obj;
}

function closureLet(items: Array<number[]>, fn?: ((...xs: number[]) => number) | number): number[] {
  let iteratee: ((...xs: number[]) => number) | number | undefined = fn;
  if (typeof iteratee !== "function") {
    iteratee = undefined;
  }
  if (iteratee == null) return [];
  return items.map(g => iteratee(...g));
}

void [serializeObj, arrReadonly, Box, optChainEq, exhaustiveTypeof, deepFreezeObj, closureLet];
`)
		defer check_memory_result_destroy(&res)
		_fc6_expect_ok(t, &res)
	}
}

@(test)
test_bh_implements_alias_and_intersection_extends :: proc(t: ^testing.T) {
	// 1. Class `implements Omit<Provider, 'name'>` instantiates generic type alias cleanly.
	{
		res := _fc6_check(t, `
interface Provider<T = number> {
  name: string;
  set(fn: () => void, ms: number): T;
  clear(id: T): void;
}
class Impl implements Omit<Provider, "name"> {
  set(_fn: () => void, _ms: number): number { return 1; }
  clear(_id: number): void {}
}
void Impl;
`)
		defer check_memory_result_destroy(&res)
		_fc6_expect_ok(t, &res)
	}

	// 2. Interface extending `WithRequired<Opts, 'key'>` intersects inherited props & clears optionality.
	{
		res := _fc6_check(t, `
type WithReq<T, K extends keyof T> = T & { [P in K]: {} };
interface Opts<TKey extends readonly unknown[] = readonly unknown[]> {
  key?: TKey;
  hash?: string;
}
interface SubOpts<TKey extends readonly unknown[] = readonly unknown[]> extends WithReq<Opts<TKey>, "key"> {
  extra?: boolean;
}
function useKey(k: readonly unknown[]) { void k; }
function check<K extends readonly unknown[]>(o: SubOpts<K>) {
  useKey(o.key);
}
void check;
`)
		defer check_memory_result_destroy(&res)
		_fc6_expect_ok(t, &res)
	}
}
