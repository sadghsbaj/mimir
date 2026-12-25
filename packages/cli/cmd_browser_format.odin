#+vet explicit-allocators
package mimir_cli

import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:time"
import "mimir:arena"
import "mimir:source"
import cdp "mimir_browser:cdp"
import daemon "mimir_browser:daemon"
import driver "mimir_browser:driver"
import runner "mimir_browser:runner"
import json "../json"

// =============================================================================
// Client Helpers: State Lookup, Shorthand Builder, Scenario JSON Serialization
// =============================================================================

// P0-10 & T7 P2-3: Acquire non-blocking flock BEFORE ever calling cleanup_stale_daemon!
//   - If flock returns `.Already_Running`, the daemon IS alive -> NEVER unlink socket/state or open a throwaway probe connection!
//   - Poll up to `wait_timeout_ms` for state publication (allowing concurrent `browser start` calls to converge cleanly
//     while Chrome is mid-boot, yet failing fast if the booting daemon exits and releases the lock).
//   - Only run stale cleanup when flock succeeds (proving daemon is genuinely dead), releasing immediately after.
@(private = "package", require_results)
_load_live_daemon_state :: proc(
	workspace_root: string,
	session_name: string,
	allocator: mem.Allocator,
	wait_timeout_ms: int = 200,
	cache_dir: string = "",
) -> (
	st: daemon.Daemon_State,
	live: bool,
) {
	st_path, stp_err := daemon.resolve_state_path(workspace_root, session_name, allocator, cache_dir)
	if stp_err != .None {
		return {}, false
	}
	defer delete(st_path, allocator)

	expected_sock, _, sp_err := daemon.resolve_socket_path(workspace_root, session_name, allocator, cache_dir)
	if sp_err != .None {
		return {}, false
	}
	defer delete(expected_sock, allocator)

	lock_path, lperr := daemon.resolve_lock_path_from_state(st_path, allocator)
	if lperr != .None {
		return {}, false
	}
	defer delete(lock_path, allocator)

	// Avoid creating `<cache_dir>/browser` on read-only status checks when no daemon artifacts exist yet.
	if !os.exists(st_path) && !os.exists(expected_sock) && !os.exists(lock_path) {
		return {}, false
	}

	lock_fd, lferr := daemon.acquire_lock_file(lock_path, allocator)
	if lferr == .Already_Running {
		eff_wait := wait_timeout_ms if wait_timeout_ms > 0 else 200
		deadline := time.Tick{_nsec = time.tick_now()._nsec + i64(eff_wait) * i64(time.Millisecond)}
		for {
			loaded, rerr := daemon.state_read(st_path, allocator)
			if rerr == .None {
				// When waiting on a concurrent boot, skip any pre-cleanup stale state belonging to a dead PID.
				if eff_wait <= 200 || (loaded.pid > 0 && daemon.is_pid_non_zombie(loaded.pid, allocator)) {
					return loaded, true
				}
				daemon.daemon_state_destroy(&loaded)
			}
			if time.tick_now()._nsec >= deadline._nsec {
				break
			}
			// Fail fast if the booting daemon exited and released its exclusive flock.
			if probe_fd, probe_err := daemon.acquire_lock_file(lock_path, allocator); probe_err == .None {
				defer daemon.release_lock_file(probe_fd)
				_ = daemon.cleanup_stale_daemon(st_path, expected_sock, allocator)
				return {}, false
			}
			time.sleep(25 * time.Millisecond)
		}
		return {}, false
	}
	if lferr != .None {
		return {}, false
	}
	defer daemon.release_lock_file(lock_fd)

	// Exclusive flock succeeded: no live daemon holds this session -> safe to clean stale socket/state.
	_ = daemon.cleanup_stale_daemon(st_path, expected_sock, allocator)
	return {}, false
}

@(private = "package", require_results)
_build_goto_step_json :: proc(url: string, allocator: mem.Allocator) -> string {
	jw: cdp.JSON_Writer
	if cdp.jw_init(&jw, len(url) + 64, allocator) != .None {
		return ""
	}
	defer cdp.jw_destroy(&jw)
	cdp.jw_begin_array(&jw)
	cdp.jw_begin_object(&jw)
	cdp.jw_kv_string(&jw, "action", "goto")
	cdp.jw_kv_string(&jw, "url", url)
	cdp.jw_end_object(&jw)
	cdp.jw_end_array(&jw)
	out, _ := strings.clone(cdp.jw_string(&jw), allocator)
	return out
}

@(private = "file", require_results)
_is_all_ascii_digits :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	for i in 0 ..< len(s) {
		if s[i] < '0' || s[i] > '9' {
			return false
		}
	}
	return true
}

