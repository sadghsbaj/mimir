#+vet explicit-allocators
package browser_chaos

import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:time"
import cdp "mimir_browser:cdp"
import driver "mimir_browser:driver"
import runner "mimir_browser:runner"

Oracle_Signature :: struct {
	code:       string,
	msg_prefix: string,
}

// Compute stable oracle signature so shrinking preserves the exact bug class & primary error prefix.
@(require_results)
make_oracle_signature :: proc "contextless" (code: string, detail: string) -> Oracle_Signature {
	prefix := detail
	// Strip timing suffix like " within 42ms" so duplicate-post timing jitter doesn't break signature matching.
	for i := 0; i + 8 <= len(prefix); i += 1 {
		if prefix[i:i + 8] == " within " {
			prefix = prefix[:i]
			break
		}
	}
	if len(prefix) > 48 {
		prefix = prefix[:48]
	}
	for i in 0 ..< len(prefix) {
		if prefix[i] == '\n' || prefix[i] == '\r' {
			prefix = prefix[:i]
			break
		}
	}
	return Oracle_Signature{
		code       = code,
		msg_prefix = prefix,
	}
}

@(require_results)
signature_matches :: proc(want: Oracle_Signature, got: Oracle_Signature) -> bool {
	if want.code != got.code {
		return false
	}
	if len(want.msg_prefix) == 0 {
		return true
	}
	return strings.has_prefix(got.msg_prefix, want.msg_prefix) ||
		strings.has_prefix(want.msg_prefix, got.msg_prefix)
}

Ddmin_Predicate :: #type proc(subset: []int, user_data: rawptr) -> bool

// Bounded deterministic Zeller ddmin over an index slice (unit-testable without Chrome!).
// Strictly enforces `max_attempts` and `timeout_ms` budget.
@(require_results)
ddmin_indices :: proc(
	items: []int,
	max_attempts: int,
	timeout_ms: int,
	pred: Ddmin_Predicate,
	user_data: rawptr,
	allocator: mem.Allocator,
) -> []int {
	if len(items) == 0 || pred == nil {
		return nil
	}
	cur, cerr := make([dynamic]int, len(items), len(items), allocator)
	if cerr != .None {
		return nil
	}
	copy(cur[:], items)

	if len(cur) <= 1 || max_attempts <= 0 {
		return cur[:]
	}

	budget_attempts := max_attempts
	attempts := 0
	deadline := time.Tick{
		_nsec = time.tick_now()._nsec + i64(timeout_ms if timeout_ms > 0 else DEFAULT_SHRINK_TIMEOUT_MS) * i64(time.Millisecond),
	}

	cand, cand_err := make([dynamic]int, 0, len(items), allocator)
	if cand_err != .None {
		return cur[:]
	}
	defer delete(cand)

	n_chunks := 2
	for len(cur) > 1 && attempts < budget_attempts {
		if time.tick_now()._nsec >= deadline._nsec {
			break
		}
		if n_chunks > len(cur) {
			n_chunks = len(cur)
		}
		chunk_size := len(cur) / n_chunks
		if chunk_size < 1 {
			chunk_size = 1
		}
		reduced := false

		// Try removing each chunk complement first (preserves ordering of remaining items).
		start := 0
		for start < len(cur) && attempts < budget_attempts {
			if time.tick_now()._nsec >= deadline._nsec {
				break
			}
			end := min(start + chunk_size, len(cur))
			if end - start == len(cur) {
				break
			}
			clear(&cand)
			for i in 0 ..< start {
				_, _ = append(&cand, cur[i])
			}
			for i in end ..< len(cur) {
				_, _ = append(&cand, cur[i])
			}
			attempts += 1
			if pred(cand[:], user_data) {
				clear(&cur)
				for v in cand {
					_, _ = append(&cur, v)
				}
				n_chunks = max(n_chunks - 1, 2)
				reduced = true
				break
			}
			start = end
		}

		if !reduced {
			if n_chunks >= len(cur) {
				break
			}
			n_chunks = min(len(cur), n_chunks * 2)
		}
	}

	return cur[:]
}

@(private = "file")
write_toml_escaped_string :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for i := 0; i < len(s); i += 1 {
		ch := s[i]
		switch ch {
		case '"':
			strings.write_string(b, `\"`)
		case '\\':
			strings.write_string(b, `\\`)
		case '\n':
			strings.write_string(b, `\n`)
		case '\r':
			strings.write_string(b, `\r`)
		case '\t':
			strings.write_string(b, `\t`)
		case 0x08:
			strings.write_string(b, `\b`)
		case 0x0c:
			strings.write_string(b, `\f`)
		case:
			if ch < 0x20 || ch == 0x7f {
				fmt.sbprintf(b, `\u%04x`, u32(ch))
			} else {
				strings.write_byte(b, ch)
			}
		}
	}
	strings.write_byte(b, '"')
}

