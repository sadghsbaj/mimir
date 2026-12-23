#+vet explicit-allocators
package browser_driver

import "core:fmt"
import "core:math"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sys/posix"
import "core:time"
import "core:unicode/utf8"
import "mimir:arena"
import json "../../json"
import cdp "mimir_browser:cdp"

// CDP Input modifier bitmasks: Alt=1, Ctrl=2, Meta=4, Shift=8.
MOD_ALT :: i64(1)
MOD_CTRL :: i64(2)
MOD_META :: i64(4)
MOD_SHIFT :: i64(8)

Key_Spec :: struct {
	key:        string,
	code:       string,
	text:       string,
	key_code:   i64,
	need_shift: bool,
}

Parsed_Chord :: struct {
	spec:      Key_Spec,
	modifiers: i64,
}

@(require_results)
lookup_key_spec :: proc(name: string) -> (Key_Spec, bool) {
	switch name {
	case "Enter", "Return":
		return Key_Spec{key = "Enter", code = "Enter", text = "\r", key_code = 13}, true
	case "Tab":
		return Key_Spec{key = "Tab", code = "Tab", key_code = 9}, true
	case "Escape", "Esc":
		return Key_Spec{key = "Escape", code = "Escape", key_code = 27}, true
	case "Backspace":
		return Key_Spec{key = "Backspace", code = "Backspace", key_code = 8}, true
	case "Delete":
		return Key_Spec{key = "Delete", code = "Delete", key_code = 46}, true
	case "Space", " ":
		return Key_Spec{key = " ", code = "Space", text = " ", key_code = 32}, true
	case "ArrowUp":
		return Key_Spec{key = "ArrowUp", code = "ArrowUp", key_code = 38}, true
	case "ArrowDown":
		return Key_Spec{key = "ArrowDown", code = "ArrowDown", key_code = 40}, true
	case "ArrowLeft":
		return Key_Spec{key = "ArrowLeft", code = "ArrowLeft", key_code = 37}, true
	case "ArrowRight":
		return Key_Spec{key = "ArrowRight", code = "ArrowRight", key_code = 39}, true
	case "Home":
		return Key_Spec{key = "Home", code = "Home", key_code = 36}, true
	case "End":
		return Key_Spec{key = "End", code = "End", key_code = 35}, true
	case "PageUp":
		return Key_Spec{key = "PageUp", code = "PageUp", key_code = 33}, true
	case "PageDown":
		return Key_Spec{key = "PageDown", code = "PageDown", key_code = 34}, true
	case "Insert":
		return Key_Spec{key = "Insert", code = "Insert", key_code = 45}, true
	case "F1":
		return Key_Spec{key = "F1", code = "F1", key_code = 112}, true
	case "F2":
		return Key_Spec{key = "F2", code = "F2", key_code = 113}, true
	case "F3":
		return Key_Spec{key = "F3", code = "F3", key_code = 114}, true
	case "F4":
		return Key_Spec{key = "F4", code = "F4", key_code = 115}, true
	case "F5":
		return Key_Spec{key = "F5", code = "F5", key_code = 116}, true
	case "F6":
		return Key_Spec{key = "F6", code = "F6", key_code = 117}, true
	case "F7":
		return Key_Spec{key = "F7", code = "F7", key_code = 118}, true
	case "F8":
		return Key_Spec{key = "F8", code = "F8", key_code = 119}, true
	case "F9":
		return Key_Spec{key = "F9", code = "F9", key_code = 120}, true
	case "F10":
		return Key_Spec{key = "F10", code = "F10", key_code = 121}, true
	case "F11":
		return Key_Spec{key = "F11", code = "F11", key_code = 122}, true
	case "F12":
		return Key_Spec{key = "F12", code = "F12", key_code = 123}, true
	case "Shift":
		return Key_Spec{key = "Shift", code = "ShiftLeft", key_code = 16}, true
	case "Control", "Ctrl":
		return Key_Spec{key = "Control", code = "ControlLeft", key_code = 17}, true
	case "Alt":
		return Key_Spec{key = "Alt", code = "AltLeft", key_code = 18}, true
	case "Meta":
		return Key_Spec{key = "Meta", code = "MetaLeft", key_code = 91}, true
	}

	if len(name) == 1 {
		ch := name[0]
		if ch >= 'a' && ch <= 'z' {
			@(static)
			lower_codes := [26]string{
				"KeyA", "KeyB", "KeyC", "KeyD", "KeyE", "KeyF", "KeyG", "KeyH", "KeyI",
				"KeyJ", "KeyK", "KeyL", "KeyM", "KeyN", "KeyO", "KeyP", "KeyQ", "KeyR",
				"KeyS", "KeyT", "KeyU", "KeyV", "KeyW", "KeyX", "KeyY", "KeyZ",
			}
			idx := int(ch - 'a')
			return Key_Spec{
				key      = name,
				code     = lower_codes[idx],
				text     = name,
				key_code = i64('A') + i64(idx),
			}, true
		}
		if ch >= 'A' && ch <= 'Z' {
			@(static)
			upper_codes := [26]string{
				"KeyA", "KeyB", "KeyC", "KeyD", "KeyE", "KeyF", "KeyG", "KeyH", "KeyI",
				"KeyJ", "KeyK", "KeyL", "KeyM", "KeyN", "KeyO", "KeyP", "KeyQ", "KeyR",
				"KeyS", "KeyT", "KeyU", "KeyV", "KeyW", "KeyX", "KeyY", "KeyZ",
			}
			idx := int(ch - 'A')
			return Key_Spec{
				key        = name,
				code       = upper_codes[idx],
				text       = name,
				key_code   = i64('A') + i64(idx),
				need_shift = true,
			}, true
		}
		if ch >= '0' && ch <= '9' {
			@(static)
			digit_codes := [10]string{
				"Digit0", "Digit1", "Digit2", "Digit3", "Digit4",
				"Digit5", "Digit6", "Digit7", "Digit8", "Digit9",
			}
			idx := int(ch - '0')
			return Key_Spec{
				key      = name,
				code     = digit_codes[idx],
				text     = name,
				key_code = i64('0') + i64(idx),
			}, true
		}
		switch ch {
		case '-':
			return Key_Spec{key = "-", code = "Minus", text = "-", key_code = 189}, true
		case '_':
			return Key_Spec{key = "_", code = "Minus", text = "_", key_code = 189, need_shift = true}, true
		case '=':
			return Key_Spec{key = "=", code = "Equal", text = "=", key_code = 187}, true
		case '+':
			return Key_Spec{key = "+", code = "Equal", text = "+", key_code = 187, need_shift = true}, true
		case '[':
			return Key_Spec{key = "[", code = "BracketLeft", text = "[", key_code = 219}, true
		case '{':
			return Key_Spec{key = "{", code = "BracketLeft", text = "{", key_code = 219, need_shift = true}, true
		case ']':
			return Key_Spec{key = "]", code = "BracketRight", text = "]", key_code = 221}, true
		case '}':
			return Key_Spec{key = "}", code = "BracketRight", text = "}", key_code = 221, need_shift = true}, true
		case '\\':
			return Key_Spec{key = "\\", code = "Backslash", text = "\\", key_code = 220}, true
		case '|':
			return Key_Spec{key = "|", code = "Backslash", text = "|", key_code = 220, need_shift = true}, true
		case ';':
			return Key_Spec{key = ";", code = "Semicolon", text = ";", key_code = 186}, true
		case ':':
			return Key_Spec{key = ":", code = "Semicolon", text = ":", key_code = 186, need_shift = true}, true
		case '\'':
			return Key_Spec{key = "'", code = "Quote", text = "'", key_code = 222}, true
		case '"':
			return Key_Spec{key = "\"", code = "Quote", text = "\"", key_code = 222, need_shift = true}, true
		case ',':
			return Key_Spec{key = ",", code = "Comma", text = ",", key_code = 188}, true
		case '<':
			return Key_Spec{key = "<", code = "Comma", text = "<", key_code = 188, need_shift = true}, true
		case '.':
			return Key_Spec{key = ".", code = "Period", text = ".", key_code = 190}, true
		case '>':
			return Key_Spec{key = ">", code = "Period", text = ">", key_code = 190, need_shift = true}, true
		case '/':
			return Key_Spec{key = "/", code = "Slash", text = "/", key_code = 191}, true
		case '?':
			return Key_Spec{key = "?", code = "Slash", text = "?", key_code = 191, need_shift = true}, true
		case '`':
			return Key_Spec{key = "`", code = "Backquote", text = "`", key_code = 192}, true
		case '~':
			return Key_Spec{key = "~", code = "Backquote", text = "~", key_code = 192, need_shift = true}, true
		case '!':
			return Key_Spec{key = "!", code = "Digit1", text = "!", key_code = 49, need_shift = true}, true
		case '@':
			return Key_Spec{key = "@", code = "Digit2", text = "@", key_code = 50, need_shift = true}, true
		case '#':
			return Key_Spec{key = "#", code = "Digit3", text = "#", key_code = 51, need_shift = true}, true
		case '$':
			return Key_Spec{key = "$", code = "Digit4", text = "$", key_code = 52, need_shift = true}, true
		case '%':
			return Key_Spec{key = "%", code = "Digit5", text = "%", key_code = 53, need_shift = true}, true
		case '^':
			return Key_Spec{key = "^", code = "Digit6", text = "^", key_code = 54, need_shift = true}, true
		case '&':
			return Key_Spec{key = "&", code = "Digit7", text = "&", key_code = 55, need_shift = true}, true
		case '*':
			return Key_Spec{key = "*", code = "Digit8", text = "*", key_code = 56, need_shift = true}, true
		case '(':
			return Key_Spec{key = "(", code = "Digit9", text = "(", key_code = 57, need_shift = true}, true
		case ')':
			return Key_Spec{key = ")", code = "Digit0", text = ")", key_code = 48, need_shift = true}, true
		}
	}
	return {}, false
}

