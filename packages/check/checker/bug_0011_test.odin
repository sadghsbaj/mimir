#+vet explicit-allocators
package checker

import "core:log"
import "core:testing"
import "mimir:diag"
import program "mimir_check:program"

@(private = "file", require_results)
_b11_cfg :: proc(unchecked_index: bool) -> program.Load_Config {
	cfg := program.default_load_config()
	cfg.options.strict_null_checks = true
	cfg.options.no_unchecked_indexed_access = unchecked_index
	cfg.options.present += {.Strict_Null_Checks, .No_Unchecked_Indexed_Access}
	return cfg
}

@(private = "file", require_results)
_b11_check :: proc(src: string, cfg: program.Load_Config) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/bug0011.ts", content = src}}
	roots := [1]string{"/app/bug0011.ts"}
	return check_memory_files(files[:], roots[:], cfg, context.allocator)
}

@(private = "file")
_b11_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result, label: string = "") {
	if res.has_errors {
		for d in res.diags.items {
			log.errorf("[%s] unexpected diag code=%v tag=%s expected=%q found=%q hint=%q", label, d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, res.ok, "expected 0 typechecker errors")
}

@(private = "file", require_results)
_b11_count_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> int {
	n := 0
	for d in res.diags.items {
		if d.code == code {
			n += 1
		}
	}
	return n
}

@(test)
test_bug_0011_exact_repro :: proc(t: ^testing.T) {
	cfg := _b11_cfg(true)

	// 1. Optional chaining on destructured array element passes cleanly.
	{
		res := _b11_check(`
			interface Touch { kind: string }
			export function first(hits: Touch[]): boolean {
				const [strike] = hits;
				return strike?.kind === "paddle";
			}
		`, cfg)
		defer check_memory_result_destroy(&res)
		_b11_expect_ok(t, &res, "exact_repro_ok")
	}

	// 2. Direct member access on destructured array element emits T3140 possibly_nullish (same as hits[0].kind).
	{
		res := _b11_check(`
			interface Touch { kind: string }
			export function unsafe(hits: Touch[]): string {
				const [strike] = hits;
				return strike.kind;
			}
			export function indexed(hits: Touch[]): string {
				return hits[0].kind;
			}
		`, cfg)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _b11_count_code(&res, diag.DIAG_T_POSSIBLY_NULLISH), 2)
	}
}

@(test)
test_bug_0011_array_destructuring_positions :: proc(t: ^testing.T) {
	cfg := _b11_cfg(true)

	// Positive: all array/iterable destructuring positions accept `T | undefined`, defaults strip `undefined`,
	// rest keeps `T[]` (not `T[] | undefined`), and for-of row stays `Touch[]`.
	{
		res := _b11_check(`
			interface Touch { kind: string }
			const fallback: Touch = { kind: "fb" };

			export function allPositions(
				hits: Touch[],
				roHits: readonly Touch[],
				iterHits: Iterable<Touch>,
				matrix: Touch[][],
			) {
				// const / let / readonly / Iterable
				const [a, b] = hits;
				const okA: Touch | undefined = a;
				const okB: Touch | undefined = b;
				let [c] = roHits;
				const okC: Touch | undefined = c;
				const [d] = iterHits;
				const okD: Touch | undefined = d;

				// Rest element stays Touch[] (NOT Touch[] | undefined)
				const [first, ...rest] = hits;
				const okFirst: Touch | undefined = first;
				const okRest: Touch[] = rest;
				const restLen: number = rest.length;

				// Default initializer strips undefined
				const [withDef = fallback] = hits;
				const okDef: Touch = withDef;
				const defKind: string = withDef.kind;

				// Explicit undefined default preserves undefined
				const [withUndefDef = undefined] = hits;
				const okUndefDef: Touch | undefined = withUndefDef;

				// Nested array destructuring with default row
				const [[nested] = []] = matrix;
				const okNested: Touch | undefined = nested;

				// Assignment destructuring
				let targetOpt: Touch | undefined;
				[targetOpt] = hits;
				let targetReq: Touch = fallback;
				[targetReq = fallback] = hits;
				let restTarget: Touch[] = [];
				[, ...restTarget] = hits;

				// for-of: row is Touch[], destructured cell is Touch | undefined
				for (const row of matrix) {
					const rowLen: number = row.length;
					void rowLen;
				}
				for (const [cell] of matrix) {
					const okCell: Touch | undefined = cell;
					void okCell;
				}
				for (const [cellDef = fallback] of matrix) {
					const okCellDef: Touch = cellDef;
					void okCellDef;
				}
				for ([targetOpt] of matrix) {
					void targetOpt;
				}
				for ([targetReq = fallback] of matrix) {
					void targetReq;
				}

				void okA; void okB; void okC; void okD;
				void okFirst; void okRest; void restLen;
				void okDef; void defKind; void okUndefDef; void okNested;
				void targetReq; void restTarget;
			}

			export function paramFn([strike]: Touch[], [safe = fallback]: Touch[]): string {
				const k1: string | undefined = strike?.kind;
				const k2: string = safe.kind;
				return k1 ?? k2;
			}

			export const arrowFn = ([strike]: Touch[], [safe = fallback]: Touch[]): string => {
				const k1: string | undefined = strike?.kind;
				const k2: string = safe.kind;
				return k1 ?? k2;
			};

			export function literalArrayDestr(): [number, string] {
				const [n, s] = [1, "ok"];
				let a = 0;
				let b = "";
				[a, b] = [2, "yes"];
				return [n + a, s + b];
			}
		`, cfg)
		defer check_memory_result_destroy(&res)
		_b11_expect_ok(t, &res, "array_positions_ok")
	}

	// Negative: assigning destructured array/iterable elements to non-undefined `Touch` or dereferencing directly fails.
	{
		res := _b11_check(`
			interface Touch { kind: string }
			const fallback: Touch = { kind: "fb" };

			export function negatives(
				hits: Touch[],
				roHits: readonly Touch[],
				iterHits: Iterable<Touch>,
				matrix: Touch[][],
			) {
				const [a] = hits;
				const badA: Touch = a;

				let [b] = roHits;
				const badB: Touch = b;

				const [c] = iterHits;
				const badC: Touch = c;

				// Nested without default -> inner array destructuring sees Touch[] | undefined
				const [[nested]] = matrix;
				void nested;

				// Assignment destructuring into required Touch
				let target: Touch = fallback;
				[target] = hits;

				// for-of destructured cell assigned to required Touch
				for (const [cell] of matrix) {
					const badCell: Touch = cell;
					void badCell;
				}

				// for-of assign-target into required Touch
				for ([target] of matrix) {
					void target;
				}

				// Explicit undefined default still includes undefined
				const [u = undefined] = hits;
				const badU: Touch = u;

				void badA; void badB; void badC; void badU;
			}

			export function paramNeg([strike]: Touch[]): string {
				return strike.kind;
			}

			export const arrowNeg = ([strike]: Touch[]): string => strike.kind;
		`, cfg)
		defer check_memory_result_destroy(&res)
		// 7 type_not_assignable: badA, badB, badC, [target] = hits, badCell, for ([target] of matrix), badU
		testing.expect_value(t, _b11_count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 7)
		// 3 possibly_nullish: [[nested]] = matrix, paramNeg strike.kind, arrowNeg strike.kind
		testing.expect_value(t, _b11_count_code(&res, diag.DIAG_T_POSSIBLY_NULLISH), 3)
	}
}

@(test)
test_bug_0011_tuples_and_unions :: proc(t: ^testing.T) {
	cfg := _b11_cfg(true)

	// Positive: fixed required tuple elements have NO `| undefined`; optional & variadic rest elements DO;
	// union of array & tuple yields `| undefined`; generic tuple vs generic array behave accurately.
	{
		res := _b11_check(`
			interface Touch { kind: string }

			export function tupleCases(
				fixed: [string, number],
				opt: [string, number?],
				variadic: [string, ...number[]],
				unionArrTup: Touch[] | [Touch, Touch],
			) {
				const [f0, f1] = fixed;
				const okF0: string = f0;
				const okF1: number = f1;

				const [o0, o1] = opt;
				const okO0: string = o0;
				const okO1: number | undefined = o1;

				const [v0, v1, ...vRest] = variadic;
				const okV0: string = v0;
				const okV1: number | undefined = v1;
				const okVRest: number[] = vRest;

				const [u0] = unionArrTup;
				const okU0: Touch | undefined = u0;

				void okF0; void okF1; void okO0; void okO1;
				void okV0; void okV1; void okVRest; void okU0;
			}

			export function genericTuple<T extends [string, number]>(t: T): string {
				const [a, b] = t;
				return a + b.toFixed();
			}

			export function genericArr<T extends Touch[]>(arr: T): string | undefined {
				const [first] = arr;
				return first?.kind;
			}
		`, cfg)
		defer check_memory_result_destroy(&res)
		_b11_expect_ok(t, &res, "tuples_unions_ok")
	}

	// Negative: optional tuple elem, variadic rest tuple elem, union of array/tuple, and generic array
	// MUST reject assignment to non-undefined target.
	{
		res := _b11_check(`
			interface Touch { kind: string }

			export function tupleNeg(
				opt: [string, number?],
				variadic: [string, ...number[]],
				unionArrTup: Touch[] | [Touch, Touch],
			) {
				const [, o1] = opt;
				const badO1: number = o1;

				const [, v1] = variadic;
				const badV1: number = v1;

				const [u0] = unionArrTup;
				const badU0: Touch = u0;

				let assignU: Touch = { kind: "a" };
				[assignU] = unionArrTup;

				void badO1; void badV1; void badU0; void assignU;
			}

			export function genericArrNeg<T extends Touch[]>(arr: T): string {
				const [first] = arr;
				return first.kind;
			}
		`, cfg)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, _b11_count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 4)
		testing.expect_value(t, _b11_count_code(&res, diag.DIAG_T_POSSIBLY_NULLISH), 1)
	}
}

