#+vet explicit-allocators
package browser_daemon

import "core:c"
import "core:crypto"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sys/posix"
import "mimir:arena"
import "mimir:source"
import json "../../json"
import cdp "mimir_browser:cdp"
import bproc "mimir_browser:proc"

DEFAULT_IDLE_TIMEOUT_S :: 900 // 15 minutes

Daemon_State :: struct {
	pid:             i32,
	pgid:            i32,
	session_name:    string,
	sock_path:       string,
	token:           string,
	ws_url:          string,
	started_unix_ms: i64,
	idle_timeout_s:  int,
	allocator:       mem.Allocator,
}

daemon_state_destroy :: proc(st: ^Daemon_State) {
	if st == nil || st.allocator.procedure == nil {
		return
	}
	a := st.allocator
	delete(st.session_name, a)
	delete(st.sock_path, a)
	delete(st.token, a)
	delete(st.ws_url, a)
	st^ = {}
}

// Resolve the unified root cache directory and `<cache_dir>/browser` subdirectory.
// Defaults `cache_dir` to `.mimir/cache` inside `workspace_root` (or cwd if empty).
@(require_results)
resolve_browser_cache_dirs :: proc(
	workspace_root: string,
	cache_dir: string,
	allocator: mem.Allocator,
) -> (cache_root: string, browser_dir: string, err: Daemon_Error) {
	raw_ws := workspace_root
	owns_raw := false
	if len(raw_ws) == 0 {
		cwd, cerr := os.get_working_directory(allocator)
		if cerr != nil {
			return "", "", .IO_Error
		}
		raw_ws = cwd
		owns_raw = true
	}
	defer if owns_raw {
		delete(raw_ws, allocator)
	}

	ws, clean_err := filepath.clean(raw_ws, allocator)
	if clean_err != .None {
		return "", "", .Alloc_Failed
	}
	defer delete(ws, allocator)

	croot := ""
	if len(cache_dir) > 0 {
		if filepath.is_abs(cache_dir) {
			cl, cerr := filepath.clean(cache_dir, allocator)
			if cerr != .None {
				return "", "", .Alloc_Failed
			}
			croot = cl
		} else {
			joined, jerr := filepath.join({ws, cache_dir}, allocator)
			if jerr != .None {
				return "", "", .Alloc_Failed
			}
			cl, cerr := filepath.clean(joined, allocator)
			delete(joined, allocator)
			if cerr != .None {
				return "", "", .Alloc_Failed
			}
			croot = cl
		}
	} else {
		joined, jerr := filepath.join({ws, ".mimir", "cache"}, allocator)
		if jerr != .None {
			return "", "", .Alloc_Failed
		}
		croot = joined
	}

	bdir, bjerr := filepath.join({croot, "browser"}, allocator)
	if bjerr != .None {
		delete(croot, allocator)
		return "", "", .Alloc_Failed
	}
	return croot, bdir, .None
}

// Ensure root `<cache_root>` exists and `<cache_root>/.gitignore` contains exact `"*\n"`.
ensure_cache_root_gitignore :: proc(cache_root: string, allocator: mem.Allocator) {
	if len(cache_root) == 0 {
		return
	}
	if !os.is_directory(cache_root) {
		if mk_err := os.make_directory_all(cache_root, os.perm(0o755)); mk_err != nil && !os.is_directory(cache_root) {
			return
		}
	}
	gi_path, err := filepath.join({cache_root, ".gitignore"}, allocator)
	if err != .None {
		return
	}
	defer delete(gi_path, allocator)
	if !os.exists(gi_path) {
		_ = os.write_entire_file(gi_path, transmute([]u8)string("*\n"))
	}
}

@(require_results)
resolve_state_path :: proc(
	workspace_root: string,
	session_name: string,
	allocator: mem.Allocator,
	cache_dir: string = "",
) -> (string, Daemon_Error) {
	sess := sanitize_session_name(session_name, allocator)
	defer delete(sess, allocator)

	cache_root, browser_dir, rerr := resolve_browser_cache_dirs(workspace_root, cache_dir, allocator)
	if rerr != .None {
		return "", rerr
	}
	delete(cache_root, allocator)
	defer delete(browser_dir, allocator)

	fname := fmt.aprintf("daemon-%s.json", sess, allocator = allocator)
	defer delete(fname, allocator)

	full, jerr := filepath.join({browser_dir, fname}, allocator)
	if jerr != .None {
		return "", .Alloc_Failed
	}
	return full, .None
}

