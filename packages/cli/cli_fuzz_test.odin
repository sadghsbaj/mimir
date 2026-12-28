package mimir_cli

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import "mimir:arena"
import "mimir:source"
import sp "mimir:span"
import json "../json"

// =============================================================================
// Isolated CLI Test Helpers for `mimir test fuzz` Hardening Track H3
// =============================================================================

@(private = "file")
_fuzz_cli_make_ws :: proc(t: ^testing.T, tag: string) -> string {
	ns := time.to_unix_nanoseconds(time.now())
	pid := os.get_pid()
	dir := fmt.aprintf("/tmp/mimir-cli-fuzz-h3-%s-%d-%d", tag, pid, ns, allocator = context.allocator)
	err := os.make_directory_all(dir)
	testing.expect_value(t, err, nil)
	return dir
}

@(private = "file")
_fuzz_cli_cleanup_ws :: proc(dir: string) {
	if len(dir) == 0 {
		return
	}
	_ = os.remove_all(dir)
	delete(dir, context.allocator)
}

@(private = "file")
_fuzz_cli_write_file :: proc(t: ^testing.T, root, rel, content: string) -> string {
	full, jerr := os.join_path({root, rel}, context.allocator)
	testing.expect_value(t, jerr, nil)
	parent, _ := os.split_path(full)
	if len(parent) > 0 {
		_ = os.make_directory_all(parent)
	}
	werr := os.write_entire_file(full, content)
	testing.expect_value(t, werr, nil)
	return full
}

@(private = "file")
_run_fuzz_cli :: proc(
	cwd: string,
	args: []string,
) -> (
	code: Exit_Code,
	stdout_str: string,
	stderr_str: string,
) {
	out_sb: strings.Builder
	strings.builder_init(&out_sb, context.allocator)
	err_sb: strings.Builder
	strings.builder_init(&err_sb, context.allocator)

	io_ctx := Run_IO{
		stdout = strings.to_writer(&out_sb),
		stderr = strings.to_writer(&err_sb),
		cwd    = cwd,
	}
	code = _cmd_test_fuzz(args, io_ctx, context.allocator)
	stdout_str = strings.clone(strings.to_string(out_sb), context.allocator)
	stderr_str = strings.clone(strings.to_string(err_sb), context.allocator)
	strings.builder_destroy(&out_sb)
	strings.builder_destroy(&err_sb)
	return code, stdout_str, stderr_str
}

@(private = "file")
_fuzz_cli_expect_strict_jsonl :: proc(t: ^testing.T, jsonl: string) -> int {
	a: arena.Arena
	aerr := arena.init(&a, {mode = .Growing_VM, reserve_size = 256 * mem.Kilobyte})
	testing.expect_value(t, aerr, nil)
	defer arena.destroy(&a)

	lines := 0
	rem := jsonl
	for len(rem) > 0 {
		line := rem
		if nl := strings.index_byte(rem, '\n'); nl >= 0 {
			line = rem[:nl]
			rem = rem[nl + 1:]
		} else {
			rem = ""
		}
		if len(line) == 0 {
			continue
		}
		arena.reset(&a)
		sf, sferr := source.from_string(sp.SOURCE_ID_FIRST, "fuzz.jsonl", line, {})
		testing.expect_value(t, sferr, nil)
		pres := json.parse(&a, &sf, nil, json.JSON_OPTIONS_STRICT)
		testing.expectf(t, !pres.has_errors && pres.doc != nil && pres.doc.has_root, "invalid strict JSONL line: %q", line)
		lines += 1
	}
	return lines
}

// =============================================================================
// H3 CLI Test 1: --allow-throws Validation & End-to-End `error` Policy
// =============================================================================

