package checker

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"
import "core:time"
import "mimir:diag"
import "mimir:str"
import program "mimir_check:program"
import ct "mimir_check:types"

@(private = "file")
_CB_TIME_LIMIT_MS :: 15000.0 when (.Address in ODIN_SANITIZER_FLAGS) else 500.0

@(private = "file", require_results)
_cb_check_single :: proc(t: ^testing.T, src: string) -> Check_Memory_Result {
	files := [1]program.Memory_File{{path = "/cb_torture.ts", content = src}}
	roots := [1]string{"/cb_torture.ts"}
	res := check_memory_files(files[:], roots[:])
	testing.expect(t, res.prog != nil && res.checker != nil, "check_memory_files failed to load")
	return res
}

// =============================================================================
// Adversarial Torture Test 1 (Layer 1 / P0-1):
// 8-level 16^8 = 4.29B-node anonymous-object DAG type-printer bomb + huge string literal + 100-member enum union.
// =============================================================================
@(test)
test_cb_layer1_8_level_16_pow_8_dag_printer_bomb :: proc(t: ^testing.T) {
	// 1a. Direct Type_Store 8-level 16-way DAG (16^8 = 4,294,967,296 expanded leaves!).
	{
		it: str.Interner
		testing.expect_value(t, str.interner_init(&it, {}, context.allocator), nil)
		defer str.interner_destroy(&it)

		s: ct.Type_Store
		testing.expect_value(t, ct.store_init(&s, context.allocator, context.allocator), nil)
		defer ct.store_destroy(&s)

		prop_atoms: [16]str.Atom
		for i in 0 ..< 16 {
			name := fmt.tprintf("p%d", i)
			a, err := str.interner_intern_copy(&it, name)
			testing.expect_value(t, err, nil)
			prop_atoms[i] = a
		}

		// Level 0 leaf: huge 4096-byte string literal (must also truncate at 128 bytes!).
		huge_lit_buf := make([]u8, 4096)
		defer delete(huge_lit_buf)
		for i in 0 ..< len(huge_lit_buf) {
			huge_lit_buf[i] = 'x'
		}
		huge_lit_str := string(huge_lit_buf)
		huge_atom, ha_err := str.interner_intern_copy(&it, huge_lit_str)
		testing.expect_value(t, ha_err, nil)
		cur, lit_err := ct.make_string_literal(&s, huge_atom, huge_lit_str)
		testing.expect_value(t, lit_err, nil)

		// Verify single huge string literal truncates around 128 bytes.
		lit_printed := ct.type_to_string(&s, &it, cur, context.allocator)
		defer delete(lit_printed, context.allocator)
		testing.expectf(t, len(lit_printed) <= 140, "huge string literal should truncate at 128 bytes, got %d", len(lit_printed))
		testing.expect(t, strings.contains(lit_printed, "..."), "huge string literal should contain ellipsis")

		// Build 8-level 16-way DAG of anonymous objects.
		for _ in 0 ..< 8 {
			obj, o_err := ct.make_object_type(&s, {.Anonymous, .Members_Resolved, .Base_Types_Resolved})
			testing.expect_value(t, o_err, nil)
			for i in 0 ..< 16 {
				testing.expect_value(t, ct.object_add_prop(&s, obj, ct.Prop_Info{
					name    = prop_atoms[i],
					type_id = cur,
				}), nil)
			}
			cur = obj
		}

		t0 := time.now()
		printed := ct.type_to_string(&s, &it, cur, context.allocator, max_depth = 8)
		defer delete(printed, context.allocator)
		elapsed_ms := time.duration_milliseconds(time.since(t0))

		testing.expectf(t, elapsed_ms < _CB_TIME_LIMIT_MS, "8-level 16^8 DAG print took %.1fms (expected <%.0fms)", elapsed_ms, _CB_TIME_LIMIT_MS)
		testing.expectf(t, len(printed) <= 1024, "8-level DAG print exceeded hard byte cap: %d bytes", len(printed))
		testing.expect(t, strings.has_suffix(printed, "..."), "truncated DAG print must end with '...'")
	}

	// 1b. End-to-end TS assignability error printing a wide 8-level anonymous tuple DAG + 128-member enum union.
	{
		b: strings.Builder
		strings.builder_init(&b, context.allocator)
		defer strings.builder_destroy(&b)

		strings.write_string(&b, "type L0 = { p0: number; p1: number; p2: number; p3: number; p4: number; p5: number; p6: number; p7: number };\n")
		for lvl in 1 ..< 8 {
			fmt.sbprintf(&b, "type L%d = [L%d, L%d, L%d, L%d, L%d, L%d, L%d, L%d];\n",
				lvl, lvl - 1, lvl - 1, lvl - 1, lvl - 1, lvl - 1, lvl - 1, lvl - 1, lvl - 1)
		}
		strings.write_string(&b, "declare const dagVal: L7;\nconst badDag: string = dagVal;\nvoid badDag;\n")
		strings.write_string(&b, "enum BigE {\n")
		for i in 0 ..< 128 {
			fmt.sbprintf(&b, "  M%d = %d,\n", i, i)
		}
		strings.write_string(&b, "}\ndeclare const bigEnum: BigE;\nconst badEnum: string = bigEnum;\nvoid badEnum;\n")

		t0 := time.now()
		res := _cb_check_single(t, strings.to_string(b))
		defer check_memory_result_destroy(&res)
		elapsed_ms := time.duration_milliseconds(time.since(t0))
		est_bytes := checker_estimated_bytes(res.checker)

		testing.expectf(t, elapsed_ms < _CB_TIME_LIMIT_MS, "end-to-end DAG + BigE print took %.1fms (expected <%.0fms)", elapsed_ms, _CB_TIME_LIMIT_MS)
		testing.expectf(t, est_bytes < uint(64 * mem.Megabyte), "end-to-end DAG + BigE used %d bytes (expected <64 MiB)", est_bytes)
		for d in res.diags.items {
			testing.expectf(t, len(d.expected) <= 1040 && len(d.found) <= 1040, "diagnostic type strings must be bounded (exp=%d found=%d)", len(d.expected), len(d.found))
		}
	}
}

