#+vet explicit-allocators
package checker

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "mimir:diag"
import sp "mimir:span"
import program "mimir_check:program"

// =============================================================================
// 1. P3-D: `bag_sort_and_dedup` preserves distinct `TS2318` global type names
// =============================================================================

@(test)
test_w3_diag_bag_dedup_preserves_distinct_found_and_expected :: proc(t: ^testing.T) {
	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, context.allocator), nil)
	defer diag.bag_destroy(&bag)

	sid := sp.Source_Id(1)
	d_disp := diag.Diagnostic{
		span      = sp.SPAN_EMPTY,
		source_id = sid,
		code      = diag.DIAG_T_CANNOT_FIND_NAME,
		severity  = .Error,
		tag       = "cannot_find_global_type",
		expected  = "global type",
		found     = "Disposable",
	}
	d_async_disp := diag.Diagnostic{
		span      = sp.SPAN_EMPTY,
		source_id = sid,
		code      = diag.DIAG_T_CANNOT_FIND_NAME,
		severity  = .Error,
		tag       = "cannot_find_global_type",
		expected  = "global type",
		found     = "AsyncDisposable",
	}
	d_disp_dup := d_disp

	diag.bag_push(&bag, d_disp)
	diag.bag_push(&bag, d_async_disp)
	diag.bag_push(&bag, d_disp_dup)

	diag.bag_sort_and_dedup(&bag)

	testing.expect_value(t, len(bag.items), 2)
	testing.expect_value(t, bag.error_count, u32(2))
	testing.expect_value(t, bag.items[0].found, "AsyncDisposable")
	testing.expect_value(t, bag.items[1].found, "Disposable")
}

@(test)
test_w3_using_and_await_using_emit_both_missing_global_types :: proc(t: ^testing.T) {
	cfg := program.default_load_config()
	cfg.use_builtin_prelude = false
	cfg.options.no_lib = false

	src := `
		async function cleanup(a: any, b: any) {
			await using x = a;
			using y = b;
			void [x, y];
		}
	`
	files := [1]program.Memory_File{
		{path = "/app/cleanup.ts", content = src},
	}
	roots := [1]string{"/app/cleanup.ts"}

	prog, _ := program.program_load_memory(files[:], roots[:], cfg, context.allocator)
	testing.expect(t, prog != nil)
	defer program.program_destroy(prog)

	// Verify both missing global types survive program_load_memory's bag_sort_and_dedup.
	saw_disp := false
	saw_async_disp := false
	for d in prog.diags.items {
		if d.code == diag.DIAG_T_CANNOT_FIND_NAME && d.tag == "cannot_find_global_type" {
			if d.found == "Disposable" {
				saw_disp = true
			} else if d.found == "AsyncDisposable" {
				saw_async_disp = true
			}
		}
	}
	testing.expect(t, saw_disp, "expected TS2318 for missing Disposable")
	testing.expect(t, saw_async_disp, "expected TS2318 for missing AsyncDisposable")

	// Verify both also survive check_program_parallel's final merge + bag_sort_and_dedup.
	out_bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&out_bag, diag.Bag_Options{unlimited = true}, context.allocator), nil)
	defer diag.bag_destroy(&out_bag)
	_, _ = check_program_parallel(prog, &out_bag, Check_Pool_Options{worker_count = 1}, context.allocator)

	saw_disp_chk := false
	saw_async_disp_chk := false
	for d in out_bag.items {
		if d.code == diag.DIAG_T_CANNOT_FIND_NAME && d.tag == "cannot_find_global_type" {
			if d.found == "Disposable" {
				saw_disp_chk = true
			} else if d.found == "AsyncDisposable" {
				saw_async_disp_chk = true
			}
		}
	}
	testing.expect(t, saw_disp_chk, "expected TS2318 Disposable after parallel check")
	testing.expect(t, saw_async_disp_chk, "expected TS2318 AsyncDisposable after parallel check")
}

// =============================================================================
// 2. P3-E: `@ts-expect-error` suppresses program-level `TS2307` without TS2578
// =============================================================================

