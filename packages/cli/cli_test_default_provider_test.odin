#+vet explicit-allocators
package mimir_cli

import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "mimir:arena"
import test_core "mimir_test:core"
import config "../config"

@(private = "file")
_Cov_Prov_Capture :: struct {
	code:   Exit_Code,
	stdout: string,
	stderr: string,
	out_sb: strings.Builder,
	err_sb: strings.Builder,
}

@(private = "file", require_results)
_cov_prov_run_capture :: proc(
	args: []string,
	cwd: string,
	allocator: mem.Allocator,
) -> _Cov_Prov_Capture {
	cap: _Cov_Prov_Capture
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
_cov_prov_capture_destroy :: proc(cap: ^_Cov_Prov_Capture) {
	strings.builder_destroy(&cap.out_sb)
	strings.builder_destroy(&cap.err_sb)
	cap^ = {}
}

@(private = "file")
_cov_prov_write_file :: proc(t: ^testing.T, dir: string, rel_parts: []string, content: string, alloc: mem.Allocator) {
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

@(test)
test_cli_coverage_provider_resolution_prefers_mimir_v8_for_default_and_auto :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, tmp_err := os.make_directory_temp("", "mimir-cli-cov-prov-unit-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	// 1. Without any npm coverage providers installed:
	//    - canonical default (.Mimir_V8) & .Auto select .Mimir_V8 with zero fallback warning
	//    - explicit .V8 / .Istanbul fall back cleanly to .Mimir_V8 with fell_back_from set
	{
		def_cfg := config.default_test_config()
		testing.expect_value(t, def_cfg.coverage_provider, config.Test_Coverage_Provider.Mimir_V8)

		p_def, fb_def := _resolve_cli_coverage_provider(tmp_dir, def_cfg.coverage_provider, alloc)
		testing.expect_value(t, p_def, test_core.Coverage_Provider_Kind.Mimir_V8)
		testing.expect_value(t, fb_def, test_core.Coverage_Provider_Kind.None)

		p_auto, fb_auto := _resolve_cli_coverage_provider(tmp_dir, .Auto, alloc)
		testing.expect_value(t, p_auto, test_core.Coverage_Provider_Kind.Mimir_V8)
		testing.expect_value(t, fb_auto, test_core.Coverage_Provider_Kind.None)

		p_v8, fb_v8 := _resolve_cli_coverage_provider(tmp_dir, .V8, alloc)
		testing.expect_value(t, p_v8, test_core.Coverage_Provider_Kind.Mimir_V8)
		testing.expect_value(t, fb_v8, test_core.Coverage_Provider_Kind.Vitest_V8)

		p_ist, fb_ist := _resolve_cli_coverage_provider(tmp_dir, .Istanbul, alloc)
		testing.expect_value(t, p_ist, test_core.Coverage_Provider_Kind.Mimir_V8)
		testing.expect_value(t, fb_ist, test_core.Coverage_Provider_Kind.Vitest_Istanbul)
	}

	// 2. Install BOTH `@vitest/coverage-v8` and `@vitest/coverage-istanbul` in `node_modules`:
	//    - canonical default (.Mimir_V8) and .Auto MUST STILL select .Mimir_V8!
	//    - explicit .V8 selects .Vitest_V8 (Path A)
	//    - explicit .Istanbul selects .Vitest_Istanbul (Path A)
	_cov_prov_write_file(t, tmp_dir, {"node_modules", "@vitest", "coverage-v8", "package.json"}, `{"name":"@vitest/coverage-v8","version":"2.0.0"}`, alloc)
	_cov_prov_write_file(t, tmp_dir, {"node_modules", "@vitest", "coverage-istanbul", "package.json"}, `{"name":"@vitest/coverage-istanbul","version":"2.0.0"}`, alloc)

	testing.expect(t, test_core.is_coverage_provider_installed(tmp_dir, .Vitest_V8, alloc))
	testing.expect(t, test_core.is_coverage_provider_installed(tmp_dir, .Vitest_Istanbul, alloc))

	{
		def_cfg := config.default_test_config()
		p_def, fb_def := _resolve_cli_coverage_provider(tmp_dir, def_cfg.coverage_provider, alloc)
		testing.expect_value(t, p_def, test_core.Coverage_Provider_Kind.Mimir_V8)
		testing.expect_value(t, fb_def, test_core.Coverage_Provider_Kind.None)

		p_auto, fb_auto := _resolve_cli_coverage_provider(tmp_dir, .Auto, alloc)
		testing.expect_value(t, p_auto, test_core.Coverage_Provider_Kind.Mimir_V8)
		testing.expect_value(t, fb_auto, test_core.Coverage_Provider_Kind.None)

		p_v8, fb_v8 := _resolve_cli_coverage_provider(tmp_dir, .V8, alloc)
		testing.expect_value(t, p_v8, test_core.Coverage_Provider_Kind.Vitest_V8)
		testing.expect_value(t, fb_v8, test_core.Coverage_Provider_Kind.None)

		p_ist, fb_ist := _resolve_cli_coverage_provider(tmp_dir, .Istanbul, alloc)
		testing.expect_value(t, p_ist, test_core.Coverage_Provider_Kind.Vitest_Istanbul)
		testing.expect_value(t, fb_ist, test_core.Coverage_Provider_Kind.None)
	}
}

@(test)
test_cli_test_default_and_auto_select_mimir_v8_e2e :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, tmp_err := os.make_directory_temp("", "mimir-cli-cov-prov-e2e-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	_cov_prov_write_file(t, tmp_dir, {".git", "HEAD"}, "ref: refs/heads/main\n", alloc)
	_cov_prov_write_file(t, tmp_dir, {"src", "math.ts"}, "export function add(a: number, b: number) {\n  return a + b;\n}\n", alloc)

	// Install BOTH `@vitest/coverage-v8` and `@vitest/coverage-istanbul` in `node_modules`
	// to prove default & `auto` STILL prefer native `mimir-v8` instead of Path A!
	_cov_prov_write_file(t, tmp_dir, {"node_modules", "@vitest", "coverage-v8", "package.json"}, `{"name":"@vitest/coverage-v8","version":"2.0.0"}`, alloc)
	_cov_prov_write_file(t, tmp_dir, {"node_modules", "@vitest", "coverage-istanbul", "package.json"}, `{"name":"@vitest/coverage-istanbul","version":"2.0.0"}`, alloc)

	// Zero-dependency executable `node_modules/.bin/vitest` shim that records received argv flags
	// and writes a valid Vitest JSON report + matching coverage fixture (V8 snapshot for Path B
	// `--config .../vitest.cov.mjs`, or Istanbul `coverage-final.json` for Path A `--coverage.reportsDirectory`).
	vitest_shim := `#!/usr/bin/env node
import fs from 'node:fs';
import path from 'node:path';
import { pathToFileURL } from 'node:url';

const args = process.argv.slice(2);
fs.writeFileSync(path.join(process.cwd(), 'last-vitest-args.json'), JSON.stringify(args));

let outFile = '';
let cfgFile = '';
let covDir = '';
let covEnabled = false;
for (let i = 0; i < args.length; i++) {
  const a = args[i];
  if (a.startsWith('--outputFile=')) outFile = a.slice('--outputFile='.length);
  else if (a === '--config' && i + 1 < args.length) cfgFile = args[++i];
  else if (a === '--coverage.enabled=true') covEnabled = true;
  else if (a.startsWith('--coverage.reportsDirectory=')) covDir = a.slice('--coverage.reportsDirectory='.length);
}

const srcFile = path.join(process.cwd(), 'src', 'math.ts');
const srcText = fs.readFileSync(srcFile, 'utf8');

if (covEnabled && covDir) {
  fs.mkdirSync(covDir, { recursive: true });
  const istanbul = {
    [srcFile]: {
      path: srcFile,
      statementMap: { '0': { start: { line: 2, column: 2 }, end: { line: 2, column: 15 } } },
      fnMap: { '0': { name: 'add', decl: { start: { line: 1, column: 16 }, end: { line: 1, column: 19 } }, loc: { start: { line: 1, column: 0 }, end: { line: 3, column: 1 } }, line: 1 } },
      branchMap: {},
      s: { '0': 1 },
      f: { '0': 1 },
      b: {},
    },
  };
  fs.writeFileSync(path.join(covDir, 'coverage-final.json'), JSON.stringify(istanbul));
} else if (cfgFile && cfgFile.endsWith('vitest.cov.mjs')) {
  const runDir = path.dirname(cfgFile);
  const v8Snap = {
    result: [{
      scriptId: '1',
      url: pathToFileURL(srcFile).href,
      functions: [{
        functionName: 'add',
        ranges: [{ startOffset: 0, endOffset: srcText.length, count: 1 }],
        isBlockCoverage: true,
      }],
    }],
  };
  fs.writeFileSync(path.join(runDir, 'v8-1-1.json'), JSON.stringify(v8Snap));
}

const report = {
  numTotalTestSuites: 1,
  numPassedTestSuites: 1,
  numFailedTestSuites: 0,
  numTotalTests: 1,
  numPassedTests: 1,
  numFailedTests: 0,
  numPendingTests: 0,
  numTodoTests: 0,
  startTime: Date.now(),
  success: true,
  testResults: [{
    name: path.join(process.cwd(), 'src', 'math.test.ts'),
    status: 'passed',
    startTime: Date.now(),
    endTime: Date.now() + 1,
    assertionResults: [{
      fullName: 'add works',
      title: 'add works',
      status: 'passed',
      duration: 1,
      failureMessages: [],
    }],
  }],
};
if (outFile) {
  fs.mkdirSync(path.dirname(outFile), { recursive: true });
  fs.writeFileSync(outFile, JSON.stringify(report));
}
process.exit(0);
`
	_cov_prov_write_file(t, tmp_dir, {"node_modules", ".bin", "vitest"}, vitest_shim, alloc)
	vitest_bin, jb_err := os.join_path({tmp_dir, "node_modules", ".bin", "vitest"}, alloc)
	testing.expect_value(t, jb_err, mem.Allocator_Error.None)
	defer delete(vitest_bin, alloc)
	testing.expect_value(t, os.chmod(vitest_bin, os.perm(0o755)), nil)

	args_log_path, ja_err := os.join_path({tmp_dir, "last-vitest-args.json"}, alloc)
	testing.expect_value(t, ja_err, mem.Allocator_Error.None)
	defer delete(args_log_path, alloc)

	// Workspace-only mimir.toml (no [test] section -> canonical default coverage_provider = "mimir-v8").
	WS_ONLY :: `[workspace]
include = ["src/**"]
ignore = [".git/**", "node_modules/**"]
respect_gitignore = true
threads = 1
`
	_cov_prov_write_file(t, tmp_dir, {"mimir.toml"}, WS_ONLY, alloc)

	// 1. Default (omitted coverage_provider) MUST select mimir-v8 even when @vitest/coverage-v8 exists!
	{
		c := _cov_prov_run_capture({"test", "--coverage", "--json"}, tmp_dir, alloc)
		defer _cov_prov_capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "default coverage run failed: out=%s err=%s", c.stdout, c.stderr)
		testing.expect(t, strings.contains(c.stdout, `"type":"coverage_summary"`))
		testing.expect(t, strings.contains(c.stdout, `"provider":"mimir-v8"`), "default must emit provider=mimir-v8")
		testing.expect(t, !strings.contains(c.stderr, "X9405"), "default must not emit fallback warning")

		raw_args, r_err := os.read_entire_file(args_log_path, alloc)
		testing.expect_value(t, r_err, nil)
		defer delete(raw_args, alloc)
		args_s := string(raw_args)
		testing.expect(t, strings.contains(args_s, "vitest.cov.mjs"), "default must pass mimir-v8 wrapper config")
		testing.expect(t, !strings.contains(args_s, "--coverage.provider="), "default must not invoke Path A coverage provider")
	}

	// 2. Explicit `--coverage-provider auto` MUST ALSO select mimir-v8 even when @vitest/coverage-v8 exists!
	{
		c := _cov_prov_run_capture({"test", "--coverage", "--coverage-provider", "auto", "--json"}, tmp_dir, alloc)
		defer _cov_prov_capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "auto coverage run failed: out=%s err=%s", c.stdout, c.stderr)
		testing.expect(t, strings.contains(c.stdout, `"provider":"mimir-v8"`), "auto must emit provider=mimir-v8")
		testing.expect(t, !strings.contains(c.stderr, "X9405"))

		raw_args, r_err := os.read_entire_file(args_log_path, alloc)
		testing.expect_value(t, r_err, nil)
		defer delete(raw_args, alloc)
		args_s := string(raw_args)
		testing.expect(t, strings.contains(args_s, "vitest.cov.mjs"))
		testing.expect(t, !strings.contains(args_s, "--coverage.provider="))
	}

	// 3. Config `coverage_provider = "auto"` in mimir.toml MUST ALSO select mimir-v8!
	_cov_prov_write_file(t, tmp_dir, {"mimir.toml"}, WS_ONLY + "\n[test]\ncoverage_provider = \"auto\"\n", alloc)
	{
		c := _cov_prov_run_capture({"test", "--coverage", "--json"}, tmp_dir, alloc)
		defer _cov_prov_capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "config auto coverage run failed: out=%s err=%s", c.stdout, c.stderr)
		testing.expect(t, strings.contains(c.stdout, `"provider":"mimir-v8"`))
		testing.expect(t, !strings.contains(c.stderr, "X9405"))
	}

	// 4. Explicit `--coverage-provider v8` selects Path A (`@vitest/coverage-v8`).
	{
		c := _cov_prov_run_capture({"test", "--coverage", "--coverage-provider", "v8", "--json"}, tmp_dir, alloc)
		defer _cov_prov_capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "explicit v8 coverage run failed: out=%s err=%s", c.stdout, c.stderr)
		testing.expect(t, strings.contains(c.stdout, `"provider":"vitest-v8"`), "explicit v8 must emit provider=vitest-v8")
		testing.expect(t, !strings.contains(c.stderr, "X9405"))

		raw_args, r_err := os.read_entire_file(args_log_path, alloc)
		testing.expect_value(t, r_err, nil)
		defer delete(raw_args, alloc)
		args_s := string(raw_args)
		testing.expect(t, strings.contains(args_s, "--coverage.enabled=true"))
		testing.expect(t, strings.contains(args_s, "--coverage.provider=v8"))
		testing.expect(t, !strings.contains(args_s, "vitest.cov.mjs"))
	}

	// 5. Explicit `--coverage-provider istanbul` selects Path A (`@vitest/coverage-istanbul`).
	{
		c := _cov_prov_run_capture({"test", "--coverage", "--coverage-provider", "istanbul", "--json"}, tmp_dir, alloc)
		defer _cov_prov_capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "explicit istanbul coverage run failed: out=%s err=%s", c.stdout, c.stderr)
		testing.expect(t, strings.contains(c.stdout, `"provider":"vitest-istanbul"`), "explicit istanbul must emit provider=vitest-istanbul")
		testing.expect(t, !strings.contains(c.stderr, "X9405"))

		raw_args, r_err := os.read_entire_file(args_log_path, alloc)
		testing.expect_value(t, r_err, nil)
		defer delete(raw_args, alloc)
		args_s := string(raw_args)
		testing.expect(t, strings.contains(args_s, "--coverage.enabled=true"))
		testing.expect(t, strings.contains(args_s, "--coverage.provider=istanbul"))
		testing.expect(t, !strings.contains(args_s, "vitest.cov.mjs"))
	}

	// 5b. Config `coverage_provider = "v8"` / `"istanbul"` with CLI flag omitted -> Path A when installed,
	//     and CLI `--coverage-provider mimir-v8|auto` overrides config `v8|istanbul` back to `mimir-v8`!
	for cfg_case in ([?]struct{ cfg_val, want_prov, want_flag: string }{
		{"v8", `"provider":"vitest-v8"`, "--coverage.provider=v8"},
		{"istanbul", `"provider":"vitest-istanbul"`, "--coverage.provider=istanbul"},
	}) {
		cfg_src, c_err := strings.concatenate({WS_ONLY, "\n[test]\ncoverage_provider = \"", cfg_case.cfg_val, "\"\n"}, alloc)
		testing.expect_value(t, c_err, mem.Allocator_Error.None)
		defer delete(cfg_src, alloc)
		_cov_prov_write_file(t, tmp_dir, {"mimir.toml"}, cfg_src, alloc)

		// CLI flag omitted -> honors mimir.toml Path A provider.
		{
			c := _cov_prov_run_capture({"test", "--coverage", "--json"}, tmp_dir, alloc)
			defer _cov_prov_capture_destroy(&c)
			testing.expectf(t, c.code == .Ok, "config %s coverage run failed: out=%s err=%s", cfg_case.cfg_val, c.stdout, c.stderr)
			testing.expect(t, strings.contains(c.stdout, cfg_case.want_prov))
			testing.expect(t, !strings.contains(c.stderr, "X9405"))

			raw_args, r_err := os.read_entire_file(args_log_path, alloc)
			testing.expect_value(t, r_err, nil)
			defer delete(raw_args, alloc)
			args_s := string(raw_args)
			testing.expect(t, strings.contains(args_s, cfg_case.want_flag))
			testing.expect(t, !strings.contains(args_s, "vitest.cov.mjs"))
		}

		// CLI `--coverage-provider mimir-v8` and `--coverage-provider auto` override config Path A!
		for cli_ov in ([?]string{"mimir-v8", "auto"}) {
			c := _cov_prov_run_capture({"test", "--coverage", "--coverage-provider", cli_ov, "--json"}, tmp_dir, alloc)
			defer _cov_prov_capture_destroy(&c)
			testing.expectf(t, c.code == .Ok, "override %s over config %s failed: out=%s err=%s", cli_ov, cfg_case.cfg_val, c.stdout, c.stderr)
			testing.expect(t, strings.contains(c.stdout, `"provider":"mimir-v8"`))
			testing.expect(t, !strings.contains(c.stderr, "X9405"))

			raw_args, r_err := os.read_entire_file(args_log_path, alloc)
			testing.expect_value(t, r_err, nil)
			defer delete(raw_args, alloc)
			args_s := string(raw_args)
			testing.expect(t, strings.contains(args_s, "vitest.cov.mjs"))
			testing.expect(t, !strings.contains(args_s, "--coverage.provider="))
		}
	}

	// 6. Remove `@vitest/coverage-v8` & `@vitest/coverage-istanbul`:
	//    - explicit CLI `--coverage-provider v8|istanbul` emits `X9405` and falls back to `mimir-v8`
	//    - `mimir.toml` `coverage_provider = "v8"|"istanbul"` (CLI flag omitted) ALSO emits `X9405` and falls back to `mimir-v8`!
	vitest_scope_dir, jv_err := os.join_path({tmp_dir, "node_modules", "@vitest"}, alloc)
	testing.expect_value(t, jv_err, mem.Allocator_Error.None)
	defer delete(vitest_scope_dir, alloc)
	testing.expect_value(t, os.remove_all(vitest_scope_dir), nil)

	_cov_prov_write_file(t, tmp_dir, {"mimir.toml"}, WS_ONLY, alloc)
	for prov in ([?]string{"v8", "istanbul"}) {
		c := _cov_prov_run_capture({"test", "--coverage", "--coverage-provider", prov, "--json"}, tmp_dir, alloc)
		defer _cov_prov_capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "fallback for CLI %s failed: out=%s err=%s", prov, c.stdout, c.stderr)
		testing.expect(t, strings.contains(c.stderr, "X9405"), "uninstalled explicit CLI provider must warn X9405")
		testing.expect(t, strings.contains(c.stdout, `"provider":"mimir-v8"`), "uninstalled explicit CLI provider must fall back to mimir-v8")

		cfg_src, c_err := strings.concatenate({WS_ONLY, "\n[test]\ncoverage_provider = \"", prov, "\"\n"}, alloc)
		testing.expect_value(t, c_err, mem.Allocator_Error.None)
		defer delete(cfg_src, alloc)
		_cov_prov_write_file(t, tmp_dir, {"mimir.toml"}, cfg_src, alloc)

		c_cfg := _cov_prov_run_capture({"test", "--coverage", "--json"}, tmp_dir, alloc)
		defer _cov_prov_capture_destroy(&c_cfg)
		testing.expectf(t, c_cfg.code == .Ok, "fallback for config %s failed: out=%s err=%s", prov, c_cfg.stdout, c_cfg.stderr)
		testing.expect(t, strings.contains(c_cfg.stderr, "X9405"), "uninstalled config provider must warn X9405")
		testing.expect(t, strings.contains(c_cfg.stdout, `"provider":"mimir-v8"`), "uninstalled config provider must fall back to mimir-v8")
	}

	// 7. Absent `mimir.toml` fallback: even with `@vitest/coverage-v8` installed in `node_modules`,
	//    `mimir test --coverage --json` uses `default_test_config().coverage_provider` (`mimir-v8`)!
	{
		no_cfg_dir, nc_err := os.make_directory_temp("", "mimir-cli-cov-nocfg-*", alloc)
		testing.expect_value(t, nc_err, nil)
		defer {
			_ = os.remove_all(no_cfg_dir)
			delete(no_cfg_dir, alloc)
		}
		_cov_prov_write_file(t, no_cfg_dir, {".git", "HEAD"}, "ref: refs/heads/main\n", alloc)
		_cov_prov_write_file(t, no_cfg_dir, {"src", "math.ts"}, "export function add(a: number, b: number) {\n  return a + b;\n}\n", alloc)
		_cov_prov_write_file(t, no_cfg_dir, {"node_modules", "@vitest", "coverage-v8", "package.json"}, `{"name":"@vitest/coverage-v8","version":"2.0.0"}`, alloc)
		_cov_prov_write_file(t, no_cfg_dir, {"node_modules", ".bin", "vitest"}, vitest_shim, alloc)
		nc_vbin, ncj_err := os.join_path({no_cfg_dir, "node_modules", ".bin", "vitest"}, alloc)
		testing.expect_value(t, ncj_err, mem.Allocator_Error.None)
		defer delete(nc_vbin, alloc)
		testing.expect_value(t, os.chmod(nc_vbin, os.perm(0o755)), nil)

		c := _cov_prov_run_capture({"test", "--coverage", "--json"}, no_cfg_dir, alloc)
		defer _cov_prov_capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "no-config fallback run failed: out=%s err=%s", c.stdout, c.stderr)
		testing.expect(t, strings.contains(c.stdout, `"provider":"mimir-v8"`), "absent mimir.toml must default to mimir-v8")
		testing.expect(t, !strings.contains(c.stderr, "X9405"))
	}
}