// Derive the exclusive flock file path corresponding to `state_path`.
@(require_results)
resolve_lock_path_from_state :: proc(state_path: string, allocator: mem.Allocator) -> (string, Daemon_Error) {
	if len(state_path) == 0 {
		return "", .Invalid_Argument
	}
	base := strings.trim_suffix(state_path, ".json")
	full, err := strings.concatenate({base, ".lock"}, allocator)
	if err != .None {
		return "", .Alloc_Failed
	}
	return full, .None
}

// A-P0-13: Atomic owner-only 0600 state write via O_CREAT|O_EXCL|O_NOFOLLOW temp file + rename().
state_write :: proc(path: string, st: ^Daemon_State, allocator: mem.Allocator) -> Daemon_Error {
	if len(path) == 0 || st == nil {
		return .Invalid_Argument
	}
	parent := filepath.dir(path)
	if !ensure_secure_dir(parent, allocator) {
		return .IO_Error
	}

	w: cdp.JSON_Writer
	if cdp.jw_init(&w, 256, allocator) != .None {
		return .Alloc_Failed
	}
	defer cdp.jw_destroy(&w)

	cdp.jw_begin_object(&w)
	cdp.jw_kv_int(&w, "pid", i64(st.pid))
	cdp.jw_kv_int(&w, "pgid", i64(st.pgid))
	cdp.jw_kv_string(&w, "session_name", st.session_name)
	cdp.jw_kv_string(&w, "sock_path", st.sock_path)
	cdp.jw_kv_string(&w, "token", st.token)
	cdp.jw_kv_string(&w, "ws_url", st.ws_url)
	cdp.jw_kv_int(&w, "started_unix_ms", st.started_unix_ms)
	cdp.jw_kv_int(&w, "idle_timeout_s", i64(st.idle_timeout_s))
	cdp.jw_end_object(&w)
	if !cdp.jw_ok(&w) {
		return .Alloc_Failed
	}

	rnd: [8]u8
	crypto.rand_bytes(rnd[:])
	tag := u64(rnd[0]) | (u64(rnd[1]) << 8) | (u64(rnd[2]) << 16) | (u64(rnd[3]) << 24) |
		(u64(rnd[4]) << 32) | (u64(rnd[5]) << 40) | (u64(rnd[6]) << 48) | (u64(rnd[7]) << 56)

	tmp_path := fmt.aprintf("%s.tmp.%d.%016x", path, os.get_pid(), tag, allocator = allocator)
	defer delete(tmp_path, allocator)
	tmp_c, tcerr := strings.clone_to_cstring(tmp_path, allocator)
	if tcerr != .None {
		return .Alloc_Failed
	}
	defer delete(tmp_c, allocator)

	fd := posix.open(tmp_c, {.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC}, {.IRUSR, .IWUSR})
	if fd < 0 {
		return .IO_Error
	}

	payload := transmute([]u8)cdp.jw_string(&w)
	off := 0
	for off < len(payload) {
		rem := len(payload) - off
		n := posix.write(fd, &payload[off], c.size_t(rem))
		if n < 0 {
			if posix.errno() == .EINTR {
				continue
			}
			_ = posix.close(fd)
			_ = posix.unlink(tmp_c)
			return .IO_Error
		}
		if n == 0 {
			_ = posix.close(fd)
			_ = posix.unlink(tmp_c)
			return .IO_Error
		}
		off += int(n)
	}
	if posix.close(fd) != .OK {
		_ = posix.unlink(tmp_c)
		return .IO_Error
	}

	if rerr := os.rename(tmp_path, path); rerr != nil {
		_ = posix.unlink(tmp_c)
		return .IO_Error
	}
	return .None
}

