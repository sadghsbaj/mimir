#+vet explicit-allocators
package browser_chaos

import "core:encoding/base64"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import cdp "mimir_browser:cdp"
import driver "mimir_browser:driver"
import runner "mimir_browser:runner"

Net_Fault_Mode :: enum u8 {
	None = 0,
	Race,
	Fault_503,
	Race_And_503,
	Same_Origin_Only,
}

Held_Request :: struct {
	session_id:    string,
	request_id:    string,
	url:           string,
	method:        string,
	release_at_ns: i64,
	held_since_ns: i64,
	logged_fault:  bool,
}

Injected_503_Record :: struct {
	network_id: string,
	url:        string,
}

On_503_Injected_Proc :: #type proc(user_data: rawptr)

Net_Fault_Interceptor :: struct {
	mu:                  sync.Mutex,
	client:              ^cdp.Client,
	session_id:          string,
	mode:                Net_Fault_Mode,
	allowed_origin:      string,
	hold_ms:             int,
	fail_503_rate:       f64,
	max_503_injections:  int,
	rng:                 Rng,
	ignore_network_urls: []string, // Borrowed slice
	held:                [dynamic]Held_Request,
	injected_503:        [dynamic]Injected_503_Record,
	faults_log:          [dynamic]Chaos_Fault,
	reordered_count:     int,
	injected_503_count:  int,
	xhr_seen_count:      int,
	on_503_injected:     On_503_Injected_Proc,
	on_503_user_data:    rawptr,
	stop_flag:           bool,
	release_thread:      ^thread.Thread,
	direct_fetch_owned:  bool,
	allocator:           mem.Allocator,
}

// Strict dev-server internal URL guard: NEVER delay or fail HMR / Vite dev-server plumbing.
@(require_results)
is_dev_server_internal_url :: proc(url: string) -> bool {
	if strings.contains(url, "/@vite/") ||
	   strings.contains(url, "/__vite_ping") ||
	   strings.contains(url, "/@fs/") ||
	   strings.contains(url, "/@id/") ||
	   strings.contains(url, "/node_modules/.vite/") ||
	   strings.contains(url, "/hot-update.") ||
	   strings.contains(url, ".hot-update.") {
		return true
	}
	return false
}

// Strictly limit fault injection to XHR / Fetch requests.
// NEVER delay/fail Document, Script, Stylesheet, Font, Image, Media, WebSocket, or EventSource!
@(require_results)
is_eligible_api_resource :: proc "contextless" (resource_type: string) -> bool {
	return resource_type == "XHR" || resource_type == "Fetch"
}

// Extract `scheme://authority` origin from an HTTP(S) URL.
@(require_results)
extract_url_origin :: proc(url: string) -> string {
	scheme_end := strings.index(url, "://")
	if scheme_end < 0 {
		return ""
	}
	after := url[scheme_end + 3:]
	path_idx := strings.index_any(after, "/?#")
	if path_idx < 0 {
		return url
	}
	return url[:scheme_end + 3 + path_idx]
}

@(require_results)
is_same_origin_url :: proc(allowed_origin: string, candidate_url: string) -> bool {
	if len(allowed_origin) == 0 {
		return true
	}
	if strings.has_prefix(candidate_url, "about:") ||
	   strings.has_prefix(candidate_url, "data:") ||
	   strings.has_prefix(candidate_url, "blob:") {
		return true
	}
	cand_origin := extract_url_origin(candidate_url)
	if len(cand_origin) == 0 {
		return true
	}
	return strings.equal_fold(allowed_origin, cand_origin)
}

@(private = "file")
send_continue_request :: proc(client: ^cdp.Client, session_id, request_id: string, alloc: mem.Allocator) {
	if client == nil || len(request_id) == 0 {
		return
	}
	w: cdp.JSON_Writer
	if cdp.jw_init(&w, 128, alloc) == .None {
		defer cdp.jw_destroy(&w)
		cdp.jw_begin_object(&w)
		cdp.jw_kv_string(&w, "requestId", request_id)
		cdp.jw_end_object(&w)
		_ = cdp.send_fire_and_forget(client, session_id, "Fetch.continueRequest", cdp.jw_string(&w))
	}
}

