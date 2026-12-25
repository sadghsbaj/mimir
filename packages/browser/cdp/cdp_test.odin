package browser_cdp

import "core:encoding/endian"
import "core:fmt"
import "core:net"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "mimir:arena"
import "mimir:source"
import json "../../json"
import bws "mimir_browser:ws"

@(private = "file")
Mock_CDP_Server :: struct {
	listener:           net.TCP_Socket,
	port:               int,
	stop:               bool,
	got_fetch_fulfill:  bool,
	got_screencast_ack: bool,
	got_dialog_handle:  bool,
	mu:                 sync.Mutex,
}

@(private = "file")
send_ws_text :: proc(sock: net.TCP_Socket, text: string) {
	payload := transmute([]u8)text
	hdr: [10]u8
	hlen := 2
	hdr[0] = 0x81
	n := len(payload)
	if n < 126 {
		hdr[1] = u8(n)
	} else if n <= 65535 {
		hdr[1] = 126
		_ = endian.put_u16(hdr[2:4], .Big, u16(n))
		hlen = 4
	} else {
		hdr[1] = 127
		_ = endian.put_u64(hdr[2:10], .Big, u64(n))
		hlen = 10
	}
	_, _ = net.send_tcp(sock, hdr[:hlen])
	if n > 0 {
		off := 0
		for off < n {
			w, err := net.send_tcp(sock, payload[off:])
			if err != nil || w <= 0 {
				break
			}
			off += w
		}
	}
}

@(private = "file")
read_ws_client_frame :: proc(sock: net.TCP_Socket, out: ^[dynamic]u8) -> (op: u8, ok: bool) {
	clear(out)
	hdr: [2]u8
	got := 0
	for got < 2 {
		n, err := net.recv_tcp(sock, hdr[got:])
		if err != nil || n <= 0 {
			return 0, false
		}
		got += n
	}
	op = hdr[0] & 0x0F
	masked := (hdr[1] & 0x80) != 0
	plen := u64(hdr[1] & 0x7F)
	if plen == 126 {
		ext: [2]u8
		g := 0
		for g < 2 {
			n, err := net.recv_tcp(sock, ext[g:])
			if err != nil || n <= 0 {
				return 0, false
			}
			g += n
		}
		v, _ := endian.get_u16(ext[:], .Big)
		plen = u64(v)
	}
	mask_key: [4]u8
	if masked {
		g := 0
		for g < 4 {
			n, err := net.recv_tcp(sock, mask_key[g:])
			if err != nil || n <= 0 {
				return 0, false
			}
			g += n
		}
	}
	resize(out, int(plen))
	off := 0
	for off < int(plen) {
		n, err := net.recv_tcp(sock, out[off:])
		if err != nil || n <= 0 {
			return 0, false
		}
		off += n
	}
	if masked {
		for i in 0 ..< len(out) {
			out[i] ~= mask_key[i & 3]
		}
	}
	return op, true
}

@(private = "file")
mock_cdp_server_proc :: proc(t: ^thread.Thread) {
	srv := (^Mock_CDP_Server)(t.data)
	sock, _, aerr := net.accept_tcp(srv.listener)
	if aerr != nil {
		return
	}
	defer net.close(sock)

	// HTTP 101 WebSocket handshake.
	req_buf: [4096]u8
	req_len := 0
	for req_len < len(req_buf) {
		n, err := net.recv_tcp(sock, req_buf[req_len:])
		if err != nil || n <= 0 {
			return
		}
		req_len += n
		if strings.contains(string(req_buf[:req_len]), "\r\n\r\n") {
			break
		}
	}
	sec_key := ""
	lines := strings.split(string(req_buf[:req_len]), "\r\n", context.allocator)
	defer delete(lines, context.allocator)
	for line in lines {
		if strings.has_prefix(strings.to_lower(line, context.temp_allocator), "sec-websocket-key:") {
			colon := strings.index_byte(line, ':')
			sec_key = strings.trim_space(line[colon + 1:])
		}
	}
	accept_key, _ := bws.compute_accept_key(sec_key, context.allocator)
	defer delete(accept_key, context.allocator)
	resp := fmt.aprintf(
		"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: %s\r\n\r\n",
		accept_key,
		allocator = context.allocator,
	)
	defer delete(resp, context.allocator)
	_, _ = net.send_tcp(sock, transmute([]u8)resp)

	a: arena.Arena
	_ = arena.init(&a, {mode = .Growing_VM, reserve_size = 2 * 1024 * 1024})
	defer arena.destroy(&a)

	frame := make([dynamic]u8, 0, 1024, context.allocator)
	defer delete(frame)

	for !sync.atomic_load_explicit(&srv.stop, .Acquire) {
		op, ok := read_ws_client_frame(sock, &frame)
		if !ok || op == 0x8 {
			break
		}
		if op != 0x1 {
			continue
		}
		arena.reset(&a)
		sf := source.Source_File{text = string(frame[:])}
		pr := json.parse(&a, &sf, nil, CDP_JSON_PARSE_OPTIONS)
		if pr.has_errors || pr.doc == nil {
			continue
		}
		obj, o_ok := json.value_object(&pr.doc.root)
		if !o_ok {
			continue
		}
		id, _ := json.object_get_int(obj, "id")
		method, _ := json.object_get_string(obj, "method")

		switch method {
		case "Test.loneSurrogate":
			// Concept Red-Team B7: reply containing a lone UTF-16 surrogate \uD800!
			reply := fmt.aprintf(
				`{{"id":%d,"result":{{"value":"hi\uD800world"}}}}`,
				id,
				allocator = context.allocator,
			)
			send_ws_text(sock, reply)
			delete(reply, context.allocator)

		case "Test.echo":
			reply := fmt.aprintf(
				`{{"id":%d,"result":{{"echoId":%d}}}}`,
				id,
				id,
				allocator = context.allocator,
			)
			send_ws_text(sock, reply)
			delete(reply, context.allocator)

		case "Test.remoteError":
			reply := fmt.aprintf(
				`{{"id":%d,"error":{{"code":-32000,"message":"Execution context was destroyed"}}}}`,
				id,
				allocator = context.allocator,
			)
			send_ws_text(sock, reply)
			delete(reply, context.allocator)

		case "Test.triggerEvents":
			// Emit Fetch.requestPaused, Page.screencastFrame, Page.javascriptDialogOpening,
			// Runtime.consoleAPICalled, and Network events BEFORE replying!
			send_ws_text(
				sock,
				`{"method":"Fetch.requestPaused","sessionId":"s1","params":{"requestId":"req-1","request":{"url":"http://127.0.0.1/api","method":"GET"},"resourceType":"Fetch"}}`,
			)
			send_ws_text(
				sock,
				`{"method":"Page.screencastFrame","sessionId":"s1","params":{"data":"AQID","sessionId":77,"metadata":{"timestamp":1.5,"deviceWidth":800,"deviceHeight":600}}}`,
			)
			send_ws_text(
				sock,
				`{"method":"Page.javascriptDialogOpening","sessionId":"s1","params":{"type":"alert","message":"hello alert","defaultPrompt":""}}`,
			)
			send_ws_text(
				sock,
				`{"method":"Runtime.consoleAPICalled","sessionId":"s1","params":{"type":"error","timestamp":100,"args":[{"type":"string","value":"boom"}]}}`,
			)
			reply := fmt.aprintf(`{{"id":%d,"result":{{"triggered":true}}}}`, id, allocator = context.allocator)
			send_ws_text(sock, reply)
			delete(reply, context.allocator)

		case "Fetch.fulfillRequest":
			sync.mutex_lock(&srv.mu)
			srv.got_fetch_fulfill = true
			sync.mutex_unlock(&srv.mu)
			reply := fmt.aprintf(`{{"id":%d,"result":{{}}}}`, id, allocator = context.allocator)
			send_ws_text(sock, reply)
			delete(reply, context.allocator)

		case "Page.screencastFrameAck":
			sync.mutex_lock(&srv.mu)
			srv.got_screencast_ack = true
			sync.mutex_unlock(&srv.mu)
			reply := fmt.aprintf(`{{"id":%d,"result":{{}}}}`, id, allocator = context.allocator)
			send_ws_text(sock, reply)
			delete(reply, context.allocator)

		case "Page.handleJavaScriptDialog":
			sync.mutex_lock(&srv.mu)
			srv.got_dialog_handle = true
			sync.mutex_unlock(&srv.mu)
			reply := fmt.aprintf(`{{"id":%d,"result":{{}}}}`, id, allocator = context.allocator)
			send_ws_text(sock, reply)
			delete(reply, context.allocator)
		}
	}
}

