package checker

import "core:log"
import "core:testing"
import "mimir:diag"
import program "mimir_check:program"
import tsconfig "mimir_check:tsconfig"

@(private = "file")
_hq_has_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> bool {
	for d in res.diags.items {
		if d.code == code {
			return true
		}
	}
	return false
}

@(private = "file")
_hq_strict_cfg :: proc(jsx_mode: tsconfig.Jsx_Mode = .None) -> program.Load_Config {
	cfg := program.default_load_config()
	cfg.options.strict = true
	cfg.options.strict_null_checks = true
	cfg.options.no_implicit_any = true
	cfg.options.strict_function_types = true
	cfg.options.present += {.Strict, .Strict_Null_Checks, .No_Implicit_Any, .Strict_Function_Types}
	if jsx_mode != .None {
		cfg.options.jsx = jsx_mode
		cfg.options.present += {.Jsx}
	}
	return cfg
}

@(private = "file")
_hq_check_ts :: proc(src: string) -> Check_Memory_Result {
	cfg := _hq_strict_cfg()
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	return check_memory_files(files[:], roots[:], cfg)
}

// =============================================================================
// Report 0003: Multi-File Function Overload Reordering (`reorder_overload_candidates`)
// =============================================================================

@(test)
test_hq_report_0003_multifile_function_overload_reordering :: proc(t: ^testing.T) {
	dom_dts := `
type ReturnType<T extends (...args: any) => any> = T extends (...args: any) => infer R ? R : any;
declare function setTimeout(handler: (...args: any[]) => void, timeout?: number, ...args: any[]): number;
declare function pickMode(x: "special"): "lit";
declare function pickMode(x: string): "from-dom";
`
	node_dts := `
export {};
declare global {
	namespace NodeJS {
		interface Timeout {
			ref(): this;
			unref(): this;
		}
	}
	function setTimeout<TArgs extends any[]>(callback: (...args: TArgs) => void, ms?: number, ...args: TArgs): NodeJS.Timeout;
	function setTimeout(callback: (args: void) => void, ms?: number): NodeJS.Timeout;
	function pickMode(x: string): "from-node";
	function orderedMulti(x: number): "first-in-node";
	function orderedMulti(x: number | string): "second-in-node";
}
`
	no_lib_cfg := _hq_strict_cfg()
	no_lib_cfg.options.no_lib = true
	no_lib_cfg.options.present += {.No_Lib}
	// 1. Positive: `setTimeout(...)` resolves to `NodeJS.Timeout` matching `ReturnType<typeof setTimeout>`,
	//    literal-specialized overload in earlier file stays first, later file general overload beats
	//    earlier file general overload, and in-file overload order is preserved!
	{
		files := [3]program.Memory_File{
			{path = "/app/lib.dom.d.ts", content = dom_dts},
			{path = "/app/node_timers.d.ts", content = node_dts},
			{
				path = "/app/main.ts",
				content = `
const handle: ReturnType<typeof setTimeout> = setTimeout(() => {}, 100);
handle.unref();
const handleWithArgs: ReturnType<typeof setTimeout> = setTimeout((a: string, b: number) => {}, 50, "ok", 42);
handleWithArgs.ref();

const litRes: "lit" = pickMode("special");
const genRes: "from-node" = pickMode("other");
const inFileRes: "first-in-node" = orderedMulti(123);
const inFileRes2: "second-in-node" = orderedMulti("abc");
`,
			},
		}
		roots := [3]string{"/app/lib.dom.d.ts", "/app/node_timers.d.ts", "/app/main.ts"}
		res := check_memory_files(files[:], roots[:], no_lib_cfg)
		defer check_memory_result_destroy(&res)
		if !(res.ok && len(res.diags.items) == 0) {
			for d in res.diags.items {
				log.errorf("0003-1 diag: code=%v exp=%s found=%s", d.code, d.expected, d.found)
			}
		}
		testing.expect(t, res.ok && len(res.diags.items) == 0, "later-file global function overloads must take precedence over earlier-file overloads and match ReturnType")
	}

	// 2. Negative: assigning `setTimeout(...)` to `number` must fail when `@types/node` overloads precede DOM.
	{
		files := [3]program.Memory_File{
			{path = "/app/lib.dom.d.ts", content = dom_dts},
			{path = "/app/node_timers.d.ts", content = node_dts},
			{
				path = "/app/main.ts",
				content = `
const wrong: number = setTimeout(() => {}, 100);
`,
			},
		}
		roots := [3]string{"/app/lib.dom.d.ts", "/app/node_timers.d.ts", "/app/main.ts"}
		res := check_memory_files(files[:], roots[:], no_lib_cfg)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _hq_has_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), "setTimeout(...) returning NodeJS.Timeout must not be assignable to number")
	}

	// 3. Same-file `export declare function` overloads must preserve declaration order (Export_Declaration unwrap).
	{
		files := [2]program.Memory_File{
			{
				path = "/app/mod.ts",
				content = `
export declare function fmt(x: number): "num";
export declare function fmt(x: number | string): "num-or-str";
`,
			},
			{
				path = "/app/main.ts",
				content = `
import { fmt } from "./mod";
const a: "num" = fmt(1);
const b: "num-or-str" = fmt("x");
`,
			},
		}
		roots := [2]string{"/app/mod.ts", "/app/main.ts"}
		res := check_memory_files(files[:], roots[:], _hq_strict_cfg())
		defer check_memory_result_destroy(&res)
		testing.expect(t, res.ok && len(res.diags.items) == 0, "same-file exported function overloads must preserve top-to-bottom order")
	}
}

