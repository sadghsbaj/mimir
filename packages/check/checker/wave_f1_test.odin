#+vet explicit-allocators
package checker

import "core:log"
import "core:strings"
import "core:testing"
import "core:time"
import "mimir:diag"
import binder "mimir_check:binder"
import program "mimir_check:program"
import ct "mimir_check:types"

@(private = "file", require_results)
_wf1_check :: proc(src: string) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/test.ts", content = src}}
	roots := [1]string{"/test.ts"}
	return check_memory_files(files[:], roots[:], program.DEFAULT_LOAD_CONFIG, context.allocator)
}

@(private = "file")
_wf1_log_diags :: proc(res: ^Check_Memory_Result) {
	for d in res.diags.items {
		log.errorf("diag code=%v tag=%s expected=%q found=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
	}
}

@(private = "file", require_results)
_wf1_error_count :: proc(res: ^Check_Memory_Result) -> int {
	n := 0
	for d in res.diags.items {
		if d.severity == .Error {
			n += 1
		}
	}
	return n
}

@(private = "file", require_results)
_wf1_has_diag_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> bool {
	for d in res.diags.items {
		if d.severity == .Error && d.code == code {
			return true
		}
	}
	return false
}

@(private = "file")
_wf1_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result) {
	errs := _wf1_error_count(res)
	if errs != 0 {
		_wf1_log_diags(res)
	}
	testing.expect_value(t, errs, 0)
}

@(private = "file", require_results)
_wf1_find_global_sym :: proc(c: ^Checker, name: string) -> binder.Symbol_Id {
	if c == nil || c.pb == nil {
		return binder.SYMBOL_ID_NONE
	}
	sid := _lookup_global_symbol(c, name)
	if sid == binder.SYMBOL_ID_NONE {
		return binder.SYMBOL_ID_NONE
	}
	return binder.get_canonical_symbol(c.pb, sid)
}

// =============================================================================
// 1. tsgo-Exact VarianceFlagsUnmeasurable (Only `-?` Mapped Types Are Unmeasurable)
// =============================================================================

