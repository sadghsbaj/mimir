#+vet explicit-allocators
package test_core

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"
import "mimir:arena"
import "mimir:diag"
import json "../../json"

// Normalizes a target path (`\` -> `/`, collapses `//`, strips leading `./`).
// CRITICAL (Refinement 1): NEVER regex-escape `[slug]`, `(group)`, `$`, `+`, etc.
// Vitest CLI positional filters are literal substring matches, NOT regex patterns.
@(require_results)
normalize_target_path :: proc(raw: string, alloc: mem.Allocator) -> (string, bool) {
	if len(raw) == 0 {
		return "", true
	}
	buf, err := make([]u8, len(raw), alloc)
	if err != .None {
		return "", false
	}
	w := 0
	prev_slash := false
	for i in 0 ..< len(raw) {
		ch := '/' if raw[i] == '\\' else raw[i]
		if ch == '/' {
			if prev_slash {
				continue
			}
			prev_slash = true
		} else {
			prev_slash = false
		}
		buf[w] = ch
		w += 1
	}
	s := string(buf[:w])
	for len(s) >= 2 && s[0] == '.' && s[1] == '/' {
		s = s[2:]
	}
	if raw_data(s) == raw_data(buf) && len(s) == len(buf) {
		return s, true
	}
	out, cerr := strings.clone(s, alloc)
	delete(buf, alloc)
	if cerr != .None {
		return "", false
	}
	return out, true
}

// Builds the deterministic Vitest CLI argv from `spec` and `opts`.
// Positional targets are passed as raw normalized relative paths (NEVER regex-escaped).
@(require_results)
build_vitest_args :: proc(
	spec: ^Runner_Spec,
	opts: Run_Options,
	report_path: string,
	alloc: mem.Allocator,
) -> (
	argv: []string,
	ok: bool,
) {
	if spec == nil || len(spec.argv) == 0 {
		return nil, false
	}

	args, mk_err := make([dynamic]string, 0, len(spec.argv) + len(opts.targets) + 16, alloc)
	if mk_err != .None {
		return nil, false
	}
	cleanup := true
	defer if cleanup {
		for s in args {
			delete(s, alloc)
		}
		delete(args)
	}

	push_clone :: proc(dst: ^[dynamic]string, s: string, alloc: mem.Allocator) -> bool {
		c, cerr := strings.clone(s, alloc)
		if cerr != .None {
			return false
		}
		if _, aerr := append(dst, c); aerr != .None {
			delete(c, alloc)
			return false
		}
		return true
	}

	for a in spec.argv {
		if !push_clone(&args, a, alloc) {
			return nil, false
		}
	}

	if !push_clone(&args, "run", alloc) ||
	   !push_clone(&args, "--reporter=json", alloc) ||
	   !push_clone(&args, "--no-color", alloc) {
		return nil, false
	}

	if len(report_path) > 0 {
		out_flag := fmt.aprintf("--outputFile=%s", report_path, allocator = alloc)
		if _, aerr := append(&args, out_flag); aerr != .None {
			delete(out_flag, alloc)
			return nil, false
		}
	}

	if opts.pass_with_no_tests {
		if !push_clone(&args, "--passWithNoTests", alloc) {
			return nil, false
		}
	}

	if opts.bail {
		if !push_clone(&args, "--bail=1", alloc) {
			return nil, false
		}
	}

	if len(opts.filter) > 0 {
		if !push_clone(&args, "-t", alloc) || !push_clone(&args, opts.filter, alloc) {
			return nil, false
		}
	}

	if opts.max_workers > 0 {
		mw_flag := fmt.aprintf("--maxWorkers=%d", opts.max_workers, allocator = alloc)
		if _, aerr := append(&args, mw_flag); aerr != .None {
			delete(mw_flag, alloc)
			return nil, false
		}
	}

	if len(opts.config_path) > 0 {
		if !push_clone(&args, "--config", alloc) || !push_clone(&args, opts.config_path, alloc) {
			return nil, false
		}
	}

	if opts.coverage_enabled && (opts.coverage_provider == .Vitest_V8 || opts.coverage_provider == .Vitest_Istanbul) {
		prov := "v8" if opts.coverage_provider == .Vitest_V8 else "istanbul"
		prov_flag := fmt.aprintf("--coverage.provider=%s", prov, allocator = alloc)
		if !push_clone(&args, "--coverage.enabled=true", alloc) ||
		   !push_clone(&args, "--coverage.reporter=json", alloc) ||
		   !push_clone(&args, "--coverage.clean=true", alloc) {
			delete(prov_flag, alloc)
			return nil, false
		}
		if _, aerr := append(&args, prov_flag); aerr != .None {
			delete(prov_flag, alloc)
			return nil, false
		}
		if len(opts.coverage_dir) > 0 {
			dir_flag := fmt.aprintf("--coverage.reportsDirectory=%s", opts.coverage_dir, allocator = alloc)
			if _, aerr := append(&args, dir_flag); aerr != .None {
				delete(dir_flag, alloc)
				return nil, false
			}
		}
		// Informative-only coverage: zero thresholds so coverage never fails exit code.
		if !push_clone(&args, "--coverage.thresholds.lines=0", alloc) ||
		   !push_clone(&args, "--coverage.thresholds.functions=0", alloc) ||
		   !push_clone(&args, "--coverage.thresholds.branches=0", alloc) ||
		   !push_clone(&args, "--coverage.thresholds.statements=0", alloc) {
			return nil, false
		}
	}

	for extra in opts.extra_args {
		if !push_clone(&args, extra, alloc) {
			return nil, false
		}
	}

	// Positional targets: raw normalized relative paths (NO regex escaping!).
	for tgt in opts.targets {
		if len(tgt) == 0 {
			continue
		}
		norm, nok := normalize_target_path(tgt, alloc)
		if !nok {
			return nil, false
		}
		if len(norm) == 0 {
			continue
		}
		if _, aerr := append(&args, norm); aerr != .None {
			delete(norm, alloc)
			return nil, false
		}
	}

	cleanup = false
	return args[:], true
}

