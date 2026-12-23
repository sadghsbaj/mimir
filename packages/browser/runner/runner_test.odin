package browser_runner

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
import "mimir:arena"
import "mimir:source"
import json "../../json"
import cdp "mimir_browser:cdp"
import driver "mimir_browser:driver"
import bproc "mimir_browser:proc"

@(test)
test_dsl_toml_and_json_parsing_and_validation :: proc(t: ^testing.T) {
	toml_src := `
name = "checkout-flow"
base_url = "http://127.0.0.1:5173"
viewport = "laptop"
timeout_ms = 8000
fail_on_console_error = true
fail_on_network_error = true

[[steps]]
action = "goto"
url = "/cart"

[[steps]]
action = "mock"
url = "*/api/cart"
method = "GET"
status = 200
body_json = '{"ok":true}'

[[steps]]
action = "fill"
selector = 'label="Email"'
value = "dev@mimir.test"

[[steps]]
action = "click"
selector = 'role=button[name="Submit"]'

[[steps]]
action = "expect"
selector = 'testid=status'
assert = "text_contains"
text = "confirmed"
not = false

[[steps]]
action = "expect"
selector = '#badge'
attribute = "data-state"
value = "ready"

[[steps]]
action = "expect"
assert = "console_clean"

[[steps]]
action = "expect"
assert = "network_ok"

[[steps]]
action = "screenshot"
out = "done.png"
`
	sc, msg, err := parse_scenario_toml(toml_src, context.allocator)
	defer scenario_destroy(&sc)
	defer delete(msg, context.allocator)
	testing.expect_value(t, err, Runner_Error.None)
	testing.expect_value(t, sc.name, "checkout-flow")
	testing.expect_value(t, sc.viewport, "laptop")
	testing.expect(t, sc.fail_on_console_error)
	testing.expect(t, sc.fail_on_network_error)
	testing.expect_value(t, len(sc.steps), 9)
	testing.expect_value(t, sc.steps[0].kind, Step_Kind.Goto)
	testing.expect_value(t, sc.steps[1].kind, Step_Kind.Mock)
	testing.expect_value(t, sc.steps[4].expect_kind, Expect_Kind.Text_Contains)
	testing.expect_value(t, sc.steps[5].expect_kind, Expect_Kind.Attr)
	testing.expect_value(t, sc.steps[5].attr, "data-state")
	testing.expect_value(t, sc.steps[6].expect_kind, Expect_Kind.Console_Clean)
	testing.expect_value(t, sc.steps[7].expect_kind, Expect_Kind.Network_Ok)

	// Inline --steps JSON array form including JSON object & array `body_json` + `not` alias!
	json_inline := `[
		{"action":"goto","url":"http://127.0.0.1:3000/"},
		{"action":"mock","url":"*/api/items","body_json":{"items":[1,2]}},
		{"action":"press","key":"Control+a"},
		{"action":"upload","selector":"#file","files":["a.txt"]},
		{"action":"expect","selector":"#banner","assert":"visible","not":true},
		{"action":"eval","expr":"1+1"}
	]`
	sc2, msg2, err2 := parse_scenario_json(json_inline, context.allocator)
	defer scenario_destroy(&sc2)
	defer delete(msg2, context.allocator)
	testing.expect_value(t, err2, Runner_Error.None)
	testing.expect_value(t, len(sc2.steps), 6)
	testing.expect_value(t, sc2.steps[1].body_json, `{"items":[1,2]}`)
	testing.expect_value(t, sc2.steps[3].kind, Step_Kind.Upload)
	testing.expect_value(t, len(sc2.steps[3].files), 1)
	testing.expect(t, sc2.steps[4].negate)

	// Invalid action and missing required fields rejected cleanly with X9473.
	_, bad_msg1, bad_err1 := parse_scenario_json(`[{"action":"teleport"}]`, context.allocator)
	defer delete(bad_msg1, context.allocator)
	testing.expect_value(t, bad_err1, Runner_Error.Validation_Error)
	testing.expect(t, strings.contains(bad_msg1, DIAG_X_DSL_VALIDATION))

	_, bad_msg2, bad_err2 := parse_scenario_json(`[{"action":"click"}]`, context.allocator)
	defer delete(bad_msg2, context.allocator)
	testing.expect_value(t, bad_err2, Runner_Error.Validation_Error)

	// B-P0-12: Unknown keys rejected with X9471 (both TOML and JSON)!
	_, unk_msg1, unk_err1 := parse_scenario_json(`[{"action":"click","selector":"#a","timeout":5000}]`, context.allocator)
	defer delete(unk_msg1, context.allocator)
	testing.expect_value(t, unk_err1, Runner_Error.Validation_Error)
	testing.expect(t, strings.contains(unk_msg1, DIAG_X_DSL_UNKNOWN_KEY))

	_, unk_msg2, unk_err2 := parse_scenario_toml("unknown_root = true\n[[steps]]\naction = \"reload\"\n", context.allocator)
	defer delete(unk_msg2, context.allocator)
	testing.expect_value(t, unk_err2, Runner_Error.Validation_Error)
	testing.expect(t, strings.contains(unk_msg2, DIAG_X_DSL_UNKNOWN_KEY))

	// B-P0-12: Wrong field types rejected with X9472!
	_, typ_msg1, typ_err1 := parse_scenario_json(`[{"action":"fill","selector":"#a","value":123}]`, context.allocator)
	defer delete(typ_msg1, context.allocator)
	testing.expect_value(t, typ_err1, Runner_Error.Validation_Error)
	testing.expect(t, strings.contains(typ_msg1, DIAG_X_DSL_TYPE_MISMATCH))

	_, typ_msg2, typ_err2 := parse_scenario_toml("[[steps]]\naction = \"mock\"\nurl = \"*/a\"\nheaders = { X-Num = 42 }\n", context.allocator)
	defer delete(typ_msg2, context.allocator)
	testing.expect_value(t, typ_err2, Runner_Error.Validation_Error)
	testing.expect(t, strings.contains(typ_msg2, DIAG_X_DSL_TYPE_MISMATCH))

	// B-P1-10: Invalid wait.state & missing expect required fields rejected with X9473!
	_, ws_msg, ws_err := parse_scenario_json(`[{"action":"wait","selector":"#a","state":"bogus"}]`, context.allocator)
	defer delete(ws_msg, context.allocator)
	testing.expect_value(t, ws_err, Runner_Error.Validation_Error)

	_, exp_msg, exp_err := parse_scenario_json(`[{"action":"expect","assert":"visible"}]`, context.allocator)
	defer delete(exp_msg, context.allocator)
	testing.expect_value(t, exp_err, Runner_Error.Validation_Error)

	// B-P1-10: RFC 3986 origin/path resolution in resolve_url!
	u1 := resolve_url("http://127.0.0.1:5173/app/page", "/login", context.allocator)
	defer delete(u1, context.allocator)
	testing.expect_value(t, u1, "http://127.0.0.1:5173/login")

	u2 := resolve_url("http://127.0.0.1:5173/app/page", "sub", context.allocator)
	defer delete(u2, context.allocator)
	testing.expect_value(t, u2, "http://127.0.0.1:5173/app/sub")

	u3 := resolve_url("http://127.0.0.1:5173", "login", context.allocator)
	defer delete(u3, context.allocator)
	testing.expect_value(t, u3, "http://127.0.0.1:5173/login")

	// SOTA DSL actions: cookies, storage, drag, wait_download, multi-tab/popup (TOML & JSON).
	sota_toml := `
name = "sota-dsl-check"

[[steps]]
action = "set_cookie"
name = "sid"
value = "tok123"
url = "http://127.0.0.1:5173/"
path = "/admin"
http_only = true
secure = false
same_site = "Lax"
expires = 1893456000

[[steps]]
action = "get_cookies"

[[steps]]
action = "clear_cookies"

[[steps]]
action = "set_storage"
kind = "local"
key = "theme"
value = "dark"

[[steps]]
action = "remove_storage"
kind = "session"
key = "draft"

[[steps]]
action = "clear_storage"
kind = "all"

[[steps]]
action = "drag"
selector = "#card-1"
target = "#col-done"

[[steps]]
action = "wait_download"
filename_contains = ".csv"
min_bytes = 10
timeout_ms = 5000

[[steps]]
action = "wait_popup"
timeout_ms = 4000

[[steps]]
action = "switch_tab"
index = 0

[[steps]]
action = "switch_tab"
url_contains = "/popup"
title_contains = "Popup"

[[steps]]
action = "switch_tab"
latest = true

[[steps]]
action = "tabs"

[[steps]]
action = "close_tab"
`
	sc_sota, msg_sota, err_sota := parse_scenario_toml(sota_toml, context.allocator)
	defer scenario_destroy(&sc_sota)
	defer delete(msg_sota, context.allocator)
	testing.expect_value(t, err_sota, Runner_Error.None)
	testing.expect_value(t, len(sc_sota.steps), 14)
	testing.expect_value(t, sc_sota.steps[0].kind, Step_Kind.Set_Cookie)
	testing.expect_value(t, sc_sota.steps[0].cookie_path, "/admin")
	testing.expect(t, sc_sota.steps[0].http_only)
	testing.expect_value(t, sc_sota.steps[0].same_site, "Lax")
	testing.expect(t, sc_sota.steps[0].has_expires)
	testing.expect_value(t, sc_sota.steps[3].kind, Step_Kind.Set_Storage)
	testing.expect_value(t, sc_sota.steps[3].storage_kind, "local")
	testing.expect_value(t, sc_sota.steps[4].kind, Step_Kind.Remove_Storage)
	testing.expect_value(t, sc_sota.steps[5].kind, Step_Kind.Clear_Storage)
	testing.expect_value(t, sc_sota.steps[6].kind, Step_Kind.Drag)
	testing.expect_value(t, sc_sota.steps[6].selector, "#card-1")
	testing.expect_value(t, sc_sota.steps[6].target, "#col-done")
	testing.expect_value(t, sc_sota.steps[7].kind, Step_Kind.Wait_Download)
	testing.expect_value(t, sc_sota.steps[7].filename_contains, ".csv")
	testing.expect_value(t, sc_sota.steps[7].min_bytes, 10)
	testing.expect_value(t, sc_sota.steps[8].kind, Step_Kind.Wait_Popup)
	testing.expect_value(t, sc_sota.steps[9].kind, Step_Kind.Switch_Tab)
	testing.expect(t, sc_sota.steps[9].has_tab_index && sc_sota.steps[9].tab_index == 0)
	testing.expect(t, sc_sota.steps[11].latest)
	testing.expect_value(t, sc_sota.steps[12].kind, Step_Kind.Tabs)
	testing.expect_value(t, sc_sota.steps[13].kind, Step_Kind.Close_Tab)

	// JSON camelCase cookie aliases (`httpOnly`, `sameSite`) + key-order independence (`kind` before `action`).
	sota_json := `[
		{"action":"set_cookie","name":"c1","value":"v1","httpOnly":true,"sameSite":"Strict","path":"/"},
		{"kind":"session","action":"set_storage","key":"k1","value":"v1"},
		{"action":"drag","target":"#dst","selector":"#src"}
	]`
	sc_sj, msg_sj, err_sj := parse_scenario_json(sota_json, context.allocator)
	defer scenario_destroy(&sc_sj)
	defer delete(msg_sj, context.allocator)
	testing.expect_value(t, err_sj, Runner_Error.None)
	testing.expect(t, sc_sj.steps[0].http_only)
	testing.expect_value(t, sc_sj.steps[0].same_site, "Strict")
	testing.expect_value(t, sc_sj.steps[1].storage_kind, "session")
	testing.expect_value(t, sc_sj.steps[2].selector, "#src")
	testing.expect_value(t, sc_sj.steps[2].target, "#dst")

	// Strict DSL validation rejects invalid storage kind, missing drag target, invalid same_site, empty switch_tab, negative index.
	_, bad_st_msg, bad_st_err := parse_scenario_json(`[{"action":"set_storage","kind":"bogus","key":"k","value":"v"}]`, context.allocator)
	defer delete(bad_st_msg, context.allocator)
	testing.expect_value(t, bad_st_err, Runner_Error.Validation_Error)

	_, bad_cs_msg, bad_cs_err := parse_scenario_json(`[{"action":"clear_storage","kind":"bogus"}]`, context.allocator)
	defer delete(bad_cs_msg, context.allocator)
	testing.expect_value(t, bad_cs_err, Runner_Error.Validation_Error)

	_, bad_dr_msg, bad_dr_err := parse_scenario_json(`[{"action":"drag","selector":"#src"}]`, context.allocator)
	defer delete(bad_dr_msg, context.allocator)
	testing.expect_value(t, bad_dr_err, Runner_Error.Validation_Error)

	_, bad_ck_msg, bad_ck_err := parse_scenario_json(`[{"action":"set_cookie","name":"x","value":"y","same_site":"Invalid"}]`, context.allocator)
	defer delete(bad_ck_msg, context.allocator)
	testing.expect_value(t, bad_ck_err, Runner_Error.Validation_Error)

	_, bad_sw_msg, bad_sw_err := parse_scenario_json(`[{"action":"switch_tab"}]`, context.allocator)
	defer delete(bad_sw_msg, context.allocator)
	testing.expect_value(t, bad_sw_err, Runner_Error.Validation_Error)

	_, bad_sw2_msg, bad_sw2_err := parse_scenario_json(`[{"action":"switch_tab","index":-1}]`, context.allocator)
	defer delete(bad_sw2_msg, context.allocator)
	testing.expect_value(t, bad_sw2_err, Runner_Error.Validation_Error)

	// Angle 6 P2-1: Missing or empty `assert` on `action = "expect"` hints all valid assert kinds in X9473!
	expected_assert_hint := `requires assert="visible|hidden|text|text_contains|value|checked|unchecked|enabled|disabled|count|attr|url|url_contains|title|title_contains|eval|console_clean|network_ok|style|no_overflow"`
	_, exp_miss_msg, exp_miss_err := parse_scenario_json(`[{"action":"expect"}]`, context.allocator)
	defer delete(exp_miss_msg, context.allocator)
	testing.expect_value(t, exp_miss_err, Runner_Error.Validation_Error)
	testing.expect(t, strings.contains(exp_miss_msg, DIAG_X_DSL_VALIDATION))
	testing.expect(t, strings.contains(exp_miss_msg, expected_assert_hint))

	_, exp_empty_j_msg, exp_empty_j_err := parse_scenario_json(`[{"action":"expect","assert":""}]`, context.allocator)
	defer delete(exp_empty_j_msg, context.allocator)
	testing.expect_value(t, exp_empty_j_err, Runner_Error.Validation_Error)
	testing.expect(t, strings.contains(exp_empty_j_msg, DIAG_X_DSL_VALIDATION))
	testing.expect(t, strings.contains(exp_empty_j_msg, expected_assert_hint))

	_, exp_empty_t_msg, exp_empty_t_err := parse_scenario_toml("[[steps]]\naction = \"expect\"\nassert = \"\"\n", context.allocator)
	defer delete(exp_empty_t_msg, context.allocator)
	testing.expect_value(t, exp_empty_t_err, Runner_Error.Validation_Error)
	testing.expect(t, strings.contains(exp_empty_t_msg, DIAG_X_DSL_VALIDATION))
	testing.expect(t, strings.contains(exp_empty_t_msg, expected_assert_hint))
}