@(test)
test_cli_test_node_and_non_vitest_custom_runner_coverage_warnings :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, tmp_err := os.make_directory_temp("", "mimir-cli-cov-nonvitest-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	_cov_prov_write_file(t, tmp_dir, {".git", "HEAD"}, "ref: refs/heads/main\n", alloc)
	_cov_prov_write_file(t, tmp_dir, {"src", "math.mjs"}, "export function add(a, b) { return a + b; }\n", alloc)
	_cov_prov_write_file(
		t,
		tmp_dir,
		{"src", "math.test.mjs"},
		"import test from 'node:test';\nimport assert from 'node:assert/strict';\nimport { add } from './math.mjs';\ntest('adds', () => { assert.equal(add(1, 2), 3); });\n",
		alloc,
	)

	NODE_BASE_CFG :: `[workspace]
include = ["src/**"]
ignore = [".git/**", "node_modules/**", ".mimir/**"]
respect_gitignore = true
threads = 1
`
	_cov_prov_write_file(t, tmp_dir, {"mimir.toml"}, NODE_BASE_CFG, alloc)

	// 1. `--runner node --coverage` with `v8` / `istanbul` emits the exact `--runner node` X9405 warning
	//    BOTH when `@vitest/coverage-*` is uninstalled AND when it IS installed in `node_modules`!
	for installed in ([?]bool{false, true}) {
		if installed {
			_cov_prov_write_file(t, tmp_dir, {"node_modules", "@vitest", "coverage-v8", "package.json"}, `{"name":"@vitest/coverage-v8","version":"2.0.0"}`, alloc)
			_cov_prov_write_file(t, tmp_dir, {"node_modules", "@vitest", "coverage-istanbul", "package.json"}, `{"name":"@vitest/coverage-istanbul","version":"2.0.0"}`, alloc)
		}

		for prov in ([?]string{"v8", "istanbul"}) {
			c := _cov_prov_run_capture({"test", "--runner", "node", "--coverage", "--coverage-provider", prov, "--json", "src/math.test.mjs"}, tmp_dir, alloc)
			defer _cov_prov_capture_destroy(&c)
			testing.expectf(t, c.code == .Ok, "node --coverage (%s, installed=%v) failed: out=%s err=%s", prov, installed, c.stdout, c.stderr)
			testing.expect(t, strings.contains(c.stderr, "X9405: coverage provider '"), "node runner must emit X9405 warning for v8/istanbul")
			testing.expect(t, strings.contains(c.stderr, "not supported with '--runner node'"))
			testing.expect(t, !strings.contains(c.stderr, "not installed in node_modules"), "node runner warning must not depend on node_modules")
			testing.expect(t, strings.contains(c.stdout, `"type":"coverage_summary"`))
			testing.expect(t, strings.contains(c.stdout, `"provider":"mimir-v8"`))
		}

		// With default / `mimir-v8` / `auto`, `--runner node --coverage` emits ZERO X9405 warnings!
		c_ok := _cov_prov_run_capture({"test", "--runner", "node", "--coverage", "--json", "src/math.test.mjs"}, tmp_dir, alloc)
		defer _cov_prov_capture_destroy(&c_ok)
		testing.expectf(t, c_ok.code == .Ok, "node default --coverage failed: out=%s err=%s", c_ok.stdout, c_ok.stderr)
		testing.expect(t, !strings.contains(c_ok.stderr, "X9405"))
		testing.expect(t, strings.contains(c_ok.stdout, `"provider":"mimir-v8"`))
	}

	// 2. Non-Vitest custom runner + `--coverage`: emits X9405 unsupported warning, skips creating cov_sb,
	//    does NOT set NODE_V8_COVERAGE, and exits 0 cleanly!
	_cov_prov_write_file(
		t,
		tmp_dir,
		{"custom-runner.mjs"},
		"import fs from 'node:fs';\nimport path from 'node:path';\nfs.writeFileSync(path.join(process.cwd(), 'custom-env.json'), JSON.stringify({ hasNodeV8Cov: Boolean(process.env.NODE_V8_COVERAGE) }));\nprocess.exit(0);\n",
		alloc,
	)
	CUSTOM_CFG :: NODE_BASE_CFG + `
[test]
runner = "custom"
runner_cmd = ["node", "custom-runner.mjs"]
coverage_provider = "v8"
`
	_cov_prov_write_file(t, tmp_dir, {"mimir.toml"}, CUSTOM_CFG, alloc)

	{
		c := _cov_prov_run_capture({"test", "--coverage", "--json"}, tmp_dir, alloc)
		defer _cov_prov_capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "non-vitest custom runner --coverage failed: out=%s err=%s", c.stdout, c.stderr)
		testing.expect(t, strings.contains(c.stderr, "X9405: coverage is not supported with non-Vitest custom runners; continuing without coverage"))
		testing.expect(t, !strings.contains(c.stderr, "not installed in node_modules"))
		testing.expect(t, !strings.contains(c.stdout, `"type":"coverage_summary"`))

		env_path, je_err := os.join_path({tmp_dir, "custom-env.json"}, alloc)
		testing.expect_value(t, je_err, mem.Allocator_Error.None)
		defer delete(env_path, alloc)
		raw_env, re_err := os.read_entire_file(env_path, alloc)
		testing.expect_value(t, re_err, nil)
		defer delete(raw_env, alloc)
		testing.expect(t, strings.contains(string(raw_env), `"hasNodeV8Cov":false`))
	}
}

