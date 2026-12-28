package mimir_cli

import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "mimir:arena"
import config "../config"

@(private = "file")
_Mutate_CLI_Capture :: struct {
	code:   Exit_Code,
	stdout: string,
	stderr: string,
	out_sb: strings.Builder,
	err_sb: strings.Builder,
}

@(private = "file", require_results)
_mutate_run_capture :: proc(
	args: []string,
	cwd: string,
	allocator: mem.Allocator,
) -> _Mutate_CLI_Capture {
	cap: _Mutate_CLI_Capture
	strings.builder_init(&cap.out_sb, allocator)
	strings.builder_init(&cap.err_sb, allocator)

	io_ctx := Run_IO{
		stdout = strings.to_writer(&cap.out_sb),
		stderr = strings.to_writer(&cap.err_sb),
		cwd    = cwd,
	}
	cap.code = run(args, io_ctx, allocator)
	cap.stdout = strings.to_string(cap.out_sb)
	cap.stderr = strings.to_string(cap.err_sb)
	return cap
}

@(private = "file")
_mutate_capture_destroy :: proc(cap: ^_Mutate_CLI_Capture) {
	strings.builder_destroy(&cap.out_sb)
	strings.builder_destroy(&cap.err_sb)
	cap^ = {}
}

@(private = "file")
_mutate_write_file :: proc(t: ^testing.T, dir: string, rel_parts: []string, content: string, alloc: mem.Allocator) {
	parts, p_err := make([]string, len(rel_parts) + 1, alloc)
	testing.expect_value(t, p_err, mem.Allocator_Error.None)
	defer delete(parts, alloc)
	parts[0] = dir
	for i in 0 ..< len(rel_parts) {
		parts[i + 1] = rel_parts[i]
	}
	full, j_err := os.join_path(parts, alloc)
	testing.expect_value(t, j_err, mem.Allocator_Error.None)
	defer delete(full, alloc)

	parent := os.dir(full)
	if len(parent) > 0 && !os.is_directory(parent) {
		testing.expect_value(t, os.make_directory_all(parent), nil)
	}
	testing.expect_value(t, os.write_entire_file(full, content), nil)
}

@(private = "file")
_mutate_run_git :: proc(t: ^testing.T, dir: string, cmd: []string, alloc: mem.Allocator) {
	st, out_b, err_b, err := os.process_exec(os.Process_Desc{
		working_dir = dir,
		command     = cmd,
	}, alloc)
	defer delete(out_b, alloc)
	defer delete(err_b, alloc)
	testing.expectf(t, err == nil && st.exited && st.exit_code == 0, "git command %v failed: err=%v stderr=%q", cmd, err, string(err_b))
}

