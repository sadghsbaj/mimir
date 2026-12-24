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

// Query `DOM.getNodeForLocation` at `(ix, iy)` and return the hit `backendNodeId`.
@(private = "file")
get_node_for_location_backend_id :: proc(
	s: ^Session,
	target_session_id: string,
	ix, iy: i64,
	include_ua_shadow: bool,
	allocator: mem.Allocator,
) -> (bid: i64, ok: bool, retryable: bool) {
	lw: cdp.JSON_Writer
	if cdp.jw_init(&lw, 128, allocator) != .None {
		return 0, false, false
	}
	defer cdp.jw_destroy(&lw)
	cdp.jw_begin_object(&lw)
	cdp.jw_kv_int(&lw, "x", ix)
	cdp.jw_kv_int(&lw, "y", iy)
	cdp.jw_kv_bool(&lw, "includeUserAgentShadowDOM", include_ua_shadow)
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
		return 0, false, is_transient_nav_race(loc_res.remote_error_msg)
	}

	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 256 * 1024}) != nil {
		return 0, false, false
	}
	defer arena.destroy(&a)

	loc_obj, lok := cdp.parse_result_object(&a, loc_res.raw_frame)
	if !lok {
		return 0, false, true
	}
	hit_bid, has_bid := json.object_get_int(loc_obj, "backendNodeId")
	if !has_bid || hit_bid == 0 {
		return 0, false, true
	}
	return hit_bid, true, false
}

// Resolve a `backendNodeId` into a RemoteObject `objectId` in `STEP_OBJECT_GROUP`.
// Caller owns the returned string and must free it with `allocator`.
@(private = "file")
resolve_backend_node_object_id :: proc(
	s: ^Session,
	target_session_id: string,
	backend_node_id: i64,
	context_id: i64,
	allocator: mem.Allocator,
) -> (oid: string, ok: bool, retryable: bool) {
	rw: cdp.JSON_Writer
	if cdp.jw_init(&rw, 128, allocator) != .None {
		return "", false, false
	}
	defer cdp.jw_destroy(&rw)
	cdp.jw_begin_object(&rw)
	cdp.jw_kv_int(&rw, "backendNodeId", backend_node_id)
	cdp.jw_kv_string(&rw, "objectGroup", STEP_OBJECT_GROUP)
	if context_id > 0 {
		cdp.jw_kv_int(&rw, "executionContextId", context_id)
	}
	cdp.jw_end_object(&rw)

	res_node, rerr := cdp.call(s.cdp, target_session_id, "DOM.resolveNode", cdp.jw_string(&rw), 3000, allocator)
	defer cdp.call_result_destroy(&res_node)
	if rerr != .None || !res_node.ok {
		return "", false, is_transient_nav_race(res_node.remote_error_msg)
	}

	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 256 * 1024}) != nil {
		return "", false, false
	}
	defer arena.destroy(&a)

	rn_obj, rn_ok := cdp.parse_result_object(&a, res_node.raw_frame)
	if !rn_ok {
		return "", false, true
	}
	obj_wrap, ow_ok := json.object_get_object(rn_obj, "object")
	if !ow_ok {
		return "", false, true
	}
	raw_oid, has_oid := json.object_get_string(obj_wrap, "objectId")
	if !has_oid || len(raw_oid) == 0 {
		return "", false, true
	}
	cloned, cerr := strings.clone(raw_oid, allocator)
	if cerr != .None {
		return "", false, false
	}
	return cloned, true, false
}

@(private = "file")
is_cross_world_call_error :: proc(msg: string) -> bool {
	return strings.contains(msg, "same JavaScript world") ||
		strings.contains(msg, "belong to the same")
}

// Run `JS_HIT_NODE_MATCHES_FN` comparing `target_oid` against `hit_oid`.
@(private = "file")
call_hit_node_matches :: proc(
	s: ^Session,
	target_session_id: string,
	target_oid: string,
	hit_oid: string,
	allocator: mem.Allocator,
) -> (matched: bool, call_ok: bool, cross_world: bool, retryable: bool) {
	cw: cdp.JSON_Writer
	if cdp.jw_init(&cw, 512, allocator) != .None {
		return false, false, false, false
	}
	defer cdp.jw_destroy(&cw)
	cdp.jw_begin_object(&cw)
	cdp.jw_kv_string(&cw, "objectId", target_oid)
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
		return false, false, is_cross_world_call_error(cmp_res.remote_error_msg), is_transient_nav_race(cmp_res.remote_error_msg)
	}

	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 256 * 1024}) != nil {
		return false, false, false, false
	}
	defer arena.destroy(&a)

	co, cok := cdp.parse_result_object(&a, cmp_res.raw_frame)
	if !cok {
		return false, false, false, false
	}
	ro, rok := json.object_get_object(co, "result")
	if !rok {
		return false, false, false, false
	}
	m, _ := json.object_get_bool(ro, "value")
	return m, true, false, false
}