// B-P1-9: Preserves single space `" "` and chords ending in `++` (e.g. `"Control+Shift++"`),
// and uppercases shifted alpha keys cleanly!
@(require_results)
parse_key_chord :: proc(chord: string) -> (Parsed_Chord, bool) {
	if chord == " " {
		spec, ok := lookup_key_spec(" ")
		return Parsed_Chord{spec = spec, modifiers = 0}, ok
	}
	trimmed := strings.trim_space(chord)
	if len(trimmed) == 0 {
		return {}, false
	}
	if trimmed == "+" {
		spec, ok := lookup_key_spec("+")
		return Parsed_Chord{spec = spec, modifiers = MOD_SHIFT}, ok
	}

	mods: i64 = 0
	rest := trimmed
	last_part := trimmed
	for {
		// Handle trailing `++` (e.g. `Control+Shift++` -> modifier `Shift`, key `+`).
		if rest == "+" {
			last_part = "+"
			break
		}
		plus := strings.index_byte(rest, '+')
		if plus < 0 {
			last_part = rest
			break
		}
		tok := strings.trim_space(rest[:plus])
		after := rest[plus + 1:]
		switch tok {
		case "Control", "Ctrl":
			mods |= MOD_CTRL
		case "Shift":
			mods |= MOD_SHIFT
		case "Alt":
			mods |= MOD_ALT
		case "Meta", "Cmd", "Command":
			mods |= MOD_META
		case:
			return {}, false
		}
		if len(after) == 0 {
			return {}, false
		}
		if after == "+" {
			last_part = "+"
			break
		}
		rest = after
	}

	spec, ok := lookup_key_spec(last_part)
	if !ok {
		return {}, false
	}
	if spec.need_shift {
		mods |= MOD_SHIFT
	}
	// If Shift modifier is active and key is lowercase a..z, promote key/text to uppercase A..Z!
	if (mods & MOD_SHIFT) != 0 && len(spec.key) == 1 && spec.key[0] >= 'a' && spec.key[0] <= 'z' {
		@(static)
		upper_letters := [26]string{
			"A", "B", "C", "D", "E", "F", "G", "H", "I", "J", "K", "L", "M",
			"N", "O", "P", "Q", "R", "S", "T", "U", "V", "W", "X", "Y", "Z",
		}
		idx := int(spec.key[0] - 'a')
		spec.key = upper_letters[idx]
		spec.text = upper_letters[idx]
	}
	return Parsed_Chord{spec = spec, modifiers = mods}, true
}

@(private = "file")
dispatch_mouse :: proc(
	s: ^Session,
	ev_type: string,
	x, y: f64,
	button: string = "none",
	click_count: i64 = 0,
	delta_x: f64 = 0,
	delta_y: f64 = 0,
	buttons: i64 = -1,
) -> Driver_Error {
	w: cdp.JSON_Writer
	if cdp.jw_init(&w, 192, s.allocator) != .None {
		return .Alloc_Failed
	}
	defer cdp.jw_destroy(&w)
	cdp.jw_begin_object(&w)
	cdp.jw_kv_string(&w, "type", ev_type)
	cdp.jw_kv_float(&w, "x", x)
	cdp.jw_kv_float(&w, "y", y)
	if button != "none" {
		cdp.jw_kv_string(&w, "button", button)
	}
	if buttons >= 0 {
		cdp.jw_kv_int(&w, "buttons", buttons)
	}
	if click_count > 0 {
		cdp.jw_kv_int(&w, "clickCount", click_count)
	}
	if ev_type == "mouseWheel" {
		cdp.jw_kv_float(&w, "deltaX", delta_x)
		cdp.jw_kv_float(&w, "deltaY", delta_y)
	}
	cdp.jw_end_object(&w)

	res, err := cdp.call(s.cdp, s.session_id, "Input.dispatchMouseEvent", cdp.jw_string(&w), 5000, s.allocator)
	defer cdp.call_result_destroy(&res)
	if err != .None || !res.ok {
		set_session_error(s, res.remote_error_msg)
		return .CDP_Failed
	}
	return .None
}

