#+vet explicit-allocators
package browser_runner

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:time"
import cdp "mimir_browser:cdp"
import driver "mimir_browser:driver"
import bproc "mimir_browser:proc"

Run_Options :: struct {
	workspace_root:          string,
	artifacts_root_override: string,
	base_url_override:       string,
	browser_opts:            bproc.Chrome_Options,
	existing_browser:        ^driver.Browser,
	default_timeout_ms:      int,
	max_runs:                int,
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
	scenario_name:  string,
	run_id:         string,
	run_dir:        string,
	passed:         bool,
	total_steps:    int,
	passed_steps:   int,
	failed_step:    int, // -1 if none
	duration_ms:    f64,
	steps:          []Step_Result,
	console_tail:   []cdp.Console_Entry,
	network_errors: []cdp.Network_Entry,
	exceptions:     []cdp.Exception_Entry,
	allocator:      mem.Allocator,
}

run_result_destroy :: proc(r: ^Run_Result) {
	if r == nil || r.allocator.procedure == nil {
		return
	}
	a := r.allocator
	delete(r.scenario_name, a)
	delete(r.run_id, a)
	delete(r.run_dir, a)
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

@(private = "file")
resolve_url :: proc(base_url, target: string, allocator: mem.Allocator) -> string {
	if strings.has_prefix(target, "http://") ||
	   strings.has_prefix(target, "https://") ||
	   strings.has_prefix(target, "about:") ||
	   strings.has_prefix(target, "data:") {
		c, _ := strings.clone(target, allocator)
		return c
	}
	if len(base_url) == 0 {
		c, _ := strings.clone(target, allocator)
		return c
	}
	b := strings.trim_right(base_url, "/")
	if len(target) > 0 && target[0] == '/' {
		c, _ := strings.concatenate({b, target}, allocator)
		return c
	}
	c, _ := strings.concatenate({b, "/", target}, allocator)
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

@(private = "file")
check_expect_once :: proc(
	s: ^driver.Session,
	st: ^Step,
	allocator: mem.Allocator,
) -> (passed: bool, detail: string) {
	switch st.expect_kind {
	case .None:
		return false, fmt.aprintf("invalid expect kind", allocator = allocator)

	case .Visible:
		es, err := driver.read_element_state(s, st.selector, "", allocator)
		vis := err == .None && es.connected && es.visible
		driver.element_state_destroy(&es)
		if vis {
			return true, ""
		}
		return false, fmt.aprintf("expected %q to be visible (err=%v)", st.selector, err, allocator = allocator)

	case .Hidden:
		cnt, cerr := driver.locator_count(s, st.selector, allocator)
		c := cnt.count
		driver.locator_count_result_destroy(&cnt)
		if cerr == .None && c == 0 {
			return true, ""
		}
		es, err := driver.read_element_state(s, st.selector, "", allocator)
		vis := err == .None && es.connected && es.visible
		driver.element_state_destroy(&es)
		if !vis {
			return true, ""
		}
		return false, fmt.aprintf("expected %q to be hidden", st.selector, allocator = allocator)

	case .Text, .Text_Contains:
		if len(st.selector) == 0 {
			body, err := driver.eval_string(
				s,
				"(document.body && (document.body.innerText || document.body.textContent)) || ''",
				allocator,
			)
			if err != .None {
				return false, fmt.aprintf("failed to read body text: %v", err, allocator = allocator)
			}
			defer delete(body, allocator)
			ok := (body == st.text) if st.expect_kind == .Text else strings.contains(body, st.text)
			if ok {
				return true, ""
			}
			return false, fmt.aprintf("expected body text %q", st.text, allocator = allocator)
		}
		es, err := driver.read_element_state(s, st.selector, "", allocator)
		defer driver.element_state_destroy(&es)
		if err != .None {
			return false, fmt.aprintf("locator %q not ready: %v", st.selector, err, allocator = allocator)
		}
		ok := (es.text == st.text) if st.expect_kind == .Text else strings.contains(es.text, st.text)
		if ok {
			return true, ""
		}
		return false, fmt.aprintf("expected %q text %q, got %q", st.selector, st.text, es.text, allocator = allocator)

	case .Value:
		es, err := driver.read_element_state(s, st.selector, "", allocator)
		defer driver.element_state_destroy(&es)
		if err != .None {
			return false, fmt.aprintf("locator %q not ready: %v", st.selector, err, allocator = allocator)
		}
		if es.value == st.value {
			return true, ""
		}
		return false, fmt.aprintf("expected %q value %q, got %q", st.selector, st.value, es.value, allocator = allocator)

	case .Checked, .Unchecked:
		es, err := driver.read_element_state(s, st.selector, "", allocator)
		defer driver.element_state_destroy(&es)
		if err != .None {
			return false, fmt.aprintf("locator %q not ready: %v", st.selector, err, allocator = allocator)
		}
		want := st.expect_kind == .Checked
		if es.checked == want {
			return true, ""
		}
		return false, fmt.aprintf("expected %q checked=%v, got %v", st.selector, want, es.checked, allocator = allocator)

	case .Enabled, .Disabled:
		es, err := driver.read_element_state(s, st.selector, "", allocator)
		defer driver.element_state_destroy(&es)
		if err != .None {
			return false, fmt.aprintf("locator %q not ready: %v", st.selector, err, allocator = allocator)
		}
		want := st.expect_kind == .Enabled
		if es.enabled == want {
			return true, ""
		}
		return false, fmt.aprintf("expected %q enabled=%v, got %v", st.selector, want, es.enabled, allocator = allocator)

	case .Count:
		cnt, cerr := driver.locator_count(s, st.selector, allocator)
		c := cnt.count
		driver.locator_count_result_destroy(&cnt)
		if cerr != .None {
			return false, fmt.aprintf("locator %q count error: %v", st.selector, cerr, allocator = allocator)
		}
		if c == st.count {
			return true, ""
		}
		return false, fmt.aprintf("expected %q count=%d, got %d", st.selector, st.count, c, allocator = allocator)

	case .Attr:
		es, err := driver.read_element_state(s, st.selector, st.attr, allocator)
		defer driver.element_state_destroy(&es)
		if err != .None {
			return false, fmt.aprintf("locator %q not ready: %v", st.selector, err, allocator = allocator)
		}
		if es.has_attr && (len(st.value) == 0 || es.attr == st.value) {
			return true, ""
		}
		return false, fmt.aprintf("expected %q attr %s=%q, got %q (present=%v)", st.selector, st.attr, st.value, es.attr, es.has_attr, allocator = allocator)

	case .URL, .URL_Contains:
		u, err := driver.current_url(s, allocator)
		if err != .None {
			return false, fmt.aprintf("failed to read URL: %v", err, allocator = allocator)
		}
		defer delete(u, allocator)
		ok := (u == st.url) if st.expect_kind == .URL else strings.contains(u, st.url)
		if ok {
			return true, ""
		}
		return false, fmt.aprintf("expected URL %q, got %q", st.url, u, allocator = allocator)

	case .Title, .Title_Contains:
		title, err := driver.page_title(s, allocator)
		if err != .None {
			return false, fmt.aprintf("failed to read title: %v", err, allocator = allocator)
		}
		defer delete(title, allocator)
		want := st.text if len(st.text) > 0 else st.value
		ok := (title == want) if st.expect_kind == .Title else strings.contains(title, want)
		if ok {
			return true, ""
		}
		return false, fmt.aprintf("expected title %q, got %q", want, title, allocator = allocator)

	case .Eval_Truthy:
		val, err := driver.eval_string(s, fmt.aprintf("Boolean(%s)", st.expr, allocator = allocator), allocator)
		if err != .None {
			return false, fmt.aprintf("eval failed: %v", err, allocator = allocator)
		}
		defer delete(val, allocator)
		if val == "true" {
			return true, ""
		}
		return false, fmt.aprintf("expected eval(%s) to be truthy, got %q", st.expr, val, allocator = allocator)
	}
	return false, ""
}

@(private = "file")
exec_expect_auto_retry :: proc(
	s: ^driver.Session,
	st: ^Step,
	default_timeout_ms: int,
	allocator: mem.Allocator,
) -> (ok: bool, detail: string) {
	timeout := st.timeout_ms if st.timeout_ms > 0 else default_timeout_ms
	if timeout <= 0 {
		timeout = 5000
	}
	deadline := time.Tick{
		_nsec = time.tick_now()._nsec + i64(timeout) * i64(time.Millisecond),
	}
	last_detail := ""
	for {
		matched, msg := check_expect_once(s, st, allocator)
		if st.negate {
			matched = !matched
		}
		if matched {
			delete(msg, allocator)
			delete(last_detail, allocator)
			return true, ""
		}
		delete(last_detail, allocator)
		last_detail = msg
		if len(last_detail) == 0 && st.negate {
			last_detail = fmt.aprintf("negated assertion remained true for %q", st.selector, allocator = allocator)
		}
		if time.tick_now()._nsec >= deadline._nsec {
			return false, last_detail
		}
		time.sleep(50 * time.Millisecond)
	}
}

@(private = "file")
exec_single_step :: proc(
	s: ^driver.Session,
	st: ^Step,
	base_url: string,
	run_dir: string,
	default_timeout_ms: int,
	allocator: mem.Allocator,
) -> Step_Result {
	t0 := time.tick_now()
	res := Step_Result{
		index  = st.index,
		action = clone_opt(step_kind_name(st.kind), allocator),
		name   = clone_opt(st.name, allocator),
	}
	timeout := st.timeout_ms if st.timeout_ms > 0 else default_timeout_ms

	derr := driver.Driver_Error.None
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
		driver.dialog(s, accept, st.prompt_text)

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
			time.sleep(time.Duration(st.ms) * time.Millisecond)
		}

	case .Expect:
		ok, msg := exec_expect_auto_retry(s, st, timeout, allocator)
		if !ok {
			derr = .Timeout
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
		}
		driver.recording_result_destroy(&rec)
	}

	res.duration_ms = f64(time.tick_since(t0)) / f64(time.Millisecond)
	if derr == .None {
		res.ok = true
	} else {
		res.ok = false
		res.error_code = fmt.aprintf("%v", derr, allocator = allocator)
		if len(custom_err) > 0 {
			res.error_msg = custom_err
		} else if len(s.last_error_detail) > 0 {
			res.error_msg = clone_opt(s.last_error_detail, allocator)
		} else {
			res.error_msg = fmt.aprintf("step %s failed: %v", res.action, derr, allocator = allocator)
		}

		// Automatic failure screenshot + A11y snapshot!
		if len(run_dir) > 0 {
			f_png_name := fmt.aprintf("failure-step-%02d.png", st.index + 1, allocator = allocator)
			defer delete(f_png_name, allocator)
			if f_png, ferr := resolve_artifact_path(run_dir, "", f_png_name, allocator); ferr == .None {
				if driver.screenshot(s, f_png) == .None {
					res.failure_screenshot = f_png
				} else {
					delete(f_png, allocator)
				}
			}

			if snap, serr := driver.snapshot(s, driver.Snapshot_Options{max_bytes = 3072}, allocator); serr == .None {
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
	)
	if aerr != .None {
		return {}, aerr
	}

	br := opts.existing_browser
	owns_browser := false
	if br == nil {
		launched, detail, berr := driver.browser_launch(opts.browser_opts, allocator)
		delete(detail, allocator)
		if berr != .None {
			delete(run_id, allocator)
			delete(run_dir, allocator)
			return {}, .Browser_Failed
		}
		br = launched
		owns_browser = true
	}
	defer if owns_browser {
		driver.browser_close(br)
	}

	def_to := opts.default_timeout_ms if opts.default_timeout_ms > 0 else (sc.timeout_ms if sc.timeout_ms > 0 else 10_000)
	vw, vh := 1280, 720
	if len(sc.viewport) > 0 {
		if pw, ph, _, _, pok := driver.parse_viewport_preset(sc.viewport); pok {
			vw = pw
			vh = ph
		}
	}

	sess, serr := driver.session_create(
		br.cdp,
		driver.Session_Options{
			viewport_width     = vw,
			viewport_height    = vh,
			default_timeout_ms = def_to,
			workspace_root     = opts.workspace_root,
			artifacts_dir      = run_dir,
			color_scheme       = sc.color_scheme,
			reduced_motion     = sc.reduced_motion,
		},
		allocator,
	)
	if serr != .None {
		delete(run_id, allocator)
		delete(run_dir, allocator)
		return {}, .Browser_Failed
	}
	defer driver.session_close(sess)

	base_url := opts.base_url_override if len(opts.base_url_override) > 0 else sc.base_url
	step_results, sr_err := make([dynamic]Step_Result, 0, len(sc.steps), allocator)
	if sr_err != .None {
		delete(run_id, allocator)
		delete(run_dir, allocator)
		return {}, .Alloc_Failed
	}

	passed := true
	passed_steps := 0
	failed_step := -1

	for &st in sc.steps {
		sr := exec_single_step(sess, &st, base_url, run_dir, def_to, allocator)
		_, _ = append(&step_results, sr)
		if sr.ok {
			passed_steps += 1
		} else {
			passed = false
			failed_step = st.index
			break
		}
	}

	// Capture console & network error tails (always captured on failure; concise tail on pass).
	console_tail := cdp.session_console_snapshot(br.cdp, sess.session_id, 20, allocator)
	exceptions := cdp.session_exception_snapshot(br.cdp, sess.session_id, 10, allocator)
	all_net := cdp.session_network_snapshot(br.cdp, sess.session_id, 64, allocator)
	net_errs_dyn, _ := make([dynamic]cdp.Network_Entry, 0, 16, allocator)
	for ne in all_net {
		if ne.failed || ne.status >= 400 {
			_, _ = append(&net_errs_dyn, cdp.Network_Entry{
				request_id    = clone_opt(ne.request_id, allocator),
				method        = clone_opt(ne.method, allocator),
				url           = clone_opt(ne.url, allocator),
				resource_type = clone_opt(ne.resource_type, allocator),
				error_text    = clone_opt(ne.error_text, allocator),
				status        = ne.status,
				failed        = ne.failed,
			})
		}
	}
	cdp.network_snapshot_destroy(all_net, allocator)

	return Run_Result{
		scenario_name  = clone_opt(sc.name, allocator),
		run_id         = run_id,
		run_dir        = run_dir,
		passed         = passed,
		total_steps    = len(sc.steps),
		passed_steps   = passed_steps,
		failed_step    = failed_step,
		duration_ms    = f64(time.tick_since(t0)) / f64(time.Millisecond),
		steps          = step_results[:],
		console_tail   = console_tail,
		network_errors = net_errs_dyn[:],
		exceptions     = exceptions,
		allocator      = allocator,
	}, .None if passed else .Step_Failed
}
