package test_core

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"
import "mimir:arena"
import json "../../json"

@(private = "file")
_make_temp_test_dir :: proc(prefix: string, alloc: mem.Allocator) -> (string, bool) {
	tmp, terr := os.temp_directory(alloc)
	if terr != nil {
		return "", false
	}
	defer delete(tmp, alloc)
	name := fmt.aprintf("%s-%d", prefix, current_pid(), allocator = alloc)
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

@(test)
test_diag_code_partition :: proc(t: ^testing.T) {
	testing.expect(t, is_test_core_diag_code(DIAG_X_TEST_RUNNER_NOT_FOUND), "9401 in partition")
	testing.expect(t, is_test_core_diag_code(DIAG_X_TEST_RUNNER_FAILED), "9402 in partition")
	testing.expect(t, is_test_core_diag_code(DIAG_X_TEST_TIMEOUT), "9403 in partition")
	testing.expect(t, is_test_core_diag_code(DIAG_X_TEST_REPORT_INVALID), "9404 in partition")
	testing.expect(t, is_test_core_diag_code(DIAG_X_TEST_COV_FAILED), "9405 in partition")
	testing.expect(t, !is_test_core_diag_code(9399), "9399 outside partition")
	testing.expect(t, !is_test_core_diag_code(9450), "9450 outside partition")
}

@(test)
test_pgid_large_stdio_no_deadlock_and_env :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux && ODIN_OS != .Darwin {
		return
	}
	alloc := context.allocator
	dir, ok := _make_temp_test_dir("mimir-tcore-stdio", alloc)
	testing.expect(t, ok, "create temp dir")
	if !ok {
		return
	}
	defer {
		_ = os.remove_all(dir)
		delete(dir, alloc)
	}

	out_log, _ := _join_path_alloc(dir, "out.log", alloc)
	defer delete(out_log, alloc)
	err_log, _ := _join_path_alloc(dir, "err.log", alloc)
	defer delete(err_log, alloc)

	// Emit > 128 KiB to stdout (double Linux 64 KiB pipe buffer) + env check + stderr.
	argv := [3]string{
		"/bin/sh",
		"-c",
		`printf 'ENV=%s\n' "$MIMIR_TEST_MARKER"; dd if=/dev/zero bs=1024 count=140 2>/dev/null | tr '\0' 'A'; echo "err-marker" >&2`,
	}
	envs := [1]Env_Var{{key = "MIMIR_TEST_MARKER", value = "ok-42"}}
	res := run_command_with_pgid_timeout(Proc_Options{
		argv          = argv[:],
		working_dir   = dir,
		env_overrides = envs[:],
		stdout_path   = out_log,
		stderr_path   = err_log,
		timeout_ms    = 5000,
	}, alloc)

	testing.expect_value(t, res.err, Proc_Error.None)
	testing.expect(t, res.exited, "child exited cleanly")
	testing.expect(t, !res.timed_out, "did not time out")
	testing.expect_value(t, res.exit_code, 0)

	out_bytes, rerr1 := os.read_entire_file(out_log, alloc)
	testing.expect(t, rerr1 == nil, "read stdout log")
	defer delete(out_bytes, alloc)
	testing.expect(t, strings.has_prefix(string(out_bytes), "ENV=ok-42\n"), "env override propagated")
	testing.expect(t, len(out_bytes) > 130_000, "full >128KiB stdout captured without deadlock")

	err_bytes, rerr2 := os.read_entire_file(err_log, alloc)
	testing.expect(t, rerr2 == nil, "read stderr log")
	defer delete(err_bytes, alloc)
	testing.expect(t, strings.contains(string(err_bytes), "err-marker"), "stderr captured")
}

@(test)
test_pgid_timeout_kills_entire_process_group_including_grandchildren :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux && ODIN_OS != .Darwin {
		return
	}
	alloc := context.allocator
	dir, ok := _make_temp_test_dir("mimir-tcore-pgid", alloc)
	testing.expect(t, ok, "create temp dir")
	if !ok {
		return
	}
	defer {
		_ = os.remove_all(dir)
		delete(dir, alloc)
	}

	pid_file, _ := _join_path_alloc(dir, "grandchild.pid", alloc)
	defer delete(pid_file, alloc)
	out_log, _ := _join_path_alloc(dir, "out.log", alloc)
	defer delete(out_log, alloc)

	// Trap SIGTERM in the shell leader AND spawn two background `sleep 60` grandchildren,
	// recording the first grandchild's PID. Only PGID SIGKILL escalation can clean the whole tree!
	script := fmt.aprintf(
		`trap '' TERM; sleep 60 & p1=$!; echo "$p1" > %s; sleep 60 & wait`,
		pid_file,
		allocator = alloc,
	)
	defer delete(script, alloc)

	argv := [3]string{"/bin/sh", "-c", script}
	res := run_command_with_pgid_timeout(Proc_Options{
		argv          = argv[:],
		working_dir   = dir,
		stdout_path   = out_log,
		stderr_path   = out_log,
		timeout_ms    = 250,
		kill_grace_ms = 60,
	}, alloc)

	testing.expect_value(t, res.err, Proc_Error.Timeout)
	testing.expect(t, res.timed_out, "timed_out must be true")
	testing.expect(t, res.exited, "leader must be reaped synchronously")
	testing.expect(t, res.pgid > 0, "pgid recorded")
	testing.expect(t, res.elapsed_ms < 3000, "must not hang waiting on sleep 60")

	// Verify grandchild was actually spawned AND is now 100% dead.
	pid_bytes, perr := os.read_entire_file(pid_file, alloc)
	testing.expect(t, perr == nil, "grandchild pid file written before timeout")
	if perr == nil {
		defer delete(pid_bytes, alloc)
		gc_str := strings.trim_space(string(pid_bytes))
		gc_pid, gc_ok := strconv.parse_i64_of_base(gc_str, 10)
		testing.expect(t, gc_ok && gc_pid > 0, "valid grandchild PID parsed")
		testing.expect(t, !pid_is_alive(gc_pid), "grandchild process must be killed with process group")
	}
	testing.expect(t, !pgid_is_alive(res.pgid), "entire process group must be dead")
}

@(test)
test_pgid_missing_executable :: proc(t: ^testing.T) {
	alloc := context.allocator
	argv := [1]string{"/nonexistent/path/mimir-does-not-exist-99999"}
	res := run_command_with_pgid_timeout(Proc_Options{
		argv       = argv[:],
		timeout_ms = 1000,
	}, alloc)
	testing.expect_value(t, res.err, Proc_Error.Executable_Not_Found)

	// Also exercise PATH resolution with leak tracking enabled.
	when ODIN_OS == .Linux || ODIN_OS == .Darwin {
		sh_argv := [3]string{"sh", "-c", "exit 0"}
		r2 := run_command_with_pgid_timeout(Proc_Options{
			argv       = sh_argv[:],
			timeout_ms = 2000,
		}, alloc)
		testing.expect_value(t, r2.err, Proc_Error.None)
		testing.expect_value(t, r2.exit_code, 0)
	}
}

