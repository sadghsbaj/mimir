#+vet explicit-allocators
package browser_driver

import "core:fmt"
import "core:mem"
import "core:strconv"
import "core:strings"
import "core:time"
import "mimir:arena"
import json "../../json"
import cdp "mimir_browser:cdp"
import bproc "mimir_browser:proc"

STEP_OBJECT_GROUP :: "mimir-step"

// Stable browser/E2E diagnostic codes partitioned in X9450..=X9499 (X9451 = browser not found).
DIAG_X_CDP_FAILED        :: "X9450"
DIAG_X_BROWSER_NOT_FOUND :: bproc.DIAG_X_BROWSER_NOT_FOUND // "X9451"
DIAG_X_LAUNCH_FAILED     :: "X9452"
DIAG_X_INVALID_LOCATOR   :: "X9453"
DIAG_X_ELEMENT_NOT_FOUND :: "X9454"
DIAG_X_AMBIGUOUS_LOCATOR :: "X9455"
DIAG_X_STALE_REF         :: "X9456"
DIAG_X_NOT_ACTIONABLE    :: "X9457"
DIAG_X_NOT_VISIBLE       :: "X9458"
DIAG_X_NOT_ENABLED       :: "X9459"
DIAG_X_NOT_EDITABLE      :: "X9460"
DIAG_X_OBSCURED          :: "X9461"
DIAG_X_TIMEOUT           :: "X9462"
DIAG_X_EVAL_ERROR        :: "X9463"
DIAG_X_INVALID_ARGUMENT  :: "X9464"
DIAG_X_PATH_ESCAPE       :: "X9465"
DIAG_X_IO_ERROR          :: "X9466"
DIAG_X_ALLOC_FAILED      :: "X9467"

Driver_Error :: enum u8 {
	None = 0,
	CDP_Failed,
	Browser_Not_Found,
	Launch_Failed,
	Invalid_Locator,
	Element_Not_Found,
	Ambiguous_Locator,
	Stale_Ref,
	Not_Actionable,
	Not_Visible,
	Not_Enabled,
	Not_Editable,
	Obscured,
	Timeout,
	Eval_Error,
	Invalid_Argument,
	Path_Escape,
	IO_Error,
	Alloc_Failed,
}

@(require_results)
driver_error_code :: proc "contextless" (err: Driver_Error) -> string {
	switch err {
	case .None:
		return ""
	case .CDP_Failed:
		return DIAG_X_CDP_FAILED
	case .Browser_Not_Found:
		return DIAG_X_BROWSER_NOT_FOUND
	case .Launch_Failed:
		return DIAG_X_LAUNCH_FAILED
	case .Invalid_Locator:
		return DIAG_X_INVALID_LOCATOR
	case .Element_Not_Found:
		return DIAG_X_ELEMENT_NOT_FOUND
	case .Ambiguous_Locator:
		return DIAG_X_AMBIGUOUS_LOCATOR
	case .Stale_Ref:
		return DIAG_X_STALE_REF
	case .Not_Actionable:
		return DIAG_X_NOT_ACTIONABLE
	case .Not_Visible:
		return DIAG_X_NOT_VISIBLE
	case .Not_Enabled:
		return DIAG_X_NOT_ENABLED
	case .Not_Editable:
		return DIAG_X_NOT_EDITABLE
	case .Obscured:
		return DIAG_X_OBSCURED
	case .Timeout:
		return DIAG_X_TIMEOUT
	case .Eval_Error:
		return DIAG_X_EVAL_ERROR
	case .Invalid_Argument:
		return DIAG_X_INVALID_ARGUMENT
	case .Path_Escape:
		return DIAG_X_PATH_ESCAPE
	case .IO_Error:
		return DIAG_X_IO_ERROR
	case .Alloc_Failed:
		return DIAG_X_ALLOC_FAILED
	}
	return DIAG_X_CDP_FAILED
}

Wait_Until :: enum u8 {
	Load = 0,
	DOM_Content_Loaded,
	Network_Idle,
	Commit,
}

Selector_Wait_State :: enum u8 {
	Visible = 0,
	Attached,
	Hidden,
	Detached,
}

Snapshot_Ref :: struct {
	ref_id:          string,
	backend_node_id: i64,
	role:            string,
	name:            string,
	frame_id:        string,
}

Session_Options :: struct {
	viewport_width:      int,
	viewport_height:     int,
	device_scale_factor: f64,
	mobile:              bool,
	default_timeout_ms:  int,
	workspace_root:      string,
	artifacts_dir:       string,
	color_scheme:        string,
	reduced_motion:      string,
	testid_attr:         string,
}

Browser :: struct {
	chrome:    ^bproc.Chrome_Process,
	cdp:       ^cdp.Client,
	allocator: mem.Allocator,
}

Session :: struct {
	cdp:                ^cdp.Client,
	browser_context_id: string,
	target_id:          string,
	session_id:         string,
	viewport_width:     int,
	viewport_height:    int,
	default_timeout_ms: int,
	workspace_root:     string,
	artifacts_dir:      string,
	testid_attr:        string,
	snapshot_gen:       u64,
	snapshot_nav_seq:   u64,
	ref_table:          map[string]Snapshot_Ref,
	mock_state:         ^Mock_State,
	screencast:         ^Screencast_State,
	last_error_detail:  string,
	allocator:          mem.Allocator,
}