@(private = "file")
send_fail_request :: proc(client: ^cdp.Client, session_id, request_id, reason: string, alloc: mem.Allocator) {
	if client == nil || len(request_id) == 0 {
		return
	}
	w: cdp.JSON_Writer
	if cdp.jw_init(&w, 160, alloc) == .None {
		defer cdp.jw_destroy(&w)
		cdp.jw_begin_object(&w)
		cdp.jw_kv_string(&w, "requestId", request_id)
		cdp.jw_kv_string(&w, "errorReason", reason)
		cdp.jw_end_object(&w)
		_ = cdp.send_fire_and_forget(client, session_id, "Fetch.failRequest", cdp.jw_string(&w))
	}
}

@(private = "file")
send_fulfill_503 :: proc(client: ^cdp.Client, session_id, request_id: string, alloc: mem.Allocator) {
	if client == nil || len(request_id) == 0 {
		return
	}
	body := `{"error":"service_unavailable"}`
	body_b64, _ := base64.encode(transmute([]u8)body, allocator = alloc)
	defer delete(body_b64, alloc)

	w: cdp.JSON_Writer
	if cdp.jw_init(&w, 256 + len(body_b64), alloc) == .None {
		defer cdp.jw_destroy(&w)
		cdp.jw_begin_object(&w)
		cdp.jw_kv_string(&w, "requestId", request_id)
		cdp.jw_kv_int(&w, "responseCode", 503)
		cdp.jw_key(&w, "responseHeaders")
		cdp.jw_begin_array(&w)
		cdp.jw_begin_object(&w)
		cdp.jw_kv_string(&w, "name", "content-type")
		cdp.jw_kv_string(&w, "value", "application/json")
		cdp.jw_end_object(&w)
		cdp.jw_end_array(&w)
		cdp.jw_kv_string(&w, "body", body_b64)
		cdp.jw_end_object(&w)
		_ = cdp.send_fire_and_forget(client, session_id, "Fetch.fulfillRequest", cdp.jw_string(&w))
	}
}

@(private = "file")
held_request_destroy :: proc(h: ^Held_Request, alloc: mem.Allocator) {
	delete(h.session_id, alloc)
	delete(h.request_id, alloc)
	delete(h.url, alloc)
	delete(h.method, alloc)
	h^ = {}
}

// Pure deadlock-free reordering policy helper (unit-testable without Chrome!):
// When B arrives while requests are held:
//   - Shortens every held request's deadline to `min(release_at_ns, now_ns + 150ms)`.
//   - Returns `hold_incoming = false` so B continues immediately (reordering B ahead of A!).
// When nothing is held:
//   - Holds incoming A with hard deadline `now_ns + hold_ms` (mathematically deadlock-free!).
@(require_results)
reorder_decide_and_update :: proc(
	held: ^[dynamic]Held_Request,
	now_ns: i64,
	hold_ms: int,
) -> (hold_incoming: bool, deadline_ns: i64, reordered: bool) {
	if len(held^) > 0 {
		short_deadline := now_ns + 150 * i64(time.Millisecond)
		for &h in held^ {
			if short_deadline < h.release_at_ns {
				h.release_at_ns = short_deadline
			}
		}
		return false, 0, true
	}
	eff_hold := hold_ms if hold_ms > 0 else DEFAULT_NETWORK_HOLD_MS
	return true, now_ns + i64(eff_hold) * i64(time.Millisecond), false
}

// Compute the actual effective delay in ms for a held request after reorder shortening,
// clamped to `[150, max(150, max_hold_ms)]` so exported passthrough mocks mirror real race timing
// instead of blindly writing the full `opts.network_hold_ms` (e.g. 600ms).
@(require_results)
compute_effective_reorder_delay_ms :: proc "contextless" (
	held_since_ns: i64,
	release_at_ns: i64,
	max_hold_ms: int,
) -> int {
	cap_ms := max(150, max_hold_ms if max_hold_ms > 0 else DEFAULT_NETWORK_HOLD_MS)
	if release_at_ns <= held_since_ns {
		return 150
	}
	actual_ms := int((release_at_ns - held_since_ns) / i64(time.Millisecond))
	if actual_ms < 150 {
		return 150
	}
	if actual_ms > cap_ms {
		return cap_ms
	}
	return actual_ms
}

