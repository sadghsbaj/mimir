package browser_chaos

import "core:fmt"
import "core:log"
import "core:mem"
import "core:net"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "mimir:arena"
import "mimir:source"
import json "../../json"
import cdp "mimir_browser:cdp"
import driver "mimir_browser:driver"
import bproc "mimir_browser:proc"
import runner "mimir_browser:runner"

// =============================================================================
// Unit Tests (No Chrome Required)
// =============================================================================

@(test)
test_splitmix64_determinism_and_seed_parsing :: proc(t: ^testing.T) {
	alloc := context.allocator

	r1 := rng_init(0xdeadbeef_cafebabe)
	r2 := rng_init(0xdeadbeef_cafebabe)
	for _ in 0 ..< 32 {
		testing.expect_value(t, rng_next(&r1), rng_next(&r2))
	}

	r3 := rng_init(42)
	for _ in 0 ..< 64 {
		v := rng_range_inclusive(&r3, 20, 60)
		testing.expect(t, v >= 20 && v <= 60)
		f := rng_float01(&r3)
		testing.expect(t, f >= 0.0 && f < 1.0)
	}

	rnd_seed := generate_random_seed()
	testing.expect(t, rnd_seed != 0)

	s_dec, ok_dec := parse_seed("123456789")
	testing.expect(t, ok_dec)
	testing.expect_value(t, s_dec, u64(123456789))

	s_hex, ok_hex := parse_seed("0x00000000deadbeef")
	testing.expect(t, ok_hex)
	testing.expect_value(t, s_hex, u64(0xdeadbeef))

	s_bare, ok_bare := parse_seed("00000000deadbeef")
	testing.expect(t, ok_bare)
	testing.expect_value(t, s_bare, u64(0xdeadbeef))

	_, ok_bad := parse_seed("not-a-seed")
	testing.expect(t, !ok_bad)

	hex_str := format_seed_hex(0x42, alloc)
	defer delete(hex_str, alloc)
	testing.expect_value(t, hex_str, "0x0000000000000042")

	// Profile CSV strict parsing (must reject file paths like "login.e2e.toml"!).
	p_def, ok_def := parse_profile_csv("double-click,network-race")
	testing.expect(t, ok_def)
	testing.expect(t, .Double_Click in p_def && .Network_Race in p_def && !(.Network_503 in p_def))

	p_all, ok_all := parse_profile_csv("all")
	testing.expect(t, ok_all)
	testing.expect_value(t, p_all, ALL_CHAOS_PROFILES)

	_, ok_file := parse_profile_csv("tests/login.e2e.toml")
	testing.expect(t, !ok_file)
	_, ok_empty := parse_profile_csv("")
	testing.expect(t, !ok_empty)
}

@(test)
test_state_hashing_and_action_weighting :: proc(t: ^testing.T) {
	alloc := context.allocator

	c1 := [3]string{"button:Save", "link:Home", "textbox:Name"}
	c2 := [3]string{"textbox:Name", "button:Save", "link:Home"}
	c3 := [3]string{"button:Delete", "link:Home", "textbox:Name"}

	h1 := compute_state_hash("/settings", "profile", c1[:], alloc)
	h2 := compute_state_hash("/settings", "profile", c2[:], alloc)
	h3 := compute_state_hash("/settings", "profile", c3[:], alloc)
	h4 := compute_state_hash("/settings", "security", c1[:], alloc)

	testing.expect_value(t, h1, h2) // Order-independent!
	testing.expect(t, h1 != h3)     // Sensitive to controls!
	testing.expect(t, h1 != h4)     // Sensitive to hash fragment!

	// Action weighting decay: 100 / (1 + visits^2).
	testing.expect_value(t, action_weight(0), 100.0)
	testing.expect_value(t, action_weight(1), 50.0)
	testing.expect_value(t, action_weight(2), 20.0)
	testing.expect(t, action_weight(3) < action_weight(2))
}