@(test)
test_cli_fuzz_allow_throws_validation_and_error_policy :: proc(t: ^testing.T) {
	root := _fuzz_cli_make_ws(t, "allow")
	defer _fuzz_cli_cleanup_ws(root)

	// Invalid `--allow-throws` values MUST fail fast with Usage_Or_Config (exit 2).
	invalid_policies := [6]string{",", "Foo,", ",Bar", "123Bad", "bad-name", "Foo Bar"}
	for bad in invalid_policies {
		code, out, err_s := _run_fuzz_cli(root, {"--allow-throws", bad})
		defer delete(out, context.allocator)
		defer delete(err_s, context.allocator)
		testing.expectf(t, code == .Usage_Or_Config, "expected exit 2 for invalid --allow-throws %q, got %v", bad, code)
		testing.expect(t, strings.contains(err_s, "--allow-throws"), "expected diagnostic message mentioning --allow-throws")
	}

	fp := _fuzz_cli_write_file(t, root, "src/err.ts", `
export function onlyErrors(x: number): number {
	if (x === 0) throw new RangeError("zero");
	throw new Error("expected error");
}
export function throwsPlain(x: number): number {
	void x;
	throw { code: 400 };
}
`)
	defer delete(fp, context.allocator)

	// `--allow-throws error` passes on Error/RangeError instances.
	c1, o1, e1 := _run_fuzz_cli(root, {"src/err.ts#onlyErrors", "--runs", "64", "--seed", "1", "--allow-throws", "error", "--json"})
	defer delete(o1, context.allocator)
	defer delete(e1, context.allocator)
	testing.expectf(t, c1 == .Ok, "expected exit 0 for --allow-throws error on Error instances, got %v (out=%q err=%q)", c1, o1, e1)
	_ = _fuzz_cli_expect_strict_jsonl(t, o1)

	// `--allow-throws error` catches non-Error plain object throws and previews JSON `{"code":400}`!
	c2, o2, e2 := _run_fuzz_cli(root, {"src/err.ts#throwsPlain", "--runs", "32", "--seed", "1", "--allow-throws", "error", "--no-shrink", "--json"})
	defer delete(o2, context.allocator)
	defer delete(e2, context.allocator)
	testing.expect_value(t, c2, Exit_Code.Diag_Error)
	_ = _fuzz_cli_expect_strict_jsonl(t, o2)
	testing.expect(t, strings.contains(o2, `\"code\":400`), "expected JSON preview of plain thrown object in JSONL")
}

// =============================================================================
// H3 CLI Test 2: Missing Target X19100 JSONL & Missing/Unreadable --repro Exit Codes
// =============================================================================

@(test)
test_cli_fuzz_missing_target_x19100_and_repro_exit_codes :: proc(t: ^testing.T) {
	root := _fuzz_cli_make_ws(t, "missing")
	defer _fuzz_cli_cleanup_ws(root)

	// 1. Missing target file emits strict JSONL X19100 on stdout (NOT plain stderr invalid specifier!) and exits 2.
	c1, o1, e1 := _run_fuzz_cli(root, {"src/nonexistent.ts#fn", "--json"})
	defer delete(o1, context.allocator)
	defer delete(e1, context.allocator)
	testing.expect_value(t, c1, Exit_Code.Usage_Or_Config)
	testing.expect_value(t, e1, "")
	n1 := _fuzz_cli_expect_strict_jsonl(t, o1)
	testing.expect(t, n1 >= 2, "expected fuzz_summary + mimir:diag X19100 JSONL lines")
	testing.expect(t, strings.contains(o1, `"c":"X19100"`), "expected X19100 diagnostic code in JSONL")
	testing.expect(t, strings.contains(o1, "nonexistent.ts"), "expected target path in X19100 JSONL")

	// 2. Missing `--repro` file returns Usage_Or_Config (exit 2, NOT exit 1!) with strict JSONL X19100.
	c2, o2, e2 := _run_fuzz_cli(root, {"--repro", "missing-crash.json", "--json"})
	defer delete(o2, context.allocator)
	defer delete(e2, context.allocator)
	testing.expect_value(t, c2, Exit_Code.Usage_Or_Config)
	testing.expect_value(t, e2, "")
	_ = _fuzz_cli_expect_strict_jsonl(t, o2)
	testing.expect(t, strings.contains(o2, `"c":"X19100"`), "expected X19100 on missing --repro file")

	// 3. `--repro` pointing at a directory returns IO_Error (exit 3, NOT exit 1!) with strict JSONL X19109.
	c3, o3, e3 := _run_fuzz_cli(root, {"--repro", root, "--json"})
	defer delete(o3, context.allocator)
	defer delete(e3, context.allocator)
	testing.expect_value(t, c3, Exit_Code.IO_Error)
	testing.expect_value(t, e3, "")
	_ = _fuzz_cli_expect_strict_jsonl(t, o3)
	testing.expect(t, strings.contains(o3, `"c":"X19109"`), "expected X19109 on non-file --repro path")
}