// Unit test for Bug 3 (`node --test` TAP v13 parser):
// Verifies BOTH authoritative trailing summary parsing + nested describe/it YAML failure extraction
// AND fallback counting when trailing summary lines are absent.
@(test)
test_node_tap_parser_nested_describe_it_and_fallback :: proc(t: ^testing.T) {
	alloc := context.allocator

	tap_arena: arena.Arena
	testing.expect_value(t, arena.init(&tap_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 256 * mem.Kilobyte,
	}), nil)
	defer arena.destroy(&tap_arena)

	// 1. Nested describe/it with pass, skip, todo, failing assertion, and authoritative summary.
	nested_tap := strings.join({
		"TAP version 13",
		"# Subtest: outer suite",
		"    # Subtest: passes simple",
		"    ok 1 - passes simple",
		"      ---",
		"      duration_ms: 0.5",
		"      type: 'test'",
		"      ...",
		"    # Subtest: skips case",
		"    ok 2 - skips case # SKIP not ready",
		"      ---",
		"      duration_ms: 0.1",
		"      type: 'test'",
		"      ...",
		"    # Subtest: todo case",
		"    not ok 3 - todo case # TODO",
		"      ---",
		"      duration_ms: 0.2",
		"      type: 'test'",
		"      ...",
		"    # Subtest: inner suite",
		"        # Subtest: fails assertion",
		"        not ok 1 - fails assertion",
		"          ---",
		"          duration_ms: 0.3",
		"          type: 'test'",
		"          location: '/repo/src/math.test.mjs:15:5'",
		"          failureType: 'testCodeFailure'",
		"          error: |-",
		"            Expected values to be strictly equal:",
		"            ",
		"            4 !== 5",
		"          code: 'ERR_ASSERTION'",
		"          name: 'AssertionError'",
		"          expected: 5",
		"          actual: 4",
		"          stack: |-",
		"            TestContext.<anonymous> (file:///repo/src/math.test.mjs:16:14)",
		"            Test.runInAsyncScope (node:async_hooks:214:14)",
		"          ...",
		"        # Subtest: passes inner",
		"        ok 2 - passes inner",
		"          ---",
		"          duration_ms: 0.1",
		"          type: 'test'",
		"          ...",
		"        1..2",
		"    not ok 4 - inner suite",
		"      ---",
		"      duration_ms: 0.5",
		"      type: 'suite'",
		"      failureType: 'subtestsFailed'",
		"      error: '1 subtest failed'",
		"      ...",
		"    1..4",
		"not ok 1 - outer suite",
		"  ---",
		"  duration_ms: 1.5",
		"  type: 'suite'",
		"  failureType: 'subtestsFailed'",
		"  error: '1 subtest failed'",
		"  ...",
		"# Subtest: passing suite",
		"    # Subtest: works",
		"    ok 1 - works",
		"      ---",
		"      type: 'test'",
		"      ...",
		"    1..1",
		"ok 2 - passing suite",
		"  ---",
		"  type: 'suite'",
		"  ...",
		"1..2",
		"# tests 6",
		"# suites 3",
		"# pass 3",
		"# fail 1",
		"# cancelled 0",
		"# skipped 1",
		"# todo 1",
	}, "\n", alloc)
	defer delete(nested_tap, alloc)

	res := test_core.Test_Run_Result{runner = .Node}
	_parse_node_tap_report(&tap_arena, nested_tap, "/repo", &res, alloc)
	testing.expect(t, res.report_valid, "report_valid must be true")
	testing.expect_value(t, res.passed, 3)
	testing.expect_value(t, res.failed, 1)
	testing.expect_value(t, res.skipped, 1)
	testing.expect_value(t, res.todo, 1)
	testing.expect_value(t, res.total, 6)
	testing.expect_value(t, res.suites_total, 3)
	testing.expect_value(t, res.suites_passed, 1)
	testing.expect_value(t, res.suites_failed, 2)
	testing.expect_value(t, len(res.failures), 1)
	if len(res.failures) == 1 {
		f := res.failures[0]
		testing.expect_value(t, f.file, "src/math.test.mjs")
		testing.expect_value(t, f.line, u32(15))
		testing.expect_value(t, f.col, u32(5))
		testing.expect_value(t, f.suite, "outer suite > inner suite")
		testing.expect_value(t, f.name, "fails assertion")
		testing.expect_value(t, f.kind, test_core.Failure_Kind.Assertion)
		testing.expect_value(t, f.expected, "5")
		testing.expect_value(t, f.got, "4")
		testing.expect(t, strings.contains(f.message, "4 !== 5"), "failure message captures AssertionError details")
		testing.expect_value(t, len(f.frames), 1)
		if len(f.frames) == 1 {
			testing.expect_value(t, f.frames[0].file, "src/math.test.mjs")
			testing.expect_value(t, f.frames[0].line, u32(16))
			testing.expect_value(t, f.frames[0].col, u32(14))
		}
	}

	// 2. Fallback mode (TAP without trailing `# tests` / `# pass` summary block).
	fallback_tap := strings.join({
		"TAP version 13",
		"# Subtest: groupA",
		"    ok 1 - first",
		"    ok 2 - second # SKIP",
		"    not ok 3 - third",
		"      ---",
		"      error: 'boom'",
		"      ...",
		"    1..3",
		"not ok 1 - groupA",
		"  ---",
		"  failureType: 'subtestsFailed'",
		"  ...",
		"1..1",
	}, "\n", alloc)
	defer delete(fallback_tap, alloc)

	arena.reset(&tap_arena)
	fb_res := test_core.Test_Run_Result{runner = .Node}
	_parse_node_tap_report(&tap_arena, fallback_tap, "/repo", &fb_res, alloc)
	testing.expect(t, fb_res.report_valid)
	testing.expect_value(t, fb_res.passed, 1)
	testing.expect_value(t, fb_res.failed, 1)
	testing.expect_value(t, fb_res.skipped, 1)
	testing.expect_value(t, fb_res.total, 3)
	testing.expect_value(t, fb_res.suites_total, 1)
	testing.expect_value(t, fb_res.suites_passed, 0)
	testing.expect_value(t, fb_res.suites_failed, 1)
	testing.expect_value(t, len(fb_res.failures), 1)
	if len(fb_res.failures) == 1 {
		testing.expect_value(t, fb_res.failures[0].suite, "groupA")
		testing.expect_value(t, fb_res.failures[0].name, "third")
		testing.expect_value(t, fb_res.failures[0].message, "boom")
	}
}

