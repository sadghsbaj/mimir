#+vet explicit-allocators
package browser_chaos

import "core:crypto"
import "core:fmt"
import "core:mem"
import "core:strconv"
import "core:strings"
import driver "mimir_browser:driver"
import bproc "mimir_browser:proc"

// Stable AI-agent-first diagnostic codes for UI chaos testing (X9480..=X9489).
DIAG_X_CHAOS_EXCEPTION       :: "X9480"
DIAG_X_CHAOS_SERVER_5XX      :: "X9481"
DIAG_X_CHAOS_XSS             :: "X9482"
DIAG_X_CHAOS_DUPLICATE_POST  :: "X9483"
DIAG_X_CHAOS_WHITE_SCREEN    :: "X9484"
DIAG_X_CHAOS_SCROLL_LOCK     :: "X9485"
DIAG_X_CHAOS_OVERFLOW        :: "X9486"
DIAG_X_CHAOS_EXPECT_RACE     :: "X9487"
DIAG_X_CHAOS_REPRO_NOT_FOUND :: "X9488"
DIAG_X_CHAOS_STUCK_BUSY      :: "X9489"

DEFAULT_NETWORK_HOLD_MS        :: 600
DEFAULT_DUPLICATE_POST_WINDOW  :: 1000
DEFAULT_STUCK_BUSY_MS          :: 1500
DEFAULT_MAX_SHRINK_ATTEMPTS    :: 16
DEFAULT_SHRINK_TIMEOUT_MS      :: 30_000
DEFAULT_EXPLORER_MAX_STEPS     :: 40
DEFAULT_EXPLORER_TIME_MS       :: 30_000
DEFAULT_NETWORK_503_RATE       :: 0.25

Chaos_Profile :: enum u8 {
	Double_Click = 0,
	Network_Race,
	Network_503,
	Interrupt,
	Input_Edge,
}

Chaos_Profile_Set :: bit_set[Chaos_Profile]

DEFAULT_CHAOS_PROFILES :: Chaos_Profile_Set{
	.Double_Click,
	.Network_Race,
	.Interrupt,
	.Input_Edge,
}

ALL_CHAOS_PROFILES :: Chaos_Profile_Set{
	.Double_Click,
	.Network_Race,
	.Network_503,
	.Interrupt,
	.Input_Edge,
}

Duplicate_Post_Policy :: enum u8 {
	Error = 0,
	Warn,
	Off,
}

@(require_results)
profile_name :: proc "contextless" (p: Chaos_Profile) -> string {
	switch p {
	case .Double_Click:
		return "double-click"
	case .Network_Race:
		return "network-race"
	case .Network_503:
		return "network-503"
	case .Interrupt:
		return "interrupt"
	case .Input_Edge:
		return "input-edge"
	}
	return "unknown"
}

@(require_results)
parse_single_profile :: proc "contextless" (s: string) -> (Chaos_Profile, bool) {
	switch s {
	case "double-click", "double_click", "dblclick":
		return .Double_Click, true
	case "network-race", "network_race":
		return .Network_Race, true
	case "network-503", "network_503":
		return .Network_503, true
	case "interrupt", "interrupts":
		return .Interrupt, true
	case "input-edge", "input_edge":
		return .Input_Edge, true
	}
	return .Double_Click, false
}

// Parse a comma-separated chaos profile list (e.g. "double-click,network-race" or "all").
// Strict: rejects empty tokens and unknown names so CLI positional paths are never misparsed as profiles.
@(require_results)
parse_profile_csv :: proc(raw: string) -> (Chaos_Profile_Set, bool) {
	trimmed := strings.trim_space(raw)
	if len(trimmed) == 0 {
		return {}, false
	}
	out: Chaos_Profile_Set
	rest := trimmed
	for len(rest) > 0 {
		tok := rest
		if comma := strings.index_byte(rest, ','); comma >= 0 {
			tok = rest[:comma]
			rest = rest[comma + 1:]
			if len(rest) == 0 {
				return {}, false
			}
		} else {
			rest = ""
		}
		tok = strings.trim_space(tok)
		if len(tok) == 0 {
			return {}, false
		}
		if tok == "all" {
			out += ALL_CHAOS_PROFILES
			continue
		}
		if tok == "default" {
			out += DEFAULT_CHAOS_PROFILES
			continue
		}
		p, ok := parse_single_profile(tok)
		if !ok {
			return {}, false
		}
		out += {p}
	}
	return out, card(out) > 0
}

