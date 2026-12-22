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
	object_id:           string,
	owner_session_id:    string,
	frame_id:            string,
	backend_node_id:     i64,
	x:                   f64, // Top-level Viewport X (for Input.dispatchMouseEvent)
	y:                   f64, // Top-level Viewport Y (for Input.dispatchMouseEvent)
	doc_x:               f64, // Top-level Document X (for DOM.getNodeForLocation)
	doc_y:               f64, // Top-level Document Y (for DOM.getNodeForLocation)
	left:                f64, // Top-level Viewport left
	top:                 f64, // Top-level Viewport top
	doc_left:            f64, // Top-level Document left (for Page.captureScreenshot clip)
	doc_top:             f64, // Top-level Document top (for Page.captureScreenshot clip)
	width:               f64,
	height:              f64,
	checked:             bool,
	enabled:             bool,
	editable:            bool,
	special_value_input: bool,
	allocator:           mem.Allocator,
}

action_target_destroy :: proc(t: ^Action_Target) {
	if t == nil || t.allocator.procedure == nil {
		return
	}
	a := t.allocator
	delete(t.object_id, a)
	delete(t.owner_session_id, a)
	delete(t.frame_id, a)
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

// Resolve an element's `backendNodeId` via `DOM.describeNode({objectId})`.
@(private = "file")
describe_object_backend_id :: proc(s: ^Session, target_session_id: string, object_id: string, allocator: mem.Allocator) -> i64 {
	w: cdp.JSON_Writer
	if cdp.jw_init(&w, 128, allocator) != .None {
		return 0
	}
	defer cdp.jw_destroy(&w)
	cdp.jw_begin_object(&w)
	cdp.jw_kv_string(&w, "objectId", object_id)
	cdp.jw_end_object(&w)

	res, err := cdp.call(s.cdp, target_session_id, "DOM.describeNode", cdp.jw_string(&w), 3000, allocator)
	defer cdp.call_result_destroy(&res)
	if err != .None || !res.ok {
		return 0
	}
	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 256 * 1024}) != nil {
		return 0
	}
	defer arena.destroy(&a)
	if obj, ok := cdp.parse_result_object(&a, res.raw_frame); ok {
		if node, nok := json.object_get_object(obj, "node"); nok {
			bid, _ := json.object_get_int(node, "backendNodeId")
			return bid
		}
	}
	return 0
}

// Check whether `backend_node_id` describes a CSS pseudo-element (`::before`, `::after`, etc.).
@(private = "file")
describe_backend_node_is_pseudo :: proc(
	s: ^Session,
	target_session_id: string,
	backend_node_id: i64,
	allocator: mem.Allocator,
) -> bool {
	if backend_node_id <= 0 {
		return false
	}
	w: cdp.JSON_Writer
	if cdp.jw_init(&w, 96, allocator) != .None {
		return false
	}
	defer cdp.jw_destroy(&w)
	cdp.jw_begin_object(&w)
	cdp.jw_kv_int(&w, "backendNodeId", backend_node_id)
	cdp.jw_end_object(&w)

	res, err := cdp.call(s.cdp, target_session_id, "DOM.describeNode", cdp.jw_string(&w), 3000, allocator)
	defer cdp.call_result_destroy(&res)
	if err != .None || !res.ok {
		return false
	}
	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 256 * 1024}) != nil {
		return false
	}
	defer arena.destroy(&a)
	obj, ok := cdp.parse_result_object(&a, res.raw_frame)
	if !ok {
		return false
	}
	node, nok := json.object_get_object(obj, "node")
	if !nok {
		return false
	}
	node_type, _ := json.object_get_int(node, "nodeType")
	if pt, has_pt := json.object_get_string(node, "pseudoType"); has_pt && len(pt) > 0 && node_type == 1 {
		return true
	}
	if nn, has_nn := json.object_get_string(node, "nodeName"); has_nn && strings.has_prefix(nn, "::") {
		return true
	}
	return false
}