// =============================================================================
// Report 0004: Strict Equality Narrowing of `{} | null` Union Constituents
// =============================================================================

@(test)
test_hq_report_0004_empty_object_union_equality_narrowing :: proc(t: ^testing.T) {
	// 1. Positive: `unknown` -> `!== undefined` (`{} | null`) -> `!== "a" && !== "b"` throw guard -> `"a" | "b"`.
	{
		res := _hq_check_ts(`
			type Status = "open" | "resolved" | "closed";
			function parseStatus(raw: { status?: unknown }): Status {
				if (raw.status !== undefined) {
					if (raw.status !== "open" && raw.status !== "resolved" && raw.status !== "closed") {
						throw new Error("invalid status");
					}
					const narrowed: Status = raw.status;
					return narrowed;
				}
				return "open";
			}

			function directChecks(x: {} | null, obj: { a: number }, empty: {}) {
				if (x === "open") {
					const a: "open" = x;
					return a;
				}
				if (x === null) {
					const n: null = x;
					return n;
				}
				if (x === obj) {
					const o: object = x;
					return o;
				}
				if (x === empty) {
					const e: {} = x;
					return e;
				}
				return null;
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, res.ok && len(res.diags.items) == 0, "strict equality narrowing must narrow {} constituent in {} | null union")
	}

	// 2. Negative: narrowed `"open" | "resolved"` must NOT be assignable to `"closed"` (not `any` or `never`).
	{
		res := _hq_check_ts(`
			function check(x: unknown) {
				if (x !== undefined) {
					if (x !== "open" && x !== "resolved") {
						throw new Error("bad");
					}
					const bad: "closed" = x;
					return bad;
				}
				return "closed";
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _hq_has_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), "narrowed 'open' | 'resolved' must not be assignable to 'closed'")
	}

	// 3. Negative: loose `==` must NOT narrow `{}` in `{} | null` to a string literal.
	{
		res := _hq_check_ts(`
			function looseCheck(x: {} | null) {
				if (x == "open") {
					const bad: "open" = x;
					return bad;
				}
				return "open";
			}
		`)
		defer check_memory_result_destroy(&res)
		testing.expect(t, _hq_has_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), "loose == must not narrow {} constituent to literal 'open'")
	}
}

// =============================================================================
// Report 0005: Conditional & Substitution Types inside Union Inference Targets
// =============================================================================

