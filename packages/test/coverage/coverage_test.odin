package test_coverage

import "core:fmt"
import "core:io"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "mimir:arena"
import json "../../json"
import mimir_map "mimir_map:."
import test_core "mimir_test:core"

@(private = "file")
_make_temp_cov_dir :: proc(prefix: string, alloc: mem.Allocator) -> (string, bool) {
	tmp, terr := os.temp_directory(alloc)
	if terr != nil {
		return "", false
	}
	defer delete(tmp, alloc)
	name := fmt.aprintf("%s-%d", prefix, test_core.current_pid(), allocator = alloc)
	defer delete(name, alloc)
	dir, ok := _join_path_alloc(tmp, name, alloc)
	if !ok {
		return "", false
	}
	_ = os.remove_all(dir)
	if mk_err := os.make_directory_all(dir); mk_err != nil {
		delete(dir, alloc)
		return "", false
	}
	return dir, true
}

// Helper to encode a signed integer as Base64-VLQ for test fixture construction.
@(private = "file")
_encode_vlq :: proc(val: i64, b: ^strings.Builder) {
	b64 := "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
	vlq: u64 = (u64(-val) << 1) | 1 if val < 0 else u64(val) << 1
	for {
		digit := vlq & 0x1f
		vlq >>= 5
		if vlq > 0 {
			digit |= 0x20
		}
		strings.write_byte(b, b64[digit])
		if vlq == 0 {
			break
		}
	}
}

@(test)
test_sourcemap_vlq_standard_negative_multisource_and_malformed :: proc(t: ^testing.T) {
	alloc := context.allocator
	a: arena.Arena
	_ = arena.init(&a, arena.Arena_Options{mode = .Growing_VM, reserve_size = 512 * mem.Kilobyte})
	defer arena.destroy(&a)

	// Build a multi-line, multi-source, negative-delta SourceMap v3:
	// Line 1 (gen 1): empty (simulates `;` anchor shift!)
	// Line 2 (gen 2): gen_col 0 -> src 0 ("a.ts"), orig_line 13 (1-based L14), orig_col 0
	//                 gen_col 10 -> src 0 ("a.ts"), orig_line 13 (1-based L14), orig_col 8, name 0 ("foo")
	// Line 3 (gen 3): gen_col 2 -> src 1 ("b.ts"), orig_line 5 (1-based L6, negative line delta -8!), orig_col 0 (negative col delta -8!)
	// Line 4 (gen 4): 1-field unmapped segment at gen_col 0, then mapped at gen_col 4 -> src 1, orig_line 43 (L44), orig_col 2
	mb, _ := strings.builder_make(0, 128, alloc)
	defer strings.builder_destroy(&mb)
	// Line 1 empty:
	strings.write_byte(&mb, ';')
	// Line 2 seg 0: (0, 0, 13, 0)
	_encode_vlq(0, &mb); _encode_vlq(0, &mb); _encode_vlq(13, &mb); _encode_vlq(0, &mb)
	strings.write_byte(&mb, ',')
	// Line 2 seg 1: delta (+10, 0, 0, +8, 0)
	_encode_vlq(10, &mb); _encode_vlq(0, &mb); _encode_vlq(0, &mb); _encode_vlq(8, &mb); _encode_vlq(0, &mb)
	strings.write_byte(&mb, ';')
	// Line 3 seg 0: (2, +1, -8, -8) -> src 1, orig_line 5 (L6), orig_col 0
	_encode_vlq(2, &mb); _encode_vlq(1, &mb); _encode_vlq(-8, &mb); _encode_vlq(-8, &mb)
	strings.write_byte(&mb, ';')
	// Line 4 seg 0 (1-field unmapped): (0)
	_encode_vlq(0, &mb)
	strings.write_byte(&mb, ',')
	// Line 4 seg 1: (+4, 0, +38, +2) -> src 1, orig_line 43 (L44), orig_col 2
	_encode_vlq(4, &mb); _encode_vlq(0, &mb); _encode_vlq(38, &mb); _encode_vlq(2, &mb)

	sources := [2]string{"src/a.ts", "src/b.ts"}
	names := [1]string{"foo"}
	sm, ok := parse_sourcemap_mappings(&a, strings.to_string(mb), sources[:], "", names[:], alloc)
	testing.expect(t, ok, "valid VLQ parsed")
	testing.expect(t, sm.valid, "sm.valid")
	testing.expect_value(t, len(sm.lines), 4)

	// Line 1 is empty.
	p1 := sourcemap_lookup(&sm, 1, 0)
	testing.expect(t, !p1.found, "empty line 1 returns not found")

	// Line 2 lookups.
	p2a := sourcemap_lookup(&sm, 2, 5)
	testing.expect(t, p2a.found, "line 2 col 5 GLB")
	testing.expect_value(t, p2a.source, "src/a.ts")
	testing.expect_value(t, p2a.line, u32(14))
	testing.expect_value(t, p2a.col, u32(0))

	p2b := sourcemap_lookup(&sm, 2, 12)
	testing.expect(t, p2b.found, "line 2 col 12 GLB")
	testing.expect_value(t, p2b.line, u32(14))
	testing.expect_value(t, p2b.col, u32(8))

	// Line 3 negative-delta multi-source lookup.
	p3 := sourcemap_lookup(&sm, 3, 2)
	testing.expect(t, p3.found, "line 3 found")
	testing.expect_value(t, p3.source, "src/b.ts")
	testing.expect_value(t, p3.line, u32(6))
	testing.expect_value(t, p3.col, u32(0))

	// Line 3 col 0 precedes gen_col 2: exact lookup misses, best-line fallback succeeds!
	p3_exact := sourcemap_lookup(&sm, 3, 0)
	testing.expect(t, !p3_exact.found, "exact GLB before first segment returns false")
	p3_best := sourcemap_lookup_line_best(&sm, 3, 0)
	testing.expect(t, p3_best.found, "line-best fallback succeeds")
	testing.expect_value(t, p3_best.line, u32(6))

	// Line 4 unmapped col 0 vs mapped col 4.
	p4_unmapped := sourcemap_lookup(&sm, 4, 1)
	testing.expect(t, !p4_unmapped.found, "1-field unmapped segment returns false")
	p4_mapped := sourcemap_lookup(&sm, 4, 4)
	testing.expect(t, p4_mapped.found, "line 4 col 4 mapped")
	testing.expect_value(t, p4_mapped.line, u32(44))

	// Malformed inputs must NEVER panic and must return ok == false.
	malformed := [6]string{
		"!!!invalid!!!",
		"g",                  // Truncated continuation bit
		"gggggggggggggggg",   // Shift overflow
		"AA",                 // Invalid 2-field segment
		"AAA",                // Invalid 3-field segment
		"AADAA",              // Negative source_idx delta (-1) -> out of bounds
	}
	for bad in malformed {
		_, bad_ok := parse_sourcemap_mappings(&a, bad, sources[:], "", nil, alloc)
		testing.expectf(t, !bad_ok, "malformed VLQ %q must be rejected", bad)
	}
}

@(test)
test_utf16_line_table_emoji_surrogate_pairs :: proc(t: ^testing.T) {
	alloc := context.allocator
	// Line 1: `const a = "🚀";\n` -> 11 ASCII + 2 UTF-16 units (🚀 = 4 UTF-8 bytes) + 3 ASCII (`";\n`) = 16 UTF-16 units!
	// Line 2: `const b = "€🎉";\n` -> 11 + 1 (€ BMP) + 2 (🎉 surrogate pair) + 3 = 17 UTF-16 units (starts at 16, ends at 33)
	// Line 3: `return a + b;` -> starts at UTF-16 offset 33!
	code := "const a = \"🚀\";\nconst b = \"€🎉\";\nreturn a + b;"
	tbl, ok := build_utf16_line_table(code, alloc)
	testing.expect(t, ok, "build table")
	defer utf16_line_table_destroy(&tbl)

	l1, c1 := utf16_offset_to_line_col(&tbl, 13) // right after 🚀 (`"`)
	testing.expect_value(t, l1, u32(1))
	testing.expect_value(t, c1, u32(13))

	l2, c2 := utf16_offset_to_line_col(&tbl, 16) // exact start of line 2
	testing.expect_value(t, l2, u32(2))
	testing.expect_value(t, c2, u32(0))

	l3, c3 := utf16_offset_to_line_col(&tbl, 33) // exact start of line 3
	testing.expect_value(t, l3, u32(3))
	testing.expect_value(t, c3, u32(0))
}

@(test)
test_v8_parse_anchor_w61_and_w209_emoji_nested_branches_and_coalescing :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Synthetic transformed JS (4 lines, line 1 has an emoji surrogate pair!):
	// Line 1 (u16 0..25):   `const tag = "🚀";\n` (18 u16 units!)
	// Line 2 (u16 18..57):  `export function calc(x) { if (x) return 1;\n` (43 u16 units -> ends at 61)
	// Line 3 (u16 61..82):  `  else return 2; }\n` (19 u16 units -> ends at 80)
	// Line 4 (u16 80..115): `export function deadFn() { return 0; }` (38 u16 units -> ends at 118)
	code := "const tag = \"🚀\";\nexport function calc(x) { if (x) return 1;\n  else return 2; }\nexport function deadFn() { return 0; }"
	tbl, _ := build_utf16_line_table(code, alloc)
	defer utf16_line_table_destroy(&tbl)

	u16_l2 := tbl.line_u16_starts[1]
	u16_l3 := tbl.line_u16_starts[2]
	u16_l4 := tbl.line_u16_starts[3]
	u16_end := tbl.total_u16_len

	// Build shifted SourceMap v3 (`anchor_shifted = true` with leading `;`):
	// Gen line 1 (anchor): empty (`;`)
	// Gen line 2 (code line 1) -> orig line 10
	// Gen line 3 (code line 2) -> orig line 11
	// Gen line 4 (code line 3) -> orig line 14 (uncovered else branch!)
	// Gen line 5 (code line 4) -> orig line 44 (uncovered deadFn!)
	mb, _ := strings.builder_make(0, 64, alloc)
	defer strings.builder_destroy(&mb)
	strings.write_byte(&mb, ';') // anchor line
	_encode_vlq(0, &mb); _encode_vlq(0, &mb); _encode_vlq(9, &mb); _encode_vlq(0, &mb); strings.write_byte(&mb, ';')  // L10
	_encode_vlq(0, &mb); _encode_vlq(0, &mb); _encode_vlq(1, &mb); _encode_vlq(0, &mb); strings.write_byte(&mb, ';')  // L11
	_encode_vlq(0, &mb); _encode_vlq(0, &mb); _encode_vlq(3, &mb); _encode_vlq(0, &mb); strings.write_byte(&mb, ';')  // L14
	_encode_vlq(0, &mb); _encode_vlq(0, &mb); _encode_vlq(30, &mb); _encode_vlq(0, &mb)                               // L44

	map_json := fmt.aprintf(
		`{{"version":3,"sources":["/repo/src/calc.ts"],"mappings":"%s"}}`,
		strings.to_string(mb),
		allocator = alloc,
	)
	defer delete(map_json, alloc)

	// Test BOTH wrapperLength = 61 AND wrapperLength = 209!
	wrapper_lens := [2]u32{61, 209}
	for w in wrapper_lens {
		base := w + MIMIR_COV_ANCHOR_LEN
		v8_json := fmt.aprintf(
			`{{"result":[{{"scriptId":"1","url":"/repo/src/calc.ts","functions":[` +
			`{{"functionName":"","isBlockCoverage":true,"ranges":[{{"startOffset":0,"endOffset":%d,"count":1}}]}},` +
			`{{"functionName":"__mimir_cov_anchor__","isBlockCoverage":false,"ranges":[{{"startOffset":%d,"endOffset":%d,"count":0}}]}},` +
			`{{"functionName":"calc","isBlockCoverage":true,"ranges":[{{"startOffset":%d,"endOffset":%d,"count":3}},{{"startOffset":%d,"endOffset":%d,"count":0}}]}},` +
			`{{"functionName":"deadFn","isBlockCoverage":true,"ranges":[{{"startOffset":%d,"endOffset":%d,"count":0}}]}}` +
			`]}}]}}`,
			base + u16_end,
			w, w + MIMIR_COV_ANCHOR_LEN - 1,
			base + u16_l2, base + u16_l4,
			base + u16_l3, base + u16_l4,
			base + u16_l4, base + u16_end,
			allocator = alloc,
		)
		defer delete(v8_json, alloc)

		blobs := [1]string{v8_json}
		trs := [1]V8_Transform_Record{{
			url            = "/repo/src/calc.ts",
			file           = "/repo/src/calc.ts",
			code           = code,
			map_json       = map_json,
			anchor_shifted = true,
		}}

		rep, err := parse_v8_coverage(blobs[:], V8_Parse_Options{
			project_root = "/repo",
			transforms   = trs[:],
		}, alloc)
		defer coverage_report_destroy(&rep)

		testing.expect_value(t, err, Coverage_Error.None)
		testing.expect_value(t, rep.provider, Provider_Kind.Mimir_V8)
		testing.expect_value(t, len(rep.files), 1)

		fc := rep.files[0]
		testing.expect_value(t, fc.rel_path, "src/calc.ts")
		testing.expect_value(t, fc.lines_total, u32(4))
		testing.expect_value(t, fc.lines_hit, u32(2)) // L10, L11 hit; L14, L44 uncovered!
		testing.expect_value(t, fc.funcs_total, u32(2)) // __mimir_cov_anchor__ excluded!
		testing.expect_value(t, fc.funcs_hit, u32(1))
		// P0-4: Single missed child range inside hit parent credits implicit taken sibling -> 1/2 (50%).
		testing.expect_value(t, fc.branches_total, u32(2))
		testing.expect_value(t, fc.branches_hit, u32(1))
		testing.expect_value(t, len(fc.uncovered_lines), 2)
		testing.expect_value(t, fc.uncovered_lines[0], Line_Range{start = 14, end = 14})
		testing.expect_value(t, fc.uncovered_lines[1], Line_Range{start = 44, end = 44})
		testing.expect_value(t, len(fc.uncovered_funcs), 1)
		testing.expect_value(t, fc.uncovered_funcs[0].name, "deadFn")
		testing.expect_value(t, fc.uncovered_funcs[0].line, u32(44))
	}
}

@(test)
test_v8_parse_raw_no_anchor_and_multiworker_merge_and_dir :: proc(t: ^testing.T) {
	alloc := context.allocator
	run_dir, ok := _make_temp_cov_dir("mimir-tcov-v8dir", alloc)
	testing.expect(t, ok, "create run_dir")
	if !ok {
		return
	}
	defer {
		_ = os.remove_all(run_dir)
		delete(run_dir, alloc)
	}

	// Raw JS without anchor (`W = 0`):
	// Line 1 (0..22):  `function pick(flag) {\n`
	// Line 2 (22..45): `  if (flag) return 1;\n`
	// Line 3 (45..64): `  else return 2;\n`
	// Line 4 (64..65): `}`
	code := "function pick(flag) {\n  if (flag) return 1;\n  else return 2;\n}"
	src_file, _ := _join_path_alloc(run_dir, "pick.js", alloc)
	defer delete(src_file, alloc)
	_ = os.write_entire_file(src_file, code)

	// Worker 1 calls pick(true) -> line 2 hit, line 3 missed.
	w1 := fmt.aprintf(
		`{{"result":[{{"scriptId":"1","url":"file://%s","functions":[` +
		`{{"functionName":"","isBlockCoverage":true,"ranges":[{{"startOffset":0,"endOffset":%d,"count":1}}]}},` +
		`{{"functionName":"pick","isBlockCoverage":true,"ranges":[{{"startOffset":0,"endOffset":%d,"count":1}},{{"startOffset":22,"endOffset":44,"count":1}},{{"startOffset":45,"endOffset":62,"count":0}}]}}` +
		`]}}]}}`,
		src_file, len(code), len(code),
		allocator = alloc,
	)
	defer delete(w1, alloc)

	// Worker 2 calls pick(false) -> line 2 missed, line 3 hit!
	w2 := fmt.aprintf(
		`{{"result":[{{"scriptId":"1","url":"file://%s","functions":[` +
		`{{"functionName":"","isBlockCoverage":true,"ranges":[{{"startOffset":0,"endOffset":%d,"count":1}}]}},` +
		`{{"functionName":"pick","isBlockCoverage":true,"ranges":[{{"startOffset":0,"endOffset":%d,"count":1}},{{"startOffset":22,"endOffset":44,"count":0}},{{"startOffset":45,"endOffset":62,"count":1}}]}}` +
		`]}}]}}`,
		src_file, len(code), len(code),
		allocator = alloc,
	)
	defer delete(w2, alloc)

	p1, _ := _join_path_alloc(run_dir, "v8-100-0.json", alloc)
	defer delete(p1, alloc)
	p2, _ := _join_path_alloc(run_dir, "v8-100-1.json", alloc)
	defer delete(p2, alloc)
	_ = os.write_entire_file(p1, w1)
	_ = os.write_entire_file(p2, w2)

	rep, err := parse_v8_coverage_dir(run_dir, run_dir, alloc)
	defer coverage_report_destroy(&rep)

	testing.expect_value(t, err, Coverage_Error.None)
	testing.expect_value(t, len(rep.files), 1)
	fc := rep.files[0]
	testing.expect_value(t, fc.rel_path, "pick.js")
	testing.expect_value(t, fc.lines_hit, fc.lines_total)
	testing.expect_value(t, fc.branches_hit, u32(2))
	testing.expect_value(t, fc.branches_total, u32(2))
	testing.expect_value(t, len(fc.uncovered_lines), 0)
}

@(test)
test_istanbul_parse_coalesced_ranges_sorting_and_filtering :: proc(t: ^testing.T) {
	alloc := context.allocator
	sample := `{
		"/repo/src/full.ts": {
			"path": "/repo/src/full.ts",
			"statementMap": {
				"0": {"start": {"line": 1, "column": 0}, "end": {"line": 1, "column": 10}},
				"1": {"start": {"line": 2, "column": 0}, "end": {"line": 2, "column": 10}}
			},
			"s": {"0": 5, "1": 5},
			"fnMap": {
				"0": {"name": "ok", "decl": {"start": {"line": 1, "column": 0}}, "loc": {"start": {"line": 1, "column": 0}, "end": {"line": 2, "column": 1}}}
			},
			"f": {"0": 5},
			"branchMap": {},
			"b": {}
		},
		"/repo/src/partial.ts": {
			"path": "/repo/src/partial.ts",
			"statementMap": {
				"0": {"start": {"line": 5, "column": 0}, "end": {"line": 5, "column": 10}},
				"1": {"start": {"line": 14, "column": 0}, "end": {"line": 14, "column": 10}},
				"2": {"start": {"line": 15, "column": 0}, "end": {"line": 15, "column": 10}},
				"3": {"start": {"line": 16, "column": 0}, "end": {"line": 16, "column": 10}},
				"4": {"start": {"line": 44, "column": 0}, "end": {"line": 44, "column": 10}}
			},
			"s": {"0": 2, "1": 0, "2": 0, "3": 0, "4": 0},
			"fnMap": {
				"0": {"name": "entry", "decl": {"start": {"line": 5, "column": 0}}, "loc": {"start": {"line": 5, "column": 0}, "end": {"line": 10, "column": 1}}},
				"1": {"name": "fallback", "decl": {"start": {"line": 14, "column": 0}}, "loc": {"start": {"line": 14, "column": 0}, "end": {"line": 16, "column": 1}}}
			},
			"f": {"0": 2, "1": 0},
			"branchMap": {"0": {"type": "if"}},
			"b": {"0": [2, 0]}
		},
		"/repo/node_modules/pkg/index.js": {
			"path": "/repo/node_modules/pkg/index.js",
			"statementMap": {"0": {"start": {"line": 1, "column": 0}, "end": {"line": 1, "column": 5}}},
			"s": {"0": 0},
			"fnMap": {},
			"f": {},
			"branchMap": {},
			"b": {}
		}
	}`

	rep, err := parse_istanbul_coverage(sample, "/repo", .Vitest_V8, alloc)
	defer coverage_report_destroy(&rep)

	testing.expect_value(t, err, Coverage_Error.None)
	testing.expect_value(t, rep.provider, Provider_Kind.Vitest_V8)
	testing.expect_value(t, len(rep.files), 2) // node_modules excluded!

	// Sorted lowest line_pct first: `src/partial.ts` (20%) before `src/full.ts` (100%)!
	f0 := rep.files[0]
	testing.expect_value(t, f0.rel_path, "src/partial.ts")
	testing.expect_value(t, f0.lines_hit, u32(1))
	testing.expect_value(t, f0.lines_total, u32(5))
	testing.expect_value(t, f0.branches_hit, u32(1))
	testing.expect_value(t, f0.branches_total, u32(2))
	testing.expect_value(t, f0.funcs_hit, u32(1))
	testing.expect_value(t, f0.funcs_total, u32(2))
	testing.expect_value(t, len(f0.uncovered_lines), 2)
	testing.expect_value(t, f0.uncovered_lines[0], Line_Range{start = 14, end = 16})
	testing.expect_value(t, f0.uncovered_lines[1], Line_Range{start = 44, end = 44})
	testing.expect_value(t, len(f0.uncovered_funcs), 1)
	testing.expect_value(t, f0.uncovered_funcs[0].name, "fallback")
	testing.expect_value(t, f0.uncovered_funcs[0].line, u32(14))

	f1 := rep.files[1]
	testing.expect_value(t, f1.rel_path, "src/full.ts")
	testing.expect(t, file_is_full_100(f1), "full.ts at 100%")
	testing.expect_value(t, rep.totals.files_full_100, 1)
}

@(test)
test_wrapper_gen_b1_b2_invariants_and_node_syntax_check :: proc(t: ^testing.T) {
	alloc := context.allocator
	dir, ok := _make_temp_cov_dir("mimir-tcov-wrap", alloc)
	testing.expect(t, ok, "create temp dir")
	if !ok {
		return
	}
	defer {
		_ = os.remove_all(dir)
		delete(dir, alloc)
	}

	wf, gen_ok := generate_mimir_v8_wrapper(Wrapper_Config{
		project_root = dir,
		run_dir      = dir,
	}, alloc)
	testing.expect(t, gen_ok, "generate wrapper files")
	defer wrapper_files_destroy(&wf)

	cfg_bytes, err1 := os.read_entire_file(wf.config_path, alloc)
	testing.expect(t, err1 == nil, "read vitest.cov.mjs")
	defer delete(cfg_bytes, alloc)
	cfg_src := string(cfg_bytes)

	setup_bytes, err2 := os.read_entire_file(wf.setup_path, alloc)
	testing.expect(t, err2 == nil, "read setup-cov.mjs")
	defer delete(setup_bytes, alloc)
	setup_src := string(setup_bytes)

	// P0-1 & P1-3 invariants: ESM-safe vitest/package.json -> vite/package.json exports resolution,
	// ZERO bare 'vite' imports, ZERO CJS 'vitest/node' require, vitest.config.* precedence, no error swallowing,
	// root preserved, inline test.projects patched, coverage thresholds cleared.
	testing.expect(t, !strings.contains(cfg_src, "from 'vite'"), "must NEVER bare-import vite")
	testing.expect(t, !strings.contains(cfg_src, `from "vite"`), "must NEVER bare-import vite")
	testing.expect(t, !strings.contains(cfg_src, "resolve('vitest/node')"), "must NEVER CJS-resolve vitest/node")
	testing.expect(t, strings.contains(cfg_src, "projectReq.resolve('vitest/package.json')"), "resolves vitest/package.json")
	testing.expect(t, strings.contains(cfg_src, "vitestReq.resolve('vite/package.json')"), "resolves vite/package.json")
	testing.expect(t, strings.contains(cfg_src, "resolvePackageEsmEntry"), "parses ESM exports map")
	testing.expect(t, strings.contains(cfg_src, "'vitest.config.ts'"), "probes vitest.config.* before vite.config.*")
	testing.expect(t, strings.contains(cfg_src, "loadConfigFromFile"), "uses loadConfigFromFile")
	testing.expect(t, strings.contains(cfg_src, "baseConfig.root ?? projectRoot"), "preserves root")
	testing.expect(t, strings.contains(cfg_src, "next.projects"), "injects setupFile into inline test.projects")
	testing.expect(t, strings.contains(cfg_src, "delete testCfg.coverage.thresholds"), "clears coverage thresholds")
	testing.expect(t, !strings.contains(cfg_src, "function __mimir_cov_anchor__()"), "no pre-SSR source mutation")

	// P0-2, P0-3, P1-9 invariants: Debugger.enable + Debugger.scriptParsed + Debugger.getScriptSource,
	// process[Symbol.for('mimir.cov.session')] singleton (vmThreads safe), per-session nonce, virtual asset filter.
	testing.expect(t, strings.contains(setup_src, "Symbol.for('mimir.cov.session')"), "process-anchored singleton")
	testing.expect(t, strings.contains(setup_src, "Debugger.enable"), "enables V8 Debugger")
	testing.expect(t, strings.contains(setup_src, "Debugger.scriptParsed"), "tracks parsed scripts & sourceMapURL")
	testing.expect(t, strings.contains(setup_src, "Debugger.getScriptSource"), "captures exact post-SSR script source")
	testing.expect(t, strings.contains(setup_src, "Profiler.startPreciseCoverage"), "starts V8 precise coverage")
	testing.expect(t, strings.contains(setup_src, "Profiler.takePreciseCoverage"), "flushes V8 precise coverage")
	testing.expect(t, strings.contains(setup_src, "VIRTUAL_ASSET_QUERY_RE"), "skips virtual CSS/asset queries")

	// Verify both generated `.mjs` files pass real `node --check` ESM syntax validation if Node is installed!
	when ODIN_OS == .Linux || ODIN_OS == .Darwin {
		chk1 := [3]string{"node", "--check", wf.config_path}
		r1 := test_core.run_command_with_pgid_timeout(test_core.Proc_Options{
			argv       = chk1[:],
			timeout_ms = 5000,
		}, alloc)
		if r1.err != .Executable_Not_Found {
			testing.expect_value(t, r1.err, test_core.Proc_Error.None)
			testing.expect_value(t, r1.exit_code, 0)
		}

		chk2 := [3]string{"node", "--check", wf.setup_path}
		r2 := test_core.run_command_with_pgid_timeout(test_core.Proc_Options{
			argv       = chk2[:],
			timeout_ms = 5000,
		}, alloc)
		if r2.err != .Executable_Not_Found {
			testing.expect_value(t, r2.err, test_core.Proc_Error.None)
			testing.expect_value(t, r2.exit_code, 0)
		}
	}
}