@(private = "file")
dispatch_key :: proc(
	s: ^Session,
	ev_type: string,
	spec: Key_Spec,
	modifiers: i64,
) -> Driver_Error {
	w: cdp.JSON_Writer
	if cdp.jw_init(&w, 192, s.allocator) != .None {
		return .Alloc_Failed
	}
	defer cdp.jw_destroy(&w)
	cdp.jw_begin_object(&w)
	cdp.jw_kv_string(&w, "type", ev_type)
	cdp.jw_kv_int(&w, "modifiers", modifiers)
	if len(spec.key) > 0 {
		cdp.jw_kv_string(&w, "key", spec.key)
	}
	if len(spec.code) > 0 {
		cdp.jw_kv_string(&w, "code", spec.code)
	}
	if spec.key_code > 0 {
		cdp.jw_kv_int(&w, "windowsVirtualKeyCode", spec.key_code)
		cdp.jw_kv_int(&w, "nativeVirtualKeyCode", spec.key_code)
	}
	if (modifiers & (MOD_CTRL | MOD_ALT | MOD_META)) == 0 && len(spec.text) > 0 && ev_type != "keyUp" {
		cdp.jw_kv_string(&w, "text", spec.text)
		cdp.jw_kv_string(&w, "unmodifiedText", spec.text)
	}
	cdp.jw_end_object(&w)

	res, err := cdp.call(s.cdp, s.session_id, "Input.dispatchKeyEvent", cdp.jw_string(&w), 5000, s.allocator)
	defer cdp.call_result_destroy(&res)
	if err != .None || !res.ok {
		set_session_error(s, res.remote_error_msg)
		return .CDP_Failed
	}
	return .None
}

@(private = "file")
dispatch_insert_text :: proc(s: ^Session, txt: string) -> Driver_Error {
	w: cdp.JSON_Writer
	if cdp.jw_init(&w, 64 + len(txt), s.allocator) != .None {
		return .Alloc_Failed
	}
	defer cdp.jw_destroy(&w)
	cdp.jw_begin_object(&w)
	cdp.jw_kv_string(&w, "text", txt)
	cdp.jw_end_object(&w)
	if !cdp.jw_ok(&w) {
		return .Alloc_Failed
	}

	res, cerr := cdp.call(s.cdp, s.session_id, "Input.insertText", cdp.jw_string(&w), 5000, s.allocator)
	defer cdp.call_result_destroy(&res)
	if cerr != .None || !res.ok {
		set_session_error(s, res.remote_error_msg)
		return .CDP_Failed
	}
	return .None
}

click :: proc(s: ^Session, locator_str: string, timeout_ms: int = 0) -> Driver_Error {
	tgt, err := wait_actionable(
		s,
		locator_str,
		Actionability_Req{
			need_visible  = true,
			need_scroll   = true,
			need_stable   = true,
			need_enabled  = true,
			need_hit_test = true,
		},
		timeout_ms,
	)
	defer {
		release_step_objects_on(s, tgt.owner_session_id)
		action_target_destroy(&tgt)
	}
	if err != .None {
		return err
	}
	if e := dispatch_mouse(s, "mouseMoved", tgt.x, tgt.y); e != .None {
		return e
	}
	if e := dispatch_mouse(s, "mousePressed", tgt.x, tgt.y, "left", 1); e != .None {
		return e
	}
	return dispatch_mouse(s, "mouseReleased", tgt.x, tgt.y, "left", 1)
}

dblclick :: proc(s: ^Session, locator_str: string, timeout_ms: int = 0) -> Driver_Error {
	tgt, err := wait_actionable(
		s,
		locator_str,
		Actionability_Req{
			need_visible  = true,
			need_scroll   = true,
			need_stable   = true,
			need_enabled  = true,
			need_hit_test = true,
		},
		timeout_ms,
	)
	defer {
		release_step_objects_on(s, tgt.owner_session_id)
		action_target_destroy(&tgt)
	}
	if err != .None {
		return err
	}
	if e := dispatch_mouse(s, "mouseMoved", tgt.x, tgt.y); e != .None {
		return e
	}
	if e := dispatch_mouse(s, "mousePressed", tgt.x, tgt.y, "left", 1); e != .None {
		return e
	}
	if e := dispatch_mouse(s, "mouseReleased", tgt.x, tgt.y, "left", 1); e != .None {
		return e
	}
	if e := dispatch_mouse(s, "mousePressed", tgt.x, tgt.y, "left", 2); e != .None {
		return e
	}
	return dispatch_mouse(s, "mouseReleased", tgt.x, tgt.y, "left", 2)
}

hover :: proc(s: ^Session, locator_str: string, timeout_ms: int = 0) -> Driver_Error {
	tgt, err := wait_actionable(
		s,
		locator_str,
		Actionability_Req{
			need_visible  = true,
			need_scroll   = true,
			need_stable   = true,
			need_hit_test = true,
		},
		timeout_ms,
	)
	defer {
		release_step_objects_on(s, tgt.owner_session_id)
		action_target_destroy(&tgt)
	}
	if err != .None {
		return err
	}
	return dispatch_mouse(s, "mouseMoved", tgt.x, tgt.y)
}

DEFAULT_DRAG_STEPS     :: 8
DEFAULT_REL_DRAG_STEPS :: 10
MAX_DRAG_STEPS         :: 200
MAX_DRAG_OFFSET_PX     :: 100_000.0

Drag_Button :: enum u8 {
	Left   = 0,
	Right  = 1,
	Middle = 2,
}

Drag_Options :: struct {
	button: Drag_Button,
	steps:  int, // 0 => default (8 for element drag_and_drop, 10 for relative drag_by_offset)
}

@(require_results)
parse_drag_button :: proc "contextless" (s: string) -> (Drag_Button, bool) {
	switch s {
	case "", "left":
		return .Left, true
	case "right":
		return .Right, true
	case "middle":
		return .Middle, true
	}
	return .Left, false
}

@(private = "file", require_results)
drag_button_cdp :: proc "contextless" (b: Drag_Button) -> (name: string, mask: i64) {
	switch b {
	case .Left:
		return "left", 1
	case .Right:
		return "right", 2
	case .Middle:
		return "middle", 4
	}
	return "left", 1
}

