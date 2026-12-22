#+vet explicit-allocators
package browser_driver

import "core:fmt"
import "core:math"
import "core:mem"
import "core:strings"
import "core:time"
import "mimir:arena"
import json "../../json"
import cdp "mimir_browser:cdp"

Actionability_Req :: struct {
	need_visible:  bool,
	need_scroll:   bool,
	need_stable:   bool,
	need_enabled:  bool,
	need_editable: bool,
	need_hit_test: bool,
}

Action_Target :: struct {
	object_id:       string,
	backend_node_id: i64,
	x:               f64,
	y:               f64,
	left:            f64,
	top:             f64,
	width:           f64,
	height:          f64,
	checked:         bool,
	enabled:         bool,
	editable:        bool,
	allocator:       mem.Allocator,
}

action_target_destroy :: proc(t: ^Action_Target) {
	if t == nil || t.allocator.procedure == nil {
		return
	}
	delete(t.object_id, t.allocator)
	t^ = {}
}

@(require_results)
is_transient_nav_race :: proc(msg: string) -> bool {
	return strings.contains(msg, "Execution context was destroyed") ||
		strings.contains(msg, "Cannot find context") ||
		strings.contains(msg, "No node with given id") ||
		strings.contains(msg, "Could not find node") ||
		strings.contains(msg, "Node is detached") ||
		strings.contains(msg, "Cannot find object")
}

// Verify hit-test at (x, y) using DOM.getNodeForLocation({x, y, includeUserAgentShadowDOM: true})
// so both open and closed Shadow DOM (Concept Red-Team B7) pierce cleanly.
@(private = "file")
verify_hit_test :: proc(
	s: ^Session,
	target_object_id: string,
	cx, cy: f64,
	allocator: mem.Allocator,
) -> (hit_ok: bool, retryable: bool) {
	ix := i64(math.round(cx))
	iy := i64(math.round(cy))
	if ix < 0 {
		ix = 0
	}
	if iy < 0 {
		iy = 0
	}

	lw: cdp.JSON_Writer
	if cdp.jw_init(&lw, 128, allocator) != .None {
		return false, false
	}
	defer cdp.jw_destroy(&lw)
	cdp.jw_begin_object(&lw)
	cdp.jw_kv_int(&lw, "x", ix)
	cdp.jw_kv_int(&lw, "y", iy)
	cdp.jw_kv_bool(&lw, "includeUserAgentShadowDOM", true)
	cdp.jw_end_object(&lw)

	loc_res, lerr := cdp.call(
		s.cdp,
		s.session_id,
		"DOM.getNodeForLocation",
		cdp.jw_string(&lw),
		3000,
		allocator,
	)
	defer cdp.call_result_destroy(&loc_res)
	if lerr != .None || !loc_res.ok {
		return false, is_transient_nav_race(loc_res.remote_error_msg)
	}

	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 512 * 1024}) != nil {
		return false, false
	}
	defer arena.destroy(&a)

	loc_obj, lok := cdp.parse_result_object(&a, loc_res.raw_frame)
	if !lok {
		return false, true
	}
	hit_backend_id, has_bid := json.object_get_int(loc_obj, "backendNodeId")
	if !has_bid || hit_backend_id == 0 {
		return false, true
	}

	// Resolve hit backendNodeId in STEP_OBJECT_GROUP (cleaned up by release_step_objects).
	rw: cdp.JSON_Writer
	if cdp.jw_init(&rw, 128, allocator) != .None {
		return false, false
	}
	defer cdp.jw_destroy(&rw)
	cdp.jw_begin_object(&rw)
	cdp.jw_kv_int(&rw, "backendNodeId", hit_backend_id)
	cdp.jw_kv_string(&rw, "objectGroup", STEP_OBJECT_GROUP)
	cdp.jw_end_object(&rw)

	res_node, rerr := cdp.call(s.cdp, s.session_id, "DOM.resolveNode", cdp.jw_string(&rw), 3000, allocator)
	defer cdp.call_result_destroy(&res_node)
	if rerr != .None || !res_node.ok {
		return false, is_transient_nav_race(res_node.remote_error_msg)
	}

	arena.reset(&a)
	rn_obj, rn_ok := cdp.parse_result_object(&a, res_node.raw_frame)
	if !rn_ok {
		return false, true
	}
	obj_wrap, ow_ok := json.object_get_object(rn_obj, "object")
	if !ow_ok {
		return false, true
	}
	hit_oid, has_hit_oid := json.object_get_string(obj_wrap, "objectId")
	if !has_hit_oid || len(hit_oid) == 0 {
		return false, true
	}

	// Call JS_HIT_NODE_MATCHES_FN on `target_object_id` passing `hit_oid`.
	cw: cdp.JSON_Writer
	if cdp.jw_init(&cw, 512, allocator) != .None {
		return false, false
	}
	defer cdp.jw_destroy(&cw)
	cdp.jw_begin_object(&cw)
	cdp.jw_kv_string(&cw, "objectId", target_object_id)
	cdp.jw_kv_string(&cw, "functionDeclaration", JS_HIT_NODE_MATCHES_FN)
	cdp.jw_key(&cw, "arguments")
	cdp.jw_begin_array(&cw)
	cdp.jw_begin_object(&cw)
	cdp.jw_kv_string(&cw, "objectId", hit_oid)
	cdp.jw_end_object(&cw)
	cdp.jw_end_array(&cw)
	cdp.jw_kv_bool(&cw, "returnByValue", true)
	cdp.jw_end_object(&cw)

	cmp_res, cerr := cdp.call(
		s.cdp,
		s.session_id,
		"Runtime.callFunctionOn",
		cdp.jw_string(&cw),
		3000,
		allocator,
	)
	defer cdp.call_result_destroy(&cmp_res)
	if cerr != .None || !cmp_res.ok {
		return false, is_transient_nav_race(cmp_res.remote_error_msg)
	}

	arena.reset(&a)
	co, cok := cdp.parse_result_object(&a, cmp_res.raw_frame)
	if !cok {
		return false, false
	}
	ro, rok := json.object_get_object(co, "result")
	if !rok {
		return false, false
	}
	matched, _ := json.object_get_bool(ro, "value")
	return matched, false
}