// =============================================================================
// H3 CLI Test 3: --time Without --runs Defaults to Time-Boxed Unlimited (runs = 0)
// =============================================================================

@(test)
test_cli_fuzz_time_without_runs_is_timeboxed :: proc(t: ^testing.T) {
	root := _fuzz_cli_make_ws(t, "timebox")
	defer _fuzz_cli_cleanup_ws(root)

	fp := _fuzz_cli_write_file(t, root, "src/fast.ts", `
export function fastClean(n: number): number {
	return (n | 0) + 1;
}
`)
	defer delete(fp, context.allocator)

	// Passing `--time 350ms` WITHOUT `--runs` must NOT stop early at default_runs=5000!
	start := time.tick_now()
	c, o, e := _run_fuzz_cli(root, {"src/fast.ts#fastClean", "--time", "350ms", "--seed", "123", "--json"})
	wall_ms := i64(time.tick_since(start) / time.Millisecond)
	defer delete(o, context.allocator)
	defer delete(e, context.allocator)

	testing.expectf(t, c == .Ok, "expected exit 0, got %v (out=%q err=%q)", c, o, e)
	testing.expect_value(t, e, "")
	_ = _fuzz_cli_expect_strict_jsonl(t, o)
	testing.expectf(t, wall_ms >= 300, "time-boxed --time 350ms must run full time budget instead of stopping at 5000 runs (wall_ms=%d out=%q)", wall_ms, o)
	testing.expect(t, !strings.contains(o, `"runs":5000,`), "must not artificially cap at default_runs=5000 when --time is passed without --runs")
}

// =============================================================================
// H3 CLI Test 4: --regression Confinement, Corrupt JSONL Continuation, Empty & Loader Checks
// =============================================================================

