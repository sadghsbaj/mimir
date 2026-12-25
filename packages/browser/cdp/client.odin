#+vet explicit-allocators
package browser_cdp

import "core:mem"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "mimir:arena"
import "mimir:source"
import json "../../json"
import bws "mimir_browser:ws"

@(private)
Pending_Call :: struct {
	cond:              sync.Cond,
	done:              bool,
	err:               CDP_Error,
	raw_frame:         string,
	remote_error_msg:  string,
	remote_error_code: i64,
	allocator:         mem.Allocator,
}

Client :: struct {
	ws:                  ^bws.Client,
	allocator:           mem.Allocator,
	next_id:             i64,

	pending_mu:          sync.Mutex,
	pending:             map[i64]^Pending_Call,

	sessions_mu:         sync.Mutex,
	sessions:            map[string]^Session_Telemetry,
	removed_sessions:    map[string]struct{},

	// Bounded per-client download tracking (Browser.downloadWillBegin / downloadProgress).
	downloads_mu:        sync.Mutex,
	downloads_cond:      sync.Cond,
	downloads:           [DOWNLOAD_RING_CAP]Download_Entry,
	downloads_head:      int,
	downloads_count:     int,
	downloads_seq:       u64,

	// Discovered target tracking (Target.targetCreated / InfoChanged / Destroyed) for multi-tab/popup isolation.
	targets_mu:          sync.Mutex,
	targets_cond:        sync.Cond,
	targets:             map[string]Target_Info,
	targets_seq:         u64,

	// Auto-attached OOPIF iframe child sessions (Target.attachedToTarget / detachedFromTarget).
	child_frames_mu:     sync.Mutex,
	child_frames:        map[string]Child_Frame_Session,
	child_frames_seq:    u64,

	// Per-session handlers + in-flight callback barrier (fixes multi-session clobbering & destroy UAF!).
	handler_mu:          sync.Mutex,
	handler_done_cond:   sync.Cond,
	handler_inflight:    int,
	fetch_handlers:      map[string]Fetch_Handler_Entry,
	screencast_handlers: map[string]Screencast_Handler_Entry,

	// Bounded O(1) circular ring for screencast/child-frame events, dedicated priority ring for dialogs,
	// and a growable queue for Fetch.requestPaused so paused network requests are NEVER evicted!
	async_mu:            sync.Mutex,
	async_cond:          sync.Cond,
	async_ring:          [ASYNC_QUEUE_CAP]Async_Event,
	async_head:          int,
	async_count:         int,
	fetch_queue:         [dynamic]Fetch_Paused_Event,
	fetch_head:          int,
	dialog_ring:         [DIALOG_RING_CAP]Async_Event,
	dialog_head:         int,
	dialog_count:        int,
	async_stop:          bool,

	reader_thread:       ^thread.Thread,
	async_thread:        ^thread.Thread,
	closed:              bool,
	chaos_telemetry:     bool, // Atomic flag (default false): enables POST/PUT/PATCH FNV-1a body hashing & timestamps.
}

set_chaos_telemetry :: proc(c: ^Client, enabled: bool) {
	if c == nil {
		return
	}
	sync.atomic_store_explicit(&c.chaos_telemetry, enabled, .Relaxed)
}

// Register/unregister a Fetch handler for `session_id` (empty `session_id` sets default fallback).
// When unregistering (`handler == nil`), waits for any in-flight callback to finish before returning!
set_fetch_handler :: proc(
	c: ^Client,
	handler: Fetch_Handler,
	user_data: rawptr,
	session_id: string = "",
) {
	if c == nil {
		return
	}
	sync.mutex_lock(&c.handler_mu)
	if handler == nil {
		remove_handler_entry(&c.fetch_handlers, session_id, c.allocator)
		for c.handler_inflight > 0 {
			sync.cond_wait(&c.handler_done_cond, &c.handler_mu)
		}
	} else {
		upsert_handler_entry(&c.fetch_handlers, session_id, Fetch_Handler_Entry{handler = handler, user_data = user_data}, c.allocator)
	}
	sync.mutex_unlock(&c.handler_mu)
}

