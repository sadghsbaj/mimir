#+vet explicit-allocators
package browser_chaos

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:time"
import "mimir:arena"
import json "../../json"
import cdp "mimir_browser:cdp"
import driver "mimir_browser:driver"
import runner "mimir_browser:runner"

@(private = "file")
Edge_Payload :: struct {
	name:  string,
	value: string,
}

@(private = "file")
build_edge_payloads :: proc(allocator: mem.Allocator) -> ([4]Edge_Payload, string) {
	b := strings.builder_make(0, 2024, allocator)
	defer strings.builder_destroy(&b)
	strings.write_string(&b, "https://example.com/")
	for _ in 0 ..< 2000 {
		strings.write_byte(&b, 'a')
	}
	long_url, _ := strings.clone(strings.to_string(b), allocator)
	payloads := [4]Edge_Payload{
		{name = "xss", value = `"><img src=x onerror="window.__mimirXss=true">`},
		{name = "long_url", value = long_url},
		{name = "whitespace", value = "   \t\n  "},
		{name = "unicode_rtl", value = "🔥👨‍👩‍👧‍👦 \u202eRTL_TEST\u202c 日本語 O'Reilly"},
	}
	return payloads, long_url
}

@(private = "file")
JS_CHECK_CLICK_ELIGIBLE :: `function(ignoreSels) {
	const el = this;
	if (!el || !el.tagName) return false;
	if (el.closest('[data-chaos-no-dblclick]')) return false;
	if (Array.isArray(ignoreSels)) {
		for (let i = 0; i < ignoreSels.length; i++) {
			const sel = ignoreSels[i];
			if (!sel) continue;
			try { if (el.closest(sel)) return false; } catch (_) {}
		}
	}
	const tag = el.tagName.toLowerCase();
	if (tag === 'summary' || tag === 'label') return false;
	const role = (el.getAttribute('role') || '').toLowerCase();
	if (role === 'checkbox' || role === 'radio' || role === 'switch' || role === 'tab') return false;
	if (el.hasAttribute('aria-pressed') || el.hasAttribute('aria-expanded') || el.hasAttribute('aria-haspopup')) return false;
	if (tag === 'input') {
		const t = (el.getAttribute('type') || 'text').toLowerCase();
		return t === 'submit' || t === 'button' || t === 'image';
	}
	if (tag === 'button' || role === 'button') return true;
	if (tag === 'a' && el.hasAttribute('href')) return true;
	return false;
}`

// Single Runtime.callFunctionOn check for double-click eligibility.
@(private = "file", require_results)
is_click_target_eligible :: proc(
	s: ^driver.Session,
	selector: string,
	ignore_selectors: []string,
	allocator: mem.Allocator,
) -> bool {
	if s == nil || s.cdp == nil || len(selector) == 0 {
		return false
	}
	resolved, rerr := driver.resolve_locator_target(s, selector, allocator)
	if rerr != .None {
		driver.resolved_target_object_destroy(&resolved)
		return false
	}
	defer {
		driver.release_step_objects_on(s, resolved.owner_session_id)
		driver.resolved_target_object_destroy(&resolved)
	}

	w: cdp.JSON_Writer
	if cdp.jw_init(&w, 512, allocator) != .None {
		return false
	}
	defer cdp.jw_destroy(&w)

	cdp.jw_begin_object(&w)
	cdp.jw_kv_string(&w, "objectId", resolved.object_id)
	cdp.jw_kv_string(&w, "functionDeclaration", JS_CHECK_CLICK_ELIGIBLE)
	cdp.jw_key(&w, "arguments")
	cdp.jw_begin_array(&w)
	cdp.jw_begin_object(&w)
	cdp.jw_key(&w, "value")
	cdp.jw_begin_array(&w)
	for ig in ignore_selectors {
		cdp.jw_string_val(&w, ig)
	}
	cdp.jw_end_array(&w)
	cdp.jw_end_object(&w)
	cdp.jw_end_array(&w)
	cdp.jw_kv_bool(&w, "returnByValue", true)
	cdp.jw_end_object(&w)

	res, cerr := cdp.call(s.cdp, resolved.owner_session_id, "Runtime.callFunctionOn", cdp.jw_string(&w), 2000, allocator)
	defer cdp.call_result_destroy(&res)
	if cerr != .None || !res.ok {
		return false
	}

	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 256 * mem.Kilobyte}) != nil {
		return false
	}
	defer arena.destroy(&a)

	obj, ok := cdp.parse_result_object(&a, res.raw_frame)
	if !ok {
		return false
	}
	robj, rok := json.object_get_object(obj, "result")
	if !rok {
		return false
	}
	bv, bok := json.object_get_bool(robj, "value")
	return bok && bv
}

@(private)
merge_patterns :: proc(a_slice, b_slice: []string, allocator: mem.Allocator) -> []string {
	total := len(a_slice) + len(b_slice)
	if total == 0 {
		return nil
	}
	out, err := make([]string, total, allocator)
	if err != .None {
		return nil
	}
	idx := 0
	for s in a_slice {
		out[idx] = s
		idx += 1
	}
	for s in b_slice {
		out[idx] = s
		idx += 1
	}
	return out
}

@(private = "file")
create_isolated_session :: proc(
	br: ^driver.Browser,
	sc: ^runner.Scenario,
	opts: Chaos_Options,
	allocator: mem.Allocator,
) -> (^driver.Session, driver.Driver_Error) {
	vw, vh := 1280, 720
	dpr := 1.0
	mob := false
	vp := opts.viewport if len(opts.viewport) > 0 else (sc.viewport if sc != nil else "")
	if len(vp) > 0 {
		if pw, ph, pdpr, pmob, pok := driver.parse_viewport_preset(vp); pok {
			vw, vh, dpr, mob = pw, ph, pdpr, pmob
		}
	}
	return driver.session_create(
		br.cdp,
		driver.Session_Options{
			viewport_width      = vw,
			viewport_height     = vh,
			device_scale_factor = dpr,
			mobile              = mob,
			default_timeout_ms  = opts.default_timeout_ms,
			workspace_root      = opts.workspace_root,
			cache_dir           = opts.cache_dir,
			color_scheme        = sc.color_scheme if sc != nil else "",
			reduced_motion      = sc.reduced_motion if sc != nil else "",
			testid_attr         = opts.testid_attr,
		},
		allocator,
	)
}