@(test)
test_h1_mutate_cli_flags_min_score_jsonl_dot_target_and_runtime_error :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. T7 P1-6 & P1-9 CLI flag validation regressions:
	//    - `--dry-run` + `--min-score` rejected as mutually exclusive (exit 2)
	//    - `--mutators arithmetic,!arithmetic,!equality` rejected as empty resolved set (exit 2)
	{
		c1 := _mutate_run_capture({"test", "mutate", "--dry-run", "--min-score", "80"}, ".", alloc)
		defer _mutate_capture_destroy(&c1)
		testing.expect_value(t, c1.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c1.stderr, "--dry-run") && strings.contains(c1.stderr, "--min-score"))

		c2 := _mutate_run_capture({"test", "mutate", "--mutators", "arithmetic,!arithmetic,!equality"}, ".", alloc)
		defer _mutate_capture_destroy(&c2)
		testing.expect_value(t, c2.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c2.stderr, "empty mutator set"))
	}

	tmp_dir, tmp_err := os.make_directory_temp("", "mimir-cli-mutate-h1-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	// Put mutable code in `lib/math.mjs` (OUTSIDE default `src/**`!) to prove T7 P1-11 `mimir test mutate .`
	// walks `norm_root` directly instead of silently falling back to `src/**`!
	_mutate_write_file(
		t,
		tmp_dir,
		{"lib", "math.mjs"},
		"export function add(a, b) { return a + b; }\nexport function diff(a, b) { return a - b; }\n",
		alloc,
	)

	// Fake Vitest runner shim supporting normal kill/survive AND controlled `MIMIR_FORCE_RUNNER_CRASH=1`
	// (causing exit != 0 with no JSON report -> `.Runner_Error` -> `.Runtime_Error` mutant!).
	_mutate_write_file(
		t,
		tmp_dir,
		{"fake-vitest.mjs"},
		`import fs from 'node:fs';
import path from 'node:path';
import { pathToFileURL } from 'node:url';

const args = process.argv.slice(2);
let outFile = '';
let cfgFile = '';
for (let i = 0; i < args.length; i++) {
  if (args[i].startsWith('--outputFile=')) outFile = args[i].slice('--outputFile='.length);
  else if (args[i] === '--config' && i + 1 < args.length) cfgFile = args[++i];
}

const runDir = path.dirname(cfgFile);
const manifest = JSON.parse(fs.readFileSync(path.join(runDir, 'manifest.json'), 'utf8'));
const entry = manifest.files[0];
const mode = process.env.MIMIR_MUTATE_MODE || 'run';
const covDir = process.env.MIMIR_MUTATE_COV_DIR || path.join(runDir, 'cov');
const activeId = Number(process.env.MIMIR_ACTIVE_MUTANT || '0');

if (mode === 'run' && fs.existsSync(path.join(process.cwd(), 'crash-on-run.flag'))) {
  console.error('Simulated Vitest runner crash');
  process.exit(1);
}

const hits = new Set();
globalThis.__mm = (id) => {
  if (mode === 'dry-run') {
    hits.add(id);
    return false;
  }
  return id === activeId;
};

const mod = await import(pathToFileURL(entry.schemataPath).href + '?r=' + Math.random());
let failed = false;
let failMsg = '';
if (mod.add(2, 3) !== 5) {
  failed = true;
  failMsg = 'expected add(2, 3) === 5';
}
if (typeof mod.diff(4, 2) !== 'number') {
  failed = true;
  failMsg = 'expected diff number';
}

if (mode === 'dry-run') {
  fs.mkdirSync(covDir, { recursive: true });
  const rec = {
    type: 'test',
    file: path.join(process.cwd(), 'lib', 'math.test.mjs'),
    name: 'math',
    duration_ms: 5,
    ids: Array.from(hits),
  };
  fs.writeFileSync(path.join(covDir, 'cov-fake.ndjson'), JSON.stringify(rec) + '\n');
}

const report = {
  success: !failed,
  numTotalTests: 1,
  numPassedTests: failed ? 0 : 1,
  numFailedTests: failed ? 1 : 0,
  numPendingTests: 0,
  numTodoTests: 0,
  numTotalTestSuites: 1,
  numPassedTestSuites: failed ? 0 : 1,
  numFailedTestSuites: failed ? 1 : 0,
  testResults: [{
    name: path.join(process.cwd(), 'lib', 'math.test.mjs'),
    status: failed ? 'failed' : 'passed',
    assertionResults: [{
      ancestorTitles: ['math'],
      title: 'checks add and diff',
      status: failed ? 'failed' : 'passed',
      failureMessages: failed ? [failMsg] : [],
    }],
  }],
};
if (outFile) fs.writeFileSync(outFile, JSON.stringify(report));
process.exit(failed ? 1 : 0);
`,
		alloc,
	)

	_mutate_write_file(
		t,
		tmp_dir,
		{"mimir.toml"},
		"[workspace]\n" +
		"include = [\"src/**\", \"lib/**\"]\n" +
		"ignore = [\".git/**\", \"node_modules/**\", \".mimir/**\", \"dist/**\"]\n" +
		"respect_gitignore = true\n" +
		"threads = 1\n" +
		"\n" +
		"[test]\n" +
		"runner = \"custom\"\n" +
		"runner_cmd = [\"node\", \"fake-vitest.mjs\"]\n" +
		"\n" +
		"[test.mutate]\n" +
		"include = [\"src/**\"]\n" +
		"exclude = [\"**/*.test.*\", \"fake-vitest.mjs\"]\n" +
		"mutators = [\"arithmetic\"]\n" +
		"type_check = false\n" +
		"cache = false\n",
		alloc,
	)

	// 2. T7 P1-11: `mimir test mutate . --dry-run --json` discovers `lib/math.mjs` directly (does NOT fall back to `src/**`)!
	{
		c := _mutate_run_capture({"test", "mutate", ".", "--dry-run", "--json"}, tmp_dir, alloc)
		defer _mutate_capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "mutate . dry-run failed: code=%v stderr=%q stdout=%q", c.code, c.stderr, c.stdout)
		testing.expect(t, strings.contains(c.stdout, `"file":"lib/math.mjs"`), "mutate . must discover lib/math.mjs outside src/**")
	}

	// 3. T7 P1-6: `--min-score 80` breach sets `"ok":false` inside JSONL `mutate_summary` AND formats stderr with `%.2f%%`!
	{
		c := _mutate_run_capture({"test", "mutate", ".", "--min-score", "80", "--json"}, tmp_dir, alloc)
		defer _mutate_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c.stdout, `"type":"mutate_summary","ok":false`), "JSONL summary must emit ok:false on --min-score breach")
		testing.expect(t, strings.contains(c.stderr, "50.00%") && strings.contains(c.stderr, "80.00%"), "stderr must format %.2f%% matching JSONL")
	}

	// 4. H1 #4: When mutants crash with `runtime_error`, CLI MUST emit `runtime_error=`, `RUNTIME_ERROR`, `"ok":false`, and exit 1 (NEVER exit 0)!
	_mutate_write_file(t, tmp_dir, {"crash-on-run.flag"}, "1\n", alloc)
	{
		c_compact := _mutate_run_capture({"test", "mutate", "."}, tmp_dir, alloc)
		defer _mutate_capture_destroy(&c_compact)
		testing.expect_value(t, c_compact.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c_compact.stdout, "runtime_error=2"), "compact summary must surface runtime_error=2")
		testing.expect(t, strings.contains(c_compact.stdout, "RUNTIME_ERROR lib/math.mjs"), "compact output must list RUNTIME_ERROR mutants")

		c_json := _mutate_run_capture({"test", "mutate", ".", "--json"}, tmp_dir, alloc)
		defer _mutate_capture_destroy(&c_json)
		testing.expect_value(t, c_json.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c_json.stdout, `"status":"runtime_error"`), "JSONL mutant must have status runtime_error")
		testing.expect(t, strings.contains(c_json.stdout, `"type":"mutate_summary","ok":false`), "JSONL summary must emit ok:false on runtime_error")
		testing.expect(t, strings.contains(c_json.stdout, `"runtime_error":2`), "JSONL summary must count runtime_error:2")
	}
}

