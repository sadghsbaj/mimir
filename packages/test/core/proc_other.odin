#+vet explicit-allocators
#+build !linux
#+build !darwin
#+build !freebsd
#+build !netbsd
#+build !openbsd
package test_core

import "core:mem"
import "core:os"
import "core:time"

@(private = "package", require_results)
_current_pid_platform :: proc() -> i64 {
	return i64(os.get_pid())
}

@(private = "package", require_results)
_pid_is_alive_platform :: proc "contextless" (pid: i64) -> bool {
	return pid > 0
}

@(private = "package", require_results)
_pgid_is_alive_platform :: proc "contextless" (pgid: i64) -> bool {
	return pgid > 0
}

@(private = "package", require_results)
_dir_is_writable_platform :: proc(path: string, alloc: mem.Allocator) -> bool {
	probe, ok := _join_path_alloc(path, ".mimir-probe.tmp", alloc)
	if !ok {
		return false
	}
	defer delete(probe, alloc)
	if err := os.write_entire_file(probe, ""); err != nil {
		return false
	}
	_ = os.remove(probe)
	return true
}

@(private = "package", require_results)
_is_executable_file_platform :: proc(path: string, alloc: mem.Allocator) -> bool {
	_ = alloc
	return os.is_file(path)
}

@(private = "package", require_results)
_run_command_pgid_platform :: proc(opts: Proc_Options, alloc: mem.Allocator) -> Proc_Result {
	env_strs, env_ok := _build_merged_env(opts.env_overrides, opts.replace_env, alloc)
	if !env_ok {
		return Proc_Result{err = .OOM}
	}
	defer _free_string_slice(env_strs, alloc)

	out_file: ^os.File = nil
	err_file: ^os.File = nil
	same_stdio := len(opts.stdout_path) > 0 && opts.stdout_path == opts.stderr_path

	if len(opts.stdout_path) > 0 {
		f, ferr := os.open(opts.stdout_path, {.Write, .Create, .Trunc}, os.perm(0o644))
		if ferr != nil {
			return Proc_Result{err = .IO_Error}
		}
		out_file = f
	}
	defer if out_file != nil {
		_ = os.close(out_file)
	}

	if same_stdio {
		err_file = out_file
	} else if len(opts.stderr_path) > 0 {
		f, ferr := os.open(opts.stderr_path, {.Write, .Create, .Trunc}, os.perm(0o644))
		if ferr != nil {
			return Proc_Result{err = .IO_Error}
		}
		err_file = f
	}
	defer if err_file != nil && !same_stdio {
		_ = os.close(err_file)
	}

	start_tick := time.tick_now()
	proc_handle, start_err := os.process_start(os.Process_Desc{
		working_dir = opts.working_dir,
		command     = opts.argv,
		env         = env_strs,
		stdout      = out_file,
		stderr      = err_file,
	})
	if start_err != nil {
		return Proc_Result{err = .Spawn_Failed}
	}

	wait_timeout := os.TIMEOUT_INFINITE
	if opts.timeout_ms > 0 {
		wait_timeout = time.Duration(opts.timeout_ms) * time.Millisecond
	}

	state, wait_err := os.process_wait(proc_handle, wait_timeout)
	timed_out := false
	final_err: Proc_Error = .None
	if wait_err == .Timeout {
		timed_out = true
		final_err = .Timeout
		_ = os.process_kill(proc_handle)
		state, _ = os.process_wait(proc_handle)
	} else if wait_err != nil {
		final_err = .IO_Error
	}

	elapsed_ms := i64(time.duration_milliseconds(time.tick_since(start_tick)))
	return Proc_Result{
		pid        = i64(state.pid),
		pgid       = i64(state.pid),
		exit_code  = state.exit_code,
		signal     = state.signal,
		timed_out  = timed_out,
		exited     = state.exited,
		elapsed_ms = elapsed_ms,
		err        = final_err,
	}
}
