#+vet explicit-allocators
package browser_driver

import "core:fmt"
import "core:mem"
import "core:strconv"
import "core:strings"
import "mimir:arena"
import json "../../json"
import cdp "mimir_browser:cdp"

Locator_Seg_Kind :: enum u8 {
	CSS = 0,
	Role,
	Text,
	Label,
	Placeholder,
	Test_Id,
	Frame,
	Nth,
	First,
	Last,
}

Locator_Segment :: struct {
	kind:          Locator_Seg_Kind,
	value:         string, // CSS selector, text, label, placeholder, testid
	role:          string,
	name:          string,
	nth:           int,
	level:         int,
	exact:         bool,
	name_contains: bool,
	has_name:      bool,
	has_checked:   bool,
	checked:       bool,
	has_disabled:  bool,
	disabled:      bool,
	has_level:     bool,
	has_pressed:   bool,
	pressed:       bool,
}

Locator :: struct {
	raw:       string,
	ref_id:    string, // Non-empty for `@eN`
	is_ref:    bool,
	segments:  []Locator_Segment,
	allocator: mem.Allocator,
}

locator_destroy :: proc(loc: ^Locator) {
	if loc == nil || loc.allocator.procedure == nil {
		return
	}
	a := loc.allocator
	delete(loc.raw, a)
	delete(loc.ref_id, a)
	for seg in loc.segments {
		delete(seg.value, a)
		delete(seg.role, a)
		delete(seg.name, a)
	}
	delete(loc.segments, a)
	loc^ = {}
}

@(private = "file")
unquote_string :: proc(raw: string, allocator: mem.Allocator) -> (string, bool) {
	s := strings.trim_space(raw)
	if len(s) >= 2 && ((s[0] == '"' && s[len(s) - 1] == '"') || (s[0] == '\'' && s[len(s) - 1] == '\'')) {
		quote := s[0]
		inner := s[1:len(s) - 1]
		b := strings.builder_make(0, len(inner), allocator)
		defer strings.builder_destroy(&b)
		i := 0
		for i < len(inner) {
			if inner[i] == '\\' && i + 1 < len(inner) {
				nxt := inner[i + 1]
				switch nxt {
				case 'n':
					strings.write_byte(&b, '\n')
				case 't':
					strings.write_byte(&b, '\t')
				case 'r':
					strings.write_byte(&b, '\r')
				case '\\', '"', '\'':
					strings.write_byte(&b, nxt)
				case:
					strings.write_byte(&b, nxt)
				}
				i += 2
			} else if inner[i] == quote {
				return "", false
			} else {
				strings.write_byte(&b, inner[i])
				i += 1
			}
		}
		cloned, err := strings.clone(strings.to_string(b), allocator)
		return cloned, err == .None
	}
	cloned, err := strings.clone(s, allocator)
	return cloned, err == .None
}

// B-P1-1: Only enter quote mode immediately after `=`/`==`/`~=` or inside `[...]`,
// so unquoted apostrophes/quotes like `text=Don't save` or `label=User's Email` parse cleanly!
@(private = "file")
split_chain_segments :: proc(raw: string, allocator: mem.Allocator) -> ([]string, bool) {
	out, merr := make([dynamic]string, 0, 4, allocator)
	if merr != .None {
		return nil, false
	}

	in_quote: u8 = 0
	bracket_depth := 0
	start := 0
	i := 0
	for i < len(raw) {
		ch := raw[i]
		if in_quote != 0 {
			if ch == '\\' && i + 1 < len(raw) {
				i += 2
				continue
			}
			if ch == in_quote {
				in_quote = 0
			}
			i += 1
			continue
		}
		if ch == '"' || ch == '\'' {
			// Enter quote mode if inside `[...]` OR immediately following `=` (ignoring whitespace).
			can_quote := bracket_depth > 0
			if !can_quote {
				k := i - 1
				for k >= start && (raw[k] == ' ' || raw[k] == '\t') {
					k -= 1
				}
				if k >= start && raw[k] == '=' {
					can_quote = true
				}
			}
			if can_quote {
				in_quote = ch
			}
			i += 1
			continue
		}
		if ch == '[' {
			bracket_depth += 1
			i += 1
			continue
		}
		if ch == ']' && bracket_depth > 0 {
			bracket_depth -= 1
			i += 1
			continue
		}
		if bracket_depth == 0 && ch == '>' && i + 1 < len(raw) && raw[i + 1] == '>' {
			part := strings.trim_space(raw[start:i])
			if len(part) == 0 {
				delete(out)
				return nil, false
			}
			_, _ = append(&out, part)
			i += 2
			start = i
			continue
		}
		i += 1
	}

	if in_quote != 0 || bracket_depth != 0 {
		delete(out)
		return nil, false
	}
	tail := strings.trim_space(raw[start:])
	if len(tail) == 0 {
		delete(out)
		return nil, false
	}
	_, _ = append(&out, tail)
	return out[:], true
}

