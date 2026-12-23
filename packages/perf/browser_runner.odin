#+vet explicit-allocators
package mimir_perf

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:time"
import "mimir:arena"
import "mimir:source"
import cdp "mimir_browser:cdp"
import driver "mimir_browser:driver"
import runner "mimir_browser:runner"
import json "../json"

// Zero-overhead PerformanceObserver init script injected via Page.addScriptToEvaluateOnNewDocument.
// Captures TTFB, DCL, Load, FCP, LCP, session-window CLS (excluding hadRecentInput),
// longtask (count, max_ms, TBT), and dev-server hints (Vite / Astro / webpack).
@(private = "file")
_PERF_INIT_SCRIPT :: `(() => {
	if (window.__mimirPerf) return;
	const state = {
		fcp: null,
		lcp: null,
		cls: 0,
		_clsSessionVal: 0,
		_clsSessionStart: 0,
		_clsLastEntryTime: 0,
		longtaskCount: 0,
		longtaskMaxMs: 0,
		tbtMs: 0,
		_observers: [],
		_flush: null,
	};
	const handlePaint = (entries) => {
		for (const e of entries) {
			if (e.name === "first-contentful-paint" && state.fcp === null) {
				state.fcp = e.startTime;
			}
		}
	};
	const handleLcp = (entries) => {
		if (entries.length > 0) {
			state.lcp = entries[entries.length - 1].startTime;
		}
	};
	const handleCls = (entries) => {
		for (const e of entries) {
			if (e.hadRecentInput) continue;
			const gap = e.startTime - state._clsLastEntryTime;
			const span = e.startTime - state._clsSessionStart;
			if (state._clsSessionVal > 0 && gap < 1000 && span < 5000) {
				state._clsSessionVal += e.value;
			} else {
				state._clsSessionVal = e.value;
				state._clsSessionStart = e.startTime;
			}
			state._clsLastEntryTime = e.startTime;
			if (state._clsSessionVal > state.cls) {
				state.cls = state._clsSessionVal;
			}
		}
	};
	const handleLongtask = (entries) => {
		for (const e of entries) {
			state.longtaskCount += 1;
			if (e.duration > state.longtaskMaxMs) state.longtaskMaxMs = e.duration;
			if (e.duration > 50) state.tbtMs += (e.duration - 50);
		}
	};
	const register = (type, handler) => {
		try {
			const obs = new PerformanceObserver((list) => handler(list.getEntries()));
			obs.observe({ type, buffered: true });
			state._observers.push({ obs, handler });
		} catch {}
	};
	register("paint", handlePaint);
	register("largest-contentful-paint", handleLcp);
	register("layout-shift", handleCls);
	register("longtask", handleLongtask);
	state._flush = () => {
		for (const item of state._observers) {
			try {
				const pending = item.obs.takeRecords();
				if (pending && pending.length > 0) item.handler(pending);
			} catch {}
		}
	};
	window.__mimirPerf = state;
})();` + driver.MIMIR_CDP_SOURCE_URL_COMMENT

// Expression evaluated after Pass 1 flow completes to read Web Vitals + dev-server markers.
@(private = "file")
_PERF_COLLECT_EXPR :: `(() => {
	const s = window.__mimirPerf || {};
	if (typeof s._flush === "function") {
		try { s._flush(); } catch {}
	}
	const nav = performance.getEntriesByType("navigation")[0];
	const ttfb = (nav && nav.responseStart > 0) ? Math.max(0, nav.responseStart - nav.requestStart) : null;
	const dcl = (nav && nav.domContentLoadedEventEnd > 0) ? Math.max(0, nav.domContentLoadedEventEnd - nav.startTime) : null;
	const load = (nav && nav.loadEventEnd > 0) ? Math.max(0, nav.loadEventEnd - nav.startTime) : null;
	let fcp = s.fcp;
	if (fcp === null || fcp === undefined) {
		const pe = performance.getEntriesByName("first-contentful-paint")[0];
		if (pe) fcp = pe.startTime;
	}
	let devHint = "";
	const scripts = Array.from(document.scripts || []).map(el => el.src || "");
	const resUrls = (performance.getEntriesByType("resource") || []).map(r => r.name || "");
	const allUrls = scripts.concat(resUrls);
	for (const u of allUrls) {
		if (u.includes("/@vite/client") || u.includes("/@fs/") || u.includes("/__vite_ping")) {
			devHint = "vite dev server (" + u + ")";
			break;
		}
		if (u.includes("__webpack_hmr")) {
			devHint = "webpack dev server (" + u + ")";
			break;
		}
	}
	if (!devHint) {
		if (typeof window.__astro_dev_toolbar__ !== "undefined" || document.querySelector("astro-dev-toolbar")) {
			devHint = "astro dev server (__astro_dev_toolbar__)";
		} else if (typeof window.__vite_plugin_react_preamble_installed__ !== "undefined") {
			devHint = "vite dev server";
		}
	}
	return {
		ttfb,
		dcl,
		load,
		fcp: fcp !== undefined ? fcp : null,
		lcp: s.lcp !== undefined ? s.lcp : null,
		cls: s.cls || 0,
		longtaskCount: s.longtaskCount || 0,
		longtaskMaxMs: s.longtaskMaxMs || 0,
		tbtMs: s.tbtMs || 0,
		devHint,
	};
})()` + driver.MIMIR_CDP_SOURCE_URL_COMMENT