@(test)
test_map_join_real_sqlite_uncovered_exports_and_formatters :: proc(t: ^testing.T) {
	alloc := context.allocator
	root, ok := _make_temp_cov_dir("mimir-tcov-mapjoin", alloc)
	testing.expect(t, ok, "create temp workspace")
	if !ok {
		return
	}
	defer {
		_ = os.remove_all(root)
		delete(root, alloc)
	}

	src_dir, _ := _join_path_alloc(root, "src", alloc)
	defer delete(src_dir, alloc)
	_ = os.make_directory_all(src_dir)

	// Write a real TypeScript file with:
	// - L1..3: covered export `verifyToken`
	// - L5..7: uncovered export `refreshSession`
	// - L9..11: uncovered non-exported local `internalPad` (MUST NOT be in uncovered_exports!)
	auth_ts := "export function verifyToken(t: string): boolean {\n  return t.length > 0;\n}\n\nexport function refreshSession(id: string): string {\n  return id + ':new';\n}\n\nfunction internalPad(s: string): string {\n  return ' ' + s;\n}\n"
	auth_path, _ := _join_path_alloc(src_dir, "auth.ts", alloc)
	defer delete(auth_path, alloc)
	_ = os.write_entire_file(auth_path, auth_ts)

	// Build a REAL `.mimir/cache/index.v1.sqlite` via `mimir_map.sync_workspace`!
	cache_dir, _ := _join_path_alloc(root, ".mimir/cache", alloc)
	defer delete(cache_dir, alloc)
	sync_res, sync_err := mimir_map.sync_workspace(mimir_map.Map_Options{
		project_root = root,
		cache_dir    = ".mimir/cache",
	}, alloc)
	testing.expect_value(t, sync_err, mimir_map.Map_Error.None)
	testing.expect(t, sync_res.total_files >= 1, "mimir_map indexed src/auth.ts")

	db_path, _ := _join_path_alloc(cache_dir, "map/index.v1.sqlite", alloc)
	defer delete(db_path, alloc)
	testing.expect(t, os.is_file(db_path), "index.v1.sqlite exists")

	// Construct Istanbul coverage where L2 (`verifyToken`) is hit, L6 (`refreshSession`) & L10 (`internalPad`) have 0 hits,
	// plus a 100%-covered file `src/ok.ts` so we also verify `(+1 file at 100%)` formatting.
	cov_json := fmt.aprintf(`{{
		"%s": {{
			"path": "%s",
			"statementMap": {{
				"0": {{"start": {{"line": 2, "column": 2}}, "end": {{"line": 2, "column": 22}}}},
				"1": {{"start": {{"line": 6, "column": 2}}, "end": {{"line": 6, "column": 21}}}},
				"2": {{"start": {{"line": 10, "column": 2}}, "end": {{"line": 10, "column": 17}}}}
			}},
			"s": {{"0": 4, "1": 0, "2": 0}},
			"fnMap": {{
				"0": {{"name": "verifyToken", "decl": {{"start": {{"line": 1, "column": 0}}}}, "loc": {{"start": {{"line": 1, "column": 0}}, "end": {{"line": 3, "column": 1}}}}}},
				"1": {{"name": "refreshSession", "decl": {{"start": {{"line": 5, "column": 0}}}}, "loc": {{"start": {{"line": 5, "column": 0}}, "end": {{"line": 7, "column": 1}}}}}},
				"2": {{"name": "internalPad", "decl": {{"start": {{"line": 9, "column": 0}}}}, "loc": {{"start": {{"line": 9, "column": 0}}, "end": {{"line": 11, "column": 1}}}}}}
			}},
			"f": {{"0": 4, "1": 0, "2": 0}},
			"branchMap": {{}},
			"b": {{}}
		}},
		"%s/src/ok.ts": {{
			"path": "%s/src/ok.ts",
			"statementMap": {{"0": {{"start": {{"line": 1, "column": 0}}, "end": {{"line": 1, "column": 10}}}}}},
			"s": {{"0": 1}},
			"fnMap": {{}},
			"f": {{}},
			"branchMap": {{}},
			"b": {{}}
		}}
	}}`, auth_path, auth_path, root, root, allocator = alloc)
	defer delete(cov_json, alloc)

	rep, cerr := parse_istanbul_coverage(cov_json, root, .Vitest_V8, alloc)
	defer coverage_report_destroy(&rep)
	testing.expect_value(t, cerr, Coverage_Error.None)

	joined := join_uncovered_exports(&rep, db_path, alloc)
	testing.expect(t, joined, "map_join succeeded against real index.v1.sqlite")
	testing.expect(t, rep.map_joined, "rep.map_joined set")

	testing.expect_value(t, len(rep.files), 2)
	f_auth := rep.files[0]
	testing.expect_value(t, f_auth.rel_path, "src/auth.ts")
	testing.expect_value(t, len(f_auth.uncovered_exports), 1)
	testing.expect_value(t, f_auth.uncovered_exports[0].qualname, "refreshSession")
	testing.expect_value(t, f_auth.uncovered_exports[0].start_line, u32(5))

	// Compact formatting assertions.
	cb, _ := strings.builder_make(0, 512, alloc)
	defer strings.builder_destroy(&cb)
	format_coverage(strings.to_writer(&cb), &rep, .Compact)
	compact := strings.to_string(cb)
	testing.expect(t, strings.contains(compact, "coverage (vitest-v8):"), "compact header with provider")
	testing.expect(t, strings.contains(compact, "src/auth.ts"), "lowest-coverage file listed")
	testing.expect(t, strings.contains(compact, "uncovered_export: refreshSession@L5"), "uncovered_export surfaced")
	testing.expect(t, strings.contains(compact, "(+1 file at 100%)"), "100% file folded")

	// Strict RFC 8259 JSONL validation via `packages/json`.
	jb, _ := strings.builder_make(0, 1024, alloc)
	defer strings.builder_destroy(&jb)
	format_coverage(strings.to_writer(&jb), &rep, .Jsonl)
	jsonl := strings.to_string(jb)

	parse_arena: arena.Arena
	_ = arena.init(&parse_arena, arena.Arena_Options{mode = .Growing_VM, reserve_size = 512 * mem.Kilobyte})
	defer arena.destroy(&parse_arena)

	file_lines := 0
	saw_summary := false
	rest := jsonl
	for len(rest) > 0 {
		nl := strings.index_byte(rest, '\n')
		line: string
		if nl < 0 {
			line = rest
			rest = ""
		} else {
			line = rest[:nl]
			rest = rest[nl + 1:]
		}
		if len(line) == 0 {
			continue
		}
		arena.reset(&parse_arena)
		pr := json.parse_string(&parse_arena, line, nil, json.JSON_OPTIONS_STRICT)
		testing.expect(t, !pr.has_errors && pr.doc != nil && pr.doc.has_root, "coverage JSONL must be strict RFC 8259 JSON")
		if obj, o_ok := json.value_object(&pr.doc.root); o_ok {
			typ, _ := json.object_get_string(obj, "type")
			if typ == "coverage_file" {
				file_lines += 1
			} else if typ == "coverage_summary" {
				saw_summary = true
				prov, _ := json.object_get_string(obj, "provider")
				testing.expect_value(t, prov, "vitest-v8")
				mj, _ := json.object_get_bool(obj, "map_joined")
				testing.expect(t, mj, "map_joined reflected in JSONL summary")
			}
		}
	}
	testing.expect_value(t, file_lines, 2)
	testing.expect(t, saw_summary, "coverage_summary emitted")

	// Nonexistent DB path returns false gracefully.
	testing.expect(t, !join_uncovered_exports(&rep, "/nonexistent/index.v1.sqlite", alloc), "missing DB returns false")

	// Freshness guard: modifying the file size on disk causes stale DB rows to be skipped cleanly.
	_ = os.write_entire_file(auth_path, "export function changed() {}\n")
	rep_stale, cerr2 := parse_istanbul_coverage(cov_json, root, .Vitest_V8, alloc)
	defer coverage_report_destroy(&rep_stale)
	testing.expect_value(t, cerr2, Coverage_Error.None)
	testing.expect(t, join_uncovered_exports(&rep_stale, db_path, alloc, check_freshness = true), "db opened")
	testing.expect_value(t, len(rep_stale.files[0].uncovered_exports), 0)
}

@(test)
test_live_node_inspector_setup_cov_end_to_end :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux && ODIN_OS != .Darwin {
		return
	}
	alloc := context.allocator
	dir, ok := _make_temp_cov_dir("mimir-tcov-live-node", alloc)
	testing.expect(t, ok, "create temp dir")
	if !ok {
		return
	}
	defer {
		_ = os.remove_all(dir)
		delete(dir, alloc)
	}

	// Use a dedicated run_dir separate from project_root (matches real sandbox layout!).
	run_dir, _ := _join_path_alloc(dir, ".mimir-run", alloc)
	defer delete(run_dir, alloc)

	wf, gen_ok := generate_mimir_v8_wrapper(Wrapper_Config{
		project_root = dir,
		run_dir      = run_dir,
	}, alloc)
	testing.expect(t, gen_ok, "generate setup-cov.mjs")
	defer wrapper_files_destroy(&wf)

	// Write a real ES module with `'use strict'` prologue, a covered function `liveAdd`,
	// and an uncalled function `liveUnused` (proving P0-2/P0-3 zero-mutation Debugger capture!).
	mod_path, _ := _join_path_alloc(dir, "math_mod.mjs", alloc)
	defer delete(mod_path, alloc)
	mod_src := "'use strict';\nexport function liveAdd(a, b) {\n  return a + b;\n}\n\nexport function liveUnused(x) {\n  const y = x * 2;\n  return y + 1;\n}\n"
	_ = os.write_entire_file(mod_path, mod_src)

	entry_path, _ := _join_path_alloc(dir, "run.mjs", alloc)
	defer delete(entry_path, alloc)
	entry_src := "import { liveAdd } from './math_mod.mjs';\nif (liveAdd(2, 3) !== 5) process.exit(1);\n"
	_ = os.write_entire_file(entry_path, entry_src)

	// Run real Node with `--import <setup-cov.mjs>` so V8 Debugger+Profiler captures real post-load source & coverage!
	import_arg := fmt.aprintf("--import=file://%s", wf.setup_path, allocator = alloc)
	defer delete(import_arg, alloc)
	argv := [3]string{"node", import_arg, entry_path}
	pr := test_core.run_command_with_pgid_timeout(test_core.Proc_Options{
		argv        = argv[:],
		working_dir = dir,
		timeout_ms  = 5000,
	}, alloc)
	if pr.err == .Executable_Not_Found {
		return
	}
	testing.expect_value(t, pr.err, test_core.Proc_Error.None)
	testing.expect_value(t, pr.exit_code, 0)

	rep, cov_err := parse_v8_coverage_dir(run_dir, dir, alloc)
	defer coverage_report_destroy(&rep)
	testing.expect_value(t, cov_err, Coverage_Error.None)
	testing.expect_value(t, rep.provider, Provider_Kind.Mimir_V8)

	found_mod := false
	for f in rep.files {
		if f.rel_path == "math_mod.mjs" {
			found_mod = true
			testing.expect(t, f.lines_hit > 0, "liveAdd lines covered")
			testing.expect(t, len(f.uncovered_lines) > 0, "liveUnused lines uncovered")
			testing.expect_value(t, len(f.uncovered_funcs), 1)
			if len(f.uncovered_funcs) == 1 {
				testing.expect_value(t, f.uncovered_funcs[0].name, "liveUnused")
				testing.expect_value(t, f.uncovered_funcs[0].line, u32(6))
			}
		}
	}
	testing.expect(t, found_mod, "real Node V8 Debugger+Profiler captured and parsed math_mod.mjs")
}

@(test)
test_redteam_p0_4_realistic_v8_elided_branch_merge :: proc(t: ^testing.T) {
	alloc := context.allocator
	// Real V8 omits any child range whose count === parent.count!
	// Line 1 (0..22):  `function pick(flag) {\n`
	// Line 2 (22..44): `  if (flag) return 1;\n`
	// Line 3 (44..62): `  else return 2;\n`
	// Line 4 (62..63): `}`
	code := "function pick(flag) {\n  if (flag) return 1;\n  else return 2;\n}"

	// Worker 1 calls pick(true): V8 emits ONLY root [0,63):1 and missed else [44,61):0 (NO explicit then range!).
	w1 := fmt.aprintf(
		`{{"result":[{{"scriptId":"1","url":"/repo/src/pick.js","functions":[` +
		`{{"functionName":"","isBlockCoverage":true,"ranges":[{{"startOffset":0,"endOffset":%d,"count":1}}]}},` +
		`{{"functionName":"pick","isBlockCoverage":true,"ranges":[{{"startOffset":0,"endOffset":%d,"count":1}},{{"startOffset":44,"endOffset":61,"count":0}}]}}` +
		`]}}]}}`,
		len(code), len(code), allocator = alloc,
	)
	defer delete(w1, alloc)

	// Worker 2 calls pick(false): V8 emits ONLY root [0,63):1 and missed then [22,43):0 (NO explicit else range!).
	w2 := fmt.aprintf(
		`{{"result":[{{"scriptId":"1","url":"/repo/src/pick.js","functions":[` +
		`{{"functionName":"","isBlockCoverage":true,"ranges":[{{"startOffset":0,"endOffset":%d,"count":1}}]}},` +
		`{{"functionName":"pick","isBlockCoverage":true,"ranges":[{{"startOffset":0,"endOffset":%d,"count":1}},{{"startOffset":22,"endOffset":43,"count":0}}]}}` +
		`]}}]}}`,
		len(code), len(code), allocator = alloc,
	)
	defer delete(w2, alloc)

	trs := [1]V8_Transform_Record{{url = "/repo/src/pick.js", file = "/repo/src/pick.js", code = code}}

	// 1. Worker 1 alone: 1/2 branches (50%), line 3 uncovered, NOT full 100%!
	b1 := [1]string{w1}
	rep1, e1 := parse_v8_coverage(b1[:], V8_Parse_Options{project_root = "/repo", transforms = trs[:]}, alloc)
	defer coverage_report_destroy(&rep1)
	testing.expect_value(t, e1, Coverage_Error.None)
	testing.expect_value(t, len(rep1.files), 1)
	testing.expect_value(t, rep1.files[0].branches_hit, u32(1))
	testing.expect_value(t, rep1.files[0].branches_total, u32(2))
	testing.expect(t, !file_is_full_100(rep1.files[0]), "partial branch file is NOT full 100%")

	// 2. Worker 1 + Worker 2 merged: BOTH elided arms inherit parent count -> 2/2 branches (100%) AND 100% lines!
	b12 := [2]string{w1, w2}
	rep12, e12 := parse_v8_coverage(b12[:], V8_Parse_Options{project_root = "/repo", transforms = trs[:]}, alloc)
	defer coverage_report_destroy(&rep12)
	testing.expect_value(t, e12, Coverage_Error.None)
	testing.expect_value(t, len(rep12.files), 1)
	fc := rep12.files[0]
	testing.expect_value(t, fc.branches_hit, u32(2))
	testing.expect_value(t, fc.branches_total, u32(2))
	testing.expect_value(t, fc.lines_hit, fc.lines_total)
	testing.expect_value(t, len(fc.uncovered_lines), 0)
	testing.expect(t, file_is_full_100(fc), "merged 100% lines + 100% branches + 100% funcs is full 100%")
}

@(test)
test_redteam_p0_5_p1_4_inline_b64_sourcemap_unmapped_boilerplate_and_external_map :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Build a SourceMap v3 mapping ONLY lines 2 & 3 (leaving lines 1 & 4 completely unmapped SSR boilerplate!).
	// Line 1: empty (`;`) -> unmapped `__vite_ssr_exports__`
	// Line 2: -> source 0 (`../src/calc.ts`, with sourceRoot `/repo/dist`), orig line 5 (0-based 4)
	// Line 3: -> source 0, orig line 9 (0-based 8)
	// Line 4: empty (`;`) -> unmapped `export {};`
	mb, _ := strings.builder_make(0, 64, alloc)
	defer strings.builder_destroy(&mb)
	strings.write_byte(&mb, ';') // Line 1 unmapped
	_encode_vlq(0, &mb); _encode_vlq(0, &mb); _encode_vlq(4, &mb); _encode_vlq(0, &mb); strings.write_byte(&mb, ';') // Line 2 -> L5
	_encode_vlq(0, &mb); _encode_vlq(0, &mb); _encode_vlq(4, &mb); _encode_vlq(0, &mb); strings.write_byte(&mb, ';') // Line 3 -> L9

	raw_sm := fmt.aprintf(
		`{{"version":3,"sourceRoot":"/repo/dist","sources":["../src/calc.ts"],"mappings":"%s"}}`,
		strings.to_string(mb), allocator = alloc,
	)
	defer delete(raw_sm, alloc)

	// Encode as base64 inline data URL (with `;charset=utf-8;base64`).
	b64_sm := _encode_base64_test(raw_sm, alloc)
	defer delete(b64_sm, alloc)

	// Post-ssrTransform code with unmapped boilerplate on lines 1 & 4 + comment + closing brace + inline sourcemap!
	code := fmt.aprintf(
		"const __vite_ssr_exports__ = {{}};\nconst ok = run();\nconst missed = fallback();\nexport {{}};\n//# sourceMappingURL=data:application/json;charset=utf-8;base64,%s\n",
		b64_sm, allocator = alloc,
	)
	defer delete(code, alloc)

	// Line 2 (`const ok = run();`) covered, Line 3 (`const missed = fallback();`) uncovered!
	idx_l3 := strings.index(code, "const missed")
	idx_l4 := strings.index(code, "export {};")
	v8_json := fmt.aprintf(
		`{{"result":[{{"scriptId":"1","url":"/@fs/repo/dist/calc.js","functions":[` +
		`{{"functionName":"","isBlockCoverage":true,"ranges":[{{"startOffset":0,"endOffset":%d,"count":1}},{{"startOffset":%d,"endOffset":%d,"count":0}}]}}` +
		`]}}]}}`,
		len(code), idx_l3, idx_l4, allocator = alloc,
	)
	defer delete(v8_json, alloc)

	// Pass ONLY `code` (NO `map_json`!) — `v8_parse` must decode the inline base64 sourcemap automatically!
	trs := [1]V8_Transform_Record{{url = "/@fs/repo/dist/calc.js", file = "/@fs/repo/dist/calc.js", code = code}}
	blobs := [1]string{v8_json}
	rep, err := parse_v8_coverage(blobs[:], V8_Parse_Options{project_root = "/repo", transforms = trs[:]}, alloc)
	defer coverage_report_destroy(&rep)

	testing.expect_value(t, err, Coverage_Error.None)
	testing.expect_value(t, len(rep.files), 1)
	fc := rep.files[0]
	// P1-4: `/repo/dist` + `../src/calc.ts` collapsed cleanly to `src/calc.ts`!
	testing.expect_value(t, fc.rel_path, "src/calc.ts")
	// P0-5: Unmapped boilerplate lines 1 & 4 were SKIPPED (NOT reported as phantom lines 1 & 4)!
	testing.expect_value(t, fc.lines_total, u32(2))
	testing.expect_value(t, fc.lines_hit, u32(1))
	testing.expect_value(t, len(fc.uncovered_lines), 1)
	testing.expect_value(t, fc.uncovered_lines[0], Line_Range{start = 9, end = 9})
	testing.expect_value(t, len(fc.covered_lines), 1)
	testing.expect_value(t, fc.covered_lines[0], Line_Range{start = 5, end = 5})

	// P1-4: Also verify external `.map` file resolution from disk!
	tmp_dir, tok := _make_temp_cov_dir("mimir-tcov-extmap", alloc)
	testing.expect(t, tok, "create temp dir")
	if tok {
		defer {
			_ = os.remove_all(tmp_dir)
			delete(tmp_dir, alloc)
		}
		dist_dir, _ := _join_path_alloc(tmp_dir, "dist", alloc)
		defer delete(dist_dir, alloc)
		_ = os.make_directory_all(dist_dir)

		js_path, _ := _join_path_alloc(dist_dir, "bundle.js", alloc)
		defer delete(js_path, alloc)
		map_path, _ := _join_path_alloc(dist_dir, "bundle.js.map", alloc)
		defer delete(map_path, alloc)

		ext_sm := fmt.aprintf(
			`{{"version":3,"sources":["../src/ext.ts"],"mappings":"%s"}}`,
			strings.to_string(mb), allocator = alloc,
		)
		defer delete(ext_sm, alloc)
		_ = os.write_entire_file(map_path, ext_sm)

		ext_js := "const boot = 1;\nconst ok = run();\nconst missed = 0;\n//# sourceMappingURL=bundle.js.map\n"
		_ = os.write_entire_file(js_path, ext_js)

		ext_v8 := fmt.aprintf(
			`{{"result":[{{"scriptId":"1","url":"file://%s","functions":[` +
			`{{"functionName":"","isBlockCoverage":true,"ranges":[{{"startOffset":0,"endOffset":%d,"count":1}}]}}` +
			`]}}]}}`,
			js_path, len(ext_js), allocator = alloc,
		)
		defer delete(ext_v8, alloc)
		eb := [1]string{ext_v8}
		rep_ext, e_ext := parse_v8_coverage(eb[:], V8_Parse_Options{project_root = tmp_dir}, alloc)
		defer coverage_report_destroy(&rep_ext)
		testing.expect_value(t, e_ext, Coverage_Error.None)
		testing.expect_value(t, len(rep_ext.files), 1)
		testing.expect_value(t, rep_ext.files[0].rel_path, "src/ext.ts")
		testing.expect_value(t, rep_ext.files[0].lines_total, u32(2))
	}
}

@(test)
test_redteam_p0_6_p1_10_class_method_map_join_wal_readonly_and_p1_9_filters :: proc(t: ^testing.T) {
	alloc := context.allocator
	root, ok := _make_temp_cov_dir("mimir-tcov-rt-map", alloc)
	testing.expect(t, ok, "create root")
	if !ok {
		return
	}
	defer {
		_ = os.remove_all(root)
		delete(root, alloc)
	}

	src_dir, _ := _join_path_alloc(root, "src", alloc)
	defer delete(src_dir, alloc)
	_ = os.make_directory_all(src_dir)

	// TS module with:
	// - L1: `export type Token = string;` (ns='type', MUST be excluded!)
	// - L3..10: `export class AuthService` (ns='any'!) with covered `login` (L4..6) & uncovered `revokeAll` (L7..9)!
	// - L12..16: `export class DeadService` (0 hits -> MUST be in uncovered_exports!)
	// - L18..22: `export function partialFn(x: boolean)` (L19 hit, L21 missed + nested callback -> MUST NOT be in uncovered_exports!)
	svc_ts := "export type Token = string;\n\nexport class AuthService {\n  login(): boolean {\n    return true;\n  }\n  revokeAll(): void {\n    console.log('revoked');\n  }\n}\n\nexport class DeadService {\n  ping(): number {\n    return 0;\n  }\n}\n\nexport function partialFn(x: boolean): number {\n  if (x) return 1;\n  const cb = () => 2;\n  return cb();\n}\n"
	svc_path, _ := _join_path_alloc(src_dir, "service.ts", alloc)
	defer delete(svc_path, alloc)
	_ = os.write_entire_file(svc_path, svc_ts)

	cache_dir, _ := _join_path_alloc(root, ".mimir/cache", alloc)
	defer delete(cache_dir, alloc)
	_, sync_err := mimir_map.sync_workspace(mimir_map.Map_Options{
		project_root = root,
		cache_dir    = ".mimir/cache",
	}, alloc)
	testing.expect_value(t, sync_err, mimir_map.Map_Error.None)

	db_path, _ := _join_path_alloc(cache_dir, "map/index.v1.sqlite", alloc)
	defer delete(db_path, alloc)

	// Istanbul coverage: L5 (login) & L19 (partialFn) covered; L8 (revokeAll), L14 (DeadService.ping), L20-21 (partialFn else/cb) uncovered!
	cov_json := fmt.aprintf(`{{
		"%s": {{
			"path": "%s",
			"statementMap": {{
				"0": {{"start": {{"line": 5, "column": 4}}, "end": {{"line": 5, "column": 16}}}},
				"1": {{"start": {{"line": 8, "column": 4}}, "end": {{"line": 8, "column": 27}}}},
				"2": {{"start": {{"line": 14, "column": 4}}, "end": {{"line": 14, "column": 13}}}},
				"3": {{"start": {{"line": 19, "column": 2}}, "end": {{"line": 19, "column": 18}}}},
				"4": {{"start": {{"line": 20, "column": 2}}, "end": {{"line": 20, "column": 21}}}},
				"5": {{"start": {{"line": 21, "column": 2}}, "end": {{"line": 21, "column": 14}}}}
			}},
			"s": {{"0": 3, "1": 0, "2": 0, "3": 2, "4": 0, "5": 0}},
			"fnMap": {{
				"0": {{"name": "login", "decl": {{"start": {{"line": 4, "column": 2}}}}, "loc": {{"start": {{"line": 4, "column": 2}}, "end": {{"line": 6, "column": 3}}}}}},
				"1": {{"name": "revokeAll", "decl": {{"start": {{"line": 7, "column": 2}}}}, "loc": {{"start": {{"line": 7, "column": 2}}, "end": {{"line": 9, "column": 3}}}}}},
				"2": {{"name": "ping", "decl": {{"start": {{"line": 13, "column": 2}}}}, "loc": {{"start": {{"line": 13, "column": 2}}, "end": {{"line": 15, "column": 3}}}}}},
				"3": {{"name": "partialFn", "decl": {{"start": {{"line": 18, "column": 0}}}}, "loc": {{"start": {{"line": 18, "column": 0}}, "end": {{"line": 22, "column": 1}}}}}},
				"4": {{"name": "cb", "decl": {{"start": {{"line": 20, "column": 13}}}}, "loc": {{"start": {{"line": 20, "column": 13}}, "end": {{"line": 20, "column": 20}}}}}}
			}},
			"f": {{"0": 3, "1": 0, "2": 0, "3": 2, "4": 0}},
			"branchMap": {{}},
			"b": {{}}
		}}
	}}`, svc_path, svc_path, allocator = alloc)
	defer delete(cov_json, alloc)

	rep, cerr := parse_istanbul_coverage(cov_json, root, .Vitest_V8, alloc)
	defer coverage_report_destroy(&rep)
	testing.expect_value(t, cerr, Coverage_Error.None)

	testing.expect(t, join_uncovered_exports(&rep, db_path, alloc), "map_join ok")
	fc := rep.files[0]

	has_export :: proc(list: []Uncovered_Export, qn: string) -> bool {
		for e in list {
			if e.qualname == qn {
				return true
			}
		}
		return false
	}

	// P0-6: `AuthService.revokeAll` (exported class method!) AND `DeadService` (ns='any' exported class!) MUST appear!
	testing.expect(t, has_export(fc.uncovered_exports, "AuthService.revokeAll"), "uncovered exported class method surfaced")
	testing.expect(t, has_export(fc.uncovered_exports, "DeadService"), "uncovered exported class (ns='any') surfaced")
	testing.expect(t, has_export(fc.uncovered_exports, "DeadService.ping"), "uncovered method of DeadService surfaced")
	// P1-10: Covered class `AuthService`, covered method `AuthService.login`, partially covered `partialFn`, and type `Token` MUST NOT appear!
	testing.expect(t, !has_export(fc.uncovered_exports, "AuthService"), "partially covered class not falsely flagged")
	testing.expect(t, !has_export(fc.uncovered_exports, "AuthService.login"), "covered method not flagged")
	testing.expect(t, !has_export(fc.uncovered_exports, "partialFn"), "partially covered fn not falsely flagged by nested cb")
	testing.expect(t, !has_export(fc.uncovered_exports, "Token"), "type-only export excluded")

	// P0-6: Read-only 0555 directory WAL safety test (skip if running as root).
	when ODIN_OS == .Linux || ODIN_OS == .Darwin {
		if os.get_euid() != 0 {
			// Remove any existing -wal/-shm, make cache_dir 0555 -> `?immutable=1` succeeds when -wal is absent!
			wal_p, _ := strings.concatenate({db_path, "-wal"}, alloc)
			defer delete(wal_p, alloc)
			shm_p, _ := strings.concatenate({db_path, "-shm"}, alloc)
			defer delete(shm_p, alloc)
			_ = os.remove(wal_p)
			_ = os.remove(shm_p)

			map_dir, _ := _join_path_alloc(cache_dir, mimir_map.MAP_SUBDIR, alloc)
			defer delete(map_dir, alloc)
			_ = os.chmod(map_dir, os.perm(0o555))
			defer _ = os.chmod(map_dir, os.perm(0o755))
			_ = os.chmod(cache_dir, os.perm(0o555))
			defer _ = os.chmod(cache_dir, os.perm(0o755))

			rep_ro, _ := parse_istanbul_coverage(cov_json, root, .Vitest_V8, alloc)
			defer coverage_report_destroy(&rep_ro)
			testing.expect(t, join_uncovered_exports(&rep_ro, db_path, alloc), "0555 dir without -wal opens via immutable fallback")

			// Now plant a non-empty -wal file and re-lock to 0555 -> MUST refuse `?immutable=1` (return false)!
			_ = os.chmod(cache_dir, os.perm(0o755))
			_ = os.chmod(map_dir, os.perm(0o755))
			_ = os.write_entire_file(wal_p, "non-empty-wal-frame-bytes")
			_ = os.chmod(map_dir, os.perm(0o555))
			_ = os.chmod(cache_dir, os.perm(0o555))

			rep_wal, _ := parse_istanbul_coverage(cov_json, root, .Vitest_V8, alloc)
			defer coverage_report_destroy(&rep_wal)
			testing.expect(t, !join_uncovered_exports(&rep_wal, db_path, alloc), "0555 dir WITH non-empty -wal must refuse immutable fallback")

			_ = os.chmod(cache_dir, os.perm(0o755))
			_ = os.chmod(map_dir, os.perm(0o755))
			_ = os.remove(wal_p)
		}
	}

	// P1-9: Verify test file exclusion, comment/closing-brace skipping, and corrupt v8 JSON tolerance!
	run_dir, _ := _join_path_alloc(root, "v8-mix", alloc)
	defer delete(run_dir, alloc)
	_ = os.make_directory_all(run_dir)

	corrupt_p, _ := _join_path_alloc(run_dir, "v8-0-corrupt.json", alloc)
	defer delete(corrupt_p, alloc)
	_ = os.write_entire_file(corrupt_p, `{"result": [TRUNCATED`)

	code_with_comments := "// header comment\n/* block */\nfunction f() {\n  return 1;\n};\n"
	app_p, _ := _join_path_alloc(src_dir, "app.js", alloc)
	defer delete(app_p, alloc)
	_ = os.write_entire_file(app_p, code_with_comments)

	test_p, _ := _join_path_alloc(src_dir, "app.test.js", alloc)
	defer delete(test_p, alloc)
	_ = os.write_entire_file(test_p, "const t = 1;\n")

	good_p, _ := _join_path_alloc(run_dir, "v8-1-good.json", alloc)
	defer delete(good_p, alloc)
	good_v8 := fmt.aprintf(
		`{{"result":[` +
		`{{"scriptId":"1","url":"file://%s","functions":[{{"functionName":"","isBlockCoverage":true,"ranges":[{{"startOffset":0,"endOffset":%d,"count":1}}]}}]}},` +
		`{{"scriptId":"2","url":"file://%s","functions":[{{"functionName":"","isBlockCoverage":true,"ranges":[{{"startOffset":0,"endOffset":13,"count":1}}]}}]}}` +
		`]}}`,
		app_p, len(code_with_comments), test_p, allocator = alloc,
	)
	defer delete(good_v8, alloc)
	_ = os.write_entire_file(good_p, good_v8)

	rep_dir, derr := parse_v8_coverage_dir(run_dir, root, alloc)
	defer coverage_report_destroy(&rep_dir)
	testing.expect_value(t, derr, Coverage_Error.None) // Corrupt v8-0-corrupt.json tolerated!
	testing.expect_value(t, len(rep_dir.files), 1)     // `src/app.test.js` excluded by default!
	testing.expect_value(t, rep_dir.files[0].rel_path, "src/app.js")
	// AST-aware mimir-v8 skips comments (`//`, `/*`), bare closing `};`, AND the non-executable
	// hoisted `function f() {` declaration header -> ONLY L4 (`return 1;`) is counted (1 stmt, 1 line, 1 func)!
	testing.expect_value(t, rep_dir.files[0].lines_total, u32(1))
	testing.expect_value(t, rep_dir.files[0].stmts_total, u32(1))
	testing.expect_value(t, rep_dir.files[0].funcs_total, u32(1))

	// P1-10: `file_is_full_100` returns false when lines are 100% but branches < 100%.
	partial_br := File_Coverage{
		rel_path       = "src/x.ts",
		lines_hit      = 5,
		lines_total    = 5,
		branches_hit   = 1,
		branches_total = 2,
		funcs_hit      = 1,
		funcs_total    = 1,
	}
	testing.expect(t, !file_is_full_100(partial_br), "100% lines + 50% branches must NOT be hidden as 100%")
}