@(test)
test_h1_mutate_cli_changed_zero_targets_and_escalation_filter :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, tmp_err := os.make_directory_temp("", "mimir-cli-mutate-git-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	_mutate_write_file(
		t,
		tmp_dir,
		{"mimir.toml"},
		"[workspace]\n" +
		"include = [\"src/**\"]\n" +
		"ignore = [\".git/**\", \"node_modules/**\", \".mimir/**\", \"dist/**\"]\n" +
		"respect_gitignore = true\n" +
		"threads = 1\n",
		alloc,
	)
	_mutate_write_file(t, tmp_dir, {"src", "a.ts"}, "export const a = 1 + 2;\n", alloc)
	_mutate_write_file(t, tmp_dir, {"src", "old.ts"}, "export const old = 3 + 4;\n", alloc)
	_mutate_write_file(t, tmp_dir, {"docs", "README.md"}, "# Hi\n", alloc)

	_mutate_run_git(t, tmp_dir, {"git", "init", "-q"}, alloc)
	_mutate_run_git(t, tmp_dir, {"git", "config", "user.email", "test@example.com"}, alloc)
	_mutate_run_git(t, tmp_dir, {"git", "config", "user.name", "Test"}, alloc)
	_mutate_run_git(t, tmp_dir, {"git", "config", "commit.gpgsign", "false"}, alloc)
	_mutate_run_git(t, tmp_dir, {"git", "add", "."}, alloc)
	_mutate_run_git(t, tmp_dir, {"git", "commit", "-q", "-m", "init"}, alloc)

	// 1. T7 P0-3: Clean git working tree -> `mimir test mutate --changed --json` emits clean 0-mutant passing summary (ok:true, exit 0)!
	{
		c := _mutate_run_capture({"test", "mutate", "--changed", "--json"}, tmp_dir, alloc)
		defer _mutate_capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "clean --changed expected exit 0, got %v (stderr=%q stdout=%q)", c.code, c.stderr, c.stdout)
		testing.expect(t, strings.contains(c.stdout, `"type":"mutate_summary","ok":true`), "clean --changed emits ok:true summary")
		testing.expect(t, strings.contains(c.stdout, `"total":0`), "clean --changed has 0 mutants")
	}

	// 2. T7 P0-3: Only docs edited -> `mimir test mutate --changed` emits clean 0-mutant passing summary (exit 0)!
	_mutate_write_file(t, tmp_dir, {"docs", "README.md"}, "# Updated\n", alloc)
	{
		c := _mutate_run_capture({"test", "mutate", "--changed"}, tmp_dir, alloc)
		defer _mutate_capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "docs-only --changed expected exit 0, got %v (stderr=%q stdout=%q)", c.code, c.stderr, c.stdout)
		testing.expect(t, strings.contains(c.stdout, "mutate: score=n/a"), "docs-only --changed emits clean summary")
		testing.expect(t, !strings.contains(c.stdout, "X9421"), "must not emit X9421")
	}

	// 3. T7 P0-3: `preserve_changed_on_escalation = true` MUST filter out `[workspace].ignore` (`dist/out.js`)
	//    and deleted files (`src/old.ts`), keeping ONLY existing non-ignored files (`mimir.toml`, `docs/README.md`, `src/a.ts`)!
	_mutate_write_file(t, tmp_dir, {"dist", "out.js"}, "console.log(1);\n", alloc)
	_mutate_write_file(t, tmp_dir, {"src", "a.ts"}, "export const a = 1 + 3;\n", alloc)
	old_abs, _ := os.join_path({tmp_dir, "src", "old.ts"}, alloc)
	defer delete(old_abs, alloc)
	testing.expect_value(t, os.remove(old_abs), nil)

	{
		cfg_path, _ := os.join_path({tmp_dir, "mimir.toml"}, alloc)
		defer delete(cfg_path, alloc)
		cfg, st := config.load_config_file(cfg_path, alloc)
		testing.expect_value(t, st, config.Load_Status.Ok)
		defer config.config_destroy(&cfg)

		sc_arena: arena.Arena
		testing.expect_value(t, arena.init(&sc_arena, arena.Arena_Options{mode = .Growing_VM, reserve_size = 64 * mem.Kilobyte}), nil)
		defer arena.destroy(&sc_arena)

		rels, _ := make([dynamic]string, 0, 8, alloc)
		defer delete(rels)

		out_sb, err_sb: strings.Builder
		strings.builder_init(&out_sb, alloc)
		strings.builder_init(&err_sb, alloc)
		defer strings.builder_destroy(&out_sb)
		defer strings.builder_destroy(&err_sb)

		io_ctx := Run_IO{
			stdout = strings.to_writer(&out_sb),
			stderr = strings.to_writer(&err_sb),
			cwd    = tmp_dir,
		}
		gres, gcode := _collect_git_changed_files(
			&cfg,
			_Git_Changed_Options{
				escalate_on_test_configs       = false,
				skip_workspace_include         = true,
				preserve_changed_on_escalation = true,
			},
			&sc_arena,
			&rels,
			io_ctx,
			alloc,
		)
		testing.expect_value(t, gcode, Exit_Code.Ok)
		testing.expect(t, gres.escalated, "deleted src/old.ts triggers escalation")

		saw_a := false
		saw_ignored := false
		saw_deleted := false
		for r in rels {
			if r == "src/a.ts" {
				saw_a = true
			}
			if r == "dist/out.js" {
				saw_ignored = true
			}
			if r == "src/old.ts" {
				saw_deleted = true
			}
		}
		testing.expect(t, saw_a, "existing non-ignored src/a.ts preserved")
		testing.expect(t, !saw_ignored, "workspace.ignore dist/out.js MUST NOT leak into preserved changed_rels")
		testing.expect(t, !saw_deleted, "deleted src/old.ts MUST NOT leak into preserved changed_rels")
	}
}