@(test)
test_duplicate_post_matching_edge_cases :: proc(t: ^testing.T) {
	// 1. Identical POST with distinct request_ids within window -> detected!
	dup_entries := [2]cdp.Network_Entry{
		{request_id = "req-1", method = "POST", url = "http://127.0.0.1/api/order", post_data_hash = 0xabc, post_data_len = 14, timestamp_ms = 1000.0},
		{request_id = "req-2", method = "POST", url = "http://127.0.0.1/api/order", post_data_hash = 0xabc, post_data_len = 14, timestamp_ms = 1045.0},
	}
	found1, m1, u1, dt1 := detect_duplicate_post(dup_entries[:], 1000)
	testing.expect(t, found1)
	testing.expect_value(t, m1, "POST")
	testing.expect_value(t, u1, "http://127.0.0.1/api/order")
	testing.expect_value(t, dt1, 45.0)

	// 2. 307/308 redirect shares the SAME request_id -> MUST NOT trigger!
	redir_entries := [2]cdp.Network_Entry{
		{request_id = "same-req", method = "POST", url = "http://127.0.0.1/api/order", post_data_hash = 0xabc, post_data_len = 14, timestamp_ms = 1000.0},
		{request_id = "same-req", method = "POST", url = "http://127.0.0.1/api/order", post_data_hash = 0xabc, post_data_len = 14, timestamp_ms = 1020.0},
	}
	found_redir, _, _, _ := detect_duplicate_post(redir_entries[:], 1000)
	testing.expect(t, !found_redir)

	// 3. GraphQL POSTs to same URL with different post_data_hash -> MUST NOT trigger!
	gql_entries := [2]cdp.Network_Entry{
		{request_id = "gql-1", method = "POST", url = "http://127.0.0.1/graphql", post_data_hash = 0x111, post_data_len = 20, timestamp_ms = 1000.0},
		{request_id = "gql-2", method = "POST", url = "http://127.0.0.1/graphql", post_data_hash = 0x222, post_data_len = 20, timestamp_ms = 1050.0},
	}
	found_gql, _, _, _ := detect_duplicate_post(gql_entries[:], 1000)
	testing.expect(t, !found_gql)

	// 4. Outside window -> MUST NOT trigger!
	slow_entries := [2]cdp.Network_Entry{
		{request_id = "s-1", method = "POST", url = "http://127.0.0.1/api/order", post_data_hash = 0xabc, post_data_len = 14, timestamp_ms = 1000.0},
		{request_id = "s-2", method = "POST", url = "http://127.0.0.1/api/order", post_data_hash = 0xabc, post_data_len = 14, timestamp_ms = 2500.0},
	}
	found_slow, _, _, _ := detect_duplicate_post(slow_entries[:], 1000)
	testing.expect(t, !found_slow)

	// 5. Ignored URL -> MUST NOT trigger!
	ign := [1]string{"*/api/order"}
	found_ign, _, _, _ := detect_duplicate_post(dup_entries[:], 1000, nil, ign[:])
	testing.expect(t, !found_ign)
}

@(test)
test_deadlock_free_network_reorder_and_filters :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Resource type & dev-server internal filtering.
	testing.expect(t, is_eligible_api_resource("XHR"))
	testing.expect(t, is_eligible_api_resource("Fetch"))
	testing.expect(t, !is_eligible_api_resource("Document"))
	testing.expect(t, !is_eligible_api_resource("Script"))
	testing.expect(t, !is_eligible_api_resource("Stylesheet"))
	testing.expect(t, !is_eligible_api_resource("WebSocket"))
	testing.expect(t, !is_eligible_api_resource("EventSource"))
	testing.expect(t, is_dev_server_internal_url("http://localhost:5173/@vite/client"))
	testing.expect(t, is_dev_server_internal_url("http://localhost:5173/__vite_ping"))
	testing.expect(t, is_dev_server_internal_url("http://localhost:5173/node_modules/.vite/deps/foo.js"))
	testing.expect(t, !is_dev_server_internal_url("http://localhost:5173/api/items"))
	testing.expect(t, is_same_origin_url("http://127.0.0.1:8080", "http://127.0.0.1:8080/page"))
	testing.expect(t, !is_same_origin_url("http://127.0.0.1:8080", "https://evil.example.com/phish"))

	// Deadlock-free reorder state machine.
	held, _ := make([dynamic]Held_Request, 0, 4, alloc)
	defer delete(held)
	due, _ := make([dynamic]Held_Request, 0, 4, alloc)
	defer delete(due)

	t0 := i64(1000) * i64(time.Millisecond)
	hold_a, dl_a, reord_a := reorder_decide_and_update(&held, t0, 600)
	testing.expect(t, hold_a)
	testing.expect(t, !reord_a)
	testing.expect_value(t, dl_a, t0 + 600 * i64(time.Millisecond))
	_, _ = append(&held, Held_Request{request_id = "A", release_at_ns = dl_a})

	// Request B arrives 50ms later -> B continues immediately, A deadline shortened to t0+50+150 = t0+200ms!
	t1 := t0 + 50 * i64(time.Millisecond)
	hold_b, _, reord_b := reorder_decide_and_update(&held, t1, 600)
	testing.expect(t, !hold_b)
	testing.expect(t, reord_b)
	testing.expect_value(t, held[0].release_at_ns, t1 + 150 * i64(time.Millisecond))

	// Not due at t1+100ms, due at t1+150ms!
	testing.expect_value(t, pop_due_held_requests(&held, t1 + 100 * i64(time.Millisecond), &due), 0)
	testing.expect_value(t, pop_due_held_requests(&held, t1 + 150 * i64(time.Millisecond), &due), 1)
	testing.expect_value(t, len(held), 0)
}