@(test)
test_redteam_p0_1_p1_3_live_node_esm_only_vitest_cov_wrapper_exec :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux && ODIN_OS != .Darwin {
		return
	}
	alloc := context.allocator
	root, ok := _make_temp_cov_dir("mimir-tcov-esm-wrap", alloc)
	testing.expect(t, ok, "create temp root")
	if !ok {
		return
	}
	defer {
		_ = os.remove_all(root)
		delete(root, alloc)
	}

	// Create mock ESM-only `vitest` (NO CJS export for `./node`, ONLY `package.json`) and
	// ESM-only `vite` (`exports["."].import`, NO `require`!) in `node_modules`.
	pkg_root, _ := _join_path_alloc(root, "package.json", alloc)
	defer delete(pkg_root, alloc)
	_ = os.write_entire_file(pkg_root, `{"name":"esm-demo","type":"module"}`)

	vitest_dir, _ := _join_path_alloc(root, "node_modules/vitest", alloc)
	defer delete(vitest_dir, alloc)
	_ = os.make_directory_all(vitest_dir)
	vitest_pkg, _ := _join_path_alloc(vitest_dir, "package.json", alloc)
	defer delete(vitest_pkg, alloc)
	_ = os.write_entire_file(vitest_pkg, `{"name":"vitest","type":"module","exports":{"./package.json":"./package.json","./node":{"import":"./dist/node.mjs"}}}`)

	vite_dist, _ := _join_path_alloc(root, "node_modules/vite/dist", alloc)
	defer delete(vite_dist, alloc)
	_ = os.make_directory_all(vite_dist)
	vite_pkg, _ := _join_path_alloc(root, "node_modules/vite/package.json", alloc)
	defer delete(vite_pkg, alloc)
	_ = os.write_entire_file(vite_pkg, `{"name":"vite","type":"module","exports":{"./package.json":"./package.json",".":{"import":"./dist/index.mjs"}}}`)
	vite_idx, _ := _join_path_alloc(vite_dist, "index.mjs", alloc)
	defer delete(vite_idx, alloc)
	_ = os.write_entire_file(vite_idx, `export async function loadConfigFromFile(env, configFile, root) {
  return {
    path: configFile,
    config: {
      root,
      _loadedConfigPath: configFile,
      test: {
        setupFiles: './user-setup.ts',
        coverage: { enabled: true, thresholds: { lines: 95, 100: true } },
        projects: [{ test: { name: 'unit', coverage: { thresholds: { lines: 90 } } } }],
      },
    },
  };
}
`)

	// Plant BOTH `vitest.config.ts` and `vite.config.ts` -> P1-3 must pick `vitest.config.ts`!
	vitest_cfg, _ := _join_path_alloc(root, "vitest.config.ts", alloc)
	defer delete(vitest_cfg, alloc)
	_ = os.write_entire_file(vitest_cfg, "export default {};\n")
	vite_cfg, _ := _join_path_alloc(root, "vite.config.ts", alloc)
	defer delete(vite_cfg, alloc)
	_ = os.write_entire_file(vite_cfg, "export default {};\n")

	run_dir, _ := _join_path_alloc(root, ".mimir-run", alloc)
	defer delete(run_dir, alloc)
	wf, gok := generate_mimir_v8_wrapper(Wrapper_Config{project_root = root, run_dir = run_dir}, alloc)
	testing.expect(t, gok, "generate wrapper")
	defer wrapper_files_destroy(&wf)

	// Dynamically import the generated `vitest.cov.mjs` in real Node v22 and verify its resolved export!
	verify_js := fmt.aprintf(
		`import cfg from 'file://%s';
if (cfg.root !== %q) {{ console.error('bad root', cfg.root); process.exit(2); }}
if (!cfg._loadedConfigPath || !cfg._loadedConfigPath.endsWith('vitest.config.ts')) {{ console.error('wrong config precedence', cfg._loadedConfigPath); process.exit(6); }}
if (!Array.isArray(cfg.test.setupFiles) || !cfg.test.setupFiles.includes(%q)) {{ console.error('missing setupFile', cfg.test.setupFiles); process.exit(3); }}
if (cfg.test.coverage.thresholds !== undefined || cfg.test.coverage.enabled !== false) {{ console.error('thresholds not cleared', cfg.test.coverage); process.exit(4); }}
if (!cfg.test.projects[0].test.setupFiles.includes(%q) || cfg.test.projects[0].test.coverage.thresholds !== undefined) {{ console.error('project not patched', cfg.test.projects); process.exit(5); }}
`,
		wf.config_path, root, wf.setup_path, wf.setup_path, allocator = alloc,
	)
	defer delete(verify_js, alloc)

	verify_path, _ := _join_path_alloc(run_dir, "verify.mjs", alloc)
	defer delete(verify_path, alloc)
	_ = os.write_entire_file(verify_path, verify_js)

	argv := [2]string{"node", verify_path}
	pr := test_core.run_command_with_pgid_timeout(test_core.Proc_Options{
		argv        = argv[:],
		working_dir = root,
		timeout_ms  = 5000,
	}, alloc)
	if pr.err != .Executable_Not_Found {
		testing.expect_value(t, pr.err, test_core.Proc_Error.None)
		testing.expect_value(t, pr.exit_code, 0)
	}
}

@(test)
test_redteam_p1_9_sweep_500_nested_ranges_stress :: proc(t: ^testing.T) {
	alloc := context.allocator
	code_b, _ := strings.builder_make(0, 8192, alloc)
	defer strings.builder_destroy(&code_b)
	for i in 0 ..< 500 {
		fmt.sbprintf(&code_b, "const x%d = %d;\n", i, i)
	}
	code := strings.to_string(code_b)
	tbl, _ := build_utf16_line_table(code, alloc)
	defer utf16_line_table_destroy(&tbl)

	jb, _ := strings.builder_make(0, 16384, alloc)
	defer strings.builder_destroy(&jb)
	strings.write_string(&jb, `{"result":[{"scriptId":"1","url":"/repo/src/stress.js","functions":[{"functionName":"","isBlockCoverage":true,"ranges":[`)
	fmt.sbprintf(&jb, `{{"startOffset":0,"endOffset":%d,"count":1}}`, tbl.total_u16_len)
	for i := 0; i < 500; i += 2 {
		s := tbl.line_u16_starts[i]
		e := tbl.line_u16_starts[i + 1]
		fmt.sbprintf(&jb, `,{{"startOffset":%d,"endOffset":%d,"count":0}}`, s, e)
	}
	strings.write_string(&jb, `]}]}]}`)

	trs := [1]V8_Transform_Record{{url = "/repo/src/stress.js", file = "/repo/src/stress.js", code = code}}
	blobs := [1]string{strings.to_string(jb)}
	rep, err := parse_v8_coverage(blobs[:], V8_Parse_Options{project_root = "/repo", transforms = trs[:]}, alloc)
	defer coverage_report_destroy(&rep)

	testing.expect_value(t, err, Coverage_Error.None)
	testing.expect_value(t, len(rep.files), 1)
	testing.expect_value(t, rep.files[0].lines_total, u32(500))
	testing.expect_value(t, rep.files[0].lines_hit, u32(250))
}

// Helper for encoding Base64 in unit test fixtures.
@(private = "file")
_encode_base64_test :: proc(input: string, alloc: mem.Allocator) -> string {
	b64 := "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
	out_len := ((len(input) + 2) / 3) * 4
	buf, _ := make([]u8, out_len, alloc)
	w := 0
	i := 0
	for i < len(input) {
		b0 := u32(input[i])
		b1 := u32(input[i + 1]) if i + 1 < len(input) else 0
		b2 := u32(input[i + 2]) if i + 2 < len(input) else 0
		triple := (b0 << 16) | (b1 << 8) | b2
		buf[w] = b64[(triple >> 18) & 0x3f]
		buf[w + 1] = b64[(triple >> 12) & 0x3f]
		buf[w + 2] = b64[(triple >> 6) & 0x3f] if i + 1 < len(input) else '='
		buf[w + 3] = b64[triple & 0x3f] if i + 2 < len(input) else '='
		w += 4
		i += 3
	}
	return string(buf[:w])
}

// Regression test for Path A (`@vitest/coverage-v8`) `map_join`:
// Verifies BOTH real `@vitest/coverage-v8` shapes against a real `mimir_map` SQLite DB:
// 1. Declaration line has `s=1` (V8 enclosing script/class range) while body lines have `s=0` and `fnMap`/`f=0`
// 2. No statement on declaration line (L41/L63), statements only on body lines (L42-46/L64-65) with `s=0` and `fnMap`/`f=0`
// Ensures `unusedHelper` and `Calculator.unusedMethod` are surfaced while covered functions,
// partially covered functions with nested callbacks, covered classes, and `type`/`interface` stay excluded.
@(test)
test_path_a_vitest_v8_coverage_final_map_join_uncovered_exports :: proc(t: ^testing.T) {
	alloc := context.allocator
	root, ok := _make_temp_cov_dir("mimir-tcov-path-a-v8", alloc)
	testing.expect(t, ok, "create temp root")
	if !ok {
		return
	}
	defer {
		_ = os.remove_all(root)
		delete(root, alloc)
	}

	src_dir, _ := _join_path_alloc(root, "src", alloc)
	defer delete(src_dir, alloc)
	_ = os.make_directory_all(src_dir)

	// Build a realistic TypeScript file with `unusedHelper` at L41 and `Calculator.unusedMethod` at L63
	// plus covered functions, partially covered functions with nested callbacks, and `type`/`interface`.
	sb, _ := strings.builder_make(0, 2048, alloc)
	defer strings.builder_destroy(&sb)
	strings.write_string(&sb, "export type FormatMode = 'short' | 'long';\n") // L1
	strings.write_string(&sb, "export interface CalcConfig {\n")              // L2
	strings.write_string(&sb, "  precision: number;\n")                       // L3
	strings.write_string(&sb, "}\n")                                          // L4
	strings.write_string(&sb, "\n")                                           // L5
	strings.write_string(&sb, "export function coveredFn(a: number): number {\n") // L6
	strings.write_string(&sb, "  return a + 1;\n")                            // L7
	strings.write_string(&sb, "}\n")                                          // L8
	strings.write_string(&sb, "\n")                                           // L9
	strings.write_string(&sb, "export function oneLineOuter(xs: number[]): number[] { return xs.map(() => 2); }\n") // L10
	strings.write_string(&sb, "\n")                                           // L11
	strings.write_string(&sb, "export function partialFn(flag: boolean): number {\n") // L12
	strings.write_string(&sb, "  if (flag) {\n")                              // L13
	strings.write_string(&sb, "    return 1;\n")                              // L14
	strings.write_string(&sb, "  }\n")                                        // L15
	strings.write_string(&sb, "  const cb = () => 2;\n")                      // L16
	strings.write_string(&sb, "  return cb();\n")                             // L17
	strings.write_string(&sb, "}\n")                                          // L18
	for ln := 19; ln <= 40; ln += 1 {
		strings.write_string(&sb, "// filler\n")
	}
	// L41..46: unusedHelper
	strings.write_string(&sb, "export function unusedHelper(x: number): number {\n") // L41
	strings.write_string(&sb, "  const a = x * 2;\n")                                // L42
	strings.write_string(&sb, "  const b = a + 1;\n")                                // L43
	strings.write_string(&sb, "  const c = b - 3;\n")                                // L44
	strings.write_string(&sb, "  return c;\n")                                       // L45
	strings.write_string(&sb, "}\n")                                                 // L46
	for ln := 47; ln <= 56; ln += 1 {
		strings.write_string(&sb, "// filler\n")
	}
	// L57..66: export class Calculator with covered `add` (L58..60) and uncovered `unusedMethod` (L63..65)
	strings.write_string(&sb, "export class Calculator {\n")                         // L57
	strings.write_string(&sb, "  add(a: number, b: number): number {\n")             // L58
	strings.write_string(&sb, "    return a + b;\n")                                 // L59
	strings.write_string(&sb, "  }\n")                                               // L60
	strings.write_string(&sb, "\n")                                                  // L61
	strings.write_string(&sb, "  // never invoked\n")                                // L62
	strings.write_string(&sb, "  unusedMethod(a: number, b: number): number {\n")    // L63
	strings.write_string(&sb, "    const d = a - b;\n")                              // L64
	strings.write_string(&sb, "    return d * 2;\n")                                 // L65
	strings.write_string(&sb, "  }\n")                                               // L66
	strings.write_string(&sb, "}\n")                                                 // L67

	mod_path, _ := _join_path_alloc(src_dir, "strings.ts", alloc)
	defer delete(mod_path, alloc)
	testing.expect(t, os.write_entire_file(mod_path, strings.to_string(sb)) == nil, "write src/strings.ts")

	cache_dir, _ := _join_path_alloc(root, ".mimir/cache", alloc)
	defer delete(cache_dir, alloc)
	_, sync_err := mimir_map.sync_workspace(mimir_map.Map_Options{
		project_root = root,
		cache_dir    = ".mimir/cache",
	}, alloc)
	testing.expect_value(t, sync_err, mimir_map.Map_Error.None)

	db_path, _ := _join_path_alloc(cache_dir, "map/index.v1.sqlite", alloc)
	defer delete(db_path, alloc)

	has_export :: proc(list: []Uncovered_Export, qn: string) -> bool {
		for e in list {
			if e.qualname == qn {
				return true
			}
		}
		return false
	}

	// Shape A (exact live `@vitest/coverage-v8@3.2.7` output):
	// Declaration lines L41 & L63 have `s=1` (from V8 module/class range!), body lines L42-46 & L64-66 have `s=0`,
	// and `fnMap`/`f` explicitly records `unusedHelper@L41 = 0` and `unusedMethod@L63 = 0`!
	// Also includes covered `oneLineOuter@L10` (`f=1`) with an unexecuted inner anonymous callback (`f=0` at L10),
	// and `partialFn@L12` (`f=1`) with uncovered inner `cb@L16` (`f=0`).
	cov_v8_decl_hit := fmt.aprintf(`{{
		"%s": {{
			"path": "%s",
			"statementMap": {{
				"0": {{"start": {{"line": 6, "column": 0}}, "end": {{"line": 6, "column": 42}}}},
				"1": {{"start": {{"line": 7, "column": 0}}, "end": {{"line": 7, "column": 15}}}},
				"2": {{"start": {{"line": 10, "column": 0}}, "end": {{"line": 10, "column": 78}}}},
				"3": {{"start": {{"line": 12, "column": 0}}, "end": {{"line": 12, "column": 48}}}},
				"4": {{"start": {{"line": 13, "column": 0}}, "end": {{"line": 13, "column": 14}}}},
				"5": {{"start": {{"line": 14, "column": 0}}, "end": {{"line": 14, "column": 13}}}},
				"6": {{"start": {{"line": 16, "column": 0}}, "end": {{"line": 16, "column": 21}}}},
				"7": {{"start": {{"line": 17, "column": 0}}, "end": {{"line": 17, "column": 14}}}},
				"8": {{"start": {{"line": 41, "column": 0}}, "end": {{"line": 41, "column": 49}}}},
				"9": {{"start": {{"line": 42, "column": 0}}, "end": {{"line": 42, "column": 18}}}},
				"10": {{"start": {{"line": 43, "column": 0}}, "end": {{"line": 43, "column": 18}}}},
				"11": {{"start": {{"line": 44, "column": 0}}, "end": {{"line": 44, "column": 18}}}},
				"12": {{"start": {{"line": 45, "column": 0}}, "end": {{"line": 45, "column": 11}}}},
				"13": {{"start": {{"line": 46, "column": 0}}, "end": {{"line": 46, "column": 1}}}},
				"14": {{"start": {{"line": 57, "column": 0}}, "end": {{"line": 57, "column": 25}}}},
				"15": {{"start": {{"line": 58, "column": 0}}, "end": {{"line": 58, "column": 37}}}},
				"16": {{"start": {{"line": 59, "column": 0}}, "end": {{"line": 59, "column": 17}}}},
				"17": {{"start": {{"line": 63, "column": 0}}, "end": {{"line": 63, "column": 46}}}},
				"18": {{"start": {{"line": 64, "column": 0}}, "end": {{"line": 64, "column": 20}}}},
				"19": {{"start": {{"line": 65, "column": 0}}, "end": {{"line": 65, "column": 17}}}},
				"20": {{"start": {{"line": 66, "column": 0}}, "end": {{"line": 66, "column": 3}}}}
			}},
			"s": {{"0":1,"1":1,"2":1,"3":1,"4":1,"5":1,"6":0,"7":0,"8":1,"9":0,"10":0,"11":0,"12":0,"13":0,"14":1,"15":1,"16":1,"17":1,"18":0,"19":0,"20":0}},
			"fnMap": {{
				"0": {{"name": "coveredFn", "decl": {{"start": {{"line": 6, "column": 7}}, "end": {{"line": 8, "column": 1}}}}, "loc": {{"start": {{"line": 6, "column": 7}}, "end": {{"line": 8, "column": 1}}}}, "line": 6}},
				"1": {{"name": "oneLineOuter", "decl": {{"start": {{"line": 10, "column": 7}}, "end": {{"line": 10, "column": 78}}}}, "loc": {{"start": {{"line": 10, "column": 7}}, "end": {{"line": 10, "column": 78}}}}, "line": 10}},
				"2": {{"name": "(anonymous)", "decl": {{"start": {{"line": 10, "column": 66}}, "end": {{"line": 10, "column": 74}}}}, "loc": {{"start": {{"line": 10, "column": 66}}, "end": {{"line": 10, "column": 74}}}}, "line": 10}},
				"3": {{"name": "partialFn", "decl": {{"start": {{"line": 12, "column": 7}}, "end": {{"line": 18, "column": 1}}}}, "loc": {{"start": {{"line": 12, "column": 7}}, "end": {{"line": 18, "column": 1}}}}, "line": 12}},
				"4": {{"name": "cb", "decl": {{"start": {{"line": 16, "column": 13}}, "end": {{"line": 16, "column": 20}}}}, "loc": {{"start": {{"line": 16, "column": 13}}, "end": {{"line": 16, "column": 20}}}}, "line": 16}},
				"5": {{"name": "unusedHelper", "decl": {{"start": {{"line": 41, "column": 7}}, "end": {{"line": 46, "column": 1}}}}, "loc": {{"start": {{"line": 41, "column": 7}}, "end": {{"line": 46, "column": 1}}}}, "line": 41}},
				"6": {{"name": "add", "decl": {{"start": {{"line": 58, "column": 2}}, "end": {{"line": 60, "column": 3}}}}, "loc": {{"start": {{"line": 58, "column": 2}}, "end": {{"line": 60, "column": 3}}}}, "line": 58}},
				"7": {{"name": "unusedMethod", "decl": {{"start": {{"line": 63, "column": 2}}, "end": {{"line": 66, "column": 3}}}}, "loc": {{"start": {{"line": 63, "column": 2}}, "end": {{"line": 66, "column": 3}}}}, "line": 63}}
			}},
			"f": {{"0":1,"1":1,"2":0,"3":1,"4":0,"5":0,"6":1,"7":0}},
			"branchMap": {{}},
			"b": {{}}
		}}
	}}`, mod_path, mod_path, allocator = alloc)
	defer delete(cov_v8_decl_hit, alloc)

	{
		rep, err := parse_istanbul_coverage(cov_v8_decl_hit, root, .Vitest_V8, alloc)
		defer coverage_report_destroy(&rep)
		testing.expect_value(t, err, Coverage_Error.None)
		testing.expect(t, join_uncovered_exports(&rep, db_path, alloc), "map_join ok (decl s=1 shape)")
		testing.expect(t, rep.map_joined, "map_joined true")
		testing.expect_value(t, len(rep.files), 1)
		fc := rep.files[0]

		testing.expect(t, has_export(fc.uncovered_exports, "unusedHelper"), "unusedHelper surfaced despite decl line s=1")
		testing.expect(t, has_export(fc.uncovered_exports, "Calculator.unusedMethod"), "Calculator.unusedMethod surfaced despite decl line s=1")
		testing.expect(t, !has_export(fc.uncovered_exports, "coveredFn"), "coveredFn excluded")
		testing.expect(t, !has_export(fc.uncovered_exports, "oneLineOuter"), "covered oneLineOuter with inner anon cb excluded")
		testing.expect(t, !has_export(fc.uncovered_exports, "partialFn"), "partially covered partialFn excluded")
		testing.expect(t, !has_export(fc.uncovered_exports, "Calculator"), "covered Calculator class excluded")
		testing.expect(t, !has_export(fc.uncovered_exports, "Calculator.add"), "covered Calculator.add excluded")
		testing.expect(t, !has_export(fc.uncovered_exports, "FormatMode"), "type export excluded")
		testing.expect(t, !has_export(fc.uncovered_exports, "CalcConfig"), "interface export excluded")
	}

	// Shape B (no statement emitted on declaration lines L41/L63; statements only on body lines L42-45 & L64-65 with s=0):
	cov_v8_body_only := fmt.aprintf(`{{
		"%s": {{
			"path": "%s",
			"statementMap": {{
				"0": {{"start": {{"line": 7, "column": 2}}, "end": {{"line": 7, "column": 15}}}},
				"1": {{"start": {{"line": 14, "column": 4}}, "end": {{"line": 14, "column": 13}}}},
				"2": {{"start": {{"line": 16, "column": 2}}, "end": {{"line": 16, "column": 21}}}},
				"3": {{"start": {{"line": 42, "column": 2}}, "end": {{"line": 42, "column": 18}}}},
				"4": {{"start": {{"line": 43, "column": 2}}, "end": {{"line": 43, "column": 18}}}},
				"5": {{"start": {{"line": 44, "column": 2}}, "end": {{"line": 44, "column": 18}}}},
				"6": {{"start": {{"line": 45, "column": 2}}, "end": {{"line": 45, "column": 11}}}},
				"7": {{"start": {{"line": 59, "column": 4}}, "end": {{"line": 59, "column": 17}}}},
				"8": {{"start": {{"line": 64, "column": 4}}, "end": {{"line": 64, "column": 20}}}},
				"9": {{"start": {{"line": 65, "column": 4}}, "end": {{"line": 65, "column": 17}}}}
			}},
			"s": {{"0":1,"1":1,"2":0,"3":0,"4":0,"5":0,"6":0,"7":1,"8":0,"9":0}},
			"fnMap": {{
				"0": {{"name": "coveredFn", "decl": {{"start": {{"line": 6, "column": 7}}}}, "loc": {{"start": {{"line": 6, "column": 7}}, "end": {{"line": 8, "column": 1}}}}, "line": 6}},
				"1": {{"name": "partialFn", "decl": {{"start": {{"line": 12, "column": 7}}}}, "loc": {{"start": {{"line": 12, "column": 7}}, "end": {{"line": 18, "column": 1}}}}, "line": 12}},
				"2": {{"name": "unusedHelper", "decl": {{"start": {{"line": 41, "column": 7}}}}, "loc": {{"start": {{"line": 41, "column": 7}}, "end": {{"line": 46, "column": 1}}}}, "line": 41}},
				"3": {{"name": "add", "decl": {{"start": {{"line": 58, "column": 2}}}}, "loc": {{"start": {{"line": 58, "column": 2}}, "end": {{"line": 60, "column": 3}}}}, "line": 58}},
				"4": {{"name": "unusedMethod", "decl": {{"start": {{"line": 63, "column": 2}}}}, "loc": {{"start": {{"line": 63, "column": 2}}, "end": {{"line": 66, "column": 3}}}}, "line": 63}}
			}},
			"f": {{"0":1,"1":1,"2":0,"3":1,"4":0}},
			"branchMap": {{}},
			"b": {{}}
		}}
	}}`, mod_path, mod_path, allocator = alloc)
	defer delete(cov_v8_body_only, alloc)

	{
		rep, err := parse_istanbul_coverage(cov_v8_body_only, root, .Vitest_V8, alloc)
		defer coverage_report_destroy(&rep)
		testing.expect_value(t, err, Coverage_Error.None)
		testing.expect(t, join_uncovered_exports(&rep, db_path, alloc), "map_join ok (body-only shape)")
		fc := rep.files[0]

		testing.expect(t, has_export(fc.uncovered_exports, "unusedHelper"), "unusedHelper surfaced in body-only shape")
		testing.expect(t, has_export(fc.uncovered_exports, "Calculator.unusedMethod"), "Calculator.unusedMethod surfaced in body-only shape")
		testing.expect(t, !has_export(fc.uncovered_exports, "coveredFn"), "coveredFn excluded")
		testing.expect(t, !has_export(fc.uncovered_exports, "partialFn"), "partialFn excluded")
		testing.expect(t, !has_export(fc.uncovered_exports, "Calculator"), "Calculator excluded")
		testing.expect(t, !has_export(fc.uncovered_exports, "Calculator.add"), "Calculator.add excluded")
		testing.expect(t, !has_export(fc.uncovered_exports, "FormatMode"), "type excluded")
		testing.expect(t, !has_export(fc.uncovered_exports, "CalcConfig"), "interface excluded")
	}
}