// Register/unregister a Screencast handler for `session_id` (empty `session_id` sets default fallback).
// When unregistering (`handler == nil`), waits for any in-flight callback to finish before returning!
set_screencast_handler :: proc(
	c: ^Client,
	handler: Screencast_Handler,
	user_data: rawptr,
	session_id: string = "",
) {
	if c == nil {
		return
	}
	sync.mutex_lock(&c.handler_mu)
	if handler == nil {
		remove_handler_entry(&c.screencast_handlers, session_id, c.allocator)
		for c.handler_inflight > 0 {
			sync.cond_wait(&c.handler_done_cond, &c.handler_mu)
		}
	} else {
		upsert_handler_entry(&c.screencast_handlers, session_id, Screencast_Handler_Entry{handler = handler, user_data = user_data}, c.allocator)
	}
	sync.mutex_unlock(&c.handler_mu)
}

// Wait until no async fetch/screencast callback is currently executing.
drain_async_handlers :: proc(c: ^Client) {
	if c == nil {
		return
	}
	sync.mutex_lock(&c.handler_mu)
	for c.handler_inflight > 0 {
		sync.cond_wait(&c.handler_done_cond, &c.handler_mu)
	}
	sync.mutex_unlock(&c.handler_mu)
}

@(private = "file")
upsert_handler_entry :: proc(m: ^map[string]$T, key: string, val: T, allocator: mem.Allocator) {
	if _, exists := m[key]; exists {
		m[key] = val
		return
	}
	if kc, err := strings.clone(key, allocator); err == .None {
		m[kc] = val
	}
}

@(private = "file")
remove_handler_entry :: proc(m: ^map[string]$T, key: string, allocator: mem.Allocator) {
	found_k := ""
	found := false
	for k in m {
		if k == key {
			found_k = k
			found = true
			break
		}
	}
	if found {
		delete_key(m, found_k)
		delete(found_k, allocator)
	}
}