@(private = "file")
expect_kind_to_str :: proc "contextless" (k: runner.Expect_Kind) -> string {
	switch k {
	case .None:
		return ""
	case .Visible:
		return "visible"
	case .Hidden:
		return "hidden"
	case .Text:
		return "text"
	case .Text_Contains:
		return "text_contains"
	case .Value:
		return "value"
	case .Checked:
		return "checked"
	case .Unchecked:
		return "unchecked"
	case .Enabled:
		return "enabled"
	case .Disabled:
		return "disabled"
	case .Count:
		return "count"
	case .Attr:
		return "attr"
	case .URL:
		return "url"
	case .URL_Contains:
		return "url_contains"
	case .Title:
		return "title"
	case .Title_Contains:
		return "title_contains"
	case .Eval_Truthy:
		return "eval"
	case .Console_Clean:
		return "console_clean"
	case .Network_Ok:
		return "network_ok"
	case .Style:
		return "style"
	case .No_Overflow:
		return "no_overflow"
	}
	return ""
}

@(require_results)
runner_step_to_recorded :: proc(st: ^runner.Step, allocator: mem.Allocator) -> Recorded_Step {
	return Recorded_Step{
		action        = clone_str(runner.step_kind_name(st.kind), allocator),
		url           = clone_str(st.url, allocator),
		selector      = clone_str(st.selector, allocator),
		target        = clone_str(st.target, allocator),
		value         = clone_str(st.value, allocator),
		text          = clone_str(st.text, allocator),
		key           = clone_str(st.key, allocator),
		preset        = clone_str(st.preset, allocator),
		method        = clone_str(st.method, allocator),
		content_type  = clone_str(st.content_type, allocator),
		body          = clone_str(st.body, allocator),
		body_json     = clone_str(st.body_json, allocator),
		fail_reason   = clone_str(st.fail_reason, allocator),
		expect_assert = clone_str(expect_kind_to_str(st.expect_kind), allocator),
		attr          = clone_str(st.attr, allocator),
		prop          = clone_str(st.prop, allocator),
		contains      = clone_str(st.contains, allocator),
		expr          = clone_str(st.expr, allocator),
		axis          = clone_str(st.axis, allocator),
		state         = clone_str(st.state, allocator),
		wait_until    = clone_str(st.wait_until, allocator),
		width         = st.width,
		height        = st.height,
		delay_ms      = st.delay_ms,
		ms            = st.ms,
		status        = st.status,
		times         = st.times,
		timeout_ms    = st.timeout_ms,
		count         = st.count,
		has_count     = st.has_count,
		exact         = st.exact,
		negate        = st.negate,
		passthrough   = st.passthrough,
	}
}