// Live Node v22 E2E test for Bug 3:
// Executes real `mimir test --runner node --coverage --json` (and compact output) on real
// `node:test` files with nested `describe()` + `it()` (passing, skipped, AND failing cases!)
// verifying exact `passed`, `failed`, `skipped`, `total`, `suites`, failure diagnostics, and coverage!
@(test)
test_cli_test_node_runner_nested_describe_it_e2e :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux && ODIN_OS != .Darwin {
		return
	}
	alloc := context.allocator

	tmp_dir, tmp_err := os.make_directory_temp("", "mimir-cli-node-tap-e2e-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	_cov_prov_write_file(t, tmp_dir, {".git", "HEAD"}, "ref: refs/heads/main\n", alloc)
	_cov_prov_write_file(t, tmp_dir, {"mimir.toml"}, `[workspace]
include = ["src/**"]
ignore = [".git/**", "node_modules/**", ".mimir/**"]
respect_gitignore = true
threads = 1
`, alloc)

	_cov_prov_write_file(t, tmp_dir, {"src", "calc.mjs"}, `export function add(a, b) {
  return a + b;
}
export function mul(a, b) {
  return a * b;
}
export function unusedSub(a, b) {
  return a - b;
}
`, alloc)

	// Case 1: All passing + 1 skipped inside nested `describe()` -> `it()` suites.
	_cov_prov_write_file(t, tmp_dir, {"src", "pass.test.mjs"}, `import { describe, it } from 'node:test';
import assert from 'node:assert/strict';
import { add, mul } from './calc.mjs';

describe('calc', () => {
  it('adds numbers', () => {
    assert.equal(add(2, 3), 5);
  });
  it('skips pending case', { skip: true }, () => {
    assert.equal(add(1, 1), 999);
  });
  describe('multiply', () => {
    it('multiplies numbers', () => {
      assert.equal(mul(3, 4), 12);
    });
  });
});
`, alloc)

	{
		c := _cov_prov_run_capture({"test", "--runner", "node", "--coverage", "--json", "src/pass.test.mjs"}, tmp_dir, alloc)
		defer _cov_prov_capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "node pass run failed: out=%s err=%s", c.stdout, c.stderr)
		testing.expectf(t, strings.contains(c.stdout, `"passed":2`), "expected passed=2, got: %s", c.stdout)
		testing.expectf(t, strings.contains(c.stdout, `"failed":0`), "expected failed=0, got: %s", c.stdout)
		testing.expectf(t, strings.contains(c.stdout, `"skipped":1`), "expected skipped=1, got: %s", c.stdout)
		testing.expectf(t, strings.contains(c.stdout, `"total":3`), "expected total=3, got: %s", c.stdout)
		testing.expectf(t, strings.contains(c.stdout, `"suites_passed":2`), "expected suites_passed=2, got: %s", c.stdout)
		testing.expectf(t, strings.contains(c.stdout, `"suites_total":2`), "expected suites_total=2, got: %s", c.stdout)
		testing.expectf(t, strings.contains(c.stdout, `"type":"coverage_summary"`), "expected coverage_summary, got: %s", c.stdout)
		testing.expectf(t, strings.contains(c.stdout, `"name":"unusedSub","line":7`), "expected exact unusedSub@L7, got: %s", c.stdout)
	}

	// Compact output check on passing nested suites!
	{
		c := _cov_prov_run_capture({"test", "--runner", "node", "src/pass.test.mjs"}, tmp_dir, alloc)
		defer _cov_prov_capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "node compact pass run failed: out=%s err=%s", c.stdout, c.stderr)
		testing.expectf(
			t,
			strings.contains(c.stdout, "test: pass passed=2 failed=0 skipped=1 total=3 suites=2/2"),
			"expected exact compact summary, got: %s",
			c.stdout,
		)
	}

	// Case 2: Mixed pass + skip + failing assertion inside nested `describe()` -> `it()`!
	_cov_prov_write_file(t, tmp_dir, {"src", "mixed.test.mjs"}, `import { describe, it } from 'node:test';
import assert from 'node:assert/strict';
import { add } from './calc.mjs';

describe('calc mixed', () => {
  it('passes', () => {
    assert.equal(add(1, 2), 3);
  });
  it('skipped case', { skip: true }, () => {
    assert.equal(1, 2);
  });
  describe('edge cases', () => {
    it('fails assertion cleanly', () => {
      assert.equal(add(2, 2), 5);
    });
  });
});

describe('passing sibling suite', () => {
  it('passes sibling', () => {
    assert.equal(add(5, 5), 10);
  });
});
`, alloc)

	{
		c := _cov_prov_run_capture({"test", "--runner", "node", "--coverage", "--json", "src/mixed.test.mjs"}, tmp_dir, alloc)
		defer _cov_prov_capture_destroy(&c)
		testing.expectf(t, c.code == .Diag_Error, "expected Diag_Error on failing node test, got %v out=%s err=%s", c.code, c.stdout, c.stderr)
		testing.expectf(t, strings.contains(c.stdout, `"type":"test_failure"`), "expected test_failure JSONL record, got: %s", c.stdout)
		testing.expectf(t, strings.contains(c.stdout, `"suite":"calc mixed > edge cases"`), "expected nested suite path, got: %s", c.stdout)
		testing.expectf(t, strings.contains(c.stdout, `"name":"fails assertion cleanly"`), "expected failing test name, got: %s", c.stdout)
		testing.expectf(t, strings.contains(c.stdout, `"kind":"assertion"`), "expected assertion failure kind, got: %s", c.stdout)
		testing.expectf(t, strings.contains(c.stdout, `"expected":"5"`), "expected expected=5, got: %s", c.stdout)
		testing.expectf(t, strings.contains(c.stdout, `"got":"4"`), "expected got=4, got: %s", c.stdout)
		testing.expectf(t, strings.contains(c.stdout, `"status":"fail"`), "expected status=fail, got: %s", c.stdout)
		testing.expectf(t, strings.contains(c.stdout, `"passed":2`), "expected passed=2, got: %s", c.stdout)
		testing.expectf(t, strings.contains(c.stdout, `"failed":1`), "expected failed=1, got: %s", c.stdout)
		testing.expectf(t, strings.contains(c.stdout, `"skipped":1`), "expected skipped=1, got: %s", c.stdout)
		testing.expectf(t, strings.contains(c.stdout, `"total":4`), "expected total=4, got: %s", c.stdout)
		testing.expectf(t, strings.contains(c.stdout, `"suites_passed":1`), "expected suites_passed=1, got: %s", c.stdout)
		testing.expectf(t, strings.contains(c.stdout, `"suites_failed":2`), "expected suites_failed=2, got: %s", c.stdout)
		testing.expectf(t, strings.contains(c.stdout, `"suites_total":3`), "expected suites_total=3, got: %s", c.stdout)
		testing.expectf(t, strings.contains(c.stdout, `"type":"coverage_summary"`), "expected coverage_summary even on failing test, got: %s", c.stdout)
	}
}

