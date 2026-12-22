#+vet explicit-allocators
package browser_proc

import "core:fmt"
import "core:mem"
import "core:net"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import bws "mimir_browser:ws"

// Bind an ephemeral loopback TCP port via the OS, read the assigned port, and immediately release it.
@(require_results)
reserve_ephemeral_loopback_port :: proc() -> (int, Proc_Error) {
	sock, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	if lerr != nil {
		return 0, .Spawn_Failed
	}
	ep, eperr := net.bound_endpoint(sock)
	net.close(sock)
	if eperr != nil || ep.port <= 0 || ep.port > 65535 {
		return 0, .Spawn_Failed
	}
	return ep.port, .None
}

@(require_results)
build_ready_url :: proc(base_url: string, ready_path: string, allocator: mem.Allocator) -> (string, Proc_Error) {
	base := strings.trim_right(strings.trim_space(base_url), "/")
	if len(base) == 0 {
		return "", .Invalid_Args
	}
	rp := strings.trim_space(ready_path)
	if len(rp) == 0 {
		rp = "/"
	}
	if rp[0] != '/' {
		joined, err := strings.concatenate({base, "/", rp}, allocator)
		if err != .None {
			return "", .Alloc_Failed
		}
		return joined, .None
	}
	joined, err := strings.concatenate({base, rp}, allocator)
	if err != .None {
		return "", .Alloc_Failed
	}
	return joined, .None
}

// Strip ANSI CSI escape sequences (`\x1b\[[0-9:;<=>?]*[ -/]*[@-~]`).
// Returns a slice of `raw` with `owned = false` on the fast path when no ESC byte is present.
@(private = "file", require_results)
strip_ansi_csi :: proc(raw: string, allocator: mem.Allocator) -> (clean: string, owned: bool) {
	if strings.index_byte(raw, 0x1b) < 0 {
		return raw, false
	}
	b := strings.builder_make(0, len(raw), allocator)
	i := 0
	for i < len(raw) {
		if raw[i] == 0x1b && i + 1 < len(raw) && raw[i + 1] == '[' {
			j := i + 2
			for j < len(raw) && raw[j] >= 0x30 && raw[j] <= 0x3F {
				j += 1
			}
			for j < len(raw) && raw[j] >= 0x20 && raw[j] <= 0x2F {
				j += 1
			}
			if j < len(raw) && raw[j] >= 0x40 && raw[j] <= 0x7E {
				i = j + 1
				continue
			}
		}
		strings.write_byte(&b, raw[i])
		i += 1
	}
	return strings.to_string(b), true
}

@(private = "file", require_results)
is_trailing_url_punct :: proc "contextless" (b: u8) -> bool {
	switch b {
	case '/', ',', ')', ']', '.', '"', '\'':
		return true
	}
	return false
}

@(private = "file", require_results)
is_ascii_scheme_char :: proc "contextless" (b: u8) -> bool {
	return (b >= 'a' && b <= 'z') ||
		(b >= 'A' && b <= 'Z') ||
		(b >= '0' && b <= '9') ||
		b == '+' || b == '-' || b == '.'
}

@(private = "file", require_results)
is_url_token_stop :: proc "contextless" (b: u8) -> bool {
	if b <= 0x20 || b >= 0x7F {
		return true
	}
	switch b {
	case '"', '\'', '<', '>', '{', '}', '|', '\\', '`', '(', ')', ',', ';':
		return true
	}
	return false
}

@(private = "file", require_results)
parse_strict_port :: proc "contextless" (s: string) -> (int, bool) {
	if len(s) == 0 || len(s) > 5 || s[0] == '0' {
		return 0, false
	}
	val := 0
	for i in 0 ..< len(s) {
		ch := s[i]
		if ch < '0' || ch > '9' {
			return 0, false
		}
		val = val * 10 + int(ch - '0')
		if val > 65535 {
			return 0, false
		}
	}
	if val <= 0 || val > 65535 {
		return 0, false
	}
	return val, true
}

@(private = "file", require_results)
ascii_iequal_localhost :: proc "contextless" (s: string) -> bool {
	if len(s) != 9 {
		return false
	}
	target := "localhost"
	for i in 0 ..< 9 {
		b := s[i]
		if b >= 'A' && b <= 'Z' {
			b += 32
		}
		if b != target[i] {
			return false
		}
	}
	return true
}

