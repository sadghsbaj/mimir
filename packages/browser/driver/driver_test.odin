package browser_driver

import "core:fmt"
import "core:log"
import "core:net"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import cdp "mimir_browser:cdp"
import bproc "mimir_browser:proc"

@(test)
test_locator_grammar_and_serialization :: proc(t: ^testing.T) {
	// 1. Snapshot ref @eN.
	l1, e1 := parse_locator("@e12", context.allocator)
	testing.expect_value(t, e1, Driver_Error.None)
	defer locator_destroy(&l1)
	testing.expect(t, l1.is_ref)
	testing.expect_value(t, l1.ref_id, "@e12")

	// 2. Role with rich attributes + chaining + nth.
	l2, e2 := parse_locator(
		`my-widget >> role=button[name~="Save", exact=false, disabled=false, pressed=true] >> first`,
		context.allocator,
	)
	testing.expect_value(t, e2, Driver_Error.None)
	defer locator_destroy(&l2)
	testing.expect_value(t, len(l2.segments), 3)
	testing.expect_value(t, l2.segments[0].kind, Locator_Seg_Kind.CSS)
	testing.expect_value(t, l2.segments[0].value, "my-widget")
	testing.expect_value(t, l2.segments[1].kind, Locator_Seg_Kind.Role)
	testing.expect_value(t, l2.segments[1].role, "button")
	testing.expect(t, l2.segments[1].has_name)
	testing.expect(t, l2.segments[1].name_contains)
	testing.expect_value(t, l2.segments[1].name, "Save")
	testing.expect(t, l2.segments[1].has_disabled && !l2.segments[1].disabled)
	testing.expect(t, l2.segments[1].has_pressed && l2.segments[1].pressed)
	testing.expect_value(t, l2.segments[2].kind, Locator_Seg_Kind.First)

	// Serialize to JSON cleanly (no JS injection even with quotes/newlines).
	w: cdp.JSON_Writer
	testing.expect(t, cdp.jw_init(&w, 256, context.allocator) == .None)
	defer cdp.jw_destroy(&w)
	locator_to_json(&l2, &w)
	testing.expect(t, strings.contains(cdp.jw_string(&w), `"role":"button"`))

	// 3. Exact text, label, placeholder, testid, heading level, nth, last.
	l3, e3 := parse_locator(`text=="Exact \"Quote\"" >> nth=2 >> last`, context.allocator)
	testing.expect_value(t, e3, Driver_Error.None)
	defer locator_destroy(&l3)
	testing.expect_value(t, l3.segments[0].kind, Locator_Seg_Kind.Text)
	testing.expect(t, l3.segments[0].exact)
	testing.expect_value(t, l3.segments[0].value, `Exact "Quote"`)
	testing.expect_value(t, l3.segments[1].kind, Locator_Seg_Kind.Nth)
	testing.expect_value(t, l3.segments[1].nth, 2)
	testing.expect_value(t, l3.segments[2].kind, Locator_Seg_Kind.Last)

	l4, e4 := parse_locator(`role=heading[level=2, name="Settings"]`, context.allocator)
	testing.expect_value(t, e4, Driver_Error.None)
	defer locator_destroy(&l4)
	testing.expect(t, l4.segments[0].has_level)
	testing.expect_value(t, l4.segments[0].level, 2)

	// 4. Invalid locators rejected.
	_, bad1 := parse_locator("", context.allocator)
	testing.expect_value(t, bad1, Driver_Error.Invalid_Locator)
	_, bad2 := parse_locator("@e0", context.allocator)
	testing.expect_value(t, bad2, Driver_Error.Invalid_Locator)
	_, bad3 := parse_locator("role=heading[level=9]", context.allocator)
	testing.expect_value(t, bad3, Driver_Error.Invalid_Locator)
	_, bad4 := parse_locator("div >> ", context.allocator)
	testing.expect_value(t, bad4, Driver_Error.Invalid_Locator)
}