// Builds the standard deterministic non-interactive environment overrides for Vitest.
@(require_results)
build_vitest_env :: proc(extra: []Env_Var, alloc: mem.Allocator) -> ([]Env_Var, bool) {
	out, err := make([]Env_Var, 3 + len(extra), alloc)
	if err != .None {
		return nil, false
	}
	out[0] = Env_Var{key = "CI", value = "true"}
	out[1] = Env_Var{key = "NO_COLOR", value = "1"}
	out[2] = Env_Var{key = "FORCE_COLOR", value = "0"}
	for ev, i in extra {
		out[3 + i] = ev
	}
	return out, true
}

// Runs Vitest (or discovered runner) inside an ephemeral sandbox with PGID timeout
// protection, parses `vitest-report.json`, and returns an arena-owned `Test_Run_Result`.
@(require_results)
run_vitest :: proc(opts: Run_Options, alloc: mem.Allocator) -> Test_Run_Result {
	res: Test_Run_Result
	if !_test_run_result_init_arena(&res, alloc) {
		res.status = .Runner_Error
		return res
	}

	spec, disc_err := discover_runner(opts, alloc)
	if disc_err != .None {
		res.status = .Runner_Error
		res.runner = opts.runner_kind
		_append_diag(
			&res,
			DIAG_X_TEST_RUNNER_NOT_FOUND,
			"test runner not found",
			spec.hint,
			opts.project_root,
		)
		return res
	}
	defer runner_spec_destroy(&spec)

	res.runner = spec.kind

	sb, sb_ok := create_run_sandbox(opts.cache_dir, spec.project_root, alloc, opts.keep_sandbox)
	if !sb_ok {
		res.status = .Runner_Error
		_append_diag(
			&res,
			DIAG_X_TEST_RUNNER_FAILED,
			"failed to create ephemeral test sandbox directory",
			"verify cache_dir or system temp directory is writable",
			opts.cache_dir,
		)
		return res
	}
	defer destroy_run_sandbox(&sb)

	argv, argv_ok := build_vitest_args(&spec, opts, sb.report_path, alloc)
	if !argv_ok {
		res.status = .Runner_Error
		_append_diag(&res, DIAG_X_TEST_RUNNER_FAILED, "failed to construct runner arguments", "", "")
		return res
	}
	defer _free_string_slice(argv, alloc)

	env_vars, env_ok := build_vitest_env(opts.extra_env, alloc)
	if !env_ok {
		res.status = .Runner_Error
		_append_diag(&res, DIAG_X_TEST_RUNNER_FAILED, "failed to construct runner environment", "", "")
		return res
	}
	defer delete(env_vars, alloc)

	timeout_ms := opts.timeout_ms if opts.timeout_ms > 0 else DEFAULT_TEST_TIMEOUT_MS
	proc_res := run_command_with_pgid_timeout(Proc_Options{
		argv          = argv,
		working_dir   = spec.project_root,
		env_overrides = env_vars,
		stdout_path   = sb.stdout_log,
		stderr_path   = sb.stderr_log,
		timeout_ms    = timeout_ms,
		kill_grace_ms = opts.kill_grace_ms,
	}, alloc)

	res.exit_code = proc_res.exit_code
	res.signal = proc_res.signal
	res.timed_out = proc_res.timed_out
	res.duration_ms = proc_res.elapsed_ms

	if proc_res.timed_out {
		res.status = .Timeout
		_attach_stdio_tails(&res, sb.stdout_log, sb.stderr_log, alloc)
		msg := fmt.aprintf("test run exceeded timeout of %dms", timeout_ms, allocator = alloc)
		defer delete(msg, alloc)
		_append_diag(
			&res,
			DIAG_X_TEST_TIMEOUT,
			msg,
			"increase timeout_ms or isolate hanging async handles/timers",
			"",
		)
		return res
	}

	if proc_res.err != .None && proc_res.err != .Timeout {
		res.status = .Runner_Error
		_attach_stdio_tails(&res, sb.stdout_log, sb.stderr_log, alloc)
		_append_diag(
			&res,
			DIAG_X_TEST_RUNNER_FAILED,
			"failed to spawn test runner process",
			"verify runner executable permissions and PATH",
			spec.argv[0] if len(spec.argv) > 0 else "",
		)
		return res
	}

	if os.is_file(sb.report_path) {
		raw_json, rerr := os.read_entire_file(sb.report_path, alloc)
		if rerr == nil {
			defer delete(raw_json, alloc)
			if _parse_vitest_report_into(&res, string(raw_json), spec.project_root, alloc) {
				res.report_valid = true
				if res.failed > 0 || res.suites_failed > 0 || len(res.failures) > 0 {
					res.status = .Fail
				} else if res.total == 0 && res.suites_total == 0 {
					res.status = .Pass if (opts.pass_with_no_tests && res.exit_code == 0) else .No_Tests
				} else if res.exit_code != 0 {
					res.status = .Fail
				} else {
					res.status = .Pass
				}
				return res
			}
			_attach_stdio_tails(&res, sb.stdout_log, sb.stderr_log, alloc)
			res.status = .Runner_Error
			_append_diag(
				&res,
				DIAG_X_TEST_REPORT_INVALID,
				"vitest-report.json is malformed or missing expected fields",
				"inspect stderr_tail for runner startup/config error",
				sb.report_path,
			)
			return res
		}
	}

	_attach_stdio_tails(&res, sb.stdout_log, sb.stderr_log, alloc)
	if res.exit_code == 0 && opts.pass_with_no_tests {
		res.status = .No_Tests
		return res
	}
	res.status = .Runner_Error
	_append_diag(
		&res,
		DIAG_X_TEST_RUNNER_FAILED,
		"test runner exited without producing vitest-report.json",
		"inspect stderr_tail for configuration, syntax, or dependency errors",
		"",
	)
	return res
}