@(test)
test_w3_ts_expect_error_suppresses_cannot_find_module_without_unused_error :: proc(t: ^testing.T) {
	// 1. Positive: `// @ts-expect-error` suppresses `TS2307` cleanly (0 errors, no TS2578).
	{
		res := check_memory_files(
			[]program.Memory_File{
				{
					path    = "/app/sortFields.ts",
					content = "// @ts-expect-error\nimport toposort from 'toposort';\nexport const fn = toposort;\n",
				},
			},
			[]string{"/app/sortFields.ts"},
			program.default_load_config(),
			context.allocator,
		)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, len(res.diags.items), 0)
	}

	// 2. Positive: block comment `/* @ts-expect-error */` and intervening comment line suppress TS2307.
	{
		res := check_memory_files(
			[]program.Memory_File{
				{
					path    = "/app/block.ts",
					content = "/* @ts-expect-error missing types */\nimport a from 'missing-pkg-a';\n// @ts-expect-error\n// note about pkg-b\nimport b from 'missing-pkg-b';\nexport const pair = [a, b];\n",
				},
			},
			[]string{"/app/block.ts"},
			program.default_load_config(),
			context.allocator,
		)
		defer check_memory_result_destroy(&res)
		testing.expect_value(t, len(res.diags.items), 0)
	}

	// 3. Positive: multi-file program (non-zero `base_offset`) with `check_program_parallel`.
	{
		files := [2]program.Memory_File{
			{path = "/app/first.ts", content = "export const hello: string = 'world';\n"},
			{path = "/app/second.ts", content = "import { hello } from './first';\n// @ts-expect-error\nimport missing from 'nonexistent-dep';\nexport const out = [hello, missing];\n"},
		}
		roots := [2]string{"/app/first.ts", "/app/second.ts"}
		prog, _ := program.program_load_memory(files[:], roots[:], program.default_load_config(), context.allocator)
		testing.expect(t, prog != nil)
		defer program.program_destroy(prog)

		diags: diag.Diag_Bag
		testing.expect_value(t, diag.bag_init(&diags, diag.Bag_Options{unlimited = true}, context.allocator), nil)
		defer diag.bag_destroy(&diags)

		ok, _ := check_program_parallel(prog, &diags, Check_Pool_Options{worker_count = 2}, context.allocator)
		testing.expect(t, ok, "expected 0 errors in parallel check with @ts-expect-error over TS2307")
		testing.expect_value(t, len(diags.items), 0)
	}

	// 4. Negative: `// @ts-expect-error` over a VALID import MUST still emit `unused_ts_expect_error` (TS2578).
	{
		res := check_memory_files(
			[]program.Memory_File{
				{path = "/app/existing.ts", content = "export const ok = 42;\n"},
				{path = "/app/consumer.ts", content = "// @ts-expect-error\nimport { ok } from './existing';\nexport const v = ok;\n"},
			},
			[]string{"/app/consumer.ts"},
			program.default_load_config(),
			context.allocator,
		)
		defer check_memory_result_destroy(&res)
		has_unused := false
		for d in res.diags.items {
			if d.tag == "unused_ts_expect_error" {
				has_unused = true
			}
		}
		testing.expect(t, has_unused, "expected TS2578 unused_ts_expect_error for valid import")
	}

	// 5. Negative: non-trivia statement between `// @ts-expect-error` and missing import does NOT suppress TS2307.
	{
		res := check_memory_files(
			[]program.Memory_File{
				{
					path    = "/app/separated.ts",
					content = "// @ts-expect-error\nconst unrelated = 1;\nimport missing from 'nonexistent-pkg';\nexport const out = [unrelated, missing];\n",
				},
			},
			[]string{"/app/separated.ts"},
			program.default_load_config(),
			context.allocator,
		)
		defer check_memory_result_destroy(&res)
		has_unused := false
		has_missing_mod := false
		for d in res.diags.items {
			if d.tag == "unused_ts_expect_error" {
				has_unused = true
			}
			if d.code == diag.DIAG_T_CANNOT_FIND_MODULE {
				has_missing_mod = true
			}
		}
		testing.expect(t, has_unused, "expected TS2578 when directive precedes valid statement")
		testing.expect(t, has_missing_mod, "expected TS2307 when missing import is not immediately preceded by directive")
	}
}

// =============================================================================
// 3. Perf-8: Linux directory walk include-prefix pruning & parallel fan-out
// =============================================================================