// Collect and remove all held requests whose deadline has elapsed.
@(require_results)
pop_due_held_requests :: proc(
	held: ^[dynamic]Held_Request,
	now_ns: i64,
	out_due: ^[dynamic]Held_Request,
) -> int {
	popped := 0
	i := 0
	for i < len(held^) {
		if now_ns >= held^[i].release_at_ns {
			_, _ = append(out_due, held^[i])
			ordered_remove(held, i)
			popped += 1
		} else {
			i += 1
		}
	}
	return popped
}

@(private = "file")
release_timer_thread_proc :: proc(t: ^thread.Thread) {
	ic := (^Net_Fault_Interceptor)(t.data)
	due, _ := make([dynamic]Held_Request, 0, 8, ic.allocator)
	defer delete(due)

	for !sync.atomic_load_explicit(&ic.stop_flag, .Acquire) {
		now_ns := time.tick_now()._nsec
		clear(&due)
		sync.mutex_lock(&ic.mu)
		_ = pop_due_held_requests(&ic.held, now_ns, &due)
		sync.mutex_unlock(&ic.mu)

		for &h in due {
			send_continue_request(ic.client, h.session_id, h.request_id, ic.allocator)
			held_request_destroy(&h, ic.allocator)
		}
		time.sleep(10 * time.Millisecond)
	}
}

