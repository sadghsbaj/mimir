package checker

import "core:fmt"
import "core:mem"
import "core:testing"
import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import "mimir:parser"
import "mimir:source"
import sp "mimir:span"
import "mimir:syntax"
import program "mimir_check:program"

@(private = "file")
_lazy_expect_diags_equal :: proc(t: ^testing.T, a, b: ^diag.Diag_Bag, label: string) {
	testing.expectf(t, len(a.items) == len(b.items), "[%s] diag count mismatch: %d vs %d", label, len(a.items), len(b.items))
	n := min(len(a.items), len(b.items))
	for i in 0 ..< n {
		da := a.items[i]
		db := b.items[i]
		testing.expectf(t, da.source_id == db.source_id, "[%s] diag[%d] source_id mismatch", label, i)
		testing.expectf(t, da.span == db.span, "[%s] diag[%d] span mismatch", label, i)
		testing.expectf(t, da.code == db.code, "[%s] diag[%d] code mismatch: %v vs %v", label, i, da.code, db.code)
		testing.expectf(t, da.tag == db.tag, "[%s] diag[%d] tag mismatch: %q vs %q", label, i, da.tag, db.tag)
	}
}

@(test)
test_lazy_lib_parser_skip_and_materialize_edge_cases :: proc(t: ^testing.T) {
	dts_src := `
interface Empty {}
interface OnlyComment { /* } still comment { */ }
interface Tricky<T> {
	// comment with unbalanced } {
	/* block comment with } and "{" */
	strProp: "hello } world";
	sqProp: 'single } quote \' still }';
	tmplProp: ` + "`prefix ${string} } suffix`" + `;
	nested: { a: number; b: { c: T } };
	map<U>(cb: (v: T) => U): U[];
}
declare var TrickyCtor: {
	prototype: Tricky<any>;
	new <T>(value: T): Tricky<T>;
};
type AliasWithLiteral<T> = { value: T };
`
	a: arena.Arena
	testing.expect_value(t, arena.init(&a, arena.Arena_Options{mode = .Growing_VM, reserve_size = 256 * mem.Kilobyte}), nil)
	defer arena.destroy(&a)

	// 1. `.d.ts` with `lazy_dts_bodies = true`: non-empty interfaces and `declare var` type literals are lazy;
	//    empty interfaces, comment-only interfaces, and `type` alias literals are eager.
	sf_dts, sf_err := source.from_string(sp.Source_Id(1), "test.d.ts", dts_src, source.descriptor_dts(.Script))
	testing.expect_value(t, sf_err, nil)

	res := parser.parse(&a, &sf_dts, nil, parser.Parse_Options{
		skip_module_record = true,
		lazy_dts_bodies    = true,
	})
	testing.expect(t, !res.has_errors && res.program != nil)
	testing.expect_value(t, len(res.program.body), 5)

	empty_iface := res.program.body[0].(^ast.Ts_Interface_Declaration)
	testing.expect(t, empty_iface.body != nil && !empty_iface.body.lazy && len(empty_iface.body.body) == 0)

	comment_iface := res.program.body[1].(^ast.Ts_Interface_Declaration)
	testing.expect(t, comment_iface.body != nil && !comment_iface.body.lazy && len(comment_iface.body.body) == 0)

	tricky_iface := res.program.body[2].(^ast.Ts_Interface_Declaration)
	testing.expect(t, tricky_iface.body != nil && tricky_iface.body.lazy && len(tricky_iface.body.body) == 0)
	testing.expect(t, tricky_iface.body.span.end > tricky_iface.body.span.start)

	tricky_var := res.program.body[3].(^ast.Variable_Declaration)
	testing.expect_value(t, len(tricky_var.declarations), 1)
	tricky_tl, is_tl := tricky_var.declarations[0].type_annotation.(^ast.Ts_Type_Literal)
	testing.expect(t, is_tl && tricky_tl != nil && tricky_tl.lazy && len(tricky_tl.members) == 0)

	alias_decl := res.program.body[4].(^ast.Ts_Type_Alias_Declaration)
	alias_tl, is_alias_tl := alias_decl.type_annotation.(^ast.Ts_Type_Literal)
	testing.expect(t, is_alias_tl && alias_tl != nil && !alias_tl.lazy && len(alias_tl.members) == 1)

	// Materialize `Tricky` body into `a` and verify every node gets `NODE_ID_NONE` + exact member count.
	members, mat_err := parser.parse_lazy_ts_signatures(&a, &sf_dts, tricky_iface.body.span)
	testing.expect(t, !mat_err)
	testing.expect_value(t, len(members), 5)
	p0, p0_ok := members[0].(^ast.Ts_Property_Signature)
	testing.expect(t, p0_ok && p0 != nil && p0.id == syntax.NODE_ID_NONE)
	m4, m4_ok := members[4].(^ast.Ts_Method_Signature)
	testing.expect(t, m4_ok && m4 != nil && m4.id == syntax.NODE_ID_NONE)

	// Materialize `TrickyCtor` type literal body.
	ctor_members, ctor_err := parser.parse_lazy_ts_signatures(&a, &sf_dts, tricky_tl.span)
	testing.expect(t, !ctor_err)
	testing.expect_value(t, len(ctor_members), 2)

	// 2. Non-`.d.ts` `.ts` files MUST NEVER skip interface bodies even if `lazy_dts_bodies = true`.
	sf_ts, sf_ts_err := source.from_string(sp.Source_Id(2), "user.ts", "interface Regular { a: number; b: string; }", source.descriptor_ts(.Module))
	testing.expect_value(t, sf_ts_err, nil)
	res_ts := parser.parse(&a, &sf_ts, nil, parser.Parse_Options{
		skip_module_record = true,
		lazy_dts_bodies    = true,
	})
	testing.expect(t, !res_ts.has_errors && res_ts.program != nil)
	reg_iface := res_ts.program.body[0].(^ast.Ts_Interface_Declaration)
	testing.expect(t, reg_iface.body != nil && !reg_iface.body.lazy && len(reg_iface.body.body) == 2)
}

