#+vet explicit-allocators
package browser_daemon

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

@(require_results)
resolve_state_path :: proc(
	workspace_root: string,
	session_name: string,
	allocator: mem.Allocator,
) -> (string, Daemon_Error) {
	sess := sanitize_session_name(session_name, allocator)
	defer delete(sess, allocator)

	ws := workspace_root
	owns_ws := false
	if len(ws) == 0 {
		cwd, cerr := os.get_working_directory(allocator)
		if cerr != nil {
			return "", .IO_Error
		}
		ws = cwd
		owns_ws = true
	}
	defer if owns_ws {
		delete(ws, allocator)
	}

	fname := fmt.aprintf("daemon-%s.json", sess, allocator = allocator)
	defer delete(fname, allocator)

	full, jerr := filepath.join({ws, ".mimir", "cache", "e2e", fname}, allocator)
	if jerr != .None {
		return "", .Alloc_Failed
	}
	return full, .None
}

// Write daemon state file with strict owner-only 0600 permissions.
state_write :: proc(path: string, st: ^Daemon_State, allocator: mem.Allocator) -> Daemon_Error {
	if len(path) == 0 || st == nil {
		return .Invalid_Argument
	}
	parent := filepath.dir(path)
	if len(parent) > 0 && parent != "." && !os.is_directory(parent) {
		if mk_err := os.make_directory_all(parent, os.perm(0o700)); mk_err != nil && !os.is_directory(parent) {
			return .IO_Error
		}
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

	if werr := os.write_entire_file(path, transmute([]u8)cdp.jw_string(&w), os.perm(0o600)); werr != nil {
		return .IO_Error
	}
	if path_c, cerr := strings.clone_to_cstring(path, allocator); cerr == .None {
		_ = posix.chmod(path_c, {.IRUSR, .IWUSR})
		delete(path_c, allocator)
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

// Inspect state file; if its PID is no longer alive, remove stale state file and socket file.
// Returns true if stale artifacts were cleaned (or no state existed), false if daemon is still live.
cleanup_stale_daemon :: proc(
	state_path: string,
	fallback_sock_path: string,
	allocator: mem.Allocator,
) -> bool {
	st, err := state_read(state_path, allocator)
	if err == .State_Not_Found {
		// Still unlink orphaned socket if present without state.
		if len(fallback_sock_path) > 0 && os.exists(fallback_sock_path) {
			_ = os.remove(fallback_sock_path)
		}
		return true
	}
	if err != .None {
		_ = os.remove(state_path)
		if len(fallback_sock_path) > 0 && os.exists(fallback_sock_path) {
			_ = os.remove(fallback_sock_path)
		}
		return true
	}
	defer daemon_state_destroy(&st)

	if st.pid > 0 && bproc.is_pid_alive(st.pid) {
		return false
	}
	if len(st.sock_path) > 0 && os.exists(st.sock_path) {
		_ = os.remove(st.sock_path)
	}
	if len(fallback_sock_path) > 0 && fallback_sock_path != st.sock_path && os.exists(fallback_sock_path) {
		_ = os.remove(fallback_sock_path)
	}
	_ = os.remove(state_path)
	return true
}
