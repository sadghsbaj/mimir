#+vet explicit-allocators
package browser_chaos

import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:time"
import "mimir:arena"
import json "../../json"
import cdp "mimir_browser:cdp"
import driver "mimir_browser:driver"

BUILTIN_EXPLORER_IGNORE_SELECTORS :: [5]string{
	"[data-destructive]",
	"[data-chaos-ignore]",
	"a[href*='logout']",
	"a[href*='signout']",
	"button[type='reset']",
}

@(private = "file")
fnv1a_64_str :: proc "contextless" (h: u64, s: string) -> u64 {
	out := h
	for i in 0 ..< len(s) {
		out ~= u64(s[i])
		out *= 1099511628211
	}
	return out
}

// Pure deterministic UI state hash: `pathname + "#" + hash + sorted(role:name)` via FNV-1a 64-bit.
@(require_results)
compute_state_hash :: proc(
	pathname: string,
	hash_frag: string,
	controls: []string,
	allocator: mem.Allocator,
) -> u64 {
	h: u64 = 14695981039346656037
	h = fnv1a_64_str(h, pathname)
	h = fnv1a_64_str(h, "#")
	h = fnv1a_64_str(h, hash_frag)
	h = fnv1a_64_str(h, "\n")

	if len(controls) == 0 {
		return h
	}
	sorted, err := make([]string, len(controls), allocator)
	if err != .None {
		for c in controls {
			h = fnv1a_64_str(h, c)
			h = fnv1a_64_str(h, "\n")
		}
		return h
	}
	defer delete(sorted, allocator)
	copy(sorted, controls)
	slice.sort(sorted)
	for c in sorted {
		h = fnv1a_64_str(h, c)
		h = fnv1a_64_str(h, "\n")
	}
	return h
}

// Coverage-guided action weight: `100 / (1 + visits^2)` favors unexplored controls deterministically.
@(require_results)
action_weight :: proc "contextless" (visits: int) -> f64 {
	v := visits if visits > 0 else 0
	return 100.0 / f64(1 + v * v)
}

@(require_results)
weighted_pick_index :: proc "contextless" (weights: []f64, r: ^Rng) -> int {
	if len(weights) <= 1 {
		return 0
	}
	total := 0.0
	for w in weights {
		if w > 0 {
			total += w
		}
	}
	if total <= 0 {
		return rng_intn(r, len(weights))
	}
	target := rng_float01(r) * total
	acc := 0.0
	for w, i in weights {
		if w > 0 {
			acc += w
			if target <= acc {
				return i
			}
		}
	}
	return len(weights) - 1
}

@(private = "file")
Explorer_Control_Info :: struct {
	skip:              bool,
	portable_selector: string,
	kind:              string, // "click", "textbox", "checkbox", "select"
	select_value:      string,
	can_dblclick:      bool,
	allocator:         mem.Allocator,
}

@(private = "file")
explorer_control_info_destroy :: proc(ci: ^Explorer_Control_Info) {
	if ci == nil || ci.allocator.procedure == nil {
		return
	}
	a := ci.allocator
	delete(ci.portable_selector, a)
	delete(ci.kind, a)
	delete(ci.select_value, a)
	ci^ = {}
}