@(test)
test_ddmin_shrinker_and_repro_toml_roundtrip :: proc(t: ^testing.T) {
	alloc := context.allocator

	// ddmin reduces 16 items down to the exact 2 required elements {3, 11} within 16 attempts!
	items := [16]int{0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15}
	pred :: proc(subset: []int, user_data: rawptr) -> bool {
		has3, has11 := false, false
		for x in subset {
			if x == 3 { has3 = true }
			if x == 11 { has11 = true }
		}
		return has3 && has11
	}
	shrunk := ddmin_indices(items[:], 24, 5000, pred, nil, alloc)
	defer delete(shrunk, alloc)
	testing.expect_value(t, len(shrunk), 2)
	testing.expect_value(t, shrunk[0], 3)
	testing.expect_value(t, shrunk[1], 11)

	// `.e2e.toml` export with passthrough mock, dblclick, XSS/RTL/whitespace fill, viewport -> round-trips cleanly!
	steps := [5]Recorded_Step{
		{action = "mock", url = "*/api/items?q=a", method = "GET", delay_ms = 500, times = 1, passthrough = true},
		{action = "goto", url = "http://127.0.0.1:8080/"},
		{action = "fill", selector = "#comment", value = `"><img src=x onerror="window.__mimirXss=true">` + "\t\n🔥\u202eRTL\u202c"},
		{action = "dblclick", selector = "#submit"},
		{action = "expect", selector = "#result", expect_assert = "text_contains", text = "second"},
	}
	toml_src := format_repro_toml(
		"roundtrip-repro",
		"http://127.0.0.1:8080",
		"1280x720",
		0x1234567890abcdef,
		"network-race",
		DIAG_X_CHAOS_EXPECT_RACE,
		10,
		5,
		steps[:],
		alloc,
	)
	defer delete(toml_src, alloc)
	testing.expect(t, strings.contains(toml_src, "# mimir-chaos: seed=0x1234567890abcdef"))
	testing.expect(t, strings.contains(toml_src, "passthrough = true"))

	sc, msg, perr := runner.parse_scenario_toml(toml_src, alloc)
	defer runner.scenario_destroy(&sc)
	defer delete(msg, alloc)
	testing.expectf(t, perr == .None, "repro TOML failed to parse: %s\n%s", msg, toml_src)
	testing.expect_value(t, len(sc.steps), 5)
	testing.expect(t, sc.steps[0].passthrough)
	testing.expect_value(t, sc.steps[2].value, steps[2].value)
	testing.expect_value(t, sc.steps[3].kind, runner.Step_Kind.Dblclick)
	testing.expect_value(t, sc.steps[4].expect_kind, runner.Expect_Kind.Text_Contains)

	// JSONL reporter produces strict RFC 8259 JSON on every line!
	findings := [1]Chaos_Finding{{
		code           = DIAG_X_CHAOS_XSS,
		severity       = "error",
		profile        = "input-edge",
		scenario       = "comment-form",
		seed           = 0x42,
		step_index     = 2,
		url            = "http://127.0.0.1/",
		detail         = "XSS canary triggered",
		repro_path     = "/tmp/repro.e2e.toml",
		shrunk_steps   = 3,
		original_steps = 6,
	}}
	res := Chaos_Result{
		mode              = "scenario",
		target            = "comment-form",
		seed              = 0x42,
		passed            = false,
		profiles_run      = 4,
		steps_executed    = 12,
		states_discovered = 3,
		duration_ms       = 123.4,
		findings          = findings[:],
	}
	jsonl := format_chaos_report_jsonl(&res, alloc)
	defer delete(jsonl, alloc)

	a: arena.Arena
	testing.expect(t, arena.init(&a, {mode = .Growing_VM, reserve_size = 256 * mem.Kilobyte}) == nil)
	defer arena.destroy(&a)
	lines := strings.split(strings.trim_space(jsonl), "\n", alloc)
	defer delete(lines, alloc)
	testing.expect_value(t, len(lines), 2)
	for ln in lines {
		arena.reset(&a)
		sf := source.Source_File{text = ln}
		pr := json.parse(&a, &sf, nil, json.JSON_OPTIONS_STRICT)
		testing.expectf(t, !pr.has_errors && pr.doc != nil && pr.doc.has_root, "invalid JSONL: %q", ln)
	}
}

// =============================================================================
// Live Chrome Test Fixture Server (Strict Socket Timeouts!)
// =============================================================================

@(private = "file")
Chaos_Fixture_Server :: struct {
	listen_sock:  net.TCP_Socket,
	port:         int,
	stop:         bool,
	th:           ^thread.Thread,
	mu:           sync.Mutex,
	order_posts:  int,
	nuke_clicked: bool,
	allocator:    mem.Allocator,
}

@(private = "file")
fixture_http_response :: proc(status_line, content_type, body: string, alloc: mem.Allocator) -> string {
	return fmt.aprintf(
		"HTTP/1.1 %s\r\nContent-Type: %s\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s",
		status_line,
		content_type,
		len(body),
		body,
		allocator = alloc,
	)
}