// Validate and canonicalize a candidate dev-server URL.
// Enforces loopback-only SSRF rules: scheme must be `http://` or `https://`, host must be
// `127.0.0.1`, `localhost`, or `[::1]`, and explicit port must be in `1..=65535`.
// Strips trailing `/` and trailing punctuation (`,`, `)`, `]`, `.`, `"`, `'`).
// Returns canonical `scheme://host:port` (no trailing slash) + parsed port.
@(private = "file", require_results)
parse_and_validate_loopback_url :: proc(
	raw: string,
	allocator: mem.Allocator,
) -> (canon_url: string, port: int, ok: bool) {
	s := strings.trim_space(raw)
	for len(s) > 0 && is_trailing_url_punct(s[len(s) - 1]) {
		s = s[:len(s) - 1]
	}
	if len(s) == 0 {
		return "", 0, false
	}
	for i in 0 ..< len(s) {
		if s[i] <= 0x20 || s[i] >= 0x7F {
			return "", 0, false
		}
	}

	scheme: string
	rest: string
	if strings.has_prefix(s, "http://") {
		scheme = "http"
		rest = s[7:]
	} else if strings.has_prefix(s, "https://") {
		scheme = "https"
		rest = s[8:]
	} else {
		return "", 0, false
	}
	if len(rest) == 0 {
		return "", 0, false
	}

	auth_end := len(rest)
	for i in 0 ..< len(rest) {
		if rest[i] == '/' || rest[i] == '?' || rest[i] == '#' {
			auth_end = i
			break
		}
	}
	authority := rest[:auth_end]
	if len(authority) == 0 {
		return "", 0, false
	}
	// Block userinfo SSRF tricks like `http://localhost:80@evil.com`.
	if strings.index_byte(authority, '@') >= 0 {
		return "", 0, false
	}

	canon_host: string
	port_str: string
	if authority[0] == '[' {
		close_idx := strings.index_byte(authority, ']')
		if close_idx < 0 {
			return "", 0, false
		}
		if authority[1:close_idx] != "::1" {
			return "", 0, false
		}
		after := authority[close_idx + 1:]
		if len(after) < 2 || after[0] != ':' {
			return "", 0, false
		}
		canon_host = "[::1]"
		port_str = after[1:]
	} else {
		colon := strings.index_byte(authority, ':')
		if colon <= 0 || colon + 1 >= len(authority) {
			return "", 0, false
		}
		host := authority[:colon]
		port_str = authority[colon + 1:]
		if host == "127.0.0.1" {
			canon_host = "127.0.0.1"
		} else if ascii_iequal_localhost(host) {
			canon_host = "localhost"
		} else {
			return "", 0, false
		}
	}

	parsed_port, port_ok := parse_strict_port(port_str)
	if !port_ok {
		return "", 0, false
	}

	url_out := fmt.aprintf("%s://%s:%d", scheme, canon_host, parsed_port, allocator = allocator)
	return url_out, parsed_port, true
}

@(private = "file", require_results)
scan_line_for_loopback_url :: proc(
	line: string,
	allocator: mem.Allocator,
) -> (url: string, port: int, ok: bool) {
	pos := 0
	for pos < len(line) {
		rel := strings.index(line[pos:], "http")
		if rel < 0 {
			break
		}
		idx := pos + rel
		if idx > 0 && is_ascii_scheme_char(line[idx - 1]) {
			pos = idx + 4
			continue
		}
		tail := line[idx:]
		scheme_len := 0
		if strings.has_prefix(tail, "http://") {
			scheme_len = 7
		} else if strings.has_prefix(tail, "https://") {
			scheme_len = 8
		} else {
			pos = idx + 4
			continue
		}
		end := scheme_len
		for end < len(tail) && !is_url_token_stop(tail[end]) {
			end += 1
		}
		if canon, p, valid := parse_and_validate_loopback_url(tail[:end], allocator); valid {
			return canon, p, true
		}
		pos = idx + scheme_len
	}
	return "", 0, false
}

