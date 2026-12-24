#+vet explicit-allocators
package browser_proc

import "core:crypto"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

DEVTOOLS_PREFIX :: "DevTools listening on "
PROFILE_PREFIX :: "mimir-chrome-"
MAX_DEVTOOLS_SCAN_BYTES :: 64 * 1024

// Parse `DevTools listening on ws://127.0.0.1:<port>/devtools/browser/<id>` ONLY when terminated
// by `\r` or `\n` so chunk splits mid-line never truncate the WebSocket UUID!
@(require_results)
parse_devtools_ws_url :: proc(text: string) -> (string, bool) {
	pos := 0
	for pos < len(text) {
		nl := strings.index_byte(text[pos:], '\n')
		cr := strings.index_byte(text[pos:], '\r')
		end_rel := -1
		if nl >= 0 && cr >= 0 {
			end_rel = min(nl, cr)
		} else if nl >= 0 {
			end_rel = nl
		} else if cr >= 0 {
			end_rel = cr
		}
		if end_rel < 0 {
			// Incomplete line: wait for more bytes before accepting URL!
			break
		}
		line := text[pos:pos + end_rel]
		pos = pos + end_rel + 1

		idx := strings.index(line, DEVTOOLS_PREFIX)
		if idx < 0 {
			continue
		}
		candidate := strings.trim_space(line[idx + len(DEVTOOLS_PREFIX):])
		if sp := strings.index_any(candidate, " \t"); sp >= 0 {
			candidate = candidate[:sp]
		}
		if !strings.has_prefix(candidate, "ws://127.0.0.1:") &&
		   !strings.has_prefix(candidate, "ws://localhost:") &&
		   !strings.has_prefix(candidate, "ws://[::1]:") {
			continue
		}
		if !strings.contains(candidate, "/devtools/browser/") {
			continue
		}
		return candidate, true
	}
	return "", false
}

@(private = "file", require_results)
parse_strict_pid :: proc "contextless" (s: string) -> (i32, bool) {
	if len(s) == 0 || len(s) > 10 {
		return 0, false
	}
	val: i64 = 0
	for i in 0 ..< len(s) {
		ch := s[i]
		if ch < '0' || ch > '9' {
			return 0, false
		}
		val = val * 10 + i64(ch - '0')
		if val > i64(max(i32)) {
			return 0, false
		}
	}
	if val <= 0 {
		return 0, false
	}
	return i32(val), true
}

