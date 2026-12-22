#+vet explicit-allocators
package browser_cdp

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:time"
import json "../../json"

@(private)
session_telemetry_create :: proc(allocator: mem.Allocator) -> ^Session_Telemetry {
	tel, err := new(Session_Telemetry, allocator)
	if err != .None {
		return nil
	}
	inflight, merr := make(map[string]int, 32, allocator)
	if merr != .None {
		free(tel, allocator)
		return nil
	}
	tel.allocator = allocator
	tel.ref_count = 1 // Initial reference held by `Client.sessions` map.
	tel.inflight_requests = inflight
	tel.last_network_ns = time.tick_now()._nsec
	tel.dialog_policy = .Auto_Dismiss
	return tel
}

@(private)
session_telemetry_destroy :: proc(tel: ^Session_Telemetry) {
	if tel == nil {
		return
	}
	a := tel.allocator
	for i in 0 ..< tel.console_count {
		delete(tel.console_ring[i].level, a)
		delete(tel.console_ring[i].text, a)
	}
	for i in 0 ..< tel.exception_count {
		delete(tel.exception_ring[i].text, a)
		delete(tel.exception_ring[i].url, a)
	}
	for i in 0 ..< tel.network_count {
		delete(tel.network_ring[i].request_id, a)
		delete(tel.network_ring[i].method, a)
		delete(tel.network_ring[i].url, a)
		delete(tel.network_ring[i].resource_type, a)
		delete(tel.network_ring[i].error_text, a)
	}
	for i in 0 ..< tel.dialog_count {
		delete(tel.dialog_ring[i].dialog_type, a)
		delete(tel.dialog_ring[i].message, a)
		delete(tel.dialog_ring[i].default_prompt, a)
	}
	for k in tel.inflight_requests {
		delete(k, a)
	}
	delete(tel.inflight_requests)
	if len(tel.next_dialog_prompt) > 0 {
		delete(tel.next_dialog_prompt, a)
	}
	free(tel, a)
}

// Acquire a refcounted handle to `Session_Telemetry` (returns nil if session was already removed).
// Every non-nil return MUST be paired with `session_telemetry_release(c, tel)`!
@(private)
session_telemetry_acquire :: proc(
	c: ^Client,
	session_id: string,
	create_if_missing: bool = true,
) -> ^Session_Telemetry {
	if c == nil {
		return nil
	}
	sync.mutex_lock(&c.sessions_mu)
	defer sync.mutex_unlock(&c.sessions_mu)

	if _, was_removed := c.removed_sessions[session_id]; was_removed {
		return nil
	}
	if tel, ok := c.sessions[session_id]; ok {
		tel.ref_count += 1
		return tel
	}
	if !create_if_missing {
		return nil
	}
	tel := session_telemetry_create(c.allocator)
	if tel == nil {
		return nil
	}
	key_copy, err := strings.clone(session_id, c.allocator)
	if err != .None {
		session_telemetry_destroy(tel)
		return nil
	}
	c.sessions[key_copy] = tel
	tel.ref_count += 1 // Caller's acquired reference (map holds 1, caller holds 1).
	return tel
}

@(private)
session_telemetry_release :: proc(c: ^Client, tel: ^Session_Telemetry) {
	if c == nil || tel == nil {
		return
	}
	should_free := false
	sync.mutex_lock(&c.sessions_mu)
	tel.ref_count -= 1
	if tel.ref_count == 0 && tel.removed {
		should_free = true
	}
	sync.mutex_unlock(&c.sessions_mu)

	if should_free {
		session_telemetry_destroy(tel)
	}
}

// Explicitly register a session's telemetry bucket (removes it from removed_sessions if reused).
session_telemetry_register :: proc(c: ^Client, session_id: string) {
	if c == nil {
		return
	}
	sync.mutex_lock(&c.sessions_mu)
	// Clear from removed_sessions if somehow reused.
	rem_key := ""
	rem_found := false
	for k in c.removed_sessions {
		if k == session_id {
			rem_key = k
			rem_found = true
			break
		}
	}
	if rem_found {
		delete_key(&c.removed_sessions, rem_key)
		delete(rem_key, c.allocator)
	}
	if _, ok := c.sessions[session_id]; !ok {
		tel := session_telemetry_create(c.allocator)
		if tel != nil {
			if kc, err := strings.clone(session_id, c.allocator); err == .None {
				c.sessions[kc] = tel
			} else {
				session_telemetry_destroy(tel)
			}
		}
	}
	sync.mutex_unlock(&c.sessions_mu)
}