// Parses a Vitest JSON report string into an arena-owned `Test_Run_Result`.
// Uses `packages/json` with `allow_lone_surrogates = true` and `max_depth = 256`.
// Handles both `assertionResults` failures and suite/transform errors (`status == "failed"`
// with empty `assertionResults`).
@(require_results)
parse_vitest_report :: proc(
	json_text: string,
	project_root: string,
	alloc: mem.Allocator,
) -> (
	res: Test_Run_Result,
	ok: bool,
) {
	if !_test_run_result_init_arena(&res, alloc) {
		return {}, false
	}
	res.runner = .Vitest
	if !_parse_vitest_report_into(&res, json_text, project_root, alloc) {
		res.status = .Runner_Error
		_append_diag(
			&res,
			DIAG_X_TEST_REPORT_INVALID,
			"invalid Vitest JSON report",
			"verify JSON syntax and top-level testResults array",
			"",
		)
		return res, false
	}
	res.report_valid = true
	if res.failed > 0 || res.suites_failed > 0 || len(res.failures) > 0 {
		res.status = .Fail
	} else if res.total == 0 && res.suites_total == 0 {
		res.status = .No_Tests
	} else {
		res.status = .Pass
	}
	return res, true
}

// Strips ANSI CSI, OSC, and 2-byte ESC control sequences from `s` without corrupting UTF-8.
@(require_results)
strip_ansi :: proc(s: string, alloc: mem.Allocator) -> (string, bool) {
	if len(s) == 0 {
		return "", true
	}
	has_esc := false
	for i in 0 ..< len(s) {
		if s[i] == 0x1b {
			has_esc = true
			break
		}
	}
	if !has_esc {
		out, err := strings.clone(s, alloc)
		return out, err == .None
	}
	buf, err := make([]u8, len(s), alloc)
	if err != .None {
		return "", false
	}
	w := _strip_ansi_into_buf(s, buf)
	if w == len(buf) {
		return string(buf), true
	}
	out, cerr := strings.clone(string(buf[:w]), alloc)
	delete(buf, alloc)
	return out, cerr == .None
}

// =============================================================================
// Internal Report Parsing, Diff Extraction & Stacktrace Filtering
// =============================================================================