@(private = "file")
exec_step_direct :: proc(
	s: ^driver.Session,
	st: ^runner.Step,
	base_url: string,
	action_timeout_ms: int,
	navigation_timeout_ms: int,
	expect_timeout_ms: int,
	ignore_console_errors: []string,
	ignore_network_urls: []string,
	allocator: mem.Allocator,
) {
	sr := runner.exec_step(
		s,
		st,
		base_url,
		"",
		action_timeout_ms,
		navigation_timeout_ms,
		expect_timeout_ms,
		false,
		ignore_console_errors,
		ignore_network_urls,
		allocator,
	)
	delete(sr.action, allocator)
	delete(sr.name, allocator)
	delete(sr.error_code, allocator)
	delete(sr.error_msg, allocator)
	delete(sr.output, allocator)
	delete(sr.artifact_path, allocator)
	delete(sr.failure_screenshot, allocator)
	delete(sr.failure_snapshot, allocator)
}

@(private = "file")
finalize_scenario_finding :: proc(
	br: ^driver.Browser,
	sc: ^runner.Scenario,
	base_url: string,
	profile: Chaos_Profile,
	seed: u64,
	step_idx: int,
	hit: Oracle_Hit,
	repro_steps: []Recorded_Step,
	faults: []Chaos_Fault,
	opts: Chaos_Options,
	allocator: mem.Allocator,
) -> Chaos_Finding {
	orig_count := len(repro_steps)
	repro_path := ""
	shrunk_count := orig_count

	if hit.severity == "error" && len(repro_steps) > 0 {
		want_sig := make_oracle_signature(hit.code, hit.detail)
		vp := opts.viewport if len(opts.viewport) > 0 else sc.viewport
		eff_ignore_con := merge_patterns(opts.ignore_console_errors, sc.ignore_console_errors, allocator)
		defer delete(eff_ignore_con, allocator)
		eff_ignore_net := merge_patterns(opts.ignore_network_urls, sc.ignore_network_urls, allocator)
		defer delete(eff_ignore_net, allocator)

		shrunk := shrink_scenario_repro_steps(
			br,
			repro_steps,
			base_url,
			vp,
			want_sig,
			opts,
			allocator,
			sc.ignore_console_errors,
			sc.ignore_network_urls,
		)
		defer recorded_steps_destroy(shrunk, allocator)
		shrunk_count = len(shrunk)

		name_stem := fmt.aprintf("%s-%s", sc.name if len(sc.name) > 0 else "scenario", profile_name(profile), allocator = allocator)
		defer delete(name_stem, allocator)

		toml_src := format_repro_toml(
			name_stem,
			base_url,
			vp,
			seed,
			profile_name(profile),
			hit.code,
			orig_count,
			shrunk_count,
			shrunk,
			allocator,
			eff_ignore_con,
			eff_ignore_net,
			omit_base_url = opts.ephemeral_base_url,
		)
		defer delete(toml_src, allocator)

		if p, wok := write_repro_toml(opts, name_stem, seed, toml_src, allocator); wok {
			repro_path = p
		}
	}

	cloned_faults: []Chaos_Fault
	if len(faults) > 0 {
		cloned_faults, _ = make([]Chaos_Fault, len(faults), allocator)
		for f, i in faults {
			cloned_faults[i] = chaos_fault_clone(f, allocator)
		}
	}

	return Chaos_Finding{
		code           = hit.code,
		severity       = hit.severity,
		profile        = clone_str(profile_name(profile), allocator),
		scenario       = clone_str(sc.name, allocator),
		seed           = seed,
		step_index     = step_idx,
		url            = hit.url,
		detail         = hit.detail,
		repro_path     = repro_path,
		shrunk_steps   = shrunk_count,
		original_steps = orig_count,
		faults         = cloned_faults,
		allocator      = allocator,
	}
}

// =============================================================================
// Profile 1: double-click (Full-Scenario)
// =============================================================================

@(private = "file")
DblClick_State :: struct {
	oc:               Oracle_Context,
	ignore_selectors: []string,
	action_timeout:   int,
	faults:           [dynamic]Chaos_Fault,
	recorded:         [dynamic]Recorded_Step,
	hit:              Oracle_Hit,
	has_hit:          bool,
	warning_hit:      Oracle_Hit,
	has_warning:      bool,
	warning_step_idx: int,
	hit_step_idx:     int,
	steps_executed:   int,
	allocator:        mem.Allocator,
}

@(private = "file")
dblclick_on_ready :: proc(s: ^driver.Session, sc: ^runner.Scenario, user_data: rawptr) {
	st := (^DblClick_State)(user_data)
	st.oc.session = s
	oracle_init_session(s, st.allocator)
	st.oc.telemetry_baseline = driver.capture_telemetry_baseline(s, st.allocator)
	st.oc.has_telemetry_baseline = true
}

@(private = "file")
dblclick_on_teardown :: proc(s: ^driver.Session, sc: ^runner.Scenario, user_data: rawptr) {
	oracle_teardown_session(s)
}