@(test)
test_json_writer_escaping_and_structure :: proc(t: ^testing.T) {
	w: JSON_Writer
	testing.expect(t, jw_init(&w, 64, context.allocator) == .None)
	defer jw_destroy(&w)

	jw_begin_object(&w)
	jw_kv_string(&w, "msg", "a\"b\\c\n\t\x01")
	jw_kv_int(&w, "n", -42)
	jw_kv_bool(&w, "ok", true)
	jw_key(&w, "arr")
	jw_begin_array(&w)
	jw_int_val(&w, 1)
	jw_string_val(&w, "two")
	jw_null_val(&w)
	jw_end_array(&w)
	jw_end_object(&w)

	testing.expect_value(
		t,
		jw_string(&w),
		`{"msg":"a\"b\\c\n\t\u0001","n":-42,"ok":true,"arr":[1,"two",null]}`,
	)

	// A-P1-12: invalid UTF-8 bytes are replaced with U+FFFD so emitted JSON stays valid UTF-8.
	jw_reset(&w)
	bad_bytes := [3]u8{'x', 0xFF, 'y'}
	jw_string_val(&w, string(bad_bytes[:]))
	testing.expect(t, jw_ok(&w))
	testing.expect_value(t, jw_string(&w), "\"x\uFFFDy\"")
}

@(test)
test_cdp_concurrent_rpcs_lone_surrogates_and_async_handlers :: proc(t: ^testing.T) {
	sock, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	testing.expect(t, lerr == nil)
	ep, eperr := net.bound_endpoint(sock)
	testing.expect(t, eperr == nil)

	srv := Mock_CDP_Server{listener = sock, port = ep.port}
	th := thread.create(mock_cdp_server_proc)
	th.data = &srv
	thread.start(th)
	defer {
		sync.atomic_store_explicit(&srv.stop, true, .Release)
		net.close(sock)
		thread.join(th)
		thread.destroy(th)
	}

	ws_url := fmt.aprintf("ws://127.0.0.1:%d/devtools/browser/mock", srv.port, allocator = context.allocator)
	defer delete(ws_url, context.allocator)

	client, cerr := connect(ws_url, 3000, context.allocator)
	testing.expect_value(t, cerr, CDP_Error.None)
	defer destroy(client)

	// Register async Fetch handler & Screencast handler.
	State :: struct {
		got_fetch:      bool,
		got_screencast: bool,
	}
	st: State
	set_fetch_handler(
		client,
		proc(c: ^Client, ev: ^Fetch_Paused_Event, ud: rawptr) {
			s := (^State)(ud)
			sync.atomic_store_explicit(&s.got_fetch, true, .Release)
			// Calling CDP RPC from inside Fetch handler MUST NOT deadlock!
			w: JSON_Writer
			if jw_init(&w, 128, c.allocator) == .None {
				defer jw_destroy(&w)
				jw_begin_object(&w)
				jw_kv_string(&w, "requestId", ev.request_id)
				jw_kv_int(&w, "responseCode", 200)
				jw_end_object(&w)
				res, err := call(c, ev.session_id, "Fetch.fulfillRequest", jw_string(&w), 3000, c.allocator)
				call_result_destroy(&res)
				_ = err
			}
		},
		&st,
	)
	set_screencast_handler(
		client,
		proc(c: ^Client, ev: ^Screencast_Frame_Event, ud: rawptr) {
			_ = c
			_ = ev
			s := (^State)(ud)
			sync.atomic_store_explicit(&s.got_screencast, true, .Release)
		},
		&st,
	)

	// 1. Lone surrogate in CDP response MUST parse cleanly (Concept B7!).
	res1, err1 := call(client, "s1", "Test.loneSurrogate", "{}", 3000, context.allocator)
	defer call_result_destroy(&res1)
	testing.expect_value(t, err1, CDP_Error.None)
	testing.expect(t, res1.ok)

	a: arena.Arena
	testing.expect(t, arena.init(&a, {mode = .Growing_VM, reserve_size = 1024 * 1024}) == nil)
	defer arena.destroy(&a)
	obj1, ok1 := parse_result_object(&a, res1.raw_frame)
	testing.expect(t, ok1)
	val1, vok1 := json.object_get_string(obj1, "value")
	testing.expect(t, vok1)
	testing.expect(t, strings.has_prefix(val1, "hi"))
	testing.expect(t, strings.has_suffix(val1, "world"))

	// 2. Remote error parsing.
	res2, err2 := call(client, "s1", "Test.remoteError", "{}", 3000, context.allocator)
	defer call_result_destroy(&res2)
	testing.expect_value(t, err2, CDP_Error.Remote_Error)
	testing.expect_value(t, res2.remote_error_code, i64(-32000))
	testing.expect(t, strings.contains(res2.remote_error_msg, "Execution context"))

	// 3. Async Fetch + immediate Screencast ACK + auto Dialog handling + Console ring.
	res3, err3 := call(client, "s1", "Test.triggerEvents", "{}", 3000, context.allocator)
	defer call_result_destroy(&res3)
	testing.expect_value(t, err3, CDP_Error.None)

	// Wait briefly for async handlers to finish.
	for _ in 0 ..< 50 {
		sync.mutex_lock(&srv.mu)
		all_done := srv.got_fetch_fulfill && srv.got_screencast_ack && srv.got_dialog_handle
		sync.mutex_unlock(&srv.mu)
		if all_done &&
		   sync.atomic_load_explicit(&st.got_fetch, .Acquire) &&
		   sync.atomic_load_explicit(&st.got_screencast, .Acquire) {
			break
		}
		time.sleep(10 * time.Millisecond)
	}

	testing.expect(t, sync.atomic_load_explicit(&st.got_fetch, .Acquire))
	testing.expect(t, sync.atomic_load_explicit(&st.got_screencast, .Acquire))
	sync.mutex_lock(&srv.mu)
	testing.expect(t, srv.got_fetch_fulfill)
	testing.expect(t, srv.got_screencast_ack)
	testing.expect(t, srv.got_dialog_handle)
	sync.mutex_unlock(&srv.mu)

	logs := session_console_snapshot(client, "s1", 10, context.allocator)
	defer console_snapshot_destroy(logs, context.allocator)
	testing.expect_value(t, len(logs), 1)
	testing.expect_value(t, logs[0].level, "error")
	testing.expect_value(t, logs[0].text, "boom")

	dialogs := session_dialog_snapshot(client, "s1", 10, context.allocator)
	defer dialog_snapshot_destroy(dialogs, context.allocator)
	testing.expect_value(t, len(dialogs), 1)
	testing.expect_value(t, dialogs[0].message, "hello alert")
	testing.expect(t, dialogs[0].handled)

	// 4. Concurrent multi-threaded RPC calls over the single WebSocket connection.
	Worker_Ctx :: struct {
		client: ^Client,
		ok:     bool,
	}
	ctxs: [4]Worker_Ctx
	threads: [4]^thread.Thread
	for i in 0 ..< 4 {
		ctxs[i] = Worker_Ctx{client = client}
		threads[i] = thread.create(proc(th: ^thread.Thread) {
			w := (^Worker_Ctx)(th.data)
			all_ok := true
			for _ in 0 ..< 5 {
				r, e := call(w.client, "s1", "Test.echo", "{}", 3000, context.allocator)
				if e != .None || !r.ok {
					all_ok = false
				}
				call_result_destroy(&r)
			}
			sync.atomic_store_explicit(&w.ok, all_ok, .Release)
		})
		threads[i].data = &ctxs[i]
		thread.start(threads[i])
	}
	for i in 0 ..< 4 {
		thread.join(threads[i])
		thread.destroy(threads[i])
		testing.expect(t, sync.atomic_load_explicit(&ctxs[i].ok, .Acquire))
	}
}

