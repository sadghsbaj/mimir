#+vet explicit-allocators
package browser_runner

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"
import cdp "mimir_browser:cdp"
import driver "mimir_browser:driver"
import bproc "mimir_browser:proc"

Step_Hook_Action :: enum u8 {
	Continue = 0, // Proceed to execute the step normally
	Skip,         // Skip executing this step (counted as ok)
	Abort,        // Abort remaining steps early
}

Session_Ready_Proc :: #type proc(
	s: ^driver.Session,
	sc: ^Scenario,
	user_data: rawptr,
)

Step_Before_Proc :: #type proc(
	s: ^driver.Session,
	sc: ^Scenario,
	st: ^Step,
	step_idx: int,
	user_data: rawptr,
) -> Step_Hook_Action

Step_After_Proc :: #type proc(
	s: ^driver.Session,
	sc: ^Scenario,
	st: ^Step,
	step_idx: int,
	res: ^Step_Result,
	user_data: rawptr,
) -> bool // return false to abort remaining steps

Step_Hooks :: struct {
	on_session_ready:    Session_Ready_Proc,
	on_session_teardown: Session_Ready_Proc,
	before_step:         Step_Before_Proc,
	after_step:          Step_After_Proc,
	suppress_expects:    bool,
	user_data:           rawptr,
}

Run_Options :: struct {
	workspace_root:                string,
	cache_dir:                     string,
	artifacts_root_override:       string,
	base_url_override:             string,
	browser_opts:                  bproc.Chrome_Options,
	existing_browser:              ^driver.Browser,
	existing_session:              ^driver.Session,
	default_timeout_ms:            int,
	navigation_timeout_ms:         int,
	expect_timeout_ms:             int,
	testid_attr:                   string,
	max_runs:                      int,
	fail_on_console_error:         bool,
	fail_on_network_error:         bool,
	ignore_console_errors:         []string,
	ignore_network_urls:           []string,
	disable_screenshot_on_failure: bool,
	step_hooks:                    ^Step_Hooks,
}

// Match `text` against a single ignore pattern:
//   - If `pattern` contains `*`, performs linear non-backtracking wildcard match (`*` matches 0+ bytes).
//   - Otherwise performs substring match (`strings.contains(text, pattern)`).
@(require_results)
matches_ignore_pattern :: proc(text: string, pattern: string) -> bool {
	if len(pattern) == 0 {
		return false
	}
	if strings.index_byte(pattern, '*') < 0 {
		return strings.contains(text, pattern)
	}
	pi, ti := 0, 0
	star_pi, star_ti := -1, 0
	for ti < len(text) {
		if pi < len(pattern) && pattern[pi] == text[ti] {
			pi += 1
			ti += 1
		} else if pi < len(pattern) && pattern[pi] == '*' {
			star_pi = pi
			star_ti = ti
			pi += 1
		} else if star_pi >= 0 {
			pi = star_pi + 1
			star_ti += 1
			ti = star_ti
		} else {
			return false
		}
	}
	for pi < len(pattern) && pattern[pi] == '*' {
		pi += 1
	}
	return pi == len(pattern)
}

@(require_results)
matches_any_ignore_pattern :: proc(text: string, patterns: []string) -> bool {
	for pat in patterns {
		if matches_ignore_pattern(text, pat) {
			return true
		}
	}
	return false
}

@(require_results)
is_console_entry_ignored :: proc(
	ce: cdp.Console_Entry,
	ignore_console_errors: []string,
	ignore_network_urls: []string,
) -> bool {
	if matches_any_ignore_pattern(ce.text, ignore_console_errors) {
		return true
	}
	// Chrome also mirrors failed/4xx+ HTTP requests into `Log.entryAdded` with `source="network"` and `url`.
	// Suppress those console entries automatically whenever the URL is ignored by `ignore_network_urls`!
	if ce.source == "network" && len(ce.url) > 0 && matches_any_ignore_pattern(ce.url, ignore_network_urls) {
		return true
	}
	return false
}

Step_Result :: struct {
	index:              int,
	action:             string,
	name:               string,
	ok:                 bool,
	duration_ms:        f64,
	error_code:         string,
	error_msg:          string,
	output:             string,
	artifact_path:      string,
	failure_screenshot: string,
	failure_snapshot:   string,
}

Run_Result :: struct {
	scenario_name:      string,
	run_id:             string,
	run_dir:            string,
	passed:             bool,
	total_steps:        int,
	passed_steps:       int,
	failed_step:        int, // -1 if none
	duration_ms:        f64,
	error_code:         string,
	error_detail:       string,
	failure_screenshot: string,
	failure_snapshot:   string,
	failure_recording:  string,
	steps:              []Step_Result,
	console_tail:       []cdp.Console_Entry,
	network_errors:     []cdp.Network_Entry,
	exceptions:         []cdp.Exception_Entry,
	allocator:          mem.Allocator,
}

run_result_destroy :: proc(r: ^Run_Result) {
	if r == nil || r.allocator.procedure == nil {
		return
	}
	a := r.allocator
	delete(r.scenario_name, a)
	delete(r.run_id, a)
	delete(r.run_dir, a)
	delete(r.error_code, a)
	delete(r.error_detail, a)
	delete(r.failure_screenshot, a)
	delete(r.failure_snapshot, a)
	delete(r.failure_recording, a)
	for st in r.steps {
		delete(st.action, a)
		delete(st.name, a)
		delete(st.error_code, a)
		delete(st.error_msg, a)
		delete(st.output, a)
		delete(st.artifact_path, a)
		delete(st.failure_screenshot, a)
		delete(st.failure_snapshot, a)
	}
	delete(r.steps, a)
	cdp.console_snapshot_destroy(r.console_tail, a)
	cdp.network_snapshot_destroy(r.network_errors, a)
	cdp.exception_snapshot_destroy(r.exceptions, a)
	r^ = {}
}

// B-P1-10: RFC 3986 origin/path resolution:
//   - Absolute URLs (`http://`, `https://`, `about:`, `data:`) pass through unchanged.
//   - Origin-relative `/login` against `http://host:5173/app/page` -> `http://host:5173/login`.
//   - Path-relative `sub` against `http://host:5173/app/page` -> `http://host:5173/app/sub`.
resolve_url :: proc(base_url, target: string, allocator: mem.Allocator) -> string {
	if strings.has_prefix(target, "http://") ||
	   strings.has_prefix(target, "https://") ||
	   strings.has_prefix(target, "about:") ||
	   strings.has_prefix(target, "data:") ||
	   strings.has_prefix(target, "ws://") ||
	   strings.has_prefix(target, "wss://") {
		c, _ := strings.clone(target, allocator)
		return c
	}
	if len(base_url) == 0 {
		c, _ := strings.clone(target, allocator)
		return c
	}

	// Extract origin (`scheme://authority`) when present.
	scheme_end := strings.index(base_url, "://")
	origin := base_url
	path_part := ""
	if scheme_end >= 0 {
		after_scheme := base_url[scheme_end + 3:]
		path_start := strings.index_byte(after_scheme, '/')
		if path_start >= 0 {
			origin = base_url[:scheme_end + 3 + path_start]
			path_part = after_scheme[path_start:]
		} else {
			origin = base_url
			path_part = ""
		}
	} else {
		origin = strings.trim_right(base_url, "/")
	}

	// Origin-relative `/path` resolves against scheme://authority!
	if len(target) > 0 && target[0] == '/' {
		c, _ := strings.concatenate({origin, target}, allocator)
		return c
	}

	// Strip query/fragment from base path_part before taking directory prefix.
	clean_path := path_part
	if q := strings.index_byte(clean_path, '?'); q >= 0 {
		clean_path = clean_path[:q]
	}
	if h := strings.index_byte(clean_path, '#'); h >= 0 {
		clean_path = clean_path[:h]
	}
	if len(clean_path) == 0 {
		c, _ := strings.concatenate({origin, "/", target}, allocator)
		return c
	}
	last_slash := strings.last_index_byte(clean_path, '/')
	dir_prefix := "/"
	if last_slash >= 0 {
		dir_prefix = clean_path[:last_slash + 1]
	}
	c, _ := strings.concatenate({origin, dir_prefix, target}, allocator)
	return c
}