@(private = "file")
_CDP_Perf_Snapshot :: struct {
	layout_count:          f64,
	layout_duration:       f64, // seconds
	recalc_style_count:    f64,
	recalc_style_duration: f64, // seconds
	script_duration:       f64, // seconds
	task_duration:         f64, // seconds
	js_heap_used_size:     f64,
	nodes:                 f64,
	js_event_listeners:    f64,
	documents:             f64,
	frames:                f64,
}

@(private = "file", require_results)
_get_cdp_perf_metrics :: proc(
	sess: ^driver.Session,
	allocator: mem.Allocator,
) -> (_CDP_Perf_Snapshot, bool) {
	cr, cerr := cdp.call(sess.cdp, sess.session_id, "Performance.getMetrics", "{}", 5000, allocator)
	defer cdp.call_result_destroy(&cr)
	if cerr != .None {
		return {}, false
	}

	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 256 * mem.Kilobyte}) != nil {
		return {}, false
	}
	defer arena.destroy(&a)

	res_obj, rok := cdp.parse_result_object(&a, cr.raw_frame)
	if !rok {
		return {}, false
	}
	metrics_arr, has_m := json.object_get_array(res_obj, "metrics")
	if !has_m {
		return {}, false
	}

	snap: _CDP_Perf_Snapshot
	for &mv in metrics_arr {
		mobj, mok := json.value_object(&mv)
		if !mok {
			continue
		}
		name, _ := json.object_get_string(mobj, "name")
		val, _ := json.object_get_number(mobj, "value")
		switch name {
		case "LayoutCount":
			snap.layout_count = val
		case "LayoutDuration":
			snap.layout_duration = val
		case "RecalcStyleCount":
			snap.recalc_style_count = val
		case "RecalcStyleDuration":
			snap.recalc_style_duration = val
		case "ScriptDuration":
			snap.script_duration = val
		case "TaskDuration":
			snap.task_duration = val
		case "JSHeapUsedSize":
			snap.js_heap_used_size = val
		case "Nodes":
			snap.nodes = val
		case "JSEventListeners":
			snap.js_event_listeners = val
		case "Documents":
			snap.documents = val
		case "Frames":
			snap.frames = val
		}
	}
	return snap, true
}

@(private = "file")
_install_perf_init_script :: proc(sess: ^driver.Session, allocator: mem.Allocator) {
	jw: cdp.JSON_Writer
	if cdp.jw_init(&jw, len(_PERF_INIT_SCRIPT) + 64, allocator) != .None {
		return
	}
	defer cdp.jw_destroy(&jw)
	cdp.jw_begin_object(&jw)
	cdp.jw_kv_string(&jw, "source", _PERF_INIT_SCRIPT)
	cdp.jw_end_object(&jw)

	cr, _ := cdp.call(sess.cdp, sess.session_id, "Page.addScriptToEvaluateOnNewDocument", cdp.jw_string(&jw), 5000, allocator)
	cdp.call_result_destroy(&cr)
}