@(test)
test_artifact_path_confinement_and_pruning :: proc(t: ^testing.T) {
	tmp, terr := os.temp_directory(context.allocator)
	testing.expect(t, terr == nil)
	defer delete(tmp, context.allocator)

	root, _ := filepath.join({tmp, "mimir-runner-artifacts-test"}, context.allocator)
	defer {
		_ = os.remove_all(root)
		delete(root, context.allocator)
	}
	_ = os.remove_all(root)

	// Create 25 mock runs under root/runs and verify pruning caps them at 20.
	runs_root, _ := filepath.join({root, "runs"}, context.allocator)
	defer delete(runs_root, context.allocator)
	testing.expect(t, os.make_directory_all(runs_root, os.perm(0o755)) == nil)

	for i in 1 ..= 25 {
		dname := fmt.aprintf("20260101-%04d", i, allocator = context.allocator)
		full, _ := filepath.join({runs_root, dname}, context.allocator)
		_ = os.make_directory_all(full, os.perm(0o755))
		delete(dname, context.allocator)
		delete(full, context.allocator)
	}

	pruned := prune_old_runs(runs_root, 20, context.allocator)
	testing.expect_value(t, pruned, 5)
	old1, _ := filepath.join({runs_root, "20260101-0001"}, context.allocator)
	defer delete(old1, context.allocator)
	new25, _ := filepath.join({runs_root, "20260101-0025"}, context.allocator)
	defer delete(new25, context.allocator)
	testing.expect(t, !os.exists(old1))
	testing.expect(t, os.exists(new25))

	// Path confinement blocks `..` and absolute escape.
	ok_p, ok_err := resolve_artifact_path(new25, "shots/pic.png", "def.png", context.allocator)
	testing.expect_value(t, ok_err, Runner_Error.None)
	testing.expect(t, strings.has_suffix(ok_p, "shots/pic.png"))
	delete(ok_p, context.allocator)

	_, esc1 := resolve_artifact_path(new25, "../../escape.png", "def.png", context.allocator)
	testing.expect_value(t, esc1, Runner_Error.Path_Escape)

	_, esc2 := resolve_artifact_path(new25, "/tmp/abs.png", "def.png", context.allocator)
	testing.expect_value(t, esc2, Runner_Error.Path_Escape)

	// B-P0-8: Even with `max_runs = 1` AND a future-sorted sibling dir, create_run_dir NEVER prunes the active run dir!
	future_dir, _ := filepath.join({runs_root, "9999999999999-future"}, context.allocator)
	defer delete(future_dir, context.allocator)
	_ = os.make_directory_all(future_dir, os.perm(0o755))

	rid, rdir, cerr := create_run_dir("", root, 1, context.allocator)
	testing.expect_value(t, cerr, Runner_Error.None)
	defer delete(rid, context.allocator)
	defer delete(rdir, context.allocator)
	testing.expect(t, os.is_directory(rdir))

	gi_path, _ := filepath.join({root, ".gitignore"}, context.allocator)
	defer delete(gi_path, context.allocator)
	gi_bytes, gerr := os.read_entire_file(gi_path, context.allocator)
	testing.expect(t, gerr == nil)
	defer delete(gi_bytes, context.allocator)
	testing.expect_value(t, string(gi_bytes), "*\n")
}

@(test)
test_reporters_strict_rfc8259_jsonl :: proc(t: ^testing.T) {
	steps := [?]Step_Result{
		{index = 0, action = "eval", ok = true, duration_ms = 12.5, output = "42"},
		{
			index              = 1,
			action             = "expect",
			ok                 = false,
			duration_ms        = 105.2,
			error_code         = DIAG_X_EXPECT_FAILED,
			error_msg          = "expected \"hello\"\nnot found",
			failure_screenshot = "/tmp/fail.png",
			failure_snapshot   = "document \"Demo\"\n  button \"Go\" @e1\n",
		},
	}
	exs := [?]cdp.Exception_Entry{
		{text = "ReferenceError: boom", url = "http://127.0.0.1/app.js", line = 12, column = 7},
	}
	rr := Run_Result{
		scenario_name = "demo \"quoted\"",
		run_id        = "run-1",
		run_dir       = "/tmp/runs/run-1",
		passed        = false,
		total_steps   = 2,
		passed_steps  = 1,
		failed_step   = 1,
		duration_ms   = 117.7,
		steps         = steps[:],
		exceptions    = exs[:],
	}

	txt := format_report_text(&rr, context.allocator)
	defer delete(txt, context.allocator)
	testing.expect(t, strings.contains(txt, "FAIL scenario="))
	testing.expect(t, strings.contains(txt, "output=42"))
	testing.expect(t, strings.contains(txt, "code=X9474"))
	testing.expect(t, strings.contains(txt, "failure_screenshot=/tmp/fail.png"))

	jsonl := format_report_jsonl(&rr, context.allocator)
	defer delete(jsonl, context.allocator)
	testing.expect(t, strings.contains(jsonl, `"column":7`))

	lines := strings.split(strings.trim_space(jsonl), "\n", context.allocator)
	defer delete(lines, context.allocator)
	testing.expect_value(t, len(lines), 3)

	// Every JSONL line MUST parse cleanly under strict RFC 8259 JSON!
	a: arena.Arena
	testing.expect(t, arena.init(&a, {mode = .Growing_VM, reserve_size = 512 * 1024}) == nil)
	defer arena.destroy(&a)
	for line in lines {
		arena.reset(&a)
		sf := source.Source_File{text = line}
		pr := json.parse(&a, &sf, nil, json.JSON_OPTIONS_STRICT)
		testing.expect(t, !pr.has_errors)
		testing.expect(t, pr.doc != nil && pr.doc.has_root)
	}
}

// =============================================================================
// LIVE CHROME RUNNER E2E TEST (pass, failure artifacts, negate/Hidden, console/network errors)
// =============================================================================

@(private = "file")
RUNNER_TEST_HTML :: `<!doctype html>
<html>
<head><meta charset="utf-8"><title>Runner Live App</title></head>
<body>
  <h1>Runner Test</h1>
  <input id="name" placeholder="Your name" />
  <button id="go" onclick="submitName()">Greet</button>
  <button id="netfail" onclick="triggerNetFail()">Fail 500</button>
  <div id="out" data-testid="out">ready</div>
  <script>
    window.__readyFlag = false;
    setTimeout(function() { window.__readyFlag = true; }, 120);
    function submitName() {
      var v = document.getElementById("name").value;
      console.error("intentional-console-marker");
      setTimeout(function() {
        document.getElementById("out").textContent = "Hello, " + v + "!";
      }, 100);
    }
    async function triggerNetFail() {
      await fetch("/fail-500");
      document.getElementById("out").textContent = "fetched-500";
    }
  </script>
</body>
</html>`