// Convert ergonomic CLI shorthand (`goto <url>`, `click <sel>`, `fill <sel> <val>`, etc.)
// into a strict RFC 8259 1-step JSON array accepted by the daemon `run_steps` endpoint.
@(private = "package", require_results)
_build_shorthand_step_json :: proc(
	pos: []string,
	allocator: mem.Allocator,
) -> (
	out_json: string,
	err_msg: string,
	ok: bool,
) {
	if len(pos) == 0 {
		return "", fmt.aprintf("error: missing shorthand action", allocator = allocator), false
	}
	act := pos[0]
	rest := pos[1:]

	jw: cdp.JSON_Writer
	if cdp.jw_init(&jw, 256, allocator) != .None {
		return "", fmt.aprintf("error: out of memory", allocator = allocator), false
	}
	defer cdp.jw_destroy(&jw)

	cdp.jw_begin_array(&jw)
	cdp.jw_begin_object(&jw)
	cdp.jw_kv_string(&jw, "action", act)

	switch act {
	case "goto":
		if len(rest) != 1 {
			return "", fmt.aprintf("error: usage: mimir browser run goto <url>", allocator = allocator), false
		}
		cdp.jw_kv_string(&jw, "url", rest[0])
	case "reload", "back", "forward":
		if len(rest) != 0 {
			return "", fmt.aprintf("error: usage: mimir browser run %s", act, allocator = allocator), false
		}
	case "click", "dblclick", "hover", "check", "uncheck":
		if len(rest) != 1 {
			return "", fmt.aprintf("error: usage: mimir browser run %s <selector>", act, allocator = allocator), false
		}
		cdp.jw_kv_string(&jw, "selector", rest[0])
	case "drag":
		if len(rest) < 2 {
			return "", fmt.aprintf("error: usage: mimir browser run drag <src_selector> (<dst_selector> | <dx> <dy> | dx=<px> [dy=<px>]) [button=left|right|middle] [steps=<N>]", allocator = allocator), false
		}
		cdp.jw_kv_string(&jw, "selector", rest[0])

		parse_finite_f64 :: proc(raw: string) -> (f64, bool) {
			v, ok := strconv.parse_f64(raw)
			if !ok || math.is_nan(v) || math.is_inf(v) {
				return 0, false
			}
			return v, true
		}

		is_drag_kv_or_flag :: proc(tok: string) -> bool {
			return strings.has_prefix(tok, "dx=") ||
			       strings.has_prefix(tok, "dy=") ||
			       strings.has_prefix(tok, "button=") ||
			       strings.has_prefix(tok, "steps=") ||
			       tok == "--dx" || tok == "--dy" || tok == "--button" || tok == "--steps" ||
			       strings.has_prefix(tok, "--dx=") ||
			       strings.has_prefix(tok, "--dy=") ||
			       strings.has_prefix(tok, "--button=") ||
			       strings.has_prefix(tok, "--steps=")
		}

		drag_target := ""
		drag_dx: f64 = 0
		drag_dy: f64 = 0
		has_dx := false
		has_dy := false
		drag_button := ""
		drag_steps := 0
		has_steps := false
		opt_start := 1

		if len(rest) >= 3 && !is_drag_kv_or_flag(rest[1]) && !is_drag_kv_or_flag(rest[2]) {
			dx_v, dx_ok := parse_finite_f64(rest[1])
			dy_v, dy_ok := parse_finite_f64(rest[2])
			if dx_ok && dy_ok {
				drag_dx = dx_v
				drag_dy = dy_v
				has_dx = true
				has_dy = true
				opt_start = 3
			} else {
				return "", fmt.aprintf("error: usage: mimir browser run drag <src_selector> (<dst_selector> | <dx> <dy> | dx=<px> [dy=<px>]) [button=left|right|middle] [steps=<N>]", allocator = allocator), false
			}
		} else if !is_drag_kv_or_flag(rest[1]) {
			if _, is_num := parse_finite_f64(rest[1]); is_num {
				return "", fmt.aprintf("error: drag received single numeric offset %q without dy; use 'drag <sel> <dx> <dy>' or 'drag <sel> dx=%s'", rest[1], rest[1], allocator = allocator), false
			}
			drag_target = rest[1]
			opt_start = 2
		}

		for j := opt_start; j < len(rest); j += 1 {
			tok := rest[j]
			if strings.has_prefix(tok, "dx=") || strings.has_prefix(tok, "--dx=") {
				if has_dx {
					return "", fmt.aprintf("error: duplicate drag 'dx' argument", allocator = allocator), false
				}
				raw := tok[3:] if strings.has_prefix(tok, "dx=") else tok[5:]
				v, vok := parse_finite_f64(raw)
				if !vok {
					return "", fmt.aprintf("error: invalid drag dx %q", raw, allocator = allocator), false
				}
				drag_dx = v
				has_dx = true
			} else if tok == "--dx" {
				if has_dx {
					return "", fmt.aprintf("error: duplicate drag 'dx' argument", allocator = allocator), false
				}
				if j + 1 >= len(rest) {
					return "", fmt.aprintf("error: '--dx' requires a numeric pixel offset", allocator = allocator), false
				}
				j += 1
				v, vok := parse_finite_f64(rest[j])
				if !vok {
					return "", fmt.aprintf("error: invalid drag dx %q", rest[j], allocator = allocator), false
				}
				drag_dx = v
				has_dx = true
			} else if strings.has_prefix(tok, "dy=") || strings.has_prefix(tok, "--dy=") {
				if has_dy {
					return "", fmt.aprintf("error: duplicate drag 'dy' argument", allocator = allocator), false
				}
				raw := tok[3:] if strings.has_prefix(tok, "dy=") else tok[5:]
				v, vok := parse_finite_f64(raw)
				if !vok {
					return "", fmt.aprintf("error: invalid drag dy %q", raw, allocator = allocator), false
				}
				drag_dy = v
				has_dy = true
			} else if tok == "--dy" {
				if has_dy {
					return "", fmt.aprintf("error: duplicate drag 'dy' argument", allocator = allocator), false
				}
				if j + 1 >= len(rest) {
					return "", fmt.aprintf("error: '--dy' requires a numeric pixel offset", allocator = allocator), false
				}
				j += 1
				v, vok := parse_finite_f64(rest[j])
				if !vok {
					return "", fmt.aprintf("error: invalid drag dy %q", rest[j], allocator = allocator), false
				}
				drag_dy = v
				has_dy = true
			} else if strings.has_prefix(tok, "button=") || strings.has_prefix(tok, "--button=") {
				if len(drag_button) > 0 {
					return "", fmt.aprintf("error: duplicate drag 'button' argument", allocator = allocator), false
				}
				drag_button = tok[7:] if strings.has_prefix(tok, "button=") else tok[9:]
			} else if tok == "--button" {
				if len(drag_button) > 0 {
					return "", fmt.aprintf("error: duplicate drag 'button' argument", allocator = allocator), false
				}
				if j + 1 >= len(rest) {
					return "", fmt.aprintf("error: '--button' requires left|right|middle", allocator = allocator), false
				}
				j += 1
				drag_button = rest[j]
			} else if strings.has_prefix(tok, "steps=") || strings.has_prefix(tok, "--steps=") {
				if has_steps {
					return "", fmt.aprintf("error: duplicate drag 'steps' argument", allocator = allocator), false
				}
				raw := tok[6:] if strings.has_prefix(tok, "steps=") else tok[8:]
				iv, iok := strconv.parse_int(raw, 10)
				if !iok || iv <= 0 || iv > driver.MAX_DRAG_STEPS {
					return "", fmt.aprintf("error: invalid drag steps %q (expected 1..200)", raw, allocator = allocator), false
				}
				drag_steps = iv
				has_steps = true
			} else if tok == "--steps" {
				if has_steps {
					return "", fmt.aprintf("error: duplicate drag 'steps' argument", allocator = allocator), false
				}
				if j + 1 >= len(rest) {
					return "", fmt.aprintf("error: '--steps' requires an integer in 1..200", allocator = allocator), false
				}
				j += 1
				iv, iok := strconv.parse_int(rest[j], 10)
				if !iok || iv <= 0 || iv > driver.MAX_DRAG_STEPS {
					return "", fmt.aprintf("error: invalid drag steps %q (expected 1..200)", rest[j], allocator = allocator), false
				}
				drag_steps = iv
				has_steps = true
			} else {
				return "", fmt.aprintf("error: unexpected drag argument %q; usage: mimir browser run drag <src_selector> (<dst_selector> | <dx> <dy> | dx=<px> [dy=<px>]) [button=left|right|middle] [steps=<N>]", tok, allocator = allocator), false
			}
		}

		if len(drag_target) > 0 && (has_dx || has_dy) {
			return "", fmt.aprintf("error: drag cannot combine destination selector %q with relative dx/dy", drag_target, allocator = allocator), false
		}
		if len(drag_target) == 0 && !has_dx && !has_dy {
			return "", fmt.aprintf("error: usage: mimir browser run drag <src_selector> (<dst_selector> | <dx> <dy> | dx=<px> [dy=<px>]) [button=left|right|middle] [steps=<N>]", allocator = allocator), false
		}
		if len(drag_target) == 0 && drag_dx == 0 && drag_dy == 0 {
			return "", fmt.aprintf("error: drag requires at least one non-zero dx or dy", allocator = allocator), false
		}
		if len(drag_button) > 0 {
			if _, bok := driver.parse_drag_button(drag_button); !bok {
				return "", fmt.aprintf("error: invalid drag button %q (expected left|right|middle)", drag_button, allocator = allocator), false
			}
		}

		if len(drag_target) > 0 {
			cdp.jw_kv_string(&jw, "target", drag_target)
		} else {
			if has_dx { cdp.jw_kv_float(&jw, "dx", drag_dx) }
			if has_dy { cdp.jw_kv_float(&jw, "dy", drag_dy) }
		}
		if len(drag_button) > 0 {
			cdp.jw_kv_string(&jw, "button", drag_button)
		}
		if has_steps {
			cdp.jw_kv_int(&jw, "steps", i64(drag_steps))
		}
	case "set_cookie":
		if len(rest) < 2 || len(rest) > 3 {
			return "", fmt.aprintf("error: usage: mimir browser run set_cookie <name> <value> [url]", allocator = allocator), false
		}
		cdp.jw_kv_string(&jw, "name", rest[0])
		cdp.jw_kv_string(&jw, "value", rest[1])
		if len(rest) == 3 {
			cdp.jw_kv_string(&jw, "url", rest[2])
		}
	case "clear_cookies", "get_cookies", "wait_popup", "close_tab", "tabs":
		if len(rest) != 0 {
			return "", fmt.aprintf("error: usage: mimir browser run %s", act, allocator = allocator), false
		}
	case "set_storage":
		if len(rest) != 3 {
			return "", fmt.aprintf("error: usage: mimir browser run set_storage <local|session> <key> <value>", allocator = allocator), false
		}
		cdp.jw_kv_string(&jw, "kind", rest[0])
		cdp.jw_kv_string(&jw, "key", rest[1])
		cdp.jw_kv_string(&jw, "value", rest[2])
	case "remove_storage":
		if len(rest) != 2 {
			return "", fmt.aprintf("error: usage: mimir browser run remove_storage <local|session> <key>", allocator = allocator), false
		}
		cdp.jw_kv_string(&jw, "kind", rest[0])
		cdp.jw_kv_string(&jw, "key", rest[1])
	case "clear_storage":
		if len(rest) > 1 {
			return "", fmt.aprintf("error: usage: mimir browser run clear_storage [local|session|all]", allocator = allocator), false
		}
		if len(rest) == 1 {
			cdp.jw_kv_string(&jw, "kind", rest[0])
		}
	case "wait_download":
		if len(rest) > 1 {
			return "", fmt.aprintf("error: usage: mimir browser run wait_download [filename_contains]", allocator = allocator), false
		}
		if len(rest) == 1 {
			cdp.jw_kv_string(&jw, "filename_contains", rest[0])
		}
	case "switch_tab":
		if len(rest) != 1 {
			return "", fmt.aprintf("error: usage: mimir browser run switch_tab <index|latest|url_substr|url=...|title=...>", allocator = allocator), false
		}
		if rest[0] == "latest" {
			cdp.jw_kv_bool(&jw, "latest", true)
		} else if len(rest[0]) >= 2 && rest[0][0] == '-' && _is_all_ascii_digits(rest[0][1:]) {
			return "", fmt.aprintf("error: invalid tab index %q (must be >= 0)", rest[0], allocator = allocator), false
		} else if _is_all_ascii_digits(rest[0]) {
			idx, iok := strconv.parse_int(rest[0], 10)
			if !iok || idx < 0 {
				return "", fmt.aprintf("error: invalid tab index %q", rest[0], allocator = allocator), false
			}
			cdp.jw_kv_int(&jw, "index", i64(idx))
		} else if strings.has_prefix(rest[0], "title=") {
			cdp.jw_kv_string(&jw, "title_contains", rest[0][6:])
		} else if strings.has_prefix(rest[0], "url=") {
			cdp.jw_kv_string(&jw, "url_contains", rest[0][4:])
		} else {
			cdp.jw_kv_string(&jw, "url_contains", rest[0])
		}
	case "fill":
		if len(rest) != 2 {
			return "", fmt.aprintf("error: usage: mimir browser run fill <selector> <value>", allocator = allocator), false
		}
		cdp.jw_kv_string(&jw, "selector", rest[0])
		cdp.jw_kv_string(&jw, "value", rest[1])
	case "type":
		if len(rest) != 2 {
			return "", fmt.aprintf("error: usage: mimir browser run type <selector> <text>", allocator = allocator), false
		}
		cdp.jw_kv_string(&jw, "selector", rest[0])
		cdp.jw_kv_string(&jw, "text", rest[1])
	case "press":
		if len(rest) < 1 || len(rest) > 2 {
			return "", fmt.aprintf("error: usage: mimir browser run press <key> [selector]", allocator = allocator), false
		}
		cdp.jw_kv_string(&jw, "key", rest[0])
		if len(rest) == 2 {
			cdp.jw_kv_string(&jw, "selector", rest[1])
		}
	case "select":
		if len(rest) != 2 {
			return "", fmt.aprintf("error: usage: mimir browser run select <selector> <value>", allocator = allocator), false
		}
		cdp.jw_kv_string(&jw, "selector", rest[0])
		cdp.jw_kv_string(&jw, "value", rest[1])
	case "scroll":
		parse_scroll_f64 :: proc(raw: string) -> (f64, bool) {
			v, ok := strconv.parse_f64(raw)
			if !ok || math.is_nan(v) || math.is_inf(v) {
				return 0, false
			}
			return v, true
		}
		if len(rest) == 2 {
			dx_v, dx_ok := parse_scroll_f64(rest[0])
			dy_v, dy_ok := parse_scroll_f64(rest[1])
			if !dx_ok || !dy_ok {
				return "", fmt.aprintf("error: usage: mimir browser run scroll [selector] <dx> <dy>", allocator = allocator), false
			}
			cdp.jw_kv_float(&jw, "dx", dx_v)
			cdp.jw_kv_float(&jw, "dy", dy_v)
		} else if len(rest) == 3 {
			dx_v, dx_ok := parse_scroll_f64(rest[1])
			dy_v, dy_ok := parse_scroll_f64(rest[2])
			if !dx_ok || !dy_ok {
				return "", fmt.aprintf("error: usage: mimir browser run scroll [selector] <dx> <dy>", allocator = allocator), false
			}
			cdp.jw_kv_string(&jw, "selector", rest[0])
			cdp.jw_kv_float(&jw, "dx", dx_v)
			cdp.jw_kv_float(&jw, "dy", dy_v)
		} else {
			return "", fmt.aprintf("error: usage: mimir browser run scroll [selector] <dx> <dy>", allocator = allocator), false
		}
	case "wait":
		if len(rest) != 1 {
			return "", fmt.aprintf("error: usage: mimir browser run wait <ms|networkidle|selector>", allocator = allocator), false
		}
		if _is_all_ascii_digits(rest[0]) {
			ms, mok := strconv.parse_int(rest[0], 10)
			if !mok || ms < 0 {
				return "", fmt.aprintf("error: invalid wait duration %q", rest[0], allocator = allocator), false
			}
			cdp.jw_kv_int(&jw, "ms", i64(ms))
		} else if rest[0] == "networkidle" {
			cdp.jw_kv_string(&jw, "state", "networkidle")
		} else {
			cdp.jw_kv_string(&jw, "selector", rest[0])
		}
	case "eval":
		if len(rest) != 1 {
			return "", fmt.aprintf("error: usage: mimir browser run eval <expr>", allocator = allocator), false
		}
		cdp.jw_kv_string(&jw, "expr", rest[0])
	case "viewport":
		if len(rest) != 1 {
			return "", fmt.aprintf("error: usage: mimir browser run viewport <preset|WxH>", allocator = allocator), false
		}
		w, h, _, _, vok := driver.parse_viewport_preset(rest[0])
		if !vok {
			return "", fmt.aprintf("error: invalid viewport %q", rest[0], allocator = allocator), false
		}
		if rest[0] == "desktop" || rest[0] == "laptop" || rest[0] == "tablet" || rest[0] == "mobile" {
			cdp.jw_kv_string(&jw, "preset", rest[0])
		} else {
			cdp.jw_kv_int(&jw, "width", i64(w))
			cdp.jw_kv_int(&jw, "height", i64(h))
		}
	case "snapshot":
		if len(rest) > 1 {
			return "", fmt.aprintf("error: usage: mimir browser run snapshot [scope]", allocator = allocator), false
		}
		if len(rest) == 1 {
			cdp.jw_kv_string(&jw, "scope", rest[0])
		}
	case "screenshot":
		if len(rest) > 1 {
			return "", fmt.aprintf("error: usage: mimir browser run screenshot [out]", allocator = allocator), false
		}
		if len(rest) == 1 {
			cdp.jw_kv_string(&jw, "out", rest[0])
		}
	case "expect":
		if len(rest) < 1 {
			return "", fmt.aprintf("error: usage: mimir browser run expect <assert_kind> [args...]", allocator = allocator), false
		}
		kind := rest[0]
		eargs := rest[1:]
		cdp.jw_kv_string(&jw, "assert", kind)
		switch kind {
		case "visible", "hidden", "checked", "unchecked", "enabled", "disabled":
			if len(eargs) != 1 {
				return "", fmt.aprintf("error: usage: mimir browser run expect %s <selector>", kind, allocator = allocator), false
			}
			cdp.jw_kv_string(&jw, "selector", eargs[0])
		case "text", "text_contains":
			if len(eargs) == 1 {
				cdp.jw_kv_string(&jw, "text", eargs[0])
			} else if len(eargs) == 2 {
				cdp.jw_kv_string(&jw, "selector", eargs[0])
				cdp.jw_kv_string(&jw, "text", eargs[1])
			} else {
				return "", fmt.aprintf("error: usage: mimir browser run expect %s [selector] <text>", kind, allocator = allocator), false
			}
		case "value":
			if len(eargs) != 2 {
				return "", fmt.aprintf("error: usage: mimir browser run expect value <selector> <value>", allocator = allocator), false
			}
			cdp.jw_kv_string(&jw, "selector", eargs[0])
			cdp.jw_kv_string(&jw, "value", eargs[1])
		case "count":
			if len(eargs) != 2 {
				return "", fmt.aprintf("error: usage: mimir browser run expect count <selector> <N>", allocator = allocator), false
			}
			n, nok := strconv.parse_int(eargs[1], 10)
			if !nok || n < 0 {
				return "", fmt.aprintf("error: invalid count %q", eargs[1], allocator = allocator), false
			}
			cdp.jw_kv_string(&jw, "selector", eargs[0])
			cdp.jw_kv_int(&jw, "count", i64(n))
		case "attr", "attribute":
			if len(eargs) < 2 || len(eargs) > 3 {
				return "", fmt.aprintf("error: usage: mimir browser run expect attr <selector> <attr> [value]", allocator = allocator), false
			}
			cdp.jw_kv_string(&jw, "selector", eargs[0])
			cdp.jw_kv_string(&jw, "attr", eargs[1])
			if len(eargs) == 3 {
				cdp.jw_kv_string(&jw, "value", eargs[2])
			}
		case "url", "url_contains":
			if len(eargs) != 1 {
				return "", fmt.aprintf("error: usage: mimir browser run expect %s <url>", kind, allocator = allocator), false
			}
			cdp.jw_kv_string(&jw, "url", eargs[0])
		case "title", "title_contains":
			if len(eargs) != 1 {
				return "", fmt.aprintf("error: usage: mimir browser run expect %s <title>", kind, allocator = allocator), false
			}
			cdp.jw_kv_string(&jw, "text", eargs[0])
		case "eval", "truthy":
			if len(eargs) != 1 {
				return "", fmt.aprintf("error: usage: mimir browser run expect %s <expr>", kind, allocator = allocator), false
			}
			cdp.jw_kv_string(&jw, "expr", eargs[0])
		case "console_clean", "network_ok":
			if len(eargs) != 0 {
				return "", fmt.aprintf("error: usage: mimir browser run expect %s", kind, allocator = allocator), false
			}
		case "style":
			if len(eargs) != 3 {
				return "", fmt.aprintf("error: usage: mimir browser run expect style <selector> <prop> <value>", allocator = allocator), false
			}
			cdp.jw_kv_string(&jw, "selector", eargs[0])
			cdp.jw_kv_string(&jw, "prop", eargs[1])
			cdp.jw_kv_string(&jw, "value", eargs[2])
		case "no_overflow":
			if len(eargs) == 1 {
				if eargs[0] == "x" || eargs[0] == "y" || eargs[0] == "both" {
					cdp.jw_kv_string(&jw, "axis", eargs[0])
				} else {
					cdp.jw_kv_string(&jw, "selector", eargs[0])
				}
			} else if len(eargs) == 2 {
				cdp.jw_kv_string(&jw, "selector", eargs[0])
				cdp.jw_kv_string(&jw, "axis", eargs[1])
			} else if len(eargs) > 2 {
				return "", fmt.aprintf("error: usage: mimir browser run expect no_overflow [selector] [x|y|both]", allocator = allocator), false
			}
		case:
			return "", fmt.aprintf("error: unknown expect kind %q", kind, allocator = allocator), false
		}
	case:
		return "", fmt.aprintf("error: unknown browser shorthand action %q; run 'mimir browser run --help'", act, allocator = allocator), false
	}

	cdp.jw_end_object(&jw)
	cdp.jw_end_array(&jw)
	if !cdp.jw_ok(&jw) {
		return "", fmt.aprintf("error: out of memory", allocator = allocator), false
	}
	res, cerr := strings.clone(cdp.jw_string(&jw), allocator)
	if cerr != .None {
		return "", fmt.aprintf("error: out of memory", allocator = allocator), false
	}
	return res, "", true
}

