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

@(private = "file", require_results)
_state_mkdir_all_concurrent :: proc(dir: string, perm: os.Permissions) -> bool {
	if len(dir) == 0 {
		return false
	}
	if os.is_directory(dir) {
		return true
	}
	if os.exists(dir) {
		return false
	}
	attempts := 8
	for i in 0 ..< len(dir) {
		if dir[i] == '/' || dir[i] == '\\' {
			attempts += 1
		}
	}
	for _ in 0 ..< attempts {
		err := os.make_directory_all(dir, perm)
		if err == nil || os.is_directory(dir) {
			return true
		}
		if err != .Exist {
			return false
		}
		if os.exists(dir) && !os.is_directory(dir) {
			return false
		}
	}
	return os.is_directory(dir)
}

@(private = "file", require_results)
_state_resolve_realpath :: proc(p: string, allocator: mem.Allocator) -> (string, bool) {
	pc, err := strings.clone_to_cstring(p, allocator)
	if err != .None {
		return "", false
	}
	defer delete(pc, allocator)
	buf: [4096]u8
	res := posix.realpath(pc, &buf[0])
	if res == nil {
		return "", false
	}
	cloned, cerr := strings.clone(string(res), allocator)
	return cloned, cerr == .None
}

@(private = "file", require_results)
_state_is_symlink_lstat :: proc(p: string, allocator: mem.Allocator) -> bool {
	pc, err := strings.clone_to_cstring(p, allocator)
	if err != .None {
		return false
	}
	defer delete(pc, allocator)
	st: posix.stat_t
	if posix.lstat(pc, &st) != .OK {
		return false
	}
	return posix.S_ISLNK(st.st_mode)
}

@(private = "file", require_results)
_state_is_strictly_within :: proc "contextless" (cand, root: string) -> bool {
	if len(root) == 0 || len(cand) <= len(root) {
		return false
	}
	if root == "/" {
		return cand[0] == '/' && len(cand) > 1
	}
	return cand[:len(root)] == root && cand[len(root)] == '/'
}

@(private = "file", require_results)
_state_is_within_or_eq :: proc "contextless" (cand, root: string) -> bool {
	return cand == root || _state_is_strictly_within(cand, root)
}

@(private = "file", require_results)
_state_lexical_abs_clean :: proc(p: string, allocator: mem.Allocator) -> (string, bool) {
	if filepath.is_abs(p) {
		cl, err := filepath.clean(p, allocator)
		return cl, err == .None
	}
	cwd, cerr := os.get_working_directory(allocator)
	if cerr != nil {
		return "", false
	}
	defer delete(cwd, allocator)
	joined, jerr := filepath.join({cwd, p}, allocator)
	if jerr != .None {
		return "", false
	}
	defer delete(joined, allocator)
	cl, cl_err := filepath.clean(joined, allocator)
	return cl, cl_err == .None
}

