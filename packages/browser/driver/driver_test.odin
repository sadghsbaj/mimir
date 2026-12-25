package browser_driver

import "core:fmt"
import "core:log"
import "core:math"
import "core:net"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"
import "core:unicode/utf8"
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

	// 4. B-P1-1: Unquoted apostrophes/quotes in values & exact label==/placeholder==.
	l5, e5 := parse_locator(`text=Don't save >> first`, context.allocator)
	testing.expect_value(t, e5, Driver_Error.None)
	defer locator_destroy(&l5)
	testing.expect_value(t, len(l5.segments), 2)
	testing.expect_value(t, l5.segments[0].kind, Locator_Seg_Kind.Text)
	testing.expect_value(t, l5.segments[0].value, "Don't save")

	l6, e6 := parse_locator(`label==User's Email`, context.allocator)
	testing.expect_value(t, e6, Driver_Error.None)
	defer locator_destroy(&l6)
	testing.expect_value(t, l6.segments[0].kind, Locator_Seg_Kind.Label)
	testing.expect(t, l6.segments[0].exact)
	testing.expect_value(t, l6.segments[0].value, "User's Email")

	l7, e7 := parse_locator(`placeholder=="Search..."`, context.allocator)
	testing.expect_value(t, e7, Driver_Error.None)
	defer locator_destroy(&l7)
	testing.expect_value(t, l7.segments[0].kind, Locator_Seg_Kind.Placeholder)
	testing.expect(t, l7.segments[0].exact)
	testing.expect_value(t, l7.segments[0].value, "Search...")

	l8, e8 := parse_locator(`testid=a"b >> last`, context.allocator)
	testing.expect_value(t, e8, Driver_Error.None)
	defer locator_destroy(&l8)
	testing.expect_value(t, len(l8.segments), 2)
	testing.expect_value(t, l8.segments[0].value, `a"b`)

	// Frame locator prefix `frame=<url-substr> >> <sel>`.
	l9, e9 := parse_locator(`frame="/widget" >> role=button[name="Cross Origin Go"]`, context.allocator)
	testing.expect_value(t, e9, Driver_Error.None)
	defer locator_destroy(&l9)
	testing.expect_value(t, len(l9.segments), 2)
	testing.expect_value(t, l9.segments[0].kind, Locator_Seg_Kind.Frame)
	testing.expect_value(t, l9.segments[0].value, "/widget")
	testing.expect_value(t, l9.segments[1].kind, Locator_Seg_Kind.Role)

	// 5. Invalid locators rejected (including empty `role=   `).
	_, bad1 := parse_locator("", context.allocator)
	testing.expect_value(t, bad1, Driver_Error.Invalid_Locator)
	_, bad2 := parse_locator("@e0", context.allocator)
	testing.expect_value(t, bad2, Driver_Error.Invalid_Locator)
	_, bad3 := parse_locator("role=heading[level=9]", context.allocator)
	testing.expect_value(t, bad3, Driver_Error.Invalid_Locator)
	_, bad4 := parse_locator("div >> ", context.allocator)
	testing.expect_value(t, bad4, Driver_Error.Invalid_Locator)
	_, bad5 := parse_locator("role=   ", context.allocator)
	testing.expect_value(t, bad5, Driver_Error.Invalid_Locator)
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

	txt, refs, matched := prune_and_format_ax_nodes(nodes[:], Snapshot_Options{}, context.allocator)
	defer delete(txt, context.allocator)
	defer snapshot_refs_destroy(refs, context.allocator)
	testing.expect(t, matched)

	testing.expect(t, strings.contains(txt, `document "Todo App"`))
	testing.expect(t, !strings.contains(txt, "generic"))
	testing.expect(t, !strings.contains(txt, "none"))
	testing.expect(t, strings.contains(txt, `textbox "Task" val="Buy milk"`))
	testing.expect(t, strings.contains(txt, `button "Add"`))
	testing.expect(t, len(refs) >= 2)

	// Interactive-only mode omits document landmark.
	itxt, irefs, imatched := prune_and_format_ax_nodes(
		nodes[:],
		Snapshot_Options{interactive_only = true},
		context.allocator,
	)
	defer delete(itxt, context.allocator)
	defer snapshot_refs_destroy(irefs, context.allocator)
	testing.expect(t, imatched)
	testing.expect(t, !strings.contains(itxt, "document"))
	testing.expect_value(t, len(irefs), 2)
	testing.expect_value(t, irefs[0].ref_id, "@e1")
	testing.expect_value(t, irefs[0].role, "textbox")
	testing.expect_value(t, irefs[1].ref_id, "@e2")
	testing.expect_value(t, irefs[1].role, "button")

	// B-P1-10: Unmatched scope sets scope_matched == false explicitly.
	utxt, urefs, umatched := prune_and_format_ax_nodes(
		nodes[:],
		Snapshot_Options{scope = "nonexistent-landmark"},
		context.allocator,
	)
	defer delete(utxt, context.allocator)
	defer snapshot_refs_destroy(urefs, context.allocator)
	testing.expect(t, !umatched)

	// B-P0-9: Cyclic AX graph (n1 -> n2 -> n1) must terminate safely without stack overflow!
	cyc_c1 := [?]string{"c2"}
	cyc_c2 := [?]string{"c1"}
	long_utf8 := "Übersicht 🚀 ääääääääääääääääääääääääääääääääääääääääääääääääääääääääääääääääääääääääääääääääääääääääääääääää\x07\x1b"
	cyc_nodes := [?]AX_Node{
		{node_id = "c1", role = "RootWebArea", name = long_utf8, child_ids = cyc_c1[:], backend_node_id = 100},
		{node_id = "c2", role = "button", name = "CycleBtn", child_ids = cyc_c2[:], backend_node_id = 101},
	}
	ctxt, crefs, cmatched := prune_and_format_ax_nodes(cyc_nodes[:], Snapshot_Options{}, context.allocator)
	defer delete(ctxt, context.allocator)
	defer snapshot_refs_destroy(crefs, context.allocator)
	testing.expect(t, cmatched)
	testing.expect(t, utf8.valid_string(ctxt))
	testing.expect(t, !strings.contains_any(ctxt, "\x07\x1b"))
	testing.expect(t, strings.contains(ctxt, `button "CycleBtn"`))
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

	// B-P1-9: Single space `" "`, trailing `++`, and Shift+alpha uppercasing!
	c_sp, ok_sp := parse_key_chord(" ")
	testing.expect(t, ok_sp)
	testing.expect_value(t, c_sp.spec.code, "Space")
	testing.expect_value(t, c_sp.spec.text, " ")

	c_plus, ok_plus := parse_key_chord("Control+Shift++")
	testing.expect(t, ok_plus)
	testing.expect_value(t, c_plus.spec.key, "+")
	testing.expect_value(t, c_plus.modifiers, MOD_CTRL | MOD_SHIFT)

	c_sh, ok_sh := parse_key_chord("Shift+a")
	testing.expect(t, ok_sh)
	testing.expect_value(t, c_sh.spec.key, "A")
	testing.expect_value(t, c_sh.spec.text, "A")
	testing.expect_value(t, c_sh.modifiers, MOD_SHIFT)

	_, ok_bad := parse_key_chord("BogusMod+x")
	testing.expect(t, !ok_bad)
}

@(test)
test_mock_matcher_error_codes_and_symlink_confinement :: proc(t: ^testing.T) {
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

	// B-P1-5: Fail reason aliases.
	fr1, ok_fr1 := normalize_fail_reason("abort")
	testing.expect(t, ok_fr1 && fr1 == "Aborted")
	fr2, ok_fr2 := normalize_fail_reason("timeout")
	testing.expect(t, ok_fr2 && fr2 == "TimedOut")
	fr3, ok_fr3 := normalize_fail_reason("ConnectionRefused")
	testing.expect(t, ok_fr3 && fr3 == "ConnectionRefused")
	_, ok_fr4 := normalize_fail_reason("MadeUpError")
	testing.expect(t, !ok_fr4)

	// B-P0-11: Stable X94xx diagnostic codes.
	testing.expect_value(t, driver_error_code(.Obscured), DIAG_X_OBSCURED)
	testing.expect_value(t, driver_error_code(.Stale_Ref), DIAG_X_STALE_REF)
	testing.expect_value(t, driver_error_code(.Ambiguous_Locator), DIAG_X_AMBIGUOUS_LOCATOR)
	testing.expect_value(t, driver_error_code(.Path_Escape), DIAG_X_PATH_ESCAPE)
	testing.expect(t, strings.has_prefix(driver_error_code(.Timeout), "X94"))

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

	// Workspace confinement blocks lexical `..` AND real symlink escapes (B-P0-4)!
	tmp_base, _ := os.temp_directory(context.allocator)
	defer delete(tmp_base, context.allocator)
	ws_root, _ := filepath.join({tmp_base, "mimir-confine-ws"}, context.allocator)
	outside_dir, _ := filepath.join({tmp_base, "mimir-confine-outside"}, context.allocator)
	defer {
		_ = os.remove_all(ws_root)
		_ = os.remove_all(outside_dir)
		delete(ws_root, context.allocator)
		delete(outside_dir, context.allocator)
	}
	_ = os.remove_all(ws_root)
	_ = os.remove_all(outside_dir)
	testing.expect(t, os.make_directory_all(ws_root, os.perm(0o755)) == nil)
	testing.expect(t, os.make_directory_all(outside_dir, os.perm(0o755)) == nil)

	ok_p, ok_err := confine_path_to_workspace(ws_root, "fixtures/file.txt", context.allocator)
	testing.expect_value(t, ok_err, Driver_Error.None)
	testing.expect(t, strings.has_suffix(ok_p, "/fixtures/file.txt"))
	delete(ok_p, context.allocator)

	_, esc_err := confine_path_to_workspace(ws_root, "../../etc/passwd", context.allocator)
	testing.expect_value(t, esc_err, Driver_Error.Path_Escape)

	// Create symlink inside ws_root pointing to outside_dir -> MUST be rejected!
	link_path, _ := filepath.join({ws_root, "escape-link"}, context.allocator)
	defer delete(link_path, context.allocator)
	target_c, _ := strings.clone_to_cstring(outside_dir, context.allocator)
	link_c, _ := strings.clone_to_cstring(link_path, context.allocator)
	defer delete(target_c, context.allocator)
	defer delete(link_c, context.allocator)
	if posix.symlink(target_c, link_c) == .OK {
		_, sym_err := confine_path_to_workspace(ws_root, "escape-link/secret.png", context.allocator)
		testing.expect_value(t, sym_err, Driver_Error.Path_Escape)
		_, sym_leaf_err := confine_path_to_workspace(ws_root, "escape-link", context.allocator)
		testing.expect_value(t, sym_leaf_err, Driver_Error.Path_Escape)
	}

	// P1-8: Dangling intermediate symlink directory pointing outside workspace MUST fail closed!
	dangling_target, _ := filepath.join({outside_dir, "nonexistent-sub"}, context.allocator)
	dangling_link, _ := filepath.join({ws_root, "dangling-dir"}, context.allocator)
	defer delete(dangling_target, context.allocator)
	defer delete(dangling_link, context.allocator)
	dt_c, _ := strings.clone_to_cstring(dangling_target, context.allocator)
	dl_c, _ := strings.clone_to_cstring(dangling_link, context.allocator)
	defer delete(dt_c, context.allocator)
	defer delete(dl_c, context.allocator)
	if posix.symlink(dt_c, dl_c) == .OK {
		_, dang_err := confine_path_to_workspace(ws_root, "dangling-dir/nested/shot.png", context.allocator)
		testing.expect_value(t, dang_err, Driver_Error.Path_Escape)
	}
}

@(test)
test_ffmpeg_wall_clock_deadline_and_ffconcat_escaping :: proc(t: ^testing.T) {
	// B-P1-8: Single-quote escaping in ffconcat lines (`'` -> `'\''`).
	b := strings.builder_make(0, 64, context.allocator)
	defer strings.builder_destroy(&b)
	write_ffconcat_file_line(&b, "frame'01.jpg")
	testing.expect_value(t, strings.to_string(b), "file 'frame'\\''01.jpg'\n")

	// B-P1-8: Wall-clock deadline kills hanging child cleanly in ~200ms (not 15s) and survives >500 stderr lines!
	if sh_bin, has_sh := bproc.find_in_path("sh", context.allocator); has_sh {
		defer delete(sh_bin, context.allocator)

		// 1. Verbose stderr (>500 writes, well above old buggy 300-read cap) completes with exit 0!
		noisy_argv := [?]string{sh_bin, "-c", "i=0; while [ $i -lt 500 ]; do echo line-$i >&2; i=$((i+1)); done"}
		rc1, to1, err1 := run_argv_with_deadline(noisy_argv[:], 5000, context.allocator)
		testing.expect_value(t, err1, bproc.Proc_Error.None)
		testing.expect(t, !to1)
		testing.expect_value(t, rc1, i32(0))

		// 2. Hanging child is cleanly SIGKILL'd at the real wall-clock deadline!
		t0 := time.tick_now()
		hang_argv := [?]string{sh_bin, "-c", "sleep 5"}
		_, to2, err2 := run_argv_with_deadline(hang_argv[:], 200, context.allocator)
		elapsed_ms := int(time.tick_since(t0) / time.Millisecond)
		testing.expect_value(t, err2, bproc.Proc_Error.None)
		testing.expect(t, to2)
		testing.expect(t, elapsed_ms >= 150 && elapsed_ms < 2500)
	}
}

// =============================================================================
// LIVE CHROME E2E TEST (runs whenever Chrome/Chromium is detected on host)
// =============================================================================