@(test)
test_w3_walk_include_pruning_parallel_fanout_and_symlinks :: proc(t: ^testing.T) {
	tmp_dir, tmp_err := os.make_directory_temp("", "mimir-w3-walk-*", context.allocator)
	testing.expect_value(t, tmp_err, nil)
	defer delete(tmp_dir, context.allocator)
	defer _ = os.remove_all(tmp_dir)

	// Create 24 subdirectories inside `pkgs/core/src/` (exceeds parallel fan-out threshold 16)
	// plus ignored sibling dirs (`docs/`, `examples/`, `scripts/`, `node_modules/`).
	base_src := fmt.tprintf("%s/pkgs/core/src", tmp_dir)
	testing.expect_value(t, os.make_directory_all(base_src), nil)

	for i in 0 ..< 24 {
		sub := fmt.tprintf("%s/fn_%02d", base_src, i)
		testing.expect_value(t, os.make_directory_all(sub), nil)
		file_path := fmt.tprintf("%s/index.ts", sub)
		content := fmt.tprintf("export const fn_%02d = %d;\n", i, i)
		testing.expect_value(t, os.write_entire_file(file_path, content), nil)
	}

	// Symlink to a valid file, broken symlink, and directory symlink loop inside `pkgs/core/src/fn_00`.
	testing.expect_value(t, os.symlink(fmt.tprintf("%s/fn_00/index.ts", base_src), fmt.tprintf("%s/fn_00/alias.ts", base_src)), nil)
	testing.expect_value(t, os.symlink(fmt.tprintf("%s/does_not_exist.ts", base_src), fmt.tprintf("%s/fn_00/broken.ts", base_src)), nil)
	testing.expect_value(t, os.symlink(tmp_dir, fmt.tprintf("%s/fn_00/loop_back", base_src)), nil)

	// Sibling directories that MUST be pruned by `include: ["./pkgs/core/src/**/*.ts"]`.
	for pruned in ([4]string{"docs", "examples", "scripts", "node_modules"}) {
		pdir := fmt.tprintf("%s/%s/nested", tmp_dir, pruned)
		testing.expect_value(t, os.make_directory_all(pdir), nil)
		testing.expect_value(t, os.write_entire_file(fmt.tprintf("%s/ignored.ts", pdir), "export const nope = 0;\n"), nil)
	}

	tc_path := fmt.tprintf("%s/tsconfig.json", tmp_dir)
	testing.expect_value(t, os.write_entire_file(tc_path, `{"include":["./pkgs/core/src/**/*.ts"]}`), nil)

	cfg := program.default_load_config()
	cfg.use_builtin_prelude = false
	cfg.options.no_lib = true

	prog, ok := program.program_load_from_tsconfig(tc_path, cfg, context.allocator)
	testing.expect(t, ok && prog != nil, "expected tsconfig walk + load to succeed cleanly")
	defer program.program_destroy(prog)

	// 24 `fn_XX/index.ts` + 1 valid file symlink `fn_00/alias.ts` = 25 root files.
	testing.expect_value(t, len(prog.root_file_ids), 25)
	for fid in prog.root_file_ids {
		meta, found := program.program_file_by_id(prog, fid)
		testing.expect(t, found)
		testing.expect(t, strings.contains(meta.path, "/pkgs/core/src/"), "pruned dirs must not be included")
		testing.expect(t, !strings.has_suffix(meta.path, "broken.ts"), "broken symlink must be skipped")
	}

	// Empty `include: []` discovers 0 files cleanly.
	tc_empty := fmt.tprintf("%s/tsconfig.empty.json", tmp_dir)
	testing.expect_value(t, os.write_entire_file(tc_empty, `{"include":[]}`), nil)
	prog_empty, ok_empty := program.program_load_from_tsconfig(tc_empty, cfg, context.allocator)
	testing.expect(t, ok_empty && prog_empty != nil)
	defer program.program_destroy(prog_empty)
	testing.expect_value(t, len(prog_empty.root_file_ids), 0)
}

// =============================================================================
// 4. Perf-5: Physical core detection & medium-generic worker scaling
// =============================================================================