@(private = "file")
dblclick_before_step :: proc(
	s: ^driver.Session,
	sc: ^runner.Scenario,
	step: ^runner.Step,
	step_idx: int,
	user_data: rawptr,
) -> runner.Step_Hook_Action {
	st := (^DblClick_State)(user_data)
	if step.kind != .Click {
		return .Continue
	}
	if !is_click_target_eligible(s, step.selector, st.ignore_selectors, st.allocator) {
		return .Continue
	}

	_, _, seq_before := cdp.session_telemetry_seqs(s.cdp, s.session_id)
	eff_to := step.timeout_ms if step.timeout_ms > 0 else st.action_timeout
	// Dispatch a genuine rapid double-click (single actionability wait + click #1 + immediate click #2)
	// so buttons that properly disable themselves on click #1 naturally deflect click #2 instead of
	// waiting out the in-flight request via actionability polling. Matches exported `action = "dblclick"` 1:1.
	if derr := driver.dblclick(s, step.selector, eff_to); derr != .None {
		// Let normal step run so standard error reporting handles broken selectors.
		return .Continue
	}
	st.steps_executed += 1

	_, _ = append(&st.faults, Chaos_Fault{
		kind       = .Double_Click,
		step_index = step_idx,
		selector   = clone_str(step.selector, st.allocator),
	})
	rec := Recorded_Step{
		action   = clone_str("dblclick", st.allocator),
		selector = clone_str(step.selector, st.allocator),
	}
	_, _ = append(&st.recorded, rec)

	time.sleep(120 * time.Millisecond)
	if h, ok := oracle_check(&st.oc, Oracle_Check_Flags{check_dup_post = true, dup_since_seq = seq_before}, st.allocator); ok {
		if h.severity == "warning" {
			if !st.has_warning {
				st.warning_hit = h
				st.has_warning = true
				st.warning_step_idx = step_idx
			} else {
				oracle_hit_destroy(&h)
			}
		} else {
			st.hit = h
			st.has_hit = true
			st.hit_step_idx = step_idx
			return .Abort
		}
	}
	return .Skip
}

@(private = "file")
dblclick_after_step :: proc(
	s: ^driver.Session,
	sc: ^runner.Scenario,
	step: ^runner.Step,
	step_idx: int,
	res: ^runner.Step_Result,
	user_data: rawptr,
) -> bool {
	st := (^DblClick_State)(user_data)
	st.steps_executed += 1
	_, _ = append(&st.recorded, runner_step_to_recorded(step, st.allocator))
	if step.kind == .Goto && !st.oc.baseline.captured {
		oracle_capture_baseline(&st.oc, st.allocator)
	}
	if h, ok := oracle_check(&st.oc, {}, st.allocator); ok {
		if h.severity == "error" {
			st.hit = h
			st.has_hit = true
			st.hit_step_idx = step_idx
			return false
		}
		oracle_hit_destroy(&h)
	}
	if !res.ok && step.kind == .Expect {
		st.hit = Oracle_Hit{
			code      = clone_str(DIAG_X_CHAOS_EXPECT_RACE, st.allocator),
			severity  = clone_str("error", st.allocator),
			detail    = fmt.aprintf("expect failed under double-click: %s", res.error_msg, allocator = st.allocator),
			allocator = st.allocator,
		}
		st.has_hit = true
		st.hit_step_idx = step_idx
		return false
	}
	return true
}

@(private = "file")
run_profile_double_click :: proc(
	br: ^driver.Browser,
	sc: ^runner.Scenario,
	base_url: string,
	eff_ignore_con: []string,
	eff_ignore_net: []string,
	opts: Chaos_Options,
	seed: u64,
	out_findings: ^[dynamic]Chaos_Finding,
	out_warnings: ^[dynamic]Chaos_Finding,
	allocator: mem.Allocator,
) -> int {
	state := DblClick_State{
		oc = Oracle_Context{
			duplicate_post_policy      = opts.duplicate_post_policy,
			duplicate_post_window_ms   = opts.duplicate_post_window_ms,
			ignore_console_errors      = eff_ignore_con,
			ignore_network_urls        = eff_ignore_net,
			ignore_duplicate_post_urls = opts.ignore_duplicate_post_urls,
			allocator                  = allocator,
		},
		ignore_selectors = opts.ignore_selectors,
		action_timeout   = opts.default_timeout_ms,
		warning_step_idx = -1,
		hit_step_idx     = -1,
		allocator        = allocator,
	}
	state.faults, _ = make([dynamic]Chaos_Fault, 0, 8, allocator)
	state.recorded, _ = make([dynamic]Recorded_Step, 0, len(sc.steps), allocator)
	defer {
		oracle_context_destroy(&state.oc)
		for &fl in state.faults {
			chaos_fault_destroy(&fl, allocator)
		}
		delete(state.faults)
		recorded_steps_destroy(state.recorded[:], allocator)
	}

	hooks := runner.Step_Hooks{
		on_session_ready    = dblclick_on_ready,
		on_session_teardown = dblclick_on_teardown,
		before_step         = dblclick_before_step,
		after_step          = dblclick_after_step,
		user_data           = &state,
	}

	rr, _ := runner.run_scenario(
		sc,
		runner.Run_Options{
			workspace_root                = opts.workspace_root,
			cache_dir                     = opts.cache_dir,
			base_url_override             = base_url,
			existing_browser              = br,
			default_timeout_ms            = opts.default_timeout_ms,
			navigation_timeout_ms         = opts.navigation_timeout_ms,
			expect_timeout_ms             = opts.expect_timeout_ms,
			testid_attr                   = opts.testid_attr,
			ignore_console_errors         = eff_ignore_con,
			ignore_network_urls           = eff_ignore_net,
			disable_screenshot_on_failure = true,
			step_hooks                    = &hooks,
		},
		allocator,
	)
	runner.run_result_destroy(&rr)

	if state.has_warning {
		w := finalize_scenario_finding(br, sc, base_url, .Double_Click, seed, state.warning_step_idx, state.warning_hit, nil, state.faults[:], opts, allocator)
		_, _ = append(out_warnings, w)
	}
	if state.has_hit {
		f := finalize_scenario_finding(br, sc, base_url, .Double_Click, seed, state.hit_step_idx, state.hit, state.recorded[:], state.faults[:], opts, allocator)
		_, _ = append(out_findings, f)
	}
	return state.steps_executed
}