// Safely remove a session's telemetry without risking UAF against concurrent reader_loop events!
session_telemetry_remove :: proc(c: ^Client, session_id: string) {
	if c == nil {
		return
	}
	should_free := false
	tel_to_free: ^Session_Telemetry = nil

	sync.mutex_lock(&c.sessions_mu)
	if _, already := c.removed_sessions[session_id]; !already {
		if rk, err := strings.clone(session_id, c.allocator); err == .None {
			c.removed_sessions[rk] = {}
		}
	}
	found_key := ""
	found := false
	tel: ^Session_Telemetry
	for k, v in c.sessions {
		if k == session_id {
			found_key = k
			tel = v
			found = true
			break
		}
	}
	if found {
		delete_key(&c.sessions, found_key)
		delete(found_key, c.allocator)
		tel.removed = true
		tel.ref_count -= 1 // Release map's reference.
		if tel.ref_count == 0 {
			should_free = true
			tel_to_free = tel
		}
	}
	sync.mutex_unlock(&c.sessions_mu)

	if should_free && tel_to_free != nil {
		session_telemetry_destroy(tel_to_free)
	}
}

session_set_dialog_policy :: proc(c: ^Client, session_id: string, policy: Dialog_Policy) {
	tel := session_telemetry_acquire(c, session_id)
	if tel == nil {
		return
	}
	defer session_telemetry_release(c, tel)
	sync.mutex_lock(&tel.mu)
	defer sync.mutex_unlock(&tel.mu)
	tel.dialog_policy = policy
}

session_set_next_dialog :: proc(
	c: ^Client,
	session_id: string,
	accept: bool,
	prompt_text: string = "",
	has_prompt_text: bool = false,
) {
	tel := session_telemetry_acquire(c, session_id)
	if tel == nil {
		return
	}
	defer session_telemetry_release(c, tel)
	sync.mutex_lock(&tel.mu)
	defer sync.mutex_unlock(&tel.mu)
	if len(tel.next_dialog_prompt) > 0 {
		delete(tel.next_dialog_prompt, tel.allocator)
		tel.next_dialog_prompt = ""
	}
	tel.has_next_dialog_action = true
	tel.next_dialog_accept = accept
	tel.has_next_dialog_prompt = has_prompt_text || len(prompt_text) > 0
	if len(prompt_text) > 0 {
		tel.next_dialog_prompt, _ = strings.clone(prompt_text, tel.allocator)
	}
}

session_reset_navigation_state :: proc(c: ^Client, session_id: string) {
	tel := session_telemetry_acquire(c, session_id)
	if tel == nil {
		return
	}
	defer session_telemetry_release(c, tel)
	sync.mutex_lock(&tel.mu)
	defer sync.mutex_unlock(&tel.mu)
	tel.load_event_fired = false
	tel.dom_content_loaded = false
	tel.lifecycle_network_idle = false
	// A-P1-11: Reset stale inflight map & refresh activity timestamp on new navigation.
	for k in tel.inflight_requests {
		delete(k, tel.allocator)
	}
	clear(&tel.inflight_requests)
	tel.inflight_count = 0
	tel.last_network_ns = time.tick_now()._nsec
}

session_nav_state :: proc(
	c: ^Client,
	session_id: string,
) -> (nav_seq: u64, load_fired: bool, dcl_fired: bool, lifecycle_idle: bool) {
	tel := session_telemetry_acquire(c, session_id)
	if tel == nil {
		return 0, false, false, false
	}
	defer session_telemetry_release(c, tel)
	sync.mutex_lock(&tel.mu)
	defer sync.mutex_unlock(&tel.mu)
	return tel.frame_navigated_seq, tel.load_event_fired, tel.dom_content_loaded, tel.lifecycle_network_idle
}

session_nav_seq :: proc(c: ^Client, session_id: string) -> u64 {
	seq, _, _, _ := session_nav_state(c, session_id)
	return seq
}

session_touch_network_activity :: proc(c: ^Client, session_id: string) {
	tel := session_telemetry_acquire(c, session_id)
	if tel == nil {
		return
	}
	defer session_telemetry_release(c, tel)
	sync.mutex_lock(&tel.mu)
	tel.last_network_ns = time.tick_now()._nsec
	sync.mutex_unlock(&tel.mu)
}

session_is_network_idle :: proc(c: ^Client, session_id: string, idle_window_ms: int) -> bool {
	tel := session_telemetry_acquire(c, session_id)
	if tel == nil {
		return true
	}
	defer session_telemetry_release(c, tel)
	sync.mutex_lock(&tel.mu)
	defer sync.mutex_unlock(&tel.mu)
	if tel.inflight_count > 0 {
		return false
	}
	elapsed_ms := (time.tick_now()._nsec - tel.last_network_ns) / i64(time.Millisecond)
	return elapsed_ms >= i64(idle_window_ms)
}

