package test_coverage

import "core:fmt"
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
		testing.expect_value(t, fc.branches_total, u32(1))
		testing.expect_value(t, fc.branches_hit, u32(0))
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

	// B2 invariants: ZERO bare 'vite' imports, createRequire resolution via vitest/node -> vite,
	// loadConfigFromFile preserving root, inline test.projects patching, threshold clearing.
	testing.expect(t, !strings.contains(cfg_src, "from 'vite'"), "must NEVER bare-import vite")
	testing.expect(t, !strings.contains(cfg_src, `from "vite"`), "must NEVER bare-import vite")
	testing.expect(t, strings.contains(cfg_src, "projectReq.resolve('vitest/node')"), "resolves vitest/node from projectRoot")
	testing.expect(t, strings.contains(cfg_src, "vitestReq.resolve('vite')"), "resolves vite from vitest")
	testing.expect(t, strings.contains(cfg_src, "loadConfigFromFile"), "uses loadConfigFromFile")
	testing.expect(t, strings.contains(cfg_src, "baseConfig.root ?? projectRoot"), "preserves root")
	testing.expect(t, strings.contains(cfg_src, "next.projects"), "injects setupFile into inline test.projects")
	testing.expect(t, strings.contains(cfg_src, "delete testCfg.coverage.thresholds"), "clears coverage thresholds")

	// B1 invariants: enforce:'post', 34-char __mimir_cov_anchor__, ';' sourcemap shift, singleton inspector session.
	testing.expect(t, strings.contains(cfg_src, "enforce: 'post'"), "enforce post plugin")
	testing.expect(t, strings.contains(cfg_src, "function __mimir_cov_anchor__()"), "anchor injected")
	testing.expect(t, strings.contains(cfg_src, "';' + combinedMap.mappings"), "sourcemap shifted by ';'")
	testing.expect(t, strings.contains(setup_src, "globalThis.__mimirCovSession"), "per-worker singleton")
	testing.expect(t, strings.contains(setup_src, "Profiler.startPreciseCoverage"), "starts V8 precise coverage")
	testing.expect(t, strings.contains(setup_src, "Profiler.takePreciseCoverage"), "flushes V8 precise coverage")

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

	db_path, _ := _join_path_alloc(cache_dir, mimir_map.MAP_DB_FILENAME, alloc)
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

	wf, gen_ok := generate_mimir_v8_wrapper(Wrapper_Config{
		project_root = dir,
		run_dir      = dir,
	}, alloc)
	testing.expect(t, gen_ok, "generate setup-cov.mjs")
	defer wrapper_files_destroy(&wf)

	// Write a real ES module with a covered function `liveAdd` and an uncalled function `liveUnused`.
	mod_path, _ := _join_path_alloc(dir, "math_mod.mjs", alloc)
	defer delete(mod_path, alloc)
	mod_src := "export function liveAdd(a, b) {\n  return a + b;\n}\n\nexport function liveUnused(x) {\n  const y = x * 2;\n  return y + 1;\n}\n"
	_ = os.write_entire_file(mod_path, mod_src)

	entry_path, _ := _join_path_alloc(dir, "run.mjs", alloc)
	defer delete(entry_path, alloc)
	entry_src := "import { liveAdd } from './math_mod.mjs';\nif (liveAdd(2, 3) !== 5) process.exit(1);\n"
	_ = os.write_entire_file(entry_path, entry_src)

	// Run real Node with `--import <setup-cov.mjs>` so V8 Inspector captures real coverage into `v8-<pid>-<tid>.json`!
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

	rep, cov_err := parse_v8_coverage_dir(dir, dir, alloc)
	defer coverage_report_destroy(&rep)
	testing.expect_value(t, cov_err, Coverage_Error.None)
	testing.expect_value(t, rep.provider, Provider_Kind.Mimir_V8)

	found_mod := false
	for f in rep.files {
		if f.rel_path == "math_mod.mjs" {
			found_mod = true
			testing.expect(t, f.lines_hit > 0, "liveAdd lines covered")
			testing.expect(t, len(f.uncovered_lines) > 0, "liveUnused lines uncovered")
			testing.expect(t, len(f.uncovered_funcs) == 1, "exactly 1 uncovered function")
			if len(f.uncovered_funcs) == 1 {
				testing.expect_value(t, f.uncovered_funcs[0].name, "liveUnused")
				testing.expect_value(t, f.uncovered_funcs[0].line, u32(5))
			}
		}
	}
	testing.expect(t, found_mod, "real Node V8 inspector coverage captured and parsed math_mod.mjs")
}