// Remove stale `mimir-chrome-<pid>-<rand>` profile dirs belonging to dead PIDs.
// Preserves profiles that are very recent (< 60s) or still hold a Chrome SingletonLock on non-Linux.
sweep_stale_profiles :: proc(profile_root: string, allocator: mem.Allocator) {
	if len(profile_root) == 0 || !os.is_directory(profile_root) {
		return
	}
	entries, err := os.read_directory_by_path(profile_root, 0, allocator)
	if err != nil {
		return
	}
	defer os.file_info_slice_delete(entries, allocator)

	now_ns := time.to_unix_nanoseconds(time.now())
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
		pid, ok := parse_strict_pid(rest[:dash])
		if !ok {
			continue
		}
		if is_pid_alive(pid) {
			continue
		}
		// On non-Linux (e.g. macOS without PR_SET_PDEATHSIG), avoid sweeping a freshly created
		// profile still holding a SingletonLock from an active orphan Chrome process.
		when ODIN_OS != .Linux {
			age_ns := now_ns - time.to_unix_nanoseconds(fi.modification_time)
			if age_ns < i64(60 * time.Second) {
				sl, sl_err := filepath.join({fi.fullpath, "SingletonLock"}, allocator)
				if sl_err == .None {
					has_lock := os.exists(sl)
					delete(sl, allocator)
					if has_lock {
						continue
					}
				}
			}
		} else {
			_ = now_ns
		}
		_ = os.remove_all(fi.fullpath)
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
		// Prefer XDG_RUNTIME_DIR (already per-user 0700), else per-EUID dir under /tmp.
		if xdg_rt, has_rt := os.lookup_env_alloc("XDG_RUNTIME_DIR", allocator); has_rt {
			defer delete(xdg_rt, allocator)
			if len(xdg_rt) > 0 && os.is_directory(xdg_rt) {
				cand, jerr := filepath.join({xdg_rt, "mimir-browser-profiles"}, allocator)
				if jerr == .None {
					if ensure_owner_only_dir(cand, allocator) {
						root = cand
						owns_root = true
					} else {
						delete(cand, allocator)
					}
				}
			}
		}
		if !owns_root {
			tmp, terr := os.temp_directory(allocator)
			if terr != nil {
				return "", .Profile_Dir_Failed
			}
			defer delete(tmp, allocator)
			dirname := fmt.aprintf("mimir-browser-profiles-%d", current_euid(), allocator = allocator)
			defer delete(dirname, allocator)
			joined, jerr := filepath.join({tmp, dirname}, allocator)
			if jerr != .None {
				return "", .Alloc_Failed
			}
			root = joined
			owns_root = true
		}
	}
	defer if owns_root {
		delete(root, allocator)
	}

	// Fail closed unless `root` is a genuine directory owned by current EUID with mode 0700 (no symlink/pre-creation hijack).
	if !ensure_owner_only_dir(root, allocator) {
		return "", .Profile_Dir_Failed
	}

	sweep_stale_profiles(root, allocator)

	for _ in 0 ..< 8 {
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
		full, jerr := filepath.join({root, name}, allocator)
		delete(name, allocator)
		if jerr != .None {
			return "", .Alloc_Failed
		}
		if mkdir_exclusive_0700(full, allocator) {
			return full, .None
		}
		delete(full, allocator)
	}
	return "", .Profile_Dir_Failed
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