@(private = "file")
Runner_HTTP_Server :: struct {
	listener: net.TCP_Socket,
	port:     int,
	stop:     bool,
}

@(private = "file")
runner_http_proc :: proc(t: ^thread.Thread) {
	srv := (^Runner_HTTP_Server)(t.data)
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
			if strings.has_prefix(req, "GET /fail-500") {
				resp := "HTTP/1.1 500 Internal Server Error\r\nContent-Type: text/plain\r\nContent-Length: 4\r\nConnection: close\r\n\r\nboom"
				_, _ = net.send_tcp(sock, transmute([]u8)resp)
			} else {
				hdr := fmt.aprintf(
					"HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: %d\r\nConnection: close\r\n\r\n",
					len(RUNNER_TEST_HTML),
					allocator = context.allocator,
				)
				_, _ = net.send_tcp(sock, transmute([]u8)hdr)
				_, _ = net.send_tcp(sock, transmute([]u8)string(RUNNER_TEST_HTML))
				delete(hdr, context.allocator)
			}
		}
		net.close(sock)
	}
}

@(test)
test_live_runner_scenario_pass_and_failure_artifacts :: proc(t: ^testing.T) {
	disc, derr := bproc.discover_browser({}, context.allocator)
	defer bproc.discover_result_destroy(&disc)
	if derr != .None {
		log.info("Skipping live Chrome runner E2E test: no local Chrome/Chromium detected")
		return
	}

	listener, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	testing.expect(t, lerr == nil)
	ep, eperr := net.bound_endpoint(listener)
	testing.expect(t, eperr == nil)

	srv := Runner_HTTP_Server{listener = listener, port = ep.port}
	th := thread.create(runner_http_proc)
	th.data = &srv
	thread.start(th)
	defer {
		sync.atomic_store_explicit(&srv.stop, true, .Release)
		_ = net.shutdown(listener, .Both)
		if ws, werr := net.dial_tcp_from_endpoint(
			net.Endpoint{address = net.IP4_Loopback, port = srv.port},
		); werr == nil {
			net.close(ws)
		}
		net.close(listener)
		thread.join(th)
		thread.destroy(th)
	}

	tmp, _ := os.temp_directory(context.allocator)
	defer delete(tmp, context.allocator)
	art_root, _ := filepath.join({tmp, "mimir-runner-live-e2e"}, context.allocator)
	defer {
		_ = os.remove_all(art_root)
		delete(art_root, context.allocator)
	}
	_ = os.remove_all(art_root)

	base_url := fmt.aprintf("http://127.0.0.1:%d", srv.port, allocator = context.allocator)
	defer delete(base_url, context.allocator)

	// Share one Chrome browser across all sub-scenarios (isolated BrowserContext per scenario!).
	br, launch_detail, berr := driver.browser_launch(
		bproc.Chrome_Options{browser_path = disc.path, sandbox = .Auto},
		context.allocator,
	)
	delete(launch_detail, context.allocator)
	testing.expect_value(t, berr, driver.Driver_Error.None)
	if berr != .None {
		return
	}
	defer driver.browser_close(br)

	// 1. Passing TOML scenario with Eval_Truthy polling (proves zero leak B-P0-5!) + screenshot + snapshot.
	pass_toml := `
name = "runner-live-pass"

[[steps]]
action = "goto"
url = "/"

[[steps]]
action = "expect"
assert = "truthy"
expr = "window.__readyFlag === true"
timeout_ms = 2000

[[steps]]
action = "fill"
selector = 'placeholder="Your name"'
value = "Mimir"

[[steps]]
action = "click"
selector = 'role=button[name="Greet"]'

[[steps]]
action = "expect"
selector = 'testid=out'
assert = "text"
text = "Hello, Mimir!"
timeout_ms = 3000

[[steps]]
action = "snapshot"
interactive_only = true

[[steps]]
action = "screenshot"
out = "final.png"
`
	sc_pass, msg_p, perr := parse_scenario_toml(pass_toml, context.allocator)
	defer scenario_destroy(&sc_pass)
	defer delete(msg_p, context.allocator)
	testing.expect_value(t, perr, Runner_Error.None)

	res_pass, rerr := run_scenario(
		&sc_pass,
		Run_Options{
			artifacts_root_override = art_root,
			base_url_override       = base_url,
			existing_browser        = br,
		},
		context.allocator,
	)
	defer run_result_destroy(&res_pass)
	testing.expect_value(t, rerr, Runner_Error.None)
	testing.expect(t, res_pass.passed)
	testing.expect_value(t, res_pass.passed_steps, 7)
	testing.expect(t, os.is_file(res_pass.steps[6].artifact_path))

	// 2. B-P0-7: `negate = true` on invalid/ambiguous locator MUST NOT flip to true!
	neg_amb_json := `[
		{"action":"goto","url":"/"},
		{"action":"expect","selector":"role=button","assert":"visible","negate":true,"timeout_ms":500}
	]`
	sc_neg, msg_neg, err_neg := parse_scenario_json(neg_amb_json, context.allocator)
	defer scenario_destroy(&sc_neg)
	defer delete(msg_neg, context.allocator)
	testing.expect_value(t, err_neg, Runner_Error.None)
	res_neg, rerr_neg := run_scenario(
		&sc_neg,
		Run_Options{artifacts_root_override = art_root, base_url_override = base_url, existing_browser = br},
		context.allocator,
	)
	defer run_result_destroy(&res_neg)
	testing.expect_value(t, rerr_neg, Runner_Error.Step_Failed)
	testing.expect(t, !res_neg.passed)
	testing.expect_value(t, res_neg.steps[1].error_code, driver.DIAG_X_AMBIGUOUS_LOCATOR)

	// 3. B-P0-7: `assert = "hidden"` on ambiguous locator MUST fail with X9455 (NEVER pass as hidden)!
	hid_amb_json := `[
		{"action":"goto","url":"/"},
		{"action":"expect","selector":"role=button","assert":"hidden","timeout_ms":500}
	]`
	sc_hid, msg_hid, err_hid := parse_scenario_json(hid_amb_json, context.allocator)
	defer scenario_destroy(&sc_hid)
	defer delete(msg_hid, context.allocator)
	testing.expect_value(t, err_hid, Runner_Error.None)
	res_hid, rerr_hid := run_scenario(
		&sc_hid,
		Run_Options{artifacts_root_override = art_root, base_url_override = base_url, existing_browser = br},
		context.allocator,
	)
	defer run_result_destroy(&res_hid)
	testing.expect_value(t, rerr_hid, Runner_Error.Step_Failed)
	testing.expect(t, !res_hid.passed)
	testing.expect_value(t, res_hid.steps[1].error_code, driver.DIAG_X_AMBIGUOUS_LOCATOR)
	testing.expect(t, strings.contains(res_hid.steps[1].error_msg, "top matches:"))

	// 4. B-P0-12 & H2-2: `fail_on_console_error` fails an otherwise-passing scenario with X9475
	//    AND captures failure PNG, A11y snapshot, and active recording!
	con_toml := `
name = "console-fail-gate"
fail_on_console_error = true

[[steps]]
action = "record_start"

[[steps]]
action = "goto"
url = "/"

[[steps]]
action = "click"
selector = 'role=button[name="Greet"]'

[[steps]]
action = "wait"
text = "Hello,"
`
	sc_con, msg_con, err_con := parse_scenario_toml(con_toml, context.allocator)
	defer scenario_destroy(&sc_con)
	defer delete(msg_con, context.allocator)
	testing.expect_value(t, err_con, Runner_Error.None)
	res_con, rerr_con := run_scenario(
		&sc_con,
		Run_Options{artifacts_root_override = art_root, base_url_override = base_url, existing_browser = br},
		context.allocator,
	)
	defer run_result_destroy(&res_con)
	testing.expect_value(t, rerr_con, Runner_Error.Step_Failed)
	testing.expect(t, !res_con.passed)
	testing.expect_value(t, res_con.error_code, DIAG_X_CONSOLE_ERROR)
	testing.expect(t, os.is_file(res_con.failure_screenshot))
	testing.expect(t, len(res_con.failure_snapshot) > 0)
	con_snap_file, _ := filepath.join({res_con.run_dir, "failure-console.snapshot.txt"}, context.allocator)
	testing.expect(t, os.is_file(con_snap_file))
	delete(con_snap_file, context.allocator)
	testing.expect(t, len(res_con.failure_recording) > 0 && os.is_file(res_con.failure_recording))
	con_jsonl := format_report_jsonl(&res_con, context.allocator)
	testing.expect(t, strings.contains(con_jsonl, `"failure_screenshot":`))
	testing.expect(t, strings.contains(con_jsonl, `"failure_snapshot":`))
	testing.expect(t, strings.contains(con_jsonl, `"failure_recording":`))
	delete(con_jsonl, context.allocator)

	// 4b. With `disable_screenshot_on_failure = true`, post-step X9475 skips PNG but STILL captures A11y snapshot!
	res_con_noshot, rerr_con_noshot := run_scenario(
		&sc_con,
		Run_Options{
			artifacts_root_override       = art_root,
			base_url_override             = base_url,
			existing_browser              = br,
			disable_screenshot_on_failure = true,
		},
		context.allocator,
	)
	defer run_result_destroy(&res_con_noshot)
	testing.expect_value(t, rerr_con_noshot, Runner_Error.Step_Failed)
	testing.expect_value(t, res_con_noshot.error_code, DIAG_X_CONSOLE_ERROR)
	testing.expect_value(t, res_con_noshot.failure_screenshot, "")
	testing.expect(t, len(res_con_noshot.failure_snapshot) > 0)

	// 5. B-P0-12 & H2-2: `fail_on_network_error` fails an otherwise-passing scenario on HTTP 500 with X9476
	//    AND captures failure PNG + A11y snapshot!
	net_toml := `
name = "network-fail-gate"
fail_on_network_error = true

[[steps]]
action = "goto"
url = "/"

[[steps]]
action = "click"
selector = 'role=button[name="Fail 500"]'

[[steps]]
action = "wait"
text = "fetched-500"
`
	sc_net, msg_net, err_net := parse_scenario_toml(net_toml, context.allocator)
	defer scenario_destroy(&sc_net)
	defer delete(msg_net, context.allocator)
	testing.expect_value(t, err_net, Runner_Error.None)
	res_net, rerr_net := run_scenario(
		&sc_net,
		Run_Options{artifacts_root_override = art_root, base_url_override = base_url, existing_browser = br},
		context.allocator,
	)
	defer run_result_destroy(&res_net)
	testing.expect_value(t, rerr_net, Runner_Error.Step_Failed)
	testing.expect(t, !res_net.passed)
	testing.expect_value(t, res_net.error_code, DIAG_X_NETWORK_ERROR)
	testing.expect(t, os.is_file(res_net.failure_screenshot))
	testing.expect(t, len(res_net.failure_snapshot) > 0)
	net_snap_file, _ := filepath.join({res_net.run_dir, "failure-network.snapshot.txt"}, context.allocator)
	testing.expect(t, os.is_file(net_snap_file))
	delete(net_snap_file, context.allocator)

	// 5b. Study 2 P2-4: Escaping screenshot path in runner emits X9465 with crisp error message!
	esc_shot_json := `[{"action":"goto","url":"/"},{"action":"screenshot","out":"../../escape.png"}]`
	sc_esc, msg_esc, err_esc := parse_scenario_json(esc_shot_json, context.allocator)
	defer scenario_destroy(&sc_esc)
	defer delete(msg_esc, context.allocator)
	testing.expect_value(t, err_esc, Runner_Error.None)
	res_esc, rerr_esc := run_scenario(
		&sc_esc,
		Run_Options{artifacts_root_override = art_root, base_url_override = base_url, existing_browser = br},
		context.allocator,
	)
	defer run_result_destroy(&res_esc)
	testing.expect_value(t, rerr_esc, Runner_Error.Step_Failed)
	testing.expect_value(t, res_esc.steps[1].error_code, driver.DIAG_X_PATH_ESCAPE)
	testing.expect(t, strings.contains(res_esc.steps[1].error_msg, "escapes workspace root"))

	// 6. Failing step emits X9474 + failure screenshot + A11y snapshot + console tail + strict JSONL!
	fail_json := `[
		{"action":"goto","url":"/"},
		{"action":"click","selector":"role=button[name=\"Greet\"]"},
		{"action":"expect","selector":"testid=out","assert":"text","text":"NEVER_MATCHES","timeout_ms":300}
	]`
	sc_fail, msg_f, ferr := parse_scenario_json(fail_json, context.allocator)
	defer scenario_destroy(&sc_fail)
	defer delete(msg_f, context.allocator)
	testing.expect_value(t, ferr, Runner_Error.None)

	res_fail, rerr2 := run_scenario(
		&sc_fail,
		Run_Options{
			artifacts_root_override = art_root,
			base_url_override       = base_url,
			existing_browser        = br,
		},
		context.allocator,
	)
	defer run_result_destroy(&res_fail)
	testing.expect_value(t, rerr2, Runner_Error.Step_Failed)
	testing.expect(t, !res_fail.passed)
	testing.expect_value(t, res_fail.failed_step, 2)
	testing.expect_value(t, res_fail.steps[2].error_code, DIAG_X_EXPECT_FAILED)
	testing.expect(t, os.is_file(res_fail.steps[2].failure_screenshot))
	testing.expect(t, len(res_fail.steps[2].failure_snapshot) > 0)
	saw_console := false
	for ce in res_fail.console_tail {
		if strings.contains(ce.text, "intentional-console-marker") {
			saw_console = true
		}
	}
	testing.expect(t, saw_console)

	jsonl := format_report_jsonl(&res_fail, context.allocator)
	defer delete(jsonl, context.allocator)
	jlines := strings.split(strings.trim_space(jsonl), "\n", context.allocator)
	defer delete(jlines, context.allocator)
	a: arena.Arena
	testing.expect(t, arena.init(&a, {mode = .Growing_VM, reserve_size = 512 * 1024}) == nil)
	defer arena.destroy(&a)
	for ln in jlines {
		arena.reset(&a)
		sf := source.Source_File{text = ln}
		pr := json.parse(&a, &sf, nil, json.JSON_OPTIONS_STRICT)
		testing.expect(t, !pr.has_errors)
	}
}