// =============================================================================
// Profile 2 & 3: network-race (Full-Scenario) & network-503 (Stability-Only)
// =============================================================================

@(private = "file")
Net_Profile_State :: struct {
	oc:             Oracle_Context,
	ic:             ^Net_Fault_Interceptor,
	hooks:          ^runner.Step_Hooks,
	is_503_mode:    bool,
	hold_ms:        int,
	stuck_busy_ms:  int,
	recorded:       [dynamic]Recorded_Step,
	hit:            Oracle_Hit,
	has_hit:        bool,
	hit_step_idx:   int,
	steps_executed: int,
	allocator:      mem.Allocator,
}

@(private = "file")
net_profile_on_503_injected :: proc(user_data: rawptr) {
	st := (^Net_Profile_State)(user_data)
	if st != nil && st.hooks != nil {
		sync.atomic_store_explicit(&st.hooks.suppress_expects, true, .Release)
	}
}

@(private = "file")
net_profile_on_ready :: proc(s: ^driver.Session, sc: ^runner.Scenario, user_data: rawptr) {
	st := (^Net_Profile_State)(user_data)
	st.oc.session = s
	oracle_init_session(s, st.allocator)
	st.oc.telemetry_baseline = driver.capture_telemetry_baseline(s, st.allocator)
	st.oc.has_telemetry_baseline = true
	net_fault_attach(st.ic, s)
}

@(private = "file")
net_profile_on_teardown :: proc(s: ^driver.Session, sc: ^runner.Scenario, user_data: rawptr) {
	st := (^Net_Profile_State)(user_data)
	// Wait (bounded) until all held chaos network requests have been released by the timer thread,
	// then give a short settle window + CDP roundtrip barrier before running the final oracle check!
	if !st.has_hit {
		max_wait_ms := max(st.hold_ms, 500) + 300
		deadline := time.Tick{_nsec = time.tick_now()._nsec + i64(max_wait_ms) * i64(time.Millisecond)}
		for net_fault_has_held_requests(st.ic) && time.tick_now()._nsec < deadline._nsec {
			time.sleep(20 * time.Millisecond)
		}
		time.sleep(150 * time.Millisecond)
		if settle_v, serr := driver.eval_string(s, "'settle'", st.allocator, 1500); serr == .None {
			delete(settle_v, st.allocator)
		}
		flags := Oracle_Check_Flags{
			check_stuck_busy = net_fault_has_injected_faults(st.ic),
			stuck_busy_ms    = st.stuck_busy_ms,
		}
		if h, ok := oracle_check(&st.oc, flags, st.allocator); ok {
			if h.severity == "error" {
				st.hit = h
				st.has_hit = true
			} else {
				oracle_hit_destroy(&h)
			}
		}
	}
	net_fault_detach(st.ic, s)
	oracle_teardown_session(s)
}

@(private = "file")
net_profile_after_step :: proc(
	s: ^driver.Session,
	sc: ^runner.Scenario,
	step: ^runner.Step,
	step_idx: int,
	res: ^runner.Step_Result,
	user_data: rawptr,
) -> bool {
	st := (^Net_Profile_State)(user_data)
	st.steps_executed += 1
	_, _ = append(&st.recorded, runner_step_to_recorded(step, st.allocator))
	if step.kind == .Goto && !st.oc.baseline.captured {
		oracle_capture_baseline(&st.oc, st.allocator)
	}
	if h, ok := oracle_check(&st.oc, {}, st.allocator); ok {
		if h.severity == "error" {
			st.hit = h
			st.has_hit = true
			st.hit_step_idx = step_idx
			return false
		}
		oracle_hit_destroy(&h)
	}
	if !res.ok {
		if st.is_503_mode {
			// Stability-only: do NOT fail on expect or missing post-503 elements; check hard oracles only.
			return false
		}
		if step.kind == .Expect {
			st.hit = Oracle_Hit{
				code      = clone_str(DIAG_X_CHAOS_EXPECT_RACE, st.allocator),
				severity  = clone_str("error", st.allocator),
				detail    = fmt.aprintf("expect failed under network-race: %s", res.error_msg, allocator = st.allocator),
				allocator = st.allocator,
			}
			st.has_hit = true
			st.hit_step_idx = step_idx
			return false
		}
	}
	return true
}