@(test)
test_w3_pool_cpulist_and_medium_generic_scaling :: proc(t: ^testing.T) {
	// Linux sysfs cpulist parser.
	testing.expect_value(t, _parse_cpulist_count("0\n"), 1)
	testing.expect_value(t, _parse_cpulist_count("0,6\n"), 2)
	testing.expect_value(t, _parse_cpulist_count("0-1\n"), 2)
	testing.expect_value(t, _parse_cpulist_count("0,2,4,6"), 4)
	testing.expect_value(t, _parse_cpulist_count("0-3,8-11\n"), 8)
	testing.expect_value(t, _parse_cpulist_count(""), 0)
	testing.expect_value(t, _parse_cpulist_count("bad"), 0)

	phys := _detect_physical_core_count()
	logical := os.get_processor_core_count()
	testing.expect(t, phys >= 1, "physical core count must be >= 1")
	if logical > 0 {
		testing.expect(t, phys <= logical, "physical core count must not exceed logical threads")
	}

	// On a 6-physical-core host:
	// - Medium-generic repo (134 files, 16 generic-heavy files >= 12 & >= 10%) scales to 6 workers.
	testing.expect_value(t, pool_auto_worker_count(6, 134, 240_000.0, 16), 6)
	// - Large generic-dense repo (306 files like drizzle-orm) caps cleanly at 6 (no 8-worker SMT oversubscription).
	testing.expect_value(t, pool_auto_worker_count(6, 306, 520_000.0, 120), 6)
	// - Flat repo < 256 files stays strictly at 4 workers.
	testing.expect_value(t, pool_auto_worker_count(6, 200, 380_000.0, 1), 4)

	// Explicit `--threads N` override is always respected cleanly.
	files := [4]program.Memory_File{
		{path = "/app/a.ts", content = "export const a: number = 1;\n"},
		{path = "/app/b.ts", content = "export const b: number = 2;\n"},
		{path = "/app/c.ts", content = "export const c: number = 3;\n"},
		{path = "/app/d.ts", content = "export const d: number = 4;\n"},
	}
	roots := [4]string{"/app/a.ts", "/app/b.ts", "/app/c.ts", "/app/d.ts"}
	prog, _ := program.program_load_memory(files[:], roots[:], program.default_load_config(), context.allocator)
	testing.expect(t, prog != nil)
	defer program.program_destroy(prog)

	bag: diag.Diag_Bag
	testing.expect_value(t, diag.bag_init(&bag, {}, context.allocator), nil)
	defer diag.bag_destroy(&bag)
	ok, stats := check_program_parallel(prog, &bag, Check_Pool_Options{worker_count = 3}, context.allocator)
	testing.expect(t, ok)
	testing.expect_value(t, stats.workers_used, 3)
}

// =============================================================================
// 5. Perf-9: Single-pass SIMD `@ts-ignore` / `@ts-expect-error` marker scan
// =============================================================================

@(test)
test_w3_simd_ts_suppression_marker_scan :: proc(t: ^testing.T) {
	// JSDoc-heavy file with many `@` tags (`@param`, `@returns`, `@type`, `@throws`, `@ts-check`)
	// MUST return false (avoiding full comment-directive scan).
	b: strings.Builder
	strings.builder_init(&b, context.allocator)
	defer strings.builder_destroy(&b)
	for _ in 0 ..< 40 {
		strings.write_string(&b, "/** @name addDays @category Day @param date @returns Date @throws Error @type {number} */\n")
	}
	strings.write_string(&b, "// @ts-check\n// @ts-nocheck\nexport const x = 1;\n")
	jsdoc_src := strings.to_string(b)
	testing.expect(t, !_has_ts_suppression_marker(jsdoc_src), "JSDoc + @ts-check/@ts-nocheck must not trigger suppression scan")

	// Exact boundary offsets across 32-byte SIMD, 16-byte SIMD, and scalar tail paths.
	testing.expect(t, !_has_ts_suppression_marker(""))
	testing.expect(t, !_has_ts_suppression_marker("@ts-ignor"))
	testing.expect(t, _has_ts_suppression_marker("@ts-ignore"))
	testing.expect(t, _has_ts_suppression_marker("@ts-expect-error"))

	pad: [80]u8
	for i in 0 ..< len(pad) {
		pad[i] = 'a'
	}
	for offset in ([?]int{0, 1, 15, 16, 17, 30, 31, 32, 33, 34, 35, 47, 48, 63, 64}) {
		s_ign := fmt.tprintf("%s// @ts-ignore", string(pad[:offset]))
		testing.expectf(t, _has_ts_suppression_marker(s_ign), "expected @ts-ignore match at offset %d", offset)

		s_exp := fmt.tprintf("%s// @ts-expect-error", string(pad[:offset]))
		testing.expectf(t, _has_ts_suppression_marker(s_exp), "expected @ts-expect-error match at offset %d", offset)

		s_trail := fmt.tprintf("%s// @ts-ignore   ", string(pad[:offset]))
		testing.expectf(t, _has_ts_suppression_marker(s_trail), "expected @ts-ignore with trailing spaces at offset %d", offset)
	}
}
