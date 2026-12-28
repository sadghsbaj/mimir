#+vet explicit-allocators
package mimir_perf

import "core:mem"
import "mimir:diag"
import bproc "mimir_browser:proc"

// =============================================================================
// Diagnostic Code Partition: X19200..=X19249
// =============================================================================

PERF_DIAG_CODE_MIN :: diag.Diag_Code(19200)
PERF_DIAG_CODE_MAX :: diag.Diag_Code(19249)

DIAG_X_PERF_TARGET_NOT_FOUND   :: diag.Diag_Code(19200)
DIAG_X_PERF_INVALID_TARGET     :: diag.Diag_Code(19201)
DIAG_X_PERF_NODE_UNSUPPORTED   :: diag.Diag_Code(19202)
DIAG_X_PERF_WORKER_ERROR       :: diag.Diag_Code(19203)
DIAG_X_PERF_NOISY_RESULT       :: diag.Diag_Code(19204)
DIAG_X_PERF_LEAK_SUSPECT       :: diag.Diag_Code(19205)
DIAG_X_PERF_REGRESSION         :: diag.Diag_Code(19206)
DIAG_X_PERF_BASELINE_NOT_FOUND :: diag.Diag_Code(19207)
DIAG_X_PERF_STORE_ERROR        :: diag.Diag_Code(19208)
DIAG_X_PERF_BROWSER_ERROR      :: diag.Diag_Code(19209)
DIAG_X_PERF_DEV_SERVER_CAVEAT  :: diag.Diag_Code(19210)

#assert(DIAG_X_PERF_TARGET_NOT_FOUND   >= PERF_DIAG_CODE_MIN && DIAG_X_PERF_TARGET_NOT_FOUND   <= PERF_DIAG_CODE_MAX)
#assert(DIAG_X_PERF_INVALID_TARGET     >= PERF_DIAG_CODE_MIN && DIAG_X_PERF_INVALID_TARGET     <= PERF_DIAG_CODE_MAX)
#assert(DIAG_X_PERF_NODE_UNSUPPORTED   >= PERF_DIAG_CODE_MIN && DIAG_X_PERF_NODE_UNSUPPORTED   <= PERF_DIAG_CODE_MAX)
#assert(DIAG_X_PERF_WORKER_ERROR       >= PERF_DIAG_CODE_MIN && DIAG_X_PERF_WORKER_ERROR       <= PERF_DIAG_CODE_MAX)
#assert(DIAG_X_PERF_NOISY_RESULT       >= PERF_DIAG_CODE_MIN && DIAG_X_PERF_NOISY_RESULT       <= PERF_DIAG_CODE_MAX)
#assert(DIAG_X_PERF_LEAK_SUSPECT       >= PERF_DIAG_CODE_MIN && DIAG_X_PERF_LEAK_SUSPECT       <= PERF_DIAG_CODE_MAX)
#assert(DIAG_X_PERF_REGRESSION         >= PERF_DIAG_CODE_MIN && DIAG_X_PERF_REGRESSION         <= PERF_DIAG_CODE_MAX)
#assert(DIAG_X_PERF_BASELINE_NOT_FOUND >= PERF_DIAG_CODE_MIN && DIAG_X_PERF_BASELINE_NOT_FOUND <= PERF_DIAG_CODE_MAX)
#assert(DIAG_X_PERF_STORE_ERROR        >= PERF_DIAG_CODE_MIN && DIAG_X_PERF_STORE_ERROR        <= PERF_DIAG_CODE_MAX)
#assert(DIAG_X_PERF_BROWSER_ERROR      >= PERF_DIAG_CODE_MIN && DIAG_X_PERF_BROWSER_ERROR      <= PERF_DIAG_CODE_MAX)
#assert(DIAG_X_PERF_DEV_SERVER_CAVEAT  >= PERF_DIAG_CODE_MIN && DIAG_X_PERF_DEV_SERVER_CAVEAT  <= PERF_DIAG_CODE_MAX)