@(require_results)
browser_launch :: proc(
	opts: bproc.Chrome_Options,
	allocator: mem.Allocator,
) -> (b: ^Browser, detail: string, err: Driver_Error) {
	cp, cdetail, cerr := bproc.chrome_launch(opts, allocator)
	if cerr != .None {
		if len(cdetail) == 0 {
			cdetail = fmt.aprintf("proc_err=%v", cerr, allocator = allocator)
		}
		if cerr == .Browser_Not_Found {
			return nil, cdetail, .Browser_Not_Found
		}
		return nil, cdetail, .Launch_Failed
	}

	client, cdp_err := cdp.connect(cp.ws_url, 10_000, allocator)
	if cdp_err != .None {
		bproc.chrome_close(cp)
		msg := fmt.aprintf("failed to connect CDP WebSocket: %v", cdp_err, allocator = allocator)
		return nil, msg, .CDP_Failed
	}

	br, aerr := new(Browser, allocator)
	if aerr != .None {
		cdp.destroy(client)
		bproc.chrome_close(cp)
		return nil, "", .Alloc_Failed
	}
	br^ = Browser{
		chrome    = cp,
		cdp       = client,
		allocator = allocator,
	}
	return br, "", .None
}

@(private = "file")
graceful_browser_close_cb :: proc(ctx: rawptr) {
	client := (^cdp.Client)(ctx)
	if client != nil {
		_ = cdp.send_fire_and_forget(client, "", "Browser.close", "{}")
	}
}

browser_close :: proc(b: ^Browser) {
	if b == nil {
		return
	}
	if b.chrome != nil {
		bproc.chrome_close(b.chrome, graceful_browser_close_cb, b.cdp)
		b.chrome = nil
	}
	if b.cdp != nil {
		cdp.destroy(b.cdp)
		b.cdp = nil
	}
	alloc := b.allocator
	free(b, alloc)
}

set_session_error :: proc(s: ^Session, detail: string) {
	if s == nil {
		return
	}
	if len(s.last_error_detail) > 0 {
		delete(s.last_error_detail, s.allocator)
		s.last_error_detail = ""
	}
	if len(detail) > 0 {
		s.last_error_detail, _ = strings.clone(detail, s.allocator)
	}
}

clear_session_error :: proc(s: ^Session) {
	set_session_error(s, "")
}

@(private)
clear_ref_table :: proc(s: ^Session) {
	if s == nil {
		return
	}
	for k, v in s.ref_table {
		delete(k, s.allocator)
		delete(v.ref_id, s.allocator)
		delete(v.role, s.allocator)
		delete(v.name, s.allocator)
		delete(v.frame_id, s.allocator)
	}
	clear(&s.ref_table)
}

@(private)
effective_timeout :: proc(s: ^Session, timeout_ms: int) -> int {
	if timeout_ms > 0 {
		return timeout_ms
	}
	if s != nil && s.default_timeout_ms > 0 {
		return s.default_timeout_ms
	}
	return 10_000
}

