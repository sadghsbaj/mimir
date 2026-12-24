package mimir_cli

import "core:fmt"
import "core:log"
import "core:mem"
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
import chaos "mimir_browser:chaos"
import bproc "mimir_browser:proc"
import config "../config"
import json "../json"

@(private = "file")
_Chaos_CLI_Capture :: struct {
	code:   Exit_Code,
	stdout: string,
	stderr: string,
	out_sb: strings.Builder,
	err_sb: strings.Builder,
}

@(private = "file", require_results)
_chaos_cli_run :: proc(args: []string, cwd: string, allocator: mem.Allocator) -> _Chaos_CLI_Capture {
	cap: _Chaos_CLI_Capture
	strings.builder_init(&cap.out_sb, allocator)
	strings.builder_init(&cap.err_sb, allocator)
	io_ctx := Run_IO{
		stdout = strings.to_writer(&cap.out_sb),
		stderr = strings.to_writer(&cap.err_sb),
		cwd    = cwd,
	}
	cap.code = run(args, io_ctx, allocator)
	cap.stdout = strings.to_string(cap.out_sb)
	cap.stderr = strings.to_string(cap.err_sb)
	return cap
}

@(private = "file")
_chaos_cli_capture_destroy :: proc(cap: ^_Chaos_CLI_Capture) {
	strings.builder_destroy(&cap.out_sb)
	strings.builder_destroy(&cap.err_sb)
	cap^ = {}
}

@(private = "file")
_assert_valid_jsonl_lines :: proc(t: ^testing.T, raw: string, allocator: mem.Allocator) -> int {
	trimmed := strings.trim_space(raw)
	testing.expect(t, len(trimmed) > 0)
	if len(trimmed) == 0 {
		return 0
	}
	a: arena.Arena
	testing.expect_value(t, arena.init(&a, {mode = .Growing_VM, reserve_size = 256 * mem.Kilobyte}), nil)
	defer arena.destroy(&a)

	lines := strings.split(trimmed, "\n", allocator)
	defer delete(lines, allocator)
	for ln in lines {
		arena.reset(&a)
		sf := source.Source_File{text = ln}
		pr := json.parse(&a, &sf, nil, json.JSON_OPTIONS_STRICT)
		testing.expectf(t, !pr.has_errors && pr.doc != nil && pr.doc.has_root, "invalid RFC 8259 JSONL line: %q", ln)
	}
	return len(lines)
}

@(test)
test_cli_chaos_help_flags_and_replay_not_found :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, tmp_err := os.make_directory_temp("", "mimir-cli-chaos-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	// 1. `mimir test chaos --help`
	{
		c := _chaos_cli_run({"test", "chaos", "--help"}, tmp_dir, alloc)
		defer _chaos_cli_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, "usage: mimir test chaos"))
		testing.expect(t, strings.contains(c.stdout, "--seed"))
		testing.expect(t, strings.contains(c.stdout, "--replay"))
	}

	// 2. `mimir test e2e --help` documents `--chaos`, `--seed`, `--replay`, `--no-shrink`
	{
		c := _chaos_cli_run({"test", "e2e", "--help"}, tmp_dir, alloc)
		defer _chaos_cli_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, "--chaos"))
		testing.expect(t, strings.contains(c.stdout, "--seed"))
		testing.expect(t, strings.contains(c.stdout, "--replay"))
		testing.expect(t, strings.contains(c.stdout, "--no-shrink"))
	}

	// 3. Invalid flags return Usage_Or_Config (exit 2)
	{
		c1 := _chaos_cli_run({"test", "chaos", "--seed", "not-a-seed"}, tmp_dir, alloc)
		defer _chaos_cli_capture_destroy(&c1)
		testing.expect_value(t, c1.code, Exit_Code.Usage_Or_Config)

		c2 := _chaos_cli_run({"test", "chaos", "--profile", "bogus"}, tmp_dir, alloc)
		defer _chaos_cli_capture_destroy(&c2)
		testing.expect_value(t, c2.code, Exit_Code.Usage_Or_Config)

		c3 := _chaos_cli_run({"test", "chaos", "--time", "0s"}, tmp_dir, alloc)
		defer _chaos_cli_capture_destroy(&c3)
		testing.expect_value(t, c3.code, Exit_Code.Usage_Or_Config)

		c4 := _chaos_cli_run({"test", "e2e", "--chaos=bogus"}, tmp_dir, alloc)
		defer _chaos_cli_capture_destroy(&c4)
		testing.expect_value(t, c4.code, Exit_Code.Usage_Or_Config)
	}

	// 4. `--replay <missing>` returns X9488 + exit 2 in both text and JSONL!
	{
		c_txt := _chaos_cli_run({"test", "e2e", "--replay", "0xdeadbeef"}, tmp_dir, alloc)
		defer _chaos_cli_capture_destroy(&c_txt)
		testing.expect_value(t, c_txt.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, strings.contains(c_txt.stderr, chaos.DIAG_X_CHAOS_REPRO_NOT_FOUND))

		c_json := _chaos_cli_run({"test", "chaos", "--replay", "0xdeadbeef", "--json"}, tmp_dir, alloc)
		defer _chaos_cli_capture_destroy(&c_json)
		testing.expect_value(t, c_json.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, _assert_valid_jsonl_lines(t, c_json.stdout, alloc) == 1)
		testing.expect(t, strings.contains(c_json.stdout, chaos.DIAG_X_CHAOS_REPRO_NOT_FOUND))
		testing.expect(t, strings.contains(c_json.stdout, `"type":"chaos_error"`))
	}

	// 5. Missing URL without mimir.toml returns exit 2
	{
		c_nourl := _chaos_cli_run({"test", "chaos", "--json"}, tmp_dir, alloc)
		defer _chaos_cli_capture_destroy(&c_nourl)
		testing.expect_value(t, c_nourl.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, _assert_valid_jsonl_lines(t, c_nourl.stdout, alloc) == 1)
	}
}