@(require_results)
session_console_snapshot :: proc(
	c: ^Client,
	session_id: string,
	max_items: int,
	allocator: mem.Allocator,
) -> []Console_Entry {
	tel := session_telemetry_acquire(c, session_id, false)
	if tel == nil {
		return nil
	}
	defer session_telemetry_release(c, tel)
	sync.mutex_lock(&tel.mu)
	defer sync.mutex_unlock(&tel.mu)
	if tel.console_count == 0 {
		return nil
	}
	take := min(tel.console_count, max_items) if max_items > 0 else tel.console_count
	out, err := make([]Console_Entry, take, allocator)
	if err != .None {
		return nil
	}
	start := (tel.console_head - take + CONSOLE_RING_CAP) % CONSOLE_RING_CAP
	for i in 0 ..< take {
		src := tel.console_ring[(start + i) % CONSOLE_RING_CAP]
		lvl, _ := strings.clone(src.level, allocator)
		txt, _ := strings.clone(src.text, allocator)
		out[i] = Console_Entry{
			level        = lvl,
			text         = txt,
			timestamp_ms = src.timestamp_ms,
			seq          = src.seq,
		}
	}
	return out
}

// Read monotonic push sequence counters for console, exception, and network rings in O(1).
@(require_results)
session_telemetry_seqs :: proc(
	c: ^Client,
	session_id: string,
) -> (
	console_seq: u64,
	exception_seq: u64,
	network_seq: u64,
) {
	tel := session_telemetry_acquire(c, session_id, false)
	if tel == nil {
		return 0, 0, 0
	}
	defer session_telemetry_release(c, tel)
	sync.mutex_lock(&tel.mu)
	defer sync.mutex_unlock(&tel.mu)
	return tel.console_seq, tel.exception_seq, tel.network_seq
}

// O(1) wrap-safe delta query returning all retained console entries pushed after `since_seq`.
@(require_results)
session_telemetry_console_since :: proc(
	c: ^Client,
	session_id: string,
	since_seq: u64,
	allocator: mem.Allocator,
) -> []Console_Entry {
	tel := session_telemetry_acquire(c, session_id, false)
	if tel == nil {
		return nil
	}
	defer session_telemetry_release(c, tel)
	sync.mutex_lock(&tel.mu)
	defer sync.mutex_unlock(&tel.mu)
	if tel.console_count == 0 || since_seq >= tel.console_seq {
		return nil
	}
	delta := tel.console_seq - since_seq
	take := int(min(delta, u64(tel.console_count)))
	out, err := make([]Console_Entry, take, allocator)
	if err != .None {
		return nil
	}
	start := (tel.console_head - take + CONSOLE_RING_CAP) % CONSOLE_RING_CAP
	for i in 0 ..< take {
		src := tel.console_ring[(start + i) % CONSOLE_RING_CAP]
		lvl, _ := strings.clone(src.level, allocator)
		txt, _ := strings.clone(src.text, allocator)
		out[i] = Console_Entry{
			level        = lvl,
			text         = txt,
			timestamp_ms = src.timestamp_ms,
			seq          = src.seq,
		}
	}
	return out
}

console_snapshot_destroy :: proc(entries: []Console_Entry, allocator: mem.Allocator) {
	for e in entries {
		delete(e.level, allocator)
		delete(e.text, allocator)
	}
	delete(entries, allocator)
}

@(require_results)
session_network_snapshot :: proc(
	c: ^Client,
	session_id: string,
	max_items: int,
	allocator: mem.Allocator,
) -> []Network_Entry {
	tel := session_telemetry_acquire(c, session_id, false)
	if tel == nil {
		return nil
	}
	defer session_telemetry_release(c, tel)
	sync.mutex_lock(&tel.mu)
	defer sync.mutex_unlock(&tel.mu)
	if tel.network_count == 0 {
		return nil
	}
	take := min(tel.network_count, max_items) if max_items > 0 else tel.network_count
	out, err := make([]Network_Entry, take, allocator)
	if err != .None {
		return nil
	}
	start := (tel.network_head - take + NETWORK_RING_CAP) % NETWORK_RING_CAP
	for i in 0 ..< take {
		src := tel.network_ring[(start + i) % NETWORK_RING_CAP]
		rid, _ := strings.clone(src.request_id, allocator)
		mth, _ := strings.clone(src.method, allocator)
		u, _ := strings.clone(src.url, allocator)
		rt, _ := strings.clone(src.resource_type, allocator)
		et, _ := strings.clone(src.error_text, allocator)
		out[i] = Network_Entry{
			request_id    = rid,
			method        = mth,
			url           = u,
			resource_type = rt,
			error_text    = et,
			status        = src.status,
			failed        = src.failed,
			seq           = src.seq,
		}
	}
	return out
}