@(require_results)
state_read :: proc(path: string, allocator: mem.Allocator) -> (Daemon_State, Daemon_Error) {
	if len(path) == 0 || !os.is_file(path) {
		return {}, .State_Not_Found
	}
	data, err := os.read_entire_file(path, allocator)
	if err != nil {
		return {}, .State_Not_Found
	}
	defer delete(data, allocator)

	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 512 * 1024}) != nil {
		return {}, .Alloc_Failed
	}
	defer arena.destroy(&a)

	sf := source.Source_File{text = string(data)}
	pr := json.parse(&a, &sf, nil, json.JSON_OPTIONS_STRICT)
	if pr.has_errors || pr.doc == nil || !pr.doc.has_root {
		return {}, .Protocol_Error
	}
	obj, ok := json.value_object(&pr.doc.root)
	if !ok {
		return {}, .Protocol_Error
	}

	pid, _ := json.object_get_int(obj, "pid")
	pgid, _ := json.object_get_int(obj, "pgid")
	sname, _ := json.object_get_string(obj, "session_name")
	spath, _ := json.object_get_string(obj, "sock_path")
	tok, _ := json.object_get_string(obj, "token")
	wsu, _ := json.object_get_string(obj, "ws_url")
	started, _ := json.object_get_int(obj, "started_unix_ms")
	idle_s, _ := json.object_get_int(obj, "idle_timeout_s")

	sn_c, _ := strings.clone(sname, allocator)
	sp_c, _ := strings.clone(spath, allocator)
	tk_c, _ := strings.clone(tok, allocator)
	ws_c, _ := strings.clone(wsu, allocator)

	return Daemon_State{
		pid             = i32(pid),
		pgid            = i32(pgid),
		session_name    = sn_c,
		sock_path       = sp_c,
		token           = tk_c,
		ws_url          = ws_c,
		started_unix_ms = started,
		idle_timeout_s  = int(idle_s),
		allocator       = allocator,
	}, .None
}

@(require_results)
is_pid_non_zombie :: proc(pid: i32, allocator: mem.Allocator) -> bool {
	if !bproc.is_pid_alive(pid) {
		return false
	}
	when ODIN_OS == .Linux {
		stat_path := fmt.aprintf("/proc/%d/stat", pid, allocator = allocator)
		defer delete(stat_path, allocator)
		data, err := os.read_entire_file(stat_path, allocator)
		if err != nil {
			return false
		}
		defer delete(data, allocator)
		s := string(data)
		rparen := strings.last_index_byte(s, ')')
		if rparen >= 0 && rparen + 2 < len(s) {
			state_ch := s[rparen + 2]
			if state_ch == 'Z' || state_ch == 'X' {
				return false
			}
		}
	} else {
		_ = allocator
	}
	return true
}

@(private = "file")
is_socket_listening :: proc(sock_path: string) -> bool {
	if len(sock_path) == 0 {
		return false
	}
	fd, err := unix_connect(sock_path)
	if err != .None {
		return false
	}
	_ = posix.close(fd)
	return true
}

// A-P1-2: Verify non-zombie PID AND active socket liveness before treating daemon as live.
// Only unlinks socket paths that match `expected_sock_path` and pass `lstat` `S_ISSOCK`!
// Returns true if stale artifacts were cleaned (or no state existed), false if daemon is live.
cleanup_stale_daemon :: proc(
	state_path: string,
	expected_sock_path: string,
	allocator: mem.Allocator,
) -> bool {
	st, err := state_read(state_path, allocator)
	if err == .State_Not_Found {
		if len(expected_sock_path) > 0 && is_socket_file_not_symlink(expected_sock_path, allocator) {
			if is_socket_listening(expected_sock_path) {
				return false
			}
			_ = os.remove(expected_sock_path)
		}
		return true
	}
	if err != .None {
		_ = os.remove(state_path)
		if len(expected_sock_path) > 0 && is_socket_file_not_symlink(expected_sock_path, allocator) {
			if !is_socket_listening(expected_sock_path) {
				_ = os.remove(expected_sock_path)
			}
		}
		return true
	}
	defer daemon_state_destroy(&st)

	// Daemon is considered live ONLY if its PID is alive (non-zombie) AND its socket accepts connections.
	if st.pid > 0 && is_pid_non_zombie(st.pid, allocator) {
		sock_to_probe := st.sock_path if len(st.sock_path) > 0 else expected_sock_path
		if is_socket_listening(sock_to_probe) {
			return false
		}
	}

	// Safe unlink: ONLY remove expected socket path when verified to be a real socket (S_ISSOCK, !S_ISLNK).
	if len(expected_sock_path) > 0 &&
	   (len(st.sock_path) == 0 || st.sock_path == expected_sock_path) &&
	   is_socket_file_not_symlink(expected_sock_path, allocator) {
		_ = os.remove(expected_sock_path)
	}
	_ = os.remove(state_path)
	return true
}
