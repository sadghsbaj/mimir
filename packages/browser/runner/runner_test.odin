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
import bproc "mimir_browser:proc"

@(test)
test_dsl_toml_and_json_parsing_and_validation :: proc(t: ^testing.T) {
	toml_src := `
name = "checkout-flow"
base_url = "http://127.0.0.1:5173"
viewport = "laptop"
timeout_ms = 8000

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
	testing.expect_value(t, len(sc.steps), 6)
	testing.expect_value(t, sc.steps[0].kind, Step_Kind.Goto)
	testing.expect_value(t, sc.steps[1].kind, Step_Kind.Mock)
	testing.expect_value(t, sc.steps[4].expect_kind, Expect_Kind.Text_Contains)

	// Inline --steps JSON array form.
	json_inline := `[
		{"action":"goto","url":"http://127.0.0.1:3000/"},
		{"action":"press","key":"Control+a"},
		{"action":"upload","selector":"#file","files":["a.txt"]},
		{"action":"eval","expr":"1+1"}
	]`
	sc2, msg2, err2 := parse_scenario_json(json_inline, context.allocator)
	defer scenario_destroy(&sc2)
	defer delete(msg2, context.allocator)
	testing.expect_value(t, err2, Runner_Error.None)
	testing.expect_value(t, len(sc2.steps), 4)
	testing.expect_value(t, sc2.steps[2].kind, Step_Kind.Upload)
	testing.expect_value(t, len(sc2.steps[2].files), 1)

	// Invalid action and missing required fields rejected cleanly.
	_, bad_msg1, bad_err1 := parse_scenario_json(`[{"action":"teleport"}]`, context.allocator)
	defer delete(bad_msg1, context.allocator)
	testing.expect_value(t, bad_err1, Runner_Error.Validation_Error)

	_, bad_msg2, bad_err2 := parse_scenario_json(`[{"action":"click"}]`, context.allocator)
	defer delete(bad_msg2, context.allocator)
	testing.expect_value(t, bad_err2, Runner_Error.Validation_Error)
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
	// Oldest (0001..0005) gone; newest (0025) retained.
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

	// create_run_dir creates .gitignore with "*\n".
	rid, rdir, cerr := create_run_dir("", root, 20, context.allocator)
	testing.expect_value(t, cerr, Runner_Error.None)
	defer delete(rid, context.allocator)
	defer delete(rdir, context.allocator)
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
		{index = 0, action = "goto", ok = true, duration_ms = 12.5},
		{
			index              = 1,
			action             = "expect",
			ok                 = false,
			duration_ms        = 105.2,
			error_code         = "Timeout",
			error_msg          = "expected \"hello\"\nnot found",
			failure_screenshot = "/tmp/fail.png",
			failure_snapshot   = "document \"Demo\"\n  button \"Go\" @e1\n",
		},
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
	}

	txt := format_report_text(&rr, context.allocator)
	defer delete(txt, context.allocator)
	testing.expect(t, strings.contains(txt, "FAIL scenario="))
	testing.expect(t, strings.contains(txt, "failure_screenshot=/tmp/fail.png"))

	jsonl := format_report_jsonl(&rr, context.allocator)
	defer delete(jsonl, context.allocator)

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
// LIVE CHROME RUNNER E2E TEST (pass scenario + failure auto-artifacts)
// =============================================================================

@(private = "file")
RUNNER_TEST_HTML :: `<!doctype html>
<html>
<head><meta charset="utf-8"><title>Runner Live App</title></head>
<body>
  <h1>Runner Test</h1>
  <input id="name" placeholder="Your name" />
  <button id="go" onclick="submitName()">Greet</button>
  <div id="out" data-testid="out">ready</div>
  <script>
    function submitName() {
      var v = document.getElementById("name").value;
      console.error("intentional-console-marker");
      setTimeout(function() {
        document.getElementById("out").textContent = "Hello, " + v + "!";
      }, 100);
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
		_, _ = net.recv_tcp(sock, buf[:])
		hdr := fmt.aprintf(
			"HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: %d\r\nConnection: close\r\n\r\n",
			len(RUNNER_TEST_HTML),
			allocator = context.allocator,
		)
		_, _ = net.send_tcp(sock, transmute([]u8)hdr)
		_, _ = net.send_tcp(sock, transmute([]u8)string(RUNNER_TEST_HTML))
		delete(hdr, context.allocator)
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

	// 1. Passing TOML scenario with auto-retrying expect + screenshot + snapshot + eval.
	pass_toml := `
name = "runner-live-pass"

[[steps]]
action = "goto"
url = "/"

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
			browser_opts            = bproc.Chrome_Options{browser_path = disc.path, sandbox = .Auto},
		},
		context.allocator,
	)
	defer run_result_destroy(&res_pass)
	testing.expect_value(t, rerr, Runner_Error.None)
	testing.expect(t, res_pass.passed)
	testing.expect_value(t, res_pass.passed_steps, 6)
	testing.expect(t, os.is_file(res_pass.steps[5].artifact_path))

	// 2. Failing scenario automatically emits failure screenshot + A11y snapshot + console tail!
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
			browser_opts            = bproc.Chrome_Options{browser_path = disc.path, sandbox = .Auto},
		},
		context.allocator,
	)
	defer run_result_destroy(&res_fail)
	testing.expect_value(t, rerr2, Runner_Error.Step_Failed)
	testing.expect(t, !res_fail.passed)
	testing.expect_value(t, res_fail.failed_step, 2)
	testing.expect(t, os.is_file(res_fail.steps[2].failure_screenshot))
	testing.expect(t, len(res_fail.steps[2].failure_snapshot) > 0)
	// Verify console error tail captured "intentional-console-marker".
	saw_console := false
	for ce in res_fail.console_tail {
		if strings.contains(ce.text, "intentional-console-marker") {
			saw_console = true
		}
	}
	testing.expect(t, saw_console)

	// Verify emitted JSONL is 100% strict RFC 8259.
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