@(require_results)
connect :: proc(
	ws_url: string,
	timeout_ms: int,
	allocator: mem.Allocator,
) -> (^Client, CDP_Error) {
	ws_client, ws_err := bws.connect(ws_url, timeout_ms, allocator)
	if ws_err != .None {
		return nil, .Not_Connected
	}

	c, alloc_err := new(Client, allocator)
	if alloc_err != .None {
		bws.destroy(ws_client)
		return nil, .Alloc_Failed
	}

	pending, perr := make(map[i64]^Pending_Call, 32, allocator)
	if perr != .None {
		free(c, allocator)
		bws.destroy(ws_client)
		return nil, .Alloc_Failed
	}

	sessions, serr := make(map[string]^Session_Telemetry, 8, allocator)
	if serr != .None {
		delete(pending)
		free(c, allocator)
		bws.destroy(ws_client)
		return nil, .Alloc_Failed
	}

	removed, rem_err := make(map[string]struct{}, 8, allocator)
	if rem_err != .None {
		delete(sessions)
		delete(pending)
		free(c, allocator)
		bws.destroy(ws_client)
		return nil, .Alloc_Failed
	}

	fh, fh_err := make(map[string]Fetch_Handler_Entry, 8, allocator)
	if fh_err != .None {
		delete(removed)
		delete(sessions)
		delete(pending)
		free(c, allocator)
		bws.destroy(ws_client)
		return nil, .Alloc_Failed
	}

	sh, sh_err := make(map[string]Screencast_Handler_Entry, 8, allocator)
	if sh_err != .None {
		delete(fh)
		delete(removed)
		delete(sessions)
		delete(pending)
		free(c, allocator)
		bws.destroy(ws_client)
		return nil, .Alloc_Failed
	}

	targets, tg_err := make(map[string]Target_Info, 16, allocator)
	if tg_err != .None {
		delete(sh)
		delete(fh)
		delete(removed)
		delete(sessions)
		delete(pending)
		free(c, allocator)
		bws.destroy(ws_client)
		return nil, .Alloc_Failed
	}

	child_frames, cf_err := make(map[string]Child_Frame_Session, 8, allocator)
	if cf_err != .None {
		delete(targets)
		delete(sh)
		delete(fh)
		delete(removed)
		delete(sessions)
		delete(pending)
		free(c, allocator)
		bws.destroy(ws_client)
		return nil, .Alloc_Failed
	}

	fetch_queue, fq_err := make([dynamic]Fetch_Paused_Event, 0, 32, allocator)
	if fq_err != .None {
		delete(child_frames)
		delete(targets)
		delete(sh)
		delete(fh)
		delete(removed)
		delete(sessions)
		delete(pending)
		free(c, allocator)
		bws.destroy(ws_client)
		return nil, .Alloc_Failed
	}

	c.ws = ws_client
	c.allocator = allocator
	c.next_id = 1
	c.pending = pending
	c.sessions = sessions
	c.removed_sessions = removed
	c.targets = targets
	c.child_frames = child_frames
	c.fetch_handlers = fh
	c.screencast_handlers = sh
	c.fetch_queue = fetch_queue

	c.async_thread = thread.create(async_dispatch_loop)
	if c.async_thread == nil {
		destroy(c)
		return nil, .Alloc_Failed
	}
	c.async_thread.data = c
	thread.start(c.async_thread)

	c.reader_thread = thread.create(reader_loop)
	if c.reader_thread == nil {
		destroy(c)
		return nil, .Alloc_Failed
	}
	c.reader_thread.data = c
	thread.start(c.reader_thread)

	return c, .None
}

// Enqueue an async event into bounded O(1) ring (dialogs go to priority ring; excess screencast frames coalesce).
@(private)
enqueue_async_event :: proc(c: ^Client, ev: Async_Event) {
	sync.mutex_lock(&c.async_mu)
	if c.async_stop {
		sync.mutex_unlock(&c.async_mu)
		tmp := ev
		async_event_destroy(&tmp)
		return
	}

	if ev.kind == .Dialog_Handle {
		if c.dialog_count == DIALOG_RING_CAP {
			// Evict oldest dialog event only if ring completely full.
			async_event_destroy(&c.dialog_ring[c.dialog_head])
			c.dialog_head = (c.dialog_head + 1) % DIALOG_RING_CAP
			c.dialog_count -= 1
		}
		tail := (c.dialog_head + c.dialog_count) % DIALOG_RING_CAP
		c.dialog_ring[tail] = ev
		c.dialog_count += 1
		sync.cond_signal(&c.async_cond)
		sync.mutex_unlock(&c.async_mu)
		return
	}

	if ev.kind == .Fetch_Paused {
		// Fetch.requestPaused MUST NEVER be evicted (Chrome stalls the request forever until
		// Fetch.continueRequest/fulfillRequest/failRequest is sent). Store in growable fetch_queue.
		if c.fetch_head > 0 && c.fetch_head >= len(c.fetch_queue) {
			clear(&c.fetch_queue)
			c.fetch_head = 0
		}
		if _, aerr := append(&c.fetch_queue, ev.fetch); aerr != .None {
			sync.mutex_unlock(&c.async_mu)
			tmp := ev
			async_event_destroy(&tmp)
			return
		}
		sync.cond_signal(&c.async_cond)
		sync.mutex_unlock(&c.async_mu)
		return
	}

	if c.async_count == ASYNC_QUEUE_CAP {
		// Evict an older queued Screencast_Frame when saturated so latest frame/other events stay fresh.
		evicted := false
		for i in 0 ..< c.async_count {
			idx := (c.async_head + i) % ASYNC_QUEUE_CAP
			if c.async_ring[idx].kind == .Screencast_Frame {
				if ev.kind == .Screencast_Frame {
					async_event_destroy(&c.async_ring[idx])
					c.async_ring[idx] = ev
					sync.cond_signal(&c.async_cond)
					sync.mutex_unlock(&c.async_mu)
					return
				}
				if i == 0 {
					async_event_destroy(&c.async_ring[idx])
					c.async_head = (c.async_head + 1) % ASYNC_QUEUE_CAP
					c.async_count -= 1
					evicted = true
					break
				}
			}
		}
		if !evicted {
			// Drop oldest non-fetch event to stay strictly bounded.
			async_event_destroy(&c.async_ring[c.async_head])
			c.async_head = (c.async_head + 1) % ASYNC_QUEUE_CAP
			c.async_count -= 1
		}
	}

	tail := (c.async_head + c.async_count) % ASYNC_QUEUE_CAP
	c.async_ring[tail] = ev
	c.async_count += 1
	sync.cond_signal(&c.async_cond)
	sync.mutex_unlock(&c.async_mu)
}