// Dispatch smooth real-CDP mouse drag from (sx, sy) to (ex, ey) with guaranteed mouseReleased cleanup.
@(private = "file")
dispatch_drag_motion :: proc(
	s: ^Session,
	sx, sy, ex, ey: f64,
	button: Drag_Button,
	steps: int,
) -> Driver_Error {
	btn_name, btn_mask := drag_button_cdp(button)
	num_steps := steps
	if num_steps < 1 {
		num_steps = 1
	} else if num_steps > MAX_DRAG_STEPS {
		num_steps = MAX_DRAG_STEPS
	}

	if e := dispatch_mouse(s, "mouseMoved", sx, sy, "none", 0, 0, 0, 0); e != .None {
		return e
	}
	mouse_down := false
	last_x, last_y := sx, sy
	defer if mouse_down {
		_ = dispatch_mouse(s, "mouseReleased", last_x, last_y, btn_name, 1, 0, 0, 0)
	}
	if e := dispatch_mouse(s, "mousePressed", sx, sy, btn_name, 1, 0, 0, btn_mask); e != .None {
		return e
	}
	mouse_down = true

	for step_i in 1 ..= num_steps {
		frac := f64(step_i) / f64(num_steps)
		ix := sx + (ex - sx) * frac
		iy := sy + (ey - sy) * frac
		time.sleep(15 * time.Millisecond)
		if e := dispatch_mouse(s, "mouseMoved", ix, iy, btn_name, 0, 0, 0, btn_mask); e != .None {
			return e
		}
		last_x, last_y = ix, iy
	}
	time.sleep(15 * time.Millisecond)
	mouse_down = false
	return dispatch_mouse(s, "mouseReleased", ex, ey, btn_name, 1, 0, 0, 0)
}

// Smooth real-CDP Drag & Drop (supports both HTML5 DnD dragstart/dragover/drop AND pointer-event
// drag libraries like dnd-kit / SortableJS via interpolated mouseMoved steps with button mask!).
drag_and_drop :: proc(
	s: ^Session,
	src_selector: string,
	dst_selector: string,
	timeout_ms: int = 0,
	opts: Drag_Options = {},
) -> Driver_Error {
	if s == nil || len(src_selector) == 0 || len(dst_selector) == 0 {
		return .Invalid_Argument
	}
	clear_session_error(s)
	if opts.steps < 0 || opts.steps > MAX_DRAG_STEPS {
		set_session_error(s, "drag steps must be in 1..200")
		return .Invalid_Argument
	}

	src_tgt, serr := wait_actionable(
		s,
		src_selector,
		Actionability_Req{
			need_visible  = true,
			need_scroll   = true,
			need_stable   = true,
			need_hit_test = true,
		},
		timeout_ms,
	)
	sx, sy := src_tgt.x, src_tgt.y
	release_step_objects_on(s, src_tgt.owner_session_id)
	action_target_destroy(&src_tgt)
	if serr != .None {
		return serr
	}

	dst_tgt, derr := wait_actionable(
		s,
		dst_selector,
		Actionability_Req{
			need_visible  = true,
			need_scroll   = true,
			need_stable   = true,
			need_hit_test = true,
		},
		timeout_ms,
	)
	dx, dy := dst_tgt.x, dst_tgt.y
	release_step_objects_on(s, dst_tgt.owner_session_id)
	action_target_destroy(&dst_tgt)
	if derr != .None {
		return derr
	}

	// Re-read source viewport position without scrolling in case dst scroll shifted the page.
	src2, s2err := wait_actionable(
		s,
		src_selector,
		Actionability_Req{need_visible = true, need_scroll = false, need_stable = false},
		500,
	)
	if s2err != .None {
		release_step_objects_on(s, src2.owner_session_id)
		action_target_destroy(&src2)
		return s2err
	}
	sx, sy = src2.x, src2.y
	release_step_objects_on(s, src2.owner_session_id)
	action_target_destroy(&src2)

	vw := f64(s.viewport_width if s.viewport_width > 0 else 1280)
	vh := f64(s.viewport_height if s.viewport_height > 0 else 720)
	in_viewport :: proc "contextless" (x, y, w, h: f64) -> bool {
		return x >= 0 && x <= w && y >= 0 && y <= h
	}
	if !in_viewport(sx, sy, vw, vh) {
		// Try scrolling back to source and re-reading dst without scrolling.
		src3, s3err := wait_actionable(
			s,
			src_selector,
			Actionability_Req{need_visible = true, need_scroll = true, need_stable = false, need_hit_test = true},
			500,
		)
		if s3err != .None {
			release_step_objects_on(s, src3.owner_session_id)
			action_target_destroy(&src3)
			return s3err
		}
		sx, sy = src3.x, src3.y
		release_step_objects_on(s, src3.owner_session_id)
		action_target_destroy(&src3)

		dst2, d2err := wait_actionable(
			s,
			dst_selector,
			Actionability_Req{need_visible = true, need_scroll = false, need_stable = false},
			500,
		)
		if d2err != .None {
			release_step_objects_on(s, dst2.owner_session_id)
			action_target_destroy(&dst2)
			return d2err
		}
		dx, dy = dst2.x, dst2.y
		release_step_objects_on(s, dst2.owner_session_id)
		action_target_destroy(&dst2)

		if !in_viewport(sx, sy, vw, vh) || !in_viewport(dx, dy, vw, vh) {
			msg := fmt.aprintf(
				"drag source %q (%.1f, %.1f) and target %q (%.1f, %.1f) cannot both fit in viewport %.0fx%.0f",
				src_selector,
				sx,
				sy,
				dst_selector,
				dx,
				dy,
				vw,
				vh,
				allocator = s.allocator,
			)
			set_session_error(s, msg)
			delete(msg, s.allocator)
			return .Not_Actionable
		}
	}

	eff_steps := opts.steps if opts.steps > 0 else DEFAULT_DRAG_STEPS
	return dispatch_drag_motion(s, sx, sy, dx, dy, opts.button, eff_steps)
}