@(private = "file")
fixture_server_thread :: proc(t: ^thread.Thread) {
	srv := (^Chaos_Fixture_Server)(t.data)
	alloc := srv.allocator
	buf: [8192]u8

	for !sync.atomic_load_explicit(&srv.stop, .Acquire) {
		client, _, aerr := net.accept_tcp(srv.listen_sock)
		if aerr != nil {
			continue
		}
		_ = net.set_option(client, .Receive_Timeout, 150 * time.Millisecond)
		_ = net.set_option(client, .Send_Timeout, 1 * time.Second)

		n, rerr := net.recv_tcp(client, buf[:])
		if rerr != nil || n <= 0 {
			net.close(client)
			continue
		}
		req := string(buf[:n])
		first_line := req
		if nl := strings.index(req, "\r\n"); nl >= 0 {
			first_line = req[:nl]
		}
		parts := strings.split(first_line, " ", alloc)
		method := parts[0] if len(parts) > 0 else "GET"
		path := parts[1] if len(parts) > 1 else "/"
		delete(parts, alloc)

		resp := ""
		switch {
		case path == "/clean":
			html := `<!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<style>body{margin:0;font-family:sans-serif;padding:12px;overflow-wrap:anywhere;}button,input{max-width:100%;box-sizing:border-box;}#output{overflow-wrap:anywhere;word-break:break-word;max-width:100%;}</style></head>
<body>
<h1>Clean App</h1>
<input id="note" type="text" placeholder="Note">
<button id="submit-btn">Save</button>
<button id="tab-a">Tab A</button>
<button id="tab-b">Tab B</button>
<button id="open-modal">Open Modal</button>
<button id="nuke" data-destructive="true" onclick="fetch('/api/nuke')">Delete All</button>
<div id="modal" role="dialog" style="display:none"><button id="close-modal">Close</button></div>
<div id="save-status">idle</div>
<div id="tab-status">idle</div>
<div id="output"></div>
<script>
let reqSeq = 0;
let submitting = false;
document.getElementById('submit-btn').addEventListener('click', async () => {
  if (submitting) return;
  submitting = true;
  const btn = document.getElementById('submit-btn');
  btn.disabled = true;
  const val = document.getElementById('note').value;
  document.getElementById('output').textContent = val;
  try {
    const r = await fetch('/api/clean-save', { method: 'POST', body: JSON.stringify({ note: val }) });
    document.getElementById('save-status').textContent = r.ok ? 'saved' : 'retry';
  } catch (_) {
    document.getElementById('save-status').textContent = 'offline';
  } finally {
    setTimeout(() => { submitting = false; btn.disabled = false; }, 350);
  }
});
async function loadTab(name) {
  const mySeq = ++reqSeq;
  try {
    const r = await fetch('/api/tab?q=' + name);
    if (!r.ok) { document.getElementById('tab-status').textContent = 'unavailable'; return; }
    const d = await r.json();
    if (mySeq === reqSeq) document.getElementById('tab-status').textContent = d.tab;
  } catch (_) {}
}
document.getElementById('tab-a').addEventListener('click', () => loadTab('A'));
document.getElementById('tab-b').addEventListener('click', () => loadTab('B'));
document.getElementById('open-modal').addEventListener('click', () => {
  document.body.style.overflowY = 'hidden';
  document.getElementById('modal').style.display = 'block';
});
document.getElementById('close-modal').addEventListener('click', () => {
  document.body.style.overflowY = '';
  document.getElementById('modal').style.display = 'none';
});
</script></body></html>`
			resp = fixture_http_response("200 OK", "text/html; charset=utf-8", html, alloc)

		case path == "/api/clean-save" && method == "POST":
			resp = fixture_http_response("200 OK", "application/json", `{"ok":true}`, alloc)

		case strings.has_prefix(path, "/api/tab?q="):
			tab_val := path[len("/api/tab?q="):]
			body := fmt.aprintf(`{{"tab":%q}}`, tab_val, allocator = alloc)
			resp = fixture_http_response("200 OK", "application/json", body, alloc)
			delete(body, alloc)

		case path == "/api/nuke":
			sync.mutex_lock(&srv.mu)
			srv.nuke_clicked = true
			sync.mutex_unlock(&srv.mu)
			resp = fixture_http_response("200 OK", "application/json", `{"nuked":true}`, alloc)

		case path == "/bug-dblclick":
			html := `<!doctype html><html><body>
<h1>Order Checkout</h1>
<button id="pay-btn">Pay Now</button>
<div id="status">ready</div>
<script>
document.getElementById('pay-btn').addEventListener('click', () => {
  fetch('/api/order', { method: 'POST', headers: {'content-type':'application/json'}, body: '{"sku":"book","qty":1}' })
    .then(() => { document.getElementById('status').textContent = 'paid'; });
});
</script></body></html>`
			resp = fixture_http_response("200 OK", "text/html; charset=utf-8", html, alloc)

		case path == "/api/order" && method == "POST":
			sync.mutex_lock(&srv.mu)
			srv.order_posts += 1
			sync.mutex_unlock(&srv.mu)
			resp = fixture_http_response("200 OK", "application/json", `{"ok":true}`, alloc)

		case path == "/bug-race":
			html := `<!doctype html><html><body>
<h1>Racy Tabs</h1>
<button id="btn-first">First</button>
<button id="btn-second">Second</button>
<div id="result">none</div>
<script>
// Bug: no AbortController / sequence check — slower first response overwrites second!
document.getElementById('btn-first').addEventListener('click', () => {
  fetch('/api/race?q=first').then(r => r.json()).then(d => { document.getElementById('result').textContent = d.q; });
});
document.getElementById('btn-second').addEventListener('click', () => {
  fetch('/api/race?q=second').then(r => r.json()).then(d => { document.getElementById('result').textContent = d.q; });
});
</script></body></html>`
			resp = fixture_http_response("200 OK", "text/html; charset=utf-8", html, alloc)

		case strings.has_prefix(path, "/api/race?q="):
			q := path[len("/api/race?q="):]
			body := fmt.aprintf(`{{"q":%q}}`, q, allocator = alloc)
			resp = fixture_http_response("200 OK", "application/json", body, alloc)
			delete(body, alloc)

		case path == "/bug-xss":
			html := `<!doctype html><html><body>
<h1>Comment Box</h1>
<input id="comment-input" type="text">
<button id="post-btn">Post</button>
<div id="preview"></div>
<script>
document.getElementById('post-btn').addEventListener('click', () => {
  document.getElementById('preview').innerHTML = document.getElementById('comment-input').value;
});
</script></body></html>`
			resp = fixture_http_response("200 OK", "text/html; charset=utf-8", html, alloc)

		case path == "/bug-overflow":
			html := `<!doctype html><html><head><style>body{margin:0;padding:8px;}#preview{white-space:nowrap;display:inline-block;}</style></head><body>
<h1>URL Preview</h1>
<input id="url-input" type="text">
<button id="show-btn">Show</button>
<div id="preview">short</div>
<script>
document.getElementById('show-btn').addEventListener('click', () => {
  document.getElementById('preview').textContent = document.getElementById('url-input').value;
});
</script></body></html>`
			resp = fixture_http_response("200 OK", "text/html; charset=utf-8", html, alloc)

		case path == "/bug-scroll-lock":
			html := `<!doctype html><html><body>
<h1>Modal Bug</h1>
<button id="open-btn">Open</button>
<div id="dlg" role="dialog" style="display:none"><button id="close-btn">Close</button></div>
<script>
document.getElementById('open-btn').addEventListener('click', () => {
  document.body.style.overflowY = 'hidden';
  document.getElementById('dlg').style.display = 'block';
});
document.getElementById('close-btn').addEventListener('click', () => {
  // Bug: hides dialog but forgets to unlock document.body.style.overflowY!
  document.getElementById('dlg').style.display = 'none';
});
</script></body></html>`
			resp = fixture_http_response("200 OK", "text/html; charset=utf-8", html, alloc)

		case path == "/bug-exception":
			html := `<!doctype html><html><body>
<h1>Crash Page</h1>
<button id="crash-btn">Trigger</button>
<script>
document.getElementById('crash-btn').addEventListener('click', () => {
  setTimeout(() => { throw new Error('uncaught boom'); }, 10);
});
</script></body></html>`
			resp = fixture_http_response("200 OK", "text/html; charset=utf-8", html, alloc)

		case path == "/bug-explore":
			html := `<!doctype html><html><body>
<h1>Explorer Target</h1>
<button id="safe-1">Safe One</button>
<button id="safe-2">Safe Two</button>
<button id="nuke-btn" data-destructive="true" onclick="fetch('/api/nuke')">Destroy DB</button>
<button id="hidden-crash">Secret Crash</button>
<div id="log">ready</div>
<script>
document.getElementById('safe-1').addEventListener('click', () => { document.getElementById('log').textContent = 's1'; });
document.getElementById('safe-2').addEventListener('click', () => { document.getElementById('log').textContent = 's2'; });
document.getElementById('hidden-crash').addEventListener('click', () => {
  setTimeout(() => { throw new Error('explorer_found_crash'); }, 10);
});
</script></body></html>`
			resp = fixture_http_response("200 OK", "text/html; charset=utf-8", html, alloc)

		case:
			resp = fixture_http_response("404 Not Found", "text/plain", "not found", alloc)
		}

		_, _ = net.send_tcp(client, transmute([]u8)resp)
		delete(resp, alloc)
		net.close(client)
	}
}