@(test)
test_wave_f1_tsgo_exact_unmeasurable_vs_unreliable :: proc(t: ^testing.T) {
	res := _wf1_check(`
// 1. Required<T> (-? mapped type) MUST remain .Unmeasurable (and NOT poison unrelated B!).
type MyRequired<T> = { [P in keyof T]-?: T[P] };
interface ReqBox<A, B> {
	req: MyRequired<A>;
	other: B;
}

// 2. Non-(-?) mapped types (key remapping / non-direct-keyof / non-trivial template)
//    MUST produce Invariant | Unreliable (NEVER .Unmeasurable!).
interface KeyRemapBox<T> {
	remapped: { [K in keyof T as string]: T[K] };
}
interface KeyListBox<K extends PropertyKey> {
	rec: { [P in K]: number };
}

// 3. Indexed access DB[TB] MUST produce Invariant | Unreliable for TB (NEVER .Unmeasurable!).
interface TableAccess<DB, TB extends keyof DB> {
	row: DB[TB];
}

// 4. Self-recursive Kysely-style QueryCreator<DB> with ShadowTable mapped/conditional transform:
//    MUST produce Invariant | Unreliable (NEVER .Unmeasurable!), so QueryCreator<any> assigns to
//    QueryCreator<ShadowTable<DB, ...>> in O(1)!
type ShadowTable<DB, N extends string, O> = {
	[K in keyof DB | N]: K extends N ? O : K extends keyof DB ? DB[K] : never;
};
interface MiniQueryCreator<DB> {
	readonly _db: DB;
	withTable<N extends string, O>(name: N, fn: (db: DB) => O): MiniQueryCreator<ShadowTable<DB, N, O>>;
	selectFrom<TB extends keyof DB>(table: TB): DB[TB];
	swap<X>(x: X): MiniQueryCreator<DB & Record<string, X>>;
}

interface DB1 {
	users: { id: number; name: string };
}
interface DB2 {
	posts: { id: number; title: string };
}

declare const anyCreator: MiniQueryCreator<any>;
declare const db1Creator: MiniQueryCreator<DB1>;
const toComplex: MiniQueryCreator<ShadowTable<DB1, "tmp", { count: number }>> = anyCreator;
const toAny: MiniQueryCreator<any> = db1Creator;
void toComplex;
void toAny;
`)
	defer check_memory_result_destroy(&res)
	_wf1_expect_ok(t, &res)

	c := res.checker
	testing.expect(t, c != nil, "checker should be live")
	if c == nil {
		return
	}

	req_v := get_type_param_variances(c, _wf1_find_global_sym(c, "ReqBox"))
	testing.expect_value(t, len(req_v), 2)
	testing.expect(t, .Unmeasurable in req_v[0], "Required<A> (-? mapped type) must stay .Unmeasurable")
	testing.expect_value(t, req_v[1], ct.Variance_Flags{.Covariant})

	remap_v := get_type_param_variances(c, _wf1_find_global_sym(c, "KeyRemapBox"))
	testing.expect_value(t, len(remap_v), 1)
	testing.expect(t, .Unmeasurable not_in remap_v[0], "non-(-?) key-remapped mapped type must NOT be .Unmeasurable")
	testing.expect_value(t, remap_v[0], ct.Variance_Flags{.Covariant, .Contravariant, .Unreliable})

	klist_v := get_type_param_variances(c, _wf1_find_global_sym(c, "KeyListBox"))
	testing.expect_value(t, len(klist_v), 1)
	testing.expect(t, .Unmeasurable not_in klist_v[0], "non-(-?) non-keyof mapped type must NOT be .Unmeasurable")
	testing.expect_value(t, klist_v[0], ct.Variance_Flags{.Covariant, .Contravariant, .Unreliable})

	ia_v := get_type_param_variances(c, _wf1_find_global_sym(c, "TableAccess"))
	testing.expect_value(t, len(ia_v), 2)
	testing.expect(t, .Unmeasurable not_in ia_v[1], "DB[TB] indexed access param TB must NOT be .Unmeasurable")
	testing.expect_value(t, ia_v[1], ct.Variance_Flags{.Covariant, .Contravariant, .Unreliable})

	qc_v := get_type_param_variances(c, _wf1_find_global_sym(c, "MiniQueryCreator"))
	testing.expect_value(t, len(qc_v), 1)
	testing.expect(t, .Unmeasurable not_in qc_v[0], "self-recursive QueryCreator<ShadowTable<DB, ...>> must NOT be .Unmeasurable")
	// Match `tsgo` (`relater.go:3854-3869`): non-marker self-recursive instantiations
	// (`MiniQueryCreator<ShadowTable<DB, ...>>`) return `TernaryUnknown` during `getVariances`
	// without setting `seen_contra`, so `MiniQueryCreator<DB>` is `{.Covariant, .Unreliable}`.
	testing.expect_value(t, qc_v[0], ct.Variance_Flags{.Covariant, .Unreliable})

	// Verify incompatible concrete instantiations STILL fail properly (zero unsoundness).
	res_neg := _wf1_check(`
type ShadowTable<DB, N extends string, O> = {
	[K in keyof DB | N]: K extends N ? O : K extends keyof DB ? DB[K] : never;
};
interface MiniQueryCreator<DB> {
	readonly _db: DB;
	withTable<N extends string, O>(name: N): MiniQueryCreator<ShadowTable<DB, N, O>>;
}
declare const c1: MiniQueryCreator<{ users: { id: number } }>;
const bad: MiniQueryCreator<{ posts: { title: string } }> = c1;
void bad;
`)
	defer check_memory_result_destroy(&res_neg)
	testing.expect(t, _wf1_error_count(&res_neg) >= 1, "incompatible concrete MiniQueryCreator instantiations must still fail")

	// O(1) speed check: giant builder (>48 methods) with conditional + self-recursion + Builder<any> <: Builder<Complex<DB>>.
	sb, _ := strings.builder_make(0, 8192, context.allocator)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, "type Shadow<DB, N extends string, O> = { [K in keyof DB | N]: K extends N ? O : K extends keyof DB ? DB[K] : never };\n")
	strings.write_string(&sb, "interface BigBuilder<DB, TB extends keyof DB> {\n")
	strings.write_string(&sb, "\treadonly _row: DB[TB];\n")
	strings.write_string(&sb, "\twithTable<N extends string, O>(n: N): BigBuilder<Shadow<DB, N, O>, TB>;\n")
	for i in 0 ..< 60 {
		strings.write_string(&sb, "\tm")
		strings.write_int(&sb, i)
		strings.write_string(&sb, "(x: DB[TB]): BigBuilder<DB, TB>;\n")
	}
	strings.write_string(&sb, "}\n")
	strings.write_string(&sb, "interface AppDB { a: { id: number }; b: { name: string }; }\n")
	strings.write_string(&sb, "declare const bAny: BigBuilder<any, any>;\n")
	strings.write_string(&sb, "const bOut: BigBuilder<Shadow<AppDB, 'c', { ok: boolean }>, 'a'> = bAny;\n")
	strings.write_string(&sb, "void bOut;\n")

	start := time.now()
	res_fast := _wf1_check(strings.to_string(sb))
	elapsed_ms := time.duration_milliseconds(time.since(start))
	defer check_memory_result_destroy(&res_fast)
	_wf1_expect_ok(t, &res_fast)
	testing.expectf(t, elapsed_ms < 200.0, "BigBuilder<any> <: BigBuilder<Complex<DB>> should resolve in O(1), got %.2fms", elapsed_ms)
}