@(test)
test_session_telemetry_monotonic_seq_and_ring_wraparound :: proc(t: ^testing.T) {
	alloc := context.allocator

	c := Client{
		allocator        = alloc,
		sessions         = make(map[string]^Session_Telemetry, 4, alloc),
		removed_sessions = make(map[string]struct{}, 4, alloc),
	}
	defer {
		for k, tel in c.sessions {
			delete(k, alloc)
			session_telemetry_destroy(tel)
		}
		delete(c.sessions)
		for k in c.removed_sessions {
			delete(k, alloc)
		}
		delete(c.removed_sessions)
	}

	sid := "wrap-sess"
	session_telemetry_register(&c, sid)

	// 1. Empty session starts at (0, 0, 0) and yields empty deltas.
	cs0, es0, ns0 := session_telemetry_seqs(&c, sid)
	testing.expect_value(t, cs0, u64(0))
	testing.expect_value(t, es0, u64(0))
	testing.expect_value(t, ns0, u64(0))
	empty_c := session_telemetry_console_since(&c, sid, 0, alloc)
	testing.expect_value(t, len(empty_c), 0)
	console_snapshot_destroy(empty_c, alloc)

	a: arena.Arena
	testing.expect(t, arena.init(&a, {mode = .Growing_VM, reserve_size = 512 * 1024}) == nil)
	defer arena.destroy(&a)

	emit_event :: proc(c: ^Client, sid, method, params_json: string, a: ^arena.Arena) {
		arena.reset(a)
		sf := source.Source_File{text = params_json}
		pr := json.parse(a, &sf, nil, CDP_JSON_PARSE_OPTIONS)
		if !pr.has_errors && pr.doc != nil && pr.doc.has_root {
			if obj, ok := json.value_object(&pr.doc.root); ok {
				handle_cdp_event(c, sid, method, obj)
			}
		}
	}

	// 2. Console ring wrap-around (push CONSOLE_RING_CAP + 40 = 296 entries).
	for i in 1 ..= (CONSOLE_RING_CAP - 10) {
		p := fmt.aprintf(
			`{{"type":"log","timestamp":%d,"args":[{{"type":"string","value":"msg-%d"}}]}}`,
			i,
			i,
			allocator = alloc,
		)
		emit_event(&c, sid, "Runtime.consoleAPICalled", p, &a)
		delete(p, alloc)
	}
	cs_before, _, _ := session_telemetry_seqs(&c, sid)
	testing.expect_value(t, cs_before, u64(CONSOLE_RING_CAP - 10))

	// Push 50 more entries crossing the ring wrap boundary (total 296, ring keeps 41..296).
	for i in (CONSOLE_RING_CAP - 9) ..= (CONSOLE_RING_CAP + 40) {
		lvl := "error" if i == CONSOLE_RING_CAP + 39 else "log"
		p := fmt.aprintf(
			`{{"type":"%s","timestamp":%d,"args":[{{"type":"string","value":"msg-%d"}}]}}`,
			lvl,
			i,
			i,
			allocator = alloc,
		)
		emit_event(&c, sid, "Runtime.consoleAPICalled", p, &a)
		delete(p, alloc)
	}

	cs_after, _, _ := session_telemetry_seqs(&c, sid)
	testing.expect_value(t, cs_after, u64(CONSOLE_RING_CAP + 40))

	// Delta since cs_before must contain EXACTLY 50 entries with sequential seqs!
	delta_c := session_telemetry_console_since(&c, sid, cs_before, alloc)
	defer console_snapshot_destroy(delta_c, alloc)
	testing.expect_value(t, len(delta_c), 50)
	testing.expect_value(t, delta_c[0].seq, cs_before + 1)
	testing.expect_value(t, delta_c[0].text, fmt.tprintf("msg-%d", CONSOLE_RING_CAP - 9))
	testing.expect_value(t, delta_c[48].level, "error")
	testing.expect_value(t, delta_c[49].seq, cs_after)

	// Delta from a sequence older than ring capacity returns full retained ring (CONSOLE_RING_CAP).
	full_c := session_telemetry_console_since(&c, sid, 5, alloc)
	defer console_snapshot_destroy(full_c, alloc)
	testing.expect_value(t, len(full_c), CONSOLE_RING_CAP)
	testing.expect_value(t, full_c[0].seq, u64(41))
	testing.expect_value(t, full_c[CONSOLE_RING_CAP - 1].seq, cs_after)

	// Delta from current seq returns empty.
	none_c := session_telemetry_console_since(&c, sid, cs_after, alloc)
	testing.expect_value(t, len(none_c), 0)
	console_snapshot_destroy(none_c, alloc)

	// 3. Exception ring wrap-around (push EXCEPTION_RING_CAP + 15 entries).
	for i in 1 ..= (EXCEPTION_RING_CAP - 5) {
		p := fmt.aprintf(
			`{{"exceptionDetails":{{"text":"exc-%d","url":"app.js","lineNumber":%d,"columnNumber":1}}}}`,
			i,
			i,
			allocator = alloc,
		)
		emit_event(&c, sid, "Runtime.exceptionThrown", p, &a)
		delete(p, alloc)
	}
	_, es_before, _ := session_telemetry_seqs(&c, sid)
	testing.expect_value(t, es_before, u64(EXCEPTION_RING_CAP - 5))

	for i in (EXCEPTION_RING_CAP - 4) ..= (EXCEPTION_RING_CAP + 15) {
		p := fmt.aprintf(
			`{{"exceptionDetails":{{"text":"exc-%d","url":"app.js","lineNumber":%d,"columnNumber":2}}}}`,
			i,
			i,
			allocator = alloc,
		)
		emit_event(&c, sid, "Runtime.exceptionThrown", p, &a)
		delete(p, alloc)
	}

	delta_e := session_telemetry_exceptions_since(&c, sid, es_before, alloc)
	defer exception_snapshot_destroy(delta_e, alloc)
	testing.expect_value(t, len(delta_e), 20)
	testing.expect_value(t, delta_e[0].seq, es_before + 1)
	testing.expect_value(t, delta_e[19].seq, u64(EXCEPTION_RING_CAP + 15))

	// 4. Network ring wrap-around + mutable status update on pre-existing request!
	for i in 1 ..= (NETWORK_RING_CAP - 2) {
		p := fmt.aprintf(
			`{{"requestId":"r-%d","type":"Fetch","request":{{"url":"http://127.0.0.1/p/%d","method":"GET"}}}}`,
			i,
			i,
			allocator = alloc,
		)
		emit_event(&c, sid, "Network.requestWillBeSent", p, &a)
		delete(p, alloc)
	}
	_, _, ns_before := session_telemetry_seqs(&c, sid)
	testing.expect_value(t, ns_before, u64(NETWORK_RING_CAP - 2))

	// Mutate status on an already-recorded pre-baseline request (must NOT corrupt delta slicing!).
	mut_p := fmt.aprintf(
		`{{"requestId":"r-%d","response":{{"status":200}}}}`,
		NETWORK_RING_CAP - 2,
		allocator = alloc,
	)
	emit_event(&c, sid, "Network.responseReceived", mut_p, &a)
	delete(mut_p, alloc)

	// Push 12 new requests wrapping past NETWORK_RING_CAP, with one 500 error!
	for i in (NETWORK_RING_CAP - 1) ..= (NETWORK_RING_CAP + 10) {
		p := fmt.aprintf(
			`{{"requestId":"r-%d","type":"Fetch","request":{{"url":"http://127.0.0.1/p/%d","method":"GET"}}}}`,
			i,
			i,
			allocator = alloc,
		)
		emit_event(&c, sid, "Network.requestWillBeSent", p, &a)
		delete(p, alloc)
		if i == NETWORK_RING_CAP + 5 {
			rp := fmt.aprintf(`{{"requestId":"r-%d","response":{{"status":500}}}}`, i, allocator = alloc)
			emit_event(&c, sid, "Network.responseReceived", rp, &a)
			delete(rp, alloc)
		}
	}

	delta_n := session_telemetry_network_since(&c, sid, ns_before, alloc)
	defer network_snapshot_destroy(delta_n, alloc)
	testing.expect_value(t, len(delta_n), 12)
	testing.expect_value(t, delta_n[0].seq, ns_before + 1)
	testing.expect_value(t, delta_n[6].status, i64(500))
	testing.expect_value(t, delta_n[11].seq, u64(NETWORK_RING_CAP + 10))
}