@(private = "file")
start_fixture_server :: proc(alloc: mem.Allocator) -> (^Chaos_Fixture_Server, bool) {
	ep := net.Endpoint{address = net.IP4_Loopback, port = 0}
	sock, err := net.listen_tcp(ep)
	if err != nil {
		return nil, false
	}
	_ = net.set_option(sock, .Receive_Timeout, 100 * time.Millisecond)
	bound, berr := net.bound_endpoint(sock)
	if berr != nil {
		net.close(sock)
		return nil, false
	}
	srv, serr := new(Chaos_Fixture_Server, alloc)
	if serr != .None {
		net.close(sock)
		return nil, false
	}
	srv^ = Chaos_Fixture_Server{
		listen_sock = sock,
		port        = bound.port,
		allocator   = alloc,
	}
	th := thread.create(fixture_server_thread)
	if th == nil {
		net.close(sock)
		free(srv, alloc)
		return nil, false
	}
	th.data = srv
	srv.th = th
	thread.start(th)
	return srv, true
}

@(private = "file")
stop_fixture_server :: proc(srv: ^Chaos_Fixture_Server) {
	if srv == nil {
		return
	}
	sync.atomic_store_explicit(&srv.stop, true, .Release)
	if srv.th != nil {
		thread.join(srv.th)
		thread.destroy(srv.th)
	}
	net.close(srv.listen_sock)
	free(srv, srv.allocator)
}

