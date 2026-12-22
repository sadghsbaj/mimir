#+vet explicit-allocators
package mimir_cli

import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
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