@(private = "file")
parse_wait_until :: proc(s: string) -> driver.Wait_Until {
	switch s {
	case "domcontentloaded", "dcl":
		return .DOM_Content_Loaded
	case "networkidle":
		return .Network_Idle
	case "commit":
		return .Commit
	}
	return .Load
}

@(private = "file")
parse_selector_state :: proc(s: string) -> driver.Selector_Wait_State {
	switch s {
	case "attached":
		return .Attached
	case "hidden":
		return .Hidden
	case "detached":
		return .Detached
	}
	return .Visible
}

// B-P0-7: Hard errors that MUST NOT be flipped to `true` under `negate = true`
// and MUST NOT be treated as `Hidden == true`!
@(private = "file")
is_hard_expect_error :: proc "contextless" (err: driver.Driver_Error) -> bool {
	#partial switch err {
	case .Invalid_Locator,
	     .Ambiguous_Locator,
	     .Stale_Ref,
	     .CDP_Failed,
	     .Eval_Error,
	     .Alloc_Failed,
	     .Invalid_Argument,
	     .Path_Escape:
		return true
	}
	return false
}

check_expect_once :: proc(
	s: ^driver.Session,
	st: ^Step,
	allocator: mem.Allocator,
	ignore_console_errors: []string = nil,
	ignore_network_urls: []string = nil,
) -> (passed: bool, hard_err: driver.Driver_Error, detail: string, invertible: bool) {
	switch st.expect_kind {
	case .None:
		return false, .Invalid_Argument, fmt.aprintf("invalid expect kind", allocator = allocator), false

	case .Visible:
		es, err := driver.read_element_state(s, st.selector, "", allocator)
		vis := err == .None && es.connected && es.visible
		driver.element_state_destroy(&es)
		if is_hard_expect_error(err) {
			msg := clone_opt(s.last_error_detail, allocator)
			if len(msg) == 0 {
				msg = fmt.aprintf("locator %q failed: %s", st.selector, driver.driver_error_code(err), allocator = allocator)
			}
			return false, err, msg, false
		}
		if vis {
			return true, .None, "", true
		}
		return false, .None, fmt.aprintf("expected %q to be visible", st.selector, allocator = allocator), true

	case .Hidden:
		cnt, cerr := driver.locator_count(s, st.selector, allocator)
		defer driver.locator_count_result_destroy(&cnt)
		if is_hard_expect_error(cerr) {
			msg := clone_opt(s.last_error_detail, allocator)
			if len(msg) == 0 {
				msg = fmt.aprintf("locator %q failed: %s", st.selector, driver.driver_error_code(cerr), allocator = allocator)
			}
			return false, cerr, msg, false
		}
		if cerr == .None && cnt.count == 0 {
			return true, .None, "", true
		}
		if cerr == .None && cnt.count > 1 {
			if len(cnt.disambiguation) > 0 {
				driver.set_session_error(s, cnt.disambiguation)
				return false, .Ambiguous_Locator, clone_opt(cnt.disambiguation, allocator), false
			}
			if len(s.last_error_detail) > 0 {
				return false, .Ambiguous_Locator, clone_opt(s.last_error_detail, allocator), false
			}
			return false, .Ambiguous_Locator, fmt.aprintf("ambiguous locator %q matched %d elements", st.selector, cnt.count, allocator = allocator), false
		}
		es, err := driver.read_element_state(s, st.selector, "", allocator)
		vis := err == .None && es.connected && es.visible
		driver.element_state_destroy(&es)
		if is_hard_expect_error(err) {
			msg := clone_opt(s.last_error_detail, allocator)
			if len(msg) == 0 {
				msg = fmt.aprintf("locator %q failed: %s", st.selector, driver.driver_error_code(err), allocator = allocator)
			}
			return false, err, msg, false
		}
		if !vis {
			return true, .None, "", true
		}
		return false, .None, fmt.aprintf("expected %q to be hidden", st.selector, allocator = allocator), true

	case .Text, .Text_Contains:
		if len(st.selector) == 0 {
			body, err := driver.eval_string(
				s,
				"(document.body && (document.body.innerText || document.body.textContent)) || ''",
				allocator,
			)
			if err != .None {
				if is_hard_expect_error(err) {
					return false, err, fmt.aprintf("failed to read body text: %s", driver.driver_error_code(err), allocator = allocator), false
				}
				return false, .None, fmt.aprintf("failed to read body text", allocator = allocator), false
			}
			defer delete(body, allocator)
			ok := (body == st.text) if st.expect_kind == .Text else strings.contains(body, st.text)
			if ok {
				return true, .None, "", true
			}
			return false, .None, fmt.aprintf("expected body text %q", st.text, allocator = allocator), true
		}
		es, err := driver.read_element_state(s, st.selector, "", allocator)
		defer driver.element_state_destroy(&es)
		if err != .None {
			if is_hard_expect_error(err) {
				msg := clone_opt(s.last_error_detail, allocator)
				if len(msg) == 0 {
					msg = fmt.aprintf("locator %q failed: %s", st.selector, driver.driver_error_code(err), allocator = allocator)
				}
				return false, err, msg, false
			}
			return false, .None, fmt.aprintf("locator %q not found", st.selector, allocator = allocator), false
		}
		ok := (es.text == st.text) if st.expect_kind == .Text else strings.contains(es.text, st.text)
		if ok {
			return true, .None, "", true
		}
		return false, .None, fmt.aprintf("expected %q text %q, got %q", st.selector, st.text, es.text, allocator = allocator), true

	case .Value:
		es, err := driver.read_element_state(s, st.selector, "", allocator)
		defer driver.element_state_destroy(&es)
		if err != .None {
			if is_hard_expect_error(err) {
				return false, err, clone_opt(s.last_error_detail, allocator), false
			}
			return false, .None, fmt.aprintf("locator %q not found", st.selector, allocator = allocator), false
		}
		if es.value == st.value {
			return true, .None, "", true
		}
		return false, .None, fmt.aprintf("expected %q value %q, got %q", st.selector, st.value, es.value, allocator = allocator), true

	case .Checked, .Unchecked:
		es, err := driver.read_element_state(s, st.selector, "", allocator)
		defer driver.element_state_destroy(&es)
		if err != .None {
			if is_hard_expect_error(err) {
				return false, err, clone_opt(s.last_error_detail, allocator), false
			}
			return false, .None, fmt.aprintf("locator %q not found", st.selector, allocator = allocator), false
		}
		want := st.expect_kind == .Checked
		if es.checked == want {
			return true, .None, "", true
		}
		return false, .None, fmt.aprintf("expected %q checked=%v, got %v", st.selector, want, es.checked, allocator = allocator), true

	case .Enabled, .Disabled:
		es, err := driver.read_element_state(s, st.selector, "", allocator)
		defer driver.element_state_destroy(&es)
		if err != .None {
			if is_hard_expect_error(err) {
				return false, err, clone_opt(s.last_error_detail, allocator), false
			}
			return false, .None, fmt.aprintf("locator %q not found", st.selector, allocator = allocator), false
		}
		want := st.expect_kind == .Enabled
		if es.enabled == want {
			return true, .None, "", true
		}
		return false, .None, fmt.aprintf("expected %q enabled=%v, got %v", st.selector, want, es.enabled, allocator = allocator), true

	case .Count:
		cnt, cerr := driver.locator_count(s, st.selector, allocator)
		c := cnt.count
		driver.locator_count_result_destroy(&cnt)
		if cerr != .None {
			if is_hard_expect_error(cerr) {
				return false, cerr, clone_opt(s.last_error_detail, allocator), false
			}
			return false, .None, fmt.aprintf("locator %q count failed", st.selector, allocator = allocator), true
		}
		if c == st.count {
			return true, .None, "", true
		}
		return false, .None, fmt.aprintf("expected %q count=%d, got %d", st.selector, st.count, c, allocator = allocator), true

	case .Attr:
		es, err := driver.read_element_state(s, st.selector, st.attr, allocator)
		defer driver.element_state_destroy(&es)
		if err != .None {
			if is_hard_expect_error(err) {
				return false, err, clone_opt(s.last_error_detail, allocator), false
			}
			return false, .None, fmt.aprintf("locator %q not found", st.selector, allocator = allocator), false
		}
		if es.has_attr && (len(st.value) == 0 || es.attr == st.value) {
			return true, .None, "", true
		}
		return false, .None, fmt.aprintf("expected %q attr %s=%q, got %q (present=%v)", st.selector, st.attr, st.value, es.attr, es.has_attr, allocator = allocator), true

	case .URL, .URL_Contains:
		u, err := driver.current_url(s, allocator)
		if err != .None {
			if is_hard_expect_error(err) {
				return false, err, fmt.aprintf("failed to read URL: %s", driver.driver_error_code(err), allocator = allocator), false
			}
			return false, .None, fmt.aprintf("failed to read URL", allocator = allocator), false
		}
		defer delete(u, allocator)
		ok := (u == st.url) if st.expect_kind == .URL else strings.contains(u, st.url)
		if ok {
			return true, .None, "", true
		}
		return false, .None, fmt.aprintf("expected URL %q, got %q", st.url, u, allocator = allocator), true

	case .Title, .Title_Contains:
		title, err := driver.page_title(s, allocator)
		if err != .None {
			if is_hard_expect_error(err) {
				return false, err, fmt.aprintf("failed to read title: %s", driver.driver_error_code(err), allocator = allocator), false
			}
			return false, .None, fmt.aprintf("failed to read title", allocator = allocator), false
		}
		defer delete(title, allocator)
		want := st.text if len(st.text) > 0 else st.value
		ok := (title == want) if st.expect_kind == .Title else strings.contains(title, want)
		if ok {
			return true, .None, "", true
		}
		return false, .None, fmt.aprintf("expected title %q, got %q", want, title, allocator = allocator), true

	case .Eval_Truthy:
		// B-P0-5: Free wrapped expression string on EVERY poll iteration (zero heap leak!).
		wrapped := fmt.aprintf("Boolean(%s)", st.expr, allocator = allocator)
		defer delete(wrapped, allocator)
		val, err := driver.eval_string(s, wrapped, allocator)
		if err != .None {
			if is_hard_expect_error(err) {
				msg := clone_opt(s.last_error_detail, allocator)
				if len(msg) == 0 {
					msg = fmt.aprintf("eval(%s) failed: %s", st.expr, driver.driver_error_code(err), allocator = allocator)
				}
				return false, err, msg, false
			}
			return false, .None, fmt.aprintf("eval(%s) failed", st.expr, allocator = allocator), false
		}
		defer delete(val, allocator)
		if val == "true" {
			return true, .None, "", true
		}
		return false, .None, fmt.aprintf("expected eval(%s) to be truthy, got %q", st.expr, val, allocator = allocator), true

	case .Console_Clean:
		con, exs, nets := driver.collect_session_telemetry_since(s, nil, allocator)
		defer cdp.console_snapshot_destroy(con, allocator)
		defer cdp.exception_snapshot_destroy(exs, allocator)
		defer cdp.network_snapshot_destroy(nets, allocator)
		err_cnt := 0
		first_msg := ""
		for ex in exs {
			if matches_any_ignore_pattern(ex.text, ignore_console_errors) {
				continue
			}
			err_cnt += 1
			if len(first_msg) == 0 {
				first_msg = ex.text
			}
		}
		for ce in con {
			if ce.level == "error" {
				if is_console_entry_ignored(ce, ignore_console_errors, ignore_network_urls) {
					continue
				}
				err_cnt += 1
				if len(first_msg) == 0 {
					first_msg = ce.text
				}
			}
		}
		if err_cnt == 0 {
			return true, .None, "", true
		}
		return false, .None, fmt.aprintf("console not clean: %d error(s), first=%q", err_cnt, first_msg, allocator = allocator), true

	case .Network_Ok:
		con, exs, net_errs := driver.collect_session_telemetry_since(s, nil, allocator)
		defer cdp.console_snapshot_destroy(con, allocator)
		defer cdp.exception_snapshot_destroy(exs, allocator)
		defer cdp.network_snapshot_destroy(net_errs, allocator)
		bad_cnt := 0
		first_url := ""
		first_status: i64 = 0
		for ne in net_errs {
			if matches_any_ignore_pattern(ne.url, ignore_network_urls) {
				continue
			}
			bad_cnt += 1
			if len(first_url) == 0 {
				first_url = ne.url
				first_status = ne.status
			}
		}
		if bad_cnt == 0 {
			return true, .None, "", true
		}
		return false, .None, fmt.aprintf("network errors: %d failed/4xx+ request(s), first=%s (status=%d)", bad_cnt, first_url, first_status, allocator = allocator), true

	case .Style:
		val, err := driver.read_computed_style_prop(s, st.selector, st.prop, 5000, allocator)
		defer delete(val, allocator)
		if err != .None {
			if is_hard_expect_error(err) {
				msg := clone_opt(s.last_error_detail, allocator)
				if len(msg) == 0 {
					msg = fmt.aprintf("locator %q failed: %s", st.selector, driver.driver_error_code(err), allocator = allocator)
				}
				return false, err, msg, false
			}
			return false, .None, fmt.aprintf("locator %q not found", st.selector, allocator = allocator), false
		}
		ok := true
		if len(st.value) > 0 && val != st.value {
			ok = false
		}
		if len(st.contains) > 0 && !strings.contains(val, st.contains) {
			ok = false
		}
		if ok {
			return true, .None, "", true
		}
		if len(st.value) > 0 && len(st.contains) > 0 {
			return false, .None, fmt.aprintf(
				"expected %q style %s=%q (contains %q), got %q",
				st.selector,
				st.prop,
				st.value,
				st.contains,
				val,
				allocator = allocator,
			), true
		}
		if len(st.value) > 0 {
			return false, .None, fmt.aprintf("expected %q style %s=%q, got %q", st.selector, st.prop, st.value, val, allocator = allocator), true
		}
		return false, .None, fmt.aprintf("expected %q style %s to contain %q, got %q", st.selector, st.prop, st.contains, val, allocator = allocator), true

	case .No_Overflow:
		axis := st.axis if len(st.axis) > 0 else "x"
		ok, ov_detail, err := driver.check_no_overflow(s, st.selector, axis, 5000, allocator)
		if err != .None {
			delete(ov_detail, allocator)
			if is_hard_expect_error(err) {
				msg := clone_opt(s.last_error_detail, allocator)
				if len(msg) == 0 {
					msg = fmt.aprintf("locator %q failed: %s", st.selector, driver.driver_error_code(err), allocator = allocator)
				}
				return false, err, msg, false
			}
			return false, .None, fmt.aprintf("locator %q not found", st.selector, allocator = allocator), false
		}
		if ok {
			delete(ov_detail, allocator)
			return true, .None, "", true
		}
		return false, .None, ov_detail, true
	}
	return false, .None, "", true
}