@(private = "file", require_results)
_expect_kind_to_str :: proc "contextless" (k: runner.Expect_Kind) -> string {
	switch k {
	case .None:
		return ""
	case .Visible:
		return "visible"
	case .Hidden:
		return "hidden"
	case .Text:
		return "text"
	case .Text_Contains:
		return "text_contains"
	case .Value:
		return "value"
	case .Checked:
		return "checked"
	case .Unchecked:
		return "unchecked"
	case .Enabled:
		return "enabled"
	case .Disabled:
		return "disabled"
	case .Count:
		return "count"
	case .Attr:
		return "attr"
	case .URL:
		return "url"
	case .URL_Contains:
		return "url_contains"
	case .Title:
		return "title"
	case .Title_Contains:
		return "title_contains"
	case .Eval_Truthy:
		return "eval"
	case .Console_Clean:
		return "console_clean"
	case .Network_Ok:
		return "network_ok"
	case .Style:
		return "style"
	case .No_Overflow:
		return "no_overflow"
	}
	return ""
}

// Serialize a loaded TOML/JSON `runner.Scenario` into canonical JSON for daemon IPC.
@(private = "package", require_results)
_serialize_scenario_to_json :: proc(sc: ^runner.Scenario, allocator: mem.Allocator) -> (string, bool) {
	jw: cdp.JSON_Writer
	if cdp.jw_init(&jw, 512, allocator) != .None {
		return "", false
	}
	defer cdp.jw_destroy(&jw)

	cdp.jw_begin_object(&jw)
	if len(sc.name) > 0 { cdp.jw_kv_string(&jw, "name", sc.name) }
	if len(sc.base_url) > 0 { cdp.jw_kv_string(&jw, "base_url", sc.base_url) }
	if len(sc.viewport) > 0 { cdp.jw_kv_string(&jw, "viewport", sc.viewport) }
	if len(sc.color_scheme) > 0 { cdp.jw_kv_string(&jw, "color_scheme", sc.color_scheme) }
	if len(sc.reduced_motion) > 0 { cdp.jw_kv_string(&jw, "reduced_motion", sc.reduced_motion) }
	if sc.timeout_ms > 0 { cdp.jw_kv_int(&jw, "timeout_ms", i64(sc.timeout_ms)) }
	if sc.fail_on_console_error { cdp.jw_kv_bool(&jw, "fail_on_console_error", true) }
	if sc.fail_on_network_error { cdp.jw_kv_bool(&jw, "fail_on_network_error", true) }
	if len(sc.ignore_console_errors) > 0 {
		cdp.jw_key(&jw, "ignore_console_errors")
		cdp.jw_begin_array(&jw)
		for p in sc.ignore_console_errors { cdp.jw_string_val(&jw, p) }
		cdp.jw_end_array(&jw)
	}
	if len(sc.ignore_network_urls) > 0 {
		cdp.jw_key(&jw, "ignore_network_urls")
		cdp.jw_begin_array(&jw)
		for p in sc.ignore_network_urls { cdp.jw_string_val(&jw, p) }
		cdp.jw_end_array(&jw)
	}

	cdp.jw_key(&jw, "steps")
	cdp.jw_begin_array(&jw)
	for &st in sc.steps {
		cdp.jw_begin_object(&jw)
		cdp.jw_kv_string(&jw, "action", runner.step_kind_name(st.kind))
		if len(st.name) > 0 { cdp.jw_kv_string(&jw, "name", st.name) }
		if st.expect_kind != .None { cdp.jw_kv_string(&jw, "assert", _expect_kind_to_str(st.expect_kind)) }
		if len(st.url) > 0 { cdp.jw_kv_string(&jw, "url", st.url) }
		if len(st.selector) > 0 { cdp.jw_kv_string(&jw, "selector", st.selector) }
		if len(st.target) > 0 { cdp.jw_kv_string(&jw, "target", st.target) }
		if len(st.button) > 0 { cdp.jw_kv_string(&jw, "button", st.button) }
		if len(st.value) > 0 { cdp.jw_kv_string(&jw, "value", st.value) }
		if len(st.text) > 0 { cdp.jw_kv_string(&jw, "text", st.text) }
		if len(st.key) > 0 { cdp.jw_kv_string(&jw, "key", st.key) }
		if len(st.preset) > 0 { cdp.jw_kv_string(&jw, "preset", st.preset) }
		if len(st.color_scheme) > 0 { cdp.jw_kv_string(&jw, "color_scheme", st.color_scheme) }
		if len(st.reduced_motion) > 0 { cdp.jw_kv_string(&jw, "reduced_motion", st.reduced_motion) }
		if len(st.expr) > 0 { cdp.jw_kv_string(&jw, "expr", st.expr) }
		if len(st.out) > 0 { cdp.jw_kv_string(&jw, "out", st.out) }
		if len(st.domain) > 0 { cdp.jw_kv_string(&jw, "domain", st.domain) }
		if len(st.cookie_path) > 0 { cdp.jw_kv_string(&jw, "path", st.cookie_path) }
		if len(st.same_site) > 0 { cdp.jw_kv_string(&jw, "same_site", st.same_site) }
		if len(st.storage_kind) > 0 { cdp.jw_kv_string(&jw, "kind", st.storage_kind) }
		if len(st.filename_contains) > 0 { cdp.jw_kv_string(&jw, "filename_contains", st.filename_contains) }
		if len(st.url_contains) > 0 { cdp.jw_kv_string(&jw, "url_contains", st.url_contains) }
		if len(st.title_contains) > 0 { cdp.jw_kv_string(&jw, "title_contains", st.title_contains) }
		if len(st.mode) > 0 { cdp.jw_kv_string(&jw, "mode", st.mode) }
		if len(st.format) > 0 { cdp.jw_kv_string(&jw, "format", st.format) }
		if len(st.wait_until) > 0 { cdp.jw_kv_string(&jw, "wait_until", st.wait_until) }
		if len(st.state) > 0 { cdp.jw_kv_string(&jw, "state", st.state) }
		if len(st.attr) > 0 { cdp.jw_kv_string(&jw, "attr", st.attr) }
		if len(st.prop) > 0 { cdp.jw_kv_string(&jw, "prop", st.prop) }
		if len(st.contains) > 0 { cdp.jw_kv_string(&jw, "contains", st.contains) }
		if len(st.axis) > 0 { cdp.jw_kv_string(&jw, "axis", st.axis) }
		if st.has_prompt_text { cdp.jw_kv_string(&jw, "prompt_text", st.prompt_text) }
		if len(st.scope) > 0 { cdp.jw_kv_string(&jw, "scope", st.scope) }
		if len(st.method) > 0 { cdp.jw_kv_string(&jw, "method", st.method) }
		if len(st.content_type) > 0 { cdp.jw_kv_string(&jw, "content_type", st.content_type) }
		if len(st.body) > 0 { cdp.jw_kv_string(&jw, "body", st.body) }
		if len(st.body_json) > 0 { cdp.jw_kv_string(&jw, "body_json", st.body_json) }
		if len(st.body_file) > 0 { cdp.jw_kv_string(&jw, "body_file", st.body_file) }
		if len(st.fail_reason) > 0 { cdp.jw_kv_string(&jw, "fail_reason", st.fail_reason) }
		if st.width > 0 { cdp.jw_kv_int(&jw, "width", i64(st.width)) }
		if st.height > 0 { cdp.jw_kv_int(&jw, "height", i64(st.height)) }
		if st.timeout_ms > 0 { cdp.jw_kv_int(&jw, "timeout_ms", i64(st.timeout_ms)) }
		if st.delay_ms > 0 { cdp.jw_kv_int(&jw, "delay_ms", i64(st.delay_ms)) }
		if st.ms > 0 { cdp.jw_kv_int(&jw, "ms", i64(st.ms)) }
		if st.status > 0 { cdp.jw_kv_int(&jw, "status", i64(st.status)) }
		if st.times > 0 { cdp.jw_kv_int(&jw, "times", i64(st.times)) }
		if st.has_count { cdp.jw_kv_int(&jw, "count", i64(st.count)) }
		if st.max_depth > 0 { cdp.jw_kv_int(&jw, "max_depth", i64(st.max_depth)) }
		if st.max_bytes > 0 { cdp.jw_kv_int(&jw, "max_bytes", i64(st.max_bytes)) }
		if st.quality > 0 { cdp.jw_kv_int(&jw, "quality", i64(st.quality)) }
		if st.min_bytes > 0 { cdp.jw_kv_int(&jw, "min_bytes", i64(st.min_bytes)) }
		if st.has_tab_index { cdp.jw_kv_int(&jw, "index", i64(st.tab_index)) }
		if st.has_drag_steps { cdp.jw_kv_int(&jw, "steps", i64(st.drag_steps)) }
		if st.has_dx || st.dx != 0 { cdp.jw_kv_float(&jw, "dx", st.dx) }
		if st.has_dy || st.dy != 0 { cdp.jw_kv_float(&jw, "dy", st.dy) }
		if st.has_expires { cdp.jw_kv_float(&jw, "expires", st.expires) }
		if st.has_accept { cdp.jw_kv_bool(&jw, "accept", st.accept) }
		if st.interactive_only { cdp.jw_kv_bool(&jw, "interactive_only", true) }
		if st.exact { cdp.jw_kv_bool(&jw, "exact", true) }
		if st.negate { cdp.jw_kv_bool(&jw, "negate", true) }
		if st.http_only { cdp.jw_kv_bool(&jw, "http_only", true) }
		if st.secure { cdp.jw_kv_bool(&jw, "secure", true) }
		if st.latest { cdp.jw_kv_bool(&jw, "latest", true) }
		if st.passthrough { cdp.jw_kv_bool(&jw, "passthrough", true) }
		if len(st.files) > 0 {
			cdp.jw_key(&jw, "files")
			cdp.jw_begin_array(&jw)
			for f in st.files { cdp.jw_string_val(&jw, f) }
			cdp.jw_end_array(&jw)
		}
		if len(st.headers) > 0 {
			cdp.jw_key(&jw, "headers")
			cdp.jw_begin_object(&jw)
			for h in st.headers { cdp.jw_kv_string(&jw, h[0], h[1]) }
			cdp.jw_end_object(&jw)
		}
		cdp.jw_end_object(&jw)
	}
	cdp.jw_end_array(&jw)
	cdp.jw_end_object(&jw)
	if !cdp.jw_ok(&jw) {
		return "", false
	}
	out, err := strings.clone(cdp.jw_string(&jw), allocator)
	return out, err == .None
}