@(private = "file")
RUNNER_SOTA_OOPIF_HTML :: `<!doctype html>
<html><head><meta charset="utf-8"><title>Runner OOPIF</title></head>
<body style="margin:0;padding:8px;">
  <button id="r-xo-btn" type="button" onclick="document.getElementById('r-xo-out').textContent='runner-xo-ok'">Cross Origin Go</button>
  <input id="r-xo-in" type="text" />
  <span id="r-xo-out">idle</span>
</body></html>`

@(private = "file")
RUNNER_SOTA_POPUP_HTML :: `<!doctype html>
<html><head><meta charset="utf-8"><title>Runner Popup</title></head>
<body><div id="r-pop-msg">popup-loaded</div></body></html>`

@(private = "file")
RUNNER_SOTA_CSV :: "col1,col2\na,1\nb,2\n"

@(private = "file")
RUNNER_SOTA_MAIN_TMPL :: `<!doctype html>
<html><head><meta charset="utf-8"><title>Runner SOTA</title>
<style>
  .row { display: flex; gap: 24px; margin: 10px 0; }
  .box { width: 100px; height: 48px; border: 2px solid #333; display: flex; align-items: center; justify-content: center; user-select: none; }
</style></head>
<body>
  <div class="row">
    <div id="r-drag-src" class="box" draggable="true">Drag Me</div>
    <div id="r-drag-dst" class="box">Drop Here</div>
    <span id="r-drag-out">idle</span>
  </div>
  <a id="r-dl" download="report.csv" href="/download">Download CSV</a>
  <a id="r-pop" target="_blank" href="/popup">Open Popup</a>
  <div style="margin-top:8px;">
    <iframe id="xframe" src="http://localhost:__PEER_PORT__/widget" width="380" height="100"></iframe>
  </div>
  <script>
    document.getElementById("r-drag-src").addEventListener("dragstart", function(e) {
      e.dataTransfer.setData("text/plain", "ok-runner");
    });
    document.getElementById("r-drag-dst").addEventListener("dragover", function(e) { e.preventDefault(); });
    document.getElementById("r-drag-dst").addEventListener("drop", function(e) {
      e.preventDefault();
      document.getElementById("r-drag-out").textContent = "dropped:" + e.dataTransfer.getData("text/plain");
    });
  </script>
</body></html>`

@(private = "file")
Runner_SOTA_Server :: struct {
	listener:     net.TCP_Socket,
	port:         int,
	peer_port:    int,
	is_peer_only: bool,
	stop:         bool,
}

@(private = "file")
runner_sota_http_proc :: proc(t: ^thread.Thread) {
	srv := (^Runner_SOTA_Server)(t.data)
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
			if srv.is_peer_only {
				hdr := fmt.aprintf(
					"HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: %d\r\nConnection: close\r\n\r\n",
					len(RUNNER_SOTA_OOPIF_HTML),
					allocator = context.allocator,
				)
				_, _ = net.send_tcp(sock, transmute([]u8)hdr)
				_, _ = net.send_tcp(sock, transmute([]u8)string(RUNNER_SOTA_OOPIF_HTML))
				delete(hdr, context.allocator)
			} else if strings.has_prefix(req, "GET /download") {
				hdr := fmt.aprintf(
					"HTTP/1.1 200 OK\r\nContent-Type: text/csv\r\nContent-Disposition: attachment; filename=\"report.csv\"\r\nContent-Length: %d\r\nConnection: close\r\n\r\n",
					len(RUNNER_SOTA_CSV),
					allocator = context.allocator,
				)
				_, _ = net.send_tcp(sock, transmute([]u8)hdr)
				_, _ = net.send_tcp(sock, transmute([]u8)string(RUNNER_SOTA_CSV))
				delete(hdr, context.allocator)
			} else if strings.has_prefix(req, "GET /popup") {
				hdr := fmt.aprintf(
					"HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: %d\r\nConnection: close\r\n\r\n",
					len(RUNNER_SOTA_POPUP_HTML),
					allocator = context.allocator,
				)
				_, _ = net.send_tcp(sock, transmute([]u8)hdr)
				_, _ = net.send_tcp(sock, transmute([]u8)string(RUNNER_SOTA_POPUP_HTML))
				delete(hdr, context.allocator)
			} else {
				ps := fmt.aprintf("%d", srv.peer_port, allocator = context.allocator)
				body, _ := strings.replace_all(RUNNER_SOTA_MAIN_TMPL, "__PEER_PORT__", ps, context.allocator)
				delete(ps, context.allocator)
				hdr := fmt.aprintf(
					"HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: %d\r\nConnection: close\r\n\r\n",
					len(body),
					allocator = context.allocator,
				)
				_, _ = net.send_tcp(sock, transmute([]u8)hdr)
				_, _ = net.send_tcp(sock, transmute([]u8)body)
				delete(hdr, context.allocator)
				delete(body, context.allocator)
			}
		}
		net.close(sock)
	}
}