// Create an isolated BrowserContext + page target + flattened CDP session.
// Applies Concept Red-Team B6: Emulation.setFocusEmulationEnabled(true) and
// Page.setWebLifecycleState("active") so rAF/focus/animations run deterministically in headless.
@(require_results)
session_create :: proc(
	cdp_client: ^cdp.Client,
	opts: Session_Options,
	allocator: mem.Allocator,
) -> (^Session, Driver_Error) {
	if cdp_client == nil {
		return nil, .Invalid_Argument
	}

	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 2 * mem.Megabyte}) != nil {
		return nil, .Alloc_Failed
	}
	defer arena.destroy(&a)

	// 1. Target.createBrowserContext({disposeOnDetach: true})
	ctx_res, ctx_err := cdp.call(
		cdp_client,
		"",
		"Target.createBrowserContext",
		`{"disposeOnDetach":true}`,
		10_000,
		allocator,
	)
	defer cdp.call_result_destroy(&ctx_res)
	if ctx_err != .None || !ctx_res.ok {
		return nil, .CDP_Failed
	}
	ctx_obj, ctx_ok := cdp.parse_result_object(&a, ctx_res.raw_frame)
	if !ctx_ok {
		return nil, .CDP_Failed
	}
	ctx_id_tmp, has_ctx := json.object_get_string(ctx_obj, "browserContextId")
	if !has_ctx || len(ctx_id_tmp) == 0 {
		return nil, .CDP_Failed
	}
	browser_ctx_id, _ := strings.clone(ctx_id_tmp, allocator)

	// 2. Target.createTarget({url: "about:blank", browserContextId})
	arena.reset(&a)
	tw: cdp.JSON_Writer
	if cdp.jw_init(&tw, 128, allocator) != .None {
		delete(browser_ctx_id, allocator)
		return nil, .Alloc_Failed
	}
	cdp.jw_begin_object(&tw)
	cdp.jw_kv_string(&tw, "url", "about:blank")
	cdp.jw_kv_string(&tw, "browserContextId", browser_ctx_id)
	cdp.jw_end_object(&tw)

	tgt_res, tgt_err := cdp.call(
		cdp_client,
		"",
		"Target.createTarget",
		cdp.jw_string(&tw),
		10_000,
		allocator,
	)
	cdp.jw_destroy(&tw)
	defer cdp.call_result_destroy(&tgt_res)
	if tgt_err != .None || !tgt_res.ok {
		dispose_browser_context_raw(cdp_client, browser_ctx_id, allocator)
		delete(browser_ctx_id, allocator)
		return nil, .CDP_Failed
	}
	tgt_obj, tgt_ok := cdp.parse_result_object(&a, tgt_res.raw_frame)
	if !tgt_ok {
		dispose_browser_context_raw(cdp_client, browser_ctx_id, allocator)
		delete(browser_ctx_id, allocator)
		return nil, .CDP_Failed
	}
	tgt_id_tmp, has_tgt := json.object_get_string(tgt_obj, "targetId")
	if !has_tgt || len(tgt_id_tmp) == 0 {
		dispose_browser_context_raw(cdp_client, browser_ctx_id, allocator)
		delete(browser_ctx_id, allocator)
		return nil, .CDP_Failed
	}
	target_id, _ := strings.clone(tgt_id_tmp, allocator)

	// 3. Target.attachToTarget({targetId, flatten: true})
	arena.reset(&a)
	aw: cdp.JSON_Writer
	if cdp.jw_init(&aw, 128, allocator) != .None {
		close_target_raw(cdp_client, target_id, allocator)
		dispose_browser_context_raw(cdp_client, browser_ctx_id, allocator)
		delete(target_id, allocator)
		delete(browser_ctx_id, allocator)
		return nil, .Alloc_Failed
	}
	cdp.jw_begin_object(&aw)
	cdp.jw_kv_string(&aw, "targetId", target_id)
	cdp.jw_kv_bool(&aw, "flatten", true)
	cdp.jw_end_object(&aw)

	att_res, att_err := cdp.call(
		cdp_client,
		"",
		"Target.attachToTarget",
		cdp.jw_string(&aw),
		10_000,
		allocator,
	)
	cdp.jw_destroy(&aw)
	defer cdp.call_result_destroy(&att_res)
	if att_err != .None || !att_res.ok {
		close_target_raw(cdp_client, target_id, allocator)
		dispose_browser_context_raw(cdp_client, browser_ctx_id, allocator)
		delete(target_id, allocator)
		delete(browser_ctx_id, allocator)
		return nil, .CDP_Failed
	}
	att_obj, att_ok := cdp.parse_result_object(&a, att_res.raw_frame)
	if !att_ok {
		close_target_raw(cdp_client, target_id, allocator)
		dispose_browser_context_raw(cdp_client, browser_ctx_id, allocator)
		delete(target_id, allocator)
		delete(browser_ctx_id, allocator)
		return nil, .CDP_Failed
	}
	sid_tmp, has_sid := json.object_get_string(att_obj, "sessionId")
	if !has_sid || len(sid_tmp) == 0 {
		close_target_raw(cdp_client, target_id, allocator)
		dispose_browser_context_raw(cdp_client, browser_ctx_id, allocator)
		delete(target_id, allocator)
		delete(browser_ctx_id, allocator)
		return nil, .CDP_Failed
	}
	session_id, _ := strings.clone(sid_tmp, allocator)

	s, serr := new(Session, allocator)
	if serr != .None {
		close_target_raw(cdp_client, target_id, allocator)
		dispose_browser_context_raw(cdp_client, browser_ctx_id, allocator)
		delete(session_id, allocator)
		delete(target_id, allocator)
		delete(browser_ctx_id, allocator)
		return nil, .Alloc_Failed
	}

	ref_tbl, rerr := make(map[string]Snapshot_Ref, 32, allocator)
	if rerr != .None {
		free(s, allocator)
		close_target_raw(cdp_client, target_id, allocator)
		dispose_browser_context_raw(cdp_client, browser_ctx_id, allocator)
		delete(session_id, allocator)
		delete(target_id, allocator)
		delete(browser_ctx_id, allocator)
		return nil, .Alloc_Failed
	}

	ws_root := ""
	if len(opts.workspace_root) > 0 {
		ws_root, _ = strings.clone(opts.workspace_root, allocator)
	}
	art_dir := ""
	if len(opts.artifacts_dir) > 0 {
		art_dir, _ = strings.clone(opts.artifacts_dir, allocator)
	}
	testid_attr := ""
	if len(opts.testid_attr) > 0 {
		testid_attr, _ = strings.clone(opts.testid_attr, allocator)
	}

	vw := opts.viewport_width if opts.viewport_width > 0 else 1280
	vh := opts.viewport_height if opts.viewport_height > 0 else 720
	dpr := opts.device_scale_factor if opts.device_scale_factor > 0 else 1.0
	def_to := opts.default_timeout_ms if opts.default_timeout_ms > 0 else 10_000

	s^ = Session{
		cdp                = cdp_client,
		browser_context_id = browser_ctx_id,
		target_id          = target_id,
		session_id         = session_id,
		viewport_width     = vw,
		viewport_height    = vh,
		default_timeout_ms = def_to,
		workspace_root     = ws_root,
		artifacts_dir      = art_dir,
		testid_attr        = testid_attr,
		ref_table          = ref_tbl,
		allocator          = allocator,
	}

	// Register telemetry bucket for this session.
	cdp.session_telemetry_register(cdp_client, session_id)

	// 4. Pipelined domain enables + Concept Red-Team B6 focus/lifecycle hardening.
	_ = cdp.send_fire_and_forget(cdp_client, session_id, "Page.enable", "{}")
	_ = cdp.send_fire_and_forget(cdp_client, session_id, "DOM.enable", "{}")
	_ = cdp.send_fire_and_forget(cdp_client, session_id, "Runtime.enable", "{}")
	_ = cdp.send_fire_and_forget(cdp_client, session_id, "Network.enable", "{}")
	_ = cdp.send_fire_and_forget(cdp_client, session_id, "Log.enable", "{}")
	_ = cdp.send_fire_and_forget(cdp_client, session_id, "Accessibility.enable", "{}")
	_ = cdp.send_fire_and_forget(
		cdp_client,
		session_id,
		"Page.setLifecycleEventsEnabled",
		`{"enabled":true}`,
	)
	_ = cdp.send_fire_and_forget(
		cdp_client,
		session_id,
		"Emulation.setFocusEmulationEnabled",
		`{"enabled":true}`,
	)
	_ = cdp.send_fire_and_forget(
		cdp_client,
		session_id,
		"Page.setWebLifecycleState",
		`{"state":"active"}`,
	)

	// Synchronous fence: set initial viewport (waits until all pipelined enables above complete).
	_ = set_viewport(s, vw, vh, dpr, opts.mobile)
	if len(opts.color_scheme) > 0 || len(opts.reduced_motion) > 0 {
		_ = set_media(s, opts.color_scheme, opts.reduced_motion)
	}

	return s, .None
}