// =============================================================================
// U2: Native Odin AST-Aware `mimir-v8` Coverage Engine Tests
// =============================================================================

@(test)
test_ast_v8_multi_statement_single_line :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Single-line function with 3 executable statements (`if (x)`, `return 1;`, `return 2;`) and 2 branch arms!
	code := "function f(x) { if (x) return 1; return 2; }"
	idx_ret1 := strings.index(code, "return 1;")
	idx_ret2 := strings.index(code, " return 2;")

	// Snapshot 1: f(true) -> V8 emits ` return 2; ` as 0-count child range.
	v8_true := fmt.aprintf(
		`{{"result":[{{"scriptId":"1","url":"/repo/src/one.js","functions":[` +
		`{{"functionName":"","isBlockCoverage":true,"ranges":[{{"startOffset":0,"endOffset":%d,"count":1}}]}},` +
		`{{"functionName":"f","isBlockCoverage":true,"ranges":[{{"startOffset":0,"endOffset":%d,"count":1}},{{"startOffset":%d,"endOffset":%d,"count":0}}]}}` +
		`]}}]}}`,
		len(code), len(code), idx_ret2, len(code) - 1, allocator = alloc,
	)
	defer delete(v8_true, alloc)

	// Snapshot 2: f(false) -> V8 emits `return 1;` as 0-count child range.
	v8_false := fmt.aprintf(
		`{{"result":[{{"scriptId":"1","url":"/repo/src/one.js","functions":[` +
		`{{"functionName":"","isBlockCoverage":true,"ranges":[{{"startOffset":0,"endOffset":%d,"count":1}}]}},` +
		`{{"functionName":"f","isBlockCoverage":true,"ranges":[{{"startOffset":0,"endOffset":%d,"count":1}},{{"startOffset":%d,"endOffset":%d,"count":0}}]}}` +
		`]}}]}}`,
		len(code), len(code), idx_ret1, idx_ret1 + len("return 1;"), allocator = alloc,
	)
	defer delete(v8_false, alloc)

	trs := [1]V8_Transform_Record{{url = "/repo/src/one.js", file = "/repo/src/one.js", code = code}}

	// Calling ONLY f(true): line 1 is covered (1/1), but stmts = 2/3 and branches = 1/2 (NOT 100%)!
	b_true := [1]string{v8_true}
	rep1, e1 := parse_v8_coverage(b_true[:], V8_Parse_Options{project_root = "/repo", transforms = trs[:]}, alloc)
	defer coverage_report_destroy(&rep1)
	testing.expect_value(t, e1, Coverage_Error.None)
	testing.expect_value(t, len(rep1.files), 1)
	fc1 := rep1.files[0]
	testing.expect_value(t, fc1.stmts_total, u32(3))
	testing.expect_value(t, fc1.stmts_hit, u32(2))
	testing.expect_value(t, fc1.lines_total, u32(1))
	testing.expect_value(t, fc1.lines_hit, u32(1))
	testing.expect_value(t, fc1.branches_total, u32(2))
	testing.expect_value(t, fc1.branches_hit, u32(1))
	testing.expect_value(t, fc1.funcs_total, u32(1))
	testing.expect_value(t, fc1.funcs_hit, u32(1))
	testing.expect(t, !file_is_full_100(fc1), "partial stmts/branches on single line must NOT be full 100%")

	// Merging f(true) + f(false): stmts = 3/3, branches = 2/2, lines = 1/1, funcs = 1/1 -> full 100%!
	b_both := [2]string{v8_true, v8_false}
	rep2, e2 := parse_v8_coverage(b_both[:], V8_Parse_Options{project_root = "/repo", transforms = trs[:]}, alloc)
	defer coverage_report_destroy(&rep2)
	testing.expect_value(t, e2, Coverage_Error.None)
	fc2 := rep2.files[0]
	testing.expect_value(t, fc2.stmts_hit, u32(3))
	testing.expect_value(t, fc2.stmts_total, u32(3))
	testing.expect_value(t, fc2.branches_hit, u32(2))
	testing.expect_value(t, fc2.branches_total, u32(2))
	testing.expect_value(t, fc2.lines_hit, u32(1))
	testing.expect_value(t, fc2.lines_total, u32(1))
	testing.expect(t, file_is_full_100(fc2), "merged multi-stmt single line reaches full 100%")
}

@(test)
test_ast_v8_uncalled_function_all_branch_kinds :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Uncalled function containing all V8-instrumented branch kinds (P0-3: native JS default param
	// `x = 10` is NOT a phantom branch, while nested expressions inside defaults ARE walked):
	// - `if (x > 0 && x < 100)` (implicit else): 2 arms (`if`) + 2 arms (`&&`)
	// - `x ? 1 : 2`: 2 arms (`?:`)
	// - `switch (x) { case 1: ... case 2: ... default: ... }`: 3 arms (`switch`)
	// Total = 2 + 2 + 2 + 3 = 9 branch arms, ALL with 0 hits!
	code := "export function called() { return 1; }\nexport function uncalled(x = 10) {\n  if (x > 0 && x < 100) {\n    return x ? 1 : 2;\n  }\n  switch (x) {\n    case 1: return 10;\n    case 2: return 20;\n    default: return 30;\n  }\n}\n"
	idx_called := strings.index(code, "function called")
	idx_uncalled := strings.index(code, "function uncalled")

	v8_json := fmt.aprintf(
		`{{"result":[{{"scriptId":"1","url":"/repo/src/dead_branches.js","functions":[` +
		`{{"functionName":"","isBlockCoverage":true,"ranges":[{{"startOffset":0,"endOffset":%d,"count":1}}]}},` +
		`{{"functionName":"called","isBlockCoverage":true,"ranges":[{{"startOffset":%d,"endOffset":%d,"count":1}}]}},` +
		`{{"functionName":"uncalled","isBlockCoverage":false,"ranges":[{{"startOffset":%d,"endOffset":%d,"count":0}}]}}` +
		`]}}]}}`,
		len(code), idx_called, idx_uncalled - 8, idx_uncalled, len(code) - 1, allocator = alloc,
	)
	defer delete(v8_json, alloc)

	trs := [1]V8_Transform_Record{{url = "/repo/src/dead_branches.js", file = "/repo/src/dead_branches.js", code = code}}
	blobs := [1]string{v8_json}
	rep, err := parse_v8_coverage(blobs[:], V8_Parse_Options{project_root = "/repo", transforms = trs[:]}, alloc)
	defer coverage_report_destroy(&rep)

	testing.expect_value(t, err, Coverage_Error.None)
	testing.expect_value(t, len(rep.files), 1)
	fc := rep.files[0]
	testing.expect_value(t, fc.funcs_total, u32(2))
	testing.expect_value(t, fc.funcs_hit, u32(1))
	testing.expect_value(t, fc.branches_total, u32(9))
	testing.expect_value(t, fc.branches_hit, u32(0))
	testing.expect_value(t, len(fc.uncovered_funcs), 1)
	testing.expect_value(t, fc.uncovered_funcs[0].name, "uncalled")
	testing.expect_value(t, fc.uncovered_funcs[0].line, u32(2))
}

@(test)
test_ast_v8_implicit_if_without_else :: proc(t: ^testing.T) {
	alloc := context.allocator

	code := "function check(x) {\n  let y = 0;\n  if (x) { y = 1; }\n  return y;\n}"
	idx_body := strings.index(code, "{ y = 1; }")

	// 1. Called ONLY with true: V8 elides `{ y = 1; }` because its count (1) == parent count (1).
	v8_only_true := fmt.aprintf(
		`{{"result":[{{"scriptId":"1","url":"/repo/src/imp.js","functions":[` +
		`{{"functionName":"","isBlockCoverage":true,"ranges":[{{"startOffset":0,"endOffset":%d,"count":1}}]}},` +
		`{{"functionName":"check","isBlockCoverage":true,"ranges":[{{"startOffset":0,"endOffset":%d,"count":1}}]}}` +
		`]}}]}}`,
		len(code), len(code), allocator = alloc,
	)
	defer delete(v8_only_true, alloc)

	// 2. Called ONLY with false: V8 emits `{ y = 1; }` with count 0.
	v8_only_false := fmt.aprintf(
		`{{"result":[{{"scriptId":"1","url":"/repo/src/imp.js","functions":[` +
		`{{"functionName":"","isBlockCoverage":true,"ranges":[{{"startOffset":0,"endOffset":%d,"count":1}}]}},` +
		`{{"functionName":"check","isBlockCoverage":true,"ranges":[{{"startOffset":0,"endOffset":%d,"count":1}},{{"startOffset":%d,"endOffset":%d,"count":0}}]}}` +
		`]}}]}}`,
		len(code), len(code), idx_body, idx_body + len("{ y = 1; }"), allocator = alloc,
	)
	defer delete(v8_only_false, alloc)

	// 3. Single snapshot called with BOTH true & false: parent count=2, `{ y = 1; }` count=1.
	v8_both_single := fmt.aprintf(
		`{{"result":[{{"scriptId":"1","url":"/repo/src/imp.js","functions":[` +
		`{{"functionName":"","isBlockCoverage":true,"ranges":[{{"startOffset":0,"endOffset":%d,"count":1}}]}},` +
		`{{"functionName":"check","isBlockCoverage":true,"ranges":[{{"startOffset":0,"endOffset":%d,"count":2}},{{"startOffset":%d,"endOffset":%d,"count":1}}]}}` +
		`]}}]}}`,
		len(code), len(code), idx_body, idx_body + len("{ y = 1; }"), allocator = alloc,
	)
	defer delete(v8_both_single, alloc)

	trs := [1]V8_Transform_Record{{url = "/repo/src/imp.js", file = "/repo/src/imp.js", code = code}}

	// Only true -> 1/2 branches (50%)!
	{
		b := [1]string{v8_only_true}
		rep, err := parse_v8_coverage(b[:], V8_Parse_Options{project_root = "/repo", transforms = trs[:]}, alloc)
		defer coverage_report_destroy(&rep)
		testing.expect_value(t, err, Coverage_Error.None)
		testing.expect_value(t, rep.files[0].branches_total, u32(2))
		testing.expect_value(t, rep.files[0].branches_hit, u32(1))
		testing.expect(t, !file_is_full_100(rep.files[0]), "only-true implicit else must be 1/2")
	}

	// Only false -> 1/2 branches (50%)!
	{
		b := [1]string{v8_only_false}
		rep, err := parse_v8_coverage(b[:], V8_Parse_Options{project_root = "/repo", transforms = trs[:]}, alloc)
		defer coverage_report_destroy(&rep)
		testing.expect_value(t, err, Coverage_Error.None)
		testing.expect_value(t, rep.files[0].branches_total, u32(2))
		testing.expect_value(t, rep.files[0].branches_hit, u32(1))
		testing.expect_value(t, rep.files[0].stmts_hit, u32(3))
		testing.expect_value(t, rep.files[0].stmts_total, u32(4))
	}

	// Both true and false (single snapshot) -> 2/2 branches (100%)!
	{
		b := [1]string{v8_both_single}
		rep, err := parse_v8_coverage(b[:], V8_Parse_Options{project_root = "/repo", transforms = trs[:]}, alloc)
		defer coverage_report_destroy(&rep)
		testing.expect_value(t, err, Coverage_Error.None)
		testing.expect_value(t, rep.files[0].branches_total, u32(2))
		testing.expect_value(t, rep.files[0].branches_hit, u32(2))
		testing.expect(t, file_is_full_100(rep.files[0]), "both arms hit -> 100%")
	}

	// Both true and false (merged across 2 workers!) -> 2/2 branches (100%)!
	{
		b := [2]string{v8_only_true, v8_only_false}
		rep, err := parse_v8_coverage(b[:], V8_Parse_Options{project_root = "/repo", transforms = trs[:]}, alloc)
		defer coverage_report_destroy(&rep)
		testing.expect_value(t, err, Coverage_Error.None)
		testing.expect_value(t, rep.files[0].branches_total, u32(2))
		testing.expect_value(t, rep.files[0].branches_hit, u32(2))
		testing.expect(t, file_is_full_100(rep.files[0]), "merged 2-worker implicit else -> 100%")
	}
}

@(test)
test_ast_v8_typescript_non_executable_zero_phantom_lines :: proc(t: ^testing.T) {
	alloc := context.allocator
	root, ok := _make_temp_cov_dir("mimir-tcov-ts-ast", alloc)
	testing.expect(t, ok, "create temp dir")
	if !ok {
		return
	}
	defer {
		_ = os.remove_all(root)
		delete(root, alloc)
	}

	src_dir, _ := _join_path_alloc(root, "src", alloc)
	defer delete(src_dir, alloc)
	_ = os.make_directory_all(src_dir)

	// TypeScript source with multi-line comments, import type, interface, type alias,
	// ambient declare fn/namespace, overload signature, empty `;`, and ONLY 2 real runtime statements!
	// L1..4:  multi-line block comment
	// L5:     import type { Foo } from './foo';
	// L6..9:  export interface Config { debug: boolean; level: number; }
	// L10:    export type Mode = 'fast' | 'safe';
	// L11:    export declare function nativeHook(x: number): void;
	// L12:    declare namespace Ambient { export const X: number; }
	// L13:    export function run(cfg: Config): number;
	// L14:    export function run(cfg: Config): number {
	// L15:      ;
	// L16:      const base = cfg.debug ? 10 : 1;
	// L17:      return base + cfg.level;
	// L18:    }
	ts_src := "/*\n * Multi-line header comment\n * zero phantom lines\n */\nimport type { Foo } from './foo';\nexport interface Config {\n  debug: boolean;\n  level: number;\n}\nexport type Mode = 'fast' | 'safe';\nexport declare function nativeHook(x: number): void;\ndeclare namespace Ambient { export const X: number; }\nexport function run(cfg: Config): number;\nexport function run(cfg: Config): number {\n  ;\n  const base = cfg.debug ? 10 : 1;\n  return base + cfg.level;\n}\n"
	ts_path, _ := _join_path_alloc(src_dir, "engine.ts", alloc)
	defer delete(ts_path, alloc)
	testing.expect(t, os.write_entire_file(ts_path, ts_src) == nil, "write engine.ts")

	// Transpiled JS output (4 lines) + exact SourceMap v3 mapping to lines 14, 16, 17, 18!
	gen_js := "export function run(cfg) {\n  const base = cfg.debug ? 10 : 1;\n  return base + cfg.level;\n}\n"
	idx_alt := strings.index(gen_js, ": 1")
	idx_fn := strings.index(gen_js, "function run")

	mb, _ := strings.builder_make(0, 128, alloc)
	defer strings.builder_destroy(&mb)
	// Gen line 1 (0-based 0) -> orig line 14 (0-based 13), col 0
	_encode_vlq(0, &mb); _encode_vlq(0, &mb); _encode_vlq(13, &mb); _encode_vlq(0, &mb); strings.write_byte(&mb, ';')
	// Gen line 2 (0-based 1) -> orig line 16 (0-based 15), col 0 (delta +2)
	_encode_vlq(0, &mb); _encode_vlq(0, &mb); _encode_vlq(2, &mb); _encode_vlq(0, &mb); strings.write_byte(&mb, ';')
	// Gen line 3 (0-based 2) -> orig line 17 (0-based 16), col 0 (delta +1)
	_encode_vlq(0, &mb); _encode_vlq(0, &mb); _encode_vlq(1, &mb); _encode_vlq(0, &mb); strings.write_byte(&mb, ';')
	// Gen line 4 (0-based 3) -> orig line 18 (0-based 17), col 0 (delta +1)
	_encode_vlq(0, &mb); _encode_vlq(0, &mb); _encode_vlq(1, &mb); _encode_vlq(0, &mb)

	map_json := fmt.aprintf(
		`{{"version":3,"sources":["%s"],"mappings":"%s"}}`,
		ts_path, strings.to_string(mb), allocator = alloc,
	)
	defer delete(map_json, alloc)

	// V8 ran `run({ debug: true, level: 2 })` -> `: 1` branch arm unhit (count 0)!
	v8_json := fmt.aprintf(
		`{{"result":[{{"scriptId":"1","url":"file://%s","functions":[` +
		`{{"functionName":"","isBlockCoverage":true,"ranges":[{{"startOffset":0,"endOffset":%d,"count":1}}]}},` +
		`{{"functionName":"run","isBlockCoverage":true,"ranges":[{{"startOffset":%d,"endOffset":%d,"count":1}},{{"startOffset":%d,"endOffset":%d,"count":0}}]}}` +
		`]}}]}}`,
		ts_path, len(gen_js), idx_fn, len(gen_js) - 1, idx_alt, idx_alt + 3, allocator = alloc,
	)
	defer delete(v8_json, alloc)

	trs := [1]V8_Transform_Record{{url = ts_path, file = ts_path, code = gen_js, map_json = map_json}}
	blobs := [1]string{v8_json}
	rep, err := parse_v8_coverage(blobs[:], V8_Parse_Options{project_root = root, transforms = trs[:]}, alloc)
	defer coverage_report_destroy(&rep)

	testing.expect_value(t, err, Coverage_Error.None)
	testing.expect_value(t, len(rep.files), 1)
	fc := rep.files[0]
	testing.expect_value(t, fc.rel_path, "src/engine.ts")
	// ZERO phantom statements/lines from comments, interface, type, declare, overloads, empty `;`, or `}`!
	testing.expect_value(t, fc.stmts_total, u32(2))
	testing.expect_value(t, fc.stmts_hit, u32(2))
	testing.expect_value(t, fc.lines_total, u32(2))
	testing.expect_value(t, fc.lines_hit, u32(2))
	testing.expect_value(t, fc.branches_total, u32(2))
	testing.expect_value(t, fc.branches_hit, u32(1))
	testing.expect_value(t, fc.funcs_total, u32(1))
	testing.expect_value(t, fc.funcs_hit, u32(1))
	testing.expect_value(t, len(fc.uncovered_lines), 0)

	// Verify Compact and JSONL surface `stmts=` and `"stmts_hit"`/`"stmts_total"`/`"stmts_pct"` cleanly!
	cb, _ := strings.builder_make(0, 256, alloc)
	defer strings.builder_destroy(&cb)
	format_coverage(strings.to_writer(&cb), &rep, .Compact)
	compact := strings.to_string(cb)
	testing.expect(t, strings.contains(compact, "coverage (mimir-v8): stmts=2/2 (100.0%) lines=2/2 (100.0%) branches=1/2 (50.0%) funcs=1/1 (100.0%) files=1"), "compact header surfaces stmts")

	jb, _ := strings.builder_make(0, 512, alloc)
	defer strings.builder_destroy(&jb)
	format_coverage(strings.to_writer(&jb), &rep, .Jsonl)
	jsonl := strings.to_string(jb)
	testing.expect(t, strings.contains(jsonl, `"stmts_hit":2,"stmts_total":2,"stmts_pct":100.00`), "jsonl surfaces additive stmts fields")
}

@(test)
test_ast_v8_inline_ignore_directives :: proc(t: ^testing.T) {
	alloc := context.allocator

	code := strings.join({
		"export function active(x) {",
		"  const marker = \"/* v8 ignore start */\";", // String literal MUST NOT trigger ignore!
		"  /* istanbul ignore else */",
		"  if (x) {",
		"    /* v8 ignore next 2 */",
		"    const skip1 = 1;",
		"    const skip2 = 2;",
		"    /* mimir-cov-ignore-next-line */",
		"    const skip3 = 3;",
		"    return marker.length;",
		"  }",
		"  /* v8 ignore start */",
		"  const deadBlockA = 10;",
		"  if (deadBlockA > 5) return 99;",
		"  /* v8 ignore stop */",
		"  /* c8 ignore start */",
		"  const c8Dead = 20;",
		"  /* c8 ignore stop */",
		"  /* mimir-cov-ignore-start */",
		"  const mimirDead = 30;",
		"  /* mimir-cov-ignore-end */",
		"  return 0;",
		"}",
		"/* v8 ignore next */",
		"export function ignoredV8Fn() {",
		"  if (Math.random() > 0.5) return 1;",
		"  return 2;",
		"}",
		"/* c8 ignore next */",
		"export function ignoredC8Fn() {",
		"  return 42;",
		"}",
		"/* istanbul ignore next */",
		"export function ignoredIstanbulFn() {",
		"  return 99;",
		"}",
	}, "\n", alloc)
	defer delete(code, alloc)

	// Mark `active` executed (except lines 12..22 after `if (x) { ... return ... }`, AND all 3 ignored functions uncalled!).
	idx_active := strings.index(code, "function active")
	idx_after_if := strings.index(code, "  /* v8 ignore start */")
	idx_end_active := strings.index(code, "/* v8 ignore next */")
	idx_ret0 := strings.index(code, "  return 0;")

	// Note: `return 0;` is NOT ignored, so we'll verify `return 0;` IS reported as the ONLY uncovered statement/line,
	// while ALL ignored statements, branches, and functions are completely excluded from BOTH hit and total!
	v8_json := fmt.aprintf(
		`{{"result":[{{"scriptId":"1","url":"/repo/src/ign.js","functions":[` +
		`{{"functionName":"","isBlockCoverage":true,"ranges":[{{"startOffset":0,"endOffset":%d,"count":1}}]}},` +
		`{{"functionName":"active","isBlockCoverage":true,"ranges":[{{"startOffset":%d,"endOffset":%d,"count":1}},{{"startOffset":%d,"endOffset":%d,"count":0}}]}},` +
		`{{"functionName":"ignoredV8Fn","isBlockCoverage":false,"ranges":[{{"startOffset":%d,"endOffset":%d,"count":0}}]}}` +
		`]}}]}}`,
		len(code),
		idx_active, idx_end_active - 1,
		idx_after_if, idx_ret0 + len("  return 0;"),
		idx_end_active, len(code),
		allocator = alloc,
	)
	defer delete(v8_json, alloc)

	trs := [1]V8_Transform_Record{{url = "/repo/src/ign.js", file = "/repo/src/ign.js", code = code}}
	blobs := [1]string{v8_json}
	rep, err := parse_v8_coverage(blobs[:], V8_Parse_Options{project_root = "/repo", transforms = trs[:]}, alloc)
	defer coverage_report_destroy(&rep)

	testing.expect_value(t, err, Coverage_Error.None)
	testing.expect_value(t, len(rep.files), 1)
	fc := rep.files[0]

	// Only 1 non-ignored function (`active`) -> 1/1! (All 3 ignored functions excluded!)
	testing.expect_value(t, fc.funcs_total, u32(1))
	testing.expect_value(t, fc.funcs_hit, u32(1))
	testing.expect_value(t, len(fc.uncovered_funcs), 0)

	// Only 1 non-ignored branch arm (`then` of `if (x)`, since implicit `else` has `/* istanbul ignore else */`!) -> 1/1!
	testing.expect_value(t, fc.branches_total, u32(1))
	testing.expect_value(t, fc.branches_hit, u32(1))

	// Non-ignored executable statements:
	// L2: `const marker = ...` (hit)
	// L4: `if (x)` (hit)
	// L10: `return marker.length;` (hit)
	// L22: `return 0;` (missed)
	testing.expect_value(t, fc.stmts_total, u32(4))
	testing.expect_value(t, fc.stmts_hit, u32(3))
	testing.expect_value(t, fc.lines_total, u32(4))
	testing.expect_value(t, fc.lines_hit, u32(3))
	testing.expect_value(t, len(fc.uncovered_lines), 1)
	testing.expect_value(t, fc.uncovered_lines[0], Line_Range{start = 22, end = 22})
}