@(private = "file")
async_dispatch_loop :: proc(t: ^thread.Thread) {
	c := (^Client)(t.data)
	for {
		sync.mutex_lock(&c.async_mu)
		for c.dialog_count == 0 && c.fetch_head >= len(c.fetch_queue) && c.async_count == 0 && !c.async_stop {
			sync.cond_wait(&c.async_cond, &c.async_mu)
		}
		if c.dialog_count == 0 && c.fetch_head >= len(c.fetch_queue) && c.async_count == 0 && c.async_stop {
			sync.mutex_unlock(&c.async_mu)
			break
		}

		ev: Async_Event
		if c.dialog_count > 0 {
			// Always prioritize JS dialog handling so page never stalls behind fetch/screencast.
			ev = c.dialog_ring[c.dialog_head]
			c.dialog_ring[c.dialog_head] = {}
			c.dialog_head = (c.dialog_head + 1) % DIALOG_RING_CAP
			c.dialog_count -= 1
		} else if c.fetch_head < len(c.fetch_queue) {
			// Next priority: Fetch.requestPaused (never dropped, never starved by screencast bursts).
			ev = Async_Event{
				kind  = .Fetch_Paused,
				fetch = c.fetch_queue[c.fetch_head],
			}
			c.fetch_queue[c.fetch_head] = {}
			c.fetch_head += 1
			if c.fetch_head == len(c.fetch_queue) {
				clear(&c.fetch_queue)
				c.fetch_head = 0
			} else if c.fetch_head >= 64 && c.fetch_head * 2 >= len(c.fetch_queue) {
				rem := len(c.fetch_queue) - c.fetch_head
				copy(c.fetch_queue[:rem], c.fetch_queue[c.fetch_head:])
				resize(&c.fetch_queue, rem)
				c.fetch_head = 0
			}
		} else {
			ev = c.async_ring[c.async_head]
			c.async_ring[c.async_head] = {}
			c.async_head = (c.async_head + 1) % ASYNC_QUEUE_CAP
			c.async_count -= 1
		}
		sync.mutex_unlock(&c.async_mu)

		switch ev.kind {
		case .Fetch_Paused:
			sync.mutex_lock(&c.handler_mu)
			entry, found := c.fetch_handlers[ev.fetch.session_id]
			if !found {
				entry, found = c.fetch_handlers[""]
			}
			if found && entry.handler != nil {
				c.handler_inflight += 1
			}
			sync.mutex_unlock(&c.handler_mu)

			if found && entry.handler != nil {
				entry.handler(c, &ev.fetch, entry.user_data)
				sync.mutex_lock(&c.handler_mu)
				c.handler_inflight -= 1
				if c.handler_inflight == 0 {
					sync.cond_broadcast(&c.handler_done_cond)
				}
				sync.mutex_unlock(&c.handler_mu)
			} else {
				w: JSON_Writer
				if jw_init(&w, 128, c.allocator) == .None {
					defer jw_destroy(&w)
					jw_begin_object(&w)
					jw_kv_string(&w, "requestId", ev.fetch.request_id)
					jw_end_object(&w)
					_ = send_fire_and_forget(c, ev.fetch.session_id, "Fetch.continueRequest", jw_string(&w))
				}
			}

		case .Screencast_Frame:
			// A-P0-11: Send Page.screencastFrameAck on async worker (never blocking reader_loop on TCP writes),
			// BEFORE decoding/writing JPEG frames in the registered screencast handler!
			ack_w: JSON_Writer
			if jw_init(&ack_w, 64, c.allocator) == .None {
				jw_begin_object(&ack_w)
				jw_kv_int(&ack_w, "sessionId", ev.screencast.frame_session)
				jw_end_object(&ack_w)
				_ = send_fire_and_forget(
					c,
					ev.screencast.session_id,
					"Page.screencastFrameAck",
					jw_string(&ack_w),
				)
				jw_destroy(&ack_w)
			}

			sync.mutex_lock(&c.handler_mu)
			entry, found := c.screencast_handlers[ev.screencast.session_id]
			if !found {
				entry, found = c.screencast_handlers[""]
			}
			if found && entry.handler != nil {
				c.handler_inflight += 1
			}
			sync.mutex_unlock(&c.handler_mu)

			if found && entry.handler != nil {
				entry.handler(c, &ev.screencast, entry.user_data)
				sync.mutex_lock(&c.handler_mu)
				c.handler_inflight -= 1
				if c.handler_inflight == 0 {
					sync.cond_broadcast(&c.handler_done_cond)
				}
				sync.mutex_unlock(&c.handler_mu)
			}

		case .Dialog_Handle:
			w: JSON_Writer
			if jw_init(&w, 128, c.allocator) == .None {
				defer jw_destroy(&w)
				jw_begin_object(&w)
				jw_kv_bool(&w, "accept", ev.dialog.accept)
				if ev.dialog.has_prompt_text {
					jw_kv_string(&w, "promptText", ev.dialog.prompt_text)
				}
				jw_end_object(&w)
				_ = send_fire_and_forget(
					c,
					ev.dialog.session_id,
					"Page.handleJavaScriptDialog",
					jw_string(&w),
				)
			}

		case .Child_Frame_Attach:
			csid := ev.child_frame.child_session_id
			if len(csid) > 0 {
				_ = send_fire_and_forget(c, csid, "Page.enable", "{}")
				_ = send_fire_and_forget(c, csid, "DOM.enable", "{}")
				_ = send_fire_and_forget(c, csid, "Runtime.enable", "{}")
				_ = send_fire_and_forget(c, csid, "Accessibility.enable", "{}")
				_ = send_fire_and_forget(
					c,
					csid,
					"Target.setAutoAttach",
					`{"autoAttach":true,"waitForDebuggerOnStart":false,"flatten":true}`,
				)
			}
		}

		async_event_destroy(&ev)
	}
}