@(private = "file")
close_target_raw :: proc(c: ^cdp.Client, target_id: string, allocator: mem.Allocator) {
	if c == nil || len(target_id) == 0 {
		return
	}
	w: cdp.JSON_Writer
	if cdp.jw_init(&w, 96, allocator) == .None {
		defer cdp.jw_destroy(&w)
		cdp.jw_begin_object(&w)
		cdp.jw_kv_string(&w, "targetId", target_id)
		cdp.jw_end_object(&w)
		res, _ := cdp.call(c, "", "Target.closeTarget", cdp.jw_string(&w), 2000, allocator)
		cdp.call_result_destroy(&res)
	}
}

@(private = "file")
dispose_browser_context_raw :: proc(c: ^cdp.Client, ctx_id: string, allocator: mem.Allocator) {
	if c == nil || len(ctx_id) == 0 {
		return
	}
	w: cdp.JSON_Writer
	if cdp.jw_init(&w, 96, allocator) == .None {
		defer cdp.jw_destroy(&w)
		cdp.jw_begin_object(&w)
		cdp.jw_kv_string(&w, "browserContextId", ctx_id)
		cdp.jw_end_object(&w)
		res, _ := cdp.call(c, "", "Target.disposeBrowserContext", cdp.jw_string(&w), 2000, allocator)
		cdp.call_result_destroy(&res)
	}
}

session_close :: proc(s: ^Session) {
	if s == nil {
		return
	}
	if s.screencast != nil {
		res, _ := record_stop(s, "")
		recording_result_destroy(&res)
	}
	if s.mock_state != nil {
		mock_state_destroy(s)
	}
	if s.cdp != nil {
		close_target_raw(s.cdp, s.target_id, s.allocator)
		dispose_browser_context_raw(s.cdp, s.browser_context_id, s.allocator)
		cdp.session_telemetry_remove(s.cdp, s.session_id)
	}

	clear_ref_table(s)
	delete(s.ref_table)

	alloc := s.allocator
	delete(s.browser_context_id, alloc)
	delete(s.target_id, alloc)
	delete(s.session_id, alloc)
	delete(s.workspace_root, alloc)
	delete(s.artifacts_dir, alloc)
	delete(s.testid_attr, alloc)
	delete(s.last_error_detail, alloc)
	free(s, alloc)
}

// Release all RemoteObjects in the per-step objectGroup so Chrome's renderer heap never leaks.
release_step_objects :: proc(s: ^Session) {
	if s == nil || s.cdp == nil {
		return
	}
	_ = cdp.send_fire_and_forget(
		s.cdp,
		s.session_id,
		"Runtime.releaseObjectGroup",
		`{"objectGroup":"mimir-step"}`,
	)
}

set_viewport :: proc(
	s: ^Session,
	width, height: int,
	dpr: f64 = 1.0,
	mobile: bool = false,
) -> Driver_Error {
	if s == nil || width <= 0 || height <= 0 {
		return .Invalid_Argument
	}
	clear_session_error(s)
	w: cdp.JSON_Writer
	if cdp.jw_init(&w, 128, s.allocator) != .None {
		return .Alloc_Failed
	}
	defer cdp.jw_destroy(&w)
	cdp.jw_begin_object(&w)
	cdp.jw_kv_int(&w, "width", i64(width))
	cdp.jw_kv_int(&w, "height", i64(height))
	cdp.jw_kv_float(&w, "deviceScaleFactor", dpr if dpr > 0 else 1.0)
	cdp.jw_kv_bool(&w, "mobile", mobile)
	cdp.jw_end_object(&w)

	res, err := cdp.call(
		s.cdp,
		s.session_id,
		"Emulation.setDeviceMetricsOverride",
		cdp.jw_string(&w),
		effective_timeout(s, 0),
		s.allocator,
	)
	defer cdp.call_result_destroy(&res)
	if err != .None || !res.ok {
		set_session_error(s, res.remote_error_msg)
		return .CDP_Failed
	}
	s.viewport_width = width
	s.viewport_height = height
	return .None
}

