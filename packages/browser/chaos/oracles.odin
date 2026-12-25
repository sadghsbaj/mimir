#+vet explicit-allocators
package browser_chaos

import "core:fmt"
import "core:math"
import "core:mem"
import "core:strings"
import "core:time"
import cdp "mimir_browser:cdp"
import driver "mimir_browser:driver"
import runner "mimir_browser:runner"

Oracle_Baseline :: struct {
	captured:      bool,
	had_content:   bool,
	scroll_locked: bool,
	overflow_x:    bool,
	had_busy:      bool,
}

Oracle_Hit :: struct {
	code:       string,
	severity:   string, // "error" or "warning"
	detail:     string,
	url:        string,
	allocator:  mem.Allocator,
}

oracle_hit_destroy :: proc(h: ^Oracle_Hit) {
	if h == nil || h.allocator.procedure == nil {
		return
	}
	a := h.allocator
	delete(h.code, a)
	delete(h.severity, a)
	delete(h.detail, a)
	delete(h.url, a)
	h^ = {}
}

Oracle_Check_Flags :: struct {
	check_overflow:   bool,
	check_dup_post:   bool,
	dup_since_seq:    u64,
	check_stuck_busy: bool,
	stuck_busy_ms:    int,
}

Oracle_Context :: struct {
	session:                    ^driver.Session,
	baseline:                   Oracle_Baseline,
	duplicate_post_policy:      Duplicate_Post_Policy,
	duplicate_post_window_ms:   int,
	ignore_console_errors:      []string,
	ignore_network_urls:        []string,
	ignore_duplicate_post_urls: []string,
	net_interceptor:            ^Net_Fault_Interceptor,
	telemetry_baseline:         driver.Tab_Telemetry_Baseline,
	has_telemetry_baseline:     bool,
	allocator:                  mem.Allocator,
}

oracle_context_destroy :: proc(oc: ^Oracle_Context) {
	if oc == nil {
		return
	}
	if oc.has_telemetry_baseline {
		driver.telemetry_baseline_destroy(&oc.telemetry_baseline)
		oc.has_telemetry_baseline = false
	}
}

// Install XSS canary before first document navigation and enable zero-overhead CDP chaos telemetry.
oracle_init_session :: proc(s: ^driver.Session, allocator: mem.Allocator) {
	if s == nil || s.cdp == nil {
		return
	}
	cdp.set_chaos_telemetry(s.cdp, true)
	res, _ := cdp.call(
		s.cdp,
		s.session_id,
		"Page.addScriptToEvaluateOnNewDocument",
		`{"source":"window.__mimirXss = false;"}`,
		3000,
		allocator,
	)
	cdp.call_result_destroy(&res)
	if v, err := driver.eval_string(s, "(window.__mimirXss = false, 'ok')", allocator, 2000); err == .None {
		delete(v, allocator)
	}
}

oracle_teardown_session :: proc(s: ^driver.Session) {
	if s != nil && s.cdp != nil {
		cdp.set_chaos_telemetry(s.cdp, false)
	}
}

// JS snippet that returns `"1"` if the page currently has visible content, `"0"` if blank.
@(private = "file")
JS_HAS_CONTENT :: `(() => {
	if (!document.body) return '0';
	if ((document.body.innerText || '').trim().length > 0) return '1';
	const els = document.querySelectorAll('canvas,svg,img,video,button,input,a');
	for (let i = 0; i < els.length; i++) {
		const r = els[i].getBoundingClientRect();
		if (r.width > 0 && r.height > 0) {
			const cs = getComputedStyle(els[i]);
			if (cs.visibility !== 'hidden' && cs.display !== 'none' && parseFloat(cs.opacity || '1') > 0) return '1';
		}
	}
	return '0';
})()`

// JS snippet that returns `"1"` ONLY if document is complete, not busy/loading, AND completely empty.
@(private = "file")
JS_IS_WHITE_SCREEN :: `(() => {
	if (document.readyState !== 'complete') return '0';
	if (!document.body) return '1';
	const busy = document.querySelectorAll('[aria-busy="true"],[role="progressbar"],[role="status"]');
	for (let i = 0; i < busy.length; i++) {
		const r = busy[i].getBoundingClientRect();
		if (r.width > 0 && r.height > 0) {
			const cs = getComputedStyle(busy[i]);
			if (cs.display !== 'none' && cs.visibility !== 'hidden') return '0';
		}
	}
	if ((document.body.innerText || '').trim().length > 0) return '0';
	const els = document.querySelectorAll('canvas,svg,img,video,button,input,a');
	for (let i = 0; i < els.length; i++) {
		const r = els[i].getBoundingClientRect();
		if (r.width > 0 && r.height > 0) {
			const cs = getComputedStyle(els[i]);
			if (cs.visibility !== 'hidden' && cs.display !== 'none' && parseFloat(cs.opacity || '1') > 0) return '0';
		}
	}
	return '1';
})()`