@(private = "file")
fail_all_pending :: proc(c: ^Client, err: CDP_Error) {
	sync.mutex_lock(&c.pending_mu)
	for _, call in c.pending {
		if !call.done {
			call.err = err
			call.done = true
			sync.cond_signal(&call.cond)
		}
	}
	sync.mutex_unlock(&c.pending_mu)
}

@(private = "file")
reader_loop :: proc(t: ^thread.Thread) {
	c := (^Client)(t.data)
	// A-P0-10: Always wake every pending RPC on ANY reader_loop exit path!
	defer {
		sync.atomic_store_explicit(&c.closed, true, .Release)
		fail_all_pending(c, .Closed)
	}

	// Resettable per-frame arena for incoming CDP JSON frames.
	frame_arena: arena.Arena
	if arena.init(&frame_arena, {mode = .Growing_VM, reserve_size = 4 * mem.Megabyte}) != nil {
		return
	}
	defer arena.destroy(&frame_arena)

	msg_buf, berr := make([dynamic]u8, 0, 8192, c.allocator)
	if berr != .None {
		return
	}
	defer delete(msg_buf)

	for {
		if sync.atomic_load_explicit(&c.closed, .Acquire) {
			break
		}
		op, ws_err := bws.recv(c.ws, &msg_buf, -1)
		if ws_err != .None {
			break
		}
		if op != .Text || len(msg_buf) == 0 {
			continue
		}

		arena.reset(&frame_arena)
		raw_str := string(msg_buf[:])
		sf := source.Source_File{text = raw_str}
		pr := json.parse(&frame_arena, &sf, nil, CDP_JSON_PARSE_OPTIONS)
		if pr.has_errors || pr.doc == nil || !pr.doc.has_root {
			continue
		}
		root_obj, root_ok := json.value_object(&pr.doc.root)
		if !root_ok {
			continue
		}

		// Response frame has numeric `"id"`.
		if id_val, has_id := json.object_get_int(root_obj, "id"); has_id {
			sync.mutex_lock(&c.pending_mu)
			if call, exists := c.pending[id_val]; exists && call != nil && !call.done {
				if err_obj, has_err := json.object_get_object(root_obj, "error"); has_err {
					code, _ := json.object_get_int(err_obj, "code")
					msg, _ := json.object_get_string(err_obj, "message")
					call.remote_error_code = code
					if len(msg) > 0 {
						call.remote_error_msg, _ = strings.clone(msg, call.allocator)
					}
					call.err = .Remote_Error
				} else {
					cloned, cerr := strings.clone(raw_str, call.allocator)
					if cerr != .None {
						call.err = .Alloc_Failed
					} else {
						call.raw_frame = cloned
						call.err = .None
					}
				}
				call.done = true
				sync.cond_signal(&call.cond)
			}
			sync.mutex_unlock(&c.pending_mu)
			continue
		}

		// Event frame has string `"method"`.
		if method, has_method := json.object_get_string(root_obj, "method"); has_method {
			session_id, _ := json.object_get_string(root_obj, "sessionId")
			params_obj, _ := json.object_get_object(root_obj, "params")
			handle_cdp_event(c, session_id, method, params_obj)
		}
	}
}