@(private = "file")
_CLI_Chaos_Server :: struct {
	listen_sock: net.TCP_Socket,
	port:        int,
	stop:        bool,
	th:          ^thread.Thread,
	allocator:   mem.Allocator,
}

@(private = "file")
_cli_chaos_server_proc :: proc(t: ^thread.Thread) {
	srv := (^_CLI_Chaos_Server)(t.data)
	alloc := srv.allocator
	buf: [4096]u8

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
		first := req
		if nl := strings.index(req, "\r\n"); nl >= 0 {
			first = req[:nl]
		}
		parts := strings.split(first, " ", alloc)
		path := parts[1] if len(parts) > 1 else "/"
		delete(parts, alloc)

		body := ""
		ctype := "text/html; charset=utf-8"
		if path == "/clean" {
			body = `<!doctype html><html><body><h1>OK</h1><button id="ok-btn" onclick="document.getElementById('out').textContent='done'">Go</button><div id="out">init</div></body></html>`
		} else if path == "/xss" {
			body = `<!doctype html><html><body><h1>XSS</h1><input id="inp" type="text"><button id="go" onclick="document.getElementById('out').innerHTML=document.getElementById('inp').value">Go</button><div id="out"></div></body></html>`
		} else if path == "/crash" {
			body = `<!doctype html><html><body><h1>Crash</h1><button id="boom" onclick="setTimeout(()=>{throw new Error('cli_boom')},5)">Boom</button></body></html>`
		} else {
			body = `<!doctype html><html><body>not found</body></html>`
		}
		resp := fmt.aprintf(
			"HTTP/1.1 200 OK\r\nContent-Type: %s\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s",
			ctype,
			len(body),
			body,
			allocator = alloc,
		)
		_, _ = net.send_tcp(client, transmute([]u8)resp)
		delete(resp, alloc)
		net.close(client)
	}
}