@(test)
test_cli_fuzz_regression_empty_loader_corrupt_and_escape_jsonl :: proc(t: ^testing.T) {
	root := _fuzz_cli_make_ws(t, "regression")
	defer _fuzz_cli_cleanup_ws(root)

	// Put an unrun *.fuzz.ts file in workspace to prove empty --regression doesn't list it as runs=0!
	f_unused := _fuzz_cli_write_file(t, root, "src/unused.fuzz.ts", `
export function fuzzUnused(x: number): number { return x; }
`)
	defer delete(f_unused, context.allocator)

	// 1. Empty `--regression --seed 4242 --json` -> exit 0, preserves seed, 0 fuzz_target lines!
	c_empty, o_empty, e_empty := _run_fuzz_cli(root, {"--regression", "--seed", "4242", "--json"})
	defer delete(o_empty, context.allocator)
	defer delete(e_empty, context.allocator)
	testing.expect_value(t, c_empty, Exit_Code.Ok)
	testing.expect_value(t, e_empty, "")
	n_empty := _fuzz_cli_expect_strict_jsonl(t, o_empty)
	testing.expect_value(t, n_empty, 1)
	testing.expect(t, strings.contains(o_empty, `"seed":4242`), "empty --regression must preserve explicit --seed")
	testing.expect(t, !strings.contains(o_empty, `"type":"fuzz_target"`), "empty --regression must NOT list unrun *.fuzz.* files")

	// 2. Empty `--regression --loader tsx --json` -> exit 2 with X19102 JSONL!
	c_ld, o_ld, e_ld := _run_fuzz_cli(root, {"--regression", "--loader", "tsx", "--json"})
	defer delete(o_ld, context.allocator)
	defer delete(e_ld, context.allocator)
	testing.expect_value(t, c_ld, Exit_Code.Usage_Or_Config)
	testing.expect_value(t, e_ld, "")
	_ = _fuzz_cli_expect_strict_jsonl(t, o_ld)
	testing.expect(t, strings.contains(o_ld, `"c":"X19102"`), "expected X19102 on unsupported loader in --regression")

	// 3. Persist one real crash + drop corrupt JSON + drop workspace-escaping crash -> strict JSONL,
	//    reports BOTH X19107 diagnostics AND still replays the valid crash!
	f_bug := _fuzz_cli_write_file(t, root, "src/bug.ts", `
export function failNeg(n: number): number {
	if (n < 0) throw new Error("neg");
	return n;
}
`)
	defer delete(f_bug, context.allocator)

	c_seed, o_seed, e_seed := _run_fuzz_cli(root, {"src/bug.ts#failNeg", "--runs", "200", "--seed", "9", "--allow-throws", "none", "--json"})
	defer delete(o_seed, context.allocator)
	defer delete(e_seed, context.allocator)
	testing.expect_value(t, c_seed, Exit_Code.Diag_Error)

	f_corrupt := _fuzz_cli_write_file(t, root, ".mimir/cache/fuzz/crashes/00_bad/corrupt.json", "{invalid-json")
	defer delete(f_corrupt, context.allocator)
	f_escape := _fuzz_cli_write_file(t, root, ".mimir/cache/fuzz/crashes/01_esc/escape.json", `{
	"version": 1,
	"target": "../../outside.ts#fn",
	"file": "../../outside.ts",
	"export": "fn",
	"oracle": "threw_error",
	"wire_base64": "AAA="
}`)
	defer delete(f_escape, context.allocator)

	c_reg, o_reg, e_reg := _run_fuzz_cli(root, {"--regression", "--allow-throws", "none", "--json"})
	defer delete(o_reg, context.allocator)
	defer delete(e_reg, context.allocator)
	testing.expect_value(t, c_reg, Exit_Code.Diag_Error)
	testing.expect_value(t, e_reg, "")
	_ = _fuzz_cli_expect_strict_jsonl(t, o_reg)
	testing.expect(t, strings.contains(o_reg, `"c":"X19107"`), "expected X19107 JSONL for corrupt & escaping crashes")
	testing.expect(t, strings.contains(o_reg, `"type":"fuzz_finding"`), "expected valid crash to still replay after corrupt/escape crashes")
	testing.expect(t, strings.contains(o_reg, `"c":"X19104"`), "expected X19104 finding diagnostic")
	testing.expect(t, !strings.contains(o_reg, `"f":""`), "diagnostics must populate non-empty 'f' file field")
}

@(test)
test_w3_fuzz_cli_flags_override_jsdoc :: proc(t: ^testing.T) {
	root, terr := os.make_directory_temp("", "mimir-cli-fuzz-w3-*", context.allocator)
	testing.expect_value(t, terr, nil)
	if terr != nil {
		return
	}
	defer {
		_ = os.remove_all(root)
		delete(root, context.allocator)
	}

	f_src := _fuzz_cli_write_file(t, root, "src/jsdoc_ov.ts", `
/**
 * @mimir-fuzz runs=5000 allowThrows=none
 */
export function alwaysErr(x: number): number {
	throw new Error("boom_" + x);
}
`)
	defer delete(f_src, context.allocator)

	// Explicit CLI `--runs 6 --allow-throws all` MUST take precedence over JSDoc `@mimir-fuzz`!
	code, out, err_out := _run_fuzz_cli(root, {"src/jsdoc_ov.ts#alwaysErr", "--runs", "6", "--allow-throws", "all", "--seed", "1", "--json"})
	defer delete(out, context.allocator)
	defer delete(err_out, context.allocator)
	testing.expect_value(t, code, Exit_Code.Ok)
	testing.expect_value(t, err_out, "")
	_ = _fuzz_cli_expect_strict_jsonl(t, out)
	testing.expect(t, strings.contains(out, `,"runs":6,`), "CLI --runs must override JSDoc runs=5000")
}