@(test)
test_u3_mutate_cli_17_families_help_aliases_and_dry_run :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. `--help` lists all 3 new mutator families (`arrow`, `unary`, `bitwise`).
	{
		c := _mutate_run_capture({"test", "mutate", "--help"}, ".", alloc)
		defer _mutate_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, "arrow") && strings.contains(c.stdout, "unary") && strings.contains(c.stdout, "bitwise"))
	}

	// 2. Invalid mutator error message lists all 17 canonical families.
	{
		c := _mutate_run_capture({"test", "mutate", "--mutators", "not_a_mutator"}, ".", alloc)
		defer _mutate_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c.stderr, "arrow, unary, bitwise"))
	}

	// 3. End-to-end `--dry-run --json` with `--mutators arrow-function,unary-operator,bitwise-operator` aliases!
	tmp_dir, tmp_err := os.make_directory_temp("", "mimir-cli-mutate-u3-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	_mutate_write_file(
		t,
		tmp_dir,
		{"src", "ops.mjs"},
		"export const fn = (a, b) => (~a) & (b << 1);\n",
		alloc,
	)
	_mutate_write_file(
		t,
		tmp_dir,
		{"fake-runner.mjs"},
		`import fs from 'node:fs';
import path from 'node:path';
import { pathToFileURL } from 'node:url';
const args = process.argv.slice(2);
let outFile = '';
let cfgFile = '';
for (let i = 0; i < args.length; i++) {
  if (args[i].startsWith('--outputFile=')) outFile = args[i].slice('--outputFile='.length);
  else if (args[i] === '--config' && i + 1 < args.length) cfgFile = args[++i];
}
const runDir = path.dirname(cfgFile);
const manifest = JSON.parse(fs.readFileSync(path.join(runDir, 'manifest.json'), 'utf8'));
const covDir = process.env.MIMIR_MUTATE_COV_DIR || path.join(runDir, 'cov');
const hits = new Set();
globalThis.__mm = (id) => { hits.add(id); return false; };
const mod = await import(pathToFileURL(manifest.files[0].schemataPath).href);
if (mod.fn(0, 3) !== 6) process.exit(1);
fs.mkdirSync(covDir, { recursive: true });
fs.writeFileSync(path.join(covDir, 'cov-u3.ndjson'), JSON.stringify({ type: 'test', file: 'src/ops.test.mjs', name: 'ops', duration_ms: 2, ids: Array.from(hits) }) + '\n');
if (outFile) fs.writeFileSync(outFile, JSON.stringify({ success: true, numTotalTests: 1, numPassedTests: 1, numFailedTests: 0, numPendingTests: 0, numTodoTests: 0, numTotalTestSuites: 1, numPassedTestSuites: 1, numFailedTestSuites: 0, testResults: [] }));
process.exit(0);
`,
		alloc,
	)
	_mutate_write_file(
		t,
		tmp_dir,
		{"mimir.toml"},
		"[workspace]\n" +
		"include = [\"src/**\"]\n" +
		"ignore = [\".git/**\", \"node_modules/**\", \".mimir/**\"]\n" +
		"respect_gitignore = true\n" +
		"threads = 1\n\n" +
		"[test]\n" +
		"runner = \"custom\"\n" +
		"runner_cmd = [\"node\", \"fake-runner.mjs\"]\n\n" +
		"[test.mutate]\n" +
		"type_check = false\n" +
		"cache = false\n",
		alloc,
	)

	c := _mutate_run_capture({"test", "mutate", "--mutators", "arrow-function,unary-operator,bitwise-operator", "--dry-run", "--json"}, tmp_dir, alloc)
	defer _mutate_capture_destroy(&c)
	testing.expectf(t, c.code == .Ok, "U3 dry-run failed: code=%v stderr=%q stdout=%q", c.code, c.stderr, c.stdout)
	testing.expect(t, strings.contains(c.stdout, `"mutator":"arrow"`), "emits arrow mutant")
	testing.expect(t, strings.contains(c.stdout, `"mutator":"unary"`), "emits unary mutant")
	testing.expect(t, strings.contains(c.stdout, `"mutator":"bitwise"`), "emits bitwise mutant")
	testing.expect(t, strings.contains(c.stdout, `"type":"mutate_summary","ok":true`), "summary ok:true")
}