// =============================================================================
// 2. Unparameterized Generic Base Class (`class MyMap extends Map`, `extends Set`)
// =============================================================================

@(test)
test_wave_f1_unparameterized_class_extends_map_and_set :: proc(t: ^testing.T) {
	// Valid: `class extends Map`, `class extends Set`, `class extends Array` (interface + value ctor with 0-arg construct sig).
	res_ok := _wf1_check(`
class MyMap extends Map {
	custom(): number {
		this.set("k", 42);
		const v: any = this.get("k");
		void v;
		return this.size;
	}
}

class MySet extends Set {
	custom(): boolean {
		this.add("hello");
		return this.has("hello");
	}
}

class MyArray extends Array {
	first(): any {
		return this[0];
	}
}

const m = new MyMap();
const n: number = m.custom();
const s = new MySet();
const b: boolean = s.custom();
const a = new MyArray();
void n;
void b;
void a;
`)
	defer check_memory_result_destroy(&res_ok)
	_wf1_expect_ok(t, &res_ok)

	// Invalid: `interface BadMap extends Map {}` STILL requires explicit type arguments (T3143)!
	res_iface := _wf1_check(`
interface BadMap extends Map {}
`)
	defer check_memory_result_destroy(&res_iface)
	testing.expect(t, _wf1_has_diag_code(&res_iface, diag.DIAG_T_TYPE_ARG_COUNT), "interface BadMap extends Map must still report T3143")

	// Invalid: `class BadGen extends Gen {}` where `Gen<T>` is a true generic class STILL requires type arguments (T3143)!
	res_cls := _wf1_check(`
class Gen<T> {
	value!: T;
}
class BadGen extends Gen {}
`)
	defer check_memory_result_destroy(&res_cls)
	testing.expect(t, _wf1_has_diag_code(&res_cls, diag.DIAG_T_TYPE_ARG_COUNT), "class BadGen extends GenericClass must still report T3143")

	// Invalid: interface+var whose ONLY construct signature requires type arguments STILL fails!
	res_only_gen := _wf1_check(`
interface OnlyGenCtor<T> {
	x: T;
}
declare var OnlyGenCtor: {
	new <T>(x: T): OnlyGenCtor<T>;
};
class BadOnlyGen extends OnlyGenCtor {}
`)
	defer check_memory_result_destroy(&res_only_gen)
	testing.expect(t, _wf1_has_diag_code(&res_only_gen, diag.DIAG_T_TYPE_ARG_COUNT), "class extending interface+var with no 0-targ construct sig must report T3143")
}
