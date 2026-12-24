#+vet explicit-allocators
package browser_runner

import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "core:strings"
import "mimir:arena"
import "mimir:source"
import json "../../json"
import toml "../../toml"

// Stable AI-agent-first diagnostic codes for runner & DSL (X9470..=X9479).
DIAG_X_DSL_PARSE         :: "X9470"
DIAG_X_DSL_UNKNOWN_KEY   :: "X9471"
DIAG_X_DSL_TYPE_MISMATCH :: "X9472"
DIAG_X_DSL_VALIDATION    :: "X9473"
DIAG_X_EXPECT_FAILED     :: "X9474"
DIAG_X_CONSOLE_ERROR     :: "X9475"
DIAG_X_NETWORK_ERROR     :: "X9476"
DIAG_X_BROWSER_LAUNCH    :: "X9452"

Runner_Error :: enum u8 {
	None = 0,
	Parse_Error,
	Validation_Error,
	IO_Error,
	Path_Escape,
	Browser_Failed,
	Step_Failed,
	Alloc_Failed,
}

Step_Kind :: enum u8 {
	Goto = 0,
	Reload,
	Back,
	Forward,
	Viewport,
	Media,
	Click,
	Dblclick,
	Hover,
	Drag,
	Fill,
	Type,
	Press,
	Select,
	Check,
	Uncheck,
	Upload,
	Scroll,
	Dialog,
	Wait,
	Wait_Download,
	Wait_Popup,
	Switch_Tab,
	Close_Tab,
	Tabs,
	Set_Cookie,
	Clear_Cookies,
	Get_Cookies,
	Set_Storage,
	Remove_Storage,
	Clear_Storage,
	Expect,
	Mock,
	Unmock,
	Eval,
	Snapshot,
	Screenshot,
	Record_Start,
	Record_Stop,
}

Expect_Kind :: enum u8 {
	None = 0,
	Visible,
	Hidden,
	Text,
	Text_Contains,
	Value,
	Checked,
	Unchecked,
	Enabled,
	Disabled,
	Count,
	Attr,
	URL,
	URL_Contains,
	Title,
	Title_Contains,
	Eval_Truthy,
	Console_Clean,
	Network_Ok,
	Style,
	No_Overflow,
}

Step :: struct {
	kind:             Step_Kind,
	expect_kind:      Expect_Kind,
	index:            int,
	name:             string,
	action_raw:       string,

	url:               string,
	selector:          string,
	target:            string,
	button:            string,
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

	// Cookie, storage, download, and multi-tab fields.
	domain:            string,
	cookie_path:       string,
	same_site:         string,
	storage_kind:      string,
	filename_contains: string,
	url_contains:      string,
	title_contains:    string,

	// Mock fields.
	method:            string,
	content_type:      string,
	body:              string,
	body_json:         string,
	body_file:         string,
	fail_reason:       string,
	headers:           [][2]string,
	files:             []string,

	// Numeric / bool fields.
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
	has_dx:            bool,
	has_dy:            bool,
	latest:            bool,
	passthrough:       bool,
}

Scenario :: struct {
	name:                  string,
	base_url:              string,
	viewport:              string,
	color_scheme:          string,
	reduced_motion:        string,
	timeout_ms:            int,
	fail_on_console_error: bool,
	fail_on_network_error: bool,
	ignore_console_errors: []string,
	ignore_network_urls:   []string,
	steps:                 []Step,
	allocator:             mem.Allocator,
}