@(private = "file", require_results)
_exec_flow_steps :: proc(
	sess: ^driver.Session,
	sc: ^runner.Scenario,
	direct_url: string,
	base_url: string,
	start_idx: int,
	end_idx: int,
	opts: Browser_Perf_Options,
	allocator: mem.Allocator,
) -> (err_msg: string, ok: bool) {
	action_to := opts.action_timeout_ms if opts.action_timeout_ms > 0 else 10_000
	nav_to := opts.navigation_timeout_ms if opts.navigation_timeout_ms > 0 else 30_000
	exp_to := opts.expect_timeout_ms if opts.expect_timeout_ms > 0 else 5_000

	if sc == nil {
		if len(direct_url) == 0 {
			return strings.clone("missing target URL", allocator), false
		}
		derr := driver.goto(sess, direct_url, .Load, nav_to)
		if derr != .None {
			detail := sess.last_error_detail if len(sess.last_error_detail) > 0 else driver.driver_error_code(derr)
			return fmt.aprintf("goto %s failed: %s", direct_url, detail, allocator = allocator), false
		}
		return "", true
	}

	eff_ignore_console := opts.ignore_console_errors
	eff_ignore_network := opts.ignore_network_urls
	merged_console: [dynamic]string
	merged_network: [dynamic]string
	defer delete(merged_console)
	defer delete(merged_network)
	if len(sc.ignore_console_errors) > 0 {
		if mc, merr := make([dynamic]string, 0, len(opts.ignore_console_errors) + len(sc.ignore_console_errors), allocator); merr == .None {
			merged_console = mc
			for p in opts.ignore_console_errors { _, _ = append(&merged_console, p) }
			for p in sc.ignore_console_errors { _, _ = append(&merged_console, p) }
			eff_ignore_console = merged_console[:]
		}
	}
	if len(sc.ignore_network_urls) > 0 {
		if mn, merr := make([dynamic]string, 0, len(opts.ignore_network_urls) + len(sc.ignore_network_urls), allocator); merr == .None {
			merged_network = mn
			for p in opts.ignore_network_urls { _, _ = append(&merged_network, p) }
			for p in sc.ignore_network_urls { _, _ = append(&merged_network, p) }
			eff_ignore_network = merged_network[:]
		}
	}

	hi := min(end_idx, len(sc.steps))
	lo := max(0, start_idx)
	for i := lo; i < hi; i += 1 {
		sr := runner.exec_step(
			sess,
			&sc.steps[i],
			base_url,
			"",
			action_to,
			nav_to,
			exp_to,
			false,
			eff_ignore_console,
			eff_ignore_network,
			allocator,
		)
		ok_step := sr.ok
		msg := ""
		if !ok_step {
			msg = fmt.aprintf("step %d (%s) failed: %s", i + 1, sr.action, sr.error_msg, allocator = allocator)
		}
		delete(sr.action, allocator)
		delete(sr.name, allocator)
		delete(sr.error_code, allocator)
		delete(sr.error_msg, allocator)
		delete(sr.output, allocator)
		delete(sr.artifact_path, allocator)
		delete(sr.failure_screenshot, allocator)
		delete(sr.failure_snapshot, allocator)
		if !ok_step {
			return msg, false
		}
	}
	return "", true
}

@(private = "file", require_results)
_collect_vitals_and_dev_hint :: proc(
	sess: ^driver.Session,
	allocator: mem.Allocator,
) -> (
	vitals: Browser_Vitals,
	dev_hint: string,
) {
	// Wait briefly for paint/LCP/CLS PerformanceObserver callbacks to settle.
	settle_s, _ := driver.eval_string(
		sess,
		"new Promise(r => requestAnimationFrame(() => requestAnimationFrame(() => setTimeout(() => r('ok'), 30))))" + driver.MIMIR_CDP_SOURCE_URL_COMMENT,
		allocator,
		3000,
	)
	delete(settle_s, allocator)

	raw_json, err := driver.eval_json(sess, _PERF_COLLECT_EXPR, allocator, 5000)
	if err != .None || len(raw_json) == 0 {
		delete(raw_json, allocator)
		return {}, ""
	}
	defer delete(raw_json, allocator)

	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 256 * mem.Kilobyte}) != nil {
		return {}, ""
	}
	defer arena.destroy(&a)

	sf := source.Source_File{text = raw_json}
	pr := json.parse(&a, &sf, nil, json.Parse_Options{allow_lone_surrogates = true, max_depth = 64})
	if pr.has_errors || pr.doc == nil || !pr.doc.has_root {
		return {}, ""
	}
	obj, ok := json.value_object(&pr.doc.root)
	if !ok {
		return {}, ""
	}

	if v, vok := json.object_get_number(obj, "ttfb"); vok {
		vitals.ttfb_ms = v
		vitals.has_ttfb = true
	}
	if v, vok := json.object_get_number(obj, "dcl"); vok {
		vitals.dcl_ms = v
		vitals.has_dcl = true
	}
	if v, vok := json.object_get_number(obj, "load"); vok {
		vitals.load_ms = v
		vitals.has_load = true
	}
	if v, vok := json.object_get_number(obj, "fcp"); vok {
		vitals.fcp_ms = v
		vitals.has_fcp = true
	}
	if v, vok := json.object_get_number(obj, "lcp"); vok {
		vitals.lcp_ms = v
		vitals.has_lcp = true
	}
	vitals.cls, _ = json.object_get_number(obj, "cls")
	if lc, lkok := json.object_get_int(obj, "longtaskCount"); lkok {
		vitals.longtask_count = int(lc)
	}
	vitals.longtask_max_ms, _ = json.object_get_number(obj, "longtaskMaxMs")
	vitals.tbt_ms, _ = json.object_get_number(obj, "tbtMs")

	if dh, dok := json.object_get_string(obj, "devHint"); dok && len(dh) > 0 {
		dev_hint = strings.clone(dh, allocator)
	}
	return vitals, dev_hint
}

