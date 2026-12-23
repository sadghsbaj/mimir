#+vet explicit-allocators
package checker

import "core:log"
import "core:testing"
import "core:time"
import "mimir:diag"
import binder "mimir_check:binder"
import program "mimir_check:program"
import ct "mimir_check:types"

@(private = "file", require_results)
_wc2b_check :: proc(src: string) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/app/main.ts", content = src}}
	roots := [1]string{"/app/main.ts"}
	return check_memory_files(files[:], roots[:], program.DEFAULT_LOAD_CONFIG, context.allocator)
}

@(private = "file")
_wc2b_expect_ok :: proc(t: ^testing.T, res: ^Check_Memory_Result) {
	if res.has_errors {
		for d in res.diags.items {
			log.errorf("unexpected diag code=%d tag=%s exp=%q got=%q hint=%q", d.code, d.tag, d.expected, d.found, d.hint)
		}
	}
	testing.expect(t, !res.has_errors, "expected zero type errors")
}

@(private = "file")
_wc2b_has_code :: proc(res: ^Check_Memory_Result, code: diag.Diag_Code) -> bool {
	for d in res.diags.items {
		if d.code == code {
			return true
		}
	}
	return false
}

@(private = "file")
_wc2b_symbol_type :: proc(t: ^testing.T, res: ^Check_Memory_Result, name: string) -> ct.Type_Id {
	main_meta, found := program.program_file_by_path(res.prog, "/app/main.ts")
	testing.expect(t, found, "main.ts must exist")
	if !found {
		return ct.TYPE_NONE
	}
	f := binder.get_file(&res.prog.pb, main_meta.file_id)
	atom, a_ok := lookup_pb_atom(res.checker, name)
	testing.expect(t, a_ok, "symbol atom must exist")
	if !a_ok {
		return ct.TYPE_NONE
	}
	sym := binder.resolve_name(&res.prog.pb, main_meta.file_id, f.program.id, atom)
	return get_type_of_symbol(res.checker, sym)
}

// =============================================================================
// 1. Lazy_Mapped_Table (`TypeScript#64526`): O(1) Single-Key Lookup, Modifiers,
//    Index Signatures & Strict Soundness Fallbacks
// =============================================================================

@(test)
test_wave_c2b_lazy_mapped_single_key_and_modifiers :: proc(t: ^testing.T) {
	// Positive path: 16-property interface wrapped in Partial / Required / Readonly / Pick / Omit / Record
	// resolves accessed single properties in O(1) WITHOUT eagerly materializing all 16 mapped keys!
	res := _wc2b_check(`
		interface BigConfig {
			readonly p0: number;
			p1?: string;
			p2: boolean;
			p3: number;
			p4: string;
			p5: number;
			p6: string;
			p7: number;
			p8: string;
			p9: number;
			p10: string;
			p11: number;
			p12: string;
			p13: number;
			p14: string;
			p15: number;
		}
		type Mutable<T> = { -readonly [K in keyof T]: T[K] };
		type BigKeys = "k0" | "k1" | "k2" | "k3" | "k4" | "k5" | "k6" | "k7" | "k8" | "k9" | "k10";

		declare const part: Partial<BigConfig>;
		declare const req: Required<BigConfig>;
		declare const ro: Readonly<BigConfig>;
		declare const mut: Mutable<BigConfig>;
		declare const picked: Pick<BigConfig, "p0" | "p1" | "p2" | "p3" | "p4" | "p5" | "p6" | "p7" | "p8" | "p9">;
		declare const omitted: Omit<BigConfig, "p15">;
		declare const rec: Record<BigKeys, number>;

		export const a: number | undefined = part.p0;
		export const b: string = req.p1;
		export const c: number = ro.p3;
		mut.p0 = 42;
		export const d: string | undefined = picked.p1;
		export const e: number = omitted.p0;
		export const f: number = rec.k4;
		// Object.prototype fallback still resolves cleanly on lazy mapped types!
		export const s: string = part.toString();
		// Indexed access on lazy mapped types also resolves in O(1).
		export const ia: number | undefined = (0 as unknown as Partial<BigConfig>["p0"]);
	`)
	defer check_memory_result_destroy(&res)
	_wc2b_expect_ok(t, &res)

	c := res.checker
	testing.expect(t, c.lazy_mapped_props.count > 0, "Lazy_Mapped_Table must record lazy single-key resolutions")

	// Prove `part` (`Partial<BigConfig>`), `req`, `ro`, `omitted`, and `rec` stayed LAZY (`resolved_object == TYPE_NONE`)!
	for sym_name in ([5]string{"part", "req", "ro", "omitted", "rec"}) {
		tid := _wc2b_symbol_type(t, &res, sym_name)
		testing.expect_value(t, ct.store_kind(&c.store, tid), ct.Type_Kind.Mapped)
		if md := ct.store_mapped(&c.store, tid); md != nil {
			testing.expect_value(t, md.resolved_object, ct.TYPE_NONE)
		}
	}

	// Negative path: modifiers (+readonly, +?, -?), missing keys, and Omit exclusion MUST still catch errors!
	neg := _wc2b_check(`
		interface BigConfig {
			readonly p0: number;
			p1?: string;
			p2: boolean;
			p3: number;
			p4: string;
			p5: number;
			p6: string;
			p7: number;
			p8: string;
			p9: number;
			p10: string;
			p11: number;
		}
		declare const part: Partial<BigConfig>;
		declare const ro: Readonly<BigConfig>;
		declare const omitted: Omit<BigConfig, "p11">;
		declare const picked: Pick<BigConfig, "p0" | "p1" | "p2" | "p3" | "p4" | "p5" | "p6" | "p7" | "p8" | "p9">;

		const badPartial: number = part.p3;    // T3131: number | undefined not assignable to number
		ro.p3 = 99;                            // T3139: readonly property assign
		picked.p0 = 10;                        // T3139: Pick preserves readonly from source
		const missingOmit = omitted.p11;       // T3137: p11 was omitted
		const missingPick = picked.p11;        // T3137: p11 not in Pick keys
	`)
	defer check_memory_result_destroy(&neg)
	testing.expect(t, _wc2b_has_code(&neg, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), "Partial must add | undefined")
	testing.expect(t, _wc2b_has_code(&neg, diag.DIAG_T_READONLY_ASSIGN), "Readonly and Pick must enforce readonly writes")
	testing.expect(t, _wc2b_has_code(&neg, diag.DIAG_T_PROPERTY_NOT_EXIST), "Omit/Pick must reject excluded/missing keys")
}