// Extract the dynamically bound loopback base URL from dev-server output.
// Strips ANSI CSI escape sequences, scans line-by-line (using `custom_pattern` compiled via
// `mimir:regex` when provided, or the built-in loopback scanner otherwise), and enforces
// loopback-only SSRF rules.
// Returns canonical `scheme://host:port` (no trailing slash) + parsed port.
@(require_results)
extract_dev_server_url :: proc(
	raw_output: string,
	custom_pattern: string,
	allocator: mem.Allocator,
) -> (url: string, port: int, ok: bool) {
	if len(raw_output) == 0 {
		return "", 0, false
	}

	clean, clean_owned := strip_ansi_csi(raw_output, allocator)
	defer if clean_owned {
		delete(clean, allocator)
	}

	if len(custom_pattern) > 0 {
		re, re_ok := url_regex_compile(custom_pattern, allocator)
		if !re_ok {
			return "", 0, false
		}
		defer url_regex_destroy(&re)

		sc, sc_ok := pike_scratch_init(&re, allocator)
		if !sc_ok {
			return "", 0, false
		}
		defer pike_scratch_destroy(&sc)

		pos := 0
		for pos < len(clean) {
			end := pos
			for end < len(clean) && clean[end] != '\n' && clean[end] != '\r' {
				end += 1
			}
			line := clean[pos:end]
			pos = end + 1
			if len(line) == 0 {
				continue
			}

			if candidate, matched := url_regex_match_line(&re, &sc, line); matched {
				if canon_url, parsed_port, valid := parse_and_validate_loopback_url(candidate, allocator); valid {
					return canon_url, parsed_port, true
				}
			}
		}
		return "", 0, false
	}

	pos := 0
	for pos < len(clean) {
		end := pos
		for end < len(clean) && clean[end] != '\n' && clean[end] != '\r' {
			end += 1
		}
		line := clean[pos:end]
		pos = end + 1
		if len(line) == 0 {
			continue
		}
		if canon_url, parsed_port, valid := scan_line_for_loopback_url(line, allocator); valid {
			return canon_url, parsed_port, true
		}
	}
	return "", 0, false
}

@(private = "file", require_results)
validate_custom_url_pattern :: proc(pattern: string, allocator: mem.Allocator) -> bool {
	re, ok := url_regex_compile(pattern, allocator)
	if !ok {
		return false
	}
	url_regex_destroy(&re)
	return true
}