// =============================================================================
// Adversarial Torture Test 2 (Layer 4 / P0-2):
// 25 GiB template cross-product string bomb (product < 100,000, each string ~256 KiB!).
// =============================================================================
@(test)
test_cb_layer4_25gb_template_cross_product_string_bomb :: proc(t: ^testing.T) {
	b: strings.Builder
	strings.builder_init(&b, context.allocator)
	defer strings.builder_destroy(&b)

	// Build a 64 KiB base string literal via 4 small template doubling steps, then cross-product
	// 16 x 16 x 16 x 24 = 98,304 (< 100,000 cap!) x 256 KiB = ~25.1 GiB!
	strings.write_string(&b, "type S0 = \"")
	for _ in 0 ..< 1024 {
		strings.write_byte(&b, 'a')
	}
	strings.write_string(&b, "\";\n")
	strings.write_string(&b, "type S1 = `${S0}${S0}${S0}${S0}${S0}${S0}${S0}${S0}`;\n") // 8 KiB
	strings.write_string(&b, "type S2 = `${S1}${S1}${S1}${S1}${S1}${S1}${S1}${S1}`;\n") // 64 KiB
	strings.write_string(&b, "type U16 = ")
	for i in 0 ..< 16 {
		if i > 0 { strings.write_string(&b, " | ") }
		fmt.sbprintf(&b, "`${S2}%d`", i)
	}
	strings.write_string(&b, ";\ntype U24 = ")
	for i in 0 ..< 24 {
		if i > 0 { strings.write_string(&b, " | ") }
		fmt.sbprintf(&b, "`${S2}x%d`", i)
	}
	strings.write_string(&b, ";\n")
	strings.write_string(&b, "type Bomb25GB = `${U16}${U16}${U16}${U24}`;\n")
	strings.write_string(&b, "declare const bomb: Bomb25GB;\nvoid bomb;\n")

	t0 := time.now()
	res := _cb_check_single(t, strings.to_string(b))
	defer check_memory_result_destroy(&res)
	elapsed_ms := time.duration_milliseconds(time.since(t0))
	est_bytes := checker_estimated_bytes(res.checker)

	testing.expectf(t, elapsed_ms < _CB_TIME_LIMIT_MS, "25 GiB template bomb took %.1fms (expected <%.0fms)", elapsed_ms, _CB_TIME_LIMIT_MS)
	testing.expectf(t, est_bytes < uint(64 * mem.Megabyte), "25 GiB template bomb used %d bytes (expected <64 MiB)", est_bytes)
	found_limit := false
	for d in res.diags.items {
		if d.code == diag.DIAG_T_TYPE_COMPLEXITY_LIMIT {
			found_limit = true
			break
		}
	}
	testing.expect(t, found_limit, "25 GiB template bomb must emit DIAG_T_TYPE_COMPLEXITY_LIMIT")
}

