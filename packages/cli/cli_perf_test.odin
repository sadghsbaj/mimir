package mimir_cli

import "core:fmt"
import "core:mem"
import "core:net"
import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:testing"
import "core:thread"
import "core:time"
import "mimir:arena"
import "mimir:source"
import bproc "mimir_browser:proc"
import json "../json"
import perf "../perf"

@(private = "file")
_Perf_CLI_Cap :: struct {
	code:   Exit_Code,
	stdout: string,
	stderr: string,
	out_sb: strings.Builder,
	err_sb: strings.Builder,
}

@(private = "file", require_results)
_perf_cli_run :: proc(args: []string, cwd: string, allocator: mem.Allocator) -> _Perf_CLI_Cap {
	cap: _Perf_CLI_Cap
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
_perf_cli_cap_destroy :: proc(cap: ^_Perf_CLI_Cap) {
	strings.builder_destroy(&cap.out_sb)
	strings.builder_destroy(&cap.err_sb)
	cap^ = {}
}

@(private = "file")
_expect_valid_rfc8259_jsonl :: proc(t: ^testing.T, raw: string) {
	trimmed := strings.trim_space(raw)
	testing.expect(t, len(trimmed) > 0)
	if len(trimmed) == 0 {
		return
	}
	a: arena.Arena
	testing.expect_value(t, arena.init(&a, {mode = .Growing_VM, reserve_size = 512 * mem.Kilobyte}), nil)
	defer arena.destroy(&a)

	lines := strings.split_lines(trimmed, context.allocator)
	defer delete(lines, context.allocator)

	for line in lines {
		l := strings.trim_space(line)
		if len(l) == 0 {
			continue
		}
		arena.reset(&a)
		sf := source.Source_File{text = l}
		pr := json.parse(&a, &sf, nil, json.JSON_OPTIONS_STRICT)
		testing.expectf(t, !pr.has_errors && pr.doc != nil && pr.doc.has_root, "invalid strict RFC 8259 JSONL line: %q", l)
	}
}

@(test)
test_cli_perf_help_and_flag_validation :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, terr := os.make_directory_temp("", "mimir-cli-perf-help-*", alloc)
	testing.expect_value(t, terr, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	// Top-level help & subcommand helps.
	{
		c := _perf_cli_run({"perf", "--help"}, tmp_dir, alloc)
		defer _perf_cli_cap_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, "run"))
		testing.expect(t, strings.contains(c.stdout, "e2e"))
		testing.expect(t, strings.contains(c.stdout, "list"))
		testing.expect(t, strings.contains(c.stdout, "delete"))
	}
	{
		c := _perf_cli_run({"perf", "run", "--help"}, tmp_dir, alloc)
		defer _perf_cli_cap_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, "--save"))
		testing.expect(t, strings.contains(c.stdout, "--compare"))
	}
	{
		c := _perf_cli_run({"perf", "e2e", "--help"}, tmp_dir, alloc)
		defer _perf_cli_cap_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, "--leak"))
		testing.expect(t, strings.contains(c.stdout, "--cpu"))
	}

	// Unknown flag with --json produces valid RFC 8259 JSONL error.
	{
		c := _perf_cli_run({"perf", "run", "--bogus-flag", "--json"}, tmp_dir, alloc)
		defer _perf_cli_cap_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		_expect_valid_rfc8259_jsonl(t, c.stdout)
	}

	// BUG-4B-2: `--threshold NaN` / `Inf` must be rejected with Usage_Or_Config in both `perf run` and `perf e2e`.
	for bad_val in ([3]string{"NaN", "Inf", "-Inf"}) {
		c1 := _perf_cli_run({"perf", "run", "--threshold", bad_val, "--json"}, tmp_dir, alloc)
		defer _perf_cli_cap_destroy(&c1)
		testing.expect_value(t, c1.code, Exit_Code.Usage_Or_Config)
		_expect_valid_rfc8259_jsonl(t, c1.stdout)
		testing.expect(t, strings.contains(c1.stdout, "--threshold"))

		c2 := _perf_cli_run({"perf", "e2e", "--threshold", bad_val, "--json"}, tmp_dir, alloc)
		defer _perf_cli_cap_destroy(&c2)
		testing.expect_value(t, c2.code, Exit_Code.Usage_Or_Config)
		_expect_valid_rfc8259_jsonl(t, c2.stdout)
		testing.expect(t, strings.contains(c2.stdout, "--threshold"))
	}

	// Compare against missing baseline returns Usage_Or_Config with X19207.
	{
		c := _perf_cli_run({"perf", "run", "--compare", "no-such-base", "--json"}, tmp_dir, alloc)
		defer _perf_cli_cap_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		_expect_valid_rfc8259_jsonl(t, c.stdout)
		testing.expect(t, strings.contains(c.stdout, "X19207"))
	}

	// Empty list returns Ok.
	{
		c := _perf_cli_run({"perf", "list"}, tmp_dir, alloc)
		defer _perf_cli_cap_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, "no saved perf baselines"))
	}

	// Delete nonexistent baseline returns Usage_Or_Config with X19207.
	{
		c := _perf_cli_run({"perf", "delete", "missing", "--json"}, tmp_dir, alloc)
		defer _perf_cli_cap_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		_expect_valid_rfc8259_jsonl(t, c.stdout)
		testing.expect(t, strings.contains(c.stdout, "X19207"))
	}
}