// Deterministic SplitMix64 PRNG (portable across Linux/macOS/ARM64/x86_64).
Rng :: struct {
	state: u64,
}

@(require_results)
rng_init :: proc "contextless" (seed: u64) -> Rng {
	return Rng{state = seed if seed != 0 else 0x9e3779b97f4a7c15}
}

@(require_results)
rng_next :: proc "contextless" (r: ^Rng) -> u64 {
	r.state += 0x9e3779b97f4a7c15
	z := r.state
	z = (z ~ (z >> 30)) * 0xbf58476d1ce4e5b9
	z = (z ~ (z >> 27)) * 0x94d049bb133111eb
	return z ~ (z >> 31)
}

@(require_results)
rng_intn :: proc "contextless" (r: ^Rng, n: int) -> int {
	if n <= 1 {
		return 0
	}
	return int(rng_next(r) % u64(n))
}

@(require_results)
rng_range_inclusive :: proc "contextless" (r: ^Rng, lo, hi: int) -> int {
	if hi <= lo {
		return lo
	}
	return lo + rng_intn(r, hi - lo + 1)
}

@(require_results)
rng_float01 :: proc "contextless" (r: ^Rng) -> f64 {
	// 53 bits of uniform precision in [0.0, 1.0).
	return f64(rng_next(r) >> 11) * (1.0 / 9007199254740992.0)
}

@(require_results)
generate_random_seed :: proc() -> u64 {
	buf: [8]u8
	crypto.rand_bytes(buf[:])
	v := u64(buf[0]) |
		(u64(buf[1]) << 8) |
		(u64(buf[2]) << 16) |
		(u64(buf[3]) << 24) |
		(u64(buf[4]) << 32) |
		(u64(buf[5]) << 40) |
		(u64(buf[6]) << 48) |
		(u64(buf[7]) << 56)
	if v == 0 {
		v = 0x517cc1b727220a95
	}
	return v
}

// Parse a u64 seed in decimal or hexadecimal (`0x...` / `0X...`).
@(require_results)
parse_seed :: proc(raw: string) -> (u64, bool) {
	s := strings.trim_space(raw)
	if len(s) == 0 {
		return 0, false
	}
	if strings.has_prefix(s, "0x") || strings.has_prefix(s, "0X") {
		hex := s[2:]
		if len(hex) == 0 {
			return 0, false
		}
		v, ok := strconv.parse_u64_of_base(hex, 16)
		return v, ok
	}
	v, ok := strconv.parse_u64_of_base(s, 10)
	if ok {
		return v, true
	}
	// Accept bare 16-char hex seed strings (e.g. copied from repro filenames).
	if len(s) == 16 {
		vh, hok := strconv.parse_u64_of_base(s, 16)
		return vh, hok
	}
	return 0, false
}

@(require_results)
format_seed_hex :: proc(seed: u64, allocator: mem.Allocator) -> string {
	return fmt.aprintf("0x%016x", seed, allocator = allocator)
}

Chaos_Fault_Kind :: enum u8 {
	None = 0,
	Double_Click,
	Network_Delay,
	Network_503,
	Viewport_Flip,
	Reload,
	Back_Forward,
	Escape_Key,
	Input_Edge,
}

Chaos_Fault :: struct {
	kind:          Chaos_Fault_Kind,
	step_index:    int,
	selector:      string,
	url_pattern:   string,
	method:        string,
	payload_name:  string,
	payload_value: string,
	delay_ms:      int,
	status:        int,
	viewport:      string,
}

chaos_fault_clone :: proc(src: Chaos_Fault, allocator: mem.Allocator) -> Chaos_Fault {
	return Chaos_Fault{
		kind          = src.kind,
		step_index    = src.step_index,
		selector      = clone_str(src.selector, allocator),
		url_pattern   = clone_str(src.url_pattern, allocator),
		method        = clone_str(src.method, allocator),
		payload_name  = clone_str(src.payload_name, allocator),
		payload_value = clone_str(src.payload_value, allocator),
		delay_ms      = src.delay_ms,
		status        = src.status,
		viewport      = clone_str(src.viewport, allocator),
	}
}