// Smooth relative-offset real-CDP Drag starting from an element's actionable center by (dx, dy) CSS px.
// Ideal for 3D WebGL/Three.js OrbitControls, canvas pans, sliders, and splitters without a drop target.
drag_by_offset :: proc(
	s: ^Session,
	selector: string,
	dx: f64,
	dy: f64,
	timeout_ms: int = 0,
	opts: Drag_Options = {},
) -> Driver_Error {
	if s == nil || len(selector) == 0 {
		return .Invalid_Argument
	}
	clear_session_error(s)
	if math.is_nan(dx) || math.is_inf(dx) || math.is_nan(dy) || math.is_inf(dy) {
		set_session_error(s, "drag offset dx/dy must be finite numbers")
		return .Invalid_Argument
	}
	if dx == 0 && dy == 0 {
		set_session_error(s, "drag requires at least one non-zero dx or dy")
		return .Invalid_Argument
	}
	if math.abs(dx) > MAX_DRAG_OFFSET_PX || math.abs(dy) > MAX_DRAG_OFFSET_PX {
		set_session_error(s, "drag offset dx/dy exceeds maximum range (+/-100000 px)")
		return .Invalid_Argument
	}
	if opts.steps < 0 || opts.steps > MAX_DRAG_STEPS {
		set_session_error(s, "drag steps must be in 1..200")
		return .Invalid_Argument
	}

	src_tgt, serr := wait_actionable(
		s,
		selector,
		Actionability_Req{
			need_visible  = true,
			need_scroll   = true,
			need_stable   = true,
			need_hit_test = true,
		},
		timeout_ms,
	)
	sx, sy := src_tgt.x, src_tgt.y
	release_step_objects_on(s, src_tgt.owner_session_id)
	action_target_destroy(&src_tgt)
	if serr != .None {
		return serr
	}

	eff_steps := opts.steps if opts.steps > 0 else DEFAULT_REL_DRAG_STEPS
	return dispatch_drag_motion(s, sx, sy, sx + dx, sy + dy, opts.button, eff_steps)
}

@(private = "file")
focus_and_select :: proc(s: ^Session, owner_session_id: string, object_id: string, select_all: bool) -> Driver_Error {
	target_sid := owner_session_id if len(owner_session_id) > 0 else s.session_id
	w: cdp.JSON_Writer
	if cdp.jw_init(&w, len(JS_FOCUS_AND_SELECT_FN) + 192, s.allocator) != .None {
		return .Alloc_Failed
	}
	defer cdp.jw_destroy(&w)
	cdp.jw_begin_object(&w)
	cdp.jw_kv_string(&w, "objectId", object_id)
	cdp.jw_kv_string(&w, "functionDeclaration", JS_FOCUS_AND_SELECT_FN)
	cdp.jw_key(&w, "arguments")
	cdp.jw_begin_array(&w)
	cdp.jw_begin_object(&w)
	cdp.jw_kv_bool(&w, "value", select_all)
	cdp.jw_end_object(&w)
	cdp.jw_end_array(&w)
	cdp.jw_kv_bool(&w, "returnByValue", true)
	cdp.jw_end_object(&w)

	res, err := cdp.call(s.cdp, target_sid, "Runtime.callFunctionOn", cdp.jw_string(&w), 5000, s.allocator)
	defer cdp.call_result_destroy(&res)
	if err != .None || !res.ok {
		return .CDP_Failed
	}
	return .None
}

@(private = "file")
dispatch_change_event :: proc(s: ^Session, owner_session_id: string, object_id: string) {
	target_sid := owner_session_id if len(owner_session_id) > 0 else s.session_id
	w: cdp.JSON_Writer
	if cdp.jw_init(&w, len(JS_DISPATCH_CHANGE_FN) + 128, s.allocator) != .None {
		return
	}
	defer cdp.jw_destroy(&w)
	cdp.jw_begin_object(&w)
	cdp.jw_kv_string(&w, "objectId", object_id)
	cdp.jw_kv_string(&w, "functionDeclaration", JS_DISPATCH_CHANGE_FN)
	cdp.jw_kv_bool(&w, "returnByValue", true)
	cdp.jw_end_object(&w)
	res, _ := cdp.call(s.cdp, target_sid, "Runtime.callFunctionOn", cdp.jw_string(&w), 3000, s.allocator)
	cdp.call_result_destroy(&res)
}

@(private = "file")
set_special_input_value :: proc(s: ^Session, owner_session_id: string, object_id: string, value: string) -> Driver_Error {
	target_sid := owner_session_id if len(owner_session_id) > 0 else s.session_id
	w: cdp.JSON_Writer
	if cdp.jw_init(&w, len(JS_SET_SPECIAL_VALUE_FN) + len(value) + 128, s.allocator) != .None {
		return .Alloc_Failed
	}
	defer cdp.jw_destroy(&w)
	cdp.jw_begin_object(&w)
	cdp.jw_kv_string(&w, "objectId", object_id)
	cdp.jw_kv_string(&w, "functionDeclaration", JS_SET_SPECIAL_VALUE_FN)
	cdp.jw_key(&w, "arguments")
	cdp.jw_begin_array(&w)
	cdp.jw_begin_object(&w)
	cdp.jw_kv_string(&w, "value", value)
	cdp.jw_end_object(&w)
	cdp.jw_end_array(&w)
	cdp.jw_kv_bool(&w, "returnByValue", true)
	cdp.jw_end_object(&w)

	res, err := cdp.call(s.cdp, target_sid, "Runtime.callFunctionOn", cdp.jw_string(&w), 5000, s.allocator)
	defer cdp.call_result_destroy(&res)
	if err != .None || !res.ok {
		return .CDP_Failed
	}
	return .None
}

// B-P0-10: Controlled-input safe `fill` (React/Svelte/Vue/contenteditable/date/range + OOPIFs):
//   - Special inputs (`date`/`time`/`color`/`range`): native prototype value setter + input + change.
//   - Text/textarea/contenteditable: focus -> native select-all -> Backspace (if `""`) or
//     Input.insertText (replaces selection atomically via real browser editing pipeline!) -> change.
fill :: proc(s: ^Session, locator_str: string, value: string, timeout_ms: int = 0) -> Driver_Error {
	tgt, err := wait_actionable(
		s,
		locator_str,
		Actionability_Req{
			need_visible  = true,
			need_scroll   = true,
			need_stable   = true,
			need_enabled  = true,
			need_editable = true,
			need_hit_test = true,
		},
		timeout_ms,
	)
	defer {
		release_step_objects_on(s, tgt.owner_session_id)
		action_target_destroy(&tgt)
	}
	if err != .None {
		return err
	}

	if tgt.special_value_input {
		return set_special_input_value(s, tgt.owner_session_id, tgt.object_id, value)
	}

	// For Cross-Origin OOPIF inputs, first click at top-level coords so Blink transfers keyboard focus to the OOPIF!
	if tgt.owner_session_id != s.session_id {
		_ = dispatch_mouse(s, "mouseMoved", tgt.x, tgt.y)
		_ = dispatch_mouse(s, "mousePressed", tgt.x, tgt.y, "left", 1)
		_ = dispatch_mouse(s, "mouseReleased", tgt.x, tgt.y, "left", 1)
	}

	if ferr := focus_and_select(s, tgt.owner_session_id, tgt.object_id, true); ferr != .None {
		return ferr
	}

	if len(value) == 0 {
		// Delete selected text via real CDP Backspace so React/Svelte controlled inputs fire native input!
		if bs, ok := lookup_key_spec("Backspace"); ok {
			if e := dispatch_key(s, "rawKeyDown", bs, 0); e != .None {
				return e
			}
			if e := dispatch_key(s, "keyUp", bs, 0); e != .None {
				return e
			}
		}
		dispatch_change_event(s, tgt.owner_session_id, tgt.object_id)
		return .None
	}

	if ierr := dispatch_insert_text(s, value); ierr != .None {
		return ierr
	}
	dispatch_change_event(s, tgt.owner_session_id, tgt.object_id)
	return .None
}