@(private = "file")
parse_role_attrs :: proc(seg: ^Locator_Segment, attrs: string, allocator: mem.Allocator) -> bool {
	i := 0
	for i < len(attrs) {
		for i < len(attrs) && (attrs[i] == ' ' || attrs[i] == '\t' || attrs[i] == ',') {
			i += 1
		}
		if i >= len(attrs) {
			break
		}
		kstart := i
		for i < len(attrs) && attrs[i] != '=' && attrs[i] != '~' && attrs[i] != ' ' && attrs[i] != ',' {
			i += 1
		}
		key := strings.trim_space(attrs[kstart:i])
		if len(key) == 0 {
			return false
		}
		for i < len(attrs) && (attrs[i] == ' ' || attrs[i] == '\t') {
			i += 1
		}
		is_contains := false
		if i + 1 < len(attrs) && attrs[i] == '~' && attrs[i + 1] == '=' {
			is_contains = true
			i += 2
		} else if i < len(attrs) && attrs[i] == '=' {
			i += 1
		} else {
			switch key {
			case "exact":
				seg.exact = true
			case "checked":
				seg.has_checked = true
				seg.checked = true
			case "disabled":
				seg.has_disabled = true
				seg.disabled = true
			case "pressed":
				seg.has_pressed = true
				seg.pressed = true
			case:
				return false
			}
			continue
		}

		for i < len(attrs) && (attrs[i] == ' ' || attrs[i] == '\t') {
			i += 1
		}
		vstart := i
		if i < len(attrs) && (attrs[i] == '"' || attrs[i] == '\'') {
			q := attrs[i]
			i += 1
			for i < len(attrs) {
				if attrs[i] == '\\' && i + 1 < len(attrs) {
					i += 2
					continue
				}
				if attrs[i] == q {
					i += 1
					break
				}
				i += 1
			}
		} else {
			for i < len(attrs) && attrs[i] != ',' && attrs[i] != ' ' && attrs[i] != '\t' {
				i += 1
			}
		}
		raw_val := strings.trim_space(attrs[vstart:i])
		if len(raw_val) == 0 {
			return false
		}

		switch key {
		case "name":
			uval, ok := unquote_string(raw_val, allocator)
			if !ok {
				return false
			}
			delete(seg.name, allocator)
			seg.name = uval
			seg.has_name = true
			seg.name_contains = is_contains
		case "exact":
			if raw_val == "true" {
				seg.exact = true
			} else if raw_val == "false" {
				seg.exact = false
			} else {
				return false
			}
		case "checked":
			if raw_val == "true" {
				seg.has_checked = true
				seg.checked = true
			} else if raw_val == "false" {
				seg.has_checked = true
				seg.checked = false
			} else {
				return false
			}
		case "disabled":
			if raw_val == "true" {
				seg.has_disabled = true
				seg.disabled = true
			} else if raw_val == "false" {
				seg.has_disabled = true
				seg.disabled = false
			} else {
				return false
			}
		case "pressed":
			if raw_val == "true" {
				seg.has_pressed = true
				seg.pressed = true
			} else if raw_val == "false" {
				seg.has_pressed = true
				seg.pressed = false
			} else {
				return false
			}
		case "level":
			lv, ok := strconv.parse_int(raw_val)
			if !ok || lv < 1 || lv > 6 {
				return false
			}
			seg.has_level = true
			seg.level = lv
		case:
			return false
		}
	}
	return true
}

@(private = "file")
parse_single_segment :: proc(part: string, allocator: mem.Allocator) -> (Locator_Segment, bool) {
	if part == "first" {
		return Locator_Segment{kind = .First}, true
	}
	if part == "last" {
		return Locator_Segment{kind = .Last}, true
	}
	if strings.has_prefix(part, "nth=") {
		n, ok := strconv.parse_int(part[4:])
		if !ok {
			return {}, false
		}
		return Locator_Segment{kind = .Nth, nth = n}, true
	}
	if strings.has_prefix(part, "role=") {
		rest := strings.trim_space(part[5:])
		if len(rest) == 0 {
			return {}, false
		}
		seg := Locator_Segment{kind = .Role}
		if br := strings.index_byte(rest, '['); br >= 0 {
			if rest[len(rest) - 1] != ']' {
				return {}, false
			}
			role_name := strings.to_lower(strings.trim_space(rest[:br]), allocator)
			if len(role_name) == 0 {
				delete(role_name, allocator)
				return {}, false
			}
			seg.role = role_name
			if !parse_role_attrs(&seg, rest[br + 1:len(rest) - 1], allocator) {
				delete(seg.role, allocator)
				delete(seg.name, allocator)
				return {}, false
			}
		} else {
			role_name := strings.to_lower(strings.trim_space(rest), allocator)
			if len(role_name) == 0 {
				delete(role_name, allocator)
				return {}, false
			}
			seg.role = role_name
		}
		return seg, true
	}
	if strings.has_prefix(part, "text==") {
		v, ok := unquote_string(part[6:], allocator)
		if !ok || len(v) == 0 {
			delete(v, allocator)
			return {}, false
		}
		return Locator_Segment{kind = .Text, value = v, exact = true}, true
	}
	if strings.has_prefix(part, "text=") {
		v, ok := unquote_string(part[5:], allocator)
		if !ok || len(v) == 0 {
			delete(v, allocator)
			return {}, false
		}
		return Locator_Segment{kind = .Text, value = v, exact = false}, true
	}
	if strings.has_prefix(part, "label==") {
		v, ok := unquote_string(part[7:], allocator)
		if !ok || len(v) == 0 {
			delete(v, allocator)
			return {}, false
		}
		return Locator_Segment{kind = .Label, value = v, exact = true}, true
	}
	if strings.has_prefix(part, "label=") {
		v, ok := unquote_string(part[6:], allocator)
		if !ok || len(v) == 0 {
			delete(v, allocator)
			return {}, false
		}
		return Locator_Segment{kind = .Label, value = v, exact = false}, true
	}
	if strings.has_prefix(part, "placeholder==") {
		v, ok := unquote_string(part[13:], allocator)
		if !ok || len(v) == 0 {
			delete(v, allocator)
			return {}, false
		}
		return Locator_Segment{kind = .Placeholder, value = v, exact = true}, true
	}
	if strings.has_prefix(part, "placeholder=") {
		v, ok := unquote_string(part[12:], allocator)
		if !ok || len(v) == 0 {
			delete(v, allocator)
			return {}, false
		}
		return Locator_Segment{kind = .Placeholder, value = v, exact = false}, true
	}
	if strings.has_prefix(part, "testid=") {
		v, ok := unquote_string(part[7:], allocator)
		if !ok || len(v) == 0 {
			delete(v, allocator)
			return {}, false
		}
		return Locator_Segment{kind = .Test_Id, value = v}, true
	}
	if strings.has_prefix(part, "frame=") {
		v, ok := unquote_string(part[6:], allocator)
		if !ok || len(v) == 0 {
			delete(v, allocator)
			return {}, false
		}
		return Locator_Segment{kind = .Frame, value = v}, true
	}
	if strings.has_prefix(part, "css=") {
		v, ok := unquote_string(part[4:], allocator)
		if !ok || len(v) == 0 {
			delete(v, allocator)
			return {}, false
		}
		return Locator_Segment{kind = .CSS, value = v}, true
	}
	v, err := strings.clone(part, allocator)
	if err != .None {
		return {}, false
	}
	return Locator_Segment{kind = .CSS, value = v}, true
}

