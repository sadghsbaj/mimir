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
	interactive_only: bool,
	exact:            bool,
	negate:           bool,
	has_count:        bool,
}

Scenario :: struct {
	name:           string,
	base_url:       string,
	viewport:       string,
	color_scheme:   string,
	reduced_motion: string,
	timeout_ms:     int,
	steps:          []Step,
	allocator:      mem.Allocator,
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
	case "attr":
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
validate_step :: proc(st: ^Step, allocator: mem.Allocator) -> (string, bool) {
	if st.timeout_ms < 0 || st.delay_ms < 0 || st.ms < 0 {
		return fmt.aprintf("step[%d] (%s): negative timeout/delay", st.index, st.action_raw, allocator = allocator), false
	}
	switch st.kind {
	case .Goto:
		if len(st.url) == 0 {
			return fmt.aprintf("step[%d] (goto): missing required 'url'", st.index, allocator = allocator), false
		}
	case .Reload, .Back, .Forward, .Snapshot, .Screenshot, .Record_Start, .Record_Stop, .Unmock, .Scroll, .Media, .Dialog:
		// All fields optional or have sensible defaults.
	case .Viewport:
		if len(st.preset) == 0 && (st.width <= 0 || st.height <= 0) {
			return fmt.aprintf("step[%d] (viewport): requires 'preset' or positive 'width'+'height'", st.index, allocator = allocator), false
		}
	case .Click, .Dblclick, .Hover, .Check, .Uncheck:
		if len(st.selector) == 0 {
			return fmt.aprintf("step[%d] (%s): missing required 'selector'", st.index, st.action_raw, allocator = allocator), false
		}
	case .Fill:
		if len(st.selector) == 0 {
			return fmt.aprintf("step[%d] (fill): missing required 'selector'", st.index, allocator = allocator), false
		}
	case .Type:
		if len(st.selector) == 0 || (len(st.text) == 0 && len(st.value) == 0) {
			return fmt.aprintf("step[%d] (type): requires 'selector' and 'text'", st.index, allocator = allocator), false
		}
	case .Press:
		if len(st.key) == 0 {
			return fmt.aprintf("step[%d] (press): missing required 'key'", st.index, allocator = allocator), false
		}
	case .Select:
		if len(st.selector) == 0 || len(st.value) == 0 {
			return fmt.aprintf("step[%d] (select): requires 'selector' and 'value'", st.index, allocator = allocator), false
		}
	case .Upload:
		if len(st.selector) == 0 || len(st.files) == 0 {
			return fmt.aprintf("step[%d] (upload): requires 'selector' and 'files'", st.index, allocator = allocator), false
		}
	case .Wait:
		if st.ms == 0 && len(st.selector) == 0 && len(st.url) == 0 && len(st.text) == 0 && len(st.state) == 0 {
			return fmt.aprintf("step[%d] (wait): requires 'ms', 'selector', 'url', 'text', or 'state'", st.index, allocator = allocator), false
		}
	case .Expect:
		infer_expect_kind(st)
		if st.expect_kind == .None {
			return fmt.aprintf("step[%d] (expect): could not determine assertion kind", st.index, allocator = allocator), false
		}
	case .Mock:
		if len(st.url) == 0 {
			return fmt.aprintf("step[%d] (mock): missing required 'url'", st.index, allocator = allocator), false
		}
	case .Eval:
		if len(st.expr) == 0 {
			return fmt.aprintf("step[%d] (eval): missing required 'expr'", st.index, allocator = allocator), false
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
parse_step_from_toml :: proc(
	tbl: ^toml.Table,
	idx: int,
	allocator: mem.Allocator,
) -> (Step, string, Runner_Error) {
	action, has_action := toml.table_get_string(tbl, "action")
	if !has_action {
		action, has_action = toml.table_get_string(tbl, "kind")
	}
	if !has_action {
		action, has_action = toml.table_get_string(tbl, "do")
	}
	if !has_action || len(action) == 0 {
		msg := fmt.aprintf("step[%d]: missing 'action'", idx, allocator = allocator)
		return {}, msg, .Validation_Error
	}
	kind, kok := parse_step_kind(action)
	if !kok {
		msg := fmt.aprintf("step[%d]: unknown action %q", idx, action, allocator = allocator)
		return {}, msg, .Validation_Error
	}

	st := Step{
		kind       = kind,
		index      = idx,
		action_raw = clone_opt(action, allocator),
	}

	if v, ok := toml.table_get_string(tbl, "name"); ok { st.name = clone_opt(v, allocator) }
	if v, ok := toml.table_get_string(tbl, "url"); ok { st.url = clone_opt(v, allocator) }
	if v, ok := toml.table_get_string(tbl, "selector"); ok { st.selector = clone_opt(v, allocator) }
	if v, ok := toml.table_get_string(tbl, "target"); ok && len(st.selector) == 0 { st.selector = clone_opt(v, allocator) }
	if v, ok := toml.table_get_string(tbl, "value"); ok { st.value = clone_opt(v, allocator) }
	if v, ok := toml.table_get_string(tbl, "text"); ok { st.text = clone_opt(v, allocator) }
	if v, ok := toml.table_get_string(tbl, "key"); ok { st.key = clone_opt(v, allocator) }
	if v, ok := toml.table_get_string(tbl, "preset"); ok { st.preset = clone_opt(v, allocator) }
	if v, ok := toml.table_get_string(tbl, "color_scheme"); ok { st.color_scheme = clone_opt(v, allocator) }
	if v, ok := toml.table_get_string(tbl, "reduced_motion"); ok { st.reduced_motion = clone_opt(v, allocator) }
	if v, ok := toml.table_get_string(tbl, "expr"); ok { st.expr = clone_opt(v, allocator) }
	if v, ok := toml.table_get_string(tbl, "out"); ok { st.out = clone_opt(v, allocator) }
	if v, ok := toml.table_get_string(tbl, "path"); ok && len(st.out) == 0 { st.out = clone_opt(v, allocator) }
	if v, ok := toml.table_get_string(tbl, "mode"); ok { st.mode = clone_opt(v, allocator) }
	if v, ok := toml.table_get_string(tbl, "format"); ok { st.format = clone_opt(v, allocator) }
	if v, ok := toml.table_get_string(tbl, "wait_until"); ok { st.wait_until = clone_opt(v, allocator) }
	if v, ok := toml.table_get_string(tbl, "state"); ok { st.state = clone_opt(v, allocator) }
	if v, ok := toml.table_get_string(tbl, "attr"); ok { st.attr = clone_opt(v, allocator) }
	if v, ok := toml.table_get_string(tbl, "prompt_text"); ok { st.prompt_text = clone_opt(v, allocator) }
	if v, ok := toml.table_get_string(tbl, "scope"); ok { st.scope = clone_opt(v, allocator) }
	if v, ok := toml.table_get_string(tbl, "method"); ok { st.method = clone_opt(v, allocator) }
	if v, ok := toml.table_get_string(tbl, "content_type"); ok { st.content_type = clone_opt(v, allocator) }
	if v, ok := toml.table_get_string(tbl, "body"); ok { st.body = clone_opt(v, allocator) }
	if v, ok := toml.table_get_string(tbl, "body_json"); ok { st.body_json = clone_opt(v, allocator) }
	if v, ok := toml.table_get_string(tbl, "body_file"); ok { st.body_file = clone_opt(v, allocator) }
	if v, ok := toml.table_get_string(tbl, "fail_reason"); ok { st.fail_reason = clone_opt(v, allocator) }

	if v, ok := toml.table_get_string(tbl, "assert"); ok {
		ek, eok := parse_expect_kind(v)
		if !eok {
			step_destroy(&st, allocator)
			msg := fmt.aprintf("step[%d] (expect): unknown assert %q", idx, v, allocator = allocator)
			return {}, msg, .Validation_Error
		}
		st.expect_kind = ek
	}

	if v, ok := toml.table_get_int(tbl, "width"); ok { st.width = int(v) }
	if v, ok := toml.table_get_int(tbl, "height"); ok { st.height = int(v) }
	if v, ok := toml.table_get_int(tbl, "timeout_ms"); ok { st.timeout_ms = int(v) }
	if v, ok := toml.table_get_int(tbl, "delay_ms"); ok { st.delay_ms = int(v) }
	if v, ok := toml.table_get_int(tbl, "ms"); ok { st.ms = int(v) }
	if v, ok := toml.table_get_int(tbl, "status"); ok { st.status = int(v) }
	if v, ok := toml.table_get_int(tbl, "times"); ok { st.times = int(v) }
	if v, ok := toml.table_get_int(tbl, "count"); ok { st.count = int(v); st.has_count = true }
	if v, ok := toml.table_get_int(tbl, "max_depth"); ok { st.max_depth = int(v) }
	if v, ok := toml.table_get_int(tbl, "max_bytes"); ok { st.max_bytes = int(v) }
	if v, ok := toml.table_get_int(tbl, "quality"); ok { st.quality = int(v) }

	if v, ok := toml.table_get_float(tbl, "dx"); ok { st.dx = v } else if vi, iok := toml.table_get_int(tbl, "dx"); iok { st.dx = f64(vi) }
	if v, ok := toml.table_get_float(tbl, "dy"); ok { st.dy = v } else if vi, iok := toml.table_get_int(tbl, "dy"); iok { st.dy = f64(vi) }

	if v, ok := toml.table_get_bool(tbl, "accept"); ok { st.accept = v; st.has_accept = true }
	if v, ok := toml.table_get_bool(tbl, "interactive_only"); ok { st.interactive_only = v }
	if v, ok := toml.table_get_bool(tbl, "exact"); ok { st.exact = v }
	if v, ok := toml.table_get_bool(tbl, "negate"); ok { st.negate = v }

	if arr, ok := toml.table_get_array(tbl, "files"); ok && len(arr) > 0 {
		files, ferr := make([]string, len(arr), allocator)
		if ferr != .None {
			step_destroy(&st, allocator)
			return {}, "", .Alloc_Failed
		}
		for elem, i in arr {
			if elem.kind != .String {
				for j in 0 ..< i { delete(files[j], allocator) }
				delete(files, allocator)
				step_destroy(&st, allocator)
				msg := fmt.aprintf("step[%d] (upload): 'files' entries must be strings", idx, allocator = allocator)
				return {}, msg, .Validation_Error
			}
			files[i] = clone_opt(elem.str_val, allocator)
		}
		st.files = files
	} else if f_single, fok := toml.table_get_string(tbl, "file"); fok && len(f_single) > 0 {
		files, ferr := make([]string, 1, allocator)
		if ferr == .None {
			files[0] = clone_opt(f_single, allocator)
			st.files = files
		}
	}

	if htbl, ok := toml.table_get_table(tbl, "headers"); ok && len(htbl.entries) > 0 {
		hdrs, herr := make([][2]string, len(htbl.entries), allocator)
		if herr == .None {
			for ent, i in htbl.entries {
				hdrs[i][0] = clone_opt(ent.key, allocator)
				if ent.value.kind == .String {
					hdrs[i][1] = clone_opt(ent.value.str_val, allocator)
				}
			}
			st.headers = hdrs
		}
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
		msg, _ := strings.clone("invalid TOML scenario syntax", allocator)
		return {}, msg, .Parse_Error
	}
	root := pr.doc.root

	sc := Scenario{allocator = allocator}
	if v, ok := toml.table_get_string(root, "name"); ok { sc.name = clone_opt(v, allocator) }
	if v, ok := toml.table_get_string(root, "base_url"); ok { sc.base_url = clone_opt(v, allocator) }
	if v, ok := toml.table_get_string(root, "viewport"); ok { sc.viewport = clone_opt(v, allocator) }
	if v, ok := toml.table_get_string(root, "color_scheme"); ok { sc.color_scheme = clone_opt(v, allocator) }
	if v, ok := toml.table_get_string(root, "reduced_motion"); ok { sc.reduced_motion = clone_opt(v, allocator) }
	if v, ok := toml.table_get_int(root, "timeout_ms"); ok { sc.timeout_ms = int(v) }

	steps_arr, has_steps := toml.table_get_array(root, "steps")
	if !has_steps || len(steps_arr) == 0 {
		scenario_destroy(&sc)
		msg, _ := strings.clone("TOML scenario requires at least one [[steps]] entry", allocator)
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
			msg := fmt.aprintf("step[%d]: expected table", i, allocator = allocator)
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

@(private = "file")
parse_step_from_json :: proc(
	obj: ^json.Object,
	idx: int,
	allocator: mem.Allocator,
) -> (Step, string, Runner_Error) {
	action, has_action := json.object_get_string(obj, "action")
	if !has_action {
		action, has_action = json.object_get_string(obj, "kind")
	}
	if !has_action {
		action, has_action = json.object_get_string(obj, "do")
	}
	if !has_action || len(action) == 0 {
		msg := fmt.aprintf("step[%d]: missing 'action'", idx, allocator = allocator)
		return {}, msg, .Validation_Error
	}
	kind, kok := parse_step_kind(action)
	if !kok {
		msg := fmt.aprintf("step[%d]: unknown action %q", idx, action, allocator = allocator)
		return {}, msg, .Validation_Error
	}

	st := Step{
		kind       = kind,
		index      = idx,
		action_raw = clone_opt(action, allocator),
	}

	if v, ok := json.object_get_string(obj, "name"); ok { st.name = clone_opt(v, allocator) }
	if v, ok := json.object_get_string(obj, "url"); ok { st.url = clone_opt(v, allocator) }
	if v, ok := json.object_get_string(obj, "selector"); ok { st.selector = clone_opt(v, allocator) }
	if v, ok := json.object_get_string(obj, "target"); ok && len(st.selector) == 0 { st.selector = clone_opt(v, allocator) }
	if v, ok := json.object_get_string(obj, "value"); ok { st.value = clone_opt(v, allocator) }
	if v, ok := json.object_get_string(obj, "text"); ok { st.text = clone_opt(v, allocator) }
	if v, ok := json.object_get_string(obj, "key"); ok { st.key = clone_opt(v, allocator) }
	if v, ok := json.object_get_string(obj, "preset"); ok { st.preset = clone_opt(v, allocator) }
	if v, ok := json.object_get_string(obj, "color_scheme"); ok { st.color_scheme = clone_opt(v, allocator) }
	if v, ok := json.object_get_string(obj, "reduced_motion"); ok { st.reduced_motion = clone_opt(v, allocator) }
	if v, ok := json.object_get_string(obj, "expr"); ok { st.expr = clone_opt(v, allocator) }
	if v, ok := json.object_get_string(obj, "out"); ok { st.out = clone_opt(v, allocator) }
	if v, ok := json.object_get_string(obj, "path"); ok && len(st.out) == 0 { st.out = clone_opt(v, allocator) }
	if v, ok := json.object_get_string(obj, "mode"); ok { st.mode = clone_opt(v, allocator) }
	if v, ok := json.object_get_string(obj, "format"); ok { st.format = clone_opt(v, allocator) }
	if v, ok := json.object_get_string(obj, "wait_until"); ok { st.wait_until = clone_opt(v, allocator) }
	if v, ok := json.object_get_string(obj, "state"); ok { st.state = clone_opt(v, allocator) }
	if v, ok := json.object_get_string(obj, "attr"); ok { st.attr = clone_opt(v, allocator) }
	if v, ok := json.object_get_string(obj, "prompt_text"); ok { st.prompt_text = clone_opt(v, allocator) }
	if v, ok := json.object_get_string(obj, "scope"); ok { st.scope = clone_opt(v, allocator) }
	if v, ok := json.object_get_string(obj, "method"); ok { st.method = clone_opt(v, allocator) }
	if v, ok := json.object_get_string(obj, "content_type"); ok { st.content_type = clone_opt(v, allocator) }
	if v, ok := json.object_get_string(obj, "body"); ok { st.body = clone_opt(v, allocator) }
	if v, ok := json.object_get_string(obj, "body_json"); ok { st.body_json = clone_opt(v, allocator) }
	if v, ok := json.object_get_string(obj, "body_file"); ok { st.body_file = clone_opt(v, allocator) }
	if v, ok := json.object_get_string(obj, "fail_reason"); ok { st.fail_reason = clone_opt(v, allocator) }

	if v, ok := json.object_get_string(obj, "assert"); ok {
		ek, eok := parse_expect_kind(v)
		if !eok {
			step_destroy(&st, allocator)
			msg := fmt.aprintf("step[%d] (expect): unknown assert %q", idx, v, allocator = allocator)
			return {}, msg, .Validation_Error
		}
		st.expect_kind = ek
	}

	if v, ok := json.object_get_int(obj, "width"); ok { st.width = int(v) }
	if v, ok := json.object_get_int(obj, "height"); ok { st.height = int(v) }
	if v, ok := json.object_get_int(obj, "timeout_ms"); ok { st.timeout_ms = int(v) }
	if v, ok := json.object_get_int(obj, "delay_ms"); ok { st.delay_ms = int(v) }
	if v, ok := json.object_get_int(obj, "ms"); ok { st.ms = int(v) }
	if v, ok := json.object_get_int(obj, "status"); ok { st.status = int(v) }
	if v, ok := json.object_get_int(obj, "times"); ok { st.times = int(v) }
	if v, ok := json.object_get_int(obj, "count"); ok { st.count = int(v); st.has_count = true }
	if v, ok := json.object_get_int(obj, "max_depth"); ok { st.max_depth = int(v) }
	if v, ok := json.object_get_int(obj, "max_bytes"); ok { st.max_bytes = int(v) }
	if v, ok := json.object_get_int(obj, "quality"); ok { st.quality = int(v) }
	if v, ok := json.object_get_number(obj, "dx"); ok { st.dx = v }
	if v, ok := json.object_get_number(obj, "dy"); ok { st.dy = v }

	if v, ok := json.object_get_bool(obj, "accept"); ok { st.accept = v; st.has_accept = true }
	if v, ok := json.object_get_bool(obj, "interactive_only"); ok { st.interactive_only = v }
	if v, ok := json.object_get_bool(obj, "exact"); ok { st.exact = v }
	if v, ok := json.object_get_bool(obj, "negate"); ok { st.negate = v }

	if arr, ok := json.object_get_array(obj, "files"); ok && len(arr) > 0 {
		files, ferr := make([]string, len(arr), allocator)
		if ferr != .None {
			step_destroy(&st, allocator)
			return {}, "", .Alloc_Failed
		}
		for i in 0 ..< len(arr) {
			fs, sok := json.value_string(&arr[i])
			if !sok {
				for j in 0 ..< i { delete(files[j], allocator) }
				delete(files, allocator)
				step_destroy(&st, allocator)
				msg := fmt.aprintf("step[%d] (upload): 'files' entries must be strings", idx, allocator = allocator)
				return {}, msg, .Validation_Error
			}
			files[i] = clone_opt(fs, allocator)
		}
		st.files = files
	} else if f_single, fok := json.object_get_string(obj, "file"); fok && len(f_single) > 0 {
		files, ferr := make([]string, 1, allocator)
		if ferr == .None {
			files[0] = clone_opt(f_single, allocator)
			st.files = files
		}
	}

	if hobj, ok := json.object_get_object(obj, "headers"); ok && len(hobj.members) > 0 {
		hdrs, herr := make([][2]string, len(hobj.members), allocator)
		if herr == .None {
			for i in 0 ..< len(hobj.members) {
				hdrs[i][0] = clone_opt(hobj.members[i].key, allocator)
				if hv, hok := json.value_string(&hobj.members[i].value); hok {
					hdrs[i][1] = clone_opt(hv, allocator)
				}
			}
			st.headers = hdrs
		}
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
		msg, _ := strings.clone("invalid JSON scenario syntax", allocator)
		return {}, msg, .Parse_Error
	}

	sc := Scenario{allocator = allocator}
	steps_arr: []json.Value

	if root_arr, is_arr := json.value_array(&pr.doc.root); is_arr {
		sc.name = clone_opt("inline", allocator)
		steps_arr = root_arr
	} else if root_obj, is_obj := json.value_object(&pr.doc.root); is_obj {
		if v, ok := json.object_get_string(root_obj, "name"); ok { sc.name = clone_opt(v, allocator) }
		if v, ok := json.object_get_string(root_obj, "base_url"); ok { sc.base_url = clone_opt(v, allocator) }
		if v, ok := json.object_get_string(root_obj, "viewport"); ok { sc.viewport = clone_opt(v, allocator) }
		if v, ok := json.object_get_string(root_obj, "color_scheme"); ok { sc.color_scheme = clone_opt(v, allocator) }
		if v, ok := json.object_get_string(root_obj, "reduced_motion"); ok { sc.reduced_motion = clone_opt(v, allocator) }
		if v, ok := json.object_get_int(root_obj, "timeout_ms"); ok { sc.timeout_ms = int(v) }
		arr, has_arr := json.object_get_array(root_obj, "steps")
		if !has_arr {
			scenario_destroy(&sc)
			msg, _ := strings.clone("JSON scenario requires 'steps' array", allocator)
			return {}, msg, .Validation_Error
		}
		steps_arr = arr
	} else {
		scenario_destroy(&sc)
		msg, _ := strings.clone("JSON scenario root must be object or array", allocator)
		return {}, msg, .Parse_Error
	}

	if len(steps_arr) == 0 {
		scenario_destroy(&sc)
		msg, _ := strings.clone("scenario requires at least one step", allocator)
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
			msg := fmt.aprintf("step[%d]: expected JSON object", i, allocator = allocator)
			return {}, msg, .Validation_Error
		}
		st, smsg, err := parse_step_from_json(sobj, i, allocator)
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
		msg := fmt.aprintf("failed to read scenario file %q", path, allocator = allocator)
		return {}, msg, .IO_Error
	}
	defer delete(data, allocator)

	if strings.has_suffix(path, ".json") {
		return parse_scenario_json(string(data), allocator)
	}
	return parse_scenario_toml(string(data), allocator)
}