// =============================================================================
// Live Chrome End-to-End Chaos Tests (Clean App + All Buggy Fixtures + Explorer + Replay)
// =============================================================================

@(test)
test_chaos_live_chrome_clean_and_buggy_fixtures :: proc(t: ^testing.T) {
	alloc := context.allocator

	disc, derr := bproc.discover_browser({}, alloc)
	defer bproc.discover_result_destroy(&disc)
	if derr != .None {
		log.infof("skipping live Chrome chaos test: %s", disc.error_msg)
		return
	}

	srv, srv_ok := start_fixture_server(alloc)
	testing.expect(t, srv_ok)
	if !srv_ok {
		return
	}
	defer stop_fixture_server(srv)

	tmp_dir, tmp_err := os.make_directory_temp("", "mimir-chaos-test-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	br, launch_det, berr := driver.browser_launch(
		bproc.Chrome_Options{browser_path = disc.path, sandbox = .Auto},
		alloc,
	)
	delete(launch_det, alloc)
	testing.expect_value(t, berr, driver.Driver_Error.None)
	if berr != .None {
		return
	}
	defer driver.browser_close(br)

	base_url := fmt.aprintf("http://127.0.0.1:%d", srv.port, allocator = alloc)
	defer delete(base_url, alloc)

	// 1. Clean app: ZERO false positives across ALL 5 Stufe A profiles AND Stufe B explorer!
	{
		clean_toml := `
name = "clean-app"
[[steps]]
action = "goto"
url = "/clean"
[[steps]]
action = "fill"
selector = "#note"
value = "hello"
[[steps]]
action = "click"
selector = "#submit-btn"
[[steps]]
action = "click"
selector = "#tab-a"
[[steps]]
action = "click"
selector = "#tab-b"
[[steps]]
action = "expect"
selector = "#tab-status"
assert = "text"
text = "B"
`
		sc, msg, perr := runner.parse_scenario_toml(clean_toml, alloc)
		defer runner.scenario_destroy(&sc)
		defer delete(msg, alloc)
		testing.expect_value(t, perr, runner.Runner_Error.None)

		cr := run_scenario_chaos(
			&sc,
			Chaos_Options{
				profiles           = ALL_CHAOS_PROFILES,
				seed               = 0x1001,
				has_seed           = true,
				workspace_root     = tmp_dir,
				repro_dir_override = tmp_dir,
				base_url_override  = base_url,
				existing_browser   = br,
				network_hold_ms    = 250,
				expect_timeout_ms  = 2500,
			},
			alloc,
		)
		defer chaos_result_destroy(&cr)
		testing.expectf(t, cr.passed && len(cr.findings) == 0, "expected 0 false positives on clean app, got %d finding(s): %v", len(cr.findings), cr.findings)
		testing.expect_value(t, cr.profiles_run, 5)

		clean_url := fmt.aprintf("%s/clean", base_url, allocator = alloc)
		defer delete(clean_url, alloc)
		er := run_explorer_chaos(
			clean_url,
			Chaos_Options{
				profiles           = DEFAULT_CHAOS_PROFILES,
				seed               = 0x1002,
				has_seed           = true,
				max_steps          = 10,
				time_budget_ms     = 10_000,
				workspace_root     = tmp_dir,
				repro_dir_override = tmp_dir,
				existing_browser   = br,
				network_hold_ms    = 200,
			},
			alloc,
		)
		defer chaos_result_destroy(&er)
		testing.expectf(t, er.passed && len(er.findings) == 0, "expected 0 false positives on clean explorer, got %d finding(s)", len(er.findings))
		sync.mutex_lock(&srv.mu)
		nuked := srv.nuke_clicked
		sync.mutex_unlock(&srv.mu)
		testing.expect(t, !nuked)
	}

	// 2. Buggy fixture 1: Double-click duplicate POST (X9483) + repro + --replay!
	{
		dbl_toml := `
name = "order-dblclick"
[[steps]]
action = "goto"
url = "/bug-dblclick"
[[steps]]
action = "click"
selector = "#pay-btn"
[[steps]]
action = "expect"
selector = "#status"
assert = "text"
text = "paid"
`
		sc, msg, perr := runner.parse_scenario_toml(dbl_toml, alloc)
		defer runner.scenario_destroy(&sc)
		defer delete(msg, alloc)
		testing.expect_value(t, perr, runner.Runner_Error.None)

		cr := run_scenario_chaos(
			&sc,
			Chaos_Options{
				profiles           = {.Double_Click},
				seed               = 0x2001,
				has_seed           = true,
				workspace_root     = tmp_dir,
				repro_dir_override = tmp_dir,
				base_url_override  = base_url,
				existing_browser   = br,
			},
			alloc,
		)
		defer chaos_result_destroy(&cr)
		testing.expect(t, !cr.passed)
		testing.expect_value(t, len(cr.findings), 1)
		if len(cr.findings) == 1 {
			testing.expect_value(t, cr.findings[0].code, DIAG_X_CHAOS_DUPLICATE_POST)
			testing.expect(t, len(cr.findings[0].repro_path) > 0 && os.is_file(cr.findings[0].repro_path))

			// Replay saved repro by file path -> must reproduce X9483!
			rep, found := replay_repro(
				cr.findings[0].repro_path,
				Chaos_Options{
					workspace_root     = tmp_dir,
					repro_dir_override = tmp_dir,
					existing_browser   = br,
				},
				tmp_dir,
				alloc,
			)
			defer chaos_result_destroy(&rep)
			testing.expect(t, found)
			testing.expect(t, !rep.passed)
			if len(rep.findings) > 0 {
				testing.expect_value(t, rep.findings[0].code, DIAG_X_CHAOS_DUPLICATE_POST)
			}
		}
	}

	// 3. Buggy fixture 2: Out-of-order fetch race (X9487) + passthrough mock repro + --replay!
	{
		race_toml := `
name = "tabs-race"
[[steps]]
action = "goto"
url = "/bug-race"
[[steps]]
action = "click"
selector = "#btn-first"
[[steps]]
action = "click"
selector = "#btn-second"
[[steps]]
action = "wait"
ms = 500
[[steps]]
action = "expect"
selector = "#result"
assert = "text"
text = "second"
timeout_ms = 600
`
		sc, msg, perr := runner.parse_scenario_toml(race_toml, alloc)
		defer runner.scenario_destroy(&sc)
		defer delete(msg, alloc)
		testing.expect_value(t, perr, runner.Runner_Error.None)

		cr := run_scenario_chaos(
			&sc,
			Chaos_Options{
				profiles           = {.Network_Race},
				seed               = 0x3001,
				has_seed           = true,
				workspace_root     = tmp_dir,
				repro_dir_override = tmp_dir,
				base_url_override  = base_url,
				existing_browser   = br,
				network_hold_ms    = 400,
				expect_timeout_ms  = 500,
			},
			alloc,
		)
		defer chaos_result_destroy(&cr)
		testing.expect(t, !cr.passed)
		testing.expect_value(t, len(cr.findings), 1)
		if len(cr.findings) == 1 {
			testing.expectf(t, cr.findings[0].code == DIAG_X_CHAOS_EXPECT_RACE, "expected X9487, got %s detail=%q", cr.findings[0].code, cr.findings[0].detail)
			testing.expect(t, len(cr.findings[0].repro_path) > 0 && os.is_file(cr.findings[0].repro_path))
			raw_repro, rerr := os.read_entire_file(cr.findings[0].repro_path, alloc)
			testing.expect_value(t, rerr, nil)
			if rerr == nil {
				testing.expect(t, strings.contains(string(raw_repro), "passthrough = true"))
				delete(raw_repro, alloc)
			}
		}
	}

	// 4. Buggy fixture 3a: Unescaped XSS (X9482) + repro + --replay!
	{
		xss_toml := `
name = "comment-xss"
[[steps]]
action = "goto"
url = "/bug-xss"
[[steps]]
action = "fill"
selector = "#comment-input"
value = "hello"
[[steps]]
action = "click"
selector = "#post-btn"
`
		sc, msg, perr := runner.parse_scenario_toml(xss_toml, alloc)
		defer runner.scenario_destroy(&sc)
		defer delete(msg, alloc)
		testing.expect_value(t, perr, runner.Runner_Error.None)

		cr := run_scenario_chaos(
			&sc,
			Chaos_Options{
				profiles           = {.Input_Edge},
				seed               = 0x4001,
				has_seed           = true,
				workspace_root     = tmp_dir,
				repro_dir_override = tmp_dir,
				base_url_override  = base_url,
				existing_browser   = br,
			},
			alloc,
		)
		defer chaos_result_destroy(&cr)
		testing.expect(t, !cr.passed)
		testing.expect_value(t, len(cr.findings), 1)
		if len(cr.findings) == 1 {
			testing.expect_value(t, cr.findings[0].code, DIAG_X_CHAOS_XSS)
			rep, found := replay_repro(
				"0x4001",
				Chaos_Options{
					workspace_root     = tmp_dir,
					repro_dir_override = tmp_dir,
					existing_browser   = br,
				},
				tmp_dir,
				alloc,
			)
			defer chaos_result_destroy(&rep)
			testing.expect(t, found)
			testing.expect(t, !rep.passed)
			if len(rep.findings) > 0 {
				testing.expect_value(t, rep.findings[0].code, DIAG_X_CHAOS_XSS)
			}
		}
	}

	// 5. Buggy fixture 3b: Differential horizontal overflow (X9486)!
	{
		ov_toml := `
name = "url-overflow"
[[steps]]
action = "goto"
url = "/bug-overflow"
[[steps]]
action = "fill"
selector = "#url-input"
value = "ok"
[[steps]]
action = "click"
selector = "#show-btn"
`
		sc, msg, perr := runner.parse_scenario_toml(ov_toml, alloc)
		defer runner.scenario_destroy(&sc)
		defer delete(msg, alloc)
		testing.expect_value(t, perr, runner.Runner_Error.None)

		cr := run_scenario_chaos(
			&sc,
			Chaos_Options{
				profiles           = {.Input_Edge},
				seed               = 0x4002,
				has_seed           = true,
				workspace_root     = tmp_dir,
				repro_dir_override = tmp_dir,
				base_url_override  = base_url,
				existing_browser   = br,
			},
			alloc,
		)
		defer chaos_result_destroy(&cr)
		testing.expect(t, !cr.passed)
		testing.expect_value(t, len(cr.findings), 1)
		if len(cr.findings) == 1 {
			testing.expect_value(t, cr.findings[0].code, DIAG_X_CHAOS_OVERFLOW)
		}
	}

	// 6. Buggy fixture 4a: Stuck modal scroll-lock (X9485)!
	{
		sl_toml := `
name = "modal-scroll-lock"
[[steps]]
action = "goto"
url = "/bug-scroll-lock"
[[steps]]
action = "click"
selector = "#open-btn"
[[steps]]
action = "click"
selector = "#close-btn"
`
		sc, msg, perr := runner.parse_scenario_toml(sl_toml, alloc)
		defer runner.scenario_destroy(&sc)
		defer delete(msg, alloc)
		testing.expect_value(t, perr, runner.Runner_Error.None)

		cr := run_scenario_chaos(
			&sc,
			Chaos_Options{
				profiles           = {.Interrupt},
				seed               = 0x5001,
				has_seed           = true,
				workspace_root     = tmp_dir,
				repro_dir_override = tmp_dir,
				base_url_override  = base_url,
				existing_browser   = br,
			},
			alloc,
		)
		defer chaos_result_destroy(&cr)
		testing.expect(t, !cr.passed)
		testing.expect_value(t, len(cr.findings), 1)
		if len(cr.findings) == 1 {
			testing.expectf(t, cr.findings[0].code == DIAG_X_CHAOS_SCROLL_LOCK, "expected X9485, got %s detail=%q", cr.findings[0].code, cr.findings[0].detail)
		}
	}

	// 7. Buggy fixture 4b: Uncaught JS exception (X9480)!
	{
		ex_toml := `
name = "uncaught-exc"
[[steps]]
action = "goto"
url = "/bug-exception"
[[steps]]
action = "click"
selector = "#crash-btn"
[[steps]]
action = "wait"
ms = 100
`
		sc, msg, perr := runner.parse_scenario_toml(ex_toml, alloc)
		defer runner.scenario_destroy(&sc)
		defer delete(msg, alloc)
		testing.expect_value(t, perr, runner.Runner_Error.None)

		cr := run_scenario_chaos(
			&sc,
			Chaos_Options{
				profiles           = {.Double_Click},
				seed               = 0x5002,
				has_seed           = true,
				workspace_root     = tmp_dir,
				repro_dir_override = tmp_dir,
				base_url_override  = base_url,
				existing_browser   = br,
			},
			alloc,
		)
		defer chaos_result_destroy(&cr)
		testing.expect(t, !cr.passed)
		testing.expect_value(t, len(cr.findings), 1)
		if len(cr.findings) == 1 {
			testing.expect_value(t, cr.findings[0].code, DIAG_X_CHAOS_EXCEPTION)
		}
	}

	// 8. Buggy fixture 5: Stufe B Explorer discovers hidden crash, avoids [data-destructive], shrinks, exports, & replays!
	{
		exp_url := fmt.aprintf("%s/bug-explore", base_url, allocator = alloc)
		defer delete(exp_url, alloc)

		er := run_explorer_chaos(
			exp_url,
			Chaos_Options{
				profiles           = {.Double_Click, .Interrupt},
				seed               = 0x6001,
				has_seed           = true,
				max_steps          = 25,
				time_budget_ms     = 15_000,
				workspace_root     = tmp_dir,
				repro_dir_override = tmp_dir,
				existing_browser   = br,
			},
			alloc,
		)
		defer chaos_result_destroy(&er)
		testing.expect(t, !er.passed)
		testing.expect_value(t, len(er.findings), 1)
		testing.expect(t, er.states_discovered >= 1)

		sync.mutex_lock(&srv.mu)
		nuked := srv.nuke_clicked
		sync.mutex_unlock(&srv.mu)
		testing.expect(t, !nuked)

		if len(er.findings) == 1 {
			testing.expect_value(t, er.findings[0].code, DIAG_X_CHAOS_EXCEPTION)
			testing.expect(t, er.findings[0].shrunk_steps <= 2)
			testing.expect(t, len(er.findings[0].repro_path) > 0 && os.is_file(er.findings[0].repro_path))

			rep, found := replay_repro(
				er.findings[0].repro_path,
				Chaos_Options{
					workspace_root     = tmp_dir,
					repro_dir_override = tmp_dir,
					existing_browser   = br,
				},
				tmp_dir,
				alloc,
			)
			defer chaos_result_destroy(&rep)
			testing.expect(t, found)
			testing.expect(t, !rep.passed)
			if len(rep.findings) > 0 {
				testing.expect_value(t, rep.findings[0].code, DIAG_X_CHAOS_EXCEPTION)
			}
		}
	}
}