step_destroy :: proc(st: ^Step, allocator: mem.Allocator) {
	delete(st.name, allocator)
	delete(st.action_raw, allocator)
	delete(st.url, allocator)
	delete(st.selector, allocator)
	delete(st.target, allocator)
	delete(st.button, allocator)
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

scenario_destroy :: proc(sc: ^Scenario) {
	if sc == nil || sc.allocator.procedure == nil {
		return
	}
	a := sc.allocator
	delete(sc.name, a)
	delete(sc.base_url, a)
	delete(sc.viewport, a)
	delete(sc.color_scheme, a)
	delete(sc.reduced_motion, a)
	for p in sc.ignore_console_errors {
		delete(p, a)
	}
	delete(sc.ignore_console_errors, a)
	for p in sc.ignore_network_urls {
		delete(p, a)
	}
	delete(sc.ignore_network_urls, a)
	for &st in sc.steps {
		step_destroy(&st, a)
	}
	delete(sc.steps, a)
	sc^ = {}
}

@(require_results)
step_kind_name :: proc "contextless" (k: Step_Kind) -> string {
	switch k {
	case .Goto:
		return "goto"
	case .Reload:
		return "reload"
	case .Back:
		return "back"
	case .Forward:
		return "forward"
	case .Viewport:
		return "viewport"
	case .Media:
		return "media"
	case .Click:
		return "click"
	case .Dblclick:
		return "dblclick"
	case .Hover:
		return "hover"
	case .Drag:
		return "drag"
	case .Fill:
		return "fill"
	case .Type:
		return "type"
	case .Press:
		return "press"
	case .Select:
		return "select"
	case .Check:
		return "check"
	case .Uncheck:
		return "uncheck"
	case .Upload:
		return "upload"
	case .Scroll:
		return "scroll"
	case .Dialog:
		return "dialog"
	case .Wait:
		return "wait"
	case .Wait_Download:
		return "wait_download"
	case .Wait_Popup:
		return "wait_popup"
	case .Switch_Tab:
		return "switch_tab"
	case .Close_Tab:
		return "close_tab"
	case .Tabs:
		return "tabs"
	case .Set_Cookie:
		return "set_cookie"
	case .Clear_Cookies:
		return "clear_cookies"
	case .Get_Cookies:
		return "get_cookies"
	case .Set_Storage:
		return "set_storage"
	case .Remove_Storage:
		return "remove_storage"
	case .Clear_Storage:
		return "clear_storage"
	case .Expect:
		return "expect"
	case .Mock:
		return "mock"
	case .Unmock:
		return "unmock"
	case .Eval:
		return "eval"
	case .Snapshot:
		return "snapshot"
	case .Screenshot:
		return "screenshot"
	case .Record_Start:
		return "record_start"
	case .Record_Stop:
		return "record_stop"
	}
	return "unknown"
}

@(require_results)
parse_step_kind :: proc "contextless" (s: string) -> (Step_Kind, bool) {
	switch s {
	case "goto":
		return .Goto, true
	case "reload":
		return .Reload, true
	case "back":
		return .Back, true
	case "forward":
		return .Forward, true
	case "viewport":
		return .Viewport, true
	case "media":
		return .Media, true
	case "click":
		return .Click, true
	case "dblclick":
		return .Dblclick, true
	case "hover":
		return .Hover, true
	case "drag":
		return .Drag, true
	case "fill":
		return .Fill, true
	case "type":
		return .Type, true
	case "press":
		return .Press, true
	case "select":
		return .Select, true
	case "check":
		return .Check, true
	case "uncheck":
		return .Uncheck, true
	case "upload":
		return .Upload, true
	case "scroll":
		return .Scroll, true
	case "dialog":
		return .Dialog, true
	case "wait":
		return .Wait, true
	case "wait_download":
		return .Wait_Download, true
	case "wait_popup":
		return .Wait_Popup, true
	case "switch_tab":
		return .Switch_Tab, true
	case "close_tab":
		return .Close_Tab, true
	case "tabs":
		return .Tabs, true
	case "set_cookie":
		return .Set_Cookie, true
	case "clear_cookies":
		return .Clear_Cookies, true
	case "get_cookies":
		return .Get_Cookies, true
	case "set_storage":
		return .Set_Storage, true
	case "remove_storage":
		return .Remove_Storage, true
	case "clear_storage":
		return .Clear_Storage, true
	case "expect":
		return .Expect, true
	case "mock":
		return .Mock, true
	case "unmock":
		return .Unmock, true
	case "eval":
		return .Eval, true
	case "snapshot":
		return .Snapshot, true
	case "screenshot":
		return .Screenshot, true
	case "record_start":
		return .Record_Start, true
	case "record_stop":
		return .Record_Stop, true
	}
	return .Goto, false
}

@(private = "file")
EXPECT_ASSERT_LIST :: "visible|hidden|text|text_contains|value|checked|unchecked|enabled|disabled|count|attr|url|url_contains|title|title_contains|eval|console_clean|network_ok|style|no_overflow"

@(private = "file")
parse_expect_kind :: proc "contextless" (s: string) -> (Expect_Kind, bool) {
	switch s {
	case "visible":
		return .Visible, true
	case "hidden":
		return .Hidden, true
	case "text":
		return .Text, true
	case "text_contains":
		return .Text_Contains, true
	case "value":
		return .Value, true
	case "checked":
		return .Checked, true
	case "unchecked":
		return .Unchecked, true
	case "enabled":
		return .Enabled, true
	case "disabled":
		return .Disabled, true
	case "count":
		return .Count, true
	case "attr", "attribute":
		return .Attr, true
	case "url":
		return .URL, true
	case "url_contains":
		return .URL_Contains, true
	case "title":
		return .Title, true
	case "title_contains":
		return .Title_Contains, true
	case "eval", "truthy":
		return .Eval_Truthy, true
	case "console_clean":
		return .Console_Clean, true
	case "network_ok":
		return .Network_Ok, true
	case "style":
		return .Style, true
	case "no_overflow":
		return .No_Overflow, true
	}
	return .None, false
}

@(private = "file")
infer_expect_kind :: proc(st: ^Step) {
	if st.expect_kind != .None {
		return
	}
	if len(st.expr) > 0 {
		st.expect_kind = .Eval_Truthy
		return
	}
	if st.has_count {
		st.expect_kind = .Count
		return
	}
	if len(st.attr) > 0 {
		st.expect_kind = .Attr
		return
	}
	if len(st.prop) > 0 {
		st.expect_kind = .Style
		return
	}
	if len(st.url) > 0 {
		st.expect_kind = .URL if st.exact else .URL_Contains
		return
	}
	if len(st.text) > 0 {
		st.expect_kind = .Text if st.exact else .Text_Contains
		return
	}
	if len(st.value) > 0 {
		st.expect_kind = .Value
		return
	}
	if len(st.selector) > 0 {
		st.expect_kind = .Visible
	}
}

@(private = "file")
is_valid_wait_until :: proc "contextless" (s: string) -> bool {
	switch s {
	case "", "load", "domcontentloaded", "dcl", "networkidle", "commit":
		return true
	}
	return false
}

@(private = "file")
is_valid_wait_state :: proc "contextless" (s: string) -> bool {
	switch s {
	case "", "visible", "attached", "hidden", "detached", "networkidle":
		return true
	}
	return false
}

@(private = "file")
is_valid_screenshot_mode :: proc "contextless" (s: string) -> bool {
	switch s {
	case "", "viewport", "full_page", "selector":
		return true
	}
	return false
}

@(private = "file")
is_valid_screenshot_format :: proc "contextless" (s: string) -> bool {
	switch s {
	case "", "png", "jpeg", "jpg":
		return true
	}
	return false
}

@(private = "file")
is_valid_same_site :: proc(s: string) -> bool {
	if len(s) == 0 {
		return true
	}
	return strings.equal_fold(s, "Strict") || strings.equal_fold(s, "Lax") || strings.equal_fold(s, "None")
}

@(private = "file")
is_valid_storage_kind :: proc "contextless" (s: string, allow_all: bool) -> bool {
	switch s {
	case "local", "localStorage", "session", "sessionStorage":
		return true
	case "", "all":
		return allow_all
	}
	return false
}

@(private = "file")
is_valid_drag_button :: proc "contextless" (s: string) -> bool {
	switch s {
	case "", "left", "right", "middle":
		return true
	}
	return false
}

// Hard upper bound on DSL wait/delay durations (5 minutes) to prevent i64 Duration overflow
// and uninterruptible daemon freezes.
MAX_WAIT_MS :: 300_000

// B-P1-10: Validate required fields per step & per expect_kind + enum string values cleanly.
@(private = "file")
validate_step :: proc(st: ^Step, allocator: mem.Allocator) -> (string, bool) {
	if st.timeout_ms < 0 || st.delay_ms < 0 || st.ms < 0 || st.min_bytes < 0 {
		return fmt.aprintf("E[%s] step[%d] (%s): negative timeout/delay/min_bytes", DIAG_X_DSL_VALIDATION, st.index, st.action_raw, allocator = allocator), false
	}
	if st.ms > MAX_WAIT_MS {
		return fmt.aprintf("E[%s] step[%d] (%s): ms=%d exceeds MAX_WAIT_MS (%d)", DIAG_X_DSL_VALIDATION, st.index, st.action_raw, st.ms, MAX_WAIT_MS, allocator = allocator), false
	}
	if st.delay_ms > MAX_WAIT_MS {
		return fmt.aprintf("E[%s] step[%d] (%s): delay_ms=%d exceeds MAX_WAIT_MS (%d)", DIAG_X_DSL_VALIDATION, st.index, st.action_raw, st.delay_ms, MAX_WAIT_MS, allocator = allocator), false
	}
	if !is_valid_wait_until(st.wait_until) {
		return fmt.aprintf("E[%s] step[%d] (%s): invalid wait_until %q", DIAG_X_DSL_VALIDATION, st.index, st.action_raw, st.wait_until, allocator = allocator), false
	}
	if !is_valid_same_site(st.same_site) {
		return fmt.aprintf("E[%s] step[%d] (%s): invalid same_site %q (expected Strict|Lax|None)", DIAG_X_DSL_VALIDATION, st.index, st.action_raw, st.same_site, allocator = allocator), false
	}
	if st.has_expires && (math.is_nan(st.expires) || math.is_inf(st.expires)) {
		return fmt.aprintf("E[%s] step[%d] (%s): non-finite 'expires' value", DIAG_X_DSL_VALIDATION, st.index, st.action_raw, allocator = allocator), false
	}
	if (st.has_dx && (math.is_nan(st.dx) || math.is_inf(st.dx))) ||
	   (st.has_dy && (math.is_nan(st.dy) || math.is_inf(st.dy))) {
		return fmt.aprintf("E[%s] step[%d] (%s): non-finite 'dx'/'dy' value", DIAG_X_DSL_VALIDATION, st.index, st.action_raw, allocator = allocator), false
	}

	// Preserve `target` as alias for `selector` on non-drag steps, and `path` as alias for `out` on non-cookie steps.
	if st.kind != .Drag && len(st.selector) == 0 && len(st.target) > 0 {
		st.selector = st.target
		st.target = ""
	}
	if st.kind != .Set_Cookie && len(st.out) == 0 && len(st.cookie_path) > 0 {
		st.out = st.cookie_path
		st.cookie_path = ""
	}
	if st.kind != .Set_Storage && st.kind != .Remove_Storage && st.kind != .Clear_Storage && len(st.storage_kind) > 0 {
		return fmt.aprintf("E[%s] step[%d] (%s): unexpected 'kind' field %q", DIAG_X_DSL_VALIDATION, st.index, st.action_raw, st.storage_kind, allocator = allocator), false
	}
	if st.kind != .Drag && len(st.button) > 0 {
		return fmt.aprintf("E[%s] step[%d] (%s): unexpected 'button' field %q", DIAG_X_DSL_VALIDATION, st.index, st.action_raw, st.button, allocator = allocator), false
	}
	if st.kind != .Drag && st.has_drag_steps {
		return fmt.aprintf("E[%s] step[%d] (%s): unexpected 'steps' field", DIAG_X_DSL_VALIDATION, st.index, st.action_raw, allocator = allocator), false
	}

	switch st.kind {
	case .Goto:
		if len(st.url) == 0 {
			return fmt.aprintf("E[%s] step[%d] (goto): missing required 'url'", DIAG_X_DSL_VALIDATION, st.index, allocator = allocator), false
		}
	case .Reload, .Back, .Forward, .Snapshot, .Record_Start, .Record_Stop, .Unmock, .Scroll, .Media, .Dialog,
	     .Clear_Cookies, .Get_Cookies, .Wait_Download, .Wait_Popup, .Close_Tab, .Tabs:
		// All fields optional or have sensible defaults.
	case .Set_Cookie:
		if len(st.name) == 0 {
			return fmt.aprintf("E[%s] step[%d] (set_cookie): missing required 'name'", DIAG_X_DSL_VALIDATION, st.index, allocator = allocator), false
		}
	case .Set_Storage:
		if !is_valid_storage_kind(st.storage_kind, false) {
			return fmt.aprintf("E[%s] step[%d] (set_storage): requires kind='local'|'session' (got %q)", DIAG_X_DSL_VALIDATION, st.index, st.storage_kind, allocator = allocator), false
		}
		if len(st.key) == 0 {
			return fmt.aprintf("E[%s] step[%d] (set_storage): missing required 'key'", DIAG_X_DSL_VALIDATION, st.index, allocator = allocator), false
		}
	case .Remove_Storage:
		if !is_valid_storage_kind(st.storage_kind, false) {
			return fmt.aprintf("E[%s] step[%d] (remove_storage): requires kind='local'|'session' (got %q)", DIAG_X_DSL_VALIDATION, st.index, st.storage_kind, allocator = allocator), false
		}
		if len(st.key) == 0 {
			return fmt.aprintf("E[%s] step[%d] (remove_storage): missing required 'key'", DIAG_X_DSL_VALIDATION, st.index, allocator = allocator), false
		}
	case .Clear_Storage:
		if !is_valid_storage_kind(st.storage_kind, true) {
			return fmt.aprintf("E[%s] step[%d] (clear_storage): invalid kind %q (expected local|session|all)", DIAG_X_DSL_VALIDATION, st.index, st.storage_kind, allocator = allocator), false
		}
	case .Drag:
		if len(st.selector) == 0 {
			return fmt.aprintf("E[%s] step[%d] (drag): missing required 'selector' (source)", DIAG_X_DSL_VALIDATION, st.index, allocator = allocator), false
		}
		has_dest := len(st.target) > 0
		has_offset := st.has_dx || st.has_dy
		if has_dest && has_offset {
			return fmt.aprintf("E[%s] step[%d] (drag): cannot combine 'target'/'to' with relative 'dx'/'dy'", DIAG_X_DSL_VALIDATION, st.index, allocator = allocator), false
		}
		if !has_dest && !has_offset {
			return fmt.aprintf("E[%s] step[%d] (drag): requires either 'target'/'to' (destination selector) or relative 'dx'/'dy' pixel offset", DIAG_X_DSL_VALIDATION, st.index, allocator = allocator), false
		}
		if has_offset {
			if st.dx == 0 && st.dy == 0 {
				return fmt.aprintf("E[%s] step[%d] (drag): requires at least one non-zero 'dx' or 'dy'", DIAG_X_DSL_VALIDATION, st.index, allocator = allocator), false
			}
			if math.abs(st.dx) > 100_000.0 || math.abs(st.dy) > 100_000.0 {
				return fmt.aprintf("E[%s] step[%d] (drag): 'dx'/'dy' exceeds maximum range (+/-100000 px)", DIAG_X_DSL_VALIDATION, st.index, allocator = allocator), false
			}
		}
		if !is_valid_drag_button(st.button) {
			return fmt.aprintf("E[%s] step[%d] (drag): invalid button %q (expected left|right|middle)", DIAG_X_DSL_VALIDATION, st.index, st.button, allocator = allocator), false
		}
		if st.has_drag_steps && (st.drag_steps <= 0 || st.drag_steps > 200) {
			return fmt.aprintf("E[%s] step[%d] (drag): 'steps' must be in 1..200 (got %d)", DIAG_X_DSL_VALIDATION, st.index, st.drag_steps, allocator = allocator), false
		}
	case .Switch_Tab:
		if st.has_tab_index && st.tab_index < 0 {
			return fmt.aprintf("E[%s] step[%d] (switch_tab): negative 'index' %d", DIAG_X_DSL_VALIDATION, st.index, st.tab_index, allocator = allocator), false
		}
		if !st.has_tab_index && !st.latest && len(st.url_contains) == 0 && len(st.title_contains) == 0 {
			return fmt.aprintf("E[%s] step[%d] (switch_tab): requires 'index', 'url_contains', 'title_contains', or 'latest=true'", DIAG_X_DSL_VALIDATION, st.index, allocator = allocator), false
		}
	case .Screenshot:
		if !is_valid_screenshot_mode(st.mode) {
			return fmt.aprintf("E[%s] step[%d] (screenshot): invalid mode %q", DIAG_X_DSL_VALIDATION, st.index, st.mode, allocator = allocator), false
		}
		if !is_valid_screenshot_format(st.format) {
			return fmt.aprintf("E[%s] step[%d] (screenshot): invalid format %q", DIAG_X_DSL_VALIDATION, st.index, st.format, allocator = allocator), false
		}
		if st.mode == "selector" && len(st.selector) == 0 {
			return fmt.aprintf("E[%s] step[%d] (screenshot): mode='selector' requires 'selector'", DIAG_X_DSL_VALIDATION, st.index, allocator = allocator), false
		}
	case .Viewport:
		if len(st.preset) == 0 && (st.width <= 0 || st.height <= 0) {
			return fmt.aprintf("E[%s] step[%d] (viewport): requires 'preset' or positive 'width'+'height'", DIAG_X_DSL_VALIDATION, st.index, allocator = allocator), false
		}
	case .Click, .Dblclick, .Hover, .Check, .Uncheck:
		if len(st.selector) == 0 {
			return fmt.aprintf("E[%s] step[%d] (%s): missing required 'selector'", DIAG_X_DSL_VALIDATION, st.index, st.action_raw, allocator = allocator), false
		}
	case .Fill:
		if len(st.selector) == 0 {
			return fmt.aprintf("E[%s] step[%d] (fill): missing required 'selector'", DIAG_X_DSL_VALIDATION, st.index, allocator = allocator), false
		}
	case .Type:
		if len(st.selector) == 0 || (len(st.text) == 0 && len(st.value) == 0) {
			return fmt.aprintf("E[%s] step[%d] (type): requires 'selector' and 'text'", DIAG_X_DSL_VALIDATION, st.index, allocator = allocator), false
		}
	case .Press:
		if len(st.key) == 0 {
			return fmt.aprintf("E[%s] step[%d] (press): missing required 'key'", DIAG_X_DSL_VALIDATION, st.index, allocator = allocator), false
		}
	case .Select:
		if len(st.selector) == 0 || len(st.value) == 0 {
			return fmt.aprintf("E[%s] step[%d] (select): requires 'selector' and 'value'", DIAG_X_DSL_VALIDATION, st.index, allocator = allocator), false
		}
	case .Upload:
		if len(st.selector) == 0 || len(st.files) == 0 {
			return fmt.aprintf("E[%s] step[%d] (upload): requires 'selector' and 'files'", DIAG_X_DSL_VALIDATION, st.index, allocator = allocator), false
		}
	case .Wait:
		if !is_valid_wait_state(st.state) {
			return fmt.aprintf("E[%s] step[%d] (wait): invalid state %q", DIAG_X_DSL_VALIDATION, st.index, st.state, allocator = allocator), false
		}
		if st.ms == 0 && len(st.selector) == 0 && len(st.url) == 0 && len(st.text) == 0 && len(st.state) == 0 {
			return fmt.aprintf("E[%s] step[%d] (wait): requires 'ms', 'selector', 'url', 'text', or 'state'", DIAG_X_DSL_VALIDATION, st.index, allocator = allocator), false
		}
		if len(st.state) > 0 && st.state != "networkidle" && len(st.selector) == 0 {
			return fmt.aprintf("E[%s] step[%d] (wait): state %q requires 'selector'", DIAG_X_DSL_VALIDATION, st.index, st.state, allocator = allocator), false
		}
	case .Expect:
		infer_expect_kind(st)
		switch st.expect_kind {
		case .None:
			return fmt.aprintf(`E[%s] step[%d] (expect): requires assert="%s"`, DIAG_X_DSL_VALIDATION, st.index, EXPECT_ASSERT_LIST, allocator = allocator), false
		case .Visible, .Hidden, .Value, .Checked, .Unchecked, .Enabled, .Disabled:
			if len(st.selector) == 0 {
				return fmt.aprintf("E[%s] step[%d] (expect): assertion requires 'selector'", DIAG_X_DSL_VALIDATION, st.index, allocator = allocator), false
			}
		case .Count:
			if len(st.selector) == 0 || !st.has_count {
				return fmt.aprintf("E[%s] step[%d] (expect): count assertion requires 'selector' and 'count'", DIAG_X_DSL_VALIDATION, st.index, allocator = allocator), false
			}
		case .Attr:
			if len(st.selector) == 0 || len(st.attr) == 0 {
				return fmt.aprintf("E[%s] step[%d] (expect): attr assertion requires 'selector' and 'attr'", DIAG_X_DSL_VALIDATION, st.index, allocator = allocator), false
			}
		case .URL, .URL_Contains:
			if len(st.url) == 0 {
				return fmt.aprintf("E[%s] step[%d] (expect): url assertion requires 'url'", DIAG_X_DSL_VALIDATION, st.index, allocator = allocator), false
			}
		case .Title, .Title_Contains:
			if len(st.text) == 0 && len(st.value) == 0 {
				return fmt.aprintf("E[%s] step[%d] (expect): title assertion requires 'text' or 'value'", DIAG_X_DSL_VALIDATION, st.index, allocator = allocator), false
			}
		case .Eval_Truthy:
			if len(st.expr) == 0 {
				return fmt.aprintf("E[%s] step[%d] (expect): eval assertion requires 'expr'", DIAG_X_DSL_VALIDATION, st.index, allocator = allocator), false
			}
		case .Text, .Text_Contains:
			if len(st.selector) == 0 && len(st.text) == 0 {
				return fmt.aprintf("E[%s] step[%d] (expect): text assertion requires 'text' or 'selector'", DIAG_X_DSL_VALIDATION, st.index, allocator = allocator), false
			}
		case .Console_Clean, .Network_Ok:
			// No selector required.
		case .Style:
			if len(st.selector) == 0 || len(st.prop) == 0 || (len(st.value) == 0 && len(st.contains) == 0) {
				return fmt.aprintf("E[%s] step[%d] (expect): style assertion requires 'selector', 'prop', and 'value' or 'contains'", DIAG_X_DSL_VALIDATION, st.index, allocator = allocator), false
			}
		case .No_Overflow:
			if len(st.axis) > 0 && st.axis != "x" && st.axis != "y" && st.axis != "both" {
				return fmt.aprintf("E[%s] step[%d] (expect): invalid no_overflow axis %q (expected x|y|both)", DIAG_X_DSL_VALIDATION, st.index, st.axis, allocator = allocator), false
			}
		}
	case .Mock:
		if len(st.url) == 0 {
			return fmt.aprintf("E[%s] step[%d] (mock): missing required 'url'", DIAG_X_DSL_VALIDATION, st.index, allocator = allocator), false
		}
	case .Eval:
		if len(st.expr) == 0 {
			return fmt.aprintf("E[%s] step[%d] (eval): missing required 'expr'", DIAG_X_DSL_VALIDATION, st.index, allocator = allocator), false
		}
	}
	return "", true
}

@(private)
clone_opt :: proc(s: string, allocator: mem.Allocator) -> string {
	if len(s) == 0 {
		return ""
	}
	c, _ := strings.clone(s, allocator)
	return c
}

@(private = "file")
set_str_field :: proc(dst: ^string, val: string, allocator: mem.Allocator) {
	delete(dst^, allocator)
	dst^ = clone_opt(val, allocator)
}

@(private = "file", require_results)
parse_non_empty_string_array_toml :: proc(
	v: toml.Value,
	field_label: string,
	dst: ^[]string,
	allocator: mem.Allocator,
) -> (string, Runner_Error) {
	if v.kind != .Array {
		return fmt.aprintf("E[%s] %s: expected array of strings", DIAG_X_DSL_TYPE_MISMATCH, field_label, allocator = allocator), .Validation_Error
	}
	for old in dst^ {
		delete(old, allocator)
	}
	delete(dst^, allocator)
	dst^ = nil
	if len(v.array) == 0 {
		return "", .None
	}
	out, merr := make([]string, len(v.array), allocator)
	if merr != .None {
		return "", .Alloc_Failed
	}
	for elem, i in v.array {
		if elem.kind != .String {
			for j in 0 ..< i { delete(out[j], allocator) }
			delete(out, allocator)
			return fmt.aprintf("E[%s] %s[%d]: expected string", DIAG_X_DSL_TYPE_MISMATCH, field_label, i, allocator = allocator), .Validation_Error
		}
		if len(elem.str_val) == 0 {
			for j in 0 ..< i { delete(out[j], allocator) }
			delete(out, allocator)
			return fmt.aprintf("E[%s] %s[%d]: pattern must be non-empty", DIAG_X_DSL_VALIDATION, field_label, i, allocator = allocator), .Validation_Error
		}
		out[i] = clone_opt(elem.str_val, allocator)
	}
	dst^ = out
	return "", .None
}

@(private = "file", require_results)
parse_non_empty_string_array_json :: proc(
	v: ^json.Value,
	field_label: string,
	dst: ^[]string,
	allocator: mem.Allocator,
) -> (string, Runner_Error) {
	arr, ok := json.value_array(v)
	if !ok {
		return fmt.aprintf("E[%s] %s: expected array of strings", DIAG_X_DSL_TYPE_MISMATCH, field_label, allocator = allocator), .Validation_Error
	}
	for old in dst^ {
		delete(old, allocator)
	}
	delete(dst^, allocator)
	dst^ = nil
	if len(arr) == 0 {
		return "", .None
	}
	out, merr := make([]string, len(arr), allocator)
	if merr != .None {
		return "", .Alloc_Failed
	}
	for i in 0 ..< len(arr) {
		sv, sok := json.value_string(&arr[i])
		if !sok {
			for j in 0 ..< i { delete(out[j], allocator) }
			delete(out, allocator)
			return fmt.aprintf("E[%s] %s[%d]: expected string", DIAG_X_DSL_TYPE_MISMATCH, field_label, i, allocator = allocator), .Validation_Error
		}
		if len(sv) == 0 {
			for j in 0 ..< i { delete(out[j], allocator) }
			delete(out, allocator)
			return fmt.aprintf("E[%s] %s[%d]: pattern must be non-empty", DIAG_X_DSL_VALIDATION, field_label, i, allocator = allocator), .Validation_Error
		}
		out[i] = clone_opt(sv, allocator)
	}
	dst^ = out
	return "", .None
}

// B-P0-12: Strict TOML step parser rejecting ALL unknown keys (X9471) and type mismatches (X9472)!
@(private = "file")
parse_step_from_toml :: proc(
	tbl: ^toml.Table,
	idx: int,
	allocator: mem.Allocator,
) -> (Step, string, Runner_Error) {
	st := Step{index = idx}
	explicit_action := ""
	do_action := ""
	kind_val := ""
	seen_target := false
	seen_to := false

	for ent in tbl.entries {
		k := ent.key
		v := ent.value
		switch k {
		case "action":
			if v.kind != .String {
				step_destroy(&st, allocator)
				return {}, fmt.aprintf("E[%s] step[%d].action: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error
			}
			explicit_action = v.str_val
		case "do":
			if v.kind != .String {
				step_destroy(&st, allocator)
				return {}, fmt.aprintf("E[%s] step[%d].do: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error
			}
			do_action = v.str_val
		case "kind":
			if v.kind != .String {
				step_destroy(&st, allocator)
				return {}, fmt.aprintf("E[%s] step[%d].kind: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error
			}
			kind_val = v.str_val
		case "name":
			if v.kind != .String { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].name: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.name, v.str_val, allocator)
		case "url":
			if v.kind != .String { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].url: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.url, v.str_val, allocator)
		case "selector":
			if v.kind != .String { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].selector: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.selector, v.str_val, allocator)
		case "target":
			if v.kind != .String { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].target: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			seen_target = true
			set_str_field(&st.target, v.str_val, allocator)
		case "to":
			if v.kind != .String { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].to: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			seen_to = true
			set_str_field(&st.target, v.str_val, allocator)
		case "button":
			if v.kind != .String { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].button: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.button, v.str_val, allocator)
		case "value":
			if v.kind != .String { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].value: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.value, v.str_val, allocator)
		case "text":
			if v.kind != .String { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].text: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.text, v.str_val, allocator)
		case "key":
			if v.kind != .String { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].key: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.key, v.str_val, allocator)
		case "preset":
			if v.kind != .String { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].preset: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.preset, v.str_val, allocator)
		case "color_scheme":
			if v.kind != .String { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].color_scheme: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.color_scheme, v.str_val, allocator)
		case "reduced_motion":
			if v.kind != .String { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].reduced_motion: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.reduced_motion, v.str_val, allocator)
		case "expr":
			if v.kind != .String { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].expr: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.expr, v.str_val, allocator)
		case "out":
			if v.kind != .String { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].out: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.out, v.str_val, allocator)
		case "path":
			if v.kind != .String { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].path: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.cookie_path, v.str_val, allocator)
		case "domain":
			if v.kind != .String { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].domain: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.domain, v.str_val, allocator)
		case "same_site", "sameSite":
			if v.kind != .String { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].%s: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, k, allocator = allocator), .Validation_Error }
			set_str_field(&st.same_site, v.str_val, allocator)
		case "filename_contains":
			if v.kind != .String { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].filename_contains: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.filename_contains, v.str_val, allocator)
		case "url_contains":
			if v.kind != .String { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].url_contains: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.url_contains, v.str_val, allocator)
		case "title_contains":
			if v.kind != .String { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].title_contains: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.title_contains, v.str_val, allocator)
		case "mode":
			if v.kind != .String { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].mode: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.mode, v.str_val, allocator)
		case "format":
			if v.kind != .String { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].format: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.format, v.str_val, allocator)
		case "wait_until":
			if v.kind != .String { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].wait_until: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.wait_until, v.str_val, allocator)
		case "state":
			if v.kind != .String { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].state: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.state, v.str_val, allocator)
		case "attr", "attribute":
			if v.kind != .String { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].%s: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, k, allocator = allocator), .Validation_Error }
			set_str_field(&st.attr, v.str_val, allocator)
		case "prop":
			if v.kind != .String { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].prop: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.prop, v.str_val, allocator)
		case "contains":
			if v.kind != .String { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].contains: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.contains, v.str_val, allocator)
		case "axis":
			if v.kind != .String { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].axis: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.axis, v.str_val, allocator)
		case "prompt_text":
			if v.kind != .String { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].prompt_text: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.prompt_text, v.str_val, allocator)
			st.has_prompt_text = true
		case "scope":
			if v.kind != .String { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].scope: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.scope, v.str_val, allocator)
		case "method":
			if v.kind != .String { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].method: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.method, v.str_val, allocator)
		case "content_type":
			if v.kind != .String { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].content_type: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.content_type, v.str_val, allocator)
		case "body":
			if v.kind != .String { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].body: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.body, v.str_val, allocator)
		case "body_json":
			if v.kind != .String { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].body_json: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.body_json, v.str_val, allocator)
		case "body_file":
			if v.kind != .String { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].body_file: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.body_file, v.str_val, allocator)
		case "fail_reason":
			if v.kind != .String { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].fail_reason: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.fail_reason, v.str_val, allocator)
		case "assert":
			if v.kind != .String { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].assert: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			if len(v.str_val) == 0 {
				step_destroy(&st, allocator)
				return {}, fmt.aprintf(`E[%s] step[%d] (expect): requires assert="%s"`, DIAG_X_DSL_VALIDATION, idx, EXPECT_ASSERT_LIST, allocator = allocator), .Validation_Error
			}
			ek, eok := parse_expect_kind(v.str_val)
			if !eok {
				step_destroy(&st, allocator)
				return {}, fmt.aprintf(`E[%s] step[%d] (expect): unknown assert %q; requires assert="%s"`, DIAG_X_DSL_VALIDATION, idx, v.str_val, EXPECT_ASSERT_LIST, allocator = allocator), .Validation_Error
			}
			st.expect_kind = ek

		case "width":
			if v.kind != .Integer { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].width: expected integer", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			st.width = int(v.int_val)
		case "height":
			if v.kind != .Integer { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].height: expected integer", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			st.height = int(v.int_val)
		case "timeout_ms":
			if v.kind != .Integer { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].timeout_ms: expected integer", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			st.timeout_ms = int(v.int_val)
		case "delay_ms":
			if v.kind != .Integer { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].delay_ms: expected integer", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			if v.int_val > i64(MAX_WAIT_MS) { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].delay_ms: %d exceeds MAX_WAIT_MS (%d)", DIAG_X_DSL_VALIDATION, idx, v.int_val, MAX_WAIT_MS, allocator = allocator), .Validation_Error }
			st.delay_ms = int(v.int_val)
		case "ms":
			if v.kind != .Integer { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].ms: expected integer", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			if v.int_val > i64(MAX_WAIT_MS) { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].ms: %d exceeds MAX_WAIT_MS (%d)", DIAG_X_DSL_VALIDATION, idx, v.int_val, MAX_WAIT_MS, allocator = allocator), .Validation_Error }
			st.ms = int(v.int_val)
		case "status":
			if v.kind != .Integer { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].status: expected integer", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			st.status = int(v.int_val)
		case "times":
			if v.kind != .Integer { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].times: expected integer", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			st.times = int(v.int_val)
		case "count":
			if v.kind != .Integer { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].count: expected integer", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			st.count = int(v.int_val)
			st.has_count = true
		case "max_depth":
			if v.kind != .Integer { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].max_depth: expected integer", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			st.max_depth = int(v.int_val)
		case "max_bytes":
			if v.kind != .Integer { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].max_bytes: expected integer", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			st.max_bytes = int(v.int_val)
		case "quality":
			if v.kind != .Integer { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].quality: expected integer", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			st.quality = int(v.int_val)
		case "min_bytes":
			if v.kind != .Integer { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].min_bytes: expected integer", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			st.min_bytes = int(v.int_val)
		case "index":
			if v.kind != .Integer { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].index: expected integer", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			st.tab_index = int(v.int_val)
			st.has_tab_index = true
		case "steps":
			if v.kind != .Integer { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].steps: expected integer", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			st.drag_steps = int(v.int_val)
			st.has_drag_steps = true

		case "dx":
			if v.kind == .Float { st.dx = v.float_val; st.has_dx = true } else if v.kind == .Integer { st.dx = f64(v.int_val); st.has_dx = true } else {
				step_destroy(&st, allocator)
				return {}, fmt.aprintf("E[%s] step[%d].dx: expected number", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error
			}
		case "dy":
			if v.kind == .Float { st.dy = v.float_val; st.has_dy = true } else if v.kind == .Integer { st.dy = f64(v.int_val); st.has_dy = true } else {
				step_destroy(&st, allocator)
				return {}, fmt.aprintf("E[%s] step[%d].dy: expected number", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error
			}
		case "expires":
			if v.kind == .Float { st.expires = v.float_val; st.has_expires = true } else if v.kind == .Integer { st.expires = f64(v.int_val); st.has_expires = true } else {
				step_destroy(&st, allocator)
				return {}, fmt.aprintf("E[%s] step[%d].expires: expected number", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error
			}

		case "accept":
			if v.kind != .Bool { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].accept: expected bool", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			st.accept = v.bool_val
			st.has_accept = true
		case "interactive_only":
			if v.kind != .Bool { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].interactive_only: expected bool", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			st.interactive_only = v.bool_val
		case "exact":
			if v.kind != .Bool { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].exact: expected bool", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			st.exact = v.bool_val
		case "negate", "not":
			if v.kind != .Bool { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].%s: expected bool", DIAG_X_DSL_TYPE_MISMATCH, idx, k, allocator = allocator), .Validation_Error }
			st.negate = v.bool_val
		case "http_only", "httpOnly":
			if v.kind != .Bool { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].%s: expected bool", DIAG_X_DSL_TYPE_MISMATCH, idx, k, allocator = allocator), .Validation_Error }
			st.http_only = v.bool_val
		case "secure":
			if v.kind != .Bool { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].secure: expected bool", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			st.secure = v.bool_val
		case "latest":
			if v.kind != .Bool { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].latest: expected bool", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			st.latest = v.bool_val
		case "passthrough":
			if v.kind != .Bool { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].passthrough: expected bool", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			st.passthrough = v.bool_val

		case "files":
			if v.kind != .Array { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].files: expected array of strings", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			for f in st.files { delete(f, allocator) }
			delete(st.files, allocator)
			st.files = nil
			if len(v.array) > 0 {
				files, ferr := make([]string, len(v.array), allocator)
				if ferr != .None {
					step_destroy(&st, allocator)
					return {}, "", .Alloc_Failed
				}
				for elem, i in v.array {
					if elem.kind != .String {
						for j in 0 ..< i { delete(files[j], allocator) }
						delete(files, allocator)
						step_destroy(&st, allocator)
						return {}, fmt.aprintf("E[%s] step[%d].files[%d]: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, i, allocator = allocator), .Validation_Error
					}
					files[i] = clone_opt(elem.str_val, allocator)
				}
				st.files = files
			}
		case "file":
			if v.kind != .String { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].file: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			if len(st.files) == 0 && len(v.str_val) > 0 {
				files, ferr := make([]string, 1, allocator)
				if ferr != .None {
					step_destroy(&st, allocator)
					return {}, "", .Alloc_Failed
				}
				files[0] = clone_opt(v.str_val, allocator)
				st.files = files
			}

		case "headers":
			if v.kind != .Table || v.table == nil {
				step_destroy(&st, allocator)
				return {}, fmt.aprintf("E[%s] step[%d].headers: expected table of strings", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error
			}
			for h in st.headers { delete(h[0], allocator); delete(h[1], allocator) }
			delete(st.headers, allocator)
			st.headers = nil
			if len(v.table.entries) > 0 {
				hdrs, herr := make([][2]string, len(v.table.entries), allocator)
				if herr != .None {
					step_destroy(&st, allocator)
					return {}, "", .Alloc_Failed
				}
				for hent, i in v.table.entries {
					if hent.value.kind != .String {
						for j in 0 ..< i { delete(hdrs[j][0], allocator); delete(hdrs[j][1], allocator) }
						delete(hdrs, allocator)
						step_destroy(&st, allocator)
						return {}, fmt.aprintf("E[%s] step[%d].headers.%s: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, hent.key, allocator = allocator), .Validation_Error
					}
					hdrs[i][0] = clone_opt(hent.key, allocator)
					hdrs[i][1] = clone_opt(hent.value.str_val, allocator)
				}
				st.headers = hdrs
			}

		case:
			step_destroy(&st, allocator)
			return {}, fmt.aprintf("E[%s] step[%d]: unknown key %q", DIAG_X_DSL_UNKNOWN_KEY, idx, k, allocator = allocator), .Validation_Error
		}
	}

	action := ""
	if len(explicit_action) > 0 {
		action = explicit_action
		if len(kind_val) > 0 {
			set_str_field(&st.storage_kind, kind_val, allocator)
		}
	} else if len(do_action) > 0 {
		action = do_action
		if len(kind_val) > 0 {
			set_str_field(&st.storage_kind, kind_val, allocator)
		}
	} else if len(kind_val) > 0 {
		action = kind_val
	}

	if len(action) == 0 {
		step_destroy(&st, allocator)
		return {}, fmt.aprintf("E[%s] step[%d]: missing 'action'", DIAG_X_DSL_VALIDATION, idx, allocator = allocator), .Validation_Error
	}
	kind, kok := parse_step_kind(action)
	if !kok {
		step_destroy(&st, allocator)
		return {}, fmt.aprintf("E[%s] step[%d]: unknown action %q", DIAG_X_DSL_VALIDATION, idx, action, allocator = allocator), .Validation_Error
	}
	st.kind = kind
	st.action_raw = clone_opt(action, allocator)
	if seen_target && seen_to {
		step_destroy(&st, allocator)
		return {}, fmt.aprintf("E[%s] step[%d] (%s): cannot specify both 'target' and 'to'", DIAG_X_DSL_VALIDATION, idx, action, allocator = allocator), .Validation_Error
	}
	if seen_to && st.kind != .Drag {
		step_destroy(&st, allocator)
		return {}, fmt.aprintf("E[%s] step[%d] (%s): 'to' is only valid on 'drag' steps", DIAG_X_DSL_VALIDATION, idx, action, allocator = allocator), .Validation_Error
	}

	if vmsg, vok := validate_step(&st, allocator); !vok {
		step_destroy(&st, allocator)
		return {}, vmsg, .Validation_Error
	}
	return st, "", .None
}

@(require_results)
parse_scenario_toml :: proc(
	src: string,
	allocator: mem.Allocator,
) -> (Scenario, string, Runner_Error) {
	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 2 * mem.Megabyte}) != nil {
		return {}, "", .Alloc_Failed
	}
	defer arena.destroy(&a)

	sf := source.Source_File{text = src}
	pr := toml.parse(&a, &sf)
	if pr.has_errors || pr.doc == nil || pr.doc.root == nil {
		msg := fmt.aprintf("E[%s] invalid TOML scenario syntax", DIAG_X_DSL_PARSE, allocator = allocator)
		return {}, msg, .Parse_Error
	}
	root := pr.doc.root

	sc := Scenario{allocator = allocator}
	steps_arr: []toml.Value
	has_steps := false

	for ent in root.entries {
		k := ent.key
		v := ent.value
		switch k {
		case "name":
			if v.kind != .String { scenario_destroy(&sc); return {}, fmt.aprintf("E[%s] scenario.name: expected string", DIAG_X_DSL_TYPE_MISMATCH, allocator = allocator), .Validation_Error }
			set_str_field(&sc.name, v.str_val, allocator)
		case "base_url":
			if v.kind != .String { scenario_destroy(&sc); return {}, fmt.aprintf("E[%s] scenario.base_url: expected string", DIAG_X_DSL_TYPE_MISMATCH, allocator = allocator), .Validation_Error }
			set_str_field(&sc.base_url, v.str_val, allocator)
		case "viewport":
			if v.kind != .String { scenario_destroy(&sc); return {}, fmt.aprintf("E[%s] scenario.viewport: expected string", DIAG_X_DSL_TYPE_MISMATCH, allocator = allocator), .Validation_Error }
			set_str_field(&sc.viewport, v.str_val, allocator)
		case "color_scheme":
			if v.kind != .String { scenario_destroy(&sc); return {}, fmt.aprintf("E[%s] scenario.color_scheme: expected string", DIAG_X_DSL_TYPE_MISMATCH, allocator = allocator), .Validation_Error }
			set_str_field(&sc.color_scheme, v.str_val, allocator)
		case "reduced_motion":
			if v.kind != .String { scenario_destroy(&sc); return {}, fmt.aprintf("E[%s] scenario.reduced_motion: expected string", DIAG_X_DSL_TYPE_MISMATCH, allocator = allocator), .Validation_Error }
			set_str_field(&sc.reduced_motion, v.str_val, allocator)
		case "timeout_ms":
			if v.kind != .Integer { scenario_destroy(&sc); return {}, fmt.aprintf("E[%s] scenario.timeout_ms: expected integer", DIAG_X_DSL_TYPE_MISMATCH, allocator = allocator), .Validation_Error }
			if v.int_val < 0 { scenario_destroy(&sc); return {}, fmt.aprintf("E[%s] scenario.timeout_ms: must be non-negative", DIAG_X_DSL_VALIDATION, allocator = allocator), .Validation_Error }
			sc.timeout_ms = int(v.int_val)
		case "fail_on_console_error":
			if v.kind != .Bool { scenario_destroy(&sc); return {}, fmt.aprintf("E[%s] scenario.fail_on_console_error: expected bool", DIAG_X_DSL_TYPE_MISMATCH, allocator = allocator), .Validation_Error }
			sc.fail_on_console_error = v.bool_val
		case "fail_on_network_error":
			if v.kind != .Bool { scenario_destroy(&sc); return {}, fmt.aprintf("E[%s] scenario.fail_on_network_error: expected bool", DIAG_X_DSL_TYPE_MISMATCH, allocator = allocator), .Validation_Error }
			sc.fail_on_network_error = v.bool_val
		case "ignore_console_errors":
			if emsg, err := parse_non_empty_string_array_toml(v, "scenario.ignore_console_errors", &sc.ignore_console_errors, allocator); err != .None {
				scenario_destroy(&sc)
				return {}, emsg, err
			}
		case "ignore_network_urls":
			if emsg, err := parse_non_empty_string_array_toml(v, "scenario.ignore_network_urls", &sc.ignore_network_urls, allocator); err != .None {
				scenario_destroy(&sc)
				return {}, emsg, err
			}
		case "steps":
			if v.kind != .Array { scenario_destroy(&sc); return {}, fmt.aprintf("E[%s] scenario.steps: expected array of tables", DIAG_X_DSL_TYPE_MISMATCH, allocator = allocator), .Validation_Error }
			steps_arr = v.array
			has_steps = true
		case:
			scenario_destroy(&sc)
			return {}, fmt.aprintf("E[%s] scenario: unknown key %q", DIAG_X_DSL_UNKNOWN_KEY, k, allocator = allocator), .Validation_Error
		}
	}

	if !has_steps || len(steps_arr) == 0 {
		scenario_destroy(&sc)
		msg := fmt.aprintf("E[%s] TOML scenario requires at least one [[steps]] entry", DIAG_X_DSL_VALIDATION, allocator = allocator)
		return {}, msg, .Validation_Error
	}

	steps, serr := make([]Step, len(steps_arr), allocator)
	if serr != .None {
		scenario_destroy(&sc)
		return {}, "", .Alloc_Failed
	}
	sc.steps = steps

	for elem, i in steps_arr {
		if elem.kind != .Table || elem.table == nil {
			scenario_destroy(&sc)
			msg := fmt.aprintf("E[%s] step[%d]: expected table", DIAG_X_DSL_TYPE_MISMATCH, i, allocator = allocator)
			return {}, msg, .Validation_Error
		}
		st, smsg, err := parse_step_from_toml(elem.table, i, allocator)
		if err != .None {
			scenario_destroy(&sc)
			return {}, smsg, err
		}
		sc.steps[i] = st
	}
	return sc, "", .None
}

// B-P0-12: Strict JSON step parser rejecting ALL unknown keys (X9471) and type mismatches (X9472),
// while supporting raw JSON object/array `body_json` via exact source spans!
@(private = "file")
parse_step_from_json :: proc(
	src: string,
	obj: ^json.Object,
	idx: int,
	allocator: mem.Allocator,
) -> (Step, string, Runner_Error) {
	st := Step{index = idx}
	explicit_action := ""
	do_action := ""
	kind_val := ""
	seen_target := false
	seen_to := false

	for i in 0 ..< len(obj.members) {
		m := &obj.members[i]
		k := m.key
		v := &m.value

		switch k {
		case "action":
			sv, ok := json.value_string(v)
			if !ok {
				step_destroy(&st, allocator)
				return {}, fmt.aprintf("E[%s] step[%d].action: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error
			}
			explicit_action = sv
		case "do":
			sv, ok := json.value_string(v)
			if !ok {
				step_destroy(&st, allocator)
				return {}, fmt.aprintf("E[%s] step[%d].do: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error
			}
			do_action = sv
		case "kind":
			sv, ok := json.value_string(v)
			if !ok {
				step_destroy(&st, allocator)
				return {}, fmt.aprintf("E[%s] step[%d].kind: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error
			}
			kind_val = sv
		case "name":
			sv, ok := json.value_string(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].name: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.name, sv, allocator)
		case "url":
			sv, ok := json.value_string(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].url: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.url, sv, allocator)
		case "selector":
			sv, ok := json.value_string(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].selector: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.selector, sv, allocator)
		case "target":
			sv, ok := json.value_string(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].target: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			seen_target = true
			set_str_field(&st.target, sv, allocator)
		case "to":
			sv, ok := json.value_string(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].to: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			seen_to = true
			set_str_field(&st.target, sv, allocator)
		case "button":
			sv, ok := json.value_string(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].button: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.button, sv, allocator)
		case "value":
			sv, ok := json.value_string(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].value: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.value, sv, allocator)
		case "text":
			sv, ok := json.value_string(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].text: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.text, sv, allocator)
		case "key":
			sv, ok := json.value_string(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].key: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.key, sv, allocator)
		case "preset":
			sv, ok := json.value_string(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].preset: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.preset, sv, allocator)
		case "color_scheme":
			sv, ok := json.value_string(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].color_scheme: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.color_scheme, sv, allocator)
		case "reduced_motion":
			sv, ok := json.value_string(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].reduced_motion: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.reduced_motion, sv, allocator)
		case "expr":
			sv, ok := json.value_string(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].expr: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.expr, sv, allocator)
		case "out":
			sv, ok := json.value_string(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].out: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.out, sv, allocator)
		case "path":
			sv, ok := json.value_string(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].path: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.cookie_path, sv, allocator)
		case "domain":
			sv, ok := json.value_string(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].domain: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.domain, sv, allocator)
		case "same_site", "sameSite":
			sv, ok := json.value_string(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].%s: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, k, allocator = allocator), .Validation_Error }
			set_str_field(&st.same_site, sv, allocator)
		case "filename_contains":
			sv, ok := json.value_string(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].filename_contains: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.filename_contains, sv, allocator)
		case "url_contains":
			sv, ok := json.value_string(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].url_contains: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.url_contains, sv, allocator)
		case "title_contains":
			sv, ok := json.value_string(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].title_contains: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.title_contains, sv, allocator)
		case "mode":
			sv, ok := json.value_string(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].mode: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.mode, sv, allocator)
		case "format":
			sv, ok := json.value_string(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].format: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.format, sv, allocator)
		case "wait_until":
			sv, ok := json.value_string(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].wait_until: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.wait_until, sv, allocator)
		case "state":
			sv, ok := json.value_string(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].state: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.state, sv, allocator)
		case "attr", "attribute":
			sv, ok := json.value_string(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].%s: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, k, allocator = allocator), .Validation_Error }
			set_str_field(&st.attr, sv, allocator)
		case "prop":
			sv, ok := json.value_string(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].prop: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.prop, sv, allocator)
		case "contains":
			sv, ok := json.value_string(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].contains: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.contains, sv, allocator)
		case "axis":
			sv, ok := json.value_string(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].axis: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.axis, sv, allocator)
		case "prompt_text":
			sv, ok := json.value_string(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].prompt_text: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.prompt_text, sv, allocator)
			st.has_prompt_text = true
		case "scope":
			sv, ok := json.value_string(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].scope: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.scope, sv, allocator)
		case "method":
			sv, ok := json.value_string(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].method: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.method, sv, allocator)
		case "content_type":
			sv, ok := json.value_string(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].content_type: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.content_type, sv, allocator)
		case "body":
			sv, ok := json.value_string(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].body: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.body, sv, allocator)
		case "body_json":
			if sv, ok := json.value_string(v); ok {
				set_str_field(&st.body_json, sv, allocator)
			} else if v.kind == .Object || v.kind == .Array {
				s_start := int(v.span.start)
				s_end := int(v.span.end)
				if s_start >= 0 && s_end > s_start && s_end <= len(src) {
					set_str_field(&st.body_json, src[s_start:s_end], allocator)
				} else {
					step_destroy(&st, allocator)
					return {}, fmt.aprintf("E[%s] step[%d].body_json: invalid JSON span", DIAG_X_DSL_PARSE, idx, allocator = allocator), .Parse_Error
				}
			} else {
				step_destroy(&st, allocator)
				return {}, fmt.aprintf("E[%s] step[%d].body_json: expected string, object, or array", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error
			}
		case "body_file":
			sv, ok := json.value_string(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].body_file: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.body_file, sv, allocator)
		case "fail_reason":
			sv, ok := json.value_string(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].fail_reason: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.fail_reason, sv, allocator)
		case "assert":
			sv, ok := json.value_string(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].assert: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			if len(sv) == 0 {
				step_destroy(&st, allocator)
				return {}, fmt.aprintf(`E[%s] step[%d] (expect): requires assert="%s"`, DIAG_X_DSL_VALIDATION, idx, EXPECT_ASSERT_LIST, allocator = allocator), .Validation_Error
			}
			ek, eok := parse_expect_kind(sv)
			if !eok {
				step_destroy(&st, allocator)
				return {}, fmt.aprintf(`E[%s] step[%d] (expect): unknown assert %q; requires assert="%s"`, DIAG_X_DSL_VALIDATION, idx, sv, EXPECT_ASSERT_LIST, allocator = allocator), .Validation_Error
			}
			st.expect_kind = ek

		case "width":
			iv, ok := json.value_int(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].width: expected integer", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			st.width = int(iv)
		case "height":
			iv, ok := json.value_int(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].height: expected integer", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			st.height = int(iv)
		case "timeout_ms":
			iv, ok := json.value_int(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].timeout_ms: expected integer", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			st.timeout_ms = int(iv)
		case "delay_ms":
			iv, ok := json.value_int(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].delay_ms: expected integer", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			if iv > i64(MAX_WAIT_MS) { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].delay_ms: %d exceeds MAX_WAIT_MS (%d)", DIAG_X_DSL_VALIDATION, idx, iv, MAX_WAIT_MS, allocator = allocator), .Validation_Error }
			st.delay_ms = int(iv)
		case "ms":
			iv, ok := json.value_int(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].ms: expected integer", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			if iv > i64(MAX_WAIT_MS) { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].ms: %d exceeds MAX_WAIT_MS (%d)", DIAG_X_DSL_VALIDATION, idx, iv, MAX_WAIT_MS, allocator = allocator), .Validation_Error }
			st.ms = int(iv)
		case "status":
			iv, ok := json.value_int(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].status: expected integer", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			st.status = int(iv)
		case "times":
			iv, ok := json.value_int(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].times: expected integer", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			st.times = int(iv)
		case "count":
			iv, ok := json.value_int(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].count: expected integer", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			st.count = int(iv)
			st.has_count = true
		case "max_depth":
			iv, ok := json.value_int(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].max_depth: expected integer", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			st.max_depth = int(iv)
		case "max_bytes":
			iv, ok := json.value_int(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].max_bytes: expected integer", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			st.max_bytes = int(iv)
		case "quality":
			iv, ok := json.value_int(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].quality: expected integer", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			st.quality = int(iv)
		case "min_bytes":
			iv, ok := json.value_int(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].min_bytes: expected integer", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			st.min_bytes = int(iv)
		case "index":
			iv, ok := json.value_int(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].index: expected integer", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			st.tab_index = int(iv)
			st.has_tab_index = true
		case "steps":
			iv, ok := json.value_int(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].steps: expected integer", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			st.drag_steps = int(iv)
			st.has_drag_steps = true

		case "dx":
			nv, ok := json.value_number(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].dx: expected number", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			st.dx = nv
			st.has_dx = true
		case "dy":
			nv, ok := json.value_number(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].dy: expected number", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			st.dy = nv
			st.has_dy = true
		case "expires":
			nv, ok := json.value_number(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].expires: expected number", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			st.expires = nv
			st.has_expires = true

		case "accept":
			bv, ok := json.value_bool(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].accept: expected bool", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			st.accept = bv
			st.has_accept = true
		case "interactive_only":
			bv, ok := json.value_bool(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].interactive_only: expected bool", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			st.interactive_only = bv
		case "exact":
			bv, ok := json.value_bool(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].exact: expected bool", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			st.exact = bv
		case "negate", "not":
			bv, ok := json.value_bool(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].%s: expected bool", DIAG_X_DSL_TYPE_MISMATCH, idx, k, allocator = allocator), .Validation_Error }
			st.negate = bv
		case "http_only", "httpOnly":
			bv, ok := json.value_bool(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].%s: expected bool", DIAG_X_DSL_TYPE_MISMATCH, idx, k, allocator = allocator), .Validation_Error }
			st.http_only = bv
		case "secure":
			bv, ok := json.value_bool(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].secure: expected bool", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			st.secure = bv
		case "latest":
			bv, ok := json.value_bool(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].latest: expected bool", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			st.latest = bv
		case "passthrough":
			bv, ok := json.value_bool(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].passthrough: expected bool", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			st.passthrough = bv

		case "files":
			arr, ok := json.value_array(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].files: expected array of strings", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			for f in st.files { delete(f, allocator) }
			delete(st.files, allocator)
			st.files = nil
			if len(arr) > 0 {
				files, ferr := make([]string, len(arr), allocator)
				if ferr != .None {
					step_destroy(&st, allocator)
					return {}, "", .Alloc_Failed
				}
				for j in 0 ..< len(arr) {
					fs, sok := json.value_string(&arr[j])
					if !sok {
						for q in 0 ..< j { delete(files[q], allocator) }
						delete(files, allocator)
						step_destroy(&st, allocator)
						return {}, fmt.aprintf("E[%s] step[%d].files[%d]: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, j, allocator = allocator), .Validation_Error
					}
					files[j] = clone_opt(fs, allocator)
				}
				st.files = files
			}
		case "file":
			fs, ok := json.value_string(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].file: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			if len(st.files) == 0 && len(fs) > 0 {
				files, ferr := make([]string, 1, allocator)
				if ferr != .None {
					step_destroy(&st, allocator)
					return {}, "", .Alloc_Failed
				}
				files[0] = clone_opt(fs, allocator)
				st.files = files
			}

		case "headers":
			hobj, ok := json.value_object(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].headers: expected object of strings", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			for h in st.headers { delete(h[0], allocator); delete(h[1], allocator) }
			delete(st.headers, allocator)
			st.headers = nil
			if len(hobj.members) > 0 {
				hdrs, herr := make([][2]string, len(hobj.members), allocator)
				if herr != .None {
					step_destroy(&st, allocator)
					return {}, "", .Alloc_Failed
				}
				for j in 0 ..< len(hobj.members) {
					hv, hok := json.value_string(&hobj.members[j].value)
					if !hok {
						for q in 0 ..< j { delete(hdrs[q][0], allocator); delete(hdrs[q][1], allocator) }
						delete(hdrs, allocator)
						step_destroy(&st, allocator)
						return {}, fmt.aprintf("E[%s] step[%d].headers.%s: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, hobj.members[j].key, allocator = allocator), .Validation_Error
					}
					hdrs[j][0] = clone_opt(hobj.members[j].key, allocator)
					hdrs[j][1] = clone_opt(hv, allocator)
				}
				st.headers = hdrs
			}

		case:
			step_destroy(&st, allocator)
			return {}, fmt.aprintf("E[%s] step[%d]: unknown key %q", DIAG_X_DSL_UNKNOWN_KEY, idx, k, allocator = allocator), .Validation_Error
		}
	}

	action := ""
	if len(explicit_action) > 0 {
		action = explicit_action
		if len(kind_val) > 0 {
			set_str_field(&st.storage_kind, kind_val, allocator)
		}
	} else if len(do_action) > 0 {
		action = do_action
		if len(kind_val) > 0 {
			set_str_field(&st.storage_kind, kind_val, allocator)
		}
	} else if len(kind_val) > 0 {
		action = kind_val
	}

	if len(action) == 0 {
		step_destroy(&st, allocator)
		return {}, fmt.aprintf("E[%s] step[%d]: missing 'action'", DIAG_X_DSL_VALIDATION, idx, allocator = allocator), .Validation_Error
	}
	kind, kok := parse_step_kind(action)
	if !kok {
		step_destroy(&st, allocator)
		return {}, fmt.aprintf("E[%s] step[%d]: unknown action %q", DIAG_X_DSL_VALIDATION, idx, action, allocator = allocator), .Validation_Error
	}
	st.kind = kind
	st.action_raw = clone_opt(action, allocator)
	if seen_target && seen_to {
		step_destroy(&st, allocator)
		return {}, fmt.aprintf("E[%s] step[%d] (%s): cannot specify both 'target' and 'to'", DIAG_X_DSL_VALIDATION, idx, action, allocator = allocator), .Validation_Error
	}
	if seen_to && st.kind != .Drag {
		step_destroy(&st, allocator)
		return {}, fmt.aprintf("E[%s] step[%d] (%s): 'to' is only valid on 'drag' steps", DIAG_X_DSL_VALIDATION, idx, action, allocator = allocator), .Validation_Error
	}

	if vmsg, vok := validate_step(&st, allocator); !vok {
		step_destroy(&st, allocator)
		return {}, vmsg, .Validation_Error
	}
	return st, "", .None
}

