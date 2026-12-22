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
		buf: [1024]u8
		n, _ := net.recv_tcp(sock, buf[:])
		req := string(buf[:max(0, n)])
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