// =============================================================================
// BUG-3A-1 (P1) & BUG-3A-3 (P2): Transitive Dep Edit & mimir.toml Edit Invalidate
// Mutation SQLite Cache Without Manual `mimir map`
// =============================================================================

@(test)
test_w3_mutate_cache_invalidates_on_transitive_dep_and_mimir_toml :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, tmp_err := os.make_directory_temp("", "mimir-cli-mutate-w3-cache-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	if tmp_err != nil {
		return
	}
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	// SUT `src/add.mjs`, transitive helper `src/helper.mjs`, and test `src/add.test.mjs`
	// importing both `src/add.mjs` and `src/helper.mjs`. User NEVER manually runs `mimir map`!
	_mutate_write_file(
		t,
		tmp_dir,
		{"src", "add.mjs"},
		"export function add(a, b) { return a + b; }\n",
		alloc,
	)
	_mutate_write_file(
		t,
		tmp_dir,
		{"src", "helper.mjs"},
		"export const expectedSum = 5;\n",
		alloc,
	)
	_mutate_write_file(
		t,
		tmp_dir,
		{"src", "add.test.mjs"},
		"import { add } from './add.mjs';\nimport { expectedSum } from './helper.mjs';\nexport const check = () => add(2, 3) === expectedSum;\n",
		alloc,
	)
	_mutate_write_file(
		t,
		tmp_dir,
		{"fake-runner.mjs"},
		`import fs from 'node:fs';
import path from 'node:path';
import { pathToFileURL } from 'node:url';
const args = process.argv.slice(2);
let outFile = '';
let cfgFile = '';
for (let i = 0; i < args.length; i++) {
  if (args[i].startsWith('--outputFile=')) outFile = args[i].slice('--outputFile='.length);
  else if (args[i] === '--config' && i + 1 < args.length) cfgFile = args[++i];
}
const runDir = path.dirname(cfgFile);
const manifest = JSON.parse(fs.readFileSync(path.join(runDir, 'manifest.json'), 'utf8'));
const mode = process.env.MIMIR_MUTATE_MODE || 'run';
const activeId = Number(process.env.MIMIR_ACTIVE_MUTANT || '0');
const hits = new Set();
globalThis.__mm = (id) => {
  if (mode === 'dry-run') { hits.add(id); return false; }
  return id === activeId;
};
const mod = await import(pathToFileURL(manifest.files[0].schemataPath).href + '?m=' + activeId);
const helper = await import(pathToFileURL(path.resolve('src/helper.mjs')).href + '?t=' + Date.now());
const passed = mod.add(2, 3) === helper.expectedSum;
if (mode === 'dry-run') {
  const covDir = process.env.MIMIR_MUTATE_COV_DIR || path.join(runDir, 'cov');
  fs.mkdirSync(covDir, { recursive: true });
  fs.writeFileSync(path.join(covDir, 'cov-w3.ndjson'), JSON.stringify({ type: 'test', file: 'src/add.test.mjs', name: 'add', duration_ms: 2, ids: Array.from(hits) }) + '\n');
}
if (outFile) {
  fs.writeFileSync(outFile, JSON.stringify({
    success: passed,
    numTotalTests: 1,
    numPassedTests: passed ? 1 : 0,
    numFailedTests: passed ? 0 : 1,
    numPendingTests: 0,
    numTodoTests: 0,
    numTotalTestSuites: 1,
    numPassedTestSuites: passed ? 1 : 0,
    numFailedTestSuites: passed ? 0 : 1,
    testResults: passed ? [] : [{ name: 'src/add.test.mjs', status: 'failed', assertionResults: [{ fullName: 'add', status: 'failed', failureMessages: ['mismatch'] }] }],
  }));
}
process.exit(passed ? 0 : 1);
`,
		alloc,
	)

	toml_v1 :: "[workspace]\n" +
		"include = [\"src/**\"]\n" +
		"ignore = [\".git/**\", \"node_modules/**\", \".mimir/**\"]\n" +
		"respect_gitignore = true\n" +
		"threads = 1\n\n" +
		"[test]\n" +
		"runner = \"custom\"\n" +
		"runner_cmd = [\"node\", \"fake-runner.mjs\"]\n\n" +
		"[test.mutate]\n" +
		"mutators = [\"arithmetic\"]\n" +
		"type_check = false\n" +
		"cache = true\n"
	_mutate_write_file(t, tmp_dir, {"mimir.toml"}, toml_v1, alloc)

	// Run 1: cold cache -> cache_hits == 0, syncs map DB automatically & populates SQLite cache!
	c1 := _mutate_run_capture({"test", "mutate", "src/add.mjs", "--json"}, tmp_dir, alloc)
	defer _mutate_capture_destroy(&c1)
	testing.expectf(t, c1.code == .Ok, "Run 1 failed: code=%v stderr=%q stdout=%q", c1.code, c1.stderr, c1.stdout)
	testing.expect(t, strings.contains(c1.stdout, `"cache_hits":0`), "cold run must have cache_hits=0")

	// Run 2: no edits -> cache hit!
	c2 := _mutate_run_capture({"test", "mutate", "src/add.mjs", "--json"}, tmp_dir, alloc)
	defer _mutate_capture_destroy(&c2)
	testing.expectf(t, c2.code == .Ok, "Run 2 failed: code=%v stderr=%q stdout=%q", c2.code, c2.stderr, c2.stdout)
	testing.expect(t, !strings.contains(c2.stdout, `"cache_hits":0`), "second identical run must hit SQLite cache")

	// Run 3 (BUG-3A-1): Edit transitive dependency `src/helper.mjs` (WITHOUT touching `src/add.mjs` or `src/add.test.mjs`
	// and WITHOUT manually running `mimir map`) -> cache MUST invalidate (`cache_hits == 0`)!
	_mutate_write_file(
		t,
		tmp_dir,
		{"src", "helper.mjs"},
		"// edited transitive dependency\nexport const expectedSum = 5;\n",
		alloc,
	)
	c3 := _mutate_run_capture({"test", "mutate", "src/add.mjs", "--json"}, tmp_dir, alloc)
	defer _mutate_capture_destroy(&c3)
	testing.expectf(t, c3.code == .Ok, "Run 3 failed: code=%v stderr=%q stdout=%q", c3.code, c3.stderr, c3.stdout)
	testing.expectf(t, strings.contains(c3.stdout, `"cache_hits":0`), "editing transitive dep must invalidate cache, got:\n%s", c3.stdout)

	// Run 4: Edit `mimir.toml` (BUG-3A-3) -> cache MUST invalidate (`cache_hits == 0`)!
	toml_v2 := toml_v1 + "# edited mimir.toml\n"
	_mutate_write_file(t, tmp_dir, {"mimir.toml"}, toml_v2, alloc)
	c4 := _mutate_run_capture({"test", "mutate", "src/add.mjs", "--json"}, tmp_dir, alloc)
	defer _mutate_capture_destroy(&c4)
	testing.expectf(t, c4.code == .Ok, "Run 4 failed: code=%v stderr=%q stdout=%q", c4.code, c4.stderr, c4.stdout)
	testing.expectf(t, strings.contains(c4.stdout, `"cache_hits":0`), "editing mimir.toml must invalidate cache, got:\n%s", c4.stdout)
}

