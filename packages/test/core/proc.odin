#+vet explicit-allocators
package test_core

import "core:mem"
import "core:os"
import "core:strings"

// Options for running a subprocess in its own process group with a hard timeout
// and file-redirected stdio (zero 64 KiB pipe deadlock risk).
Proc_Options :: struct {
	argv:          []string,
	working_dir:   string,
	env_overrides: []Env_Var, // Merged into inherited environment (matching keys replaced).
	replace_env:   bool,      // If true, use only `env_overrides` without inheriting parent env.
	stdout_path:   string,    // Redirect stdout to this file; empty redirects to `/dev/null`.
	stderr_path:   string,    // Redirect stderr to this file; empty redirects to `/dev/null`.
	timeout_ms:    i64,       // <= 0 disables timeout.
	kill_grace_ms: i64,       // Grace period between SIGTERM and SIGKILL on timeout (default 250ms).
}

// Value-only subprocess execution result (owns zero heap memory).
Proc_Result :: struct {
	pid:        i64,
	pgid:       i64,
	exit_code:  int,
	signal:     int,
	timed_out:  bool,
	exited:     bool,
	elapsed_ms: i64,
	err:        Proc_Error,
	err_errno:  int,
}

// Runs `opts.argv` in a dedicated process group (`PGID == child PID`), redirecting
// stdout/stderr directly to files to avoid pipe buffer deadlocks. On timeout, kills
// the ENTIRE process group (`SIGTERM` -> `kill_grace_ms` grace -> `SIGKILL`) before
// reaping the leader synchronously so zero zombies, orphan grandchildren, or recycled
// PID races can occur.
//
// Exposed publicly so downstream modules (`mutate`, `fuzz`, CLI runners) reuse the
// same battle-tested anti-zombie PGID engine.
@(require_results)
run_command_with_pgid_timeout :: proc(opts: Proc_Options, alloc: mem.Allocator) -> Proc_Result {
	if len(opts.argv) == 0 || len(opts.argv[0]) == 0 {
		return Proc_Result{err = .Invalid_Command}
	}
	return _run_command_pgid_platform(opts, alloc)
}

// Returns the current OS process ID.
@(require_results)
current_pid :: proc() -> i64 {
	return _current_pid_platform()
}

// Returns true iff `pid` currently exists as an active (non-zombie) OS process.
@(require_results)
pid_is_alive :: proc "contextless" (pid: i64) -> bool {
	if pid <= 0 || pid > i64(max(i32)) {
		return false
	}
	return _pid_is_alive_platform(pid)
}

// Returns true iff at least one active (non-zombie) process in process group `pgid` is alive.
@(require_results)
pgid_is_alive :: proc "contextless" (pgid: i64) -> bool {
	if pgid <= 0 || pgid > i64(max(i32)) {
		return false
	}
	return _pgid_is_alive_platform(pgid)
}

// Returns true iff directory `path` is writable by the current process.
@(private = "package", require_results)
_dir_is_writable :: proc(path: string, alloc: mem.Allocator) -> bool {
	return _dir_is_writable_platform(path, alloc)
}

// Returns true iff `path` exists as a regular file and is executable by the current process.
@(private = "package", require_results)
_is_executable_file :: proc(path: string, alloc: mem.Allocator) -> bool {
	return _is_executable_file_platform(path, alloc)
}

// Canonicalizes `path` via `os.get_absolute_path` (which invokes kernel/POSIX `realpath`,
// resolving macOS `/var` -> `/private/var` and `/tmp` -> `/private/tmp`), falling back
// cleanly to `os.clean_path` when `path` does not exist on disk.
@(private = "package", require_results)
_canonicalize_path_alloc :: proc(path: string, alloc: mem.Allocator) -> (string, bool) {
	if len(path) == 0 {
		return "", true
	}
	if real, rerr := os.get_absolute_path(path, alloc); rerr == nil && len(real) > 0 {
		return real, true
	}
	cleaned, cerr := os.clean_path(path, alloc)
	if cerr != nil {
		return "", false
	}
	return cleaned, true
}

// Makes a discovered executable path absolute BEFORE `fork()` so `chdir(working_dir)`
// inside the child process can never break relative paths (e.g. `./node_modules/.bin/vitest`).
@(private = "file", require_results)
_make_abs_executable :: proc(cand: string, alloc: mem.Allocator) -> (string, bool) {
	if len(cand) == 0 {
		return "", false
	}
	if cand[0] == '/' || (len(cand) >= 3 && cand[1] == ':' && (cand[2] == '/' || cand[2] == '\\')) {
		out, err := strings.clone(cand, alloc)
		return out, err == .None
	}
	if real, rerr := os.get_absolute_path(cand, alloc); rerr == nil && len(real) > 0 {
		return real, true
	}
	cwd, cwd_err := os.get_working_directory(alloc)
	if cwd_err != nil {
		out, err := strings.clone(cand, alloc)
		return out, err == .None
	}
	defer delete(cwd, alloc)
	joined, jok := _join_path_alloc(cwd, cand, alloc)
	if !jok {
		return "", false
	}
	cleaned, cerr := os.clean_path(joined, alloc)
	delete(joined, alloc)
	if cerr != nil {
		return "", false
	}
	return cleaned, true
}