chaos_fault_destroy :: proc(f: ^Chaos_Fault, allocator: mem.Allocator) {
	if f == nil || allocator.procedure == nil {
		return
	}
	delete(f.selector, allocator)
	delete(f.url_pattern, allocator)
	delete(f.method, allocator)
	delete(f.payload_name, allocator)
	delete(f.payload_value, allocator)
	delete(f.viewport, allocator)
	f^ = {}
}

// Portable recorded step used by explorer, shrinker, and `.e2e.toml` repro exporter.
Recorded_Step :: struct {
	action:            string,
	name:              string,
	url:               string,
	selector:          string,
	target:            string,
	value:             string,
	text:              string,
	key:               string,
	preset:            string,
	color_scheme:      string,
	reduced_motion:    string,
	expr:              string,
	out:               string,
	mode:              string,
	format:            string,
	wait_until:        string,
	state:             string,
	attr:              string,
	prop:              string,
	contains:          string,
	axis:              string,
	prompt_text:       string,
	scope:             string,
	domain:            string,
	cookie_path:       string,
	same_site:         string,
	storage_kind:      string,
	filename_contains: string,
	url_contains:      string,
	title_contains:    string,
	method:            string,
	content_type:      string,
	body:              string,
	body_json:         string,
	body_file:         string,
	fail_reason:       string,
	expect_assert:     string,
	button:            string,
	headers:           [][2]string,
	files:             []string,
	width:             int,
	height:            int,
	timeout_ms:        int,
	delay_ms:          int,
	ms:                int,
	status:            int,
	times:             int,
	count:             int,
	max_depth:         int,
	max_bytes:         int,
	quality:           int,
	min_bytes:         int,
	tab_index:         int,
	drag_steps:        int,
	dx:                f64,
	dy:                f64,
	expires:           f64,
	accept:            bool,
	has_accept:        bool,
	has_prompt_text:   bool,
	interactive_only:  bool,
	exact:             bool,
	negate:            bool,
	has_count:         bool,
	http_only:         bool,
	secure:            bool,
	has_expires:       bool,
	has_tab_index:     bool,
	has_drag_steps:    bool,
	latest:            bool,
	passthrough:       bool,
}

recorded_step_clone :: proc(src: Recorded_Step, allocator: mem.Allocator) -> Recorded_Step {
	cloned_headers: [][2]string
	if len(src.headers) > 0 {
		if hs, err := make([][2]string, len(src.headers), allocator); err == .None {
			for h, i in src.headers {
				hs[i][0] = clone_str(h[0], allocator)
				hs[i][1] = clone_str(h[1], allocator)
			}
			cloned_headers = hs
		}
	}
	cloned_files: []string
	if len(src.files) > 0 {
		if fs, err := make([]string, len(src.files), allocator); err == .None {
			for f, i in src.files {
				fs[i] = clone_str(f, allocator)
			}
			cloned_files = fs
		}
	}
	return Recorded_Step{
		action            = clone_str(src.action, allocator),
		name              = clone_str(src.name, allocator),
		url               = clone_str(src.url, allocator),
		selector          = clone_str(src.selector, allocator),
		target            = clone_str(src.target, allocator),
		value             = clone_str(src.value, allocator),
		text              = clone_str(src.text, allocator),
		key               = clone_str(src.key, allocator),
		preset            = clone_str(src.preset, allocator),
		color_scheme      = clone_str(src.color_scheme, allocator),
		reduced_motion    = clone_str(src.reduced_motion, allocator),
		expr              = clone_str(src.expr, allocator),
		out               = clone_str(src.out, allocator),
		mode              = clone_str(src.mode, allocator),
		format            = clone_str(src.format, allocator),
		wait_until        = clone_str(src.wait_until, allocator),
		state             = clone_str(src.state, allocator),
		attr              = clone_str(src.attr, allocator),
		prop              = clone_str(src.prop, allocator),
		contains          = clone_str(src.contains, allocator),
		axis              = clone_str(src.axis, allocator),
		prompt_text       = clone_str(src.prompt_text, allocator),
		scope             = clone_str(src.scope, allocator),
		domain            = clone_str(src.domain, allocator),
		cookie_path       = clone_str(src.cookie_path, allocator),
		same_site         = clone_str(src.same_site, allocator),
		storage_kind      = clone_str(src.storage_kind, allocator),
		filename_contains = clone_str(src.filename_contains, allocator),
		url_contains      = clone_str(src.url_contains, allocator),
		title_contains    = clone_str(src.title_contains, allocator),
		method            = clone_str(src.method, allocator),
		content_type      = clone_str(src.content_type, allocator),
		body              = clone_str(src.body, allocator),
		body_json         = clone_str(src.body_json, allocator),
		body_file         = clone_str(src.body_file, allocator),
		fail_reason       = clone_str(src.fail_reason, allocator),
		expect_assert     = clone_str(src.expect_assert, allocator),
		button            = clone_str(src.button, allocator),
		headers           = cloned_headers,
		files             = cloned_files,
		width             = src.width,
		height            = src.height,
		timeout_ms        = src.timeout_ms,
		delay_ms          = src.delay_ms,
		ms                = src.ms,
		status            = src.status,
		times             = src.times,
		count             = src.count,
		max_depth         = src.max_depth,
		max_bytes         = src.max_bytes,
		quality           = src.quality,
		min_bytes         = src.min_bytes,
		tab_index         = src.tab_index,
		drag_steps        = src.drag_steps,
		dx                = src.dx,
		dy                = src.dy,
		expires           = src.expires,
		accept            = src.accept,
		has_accept        = src.has_accept,
		has_prompt_text   = src.has_prompt_text,
		interactive_only  = src.interactive_only,
		exact             = src.exact,
		negate            = src.negate,
		has_count         = src.has_count,
		http_only         = src.http_only,
		secure            = src.secure,
		has_expires       = src.has_expires,
		has_tab_index     = src.has_tab_index,
		has_drag_steps    = src.has_drag_steps,
		latest            = src.latest,
		passthrough       = src.passthrough,
	}
}