@(private = "file")
LIVE_IFRAME_HTML :: `<!doctype html>
<html>
<head><meta charset="utf-8"><title>Inner Frame</title></head>
<body style="margin:0;padding:10px;background:#eef;">
  <button id="frame-btn" type="button" onclick="document.getElementById('frame-out').textContent='frame-clicked'">Inside Frame</button>
  <span id="frame-out">frame-idle</span>
</body>
</html>`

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
  #tall-spacer { height: 1900px; background: linear-gradient(#f4f6f9, #dbe4f0); }
  #css-cb {
    appearance: none; -webkit-appearance: none;
    position: relative; width: 22px; height: 22px;
    border: 2px solid #334; border-radius: 4px; vertical-align: middle; cursor: pointer;
  }
  #css-cb:checked::after {
    content: "✓"; position: absolute; inset: 0;
    display: flex; align-items: center; justify-content: center;
    background: #2563eb; color: #fff; font-size: 16px;
  }
  #pseudo-btn { position: relative; min-width: 110px; min-height: 36px; }
  #pseudo-btn::after {
    content: "X"; position: absolute; inset: 0;
    display: flex; align-items: center; justify-content: center;
    background: rgba(37, 99, 235, 0.2);
  }
  #perm-wrap { position: relative; display: inline-block; }
  #perm-blocker { position: absolute; inset: 0; background: rgba(200, 0, 0, 0.5); z-index: 10; }
  #perm-blocker::after { content: "BLOCKED"; position: absolute; inset: 0; }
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
      <option value="vip" disabled>VIP</option>
    </select>
    <label><input id="agree" type="checkbox" /> Accept Terms</label>
    <button id="add-btn" type="submit">Add Task</button>
  </form>

  <div>
    <input id="css-cb" type="checkbox" />
    <button id="pseudo-btn" type="button" onclick="document.getElementById('pseudo-out').textContent='pseudo-clicked'">Pseudo Action</button>
    <span id="pseudo-out" data-testid="pseudo-out">idle</span>
    <span id="perm-wrap">
      <button id="blocked-btn" type="button">Blocked Button</button>
      <div id="perm-blocker"></div>
    </span>
  </div>

  <ul id="tasks"></ul>

  <div>
    <label for="unicode-input">Unicode Field</label>
    <input id="unicode-input" type="text" />
  </div>

  <div>
    <label for="ctrl-input">Controlled Input</label>
    <input id="ctrl-input" type="text" value="seed" />
    <span id="ctrl-state" data-testid="ctrl-state">seed|in:0|ch:0</span>
  </div>

  <button id="fetch-btn" type="button" onclick="loadItems()">Fetch API</button>
  <div id="api-result" data-testid="api-result">idle</div>

  <button id="dialog-btn" type="button" onclick="triggerDialog()">Open Confirm</button>
  <div id="dialog-result" data-testid="dialog-result">none</div>

  <div id="shadow-host"></div>

  <iframe id="child-frame" src="/frame" width="320" height="80" style="border:1px solid #999;"></iframe>

  <div id="tall-spacer"></div>
  <button id="below-fold-btn" type="button" onclick="document.getElementById('below-out').textContent='scrolled-hit-ok'">Below The Fold</button>
  <span id="below-out" data-testid="below-out">waiting</span>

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

    // Controlled-input emulation: tracks input & change events faithfully.
    (function() {
      var inp = document.getElementById("ctrl-input");
      var out = document.getElementById("ctrl-state");
      var inCount = 0, chCount = 0;
      inp.addEventListener("input", function() {
        inCount += 1;
        out.textContent = inp.value + "|in:" + inCount + "|ch:" + chCount;
      });
      inp.addEventListener("change", function() {
        chCount += 1;
        out.textContent = inp.value + "|in:" + inCount + "|ch:" + chCount;
      });
    })();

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
		_ = net.set_option(sock, .Receive_Timeout, 150 * time.Millisecond)
		_ = net.set_option(sock, .Send_Timeout, 1 * time.Second)
		req_buf: [2048]u8
		n, rerr := net.recv_tcp(sock, req_buf[:])
		if rerr == nil && n > 0 {
			req := string(req_buf[:n])
			body := ""
			ctype := "text/html; charset=utf-8"
			if strings.has_prefix(req, "GET /api/items") {
				body = `{"items":["real-server-item"]}`
				ctype = "application/json"
			} else if strings.has_prefix(req, "GET /frame") {
				body = LIVE_IFRAME_HTML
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

		// 1. Navigate to our live HTML+JS+ShadowDOM+iframe+below-fold harness.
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
		// Study 2 P2-4: Disabled <option> MUST fail with .Not_Enabled (X9459) and crisp message!
		testing.expect_value(t, select_option(sess, `#priority`, "vip"), Driver_Error.Not_Enabled)
		testing.expect(t, strings.contains(sess.last_error_detail, "is disabled"))
		testing.expect_value(t, check(sess, `#agree`), Driver_Error.None)
		testing.expect_value(t, click(sess, `role=button[name="Add Task"]`), Driver_Error.None)
		testing.expect_value(t, wait_for_text(sess, "Ship CDP Engine [high]"), Driver_Error.None)

		// 3b. Hardening H2-1: CSS ::after pseudo-elements on custom checkbox (check -> uncheck)
		//     and full-cover button::after MUST NOT trigger false X9461 (Obscured), while a real
		//     occluding overlay (even one with ::after) MUST STILL reject with .Obscured!
		testing.expect_value(t, check(sess, `#css-cb`), Driver_Error.None)
		cb_st1, cb_e1 := read_element_state(sess, `#css-cb`, "", context.allocator)
		testing.expect_value(t, cb_e1, Driver_Error.None)
		testing.expect(t, cb_st1.checked)
		element_state_destroy(&cb_st1)

		testing.expect_value(t, uncheck(sess, `#css-cb`), Driver_Error.None)
		cb_st2, cb_e2 := read_element_state(sess, `#css-cb`, "", context.allocator)
		testing.expect_value(t, cb_e2, Driver_Error.None)
		testing.expect(t, !cb_st2.checked)
		element_state_destroy(&cb_st2)

		testing.expect_value(t, click(sess, `#pseudo-btn`), Driver_Error.None)
		ps_st, ps_e := read_element_state(sess, `testid=pseudo-out`, "", context.allocator)
		testing.expect_value(t, ps_e, Driver_Error.None)
		testing.expect_value(t, ps_st.text, "pseudo-clicked")
		element_state_destroy(&ps_st)

		testing.expect_value(t, click(sess, `#blocked-btn`, 200), Driver_Error.Obscured)

		// Study 2 P2-4: Escaping mock body_file and screenshot paths MUST set crisp session errors!
		testing.expect_value(
			t,
			mock_add(sess, Mock_Rule{url_pattern = "*/esc*", body_file = "../../etc/passwd"}),
			Driver_Error.Path_Escape,
		)
		testing.expect(t, strings.contains(sess.last_error_detail, "escapes workspace root"))
		testing.expect_value(t, screenshot(sess, "../../escape-shot.png"), Driver_Error.Path_Escape)
		testing.expect(t, strings.contains(sess.last_error_detail, "escapes workspace root"))

		// 4. B-P0-3: German umlauts + emoji `type_text` (must NOT break UTF-8 / WS 1007!).
		unicode_sample := "Größe 🚀 äöüß"
		testing.expect_value(t, type_text(sess, `#unicode-input`, unicode_sample), Driver_Error.None)
		uni_st, uni_err := read_element_state(sess, `#unicode-input`, "", context.allocator)
		testing.expect_value(t, uni_err, Driver_Error.None)
		testing.expect_value(t, uni_st.value, unicode_sample)
		element_state_destroy(&uni_st)

		// 5. B-P0-10: Controlled-input `fill("alpha")` then `fill("")` fires input+change and clears!
		testing.expect_value(t, fill(sess, `#ctrl-input`, "alpha"), Driver_Error.None)
		testing.expect_value(t, fill(sess, `#ctrl-input`, ""), Driver_Error.None)
		ctrl_st, ctrl_err := read_element_state(sess, `testid=ctrl-state`, "", context.allocator)
		testing.expect_value(t, ctrl_err, Driver_Error.None)
		testing.expect(t, strings.has_prefix(ctrl_st.text, "|in:"))
		testing.expect(t, !strings.contains(ctrl_st.text, "|in:0"))
		testing.expect(t, !strings.contains(ctrl_st.text, "|ch:0"))
		element_state_destroy(&ctrl_st)

		// 6. Open Shadow DOM piercing locator (`>>`) + hit-test via DOM.getNodeForLocation!
		testing.expect_value(
			t,
			click(sess, `#shadow-host >> role=button[name="Shadow Action"]`),
			Driver_Error.None,
		)
		shadow_st, sh_err := read_element_state(sess, `#shadow-host >> #sout`, "", context.allocator)
		testing.expect_value(t, sh_err, Driver_Error.None)
		testing.expect_value(t, shadow_st.text, "shadow-clicked")
		element_state_destroy(&shadow_st)

		// 7. B-P0-2: Same-origin `<iframe>` piercing locator + hit-testing!
		testing.expect_value(
			t,
			click(sess, `#child-frame >> role=button[name="Inside Frame"]`),
			Driver_Error.None,
		)
		frame_st, fr_err := read_element_state(sess, `#child-frame >> #frame-out`, "", context.allocator)
		testing.expect_value(t, fr_err, Driver_Error.None)
		testing.expect_value(t, frame_st.text, "frame-clicked")
		element_state_destroy(&frame_st)

		// 8. B-P0-2: Scrolled below-the-fold button hit-testing + selector screenshot!
		testing.expect_value(t, click(sess, `#below-fold-btn`), Driver_Error.None)
		below_st, bl_err := read_element_state(sess, `testid=below-out`, "", context.allocator)
		testing.expect_value(t, bl_err, Driver_Error.None)
		testing.expect_value(t, below_st.text, "scrolled-hit-ok")
		element_state_destroy(&below_st)

		sel_png, _ := filepath.join({art_dir, "below-fold-btn.png"}, context.allocator)
		defer delete(sel_png, context.allocator)
		testing.expect_value(
			t,
			screenshot(sess, sel_png, Screenshot_Options{mode = .Selector, selector = "#below-fold-btn"}),
			Driver_Error.None,
		)
		sel_bytes, sberr := os.read_entire_file(sel_png, context.allocator)
		testing.expect(t, sberr == nil && len(sel_bytes) > 64)
		if sberr == nil {
			testing.expect_value(t, sel_bytes[0], u8(0x89))
			testing.expect_value(t, sel_bytes[1], u8('P'))
			delete(sel_bytes, context.allocator)
		}

		// 9. Network mock (`Fetch.enable` async handler) intercepting `/api/items`!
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

		// 10. JS Dialog auto-handling (`confirm()` accepted cleanly without hanging!).
		dialog(sess, true)
		testing.expect_value(t, click(sess, `role=button[name="Open Confirm"]`), Driver_Error.None)
		testing.expect_value(t, wait_for_text(sess, "accepted"), Driver_Error.None)

		// 11. Compact A11y Snapshot (including same-origin iframe) + clicking via `@eN` ref!
		snap, snap_err := snapshot(sess, Snapshot_Options{interactive_only = true}, context.allocator)
		testing.expect_value(t, snap_err, Driver_Error.None)
		testing.expect(t, strings.contains(snap, `button "Fetch API"`))
		testing.expect(t, strings.contains(snap, `button "Inside Frame"`))
		testing.expect(t, strings.contains(snap, "@e1"))
		delete(snap, context.allocator)

		add_ref := ""
		for k, v in sess.ref_table {
			if v.role == "button" && v.name == "Add Task" {
				add_ref = k
				break
			}
		}
		testing.expect(t, len(add_ref) > 0)
		add_ref_copy, _ := strings.clone(add_ref, context.allocator)
		defer delete(add_ref_copy, context.allocator)
		testing.expect_value(t, click(sess, add_ref_copy), Driver_Error.None)

		// 12. B-P1-3: Stale `@eN` ref after navigation MUST fail with `.Stale_Ref`!
		testing.expect_value(t, reload(sess, .Load), Driver_Error.None)
		stale_err := click(sess, add_ref_copy, 500)
		testing.expect_value(t, stale_err, Driver_Error.Stale_Ref)

		// 13. Screenshot PNG magic bytes verification (`\x89PNG\r\n\x1a\n`).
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

		// 14. Stop screencast & verify frames + mp4 (when ffmpeg is installed).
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

	// 15. Close Chrome and verify ZERO surviving Chrome processes!
	browser_close(br)
	testing.expect(t, !bproc.is_pid_alive(chrome_pid))
	testing.expect(t, !bproc.has_live_process_in_pgid(chrome_pgid, context.allocator))
}

// =============================================================================
// LIVE CHROME SOTA UPGRADE MATRIX TEST:
//   1. Full Cookies (httpOnly/sameSite/path/expires) & Storage (local/session/invalid kind)
//   2. Real Drag & Drop (HTML5 DnD AND Pointer-Event Drag)
//   3. Confined File Downloads (`wait_download` inside `<artifacts_dir>/downloads/`)
//   4. Multi-Tab / Popups (`wait_popup`, `switch_tab`, `close_tab`, `list_tabs`)
//   5. True Two-Port Cross-Origin OOPIF `<iframe>` (`iframe#id >> ...`, `frame=... >> ...`, `@eN`)
// =============================================================================

@(private = "file")
SOTA_CSV_BODY :: "id,name,score\n1,mimir,100\n2,odin,99\n"

@(private = "file")
SOTA_POPUP_HTML :: `<!doctype html>
<html>
<head><meta charset="utf-8"><title>Popup Window</title></head>
<body>
  <h1 id="pop-title">Popup Ready</h1>
  <button id="pop-btn" type="button" onclick="document.getElementById('pop-out').textContent='popup-clicked'">Popup Action</button>
  <span id="pop-out">pop-idle</span>
</body>
</html>`

@(private = "file")
SOTA_XORIGIN_WIDGET_HTML :: `<!doctype html>
<html>
<head>
<meta charset="utf-8">
<title>Cross Origin Widget</title>
<style>
  body { margin: 0; padding: 12px; font-family: sans-serif; background: #fef3c7; }
  button { padding: 8px 14px; margin-right: 8px; }
  input { padding: 6px; width: 180px; }
</style>
</head>
<body>
  <button id="xo-btn" type="button" onclick="window.__xoClicks=(window.__xoClicks||0)+1; document.getElementById('xo-status').textContent='xo-clicked-'+window.__xoClicks">Cross Origin Go</button>
  <input id="xo-input" type="text" placeholder="Cross Origin Input" oninput="document.getElementById('xo-val').textContent=this.value" />
  <div id="xo-status">xo-idle</div>
  <div id="xo-val">empty</div>
</body>
</html>`

@(private = "file")
SOTA_OOPIF_HTML :: `<!doctype html>
<html>
<head>
<meta charset="utf-8">
<title>True OOPIF Widget</title>
<style>
  body { margin: 0; padding: 12px; font-family: sans-serif; background: #e0e7ff; }
  button { padding: 8px 14px; margin-right: 8px; }
  input { padding: 6px; width: 180px; }
</style>
</head>
<body>
  <button id="oopif-btn" type="button" onclick="window.__ooClicks=(window.__ooClicks||0)+1; document.getElementById('oopif-status').textContent='oopif-clicked-'+window.__ooClicks">OOPIF Action</button>
  <input id="oopif-input" type="text" placeholder="OOPIF Input" />
  <div id="oopif-status">oopif-idle</div>
</body>
</html>`

@(private = "file")
SOTA_MAIN_HTML_TMPL :: `<!doctype html>
<html>
<head>
<meta charset="utf-8">
<title>SOTA Main Page</title>
<style>
  body { font-family: sans-serif; padding: 16px; }
  .row { display: flex; gap: 32px; margin: 12px 0; align-items: center; }
  .box { width: 110px; height: 50px; display: flex; align-items: center; justify-content: center; border: 2px solid #334; user-select: none; }
  #dnd-src, #ptr-src { background: #bfdbfe; cursor: grab; }
  #dnd-dst, #ptr-dst { background: #dcfce7; }
  #xframe-wrap { position: relative; display: inline-block; margin-top: 12px; }
  #xframe-cover { display: none; position: absolute; inset: 0; background: rgba(200,0,0,0.4); z-index: 20; }
  #xframe-cover.on { display: block; }
</style>
</head>
<body>
  <h1 id="main-title">SOTA Main</h1>

  <div class="row">
    <div id="dnd-src" class="box" draggable="true">HTML5 Drag</div>
    <div id="dnd-dst" class="box">HTML5 Drop</div>
    <span id="dnd-out">dnd-idle</span>
  </div>

  <div class="row">
    <div id="ptr-src" class="box">Ptr Drag</div>
    <div id="ptr-dst" class="box">Ptr Drop</div>
    <span id="ptr-out">ptr-idle</span>
  </div>

  <div>
    <a id="dl-link" download="report.csv" href="/download">Download Report</a>
    <a id="popup-link" target="_blank" href="/popup">Open Popup Link</a>
    <button id="popup-btn" type="button" onclick="window.open('/popup?via=js', '_blank')">Open JS Popup</button>
  </div>

  <div id="xframe-wrap">
    <iframe id="xframe" src="http://127.0.0.1:__PEER_PORT__/widget" width="420" height="100" style="border:2px solid #92400e;"></iframe>
    <div id="xframe-cover"></div>
  </div>
  <div style="margin-top:8px;">
    <iframe id="oopif-frame" src="http://localhost:__PEER_PORT__/oopif" width="420" height="100" style="border:2px solid #3730a3;"></iframe>
  </div>

  <script>
    // 1. HTML5 Drag & Drop handlers
    var dndSrc = document.getElementById("dnd-src");
    var dndDst = document.getElementById("dnd-dst");
    dndSrc.addEventListener("dragstart", function(e) {
      e.dataTransfer.setData("text/plain", "payload-42");
    });
    dndDst.addEventListener("dragover", function(e) {
      e.preventDefault();
    });
    dndDst.addEventListener("drop", function(e) {
      e.preventDefault();
      var payload = e.dataTransfer.getData("text/plain");
      document.getElementById("dnd-out").textContent = "html5-dropped:" + payload;
    });

    // 2. Pointer-Event Drag handlers (dnd-kit / SortableJS style)
    var ptrSrc = document.getElementById("ptr-src");
    var ptrDst = document.getElementById("ptr-dst");
    var dragging = false;
    var moves = 0;
    ptrSrc.addEventListener("pointerdown", function(e) {
      dragging = true;
      moves = 0;
    });
    document.addEventListener("pointermove", function(e) {
      if (dragging && (e.buttons & 1)) {
        moves += 1;
      }
    });
    document.addEventListener("pointerup", function(e) {
      if (!dragging) return;
      dragging = false;
      var r = ptrDst.getBoundingClientRect();
      if (e.clientX >= r.left && e.clientX <= r.right && e.clientY >= r.top && e.clientY <= r.bottom && moves >= 3) {
        document.getElementById("ptr-out").textContent = "ptr-dropped:" + moves;
      }
    });
  </script>
</body>
</html>`

@(private = "file")
SOTA_Server :: struct {
	listener:     net.TCP_Socket,
	port:         int,
	peer_port:    int,
	is_peer_only: bool,
	stop:         bool,
}

@(private = "file")
sota_http_proc :: proc(t: ^thread.Thread) {
	srv := (^SOTA_Server)(t.data)
	for !sync.atomic_load_explicit(&srv.stop, .Acquire) {
		sock, _, err := net.accept_tcp(srv.listener)
		if err != nil {
			break
		}
		_ = net.set_option(sock, .Receive_Timeout, 150 * time.Millisecond)
		_ = net.set_option(sock, .Send_Timeout, 1 * time.Second)
		req_buf: [2048]u8
		n, rerr := net.recv_tcp(sock, req_buf[:])
		if rerr == nil && n > 0 {
			req := string(req_buf[:n])
			if srv.is_peer_only {
				body := SOTA_OOPIF_HTML if strings.has_prefix(req, "GET /oopif") else SOTA_XORIGIN_WIDGET_HTML
				hdr := fmt.aprintf(
					"HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: %d\r\nConnection: close\r\n\r\n",
					len(body),
					allocator = context.allocator,
				)
				_, _ = net.send_tcp(sock, transmute([]u8)hdr)
				_, _ = net.send_tcp(sock, transmute([]u8)body)
				delete(hdr, context.allocator)
			} else if strings.has_prefix(req, "GET /download") {
				hdr := fmt.aprintf(
					"HTTP/1.1 200 OK\r\nContent-Type: text/csv; charset=utf-8\r\nContent-Disposition: attachment; filename=\"report.csv\"\r\nContent-Length: %d\r\nConnection: close\r\n\r\n",
					len(SOTA_CSV_BODY),
					allocator = context.allocator,
				)
				_, _ = net.send_tcp(sock, transmute([]u8)hdr)
				_, _ = net.send_tcp(sock, transmute([]u8)string(SOTA_CSV_BODY))
				delete(hdr, context.allocator)
			} else if strings.has_prefix(req, "GET /popup") {
				hdr := fmt.aprintf(
					"HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: %d\r\nConnection: close\r\n\r\n",
					len(SOTA_POPUP_HTML),
					allocator = context.allocator,
				)
				_, _ = net.send_tcp(sock, transmute([]u8)hdr)
				_, _ = net.send_tcp(sock, transmute([]u8)string(SOTA_POPUP_HTML))
				delete(hdr, context.allocator)
			} else {
				port_s := fmt.aprintf("%d", srv.peer_port, allocator = context.allocator)
				main_html, _ := strings.replace_all(SOTA_MAIN_HTML_TMPL, "__PEER_PORT__", port_s, context.allocator)
				delete(port_s, context.allocator)
				hdr := fmt.aprintf(
					"HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: %d\r\nConnection: close\r\n\r\n",
					len(main_html),
					allocator = context.allocator,
				)
				_, _ = net.send_tcp(sock, transmute([]u8)hdr)
				_, _ = net.send_tcp(sock, transmute([]u8)main_html)
				delete(hdr, context.allocator)
				delete(main_html, context.allocator)
			}
		}
		net.close(sock)
	}
}

@(test)
test_live_chrome_sota_cookies_storage_drag_download_tabs_oopif :: proc(t: ^testing.T) {
	disc, derr := bproc.discover_browser({}, context.allocator)
	defer bproc.discover_result_destroy(&disc)
	if derr != .None {
		log.info("Skipping live Chrome SOTA test: no local Chrome/Chromium detected")
		return
	}

	// Start TWO distinct loopback HTTP servers on two different ports (true Cross-Origin!).
	l2, l2err := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	testing.expect(t, l2err == nil)
	ep2, ep2err := net.bound_endpoint(l2)
	testing.expect(t, ep2err == nil)

	l1, l1err := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	testing.expect(t, l1err == nil)
	ep1, ep1err := net.bound_endpoint(l1)
	testing.expect(t, ep1err == nil)
	testing.expect(t, ep1.port != ep2.port)

	srv2 := SOTA_Server{listener = l2, port = ep2.port, is_peer_only = true}
	th2 := thread.create(sota_http_proc)
	th2.data = &srv2
	thread.start(th2)
	defer {
		sync.atomic_store_explicit(&srv2.stop, true, .Release)
		_ = net.shutdown(l2, .Both)
		if ws, werr := net.dial_tcp_from_endpoint(net.Endpoint{address = net.IP4_Loopback, port = srv2.port}); werr == nil {
			net.close(ws)
		}
		net.close(l2)
		thread.join(th2)
		thread.destroy(th2)
	}

	srv1 := SOTA_Server{listener = l1, port = ep1.port, peer_port = ep2.port}
	th1 := thread.create(sota_http_proc)
	th1.data = &srv1
	thread.start(th1)
	defer {
		sync.atomic_store_explicit(&srv1.stop, true, .Release)
		_ = net.shutdown(l1, .Both)
		if ws, werr := net.dial_tcp_from_endpoint(net.Endpoint{address = net.IP4_Loopback, port = srv1.port}); werr == nil {
			net.close(ws)
		}
		net.close(l1)
		thread.join(th1)
		thread.destroy(th1)
	}

	tmp_base, _ := os.temp_directory(context.allocator)
	defer delete(tmp_base, context.allocator)
	art_dir, _ := filepath.join({tmp_base, "mimir-driver-sota-live"}, context.allocator)
	defer {
		_ = os.remove_all(art_dir)
		delete(art_dir, context.allocator)
	}
	_ = os.remove_all(art_dir)

	br, launch_detail, berr := browser_launch(
		bproc.Chrome_Options{
			browser_path       = disc.path,
			sandbox            = .Auto,
			startup_timeout_ms = 15_000,
		},
		context.allocator,
	)
	delete(launch_detail, context.allocator)
	testing.expect_value(t, berr, Driver_Error.None)
	if berr != .None {
		return
	}
	chrome_pid := br.chrome.child.pid
	chrome_pgid := br.chrome.child.pgid

	{
		sess, serr := session_create(
			br.cdp,
			Session_Options{
				viewport_width     = 1100,
				viewport_height    = 760,
				default_timeout_ms = 10_000,
				artifacts_dir      = art_dir,
			},
			context.allocator,
		)
		testing.expect_value(t, serr, Driver_Error.None)
		defer session_close(sess)

		main_url := fmt.aprintf("http://127.0.0.1:%d/", srv1.port, allocator = context.allocator)
		defer delete(main_url, context.allocator)
		testing.expect_value(t, goto(sess, main_url, .Load), Driver_Error.None)

		// 1. Full Cookies & Storage (including strict invalid kind rejection!)
		testing.expect_value(
			t,
			set_cookie(sess, Cookie_Input{
				name        = "sid",
				value       = "secret-token-99",
				url         = main_url,
				path        = "/",
				http_only   = true,
				same_site   = "Lax",
				expires     = 1893456000,
				has_expires = true,
			}),
			Driver_Error.None,
		)
		testing.expect_value(
			t,
			set_cookie(sess, Cookie_Input{name = "bad", value = "1", same_site = "Bogus"}),
			Driver_Error.Invalid_Argument,
		)

		cookies_json, cg_err := get_cookies(sess, nil, context.allocator)
		testing.expect_value(t, cg_err, Driver_Error.None)
		testing.expect(t, strings.contains(cookies_json, `"name":"sid"`))
		testing.expect(t, strings.contains(cookies_json, `"value":"secret-token-99"`))
		testing.expect(t, strings.contains(cookies_json, `"httpOnly":true`))
		testing.expect(t, strings.contains(cookies_json, `"sameSite":"Lax"`))
		delete(cookies_json, context.allocator)

		testing.expect_value(t, clear_cookies(sess), Driver_Error.None)
		cookies_after, ca_err := get_cookies(sess, nil, context.allocator)
		testing.expect_value(t, ca_err, Driver_Error.None)
		testing.expect_value(t, cookies_after, "[]")
		delete(cookies_after, context.allocator)

		testing.expect_value(t, set_storage(sess, "local", "theme", "dark"), Driver_Error.None)
		testing.expect_value(t, set_storage(sess, "session", "step", "2"), Driver_Error.None)
		testing.expect_value(t, set_storage(sess, "bogus", "k", "v"), Driver_Error.Invalid_Argument)
		testing.expect_value(t, remove_storage(sess, "bogus", "k"), Driver_Error.Invalid_Argument)
		testing.expect_value(t, clear_storage(sess, "bogus"), Driver_Error.Invalid_Argument)

		v_loc, _ := eval_string(sess, `localStorage.getItem("theme")`, context.allocator)
		testing.expect_value(t, v_loc, "dark")
		delete(v_loc, context.allocator)

		v_ses, _ := eval_string(sess, `sessionStorage.getItem("step")`, context.allocator)
		testing.expect_value(t, v_ses, "2")
		delete(v_ses, context.allocator)

		testing.expect_value(t, remove_storage(sess, "local", "theme"), Driver_Error.None)
		v_loc2, _ := eval_string(sess, `localStorage.getItem("theme")`, context.allocator)
		testing.expect_value(t, v_loc2, "")
		delete(v_loc2, context.allocator)

		testing.expect_value(t, set_storage(sess, "local", "keep", "1"), Driver_Error.None)
		testing.expect_value(t, clear_storage(sess, "session"), Driver_Error.None)
		v_ses2, _ := eval_string(sess, `sessionStorage.getItem("step")`, context.allocator)
		testing.expect_value(t, v_ses2, "")
		delete(v_ses2, context.allocator)
		v_keep, _ := eval_string(sess, `localStorage.getItem("keep")`, context.allocator)
		testing.expect_value(t, v_keep, "1")
		delete(v_keep, context.allocator)

		testing.expect_value(t, clear_storage(sess, "all"), Driver_Error.None)
		v_keep2, _ := eval_string(sess, `localStorage.getItem("keep")`, context.allocator)
		testing.expect_value(t, v_keep2, "")
		delete(v_keep2, context.allocator)

		// 2. Real Drag & Drop: BOTH HTML5 DnD AND Pointer-Event Drag!
		testing.expect_value(t, drag_and_drop(sess, "#dnd-src", "#dnd-dst"), Driver_Error.None)
		dnd_st, dnd_e := read_element_state(sess, "#dnd-out", "", context.allocator)
		testing.expect_value(t, dnd_e, Driver_Error.None)
		testing.expect_value(t, dnd_st.text, "html5-dropped:payload-42")
		element_state_destroy(&dnd_st)

		testing.expect_value(t, drag_and_drop(sess, "#ptr-src", "#ptr-dst"), Driver_Error.None)
		ptr_st, ptr_e := read_element_state(sess, "#ptr-out", "", context.allocator)
		testing.expect_value(t, ptr_e, Driver_Error.None)
		testing.expect(t, strings.has_prefix(ptr_st.text, "ptr-dropped:"))
		element_state_destroy(&ptr_st)

		// 3. Confined File Download Interception & Verification (`wait_download`)
		testing.expect_value(t, click(sess, "#dl-link"), Driver_Error.None)
		dl, dl_err := wait_download(sess, "report.csv", i64(len(SOTA_CSV_BODY)), 8000, context.allocator)
		defer download_result_destroy(&dl)
		testing.expect_value(t, dl_err, Driver_Error.None)
		testing.expect_value(t, dl.suggested_filename, "report.csv")
		testing.expect_value(t, dl.size_bytes, i64(len(SOTA_CSV_BODY)))
		testing.expect(t, strings.has_prefix(dl.saved_path, sess.downloads_dir))
		testing.expect(t, os.is_file(dl.saved_path))
		dl_bytes, dlr_err := os.read_entire_file(dl.saved_path, context.allocator)
		testing.expect(t, dlr_err == nil)
		if dlr_err == nil {
			testing.expect_value(t, string(dl_bytes), SOTA_CSV_BODY)
			delete(dl_bytes, context.allocator)
		}

		// 4. Multi-Tab / Popup Support (`wait_popup`, `list_tabs`, `switch_tab`, `close_tab`)
		// Closing the last remaining tab MUST fail cleanly with `.Invalid_Argument`.
		testing.expect_value(t, close_tab(sess), Driver_Error.Invalid_Argument)

		// Open popup via <a target="_blank">
		testing.expect_value(t, click(sess, "#popup-link"), Driver_Error.None)
		pop_tab, pop_err := wait_popup(sess, 8000, context.allocator)
		defer tab_info_destroy(&pop_tab, context.allocator)
		testing.expect_value(t, pop_err, Driver_Error.None)
		testing.expect(t, strings.contains(pop_tab.url, "/popup"))
		testing.expect_value(t, pop_tab.title, "Popup Window")

		// Interact directly inside the popup tab!
		testing.expect_value(t, click(sess, "#pop-btn"), Driver_Error.None)
		pop_st, pop_se := read_element_state(sess, "#pop-out", "", context.allocator)
		testing.expect_value(t, pop_se, Driver_Error.None)
		testing.expect_value(t, pop_st.text, "popup-clicked")
		element_state_destroy(&pop_st)

		tabs, active_i, lterr := list_tabs(sess, context.allocator)
		testing.expect_value(t, lterr, Driver_Error.None)
		testing.expect_value(t, len(tabs), 2)
		testing.expect_value(t, active_i, 1)
		tab_info_slice_destroy(tabs, context.allocator)

		// Switch back to Tab 0 by index, verify main page is active, then switch to popup by title_contains and close it!
		testing.expect_value(t, switch_tab(sess, Switch_Tab_Options{index = 0, has_index = true}), Driver_Error.None)
		t0_title, _ := page_title(sess, context.allocator)
		testing.expect_value(t, t0_title, "SOTA Main Page")
		delete(t0_title, context.allocator)

		testing.expect_value(t, switch_tab(sess, Switch_Tab_Options{title_contains = "Popup"}), Driver_Error.None)
		testing.expect_value(t, close_tab(sess), Driver_Error.None)
		after_close_title, _ := page_title(sess, context.allocator)
		testing.expect_value(t, after_close_title, "SOTA Main Page")
		delete(after_close_title, context.allocator)

		// Also verify window.open() popup works cleanly (enabled by --disable-popup-blocking)!
		testing.expect_value(t, click(sess, "#popup-btn"), Driver_Error.None)
		pop2, pop2_err := wait_popup(sess, 8000, context.allocator)
		defer tab_info_destroy(&pop2, context.allocator)
		testing.expect_value(t, pop2_err, Driver_Error.None)
		testing.expect(t, strings.contains(pop2.url, "via=js"))
		testing.expect_value(t, close_tab(sess), Driver_Error.None)

		// 5. Cross-Origin `<iframe>` (BOTH Two-Port Same-Site 127.0.0.1:P2 AND True Cross-Site OOPIF localhost:P2!)
		// 5a. Two-port cross-origin: `iframe#xframe >> role=button[name="Cross Origin Go"]` & `frame=/widget >> #xo-input`
		testing.expect_value(
			t,
			click(sess, `iframe#xframe >> role=button[name="Cross Origin Go"]`, 8000),
			Driver_Error.None,
		)
		xo_st1, xo_e1 := read_element_state(sess, `iframe#xframe >> #xo-status`, "", context.allocator)
		testing.expect_value(t, xo_e1, Driver_Error.None)
		testing.expect_value(t, xo_st1.text, "xo-clicked-1")
		element_state_destroy(&xo_st1)

		testing.expect_value(t, fill(sess, `frame=/widget >> #xo-input`, "cross-origin-hello", 8000), Driver_Error.None)
		xo_inp, xo_ie := read_element_state(sess, `frame=/widget >> #xo-input`, "", context.allocator)
		testing.expect_value(t, xo_ie, Driver_Error.None)
		testing.expect_value(t, xo_inp.value, "cross-origin-hello")
		element_state_destroy(&xo_inp)

		// 5b. True Cross-Site OOPIF (`localhost:P2/oopif`): `iframe#oopif-frame >> ...`, `frame=/oopif >> ...`, AND `snapshot` `@eN`!
		testing.expect_value(
			t,
			click(sess, `iframe#oopif-frame >> role=button[name="OOPIF Action"]`, 8000),
			Driver_Error.None,
		)
		oo_st1, oo_e1 := read_element_state(sess, `iframe#oopif-frame >> #oopif-status`, "", context.allocator)
		testing.expect_value(t, oo_e1, Driver_Error.None)
		testing.expect_value(t, oo_st1.text, "oopif-clicked-1")
		element_state_destroy(&oo_st1)

		testing.expect_value(t, fill(sess, `frame=/oopif >> #oopif-input`, "oopif-hello", 8000), Driver_Error.None)
		oo_inp, oo_ie := read_element_state(sess, `frame=/oopif >> #oopif-input`, "", context.allocator)
		testing.expect_value(t, oo_ie, Driver_Error.None)
		testing.expect_value(t, oo_inp.value, "oopif-hello")
		element_state_destroy(&oo_inp)

		// 5c. Snapshot surfaces BOTH same-site cross-origin AND true OOPIF interactive `@eN` refs,
		//     and clicking `@eN` works directly on BOTH!
		snap, snap_err := snapshot(sess, Snapshot_Options{interactive_only = true}, context.allocator)
		testing.expect_value(t, snap_err, Driver_Error.None)
		testing.expect(t, strings.contains(snap, `button "Cross Origin Go"`))
		testing.expect(t, strings.contains(snap, `button "OOPIF Action"`))
		testing.expect(t, strings.contains(snap, "--- oopif "))
		delete(snap, context.allocator)

		xo_btn_ref := ""
		oo_btn_ref := ""
		for k, v in sess.ref_table {
			if v.role == "button" && v.name == "Cross Origin Go" {
				xo_btn_ref = k
			} else if v.role == "button" && v.name == "OOPIF Action" {
				oo_btn_ref = k
			}
		}
		testing.expect(t, len(xo_btn_ref) > 0)
		testing.expect(t, len(oo_btn_ref) > 0)
		xo_ref_copy, _ := strings.clone(xo_btn_ref, context.allocator)
		oo_ref_copy, _ := strings.clone(oo_btn_ref, context.allocator)
		defer delete(xo_ref_copy, context.allocator)
		defer delete(oo_ref_copy, context.allocator)

		testing.expect_value(t, click(sess, xo_ref_copy, 5000), Driver_Error.None)
		xo_st2, xo_e2 := read_element_state(sess, `frame=/widget >> #xo-status`, "", context.allocator)
		testing.expect_value(t, xo_e2, Driver_Error.None)
		testing.expect_value(t, xo_st2.text, "xo-clicked-2")
		element_state_destroy(&xo_st2)

		testing.expect_value(t, click(sess, oo_ref_copy, 5000), Driver_Error.None)
		oo_st2, oo_e2 := read_element_state(sess, `frame=/oopif >> #oopif-status`, "", context.allocator)
		testing.expect_value(t, oo_e2, Driver_Error.None)
		testing.expect_value(t, oo_st2.text, "oopif-clicked-2")
		element_state_destroy(&oo_st2)

		// 5d. Parent overlay covering the cross-origin <iframe> MUST reject click with `.Obscured`!
		cov_out, cov_err := eval_string(sess, `document.getElementById("xframe-cover").classList.add("on"); "ok"`, context.allocator)
		testing.expect_value(t, cov_err, Driver_Error.None)
		delete(cov_out, context.allocator)
		testing.expect_value(t, click(sess, `iframe#xframe >> role=button[name="Cross Origin Go"]`, 300), Driver_Error.Obscured)
	}

	// 6. Verify 0 surviving Chrome processes!
	browser_close(br)
	testing.expect(t, !bproc.is_pid_alive(chrome_pid))
	testing.expect(t, !bproc.has_live_process_in_pgid(chrome_pgid, context.allocator))
}

@(test)
test_download_guid_and_filename_sanitization_security :: proc(t: ^testing.T) {
	alloc := context.allocator

	// P0-2: Strict GUID validation (only ASCII alnum, `-`, `_`).
	testing.expect(t, is_valid_download_guid("a1b2c3d4-5678-90ab-cdef-1234567890ab"))
	testing.expect(t, is_valid_download_guid("guid_01-ABC"))
	testing.expect(t, !is_valid_download_guid(""))
	testing.expect(t, !is_valid_download_guid("../escape"))
	testing.expect(t, !is_valid_download_guid("a/b"))
	testing.expect(t, !is_valid_download_guid(`a\b`))
	testing.expect(t, !is_valid_download_guid(".hidden"))
	testing.expect(t, !is_valid_download_guid("a.b"))
	testing.expect(t, !is_valid_download_guid("bad\x00guid"))

	// P0-2: Dotfile & traversal sanitization falls back to safe GUID!
	fb := "safe-guid-1234"
	dot1 := sanitize_download_filename(".bashrc", fb, alloc)
	testing.expect_value(t, dot1, fb)
	delete(dot1, alloc)

	dot2 := sanitize_download_filename(".env", fb, alloc)
	testing.expect_value(t, dot2, fb)
	delete(dot2, alloc)

	dot3 := sanitize_download_filename("..secret", fb, alloc)
	testing.expect_value(t, dot3, fb)
	delete(dot3, alloc)

	trav := sanitize_download_filename("../../etc/passwd", fb, alloc)
	testing.expect_value(t, trav, "passwd")
	delete(trav, alloc)

	trav2 := sanitize_download_filename("a..b.txt", fb, alloc)
	testing.expect_value(t, trav2, fb)
	delete(trav2, alloc)

	ok_name := sanitize_download_filename("report-2026.csv", fb, alloc)
	testing.expect_value(t, ok_name, "report-2026.csv")
	delete(ok_name, alloc)
}

@(test)
test_live_chrome_redteam_regressions :: proc(t: ^testing.T) {
	alloc := context.allocator
	disc, derr := bproc.discover_browser({}, alloc)
	defer bproc.discover_result_destroy(&disc)
	if derr != .None {
		return
	}

	l2, l2err := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	testing.expect(t, l2err == nil)
	ep2, _ := net.bound_endpoint(l2)

	l1, l1err := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	testing.expect(t, l1err == nil)
	ep1, _ := net.bound_endpoint(l1)

	srv2 := SOTA_Server{listener = l2, port = ep2.port, is_peer_only = true}
	th2 := thread.create(sota_http_proc)
	th2.data = &srv2
	thread.start(th2)
	defer {
		sync.atomic_store_explicit(&srv2.stop, true, .Release)
		_ = net.shutdown(l2, .Both)
		if ws, werr := net.dial_tcp_from_endpoint(net.Endpoint{address = net.IP4_Loopback, port = srv2.port}); werr == nil {
			net.close(ws)
		}
		net.close(l2)
		thread.join(th2)
		thread.destroy(th2)
	}

	srv1 := SOTA_Server{listener = l1, port = ep1.port, peer_port = ep2.port}
	th1 := thread.create(sota_http_proc)
	th1.data = &srv1
	thread.start(th1)
	defer {
		sync.atomic_store_explicit(&srv1.stop, true, .Release)
		_ = net.shutdown(l1, .Both)
		if ws, werr := net.dial_tcp_from_endpoint(net.Endpoint{address = net.IP4_Loopback, port = srv1.port}); werr == nil {
			net.close(ws)
		}
		net.close(l1)
		thread.join(th1)
		thread.destroy(th1)
	}

	tmp_base, _ := os.temp_directory(alloc)
	defer delete(tmp_base, alloc)
	art_dir, _ := filepath.join({tmp_base, "mimir-driver-redteam-live"}, alloc)
	defer {
		_ = os.remove_all(art_dir)
		delete(art_dir, alloc)
	}
	_ = os.remove_all(art_dir)
	_ = os.make_directory_all(art_dir, os.perm(0o755))

	br, launch_detail, berr := browser_launch(
		bproc.Chrome_Options{
			browser_path       = disc.path,
			sandbox            = .Auto,
			startup_timeout_ms = 15_000,
			extra_args         = []string{"--disable-features=CustomTestFlag"},
		},
		alloc,
	)
	delete(launch_detail, alloc)
	testing.expect_value(t, berr, Driver_Error.None)
	if berr != .None {
		return
	}
	chrome_pid := br.chrome.child.pid
	chrome_pgid := br.chrome.child.pgid

	{
		// P0-2: `downloads_dir` escaping `artifacts_dir` MUST fail CLOSED with `.Path_Escape`!
		esc_sess, esc_err := session_create(
			br.cdp,
			Session_Options{
				artifacts_dir = art_dir,
				downloads_dir = "../escaped-downloads",
			},
			alloc,
		)
		testing.expect(t, esc_sess == nil)
		testing.expect_value(t, esc_err, Driver_Error.Path_Escape)

		sess, serr := session_create(
			br.cdp,
			Session_Options{
				viewport_width     = 1100,
				viewport_height    = 760,
				default_timeout_ms = 8000,
				artifacts_dir      = art_dir,
			},
			alloc,
		)
		testing.expect_value(t, serr, Driver_Error.None)
		defer session_close(sess)

		// P1-7: `set_cookie` on about:blank without url/domain -> `.Invalid_Argument`;
		// `set_storage` on about:blank -> `.Eval_Error` with exception description preserved!
		testing.expect_value(t, set_cookie(sess, Cookie_Input{name = "x", value = "1"}), Driver_Error.Invalid_Argument)
		st_err := set_storage(sess, "local", "k", "v")
		testing.expect_value(t, st_err, Driver_Error.Eval_Error)
		testing.expect(t, strings.contains(sess.last_error_detail, "SecurityError") || strings.contains(sess.last_error_detail, "Storage"))

		main_url := fmt.aprintf("http://127.0.0.1:%d/", srv1.port, allocator = alloc)
		defer delete(main_url, alloc)
		testing.expect_value(t, goto(sess, main_url, .Load), Driver_Error.None)

		// P1-7 & P2: NaN / Inf expires rejected; case-insensitive `same_site = "LAX"` accepted!
		testing.expect_value(
			t,
			set_cookie(sess, Cookie_Input{name = "nan_c", value = "1", url = main_url, expires = math.nan_f64(), has_expires = true}),
			Driver_Error.Invalid_Argument,
		)
		testing.expect_value(
			t,
			set_cookie(sess, Cookie_Input{name = "inf_c", value = "1", url = main_url, expires = math.inf_f64(1), has_expires = true}),
			Driver_Error.Invalid_Argument,
		)
		testing.expect_value(
			t,
			set_cookie(sess, Cookie_Input{name = "ci_c", value = "ok", url = main_url, same_site = "LAX"}),
			Driver_Error.None,
		)

		// P0-1: Multi-tab `record_start` + `mock_add` on Tab 0 -> `wait_popup` (switches to Tab 1) ->
		// `record_stop` + `mock_clear` while Tab 1 is active MUST unregister on Tab 0 (zero UAF under ASan!).
		frames_dir, _ := filepath.join({art_dir, "rec-frames"}, alloc)
		defer delete(frames_dir, alloc)
		testing.expect_value(t, record_start(sess, frames_dir), Driver_Error.None)
		testing.expect_value(t, mock_add(sess, Mock_Rule{url_pattern = "/api/mock-tab0", status = 200, body = "ok"}), Driver_Error.None)

		testing.expect_value(t, click(sess, "#popup-link"), Driver_Error.None)
		pop_tab, pop_err := wait_popup(sess, 8000, alloc)
		defer tab_info_destroy(&pop_tab, alloc)
		testing.expect_value(t, pop_err, Driver_Error.None)

		// Trigger stop & clear while Tab 1 is active!
		rec_res, rec_err := record_stop(sess, "", alloc)
		testing.expect_value(t, rec_err, Driver_Error.None)
		recording_result_destroy(&rec_res)
		testing.expect_value(t, mock_clear(sess, ""), Driver_Error.None)

		// Now bind screencast + mock to Tab 1, then close_tab MUST tear both down before closing Tab 1!
		frames_dir2, _ := filepath.join({art_dir, "rec-frames-tab1"}, alloc)
		defer delete(frames_dir2, alloc)
		testing.expect_value(t, record_start(sess, frames_dir2), Driver_Error.None)
		testing.expect_value(t, mock_add(sess, Mock_Rule{url_pattern = "/api/mock-tab1", status = 200, body = "ok"}), Driver_Error.None)
		testing.expect_value(t, close_tab(sess), Driver_Error.None)
		testing.expect(t, sess.screencast == nil)
		testing.expect(t, sess.mock_state == nil)

		// P1-9: Popup calls `window.close()` -> `list_tabs` drops dead tab and auto-activates Tab 0!
		testing.expect_value(t, click(sess, "#popup-btn"), Driver_Error.None)
		pop_self, ps_err := wait_popup(sess, 8000, alloc)
		defer tab_info_destroy(&pop_self, alloc)
		testing.expect_value(t, ps_err, Driver_Error.None)
		wc_out, _ := eval_string(sess, "window.close(); 'ok'", alloc, 2000)
		delete(wc_out, alloc)

		// Wait briefly for Target.targetDestroyed to arrive, then verify auto-recovery to Tab 0!
		recovered := false
		for _ in 0 ..< 40 {
			tabs_now, act_idx, lt_err := list_tabs(sess, alloc)
			if lt_err == .None && len(tabs_now) == 1 && act_idx == 0 {
				recovered = true
				tab_info_slice_destroy(tabs_now, alloc)
				break
			}
			tab_info_slice_destroy(tabs_now, alloc)
			time.sleep(50 * time.Millisecond)
		}
		testing.expect(t, recovered)
		t0_ttl, t0_err := page_title(sess, alloc)
		testing.expect_value(t, t0_err, Driver_Error.None)
		testing.expect_value(t, t0_ttl, "SOTA Main Page")
		delete(t0_ttl, alloc)

		// P2 & P1-5: Ambiguity when `iframe >> ...` matches 2 cross-origin iframes AND `frame=` matches both OOPIF + same-proc!
		amb_cnt, amb_err := locator_count(sess, `iframe >> role=button`, alloc)
		locator_count_result_destroy(&amb_cnt)
		testing.expect_value(t, amb_err, Driver_Error.Ambiguous_Locator)

		shared_frame_loc := fmt.aprintf("frame=:%d/ >> button", srv2.port, allocator = alloc)
		defer delete(shared_frame_loc, alloc)
		amb_f_cnt, amb_f_err := locator_count(sess, shared_frame_loc, alloc)
		locator_count_result_destroy(&amb_f_cnt)
		testing.expect_value(t, amb_f_err, Driver_Error.Ambiguous_Locator)

		// P0-3: Same-process cross-origin iframe `#xframe` covered by parent overlay MUST return `.Obscured`
		// even when addressed via `frame=/widget >> #xo-input`!
		cov_on, _ := eval_string(sess, `document.getElementById("xframe-cover").classList.add("on"); "ok"`, alloc)
		delete(cov_on, alloc)
		testing.expect_value(t, click(sess, `frame=/widget >> #xo-input`, 300), Driver_Error.Obscured)
		cov_off, _ := eval_string(sess, `document.getElementById("xframe-cover").classList.remove("on"); "ok"`, alloc)
		delete(cov_off, alloc)

		// P2: Hidden parent `<iframe>` (`display:none`) MUST cause `read_element_state` to report `visible == false`!
		hide_out, _ := eval_string(sess, `document.getElementById("xframe").style.display = "none"; "ok"`, alloc)
		delete(hide_out, alloc)
		hid_st, hid_err := read_element_state(sess, `frame=/widget >> #xo-status`, "", alloc)
		testing.expect_value(t, hid_err, Driver_Error.None)
		testing.expect(t, !hid_st.visible)
		element_state_destroy(&hid_st)
		show_out, _ := eval_string(sess, `document.getElementById("xframe").style.display = ""; "ok"`, alloc)
		delete(show_out, alloc)

		// P0-4: OOPIF navigation MUST invalidate OOPIF `@eN` ref with `.Stale_Ref` (X9456) even when main page did NOT navigate!
		snap, sn_err := snapshot(sess, Snapshot_Options{interactive_only = true}, alloc)
		testing.expect_value(t, sn_err, Driver_Error.None)
		delete(snap, alloc)
		oo_ref := ""
		oo_owner_sid := ""
		for k, v in sess.ref_table {
			if v.role == "button" && v.name == "OOPIF Action" {
				oo_ref, _ = strings.clone(k, alloc)
				oo_owner_sid, _ = strings.clone(v.owner_session_id, alloc)
				break
			}
		}
		defer delete(oo_ref, alloc)
		defer delete(oo_owner_sid, alloc)
		testing.expect(t, len(oo_ref) > 0 && len(oo_owner_sid) > 0 && oo_owner_sid != sess.session_id)

		before_oo_seq := cdp.session_nav_seq(sess.cdp, oo_owner_sid)
		nav_js := fmt.aprintf(
			`document.getElementById("oopif-frame").src = "http://localhost:%d/oopif?v=2"; "ok"`,
			srv2.port,
			allocator = alloc,
		)
		defer delete(nav_js, alloc)
		nv_out, _ := eval_string(sess, nav_js, alloc)
		delete(nv_out, alloc)

		for _ in 0 ..< 60 {
			if cdp.session_nav_seq(sess.cdp, oo_owner_sid) != before_oo_seq {
				break
			}
			time.sleep(50 * time.Millisecond)
		}
		testing.expect(t, cdp.session_nav_seq(sess.cdp, oo_owner_sid) != before_oo_seq)
		testing.expect_value(t, click(sess, oo_ref, 1000), Driver_Error.Stale_Ref)
		st_cnt, st_cerr := locator_count(sess, oo_ref, alloc)
		locator_count_result_destroy(&st_cnt)
		testing.expect_value(t, st_cerr, Driver_Error.Stale_Ref)
	}

	browser_close(br)
	testing.expect(t, !bproc.is_pid_alive(chrome_pid))
	testing.expect(t, !bproc.has_live_process_in_pgid(chrome_pgid, alloc))
}

@(test)
test_locator_label_quoting_parity :: proc(t: ^testing.T) {
	alloc := context.allocator

	cases := [?]struct{
		raw:   string,
		val:   string,
		exact: bool,
	}{
		{`label=Task priority`, "Task priority", false},
		{`label="Task priority"`, "Task priority", false},
		{`label='Task priority'`, "Task priority", false},
		{`label==Task priority`, "Task priority", true},
		{`label=="Task priority"`, "Task priority", true},
		{`label=='Task priority'`, "Task priority", true},
		{`label=User's Email`, "User's Email", false},
	}

	for tc in cases {
		loc, err := parse_locator(tc.raw, alloc)
		testing.expectf(t, err == .None, "parse_locator(%q) failed: %v", tc.raw, err)
		testing.expect_value(t, len(loc.segments), 1)
		if len(loc.segments) == 1 {
			testing.expect_value(t, loc.segments[0].kind, Locator_Seg_Kind.Label)
			testing.expect_value(t, loc.segments[0].value, tc.val)
			testing.expect_value(t, loc.segments[0].exact, tc.exact)
		}
		locator_destroy(&loc)
	}
}

@(test)
test_live_label_aria_and_crisp_x9454_x9459_diagnostics :: proc(t: ^testing.T) {
	alloc := context.allocator
	disc, derr := bproc.discover_browser({}, alloc)
	defer bproc.discover_result_destroy(&disc)
	if derr != .None {
		log.info("Skipping live Chrome label/aria & X9454/X9459 test: no Chrome/Chromium found")
		return
	}

	br, detail, berr := browser_launch(
		bproc.Chrome_Options{browser_path = disc.path, sandbox = .Auto},
		alloc,
	)
	delete(detail, alloc)
	testing.expect(t, berr == .None && br != nil)
	if berr != .None || br == nil {
		return
	}
	defer browser_close(br)

	sess, serr := session_create(
		br.cdp,
		Session_Options{viewport_width = 1024, viewport_height = 720, default_timeout_ms = 4000},
		alloc,
	)
	testing.expect_value(t, serr, Driver_Error.None)
	defer session_close(sess)

	// Serve rich label/aria-label/aria-labelledby + Shadow DOM + disabled/hidden/readonly controls via data URL.
	page_html := `data:text/html;charset=utf-8,` +
		`<!doctype html><html><body>` +
		`<label for="email-in">Email Address</label><input id="email-in" type="text" />` +
		`<input type="hidden" aria-label="Task priority" value="hidden-decoy" />` +
		`<div aria-label="Task priority"><select id="prio" aria-label="Task priority"><option value="low">Low</option><option value="high">High</option></select></div>` +
		`<input id="title-in" type="text" aria-label="Task title" />` +
		`<span id="lbl-part1">Owner</span><span id="lbl-part2">Name</span>` +
		`<input id="owner-in" type="text" aria-labelledby="lbl-part1 lbl-part2" />` +
		`<div id="custom-combo" role="combobox" aria-label="Status Filter" tabindex="0">Open</div>` +
		`<div id="rich-ed" contenteditable="true" aria-label="Notes Editor"><span>seed</span></div>` +
		`<label>Wrap Select <select id="wrap-sel"><option value="a">Alpha</option><option value="b">Beta</option></select></label>` +
		`<button id="dis-btn" type="button" disabled>Save Draft</button>` +
		`<button id="hid-btn" type="button" style="display:none">Hidden Action</button>` +
		`<input id="ro-in" type="text" readonly value="locked" />` +
		`<div id="sh-host"></div>` +
		`<script>` +
		`const sr = document.getElementById("sh-host").attachShadow({mode:"open"});` +
		`sr.innerHTML = '<span id="sh-lbl">Shadow Secret</span><input id="sh-in" type="text" aria-labelledby="sh-lbl" />';` +
		`</script></body></html>`

	testing.expect_value(t, goto(sess, page_html, .Load), Driver_Error.None)

	// 1. Existing <label for="..."> still works cleanly.
	testing.expect_value(t, fill(sess, `label=Email Address`, "dev@mimir.io"), Driver_Error.None)
	es_email, e_em := read_element_state(sess, "#email-in", "", alloc)
	testing.expect_value(t, e_em, Driver_Error.None)
	testing.expect_value(t, es_email.value, "dev@mimir.io")
	element_state_destroy(&es_email)

	// 2. <select aria-label="Task priority"> matches unquoted, quoted, and exact `label==`
	//    (excluding decoy <input type="hidden"> and wrapper <div aria-label="...">!).
	testing.expect_value(t, select_option(sess, `label=Task priority`, "high"), Driver_Error.None)
	es_prio, e_pr := read_element_state(sess, "#prio", "", alloc)
	testing.expect_value(t, e_pr, Driver_Error.None)
	testing.expect_value(t, es_prio.value, "high")
	element_state_destroy(&es_prio)

	testing.expect_value(t, select_option(sess, `label="Task priority"`, "low"), Driver_Error.None)
	testing.expect_value(t, select_option(sess, `label==Task priority`, "high"), Driver_Error.None)
	testing.expect_value(t, select_option(sess, `label=priority`, "low"), Driver_Error.None)
	// Exact mismatch must fail with X9454.
	testing.expect_value(t, select_option(sess, `label==priority`, "high", 200), Driver_Error.Element_Not_Found)

	// 3. <input aria-label="Task title"> matches `label=Task title`.
	testing.expect_value(t, fill(sess, `label=Task title`, "Ship P3"), Driver_Error.None)
	es_title, e_ti := read_element_state(sess, "#title-in", "", alloc)
	testing.expect_value(t, e_ti, Driver_Error.None)
	testing.expect_value(t, es_title.value, "Ship P3")
	element_state_destroy(&es_title)

	// 4. <input aria-labelledby="lbl-part1 lbl-part2"> matches multi-ID resolved label!
	testing.expect_value(t, fill(sess, `label=Owner Name`, "Alice"), Driver_Error.None)
	es_owner, e_ow := read_element_state(sess, "#owner-in", "", alloc)
	testing.expect_value(t, e_ow, Driver_Error.None)
	testing.expect_value(t, es_owner.value, "Alice")
	element_state_destroy(&es_owner)

	// 5. Open Shadow DOM <input aria-labelledby="sh-lbl"> resolves IDs inside ShadowRoot!
	testing.expect_value(t, fill(sess, `label=Shadow Secret`, "sh-ok"), Driver_Error.None)
	sh_val, e_sh := eval_string(sess, `document.getElementById("sh-host").shadowRoot.getElementById("sh-in").value`, alloc)
	testing.expect_value(t, e_sh, Driver_Error.None)
	testing.expect_value(t, sh_val, "sh-ok")
	delete(sh_val, alloc)

	// 6. ARIA role control ([role="combobox"]) and [contenteditable="true"] (excluding child <span>!) match count == 1.
	c_combo, e_cb := locator_count(sess, `label=Status Filter`, alloc)
	testing.expect_value(t, e_cb, Driver_Error.None)
	testing.expect_value(t, c_combo.count, 1)
	locator_count_result_destroy(&c_combo)

	c_ed, e_ed := locator_count(sess, `label=Notes Editor`, alloc)
	testing.expect_value(t, e_ed, Driver_Error.None)
	testing.expect_value(t, c_ed.count, 1)
	locator_count_result_destroy(&c_ed)

	// 7. Wrapping <label> still excludes <select> <option> text!
	c_opt, e_opt := locator_count(sess, `label=Alpha`, alloc)
	testing.expect_value(t, e_opt, Driver_Error.None)
	testing.expect_value(t, c_opt.count, 0)
	locator_count_result_destroy(&c_opt)
	testing.expect_value(t, select_option(sess, `label=Wrap Select`, "b"), Driver_Error.None)

	// 8. Crisp X9454 (Not Found) diagnostic message with selector and timeout!
	nf_err := click(sess, `label=Does Not Exist`, 200)
	testing.expect_value(t, nf_err, Driver_Error.Element_Not_Found)
	testing.expectf(
		t,
		strings.contains(sess.last_error_detail, `element not found: selector="label=Does Not Exist"`) &&
		strings.contains(sess.last_error_detail, "(timeout=200ms)"),
		"expected crisp X9454 message, got: %q",
		sess.last_error_detail,
	)

	// 9. Crisp X9459 (Disabled) diagnostic message!
	dis_err := click(sess, "#dis-btn", 200)
	testing.expect_value(t, dis_err, Driver_Error.Not_Enabled)
	testing.expectf(
		t,
		strings.contains(sess.last_error_detail, `element "#dis-btn" is disabled`) &&
		strings.contains(sess.last_error_detail, "(timeout=200ms)"),
		"expected crisp X9459 message, got: %q",
		sess.last_error_detail,
	)

	// 10. Crisp X9458 (Not Visible) & X9460 (Not Editable) diagnostic messages!
	vis_err := click(sess, "#hid-btn", 200)
	testing.expect_value(t, vis_err, Driver_Error.Not_Visible)
	testing.expectf(
		t,
		strings.contains(sess.last_error_detail, `element "#hid-btn" is not visible`),
		"expected crisp X9458 message, got: %q",
		sess.last_error_detail,
	)

	ed_err := fill(sess, "#ro-in", "nope", 200)
	testing.expect_value(t, ed_err, Driver_Error.Not_Editable)
	testing.expectf(
		t,
		strings.contains(sess.last_error_detail, `element "#ro-in" is not editable`),
		"expected crisp X9460 message, got: %q",
		sess.last_error_detail,
	)
}

@(private = "file")
OOPIF_NetIdle_HTTP :: struct {
	listener:   net.TCP_Socket,
	port:       int,
	oopif_port: int,
	stop:       bool,
}

@(private = "file")
oopif_netidle_http_proc :: proc(t: ^thread.Thread) {
	srv := (^OOPIF_NetIdle_HTTP)(t.data)
	for !sync.atomic_load_explicit(&srv.stop, .Acquire) {
		sock, _, err := net.accept_tcp(srv.listener)
		if err != nil {
			break
		}
		_ = net.set_option(sock, .Receive_Timeout, 150 * time.Millisecond)
		_ = net.set_option(sock, .Send_Timeout, 1 * time.Second)
		buf: [1024]u8
		n, rerr := net.recv_tcp(sock, buf[:])
		if rerr == nil && n > 0 {
			req := string(buf[:n])
			body := ""
			owns := false
			ctype := "text/html; charset=utf-8"
			if strings.has_prefix(req, "GET /oopif") {
				body = `<!doctype html><html><body><div id="oo-body">OOPIF Ready</div></body></html>`
			} else if strings.has_prefix(req, "GET /slow-api") {
				time.sleep(250 * time.Millisecond)
				body = `{"done":true}`
				ctype = "application/json"
			} else if strings.has_prefix(req, "GET /with-slow-fetch") {
				body = fmt.aprintf(
					`<!doctype html><html><body><div id="main">Main</div><iframe id="f" src="http://localhost:%d/oopif"></iframe><script>window.__slowDone=false; fetch('/slow-api').then(function(){{ window.__slowDone=true; }});</script></body></html>`,
					srv.oopif_port,
					allocator = context.allocator,
				)
				owns = true
			} else if strings.has_prefix(req, "GET /popup-oopif") {
				body = fmt.aprintf(
					`<!doctype html><html><body><iframe id="pf" src="http://localhost:%d/oopif"></iframe></body></html>`,
					srv.oopif_port,
					allocator = context.allocator,
				)
				owns = true
			} else {
				body = fmt.aprintf(
					`<!doctype html><html><body><div id="main">Host</div><iframe id="f" src="http://localhost:%d/oopif"></iframe><a id="open-pop" href="/popup-oopif" target="_blank">Popup</a></body></html>`,
					srv.oopif_port,
					allocator = context.allocator,
				)
				owns = true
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
			if owns {
				delete(body, context.allocator)
			}
		}
		net.close(sock)
	}
}

@(test)
test_live_chrome_oopif_networkidle_and_session_hardening :: proc(t: ^testing.T) {
	alloc := context.allocator

	disc, derr := bproc.discover_browser({}, alloc)
	defer bproc.discover_result_destroy(&disc)
	if derr != .None {
		return
	}

	sock2, lerr2 := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	testing.expect(t, lerr2 == nil)
	ep2, _ := net.bound_endpoint(sock2)
	srv2 := OOPIF_NetIdle_HTTP{listener = sock2, port = ep2.port}
	th2 := thread.create(oopif_netidle_http_proc)
	th2.data = &srv2
	thread.start(th2)
	defer {
		sync.atomic_store_explicit(&srv2.stop, true, .Release)
		_ = net.shutdown(sock2, .Both)
		if ws, werr := net.dial_tcp_from_endpoint(net.Endpoint{address = net.IP4_Loopback, port = srv2.port}); werr == nil {
			net.close(ws)
		}
		net.close(sock2)
		thread.join(th2)
		thread.destroy(th2)
	}

	sock1, lerr1 := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	testing.expect(t, lerr1 == nil)
	ep1, _ := net.bound_endpoint(sock1)
	srv1 := OOPIF_NetIdle_HTTP{listener = sock1, port = ep1.port, oopif_port = ep2.port}
	th1 := thread.create(oopif_netidle_http_proc)
	th1.data = &srv1
	thread.start(th1)
	defer {
		sync.atomic_store_explicit(&srv1.stop, true, .Release)
		_ = net.shutdown(sock1, .Both)
		if ws, werr := net.dial_tcp_from_endpoint(net.Endpoint{address = net.IP4_Loopback, port = srv1.port}); werr == nil {
			net.close(ws)
		}
		net.close(sock1)
		thread.join(th1)
		thread.destroy(th1)
	}

	br, detail, berr := browser_launch(
		bproc.Chrome_Options{browser_path = disc.path, sandbox = .Auto, startup_timeout_ms = 15_000},
		alloc,
	)
	delete(detail, alloc)
	testing.expect_value(t, berr, Driver_Error.None)
	if berr != .None {
		return
	}
	defer browser_close(br)

	// 1. RT-3 P2-14: `session_create` confines `opts.cache_dir` to `workspace_root` (rejecting traversal/escape!).
	tmp_ws, tmp_err := os.make_directory_temp("", "mimir-sess-cache-confine-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_ws)
		delete(tmp_ws, alloc)
	}
	{
		bad_s1, bad_e1 := session_create(br.cdp, Session_Options{workspace_root = tmp_ws, cache_dir = "../../outside"}, alloc)
		testing.expect_value(t, bad_e1, Driver_Error.Path_Escape)
		testing.expect(t, bad_s1 == nil)

		bad_s2, bad_e2 := session_create(br.cdp, Session_Options{workspace_root = tmp_ws, cache_dir = "/etc"}, alloc)
		testing.expect_value(t, bad_e2, Driver_Error.Path_Escape)
		testing.expect(t, bad_s2 == nil)
	}

	sess, serr := session_create(br.cdp, Session_Options{workspace_root = tmp_ws, cache_dir = ".custom-cache"}, alloc)
	testing.expect_value(t, serr, Driver_Error.None)
	if serr != .None {
		return
	}
	defer session_close(sess)
	testing.expect(t, strings.contains(sess.downloads_dir, "/.custom-cache/e2e/downloads"))

	// 2. QA #6: `goto(..., .Load)` + `wait_for_network_idle` on page with cross-site OOPIF `<iframe>` MUST NOT hang!
	base_url := fmt.aprintf("http://127.0.0.1:%d/", srv1.port, allocator = alloc)
	defer delete(base_url, alloc)
	testing.expect_value(t, goto(sess, base_url, .Load, 10_000), Driver_Error.None)
	testing.expect_value(t, wait_for_network_idle(sess, 300, 4000), Driver_Error.None)

	// 3. Re-navigating the OOPIF followed by `wait_for_network_idle` MUST also pass cleanly!
	{
		renav_js := fmt.aprintf(`document.getElementById("f").src = "http://localhost:%d/oopif?v=2"; "ok"`, srv2.port, allocator = alloc)
		defer delete(renav_js, alloc)
		out_s, eerr := eval_string(sess, renav_js, alloc)
		delete(out_s, alloc)
		testing.expect_value(t, eerr, Driver_Error.None)
		testing.expect_value(t, wait_for_network_idle(sess, 300, 4000), Driver_Error.None)
	}

	// 4. `goto(..., .Network_Idle)` on page with BOTH cross-site OOPIF AND slow 250ms `fetch('/slow-api')`
	//    MUST wait for `/slow-api` to finish (zero regression!) AND return `.None` without hanging!
	{
		slow_url := fmt.aprintf("http://127.0.0.1:%d/with-slow-fetch", srv1.port, allocator = alloc)
		defer delete(slow_url, alloc)
		testing.expect_value(t, goto(sess, slow_url, .Network_Idle, 5000), Driver_Error.None)
		done_s, derr2 := eval_string(sess, "String(window.__slowDone)", alloc)
		defer delete(done_s, alloc)
		testing.expect_value(t, derr2, Driver_Error.None)
		testing.expect_value(t, done_s, "true")
	}

	// 5. RT-3 P2-14: `ensure_child_dom_enabled` caches child session ID AND `close_tab` prunes BOTH
	//    `enabled_css_sessions` and `enabled_child_dom_sessions` for the closed tab + its OOPIF children!
	{
		testing.expect_value(t, goto(sess, base_url, .Load, 10_000), Driver_Error.None)
		testing.expect_value(t, click(sess, "#open-pop", 5000), Driver_Error.None)
		pop_tab, pop_err := wait_popup(sess, 5000, alloc)
		defer tab_info_destroy(&pop_tab, alloc)
		testing.expect_value(t, pop_err, Driver_Error.None)
		pop_sid, _ := strings.clone(sess.session_id, alloc)
		defer delete(pop_sid, alloc)

		// Inspect OOPIF element inside popup tab so BOTH `enabled_css_sessions` and `enabled_child_dom_sessions` populate!
		pop_insp_ok := false
		for _ in 0 ..< 40 {
			ir, ierr := inspect_element(sess, `iframe#pf >> #oo-body`, Inspect_Options{matched = true}, alloc)
			if ierr == .None {
				inspect_result_destroy(&ir)
				pop_insp_ok = true
				break
			}
			inspect_result_destroy(&ir)
			time.sleep(50 * time.Millisecond)
		}
		testing.expect(t, pop_insp_ok)
		testing.expect_value(t, ensure_css_enabled(sess, pop_sid), Driver_Error.None)
		testing.expect(t, len(sess.enabled_child_dom_sessions) >= 1, "ensure_child_dom_enabled must record enabled child session ID")
		testing.expect(t, len(sess.enabled_css_sessions) >= 2)

		children := cdp.child_frames_for_parent(sess.cdp, pop_sid, alloc)
		defer cdp.child_frame_sessions_destroy(children, alloc)
		testing.expect(t, len(children) >= 1)
		child_sid := children[0].session_id

		// Close popup tab -> both popup session AND its OOPIF child session MUST be pruned from caches!
		testing.expect_value(t, close_tab(sess), Driver_Error.None)
		_, still_css_tab := sess.enabled_css_sessions[pop_sid]
		_, still_css_child := sess.enabled_css_sessions[child_sid]
		_, still_dom_child := sess.enabled_child_dom_sessions[child_sid]
		testing.expect(t, !still_css_tab, "closed tab session must be pruned from enabled_css_sessions")
		testing.expect(t, !still_css_child, "closed tab OOPIF child must be pruned from enabled_css_sessions")
		testing.expect(t, !still_dom_child, "closed tab OOPIF child must be pruned from enabled_child_dom_sessions")
	}
}


@(test)
test_mock_passthrough_and_fetch_fallback_hook_unit :: proc(t: ^testing.T) {
	alloc := context.allocator

	rule := Mock_Rule{
		url_pattern = "*/api/items",
		method      = "GET",
		delay_ms    = 250,
		times       = 1,
		passthrough = true,
	}
	testing.expect(t, mock_match_rule(&rule, "http://127.0.0.1:8080/api/items", "GET"))
	testing.expect(t, !mock_match_rule(&rule, "http://127.0.0.1:8080/api/items", "POST"))

	// Verify set_fetch_fallback_hook stores and clears safely without nil deref.
	s := Session{allocator = alloc}
	dummy_cb :: proc(client: ^cdp.Client, ev: ^cdp.Fetch_Paused_Event, user_data: rawptr) {}
	marker := 42
	set_fetch_fallback_hook(&s, dummy_cb, &marker)
	testing.expect(t, s.fetch_fallback_hook != nil)
	testing.expect_value(t, s.fetch_fallback_data, rawptr(&marker))
	set_fetch_fallback_hook(&s, nil, nil)
	testing.expect(t, s.fetch_fallback_hook == nil)
	testing.expect(t, s.fetch_fallback_data == nil)
}

@(test)
test_drag_by_offset_validation_unit :: proc(t: ^testing.T) {
	alloc := context.allocator

	b_def, ok_def := parse_drag_button("")
	testing.expect(t, ok_def && b_def == .Left)
	b_l, ok_l := parse_drag_button("left")
	testing.expect(t, ok_l && b_l == .Left)
	b_r, ok_r := parse_drag_button("right")
	testing.expect(t, ok_r && b_r == .Right)
	b_m, ok_m := parse_drag_button("middle")
	testing.expect(t, ok_m && b_m == .Middle)
	_, ok_bad := parse_drag_button("back")
	testing.expect(t, !ok_bad)

	testing.expect_value(t, drag_by_offset(nil, "canvas", 50, 0), Driver_Error.Invalid_Argument)

	s := Session{allocator = alloc}
	defer delete(s.last_error_detail, alloc)

	testing.expect_value(t, drag_by_offset(&s, "", 50, 0), Driver_Error.Invalid_Argument)
	testing.expect_value(t, drag_by_offset(&s, "canvas", 0, 0), Driver_Error.Invalid_Argument)
	testing.expect_value(t, drag_by_offset(&s, "canvas", math.nan_f64(), 10), Driver_Error.Invalid_Argument)
	testing.expect_value(t, drag_by_offset(&s, "canvas", 10, math.inf_f64(1)), Driver_Error.Invalid_Argument)
	testing.expect_value(t, drag_by_offset(&s, "canvas", 150_000, 0), Driver_Error.Invalid_Argument)
	testing.expect_value(t, drag_by_offset(&s, "canvas", 50, 0, 0, Drag_Options{steps = -1}), Driver_Error.Invalid_Argument)
	testing.expect_value(t, drag_by_offset(&s, "canvas", 50, 0, 0, Drag_Options{steps = MAX_DRAG_STEPS + 1}), Driver_Error.Invalid_Argument)
	testing.expect_value(t, drag_and_drop(&s, "#a", "#b", 0, Drag_Options{steps = -1}), Driver_Error.Invalid_Argument)
}

@(private = "file")
REL_DRAG_HTML :: `<!doctype html>
<html>
<head><meta charset="utf-8"><style>
body { margin: 20px; }
#c3d { width: 500px; height: 320px; border: 1px solid #333; display: block; }
</style></head>
<body>
<canvas id="c3d" width="500" height="320"></canvas>
<script>
window.__drags = [];
let cur = null;
const el = document.getElementById("c3d");
el.addEventListener("contextmenu", e => e.preventDefault());
el.addEventListener("pointerdown", e => {
  el.setPointerCapture(e.pointerId);
  cur = { button: e.button, downButtons: e.buttons, sx: e.clientX, sy: e.clientY, lx: e.clientX, ly: e.clientY, moves: 0, moveButtons: 0, tdx: 0, tdy: 0, up: false, upButtons: -1 };
});
el.addEventListener("pointermove", e => {
  if (!cur) return;
  cur.moves += 1;
  cur.moveButtons = e.buttons;
  cur.tdx += e.clientX - cur.lx;
  cur.tdy += e.clientY - cur.ly;
  cur.lx = e.clientX;
  cur.ly = e.clientY;
});
el.addEventListener("pointerup", e => {
  if (!cur) return;
  cur.up = true;
  cur.upButtons = e.buttons;
  cur.edx = e.clientX - cur.sx;
  cur.edy = e.clientY - cur.sy;
  window.__drags.push(cur);
  cur = null;
});
</script>
</body>
</html>`

@(private = "file")
Rel_Drag_Server :: struct {
	listener: net.TCP_Socket,
	port:     int,
	stop:     bool,
}

@(private = "file")
rel_drag_http_proc :: proc(th: ^thread.Thread) {
	srv := (^Rel_Drag_Server)(th.data)
	for !sync.atomic_load_explicit(&srv.stop, .Acquire) {
		sock, _, err := net.accept_tcp(srv.listener)
		if err != nil {
			break
		}
		_ = net.set_option(sock, .Receive_Timeout, 150 * time.Millisecond)
		_ = net.set_option(sock, .Send_Timeout, 1 * time.Second)
		buf: [512]u8
		_, _ = net.recv_tcp(sock, buf[:])
		hdr := fmt.aprintf(
			"HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: %d\r\nConnection: close\r\n\r\n",
			len(REL_DRAG_HTML),
			allocator = context.allocator,
		)
		_, _ = net.send_tcp(sock, transmute([]u8)hdr)
		_, _ = net.send_tcp(sock, transmute([]u8)string(REL_DRAG_HTML))
		delete(hdr, context.allocator)
		net.close(sock)
	}
}

@(test)
test_live_chrome_drag_by_offset :: proc(t: ^testing.T) {
	alloc := context.allocator
	disc, derr := bproc.discover_browser({}, alloc)
	defer bproc.discover_result_destroy(&disc)
	if derr != .None {
		log.info("Skipping live Chrome drag_by_offset test: no local Chrome/Chromium detected")
		return
	}

	listener, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	testing.expect(t, lerr == nil)
	if lerr != nil {
		return
	}
	ep, _ := net.bound_endpoint(listener)

	srv := Rel_Drag_Server{listener = listener, port = ep.port}
	th := thread.create(rel_drag_http_proc)
	th.data = &srv
	thread.start(th)
	defer {
		sync.atomic_store_explicit(&srv.stop, true, .Release)
		_ = net.shutdown(listener, .Both)
		if ws, werr := net.dial_tcp_from_endpoint(net.Endpoint{address = net.IP4_Loopback, port = srv.port}); werr == nil {
			net.close(ws)
		}
		net.close(listener)
		thread.join(th)
		thread.destroy(th)
	}

	br, detail, berr := browser_launch(
		bproc.Chrome_Options{
			browser_path       = disc.path,
			sandbox            = .Auto,
			startup_timeout_ms = 15_000,
		},
		alloc,
	)
	delete(detail, alloc)
	testing.expect_value(t, berr, Driver_Error.None)
	if berr != .None {
		return
	}
	defer browser_close(br)

	sess, serr := session_create(
		br.cdp,
		Session_Options{
			viewport_width     = 900,
			viewport_height    = 600,
			default_timeout_ms = 10_000,
		},
		alloc,
	)
	testing.expect_value(t, serr, Driver_Error.None)
	if serr != .None {
		return
	}
	defer session_close(sess)

	url := fmt.aprintf("http://127.0.0.1:%d/", srv.port, allocator = alloc)
	defer delete(url, alloc)
	testing.expect_value(t, goto(sess, url, .Load), Driver_Error.None)

	// 1. Left-button relative drag (dx=120, dy=-40, steps=10).
	testing.expect_value(t, drag_by_offset(sess, "#c3d", 120, -40, 5000, Drag_Options{button = .Left, steps = 10}), Driver_Error.None)
	s0, e0 := eval_string(sess, `(() => { const d = window.__drags[0]; return String(!!d && d.button === 0 && d.downButtons === 1 && d.moveButtons === 1 && d.moves === 10 && Math.round(d.tdx) === 120 && Math.round(d.tdy) === -40 && Math.round(d.edx) === 120 && Math.round(d.edy) === -40 && d.up === true && d.upButtons === 0); })()`, alloc)
	defer delete(s0, alloc)
	testing.expect_value(t, e0, Driver_Error.None)
	testing.expect_value(t, s0, "true")

	// 2. Right-button relative drag (dx=-80, dy=50, steps=8).
	testing.expect_value(t, drag_by_offset(sess, "#c3d", -80, 50, 5000, Drag_Options{button = .Right, steps = 8}), Driver_Error.None)
	s1, e1 := eval_string(sess, `(() => { const d = window.__drags[1]; return String(!!d && d.button === 2 && d.downButtons === 2 && d.moveButtons === 2 && d.moves === 8 && Math.round(d.tdx) === -80 && Math.round(d.tdy) === 50 && d.up === true && d.upButtons === 0); })()`, alloc)
	defer delete(s1, alloc)
	testing.expect_value(t, e1, Driver_Error.None)
	testing.expect_value(t, s1, "true")

	// 3. Middle-button single-axis drag (dx=0, dy=60, steps=6).
	testing.expect_value(t, drag_by_offset(sess, "#c3d", 0, 60, 5000, Drag_Options{button = .Middle, steps = 6}), Driver_Error.None)
	s2, e2 := eval_string(sess, `(() => { const d = window.__drags[2]; return String(!!d && d.button === 1 && d.downButtons === 4 && d.moveButtons === 4 && d.moves === 6 && Math.round(d.tdx) === 0 && Math.round(d.tdy) === 60 && d.up === true && d.upButtons === 0); })()`, alloc)
	defer delete(s2, alloc)
	testing.expect_value(t, e2, Driver_Error.None)
	testing.expect_value(t, s2, "true")
}

@(private = "file")
SAME_ORIGIN_IFRAME_MAIN_HTML :: `<!doctype html>
<html>
<head><meta charset="utf-8"><title>SameOriginIframeAndSPA</title>
<style>
  body { margin: 0; padding: 20px; font-family: sans-serif; }
  #widget-frame { width: 420px; height: 220px; border: 2px solid #333; padding: 8px; display: block; }
  #parent-cover { display: none; position: fixed; inset: 0; background: rgba(0,0,0,0.5); z-index: 999; }
</style>
</head>
<body>
  <nav>
    <a id="nav-canvas" href="/?view=canvas">Canvas</a>
  </nav>
  <div id="view-label">home</div>
  <iframe id="widget-frame" src="/iframe"></iframe>
  <div id="parent-cover">Parent Modal</div>
  <script>
    function syncView() {
      const q = new URLSearchParams(location.search).get("view") || "home";
      document.getElementById("view-label").textContent = q;
    }
    document.getElementById("nav-canvas").addEventListener("click", (e) => {
      e.preventDefault();
      history.pushState({ view: "canvas" }, "", "/?view=canvas");
      syncView();
    });
    window.addEventListener("popstate", syncView);
    syncView();
  </script>
</body>
</html>`

@(private = "file")
SAME_ORIGIN_IFRAME_CHILD_HTML :: `<!doctype html>
<html>
<head><meta charset="utf-8"><style>
  body { margin: 0; padding: 12px; }
  #iframe-note { width: 240px; height: 32px; font-size: 14px; }
  #iframe-btn { padding: 8px 14px; margin-top: 8px; }
  #child-cover { display: none; position: fixed; inset: 0; background: rgba(255,0,0,0.4); z-index: 999; }
</style></head>
<body>
  <input id="iframe-note" type="text" placeholder="Type inside iframe" />
  <button id="iframe-btn" type="button"><span id="iframe-btn-lbl">Nested Save</span></button>
  <div id="iframe-clicks">0</div>
  <div id="child-cover">Child Modal</div>
  <script>
    let clicks = 0;
    document.getElementById("iframe-btn").addEventListener("click", () => {
      clicks += 1;
      document.getElementById("iframe-clicks").textContent = String(clicks);
    });
  </script>
</body>
</html>`

@(private = "file")
Same_Origin_Spa_Server :: struct {
	listener: net.TCP_Socket,
	port:     int,
	stop:     bool,
}

@(private = "file")
same_origin_spa_http_proc :: proc(th: ^thread.Thread) {
	srv := (^Same_Origin_Spa_Server)(th.data)
	buf: [4096]u8
	for !sync.atomic_load_explicit(&srv.stop, .Acquire) {
		sock, _, aerr := net.accept_tcp(srv.listener)
		if aerr != nil {
			break
		}
		if sync.atomic_load_explicit(&srv.stop, .Acquire) {
			net.close(sock)
			break
		}
		n, _ := net.recv_tcp(sock, buf[:])
		req := string(buf[:n]) if n > 0 else ""
		body := SAME_ORIGIN_IFRAME_CHILD_HTML if strings.contains(req, "GET /iframe") else SAME_ORIGIN_IFRAME_MAIN_HTML
		hdr := fmt.aprintf(
			"HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: %d\r\nConnection: close\r\n\r\n",
			len(body),
			allocator = context.allocator,
		)
		_, _ = net.send_tcp(sock, transmute([]u8)hdr)
		_, _ = net.send_tcp(sock, transmute([]u8)body)
		delete(hdr, context.allocator)
		net.close(sock)
	}
}

// Regression test for Lab 6 #1 (false-positive X9461 obscured on same-origin iframe <input> &
// nested <button><span> via CSS >> piercing) AND Lab 6 #2 (SPA history.pushState back/forward hang).
@(test)
test_live_chrome_same_origin_iframe_input_and_spa_history :: proc(t: ^testing.T) {
	alloc := context.allocator
	disc, derr := bproc.discover_browser({}, alloc)
	defer bproc.discover_result_destroy(&disc)
	if derr != .None {
		log.info("Skipping live Chrome same-origin iframe & SPA history test: no local Chrome/Chromium detected")
		return
	}

	listener, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	testing.expect(t, lerr == nil)
	if lerr != nil {
		return
	}
	ep, _ := net.bound_endpoint(listener)

	srv := Same_Origin_Spa_Server{listener = listener, port = ep.port}
	th := thread.create(same_origin_spa_http_proc)
	th.data = &srv
	thread.start(th)
	defer {
		sync.atomic_store_explicit(&srv.stop, true, .Release)
		_ = net.shutdown(listener, .Both)
		if ws, werr := net.dial_tcp_from_endpoint(net.Endpoint{address = net.IP4_Loopback, port = srv.port}); werr == nil {
			net.close(ws)
		}
		net.close(listener)
		thread.join(th)
		thread.destroy(th)
	}

	br, detail, berr := browser_launch(
		bproc.Chrome_Options{
			browser_path       = disc.path,
			sandbox            = .Auto,
			startup_timeout_ms = 15_000,
			viewport_width     = 1440,
			viewport_height    = 1600,
		},
		alloc,
	)
	delete(detail, alloc)
	testing.expect_value(t, berr, Driver_Error.None)
	if berr != .None {
		return
	}
	defer browser_close(br)

	sess, serr := session_create(
		br.cdp,
		Session_Options{
			viewport_width     = 1440,
			viewport_height    = 1600,
			default_timeout_ms = 3_000,
		},
		alloc,
	)
	testing.expect_value(t, serr, Driver_Error.None)
	if serr != .None {
		return
	}
	defer session_close(sess)

	url := fmt.aprintf("http://127.0.0.1:%d/", srv.port, allocator = alloc)
	defer delete(url, alloc)
	testing.expect_value(t, goto(sess, url, .Network_Idle), Driver_Error.None)

	// 1a. Lab 6 #1: Unobscured <input> inside same-origin iframe via CSS >> piercing MUST succeed (no false X9461!).
	testing.expect_value(t, fill(sess, `iframe#widget-frame >> #iframe-note`, "NoScrollOk", 2000), Driver_Error.None)
	val, verr := eval_string(sess, `document.getElementById('widget-frame').contentDocument.getElementById('iframe-note').value`, alloc)
	defer delete(val, alloc)
	testing.expect_value(t, verr, Driver_Error.None)
	testing.expect_value(t, val, "NoScrollOk")

	// 1b. Nested <button><span> inside same-origin iframe (cross-world hit child) MUST ALSO succeed!
	testing.expect_value(t, click(sess, `iframe#widget-frame >> #iframe-btn`, 2000), Driver_Error.None)
	clk, cerr := eval_string(sess, `document.getElementById('widget-frame').contentDocument.getElementById('iframe-clicks').textContent`, alloc)
	defer delete(clk, alloc)
	testing.expect_value(t, cerr, Driver_Error.None)
	testing.expect_value(t, clk, "1")

	// 1c. Real iframe-internal overlay covering #iframe-note MUST STILL reject with .Obscured (X9461)!
	s_cov1, _ := eval_string(sess, `(() => { document.getElementById('widget-frame').contentDocument.getElementById('child-cover').style.display = 'block'; return 'ok'; })()`, alloc)
	delete(s_cov1, alloc)
	testing.expect_value(t, fill(sess, `iframe#widget-frame >> #iframe-note`, "Blocked", 250), Driver_Error.Obscured)
	s_cov1_off, _ := eval_string(sess, `(() => { document.getElementById('widget-frame').contentDocument.getElementById('child-cover').style.display = 'none'; return 'ok'; })()`, alloc)
	delete(s_cov1_off, alloc)

	// 1d. Real parent-document overlay covering iframe#widget-frame MUST STILL reject with .Obscured (X9461)!
	s_cov2, _ := eval_string(sess, `(() => { document.getElementById('parent-cover').style.display = 'block'; return 'ok'; })()`, alloc)
	delete(s_cov2, alloc)
	testing.expect_value(t, fill(sess, `iframe#widget-frame >> #iframe-note`, "Blocked2", 250), Driver_Error.Obscured)
	s_cov2_off, _ := eval_string(sess, `(() => { document.getElementById('parent-cover').style.display = 'none'; return 'ok'; })()`, alloc)
	delete(s_cov2_off, alloc)

	// 2. Lab 6 #2: SPA history.pushState + back() + forward() MUST complete immediately (not hang until 3000ms timeout!).
	testing.expect_value(t, click(sess, `#nav-canvas`, 2000), Driver_Error.None)
	u1, _ := current_url(sess, alloc)
	defer delete(u1, alloc)
	testing.expect(t, strings.contains(u1, "view=canvas"))

	t0 := time.tick_now()
	testing.expect_value(t, back(sess, 3000), Driver_Error.None)
	back_ms := time.tick_diff(t0, time.tick_now()) / time.Millisecond
	testing.expectf(t, back_ms < 1500, "SPA back() should finish promptly via navigatedWithinDocument, took %dms", back_ms)
	u2, _ := current_url(sess, alloc)
	defer delete(u2, alloc)
	testing.expect(t, !strings.contains(u2, "view=canvas"))

	t1 := time.tick_now()
	testing.expect_value(t, forward(sess, 3000), Driver_Error.None)
	fwd_ms := time.tick_diff(t1, time.tick_now()) / time.Millisecond
	testing.expectf(t, fwd_ms < 1500, "SPA forward() should finish promptly via navigatedWithinDocument, took %dms", fwd_ms)
	u3, _ := current_url(sess, alloc)
	defer delete(u3, alloc)
	testing.expect(t, strings.contains(u3, "view=canvas"))
}

// Regression test for BUG-2B-5: unquoted apostrophes inside `role=button[name=Don't]`
// must NOT enter quote mode and cause Invalid_Locator.
@(test)
test_locator_unquoted_apostrophe_inside_brackets :: proc(t: ^testing.T) {
	alloc := context.allocator

	loc1, err1 := parse_locator("role=button[name=Don't]", alloc)
	testing.expect_value(t, err1, Driver_Error.None)
	if err1 == .None {
		defer locator_destroy(&loc1)
		testing.expect_value(t, len(loc1.segments), 1)
		testing.expect_value(t, loc1.segments[0].kind, Locator_Seg_Kind.Role)
		testing.expect_value(t, loc1.segments[0].role, "button")
		testing.expect_value(t, loc1.segments[0].name, "Don't")
	}

	loc2, err2 := parse_locator("role=button[name=O'Reilly] >> first", alloc)
	testing.expect_value(t, err2, Driver_Error.None)
	if err2 == .None {
		defer locator_destroy(&loc2)
		testing.expect_value(t, len(loc2.segments), 2)
		testing.expect_value(t, loc2.segments[0].name, "O'Reilly")
		testing.expect_value(t, loc2.segments[1].kind, Locator_Seg_Kind.First)
	}

	// Quoted strings after `=` / `^=` / `~=` must still enter quote mode and protect `>>`.
	loc3, err3 := parse_locator(`a[title='foo >> bar'] >> first`, alloc)
	testing.expect_value(t, err3, Driver_Error.None)
	if err3 == .None {
		defer locator_destroy(&loc3)
		testing.expect_value(t, len(loc3.segments), 2)
		testing.expect_value(t, loc3.segments[0].value, `a[title='foo >> bar']`)
	}

	loc4, err4 := parse_locator(`role=button[name="Don't >> save"]`, alloc)
	testing.expect_value(t, err4, Driver_Error.None)
	if err4 == .None {
		defer locator_destroy(&loc4)
		testing.expect_value(t, len(loc4.segments), 1)
		testing.expect_value(t, loc4.segments[0].name, "Don't >> save")
	}

	// Unterminated quoted value immediately after `=` must still fail cleanly.
	_, err_bad := parse_locator(`role=button[name="unterminated]`, alloc)
	testing.expect_value(t, err_bad, Driver_Error.Invalid_Locator)
}

// Regression test for BUG-2A-1 & BUG-2A-3: `prune_and_format_ax_nodes` matches explicit
// `scope_backend_node_id` cleanly (including ignored wrapper nodes) and falls back to AX role/name.
@(test)
test_snapshot_scope_backend_node_id_matching :: proc(t: ^testing.T) {
	alloc := context.allocator

	root_kids := [?]string{"2", "4"}
	nav_kids := [?]string{"3"}
	main_kids := [?]string{"5"}
	nodes := [?]AX_Node{
		{node_id = "1", role = "RootWebArea", name = "App", backend_node_id = 10, child_ids = root_kids[:]},
		{node_id = "2", role = "navigation", name = "Sidebar", backend_node_id = 20, child_ids = nav_kids[:]},
		{node_id = "3", role = "link", name = "Home", backend_node_id = 21},
		{node_id = "4", role = "generic", ignored = true, backend_node_id = 30, child_ids = main_kids[:]},
		{node_id = "5", role = "button", name = "Save", backend_node_id = 31},
	}

	// 1. Scope by backend_node_id=30 (an ignored generic `<div id="main">`) emits its button child ONLY!
	txt1, refs1, ok1 := prune_and_format_ax_nodes(nodes[:], Snapshot_Options{scope = "#main"}, alloc, 0, 30)
	defer delete(txt1, alloc)
	defer snapshot_refs_destroy(refs1, alloc)
	testing.expect(t, ok1)
	testing.expect(t, strings.contains(txt1, `button "Save" @e1`))
	testing.expect(t, !strings.contains(txt1, `link "Home"`))
	testing.expect_value(t, len(refs1), 1)
	testing.expect_value(t, refs1[0].backend_node_id, i64(31))

	// 2. Scope by unmatched backend_node_id returns scope_matched=false.
	txt2, refs2, ok2 := prune_and_format_ax_nodes(nodes[:], Snapshot_Options{scope = "#missing"}, alloc, 0, 999)
	defer delete(txt2, alloc)
	defer snapshot_refs_destroy(refs2, alloc)
	testing.expect(t, !ok2)
	testing.expect_value(t, len(refs2), 0)

	// 3. Fallback AX role match when scope_backend_node_id == 0 still matches `navigation`.
	txt3, refs3, ok3 := prune_and_format_ax_nodes(nodes[:], Snapshot_Options{scope = "navigation"}, alloc, 0, 0)
	defer delete(txt3, alloc)
	defer snapshot_refs_destroy(refs3, alloc)
	testing.expect(t, ok3)
	testing.expect(t, strings.contains(txt3, `link "Home"`))
	testing.expect(t, !strings.contains(txt3, `button "Save"`))
}

// Live Chrome regression test for BUG-2A-1 (failed `snapshot --scope` preserves valid `@eN` refs)
// and BUG-2A-3 (`snapshot --scope` accepts CSS/Mimir selectors like `nav`, `#main`, `testid=sidebar`, `role=navigation`).
@(test)
test_live_chrome_snapshot_scope_selectors_and_ref_preservation :: proc(t: ^testing.T) {
	alloc := context.allocator
	disc, derr := bproc.discover_browser({}, alloc)
	defer bproc.discover_result_destroy(&disc)
	if derr != .None {
		return
	}

	br, detail, berr := browser_launch(
		bproc.Chrome_Options{
			browser_path       = disc.path,
			sandbox            = .Auto,
			startup_timeout_ms = 15_000,
		},
		alloc,
	)
	delete(detail, alloc)
	testing.expect_value(t, berr, Driver_Error.None)
	if berr != .None {
		return
	}
	defer browser_close(br)

	sess, serr := session_create(br.cdp, Session_Options{default_timeout_ms = 3_000}, alloc)
	testing.expect_value(t, serr, Driver_Error.None)
	if serr != .None {
		return
	}
	defer session_close(sess)

	html := `data:text/html,<!doctype html><html><body>` +
		`<nav data-testid="sidebar" aria-label="Primary Nav"><a href="/home">Home Link</a></nav>` +
		`<div id="main"><button id="act" onclick="this.textContent='Clicked'">Run Action</button></div>` +
		`</body></html>`
	testing.expect_value(t, goto(sess, html, .Load), Driver_Error.None)

	// 1. Capture baseline snapshot & locate the button ref.
	full_snap, ferr := snapshot(sess, {}, alloc)
	defer delete(full_snap, alloc)
	testing.expect_value(t, ferr, Driver_Error.None)
	gen_before := sess.snapshot_gen
	ref_count_before := len(sess.ref_table)
	testing.expect(t, ref_count_before >= 2)

	btn_ref := ""
	for k, r in sess.ref_table {
		if r.role == "button" && strings.contains(r.name, "Run Action") {
			btn_ref, _ = strings.clone(k, alloc)
			break
		}
	}
	defer delete(btn_ref, alloc)
	testing.expect(t, len(btn_ref) > 0)

	// 2. BUG-2A-1: Failed `snapshot --scope` MUST NOT wipe `ref_table` or bump `snapshot_gen`!
	bad_snap, bad_err := snapshot(sess, Snapshot_Options{scope = "#does-not-exist"}, alloc)
	delete(bad_snap, alloc)
	testing.expect_value(t, bad_err, Driver_Error.Element_Not_Found)
	testing.expect_value(t, sess.snapshot_gen, gen_before)
	testing.expect_value(t, len(sess.ref_table), ref_count_before)
	// Existing `@eN` ref MUST still be clickable!
	testing.expect_value(t, click(sess, btn_ref, 2000), Driver_Error.None)

	// 3. BUG-2A-3: CSS, Mimir locators (`testid=`, `role=`), and AX role scopes MUST ALL work!
	s_main, e_main := snapshot(sess, Snapshot_Options{scope = "#main"}, alloc)
	defer delete(s_main, alloc)
	testing.expect_value(t, e_main, Driver_Error.None)
	testing.expect(t, strings.contains(s_main, `button "Clicked"`))
	testing.expect(t, !strings.contains(s_main, `Home Link`))

	s_nav, e_nav := snapshot(sess, Snapshot_Options{scope = "nav"}, alloc)
	defer delete(s_nav, alloc)
	testing.expect_value(t, e_nav, Driver_Error.None)
	testing.expect(t, strings.contains(s_nav, `Home Link`))
	testing.expect(t, !strings.contains(s_nav, `Clicked`))

	s_tid, e_tid := snapshot(sess, Snapshot_Options{scope = "testid=sidebar"}, alloc)
	defer delete(s_tid, alloc)
	testing.expect_value(t, e_tid, Driver_Error.None)
	testing.expect(t, strings.contains(s_tid, `Home Link`))

	s_role, e_role := snapshot(sess, Snapshot_Options{scope = "role=navigation"}, alloc)
	defer delete(s_role, alloc)
	testing.expect_value(t, e_role, Driver_Error.None)
	testing.expect(t, strings.contains(s_role, `Home Link`))

	s_ax, e_ax := snapshot(sess, Snapshot_Options{scope = "navigation"}, alloc)
	defer delete(s_ax, alloc)
	testing.expect_value(t, e_ax, Driver_Error.None)
	testing.expect(t, strings.contains(s_ax, `Home Link`))
}