@(require_results)
parse_viewport_preset :: proc(preset: string) -> (width, height: int, dpr: f64, mobile: bool, ok: bool) {
	switch preset {
	case "desktop":
		return 1440, 900, 1.0, false, true
	case "laptop":
		return 1280, 800, 1.0, false, true
	case "tablet":
		return 768, 1024, 2.0, true, true
	case "mobile":
		return 390, 844, 2.0, true, true
	}
	sep := strings.index_byte(preset, 'x')
	if sep < 0 {
		sep = strings.index_byte(preset, 'X')
	}
	if sep <= 0 || sep >= len(preset) - 1 {
		return 0, 0, 1.0, false, false
	}
	w, wok := strconv.parse_int(preset[:sep])
	h, hok := strconv.parse_int(preset[sep + 1:])
	if !wok || !hok || w <= 0 || h <= 0 || w > 16384 || h > 16384 {
		return 0, 0, 1.0, false, false
	}
	return w, h, 1.0, false, true
}

set_viewport_preset :: proc(s: ^Session, preset: string) -> Driver_Error {
	w, h, dpr, mobile, ok := parse_viewport_preset(preset)
	if !ok {
		return .Invalid_Argument
	}
	return set_viewport(s, w, h, dpr, mobile)
}

set_media :: proc(s: ^Session, color_scheme: string, reduced_motion: string) -> Driver_Error {
	if s == nil {
		return .Invalid_Argument
	}
	clear_session_error(s)
	w: cdp.JSON_Writer
	if cdp.jw_init(&w, 160, s.allocator) != .None {
		return .Alloc_Failed
	}
	defer cdp.jw_destroy(&w)

	cdp.jw_begin_object(&w)
	cdp.jw_key(&w, "features")
	cdp.jw_begin_array(&w)
	if len(color_scheme) > 0 {
		cdp.jw_begin_object(&w)
		cdp.jw_kv_string(&w, "name", "prefers-color-scheme")
		cdp.jw_kv_string(&w, "value", color_scheme)
		cdp.jw_end_object(&w)
	}
	if len(reduced_motion) > 0 {
		cdp.jw_begin_object(&w)
		cdp.jw_kv_string(&w, "name", "prefers-reduced-motion")
		cdp.jw_kv_string(&w, "value", reduced_motion)
		cdp.jw_end_object(&w)
	}
	cdp.jw_end_array(&w)
	cdp.jw_end_object(&w)

	res, err := cdp.call(
		s.cdp,
		s.session_id,
		"Emulation.setEmulatedMedia",
		cdp.jw_string(&w),
		effective_timeout(s, 0),
		s.allocator,
	)
	defer cdp.call_result_destroy(&res)
	if err != .None || !res.ok {
		set_session_error(s, res.remote_error_msg)
		return .CDP_Failed
	}
	return .None
}

set_cookie :: proc(s: ^Session, name, value, url: string) -> Driver_Error {
	if s == nil || len(name) == 0 {
		return .Invalid_Argument
	}
	clear_session_error(s)
	w: cdp.JSON_Writer
	if cdp.jw_init(&w, 160, s.allocator) != .None {
		return .Alloc_Failed
	}
	defer cdp.jw_destroy(&w)
	cdp.jw_begin_object(&w)
	cdp.jw_kv_string(&w, "name", name)
	cdp.jw_kv_string(&w, "value", value)
	if len(url) > 0 {
		cdp.jw_kv_string(&w, "url", url)
	}
	cdp.jw_end_object(&w)

	res, err := cdp.call(
		s.cdp,
		s.session_id,
		"Network.setCookie",
		cdp.jw_string(&w),
		effective_timeout(s, 0),
		s.allocator,
	)
	defer cdp.call_result_destroy(&res)
	if err != .None || !res.ok {
		set_session_error(s, res.remote_error_msg)
		return .CDP_Failed
	}
	// B-P1-10: Verify Chrome reported `result.success == true`.
	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 256 * 1024}) == nil {
		defer arena.destroy(&a)
		if obj, ok := cdp.parse_result_object(&a, res.raw_frame); ok {
			if succ, has_s := json.object_get_bool(obj, "success"); has_s && !succ {
				set_session_error(s, "Network.setCookie returned success=false")
				return .CDP_Failed
			}
		}
	}
	return .None
}

clear_cookies :: proc(s: ^Session) -> Driver_Error {
	if s == nil {
		return .Invalid_Argument
	}
	clear_session_error(s)
	res, err := cdp.call(
		s.cdp,
		s.session_id,
		"Network.clearBrowserCookies",
		"{}",
		effective_timeout(s, 0),
		s.allocator,
	)
	defer cdp.call_result_destroy(&res)
	if err != .None || !res.ok {
		return .CDP_Failed
	}
	return .None
}

// Set a key/value entry in `localStorage` or `sessionStorage` (`kind = "local" | "session"`).
// Arguments are JSON-encoded (zero JS injection).
set_storage :: proc(s: ^Session, kind, key, value: string) -> Driver_Error {
	if s == nil || len(key) == 0 {
		return .Invalid_Argument
	}
	clear_session_error(s)
	target := "sessionStorage" if kind == "session" else "localStorage"
	kw: cdp.JSON_Writer
	if cdp.jw_init(&kw, 128 + len(key) + len(value), s.allocator) != .None {
		return .Alloc_Failed
	}
	defer cdp.jw_destroy(&kw)
	cdp.jw_begin_array(&kw)
	cdp.jw_string_val(&kw, key)
	cdp.jw_string_val(&kw, value)
	cdp.jw_end_array(&kw)

	expr := fmt.aprintf(
		"(function(a){{ window.%s.setItem(a[0], a[1]); return true; }})(%s)",
		target,
		cdp.jw_string(&kw),
		allocator = s.allocator,
	)
	defer delete(expr, s.allocator)
	out, err := eval_string(s, expr, s.allocator)
	delete(out, s.allocator)
	return err
}