@(test)
test_runner_discovery_and_coverage_provider_walk :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux && ODIN_OS != .Darwin {
		return
	}
	alloc := context.allocator
	root, ok := _make_temp_test_dir("mimir-tcore-disc", alloc)
	testing.expect(t, ok, "create root")
	if !ok {
		return
	}
	defer {
		_ = os.remove_all(root)
		delete(root, alloc)
	}

	sub_pkg, _ := _join_path_alloc(root, "packages/web", alloc)
	defer delete(sub_pkg, alloc)
	_ = os.make_directory_all(sub_pkg)

	// 1. Empty project -> Runner_Not_Found with actionable hint, Mimir_V8 fallback coverage.
	missing_spec, missing_err := discover_runner(Run_Options{project_root = sub_pkg}, alloc)
	testing.expect_value(t, missing_err, Discovery_Error.Runner_Not_Found)
	testing.expect(t, len(missing_spec.hint) > 0, "actionable hint present")
	testing.expect_value(t, detect_installed_coverage_provider(sub_pkg, alloc), Coverage_Provider_Kind.None)
	testing.expect_value(t, select_coverage_provider(sub_pkg, .None, alloc), Coverage_Provider_Kind.Mimir_V8)

	// 2. Explicit runner_cmd override wins immediately.
	custom_cmd := [2]string{"/bin/echo", "custom"}
	custom_spec, custom_err := discover_runner(Run_Options{
		project_root = sub_pkg,
		runner_cmd   = custom_cmd[:],
	}, alloc)
	defer runner_spec_destroy(&custom_spec)
	testing.expect_value(t, custom_err, Discovery_Error.None)
	testing.expect_value(t, custom_spec.kind, Runner_Kind.Custom)
	testing.expect_value(t, len(custom_spec.argv), 2)
	testing.expect_value(t, custom_spec.argv[0], "/bin/echo")

	// 3. Create executable `root/node_modules/.bin/vitest` and `@vitest/coverage-v8/package.json`.
	bin_dir, _ := _join_path_alloc(root, "node_modules/.bin", alloc)
	defer delete(bin_dir, alloc)
	_ = os.make_directory_all(bin_dir)

	vitest_bin, _ := _join_path_alloc(bin_dir, "vitest", alloc)
	defer delete(vitest_bin, alloc)
	_ = os.write_entire_file(vitest_bin, "#!/bin/sh\nexit 0\n")
	_ = os.chmod(vitest_bin, os.perm(0o755))

	cov_dir, _ := _join_path_alloc(root, "node_modules/@vitest/coverage-v8", alloc)
	defer delete(cov_dir, alloc)
	_ = os.make_directory_all(cov_dir)
	cov_pkg, _ := _join_path_alloc(cov_dir, "package.json", alloc)
	defer delete(cov_pkg, alloc)
	_ = os.write_entire_file(cov_pkg, `{"name":"@vitest/coverage-v8"}`)

	found_spec, found_err := discover_runner(Run_Options{project_root = sub_pkg}, alloc)
	defer runner_spec_destroy(&found_spec)
	testing.expect_value(t, found_err, Discovery_Error.None)
	testing.expect_value(t, found_spec.kind, Runner_Kind.Vitest)
	testing.expect_value(t, len(found_spec.argv), 1)
	testing.expect(t, strings.has_suffix(found_spec.argv[0], "node_modules/.bin/vitest"), "walked upward to vitest bin")
	testing.expect_value(t, found_spec.coverage_provider, Coverage_Provider_Kind.Vitest_V8)
	testing.expect_value(t, select_coverage_provider(sub_pkg, .None, alloc), Coverage_Provider_Kind.Vitest_V8)
}

@(test)
test_sandbox_gitignore_stale_sweep_and_readonly_fallback :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux && ODIN_OS != .Darwin {
		return
	}
	alloc := context.allocator
	root, ok := _make_temp_test_dir("mimir-tcore-sb", alloc)
	testing.expect(t, ok, "create root")
	if !ok {
		return
	}
	defer {
		_ = os.remove_all(root)
		delete(root, alloc)
	}

	cache_dir, _ := _join_path_alloc(root, ".mimir/cache", alloc)
	defer delete(cache_dir, alloc)
	test_dir, _ := _join_path_alloc(cache_dir, "test", alloc)
	defer delete(test_dir, alloc)
	_ = os.make_directory_all(test_dir)

	// Plant a dead-PID stale directory and a live-PID sibling directory.
	dead_dir, _ := _join_path_alloc(test_dir, "run-9999999-1", alloc)
	defer delete(dead_dir, alloc)
	_ = os.make_directory_all(dead_dir)
	dead_marker, _ := _join_path_alloc(dead_dir, "stale.txt", alloc)
	defer delete(dead_marker, alloc)
	_ = os.write_entire_file(dead_marker, "stale")

	live_name := fmt.aprintf("run-%d-999", current_pid(), allocator = alloc)
	defer delete(live_name, alloc)
	live_dir, _ := _join_path_alloc(test_dir, live_name, alloc)
	defer delete(live_dir, alloc)
	_ = os.make_directory_all(live_dir)

	sb, sb_ok := create_run_sandbox(cache_dir, root, alloc)
	testing.expect(t, sb_ok, "create sandbox")
	testing.expect(t, !sb.used_temp_fallback, "writable cache used directly")
	testing.expect(t, os.is_directory(sb.run_dir), "run_dir created")

	// Verify `.gitignore` has exact `"*\n"`.
	gi_path, _ := _join_path_alloc(cache_dir, ".gitignore", alloc)
	defer delete(gi_path, alloc)
	gi_bytes, gerr := os.read_entire_file(gi_path, alloc)
	testing.expect(t, gerr == nil, ".gitignore created")
	if gerr == nil {
		defer delete(gi_bytes, alloc)
		testing.expect_value(t, string(gi_bytes), "*\n")
	}

	// Verify stale dead-PID dir was swept while live-PID sibling survived.
	testing.expect(t, !os.exists(dead_dir), "dead-PID stale sandbox swept")
	testing.expect(t, os.is_directory(live_dir), "live-PID sibling sandbox preserved")

	saved_run_dir, _ := strings.clone(sb.run_dir, alloc)
	defer delete(saved_run_dir, alloc)
	destroy_run_sandbox(&sb)
	testing.expect(t, !os.exists(saved_run_dir), "destroy_run_sandbox removed run_dir")

	// Read-only cache fallback test (skip if running as root where chmod 0555 stays writable).
	if os.get_euid() != 0 {
		ro_cache, _ := _join_path_alloc(root, "ro-cache", alloc)
		defer delete(ro_cache, alloc)
		_ = os.make_directory_all(ro_cache)
		_ = os.chmod(ro_cache, os.perm(0o555))
		defer _ = os.chmod(ro_cache, os.perm(0o755))

		sb_ro, ro_ok := create_run_sandbox(ro_cache, root, alloc)
		testing.expect(t, ro_ok, "read-only cache falls back cleanly to temp_directory")
		testing.expect(t, sb_ro.used_temp_fallback, "used_temp_fallback must be true")
		testing.expect(t, os.is_directory(sb_ro.run_dir), "fallback run_dir created")
		destroy_run_sandbox(&sb_ro)
	}
}