@(private = "file", require_results)
_strip_ansi_into_buf :: proc "contextless" (s: string, dst: []u8) -> int {
	i := 0
	w := 0
	n := len(s)
	for i < n {
		b := s[i]
		if b == 0x1b && i + 1 < n {
			next := s[i + 1]
			if next == '[' {
				// CSI sequence: ESC [ <params/intermediates> <final byte 0x40..0x7E>
				i += 2
				for i < n {
					c := s[i]
					i += 1
					if c >= 0x40 && c <= 0x7e {
						break
					}
				}
				continue
			} else if next == ']' {
				// OSC sequence: ESC ] ... (BEL | ESC \)
				i += 2
				for i < n {
					if s[i] == 0x07 {
						i += 1
						break
					}
					if s[i] == 0x1b && i + 1 < n && s[i + 1] == '\\' {
						i += 2
						break
					}
					i += 1
				}
				continue
			} else {
				// 2-byte ESC sequence.
				i += 2
				continue
			}
		}
		if w < len(dst) {
			dst[w] = b
			w += 1
		}
		i += 1
	}
	return w
}

@(private = "file", require_results)
_strip_ansi_arena :: proc(a: ^arena.Arena, s: string) -> string {
	if len(s) == 0 {
		return ""
	}
	has_esc := false
	for i in 0 ..< len(s) {
		if s[i] == 0x1b {
			has_esc = true
			break
		}
	}
	if !has_esc {
		out, _ := arena.alloc_string(a, s)
		return out
	}
	buf, err := arena.alloc_slice(a, u8, len(s))
	if err != nil {
		return ""
	}
	w := _strip_ansi_into_buf(s, buf)
	return string(buf[:w])
}

