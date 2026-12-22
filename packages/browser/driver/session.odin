#+vet explicit-allocators
package browser_driver

import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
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
	ref_id:           string,
	backend_node_id:  i64,
	role:             string,
	name:             string,
	frame_id:         string,
	owner_session_id: string,
}

Cookie_Input :: struct {
	name:        string,
	value:       string,
	url:         string,
	domain:      string,
	path:        string,
	same_site:   string, // "", "Strict", "Lax", "None"
	expires:     f64,
	http_only:   bool,
	secure:      bool,
	has_expires: bool,
}

Download_Result :: struct {
	guid:               string,
	url:                string,
	suggested_filename: string,
	saved_path:         string,
	size_bytes:         i64,
	allocator:          mem.Allocator,
}

download_result_destroy :: proc(r: ^Download_Result) {
	if r == nil || r.allocator.procedure == nil {
		return
	}
	a := r.allocator
	delete(r.guid, a)
	delete(r.url, a)
	delete(r.suggested_filename, a)
	delete(r.saved_path, a)
	r^ = {}
}

Tab_Info :: struct {
	target_id:  string,
	session_id: string,
	url:        string,
	title:      string,
	attached:   bool,
}

tab_info_destroy :: proc(t: ^Tab_Info, allocator: mem.Allocator) {
	if t == nil || allocator.procedure == nil {
		return
	}
	delete(t.target_id, allocator)
	delete(t.session_id, allocator)
	delete(t.url, allocator)
	delete(t.title, allocator)
	t^ = {}
}

tab_info_slice_destroy :: proc(tabs: []Tab_Info, allocator: mem.Allocator) {
	for &t in tabs {
		tab_info_destroy(&t, allocator)
	}
	delete(tabs, allocator)
}

Switch_Tab_Options :: struct {
	index:          int,
	has_index:      bool,
	url_contains:   string,
	title_contains: string,
	latest:         bool,
}

Session_Options :: struct {
	viewport_width:      int,
	viewport_height:     int,
	device_scale_factor: f64,
	mobile:              bool,
	default_timeout_ms:  int,
	workspace_root:      string,
	artifacts_dir:       string,
	downloads_dir:       string,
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
	cdp:                   ^cdp.Client,
	browser_context_id:    string,
	target_id:             string,
	session_id:            string,
	viewport_width:        int,
	viewport_height:       int,
	device_scale_factor:   f64,
	mobile:                bool,
	default_timeout_ms:    int,
	workspace_root:        string,
	artifacts_dir:         string,
	downloads_dir:         string,
	consumed_download_seq: u64,
	testid_attr:           string,
	snapshot_gen:          u64,
	snapshot_nav_seq:      u64,
	ref_table:             map[string]Snapshot_Ref,
	tabs:                  [dynamic]Tab_Info,
	active_tab_idx:        int,
	mock_state:            ^Mock_State,
	screencast:            ^Screencast_State,
	last_error_detail:     string,
	allocator:             mem.Allocator,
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
		delete(v.owner_session_id, s.allocator)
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

	// 0. Enable browser-level target discovery so multi-tab / popup tracking sees all targets in this context.
	_ = cdp.send_fire_and_forget(cdp_client, "", "Target.setDiscoverTargets", `{"discover":true}`)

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

	tabs, tab_err := make([dynamic]Tab_Info, 0, 4, allocator)
	if tab_err != .None {
		delete(ref_tbl)
		delete(ws_root, allocator)
		delete(art_dir, allocator)
		delete(testid_attr, allocator)
		free(s, allocator)
		close_target_raw(cdp_client, target_id, allocator)
		dispose_browser_context_raw(cdp_client, browser_ctx_id, allocator)
		delete(session_id, allocator)
		delete(target_id, allocator)
		delete(browser_ctx_id, allocator)
		return nil, .Alloc_Failed
	}
	init_tid_c, _ := strings.clone(target_id, allocator)
	init_sid_c, _ := strings.clone(session_id, allocator)
	init_url_c, _ := strings.clone("about:blank", allocator)
	_, _ = append(&tabs, Tab_Info{
		target_id  = init_tid_c,
		session_id = init_sid_c,
		url        = init_url_c,
		attached   = true,
	})

	// Configure confined downloads directory (never leaks into host ~/Downloads!).
	downloads_dir := ""
	if len(opts.downloads_dir) > 0 {
		if abs_d, cerr := confine_path_to_workspace(
			opts.artifacts_dir if len(opts.artifacts_dir) > 0 else opts.workspace_root,
			opts.downloads_dir,
			allocator,
		); cerr == .None {
			downloads_dir = abs_d
		} else if abs_d2, aerr := os.get_absolute_path(opts.downloads_dir, allocator); aerr == nil {
			downloads_dir = abs_d2
		}
	} else if len(art_dir) > 0 {
		if joined, jerr := filepath.join({art_dir, "downloads"}, allocator); jerr == .None {
			if abs_d, aerr := os.get_absolute_path(joined, allocator); aerr == nil {
				delete(joined, allocator)
				downloads_dir = abs_d
			} else {
				downloads_dir = joined
			}
		}
	} else if len(ws_root) > 0 {
		if e2e_root, ejerr := filepath.join({ws_root, ".mimir", "cache", "e2e"}, allocator); ejerr == .None {
			ensure_artifacts_gitignore(e2e_root, allocator)
			delete(e2e_root, allocator)
		}
		if joined, jerr := filepath.join({ws_root, ".mimir", "cache", "e2e", "downloads"}, allocator); jerr == .None {
			if abs_d, aerr := os.get_absolute_path(joined, allocator); aerr == nil {
				delete(joined, allocator)
				downloads_dir = abs_d
			} else {
				downloads_dir = joined
			}
		}
	}

	s^ = Session{
		cdp                   = cdp_client,
		browser_context_id    = browser_ctx_id,
		target_id             = target_id,
		session_id            = session_id,
		viewport_width        = vw,
		viewport_height       = vh,
		device_scale_factor   = dpr,
		mobile                = opts.mobile,
		default_timeout_ms    = def_to,
		workspace_root        = ws_root,
		artifacts_dir         = art_dir,
		downloads_dir         = downloads_dir,
		consumed_download_seq = cdp.downloads_latest_seq(cdp_client),
		testid_attr           = testid_attr,
		ref_table             = ref_tbl,
		tabs                  = tabs,
		active_tab_idx        = 0,
		allocator             = allocator,
	}

	// Confine all downloads for this BrowserContext inside `s.downloads_dir`.
	if len(s.downloads_dir) > 0 {
		if !os.is_directory(s.downloads_dir) {
			_ = os.make_directory_all(s.downloads_dir, os.perm(0o755))
		}
		dw: cdp.JSON_Writer
		if cdp.jw_init(&dw, 160 + len(s.downloads_dir), allocator) == .None {
			cdp.jw_begin_object(&dw)
			cdp.jw_kv_string(&dw, "behavior", "allowAndName")
			cdp.jw_kv_string(&dw, "browserContextId", browser_ctx_id)
			cdp.jw_kv_string(&dw, "downloadPath", s.downloads_dir)
			cdp.jw_kv_bool(&dw, "eventsEnabled", true)
			cdp.jw_end_object(&dw)
			dl_res, _ := cdp.call(cdp_client, "", "Browser.setDownloadBehavior", cdp.jw_string(&dw), 5000, allocator)
			cdp.call_result_destroy(&dl_res)
			cdp.jw_destroy(&dw)
		}
	}

	// 4. Pipelined domain enables + B6 focus/lifecycle hardening + OOPIF auto-attach.
	setup_page_session_domains(cdp_client, session_id)

	// Synchronous fence: set initial viewport (waits until all pipelined enables above complete).
	_ = set_viewport(s, vw, vh, dpr, opts.mobile)
	if len(opts.color_scheme) > 0 || len(opts.reduced_motion) > 0 {
		_ = set_media(s, opts.color_scheme, opts.reduced_motion)
	}

	return s, .None
}