@(test)
test_hq_report_0005_conditional_in_union_generic_inference :: proc(t: ^testing.T) {
	jsx_dts := `
declare namespace JSX {
	interface Element { __jsx: true; }
	interface IntrinsicAttributes { key?: string | number; }
	interface IntrinsicElements {
		div: { children?: any };
	}
}
`
	// 1. Positive: JSX generic component `<BaseSelect.Root value={...} onValueChange={(nextValue) => ...} />`
	//    where `value?: (Multiple extends true ? readonly Value[] : Value) | null | undefined` infers `Value`
	//    for both single-select and multi-select modes!
	{
		files := [2]program.Memory_File{
			{path = "/app/jsx.d.ts", content = jsx_dts},
			{
				path = "/app/app.tsx",
				content = `
type Status = "open" | "resolved" | "closed";

interface SelectRootProps<Value, Multiple extends boolean | undefined = false> {
	multiple?: Multiple;
	value?: (Multiple extends true ? readonly Value[] : Value) | null;
	onValueChange?: (value: Multiple extends true ? Value[] : Value | null) => void;
}

declare namespace BaseSelect {
	function Root<Value, Multiple extends boolean | undefined = false>(
		props: SelectRootProps<Value, Multiple>,
	): JSX.Element;
}

function SingleDemo(props: { value: Status | null; onChange: (s: Status) => void }) {
	return (
		<BaseSelect.Root
			value={props.value}
			onValueChange={(nextValue) => {
				if (nextValue !== null) {
					const s: Status = nextValue;
					props.onChange(s);
				}
			}}
		/>
	);
}

interface RequiredUnionSelectProps<Value, Multiple extends boolean | undefined = false> {
	multiple?: Multiple;
	value: (Multiple extends true ? readonly Value[] : Value) | null | undefined;
	onValueChange?: (value: Multiple extends true ? Value[] : Value | null) => void;
}
declare function RequiredUnionSelect<Value, Multiple extends boolean | undefined = false>(
	props: RequiredUnionSelectProps<Value, Multiple>,
): JSX.Element;

function SingleUndefDemo(props: { value: Status | undefined; onChange: (s: Status) => void }) {
	return (
		<RequiredUnionSelect
			value={props.value}
			onValueChange={(nextValue) => {
				if (nextValue !== null) {
					const s: Status = nextValue;
					props.onChange(s);
				}
			}}
		/>
	);
}

function MultiDemo(props: { values: readonly Status[]; onChange: (s: Status[]) => void }) {
	return (
		<BaseSelect.Root
			multiple={true}
			value={props.values}
			onValueChange={(nextValues) => {
				const arr: Status[] = nextValues;
				props.onChange(arr);
			}}
		/>
	);
}
`,
			},
		}
		roots := [2]string{"/app/jsx.d.ts", "/app/app.tsx"}
		res := check_memory_files(files[:], roots[:], _hq_strict_cfg(.Preserve))
		defer check_memory_result_destroy(&res)
		if !(res.ok && len(res.diags.items) == 0) {
			for d in res.diags.items {
				log.errorf("0005-1 diag: code=%v exp=%s found=%s", d.code, d.expected, d.found)
			}
		}
		testing.expect(t, res.ok && len(res.diags.items) == 0, "JSX generic component with conditional-in-union prop must infer Value for onValueChange")
	}

	// 2. Negative: inferred `nextValue` is `Status | null` (NOT `any`), so assigning to `number` must fail!
	{
		files := [2]program.Memory_File{
			{path = "/app/jsx.d.ts", content = jsx_dts},
			{
				path = "/app/app.tsx",
				content = `
type Status = "open" | "resolved";
interface SelectRootProps<Value, Multiple extends boolean | undefined = false> {
	multiple?: Multiple;
	value?: (Multiple extends true ? readonly Value[] : Value) | null;
	onValueChange?: (value: Multiple extends true ? Value[] : Value | null) => void;
}
declare function SelectRoot<Value, Multiple extends boolean | undefined = false>(
	props: SelectRootProps<Value, Multiple>,
): JSX.Element;

declare const current: Status;
const el = (
	<SelectRoot
		value={current}
		onValueChange={(nextValue) => {
			const bad: number = nextValue;
			void bad;
		}}
	/>
);
void el;
`,
			},
		}
		roots := [2]string{"/app/jsx.d.ts", "/app/app.tsx"}
		res := check_memory_files(files[:], roots[:], _hq_strict_cfg(.Preserve))
		defer check_memory_result_destroy(&res)
		testing.expect(t, _hq_has_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), "inferred Status | null must not be assignable to number")
	}

	// 3. Positive: direct generic call with outer-param conditional (only branch mentions inference param)
	//    and conditional producing a Substitution type inside a union target.
	{
		res := _hq_check_ts(`
			function outer<Flag extends boolean>(val: (Flag extends true ? readonly "hello"[] : "hello") | null | undefined) {
				function inner<V>(
					x: (Flag extends true ? readonly V[] : V) | null | undefined,
					cb: (v: V) => void,
				) {
					void x;
					void cb;
				}
				inner(val, (v) => {
					const ok: "hello" = v;
					void ok;
				});
			}

			function withSub<T>(
				x: (T extends string ? T : never) | null,
				cb: (v: T) => void,
			) {
				void x;
				void cb;
			}
			withSub("abc" as "abc" | null, (v) => {
				const ok: "abc" = v;
				void ok;
			});
			void outer;
		`)
		defer check_memory_result_destroy(&res)
		if !(res.ok && len(res.diags.items) == 0) {
			for d in res.diags.items {
				log.errorf("0005-3 diag: code=%v exp=%s found=%s", d.code, d.expected, d.found)
			}
		}
		testing.expect(t, res.ok && len(res.diags.items) == 0, "conditional with outer check param and substitution in union must infer V/T cleanly")
	}
}