@(test)
test_polyglot_root_cli_fuzz_auto_discover_and_alias :: proc(t: ^testing.T) {
	alloc := context.allocator
	root, terr := os.make_directory_temp("", "mimir-cli-fuzz-polyglot-*", alloc)
	testing.expect_value(t, terr, nil)
	if terr != nil {
		return
	}
	defer {
		_ = os.remove_all(root)
		delete(root, alloc)
	}

	// Polyglot root `mimir.toml` restricting `[workspace]` to `apps/desktop/frontend/**` and ignoring `crates/**`.
	f_toml := _fuzz_cli_write_file(t, root, "mimir.toml",
		"[workspace]\n" +
		"include = [\"apps/desktop/frontend/**\"]\n" +
		"ignore = [\".git/**\", \"node_modules/**\", \".mimir/**\", \"crates/**\"]\n" +
		"respect_gitignore = true\n" +
		"threads = 1\n",
	)
	defer delete(f_toml, alloc)

	f_bad := _fuzz_cli_write_file(t, root, "crates/rust_pkg/ignored.prop.ts", "export function propIgnored() { throw new Error('must not run'); }\n")
	defer delete(f_bad, alloc)

	f_pkg := _fuzz_cli_write_file(t, root, "apps/desktop/frontend/package.json", `{"name":"frontend","type":"module"}` + "\n")
	defer delete(f_pkg, alloc)
	f_ts := _fuzz_cli_write_file(t, root, "apps/desktop/frontend/tsconfig.json", `{"files":[],"references":[{"path":"./tsconfig.app.json"}]}` + "\n")
	defer delete(f_ts, alloc)
	f_ts_app := _fuzz_cli_write_file(t, root, "apps/desktop/frontend/tsconfig.app.json", `{
	"compilerOptions": {
		"strict": true,
		"paths": { "@/*": ["./src/*"] }
	},
	"include": ["src"]
}` + "\n")
	defer delete(f_ts_app, alloc)
	f_cwd := _fuzz_cli_write_file(t, root, "apps/desktop/frontend/pkg-cwd.txt", "ok-fe")
	defer delete(f_cwd, alloc)
	f_lib := _fuzz_cli_write_file(t, root, "apps/desktop/frontend/src/calc.ts", "export function doubleVal(n: number): number { return n * 2; }\n")
	defer delete(f_lib, alloc)
	f_prop := _fuzz_cli_write_file(t, root, "apps/desktop/frontend/src/calc.prop.ts",
		"import fs from \"node:fs\";\n" +
		"import { doubleVal } from \"@/calc\";\n" +
		"const tag = fs.readFileSync(\"pkg-cwd.txt\", \"utf8\").trim();\n" +
		"export function propDouble(n: number): void {\n" +
		"  if (tag !== \"ok-fe\") throw new Error(\"wrong cwd: \" + process.cwd());\n" +
		"  if (Number.isFinite(n) && doubleVal(n) !== n * 2) throw new Error(\"mismatch\");\n" +
		"}\n",
	)
	defer delete(f_prop, alloc)

	code, out, err_out := _run_fuzz_cli(root, {"--runs", "20", "--seed", "7", "--allow-throws", "none", "--json"})
	defer delete(out, alloc)
	defer delete(err_out, alloc)
	testing.expectf(t, code == .Ok, "polyglot CLI fuzz failed: code=%v stderr=%q stdout=%q", code, err_out, out)
	testing.expect_value(t, err_out, "")
	_ = _fuzz_cli_expect_strict_jsonl(t, out)
	testing.expect(t, strings.contains(out, `"export":"propDouble"`), "must discover and run frontend propDouble")
	testing.expect(t, !strings.contains(out, "propIgnored"), "must NOT discover ignored crates/ prop file")
}