@(require_results)
parse_locator :: proc(raw: string, allocator: mem.Allocator) -> (Locator, Driver_Error) {
	trimmed := strings.trim_space(raw)
	if len(trimmed) == 0 {
		return {}, .Invalid_Locator
	}
	raw_copy, rerr := strings.clone(trimmed, allocator)
	if rerr != .None {
		return {}, .Alloc_Failed
	}

	if strings.has_prefix(trimmed, "@e") {
		num_part := trimmed[2:]
		n, ok := strconv.parse_int(num_part)
		if !ok || n <= 0 {
			delete(raw_copy, allocator)
			return {}, .Invalid_Locator
		}
		ref_copy, _ := strings.clone(trimmed, allocator)
		return Locator{
			raw       = raw_copy,
			ref_id    = ref_copy,
			is_ref    = true,
			allocator = allocator,
		}, .None
	}

	parts, split_ok := split_chain_segments(trimmed, allocator)
	if !split_ok {
		delete(raw_copy, allocator)
		return {}, .Invalid_Locator
	}
	defer delete(parts, allocator)

	segs, serr := make([]Locator_Segment, len(parts), allocator)
	if serr != .None {
		delete(raw_copy, allocator)
		return {}, .Alloc_Failed
	}
	for p, i in parts {
		seg, ok := parse_single_segment(p, allocator)
		if !ok {
			for j in 0 ..< i {
				delete(segs[j].value, allocator)
				delete(segs[j].role, allocator)
				delete(segs[j].name, allocator)
			}
			delete(segs, allocator)
			delete(raw_copy, allocator)
			return {}, .Invalid_Locator
		}
		segs[i] = seg
	}

	return Locator{
		raw       = raw_copy,
		segments  = segs,
		allocator = allocator,
	}, .None
}

// Serialize parsed locator segments as pure JSON data (zero JS injection).
locator_to_json :: proc(loc: ^Locator, w: ^cdp.JSON_Writer, testid_attr: string = "") {
	locator_segments_to_json(loc.segments, w, testid_attr)
}

@(private)
locator_segments_to_json :: proc(segments: []Locator_Segment, w: ^cdp.JSON_Writer, testid_attr: string = "") {
	cdp.jw_begin_object(w)
	if len(testid_attr) > 0 {
		cdp.jw_kv_string(w, "testid_attr", testid_attr)
	}
	cdp.jw_key(w, "segments")
	cdp.jw_begin_array(w)
	for seg in segments {
		cdp.jw_begin_object(w)
		switch seg.kind {
		case .CSS:
			cdp.jw_kv_string(w, "kind", "css")
			cdp.jw_kv_string(w, "value", seg.value)
		case .Role:
			cdp.jw_kv_string(w, "kind", "role")
			cdp.jw_kv_string(w, "role", seg.role)
			cdp.jw_kv_bool(w, "exact", seg.exact)
			if seg.has_name {
				cdp.jw_kv_bool(w, "has_name", true)
				cdp.jw_kv_string(w, "name", seg.name)
				cdp.jw_kv_bool(w, "name_contains", seg.name_contains)
			}
			if seg.has_checked {
				cdp.jw_kv_bool(w, "has_checked", true)
				cdp.jw_kv_bool(w, "checked", seg.checked)
			}
			if seg.has_disabled {
				cdp.jw_kv_bool(w, "has_disabled", true)
				cdp.jw_kv_bool(w, "disabled", seg.disabled)
			}
			if seg.has_level {
				cdp.jw_kv_bool(w, "has_level", true)
				cdp.jw_kv_int(w, "level", i64(seg.level))
			}
			if seg.has_pressed {
				cdp.jw_kv_bool(w, "has_pressed", true)
				cdp.jw_kv_bool(w, "pressed", seg.pressed)
			}
		case .Text:
			cdp.jw_kv_string(w, "kind", "text")
			cdp.jw_kv_string(w, "value", seg.value)
			cdp.jw_kv_bool(w, "exact", seg.exact)
		case .Label:
			cdp.jw_kv_string(w, "kind", "label")
			cdp.jw_kv_string(w, "value", seg.value)
			cdp.jw_kv_bool(w, "exact", seg.exact)
		case .Placeholder:
			cdp.jw_kv_string(w, "kind", "placeholder")
			cdp.jw_kv_string(w, "value", seg.value)
			cdp.jw_kv_bool(w, "exact", seg.exact)
		case .Test_Id:
			cdp.jw_kv_string(w, "kind", "testid")
			cdp.jw_kv_string(w, "value", seg.value)
		case .Frame:
			cdp.jw_kv_string(w, "kind", "frame")
			cdp.jw_kv_string(w, "value", seg.value)
		case .Nth:
			cdp.jw_kv_string(w, "kind", "nth")
			cdp.jw_kv_int(w, "nth", i64(seg.nth))
		case .First:
			cdp.jw_kv_string(w, "kind", "first")
		case .Last:
			cdp.jw_kv_string(w, "kind", "last")
		}
		cdp.jw_end_object(w)
	}
	cdp.jw_end_array(w)
	cdp.jw_end_object(w)
}

Resolved_Target_Object :: struct {
	object_id:        string,
	backend_node_id:  i64,
	owner_session_id: string,
	frame_id:         string,
	iframe_object_id: string,
	context_id:       i64, // Non-zero when resolved via Page.createIsolatedWorld (same-process cross-origin frame)
	allocator:        mem.Allocator,
}

resolved_target_object_destroy :: proc(r: ^Resolved_Target_Object) {
	if r == nil || r.allocator.procedure == nil {
		return
	}
	a := r.allocator
	delete(r.object_id, a)
	delete(r.owner_session_id, a)
	delete(r.frame_id, a)
	delete(r.iframe_object_id, a)
	r^ = {}
}

Locator_Count_Result :: struct {
	count:          int,
	disambiguation: string,
	allocator:      mem.Allocator,
}

locator_count_result_destroy :: proc(r: ^Locator_Count_Result) {
	if r == nil || r.allocator.procedure == nil {
		return
	}
	delete(r.disambiguation, r.allocator)
	r^ = {}
}

// Verify a resolved RemoteObject is still connected to the live DOM.
@(private = "file")
is_object_connected :: proc(s: ^Session, target_session_id: string, object_id: string, allocator: mem.Allocator) -> bool {
	cw: cdp.JSON_Writer
	if cdp.jw_init(&cw, 160, allocator) != .None {
		return false
	}
	defer cdp.jw_destroy(&cw)
	cdp.jw_begin_object(&cw)
	cdp.jw_kv_string(&cw, "objectId", object_id)
	cdp.jw_kv_string(&cw, "functionDeclaration", "function(){ return Boolean(this && this.isConnected); }" + MIMIR_CDP_SOURCE_URL_COMMENT)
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
	if obj, ok := cdp.parse_result_object(&a, res.raw_frame); ok {
		if ro, rok := json.object_get_object(obj, "result"); rok {
			v, _ := json.object_get_bool(ro, "value")
			return v
		}
	}
	return false
}