// Single JS inspector on a resolved DOM node:
// 1. Enforces built-in + user ignore_selectors and same-origin link guard.
// 2. Synthesizes portable selector in priority: testid > #id > role=R[name="N"] > CSS path.
// 3. Classifies control kind and double-click eligibility.
@(private = "file")
JS_INSPECT_CONTROL :: `function(ignoreSels, allowedOrigin, testidAttr, axRole, axName) {
	const el = this;
	if (!el || !el.tagName || el.disabled || el.getAttribute('aria-disabled') === 'true') {
		return { skip: true };
	}
	if (Array.isArray(ignoreSels)) {
		for (let i = 0; i < ignoreSels.length; i++) {
			const sel = ignoreSels[i];
			if (!sel) continue;
			try { if (el.closest(sel)) return { skip: true }; } catch (_) {}
		}
	}
	const anchor = el.closest('a[href]');
	if (anchor && allowedOrigin) {
		const rawHref = anchor.getAttribute('href') || '';
		if (rawHref && !rawHref.startsWith('#') && !rawHref.startsWith('javascript:')) {
			try {
				const u = new URL(anchor.href, window.location.href);
				if ((u.protocol === 'http:' || u.protocol === 'https:') && u.origin.toLowerCase() !== allowedOrigin.toLowerCase()) {
					return { skip: true };
				}
			} catch (_) {}
		}
	}

	const tag = el.tagName.toLowerCase();
	const typeAttr = (el.getAttribute('type') || '').toLowerCase();
	const roleAttr = (el.getAttribute('role') || axRole || '').toLowerCase();

	let kind = 'click';
	let selectVal = '';
	if (tag === 'textarea' || (tag === 'input' && ['text','email','search','url','tel','password','number',''].includes(typeAttr))) {
		kind = 'textbox';
	} else if (tag === 'input' && (typeAttr === 'checkbox' || typeAttr === 'radio')) {
		kind = 'checkbox';
	} else if (roleAttr === 'switch' || roleAttr === 'checkbox' || roleAttr === 'radio') {
		kind = 'checkbox';
	} else if (tag === 'select') {
		kind = 'select';
		for (let i = 0; i < el.options.length; i++) {
			if (!el.options[i].disabled && el.options[i].value !== el.value) {
				selectVal = el.options[i].value;
				break;
			}
		}
	}

	const isToggle = el.hasAttribute('aria-pressed') || el.hasAttribute('aria-expanded') || el.hasAttribute('aria-haspopup') ||
		tag === 'summary' || tag === 'label' || kind !== 'click';
	const canDbl = !isToggle && !el.closest('[data-chaos-no-dblclick]') &&
		(tag === 'button' || roleAttr === 'button' || (tag === 'input' && (typeAttr === 'submit' || typeAttr === 'button')));

	// Portable selector synthesis: testid > #id > role=R[name="N"] > CSS path
	let selector = '';
	const tidAttr = testidAttr || 'data-testid';
	const tid = el.getAttribute(tidAttr);
	if (tid && tid.trim().length > 0 && !tid.includes('"') && !tid.includes('\n')) {
		selector = 'testid=' + tid.trim();
	} else if (el.id && /^[A-Za-z_][A-Za-z0-9_-]*$/.test(el.id)) {
		try {
			if (document.querySelectorAll('#' + CSS.escape(el.id)).length === 1) {
				selector = '#' + el.id;
			}
		} catch (_) {}
	}
	if (!selector && axRole && axName && axName.length > 0 && axName.length <= 60 && !axName.includes('"') && !axName.includes('\n')) {
		selector = 'role=' + axRole + '[name="' + axName + '"]';
	}
	if (!selector) {
		const parts = [];
		let cur = el;
		for (let d = 0; cur && cur.nodeType === 1 && cur !== document.body && d < 6; d++) {
			const ctag = cur.tagName.toLowerCase();
			if (cur.id && /^[A-Za-z_][A-Za-z0-9_-]*$/.test(cur.id)) {
				parts.unshift('#' + cur.id);
				break;
			}
			let nth = 1;
			let sib = cur.previousElementSibling;
			while (sib) {
				if (sib.tagName === cur.tagName) nth++;
				sib = sib.previousElementSibling;
			}
			parts.unshift(ctag + ':nth-of-type(' + nth + ')');
			cur = cur.parentElement;
		}
		selector = parts.join(' > ') || tag;
	}

	return {
		skip: false,
		selector: selector,
		kind: kind,
		select_value: selectVal,
		can_dblclick: canDbl
	};
}`