@(private = "file", require_results)
has_port_placeholder :: proc(opts: Dev_Server_Options) -> bool {
	if strings.contains(opts.url, "{port}") {
		return true
	}
	for arg in opts.start_command {
		if strings.contains(arg, "{port}") {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
replace_port_placeholder_alloc :: proc(
	s: string,
	port_str: string,
	allocator: mem.Allocator,
) -> (string, mem.Allocator_Error) {
	if !strings.contains(s, "{port}") {
		return strings.clone(s, allocator)
	}
	replaced, was_alloc := strings.replace_all(s, "{port}", port_str, allocator)
	if !was_alloc {
		return "", .Out_Of_Memory
	}
	return replaced, .None
}

@(private = "file", require_results)
build_env_with_e2e_port :: proc(
	base_env: []string,
	port: int,
	allocator: mem.Allocator,
) -> (env_out: []string, port_entry: string, err: Proc_Error) {
	keep_count := 0
	for entry in base_env {
		if !strings.has_prefix(entry, "MIMIR_E2E_PORT=") {
			keep_count += 1
		}
	}
	out, merr := make([]string, keep_count + 1, allocator)
	if merr != .None {
		return nil, "", .Alloc_Failed
	}
	idx := 0
	for entry in base_env {
		if !strings.has_prefix(entry, "MIMIR_E2E_PORT=") {
			out[idx] = entry
			idx += 1
		}
	}
	port_kv := fmt.aprintf("MIMIR_E2E_PORT=%d", port, allocator = allocator)
	out[idx] = port_kv
	return out, port_kv, .None
}

@(private = "file", require_results)
parse_static_url_port :: proc(raw_url: string) -> int {
	if parsed, perr := bws.parse_url(raw_url); perr == .None {
		return parsed.port
	}
	s := strings.trim_space(raw_url)
	if !strings.has_prefix(s, "https://") {
		return 0
	}
	rest := s[8:]
	auth_end := len(rest)
	for i in 0 ..< len(rest) {
		if rest[i] == '/' || rest[i] == '?' || rest[i] == '#' {
			auth_end = i
			break
		}
	}
	authority := rest[:auth_end]
	if len(authority) == 0 {
		return 0
	}
	if authority[0] == '[' {
		close_idx := strings.index_byte(authority, ']')
		if close_idx < 0 {
			return 0
		}
		after := authority[close_idx + 1:]
		if len(after) == 0 {
			return 443
		}
		if after[0] != ':' {
			return 0
		}
		p, ok := parse_strict_port(after[1:])
		return p if ok else 0
	}
	if colon := strings.index_byte(authority, ':'); colon >= 0 {
		p, ok := parse_strict_port(authority[colon + 1:])
		return p if ok else 0
	}
	return 443
}

@(private = "file", require_results)
format_not_ready_detail :: proc(
	url: string,
	ready_contains: string,
	last_status_code: int,
	last_body_mismatch: bool,
	snap: string,
	allocator: mem.Allocator,
) -> string {
	if !last_body_mismatch {
		return snap
	}
	if len(snap) > 0 {
		msg := fmt.aprintf(
			"server at %s returned HTTP %d but body did not match ready_contains=%q\n%s",
			url,
			last_status_code,
			ready_contains,
			snap,
			allocator = allocator,
		)
		delete(snap, allocator)
		return msg
	}
	return fmt.aprintf(
		"server at %s returned HTTP %d but body did not match ready_contains=%q",
		url,
		last_status_code,
		ready_contains,
		allocator = allocator,
	)
}

// Probe loopback HTTP GET `url + ready_path`.
// Accepts HTTP 200..399 ONLY (explicitly rejects 500 Vite cold-boot errors, 404, etc.).
// When `ready_contains` is non-empty, the response body MUST also contain `ready_contains`;
// otherwise `ready` is false and `body_mismatch` is true.
// Dual-stack: `bws.http_get` probes both 127.0.0.1 and [::1] for `localhost`.
@(require_results)
probe_dev_server_ready :: proc(
	base_url: string,
	ready_path: string,
	timeout_ms: int,
	allocator: mem.Allocator,
	ready_contains: string = "",
) -> (ready: bool, status_code: int, body_mismatch: bool) {
	full_url, err := build_ready_url(base_url, ready_path, allocator)
	if err != .None {
		return false, 0, false
	}
	defer delete(full_url, allocator)

	resp, herr := bws.http_get(full_url, timeout_ms, allocator)
	if herr != .None {
		return false, 0, false
	}
	defer bws.http_response_destroy(&resp)

	if resp.status_code < 200 || resp.status_code > 399 {
		return false, resp.status_code, false
	}
	if len(ready_contains) > 0 && !strings.contains(string(resp.body), ready_contains) {
		return false, resp.status_code, true
	}
	return true, resp.status_code, false
}

// Start or reuse a dev server for E2E runs.
// Supports three modes:
//   1. `{port}` ephemeral mode: reserves a free loopback port, substitutes `{port}` in `start_command`
//      and `url`, sets `MIMIR_E2E_PORT=<port>`, and NEVER reuses an existing server.
//   2. Auto-detect mode (`url == "auto"`, `url == ""`, or `ready_url_pattern != ""`): captures combined
//      stdout+stderr, extracts the loopback URL dynamically, probes readiness, and NEVER reuses.
//   3. Static URL mode: optionally reuses an existing server only when status is 200..399 AND
//      `ready_contains` matches (failing closed if a different app occupies the port).
// Spawns `opts.start_command` directly via execve (argv-only, NO /bin/sh -c) on the caller's thread.
// Returns captured output / diagnostic detail in `detail_err` on `.Premature_Exit` or `.Dev_Server_Not_Ready`.
@(require_results)
dev_server_start :: proc(
	opts: Dev_Server_Options,
	allocator: mem.Allocator,
) -> (ds_out: ^Dev_Server, detail_err: string, err: Proc_Error) {
	trimmed_url := strings.trim_space(opts.url)
	trimmed_pattern := strings.trim_space(opts.ready_url_pattern)
	is_port_template := has_port_placeholder(opts)
	is_auto_detect := !is_port_template && (trimmed_url == "auto" || len(trimmed_url) == 0 || len(trimmed_pattern) > 0)
	has_start_cmd := len(opts.start_command) > 0 && len(opts.start_command[0]) > 0

	resolved_url := ""
	ready_url := ""
	resolved_port := 0
	transferred := false
	defer if !transferred {
		if len(resolved_url) > 0 {
			delete(resolved_url, allocator)
		}
		if len(ready_url) > 0 {
			delete(ready_url, allocator)
		}
	}

	if is_port_template {
		if !has_start_cmd {
			return nil, "", .Invalid_Args
		}
		port, perr := reserve_ephemeral_loopback_port()
		if perr != .None {
			return nil, "", perr
		}
		resolved_port = port
		port_str := fmt.aprintf("%d", port, allocator = allocator)
		defer delete(port_str, allocator)

		if len(trimmed_url) == 0 || trimmed_url == "auto" || !strings.contains(trimmed_url, "{port}") {
			scheme := "https" if strings.has_prefix(trimmed_url, "https://") else "http"
			resolved_url = fmt.aprintf("%s://127.0.0.1:%d", scheme, port, allocator = allocator)
		} else {
			u, uerr := replace_port_placeholder_alloc(trimmed_url, port_str, allocator)
			if uerr != .None {
				return nil, "", .Alloc_Failed
			}
			resolved_url = u
		}

		built_ready, rerr := build_ready_url(resolved_url, opts.ready_path, allocator)
		if rerr != .None {
			return nil, "", rerr
		}
		ready_url = built_ready
	} else if is_auto_detect {
		if !has_start_cmd {
			return nil, "", .Invalid_Args
		}
		if len(trimmed_pattern) > 0 && !validate_custom_url_pattern(trimmed_pattern, allocator) {
			detail := fmt.aprintf("invalid ready_url_pattern regex: %q", trimmed_pattern, allocator = allocator)
			return nil, detail, .Invalid_Args
		}
	} else {
		built_ready, rerr := build_ready_url(trimmed_url, opts.ready_path, allocator)
		if rerr != .None {
			return nil, "", rerr
		}
		ready_url = built_ready
		resolved_port = parse_static_url_port(trimmed_url)

		// Reuse existing server only on static URLs when both HTTP status and optional body match.
		if opts.reuse_existing {
			ok, status_code, body_mismatch := probe_dev_server_ready(
				trimmed_url,
				opts.ready_path,
				1000,
				allocator,
				opts.ready_contains,
			)
			if ok {
				ds, derr := new(Dev_Server, allocator)
				if derr != .None {
					return nil, "", .Alloc_Failed
				}
				url_copy, uerr := strings.clone(trimmed_url, allocator)
				if uerr != .None {
					free(ds, allocator)
					return nil, "", .Alloc_Failed
				}
				ds^ = Dev_Server{
					child     = Child_Process{stderr_fd = -1, stdout_fd = -1},
					url       = url_copy,
					ready_url = ready_url,
					port      = resolved_port,
					reused    = true,
					started   = false,
					allocator = allocator,
				}
				transferred = true
				return ds, "", .None
			}
			if status_code >= 200 && status_code <= 399 && body_mismatch {
				detail := fmt.aprintf(
					"existing server at %s returned HTTP %d but body did not match ready_contains=%q; refusing to test wrong app (use '{port}' or url='auto' for isolated E2E ports)",
					trimmed_url,
					status_code,
					opts.ready_contains,
					allocator = allocator,
				)
				return nil, detail, .Dev_Server_Not_Ready
			}
		}

		if !has_start_cmd {
			return nil, "", .Invalid_Args
		}
		url_copy, uerr := strings.clone(trimmed_url, allocator)
		if uerr != .None {
			return nil, "", .Alloc_Failed
		}
		resolved_url = url_copy
	}

	// Prepare argv (substituting `{port}` in every arg in `{port}` mode).
	expanded_owned: []string
	defer if len(expanded_owned) > 0 {
		for s in expanded_owned {
			if len(s) > 0 {
				delete(s, allocator)
			}
		}
		delete(expanded_owned, allocator)
	}

	cmd_args := opts.start_command
	if is_port_template {
		port_str := fmt.aprintf("%d", resolved_port, allocator = allocator)
		defer delete(port_str, allocator)

		exp, exp_err := make([]string, len(opts.start_command), allocator)
		if exp_err != .None {
			return nil, "", .Alloc_Failed
		}
		expanded_owned = exp
		for arg, i in opts.start_command {
			rep, rerr := replace_port_placeholder_alloc(arg, port_str, allocator)
			if rerr != .None {
				return nil, "", .Alloc_Failed
			}
			expanded_owned[i] = rep
		}
		cmd_args = expanded_owned
	}

	resolved_exe, found := find_in_path(cmd_args[0], allocator)
	if !found {
		return nil, "", .Exec_Failed
	}
	defer delete(resolved_exe, allocator)

	argv, aerr := make([]string, len(cmd_args), allocator)
	if aerr != .None {
		return nil, "", .Alloc_Failed
	}
	defer delete(argv, allocator)
	argv[0] = resolved_exe
	for i in 1 ..< len(cmd_args) {
		argv[i] = cmd_args[i]
	}

	// Prepare env (adding `MIMIR_E2E_PORT=<port>` without duplication in `{port}` mode).
	child_env := opts.env
	owned_env: []string
	owned_port_kv := ""
	defer {
		if len(owned_port_kv) > 0 {
			delete(owned_port_kv, allocator)
		}
		if len(owned_env) > 0 {
			delete(owned_env, allocator)
		}
	}
	if is_port_template {
		env_slice, port_kv, env_err := build_env_with_e2e_port(opts.env, resolved_port, allocator)
		if env_err != .None {
			return nil, "", env_err
		}
		owned_env = env_slice
		owned_port_kv = port_kv
		child_env = owned_env
	}

	child, serr := spawn_process(
		Spawn_Options{
			argv                   = argv,
			cwd                    = opts.cwd,
			env                    = child_env,
			merge_stdout_to_stderr = true,
			capture_stderr         = true,
			new_process_group      = true,
			pdeathsig_kill         = true,
		},
		allocator,
	)
	if serr != .None {
		return nil, "", serr
	}

	ring, ring_err := new(Stderr_Ring, allocator)
	if ring_err != .None {
		terminate_child_pgid(&child, 2000, allocator)
		close_fd(child.stderr_fd)
		return nil, "", .Alloc_Failed
	}

	ds, derr := new(Dev_Server, allocator)
	if derr != .None {
		free(ring, allocator)
		terminate_child_pgid(&child, 2000, allocator)
		close_fd(child.stderr_fd)
		return nil, "", .Alloc_Failed
	}

	ds^ = Dev_Server{
		child       = child,
		url         = resolved_url,
		ready_url   = ready_url,
		port        = resolved_port,
		stderr_ring = ring,
		reused      = false,
		started     = true,
		allocator   = allocator,
	}
	transferred = true
	ds.drain_thread = start_stderr_drain(
		ds.child.stderr_fd,
		ds.stderr_ring,
		&ds.stop_drain,
		allocator,
	)

	timeout_ms := opts.startup_timeout_ms if opts.startup_timeout_ms > 0 else 30_000
	poll_ms := opts.poll_interval_ms if opts.poll_interval_ms > 0 else 150
	deadline := time.Tick{
		_nsec = time.tick_now()._nsec + i64(timeout_ms) * i64(time.Millisecond),
	}

	// Phase 1 (auto-detect mode): poll combined output until loopback URL is discovered.
	if is_auto_detect {
		detect_poll_ms := min(poll_ms, 25)
		if detect_poll_ms <= 0 {
			detect_poll_ms = 10
		}
		prev_snap_len := 0
		stable_polls := 0
		for {
			snap := stderr_ring_snapshot(ds.stderr_ring, allocator)
			detected_url := ""
			detected_port := 0
			found_url := false

			// Scan complete newline-terminated lines first to avoid mid-line port truncation.
			if last_nl := strings.last_index_any(snap, "\r\n"); last_nl >= 0 {
				detected_url, detected_port, found_url = extract_dev_server_url(
					snap[:last_nl + 1],
					trimmed_pattern,
					allocator,
				)
			}
			// Fallback for servers that flush a URL line without a trailing newline.
			if !found_url && len(snap) > 0 {
				if len(snap) == prev_snap_len {
					stable_polls += 1
				} else {
					prev_snap_len = len(snap)
					stable_polls = 0
				}
				if stable_polls >= 2 {
					detected_url, detected_port, found_url = extract_dev_server_url(
						snap,
						trimmed_pattern,
						allocator,
					)
				}
			}

			if found_url {
				delete(snap, allocator)
				built_ready, br_err := build_ready_url(detected_url, opts.ready_path, allocator)
				if br_err != .None {
					delete(detected_url, allocator)
					dev_server_stop(ds)
					return nil, "", br_err
				}
				ds.url = detected_url
				ds.ready_url = built_ready
				ds.port = detected_port
				break
			}

			if try_wait(&ds.child) {
				delete(snap, allocator)
				time.sleep(20 * time.Millisecond)
				final_snap := stderr_ring_snapshot(ds.stderr_ring, allocator)
				dev_server_stop(ds)
				return nil, final_snap, .Premature_Exit
			}
			if time.tick_now()._nsec >= deadline._nsec {
				dev_server_stop(ds)
				return nil, snap, .Dev_Server_Not_Ready
			}
			delete(snap, allocator)
			time.sleep(time.Duration(detect_poll_ms) * time.Millisecond)
		}
	}

	// Phase 2: probe HTTP readiness (status 200..399 + optional ready_contains).
	last_body_mismatch := false
	last_status_code := 0
	for {
		// Check premature exit BEFORE probing.
		if try_wait(&ds.child) {
			time.sleep(20 * time.Millisecond)
			snap := stderr_ring_snapshot(ds.stderr_ring, allocator)
			dev_server_stop(ds)
			return nil, snap, .Premature_Exit
		}
		now := time.tick_now()
		if now._nsec >= deadline._nsec {
			snap := stderr_ring_snapshot(ds.stderr_ring, allocator)
			detail := format_not_ready_detail(
				ds.url,
				opts.ready_contains,
				last_status_code,
				last_body_mismatch,
				snap,
				allocator,
			)
			dev_server_stop(ds)
			return nil, detail, .Dev_Server_Not_Ready
		}
		rem_ms := int(time.tick_diff(now, deadline) / time.Millisecond)
		if rem_ms <= 0 {
			rem_ms = 1
		}
		probe_timeout := min(rem_ms, 3000)
		ok, status_code, body_mismatch := probe_dev_server_ready(
			ds.url,
			opts.ready_path,
			probe_timeout,
			allocator,
			opts.ready_contains,
		)
		if ok {
			return ds, "", .None
		}
		if body_mismatch {
			last_body_mismatch = true
			last_status_code = status_code
		}
		// Check premature exit AFTER probing as well.
		if try_wait(&ds.child) {
			time.sleep(20 * time.Millisecond)
			snap := stderr_ring_snapshot(ds.stderr_ring, allocator)
			dev_server_stop(ds)
			return nil, snap, .Premature_Exit
		}
		if time.tick_now()._nsec >= deadline._nsec {
			snap := stderr_ring_snapshot(ds.stderr_ring, allocator)
			detail := format_not_ready_detail(
				ds.url,
				opts.ready_contains,
				last_status_code,
				last_body_mismatch,
				snap,
				allocator,
			)
			dev_server_stop(ds)
			return nil, detail, .Dev_Server_Not_Ready
		}
		time.sleep(time.Duration(poll_ms) * time.Millisecond)
	}
}

// Tear down a dev server started by us (never touches reused servers):
// SIGTERM to -pgid (2s) -> SIGKILL to -pgid -> reap -> join drain thread.
dev_server_stop :: proc(ds: ^Dev_Server) {
	if ds == nil {
		return
	}
	if !ds.reused && ds.started {
		terminate_child_pgid(&ds.child, 2000, ds.allocator)
	}
	sync.atomic_store_explicit(&ds.stop_drain, true, .Release)
	if ds.drain_thread != nil {
		thread.join(ds.drain_thread)
		thread.destroy(ds.drain_thread)
		ds.drain_thread = nil
	}
	if !ds.reused && ds.child.stderr_fd >= 0 {
		close_fd(ds.child.stderr_fd)
		ds.child.stderr_fd = -1
	}

	alloc := ds.allocator
	if len(ds.url) > 0 {
		delete(ds.url, alloc)
	}
	if len(ds.ready_url) > 0 {
		delete(ds.ready_url, alloc)
	}
	if ds.stderr_ring != nil {
		free(ds.stderr_ring, alloc)
	}
	free(ds, alloc)
}