@(test)
test_stylesheet_registry_add_remove_nav_clear_and_cap :: proc(t: ^testing.T) {
	alloc := context.allocator

	c := Client{
		allocator        = alloc,
		sessions         = make(map[string]^Session_Telemetry, 4, alloc),
		removed_sessions = make(map[string]struct{}, 4, alloc),
	}
	defer {
		for k, tel in c.sessions {
			delete(k, alloc)
			session_telemetry_destroy(tel)
		}
		delete(c.sessions)
		for k in c.removed_sessions {
			delete(k, alloc)
		}
		delete(c.removed_sessions)
	}

	a: arena.Arena
	testing.expect(t, arena.init(&a, {mode = .Growing_VM, reserve_size = 512 * 1024}) == nil)
	defer arena.destroy(&a)

	emit_event :: proc(c: ^Client, sid, method, params_json: string, a: ^arena.Arena) {
		arena.reset(a)
		sf := source.Source_File{text = params_json}
		pr := json.parse(a, &sf, nil, CDP_JSON_PARSE_OPTIONS)
		if !pr.has_errors && pr.doc != nil && pr.doc.has_root {
			if obj, ok := json.value_object(&pr.doc.root); ok {
				handle_cdp_event(c, sid, method, obj)
			}
		}
	}

	main_sid := "main-sess"
	oopif_sid := "oopif-sess"
	session_telemetry_register(&c, main_sid)
	session_telemetry_register(&c, oopif_sid)

	// 1. Add external + inline stylesheets on main session & separate sheet on OOPIF session.
	emit_event(
		&c,
		main_sid,
		"CSS.styleSheetAdded",
		`{"header":{"styleSheetId":"ss-1","sourceURL":"http://127.0.0.1:5173/assets/styles.css","origin":"regular","title":"Main","startLine":0,"startColumn":0,"isInline":false}}`,
		&a,
	)
	emit_event(
		&c,
		main_sid,
		"CSS.styleSheetAdded",
		`{"header":{"styleSheetId":"ss-inline","sourceURL":"","origin":"regular","title":"","startLine":6,"startColumn":7,"isInline":true}}`,
		&a,
	)
	emit_event(
		&c,
		oopif_sid,
		"CSS.styleSheetAdded",
		`{"header":{"styleSheetId":"ss-oopif","sourceURL":"http://localhost:9000/widget.css","origin":"regular","title":"","startLine":0,"startColumn":0,"isInline":false}}`,
		&a,
	)

	m1, ok1 := session_stylesheet_lookup(&c, main_sid, "ss-1", alloc)
	defer style_sheet_meta_destroy(&m1, alloc)
	testing.expect(t, ok1)
	testing.expect_value(t, m1.source_url, "http://127.0.0.1:5173/assets/styles.css")
	testing.expect_value(t, m1.origin, "regular")
	testing.expect_value(t, m1.title, "Main")
	testing.expect(t, !m1.is_inline)

	m2, ok2 := session_stylesheet_lookup(&c, main_sid, "ss-inline", alloc)
	defer style_sheet_meta_destroy(&m2, alloc)
	testing.expect(t, ok2)
	testing.expect(t, m2.is_inline)
	testing.expect_value(t, m2.start_line, i64(6))
	testing.expect_value(t, m2.start_column, i64(7))

	// Session isolation: OOPIF sheet is NOT visible on main session and vice versa.
	_, cross_ok := session_stylesheet_lookup(&c, main_sid, "ss-oopif", alloc)
	testing.expect(t, !cross_ok)
	m_oo, ok_oo := session_stylesheet_lookup(&c, oopif_sid, "ss-oopif", alloc)
	defer style_sheet_meta_destroy(&m_oo, alloc)
	testing.expect(t, ok_oo)
	testing.expect_value(t, m_oo.source_url, "http://localhost:9000/widget.css")

	// 2. CSS.styleSheetRemoved removes only that stylesheet.
	emit_event(&c, main_sid, "CSS.styleSheetRemoved", `{"styleSheetId":"ss-1"}`, &a)
	_, after_rem := session_stylesheet_lookup(&c, main_sid, "ss-1", alloc)
	testing.expect(t, !after_rem)
	m2_still, ok2_still := session_stylesheet_lookup(&c, main_sid, "ss-inline", alloc)
	style_sheet_meta_destroy(&m2_still, alloc)
	testing.expect(t, ok2_still)

	// 3. Subframe Page.frameNavigated (has non-empty parentId) MUST NOT clear main frame's stylesheets!
	emit_event(
		&c,
		main_sid,
		"Page.frameNavigated",
		`{"frame":{"id":"sub-1","parentId":"root-1","url":"http://127.0.0.1/iframe"}}`,
		&a,
	)
	m2_sub, ok2_sub := session_stylesheet_lookup(&c, main_sid, "ss-inline", alloc)
	style_sheet_meta_destroy(&m2_sub, alloc)
	testing.expect(t, ok2_sub)

	// 4. Main-frame Page.frameNavigated (no parentId) clears main session stylesheets (not OOPIF's!).
	emit_event(
		&c,
		main_sid,
		"Page.frameNavigated",
		`{"frame":{"id":"root-1","url":"http://127.0.0.1/next"}}`,
		&a,
	)
	_, after_nav := session_stylesheet_lookup(&c, main_sid, "ss-inline", alloc)
	testing.expect(t, !after_nav)
	m_oo_still, ok_oo_still := session_stylesheet_lookup(&c, oopif_sid, "ss-oopif", alloc)
	style_sheet_meta_destroy(&m_oo_still, alloc)
	testing.expect(t, ok_oo_still)

	// 5. Bounded cap (STYLESHEET_MAP_CAP = 512): inserting 600 stylesheets stays strictly <= 512 without leaks.
	for i in 0 ..< STYLESHEET_MAP_CAP + 88 {
		p := fmt.aprintf(
			`{{"header":{{"styleSheetId":"cap-%d","sourceURL":"http://127.0.0.1/s%d.css","origin":"regular","title":"","startLine":0,"startColumn":0,"isInline":false}}}}`,
			i,
			i,
			allocator = alloc,
		)
		emit_event(&c, main_sid, "CSS.styleSheetAdded", p, &a)
		delete(p, alloc)
	}
	tel := c.sessions[main_sid]
	testing.expect(t, tel != nil && len(tel.style_sheets) <= STYLESHEET_MAP_CAP)
	last_id := fmt.aprintf("cap-%d", STYLESHEET_MAP_CAP + 87, allocator = alloc)
	defer delete(last_id, alloc)
	m_last, ok_last := session_stylesheet_lookup(&c, main_sid, last_id, alloc)
	style_sheet_meta_destroy(&m_last, alloc)
	testing.expect(t, ok_last)

	// 6. RT-3 P1-7: Inline `<style>` with `hasSourceURL: true` preserves `has_source_url` for Vite/Svelte resolution.
	emit_event(
		&c,
		main_sid,
		"CSS.styleSheetAdded",
		`{"header":{"styleSheetId":"ss-vite","sourceURL":"http://localhost:5173/src/TaskForm.svelte?svelte&type=style&lang.css","origin":"regular","title":"","startLine":0,"startColumn":0,"isInline":true,"hasSourceURL":true}}`,
		&a,
	)
	m_vite, ok_vite := session_stylesheet_lookup(&c, main_sid, "ss-vite", alloc)
	defer style_sheet_meta_destroy(&m_vite, alloc)
	testing.expect(t, ok_vite)
	testing.expect(t, m_vite.is_inline)
	testing.expect(t, m_vite.has_source_url)
	testing.expect(t, strings.contains(m_vite.source_url, "TaskForm.svelte"))
}