// Verify hit-test via JS `elementFromPoint(viewport_x, viewport_y)` piercing open shadow roots &
// same-origin iframes (resolves `::before`/`::after` pseudo-elements to their originating host).
@(private = "file")
verify_hit_test_js_element_from_point :: proc(
	s: ^Session,
	target_session_id: string,
	target_object_id: string,
	viewport_x, viewport_y: f64,
	allocator: mem.Allocator,
) -> bool {
	cw: cdp.JSON_Writer
	if cdp.jw_init(&cw, len(JS_ELEMENT_FROM_POINT_MATCHES_FN) + 192, allocator) != .None {
		return false
	}
	defer cdp.jw_destroy(&cw)
	cdp.jw_begin_object(&cw)
	cdp.jw_kv_string(&cw, "objectId", target_object_id)
	cdp.jw_kv_string(&cw, "functionDeclaration", JS_ELEMENT_FROM_POINT_MATCHES_FN)
	cdp.jw_key(&cw, "arguments")
	cdp.jw_begin_array(&cw)
	cdp.jw_begin_object(&cw)
	cdp.jw_kv_float(&cw, "value", viewport_x)
	cdp.jw_end_object(&cw)
	cdp.jw_begin_object(&cw)
	cdp.jw_kv_float(&cw, "value", viewport_y)
	cdp.jw_end_object(&cw)
	cdp.jw_end_array(&cw)
	cdp.jw_kv_bool(&cw, "returnByValue", true)
	cdp.jw_end_object(&cw)

	res, err := cdp.call(s.cdp, target_session_id, "Runtime.callFunctionOn", cdp.jw_string(&cw), 3000, allocator)
	defer cdp.call_result_destroy(&res)
	if err != .None || !res.ok {
		return false
	}
	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 256 * 1024}) != nil {
		return false
	}
	defer arena.destroy(&a)
	obj, ok := cdp.parse_result_object(&a, res.raw_frame)
	if !ok {
		return false
	}
	ro, rok := json.object_get_object(obj, "result")
	if !rok {
		return false
	}
	matched, _ := json.object_get_bool(ro, "value")
	return matched
}