@(require_results)
perf_diag_code_string :: proc "contextless" (code: diag.Diag_Code) -> string {
	switch code {
	case DIAG_X_PERF_TARGET_NOT_FOUND:   return "X19200"
	case DIAG_X_PERF_INVALID_TARGET:     return "X19201"
	case DIAG_X_PERF_NODE_UNSUPPORTED:   return "X19202"
	case DIAG_X_PERF_WORKER_ERROR:       return "X19203"
	case DIAG_X_PERF_NOISY_RESULT:       return "X19204"
	case DIAG_X_PERF_LEAK_SUSPECT:       return "X19205"
	case DIAG_X_PERF_REGRESSION:         return "X19206"
	case DIAG_X_PERF_BASELINE_NOT_FOUND: return "X19207"
	case DIAG_X_PERF_STORE_ERROR:        return "X19208"
	case DIAG_X_PERF_BROWSER_ERROR:      return "X19209"
	case DIAG_X_PERF_DEV_SERVER_CAVEAT:  return "X19210"
	}
	return "X19203"
}

@(require_results)
perf_diag_slug :: proc "contextless" (code: diag.Diag_Code) -> string {
	switch code {
	case DIAG_X_PERF_TARGET_NOT_FOUND:   return "target_not_found"
	case DIAG_X_PERF_INVALID_TARGET:     return "invalid_target"
	case DIAG_X_PERF_NODE_UNSUPPORTED:   return "node_unsupported"
	case DIAG_X_PERF_WORKER_ERROR:       return "worker_error"
	case DIAG_X_PERF_NOISY_RESULT:       return "noisy_result"
	case DIAG_X_PERF_LEAK_SUSPECT:       return "leak_suspect"
	case DIAG_X_PERF_REGRESSION:         return "regression"
	case DIAG_X_PERF_BASELINE_NOT_FOUND: return "baseline_not_found"
	case DIAG_X_PERF_STORE_ERROR:        return "store_error"
	case DIAG_X_PERF_BROWSER_ERROR:      return "browser_error"
	case DIAG_X_PERF_DEV_SERVER_CAVEAT:  return "dev_server_caveat"
	}
	return "worker_error"
}

// =============================================================================
// Diagnostics & Statistics Types
// =============================================================================

Perf_Diag_Severity :: enum u8 {
	Warning = 0,
	Error   = 1,
}

Perf_Diag :: struct {
	code:     diag.Diag_Code,
	severity: Perf_Diag_Severity,
	target:   string,
	message:  string,
}

Stats_Summary :: struct {
	count:       int,
	min:         f64,
	max:         f64,
	p50:         f64,
	p95:         f64,
	p99:         f64,
	mean:        f64,
	iqr:         f64,
	cv_pct:      f64,
	ops_per_sec: f64,
}

OLS_Result :: struct {
	n:           int,
	slope:       f64,
	intercept:   f64,
	r2:          f64,
	t_stat:      f64,
	total_delta: f64,
}

MWU_Verdict :: enum u8 {
	Insufficient_Data = 0,
	Noise             = 1,
	Faster            = 2,
	Slower            = 3,
}

MWU_Result :: struct {
	n1:        int,
	n2:        int,
	u_stat:    f64,
	z_score:   f64,
	p_value:   f64,
	base_p50:  f64,
	curr_p50:  f64,
	delta_pct: f64,
	verdict:   MWU_Verdict,
}

@(require_results)
mwu_verdict_string :: proc "contextless" (v: MWU_Verdict) -> string {
	switch v {
	case .Insufficient_Data: return "INSUFFICIENT_DATA"
	case .Noise:             return "NOISE"
	case .Faster:            return "FASTER"
	case .Slower:            return "SLOWER"
	}
	return "NOISE"
}

// =============================================================================
// V8 CPU & Sampling Heap Profile Types (Shared by Node & Browser)
// =============================================================================

Hotspot_Entry :: struct {
	function_name: string,
	url:           string,
	file:          string,
	line:          int, // 1-based
	col:           int, // 0-based
	self_us:       f64,
	total_us:      f64,
	self_pct:      f64,
	total_pct:     f64,
	remapped:      bool,
}

CPU_Profile_Summary :: struct {
	total_us:    f64,
	active_us:   f64,
	gc_pct:      f64,
	idle_pct:    f64,
	program_pct: f64,
	hotspots:    []Hotspot_Entry,
	allocator:   mem.Allocator,
}