@(test)
test_oopif_inflight_eviction_and_subframe_lifecycle_isolation :: proc(t: ^testing.T) {
	alloc := context.allocator

	c := Client{
		allocator        = alloc,
		sessions         = make(map[string]^Session_Telemetry, 4, alloc),
		removed_sessions = make(map[string]struct{}, 4, alloc),
		child_frames     = make(map[string]Child_Frame_Session, 4, alloc),
	}
	defer {
		for k, tel in c.sessions {
			delete(k, alloc)
			session_telemetry_destroy(tel)
		}
		delete(c.sessions)
		for k in c.removed_sessions {
			delete(k, alloc)
		}
		delete(c.removed_sessions)
		for k, cf in c.child_frames {
			delete(k, alloc)
			delete(cf.parent_session_id, alloc)
			delete(cf.session_id, alloc)
			delete(cf.target_id, alloc)
			delete(cf.url, alloc)
			delete(cf.title, alloc)
		}
		delete(c.child_frames)
	}

	a: arena.Arena
	testing.expect(t, arena.init(&a, {mode = .Growing_VM, reserve_size = 512 * 1024}) == nil)
	defer arena.destroy(&a)

	emit_event :: proc(c: ^Client, sid, method, params_json: string, a: ^arena.Arena) {
		arena.reset(a)
		sf := source.Source_File{text = params_json}
		pr := json.parse(a, &sf, nil, CDP_JSON_PARSE_OPTIONS)
		if !pr.has_errors && pr.doc != nil && pr.doc.has_root {
			if obj, ok := json.value_object(&pr.doc.root); ok {
				handle_cdp_event(c, sid, method, obj)
			}
		}
	}

	sid := "main-1"
	session_telemetry_register(&c, sid)

	// Record main frame ID via Page.frameNavigated.
	emit_event(&c, sid, "Page.frameNavigated", `{"frame":{"id":"MAIN-F","url":"http://127.0.0.1/"}}`, &a)

	// 1. Subframe `Page.lifecycleEvent` `networkIdle` MUST NOT mark main session idle prematurely!
	emit_event(&c, sid, "Page.lifecycleEvent", `{"frameId":"SUB-OOPIF","name":"networkIdle"}`, &a)
	_, _, _, life1 := session_nav_state(&c, sid)
	testing.expect(t, !life1)

	// 2. Cross-site OOPIF Document request enters inflight, then Target.attachedToTarget evicts it!
	emit_event(
		&c,
		sid,
		"Network.requestWillBeSent",
		`{"requestId":"oopif-doc-1","type":"Document","frameId":"SUB-OOPIF","request":{"url":"http://localhost/oopif","method":"GET"}}`,
		&a,
	)
	// Also start a real main-frame XHR that MUST remain inflight!
	emit_event(
		&c,
		sid,
		"Network.requestWillBeSent",
		`{"requestId":"main-xhr-1","type":"Fetch","frameId":"MAIN-F","request":{"url":"http://127.0.0.1/api","method":"GET"}}`,
		&a,
	)
	testing.expect_value(t, c.sessions[sid].inflight_count, i64(2))

	emit_event(
		&c,
		sid,
		"Target.attachedToTarget",
		`{"sessionId":"child-sid-1","targetInfo":{"targetId":"SUB-OOPIF","type":"iframe","url":"http://localhost/oopif","title":""}}`,
		&a,
	)
	// OOPIF doc evicted, main XHR preserved!
	testing.expect_value(t, c.sessions[sid].inflight_count, i64(1))
	testing.expect(t, !session_is_network_idle(&c, sid, 0))

	// 3. Re-navigating the already-attached OOPIF MUST NOT strand another inflight entry on parent session!
	emit_event(
		&c,
		sid,
		"Network.requestWillBeSent",
		`{"requestId":"oopif-doc-2","type":"Document","frameId":"SUB-OOPIF","request":{"url":"http://localhost/oopif?v=2","method":"GET"}}`,
		&a,
	)
	testing.expect_value(t, c.sessions[sid].inflight_count, i64(1))

	// 4. Page.loadEventFired preserves active Fetch while clearing completed Document requests.
	emit_event(
		&c,
		sid,
		"Network.requestWillBeSent",
		`{"requestId":"main-doc-1","type":"Document","frameId":"MAIN-F","request":{"url":"http://127.0.0.1/","method":"GET"}}`,
		&a,
	)
	emit_event(&c, sid, "Network.responseReceived", `{"requestId":"main-doc-1","response":{"status":200}}`, &a)
	testing.expect_value(t, c.sessions[sid].inflight_count, i64(2))
	emit_event(&c, sid, "Page.loadEventFired", `{"timestamp":10}`, &a)
	testing.expect_value(t, c.sessions[sid].inflight_count, i64(1))

	// 5. Completing the main-frame Fetch brings inflight_count to 0 -> network idle!
	emit_event(&c, sid, "Network.loadingFinished", `{"requestId":"main-xhr-1"}`, &a)
	testing.expect_value(t, c.sessions[sid].inflight_count, i64(0))
	testing.expect(t, session_is_network_idle(&c, sid, 0))

	// 6. Main-frame Page.lifecycleEvent networkIdle DOES set lifecycle_network_idle!
	emit_event(&c, sid, "Page.lifecycleEvent", `{"frameId":"MAIN-F","name":"networkIdle"}`, &a)
	_, _, _, life2 := session_nav_state(&c, sid)
	testing.expect(t, life2)

	// Drain queued Child_Frame_Attach async event cleanly (no async_thread in this unit test).
	for i in 0 ..< c.async_count {
		idx := (c.async_head + i) % ASYNC_QUEUE_CAP
		async_event_destroy(&c.async_ring[idx])
	}
	c.async_count = 0
}