// JS snippet that returns `"1"` if body/html is scroll-locked or inert WITHOUT any visible modal/overlay or app-shell scroller.
@(private = "file")
JS_IS_STUCK_SCROLL_LOCK :: `(() => {
	const html = document.documentElement;
	const body = document.body;
	if (!html || !body) return '0';
	const bcs = getComputedStyle(body);
	const hcs = getComputedStyle(html);
	const interactionBlocked =
		bcs.pointerEvents === 'none' ||
		body.inert === true ||
		body.hasAttribute('inert');
	const scrollLocked =
		bcs.overflowY === 'hidden' ||
		hcs.overflowY === 'hidden' ||
		bcs.position === 'fixed';
	if (!interactionBlocked && !scrollLocked) return '0';

	const isVis = (el) => {
		if (!el) return false;
		const cs = getComputedStyle(el);
		if (cs.display === 'none' || cs.visibility === 'hidden' || parseFloat(cs.opacity || '1') <= 0) return false;
		const r = el.getBoundingClientRect();
		return r.width > 0 && r.height > 0;
	};
	const modals = document.querySelectorAll('dialog[open],[role="dialog"],[aria-modal="true"],[role="menu"]');
	for (let i = 0; i < modals.length; i++) {
		if (isVis(modals[i])) return '0';
	}
	const vpArea = Math.max(1, window.innerWidth * window.innerHeight);
	const isOverlayOrAppShell = (el) => {
		if (!el || el.nodeType !== 1) return false;
		const cs = getComputedStyle(el);
		if (cs.display === 'none' || cs.visibility === 'hidden' || parseFloat(cs.opacity || '1') <= 0) return false;
		const r = el.getBoundingClientRect();
		if (r.width * r.height <= vpArea * 0.25) return false;
		if (cs.position === 'fixed') {
			const z = parseInt(cs.zIndex || '0', 10);
			if (Number.isFinite(z) && z >= 10) return true;
		}
		if (!interactionBlocked && (cs.overflowY === 'auto' || cs.overflowY === 'scroll') && el.scrollHeight > el.clientHeight) {
			return true;
		}
		return false;
	};
	// Always inspect direct children of <body> and their first-level children before the 500-node cap
	// so portaled drawers/modals appended at the end of <body> are never missed.
	const bodyKids = body.children;
	for (let i = 0; i < bodyKids.length; i++) {
		const child = bodyKids[i];
		if (isOverlayOrAppShell(child)) return '0';
		const grandKids = child.children;
		for (let j = 0; j < grandKids.length; j++) {
			if (isOverlayOrAppShell(grandKids[j])) return '0';
		}
	}
	const all = body.querySelectorAll('*');
	for (let i = 0; i < all.length && i < 500; i++) {
		if (isOverlayOrAppShell(all[i])) return '0';
	}
	return '1';
})()`

// JS snippet that returns `"1"` if any visible `[aria-busy="true"]` element is currently rendered.
@(private = "file")
JS_HAS_VISIBLE_ARIA_BUSY :: `(() => {
	if (document.readyState !== 'complete' || !document.body) return '0';
	const els = document.querySelectorAll('[aria-busy="true"]');
	for (let i = 0; i < els.length; i++) {
		const el = els[i];
		const cs = getComputedStyle(el);
		if (cs.display === 'none' || cs.visibility === 'hidden' || parseFloat(cs.opacity || '1') <= 0) continue;
		const r = el.getBoundingClientRect();
		if (r.width > 0 && r.height > 0) return '1';
	}
	return '0';
})()`