@(test)
test_ast_v8_svelte5_and_astro_multidialect_and_tsx :: proc(t: ^testing.T) {
	alloc := context.allocator
	root, ok := _make_temp_cov_dir("mimir-tcov-multidialect", alloc)
	testing.expect(t, ok, "create temp dir")
	if !ok {
		return
	}
	defer {
		_ = os.remove_all(root)
		delete(root, alloc)
	}

	src_dir, _ := _join_path_alloc(root, "src", alloc)
	defer delete(src_dir, alloc)
	_ = os.make_directory_all(src_dir)

	// 1. Svelte 5 SFC with `<script module lang="ts">` + `<script lang="ts">` + HTML + `<style>`!
	// L1:  <script module lang="ts">
	// L2:    export interface Props { initial: number; }
	// L3:    export function formatCount(n: number): string {
	// L4:      return n > 0 ? `+${n}` : `${n}`;
	// L5:    }
	// L6:  </script>
	// L7:  <script lang="ts">
	// L8:    let count = $state(0);
	// L9:    export function inc(step = 1) {
	// L10:     if (step > 0) { count += step; }
	// L11:   }
	// L12:   export function unusedReset() {
	// L13:     count = 0;
	// L14:   }
	// L15: </script>
	// L16: <button>{count}</button>
	// L17: <style>button { color: red; }</style>
	svelte_src := strings.join({
		"<script module lang=\"ts\">",
		"  export interface Props { initial: number; }",
		"  export function formatCount(n: number): string {",
		"    return n > 0 ? `+${n}` : `${n}`;",
		"  }",
		"</script>",
		"<script lang=\"ts\">",
		"  let count = $state(0);",
		"  export function inc(step = 1) {",
		"    if (step > 0) { count += step; }",
		"  }",
		"  export function unusedReset() {",
		"    count = 0;",
		"  }",
		"</script>",
		"<button>{count}</button>",
		"<style>button { color: red; }</style>",
	}, "\n", alloc)
	defer delete(svelte_src, alloc)
	svelte_path, _ := _join_path_alloc(src_dir, "Counter.svelte", alloc)
	defer delete(svelte_path, alloc)
	testing.expect(t, os.write_entire_file(svelte_path, svelte_src) == nil, "write Counter.svelte")

	// Compiled Svelte JS + SourceMap pointing back to Counter.svelte lines 3, 4, 8, 9, 10, 12, 13!
	svelte_js := strings.join({
		"export function formatCount(n) {",
		"  return n > 0 ? `+${n}` : `${n}`;",
		"}",
		"let count = 0;",
		"export function inc(step = 1) {",
		"  if (step > 0) { count += step; }",
		"}",
		"export function unusedReset() {",
		"  count = 0;",
		"}",
	}, "\n", alloc)
	defer delete(svelte_js, alloc)

	smb, _ := strings.builder_make(0, 128, alloc)
	defer strings.builder_destroy(&smb)
	// Gen lines 1..10 -> orig 0-based lines: 2, 3, 4, 7, 8, 9, 10, 11, 12, 13
	_encode_vlq(0, &smb); _encode_vlq(0, &smb); _encode_vlq(2, &smb); _encode_vlq(0, &smb); strings.write_byte(&smb, ';')
	_encode_vlq(0, &smb); _encode_vlq(0, &smb); _encode_vlq(1, &smb); _encode_vlq(0, &smb); strings.write_byte(&smb, ';')
	_encode_vlq(0, &smb); _encode_vlq(0, &smb); _encode_vlq(1, &smb); _encode_vlq(0, &smb); strings.write_byte(&smb, ';')
	_encode_vlq(0, &smb); _encode_vlq(0, &smb); _encode_vlq(3, &smb); _encode_vlq(0, &smb); strings.write_byte(&smb, ';')
	_encode_vlq(0, &smb); _encode_vlq(0, &smb); _encode_vlq(1, &smb); _encode_vlq(0, &smb); strings.write_byte(&smb, ';')
	_encode_vlq(0, &smb); _encode_vlq(0, &smb); _encode_vlq(1, &smb); _encode_vlq(0, &smb); strings.write_byte(&smb, ';')
	_encode_vlq(0, &smb); _encode_vlq(0, &smb); _encode_vlq(1, &smb); _encode_vlq(0, &smb); strings.write_byte(&smb, ';')
	_encode_vlq(0, &smb); _encode_vlq(0, &smb); _encode_vlq(1, &smb); _encode_vlq(0, &smb); strings.write_byte(&smb, ';')
	_encode_vlq(0, &smb); _encode_vlq(0, &smb); _encode_vlq(1, &smb); _encode_vlq(0, &smb); strings.write_byte(&smb, ';')
	_encode_vlq(0, &smb); _encode_vlq(0, &smb); _encode_vlq(1, &smb); _encode_vlq(0, &smb)

	svelte_map := fmt.aprintf(
		`{{"version":3,"sources":["%s"],"mappings":"%s"}}`,
		svelte_path, strings.to_string(smb), allocator = alloc,
	)
	defer delete(svelte_map, alloc)

	// V8 ran `formatCount(5)` (ternary alt `: ${n}` unhit) and `inc(2)` (implicit else unhit), never called `unusedReset`!
	idx_s_alt := strings.index(svelte_js, ": `${n}`")
	idx_s_reset := strings.index(svelte_js, "function unusedReset")
	svelte_v8 := fmt.aprintf(
		`{{"result":[{{"scriptId":"1","url":"file://%s","functions":[` +
		`{{"functionName":"","isBlockCoverage":true,"ranges":[{{"startOffset":0,"endOffset":%d,"count":1}},{{"startOffset":%d,"endOffset":%d,"count":0}},{{"startOffset":%d,"endOffset":%d,"count":0}}]}}` +
		`]}}]}}`,
		svelte_path, len(svelte_js),
		idx_s_alt, idx_s_alt + len(": `${n}`"),
		idx_s_reset, len(svelte_js),
		allocator = alloc,
	)
	defer delete(svelte_v8, alloc)

	{
		trs := [1]V8_Transform_Record{{url = svelte_path, file = svelte_path, code = svelte_js, map_json = svelte_map}}
		blobs := [1]string{svelte_v8}
		rep, err := parse_v8_coverage(blobs[:], V8_Parse_Options{project_root = root, transforms = trs[:]}, alloc)
		defer coverage_report_destroy(&rep)
		testing.expect_value(t, err, Coverage_Error.None)
		testing.expect_value(t, len(rep.files), 1)
		fc := rep.files[0]
		testing.expect_value(t, fc.rel_path, "src/Counter.svelte")
		// 3 functions: formatCount (hit), inc (hit), unusedReset (uncovered @ L12)!
		testing.expect_value(t, fc.funcs_total, u32(3))
		testing.expect_value(t, fc.funcs_hit, u32(2))
		testing.expect_value(t, len(fc.uncovered_funcs), 1)
		testing.expect_value(t, fc.uncovered_funcs[0].name, "unusedReset")
		testing.expect_value(t, fc.uncovered_funcs[0].line, u32(12))
		// Statements: L4 (`return`), L8 (`let count`), L10 (`if`, `count += step`), L13 (`count = 0`) = 5 stmts (4 hit)!
		// ZERO phantom lines from `interface Props`, `<script>`, `<button>`, or `<style>`!
		testing.expect_value(t, fc.stmts_total, u32(5))
		testing.expect_value(t, fc.stmts_hit, u32(4))
		testing.expect_value(t, fc.lines_total, u32(4))
		testing.expect_value(t, fc.lines_hit, u32(3))
		testing.expect_value(t, len(fc.uncovered_lines), 1)
		testing.expect_value(t, fc.uncovered_lines[0], Line_Range{start = 13, end = 13})
		// Branches: ternary (1/2) + implicit `if (step > 0)` (1/2) = 2/4 (P0-3: no phantom default param)!
		testing.expect_value(t, fc.branches_total, u32(4))
		testing.expect_value(t, fc.branches_hit, u32(2))
	}

	// 2. Astro component `.astro` with TypeScript frontmatter + HTML template!
	// L1:  ---
	// L2:  export interface Props { title: string; urgent?: boolean; }
	// L3:  const badge = Astro.props.urgent ? 'URGENT' : 'NORMAL';
	// L4:  function fmtTitle(t: string): string {
	// L5:    if (!t) return 'Untitled';
	// L6:    return t;
	// L7:  }
	// L8:  const heading = fmtTitle(Astro.props.title);
	// L9:  ---
	// L10: <article><h1>{heading}</h1><span>{badge}</span></article>
	astro_src := strings.join({
		"---",
		"export interface Props { title: string; urgent?: boolean; }",
		"const badge = Astro.props.urgent ? 'URGENT' : 'NORMAL';",
		"function fmtTitle(t: string): string {",
		"  if (!t) return 'Untitled';",
		"  return t;",
		"}",
		"const heading = fmtTitle(Astro.props.title);",
		"---",
		"<article><h1>{heading}</h1><span>{badge}</span></article>",
	}, "\n", alloc)
	defer delete(astro_src, alloc)
	astro_path, _ := _join_path_alloc(src_dir, "Card.astro", alloc)
	defer delete(astro_path, alloc)
	testing.expect(t, os.write_entire_file(astro_path, astro_src) == nil, "write Card.astro")

	astro_js := strings.join({
		"const badge = Astro.props.urgent ? 'URGENT' : 'NORMAL';",
		"function fmtTitle(t) {",
		"  if (!t) return 'Untitled';",
		"  return t;",
		"}",
		"const heading = fmtTitle(Astro.props.title);",
	}, "\n", alloc)
	defer delete(astro_js, alloc)

	amb, _ := strings.builder_make(0, 128, alloc)
	defer strings.builder_destroy(&amb)
	// Gen lines 1..6 -> orig 0-based lines: 2, 3, 4, 5, 6, 7
	_encode_vlq(0, &amb); _encode_vlq(0, &amb); _encode_vlq(2, &amb); _encode_vlq(0, &amb); strings.write_byte(&amb, ';')
	_encode_vlq(0, &amb); _encode_vlq(0, &amb); _encode_vlq(1, &amb); _encode_vlq(0, &amb); strings.write_byte(&amb, ';')
	_encode_vlq(0, &amb); _encode_vlq(0, &amb); _encode_vlq(1, &amb); _encode_vlq(0, &amb); strings.write_byte(&amb, ';')
	_encode_vlq(0, &amb); _encode_vlq(0, &amb); _encode_vlq(1, &amb); _encode_vlq(0, &amb); strings.write_byte(&amb, ';')
	_encode_vlq(0, &amb); _encode_vlq(0, &amb); _encode_vlq(1, &amb); _encode_vlq(0, &amb); strings.write_byte(&amb, ';')
	_encode_vlq(0, &amb); _encode_vlq(0, &amb); _encode_vlq(1, &amb); _encode_vlq(0, &amb)

	astro_map := fmt.aprintf(
		`{{"version":3,"sources":["%s"],"mappings":"%s"}}`,
		astro_path, strings.to_string(amb), allocator = alloc,
	)
	defer delete(astro_map, alloc)

	// V8 ran with `urgent = false` (missed `'URGENT'`) and `title = 'Hi'` (missed `return 'Untitled';`)!
	idx_a_urg := strings.index(astro_js, "'URGENT'")
	idx_a_unt := strings.index(astro_js, "return 'Untitled';")
	astro_v8 := fmt.aprintf(
		`{{"result":[{{"scriptId":"1","url":"file://%s","functions":[` +
		`{{"functionName":"","isBlockCoverage":true,"ranges":[{{"startOffset":0,"endOffset":%d,"count":1}},{{"startOffset":%d,"endOffset":%d,"count":0}},{{"startOffset":%d,"endOffset":%d,"count":0}}]}}` +
		`]}}]}}`,
		astro_path, len(astro_js),
		idx_a_urg, idx_a_urg + len("'URGENT'"),
		idx_a_unt, idx_a_unt + len("return 'Untitled';"),
		allocator = alloc,
	)
	defer delete(astro_v8, alloc)

	{
		trs := [1]V8_Transform_Record{{url = astro_path, file = astro_path, code = astro_js, map_json = astro_map}}
		blobs := [1]string{astro_v8}
		rep, err := parse_v8_coverage(blobs[:], V8_Parse_Options{project_root = root, transforms = trs[:]}, alloc)
		defer coverage_report_destroy(&rep)
		testing.expect_value(t, err, Coverage_Error.None)
		testing.expect_value(t, len(rep.files), 1)
		fc := rep.files[0]
		testing.expect_value(t, fc.rel_path, "src/Card.astro")
		// Statements: L3 `badge`, L5 `if (!t)` + `return 'Untitled';`, L6 `return t;`, L8 `heading` = 5 stmts (4 hit)!
		testing.expect_value(t, fc.stmts_total, u32(5))
		testing.expect_value(t, fc.stmts_hit, u32(4))
		// Lines: L3, L5, L6, L8 = 4 lines (all 4 hit because L5 `if (!t)` ran!), ZERO phantom lines from `---`, `interface Props`, or `<article>`!
		testing.expect_value(t, fc.lines_total, u32(4))
		testing.expect_value(t, fc.lines_hit, u32(4))
		// Branches: ternary (1/2) + implicit `if (!t)` (1/2) = 2/4!
		testing.expect_value(t, fc.branches_total, u32(4))
		testing.expect_value(t, fc.branches_hit, u32(2))
		testing.expect_value(t, fc.funcs_total, u32(1))
		testing.expect_value(t, fc.funcs_hit, u32(1))
	}

	// 3. Direct AST extraction check for TSX JSX expressions (`?:` and `&&` inside JSX)!
	tsx_src := "export interface BannerProps { loading: boolean; isAdmin: boolean; }\nexport function Banner({ loading, isAdmin }: BannerProps) {\n  return <div>{loading ? <span /> : <p />}{isAdmin && <b />}</div>;\n}\n"
	a: arena.Arena
	_ = arena.init(&a, arena.Arena_Options{mode = .Growing_VM, reserve_size = 512 * mem.Kilobyte})
	defer arena.destroy(&a)
	tsx_sites, tsx_ok := extract_ast_cov_sites(&a, tsx_src, "src/Banner.tsx", alloc)
	testing.expect(t, tsx_ok && tsx_sites.valid, "TSX extracted cleanly")
	testing.expect_value(t, len(tsx_sites.funcs), 1)
	testing.expect_value(t, len(tsx_sites.stmts), 1)
	testing.expect_value(t, len(tsx_sites.branches), 2) // `?:` and `&&` inside JSX!

	// 4. Graceful fallback on syntactically broken JS (never crashes, still reports coverage!).
	broken_code := "const ok = 1;\nfunction ((( broken\n"
	broken_v8 := fmt.aprintf(
		`{{"result":[{{"scriptId":"1","url":"/repo/src/broken.js","functions":[{{"functionName":"","isBlockCoverage":true,"ranges":[{{"startOffset":0,"endOffset":%d,"count":1}}]}}]}}]}}`,
		len(broken_code), allocator = alloc,
	)
	defer delete(broken_v8, alloc)
	b_trs := [1]V8_Transform_Record{{url = "/repo/src/broken.js", file = "/repo/src/broken.js", code = broken_code}}
	b_blobs := [1]string{broken_v8}
	rep_b, err_b := parse_v8_coverage(b_blobs[:], V8_Parse_Options{project_root = "/repo", transforms = b_trs[:]}, alloc)
	defer coverage_report_destroy(&rep_b)
	testing.expect_value(t, err_b, Coverage_Error.None)
	testing.expect_value(t, len(rep_b.files), 1)
	testing.expect(t, rep_b.files[0].lines_hit > 0, "syntax-error file falls back gracefully")
}

@(test)
test_ast_v8_live_node_v22_e2e_multi_branch_and_map_join :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux && ODIN_OS != .Darwin {
		return
	}
	alloc := context.allocator
	root, ok := _make_temp_cov_dir("mimir-tcov-u2-e2e", alloc)
	testing.expect(t, ok, "create temp root")
	if !ok {
		return
	}
	defer {
		_ = os.remove_all(root)
		delete(root, alloc)
	}

	src_dir, _ := _join_path_alloc(root, "src", alloc)
	defer delete(src_dir, alloc)
	_ = os.make_directory_all(src_dir)

	run_dir, _ := _join_path_alloc(root, ".mimir-run", alloc)
	defer delete(run_dir, alloc)

	wf, gen_ok := generate_mimir_v8_wrapper(Wrapper_Config{
		project_root = root,
		run_dir      = run_dir,
	}, alloc)
	testing.expect(t, gen_ok, "generate setup-cov.mjs")
	defer wrapper_files_destroy(&wf)

	// Multi-branch ES module exercising:
	// - `classify`: implicit `if` (only true -> 1/2), `&&` (short-circuited -> 1/2), ternary (only alt -> 1/2)
	// - `oneLine`: multi-stmt single line `if (x) return 1; return 2;` called with true (stmts 2/3, branches 1/2, lines 1/1)
	// - `ignoredHelper`: excluded by `/* v8 ignore next */` (0 impact on totals or uncovered_funcs!)
	// - `neverCalledExport`: uncalled export containing `if`, `||`, `?:`, default param (0/7 branches, uncovered_exports!)
	mod_b, _ := strings.builder_make(0, 512, alloc)
	defer strings.builder_destroy(&mod_b)
	strings.write_string(&mod_b, "/* Header multi-line\n * comment block\n */\n")
	strings.write_string(&mod_b, "export function classify(n, flag) {\n")
	strings.write_string(&mod_b, "  let tag = 'base';\n")
	strings.write_string(&mod_b, "  if (n > 0) { tag = 'pos'; }\n")
	strings.write_string(&mod_b, "  const both = flag && n > 10;\n")
	strings.write_string(&mod_b, "  return both ? 'big' : tag;\n")
	strings.write_string(&mod_b, "}\n")
	strings.write_string(&mod_b, "export function oneLine(x) { if (x) return 1; return 2; }\n")
	strings.write_string(&mod_b, "/* v8 ignore next */\n")
	strings.write_string(&mod_b, "export function ignoredHelper() {\n")
	strings.write_string(&mod_b, "  return 999;\n")
	strings.write_string(&mod_b, "}\n")
	strings.write_string(&mod_b, "export function neverCalledExport(x = 1) {\n")
	strings.write_string(&mod_b, "  if (x) return x || 2;\n")
	strings.write_string(&mod_b, "  return x ? 3 : 4;\n")
	strings.write_string(&mod_b, "}\n")

	mod_path, _ := _join_path_alloc(src_dir, "logic.mjs", alloc)
	defer delete(mod_path, alloc)
	testing.expect(t, os.write_entire_file(mod_path, strings.to_string(mod_b)) == nil, "write src/logic.mjs")

	entry_path, _ := _join_path_alloc(root, "driver.mjs", alloc)
	defer delete(entry_path, alloc)
	entry_src := "import { classify, oneLine } from './src/logic.mjs';\nif (classify(5, false) !== 'pos') process.exit(1);\nif (oneLine(true) !== 1) process.exit(2);\n"
	testing.expect(t, os.write_entire_file(entry_path, entry_src) == nil, "write driver.mjs")

	// Build real `.mimir/cache/index.v1.sqlite` for `map_join`!
	cache_dir, _ := _join_path_alloc(root, ".mimir/cache", alloc)
	defer delete(cache_dir, alloc)
	_, sync_err := mimir_map.sync_workspace(mimir_map.Map_Options{
		project_root = root,
		cache_dir    = ".mimir/cache",
	}, alloc)
	testing.expect_value(t, sync_err, mimir_map.Map_Error.None)

	db_path, _ := _join_path_alloc(cache_dir, "map/index.v1.sqlite", alloc)
	defer delete(db_path, alloc)

	import_arg := fmt.aprintf("--import=file://%s", wf.setup_path, allocator = alloc)
	defer delete(import_arg, alloc)
	argv := [3]string{"node", import_arg, entry_path}
	pr := test_core.run_command_with_pgid_timeout(test_core.Proc_Options{
		argv        = argv[:],
		working_dir = root,
		timeout_ms  = 5000,
	}, alloc)
	if pr.err == .Executable_Not_Found {
		return
	}
	testing.expect_value(t, pr.err, test_core.Proc_Error.None)
	testing.expect_value(t, pr.exit_code, 0)

	rep, cerr := parse_v8_coverage_dir(run_dir, root, alloc)
	defer coverage_report_destroy(&rep)
	testing.expect_value(t, cerr, Coverage_Error.None)
	testing.expect(t, join_uncovered_exports(&rep, db_path, alloc), "map_join succeeded on live Node v22 coverage")

	found := false
	for f in rep.files {
		if f.rel_path != "src/logic.mjs" {
			continue
		}
		found = true
		// Functions: classify (hit), oneLine (hit), neverCalledExport (uncovered @ L15). `ignoredHelper` excluded!
		testing.expect_value(t, f.funcs_total, u32(3))
		testing.expect_value(t, f.funcs_hit, u32(2))
		testing.expect_value(t, len(f.uncovered_funcs), 1)
		if len(f.uncovered_funcs) == 1 {
			testing.expect_value(t, f.uncovered_funcs[0].name, "neverCalledExport")
			testing.expect_value(t, f.uncovered_funcs[0].line, u32(15))
		}
		// Statements:
		// classify: L5 `tag`, L6 `if` + `tag = 'pos'`, L7 `both`, L8 `return` = 5/5 hit
		// oneLine: L10 `if`, `return 1;` (hit), `return 2;` (missed) = 2/3 hit
		// neverCalledExport: L16 `if`, `return x || 2;`, L17 `return x ? 3 : 4;` = 0/3 hit
		// Total = 7/11 stmts!
		testing.expect_value(t, f.stmts_total, u32(11))
		testing.expect_value(t, f.stmts_hit, u32(7))
		// Lines: L5, L6, L7, L8, L10 covered (5); L16, L17 uncovered (2) -> 5/7 lines!
		testing.expect_value(t, f.lines_total, u32(7))
		testing.expect_value(t, f.lines_hit, u32(5))
		testing.expect_value(t, len(f.uncovered_lines), 1)
		if len(f.uncovered_lines) == 1 {
			testing.expect_value(t, f.uncovered_lines[0], Line_Range{start = 16, end = 17})
		}
		// Branches:
		// classify: implicit if (1/2) + `flag && n > 10` (1/2) + ternary (1/2) = 3/6
		// oneLine: implicit if (1/2) = 1/2
		// neverCalledExport: implicit if (0/2) + `x || 2` (0/2) + ternary (0/2) = 0/6 (P0-3: no phantom default param)
		// Total = 4/14 branches!
		testing.expect_value(t, f.branches_total, u32(14))
		testing.expect_value(t, f.branches_hit, u32(4))

		// map_join surfaced `neverCalledExport` (and NOT `classify`, `oneLine`, or `ignoredHelper`)!
		has_never := false
		has_classify := false
		has_ignored := false
		for ue in f.uncovered_exports {
			if ue.qualname == "neverCalledExport" {
				has_never = true
			}
			if ue.qualname == "classify" {
				has_classify = true
			}
			if ue.qualname == "ignoredHelper" {
				has_ignored = true
			}
		}
		testing.expect(t, has_never, "map_join surfaced uncalled export neverCalledExport")
		testing.expect(t, !has_classify, "map_join did not flag covered export classify")
		testing.expect(t, !has_ignored, "map_join did not flag v8-ignored export ignoredHelper")
	}
	testing.expect(t, found, "live Node v22 captured src/logic.mjs")

	// Validate strict RFC 8259 JSONL output with additive stmts fields.
	jb, _ := strings.builder_make(0, 1024, alloc)
	defer strings.builder_destroy(&jb)
	format_coverage(strings.to_writer(&jb), &rep, .Jsonl)

	pa: arena.Arena
	_ = arena.init(&pa, arena.Arena_Options{mode = .Growing_VM, reserve_size = 512 * mem.Kilobyte})
	defer arena.destroy(&pa)
	rest := strings.to_string(jb)
	for len(rest) > 0 {
		nl := strings.index_byte(rest, '\n')
		line: string
		if nl < 0 {
			line = rest
			rest = ""
		} else {
			line = rest[:nl]
			rest = rest[nl + 1:]
		}
		if len(line) == 0 {
			continue
		}
		arena.reset(&pa)
		res := json.parse_string(&pa, line, nil, json.JSON_OPTIONS_STRICT)
		testing.expect(t, !res.has_errors && res.doc != nil && res.doc.has_root, "live e2e JSONL must be strict RFC 8259")
	}
}

@(test)
test_ast_v8_inline_branch_ignores_utf16_emojis_and_scale :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. Inline branch-arm ignores: `/* istanbul ignore if */`, `/* v8 ignore next */ else`, `a || /* v8 ignore next */ b`!
	code := strings.join({
		"export function pick(a, b, c) {",
		"  /* istanbul ignore if */",
		"  if (a) {",
		"    return 1;",
		"  } else {",
		"    const v = b || /* v8 ignore next */ c;",
		"    if (v) {",
		"      return 2;",
		"    } /* v8 ignore next */ else {",
		"      return 3;",
		"    }",
		"  }",
		"}",
	}, "\n", alloc)
	defer delete(code, alloc)

	idx_then := strings.index(code, "{\n    return 1;\n  }")
	idx_else2 := strings.index(code, "else {\n      return 3;\n    }")
	idx_or_c := strings.index(code, "|| /* v8 ignore next */ c")

	// Execution: `pick(false, true, false)` -> `if (a)` then arm missed (ignored!), `else` hit, `b` hit, `|| c` missed (ignored!), `if (v)` then hit, `else` missed (ignored!) -> 100%!
	v8_json := fmt.aprintf(
		`{{"result":[{{"scriptId":"1","url":"/repo/src/inline_ign.js","functions":[` +
		`{{"functionName":"","isBlockCoverage":true,"ranges":[{{"startOffset":0,"endOffset":%d,"count":1}}]}},` +
		`{{"functionName":"pick","isBlockCoverage":true,"ranges":[` +
		`{{"startOffset":7,"endOffset":%d,"count":1}},` +
		`{{"startOffset":%d,"endOffset":%d,"count":0}},` +
		`{{"startOffset":%d,"endOffset":%d,"count":0}},` +
		`{{"startOffset":%d,"endOffset":%d,"count":0}}` +
		`]}}]}}]}}`,
		len(code),
		len(code),
		idx_then, idx_then + len("{\n    return 1;\n  }"),
		idx_or_c, idx_or_c + len("|| /* v8 ignore next */ c"),
		idx_else2, idx_else2 + len("else {\n      return 3;\n    }"),
		allocator = alloc,
	)
	defer delete(v8_json, alloc)

	trs := [1]V8_Transform_Record{{url = "/repo/src/inline_ign.js", file = "/repo/src/inline_ign.js", code = code}}
	blobs := [1]string{v8_json}
	rep, err := parse_v8_coverage(blobs[:], V8_Parse_Options{project_root = "/repo", transforms = trs[:]}, alloc)
	defer coverage_report_destroy(&rep)

	testing.expect_value(t, err, Coverage_Error.None)
	testing.expect_value(t, len(rep.files), 1)
	fc := rep.files[0]
	// Active branch arms: `if (a)` else (1/1) + `b || c` left `b` (1/1) + `if (v)` then (1/1) -> 3/3 = 100%!
	testing.expect_value(t, fc.branches_total, u32(3))
	testing.expect_value(t, fc.branches_hit, u32(3))
	testing.expect_value(t, fc.stmts_total, u32(4)) // if(a), const v, if(v), return 2
	testing.expect_value(t, fc.stmts_hit, u32(4))
	testing.expect(t, file_is_full_100(fc), "all non-ignored arms and statements covered -> 100%")

	// 2. UTF-16 surrogate-pair emoji byte alignment on AST sites (exact UTF-16 -> UTF-8 byte mapping!).
	emoji_code := "export function greet(ok) {\n  const s = \"🚀🔥🎉\";\n  if (ok) return s + \"✨\";\n  return \"💔\";\n}\n"
	etbl, _ := build_utf16_line_table(emoji_code, alloc)
	defer utf16_line_table_destroy(&etbl)
	// Line 4 (`  return "💔";\n`) starts at `etbl.line_u16_starts[3]` in UTF-16 coordinates!
	u16_ret2_s := etbl.line_u16_starts[3]
	u16_ret2_e := etbl.line_u16_starts[4]
	u16_fn_s := u32(7) // after `export `

	emoji_v8 := fmt.aprintf(
		`{{"result":[{{"scriptId":"1","url":"/repo/src/emoji.js","functions":[` +
		`{{"functionName":"","isBlockCoverage":true,"ranges":[{{"startOffset":0,"endOffset":%d,"count":1}}]}},` +
		`{{"functionName":"greet","isBlockCoverage":true,"ranges":[{{"startOffset":%d,"endOffset":%d,"count":1}},{{"startOffset":%d,"endOffset":%d,"count":0}}]}}` +
		`]}}]}}`,
		etbl.total_u16_len, u16_fn_s, etbl.total_u16_len - 1, u16_ret2_s, u16_ret2_e, allocator = alloc,
	)
	defer delete(emoji_v8, alloc)
	e_trs := [1]V8_Transform_Record{{url = "/repo/src/emoji.js", file = "/repo/src/emoji.js", code = emoji_code}}
	e_blobs := [1]string{emoji_v8}
	rep_e, err_e := parse_v8_coverage(e_blobs[:], V8_Parse_Options{project_root = "/repo", transforms = e_trs[:]}, alloc)
	defer coverage_report_destroy(&rep_e)

	testing.expect_value(t, err_e, Coverage_Error.None)
	testing.expect_value(t, len(rep_e.files), 1)
	fe := rep_e.files[0]
	testing.expect_value(t, fe.stmts_total, u32(4)) // const s, if(ok), return s+"✨", return "💔"
	testing.expect_value(t, fe.stmts_hit, u32(3))
	testing.expect_value(t, fe.branches_total, u32(2))
	testing.expect_value(t, fe.branches_hit, u32(1))
	testing.expect_value(t, len(fe.uncovered_lines), 1)
	testing.expect_value(t, fe.uncovered_lines[0], Line_Range{start = 4, end = 4})

	// 3. Scale test: 200 multi-branch functions (800 stmts, 800 branch arms, 200 funcs) in one pass!
	scale_b, _ := strings.builder_make(0, 16384, alloc)
	defer strings.builder_destroy(&scale_b)
	for i in 0 ..< 200 {
		fmt.sbprintf(&scale_b, "export function fn%d(x) {{ if (x > 0) return x ? 1 : 2; return 0; }}\n", i)
	}
	scale_code := strings.to_string(scale_b)
	stbl, _ := build_utf16_line_table(scale_code, alloc)
	defer utf16_line_table_destroy(&stbl)

	v8_sb, _ := strings.builder_make(0, 16384, alloc)
	defer strings.builder_destroy(&v8_sb)
	strings.write_string(&v8_sb, `{"result":[{"scriptId":"1","url":"/repo/src/scale.js","functions":[`)
	fmt.sbprintf(&v8_sb, `{{"functionName":"","isBlockCoverage":true,"ranges":[{{"startOffset":0,"endOffset":%d,"count":1}}]}}`, stbl.total_u16_len)
	for i in 0 ..< 200 {
		ls := stbl.line_u16_starts[i] + 7
		le := stbl.line_u16_starts[i + 1] - 1
		cnt := 1 if (i % 2 == 0) else 0
		fmt.sbprintf(&v8_sb, `,{{"functionName":"fn%d","isBlockCoverage":true,"ranges":[{{"startOffset":%d,"endOffset":%d,"count":%d}}]}}`, i, ls, le, cnt)
	}
	strings.write_string(&v8_sb, `]}]}`)

	s_trs := [1]V8_Transform_Record{{url = "/repo/src/scale.js", file = "/repo/src/scale.js", code = scale_code}}
	s_blobs := [1]string{strings.to_string(v8_sb)}
	rep_s, err_s := parse_v8_coverage(s_blobs[:], V8_Parse_Options{project_root = "/repo", transforms = s_trs[:]}, alloc)
	defer coverage_report_destroy(&rep_s)
	testing.expect_value(t, err_s, Coverage_Error.None)
	testing.expect_value(t, len(rep_s.files), 1)
	fs := rep_s.files[0]
	testing.expect_value(t, fs.funcs_total, u32(200))
	testing.expect_value(t, fs.funcs_hit, u32(100))
	testing.expect_value(t, fs.stmts_total, u32(600)) // 3 stmts per fn (if, return1, return0)
	testing.expect_value(t, fs.stmts_hit, u32(300))
	testing.expect_value(t, fs.branches_total, u32(800)) // 4 arms per fn (if+implicit_else + ternary 2 arms)
	// For each called fn (100 of them), parent=1 and then=1 -> implicit else is 0 (1/2) + ternary 2/2 = 3/4 -> 300/800!
	testing.expect_value(t, fs.branches_hit, u32(300))
}