@(private = "file", require_results)
_new_perf_session :: proc(
	br: ^driver.Browser,
	opts: Browser_Perf_Options,
	sc: ^runner.Scenario,
	allocator: mem.Allocator,
) -> (^driver.Session, driver.Driver_Error) {
	vw, vh := 1280, 720
	dpr := 1.0
	mob := false
	vp := opts.viewport
	if len(vp) == 0 && sc != nil {
		vp = sc.viewport
	}
	if len(vp) > 0 {
		if pw, ph, pdpr, pmob, pok := driver.parse_viewport_preset(vp); pok {
			vw = pw
			vh = ph
			dpr = pdpr
			mob = pmob
		}
	}
	action_to := opts.action_timeout_ms if opts.action_timeout_ms > 0 else 10_000
	return driver.session_create(
		br.cdp,
		driver.Session_Options{
			viewport_width      = vw,
			viewport_height     = vh,
			device_scale_factor = dpr,
			mobile              = mob,
			default_timeout_ms  = action_to,
			workspace_root      = opts.workspace_root,
			cache_dir           = opts.cache_dir,
			color_scheme        = sc.color_scheme if sc != nil else "",
			reduced_motion      = sc.reduced_motion if sc != nil else "",
			testid_attr         = opts.testid_attr,
		},
		allocator,
	)
}

@(private = "package", require_results)
_metric_delta :: proc "contextless" (before: f64, after: f64) -> f64 {
	// Cross-origin navigation can swap renderer processes and reset cumulative counters.
	if after < before {
		return max(0.0, after)
	}
	return after - before
}

@(private = "file", require_results)
_is_passive_step_kind :: proc "contextless" (k: runner.Step_Kind) -> bool {
	#partial switch k {
	case .Expect, .Wait, .Snapshot, .Screenshot, .Get_Cookies, .Tabs:
		return true
	}
	return false
}

@(private = "package", require_results)
_classify_browser_leaks :: proc "contextless" (
	heap_ols: OLS_Result,
	nodes_ols: OLS_Result,
	list_ols: OLS_Result,
) -> (
	heap_suspect: bool,
	dom_suspect: bool,
	list_suspect: bool,
) {
	// Noise-free floor after double GC: avoids transient 37-67 KB/cyc form/fetch variance
	// while still catching sustained JS heap leaks cleanly.
	heap_suspect =
		heap_ols.r2 >= 0.75 &&
		heap_ols.t_stat >= 2.5 &&
		heap_ols.slope >= 128.0 * 1024.0 &&
		heap_ols.total_delta >= 512.0 * 1024.0
	// Noise-free DOM floor: Blink's native <input> undo/edit stack appends +1.0 Text node/cycle
	// on repeated `fill` inside the same document; require >= 3.0 nodes/cyc & >= 15 total nodes.
	dom_suspect =
		nodes_ols.r2 >= 0.70 &&
		nodes_ols.t_stat >= 2.5 &&
		nodes_ols.slope >= 3.0 &&
		nodes_ols.total_delta >= 15.0
	list_suspect =
		list_ols.r2 >= 0.80 &&
		list_ols.t_stat >= 2.5 &&
		list_ols.slope >= 1.0 &&
		list_ols.total_delta >= 3.0
	return heap_suspect, dom_suspect, list_suspect
}

// Compute the 0-based split index between setup steps (run once) and loop steps (run per leak cycle).
@(private = "package", require_results)
_compute_leak_loop_start :: proc "contextless" (sc: ^runner.Scenario, mode: Browser_Leak_Mode, from_step_1based: int) -> int {
	if sc == nil || len(sc.steps) == 0 {
		return 0
	}
	switch mode {
	case .Full:
		return 0
	case .From:
		idx := from_step_1based - 1
		if idx < 0 {
			return 0
		}
		if idx >= len(sc.steps) {
			return len(sc.steps) - 1
		}
		return idx
	case .Auto:
		// Run leading goto/viewport/media/set_cookie/set_storage/mock steps once, loop interactions.
		idx := 0
		for idx < len(sc.steps) {
			k := sc.steps[idx].kind
			if k == .Goto || k == .Viewport || k == .Media || k == .Set_Cookie || k == .Set_Storage || k == .Mock {
				idx += 1
				continue
			}
			break
		}
		// If all steps were setup/goto, loop the full flow.
		if idx >= len(sc.steps) {
			return 0
		}
		// If all remaining steps are passive/non-mutating (e.g. goto + expect/wait/screenshot),
		// fall back to looping the full flow so navigation/render leaks are exercised.
		all_passive := true
		for j in idx ..< len(sc.steps) {
			if !_is_passive_step_kind(sc.steps[j].kind) {
				all_passive = false
				break
			}
		}
		if all_passive {
			return 0
		}
		return idx
	}
	return 0
}