// O(1) wrap-safe delta query returning all retained network entries pushed after `since_seq`.
@(require_results)
session_telemetry_network_since :: proc(
	c: ^Client,
	session_id: string,
	since_seq: u64,
	allocator: mem.Allocator,
) -> []Network_Entry {
	tel := session_telemetry_acquire(c, session_id, false)
	if tel == nil {
		return nil
	}
	defer session_telemetry_release(c, tel)
	sync.mutex_lock(&tel.mu)
	defer sync.mutex_unlock(&tel.mu)
	if tel.network_count == 0 || since_seq >= tel.network_seq {
		return nil
	}
	delta := tel.network_seq - since_seq
	take := int(min(delta, u64(tel.network_count)))
	out, err := make([]Network_Entry, take, allocator)
	if err != .None {
		return nil
	}
	start := (tel.network_head - take + NETWORK_RING_CAP) % NETWORK_RING_CAP
	for i in 0 ..< take {
		src := tel.network_ring[(start + i) % NETWORK_RING_CAP]
		rid, _ := strings.clone(src.request_id, allocator)
		mth, _ := strings.clone(src.method, allocator)
		u, _ := strings.clone(src.url, allocator)
		rt, _ := strings.clone(src.resource_type, allocator)
		et, _ := strings.clone(src.error_text, allocator)
		out[i] = Network_Entry{
			request_id    = rid,
			method        = mth,
			url           = u,
			resource_type = rt,
			error_text    = et,
			status        = src.status,
			failed        = src.failed,
			seq           = src.seq,
		}
	}
	return out
}

network_snapshot_destroy :: proc(entries: []Network_Entry, allocator: mem.Allocator) {
	for e in entries {
		delete(e.request_id, allocator)
		delete(e.method, allocator)
		delete(e.url, allocator)
		delete(e.resource_type, allocator)
		delete(e.error_text, allocator)
	}
	delete(entries, allocator)
}

@(require_results)
session_dialog_snapshot :: proc(
	c: ^Client,
	session_id: string,
	max_items: int,
	allocator: mem.Allocator,
) -> []Dialog_Entry {
	tel := session_telemetry_acquire(c, session_id, false)
	if tel == nil {
		return nil
	}
	defer session_telemetry_release(c, tel)
	sync.mutex_lock(&tel.mu)
	defer sync.mutex_unlock(&tel.mu)
	if tel.dialog_count == 0 {
		return nil
	}
	take := min(tel.dialog_count, max_items) if max_items > 0 else tel.dialog_count
	out, err := make([]Dialog_Entry, take, allocator)
	if err != .None {
		return nil
	}
	start := (tel.dialog_head - take + DIALOG_RING_CAP) % DIALOG_RING_CAP
	for i in 0 ..< take {
		src := tel.dialog_ring[(start + i) % DIALOG_RING_CAP]
		dt, _ := strings.clone(src.dialog_type, allocator)
		msg, _ := strings.clone(src.message, allocator)
		dp, _ := strings.clone(src.default_prompt, allocator)
		out[i] = Dialog_Entry{
			dialog_type    = dt,
			message        = msg,
			default_prompt = dp,
			handled        = src.handled,
			accepted       = src.accepted,
		}
	}
	return out
}

dialog_snapshot_destroy :: proc(entries: []Dialog_Entry, allocator: mem.Allocator) {
	for e in entries {
		delete(e.dialog_type, allocator)
		delete(e.message, allocator)
		delete(e.default_prompt, allocator)
	}
	delete(entries, allocator)
}

@(require_results)
session_exception_snapshot :: proc(
	c: ^Client,
	session_id: string,
	max_items: int,
	allocator: mem.Allocator,
) -> []Exception_Entry {
	tel := session_telemetry_acquire(c, session_id, false)
	if tel == nil {
		return nil
	}
	defer session_telemetry_release(c, tel)
	sync.mutex_lock(&tel.mu)
	defer sync.mutex_unlock(&tel.mu)
	if tel.exception_count == 0 {
		return nil
	}
	take := min(tel.exception_count, max_items) if max_items > 0 else tel.exception_count
	out, err := make([]Exception_Entry, take, allocator)
	if err != .None {
		return nil
	}
	start := (tel.exception_head - take + EXCEPTION_RING_CAP) % EXCEPTION_RING_CAP
	for i in 0 ..< take {
		src := tel.exception_ring[(start + i) % EXCEPTION_RING_CAP]
		txt, _ := strings.clone(src.text, allocator)
		u, _ := strings.clone(src.url, allocator)
		out[i] = Exception_Entry{
			text   = txt,
			url    = u,
			line   = src.line,
			column = src.column,
			seq    = src.seq,
		}
	}
	return out
}