// 6-step Auto-Waiting Actionability Engine:
//   1. attached & strict count == 1
//   2. visible
//   3. scrollIntoView
//   4. stable (2 consecutive rAF frames, 50ms fallback if hidden - Concept B6)
//   5. enabled / editable
//   6. hit-test via DOM.getNodeForLocation(includeUserAgentShadowDOM: true) (Concept B7)
// Caller MUST call `release_step_objects(s)` after finishing with the returned `Action_Target.object_id`.
@(require_results)
wait_actionable :: proc(
	s: ^Session,
	locator_str: string,
	req: Actionability_Req,
	timeout_ms: int = 0,
	allocator: mem.Allocator = {},
) -> (Action_Target, Driver_Error) {
	if s == nil {
		return {}, .Invalid_Argument
	}
	alloc := allocator if allocator.procedure != nil else s.allocator
	eff := effective_timeout(s, timeout_ms)
	deadline := time.Tick{
		_nsec = time.tick_now()._nsec + i64(eff) * i64(time.Millisecond),
	}

	last_err := Driver_Error.Timeout
	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 512 * 1024}) != nil {
		return {}, .Alloc_Failed
	}
	defer arena.destroy(&a)

	for {
		// Step 1: resolve locator (strict count == 1).
		oid, bid, rerr := resolve_locator_object(s, locator_str, alloc)
		if rerr != .None {
			if rerr == .Invalid_Locator || rerr == .Ambiguous_Locator || rerr == .Stale_Ref {
				return {}, rerr
			}
			last_err = rerr
			if time.tick_now()._nsec >= deadline._nsec {
				return {}, last_err
			}
			time.sleep(50 * time.Millisecond)
			continue
		}

		// Steps 2..5: visibility + scrollIntoView + 2-rAF stability + enabled/editable.
		cw: cdp.JSON_Writer
		if cdp.jw_init(&cw, len(JS_CHECK_ACTIONABLE_FN) + 256, alloc) != .None {
			delete(oid, alloc)
			release_step_objects(s)
			return {}, .Alloc_Failed
		}
		cdp.jw_begin_object(&cw)
		cdp.jw_kv_string(&cw, "objectId", oid)
		cdp.jw_kv_string(&cw, "functionDeclaration", JS_CHECK_ACTIONABLE_FN)
		cdp.jw_key(&cw, "arguments")
		cdp.jw_begin_array(&cw)
		cdp.jw_begin_object(&cw)
		cdp.jw_kv_bool(&cw, "value", req.need_scroll)
		cdp.jw_end_object(&cw)
		cdp.jw_begin_object(&cw)
		cdp.jw_kv_bool(&cw, "value", req.need_stable)
		cdp.jw_end_object(&cw)
		cdp.jw_end_array(&cw)
		cdp.jw_kv_bool(&cw, "awaitPromise", true)
		cdp.jw_kv_bool(&cw, "returnByValue", true)
		cdp.jw_end_object(&cw)

		res, cerr := cdp.call(
			s.cdp,
			s.session_id,
			"Runtime.callFunctionOn",
			cdp.jw_string(&cw),
			min(eff, 5000),
			alloc,
		)
		cdp.jw_destroy(&cw)

		if cerr != .None || !res.ok {
			retryable := is_transient_nav_race(res.remote_error_msg)
			cdp.call_result_destroy(&res)
			delete(oid, alloc)
			release_step_objects(s)
			last_err = .Not_Actionable if retryable else .CDP_Failed
			if time.tick_now()._nsec >= deadline._nsec {
				return {}, last_err
			}
			time.sleep(50 * time.Millisecond)
			continue
		}

		arena.reset(&a)
		obj, ok := cdp.parse_result_object(&a, res.raw_frame)
		r_obj: ^json.Object
		val_obj: ^json.Object
		if ok {
			if ro, rok := json.object_get_object(obj, "result"); rok {
				r_obj = ro
				if vo, vok := json.object_get_object(r_obj, "value"); vok {
					val_obj = vo
				}
			}
		}

		if val_obj == nil {
			cdp.call_result_destroy(&res)
			delete(oid, alloc)
			release_step_objects(s)
			last_err = .Not_Actionable
			if time.tick_now()._nsec >= deadline._nsec {
				return {}, last_err
			}
			time.sleep(50 * time.Millisecond)
			continue
		}

		connected, _ := json.object_get_bool(val_obj, "connected")
		visible, _ := json.object_get_bool(val_obj, "visible")
		stable, _ := json.object_get_bool(val_obj, "stable")
		enabled, _ := json.object_get_bool(val_obj, "enabled")
		editable, _ := json.object_get_bool(val_obj, "editable")
		cx, _ := json.object_get_number(val_obj, "x")
		cy, _ := json.object_get_number(val_obj, "y")
		left, _ := json.object_get_number(val_obj, "left")
		top, _ := json.object_get_number(val_obj, "top")
		width, _ := json.object_get_number(val_obj, "width")
		height, _ := json.object_get_number(val_obj, "height")
		checked, _ := json.object_get_bool(val_obj, "checked")
		cdp.call_result_destroy(&res)

		fail_err := Driver_Error.None
		if !connected {
			fail_err = .Element_Not_Found
		} else if req.need_visible && !visible {
			fail_err = .Not_Visible
		} else if req.need_stable && !stable {
			fail_err = .Not_Actionable
		} else if req.need_enabled && !enabled {
			fail_err = .Not_Enabled
		} else if req.need_editable && !editable {
			fail_err = .Not_Editable
		}

		if fail_err == .None && req.need_hit_test {
			hit_ok, _ := verify_hit_test(s, oid, cx, cy, alloc)
			if !hit_ok {
				fail_err = .Obscured
				msg := fmt.aprintf(
					"element %q obscured at (%.1f, %.1f)",
					locator_str,
					cx,
					cy,
					allocator = alloc,
				)
				set_session_error(s, msg)
				delete(msg, alloc)
			}
		}

		if fail_err == .None {
			return Action_Target{
				object_id       = oid,
				backend_node_id = bid,
				x               = cx,
				y               = cy,
				left            = left,
				top             = top,
				width           = width,
				height          = height,
				checked         = checked,
				enabled         = enabled,
				editable        = editable,
				allocator       = alloc,
			}, .None
		}

		delete(oid, alloc)
		release_step_objects(s)
		last_err = fail_err
		if time.tick_now()._nsec >= deadline._nsec {
			return {}, last_err
		}
		time.sleep(50 * time.Millisecond)
	}
}