@(private = "file")
run_profile_network :: proc(
	br: ^driver.Browser,
	sc: ^runner.Scenario,
	base_url: string,
	profile: Chaos_Profile,
	eff_ignore_con: []string,
	eff_ignore_net: []string,
	opts: Chaos_Options,
	seed: u64,
	out_findings: ^[dynamic]Chaos_Finding,
	allocator: mem.Allocator,
) -> int {
	is_503 := (profile == .Network_503)
	mode := Net_Fault_Mode.Fault_503 if is_503 else Net_Fault_Mode.Race
	ic := net_fault_create(mode, seed, opts.network_hold_ms, opts.network_503_rate, "", eff_ignore_net, allocator)
	if ic == nil {
		return 0
	}
	defer net_fault_destroy(ic)

	state := Net_Profile_State{
		oc = Oracle_Context{
			duplicate_post_policy      = .Off,
			duplicate_post_window_ms   = opts.duplicate_post_window_ms,
			ignore_console_errors      = eff_ignore_con,
			ignore_network_urls        = eff_ignore_net,
			ignore_duplicate_post_urls = opts.ignore_duplicate_post_urls,
			net_interceptor            = ic,
			allocator                  = allocator,
		},
		ic            = ic,
		is_503_mode   = is_503,
		hold_ms       = opts.network_hold_ms,
		stuck_busy_ms = opts.stuck_busy_ms,
		hit_step_idx  = -1,
		allocator     = allocator,
	}
	state.recorded, _ = make([dynamic]Recorded_Step, 0, len(sc.steps) + 4, allocator)
	defer {
		oracle_context_destroy(&state.oc)
		recorded_steps_destroy(state.recorded[:], allocator)
	}

	hooks := runner.Step_Hooks{
		on_session_ready    = net_profile_on_ready,
		on_session_teardown = net_profile_on_teardown,
		after_step          = net_profile_after_step,
		user_data           = &state,
	}
	state.hooks = &hooks
	if is_503 {
		ic.on_503_injected = net_profile_on_503_injected
		ic.on_503_user_data = &state
	}

	// Extend expect timeout by +hold_ms under network-race so valid delayed responses aren't false timeouts!
	expect_to := opts.expect_timeout_ms + (opts.network_hold_ms if !is_503 else 0)
	rr, _ := runner.run_scenario(
		sc,
		runner.Run_Options{
			workspace_root                = opts.workspace_root,
			cache_dir                     = opts.cache_dir,
			base_url_override             = base_url,
			existing_browser              = br,
			default_timeout_ms            = opts.default_timeout_ms,
			navigation_timeout_ms         = opts.navigation_timeout_ms,
			expect_timeout_ms             = expect_to,
			testid_attr                   = opts.testid_attr,
			ignore_console_errors         = eff_ignore_con,
			ignore_network_urls           = eff_ignore_net,
			disable_screenshot_on_failure = true,
			step_hooks                    = &hooks,
		},
		allocator,
	)
	runner.run_result_destroy(&rr)

	if state.has_hit {
		faults := net_fault_clone_logged_faults(ic, allocator)
		defer {
			for &fl in faults {
				chaos_fault_destroy(&fl, allocator)
			}
			delete(faults, allocator)
		}

		// Build standard `.e2e.toml` repro with passthrough delayed mock (or 503 mock) prepended!
		repro_steps, _ := make([dynamic]Recorded_Step, 0, len(faults) + len(state.recorded) + 1, allocator)
		defer recorded_steps_destroy(repro_steps[:], allocator)

		max_delay_ms := 0
		for fl in faults {
			if fl.kind == .Network_Delay && len(fl.url_pattern) > 0 {
				eff_delay := fl.delay_ms if fl.delay_ms > 0 else opts.network_hold_ms
				if eff_delay > max_delay_ms {
					max_delay_ms = eff_delay
				}
				_, _ = append(&repro_steps, Recorded_Step{
					action      = clone_str("mock", allocator),
					url         = clone_str(fl.url_pattern, allocator),
					method      = clone_str(fl.method, allocator),
					delay_ms    = eff_delay,
					times       = 1,
					passthrough = true,
				})
			} else if fl.kind == .Network_503 && len(fl.url_pattern) > 0 {
				_, _ = append(&repro_steps, Recorded_Step{
					action    = clone_str("mock", allocator),
					url       = clone_str(fl.url_pattern, allocator),
					method    = clone_str(fl.method, allocator),
					status    = 503,
					body_json = clone_str(`{"error":"service_unavailable"}`, allocator),
					times     = 1,
				})
			}
		}
		for rs in state.recorded {
			if is_503 && rs.action == "expect" {
				continue
			}
			_, _ = append(&repro_steps, recorded_step_clone(rs, allocator))
		}
		if max_delay_ms > 0 {
			want_wait := max_delay_ms + 150
			need_wait := true
			if len(repro_steps) > 0 {
				last := repro_steps[len(repro_steps) - 1]
				if last.action == "wait" && last.ms >= want_wait {
					need_wait = false
				}
			}
			if need_wait {
				_, _ = append(&repro_steps, Recorded_Step{
					action = clone_str("wait", allocator),
					ms     = want_wait,
				})
			}
		}

		f := finalize_scenario_finding(br, sc, base_url, profile, seed, state.hit_step_idx, state.hit, repro_steps[:], faults, opts, allocator)
		_, _ = append(out_findings, f)
	}
	return state.steps_executed
}

// =============================================================================
// Profile 4: interrupt (Hybrid: in-place mobile flip + Stability-Only reload & back/forward)
// =============================================================================

@(private = "file")
Interrupt_State :: struct {
	oc:             Oracle_Context,
	flipped_once:   bool,
	orig_w:         int,
	orig_h:         int,
	orig_dpr:       f64,
	orig_mobile:    bool,
	recorded:       [dynamic]Recorded_Step,
	faults:         [dynamic]Chaos_Fault,
	hit:            Oracle_Hit,
	has_hit:        bool,
	hit_step_idx:   int,
	steps_executed: int,
	allocator:      mem.Allocator,
}

@(private = "file")
interrupt_on_ready :: proc(s: ^driver.Session, sc: ^runner.Scenario, user_data: rawptr) {
	st := (^Interrupt_State)(user_data)
	st.oc.session = s
	st.orig_w = s.viewport_width
	st.orig_h = s.viewport_height
	st.orig_dpr = s.device_scale_factor
	st.orig_mobile = s.mobile
	oracle_init_session(s, st.allocator)
	st.oc.telemetry_baseline = driver.capture_telemetry_baseline(s, st.allocator)
	st.oc.has_telemetry_baseline = true
}

@(private = "file")
interrupt_on_teardown :: proc(s: ^driver.Session, sc: ^runner.Scenario, user_data: rawptr) {
	oracle_teardown_session(s)
}