@(test)
test_ax_tree_pruner_and_compact_format :: proc(t: ^testing.T) {
	c0 := [?]string{"n2", "n3", "n4"}
	c2 := [?]string{"n5"}
	nodes := [?]AX_Node{
		{node_id = "n1", role = "RootWebArea", name = "Todo App", child_ids = c0[:], backend_node_id = 10},
		{node_id = "n2", role = "generic", ignored = false, child_ids = c2[:], backend_node_id = 11},
		{node_id = "n3", role = "none", ignored = true, backend_node_id = 12},
		{node_id = "n4", role = "button", name = "Add", backend_node_id = 14},
		{node_id = "n5", role = "textbox", name = "Task", value = "Buy milk", backend_node_id = 15},
	}

	txt, refs := prune_and_format_ax_nodes(nodes[:], Snapshot_Options{}, context.allocator)
	defer delete(txt, context.allocator)
	defer snapshot_refs_destroy(refs, context.allocator)

	testing.expect(t, strings.contains(txt, `document "Todo App"`))
	testing.expect(t, !strings.contains(txt, "generic"))
	testing.expect(t, !strings.contains(txt, "none"))
	testing.expect(t, strings.contains(txt, `textbox "Task" val="Buy milk"`))
	testing.expect(t, strings.contains(txt, `button "Add"`))
	testing.expect(t, len(refs) >= 2)

	// Interactive-only mode omits document landmark.
	itxt, irefs := prune_and_format_ax_nodes(
		nodes[:],
		Snapshot_Options{interactive_only = true},
		context.allocator,
	)
	defer delete(itxt, context.allocator)
	defer snapshot_refs_destroy(irefs, context.allocator)
	testing.expect(t, !strings.contains(itxt, "document"))
	testing.expect_value(t, len(irefs), 2)
	testing.expect_value(t, irefs[0].ref_id, "@e1")
	testing.expect_value(t, irefs[0].role, "textbox")
	testing.expect_value(t, irefs[1].ref_id, "@e2")
	testing.expect_value(t, irefs[1].role, "button")
}

@(test)
test_us_keymap_and_chords :: proc(t: ^testing.T) {
	c1, ok1 := parse_key_chord("Control+a")
	testing.expect(t, ok1)
	testing.expect_value(t, c1.spec.code, "KeyA")
	testing.expect_value(t, c1.modifiers, MOD_CTRL)

	c2, ok2 := parse_key_chord("Shift+Tab")
	testing.expect(t, ok2)
	testing.expect_value(t, c2.spec.code, "Tab")
	testing.expect_value(t, c2.modifiers, MOD_SHIFT)

	c3, ok3 := parse_key_chord("Control+Shift+Enter")
	testing.expect(t, ok3)
	testing.expect_value(t, c3.spec.key_code, i64(13))
	testing.expect_value(t, c3.modifiers, MOD_CTRL | MOD_SHIFT)

	c4, ok4 := parse_key_chord("F12")
	testing.expect(t, ok4)
	testing.expect_value(t, c4.spec.key_code, i64(123))

	_, ok_bad := parse_key_chord("BogusMod+x")
	testing.expect(t, !ok_bad)
}

@(test)
test_mock_matcher_and_workspace_confinement :: proc(t: ^testing.T) {
	rule := Mock_Rule{
		url_pattern = "*/api/v*/items*",
		method      = "GET",
		times       = 2,
	}
	testing.expect(t, mock_match_rule(&rule, "http://127.0.0.1:8080/api/v1/items?a=1", "get"))
	testing.expect(t, !mock_match_rule(&rule, "http://127.0.0.1:8080/api/v1/items", "POST"))
	testing.expect(t, !mock_match_rule(&rule, "http://127.0.0.1:8080/other", "GET"))

	rule.hit_count = 2
	testing.expect(t, !mock_match_rule(&rule, "http://127.0.0.1:8080/api/v1/items", "GET"))

	// Viewport presets.
	w, h, dpr, mob, ok := parse_viewport_preset("mobile")
	testing.expect(t, ok)
	testing.expect_value(t, w, 390)
	testing.expect_value(t, h, 844)
	testing.expect_value(t, dpr, 2.0)
	testing.expect(t, mob)

	w2, h2, _, _, ok2 := parse_viewport_preset("1024x600")
	testing.expect(t, ok2)
	testing.expect_value(t, w2, 1024)
	testing.expect_value(t, h2, 600)

	// Workspace confinement blocks parent escape.
	ok_p, ok_err := confine_path_to_workspace("/tmp/ws-root", "fixtures/file.txt", context.allocator)
	testing.expect_value(t, ok_err, Driver_Error.None)
	testing.expect_value(t, ok_p, "/tmp/ws-root/fixtures/file.txt")
	delete(ok_p, context.allocator)

	_, esc_err := confine_path_to_workspace("/tmp/ws-root", "../../etc/passwd", context.allocator)
	testing.expect_value(t, esc_err, Driver_Error.Path_Escape)
}

