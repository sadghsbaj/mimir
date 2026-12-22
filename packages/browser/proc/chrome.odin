#+vet explicit-allocators
package browser_proc

import "core:crypto"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

DEVTOOLS_PREFIX :: "DevTools listening on "
PROFILE_PREFIX :: "mimir-chrome-"

@(require_results)
parse_devtools_ws_url :: proc(text: string) -> (string, bool) {
	idx := strings.index(text, DEVTOOLS_PREFIX)
	if idx < 0 {
		return "", false
	}
	rest := text[idx + len(DEVTOOLS_PREFIX):]
	end := len(rest)
	for i in 0 ..< len(rest) {
		ch := rest[i]
		if ch == '\r' || ch == '\n' || ch == ' ' || ch == '\t' {
			end = i
			break
		}
	}
	candidate := rest[:end]
	if !strings.has_prefix(candidate, "ws://127.0.0.1:") &&
	   !strings.has_prefix(candidate, "ws://localhost:") &&
	   !strings.has_prefix(candidate, "ws://[::1]:") {
		return "", false
	}
	if !strings.contains(candidate, "/devtools/browser/") {
		return "", false
	}
	return candidate, true
}

// Remove stale `mimir-chrome-<pid>-<rand>` profile dirs belonging to dead PIDs.
sweep_stale_profiles :: proc(profile_root: string, allocator: mem.Allocator) {
	if len(profile_root) == 0 || !os.is_directory(profile_root) {
		return
	}
	entries, err := os.read_directory_by_path(profile_root, 0, allocator)
	if err != nil {
		return
	}
	defer os.file_info_slice_delete(entries, allocator)

	for fi in entries {
		if fi.type != .Directory {
			continue
		}
		if !strings.has_prefix(fi.name, PROFILE_PREFIX) {
			continue
		}
		rest := fi.name[len(PROFILE_PREFIX):]
		dash := strings.index_byte(rest, '-')
		if dash <= 0 {
			continue
		}
		pid, ok := strconv.parse_int(rest[:dash])
		if !ok || pid <= 0 {
			continue
		}
		if !is_pid_alive(i32(pid)) {
			_ = os.remove_all(fi.fullpath)
		}
	}
}

@(private = "file")
create_unique_profile_dir :: proc(
	profile_root: string,
	allocator: mem.Allocator,
) -> (string, Proc_Error) {
	root := profile_root
	owns_root := false
	if len(root) == 0 {
		tmp, terr := os.temp_directory(allocator)
		if terr != nil {
			return "", .Profile_Dir_Failed
		}
		defer delete(tmp, allocator)
		joined, jerr := filepath.join({tmp, "mimir-browser-profiles"}, allocator)
		if jerr != .None {
			return "", .Alloc_Failed
		}
		root = joined
		owns_root = true
	}
	defer if owns_root {
		delete(root, allocator)
	}

	if !os.is_directory(root) {
		if mk_err := os.make_directory_all(root, os.perm(0o700)); mk_err != nil && !os.is_directory(root) {
			return "", .Profile_Dir_Failed
		}
	}

	sweep_stale_profiles(root, allocator)

	rand_buf: [8]u8
	crypto.rand_bytes(rand_buf[:])
	hex_val := u64(rand_buf[0]) |
		(u64(rand_buf[1]) << 8) |
		(u64(rand_buf[2]) << 16) |
		(u64(rand_buf[3]) << 24) |
		(u64(rand_buf[4]) << 32) |
		(u64(rand_buf[5]) << 40) |
		(u64(rand_buf[6]) << 48) |
		(u64(rand_buf[7]) << 56)

	name := fmt.aprintf("%s%d-%016x", PROFILE_PREFIX, os.get_pid(), hex_val, allocator = allocator)
	defer delete(name, allocator)

	full, jerr := filepath.join({root, name}, allocator)
	if jerr != .None {
		return "", .Alloc_Failed
	}
	if !os.is_directory(full) {
		if mk_err := os.make_directory_all(full, os.perm(0o700)); mk_err != nil && !os.is_directory(full) {
			delete(full, allocator)
			return "", .Profile_Dir_Failed
		}
	}
	return full, .None
}

@(private = "file")
Drain_Ctx :: struct {
	fd:    i32,
	ring:  ^Stderr_Ring,
	stop:  ^bool,
	alloc: mem.Allocator,
}

@(private = "file")
stderr_drain_proc :: proc(t: ^thread.Thread) {
	ctx := (^Drain_Ctx)(t.data)
	buf: [2048]u8 = ---
	for {
		if sync.atomic_load_explicit(ctx.stop, .Acquire) {
			break
		}
		n, eof, timed_out, err := poll_fd_read(ctx.fd, buf[:], 100)
		if err || eof {
			break
		}
		if timed_out || n <= 0 {
			continue
		}
		stderr_ring_write(ctx.ring, buf[:n])
	}
	free(ctx, ctx.alloc)
}

