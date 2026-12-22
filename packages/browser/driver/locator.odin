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
	cdp.jw_begin_object(w)
	if len(testid_attr) > 0 {
		cdp.jw_kv_string(w, "testid_attr", testid_attr)
	}
	cdp.jw_key(w, "segments")
	cdp.jw_begin_array(w)
	for seg in loc.segments {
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
is_object_connected :: proc(s: ^Session, object_id: string, allocator: mem.Allocator) -> bool {
	cw: cdp.JSON_Writer
	if cdp.jw_init(&cw, 160, allocator) != .None {
		return false
	}
	defer cdp.jw_destroy(&cw)
	cdp.jw_begin_object(&cw)
	cdp.jw_kv_string(&cw, "objectId", object_id)
	cdp.jw_kv_string(&cw, "functionDeclaration", "function(){ return Boolean(this && this.isConnected); }")
	cdp.jw_kv_bool(&cw, "returnByValue", true)
	cdp.jw_end_object(&cw)

	res, err := cdp.call(s.cdp, s.session_id, "Runtime.callFunctionOn", cdp.jw_string(&cw), 3000, allocator)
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

// Count matches for a locator and return compact top-5 disambiguation string if count > 1.
@(require_results)
locator_count :: proc(
	s: ^Session,
	raw_locator: string,
	allocator: mem.Allocator,
) -> (Locator_Count_Result, Driver_Error) {
	loc, perr := parse_locator(raw_locator, allocator)
	if perr != .None {
		return {}, perr
	}
	defer locator_destroy(&loc)

	// B-P1-3: For `@eN`, verify navigation sequence and live DOM attachment!
	if loc.is_ref {
		if s.snapshot_gen == 0 || cdp.session_nav_seq(s.cdp, s.session_id) != s.snapshot_nav_seq {
			return {}, .Stale_Ref
		}
		ref, ok := s.ref_table[loc.ref_id]
		if !ok || ref.backend_node_id == 0 {
			return {}, .Stale_Ref
		}
		oid, _, rerr := resolve_locator_object(s, raw_locator, allocator)
		if rerr != .None {
			return {}, rerr
		}
		delete(oid, allocator)
		release_step_objects(s)
		return Locator_Count_Result{count = 1, allocator = allocator}, .None
	}

	sw: cdp.JSON_Writer
	if cdp.jw_init(&sw, 256, allocator) != .None {
		return {}, .Alloc_Failed
	}
	defer cdp.jw_destroy(&sw)
	locator_to_json(&loc, &sw, s.testid_attr)

	expr := fmt.aprintf("(%s)(%s, false)", JS_LOCATOR_RESOLVE_FN, cdp.jw_string(&sw), allocator = allocator)
	defer delete(expr, allocator)

	pw: cdp.JSON_Writer
	if cdp.jw_init(&pw, len(expr) + 96, allocator) != .None {
		return {}, .Alloc_Failed
	}
	defer cdp.jw_destroy(&pw)
	cdp.jw_begin_object(&pw)
	cdp.jw_kv_string(&pw, "expression", expr)
	cdp.jw_kv_bool(&pw, "returnByValue", true)
	cdp.jw_end_object(&pw)

	res, err := cdp.call(s.cdp, s.session_id, "Runtime.evaluate", cdp.jw_string(&pw), 5000, allocator)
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

// Resolve a locator to a RemoteObject `objectId` allocated inside `objectGroup: "mimir-step"`.
// Enforces strict count == 1 (returning .Ambiguous_Locator with top-5 disambiguation if > 1).
@(require_results)
resolve_locator_object :: proc(
	s: ^Session,
	raw_locator: string,
	allocator: mem.Allocator,
) -> (object_id: string, backend_node_id: i64, err: Driver_Error) {
	loc, perr := parse_locator(raw_locator, allocator)
	if perr != .None {
		return "", 0, perr
	}
	defer locator_destroy(&loc)

	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 512 * 1024}) != nil {
		return "", 0, .Alloc_Failed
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
			return "", 0, .Stale_Ref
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
			return "", 0, .Stale_Ref
		}
		rw: cdp.JSON_Writer
		if cdp.jw_init(&rw, 128, allocator) != .None {
			return "", 0, .Alloc_Failed
		}
		defer cdp.jw_destroy(&rw)
		cdp.jw_begin_object(&rw)
		cdp.jw_kv_int(&rw, "backendNodeId", ref.backend_node_id)
		cdp.jw_kv_string(&rw, "objectGroup", STEP_OBJECT_GROUP)
		cdp.jw_end_object(&rw)

		res, cerr := cdp.call(s.cdp, s.session_id, "DOM.resolveNode", cdp.jw_string(&rw), 5000, allocator)
		defer cdp.call_result_destroy(&res)
		if cerr != .None || !res.ok {
			set_session_error(s, res.remote_error_msg)
			return "", 0, .Stale_Ref
		}
		obj, ook := cdp.parse_result_object(&a, res.raw_frame)
		if !ook {
			return "", 0, .Stale_Ref
		}
		ro, rook := json.object_get_object(obj, "object")
		if !rook {
			return "", 0, .Stale_Ref
		}
		oid, has_oid := json.object_get_string(ro, "objectId")
		if !has_oid || len(oid) == 0 {
			return "", 0, .Stale_Ref
		}
		if !is_object_connected(s, oid, allocator) {
			release_step_objects(s)
			msg := fmt.aprintf("stale ref %s: element detached from DOM", loc.ref_id, allocator = allocator)
			set_session_error(s, msg)
			delete(msg, allocator)
			return "", 0, .Stale_Ref
		}
		cloned, _ := strings.clone(oid, allocator)
		return cloned, ref.backend_node_id, .None
	}

	// 2. Semantic / CSS chain: strict count == 1 check first so ambiguity returns top-5 candidates.
	cnt_res, cnt_err := locator_count(s, raw_locator, allocator)
	defer locator_count_result_destroy(&cnt_res)
	if cnt_err != .None {
		return "", 0, cnt_err
	}
	if cnt_res.count == 0 {
		return "", 0, .Element_Not_Found
	}
	if cnt_res.count > 1 {
		set_session_error(s, cnt_res.disambiguation)
		return "", 0, .Ambiguous_Locator
	}

	sw: cdp.JSON_Writer
	if cdp.jw_init(&sw, 256, allocator) != .None {
		return "", 0, .Alloc_Failed
	}
	defer cdp.jw_destroy(&sw)
	locator_to_json(&loc, &sw, s.testid_attr)

	expr := fmt.aprintf("(%s)(%s, true)", JS_LOCATOR_RESOLVE_FN, cdp.jw_string(&sw), allocator = allocator)
	defer delete(expr, allocator)

	pw: cdp.JSON_Writer
	if cdp.jw_init(&pw, len(expr) + 128, allocator) != .None {
		return "", 0, .Alloc_Failed
	}
	defer cdp.jw_destroy(&pw)
	cdp.jw_begin_object(&pw)
	cdp.jw_kv_string(&pw, "expression", expr)
	cdp.jw_kv_string(&pw, "objectGroup", STEP_OBJECT_GROUP)
	cdp.jw_kv_bool(&pw, "returnByValue", false)
	cdp.jw_end_object(&pw)

	res, cerr := cdp.call(s.cdp, s.session_id, "Runtime.evaluate", cdp.jw_string(&pw), 5000, allocator)
	defer cdp.call_result_destroy(&res)
	if cerr != .None || !res.ok {
		set_session_error(s, res.remote_error_msg)
		return "", 0, .CDP_Failed
	}
	obj, ook := cdp.parse_result_object(&a, res.raw_frame)
	if !ook {
		return "", 0, .Element_Not_Found
	}
	r_obj, rok := json.object_get_object(obj, "result")
	if !rok {
		return "", 0, .Element_Not_Found
	}
	oid, has_oid := json.object_get_string(r_obj, "objectId")
	if !has_oid || len(oid) == 0 {
		return "", 0, .Element_Not_Found
	}
	cloned, _ := strings.clone(oid, allocator)
	return cloned, 0, .None
}