// Parse JSON scenario object `{"name":..., "steps":[...]}` OR inline `--steps` JSON array `[...]`.
@(require_results)
parse_scenario_json :: proc(
	src: string,
	allocator: mem.Allocator,
) -> (Scenario, string, Runner_Error) {
	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 2 * mem.Megabyte}) != nil {
		return {}, "", .Alloc_Failed
	}
	defer arena.destroy(&a)

	sf := source.Source_File{text = src}
	pr := json.parse(&a, &sf, nil, json.JSON_OPTIONS_STRICT)
	if pr.has_errors || pr.doc == nil || !pr.doc.has_root {
		msg := fmt.aprintf("E[%s] invalid JSON scenario syntax", DIAG_X_DSL_PARSE, allocator = allocator)
		return {}, msg, .Parse_Error
	}

	sc := Scenario{allocator = allocator}
	steps_arr: []json.Value
	has_steps := false

	if root_arr, is_arr := json.value_array(&pr.doc.root); is_arr {
		sc.name = clone_opt("inline", allocator)
		steps_arr = root_arr
		has_steps = true
	} else if root_obj, is_obj := json.value_object(&pr.doc.root); is_obj {
		for i in 0 ..< len(root_obj.members) {
			m := &root_obj.members[i]
			k := m.key
			v := &m.value
			switch k {
			case "name":
				sv, ok := json.value_string(v)
				if !ok { scenario_destroy(&sc); return {}, fmt.aprintf("E[%s] scenario.name: expected string", DIAG_X_DSL_TYPE_MISMATCH, allocator = allocator), .Validation_Error }
				set_str_field(&sc.name, sv, allocator)
			case "base_url":
				sv, ok := json.value_string(v)
				if !ok { scenario_destroy(&sc); return {}, fmt.aprintf("E[%s] scenario.base_url: expected string", DIAG_X_DSL_TYPE_MISMATCH, allocator = allocator), .Validation_Error }
				set_str_field(&sc.base_url, sv, allocator)
			case "viewport":
				sv, ok := json.value_string(v)
				if !ok { scenario_destroy(&sc); return {}, fmt.aprintf("E[%s] scenario.viewport: expected string", DIAG_X_DSL_TYPE_MISMATCH, allocator = allocator), .Validation_Error }
				set_str_field(&sc.viewport, sv, allocator)
			case "color_scheme":
				sv, ok := json.value_string(v)
				if !ok { scenario_destroy(&sc); return {}, fmt.aprintf("E[%s] scenario.color_scheme: expected string", DIAG_X_DSL_TYPE_MISMATCH, allocator = allocator), .Validation_Error }
				set_str_field(&sc.color_scheme, sv, allocator)
			case "reduced_motion":
				sv, ok := json.value_string(v)
				if !ok { scenario_destroy(&sc); return {}, fmt.aprintf("E[%s] scenario.reduced_motion: expected string", DIAG_X_DSL_TYPE_MISMATCH, allocator = allocator), .Validation_Error }
				set_str_field(&sc.reduced_motion, sv, allocator)
			case "timeout_ms":
				iv, ok := json.value_int(v)
				if !ok { scenario_destroy(&sc); return {}, fmt.aprintf("E[%s] scenario.timeout_ms: expected integer", DIAG_X_DSL_TYPE_MISMATCH, allocator = allocator), .Validation_Error }
				if iv < 0 { scenario_destroy(&sc); return {}, fmt.aprintf("E[%s] scenario.timeout_ms: must be non-negative", DIAG_X_DSL_VALIDATION, allocator = allocator), .Validation_Error }
				sc.timeout_ms = int(iv)
			case "fail_on_console_error":
				bv, ok := json.value_bool(v)
				if !ok { scenario_destroy(&sc); return {}, fmt.aprintf("E[%s] scenario.fail_on_console_error: expected bool", DIAG_X_DSL_TYPE_MISMATCH, allocator = allocator), .Validation_Error }
				sc.fail_on_console_error = bv
			case "fail_on_network_error":
				bv, ok := json.value_bool(v)
				if !ok { scenario_destroy(&sc); return {}, fmt.aprintf("E[%s] scenario.fail_on_network_error: expected bool", DIAG_X_DSL_TYPE_MISMATCH, allocator = allocator), .Validation_Error }
				sc.fail_on_network_error = bv
			case "ignore_console_errors":
				if emsg, err := parse_non_empty_string_array_json(v, "scenario.ignore_console_errors", &sc.ignore_console_errors, allocator); err != .None {
					scenario_destroy(&sc)
					return {}, emsg, err
				}
			case "ignore_network_urls":
				if emsg, err := parse_non_empty_string_array_json(v, "scenario.ignore_network_urls", &sc.ignore_network_urls, allocator); err != .None {
					scenario_destroy(&sc)
					return {}, emsg, err
				}
			case "steps":
				arr, ok := json.value_array(v)
				if !ok { scenario_destroy(&sc); return {}, fmt.aprintf("E[%s] scenario.steps: expected array", DIAG_X_DSL_TYPE_MISMATCH, allocator = allocator), .Validation_Error }
				steps_arr = arr
				has_steps = true
			case:
				scenario_destroy(&sc)
				return {}, fmt.aprintf("E[%s] scenario: unknown key %q", DIAG_X_DSL_UNKNOWN_KEY, k, allocator = allocator), .Validation_Error
			}
		}
		if !has_steps {
			scenario_destroy(&sc)
			msg := fmt.aprintf("E[%s] JSON scenario requires 'steps' array", DIAG_X_DSL_VALIDATION, allocator = allocator)
			return {}, msg, .Validation_Error
		}
	} else {
		scenario_destroy(&sc)
		msg := fmt.aprintf("E[%s] JSON scenario root must be object or array", DIAG_X_DSL_PARSE, allocator = allocator)
		return {}, msg, .Parse_Error
	}

	if len(steps_arr) == 0 {
		scenario_destroy(&sc)
		msg := fmt.aprintf("E[%s] scenario requires at least one step", DIAG_X_DSL_VALIDATION, allocator = allocator)
		return {}, msg, .Validation_Error
	}

	steps, serr := make([]Step, len(steps_arr), allocator)
	if serr != .None {
		scenario_destroy(&sc)
		return {}, "", .Alloc_Failed
	}
	sc.steps = steps

	for i in 0 ..< len(steps_arr) {
		sobj, sok := json.value_object(&steps_arr[i])
		if !sok {
			scenario_destroy(&sc)
			msg := fmt.aprintf("E[%s] step[%d]: expected JSON object", DIAG_X_DSL_TYPE_MISMATCH, i, allocator = allocator)
			return {}, msg, .Validation_Error
		}
		st, smsg, err := parse_step_from_json(src, sobj, i, allocator)
		if err != .None {
			scenario_destroy(&sc)
			return {}, smsg, err
		}
		sc.steps[i] = st
	}
	return sc, "", .None
}