// Run Stufe 2 Browser / Web-App performance & leak profiling (Pass 1 Vitals/Metrics,
// optional Pass 2 V8 CPU Profiler, optional Pass 3 DOM/EventListener/Heap Leak Loop).
@(require_results)
run_browser_perf :: proc(
	opts: Browser_Perf_Options,
	allocator: mem.Allocator,
) -> Browser_Perf_Result {
	diags, derr := make([dynamic]Perf_Diag, 0, 8, allocator)
	if derr != .None {
		return {}
	}

	sc: runner.Scenario
	has_sc := false
	defer if has_sc {
		runner.scenario_destroy(&sc)
	}

	if len(opts.scenario_path) > 0 {
		loaded, msg, lerr := runner.load_scenario_file(opts.scenario_path, allocator)
		if lerr != .None {
			err_s := msg if len(msg) > 0 else fmt.aprintf("failed to load scenario %s", opts.scenario_path, allocator = allocator)
			_, _ = append(&diags, Perf_Diag{
				code     = DIAG_X_PERF_INVALID_TARGET,
				severity = .Error,
				target   = strings.clone(opts.scenario_path, allocator),
				message  = strings.clone(err_s, allocator),
			})
			return Browser_Perf_Result{
				target        = strings.clone(opts.scenario_path, allocator),
				ok            = false,
				error_code    = DIAG_X_PERF_INVALID_TARGET,
				error_message = err_s,
				diags         = diags[:],
				allocator     = allocator,
			}
		}
		delete(msg, allocator)
		sc = loaded
		has_sc = true
	} else if len(opts.url) == 0 {
		err_s := strings.clone("browser perf requires either a .e2e.toml scenario or --url <url>", allocator)
		_, _ = append(&diags, Perf_Diag{
			code     = DIAG_X_PERF_INVALID_TARGET,
			severity = .Error,
			message  = strings.clone(err_s, allocator),
		})
		return Browser_Perf_Result{
			ok            = false,
			error_code    = DIAG_X_PERF_INVALID_TARGET,
			error_message = err_s,
			diags         = diags[:],
			allocator     = allocator,
		}
	}

	sc_ptr: ^runner.Scenario = &sc if has_sc else nil
	target_name := ""
	if has_sc {
		target_name = strings.clone(sc.name if len(sc.name) > 0 else opts.scenario_path, allocator)
	} else {
		target_name = strings.clone(opts.url, allocator)
	}
	base_url := opts.base_url_override
	if len(base_url) == 0 {
		if has_sc && len(sc.base_url) > 0 && sc.base_url != "auto" {
			base_url = sc.base_url
		} else if len(opts.default_base_url) > 0 {
			base_url = opts.default_base_url
		} else {
			base_url = opts.url
		}
	}

	// Launch one shared headless Chrome process; each pass/run uses its own isolated BrowserContext.
	br, launch_detail, b_err := driver.browser_launch(opts.browser_opts, allocator)
	if b_err != .None {
		msg := fmt.aprintf("failed to launch browser (%s): %s", driver.driver_error_code(b_err), launch_detail, allocator = allocator)
		delete(launch_detail, allocator)
		_, _ = append(&diags, Perf_Diag{
			code     = DIAG_X_PERF_BROWSER_ERROR,
			severity = .Error,
			target   = strings.clone(target_name, allocator),
			message  = strings.clone(msg, allocator),
		})
		return Browser_Perf_Result{
			target        = target_name,
			url           = strings.clone(base_url, allocator),
			ok            = false,
			error_code    = DIAG_X_PERF_BROWSER_ERROR,
			error_message = msg,
			diags         = diags[:],
			allocator     = allocator,
		}
	}
	delete(launch_detail, allocator)
	defer driver.browser_close(br)

	// =========================================================================
	// Pass 1: Clean Flow & Render Metrics (NO CPU Profiler)
	// =========================================================================
	num_runs := opts.runs if opts.runs > 0 else 1
	durations, dur_err := make([]f64, num_runs, allocator)
	if dur_err != .None {
		delete(target_name, allocator)
		perf_diags_destroy(diags[:], allocator)
		return {}
	}

	last_vitals: Browser_Vitals
	last_metrics: Browser_Metrics_Delta
	dev_hint := ""

	for run_idx in 0 ..< num_runs {
		sess, serr := _new_perf_session(br, opts, sc_ptr, allocator)
		if serr != .None {
			delete(durations, allocator)
			delete(dev_hint, allocator)
			msg := fmt.aprintf("failed to create browser session (%s)", driver.driver_error_code(serr), allocator = allocator)
			_, _ = append(&diags, Perf_Diag{
				code     = DIAG_X_PERF_BROWSER_ERROR,
				severity = .Error,
				target   = strings.clone(target_name, allocator),
				message  = strings.clone(msg, allocator),
			})
			return Browser_Perf_Result{
				target        = target_name,
				url           = strings.clone(base_url, allocator),
				ok            = false,
				error_code    = DIAG_X_PERF_BROWSER_ERROR,
				error_message = msg,
				diags         = diags[:],
				allocator     = allocator,
			}
		}

		_install_perf_init_script(sess, allocator)
		en_cr, _ := cdp.call(sess.cdp, sess.session_id, "Performance.enable", "{}", 5000, allocator)
		cdp.call_result_destroy(&en_cr)

		before, _ := _get_cdp_perf_metrics(sess, allocator)
		t0 := time.tick_now()
		step_err, step_ok := _exec_flow_steps(
			sess,
			sc_ptr,
			opts.url,
			base_url,
			0,
			len(sc.steps) if has_sc else 0,
			opts,
			allocator,
		)
		dt_ms := f64(time.tick_since(t0)) / f64(time.Millisecond)
		if !step_ok {
			driver.session_close(sess)
			delete(durations, allocator)
			delete(dev_hint, allocator)
			_, _ = append(&diags, Perf_Diag{
				code     = DIAG_X_PERF_BROWSER_ERROR,
				severity = .Error,
				target   = strings.clone(target_name, allocator),
				message  = strings.clone(step_err, allocator),
			})
			return Browser_Perf_Result{
				target        = target_name,
				url           = strings.clone(base_url, allocator),
				ok            = false,
				error_code    = DIAG_X_PERF_BROWSER_ERROR,
				error_message = step_err,
				diags         = diags[:],
				allocator     = allocator,
			}
		}
		delete(step_err, allocator)

		v, dh := _collect_vitals_and_dev_hint(sess, allocator)
		after, _ := _get_cdp_perf_metrics(sess, allocator)
		driver.session_close(sess)

		durations[run_idx] = dt_ms
		last_vitals = v
		if len(dh) > 0 && len(dev_hint) == 0 {
			dev_hint = dh
		} else {
			delete(dh, allocator)
		}

		lc_delta := _metric_delta(before.layout_count, after.layout_count)
		ld_ms := _metric_delta(before.layout_duration, after.layout_duration) * 1000.0
		rc_delta := _metric_delta(before.recalc_style_count, after.recalc_style_count)
		rd_ms := _metric_delta(before.recalc_style_duration, after.recalc_style_duration) * 1000.0
		sd_ms := _metric_delta(before.script_duration, after.script_duration) * 1000.0
		td_ms := _metric_delta(before.task_duration, after.task_duration) * 1000.0

		last_metrics = Browser_Metrics_Delta{
			layout_count             = lc_delta,
			layout_duration_ms       = ld_ms,
			recalc_style_count       = rc_delta,
			recalc_style_duration_ms = rd_ms,
			script_duration_ms       = sd_ms,
			task_duration_ms         = td_ms,
			js_heap_used_bytes       = after.js_heap_used_size,
			nodes                    = after.nodes,
			js_event_listeners       = after.js_event_listeners,
			documents                = after.documents,
			frames                   = after.frames,
			layout_thrashing_suspect = (lc_delta >= 20.0 && ld_ms >= 16.0),
		}
	}

	stats := compute_stats(durations, allocator, 1e3)
	if len(dev_hint) > 0 {
		_, _ = append(&diags, Perf_Diag{
			code     = DIAG_X_PERF_DEV_SERVER_CAVEAT,
			severity = .Warning,
			target   = strings.clone(target_name, allocator),
			message  = fmt.aprintf("dev server detected (%s); results include unbundled dev overhead", dev_hint, allocator = allocator),
		})
	}

	// =========================================================================
	// Pass 2: Optional Browser JS CPU Profiling (--cpu)
	// =========================================================================
	has_cpu := false
	cpu_sum: CPU_Profile_Summary
	has_fatal := false
	if opts.cpu {
		sess, serr := _new_perf_session(br, opts, sc_ptr, allocator)
		if serr != .None {
			has_fatal = true
			_, _ = append(&diags, Perf_Diag{
				code     = DIAG_X_PERF_BROWSER_ERROR,
				severity = .Error,
				target   = strings.clone(target_name, allocator),
				message  = fmt.aprintf("CPU profiling pass failed to create browser session (%s)", driver.driver_error_code(serr), allocator = allocator),
			})
		} else {
			defer driver.session_close(sess)
			c1, _ := cdp.call(sess.cdp, sess.session_id, "Profiler.enable", "{}", 5000, allocator)
			cdp.call_result_destroy(&c1)
			c2, _ := cdp.call(sess.cdp, sess.session_id, "Profiler.setSamplingInterval", `{"interval":100}`, 5000, allocator)
			cdp.call_result_destroy(&c2)
			c3, _ := cdp.call(sess.cdp, sess.session_id, "Profiler.start", "{}", 5000, allocator)
			cdp.call_result_destroy(&c3)

			step_err, step_ok := _exec_flow_steps(
				sess,
				sc_ptr,
				opts.url,
				base_url,
				0,
				len(sc.steps) if has_sc else 0,
				opts,
				allocator,
			)

			stop_cr, stop_err := cdp.call(sess.cdp, sess.session_id, "Profiler.stop", "{}", 15_000, allocator)
			defer cdp.call_result_destroy(&stop_cr)
			c4, _ := cdp.call(sess.cdp, sess.session_id, "Profiler.disable", "{}", 5000, allocator)
			cdp.call_result_destroy(&c4)

			if !step_ok {
				has_fatal = true
				_, _ = append(&diags, Perf_Diag{
					code     = DIAG_X_PERF_BROWSER_ERROR,
					severity = .Error,
					target   = strings.clone(target_name, allocator),
					message  = fmt.aprintf("CPU profiling pass failed: %s", step_err, allocator = allocator),
				})
				delete(step_err, allocator)
			} else {
				delete(step_err, allocator)
				if stop_err != .None || len(stop_cr.raw_frame) == 0 {
					has_fatal = true
					_, _ = append(&diags, Perf_Diag{
						code     = DIAG_X_PERF_BROWSER_ERROR,
						severity = .Error,
						target   = strings.clone(target_name, allocator),
						message  = strings.clone("CPU profiling pass failed: Profiler.stop returned an error", allocator),
					})
				} else {
					a: arena.Arena
					if arena.init(&a, {mode = .Growing_VM, reserve_size = 16 * mem.Megabyte, commit_size = 128 * mem.Kilobyte}) == nil {
						defer arena.destroy(&a)
						if res_obj, rok := cdp.parse_result_object(&a, stop_cr.raw_frame); rok {
							top_n := opts.top_n if opts.top_n > 0 else 5
							if parsed, pok := parse_cpu_profile_object(res_obj, top_n, "", nil, allocator); pok {
								has_cpu = true
								cpu_sum = parsed
							}
						}
					}
					if !has_cpu {
						has_fatal = true
						_, _ = append(&diags, Perf_Diag{
							code     = DIAG_X_PERF_BROWSER_ERROR,
							severity = .Error,
							target   = strings.clone(target_name, allocator),
							message  = strings.clone("CPU profiling pass failed: could not parse V8 CPUProfile", allocator),
						})
					}
				}
			}
		}
	}

	// =========================================================================
	// Pass 3: Optional DOM, EventListener & JS Heap Leak Loop (--leak)
	// =========================================================================
	leak_res: Browser_Leak_Result

	if opts.leak {
		cycles := opts.leak_cycles if opts.leak_cycles > 0 else 8
		sess, serr := _new_perf_session(br, opts, sc_ptr, allocator)
		if serr != .None {
			has_fatal = true
			_, _ = append(&diags, Perf_Diag{
				code     = DIAG_X_PERF_BROWSER_ERROR,
				severity = .Error,
				target   = strings.clone(target_name, allocator),
				message  = fmt.aprintf("failed to create browser session for leak pass (%s)", driver.driver_error_code(serr), allocator = allocator),
			})
		} else {
			defer driver.session_close(sess)
			p1, _ := cdp.call(sess.cdp, sess.session_id, "Performance.enable", "{}", 5000, allocator)
			cdp.call_result_destroy(&p1)
			p2, _ := cdp.call(sess.cdp, sess.session_id, "HeapProfiler.enable", "{}", 5000, allocator)
			cdp.call_result_destroy(&p2)

			loop_start := _compute_leak_loop_start(sc_ptr, opts.leak_mode, opts.leak_from_step)
			setup_ok := true
			if has_sc && loop_start > 0 {
				serr_msg, sok := _exec_flow_steps(sess, sc_ptr, opts.url, base_url, 0, loop_start, opts, allocator)
				if !sok {
					setup_ok = false
					has_fatal = true
					_, _ = append(&diags, Perf_Diag{
						code     = DIAG_X_PERF_BROWSER_ERROR,
						severity = .Error,
						target   = strings.clone(target_name, allocator),
						message  = serr_msg,
					})
				} else {
					delete(serr_msg, allocator)
				}
			}

			if setup_ok {
				heap_s, h_err := make([]f64, cycles, allocator)
				nodes_s, n_err := make([]f64, cycles, allocator)
				list_s, l_err := make([]f64, cycles, allocator)
				docs_s, d_err := make([]f64, cycles, allocator)
				frms_s, f_err := make([]f64, cycles, allocator)
				if h_err == .None && n_err == .None && l_err == .None && d_err == .None && f_err == .None {
					loop_ok := true
					total_cycles := 2 + cycles
					for c in 0 ..< total_cycles {
						lerr_msg, lok := _exec_flow_steps(
							sess,
							sc_ptr,
							opts.url,
							base_url,
							loop_start,
							len(sc.steps) if has_sc else 0,
							opts,
							allocator,
						)
						if !lok {
							loop_ok = false
							has_fatal = true
							_, _ = append(&diags, Perf_Diag{
								code     = DIAG_X_PERF_BROWSER_ERROR,
								severity = .Error,
								target   = strings.clone(target_name, allocator),
								message  = lerr_msg,
							})
							break
						}
						delete(lerr_msg, allocator)

						// Double HeapProfiler.collectGarbage before reading metrics!
						gc1, _ := cdp.call(sess.cdp, sess.session_id, "HeapProfiler.collectGarbage", "{}", 10_000, allocator)
						cdp.call_result_destroy(&gc1)
						gc2, _ := cdp.call(sess.cdp, sess.session_id, "HeapProfiler.collectGarbage", "{}", 10_000, allocator)
						cdp.call_result_destroy(&gc2)

						if c >= 2 {
							snap, _ := _get_cdp_perf_metrics(sess, allocator)
							idx := c - 2
							heap_s[idx] = snap.js_heap_used_size
							nodes_s[idx] = snap.nodes
							list_s[idx] = snap.js_event_listeners
							docs_s[idx] = snap.documents
							frms_s[idx] = snap.frames
						}
					}

					if loop_ok {
						heap_ols := ols_regression(heap_s)
						nodes_ols := ols_regression(nodes_s)
						list_ols := ols_regression(list_s)

						heap_suspect, dom_suspect, list_suspect := _classify_browser_leaks(heap_ols, nodes_ols, list_ols)
						any_leak := heap_suspect || dom_suspect || list_suspect

						leak_res = Browser_Leak_Result{
							ran                   = true,
							cycles                = cycles,
							heap_series           = heap_s,
							nodes_series          = nodes_s,
							listeners_series      = list_s,
							documents_series      = docs_s,
							frames_series         = frms_s,
							heap_ols              = heap_ols,
							nodes_ols             = nodes_ols,
							listeners_ols         = list_ols,
							heap_leak_suspect     = heap_suspect,
							dom_leak_suspect      = dom_suspect,
							listener_leak_suspect = list_suspect,
							leak_suspect          = any_leak,
						}

						if any_leak {
							sev := Perf_Diag_Severity.Error if opts.fail_on_leak else .Warning
							if opts.fail_on_leak {
								has_fatal = true
							}
							_, _ = append(&diags, Perf_Diag{
								code     = DIAG_X_PERF_LEAK_SUSPECT,
								severity = sev,
								target   = strings.clone(target_name, allocator),
								message  = fmt.aprintf(
									"browser leak suspect (heap=%v +%.1f KB/cyc, dom=%v +%.1f nodes/cyc, listeners=%v +%.1f/cyc)",
									heap_suspect,
									heap_ols.slope / 1024.0,
									dom_suspect,
									nodes_ols.slope,
									list_suspect,
									list_ols.slope,
									allocator = allocator,
								),
							})
						}
					} else {
						delete(heap_s, allocator)
						delete(nodes_s, allocator)
						delete(list_s, allocator)
						delete(docs_s, allocator)
						delete(frms_s, allocator)
					}
				} else {
					delete(heap_s, allocator)
					delete(nodes_s, allocator)
					delete(list_s, allocator)
					delete(docs_s, allocator)
					delete(frms_s, allocator)
				}
			}
		}
	}

	return Browser_Perf_Result{
		target          = target_name,
		url             = strings.clone(base_url, allocator),
		ok              = !has_fatal,
		runs            = num_runs,
		duration_ms_arr = durations,
		stats           = stats,
		vitals          = last_vitals,
		metrics         = last_metrics,
		has_cpu         = has_cpu,
		cpu             = cpu_sum,
		leak            = leak_res,
		dev_server_hit  = len(dev_hint) > 0,
		dev_server_hint = dev_hint,
		diags           = diags[:],
		allocator       = allocator,
	}
}