// Resolves `cmd0` to an absolute executable path: if it contains `/`, checks directly
// (relative to `working_dir` if non-absolute); otherwise searches `PATH`.
@(private = "package", require_results)
_resolve_executable_path :: proc(
	cmd0: string,
	working_dir: string,
	alloc: mem.Allocator,
) -> (
	resolved: string,
	found: bool,
) {
	if len(cmd0) == 0 {
		return "", false
	}
	has_slash := strings.index_byte(cmd0, '/') >= 0 || strings.index_byte(cmd0, '\\') >= 0
	if has_slash {
		if cmd0[0] == '/' || len(working_dir) == 0 {
			if _is_executable_file(cmd0, alloc) {
				return _make_abs_executable(cmd0, alloc)
			}
			return "", false
		}
		joined, jok := _join_path_alloc(working_dir, cmd0, alloc)
		if !jok {
			return "", false
		}
		if _is_executable_file(joined, alloc) {
			abs, aok := _make_abs_executable(joined, alloc)
			delete(joined, alloc)
			return abs, aok
		}
		delete(joined, alloc)
		if _is_executable_file(cmd0, alloc) {
			return _make_abs_executable(cmd0, alloc)
		}
		return "", false
	}

	path_env, path_found := os.lookup_env("PATH", alloc)
	if !path_found || len(path_env) == 0 {
		if path_found {
			delete(path_env, alloc)
		}
		return "", false
	}
	defer delete(path_env, alloc)

	dirs, split_err := os.split_path_list(path_env, alloc)
	if split_err != nil {
		return "", false
	}
	defer _free_string_slice(dirs, alloc)

	for dir in dirs {
		if len(dir) == 0 {
			continue
		}
		cand, cok := _join_path_alloc(dir, cmd0, alloc)
		if !cok {
			return "", false
		}
		if _is_executable_file(cand, alloc) {
			abs, aok := _make_abs_executable(cand, alloc)
			delete(cand, alloc)
			return abs, aok
		}
		delete(cand, alloc)
	}
	return "", false
}

// Builds a merged `KEY=VALUE` environment list (replacing matching keys from parent env).
@(private = "package", require_results)
_build_merged_env :: proc(
	overrides: []Env_Var,
	replace_env: bool,
	alloc: mem.Allocator,
) -> (
	env_list: []string,
	ok: bool,
) {
	items, mk_err := make([dynamic]string, 0, len(overrides) + 32, alloc)
	if mk_err != .None {
		return nil, false
	}
	cleanup := true
	defer if cleanup {
		for s in items {
			delete(s, alloc)
		}
		delete(items)
	}

	if !replace_env {
		parent_env, env_err := os.environ(alloc)
		if env_err != nil {
			return nil, false
		}
		defer {
			for s in parent_env {
				delete(s, alloc)
			}
			delete(parent_env, alloc)
		}

		for entry in parent_env {
			eq := strings.index_byte(entry, '=')
			if eq <= 0 {
				continue
			}
			key := entry[:eq]
			overridden := false
			for ov in overrides {
				if ov.key == key {
					overridden = true
					break
				}
			}
			if overridden {
				continue
			}
			cloned, cerr := strings.clone(entry, alloc)
			if cerr != .None {
				return nil, false
			}
			if _, aerr := append(&items, cloned); aerr != .None {
				delete(cloned, alloc)
				return nil, false
			}
		}
	}

	// Deduplicate overrides (last write wins).
	for ov, idx in overrides {
		if len(ov.key) == 0 {
			continue
		}
		later_same := false
		for j := idx + 1; j < len(overrides); j += 1 {
			if overrides[j].key == ov.key {
				later_same = true
				break
			}
		}
		if later_same {
			continue
		}
		buf, berr := make([]u8, len(ov.key) + 1 + len(ov.value), alloc)
		if berr != .None {
			return nil, false
		}
		copy(buf[:len(ov.key)], ov.key)
		buf[len(ov.key)] = '='
		copy(buf[len(ov.key) + 1:], ov.value)
		if _, aerr := append(&items, string(buf)); aerr != .None {
			delete(buf, alloc)
			return nil, false
		}
	}

	cleanup = false
	return items[:], true
}

@(private = "package")
_free_string_slice :: proc(items: []string, alloc: mem.Allocator) {
	for s in items {
		delete(s, alloc)
	}
	delete(items, alloc)
}

@(private = "package", require_results)
_join_path_alloc :: proc(a, b: string, alloc: mem.Allocator) -> (string, bool) {
	if len(a) == 0 {
		out, err := strings.clone(b, alloc)
		return out, err == .None
	}
	if len(b) == 0 {
		out, err := strings.clone(a, alloc)
		return out, err == .None
	}
	a_slash := a[len(a) - 1] == '/'
	b_slash := b[0] == '/'
	b_part := b[1:] if b_slash else b
	need_sep := !a_slash
	total := len(a) + len(b_part) + (1 if need_sep else 0)
	buf, err := make([]u8, total, alloc)
	if err != .None {
		return "", false
	}
	copy(buf[:len(a)], a)
	off := len(a)
	if need_sep {
		buf[off] = '/'
		off += 1
	}
	copy(buf[off:], b_part)
	return string(buf), true
}