// Clear `localStorage`, `sessionStorage`, or both (`kind = "local" | "session" | ""`).
clear_storage :: proc(s: ^Session, kind: string = "") -> Driver_Error {
	if s == nil {
		return .Invalid_Argument
	}
	clear_session_error(s)
	expr := "window.localStorage.clear(); window.sessionStorage.clear(); true"
	if kind == "local" {
		expr = "window.localStorage.clear(); true"
	} else if kind == "session" {
		expr = "window.sessionStorage.clear(); true"
	}
	out, err := eval_string(s, expr, s.allocator)
	delete(out, s.allocator)
	return err
}

// B-P0-6 & B-P1-6: Never match the OLD document's `readyState === "complete"`!
// Wait for the new navigation's load/DCL event (only consulting readyState after frame_navigated_seq advances).
@(private = "file")
wait_for_load_state :: proc(
	s: ^Session,
	wait_until: Wait_Until,
	prev_nav_seq: u64,
	timeout_ms: int,
) -> Driver_Error {
	if wait_until == .Commit {
		return .None
	}

	eff := effective_timeout(s, timeout_ms)
	deadline := time.Tick{
		_nsec = time.tick_now()._nsec + i64(eff) * i64(time.Millisecond),
	}

	// For .Network_Idle, first wait until DOMContentLoaded (or lifecycle networkIdle) fires,
	// then wait for the 500ms idle window!
	if wait_until == .Network_Idle {
		for {
			nav_seq, load_fired, dcl_fired, life_idle := cdp.session_nav_state(s.cdp, s.session_id)
			if life_idle {
				return .None
			}
			if dcl_fired || load_fired {
				break
			}
			if nav_seq > prev_nav_seq {
				rs, rerr := eval_string(s, "document.readyState", s.allocator)
				if rerr == .None {
					ready := rs == "complete" || rs == "interactive"
					delete(rs, s.allocator)
					if ready {
						break
					}
				}
			}
			if time.tick_now()._nsec >= deadline._nsec {
				return .Timeout
			}
			time.sleep(25 * time.Millisecond)
		}
		cdp.session_touch_network_activity(s.cdp, s.session_id)
		rem := int(time.tick_diff(time.tick_now(), deadline) / time.Millisecond)
		if rem <= 0 {
			rem = 1
		}
		return wait_for_network_idle(s, 500, rem)
	}

	for {
		nav_seq, load_fired, dcl_fired, _ := cdp.session_nav_state(s.cdp, s.session_id)
		done := load_fired if wait_until == .Load else (dcl_fired || load_fired)
		if done {
			return .None
		}
		// Only consult document.readyState AFTER frameNavigated confirms the new document committed!
		if nav_seq > prev_nav_seq {
			rs, rerr := eval_string(s, "document.readyState", s.allocator)
			if rerr == .None {
				ready := rs == "complete" || (wait_until == .DOM_Content_Loaded && rs == "interactive")
				delete(rs, s.allocator)
				if ready {
					return .None
				}
			}
		}
		if time.tick_now()._nsec >= deadline._nsec {
			return .Timeout
		}
		time.sleep(25 * time.Millisecond)
	}
}

goto :: proc(
	s: ^Session,
	url: string,
	wait_until: Wait_Until = .Load,
	timeout_ms: int = 0,
) -> Driver_Error {
	if s == nil || len(url) == 0 {
		return .Invalid_Argument
	}
	clear_session_error(s)
	prev_seq := cdp.session_nav_seq(s.cdp, s.session_id)
	cdp.session_reset_navigation_state(s.cdp, s.session_id)
	clear_ref_table(s)

	w: cdp.JSON_Writer
	if cdp.jw_init(&w, 128 + len(url), s.allocator) != .None {
		return .Alloc_Failed
	}
	defer cdp.jw_destroy(&w)
	cdp.jw_begin_object(&w)
	cdp.jw_kv_string(&w, "url", url)
	cdp.jw_end_object(&w)

	eff := effective_timeout(s, timeout_ms)
	res, err := cdp.call(s.cdp, s.session_id, "Page.navigate", cdp.jw_string(&w), eff, s.allocator)
	defer cdp.call_result_destroy(&res)
	if err != .None || !res.ok {
		set_session_error(s, res.remote_error_msg)
		return .Timeout if err == .Timeout else .CDP_Failed
	}

	has_loader_id := false
	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 512 * 1024}) == nil {
		defer arena.destroy(&a)
		if obj, ok := cdp.parse_result_object(&a, res.raw_frame); ok {
			if err_txt, has_err := json.object_get_string(obj, "errorText"); has_err && len(err_txt) > 0 {
				set_session_error(s, err_txt)
				return .CDP_Failed
			}
			if lid, has_lid := json.object_get_string(obj, "loaderId"); has_lid && len(lid) > 0 {
				has_loader_id = true
			}
		}
	}

	// Same-document hash/fragment navigation omits `loaderId` and will not fire a new load event.
	if !has_loader_id {
		return .None
	}
	return wait_for_load_state(s, wait_until, prev_seq, eff)
}