@(private = "file", require_results)
_parse_vitest_report_into :: proc(
	res: ^Test_Run_Result,
	json_text: string,
	project_root: string,
	alloc: mem.Allocator,
) -> bool {
	if res == nil || res._arena == nil || len(json_text) == 0 {
		return false
	}

	scratch: arena.Arena
	if aerr := arena.init(&scratch, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 2 * mem.Megabyte,
		commit_size  = 128 * mem.Kilobyte,
	}); aerr != nil {
		return false
	}
	defer arena.destroy(&scratch)

	parsed := json.parse_string(&scratch, json_text, nil, json.Parse_Options{
		allow_lone_surrogates = true,
		max_depth             = 256,
	})
	if parsed.has_errors || parsed.doc == nil || !parsed.doc.has_root {
		return false
	}
	root_obj, root_ok := json.value_object(&parsed.doc.root)
	if !root_ok {
		return false
	}

	test_results, has_tr := json.object_get_array(root_obj, "testResults")
	if !has_tr {
		return false
	}

	if v, ok := _json_obj_int(root_obj, "numPassedTests"); ok {
		res.passed = v
	}
	if v, ok := _json_obj_int(root_obj, "numFailedTests"); ok {
		res.failed = v
	}
	if v, ok := _json_obj_int(root_obj, "numPendingTests"); ok {
		res.skipped = v
	}
	if v, ok := _json_obj_int(root_obj, "numTodoTests"); ok {
		res.todo = v
	}
	if v, ok := _json_obj_int(root_obj, "numTotalTests"); ok {
		res.total = v
	}
	if v, ok := _json_obj_int(root_obj, "numPassedTestSuites"); ok {
		res.suites_passed = v
	}
	if v, ok := _json_obj_int(root_obj, "numFailedTestSuites"); ok {
		res.suites_failed = v
	}
	if v, ok := _json_obj_int(root_obj, "numTotalTestSuites"); ok {
		res.suites_total = v
	}

	failures_dyn, f_err := make([dynamic]Test_Failure, 0, 16, alloc)
	if f_err != .None {
		return false
	}
	defer delete(failures_dyn)

	out_arena := res._arena
	for &suite_val in test_results {
		suite_obj, sok := json.value_object(&suite_val)
		if !sok {
			continue
		}
		raw_file, _ := json.object_get_string(suite_obj, "name")
		rel_file := _relativize_path_arena(out_arena, raw_file, project_root)
		suite_status, _ := json.object_get_string(suite_obj, "status")
		suite_msg_raw, _ := json.object_get_string(suite_obj, "message")

		assertions, _ := json.object_get_array(suite_obj, "assertionResults")
		failed_in_suite := 0

		for &a_val in assertions {
			a_obj, aok := json.value_object(&a_val)
			if !aok {
				continue
			}
			a_status, _ := json.object_get_string(a_obj, "status")
			if a_status != "failed" {
				continue
			}
			failed_in_suite += 1

			title, _ := json.object_get_string(a_obj, "title")
			suite_name := _join_ancestors_arena(out_arena, a_obj)

			line: u32 = 0
			col: u32 = 0
			if loc_obj, lok := json.object_get_object(a_obj, "location"); lok {
				if lv, lv_ok := _json_obj_int(loc_obj, "line"); lv_ok && lv > 0 {
					line = u32(lv)
				}
				if cv, cv_ok := _json_obj_int(loc_obj, "column"); cv_ok && cv > 0 {
					col = u32(cv)
				}
			}

			raw_msg := _first_failure_message(a_obj)
			clean_msg := _strip_ansi_arena(&scratch, raw_msg)

			concise_msg, expected, got := _extract_failure_summary(out_arena, clean_msg)
			frames := _parse_and_filter_stack_frames(out_arena, clean_msg, project_root, alloc)

			// Backfill line/col from top relevant stack frame when Vitest omitted `location`.
			if line == 0 && len(frames) > 0 {
				chosen := frames[0]
				for fr in frames {
					if fr.file == rel_file && fr.line > 0 {
						chosen = fr
						break
					}
				}
				line = chosen.line
				col = chosen.col
			}

			name_s, _ := arena.alloc_string(out_arena, title)
			_, _ = append(&failures_dyn, Test_Failure{
				file     = rel_file,
				line     = line,
				col      = col,
				suite    = suite_name,
				name     = name_s,
				kind     = .Assertion,
				message  = concise_msg,
				expected = expected,
				got      = got,
				frames   = frames,
			})
		}

		// Suite-level / transform error: `status == "failed"` with zero failed assertionResults.
		if suite_status == "failed" && failed_in_suite == 0 {
			clean_suite_msg := _strip_ansi_arena(&scratch, suite_msg_raw)
			if len(strings.trim_space(clean_suite_msg)) == 0 {
				clean_suite_msg = "test suite failed to load or execute"
			}
			concise_msg, expected, got := _extract_failure_summary(out_arena, clean_suite_msg)
			frames := _parse_and_filter_stack_frames(out_arena, clean_suite_msg, project_root, alloc)

			line: u32 = 0
			col: u32 = 0
			if len(frames) > 0 {
				line = frames[0].line
				col = frames[0].col
			}

			fkind := _classify_suite_error(clean_suite_msg)
			suite_label, _ := arena.alloc_string(out_arena, "(suite)")
			_, _ = append(&failures_dyn, Test_Failure{
				file     = rel_file,
				line     = line,
				col      = col,
				suite    = "",
				name     = suite_label,
				kind     = fkind,
				message  = concise_msg,
				expected = expected,
				got      = got,
				frames   = frames,
			})
		}
	}

	if len(failures_dyn) > 0 {
		cloned, cerr := arena.alloc_slice_clone(out_arena, failures_dyn[:])
		if cerr != nil {
			return false
		}
		res.failures = cloned
	}

	// Reconcile suite failure count if report omitted top-level counters.
	if res.suites_total == 0 && len(test_results) > 0 {
		res.suites_total = len(test_results)
	}
	if res.total == 0 && (res.passed + res.failed + res.skipped + res.todo) > 0 {
		res.total = res.passed + res.failed + res.skipped + res.todo
	}

	return true
}

@(private = "file", require_results)
_json_obj_int :: proc "contextless" (obj: ^json.Object, key: string) -> (int, bool) {
	if v, ok := json.object_get_int(obj, key); ok {
		return int(v), true
	}
	if f, ok := json.object_get_float(obj, key); ok {
		return int(f), true
	}
	return 0, false
}

@(private = "file", require_results)
_join_ancestors_arena :: proc(a: ^arena.Arena, assertion_obj: ^json.Object) -> string {
	anc, ok := json.object_get_array(assertion_obj, "ancestorTitles")
	if !ok || len(anc) == 0 {
		return ""
	}
	total_len := 0
	count := 0
	for &v in anc {
		if s, sok := json.value_string(&v); sok && len(s) > 0 {
			if count > 0 {
				total_len += 3 // " > "
			}
			total_len += len(s)
			count += 1
		}
	}
	if total_len == 0 {
		return ""
	}
	buf, err := arena.alloc_slice(a, u8, total_len)
	if err != nil {
		return ""
	}
	off := 0
	emitted := 0
	for &v in anc {
		if s, sok := json.value_string(&v); sok && len(s) > 0 {
			if emitted > 0 {
				copy(buf[off:], " > ")
				off += 3
			}
			copy(buf[off:], s)
			off += len(s)
			emitted += 1
		}
	}
	return string(buf[:off])
}