@(test)
test_chaos_telemetry_fnv1a_and_fetch_network_id :: proc(t: ^testing.T) {
	alloc := context.allocator

	c := Client{
		allocator        = alloc,
		sessions         = make(map[string]^Session_Telemetry, 4, alloc),
		removed_sessions = make(map[string]struct{}, 4, alloc),
		child_frames     = make(map[string]Child_Frame_Session, 4, alloc),
	}
	defer {
		for i := c.fetch_head; i < len(c.fetch_queue); i += 1 {
			tmp := Async_Event{kind = .Fetch_Paused, fetch = c.fetch_queue[i]}
			async_event_destroy(&tmp)
		}
		delete(c.fetch_queue)
		for i in 0 ..< c.async_count {
			idx := (c.async_head + i) % ASYNC_QUEUE_CAP
			async_event_destroy(&c.async_ring[idx])
		}
		for k, tel in c.sessions {
			delete(k, alloc)
			session_telemetry_destroy(tel)
		}
		delete(c.sessions)
		for k in c.removed_sessions {
			delete(k, alloc)
		}
		delete(c.removed_sessions)
		delete(c.child_frames)
	}

	a: arena.Arena
	testing.expect(t, arena.init(&a, {mode = .Growing_VM, reserve_size = 512 * 1024}) == nil)
	defer arena.destroy(&a)

	emit_event :: proc(c: ^Client, sid, method, params_json: string, a: ^arena.Arena) {
		arena.reset(a)
		sf := source.Source_File{text = params_json}
		pr := json.parse(a, &sf, nil, CDP_JSON_PARSE_OPTIONS)
		if !pr.has_errors && pr.doc != nil && pr.doc.has_root {
			if obj, ok := json.value_object(&pr.doc.root); ok {
				handle_cdp_event(c, sid, method, obj)
			}
		}
	}

	sid := "chaos-sid"
	session_telemetry_register(&c, sid)

	// 1. Fetch.requestPaused parses params.networkId cleanly into dedicated growable fetch_queue!
	emit_event(
		&c,
		sid,
		"Fetch.requestPaused",
		`{"requestId":"fetch-1","networkId":"net-42","resourceType":"Fetch","request":{"url":"http://127.0.0.1/api/order","method":"POST"}}`,
		&a,
	)
	testing.expect_value(t, len(c.fetch_queue) - c.fetch_head, 1)
	testing.expect_value(t, c.fetch_queue[c.fetch_head].network_id, "net-42")

	// 2. With chaos_telemetry == false (default): zero post_data_hash / post_data_len / timestamp_ms!
	emit_event(
		&c,
		sid,
		"Network.requestWillBeSent",
		`{"requestId":"r-off","type":"Fetch","timestamp":12.5,"request":{"url":"http://127.0.0.1/api/order","method":"POST","postData":"{\"item\":1}"}}`,
		&a,
	)
	e_off := session_network_all_since(&c, sid, 0, alloc)
	defer network_snapshot_destroy(e_off, alloc)
	testing.expect_value(t, len(e_off), 1)
	testing.expect_value(t, e_off[0].post_data_hash, u64(0))
	testing.expect_value(t, e_off[0].post_data_len, 0)
	testing.expect_value(t, e_off[0].timestamp_ms, f64(0))

	// 3. With chaos_telemetry == true: hashes POST/PUT/PATCH body with FNV-1a and records timestamp_ms; GET stays 0!
	_, _, seq0 := session_telemetry_seqs(&c, sid)
	set_chaos_telemetry(&c, true)
	emit_event(
		&c,
		sid,
		"Network.requestWillBeSent",
		`{"requestId":"r-get","type":"Fetch","timestamp":13.0,"request":{"url":"http://127.0.0.1/api/items","method":"GET","postData":"ignored"}}`,
		&a,
	)
	emit_event(
		&c,
		sid,
		"Network.requestWillBeSent",
		`{"requestId":"r-post-1","type":"Fetch","timestamp":13.100,"request":{"url":"http://127.0.0.1/api/order","method":"POST","postData":"{\"item\":1}"}}`,
		&a,
	)
	emit_event(&c, sid, "Network.responseReceived", `{"requestId":"r-post-1","response":{"status":200}}`, &a)
	emit_event(
		&c,
		sid,
		"Network.requestWillBeSent",
		`{"requestId":"r-post-2","type":"Fetch","timestamp":13.145,"request":{"url":"http://127.0.0.1/api/order","method":"POST","postData":"{\"item\":1}"}}`,
		&a,
	)
	emit_event(
		&c,
		sid,
		"Network.requestWillBeSent",
		`{"requestId":"r-post-3","type":"Fetch","timestamp":13.160,"request":{"url":"http://127.0.0.1/api/order","method":"POST","postData":"{\"item\":2}"}}`,
		&a,
	)

	e_on := session_network_all_since(&c, sid, seq0, alloc)
	defer network_snapshot_destroy(e_on, alloc)
	testing.expect_value(t, len(e_on), 4)
	testing.expect_value(t, e_on[0].post_data_hash, u64(0))
	testing.expect_value(t, e_on[0].post_data_len, 0)
	testing.expect(t, e_on[1].post_data_hash != 0)
	testing.expect_value(t, e_on[1].status, i64(200))
	testing.expect_value(t, e_on[1].post_data_hash, e_on[2].post_data_hash)
	testing.expect_value(t, e_on[1].post_data_len, e_on[2].post_data_len)
	testing.expect(t, e_on[1].post_data_hash != e_on[3].post_data_hash)
	testing.expect(t, e_on[2].timestamp_ms > e_on[1].timestamp_ms)
}

