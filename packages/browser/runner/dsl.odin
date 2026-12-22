#+vet explicit-allocators
package browser_runner

import "core:fmt"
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
}

Step :: struct {
	kind:             Step_Kind,
	expect_kind:      Expect_Kind,
	index:            int,
	name:             string,
	action_raw:       string,

	url:              string,
	selector:         string,
	value:            string,
	text:             string,
	key:              string,
	preset:           string,
	color_scheme:     string,
	reduced_motion:   string,
	expr:             string,
	out:              string,
	mode:             string,
	format:           string,
	wait_until:       string,
	state:            string,
	attr:             string,
	prompt_text:      string,
	scope:            string,

	// Mock fields.
	method:           string,
	content_type:     string,
	body:             string,
	body_json:        string,
	body_file:        string,
	fail_reason:      string,
	headers:          [][2]string,
	files:            []string,

	// Numeric / bool fields.
	width:            int,
	height:           int,
	timeout_ms:       int,
	delay_ms:         int,
	ms:               int,
	status:           int,
	times:            int,
	count:            int,
	max_depth:        int,
	max_bytes:        int,
	quality:          int,
	dx:               f64,
	dy:               f64,
	accept:           bool,
	has_accept:       bool,
	has_prompt_text:  bool,
	interactive_only: bool,
	exact:            bool,
	negate:           bool,
	has_count:        bool,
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
	steps:                 []Step,
	allocator:             mem.Allocator,
}