@(test)
test_bug_0011_object_destructuring_index_signatures :: proc(t: ^testing.T) {
	cfg := _b11_cfg(true)

	// Positive: declared required properties stay non-undefined; index-signature properties include `| undefined`;
	// defaults strip `undefined`; rest object itself is NOT `| undefined`.
	{
		res := _b11_check(`
			interface Touch { kind: string }
			const fallback: Touch = { kind: "fb" };

			interface Mixed {
				foo: Touch;
				[k: string]: Touch;
			}

			export function objCases(
				rec: Record<string, Touch>,
				dict: { [k: string]: Touch },
				numDict: { [k: number]: Touch },
				arrLike: ArrayLike<Touch>,
				mixed: Mixed,
				fixedRec: Record<"a" | "b", Touch>,
				key: string,
			) {
				// Index signature -> Touch | undefined
				const { foo } = rec;
				const okFoo: Touch | undefined = foo;
				const { bar } = dict;
				const okBar: Touch | undefined = bar;
				const { 0: num0 } = numDict;
				const okNum0: Touch | undefined = num0;
				const { 0: al0 } = arrLike;
				const okAl0: Touch | undefined = al0;
				const { [key]: comp } = rec;
				const okComp: Touch | undefined = comp;

				// Declared required property stays Touch (NO | undefined)
				const { foo: reqFoo, bar: idxBar } = mixed;
				const okReqFoo: Touch = reqFoo;
				const okIdxBar: Touch | undefined = idxBar;
				const { a: recA } = fixedRec;
				const okRecA: Touch = recA;

				// Default strips undefined
				const { foo: withDef = fallback } = rec;
				const okDef: Touch = withDef;

				// Rest keeps index signature and is NOT | undefined
				const { dropped, ...rest } = rec;
				const restVal: Touch | undefined = rest.other;
				void dropped;

				// Assignment destructuring
				let optT: Touch | undefined;
				({ foo: optT } = rec);
				let reqT: Touch = fallback;
				({ foo: reqT = fallback } = rec);
				({ foo: reqT } = mixed);

				void okFoo; void okBar; void okNum0; void okAl0; void okComp;
				void okReqFoo; void okIdxBar; void okRecA; void okDef; void restVal;
				void optT; void reqT;
			}

			export function objParam(
				{ foo }: Record<string, Touch>,
				{ bar = fallback }: Record<string, Touch>,
				{ foo: reqFoo }: Mixed,
			): string {
				return (foo?.kind ?? bar.kind) + reqFoo.kind;
			}
		`, cfg)
		defer check_memory_result_destroy(&res)
		_b11_expect_ok(t, &res, "obj_index_sig_ok")
	}

	// Negative: index-signature destructured properties MUST reject required `Touch` and direct `.kind`.
	{
		res := _b11_check(`
			interface Touch { kind: string }
			const fallback: Touch = { kind: "fb" };
			interface Mixed {
				foo: Touch;
				[k: string]: Touch;
			}

			export function objNeg(
				rec: Record<string, Touch>,
				numDict: { [k: number]: Touch },
				arrLike: ArrayLike<Touch>,
				mixed: Mixed,
				key: string,
			) {
				const { foo } = rec;
				const badFoo: Touch = foo;

				const { 0: n0 } = numDict;
				const badN0: Touch = n0;

				const { 0: a0 } = arrLike;
				const badA0: Touch = a0;

				const { bar } = mixed;
				const badBar: Touch = bar;

				const { [key]: comp } = rec;
				const badComp: Touch = comp;

				let reqT: Touch = fallback;
				({ foo: reqT } = rec);

				for (const { item } of [rec]) {
					const badLoop: Touch = item;
					void badLoop;
				}

				for ({ foo: reqT } of [rec]) {
					void reqT;
				}

				void badFoo; void badN0; void badA0; void badBar; void badComp;
			}

			export function objParamNeg({ foo }: Record<string, Touch>): string {
				return foo.kind;
			}
		`, cfg)
		defer check_memory_result_destroy(&res)
		// 8 type_not_assignable: badFoo, badN0, badA0, badBar, badComp, ({ foo: reqT } = rec), badLoop, for ({ foo: reqT } of [rec])
		testing.expect_value(t, _b11_count_code(&res, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), 8)
		// 1 possibly_nullish: objParamNeg foo.kind
		testing.expect_value(t, _b11_count_code(&res, diag.DIAG_T_POSSIBLY_NULLISH), 1)
	}
}