@(test)
test_cli_e2e_chaos_and_explorer_live_and_zero_regression :: proc(t: ^testing.T) {
	alloc := context.allocator

	disc, derr := bproc.discover_browser({}, alloc)
	defer bproc.discover_result_destroy(&disc)
	if derr != .None {
		log.infof("skipping live CLI chaos test: %s", disc.error_msg)
		return
	}

	ep := net.Endpoint{address = net.IP4_Loopback, port = 0}
	sock, lerr := net.listen_tcp(ep)
	testing.expect_value(t, lerr, nil)
	if lerr != nil {
		return
	}
	_ = net.set_option(sock, .Receive_Timeout, 100 * time.Millisecond)
	bound, berr := net.bound_endpoint(sock)
	testing.expect_value(t, berr, nil)
	if berr != nil {
		net.close(sock)
		return
	}

	srv := _CLI_Chaos_Server{listen_sock = sock, port = bound.port, allocator = alloc}
	th := thread.create(_cli_chaos_server_proc)
	th.data = &srv
	srv.th = th
	thread.start(th)
	defer {
		sync.atomic_store_explicit(&srv.stop, true, .Release)
		thread.join(th)
		thread.destroy(th)
		net.close(sock)
	}

	tmp_dir, tmp_err := os.make_directory_temp("", "mimir-cli-chaos-live-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	base_url := fmt.aprintf("http://127.0.0.1:%d", srv.port, allocator = alloc)
	defer delete(base_url, alloc)

	// Write a clean scenario and a buggy XSS scenario.
	clean_sc_path, _ := filepath.join({tmp_dir, "clean.e2e.toml"}, alloc)
	defer delete(clean_sc_path, alloc)
	clean_sc_src := fmt.aprintf(
		"name = \"clean\"\nbase_url = %q\n[[steps]]\naction = \"goto\"\nurl = \"/clean\"\n[[steps]]\naction = \"click\"\nselector = \"#ok-btn\"\n[[steps]]\naction = \"expect\"\nselector = \"#out\"\nassert = \"text\"\ntext = \"done\"\n",
		base_url,
		allocator = alloc,
	)
	defer delete(clean_sc_src, alloc)
	testing.expect_value(t, os.write_entire_file(clean_sc_path, transmute([]u8)clean_sc_src), nil)

	xss_sc_path, _ := filepath.join({tmp_dir, "xss.e2e.toml"}, alloc)
	defer delete(xss_sc_path, alloc)
	xss_sc_src := fmt.aprintf(
		"name = \"xss\"\nbase_url = %q\n[[steps]]\naction = \"goto\"\nurl = \"/xss\"\n[[steps]]\naction = \"fill\"\nselector = \"#inp\"\nvalue = \"safe\"\n[[steps]]\naction = \"click\"\nselector = \"#go\"\n",
		base_url,
		allocator = alloc,
	)
	defer delete(xss_sc_src, alloc)
	testing.expect_value(t, os.write_entire_file(xss_sc_path, transmute([]u8)xss_sc_src), nil)

	// 1. Normal `mimir test e2e clean.e2e.toml` passes with zero regression!
	{
		c := _chaos_cli_run({"test", "e2e", clean_sc_path, "--browser", disc.path}, tmp_dir, alloc)
		defer _chaos_cli_capture_destroy(&c)
		testing.expectf(t, c.code == .Ok, "normal e2e regressed: stdout=%q stderr=%q", c.stdout, c.stderr)
		testing.expect(t, strings.contains(c.stdout, "PASS"))
	}

	// 2. `--chaos` flag alone does NOT eat positional `.e2e.toml` path, detects XSS X9482 in JSONL, writes repro!
	{
		c := _chaos_cli_run({"test", "e2e", "--chaos", xss_sc_path, "--seed", "0x7777", "--json", "--browser", disc.path}, tmp_dir, alloc)
		defer _chaos_cli_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		testing.expect(t, _assert_valid_jsonl_lines(t, c.stdout, alloc) >= 2)
		testing.expect(t, strings.contains(c.stdout, chaos.DIAG_X_CHAOS_XSS))
		testing.expect(t, strings.contains(c.stdout, `"type":"chaos_finding"`))
		testing.expect(t, strings.contains(c.stdout, `"type":"chaos_summary"`))
	}

	// 3. `mimir test e2e --replay 0x7777 --json` replays saved repro by seed and reproduces X9482 (exit 1)!
	{
		c := _chaos_cli_run({"test", "e2e", "--replay", "0x7777", "--json", "--browser", disc.path}, tmp_dir, alloc)
		defer _chaos_cli_capture_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		testing.expect(t, _assert_valid_jsonl_lines(t, c.stdout, alloc) >= 2)
		testing.expect(t, strings.contains(c.stdout, chaos.DIAG_X_CHAOS_XSS))
	}

	// 4. `mimir test chaos <url>` on clean page exits 0, on crash page exits 1 with X9480!
	{
		clean_url := fmt.aprintf("%s/clean", base_url, allocator = alloc)
		defer delete(clean_url, alloc)
		c_ok := _chaos_cli_run({"test", "chaos", clean_url, "--steps", "5", "--seed", "0x8888", "--json", "--browser", disc.path}, tmp_dir, alloc)
		defer _chaos_cli_capture_destroy(&c_ok)
		testing.expectf(t, c_ok.code == .Ok, "expected clean explorer exit 0, got %v stdout=%q stderr=%q", c_ok.code, c_ok.stdout, c_ok.stderr)
		testing.expect(t, _assert_valid_jsonl_lines(t, c_ok.stdout, alloc) == 1)
		testing.expect(t, strings.contains(c_ok.stdout, `"passed":true`))

		crash_url := fmt.aprintf("%s/crash", base_url, allocator = alloc)
		defer delete(crash_url, alloc)
		c_fail := _chaos_cli_run({"test", "chaos", crash_url, "--steps", "6", "--seed", "0x9999", "--json", "--browser", disc.path}, tmp_dir, alloc)
		defer _chaos_cli_capture_destroy(&c_fail)
		testing.expect_value(t, c_fail.code, Exit_Code.Diag_Error)
		testing.expect(t, _assert_valid_jsonl_lines(t, c_fail.stdout, alloc) >= 2)
		testing.expect(t, strings.contains(c_fail.stdout, chaos.DIAG_X_CHAOS_EXCEPTION))
	}

	// 5. End-to-end `[test.e2e.chaos]` config loading & CLI `--chaos=` precedence:
	//    mimir.toml sets `profiles = ["double-click"]` (no `input-edge`), so `--chaos xss.e2e.toml` passes,
	//    while explicit `--chaos=input-edge` overrides config and catches X9482!
	{
		cfg_dir, cdir_err := os.make_directory_temp("", "mimir-cli-chaos-cfg-live-*", alloc)
		testing.expect_value(t, cdir_err, nil)
		defer {
			_ = os.remove_all(cfg_dir)
			delete(cfg_dir, alloc)
		}
		mimir_toml_path, _ := filepath.join({cfg_dir, "mimir.toml"}, alloc)
		defer delete(mimir_toml_path, alloc)
		mimir_toml_src := `[workspace]
include = ["src/**"]
ignore = [".git/**"]
respect_gitignore = true
threads = 0

[test.e2e.chaos]
profiles = ["double-click"]
steps = 4
hold_ms = 200
duplicate_post = "warn"
duplicate_post_window_ms = 120
`
		testing.expect_value(t, os.write_entire_file(mimir_toml_path, transmute([]u8)mimir_toml_src), nil)

		c_cfg := _chaos_cli_run({"test", "e2e", "--chaos", xss_sc_path, "--seed", "0x7777", "--json", "--browser", disc.path}, cfg_dir, alloc)
		defer _chaos_cli_capture_destroy(&c_cfg)
		testing.expectf(t, c_cfg.code == .Ok, "config profiles=['double-click'] should skip input-edge XSS, got %v stdout=%q stderr=%q", c_cfg.code, c_cfg.stdout, c_cfg.stderr)

		c_cli := _chaos_cli_run({"test", "e2e", "--chaos=input-edge", xss_sc_path, "--seed", "0x7777", "--json", "--browser", disc.path}, cfg_dir, alloc)
		defer _chaos_cli_capture_destroy(&c_cli)
		testing.expect_value(t, c_cli.code, Exit_Code.Diag_Error)
		testing.expect(t, strings.contains(c_cli.stdout, chaos.DIAG_X_CHAOS_XSS))
	}
}

@(test)
test_cli_chaos_config_loading_and_precedence :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, tmp_err := os.make_directory_temp("", "mimir-cli-chaos-cfg-*", alloc)
	testing.expect_value(t, tmp_err, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	// 1. `mimir help test` documents `chaos` and `e2e` `--chaos`, and `mimir schema test.e2e.chaos` succeeds.
	{
		ch := _chaos_cli_run({"help", "test"}, tmp_dir, alloc)
		defer _chaos_cli_capture_destroy(&ch)
		testing.expect_value(t, ch.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(ch.stdout, "chaos"))
		testing.expect(t, strings.contains(ch.stdout, "--chaos"))

		cs := _chaos_cli_run({"schema", "test.e2e.chaos"}, tmp_dir, alloc)
		defer _chaos_cli_capture_destroy(&cs)
		testing.expect_value(t, cs.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(cs.stdout, "[test.e2e.chaos]"))
		testing.expect(t, strings.contains(cs.stdout, "duplicate_post_window_ms"))
	}

	// 2. Write a valid mimir.toml with custom [test.e2e.chaos] and verify config loading + CLI flag precedence.
	cfg_path, _ := filepath.join({tmp_dir, "mimir.toml"}, alloc)
	defer delete(cfg_path, alloc)
	valid_toml := `[workspace]
include = ["src/**"]
ignore = [".git/**"]
respect_gitignore = true
threads = 0

[test.e2e]
url = "http://127.0.0.1:4173"

[test.e2e.chaos]
profiles = ["double-click", "network-503"]
steps = 22
hold_ms = 850
duplicate_post = "error"
duplicate_post_window_ms = 320
ignore_selectors = [".danger", "[data-skip]"]
ignore_duplicate_post_urls = ["/api/telemetry"]
`
	testing.expect_value(t, os.write_entire_file(cfg_path, transmute([]u8)valid_toml), nil)

	out_sb, err_sb: strings.Builder
	strings.builder_init(&out_sb, alloc)
	strings.builder_init(&err_sb, alloc)
	defer strings.builder_destroy(&out_sb)
	defer strings.builder_destroy(&err_sb)
	io_ctx := Run_IO{
		stdout = strings.to_writer(&out_sb),
		stderr = strings.to_writer(&err_sb),
		cwd    = tmp_dir,
	}

	cfg, has_disk_cfg, cfg_code := _load_test_cli_config("", tmp_dir, false, io_ctx, alloc)
	defer config.config_destroy(&cfg)
	testing.expect_value(t, cfg_code, Exit_Code.Ok)
	testing.expect(t, has_disk_cfg)
	testing.expect(t, cfg.test.e2e.has_chaos)

	// 2a. Config defaults apply when CLI flags are omitted.
	merged_default := _merge_chaos_ignore_selectors(cfg.test.e2e.chaos.ignore_selectors, nil, alloc)
	defer delete(merged_default, alloc)
	opts_from_cfg := _apply_chaos_config_to_options(
		chaos.Chaos_Options{},
		cfg.test.e2e.chaos,
		has_disk_cfg,
		false,
		chaos.DEFAULT_CHAOS_PROFILES,
		false,
		0,
		merged_default,
	)
	testing.expect_value(t, opts_from_cfg.profiles, chaos.Chaos_Profile_Set{.Double_Click, .Network_503})
	testing.expect_value(t, opts_from_cfg.max_steps, 22)
	testing.expect_value(t, opts_from_cfg.network_hold_ms, 850)
	testing.expect_value(t, opts_from_cfg.duplicate_post_policy, chaos.Duplicate_Post_Policy.Error)
	testing.expect_value(t, opts_from_cfg.duplicate_post_window_ms, 320)
	testing.expect_value(t, len(opts_from_cfg.ignore_selectors), 2)
	testing.expect_value(t, opts_from_cfg.ignore_selectors[0], ".danger")
	testing.expect_value(t, opts_from_cfg.ignore_selectors[1], "[data-skip]")
	testing.expect_value(t, len(opts_from_cfg.ignore_duplicate_post_urls), 1)
	testing.expect_value(t, opts_from_cfg.ignore_duplicate_post_urls[0], "/api/telemetry")

	// 2b. Explicit CLI flags (--profile, --steps, --ignore-selector) override/extend config cleanly.
	cli_sels := [2]string{".danger", ".cli-extra"}
	merged_cli := _merge_chaos_ignore_selectors(cfg.test.e2e.chaos.ignore_selectors, cli_sels[:], alloc)
	defer delete(merged_cli, alloc)
	opts_override := _apply_chaos_config_to_options(
		chaos.Chaos_Options{},
		cfg.test.e2e.chaos,
		has_disk_cfg,
		true,
		chaos.Chaos_Profile_Set{.Input_Edge, .Interrupt},
		true,
		77,
		merged_cli,
	)
	testing.expect_value(t, opts_override.profiles, chaos.Chaos_Profile_Set{.Input_Edge, .Interrupt})
	testing.expect_value(t, opts_override.max_steps, 77)
	testing.expect_value(t, len(opts_override.ignore_selectors), 3)
	testing.expect_value(t, opts_override.ignore_selectors[0], ".danger")
	testing.expect_value(t, opts_override.ignore_selectors[1], "[data-skip]")
	testing.expect_value(t, opts_override.ignore_selectors[2], ".cli-extra")

	// 3. Invalid [test.e2e.chaos] in mimir.toml fails fast with Diag_Error (exit 1) for both `test chaos` and `test e2e`.
	bad_toml := `[workspace]
include = ["src/**"]
ignore = [".git/**"]
respect_gitignore = true
threads = 0

[test.e2e.chaos]
profiles = ["unknown-profile"]
steps = 999
`
	testing.expect_value(t, os.write_entire_file(cfg_path, transmute([]u8)bad_toml), nil)

	c_bad_chaos := _chaos_cli_run({"test", "chaos", "http://127.0.0.1:4173"}, tmp_dir, alloc)
	defer _chaos_cli_capture_destroy(&c_bad_chaos)
	testing.expect_value(t, c_bad_chaos.code, Exit_Code.Diag_Error)

	c_bad_e2e := _chaos_cli_run({"test", "e2e", "--chaos"}, tmp_dir, alloc)
	defer _chaos_cli_capture_destroy(&c_bad_e2e)
	testing.expect_value(t, c_bad_e2e.code, Exit_Code.Diag_Error)
}

// Regression test for Lab 6 #3: `{port}` only in `start_command` (with static `[test.e2e].url`)
// MUST still mark the chaos repro base_url as ephemeral so repros omit hard-coded ephemeral ports!
@(test)
test_cli_chaos_ephemeral_base_url_detection :: proc(t: ^testing.T) {
	cmd_with_port := [4]string{"node", "server.mjs", "--port", "{port}"}
	cmd_static := [2]string{"node", "server.mjs"}

	// 1. Lab 6 #3 exact config: static url + `{port}` only in start_command -> ephemeral = true!
	testing.expect(t, _is_chaos_base_url_ephemeral(
		has_dev_srv = true,
		dev_srv_ephemeral = true,
		has_cli_url = false,
		cli_url_is_template = false,
		scenario_base_url = "",
		eff_url = "http://127.0.0.1:4173",
		start_command = cmd_with_port[:],
	))
	// Even if dev_srv_ephemeral were false, `{port}` in start_command marks it ephemeral.
	testing.expect(t, _is_chaos_base_url_ephemeral(
		has_dev_srv = true,
		dev_srv_ephemeral = false,
		has_cli_url = false,
		cli_url_is_template = false,
		scenario_base_url = "",
		eff_url = "http://127.0.0.1:4173",
		start_command = cmd_with_port[:],
	))

	// 2. Auto-detect dev server (`url = "auto"`) -> ephemeral = true!
	testing.expect(t, _is_chaos_base_url_ephemeral(
		has_dev_srv = true,
		dev_srv_ephemeral = true,
		has_cli_url = false,
		cli_url_is_template = false,
		scenario_base_url = "",
		eff_url = "auto",
		start_command = cmd_static[:],
	))

	// 3. Static dev server (no `{port}`, static url) -> ephemeral = false (keeps static base_url).
	testing.expect(t, !_is_chaos_base_url_ephemeral(
		has_dev_srv = true,
		dev_srv_ephemeral = false,
		has_cli_url = false,
		cli_url_is_template = false,
		scenario_base_url = "",
		eff_url = "http://127.0.0.1:4173",
		start_command = cmd_static[:],
	))

	// 4. Scenario with explicit static base_url overrides dev server -> ephemeral = false.
	testing.expect(t, !_is_chaos_base_url_ephemeral(
		has_dev_srv = true,
		dev_srv_ephemeral = true,
		has_cli_url = false,
		cli_url_is_template = false,
		scenario_base_url = "http://127.0.0.1:9000",
		eff_url = "http://127.0.0.1:4173",
		start_command = cmd_with_port[:],
	))

	// 5. Scenario with `{port}` template -> ephemeral = true.
	testing.expect(t, _is_chaos_base_url_ephemeral(
		has_dev_srv = true,
		dev_srv_ephemeral = true,
		has_cli_url = false,
		cli_url_is_template = false,
		scenario_base_url = "http://127.0.0.1:{port}",
		eff_url = "http://127.0.0.1:4173",
		start_command = cmd_with_port[:],
	))

	// 6. External server (no managed dev_srv) -> ephemeral = false.
	testing.expect(t, !_is_chaos_base_url_ephemeral(
		has_dev_srv = false,
		dev_srv_ephemeral = false,
		has_cli_url = true,
		cli_url_is_template = false,
		scenario_base_url = "",
		eff_url = "http://127.0.0.1:4173",
		start_command = cmd_with_port[:],
	))
}