// O(1) wrap-safe delta query returning all retained exception entries pushed after `since_seq`.
@(require_results)
session_telemetry_exceptions_since :: proc(
	c: ^Client,
	session_id: string,
	since_seq: u64,
	allocator: mem.Allocator,
) -> []Exception_Entry {
	tel := session_telemetry_acquire(c, session_id, false)
	if tel == nil {
		return nil
	}
	defer session_telemetry_release(c, tel)
	sync.mutex_lock(&tel.mu)
	defer sync.mutex_unlock(&tel.mu)
	if tel.exception_count == 0 || since_seq >= tel.exception_seq {
		return nil
	}
	delta := tel.exception_seq - since_seq
	take := int(min(delta, u64(tel.exception_count)))
	out, err := make([]Exception_Entry, take, allocator)
	if err != .None {
		return nil
	}
	start := (tel.exception_head - take + EXCEPTION_RING_CAP) % EXCEPTION_RING_CAP
	for i in 0 ..< take {
		src := tel.exception_ring[(start + i) % EXCEPTION_RING_CAP]
		txt, _ := strings.clone(src.text, allocator)
		u, _ := strings.clone(src.url, allocator)
		out[i] = Exception_Entry{
			text   = txt,
			url    = u,
			line   = src.line,
			column = src.column,
			seq    = src.seq,
		}
	}
	return out
}

exception_snapshot_destroy :: proc(entries: []Exception_Entry, allocator: mem.Allocator) {
	for e in entries {
		delete(e.text, allocator)
		delete(e.url, allocator)
	}
	delete(entries, allocator)
}

@(private = "file")
push_console :: proc(tel: ^Session_Telemetry, level, text: string, ts: f64) {
	sync.mutex_lock(&tel.mu)
	defer sync.mutex_unlock(&tel.mu)

	slot := tel.console_head
	if tel.console_count == CONSOLE_RING_CAP {
		delete(tel.console_ring[slot].level, tel.allocator)
		delete(tel.console_ring[slot].text, tel.allocator)
	} else {
		tel.console_count += 1
	}
	lvl, _ := strings.clone(level, tel.allocator)
	txt, _ := strings.clone(text, tel.allocator)
	tel.console_seq += 1
	tel.console_ring[slot] = Console_Entry{
		level        = lvl,
		text         = txt,
		timestamp_ms = ts,
		seq          = tel.console_seq,
	}
	tel.console_head = (slot + 1) % CONSOLE_RING_CAP
}

@(private = "file")
push_exception :: proc(tel: ^Session_Telemetry, text, url: string, line, col: i64) {
	sync.mutex_lock(&tel.mu)
	defer sync.mutex_unlock(&tel.mu)

	slot := tel.exception_head
	if tel.exception_count == EXCEPTION_RING_CAP {
		delete(tel.exception_ring[slot].text, tel.allocator)
		delete(tel.exception_ring[slot].url, tel.allocator)
	} else {
		tel.exception_count += 1
	}
	txt, _ := strings.clone(text, tel.allocator)
	u, _ := strings.clone(url, tel.allocator)
	tel.exception_seq += 1
	tel.exception_ring[slot] = Exception_Entry{
		text   = txt,
		url    = u,
		line   = line,
		column = col,
		seq    = tel.exception_seq,
	}
	tel.exception_head = (slot + 1) % EXCEPTION_RING_CAP
}

@(private = "file")
is_long_lived_stream :: proc "contextless" (resource_type: string) -> bool {
	return resource_type == "EventSource" || resource_type == "WebSocket"
}