recorded_step_destroy :: proc(st: ^Recorded_Step, allocator: mem.Allocator) {
	if st == nil || allocator.procedure == nil {
		return
	}
	delete(st.action, allocator)
	delete(st.name, allocator)
	delete(st.url, allocator)
	delete(st.selector, allocator)
	delete(st.target, allocator)
	delete(st.value, allocator)
	delete(st.text, allocator)
	delete(st.key, allocator)
	delete(st.preset, allocator)
	delete(st.color_scheme, allocator)
	delete(st.reduced_motion, allocator)
	delete(st.expr, allocator)
	delete(st.out, allocator)
	delete(st.mode, allocator)
	delete(st.format, allocator)
	delete(st.wait_until, allocator)
	delete(st.state, allocator)
	delete(st.attr, allocator)
	delete(st.prop, allocator)
	delete(st.contains, allocator)
	delete(st.axis, allocator)
	delete(st.prompt_text, allocator)
	delete(st.scope, allocator)
	delete(st.domain, allocator)
	delete(st.cookie_path, allocator)
	delete(st.same_site, allocator)
	delete(st.storage_kind, allocator)
	delete(st.filename_contains, allocator)
	delete(st.url_contains, allocator)
	delete(st.title_contains, allocator)
	delete(st.method, allocator)
	delete(st.content_type, allocator)
	delete(st.body, allocator)
	delete(st.body_json, allocator)
	delete(st.body_file, allocator)
	delete(st.fail_reason, allocator)
	delete(st.expect_assert, allocator)
	delete(st.button, allocator)
	for h in st.headers {
		delete(h[0], allocator)
		delete(h[1], allocator)
	}
	delete(st.headers, allocator)
	for f in st.files {
		delete(f, allocator)
	}
	delete(st.files, allocator)
	st^ = {}
}

recorded_steps_destroy :: proc(steps: []Recorded_Step, allocator: mem.Allocator) {
	for &st in steps {
		recorded_step_destroy(&st, allocator)
	}
	delete(steps, allocator)
}

Chaos_Finding :: struct {
	code:           string,
	severity:       string, // "error" or "warning"
	profile:        string,
	scenario:       string,
	seed:           u64,
	step_index:     int,
	url:            string,
	detail:         string,
	repro_path:     string,
	shrunk_steps:   int,
	original_steps: int,
	faults:         []Chaos_Fault,
	allocator:      mem.Allocator,
}

chaos_finding_destroy :: proc(f: ^Chaos_Finding) {
	if f == nil || f.allocator.procedure == nil {
		return
	}
	a := f.allocator
	delete(f.code, a)
	delete(f.severity, a)
	delete(f.profile, a)
	delete(f.scenario, a)
	delete(f.url, a)
	delete(f.detail, a)
	delete(f.repro_path, a)
	for &fl in f.faults {
		chaos_fault_destroy(&fl, a)
	}
	delete(f.faults, a)
	f^ = {}
}