@(private = "file")
build_cdp_request :: proc(
	w: ^JSON_Writer,
	id: i64,
	session_id: string,
	method: string,
	params_json: string,
) {
	jw_begin_object(w)
	jw_kv_int(w, "id", id)
	jw_kv_string(w, "method", method)
	if len(session_id) > 0 {
		jw_kv_string(w, "sessionId", session_id)
	}
	if len(params_json) > 0 {
		jw_kv_raw(w, "params", params_json)
	}
	jw_end_object(w)
}

// Send a CDP command without waiting for a response.
send_fire_and_forget :: proc(
	c: ^Client,
	session_id: string,
	method: string,
	params_json: string = "",
) -> CDP_Error {
	if c == nil || sync.atomic_load_explicit(&c.closed, .Acquire) {
		return .Closed
	}
	id := sync.atomic_add_explicit(&c.next_id, 1, .Relaxed)
	w: JSON_Writer
	if jw_init(&w, 128 + len(method) + len(params_json), c.allocator) != .None {
		return .Alloc_Failed
	}
	defer jw_destroy(&w)
	build_cdp_request(&w, id, session_id, method, params_json)
	if !jw_ok(&w) {
		return .Alloc_Failed
	}
	if bws.send_text(c.ws, jw_string(&w)) != .None {
		return .Send_Failed
	}
	return .None
}