@(test)
test_wave_c2b_lazy_mapped_soundness_fallbacks_and_index_sigs :: proc(t: ^testing.T) {
	// 1. Lazy index signature projection + readonly index enforcement without materializing named props.
	res := _wc2b_check(`
		interface BigIndexed {
			p0: number; p1: number; p2: number; p3: number; p4: number;
			p5: number; p6: number; p7: number; p8: number; p9: number;
			[key: string]: number;
		}
		declare const partIdx: Partial<BigIndexed>;
		export const dynVal: number | undefined = partIdx["anything"];

		// 2. Strict soundness gates: key remapping, tuple, array, union, primitive MUST work!
		type Getters<T> = {
			[K in keyof T as ` + "`get${Capitalize<K & string>}`" + `]: () => T[K];
		};
		interface User { name: string; age: number }
		declare const g: Getters<User>;
		export const n: string = g.getName();
		export const a: number = g.getAge();

		const tup: Partial<[string, number]> = ["hi"];
		export const t0: string | undefined = tup[0];

		const arr: Readonly<number[]> = [1, 2, 3];
		export const a0: number = arr[0];

		declare const unionPart: Partial<{ a: number } | { b: string }>;
		export const up: { a?: number } | { b?: string } = unionPart;

		export const primPart: Partial<string> = "still a string";
	`)
	defer check_memory_result_destroy(&res)
	_wc2b_expect_ok(t, &res)

	// Verify `partIdx` stayed lazy even after index lookup!
	part_idx_t := _wc2b_symbol_type(t, &res, "partIdx")
	testing.expect_value(t, ct.store_kind(&res.checker.store, part_idx_t), ct.Type_Kind.Mapped)
	if md := ct.store_mapped(&res.checker.store, part_idx_t); md != nil {
		testing.expect_value(t, md.resolved_object, ct.TYPE_NONE)
	}

	// Readonly index signature on lazy `Readonly<BigIndexed>` rejects writes.
	neg := _wc2b_check(`
		interface BigIndexed {
			p0: number; p1: number; p2: number; p3: number; p4: number;
			p5: number; p6: number; p7: number; p8: number; p9: number;
			[key: string]: number;
		}
		declare const roIdx: Readonly<BigIndexed>;
		roIdx["anything"] = 123;
	`)
	defer check_memory_result_destroy(&neg)
	testing.expect(t, _wc2b_has_code(&neg, diag.DIAG_T_READONLY_ASSIGN), "Readonly<BigIndexed> must reject index writes")
}

// =============================================================================
// 2. Lazy `eval_keyof_type` on Generic `Type_Reference` (Collects Names Without
//    Materializing Unused Props, STILL Instantiates Generic `index_infos.key_type`)
// =============================================================================