// B-P0-2: Verify hit-test at document coordinates `(doc_x, doc_y)` on `target_session_id` using
// `DOM.getNodeForLocation({x, y, includeUserAgentShadowDOM: true})`.
// Handles scrolled pages, open/closed Shadow DOM (Concept B7), wrapping <label>,
// same-origin iframes (including UA Shadow DOM <input> internals and cross-world iframe children),
// cross-origin OOPIFs, and CSS ::before/::after pseudo-elements!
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
	allow_js_fallback: bool = true,
) -> (hit_ok: bool, retryable: bool) {
	ensure_child_dom_enabled(s, target_session_id)
	ix := i64(math.round(doc_x))
	iy := i64(math.round(doc_y))
	if ix < 0 {
		ix = 0
	}
	if iy < 0 {
		iy = 0
	}

	hit_backend_id, has_bid, loc_retry := get_node_for_location_backend_id(
		s,
		target_session_id,
		ix,
		iy,
		true,
		allocator,
	)
	if !has_bid {
		return false, loc_retry
	}

	// Fast-path exact backendNodeId match (works seamlessly across shadow roots & iframes!).
	if target_backend_id > 0 && hit_backend_id == target_backend_id {
		return true, false
	}

	// Fast-path for UA Shadow DOM internals (e.g. <input>/<textarea> inside same-origin iframes):
	// querying without includeUserAgentShadowDOM resolves internal UA nodes directly to their host
	// while still strictly returning any real occluding overlay/modal/sibling!
	if target_backend_id > 0 {
		if non_ua_bid, non_ua_ok, _ := get_node_for_location_backend_id(
			s,
			target_session_id,
			ix,
			iy,
			false,
			allocator,
		); non_ua_ok && non_ua_bid == target_backend_id {
			return true, false
		}
	}

	// Resolve hit backendNodeId in STEP_OBJECT_GROUP (cleaned up by release_step_objects_on).
	hit_oid, has_hit_oid, res_retry := resolve_backend_node_object_id(
		s,
		target_session_id,
		hit_backend_id,
		context_id,
		allocator,
	)
	defer delete(hit_oid, allocator)
	if !has_hit_oid {
		if allow_js_fallback && verify_hit_test_js_element_from_point(s, target_session_id, target_object_id, viewport_x, viewport_y, allocator) {
			return true, false
		}
		return false, res_retry
	}

	// Call JS_HIT_NODE_MATCHES_FN on `target_object_id` passing `hit_oid`.
	matched, call_ok, cross_world, cmp_retry := call_hit_node_matches(
		s,
		target_session_id,
		target_object_id,
		hit_oid,
		allocator,
	)
	if call_ok && matched {
		return true, false
	}

	// Resolve `target_backend_id` lazily when not provided (e.g. non-@e CSS/role locators)
	// so UA Shadow DOM host matching and same-origin iframe world re-resolution work cleanly!
	t_bid := target_backend_id
	if t_bid == 0 {
		t_bid = describe_object_backend_id(s, target_session_id, target_object_id, allocator)
	}
	if t_bid > 0 {
		if t_bid == hit_backend_id {
			return true, false
		}
		// UA Shadow DOM check (e.g. <input> -> <div id="editing-view-port"> inside main frame or
		// same-origin iframe): `includeUserAgentShadowDOM: false` returns the host `<input>` iff
		// unobstructed; any real overlay/modal returns the overlay's backendNodeId instead!
		if non_ua_bid, non_ua_ok, _ := get_node_for_location_backend_id(
			s,
			target_session_id,
			ix,
			iy,
			false,
			allocator,
		); non_ua_ok && non_ua_bid == t_bid {
			return true, false
		}
	}

	// For CSS-pierced same-origin iframe elements (`context_id == 0`), `target_object_id` belongs
	// to the main-frame JS world while `DOM.resolveNode(hit_backend_id)` resolves into the iframe's
	// own JS world -> `Runtime.callFunctionOn` fails with a cross-world error. Re-resolve `t_bid`
	// into the target's own document world so same-document children (`<button><span>`) match,
	// while cross-document obscurers (main-frame overlay over iframe) still remain cross-world and fail!
	if !call_ok && cross_world && t_bid > 0 {
		own_target_oid, own_ok, _ := resolve_backend_node_object_id(
			s,
			target_session_id,
			t_bid,
			context_id,
			allocator,
		)
		defer delete(own_target_oid, allocator)
		if own_ok {
			m2, ok2, _, _ := call_hit_node_matches(
				s,
				target_session_id,
				own_target_oid,
				hit_oid,
				allocator,
			)
			if ok2 && m2 {
				return true, false
			}
			if ok2 {
				if allow_js_fallback && describe_backend_node_is_pseudo(s, target_session_id, hit_backend_id, allocator) {
					return verify_hit_test_js_element_from_point(s, target_session_id, target_object_id, viewport_x, viewport_y, allocator), false
				}
				return false, false
			}
		}
	}

	if allow_js_fallback && describe_backend_node_is_pseudo(s, target_session_id, hit_backend_id, allocator) {
		return verify_hit_test_js_element_from_point(s, target_session_id, target_object_id, viewport_x, viewport_y, allocator), false
	}
	if !call_ok {
		return false, cmp_retry
	}
	return false, false
}