@(test)
test_vitest_args_no_regex_escaping_for_bracket_paths :: proc(t: ^testing.T) {
	alloc := context.allocator
	base_argv := [1]string{"/repo/node_modules/.bin/vitest"}
	spec := Runner_Spec{
		kind = .Vitest,
		argv = base_argv[:],
	}
	targets := [3]string{
		"./src/routes/[slug]/+page.test.ts",
		"src\\routes\\(marketing)\\$hero.spec.ts",
		"src/lib/a+b.test.ts",
	}
	argv, ok := build_vitest_args(&spec, Run_Options{
		targets            = targets[:],
		filter             = "renders slug",
		max_workers        = 4,
		bail               = true,
		pass_with_no_tests = true,
		config_path        = "/tmp/vitest.cov.mjs",
		coverage_enabled   = true,
		coverage_provider  = .Vitest_V8,
		coverage_dir       = "/tmp/cov",
	}, "/tmp/vitest-report.json", alloc)
	testing.expect(t, ok, "build_vitest_args ok")
	defer _free_string_slice(argv, alloc)

	has_arg :: proc(list: []string, want: string) -> bool {
		for s in list {
			if s == want {
				return true
			}
		}
		return false
	}

	testing.expect(t, has_arg(argv, "run"), "has run subcommand")
	testing.expect(t, has_arg(argv, "--reporter=json"), "has json reporter")
	testing.expect(t, has_arg(argv, "--outputFile=/tmp/vitest-report.json"), "has outputFile")
	testing.expect(t, has_arg(argv, "--no-color"), "has --no-color")
	testing.expect(t, has_arg(argv, "--passWithNoTests"), "has --passWithNoTests")
	testing.expect(t, has_arg(argv, "--bail=1"), "has --bail=1")
	testing.expect(t, has_arg(argv, "-t"), "has -t")
	testing.expect(t, has_arg(argv, "renders slug"), "has filter value")
	testing.expect(t, has_arg(argv, "--maxWorkers=4"), "has --maxWorkers=4")
	testing.expect(t, has_arg(argv, "--config"), "has --config")
	testing.expect(t, has_arg(argv, "/tmp/vitest.cov.mjs"), "has config path")
	testing.expect(t, has_arg(argv, "--coverage.thresholds.lines=0"), "thresholds disabled")

	// CRITICAL Refinement 1: `[slug]`, `(marketing)`, `$hero`, `+` MUST NOT be regex-escaped!
	testing.expect(t, has_arg(argv, "src/routes/[slug]/+page.test.ts"), "raw [slug] path preserved verbatim")
	testing.expect(t, has_arg(argv, "src/routes/(marketing)/$hero.spec.ts"), "raw (marketing)/$hero path preserved verbatim")
	testing.expect(t, has_arg(argv, "src/lib/a+b.test.ts"), "raw a+b path preserved verbatim")
	testing.expect(t, !has_arg(argv, `src/routes/\[slug\]/\+page\.test\.ts`), "must NOT regex-escape targets")
}

@(test)
test_parse_vitest_report_failures_ansi_stack_and_suite_errors :: proc(t: ^testing.T) {
	alloc := context.allocator
	sample := `{
		"numTotalTestSuites": 3,
		"numPassedTestSuites": 1,
		"numFailedTestSuites": 2,
		"numTotalTests": 3,
		"numPassedTests": 1,
		"numFailedTests": 2,
		"numPendingTests": 0,
		"numTodoTests": 0,
		"success": false,
		"testResults": [
			{
				"name": "/repo/src/math.test.ts",
				"status": "failed",
				"message": "",
				"assertionResults": [
					{
						"ancestorTitles": ["math", "add"],
						"title": "adds positive numbers",
						"status": "passed",
						"failureMessages": []
					},
					{
						"ancestorTitles": ["math", "add"],
						"title": "handles overflow \uD800 lone surrogate",
						"status": "failed",
						"failureMessages": [
							"\u001b[31mAssertionError: expected 42 to deeply equal 99\u001b[39m\n    at internalHelper (node:internal/process/task_queues:95:5)\n    at runTest (/repo/node_modules/vitest/dist/chunks/runner.js:120:11)\n    at proxy (/repo/node_modules/@vitest/runner/dist/index.js:44:7)\n    at run (/repo/node_modules/tinypool/dist/worker.js:10:2)\n    at eval (/repo/node_modules/vite/dist/node/index.js:88:3)\n    at assert (/repo/node_modules/chai/index.js:51:9)\n    at computeSum (file:///repo/src/math.ts:12:8)\n    at Object.<anonymous> (/repo/src/math.test.ts:24:15)\n    at outerHelper (file:///repo/src/helper%20util.ts:7:3)\n    at fourthFrame (/repo/src/ignored_4th.ts:99:1)"
						]
					},
					{
						"ancestorTitles": ["diff"],
						"title": "multiline diff",
						"status": "failed",
						"location": {"line": 40, "column": 5},
						"failureMessages": [
							"\u001b[1mError: mismatch\u001b[0m\nExpected: \"alpha\"\nReceived: \"beta\"\n    at check (/repo/src/math.test.ts:40:5)"
						]
					}
				]
			},
			{
				"name": "/repo/src/broken.test.ts",
				"status": "failed",
				"message": "\u001b[31mTransform failed with 1 error:\u001b[39m\n/repo/src/broken.test.ts:3:10: ERROR: Unexpected token\n    at transform (/repo/node_modules/vite/dist/esbuild.js:12:3)\n    at load (/repo/src/broken.test.ts:3:10)",
				"assertionResults": []
			}
		]
	}`

	res, ok := parse_vitest_report(sample, "/repo", alloc)
	defer test_run_result_destroy(&res)

	testing.expect(t, ok, "report parsed cleanly including lone surrogate")
	testing.expect_value(t, res.status, Test_Status.Fail)
	testing.expect_value(t, res.passed, 1)
	testing.expect_value(t, res.failed, 2)
	testing.expect_value(t, res.suites_failed, 2)
	testing.expect_value(t, len(res.failures), 3)

	// Failure 0: ANSI stripped, Chai expected/got extracted, internal frames filtered, max 3 frames, location backfilled!
	f0 := res.failures[0]
	testing.expect_value(t, f0.file, "src/math.test.ts")
	testing.expect_value(t, f0.suite, "math > add")
	testing.expect_value(t, f0.kind, Failure_Kind.Assertion)
	testing.expect_value(t, f0.line, u32(24)) // Backfilled from matching file frame!
	testing.expect_value(t, f0.col, u32(15))
	testing.expect_value(t, f0.message, "AssertionError: expected 42 to deeply equal 99")
	testing.expect_value(t, f0.got, "42")
	testing.expect_value(t, f0.expected, "99")
	testing.expect_value(t, len(f0.frames), 3)
	testing.expect_value(t, f0.frames[0].file, "src/math.ts")
	testing.expect_value(t, f0.frames[0].func, "computeSum")
	testing.expect_value(t, f0.frames[1].file, "src/math.test.ts")
	testing.expect_value(t, f0.frames[2].file, "src/helper util.ts") // `%20` decoded & relativized!

	// Failure 1: Multiline Expected/Received + explicit location.
	f1 := res.failures[1]
	testing.expect_value(t, f1.line, u32(40))
	testing.expect_value(t, f1.col, u32(5))
	testing.expect_value(t, f1.expected, `"alpha"`)
	testing.expect_value(t, f1.got, `"beta"`)

	// Failure 2: Suite transform error (`assertionResults` empty).
	f2 := res.failures[2]
	testing.expect_value(t, f2.file, "src/broken.test.ts")
	testing.expect_value(t, f2.kind, Failure_Kind.Transform_Error)
	testing.expect_value(t, f2.name, "(suite)")
	testing.expect_value(t, f2.message, "Transform failed with 1 error:")
	testing.expect_value(t, len(f2.frames), 1)
	testing.expect_value(t, f2.frames[0].file, "src/broken.test.ts")
	testing.expect_value(t, f2.frames[0].line, u32(3))
}