// B-P0-2: Verify hit-test at document coordinates `(doc_x, doc_y)` on `target_session_id` using
// `DOM.getNodeForLocation({x, y, includeUserAgentShadowDOM: true})`.
// Handles scrolled pages, open/closed Shadow DOM (Concept B7), wrapping <label>,
// same-origin iframes, cross-origin OOPIFs, and CSS ::before/::after pseudo-elements!
@(private = "file")
verify_hit_test :: proc(
	s: ^Session,
	target_session_id: string,
	target_object_id: string,
	target_backend_id: i64,
	context_id: i64,
	viewport_x, viewport_y: f64,
	doc_x, doc_y: f64,
	allocator: mem.Allocator,
) -> (hit_ok: bool, retryable: bool) {
	ix := i64(math.round(doc_x))
	iy := i64(math.round(doc_y))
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
		target_session_id,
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

	// Fast-path exact backendNodeId match (works seamlessly across shadow roots & iframes!).
	if target_backend_id > 0 && hit_backend_id == target_backend_id {
		return true, false
	}

	// Resolve hit backendNodeId in STEP_OBJECT_GROUP (cleaned up by release_step_objects_on).
	rw: cdp.JSON_Writer
	if cdp.jw_init(&rw, 128, allocator) != .None {
		return false, false
	}
	defer cdp.jw_destroy(&rw)
	cdp.jw_begin_object(&rw)
	cdp.jw_kv_int(&rw, "backendNodeId", hit_backend_id)
	cdp.jw_kv_string(&rw, "objectGroup", STEP_OBJECT_GROUP)
	if context_id > 0 {
		cdp.jw_kv_int(&rw, "executionContextId", context_id)
	}
	cdp.jw_end_object(&rw)

	res_node, rerr := cdp.call(s.cdp, target_session_id, "DOM.resolveNode", cdp.jw_string(&rw), 3000, allocator)
	defer cdp.call_result_destroy(&res_node)
	if rerr != .None || !res_node.ok {
		if verify_hit_test_js_element_from_point(s, target_session_id, target_object_id, viewport_x, viewport_y, allocator) {
			return true, false
		}
		return false, is_transient_nav_race(res_node.remote_error_msg)
	}

	arena.reset(&a)
	rn_obj, rn_ok := cdp.parse_result_object(&a, res_node.raw_frame)
	if !rn_ok {
		return false, true
	}
	obj_wrap, ow_ok := json.object_get_object(rn_obj, "object")
	if !ow_ok {
		if verify_hit_test_js_element_from_point(s, target_session_id, target_object_id, viewport_x, viewport_y, allocator) {
			return true, false
		}
		return false, true
	}
	hit_oid, has_hit_oid := json.object_get_string(obj_wrap, "objectId")
	if !has_hit_oid || len(hit_oid) == 0 {
		if verify_hit_test_js_element_from_point(s, target_session_id, target_object_id, viewport_x, viewport_y, allocator) {
			return true, false
		}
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
		target_session_id,
		"Runtime.callFunctionOn",
		cdp.jw_string(&cw),
		3000,
		allocator,
	)
	defer cdp.call_result_destroy(&cmp_res)
	if cerr != .None || !cmp_res.ok {
		t_bid := target_backend_id
		if t_bid == 0 {
			t_bid = describe_object_backend_id(s, target_session_id, target_object_id, allocator)
		}
		if t_bid > 0 && t_bid == hit_backend_id {
			return true, false
		}
		if describe_backend_node_is_pseudo(s, target_session_id, hit_backend_id, allocator) &&
		   verify_hit_test_js_element_from_point(s, target_session_id, target_object_id, viewport_x, viewport_y, allocator) {
			return true, false
		}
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
	if matched {
		return true, false
	}
	if describe_backend_node_is_pseudo(s, target_session_id, hit_backend_id, allocator) {
		return verify_hit_test_js_element_from_point(s, target_session_id, target_object_id, viewport_x, viewport_y, allocator), false
	}
	return false, false
}

// Resolve a parent <iframe> element's content-box offset (viewport & document) for an OOPIF `frame_id`.
@(private = "file")
resolve_oopif_parent_offset :: proc(
	s: ^Session,
	frame_id: string,
	existing_iframe_oid: string,
	need_scroll: bool,
	allocator: mem.Allocator,
) -> (
	iframe_oid: string,
	iframe_bid: i64,
	left, top, doc_left, doc_top: f64,
	visible: bool,
	ok: bool,
) {
	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 256 * 1024}) != nil {
		return "", 0, 0, 0, 0, 0, false, false
	}
	defer arena.destroy(&a)

	oid := ""
	bid := i64(0)
	if len(existing_iframe_oid) > 0 {
		oid, _ = strings.clone(existing_iframe_oid, allocator)
		bid = describe_object_backend_id(s, s.session_id, oid, allocator)
	} else if len(frame_id) > 0 {
		fw: cdp.JSON_Writer
		if cdp.jw_init(&fw, 96, allocator) != .None {
			return "", 0, 0, 0, 0, 0, false, false
		}
		cdp.jw_begin_object(&fw)
		cdp.jw_kv_string(&fw, "frameId", frame_id)
		cdp.jw_end_object(&fw)
		fres, ferr := cdp.call(s.cdp, s.session_id, "DOM.getFrameOwner", cdp.jw_string(&fw), 3000, allocator)
		cdp.jw_destroy(&fw)
		defer cdp.call_result_destroy(&fres)
		if ferr != .None || !fres.ok {
			return "", 0, 0, 0, 0, 0, false, false
		}
		if fobj, fok := cdp.parse_result_object(&a, fres.raw_frame); fok {
			bid, _ = json.object_get_int(fobj, "backendNodeId")
		}
		if bid <= 0 {
			return "", 0, 0, 0, 0, 0, false, false
		}
		rw: cdp.JSON_Writer
		if cdp.jw_init(&rw, 128, allocator) != .None {
			return "", 0, 0, 0, 0, 0, false, false
		}
		cdp.jw_begin_object(&rw)
		cdp.jw_kv_int(&rw, "backendNodeId", bid)
		cdp.jw_kv_string(&rw, "objectGroup", STEP_OBJECT_GROUP)
		cdp.jw_end_object(&rw)
		rres, rerr := cdp.call(s.cdp, s.session_id, "DOM.resolveNode", cdp.jw_string(&rw), 3000, allocator)
		cdp.jw_destroy(&rw)
		defer cdp.call_result_destroy(&rres)
		if rerr != .None || !rres.ok {
			return "", 0, 0, 0, 0, 0, false, false
		}
		arena.reset(&a)
		if robj, rok := cdp.parse_result_object(&a, rres.raw_frame); rok {
			if wrap, wok := json.object_get_object(robj, "object"); wok {
				if s_oid, has_s := json.object_get_string(wrap, "objectId"); has_s && len(s_oid) > 0 {
					oid, _ = strings.clone(s_oid, allocator)
				}
			}
		}
	}

	if len(oid) == 0 {
		return "", 0, 0, 0, 0, 0, false, false
	}

	cw: cdp.JSON_Writer
	if cdp.jw_init(&cw, len(JS_GET_IFRAME_CONTENT_OFFSET_FN) + 160, allocator) != .None {
		delete(oid, allocator)
		return "", 0, 0, 0, 0, 0, false, false
	}
	defer cdp.jw_destroy(&cw)
	cdp.jw_begin_object(&cw)
	cdp.jw_kv_string(&cw, "objectId", oid)
	cdp.jw_kv_string(&cw, "functionDeclaration", JS_GET_IFRAME_CONTENT_OFFSET_FN)
	cdp.jw_key(&cw, "arguments")
	cdp.jw_begin_array(&cw)
	cdp.jw_begin_object(&cw)
	cdp.jw_kv_bool(&cw, "value", need_scroll)
	cdp.jw_end_object(&cw)
	cdp.jw_end_array(&cw)
	cdp.jw_kv_bool(&cw, "returnByValue", true)
	cdp.jw_end_object(&cw)

	cres, cerr := cdp.call(s.cdp, s.session_id, "Runtime.callFunctionOn", cdp.jw_string(&cw), 3000, allocator)
	defer cdp.call_result_destroy(&cres)
	if cerr != .None || !cres.ok {
		delete(oid, allocator)
		return "", 0, 0, 0, 0, 0, false, false
	}

	arena.reset(&a)
	obj, pok := cdp.parse_result_object(&a, cres.raw_frame)
	if !pok {
		delete(oid, allocator)
		return "", 0, 0, 0, 0, 0, false, false
	}
	ro, rok := json.object_get_object(obj, "result")
	if !rok {
		delete(oid, allocator)
		return "", 0, 0, 0, 0, 0, false, false
	}
	vo, vok := json.object_get_object(ro, "value")
	if !vok {
		delete(oid, allocator)
		return "", 0, 0, 0, 0, 0, false, false
	}
	conn, _ := json.object_get_bool(vo, "connected")
	if !conn {
		delete(oid, allocator)
		return "", 0, 0, 0, 0, 0, false, false
	}
	vis, _ := json.object_get_bool(vo, "visible")
	l, _ := json.object_get_number(vo, "left")
	t, _ := json.object_get_number(vo, "top")
	dl, _ := json.object_get_number(vo, "doc_left")
	dt, _ := json.object_get_number(vo, "doc_top")
	return oid, bid, l, t, dl, dt, vis, true
}

