package browser_chaos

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

@(test)
test_resolve_repro_path_confinement_and_cwd_isolation :: proc(t: ^testing.T) {
	alloc := context.allocator

	ws_dir, ws_err := os.make_directory_temp("", "mimir-chaos-ws-*", alloc)
	testing.expect_value(t, ws_err, nil)
	defer {
		_ = os.remove_all(ws_dir)
		delete(ws_dir, alloc)
	}

	outside_dir, out_err := os.make_directory_temp("", "mimir-chaos-outside-*", alloc)
	testing.expect_value(t, out_err, nil)
	defer {
		_ = os.remove_all(outside_dir)
		delete(outside_dir, alloc)
	}

	// Create inside repros: tests/e2e/inside.e2e.toml & .mimir/cache/e2e/chaos-repros/demo-000000000000cafe.e2e.toml
	e2e_dir, _ := filepath.join({ws_dir, "tests", "e2e"}, alloc)
	defer delete(e2e_dir, alloc)
	testing.expect_value(t, os.make_directory_all(e2e_dir, os.perm(0o755)), nil)

	inside_file, _ := filepath.join({e2e_dir, "inside.e2e.toml"}, alloc)
	defer delete(inside_file, alloc)
	sample_toml := "name = \"inside\"\n[[steps]]\naction = \"goto\"\nurl = \"http://127.0.0.1/\"\n"
	testing.expect_value(t, os.write_entire_file(inside_file, transmute([]u8)sample_toml), nil)

	cache_repros_dir, _ := filepath.join({ws_dir, ".mimir", "cache", "e2e", "chaos-repros"}, alloc)
	defer delete(cache_repros_dir, alloc)
	testing.expect_value(t, os.make_directory_all(cache_repros_dir, os.perm(0o755)), nil)

	seed_file, _ := filepath.join({cache_repros_dir, "demo-000000000000cafe.e2e.toml"}, alloc)
	defer delete(seed_file, alloc)
	testing.expect_value(t, os.write_entire_file(seed_file, transmute([]u8)sample_toml), nil)

	outside_file, _ := filepath.join({outside_dir, "outside.e2e.toml"}, alloc)
	defer delete(outside_file, alloc)
	testing.expect_value(t, os.write_entire_file(outside_file, transmute([]u8)sample_toml), nil)

	// 1. Valid workspace-relative, absolute-inside, and seed lookups MUST succeed.
	p1, ok1 := resolve_repro_path("tests/e2e/inside.e2e.toml", ws_dir, "", ws_dir, alloc)
	defer delete(p1, alloc)
	testing.expect(t, ok1)

	p2, ok2 := resolve_repro_path(inside_file, ws_dir, "", ws_dir, alloc)
	defer delete(p2, alloc)
	testing.expect(t, ok2)

	p3, ok3 := resolve_repro_path("0xcafe", ws_dir, "", ws_dir, alloc)
	defer delete(p3, alloc)
	testing.expect(t, ok3)

	// 2. Traversal escapes (`../../../../etc/passwd`) and outside absolute paths MUST be rejected!
	p_esc1, ok_esc1 := resolve_repro_path("../../../../etc/passwd", ws_dir, "", ws_dir, alloc)
	defer delete(p_esc1, alloc)
	testing.expect(t, !ok_esc1)

	p_esc2, ok_esc2 := resolve_repro_path(outside_file, ws_dir, "", ws_dir, alloc)
	defer delete(p_esc2, alloc)
	testing.expect(t, !ok_esc2)

	p_esc3, ok_esc3 := resolve_repro_path("/tmp/outside.e2e.toml", ws_dir, "", ws_dir, alloc)
	defer delete(p_esc3, alloc)
	testing.expect(t, !ok_esc3)

	// 3. Relative escape into sibling temp dir MUST be rejected.
	rel_esc := fmt.aprintf("../%s/outside.e2e.toml", filepath.base(outside_dir), allocator = alloc)
	defer delete(rel_esc, alloc)
	p_esc4, ok_esc4 := resolve_repro_path(rel_esc, ws_dir, "", ws_dir, alloc)
	defer delete(p_esc4, alloc)
	testing.expect(t, !ok_esc4)

	// 4. Bare process-CWD fallback MUST NOT match repo files outside `ws_dir`/`cwd`.
	p_cwd, ok_cwd := resolve_repro_path("Makefile", ws_dir, "", ws_dir, alloc)
	defer delete(p_cwd, alloc)
	testing.expect(t, !ok_cwd)

	// 5. `replay_repro` returns `X9488` and `found=false` on rejected traversal path.
	rep, found := replay_repro(
		"../../../../etc/passwd",
		Chaos_Options{workspace_root = ws_dir},
		ws_dir,
		alloc,
	)
	defer chaos_result_destroy(&rep)
	testing.expect(t, !found)
	testing.expect(t, !rep.passed)
	testing.expect_value(t, rep.error_code, DIAG_X_CHAOS_REPRO_NOT_FOUND)
}

