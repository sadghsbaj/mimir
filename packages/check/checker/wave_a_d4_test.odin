package checker

import "core:fmt"
import "core:os"
import "core:testing"
import "mimir:diag"
import program "mimir_check:program"
import tsconfig "mimir_check:tsconfig"

@(private = "file")
_d4_has_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> bool {
	if res == nil || res.prog == nil {
		return false
	}
	for d in res.prog.diags.items {
		if d.code == code {
			return true
		}
	}
	for d in res.diags.items {
		if d.code == code {
			return true
		}
	}
	return false
}

@(private = "file")
_d4_total_errors :: proc(res: ^Check_Memory_Result) -> int {
	n := 0
	if res.prog != nil {
		for d in res.prog.diags.items {
			if d.severity == .Error {
				n += 1
			}
		}
	}
	for d in res.diags.items {
		if d.severity == .Error {
			n += 1
		}
	}
	return n
}

@(test)
test_wave_a_d4_arrow_cover_optional_non_first_params_typecheck :: proc(t: ^testing.T) {
	cfg := program.default_load_config()
	files := [1]program.Memory_File{
		{
			path    = "/app/arrows.ts",
			content = `
type Handler = (a: string, b?: number, c?: boolean) => string;

const h1: Handler = (a, b?, c?: boolean) => {
	const n: number | undefined = b;
	const flag: boolean | undefined = c;
	return a + String(n ?? 0) + String(flag ?? false);
};

const h2 = (a: string, b = 1, c?: number): number => b + (c ?? 0) + a.length;
const h3 = ({ x }: { x: number }, y?: string): string => (y ?? "") + String(x);
const h4 = async (a: string, b?: number): Promise<string> => a + String(b ?? 0);

const r1: string = h1("ok");
const r2: number = h2("hi", 2, 3);
const r3: string = h3({ x: 10 }, "val");
const r4: Promise<string> = h4("async");

// Non-arrow ternary inside parenthesized sequence must still typecheck cleanly.
declare const cond: boolean;
const seqVal: string = (h1("ok"), cond ? "yes" : "no");
`,
		},
	}
	roots := [1]string{"/app/arrows.ts"}
	res := check_memory_files(files[:], roots[:], cfg)
	defer check_memory_result_destroy(&res)
	testing.expectf(t, _d4_total_errors(&res) == 0, "expected 0 errors for valid optional non-first arrow params, got %d", _d4_total_errors(&res))

	// Negative check: optional parameter `b?: number` is `number | undefined`, so passing it where `string` is expected MUST fail.
	bad_files := [1]program.Memory_File{
		{
			path    = "/app/arrows_bad.ts",
			content = `
const bad = (a: string, b?: number): string => {
	const s: string = b;
	return a + s;
};
`,
		},
	}
	bad_roots := [1]string{"/app/arrows_bad.ts"}
	bad_res := check_memory_files(bad_files[:], bad_roots[:], cfg)
	defer check_memory_result_destroy(&bad_res)
	testing.expect(t, _d4_has_code(&bad_res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), "b?: number assigned to string must produce TS2322")
}

@(test)
test_wave_a_d4_jsx_import_source_relative_to_tsconfig_dir :: proc(t: ^testing.T) {
	tmp_dir, mk_err := os.make_directory_temp("", "mimir-d4-jsx-*", context.allocator)
	testing.expect_value(t, mk_err, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, context.allocator)
	}

	jsx_dir := fmt.tprintf("%s/src/jsx", tmp_dir)
	nested_dir := fmt.tprintf("%s/src/middleware/jsx-renderer", tmp_dir)
	testing.expect_value(t, os.make_directory_all(jsx_dir), nil)
	testing.expect_value(t, os.make_directory_all(nested_dir), nil)

	testing.expect_value(t, os.write_entire_file(fmt.tprintf("%s/jsx-runtime.ts", jsx_dir), `
export namespace JSX {
	export interface Element { __honoNode: true }
	export interface IntrinsicElements {
		panel: { title: string; count?: number };
	}
}
`), nil)
	testing.expect_value(t, os.write_entire_file(fmt.tprintf("%s/index.tsx", nested_dir), `
export const ok = <panel title="hello" count={2} />;
export const bad = <panel title={42} />;
`), nil)
	testing.expect_value(t, os.write_entire_file(fmt.tprintf("%s/local.tsx", jsx_dir), `/** @jsxImportSource ./ */
export const localOk = <panel title="pragma" />;
`), nil)
	tc_path := fmt.tprintf("%s/tsconfig.json", tmp_dir)
	testing.expect_value(t, os.write_entire_file(tc_path, `{
  "compilerOptions": {
    "strict": true,
    "moduleResolution": "bundler",
    "jsx": "react-jsx",
    "jsxImportSource": "./src/jsx"
  },
  "include": ["src/**/*"]
}`), nil)

	prog, prog_ok := program.program_load_from_tsconfig(tc_path, program.default_load_config(), context.allocator)
	defer program.program_destroy(prog)
	testing.expect(t, prog != nil && prog_ok, "tsconfig with relative jsxImportSource must load without errors")

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, context.allocator), .None)
	defer diag.bag_destroy(&bag)

	check_ok := check_program(prog, &bag, context.allocator)
	testing.expect(t, !check_ok, "program contains intentional bad JSX prop and must report errors")
	has_assign_err := false
	has_unknown_intrinsic := false
	has_missing_jsx := false
	for d in bag.items {
		if d.code == diag.DIAG_T_TYPE_NOT_ASSIGNABLE {
			has_assign_err = true
		}
		if d.code == diag.DIAG_T_JSX_UNKNOWN_INTRINSIC {
			has_unknown_intrinsic = true
		}
		if d.code == diag.DIAG_T_JSX_MISSING_ELEMENT_TYPE {
			has_missing_jsx = true
		}
	}
	testing.expect(t, has_assign_err, "bad prop `title={42}` must trigger DIAG_T_TYPE_NOT_ASSIGNABLE")
	testing.expect(t, !has_unknown_intrinsic, "panel must resolve from tsconfig-dir relative ./src/jsx/jsx-runtime.ts")
	testing.expect(t, !has_missing_jsx, "JSX.Element must resolve from tsconfig-dir relative ./src/jsx/jsx-runtime.ts")
	testing.expect_value(t, len(bag.items), 1)
}