@(test)
test_navigated_within_document_event_tracking :: proc(t: ^testing.T) {
	alloc := context.allocator
	c := Client{
		allocator        = alloc,
		sessions         = make(map[string]^Session_Telemetry, 4, alloc),
		removed_sessions = make(map[string]struct{}, 4, alloc),
		child_frames     = make(map[string]Child_Frame_Session, 4, alloc),
	}
	defer {
		for k, v in c.sessions {
			delete(k, alloc)
			session_telemetry_destroy(v)
		}
		delete(c.sessions)
		for k in c.removed_sessions {
			delete(k, alloc)
		}
		delete(c.removed_sessions)
		delete(c.child_frames)
	}

	a: arena.Arena
	testing.expect(t, arena.init(&a, {mode = .Growing_VM, reserve_size = 256 * 1024}) == nil)
	defer arena.destroy(&a)

	emit_event :: proc(c: ^Client, sid, method, params_json: string, a: ^arena.Arena) {
		arena.reset(a)
		sf := source.Source_File{text = params_json}
		pr := json.parse(a, &sf, nil, CDP_JSON_PARSE_OPTIONS)
		obj, ok := json.value_object(&pr.doc.root)
		if ok {
			handle_cdp_event(c, sid, method, obj)
		}
	}

	sid := "s-spa"
	session_telemetry_register(&c, sid)
	testing.expect_value(t, session_within_doc_seq(&c, sid), u64(0))

	// Register main frame via Page.frameNavigated.
	emit_event(&c, sid, "Page.frameNavigated", `{"frame":{"id":"F_MAIN","url":"http://127.0.0.1/"}}`, &a)
	testing.expect_value(t, session_nav_seq(&c, sid), u64(1))
	testing.expect_value(t, session_within_doc_seq(&c, sid), u64(0))

	// Main-frame Page.navigatedWithinDocument increments within_doc_seq.
	emit_event(&c, sid, "Page.navigatedWithinDocument", `{"frameId":"F_MAIN","url":"http://127.0.0.1/?view=canvas"}`, &a)
	testing.expect_value(t, session_within_doc_seq(&c, sid), u64(1))

	// Subframe Page.navigatedWithinDocument MUST NOT advance main-frame within_doc_seq!
	emit_event(&c, sid, "Page.navigatedWithinDocument", `{"frameId":"F_SUB","url":"http://127.0.0.1/iframe#hash"}`, &a)
	testing.expect_value(t, session_within_doc_seq(&c, sid), u64(1))

	// session_reset_navigation_state MUST preserve monotonic within_doc_seq (just like frame_navigated_seq).
	session_reset_navigation_state(&c, sid)
	testing.expect_value(t, session_within_doc_seq(&c, sid), u64(1))

	// Subsequent popstate back navigation advances within_doc_seq to 2.
	emit_event(&c, sid, "Page.navigatedWithinDocument", `{"frameId":"F_MAIN","url":"http://127.0.0.1/"}`, &a)
	testing.expect_value(t, session_within_doc_seq(&c, sid), u64(2))
}