// B-P0-3: Iterate full UTF-8 runes (never slicing multibyte German umlauts or emoji byte-by-byte!).
type_text :: proc(
	s: ^Session,
	locator_str: string,
	text: string,
	delay_ms: int = 0,
	timeout_ms: int = 0,
) -> Driver_Error {
	tgt, err := wait_actionable(
		s,
		locator_str,
		Actionability_Req{
			need_visible  = true,
			need_scroll   = true,
			need_stable   = true,
			need_enabled  = true,
			need_editable = true,
		},
		timeout_ms,
	)
	defer {
		release_step_objects_on(s, tgt.owner_session_id)
		action_target_destroy(&tgt)
	}
	if err != .None {
		return err
	}
	if tgt.owner_session_id != s.session_id {
		_ = dispatch_mouse(s, "mouseMoved", tgt.x, tgt.y)
		_ = dispatch_mouse(s, "mousePressed", tgt.x, tgt.y, "left", 1)
		_ = dispatch_mouse(s, "mouseReleased", tgt.x, tgt.y, "left", 1)
	}
	if ferr := focus_and_select(s, tgt.owner_session_id, tgt.object_id, false); ferr != .None {
		return ferr
	}

	for r in text {
		enc_bytes, width := utf8.encode_rune(r)
		rune_str := string(enc_bytes[:width])
		if r < 128 {
			if spec, ok := lookup_key_spec(rune_str); ok {
				mods := MOD_SHIFT if spec.need_shift else i64(0)
				if e := dispatch_key(s, "keyDown", spec, mods); e != .None {
					return e
				}
				if e := dispatch_key(s, "keyUp", spec, mods); e != .None {
					return e
				}
			} else {
				if e := dispatch_insert_text(s, rune_str); e != .None {
					return e
				}
			}
		} else {
			if e := dispatch_insert_text(s, rune_str); e != .None {
				return e
			}
		}
		if delay_ms > 0 {
			time.sleep(time.Duration(delay_ms) * time.Millisecond)
		}
	}
	return .None
}

press :: proc(
	s: ^Session,
	key_chord: string,
	locator_str: string = "",
	timeout_ms: int = 0,
) -> Driver_Error {
	chord, ok := parse_key_chord(key_chord)
	if !ok {
		msg := fmt.aprintf("invalid key chord: %q", key_chord, allocator = s.allocator)
		set_session_error(s, msg)
		delete(msg, s.allocator)
		return .Invalid_Argument
	}
	if len(locator_str) > 0 {
		tgt, err := wait_actionable(
			s,
			locator_str,
			Actionability_Req{
				need_visible = true,
				need_scroll  = true,
				need_enabled = true,
			},
			timeout_ms,
		)
		defer {
			release_step_objects_on(s, tgt.owner_session_id)
			action_target_destroy(&tgt)
		}
		if err != .None {
			return err
		}
		if tgt.owner_session_id != s.session_id {
			_ = dispatch_mouse(s, "mouseMoved", tgt.x, tgt.y)
			_ = dispatch_mouse(s, "mousePressed", tgt.x, tgt.y, "left", 1)
			_ = dispatch_mouse(s, "mouseReleased", tgt.x, tgt.y, "left", 1)
		}
		if ferr := focus_and_select(s, tgt.owner_session_id, tgt.object_id, false); ferr != .None {
			return ferr
		}
	}

	// B-P1-9: Incrementally update active modifier bitmask during press/release.
	cur_mods: i64 = 0
	if (chord.modifiers & MOD_CTRL) != 0 {
		cur_mods |= MOD_CTRL
		if sp, mok := lookup_key_spec("Control"); mok {
			_ = dispatch_key(s, "rawKeyDown", sp, cur_mods)
		}
	}
	if (chord.modifiers & MOD_SHIFT) != 0 {
		cur_mods |= MOD_SHIFT
		if sp, mok := lookup_key_spec("Shift"); mok {
			_ = dispatch_key(s, "rawKeyDown", sp, cur_mods)
		}
	}
	if (chord.modifiers & MOD_ALT) != 0 {
		cur_mods |= MOD_ALT
		if sp, mok := lookup_key_spec("Alt"); mok {
			_ = dispatch_key(s, "rawKeyDown", sp, cur_mods)
		}
	}
	if (chord.modifiers & MOD_META) != 0 {
		cur_mods |= MOD_META
		if sp, mok := lookup_key_spec("Meta"); mok {
			_ = dispatch_key(s, "rawKeyDown", sp, cur_mods)
		}
	}

	ev_down := "keyDown" if (len(chord.spec.text) > 0 && (cur_mods & (MOD_CTRL | MOD_ALT | MOD_META)) == 0) else "rawKeyDown"
	err := dispatch_key(s, ev_down, chord.spec, cur_mods)
	if err == .None {
		err = dispatch_key(s, "keyUp", chord.spec, cur_mods)
	}

	if (chord.modifiers & MOD_META) != 0 {
		cur_mods &~= MOD_META
		if sp, mok := lookup_key_spec("Meta"); mok {
			_ = dispatch_key(s, "keyUp", sp, cur_mods)
		}
	}
	if (chord.modifiers & MOD_ALT) != 0 {
		cur_mods &~= MOD_ALT
		if sp, mok := lookup_key_spec("Alt"); mok {
			_ = dispatch_key(s, "keyUp", sp, cur_mods)
		}
	}
	if (chord.modifiers & MOD_SHIFT) != 0 {
		cur_mods &~= MOD_SHIFT
		if sp, mok := lookup_key_spec("Shift"); mok {
			_ = dispatch_key(s, "keyUp", sp, cur_mods)
		}
	}
	if (chord.modifiers & MOD_CTRL) != 0 {
		cur_mods &~= MOD_CTRL
		if sp, mok := lookup_key_spec("Control"); mok {
			_ = dispatch_key(s, "keyUp", sp, cur_mods)
		}
	}
	return err
}