// =============================================================================
// Adversarial Torture Test 3 (Layer 2 / P0-5):
// 10-deep nested overloaded callback backtracking bomb (8^10 = 1B candidate probes!).
// =============================================================================
@(test)
test_cb_layer2_10_deep_nested_overloaded_callback_backtracking_bomb :: proc(t: ^testing.T) {
	src := `
declare function ov(fn: (x: number) => { a: 1 }): { a: 1 };
declare function ov(fn: (x: string) => { b: 2 }): { b: 2 };
declare function ov(fn: (x: boolean) => { c: 3 }): { c: 3 };
declare function ov(fn: (x: symbol) => { d: 4 }): { d: 4 };

const bomb = ov(x0 =>
  ov(x1 =>
    ov(x2 =>
      ov(x3 =>
        ov(x4 =>
          ov(x5 =>
            ov(x6 =>
              ov(x7 =>
                ov(x8 =>
                  ov(x9 => ({ mismatch: x0, a: x1, b: x2, c: x3, d: x4, e: x5, f: x6, g: x7, h: x8, i: x9 }))
                )
              )
            )
          )
        )
      )
    )
  )
);
void bomb;
`
	t0 := time.now()
	res := _cb_check_single(t, src)
	defer check_memory_result_destroy(&res)
	elapsed_ms := time.duration_milliseconds(time.since(t0))
	est_bytes := checker_estimated_bytes(res.checker)

	testing.expectf(t, elapsed_ms < _CB_TIME_LIMIT_MS, "10-deep overload callback bomb took %.1fms (expected <%.0fms)", elapsed_ms, _CB_TIME_LIMIT_MS)
	testing.expectf(t, est_bytes < uint(64 * mem.Megabyte), "10-deep overload callback bomb used %d bytes (expected <64 MiB)", est_bytes)
	testing.expectf(
		t,
		res.checker.file_overload_probes <= FILE_OVERLOAD_PROBE_BUDGET + 16,
		"overload probes must be bounded (got %d)",
		res.checker.file_overload_probes,
	)
}