exec_expect_auto_retry :: proc(
	s: ^driver.Session,
	st: ^Step,
	default_timeout_ms: int,
	allocator: mem.Allocator,
	ignore_console_errors: []string = nil,
	ignore_network_urls: []string = nil,
) -> (ok: bool, err_code: string, detail: string) {
	timeout := st.timeout_ms if st.timeout_ms > 0 else default_timeout_ms
	if timeout <= 0 {
		timeout = 5000
	}
	deadline := time.Tick{
		_nsec = time.tick_now()._nsec + i64(timeout) * i64(time.Millisecond),
	}
	last_detail := ""
	for {
		matched, hard_err, msg, invertible := check_expect_once(s, st, allocator, ignore_console_errors, ignore_network_urls)
		// B-P0-7: NEVER flip a hard error to `true` on `negate = true`!
		if hard_err != .None {
			delete(last_detail, allocator)
			if len(msg) == 0 {
				msg = fmt.aprintf("expect failed with %s", driver.driver_error_code(hard_err), allocator = allocator)
			}
			return false, driver.driver_error_code(hard_err), msg
		}
		// RT-3 P0-1: Only invert when the assertion evaluated a present target (never flip missing-element errors to PASS!).
		if st.negate && invertible {
			matched = !matched
		}
		if matched {
			delete(msg, allocator)
			delete(last_detail, allocator)
			return true, "", ""
		}
		delete(last_detail, allocator)
		last_detail = msg
		if len(last_detail) == 0 && st.negate {
			target_desc := st.selector
			if len(target_desc) == 0 {
				if len(st.url) > 0 {
					target_desc = st.url
				} else if len(st.expr) > 0 {
					target_desc = st.expr
				} else if len(st.text) > 0 {
					target_desc = st.text
				} else {
					target_desc = st.action_raw
				}
			}
			last_detail = fmt.aprintf("negated assertion remained true for %q", target_desc, allocator = allocator)
		}
		// Session console/network telemetry is append-only; non-negated Console_Clean/Network_Ok
		// cannot transition back from dirty to clean, so fail fast instead of spinning until timeout.
		fail_fast_monotonic := !st.negate && (st.expect_kind == .Console_Clean || st.expect_kind == .Network_Ok)
		if fail_fast_monotonic || time.tick_now()._nsec >= deadline._nsec {
			code := DIAG_X_EXPECT_FAILED
			if st.expect_kind == .Console_Clean {
				code = DIAG_X_CONSOLE_ERROR
			} else if st.expect_kind == .Network_Ok {
				code = DIAG_X_NETWORK_ERROR
			}
			return false, code, last_detail
		}
		time.sleep(50 * time.Millisecond)
	}
}