wait_for_selector :: proc(
	s: ^Session,
	locator_str: string,
	state: Selector_Wait_State = .Visible,
	timeout_ms: int = 0,
) -> Driver_Error {
	eff := effective_timeout(s, timeout_ms)
	deadline := time.Tick{
		_nsec = time.tick_now()._nsec + i64(eff) * i64(time.Millisecond),
	}

	for {
		switch state {
		case .Attached:
			cnt, cerr := locator_count(s, locator_str, s.allocator)
			count := cnt.count
			locator_count_result_destroy(&cnt)
			if cerr == .Invalid_Locator {
				return .Invalid_Locator
			}
			if cerr == .None && count >= 1 {
				return .None
			}
		case .Detached:
			cnt, cerr := locator_count(s, locator_str, s.allocator)
			count := cnt.count
			locator_count_result_destroy(&cnt)
			if cerr == .Invalid_Locator {
				return .Invalid_Locator
			}
			if cerr == .None && count == 0 {
				return .None
			}
		case .Visible:
			tgt, terr := wait_actionable(
				s,
				locator_str,
				Actionability_Req{need_visible = true},
				min(eff, 250),
				s.allocator,
			)
			action_target_destroy(&tgt)
			release_step_objects(s)
			if terr == .None {
				return .None
			}
			if terr == .Invalid_Locator || terr == .Ambiguous_Locator || terr == .Stale_Ref {
				return terr
			}
		case .Hidden:
			cnt, cerr := locator_count(s, locator_str, s.allocator)
			count := cnt.count
			locator_count_result_destroy(&cnt)
			if cerr == .Invalid_Locator {
				return .Invalid_Locator
			}
			if cerr == .None && count == 0 {
				return .None
			}
			tgt, terr := wait_actionable(
				s,
				locator_str,
				Actionability_Req{need_visible = true},
				100,
				s.allocator,
			)
			action_target_destroy(&tgt)
			release_step_objects(s)
			if terr == .Not_Visible || terr == .Element_Not_Found {
				return .None
			}
		}

		if time.tick_now()._nsec >= deadline._nsec {
			return .Timeout
		}
		time.sleep(50 * time.Millisecond)
	}
}