@(test)
test_parse_vitest_report_invalid_json :: proc(t: ^testing.T) {
	alloc := context.allocator
	res, ok := parse_vitest_report("{not valid json", "/repo", alloc)
	defer test_run_result_destroy(&res)

	testing.expect(t, !ok, "invalid JSON must fail")
	testing.expect_value(t, res.status, Test_Status.Runner_Error)
	testing.expect_value(t, len(res.diagnostics), 1)
	testing.expect_value(t, res.diagnostics[0].code, DIAG_X_TEST_REPORT_INVALID)
}

@(test)
test_run_vitest_end_to_end_with_stub_runner :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux && ODIN_OS != .Darwin {
		return
	}
	alloc := context.allocator
	root, ok := _make_temp_test_dir("mimir-tcore-e2e", alloc)
	testing.expect(t, ok, "create root")
	if !ok {
		return
	}
	defer {
		_ = os.remove_all(root)
		delete(root, alloc)
	}

	bin_dir, _ := _join_path_alloc(root, "node_modules/.bin", alloc)
	defer delete(bin_dir, alloc)
	_ = os.make_directory_all(bin_dir)

	// Stub vitest binary that finds `--outputFile=...` and writes a passing JSON report.
	stub_bin, _ := _join_path_alloc(bin_dir, "vitest", alloc)
	defer delete(stub_bin, alloc)
	stub_script := `#!/bin/sh
out=""
for arg in "$@"; do
  case "$arg" in
    --outputFile=*) out="${arg#--outputFile=}" ;;
  esac
done
if [ -n "$out" ]; then
  printf '{"numTotalTestSuites":1,"numPassedTestSuites":1,"numFailedTestSuites":0,"numTotalTests":2,"numPassedTests":2,"numFailedTests":0,"numPendingTests":0,"numTodoTests":0,"success":true,"testResults":[{"name":"src/ok.test.ts","status":"passed","assertionResults":[]}]}' > "$out"
fi
exit 0
`
	_ = os.write_entire_file(stub_bin, stub_script)
	_ = os.chmod(stub_bin, os.perm(0o755))

	res := run_vitest(Run_Options{
		project_root = root,
		timeout_ms   = 5000,
	}, alloc)
	defer test_run_result_destroy(&res)

	testing.expect_value(t, res.status, Test_Status.Pass)
	testing.expect(t, res.report_valid, "report_valid must be true")
	testing.expect_value(t, res.passed, 2)
	testing.expect_value(t, res.failed, 0)
	testing.expect_value(t, res.suites_passed, 1)
}