@(private = "file")
net_fault_fetch_callback :: proc(client: ^cdp.Client, ev: ^cdp.Fetch_Paused_Event, user_data: rawptr) {
	ic := (^Net_Fault_Interceptor)(user_data)
	if ic == nil || ev == nil || sync.atomic_load_explicit(&ic.stop_flag, .Acquire) {
		if client != nil && ev != nil {
			send_continue_request(client, ev.session_id, ev.request_id, ev.allocator)
		}
		return
	}

	// 1. Two-layer Same-Origin Document Guard (primarily for Stufe B Explorer).
	if len(ic.allowed_origin) > 0 && ev.resource_type == "Document" {
		if !is_same_origin_url(ic.allowed_origin, ev.url) {
			send_fail_request(client, ev.session_id, ev.request_id, "BlockedByClient", ic.allocator)
			return
		}
	}

	// 2. Strictly filter to XHR/Fetch, excluding dev-server internals and ignored URLs.
	if ic.mode == .None ||
	   ic.mode == .Same_Origin_Only ||
	   !is_eligible_api_resource(ev.resource_type) ||
	   is_dev_server_internal_url(ev.url) ||
	   runner.matches_any_ignore_pattern(ev.url, ic.ignore_network_urls) {
		send_continue_request(client, ev.session_id, ev.request_id, ic.allocator)
		return
	}

	switch ic.mode {
	case .Race:
		now_ns := time.tick_now()._nsec
		sync.mutex_lock(&ic.mu)
		ic.xhr_seen_count += 1
		hold_incoming, deadline_ns, reordered := reorder_decide_and_update(&ic.held, now_ns, ic.hold_ms)
		if reordered {
			ic.reordered_count += 1
			for &h in ic.held {
				if !h.logged_fault {
					h.logged_fault = true
					eff_delay := compute_effective_reorder_delay_ms(h.held_since_ns, h.release_at_ns, ic.hold_ms)
					_, _ = append(&ic.faults_log, Chaos_Fault{
						kind        = .Network_Delay,
						url_pattern = clone_str(h.url, ic.allocator),
						method      = clone_str(h.method, ic.allocator),
						delay_ms    = eff_delay,
					})
				}
			}
		}
		if hold_incoming {
			_, _ = append(&ic.held, Held_Request{
				session_id    = clone_str(ev.session_id, ic.allocator),
				request_id    = clone_str(ev.request_id, ic.allocator),
				url           = clone_str(ev.url, ic.allocator),
				method        = clone_str(ev.method, ic.allocator),
				release_at_ns = deadline_ns,
				held_since_ns = now_ns,
			})
			sync.mutex_unlock(&ic.mu)
			return
		}
		sync.mutex_unlock(&ic.mu)
		send_continue_request(client, ev.session_id, ev.request_id, ic.allocator)
		return

	case .Fault_503:
		inject := false
		cb: On_503_Injected_Proc = nil
		cb_data: rawptr = nil
		sync.mutex_lock(&ic.mu)
		seen_idx := ic.xhr_seen_count
		ic.xhr_seen_count += 1
		if ic.injected_503_count < ic.max_503_injections {
			if seen_idx == 0 || rng_float01(&ic.rng) < ic.fail_503_rate {
				inject = true
				ic.injected_503_count += 1
				_, _ = append(&ic.injected_503, Injected_503_Record{
					network_id = clone_str(ev.network_id, ic.allocator),
					url        = clone_str(ev.url, ic.allocator),
				})
				_, _ = append(&ic.faults_log, Chaos_Fault{
					kind        = .Network_503,
					url_pattern = clone_str(ev.url, ic.allocator),
					method      = clone_str(ev.method, ic.allocator),
					status      = 503,
				})
				cb = ic.on_503_injected
				cb_data = ic.on_503_user_data
			}
		}
		sync.mutex_unlock(&ic.mu)

		if inject {
			send_fulfill_503(client, ev.session_id, ev.request_id, ic.allocator)
			if cb != nil {
				cb(cb_data)
			}
			return
		}
		send_continue_request(client, ev.session_id, ev.request_id, ic.allocator)
		return

	case .Race_And_503:
		inject := false
		cb: On_503_Injected_Proc = nil
		cb_data: rawptr = nil
		now_ns := time.tick_now()._nsec
		sync.mutex_lock(&ic.mu)
		ic.xhr_seen_count += 1
		if ic.injected_503_count < ic.max_503_injections && len(ic.held) == 0 && rng_float01(&ic.rng) < ic.fail_503_rate {
			inject = true
			ic.injected_503_count += 1
			_, _ = append(&ic.injected_503, Injected_503_Record{
				network_id = clone_str(ev.network_id, ic.allocator),
				url        = clone_str(ev.url, ic.allocator),
			})
			_, _ = append(&ic.faults_log, Chaos_Fault{
				kind        = .Network_503,
				url_pattern = clone_str(ev.url, ic.allocator),
				method      = clone_str(ev.method, ic.allocator),
				status      = 503,
			})
			cb = ic.on_503_injected
			cb_data = ic.on_503_user_data
			sync.mutex_unlock(&ic.mu)
		} else {
			hold_incoming, deadline_ns, reordered := reorder_decide_and_update(&ic.held, now_ns, ic.hold_ms)
			if reordered {
				ic.reordered_count += 1
				for &h in ic.held {
					if !h.logged_fault {
						h.logged_fault = true
						eff_delay := compute_effective_reorder_delay_ms(h.held_since_ns, h.release_at_ns, ic.hold_ms)
						_, _ = append(&ic.faults_log, Chaos_Fault{
							kind        = .Network_Delay,
							url_pattern = clone_str(h.url, ic.allocator),
							method      = clone_str(h.method, ic.allocator),
							delay_ms    = eff_delay,
						})
					}
				}
			}
			if hold_incoming {
				_, _ = append(&ic.held, Held_Request{
					session_id    = clone_str(ev.session_id, ic.allocator),
					request_id    = clone_str(ev.request_id, ic.allocator),
					url           = clone_str(ev.url, ic.allocator),
					method        = clone_str(ev.method, ic.allocator),
					release_at_ns = deadline_ns,
					held_since_ns = now_ns,
				})
				sync.mutex_unlock(&ic.mu)
				return
			}
			sync.mutex_unlock(&ic.mu)
		}

		if inject {
			send_fulfill_503(client, ev.session_id, ev.request_id, ic.allocator)
			if cb != nil {
				cb(cb_data)
			}
			return
		}
		send_continue_request(client, ev.session_id, ev.request_id, ic.allocator)
		return

	case .None, .Same_Origin_Only:
		send_continue_request(client, ev.session_id, ev.request_id, ic.allocator)
	}
}