@(test)
test_wave_a_d4_es2023_array_methods_and_nodelist_iterable :: proc(t: ^testing.T) {
	cfg := program.default_load_config()
	cfg.options.jsx = tsconfig.Jsx_Mode.None

	files := [1]program.Memory_File{
		{
			path    = "/app/prelude_es2023_dom.ts",
			content = `
const nums: number[] = [3, 1, 2];
const rev: number[] = nums.toReversed();
const sorted1: number[] = nums.toSorted();
const sorted2: number[] = nums.toSorted((a, b) => a - b);
const spl1: number[] = nums.toSpliced(1);
const spl2: number[] = nums.toSpliced(1, 1);
const spl3: number[] = nums.toSpliced(1, 1, 10, 20);
const replaced: number[] = nums.with(0, 99);
const lastNum: number | undefined = nums.findLast((x) => x > 1);
const lastIdx: number = nums.findLastIndex((x) => x > 1);

const ro: readonly string[] = ["b", "a"];
const roRev: string[] = ro.toReversed();
const roSorted: string[] = ro.toSorted((a, b) => a.localeCompare(b));
const roSpl1: string[] = ro.toSpliced(0);
const roSpl2: string[] = ro.toSpliced(0, 1, "c");
const roWith: string[] = ro.with(1, "z");

declare const doc: Document;
const divs: NodeListOf<HTMLDivElement> = doc.querySelectorAll("div");
const divIter: Iterable<HTMLDivElement> = divs;
const divArr: HTMLDivElement[] = [...divs];
const divFrom: HTMLDivElement[] = Array.from(divs);
for (const [idx, el] of divs.entries()) {
	const n: number = idx;
	const d: HTMLDivElement = el;
	void n;
	void d;
}
for (const k of divs.keys()) {
	const n: number = k;
	void n;
}
for (const v of divs.values()) {
	const d: HTMLDivElement = v;
	void d;
}
divs.forEach((el, idx, list) => {
	const d: HTMLDivElement = el;
	const n: number = idx;
	const l: NodeListOf<HTMLDivElement> = list;
	void d;
	void n;
	void l;
});

declare const root: Element;
const kids: NodeList = root.childNodes;
const kidsIter: Iterable<Node> = kids;
for (const node of kids) {
	const name: string = node.nodeName;
	void name;
}
for (const [i, node] of kids.entries()) {
	const idx: number = i;
	const nd: Node = node;
	void idx;
	void nd;
}
void rev; void sorted1; void sorted2; void spl1; void spl2; void spl3;
void replaced; void lastNum; void lastIdx; void roRev; void roSorted;
void roSpl1; void roSpl2; void roWith; void divIter; void divArr; void divFrom; void kidsIter;
`,
		},
	}
	roots := [1]string{"/app/prelude_es2023_dom.ts"}
	res := check_memory_files(files[:], roots[:], cfg)
	defer check_memory_result_destroy(&res)
	testing.expectf(t, _d4_total_errors(&res) == 0, "expected 0 errors for ES2023 array methods and NodeList iteration, got %d", _d4_total_errors(&res))

	// Negative checks: wrong value type in `.with(...)`, wrong return assignment from `.toReversed()`,
	// wrong item type in `.toSpliced(...)`, and wrong element types from NodeList / NodeListOf iteration.
	bad_cases := [?]struct {
		name: string,
		src:  string,
		code: diag.Diag_Code,
	}{
		{"array_with_wrong_value", `const nums: number[] = [1, 2]; const bad = nums.with(0, "oops");`, diag.DIAG_T_ARG_NOT_ASSIGNABLE},
		{"array_toReversed_wrong_target", `const nums: number[] = [1, 2]; const bad: string[] = nums.toReversed();`, diag.DIAG_T_TYPE_NOT_ASSIGNABLE},
		{"array_toSpliced_wrong_item", `const nums: number[] = [1, 2]; const bad = nums.toSpliced(0, 1, "oops");`, diag.DIAG_T_NO_OVERLOAD_MATCHES},
		{"nodelist_for_of_wrong_elem_type", `declare const root: Element; for (const node of root.childNodes) { const bad: number = node; void bad; }`, diag.DIAG_T_TYPE_NOT_ASSIGNABLE},
		{"nodelistof_spread_wrong_elem_type", `declare const doc: Document; const bad: number[] = [...doc.querySelectorAll("div")]; void bad;`, diag.DIAG_T_TYPE_NOT_ASSIGNABLE},
		{"nodelistof_values_wrong_elem_type", `declare const doc: Document; for (const el of doc.querySelectorAll("div").values()) { const bad: number = el; void bad; }`, diag.DIAG_T_TYPE_NOT_ASSIGNABLE},
	}
	for tc in bad_cases {
		bf := [1]program.Memory_File{{path = "/app/bad.ts", content = tc.src}}
		br := [1]string{"/app/bad.ts"}
		bres := check_memory_files(bf[:], br[:], cfg)
		defer check_memory_result_destroy(&bres)
		testing.expectf(t, _d4_has_code(&bres, tc.code), "[%s] expected %v", tc.name, tc.code)
	}
}