// Compute a single <iframe> hop's content-box offset inside `parent_session_id`.
@(private = "file")
resolve_single_iframe_hop_offset :: proc(
	s: ^Session,
	parent_session_id: string,
	frame_id: string,
	existing_iframe_oid: string,
	need_scroll: bool,
	local_cx, local_cy: f64,
	force_center: bool,
	allocator: mem.Allocator,
) -> (
	iframe_oid: string,
	iframe_bid: i64,
	left, top, doc_left, doc_top: f64,
	visible: bool,
	ok: bool,
) {
	ensure_child_dom_enabled(s, parent_session_id)
	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 256 * 1024}) != nil {
		return "", 0, 0, 0, 0, 0, false, false
	}
	defer arena.destroy(&a)

	oid := ""
	bid := i64(0)
	if len(existing_iframe_oid) > 0 {
		oid, _ = strings.clone(existing_iframe_oid, allocator)
		bid = describe_object_backend_id(s, parent_session_id, oid, allocator)
	} else if len(frame_id) > 0 {
		fw: cdp.JSON_Writer
		if cdp.jw_init(&fw, 96, allocator) != .None {
			return "", 0, 0, 0, 0, 0, false, false
		}
		cdp.jw_begin_object(&fw)
		cdp.jw_kv_string(&fw, "frameId", frame_id)
		cdp.jw_end_object(&fw)
		fres, ferr := cdp.call(s.cdp, parent_session_id, "DOM.getFrameOwner", cdp.jw_string(&fw), 3000, allocator)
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
		rres, rerr := cdp.call(s.cdp, parent_session_id, "DOM.resolveNode", cdp.jw_string(&rw), 3000, allocator)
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
	if cdp.jw_init(&cw, len(JS_GET_IFRAME_CONTENT_OFFSET_FN) + 256, allocator) != .None {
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
	cdp.jw_begin_object(&cw)
	cdp.jw_kv_float(&cw, "value", local_cx)
	cdp.jw_end_object(&cw)
	cdp.jw_begin_object(&cw)
	cdp.jw_kv_float(&cw, "value", local_cy)
	cdp.jw_end_object(&cw)
	cdp.jw_begin_object(&cw)
	cdp.jw_kv_bool(&cw, "value", force_center)
	cdp.jw_end_object(&cw)
	cdp.jw_end_array(&cw)
	cdp.jw_kv_bool(&cw, "returnByValue", true)
	cdp.jw_end_object(&cw)

	cres, cerr := cdp.call(s.cdp, parent_session_id, "Runtime.callFunctionOn", cdp.jw_string(&cw), 3000, allocator)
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

@(private = "file")
OOPIF_Hop :: struct {
	parent_sid:   string,
	frame_id:     string,
	existing_oid: string,
}

// P0-3 & P1-5: Walk the `parent_session_id` chain from `owner_session_id` up to `s.session_id`
// (supporting single-level cross-origin frames AND nested OOPIFs `main -> OOPIF A -> OOPIF B`!),
// scrolling any parent whose `(frame_left + cur_x, frame_top + cur_y)` is off-viewport (or when
// `force_center` is set), and returning accumulated top-viewport & top-document offsets + top <iframe> handle!
@(private = "file")
resolve_oopif_parent_offset :: proc(
	s: ^Session,
	owner_session_id: string,
	frame_id: string,
	existing_iframe_oid: string,
	need_scroll: bool,
	local_cx, local_cy: f64,
	force_center: bool,
	allocator: mem.Allocator,
) -> (
	iframe_oid: string,
	iframe_bid: i64,
	left, top, doc_left, doc_top: f64,
	visible: bool,
	ok: bool,
) {
	hops, herr := make([dynamic]OOPIF_Hop, 0, 4, allocator)
	if herr != .None {
		return "", 0, 0, 0, 0, 0, false, false
	}
	defer {
		for h in hops {
			delete(h.parent_sid, allocator)
			delete(h.frame_id, allocator)
			delete(h.existing_oid, allocator)
		}
		delete(hops)
	}

	if owner_session_id == s.session_id || len(owner_session_id) == 0 {
		// Same-process cross-origin frame: single hop directly in `s.session_id`.
		ps_c, _ := strings.clone(s.session_id, allocator)
		fid_c, _ := strings.clone(frame_id, allocator)
		eoid_c, _ := strings.clone(existing_iframe_oid, allocator)
		_, _ = append(&hops, OOPIF_Hop{parent_sid = ps_c, frame_id = fid_c, existing_oid = eoid_c})
	} else {
		// Walk child OOPIF chain upward to `s.session_id` (handles arbitrarily nested OOPIFs!).
		cur_sid, _ := strings.clone(owner_session_id, allocator)
		defer delete(cur_sid, allocator)
		for depth := 0; depth < 16 && cur_sid != s.session_id; depth += 1 {
			cf, found := cdp.child_frame_lookup(s.cdp, cur_sid, allocator)
			if !found {
				// Fallback to single hop in `s.session_id` with `frame_id`.
				if len(hops) == 0 && (len(frame_id) > 0 || len(existing_iframe_oid) > 0) {
					ps_c, _ := strings.clone(s.session_id, allocator)
					fid_c, _ := strings.clone(frame_id, allocator)
					eoid_c, _ := strings.clone(existing_iframe_oid, allocator)
					_, _ = append(&hops, OOPIF_Hop{parent_sid = ps_c, frame_id = fid_c, existing_oid = eoid_c})
				}
				break
			}
			hop_eoid := ""
			if cf.parent_session_id == s.session_id && len(existing_iframe_oid) > 0 {
				hop_eoid, _ = strings.clone(existing_iframe_oid, allocator)
			}
			ps_c, _ := strings.clone(cf.parent_session_id, allocator)
			fid_c, _ := strings.clone(cf.target_id, allocator)
			_, _ = append(&hops, OOPIF_Hop{parent_sid = ps_c, frame_id = fid_c, existing_oid = hop_eoid})

			next_sid, _ := strings.clone(cf.parent_session_id, allocator)
			cdp.child_frame_session_destroy(&cf, allocator)
			delete(cur_sid, allocator)
			cur_sid = next_sid
		}
	}

	if len(hops) == 0 {
		return "", 0, 0, 0, 0, 0, false, false
	}

	acc_left: f64 = 0
	acc_top: f64 = 0
	cur_x := local_cx
	cur_y := local_cy
	top_scroll_x: f64 = 0
	top_scroll_y: f64 = 0
	top_oid := ""
	top_bid := i64(0)

	for h, idx in hops {
		h_oid, h_bid, h_l, h_t, h_dl, h_dt, h_vis, h_ok := resolve_single_iframe_hop_offset(
			s,
			h.parent_sid,
			h.frame_id,
			h.existing_oid,
			need_scroll,
			cur_x,
			cur_y,
			force_center,
			allocator,
		)
		if !h_ok {
			delete(h_oid, allocator)
			delete(top_oid, allocator)
			return "", 0, 0, 0, 0, 0, false, false
		}
		if !h_vis {
			delete(h_oid, allocator)
			delete(top_oid, allocator)
			return "", 0, 0, 0, 0, 0, false, true
		}

		acc_left += h_l
		acc_top += h_t
		cur_x += h_l
		cur_y += h_t

		if idx == len(hops) - 1 {
			delete(top_oid, allocator)
			top_oid = h_oid
			top_bid = h_bid
			top_scroll_x = h_dl - h_l
			top_scroll_y = h_dt - h_t
		} else {
			if h.parent_sid != s.session_id {
				release_step_objects_on(s, h.parent_sid)
			}
			delete(h_oid, allocator)
		}
	}

	return top_oid, top_bid, acc_left, acc_top, acc_left + top_scroll_x, acc_top + top_scroll_y, true, true
}

@(private = "file")
set_actionability_timeout_error :: proc(
	s: ^Session,
	err: Driver_Error,
	locator_str: string,
	timeout_ms: int,
	was_unstable: bool,
	allocator: mem.Allocator,
) {
	msg := ""
	#partial switch err {
	case .Element_Not_Found:
		msg = fmt.aprintf("element not found: selector=%q (timeout=%dms)", locator_str, timeout_ms, allocator = allocator)
	case .Not_Enabled:
		msg = fmt.aprintf("element %q is disabled (timeout=%dms)", locator_str, timeout_ms, allocator = allocator)
	case .Not_Visible:
		msg = fmt.aprintf("element %q is not visible (timeout=%dms)", locator_str, timeout_ms, allocator = allocator)
	case .Not_Editable:
		msg = fmt.aprintf("element %q is not editable (timeout=%dms)", locator_str, timeout_ms, allocator = allocator)
	case .Not_Actionable:
		if was_unstable {
			msg = fmt.aprintf("element %q is not stable (timeout=%dms)", locator_str, timeout_ms, allocator = allocator)
		} else {
			msg = fmt.aprintf("element %q is not actionable (timeout=%dms)", locator_str, timeout_ms, allocator = allocator)
		}
	case .Timeout:
		if len(s.last_error_detail) == 0 {
			msg = fmt.aprintf("timed out waiting for element %q (timeout=%dms)", locator_str, timeout_ms, allocator = allocator)
		}
	}
	if len(msg) > 0 {
		set_session_error(s, msg)
		delete(msg, allocator)
	}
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
	last_was_unstable := false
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
			last_was_unstable = false
			if time.tick_now()._nsec >= deadline._nsec {
				set_actionability_timeout_error(s, last_err, locator_str, eff, last_was_unstable, alloc)
				return {}, last_err
			}
			time.sleep(50 * time.Millisecond)
			continue
		}

		is_oopif := resolved.owner_session_id != s.session_id
		is_cross_origin_subframe := is_oopif || resolved.context_id > 0

		// P0-3: Run `JS_CHECK_ACTIONABLE_FN` FIRST so any inner-iframe scrolling settles before
		// computing/scrolling the parent <iframe> offset for `(local_cx, local_cy)`!
		cw: cdp.JSON_Writer
		if cdp.jw_init(&cw, len(JS_CHECK_ACTIONABLE_FN) + 256, alloc) != .None {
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
			release_step_objects_on(s, resolved.owner_session_id)
			resolved_target_object_destroy(&resolved)
			last_err = .Not_Actionable if retryable else .CDP_Failed
			last_was_unstable = false
			if time.tick_now()._nsec >= deadline._nsec {
				set_actionability_timeout_error(s, last_err, locator_str, eff, last_was_unstable, alloc)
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
			release_step_objects_on(s, resolved.owner_session_id)
			resolved_target_object_destroy(&resolved)
			last_err = .Not_Actionable
			last_was_unstable = false
			if time.tick_now()._nsec >= deadline._nsec {
				set_actionability_timeout_error(s, last_err, locator_str, eff, last_was_unstable, alloc)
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

		// P0-3: Now resolve (and scroll if needed) the parent <iframe> chain using post-scroll
		// child coordinates `(local_cx, local_cy)` and `force_center`!
		iframe_oid := ""
		iframe_bid := i64(0)
		frame_left, frame_top, frame_doc_left, frame_doc_top: f64
		has_parent_offset := false
		need_parent_chain := is_cross_origin_subframe || (needs_parent_offset && len(resolved.frame_id) > 0)
		if need_parent_chain && connected && (!req.need_visible || visible) {
			ioid, ibid, fl, ft, fdl, fdt, fvis, fok := resolve_oopif_parent_offset(
				s,
				resolved.owner_session_id,
				resolved.frame_id,
				resolved.iframe_object_id,
				req.need_scroll,
				local_cx,
				local_cy,
				force_center,
				alloc,
			)
			if !fok || (req.need_visible && !fvis) {
				delete(ioid, alloc)
				release_step_objects_on(s, resolved.owner_session_id)
				resolved_target_object_destroy(&resolved)
				last_err = .Not_Visible if fok else .Element_Not_Found
				last_was_unstable = false
				if time.tick_now()._nsec >= deadline._nsec {
					set_actionability_timeout_error(s, last_err, locator_str, eff, last_was_unstable, alloc)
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
		was_unstable := false
		if !connected {
			fail_err = .Element_Not_Found
		} else if req.need_visible && !visible {
			fail_err = .Not_Visible
		} else if req.need_stable && !stable {
			fail_err = .Not_Actionable
			was_unstable = true
		} else if req.need_enabled && !enabled {
			fail_err = .Not_Enabled
		} else if req.need_editable && !editable {
			fail_err = .Not_Editable
		}

		if fail_err == .None && req.need_hit_test {
			hit_ok := false
			if apply_offset {
				// P0-3: ALWAYS run 2-stage hit-test for BOTH true OOPIFs AND same-process cross-origin frames!
				// Stage 1: Verify parent page does NOT obscure the <iframe> at `(top_cx, top_cy)` / `(top_doc_x, top_doc_y)`.
				parent_ok := false
				if is_oopif {
					parent_ok, _ = verify_hit_test(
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
				} else {
					// Same-process cross-origin frame: check top-document elementFromPoint against `iframe_oid`
					// first (catches ALL parent overlays, modals, sticky headers); only fall back to
					// strict CDP `DOM.getNodeForLocation` (allow_js_fallback=false) for closed-shadow iframes!
					parent_ok = verify_hit_test_js_element_from_point(s, s.session_id, iframe_oid, top_cx, top_cy, alloc)
					if !parent_ok {
						parent_ok, _ = verify_hit_test(
							s,
							resolved.owner_session_id,
							resolved.object_id,
							resolved.backend_node_id,
							resolved.context_id,
							local_cx,
							local_cy,
							top_doc_x,
							top_doc_y,
							alloc,
							allow_js_fallback = false,
						)
					}
				}
				// Stage 2: ONLY if Stage 1 passed, verify child element is unobstructed (passing iframe-local coords for JS fallback!).
				if parent_ok {
					if is_oopif {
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
					} else {
						child_ok, _ := verify_hit_test(
							s,
							resolved.owner_session_id,
							resolved.object_id,
							resolved.backend_node_id,
							resolved.context_id,
							local_cx,
							local_cy,
							top_doc_x,
							top_doc_y,
							alloc,
						)
						hit_ok = child_ok
					}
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
		last_was_unstable = was_unstable
		if time.tick_now()._nsec >= deadline._nsec {
			set_actionability_timeout_error(s, last_err, locator_str, eff, last_was_unstable, alloc)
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
	clear_session_error(s)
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
				clear_session_error(s)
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
				clear_session_error(s)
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
				clear_session_error(s)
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
				clear_session_error(s)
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
				clear_session_error(s)
				return .None
			}
		}

		if time.tick_now()._nsec >= deadline._nsec {
			state_name := "visible"
			switch state {
			case .Visible:
				state_name = "visible"
			case .Attached:
				state_name = "attached"
			case .Hidden:
				state_name = "hidden"
			case .Detached:
				state_name = "detached"
			}
			msg := fmt.aprintf("timed out waiting for selector %q to be %s (timeout=%dms)", locator_str, state_name, eff, allocator = s.allocator)
			set_session_error(s, msg)
			delete(msg, s.allocator)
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

	// P2: Verify parent <iframe> visibility when reading element state inside cross-origin iframes!
	if visible && (resolved.owner_session_id != s.session_id || resolved.context_id > 0 || len(resolved.frame_id) > 0) {
		poid, _, _, _, _, _, fvis, fok := resolve_oopif_parent_offset(
			s,
			resolved.owner_session_id,
			resolved.frame_id,
			resolved.iframe_object_id,
			false,
			0,
			0,
			false,
			alloc,
		)
		delete(poid, alloc)
		if !fok || !fvis {
			visible = false
		}
	}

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