@(test)
test_bug_0011_disabled_without_flag :: proc(t: ^testing.T) {
	cfg := _b11_cfg(false)

	// When `noUncheckedIndexedAccess: false`, array and index-signature destructuring MUST NOT add `| undefined`.
	res := _b11_check(`
		interface Touch { kind: string }
		export function uncheckedMode(
			hits: Touch[],
			rec: Record<string, Touch>,
			matrix: Touch[][],
			variadic: [string, ...number[]],
		): string {
			const [strike] = hits;
			const { foo } = rec;
			const [[nested]] = matrix;
			const [s, n] = variadic;
			const okS: string = s;
			const okN: number = n;
			let target: Touch = strike;
			[target] = hits;
			({ foo: target } = rec);
			return strike.kind + foo.kind + nested.kind + target.kind + okS + okN.toFixed();
		}
	`, cfg)
	defer check_memory_result_destroy(&res)
	_b11_expect_ok(t, &res, "disabled_without_flag")
}

@(test)
test_bug_0011_cfa_destr_assign_preserves_undefined :: proc(t: ^testing.T) {
	cfg := _b11_cfg(true)
	res := _b11_check(`
		interface Touch { kind: string }
		export function assignNarrow(hits: Touch[]): string {
			let x: Touch | undefined;
			[x] = hits;
			return x.kind;
		}
	`, cfg)
	defer check_memory_result_destroy(&res)
	testing.expect_value(t, _b11_count_code(&res, diag.DIAG_T_POSSIBLY_NULLISH), 1)
}

@(test)
test_self_ref_computed_binding_key_no_crash :: proc(t: ^testing.T) {
	cfg := program.default_load_config()
	cfg.options.strict = false
	cfg.options.strict_null_checks = false
	cfg.options.no_implicit_any = false
	res := _b11_check(`
		for (let {[a]: a} of [{}]) continue;
		for (let {[a]: a} = {}; false; ) continue;
		let {[b]: b} = {};
	`, cfg)
	defer check_memory_result_destroy(&res)
	// Must terminate cleanly without stack overflow and emit TDZ / used-before-declaration errors.
	testing.expect(t, len(res.diags.items) > 0)
}
