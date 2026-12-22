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