reload :: proc(s: ^Session, wait_until: Wait_Until = .Load, timeout_ms: int = 0) -> Driver_Error {
	if s == nil {
		return .Invalid_Argument
	}
	clear_session_error(s)
	prev_seq := cdp.session_nav_seq(s.cdp, s.session_id)
	cdp.session_reset_navigation_state(s.cdp, s.session_id)
	clear_ref_table(s)
	eff := effective_timeout(s, timeout_ms)
	res, err := cdp.call(s.cdp, s.session_id, "Page.reload", "{}", eff, s.allocator)
	defer cdp.call_result_destroy(&res)
	if err != .None || !res.ok {
		set_session_error(s, res.remote_error_msg)
		return .CDP_Failed
	}
	return wait_for_load_state(s, wait_until, prev_seq, eff)
}

back :: proc(s: ^Session, timeout_ms: int = 0) -> Driver_Error {
	if s == nil {
		return .Invalid_Argument
	}
	return navigate_history_delta(s, -1, timeout_ms)
}

forward :: proc(s: ^Session, timeout_ms: int = 0) -> Driver_Error {
	if s == nil {
		return .Invalid_Argument
	}
	return navigate_history_delta(s, 1, timeout_ms)
}

@(private = "file")
navigate_history_delta :: proc(s: ^Session, delta: int, timeout_ms: int) -> Driver_Error {
	clear_session_error(s)
	eff := effective_timeout(s, timeout_ms)
	res, err := cdp.call(s.cdp, s.session_id, "Page.getNavigationHistory", "{}", eff, s.allocator)
	defer cdp.call_result_destroy(&res)
	if err != .None || !res.ok {
		return .CDP_Failed
	}

	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 512 * 1024}) != nil {
		return .Alloc_Failed
	}
	defer arena.destroy(&a)

	obj, ok := cdp.parse_result_object(&a, res.raw_frame)
	if !ok {
		return .CDP_Failed
	}
	cur_idx, _ := json.object_get_int(obj, "currentIndex")
	entries, eok := json.object_get_array(obj, "entries")
	if !eok {
		return .CDP_Failed
	}
	target_idx := int(cur_idx) + delta
	if target_idx < 0 || target_idx >= len(entries) {
		return .None
	}
	entry_obj, ent_ok := json.value_object(&entries[target_idx])
	if !ent_ok {
		return .CDP_Failed
	}
	entry_id, has_id := json.object_get_int(entry_obj, "id")
	if !has_id {
		return .CDP_Failed
	}

	prev_seq := cdp.session_nav_seq(s.cdp, s.session_id)
	cdp.session_reset_navigation_state(s.cdp, s.session_id)
	clear_ref_table(s)

	w: cdp.JSON_Writer
	if cdp.jw_init(&w, 64, s.allocator) != .None {
		return .Alloc_Failed
	}
	defer cdp.jw_destroy(&w)
	cdp.jw_begin_object(&w)
	cdp.jw_kv_int(&w, "entryId", entry_id)
	cdp.jw_end_object(&w)

	nres, nerr := cdp.call(
		s.cdp,
		s.session_id,
		"Page.navigateToHistoryEntry",
		cdp.jw_string(&w),
		eff,
		s.allocator,
	)
	defer cdp.call_result_destroy(&nres)
	if nerr != .None || !nres.ok {
		return .CDP_Failed
	}
	return wait_for_load_state(s, .Load, prev_seq, eff)
}

wait_for_network_idle :: proc(s: ^Session, idle_ms: int = 500, timeout_ms: int = 0) -> Driver_Error {
	if s == nil {
		return .Invalid_Argument
	}
	eff := effective_timeout(s, timeout_ms)
	win := idle_ms if idle_ms > 0 else 500
	deadline := time.Tick{
		_nsec = time.tick_now()._nsec + i64(eff) * i64(time.Millisecond),
	}
	for {
		if cdp.session_is_network_idle(s.cdp, s.session_id, win) {
			return .None
		}
		if time.tick_now()._nsec >= deadline._nsec {
			return .Timeout
		}
		time.sleep(30 * time.Millisecond)
	}
}

@(require_results)
eval_json :: proc(
	s: ^Session,
	expr: string,
	allocator: mem.Allocator,
	timeout_ms: int = 0,
) -> (string, Driver_Error) {
	if s == nil || len(expr) == 0 {
		return "", .Invalid_Argument
	}
	w: cdp.JSON_Writer
	if cdp.jw_init(&w, 128 + len(expr), allocator) != .None {
		return "", .Alloc_Failed
	}
	defer cdp.jw_destroy(&w)
	cdp.jw_begin_object(&w)
	cdp.jw_kv_string(&w, "expression", expr)
	cdp.jw_kv_bool(&w, "awaitPromise", true)
	cdp.jw_kv_bool(&w, "returnByValue", true)
	cdp.jw_end_object(&w)

	res, err := cdp.call(
		s.cdp,
		s.session_id,
		"Runtime.evaluate",
		cdp.jw_string(&w),
		effective_timeout(s, timeout_ms),
		allocator,
	)
	defer cdp.call_result_destroy(&res)
	if err != .None || !res.ok {
		set_session_error(s, res.remote_error_msg)
		return "", .Timeout if err == .Timeout else .CDP_Failed
	}

	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 1024 * 1024}) != nil {
		return "", .Alloc_Failed
	}
	defer arena.destroy(&a)

	obj, ok := cdp.parse_result_object(&a, res.raw_frame)
	if !ok {
		return "", .CDP_Failed
	}
	if exc, has_exc := json.object_get_object(obj, "exceptionDetails"); has_exc {
		msg, _ := json.object_get_string(exc, "text")
		if eobj, eok := json.object_get_object(exc, "exception"); eok {
			if desc, dok := json.object_get_string(eobj, "description"); dok && len(desc) > 0 {
				msg = desc
			}
		}
		set_session_error(s, msg)
		return "", .Eval_Error
	}

	r_obj, r_ok := json.object_get_object(obj, "result")
	if !r_ok {
		return "", .CDP_Failed
	}
	val_member, has_val := json.object_get(r_obj, "value")
	if !has_val {
		u, _ := strings.clone("undefined", allocator)
		return u, .None
	}
	vspan := val_member.value.span
	if int(vspan.start) < int(vspan.end) && int(vspan.end) <= len(res.raw_frame) {
		cloned, cerr := strings.clone(res.raw_frame[vspan.start:vspan.end], allocator)
		if cerr != .None {
			return "", .Alloc_Failed
		}
		return cloned, .None
	}
	n, _ := strings.clone("null", allocator)
	return n, .None
}