// Describe an <iframe> RemoteObject in `parent_session_id` to retrieve its `frameId` (which matches
// an OOPIF child target's `targetId` in Chromium CDP).
@(private = "file")
describe_iframe_frame_id :: proc(
	s: ^Session,
	parent_session_id: string,
	iframe_object_id: string,
	allocator: mem.Allocator,
) -> string {
	w: cdp.JSON_Writer
	if cdp.jw_init(&w, 128, allocator) != .None {
		return ""
	}
	defer cdp.jw_destroy(&w)
	cdp.jw_begin_object(&w)
	cdp.jw_kv_string(&w, "objectId", iframe_object_id)
	cdp.jw_end_object(&w)

	res, err := cdp.call(s.cdp, parent_session_id, "DOM.describeNode", cdp.jw_string(&w), 3000, allocator)
	defer cdp.call_result_destroy(&res)
	if err != .None || !res.ok {
		return ""
	}
	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 256 * 1024}) != nil {
		return ""
	}
	defer arena.destroy(&a)
	if obj, ok := cdp.parse_result_object(&a, res.raw_frame); ok {
		if node, nok := json.object_get_object(obj, "node"); nok {
			if fid, fok := json.object_get_string(node, "frameId"); fok && len(fid) > 0 {
				c, _ := strings.clone(fid, allocator)
				return c
			}
		}
	}
	return ""
}

// Create/reuse an isolated JS execution world inside a same-process child frame (e.g., cross-origin
// same-site iframe like 127.0.0.1:P1 -> 127.0.0.1:P2 where Chrome does not spawn a separate OOPIF target).
@(private = "file")
create_frame_isolated_world :: proc(
	s: ^Session,
	frame_id: string,
	allocator: mem.Allocator,
) -> (i64, bool) {
	if s == nil || len(frame_id) == 0 {
		return 0, false
	}
	w: cdp.JSON_Writer
	if cdp.jw_init(&w, 128, allocator) != .None {
		return 0, false
	}
	defer cdp.jw_destroy(&w)
	cdp.jw_begin_object(&w)
	cdp.jw_kv_string(&w, "frameId", frame_id)
	cdp.jw_kv_string(&w, "worldName", "mimir-frame")
	cdp.jw_end_object(&w)

	res, err := cdp.call(s.cdp, s.session_id, "Page.createIsolatedWorld", cdp.jw_string(&w), 3000, allocator)
	defer cdp.call_result_destroy(&res)
	if err != .None || !res.ok {
		return 0, false
	}
	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 256 * 1024}) != nil {
		return 0, false
	}
	defer arena.destroy(&a)
	if obj, ok := cdp.parse_result_object(&a, res.raw_frame); ok {
		if ctx_id, has_c := json.object_get_int(obj, "executionContextId"); has_c && ctx_id > 0 {
			return ctx_id, true
		}
	}
	return 0, false
}

@(private = "file")
Frame_Tree_Entry :: struct {
	id:  string,
	url: string,
}

@(private = "file")
collect_child_frame_entries :: proc(
	frame_tree_obj: ^json.Object,
	is_root: bool,
	out: ^[dynamic]Frame_Tree_Entry,
	allocator: mem.Allocator,
) {
	if frame_tree_obj == nil {
		return
	}
	if !is_root {
		if fobj, ok := json.object_get_object(frame_tree_obj, "frame"); ok {
			fid, fok := json.object_get_string(fobj, "id")
			furl, _ := json.object_get_string(fobj, "url")
			if fok && len(fid) > 0 {
				fid_c, _ := strings.clone(fid, allocator)
				furl_c, _ := strings.clone(furl, allocator)
				_, _ = append(out, Frame_Tree_Entry{id = fid_c, url = furl_c})
			}
		}
	}
	if children, cok := json.object_get_array(frame_tree_obj, "childFrames"); cok {
		for i in 0 ..< len(children) {
			if child_obj, ook := json.value_object(&children[i]); ook {
				collect_child_frame_entries(child_obj, false, out, allocator)
			}
		}
	}
}

@(private = "file")
release_remote_object :: proc(s: ^Session, target_session_id: string, object_id: string) {
	if s == nil || s.cdp == nil || len(object_id) == 0 {
		return
	}
	w: cdp.JSON_Writer
	if cdp.jw_init(&w, 96 + len(object_id), s.allocator) != .None {
		return
	}
	defer cdp.jw_destroy(&w)
	cdp.jw_begin_object(&w)
	cdp.jw_kv_string(&w, "objectId", object_id)
	cdp.jw_end_object(&w)
	_ = cdp.send_fire_and_forget(s.cdp, target_session_id, "Runtime.releaseObject", cdp.jw_string(&w))
}

@(private = "file")
find_child_frame_in_tree_by_url :: proc(
	s: ^Session,
	url_substr: string,
	oopif_frames: []cdp.Child_Frame_Session,
	allocator: mem.Allocator,
) -> (frame_id: string, matched_oopif_idx: int, same_proc_count: int) {
	ft_res, ft_err := cdp.call(s.cdp, s.session_id, "Page.getFrameTree", "{}", 3000, allocator)
	defer cdp.call_result_destroy(&ft_res)
	if ft_err != .None || !ft_res.ok {
		return "", -1, 0
	}
	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 512 * 1024}) != nil {
		return "", -1, 0
	}
	defer arena.destroy(&a)
	ft_obj, ok := cdp.parse_result_object(&a, ft_res.raw_frame)
	if !ok {
		return "", -1, 0
	}
	tree, tok := json.object_get_object(ft_obj, "frameTree")
	if !tok {
		return "", -1, 0
	}
	entries, merr := make([dynamic]Frame_Tree_Entry, 0, 4, allocator)
	if merr != .None {
		return "", -1, 0
	}
	defer {
		for e in entries {
			delete(e.id, allocator)
			delete(e.url, allocator)
		}
		delete(entries)
	}
	collect_child_frame_entries(tree, true, &entries, allocator)
	matched_id := ""
	oopif_idx := -1
	cnt := 0
	for e in entries {
		if !strings.contains(e.url, url_substr) {
			continue
		}
		// Deduplicate entries that correspond to an attached OOPIF target.
		is_oopif := false
		for cf, ci in oopif_frames {
			if cf.target_id == e.id {
				is_oopif = true
				oopif_idx = ci
				break
			}
		}
		if is_oopif {
			continue
		}
		matched_id = e.id
		cnt += 1
	}
	if cnt == 1 {
		c, _ := strings.clone(matched_id, allocator)
		return c, oopif_idx, 1
	}
	return "", oopif_idx, cnt
}