// Verify `candidate` is strictly confined inside canonical `root` (blocks `..`, escaping symlinks,
// dangling leaf/ancestor symlinks, and `candidate == root`).
@(private = "file", require_results)
_state_confine_cache_path :: proc(
	root: string,
	candidate: string,
	allocator: mem.Allocator,
) -> (string, bool) {
	if len(root) == 0 || len(candidate) == 0 {
		return "", false
	}
	lex_root, lr_ok := _state_lexical_abs_clean(root, allocator)
	if !lr_ok {
		return "", false
	}
	defer delete(lex_root, allocator)

	canon_root := lex_root
	owns_canon := false
	if rp, ok := _state_resolve_realpath(lex_root, allocator); ok {
		canon_root = rp
		owns_canon = true
	}
	defer if owns_canon {
		delete(canon_root, allocator)
	}

	joined := candidate
	owns_joined := false
	if !filepath.is_abs(candidate) {
		j, jerr := filepath.join({canon_root, candidate}, allocator)
		if jerr != .None {
			return "", false
		}
		joined = j
		owns_joined = true
	}
	defer if owns_joined {
		delete(joined, allocator)
	}

	lex_cand, lc_ok := _state_lexical_abs_clean(joined, allocator)
	if !lc_ok {
		return "", false
	}

	// Normalize non-canonical `lex_root` prefix to `canon_root` (e.g. macOS `/var` -> `/private/var`).
	if !_state_is_strictly_within(lex_cand, canon_root) {
		if _state_is_strictly_within(lex_cand, lex_root) {
			suffix := lex_cand[len(lex_root):]
			rewritten, rw_err := strings.concatenate({canon_root, suffix}, allocator)
			delete(lex_cand, allocator)
			if rw_err != .None {
				return "", false
			}
			lex_cand = rewritten
		} else {
			delete(lex_cand, allocator)
			return "", false
		}
	}

	if _state_is_symlink_lstat(lex_cand, allocator) {
		if rp, ok := _state_resolve_realpath(lex_cand, allocator); ok {
			delete(lex_cand, allocator)
			if !_state_is_strictly_within(rp, canon_root) {
				delete(rp, allocator)
				return "", false
			}
			return rp, true
		}
		delete(lex_cand, allocator)
		return "", false
	}

	if rp, ok := _state_resolve_realpath(lex_cand, allocator); ok {
		delete(lex_cand, allocator)
		if !_state_is_strictly_within(rp, canon_root) {
			delete(rp, allocator)
			return "", false
		}
		return rp, true
	}

	// Walk strictly below `canon_root` up to deepest existing ancestor and reject escaping/dangling symlinks.
	probe := lex_cand
	for len(probe) > len(canon_root) {
		parent := filepath.dir(probe)
		if parent == probe || len(parent) == 0 || !_state_is_strictly_within(parent, canon_root) {
			break
		}
		if _state_is_symlink_lstat(parent, allocator) {
			if rp, ok := _state_resolve_realpath(parent, allocator); ok {
				within := _state_is_within_or_eq(rp, canon_root)
				delete(rp, allocator)
				if !within {
					delete(lex_cand, allocator)
					return "", false
				}
				break
			}
			delete(lex_cand, allocator)
			return "", false
		}
		if rp, ok := _state_resolve_realpath(parent, allocator); ok {
			if owns_canon && !_state_is_within_or_eq(rp, canon_root) {
				delete(rp, allocator)
				delete(lex_cand, allocator)
				return "", false
			}
			delete(rp, allocator)
			break
		}
		probe = parent
	}

	return lex_cand, true
}

@(private = "file", require_results)
_state_has_escaping_or_dangling_symlink :: proc(path: string, allocator: mem.Allocator) -> bool {
	if len(path) == 0 {
		return true
	}
	cur, ok := _state_lexical_abs_clean(path, allocator)
	if !ok {
		return true
	}
	defer delete(cur, allocator)

	probe := cur
	for len(probe) > 1 {
		if _state_is_symlink_lstat(probe, allocator) {
			rp, rok := _state_resolve_realpath(probe, allocator)
			if !rok {
				return true
			}
			defer delete(rp, allocator)
			parent := filepath.dir(probe)
			prp, pok := _state_resolve_realpath(parent, allocator)
			if !pok {
				return true
			}
			defer delete(prp, allocator)
			if !_state_is_within_or_eq(rp, prp) {
				return true
			}
		}
		parent := filepath.dir(probe)
		if parent == probe || len(parent) == 0 {
			break
		}
		probe = parent
	}
	return false
}