@(private = "file")
interrupt_after_step :: proc(
	s: ^driver.Session,
	sc: ^runner.Scenario,
	step: ^runner.Step,
	step_idx: int,
	res: ^runner.Step_Result,
	user_data: rawptr,
) -> bool {
	st := (^Interrupt_State)(user_data)
	st.steps_executed += 1
	_, _ = append(&st.recorded, runner_step_to_recorded(step, st.allocator))

	if step.kind == .Goto && !st.oc.baseline.captured {
		oracle_capture_baseline(&st.oc, st.allocator)
	}

	// Trigger in-place mobile viewport flip (375x812) once after first action/goto!
	should_flip := !st.flipped_once && (step.kind == .Click || step.kind == .Fill || (step.kind == .Goto && step_idx == len(sc.steps) - 1))
	if should_flip {
		st.flipped_once = true
		_ = driver.set_viewport(s, 375, 812, 1.0, false)
		time.sleep(150 * time.Millisecond)

		_, _ = append(&st.faults, Chaos_Fault{
			kind       = .Viewport_Flip,
			step_index = step_idx,
			viewport   = clone_str("375x812", st.allocator),
		})
		_, _ = append(&st.recorded, Recorded_Step{
			action = clone_str("viewport", st.allocator),
			width  = 375,
			height = 812,
		})

		if h, ok := oracle_check(&st.oc, Oracle_Check_Flags{check_overflow = true}, st.allocator); ok {
			if h.severity == "error" {
				st.hit = h
				st.has_hit = true
				st.hit_step_idx = step_idx
				return false
			}
			oracle_hit_destroy(&h)
		}

		// Restore original viewport cleanly.
		_ = driver.set_viewport(s, st.orig_w, st.orig_h, st.orig_dpr, st.orig_mobile)
		time.sleep(80 * time.Millisecond)
		_, _ = append(&st.recorded, Recorded_Step{
			action = clone_str("viewport", st.allocator),
			width  = st.orig_w,
			height = st.orig_h,
		})
	}

	if h, ok := oracle_check(&st.oc, {}, st.allocator); ok {
		if h.severity == "error" {
			st.hit = h
			st.has_hit = true
			st.hit_step_idx = step_idx
			return false
		}
		oracle_hit_destroy(&h)
	}
	return true
}

@(private = "file")
run_profile_interrupt :: proc(
	br: ^driver.Browser,
	sc: ^runner.Scenario,
	base_url: string,
	eff_ignore_con: []string,
	eff_ignore_net: []string,
	opts: Chaos_Options,
	seed: u64,
	out_findings: ^[dynamic]Chaos_Finding,
	allocator: mem.Allocator,
) -> int {
	total_steps := 0

	// Phase 1: In-place mobile viewport flip + hard oracles (including scroll-lock X9485 & differential overflow X9486).
	{
		state := Interrupt_State{
			oc = Oracle_Context{
				duplicate_post_policy      = .Off,
				duplicate_post_window_ms   = opts.duplicate_post_window_ms,
				ignore_console_errors      = eff_ignore_con,
				ignore_network_urls        = eff_ignore_net,
				ignore_duplicate_post_urls = opts.ignore_duplicate_post_urls,
				allocator                  = allocator,
			},
			hit_step_idx = -1,
			allocator    = allocator,
		}
		state.recorded, _ = make([dynamic]Recorded_Step, 0, len(sc.steps) + 4, allocator)
		state.faults, _ = make([dynamic]Chaos_Fault, 0, 4, allocator)
		defer {
			oracle_context_destroy(&state.oc)
			recorded_steps_destroy(state.recorded[:], allocator)
			for &fl in state.faults {
				chaos_fault_destroy(&fl, allocator)
			}
			delete(state.faults)
		}

		hooks := runner.Step_Hooks{
			on_session_ready    = interrupt_on_ready,
			on_session_teardown = interrupt_on_teardown,
			after_step          = interrupt_after_step,
			user_data           = &state,
		}

		rr, _ := runner.run_scenario(
			sc,
			runner.Run_Options{
				workspace_root                = opts.workspace_root,
				cache_dir                     = opts.cache_dir,
				base_url_override             = base_url,
				existing_browser              = br,
				default_timeout_ms            = opts.default_timeout_ms,
				navigation_timeout_ms         = opts.navigation_timeout_ms,
				expect_timeout_ms             = opts.expect_timeout_ms,
				testid_attr                   = opts.testid_attr,
				ignore_console_errors         = eff_ignore_con,
				ignore_network_urls           = eff_ignore_net,
				disable_screenshot_on_failure = true,
				step_hooks                    = &hooks,
			},
			allocator,
		)
		runner.run_result_destroy(&rr)
		total_steps += state.steps_executed

		if state.has_hit {
			f := finalize_scenario_finding(br, sc, base_url, .Interrupt, seed, state.hit_step_idx, state.hit, state.recorded[:], state.faults[:], opts, allocator)
			_, _ = append(out_findings, f)
			return total_steps
		}
	}

	// Phase 2: Stability-Only reload & back->forward probe in fresh session!
	sess, serr := create_isolated_session(br, sc, opts, allocator)
	if serr != .None {
		return total_steps
	}
	defer {
		oracle_teardown_session(sess)
		driver.session_close(sess)
	}

	oracle_init_session(sess, allocator)
	oc := Oracle_Context{
		session                    = sess,
		duplicate_post_policy      = .Off,
		duplicate_post_window_ms   = opts.duplicate_post_window_ms,
		ignore_console_errors      = eff_ignore_con,
		ignore_network_urls        = eff_ignore_net,
		ignore_duplicate_post_urls = opts.ignore_duplicate_post_urls,
		telemetry_baseline         = driver.capture_telemetry_baseline(sess, allocator),
		has_telemetry_baseline     = true,
		allocator                  = allocator,
	}
	defer oracle_context_destroy(&oc)

	recorded, _ := make([dynamic]Recorded_Step, 0, len(sc.steps) + 4, allocator)
	defer recorded_steps_destroy(recorded[:], allocator)

	// Run non-expect steps up to midpoint (or all non-expect steps if short).
	probe_limit := len(sc.steps)
	if probe_limit > 4 {
		probe_limit = max(2, probe_limit / 2)
	}
	for i in 0 ..< probe_limit {
		st := &sc.steps[i]
		if st.kind == .Expect {
			continue
		}
		exec_step_direct(sess, st, base_url, opts.default_timeout_ms, opts.navigation_timeout_ms, opts.expect_timeout_ms, eff_ignore_con, eff_ignore_net, allocator)
		total_steps += 1
		_, _ = append(&recorded, runner_step_to_recorded(st, allocator))
		if st.kind == .Goto && !oc.baseline.captured {
			oracle_capture_baseline(&oc, allocator)
		}
	}

	// Reload probe (Stability-Only).
	_ = driver.reload(sess, .Load, opts.navigation_timeout_ms)
	time.sleep(200 * time.Millisecond)
	total_steps += 1
	_, _ = append(&recorded, Recorded_Step{action = clone_str("reload", allocator)})
	if h, ok := oracle_check(&oc, {}, allocator); ok && h.severity == "error" {
		faults := [1]Chaos_Fault{{kind = .Reload, step_index = probe_limit}}
		f := finalize_scenario_finding(br, sc, base_url, .Interrupt, seed, probe_limit, h, recorded[:], faults[:], opts, allocator)
		_, _ = append(out_findings, f)
		return total_steps
	}

	// Back -> Forward probe (Stability-Only).
	_ = driver.back(sess, opts.navigation_timeout_ms)
	time.sleep(150 * time.Millisecond)
	_ = driver.forward(sess, opts.navigation_timeout_ms)
	time.sleep(150 * time.Millisecond)
	total_steps += 2
	_, _ = append(&recorded, Recorded_Step{action = clone_str("back", allocator)})
	_, _ = append(&recorded, Recorded_Step{action = clone_str("forward", allocator)})
	if h, ok := oracle_check(&oc, {}, allocator); ok && h.severity == "error" {
		faults := [1]Chaos_Fault{{kind = .Back_Forward, step_index = probe_limit}}
		f := finalize_scenario_finding(br, sc, base_url, .Interrupt, seed, probe_limit, h, recorded[:], faults[:], opts, allocator)
		_, _ = append(out_findings, f)
		return total_steps
	}

	return total_steps
}