@(private = "file", require_results)
inspect_ref_control :: proc(
	s: ^driver.Session,
	ref_id: string,
	ax_role: string,
	ax_name: string,
	ignore_selectors: []string,
	allowed_origin: string,
	testid_attr: string,
	allocator: mem.Allocator,
) -> (Explorer_Control_Info, bool) {
	resolved, rerr := driver.resolve_locator_target(s, ref_id, allocator)
	if rerr != .None {
		driver.resolved_target_object_destroy(&resolved)
		return {}, false
	}
	defer {
		driver.release_step_objects_on(s, resolved.owner_session_id)
		driver.resolved_target_object_destroy(&resolved)
	}

	w: cdp.JSON_Writer
	if cdp.jw_init(&w, 1024, allocator) != .None {
		return {}, false
	}
	defer cdp.jw_destroy(&w)

	cdp.jw_begin_object(&w)
	cdp.jw_kv_string(&w, "objectId", resolved.object_id)
	cdp.jw_kv_string(&w, "functionDeclaration", JS_INSPECT_CONTROL)
	cdp.jw_key(&w, "arguments")
	cdp.jw_begin_array(&w)
	// arg 0: ignoreSels
	cdp.jw_begin_object(&w)
	cdp.jw_key(&w, "value")
	cdp.jw_begin_array(&w)
	for ig in BUILTIN_EXPLORER_IGNORE_SELECTORS {
		cdp.jw_string_val(&w, ig)
	}
	for ig in ignore_selectors {
		cdp.jw_string_val(&w, ig)
	}
	cdp.jw_end_array(&w)
	cdp.jw_end_object(&w)
	// arg 1: allowedOrigin
	cdp.jw_begin_object(&w)
	cdp.jw_kv_string(&w, "value", allowed_origin)
	cdp.jw_end_object(&w)
	// arg 2: testidAttr
	cdp.jw_begin_object(&w)
	cdp.jw_kv_string(&w, "value", testid_attr)
	cdp.jw_end_object(&w)
	// arg 3: axRole
	cdp.jw_begin_object(&w)
	cdp.jw_kv_string(&w, "value", ax_role)
	cdp.jw_end_object(&w)
	// arg 4: axName
	cdp.jw_begin_object(&w)
	cdp.jw_kv_string(&w, "value", ax_name)
	cdp.jw_end_object(&w)
	cdp.jw_end_array(&w)
	cdp.jw_kv_bool(&w, "returnByValue", true)
	cdp.jw_end_object(&w)

	res, cerr := cdp.call(s.cdp, resolved.owner_session_id, "Runtime.callFunctionOn", cdp.jw_string(&w), 2000, allocator)
	defer cdp.call_result_destroy(&res)
	if cerr != .None || !res.ok {
		return {}, false
	}

	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 256 * mem.Kilobyte}) != nil {
		return {}, false
	}
	defer arena.destroy(&a)

	obj, ok := cdp.parse_result_object(&a, res.raw_frame)
	if !ok {
		return {}, false
	}
	robj, rok := json.object_get_object(obj, "result")
	if !rok {
		return {}, false
	}
	vobj, vok := json.object_get_object(robj, "value")
	if !vok {
		return {}, false
	}
	skip, _ := json.object_get_bool(vobj, "skip")
	if skip {
		return Explorer_Control_Info{skip = true, allocator = allocator}, true
	}
	sel, _ := json.object_get_string(vobj, "selector")
	kind, _ := json.object_get_string(vobj, "kind")
	sval, _ := json.object_get_string(vobj, "select_value")
	can_dbl, _ := json.object_get_bool(vobj, "can_dblclick")
	return Explorer_Control_Info{
		skip              = false,
		portable_selector = clone_str(sel, allocator),
		kind              = clone_str(kind, allocator),
		select_value      = clone_str(sval, allocator),
		can_dblclick      = can_dbl,
		allocator         = allocator,
	}, true
}

@(private = "file")
extract_path_and_hash :: proc(url: string) -> (pathname: string, hash_frag: string) {
	rest := url
	if scheme_end := strings.index(rest, "://"); scheme_end >= 0 {
		after := rest[scheme_end + 3:]
		if p := strings.index_byte(after, '/'); p >= 0 {
			rest = after[p:]
		} else {
			rest = "/"
		}
	}
	if h := strings.index_byte(rest, '#'); h >= 0 {
		hash_frag = rest[h + 1:]
		rest = rest[:h]
	}
	if q := strings.index_byte(rest, '?'); q >= 0 {
		rest = rest[:q]
	}
	return rest, hash_frag
}

@(private = "file")
Explorer_Ref_Item :: struct {
	ref_id: string,
	role:   string,
	name:   string,
}

// =============================================================================
// Public Entry Point: Stufe B (`mimir test chaos <url>`)
// =============================================================================