Alloc_Entry :: struct {
	function_name: string,
	url:           string,
	file:          string,
	line:          int, // 1-based
	col:           int, // 0-based
	total_bytes:   f64,
	bytes_per_op:  f64,
	mb_per_sec:    f64,
	pct:           f64,
	remapped:      bool,
}

Heap_Profile_Summary :: struct {
	total_bytes:  f64,
	bytes_per_op: f64,
	mb_per_sec:   f64,
	hotspots:     []Alloc_Entry,
	allocator:    mem.Allocator,
}

Memory_Snapshot :: struct {
	rss_bytes:           f64,
	heap_used_bytes:     f64,
	external_bytes:      f64,
	array_buffers_bytes: f64,
}

Leak_Result :: struct {
	ran:                bool,
	cycles:             int,
	ops_per_cycle:      int,
	heap_series:        []f64,
	external_series:    []f64,
	heap_ols:           OLS_Result,
	external_ols:       OLS_Result,
	heap_bytes_per_op:  f64,
	ext_bytes_per_op:   f64,
	heap_leak_suspect:  bool,
	ext_leak_suspect:   bool,
	leak_suspect:       bool,
}

// =============================================================================
// Stufe 1: Node / Library Profiling Types
// =============================================================================

Node_Run_Options :: struct {
	project_root:      string,
	cache_dir:         string,
	workspace_include: []string,
	workspace_ignore:  []string,
	respect_gitignore: bool,
	node_binary:       string,
	targets:        []string,
	filter:         string,
	args_json:      string,
	clone_args:     bool,
	iterations:     int, // 0 = adaptive (>= 30 samples)
	warmup_ms:      int, // < 0 = unset (use desc.warmupMs or default 250); 0 = skip warmup
	time_ms:        int, // default 500
	cpu_ms:         int, // default 500
	alloc_ms:       int, // default 300
	top_n:          int, // default 5
	no_profile:     bool,
	no_leak:        bool,
	leak_cycles:    int, // default 8
	stub_assets:    bool,
	timeout_ms:     int, // per-target worker timeout (default 60000)
	fail_on_leak:   bool,
}

Node_Bench_Result :: struct {
	target:         string, // e.g. "src/foo.ts#bar"
	file_path:      string,
	export_name:    string,
	ok:             bool,
	is_async:       bool,
	batch_ops:      int,
	error_code:     diag.Diag_Code,
	error_message:  string,
	samples_ns:     []f64,
	stats:          Stats_Summary,
	has_cpu:        bool,
	cpu:            CPU_Profile_Summary,
	has_heap:       bool,
	heap:           Heap_Profile_Summary,
	memory:         Memory_Snapshot,
	leak:           Leak_Result,
	noisy:          bool,
	allocator:      mem.Allocator,
}

Node_Run_Report :: struct {
	node_version: string,
	results:      []Node_Bench_Result,
	diags:        []Perf_Diag,
	ok:           bool,
	allocator:    mem.Allocator,
}

// =============================================================================
// Stufe 2: Browser / Web-App E2E Profiling Types
// =============================================================================

Browser_Leak_Mode :: enum u8 {
	Auto = 0,
	Full = 1,
	From = 2,
}

Browser_Vitals :: struct {
	ttfb_ms:           f64,
	dcl_ms:            f64,
	load_ms:           f64,
	fcp_ms:            f64,
	lcp_ms:            f64,
	cls:               f64,
	longtask_count:    int,
	longtask_max_ms:   f64,
	tbt_ms:            f64,
	has_ttfb:          bool,
	has_dcl:           bool,
	has_load:          bool,
	has_fcp:           bool,
	has_lcp:           bool,
}

Browser_Metrics_Delta :: struct {
	layout_count:             f64,
	layout_duration_ms:       f64,
	recalc_style_count:       f64,
	recalc_style_duration_ms: f64,
	script_duration_ms:       f64,
	task_duration_ms:         f64,
	js_heap_used_bytes:       f64,
	nodes:                    f64,
	js_event_listeners:       f64,
	documents:                f64,
	frames:                   f64,
	layout_thrashing_suspect: bool,
}