// =============================================================================
// Profile 5: input-edge (Stability-Only: 4 deterministic edge payloads)
// =============================================================================

@(private = "file")
run_profile_input_edge :: proc(
	br: ^driver.Browser,
	sc: ^runner.Scenario,
	base_url: string,
	eff_ignore_con: []string,
	eff_ignore_net: []string,
	opts: Chaos_Options,
	seed: u64,
	out_findings: ^[dynamic]Chaos_Finding,
	allocator: mem.Allocator,
) -> int {
	// Collect up to first 4 Fill/Type step indices in scenario.
	fill_indices, _ := make([dynamic]int, 0, 4, allocator)
	defer delete(fill_indices)
	for st, i in sc.steps {
		if st.kind == .Fill || st.kind == .Type {
			_, _ = append(&fill_indices, i)
			if len(fill_indices) >= 4 {
				break
			}
		}
	}
	if len(fill_indices) == 0 {
		return 0
	}

	payloads, owned_long_url := build_edge_payloads(allocator)
	defer delete(owned_long_url, allocator)

	total_steps := 0

	for k in fill_indices {
		for pl in payloads {
			sess, serr := create_isolated_session(br, sc, opts, allocator)
			if serr != .None {
				continue
			}

			oracle_init_session(sess, allocator)
			oc := Oracle_Context{
				session                    = sess,
				duplicate_post_policy      = .Off,
				duplicate_post_window_ms   = opts.duplicate_post_window_ms,
				ignore_console_errors      = eff_ignore_con,
				ignore_network_urls        = eff_ignore_net,
				ignore_duplicate_post_urls = opts.ignore_duplicate_post_urls,
				telemetry_baseline         = driver.capture_telemetry_baseline(sess, allocator),
				has_telemetry_baseline     = true,
				allocator                  = allocator,
			}

			recorded, _ := make([dynamic]Recorded_Step, 0, k + 4, allocator)

			// 1. Execute prefix steps 0..<k (skipping expects).
			for i in 0 ..< k {
				st := &sc.steps[i]
				if st.kind == .Expect {
					continue
				}
				exec_step_direct(sess, st, base_url, opts.default_timeout_ms, opts.navigation_timeout_ms, opts.expect_timeout_ms, eff_ignore_con, eff_ignore_net, allocator)
				total_steps += 1
				_, _ = append(&recorded, runner_step_to_recorded(st, allocator))
			}

			// 2. Capture baseline BEFORE edge payload injection (for differential overflow X9486!).
			oracle_capture_baseline(&oc, allocator)

			// 3. Fill step k with edge payload.
			target_sel := sc.steps[k].selector
			_ = driver.fill(sess, target_sel, pl.value, opts.default_timeout_ms)
			total_steps += 1
			_, _ = append(&recorded, Recorded_Step{
				action   = clone_str("fill", allocator),
				selector = clone_str(target_sel, allocator),
				value    = clone_str(pl.value, allocator),
			})

			// 4. Execute next submit/action step best-effort (Not_Enabled = expected validation pass!).
			for j := k + 1; j < len(sc.steps); j += 1 {
				nxt := &sc.steps[j]
				if nxt.kind == .Expect {
					continue
				}
				if nxt.kind == .Fill || nxt.kind == .Type {
					exec_step_direct(sess, nxt, base_url, opts.default_timeout_ms, opts.navigation_timeout_ms, opts.expect_timeout_ms, eff_ignore_con, eff_ignore_net, allocator)
					total_steps += 1
					_, _ = append(&recorded, runner_step_to_recorded(nxt, allocator))
					continue
				}
				if nxt.kind == .Click || nxt.kind == .Press {
					// Short timeout so disabled submit buttons (proper validation!) exit cleanly without delay.
					short_to := min(opts.default_timeout_ms, 1000)
					exec_step_direct(sess, nxt, base_url, short_to, opts.navigation_timeout_ms, opts.expect_timeout_ms, eff_ignore_con, eff_ignore_net, allocator)
					total_steps += 1
					_, _ = append(&recorded, runner_step_to_recorded(nxt, allocator))
				}
				break
			}

			// 5. Settle 200ms and check X9482, X9480, 5xx-only X9481, X9484, X9485, differential X9486.
			time.sleep(200 * time.Millisecond)
			hit, has_hit := oracle_check(&oc, Oracle_Check_Flags{check_overflow = true}, allocator)

			oracle_context_destroy(&oc)
			oracle_teardown_session(sess)
			driver.session_close(sess)

			if has_hit && hit.severity == "error" {
				faults := [1]Chaos_Fault{{
					kind          = .Input_Edge,
					step_index    = k,
					selector      = clone_str(target_sel, allocator),
					payload_name  = clone_str(pl.name, allocator),
					payload_value = clone_str(pl.value, allocator),
				}}
				f := finalize_scenario_finding(br, sc, base_url, .Input_Edge, seed, k, hit, recorded[:], faults[:], opts, allocator)
				chaos_fault_destroy(&faults[0], allocator)
				recorded_steps_destroy(recorded[:], allocator)
				_, _ = append(out_findings, f)
				return total_steps
			}
			if has_hit {
				oracle_hit_destroy(&hit)
			}
			recorded_steps_destroy(recorded[:], allocator)
		}
	}

	return total_steps
}