@(test)
test_cli_perf_run_save_compare_list_delete_and_fail_gates :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, terr := os.make_directory_temp("", "mimir-cli-perf-run-*", alloc)
	testing.expect_value(t, terr, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	// Create fast benchmark target, save baseline `v1`.
	work_path, _ := os.join_path({tmp_dir, "work.ts"}, alloc)
	defer delete(work_path, alloc)
	fast_js := `export function compute(): number {
	let s = 0;
	for (let i = 0; i < 1500; i++) s = (s + i * 3) | 0;
	return s;
}
`
	testing.expect_value(t, os.write_entire_file(work_path, transmute([]u8)fast_js), nil)

	{
		c := _perf_cli_run(
			{"perf", "work.ts#compute", "--warmup-ms", "30", "--time-ms", "80", "--no-profile", "--no-leak", "--save", "v1", "--json"},
			tmp_dir,
			alloc,
		)
		defer _perf_cli_cap_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		_expect_valid_rfc8259_jsonl(t, c.stdout)
		testing.expect(t, strings.contains(c.stdout, `"type":"perf_bench"`))
		testing.expect(t, strings.contains(c.stdout, `"type":"perf_saved"`))
	}

	// List baselines shows `v1`.
	{
		c := _perf_cli_run({"perf", "list", "--json"}, tmp_dir, alloc)
		defer _perf_cli_cap_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		_expect_valid_rfc8259_jsonl(t, c.stdout)
		testing.expect(t, strings.contains(c.stdout, `"name":"v1"`))
	}

	// Introduce severe regression -> `--compare v1 --fail-on-regression` MUST exit 1 with X19206!
	slow_js := `export function compute(): number {
	let s = 0;
	for (let i = 0; i < 90000; i++) s = (s + i * 3) | 0;
	return s;
}
`
	testing.expect_value(t, os.write_entire_file(work_path, transmute([]u8)slow_js), nil)
	{
		c := _perf_cli_run(
			{"perf", "run", "work.ts#compute", "--warmup-ms", "30", "--time-ms", "80", "--no-profile", "--no-leak", "--compare", "v1", "--fail-on-regression", "--json"},
			tmp_dir,
			alloc,
		)
		defer _perf_cli_cap_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		_expect_valid_rfc8259_jsonl(t, c.stdout)
		testing.expect(t, strings.contains(c.stdout, `"verdict":"SLOWER"`))
		testing.expect(t, strings.contains(c.stdout, `"code":"X19206"`))
	}

	// Delete baseline `v1` -> succeeds, then list is empty.
	{
		c := _perf_cli_run({"perf", "delete", "v1", "--json"}, tmp_dir, alloc)
		defer _perf_cli_cap_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		_expect_valid_rfc8259_jsonl(t, c.stdout)
		testing.expect(t, strings.contains(c.stdout, `"type":"perf_deleted"`))
	}

	// Intentional memory leak with `--fail-on-leak` MUST exit 1 with X19205!
	leak_path, _ := os.join_path({tmp_dir, "leaky.ts"}, alloc)
	defer delete(leak_path, alloc)
	leak_js := `const bag: string[][] = [];
export const leaky = {
	warmupMs: 20,
	iterations: 15,
	run() {
		bag.push(new Array(1024).fill("leak-" + Math.random()));
		return bag.length;
	},
};
`
	testing.expect_value(t, os.write_entire_file(leak_path, transmute([]u8)leak_js), nil)
	{
		c := _perf_cli_run(
			{"perf", "leaky.ts#leaky", "--no-profile", "--leak-cycles", "6", "--fail-on-leak", "--json"},
			tmp_dir,
			alloc,
		)
		defer _perf_cli_cap_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		_expect_valid_rfc8259_jsonl(t, c.stdout)
		testing.expect(t, strings.contains(c.stdout, `"code":"X19205"`))
	}
}