@(test)
test_cdp_daemon_map_caps_2048_eviction_zero_leaks :: proc(t: ^testing.T) {
	alloc := context.allocator
	c := Client{
		allocator        = alloc,
		sessions         = make(map[string]^Session_Telemetry, 8, alloc),
		removed_sessions = make(map[string]struct{}, 8, alloc),
		targets          = make(map[string]Target_Info, 8, alloc),
		child_frames     = make(map[string]Child_Frame_Session, 8, alloc),
	}
	defer {
		for k, v in c.sessions {
			delete(k, alloc)
			session_telemetry_destroy(v)
		}
		delete(c.sessions)
		for k in c.removed_sessions {
			delete(k, alloc)
		}
		delete(c.removed_sessions)
		for k, ti in c.targets {
			delete(k, alloc)
			delete(ti.target_id, alloc)
			delete(ti.target_type, alloc)
			delete(ti.title, alloc)
			delete(ti.url, alloc)
			delete(ti.browser_context_id, alloc)
			delete(ti.opener_id, alloc)
		}
		delete(c.targets)
		for k, cf in c.child_frames {
			delete(k, alloc)
			delete(cf.parent_session_id, alloc)
			delete(cf.session_id, alloc)
			delete(cf.target_id, alloc)
			delete(cf.url, alloc)
			delete(cf.title, alloc)
		}
		delete(c.child_frames)
		for i in 0 ..< c.async_count {
			idx := (c.async_head + i) % ASYNC_QUEUE_CAP
			async_event_destroy(&c.async_ring[idx])
		}
	}

	a: arena.Arena
	testing.expect(t, arena.init(&a, {mode = .Growing_VM, reserve_size = 256 * 1024}) == nil)
	defer arena.destroy(&a)

	emit_event :: proc(c: ^Client, sid, method, params_json: string, a: ^arena.Arena) {
		arena.reset(a)
		sf := source.Source_File{text = params_json}
		pr := json.parse(a, &sf, nil, CDP_JSON_PARSE_OPTIONS)
		obj, ok := json.value_object(&pr.doc.root)
		if ok {
			handle_cdp_event(c, sid, method, obj)
		}
	}

	TOTAL :: 2100
	for i in 0 ..< TOTAL {
		sid := fmt.aprintf("rm-%d", i, allocator = alloc)
		session_telemetry_remove(&c, sid)
		delete(sid, alloc)

		t_json := fmt.aprintf(`{{"targetInfo":{{"targetId":"t-%d","type":"page","title":"P","url":"http://127.0.0.1/%d"}}}}`, i, i, allocator = alloc)
		emit_event(&c, "", "Target.targetCreated", t_json, &a)
		delete(t_json, alloc)

		cf_json := fmt.aprintf(`{{"sessionId":"cf-%d","targetInfo":{{"targetId":"f-%d","type":"iframe","title":"F","url":"http://127.0.0.1/f/%d"}}}}`, i, i, i, allocator = alloc)
		emit_event(&c, "parent-s", "Target.attachedToTarget", cf_json, &a)
		delete(cf_json, alloc)
	}

	testing.expect_value(t, len(c.removed_sessions), 2048)
	testing.expect_value(t, len(c.targets), 2048)
	testing.expect_value(t, len(c.child_frames), 2048)

	// Verify FIFO eviction evicted earliest entries (0..51) and retained newest entries!
	_, has_t0 := c.targets["t-0"]
	_, has_t_last := c.targets["t-2099"]
	testing.expect(t, !has_t0, "oldest target t-0 must be evicted")
	testing.expect(t, has_t_last, "newest target t-2099 must be retained")

	_, has_cf0 := c.child_frames["cf-0"]
	_, has_cf_last := c.child_frames["cf-2099"]
	testing.expect(t, !has_cf0, "oldest child_frame cf-0 must be evicted")
	testing.expect(t, has_cf_last, "newest child_frame cf-2099 must be retained")
}

// Regression test for BUG-2B-9: `async_ring` overflow (e.g. screencast frame flood) or large bursts
// of concurrent `Fetch.requestPaused` events MUST NEVER evict any `Fetch_Paused` event!
@(test)
test_fetch_paused_never_evicted_by_async_ring_overflow :: proc(t: ^testing.T) {
	alloc := context.allocator
	c := Client{
		allocator        = alloc,
		fetch_queue      = make([dynamic]Fetch_Paused_Event, 0, 16, alloc),
		sessions         = make(map[string]^Session_Telemetry, 4, alloc),
		removed_sessions = make(map[string]struct{}, 4, alloc),
		child_frames     = make(map[string]Child_Frame_Session, 4, alloc),
	}
	defer {
		for i := c.fetch_head; i < len(c.fetch_queue); i += 1 {
			tmp := Async_Event{kind = .Fetch_Paused, fetch = c.fetch_queue[i]}
			async_event_destroy(&tmp)
		}
		delete(c.fetch_queue)
		for i in 0 ..< c.async_count {
			idx := (c.async_head + i) % ASYNC_QUEUE_CAP
			async_event_destroy(&c.async_ring[idx])
		}
		delete(c.sessions)
		delete(c.removed_sessions)
		delete(c.child_frames)
	}

	FETCH_TOTAL :: ASYNC_QUEUE_CAP + 50
	SCREEN_TOTAL :: ASYNC_QUEUE_CAP + 40

	for i in 0 ..< FETCH_TOTAL {
		rid := fmt.aprintf("req-%d", i, allocator = alloc)
		sid, _ := strings.clone("sid-1", alloc)
		url, _ := strings.clone("http://127.0.0.1/api", alloc)
		mth, _ := strings.clone("GET", alloc)
		rt, _ := strings.clone("Fetch", alloc)
		enqueue_async_event(&c, Async_Event{
			kind = .Fetch_Paused,
			fetch = Fetch_Paused_Event{
				session_id    = sid,
				request_id    = rid,
				url           = url,
				method        = mth,
				resource_type = rt,
				allocator     = alloc,
			},
		})
		if i < SCREEN_TOTAL {
			s_sid, _ := strings.clone("sid-1", alloc)
			s_b64, _ := strings.clone("AAAA", alloc)
			enqueue_async_event(&c, Async_Event{
				kind = .Screencast_Frame,
				screencast = Screencast_Frame_Event{
					session_id    = s_sid,
					data_b64      = s_b64,
					frame_session = i64(i),
					allocator     = alloc,
				},
			})
		}
	}

	// ALL Fetch_Paused events must survive in exact FIFO order without a single eviction!
	testing.expect_value(t, len(c.fetch_queue) - c.fetch_head, FETCH_TOTAL)
	testing.expect_value(t, c.fetch_queue[c.fetch_head].request_id, "req-0")
	testing.expect_value(t, c.fetch_queue[len(c.fetch_queue) - 1].request_id, fmt.tprintf("req-%d", FETCH_TOTAL - 1))
	// Non-fetch async_ring remains strictly bounded at ASYNC_QUEUE_CAP.
	testing.expect(t, c.async_count <= ASYNC_QUEUE_CAP)
}