@(private = "file")
setup_page_session_domains :: proc(cdp_client: ^cdp.Client, session_id: string) {
	if cdp_client == nil || len(session_id) == 0 {
		return
	}
	cdp.session_telemetry_register(cdp_client, session_id)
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
	_ = cdp.send_fire_and_forget(
		cdp_client,
		session_id,
		"Target.setAutoAttach",
		`{"autoAttach":true,"waitForDebuggerOnStart":false,"flatten":true}`,
	)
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
		for &tab in s.tabs {
			if len(tab.target_id) > 0 {
				close_target_raw(s.cdp, tab.target_id, s.allocator)
			}
			if tab.attached && len(tab.session_id) > 0 {
				cdp.child_frames_remove_for_parent(s.cdp, tab.session_id)
				cdp.session_telemetry_remove(s.cdp, tab.session_id)
			}
		}
		if len(s.tabs) == 0 {
			close_target_raw(s.cdp, s.target_id, s.allocator)
			cdp.child_frames_remove_for_parent(s.cdp, s.session_id)
			cdp.session_telemetry_remove(s.cdp, s.session_id)
		}
		dispose_browser_context_raw(s.cdp, s.browser_context_id, s.allocator)
	}

	clear_ref_table(s)
	delete(s.ref_table)

	alloc := s.allocator
	for &tab in s.tabs {
		tab_info_destroy(&tab, alloc)
	}
	delete(s.tabs)
	delete(s.browser_context_id, alloc)
	delete(s.target_id, alloc)
	delete(s.session_id, alloc)
	delete(s.workspace_root, alloc)
	delete(s.artifacts_dir, alloc)
	delete(s.downloads_dir, alloc)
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