@(private)
handle_cdp_event :: proc(
	c: ^Client,
	session_id: string,
	method: string,
	params: ^json.Object,
) {
	switch method {
	case "Fetch.requestPaused":
		if params == nil {
			return
		}
		req_id, _ := json.object_get_string(params, "requestId")
		res_type, _ := json.object_get_string(params, "resourceType")
		status_code, _ := json.object_get_int(params, "responseStatusCode")
		url := ""
		req_method := "GET"
		if req_obj, ok := json.object_get_object(params, "request"); ok {
			url, _ = json.object_get_string(req_obj, "url")
			if m, mok := json.object_get_string(req_obj, "method"); mok {
				req_method = m
			}
		}
		sid_c, _ := strings.clone(session_id, c.allocator)
		rid_c, _ := strings.clone(req_id, c.allocator)
		url_c, _ := strings.clone(url, c.allocator)
		mth_c, _ := strings.clone(req_method, c.allocator)
		rt_c, _ := strings.clone(res_type, c.allocator)
		enqueue_async_event(c, Async_Event{
			kind  = .Fetch_Paused,
			fetch = Fetch_Paused_Event{
				session_id           = sid_c,
				request_id           = rid_c,
				url                  = url_c,
				method               = mth_c,
				resource_type        = rt_c,
				response_status_code = status_code,
				allocator            = c.allocator,
			},
		})

	case "Page.screencastFrame":
		if params == nil {
			return
		}
		frame_session, _ := json.object_get_int(params, "sessionId")
		data_b64, _ := json.object_get_string(params, "data")
		ts: f64
		dw, dh: i64
		if meta, ok := json.object_get_object(params, "metadata"); ok {
			ts, _ = json.object_get_number(meta, "timestamp")
			w_f, _ := json.object_get_number(meta, "deviceWidth")
			h_f, _ := json.object_get_number(meta, "deviceHeight")
			dw = i64(w_f)
			dh = i64(h_f)
		}
		sid_c, _ := strings.clone(session_id, c.allocator)
		data_c, _ := strings.clone(data_b64, c.allocator)
		// A-P0-11: Page.screencastFrameAck is sent from async_dispatch_loop (never blocking reader_loop!).
		enqueue_async_event(c, Async_Event{
			kind       = .Screencast_Frame,
			screencast = Screencast_Frame_Event{
				session_id    = sid_c,
				data_b64      = data_c,
				frame_session = frame_session,
				timestamp     = ts,
				device_width  = dw,
				device_height = dh,
				allocator     = c.allocator,
			},
		})

	case "Page.javascriptDialogOpening":
		if params == nil {
			return
		}
		tel := session_telemetry_acquire(c, session_id)
		if tel == nil {
			return
		}
		defer session_telemetry_release(c, tel)

		dtype, _ := json.object_get_string(params, "type")
		msg, _ := json.object_get_string(params, "message")
		def_prompt, _ := json.object_get_string(params, "defaultPrompt")

		accept := false
		has_prompt := false
		prompt_text := ""
		sync.mutex_lock(&tel.mu)
		if tel.has_next_dialog_action {
			accept = tel.next_dialog_accept
			has_prompt = tel.has_next_dialog_prompt
			if len(tel.next_dialog_prompt) > 0 {
				prompt_text, _ = strings.clone(tel.next_dialog_prompt, c.allocator)
				delete(tel.next_dialog_prompt, tel.allocator)
				tel.next_dialog_prompt = ""
			}
			tel.has_next_dialog_action = false
			tel.has_next_dialog_prompt = false
		} else {
			accept = tel.dialog_policy == .Auto_Accept
		}

		slot := tel.dialog_head
		if tel.dialog_count == DIALOG_RING_CAP {
			delete(tel.dialog_ring[slot].dialog_type, tel.allocator)
			delete(tel.dialog_ring[slot].message, tel.allocator)
			delete(tel.dialog_ring[slot].default_prompt, tel.allocator)
		} else {
			tel.dialog_count += 1
		}
		dt_c, _ := strings.clone(dtype, tel.allocator)
		msg_c, _ := strings.clone(msg, tel.allocator)
		dp_c, _ := strings.clone(def_prompt, tel.allocator)
		tel.dialog_ring[slot] = Dialog_Entry{
			dialog_type    = dt_c,
			message        = msg_c,
			default_prompt = dp_c,
			handled        = true,
			accepted       = accept,
		}
		tel.dialog_head = (slot + 1) % DIALOG_RING_CAP
		sync.mutex_unlock(&tel.mu)

		sid_c, _ := strings.clone(session_id, c.allocator)
		enqueue_async_event(c, Async_Event{
			kind   = .Dialog_Handle,
			dialog = Dialog_Opening_Event{
				session_id      = sid_c,
				accept          = accept,
				has_prompt_text = has_prompt,
				prompt_text     = prompt_text,
				allocator       = c.allocator,
			},
		})

	case "Runtime.consoleAPICalled":
		if params == nil {
			return
		}
		tel := session_telemetry_acquire(c, session_id)
		if tel == nil {
			return
		}
		defer session_telemetry_release(c, tel)
		level, _ := json.object_get_string(params, "type")
		ts, _ := json.object_get_number(params, "timestamp")
		b := strings.builder_make(0, 128, c.allocator)
		defer strings.builder_destroy(&b)
		if args, ok := json.object_get_array(params, "args"); ok {
			for i in 0 ..< len(args) {
				if i > 0 {
					strings.write_byte(&b, ' ')
				}
				if arg_obj, aok := json.value_object(&args[i]); aok {
					if v_member, vok := json.object_get(arg_obj, "value"); vok {
						switch v_member.value.kind {
						case .String:
							s, _ := json.value_string(&v_member.value)
							strings.write_string(&b, s)
						case .Int:
							n, _ := json.value_int(&v_member.value)
							fmt.sbprintf(&b, "%d", n)
						case .Float:
							f, _ := json.value_float(&v_member.value)
							fmt.sbprintf(&b, "%g", f)
						case .Bool:
							bv, _ := json.value_bool(&v_member.value)
							strings.write_string(&b, "true" if bv else "false")
						case .Null:
							strings.write_string(&b, "null")
						case .Array, .Object:
							if desc, dok := json.object_get_string(arg_obj, "description"); dok {
								strings.write_string(&b, desc)
							}
						}
					} else if desc, dok := json.object_get_string(arg_obj, "description"); dok {
						strings.write_string(&b, desc)
					}
				}
			}
		}
		push_console(tel, level, strings.to_string(b), ts)

	case "Log.entryAdded":
		if params == nil {
			return
		}
		tel := session_telemetry_acquire(c, session_id)
		if tel == nil {
			return
		}
		defer session_telemetry_release(c, tel)
		if entry, ok := json.object_get_object(params, "entry"); ok {
			lvl, _ := json.object_get_string(entry, "level")
			txt, _ := json.object_get_string(entry, "text")
			ts, _ := json.object_get_number(entry, "timestamp")
			push_console(tel, lvl, txt, ts)
		}

	case "Runtime.exceptionThrown":
		if params == nil {
			return
		}
		tel := session_telemetry_acquire(c, session_id)
		if tel == nil {
			return
		}
		defer session_telemetry_release(c, tel)
		if details, ok := json.object_get_object(params, "exceptionDetails"); ok {
			txt, _ := json.object_get_string(details, "text")
			if exc, eok := json.object_get_object(details, "exception"); eok {
				if desc, dok := json.object_get_string(exc, "description"); dok && len(desc) > 0 {
					txt = desc
				}
			}
			u, _ := json.object_get_string(details, "url")
			line, _ := json.object_get_int(details, "lineNumber")
			col, _ := json.object_get_int(details, "columnNumber")
			push_exception(tel, txt, u, line, col)
		}

	case "Network.requestWillBeSent":
		if params == nil {
			return
		}
		tel := session_telemetry_acquire(c, session_id)
		if tel == nil {
			return
		}
		defer session_telemetry_release(c, tel)
		req_id, _ := json.object_get_string(params, "requestId")
		res_type, _ := json.object_get_string(params, "type")
		url := ""
		req_method := "GET"
		if req_obj, ok := json.object_get_object(params, "request"); ok {
			url, _ = json.object_get_string(req_obj, "url")
			if m, mok := json.object_get_string(req_obj, "method"); mok {
				req_method = m
			}
		}
		sync.mutex_lock(&tel.mu)
		defer sync.mutex_unlock(&tel.mu)

		slot := tel.network_head
		if tel.network_count == NETWORK_RING_CAP {
			// Evict any stale inflight_requests pointer referencing the overwritten slot.
			old_rid := tel.network_ring[slot].request_id
			if mapped_slot, has_old := tel.inflight_requests[old_rid]; has_old && mapped_slot == slot {
				remove_inflight(tel, old_rid)
			}
			delete(tel.network_ring[slot].request_id, tel.allocator)
			delete(tel.network_ring[slot].method, tel.allocator)
			delete(tel.network_ring[slot].url, tel.allocator)
			delete(tel.network_ring[slot].resource_type, tel.allocator)
			delete(tel.network_ring[slot].error_text, tel.allocator)
		} else {
			tel.network_count += 1
		}
		rid_c, _ := strings.clone(req_id, tel.allocator)
		mth_c, _ := strings.clone(req_method, tel.allocator)
		url_c, _ := strings.clone(url, tel.allocator)
		rt_c, _ := strings.clone(res_type, tel.allocator)
		tel.network_seq += 1
		tel.network_ring[slot] = Network_Entry{
			request_id    = rid_c,
			method        = mth_c,
			url           = url_c,
			resource_type = rt_c,
			seq           = tel.network_seq,
		}
		tel.network_head = (slot + 1) % NETWORK_RING_CAP

		// A-P1-11: Exclude EventSource & WebSocket from inflight tracking; update slot on redirects.
		if !is_long_lived_stream(res_type) {
			if _, already := tel.inflight_requests[req_id]; already {
				tel.inflight_requests[req_id] = slot
			} else {
				if key_c, kerr := strings.clone(req_id, tel.allocator); kerr == .None {
					tel.inflight_requests[key_c] = slot
					tel.inflight_count += 1
				}
			}
		}
		tel.last_network_ns = time.tick_now()._nsec

	case "Network.responseReceived":
		if params == nil {
			return
		}
		tel := session_telemetry_acquire(c, session_id)
		if tel == nil {
			return
		}
		defer session_telemetry_release(c, tel)
		req_id, _ := json.object_get_string(params, "requestId")
		status: i64
		if resp_obj, ok := json.object_get_object(params, "response"); ok {
			status, _ = json.object_get_int(resp_obj, "status")
		}
		sync.mutex_lock(&tel.mu)
		defer sync.mutex_unlock(&tel.mu)
		if slot, ok := tel.inflight_requests[req_id]; ok && slot >= 0 && slot < NETWORK_RING_CAP {
			if tel.network_ring[slot].request_id == req_id {
				tel.network_ring[slot].status = status
			}
		} else {
			// Also update recent non-inflight entry (e.g. EventSource/WebSocket).
			for i := 0; i < tel.network_count; i += 1 {
				idx := (tel.network_head - 1 - i + NETWORK_RING_CAP) % NETWORK_RING_CAP
				if tel.network_ring[idx].request_id == req_id {
					tel.network_ring[idx].status = status
					break
				}
			}
		}
		tel.last_network_ns = time.tick_now()._nsec

	case "Network.loadingFinished":
		if params == nil {
			return
		}
		tel := session_telemetry_acquire(c, session_id)
		if tel == nil {
			return
		}
		defer session_telemetry_release(c, tel)
		req_id, _ := json.object_get_string(params, "requestId")
		sync.mutex_lock(&tel.mu)
		defer sync.mutex_unlock(&tel.mu)
		remove_inflight(tel, req_id)
		tel.last_network_ns = time.tick_now()._nsec

	case "Network.loadingFailed":
		if params == nil {
			return
		}
		tel := session_telemetry_acquire(c, session_id)
		if tel == nil {
			return
		}
		defer session_telemetry_release(c, tel)
		req_id, _ := json.object_get_string(params, "requestId")
		err_txt, _ := json.object_get_string(params, "errorText")
		sync.mutex_lock(&tel.mu)
		defer sync.mutex_unlock(&tel.mu)
		if slot, ok := tel.inflight_requests[req_id]; ok && slot >= 0 && slot < NETWORK_RING_CAP {
			if tel.network_ring[slot].request_id == req_id {
				tel.network_ring[slot].failed = true
				delete(tel.network_ring[slot].error_text, tel.allocator)
				tel.network_ring[slot].error_text, _ = strings.clone(err_txt, tel.allocator)
			}
		}
		remove_inflight(tel, req_id)
		tel.last_network_ns = time.tick_now()._nsec

	case "Page.loadEventFired":
		if tel := session_telemetry_acquire(c, session_id); tel != nil {
			defer session_telemetry_release(c, tel)
			sync.mutex_lock(&tel.mu)
			tel.load_event_fired = true
			sync.mutex_unlock(&tel.mu)
		}

	case "Page.domContentEventFired":
		if tel := session_telemetry_acquire(c, session_id); tel != nil {
			defer session_telemetry_release(c, tel)
			sync.mutex_lock(&tel.mu)
			tel.dom_content_loaded = true
			sync.mutex_unlock(&tel.mu)
		}

	case "Page.lifecycleEvent":
		if params == nil {
			return
		}
		if name, ok := json.object_get_string(params, "name"); ok && name == "networkIdle" {
			if tel := session_telemetry_acquire(c, session_id); tel != nil {
				defer session_telemetry_release(c, tel)
				sync.mutex_lock(&tel.mu)
				tel.lifecycle_network_idle = true
				sync.mutex_unlock(&tel.mu)
			}
		}

	case "Page.frameNavigated":
		if tel := session_telemetry_acquire(c, session_id); tel != nil {
			defer session_telemetry_release(c, tel)
			sync.mutex_lock(&tel.mu)
			tel.frame_navigated_seq += 1
			sync.mutex_unlock(&tel.mu)
		}
	}
}

@(private = "file")
remove_inflight :: proc(tel: ^Session_Telemetry, req_id: string) {
	found_k := ""
	found := false
	for k in tel.inflight_requests {
		if k == req_id {
			found_k = k
			found = true
			break
		}
	}
	if found {
		delete_key(&tel.inflight_requests, found_k)
		delete(found_k, tel.allocator)
		if tel.inflight_count > 0 {
			tel.inflight_count -= 1
		}
	}
}