@(require_results)
format_download_result_json :: proc(dl: ^driver.Download_Result, allocator: mem.Allocator) -> string {
	w: cdp.JSON_Writer
	if cdp.jw_init(&w, 256, allocator) != .None {
		return ""
	}
	defer cdp.jw_destroy(&w)
	cdp.jw_begin_object(&w)
	cdp.jw_kv_string(&w, "guid", dl.guid)
	cdp.jw_kv_string(&w, "suggested_filename", dl.suggested_filename)
	cdp.jw_kv_string(&w, "saved_path", dl.saved_path)
	cdp.jw_kv_int(&w, "size_bytes", dl.size_bytes)
	cdp.jw_end_object(&w)
	out, _ := strings.clone(cdp.jw_string(&w), allocator)
	return out
}

@(require_results)
format_tab_info_json :: proc(tab: ^driver.Tab_Info, allocator: mem.Allocator) -> string {
	w: cdp.JSON_Writer
	if cdp.jw_init(&w, 192, allocator) != .None {
		return ""
	}
	defer cdp.jw_destroy(&w)
	cdp.jw_begin_object(&w)
	cdp.jw_kv_string(&w, "target_id", tab.target_id)
	cdp.jw_kv_string(&w, "url", tab.url)
	cdp.jw_kv_string(&w, "title", tab.title)
	cdp.jw_end_object(&w)
	out, _ := strings.clone(cdp.jw_string(&w), allocator)
	return out
}