// 6-step Auto-Waiting Actionability Engine (supporting main frame, Shadow DOM, same-origin iframes,
// and Cross-Origin OOPIFs!):
//   1. attached & strict count == 1
//   2. visible (including ancestor opacity/collapse)
//   3. scrollIntoView (with sticky-header recenter on prior .Obscured!)
//   4. stable (2 consecutive rAF frames, 50ms fallback if hidden - Concept B6)
//   5. enabled / editable
//   6. hit-test via DOM.getNodeForLocation(doc_x, doc_y, includeUserAgentShadowDOM: true) (Concept B7)
// Caller MUST call `release_step_objects_on(s, tgt.owner_session_id)` after finishing with `Action_Target`.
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
	clear_session_error(s)
	alloc := allocator if allocator.procedure != nil else s.allocator
	eff := effective_timeout(s, timeout_ms)
	deadline := time.Tick{
		_nsec = time.tick_now()._nsec + i64(eff) * i64(time.Millisecond),
	}

	last_err := Driver_Error.Timeout
	force_center := false
	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 512 * 1024}) != nil {
		return {}, .Alloc_Failed
	}
	defer arena.destroy(&a)

	for {
		// Step 1: resolve locator (strict count == 1, including Cross-Origin OOPIFs!).
		resolved, rerr := resolve_locator_target(s, locator_str, alloc)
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

		is_oopif := resolved.owner_session_id != s.session_id
		is_cross_origin_subframe := is_oopif || resolved.context_id > 0
		iframe_oid := ""
		iframe_bid := i64(0)
		frame_left, frame_top, frame_doc_left, frame_doc_top: f64
		has_parent_offset := false
		if is_cross_origin_subframe {
			ioid, ibid, fl, ft, fdl, fdt, fvis, fok := resolve_oopif_parent_offset(
				s,
				resolved.frame_id,
				resolved.iframe_object_id,
				req.need_scroll,
				alloc,
			)
			if !fok || (req.need_visible && !fvis) {
				delete(ioid, alloc)
				release_step_objects_on(s, resolved.owner_session_id)
				resolved_target_object_destroy(&resolved)
				last_err = .Not_Visible if fok else .Element_Not_Found
				if time.tick_now()._nsec >= deadline._nsec {
					return {}, last_err
				}
				time.sleep(50 * time.Millisecond)
				continue
			}
			iframe_oid = ioid
			iframe_bid = ibid
			frame_left = fl
			frame_top = ft
			frame_doc_left = fdl
			frame_doc_top = fdt
			has_parent_offset = true
		}

		// Steps 2..5: visibility + scrollIntoView + 2-rAF stability + enabled/editable on `resolved.owner_session_id`.
		cw: cdp.JSON_Writer
		if cdp.jw_init(&cw, len(JS_CHECK_ACTIONABLE_FN) + 256, alloc) != .None {
			delete(iframe_oid, alloc)
			release_step_objects_on(s, resolved.owner_session_id)
			resolved_target_object_destroy(&resolved)
			return {}, .Alloc_Failed
		}
		cdp.jw_begin_object(&cw)
		cdp.jw_kv_string(&cw, "objectId", resolved.object_id)
		cdp.jw_kv_string(&cw, "functionDeclaration", JS_CHECK_ACTIONABLE_FN)
		cdp.jw_key(&cw, "arguments")
		cdp.jw_begin_array(&cw)
		cdp.jw_begin_object(&cw)
		cdp.jw_kv_bool(&cw, "value", req.need_scroll)
		cdp.jw_end_object(&cw)
		cdp.jw_begin_object(&cw)
		cdp.jw_kv_bool(&cw, "value", req.need_stable)
		cdp.jw_end_object(&cw)
		cdp.jw_begin_object(&cw)
		cdp.jw_kv_bool(&cw, "value", force_center)
		cdp.jw_end_object(&cw)
		cdp.jw_end_array(&cw)
		cdp.jw_kv_bool(&cw, "awaitPromise", true)
		cdp.jw_kv_bool(&cw, "returnByValue", true)
		cdp.jw_end_object(&cw)

		res, cerr := cdp.call(
			s.cdp,
			resolved.owner_session_id,
			"Runtime.callFunctionOn",
			cdp.jw_string(&cw),
			min(eff, 5000),
			alloc,
		)
		cdp.jw_destroy(&cw)

		if cerr != .None || !res.ok {
			retryable := is_transient_nav_race(res.remote_error_msg)
			cdp.call_result_destroy(&res)
			delete(iframe_oid, alloc)
			release_step_objects_on(s, resolved.owner_session_id)
			resolved_target_object_destroy(&resolved)
			last_err = .Not_Actionable if retryable else .CDP_Failed
			if time.tick_now()._nsec >= deadline._nsec {
				return {}, last_err
			}
			time.sleep(50 * time.Millisecond)
			continue
		}

		arena.reset(&a)
		obj, ok := cdp.parse_result_object(&a, res.raw_frame)
		val_obj: ^json.Object
		if ok {
			if ro, rok := json.object_get_object(obj, "result"); rok {
				if vo, vok := json.object_get_object(ro, "value"); vok {
					val_obj = vo
				}
			}
		}

		if val_obj == nil {
			cdp.call_result_destroy(&res)
			delete(iframe_oid, alloc)
			release_step_objects_on(s, resolved.owner_session_id)
			resolved_target_object_destroy(&resolved)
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
		special_val, _ := json.object_get_bool(val_obj, "special_value_input")
		needs_parent_offset, _ := json.object_get_bool(val_obj, "needs_parent_offset")
		local_cx, _ := json.object_get_number(val_obj, "x")
		local_cy, _ := json.object_get_number(val_obj, "y")
		local_doc_x, _ := json.object_get_number(val_obj, "doc_x")
		local_doc_y, _ := json.object_get_number(val_obj, "doc_y")
		local_left, _ := json.object_get_number(val_obj, "left")
		local_top, _ := json.object_get_number(val_obj, "top")
		local_doc_left, _ := json.object_get_number(val_obj, "doc_left")
		local_doc_top, _ := json.object_get_number(val_obj, "doc_top")
		width, _ := json.object_get_number(val_obj, "width")
		height, _ := json.object_get_number(val_obj, "height")
		checked, _ := json.object_get_bool(val_obj, "checked")
		cdp.call_result_destroy(&res)

		// Handles `@eN` refs inside same-process cross-origin frames where `needs_parent_offset == true`!
		if needs_parent_offset && !has_parent_offset && len(resolved.frame_id) > 0 {
			ioid, ibid, fl, ft, fdl, fdt, fvis, fok := resolve_oopif_parent_offset(
				s,
				resolved.frame_id,
				resolved.iframe_object_id,
				req.need_scroll,
				alloc,
			)
			if !fok || (req.need_visible && !fvis) {
				delete(ioid, alloc)
				delete(iframe_oid, alloc)
				release_step_objects_on(s, resolved.owner_session_id)
				resolved_target_object_destroy(&resolved)
				last_err = .Not_Visible if fok else .Element_Not_Found
				if time.tick_now()._nsec >= deadline._nsec {
					return {}, last_err
				}
				time.sleep(50 * time.Millisecond)
				continue
			}
			iframe_oid = ioid
			iframe_bid = ibid
			frame_left = fl
			frame_top = ft
			frame_doc_left = fdl
			frame_doc_top = fdt
			has_parent_offset = true
		}

		// Map cross-origin iframe-local coords to top-level viewport & top-level document coords!
		apply_offset := has_parent_offset && (is_oopif || needs_parent_offset)
		top_cx := (frame_left + local_cx) if apply_offset else local_cx
		top_cy := (frame_top + local_cy) if apply_offset else local_cy
		top_doc_x := (frame_doc_left + local_cx) if apply_offset else local_doc_x
		top_doc_y := (frame_doc_top + local_cy) if apply_offset else local_doc_y
		top_left := (frame_left + local_left) if apply_offset else local_left
		top_top := (frame_top + local_top) if apply_offset else local_top
		top_doc_left := (frame_doc_left + local_left) if apply_offset else local_doc_left
		top_doc_top := (frame_doc_top + local_top) if apply_offset else local_doc_top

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
			hit_ok := false
			if is_oopif {
				// 1. Verify parent page doesn't obscure the <iframe> at (top_doc_x, top_doc_y), AND
				// 2. Verify nothing inside the OOPIF obscures the element at (local_doc_x, local_doc_y)!
				parent_ok, _ := verify_hit_test(
					s,
					s.session_id,
					iframe_oid,
					iframe_bid,
					0,
					top_cx,
					top_cy,
					top_doc_x,
					top_doc_y,
					alloc,
				)
				if parent_ok {
					child_ok, _ := verify_hit_test(
						s,
						resolved.owner_session_id,
						resolved.object_id,
						resolved.backend_node_id,
						0,
						local_cx,
						local_cy,
						local_doc_x,
						local_doc_y,
						alloc,
					)
					hit_ok = child_ok
				}
			} else {
				hit_ok, _ = verify_hit_test(
					s,
					resolved.owner_session_id,
					resolved.object_id,
					resolved.backend_node_id,
					resolved.context_id,
					top_cx,
					top_cy,
					top_doc_x,
					top_doc_y,
					alloc,
				)
			}
			if !hit_ok {
				fail_err = .Obscured
				force_center = true // Recenter on next retry to clear sticky/fixed headers!
				msg := fmt.aprintf(
					"element %q obscured at viewport(%.1f, %.1f) doc(%.1f, %.1f)",
					locator_str,
					top_cx,
					top_cy,
					top_doc_x,
					top_doc_y,
					allocator = alloc,
				)
				set_session_error(s, msg)
				delete(msg, alloc)
			}
		}

		delete(iframe_oid, alloc)

		if fail_err == .None {
			out := Action_Target{
				object_id           = resolved.object_id,
				owner_session_id    = resolved.owner_session_id,
				frame_id            = resolved.frame_id,
				backend_node_id     = resolved.backend_node_id,
				x                   = top_cx,
				y                   = top_cy,
				doc_x               = top_doc_x,
				doc_y               = top_doc_y,
				left                = top_left,
				top                 = top_top,
				doc_left            = top_doc_left,
				doc_top             = top_doc_top,
				width               = width,
				height              = height,
				checked             = checked,
				enabled             = enabled,
				editable            = editable,
				special_value_input = special_val,
				allocator           = alloc,
			}
			resolved.object_id = ""
			resolved.owner_session_id = ""
			resolved.frame_id = ""
			resolved_target_object_destroy(&resolved)
			return out, .None
		}

		release_step_objects_on(s, resolved.owner_session_id)
		resolved_target_object_destroy(&resolved)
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
			if cerr == .Invalid_Locator || cerr == .Stale_Ref {
				return cerr
			}
			if cerr == .None && count >= 1 {
				return .None
			}
		case .Detached:
			cnt, cerr := locator_count(s, locator_str, s.allocator)
			count := cnt.count
			locator_count_result_destroy(&cnt)
			if cerr == .Invalid_Locator || cerr == .Stale_Ref {
				return cerr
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
			release_step_objects_on(s, tgt.owner_session_id)
			action_target_destroy(&tgt)
			if terr == .None {
				return .None
			}
			if terr == .Invalid_Locator || terr == .Ambiguous_Locator || terr == .Stale_Ref {
				return terr
			}
		case .Hidden:
			cnt, cerr := locator_count(s, locator_str, s.allocator)
			count := cnt.count
			disambig := cnt.disambiguation
			if cerr == .None && count > 1 {
				set_session_error(s, disambig)
				locator_count_result_destroy(&cnt)
				return .Ambiguous_Locator
			}
			locator_count_result_destroy(&cnt)
			if cerr == .Invalid_Locator || cerr == .Stale_Ref {
				return cerr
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
			release_step_objects_on(s, tgt.owner_session_id)
			action_target_destroy(&tgt)
			if terr == .Ambiguous_Locator || terr == .Invalid_Locator || terr == .Stale_Ref {
				return terr
			}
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
	resolved, rerr := resolve_locator_target(s, locator_str, alloc)
	if rerr != .None {
		return {}, rerr
	}
	defer {
		release_step_objects_on(s, resolved.owner_session_id)
		resolved_target_object_destroy(&resolved)
	}

	cw: cdp.JSON_Writer
	if cdp.jw_init(&cw, len(JS_READ_ELEMENT_STATE_FN) + 192, alloc) != .None {
		return {}, .Alloc_Failed
	}
	defer cdp.jw_destroy(&cw)
	cdp.jw_begin_object(&cw)
	cdp.jw_kv_string(&cw, "objectId", resolved.object_id)
	cdp.jw_kv_string(&cw, "functionDeclaration", JS_READ_ELEMENT_STATE_FN)
	cdp.jw_key(&cw, "arguments")
	cdp.jw_begin_array(&cw)
	cdp.jw_begin_object(&cw)
	cdp.jw_kv_string(&cw, "value", attr_name)
	cdp.jw_end_object(&cw)
	cdp.jw_end_array(&cw)
	cdp.jw_kv_bool(&cw, "returnByValue", true)
	cdp.jw_end_object(&cw)

	res, cerr := cdp.call(s.cdp, resolved.owner_session_id, "Runtime.callFunctionOn", cdp.jw_string(&cw), 5000, alloc)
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