// =============================================================================
// Adversarial Torture Test 4 (Layer 2 / P0-3):
// 2,000-stmt x ~4,000-inst per-statement reset bypass bomb.
// Each statement stays far below per-stmt INSTANTIATION_COUNT_BUDGET (200k),
// attempting to bypass per-stmt resets; monotonic FILE_INSTANTIATION_BUDGET MUST trip!
// =============================================================================
@(test)
test_cb_layer2_2000_stmt_4000_inst_reset_bypass_bomb :: proc(t: ^testing.T) {
	b: strings.Builder
	strings.builder_init(&b, context.allocator)
	defer strings.builder_destroy(&b)

	// Eager distributive conditional algebra burning ~3,500-4,000 instantiations per distinct tag `T`
	// (strictly below per-stmt INSTANTIATION_COUNT_BUDGET of 200,000 and below the old 4096-stride check!).
	strings.write_string(&b, "type U64 = ")
	for i in 0 ..< 64 {
		if i > 0 { strings.write_string(&b, " | ") }
		fmt.sbprintf(&b, "\"k%d\"", i)
	}
	strings.write_string(&b, ";\n")
	strings.write_string(&b, `
type Dist1<T, K> = K extends string ? (T extends number ? 1 : 0) : never;
type Burn<T, X = U64> = X extends string ? Dist1<T, U64> : never;
`)
	// 2,000 distinct top-level statements, each with a fresh literal tag so inst_memo never hits across stmts.
	for i in 0 ..< 2000 {
		fmt.sbprintf(&b, "type R%d = Burn<%d>; declare const v%d: R%d; void v%d;\n", i, i, i, i, i)
	}

	t0 := time.now()
	res := _cb_check_single(t, strings.to_string(b))
	defer check_memory_result_destroy(&res)
	elapsed_ms := time.duration_milliseconds(time.since(t0))
	est_bytes := checker_estimated_bytes(res.checker)

	testing.expectf(t, elapsed_ms < _CB_TIME_LIMIT_MS, "2000-stmt reset bypass bomb took %.1fms (expected <%.0fms)", elapsed_ms, _CB_TIME_LIMIT_MS)
	testing.expectf(t, est_bytes < uint(128 * mem.Megabyte), "2000-stmt reset bypass bomb used %d bytes (expected <128 MiB)", est_bytes)
	testing.expectf(
		t,
		res.checker.file_aborted || res.checker.oom || res.checker.store.budget_exceeded,
		"expected file_aborted or OOM circuit breaker to trip (file_inst=%d, types=%d, bytes=%d, diags=%d)",
		res.checker.file_instantiation_count,
		ct.store_type_count(&res.checker.store),
		est_bytes,
		len(res.diags.items),
	)

	// Must emit at most ONE file-level complexity diagnostic per aborted file!
	complexity_diags := 0
	for d in res.diags.items {
		if d.code == diag.DIAG_T_TYPE_COMPLEXITY_LIMIT {
			complexity_diags += 1
		}
	}
	testing.expectf(t, complexity_diags <= 1, "expected at most 1 complexity diag on aborted file, got %d", complexity_diags)
}

// =============================================================================
// Adversarial Torture Test 5 (Layer 4 / P0-6):
// `as NameType` Cartesian mapped-object bomb (200 x 200 = 40,000 props > MAX_MAPPED_OBJECT_PROPS).
// =============================================================================
@(test)
test_cb_layer4_as_nametype_cartesian_mapped_object_bomb :: proc(t: ^testing.T) {
	b: strings.Builder
	strings.builder_init(&b, context.allocator)
	defer strings.builder_destroy(&b)

	strings.write_string(&b, "type A = ")
	for i in 0 ..< 200 {
		if i > 0 { strings.write_string(&b, " | ") }
		fmt.sbprintf(&b, "\"a%d\"", i)
	}
	strings.write_string(&b, ";\ntype B = ")
	for i in 0 ..< 200 {
		if i > 0 { strings.write_string(&b, " | ") }
		fmt.sbprintf(&b, "\"b%d\"", i)
	}
	strings.write_string(&b, ";\n")
	strings.write_string(&b, "type CartesianMapped = { [K in A as `${K}_${B}`]: number };\n")
	strings.write_string(&b, "declare const cm: CartesianMapped;\nconst x: number = cm.a0_b0;\nvoid x;\n")

	t0 := time.now()
	res := _cb_check_single(t, strings.to_string(b))
	defer check_memory_result_destroy(&res)
	elapsed_ms := time.duration_milliseconds(time.since(t0))
	est_bytes := checker_estimated_bytes(res.checker)

	testing.expectf(t, elapsed_ms < _CB_TIME_LIMIT_MS, "Cartesian mapped-object bomb took %.1fms (expected <%.0fms)", elapsed_ms, _CB_TIME_LIMIT_MS)
	testing.expectf(t, est_bytes < uint(64 * mem.Megabyte), "Cartesian mapped-object bomb used %d bytes (expected <64 MiB)", est_bytes)
	found_limit := false
	for d in res.diags.items {
		if d.code == diag.DIAG_T_TYPE_COMPLEXITY_LIMIT {
			found_limit = true
			break
		}
	}
	testing.expect(t, found_limit, "Cartesian mapped-object bomb must emit DIAG_T_TYPE_COMPLEXITY_LIMIT")
}