@(test)
test_live_runner_sota_e2e_features :: proc(t: ^testing.T) {
	disc, derr := bproc.discover_browser({}, context.allocator)
	defer bproc.discover_result_destroy(&disc)
	if derr != .None {
		log.info("Skipping live Chrome SOTA runner test: no local Chrome/Chromium detected")
		return
	}

	l2, l2err := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	testing.expect(t, l2err == nil)
	ep2, _ := net.bound_endpoint(l2)

	l1, l1err := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	testing.expect(t, l1err == nil)
	ep1, _ := net.bound_endpoint(l1)

	srv2 := Runner_SOTA_Server{listener = l2, port = ep2.port, is_peer_only = true}
	th2 := thread.create(runner_sota_http_proc)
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

	srv1 := Runner_SOTA_Server{listener = l1, port = ep1.port, peer_port = ep2.port}
	th1 := thread.create(runner_sota_http_proc)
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

	tmp, _ := os.temp_directory(context.allocator)
	defer delete(tmp, context.allocator)
	art_root, _ := filepath.join({tmp, "mimir-runner-sota-e2e"}, context.allocator)
	defer {
		_ = os.remove_all(art_root)
		delete(art_root, context.allocator)
	}
	_ = os.remove_all(art_root)

	base_url := fmt.aprintf("http://127.0.0.1:%d", srv1.port, allocator = context.allocator)
	defer delete(base_url, context.allocator)

	scenario_toml := `
name = "runner-sota-all-6"

[[steps]]
action = "goto"
url = "/"

[[steps]]
action = "set_cookie"
name = "auth"
value = "v9"
http_only = true
same_site = "Lax"
path = "/"

[[steps]]
action = "get_cookies"

[[steps]]
action = "clear_cookies"

[[steps]]
action = "set_storage"
kind = "local"
key = "mode"
value = "pro"

[[steps]]
action = "expect"
assert = "eval"
expr = "localStorage.getItem('mode') === 'pro'"

[[steps]]
action = "remove_storage"
kind = "local"
key = "mode"

[[steps]]
action = "expect"
assert = "eval"
expr = "localStorage.getItem('mode') === null"

[[steps]]
action = "drag"
selector = "#r-drag-src"
target = "#r-drag-dst"

[[steps]]
action = "expect"
selector = "#r-drag-out"
assert = "text"
text = "dropped:ok-runner"

[[steps]]
action = "click"
selector = "#r-dl"

[[steps]]
action = "wait_download"
filename_contains = "report.csv"
min_bytes = 10

[[steps]]
action = "click"
selector = "#r-pop"

[[steps]]
action = "wait_popup"

[[steps]]
action = "expect"
selector = "#r-pop-msg"
assert = "text"
text = "popup-loaded"

[[steps]]
action = "tabs"

[[steps]]
action = "switch_tab"
index = 0

[[steps]]
action = "switch_tab"
latest = true

[[steps]]
action = "close_tab"

[[steps]]
action = "click"
selector = 'iframe#xframe >> role=button[name="Cross Origin Go"]'

[[steps]]
action = "expect"
selector = "frame=/widget >> #r-xo-out"
assert = "text"
text = "runner-xo-ok"

[[steps]]
action = "fill"
selector = "frame=/widget >> #r-xo-in"
value = "dsl-oopif"

[[steps]]
action = "expect"
selector = "frame=/widget >> #r-xo-in"
assert = "value"
value = "dsl-oopif"
`
	sc, smsg, perr := parse_scenario_toml(scenario_toml, context.allocator)
	defer scenario_destroy(&sc)
	defer delete(smsg, context.allocator)
	testing.expectf(t, perr == .None, "parse_scenario_toml failed: %s", smsg)

	rr, rerr := run_scenario(
		&sc,
		Run_Options{
			artifacts_root_override = art_root,
			base_url_override       = base_url,
			browser_opts            = bproc.Chrome_Options{browser_path = disc.path, sandbox = .Auto},
		},
		context.allocator,
	)
	defer run_result_destroy(&rr)
	testing.expectf(t, rerr == .None && rr.passed, "runner SOTA scenario failed at step %d: code=%s detail=%s", rr.failed_step, rr.error_code, rr.error_detail)
	testing.expect_value(t, rr.passed_steps, 23)
	if len(rr.steps) >= 16 {
		// Step 2: get_cookies returned JSON containing our cookie.
		testing.expect(t, strings.contains(rr.steps[2].output, `"name":"auth"`))
		testing.expect(t, strings.contains(rr.steps[2].output, `"httpOnly":true`))
		// Step 11: wait_download confined inside <run_dir>/downloads/ and returned JSON preview.
		testing.expect(t, strings.contains(rr.steps[11].output, `"suggested_filename":"report.csv"`))
		testing.expect(t, strings.has_prefix(rr.steps[11].artifact_path, rr.run_dir))
		testing.expect(t, os.is_file(rr.steps[11].artifact_path))
		// Step 15: tabs returned JSON array with 2 tabs including the popup URL.
		testing.expect(t, strings.contains(rr.steps[15].output, `/popup"`))
		testing.expect(t, strings.contains(rr.steps[15].output, `"index":1`))
	}

	// P1-4: Verify `fail_on_console_error` aggregates console errors from Tab 0 AND closed popups!
	multitab_err_toml := `
name = "runner-multitab-telemetry"
fail_on_console_error = true

[[steps]]
action = "goto"
url = "/"

[[steps]]
action = "click"
selector = "#r-pop"

[[steps]]
action = "wait_popup"

[[steps]]
action = "eval"
expr = "console.error('boom-in-popup'); true"

[[steps]]
action = "close_tab"
`
	sc_err, sm_err, pe_err := parse_scenario_toml(multitab_err_toml, context.allocator)
	defer scenario_destroy(&sc_err)
	defer delete(sm_err, context.allocator)
	testing.expect(t, pe_err == .None)

	rr_err, r_err2 := run_scenario(
		&sc_err,
		Run_Options{
			artifacts_root_override = art_root,
			base_url_override       = base_url,
			browser_opts            = bproc.Chrome_Options{browser_path = disc.path, sandbox = .Auto},
		},
		context.allocator,
	)
	defer run_result_destroy(&rr_err)
	testing.expect(t, r_err2 == .Step_Failed && !rr_err.passed)
	testing.expect_value(t, rr_err.error_code, DIAG_X_CONSOLE_ERROR)
	testing.expect(t, strings.contains(rr_err.error_detail, "boom-in-popup"))
}

@(test)
test_dsl_cookie_nan_and_same_site_case_insensitive :: proc(t: ^testing.T) {
	// P1-7: Reject non-finite TOML floats (`nan`, `inf`) on `expires`.
	bad_nan := `
[[steps]]
action = "set_cookie"
name = "a"
value = "1"
expires = nan
`
	sc1, m1, e1 := parse_scenario_toml(bad_nan, context.allocator)
	scenario_destroy(&sc1)
	testing.expect(t, e1 == .Validation_Error)
	delete(m1, context.allocator)

	bad_inf := `
[[steps]]
action = "set_cookie"
name = "a"
value = "1"
expires = inf
`
	sc2, m2, e2 := parse_scenario_toml(bad_inf, context.allocator)
	scenario_destroy(&sc2)
	testing.expect(t, e2 == .Validation_Error)
	delete(m2, context.allocator)

	// P2: Case-insensitive `same_site` accepted (`LAX`, `sTrIcT`, `NONE`).
	ok_ci := `
[[steps]]
action = "set_cookie"
name = "a"
value = "1"
same_site = "LAX"
`
	sc3, m3, e3 := parse_scenario_toml(ok_ci, context.allocator)
	defer scenario_destroy(&sc3)
	defer delete(m3, context.allocator)
	testing.expect_value(t, e3, Runner_Error.None)
}

@(test)
test_dsl_and_pattern_matching_ignore_console_and_network :: proc(t: ^testing.T) {
	alloc := context.allocator

	// Pattern matcher: substring + `*` wildcard glob (with literal `?` preserved).
	testing.expect(t, matches_ignore_pattern("http://127.0.0.1:5173/favicon.ico", "/favicon.ico"))
	testing.expect(t, matches_ignore_pattern("https://analytics.example.com/v2/collect?id=1", "analytics.example.com"))
	testing.expect(t, matches_ignore_pattern("https://cdn.example.com/a/b/font.woff2", "https://cdn.example.com/*"))
	testing.expect(t, !matches_ignore_pattern("https://api.example.com/v1/users", "https://cdn.example.com/*"))
	testing.expect(t, matches_ignore_pattern("ResizeObserver loop completed with undelivered notifications", "ResizeObserver*notifications"))
	testing.expect(t, matches_ignore_pattern("NOISY_IGNORE: harmless widget warning", "NOISY_IGNORE"))
	testing.expect(t, !matches_ignore_pattern("TypeError: real crash", "NOISY_IGNORE"))
	testing.expect(t, !matches_ignore_pattern("anything", ""))

	// TOML + JSON DSL parsing for ignore_console_errors & ignore_network_urls + strict validation.
	toml_src := `
name = "ignore-dsl-check"
fail_on_console_error = true
fail_on_network_error = true
ignore_console_errors = ["NOISY_IGNORE", "ResizeObserver*"]
ignore_network_urls = ["/favicon.ico", "*.analytics.example.com/*"]

[[steps]]
action = "goto"
url = "/"
`
	sc_t, m_t, e_t := parse_scenario_toml(toml_src, alloc)
	defer scenario_destroy(&sc_t)
	defer delete(m_t, alloc)
	testing.expectf(t, e_t == .None, "TOML parse failed: %s", m_t)
	testing.expect_value(t, len(sc_t.ignore_console_errors), 2)
	testing.expect_value(t, sc_t.ignore_console_errors[0], "NOISY_IGNORE")
	testing.expect_value(t, len(sc_t.ignore_network_urls), 2)
	testing.expect_value(t, sc_t.ignore_network_urls[0], "/favicon.ico")

	json_src := `{"name":"j-ignore","ignore_console_errors":["NOISY_IGNORE"],"ignore_network_urls":["/favicon.ico"],"steps":[{"action":"goto","url":"/"}]}`
	sc_j, m_j, e_j := parse_scenario_json(json_src, alloc)
	defer scenario_destroy(&sc_j)
	defer delete(m_j, alloc)
	testing.expectf(t, e_j == .None, "JSON parse failed: %s", m_j)
	testing.expect_value(t, len(sc_j.ignore_console_errors), 1)
	testing.expect_value(t, len(sc_j.ignore_network_urls), 1)

	// Strict type & empty-pattern rejection in both TOML and JSON!
	bad_tomls := [?]string{
		"ignore_console_errors = \"bad\"\n[[steps]]\naction = \"reload\"\n",
		"ignore_console_errors = [123]\n[[steps]]\naction = \"reload\"\n",
		"ignore_console_errors = [\"\"]\n[[steps]]\naction = \"reload\"\n",
		"ignore_network_urls = [\"\"]\n[[steps]]\naction = \"reload\"\n",
	}
	for bt in bad_tomls {
		sc_b, m_b, e_b := parse_scenario_toml(bt, alloc)
		scenario_destroy(&sc_b)
		testing.expect(t, e_b == .Validation_Error)
		delete(m_b, alloc)
	}
	bad_jsons := [?]string{
		`{"ignore_console_errors":"bad","steps":[{"action":"reload"}]}`,
		`{"ignore_console_errors":[""],"steps":[{"action":"reload"}]}`,
		`{"ignore_network_urls":[42],"steps":[{"action":"reload"}]}`,
	}
	for bj in bad_jsons {
		sc_b, m_b, e_b := parse_scenario_json(bj, alloc)
		scenario_destroy(&sc_b)
		testing.expect(t, e_b == .Validation_Error)
		delete(m_b, alloc)
	}
}

@(private = "file")
Ignore_Test_Server :: struct {
	listener: net.TCP_Socket,
	port:     int,
	stop:     bool,
}

@(private = "file")
ignore_test_http_proc :: proc(t: ^thread.Thread) {
	srv := (^Ignore_Test_Server)(t.data)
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
			if strings.has_prefix(req, "GET /favicon.ico") || strings.has_prefix(req, "GET /api/broken") {
				body := "not found"
				hdr := fmt.aprintf(
					"HTTP/1.1 404 Not Found\r\nContent-Type: text/plain\r\nContent-Length: %d\r\nConnection: close\r\n\r\n",
					len(body),
					allocator = context.allocator,
				)
				_, _ = net.send_tcp(sock, transmute([]u8)hdr)
				_, _ = net.send_tcp(sock, transmute([]u8)body)
				delete(hdr, context.allocator)
			} else {
				html := `<!doctype html><html><head><meta charset="utf-8"><title>Ignore Test</title></head><body><h1>Ready</h1></body></html>`
				hdr := fmt.aprintf(
					"HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: %d\r\nConnection: close\r\n\r\n",
					len(html),
					allocator = context.allocator,
				)
				_, _ = net.send_tcp(sock, transmute([]u8)hdr)
				_, _ = net.send_tcp(sock, transmute([]u8)html)
				delete(hdr, context.allocator)
			}
		}
		net.close(sock)
	}
}