@(private = "package", require_results)
_render_browser_run_response :: proc(
	resp: string,
	session_name: string,
	json_mode: bool,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 512 * mem.Kilobyte}) != nil {
		_emit_browser_error(io_ctx, json_mode, driver.DIAG_X_ALLOC_FAILED, "error: out of memory", session_name, allocator)
		return .IO_Error
	}
	defer arena.destroy(&a)

	sf := source.Source_File{text = resp}
	pr := json.parse(&a, &sf, nil, json.JSON_OPTIONS_STRICT)
	if pr.has_errors || pr.doc == nil || !pr.doc.has_root {
		_emit_browser_error(io_ctx, json_mode, "IPC_ERROR", "error: invalid JSON response from browser daemon", session_name, allocator)
		return .IO_Error
	}
	root_obj, rok := json.value_object(&pr.doc.root)
	if !rok {
		_emit_browser_error(io_ctx, json_mode, "IPC_ERROR", "error: invalid JSON response from browser daemon", session_name, allocator)
		return .IO_Error
	}

	ok_flag, _ := json.object_get_bool(root_obj, "ok")
	res_member, has_res_m := json.object_get(root_obj, "result")
	res_obj, has_res := json.object_get_object(root_obj, "result")
	if !has_res || !has_res_m {
		err_code, _ := json.object_get_string(root_obj, "code")
		err_msg, _ := json.object_get_string(root_obj, "error")
		_emit_browser_error(io_ctx, json_mode, err_code, err_msg, session_name, allocator)
		return .Diag_Error
	}

	js_errors, _ := json.object_get_int(res_obj, "js_errors")
	net_errors, _ := json.object_get_int(res_obj, "net_errors")

	if json_mode {
		// P1-5: Emit consistent JSONL envelope with `"type":"browser_run"`, `"session"`,
		// and additive `"js_errors"` / `"net_errors"` (+ optional tails when non-empty).
		rspan := res_member.value.span
		if int(rspan.start) < int(rspan.end) && int(rspan.end) <= len(resp) {
			ow: cdp.JSON_Writer
			if cdp.jw_init(&ow, len(resp) + 192, allocator) != .None {
				return .IO_Error
			}
			defer cdp.jw_destroy(&ow)
			cdp.jw_begin_object(&ow)
			cdp.jw_kv_string(&ow, "type", "browser_run")
			cdp.jw_kv_bool(&ow, "ok", ok_flag)
			cdp.jw_kv_string(&ow, "session", session_name)
			cdp.jw_kv_int(&ow, "js_errors", js_errors)
			cdp.jw_kv_int(&ow, "net_errors", net_errors)
			if jt, has_jt := json.object_get_array(res_obj, "js_error_tail"); has_jt && len(jt) > 0 {
				cdp.jw_key(&ow, "js_error_tail")
				cdp.jw_begin_array(&ow)
				for &ev in jt {
					if sv, sok := json.value_string(&ev); sok {
						cdp.jw_string_val(&ow, sv)
					}
				}
				cdp.jw_end_array(&ow)
			}
			if nt, has_nt := json.object_get_array(res_obj, "net_error_tail"); has_nt && len(nt) > 0 {
				cdp.jw_key(&ow, "net_error_tail")
				cdp.jw_begin_array(&ow)
				for &ev in nt {
					if sv, sok := json.value_string(&ev); sok {
						cdp.jw_string_val(&ow, sv)
					}
				}
				cdp.jw_end_array(&ow)
			}
			cdp.jw_kv_raw(&ow, "result", resp[rspan.start:rspan.end])
			cdp.jw_end_object(&ow)
			if _write_str(io_ctx.stdout, cdp.jw_string(&ow)) != .None || _write_str(io_ctx.stdout, "\n") != .None {
				return .IO_Error
			}
			return .Ok if ok_flag else .Diag_Error
		}
		if _write_str(io_ctx.stdout, resp) != .None || _write_str(io_ctx.stdout, "\n") != .None {
			return .IO_Error
		}
		return .Ok if ok_flag else .Diag_Error
	}

	passed, _ := json.object_get_bool(res_obj, "passed")
	passed_steps, _ := json.object_get_int(res_obj, "passed_steps")
	total_steps, _ := json.object_get_int(res_obj, "total_steps")
	cur_url, _ := json.object_get_string(res_obj, "url")
	run_ecode, _ := json.object_get_string(res_obj, "error_code")
	run_emsg, _ := json.object_get_string(res_obj, "error")

	hdr := fmt.aprintf(
		"%s steps=%d/%d%s%s js_errors=%d net_errors=%d\n",
		"PASS" if passed else "FAIL",
		passed_steps,
		total_steps,
		" url=" if len(cur_url) > 0 else "",
		cur_url,
		js_errors,
		net_errors,
		allocator = allocator,
	)
	defer delete(hdr, allocator)
	if _write_str(io_ctx.stdout, hdr) != .None {
		return .IO_Error
	}

	if js_errors > 0 {
		if jt, has_jt := json.object_get_array(res_obj, "js_error_tail"); has_jt {
			limit := min(len(jt), 3)
			for i in 0 ..< limit {
				if sv, sok := json.value_string(&jt[i]); sok && len(sv) > 0 {
					if _write_str(io_ctx.stdout, "  js_error: ") != .None ||
					   _write_str(io_ctx.stdout, sv) != .None ||
					   _write_str(io_ctx.stdout, "\n") != .None {
						return .IO_Error
					}
				}
			}
		}
	}
	if net_errors > 0 {
		if nt, has_nt := json.object_get_array(res_obj, "net_error_tail"); has_nt {
			limit := min(len(nt), 3)
			for i in 0 ..< limit {
				if sv, sok := json.value_string(&nt[i]); sok && len(sv) > 0 {
					if _write_str(io_ctx.stdout, "  net_error: ") != .None ||
					   _write_str(io_ctx.stdout, sv) != .None ||
					   _write_str(io_ctx.stdout, "\n") != .None {
						return .IO_Error
					}
				}
			}
		}
	}

	if steps_arr, has_steps := json.object_get_array(res_obj, "steps"); has_steps {
		for &sv in steps_arr {
			sobj, sok := json.value_object(&sv)
			if !sok { continue }
			idx, _ := json.object_get_int(sobj, "index")
			act, _ := json.object_get_string(sobj, "action")
			s_ok, _ := json.object_get_bool(sobj, "ok")
			out_s, _ := json.object_get_string(sobj, "output")
			art_s, _ := json.object_get_string(sobj, "artifact")
			ecode, _ := json.object_get_string(sobj, "error_code")
			emsg, _ := json.object_get_string(sobj, "error")

			line := fmt.aprintf(
				"  [%d] %s %s%s%s%s%s%s%s\n",
				idx,
				"OK" if s_ok else "ERR",
				act,
				" artifact=" if len(art_s) > 0 else "",
				art_s,
				" code=" if (!s_ok && len(ecode) > 0) else "",
				ecode if !s_ok else "",
				" msg=" if (!s_ok && len(emsg) > 0) else "",
				emsg if !s_ok else "",
				allocator = allocator,
			)
			werr := _write_str(io_ctx.stdout, line)
			delete(line, allocator)
			if werr != .None {
				return .IO_Error
			}
			if len(out_s) > 0 {
				if _write_str(io_ctx.stdout, "    output: ") != .None ||
				   _write_str(io_ctx.stdout, out_s) != .None ||
				   _write_str(io_ctx.stdout, "\n") != .None {
					return .IO_Error
				}
			}
		}
	}

	if !passed && len(run_emsg) > 0 {
		eline := fmt.aprintf(
			"  ERR %s%s%s\n",
			run_ecode,
			": " if len(run_ecode) > 0 else "",
			run_emsg,
			allocator = allocator,
		)
		werr := _write_str(io_ctx.stdout, eline)
		delete(eline, allocator)
		if werr != .None {
			return .IO_Error
		}
	}

	return .Ok if (ok_flag && passed) else .Diag_Error
}