// Execute a synchronous CDP RPC call with flattened session support and per-call deadline.
@(require_results)
call :: proc(
	c: ^Client,
	session_id: string,
	method: string,
	params_json: string = "",
	timeout_ms: int = 10_000,
	allocator: mem.Allocator = {},
) -> (Call_Result, CDP_Error) {
	if c == nil || sync.atomic_load_explicit(&c.closed, .Acquire) {
		return {}, .Closed
	}
	out_alloc := allocator if allocator.procedure != nil else c.allocator

	id := sync.atomic_add_explicit(&c.next_id, 1, .Relaxed)

	w: JSON_Writer
	if jw_init(&w, 128 + len(method) + len(params_json), out_alloc) != .None {
		return {}, .Alloc_Failed
	}
	defer jw_destroy(&w)
	build_cdp_request(&w, id, session_id, method, params_json)
	if !jw_ok(&w) {
		return {}, .Alloc_Failed
	}

	pending_call, pc_err := new(Pending_Call, out_alloc)
	if pc_err != .None {
		return {}, .Alloc_Failed
	}
	pending_call.allocator = out_alloc

	// Register pending entry BEFORE sending on WebSocket to avoid any reply race.
	sync.mutex_lock(&c.pending_mu)
	if sync.atomic_load_explicit(&c.closed, .Acquire) {
		sync.mutex_unlock(&c.pending_mu)
		free(pending_call, out_alloc)
		return {}, .Closed
	}
	c.pending[id] = pending_call
	sync.mutex_unlock(&c.pending_mu)

	if send_err := bws.send_text(c.ws, jw_string(&w)); send_err != .None {
		sync.mutex_lock(&c.pending_mu)
		delete_key(&c.pending, id)
		sync.mutex_unlock(&c.pending_mu)
		if len(pending_call.raw_frame) > 0 {
			delete(pending_call.raw_frame, out_alloc)
		}
		if len(pending_call.remote_error_msg) > 0 {
			delete(pending_call.remote_error_msg, out_alloc)
		}
		free(pending_call, out_alloc)
		return {}, .Send_Failed
	}

	eff_timeout := timeout_ms if timeout_ms > 0 else 10_000
	deadline := time.Tick{
		_nsec = time.tick_now()._nsec + i64(eff_timeout) * i64(time.Millisecond),
	}

	sync.mutex_lock(&c.pending_mu)
	for !pending_call.done {
		now := time.tick_now()
		if now._nsec >= deadline._nsec {
			break
		}
		rem := time.tick_diff(now, deadline)
		_ = sync.cond_wait_with_timeout(&pending_call.cond, &c.pending_mu, rem)
	}
	delete_key(&c.pending, id)
	done := pending_call.done
	res_err := pending_call.err
	raw_frame := pending_call.raw_frame
	remote_msg := pending_call.remote_error_msg
	remote_code := pending_call.remote_error_code
	sync.mutex_unlock(&c.pending_mu)

	free(pending_call, out_alloc)

	if !done {
		if len(raw_frame) > 0 {
			delete(raw_frame, out_alloc)
		}
		if len(remote_msg) > 0 {
			delete(remote_msg, out_alloc)
		}
		return {}, .Timeout
	}
	if res_err != .None {
		return Call_Result{
			raw_frame         = raw_frame,
			remote_error_msg  = remote_msg,
			remote_error_code = remote_code,
			allocator         = out_alloc,
			ok                = false,
		}, res_err
	}
	return Call_Result{
		raw_frame         = raw_frame,
		remote_error_msg  = remote_msg,
		remote_error_code = remote_code,
		allocator         = out_alloc,
		ok                = true,
	}, .None
}