@(private = "file", require_results)
_has_suffix_ascii_ci :: proc "contextless" (s: string, suffix: string) -> bool {
	if len(s) < len(suffix) {
		return false
	}
	tail := s[len(s) - len(suffix):]
	for i in 0 ..< len(suffix) {
		a := tail[i]
		b := suffix[i]
		if a >= 'A' && a <= 'Z' { a += 'a' - 'A' }
		if b >= 'A' && b <= 'Z' { b += 'a' - 'A' }
		if a != b {
			return false
		}
	}
	return true
}

@(require_results)
load_scenario_file :: proc(
	path: string,
	allocator: mem.Allocator,
) -> (Scenario, string, Runner_Error) {
	if _has_suffix_ascii_ci(path, ".e2e.json") || _has_suffix_ascii_ci(path, ".json") {
		msg := fmt.aprintf(
			"E[%s] E2E scenario files must use '.e2e.toml' ('.e2e.json' files are no longer supported; inline JSON remains available via '--steps')",
			DIAG_X_DSL_PARSE,
			allocator = allocator,
		)
		return {}, msg, .Parse_Error
	}

	data, err := os.read_entire_file(path, allocator)
	if err != nil {
		msg := fmt.aprintf("E[%s] failed to read scenario file %q", DIAG_X_DSL_PARSE, path, allocator = allocator)
		return {}, msg, .IO_Error
	}
	defer delete(data, allocator)

	return parse_scenario_toml(string(data), allocator)
}