// Resolve whether a locator chain crosses into a Cross-Origin iframe — handling BOTH:
//   (a) True Cross-Site OOPIFs (`Target.attachedToTarget`, separate child CDP session), AND
//   (b) Cross-Origin Same-Site iframes (e.g. `127.0.0.1:P1` -> `127.0.0.1:P2`, same renderer
//       process with isolated world `executionContextId` via `Page.createIsolatedWorld`)!
@(private = "file")
resolve_frame_context_for_locator :: proc(
	s: ^Session,
	loc: ^Locator,
	need_iframe_object: bool,
	allocator: mem.Allocator,
) -> (
	target_session_id: string,
	frame_id: string,
	iframe_object_id: string,
	context_id: i64,
	rem_segments: []Locator_Segment,
	err: Driver_Error,
) {
	child_frames := cdp.child_frames_for_parent(s.cdp, s.session_id, allocator)
	defer cdp.child_frame_sessions_destroy(child_frames, allocator)

	// 1. Direct `frame=<url-substr> >> <rest>` combining OOPIF + same-process Page.getFrameTree
	//    matches BEFORE checking ambiguity (`total > 1` -> `.Ambiguous_Locator` / X9455)! (P1-5)
	if len(loc.segments) >= 2 && loc.segments[0].kind == .Frame {
		needle := loc.segments[0].value
		oopif_idx := -1
		oopif_count := 0
		for cf, i in child_frames {
			if strings.contains(cf.url, needle) {
				oopif_idx = i
				oopif_count += 1
			}
		}

		tree_fid, tree_oopif_idx, tree_cnt := find_child_frame_in_tree_by_url(s, needle, child_frames, allocator)
		defer delete(tree_fid, allocator)

		if oopif_count == 0 && tree_oopif_idx >= 0 {
			oopif_idx = tree_oopif_idx
			oopif_count = 1
		}

		total_matches := oopif_count + tree_cnt
		if total_matches > 1 {
			msg := fmt.aprintf("ambiguous frame locator %q matched %d iframes", needle, total_matches, allocator = allocator)
			set_session_error(s, msg)
			delete(msg, allocator)
			return "", "", "", 0, nil, .Ambiguous_Locator
		}
		if oopif_count == 1 && oopif_idx >= 0 {
			cf := child_frames[oopif_idx]
			ensure_child_dom_enabled(s, cf.session_id)
			sid_c, _ := strings.clone(cf.session_id, allocator)
			fid_c, _ := strings.clone(cf.target_id, allocator)
			return sid_c, fid_c, "", 0, loc.segments[1:], .None
		}
		if tree_cnt == 1 && len(tree_fid) > 0 {
			if ctx_id, ok := create_frame_isolated_world(s, tree_fid, allocator); ok {
				sid_c, _ := strings.clone(s.session_id, allocator)
				fid_c, _ := strings.clone(tree_fid, allocator)
				return sid_c, fid_c, "", ctx_id, loc.segments[1:], .None
			}
		}
	}

	// 2. Chain crossing ANY cross-origin <iframe> (e.g. `iframe#xframe >> role=button[name="Go"]`,
	//    or `frame=/widget >> input` when targetInfo.url hasn't caught up yet).
	if len(loc.segments) >= 2 {
		sw: cdp.JSON_Writer
		if cdp.jw_init(&sw, 256, allocator) != .None {
			return "", "", "", 0, nil, .Alloc_Failed
		}
		defer cdp.jw_destroy(&sw)
		locator_segments_to_json(loc.segments, &sw, s.testid_attr)

		probe_expr := fmt.aprintf("(%s)(%s, false, true)%s", JS_LOCATOR_RESOLVE_FN, cdp.jw_string(&sw), MIMIR_CDP_SOURCE_URL_COMMENT, allocator = allocator)
		defer delete(probe_expr, allocator)

		pw: cdp.JSON_Writer
		if cdp.jw_init(&pw, len(probe_expr) + 96, allocator) != .None {
			return "", "", "", 0, nil, .Alloc_Failed
		}
		defer cdp.jw_destroy(&pw)
		cdp.jw_begin_object(&pw)
		cdp.jw_kv_string(&pw, "expression", probe_expr)
		cdp.jw_kv_bool(&pw, "returnByValue", true)
		cdp.jw_end_object(&pw)

		pres, perr := cdp.call(s.cdp, s.session_id, "Runtime.evaluate", cdp.jw_string(&pw), 5000, allocator)
		defer cdp.call_result_destroy(&pres)
		if perr == .None && pres.ok {
			a: arena.Arena
			if arena.init(&a, {mode = .Growing_VM, reserve_size = 256 * 1024}) == nil {
				defer arena.destroy(&a)
				if obj, ok := cdp.parse_result_object(&a, pres.raw_frame); ok {
					if ro, rok := json.object_get_object(obj, "result"); rok {
						if vo, vok := json.object_get_object(ro, "value"); vok {
							is_xo, _ := json.object_get_bool(vo, "xorigin")
							is_ambig, _ := json.object_get_bool(vo, "ambiguous")
							ambig_cnt, _ := json.object_get_int(vo, "count")
							split_i, _ := json.object_get_int(vo, "split_index")
							src_s, _ := json.object_get_string(vo, "src")
							// P2: Preserve `.Ambiguous_Locator` (X9455) when `iframe >> ...` matches 2+ cross-origin iframes!
							if is_xo && is_ambig {
								msg := fmt.aprintf("ambiguous iframe locator matched %d cross-origin iframes", ambig_cnt, allocator = allocator)
								set_session_error(s, msg)
								delete(msg, allocator)
								return "", "", "", 0, nil, .Ambiguous_Locator
							}
							if is_xo && int(split_i) > 0 && int(split_i) < len(loc.segments) {
								// Resolve the <iframe> element RemoteObject to inspect its CDP frameId.
								el_expr := fmt.aprintf("(%s)(%s, true, true)%s", JS_LOCATOR_RESOLVE_FN, cdp.jw_string(&sw), MIMIR_CDP_SOURCE_URL_COMMENT, allocator = allocator)
								defer delete(el_expr, allocator)
								ew: cdp.JSON_Writer
								if cdp.jw_init(&ew, len(el_expr) + 128, allocator) == .None {
									defer cdp.jw_destroy(&ew)
									cdp.jw_begin_object(&ew)
									cdp.jw_kv_string(&ew, "expression", el_expr)
									cdp.jw_kv_string(&ew, "objectGroup", STEP_OBJECT_GROUP)
									cdp.jw_kv_bool(&ew, "returnByValue", false)
									cdp.jw_end_object(&ew)

									eres, eerr := cdp.call(s.cdp, s.session_id, "Runtime.evaluate", cdp.jw_string(&ew), 5000, allocator)
									defer cdp.call_result_destroy(&eres)
									if eerr == .None && eres.ok {
										arena.reset(&a)
										if eo, eok := cdp.parse_result_object(&a, eres.raw_frame); eok {
											if er, erok := json.object_get_object(eo, "result"); erok {
												if ioid, has_ioid := json.object_get_string(er, "objectId"); has_ioid && len(ioid) > 0 {
													fid := describe_iframe_frame_id(s, s.session_id, ioid, allocator)
													defer delete(fid, allocator)

													// 2a. Try matching attached Cross-Site OOPIF child session first.
													matched_cf_idx := -1
													if len(fid) > 0 {
														for cf, i in child_frames {
															if cf.target_id == fid {
																matched_cf_idx = i
																break
															}
														}
													}
													if matched_cf_idx < 0 && len(src_s) > 0 {
														for cf, i in child_frames {
															if len(cf.url) > 0 && (cf.url == src_s || strings.contains(cf.url, src_s)) {
																matched_cf_idx = i
																break
															}
														}
													}
													if matched_cf_idx >= 0 {
														cf := child_frames[matched_cf_idx]
														ensure_child_dom_enabled(s, cf.session_id)
														sid_c, _ := strings.clone(cf.session_id, allocator)
														fid_c, _ := strings.clone(cf.target_id, allocator)
														ioid_c := ""
														if need_iframe_object {
															ioid_c, _ = strings.clone(ioid, allocator)
														} else {
															// P1-8: Release `ioid` immediately when not returned to caller!
															release_remote_object(s, s.session_id, ioid)
														}
														return sid_c, fid_c, ioid_c, 0, loc.segments[int(split_i):], .None
													}

													// 2b. Fallback: same-process cross-origin frame via Page.createIsolatedWorld!
													if len(fid) > 0 {
														if ctx_id, ctx_ok := create_frame_isolated_world(s, fid, allocator); ctx_ok {
															sid_c, _ := strings.clone(s.session_id, allocator)
															fid_c, _ := strings.clone(fid, allocator)
															ioid_c := ""
															if need_iframe_object {
																ioid_c, _ = strings.clone(ioid, allocator)
															} else {
																release_remote_object(s, s.session_id, ioid)
															}
															return sid_c, fid_c, ioid_c, ctx_id, loc.segments[int(split_i):], .None
														}
													}
													// P1-8: Release `ioid` on error path too!
													release_remote_object(s, s.session_id, ioid)
												}
											}
										}
									}
								}
								return "", "", "", 0, nil, .Element_Not_Found
							}
						}
					}
				}
			}
		}
	}

	sid_c, _ := strings.clone(s.session_id, allocator)
	return sid_c, "", "", 0, loc.segments, .None
}