@(test)
test_lazy_lib_merged_interfaces_dom_es_and_namespaces :: proc(t: ^testing.T) {
	files := [1]program.Memory_File{
		{
			path = "/app/main.ts",
			content = `
// 1. Merged Array across es5 + es2015 + es2019 + es2023
const nums: number[] = [1, 2, 3];
const mapped: string[] = nums.map((x) => x.toFixed(1));
const rev: string[] = mapped.toReversed();
const flat: number[] = [[1], [2]].flat();
const badRev: number[] = mapped.toReversed(); // intentional T3131

// 2. Merged Promise across es5 + es2015 + es2018 + es2020 (including mapped return types!)
async function testPromise(): Promise<number> {
	const p = Promise.resolve(42).then((n) => n + 1).finally(() => {});
	const [a, b] = await Promise.all([Promise.resolve(1), Promise.resolve("ok")] as const);
	const len: number = a + b.length;
	const settled = await Promise.allSettled([p]);
	const s0 = settled[0].status;
	const checkStatus: "fulfilled" | "rejected" = s0;
	void checkStatus;
	return len;
}

// 3. Merged Error (es5 + es2022.error cause)
const err = new Error("boom", { cause: 123 });
const msg: string = err.message;
const cause: unknown = err.cause;
void msg; void cause;

// 4. Merged Window + Document + lazy declare var constructors (AbortController, URL, EventTarget)
const ac = new AbortController();
const aborted: boolean = ac.signal.aborted;
const u = new URL("https://example.com/path");
const host: string = u.hostname;
const badHost: number = u.hostname; // intentional T3131
const div = document.createElement("div");
const tag: string = div.tagName;
const timer: number = window.setTimeout(() => {}, 10);
void aborted; void host; void tag; void timer;

// 5. Namespaces: Intl & WebAssembly (merged across multiple ES/DOM lib files)
const dtf = new Intl.DateTimeFormat("en-US", { year: "numeric" });
const formatted: string = dtf.format(new Date());
const nf = new Intl.NumberFormat("en-US");
const nstr: string = nf.format(3.14);
const badIntl: number = dtf.format(new Date()); // intentional T3131
const mem = new WebAssembly.Memory({ initial: 1 });
const buf: ArrayBuffer = mem.buffer;
void formatted; void nstr; void buf;

// 6. Object.getOwnPropertyDescriptors (mapped type inside lazy es2017.object interface)
const descs = Object.getOwnPropertyDescriptors({ a: 1, b: "x" });
const aVal: number | undefined = descs.a.value;
void aVal;
void testPromise; void rev; void flat;
`,
		},
	}
	roots := [1]string{"/app/main.ts"}

	cfg := program.default_load_config()
	cfg.use_embedded_libs = true
	cfg.use_builtin_prelude = false
	cfg.options.target = .ES2022
	lib_names := [2]string{"ES2024", "DOM"}
	cfg.options.lib = lib_names[:]
	cfg.options.present += {.Lib}

	prog, ok := program.program_load_memory(files[:], roots[:], cfg)
	testing.expect(t, ok, "program_load_memory with embedded ES2024+DOM failed")
	defer program.program_destroy(prog)

	// Confirm `lib.dom.d.ts` actually parsed lazily (<< 30k nodes instead of >105k eager nodes!).
	found_dom := false
	for meta in prog.files {
		if meta.kind == .Lib && meta.prog != nil && meta.sf != nil && meta.sf.path == "<mimir:lib>/lib.dom.d.ts" {
			found_dom = true
			testing.expectf(t, meta.prog.node_count < 30_000, "expected lazy lib.dom.d.ts < 30k nodes, got %d", meta.prog.node_count)
		}
	}
	testing.expect(t, found_dom, "expected lib.dom.d.ts in loaded program")

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, diag.Bag_Options{unlimited = true}), mem.Allocator_Error.None)
	defer diag.bag_destroy(&bag)

	check_ok := check_program(prog, &bag)
	testing.expect(t, !check_ok, "expected 3 intentional type errors")
	testing.expectf(t, len(bag.items) == 3, "expected exactly 3 diagnostics, got %d", len(bag.items))
	for d in bag.items {
		testing.expect_value(t, d.code, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}

@(test)
test_lazy_lib_custom_dts_advanced_constructs :: proc(t: ^testing.T) {
	// Custom lib `.d.ts` exercising generic methods, mapped types, conditional + `infer`,
	// computed `[Symbol.iterator]`, and re-entrant lazy interface resolution.
	custom_lib := `
interface SymbolConstructor {
	readonly iterator: unique symbol;
}
declare var Symbol: SymbolConstructor;
interface Box<T> {
	value: T;
}
interface LazyContainer<T> {
	readonly raw: T;
	transform<U, V extends U = U>(fn: (x: T) => V): LazyDerived<V>;
	readonlyMapped(): { readonly [K in keyof T]: T[K] };
	unbox(): T extends Box<infer R> ? R : never;
	[Symbol.iterator](): { next(): { value: T; done: boolean } };
}
interface LazyDerived<W> {
	wrapped: W;
	echo(): W;
}
declare var makeContainer: <T>(x: T) => LazyContainer<T>;
`
	files := [2]program.Memory_File{
		{path = "/libs/lib.es5.d.ts", content = custom_lib},
		{
			path = "/src/index.ts",
			content = `
const c = makeContainer({ a: 1, b: "hi" });
const d = c.transform((x) => x.b);
const s: string = d.echo();
const m = c.readonlyMapped();
const ma: number = m.a;
const boxed = makeContainer({ value: 99 } as Box<number>);
const unboxed: number = boxed.unbox();
const iter = c[Symbol.iterator]();
const first: { a: number; b: string } = iter.next().value;
const bad: number = d.echo(); // intentional T3131
void s; void ma; void unboxed; void first; void bad;
`,
		},
	}
	roots := [1]string{"/src/index.ts"}

	cfg := program.default_load_config()
	cfg.lib_dir = "/libs"
	cfg.use_builtin_prelude = false
	cfg.use_embedded_libs = false
	lib_names := [1]string{"es5"}
	cfg.options.lib = lib_names[:]
	cfg.options.present += {.Lib}

	prog, ok := program.program_load_memory(files[:], roots[:], cfg)
	testing.expect(t, ok, "program_load_memory with custom lazy lib failed")
	defer program.program_destroy(prog)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, diag.Bag_Options{unlimited = true}), mem.Allocator_Error.None)
	defer diag.bag_destroy(&bag)

	check_ok := check_program(prog, &bag)
	testing.expect(t, !check_ok)
	testing.expectf(t, len(bag.items) == 1, "expected exactly 1 diagnostic, got %d", len(bag.items))
	if len(bag.items) == 1 {
		testing.expect_value(t, bag.items[0].code, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}
}