// =============================================================================
// U2 Adversarial Red-Team Regression Suite (P0-1..5, P1-1..5, P2-1..3)
// =============================================================================

@(test)
test_u2_redteam_p0_1_p0_2_p0_5_sourcemap_utf8_ts_strip_newlines_and_overlaps :: proc(t: ^testing.T) {
	alloc := context.allocator
	root, ok := _make_temp_cov_dir("mimir-tcov-rt-p01", alloc)
	testing.expect(t, ok, "create temp root")
	if !ok {
		return
	}
	defer {
		_ = os.remove_all(root)
		delete(root, alloc)
	}
	src_dir, _ := _join_path_alloc(root, "src", alloc)
	defer delete(src_dir, alloc)
	_ = os.make_directory_all(src_dir)

	// P0-1a: Multi-byte UTF-8 German umlauts with coarse line-start sourcemap (ok = true):
	// `äöüÄÖÜßäöü` is 10 UTF-16 units but 20 UTF-8 bytes! `return 1;` must be HIT and `return 2;` UNCOVERED!
	{
		umlaut_src := "export function check(ok) { const s = \"äöüÄÖÜßäöü\"; if (ok) return 1; return 2; }\n"
		umlaut_path, _ := _join_path_alloc(src_dir, "umlaut.ts", alloc)
		defer delete(umlaut_path, alloc)
		_ = os.write_entire_file(umlaut_path, umlaut_src)

		utbl, _ := build_utf16_line_table(umlaut_src, alloc)
		defer utf16_line_table_destroy(&utbl)
		// Compute exact UTF-16 offsets of ` return 2;`!
		b_ret2 := strings.index(umlaut_src, " return 2;")
		// 10 two-byte umlaut chars precede ` return 2;` -> UTF-16 offset is byte_offset - 10!
		u16_ret2_s := u32(b_ret2 - 10)
		u16_ret2_e := u16_ret2_s + u32(len(" return 2;"))
		u16_fn_e := utbl.total_u16_len - 1 // before '\n'

		sm := fmt.aprintf(`{{"version":3,"sources":["%s"],"mappings":"AAAA"}}`, umlaut_path, allocator = alloc)
		defer delete(sm, alloc)
		v8 := fmt.aprintf(
			`{{"result":[{{"scriptId":"1","url":"file://%s","functions":[` +
			`{{"functionName":"","isBlockCoverage":true,"ranges":[{{"startOffset":0,"endOffset":%d,"count":1}}]}},` +
			`{{"functionName":"check","isBlockCoverage":true,"ranges":[{{"startOffset":7,"endOffset":%d,"count":1}},{{"startOffset":%d,"endOffset":%d,"count":0}}]}}` +
			`]}}]}}`,
			umlaut_path, utbl.total_u16_len, u16_fn_e, u16_ret2_s, u16_ret2_e, allocator = alloc,
		)
		defer delete(v8, alloc)
		trs := [1]V8_Transform_Record{{url = umlaut_path, file = umlaut_path, code = umlaut_src, map_json = sm}}
		blobs := [1]string{v8}
		rep, err := parse_v8_coverage(blobs[:], V8_Parse_Options{project_root = root, transforms = trs[:]}, alloc)
		defer coverage_report_destroy(&rep)
		testing.expect_value(t, err, Coverage_Error.None)
		testing.expect_value(t, len(rep.files), 1)
		fc := rep.files[0]
		// Stmts: `const s`, `if (ok)`, `return 1;` (all 3 HIT), `return 2;` (UNCOVERED) -> 3/4!
		testing.expect_value(t, fc.stmts_total, u32(4))
		testing.expect_value(t, fc.stmts_hit, u32(3))
		testing.expect_value(t, fc.branches_total, u32(2))
		testing.expect_value(t, fc.branches_hit, u32(1))
	}

	// P0-1b: Stripped TypeScript types on a single line with coarse line-start sourcemap (`pick(5, 10)` -> 1/2 branches!):
	// Tests BOTH (1) types before branch (`x: number, y: number): number`) AND (2) types before AND after (`as number`).
	{
		ts_src := "export function pick(x: number, y: number): number { return x > 0 ? x : y; }\nexport function pickAs(x: number, y: number): number { return (x > 0 ? x : y) as number; }\n"
		ts_path, _ := _join_path_alloc(src_dir, "pick_ts.ts", alloc)
		defer delete(ts_path, alloc)
		_ = os.write_entire_file(ts_path, ts_src)

		gen_js := "export function pick(x, y) { return x > 0 ? x : y; }\nexport function pickAs(x, y) { return (x > 0 ? x : y); }\n"
		sm := fmt.aprintf(`{{"version":3,"sources":["%s"],"mappings":"AAAA;AACA"}}`, ts_path, allocator = alloc)
		defer delete(sm, alloc)

		idx_alt1 := strings.index(gen_js, ": y")
		idx_fn2 := strings.index(gen_js, "function pickAs")
		idx_alt2 := strings.last_index(gen_js, ": y")

		v8 := fmt.aprintf(
			`{{"result":[{{"scriptId":"1","url":"file://%s","functions":[` +
			`{{"functionName":"","isBlockCoverage":true,"ranges":[{{"startOffset":0,"endOffset":%d,"count":1}}]}},` +
			`{{"functionName":"pick","isBlockCoverage":true,"ranges":[{{"startOffset":7,"endOffset":52,"count":1}},{{"startOffset":%d,"endOffset":%d,"count":0}}]}},` +
			`{{"functionName":"pickAs","isBlockCoverage":true,"ranges":[{{"startOffset":%d,"endOffset":%d,"count":1}},{{"startOffset":%d,"endOffset":%d,"count":0}}]}}` +
			`]}}]}}`,
			ts_path, len(gen_js),
			idx_alt1, idx_alt1 + 3,
			idx_fn2, len(gen_js) - 1, idx_alt2, idx_alt2 + 3, allocator = alloc,
		)
		defer delete(v8, alloc)
		trs := [1]V8_Transform_Record{{url = ts_path, file = ts_path, code = gen_js, map_json = sm}}
		blobs := [1]string{v8}
		rep, err := parse_v8_coverage(blobs[:], V8_Parse_Options{project_root = root, transforms = trs[:]}, alloc)
		defer coverage_report_destroy(&rep)
		testing.expect_value(t, err, Coverage_Error.None)
		testing.expect_value(t, len(rep.files), 1)
		fc := rep.files[0]
		// Both `pick` and `pickAs` hit ONLY the consequent arm -> 2/4 (50%) branches (NEVER 4/4)!
		testing.expect_value(t, fc.branches_total, u32(4))
		testing.expect_value(t, fc.branches_hit, u32(2))
		testing.expect_value(t, fc.funcs_total, u32(2))
		testing.expect_value(t, fc.funcs_hit, u32(2))
		testing.expect(t, !file_is_full_100(fc), "50% ternary branches on stripped-TS lines must NOT be 100%")
	}

	// P0-2: Trailing `\n` at end of covered line where V8 starts the next line's `count = 0` range on `\n`!
	{
		nl_src := "export function early(x: boolean): number {\n  if (x) { return 1; }\n  return 2;\n}\n"
		nl_path, _ := _join_path_alloc(src_dir, "early.ts", alloc)
		defer delete(nl_path, alloc)
		_ = os.write_entire_file(nl_path, nl_src)

		gen_js := "export function early(x) {\n  if (x) { return 1; }\n  return 2;\n}\n"
		// Real Node v22 V8 puts the uncovered range starting on `\n` right after `{ return 1; }`!
		idx_nl := strings.index(gen_js, "\n  return 2;\n")
		sm := fmt.aprintf(`{{"version":3,"sources":["%s"],"mappings":"AAAA;AACA;AACA;AACA"}}`, nl_path, allocator = alloc)
		defer delete(sm, alloc)
		v8 := fmt.aprintf(
			`{{"result":[{{"scriptId":"1","url":"file://%s","functions":[` +
			`{{"functionName":"","isBlockCoverage":true,"ranges":[{{"startOffset":0,"endOffset":%d,"count":1}}]}},` +
			`{{"functionName":"early","isBlockCoverage":true,"ranges":[{{"startOffset":7,"endOffset":%d,"count":1}},{{"startOffset":%d,"endOffset":%d,"count":0}}]}}` +
			`]}}]}}`,
			nl_path, len(gen_js), len(gen_js) - 1, idx_nl, idx_nl + len("\n  return 2;\n"), allocator = alloc,
		)
		defer delete(v8, alloc)
		trs := [1]V8_Transform_Record{{url = nl_path, file = nl_path, code = gen_js, map_json = sm}}
		blobs := [1]string{v8}
		rep, err := parse_v8_coverage(blobs[:], V8_Parse_Options{project_root = root, transforms = trs[:]}, alloc)
		defer coverage_report_destroy(&rep)
		testing.expect_value(t, err, Coverage_Error.None)
		fc := rep.files[0]
		// L2 (`if (x)` + `return 1;`) MUST stay covered (2/3 stmts, 1/2 lines, 1/2 branches); ONLY L3 uncovered!
		testing.expect_value(t, fc.stmts_total, u32(3))
		testing.expect_value(t, fc.stmts_hit, u32(2))
		testing.expect_value(t, fc.lines_total, u32(2))
		testing.expect_value(t, fc.lines_hit, u32(1))
		testing.expect_value(t, fc.branches_total, u32(2))
		testing.expect_value(t, fc.branches_hit, u32(1))
		testing.expect_value(t, len(fc.uncovered_lines), 1)
		testing.expect_value(t, fc.uncovered_lines[0], Line_Range{start = 3, end = 3})
	}

	// P0-5: `normalize_orig_cov_ranges` selects narrowest active range across non-nested partial overlaps
	// and tie-breaks equal widths on lowest count!
	{
		raw := [4]Orig_Cov_Range{
			{start = 10, end = 50, count = 1}, // width 40
			{start = 20, end = 60, count = 1}, // width 40 (partial overlap!)
			{start = 25, end = 35, count = 0}, // width 10 (hole!)
			{start = 40, end = 80, count = 0}, // width 40 (equal width with [20, 60) -> lowest count 0 wins on [40, 60)!)
		}
		flat, ok_f := normalize_orig_cov_ranges(raw[:], alloc)
		testing.expect(t, ok_f, "normalize ok")
		defer delete(flat, alloc)
		c15, ok15 := lookup_orig_byte_count(flat, 15)
		c30, ok30 := lookup_orig_byte_count(flat, 30)
		c45, ok45 := lookup_orig_byte_count(flat, 45)
		testing.expect(t, ok15 && c15 == 1, "[10,25) covered")
		testing.expect(t, ok30 && c30 == 0, "[25,35) narrowest hole wins")
		testing.expect(t, ok45 && c45 == 0, "[40,60) equal-width tie breaks to lowest count 0")
	}

	// P0-5: Unmapped 1-field segment between two mapped tokens on the same generated line must NOT bleed `orig_end_b`!
	{
		gap_src := "const a = 1; const b = 2;\n"
		gap_path, _ := _join_path_alloc(src_dir, "gap.ts", alloc)
		defer delete(gap_path, alloc)
		_ = os.write_entire_file(gap_path, gap_src)

		// Generated line has: col 0 -> orig col 0 (`const a = 1;`), col 12 -> 1-field unmapped, col 13 -> orig col 13 (`const b = 2;`)!
		// Build mappings: (0,0,0,0), (12), (1,0,0,13)
		mb, _ := strings.builder_make(0, 64, alloc)
		defer strings.builder_destroy(&mb)
		_encode_vlq(0, &mb); _encode_vlq(0, &mb); _encode_vlq(0, &mb); _encode_vlq(0, &mb)
		strings.write_byte(&mb, ',')
		_encode_vlq(12, &mb) // 1-field unmapped at gen_col 12!
		strings.write_byte(&mb, ',')
		_encode_vlq(1, &mb); _encode_vlq(0, &mb); _encode_vlq(0, &mb); _encode_vlq(13, &mb)

		sm := fmt.aprintf(`{{"version":3,"sources":["%s"],"mappings":"%s"}}`, gap_path, strings.to_string(mb), allocator = alloc)
		defer delete(sm, alloc)
		// Only `const a = 1;` ran (count=1); `const b = 2;` had count=0!
		v8 := fmt.aprintf(
			`{{"result":[{{"scriptId":"1","url":"file://%s","functions":[` +
			`{{"functionName":"","isBlockCoverage":true,"ranges":[{{"startOffset":0,"endOffset":%d,"count":1}},{{"startOffset":13,"endOffset":25,"count":0}}]}}` +
			`]}}]}}`,
			gap_path, len(gap_src), allocator = alloc,
		)
		defer delete(v8, alloc)
		trs := [1]V8_Transform_Record{{url = gap_path, file = gap_path, code = gap_src, map_json = sm}}
		blobs := [1]string{v8}
		rep, err := parse_v8_coverage(blobs[:], V8_Parse_Options{project_root = root, transforms = trs[:]}, alloc)
		defer coverage_report_destroy(&rep)
		testing.expect_value(t, err, Coverage_Error.None)
		fc := rep.files[0]
		testing.expect_value(t, fc.stmts_total, u32(2))
		testing.expect_value(t, fc.stmts_hit, u32(1))
	}
}

@(test)
test_u2_redteam_p0_3_p0_4_p1_4_p1_5_p2_1_p2_2_p2_3_accuracy :: proc(t: ^testing.T) {
	alloc := context.allocator

	// P0-3: Native JS default params & 0-iteration destructuring defaults produce 0 phantom branches,
	// while real V8-tracked branches INSIDE default initializers (`a = x || y`) ARE tracked!
	{
		code := "export function f(a = 1) { return a; }\nexport function loopZero() { for (const { a = 1 } of []) { return a; } return 0; }\nexport function nestedDef(x, a = x || 2) { return a; }\n"
		a: arena.Arena
		_ = arena.init(&a, arena.Arena_Options{mode = .Growing_VM, reserve_size = 512 * mem.Kilobyte})
		defer arena.destroy(&a)
		sites, ok := extract_ast_cov_sites(&a, code, "src/def.js", alloc)
		testing.expect(t, ok && sites.valid, "extract ok")
		// ONLY `x || 2` inside `nestedDef` produces a branch (1 branch, 2 arms); ZERO phantom Default_Param branches!
		testing.expect_value(t, len(sites.branches), 1)
		if len(sites.branches) == 1 {
			testing.expect_value(t, sites.branches[0].kind, Ast_Branch_Kind.Logical)
		}
	}

	// P0-4: `/* istanbul ignore if */` on implicit-else `if (x) { return 1; }` called ONLY with `true`:
	// `arm[0]` is ignored, and implicit `else` MUST report 0/1 (NOT false 1/1)!
	// When called with `false`, implicit `else` reports 1/1!
	{
		code := "export function guard(x) {\n  /* istanbul ignore if */\n  if (x) { return 1; }\n  return 2;\n}\n"
		idx_ret2 := strings.index(code, "\n  return 2;\n")
		idx_body := strings.index(code, "{ return 1; }")

		v8_true := fmt.aprintf(
			`{{"result":[{{"scriptId":"1","url":"/repo/src/p04.js","functions":[` +
			`{{"functionName":"","isBlockCoverage":true,"ranges":[{{"startOffset":0,"endOffset":%d,"count":1}}]}},` +
			`{{"functionName":"guard","isBlockCoverage":true,"ranges":[{{"startOffset":7,"endOffset":%d,"count":1}},{{"startOffset":%d,"endOffset":%d,"count":0}}]}}` +
			`]}}]}}`,
			len(code), len(code) - 1, idx_ret2, idx_ret2 + len("\n  return 2;\n"), allocator = alloc,
		)
		defer delete(v8_true, alloc)

		v8_false := fmt.aprintf(
			`{{"result":[{{"scriptId":"1","url":"/repo/src/p04.js","functions":[` +
			`{{"functionName":"","isBlockCoverage":true,"ranges":[{{"startOffset":0,"endOffset":%d,"count":1}}]}},` +
			`{{"functionName":"guard","isBlockCoverage":true,"ranges":[{{"startOffset":7,"endOffset":%d,"count":1}},{{"startOffset":%d,"endOffset":%d,"count":0}}]}}` +
			`]}}]}}`,
			len(code), len(code) - 1, idx_body, idx_body + len("{ return 1; }"), allocator = alloc,
		)
		defer delete(v8_false, alloc)

		trs := [1]V8_Transform_Record{{url = "/repo/src/p04.js", file = "/repo/src/p04.js", code = code}}

		bt := [1]string{v8_true}
		rep_t, et := parse_v8_coverage(bt[:], V8_Parse_Options{project_root = "/repo", transforms = trs[:]}, alloc)
		defer coverage_report_destroy(&rep_t)
		testing.expect_value(t, et, Coverage_Error.None)
		testing.expect_value(t, rep_t.files[0].branches_total, u32(1))
		testing.expect_value(t, rep_t.files[0].branches_hit, u32(0)) // NOT falsely 1/1!

		bf := [1]string{v8_false}
		rep_f, ef := parse_v8_coverage(bf[:], V8_Parse_Options{project_root = "/repo", transforms = trs[:]}, alloc)
		defer coverage_report_destroy(&rep_f)
		testing.expect_value(t, ef, Coverage_Error.None)
		testing.expect_value(t, rep_f.files[0].branches_total, u32(1))
		testing.expect_value(t, rep_f.files[0].branches_hit, u32(1))
	}

	// P1-4: `catch`/`finally` ignores, multi-comment `else` chains, `v8/c8 ignore if/else`, trailing punctuation!
	{
		code := strings.join({
			"export function resilient(x) {",
			"  try {",
			"    return x;",
			"  } /* v8 ignore next: unreachable catch */ catch (e) {",
			"    return -1;",
			"  } /* v8 ignore next */ finally {",
			"    console.log('done');",
			"  }",
			"}",
			"export function multiComment(a) {",
			"  /* v8 ignore if: covered elsewhere */",
			"  if (a) {",
			"    return 1;",
			"  } /* istanbul ignore else: legacy */ // reason",
			"  else /* note */ {",
			"    return 2;",
			"  }",
			"}",
			"/* c8 ignore next: helper */",
			"export function c8Skip() { return 0; }",
			"/* v8 ignore start: platform */",
			"export function platSkip() { return 9; }",
			"/* v8 ignore stop; */",
		}, "\n", alloc)
		defer delete(code, alloc)

		a: arena.Arena
		_ = arena.init(&a, arena.Arena_Options{mode = .Growing_VM, reserve_size = 512 * mem.Kilobyte})
		defer arena.destroy(&a)
		sites, ok := extract_ast_cov_sites(&a, code, "src/p14.js", alloc)
		testing.expect(t, ok && sites.valid, "p14 extract ok")
		// Functions: ONLY `resilient` and `multiComment` (`c8Skip` and `platSkip` excluded!).
		testing.expect_value(t, len(sites.funcs), 2)
		// Stmts: `try`, `return x;` (catch & finally ignored!) + `if (a)` (both arms ignored!) = 3 stmts!
		testing.expect_value(t, len(sites.stmts), 3)
		// Branches: 0 (both `if` and `else` of `multiComment` were ignored!).
		testing.expect_value(t, len(sites.branches), 0)
	}

	// P1-5: Untransformed `!has_sm` uses `tr.rec.code` directly even if a stale disk file differs!
	{
		root, rok := _make_temp_cov_dir("mimir-tcov-p15", alloc)
		testing.expect(t, rok, "temp dir")
		if rok {
			defer {
				_ = os.remove_all(root)
				delete(root, alloc)
			}
			fp, _ := _join_path_alloc(root, "mod.js", alloc)
			defer delete(fp, alloc)
			// Stale disk version has 1 statement; executed `code` has 2 statements!
			_ = os.write_entire_file(fp, "export const stale = 1;\n")

			live_code := "export const a = 1;\nexport const b = 2;\n"
			v8 := fmt.aprintf(
				`{{"result":[{{"scriptId":"1","url":"file://%s","functions":[{{"functionName":"","isBlockCoverage":true,"ranges":[{{"startOffset":0,"endOffset":%d,"count":1}},{{"startOffset":20,"endOffset":39,"count":0}}]}}]}}]}}`,
				fp, len(live_code), allocator = alloc,
			)
			defer delete(v8, alloc)
			trs := [1]V8_Transform_Record{{url = fp, file = fp, code = live_code}}
			blobs := [1]string{v8}
			rep, err := parse_v8_coverage(blobs[:], V8_Parse_Options{project_root = root, transforms = trs[:]}, alloc)
			defer coverage_report_destroy(&rep)
			testing.expect_value(t, err, Coverage_Error.None)
			testing.expect_value(t, rep.files[0].stmts_total, u32(2))
			testing.expect_value(t, rep.files[0].stmts_hit, u32(1))
		}
	}

	// P2-2: `if (x) return () => 1;` with `x = true` and uncalled inner arrow -> `then` arm HIT (1/2 branches), arrow UNCOVERED!
	{
		code := "export function mk(x) { if (x) return () => 1; return () => 2; }\n"
		idx_arr1 := strings.index(code, "() => 1")
		idx_ret2 := strings.index(code, " return () => 2;")
		v8 := fmt.aprintf(
			`{{"result":[{{"scriptId":"1","url":"/repo/src/p22.js","functions":[` +
			`{{"functionName":"","isBlockCoverage":true,"ranges":[{{"startOffset":0,"endOffset":%d,"count":1}}]}},` +
			`{{"functionName":"mk","isBlockCoverage":true,"ranges":[{{"startOffset":7,"endOffset":%d,"count":1}},{{"startOffset":%d,"endOffset":%d,"count":0}}]}},` +
			`{{"functionName":"","isBlockCoverage":false,"ranges":[{{"startOffset":%d,"endOffset":%d,"count":0}}]}}` +
			`]}}]}}`,
			len(code), len(code) - 1,
			idx_ret2, len(code) - 2,
			idx_arr1, idx_arr1 + len("() => 1"), allocator = alloc,
		)
		defer delete(v8, alloc)
		trs := [1]V8_Transform_Record{{url = "/repo/src/p22.js", file = "/repo/src/p22.js", code = code}}
		blobs := [1]string{v8}
		rep, err := parse_v8_coverage(blobs[:], V8_Parse_Options{project_root = "/repo", transforms = trs[:]}, alloc)
		defer coverage_report_destroy(&rep)
		testing.expect_value(t, err, Coverage_Error.None)
		fc := rep.files[0]
		testing.expect_value(t, fc.branches_total, u32(2))
		testing.expect_value(t, fc.branches_hit, u32(1))
		testing.expect_value(t, fc.funcs_total, u32(3)) // mk + 2 arrows
		testing.expect_value(t, fc.funcs_hit, u32(1))   // only mk hit!
	}

	// P2-3: `\x00` Rollup/Vite virtual IDs and `virtual:` URLs are skipped!
	{
		v8 := `{"result":[` +
			`{"scriptId":"1","url":"\u0000vite/preload-helper.js","functions":[{"functionName":"","isBlockCoverage":true,"ranges":[{"startOffset":0,"endOffset":10,"count":1}]}]},` +
			`{"scriptId":"2","url":"virtual:pwa-register","functions":[{"functionName":"","isBlockCoverage":true,"ranges":[{"startOffset":0,"endOffset":10,"count":1}]}]}` +
			`]}`
		blobs := [1]string{v8}
		rep, err := parse_v8_coverage(blobs[:], V8_Parse_Options{project_root = "/repo"}, alloc)
		defer coverage_report_destroy(&rep)
		testing.expect_value(t, err, Coverage_Error.None)
		testing.expect_value(t, len(rep.files), 0)
	}

	// P2-1: 0%-covered file where an exported fn has `/* v8 ignore next */` -> `map_join` MUST NOT flag ignored export!
	{
		root, rok := _make_temp_cov_dir("mimir-tcov-p21", alloc)
		testing.expect(t, rok, "temp root")
		if rok {
			defer {
				_ = os.remove_all(root)
				delete(root, alloc)
			}
			src_dir, _ := _join_path_alloc(root, "src", alloc)
			defer delete(src_dir, alloc)
			_ = os.make_directory_all(src_dir)

			src := "/* v8 ignore next */\nexport function ignoredZero() {\n  return 1;\n}\nexport function realZero() {\n  return 2;\n}\n"
			fp, _ := _join_path_alloc(src_dir, "zero.ts", alloc)
			defer delete(fp, alloc)
			_ = os.write_entire_file(fp, src)

			cache_dir, _ := _join_path_alloc(root, ".mimir/cache", alloc)
			defer delete(cache_dir, alloc)
			_, sync_err := mimir_map.sync_workspace(mimir_map.Map_Options{
				project_root = root,
				cache_dir    = ".mimir/cache",
			}, alloc)
			testing.expect_value(t, sync_err, mimir_map.Map_Error.None)
			db_path, _ := _join_path_alloc(cache_dir, "map/index.v1.sqlite", alloc)
			defer delete(db_path, alloc)

			// 0% coverage (neither function called).
			idx_fn1 := strings.index(src, "function ignoredZero")
			idx_fn2 := strings.index(src, "function realZero")
			v8 := fmt.aprintf(
				`{{"result":[{{"scriptId":"1","url":"file://%s","functions":[` +
				`{{"functionName":"","isBlockCoverage":true,"ranges":[{{"startOffset":0,"endOffset":%d,"count":1}}]}},` +
				`{{"functionName":"ignoredZero","isBlockCoverage":false,"ranges":[{{"startOffset":%d,"endOffset":%d,"count":0}}]}},` +
				`{{"functionName":"realZero","isBlockCoverage":false,"ranges":[{{"startOffset":%d,"endOffset":%d,"count":0}}]}}` +
				`]}}]}}`,
				fp, len(src), idx_fn1, idx_fn2 - 8, idx_fn2, len(src) - 1, allocator = alloc,
			)
			defer delete(v8, alloc)
			blobs := [1]string{v8}
			rep, err := parse_v8_coverage(blobs[:], V8_Parse_Options{project_root = root}, alloc)
			defer coverage_report_destroy(&rep)
			testing.expect_value(t, err, Coverage_Error.None)
			testing.expect(t, join_uncovered_exports(&rep, db_path, alloc), "map_join ok")
			testing.expect_value(t, len(rep.files), 1)
			fc := rep.files[0]
			testing.expect_value(t, fc.lines_hit, u32(0))
			testing.expect_value(t, len(fc.uncovered_exports), 1)
			if len(fc.uncovered_exports) == 1 {
				testing.expect_value(t, fc.uncovered_exports[0].qualname, "realZero")
			}
		}
	}
}