@(require_results)
eval_string :: proc(
	s: ^Session,
	expr: string,
	allocator: mem.Allocator,
	timeout_ms: int = 0,
) -> (string, Driver_Error) {
	if s == nil || len(expr) == 0 {
		return "", .Invalid_Argument
	}
	w: cdp.JSON_Writer
	if cdp.jw_init(&w, 128 + len(expr), allocator) != .None {
		return "", .Alloc_Failed
	}
	defer cdp.jw_destroy(&w)
	cdp.jw_begin_object(&w)
	cdp.jw_kv_string(&w, "expression", expr)
	cdp.jw_kv_bool(&w, "awaitPromise", true)
	cdp.jw_kv_bool(&w, "returnByValue", true)
	cdp.jw_end_object(&w)

	res, err := cdp.call(
		s.cdp,
		s.session_id,
		"Runtime.evaluate",
		cdp.jw_string(&w),
		effective_timeout(s, timeout_ms),
		allocator,
	)
	defer cdp.call_result_destroy(&res)
	if err != .None || !res.ok {
		set_session_error(s, res.remote_error_msg)
		return "", .Timeout if err == .Timeout else .CDP_Failed
	}

	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 1024 * 1024}) != nil {
		return "", .Alloc_Failed
	}
	defer arena.destroy(&a)

	obj, ok := cdp.parse_result_object(&a, res.raw_frame)
	if !ok {
		return "", .CDP_Failed
	}
	if exc, has_exc := json.object_get_object(obj, "exceptionDetails"); has_exc {
		msg, _ := json.object_get_string(exc, "text")
		set_session_error(s, msg)
		return "", .Eval_Error
	}
	r_obj, r_ok := json.object_get_object(obj, "result")
	if !r_ok {
		return "", .CDP_Failed
	}
	val_member, has_val := json.object_get(r_obj, "value")
	if !has_val {
		return "", .None
	}
	switch val_member.value.kind {
	case .String:
		sv, _ := json.value_string(&val_member.value)
		c, _ := strings.clone(sv, allocator)
		return c, .None
	case .Int:
		iv, _ := json.value_int(&val_member.value)
		return fmt.aprintf("%d", iv, allocator = allocator), .None
	case .Float:
		fv, _ := json.value_float(&val_member.value)
		return fmt.aprintf("%g", fv, allocator = allocator), .None
	case .Bool:
		bv, _ := json.value_bool(&val_member.value)
		c, _ := strings.clone("true" if bv else "false", allocator)
		return c, .None
	case .Null:
		c, _ := strings.clone("", allocator)
		return c, .None
	case .Array, .Object:
		vspan := val_member.value.span
		if int(vspan.start) < int(vspan.end) && int(vspan.end) <= len(res.raw_frame) {
			c, _ := strings.clone(res.raw_frame[vspan.start:vspan.end], allocator)
			return c, .None
		}
		return "", .None
	}
	return "", .None
}

@(require_results)
current_url :: proc(s: ^Session, allocator: mem.Allocator) -> (string, Driver_Error) {
	return eval_string(s, "window.location.href", allocator)
}

@(require_results)
page_title :: proc(s: ^Session, allocator: mem.Allocator) -> (string, Driver_Error) {
	return eval_string(s, "document.title", allocator)
}

wait_for_url :: proc(
	s: ^Session,
	expected: string,
	contains: bool = true,
	timeout_ms: int = 0,
) -> Driver_Error {
	eff := effective_timeout(s, timeout_ms)
	deadline := time.Tick{
		_nsec = time.tick_now()._nsec + i64(eff) * i64(time.Millisecond),
	}
	for {
		u, err := current_url(s, s.allocator)
		if err == .None {
			matched := strings.contains(u, expected) if contains else (u == expected)
			delete(u, s.allocator)
			if matched {
				return .None
			}
		}
		if time.tick_now()._nsec >= deadline._nsec {
			return .Timeout
		}
		time.sleep(40 * time.Millisecond)
	}
}

wait_for_text :: proc(s: ^Session, text: string, timeout_ms: int = 0) -> Driver_Error {
	eff := effective_timeout(s, timeout_ms)
	deadline := time.Tick{
		_nsec = time.tick_now()._nsec + i64(eff) * i64(time.Millisecond),
	}
	for {
		body, err := eval_string(
			s,
			"(document.body && (document.body.innerText || document.body.textContent)) || ''",
			s.allocator,
		)
		if err == .None {
			matched := strings.contains(body, text)
			delete(body, s.allocator)
			if matched {
				return .None
			}
		}
		if time.tick_now()._nsec >= deadline._nsec {
			return .Timeout
		}
		time.sleep(40 * time.Millisecond)
	}
}