@(test)
test_live_runner_ignore_console_errors_and_network_urls :: proc(t: ^testing.T) {
	alloc := context.allocator
	disc, derr := bproc.discover_browser({}, alloc)
	defer bproc.discover_result_destroy(&disc)
	if derr != .None {
		log.info("Skipping live Chrome runner ignore test: no local Chrome/Chromium detected")
		return
	}

	listener, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	testing.expect(t, lerr == nil)
	ep, _ := net.bound_endpoint(listener)

	srv := Ignore_Test_Server{listener = listener, port = ep.port}
	th := thread.create(ignore_test_http_proc)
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

	tmp, _ := os.temp_directory(alloc)
	defer delete(tmp, alloc)
	art_root, _ := filepath.join({tmp, "mimir-runner-ignore-e2e"}, alloc)
	defer {
		_ = os.remove_all(art_root)
		delete(art_root, alloc)
	}
	_ = os.remove_all(art_root)

	base_url := fmt.aprintf("http://127.0.0.1:%d", srv.port, allocator = alloc)
	defer delete(base_url, alloc)

	br, bdet, berr := driver.browser_launch(bproc.Chrome_Options{browser_path = disc.path, sandbox = .Auto}, alloc)
	delete(bdet, alloc)
	testing.expect(t, berr == .None && br != nil)
	if berr != .None || br == nil {
		return
	}
	defer driver.browser_close(br)

	// 1. Ignored console error ("NOISY_IGNORE") + ignored 404 ("/favicon.ico") MUST PASS both
	//    `expect console_clean`, `expect network_ok`, AND post-run `fail_on_console_error`/`fail_on_network_error`!
	pass_toml := `
name = "ignored-noise-passes"
fail_on_console_error = true
fail_on_network_error = true

[[steps]]
action = "goto"
url = "/"

[[steps]]
action = "eval"
expr = "console.error('NOISY_IGNORE harmless'); fetch('/favicon.ico').then(r => r.status)"

[[steps]]
action = "expect"
assert = "console_clean"

[[steps]]
action = "expect"
assert = "network_ok"
`
	sc_pass, m_pass, e_pass := parse_scenario_toml(pass_toml, alloc)
	defer scenario_destroy(&sc_pass)
	defer delete(m_pass, alloc)
	testing.expect_value(t, e_pass, Runner_Error.None)

	rr_pass, rerr_pass := run_scenario(
		&sc_pass,
		Run_Options{
			artifacts_root_override = art_root,
			base_url_override       = base_url,
			existing_browser        = br,
			fail_on_console_error   = true,
			fail_on_network_error   = true,
			ignore_console_errors   = []string{"NOISY_IGNORE"},
			ignore_network_urls     = []string{"/favicon.ico"},
		},
		alloc,
	)
	defer run_result_destroy(&rr_pass)
	testing.expectf(t, rerr_pass == .None && rr_pass.passed, "expected ignored noise to pass, got code=%s detail=%s", rr_pass.error_code, rr_pass.error_detail)
	testing.expect_value(t, len(rr_pass.network_errors), 0)

	// 2. Unignored console error MUST still fail with X9475 even when ignore_console_errors is set!
	fail_con_toml := `
name = "unignored-console-fails"
fail_on_console_error = true
ignore_console_errors = ["NOISY_IGNORE"]

[[steps]]
action = "goto"
url = "/"

[[steps]]
action = "eval"
expr = "console.error('NOISY_IGNORE ok'); console.error('REAL_FATAL_BUG'); true"
`
	sc_fc, m_fc, e_fc := parse_scenario_toml(fail_con_toml, alloc)
	defer scenario_destroy(&sc_fc)
	defer delete(m_fc, alloc)
	testing.expect_value(t, e_fc, Runner_Error.None)

	rr_fc, rerr_fc := run_scenario(
		&sc_fc,
		Run_Options{
			artifacts_root_override = art_root,
			base_url_override       = base_url,
			existing_browser        = br,
			ignore_network_urls     = []string{"/favicon.ico"},
		},
		alloc,
	)
	defer run_result_destroy(&rr_fc)
	testing.expect(t, rerr_fc == .Step_Failed && !rr_fc.passed)
	testing.expect_value(t, rr_fc.error_code, DIAG_X_CONSOLE_ERROR)
	testing.expect(t, strings.contains(rr_fc.error_detail, "REAL_FATAL_BUG"))

	// 3. Unignored 404 (/api/broken) MUST still fail with X9476 even when /favicon.ico is ignored!
	fail_net_toml := `
name = "unignored-network-fails"
fail_on_network_error = true
ignore_network_urls = ["/favicon.ico"]

[[steps]]
action = "goto"
url = "/"

[[steps]]
action = "eval"
expr = "fetch('/favicon.ico').then(() => fetch('/api/broken')).then(r => r.status)"
`
	sc_fn, m_fn, e_fn := parse_scenario_toml(fail_net_toml, alloc)
	defer scenario_destroy(&sc_fn)
	defer delete(m_fn, alloc)
	testing.expect_value(t, e_fn, Runner_Error.None)

	rr_fn, rerr_fn := run_scenario(
		&sc_fn,
		Run_Options{
			artifacts_root_override = art_root,
			base_url_override       = base_url,
			existing_browser        = br,
		},
		alloc,
	)
	defer run_result_destroy(&rr_fn)
	testing.expect(t, rerr_fn == .Step_Failed && !rr_fn.passed)
	testing.expect_value(t, rr_fn.error_code, DIAG_X_NETWORK_ERROR)
	testing.expect(t, strings.contains(rr_fn.error_detail, "/api/broken"))
	testing.expect_value(t, len(rr_fn.network_errors), 1)
}

@(test)
test_load_scenario_file_toml_only_and_custom_cache_dir :: proc(t: ^testing.T) {
	alloc := context.allocator
	tmp, _ := os.temp_directory(alloc)
	defer delete(tmp, alloc)
	root := fmt.aprintf("%s/mimir-runner-toml-cache-%d", tmp, os.get_pid(), allocator = alloc)
	defer {
		_ = os.remove_all(root)
		delete(root, alloc)
	}
	_ = os.remove_all(root)
	testing.expect_value(t, os.make_directory_all(root), nil)

	// 1. `.e2e.toml` file loads cleanly via `load_scenario_file`.
	toml_path, _ := filepath.join({root, "smoke.e2e.toml"}, alloc)
	defer delete(toml_path, alloc)
	_ = os.write_entire_file(toml_path, transmute([]u8)string("name = \"smoke\"\n\n[[steps]]\naction = \"goto\"\nurl = \"/\"\n"))

	sc_ok, msg_ok, err_ok := load_scenario_file(toml_path, alloc)
	defer scenario_destroy(&sc_ok)
	defer delete(msg_ok, alloc)
	testing.expect_value(t, err_ok, Runner_Error.None)
	testing.expect_value(t, sc_ok.name, "smoke")
	testing.expect_value(t, len(sc_ok.steps), 1)

	// 2. `.e2e.json` and `.json` scenario files are rejected with X9470 and exact migration hint!
	for bad_name in ([?]string{"legacy.e2e.json", "legacy.json", "LEGACY.E2E.JSON"}) {
		json_path, _ := filepath.join({root, bad_name}, alloc)
		defer delete(json_path, alloc)
		_ = os.write_entire_file(json_path, transmute([]u8)string(`[{"action":"goto","url":"/"}]`))

		sc_bad, msg_bad, err_bad := load_scenario_file(json_path, alloc)
		scenario_destroy(&sc_bad)
		defer delete(msg_bad, alloc)
		testing.expect_value(t, err_bad, Runner_Error.Parse_Error)
		testing.expect(t, strings.contains(msg_bad, DIAG_X_DSL_PARSE))
		testing.expect(
			t,
			strings.contains(
				msg_bad,
				"E2E scenario files must use '.e2e.toml' ('.e2e.json' files are no longer supported; inline JSON remains available via '--steps')",
			),
		)
	}

	// 3. Inline JSON steps remain 100% supported via `parse_scenario_json`.
	sc_inline, msg_inline, err_inline := parse_scenario_json(`[{"action":"goto","url":"/"}]`, alloc)
	defer scenario_destroy(&sc_inline)
	defer delete(msg_inline, alloc)
	testing.expect_value(t, err_inline, Runner_Error.None)
	testing.expect_value(t, len(sc_inline.steps), 1)

	// 4. `create_run_dir` honors custom `cache_dir = ".custom-cache"`, creates `<cache_dir>/.gitignore` ("*\n")
	//    and `<cache_dir>/e2e/runs/<run_id>`, and does NOT create `.mimir`!
	rid, rdir, cerr := create_run_dir(root, "", 5, alloc, ".custom-cache")
	defer delete(rid, alloc)
	defer delete(rdir, alloc)
	testing.expect_value(t, cerr, Runner_Error.None)
	testing.expect(t, strings.contains(rdir, "/.custom-cache/e2e/runs/"))
	testing.expect(t, os.is_directory(rdir))

	gi_path, _ := filepath.join({root, ".custom-cache", ".gitignore"}, alloc)
	defer delete(gi_path, alloc)
	gi_data, gi_err := os.read_entire_file(gi_path, alloc)
	testing.expect_value(t, gi_err, nil)
	defer delete(gi_data, alloc)
	testing.expect_value(t, string(gi_data), "*\n")

	mimir_dir, _ := filepath.join({root, ".mimir"}, alloc)
	defer delete(mimir_dir, alloc)
	testing.expect(t, !os.exists(mimir_dir), "custom cache_dir must not create .mimir/")
}