// Capture page baseline once after initial navigation so differential oracles have zero false positives.
oracle_capture_baseline :: proc(oc: ^Oracle_Context, allocator: mem.Allocator) {
	if oc == nil || oc.session == nil {
		return
	}
	had_content := false
	if v, err := driver.eval_string(oc.session, JS_HAS_CONTENT, allocator, 2000); err == .None {
		had_content = (v == "1")
		delete(v, allocator)
	}
	scroll_locked := false
	if v, err := driver.eval_string(oc.session, JS_IS_STUCK_SCROLL_LOCK, allocator, 2000); err == .None {
		scroll_locked = (v == "1")
		delete(v, allocator)
	}
	overflow_x := false
	if ok_ov, ov_det, ov_err := driver.check_no_overflow(oc.session, "", "x", 2000, allocator); ov_err == .None {
		overflow_x = !ok_ov
		delete(ov_det, allocator)
	} else {
		delete(ov_det, allocator)
	}
	had_busy := false
	if v, err := driver.eval_string(oc.session, JS_HAS_VISIBLE_ARIA_BUSY, allocator, 2000); err == .None {
		had_busy = (v == "1")
		delete(v, allocator)
	}
	oc.baseline = Oracle_Baseline{
		captured      = true,
		had_content   = had_content,
		scroll_locked = scroll_locked,
		overflow_x    = overflow_x,
		had_busy      = had_busy,
	}
}

@(require_results)
is_mutating_method :: proc "contextless" (method: string) -> bool {
	return method == "POST" || method == "PUT" || method == "PATCH"
}

// Pure unit-testable duplicate-POST detector:
//   - Requires R1.request_id != R2.request_id (excludes 307/308 redirects!)
//   - Requires same POST|PUT|PATCH method, URL, post_data_hash, and post_data_len (excludes distinct GraphQL bodies!)
//   - Requires |R2.timestamp_ms - R1.timestamp_ms| <= window_ms
//   - Respects ignore_network_urls and ignore_duplicate_post_urls
@(require_results)
detect_duplicate_post :: proc(
	entries: []cdp.Network_Entry,
	window_ms: int,
	ignore_network_urls: []string = nil,
	ignore_duplicate_post_urls: []string = nil,
) -> (found: bool, method: string, url: string, delta_ms: f64) {
	eff_win := f64(window_ms if window_ms > 0 else DEFAULT_DUPLICATE_POST_WINDOW)
	for i in 0 ..< len(entries) {
		r1 := entries[i]
		if !is_mutating_method(r1.method) || len(r1.url) == 0 {
			continue
		}
		if runner.matches_any_ignore_pattern(r1.url, ignore_network_urls) ||
		   runner.matches_any_ignore_pattern(r1.url, ignore_duplicate_post_urls) {
			continue
		}
		for j in i + 1 ..< len(entries) {
			r2 := entries[j]
			if r1.request_id == r2.request_id {
				continue
			}
			if r1.method != r2.method || r1.url != r2.url {
				continue
			}
			if r1.post_data_hash != r2.post_data_hash || r1.post_data_len != r2.post_data_len {
				continue
			}
			dt := math.abs(r2.timestamp_ms - r1.timestamp_ms)
			if dt <= eff_win {
				return true, r1.method, r1.url, dt
			}
		}
	}
	return false, "", "", 0
}