@(test)
test_wave_c2b_lazy_keyof_generic_ref_and_index_key_instantiation :: proc(t: ^testing.T) {
	res := _wc2b_check(`
		interface BigDict<K extends string, V> {
			p0: V; p1: V; p2: V; p3: V; p4: V;
			p5: V; p6: V; p7: V; p8: V; p9: V;
			[key: K]: V;
		}
		declare const dictRef: BigDict<"alpha" | "beta", number>;
		type DictKeys = keyof typeof dictRef;

		export const k1: DictKeys = "p0";
		export const k2: DictKeys = "p9";
		export const k3: DictKeys = "alpha";
		export const k4: DictKeys = "beta";
	`)
	defer check_memory_result_destroy(&res)
	_wc2b_expect_ok(t, &res)

	// Prove `dictRef` (`BigDict<"alpha" | "beta", number>`) did NOT eagerly materialize all 10 property types!
	dict_t := _wc2b_symbol_type(t, &res, "dictRef")
	dh := ct.store_header(&res.checker.store, dict_t)
	testing.expect(t, dh != nil && (.Reference in dh.object_flags), "dictRef must be a generic Type_Reference")
	testing.expect(t, dh != nil && (.Members_Resolved not_in dh.object_flags), "keyof must NOT eagerly materialize generic Type_Reference members")

	// Negative check: keys outside both named props and instantiated index key_type MUST fail!
	neg := _wc2b_check(`
		interface BigDict<K extends string, V> {
			p0: V; p1: V; p2: V;
			[key: K]: V;
		}
		type DictKeys = keyof BigDict<"alpha" | "beta", number>;
		const badKey: DictKeys = "gamma";
	`)
	defer check_memory_result_destroy(&neg)
	testing.expect(t, _wc2b_has_code(&neg, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), "unmatched key must not satisfy keyof BigDict")
}

// =============================================================================
// 3. Single Heritage Instantiation & Lazy Ref Partial-to-Full Freeze (incl. Getter/Setter)
// =============================================================================

@(test)
test_wave_c2b_single_heritage_and_lazy_ref_write_type :: proc(t: ^testing.T) {
	res := _wc2b_check(`
		class FluentBase<T> {
			value!: T;
			private _slot!: T;
			get slot(): T { return this._slot; }
			set slot(v: T | null) { if (v !== null) this._slot = v; }
			chain(): this { return this; }
		}
		class Derived extends FluentBase<number> {
			extra: string = "ok";
		}

		const d = new Derived();
		export const v: number = d.chain().value;
		export const ex: string = d.chain().extra;
		d.slot = null;
		export const readSlot: number = d.slot;

		// Lazy single-prop lookup followed by full structural assignability preserves write_type_id!
		declare const fb: FluentBase<string>;
		fb.slot = null;
		const s: string = fb.slot;
		const checkShape: { value: string; slot: string } = fb;
		export const out: string = s + checkShape.value;
	`)
	defer check_memory_result_destroy(&res)
	_wc2b_expect_ok(t, &res)

	// Negative check: getter/setter write_type_id on lazily accessed ref rejects wrong type!
	neg := _wc2b_check(`
		class Box<T> {
			private _v!: T;
			get prop(): T { return this._v; }
			set prop(x: T | null) {}
		}
		declare const b: Box<number>;
		b.prop = "wrong";
	`)
	defer check_memory_result_destroy(&neg)
	testing.expect(t, _wc2b_has_code(&neg, diag.DIAG_T_TYPE_NOT_ASSIGNABLE), "setter write_type_id must reject incompatible write")
}

// =============================================================================
// 4. General Recursive `infer` Conditional Alias (`JoinHelper`-Style) Does Not
//    Explode When Checking Uninstantiated Default Type Parameter Constraints
// =============================================================================