@(private)
start_stderr_drain :: proc(
	fd: i32,
	ring: ^Stderr_Ring,
	stop: ^bool,
	allocator: mem.Allocator,
) -> ^thread.Thread {
	if fd < 0 {
		return nil
	}
	ctx, err := new(Drain_Ctx, allocator)
	if err != .None {
		return nil
	}
	ctx^ = Drain_Ctx{
		fd    = fd,
		ring  = ring,
		stop  = stop,
		alloc = allocator,
	}
	th := thread.create(stderr_drain_proc)
	if th == nil {
		free(ctx, allocator)
		return nil
	}
	th.data = ctx
	thread.start(th)
	return th
}

// Launch Chrome/Chromium directly on the caller's main/supervisor thread (NEVER on a short-lived
// worker thread, so Linux PR_SET_PDEATHSIG stays tied to the supervising thread!).
@(require_results)
chrome_launch :: proc(
	opts: Chrome_Options,
	allocator: mem.Allocator,
) -> (cp: ^Chrome_Process, detail_err: string, err: Proc_Error) {
	browser_bin := ""
	if len(strings.trim_space(opts.browser_path)) > 0 {
		if !is_executable_file(opts.browser_path, allocator) {
			msg := fmt.aprintf(
				"E[%s] browser_not_found path=%s",
				DIAG_X_BROWSER_NOT_FOUND,
				opts.browser_path,
				allocator = allocator,
			)
			return nil, msg, .Browser_Not_Found
		}
		c, cerr := strings.clone(opts.browser_path, allocator)
		if cerr != .None {
			return nil, "", .Alloc_Failed
		}
		browser_bin = c
	} else {
		disc, derr := discover_browser(
			Discover_Options{
				cli_browser    = opts.cli_browser,
				config_browser = opts.config_browser,
			},
			allocator,
		)
		if derr != .None {
			msg := ""
			if len(disc.error_msg) > 0 {
				msg, _ = strings.clone(disc.error_msg, allocator)
			}
			discover_result_destroy(&disc)
			return nil, msg, derr
		}
		c, cerr := strings.clone(disc.path, allocator)
		discover_result_destroy(&disc)
		if cerr != .None {
			return nil, "", .Alloc_Failed
		}
		browser_bin = c
	}

	profile_dir, perr := create_unique_profile_dir(opts.profile_root, allocator)
	if perr != .None {
		delete(browser_bin, allocator)
		return nil, "", perr
	}

	argv, aerr := make([dynamic]string, 0, 24 + len(opts.extra_args), allocator)
	if aerr != .None {
		_ = os.remove_all(profile_dir)
		delete(profile_dir, allocator)
		delete(browser_bin, allocator)
		return nil, "", .Alloc_Failed
	}
	defer delete(argv)

	user_data_arg := fmt.aprintf("--user-data-dir=%s", profile_dir, allocator = allocator)
	defer delete(user_data_arg, allocator)

	_, _ = append(&argv, browser_bin)
	_, _ = append(&argv, user_data_arg)
	if !opts.headed {
		_, _ = append(&argv, "--headless=new")
	}
	_, _ = append(&argv,
		"--remote-debugging-port=0",
		"--remote-debugging-address=127.0.0.1",
		"--disable-gpu",
		"--disable-dev-shm-usage",
		"--disable-background-timer-throttling",
		"--disable-backgrounding-occluded-windows",
		"--disable-renderer-backgrounding",
		"--no-first-run",
		"--no-default-browser-check",
		"--disable-extensions",
		"--mute-audio",
	)

	win_size_arg := ""
	if opts.viewport_width > 0 && opts.viewport_height > 0 {
		win_size_arg = fmt.aprintf(
			"--window-size=%d,%d",
			opts.viewport_width,
			opts.viewport_height,
			allocator = allocator,
		)
		_, _ = append(&argv, win_size_arg)
	}
	defer if len(win_size_arg) > 0 {
		delete(win_size_arg, allocator)
	}

	if should_disable_sandbox(opts.sandbox, allocator) {
		_, _ = append(&argv, "--no-sandbox")
	}
	for extra in opts.extra_args {
		_, _ = append(&argv, extra)
	}

	// Isolate XDG config/cache inside the unique profile dir so Chrome 136+ crashpad_handler
	// never fails when $HOME / $XDG_CONFIG_HOME is read-only or sandboxed.
	xdg_cfg, xcfg_err := filepath.join({profile_dir, ".config"}, allocator)
	xdg_cache, xcache_err := filepath.join({profile_dir, ".cache"}, allocator)
	defer {
		if xcfg_err == .None {
			delete(xdg_cfg, allocator)
		}
		if xcache_err == .None {
			delete(xdg_cache, allocator)
		}
	}
	env_overrides := [2]string{}
	env_slice: []string
	if xcfg_err == .None && xcache_err == .None {
		_ = os.make_directory_all(xdg_cfg, os.perm(0o700))
		_ = os.make_directory_all(xdg_cache, os.perm(0o700))
		env_overrides[0] = fmt.aprintf("XDG_CONFIG_HOME=%s", xdg_cfg, allocator = allocator)
		env_overrides[1] = fmt.aprintf("XDG_CACHE_HOME=%s", xdg_cache, allocator = allocator)
		env_slice = env_overrides[:]
	}
	defer {
		if len(env_overrides[0]) > 0 {
			delete(env_overrides[0], allocator)
		}
		if len(env_overrides[1]) > 0 {
			delete(env_overrides[1], allocator)
		}
	}

	child, serr := spawn_process(
		Spawn_Options{
			argv                 = argv[:],
			env                  = env_slice,
			merge_stdout_to_null = true,
			capture_stderr       = true,
			new_process_group    = true,
			pdeathsig_kill       = true,
		},
		allocator,
	)
	if serr != .None {
		_ = os.remove_all(profile_dir)
		delete(profile_dir, allocator)
		delete(browser_bin, allocator)
		return nil, "", serr
	}

	ring, rerr := new(Stderr_Ring, allocator)
	if rerr != .None {
		terminate_child_pgid(&child, 300)
		close_fd(child.stderr_fd)
		_ = os.remove_all(profile_dir)
		delete(profile_dir, allocator)
		delete(browser_bin, allocator)
		return nil, "", .Alloc_Failed
	}

	// Parse `DevTools listening on ws://127.0.0.1:<port>/devtools/browser/<id>` from stderr.
	timeout_ms := opts.startup_timeout_ms if opts.startup_timeout_ms > 0 else 15_000
	deadline := time.Tick{
		_nsec = time.tick_now()._nsec + i64(timeout_ms) * i64(time.Millisecond),
	}

	scan_buf, sb_err := make([dynamic]u8, 0, 4096, allocator)
	if sb_err != .None {
		free(ring, allocator)
		terminate_child_pgid(&child, 300)
		close_fd(child.stderr_fd)
		_ = os.remove_all(profile_dir)
		delete(profile_dir, allocator)
		delete(browser_bin, allocator)
		return nil, "", .Alloc_Failed
	}
	defer delete(scan_buf)

	ws_url := ""
	tmp: [1024]u8 = ---
	for {
		now := time.tick_now()
		if now._nsec >= deadline._nsec {
			stderr_snap := stderr_ring_snapshot(ring, allocator)
			free(ring, allocator)
			terminate_child_pgid(&child, 300)
			close_fd(child.stderr_fd)
			_ = os.remove_all(profile_dir)
			delete(profile_dir, allocator)
			delete(browser_bin, allocator)
			return nil, stderr_snap, .Startup_Timeout
		}
		rem_ms := int(time.tick_diff(now, deadline) / time.Millisecond)
		if rem_ms <= 0 {
			rem_ms = 1
		}
		wait_ms := min(rem_ms, 100)

		n, eof, timed_out, rfail := poll_fd_read(child.stderr_fd, tmp[:], wait_ms)
		if rfail || eof {
			_ = wait_timeout(&child, 200)
			stderr_snap := stderr_ring_snapshot(ring, allocator)
			free(ring, allocator)
			terminate_child_pgid(&child, 300)
			close_fd(child.stderr_fd)
			_ = os.remove_all(profile_dir)
			delete(profile_dir, allocator)
			delete(browser_bin, allocator)
			return nil, stderr_snap, .Premature_Exit
		}
		if timed_out || n <= 0 {
			if try_wait(&child) {
				stderr_snap := stderr_ring_snapshot(ring, allocator)
				free(ring, allocator)
				close_fd(child.stderr_fd)
				_ = os.remove_all(profile_dir)
				delete(profile_dir, allocator)
				delete(browser_bin, allocator)
				return nil, stderr_snap, .Premature_Exit
			}
			continue
		}

		stderr_ring_write(ring, tmp[:n])
		_, _ = append(&scan_buf, ..tmp[:n])
		if found, ok := parse_devtools_ws_url(string(scan_buf[:])); ok {
			cloned, cerr := strings.clone(found, allocator)
			if cerr != .None {
				free(ring, allocator)
				terminate_child_pgid(&child, 300)
				close_fd(child.stderr_fd)
				_ = os.remove_all(profile_dir)
				delete(profile_dir, allocator)
				delete(browser_bin, allocator)
				return nil, "", .Alloc_Failed
			}
			ws_url = cloned
			break
		}
	}

	proc_obj, obj_err := new(Chrome_Process, allocator)
	if obj_err != .None {
		delete(ws_url, allocator)
		free(ring, allocator)
		terminate_child_pgid(&child, 300)
		close_fd(child.stderr_fd)
		_ = os.remove_all(profile_dir)
		delete(profile_dir, allocator)
		delete(browser_bin, allocator)
		return nil, "", .Alloc_Failed
	}

	proc_obj^ = Chrome_Process{
		child        = child,
		ws_url       = ws_url,
		profile_dir  = profile_dir,
		browser_path = browser_bin,
		stderr_ring  = ring,
		allocator    = allocator,
	}

	// Start continuous stderr drain thread immediately so Chrome never blocks on a full 64 KiB pipe.
	proc_obj.drain_thread = start_stderr_drain(
		proc_obj.child.stderr_fd,
		proc_obj.stderr_ring,
		&proc_obj.stop_drain,
		allocator,
	)
	return proc_obj, "", .None
}