// Run all hard chaos oracles (and optional differential overflow / duplicate-post checks).
// Returns `(hit, has_hit)` where `hit.severity` is `"error"` or `"warning"`.
@(require_results)
oracle_check :: proc(
	oc: ^Oracle_Context,
	flags: Oracle_Check_Flags,
	allocator: mem.Allocator,
) -> (Oracle_Hit, bool) {
	if oc == nil || oc.session == nil {
		return {}, false
	}
	s := oc.session
	page_url := ""
	if u, uerr := driver.current_url(s, allocator); uerr == .None {
		page_url = u
	}
	defer delete(page_url, allocator)

	// 1. XSS canary (`X9482`) — highest priority, zero false positives.
	if v, err := driver.eval_string(s, "Boolean(window.__mimirXss)", allocator, 2000); err == .None {
		is_xss := (v == "true")
		delete(v, allocator)
		if is_xss {
			return Oracle_Hit{
				code      = clone_str(DIAG_X_CHAOS_XSS, allocator),
				severity  = clone_str("error", allocator),
				detail    = clone_str("XSS canary triggered: window.__mimirXss === true", allocator),
				url       = clone_str(page_url, allocator),
				allocator = allocator,
			}, true
		}
	}

	// 2. Uncaught JS exceptions, console.error (`X9480`), and unexpected HTTP 5xx (`X9481`).
	base_ptr := &oc.telemetry_baseline if oc.has_telemetry_baseline else nil
	con, exs, net_errs := driver.collect_session_telemetry_since(s, base_ptr, allocator)
	defer cdp.console_snapshot_destroy(con, allocator)
	defer cdp.exception_snapshot_destroy(exs, allocator)
	defer cdp.network_snapshot_destroy(net_errs, allocator)

	for ex in exs {
		if runner.matches_any_ignore_pattern(ex.text, oc.ignore_console_errors) {
			continue
		}
		det := fmt.aprintf("uncaught exception: %s", ex.text, allocator = allocator)
		return Oracle_Hit{
			code      = clone_str(DIAG_X_CHAOS_EXCEPTION, allocator),
			severity  = clone_str("error", allocator),
			detail    = det,
			url       = clone_str(page_url, allocator),
			allocator = allocator,
		}, true
	}

	for ne in net_errs {
		if ne.status < 500 {
			continue
		}
		if runner.matches_any_ignore_pattern(ne.url, oc.ignore_network_urls) {
			continue
		}
		if net_fault_is_injected_503_request(oc.net_interceptor, ne.request_id, ne.url, ne.status) {
			continue
		}
		det := fmt.aprintf("server 5xx: %s %s status=%d", ne.method, ne.url, ne.status, allocator = allocator)
		return Oracle_Hit{
			code      = clone_str(DIAG_X_CHAOS_SERVER_5XX, allocator),
			severity  = clone_str("error", allocator),
			detail    = det,
			url       = clone_str(page_url, allocator),
			allocator = allocator,
		}, true
	}

	for ce in con {
		if ce.level != "error" {
			continue
		}
		if runner.is_console_entry_ignored(ce, oc.ignore_console_errors, oc.ignore_network_urls) {
			continue
		}
		// Suppress Chrome's mirrored Log.entryAdded(source="network") line for chaos-injected 503s!
		if net_fault_is_injected_503_console(oc.net_interceptor, ce) {
			continue
		}
		// Suppress Chrome's mirrored Log.entryAdded(source="network") for 4xx/5xx responses and blocked requests:
		// 5xx responses are routed exclusively through X9481 (respecting injected-503 suppression and ignore_network_urls);
		// app-level console.error still has source != "network".
		if ce.source == "network" &&
		   (strings.contains(ce.text, "status of 4") ||
		    strings.contains(ce.text, "status of 5") ||
		    strings.contains(ce.text, "net::ERR_BLOCKED_BY_CLIENT")) {
			continue
		}
		det := fmt.aprintf("console.error: %s", ce.text, allocator = allocator)
		return Oracle_Hit{
			code      = clone_str(DIAG_X_CHAOS_EXCEPTION, allocator),
			severity  = clone_str("error", allocator),
			detail    = det,
			url       = clone_str(page_url, allocator),
			allocator = allocator,
		}, true
	}

	// 3. Duplicate mutating POST/PUT/PATCH (`X9483`) when requested and policy != .Off.
	if flags.check_dup_post && oc.duplicate_post_policy != .Off {
		all_net := cdp.session_network_all_since(s.cdp, s.session_id, flags.dup_since_seq, allocator)
		defer cdp.network_snapshot_destroy(all_net, allocator)
		if found, mth, dup_url, dt_ms := detect_duplicate_post(
			all_net,
			oc.duplicate_post_window_ms,
			oc.ignore_network_urls,
			oc.ignore_duplicate_post_urls,
		); found {
			sev := "warning" if oc.duplicate_post_policy == .Warn else "error"
			det := fmt.aprintf("duplicate %s %s within %.0fms", mth, dup_url, dt_ms, allocator = allocator)
			return Oracle_Hit{
				code      = clone_str(DIAG_X_CHAOS_DUPLICATE_POST, allocator),
				severity  = clone_str(sev, allocator),
				detail    = det,
				url       = clone_str(page_url, allocator),
				allocator = allocator,
			}, true
		}
	}

	// 4. White-screen collapse (`X9484`) — ONLY if baseline had content + no held chaos requests + persists after 300ms settle!
	if oc.baseline.captured && oc.baseline.had_content && !net_fault_has_held_requests(oc.net_interceptor) {
		if v1, err1 := driver.eval_string(s, JS_IS_WHITE_SCREEN, allocator, 2000); err1 == .None {
			blank1 := (v1 == "1")
			delete(v1, allocator)
			if blank1 {
				time.sleep(300 * time.Millisecond)
				if !net_fault_has_held_requests(oc.net_interceptor) {
					if v2, err2 := driver.eval_string(s, JS_IS_WHITE_SCREEN, allocator, 2000); err2 == .None {
						blank2 := (v2 == "1")
						delete(v2, allocator)
						if blank2 {
							return Oracle_Hit{
								code      = clone_str(DIAG_X_CHAOS_WHITE_SCREEN, allocator),
								severity  = clone_str("error", allocator),
								detail    = clone_str("white-screen collapse: previously rendered page became empty", allocator),
								url       = clone_str(page_url, allocator),
								allocator = allocator,
							}, true
						}
					}
				}
			}
		}
	}

	// 5. Stuck scroll-lock / inert body (`X9485`) — ONLY if baseline was unlocked + persists after 250ms settle!
	if oc.baseline.captured && !oc.baseline.scroll_locked {
		if v1, err1 := driver.eval_string(s, JS_IS_STUCK_SCROLL_LOCK, allocator, 2000); err1 == .None {
			locked1 := (v1 == "1")
			delete(v1, allocator)
			if locked1 {
				time.sleep(250 * time.Millisecond)
				if v2, err2 := driver.eval_string(s, JS_IS_STUCK_SCROLL_LOCK, allocator, 2000); err2 == .None {
					locked2 := (v2 == "1")
					delete(v2, allocator)
					if locked2 {
						return Oracle_Hit{
							code      = clone_str(DIAG_X_CHAOS_SCROLL_LOCK, allocator),
							severity  = clone_str("error", allocator),
							detail    = clone_str("stuck scroll-lock/inert body without visible modal or overlay", allocator),
							url       = clone_str(page_url, allocator),
							allocator = allocator,
						}, true
					}
				}
			}
		}
	}

	// 6. Differential horizontal overflow (`X9486`) — ONLY if baseline had no horizontal overflow!
	if flags.check_overflow && (!oc.baseline.captured || !oc.baseline.overflow_x) {
		ok_ov, ov_det, ov_err := driver.check_no_overflow(s, "", "x", 2000, allocator)
		if ov_err == .None && !ok_ov {
			det := ov_det
			if len(det) == 0 {
				det = clone_str("differential horizontal overflow introduced", allocator)
			}
			return Oracle_Hit{
				code      = clone_str(DIAG_X_CHAOS_OVERFLOW, allocator),
				severity  = clone_str("error", allocator),
				detail    = det,
				url       = clone_str(page_url, allocator),
				allocator = allocator,
			}, true
		}
		delete(ov_det, allocator)
	}

	// 7. Stuck loading indicator (`X9489`) — ONLY when requested (e.g. after network fault injection),
	// baseline was NOT busy, no chaos/mock requests are held, AND a visible `[aria-busy="true"]`
	// persists continuously beyond `stuck_busy_ms` after network idle! Zero-ms fast path on clean apps.
	if flags.check_stuck_busy &&
	   (!oc.baseline.captured || !oc.baseline.had_busy) &&
	   !net_fault_has_held_requests(oc.net_interceptor) &&
	   !driver.mock_has_pending_delayed(s) {
		if v1, err1 := driver.eval_string(s, JS_HAS_VISIBLE_ARIA_BUSY, allocator, 2000); err1 == .None {
			busy1 := (v1 == "1")
			delete(v1, allocator)
			if busy1 {
				// First allow any legitimate in-flight network requests to settle (up to 1000ms).
				_ = driver.wait_for_network_idle(s, 150, 1000)
				if !net_fault_has_held_requests(oc.net_interceptor) &&
				   !driver.mock_has_pending_delayed(s) &&
				   cdp.session_is_network_idle(s.cdp, s.session_id, 100) {
					thresh_ms := flags.stuck_busy_ms if flags.stuck_busy_ms > 0 else DEFAULT_STUCK_BUSY_MS
					deadline := time.Tick{_nsec = time.tick_now()._nsec + i64(thresh_ms) * i64(time.Millisecond)}
					stayed_busy := true
					for {
						if net_fault_has_held_requests(oc.net_interceptor) ||
						   driver.mock_has_pending_delayed(s) ||
						   !cdp.session_is_network_idle(s.cdp, s.session_id, 100) {
							stayed_busy = false
							break
						}
						v2, err2 := driver.eval_string(s, JS_HAS_VISIBLE_ARIA_BUSY, allocator, 2000)
						if err2 != .None {
							stayed_busy = false
							break
						}
						still_busy := (v2 == "1")
						delete(v2, allocator)
						if !still_busy {
							stayed_busy = false
							break
						}
						if time.tick_now()._nsec >= deadline._nsec {
							break
						}
						time.sleep(100 * time.Millisecond)
					}
					if stayed_busy {
						return Oracle_Hit{
							code      = clone_str(DIAG_X_CHAOS_STUCK_BUSY, allocator),
							severity  = clone_str("error", allocator),
							detail    = clone_str(`stuck loading indicator: visible [aria-busy="true"] did not clear after network idle`, allocator),
							url       = clone_str(page_url, allocator),
							allocator = allocator,
						}, true
					}
				}
			}
		}
	}

	return {}, false
}
