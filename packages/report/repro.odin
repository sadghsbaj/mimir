#+vet explicit-allocators
package mimir_report

import "core:mem"
import "core:os"
import "core:strings"
import test_core "mimir_test:core"

// Execute a repro shell script via `/bin/sh -eu` in its own process group with a hard timeout
// and bounded output capture. Cleans up temp files and any spawned grandchildren on timeout.
@(require_results)
run_repro_script :: proc(
	script: string,
	working_dir: string,
	timeout_ms: int,
	allocator: mem.Allocator,
) -> (
	Repro_Result,
	Report_Error,
) {
	if len(strings.trim_space(script)) == 0 {
		return {}, report_err_make(.Usage_Or_Config, "repro script is empty", "", allocator)
	}

	eff_timeout := timeout_ms
	if eff_timeout <= 0 {
		eff_timeout = DEFAULT_REPRO_TIMEOUT_MS
	} else if eff_timeout < MIN_REPRO_TIMEOUT_MS {
		eff_timeout = MIN_REPRO_TIMEOUT_MS
	} else if eff_timeout > MAX_REPRO_TIMEOUT_MS {
		eff_timeout = MAX_REPRO_TIMEOUT_MS
	}

	tmp_dir, terr := os.make_directory_temp("", "mimir-repro-*", allocator)
	if terr != nil {
		return {}, report_err_makef(
			.IO_Error,
			"",
			allocator,
			"failed to create repro temp dir: %s",
			os.error_string(terr),
		)
	}
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, allocator)
	}

	script_path, jerr1 := os.join_path({tmp_dir, "repro.sh"}, allocator)
	if jerr1 != .None {
		return {}, report_err_make(.IO_Error, "failed to construct repro script path", "", allocator)
	}
	defer delete(script_path, allocator)

	stdout_path, jerr2 := os.join_path({tmp_dir, "stdout.log"}, allocator)
	if jerr2 != .None {
		return {}, report_err_make(.IO_Error, "failed to construct repro stdout path", "", allocator)
	}
	defer delete(stdout_path, allocator)

	stderr_path, jerr3 := os.join_path({tmp_dir, "stderr.log"}, allocator)
	if jerr3 != .None {
		return {}, report_err_make(.IO_Error, "failed to construct repro stderr path", "", allocator)
	}
	defer delete(stderr_path, allocator)

	normalized := _normalize_lf(script, allocator)
	defer delete(normalized, allocator)

	if werr := atomic_write_file_no_symlink(
		script_path,
		transmute([]u8)normalized,
		os.perm_number(0o600),
		allocator,
	); !report_err_ok(werr) {
		return {}, werr
	}

	argv := [3]string{"/bin/sh", "-eu", script_path}
	proc_res := test_core.run_command_with_pgid_timeout(
		test_core.Proc_Options{
			argv          = argv[:],
			working_dir   = working_dir,
			stdout_path   = stdout_path,
			stderr_path   = stderr_path,
			timeout_ms    = i64(eff_timeout),
			kill_grace_ms = 250,
		},
		allocator,
	)

	if proc_res.err != .None && proc_res.err != .Timeout {
		return {}, report_err_makef(
			.IO_Error,
			"ensure /bin/sh is available and working_dir exists",
			allocator,
			"failed to execute repro script (proc_err=%v, errno=%d)",
			proc_res.err,
			proc_res.err_errno,
		)
	}

	out_str, out_trunc := _read_capture_file_bounded(stdout_path, MAX_REPRO_OUTPUT_BYTES, allocator)
	err_str, err_trunc := _read_capture_file_bounded(stderr_path, MAX_REPRO_OUTPUT_BYTES, allocator)

	exit_code := proc_res.exit_code
	if proc_res.timed_out {
		exit_code = 124
	} else if !proc_res.exited && proc_res.signal > 0 {
		exit_code = 128 + proc_res.signal
	}

	return Repro_Result{
		exit_code  = exit_code,
		timed_out  = proc_res.timed_out,
		elapsed_ms = proc_res.elapsed_ms,
		stdout     = out_str,
		stderr     = err_str,
		truncated  = out_trunc || err_trunc,
		allocator  = allocator,
	}, {}
}

@(private = "file", require_results)
_normalize_lf :: proc(s: string, allocator: mem.Allocator) -> string {
	sb: strings.Builder
	strings.builder_init_len_cap(&sb, 0, len(s) + 1, allocator)
	for i := 0; i < len(s); i += 1 {
		if s[i] == '\r' && i + 1 < len(s) && s[i + 1] == '\n' {
			continue
		}
		strings.write_byte(&sb, s[i])
	}
	if len(s) == 0 || s[len(s) - 1] != '\n' {
		strings.write_byte(&sb, '\n')
	}
	return strings.to_string(sb)
}