@(private)
terminate_child_pgid :: proc(child: ^Child_Process, term_wait_ms: int, allocator: mem.Allocator = {}) {
	if child == nil {
		return
	}
	if !try_wait(child) {
		if child.pgid > 0 {
			_ = signal_process_group(child.pgid, .Term)
		} else {
			_ = signal_pid(child.pid, .Term)
		}
		if !wait_timeout(child, term_wait_ms) {
			if child.pgid > 0 {
				_ = signal_process_group(child.pgid, .Kill)
			} else {
				_ = signal_pid(child.pid, .Kill)
			}
			_ = wait_timeout(child, 2000)
		}
	}
	// Even if leader exited via Browser.close, sweep any lingering live helper/crashpad process in -pgid.
	if child.pgid > 0 && allocator.procedure != nil && has_live_process_in_pgid(child.pgid, allocator) {
		_ = signal_process_group(child.pgid, .Term)
		for _ in 0 ..< 40 {
			if !has_live_process_in_pgid(child.pgid, allocator) {
				break
			}
			time.sleep(10 * time.Millisecond)
		}
		if has_live_process_in_pgid(child.pgid, allocator) {
			_ = signal_process_group(child.pgid, .Kill)
			for _ in 0 ..< 50 {
				if !has_live_process_in_pgid(child.pgid, allocator) {
					break
				}
				time.sleep(10 * time.Millisecond)
			}
		}
	}
}