// =============================================================================
// LIVE CHROME E2E TEST (runs whenever Chrome/Chromium is detected on host)
// =============================================================================

@(private = "file")
LIVE_TEST_HTML :: `<!doctype html>
<html>
<head>
<meta charset="utf-8">
<title>Mimir Live E2E Harness</title>
<style>
  body { font-family: sans-serif; padding: 20px; background: #f4f6f9; color: #111; }
  #overlay {
    position: fixed; inset: 0; background: rgba(20, 40, 80, 0.85);
    color: white; display: flex; align-items: center; justify-content: center;
    font-size: 24px; z-index: 9999;
  }
  #overlay.hidden { display: none; }
  button { padding: 8px 14px; margin: 4px; }
</style>
</head>
<body>
  <h1>Mimir Live Demo</h1>
  <div id="overlay">Loading overlay...</div>

  <form id="task-form" onsubmit="event.preventDefault(); addTask();">
    <label for="task-input">Task Name</label>
    <input id="task-input" type="text" placeholder="Enter task..." />
    <select id="priority" aria-label="Priority">
      <option value="low">Low</option>
      <option value="high">High</option>
    </select>
    <label><input id="agree" type="checkbox" /> Accept Terms</label>
    <button id="add-btn" type="submit">Add Task</button>
  </form>

  <ul id="tasks"></ul>

  <button id="fetch-btn" type="button" onclick="loadItems()">Fetch API</button>
  <div id="api-result" data-testid="api-result">idle</div>

  <button id="dialog-btn" type="button" onclick="triggerDialog()">Open Confirm</button>
  <div id="dialog-result" data-testid="dialog-result">none</div>

  <div id="shadow-host"></div>

  <script>
    // Remove blocking overlay after 350ms to verify 6-step actionability hit-test auto-wait!
    setTimeout(function() {
      document.getElementById("overlay").classList.add("hidden");
    }, 350);

    function addTask() {
      var val = document.getElementById("task-input").value.trim();
      var prio = document.getElementById("priority").value;
      var li = document.createElement("li");
      li.textContent = val + " [" + prio + "]";
      document.getElementById("tasks").appendChild(li);
      document.getElementById("task-input").value = "";
    }

    async function loadItems() {
      var res = await fetch("/api/items");
      var data = await res.json();
      document.getElementById("api-result").textContent = (data.items || []).join(",");
    }

    function triggerDialog() {
      var ok = window.confirm("Proceed with deploy?");
      document.getElementById("dialog-result").textContent = ok ? "accepted" : "dismissed";
    }

    // Open Shadow DOM widget
    var host = document.getElementById("shadow-host");
    var root = host.attachShadow({ mode: "open" });
    root.innerHTML = '<button id="sbtn">Shadow Action</button><span id="sout">waiting</span>';
    root.getElementById("sbtn").addEventListener("click", function() {
      root.getElementById("sout").textContent = "shadow-clicked";
    });
  </script>
</body>
</html>`

@(private = "file")
Live_HTTP_Server :: struct {
	listener: net.TCP_Socket,
	port:     int,
	stop:     bool,
}

@(private = "file")
live_http_server_proc :: proc(t: ^thread.Thread) {
	srv := (^Live_HTTP_Server)(t.data)
	for !sync.atomic_load_explicit(&srv.stop, .Acquire) {
		sock, _, err := net.accept_tcp(srv.listener)
		if err != nil {
			break
		}
		req_buf: [2048]u8
		n, rerr := net.recv_tcp(sock, req_buf[:])
		if rerr == nil && n > 0 {
			req := string(req_buf[:n])
			body := ""
			ctype := "text/html; charset=utf-8"
			if strings.has_prefix(req, "GET /api/items") {
				body = `{"items":["real-server-item"]}`
				ctype = "application/json"
			} else {
				body = LIVE_TEST_HTML
			}
			hdr := fmt.aprintf(
				"HTTP/1.1 200 OK\r\nContent-Type: %s\r\nContent-Length: %d\r\nConnection: close\r\n\r\n",
				ctype,
				len(body),
				allocator = context.allocator,
			)
			_, _ = net.send_tcp(sock, transmute([]u8)hdr)
			_, _ = net.send_tcp(sock, transmute([]u8)body)
			delete(hdr, context.allocator)
		}
		net.close(sock)
	}
}