@(private = "file", require_results)
_first_failure_message :: proc "contextless" (assertion_obj: ^json.Object) -> string {
	msgs, ok := json.object_get_array(assertion_obj, "failureMessages")
	if !ok || len(msgs) == 0 {
		return ""
	}
	for &v in msgs {
		if s, sok := json.value_string(&v); sok && len(s) > 0 {
			return s
		}
	}
	return ""
}

@(private = "file", require_results)
_classify_suite_error :: proc(msg: string) -> Failure_Kind {
	if strings.contains(msg, "Transform failed") ||
	   strings.contains(msg, "SyntaxError") ||
	   strings.contains(msg, "Failed to parse") ||
	   strings.contains(msg, "Pre-transform error") ||
	   strings.contains(msg, "vite:esbuild") ||
	   strings.contains(msg, "vite:import-analysis") ||
	   strings.contains(msg, "Rollup failed") {
		return .Transform_Error
	}
	if strings.contains(msg, "Test timed out") || strings.contains(msg, "Hook timed out") {
		return .Timeout
	}
	return .Suite_Error
}

@(private = "file", require_results)
_truncate_utf8_arena :: proc(a: ^arena.Arena, s: string, max_bytes: int) -> string {
	trimmed := strings.trim_space(s)
	if len(trimmed) == 0 {
		return ""
	}
	if len(trimmed) <= max_bytes {
		out, _ := arena.alloc_string(a, trimmed)
		return out
	}
	limit := max(max_bytes - 3, 0)
	// Walk backward so we never slice in the middle of a multi-byte UTF-8 rune.
	cut := limit
	for cut > 0 && (trimmed[cut] & 0xc0) == 0x80 {
		cut -= 1
	}
	out, _ := arena.alloc_concat(a, trimmed[:cut], "...")
	return out
}

@(private = "file")
_extract_failure_summary :: proc(
	a: ^arena.Arena,
	clean_msg: string,
) -> (
	concise_msg: string,
	expected: string,
	got: string,
) {
	if len(clean_msg) == 0 {
		return "", "", ""
	}

	first_line := ""
	exp_val := ""
	got_val := ""

	rest := clean_msg
	in_diff_expected := false
	in_diff_received := false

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
		if len(line) > 0 && line[len(line) - 1] == '\r' {
			line = line[:len(line) - 1]
		}
		t := strings.trim_space(line)
		if len(t) == 0 {
			continue
		}

		// Stop scanning message header once stack trace starts.
		if strings.has_prefix(t, "at ") {
			break
		}

		if len(first_line) == 0 {
			first_line = t
		}

		// Pattern 1: "Expected: <val>" / "Received: <val>" (or "Actual: <val>").
		if len(exp_val) == 0 && strings.has_prefix(t, "Expected:") {
			exp_val = strings.trim_space(t[len("Expected:"):])
			in_diff_expected = false
			in_diff_received = false
			continue
		}
		if len(got_val) == 0 && strings.has_prefix(t, "Received:") {
			got_val = strings.trim_space(t[len("Received:"):])
			in_diff_expected = false
			in_diff_received = false
			continue
		}
		if len(got_val) == 0 && strings.has_prefix(t, "Actual:") {
			got_val = strings.trim_space(t[len("Actual:"):])
			in_diff_expected = false
			in_diff_received = false
			continue
		}

		// Pattern 2: Vitest unified diff header "- Expected" / "+ Received".
		if strings.has_prefix(t, "- Expected") {
			in_diff_expected = true
			continue
		}
		if strings.has_prefix(t, "+ Received") {
			in_diff_received = true
			continue
		}
		if in_diff_expected && len(exp_val) == 0 && strings.has_prefix(t, "- ") {
			exp_val = strings.trim_space(t[2:])
			continue
		}
		if in_diff_received && len(got_val) == 0 && strings.has_prefix(t, "+ ") {
			got_val = strings.trim_space(t[2:])
			continue
		}
	}

	// Pattern 3: Chai / Vitest single-line `expected <got> to (deeply |strictly )?(equal|be|match|contain) <expected>`.
	if len(exp_val) == 0 && len(got_val) == 0 && len(first_line) > 0 {
		g_raw, e_raw, matched := _parse_chai_expected_line(first_line)
		if matched {
			got_val = g_raw
			exp_val = e_raw
		}
	}

	concise_msg = _truncate_utf8_arena(a, first_line, MAX_MESSAGE_BYTES)
	expected = _truncate_utf8_arena(a, exp_val, MAX_DIFF_VALUE_BYTES)
	got = _truncate_utf8_arena(a, got_val, MAX_DIFF_VALUE_BYTES)
	return
}