// Clean teardown:
//   1. Optional graceful Browser.close callback -> wait 300ms
//   2. SIGTERM to -pgid -> wait 1000ms
//   3. SIGKILL to -pgid -> reap
//   4. Stop & join stderr drain thread, close fd
//   5. os.remove_all(profile_dir)
chrome_close :: proc(
	cp: ^Chrome_Process,
	graceful_close_cb: proc(ctx: rawptr) = nil,
	graceful_ctx: rawptr = nil,
) {
	if cp == nil {
		return
	}

	if cp.child.alive && graceful_close_cb != nil {
		graceful_close_cb(graceful_ctx)
		_ = wait_timeout(&cp.child, 300)
	}

	terminate_child_pgid(&cp.child, 1000, cp.allocator)

	sync.atomic_store_explicit(&cp.stop_drain, true, .Release)
	if cp.drain_thread != nil {
		thread.join(cp.drain_thread)
		thread.destroy(cp.drain_thread)
		cp.drain_thread = nil
	}
	if cp.child.stderr_fd >= 0 {
		close_fd(cp.child.stderr_fd)
		cp.child.stderr_fd = -1
	}

	if len(cp.profile_dir) > 0 {
		_ = os.remove_all(cp.profile_dir)
	}

	alloc := cp.allocator
	if len(cp.ws_url) > 0 {
		delete(cp.ws_url, alloc)
	}
	if len(cp.profile_dir) > 0 {
		delete(cp.profile_dir, alloc)
	}
	if len(cp.browser_path) > 0 {
		delete(cp.browser_path, alloc)
	}
	if cp.stderr_ring != nil {
		free(cp.stderr_ring, alloc)
	}
	free(cp, alloc)
}

@(require_results)
chrome_stderr_tail :: proc(cp: ^Chrome_Process, allocator: mem.Allocator) -> string {
	if cp == nil || cp.stderr_ring == nil {
		return ""
	}
	return stderr_ring_snapshot(cp.stderr_ring, allocator)
}