// Export a 100% standard valid `.e2e.toml` repro scenario (round-trip parseable by `runner.parse_scenario_toml`).
@(require_results)
format_repro_toml :: proc(
	name: string,
	base_url: string,
	viewport: string,
	seed: u64,
	profile: string,
	oracle_code: string,
	orig_steps: int,
	shrunk_steps: int,
	steps: []Recorded_Step,
	allocator: mem.Allocator,
) -> string {
	b := strings.builder_make(0, 1024, allocator)
	defer strings.builder_destroy(&b)

	fmt.sbprintf(
		&b,
		"# mimir-chaos: seed=0x%016x profile=%s oracle=%s original_steps=%d shrunk_steps=%d\n",
		seed,
		profile,
		oracle_code,
		orig_steps,
		shrunk_steps,
	)

	eff_name := name if len(name) > 0 else "chaos-repro"
	strings.write_string(&b, "name = ")
	write_toml_escaped_string(&b, eff_name)
	strings.write_byte(&b, '\n')

	if len(base_url) > 0 {
		strings.write_string(&b, "base_url = ")
		write_toml_escaped_string(&b, base_url)
		strings.write_byte(&b, '\n')
	}
	if len(viewport) > 0 {
		strings.write_string(&b, "viewport = ")
		write_toml_escaped_string(&b, viewport)
		strings.write_byte(&b, '\n')
	}
	strings.write_byte(&b, '\n')

	for st in steps {
		strings.write_string(&b, "[[steps]]\n")
		strings.write_string(&b, "action = ")
		write_toml_escaped_string(&b, st.action)
		strings.write_byte(&b, '\n')

		if len(st.url) > 0 {
			strings.write_string(&b, "url = ")
			write_toml_escaped_string(&b, st.url)
			strings.write_byte(&b, '\n')
		}
		if len(st.selector) > 0 {
			strings.write_string(&b, "selector = ")
			write_toml_escaped_string(&b, st.selector)
			strings.write_byte(&b, '\n')
		}
		if len(st.target) > 0 {
			strings.write_string(&b, "target = ")
			write_toml_escaped_string(&b, st.target)
			strings.write_byte(&b, '\n')
		}
		if len(st.value) > 0 || st.action == "fill" {
			strings.write_string(&b, "value = ")
			write_toml_escaped_string(&b, st.value)
			strings.write_byte(&b, '\n')
		}
		if len(st.text) > 0 {
			strings.write_string(&b, "text = ")
			write_toml_escaped_string(&b, st.text)
			strings.write_byte(&b, '\n')
		}
		if len(st.key) > 0 {
			strings.write_string(&b, "key = ")
			write_toml_escaped_string(&b, st.key)
			strings.write_byte(&b, '\n')
		}
		if len(st.preset) > 0 {
			strings.write_string(&b, "preset = ")
			write_toml_escaped_string(&b, st.preset)
			strings.write_byte(&b, '\n')
		}
		if len(st.method) > 0 {
			strings.write_string(&b, "method = ")
			write_toml_escaped_string(&b, st.method)
			strings.write_byte(&b, '\n')
		}
		if len(st.content_type) > 0 {
			strings.write_string(&b, "content_type = ")
			write_toml_escaped_string(&b, st.content_type)
			strings.write_byte(&b, '\n')
		}
		if len(st.body) > 0 {
			strings.write_string(&b, "body = ")
			write_toml_escaped_string(&b, st.body)
			strings.write_byte(&b, '\n')
		}
		if len(st.body_json) > 0 {
			strings.write_string(&b, "body_json = ")
			write_toml_escaped_string(&b, st.body_json)
			strings.write_byte(&b, '\n')
		}
		if len(st.fail_reason) > 0 {
			strings.write_string(&b, "fail_reason = ")
			write_toml_escaped_string(&b, st.fail_reason)
			strings.write_byte(&b, '\n')
		}
		if len(st.expect_assert) > 0 {
			strings.write_string(&b, "assert = ")
			write_toml_escaped_string(&b, st.expect_assert)
			strings.write_byte(&b, '\n')
		}
		if len(st.attr) > 0 {
			strings.write_string(&b, "attr = ")
			write_toml_escaped_string(&b, st.attr)
			strings.write_byte(&b, '\n')
		}
		if len(st.prop) > 0 {
			strings.write_string(&b, "prop = ")
			write_toml_escaped_string(&b, st.prop)
			strings.write_byte(&b, '\n')
		}
		if len(st.contains) > 0 {
			strings.write_string(&b, "contains = ")
			write_toml_escaped_string(&b, st.contains)
			strings.write_byte(&b, '\n')
		}
		if len(st.expr) > 0 {
			strings.write_string(&b, "expr = ")
			write_toml_escaped_string(&b, st.expr)
			strings.write_byte(&b, '\n')
		}
		if len(st.axis) > 0 {
			strings.write_string(&b, "axis = ")
			write_toml_escaped_string(&b, st.axis)
			strings.write_byte(&b, '\n')
		}
		if len(st.state) > 0 {
			strings.write_string(&b, "state = ")
			write_toml_escaped_string(&b, st.state)
			strings.write_byte(&b, '\n')
		}
		if len(st.wait_until) > 0 {
			strings.write_string(&b, "wait_until = ")
			write_toml_escaped_string(&b, st.wait_until)
			strings.write_byte(&b, '\n')
		}
		if st.width > 0 {
			fmt.sbprintf(&b, "width = %d\n", st.width)
		}
		if st.height > 0 {
			fmt.sbprintf(&b, "height = %d\n", st.height)
		}
		if st.delay_ms > 0 {
			fmt.sbprintf(&b, "delay_ms = %d\n", st.delay_ms)
		}
		if st.ms > 0 {
			fmt.sbprintf(&b, "ms = %d\n", st.ms)
		}
		if st.status > 0 {
			fmt.sbprintf(&b, "status = %d\n", st.status)
		}
		if st.times > 0 {
			fmt.sbprintf(&b, "times = %d\n", st.times)
		}
		if st.timeout_ms > 0 {
			fmt.sbprintf(&b, "timeout_ms = %d\n", st.timeout_ms)
		}
		if st.has_count {
			fmt.sbprintf(&b, "count = %d\n", st.count)
		}
		if st.exact {
			strings.write_string(&b, "exact = true\n")
		}
		if st.negate {
			strings.write_string(&b, "negate = true\n")
		}
		if st.passthrough {
			strings.write_string(&b, "passthrough = true\n")
		}
		strings.write_byte(&b, '\n')
	}

	out, _ := strings.clone(strings.to_string(b), allocator)
	return out
}