@(test)
test_dsl_expect_style_and_no_overflow_validation :: proc(t: ^testing.T) {
	alloc := context.allocator

	valid_toml := `
name = "style-and-overflow-dsl"

[[steps]]
action = "expect"
assert = "style"
selector = "#card"
prop = "display"
value = "flex"

[[steps]]
action = "expect"
assert = "style"
selector = "#card"
prop = "font-family"
contains = "sans-serif"

[[steps]]
action = "expect"
assert = "no_overflow"

[[steps]]
action = "expect"
assert = "no_overflow"
selector = "#panel"
axis = "both"
`
	sc, msg, err := parse_scenario_toml(valid_toml, alloc)
	defer scenario_destroy(&sc)
	defer delete(msg, alloc)
	testing.expect_value(t, err, Runner_Error.None)
	testing.expect_value(t, len(sc.steps), 4)
	testing.expect_value(t, sc.steps[0].expect_kind, Expect_Kind.Style)
	testing.expect_value(t, sc.steps[0].prop, "display")
	testing.expect_value(t, sc.steps[0].value, "flex")
	testing.expect_value(t, sc.steps[1].expect_kind, Expect_Kind.Style)
	testing.expect_value(t, sc.steps[1].contains, "sans-serif")
	testing.expect_value(t, sc.steps[2].expect_kind, Expect_Kind.No_Overflow)
	testing.expect_value(t, sc.steps[3].expect_kind, Expect_Kind.No_Overflow)
	testing.expect_value(t, sc.steps[3].axis, "both")

	// JSON form works identically.
	json_src := `[
		{"action":"expect","assert":"style","selector":"#a","prop":"--brand","value":"#2563eb"},
		{"action":"expect","assert":"no_overflow","selector":"#box","axis":"y"}
	]`
	sc_j, msg_j, err_j := parse_scenario_json(json_src, alloc)
	defer scenario_destroy(&sc_j)
	defer delete(msg_j, alloc)
	testing.expect_value(t, err_j, Runner_Error.None)
	testing.expect_value(t, sc_j.steps[0].expect_kind, Expect_Kind.Style)
	testing.expect_value(t, sc_j.steps[1].expect_kind, Expect_Kind.No_Overflow)
	testing.expect_value(t, sc_j.steps[1].axis, "y")

	// Missing required fields for style rejected with X9473.
	_, bm1, be1 := parse_scenario_json(`[{"action":"expect","assert":"style","selector":"#a","value":"flex"}]`, alloc)
	defer delete(bm1, alloc)
	testing.expect_value(t, be1, Runner_Error.Validation_Error)
	testing.expect(t, strings.contains(bm1, DIAG_X_DSL_VALIDATION))

	_, bm2, be2 := parse_scenario_json(`[{"action":"expect","assert":"style","selector":"#a","prop":"display"}]`, alloc)
	defer delete(bm2, alloc)
	testing.expect_value(t, be2, Runner_Error.Validation_Error)
	testing.expect(t, strings.contains(bm2, DIAG_X_DSL_VALIDATION))

	// Invalid axis for no_overflow rejected with X9473!
	_, bm3, be3 := parse_scenario_json(`[{"action":"expect","assert":"no_overflow","axis":"diagonal"}]`, alloc)
	defer delete(bm3, alloc)
	testing.expect_value(t, be3, Runner_Error.Validation_Error)
	testing.expect(t, strings.contains(bm3, DIAG_X_DSL_VALIDATION))
}

@(private = "file")
Style_Overflow_HTTP :: struct {
	listener: net.TCP_Socket,
	port:     int,
	stop:     bool,
}