@(private = "file")
exec_single_step :: proc(
	s: ^driver.Session,
	st: ^Step,
	base_url: string,
	run_dir: string,
	action_timeout_ms: int,
	navigation_timeout_ms: int,
	expect_timeout_ms: int,
	capture_failure_screenshot: bool,
	ignore_console_errors: []string,
	ignore_network_urls: []string,
	allocator: mem.Allocator,
) -> Step_Result {
	// B-P1-7: Clear stale error detail from any previous step before starting!
	driver.clear_session_error(s)

	t0 := time.tick_now()
	res := Step_Result{
		index  = st.index,
		action = clone_opt(step_kind_name(st.kind), allocator),
		name   = clone_opt(st.name, allocator),
	}
	default_for_kind := action_timeout_ms
	#partial switch st.kind {
	case .Goto, .Reload, .Back, .Forward:
		default_for_kind = navigation_timeout_ms
	case .Expect:
		default_for_kind = expect_timeout_ms
	}
	timeout := st.timeout_ms if st.timeout_ms > 0 else default_for_kind

	derr := driver.Driver_Error.None
	custom_code := ""
	custom_err := ""

	switch st.kind {
	case .Goto:
		full_url := resolve_url(base_url, st.url, allocator)
		defer delete(full_url, allocator)
		derr = driver.goto(s, full_url, parse_wait_until(st.wait_until), timeout)

	case .Reload:
		derr = driver.reload(s, parse_wait_until(st.wait_until), timeout)

	case .Back:
		derr = driver.back(s, timeout)

	case .Forward:
		derr = driver.forward(s, timeout)

	case .Viewport:
		if len(st.preset) > 0 {
			derr = driver.set_viewport_preset(s, st.preset)
		} else {
			derr = driver.set_viewport(s, st.width, st.height)
		}

	case .Media:
		derr = driver.set_media(s, st.color_scheme, st.reduced_motion)

	case .Click:
		derr = driver.click(s, st.selector, timeout)

	case .Dblclick:
		derr = driver.dblclick(s, st.selector, timeout)

	case .Hover:
		derr = driver.hover(s, st.selector, timeout)

	case .Drag:
		btn, _ := driver.parse_drag_button(st.button)
		dopts := driver.Drag_Options{
			button = btn,
			steps  = st.drag_steps,
		}
		if len(st.target) > 0 {
			derr = driver.drag_and_drop(s, st.selector, st.target, timeout, dopts)
		} else {
			derr = driver.drag_by_offset(s, st.selector, st.dx, st.dy, timeout, dopts)
		}

	case .Fill:
		val := st.value if len(st.value) > 0 else st.text
		derr = driver.fill(s, st.selector, val, timeout)

	case .Type:
		txt := st.text if len(st.text) > 0 else st.value
		derr = driver.type_text(s, st.selector, txt, st.delay_ms, timeout)

	case .Press:
		derr = driver.press(s, st.key, st.selector, timeout)

	case .Select:
		derr = driver.select_option(s, st.selector, st.value, timeout)

	case .Check:
		derr = driver.check(s, st.selector, timeout)

	case .Uncheck:
		derr = driver.uncheck(s, st.selector, timeout)

	case .Upload:
		derr = driver.upload(s, st.selector, st.files, timeout)

	case .Scroll:
		derr = driver.scroll(s, st.dx, st.dy, st.selector, timeout)

	case .Dialog:
		accept := st.accept if st.has_accept else true
		driver.dialog(s, accept, st.prompt_text, st.has_prompt_text)

	case .Wait:
		if st.state == "networkidle" {
			derr = driver.wait_for_network_idle(s, 500, timeout)
		} else if len(st.selector) > 0 {
			derr = driver.wait_for_selector(s, st.selector, parse_selector_state(st.state), timeout)
		} else if len(st.url) > 0 {
			derr = driver.wait_for_url(s, st.url, !st.exact, timeout)
		} else if len(st.text) > 0 {
			derr = driver.wait_for_text(s, st.text, timeout)
		} else if st.ms > 0 {
			clamped_ms := min(st.ms, MAX_WAIT_MS)
			time.sleep(time.Duration(clamped_ms) * time.Millisecond)
		}

	case .Wait_Download:
		dl, dl_err := driver.wait_download(s, st.filename_contains, i64(st.min_bytes), timeout, allocator)
		if dl_err != .None {
			derr = dl_err
		} else {
			res.output = format_download_result_json(&dl, allocator)
			res.artifact_path = clone_opt(dl.saved_path, allocator)
		}
		driver.download_result_destroy(&dl)

	case .Wait_Popup:
		tab, perr := driver.wait_popup(s, timeout, allocator)
		if perr != .None {
			derr = perr
		} else {
			res.output = format_tab_info_json(&tab, allocator)
		}
		driver.tab_info_destroy(&tab, allocator)

	case .Switch_Tab:
		derr = driver.switch_tab(
			s,
			driver.Switch_Tab_Options{
				index          = st.tab_index,
				has_index      = st.has_tab_index,
				url_contains   = st.url_contains,
				title_contains = st.title_contains,
				latest         = st.latest,
			},
		)

	case .Close_Tab:
		derr = driver.close_tab(s)

	case .Tabs:
		tabs_json, terr := driver.list_tabs_json(s, allocator)
		if terr != .None {
			derr = terr
		} else {
			res.output = tabs_json
		}

	case .Set_Cookie:
		cookie_url := ""
		if len(st.url) > 0 {
			cookie_url = resolve_url(base_url, st.url, allocator)
		}
		defer delete(cookie_url, allocator)
		derr = driver.set_cookie(
			s,
			driver.Cookie_Input{
				name        = st.name,
				value       = st.value,
				url         = cookie_url,
				domain      = st.domain,
				path        = st.cookie_path,
				same_site   = st.same_site,
				expires     = st.expires,
				http_only   = st.http_only,
				secure      = st.secure,
				has_expires = st.has_expires,
			},
		)

	case .Clear_Cookies:
		derr = driver.clear_cookies(s)

	case .Get_Cookies:
		urls_arr: [1]string
		urls_slice: []string
		owned_u := ""
		if len(st.url) > 0 {
			owned_u = resolve_url(base_url, st.url, allocator)
			urls_arr[0] = owned_u
			urls_slice = urls_arr[:]
		}
		defer delete(owned_u, allocator)
		cjson, cerr := driver.get_cookies(s, urls_slice, allocator)
		if cerr != .None {
			derr = cerr
		} else {
			res.output = cjson
		}

	case .Set_Storage:
		derr = driver.set_storage(s, st.storage_kind, st.key, st.value)

	case .Remove_Storage:
		derr = driver.remove_storage(s, st.storage_kind, st.key)

	case .Clear_Storage:
		derr = driver.clear_storage(s, st.storage_kind)

	case .Expect:
		ok, code, msg := exec_expect_auto_retry(s, st, timeout, allocator, ignore_console_errors, ignore_network_urls)
		if !ok {
			derr = .Timeout
			custom_code = code
			custom_err = msg
		}

	case .Mock:
		derr = driver.mock_add(
			s,
			driver.Mock_Rule{
				url_pattern  = st.url,
				method       = st.method,
				content_type = st.content_type,
				body         = st.body,
				body_json    = st.body_json,
				body_file    = st.body_file,
				fail_reason  = st.fail_reason,
				headers      = st.headers,
				status       = st.status if st.status > 0 else 200,
				delay_ms     = st.delay_ms,
				times        = st.times,
				passthrough  = st.passthrough,
			},
		)

	case .Unmock:
		derr = driver.mock_clear(s, st.url)

	case .Eval:
		out, eerr := driver.eval_json(s, st.expr, allocator, timeout)
		if eerr != .None {
			derr = eerr
		} else {
			res.output = out
		}

	case .Snapshot:
		snap, serr := driver.snapshot(
			s,
			driver.Snapshot_Options{
				interactive_only = st.interactive_only,
				scope            = st.scope,
				max_depth        = st.max_depth,
				max_bytes        = st.max_bytes,
			},
			allocator,
		)
		if serr != .None {
			derr = serr
		} else {
			res.output = snap
		}

	case .Screenshot:
		def_name := fmt.aprintf("step-%02d.png", st.index + 1, allocator = allocator)
		defer delete(def_name, allocator)
		out_path, perr := resolve_artifact_path(run_dir, st.out, def_name, allocator)
		if perr != .None {
			derr = .Path_Escape if perr == .Path_Escape else .IO_Error
			if perr == .Path_Escape {
				msg := fmt.aprintf("screenshot path %q escapes workspace root", st.out, allocator = allocator)
				driver.set_session_error(s, msg)
				delete(msg, allocator)
			}
		} else {
			mode := driver.Screenshot_Mode.Viewport
			if st.mode == "full_page" {
				mode = .Full_Page
			} else if st.mode == "selector" || len(st.selector) > 0 {
				mode = .Selector
			}
			fmt_k := driver.Screenshot_Format.JPEG if (st.format == "jpeg" || st.format == "jpg") else .PNG
			derr = driver.screenshot(
				s,
				out_path,
				driver.Screenshot_Options{
					mode     = mode,
					format   = fmt_k,
					selector = st.selector,
					quality  = st.quality,
				},
			)
			if derr == .None {
				res.artifact_path = out_path
			} else {
				delete(out_path, allocator)
			}
		}

	case .Record_Start:
		frames_dir, perr := resolve_artifact_path(run_dir, st.out, "frames", allocator)
		if perr != .None {
			derr = .Path_Escape if perr == .Path_Escape else .IO_Error
			if perr == .Path_Escape {
				msg := fmt.aprintf("record_start path %q escapes workspace root", st.out, allocator = allocator)
				driver.set_session_error(s, msg)
				delete(msg, allocator)
			}
		} else {
			derr = driver.record_start(s, frames_dir, driver.Screencast_Options{quality = st.quality})
			if derr == .None {
				res.artifact_path = frames_dir
			} else {
				delete(frames_dir, allocator)
			}
		}

	case .Record_Stop:
		mp4_path := ""
		if len(st.out) > 0 {
			p, perr := resolve_artifact_path(run_dir, st.out, "recording.mp4", allocator)
			if perr != .None {
				derr = .Path_Escape if perr == .Path_Escape else .IO_Error
				if perr == .Path_Escape {
					msg := fmt.aprintf("record_stop path %q escapes workspace root", st.out, allocator = allocator)
					driver.set_session_error(s, msg)
					delete(msg, allocator)
				}
				break
			}
			mp4_path = p
		} else {
			p, perr := resolve_artifact_path(run_dir, "", "recording.mp4", allocator)
			if perr == .None {
				mp4_path = p
			}
		}
		defer if len(mp4_path) > 0 {
			delete(mp4_path, allocator)
		}
		rec, rerr := driver.record_stop(s, mp4_path, allocator)
		if rerr != .None {
			derr = rerr
		} else {
			if rec.mp4_assembled && len(rec.mp4_path) > 0 {
				res.artifact_path = clone_opt(rec.mp4_path, allocator)
			} else {
				res.artifact_path = clone_opt(rec.ffconcat_path, allocator)
			}
			if len(rec.warning) > 0 {
				res.output = clone_opt(rec.warning, allocator)
			}
		}
		driver.recording_result_destroy(&rec)
	}

	res.duration_ms = f64(time.tick_since(t0)) / f64(time.Millisecond)
	if derr == .None {
		res.ok = true
	} else {
		res.ok = false
		// B-P0-11: Emit stable X94xx diagnostic codes everywhere (NEVER raw Odin enum names!).
		code := custom_code if len(custom_code) > 0 else driver.driver_error_code(derr)
		res.error_code = clone_opt(code, allocator)
		if len(custom_err) > 0 {
			res.error_msg = custom_err
		} else if len(s.last_error_detail) > 0 {
			res.error_msg = clone_opt(s.last_error_detail, allocator)
		} else {
			res.error_msg = fmt.aprintf("step %s failed (%s)", res.action, code, allocator = allocator)
		}

		// Automatic failure screenshot + A11y snapshot with 2000ms timeout cap (B-P1-7)!
		if len(run_dir) > 0 {
			saved_timeout := s.default_timeout_ms
			s.default_timeout_ms = 2000
			defer s.default_timeout_ms = saved_timeout

			if capture_failure_screenshot {
				f_png_name := fmt.aprintf("failure-step-%02d.png", st.index + 1, allocator = allocator)
				defer delete(f_png_name, allocator)
				if f_png, ferr := resolve_artifact_path(run_dir, "", f_png_name, allocator); ferr == .None {
					if driver.screenshot(s, f_png, driver.Screenshot_Options{timeout_ms = 2000}) == .None {
						res.failure_screenshot = f_png
					} else {
						delete(f_png, allocator)
					}
				}
			}

			if snap, serr := driver.snapshot(s, driver.Snapshot_Options{max_bytes = 3072, timeout_ms = 2000}, allocator); serr == .None {
				res.failure_snapshot = snap
				f_snap_name := fmt.aprintf("failure-step-%02d.snapshot.txt", st.index + 1, allocator = allocator)
				defer delete(f_snap_name, allocator)
				if f_snap_path, ferr := resolve_artifact_path(run_dir, "", f_snap_name, allocator); ferr == .None {
					_ = os.write_entire_file(f_snap_path, transmute([]u8)snap)
					delete(f_snap_path, allocator)
				}
			}
		}
	}
	return res
}