@(test)
test_polyglot_root_cli_mutate_end_to_end :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp_dir, terr := os.make_directory_temp("", "mimir-cli-mutate-polyglot-*", alloc)
	testing.expect_value(t, terr, nil)
	if terr != nil {
		return
	}
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	// Polyglot root: Rust crate + nested frontend JS package, NO root `src/` or `package.json`.
	_mutate_write_file(t, tmp_dir, {"crates", "app", "src", "main.rs"}, "fn main() {}\n", alloc)
	_mutate_write_file(t, tmp_dir, {"apps", "desktop", "frontend", "package.json"}, `{"name":"frontend","type":"module"}` + "\n", alloc)
	_mutate_write_file(t, tmp_dir, {"apps", "desktop", "frontend", "tsconfig.json"}, `{"compilerOptions":{"strict":true},"include":["src"]}` + "\n", alloc)
	_mutate_write_file(t, tmp_dir, {"apps", "desktop", "frontend", "vitest.config.ts"}, "export default { test: { environment: 'node' } };\n", alloc)
	_mutate_write_file(t, tmp_dir, {"apps", "desktop", "frontend", "src", "math.mjs"}, "export function add(a, b) { return a + b; }\n", alloc)
	_mutate_write_file(t, tmp_dir, {"apps", "desktop", "frontend", "src", "math.test.mjs"}, "import { add } from './math.mjs';\nexport const ok = add(2, 3) === 5;\n", alloc)

	// Fake runner placed inside `apps/desktop/frontend/fake-runner.mjs`:
	// asserts cwd is `apps/desktop/frontend`, receives `pkg_root`-relative target `src/math.test.mjs`,
	// and emits `pkg_root`-relative dry-run coverage which Mimir must normalize back to `norm_root`-relative!
	_mutate_write_file(
		t,
		tmp_dir,
		{"apps", "desktop", "frontend", "fake-runner.mjs"},
		`import fs from 'node:fs';
import path from 'node:path';
import { pathToFileURL } from 'node:url';
const args = process.argv.slice(2);
let outFile = '';
let cfgFile = '';
const positional = [];
for (let i = 0; i < args.length; i++) {
  if (args[i].startsWith('--outputFile=')) outFile = args[i].slice('--outputFile='.length);
  else if (args[i] === '--config' && i + 1 < args.length) cfgFile = args[++i];
  else if (args[i] !== 'run' && !args[i].startsWith('-')) positional.push(args[i]);
}
if (!fs.existsSync(path.join(process.cwd(), 'package.json'))) {
  console.error('wrong cwd: ' + process.cwd());
  process.exit(2);
}
const mode = process.env.MIMIR_MUTATE_MODE || 'run';
if (mode !== 'dry-run' && (positional.length !== 1 || positional[0] !== 'src/math.test.mjs')) {
  console.error('expected pkg-relative target src/math.test.mjs, got: ' + JSON.stringify(positional));
  process.exit(2);
}
const runDir = path.dirname(cfgFile);
const manifest = JSON.parse(fs.readFileSync(path.join(runDir, 'manifest.json'), 'utf8'));
const activeId = Number(process.env.MIMIR_ACTIVE_MUTANT || '0');
const hits = new Set();
globalThis.__mm = (id) => {
  if (mode === 'dry-run') { hits.add(id); return false; }
  return id === activeId;
};
const mod = await import(pathToFileURL(manifest.files[0].schemataPath).href + '?m=' + activeId);
const passed = mod.add(2, 3) === 5;
if (mode === 'dry-run') {
  const covDir = process.env.MIMIR_MUTATE_COV_DIR || path.join(runDir, 'cov');
  fs.mkdirSync(covDir, { recursive: true });
  fs.writeFileSync(path.join(covDir, 'cov-poly.ndjson'), JSON.stringify({ type: 'test', file: 'src/math.test.mjs', name: 'adds', duration_ms: 2, ids: Array.from(hits) }) + '\n');
}
if (outFile) {
  fs.writeFileSync(outFile, JSON.stringify({
    success: passed,
    numTotalTests: 1,
    numPassedTests: passed ? 1 : 0,
    numFailedTests: passed ? 0 : 1,
    numPendingTests: 0,
    numTodoTests: 0,
    numTotalTestSuites: 1,
    numPassedTestSuites: passed ? 1 : 0,
    numFailedTestSuites: passed ? 0 : 1,
    testResults: passed ? [] : [{ name: 'src/math.test.mjs', status: 'failed', assertionResults: [{ fullName: 'adds', status: 'failed', failureMessages: ['mismatch'] }] }],
  }));
}
process.exit(passed ? 0 : 1);
`,
		alloc,
	)

	// Canonical default `[test.mutate]` (`include = ["src/**"]`) with polyglot `[workspace]`!
	toml_cfg :: "[workspace]\n" +
		"include = [\"apps/desktop/frontend/**\"]\n" +
		"ignore = [\".git/**\", \"node_modules/**\", \".mimir/**\", \"crates/**\"]\n" +
		"respect_gitignore = true\n" +
		"threads = 1\n\n" +
		"[test]\n" +
		"runner = \"custom\"\n" +
		"runner_cmd = [\"node\", \"fake-runner.mjs\"]\n\n" +
		"[test.mutate]\n" +
		"include = [\"src/**\"]\n" +
		"mutators = [\"arithmetic\"]\n" +
		"type_check = false\n" +
		"cache = true\n"
	_mutate_write_file(t, tmp_dir, {"mimir.toml"}, toml_cfg, alloc)

	// Run 1: auto-discovers `apps/desktop/frontend/src/math.mjs`, runs inside `apps/desktop/frontend`,
	// keeps JSONL `file` strictly `norm_root`-relative, and populates cache!
	c1 := _mutate_run_capture({"test", "mutate", "--json"}, tmp_dir, alloc)
	defer _mutate_capture_destroy(&c1)
	testing.expectf(t, c1.code == .Ok, "polyglot mutate Run 1 failed: code=%v stderr=%q stdout=%q", c1.code, c1.stderr, c1.stdout)
	testing.expect(t, strings.contains(c1.stdout, `"file":"apps/desktop/frontend/src/math.mjs"`), "JSONL mutant file must remain norm_root-relative")
	testing.expect(t, strings.contains(c1.stdout, `"cache_hits":0`), "cold run must have cache_hits=0")

	// Run 2: no edits -> hits SQLite cache!
	c2 := _mutate_run_capture({"test", "mutate", "--json"}, tmp_dir, alloc)
	defer _mutate_capture_destroy(&c2)
	testing.expectf(t, c2.code == .Ok, "polyglot mutate Run 2 failed: code=%v stderr=%q stdout=%q", c2.code, c2.stderr, c2.stdout)
	testing.expect(t, !strings.contains(c2.stdout, `"cache_hits":0`), "second identical polyglot run must hit SQLite cache")

	// Run 3: Edit `apps/desktop/frontend/vitest.config.ts` -> per-package env_hash invalidates cache!
	_mutate_write_file(t, tmp_dir, {"apps", "desktop", "frontend", "vitest.config.ts"}, "export default { test: { environment: 'happy-dom' } };\n", alloc)
	c3 := _mutate_run_capture({"test", "mutate", "--json"}, tmp_dir, alloc)
	defer _mutate_capture_destroy(&c3)
	testing.expectf(t, c3.code == .Ok, "polyglot mutate Run 3 failed: code=%v stderr=%q stdout=%q", c3.code, c3.stderr, c3.stdout)
	testing.expectf(t, strings.contains(c3.stdout, `"cache_hits":0`), "editing package vitest.config.ts must invalidate cache, got:\n%s", c3.stdout)
}