@(private = "file")
style_overflow_http_proc :: proc(t: ^thread.Thread) {
	srv := (^Style_Overflow_HTTP)(t.data)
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
			body := `<!doctype html><html><head><meta charset="utf-8"><style>
				:root { --accent: #2563eb; }
				body { margin: 0; font-family: system-ui, sans-serif; }
				#card { display: flex; gap: 12px; color: rgb(17, 24, 39); }
				#ok-box { width: 200px; height: 80px; overflow: hidden; }
				#ov-box { width: 100px; height: 50px; overflow: hidden; }
			</style></head><body>
				<div id="card">Card</div>
				<div id="ok-box">Fits cleanly</div>
				<div id="ov-box"><div style="width:260px;height:140px;">Too large</div></div>
				<button id="toggle-wide" type="button" onclick="document.getElementById('wide-child').style.width='2000px'">Widen</button>
				<div id="wide-child" style="width:100px;height:10px;"></div>
			</body></html>`
			if strings.has_prefix(req, "GET /wide") {
				body = `<!doctype html><html><body style="margin:0;"><div style="width:2000px;height:20px;">Wide</div></body></html>`
			}
			hdr := fmt.aprintf(
				"HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: %d\r\nConnection: close\r\n\r\n",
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
test_live_e2e_expect_style_and_no_overflow :: proc(t: ^testing.T) {
	alloc := context.allocator

	disc, derr := bproc.discover_browser({}, alloc)
	defer bproc.discover_result_destroy(&disc)
	if derr != .None {
		return
	}

	listener, lerr := net.listen_tcp(net.Endpoint{address = net.IP4_Loopback, port = 0})
	testing.expect(t, lerr == nil)
	ep, _ := net.bound_endpoint(listener)
	srv := Style_Overflow_HTTP{listener = listener, port = ep.port}
	th := thread.create(style_overflow_http_proc)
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

	br, detail, berr := driver.browser_launch(
		bproc.Chrome_Options{browser_path = disc.path, sandbox = .Auto, startup_timeout_ms = 15_000},
		alloc,
	)
	delete(detail, alloc)
	testing.expect_value(t, berr, driver.Driver_Error.None)
	if berr != .None {
		return
	}
	defer driver.browser_close(br)

	tmp_dir, _ := os.make_directory_temp("", "mimir-runner-style-*", alloc)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	base_url := fmt.aprintf("http://127.0.0.1:%d", srv.port, allocator = alloc)
	defer delete(base_url, alloc)

	// 1. Passing style (exact, contains, --* custom prop) + no_overflow (document x, element both)!
	pass_toml := `
name = "style-overflow-pass"

[[steps]]
action = "goto"
url = "/"

[[steps]]
action = "expect"
assert = "style"
selector = "#card"
prop = "display"
value = "flex"

[[steps]]
action = "expect"
assert = "style"
selector = "#card"
prop = "font-family"
contains = "sans-serif"

[[steps]]
action = "expect"
assert = "style"
selector = "#card"
prop = "--accent"
value = "#2563eb"

[[steps]]
action = "expect"
assert = "no_overflow"

[[steps]]
action = "expect"
assert = "no_overflow"
selector = "#ok-box"
axis = "both"
`
	sc1, m1, e1 := parse_scenario_toml(pass_toml, alloc)
	defer scenario_destroy(&sc1)
	defer delete(m1, alloc)
	testing.expect_value(t, e1, Runner_Error.None)

	rr1, rerr1 := run_scenario(
		&sc1,
		Run_Options{
			artifacts_root_override       = tmp_dir,
			base_url_override             = base_url,
			existing_browser              = br,
			disable_screenshot_on_failure = true,
		},
		alloc,
	)
	defer run_result_destroy(&rr1)
	testing.expectf(t, rerr1 == .None && rr1.passed, "expected pass, got code=%s detail=%s", rr1.error_code, rr1.error_detail)

	// 2. Crisp X9474 failure on style mismatch (expected vs actual)!
	fail_style_toml := `
name = "style-fail"

[[steps]]
action = "goto"
url = "/"

[[steps]]
action = "expect"
assert = "style"
selector = "#card"
prop = "display"
value = "grid"
timeout_ms = 200
`
	sc2, m2, e2 := parse_scenario_toml(fail_style_toml, alloc)
	defer scenario_destroy(&sc2)
	defer delete(m2, alloc)
	testing.expect_value(t, e2, Runner_Error.None)

	rr2, rerr2 := run_scenario(
		&sc2,
		Run_Options{
			artifacts_root_override       = tmp_dir,
			base_url_override             = base_url,
			existing_browser              = br,
			disable_screenshot_on_failure = true,
		},
		alloc,
	)
	defer run_result_destroy(&rr2)
	testing.expect(t, rerr2 == .Step_Failed && !rr2.passed)
	testing.expect_value(t, rr2.failed_step, 1)
	testing.expect_value(t, rr2.steps[1].error_code, DIAG_X_EXPECT_FAILED)
	testing.expect(t, strings.contains(rr2.steps[1].error_msg, `display="grid"`))
	testing.expect(t, strings.contains(rr2.steps[1].error_msg, `got "flex"`))

	// 3. Crisp X9474 failure on element no_overflow (axis=y) and document no_overflow (axis=x)!
	fail_ov_el_toml := `
name = "overflow-element-fail"

[[steps]]
action = "goto"
url = "/"

[[steps]]
action = "expect"
assert = "no_overflow"
selector = "#ov-box"
axis = "y"
timeout_ms = 200
`
	sc3, m3, e3 := parse_scenario_toml(fail_ov_el_toml, alloc)
	defer scenario_destroy(&sc3)
	defer delete(m3, alloc)
	testing.expect_value(t, e3, Runner_Error.None)

	rr3, rerr3 := run_scenario(
		&sc3,
		Run_Options{
			artifacts_root_override       = tmp_dir,
			base_url_override             = base_url,
			existing_browser              = br,
			disable_screenshot_on_failure = true,
		},
		alloc,
	)
	defer run_result_destroy(&rr3)
	testing.expect(t, rerr3 == .Step_Failed && !rr3.passed)
	testing.expect_value(t, rr3.failed_step, 1)
	testing.expect_value(t, rr3.steps[1].error_code, DIAG_X_EXPECT_FAILED)
	testing.expect(t, strings.contains(rr3.steps[1].error_msg, "scrollHeight="))

	fail_ov_doc_toml := `
name = "overflow-doc-fail"

[[steps]]
action = "goto"
url = "/wide"

[[steps]]
action = "expect"
assert = "no_overflow"
timeout_ms = 200
`
	sc4, m4, e4 := parse_scenario_toml(fail_ov_doc_toml, alloc)
	defer scenario_destroy(&sc4)
	defer delete(m4, alloc)
	testing.expect_value(t, e4, Runner_Error.None)

	rr4, rerr4 := run_scenario(
		&sc4,
		Run_Options{
			artifacts_root_override       = tmp_dir,
			base_url_override             = base_url,
			existing_browser              = br,
			disable_screenshot_on_failure = true,
		},
		alloc,
	)
	defer run_result_destroy(&rr4)
	testing.expect(t, rerr4 == .Step_Failed && !rr4.passed)
	testing.expect_value(t, rr4.failed_step, 1)
	testing.expect_value(t, rr4.steps[1].error_code, DIAG_X_EXPECT_FAILED)
	testing.expect(t, strings.contains(rr4.steps[1].error_msg, "scrollWidth="))

	// 4. RT-3 P0-1: `expect style` & `expect no_overflow` with `negate = true` MUST FAIL with X9474
	//    on a missing selector (never flip missing-element to PASS!), while existing-element negation
	//    and `expect visible` with `negate = true` on missing selector still PASS!
	neg_missing_style_toml := `
name = "negate-missing-style"

[[steps]]
action = "goto"
url = "/"

[[steps]]
action = "expect"
assert = "style"
selector = "#missing"
prop = "display"
value = "flex"
negate = true
timeout_ms = 200
`
	sc5, m5, e5 := parse_scenario_toml(neg_missing_style_toml, alloc)
	defer scenario_destroy(&sc5)
	defer delete(m5, alloc)
	testing.expect_value(t, e5, Runner_Error.None)

	rr5, rerr5 := run_scenario(
		&sc5,
		Run_Options{
			artifacts_root_override       = tmp_dir,
			base_url_override             = base_url,
			existing_browser              = br,
			disable_screenshot_on_failure = true,
		},
		alloc,
	)
	defer run_result_destroy(&rr5)
	testing.expect(t, rerr5 == .Step_Failed && !rr5.passed)
	testing.expect_value(t, rr5.failed_step, 1)
	testing.expect_value(t, rr5.steps[1].error_code, DIAG_X_EXPECT_FAILED)
	testing.expect(t, strings.contains(rr5.steps[1].error_msg, "not found"))

	neg_missing_ov_toml := `
name = "negate-missing-no-overflow"

[[steps]]
action = "goto"
url = "/"

[[steps]]
action = "expect"
assert = "no_overflow"
selector = "#missing"
negate = true
timeout_ms = 200
`
	sc6, m6, e6 := parse_scenario_toml(neg_missing_ov_toml, alloc)
	defer scenario_destroy(&sc6)
	defer delete(m6, alloc)
	testing.expect_value(t, e6, Runner_Error.None)

	rr6, rerr6 := run_scenario(
		&sc6,
		Run_Options{
			artifacts_root_override       = tmp_dir,
			base_url_override             = base_url,
			existing_browser              = br,
			disable_screenshot_on_failure = true,
		},
		alloc,
	)
	defer run_result_destroy(&rr6)
	testing.expect(t, rerr6 == .Step_Failed && !rr6.passed)
	testing.expect_value(t, rr6.failed_step, 1)
	testing.expect_value(t, rr6.steps[1].error_code, DIAG_X_EXPECT_FAILED)
	testing.expect(t, strings.contains(rr6.steps[1].error_msg, "not found"))

	// Present element with different style + negate=true PASSES; missing element + visible + negate=true PASSES!
	neg_valid_toml := `
name = "negate-valid-cases"

[[steps]]
action = "goto"
url = "/"

[[steps]]
action = "expect"
assert = "style"
selector = "#card"
prop = "display"
value = "grid"
negate = true
timeout_ms = 500

[[steps]]
action = "expect"
assert = "visible"
selector = "#missing"
negate = true
timeout_ms = 500
`
	sc7, m7, e7 := parse_scenario_toml(neg_valid_toml, alloc)
	defer scenario_destroy(&sc7)
	defer delete(m7, alloc)
	testing.expect_value(t, e7, Runner_Error.None)

	rr7, rerr7 := run_scenario(
		&sc7,
		Run_Options{
			artifacts_root_override       = tmp_dir,
			base_url_override             = base_url,
			existing_browser              = br,
			disable_screenshot_on_failure = true,
		},
		alloc,
	)
	defer run_result_destroy(&rr7)
	testing.expectf(t, rerr7 == .None && rr7.passed, "expected valid negated expects to pass, got code=%s detail=%s", rr7.error_code, rr7.error_detail)
}


@(test)
test_dsl_mock_passthrough_and_step_hooks_default :: proc(t: ^testing.T) {
	alloc := context.allocator

	toml_src := `
name = "passthrough-race"

[[steps]]
action = "mock"
url = "*/api/search?q=first"
method = "GET"
delay_ms = 400
times = 1
passthrough = true

[[steps]]
action = "goto"
url = "http://127.0.0.1:3000/"
`
	sc, msg, err := parse_scenario_toml(toml_src, alloc)
	defer scenario_destroy(&sc)
	defer delete(msg, alloc)
	testing.expect_value(t, err, Runner_Error.None)
	testing.expect_value(t, len(sc.steps), 2)
	testing.expect(t, sc.steps[0].passthrough)
	testing.expect_value(t, sc.steps[0].delay_ms, 400)
	testing.expect_value(t, sc.steps[0].times, 1)

	json_src := `[{"action":"mock","url":"*/api/x","delay_ms":200,"passthrough":true}]`
	sc2, msg2, err2 := parse_scenario_json(json_src, alloc)
	defer scenario_destroy(&sc2)
	defer delete(msg2, alloc)
	testing.expect_value(t, err2, Runner_Error.None)
	testing.expect(t, sc2.steps[0].passthrough)

	// Invalid type for passthrough rejected with X9472!
	_, bmsg, berr := parse_scenario_toml("[[steps]]\naction = \"mock\"\nurl = \"*/a\"\npassthrough = \"yes\"\n", alloc)
	defer delete(bmsg, alloc)
	testing.expect_value(t, berr, Runner_Error.Validation_Error)
	testing.expect(t, strings.contains(bmsg, DIAG_X_DSL_TYPE_MISMATCH))

	// Zero-overhead default: Run_Options.step_hooks defaults to nil.
	def_opts: Run_Options
	testing.expect(t, def_opts.step_hooks == nil)
}

@(test)
test_dsl_drag_relative_and_validation :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. Valid TOML drag steps: target, to alias, relative dx/dy, single-axis, button & steps options.
	toml_src := `
name = "drag-variants"

[[steps]]
action = "drag"
selector = "#src"
target = "#dst"

[[steps]]
action = "drag"
selector = "#src2"
to = "#dst2"
button = "left"
steps = 12

[[steps]]
action = "drag"
selector = "canvas"
dx = 120
dy = -40

[[steps]]
action = "drag"
selector = "canvas"
dx = 80.5
button = "right"
steps = 15

[[steps]]
action = "drag"
selector = "canvas"
dy = -60
button = "middle"
steps = 1
`
	sc, msg, err := parse_scenario_toml(toml_src, alloc)
	defer scenario_destroy(&sc)
	defer delete(msg, alloc)
	testing.expectf(t, err == .None, "expected valid drag TOML, got err=%v msg=%q", err, msg)
	testing.expect_value(t, len(sc.steps), 5)
	if len(sc.steps) == 5 {
		testing.expect_value(t, sc.steps[0].target, "#dst")
		testing.expect_value(t, sc.steps[1].target, "#dst2")
		testing.expect_value(t, sc.steps[1].button, "left")
		testing.expect_value(t, sc.steps[1].drag_steps, 12)
		testing.expect(t, sc.steps[1].has_drag_steps)

		testing.expect_value(t, sc.steps[2].target, "")
		testing.expect_value(t, sc.steps[2].dx, f64(120))
		testing.expect_value(t, sc.steps[2].dy, f64(-40))
		testing.expect(t, sc.steps[2].has_dx && sc.steps[2].has_dy)

		testing.expect_value(t, sc.steps[3].dx, f64(80.5))
		testing.expect_value(t, sc.steps[3].dy, f64(0))
		testing.expect_value(t, sc.steps[3].button, "right")
		testing.expect_value(t, sc.steps[3].drag_steps, 15)

		testing.expect_value(t, sc.steps[4].dx, f64(0))
		testing.expect_value(t, sc.steps[4].dy, f64(-60))
		testing.expect_value(t, sc.steps[4].button, "middle")
		testing.expect_value(t, sc.steps[4].drag_steps, 1)
	}

	// 2. Valid JSON drag steps (including `to` alias and relative `dx`/`dy`).
	json_src := `[
		{"action":"drag","selector":"#a","to":"#b"},
		{"action":"drag","selector":"canvas","dx":150,"dy":-25,"button":"right","steps":20}
	]`
	scj, msgj, errj := parse_scenario_json(json_src, alloc)
	defer scenario_destroy(&scj)
	defer delete(msgj, alloc)
	testing.expectf(t, errj == .None, "expected valid drag JSON, got err=%v msg=%q", errj, msgj)
	testing.expect_value(t, len(scj.steps), 2)
	if len(scj.steps) == 2 {
		testing.expect_value(t, scj.steps[0].target, "#b")
		testing.expect_value(t, scj.steps[1].dx, f64(150))
		testing.expect_value(t, scj.steps[1].dy, f64(-25))
		testing.expect_value(t, scj.steps[1].button, "right")
		testing.expect_value(t, scj.steps[1].drag_steps, 20)
	}

	// 3. Invalid drag cases MUST fail strictly with Validation_Error + X9473 in BOTH JSON & TOML.
	bad_json_cases := [?]string{
		`[{"action":"drag","dx":100}]`,                                           // missing selector
		`[{"action":"drag","selector":"canvas"}]`,                                // neither target/to nor dx/dy
		`[{"action":"drag","selector":"canvas","target":"#dst","dx":100}]`,       // both target and dx
		`[{"action":"drag","selector":"canvas","target":"#dst","dx":0}]`,         // both target and dx=0
		`[{"action":"drag","selector":"canvas","to":"#dst","dy":-20}]`,           // both to and dy
		`[{"action":"drag","selector":"canvas","target":"#a","to":"#b"}]`,        // both target and to
		`[{"action":"drag","selector":"canvas","dx":0,"dy":0}]`,                  // zero offset
		`[{"action":"drag","selector":"canvas","dx":0}]`,                         // zero single-axis offset
		`[{"action":"drag","selector":"canvas","dx":200000}]`,                    // out of range
		`[{"action":"drag","selector":"canvas","dx":100,"button":"side"}]`,       // invalid button
		`[{"action":"drag","selector":"canvas","dx":100,"steps":0}]`,             // zero steps
		`[{"action":"drag","selector":"canvas","dx":100,"steps":-3}]`,            // negative steps
		`[{"action":"drag","selector":"canvas","dx":100,"steps":201}]`,           // excessive steps
		`[{"action":"click","selector":"#btn","to":"#other"}]`,                   // to on non-drag
		`[{"action":"click","selector":"#btn","button":"right"}]`,                // button on non-drag
		`[{"action":"click","selector":"#btn","steps":10}]`,                      // steps on non-drag
	}
	for bc in bad_json_cases {
		_, bmsg, berr := parse_scenario_json(bc, alloc)
		testing.expectf(t, berr == .Validation_Error, "expected Validation_Error for %s, got %v (%q)", bc, berr, bmsg)
		testing.expectf(t, strings.contains(bmsg, DIAG_X_DSL_VALIDATION), "expected X9473 for %s, got %q", bc, bmsg)
		delete(bmsg, alloc)
	}

	bad_toml_cases := [?]string{
		"[[steps]]\naction = \"drag\"\nselector = \"canvas\"\ntarget = \"#dst\"\ndx = 50\n",
		"[[steps]]\naction = \"drag\"\nselector = \"canvas\"\nto = \"#dst\"\ntarget = \"#dst2\"\n",
		"[[steps]]\naction = \"drag\"\nselector = \"canvas\"\ndx = 0\ndy = 0\n",
		"[[steps]]\naction = \"drag\"\nselector = \"canvas\"\ndx = 100\nbutton = \"extra\"\n",
		"[[steps]]\naction = \"drag\"\nselector = \"canvas\"\ndx = 100\nsteps = -1\n",
		"[[steps]]\naction = \"click\"\nselector = \"#x\"\nto = \"#y\"\n",
	}
	for bt in bad_toml_cases {
		_, bmsg, berr := parse_scenario_toml(bt, alloc)
		testing.expectf(t, berr == .Validation_Error, "expected Validation_Error for TOML %q, got %v (%q)", bt, berr, bmsg)
		testing.expectf(t, strings.contains(bmsg, DIAG_X_DSL_VALIDATION), "expected X9473 for TOML %q, got %q", bt, bmsg)
		delete(bmsg, alloc)
	}
}