@(test)
test_recorded_step_full_dsl_roundtrip_and_503_ignore_header :: proc(t: ^testing.T) {
	alloc := context.allocator

	src_toml := `
name = "full-dsl-roundtrip"
base_url = "http://127.0.0.1:8080"
viewport = "1280x720"

[[steps]]
action = "set_cookie"
name = "session_id"
value = "abc123"
url = "http://127.0.0.1:8080/"
domain = "127.0.0.1"
path = "/"
same_site = "Lax"
http_only = true
secure = false
expires = 1893456000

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
action = "upload"
selector = "#avatar"
files = ["fixtures/a.png", "fixtures/b.png"]

[[steps]]
action = "switch_tab"
index = 1
latest = true
url_contains = "/popup"
title_contains = "Popup"

[[steps]]
action = "mock"
url = "http://127.0.0.1:8080/api/flaky"
method = "POST"
status = 503
body_json = "{\"error\":\"service_unavailable\"}"
headers = { "X-Trace" = "t1", "X-Env" = "test" }
times = 1

[[steps]]
action = "mock"
url = "http://127.0.0.1:8080/api/flaky"
status = 503
times = 1

[[steps]]
action = "mock"
url = "http://127.0.0.1:8080/api/file"
body_file = "fixtures/resp.json"

[[steps]]
action = "scroll"
selector = "#list"
dx = 12.5
dy = 250

[[steps]]
action = "dialog"
accept = false
prompt_text = "typed-reply"

[[steps]]
action = "media"
color_scheme = "dark"
reduced_motion = "reduce"

[[steps]]
action = "drag"
selector = "canvas"
dx = 120
dy = -40
button = "right"
steps = 12
`

	sc1, msg1, err1 := runner.parse_scenario_toml(src_toml, alloc)
	defer runner.scenario_destroy(&sc1)
	defer delete(msg1, alloc)
	testing.expectf(t, err1 == .None, "source TOML parse failed: %s", msg1)
	testing.expect_value(t, len(sc1.steps), 12)

	recs, _ := make([]Recorded_Step, len(sc1.steps), alloc)
	for &st, i in sc1.steps {
		recs[i] = runner_step_to_recorded(&st, alloc)
	}
	defer recorded_steps_destroy(recs, alloc)

	cloned_recs, _ := make([]Recorded_Step, len(recs), alloc)
	for r, i in recs {
		cloned_recs[i] = recorded_step_clone(r, alloc)
	}
	defer recorded_steps_destroy(cloned_recs, alloc)

	exported := format_repro_toml(
		"roundtrip-full",
		sc1.base_url,
		sc1.viewport,
		0x9999,
		"network-503",
		DIAG_X_CHAOS_EXCEPTION,
		len(cloned_recs),
		len(cloned_recs),
		cloned_recs,
		alloc,
	)
	defer delete(exported, alloc)

	// Synthetic 503 mocks MUST emit deduplicated port-agnostic ignore_network_urls & mock.url in repro!
	testing.expect(t, strings.contains(exported, `ignore_network_urls = ["*/api/flaky"]`))
	testing.expect(t, strings.contains(exported, `url = "*/api/flaky"`))

	sc2, msg2, err2 := runner.parse_scenario_toml(exported, alloc)
	defer runner.scenario_destroy(&sc2)
	defer delete(msg2, alloc)
	testing.expectf(t, err2 == .None, "exported repro TOML failed to round-trip: %s\n%s", msg2, exported)
	testing.expect_value(t, len(sc2.steps), 12)
	testing.expect_value(t, len(sc2.ignore_network_urls), 1)
	if len(sc2.ignore_network_urls) == 1 {
		testing.expect_value(t, sc2.ignore_network_urls[0], "*/api/flaky")
	}
	testing.expect_value(t, sc2.steps[5].url, "*/api/flaky")
	if len(sc2.steps) == 12 {
		dr := sc2.steps[11]
		testing.expect_value(t, dr.kind, runner.Step_Kind.Drag)
		testing.expect_value(t, dr.selector, "canvas")
		testing.expect_value(t, dr.dx, f64(120))
		testing.expect_value(t, dr.dy, f64(-40))
		testing.expect_value(t, dr.button, "right")
		testing.expect(t, dr.has_drag_steps)
		testing.expect_value(t, dr.drag_steps, 12)
	}

	// Cross-origin URLs MUST NOT be normalized; query strings on same-origin URLs MUST be preserved.
	{
		n_same, a_same := normalize_same_origin_pattern("http://127.0.0.1:8080/api/race?q=first", "http://127.0.0.1:8080", alloc)
		defer if a_same { delete(n_same, alloc) }
		testing.expect(t, a_same)
		testing.expect_value(t, n_same, "*/api/race?q=first")

		n_cross, a_cross := normalize_same_origin_pattern("https://other.example.com/api/data", "http://127.0.0.1:8080", alloc)
		defer if a_cross { delete(n_cross, alloc) }
		testing.expect(t, !a_cross)
		testing.expect_value(t, n_cross, "https://other.example.com/api/data")
	}

	// Legacy repro with hardcoded port A gets rewritten cleanly to port B via rewrite_scenario_origin.
	{
		legacy_toml := `
name = "legacy-503"
base_url = "http://127.0.0.1:41111"
ignore_network_urls = ["http://127.0.0.1:41111/api/data", "https://external.test/keep"]
[[steps]]
action = "mock"
url = "http://127.0.0.1:41111/api/data"
status = 503
times = 1
[[steps]]
action = "goto"
url = "http://127.0.0.1:41111/page"
`
		sc_leg, msg_leg, err_leg := runner.parse_scenario_toml(legacy_toml, alloc)
		defer runner.scenario_destroy(&sc_leg)
		defer delete(msg_leg, alloc)
		testing.expect_value(t, err_leg, runner.Runner_Error.None)
		rewrite_scenario_origin(&sc_leg, "http://127.0.0.1:52222")
		testing.expect_value(t, sc_leg.ignore_network_urls[0], "http://127.0.0.1:52222/api/data")
		testing.expect_value(t, sc_leg.ignore_network_urls[1], "https://external.test/keep")
		testing.expect_value(t, sc_leg.steps[0].url, "http://127.0.0.1:52222/api/data")
		testing.expect_value(t, sc_leg.steps[1].url, "http://127.0.0.1:52222/page")
	}

	// Verify key fields survived round-trip intact!
	testing.expect_value(t, sc2.steps[0].kind, runner.Step_Kind.Set_Cookie)
	testing.expect_value(t, sc2.steps[0].name, "session_id")
	testing.expect_value(t, sc2.steps[0].cookie_path, "/")
	testing.expect_value(t, sc2.steps[0].same_site, "Lax")
	testing.expect(t, sc2.steps[0].http_only)
	testing.expect(t, sc2.steps[0].has_expires)

	testing.expect_value(t, sc2.steps[1].kind, runner.Step_Kind.Set_Storage)
	testing.expect_value(t, sc2.steps[1].storage_kind, "local")
	testing.expect_value(t, sc2.steps[1].key, "theme")
	testing.expect_value(t, sc2.steps[1].value, "dark")

	testing.expect_value(t, sc2.steps[3].kind, runner.Step_Kind.Upload)
	testing.expect_value(t, len(sc2.steps[3].files), 2)
	testing.expect_value(t, sc2.steps[3].files[1], "fixtures/b.png")

	testing.expect_value(t, sc2.steps[4].kind, runner.Step_Kind.Switch_Tab)
	testing.expect(t, sc2.steps[4].has_tab_index)
	testing.expect_value(t, sc2.steps[4].tab_index, 1)
	testing.expect(t, sc2.steps[4].latest)
	testing.expect_value(t, sc2.steps[4].url_contains, "/popup")
	testing.expect_value(t, sc2.steps[4].title_contains, "Popup")

	testing.expect_value(t, sc2.steps[5].kind, runner.Step_Kind.Mock)
	testing.expect_value(t, len(sc2.steps[5].headers), 2)
	testing.expect_value(t, sc2.steps[7].body_file, "fixtures/resp.json")

	testing.expect_value(t, sc2.steps[8].kind, runner.Step_Kind.Scroll)
	testing.expect_value(t, sc2.steps[8].dx, 12.5)
	testing.expect_value(t, sc2.steps[8].dy, 250.0)

	testing.expect_value(t, sc2.steps[9].kind, runner.Step_Kind.Dialog)
	testing.expect(t, sc2.steps[9].has_accept && !sc2.steps[9].accept)
	testing.expect_value(t, sc2.steps[9].prompt_text, "typed-reply")

	testing.expect_value(t, sc2.steps[10].kind, runner.Step_Kind.Media)
	testing.expect_value(t, sc2.steps[10].color_scheme, "dark")
	testing.expect_value(t, sc2.steps[10].reduced_motion, "reduce")

	// Also verify P2-4: `net_fault_is_injected_503_request` does NOT suppress a real server 503 with a distinct request_id!
	ic := net_fault_create(.Fault_503, 0x123, 200, 1.0, "", nil, alloc)
	defer net_fault_destroy(ic)
	_, _ = append(&ic.injected_503, Injected_503_Record{
		network_id = clone_str("req-synthetic-1", alloc),
		url        = clone_str("http://127.0.0.1:8080/api/flaky", alloc),
	})
	testing.expect(t, net_fault_is_injected_503_request(ic, "req-synthetic-1", "http://127.0.0.1:8080/api/flaky", 503))
	testing.expect(t, !net_fault_is_injected_503_request(ic, "req-real-server-2", "http://127.0.0.1:8080/api/flaky", 503))
	testing.expect(t, net_fault_is_injected_503_request(ic, "", "http://127.0.0.1:8080/api/flaky", 503))
}