@(private = "file")
_CLI_E2E_Srv :: struct {
	listener: net.TCP_Socket,
	port:     int,
	stop:     bool,
	th:       ^thread.Thread,
}

@(private = "file")
_cli_e2e_srv_loop :: proc(th: ^thread.Thread) {
	srv := (^_CLI_E2E_Srv)(th.data)
	body := `<!doctype html><html><head><title>CLI Perf E2E</title></head><body><h1>Hello Mimir Perf</h1></body></html>`
	for !sync.atomic_load_explicit(&srv.stop, .Acquire) {
		sock, _, err := net.accept_tcp(srv.listener)
		if err != nil {
			break
		}
		_ = net.set_option(sock, .Receive_Timeout, 150 * time.Millisecond)
		_ = net.set_option(sock, .Send_Timeout, 1 * time.Second)
		buf: [512]u8
		n, rerr := net.recv_tcp(sock, buf[:])
		if rerr == nil && n > 0 {
			hdr := fmt.aprintf(
				"HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: %d\r\nConnection: close\r\n\r\n",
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
test_cli_perf_e2e_url_json :: proc(t: ^testing.T) {
	alloc := context.allocator

	disc, derr := bproc.discover_browser({}, alloc)
	defer bproc.discover_result_destroy(&disc)
	if derr != .None {
		return
	}

	ep := net.Endpoint{address = net.IP4_Address{127, 0, 0, 1}, port = 0}
	sock, lerr := net.listen_tcp(ep)
	if lerr != nil {
		return
	}
	bound, berr := net.bound_endpoint(sock)
	if berr != nil {
		net.close(sock)
		return
	}
	srv := new(_CLI_E2E_Srv, alloc)
	srv.listener = sock
	srv.port = bound.port
	srv.th = thread.create(_cli_e2e_srv_loop)
	srv.th.data = srv
	thread.start(srv.th)
	defer {
		sync.atomic_store_explicit(&srv.stop, true, .Release)
		_ = net.shutdown(srv.listener, .Both)
		if ws, werr := net.dial_tcp_from_endpoint(
			net.Endpoint{address = net.IP4_Loopback, port = srv.port},
		); werr == nil {
			net.close(ws)
		}
		net.close(srv.listener)
		thread.join(srv.th)
		thread.destroy(srv.th)
		free(srv, alloc)
	}

	tmp_dir, terr := os.make_directory_temp("", "mimir-cli-perf-e2e-*", alloc)
	testing.expect_value(t, terr, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	url := fmt.aprintf("http://127.0.0.1:%d/", srv.port, allocator = alloc)
	defer delete(url, alloc)

	c := _perf_cli_run({"perf", "e2e", "--url", url, "--runs", "1", "--save", "e2e-v1", "--json"}, tmp_dir, alloc)
	defer _perf_cli_cap_destroy(&c)
	testing.expect_value(t, c.code, Exit_Code.Ok)
	_expect_valid_rfc8259_jsonl(t, c.stdout)
	testing.expect(t, strings.contains(c.stdout, `"type":"perf_e2e"`))
	testing.expect(t, strings.contains(c.stdout, `"type":"perf_saved"`))
}

@(test)
test_cli_perf_save_gated_on_compare_and_failures :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, terr := os.make_directory_temp("", "mimir-cli-perf-gate-*", alloc)
	testing.expect_value(t, terr, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	work_path, _ := os.join_path({tmp_dir, "work.ts"}, alloc)
	defer delete(work_path, alloc)
	fast_js := `export function compute(): number {
	let s = 0;
	for (let i = 0; i < 1500; i++) s = (s + i * 3) | 0;
	return s;
}
`
	testing.expect_value(t, os.write_entire_file(work_path, transmute([]u8)fast_js), nil)

	// 1. Save initial fast baseline `v1`.
	{
		c := _perf_cli_run(
			{"perf", "work.ts#compute", "--warmup-ms", "20", "--time-ms", "80", "--no-profile", "--no-leak", "--save", "v1", "--json"},
			tmp_dir,
			alloc,
		)
		defer _perf_cli_cap_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		testing.expect(t, strings.contains(c.stdout, `"type":"perf_saved"`))
	}

	snap_before, berr := perf.store_load_baseline(tmp_dir, ".mimir/cache", "v1", alloc)
	testing.expect_value(t, berr, perf.Store_Error.None)
	orig_p50 := snap_before.records[0].p50_ns if len(snap_before.records) > 0 else 0.0
	perf.baseline_snapshot_destroy(&snap_before)
	testing.expect(t, orig_p50 > 0.0)

	// 2. Introduce severe regression and run `--compare v1 --save v1 --fail-on-regression`.
	// MUST fail AND MUST NOT overwrite `v1`!
	slow_js := `export function compute(): number {
	let s = 0;
	for (let i = 0; i < 90000; i++) s = (s + i * 3) | 0;
	return s;
}
`
	testing.expect_value(t, os.write_entire_file(work_path, transmute([]u8)slow_js), nil)
	{
		c := _perf_cli_run(
			{"perf", "run", "work.ts#compute", "--warmup-ms", "20", "--time-ms", "80", "--no-profile", "--no-leak", "--compare", "v1", "--save", "v1", "--fail-on-regression", "--json"},
			tmp_dir,
			alloc,
		)
		defer _perf_cli_cap_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Diag_Error)
		_expect_valid_rfc8259_jsonl(t, c.stdout)
		testing.expect(t, strings.contains(c.stdout, `"verdict":"SLOWER"`))
		testing.expect(t, !strings.contains(c.stdout, `"type":"perf_saved"`))
	}

	snap_after, aerr := perf.store_load_baseline(tmp_dir, ".mimir/cache", "v1", alloc)
	testing.expect_value(t, aerr, perf.Store_Error.None)
	defer perf.baseline_snapshot_destroy(&snap_after)
	testing.expect_value(t, len(snap_after.records), 1)
	if len(snap_after.records) == 1 {
		testing.expect_value(t, snap_after.records[0].p50_ns, orig_p50)
	}

	// 3. Failing target with `--save partial-never` MUST NOT save baseline!
	{
		c := _perf_cli_run(
			{"perf", "run", "work.ts#compute", "missing.ts#nope", "--warmup-ms", "0", "--iterations", "5", "--no-profile", "--no-leak", "--save", "partial-never", "--json"},
			tmp_dir,
			alloc,
		)
		defer _perf_cli_cap_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		testing.expect(t, !strings.contains(c.stdout, `"type":"perf_saved"`))
	}
	{
		snap_missing, merr := perf.store_load_baseline(tmp_dir, ".mimir/cache", "partial-never", alloc)
		perf.baseline_snapshot_destroy(&snap_missing)
		testing.expect_value(t, merr, perf.Store_Error.Not_Found)
	}

	// 4. Corrupt SQLite store -> `--compare v1` MUST return `.IO_Error` (not `.Usage_Or_Config`).
	db_path, _ := os.join_path({tmp_dir, ".mimir", "cache", "perf", "perf.v1.sqlite"}, alloc)
	defer delete(db_path, alloc)
	testing.expect_value(t, os.write_entire_file(db_path, transmute([]u8)string("not-a-valid-sqlite-file")), nil)
	{
		c := _perf_cli_run({"perf", "run", "--compare", "v1", "--json"}, tmp_dir, alloc)
		defer _perf_cli_cap_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.IO_Error)
		_expect_valid_rfc8259_jsonl(t, c.stdout)
		testing.expect(t, strings.contains(c.stdout, "X19208"))
	}
}

@(test)
test_cli_perf_e2e_config_url_and_template_validation :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, terr := os.make_directory_temp("", "mimir-cli-perf-e2e-cfg-*", alloc)
	testing.expect_value(t, terr, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	// 1. `--url auto` without `start_command` fails early with Usage_Or_Config + X19201.
	{
		c := _perf_cli_run({"perf", "e2e", "--url", "auto", "--json"}, tmp_dir, alloc)
		defer _perf_cli_cap_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		_expect_valid_rfc8259_jsonl(t, c.stdout)
		testing.expect(t, strings.contains(c.stdout, "X19201"))
	}

	// 2. `--url http://127.0.0.1:{port}` without `start_command` fails early with Usage_Or_Config + X19201.
	{
		c := _perf_cli_run({"perf", "e2e", "--url", "http://127.0.0.1:{port}", "--json"}, tmp_dir, alloc)
		defer _perf_cli_cap_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		_expect_valid_rfc8259_jsonl(t, c.stdout)
		testing.expect(t, strings.contains(c.stdout, "X19201"))
	}

	// 3. `[test.e2e].url = "auto"` in mimir.toml without `start_command` fails early with Usage_Or_Config + X19201.
	cfg_path, _ := os.join_path({tmp_dir, "mimir.toml"}, alloc)
	defer delete(cfg_path, alloc)
	auto_cfg := `[workspace]
include = ["src/**"]
ignore = []
respect_gitignore = false
threads = 1
cache_dir = ".mimir/cache"

[test.e2e]
url = "auto"
`
	testing.expect_value(t, os.write_entire_file(cfg_path, transmute([]u8)auto_cfg), nil)
	{
		c := _perf_cli_run({"perf", "e2e", "--json"}, tmp_dir, alloc)
		defer _perf_cli_cap_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		_expect_valid_rfc8259_jsonl(t, c.stdout)
		testing.expect(t, strings.contains(c.stdout, "X19201"))
	}

	// 4. `[test.e2e].url = "http://127.0.0.1:<port>"` WITHOUT `start_command` works both
	//    without a scenario and with a relative-URL scenario!
	disc, derr := bproc.discover_browser({}, alloc)
	defer bproc.discover_result_destroy(&disc)
	if derr != .None {
		return
	}

	ep := net.Endpoint{address = net.IP4_Address{127, 0, 0, 1}, port = 0}
	sock, lerr := net.listen_tcp(ep)
	if lerr != nil {
		return
	}
	bound, berr := net.bound_endpoint(sock)
	if berr != nil {
		net.close(sock)
		return
	}
	srv := new(_CLI_E2E_Srv, alloc)
	srv.listener = sock
	srv.port = bound.port
	srv.th = thread.create(_cli_e2e_srv_loop)
	srv.th.data = srv
	thread.start(srv.th)
	defer {
		sync.atomic_store_explicit(&srv.stop, true, .Release)
		_ = net.shutdown(srv.listener, .Both)
		if ws, werr := net.dial_tcp_from_endpoint(
			net.Endpoint{address = net.IP4_Loopback, port = srv.port},
		); werr == nil {
			net.close(ws)
		}
		net.close(srv.listener)
		thread.join(srv.th)
		thread.destroy(srv.th)
		free(srv, alloc)
	}

	concrete_cfg := fmt.aprintf(`[workspace]
include = ["src/**"]
ignore = []
respect_gitignore = false
threads = 1
cache_dir = ".mimir/cache"

[test.e2e]
url = "http://127.0.0.1:%d"
`, srv.port, allocator = alloc)
	defer delete(concrete_cfg, alloc)
	testing.expect_value(t, os.write_entire_file(cfg_path, transmute([]u8)concrete_cfg), nil)

	// 4a. Direct `mimir perf e2e` using `[test.e2e].url` with no `--url` and no `start_command`.
	{
		c := _perf_cli_run({"perf", "e2e", "--runs", "1", "--json"}, tmp_dir, alloc)
		defer _perf_cli_cap_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		_expect_valid_rfc8259_jsonl(t, c.stdout)
		testing.expect(t, strings.contains(c.stdout, `"type":"perf_e2e"`))
	}

	// 4b. Relative-URL scenario without `base_url` inherits `[test.e2e].url` even when `dev_srv == nil`.
	sc_path, _ := os.join_path({tmp_dir, "rel.e2e.toml"}, alloc)
	defer delete(sc_path, alloc)
	rel_sc := `name = "rel-audit"
[[steps]]
action = "goto"
url = "/"
`
	testing.expect_value(t, os.write_entire_file(sc_path, transmute([]u8)rel_sc), nil)
	{
		c := _perf_cli_run({"perf", "e2e", "rel.e2e.toml", "--runs", "1", "--json"}, tmp_dir, alloc)
		defer _perf_cli_cap_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Ok)
		_expect_valid_rfc8259_jsonl(t, c.stdout)
		testing.expect(t, strings.contains(c.stdout, `"type":"perf_e2e"`))
	}
}

@(test)
test_cli_perf_polyglot_workspace_include_and_owning_pkg_cwd :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, terr := os.make_directory_temp("", "mimir-cli-perf-polyglot-*", alloc)
	testing.expect_value(t, terr, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	// Unreadable `crates/` directory with decoy bench that MUST never be opened.
	crates_dir, _ := os.join_path({tmp_dir, "crates"}, alloc)
	defer delete(crates_dir, alloc)
	testing.expect_value(t, os.make_directory(crates_dir), nil)
	crates_bench, _ := os.join_path({crates_dir, "bad.bench.ts"}, alloc)
	defer delete(crates_bench, alloc)
	testing.expect_value(t, os.write_entire_file(crates_bench, transmute([]u8)string("export function bad() { return 0; }\n")), nil)

	c_crates, _ := strings.clone_to_cstring(crates_dir, alloc)
	defer delete(c_crates, alloc)
	testing.expect_value(t, posix.chmod(c_crates, {}), posix.result.OK)
	defer _ = posix.chmod(c_crates, {.IRUSR, .IWUSR, .IXUSR})

	// Frontend package under `apps/desktop/frontend/`.
	fe_dir, _ := os.join_path({tmp_dir, "apps", "desktop", "frontend"}, alloc)
	defer delete(fe_dir, alloc)
	fe_src, _ := os.join_path({fe_dir, "src"}, alloc)
	defer delete(fe_src, alloc)
	testing.expect_value(t, os.make_directory_all(fe_src), nil)

	pkg_path, _ := os.join_path({fe_dir, "package.json"}, alloc)
	defer delete(pkg_path, alloc)
	testing.expect_value(t, os.write_entire_file(pkg_path, transmute([]u8)string(`{"name":"fe","type":"module"}`)), nil)

	bench_path, _ := os.join_path({fe_src, "math.bench.ts"}, alloc)
	defer delete(bench_path, alloc)
	bench_src := `import { realpathSync } from "node:fs";
import { basename, dirname } from "node:path";

export function verifyPkgCwd(): number {
	const cwd = realpathSync(process.cwd());
	if (basename(cwd) !== "frontend" || basename(dirname(cwd)) !== "desktop") {
		throw new Error("wrong worker cwd: " + cwd);
	}
	let sum = 0;
	for (let i = 0; i < 300; i++) sum += i;
	return sum;
}
`
	testing.expect_value(t, os.write_entire_file(bench_path, transmute([]u8)bench_src), nil)

	cfg_path, _ := os.join_path({tmp_dir, "mimir.toml"}, alloc)
	defer delete(cfg_path, alloc)
	cfg_toml := `[workspace]
include = ["apps/desktop/frontend/**"]
ignore = [".git/**", "node_modules/**"]
respect_gitignore = true
threads = 0
`
	testing.expect_value(t, os.write_entire_file(cfg_path, transmute([]u8)cfg_toml), nil)

	c := _perf_cli_run({"perf", "--warmup-ms", "0", "--iterations", "5", "--no-profile", "--no-leak", "--json"}, tmp_dir, alloc)
	defer _perf_cli_cap_destroy(&c)
	testing.expectf(t, c.code == .Ok, "expected Ok, got %v (stdout=%q stderr=%q)", c.code, c.stdout, c.stderr)
	_expect_valid_rfc8259_jsonl(t, c.stdout)
	testing.expect(t, strings.contains(c.stdout, "apps/desktop/frontend/src/math.bench.ts#verifyPkgCwd"))
	testing.expect(t, !strings.contains(c.stdout, "crates"))
}

@(test)
test_cli_perf_e2e_cwd_confinement_and_spawn_dir :: proc(t: ^testing.T) {
	alloc := context.allocator

	tmp_dir, terr := os.make_directory_temp("", "mimir-cli-perf-e2e-cwd-*", alloc)
	testing.expect_value(t, terr, nil)
	defer {
		_ = os.remove_all(tmp_dir)
		delete(tmp_dir, alloc)
	}

	outside_dir, oerr := os.make_directory_temp("", "mimir-cli-perf-e2e-outside-*", alloc)
	testing.expect_value(t, oerr, nil)
	defer {
		_ = os.remove_all(outside_dir)
		delete(outside_dir, alloc)
	}

	// Create symlink pointing outside project_root.
	escape_link, _ := os.join_path({tmp_dir, "escape-link"}, alloc)
	defer delete(escape_link, alloc)
	c_out, _ := strings.clone_to_cstring(outside_dir, alloc)
	defer delete(c_out, alloc)
	c_lnk, _ := strings.clone_to_cstring(escape_link, alloc)
	defer delete(c_lnk, alloc)
	testing.expect_value(t, posix.symlink(c_out, c_lnk), posix.result.OK)

	cfg_path, _ := os.join_path({tmp_dir, "mimir.toml"}, alloc)
	defer delete(cfg_path, alloc)

	// 1. Escaping symlink `[test.e2e].cwd` MUST fail closed with exit 2 (`Usage_Or_Config`) and X9114.
	esc_cfg := `[workspace]
include = ["apps/desktop/frontend/**"]
ignore = []
respect_gitignore = false
threads = 1

[test.e2e]
cwd = "escape-link"
url = "http://127.0.0.1:5173"
`
	testing.expect_value(t, os.write_entire_file(cfg_path, transmute([]u8)esc_cfg), nil)
	{
		c := _perf_cli_run({"perf", "e2e", "--json"}, tmp_dir, alloc)
		defer _perf_cli_cap_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		_expect_valid_rfc8259_jsonl(t, c.stdout)
		testing.expect(t, strings.contains(c.stdout, "X9114"))
	}

	// 2. Missing `[test.e2e].cwd` directory MUST fail closed with exit 2 (`Usage_Or_Config`) and X9114.
	missing_cfg := `[workspace]
include = ["apps/desktop/frontend/**"]
ignore = []
respect_gitignore = false
threads = 1

[test.e2e]
cwd = "apps/does-not-exist"
url = "http://127.0.0.1:5173"
`
	testing.expect_value(t, os.write_entire_file(cfg_path, transmute([]u8)missing_cfg), nil)
	{
		c := _perf_cli_run({"perf", "e2e", "--json"}, tmp_dir, alloc)
		defer _perf_cli_cap_destroy(&c)
		testing.expect_value(t, c.code, Exit_Code.Usage_Or_Config)
		_expect_valid_rfc8259_jsonl(t, c.stdout)
		testing.expect(t, strings.contains(c.stdout, "X9114"))
	}

	// 3. Valid `[test.e2e].cwd = "apps/desktop/frontend"` spawns dev server inside that subdir!
	disc, derr := bproc.discover_browser({}, alloc)
	defer bproc.discover_result_destroy(&disc)
	if derr != .None {
		return
	}

	fe_dir, _ := os.join_path({tmp_dir, "apps", "desktop", "frontend"}, alloc)
	defer delete(fe_dir, alloc)
	testing.expect_value(t, os.make_directory_all(fe_dir), nil)

	marker_path, _ := os.join_path({fe_dir, "frontend.marker"}, alloc)
	defer delete(marker_path, alloc)
	testing.expect_value(t, os.write_entire_file(marker_path, transmute([]u8)string("ok\n")), nil)

	valid_cfg := `[workspace]
include = ["apps/desktop/frontend/**"]
ignore = []
respect_gitignore = false
threads = 1

[test.e2e]
cwd = "apps/desktop/frontend"
url = "http://127.0.0.1:{port}"
start_command = ["node", "-e", "const fs=require('node:fs'),http=require('node:http'); if(!fs.existsSync('frontend.marker')) process.exit(42); const s=http.createServer((_,r)=>{r.writeHead(200,{'content-type':'text/html'});r.end('<!doctype html><html><body><h1>Perf CWD OK</h1></body></html>');}); s.listen(Number(process.env.MIMIR_E2E_PORT),'127.0.0.1');"]
ready_timeout_ms = 8000
`
	testing.expect_value(t, os.write_entire_file(cfg_path, transmute([]u8)valid_cfg), nil)
	{
		c := _perf_cli_run({"perf", "e2e", "--runs", "1", "--json"}, tmp_dir, alloc)
		defer _perf_cli_cap_destroy(&c)
		testing.expectf(t, c.code == .Ok, "expected Ok, got %v (stdout=%q stderr=%q)", c.code, c.stdout, c.stderr)
		_expect_valid_rfc8259_jsonl(t, c.stdout)
		testing.expect(t, strings.contains(c.stdout, `"type":"perf_e2e"`))
	}
}
