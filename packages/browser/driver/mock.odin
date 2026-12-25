#+vet explicit-allocators
package browser_driver

import "core:encoding/base64"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import cdp "mimir_browser:cdp"

Mock_Rule :: struct {
	url_pattern:  string,
	method:       string,
	content_type: string,
	body:         string,
	body_json:    string,
	body_file:    string,
	fail_reason:  string,
	headers:      [][2]string,
	status:       int,
	delay_ms:     int,
	times:        int,
	hit_count:    int,
	passthrough:  bool,
}

// Hard cap on concurrent delayed mock requests queued on the single shared timer thread.
MAX_DELAYED_MOCK_REQUESTS :: 256
MAX_MOCK_DELAY_MS :: 300_000

Delayed_Mock_Entry :: struct {
	client:        ^cdp.Client,
	session_id:    string,
	request_id:    string,
	rule:          Mock_Rule,
	release_at_ns: i64,
}

Mock_State :: struct {
	mu:            sync.Mutex,
	rules:         [dynamic]Mock_Rule,
	delayed_queue: [dynamic]Delayed_Mock_Entry,
	timer_thread:  ^thread.Thread,
	fetch_active:  bool,
	stopping:      bool,
	session_id:    string,
	session:       ^Session,
	allocator:     mem.Allocator,
}

// Normalize & validate CDP Network.ErrorReason aliases (returns `("", false)` on invalid reason).
@(require_results)
normalize_fail_reason :: proc(raw: string) -> (string, bool) {
	trimmed := strings.trim_space(raw)
	if len(trimmed) == 0 {
		return "", true
	}
	switch trimmed {
	case "Failed", "failed":
		return "Failed", true
	case "Aborted", "aborted", "abort":
		return "Aborted", true
	case "TimedOut", "timedout", "timeout":
		return "TimedOut", true
	case "AccessDenied", "accessdenied":
		return "AccessDenied", true
	case "ConnectionClosed", "connectionclosed":
		return "ConnectionClosed", true
	case "ConnectionReset", "connectionreset", "reset":
		return "ConnectionReset", true
	case "ConnectionRefused", "connectionrefused", "refused":
		return "ConnectionRefused", true
	case "ConnectionAborted", "connectionaborted":
		return "ConnectionAborted", true
	case "ConnectionFailed", "connectionfailed":
		return "ConnectionFailed", true
	case "NameNotResolved", "namenotresolved", "dns":
		return "NameNotResolved", true
	case "InternetDisconnected", "internetdisconnected", "offline":
		return "InternetDisconnected", true
	case "AddressUnreachable", "addressunreachable":
		return "AddressUnreachable", true
	case "BlockedByClient", "blockedbyclient", "blocked":
		return "BlockedByClient", true
	case "BlockedByResponse", "blockedbyresponse":
		return "BlockedByResponse", true
	}
	return "", false
}