step_destroy :: proc(st: ^Step, allocator: mem.Allocator) {
	delete(st.name, allocator)
	delete(st.action_raw, allocator)
	delete(st.url, allocator)
	delete(st.selector, allocator)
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
	delete(st.prompt_text, allocator)
	delete(st.scope, allocator)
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

// B-P1-10: Validate required fields per step & per expect_kind + enum string values cleanly.
@(private = "file")
validate_step :: proc(st: ^Step, allocator: mem.Allocator) -> (string, bool) {
	if st.timeout_ms < 0 || st.delay_ms < 0 || st.ms < 0 {
		return fmt.aprintf("E[%s] step[%d] (%s): negative timeout/delay", DIAG_X_DSL_VALIDATION, st.index, st.action_raw, allocator = allocator), false
	}
	if !is_valid_wait_until(st.wait_until) {
		return fmt.aprintf("E[%s] step[%d] (%s): invalid wait_until %q", DIAG_X_DSL_VALIDATION, st.index, st.action_raw, st.wait_until, allocator = allocator), false
	}
	switch st.kind {
	case .Goto:
		if len(st.url) == 0 {
			return fmt.aprintf("E[%s] step[%d] (goto): missing required 'url'", DIAG_X_DSL_VALIDATION, st.index, allocator = allocator), false
		}
	case .Reload, .Back, .Forward, .Snapshot, .Record_Start, .Record_Stop, .Unmock, .Scroll, .Media, .Dialog:
		// All fields optional or have sensible defaults.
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
			return fmt.aprintf("E[%s] step[%d] (expect): could not determine assertion kind", DIAG_X_DSL_VALIDATION, st.index, allocator = allocator), false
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

// B-P0-12: Strict TOML step parser rejecting ALL unknown keys (X9471) and type mismatches (X9472)!
@(private = "file")
parse_step_from_toml :: proc(
	tbl: ^toml.Table,
	idx: int,
	allocator: mem.Allocator,
) -> (Step, string, Runner_Error) {
	st := Step{index = idx}
	action := ""

	for ent in tbl.entries {
		k := ent.key
		v := ent.value
		switch k {
		case "action", "kind", "do":
			if v.kind != .String {
				step_destroy(&st, allocator)
				return {}, fmt.aprintf("E[%s] step[%d].%s: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, k, allocator = allocator), .Validation_Error
			}
			if len(action) == 0 || k == "action" {
				action = v.str_val
			}
		case "name":
			if v.kind != .String { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].name: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.name, v.str_val, allocator)
		case "url":
			if v.kind != .String { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].url: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.url, v.str_val, allocator)
		case "selector", "target":
			if v.kind != .String { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].%s: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, k, allocator = allocator), .Validation_Error }
			if len(st.selector) == 0 || k == "selector" {
				set_str_field(&st.selector, v.str_val, allocator)
			}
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
		case "out", "path":
			if v.kind != .String { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].%s: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, k, allocator = allocator), .Validation_Error }
			if len(st.out) == 0 || k == "out" {
				set_str_field(&st.out, v.str_val, allocator)
			}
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
			ek, eok := parse_expect_kind(v.str_val)
			if !eok {
				step_destroy(&st, allocator)
				return {}, fmt.aprintf("E[%s] step[%d] (expect): unknown assert %q", DIAG_X_DSL_VALIDATION, idx, v.str_val, allocator = allocator), .Validation_Error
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
			st.delay_ms = int(v.int_val)
		case "ms":
			if v.kind != .Integer { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].ms: expected integer", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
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

		case "dx":
			if v.kind == .Float { st.dx = v.float_val } else if v.kind == .Integer { st.dx = f64(v.int_val) } else {
				step_destroy(&st, allocator)
				return {}, fmt.aprintf("E[%s] step[%d].dx: expected number", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error
			}
		case "dy":
			if v.kind == .Float { st.dy = v.float_val } else if v.kind == .Integer { st.dy = f64(v.int_val) } else {
				step_destroy(&st, allocator)
				return {}, fmt.aprintf("E[%s] step[%d].dy: expected number", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error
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
	action := ""

	for i in 0 ..< len(obj.members) {
		m := &obj.members[i]
		k := m.key
		v := &m.value

		switch k {
		case "action", "kind", "do":
			sv, ok := json.value_string(v)
			if !ok {
				step_destroy(&st, allocator)
				return {}, fmt.aprintf("E[%s] step[%d].%s: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, k, allocator = allocator), .Validation_Error
			}
			if len(action) == 0 || k == "action" {
				action = sv
			}
		case "name":
			sv, ok := json.value_string(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].name: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.name, sv, allocator)
		case "url":
			sv, ok := json.value_string(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].url: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			set_str_field(&st.url, sv, allocator)
		case "selector", "target":
			sv, ok := json.value_string(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].%s: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, k, allocator = allocator), .Validation_Error }
			if len(st.selector) == 0 || k == "selector" {
				set_str_field(&st.selector, sv, allocator)
			}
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
		case "out", "path":
			sv, ok := json.value_string(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].%s: expected string", DIAG_X_DSL_TYPE_MISMATCH, idx, k, allocator = allocator), .Validation_Error }
			if len(st.out) == 0 || k == "out" {
				set_str_field(&st.out, sv, allocator)
			}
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
			ek, eok := parse_expect_kind(sv)
			if !eok {
				step_destroy(&st, allocator)
				return {}, fmt.aprintf("E[%s] step[%d] (expect): unknown assert %q", DIAG_X_DSL_VALIDATION, idx, sv, allocator = allocator), .Validation_Error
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
			st.delay_ms = int(iv)
		case "ms":
			iv, ok := json.value_int(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].ms: expected integer", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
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

		case "dx":
			nv, ok := json.value_number(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].dx: expected number", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			st.dx = nv
		case "dy":
			nv, ok := json.value_number(v)
			if !ok { step_destroy(&st, allocator); return {}, fmt.aprintf("E[%s] step[%d].dy: expected number", DIAG_X_DSL_TYPE_MISMATCH, idx, allocator = allocator), .Validation_Error }
			st.dy = nv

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

@(require_results)
load_scenario_file :: proc(
	path: string,
	allocator: mem.Allocator,
) -> (Scenario, string, Runner_Error) {
	data, err := os.read_entire_file(path, allocator)
	if err != nil {
		msg := fmt.aprintf("E[%s] failed to read scenario file %q", DIAG_X_DSL_PARSE, path, allocator = allocator)
		return {}, msg, .IO_Error
	}
	defer delete(data, allocator)

	if strings.has_suffix(path, ".json") {
		return parse_scenario_json(string(data), allocator)
	}
	return parse_scenario_toml(string(data), allocator)
}