release_step_objects_on :: proc(s: ^Session, owner_session_id: string) {
	release_step_objects(s)
	if s != nil && s.cdp != nil && len(owner_session_id) > 0 && owner_session_id != s.session_id {
		_ = cdp.send_fire_and_forget(
			s.cdp,
			owner_session_id,
			"Runtime.releaseObjectGroup",
			`{"objectGroup":"mimir-step"}`,
		)
	}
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
	s.device_scale_factor = dpr if dpr > 0 else 1.0
	s.mobile = mobile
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

@(private = "file", require_results)
normalize_same_site :: proc "contextless" (raw: string) -> (string, bool) {
	switch raw {
	case "":
		return "", true
	case "Strict", "strict":
		return "Strict", true
	case "Lax", "lax":
		return "Lax", true
	case "None", "none":
		return "None", true
	}
	return "", false
}

set_cookie :: proc {
	set_cookie_simple,
	set_cookie_opts,
}

set_cookie_simple :: proc(s: ^Session, name, value, url: string) -> Driver_Error {
	return set_cookie_opts(s, Cookie_Input{name = name, value = value, url = url})
}

set_cookie_opts :: proc(s: ^Session, input: Cookie_Input) -> Driver_Error {
	if s == nil || len(input.name) == 0 {
		return .Invalid_Argument
	}
	clear_session_error(s)
	same_site, ss_ok := normalize_same_site(input.same_site)
	if !ss_ok {
		msg := fmt.aprintf("invalid same_site %q (expected Strict|Lax|None)", input.same_site, allocator = s.allocator)
		set_session_error(s, msg)
		delete(msg, s.allocator)
		return .Invalid_Argument
	}

	eff_url := input.url
	owns_url := false
	if len(eff_url) == 0 && len(input.domain) == 0 {
		if cur, cerr := current_url(s, s.allocator); cerr == .None {
			if strings.has_prefix(cur, "http://") || strings.has_prefix(cur, "https://") {
				eff_url = cur
				owns_url = true
			} else {
				delete(cur, s.allocator)
			}
		}
	}
	defer if owns_url {
		delete(eff_url, s.allocator)
	}

	w: cdp.JSON_Writer
	if cdp.jw_init(&w, 256, s.allocator) != .None {
		return .Alloc_Failed
	}
	defer cdp.jw_destroy(&w)
	cdp.jw_begin_object(&w)
	cdp.jw_kv_string(&w, "name", input.name)
	cdp.jw_kv_string(&w, "value", input.value)
	if len(eff_url) > 0 {
		cdp.jw_kv_string(&w, "url", eff_url)
	}
	if len(input.domain) > 0 {
		cdp.jw_kv_string(&w, "domain", input.domain)
	}
	if len(input.path) > 0 {
		cdp.jw_kv_string(&w, "path", input.path)
	}
	if input.http_only {
		cdp.jw_kv_bool(&w, "httpOnly", true)
	}
	if input.secure {
		cdp.jw_kv_bool(&w, "secure", true)
	}
	if len(same_site) > 0 {
		cdp.jw_kv_string(&w, "sameSite", same_site)
	}
	if input.has_expires {
		cdp.jw_kv_float(&w, "expires", input.expires)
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

// Retrieve cookies via `Network.getCookies`, returning a compact JSON array string.
@(require_results)
get_cookies :: proc(
	s: ^Session,
	urls: []string = nil,
	allocator: mem.Allocator = {},
) -> (string, Driver_Error) {
	if s == nil {
		return "", .Invalid_Argument
	}
	clear_session_error(s)
	out_alloc := allocator if allocator.procedure != nil else s.allocator

	w: cdp.JSON_Writer
	if cdp.jw_init(&w, 128, out_alloc) != .None {
		return "", .Alloc_Failed
	}
	defer cdp.jw_destroy(&w)
	cdp.jw_begin_object(&w)
	if len(urls) > 0 {
		cdp.jw_key(&w, "urls")
		cdp.jw_begin_array(&w)
		for u in urls {
			cdp.jw_string_val(&w, u)
		}
		cdp.jw_end_array(&w)
	}
	cdp.jw_end_object(&w)

	res, err := cdp.call(
		s.cdp,
		s.session_id,
		"Network.getCookies",
		cdp.jw_string(&w),
		effective_timeout(s, 0),
		out_alloc,
	)
	defer cdp.call_result_destroy(&res)
	if err != .None || !res.ok {
		set_session_error(s, res.remote_error_msg)
		return "", .CDP_Failed
	}

	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 512 * 1024}) != nil {
		return "", .Alloc_Failed
	}
	defer arena.destroy(&a)

	obj, ok := cdp.parse_result_object(&a, res.raw_frame)
	if !ok {
		return "", .CDP_Failed
	}
	if member, has_c := json.object_get(obj, "cookies"); has_c {
		sp := member.value.span
		if int(sp.start) < int(sp.end) && int(sp.end) <= len(res.raw_frame) {
			cloned, cerr := strings.clone(res.raw_frame[sp.start:sp.end], out_alloc)
			if cerr != .None {
				return "", .Alloc_Failed
			}
			return cloned, .None
		}
	}
	empty, cerr := strings.clone("[]", out_alloc)
	if cerr != .None {
		return "", .Alloc_Failed
	}
	return empty, .None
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

@(private = "file", require_results)
normalize_storage_kind :: proc "contextless" (kind: string, allow_all: bool) -> (string, bool) {
	switch kind {
	case "local", "localStorage":
		return "localStorage", true
	case "session", "sessionStorage":
		return "sessionStorage", true
	case "", "all":
		if allow_all {
			return "all", true
		}
	}
	return "", false
}

// Set a key/value entry in `localStorage` or `sessionStorage` (`kind = "local" | "localStorage" | "session" | "sessionStorage"`).
// Strictly rejects invalid `kind` with `.Invalid_Argument`. Arguments are JSON-encoded (zero JS injection).
set_storage :: proc(s: ^Session, kind, key, value: string) -> Driver_Error {
	if s == nil || len(key) == 0 {
		return .Invalid_Argument
	}
	clear_session_error(s)
	target, ok := normalize_storage_kind(kind, false)
	if !ok {
		msg := fmt.aprintf("invalid storage kind %q (expected local|session)", kind, allocator = s.allocator)
		set_session_error(s, msg)
		delete(msg, s.allocator)
		return .Invalid_Argument
	}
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

// Remove a key from `localStorage` or `sessionStorage` (`kind = "local" | "localStorage" | "session" | "sessionStorage"`).
remove_storage :: proc(s: ^Session, kind, key: string) -> Driver_Error {
	if s == nil || len(key) == 0 {
		return .Invalid_Argument
	}
	clear_session_error(s)
	target, ok := normalize_storage_kind(kind, false)
	if !ok {
		msg := fmt.aprintf("invalid storage kind %q (expected local|session)", kind, allocator = s.allocator)
		set_session_error(s, msg)
		delete(msg, s.allocator)
		return .Invalid_Argument
	}
	kw: cdp.JSON_Writer
	if cdp.jw_init(&kw, 64 + len(key), s.allocator) != .None {
		return .Alloc_Failed
	}
	defer cdp.jw_destroy(&kw)
	cdp.jw_begin_array(&kw)
	cdp.jw_string_val(&kw, key)
	cdp.jw_end_array(&kw)

	expr := fmt.aprintf(
		"(function(a){{ window.%s.removeItem(a[0]); return true; }})(%s)",
		target,
		cdp.jw_string(&kw),
		allocator = s.allocator,
	)
	defer delete(expr, s.allocator)
	out, err := eval_string(s, expr, s.allocator)
	delete(out, s.allocator)
	return err
}

// Clear `localStorage`, `sessionStorage`, or both (`kind = "local" | "session" | "all" | ""`).
// Strictly rejects invalid `kind` with `.Invalid_Argument`.
clear_storage :: proc(s: ^Session, kind: string = "all") -> Driver_Error {
	if s == nil {
		return .Invalid_Argument
	}
	clear_session_error(s)
	target, ok := normalize_storage_kind(kind, true)
	if !ok {
		msg := fmt.aprintf("invalid storage kind %q (expected local|session|all)", kind, allocator = s.allocator)
		set_session_error(s, msg)
		delete(msg, s.allocator)
		return .Invalid_Argument
	}
	expr := "window.localStorage.clear(); window.sessionStorage.clear(); true"
	if target == "localStorage" {
		expr = "window.localStorage.clear(); true"
	} else if target == "sessionStorage" {
		expr = "window.sessionStorage.clear(); true"
	}
	out, err := eval_string(s, expr, s.allocator)
	delete(out, s.allocator)
	return err
}

// =============================================================================
// Confined Download Interception & Verification (`wait_download`)
// =============================================================================

@(private = "file", require_results)
sanitize_download_filename :: proc(suggested, fallback_guid: string, allocator: mem.Allocator) -> string {
	base := filepath.base(suggested)
	b := strings.builder_make(0, len(base), allocator)
	defer strings.builder_destroy(&b)
	for i in 0 ..< len(base) {
		ch := base[i]
		if ch == '/' || ch == '\\' || ch == 0 || ch < 0x20 || ch == 0x7F {
			strings.write_byte(&b, '_')
		} else {
			strings.write_byte(&b, ch)
		}
	}
	clean := strings.trim_space(strings.to_string(b))
	if len(clean) == 0 || clean == "." || clean == ".." || strings.contains(clean, "..") {
		c, _ := strings.clone(fallback_guid, allocator)
		return c
	}
	c, _ := strings.clone(clean, allocator)
	return c
}

// Wait for the next confined file download in `s.downloads_dir` to complete, move/expose it
// cleanly under `s.downloads_dir/<suggested_filename>`, and verify `filename_contains` / `min_bytes`.
@(require_results)
wait_download :: proc(
	s: ^Session,
	filename_contains: string = "",
	min_bytes: i64 = 0,
	timeout_ms: int = 0,
	allocator: mem.Allocator = {},
) -> (Download_Result, Driver_Error) {
	if s == nil {
		return {}, .Invalid_Argument
	}
	clear_session_error(s)
	if len(s.downloads_dir) == 0 {
		set_session_error(s, "downloads_dir is not configured on this browser session")
		return {}, .Invalid_Argument
	}
	out_alloc := allocator if allocator.procedure != nil else s.allocator
	eff := effective_timeout(s, timeout_ms)
	deadline := time.Tick{
		_nsec = time.tick_now()._nsec + i64(eff) * i64(time.Millisecond),
	}

	last_mismatch := ""
	defer delete(last_mismatch, out_alloc)

	for {
		entries := cdp.downloads_snapshot_since(s.cdp, s.consumed_download_seq, out_alloc)
		found_in_progress := false
		for e in entries {
			if e.state == .In_Progress {
				found_in_progress = true
				continue
			}
			if e.state == .Canceled {
				if e.session_id == s.session_id || len(e.session_id) == 0 {
					s.consumed_download_seq = e.seq
				}
				continue
			}
			// Completed download: verify the GUID file landed in THIS session's confined downloads_dir!
			guid_path, jerr := filepath.join({s.downloads_dir, e.guid}, out_alloc)
			if jerr != .None {
				continue
			}
			if !os.is_file(guid_path) {
				delete(guid_path, out_alloc)
				continue
			}

			// Consume this download monotonically so repeated wait_download calls see subsequent files.
			s.consumed_download_seq = e.seq

			if len(filename_contains) > 0 && !strings.contains(e.suggested_filename, filename_contains) {
				delete(last_mismatch, out_alloc)
				last_mismatch = fmt.aprintf(
					"download %q did not match filename_contains=%q",
					e.suggested_filename,
					filename_contains,
					allocator = out_alloc,
				)
				delete(guid_path, out_alloc)
				continue
			}

			size_bytes := e.received_bytes
			if fi, serr := os.stat(guid_path, out_alloc); serr == nil {
				size_bytes = fi.size
				os.file_info_delete(fi, out_alloc)
			}

			if min_bytes > 0 && size_bytes < min_bytes {
				msg := fmt.aprintf(
					"download %q size %d bytes < min_bytes %d",
					e.suggested_filename,
					size_bytes,
					min_bytes,
					allocator = out_alloc,
				)
				set_session_error(s, msg)
				delete(msg, out_alloc)
				delete(guid_path, out_alloc)
				cdp.download_entries_destroy(entries, out_alloc)
				return {}, .Invalid_Argument
			}

			// Rename `<downloads_dir>/<guid>` to confined `<downloads_dir>/<safe_filename>` (collision-safe).
			safe_name := sanitize_download_filename(e.suggested_filename, e.guid, out_alloc)
			defer delete(safe_name, out_alloc)

			final_path, fjerr := filepath.join({s.downloads_dir, safe_name}, out_alloc)
			if fjerr != .None {
				delete(guid_path, out_alloc)
				cdp.download_entries_destroy(entries, out_alloc)
				return {}, .Alloc_Failed
			}
			if os.exists(final_path) {
				delete(final_path, out_alloc)
				prefixed := fmt.aprintf("%s-%s", e.guid, safe_name, allocator = out_alloc)
				fp2, fjerr2 := filepath.join({s.downloads_dir, prefixed}, out_alloc)
				delete(prefixed, out_alloc)
				if fjerr2 != .None {
					delete(guid_path, out_alloc)
					cdp.download_entries_destroy(entries, out_alloc)
					return {}, .Alloc_Failed
				}
				final_path = fp2
			}
			if os.rename(guid_path, final_path) != nil {
				// Keep guid_path if rename failed for any reason.
				delete(final_path, out_alloc)
				final_path = guid_path
			} else {
				delete(guid_path, out_alloc)
			}

			guid_c, _ := strings.clone(e.guid, out_alloc)
			url_c, _ := strings.clone(e.url, out_alloc)
			fname_c, _ := strings.clone(e.suggested_filename, out_alloc)
			cdp.download_entries_destroy(entries, out_alloc)
			return Download_Result{
				guid               = guid_c,
				url                = url_c,
				suggested_filename = fname_c,
				saved_path         = final_path,
				size_bytes         = size_bytes,
				allocator          = out_alloc,
			}, .None
		}
		cdp.download_entries_destroy(entries, out_alloc)

		now := time.tick_now()
		if now._nsec >= deadline._nsec {
			if len(last_mismatch) > 0 {
				set_session_error(s, last_mismatch)
			} else if found_in_progress {
				set_session_error(s, "download started but did not complete before timeout")
			} else {
				set_session_error(s, "timed out waiting for file download")
			}
			return {}, .Timeout
		}
		rem_ms := int(time.tick_diff(now, deadline) / time.Millisecond)
		if rem_ms <= 0 {
			rem_ms = 1
		}
		cdp.downloads_wait(s.cdp, min(rem_ms, 100))
	}
}

// =============================================================================
// Multi-Tab & Popup Management (`wait_popup`, `switch_tab`, `close_tab`, `list_tabs`)
// =============================================================================

@(private = "file")
sync_tabs_from_cdp :: proc(s: ^Session) {
	if s == nil || s.cdp == nil {
		return
	}
	discovered := cdp.targets_for_context(s.cdp, s.browser_context_id, "page", s.allocator)
	defer cdp.target_info_slice_destroy(discovered, s.allocator)

	if len(discovered) == 0 {
		return
	}

	// Remove tabs that were closed externally, except never drop the currently active target if still attached.
	i := 0
	for i < len(s.tabs) {
		exists := false
		for d in discovered {
			if d.target_id == s.tabs[i].target_id {
				exists = true
				if len(d.url) > 0 {
					delete(s.tabs[i].url, s.allocator)
					s.tabs[i].url, _ = strings.clone(d.url, s.allocator)
				}
				if len(d.title) > 0 && (len(s.tabs[i].title) == 0 || (d.title != d.url && !strings.contains(d.title, "://"))) {
					delete(s.tabs[i].title, s.allocator)
					s.tabs[i].title, _ = strings.clone(d.title, s.allocator)
				}
				break
			}
		}
		if !exists && s.tabs[i].target_id != s.target_id {
			if s.tabs[i].attached && len(s.tabs[i].session_id) > 0 {
				cdp.child_frames_remove_for_parent(s.cdp, s.tabs[i].session_id)
				cdp.session_telemetry_remove(s.cdp, s.tabs[i].session_id)
			}
			tab_info_destroy(&s.tabs[i], s.allocator)
			ordered_remove(&s.tabs, i)
		} else {
			i += 1
		}
	}

	// Append newly discovered page targets belonging strictly to `s.browser_context_id`.
	for d in discovered {
		already := false
		for t in s.tabs {
			if t.target_id == d.target_id {
				already = true
				break
			}
		}
		if !already {
			tid_c, _ := strings.clone(d.target_id, s.allocator)
			url_c, _ := strings.clone(d.url, s.allocator)
			ttl_c, _ := strings.clone(d.title, s.allocator)
			_, _ = append(&s.tabs, Tab_Info{
				target_id = tid_c,
				url       = url_c,
				title     = ttl_c,
				attached  = false,
			})
		}
	}

	// Keep active_tab_idx aligned with s.target_id.
	for t, idx in s.tabs {
		if t.target_id == s.target_id {
			s.active_tab_idx = idx
			break
		}
	}
}

@(private = "file")
attach_and_activate_tab :: proc(s: ^Session, idx: int) -> Driver_Error {
	if s == nil || idx < 0 || idx >= len(s.tabs) {
		return .Invalid_Argument
	}

	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 512 * 1024}) != nil {
		return .Alloc_Failed
	}
	defer arena.destroy(&a)

	tab := &s.tabs[idx]
	newly_attached := false
	if !tab.attached || len(tab.session_id) == 0 {
		aw: cdp.JSON_Writer
		if cdp.jw_init(&aw, 128, s.allocator) != .None {
			return .Alloc_Failed
		}
		cdp.jw_begin_object(&aw)
		cdp.jw_kv_string(&aw, "targetId", tab.target_id)
		cdp.jw_kv_bool(&aw, "flatten", true)
		cdp.jw_end_object(&aw)

		att_res, att_err := cdp.call(s.cdp, "", "Target.attachToTarget", cdp.jw_string(&aw), 10_000, s.allocator)
		cdp.jw_destroy(&aw)
		defer cdp.call_result_destroy(&att_res)
		if att_err != .None || !att_res.ok {
			set_session_error(s, att_res.remote_error_msg)
			return .CDP_Failed
		}
		att_obj, att_ok := cdp.parse_result_object(&a, att_res.raw_frame)
		if !att_ok {
			return .CDP_Failed
		}
		sid_tmp, has_sid := json.object_get_string(att_obj, "sessionId")
		if !has_sid || len(sid_tmp) == 0 {
			return .CDP_Failed
		}
		delete(tab.session_id, s.allocator)
		tab.session_id, _ = strings.clone(sid_tmp, s.allocator)
		tab.attached = true
		newly_attached = true
		setup_page_session_domains(s.cdp, tab.session_id)
	}

	// Activate target in Chrome.
	act_w: cdp.JSON_Writer
	if cdp.jw_init(&act_w, 96, s.allocator) == .None {
		cdp.jw_begin_object(&act_w)
		cdp.jw_kv_string(&act_w, "targetId", tab.target_id)
		cdp.jw_end_object(&act_w)
		act_res, _ := cdp.call(s.cdp, "", "Target.activateTarget", cdp.jw_string(&act_w), 5000, s.allocator)
		cdp.call_result_destroy(&act_res)
		cdp.jw_destroy(&act_w)
	}

	// Switch active session pointers cleanly and clear stale `@eN` refs.
	delete(s.target_id, s.allocator)
	delete(s.session_id, s.allocator)
	s.target_id, _ = strings.clone(tab.target_id, s.allocator)
	s.session_id, _ = strings.clone(tab.session_id, s.allocator)
	s.active_tab_idx = idx
	clear_ref_table(s)
	s.snapshot_gen = 0
	s.snapshot_nav_seq = 0

	if newly_attached {
		_ = set_viewport(s, s.viewport_width, s.viewport_height, s.device_scale_factor, s.mobile)
	}
	return .None
}

// Wait for a new popup/tab to open in this BrowserContext, attach & switch to it, and return its Tab_Info.
@(require_results)
wait_popup :: proc(
	s: ^Session,
	timeout_ms: int = 0,
	allocator: mem.Allocator = {},
) -> (Tab_Info, Driver_Error) {
	if s == nil {
		return {}, .Invalid_Argument
	}
	clear_session_error(s)
	out_alloc := allocator if allocator.procedure != nil else s.allocator
	eff := effective_timeout(s, timeout_ms)
	deadline := time.Tick{
		_nsec = time.tick_now()._nsec + i64(eff) * i64(time.Millisecond),
	}

	popup_idx := -1
	for {
		sync_tabs_from_cdp(s)
		for tab, i in s.tabs {
			if !tab.attached && tab.target_id != s.target_id {
				popup_idx = i
				break
			}
		}
		if popup_idx >= 0 {
			break
		}
		now := time.tick_now()
		if now._nsec >= deadline._nsec {
			set_session_error(s, "timed out waiting for new popup/tab")
			return {}, .Timeout
		}
		rem_ms := int(time.tick_diff(now, deadline) / time.Millisecond)
		if rem_ms <= 0 {
			rem_ms = 1
		}
		cdp.targets_wait(s.cdp, min(rem_ms, 100))
	}

	if aerr := attach_and_activate_tab(s, popup_idx); aerr != .None {
		return {}, aerr
	}

	// Wait briefly for the popup document to commit & finish loading (handles both <a target="_blank"> and window.open).
	load_deadline := time.Tick{
		_nsec = min(deadline._nsec, time.tick_now()._nsec + i64(3000) * i64(time.Millisecond)),
	}
	for time.tick_now()._nsec < load_deadline._nsec {
		rs, rerr := eval_string(s, "document.readyState", s.allocator, 1500)
		if rerr == .None {
			is_complete := (rs == "complete")
			delete(rs, s.allocator)
			if is_complete {
				// If targetInfo already reported a non-about:blank URL while location.href is still about:blank,
				// give navigation a tiny moment to commit.
				sync_tabs_from_cdp(s)
				want_non_blank := s.active_tab_idx >= 0 && s.active_tab_idx < len(s.tabs) &&
					len(s.tabs[s.active_tab_idx].url) > 0 &&
					s.tabs[s.active_tab_idx].url != "about:blank"
				if want_non_blank {
					if cur_u, uerr := current_url(s, s.allocator); uerr == .None {
						still_blank := (cur_u == "about:blank" || len(cur_u) == 0)
						delete(cur_u, s.allocator)
						if !still_blank {
							break
						}
					}
				} else {
					break
				}
			}
		}
		time.sleep(25 * time.Millisecond)
	}

	cur_u, _ := current_url(s, out_alloc)
	cur_t, _ := page_title(s, out_alloc)
	if s.active_tab_idx >= 0 && s.active_tab_idx < len(s.tabs) {
		delete(s.tabs[s.active_tab_idx].url, s.allocator)
		delete(s.tabs[s.active_tab_idx].title, s.allocator)
		s.tabs[s.active_tab_idx].url, _ = strings.clone(cur_u, s.allocator)
		s.tabs[s.active_tab_idx].title, _ = strings.clone(cur_t, s.allocator)
	}

	tid_c, _ := strings.clone(s.target_id, out_alloc)
	sid_c, _ := strings.clone(s.session_id, out_alloc)
	return Tab_Info{
		target_id  = tid_c,
		session_id = sid_c,
		url        = cur_u,
		title      = cur_t,
		attached   = true,
	}, .None
}

@(private = "file")
refresh_attached_tabs_metadata :: proc(s: ^Session) {
	if s == nil || s.cdp == nil {
		return
	}
	for &tab in s.tabs {
		if !tab.attached || len(tab.session_id) == 0 {
			continue
		}
		if u, uerr := eval_string_on(s, tab.session_id, "window.location.href", s.allocator, 1500); uerr == .None {
			if len(u) > 0 {
				delete(tab.url, s.allocator)
				tab.url = u
			} else {
				delete(u, s.allocator)
			}
		}
		if t, terr := eval_string_on(s, tab.session_id, "document.title", s.allocator, 1500); terr == .None {
			delete(tab.title, s.allocator)
			tab.title = t
		}
	}
}

// Switch active tab by `index`, `url_contains`, `title_contains`, or `latest`.
switch_tab :: proc(s: ^Session, opts: Switch_Tab_Options) -> Driver_Error {
	if s == nil {
		return .Invalid_Argument
	}
	clear_session_error(s)
	sync_tabs_from_cdp(s)
	if len(opts.url_contains) > 0 || len(opts.title_contains) > 0 {
		refresh_attached_tabs_metadata(s)
	}

	if len(s.tabs) == 0 {
		set_session_error(s, "no tabs open in session")
		return .Invalid_Argument
	}

	target_idx := -1
	if opts.latest {
		target_idx = len(s.tabs) - 1
	} else if opts.has_index {
		if opts.index < 0 || opts.index >= len(s.tabs) {
			msg := fmt.aprintf("tab index %d out of range (open tabs: %d)", opts.index, len(s.tabs), allocator = s.allocator)
			set_session_error(s, msg)
			delete(msg, s.allocator)
			return .Invalid_Argument
		}
		target_idx = opts.index
	} else if len(opts.url_contains) > 0 || len(opts.title_contains) > 0 {
		for tab, i in s.tabs {
			url_ok := len(opts.url_contains) == 0 || strings.contains(tab.url, opts.url_contains)
			title_ok := len(opts.title_contains) == 0 || strings.contains(tab.title, opts.title_contains)
			if url_ok && title_ok {
				target_idx = i
				break
			}
		}
		if target_idx < 0 {
			msg := fmt.aprintf(
				"no tab matched url_contains=%q title_contains=%q (open tabs: %d)",
				opts.url_contains,
				opts.title_contains,
				len(s.tabs),
				allocator = s.allocator,
			)
			set_session_error(s, msg)
			delete(msg, s.allocator)
			return .Element_Not_Found
		}
	} else {
		set_session_error(s, "switch_tab requires index, url_contains, title_contains, or latest")
		return .Invalid_Argument
	}

	return attach_and_activate_tab(s, target_idx)
}

// Close the currently active tab (refuses closing the last remaining tab cleanly with `.Invalid_Argument`)
// and switch focus back to the previous open tab.
close_tab :: proc(s: ^Session) -> Driver_Error {
	if s == nil {
		return .Invalid_Argument
	}
	clear_session_error(s)
	sync_tabs_from_cdp(s)

	if len(s.tabs) <= 1 {
		set_session_error(s, "cannot close the last remaining tab")
		return .Invalid_Argument
	}

	cur_idx := s.active_tab_idx
	if cur_idx < 0 || cur_idx >= len(s.tabs) {
		cur_idx = len(s.tabs) - 1
	}

	closing := s.tabs[cur_idx]
	close_target_raw(s.cdp, closing.target_id, s.allocator)
	if closing.attached && len(closing.session_id) > 0 {
		cdp.child_frames_remove_for_parent(s.cdp, closing.session_id)
		cdp.session_telemetry_remove(s.cdp, closing.session_id)
	}
	tab_info_destroy(&s.tabs[cur_idx], s.allocator)
	ordered_remove(&s.tabs, cur_idx)

	next_idx := cur_idx - 1
	if next_idx < 0 {
		next_idx = 0
	}
	if next_idx >= len(s.tabs) {
		next_idx = len(s.tabs) - 1
	}
	return attach_and_activate_tab(s, next_idx)
}

// List all tabs currently open in this BrowserContext along with the active tab index.
@(require_results)
list_tabs :: proc(
	s: ^Session,
	allocator: mem.Allocator,
) -> (tabs: []Tab_Info, active_idx: int, err: Driver_Error) {
	if s == nil {
		return nil, -1, .Invalid_Argument
	}
	sync_tabs_from_cdp(s)
	refresh_attached_tabs_metadata(s)

	out, merr := make([]Tab_Info, len(s.tabs), allocator)
	if merr != .None {
		return nil, -1, .Alloc_Failed
	}
	for tab, i in s.tabs {
		tid_c, _ := strings.clone(tab.target_id, allocator)
		sid_c, _ := strings.clone(tab.session_id, allocator)
		u_c, _ := strings.clone(tab.url, allocator)
		ttl_c, _ := strings.clone(tab.title, allocator)
		out[i] = Tab_Info{
			target_id  = tid_c,
			session_id = sid_c,
			url        = u_c,
			title      = ttl_c,
			attached   = tab.attached,
		}
	}
	return out, s.active_tab_idx, .None
}

// Return compact JSON array of tabs in this BrowserContext.
@(require_results)
list_tabs_json :: proc(s: ^Session, allocator: mem.Allocator) -> (string, Driver_Error) {
	tabs, active_idx, err := list_tabs(s, allocator)
	if err != .None {
		return "", err
	}
	defer tab_info_slice_destroy(tabs, allocator)

	w: cdp.JSON_Writer
	if cdp.jw_init(&w, 256, allocator) != .None {
		return "", .Alloc_Failed
	}
	defer cdp.jw_destroy(&w)
	cdp.jw_begin_array(&w)
	for tab, i in tabs {
		cdp.jw_begin_object(&w)
		cdp.jw_kv_int(&w, "index", i64(i))
		cdp.jw_kv_bool(&w, "active", i == active_idx)
		cdp.jw_kv_string(&w, "target_id", tab.target_id)
		cdp.jw_kv_string(&w, "url", tab.url)
		cdp.jw_kv_string(&w, "title", tab.title)
		cdp.jw_end_object(&w)
	}
	cdp.jw_end_array(&w)
	if !cdp.jw_ok(&w) {
		return "", .Alloc_Failed
	}
	out, cerr := strings.clone(cdp.jw_string(&w), allocator)
	if cerr != .None {
		return "", .Alloc_Failed
	}
	return out, .None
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
	if s == nil {
		return "", .Invalid_Argument
	}
	return eval_string_on(s, s.session_id, expr, allocator, timeout_ms)
}

@(private = "file", require_results)
eval_string_on :: proc(
	s: ^Session,
	target_session_id: string,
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
		target_session_id,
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