Chaos_Options :: struct {
	profiles:                   Chaos_Profile_Set,
	seed:                       u64,
	has_seed:                   bool,
	duplicate_post_policy:      Duplicate_Post_Policy,
	duplicate_post_window_ms:   int,
	network_hold_ms:            int,
	network_503_rate:           f64,
	stuck_busy_ms:              int,
	max_shrink_attempts:        int,
	shrink_timeout_ms:          int,
	no_shrink:                  bool,
	ignore_selectors:           []string,
	ignore_console_errors:      []string,
	ignore_network_urls:        []string,
	ignore_duplicate_post_urls: []string,
	workspace_root:             string,
	cache_dir:                  string,
	repro_dir_override:         string,
	base_url_override:          string,
	ephemeral_base_url:         bool,
	existing_browser:           ^driver.Browser,
	browser_opts:               bproc.Chrome_Options,
	default_timeout_ms:         int,
	navigation_timeout_ms:      int,
	expect_timeout_ms:          int,
	testid_attr:                string,
	viewport:                   string,
	max_steps:                  int,
	time_budget_ms:             int,
}

Chaos_Result :: struct {
	mode:              string, // "scenario", "explore", or "replay"
	target:            string,
	seed:              u64,
	passed:            bool,
	profiles_run:      int,
	steps_executed:    int,
	states_discovered: int,
	duration_ms:       f64,
	findings:          []Chaos_Finding,
	warnings:          []Chaos_Finding,
	error_code:        string,
	error_detail:      string,
	allocator:         mem.Allocator,
}

chaos_result_destroy :: proc(r: ^Chaos_Result) {
	if r == nil || r.allocator.procedure == nil {
		return
	}
	a := r.allocator
	delete(r.mode, a)
	delete(r.target, a)
	delete(r.error_code, a)
	delete(r.error_detail, a)
	for &f in r.findings {
		chaos_finding_destroy(&f)
	}
	delete(r.findings, a)
	for &w in r.warnings {
		chaos_finding_destroy(&w)
	}
	delete(r.warnings, a)
	r^ = {}
}

@(private)
clone_str :: proc(s: string, allocator: mem.Allocator) -> string {
	if len(s) == 0 {
		return ""
	}
	c, _ := strings.clone(s, allocator)
	return c
}

@(private)
effective_options :: proc(opts: Chaos_Options) -> Chaos_Options {
	eff := opts
	if card(eff.profiles) == 0 {
		eff.profiles = DEFAULT_CHAOS_PROFILES
	}
	if !eff.has_seed {
		eff.seed = generate_random_seed()
		eff.has_seed = true
	}
	if eff.duplicate_post_window_ms <= 0 {
		eff.duplicate_post_window_ms = DEFAULT_DUPLICATE_POST_WINDOW
	}
	if eff.network_hold_ms <= 0 {
		eff.network_hold_ms = DEFAULT_NETWORK_HOLD_MS
	}
	if eff.network_503_rate <= 0 {
		eff.network_503_rate = DEFAULT_NETWORK_503_RATE
	}
	if eff.stuck_busy_ms <= 0 {
		eff.stuck_busy_ms = DEFAULT_STUCK_BUSY_MS
	}
	if eff.max_shrink_attempts <= 0 {
		eff.max_shrink_attempts = DEFAULT_MAX_SHRINK_ATTEMPTS
	}
	if eff.shrink_timeout_ms <= 0 {
		eff.shrink_timeout_ms = DEFAULT_SHRINK_TIMEOUT_MS
	}
	if eff.max_steps <= 0 {
		eff.max_steps = DEFAULT_EXPLORER_MAX_STEPS
	}
	if eff.time_budget_ms <= 0 {
		eff.time_budget_ms = DEFAULT_EXPLORER_TIME_MS
	}
	if eff.default_timeout_ms <= 0 {
		eff.default_timeout_ms = 8_000
	}
	if eff.navigation_timeout_ms <= 0 {
		eff.navigation_timeout_ms = 15_000
	}
	if eff.expect_timeout_ms <= 0 {
		eff.expect_timeout_ms = 5_000
	}
	return eff
}