// Count matches for a locator on a specific session + optional executionContextId + segment slice.
@(private = "file", require_results)
locator_count_on_session :: proc(
	s: ^Session,
	target_session_id: string,
	context_id: i64,
	raw_locator: string,
	segments: []Locator_Segment,
	allocator: mem.Allocator,
) -> (Locator_Count_Result, Driver_Error) {
	sw: cdp.JSON_Writer
	if cdp.jw_init(&sw, 256, allocator) != .None {
		return {}, .Alloc_Failed
	}
	defer cdp.jw_destroy(&sw)
	locator_segments_to_json(segments, &sw, s.testid_attr)

	expr := fmt.aprintf("(%s)(%s, false)%s", JS_LOCATOR_RESOLVE_FN, cdp.jw_string(&sw), MIMIR_CDP_SOURCE_URL_COMMENT, allocator = allocator)
	defer delete(expr, allocator)

	pw: cdp.JSON_Writer
	if cdp.jw_init(&pw, len(expr) + 128, allocator) != .None {
		return {}, .Alloc_Failed
	}
	defer cdp.jw_destroy(&pw)
	cdp.jw_begin_object(&pw)
	cdp.jw_kv_string(&pw, "expression", expr)
	if context_id > 0 {
		cdp.jw_kv_int(&pw, "contextId", context_id)
	}
	cdp.jw_kv_bool(&pw, "returnByValue", true)
	cdp.jw_end_object(&pw)

	res, err := cdp.call(s.cdp, target_session_id, "Runtime.evaluate", cdp.jw_string(&pw), 5000, allocator)
	defer cdp.call_result_destroy(&res)
	if err != .None || !res.ok {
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
	r_obj, r_ok := json.object_get_object(obj, "result")
	if !r_ok {
		return {}, .CDP_Failed
	}
	val_obj, v_ok := json.object_get_object(r_obj, "value")
	if !v_ok {
		return {}, .CDP_Failed
	}

	// B-P1-2: Propagate CSS SyntaxError immediately as .Invalid_Locator!
	if css_err, has_css_err := json.object_get_string(val_obj, "invalid_css"); has_css_err && len(css_err) > 0 {
		set_session_error(s, css_err)
		return {}, .Invalid_Locator
	}

	cnt, _ := json.object_get_int(val_obj, "count")

	disambig := ""
	if cnt > 1 {
		b := strings.builder_make(0, 256, allocator)
		defer strings.builder_destroy(&b)
		fmt.sbprintf(&b, "ambiguous locator %q matched %d elements (top matches: ", raw_locator, cnt)
		if cands, cok := json.object_get_array(val_obj, "candidates"); cok {
			for i in 0 ..< len(cands) {
				if i > 0 {
					strings.write_string(&b, "; ")
				}
				if co, cook := json.value_object(&cands[i]); cook {
					tag, _ := json.object_get_string(co, "tag")
					role, _ := json.object_get_string(co, "role")
					name, _ := json.object_get_string(co, "name")
					id_s, _ := json.object_get_string(co, "id")
					fmt.sbprintf(&b, "[%d] <%s", i, tag)
					if len(id_s) > 0 {
						fmt.sbprintf(&b, "#%s", id_s)
					}
					if len(role) > 0 {
						fmt.sbprintf(&b, " role=%s", role)
					}
					if len(name) > 0 {
						fmt.sbprintf(&b, " name=%q", name)
					}
					strings.write_byte(&b, '>')
				}
			}
		}
		strings.write_byte(&b, ')')
		disambig, _ = strings.clone(strings.to_string(b), allocator)
	}

	return Locator_Count_Result{
		count          = int(cnt),
		disambiguation = disambig,
		allocator      = allocator,
	}, .None
}

// Count matches for a locator (supporting main frame, Shadow DOM, same-origin iframes, AND cross-origin OOPIFs)
// and return compact top-5 disambiguation string if count > 1.
@(require_results)
locator_count :: proc(
	s: ^Session,
	raw_locator: string,
	allocator: mem.Allocator,
) -> (Locator_Count_Result, Driver_Error) {
	loc, perr := parse_locator(raw_locator, allocator)
	if perr != .None {
		if perr == .Invalid_Locator {
			msg := fmt.aprintf("invalid locator syntax: selector=%q", raw_locator, allocator = allocator)
			set_session_error(s, msg)
			delete(msg, allocator)
		}
		return {}, perr
	}
	defer locator_destroy(&loc)

	// B-P1-3 & P0-4: For `@eN`, verify both main-frame and owning-OOPIF navigation sequences + live DOM attachment!
	if loc.is_ref {
		if s.snapshot_gen == 0 || cdp.session_nav_seq(s.cdp, s.session_id) != s.snapshot_nav_seq {
			return {}, .Stale_Ref
		}
		ref, ok := s.ref_table[loc.ref_id]
		if !ok || ref.backend_node_id == 0 {
			return {}, .Stale_Ref
		}
		target_sid := ref.owner_session_id if len(ref.owner_session_id) > 0 else s.session_id
		if cdp.session_nav_seq(s.cdp, target_sid) != ref.owner_nav_seq {
			return {}, .Stale_Ref
		}
		rt, rerr := resolve_locator_target(s, raw_locator, allocator)
		if rerr != .None {
			return {}, rerr
		}
		release_step_objects_on(s, rt.owner_session_id)
		resolved_target_object_destroy(&rt)
		return Locator_Count_Result{count = 1, allocator = allocator}, .None
	}

	target_sid, fid, ioid, ctx_id, rem_segs, ferr := resolve_frame_context_for_locator(s, &loc, false, allocator)
	defer {
		delete(target_sid, allocator)
		delete(fid, allocator)
		delete(ioid, allocator)
	}
	if ferr != .None {
		if ferr == .Element_Not_Found {
			return Locator_Count_Result{count = 0, allocator = allocator}, .None
		}
		return {}, ferr
	}
	return locator_count_on_session(s, target_sid, ctx_id, raw_locator, rem_segs, allocator)
}

// Resolve a locator to a `Resolved_Target_Object` (including its owning CDP session for OOPIFs).
// Enforces strict count == 1 (returning .Ambiguous_Locator with top-5 disambiguation if > 1).
@(require_results)
resolve_locator_target :: proc(
	s: ^Session,
	raw_locator: string,
	allocator: mem.Allocator,
) -> (Resolved_Target_Object, Driver_Error) {
	loc, perr := parse_locator(raw_locator, allocator)
	if perr != .None {
		if perr == .Invalid_Locator {
			msg := fmt.aprintf("invalid locator syntax: selector=%q", raw_locator, allocator = allocator)
			set_session_error(s, msg)
			delete(msg, allocator)
		}
		return {}, perr
	}
	defer locator_destroy(&loc)

	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 512 * 1024}) != nil {
		return {}, .Alloc_Failed
	}
	defer arena.destroy(&a)

	// 1. `@eN` ref resolution: check frame_navigated_seq staleness + DOM.resolveNode + isConnected.
	if loc.is_ref {
		if s.snapshot_gen == 0 || cdp.session_nav_seq(s.cdp, s.session_id) != s.snapshot_nav_seq {
			msg := fmt.aprintf(
				"stale ref %s: page navigated since snapshot gen=%d",
				loc.ref_id,
				s.snapshot_gen,
				allocator = allocator,
			)
			set_session_error(s, msg)
			delete(msg, allocator)
			return {}, .Stale_Ref
		}
		ref, ok := s.ref_table[loc.ref_id]
		if !ok || ref.backend_node_id == 0 {
			msg := fmt.aprintf(
				"stale ref %s (gen=%d): run snapshot again",
				loc.ref_id,
				s.snapshot_gen,
				allocator = allocator,
			)
			set_session_error(s, msg)
			delete(msg, allocator)
			return {}, .Stale_Ref
		}

		target_sid := ref.owner_session_id if len(ref.owner_session_id) > 0 else s.session_id
		if target_sid != s.session_id && !cdp.child_frame_exists(s.cdp, s.session_id, target_sid) {
			msg := fmt.aprintf("stale ref %s: cross-origin iframe detached", loc.ref_id, allocator = allocator)
			set_session_error(s, msg)
			delete(msg, allocator)
			return {}, .Stale_Ref
		}
		// P0-4: Enforce per-owner navigation sequence so OOPIF navigation invalidates `@eN` immediately!
		if cdp.session_nav_seq(s.cdp, target_sid) != ref.owner_nav_seq {
			msg := fmt.aprintf(
				"stale ref %s: owning frame navigated since snapshot gen=%d",
				loc.ref_id,
				s.snapshot_gen,
				allocator = allocator,
			)
			set_session_error(s, msg)
			delete(msg, allocator)
			return {}, .Stale_Ref
		}
		ensure_child_dom_enabled(s, target_sid)

		rw: cdp.JSON_Writer
		if cdp.jw_init(&rw, 128, allocator) != .None {
			return {}, .Alloc_Failed
		}
		defer cdp.jw_destroy(&rw)
		cdp.jw_begin_object(&rw)
		cdp.jw_kv_int(&rw, "backendNodeId", ref.backend_node_id)
		cdp.jw_kv_string(&rw, "objectGroup", STEP_OBJECT_GROUP)
		cdp.jw_end_object(&rw)

		res, cerr := cdp.call(s.cdp, target_sid, "DOM.resolveNode", cdp.jw_string(&rw), 5000, allocator)
		defer cdp.call_result_destroy(&res)
		if cerr != .None || !res.ok {
			set_session_error(s, res.remote_error_msg)
			return {}, .Stale_Ref
		}
		obj, ook := cdp.parse_result_object(&a, res.raw_frame)
		if !ook {
			return {}, .Stale_Ref
		}
		ro, rook := json.object_get_object(obj, "object")
		if !rook {
			return {}, .Stale_Ref
		}
		oid, has_oid := json.object_get_string(ro, "objectId")
		if !has_oid || len(oid) == 0 {
			return {}, .Stale_Ref
		}
		if !is_object_connected(s, target_sid, oid, allocator) {
			release_step_objects_on(s, target_sid)
			msg := fmt.aprintf("stale ref %s: element detached from DOM", loc.ref_id, allocator = allocator)
			set_session_error(s, msg)
			delete(msg, allocator)
			return {}, .Stale_Ref
		}
		oid_c, _ := strings.clone(oid, allocator)
		sid_c, _ := strings.clone(target_sid, allocator)
		fid_c, _ := strings.clone(ref.frame_id, allocator)
		return Resolved_Target_Object{
			object_id        = oid_c,
			backend_node_id  = ref.backend_node_id,
			owner_session_id = sid_c,
			frame_id         = fid_c,
			allocator        = allocator,
		}, .None
	}

	// 2. Determine target session (main frame, Cross-Origin Same-Site isolated world, or Cross-Site OOPIF).
	target_sid, fid, ioid, ctx_id, rem_segs, ferr := resolve_frame_context_for_locator(s, &loc, true, allocator)
	if ferr != .None {
		if ferr == .Element_Not_Found {
			msg := fmt.aprintf("element not found: selector=%q", raw_locator, allocator = allocator)
			set_session_error(s, msg)
			delete(msg, allocator)
		}
		delete(target_sid, allocator)
		delete(fid, allocator)
		delete(ioid, allocator)
		return {}, ferr
	}

	// 3. Strict count == 1 check on `target_sid` so ambiguity returns top-5 candidates.
	cnt_res, cnt_err := locator_count_on_session(s, target_sid, ctx_id, raw_locator, rem_segs, allocator)
	defer locator_count_result_destroy(&cnt_res)
	if cnt_err != .None {
		release_remote_object(s, s.session_id, ioid)
		delete(target_sid, allocator)
		delete(fid, allocator)
		delete(ioid, allocator)
		return {}, cnt_err
	}
	if cnt_res.count == 0 {
		msg := fmt.aprintf("element not found: selector=%q", raw_locator, allocator = allocator)
		set_session_error(s, msg)
		delete(msg, allocator)
		release_remote_object(s, s.session_id, ioid)
		delete(target_sid, allocator)
		delete(fid, allocator)
		delete(ioid, allocator)
		return {}, .Element_Not_Found
	}
	if cnt_res.count > 1 {
		set_session_error(s, cnt_res.disambiguation)
		release_remote_object(s, s.session_id, ioid)
		delete(target_sid, allocator)
		delete(fid, allocator)
		delete(ioid, allocator)
		return {}, .Ambiguous_Locator
	}

	sw: cdp.JSON_Writer
	if cdp.jw_init(&sw, 256, allocator) != .None {
		release_remote_object(s, s.session_id, ioid)
		delete(target_sid, allocator)
		delete(fid, allocator)
		delete(ioid, allocator)
		return {}, .Alloc_Failed
	}
	defer cdp.jw_destroy(&sw)
	locator_segments_to_json(rem_segs, &sw, s.testid_attr)

	expr := fmt.aprintf("(%s)(%s, true)%s", JS_LOCATOR_RESOLVE_FN, cdp.jw_string(&sw), MIMIR_CDP_SOURCE_URL_COMMENT, allocator = allocator)
	defer delete(expr, allocator)

	pw: cdp.JSON_Writer
	if cdp.jw_init(&pw, len(expr) + 160, allocator) != .None {
		release_remote_object(s, s.session_id, ioid)
		delete(target_sid, allocator)
		delete(fid, allocator)
		delete(ioid, allocator)
		return {}, .Alloc_Failed
	}
	defer cdp.jw_destroy(&pw)
	cdp.jw_begin_object(&pw)
	cdp.jw_kv_string(&pw, "expression", expr)
	if ctx_id > 0 {
		cdp.jw_kv_int(&pw, "contextId", ctx_id)
	}
	cdp.jw_kv_string(&pw, "objectGroup", STEP_OBJECT_GROUP)
	cdp.jw_kv_bool(&pw, "returnByValue", false)
	cdp.jw_end_object(&pw)

	res, cerr := cdp.call(s.cdp, target_sid, "Runtime.evaluate", cdp.jw_string(&pw), 5000, allocator)
	defer cdp.call_result_destroy(&res)
	if cerr != .None || !res.ok {
		set_session_error(s, res.remote_error_msg)
		release_remote_object(s, s.session_id, ioid)
		delete(target_sid, allocator)
		delete(fid, allocator)
		delete(ioid, allocator)
		return {}, .CDP_Failed
	}
	obj, ook := cdp.parse_result_object(&a, res.raw_frame)
	if !ook {
		msg := fmt.aprintf("element not found: selector=%q", raw_locator, allocator = allocator)
		set_session_error(s, msg)
		delete(msg, allocator)
		release_remote_object(s, s.session_id, ioid)
		delete(target_sid, allocator)
		delete(fid, allocator)
		delete(ioid, allocator)
		return {}, .Element_Not_Found
	}
	r_obj, rok := json.object_get_object(obj, "result")
	if !rok {
		msg := fmt.aprintf("element not found: selector=%q", raw_locator, allocator = allocator)
		set_session_error(s, msg)
		delete(msg, allocator)
		release_remote_object(s, s.session_id, ioid)
		delete(target_sid, allocator)
		delete(fid, allocator)
		delete(ioid, allocator)
		return {}, .Element_Not_Found
	}
	oid, has_oid := json.object_get_string(r_obj, "objectId")
	if !has_oid || len(oid) == 0 {
		msg := fmt.aprintf("element not found: selector=%q", raw_locator, allocator = allocator)
		set_session_error(s, msg)
		delete(msg, allocator)
		release_remote_object(s, s.session_id, ioid)
		delete(target_sid, allocator)
		delete(fid, allocator)
		delete(ioid, allocator)
		return {}, .Element_Not_Found
	}
	oid_c, _ := strings.clone(oid, allocator)
	return Resolved_Target_Object{
		object_id        = oid_c,
		backend_node_id  = 0,
		owner_session_id = target_sid,
		frame_id         = fid,
		iframe_object_id = ioid,
		context_id       = ctx_id,
		allocator        = allocator,
	}, .None
}

// Backwards-compatible wrapper returning `(object_id, backend_node_id, err)`.
@(require_results)
resolve_locator_object :: proc(
	s: ^Session,
	raw_locator: string,
	allocator: mem.Allocator,
) -> (object_id: string, backend_node_id: i64, err: Driver_Error) {
	rt, rerr := resolve_locator_target(s, raw_locator, allocator)
	if rerr != .None {
		return "", 0, rerr
	}
	oid := rt.object_id
	bid := rt.backend_node_id
	rt.object_id = ""
	resolved_target_object_destroy(&rt)
	return oid, bid, .None
}