@(require_results)
run_scenario :: proc(
	sc: ^Scenario,
	opts: Run_Options,
	allocator: mem.Allocator,
) -> (Run_Result, Runner_Error) {
	if sc == nil || len(sc.steps) == 0 {
		return {}, .Validation_Error
	}

	t0 := time.tick_now()
	run_id, run_dir, aerr := create_run_dir(
		opts.workspace_root,
		opts.artifacts_root_override,
		opts.max_runs,
		allocator,
		opts.cache_dir,
	)
	if aerr != .None {
		return {}, aerr
	}

	br := opts.existing_browser
	owns_browser := false
	if br == nil && opts.existing_session == nil {
		launched, detail, berr := driver.browser_launch(opts.browser_opts, allocator)
		if berr != .None {
			// B-P1-10: Preserve browser_launch detail (including X9451 candidates!) on Run_Result.
			return Run_Result{
				scenario_name = clone_opt(sc.name, allocator),
				run_id        = run_id,
				run_dir       = run_dir,
				passed        = false,
				total_steps   = len(sc.steps),
				failed_step   = -1,
				duration_ms   = f64(time.tick_since(t0)) / f64(time.Millisecond),
				error_code    = clone_opt(driver.driver_error_code(berr), allocator),
				error_detail  = detail,
				allocator     = allocator,
			}, .Browser_Failed
		}
		delete(detail, allocator)
		br = launched
		owns_browser = true
	}
	defer if owns_browser {
		driver.browser_close(br)
	}

	def_action_to := opts.default_timeout_ms if opts.default_timeout_ms > 0 else (sc.timeout_ms if sc.timeout_ms > 0 else 10_000)
	def_nav_to := opts.navigation_timeout_ms if opts.navigation_timeout_ms > 0 else def_action_to
	def_expect_to := opts.expect_timeout_ms if opts.expect_timeout_ms > 0 else def_action_to

	sess := opts.existing_session
	owns_session := false
	if sess == nil {
		vw, vh := 1280, 720
		dpr := 1.0
		mob := false
		if len(sc.viewport) > 0 {
			if pw, ph, pdpr, pmob, pok := driver.parse_viewport_preset(sc.viewport); pok {
				vw = pw
				vh = ph
				dpr = pdpr
				mob = pmob
			}
		}

		created, serr := driver.session_create(
			br.cdp,
			driver.Session_Options{
				viewport_width      = vw,
				viewport_height     = vh,
				device_scale_factor = dpr,
				mobile              = mob,
				default_timeout_ms  = def_action_to,
				workspace_root      = opts.workspace_root,
				cache_dir           = opts.cache_dir,
				artifacts_dir       = run_dir,
				color_scheme        = sc.color_scheme,
				reduced_motion      = sc.reduced_motion,
				testid_attr         = opts.testid_attr,
			},
			allocator,
		)
		if serr != .None {
			return Run_Result{
				scenario_name = clone_opt(sc.name, allocator),
				run_id        = run_id,
				run_dir       = run_dir,
				passed        = false,
				total_steps   = len(sc.steps),
				failed_step   = -1,
				duration_ms   = f64(time.tick_since(t0)) / f64(time.Millisecond),
				error_code    = clone_opt(driver.driver_error_code(serr), allocator),
				error_detail  = fmt.aprintf("failed to create browser session (%s)", driver.driver_error_code(serr), allocator = allocator),
				allocator     = allocator,
			}, .Browser_Failed
		}
		sess = created
		owns_session = true
	} else {
		if len(sc.viewport) > 0 {
			_ = driver.set_viewport_preset(sess, sc.viewport)
		}
		if len(sc.color_scheme) > 0 || len(sc.reduced_motion) > 0 {
			_ = driver.set_media(sess, sc.color_scheme, sc.reduced_motion)
		}
	}
	defer if owns_session {
		driver.session_close(sess)
	}

	tel_baseline: driver.Tab_Telemetry_Baseline
	has_tel_baseline := false
	if !owns_session {
		tel_baseline = driver.capture_telemetry_baseline(sess, allocator)
		has_tel_baseline = true
	}
	defer if has_tel_baseline {
		driver.telemetry_baseline_destroy(&tel_baseline)
	}

	hooks := opts.step_hooks
	if hooks != nil && hooks.on_session_ready != nil {
		hooks.on_session_ready(sess, sc, hooks.user_data)
	}
	defer if hooks != nil && hooks.on_session_teardown != nil {
		hooks.on_session_teardown(sess, sc, hooks.user_data)
	}

	base_url := opts.base_url_override if len(opts.base_url_override) > 0 else sc.base_url
	derived_base_url := ""
	defer delete(derived_base_url, allocator)
	if len(base_url) == 0 && !owns_session {
		if cur_u, uerr := driver.current_url(sess, allocator); uerr == .None {
			if se := strings.index(cur_u, "://"); se > 0 {
				scheme := cur_u[:se]
				if scheme == "http" || scheme == "https" {
					after := cur_u[se + 3:]
					end_idx := strings.index_any(after, "/?#")
					auth := after if end_idx < 0 else after[:end_idx]
					if len(auth) > 0 {
						origin := cur_u if end_idx < 0 else cur_u[:se + 3 + end_idx]
						derived_base_url = clone_opt(origin, allocator)
						base_url = derived_base_url
					}
				}
			}
			delete(cur_u, allocator)
		}
	}
	step_results, sr_err := make([dynamic]Step_Result, 0, len(sc.steps), allocator)
	if sr_err != .None {
		delete(run_id, allocator)
		delete(run_dir, allocator)
		return {}, .Alloc_Failed
	}

	// Merge config-level + scenario-level ignore pattern lists (borrowed views, zero string clones).
	eff_ignore_console, _ := make([dynamic]string, 0, len(opts.ignore_console_errors) + len(sc.ignore_console_errors), allocator)
	defer delete(eff_ignore_console)
	for p in opts.ignore_console_errors { _, _ = append(&eff_ignore_console, p) }
	for p in sc.ignore_console_errors { _, _ = append(&eff_ignore_console, p) }

	eff_ignore_network, _ := make([dynamic]string, 0, len(opts.ignore_network_urls) + len(sc.ignore_network_urls), allocator)
	defer delete(eff_ignore_network)
	for p in opts.ignore_network_urls { _, _ = append(&eff_ignore_network, p) }
	for p in sc.ignore_network_urls { _, _ = append(&eff_ignore_network, p) }

	passed := true
	passed_steps := 0
	failed_step := -1

	step_loop: for &st, st_idx in sc.steps {
		if hooks != nil {
			if sync.atomic_load_explicit(&hooks.suppress_expects, .Acquire) && st.kind == .Expect {
				passed_steps += 1
				continue
			}
			if hooks.before_step != nil {
				act := hooks.before_step(sess, sc, &st, st_idx, hooks.user_data)
				switch act {
				case .Continue:
				case .Skip:
					passed_steps += 1
					continue
				case .Abort:
					break step_loop
				}
			}
		}
		sr := exec_single_step(
			sess,
			&st,
			base_url,
			run_dir,
			def_action_to,
			def_nav_to,
			def_expect_to,
			!opts.disable_screenshot_on_failure,
			eff_ignore_console[:],
			eff_ignore_network[:],
			allocator,
		)
		_, _ = append(&step_results, sr)
		if hooks != nil && hooks.after_step != nil {
			if !hooks.after_step(sess, sc, &st, st_idx, &step_results[len(step_results) - 1], hooks.user_data) {
				if !sr.ok {
					passed = false
					failed_step = st.index
				}
				break
			}
		}
		if sr.ok {
			passed_steps += 1
		} else {
			passed = false
			failed_step = st.index
			break
		}
	}

	// Wait (bounded) for any pending delayed mocks (e.g. passthrough reorder mocks) to flush
	// before collecting final console/exception/network telemetry!
	if driver.mock_wait_delayed_flush(sess, 2000) {
		time.sleep(150 * time.Millisecond)
		if settle_v, serr := driver.eval_string(sess, "'settle'", allocator, 1500); serr == .None {
			delete(settle_v, allocator)
		}
	}

	// P1-4: Aggregate console, exception, and failed/4xx+ network telemetry across ALL tabs
	// (including Tab 0, popups, and closed tabs archived before removal), applying ignore filters!
	base_ptr := &tel_baseline if has_tel_baseline else nil
	all_console, raw_exceptions, raw_net_errs := driver.collect_session_telemetry_since(sess, base_ptr, allocator)

	exceptions: []cdp.Exception_Entry
	if len(eff_ignore_console) > 0 && len(raw_exceptions) > 0 {
		filt_exc, _ := make([dynamic]cdp.Exception_Entry, 0, len(raw_exceptions), allocator)
		defer delete(filt_exc)
		for ex in raw_exceptions {
			if matches_any_ignore_pattern(ex.text, eff_ignore_console[:]) {
				continue
			}
			_, _ = append(&filt_exc, cdp.Exception_Entry{
				text   = clone_opt(ex.text, allocator),
				url    = clone_opt(ex.url, allocator),
				line   = ex.line,
				column = ex.column,
				seq    = ex.seq,
			})
		}
		cdp.exception_snapshot_destroy(raw_exceptions, allocator)
		if len(filt_exc) > 0 {
			exact_exc, _ := make([]cdp.Exception_Entry, len(filt_exc), allocator)
			copy(exact_exc, filt_exc[:])
			exceptions = exact_exc
		}
	} else {
		exceptions = raw_exceptions
	}

	net_errs: []cdp.Network_Entry
	if len(eff_ignore_network) > 0 && len(raw_net_errs) > 0 {
		filt_net, _ := make([dynamic]cdp.Network_Entry, 0, len(raw_net_errs), allocator)
		defer delete(filt_net)
		for ne in raw_net_errs {
			if matches_any_ignore_pattern(ne.url, eff_ignore_network[:]) {
				continue
			}
			_, _ = append(&filt_net, cdp.Network_Entry{
				request_id = clone_opt(ne.request_id, allocator),
				url        = clone_opt(ne.url, allocator),
				method     = clone_opt(ne.method, allocator),
				status     = ne.status,
				error_text = clone_opt(ne.error_text, allocator),
				failed     = ne.failed,
				seq        = ne.seq,
			})
		}
		cdp.network_snapshot_destroy(raw_net_errs, allocator)
		if len(filt_net) > 0 {
			exact_net, _ := make([]cdp.Network_Entry, len(filt_net), allocator)
			copy(exact_net, filt_net[:])
			net_errs = exact_net
		}
	} else {
		net_errs = raw_net_errs
	}

	console_err_count := 0
	first_console_err := ""
	for ce in all_console {
		if ce.level == "error" {
			if is_console_entry_ignored(ce, eff_ignore_console[:], eff_ignore_network[:]) {
				continue
			}
			console_err_count += 1
			if len(first_console_err) == 0 {
				first_console_err = ce.text
			}
		}
	}
	// Keep tail of up to 20 console entries on Run_Result.
	tail_start := max(0, len(all_console) - 20)
	tail_len := len(all_console) - tail_start
	console_tail, _ := make([]cdp.Console_Entry, tail_len, allocator)
	for i in 0 ..< tail_len {
		src := all_console[tail_start + i]
		console_tail[i] = cdp.Console_Entry{
			level        = clone_opt(src.level, allocator),
			text         = clone_opt(src.text, allocator),
			source       = clone_opt(src.source, allocator),
			url          = clone_opt(src.url, allocator),
			timestamp_ms = src.timestamp_ms,
		}
	}

	if len(exceptions) > 0 && len(first_console_err) == 0 {
		first_console_err = exceptions[0].text
	}

	// B-P0-12: Enforce `fail_on_console_error` and `fail_on_network_error`!
	run_err_code := ""
	run_err_detail := ""
	fail_console := sc.fail_on_console_error || opts.fail_on_console_error
	fail_net := sc.fail_on_network_error || opts.fail_on_network_error
	if passed && fail_console && (console_err_count > 0 || len(exceptions) > 0) {
		passed = false
		run_err_code = clone_opt(DIAG_X_CONSOLE_ERROR, allocator)
		run_err_detail = fmt.aprintf(
			"fail_on_console_error: %d console error(s), %d exception(s); first=%q",
			console_err_count,
			len(exceptions),
			first_console_err,
			allocator = allocator,
		)
	} else if passed && fail_net && len(net_errs) > 0 {
		passed = false
		run_err_code = clone_opt(DIAG_X_NETWORK_ERROR, allocator)
		run_err_detail = fmt.aprintf(
			"fail_on_network_error: %d failed/4xx+ request(s); first=%s (status=%d)",
			len(net_errs),
			net_errs[0].url,
			net_errs[0].status,
			allocator = allocator,
		)
	}
	cdp.console_snapshot_destroy(all_console, allocator)

	// Capture failure PNG + A11y snapshot (bounded 2000ms timeout) when post-step X9475/X9476
	// failed the scenario and no step-level failure artifacts were captured!
	failure_screenshot := ""
	failure_snapshot := ""
	if !passed && failed_step < 0 && len(run_dir) > 0 {
		saved_timeout := sess.default_timeout_ms
		sess.default_timeout_ms = 2000
		defer sess.default_timeout_ms = saved_timeout

		if !opts.disable_screenshot_on_failure {
			f_png_name := "failure-console.png" if run_err_code == DIAG_X_CONSOLE_ERROR else "failure-network.png"
			if f_png, ferr := resolve_artifact_path(run_dir, "", f_png_name, allocator); ferr == .None {
				if driver.screenshot(sess, f_png, driver.Screenshot_Options{timeout_ms = 2000}) == .None {
					failure_screenshot = f_png
				} else {
					delete(f_png, allocator)
				}
			}
		}

		if snap, snap_err := driver.snapshot(sess, driver.Snapshot_Options{max_bytes = 3072, timeout_ms = 2000}, allocator); snap_err == .None {
			failure_snapshot = snap
			f_snap_name := "failure-console.snapshot.txt" if run_err_code == DIAG_X_CONSOLE_ERROR else "failure-network.snapshot.txt"
			if f_snap_path, ferr := resolve_artifact_path(run_dir, "", f_snap_name, allocator); ferr == .None {
				_ = os.write_entire_file(f_snap_path, transmute([]u8)snap)
				delete(f_snap_path, allocator)
			}
		}
	}

	// B-P1-7: If a screencast is still active on failure, finalize it to `failure-recording.mp4`!
	failure_recording := ""
	if !passed && sess.screencast != nil && len(run_dir) > 0 {
		if mp4_path, perr := resolve_artifact_path(run_dir, "", "failure-recording.mp4", allocator); perr == .None {
			rec, rerr := driver.record_stop(sess, mp4_path, allocator)
			if rerr == .None {
				if rec.mp4_assembled && len(rec.mp4_path) > 0 {
					failure_recording = clone_opt(rec.mp4_path, allocator)
				} else if len(rec.ffconcat_path) > 0 {
					failure_recording = clone_opt(rec.ffconcat_path, allocator)
				}
			}
			driver.recording_result_destroy(&rec)
			delete(mp4_path, allocator)
		}
	}

	return Run_Result{
		scenario_name      = clone_opt(sc.name, allocator),
		run_id             = run_id,
		run_dir            = run_dir,
		passed             = passed,
		total_steps        = len(sc.steps),
		passed_steps       = passed_steps,
		failed_step        = failed_step,
		duration_ms        = f64(time.tick_since(t0)) / f64(time.Millisecond),
		error_code         = run_err_code,
		error_detail       = run_err_detail,
		failure_screenshot = failure_screenshot,
		failure_snapshot   = failure_snapshot,
		failure_recording  = failure_recording,
		steps              = step_results[:],
		console_tail       = console_tail,
		network_errors     = net_errs,
		exceptions         = exceptions,
		allocator          = allocator,
	}, .None if passed else .Step_Failed
}

// Execute a single parsed E2E step against an active browser session.
// Thin public wrapper over `exec_single_step` for downstream profiling and tooling packages.
@(require_results)
exec_step :: proc(
	s: ^driver.Session,
	st: ^Step,
	base_url: string,
	run_dir: string,
	action_timeout_ms: int,
	navigation_timeout_ms: int,
	expect_timeout_ms: int,
	capture_failure_screenshot: bool,
	ignore_console_errors: []string,
	ignore_network_urls: []string,
	allocator: mem.Allocator,
) -> Step_Result {
	return exec_single_step(
		s,
		st,
		base_url,
		run_dir,
		action_timeout_ms,
		navigation_timeout_ms,
		expect_timeout_ms,
		capture_failure_screenshot,
		ignore_console_errors,
		ignore_network_urls,
		allocator,
	)
}