@(require_results)
net_fault_create :: proc(
	mode: Net_Fault_Mode,
	seed: u64,
	hold_ms: int,
	fail_503_rate: f64,
	allowed_origin: string,
	ignore_network_urls: []string,
	allocator: mem.Allocator,
) -> ^Net_Fault_Interceptor {
	ic, err := new(Net_Fault_Interceptor, allocator)
	if err != .None {
		return nil
	}
	held, _ := make([dynamic]Held_Request, 0, 8, allocator)
	inj, _ := make([dynamic]Injected_503_Record, 0, 8, allocator)
	flts, _ := make([dynamic]Chaos_Fault, 0, 8, allocator)
	ic^ = Net_Fault_Interceptor{
		mode                = mode,
		allowed_origin      = clone_str(allowed_origin, allocator),
		hold_ms             = hold_ms if hold_ms > 0 else DEFAULT_NETWORK_HOLD_MS,
		fail_503_rate       = fail_503_rate if fail_503_rate > 0 else DEFAULT_NETWORK_503_RATE,
		max_503_injections  = 2,
		rng                 = rng_init(seed ~ 0x94d049bb133111eb),
		ignore_network_urls = ignore_network_urls,
		held                = held,
		injected_503        = inj,
		faults_log          = flts,
		allocator           = allocator,
	}
	return ic
}

net_fault_attach :: proc(ic: ^Net_Fault_Interceptor, s: ^driver.Session) {
	if ic == nil || s == nil || s.cdp == nil {
		return
	}
	ic.client = s.cdp
	delete(ic.session_id, ic.allocator)
	ic.session_id = clone_str(s.session_id, ic.allocator)

	// Start single lightweight 10ms release timer thread for `.Race` and `.Race_And_503` modes.
	if (ic.mode == .Race || ic.mode == .Race_And_503) && ic.release_thread == nil {
		sync.atomic_store_explicit(&ic.stop_flag, false, .Release)
		th := thread.create(release_timer_thread_proc)
		if th != nil {
			th.data = ic
			ic.release_thread = th
			thread.start(th)
		}
	}

	// Register fallback hook on driver.Session so scenario mocks take precedence and `mock_clear` preserves Fetch!
	driver.set_fetch_fallback_hook(s, net_fault_fetch_callback, ic)

	// If scenario hasn't enabled Fetch yet on this session, enable it directly now.
	if s.mock_state == nil || !s.mock_state.fetch_active || s.mock_state.session_id != ic.session_id {
		ic.direct_fetch_owned = true
		cdp.set_fetch_handler(s.cdp, net_fault_fetch_callback, ic, s.session_id)
		res, _ := cdp.call(
			s.cdp,
			s.session_id,
			"Fetch.enable",
			`{"patterns":[{"urlPattern":"*"}]}`,
			5000,
			ic.allocator,
		)
		cdp.call_result_destroy(&res)
	}
}

net_fault_detach :: proc(ic: ^Net_Fault_Interceptor, s: ^driver.Session) {
	if ic == nil {
		return
	}
	// 1. Stop new callbacks and wait for any in-flight Fetch callback to drain BEFORE stopping timer/freeing.
	if s != nil {
		driver.set_fetch_fallback_hook(s, nil, nil)
		if ic.direct_fetch_owned && s.cdp != nil && (s.mock_state == nil || !s.mock_state.fetch_active || s.mock_state.session_id != ic.session_id) {
			res, _ := cdp.call(s.cdp, ic.session_id, "Fetch.disable", "{}", 2000, ic.allocator)
			cdp.call_result_destroy(&res)
			cdp.set_fetch_handler(s.cdp, nil, nil, ic.session_id)
		}
		ic.direct_fetch_owned = false
	}

	// 2. Stop and join background timer thread cleanly.
	sync.atomic_store_explicit(&ic.stop_flag, true, .Release)
	if ic.release_thread != nil {
		thread.join(ic.release_thread)
		thread.destroy(ic.release_thread)
		ic.release_thread = nil
	}

	// 3. Release any still-held requests so Chrome doesn't hang during teardown.
	sync.mutex_lock(&ic.mu)
	for &h in ic.held {
		if ic.client != nil && !sync.atomic_load_explicit(&ic.client.closed, .Acquire) {
			send_continue_request(ic.client, h.session_id, h.request_id, ic.allocator)
		}
		held_request_destroy(&h, ic.allocator)
	}
	clear(&ic.held)
	sync.mutex_unlock(&ic.mu)
}