@(private = "file", require_results)
_parse_chai_expected_line :: proc(line: string) -> (got: string, expected: string, ok: bool) {
	s := line
	if idx := strings.index(s, "AssertionError:"); idx >= 0 {
		s = strings.trim_space(s[idx + len("AssertionError:"):])
	}
	if !strings.has_prefix(s, "expected ") {
		return "", "", false
	}
	body := s[len("expected "):]

	seps := [7]string{
		" to deeply equal ",
		" to strictly equal ",
		" to equal ",
		" to be ",
		" to match ",
		" to contain ",
		" to include ",
	}
	for sep in seps {
		if idx := strings.index(body, sep); idx > 0 {
			g := strings.trim_space(body[:idx])
			e := strings.trim_space(body[idx + len(sep):])
			if len(g) > 0 && len(e) > 0 {
				return g, e, true
			}
		}
	}
	return "", "", false
}

@(private = "file", require_results)
_is_internal_stack_path :: proc(raw_path: string) -> bool {
	if len(raw_path) == 0 {
		return true
	}
	if strings.has_prefix(raw_path, "node:internal/") ||
	   strings.has_prefix(raw_path, "internal/") ||
	   strings.contains(raw_path, "<anonymous>") ||
	   strings.contains(raw_path, "node_modules/vitest/") ||
	   strings.contains(raw_path, "node_modules/@vitest/") ||
	   strings.contains(raw_path, "node_modules/tinypool/") ||
	   strings.contains(raw_path, "node_modules/vite/") ||
	   strings.contains(raw_path, "node_modules/chai/") ||
	   strings.contains(raw_path, "node_modules\\vitest\\") ||
	   strings.contains(raw_path, "node_modules\\@vitest\\") ||
	   strings.contains(raw_path, "node_modules\\tinypool\\") ||
	   strings.contains(raw_path, "node_modules\\vite\\") ||
	   strings.contains(raw_path, "node_modules\\chai\\") {
		return true
	}
	return false
}

@(private = "file", require_results)
_parse_and_filter_stack_frames :: proc(
	a: ^arena.Arena,
	clean_msg: string,
	project_root: string,
	alloc: mem.Allocator,
) -> []Stack_Frame {
	if len(clean_msg) == 0 {
		return nil
	}
	frames: [MAX_STACK_FRAMES]Stack_Frame
	count := 0

	rest := clean_msg
	for len(rest) > 0 && count < MAX_STACK_FRAMES {
		nl := strings.index_byte(rest, '\n')
		line: string
		if nl < 0 {
			line = rest
			rest = ""
		} else {
			line = rest[:nl]
			rest = rest[nl + 1:]
		}
		if len(line) > 0 && line[len(line) - 1] == '\r' {
			line = line[:len(line) - 1]
		}
		t := strings.trim_space(line)
		if !strings.has_prefix(t, "at ") {
			continue
		}
		body := strings.trim_space(t[3:])
		if len(body) == 0 {
			continue
		}

		fn_name := ""
		loc_str := body
		if open_p := strings.last_index_byte(body, '('); open_p >= 0 && body[len(body) - 1] == ')' {
			fn_name = strings.trim_space(body[:open_p])
			loc_str = body[open_p + 1:len(body) - 1]
		}

		file_part, ln, cn, parsed_ok := _split_file_line_col(loc_str)
		if !parsed_ok {
			continue
		}
		if _is_internal_stack_path(file_part) {
			continue
		}

		rel_file := _relativize_path_arena(a, file_part, project_root)
		if _is_internal_stack_path(rel_file) {
			continue
		}
		fn_cloned, _ := arena.alloc_string(a, fn_name)
		frames[count] = Stack_Frame{
			file = rel_file,
			line = ln,
			col  = cn,
			func = fn_cloned,
		}
		count += 1
	}

	_ = alloc
	if count == 0 {
		return nil
	}
	out, err := arena.alloc_slice_clone(a, frames[:count])
	if err != nil {
		return nil
	}
	return out
}

// Parses `<path>:<line>:<col>` or `<path>:<line>` from the right (handling Windows `C:\...` and `file://...`).
@(private = "file", require_results)
_split_file_line_col :: proc(s: string) -> (file: string, line: u32, col: u32, ok: bool) {
	if len(s) == 0 {
		return "", 0, 0, false
	}
	last_colon := strings.last_index_byte(s, ':')
	if last_colon <= 0 || last_colon + 1 >= len(s) {
		return "", 0, 0, false
	}
	num1, ok1 := strconv.parse_u64_of_base(s[last_colon + 1:], 10)
	if !ok1 {
		return "", 0, 0, false
	}

	before1 := s[:last_colon]
	prev_colon := strings.last_index_byte(before1, ':')
	if prev_colon > 0 && prev_colon + 1 < len(before1) {
		if num2, ok2 := strconv.parse_u64_of_base(before1[prev_colon + 1:], 10); ok2 {
			file_raw := before1[:prev_colon]
			if len(file_raw) == 0 {
				return "", 0, 0, false
			}
			return file_raw, u32(num2), u32(num1), true
		}
	}

	return before1, u32(num1), 0, true
}