Element_State :: struct {
	connected: bool,
	visible:   bool,
	enabled:   bool,
	checked:   bool,
	has_attr:  bool,
	text:      string,
	value:     string,
	attr:      string,
	allocator: mem.Allocator,
}

element_state_destroy :: proc(st: ^Element_State) {
	if st == nil || st.allocator.procedure == nil {
		return
	}
	a := st.allocator
	delete(st.text, a)
	delete(st.value, a)
	delete(st.attr, a)
	st^ = {}
}

@(require_results)
read_element_state :: proc(
	s: ^Session,
	locator_str: string,
	attr_name: string = "",
	allocator: mem.Allocator = {},
) -> (Element_State, Driver_Error) {
	alloc := allocator if allocator.procedure != nil else s.allocator
	oid, _, rerr := resolve_locator_object(s, locator_str, alloc)
	if rerr != .None {
		return {}, rerr
	}
	defer {
		delete(oid, alloc)
		release_step_objects(s)
	}

	cw: cdp.JSON_Writer
	if cdp.jw_init(&cw, len(JS_READ_ELEMENT_STATE_FN) + 192, alloc) != .None {
		return {}, .Alloc_Failed
	}
	defer cdp.jw_destroy(&cw)
	cdp.jw_begin_object(&cw)
	cdp.jw_kv_string(&cw, "objectId", oid)
	cdp.jw_kv_string(&cw, "functionDeclaration", JS_READ_ELEMENT_STATE_FN)
	cdp.jw_key(&cw, "arguments")
	cdp.jw_begin_array(&cw)
	cdp.jw_begin_object(&cw)
	cdp.jw_kv_string(&cw, "value", attr_name)
	cdp.jw_end_object(&cw)
	cdp.jw_end_array(&cw)
	cdp.jw_kv_bool(&cw, "returnByValue", true)
	cdp.jw_end_object(&cw)

	res, cerr := cdp.call(s.cdp, s.session_id, "Runtime.callFunctionOn", cdp.jw_string(&cw), 5000, alloc)
	defer cdp.call_result_destroy(&res)
	if cerr != .None || !res.ok {
		return {}, .CDP_Failed
	}

	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 512 * 1024}) != nil {
		return {}, .Alloc_Failed
	}
	defer arena.destroy(&a)

	obj, ok := cdp.parse_result_object(&a, res.raw_frame)
	if !ok {
		return {}, .CDP_Failed
	}
	r_obj, rok := json.object_get_object(obj, "result")
	if !rok {
		return {}, .CDP_Failed
	}
	v_obj, vok := json.object_get_object(r_obj, "value")
	if !vok {
		return {}, .CDP_Failed
	}

	connected, _ := json.object_get_bool(v_obj, "connected")
	visible, _ := json.object_get_bool(v_obj, "visible")
	enabled, _ := json.object_get_bool(v_obj, "enabled")
	checked, _ := json.object_get_bool(v_obj, "checked")
	has_attr, _ := json.object_get_bool(v_obj, "hasAttr")
	txt_s, _ := json.object_get_string(v_obj, "text")
	val_s, _ := json.object_get_string(v_obj, "value")
	att_s, _ := json.object_get_string(v_obj, "attr")

	txt_c, _ := strings.clone(txt_s, alloc)
	val_c, _ := strings.clone(val_s, alloc)
	att_c, _ := strings.clone(att_s, alloc)

	return Element_State{
		connected = connected,
		visible   = visible,
		enabled   = enabled,
		checked   = checked,
		has_attr  = has_attr,
		text      = txt_c,
		value     = val_c,
		attr      = att_c,
		allocator = alloc,
	}, .None
}