@(test)
test_u2_redteam_live_node_v22_p1_1_class_inits_p1_2_curried_arrow_p1_3_optional_chain :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux && ODIN_OS != .Darwin {
		return
	}
	alloc := context.allocator
	root, ok := _make_temp_cov_dir("mimir-tcov-rt-live", alloc)
	testing.expect(t, ok, "create temp root")
	if !ok {
		return
	}
	defer {
		_ = os.remove_all(root)
		delete(root, alloc)
	}

	src_dir, _ := _join_path_alloc(root, "src", alloc)
	defer delete(src_dir, alloc)
	_ = os.make_directory_all(src_dir)

	run_dir, _ := _join_path_alloc(root, ".mimir-run", alloc)
	defer delete(run_dir, alloc)

	wf, gen_ok := generate_mimir_v8_wrapper(Wrapper_Config{
		project_root = root,
		run_dir      = run_dir,
	}, alloc)
	testing.expect(t, gen_ok, "generate wrapper")
	defer wrapper_files_destroy(&wf)

	// Module 1 (P1-1): Uninstantiated class with BOTH `static {}` / `static z` AND instance `x = 1`,
	// plus an instantiated class with both!
	cls_src := strings.join({
		"export class Uninst {",
		"  x = 1;",
		"  static z = 9;",
		"  static {",
		"    this.y = 2;",
		"  }",
		"  m() { return this.x; }",
		"}",
		"export class Inst {",
		"  x = 1;",
		"  static z = 9;",
		"  static {",
		"    this.y = 2;",
		"  }",
		"}",
	}, "\n", alloc)
	defer delete(cls_src, alloc)
	cls_path, _ := _join_path_alloc(src_dir, "classes.mjs", alloc)
	defer delete(cls_path, alloc)
	_ = os.write_entire_file(cls_path, cls_src)

	// Module 2 (P1-2): Curried concise arrow called once (`curry(5)` without calling returned fn).
	cur_src := "export const curry = (x) => (y) => x + y;\n"
	cur_path, _ := _join_path_alloc(src_dir, "curried.mjs", alloc)
	defer delete(cur_path, alloc)
	_ = os.write_entire_file(cur_path, cur_src)

	// Module 3 (P1-3): Real V8 optional chaining branches (`a?.b`, `a?.()`, `a?.[k]`, chained `a?.b?.c`).
	opt_src := strings.join({
		"export function optNull(a) { return a?.b; }",
		"export function optObj(a) { return a?.b; }",
		"export function optBoth(a) { return a?.b; }",
		"export function optCall(a) { return a?.(); }",
		"export function optIdx(a, k) { return a?.[k]; }",
		"export function optDeepNull(a) { return a?.b?.c; }",
		"export function optDeepMid(a) { return a?.b?.c; }",
	}, "\n", alloc)
	defer delete(opt_src, alloc)
	opt_path, _ := _join_path_alloc(src_dir, "optchain.mjs", alloc)
	defer delete(opt_path, alloc)
	_ = os.write_entire_file(opt_path, opt_src)

	entry_src := strings.join({
		"import { Uninst, Inst } from './src/classes.mjs';",
		"import { curry } from './src/curried.mjs';",
		"import { optNull, optObj, optBoth, optCall, optIdx, optDeepNull, optDeepMid } from './src/optchain.mjs';",
		"if (Uninst.y !== 2 || Uninst.z !== 9) process.exit(1);",
		"const inst = new Inst();",
		"if (inst.x !== 1 || Inst.y !== 2) process.exit(2);",
		"const fn = curry(5);",
		"if (typeof fn !== 'function') process.exit(3);",
		"if (optNull(null) !== undefined) process.exit(4);",
		"if (optObj({ b: 7 }) !== 7) process.exit(5);",
		"if (optBoth(null) !== undefined || optBoth({ b: 8 }) !== 8) process.exit(6);",
		"if (optCall(null) !== undefined) process.exit(7);",
		"if (optIdx(null, 'k') !== undefined) process.exit(8);",
		"if (optDeepNull(null) !== undefined) process.exit(9);",
		"if (optDeepMid({ b: null }) !== undefined) process.exit(10);",
	}, "\n", alloc)
	defer delete(entry_src, alloc)
	entry_path, _ := _join_path_alloc(root, "run_rt.mjs", alloc)
	defer delete(entry_path, alloc)
	_ = os.write_entire_file(entry_path, entry_src)

	import_arg := fmt.aprintf("--import=file://%s", wf.setup_path, allocator = alloc)
	defer delete(import_arg, alloc)
	argv := [3]string{"node", import_arg, entry_path}
	pr := test_core.run_command_with_pgid_timeout(test_core.Proc_Options{
		argv        = argv[:],
		working_dir = root,
		timeout_ms  = 5000,
	}, alloc)
	if pr.err == .Executable_Not_Found {
		return
	}
	testing.expect_value(t, pr.err, test_core.Proc_Error.None)
	testing.expect_value(t, pr.exit_code, 0)

	rep, cerr := parse_v8_coverage_dir(run_dir, root, alloc)
	defer coverage_report_destroy(&rep)
	testing.expect_value(t, cerr, Coverage_Error.None)

	saw_classes := false
	saw_curried := false
	saw_optchain := false
	for f in rep.files {
		switch f.rel_path {
		case "src/classes.mjs":
			saw_classes = true
			// Stmts:
			// Uninst: L2 `x = 1` (UNCOVERED!), L3 `static z = 9` (HIT!), L5 `this.y = 2` (HIT!), L7 `return this.x` (UNCOVERED!)
			// Inst:   L10 `x = 1` (HIT!), L11 `static z = 9` (HIT!), L13 `this.y = 2` (HIT!)
			// Total: 5/7 stmts, 5/7 lines (uncovered: L2, L7), 0/1 funcs (`m@L7`)!
			testing.expect_value(t, f.stmts_total, u32(7))
			testing.expect_value(t, f.stmts_hit, u32(5))
			testing.expect_value(t, f.lines_total, u32(7))
			testing.expect_value(t, f.lines_hit, u32(5))
			testing.expect_value(t, len(f.uncovered_lines), 2)
			if len(f.uncovered_lines) == 2 {
				testing.expect_value(t, f.uncovered_lines[0], Line_Range{start = 2, end = 2})
				testing.expect_value(t, f.uncovered_lines[1], Line_Range{start = 7, end = 7})
			}

		case "src/curried.mjs":
			saw_curried = true
			// Stmts: `const curry = ...` (HIT), outer concise body `(y) => x + y` (HIT!), inner body `x + y` (UNCOVERED!)
			// Funcs: `curry` (HIT), inner `(anonymous)` (UNCOVERED!) -> 1/2 funcs, 2/3 stmts!
			testing.expect_value(t, f.stmts_total, u32(3))
			testing.expect_value(t, f.stmts_hit, u32(2))
			testing.expect_value(t, f.funcs_total, u32(2))
			testing.expect_value(t, f.funcs_hit, u32(1))

		case "src/optchain.mjs":
			saw_optchain = true
			// Branches:
			// optNull(null): 1/2
			// optObj({b:7}): 1/2
			// optBoth(null & {b:8}): 2/2
			// optCall(null): 1/2
			// optIdx(null,'k'): 1/2
			// optDeepNull(null): 1/4 (`a?.b` nullish hit, `?.c` unreached 0/2!)
			// optDeepMid({b:null}): 2/4 (`a?.b` non-nullish hit, `?.c` nullish hit!)
			// Total = 9 / 18 branches (50.0%)!
			testing.expect_value(t, f.branches_total, u32(18))
			testing.expect_value(t, f.branches_hit, u32(9))
		}
	}
	testing.expect(t, saw_classes, "live Node v22 captured src/classes.mjs")
	testing.expect(t, saw_curried, "live Node v22 captured src/curried.mjs")
	testing.expect(t, saw_optchain, "live Node v22 captured src/optchain.mjs")
}

// Regression test for Prod-Feedback Bug 2 (Vitest 5.1.2 + Vite 8.4 Rolldown/Oxc):
// Reproduces exact Vitest 5 / Vite 8 SSR-transformed JS + out-of-band SourceMap v3 (`sourceMapURL: ""`,
// `map` JSON string, `wrapper_offset: 209`, `__vite_ssr_exportName__` hoisting lines with `AAAA,CAAA`
// MagicString.prepend anchor, and `//# vitestCache=...` footer), verifying:
// 1. Exact original TS line numbers for shifted functions (`groupTasksByPriority@L28`, `mapTitles@L47`)
// 2. Exact `mimir_map` join for `uncovered_exports` (zero false positives on covered `countDone@L18`!)
// 3. Exact line-1 coverage for `unusedLine1@L1` & `secret@L1` (both `wrapper_offset` column alignment
//    and `__vite_ssr_exportName__` synthetic-line skipping!)
// 4. Defensive wrapper detection when `wrapper_offset` is omitted (`0`) in NDJSON.
@(test)
test_vitest5_vite8_rolldown_out_of_band_sourcemap_and_wrapper_offset :: proc(t: ^testing.T) {
	alloc := context.allocator
	root, ok := _make_temp_cov_dir("mimir-tcov-vitest5-v8", alloc)
	testing.expect(t, ok, "create temp root")
	if !ok {
		return
	}
	defer {
		_ = os.remove_all(root)
		delete(root, alloc)
	}

	lib_dir, _ := _join_path_alloc(root, "src/lib", alloc)
	defer delete(lib_dir, alloc)
	_ = os.make_directory_all(lib_dir)

	// 1. Original TS file with 17-line type/interface header shifting compiled JS lines by -12!
	modern_ts := strings.join({
		"export type Priority = 'low' | 'medium' | 'high';",                               // L1
		"",                                                                                 // L2
		"export interface TaskItem {",                                                      // L3
		"  id: string;",                                                                    // L4
		"  title: string;",                                                                 // L5
		"  priority: Priority;",                                                            // L6
		"  done: boolean;",                                                                 // L7
		"  tags?: string[];",                                                               // L8
		"}",                                                                                // L9
		"",                                                                                 // L10
		"export interface GroupedTasks {",                                                  // L11
		"  low: TaskItem[];",                                                               // L12
		"  medium: TaskItem[];",                                                            // L13
		"  high: TaskItem[];",                                                              // L14
		"}",                                                                                // L15
		"",                                                                                 // L16
		"// Counts completed tasks",                                                        // L17
		"export function countDone(tasks: readonly TaskItem[]): number {",                  // L18
		"  let n = 0;",                                                                     // L19
		"  for (const t of tasks) {",                                                       // L20
		"    if (t.done) {",                                                                // L21
		"      n += 1;",                                                                    // L22
		"    }",                                                                            // L23
		"  }",                                                                              // L24
		"  return n;",                                                                      // L25
		"}",                                                                                // L26
		"",                                                                                 // L27
		"export function groupTasksByPriority(tasks: readonly TaskItem[]): GroupedTasks {", // L28
		"  const out: GroupedTasks = { low: [], medium: [], high: [] };",                   // L29
		"  return out;",                                                                    // L30
		"}",                                                                                // L31
		"",                                                                                 // L32
		"export function formatTitle(task: TaskItem): string {",                            // L33
		"  return task.title;",                                                             // L34
		"}",                                                                                // L35
		"",                                                                                 // L36
		"export function mapTitles(tasks: readonly TaskItem[]): string[] {",                // L37
		"  return tasks.map((t) => formatTitle(t));",                                       // L38
		"}",                                                                                // L39
	}, "\n", alloc)
	defer delete(modern_ts, alloc)
	modern_path, _ := _join_path_alloc(lib_dir, "modernTs.ts", alloc)
	defer delete(modern_path, alloc)
	testing.expect(t, os.write_entire_file(modern_path, modern_ts) == nil, "write modernTs.ts")

	// 2. Original TS file with uncovered function on LINE 1 + covered function on LINE 2 + uncovered arrow on LINE 3.
	line1_ts := strings.join({
		"export function unusedLine1(x: number): number { return x * 2; }", // L1
		"export function usedLine2(x: number): number { return x + 1; }",   // L2
		"export const unusedArrow = (x: number) => x * 3;",                 // L3
	}, "\n", alloc)
	defer delete(line1_ts, alloc)
	line1_path, _ := _join_path_alloc(lib_dir, "line1.ts", alloc)
	defer delete(line1_path, alloc)
	testing.expect(t, os.write_entire_file(line1_path, line1_ts) == nil, "write line1.ts")

	// 3. No-exports TS file with uncalled arrow directly on LINE 1 (tests `wrapper_offset` column alignment!).
	noexp_ts := strings.join({
		"const secret = (x: number) => x + 1;", // L1
		"globalThis.__probe = secret;",          // L2
	}, "\n", alloc)
	defer delete(noexp_ts, alloc)
	noexp_path, _ := _join_path_alloc(lib_dir, "noexports.ts", alloc)
	defer delete(noexp_path, alloc)
	testing.expect(t, os.write_entire_file(noexp_path, noexp_ts) == nil, "write noexports.ts")

	// Build real `mimir_map` SQLite DB to verify `join_uncovered_exports`.
	cache_dir, _ := _join_path_alloc(root, ".mimir/cache", alloc)
	defer delete(cache_dir, alloc)
	_, sync_err := mimir_map.sync_workspace(mimir_map.Map_Options{
		project_root = root,
		cache_dir    = ".mimir/cache",
	}, alloc)
	testing.expect_value(t, sync_err, mimir_map.Map_Error.None)
	db_path, _ := _join_path_alloc(cache_dir, "map/index.v1.sqlite", alloc)
	defer delete(db_path, alloc)

	WRAPPER_DEF :: "'use strict';async (__vite_ssr_exports__,__vite_ssr_import_meta__,__vite_ssr_import__,__vite_ssr_dynamic_import__,__vite_ssr_exportAll__,__vite_ssr_exportName__,__filename,__dirname,module,exports,require)=>{{"
	#assert(len(WRAPPER_DEF) == 209)

	// Compiled modernTs.ts (exactly Vite 8 Rolldown SSR output shape).
	modern_body := strings.join({
		`__vite_ssr_exportName__("countDone", () => { try { return countDone } catch {} });`,            // gen L1 (synthetic!)
		`__vite_ssr_exportName__("groupTasksByPriority", () => { try { return groupTasksByPriority } catch {} });`, // gen L2
		`__vite_ssr_exportName__("formatTitle", () => { try { return formatTitle } catch {} });`,        // gen L3
		`__vite_ssr_exportName__("mapTitles", () => { try { return mapTitles } catch {} });`,            // gen L4
		`// Counts completed tasks`,                                                                      // gen L5
		`function countDone(tasks) {`,                                                                    // gen L6 -> orig L18
		`  let n = 0;`,                                                                                   // gen L7 -> orig L19
		`  for (const t of tasks) {`,                                                                     // gen L8 -> orig L20
		`    if (t.done) {`,                                                                              // gen L9 -> orig L21
		`      n += 1;`,                                                                                  // gen L10 -> orig L22
		`    }`,                                                                                          // gen L11 -> orig L23
		`  }`,                                                                                            // gen L12 -> orig L24
		`  return n;`,                                                                                    // gen L13 -> orig L25
		`}`,                                                                                              // gen L14 -> orig L26
		`function groupTasksByPriority(tasks) {`,                                                         // gen L15 -> orig L28
		`  const out = { low: [], medium: [], high: [] };`,                                               // gen L16 -> orig L29
		`  return out;`,                                                                                  // gen L17 -> orig L30
		`}`,                                                                                              // gen L18 -> orig L31
		`function formatTitle(task) {`,                                                                   // gen L19 -> orig L33
		`  return task.title;`,                                                                           // gen L20 -> orig L34
		`}`,                                                                                              // gen L21 -> orig L35
		`function mapTitles(tasks) {`,                                                                    // gen L22 -> orig L37
		`  return tasks.map((t) => formatTitle(t));`,                                                     // gen L23 -> orig L38
		`}`,                                                                                              // gen L24 -> orig L39
		`//# vitestCache=eyJ0ZXN0IjoxfQ==`,                                                               // gen L25
		`}}`,                                                                                             // gen L26
	}, "\n", alloc)
	defer delete(modern_body, alloc)
	modern_wrapped, _ := strings.concatenate({WRAPPER_DEF, modern_body}, alloc)
	defer delete(modern_wrapped, alloc)

	// Build exact VLQ sourcemap for modern_body (including Rolldown's `AAAA,CAAA` on gen L1!).
	sm_mod_b, _ := strings.builder_make(0, 256, alloc)
	defer strings.builder_destroy(&sm_mod_b)
	strings.write_string(&sm_mod_b, "AAAA,CAAA;;;;;") // gen L1 -> (0,0), gen L2-L5 unmapped
	// gen L6 -> orig L18 (idx 17): delta line = +17, orig_col = 7
	_encode_vlq(0, &sm_mod_b); _encode_vlq(0, &sm_mod_b); _encode_vlq(17, &sm_mod_b); _encode_vlq(7, &sm_mod_b)
	// gen L7..L14 -> orig L19..L26 (delta line +1 each, orig_col 0)
	strings.write_byte(&sm_mod_b, ';'); _encode_vlq(0, &sm_mod_b); _encode_vlq(0, &sm_mod_b); _encode_vlq(1, &sm_mod_b); _encode_vlq(-7, &sm_mod_b)
	for _ in 8 ..= 14 {
		strings.write_string(&sm_mod_b, ";AACA")
	}
	// gen L15 -> orig L28 (delta +2, orig_col 7)
	strings.write_byte(&sm_mod_b, ';'); _encode_vlq(0, &sm_mod_b); _encode_vlq(0, &sm_mod_b); _encode_vlq(2, &sm_mod_b); _encode_vlq(7, &sm_mod_b)
	// gen L16 -> orig L29 (delta +1, orig_col 0)
	strings.write_byte(&sm_mod_b, ';'); _encode_vlq(0, &sm_mod_b); _encode_vlq(0, &sm_mod_b); _encode_vlq(1, &sm_mod_b); _encode_vlq(-7, &sm_mod_b)
	// gen L17..L18 -> orig L30..L31
	strings.write_string(&sm_mod_b, ";AACA;AACA")
	// gen L19 -> orig L33 (delta +2, orig_col 7)
	strings.write_byte(&sm_mod_b, ';'); _encode_vlq(0, &sm_mod_b); _encode_vlq(0, &sm_mod_b); _encode_vlq(2, &sm_mod_b); _encode_vlq(7, &sm_mod_b)
	// gen L20 -> orig L34 (delta +1, orig_col 0)
	strings.write_byte(&sm_mod_b, ';'); _encode_vlq(0, &sm_mod_b); _encode_vlq(0, &sm_mod_b); _encode_vlq(1, &sm_mod_b); _encode_vlq(-7, &sm_mod_b)
	// gen L21 -> orig L35
	strings.write_string(&sm_mod_b, ";AACA")
	// gen L22 -> orig L37 (delta +2, orig_col 7)
	strings.write_byte(&sm_mod_b, ';'); _encode_vlq(0, &sm_mod_b); _encode_vlq(0, &sm_mod_b); _encode_vlq(2, &sm_mod_b); _encode_vlq(7, &sm_mod_b)
	// gen L23 -> orig L38 (delta +1, orig_col 0)
	strings.write_byte(&sm_mod_b, ';'); _encode_vlq(0, &sm_mod_b); _encode_vlq(0, &sm_mod_b); _encode_vlq(1, &sm_mod_b); _encode_vlq(-7, &sm_mod_b)
	// gen L24 -> orig L39
	strings.write_string(&sm_mod_b, ";AACA")

	modern_sm_json := fmt.aprintf(
		`{{"version":3,"sources":["modernTs.ts"],"names":[],"mappings":%q}}`,
		strings.to_string(sm_mod_b),
		allocator = alloc,
	)
	defer delete(modern_sm_json, alloc)

	// Compiled line1.ts (gen L1-L3 synthetic __vite_ssr_exportName__ with AAAA,CAAA on gen L1!).
	line1_body := strings.join({
		`__vite_ssr_exportName__("unusedLine1", () => { try { return unusedLine1 } catch {} });`,
		`__vite_ssr_exportName__("usedLine2", () => { try { return usedLine2 } catch {} });`,
		`__vite_ssr_exportName__("unusedArrow", () => { try { return unusedArrow } catch {} });`,
		`function unusedLine1(x) { return x * 2; }`,
		`function usedLine2(x) { return x + 1; }`,
		`const unusedArrow = (x) => x * 3;`,
		`}}`,
	}, "\n", alloc)
	defer delete(line1_body, alloc)
	line1_wrapped, _ := strings.concatenate({WRAPPER_DEF, line1_body}, alloc)
	defer delete(line1_wrapped, alloc)
	// gen L1: AAAA,CAAA (synthetic!), gen L2-L3: empty, gen L4 -> orig L1 col 7, gen L5 -> orig L2 col 7, gen L6 -> orig L3 col 7
	line1_sm_json := `{"version":3,"sources":["line1.ts"],"names":[],"mappings":"AAAA,CAAA;;;AAAO;AACA;AACA"}`

	// Compiled noexports.ts (NO export hoisting — line 1 starts directly with `const secret = (x) => x + 1;`!).
	noexp_body := "const secret = (x) => x + 1;\nglobalThis.__probe = secret;\n}}"
	noexp_wrapped, _ := strings.concatenate({WRAPPER_DEF, noexp_body}, alloc)
	defer delete(noexp_wrapped, alloc)
	// Exact token mappings on gen L1 matching Vite 8 Rolldown output for `noexports.ts`!
	noexp_sm_json := `{"version":3,"sources":["noexports.ts"],"names":[],"mappings":"AAAA,MAAM,UAAU,MAAc,IAAI;AAClC"}`

	// Compute exact wrapped offsets for uncalled functions.
	grp_s := strings.index(modern_wrapped, "function groupTasksByPriority")
	grp_e := strings.index(modern_wrapped, "function formatTitle") - 1
	map_s := strings.index(modern_wrapped, "function mapTitles")
	map_e := strings.index(modern_wrapped, "//# vitestCache") - 1
	u1_s := strings.index(line1_wrapped, "function unusedLine1")
	u1_e := strings.index(line1_wrapped, "function usedLine2") - 1
	ua_s := strings.index(line1_wrapped, "(x) => x * 3")
	ua_e := ua_s + len("(x) => x * 3")
	sec_s := strings.index(noexp_wrapped, "(x) => x + 1")
	sec_e := sec_s + len("(x) => x + 1")

	run_dir, _ := _join_path_alloc(root, ".mimir-v5-run", alloc)
	defer delete(run_dir, alloc)
	_ = os.make_directory_all(run_dir)

	// Write `sourcemaps-1-0-deadbeef.ndjson`:
	// - modernTs.ts WITH explicit `wrapper_offset: 209` and `sourceMapURL: ""`
	// - line1.ts WITH explicit `wrapper_offset: 209` and `sourceMapURL: ""`
	// - noexports.ts WITHOUT `wrapper_offset` (0) to ALSO verify defensive SSR wrapper detection!
	ndjson_b, _ := strings.builder_make(0, 4096, alloc)
	defer strings.builder_destroy(&ndjson_b)
	w := strings.to_writer(&ndjson_b)

	write_nd_rec :: proc(w: io.Writer, url, file, code, sm_json: string, wrapper_off: int) {
		_, _ = io.write_string(w, `{"url":`)
		_ = test_core.write_json_string(w, url)
		_, _ = io.write_string(w, `,"file":`)
		_ = test_core.write_json_string(w, file)
		_, _ = io.write_string(w, `,"code":`)
		_ = test_core.write_json_string(w, code)
		_, _ = io.write_string(w, `,"sourceMapURL":"","anchor_shifted":false,"map":`)
		_ = test_core.write_json_string(w, sm_json)
		if wrapper_off > 0 {
			_ = fmt.wprintf(w, `,"wrapper_offset":%d`, wrapper_off)
		}
		_, _ = io.write_string(w, "}\n")
	}

	modern_url, _ := strings.concatenate({"file://", modern_path}, alloc)
	defer delete(modern_url, alloc)
	line1_url, _ := strings.concatenate({"file://", line1_path}, alloc)
	defer delete(line1_url, alloc)
	noexp_url, _ := strings.concatenate({"file://", noexp_path}, alloc)
	defer delete(noexp_url, alloc)

	write_nd_rec(w, modern_url, modern_path, modern_wrapped, modern_sm_json, len(WRAPPER_DEF))
	write_nd_rec(w, line1_url, line1_path, line1_wrapped, line1_sm_json, len(WRAPPER_DEF))
	write_nd_rec(w, noexp_url, noexp_path, noexp_wrapped, noexp_sm_json, 0)

	nd_path, _ := _join_path_alloc(run_dir, "sourcemaps-1-0-deadbeef.ndjson", alloc)
	defer delete(nd_path, alloc)
	testing.expect(t, os.write_entire_file(nd_path, strings.to_string(ndjson_b)) == nil, "write sourcemaps ndjson")

	v8_json := fmt.aprintf(
		`{{"result":[` +
		`{{"scriptId":"10","url":%q,"functions":[` +
		`  {{"functionName":"","isBlockCoverage":true,"ranges":[{{"startOffset":0,"endOffset":%d,"count":1}}]}},` +
		`  {{"functionName":"groupTasksByPriority","isBlockCoverage":false,"ranges":[{{"startOffset":%d,"endOffset":%d,"count":0}}]}},` +
		`  {{"functionName":"mapTitles","isBlockCoverage":false,"ranges":[{{"startOffset":%d,"endOffset":%d,"count":0}}]}}` +
		`]}},` +
		`{{"scriptId":"11","url":%q,"functions":[` +
		`  {{"functionName":"","isBlockCoverage":true,"ranges":[{{"startOffset":0,"endOffset":%d,"count":1}}]}},` +
		`  {{"functionName":"unusedLine1","isBlockCoverage":false,"ranges":[{{"startOffset":%d,"endOffset":%d,"count":0}}]}},` +
		`  {{"functionName":"unusedArrow","isBlockCoverage":false,"ranges":[{{"startOffset":%d,"endOffset":%d,"count":0}}]}}` +
		`]}},` +
		`{{"scriptId":"12","url":%q,"functions":[` +
		`  {{"functionName":"","isBlockCoverage":true,"ranges":[{{"startOffset":0,"endOffset":%d,"count":1}}]}},` +
		`  {{"functionName":"secret","isBlockCoverage":false,"ranges":[{{"startOffset":%d,"endOffset":%d,"count":0}}]}}` +
		`]}}]}}`,
		modern_url, len(modern_wrapped), grp_s, grp_e, map_s, map_e,
		line1_url, len(line1_wrapped), u1_s, u1_e, ua_s, ua_e,
		noexp_url, len(noexp_wrapped), sec_s, sec_e,
		allocator = alloc,
	)
	defer delete(v8_json, alloc)
	v8_path, _ := _join_path_alloc(run_dir, "v8-1-0-deadbeef-1.json", alloc)
	defer delete(v8_path, alloc)
	testing.expect(t, os.write_entire_file(v8_path, v8_json) == nil, "write v8 snapshot")

	rep, cerr := parse_v8_coverage_dir(run_dir, root, alloc)
	defer coverage_report_destroy(&rep)
	testing.expect_value(t, cerr, Coverage_Error.None)
	testing.expect(t, join_uncovered_exports(&rep, db_path, alloc), "join_uncovered_exports succeeds")
	testing.expect_value(t, len(rep.files), 3)

	saw_modern := false
	saw_line1 := false
	saw_noexp := false
	for f in rep.files {
		switch f.rel_path {
		case "src/lib/modernTs.ts":
			saw_modern = true
			// Exact original TS lines: countDone@L18 & formatTitle@L33 covered;
			// groupTasksByPriority@L28 & mapTitles@L37 (& inner arrow @L38) uncovered!
			testing.expect_value(t, f.funcs_total, u32(5))
			testing.expect_value(t, f.funcs_hit, u32(2))
			testing.expect_value(t, len(f.uncovered_funcs), 3)
			if len(f.uncovered_funcs) == 3 {
				testing.expect_value(t, f.uncovered_funcs[0].name, "groupTasksByPriority")
				testing.expect_value(t, f.uncovered_funcs[0].line, u32(28))
				testing.expect_value(t, f.uncovered_funcs[1].name, "mapTitles")
				testing.expect_value(t, f.uncovered_funcs[1].line, u32(37))
				testing.expect_value(t, f.uncovered_funcs[2].line, u32(38))
			}
			testing.expect_value(t, len(f.uncovered_exports), 2)
			if len(f.uncovered_exports) == 2 {
				testing.expect_value(t, f.uncovered_exports[0].qualname, "groupTasksByPriority")
				testing.expect_value(t, f.uncovered_exports[0].start_line, u32(28))
				testing.expect_value(t, f.uncovered_exports[1].qualname, "mapTitles")
				testing.expect_value(t, f.uncovered_exports[1].start_line, u32(37))
			}

		case "src/lib/line1.ts":
			saw_line1 = true
			// Line 1 `unusedLine1` MUST remain uncovered despite `__vite_ssr_exportName__` `AAAA,CAAA`!
			testing.expect_value(t, f.funcs_total, u32(3))
			testing.expect_value(t, f.funcs_hit, u32(1))
			testing.expect_value(t, len(f.uncovered_funcs), 2)
			if len(f.uncovered_funcs) == 2 {
				testing.expect_value(t, f.uncovered_funcs[0].name, "unusedLine1")
				testing.expect_value(t, f.uncovered_funcs[0].line, u32(1))
				testing.expect_value(t, f.uncovered_funcs[1].name, "unusedArrow")
				testing.expect_value(t, f.uncovered_funcs[1].line, u32(3))
			}
			testing.expect_value(t, len(f.uncovered_exports), 2)
			if len(f.uncovered_exports) == 2 {
				testing.expect_value(t, f.uncovered_exports[0].qualname, "unusedLine1")
				testing.expect_value(t, f.uncovered_exports[0].start_line, u32(1))
				testing.expect_value(t, f.uncovered_exports[1].qualname, "unusedArrow")
				testing.expect_value(t, f.uncovered_exports[1].start_line, u32(3))
			}

		case "src/lib/noexports.ts":
			saw_noexp = true
			// Line 1 uncalled arrow MUST be uncovered even when `wrapper_offset` was omitted in NDJSON!
			testing.expect_value(t, f.funcs_total, u32(1))
			testing.expect_value(t, f.funcs_hit, u32(0))
			testing.expect_value(t, len(f.uncovered_funcs), 1)
			if len(f.uncovered_funcs) == 1 {
				testing.expect_value(t, f.uncovered_funcs[0].name, "secret")
				testing.expect_value(t, f.uncovered_funcs[0].line, u32(1))
			}
		}
	}
	testing.expect(t, saw_modern, "saw src/lib/modernTs.ts")
	testing.expect(t, saw_line1, "saw src/lib/line1.ts")
	testing.expect(t, saw_noexp, "saw src/lib/noexports.ts")
}