@(test)
test_format_compact_and_strict_jsonl_golden :: proc(t: ^testing.T) {
	alloc := context.allocator
	sample := `{
		"numTotalTestSuites": 1,
		"numPassedTestSuites": 0,
		"numFailedTestSuites": 1,
		"numTotalTests": 2,
		"numPassedTests": 1,
		"numFailedTests": 1,
		"numPendingTests": 0,
		"numTodoTests": 0,
		"success": false,
		"testResults": [{
			"name": "/repo/src/quote.test.ts",
			"status": "failed",
			"assertionResults": [{
				"ancestorTitles": ["suite \"quoted\""],
				"title": "escapes \\ and \t and \u0007",
				"status": "failed",
				"location": {"line": 10, "column": 3},
				"failureMessages": ["AssertionError: expected \"a\\b\" to equal \"c\"\n    at fn (/repo/src/quote.test.ts:10:3)"]
			}]
		}]
	}`

	res, ok := parse_vitest_report(sample, "/repo", alloc)
	defer test_run_result_destroy(&res)
	testing.expect(t, ok, "parsed sample")

	changed := [1]string{"src/quote.ts"}
	impacted := [1]string{"src/quote.test.ts"}
	testing.expect(t, test_run_result_set_scope(&res, Scope_Summary{
		scope             = "affected",
		escalated         = false,
		changed_files     = changed[:],
		impacted_tests    = impacted[:],
	}), "set scope")

	// Compact output assertions.
	cb, _ := strings.builder_make(0, 512, alloc)
	defer strings.builder_destroy(&cb)
	format_run_result(strings.to_writer(&cb), &res, .Compact)
	compact := strings.to_string(cb)
	testing.expect(t, strings.contains(compact, "scope: affected changed=1 impacted=1"), "compact scope line")
	testing.expect(t, strings.contains(compact, "FAIL src/quote.test.ts:10:3"), "compact FAIL line")
	testing.expect(t, strings.contains(compact, "expected: \"c\" | got: \"a\\b\""), "compact diff line")
	testing.expect(t, strings.contains(compact, "test: fail passed=1 failed=1 skipped=0 total=2 suites=0/1"), "compact summary line")

	// Strict RFC 8259 JSONL validation via `packages/json` (`JSON_OPTIONS_STRICT`).
	jb, _ := strings.builder_make(0, 1024, alloc)
	defer strings.builder_destroy(&jb)
	format_run_result(strings.to_writer(&jb), &res, .Jsonl)
	jsonl := strings.to_string(jb)

	parse_arena: arena.Arena
	_ = arena.init(&parse_arena, arena.Arena_Options{mode = .Growing_VM, reserve_size = 512 * mem.Kilobyte})
	defer arena.destroy(&parse_arena)

	line_count := 0
	saw_failure := false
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
		line_count += 1
		arena.reset(&parse_arena)
		pr := json.parse_string(&parse_arena, line, nil, json.JSON_OPTIONS_STRICT)
		testing.expect(t, !pr.has_errors && pr.doc != nil && pr.doc.has_root, "JSONL line must be strict RFC 8259 JSON")
		if obj, o_ok := json.value_object(&pr.doc.root); o_ok {
			typ, _ := json.object_get_string(obj, "type")
			if typ == "test_failure" {
				saw_failure = true
			} else if typ == "test_summary" {
				saw_summary = true
				status_s, _ := json.object_get_string(obj, "status")
				testing.expect_value(t, status_s, "fail")
			}
		}
	}
	testing.expect_value(t, line_count, 2)
	testing.expect(t, saw_failure, "JSONL emitted test_failure")
	testing.expect(t, saw_summary, "JSONL emitted test_summary")

	// Verify invalid UTF-8 bytes in `write_json_string` are escaped as `\uFFFD` cleanly.
	bad_utf8_bytes := [4]u8{'a', 0xff, 0xfe, 'b'}
	ub, _ := strings.builder_make(0, 32, alloc)
	defer strings.builder_destroy(&ub)
	_ = write_json_string(strings.to_writer(&ub), string(bad_utf8_bytes[:]))
	testing.expect_value(t, strings.to_string(ub), `"a\uFFFD\uFFFDb"`)
}

@(test)
test_discovery_package_json_fallback_and_istanbul_provider :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux && ODIN_OS != .Darwin {
		return
	}
	alloc := context.allocator
	root, ok := _make_temp_test_dir("mimir-tcore-pkgjson", alloc)
	testing.expect(t, ok, "create root")
	if !ok {
		return
	}
	defer {
		_ = os.remove_all(root)
		delete(root, alloc)
	}

	// package.json references vitest in devDependencies, with NO node_modules/.bin/vitest,
	// plus `@vitest/coverage-istanbul` installed.
	pkg_path, _ := _join_path_alloc(root, "package.json", alloc)
	defer delete(pkg_path, alloc)
	_ = os.write_entire_file(pkg_path, `{"name":"demo","devDependencies":{"vitest":"^3.0.0"}}`)

	lock_path, _ := _join_path_alloc(root, "pnpm-lock.yaml", alloc)
	defer delete(lock_path, alloc)
	_ = os.write_entire_file(lock_path, "lockfileVersion: '9.0'\n")

	ist_dir, _ := _join_path_alloc(root, "node_modules/@vitest/coverage-istanbul", alloc)
	defer delete(ist_dir, alloc)
	_ = os.make_directory_all(ist_dir)
	ist_pkg, _ := _join_path_alloc(ist_dir, "package.json", alloc)
	defer delete(ist_pkg, alloc)
	_ = os.write_entire_file(ist_pkg, `{"name":"@vitest/coverage-istanbul"}`)

	testing.expect_value(t, detect_installed_coverage_provider(root, alloc), Coverage_Provider_Kind.Vitest_Istanbul)

	spec, err := discover_runner(Run_Options{project_root = root}, alloc)
	defer runner_spec_destroy(&spec)
	// If any of pnpm/npm/bunx is on PATH, discovery must resolve a fallback command cleanly.
	if err == .None {
		testing.expect_value(t, spec.kind, Runner_Kind.Vitest)
		testing.expect(t, len(spec.argv) >= 2, "package manager exec argv has >= 2 tokens")
		testing.expect_value(t, spec.argv[len(spec.argv) - 1], "vitest")
		testing.expect_value(t, spec.coverage_provider, Coverage_Provider_Kind.Vitest_Istanbul)
	}
}

@(test)
test_run_vitest_timeout_and_missing_report_diagnostics :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux && ODIN_OS != .Darwin {
		return
	}
	alloc := context.allocator
	root, ok := _make_temp_test_dir("mimir-tcore-diag", alloc)
	testing.expect(t, ok, "create root")
	if !ok {
		return
	}
	defer {
		_ = os.remove_all(root)
		delete(root, alloc)
	}

	// 1. Timeout diagnostic (`DIAG_X_TEST_TIMEOUT`).
	sleep_cmd := [3]string{"/bin/sh", "-c", "sleep 30"}
	res_to := run_vitest(Run_Options{
		project_root  = root,
		runner_kind   = .Custom,
		runner_cmd    = sleep_cmd[:],
		timeout_ms    = 150,
		kill_grace_ms = 40,
	}, alloc)
	defer test_run_result_destroy(&res_to)
	testing.expect_value(t, res_to.status, Test_Status.Timeout)
	testing.expect(t, res_to.timed_out, "timed_out true")
	testing.expect_value(t, len(res_to.diagnostics), 1)
	testing.expect_value(t, res_to.diagnostics[0].code, DIAG_X_TEST_TIMEOUT)

	// 2. Non-zero exit without report (`DIAG_X_TEST_RUNNER_FAILED` + ANSI-stripped stderr tail).
	fail_cmd := [3]string{"/bin/sh", "-c", `printf '\033[31mfatal config error\033[0m\n' >&2; exit 2`}
	res_err := run_vitest(Run_Options{
		project_root = root,
		runner_kind  = .Custom,
		runner_cmd   = fail_cmd[:],
		timeout_ms   = 3000,
	}, alloc)
	defer test_run_result_destroy(&res_err)
	testing.expect_value(t, res_err.status, Test_Status.Runner_Error)
	testing.expect_value(t, res_err.exit_code, 2)
	testing.expect_value(t, len(res_err.diagnostics), 1)
	testing.expect_value(t, res_err.diagnostics[0].code, DIAG_X_TEST_RUNNER_FAILED)
	testing.expect_value(t, res_err.stderr_tail, "fatal config error")
}