select_option :: proc(
	s: ^Session,
	locator_str: string,
	value: string,
	timeout_ms: int = 0,
) -> Driver_Error {
	tgt, err := wait_actionable(
		s,
		locator_str,
		Actionability_Req{
			need_visible = true,
			need_scroll  = true,
			need_stable  = true,
			need_enabled = true,
		},
		timeout_ms,
	)
	defer {
		release_step_objects_on(s, tgt.owner_session_id)
		action_target_destroy(&tgt)
	}
	if err != .None {
		return err
	}

	w: cdp.JSON_Writer
	if cdp.jw_init(&w, len(JS_SELECT_OPTION_FN) + len(value) + 128, s.allocator) != .None {
		return .Alloc_Failed
	}
	defer cdp.jw_destroy(&w)
	cdp.jw_begin_object(&w)
	cdp.jw_kv_string(&w, "objectId", tgt.object_id)
	cdp.jw_kv_string(&w, "functionDeclaration", JS_SELECT_OPTION_FN)
	cdp.jw_key(&w, "arguments")
	cdp.jw_begin_array(&w)
	cdp.jw_begin_object(&w)
	cdp.jw_kv_string(&w, "value", value)
	cdp.jw_end_object(&w)
	cdp.jw_end_array(&w)
	cdp.jw_kv_bool(&w, "returnByValue", true)
	cdp.jw_end_object(&w)

	target_sid := tgt.owner_session_id if len(tgt.owner_session_id) > 0 else s.session_id
	res, cerr := cdp.call(s.cdp, target_sid, "Runtime.callFunctionOn", cdp.jw_string(&w), 5000, s.allocator)
	defer cdp.call_result_destroy(&res)
	if cerr != .None || !res.ok {
		return .CDP_Failed
	}

	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 512 * 1024}) != nil {
		return .Alloc_Failed
	}
	defer arena.destroy(&a)
	status := ""
	if obj, ok := cdp.parse_result_object(&a, res.raw_frame); ok {
		if ro, rok := json.object_get_object(obj, "result"); rok {
			status, _ = json.object_get_string(ro, "value")
		}
	}
	switch status {
	case "ok":
		return .None
	case "disabled":
		msg := fmt.aprintf("option %q on %q is disabled", value, locator_str, allocator = s.allocator)
		set_session_error(s, msg)
		delete(msg, s.allocator)
		return .Not_Enabled
	case "not_select":
		msg := fmt.aprintf("element %q is not a <select>", locator_str, allocator = s.allocator)
		set_session_error(s, msg)
		delete(msg, s.allocator)
		return .Invalid_Argument
	}
	msg := fmt.aprintf("option %q not found on %q", value, locator_str, allocator = s.allocator)
	set_session_error(s, msg)
	delete(msg, s.allocator)
	return .Element_Not_Found
}

check :: proc(s: ^Session, locator_str: string, timeout_ms: int = 0) -> Driver_Error {
	tgt, err := wait_actionable(
		s,
		locator_str,
		Actionability_Req{
			need_visible  = true,
			need_scroll   = true,
			need_stable   = true,
			need_enabled  = true,
			need_hit_test = true,
		},
		timeout_ms,
	)
	already := tgt.checked
	cx, cy := tgt.x, tgt.y
	release_step_objects_on(s, tgt.owner_session_id)
	action_target_destroy(&tgt)
	if err != .None {
		return err
	}
	if already {
		return .None
	}
	if e := dispatch_mouse(s, "mousePressed", cx, cy, "left", 1); e != .None {
		return e
	}
	return dispatch_mouse(s, "mouseReleased", cx, cy, "left", 1)
}

uncheck :: proc(s: ^Session, locator_str: string, timeout_ms: int = 0) -> Driver_Error {
	tgt, err := wait_actionable(
		s,
		locator_str,
		Actionability_Req{
			need_visible  = true,
			need_scroll   = true,
			need_stable   = true,
			need_enabled  = true,
			need_hit_test = true,
		},
		timeout_ms,
	)
	already := tgt.checked
	cx, cy := tgt.x, tgt.y
	release_step_objects_on(s, tgt.owner_session_id)
	action_target_destroy(&tgt)
	if err != .None {
		return err
	}
	if !already {
		return .None
	}
	if e := dispatch_mouse(s, "mousePressed", cx, cy, "left", 1); e != .None {
		return e
	}
	return dispatch_mouse(s, "mouseReleased", cx, cy, "left", 1)
}

@(private = "file")
lexical_abs_clean :: proc(p: string, allocator: mem.Allocator) -> (string, Driver_Error) {
	if filepath.is_abs(p) {
		cleaned, err := filepath.clean(p, allocator)
		if err != .None {
			return "", .Alloc_Failed
		}
		return cleaned, .None
	}
	cwd, cerr := os.get_working_directory(allocator)
	if cerr != nil {
		return "", .IO_Error
	}
	defer delete(cwd, allocator)
	joined, jerr := filepath.join({cwd, p}, allocator)
	if jerr != .None {
		return "", .Alloc_Failed
	}
	defer delete(joined, allocator)
	cleaned, cl_err := filepath.clean(joined, allocator)
	if cl_err != .None {
		return "", .Alloc_Failed
	}
	return cleaned, .None
}

@(private = "file")
resolve_realpath_if_exists :: proc(p: string, allocator: mem.Allocator) -> (string, bool) {
	pc, err := strings.clone_to_cstring(p, allocator)
	if err != .None {
		return "", false
	}
	defer delete(pc, allocator)
	buf: [4096]u8
	res := posix.realpath(pc, &buf[0])
	if res == nil {
		return "", false
	}
	cloned, cerr := strings.clone(string(res), allocator)
	return cloned, cerr == .None
}

@(private)
is_symlink_lstat :: proc(p: string, allocator: mem.Allocator) -> bool {
	pc, err := strings.clone_to_cstring(p, allocator)
	if err != .None {
		return false
	}
	defer delete(pc, allocator)
	st: posix.stat_t
	if posix.lstat(pc, &st) != .OK {
		return false
	}
	return posix.S_ISLNK(st.st_mode)
}

@(private = "file")
is_path_within_root :: proc "contextless" (cand, root: string) -> bool {
	if cand == root {
		return true
	}
	if root == "/" {
		return len(cand) > 0 && cand[0] == '/'
	}
	return len(cand) > len(root) && cand[:len(root)] == root && cand[len(root)] == '/'
}