@(private = "file", require_results)
sanitize_repro_stem :: proc(raw: string, allocator: mem.Allocator) -> string {
	b := strings.builder_make(0, 32, allocator)
	defer strings.builder_destroy(&b)
	for i in 0 ..< len(raw) {
		ch := raw[i]
		if (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '-' || ch == '_' {
			strings.write_byte(&b, ch)
		} else if ch == ' ' || ch == '.' || ch == '/' || ch == ':' {
			if strings.builder_len(b) > 0 && b.buf[len(b.buf) - 1] != '-' {
				strings.write_byte(&b, '-')
			}
		}
		if strings.builder_len(b) >= 40 {
			break
		}
	}
	trimmed := strings.trim(strings.to_string(b), "-")
	if len(trimmed) == 0 {
		return clone_str("chaos", allocator)
	}
	return clone_str(trimmed, allocator)
}

@(require_results)
resolve_chaos_repros_dir :: proc(
	workspace_root: string,
	cache_dir: string,
	repro_dir_override: string,
	allocator: mem.Allocator,
) -> (string, bool) {
	if len(repro_dir_override) > 0 {
		return clone_str(repro_dir_override, allocator), true
	}
	base := workspace_root
	owns_base := false
	if len(base) == 0 {
		cwd, err := os.get_working_directory(allocator)
		if err != nil {
			return "", false
		}
		base = cwd
		owns_base = true
	}
	defer if owns_base {
		delete(base, allocator)
	}

	raw_cache := cache_dir if len(cache_dir) > 0 else ".mimir/cache"
	cache_root, cerr := driver.confine_path_to_workspace(base, raw_cache, allocator)
	if cerr != .None {
		return "", false
	}
	defer delete(cache_root, allocator)

	repros_dir, rerr := driver.confine_path_to_workspace(cache_root, "e2e/chaos-repros", allocator)
	if rerr != .None {
		return "", false
	}
	return repros_dir, true
}

// Write a `.e2e.toml` repro strictly confined inside `<cache_dir>/e2e/chaos-repros/<name>-<seed>.e2e.toml`.
@(require_results)
write_repro_toml :: proc(
	opts: Chaos_Options,
	name: string,
	seed: u64,
	toml_content: string,
	allocator: mem.Allocator,
) -> (string, bool) {
	repros_dir, dir_ok := resolve_chaos_repros_dir(opts.workspace_root, opts.cache_dir, opts.repro_dir_override, allocator)
	if !dir_ok || len(repros_dir) == 0 {
		return "", false
	}
	defer delete(repros_dir, allocator)

	if !os.is_directory(repros_dir) {
		if err := os.make_directory_all(repros_dir, os.perm(0o755)); err != nil && !os.is_directory(repros_dir) {
			return "", false
		}
	}

	stem := sanitize_repro_stem(name, allocator)
	defer delete(stem, allocator)

	filename := fmt.aprintf("%s-%016x.e2e.toml", stem, seed, allocator = allocator)
	defer delete(filename, allocator)

	out_path, cerr := driver.confine_path_to_workspace(repros_dir, filename, allocator)
	if cerr != .None {
		return "", false
	}

	if werr := os.write_entire_file(out_path, transmute([]u8)toml_content); werr != nil {
		delete(out_path, allocator)
		return "", false
	}
	return out_path, true
}

// Resolve `--replay <seed|file>` target to a `.e2e.toml` path.
@(require_results)
resolve_repro_path :: proc(
	target: string,
	workspace_root: string,
	cache_dir: string,
	cwd: string,
	allocator: mem.Allocator,
	repro_dir_override: string = "",
) -> (string, bool) {
	trimmed := strings.trim_space(target)
	if len(trimmed) == 0 {
		return "", false
	}

	// 1. Direct file path lookup (when it ends with .e2e.toml, contains a path separator, or exists on disk).
	cand := trimmed
	owns_cand := false
	if !filepath.is_abs(trimmed) && len(cwd) > 0 {
		if joined, jerr := filepath.join({cwd, trimmed}, allocator); jerr == .None {
			cand = joined
			owns_cand = true
		}
	}
	if os.is_file(cand) {
		if owns_cand {
			return cand, true
		}
		return clone_str(cand, allocator), true
	}
	if owns_cand {
		delete(cand, allocator)
	}
	if os.is_file(trimmed) {
		return clone_str(trimmed, allocator), true
	}

	// 2. Seed lookup inside `<cache_dir>/e2e/chaos-repros/*-<hex16>.e2e.toml`.
	seed_val, seed_ok := parse_seed(trimmed)
	if !seed_ok {
		return "", false
	}
	repros_dir, dir_ok := resolve_chaos_repros_dir(workspace_root, cache_dir, repro_dir_override, allocator)
	if !dir_ok || !os.is_directory(repros_dir) {
		delete(repros_dir, allocator)
		return "", false
	}
	defer delete(repros_dir, allocator)

	suffix := fmt.aprintf("-%016x.e2e.toml", seed_val, allocator = allocator)
	defer delete(suffix, allocator)

	entries, err := os.read_all_directory_by_path(repros_dir, allocator)
	if err != nil {
		return "", false
	}
	defer os.file_info_slice_delete(entries, allocator)

	matches, merr := make([dynamic]string, 0, 4, allocator)
	if merr != .None {
		return "", false
	}
	defer {
		for m in matches {
			delete(m, allocator)
		}
		delete(matches)
	}

	for fi in entries {
		if fi.type != .Regular {
			continue
		}
		if strings.has_suffix(fi.name, suffix) {
			if confined, cerr := driver.confine_path_to_workspace(repros_dir, fi.name, allocator); cerr == .None {
				_, _ = append(&matches, confined)
			}
		}
	}
	if len(matches) == 0 {
		return "", false
	}
	if len(matches) > 1 {
		slice.sort(matches[:])
	}
	return clone_str(matches[0], allocator), true
}

// Execute a recorded step list in a fresh isolated BrowserContext and evaluate all chaos oracles.
// Used by both Stufe B shrinker and `--replay` verification!
@(require_results)
run_recorded_steps_check :: proc(
	br: ^driver.Browser,
	steps: []Recorded_Step,
	base_url: string,
	viewport: string,
	opts: Chaos_Options,
	check_overflow_always: bool,
	allocator: mem.Allocator,
) -> (hit: Oracle_Hit, has_hit: bool) {
	if br == nil || br.cdp == nil || len(steps) == 0 {
		return {}, false
	}
	eff := effective_options(opts)
	toml_src := format_repro_toml("replay-probe", base_url, viewport, eff.seed, "replay", "", len(steps), len(steps), steps, allocator)
	defer delete(toml_src, allocator)

	sc, msg, perr := runner.parse_scenario_toml(toml_src, allocator)
	delete(msg, allocator)
	if perr != .None {
		return {}, false
	}
	defer runner.scenario_destroy(&sc)

	return run_scenario_oracle_probe(br, &sc, eff, check_overflow_always, allocator)
}

@(private = "file")
Probe_Hook_State :: struct {
	oc:                    Oracle_Context,
	check_overflow_always: bool,
	saw_dup_trigger:       bool,
	saw_overflow_trigger:  bool,
	dup_since_seq:         u64,
	hit:                   Oracle_Hit,
	has_hit:               bool,
	allocator:             mem.Allocator,
}

@(private = "file")
probe_on_session_ready :: proc(s: ^driver.Session, sc: ^runner.Scenario, user_data: rawptr) {
	st := (^Probe_Hook_State)(user_data)
	st.oc.session = s
	oracle_init_session(s, st.allocator)
	st.oc.telemetry_baseline = driver.capture_telemetry_baseline(s, st.allocator)
	st.oc.has_telemetry_baseline = true
}

@(private = "file")
probe_on_session_teardown :: proc(s: ^driver.Session, sc: ^runner.Scenario, user_data: rawptr) {
	oracle_teardown_session(s)
}

@(private = "file")
probe_before_step :: proc(
	s: ^driver.Session,
	sc: ^runner.Scenario,
	step: ^runner.Step,
	step_idx: int,
	user_data: rawptr,
) -> runner.Step_Hook_Action {
	st := (^Probe_Hook_State)(user_data)
	if step.kind == .Dblclick {
		_, _, nseq := cdp.session_telemetry_seqs(s.cdp, s.session_id)
		st.dup_since_seq = nseq
		st.saw_dup_trigger = true
	}
	if step.kind == .Fill || step.kind == .Viewport {
		st.saw_overflow_trigger = true
	}
	return .Continue
}

@(private = "file")
probe_after_step :: proc(
	s: ^driver.Session,
	sc: ^runner.Scenario,
	step: ^runner.Step,
	step_idx: int,
	res: ^runner.Step_Result,
	user_data: rawptr,
) -> bool {
	st := (^Probe_Hook_State)(user_data)
	if step.kind == .Goto && !st.oc.baseline.captured {
		oracle_capture_baseline(&st.oc, st.allocator)
	}
	if step.kind == .Dblclick || step.kind == .Click || step.kind == .Fill || step.kind == .Viewport {
		time.sleep(120 * time.Millisecond)
	}
	flags := Oracle_Check_Flags{
		check_overflow = st.check_overflow_always || st.saw_overflow_trigger,
		check_dup_post = st.saw_dup_trigger,
		dup_since_seq  = st.dup_since_seq,
	}
	if h, ok := oracle_check(&st.oc, flags, st.allocator); ok {
		if h.severity == "error" {
			st.hit = h
			st.has_hit = true
			return false
		}
		oracle_hit_destroy(&h)
	}
	if !res.ok && step.kind == .Expect {
		st.hit = Oracle_Hit{
			code      = clone_str(DIAG_X_CHAOS_EXPECT_RACE, st.allocator),
			severity  = clone_str("error", st.allocator),
			detail    = clone_str(res.error_msg, st.allocator),
			allocator = st.allocator,
		}
		st.has_hit = true
		return false
	}
	return true
}

@(require_results)
run_scenario_oracle_probe :: proc(
	br: ^driver.Browser,
	sc: ^runner.Scenario,
	opts: Chaos_Options,
	check_overflow_always: bool,
	allocator: mem.Allocator,
) -> (hit: Oracle_Hit, has_hit: bool) {
	state := Probe_Hook_State{
		oc = Oracle_Context{
			duplicate_post_policy      = opts.duplicate_post_policy,
			duplicate_post_window_ms   = opts.duplicate_post_window_ms,
			ignore_console_errors      = opts.ignore_console_errors,
			ignore_network_urls        = opts.ignore_network_urls,
			ignore_duplicate_post_urls = opts.ignore_duplicate_post_urls,
			allocator                  = allocator,
		},
		check_overflow_always = check_overflow_always,
		allocator             = allocator,
	}
	defer oracle_context_destroy(&state.oc)

	hooks := runner.Step_Hooks{
		on_session_ready    = probe_on_session_ready,
		on_session_teardown = probe_on_session_teardown,
		before_step         = probe_before_step,
		after_step          = probe_after_step,
		user_data           = &state,
	}

	rr, _ := runner.run_scenario(
		sc,
		runner.Run_Options{
			workspace_root                = opts.workspace_root,
			cache_dir                     = opts.cache_dir,
			base_url_override             = opts.base_url_override,
			existing_browser              = br,
			default_timeout_ms            = opts.default_timeout_ms,
			navigation_timeout_ms         = opts.navigation_timeout_ms,
			expect_timeout_ms             = opts.expect_timeout_ms + opts.network_hold_ms,
			testid_attr                   = opts.testid_attr,
			ignore_console_errors         = opts.ignore_console_errors,
			ignore_network_urls           = opts.ignore_network_urls,
			disable_screenshot_on_failure = true,
			step_hooks                    = &hooks,
		},
		allocator,
	)
	defer runner.run_result_destroy(&rr)

	if state.has_hit {
		return state.hit, true
	}
	return {}, false
}

// Shrink a Stufe B explorer step trace (pins step 0 `goto` and final step `N-1`, ddmin on middle `1..<N-1`).
@(require_results)
shrink_explorer_steps :: proc(
	br: ^driver.Browser,
	steps: []Recorded_Step,
	base_url: string,
	viewport: string,
	want_sig: Oracle_Signature,
	opts: Chaos_Options,
	allocator: mem.Allocator,
) -> []Recorded_Step {
	if len(steps) <= 2 || opts.no_shrink {
		out, _ := make([]Recorded_Step, len(steps), allocator)
		for st, i in steps {
			out[i] = recorded_step_clone(st, allocator)
		}
		return out
	}

	Mid_Ctx :: struct {
		br:        ^driver.Browser,
		all_steps: []Recorded_Step,
		base_url:  string,
		viewport:  string,
		want_sig:  Oracle_Signature,
		opts:      Chaos_Options,
		allocator: mem.Allocator,
	}

	pred :: proc(subset: []int, user_data: rawptr) -> bool {
		ctx := (^Mid_Ctx)(user_data)
		trial, terr := make([dynamic]Recorded_Step, 0, len(subset) + 2, ctx.allocator)
		if terr != .None {
			return false
		}
		defer delete(trial)
		_, _ = append(&trial, ctx.all_steps[0])
		for idx in subset {
			_, _ = append(&trial, ctx.all_steps[idx])
		}
		_, _ = append(&trial, ctx.all_steps[len(ctx.all_steps) - 1])

		check_ov := ctx.want_sig.code == DIAG_X_CHAOS_OVERFLOW
		h, ok := run_recorded_steps_check(ctx.br, trial[:], ctx.base_url, ctx.viewport, ctx.opts, check_ov, ctx.allocator)
		if !ok {
			return false
		}
		got_sig := make_oracle_signature(h.code, h.detail)
		matched := signature_matches(ctx.want_sig, got_sig)
		oracle_hit_destroy(&h)
		return matched
	}

	mid_indices, _ := make([]int, len(steps) - 2, allocator)
	defer delete(mid_indices, allocator)
	for i in 0 ..< len(mid_indices) {
		mid_indices[i] = i + 1
	}

	ctx := Mid_Ctx{
		br        = br,
		all_steps = steps,
		base_url  = base_url,
		viewport  = viewport,
		want_sig  = want_sig,
		opts      = opts,
		allocator = allocator,
	}

	// First try empty middle (only step 0 + final step) as a fast-path win!
	if pred(nil, &ctx) {
		out, _ := make([]Recorded_Step, 2, allocator)
		out[0] = recorded_step_clone(steps[0], allocator)
		out[1] = recorded_step_clone(steps[len(steps) - 1], allocator)
		return out
	}

	shrunk_mid := ddmin_indices(mid_indices, opts.max_shrink_attempts, opts.shrink_timeout_ms, pred, &ctx, allocator)
	defer delete(shrunk_mid, allocator)

	out, _ := make([]Recorded_Step, len(shrunk_mid) + 2, allocator)
	out[0] = recorded_step_clone(steps[0], allocator)
	for idx, i in shrunk_mid {
		out[i + 1] = recorded_step_clone(steps[idx], allocator)
	}
	out[len(out) - 1] = recorded_step_clone(steps[len(steps) - 1], allocator)
	return out
}

// Shrink a Stufe A scenario repro step trace (trim trailing steps + ddmin intermediate non-pinned steps).
@(require_results)
shrink_scenario_repro_steps :: proc(
	br: ^driver.Browser,
	steps: []Recorded_Step,
	base_url: string,
	viewport: string,
	want_sig: Oracle_Signature,
	opts: Chaos_Options,
	allocator: mem.Allocator,
) -> []Recorded_Step {
	if len(steps) <= 2 || opts.no_shrink {
		out, _ := make([]Recorded_Step, len(steps), allocator)
		for st, i in steps {
			out[i] = recorded_step_clone(st, allocator)
		}
		return out
	}

	eff_attempts := opts.max_shrink_attempts
	deadline := time.Tick{
		_nsec = time.tick_now()._nsec + i64(opts.shrink_timeout_ms) * i64(time.Millisecond),
	}
	check_ov := want_sig.code == DIAG_X_CHAOS_OVERFLOW

	// Phase 1: Trim trailing steps from the end while preserving exact oracle signature.
	cur_len := len(steps)
	attempts := 0
	for cur_len > 2 && attempts < eff_attempts / 2 && time.tick_now()._nsec < deadline._nsec {
		trial := steps[:cur_len - 1]
		attempts += 1
		h, ok := run_recorded_steps_check(br, trial, base_url, viewport, opts, check_ov, allocator)
		if ok {
			got_sig := make_oracle_signature(h.code, h.detail)
			matched := signature_matches(want_sig, got_sig)
			oracle_hit_destroy(&h)
			if matched {
				cur_len -= 1
				continue
			}
		}
		break
	}

	trimmed := steps[:cur_len]
	if len(trimmed) <= 2 || attempts >= eff_attempts || time.tick_now()._nsec >= deadline._nsec {
		out, _ := make([]Recorded_Step, len(trimmed), allocator)
		for st, i in trimmed {
			out[i] = recorded_step_clone(st, allocator)
		}
		return out
	}

	// Phase 2: ddmin intermediate steps while keeping step 0 and final step pinned.
	rem_opts := opts
	rem_opts.max_shrink_attempts = max(1, eff_attempts - attempts)
	return shrink_explorer_steps(br, trimmed, base_url, viewport, want_sig, rem_opts, allocator)
}

// Replay a saved `.e2e.toml` chaos repro (by seed or file path).
// Returns `repro_found = false` with `error_code = X9488` when missing or invalid!
@(require_results)
replay_repro :: proc(
	target: string,
	opts: Chaos_Options,
	cwd: string,
	allocator: mem.Allocator,
) -> (res: Chaos_Result, repro_found: bool) {
	t0 := time.tick_now()
	eff := effective_options(opts)

	path, found := resolve_repro_path(target, eff.workspace_root, eff.cache_dir, cwd, allocator, eff.repro_dir_override)
	if !found || len(path) == 0 {
		return Chaos_Result{
			mode         = clone_str("replay", allocator),
			target       = clone_str(target, allocator),
			seed         = eff.seed,
			passed       = false,
			duration_ms  = f64(time.tick_since(t0)) / f64(time.Millisecond),
			error_code   = clone_str(DIAG_X_CHAOS_REPRO_NOT_FOUND, allocator),
			error_detail = fmt.aprintf("E[%s] chaos repro not found for %q", DIAG_X_CHAOS_REPRO_NOT_FOUND, target, allocator = allocator),
			allocator    = allocator,
		}, false
	}
	defer delete(path, allocator)

	sc, msg, lerr := runner.load_scenario_file(path, allocator)
	if lerr != .None {
		det := fmt.aprintf("E[%s] invalid chaos repro %q: %s", DIAG_X_CHAOS_REPRO_NOT_FOUND, path, msg, allocator = allocator)
		delete(msg, allocator)
		return Chaos_Result{
			mode         = clone_str("replay", allocator),
			target       = clone_str(path, allocator),
			seed         = eff.seed,
			passed       = false,
			duration_ms  = f64(time.tick_since(t0)) / f64(time.Millisecond),
			error_code   = clone_str(DIAG_X_CHAOS_REPRO_NOT_FOUND, allocator),
			error_detail = det,
			allocator    = allocator,
		}, false
	}
	delete(msg, allocator)
	defer runner.scenario_destroy(&sc)

	br := eff.existing_browser
	owns_br := false
	if br == nil {
		launched, detail, berr := driver.browser_launch(eff.browser_opts, allocator)
		if berr != .None {
			return Chaos_Result{
				mode         = clone_str("replay", allocator),
				target       = clone_str(path, allocator),
				seed         = eff.seed,
				passed       = false,
				duration_ms  = f64(time.tick_since(t0)) / f64(time.Millisecond),
				error_code   = clone_str(driver.driver_error_code(berr), allocator),
				error_detail = detail,
				allocator    = allocator,
			}, true
		}
		delete(detail, allocator)
		br = launched
		owns_br = true
	}
	defer if owns_br {
		driver.browser_close(br)
	}

	hit, has_hit := run_scenario_oracle_probe(br, &sc, eff, false, allocator)
	if !has_hit {
		return Chaos_Result{
			mode           = clone_str("replay", allocator),
			target         = clone_str(path, allocator),
			seed           = eff.seed,
			passed         = true,
			profiles_run   = 1,
			steps_executed = len(sc.steps),
			duration_ms    = f64(time.tick_since(t0)) / f64(time.Millisecond),
			allocator      = allocator,
		}, true
	}

	findings, _ := make([]Chaos_Finding, 1, allocator)
	findings[0] = Chaos_Finding{
		code           = hit.code,
		severity       = hit.severity,
		profile        = clone_str("replay", allocator),
		scenario       = clone_str(sc.name, allocator),
		seed           = eff.seed,
		step_index     = -1,
		url            = hit.url,
		detail         = hit.detail,
		repro_path     = clone_str(path, allocator),
		shrunk_steps   = len(sc.steps),
		original_steps = len(sc.steps),
		allocator      = allocator,
	}
	return Chaos_Result{
		mode           = clone_str("replay", allocator),
		target         = clone_str(path, allocator),
		seed           = eff.seed,
		passed         = false,
		profiles_run   = 1,
		steps_executed = len(sc.steps),
		duration_ms    = f64(time.tick_since(t0)) / f64(time.Millisecond),
		findings       = findings,
		allocator      = allocator,
	}, true
}