@(test)
test_redteam_p1_route_group_stacktrace_url_percent_atfs_and_p2_polish :: proc(t: ^testing.T) {
	alloc := context.allocator

	// P1-1 (route-group parens), P1-2 (literal %20 vs file://, /@fs/, file://localhost/),
	// P2 (negated Chai `not to`, duration from startTime/endTime, lone trailing ESC).
	sample := `{
		"startTime": 1000,
		"numTotalTestSuites": 1,
		"numPassedTestSuites": 0,
		"numFailedTestSuites": 1,
		"numTotalTests": 2,
		"numPassedTests": 0,
		"numFailedTests": 2,
		"numPendingTests": 0,
		"numTodoTests": 0,
		"success": false,
		"testResults": [{
			"name": "/@fs/repo/src/routes/(marketing)/+page.test.ts",
			"endTime": 1425,
			"status": "failed",
			"assertionResults": [
				{
					"ancestorTitles": ["routes"],
					"title": "route group parens & path forms",
					"status": "failed",
					"failureMessages": [
						"AssertionError: expected 1 not to equal 1\u001b\n    at renderPage (/repo/src/routes/(marketing)/+page.test.ts:12:5)\n    at loadDiscount (/repo/src/100%20off.ts:8:2)\n    at viaLocalhost (file://localhost/repo/src/my%20file.ts:3:1)"
					]
				},
				{
					"ancestorTitles": ["win"],
					"title": "windows file url",
					"status": "failed",
					"location": {"line": 2, "column": 1},
					"failureMessages": [
						"Error: boom\n    at fn (file:///C:/repo/src/win.ts:2:1)"
					]
				}
			]
		}]
	}`

	res, ok := parse_vitest_report(sample, "/repo", alloc)
	defer test_run_result_destroy(&res)
	testing.expect(t, ok, "parsed report")
	testing.expect_value(t, res.duration_ms, i64(425)) // P2: derived from endTime - startTime

	f0 := res.failures[0]
	testing.expect_value(t, f0.file, "src/routes/(marketing)/+page.test.ts") // P1-2: /@fs/ stripped
	testing.expect_value(t, f0.expected, "") // P2: negated `not to` must NOT set expected
	testing.expect_value(t, f0.got, "")
	testing.expect_value(t, f0.message, "AssertionError: expected 1 not to equal 1") // P2: trailing 0x1b dropped
	testing.expect_value(t, len(f0.frames), 3)
	// P1-1: nested `(marketing)` route group parsed intact!
	testing.expect_value(t, f0.frames[0].func, "renderPage")
	testing.expect_value(t, f0.frames[0].file, "src/routes/(marketing)/+page.test.ts")
	testing.expect_value(t, f0.frames[0].line, u32(12))
	testing.expect_value(t, f0.frames[0].col, u32(5))
	// P1-2: literal `%20` filename preserved when NOT a `file://` URL!
	testing.expect_value(t, f0.frames[1].file, "src/100%20off.ts")
	// P1-2: `file://localhost/...` decoded `%20` -> space!
	testing.expect_value(t, f0.frames[2].file, "src/my file.ts")

	// Windows drive letter normalized cleanly (`file:///C:/...` -> `C:/...`).
	f1 := res.failures[1]
	testing.expect_value(t, len(f1.frames), 1)
	testing.expect_value(t, f1.frames[0].file, "C:/repo/src/win.ts")

	// P2: target starting with `-` gets `./` prefix in build_vitest_args.
	base_argv := [1]string{"/repo/node_modules/.bin/vitest"}
	spec := Runner_Spec{kind = .Vitest, argv = base_argv[:]}
	dash_tgts := [1]string{"-dash.test.ts"}
	argv, a_ok := build_vitest_args(&spec, Run_Options{targets = dash_tgts[:]}, "", alloc)
	testing.expect(t, a_ok, "build args ok")
	defer _free_string_slice(argv, alloc)
	testing.expect_value(t, argv[len(argv) - 1], "./-dash.test.ts")

	// P2: Lone trailing 0x1b at EOF dropped cleanly by strip_ansi.
	stripped, sok := strip_ansi("hello\x1b", alloc)
	testing.expect(t, sok, "strip_ansi ok")
	defer delete(stripped, alloc)
	testing.expect_value(t, stripped, "hello")
}