@(test)
test_lazy_lib_multithreaded_pool_safety_and_zero_leaks :: proc(t: ^testing.T) {
	N :: 12
	owned_paths := make([]string, N)
	owned_srcs := make([]string, N)
	defer {
		for p in owned_paths { delete(p) }
		for s in owned_srcs { delete(s) }
		delete(owned_paths)
		delete(owned_srcs)
	}

	mem_files := make([]program.Memory_File, N)
	roots := make([]string, N)
	defer delete(mem_files)
	defer delete(roots)

	for i in 0 ..< N {
		owned_paths[i] = fmt.aprintf("/mt/f%d.ts", i)
		if i % 4 == 0 {
			owned_srcs[i] = fmt.aprintf(`
export const u%d = new URL("https://example.com/%d");
export const host%d: number = u%d.hostname; // intentional T3131
export const ac%d = new AbortController();
export const dtf%d = new Intl.DateTimeFormat("en-US");
export const arr%d: string[] = [1, 2].map((x) => x.toString()).toReversed();
`, i, i, i, i, i, i, i)
		} else {
			owned_srcs[i] = fmt.aprintf(`
export const u%d = new URL("https://example.com/%d");
export const host%d: string = u%d.hostname;
export const ac%d = new AbortController();
export const aborted%d: boolean = ac%d.signal.aborted;
export const dtf%d = new Intl.DateTimeFormat("en-US");
export const fmt%d: string = dtf%d.format(new Date());
export const wasm%d = new WebAssembly.Memory({{ initial: 1 }});
export const p%d: Promise<string> = Promise.resolve("ok").finally(() => {{}});
export const el%d = document.createElement("div");
`, i, i, i, i, i, i, i, i, i, i, i, i, i)
		}
		mem_files[i] = program.Memory_File{path = owned_paths[i], content = owned_srcs[i]}
		roots[i] = owned_paths[i]
	}

	cfg := program.default_load_config()
	cfg.use_embedded_libs = true
	cfg.use_builtin_prelude = false
	cfg.options.target = .ES2022
	lib_names := [2]string{"ES2024", "DOM"}
	cfg.options.lib = lib_names[:]
	cfg.options.present += {.Lib}

	prog, ok := program.program_load_memory(mem_files, roots, cfg)
	testing.expect(t, ok, "multithreaded lazy-lib program load failed")
	defer program.program_destroy(prog)

	// Reference single-threaded run.
	ref_bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&ref_bag, diag.Bag_Options{unlimited = true}), mem.Allocator_Error.None)
	defer diag.bag_destroy(&ref_bag)
	ref_ok := check_program(prog, &ref_bag)
	testing.expect(t, !ref_ok)
	testing.expect_value(t, len(ref_bag.items), 3) // f0, f4, f8

	// Multi-threaded 4-worker parallel run against the SAME frozen Program + lazy libs!
	par_bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&par_bag, diag.Bag_Options{unlimited = true}), mem.Allocator_Error.None)
	defer diag.bag_destroy(&par_bag)

	par_ok, stats := check_program_parallel(prog, &par_bag, Check_Pool_Options{
		worker_count            = 4,
		memory_budget_bytes     = DEFAULT_WORKER_MEMORY_BUDGET,
		use_fennel_partitioning = true,
	})
	testing.expect_value(t, par_ok, ref_ok)
	testing.expect_value(t, stats.files_checked, N)
	testing.expect(t, stats.workers_used >= 2)
	_lazy_expect_diags_equal(t, &ref_bag, &par_bag, "lazy_lib_mt_4w")

	// Also stress worker checker arena resets under tight budget (verifies clean `_lazy_lib_destroy` + re-init!).
	reset_bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&reset_bag, diag.Bag_Options{unlimited = true}), mem.Allocator_Error.None)
	defer diag.bag_destroy(&reset_bag)

	reset_ok, reset_stats := check_program_parallel(prog, &reset_bag, Check_Pool_Options{
		worker_count            = 2,
		memory_budget_bytes     = 64 * 1024,
		use_fennel_partitioning = true,
	})
	testing.expect_value(t, reset_ok, ref_ok)
	testing.expect_value(t, reset_stats.files_checked, N)
	testing.expect(t, reset_stats.budget_resets > 0)
	_lazy_expect_diags_equal(t, &ref_bag, &reset_bag, "lazy_lib_mt_resets")
}