Browser_Leak_Result :: struct {
	ran:                   bool,
	cycles:                int,
	heap_series:           []f64,
	nodes_series:          []f64,
	listeners_series:      []f64,
	documents_series:      []f64,
	frames_series:         []f64,
	heap_ols:              OLS_Result,
	nodes_ols:             OLS_Result,
	listeners_ols:         OLS_Result,
	heap_leak_suspect:     bool,
	dom_leak_suspect:      bool,
	listener_leak_suspect: bool,
	leak_suspect:          bool,
}

Browser_Perf_Options :: struct {
	workspace_root:        string,
	cache_dir:             string,
	url:                   string,
	scenario_path:         string,
	base_url_override:     string,
	default_base_url:      string,
	browser_opts:          bproc.Chrome_Options,
	viewport:              string,
	runs:                  int, // default 1
	cpu:                   bool,
	leak:                  bool,
	leak_cycles:           int, // default 8 when leak=true
	leak_mode:             Browser_Leak_Mode,
	leak_from_step:        int, // 1-based when leak_mode == .From
	top_n:                 int, // default 5
	action_timeout_ms:     int,
	navigation_timeout_ms: int,
	expect_timeout_ms:     int,
	testid_attr:           string,
	ignore_console_errors: []string,
	ignore_network_urls:   []string,
	fail_on_leak:          bool,
}

Browser_Perf_Result :: struct {
	target:          string,
	url:             string,
	ok:              bool,
	runs:            int,
	error_code:      diag.Diag_Code,
	error_message:   string,
	duration_ms_arr: []f64, // per-run total flow duration in ms
	stats:           Stats_Summary, // stats over duration_ms_arr (in ms)
	vitals:          Browser_Vitals,
	metrics:         Browser_Metrics_Delta,
	has_cpu:         bool,
	cpu:             CPU_Profile_Summary,
	leak:            Browser_Leak_Result,
	dev_server_hit:  bool,
	dev_server_hint: string,
	diags:           []Perf_Diag,
	allocator:       mem.Allocator,
}

// =============================================================================
// SQLite Baseline & Comparison Types
// =============================================================================

Store_Error :: enum u8 {
	None = 0,
	Invalid_Name,
	Path_Escape,
	Not_Found,
	Schema_Mismatch,
	SQLite_Error,
	IO_Error,
	Alloc_Failed,
}

Baseline_Info :: struct {
	id:           i64,
	name:         string,
	mode:         string, // "node" | "e2e"
	created_at:   i64,    // Unix epoch seconds
	git_sha:      string,
	node_version: string,
	record_count: int,
}

Baseline_Record :: struct {
	target:             string,
	kind:               string, // "node" | "e2e"
	p50_ns:             f64,
	p95_ns:             f64,
	p99_ns:             f64,
	mean_ns:            f64,
	cv_pct:             f64,
	ops_per_sec:        f64,
	alloc_bytes_per_op: f64,
	gc_pct:             f64,
	leak_slope:         f64,
	leak_suspect:       bool,
	samples:            []f64, // ns/op for node, ns for e2e
	hotspots_json:      string,
	metrics_json:       string,
}

Baseline_Snapshot :: struct {
	info:      Baseline_Info,
	records:   []Baseline_Record,
	allocator: mem.Allocator,
}

Compare_Entry :: struct {
	target:            string,
	kind:              string, // "node" | "e2e"
	mwu:               MWU_Result,
	base_alloc_bop:    f64,
	curr_alloc_bop:    f64,
	base_gc_pct:       f64,
	curr_gc_pct:       f64,
	missing_in_base:   bool,
}

Compare_Report :: struct {
	baseline_name:  string,
	threshold_pct:  f64,
	entries:        []Compare_Entry,
	regressions:    int,
	improvements:   int,
	noise_count:    int,
	allocator:      mem.Allocator,
}

// =============================================================================
// Deterministic Destroyers (Zero-Leak Ownership)
// =============================================================================