destroy :: proc(c: ^Client) {
	if c == nil {
		return
	}
	sync.atomic_store_explicit(&c.closed, true, .Release)
	// Wake any pending RPCs immediately (including callbacks inside async_thread!).
	fail_all_pending(c, .Closed)

	if c.ws != nil {
		bws.close(c.ws)
	}
	if c.reader_thread != nil {
		thread.join(c.reader_thread)
		thread.destroy(c.reader_thread)
		c.reader_thread = nil
	}

	// Ensure any late-registered pending call from async_thread is woken before joining async_thread.
	fail_all_pending(c, .Closed)

	sync.mutex_lock(&c.async_mu)
	c.async_stop = true
	sync.cond_broadcast(&c.async_cond)
	sync.mutex_unlock(&c.async_mu)

	if c.async_thread != nil {
		thread.join(c.async_thread)
		thread.destroy(c.async_thread)
		c.async_thread = nil
	}

	for i in 0 ..< c.dialog_count {
		idx := (c.dialog_head + i) % DIALOG_RING_CAP
		async_event_destroy(&c.dialog_ring[idx])
	}
	c.dialog_count = 0
	for i := c.fetch_head; i < len(c.fetch_queue); i += 1 {
		tmp := Async_Event{kind = .Fetch_Paused, fetch = c.fetch_queue[i]}
		async_event_destroy(&tmp)
	}
	delete(c.fetch_queue)
	c.fetch_head = 0
	for i in 0 ..< c.async_count {
		idx := (c.async_head + i) % ASYNC_QUEUE_CAP
		async_event_destroy(&c.async_ring[idx])
	}
	c.async_count = 0

	fail_all_pending(c, .Closed)
	delete(c.pending)

	sync.mutex_lock(&c.handler_mu)
	for k in c.fetch_handlers {
		delete(k, c.allocator)
	}
	delete(c.fetch_handlers)
	for k in c.screencast_handlers {
		delete(k, c.allocator)
	}
	delete(c.screencast_handlers)
	sync.mutex_unlock(&c.handler_mu)

	sync.mutex_lock(&c.sessions_mu)
	for k, tel in c.sessions {
		delete(k, c.allocator)
		session_telemetry_destroy(tel)
	}
	delete(c.sessions)
	for k in c.removed_sessions {
		delete(k, c.allocator)
	}
	delete(c.removed_sessions)
	sync.mutex_unlock(&c.sessions_mu)

	sync.mutex_lock(&c.downloads_mu)
	sync.cond_broadcast(&c.downloads_cond)
	for i in 0 ..< c.downloads_count {
		delete(c.downloads[i].guid, c.allocator)
		delete(c.downloads[i].url, c.allocator)
		delete(c.downloads[i].suggested_filename, c.allocator)
		delete(c.downloads[i].frame_id, c.allocator)
		delete(c.downloads[i].session_id, c.allocator)
	}
	c.downloads_count = 0
	sync.mutex_unlock(&c.downloads_mu)

	sync.mutex_lock(&c.targets_mu)
	sync.cond_broadcast(&c.targets_cond)
	for k, ti in c.targets {
		delete(k, c.allocator)
		delete(ti.target_id, c.allocator)
		delete(ti.target_type, c.allocator)
		delete(ti.title, c.allocator)
		delete(ti.url, c.allocator)
		delete(ti.browser_context_id, c.allocator)
		delete(ti.opener_id, c.allocator)
	}
	delete(c.targets)
	sync.mutex_unlock(&c.targets_mu)

	sync.mutex_lock(&c.child_frames_mu)
	for k, cf in c.child_frames {
		delete(k, c.allocator)
		delete(cf.parent_session_id, c.allocator)
		delete(cf.session_id, c.allocator)
		delete(cf.target_id, c.allocator)
		delete(cf.url, c.allocator)
		delete(cf.title, c.allocator)
	}
	delete(c.child_frames)
	sync.mutex_unlock(&c.child_frames_mu)

	if c.ws != nil {
		bws.destroy(c.ws)
		c.ws = nil
	}
	alloc := c.allocator
	free(c, alloc)
}