// Regression test for Lab 5 #4, Lab 5 #8, Lab 1 #7, Lab 1 #8:
// 1. `mimir test --runner node` honors `[test] setup_files` via `--import ./<file>`.
// 2. Automatically enables `--experimental-transform-types` so TS `enum` / `const enum` run cleanly.
// 3. `--coverage` applies V8 `source-map-cache` on transformed TS files (zero line shift on executed functions!).
// 4. Module-load failure attaches real Node stderr message + file/line/frames instead of opaque `"test failed"`.
@(test)
test_cli_test_node_runner_setup_files_ts_enum_and_stderr :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux && ODIN_OS != .Darwin {
		return
	}
	alloc := context.allocator

	tmp_dir, tmp_err := os.make_directory_temp("", "mimir-cli-node-ts-setup-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	_cov_prov_write_file(t, tmp_dir, {".git", "HEAD"}, "ref: refs/heads/main\n", alloc)
	_cov_prov_write_file(t, tmp_dir, {"package.json"}, `{"type":"module"}`, alloc)
	_cov_prov_write_file(t, tmp_dir, {"mimir.toml"}, `[workspace]
include = ["src/**", "scripts/**", "tests/**"]
ignore = [".git/**", "node_modules/**", ".mimir/**"]
respect_gitignore = true
threads = 1

[test]
runner = "node"
coverage_provider = "mimir-v8"
setup_files = ["scripts/alias-hook.mjs"]
`, alloc)

	// Setup hook resolving `@app/events` -> `src/events.ts`.
	_cov_prov_write_file(t, tmp_dir, {"scripts", "alias-hook.mjs"}, `import { registerHooks } from "node:module";
import { dirname, resolve } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";

const root = resolve(dirname(fileURLToPath(import.meta.url)), "..");
registerHooks({
  resolve(specifier, context, nextResolve) {
    if (specifier === "@app/events") {
      return { url: pathToFileURL(resolve(root, "src", "events.ts")).href, shortCircuit: true };
    }
    return nextResolve(specifier, context);
  },
});
`, alloc)

	// TS file containing `enum`, `const enum`, one executed function, and one unexecuted function!
	_cov_prov_write_file(t, tmp_dir, {"src", "events.ts"}, `export enum Priority {
  Low = 1,
  High = 2,
}

export const enum Outcome {
  Ok = 0,
  Fail = 1,
}

export function describePriority(p: Priority): string {
  return p === Priority.High ? "high" : "low";
}

export function neverCalledOutcome(o: Outcome): string {
  return o === Outcome.Ok ? "ok" : "fail";
}
`, alloc)

	_cov_prov_write_file(t, tmp_dir, {"tests", "events.test.ts"}, `import { describe, it } from "node:test";
import assert from "node:assert/strict";
import { Priority, Outcome, describePriority } from "@app/events";

describe("events", () => {
  it("resolves alias hook and executes TS enum", () => {
    assert.equal(describePriority(Priority.High), "high");
    assert.equal(Outcome.Ok, 0);
  });
});
`, alloc)

	// 1. Run with `--runner node --coverage --json`: MUST pass via setup_files + transform-types,
	//    and coverage MUST mark `describePriority` covered & `neverCalledOutcome@L15` uncovered!
	{
		c := _cov_prov_run_capture({"test", "--runner", "node", "--coverage", "--json", "tests/events.test.ts"}, tmp_dir, alloc)
		defer _cov_prov_capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "node setup_files + enum test failed: out=%s err=%s", c.stdout, c.stderr)
		testing.expectf(t, strings.contains(c.stdout, `"passed":1`), "expected passed=1, got: %s", c.stdout)
		testing.expectf(t, strings.contains(c.stdout, `"type":"coverage_summary"`), "expected coverage_summary, got: %s", c.stdout)
		testing.expectf(t, !strings.contains(c.stdout, `"describePriority"`), "executed describePriority must NOT be reported uncovered, got: %s", c.stdout)
		testing.expectf(t, strings.contains(c.stdout, `"name":"neverCalledOutcome","line":15`), "expected exact neverCalledOutcome@L15, got: %s", c.stdout)
	}

	// 2. Module-load failure test (missing import): MUST surface real ERR_MODULE_NOT_FOUND instead of opaque "test failed"!
	_cov_prov_write_file(t, tmp_dir, {"tests", "broken.test.ts"}, `import { missing } from "./does-not-exist.ts";
console.log(missing);
`, alloc)
	{
		c := _cov_prov_run_capture({"test", "--runner", "node", "--json", "tests/broken.test.ts"}, tmp_dir, alloc)
		defer _cov_prov_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		testing.expectf(t, strings.contains(c.stdout, `"type":"test_failure"`), "expected test_failure JSONL, got: %s", c.stdout)
		testing.expectf(t, strings.contains(c.stdout, "ERR_MODULE_NOT_FOUND"), "expected real Node ERR_MODULE_NOT_FOUND in failure message, got: %s", c.stdout)
		testing.expectf(t, !strings.contains(c.stdout, `"message":"test failed"`), "must NOT emit opaque 'test failed', got: %s", c.stdout)
	}
}