@(require_results)
run_explorer_chaos :: proc(
	start_url: string,
	opts: Chaos_Options,
	allocator: mem.Allocator,
) -> Chaos_Result {
	t0 := time.tick_now()
	eff := effective_options(opts)

	if len(strings.trim_space(start_url)) == 0 {
		return Chaos_Result{
			mode         = clone_str("explore", allocator),
			target       = clone_str(start_url, allocator),
			seed         = eff.seed,
			passed       = false,
			duration_ms  = f64(time.tick_since(t0)) / f64(time.Millisecond),
			error_code   = clone_str("X9473", allocator),
			error_detail = clone_str("explorer requires a non-empty target URL", allocator),
			allocator    = allocator,
		}
	}

	br := eff.existing_browser
	owns_br := false
	if br == nil {
		launched, detail, berr := driver.browser_launch(eff.browser_opts, allocator)
		if berr != .None {
			return Chaos_Result{
				mode         = clone_str("explore", allocator),
				target       = clone_str(start_url, allocator),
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

	vw, vh := 1280, 720
	dpr := 1.0
	mob := false
	if len(eff.viewport) > 0 {
		if pw, ph, pdpr, pmob, pok := driver.parse_viewport_preset(eff.viewport); pok {
			vw, vh, dpr, mob = pw, ph, pdpr, pmob
		}
	}

	sess, serr := driver.session_create(
		br.cdp,
		driver.Session_Options{
			viewport_width      = vw,
			viewport_height     = vh,
			device_scale_factor = dpr,
			mobile              = mob,
			default_timeout_ms  = eff.default_timeout_ms,
			workspace_root      = eff.workspace_root,
			cache_dir           = eff.cache_dir,
			testid_attr         = eff.testid_attr,
		},
		allocator,
	)
	if serr != .None {
		return Chaos_Result{
			mode         = clone_str("explore", allocator),
			target       = clone_str(start_url, allocator),
			seed         = eff.seed,
			passed       = false,
			duration_ms  = f64(time.tick_since(t0)) / f64(time.Millisecond),
			error_code   = clone_str(driver.driver_error_code(serr), allocator),
			error_detail = clone_str("failed to create explorer browser session", allocator),
			allocator    = allocator,
		}
	}

	allowed_origin := extract_url_origin(start_url)
	net_mode := Net_Fault_Mode.Race if (.Network_Race in eff.profiles) else Net_Fault_Mode.Same_Origin_Only
	ic := net_fault_create(net_mode, eff.seed, eff.network_hold_ms, eff.network_503_rate, allowed_origin, eff.ignore_network_urls, allocator)

	oracle_init_session(sess, allocator)
	if ic != nil {
		net_fault_attach(ic, sess)
	}

	oc := Oracle_Context{
		session                    = sess,
		duplicate_post_policy      = eff.duplicate_post_policy,
		duplicate_post_window_ms   = eff.duplicate_post_window_ms,
		ignore_console_errors      = eff.ignore_console_errors,
		ignore_network_urls        = eff.ignore_network_urls,
		ignore_duplicate_post_urls = eff.ignore_duplicate_post_urls,
		net_interceptor            = ic,
		telemetry_baseline         = driver.capture_telemetry_baseline(sess, allocator),
		has_telemetry_baseline     = true,
		allocator                  = allocator,
	}

	recorded, _ := make([dynamic]Recorded_Step, 0, eff.max_steps + 4, allocator)
	defer recorded_steps_destroy(recorded[:], allocator)

	visited_states, _ := make(map[u64]int, 32, allocator)
	defer delete(visited_states)

	action_visits, _ := make(map[string]int, 64, allocator)
	defer {
		for k in action_visits {
			delete(k, allocator)
		}
		delete(action_visits)
	}

	rng := rng_init(eff.seed)
	deadline := time.Tick{
		_nsec = time.tick_now()._nsec + i64(eff.time_budget_ms) * i64(time.Millisecond),
	}

	// Step 0: Navigate to start_url and capture baseline.
	goto_err := driver.goto(sess, start_url, .Load, eff.navigation_timeout_ms)
	_, _ = append(&recorded, Recorded_Step{
		action = clone_str("goto", allocator),
		url    = clone_str(start_url, allocator),
	})
	if goto_err != .None {
		oracle_context_destroy(&oc)
		if ic != nil {
			net_fault_detach(ic, sess)
			net_fault_destroy(ic)
		}
		oracle_teardown_session(sess)
		driver.session_close(sess)
		return Chaos_Result{
			mode         = clone_str("explore", allocator),
			target       = clone_str(start_url, allocator),
			seed         = eff.seed,
			passed       = false,
			duration_ms  = f64(time.tick_since(t0)) / f64(time.Millisecond),
			error_code   = clone_str(driver.driver_error_code(goto_err), allocator),
			error_detail = fmt.aprintf("failed to navigate to %q", start_url, allocator = allocator),
			allocator    = allocator,
		}
	}

	oracle_capture_baseline(&oc, allocator)

	edge_inputs := [4]string{
		"mimir-test",
		`"><img src=x onerror="window.__mimirXss=true">`,
		"   \t\n  ",
		"🔥 \u202eRTL\u202c O'Reilly",
	}

	found_hit: Oracle_Hit
	has_finding := false
	hit_step := -1
	steps_executed := 1
	interrupt_counter := 0

	// Check initial load for hard oracle failures.
	if h, ok := oracle_check(&oc, {}, allocator); ok && h.severity == "error" {
		found_hit = h
		has_finding = true
		hit_step = 0
	}

	for step_num := 1; !has_finding && step_num <= eff.max_steps; step_num += 1 {
		if time.tick_now()._nsec >= deadline._nsec {
			break
		}

		// Layer 2 same-origin check: if page drifted off-origin, navigate back cleanly.
		cur_url, cur_err := driver.current_url(sess, allocator)
		if cur_err == .None {
			off_origin := len(allowed_origin) > 0 && !is_same_origin_url(allowed_origin, cur_url)
			if off_origin {
				delete(cur_url, allocator)
				_ = driver.goto(sess, start_url, .Load, eff.navigation_timeout_ms)
				_, _ = append(&recorded, Recorded_Step{
					action = clone_str("goto", allocator),
					url    = clone_str(start_url, allocator),
				})
				steps_executed += 1
				continue
			}
		}
		defer_url := cur_url

		// Periodic interrupts (Escape, mobile viewport flip, back->forward).
		if (.Interrupt in eff.profiles) && step_num > 1 && (step_num % 8 == 0) {
			delete(defer_url, allocator)
			which := interrupt_counter % 3
			interrupt_counter += 1
			check_ov := false
			switch which {
			case 0:
				_ = driver.press(sess, "Escape", "", 1500)
				_, _ = append(&recorded, Recorded_Step{
					action = clone_str("press", allocator),
					key    = clone_str("Escape", allocator),
				})
			case 1:
				_ = driver.set_viewport(sess, 375, 812, 1.0, false)
				time.sleep(150 * time.Millisecond)
				_, _ = append(&recorded, Recorded_Step{
					action = clone_str("viewport", allocator),
					width  = 375,
					height = 812,
				})
				check_ov = true
			case 2:
				_ = driver.back(sess, 3000)
				time.sleep(100 * time.Millisecond)
				_ = driver.forward(sess, 3000)
				_, _ = append(&recorded, Recorded_Step{action = clone_str("back", allocator)})
				_, _ = append(&recorded, Recorded_Step{action = clone_str("forward", allocator)})
			}
			steps_executed += 1
			time.sleep(100 * time.Millisecond)
			if h, ok := oracle_check(&oc, Oracle_Check_Flags{check_overflow = check_ov}, allocator); ok && h.severity == "error" {
				found_hit = h
				has_finding = true
				hit_step = step_num
				break
			}
			if check_ov {
				_ = driver.set_viewport(sess, vw, vh, dpr, mob)
				_, _ = append(&recorded, Recorded_Step{
					action = clone_str("viewport", allocator),
					width  = vw,
					height = vh,
				})
			}
			continue
		}

		// Capture interactive-only A11y snapshot (bounded at 8192 bytes).
		snap_txt, snap_err := driver.snapshot(sess, driver.Snapshot_Options{interactive_only = true, max_bytes = 8192, timeout_ms = 3000}, allocator)
		delete(snap_txt, allocator)
		if snap_err != .None || len(sess.ref_table) == 0 {
			delete(defer_url, allocator)
			// Try reloading once if no interactive controls visible.
			_ = driver.goto(sess, start_url, .Load, eff.navigation_timeout_ms)
			continue
		}

		// Collect refs in deterministic sorted order + build state hash controls list.
		refs, _ := make([dynamic]Explorer_Ref_Item, 0, len(sess.ref_table), allocator)
		ctrl_strs, _ := make([dynamic]string, 0, len(sess.ref_table), allocator)
		for _, r in sess.ref_table {
			_, _ = append(&refs, Explorer_Ref_Item{ref_id = r.ref_id, role = r.role, name = r.name})
			_, _ = append(&ctrl_strs, fmt.aprintf("%s:%s", r.role, r.name, allocator = allocator))
		}
		slice.sort_by(refs[:], proc(a, b: Explorer_Ref_Item) -> bool {
			if len(a.ref_id) != len(b.ref_id) {
				return len(a.ref_id) < len(b.ref_id)
			}
			return a.ref_id < b.ref_id
		})

		pathname, hash_frag := extract_path_and_hash(defer_url)
		state_hash := compute_state_hash(pathname, hash_frag, ctrl_strs[:], allocator)
		delete(defer_url, allocator)
		for cs in ctrl_strs {
			delete(cs, allocator)
		}
		delete(ctrl_strs)

		visited_states[state_hash] = visited_states[state_hash] + 1

		// Build coverage-guided weights: 100 / (1 + visits^2).
		weights, _ := make([]f64, len(refs), allocator)
		action_keys, _ := make([]string, len(refs), allocator)
		for r, idx in refs {
			akey := fmt.aprintf("%016x|%s|%s", state_hash, r.role, r.name, allocator = allocator)
			action_keys[idx] = akey
			v := action_visits[akey]
			weights[idx] = action_weight(v)
		}

		// Try up to 4 weighted picks to find a non-ignored, same-origin actionable control.
		acted := false
		check_dup := false
		dup_seq: u64 = 0
		check_ov := false

		for _ in 0 ..< min(4, len(refs)) {
			pick := weighted_pick_index(weights, &rng)
			weights[pick] = 0 // Do not pick the same ref twice in this attempt loop.
			chosen := refs[pick]

			// Record visit for this (state_hash, role, name).
			akey := action_keys[pick]
			if prev, exists := action_visits[akey]; exists {
				action_visits[akey] = prev + 1
			} else {
				if kc, kerr := strings.clone(akey, allocator); kerr == .None {
					action_visits[kc] = 1
				}
			}

			cinfo, ci_ok := inspect_ref_control(
				sess,
				chosen.ref_id,
				chosen.role,
				chosen.name,
				eff.ignore_selectors,
				allowed_origin,
				eff.testid_attr,
				allocator,
			)
			if !ci_ok || cinfo.skip || len(cinfo.portable_selector) == 0 {
				explorer_control_info_destroy(&cinfo)
				continue
			}

			act_err := driver.Driver_Error.None
			switch cinfo.kind {
			case "textbox":
				val_idx := rng_intn(&rng, len(edge_inputs)) if (.Input_Edge in eff.profiles) else 0
				val := edge_inputs[val_idx]
				act_err = driver.fill(sess, cinfo.portable_selector, val, 2000)
				if act_err != .None {
					act_err = driver.fill(sess, chosen.ref_id, val, 1500)
				}
				if act_err == .None {
					_, _ = append(&recorded, Recorded_Step{
						action   = clone_str("fill", allocator),
						selector = clone_str(cinfo.portable_selector, allocator),
						value    = clone_str(val, allocator),
					})
					check_ov = true
					acted = true
				}
			case "select":
				if len(cinfo.select_value) > 0 {
					act_err = driver.select_option(sess, cinfo.portable_selector, cinfo.select_value, 2000)
					if act_err == .None {
						_, _ = append(&recorded, Recorded_Step{
							action   = clone_str("select", allocator),
							selector = clone_str(cinfo.portable_selector, allocator),
							value    = clone_str(cinfo.select_value, allocator),
						})
						acted = true
					}
				}
			case "checkbox":
				act_err = driver.click(sess, cinfo.portable_selector, 2000)
				if act_err != .None {
					act_err = driver.click(sess, chosen.ref_id, 1500)
				}
				if act_err == .None {
					_, _ = append(&recorded, Recorded_Step{
						action   = clone_str("click", allocator),
						selector = clone_str(cinfo.portable_selector, allocator),
					})
					acted = true
				}
			case:
				do_dbl := (.Double_Click in eff.profiles) && cinfo.can_dblclick && rng_float01(&rng) < 0.25
				if do_dbl {
					_, _, dup_seq = cdp.session_telemetry_seqs(sess.cdp, sess.session_id)
					act_err = driver.dblclick(sess, cinfo.portable_selector, 2000)
					if act_err != .None {
						act_err = driver.dblclick(sess, chosen.ref_id, 1500)
					}
					if act_err == .None {
						_, _ = append(&recorded, Recorded_Step{
							action   = clone_str("dblclick", allocator),
							selector = clone_str(cinfo.portable_selector, allocator),
						})
						check_dup = true
						acted = true
					}
				} else {
					act_err = driver.click(sess, cinfo.portable_selector, 2000)
					if act_err != .None {
						act_err = driver.click(sess, chosen.ref_id, 1500)
					}
					if act_err == .None {
						_, _ = append(&recorded, Recorded_Step{
							action   = clone_str("click", allocator),
							selector = clone_str(cinfo.portable_selector, allocator),
						})
						acted = true
					}
				}
			}

			explorer_control_info_destroy(&cinfo)
			if acted {
				break
			}
		}

		for ak in action_keys {
			delete(ak, allocator)
		}
		delete(action_keys, allocator)
		delete(weights, allocator)
		delete(refs)

		if !acted {
			continue
		}

		steps_executed += 1
		time.sleep(100 * time.Millisecond)

		if h, ok := oracle_check(&oc, Oracle_Check_Flags{
			check_overflow = check_ov,
			check_dup_post = check_dup,
			dup_since_seq  = dup_seq,
		}, allocator); ok {
			if h.severity == "error" {
				found_hit = h
				has_finding = true
				hit_step = step_num
				break
			}
			oracle_hit_destroy(&h)
		}
	}

	states_discovered := len(visited_states)

	// Tear down explore session cleanly BEFORE shrinking (so shrinker opens fresh isolated BrowserContexts!).
	oracle_context_destroy(&oc)
	if ic != nil {
		net_fault_detach(ic, sess)
		net_fault_destroy(ic)
	}
	oracle_teardown_session(sess)
	driver.session_close(sess)

	if !has_finding {
		return Chaos_Result{
			mode              = clone_str("explore", allocator),
			target            = clone_str(start_url, allocator),
			seed              = eff.seed,
			passed            = true,
			profiles_run      = card(eff.profiles),
			steps_executed    = steps_executed,
			states_discovered = states_discovered,
			duration_ms       = f64(time.tick_since(t0)) / f64(time.Millisecond),
			allocator         = allocator,
		}
	}

	// Shrink recorded steps (pins step 0 goto + final step, ddmin middle) & export standard `.e2e.toml`!
	orig_steps := len(recorded)
	want_sig := make_oracle_signature(found_hit.code, found_hit.detail)
	shrunk := shrink_explorer_steps(br, recorded[:], "", eff.viewport, want_sig, eff, allocator)
	defer recorded_steps_destroy(shrunk, allocator)

	repro_toml := format_repro_toml(
		"explore-repro",
		"",
		eff.viewport,
		eff.seed,
		"explore",
		found_hit.code,
		orig_steps,
		len(shrunk),
		shrunk,
		allocator,
	)
	defer delete(repro_toml, allocator)

	repro_path := ""
	if p, wok := write_repro_toml(eff, "explore", eff.seed, repro_toml, allocator); wok {
		repro_path = p
	}

	findings, _ := make([]Chaos_Finding, 1, allocator)
	findings[0] = Chaos_Finding{
		code           = found_hit.code,
		severity       = found_hit.severity,
		profile        = clone_str("explore", allocator),
		scenario       = clone_str(start_url, allocator),
		seed           = eff.seed,
		step_index     = hit_step,
		url            = found_hit.url,
		detail         = found_hit.detail,
		repro_path     = repro_path,
		shrunk_steps   = len(shrunk),
		original_steps = orig_steps,
		allocator      = allocator,
	}

	return Chaos_Result{
		mode              = clone_str("explore", allocator),
		target            = clone_str(start_url, allocator),
		seed              = eff.seed,
		passed            = false,
		profiles_run      = card(eff.profiles),
		steps_executed    = steps_executed,
		states_discovered = states_discovered,
		duration_ms       = f64(time.tick_since(t0)) / f64(time.Millisecond),
		findings          = findings,
		allocator         = allocator,
	}
}