@(private = "package")
_merge_scenario_ignore_patterns :: proc(dst: ^[]string, extra: []string, allocator: mem.Allocator) {
	if dst == nil || len(extra) == 0 || allocator.procedure == nil {
		return
	}
	merged, merr := make([dynamic]string, 0, len(dst^) + len(extra), allocator)
	if merr != .None {
		return
	}
	defer delete(merged)
	for existing in dst^ {
		_, _ = append(&merged, existing)
	}
	added := 0
	for pat in extra {
		if len(pat) == 0 {
			continue
		}
		dup := false
		for cur in merged {
			if cur == pat {
				dup = true
				break
			}
		}
		if dup {
			continue
		}
		if cloned, cerr := strings.clone(pat, allocator); cerr == .None {
			_, _ = append(&merged, cloned)
			added += 1
		}
	}
	if added == 0 {
		return
	}
	exact, aerr := make([]string, len(merged), allocator)
	if aerr != .None {
		// Free newly cloned patterns past original len(dst^).
		for i in len(dst^) ..< len(merged) {
			delete(merged[i], allocator)
		}
		return
	}
	copy(exact, merged[:])
	delete(dst^, allocator)
	dst^ = exact
}

// Compute a compact, token-efficient line-level diff showing ONLY `- <removed>` and `+ <added>` lines
// (or `(no changes)` when identical). Uses common prefix/suffix trimming + exact LCS DP on the changed window.
@(private = "package", require_results)
_compute_compact_line_diff :: proc(
	old_text: string,
	new_text: string,
	allocator: mem.Allocator,
) -> (
	diff_text: string,
	changed: bool,
) {
	old_t := strings.trim_right(old_text, "\r\n")
	new_t := strings.trim_right(new_text, "\r\n")
	if old_t == new_t {
		c, _ := strings.clone("(no changes)", allocator)
		return c, false
	}

	old_lines := strings.split(old_t, "\n", allocator) if len(old_t) > 0 else nil
	defer delete(old_lines, allocator)
	new_lines := strings.split(new_t, "\n", allocator) if len(new_t) > 0 else nil
	defer delete(new_lines, allocator)

	n := len(old_lines)
	m := len(new_lines)

	prefix := 0
	for prefix < n && prefix < m && old_lines[prefix] == new_lines[prefix] {
		prefix += 1
	}

	suffix := 0
	for suffix < (n - prefix) && suffix < (m - prefix) &&
	    old_lines[n - 1 - suffix] == new_lines[m - 1 - suffix] {
		suffix += 1
	}

	a := old_lines[prefix : n - suffix]
	b := new_lines[prefix : m - suffix]
	la := len(a)
	lb := len(b)

	sb := strings.builder_make(0, 256, allocator)
	defer strings.builder_destroy(&sb)

	if la == 0 && lb == 0 {
		c, _ := strings.clone("(no changes)", allocator)
		return c, false
	}

	if la > 0 && lb > 0 && la * lb <= 250_000 {
		cols := lb + 1
		dp, dperr := make([]u32, (la + 1) * cols, allocator)
		if dperr == .None {
			defer delete(dp, allocator)
			for i := la - 1; i >= 0; i -= 1 {
				for j := lb - 1; j >= 0; j -= 1 {
					if a[i] == b[j] {
						dp[i * cols + j] = dp[(i + 1) * cols + (j + 1)] + 1
					} else {
						down := dp[(i + 1) * cols + j]
						right := dp[i * cols + (j + 1)]
						dp[i * cols + j] = down if down >= right else right
					}
				}
			}
			i, j := 0, 0
			for i < la && j < lb {
				if a[i] == b[j] {
					i += 1
					j += 1
				} else if dp[(i + 1) * cols + j] >= dp[i * cols + (j + 1)] {
					strings.write_string(&sb, "- ")
					strings.write_string(&sb, a[i])
					strings.write_byte(&sb, '\n')
					i += 1
				} else {
					strings.write_string(&sb, "+ ")
					strings.write_string(&sb, b[j])
					strings.write_byte(&sb, '\n')
					j += 1
				}
			}
			for i < la {
				strings.write_string(&sb, "- ")
				strings.write_string(&sb, a[i])
				strings.write_byte(&sb, '\n')
				i += 1
			}
			for j < lb {
				strings.write_string(&sb, "+ ")
				strings.write_string(&sb, b[j])
				strings.write_byte(&sb, '\n')
				j += 1
			}
		} else {
			for ln in a {
				strings.write_string(&sb, "- ")
				strings.write_string(&sb, ln)
				strings.write_byte(&sb, '\n')
			}
			for ln in b {
				strings.write_string(&sb, "+ ")
				strings.write_string(&sb, ln)
				strings.write_byte(&sb, '\n')
			}
		}
	} else {
		for ln in a {
			strings.write_string(&sb, "- ")
			strings.write_string(&sb, ln)
			strings.write_byte(&sb, '\n')
		}
		for ln in b {
			strings.write_string(&sb, "+ ")
			strings.write_string(&sb, ln)
			strings.write_byte(&sb, '\n')
		}
	}

	res := strings.trim_right(strings.to_string(sb), "\n")
	if len(res) == 0 {
		c, _ := strings.clone("(no changes)", allocator)
		return c, false
	}
	out, _ := strings.clone(res, allocator)
	return out, true
}