// =============================================================================
// Live Chrome Test Fixture Server (Strict Socket Timeouts!)
// =============================================================================

@(private = "file")
Chaos_Fixture_Server :: struct {
	listen_sock:   net.TCP_Socket,
	port:          int,
	stop:          bool,
	th:            ^thread.Thread,
	mu:            sync.Mutex,
	order_posts:   int,
	guarded_posts: int,
	nuke_clicked:  bool,
	allocator:     mem.Allocator,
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

		case path == "/guarded-dblclick":
			html := `<!doctype html><html><body>
<h1>Guarded Checkout</h1>
<button id="guarded-submit">Submit Order</button>
<div id="status">ready</div>
<script>
document.getElementById('guarded-submit').addEventListener('click', async () => {
  const btn = document.getElementById('guarded-submit');
  btn.disabled = true;
  try {
    await fetch('/api/guarded-save', { method: 'POST', headers: {'content-type':'application/json'}, body: '{"sku":"book","qty":1}' });
    document.getElementById('status').textContent = 'saved';
  } finally {
    btn.disabled = false;
  }
});
</script></body></html>`
			resp = fixture_http_response("200 OK", "text/html; charset=utf-8", html, alloc)

		case path == "/api/guarded-save" && method == "POST":
			sync.mutex_lock(&srv.mu)
			srv.guarded_posts += 1
			sync.mutex_unlock(&srv.mu)
			time.sleep(200 * time.Millisecond)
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

		case path == "/bug-race-fast":
			html := `<!doctype html><html><body>
<h1>Fast Race Crash</h1>
<button id="fast-a">Load A</button>
<button id="fast-b">Load B</button>
<div id="fast-out">idle</div>
<script>
let activeView = null;
document.getElementById('fast-a').addEventListener('click', () => {
  activeView = 'A';
  fetch('/api/race?q=A').then(r => r.json()).then(d => {
    if (activeView !== d.q) {
      throw new Error('stale out-of-order response crash: got ' + d.q + ' during ' + activeView);
    }
    document.getElementById('fast-out').textContent = d.q;
  });
});
document.getElementById('fast-b').addEventListener('click', () => {
  activeView = 'B';
  fetch('/api/race?q=B').then(r => r.json()).then(d => {
    document.getElementById('fast-out').textContent = d.q;
  });
});
</script></body></html>`
			resp = fixture_http_response("200 OK", "text/html; charset=utf-8", html, alloc)

		case path == "/bug-503-stuck-busy":
			html := `<!doctype html><html><body>
<h1>Stuck Spinner App</h1>
<button id="load-busy">Fetch Data</button>
<div id="spinner" aria-busy="false" style="width:80px;height:24px;">idle</div>
<script>
document.getElementById('load-busy').addEventListener('click', async () => {
  const sp = document.getElementById('spinner');
  sp.setAttribute('aria-busy', 'true');
  sp.textContent = 'loading...';
  const r = await fetch('/api/flaky503');
  if (!r.ok) return; // Bug: forgets to clear aria-busy on 503!
  sp.setAttribute('aria-busy', 'false');
  sp.textContent = 'done';
});
</script></body></html>`
			resp = fixture_http_response("200 OK", "text/html; charset=utf-8", html, alloc)

		case path == "/clean-503-busy":
			html := `<!doctype html><html><body>
<h1>Clean Spinner App</h1>
<button id="load-busy">Fetch Data</button>
<div id="spinner" aria-busy="false" style="width:80px;height:24px;">idle</div>
<script>
document.getElementById('load-busy').addEventListener('click', async () => {
  const sp = document.getElementById('spinner');
  sp.setAttribute('aria-busy', 'true');
  sp.textContent = 'loading...';
  try {
    const r = await fetch('/api/flaky503');
    sp.textContent = r.ok ? 'done' : 'retry';
  } finally {
    sp.setAttribute('aria-busy', 'false');
  }
});
</script></body></html>`
			resp = fixture_http_response("200 OK", "text/html; charset=utf-8", html, alloc)

		case path == "/bug-ignore-shrink":
			html := `<!doctype html><html><body>
<h1>Ignore Shrink</h1>
<button id="noop-btn">Noop</button>
<button id="crash-btn">Crash</button>
<script>
console.error('expected-noise-banner');
document.getElementById('crash-btn').addEventListener('click', () => {
  setTimeout(() => { throw new Error('real-crash-after-noise'); }, 10);
});
</script></body></html>`
			resp = fixture_http_response("200 OK", "text/html; charset=utf-8", html, alloc)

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

		case path == "/bug-500":
			html := `<!doctype html><html><body>
<h1>Real 500 Endpoint</h1>
<button id="fetch-500">Load</button>
<div id="out">idle</div>
<script>
document.getElementById('fetch-500').addEventListener('click', async () => {
  const r = await fetch('/api/boom500');
  document.getElementById('out').textContent = String(r.status);
});
</script></body></html>`
			resp = fixture_http_response("200 OK", "text/html; charset=utf-8", html, alloc)

		case path == "/api/boom500":
			resp = fixture_http_response("500 Internal Server Error", "application/json", `{"error":"boom"}`, alloc)

		case path == "/bug-503":
			html := `<!doctype html><html><body>
<h1>Unhandled 503</h1>
<button id="load-503">Load Data</button>
<div id="out">idle</div>
<script>
document.getElementById('load-503').addEventListener('click', async () => {
  const r = await fetch('/api/flaky503');
  if (!r.ok) {
    setTimeout(() => { throw new Error('unhandled_503_crash'); }, 5);
    return;
  }
  document.getElementById('out').textContent = 'ok';
});
</script></body></html>`
			resp = fixture_http_response("200 OK", "text/html; charset=utf-8", html, alloc)

		case path == "/bug-503-fixed":
			html := `<!doctype html><html><body>
<h1>Handled 503</h1>
<button id="load-503">Load Data</button>
<div id="out">idle</div>
<script>
document.getElementById('load-503').addEventListener('click', async () => {
  const r = await fetch('/api/flaky503');
  document.getElementById('out').textContent = r.ok ? 'ok' : 'retry-later';
});
</script></body></html>`
			resp = fixture_http_response("200 OK", "text/html; charset=utf-8", html, alloc)

		case path == "/api/flaky503":
			resp = fixture_http_response("200 OK", "application/json", `{"ok":true}`, alloc)

		case path == "/bug-ambiguous-and-ignore":
			html := `<!doctype html><html><body>
<h1>Ambiguous Buttons</h1>
<button data-testid="dup-btn" onclick="document.getElementById('st').textContent='first'">Item</button>
<button data-testid="dup-btn" onclick="setTimeout(() => { throw new Error('second_ambiguous_crash'); }, 5)">Item</button>
<button onclick="fetch('/api/nuke')">Log Out</button>
<button onclick="fetch('/api/nuke')">Delete Account</button>
<a href="mailto:test@example.com" onclick="fetch('/api/nuke')">Mail Us</a>
<div id="st">ready</div>
</body></html>`
			resp = fixture_http_response("200 OK", "text/html; charset=utf-8", html, alloc)

		case path == "/clean-appshell-and-portal":
			b := strings.builder_make(0, 8192, alloc)
			strings.write_string(&b, `<!doctype html><html><head><style>html,body{margin:0;height:100vh;overflow-y:hidden;}main{height:100vh;overflow-y:auto;padding:12px;box-sizing:border-box;}.tall{height:2200px;}#portal{display:none;position:fixed;inset:0;z-index:50;background:rgba(0,0,0,0.4);}</style></head><body><main><h1>App Shell</h1><button id="open-portal">Open Portal</button><div class="tall">`)
			for i in 0 ..< 520 {
				fmt.sbprintf(&b, "<span>item-%d </span>", i)
			}
			strings.write_string(&b, `</div></main><div id="portal"><div style="background:#fff;padding:16px">Drawer</div></div><script>document.getElementById('open-portal').addEventListener('click',()=>{document.getElementById('portal').style.display='block';});</script></body></html>`)
			resp = fixture_http_response("200 OK", "text/html; charset=utf-8", strings.to_string(b), alloc)
			strings.builder_destroy(&b)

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

	// 9. P1-1: Real HTTP 500 endpoint MUST report X9481 (NOT X9480)!
	{
		s500_toml := `
name = "real-http-500"
[[steps]]
action = "goto"
url = "/bug-500"
[[steps]]
action = "click"
selector = "#fetch-500"
[[steps]]
action = "wait"
ms = 120
`
		sc, msg, perr := runner.parse_scenario_toml(s500_toml, alloc)
		defer runner.scenario_destroy(&sc)
		defer delete(msg, alloc)
		testing.expect_value(t, perr, runner.Runner_Error.None)

		cr := run_scenario_chaos(
			&sc,
			Chaos_Options{
				profiles           = {.Double_Click},
				seed               = 0x7001,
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
			testing.expectf(t, cr.findings[0].code == DIAG_X_CHAOS_SERVER_5XX, "expected X9481 for real HTTP 500, got %s detail=%q", cr.findings[0].code, cr.findings[0].detail)
		}
	}

	// 10. P1-2: `network-503` exports valid repro with `ignore_network_urls`, reproduces X9480 on buggy page, AND passes --replay once fixed!
	{
		s503_toml := `
name = "unhandled-503"
[[steps]]
action = "goto"
url = "/bug-503"
[[steps]]
action = "click"
selector = "#load-503"
[[steps]]
action = "wait"
ms = 150
`
		sc, msg, perr := runner.parse_scenario_toml(s503_toml, alloc)
		defer runner.scenario_destroy(&sc)
		defer delete(msg, alloc)
		testing.expect_value(t, perr, runner.Runner_Error.None)

		cr := run_scenario_chaos(
			&sc,
			Chaos_Options{
				profiles           = {.Network_503},
				seed               = 0x7002,
				has_seed           = true,
				network_503_rate   = 1.0,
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
			testing.expectf(t, cr.findings[0].code == DIAG_X_CHAOS_EXCEPTION, "expected X9480 on unhandled 503 crash, got %s detail=%q", cr.findings[0].code, cr.findings[0].detail)
			testing.expect(t, len(cr.findings[0].repro_path) > 0 && os.is_file(cr.findings[0].repro_path))

			raw_repro, rerr := os.read_entire_file(cr.findings[0].repro_path, alloc)
			testing.expect_value(t, rerr, nil)
			if rerr == nil {
				repro_str := string(raw_repro)
				testing.expect(t, strings.contains(repro_str, "ignore_network_urls = ["))
				testing.expect(t, strings.contains(repro_str, "status = 503"))

				// Replay against buggy endpoint -> reproduces X9480 (NOT X9481)!
				rep_bug, found_bug := replay_repro(
					cr.findings[0].repro_path,
					Chaos_Options{workspace_root = tmp_dir, repro_dir_override = tmp_dir, existing_browser = br},
					tmp_dir,
					alloc,
				)
				defer chaos_result_destroy(&rep_bug)
				testing.expect(t, found_bug)
				testing.expect(t, !rep_bug.passed)
				if len(rep_bug.findings) > 0 {
					testing.expect_value(t, rep_bug.findings[0].code, DIAG_X_CHAOS_EXCEPTION)
				}

				// Replay same synthetic-503 repro against fixed endpoint -> MUST PASS cleanly!
				fixed_toml, _ := strings.replace_all(repro_str, "/bug-503", "/bug-503-fixed", alloc)
				defer delete(fixed_toml, alloc)
				fixed_path, _ := filepath.join({tmp_dir, "fixed-503-repro.e2e.toml"}, alloc)
				defer delete(fixed_path, alloc)
				testing.expect_value(t, os.write_entire_file(fixed_path, transmute([]u8)fixed_toml), nil)

				rep_fix, found_fix := replay_repro(
					fixed_path,
					Chaos_Options{workspace_root = tmp_dir, repro_dir_override = tmp_dir, existing_browser = br},
					tmp_dir,
					alloc,
				)
				defer chaos_result_destroy(&rep_fix)
				testing.expect(t, found_fix)
				testing.expectf(t, rep_fix.passed && len(rep_fix.findings) == 0, "expected fixed 503 repro to PASS --replay, got findings=%v", rep_fix.findings)
				delete(raw_repro, alloc)
			}
		}
	}

	// 11. P1-4 & P2-2: Explorer avoids ambiguous testid/role selectors AND ignores Log Out / Delete Account / mailto!
	{
		sync.mutex_lock(&srv.mu)
		srv.nuke_clicked = false
		sync.mutex_unlock(&srv.mu)

		amb_url := fmt.aprintf("%s/bug-ambiguous-and-ignore", base_url, allocator = alloc)
		defer delete(amb_url, alloc)

		er := run_explorer_chaos(
			amb_url,
			Chaos_Options{
				profiles           = {.Double_Click},
				seed               = 0x7003,
				has_seed           = true,
				max_steps          = 16,
				time_budget_ms     = 12_000,
				workspace_root     = tmp_dir,
				repro_dir_override = tmp_dir,
				existing_browser   = br,
			},
			alloc,
		)
		defer chaos_result_destroy(&er)
		testing.expect(t, !er.passed)
		testing.expect_value(t, len(er.findings), 1)
		sync.mutex_lock(&srv.mu)
		nuked := srv.nuke_clicked
		sync.mutex_unlock(&srv.mu)
		testing.expect(t, !nuked)

		if len(er.findings) == 1 {
			testing.expect_value(t, er.findings[0].code, DIAG_X_CHAOS_EXCEPTION)
			raw_repro, rerr := os.read_entire_file(er.findings[0].repro_path, alloc)
			testing.expect_value(t, rerr, nil)
			if rerr == nil {
				rs := string(raw_repro)
				testing.expect(t, !strings.contains(rs, "testid=dup-btn"))
				testing.expect(t, !strings.contains(rs, `role=button[name="Item"]`))
				delete(raw_repro, alloc)
			}
			rep, found := replay_repro(
				er.findings[0].repro_path,
				Chaos_Options{workspace_root = tmp_dir, repro_dir_override = tmp_dir, existing_browser = br},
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

	// 12. P1-5: Explorer honors `.Network_503` and reproduces 503-triggered crash!
	{
		exp503_url := fmt.aprintf("%s/bug-503", base_url, allocator = alloc)
		defer delete(exp503_url, alloc)

		er := run_explorer_chaos(
			exp503_url,
			Chaos_Options{
				profiles           = {.Network_503},
				seed               = 0x7004,
				has_seed           = true,
				network_503_rate   = 1.0,
				max_steps          = 8,
				time_budget_ms     = 10_000,
				workspace_root     = tmp_dir,
				repro_dir_override = tmp_dir,
				existing_browser   = br,
			},
			alloc,
		)
		defer chaos_result_destroy(&er)
		testing.expect(t, !er.passed)
		testing.expect_value(t, len(er.findings), 1)
		if len(er.findings) == 1 {
			testing.expect_value(t, er.findings[0].code, DIAG_X_CHAOS_EXCEPTION)
		}
	}

	// 13. P1-6: App-shell internal scroll container + portaled fixed drawer beyond 500 DOM nodes -> ZERO false-positive X9485!
	{
		shell_toml := `
name = "clean-appshell-portal"
[[steps]]
action = "goto"
url = "/clean-appshell-and-portal"
[[steps]]
action = "click"
selector = "#open-portal"
`
		sc, msg, perr := runner.parse_scenario_toml(shell_toml, alloc)
		defer runner.scenario_destroy(&sc)
		defer delete(msg, alloc)
		testing.expect_value(t, perr, runner.Runner_Error.None)

		cr := run_scenario_chaos(
			&sc,
			Chaos_Options{
				profiles           = {.Interrupt},
				seed               = 0x7005,
				has_seed           = true,
				workspace_root     = tmp_dir,
				repro_dir_override = tmp_dir,
				base_url_override  = base_url,
				existing_browser   = br,
			},
			alloc,
		)
		defer chaos_result_destroy(&cr)
		testing.expectf(t, cr.passed && len(cr.findings) == 0, "expected 0 false positives on app-shell + portal, got %v", cr.findings)
	}

	// 14. P2-5: `Duplicate_Post_Policy.Warn` records actual step index (not -1)!
	{
		dbl_toml := `
name = "order-dblclick-warn"
[[steps]]
action = "goto"
url = "/bug-dblclick"
[[steps]]
action = "click"
selector = "#pay-btn"
`
		sc, msg, perr := runner.parse_scenario_toml(dbl_toml, alloc)
		defer runner.scenario_destroy(&sc)
		defer delete(msg, alloc)
		testing.expect_value(t, perr, runner.Runner_Error.None)

		cr := run_scenario_chaos(
			&sc,
			Chaos_Options{
				profiles              = {.Double_Click},
				duplicate_post_policy = .Warn,
				seed                  = 0x7006,
				has_seed              = true,
				workspace_root        = tmp_dir,
				repro_dir_override    = tmp_dir,
				base_url_override     = base_url,
				existing_browser      = br,
			},
			alloc,
		)
		defer chaos_result_destroy(&cr)
		testing.expect(t, cr.passed)
		testing.expect_value(t, len(cr.findings), 0)
		testing.expect_value(t, len(cr.warnings), 1)
		if len(cr.warnings) == 1 {
			testing.expect_value(t, cr.warnings[0].code, DIAG_X_CHAOS_DUPLICATE_POST)
			testing.expect_value(t, cr.warnings[0].step_index, 1)
		}
	}

	// 15. Angle 6 P1-1: Properly guarded submit button (`btn.disabled = true` during 200ms POST)
	//     MUST produce ZERO findings under `double-click` profile (no X9483 false positive)!
	{
		sync.mutex_lock(&srv.mu)
		srv.guarded_posts = 0
		sync.mutex_unlock(&srv.mu)

		guarded_toml := `
name = "guarded-submit-dblclick"
[[steps]]
action = "goto"
url = "/guarded-dblclick"
[[steps]]
action = "click"
selector = "#guarded-submit"
[[steps]]
action = "expect"
selector = "#status"
assert = "text"
text = "saved"
`
		sc, msg, perr := runner.parse_scenario_toml(guarded_toml, alloc)
		defer runner.scenario_destroy(&sc)
		defer delete(msg, alloc)
		testing.expect_value(t, perr, runner.Runner_Error.None)

		cr := run_scenario_chaos(
			&sc,
			Chaos_Options{
				profiles           = {.Double_Click},
				seed               = 0x7007,
				has_seed           = true,
				workspace_root     = tmp_dir,
				repro_dir_override = tmp_dir,
				base_url_override  = base_url,
				existing_browser   = br,
			},
			alloc,
		)
		defer chaos_result_destroy(&cr)
		testing.expectf(t, cr.passed && len(cr.findings) == 0, "expected 0 false positives on guarded submit button, got %v", cr.findings)
		sync.mutex_lock(&srv.mu)
		posts := srv.guarded_posts
		sync.mutex_unlock(&srv.mu)
		testing.expect_value(t, posts, 1)
	}

	// 16. Angle 6 P1-2: `network-503` repro recorded against ephemeral port A MUST reproduce X9480
	//     when replayed with `base_url_override` pointing at a DIFFERENT ephemeral port B (and PASS when fixed)!
	{
		srv_b, srv_b_ok := start_fixture_server(alloc)
		testing.expect(t, srv_b_ok)
		if srv_b_ok {
			defer stop_fixture_server(srv_b)
			testing.expect(t, srv_b.port != srv.port)
			base_url_b := fmt.aprintf("http://127.0.0.1:%d", srv_b.port, allocator = alloc)
			defer delete(base_url_b, alloc)

			s503_toml := `
name = "cross-port-503"
[[steps]]
action = "goto"
url = "/bug-503"
[[steps]]
action = "click"
selector = "#load-503"
[[steps]]
action = "wait"
ms = 150
`
			sc, msg, perr := runner.parse_scenario_toml(s503_toml, alloc)
			defer runner.scenario_destroy(&sc)
			defer delete(msg, alloc)
			testing.expect_value(t, perr, runner.Runner_Error.None)

			cr := run_scenario_chaos(
				&sc,
				Chaos_Options{
					profiles           = {.Network_503},
					seed               = 0x7008,
					has_seed           = true,
					network_503_rate   = 1.0,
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
				raw_repro, rerr := os.read_entire_file(cr.findings[0].repro_path, alloc)
				testing.expect_value(t, rerr, nil)
				if rerr == nil {
					repro_str := string(raw_repro)
					// Exported repro MUST use port-agnostic `*/api/flaky503` (never hardcoded port A)!
					testing.expect(t, strings.contains(repro_str, `ignore_network_urls = ["*/api/flaky503"]`))
					testing.expect(t, strings.contains(repro_str, `url = "*/api/flaky503"`))

					// Replay exported repro against port B -> MUST reproduce X9480!
					rep_b, found_b := replay_repro(
						cr.findings[0].repro_path,
						Chaos_Options{
							workspace_root     = tmp_dir,
							repro_dir_override = tmp_dir,
							base_url_override  = base_url_b,
							existing_browser   = br,
						},
						tmp_dir,
						alloc,
					)
					defer chaos_result_destroy(&rep_b)
					testing.expect(t, found_b)
					testing.expectf(t, !rep_b.passed && len(rep_b.findings) == 1, "expected cross-port replay on port B to reproduce X9480")
					if len(rep_b.findings) == 1 {
						testing.expect_value(t, rep_b.findings[0].code, DIAG_X_CHAOS_EXCEPTION)
					}

					// Replay fixed endpoint against port B -> MUST PASS!
					fixed_b_toml, _ := strings.replace_all(repro_str, "/bug-503", "/bug-503-fixed", alloc)
					defer delete(fixed_b_toml, alloc)
					fixed_b_path, _ := filepath.join({tmp_dir, "fixed-cross-port-503.e2e.toml"}, alloc)
					defer delete(fixed_b_path, alloc)
					testing.expect_value(t, os.write_entire_file(fixed_b_path, transmute([]u8)fixed_b_toml), nil)

					rep_fix_b, found_fix_b := replay_repro(
						fixed_b_path,
						Chaos_Options{
							workspace_root     = tmp_dir,
							repro_dir_override = tmp_dir,
							base_url_override  = base_url_b,
							existing_browser   = br,
						},
						tmp_dir,
						alloc,
					)
					defer chaos_result_destroy(&rep_fix_b)
					testing.expect(t, found_fix_b)
					testing.expectf(t, rep_fix_b.passed && len(rep_fix_b.findings) == 0, "expected fixed cross-port replay on port B to pass, got %v", rep_fix_b.findings)

					// Also verify already-saved legacy repro with hardcoded port A replays cleanly on port B!
					legacy_repro := fmt.aprintf(
						`name = "legacy-port-a-503"
base_url = "%s"
ignore_network_urls = ["%s/api/flaky503"]

[[steps]]
action = "mock"
url = "%s/api/flaky503"
method = "GET"
status = 503
body_json = '{{"error":"service_unavailable"}}'
times = 1

[[steps]]
action = "goto"
url = "/bug-503"

[[steps]]
action = "click"
selector = "#load-503"

[[steps]]
action = "wait"
ms = 150
`,
						base_url,
						base_url,
						base_url,
						allocator = alloc,
					)
					defer delete(legacy_repro, alloc)
					legacy_path, _ := filepath.join({tmp_dir, "legacy-port-a-503.e2e.toml"}, alloc)
					defer delete(legacy_path, alloc)
					testing.expect_value(t, os.write_entire_file(legacy_path, transmute([]u8)legacy_repro), nil)

					rep_leg, found_leg := replay_repro(
						legacy_path,
						Chaos_Options{
							workspace_root     = tmp_dir,
							repro_dir_override = tmp_dir,
							base_url_override  = base_url_b,
							existing_browser   = br,
						},
						tmp_dir,
						alloc,
					)
					defer chaos_result_destroy(&rep_leg)
					testing.expect(t, found_leg)
					testing.expectf(t, !rep_leg.passed && len(rep_leg.findings) == 1, "expected legacy hardcoded-port repro to reproduce X9480 on port B")
					if len(rep_leg.findings) == 1 {
						testing.expect_value(t, rep_leg.findings[0].code, DIAG_X_CHAOS_EXCEPTION)
					}

					delete(raw_repro, alloc)
				}
			}
		}
	}

	// 17. P3 Item 3a & 3b: Ephemeral-server repro export omits `base_url`, strips ephemeral origin
	//     from `goto` URLs, replays cleanly with `base_url_override`, AND `replay_repro` with
	//     `has_seed = false` preserves the exact stored seed from `# mimir-chaos: seed=0x...`!
	{
		srv_e, srv_e_ok := start_fixture_server(alloc)
		testing.expect(t, srv_e_ok)
		if srv_e_ok {
			defer stop_fixture_server(srv_e)
			testing.expect(t, srv_e.port != srv.port)
			base_url_e := fmt.aprintf("http://127.0.0.1:%d", srv_e.port, allocator = alloc)
			defer delete(base_url_e, alloc)

			exp_url := fmt.aprintf("%s/bug-503", base_url, allocator = alloc)
			defer delete(exp_url, alloc)

			er := run_explorer_chaos(
				exp_url,
				Chaos_Options{
					profiles           = {.Network_503},
					seed               = 0x0000000000000099,
					has_seed           = true,
					network_503_rate   = 1.0,
					max_steps          = 8,
					time_budget_ms     = 10_000,
					workspace_root     = tmp_dir,
					repro_dir_override = tmp_dir,
					ephemeral_base_url = true,
					existing_browser   = br,
				},
				alloc,
			)
			defer chaos_result_destroy(&er)
			testing.expect(t, !er.passed)
			testing.expect_value(t, len(er.findings), 1)
			if len(er.findings) == 1 {
				raw_repro, rerr := os.read_entire_file(er.findings[0].repro_path, alloc)
				testing.expect_value(t, rerr, nil)
				if rerr == nil {
					repro_str := string(raw_repro)
					testing.expectf(t, !strings.contains(repro_str, "base_url ="), "ephemeral repro must omit base_url, got:\n%s", repro_str)
					testing.expectf(t, !strings.contains(repro_str, base_url), "ephemeral repro must strip ephemeral origin, got:\n%s", repro_str)
					testing.expectf(t, strings.contains(repro_str, `url = "/bug-503"`), "ephemeral repro must have relative goto url, got:\n%s", repro_str)
					testing.expectf(t, strings.contains(repro_str, `url = "*/api/flaky503"`), "ephemeral repro must normalize mock url, got:\n%s", repro_str)
					testing.expectf(t, strings.contains(repro_str, "seed=0x0000000000000099"), "ephemeral repro must keep header seed, got:\n%s", repro_str)

					// Replay with `has_seed = false` against a DIFFERENT ephemeral port:
					// MUST reproduce X9480 AND report the exact stored seed 0x0000000000000099!
					rep_e, found_e := replay_repro(
						er.findings[0].repro_path,
						Chaos_Options{
							has_seed           = false,
							workspace_root     = tmp_dir,
							repro_dir_override = tmp_dir,
							base_url_override  = base_url_e,
							existing_browser   = br,
						},
						tmp_dir,
						alloc,
					)
					defer chaos_result_destroy(&rep_e)
					testing.expect(t, found_e)
					testing.expect(t, !rep_e.passed)
					testing.expect_value(t, rep_e.seed, u64(0x0000000000000099))
					if len(rep_e.findings) == 1 {
						testing.expect_value(t, rep_e.findings[0].code, DIAG_X_CHAOS_EXCEPTION)
						testing.expect_value(t, rep_e.findings[0].seed, u64(0x0000000000000099))
					}
					delete(raw_repro, alloc)
				}
			}
		}
	}

	// 18. BUG-2B-1 & BUG-2B-2: Fast-finishing `network-race` scenario (< 150ms after 2nd request)
	//     MUST catch the out-of-order response crash in teardown, record shortened effective delay_ms
	//     (not blindly full 600ms), AND reproduce cleanly on `--replay`!
	{
		fast_race_toml := `
name = "fast-race-crash"
[[steps]]
action = "goto"
url = "/bug-race-fast"
[[steps]]
action = "click"
selector = "#fast-a"
[[steps]]
action = "click"
selector = "#fast-b"
`
		sc, msg, perr := runner.parse_scenario_toml(fast_race_toml, alloc)
		defer runner.scenario_destroy(&sc)
		defer delete(msg, alloc)
		testing.expect_value(t, perr, runner.Runner_Error.None)

		cr := run_scenario_chaos(
			&sc,
			Chaos_Options{
				profiles           = {.Network_Race},
				network_hold_ms    = 600,
				seed               = 0x7101,
				has_seed           = true,
				workspace_root     = tmp_dir,
				repro_dir_override = tmp_dir,
				base_url_override  = base_url,
				existing_browser   = br,
			},
			alloc,
		)
		defer chaos_result_destroy(&cr)
		testing.expectf(t, !cr.passed && len(cr.findings) == 1, "expected network-race to catch fast out-of-order crash, got passed=%v findings=%d", cr.passed, len(cr.findings))
		if len(cr.findings) == 1 {
			testing.expect_value(t, cr.findings[0].code, DIAG_X_CHAOS_EXCEPTION)
			testing.expect(t, len(cr.findings[0].repro_path) > 0)
			if len(cr.findings[0].repro_path) > 0 {
				raw_repro, rerr := os.read_entire_file(cr.findings[0].repro_path, alloc)
				testing.expect_value(t, rerr, nil)
				if rerr == nil {
					repro_str := string(raw_repro)
					testing.expectf(t, strings.contains(repro_str, "passthrough = true"), "exported network-race repro must contain passthrough = true:\n%s", repro_str)
					testing.expectf(t, !strings.contains(repro_str, "delay_ms = 600"), "exported network-race repro should record shortened reorder delay, not blind 600ms:\n%s", repro_str)
					delete(raw_repro, alloc)
				}

				// Replay exported network-race repro -> MUST reproduce X9480!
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
				testing.expectf(t, !rep.passed && len(rep.findings) == 1, "expected exported network-race repro to reproduce on --replay")
				if len(rep.findings) == 1 {
					testing.expect_value(t, rep.findings[0].code, DIAG_X_CHAOS_EXCEPTION)
				}
			}
		}
	}

	// 19. BUG-2B-7: Stuck loading spinner (`aria-busy="true"` never cleared after 503 + network idle)
	//     MUST be caught with X9489 (and reproduce on --replay), while clean `finally` app has 0 FPs!
	{
		stuck_toml := `
name = "stuck-busy-503"
[[steps]]
action = "goto"
url = "/bug-503-stuck-busy"
[[steps]]
action = "click"
selector = "#load-busy"
`
		sc_stuck, msg1, perr1 := runner.parse_scenario_toml(stuck_toml, alloc)
		defer runner.scenario_destroy(&sc_stuck)
		defer delete(msg1, alloc)
		testing.expect_value(t, perr1, runner.Runner_Error.None)

		cr_stuck := run_scenario_chaos(
			&sc_stuck,
			Chaos_Options{
				profiles           = {.Network_503},
				network_503_rate   = 1.0,
				stuck_busy_ms      = 400,
				seed               = 0x7102,
				has_seed           = true,
				workspace_root     = tmp_dir,
				repro_dir_override = tmp_dir,
				base_url_override  = base_url,
				existing_browser   = br,
			},
			alloc,
		)
		defer chaos_result_destroy(&cr_stuck)
		testing.expectf(t, !cr_stuck.passed && len(cr_stuck.findings) == 1, "expected X9489 stuck-busy finding, got passed=%v findings=%d", cr_stuck.passed, len(cr_stuck.findings))
		if len(cr_stuck.findings) == 1 {
			testing.expect_value(t, cr_stuck.findings[0].code, DIAG_X_CHAOS_STUCK_BUSY)
			if len(cr_stuck.findings[0].repro_path) > 0 {
				rep_sb, found_sb := replay_repro(
					cr_stuck.findings[0].repro_path,
					Chaos_Options{
						stuck_busy_ms      = 400,
						workspace_root     = tmp_dir,
						repro_dir_override = tmp_dir,
						existing_browser   = br,
					},
					tmp_dir,
					alloc,
				)
				defer chaos_result_destroy(&rep_sb)
				testing.expect(t, found_sb)
				testing.expectf(t, !rep_sb.passed && len(rep_sb.findings) == 1, "expected stuck-busy repro to reproduce on --replay")
				if len(rep_sb.findings) == 1 {
					testing.expect_value(t, rep_sb.findings[0].code, DIAG_X_CHAOS_STUCK_BUSY)
				}
			}
		}

		// Clean app that clears `aria-busy` in `finally` MUST produce 0 FPs!
		clean_busy_toml := `
name = "clean-busy-503"
[[steps]]
action = "goto"
url = "/clean-503-busy"
[[steps]]
action = "click"
selector = "#load-busy"
`
		sc_clean, msg2, perr2 := runner.parse_scenario_toml(clean_busy_toml, alloc)
		defer runner.scenario_destroy(&sc_clean)
		defer delete(msg2, alloc)
		testing.expect_value(t, perr2, runner.Runner_Error.None)

		cr_clean := run_scenario_chaos(
			&sc_clean,
			Chaos_Options{
				profiles           = {.Network_503},
				network_503_rate   = 1.0,
				stuck_busy_ms      = 400,
				seed               = 0x7103,
				has_seed           = true,
				workspace_root     = tmp_dir,
				repro_dir_override = tmp_dir,
				base_url_override  = base_url,
				existing_browser   = br,
			},
			alloc,
		)
		defer chaos_result_destroy(&cr_clean)
		testing.expectf(t, cr_clean.passed && len(cr_clean.findings) == 0, "expected 0 FPs on clean finally spinner app, got %v", cr_clean.findings)
	}

	// 20. BUG-2B-4: Scenario-level `ignore_console_errors` MUST be forwarded during shrinking
	//     so shrinking drops irrelevant steps and matches the REAL crash (not the ignored noise!).
	{
		ign_toml := `
name = "ignore-during-shrink"
ignore_console_errors = ["expected-noise-banner"]
[[steps]]
action = "goto"
url = "/bug-ignore-shrink"
[[steps]]
action = "click"
selector = "#noop-btn"
[[steps]]
action = "click"
selector = "#crash-btn"
[[steps]]
action = "wait"
ms = 120
`
		sc_ign, msg_ign, perr_ign := runner.parse_scenario_toml(ign_toml, alloc)
		defer runner.scenario_destroy(&sc_ign)
		defer delete(msg_ign, alloc)
		testing.expect_value(t, perr_ign, runner.Runner_Error.None)

		cr_ign := run_scenario_chaos(
			&sc_ign,
			Chaos_Options{
				profiles           = {.Double_Click},
				seed               = 0x7104,
				has_seed           = true,
				workspace_root     = tmp_dir,
				repro_dir_override = tmp_dir,
				base_url_override  = base_url,
				existing_browser   = br,
			},
			alloc,
		)
		defer chaos_result_destroy(&cr_ign)
		testing.expectf(t, !cr_ign.passed && len(cr_ign.findings) == 1, "expected real crash finding, got passed=%v findings=%d", cr_ign.passed, len(cr_ign.findings))
		if len(cr_ign.findings) == 1 {
			testing.expect(t, strings.contains(cr_ign.findings[0].detail, "real-crash-after-noise"))
			// Shrinking MUST have dropped `#noop-btn` (original 4 steps -> shrunk <= 3 steps)!
			testing.expectf(t, cr_ign.findings[0].shrunk_steps < cr_ign.findings[0].original_steps, "expected shrink to reduce steps (%d -> %d)", cr_ign.findings[0].original_steps, cr_ign.findings[0].shrunk_steps)
			if len(cr_ign.findings[0].repro_path) > 0 {
				raw_ign, rerr := os.read_entire_file(cr_ign.findings[0].repro_path, alloc)
				testing.expect_value(t, rerr, nil)
				if rerr == nil {
					testing.expect(t, strings.contains(string(raw_ign), `ignore_console_errors = ["expected-noise-banner"]`))
					delete(raw_ign, alloc)
				}
			}
		}
	}
}

@(test)
test_w2_chaos_unit_regressions :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. BUG-2B-2: `compute_effective_reorder_delay_ms` computes shortened actual delay clamped to [150, max_hold].
	t0 := i64(1_000_000_000)
	testing.expect_value(t, compute_effective_reorder_delay_ms(t0, t0 + 185 * i64(time.Millisecond), 600), 185)
	testing.expect_value(t, compute_effective_reorder_delay_ms(t0, t0 + 80 * i64(time.Millisecond), 600), 150)
	testing.expect_value(t, compute_effective_reorder_delay_ms(t0, t0 + 900 * i64(time.Millisecond), 600), 600)

	// 2. BUG-2B-8: `append_recorded_action_with_ref_guard` prepends `snapshot` before `@eN` fallback
	//    (and skips for portable selectors or consecutive identical snapshots).
	rec, _ := make([dynamic]Recorded_Step, 0, 8, alloc)
	defer recorded_steps_destroy(rec[:], alloc)

	append_recorded_action_with_ref_guard(&rec, Recorded_Step{
		action   = clone_str("click", alloc),
		selector = clone_str("#portable-btn", alloc),
	}, alloc)
	testing.expect_value(t, len(rec), 1)
	testing.expect_value(t, rec[0].action, "click")

	append_recorded_action_with_ref_guard(&rec, Recorded_Step{
		action   = clone_str("click", alloc),
		selector = clone_str("@e7", alloc),
	}, alloc)
	testing.expect_value(t, len(rec), 3)
	testing.expect_value(t, rec[1].action, "snapshot")
	testing.expect(t, rec[1].interactive_only)
	testing.expect_value(t, rec[1].max_bytes, 8192)
	testing.expect_value(t, rec[2].action, "click")
	testing.expect_value(t, rec[2].selector, "@e7")

	// Exported TOML with `@e7` + preceding `snapshot` parses cleanly!
	toml_s := format_repro_toml("ref-guard", "http://127.0.0.1:4173", "1280x720", 1, "explore", DIAG_X_CHAOS_EXCEPTION, 3, 3, rec[:], alloc)
	defer delete(toml_s, alloc)
	sc, pmsg, perr := runner.parse_scenario_toml(toml_s, alloc)
	defer runner.scenario_destroy(&sc)
	defer delete(pmsg, alloc)
	testing.expect_value(t, perr, runner.Runner_Error.None)
	testing.expect_value(t, len(sc.steps), 3)
	testing.expect_value(t, sc.steps[1].kind, runner.Step_Kind.Snapshot)
	testing.expect_value(t, sc.steps[2].selector, "@e7")

	// 3. BUG-2B-11: `shrink_trial_options` caps `default_timeout_ms` & `expect_timeout_ms` to 1500ms.
	high := shrink_trial_options(Chaos_Options{
		default_timeout_ms    = 10_000,
		expect_timeout_ms     = 5_000,
		navigation_timeout_ms = 15_000,
	})
	testing.expect_value(t, high.default_timeout_ms, 1500)
	testing.expect_value(t, high.expect_timeout_ms, 1500)
	testing.expect_value(t, high.navigation_timeout_ms, 15_000)

	low := shrink_trial_options(Chaos_Options{
		default_timeout_ms = 800,
		expect_timeout_ms  = 600,
	})
	testing.expect_value(t, low.default_timeout_ms, 800)
	testing.expect_value(t, low.expect_timeout_ms, 600)
}

@(test)
test_ephemeral_repro_export_and_seed_extraction :: proc(t: ^testing.T) {
	alloc := context.allocator

	steps := [?]Recorded_Step{
		{action = "mock", url = "http://127.0.0.1:44961/api/items", method = "GET", status = 503, times = 1},
		{action = "goto", url = "http://127.0.0.1:44961/bug-503"},
		{action = "goto", url = "http://127.0.0.1:44961"},
		{action = "goto", url = "http://127.0.0.1:44961?tab=2"},
		{action = "click", selector = "#load-503"},
	}

	// 1. Ephemeral export (`omit_base_url = true`) omits `base_url` and strips ephemeral origin.
	ephemeral_toml := format_repro_toml(
		"ephemeral-bug",
		"http://127.0.0.1:44961",
		"1280x720",
		0x0000000000000099,
		"network-503",
		DIAG_X_CHAOS_EXCEPTION,
		5,
		5,
		steps[:],
		alloc,
		nil,
		nil,
		omit_base_url = true,
	)
	defer delete(ephemeral_toml, alloc)

	testing.expect(t, !strings.contains(ephemeral_toml, "base_url ="))
	testing.expect(t, !strings.contains(ephemeral_toml, "127.0.0.1:44961"))
	testing.expect(t, strings.contains(ephemeral_toml, "# mimir-chaos: seed=0x0000000000000099 "))
	testing.expect(t, strings.contains(ephemeral_toml, `ignore_network_urls = ["*/api/items"]`))
	testing.expect(t, strings.contains(ephemeral_toml, `url = "*/api/items"`))
	testing.expect(t, strings.contains(ephemeral_toml, `url = "/bug-503"`))
	testing.expect(t, strings.contains(ephemeral_toml, `url = "/"`))
	testing.expect(t, strings.contains(ephemeral_toml, `url = "/?tab=2"`))

	sc, msg, perr := runner.parse_scenario_toml(ephemeral_toml, alloc)
	defer runner.scenario_destroy(&sc)
	defer delete(msg, alloc)
	testing.expect_value(t, perr, runner.Runner_Error.None)
	testing.expect_value(t, sc.base_url, "")
	testing.expect_value(t, len(sc.steps), 5)

	// 2. Fixed export (`omit_base_url = false`) preserves `base_url` for standalone replay.
	fixed_toml := format_repro_toml(
		"fixed-bug",
		"http://127.0.0.1:44961",
		"1280x720",
		0x0000000000000099,
		"network-503",
		DIAG_X_CHAOS_EXCEPTION,
		5,
		5,
		steps[:],
		alloc,
	)
	defer delete(fixed_toml, alloc)
	testing.expect(t, strings.contains(fixed_toml, `base_url = "http://127.0.0.1:44961"`))

	// 3. `extract_repro_seed`: parses header comment, falls back to 16-hex filename suffix (base 16!).
	s1, ok1 := extract_repro_seed("repro.e2e.toml", ephemeral_toml)
	testing.expect(t, ok1)
	testing.expect_value(t, s1, u64(0x0000000000000099))

	s2, ok2 := extract_repro_seed("/tmp/explore-0000000000000099.e2e.toml", "name = \"no-header\"\n")
	testing.expect(t, ok2)
	testing.expect_value(t, s2, u64(0x0000000000000099))

	s3, ok3 := extract_repro_seed("/tmp/custom-repro.e2e.toml", "name = \"no-seed\"\n")
	testing.expect(t, !ok3)
	testing.expect_value(t, s3, u64(0))
}