@(private = "file", require_results)
_state_write_gitignore_atomic :: proc(cache_root: string, allocator: mem.Allocator) -> bool {
	if !_state_mkdir_all_concurrent(cache_root, os.perm(0o755)) {
		return false
	}
	gi_path, err := filepath.join({cache_root, ".gitignore"}, allocator)
	if err != .None {
		return false
	}
	defer delete(gi_path, allocator)
	if os.exists(gi_path) {
		return true
	}

	payload := transmute([]u8)string("*\n")
	pid := os.get_pid()
	for _ in 0 ..< 8 {
		rnd: [8]u8
		crypto.rand_bytes(rnd[:])
		tag := u64(rnd[0]) | (u64(rnd[1]) << 8) | (u64(rnd[2]) << 16) | (u64(rnd[3]) << 24) |
			(u64(rnd[4]) << 32) | (u64(rnd[5]) << 40) | (u64(rnd[6]) << 48) | (u64(rnd[7]) << 56)

		tmp_path := fmt.aprintf("%s.tmp.%d.%016x", gi_path, pid, tag, allocator = allocator)
		tmp_c, tcerr := strings.clone_to_cstring(tmp_path, allocator)
		if tcerr != .None {
			delete(tmp_path, allocator)
			return false
		}

		fd := posix.open(
			tmp_c,
			{.WRONLY, .CREAT, .EXCL, .NOFOLLOW, .CLOEXEC},
			{.IRUSR, .IWUSR, .IRGRP, .IROTH},
		)
		if fd < 0 {
			eno := posix.errno()
			delete(tmp_c, allocator)
			delete(tmp_path, allocator)
			if eno == .EEXIST {
				continue
			}
			return os.exists(gi_path)
		}

		off := 0
		write_ok := true
		for off < len(payload) {
			rem := len(payload) - off
			n := posix.write(fd, &payload[off], c.size_t(rem))
			if n < 0 {
				if posix.errno() == .EINTR {
					continue
				}
				write_ok = false
				break
			}
			if n == 0 {
				write_ok = false
				break
			}
			off += int(n)
		}
		close_ok := posix.close(fd) == .OK
		if !write_ok || !close_ok {
			_ = posix.unlink(tmp_c)
			delete(tmp_c, allocator)
			delete(tmp_path, allocator)
			return os.exists(gi_path)
		}

		if rerr := os.rename(tmp_path, gi_path); rerr != nil {
			_ = posix.unlink(tmp_c)
			delete(tmp_c, allocator)
			delete(tmp_path, allocator)
			return os.exists(gi_path)
		}
		delete(tmp_c, allocator)
		delete(tmp_path, allocator)
		return true
	}
	return os.exists(gi_path)
}

// Resolve the unified root cache directory and `<cache_dir>/browser` subdirectory.
// Defaults `cache_dir` to `.mimir/cache` inside `workspace_root` (or cwd if empty).
// Enforces canonical symlink confinement inside `workspace_root`.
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

	raw_cache := cache_dir if len(cache_dir) > 0 else ".mimir/cache"
	croot, cok := _state_confine_cache_path(ws, raw_cache, allocator)
	if !cok {
		return "", "", .Invalid_Argument
	}

	bdir, bok := _state_confine_cache_path(croot, "browser", allocator)
	if !bok {
		delete(croot, allocator)
		return "", "", .Invalid_Argument
	}
	return croot, bdir, .None
}

// Ensure root `<cache_root>` exists and `<cache_root>/.gitignore` contains exact `"*\n"`.
// Fails closed if `cache_root` escapes `project_root` (when given) or contains an escaping/dangling symlink.
ensure_cache_root_gitignore :: proc(
	cache_root: string,
	allocator: mem.Allocator,
	project_root: string = "",
) {
	if len(cache_root) == 0 {
		return
	}
	if len(project_root) > 0 {
		confined, ok := _state_confine_cache_path(project_root, cache_root, allocator)
		if !ok {
			return
		}
		defer delete(confined, allocator)
		_ = _state_write_gitignore_atomic(confined, allocator)
		return
	}
	if _state_has_escaping_or_dangling_symlink(cache_root, allocator) {
		return
	}
	_ = _state_write_gitignore_atomic(cache_root, allocator)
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