net_fault_destroy :: proc(ic: ^Net_Fault_Interceptor) {
	if ic == nil {
		return
	}
	// Ensure background thread is stopped if caller didn't call detach.
	sync.atomic_store_explicit(&ic.stop_flag, true, .Release)
	if ic.release_thread != nil {
		thread.join(ic.release_thread)
		thread.destroy(ic.release_thread)
		ic.release_thread = nil
	}

	a := ic.allocator
	for &h in ic.held {
		held_request_destroy(&h, a)
	}
	delete(ic.held)
	for rec in ic.injected_503 {
		delete(rec.network_id, a)
		delete(rec.url, a)
	}
	delete(ic.injected_503)
	for &fl in ic.faults_log {
		chaos_fault_destroy(&fl, a)
	}
	delete(ic.faults_log)
	delete(ic.session_id, a)
	delete(ic.allowed_origin, a)
	free(ic, a)
}

// Check whether the interceptor currently holds any delayed requests (used to avoid false-positive white screens).
@(require_results)
net_fault_has_held_requests :: proc(ic: ^Net_Fault_Interceptor) -> bool {
	if ic == nil {
		return false
	}
	sync.mutex_lock(&ic.mu)
	defer sync.mutex_unlock(&ic.mu)
	return len(ic.held) > 0
}

// Check whether the interceptor has injected at least one 503 or network reorder fault.
@(require_results)
net_fault_has_injected_faults :: proc(ic: ^Net_Fault_Interceptor) -> bool {
	if ic == nil {
		return false
	}
	sync.mutex_lock(&ic.mu)
	defer sync.mutex_unlock(&ic.mu)
	return ic.injected_503_count > 0 || ic.reordered_count > 0
}

// Check whether a network entry corresponds to a chaos-injected synthetic 503.
@(require_results)
net_fault_is_injected_503_request :: proc(
	ic: ^Net_Fault_Interceptor,
	request_id: string,
	url: string,
	status: i64,
) -> bool {
	if ic == nil {
		return false
	}
	sync.mutex_lock(&ic.mu)
	defer sync.mutex_unlock(&ic.mu)
	for rec in ic.injected_503 {
		if len(rec.network_id) > 0 && len(request_id) > 0 {
			if rec.network_id == request_id {
				return true
			}
			continue
		}
		if status == 503 && len(rec.url) > 0 && rec.url == url {
			return true
		}
	}
	return false
}

// Check whether a Chrome `Log.entryAdded(source="network")` console line mirrors a chaos-injected 503.
@(require_results)
net_fault_is_injected_503_console :: proc(
	ic: ^Net_Fault_Interceptor,
	ce: cdp.Console_Entry,
) -> bool {
	if ic == nil || ce.source != "network" {
		return false
	}
	sync.mutex_lock(&ic.mu)
	defer sync.mutex_unlock(&ic.mu)
	if len(ic.injected_503) == 0 {
		return false
	}
	for rec in ic.injected_503 {
		if len(ce.url) > 0 && len(rec.url) > 0 && ce.url == rec.url {
			return true
		}
		if strings.contains(ce.text, "503") && (len(rec.url) == 0 || strings.contains(ce.text, rec.url) || len(ce.url) == 0) {
			return true
		}
	}
	return false
}

@(require_results)
net_fault_clone_logged_faults :: proc(ic: ^Net_Fault_Interceptor, allocator: mem.Allocator) -> []Chaos_Fault {
	if ic == nil {
		return nil
	}
	sync.mutex_lock(&ic.mu)
	defer sync.mutex_unlock(&ic.mu)
	if len(ic.faults_log) == 0 {
		return nil
	}
	out, err := make([]Chaos_Fault, len(ic.faults_log), allocator)
	if err != .None {
		return nil
	}
	for f, i in ic.faults_log {
		out[i] = chaos_fault_clone(f, allocator)
	}
	return out
}