cpu_profile_summary_destroy :: proc(s: ^CPU_Profile_Summary) {
	if s == nil || s.allocator.procedure == nil {
		return
	}
	a := s.allocator
	for h in s.hotspots {
		delete(h.function_name, a)
		delete(h.url, a)
		delete(h.file, a)
	}
	delete(s.hotspots, a)
	s^ = {}
}

heap_profile_summary_destroy :: proc(s: ^Heap_Profile_Summary) {
	if s == nil || s.allocator.procedure == nil {
		return
	}
	a := s.allocator
	for h in s.hotspots {
		delete(h.function_name, a)
		delete(h.url, a)
		delete(h.file, a)
	}
	delete(s.hotspots, a)
	s^ = {}
}

perf_diags_destroy :: proc(diags: []Perf_Diag, a: mem.Allocator) {
	if a.procedure == nil {
		return
	}
	for d in diags {
		delete(d.target, a)
		delete(d.message, a)
	}
	delete(diags, a)
}

node_bench_result_destroy :: proc(r: ^Node_Bench_Result) {
	if r == nil || r.allocator.procedure == nil {
		return
	}
	a := r.allocator
	delete(r.target, a)
	delete(r.file_path, a)
	delete(r.export_name, a)
	delete(r.error_message, a)
	delete(r.samples_ns, a)
	cpu_profile_summary_destroy(&r.cpu)
	heap_profile_summary_destroy(&r.heap)
	delete(r.leak.heap_series, a)
	delete(r.leak.external_series, a)
	r^ = {}
}

node_run_report_destroy :: proc(r: ^Node_Run_Report) {
	if r == nil || r.allocator.procedure == nil {
		return
	}
	a := r.allocator
	delete(r.node_version, a)
	for &res in r.results {
		node_bench_result_destroy(&res)
	}
	delete(r.results, a)
	perf_diags_destroy(r.diags, a)
	r^ = {}
}

browser_perf_result_destroy :: proc(r: ^Browser_Perf_Result) {
	if r == nil || r.allocator.procedure == nil {
		return
	}
	a := r.allocator
	delete(r.target, a)
	delete(r.url, a)
	delete(r.error_message, a)
	delete(r.duration_ms_arr, a)
	cpu_profile_summary_destroy(&r.cpu)
	delete(r.leak.heap_series, a)
	delete(r.leak.nodes_series, a)
	delete(r.leak.listeners_series, a)
	delete(r.leak.documents_series, a)
	delete(r.leak.frames_series, a)
	delete(r.dev_server_hint, a)
	perf_diags_destroy(r.diags, a)
	r^ = {}
}

baseline_info_destroy :: proc(info: ^Baseline_Info, a: mem.Allocator) {
	if info == nil || a.procedure == nil {
		return
	}
	delete(info.name, a)
	delete(info.mode, a)
	delete(info.git_sha, a)
	delete(info.node_version, a)
	info^ = {}
}

baseline_info_slice_destroy :: proc(list: []Baseline_Info, a: mem.Allocator) {
	if a.procedure == nil {
		return
	}
	for &item in list {
		baseline_info_destroy(&item, a)
	}
	delete(list, a)
}

baseline_record_destroy :: proc(rec: ^Baseline_Record, a: mem.Allocator) {
	if rec == nil || a.procedure == nil {
		return
	}
	delete(rec.target, a)
	delete(rec.kind, a)
	delete(rec.samples, a)
	delete(rec.hotspots_json, a)
	delete(rec.metrics_json, a)
	rec^ = {}
}

baseline_snapshot_destroy :: proc(snap: ^Baseline_Snapshot) {
	if snap == nil || snap.allocator.procedure == nil {
		return
	}
	a := snap.allocator
	baseline_info_destroy(&snap.info, a)
	for &rec in snap.records {
		baseline_record_destroy(&rec, a)
	}
	delete(snap.records, a)
	snap^ = {}
}

compare_report_destroy :: proc(rep: ^Compare_Report) {
	if rep == nil || rep.allocator.procedure == nil {
		return
	}
	a := rep.allocator
	delete(rep.baseline_name, a)
	for e in rep.entries {
		delete(e.target, a)
		delete(e.kind, a)
	}
	delete(rep.entries, a)
	rep^ = {}
}