@(private = "file", require_results)
_chrome_ascii_eq_lower :: proc "contextless" (s: string, lower_lit: string) -> bool {
	if len(s) != len(lower_lit) {
		return false
	}
	for i in 0 ..< len(s) {
		c := s[i]
		if c >= 'A' && c <= 'Z' {
			c += 32
		}
		if c != lower_lit[i] {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_chrome_flag_name :: proc "contextless" (arg: string) -> (name: string, ok: bool) {
	if len(arg) == 0 || arg[0] != '-' {
		return "", false
	}
	rest := arg[2:] if (len(arg) >= 2 && arg[1] == '-') else arg[1:]
	if len(rest) == 0 {
		return "", false
	}
	eq_idx := -1
	for i in 0 ..< len(rest) {
		if rest[i] == '=' {
			eq_idx = i
			break
		}
	}
	n := rest[:eq_idx] if eq_idx >= 0 else rest
	if len(n) == 0 {
		return "", false
	}
	return n, true
}

// Validate a user-supplied Chrome CLI flag before passing it to exec().
// Rejects empty/positional arguments, control characters, embedded spaces in switch names,
// and Mimir-managed isolation/protocol flags (--remote-debugging-*, --user-data-dir, --headless).
@(require_results)
validate_chrome_arg :: proc "contextless" (arg: string) -> (reason: string, ok: bool) {
	if len(arg) == 0 {
		return "Chrome flag must be non-empty and start with '-'", false
	}
	for i in 0 ..< len(arg) {
		c := arg[i]
		if c == 0 || c == '\r' || c == '\n' {
			return "Chrome flag must not contain NUL or newline characters", false
		}
	}
	if arg[0] != '-' {
		return "Chrome flag must start with '-' (positional URLs/paths are not allowed)", false
	}
	name, name_ok := _chrome_flag_name(arg)
	if !name_ok {
		return "Chrome flag must include a switch name after '-'", false
	}
	for i in 0 ..< len(name) {
		if name[i] == ' ' || name[i] == '\t' {
			return "Chrome flag name must not contain spaces (pass separate flags as separate entries)", false
		}
	}
	if _chrome_ascii_eq_lower(name, "remote-debugging-port") {
		return "flag '--remote-debugging-port' is managed by Mimir for CDP isolation", false
	}
	if _chrome_ascii_eq_lower(name, "remote-debugging-pipe") {
		return "flag '--remote-debugging-pipe' is managed by Mimir (CDP uses loopback WebSocket)", false
	}
	if _chrome_ascii_eq_lower(name, "remote-debugging-address") {
		return "flag '--remote-debugging-address' is managed by Mimir (loopback 127.0.0.1 only)", false
	}
	if _chrome_ascii_eq_lower(name, "user-data-dir") {
		return "flag '--user-data-dir' is managed by Mimir for isolated temporary profiles", false
	}
	if _chrome_ascii_eq_lower(name, "headless") {
		return "flag '--headless' is managed by Mimir (use headless=true/false or --headed/--headless)", false
	}
	return "", true
}

// Return true when user-supplied Chrome flags explicitly configure GL/ANGLE/WebGL/GPU
// (or explicitly pass --disable-gpu), so Mimir omits its default --disable-gpu flag to avoid
// silently disabling hardware/ANGLE WebGL2 backends or duplicating --disable-gpu.
@(require_results)
chrome_args_request_gpu_or_gl :: proc "contextless" (extra_args: []string) -> bool {
	for arg in extra_args {
		name, ok := _chrome_flag_name(arg)
		if !ok {
			continue
		}
		if _chrome_ascii_eq_lower(name, "use-gl") ||
		   _chrome_ascii_eq_lower(name, "use-angle") ||
		   _chrome_ascii_eq_lower(name, "enable-webgl") ||
		   _chrome_ascii_eq_lower(name, "enable-webgl2") ||
		   _chrome_ascii_eq_lower(name, "enable-unsafe-swiftshader") ||
		   _chrome_ascii_eq_lower(name, "enable-gpu") ||
		   _chrome_ascii_eq_lower(name, "enable-vulkan") ||
		   _chrome_ascii_eq_lower(name, "ignore-gpu-blocklist") ||
		   _chrome_ascii_eq_lower(name, "disable-gpu") {
			return true
		}
	}
	return false
}

destroy_chrome_argv :: proc(argv: []string, allocator: mem.Allocator) {
	if allocator.procedure == nil {
		return
	}
	for a in argv {
		delete(a, allocator)
	}
	delete(argv, allocator)
}

@(private = "file", require_results)
_append_cloned_arg :: proc(argv: ^[dynamic]string, s: string, allocator: mem.Allocator) -> bool {
	c, cerr := strings.clone(s, allocator)
	if cerr != .None {
		return false
	}
	if _, aerr := append(argv, c); aerr != .None {
		delete(c, allocator)
		return false
	}
	return true
}

// Build the exact exec() argv slice for launching Chrome with validated user `extra_args`.
// Caller owns returned slice and all elements; free with `destroy_chrome_argv`.
@(require_results)
build_chrome_argv :: proc(
	browser_bin: string,
	profile_dir: string,
	opts: Chrome_Options,
	allocator: mem.Allocator,
) -> (argv: []string, detail_err: string, err: Proc_Error) {
	for extra in opts.extra_args {
		if reason, ok := validate_chrome_arg(extra); !ok {
			msg := fmt.aprintf("invalid chrome_arg %q: %s", extra, reason, allocator = allocator)
			return nil, msg, .Invalid_Args
		}
	}

	out, aerr := make([dynamic]string, 0, 42 + len(opts.extra_args), allocator)
	if aerr != .None {
		return nil, "", .Alloc_Failed
	}
	cleanup_on_err :: proc(arr: ^[dynamic]string, alloc: mem.Allocator) {
		for s in arr^ {
			delete(s, alloc)
		}
		delete(arr^)
	}

	if !_append_cloned_arg(&out, browser_bin, allocator) {
		cleanup_on_err(&out, allocator)
		return nil, "", .Alloc_Failed
	}

	user_data_arg := fmt.aprintf("--user-data-dir=%s", profile_dir, allocator = allocator)
	if _, uerr := append(&out, user_data_arg); uerr != .None {
		delete(user_data_arg, allocator)
		cleanup_on_err(&out, allocator)
		return nil, "", .Alloc_Failed
	}

	if !opts.headed {
		if !_append_cloned_arg(&out, "--headless=new", allocator) ||
		   !_append_cloned_arg(&out, "--no-startup-window", allocator) {
			cleanup_on_err(&out, allocator)
			return nil, "", .Alloc_Failed
		}
	}

	// Merge any user `--disable-features=...` in `opts.extra_args` with our built-in lean flags
	// so Chrome's last-flag-wins parsing never discards our low-RAM feature disables.
	DEFAULT_DISABLE_FEATURES :: "BackForwardCache,SpareRendererForSitePerProcess,Translate,OptimizationHints,MediaRouter,CalculateNativeWinOcclusion,AcceptCHFrame"
	disable_features_prefix :: "--disable-features="
	merged_features := ""
	has_extra_disable_features := false
	for extra in opts.extra_args {
		if strings.has_prefix(extra, disable_features_prefix) {
			has_extra_disable_features = true
			break
		}
	}
	if has_extra_disable_features {
		fb := strings.builder_make(0, len(disable_features_prefix) + len(DEFAULT_DISABLE_FEATURES) + 64, allocator)
		strings.write_string(&fb, disable_features_prefix)
		strings.write_string(&fb, DEFAULT_DISABLE_FEATURES)
		for extra in opts.extra_args {
			if strings.has_prefix(extra, disable_features_prefix) {
				val := strings.trim_space(extra[len(disable_features_prefix):])
				if len(val) > 0 {
					strings.write_byte(&fb, ',')
					strings.write_string(&fb, val)
				}
			}
		}
		merged_features, _ = strings.clone(strings.to_string(fb), allocator)
		strings.builder_destroy(&fb)
	}
	defer if len(merged_features) > 0 {
		delete(merged_features, allocator)
	}

	skip_default_disable_gpu := chrome_args_request_gpu_or_gl(opts.extra_args)

	base_flags := [?]string{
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
		"--disable-component-extensions-with-background-pages",
		"--mute-audio",
		"--disable-background-networking",
		"--disable-component-update",
		"--disable-default-apps",
		"--disable-sync",
		"--metrics-recording-only",
		"--no-pings",
		"--disable-client-side-phishing-detection",
		"--disable-hang-monitor",
		"--disable-ipc-flooding-protection",
		"--disable-popup-blocking",
		"--disable-breakpad",
		"--password-store=basic",
		"--use-mock-keychain",
	}
	for f in base_flags {
		if skip_default_disable_gpu && f == "--disable-gpu" {
			continue
		}
		if !_append_cloned_arg(&out, f, allocator) {
			cleanup_on_err(&out, allocator)
			return nil, "", .Alloc_Failed
		}
	}

	features_flag := merged_features if len(merged_features) > 0 else disable_features_prefix + DEFAULT_DISABLE_FEATURES
	if !_append_cloned_arg(&out, features_flag, allocator) {
		cleanup_on_err(&out, allocator)
		return nil, "", .Alloc_Failed
	}

	if opts.viewport_width > 0 && opts.viewport_height > 0 {
		win_size_arg := fmt.aprintf(
			"--window-size=%d,%d",
			opts.viewport_width,
			opts.viewport_height,
			allocator = allocator,
		)
		if _, werr := append(&out, win_size_arg); werr != .None {
			delete(win_size_arg, allocator)
			cleanup_on_err(&out, allocator)
			return nil, "", .Alloc_Failed
		}
	}

	if should_disable_sandbox(opts.sandbox, allocator) {
		if !_append_cloned_arg(&out, "--no-sandbox", allocator) {
			cleanup_on_err(&out, allocator)
			return nil, "", .Alloc_Failed
		}
	}

	for extra in opts.extra_args {
		if strings.has_prefix(extra, disable_features_prefix) {
			continue
		}
		if !_append_cloned_arg(&out, extra, allocator) {
			cleanup_on_err(&out, allocator)
			return nil, "", .Alloc_Failed
		}
	}

	if opts.headed {
		if !_append_cloned_arg(&out, "about:blank", allocator) {
			cleanup_on_err(&out, allocator)
			return nil, "", .Alloc_Failed
		}
	}

	return out[:], "", .None
}

// Launch Chrome/Chromium directly on the caller's main/supervisor thread (NEVER on a short-lived
// worker thread, so Linux PR_SET_PDEATHSIG stays tied to the supervising thread!).
@(require_results)
chrome_launch :: proc(
	opts: Chrome_Options,
	allocator: mem.Allocator,
) -> (cp: ^Chrome_Process, detail_err: string, err: Proc_Error) {
	// Fail fast on invalid/reserved extra_args BEFORE touching disk or spawning anything!
	for extra in opts.extra_args {
		if reason, ok := validate_chrome_arg(extra); !ok {
			msg := fmt.aprintf("invalid chrome_arg %q: %s", extra, reason, allocator = allocator)
			return nil, msg, .Invalid_Args
		}
	}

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

	argv, argv_detail, aerr := build_chrome_argv(browser_bin, profile_dir, opts, allocator)
	if aerr != .None {
		_ = os.remove_all(profile_dir)
		delete(profile_dir, allocator)
		delete(browser_bin, allocator)
		return nil, argv_detail, aerr
	}
	defer destroy_chrome_argv(argv, allocator)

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
		_ = mkdir_exclusive_0700(xdg_cfg, allocator)
		_ = mkdir_exclusive_0700(xdg_cache, allocator)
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
		terminate_child_pgid(&child, 300, allocator)
		close_fd(child.stderr_fd)
		_ = os.remove_all(profile_dir)
		delete(profile_dir, allocator)
		delete(browser_bin, allocator)
		return nil, "", .Alloc_Failed
	}

	// Parse complete newline-terminated `DevTools listening on ws://...` lines with bounded buffer.
	timeout_ms := opts.startup_timeout_ms if opts.startup_timeout_ms > 0 else 15_000
	deadline := time.Tick{
		_nsec = time.tick_now()._nsec + i64(timeout_ms) * i64(time.Millisecond),
	}

	scan_buf, sb_err := make([dynamic]u8, 0, 4096, allocator)
	if sb_err != .None {
		free(ring, allocator)
		terminate_child_pgid(&child, 300, allocator)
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
			terminate_child_pgid(&child, 300, allocator)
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
			_ = wait_timeout_nowait(&child, 200)
			stderr_snap := stderr_ring_snapshot(ring, allocator)
			free(ring, allocator)
			terminate_child_pgid(&child, 300, allocator)
			close_fd(child.stderr_fd)
			_ = os.remove_all(profile_dir)
			delete(profile_dir, allocator)
			delete(browser_bin, allocator)
			return nil, stderr_snap, .Premature_Exit
		}
		if timed_out || n <= 0 {
			if try_wait_nowait(&child) {
				stderr_snap := stderr_ring_snapshot(ring, allocator)
				free(ring, allocator)
				terminate_child_pgid(&child, 300, allocator)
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
				terminate_child_pgid(&child, 300, allocator)
				close_fd(child.stderr_fd)
				_ = os.remove_all(profile_dir)
				delete(profile_dir, allocator)
				delete(browser_bin, allocator)
				return nil, "", .Alloc_Failed
			}
			ws_url = cloned
			break
		}
		// Keep scan_buf bounded by discarding already-scanned complete lines!
		if last_nl := strings.last_index_any(string(scan_buf[:]), "\r\n"); last_nl >= 0 {
			tail_len := len(scan_buf) - (last_nl + 1)
			if tail_len > 0 {
				copy(scan_buf[:tail_len], scan_buf[last_nl + 1:])
			}
			resize(&scan_buf, tail_len)
		} else if len(scan_buf) > MAX_DEVTOOLS_SCAN_BYTES {
			// Single absurdly long line without newline: keep last 4 KiB tail.
			keep := 4096
			copy(scan_buf[:keep], scan_buf[len(scan_buf) - keep:])
			resize(&scan_buf, keep)
		}
	}

	proc_obj, obj_err := new(Chrome_Process, allocator)
	if obj_err != .None {
		delete(ws_url, allocator)
		free(ring, allocator)
		terminate_child_pgid(&child, 300, allocator)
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

// Race-free PGID termination protocol:
//   1. Poll leader exit ONLY via `waitid(NOWAIT)` so `child.pid` stays reserved (unreaped)
//      in the OS process table — preventing any PID-recycling race while signaling `-pgid`.
//   2. Send SIGTERM -> wait (NOWAIT) -> escalate to SIGKILL and sweep any lingering live
//      helper/crashpad grandchildren in `-pgid` BEFORE reaping `child.pid`.
//   3. Synchronously reap `child.pid` via `reap_child` LAST and unregister `child.pgid`.
//   4. NEVER signal `-pgid` after `child.pid` has been reaped!
@(private)
terminate_child_pgid :: proc(child: ^Child_Process, term_wait_ms: int, allocator: mem.Allocator) {
	if child == nil {
		return
	}
	if !child.alive || child.pid <= 0 {
		unregister_active_pgid(child.pgid)
		return
	}

	if !try_wait_nowait(child) {
		if child.pgid > 1 {
			_ = signal_process_group(child.pgid, .Term)
		} else {
			_ = signal_pid(child.pid, .Term)
		}
		if !wait_timeout_nowait(child, term_wait_ms) {
			if child.pgid > 1 {
				_ = signal_process_group(child.pgid, .Kill)
			} else {
				_ = signal_pid(child.pid, .Kill)
			}
			_ = wait_timeout_nowait(child, 2000)
		}
	}

	// Sweep any lingering live helper/crashpad processes in `-pgid` while leader `child.pid`
	// is STILL unreaped (kernel cannot recycle `child.pid` -> `child.pgid`).
	if child.alive && child.pgid > 1 {
		when ODIN_OS == .Linux {
			if allocator.procedure != nil && has_live_process_in_pgid(child.pgid, allocator) {
				_ = signal_process_group(child.pgid, .Term)
				for _ in 0 ..< 40 {
					if !has_live_process_in_pgid(child.pgid, allocator) {
						break
					}
					time.sleep(10 * time.Millisecond)
				}
				if has_live_process_in_pgid(child.pgid, allocator) {
					for _ in 0 ..< 50 {
						if !has_live_process_in_pgid(child.pgid, allocator) {
							break
						}
						_ = signal_process_group(child.pgid, .Kill)
						time.sleep(10 * time.Millisecond)
					}
				}
			}
		} else {
			_ = allocator
			_ = signal_process_group(child.pgid, .Kill)
		}
	}

	// Reap leader synchronously LAST (also unregisters `child.pgid`).
	_ = reap_child(child)
}

// Clean teardown:
//   1. Optional graceful Browser.close callback -> non-reaping wait 300ms
//   2. SIGTERM to -pgid -> non-reaping wait 1000ms
//   3. SIGKILL to -pgid -> sweep live PGID members -> reap leader LAST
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
		_ = wait_timeout_nowait(&cp.child, 300)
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