@(test)
test_wave_c2b_recursive_infer_conditional_default_no_explosion :: proc(t: ^testing.T) {
	src := `
		type JoinableItem = string | number | bigint | boolean | null | undefined;
		type JoinPart<V extends JoinableItem> = V extends undefined | null ? "" : V;
		type RecJoin<
			Items extends readonly JoinableItem[],
			Delimiter extends string,
			Result extends string = "",
			Suffix extends string = "",
		> = Items extends readonly []
			? ` + "`${Result}${Suffix}`" + `
			: Items extends readonly [JoinableItem?]
				? ` + "`${Result}${JoinPart<Items[0]>}${Suffix}`" + `
				: Items extends readonly [
					infer First extends JoinableItem,
					...infer Tail extends readonly JoinableItem[],
				]
					? [] extends Tail
						? Tail extends readonly never[]
							? ` + "`${Result}${JoinPart<First>}${Suffix}`" + `
							: ` + "`${Result}${JoinPart<First>}${Delimiter}${RecJoin<Tail, Delimiter>}${Suffix}`" + ` | ` + "`${Result}${JoinPart<First>}${Suffix}`" + `
						: RecJoin<Tail, Delimiter, ` + "`${Result}${JoinPart<First>}${Delimiter}`" + `, Suffix>
					: Items extends readonly [
						...infer Head extends readonly JoinableItem[],
						infer Last extends JoinableItem,
					]
						? [] extends Head
							? Head extends readonly never[]
								? ` + "`${Result}${JoinPart<Last>}${Suffix}`" + `
								: ` + "`${Result}${RecJoin<Head, Delimiter>}${Delimiter}${JoinPart<Last>}${Suffix}`" + ` | ` + "`${Result}${JoinPart<Last>}${Suffix}`" + `
							: RecJoin<Head, Delimiter, Result, ` + "`${Delimiter}${JoinPart<Last>}${Suffix}`" + `>
						: "0" extends keyof Items
							? Items extends readonly [JoinableItem?, ...infer Tail extends readonly JoinableItem[]]
								? RecJoin<[Items[0], ...Tail], Delimiter, Result, Suffix>
								: never
							: Items extends readonly never[]
								? ` + "`${Result}${Suffix}`" + `
								: ` + "`${Result}${string}${Suffix}`" + `;

		type Wrapper<
			Prefix extends JoinableItem[],
			Suffix extends JoinableItem[],
			Delimiter extends string,
			Before extends string = RecJoin<Prefix, Delimiter>,
			After extends string = RecJoin<Suffix, Delimiter>,
		> = ` + "`${Before}${Delimiter}${After}`" + `;

		export const concrete: RecJoin<["a", 1, "b"], "."> = "a.1.b";
	`

	t0 := time.now()
	res := _wc2b_check(src)
	elapsed := time.since(t0)
	defer check_memory_result_destroy(&res)
	_wc2b_expect_ok(t, &res)
	testing.expect(t, !_wc2b_has_code(&res, diag.DIAG_T_TYPE_COMPLEXITY_LIMIT), "must never hit T3156 instantiation budget")
	testing.expect(t, elapsed < 200 * time.Millisecond, "recursive infer alias default constraint check must complete in < 200 ms")

	// Soundness check: invalid constraint `Before extends number = RecJoin<Prefix, Delimiter>` MUST still emit T3144!
	neg := _wc2b_check(`
		type JoinableItem = string | number | bigint | boolean | null | undefined;
		type RecJoin<Items extends readonly JoinableItem[], Delimiter extends string, Result extends string = ""> =
			Items extends readonly []
				? Result
				: Items extends readonly [infer First extends JoinableItem, ...infer Tail extends readonly JoinableItem[]]
					? RecJoin<Tail, Delimiter, ` + "`${Result}${First}${Delimiter}`" + `>
					: ` + "`${Result}${string}`" + `;
		type BadDefault<P extends JoinableItem[], D extends string, B extends number = RecJoin<P, D>> = B;
	`)
	defer check_memory_result_destroy(&neg)
	testing.expect(t, _wc2b_has_code(&neg, diag.DIAG_T_TYPE_ARG_CONSTRAINT), "incompatible default constraint must still emit T3144")
}

// =============================================================================
// 5. Sig_Inst_Cache Bit-29 Inline Type_List_Id Non-Collision & 12 KiB Front-Cache
// =============================================================================

@(test)
test_wave_c2b_front_cache_size_and_sig_inline_list_key :: proc(t: ^testing.T) {
	testing.expect_value(t, INST_FRONT_CACHE_SIZE, 1024)
	testing.expect_value(t, INST_FRONT_CACHE_SIZE * size_of(Inst_Memo_Entry), 12 * 1024)

	// Verify inline 1-element Type_List_Id and pooled multi-element Type_List_Id with
	// identical low bits produce distinct Sig_Inst_Cache keys (bit 29 preserves TYPE_LIST_INLINE_BIT!).
	pooled_raw := u32(1)
	inline_raw := ct.TYPE_LIST_INLINE_BIT | u32(1)
	k_pooled := _sig_inst_pack_key(pooled_raw, true, false)
	k_inline := _sig_inst_pack_key(inline_raw, true, false)
	k_inline_erase := _sig_inst_pack_key(inline_raw, true, true)
	k_mapper := _sig_inst_pack_key(pooled_raw, false, false)

	testing.expect(t, k_pooled != k_inline, "inline 1-elem Type_List_Id must not collide with pooled Type_List_Id")
	testing.expect(t, k_inline != k_inline_erase, "erase_type_params bit must remain distinct")
	testing.expect(t, k_pooled != k_mapper, "Mapper_Id and Type_List_Id keys must remain distinct")
}