// =============================================================================
// Public Entry Point: Stufe A (`mimir test e2e --chaos`)
// =============================================================================

@(require_results)
run_scenario_chaos :: proc(
	sc: ^runner.Scenario,
	opts: Chaos_Options,
	allocator: mem.Allocator,
) -> Chaos_Result {
	t0 := time.tick_now()
	eff := effective_options(opts)
	sc_name := sc.name if (sc != nil && len(sc.name) > 0) else "unnamed"

	if sc == nil || len(sc.steps) == 0 {
		return Chaos_Result{
			mode         = clone_str("scenario", allocator),
			target       = clone_str(sc_name, allocator),
			seed         = eff.seed,
			passed       = false,
			duration_ms  = f64(time.tick_since(t0)) / f64(time.Millisecond),
			error_code   = clone_str(runner.DIAG_X_DSL_VALIDATION, allocator),
			error_detail = clone_str("scenario has no steps", allocator),
			allocator    = allocator,
		}
	}

	br := eff.existing_browser
	owns_br := false
	if br == nil {
		launched, detail, berr := driver.browser_launch(eff.browser_opts, allocator)
		if berr != .None {
			return Chaos_Result{
				mode         = clone_str("scenario", allocator),
				target       = clone_str(sc_name, allocator),
				seed         = eff.seed,
				passed       = false,
				duration_ms  = f64(time.tick_since(t0)) / f64(time.Millisecond),
				error_code   = clone_str(driver.driver_error_code(berr), allocator),
				error_detail = detail,
				allocator    = allocator,
			}
		}
		delete(detail, allocator)
		br = launched
		owns_br = true
	}
	defer if owns_br {
		driver.browser_close(br)
	}

	base_url := eff.base_url_override if len(eff.base_url_override) > 0 else sc.base_url
	eff_ignore_con := merge_patterns(eff.ignore_console_errors, sc.ignore_console_errors, allocator)
	defer delete(eff_ignore_con, allocator)
	eff_ignore_net := merge_patterns(eff.ignore_network_urls, sc.ignore_network_urls, allocator)
	defer delete(eff_ignore_net, allocator)

	findings, _ := make([dynamic]Chaos_Finding, 0, 4, allocator)
	warnings, _ := make([dynamic]Chaos_Finding, 0, 4, allocator)

	profiles_run := 0
	total_steps := 0

	profile_order := [5]Chaos_Profile{
		.Double_Click,
		.Network_Race,
		.Network_503,
		.Interrupt,
		.Input_Edge,
	}

	for prof in profile_order {
		if !(prof in eff.profiles) {
			continue
		}
		profiles_run += 1
		switch prof {
		case .Double_Click:
			total_steps += run_profile_double_click(br, sc, base_url, eff_ignore_con, eff_ignore_net, eff, eff.seed, &findings, &warnings, allocator)
		case .Network_Race:
			total_steps += run_profile_network(br, sc, base_url, .Network_Race, eff_ignore_con, eff_ignore_net, eff, eff.seed, &findings, allocator)
		case .Network_503:
			total_steps += run_profile_network(br, sc, base_url, .Network_503, eff_ignore_con, eff_ignore_net, eff, eff.seed, &findings, allocator)
		case .Interrupt:
			total_steps += run_profile_interrupt(br, sc, base_url, eff_ignore_con, eff_ignore_net, eff, eff.seed, &findings, allocator)
		case .Input_Edge:
			total_steps += run_profile_input_edge(br, sc, base_url, eff_ignore_con, eff_ignore_net, eff, eff.seed, &findings, allocator)
		}
	}

	return Chaos_Result{
		mode              = clone_str("scenario", allocator),
		target            = clone_str(sc_name, allocator),
		seed              = eff.seed,
		passed            = len(findings) == 0,
		profiles_run      = profiles_run,
		steps_executed    = total_steps,
		states_discovered = 0,
		duration_ms       = f64(time.tick_since(t0)) / f64(time.Millisecond),
		findings          = findings[:],
		warnings          = warnings[:],
		allocator         = allocator,
	}
}