// Convert a `Browser_Perf_Result` into a `Baseline_Record` for SQLite save/compare.
@(require_results)
browser_result_to_baseline_record :: proc(
	r: ^Browser_Perf_Result,
	allocator: mem.Allocator,
) -> Baseline_Record {
	if r == nil {
		return {}
	}
	// Convert ms durations to ns so stored units are uniform across node and e2e records.
	samples_ns, err := make([]f64, len(r.duration_ms_arr), allocator)
	if err == .None {
		for v, i in r.duration_ms_arr {
			samples_ns[i] = v * 1e6
		}
	}
	hot_json := format_hotspots_json_array(r.cpu.hotspots if r.has_cpu else nil, allocator)
	met_json := fmt.aprintf(
		`{{"lcp_ms":%.2f,"fcp_ms":%.2f,"cls":%.4f,"tbt_ms":%.2f,"layout_count":%.0f,"layout_ms":%.2f,"nodes":%.0f,"listeners":%.0f}}`,
		r.vitals.lcp_ms,
		r.vitals.fcp_ms,
		r.vitals.cls,
		r.vitals.tbt_ms,
		r.metrics.layout_count,
		r.metrics.layout_duration_ms,
		r.metrics.nodes,
		r.metrics.js_event_listeners,
		allocator = allocator,
	)
	return Baseline_Record{
		target             = strings.clone(r.target, allocator),
		kind               = strings.clone("e2e", allocator),
		p50_ns             = r.stats.p50 * 1e6,
		p95_ns             = r.stats.p95 * 1e6,
		p99_ns             = r.stats.p99 * 1e6,
		mean_ns            = r.stats.mean * 1e6,
		cv_pct             = r.stats.cv_pct,
		ops_per_sec        = r.stats.ops_per_sec,
		alloc_bytes_per_op = r.metrics.js_heap_used_bytes,
		gc_pct             = r.cpu.gc_pct if r.has_cpu else 0.0,
		leak_slope         = r.leak.heap_ols.slope if r.leak.ran else 0.0,
		leak_suspect       = r.leak.leak_suspect,
		samples            = samples_ns,
		hotspots_json      = hot_json,
		metrics_json       = met_json,
	}
}