@(private = "file", require_results)
_relativize_path_arena :: proc(a: ^arena.Arena, raw_path: string, project_root: string) -> string {
	if len(raw_path) == 0 {
		return ""
	}
	p := raw_path
	if strings.has_prefix(p, "file://") {
		p = p[len("file://"):]
	}
	// Strip Vite `?v=...` query suffix if present.
	if q := strings.index_byte(p, '?'); q >= 0 {
		p = p[:q]
	}

	// Normalize slashes and percent-decode `%20` etc. into arena buffer.
	buf, err := arena.alloc_slice(a, u8, len(p))
	if err != nil {
		return ""
	}
	w := 0
	i := 0
	for i < len(p) {
		ch := p[i]
		if ch == '%' && i + 2 < len(p) {
			hi := _hex_val(p[i + 1])
			lo := _hex_val(p[i + 2])
			if hi >= 0 && lo >= 0 {
				ch = u8((hi << 4) | lo)
				i += 3
			} else {
				i += 1
			}
		} else {
			i += 1
		}
		if ch == '\\' {
			ch = '/'
		}
		buf[w] = ch
		w += 1
	}
	norm := string(buf[:w])

	if len(project_root) > 0 {
		// Normalize project_root trailing slash for prefix match.
		root_end := len(project_root)
		for root_end > 1 && (project_root[root_end - 1] == '/' || project_root[root_end - 1] == '\\') {
			root_end -= 1
		}
		if root_end > 0 && len(norm) > root_end && norm[root_end] == '/' {
			matched := true
			for k in 0 ..< root_end {
				rc := '/' if project_root[k] == '\\' else project_root[k]
				if norm[k] != rc {
					matched = false
					break
				}
			}
			if matched {
				return norm[root_end + 1:]
			}
		}
	}

	for len(norm) >= 2 && norm[0] == '.' && norm[1] == '/' {
		norm = norm[2:]
	}
	return norm
}

@(private = "file", require_results)
_hex_val :: #force_inline proc "contextless" (b: u8) -> int {
	switch b {
	case '0' ..= '9':
		return int(b - '0')
	case 'a' ..= 'f':
		return int(b - 'a') + 10
	case 'A' ..= 'F':
		return int(b - 'A') + 10
	}
	return -1
}

@(private = "file")
_append_diag :: proc(
	res: ^Test_Run_Result,
	code: diag.Diag_Code,
	message: string,
	hint: string,
	file: string,
) {
	if res == nil || res._arena == nil {
		return
	}
	a := res._arena
	n := len(res.diagnostics)
	next, err := arena.alloc_slice(a, Test_Diagnostic, n + 1)
	if err != nil {
		return
	}
	if n > 0 {
		copy(next[:n], res.diagnostics)
	}
	m_s, _ := arena.alloc_string(a, message)
	h_s, _ := arena.alloc_string(a, hint)
	f_s, _ := arena.alloc_string(a, file)
	next[n] = Test_Diagnostic{
		code    = code,
		message = m_s,
		hint    = h_s,
		file    = f_s,
	}
	res.diagnostics = next
}

@(private = "file")
_attach_stdio_tails :: proc(res: ^Test_Run_Result, stdout_path, stderr_path: string, alloc: mem.Allocator) {
	if res == nil || res._arena == nil {
		return
	}
	res.stdout_tail = _read_clean_tail(res._arena, stdout_path, MAX_STDIO_TAIL_BYTES, alloc)
	res.stderr_tail = _read_clean_tail(res._arena, stderr_path, MAX_STDIO_TAIL_BYTES, alloc)
}

@(private = "file", require_results)
_read_clean_tail :: proc(a: ^arena.Arena, path: string, max_bytes: int, alloc: mem.Allocator) -> string {
	if len(path) == 0 || !os.is_file(path) {
		return ""
	}
	data, err := os.read_entire_file(path, alloc)
	if err != nil || len(data) == 0 {
		if len(data) > 0 {
			delete(data, alloc)
		}
		return ""
	}
	defer delete(data, alloc)

	s := string(data)
	if len(s) > max_bytes {
		start := len(s) - max_bytes
		// Advance past any UTF-8 continuation bytes.
		for start < len(s) && (s[start] & 0xc0) == 0x80 {
			start += 1
		}
		s = s[start:]
	}
	// Strip ANSI escapes and verify UTF-8 cleanliness via `_strip_ansi_arena`.
	cleaned := _strip_ansi_arena(a, s)
	_ = utf8.RUNE_ERROR
	return strings.trim_space(cleaned)
}