// Live Node v22 E2E test of generated `setup-cov.mjs` under Vitest 5's exact runtime model:
// `vm.runInThisContext` with negative `columnOffset: -codeDefinition.length`, NO inline
// `//# sourceMappingURL=...`, out-of-band `globalThis.__vitest_worker__.evaluatedModules`
// + `moduleExecutionInfo`, AND post-load `evaluatedModules.idToModuleMap.clear()` (simulating
// `vi.resetModules()`) to verify parse-time sourcemap capture!
@(test)
test_vitest5_setup_cov_live_node_mock_vitest_worker_evaluated_modules :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux && ODIN_OS != .Darwin {
		return
	}
	alloc := context.allocator
	root, ok := _make_temp_cov_dir("mimir-tcov-v5-live", alloc)
	testing.expect(t, ok, "create temp root")
	if !ok {
		return
	}
	defer {
		_ = os.remove_all(root)
		delete(root, alloc)
	}

	src_dir, _ := _join_path_alloc(root, "src", alloc)
	defer delete(src_dir, alloc)
	_ = os.make_directory_all(src_dir)

	run_dir, _ := _join_path_alloc(root, ".mimir-run", alloc)
	defer delete(run_dir, alloc)

	wf, gen_ok := generate_mimir_v8_wrapper(Wrapper_Config{
		project_root = root,
		run_dir      = run_dir,
	}, alloc)
	testing.expect(t, gen_ok, "generate wrapper")
	defer wrapper_files_destroy(&wf)

	// 10-line TS file where lines 1-5 are pure TS interface stripped during compile!
	ts_src := strings.join({
		"export interface Box {",                      // L1
		"  val: number;",                              // L2
		"}",                                           // L3
		"",                                            // L4
		"// helper",                                   // L5
		"export function usedFn(b: Box): number {",    // L6
		"  return b.val + 1;",                         // L7
		"}",                                           // L8
		"export function unusedFn(b: Box): number {",  // L9
		"  return b.val * 2;",                         // L10
		"}",                                           // L11
	}, "\n", alloc)
	defer delete(ts_src, alloc)
	ts_path, _ := _join_path_alloc(src_dir, "box.ts", alloc)
	defer delete(ts_path, alloc)
	testing.expect(t, os.write_entire_file(ts_path, ts_src) == nil, "write src/box.ts")

	// Harness simulates Vitest 5's VitestModuleEvaluator + VitestEvaluatedModules verbatim.
	ts_path_json_b, _ := strings.builder_make(0, len(ts_path) + 8, alloc)
	defer strings.builder_destroy(&ts_path_json_b)
	_ = test_core.write_json_string(strings.to_writer(&ts_path_json_b), ts_path)
	harness, _ := strings.concatenate({
		"import vm from 'node:vm';\n" +
		"import { pathToFileURL } from 'node:url';\n\n" +
		"const modPath = ", strings.to_string(ts_path_json_b), ";\n" +
		"const modUrl = pathToFileURL(modPath).href;\n\n" +
		"const codeDef = \"'use strict';async (__vite_ssr_exports__,__vite_ssr_exportName__)=>{{\";\n" +
		"const ssrCode = [\n" +
		"  '__vite_ssr_exportName__(\"usedFn\", () => { try { return usedFn } catch {} });',\n" +
		"  '__vite_ssr_exportName__(\"unusedFn\", () => { try { return unusedFn } catch {} });',\n" +
		"  'function usedFn(b) {',\n" +
		"  '  return b.val + 1;',\n" +
		"  '}',\n" +
		"  'function unusedFn(b) {',\n" +
		"  '  return b.val * 2;',\n" +
		"  '}',\n" +
		"].join('\\n');\n\n" +
		"// gen L1: AAAA,CAAA (synthetic!), gen L2: empty, gen L3..L8 -> orig L6..L11\n" +
		"const sourceMap = JSON.stringify({\n" +
		"  version: 3,\n" +
		"  sources: ['box.ts'],\n" +
		"  names: [],\n" +
		"  mappings: 'AAAA,CAAA;;AAKO;AACA;AACA;AACA;AACA;AACA',\n" +
		"});\n\n" +
		"const idToModuleMap = new Map();\n" +
		"idToModuleMap.set(modPath, { id: modPath, file: modPath, url: modUrl, meta: { code: ssrCode, sourceMap } });\n" +
		"const execInfo = new Map();\n" +
		"execInfo.set(modPath, { startOffset: codeDef.length });\n\n" +
		"globalThis.__vitest_worker__ = {\n" +
		"  evaluatedModules: {\n" +
		"    idToModuleMap,\n" +
		"    getModuleById: (id) => idToModuleMap.get(id),\n" +
		"    getModuleByUrl: (u) => (u === modUrl ? idToModuleMap.get(modPath) : undefined),\n" +
		"    fileToModulesMap: new Map([[modPath, new Set([idToModuleMap.get(modPath)])]]),\n" +
		"  },\n" +
		"  moduleExecutionInfo: execInfo,\n" +
		"};\n\n" +
		"const wrapped = codeDef + ssrCode + '\\n}}';\n" +
		"const fn = vm.runInThisContext(wrapped, {\n" +
		"  filename: modUrl,\n" +
		"  lineOffset: 0,\n" +
		"  columnOffset: -codeDef.length,\n" +
		"});\n" +
		"const exportsObj = {};\n" +
		"await fn(exportsObj, (name, getter) => Object.defineProperty(exportsObj, name, { enumerable: true, get: getter }));\n" +
		"if (exportsObj.usedFn({ val: 41 }) !== 42) process.exit(2);\n\n" +
		"// Simulate vi.resetModules() clearing evaluatedModules BEFORE exit flush!\n" +
		"idToModuleMap.clear();\n",
	}, alloc)
	defer delete(harness, alloc)

	harness_path, _ := _join_path_alloc(root, "run_v5_harness.mjs", alloc)
	defer delete(harness_path, alloc)
	testing.expect(t, os.write_entire_file(harness_path, harness) == nil, "write harness")

	import_arg := fmt.aprintf("--import=file://%s", wf.setup_path, allocator = alloc)
	defer delete(import_arg, alloc)
	argv := [3]string{"node", import_arg, harness_path}
	pr := test_core.run_command_with_pgid_timeout(test_core.Proc_Options{
		argv        = argv[:],
		working_dir = root,
		timeout_ms  = 5000,
	}, alloc)
	if pr.err == .Executable_Not_Found {
		return
	}
	testing.expect_value(t, pr.err, test_core.Proc_Error.None)
	testing.expect_value(t, pr.exit_code, 0)

	rep, cerr := parse_v8_coverage_dir(run_dir, root, alloc)
	defer coverage_report_destroy(&rep)
	testing.expect_value(t, cerr, Coverage_Error.None)

	saw_box := false
	for f in rep.files {
		if f.rel_path == "src/box.ts" {
			saw_box = true
			testing.expect_value(t, f.stmts_total, u32(2))
			testing.expect_value(t, f.stmts_hit, u32(1))
			testing.expect_value(t, f.funcs_total, u32(2))
			testing.expect_value(t, f.funcs_hit, u32(1))
			testing.expect_value(t, len(f.uncovered_lines), 1)
			if len(f.uncovered_lines) == 1 {
				testing.expect_value(t, f.uncovered_lines[0], Line_Range{start = 10, end = 10})
			}
			testing.expect_value(t, len(f.uncovered_funcs), 1)
			if len(f.uncovered_funcs) == 1 {
				testing.expect_value(t, f.uncovered_funcs[0].name, "unusedFn")
				testing.expect_value(t, f.uncovered_funcs[0].line, u32(9))
			}
		}
	}
	testing.expect(t, saw_box, "live setup-cov.mjs captured src/box.ts out-of-band sourcemap")
}

// Regression test for Vite root-relative (`/src/lib/util.ts`) & project-root-relative (`src/lib/util.ts`)
// sourcemap `sources` entries resolving to the real workspace file instead of `src/lib/src/lib/util.ts`.
@(test)
test_vitest5_vite8_sourcemap_root_relative_source_fallback :: proc(t: ^testing.T) {
	alloc := context.allocator
	root, ok := _make_temp_cov_dir("mimir-tcov-rootrel", alloc)
	testing.expect(t, ok, "create temp root")
	if !ok {
		return
	}
	defer {
		_ = os.remove_all(root)
		delete(root, alloc)
	}

	lib_dir, _ := _join_path_alloc(root, "src/lib", alloc)
	defer delete(lib_dir, alloc)
	_ = os.make_directory_all(lib_dir)

	orig_ts := "export function inc(x: number): number {\n  return x + 1;\n}\nexport function dec(x: number): number {\n  return x - 1;\n}\n"
	util_path, _ := _join_path_alloc(lib_dir, "util.ts", alloc)
	defer delete(util_path, alloc)
	testing.expect(t, os.write_entire_file(util_path, orig_ts) == nil, "write util.ts")

	gen_js := "function inc(x) {\n  return x + 1;\n}\nfunction dec(x) {\n  return x - 1;\n}\n"
	dec_s := strings.index(gen_js, "function dec")
	dec_e := len(gen_js) - 1

	for sm_src in ([?]string{"/src/lib/util.ts", "src/lib/util.ts"}) {
		sm_json := fmt.aprintf(
			`{{"version":3,"sources":[%q],"names":[],"mappings":"AAAO;AACA;AACA;AACA;AACA;AACA"}}`,
			sm_src,
			allocator = alloc,
		)
		defer delete(sm_json, alloc)

		v8_blob := fmt.aprintf(
			`{{"result":[{{"scriptId":"1","url":"file://%s","functions":[` +
			`{{"functionName":"","isBlockCoverage":true,"ranges":[{{"startOffset":0,"endOffset":%d,"count":1}}]}},` +
			`{{"functionName":"dec","isBlockCoverage":false,"ranges":[{{"startOffset":%d,"endOffset":%d,"count":0}}]}}` +
			`]}}]}}`,
			util_path, len(gen_js), dec_s, dec_e,
			allocator = alloc,
		)
		defer delete(v8_blob, alloc)

		trs := [1]V8_Transform_Record{{
			url      = util_path,
			file     = util_path,
			code     = gen_js,
			map_json = sm_json,
		}}
		blobs := [1]string{v8_blob}
		rep, cerr := parse_v8_coverage(blobs[:], V8_Parse_Options{
			project_root = root,
			transforms   = trs[:],
		}, alloc)
		defer coverage_report_destroy(&rep)
		testing.expect_value(t, cerr, Coverage_Error.None)
		testing.expect_value(t, len(rep.files), 1)
		if len(rep.files) == 1 {
			testing.expect_value(t, rep.files[0].rel_path, "src/lib/util.ts")
			testing.expect_value(t, rep.files[0].funcs_total, u32(2))
			testing.expect_value(t, rep.files[0].funcs_hit, u32(1))
			testing.expect_value(t, len(rep.files[0].uncovered_funcs), 1)
			if len(rep.files[0].uncovered_funcs) == 1 {
				testing.expect_value(t, rep.files[0].uncovered_funcs[0].name, "dec")
				testing.expect_value(t, rep.files[0].uncovered_funcs[0].line, u32(4))
			}
		}
	}
}

// Regression test for Lab 1 #8: V8 `source-map-cache` on Node `--experimental-transform-types`
// transformed TypeScript files (where V8 byte offsets index transformed JS with shifted lines
// and NO `sourcemaps.ndjson` sidecar exists).
@(test)
test_v8_source_map_cache_transformed_ts :: proc(t: ^testing.T) {
	alloc := context.allocator
	root, ok := _make_temp_cov_dir("mimir-tcov-v8-sm-cache", alloc)
	testing.expect(t, ok, "create temp root")
	if !ok {
		return
	}
	defer {
		_ = os.remove_all(root)
		delete(root, alloc)
	}

	src_dir, _ := _join_path_alloc(root, "src", alloc)
	defer delete(src_dir, alloc)
	_ = os.make_directory_all(src_dir)

	// Original TS file: lines 1-4 are a type alias & enum; `usedFn` is on line 6; `unusedFn` is on line 10.
	orig_ts := strings.join({
		"export type Kind = 'a' | 'b';",                     // L1 (orig 0)
		"export enum Level {",                               // L2 (orig 1)
		"  Low = 1,",                                        // L3 (orig 2)
		"  High = 2,",                                       // L4 (orig 3)
		"}",                                                 // L5 (orig 4)
		"export function usedFn(x: number): number {",       // L6 (orig 5)
		"  return x + Level.High;",                          // L7 (orig 6)
		"}",                                                 // L8 (orig 7)
		"",                                                  // L9 (orig 8)
		"export function unusedFn(x: number): number {",     // L10 (orig 9)
		"  return x - Level.Low;",                           // L11 (orig 10)
		"}",                                                 // L12 (orig 11)
	}, "\n", alloc)
	defer delete(orig_ts, alloc)

	ts_path, _ := _join_path_alloc(src_dir, "shifted.ts", alloc)
	defer delete(ts_path, alloc)
	testing.expect(t, os.write_entire_file(ts_path, orig_ts) == nil, "write shifted.ts")

	// Simulate Node `--experimental-transform-types` generated JS layout:
	//   gen L1 (len 40): /* enum IIFE header */     -> orig L2 (0-based 1)
	//   gen L2 (len 36):   Level[Level.Low=1]="Low" -> orig L3 (0-based 2)
	//   gen L3 (len 38):   Level[Level.High=2]=...  -> orig L4 (0-based 3)
	//   gen L4 (len 20): }(Level || {});            -> orig L5 (0-based 4)
	//   gen L5 (len 26): export function usedFn(x){ -> orig L6 (0-based 5)
	//   gen L6 (len 24):   return x + Level.High;   -> orig L7 (0-based 6)
	//   gen L7 (len 1):  }                          -> orig L8 (0-based 7)
	//   gen L8 (len 28): export function unusedFn(){ -> orig L10 (0-based 9)
	//   gen L9 (len 23):   return x - Level.Low;    -> orig L11 (0-based 10)
	//   gen L10 (len 1): }                          -> orig L12 (0-based 11)
	line_lens := [?]u32{40, 36, 38, 20, 26, 24, 1, 28, 23, 1}
	tbl, tok := build_utf16_line_table_from_line_lengths(line_lens[:], alloc)
	testing.expect(t, tok)
	defer utf16_line_table_destroy(&tbl)
	testing.expect_value(t, len(tbl.line_u16_starts), len(line_lens))
	testing.expect_value(t, tbl.line_u16_starts[0], u32(0))
	testing.expect_value(t, tbl.line_u16_starts[1], u32(41))
	testing.expect_value(t, tbl.line_u16_starts[4], u32(41 + 37 + 39 + 21))

	unused_s := tbl.line_u16_starts[7] // gen L8 start
	unused_e := tbl.total_u16_len      // gen L10 end

	// VLQ mappings:
	// gen L1 -> orig L2 (delta +1: AACA)
	// gen L2 -> orig L3 (delta +1: AACA)
	// gen L3 -> orig L4 (delta +1: AACA)
	// gen L4 -> orig L5 (delta +1: AACA)
	// gen L5 -> orig L6 (delta +1: AACA)
	// gen L6 -> orig L7 (delta +1: AACA)
	// gen L7 -> orig L8 (delta +1: AACA)
	// gen L8 -> orig L10 (delta +2: AAEA)
	// gen L9 -> orig L11 (delta +1: AACA)
	// gen L10 -> orig L12 (delta +1: AACA)
	file_url := fmt.aprintf("file://%s", ts_path, allocator = alloc)
	defer delete(file_url, alloc)

	v8_blob := fmt.aprintf(
		`{{"result":[{{"scriptId":"1","url":%q,"functions":[` +
		`{{"functionName":"","isBlockCoverage":true,"ranges":[{{"startOffset":0,"endOffset":%d,"count":1}}]}},` +
		`{{"functionName":"usedFn","isBlockCoverage":true,"ranges":[{{"startOffset":%d,"endOffset":%d,"count":3}}]}},` +
		`{{"functionName":"unusedFn","isBlockCoverage":false,"ranges":[{{"startOffset":%d,"endOffset":%d,"count":0}}]}}` +
		`]}}],"source-map-cache":{{%q:{{"lineLengths":[40,36,38,20,26,24,1,28,23,1],"data":{{"version":3,"sources":[%q],"names":[],"mappings":"AACA;AACA;AACA;AACA;AACA;AACA;AACA;AAEA;AACA;AACA","sourceRoot":""}},"url":null}}}}}}`,
		file_url, tbl.total_u16_len,
		tbl.line_u16_starts[4], tbl.line_u16_starts[7] - 1,
		unused_s, unused_e,
		file_url, file_url,
		allocator = alloc,
	)
	defer delete(v8_blob, alloc)

	blobs := [1]string{v8_blob}
	rep, cerr := parse_v8_coverage(blobs[:], V8_Parse_Options{project_root = root}, alloc)
	defer coverage_report_destroy(&rep)
	testing.expect_value(t, cerr, Coverage_Error.None)
	testing.expect_value(t, len(rep.files), 1)
	if len(rep.files) == 1 {
		f := rep.files[0]
		testing.expect_value(t, f.rel_path, "src/shifted.ts")
		testing.expect_value(t, f.funcs_total, u32(2))
		testing.expect_value(t, f.funcs_hit, u32(1))
		testing.expect_value(t, len(f.uncovered_funcs), 1)
		if len(f.uncovered_funcs) == 1 {
			testing.expect_value(t, f.uncovered_funcs[0].name, "unusedFn")
			testing.expect_value(t, f.uncovered_funcs[0].line, u32(10))
		}
	}
}

@(test)
test_polyglot_wrapper_fs_allow_shared_v8_out_and_merge_reports :: proc(t: ^testing.T) {
	alloc := context.allocator
	root, ok := _make_temp_cov_dir("mimir-cov-polyglot-wrap", alloc)
	testing.expect(t, ok, "create root")
	if !ok {
		return
	}
	defer {
		_ = os.remove_all(root)
		delete(root, alloc)
	}

	pkg_root, _ := _join_path_alloc(root, "apps/desktop/frontend", alloc)
	defer delete(pkg_root, alloc)
	_ = os.make_directory_all(pkg_root)

	pkg_run_dir, _ := _join_path_alloc(root, ".mimir/cache/test/run-1/pkg-0", alloc)
	defer delete(pkg_run_dir, alloc)
	v8_out_dir, _ := _join_path_alloc(root, ".mimir/cache/test/run-1/v8-out", alloc)
	defer delete(v8_out_dir, alloc)

	wf, gok := generate_mimir_v8_wrapper(Wrapper_Config{
		project_root   = pkg_root,
		workspace_root = root,
		run_dir        = pkg_run_dir,
		v8_out_dir     = v8_out_dir,
	}, alloc)
	testing.expect(t, gok, "generate polyglot wrapper")
	defer wrapper_files_destroy(&wf)

	testing.expect(t, strings.has_prefix(wf.config_path, pkg_run_dir), "vitest.cov.mjs in pkg-0")
	testing.expect(t, strings.has_prefix(wf.setup_path, pkg_run_dir), "setup-cov.mjs in pkg-0")
	testing.expect(t, strings.has_prefix(wf.sourcemaps_path, v8_out_dir), "sourcemaps directed to shared v8-out")
	testing.expect(t, os.is_directory(v8_out_dir), "shared v8-out dir created")

	cfg_bytes, r1 := os.read_entire_file(wf.config_path, alloc)
	testing.expect(t, r1 == nil, "read vitest.cov.mjs")
	if r1 == nil {
		defer delete(cfg_bytes, alloc)
		cfg_s := string(cfg_bytes)
		testing.expect(t, strings.contains(cfg_s, "const projectRoot ="), "has projectRoot")
		testing.expect(t, strings.contains(cfg_s, "apps/desktop/frontend"), "projectRoot is pkg_root")
		testing.expect(t, strings.contains(cfg_s, "const workspaceRoot ="), "has workspaceRoot")
		testing.expect(t, strings.contains(cfg_s, "patchServerConfig"), "patches server.fs.allow")
		testing.expect(t, strings.contains(cfg_s, "[projectRoot, workspaceRoot, path.dirname(setupFile)]"), "exact server.fs.allow scope")
	}

	setup_bytes, r2 := os.read_entire_file(wf.setup_path, alloc)
	testing.expect(t, r2 == nil, "read setup-cov.mjs")
	if r2 == nil {
		defer delete(setup_bytes, alloc)
		testing.expect(t, strings.contains(string(setup_bytes), "v8-out"), "setup-cov.mjs writes snapshots into v8-out")
	}

	// Verify `merge_coverage_reports` combines disjoint & overlapping files cleanly!
	shared_path, _ := _join_path_alloc(root, "packages/shared/u.ts", alloc)
	defer delete(shared_path, alloc)
	desk_a_path, _ := _join_path_alloc(root, "apps/desktop/frontend/src/a.ts", alloc)
	defer delete(desk_a_path, alloc)
	web_b_path, _ := _join_path_alloc(root, "apps/web/src/b.ts", alloc)
	defer delete(web_b_path, alloc)

	ist1 := fmt.aprintf(
		`{{%q:{{"path":%q,"statementMap":{{"0":{{"start":{{"line":1,"column":0}},"end":{{"line":1,"column":10}}}},"1":{{"start":{{"line":2,"column":0}},"end":{{"line":2,"column":10}}}}}},"fnMap":{{"0":{{"name":"f1","decl":{{"start":{{"line":1,"column":0}},"end":{{"line":1,"column":5}}}},"loc":{{"start":{{"line":1,"column":0}},"end":{{"line":1,"column":10}}}},"line":1}},"1":{{"name":"f2","decl":{{"start":{{"line":2,"column":0}},"end":{{"line":2,"column":5}}}},"loc":{{"start":{{"line":2,"column":0}},"end":{{"line":2,"column":10}}}},"line":2}}}},"branchMap":{{}},"s":{{"0":1,"1":0}},"f":{{"0":1,"1":0}},"b":{{}}}},%q:{{"path":%q,"statementMap":{{"0":{{"start":{{"line":1,"column":0}},"end":{{"line":1,"column":10}}}}}},"fnMap":{{}},"branchMap":{{}},"s":{{"0":1}},"f":{{}},"b":{{}}}}}}`,
		shared_path, shared_path,
		desk_a_path, desk_a_path,
		allocator = alloc,
	)
	defer delete(ist1, alloc)

	ist2 := fmt.aprintf(
		`{{%q:{{"path":%q,"statementMap":{{"0":{{"start":{{"line":1,"column":0}},"end":{{"line":1,"column":10}}}},"1":{{"start":{{"line":2,"column":0}},"end":{{"line":2,"column":10}}}}}},"fnMap":{{"0":{{"name":"f1","decl":{{"start":{{"line":1,"column":0}},"end":{{"line":1,"column":5}}}},"loc":{{"start":{{"line":1,"column":0}},"end":{{"line":1,"column":10}}}},"line":1}},"1":{{"name":"f2","decl":{{"start":{{"line":2,"column":0}},"end":{{"line":2,"column":5}}}},"loc":{{"start":{{"line":2,"column":0}},"end":{{"line":2,"column":10}}}},"line":2}}}},"branchMap":{{}},"s":{{"0":0,"1":1}},"f":{{"0":0,"1":1}},"b":{{}}}},%q:{{"path":%q,"statementMap":{{"0":{{"start":{{"line":1,"column":0}},"end":{{"line":1,"column":10}}}}}},"fnMap":{{}},"branchMap":{{}},"s":{{"0":0}},"f":{{}},"b":{{}}}}}}`,
		shared_path, shared_path,
		web_b_path, web_b_path,
		allocator = alloc,
	)
	defer delete(ist2, alloc)

	rep1, e1 := parse_istanbul_coverage(ist1, root, .Vitest_V8, alloc)
	testing.expect_value(t, e1, Coverage_Error.None)
	defer coverage_report_destroy(&rep1)

	rep2, e2 := parse_istanbul_coverage(ist2, root, .Vitest_V8, alloc)
	testing.expect_value(t, e2, Coverage_Error.None)
	defer coverage_report_destroy(&rep2)

	reps := [2]Coverage_Report{rep1, rep2}
	merged, me := merge_coverage_reports(reps[:], root, .Vitest_V8, alloc)
	testing.expect_value(t, me, Coverage_Error.None)
	defer coverage_report_destroy(&merged)

	testing.expect_value(t, len(merged.files), 3)
	testing.expect_value(t, merged.totals.files_total, 3)
	// `apps/web/src/b.ts` is 0% (sorted first), `apps/desktop/frontend/src/a.ts` is 100%, `packages/shared/u.ts` merged to 100% (L1 from rep1 + L2 from rep2)!
	if len(merged.files) == 3 {
		testing.expect_value(t, merged.files[0].rel_path, "apps/web/src/b.ts")
		testing.expect_value(t, merged.files[0].lines_hit, u32(0))
		for fc in merged.files {
			if fc.rel_path == "packages/shared/u.ts" {
				testing.expect_value(t, fc.lines_hit, u32(2))
				testing.expect_value(t, fc.lines_total, u32(2))
				testing.expect_value(t, len(fc.uncovered_lines), 0)
				testing.expect_value(t, len(fc.uncovered_funcs), 0)
			}
		}
	}
}
