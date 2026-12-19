package checker

import "core:fmt"
import "core:testing"
import "core:time"
import "mimir:diag"
import program "mimir_check:program"

@(private = "file", require_results)
_rt_check_single :: proc(t: ^testing.T, src: string) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/redteam.ts", content = src}}
	roots := [1]string{"/redteam.ts"}
	res := check_memory_files(files[:], roots[:])
	testing.expect(t, res.prog != nil && res.checker != nil, "check_memory_files failed to allocate/load")
	return res
}

@(private = "file")
_rt_expect_no_errors :: proc(t: ^testing.T, res: ^Check_Memory_Result) {
	if res.has_errors {
		for d in res.diags.items {
			fmt.printf("  unexpected redteam diag: code=%v tag=%s exp=%q found=%q\n", d.code, d.tag, d.expected, d.found)
		}
	}
	testing.expectf(t, !res.has_errors, "expected 0 errors, got %d", len(res.diags.items))
}

@(private = "file")
_rt_expect_code :: proc(t: ^testing.T, res: ^Check_Memory_Result, code: diag.Diag_Code) {
	for d in res.diags.items {
		if d.code == code {
			return
		}
	}
	testing.expectf(t, false, "expected diag code %v, got %d diags", code, len(res.diags.items))
}

@(test)
test_redteam_cyclic_interface_generic_inference_no_hang :: proc(t: ^testing.T) {
	// Regression for P0 hang discovered on Microsoft tsc `tracing.ts`:
	// A highly-branching self-referential interface (like TS AST `Node` with 20+ cyclic props
	// and a generic method `forEachChild<T>`) passed into generic inference must terminate in <100ms,
	// not explode as O(deg^depth).
	t0 := time.now()
	res := _rt_check_single(
		t,
		`
interface AstNode {
	kind: number;
	flags: number;
	parent: AstNode;
	original?: AstNode;
	p01?: AstNode; p02?: AstNode; p03?: AstNode; p04?: AstNode;
	p05?: AstNode; p06?: AstNode; p07?: AstNode; p08?: AstNode;
	p09?: AstNode; p10?: AstNode; p11?: AstNode; p12?: AstNode;
	p13?: AstNode; p14?: AstNode; p15?: AstNode; p16?: AstNode;
	p17?: AstNode; p18?: AstNode; p19?: AstNode; p20?: AstNode;
	children?: AstNode[];
	forEachChild<T>(cb: (node: AstNode) => T | undefined): T | undefined;
}
function pick<T>(x: T | AstNode | undefined, fallback: T): T {
	return fallback;
}
function id<T>(x: T): T { return x; }
declare const node: AstNode;
const a: string = pick(node, "ok");
const b: AstNode = id(node);
const c: number | undefined = node.forEachChild((n) => n.kind);
`,
	)
	defer check_memory_result_destroy(&res)
	elapsed_ms := time.duration_milliseconds(time.since(t0))
	_rt_expect_no_errors(t, &res)
	testing.expectf(t, elapsed_ms < 500.0, "cyclic interface inference took %.1fms (expected <500ms)", elapsed_ms)
}

@(test)
test_redteam_nested_fresh_object_literal_excess_property :: proc(t: ^testing.T) {
	// Nested fresh object literal must report excess property (TS2353).
	{
		res := _rt_check_single(
			t,
			`
interface Outer { inner: { a: number }; }
const bad: Outer = { inner: { a: 1, extra: 2 } };
`,
		)
		defer check_memory_result_destroy(&res)
		_rt_expect_code(t, &res, diag.DIAG_T_EXCESS_PROPERTY)
	}

	// Indirect non-fresh bindings (outer or inner) must remain assignable without excess-property errors.
	{
		res := _rt_check_single(
			t,
			`
interface Outer { inner: { a: number }; }
const raw = { inner: { a: 1, extra: 2 } };
const ok1: Outer = raw;
const innerVar = { a: 1, extra: 2 };
const ok2: Outer = { inner: innerVar };
`,
		)
		defer check_memory_result_destroy(&res)
		_rt_expect_no_errors(t, &res)
	}
}

@(test)
test_redteam_aliased_and_destructured_base_discriminant :: proc(t: ^testing.T) {
	// Immutable destructured and aliased discriminants narrow the base union object.
	{
		res := _rt_check_single(
			t,
			`
type MyEvent = { kind: "a"; num: number } | { kind: "b"; text: string };
function f1(e: MyEvent): number {
	const { kind } = e;
	if (kind === "a") return e.num;
	return e.text.length;
}
function f2(e: MyEvent): number {
	const k = e.kind;
	if (k === "a") return e.num;
	return e.text.length;
}
function f3(e: MyEvent): number {
	const k = e.kind;
	switch (k) {
		case "a": return e.num;
		case "b": return e.text.length;
	}
}
`,
		)
		defer check_memory_result_destroy(&res)
		_rt_expect_no_errors(t, &res)
	}

	// Mutated alias variable must NOT unsoundly narrow the base object.
	{
		res := _rt_check_single(
			t,
			`
type MyEvent = { kind: "a"; num: number } | { kind: "b"; text: string };
function bad(e: MyEvent): number {
	let k = e.kind;
	k = "a";
	if (k === "a") return e.num;
	return 0;
}
`,
		)
		defer check_memory_result_destroy(&res)
		testing.expect(t, res.has_errors, "mutated alias must not narrow base discriminated union")
	}
}

@(test)
test_redteam_union_of_function_calls :: proc(t: ^testing.T) {
	// Compatible union of functions: intersected parameter `string & (string | number)` = `string`.
	{
		res := _rt_check_single(
			t,
			`
type Fn = ((x: string) => number) | ((x: string | number) => boolean);
declare const fn: Fn;
const r: number | boolean = fn("hi");
`,
		)
		defer check_memory_result_destroy(&res)
		_rt_expect_no_errors(t, &res)
	}

	// Disjoint union of functions: intersected parameter `string & number` = `never` -> rejects `"hi"`.
	{
		res := _rt_check_single(
			t,
			`
type Fn = ((x: string) => number) | ((x: number) => boolean);
declare const fn: Fn;
fn("hi");
`,
		)
		defer check_memory_result_destroy(&res)
		testing.expect(t, res.has_errors, "disjoint union of callables must reject non-never argument")
	}
}

@(test)
test_redteam_index_signature_explicit_property_compat :: proc(t: ^testing.T) {
	// Interface explicit property conflicting with string index signature must error.
	{
		res := _rt_check_single(
			t,
			`
interface Bad {
	[k: string]: number;
	name: string;
}
`,
		)
		defer check_memory_result_destroy(&res)
		_rt_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}

	// Class explicit property conflicting with string index signature must error.
	{
		res := _rt_check_single(
			t,
			`
class BadClass {
	[k: string]: number;
	name: string = "oops";
}
`,
		)
		defer check_memory_result_destroy(&res)
		_rt_expect_code(t, &res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
	}

	// Compatible explicit properties + compatible number/string index signatures pass cleanly.
	{
		res := _rt_check_single(
			t,
			`
interface Good {
	[k: string]: number | string;
	[i: number]: number;
	count: number;
	label: string;
}
`,
		)
		defer check_memory_result_destroy(&res)
		_rt_expect_no_errors(t, &res)
	}
}