// =============================================================================
// Adversarial Torture Test 6 (Layer 2 / P0-4):
// Giant union-to-union relation loop bomb (1,000 x 1,000 object union relation > budget_limit 250,000).
// =============================================================================
@(test)
test_cb_layer2_giant_union_to_union_relation_loop_bomb :: proc(t: ^testing.T) {
	b: strings.Builder
	strings.builder_init(&b, context.allocator)
	defer strings.builder_destroy(&b)

	// 800 distinct object members in USrc and 800 disjoint object members in UTgt -> 640,000 structural checks!
	strings.write_string(&b, "type USrc = ")
	for i in 0 ..< 800 {
		if i > 0 { strings.write_string(&b, " | ") }
		fmt.sbprintf(&b, "{{ s%d: number; common: number }}", i)
	}
	strings.write_string(&b, ";\ntype UTgt = ")
	for i in 0 ..< 800 {
		if i > 0 { strings.write_string(&b, " | ") }
		fmt.sbprintf(&b, "{{ t%d: string; common: string }}", i)
	}
	strings.write_string(&b, ";\ndeclare const srcU: USrc;\nconst badRel: UTgt = srcU;\nvoid badRel;\n")

	t0 := time.now()
	res := _cb_check_single(t, strings.to_string(b))
	defer check_memory_result_destroy(&res)
	elapsed_ms := time.duration_milliseconds(time.since(t0))
	est_bytes := checker_estimated_bytes(res.checker)

	testing.expectf(t, elapsed_ms < _CB_TIME_LIMIT_MS, "giant union-to-union relation bomb took %.1fms (expected <%.0fms)", elapsed_ms, _CB_TIME_LIMIT_MS)
	testing.expectf(t, est_bytes < uint(64 * mem.Megabyte), "giant union-to-union relation bomb used %d bytes (expected <64 MiB)", est_bytes)
	testing.expectf(
		t,
		res.checker.relater.relation_count <= res.checker.relater.budget_limit + 64,
		"relation_count must halt promptly at budget_limit (got %d vs %d)",
		res.checker.relater.relation_count,
		res.checker.relater.budget_limit,
	)
}

// =============================================================================
// Layer 3 Verification: Cold-Path Type_Store Ceiling & Worker-Scaled Budget
// =============================================================================
@(test)
test_cb_layer3_store_cold_ceiling_and_worker_budget_scaling :: proc(t: ^testing.T) {
	// 1. Verify Type_Store cold-path max_types ceiling triggers cleanly with 0 leaks.
	{
		s: ct.Type_Store
		testing.expect_value(t, ct.store_init(&s, context.allocator, context.allocator), nil)
		defer ct.store_destroy(&s)

		s.max_types = 600 // slightly above 1 chunk (512 headers)
		hit_oom := false
		for i in 0 ..< 2000 {
			_, err := ct.make_number_literal(&s, f64(i))
			if err == .Out_Of_Memory {
				hit_oom = true
				break
			}
		}
		testing.expect(t, hit_oom, "Type_Store cold-path max_types ceiling must return .Out_Of_Memory")
		testing.expect(t, s.budget_exceeded, "Type_Store.budget_exceeded must be set on ceiling trip")
	}

	// 2. Verify global worker-scaled budget formula `clamp(768 MiB / workers, 128 MiB, 512 MiB)`.
	testing.expect_value(t, _compute_per_worker_budget(DEFAULT_WORKER_MEMORY_BUDGET, 1), uint(512 * mem.Megabyte))
	testing.expect_value(t, _compute_per_worker_budget(DEFAULT_WORKER_MEMORY_BUDGET, 2), uint(384 * mem.Megabyte))
	testing.expect_value(t, _compute_per_worker_budget(DEFAULT_WORKER_MEMORY_BUDGET, 4), uint(192 * mem.Megabyte))
	testing.expect_value(t, _compute_per_worker_budget(DEFAULT_WORKER_MEMORY_BUDGET, 6), uint(128 * mem.Megabyte))
	testing.expect_value(t, _compute_per_worker_budget(DEFAULT_WORKER_MEMORY_BUDGET, 8), uint(128 * mem.Megabyte))
	testing.expect_value(t, _compute_per_worker_budget(0, 4), uint(0))
	testing.expect_value(t, _compute_per_worker_budget(32 * 1024, 2), uint(32 * 1024))
}