// B-P0-4: Symlink-safe canonical workspace confinement via `posix.realpath`!
//   - Canonicalizes `workspace_root` (with realpath when existing on disk, else lexical clean).
//   - If `candidate` exists on disk, canonicalizes it with `posix.realpath` (catches symlink escapes!).
//   - If `candidate` does NOT exist yet (e.g. screenshot output), rejects dangling leaf symlinks and
//     canonicalizes the deepest existing ancestor via `posix.realpath` before checking containment!
@(require_results)
confine_path_to_workspace :: proc(
	workspace_root: string,
	candidate: string,
	allocator: mem.Allocator,
) -> (string, Driver_Error) {
	if len(candidate) == 0 {
		return "", .Invalid_Argument
	}
	root := workspace_root
	owns_root := false
	if len(root) == 0 {
		cwd, cerr := os.get_working_directory(allocator)
		if cerr != nil {
			return "", .IO_Error
		}
		root = cwd
		owns_root = true
	}
	defer if owns_root {
		delete(root, allocator)
	}

	lex_root, rerr := lexical_abs_clean(root, allocator)
	if rerr != .None {
		return "", rerr
	}
	defer delete(lex_root, allocator)

	canon_root := lex_root
	owns_canon_root := false
	if rp, ok := resolve_realpath_if_exists(lex_root, allocator); ok {
		canon_root = rp
		owns_canon_root = true
	}
	defer if owns_canon_root {
		delete(canon_root, allocator)
	}

	joined := candidate
	owns_joined := false
	if !filepath.is_abs(candidate) {
		j, jerr := filepath.join({canon_root, candidate}, allocator)
		if jerr != .None {
			return "", .Alloc_Failed
		}
		joined = j
		owns_joined = true
	}
	defer if owns_joined {
		delete(joined, allocator)
	}

	lex_cand, cerr := lexical_abs_clean(joined, allocator)
	if cerr != .None {
		return "", cerr
	}

	// Lexical check first (blocks `..` escapes even when directories don't exist yet).
	if !is_path_within_root(lex_cand, canon_root) && !is_path_within_root(lex_cand, lex_root) {
		delete(lex_cand, allocator)
		return "", .Path_Escape
	}

	// Reject dangling symlink at target leaf.
	if is_symlink_lstat(lex_cand, allocator) {
		if rp, ok := resolve_realpath_if_exists(lex_cand, allocator); ok {
			delete(lex_cand, allocator)
			if !is_path_within_root(rp, canon_root) {
				delete(rp, allocator)
				return "", .Path_Escape
			}
			return rp, .None
		}
		// Dangling symlink -> fail closed!
		delete(lex_cand, allocator)
		return "", .Path_Escape
	}

	// If target exists on disk, canonicalize full path via realpath.
	if rp, ok := resolve_realpath_if_exists(lex_cand, allocator); ok {
		delete(lex_cand, allocator)
		if !is_path_within_root(rp, canon_root) {
			delete(rp, allocator)
			return "", .Path_Escape
		}
		return rp, .None
	}

	// Target doesn't exist yet: walk up to deepest existing ancestor and verify neither a
	// dangling intermediate symlink nor an existing ancestor realpath escapes `canon_root`!
	probe := lex_cand
	for len(probe) > 1 {
		parent := filepath.dir(probe)
		if parent == probe || len(parent) == 0 {
			break
		}
		if is_symlink_lstat(parent, allocator) {
			if rp, ok := resolve_realpath_if_exists(parent, allocator); ok {
				within := is_path_within_root(rp, canon_root)
				delete(rp, allocator)
				if !within {
					delete(lex_cand, allocator)
					return "", .Path_Escape
				}
				break
			}
			// Dangling intermediate symlink -> fail closed!
			delete(lex_cand, allocator)
			return "", .Path_Escape
		}
		if rp, ok := resolve_realpath_if_exists(parent, allocator); ok {
			// Ensure parent realpath is strictly inside canon_root (or if root itself doesn't exist, matches lexical).
			if owns_canon_root && !is_path_within_root(rp, canon_root) {
				delete(rp, allocator)
				delete(lex_cand, allocator)
				return "", .Path_Escape
			}
			delete(rp, allocator)
			break
		}
		probe = parent
	}

	return lex_cand, .None
}

// Workspace-confined file upload via DOM.setFileInputFiles.
upload :: proc(
	s: ^Session,
	locator_str: string,
	files: []string,
	timeout_ms: int = 0,
) -> Driver_Error {
	if s == nil || len(files) == 0 {
		return .Invalid_Argument
	}
	clear_session_error(s)
	resolved, merr := make([dynamic]string, 0, len(files), s.allocator)
	if merr != .None {
		return .Alloc_Failed
	}
	defer {
		for p in resolved {
			delete(p, s.allocator)
		}
		delete(resolved)
	}

	for f in files {
		confined, cerr := confine_path_to_workspace(s.workspace_root, f, s.allocator)
		if cerr != .None {
			msg := fmt.aprintf("upload path %q escapes workspace root", f, allocator = s.allocator)
			set_session_error(s, msg)
			delete(msg, s.allocator)
			return cerr
		}
		if !os.is_file(confined) {
			delete(confined, s.allocator)
			return .IO_Error
		}
		_, _ = append(&resolved, confined)
	}

	tgt, err := wait_actionable(
		s,
		locator_str,
		Actionability_Req{need_visible = false, need_scroll = false},
		timeout_ms,
	)
	defer {
		release_step_objects_on(s, tgt.owner_session_id)
		action_target_destroy(&tgt)
	}
	if err != .None {
		return err
	}

	w: cdp.JSON_Writer
	if cdp.jw_init(&w, 256, s.allocator) != .None {
		return .Alloc_Failed
	}
	defer cdp.jw_destroy(&w)
	cdp.jw_begin_object(&w)
	cdp.jw_kv_string(&w, "objectId", tgt.object_id)
	cdp.jw_key(&w, "files")
	cdp.jw_begin_array(&w)
	for p in resolved {
		cdp.jw_string_val(&w, p)
	}
	cdp.jw_end_array(&w)
	cdp.jw_end_object(&w)

	target_sid := tgt.owner_session_id if len(tgt.owner_session_id) > 0 else s.session_id
	res, cerr := cdp.call(s.cdp, target_sid, "DOM.setFileInputFiles", cdp.jw_string(&w), 5000, s.allocator)
	defer cdp.call_result_destroy(&res)
	if cerr != .None || !res.ok {
		set_session_error(s, res.remote_error_msg)
		return .CDP_Failed
	}
	return .None
}

scroll :: proc(
	s: ^Session,
	dx, dy: f64,
	locator_str: string = "",
	timeout_ms: int = 0,
) -> Driver_Error {
	if s == nil {
		return .Invalid_Argument
	}
	clear_session_error(s)
	cx := f64(s.viewport_width) / 2.0
	cy := f64(s.viewport_height) / 2.0
	if len(locator_str) > 0 {
		tgt, err := wait_actionable(
			s,
			locator_str,
			Actionability_Req{need_visible = true, need_scroll = true},
			timeout_ms,
		)
		defer {
			release_step_objects_on(s, tgt.owner_session_id)
			action_target_destroy(&tgt)
		}
		if err != .None {
			return err
		}
		cx = tgt.x
		cy = tgt.y
	}
	return dispatch_mouse(s, "mouseWheel", cx, cy, "none", 0, dx, dy)
}

dialog :: proc(
	s: ^Session,
	accept: bool,
	prompt_text: string = "",
	has_prompt_text: bool = false,
) {
	if s == nil || s.cdp == nil {
		return
	}
	cdp.session_set_next_dialog(s.cdp, s.session_id, accept, prompt_text, has_prompt_text)
}