@(test)
test_redteam_p1_custom_empty_node_reject_unhandled_exit_and_bounded_tail :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux && ODIN_OS != .Darwin {
		return
	}
	alloc := context.allocator
	root, ok := _make_temp_test_dir("mimir-tcore-rt", alloc)
	testing.expect(t, ok, "create root")
	if !ok {
		return
	}
	defer {
		_ = os.remove_all(root)
		delete(root, alloc)
	}

	// P1-7: Out-of-i32-range PIDs safely return false.
	testing.expect(t, !pid_is_alive(i64(max(i32)) + 100), "overflow pid_is_alive false")
	testing.expect(t, !pgid_is_alive(i64(max(i32)) + 100), "overflow pgid_is_alive false")

	// P1-5: Custom runner with empty runner_cmd MUST fail instead of falling back to Vitest.
	_, cerr := discover_runner(Run_Options{
		project_root = root,
		runner_kind  = .Custom,
	}, alloc)
	testing.expect_value(t, cerr, Discovery_Error.Runner_Not_Found)

	// P1-5: run_vitest rejects `.Node` cleanly instead of passing Vitest CLI flags.
	node_res := run_vitest(Run_Options{
		project_root = root,
		runner_kind  = .Node,
	}, alloc)
	defer test_run_result_destroy(&node_res)
	testing.expect_value(t, node_res.status, Test_Status.Runner_Error)
	testing.expect(t, len(node_res.diagnostics) >= 1, "diagnostic emitted for .Node")

	// P1-6: Valid JSON report with 0 assertion failures but exit_code != 0 emits `.Unhandled_Error` + `stderr_tail` in JSONL!
	bin_dir, _ := _join_path_alloc(root, "node_modules/.bin", alloc)
	defer delete(bin_dir, alloc)
	_ = os.make_directory_all(bin_dir)

	stub_bin, _ := _join_path_alloc(bin_dir, "vitest", alloc)
	defer delete(stub_bin, alloc)
	stub_script := `#!/bin/sh
out=""
for arg in "$@"; do
  case "$arg" in
    --outputFile=*) out="${arg#--outputFile=}" ;;
  esac
done
if [ -n "$out" ]; then
  printf '{"numTotalTestSuites":1,"numPassedTestSuites":1,"numFailedTestSuites":0,"numTotalTests":1,"numPassedTests":1,"numFailedTests":0,"numPendingTests":0,"numTodoTests":0,"success":false,"testResults":[]}' > "$out"
fi
echo "UnhandledPromiseRejection: boom" >&2
exit 1
`
	_ = os.write_entire_file(stub_bin, stub_script)
	_ = os.chmod(stub_bin, os.perm(0o755))

	unh := run_vitest(Run_Options{
		project_root = root,
		timeout_ms   = 5000,
	}, alloc)
	defer test_run_result_destroy(&unh)
	testing.expect_value(t, unh.status, Test_Status.Fail)
	testing.expect_value(t, len(unh.failures), 1)
	testing.expect_value(t, unh.failures[0].kind, Failure_Kind.Unhandled_Error)
	testing.expect(t, strings.contains(unh.stderr_tail, "UnhandledPromiseRejection"), "stderr_tail captured")

	// Verify JSONL summary contains stderr_tail and parses strictly!
	jb, _ := strings.builder_make(0, 512, alloc)
	defer strings.builder_destroy(&jb)
	format_run_result_jsonl(strings.to_writer(&jb), &unh)
	jsonl := strings.to_string(jb)
	testing.expect(t, strings.contains(jsonl, `"stderr_tail":"UnhandledPromiseRejection: boom"`), "JSONL includes stderr_tail")

	pa: arena.Arena
	_ = arena.init(&pa, arena.Arena_Options{mode = .Growing_VM, reserve_size = 256 * mem.Kilobyte})
	defer arena.destroy(&pa)
	rest := jsonl
	for len(rest) > 0 {
		nl := strings.index_byte(rest, '\n')
		line := rest if nl < 0 else rest[:nl]
		rest = "" if nl < 0 else rest[nl + 1:]
		if len(line) == 0 {
			continue
		}
		arena.reset(&pa)
		pr := json.parse_string(&pa, line, nil, json.JSON_OPTIONS_STRICT)
		testing.expect(t, !pr.has_errors && pr.doc != nil && pr.doc.has_root, "strict RFC 8259 JSONL")
	}

	// P1-8: Bounded `_read_clean_tail` reads only the tail of a large file (> 64 KiB) without OOM,
	// preserving valid UTF-8 even if seek lands mid-emoji!
	big_path, _ := _join_path_alloc(root, "big.log", alloc)
	defer delete(big_path, alloc)
	big_b, _ := strings.builder_make(0, 80_000, alloc)
	defer strings.builder_destroy(&big_b)
	for _ in 0 ..< 16_000 {
		strings.write_string(&big_b, "🚀a") // 5 bytes each = 80,000 bytes
	}
	strings.write_string(&big_b, "TAIL_MARKER_99")
	_ = os.write_entire_file(big_path, strings.to_string(big_b))

	ta: arena.Arena
	_ = arena.init(&ta, arena.Arena_Options{mode = .Growing_VM, reserve_size = 64 * mem.Kilobyte})
	defer arena.destroy(&ta)
	tail := _read_clean_tail(&ta, big_path, 64, alloc)
	testing.expect(t, len(tail) <= 64, "tail bounded to max_bytes")
	testing.expect(t, strings.has_suffix(tail, "TAIL_MARKER_99"), "tail contains end of file")

	// P0-7: Compact formatter must NEVER emit stray JSONL `,"stderr_tail":` / `,"stdout_tail":` fragments!
	cb, _ := strings.builder_make(0, 512, alloc)
	defer strings.builder_destroy(&cb)
	compact_res := Test_Run_Result{
		status      = .Runner_Error,
		runner      = .Vitest,
		stderr_tail = "boom on stderr",
		stdout_tail = "info on stdout",
	}
	format_run_result_compact(strings.to_writer(&cb), &compact_res)
	compact_out := strings.to_string(cb)
	testing.expect(t, !strings.contains(compact_out, `,"stderr_tail":`), "compact output must not contain JSONL stderr_tail fragment")
	testing.expect(t, !strings.contains(compact_out, `,"stdout_tail":`), "compact output must not contain JSONL stdout_tail fragment")
	testing.expect(t, strings.contains(compact_out, "stderr: boom on stderr\n"), "compact output must contain clean stderr line")
	testing.expect(t, strings.contains(compact_out, "stdout: info on stdout\n"), "compact output must contain clean stdout line")
}

