package mimir_cli

import "core:fmt"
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
import bproc "mimir_browser:proc"
import json "../json"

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