// Wildcard glob matcher (`*` matches any sequence, `?` matches any single byte).
@(require_results)
glob_match :: proc "contextless" (pattern, text: string) -> bool {
	pi, ti := 0, 0
	star_pi, star_ti := -1, 0
	for ti < len(text) {
		if pi < len(pattern) && (pattern[pi] == '?' || pattern[pi] == text[ti]) {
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
mock_match_rule :: proc(rule: ^Mock_Rule, url: string, method: string) -> bool {
	if rule == nil {
		return false
	}
	if rule.times > 0 && rule.hit_count >= rule.times {
		return false
	}
	if len(rule.method) > 0 && !strings.equal_fold(rule.method, method) {
		return false
	}
	if len(rule.url_pattern) == 0 || rule.url_pattern == "*" {
		return true
	}
	if strings.index_byte(rule.url_pattern, '*') >= 0 || strings.index_byte(rule.url_pattern, '?') >= 0 {
		return glob_match(rule.url_pattern, url)
	}
	return url == rule.url_pattern || strings.contains(url, rule.url_pattern)
}

@(private = "file")
clone_mock_rule :: proc(src: Mock_Rule, allocator: mem.Allocator) -> (Mock_Rule, bool) {
	r := Mock_Rule{
		status      = src.status if src.status > 0 else 200,
		delay_ms    = src.delay_ms,
		times       = src.times,
		hit_count   = src.hit_count,
		passthrough = src.passthrough,
	}
	r.url_pattern, _ = strings.clone(src.url_pattern, allocator)
	r.method, _ = strings.clone(src.method, allocator)
	r.content_type, _ = strings.clone(src.content_type, allocator)
	r.body, _ = strings.clone(src.body, allocator)
	r.body_json, _ = strings.clone(src.body_json, allocator)
	r.body_file, _ = strings.clone(src.body_file, allocator)
	r.fail_reason, _ = strings.clone(src.fail_reason, allocator)
	if len(src.headers) > 0 {
		hdrs, err := make([][2]string, len(src.headers), allocator)
		if err != .None {
			destroy_mock_rule(&r, allocator)
			return {}, false
		}
		for h, i in src.headers {
			hdrs[i][0], _ = strings.clone(h[0], allocator)
			hdrs[i][1], _ = strings.clone(h[1], allocator)
		}
		r.headers = hdrs
	}
	return r, true
}

@(private = "file")
destroy_mock_rule :: proc(r: ^Mock_Rule, allocator: mem.Allocator) {
	delete(r.url_pattern, allocator)
	delete(r.method, allocator)
	delete(r.content_type, allocator)
	delete(r.body, allocator)
	delete(r.body_json, allocator)
	delete(r.body_file, allocator)
	delete(r.fail_reason, allocator)
	for h in r.headers {
		delete(h[0], allocator)
		delete(h[1], allocator)
	}
	delete(r.headers, allocator)
	r^ = {}
}

@(private = "file")
fulfill_mock_now :: proc(
	client: ^cdp.Client,
	session_id: string,
	request_id: string,
	rule_copy: ^Mock_Rule,
	alloc: mem.Allocator,
) {
	if len(rule_copy.fail_reason) > 0 {
		w: cdp.JSON_Writer
		if cdp.jw_init(&w, 160, alloc) == .None {
			defer cdp.jw_destroy(&w)
			cdp.jw_begin_object(&w)
			cdp.jw_kv_string(&w, "requestId", request_id)
			cdp.jw_kv_string(&w, "errorReason", rule_copy.fail_reason)
			cdp.jw_end_object(&w)
			_ = cdp.send_fire_and_forget(client, session_id, "Fetch.failRequest", cdp.jw_string(&w))
		}
		return
	}

	body_bytes: []u8
	owns_body := false
	content_type := rule_copy.content_type
	if len(rule_copy.body_json) > 0 {
		body_bytes = transmute([]u8)rule_copy.body_json
		if len(content_type) == 0 {
			content_type = "application/json"
		}
	} else if len(rule_copy.body) > 0 {
		body_bytes = transmute([]u8)rule_copy.body
		if len(content_type) == 0 {
			content_type = "text/plain; charset=utf-8"
		}
	} else if len(rule_copy.body_file) > 0 {
		if data, rerr := os.read_entire_file(rule_copy.body_file, alloc); rerr == nil {
			body_bytes = data
			owns_body = true
		}
		if len(content_type) == 0 {
			content_type = "application/octet-stream"
		}
	}
	defer if owns_body {
		delete(body_bytes, alloc)
	}

	body_b64 := ""
	if len(body_bytes) > 0 {
		body_b64, _ = base64.encode(body_bytes, allocator = alloc)
	}
	defer if len(body_b64) > 0 {
		delete(body_b64, alloc)
	}

	w: cdp.JSON_Writer
	if cdp.jw_init(&w, 256 + len(body_b64), alloc) != .None {
		return
	}
	defer cdp.jw_destroy(&w)

	cdp.jw_begin_object(&w)
	cdp.jw_kv_string(&w, "requestId", request_id)
	cdp.jw_kv_int(&w, "responseCode", i64(rule_copy.status))
	cdp.jw_key(&w, "responseHeaders")
	cdp.jw_begin_array(&w)
	has_ct := false
	for h in rule_copy.headers {
		if strings.equal_fold(h[0], "content-type") {
			has_ct = true
		}
		cdp.jw_begin_object(&w)
		cdp.jw_kv_string(&w, "name", h[0])
		cdp.jw_kv_string(&w, "value", h[1])
		cdp.jw_end_object(&w)
	}
	if !has_ct && len(content_type) > 0 {
		cdp.jw_begin_object(&w)
		cdp.jw_kv_string(&w, "name", "content-type")
		cdp.jw_kv_string(&w, "value", content_type)
		cdp.jw_end_object(&w)
	}
	cdp.jw_end_array(&w)
	if len(body_b64) > 0 {
		cdp.jw_kv_string(&w, "body", body_b64)
	}
	cdp.jw_end_object(&w)

	_ = cdp.send_fire_and_forget(client, session_id, "Fetch.fulfillRequest", cdp.jw_string(&w))
}

@(private = "file")
continue_request_now :: proc(
	client: ^cdp.Client,
	session_id: string,
	request_id: string,
	alloc: mem.Allocator,
) {
	w: cdp.JSON_Writer
	if cdp.jw_init(&w, 128, alloc) == .None {
		defer cdp.jw_destroy(&w)
		cdp.jw_begin_object(&w)
		cdp.jw_kv_string(&w, "requestId", request_id)
		cdp.jw_end_object(&w)
		_ = cdp.send_fire_and_forget(client, session_id, "Fetch.continueRequest", cdp.jw_string(&w))
	}
}

delayed_mock_entry_destroy :: proc(e: ^Delayed_Mock_Entry, alloc: mem.Allocator) {
	if e == nil {
		return
	}
	delete(e.session_id, alloc)
	delete(e.request_id, alloc)
	destroy_mock_rule(&e.rule, alloc)
	e^ = {}
}

// Pure bounded queue insertion (enforces MAX_DELAYED_MOCK_REQUESTS; unit-testable without Chrome).
@(require_results)
enqueue_delayed_mock :: proc(queue: ^[dynamic]Delayed_Mock_Entry, entry: Delayed_Mock_Entry) -> bool {
	if queue == nil || len(queue^) >= MAX_DELAYED_MOCK_REQUESTS {
		return false
	}
	_, err := append(queue, entry)
	return err == .None
}

// Pure deadline pop helper (moves all entries with `now_ns >= release_at_ns` to `out_due`).
@(require_results)
pop_due_delayed_mocks :: proc(
	queue: ^[dynamic]Delayed_Mock_Entry,
	now_ns: i64,
	out_due: ^[dynamic]Delayed_Mock_Entry,
) -> int {
	if queue == nil || out_due == nil {
		return 0
	}
	popped := 0
	i := 0
	for i < len(queue^) {
		if now_ns >= queue^[i].release_at_ns {
			_, _ = append(out_due, queue^[i])
			ordered_remove(queue, i)
			popped += 1
		} else {
			i += 1
		}
	}
	return popped
}

// Single lazily started timer thread per Mock_State (replaces unbounded per-request OS threads).
@(private = "file")
delayed_mock_timer_thread_proc :: proc(t: ^thread.Thread) {
	st := (^Mock_State)(t.data)
	due, _ := make([dynamic]Delayed_Mock_Entry, 0, 8, st.allocator)
	defer delete(due)

	for !sync.atomic_load_explicit(&st.stopping, .Acquire) {
		now_ns := time.tick_now()._nsec
		clear(&due)
		sync.mutex_lock(&st.mu)
		_ = pop_due_delayed_mocks(&st.delayed_queue, now_ns, &due)
		sync.mutex_unlock(&st.mu)

		for &item in due {
			if !sync.atomic_load_explicit(&st.stopping, .Acquire) {
				if item.rule.passthrough {
					continue_request_now(item.client, item.session_id, item.request_id, st.allocator)
				} else {
					fulfill_mock_now(item.client, item.session_id, item.request_id, &item.rule, st.allocator)
				}
			}
			delayed_mock_entry_destroy(&item, st.allocator)
		}
		time.sleep(10 * time.Millisecond)
	}
}

// Executed on CDP client's dedicated async dispatch worker thread (NEVER blocks reader/main thread).
// Delayed mocks are scheduled on a single lazy timer thread with a bounded deadline queue!
@(private = "file")
fetch_paused_callback :: proc(client: ^cdp.Client, ev: ^cdp.Fetch_Paused_Event, user_data: rawptr) {
	st := (^Mock_State)(user_data)
	if st == nil || ev == nil || sync.atomic_load_explicit(&st.stopping, .Acquire) {
		return
	}

	matched := false
	rule_copy: Mock_Rule
	alloc := st.allocator

	sync.mutex_lock(&st.mu)
	if !sync.atomic_load_explicit(&st.stopping, .Acquire) && ev.session_id == st.session_id {
		for &rule in st.rules {
			if mock_match_rule(&rule, ev.url, ev.method) {
				rule.hit_count += 1
				rule_copy, matched = clone_mock_rule(rule, alloc)
				break
			}
		}
	}
	sync.mutex_unlock(&st.mu)

	if !matched {
		fb_hook: cdp.Fetch_Handler = nil
		fb_data: rawptr = nil
		if st.session != nil {
			sync.mutex_lock(&st.session.fetch_fallback_mu)
			fb_hook = st.session.fetch_fallback_hook
			fb_data = st.session.fetch_fallback_data
			sync.mutex_unlock(&st.session.fetch_fallback_mu)
		}
		if fb_hook != nil {
			fb_hook(client, ev, fb_data)
			return
		}
		continue_request_now(client, ev.session_id, ev.request_id, alloc)
		return
	}

	if rule_copy.delay_ms > 0 {
		clamped_delay := min(rule_copy.delay_ms, MAX_MOCK_DELAY_MS)
		release_at := time.tick_now()._nsec + i64(clamped_delay) * i64(time.Millisecond)
		sid_c, sid_err := strings.clone(ev.session_id, alloc)
		rid_c, rid_err := strings.clone(ev.request_id, alloc)
		if sid_err == .None && rid_err == .None {
			entry := Delayed_Mock_Entry{
				client        = client,
				session_id    = sid_c,
				request_id    = rid_c,
				rule          = rule_copy,
				release_at_ns = release_at,
			}
			enqueued := false
			sync.mutex_lock(&st.mu)
			if !sync.atomic_load_explicit(&st.stopping, .Acquire) {
				if st.timer_thread == nil {
					if th := thread.create(delayed_mock_timer_thread_proc); th != nil {
						th.data = st
						st.timer_thread = th
						thread.start(th)
					}
				}
				if st.timer_thread != nil {
					enqueued = enqueue_delayed_mock(&st.delayed_queue, entry)
				}
			}
			sync.mutex_unlock(&st.mu)
			if enqueued {
				return
			}
			delete(sid_c, alloc)
			delete(rid_c, alloc)
		} else {
			delete(sid_c, alloc)
			delete(rid_c, alloc)
		}
	}

	defer destroy_mock_rule(&rule_copy, alloc)
	if rule_copy.passthrough {
		continue_request_now(client, ev.session_id, ev.request_id, alloc)
	} else {
		fulfill_mock_now(client, ev.session_id, ev.request_id, &rule_copy, alloc)
	}
}

// Install or clear an optional fallback Fetch handler on `Session` (used by chaos network fault injection).
// When installed, unmatched Fetch.requestPaused events dispatch to `hook`, and `mock_clear` preserves Fetch interception.
set_fetch_fallback_hook :: proc(s: ^Session, hook: cdp.Fetch_Handler, user_data: rawptr) {
	if s == nil {
		return
	}
	sync.mutex_lock(&s.fetch_fallback_mu)
	s.fetch_fallback_hook = hook
	s.fetch_fallback_data = user_data
	sync.mutex_unlock(&s.fetch_fallback_mu)
	if hook == nil && s.cdp != nil {
		cdp.drain_async_handlers(s.cdp)
	}
}

mock_add :: proc(s: ^Session, rule: Mock_Rule) -> Driver_Error {
	if s == nil {
		return .Invalid_Argument
	}
	clear_session_error(s)

	resolved_rule := rule
	if len(rule.fail_reason) > 0 {
		norm_reason, ok := normalize_fail_reason(rule.fail_reason)
		if !ok {
			set_session_error(s, "invalid mock fail_reason")
			return .Invalid_Argument
		}
		resolved_rule.fail_reason = norm_reason
	}

	confined_file := ""
	if len(rule.body_file) > 0 {
		p, perr := confine_path_to_workspace(s.workspace_root, rule.body_file, s.allocator)
		if perr != .None {
			if perr == .Path_Escape {
				msg := fmt.aprintf("mock body_file %q escapes workspace root", rule.body_file, allocator = s.allocator)
				set_session_error(s, msg)
				delete(msg, s.allocator)
			}
			return perr
		}
		if !os.is_file(p) {
			delete(p, s.allocator)
			msg := fmt.aprintf("mock body_file %q does not exist", rule.body_file, allocator = s.allocator)
			set_session_error(s, msg)
			delete(msg, s.allocator)
			return .IO_Error
		}
		confined_file = p
		resolved_rule.body_file = confined_file
	}
	defer if len(confined_file) > 0 {
		delete(confined_file, s.allocator)
	}

	if s.mock_state != nil && s.mock_state.session_id != s.session_id {
		// Rebind mock state cleanly when active tab changed after prior tab's mocks were cleared,
		// or tear down old tab's Fetch handler before enabling on the new active tab.
		mock_state_destroy(s)
	}

	if s.mock_state == nil {
		st, err := new(Mock_State, s.allocator)
		if err != .None {
			return .Alloc_Failed
		}
		rules, rerr := make([dynamic]Mock_Rule, 0, 8, s.allocator)
		if rerr != .None {
			free(st, s.allocator)
			return .Alloc_Failed
		}
		dqueue, derr := make([dynamic]Delayed_Mock_Entry, 0, 8, s.allocator)
		if derr != .None {
			delete(rules)
			free(st, s.allocator)
			return .Alloc_Failed
		}
		sid_c, _ := strings.clone(s.session_id, s.allocator)
		st.rules = rules
		st.delayed_queue = dqueue
		st.session_id = sid_c
		st.session = s
		st.allocator = s.allocator
		s.mock_state = st
	}

	cloned, ok := clone_mock_rule(resolved_rule, s.allocator)
	if !ok {
		return .Alloc_Failed
	}

	need_enable := false
	mock_sid := s.mock_state.session_id
	sync.mutex_lock(&s.mock_state.mu)
	_, app_err := append(&s.mock_state.rules, cloned)
	if app_err != .None {
		sync.mutex_unlock(&s.mock_state.mu)
		destroy_mock_rule(&cloned, s.allocator)
		return .Alloc_Failed
	}
	added_idx := len(s.mock_state.rules) - 1
	if !s.mock_state.fetch_active {
		s.mock_state.fetch_active = true
		need_enable = true
	}
	sync.mutex_unlock(&s.mock_state.mu)

	if need_enable {
		cdp.set_fetch_handler(s.cdp, fetch_paused_callback, s.mock_state, mock_sid)
		res, cerr := cdp.call(
			s.cdp,
			mock_sid,
			"Fetch.enable",
			`{"patterns":[{"urlPattern":"*"}]}`,
			5000,
			s.allocator,
		)
		defer cdp.call_result_destroy(&res)
		if cerr != .None || !res.ok {
			// B-P1-5: Rollback handler, fetch_active, and newly appended rule on Fetch.enable failure!
			cdp.set_fetch_handler(s.cdp, nil, nil, mock_sid)
			sync.mutex_lock(&s.mock_state.mu)
			s.mock_state.fetch_active = false
			if added_idx < len(s.mock_state.rules) {
				destroy_mock_rule(&s.mock_state.rules[added_idx], s.mock_state.allocator)
				ordered_remove(&s.mock_state.rules, added_idx)
			}
			sync.mutex_unlock(&s.mock_state.mu)
			set_session_error(s, res.remote_error_msg)
			return .CDP_Failed
		}
	}
	return .None
}

mock_clear :: proc(s: ^Session, url_pattern: string = "") -> Driver_Error {
	if s == nil || s.mock_state == nil {
		return .None
	}
	st := s.mock_state
	sid := st.session_id
	need_disable := false
	sync.mutex_lock(&st.mu)
	if len(url_pattern) == 0 {
		for &r in st.rules {
			destroy_mock_rule(&r, st.allocator)
		}
		clear(&st.rules)
	} else {
		i := 0
		for i < len(st.rules) {
			if st.rules[i].url_pattern == url_pattern {
				destroy_mock_rule(&st.rules[i], st.allocator)
				ordered_remove(&st.rules, i)
			} else {
				i += 1
			}
		}
	}
	has_fallback := false
	sync.mutex_lock(&s.fetch_fallback_mu)
	has_fallback = s.fetch_fallback_hook != nil
	sync.mutex_unlock(&s.fetch_fallback_mu)

	if len(st.rules) == 0 && st.fetch_active && !has_fallback {
		st.fetch_active = false
		need_disable = true
	}
	sync.mutex_unlock(&st.mu)

	if need_disable {
		res, _ := cdp.call(s.cdp, sid, "Fetch.disable", "{}", 3000, s.allocator)
		cdp.call_result_destroy(&res)
		// Blocks until any in-flight fetch callback completes on the original mock session!
		cdp.set_fetch_handler(s.cdp, nil, nil, sid)
	}
	return .None
}

@(require_results)
mock_hit_count :: proc(s: ^Session, url_pattern: string) -> int {
	if s == nil || s.mock_state == nil {
		return 0
	}
	sync.mutex_lock(&s.mock_state.mu)
	defer sync.mutex_unlock(&s.mock_state.mu)
	total := 0
	for r in s.mock_state.rules {
		if len(url_pattern) == 0 || r.url_pattern == url_pattern {
			total += r.hit_count
		}
	}
	return total
}

// Check whether any delayed mock requests are still queued awaiting release.
@(require_results)
mock_has_pending_delayed :: proc(s: ^Session) -> bool {
	if s == nil || s.mock_state == nil {
		return false
	}
	sync.mutex_lock(&s.mock_state.mu)
	defer sync.mutex_unlock(&s.mock_state.mu)
	return len(s.mock_state.delayed_queue) > 0
}

// Bounded wait for pending `Mock_State.delayed_queue` entries to flush (returns true if any entry was waited on).
mock_wait_delayed_flush :: proc(s: ^Session, max_wait_ms: int) -> bool {
	if !mock_has_pending_delayed(s) {
		return false
	}
	eff_ms := max_wait_ms if max_wait_ms > 0 else 1500
	deadline := time.Tick{_nsec = time.tick_now()._nsec + i64(eff_ms) * i64(time.Millisecond)}
	for mock_has_pending_delayed(s) && time.tick_now()._nsec < deadline._nsec {
		time.sleep(15 * time.Millisecond)
	}
	return true
}

@(private)
mock_state_destroy :: proc(s: ^Session) {
	if s == nil || s.mock_state == nil {
		return
	}
	st := s.mock_state
	sid := st.session_id
	sync.atomic_store_explicit(&st.stopping, true, .Release)

	// P0-1: Always unregister using `st.session_id` (NOT `s.session_id`, which may have switched tabs!)
	// and wait for in-flight callbacks BEFORE freeing `st`!
	_ = mock_clear(s, "")
	if st.fetch_active {
		st.fetch_active = false
		res, _ := cdp.call(s.cdp, sid, "Fetch.disable", "{}", 3000, s.allocator)
		cdp.call_result_destroy(&res)
	}
	cdp.set_fetch_handler(s.cdp, nil, nil, sid)

	// Stop and join the single lazy timer thread before draining/freeing the delayed queue.
	sync.mutex_lock(&st.mu)
	timer_th := st.timer_thread
	st.timer_thread = nil
	sync.mutex_unlock(&st.mu)
	if timer_th != nil {
		thread.join(timer_th)
		thread.destroy(timer_th)
	}

	s.mock_state = nil
	a := st.allocator
	for &item in st.delayed_queue {
		delayed_mock_entry_destroy(&item, a)
	}
	delete(st.delayed_queue)
	delete(st.rules)
	delete(st.session_id, a)
	free(st, a)
}
