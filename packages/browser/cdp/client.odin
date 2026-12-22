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
	ws:                   ^bws.Client,
	allocator:            mem.Allocator,
	next_id:              i64,

	pending_mu:           sync.Mutex,
	pending:              map[i64]^Pending_Call,

	sessions_mu:          sync.Mutex,
	sessions:             map[string]^Session_Telemetry,

	handler_mu:           sync.Mutex,
	fetch_handler:        Fetch_Handler,
	fetch_user_data:      rawptr,
	screencast_handler:   Screencast_Handler,
	screencast_user_data: rawptr,

	async_mu:             sync.Mutex,
	async_cond:           sync.Cond,
	async_queue:          [dynamic]Async_Event,
	async_stop:           bool,

	reader_thread:        ^thread.Thread,
	async_thread:         ^thread.Thread,
	closed:               bool,
}

set_fetch_handler :: proc(c: ^Client, handler: Fetch_Handler, user_data: rawptr) {
	if c == nil {
		return
	}
	sync.mutex_lock(&c.handler_mu)
	defer sync.mutex_unlock(&c.handler_mu)
	c.fetch_handler = handler
	c.fetch_user_data = user_data
}

set_screencast_handler :: proc(c: ^Client, handler: Screencast_Handler, user_data: rawptr) {
	if c == nil {
		return
	}
	sync.mutex_lock(&c.handler_mu)
	defer sync.mutex_unlock(&c.handler_mu)
	c.screencast_handler = handler
	c.screencast_user_data = user_data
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

	async_q, qerr := make([dynamic]Async_Event, 0, 32, allocator)
	if qerr != .None {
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
	c.async_queue = async_q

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

@(private)
enqueue_async_event :: proc(c: ^Client, ev: Async_Event) {
	sync.mutex_lock(&c.async_mu)
	if c.async_stop {
		sync.mutex_unlock(&c.async_mu)
		tmp := ev
		async_event_destroy(&tmp)
		return
	}
	_, err := append(&c.async_queue, ev)
	if err != .None {
		sync.mutex_unlock(&c.async_mu)
		tmp := ev
		async_event_destroy(&tmp)
		return
	}
	sync.cond_signal(&c.async_cond)
	sync.mutex_unlock(&c.async_mu)
}

@(private = "file")
async_dispatch_loop :: proc(t: ^thread.Thread) {
	c := (^Client)(t.data)
	for {
		sync.mutex_lock(&c.async_mu)
		for len(c.async_queue) == 0 && !c.async_stop {
			sync.cond_wait(&c.async_cond, &c.async_mu)
		}
		if len(c.async_queue) == 0 && c.async_stop {
			sync.mutex_unlock(&c.async_mu)
			break
		}
		ev := c.async_queue[0]
		ordered_remove(&c.async_queue, 0)
		sync.mutex_unlock(&c.async_mu)

		switch ev.kind {
		case .Fetch_Paused:
			sync.mutex_lock(&c.handler_mu)
			h := c.fetch_handler
			ud := c.fetch_user_data
			sync.mutex_unlock(&c.handler_mu)
			if h != nil {
				h(c, &ev.fetch, ud)
			} else {
				// No handler registered: continue request so browser never stalls.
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
			sync.mutex_lock(&c.handler_mu)
			h := c.screencast_handler
			ud := c.screencast_user_data
			sync.mutex_unlock(&c.handler_mu)
			if h != nil {
				h(c, &ev.screencast, ud)
			}

		case .Dialog_Handle:
			w: JSON_Writer
			if jw_init(&w, 128, c.allocator) == .None {
				defer jw_destroy(&w)
				jw_begin_object(&w)
				jw_kv_bool(&w, "accept", ev.dialog.accept)
				if len(ev.dialog.prompt_text) > 0 {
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

	// Resettable per-frame arena for incoming CDP JSON frames.
	frame_arena: arena.Arena
	if arena.init(&frame_arena, {mode = .Growing_VM, reserve_size = 4 * mem.Megabyte}) != nil {
		sync.atomic_store_explicit(&c.closed, true, .Release)
		fail_all_pending(c, .Alloc_Failed)
		return
	}
	defer arena.destroy(&frame_arena)

	msg_buf, berr := make([dynamic]u8, 0, 8192, c.allocator)
	if berr != .None {
		sync.atomic_store_explicit(&c.closed, true, .Release)
		fail_all_pending(c, .Alloc_Failed)
		return
	}
	defer delete(msg_buf)

	for {
		if sync.atomic_load_explicit(&c.closed, .Acquire) {
			break
		}
		op, ws_err := bws.recv(c.ws, &msg_buf, -1)
		if ws_err != .None {
			sync.atomic_store_explicit(&c.closed, true, .Release)
			fail_all_pending(c, .Closed)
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

// Send a CDP command without waiting for a response (used for non-blocking Screencast ACKs & close).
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
	if c.ws != nil {
		bws.close(c.ws)
	}
	if c.reader_thread != nil {
		thread.join(c.reader_thread)
		thread.destroy(c.reader_thread)
		c.reader_thread = nil
	}

	sync.mutex_lock(&c.async_mu)
	c.async_stop = true
	sync.cond_broadcast(&c.async_cond)
	sync.mutex_unlock(&c.async_mu)

	if c.async_thread != nil {
		thread.join(c.async_thread)
		thread.destroy(c.async_thread)
		c.async_thread = nil
	}

	for &ev in c.async_queue {
		async_event_destroy(&ev)
	}
	delete(c.async_queue)

	fail_all_pending(c, .Closed)
	delete(c.pending)

	sync.mutex_lock(&c.sessions_mu)
	for k, tel in c.sessions {
		delete(k, c.allocator)
		session_telemetry_destroy(tel)
	}
	delete(c.sessions)
	sync.mutex_unlock(&c.sessions_mu)

	if c.ws != nil {
		bws.destroy(c.ws)
		c.ws = nil
	}
	alloc := c.allocator
	free(c, alloc)
}