@(test)
test_live_chrome_e2e_full_matrix :: proc(t: ^testing.T) {
	disc, derr := bproc.discover_browser({}, context.allocator)
	defer bproc.discover_result_destroy(&disc)
	if derr != .None {
		log.info("Skipping live Chrome E2E test: no local Chrome/Chromium detected")
		return
	}

	// Start in-process loopback HTTP test server.
	listener, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	testing.expect(t, lerr == nil)
	ep, eperr := net.bound_endpoint(listener)
	testing.expect(t, eperr == nil)

	http_srv := Live_HTTP_Server{listener = listener, port = ep.port}
	srv_th := thread.create(live_http_server_proc)
	srv_th.data = &http_srv
	thread.start(srv_th)
	defer {
		sync.atomic_store_explicit(&http_srv.stop, true, .Release)
		// Unblock accept_tcp reliably on Linux via shutdown + brief wake dial.
		_ = net.shutdown(listener, .Both)
		if wake_s, werr := net.dial_tcp_from_endpoint(
			net.Endpoint{address = net.IP4_Loopback, port = http_srv.port},
		); werr == nil {
			net.close(wake_s)
		}
		net.close(listener)
		thread.join(srv_th)
		thread.destroy(srv_th)
	}

	// Prepare temp artifacts dir.
	tmp_base, _ := os.temp_directory(context.allocator)
	defer delete(tmp_base, context.allocator)
	art_dir, _ := filepath.join({tmp_base, "mimir-driver-live-e2e"}, context.allocator)
	defer {
		_ = os.remove_all(art_dir)
		delete(art_dir, context.allocator)
	}
	_ = os.remove_all(art_dir)
	ensure_artifacts_gitignore(art_dir, context.allocator)

	// Launch REAL Chrome headless on caller's thread.
	br, launch_detail, berr := browser_launch(
		bproc.Chrome_Options{
			browser_path       = disc.path,
			sandbox            = .Auto,
			startup_timeout_ms = 15_000,
		},
		context.allocator,
	)
	if len(launch_detail) > 0 {
		defer delete(launch_detail, context.allocator)
	}
	testing.expectf(t, berr == .None, "Chrome launch failed: %v (%s)", berr, launch_detail)
	if berr != .None {
		return
	}

	chrome_pid := br.chrome.child.pid
	chrome_pgid := br.chrome.child.pgid

	{
		sess, serr := session_create(
			br.cdp,
			Session_Options{
				viewport_width     = 1024,
				viewport_height    = 720,
				default_timeout_ms = 10_000,
				artifacts_dir      = art_dir,
			},
			context.allocator,
		)
		testing.expect_value(t, serr, Driver_Error.None)
		defer session_close(sess)

		// Start screencast recording.
		frames_dir, _ := filepath.join({art_dir, "frames"}, context.allocator)
		defer delete(frames_dir, context.allocator)
		testing.expect_value(t, record_start(sess, frames_dir), Driver_Error.None)

		// 1. Navigate to our live HTML+JS+ShadowDOM harness.
		page_url := fmt.aprintf("http://127.0.0.1:%d/", http_srv.port, allocator = context.allocator)
		defer delete(page_url, context.allocator)
		testing.expect_value(t, goto(sess, page_url, .Load), Driver_Error.None)

		title, terr := page_title(sess, context.allocator)
		testing.expect_value(t, terr, Driver_Error.None)
		testing.expect_value(t, title, "Mimir Live E2E Harness")
		delete(title, context.allocator)

		// 2. Ambiguous locator returns .Ambiguous_Locator with top-5 disambiguation!
		_, _, amb_err := resolve_locator_object(sess, "role=button", context.allocator)
		release_step_objects(sess)
		testing.expect_value(t, amb_err, Driver_Error.Ambiguous_Locator)
		testing.expect(t, strings.contains(sess.last_error_detail, "ambiguous locator"))

		// 3. Auto-wait over blocking overlay (350ms): fill + select + check + click!
		testing.expect_value(t, fill(sess, `label="Task Name"`, "Ship CDP Engine"), Driver_Error.None)
		testing.expect_value(t, select_option(sess, `#priority`, "high"), Driver_Error.None)
		testing.expect_value(t, check(sess, `#agree`), Driver_Error.None)
		testing.expect_value(t, click(sess, `role=button[name="Add Task"]`), Driver_Error.None)
		testing.expect_value(t, wait_for_text(sess, "Ship CDP Engine [high]"), Driver_Error.None)

		// 4. Open Shadow DOM piercing locator (`>>`) + hit-test via DOM.getNodeForLocation!
		testing.expect_value(
			t,
			click(sess, `#shadow-host >> role=button[name="Shadow Action"]`),
			Driver_Error.None,
		)
		shadow_st, sh_err := read_element_state(sess, `#shadow-host >> #sout`, "", context.allocator)
		testing.expect_value(t, sh_err, Driver_Error.None)
		testing.expect_value(t, shadow_st.text, "shadow-clicked")
		element_state_destroy(&shadow_st)

		// 5. Network mock (`Fetch.enable` async handler) intercepting `/api/items`!
		testing.expect_value(
			t,
			mock_add(
				sess,
				Mock_Rule{
					url_pattern = "*/api/items*",
					method      = "GET",
					status      = 200,
					body_json   = `{"items":["mocked-alpha","mocked-beta"]}`,
				},
			),
			Driver_Error.None,
		)
		testing.expect_value(t, click(sess, `role=button[name="Fetch API"]`), Driver_Error.None)
		testing.expect_value(t, wait_for_text(sess, "mocked-alpha,mocked-beta"), Driver_Error.None)
		testing.expect_value(t, mock_hit_count(sess, "*/api/items*"), 1)

		// 6. JS Dialog auto-handling (`confirm()` accepted cleanly without hanging!).
		dialog(sess, true)
		testing.expect_value(t, click(sess, `role=button[name="Open Confirm"]`), Driver_Error.None)
		testing.expect_value(t, wait_for_text(sess, "accepted"), Driver_Error.None)

		// 7. Compact A11y Snapshot + clicking via `@eN` ref!
		snap, snap_err := snapshot(sess, Snapshot_Options{interactive_only = true}, context.allocator)
		testing.expect_value(t, snap_err, Driver_Error.None)
		testing.expect(t, strings.contains(snap, `button "Fetch API"`))
		testing.expect(t, strings.contains(snap, "@e1"))
		delete(snap, context.allocator)

		// Find @eN ref for "Add Task" and verify resolving it works.
		add_ref := ""
		for k, v in sess.ref_table {
			if v.role == "button" && v.name == "Add Task" {
				add_ref = k
				break
			}
		}
		testing.expect(t, len(add_ref) > 0)
		testing.expect_value(t, click(sess, add_ref), Driver_Error.None)

		// 8. Screenshot PNG magic bytes verification (`\x89PNG\r\n\x1a\n`).
		png_path, _ := filepath.join({art_dir, "page.png"}, context.allocator)
		defer delete(png_path, context.allocator)
		testing.expect_value(t, screenshot(sess, png_path), Driver_Error.None)
		png_bytes, rerr := os.read_entire_file(png_path, context.allocator)
		testing.expect(t, rerr == nil)
		defer delete(png_bytes, context.allocator)
		testing.expect(t, len(png_bytes) > 64)
		testing.expect_value(t, png_bytes[0], u8(0x89))
		testing.expect_value(t, png_bytes[1], u8('P'))
		testing.expect_value(t, png_bytes[2], u8('N'))
		testing.expect_value(t, png_bytes[3], u8('G'))

		// 9. Stop screencast & verify frames + mp4 (when ffmpeg is installed).
		time.sleep(150 * time.Millisecond)
		mp4_path, _ := filepath.join({art_dir, "run.mp4"}, context.allocator)
		defer delete(mp4_path, context.allocator)
		rec, rec_err := record_stop(sess, mp4_path, context.allocator)
		defer recording_result_destroy(&rec)
		testing.expect_value(t, rec_err, Driver_Error.None)
		testing.expect(t, rec.frame_count >= 1)
		testing.expect(t, os.is_file(rec.ffconcat_path))
		if ff, has_ff := bproc.find_in_path("ffmpeg", context.allocator); has_ff {
			delete(ff, context.allocator)
			testing.expect(t, rec.mp4_assembled)
			testing.expect(t, os.is_file(rec.mp4_path))
			mp4_bytes, merr := os.read_entire_file(rec.mp4_path, context.allocator)
			testing.expect(t, merr == nil)
			defer delete(mp4_bytes, context.allocator)
			testing.expect(t, len(mp4_bytes) > 128)
			testing.expect(t, strings.contains(string(mp4_bytes[:32]), "ftyp"))
		}
	}

	// 10. Close Chrome and verify ZERO surviving Chrome processes!
	browser_close(br)
	testing.expect(t, !bproc.is_pid_alive(chrome_pid))
	testing.expect(t, !bproc.has_live_process_in_pgid(chrome_pgid, context.allocator))
}