@(test)
test_polyglot_working_dir_and_boundary_root_confinement :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux && ODIN_OS != .Darwin {
		return
	}
	alloc := context.allocator

	outer, ok := _make_temp_test_dir("mimir-tcore-polyglot", alloc)
	testing.expect(t, ok, "create outer dir")
	if !ok {
		return
	}
	defer {
		_ = os.remove_all(outer)
		delete(outer, alloc)
	}

	// Plant an ancestor package.json + vitest bin + @vitest/coverage-v8 ABOVE the Mimir workspace root.
	outer_pkg, _ := _join_path_alloc(outer, "package.json", alloc)
	defer delete(outer_pkg, alloc)
	_ = os.write_entire_file(outer_pkg, `{"devDependencies":{"vitest":"^3.0.0"}}`)

	outer_bin_dir, _ := _join_path_alloc(outer, "node_modules/.bin", alloc)
	defer delete(outer_bin_dir, alloc)
	_ = os.make_directory_all(outer_bin_dir)
	outer_vitest, _ := _join_path_alloc(outer_bin_dir, "vitest", alloc)
	defer delete(outer_vitest, alloc)
	_ = os.write_entire_file(outer_vitest, "#!/bin/sh\nexit 0\n")
	_ = os.chmod(outer_vitest, os.perm(0o755))

	outer_cov_dir, _ := _join_path_alloc(outer, "node_modules/@vitest/coverage-v8", alloc)
	defer delete(outer_cov_dir, alloc)
	_ = os.make_directory_all(outer_cov_dir)
	outer_cov_pkg, _ := _join_path_alloc(outer_cov_dir, "package.json", alloc)
	defer delete(outer_cov_pkg, alloc)
	_ = os.write_entire_file(outer_cov_pkg, `{"name":"@vitest/coverage-v8"}`)

	// Polyglot workspace root `outer/repo` with nested frontend `apps/desktop/frontend` (NO vitest yet).
	repo_root, _ := _join_path_alloc(outer, "repo", alloc)
	defer delete(repo_root, alloc)
	fe_root, _ := _join_path_alloc(repo_root, "apps/desktop/frontend", alloc)
	defer delete(fe_root, alloc)
	_ = os.make_directory_all(fe_root)
	fe_pkg, _ := _join_path_alloc(fe_root, "package.json", alloc)
	defer delete(fe_pkg, alloc)
	_ = os.write_entire_file(fe_pkg, `{"name":"desktop-fe"}`)

	// Sibling prefix collision dir `outer/repo-evil` must NOT satisfy boundary containment for `outer/repo`.
	evil_root, _ := _join_path_alloc(outer, "repo-evil", alloc)
	defer delete(evil_root, alloc)
	_ = os.make_directory_all(evil_root)

	// 1. S1 Security Fix: In polyglot mode (`working_dir != ""`), upward walk MUST stop strictly at `repo_root`!
	_, miss_err := discover_runner(Run_Options{
		project_root = repo_root,
		working_dir  = fe_root,
	}, alloc)
	testing.expect_value(t, miss_err, Discovery_Error.Runner_Not_Found)

	testing.expect_value(t, detect_installed_coverage_provider(fe_root, alloc, repo_root), Coverage_Provider_Kind.None)
	testing.expect(t, !is_coverage_provider_installed(fe_root, .Vitest_V8, alloc, repo_root), "coverage provider lookup must not escape boundary_root")
	testing.expect(t, !pkg_has_vitest_within_boundary(fe_root, repo_root, alloc), "pkg_has_vitest_within_boundary must not escape boundary_root")

	// Sibling prefix collision rejected as escaping boundary_root.
	_, esc_err := discover_runner(Run_Options{
		project_root = repo_root,
		working_dir  = evil_root,
	}, alloc)
	testing.expect_value(t, esc_err, Discovery_Error.Invalid_Root)

	// Classic mode (`working_dir == ""` and `boundary_root == ""`) still walks upward cleanly (core_test.odin:235 compat).
	classic_spec, classic_err := discover_runner(Run_Options{project_root = fe_root}, alloc)
	defer runner_spec_destroy(&classic_spec)
	testing.expect_value(t, classic_err, Discovery_Error.None)
	testing.expect(t, strings.contains(classic_spec.vitest_bin_path, outer), "classic unbounded walk finds hoisted outer vitest")

	// 2. Install Vitest shim inside `apps/desktop/frontend/node_modules/.bin/vitest`.
	fe_bin_dir, _ := _join_path_alloc(fe_root, "node_modules/.bin", alloc)
	defer delete(fe_bin_dir, alloc)
	_ = os.make_directory_all(fe_bin_dir)
	fe_vitest, _ := _join_path_alloc(fe_bin_dir, "vitest", alloc)
	defer delete(fe_vitest, alloc)

	shim := `#!/bin/sh
OUT=""
TGT=""
for arg in "$@"; do
  case "$arg" in
    --outputFile=*) OUT="${arg#--outputFile=}" ;;
    -*) ;;
    run) ;;
    *) TGT="$arg" ;;
  esac
done
CWD="$(pwd)"
printf '%s|%s\n' "$CWD" "$TGT" > "$CWD/shim-invoked.txt"
cat > "$OUT" <<EOF
{
  "numTotalTestSuites": 1,
  "numPassedTestSuites": 0,
  "numFailedTestSuites": 1,
  "numTotalTests": 1,
  "numPassedTests": 0,
  "numFailedTests": 1,
  "numPendingTests": 0,
  "numTodoTests": 0,
  "success": false,
  "testResults": [{
    "name": "$CWD/src/a.test.ts",
    "status": "failed",
    "assertionResults": [{
      "ancestorTitles": ["calc"],
      "title": "adds",
      "status": "failed",
      "location": {"line": 9, "column": 3},
      "failureMessages": ["AssertionError: expected 4 to equal 5\n    at $CWD/src/a.test.ts:9:3"]
    }]
  }]
}
EOF
exit 1
`
	_ = os.write_entire_file(fe_vitest, shim)
	_ = os.chmod(fe_vitest, os.perm(0o755))

	// 3. `discover_runner` resolves `working_dir = fe_root` while keeping `project_root = repo_root`.
	poly_spec, poly_err := discover_runner(Run_Options{
		project_root  = repo_root,
		working_dir   = fe_root,
		boundary_root = repo_root,
	}, alloc)
	defer runner_spec_destroy(&poly_spec)
	testing.expect_value(t, poly_err, Discovery_Error.None)
	testing.expect(t, strings.has_suffix(poly_spec.working_dir, "apps/desktop/frontend"), "spec.working_dir is frontend")
	testing.expect(t, strings.has_suffix(poly_spec.project_root, "/repo"), "spec.project_root stays workspace root")
	testing.expect(t, strings.contains(poly_spec.vitest_bin_path, "apps/desktop/frontend/node_modules/.bin/vitest"), "discovered local frontend vitest")

	// 4. `create_run_sandbox` with `cache_dir = repo_root/.mimir/cache` & `project_root = repo_root` succeeds!
	cache_dir, _ := _join_path_alloc(repo_root, ".mimir/cache", alloc)
	defer delete(cache_dir, alloc)
	sb, sb_ok := create_run_sandbox(cache_dir, repo_root, alloc)
	testing.expect(t, sb_ok, "create_run_sandbox succeeds with repo_root and repo_root/.mimir/cache")
	destroy_run_sandbox(&sb)

	// 5. `run_vitest` spawns inside `fe_root` with rebased target `src/a.test.ts` AND relativizes
	//    failure file + stack frames against `repo_root` (`apps/desktop/frontend/src/a.test.ts`)!
	targets := [1]string{"src/a.test.ts"}
	res := run_vitest(Run_Options{
		project_root  = repo_root,
		working_dir   = fe_root,
		boundary_root = repo_root,
		cache_dir     = cache_dir,
		targets       = targets[:],
		timeout_ms    = 5000,
	}, alloc)
	defer test_run_result_destroy(&res)

	testing.expect_value(t, res.status, Test_Status.Fail)
	testing.expect_value(t, res.failed, 1)
	testing.expect_value(t, len(res.failures), 1)
	if len(res.failures) == 1 {
		testing.expect_value(t, res.failures[0].file, "apps/desktop/frontend/src/a.test.ts")
		testing.expect_value(t, len(res.failures[0].frames), 1)
		if len(res.failures[0].frames) == 1 {
			testing.expect_value(t, res.failures[0].frames[0].file, "apps/desktop/frontend/src/a.test.ts")
		}
	}

	inv_path, _ := _join_path_alloc(fe_root, "shim-invoked.txt", alloc)
	defer delete(inv_path, alloc)
	inv_bytes, rerr := os.read_entire_file(inv_path, alloc)
	testing.expect(t, rerr == nil, "shim ran in fe_root")
	if rerr == nil {
		defer delete(inv_bytes, alloc)
		inv_str := strings.trim_space(string(inv_bytes))
		testing.expect(t, strings.contains(inv_str, "apps/desktop/frontend|src/a.test.ts"), "shim cwd=fe_root and target=src/a.test.ts")
	}
}
