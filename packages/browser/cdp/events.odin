#+vet explicit-allocators
package browser_cdp

import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"
import json "../../json"

@(private)
session_telemetry_create :: proc(allocator: mem.Allocator) -> ^Session_Telemetry {
	tel, err := new(Session_Telemetry, allocator)
	if err != .None {
		return nil
	}
	inflight, merr := make(map[string]Inflight_Request, 32, allocator)
	if merr != .None {
		free(tel, allocator)
		return nil
	}
	sheets, serr := make(map[string]Style_Sheet_Meta, 16, allocator)
	if serr != .None {
		delete(inflight)
		free(tel, allocator)
		return nil
	}
	tel.allocator = allocator
	tel.ref_count = 1 // Initial reference held by `Client.sessions` map.
	tel.inflight_requests = inflight
	tel.style_sheets = sheets
	tel.last_network_ns = time.tick_now()._nsec
	tel.dialog_policy = .Auto_Dismiss
	return tel
}

@(private)
session_telemetry_destroy :: proc(tel: ^Session_Telemetry) {
	if tel == nil {
		return
	}
	a := tel.allocator
	for i in 0 ..< tel.console_count {
		delete(tel.console_ring[i].level, a)
		delete(tel.console_ring[i].text, a)
		delete(tel.console_ring[i].source, a)
		delete(tel.console_ring[i].url, a)
	}
	for i in 0 ..< tel.exception_count {
		delete(tel.exception_ring[i].text, a)
		delete(tel.exception_ring[i].url, a)
	}
	for i in 0 ..< tel.network_count {
		delete(tel.network_ring[i].request_id, a)
		delete(tel.network_ring[i].method, a)
		delete(tel.network_ring[i].url, a)
		delete(tel.network_ring[i].resource_type, a)
		delete(tel.network_ring[i].error_text, a)
	}
	for i in 0 ..< tel.dialog_count {
		delete(tel.dialog_ring[i].dialog_type, a)
		delete(tel.dialog_ring[i].message, a)
		delete(tel.dialog_ring[i].default_prompt, a)
	}
	for k, v in tel.inflight_requests {
		delete(k, a)
		delete(v.frame_id, a)
	}
	delete(tel.inflight_requests)
	for k, &v in tel.style_sheets {
		delete(k, a)
		style_sheet_meta_destroy(&v, a)
	}
	delete(tel.style_sheets)
	delete(tel.main_frame_id, a)
	if len(tel.next_dialog_prompt) > 0 {
		delete(tel.next_dialog_prompt, a)
	}
	free(tel, a)
}

@(private = "file")
clear_session_style_sheets :: proc(tel: ^Session_Telemetry) {
	for k, &v in tel.style_sheets {
		delete(k, tel.allocator)
		style_sheet_meta_destroy(&v, tel.allocator)
	}
	clear(&tel.style_sheets)
}

// Thread-safe lookup of a stylesheet header tracked for `session_id` via `CSS.styleSheetAdded`.
// Caller owns returned strings and MUST call `style_sheet_meta_destroy(&meta, allocator)`.
@(require_results)
session_stylesheet_lookup :: proc(
	c: ^Client,
	session_id: string,
	style_sheet_id: string,
	allocator: mem.Allocator,
) -> (Style_Sheet_Meta, bool) {
	if c == nil || len(style_sheet_id) == 0 {
		return {}, false
	}
	tel := session_telemetry_acquire(c, session_id, false)
	if tel == nil {
		return {}, false
	}
	defer session_telemetry_release(c, tel)

	sync.mutex_lock(&tel.mu)
	defer sync.mutex_unlock(&tel.mu)

	src, ok := tel.style_sheets[style_sheet_id]
	if !ok {
		return {}, false
	}
	id_c, _ := strings.clone(src.style_sheet_id, allocator)
	url_c, _ := strings.clone(src.source_url, allocator)
	org_c, _ := strings.clone(src.origin, allocator)
	ttl_c, _ := strings.clone(src.title, allocator)
	return Style_Sheet_Meta{
		style_sheet_id = id_c,
		source_url     = url_c,
		origin         = org_c,
		title          = ttl_c,
		start_line     = src.start_line,
		start_column   = src.start_column,
		is_inline      = src.is_inline,
		has_source_url = src.has_source_url,
	}, true
}

// Acquire a refcounted handle to `Session_Telemetry` (returns nil if session was already removed).
// Every non-nil return MUST be paired with `session_telemetry_release(c, tel)`!
@(private)
session_telemetry_acquire :: proc(
	c: ^Client,
	session_id: string,
	create_if_missing: bool = true,
) -> ^Session_Telemetry {
	if c == nil {
		return nil
	}
	sync.mutex_lock(&c.sessions_mu)
	defer sync.mutex_unlock(&c.sessions_mu)

	if _, was_removed := c.removed_sessions[session_id]; was_removed {
		return nil
	}
	if tel, ok := c.sessions[session_id]; ok {
		tel.ref_count += 1
		return tel
	}
	if !create_if_missing {
		return nil
	}
	tel := session_telemetry_create(c.allocator)
	if tel == nil {
		return nil
	}
	key_copy, err := strings.clone(session_id, c.allocator)
	if err != .None {
		session_telemetry_destroy(tel)
		return nil
	}
	c.sessions[key_copy] = tel
	tel.ref_count += 1 // Caller's acquired reference (map holds 1, caller holds 1).
	return tel
}

@(private)
session_telemetry_release :: proc(c: ^Client, tel: ^Session_Telemetry) {
	if c == nil || tel == nil {
		return
	}
	should_free := false
	sync.mutex_lock(&c.sessions_mu)
	tel.ref_count -= 1
	if tel.ref_count == 0 && tel.removed {
		should_free = true
	}
	sync.mutex_unlock(&c.sessions_mu)

	if should_free {
		session_telemetry_destroy(tel)
	}
}

// Explicitly register a session's telemetry bucket (removes it from removed_sessions if reused).
session_telemetry_register :: proc(c: ^Client, session_id: string) {
	if c == nil {
		return
	}
	sync.mutex_lock(&c.sessions_mu)
	// Clear from removed_sessions if somehow reused.
	rem_key := ""
	rem_found := false
	for k in c.removed_sessions {
		if k == session_id {
			rem_key = k
			rem_found = true
			break
		}
	}
	if rem_found {
		delete_key(&c.removed_sessions, rem_key)
		delete(rem_key, c.allocator)
	}
	if _, ok := c.sessions[session_id]; !ok {
		tel := session_telemetry_create(c.allocator)
		if tel != nil {
			if kc, err := strings.clone(session_id, c.allocator); err == .None {
				c.sessions[kc] = tel
			} else {
				session_telemetry_destroy(tel)
			}
		}
	}
	sync.mutex_unlock(&c.sessions_mu)
}

@(private = "file")
CDP_MAP_CAP :: 2048

@(private = "file")
evict_oldest_target_locked :: proc(c: ^Client) {
	if len(c.targets) < CDP_MAP_CAP {
		return
	}
	oldest_k := ""
	oldest_seq: u64 = max(u64)
	found := false
	for k, v in c.targets {
		if !found || v.seq < oldest_seq {
			oldest_k = k
			oldest_seq = v.seq
			found = true
		}
	}
	if found {
		if ti, ok := c.targets[oldest_k]; ok {
			delete_key(&c.targets, oldest_k)
			delete(oldest_k, c.allocator)
			delete(ti.target_id, c.allocator)
			delete(ti.target_type, c.allocator)
			delete(ti.title, c.allocator)
			delete(ti.url, c.allocator)
			delete(ti.browser_context_id, c.allocator)
			delete(ti.opener_id, c.allocator)
		}
	}
}

@(private = "file")
evict_oldest_child_frame_locked :: proc(c: ^Client) {
	if len(c.child_frames) < CDP_MAP_CAP {
		return
	}
	oldest_k := ""
	oldest_seq: u64 = max(u64)
	found := false
	for k, v in c.child_frames {
		if !found || v.seq < oldest_seq {
			oldest_k = k
			oldest_seq = v.seq
			found = true
		}
	}
	if found {
		if cf, ok := c.child_frames[oldest_k]; ok {
			delete_key(&c.child_frames, oldest_k)
			delete(oldest_k, c.allocator)
			delete(cf.parent_session_id, c.allocator)
			delete(cf.session_id, c.allocator)
			delete(cf.target_id, c.allocator)
			delete(cf.url, c.allocator)
			delete(cf.title, c.allocator)
		}
	}
}

// Safely remove a session's telemetry without risking UAF against concurrent reader_loop events!
session_telemetry_remove :: proc(c: ^Client, session_id: string) {
	if c == nil {
		return
	}
	should_free := false
	tel_to_free: ^Session_Telemetry = nil

	sync.mutex_lock(&c.sessions_mu)
	if _, already := c.removed_sessions[session_id]; !already {
		for len(c.removed_sessions) >= CDP_MAP_CAP {
			evict_k := ""
			has_evict := false
			for k in c.removed_sessions {
				evict_k = k
				has_evict = true
				break
			}
			if !has_evict {
				break
			}
			delete_key(&c.removed_sessions, evict_k)
			delete(evict_k, c.allocator)
		}
		if rk, err := strings.clone(session_id, c.allocator); err == .None {
			c.removed_sessions[rk] = {}
		}
	}
	found_key := ""
	found := false
	tel: ^Session_Telemetry
	for k, v in c.sessions {
		if k == session_id {
			found_key = k
			tel = v
			found = true
			break
		}
	}
	if found {
		delete_key(&c.sessions, found_key)
		delete(found_key, c.allocator)
		tel.removed = true
		tel.ref_count -= 1 // Release map's reference.
		if tel.ref_count == 0 {
			should_free = true
			tel_to_free = tel
		}
	}
	sync.mutex_unlock(&c.sessions_mu)

	if should_free && tel_to_free != nil {
		session_telemetry_destroy(tel_to_free)
	}
}

session_set_dialog_policy :: proc(c: ^Client, session_id: string, policy: Dialog_Policy) {
	tel := session_telemetry_acquire(c, session_id)
	if tel == nil {
		return
	}
	defer session_telemetry_release(c, tel)
	sync.mutex_lock(&tel.mu)
	defer sync.mutex_unlock(&tel.mu)
	tel.dialog_policy = policy
}

session_set_next_dialog :: proc(
	c: ^Client,
	session_id: string,
	accept: bool,
	prompt_text: string = "",
	has_prompt_text: bool = false,
) {
	tel := session_telemetry_acquire(c, session_id)
	if tel == nil {
		return
	}
	defer session_telemetry_release(c, tel)
	sync.mutex_lock(&tel.mu)
	defer sync.mutex_unlock(&tel.mu)
	if len(tel.next_dialog_prompt) > 0 {
		delete(tel.next_dialog_prompt, tel.allocator)
		tel.next_dialog_prompt = ""
	}
	tel.has_next_dialog_action = true
	tel.next_dialog_accept = accept
	tel.has_next_dialog_prompt = has_prompt_text || len(prompt_text) > 0
	if len(prompt_text) > 0 {
		tel.next_dialog_prompt, _ = strings.clone(prompt_text, tel.allocator)
	}
}

session_reset_navigation_state :: proc(c: ^Client, session_id: string) {
	tel := session_telemetry_acquire(c, session_id)
	if tel == nil {
		return
	}
	defer session_telemetry_release(c, tel)
	sync.mutex_lock(&tel.mu)
	defer sync.mutex_unlock(&tel.mu)
	tel.load_event_fired = false
	tel.dom_content_loaded = false
	tel.lifecycle_network_idle = false
	// A-P1-11: Reset stale inflight map & refresh activity timestamp on new navigation.
	for k, v in tel.inflight_requests {
		delete(k, tel.allocator)
		delete(v.frame_id, tel.allocator)
	}
	clear(&tel.inflight_requests)
	tel.inflight_count = 0
	tel.last_network_ns = time.tick_now()._nsec
}

session_nav_state :: proc(
	c: ^Client,
	session_id: string,
) -> (nav_seq: u64, load_fired: bool, dcl_fired: bool, lifecycle_idle: bool) {
	tel := session_telemetry_acquire(c, session_id)
	if tel == nil {
		return 0, false, false, false
	}
	defer session_telemetry_release(c, tel)
	sync.mutex_lock(&tel.mu)
	defer sync.mutex_unlock(&tel.mu)
	return tel.frame_navigated_seq, tel.load_event_fired, tel.dom_content_loaded, tel.lifecycle_network_idle
}

session_nav_seq :: proc(c: ^Client, session_id: string) -> u64 {
	seq, _, _, _ := session_nav_state(c, session_id)
	return seq
}

session_within_doc_seq :: proc(c: ^Client, session_id: string) -> u64 {
	tel := session_telemetry_acquire(c, session_id)
	if tel == nil {
		return 0
	}
	defer session_telemetry_release(c, tel)
	sync.mutex_lock(&tel.mu)
	defer sync.mutex_unlock(&tel.mu)
	return tel.within_doc_seq
}

session_touch_network_activity :: proc(c: ^Client, session_id: string) {
	tel := session_telemetry_acquire(c, session_id)
	if tel == nil {
		return
	}
	defer session_telemetry_release(c, tel)
	sync.mutex_lock(&tel.mu)
	tel.last_network_ns = time.tick_now()._nsec
	sync.mutex_unlock(&tel.mu)
}

session_is_network_idle :: proc(c: ^Client, session_id: string, idle_window_ms: int) -> bool {
	tel := session_telemetry_acquire(c, session_id)
	if tel == nil {
		return true
	}
	defer session_telemetry_release(c, tel)
	sync.mutex_lock(&tel.mu)
	defer sync.mutex_unlock(&tel.mu)
	if tel.inflight_count > 0 {
		return false
	}
	elapsed_ms := (time.tick_now()._nsec - tel.last_network_ns) / i64(time.Millisecond)
	return elapsed_ms >= i64(idle_window_ms)
}

@(require_results)
session_console_snapshot :: proc(
	c: ^Client,
	session_id: string,
	max_items: int,
	allocator: mem.Allocator,
) -> []Console_Entry {
	tel := session_telemetry_acquire(c, session_id, false)
	if tel == nil {
		return nil
	}
	defer session_telemetry_release(c, tel)
	sync.mutex_lock(&tel.mu)
	defer sync.mutex_unlock(&tel.mu)
	if tel.console_count == 0 {
		return nil
	}
	take := min(tel.console_count, max_items) if max_items > 0 else tel.console_count
	out, err := make([]Console_Entry, take, allocator)
	if err != .None {
		return nil
	}
	start := (tel.console_head - take + CONSOLE_RING_CAP) % CONSOLE_RING_CAP
	for i in 0 ..< take {
		src := tel.console_ring[(start + i) % CONSOLE_RING_CAP]
		lvl, _ := strings.clone(src.level, allocator)
		txt, _ := strings.clone(src.text, allocator)
		src_s, _ := strings.clone(src.source, allocator)
		url_s, _ := strings.clone(src.url, allocator)
		out[i] = Console_Entry{
			level        = lvl,
			text         = txt,
			source       = src_s,
			url          = url_s,
			timestamp_ms = src.timestamp_ms,
			seq          = src.seq,
		}
	}
	return out
}

// Read monotonic push sequence counters for console, exception, and network rings in O(1).
@(require_results)
session_telemetry_seqs :: proc(
	c: ^Client,
	session_id: string,
) -> (
	console_seq: u64,
	exception_seq: u64,
	network_seq: u64,
) {
	tel := session_telemetry_acquire(c, session_id, false)
	if tel == nil {
		return 0, 0, 0
	}
	defer session_telemetry_release(c, tel)
	sync.mutex_lock(&tel.mu)
	defer sync.mutex_unlock(&tel.mu)
	return tel.console_seq, tel.exception_seq, tel.network_seq
}

// O(1) wrap-safe delta query returning all retained console entries pushed after `since_seq`.
@(require_results)
session_telemetry_console_since :: proc(
	c: ^Client,
	session_id: string,
	since_seq: u64,
	allocator: mem.Allocator,
) -> []Console_Entry {
	tel := session_telemetry_acquire(c, session_id, false)
	if tel == nil {
		return nil
	}
	defer session_telemetry_release(c, tel)
	sync.mutex_lock(&tel.mu)
	defer sync.mutex_unlock(&tel.mu)
	if tel.console_count == 0 || since_seq >= tel.console_seq {
		return nil
	}
	delta := tel.console_seq - since_seq
	take := int(min(delta, u64(tel.console_count)))
	out, err := make([]Console_Entry, take, allocator)
	if err != .None {
		return nil
	}
	start := (tel.console_head - take + CONSOLE_RING_CAP) % CONSOLE_RING_CAP
	for i in 0 ..< take {
		src := tel.console_ring[(start + i) % CONSOLE_RING_CAP]
		lvl, _ := strings.clone(src.level, allocator)
		txt, _ := strings.clone(src.text, allocator)
		src_s, _ := strings.clone(src.source, allocator)
		url_s, _ := strings.clone(src.url, allocator)
		out[i] = Console_Entry{
			level        = lvl,
			text         = txt,
			source       = src_s,
			url          = url_s,
			timestamp_ms = src.timestamp_ms,
			seq          = src.seq,
		}
	}
	return out
}

console_snapshot_destroy :: proc(entries: []Console_Entry, allocator: mem.Allocator) {
	for e in entries {
		delete(e.level, allocator)
		delete(e.text, allocator)
		delete(e.source, allocator)
		delete(e.url, allocator)
	}
	delete(entries, allocator)
}

@(require_results)
session_network_snapshot :: proc(
	c: ^Client,
	session_id: string,
	max_items: int,
	allocator: mem.Allocator,
) -> []Network_Entry {
	tel := session_telemetry_acquire(c, session_id, false)
	if tel == nil {
		return nil
	}
	defer session_telemetry_release(c, tel)
	sync.mutex_lock(&tel.mu)
	defer sync.mutex_unlock(&tel.mu)
	if tel.network_count == 0 {
		return nil
	}
	take := min(tel.network_count, max_items) if max_items > 0 else tel.network_count
	out, err := make([]Network_Entry, take, allocator)
	if err != .None {
		return nil
	}
	start := (tel.network_head - take + NETWORK_RING_CAP) % NETWORK_RING_CAP
	for i in 0 ..< take {
		src := tel.network_ring[(start + i) % NETWORK_RING_CAP]
		rid, _ := strings.clone(src.request_id, allocator)
		mth, _ := strings.clone(src.method, allocator)
		u, _ := strings.clone(src.url, allocator)
		rt, _ := strings.clone(src.resource_type, allocator)
		et, _ := strings.clone(src.error_text, allocator)
		out[i] = Network_Entry{
			request_id     = rid,
			method         = mth,
			url            = u,
			resource_type  = rt,
			error_text     = et,
			status         = src.status,
			failed         = src.failed,
			seq            = src.seq,
			post_data_hash = src.post_data_hash,
			post_data_len  = src.post_data_len,
			timestamp_ms   = src.timestamp_ms,
		}
	}
	return out
}

// O(1) wrap-safe delta query returning all retained network entries pushed after `since_seq`.
@(require_results)
session_telemetry_network_since :: proc(
	c: ^Client,
	session_id: string,
	since_seq: u64,
	allocator: mem.Allocator,
) -> []Network_Entry {
	tel := session_telemetry_acquire(c, session_id, false)
	if tel == nil {
		return nil
	}
	defer session_telemetry_release(c, tel)
	sync.mutex_lock(&tel.mu)
	defer sync.mutex_unlock(&tel.mu)
	if tel.network_count == 0 || since_seq >= tel.network_seq {
		return nil
	}
	delta := tel.network_seq - since_seq
	take := int(min(delta, u64(tel.network_count)))
	out, err := make([]Network_Entry, take, allocator)
	if err != .None {
		return nil
	}
	start := (tel.network_head - take + NETWORK_RING_CAP) % NETWORK_RING_CAP
	for i in 0 ..< take {
		src := tel.network_ring[(start + i) % NETWORK_RING_CAP]
		rid, _ := strings.clone(src.request_id, allocator)
		mth, _ := strings.clone(src.method, allocator)
		u, _ := strings.clone(src.url, allocator)
		rt, _ := strings.clone(src.resource_type, allocator)
		et, _ := strings.clone(src.error_text, allocator)
		out[i] = Network_Entry{
			request_id     = rid,
			method         = mth,
			url            = u,
			resource_type  = rt,
			error_text     = et,
			status         = src.status,
			failed         = src.failed,
			seq            = src.seq,
			post_data_hash = src.post_data_hash,
			post_data_len  = src.post_data_len,
			timestamp_ms   = src.timestamp_ms,
		}
	}
	return out
}

network_snapshot_destroy :: proc(entries: []Network_Entry, allocator: mem.Allocator) {
	for e in entries {
		delete(e.request_id, allocator)
		delete(e.method, allocator)
		delete(e.url, allocator)
		delete(e.resource_type, allocator)
		delete(e.error_text, allocator)
	}
	delete(entries, allocator)
}

// Export all network entries recorded after `since_seq` (including 2xx POST/PUT/PATCH for chaos duplicate-post checks).
@(require_results)
session_network_all_since :: proc(
	c: ^Client,
	session_id: string,
	since_seq: u64,
	allocator: mem.Allocator,
) -> []Network_Entry {
	return session_telemetry_network_since(c, session_id, since_seq, allocator)
}

@(require_results)
session_dialog_snapshot :: proc(
	c: ^Client,
	session_id: string,
	max_items: int,
	allocator: mem.Allocator,
) -> []Dialog_Entry {
	tel := session_telemetry_acquire(c, session_id, false)
	if tel == nil {
		return nil
	}
	defer session_telemetry_release(c, tel)
	sync.mutex_lock(&tel.mu)
	defer sync.mutex_unlock(&tel.mu)
	if tel.dialog_count == 0 {
		return nil
	}
	take := min(tel.dialog_count, max_items) if max_items > 0 else tel.dialog_count
	out, err := make([]Dialog_Entry, take, allocator)
	if err != .None {
		return nil
	}
	start := (tel.dialog_head - take + DIALOG_RING_CAP) % DIALOG_RING_CAP
	for i in 0 ..< take {
		src := tel.dialog_ring[(start + i) % DIALOG_RING_CAP]
		dt, _ := strings.clone(src.dialog_type, allocator)
		msg, _ := strings.clone(src.message, allocator)
		dp, _ := strings.clone(src.default_prompt, allocator)
		out[i] = Dialog_Entry{
			dialog_type    = dt,
			message        = msg,
			default_prompt = dp,
			handled        = src.handled,
			accepted       = src.accepted,
		}
	}
	return out
}

dialog_snapshot_destroy :: proc(entries: []Dialog_Entry, allocator: mem.Allocator) {
	for e in entries {
		delete(e.dialog_type, allocator)
		delete(e.message, allocator)
		delete(e.default_prompt, allocator)
	}
	delete(entries, allocator)
}

@(require_results)
session_exception_snapshot :: proc(
	c: ^Client,
	session_id: string,
	max_items: int,
	allocator: mem.Allocator,
) -> []Exception_Entry {
	tel := session_telemetry_acquire(c, session_id, false)
	if tel == nil {
		return nil
	}
	defer session_telemetry_release(c, tel)
	sync.mutex_lock(&tel.mu)
	defer sync.mutex_unlock(&tel.mu)
	if tel.exception_count == 0 {
		return nil
	}
	take := min(tel.exception_count, max_items) if max_items > 0 else tel.exception_count
	out, err := make([]Exception_Entry, take, allocator)
	if err != .None {
		return nil
	}
	start := (tel.exception_head - take + EXCEPTION_RING_CAP) % EXCEPTION_RING_CAP
	for i in 0 ..< take {
		src := tel.exception_ring[(start + i) % EXCEPTION_RING_CAP]
		txt, _ := strings.clone(src.text, allocator)
		u, _ := strings.clone(src.url, allocator)
		out[i] = Exception_Entry{
			text   = txt,
			url    = u,
			line   = src.line,
			column = src.column,
			seq    = src.seq,
		}
	}
	return out
}

// O(1) wrap-safe delta query returning all retained exception entries pushed after `since_seq`.
@(require_results)
session_telemetry_exceptions_since :: proc(
	c: ^Client,
	session_id: string,
	since_seq: u64,
	allocator: mem.Allocator,
) -> []Exception_Entry {
	tel := session_telemetry_acquire(c, session_id, false)
	if tel == nil {
		return nil
	}
	defer session_telemetry_release(c, tel)
	sync.mutex_lock(&tel.mu)
	defer sync.mutex_unlock(&tel.mu)
	if tel.exception_count == 0 || since_seq >= tel.exception_seq {
		return nil
	}
	delta := tel.exception_seq - since_seq
	take := int(min(delta, u64(tel.exception_count)))
	out, err := make([]Exception_Entry, take, allocator)
	if err != .None {
		return nil
	}
	start := (tel.exception_head - take + EXCEPTION_RING_CAP) % EXCEPTION_RING_CAP
	for i in 0 ..< take {
		src := tel.exception_ring[(start + i) % EXCEPTION_RING_CAP]
		txt, _ := strings.clone(src.text, allocator)
		u, _ := strings.clone(src.url, allocator)
		out[i] = Exception_Entry{
			text   = txt,
			url    = u,
			line   = src.line,
			column = src.column,
			seq    = src.seq,
		}
	}
	return out
}

exception_snapshot_destroy :: proc(entries: []Exception_Entry, allocator: mem.Allocator) {
	for e in entries {
		delete(e.text, allocator)
		delete(e.url, allocator)
	}
	delete(entries, allocator)
}

@(private = "file")
push_console :: proc(tel: ^Session_Telemetry, level, text: string, ts: f64, source_kind: string = "", url: string = "") {
	sync.mutex_lock(&tel.mu)
	defer sync.mutex_unlock(&tel.mu)

	slot := tel.console_head
	if tel.console_count == CONSOLE_RING_CAP {
		delete(tel.console_ring[slot].level, tel.allocator)
		delete(tel.console_ring[slot].text, tel.allocator)
		delete(tel.console_ring[slot].source, tel.allocator)
		delete(tel.console_ring[slot].url, tel.allocator)
	} else {
		tel.console_count += 1
	}
	lvl, _ := strings.clone(level, tel.allocator)
	txt, _ := strings.clone(text, tel.allocator)
	src_c := ""
	if len(source_kind) > 0 {
		src_c, _ = strings.clone(source_kind, tel.allocator)
	}
	url_c := ""
	if len(url) > 0 {
		url_c, _ = strings.clone(url, tel.allocator)
	}
	tel.console_seq += 1
	tel.console_ring[slot] = Console_Entry{
		level        = lvl,
		text         = txt,
		source       = src_c,
		url          = url_c,
		timestamp_ms = ts,
		seq          = tel.console_seq,
	}
	tel.console_head = (slot + 1) % CONSOLE_RING_CAP
}

@(private = "file")
push_exception :: proc(tel: ^Session_Telemetry, text, url: string, line, col: i64) {
	sync.mutex_lock(&tel.mu)
	defer sync.mutex_unlock(&tel.mu)

	slot := tel.exception_head
	if tel.exception_count == EXCEPTION_RING_CAP {
		delete(tel.exception_ring[slot].text, tel.allocator)
		delete(tel.exception_ring[slot].url, tel.allocator)
	} else {
		tel.exception_count += 1
	}
	txt, _ := strings.clone(text, tel.allocator)
	u, _ := strings.clone(url, tel.allocator)
	tel.exception_seq += 1
	tel.exception_ring[slot] = Exception_Entry{
		text   = txt,
		url    = u,
		line   = line,
		column = col,
		seq    = tel.exception_seq,
	}
	tel.exception_head = (slot + 1) % EXCEPTION_RING_CAP
}

@(private = "file")
fnv1a_64 :: proc "contextless" (s: string) -> u64 {
	h: u64 = 14695981039346656037
	for i in 0 ..< len(s) {
		h ~= u64(s[i])
		h *= 1099511628211
	}
	return h
}

@(private = "file")
is_long_lived_stream :: proc "contextless" (resource_type: string) -> bool {
	return resource_type == "EventSource" || resource_type == "WebSocket"
}

@(private)
handle_cdp_event :: proc(
	c: ^Client,
	session_id: string,
	method: string,
	params: ^json.Object,
) {
	switch method {
	case "Fetch.requestPaused":
		if params == nil {
			return
		}
		req_id, _ := json.object_get_string(params, "requestId")
		net_id, _ := json.object_get_string(params, "networkId")
		res_type, _ := json.object_get_string(params, "resourceType")
		status_code, _ := json.object_get_int(params, "responseStatusCode")
		url := ""
		req_method := "GET"
		if req_obj, ok := json.object_get_object(params, "request"); ok {
			url, _ = json.object_get_string(req_obj, "url")
			if m, mok := json.object_get_string(req_obj, "method"); mok {
				req_method = m
			}
		}
		sid_c, _ := strings.clone(session_id, c.allocator)
		rid_c, _ := strings.clone(req_id, c.allocator)
		nid_c := ""
		if len(net_id) > 0 {
			nid_c, _ = strings.clone(net_id, c.allocator)
		}
		url_c, _ := strings.clone(url, c.allocator)
		mth_c, _ := strings.clone(req_method, c.allocator)
		rt_c, _ := strings.clone(res_type, c.allocator)
		enqueue_async_event(c, Async_Event{
			kind  = .Fetch_Paused,
			fetch = Fetch_Paused_Event{
				session_id           = sid_c,
				request_id           = rid_c,
				network_id           = nid_c,
				url                  = url_c,
				method               = mth_c,
				resource_type        = rt_c,
				response_status_code = status_code,
				allocator            = c.allocator,
			},
		})

	case "Page.screencastFrame":
		if params == nil {
			return
		}
		frame_session, _ := json.object_get_int(params, "sessionId")
		data_b64, _ := json.object_get_string(params, "data")
		ts: f64
		dw, dh: i64
		if meta, ok := json.object_get_object(params, "metadata"); ok {
			ts, _ = json.object_get_number(meta, "timestamp")
			w_f, _ := json.object_get_number(meta, "deviceWidth")
			h_f, _ := json.object_get_number(meta, "deviceHeight")
			dw = i64(w_f)
			dh = i64(h_f)
		}
		sid_c, _ := strings.clone(session_id, c.allocator)
		data_c, _ := strings.clone(data_b64, c.allocator)
		// A-P0-11: Page.screencastFrameAck is sent from async_dispatch_loop (never blocking reader_loop!).
		enqueue_async_event(c, Async_Event{
			kind       = .Screencast_Frame,
			screencast = Screencast_Frame_Event{
				session_id    = sid_c,
				data_b64      = data_c,
				frame_session = frame_session,
				timestamp     = ts,
				device_width  = dw,
				device_height = dh,
				allocator     = c.allocator,
			},
		})

	case "Page.javascriptDialogOpening":
		if params == nil {
			return
		}
		tel := session_telemetry_acquire(c, session_id)
		if tel == nil {
			return
		}
		defer session_telemetry_release(c, tel)

		dtype, _ := json.object_get_string(params, "type")
		msg, _ := json.object_get_string(params, "message")
		def_prompt, _ := json.object_get_string(params, "defaultPrompt")

		accept := false
		has_prompt := false
		prompt_text := ""
		sync.mutex_lock(&tel.mu)
		if tel.has_next_dialog_action {
			accept = tel.next_dialog_accept
			has_prompt = tel.has_next_dialog_prompt
			if len(tel.next_dialog_prompt) > 0 {
				prompt_text, _ = strings.clone(tel.next_dialog_prompt, c.allocator)
				delete(tel.next_dialog_prompt, tel.allocator)
				tel.next_dialog_prompt = ""
			}
			tel.has_next_dialog_action = false
			tel.has_next_dialog_prompt = false
		} else {
			accept = tel.dialog_policy == .Auto_Accept
		}

		slot := tel.dialog_head
		if tel.dialog_count == DIALOG_RING_CAP {
			delete(tel.dialog_ring[slot].dialog_type, tel.allocator)
			delete(tel.dialog_ring[slot].message, tel.allocator)
			delete(tel.dialog_ring[slot].default_prompt, tel.allocator)
		} else {
			tel.dialog_count += 1
		}
		dt_c, _ := strings.clone(dtype, tel.allocator)
		msg_c, _ := strings.clone(msg, tel.allocator)
		dp_c, _ := strings.clone(def_prompt, tel.allocator)
		tel.dialog_ring[slot] = Dialog_Entry{
			dialog_type    = dt_c,
			message        = msg_c,
			default_prompt = dp_c,
			handled        = true,
			accepted       = accept,
		}
		tel.dialog_head = (slot + 1) % DIALOG_RING_CAP
		sync.mutex_unlock(&tel.mu)

		sid_c, _ := strings.clone(session_id, c.allocator)
		enqueue_async_event(c, Async_Event{
			kind   = .Dialog_Handle,
			dialog = Dialog_Opening_Event{
				session_id      = sid_c,
				accept          = accept,
				has_prompt_text = has_prompt,
				prompt_text     = prompt_text,
				allocator       = c.allocator,
			},
		})

	case "Runtime.consoleAPICalled":
		if params == nil {
			return
		}
		tel := session_telemetry_acquire(c, session_id)
		if tel == nil {
			return
		}
		defer session_telemetry_release(c, tel)
		level, _ := json.object_get_string(params, "type")
		ts, _ := json.object_get_number(params, "timestamp")
		b := strings.builder_make(0, 128, c.allocator)
		defer strings.builder_destroy(&b)
		if args, ok := json.object_get_array(params, "args"); ok {
			for i in 0 ..< len(args) {
				if i > 0 {
					strings.write_byte(&b, ' ')
				}
				if arg_obj, aok := json.value_object(&args[i]); aok {
					if v_member, vok := json.object_get(arg_obj, "value"); vok {
						switch v_member.value.kind {
						case .String:
							s, _ := json.value_string(&v_member.value)
							strings.write_string(&b, s)
						case .Int:
							n, _ := json.value_int(&v_member.value)
							fmt.sbprintf(&b, "%d", n)
						case .Float:
							f, _ := json.value_float(&v_member.value)
							fmt.sbprintf(&b, "%g", f)
						case .Bool:
							bv, _ := json.value_bool(&v_member.value)
							strings.write_string(&b, "true" if bv else "false")
						case .Null:
							strings.write_string(&b, "null")
						case .Array, .Object:
							if desc, dok := json.object_get_string(arg_obj, "description"); dok {
								strings.write_string(&b, desc)
							}
						}
					} else if desc, dok := json.object_get_string(arg_obj, "description"); dok {
						strings.write_string(&b, desc)
					}
				}
			}
		}
		push_console(tel, level, strings.to_string(b), ts)

	case "Log.entryAdded":
		if params == nil {
			return
		}
		tel := session_telemetry_acquire(c, session_id)
		if tel == nil {
			return
		}
		defer session_telemetry_release(c, tel)
		if entry, ok := json.object_get_object(params, "entry"); ok {
			lvl, _ := json.object_get_string(entry, "level")
			txt, _ := json.object_get_string(entry, "text")
			src_kind, _ := json.object_get_string(entry, "source")
			entry_url, _ := json.object_get_string(entry, "url")
			ts, _ := json.object_get_number(entry, "timestamp")
			push_console(tel, lvl, txt, ts, src_kind, entry_url)
		}

	case "Runtime.exceptionThrown":
		if params == nil {
			return
		}
		tel := session_telemetry_acquire(c, session_id)
		if tel == nil {
			return
		}
		defer session_telemetry_release(c, tel)
		if details, ok := json.object_get_object(params, "exceptionDetails"); ok {
			txt, _ := json.object_get_string(details, "text")
			if exc, eok := json.object_get_object(details, "exception"); eok {
				if desc, dok := json.object_get_string(exc, "description"); dok && len(desc) > 0 {
					txt = desc
				}
			}
			u, _ := json.object_get_string(details, "url")
			line, _ := json.object_get_int(details, "lineNumber")
			col, _ := json.object_get_int(details, "columnNumber")
			push_exception(tel, txt, u, line, col)
		}

	case "Network.requestWillBeSent":
		if params == nil {
			return
		}
		req_id, _ := json.object_get_string(params, "requestId")
		res_type, _ := json.object_get_string(params, "type")
		frame_id, _ := json.object_get_string(params, "frameId")
		url := ""
		req_method := "GET"
		post_hash: u64 = 0
		post_len := 0
		ts_ms: f64 = 0
		chaos_on := sync.atomic_load_explicit(&c.chaos_telemetry, .Relaxed)
		if req_obj, ok := json.object_get_object(params, "request"); ok {
			url, _ = json.object_get_string(req_obj, "url")
			if m, mok := json.object_get_string(req_obj, "method"); mok {
				req_method = m
			}
			if chaos_on && (req_method == "POST" || req_method == "PUT" || req_method == "PATCH") {
				if pd, pok := json.object_get_string(req_obj, "postData"); pok {
					post_hash = fnv1a_64(pd)
					post_len = len(pd)
				}
			}
		}
		if chaos_on {
			if ts_sec, has_ts := json.object_get_number(params, "timestamp"); has_ts {
				ts_ms = ts_sec * 1000.0
			} else {
				ts_ms = f64(time.tick_now()._nsec) / f64(time.Millisecond)
			}
		}
		// Check OOPIF ownership BEFORE acquiring `tel.mu` (strict lock hierarchy: child_frames_mu never nested inside tel.mu).
		is_known_oopif := len(frame_id) > 0 && has_child_frame_target(c, session_id, frame_id)

		tel := session_telemetry_acquire(c, session_id)
		if tel == nil {
			return
		}
		defer session_telemetry_release(c, tel)

		sync.mutex_lock(&tel.mu)
		defer sync.mutex_unlock(&tel.mu)

		slot := tel.network_head
		if tel.network_count == NETWORK_RING_CAP {
			// Evict any stale inflight_requests pointer referencing the overwritten slot.
			old_rid := tel.network_ring[slot].request_id
			if mapped, has_old := tel.inflight_requests[old_rid]; has_old && mapped.slot == slot {
				remove_inflight(tel, old_rid)
			}
			delete(tel.network_ring[slot].request_id, tel.allocator)
			delete(tel.network_ring[slot].method, tel.allocator)
			delete(tel.network_ring[slot].url, tel.allocator)
			delete(tel.network_ring[slot].resource_type, tel.allocator)
			delete(tel.network_ring[slot].error_text, tel.allocator)
		} else {
			tel.network_count += 1
		}
		rid_c, _ := strings.clone(req_id, tel.allocator)
		mth_c, _ := strings.clone(req_method, tel.allocator)
		url_c, _ := strings.clone(url, tel.allocator)
		rt_c, _ := strings.clone(res_type, tel.allocator)
		tel.network_seq += 1
		tel.network_ring[slot] = Network_Entry{
			request_id     = rid_c,
			method         = mth_c,
			url            = url_c,
			resource_type  = rt_c,
			seq            = tel.network_seq,
			post_data_hash = post_hash,
			post_data_len  = post_len,
			timestamp_ms   = ts_ms,
		}
		tel.network_head = (slot + 1) % NETWORK_RING_CAP

		// A-P1-11 + QA #6: Exclude EventSource, WebSocket, and already-attached OOPIF child frame requests
		// from parent-target inflight tracking (OOPIFs never emit loadingFinished on the parent target!).
		if !is_long_lived_stream(res_type) && !is_known_oopif {
			is_doc := res_type == "Document"
			if prev, already := &tel.inflight_requests[req_id]; already {
				prev.slot = slot
				prev.is_document = is_doc
				if len(frame_id) > 0 && prev.frame_id != frame_id {
					delete(prev.frame_id, tel.allocator)
					prev.frame_id, _ = strings.clone(frame_id, tel.allocator)
				}
			} else {
				if key_c, kerr := strings.clone(req_id, tel.allocator); kerr == .None {
					fid_c := ""
					if len(frame_id) > 0 {
						fid_c, _ = strings.clone(frame_id, tel.allocator)
					}
					tel.inflight_requests[key_c] = Inflight_Request{
						slot        = slot,
						frame_id    = fid_c,
						is_document = is_doc,
					}
					tel.inflight_count += 1
				}
			}
		}
		tel.last_network_ns = time.tick_now()._nsec

	case "Network.responseReceived":
		if params == nil {
			return
		}
		tel := session_telemetry_acquire(c, session_id)
		if tel == nil {
			return
		}
		defer session_telemetry_release(c, tel)
		req_id, _ := json.object_get_string(params, "requestId")
		status: i64
		if resp_obj, ok := json.object_get_object(params, "response"); ok {
			status, _ = json.object_get_int(resp_obj, "status")
		}
		sync.mutex_lock(&tel.mu)
		defer sync.mutex_unlock(&tel.mu)
		if info, ok := tel.inflight_requests[req_id]; ok && info.slot >= 0 && info.slot < NETWORK_RING_CAP {
			if tel.network_ring[info.slot].request_id == req_id {
				tel.network_ring[info.slot].status = status
			}
		} else {
			// Also update recent non-inflight entry (e.g. EventSource/WebSocket/evicted OOPIF).
			for i := 0; i < tel.network_count; i += 1 {
				idx := (tel.network_head - 1 - i + NETWORK_RING_CAP) % NETWORK_RING_CAP
				if tel.network_ring[idx].request_id == req_id {
					tel.network_ring[idx].status = status
					break
				}
			}
		}
		tel.last_network_ns = time.tick_now()._nsec

	case "Network.loadingFinished":
		if params == nil {
			return
		}
		tel := session_telemetry_acquire(c, session_id)
		if tel == nil {
			return
		}
		defer session_telemetry_release(c, tel)
		req_id, _ := json.object_get_string(params, "requestId")
		sync.mutex_lock(&tel.mu)
		defer sync.mutex_unlock(&tel.mu)
		remove_inflight(tel, req_id)
		tel.last_network_ns = time.tick_now()._nsec

	case "Network.loadingFailed":
		if params == nil {
			return
		}
		tel := session_telemetry_acquire(c, session_id)
		if tel == nil {
			return
		}
		defer session_telemetry_release(c, tel)
		req_id, _ := json.object_get_string(params, "requestId")
		err_txt, _ := json.object_get_string(params, "errorText")
		sync.mutex_lock(&tel.mu)
		defer sync.mutex_unlock(&tel.mu)
		if info, ok := tel.inflight_requests[req_id]; ok && info.slot >= 0 && info.slot < NETWORK_RING_CAP {
			if tel.network_ring[info.slot].request_id == req_id {
				tel.network_ring[info.slot].failed = true
				delete(tel.network_ring[info.slot].error_text, tel.allocator)
				tel.network_ring[info.slot].error_text, _ = strings.clone(err_txt, tel.allocator)
			}
		}
		remove_inflight(tel, req_id)
		tel.last_network_ns = time.tick_now()._nsec

	case "Page.loadEventFired":
		if tel := session_telemetry_acquire(c, session_id); tel != nil {
			defer session_telemetry_release(c, tel)
			sync.mutex_lock(&tel.mu)
			tel.load_event_fired = true
			// Clear any completed browser-side Document navigation requests (status > 0) whose
			// cross-process swap suppressed a renderer-side Network.loadingFinished, while preserving
			// all active XHR/Fetch/subresource requests!
			evict_completed_document_inflight(tel)
			sync.mutex_unlock(&tel.mu)
		}

	case "Page.domContentEventFired":
		if tel := session_telemetry_acquire(c, session_id); tel != nil {
			defer session_telemetry_release(c, tel)
			sync.mutex_lock(&tel.mu)
			tel.dom_content_loaded = true
			sync.mutex_unlock(&tel.mu)
		}

	case "Page.lifecycleEvent":
		if params == nil {
			return
		}
		if name, ok := json.object_get_string(params, "name"); ok && name == "networkIdle" {
			fid, _ := json.object_get_string(params, "frameId")
			if tel := session_telemetry_acquire(c, session_id); tel != nil {
				defer session_telemetry_release(c, tel)
				sync.mutex_lock(&tel.mu)
				// Ignore initial about:blank subframe networkIdle events so main-frame waits don't fire early.
				if len(tel.main_frame_id) == 0 || len(fid) == 0 || fid == tel.main_frame_id {
					tel.lifecycle_network_idle = true
				}
				sync.mutex_unlock(&tel.mu)
			}
		}

	case "Page.frameDetached":
		if params == nil {
			return
		}
		if fid, ok := json.object_get_string(params, "frameId"); ok && len(fid) > 0 {
			evict_inflight_for_frame(c, session_id, fid)
		}

	case "Page.navigatedWithinDocument":
		fid := ""
		if params != nil {
			fid, _ = json.object_get_string(params, "frameId")
		}
		if tel := session_telemetry_acquire(c, session_id); tel != nil {
			defer session_telemetry_release(c, tel)
			sync.mutex_lock(&tel.mu)
			if len(tel.main_frame_id) == 0 || len(fid) == 0 || fid == tel.main_frame_id {
				tel.within_doc_seq += 1
			}
			sync.mutex_unlock(&tel.mu)
		}

	case "Page.frameNavigated":
		is_main_frame := true
		furl := ""
		fid := ""
		if params != nil {
			if fobj, fok := json.object_get_object(params, "frame"); fok {
				parent_id, has_parent := json.object_get_string(fobj, "parentId")
				is_main_frame = !has_parent || len(parent_id) == 0
				fid, _ = json.object_get_string(fobj, "id")
				if is_main_frame {
					furl, _ = json.object_get_string(fobj, "url")
				}
			}
		}
		if tel := session_telemetry_acquire(c, session_id); tel != nil {
			defer session_telemetry_release(c, tel)
			sync.mutex_lock(&tel.mu)
			tel.frame_navigated_seq += 1
			if is_main_frame {
				if len(fid) > 0 && tel.main_frame_id != fid {
					delete(tel.main_frame_id, tel.allocator)
					tel.main_frame_id, _ = strings.clone(fid, tel.allocator)
				}
				tel.lifecycle_network_idle = false
				clear_session_style_sheets(tel)
			}
			sync.mutex_unlock(&tel.mu)
		}
		if is_main_frame && len(session_id) > 0 && len(furl) > 0 {
			update_child_frame_url_by_session(c, session_id, furl)
		}

	case "CSS.styleSheetAdded":
		if params == nil {
			return
		}
		header, hok := json.object_get_object(params, "header")
		if !hok {
			return
		}
		ss_id, has_id := json.object_get_string(header, "styleSheetId")
		if !has_id || len(ss_id) == 0 {
			return
		}
		source_url, _ := json.object_get_string(header, "sourceURL")
		origin, _ := json.object_get_string(header, "origin")
		title, _ := json.object_get_string(header, "title")
		start_line_f, _ := json.object_get_number(header, "startLine")
		start_col_f, _ := json.object_get_number(header, "startColumn")
		is_inline, _ := json.object_get_bool(header, "isInline")
		has_source_url, _ := json.object_get_bool(header, "hasSourceURL")

		tel := session_telemetry_acquire(c, session_id)
		if tel == nil {
			return
		}
		defer session_telemetry_release(c, tel)

		sync.mutex_lock(&tel.mu)
		defer sync.mutex_unlock(&tel.mu)

		if prev, exists := &tel.style_sheets[ss_id]; exists {
			delete(prev.source_url, tel.allocator)
			delete(prev.origin, tel.allocator)
			delete(prev.title, tel.allocator)
			prev.source_url, _ = strings.clone(source_url, tel.allocator)
			prev.origin, _ = strings.clone(origin, tel.allocator)
			prev.title, _ = strings.clone(title, tel.allocator)
			prev.start_line = i64(start_line_f)
			prev.start_column = i64(start_col_f)
			prev.is_inline = is_inline
			prev.has_source_url = has_source_url
		} else {
			if len(tel.style_sheets) >= STYLESHEET_MAP_CAP {
				evict_k := ""
				evict_found := false
				for k in tel.style_sheets {
					evict_k = k
					evict_found = true
					break
				}
				if evict_found {
					if old, ok := tel.style_sheets[evict_k]; ok {
						old_mut := old
						delete_key(&tel.style_sheets, evict_k)
						delete(evict_k, tel.allocator)
						style_sheet_meta_destroy(&old_mut, tel.allocator)
					}
				}
			}
			k_c, kerr := strings.clone(ss_id, tel.allocator)
			if kerr == .None {
				id_c, _ := strings.clone(ss_id, tel.allocator)
				url_c, _ := strings.clone(source_url, tel.allocator)
				org_c, _ := strings.clone(origin, tel.allocator)
				ttl_c, _ := strings.clone(title, tel.allocator)
				tel.style_sheets[k_c] = Style_Sheet_Meta{
					style_sheet_id = id_c,
					source_url     = url_c,
					origin         = org_c,
					title          = ttl_c,
					start_line     = i64(start_line_f),
					start_column   = i64(start_col_f),
					is_inline      = is_inline,
					has_source_url = has_source_url,
				}
			}
		}

	case "CSS.styleSheetRemoved":
		if params == nil {
			return
		}
		ss_id, has_id := json.object_get_string(params, "styleSheetId")
		if !has_id || len(ss_id) == 0 {
			return
		}
		tel := session_telemetry_acquire(c, session_id, false)
		if tel == nil {
			return
		}
		defer session_telemetry_release(c, tel)

		sync.mutex_lock(&tel.mu)
		defer sync.mutex_unlock(&tel.mu)

		found_k := ""
		found := false
		old_meta: Style_Sheet_Meta
		for k, v in tel.style_sheets {
			if k == ss_id {
				found_k = k
				old_meta = v
				found = true
				break
			}
		}
		if found {
			delete_key(&tel.style_sheets, found_k)
			delete(found_k, tel.allocator)
			style_sheet_meta_destroy(&old_meta, tel.allocator)
		}

	case "Browser.downloadWillBegin":
		if params == nil {
			return
		}
		guid, _ := json.object_get_string(params, "guid")
		if len(guid) == 0 {
			return
		}
		url, _ := json.object_get_string(params, "url")
		fname, _ := json.object_get_string(params, "suggestedFilename")
		fid, _ := json.object_get_string(params, "frameId")
		handle_download_will_begin(c, session_id, guid, url, fname, fid)

	case "Browser.downloadProgress":
		if params == nil {
			return
		}
		guid, _ := json.object_get_string(params, "guid")
		if len(guid) == 0 {
			return
		}
		total_f, _ := json.object_get_number(params, "totalBytes")
		recv_f, _ := json.object_get_number(params, "receivedBytes")
		state_s, _ := json.object_get_string(params, "state")
		st := Download_State.In_Progress
		if state_s == "completed" {
			st = .Completed
		} else if state_s == "canceled" {
			st = .Canceled
		}
		handle_download_progress(c, session_id, guid, i64(total_f), i64(recv_f), st)

	case "Target.targetCreated", "Target.targetInfoChanged":
		if params == nil {
			return
		}
		if tinfo, ok := json.object_get_object(params, "targetInfo"); ok {
			tid, _ := json.object_get_string(tinfo, "targetId")
			ttype, _ := json.object_get_string(tinfo, "type")
			title, _ := json.object_get_string(tinfo, "title")
			url, _ := json.object_get_string(tinfo, "url")
			bcid, _ := json.object_get_string(tinfo, "browserContextId")
			opener, _ := json.object_get_string(tinfo, "openerId")
			if len(tid) > 0 {
				upsert_target_info(c, tid, ttype, title, url, bcid, opener)
				if ttype == "iframe" {
					update_child_frame_info(c, tid, url, title)
				}
			}
		}

	case "Target.targetDestroyed":
		if params == nil {
			return
		}
		if tid, ok := json.object_get_string(params, "targetId"); ok && len(tid) > 0 {
			remove_target_info(c, tid)
			remove_child_frame_by_target(c, tid)
		}

	case "Target.attachedToTarget":
		if params == nil {
			return
		}
		child_sid, _ := json.object_get_string(params, "sessionId")
		if len(child_sid) == 0 {
			return
		}
		if tinfo, ok := json.object_get_object(params, "targetInfo"); ok {
			ttype, _ := json.object_get_string(tinfo, "type")
			tid, _ := json.object_get_string(tinfo, "targetId")
			url, _ := json.object_get_string(tinfo, "url")
			title, _ := json.object_get_string(tinfo, "title")
			if ttype == "iframe" {
				register_child_frame(c, session_id, child_sid, tid, url, title)
				if len(tid) > 0 {
					evict_inflight_for_frame(c, session_id, tid)
				}
				csid_c, _ := strings.clone(child_sid, c.allocator)
				enqueue_async_event(c, Async_Event{
					kind        = .Child_Frame_Attach,
					child_frame = Child_Frame_Attach_Event{
						child_session_id = csid_c,
						allocator        = c.allocator,
					},
				})
			}
		}

	case "Target.detachedFromTarget":
		if params == nil {
			return
		}
		if detached_sid, ok := json.object_get_string(params, "sessionId"); ok && len(detached_sid) > 0 {
			remove_child_frame_by_session(c, detached_sid)
		}
	}
}

@(private = "file")
free_download_slot :: proc(e: ^Download_Entry, allocator: mem.Allocator) {
	delete(e.guid, allocator)
	delete(e.url, allocator)
	delete(e.suggested_filename, allocator)
	delete(e.frame_id, allocator)
	delete(e.session_id, allocator)
	e^ = {}
}

@(private = "file")
handle_download_will_begin :: proc(
	c: ^Client,
	session_id, guid, url, suggested_filename, frame_id: string,
) {
	sync.mutex_lock(&c.downloads_mu)
	defer sync.mutex_unlock(&c.downloads_mu)

	// Update existing entry if progress arrived before willBegin.
	for i in 0 ..< c.downloads_count {
		idx := (c.downloads_head - 1 - i + DOWNLOAD_RING_CAP) % DOWNLOAD_RING_CAP
		if c.downloads[idx].guid == guid {
			delete(c.downloads[idx].url, c.allocator)
			delete(c.downloads[idx].suggested_filename, c.allocator)
			delete(c.downloads[idx].frame_id, c.allocator)
			delete(c.downloads[idx].session_id, c.allocator)
			c.downloads[idx].url, _ = strings.clone(url, c.allocator)
			c.downloads[idx].suggested_filename, _ = strings.clone(suggested_filename, c.allocator)
			c.downloads[idx].frame_id, _ = strings.clone(frame_id, c.allocator)
			c.downloads[idx].session_id, _ = strings.clone(session_id, c.allocator)
			sync.cond_broadcast(&c.downloads_cond)
			return
		}
	}

	slot := c.downloads_head
	if c.downloads_count == DOWNLOAD_RING_CAP {
		free_download_slot(&c.downloads[slot], c.allocator)
	} else {
		c.downloads_count += 1
	}
	c.downloads_seq += 1
	guid_c, _ := strings.clone(guid, c.allocator)
	url_c, _ := strings.clone(url, c.allocator)
	fname_c, _ := strings.clone(suggested_filename, c.allocator)
	fid_c, _ := strings.clone(frame_id, c.allocator)
	sid_c, _ := strings.clone(session_id, c.allocator)
	c.downloads[slot] = Download_Entry{
		guid               = guid_c,
		url                = url_c,
		suggested_filename = fname_c,
		frame_id           = fid_c,
		session_id         = sid_c,
		state              = .In_Progress,
		seq                = c.downloads_seq,
	}
	c.downloads_head = (slot + 1) % DOWNLOAD_RING_CAP
	sync.cond_broadcast(&c.downloads_cond)
}

@(private = "file")
handle_download_progress :: proc(
	c: ^Client,
	session_id, guid: string,
	total_bytes, received_bytes: i64,
	state: Download_State,
) {
	sync.mutex_lock(&c.downloads_mu)
	defer sync.mutex_unlock(&c.downloads_mu)

	for i in 0 ..< c.downloads_count {
		idx := (c.downloads_head - 1 - i + DOWNLOAD_RING_CAP) % DOWNLOAD_RING_CAP
		if c.downloads[idx].guid == guid {
			c.downloads[idx].total_bytes = total_bytes
			c.downloads[idx].received_bytes = received_bytes
			c.downloads[idx].state = state
			sync.cond_broadcast(&c.downloads_cond)
			return
		}
	}

	// Progress arrived before downloadWillBegin: create placeholder slot.
	slot := c.downloads_head
	if c.downloads_count == DOWNLOAD_RING_CAP {
		free_download_slot(&c.downloads[slot], c.allocator)
	} else {
		c.downloads_count += 1
	}
	c.downloads_seq += 1
	guid_c, _ := strings.clone(guid, c.allocator)
	sid_c, _ := strings.clone(session_id, c.allocator)
	c.downloads[slot] = Download_Entry{
		guid           = guid_c,
		session_id     = sid_c,
		total_bytes    = total_bytes,
		received_bytes = received_bytes,
		state          = state,
		seq            = c.downloads_seq,
	}
	c.downloads_head = (slot + 1) % DOWNLOAD_RING_CAP
	sync.cond_broadcast(&c.downloads_cond)
}

@(require_results)
downloads_latest_seq :: proc(c: ^Client) -> u64 {
	if c == nil {
		return 0
	}
	sync.mutex_lock(&c.downloads_mu)
	defer sync.mutex_unlock(&c.downloads_mu)
	return c.downloads_seq
}

@(require_results)
downloads_snapshot_since :: proc(
	c: ^Client,
	since_seq: u64,
	allocator: mem.Allocator,
) -> []Download_Entry {
	if c == nil {
		return nil
	}
	sync.mutex_lock(&c.downloads_mu)
	defer sync.mutex_unlock(&c.downloads_mu)
	if c.downloads_count == 0 {
		return nil
	}
	out, merr := make([dynamic]Download_Entry, 0, 4, allocator)
	if merr != .None {
		return nil
	}
	start := (c.downloads_head - c.downloads_count + DOWNLOAD_RING_CAP) % DOWNLOAD_RING_CAP
	for i in 0 ..< c.downloads_count {
		src := c.downloads[(start + i) % DOWNLOAD_RING_CAP]
		if src.seq <= since_seq {
			continue
		}
		guid_c, _ := strings.clone(src.guid, allocator)
		url_c, _ := strings.clone(src.url, allocator)
		fname_c, _ := strings.clone(src.suggested_filename, allocator)
		fid_c, _ := strings.clone(src.frame_id, allocator)
		sid_c, _ := strings.clone(src.session_id, allocator)
		_, _ = append(&out, Download_Entry{
			guid               = guid_c,
			url                = url_c,
			suggested_filename = fname_c,
			frame_id           = fid_c,
			session_id         = sid_c,
			total_bytes        = src.total_bytes,
			received_bytes     = src.received_bytes,
			state              = src.state,
			seq                = src.seq,
		})
	}
	return out[:]
}

downloads_wait :: proc(c: ^Client, timeout_ms: int) {
	if c == nil || timeout_ms <= 0 {
		return
	}
	sync.mutex_lock(&c.downloads_mu)
	_ = sync.cond_wait_with_timeout(&c.downloads_cond, &c.downloads_mu, time.Duration(timeout_ms) * time.Millisecond)
	sync.mutex_unlock(&c.downloads_mu)
}

download_entries_destroy :: proc(entries: []Download_Entry, allocator: mem.Allocator) {
	for e in entries {
		delete(e.guid, allocator)
		delete(e.url, allocator)
		delete(e.suggested_filename, allocator)
		delete(e.frame_id, allocator)
		delete(e.session_id, allocator)
	}
	delete(entries, allocator)
}

@(private = "file")
upsert_target_info :: proc(
	c: ^Client,
	target_id, target_type, title, url, browser_context_id, opener_id: string,
) {
	sync.mutex_lock(&c.targets_mu)
	defer sync.mutex_unlock(&c.targets_mu)

	if prev, exists := &c.targets[target_id]; exists {
		if len(target_type) > 0 {
			delete(prev.target_type, c.allocator)
			prev.target_type, _ = strings.clone(target_type, c.allocator)
		}
		delete(prev.title, c.allocator)
		prev.title, _ = strings.clone(title, c.allocator)
		if len(url) > 0 {
			delete(prev.url, c.allocator)
			prev.url, _ = strings.clone(url, c.allocator)
		}
		if len(browser_context_id) > 0 {
			delete(prev.browser_context_id, c.allocator)
			prev.browser_context_id, _ = strings.clone(browser_context_id, c.allocator)
		}
		if len(opener_id) > 0 {
			delete(prev.opener_id, c.allocator)
			prev.opener_id, _ = strings.clone(opener_id, c.allocator)
		}
		sync.cond_broadcast(&c.targets_cond)
		return
	}

	evict_oldest_target_locked(c)
	c.targets_seq += 1
	k_c, kerr := strings.clone(target_id, c.allocator)
	if kerr != .None {
		return
	}
	tid_c, _ := strings.clone(target_id, c.allocator)
	tt_c, _ := strings.clone(target_type, c.allocator)
	ti_c, _ := strings.clone(title, c.allocator)
	u_c, _ := strings.clone(url, c.allocator)
	bc_c, _ := strings.clone(browser_context_id, c.allocator)
	op_c, _ := strings.clone(opener_id, c.allocator)
	c.targets[k_c] = Target_Info{
		target_id          = tid_c,
		target_type        = tt_c,
		title              = ti_c,
		url                = u_c,
		browser_context_id = bc_c,
		opener_id          = op_c,
		seq                = c.targets_seq,
	}
	sync.cond_broadcast(&c.targets_cond)
}

@(private = "file")
remove_target_info :: proc(c: ^Client, target_id: string) {
	sync.mutex_lock(&c.targets_mu)
	defer sync.mutex_unlock(&c.targets_mu)

	found_k := ""
	found := false
	ti: Target_Info
	for k, v in c.targets {
		if k == target_id {
			found_k = k
			ti = v
			found = true
			break
		}
	}
	if found {
		delete_key(&c.targets, found_k)
		delete(found_k, c.allocator)
		delete(ti.target_id, c.allocator)
		delete(ti.target_type, c.allocator)
		delete(ti.title, c.allocator)
		delete(ti.url, c.allocator)
		delete(ti.browser_context_id, c.allocator)
		delete(ti.opener_id, c.allocator)
		sync.cond_broadcast(&c.targets_cond)
	}
}

@(require_results)
targets_for_context :: proc(
	c: ^Client,
	browser_context_id: string,
	target_type: string,
	allocator: mem.Allocator,
) -> []Target_Info {
	if c == nil {
		return nil
	}
	sync.mutex_lock(&c.targets_mu)
	defer sync.mutex_unlock(&c.targets_mu)

	out, merr := make([dynamic]Target_Info, 0, 4, allocator)
	if merr != .None {
		return nil
	}
	for _, ti in c.targets {
		if len(browser_context_id) > 0 && ti.browser_context_id != browser_context_id {
			continue
		}
		if len(target_type) > 0 && ti.target_type != target_type {
			continue
		}
		tid_c, _ := strings.clone(ti.target_id, allocator)
		tt_c, _ := strings.clone(ti.target_type, allocator)
		ttl_c, _ := strings.clone(ti.title, allocator)
		u_c, _ := strings.clone(ti.url, allocator)
		bc_c, _ := strings.clone(ti.browser_context_id, allocator)
		op_c, _ := strings.clone(ti.opener_id, allocator)
		_, _ = append(&out, Target_Info{
			target_id          = tid_c,
			target_type        = tt_c,
			title              = ttl_c,
			url                = u_c,
			browser_context_id = bc_c,
			opener_id          = op_c,
			seq                = ti.seq,
		})
	}
	if len(out) > 1 {
		slice.sort_by(out[:], proc(a, b: Target_Info) -> bool {
			return a.seq < b.seq
		})
	}
	return out[:]
}

targets_wait :: proc(c: ^Client, timeout_ms: int) {
	if c == nil || timeout_ms <= 0 {
		return
	}
	sync.mutex_lock(&c.targets_mu)
	_ = sync.cond_wait_with_timeout(&c.targets_cond, &c.targets_mu, time.Duration(timeout_ms) * time.Millisecond)
	sync.mutex_unlock(&c.targets_mu)
}

target_info_slice_destroy :: proc(entries: []Target_Info, allocator: mem.Allocator) {
	for ti in entries {
		delete(ti.target_id, allocator)
		delete(ti.target_type, allocator)
		delete(ti.title, allocator)
		delete(ti.url, allocator)
		delete(ti.browser_context_id, allocator)
		delete(ti.opener_id, allocator)
	}
	delete(entries, allocator)
}

@(private = "file")
register_child_frame :: proc(
	c: ^Client,
	parent_session_id, child_session_id, target_id, url, title: string,
) {
	sync.mutex_lock(&c.child_frames_mu)
	defer sync.mutex_unlock(&c.child_frames_mu)

	if prev, exists := &c.child_frames[child_session_id]; exists {
		delete(prev.parent_session_id, c.allocator)
		delete(prev.target_id, c.allocator)
		delete(prev.url, c.allocator)
		delete(prev.title, c.allocator)
		prev.parent_session_id, _ = strings.clone(parent_session_id, c.allocator)
		prev.target_id, _ = strings.clone(target_id, c.allocator)
		prev.url, _ = strings.clone(url, c.allocator)
		prev.title, _ = strings.clone(title, c.allocator)
		return
	}
	evict_oldest_child_frame_locked(c)
	k_c, kerr := strings.clone(child_session_id, c.allocator)
	if kerr != .None {
		return
	}
	c.child_frames_seq += 1
	p_c, _ := strings.clone(parent_session_id, c.allocator)
	s_c, _ := strings.clone(child_session_id, c.allocator)
	t_c, _ := strings.clone(target_id, c.allocator)
	u_c, _ := strings.clone(url, c.allocator)
	ti_c, _ := strings.clone(title, c.allocator)
	c.child_frames[k_c] = Child_Frame_Session{
		parent_session_id = p_c,
		session_id        = s_c,
		target_id         = t_c,
		url               = u_c,
		title             = ti_c,
		seq               = c.child_frames_seq,
	}
}

@(private = "file")
update_child_frame_info :: proc(c: ^Client, target_id, url, title: string) {
	sync.mutex_lock(&c.child_frames_mu)
	defer sync.mutex_unlock(&c.child_frames_mu)
	for k in c.child_frames {
		cf := &c.child_frames[k]
		if cf.target_id == target_id {
			if len(url) > 0 {
				delete(cf.url, c.allocator)
				cf.url, _ = strings.clone(url, c.allocator)
			}
			delete(cf.title, c.allocator)
			cf.title, _ = strings.clone(title, c.allocator)
		}
	}
}

@(private = "file")
update_child_frame_url_by_session :: proc(c: ^Client, child_session_id, url: string) {
	sync.mutex_lock(&c.child_frames_mu)
	defer sync.mutex_unlock(&c.child_frames_mu)
	if cf, ok := &c.child_frames[child_session_id]; ok {
		delete(cf.url, c.allocator)
		cf.url, _ = strings.clone(url, c.allocator)
	}
}

@(private = "file")
remove_child_frame_by_session :: proc(c: ^Client, child_session_id: string) {
	sync.mutex_lock(&c.child_frames_mu)
	found_k := ""
	found := false
	cf: Child_Frame_Session
	for k, v in c.child_frames {
		if k == child_session_id {
			found_k = k
			cf = v
			found = true
			break
		}
	}
	if found {
		delete_key(&c.child_frames, found_k)
		delete(found_k, c.allocator)
		delete(cf.parent_session_id, c.allocator)
		delete(cf.session_id, c.allocator)
		delete(cf.target_id, c.allocator)
		delete(cf.url, c.allocator)
		delete(cf.title, c.allocator)
	}
	sync.mutex_unlock(&c.child_frames_mu)

	// P1-1: Reap per-session telemetry bucket for detached OOPIF outside `child_frames_mu`.
	if found && len(child_session_id) > 0 {
		session_telemetry_remove(c, child_session_id)
	}
}

@(private = "file")
remove_child_frame_by_target :: proc(c: ^Client, target_id: string) {
	detached_sids, derr := make([dynamic]string, 0, 2, c.allocator)
	if derr != .None {
		return
	}
	defer {
		for sid in detached_sids {
			delete(sid, c.allocator)
		}
		delete(detached_sids)
	}

	sync.mutex_lock(&c.child_frames_mu)
	to_remove, err := make([dynamic]string, 0, 2, c.allocator)
	if err == .None {
		for k, v in c.child_frames {
			if v.target_id == target_id {
				_, _ = append(&to_remove, k)
			}
		}
		for k in to_remove {
			if cf, ok := c.child_frames[k]; ok {
				delete_key(&c.child_frames, k)
				if sid_c, serr := strings.clone(cf.session_id, c.allocator); serr == .None {
					_, _ = append(&detached_sids, sid_c)
				}
				delete(k, c.allocator)
				delete(cf.parent_session_id, c.allocator)
				delete(cf.session_id, c.allocator)
				delete(cf.target_id, c.allocator)
				delete(cf.url, c.allocator)
				delete(cf.title, c.allocator)
			}
		}
		delete(to_remove)
	}
	sync.mutex_unlock(&c.child_frames_mu)

	// P1-1: Reap per-session telemetry buckets for every detached OOPIF outside `child_frames_mu`.
	for sid in detached_sids {
		if len(sid) > 0 {
			session_telemetry_remove(c, sid)
		}
	}
}

// Look up metadata for a single attached OOPIF child session (used to walk nested OOPIF parent chains).
@(require_results)
child_frame_lookup :: proc(
	c: ^Client,
	child_session_id: string,
	allocator: mem.Allocator,
) -> (Child_Frame_Session, bool) {
	if c == nil || len(child_session_id) == 0 {
		return {}, false
	}
	sync.mutex_lock(&c.child_frames_mu)
	defer sync.mutex_unlock(&c.child_frames_mu)
	cf, ok := c.child_frames[child_session_id]
	if !ok {
		return {}, false
	}
	p_c, _ := strings.clone(cf.parent_session_id, allocator)
	s_c, _ := strings.clone(cf.session_id, allocator)
	t_c, _ := strings.clone(cf.target_id, allocator)
	u_c, _ := strings.clone(cf.url, allocator)
	ti_c, _ := strings.clone(cf.title, allocator)
	return Child_Frame_Session{
		parent_session_id = p_c,
		session_id        = s_c,
		target_id         = t_c,
		url               = u_c,
		title             = ti_c,
		seq               = cf.seq,
	}, true
}

child_frame_session_destroy :: proc(cf: ^Child_Frame_Session, allocator: mem.Allocator) {
	if cf == nil || allocator.procedure == nil {
		return
	}
	delete(cf.parent_session_id, allocator)
	delete(cf.session_id, allocator)
	delete(cf.target_id, allocator)
	delete(cf.url, allocator)
	delete(cf.title, allocator)
	cf^ = {}
}

// Return all attached OOPIF child frame sessions descending from `parent_session_id` (sorted by attach order).
@(require_results)
child_frames_for_parent :: proc(
	c: ^Client,
	parent_session_id: string,
	allocator: mem.Allocator,
) -> []Child_Frame_Session {
	if c == nil || len(parent_session_id) == 0 {
		return nil
	}
	sync.mutex_lock(&c.child_frames_mu)
	defer sync.mutex_unlock(&c.child_frames_mu)

	if len(c.child_frames) == 0 {
		return nil
	}
	out, merr := make([dynamic]Child_Frame_Session, 0, 4, allocator)
	if merr != .None {
		return nil
	}
	frontier, ferr := make([dynamic]string, 0, 4, allocator)
	if ferr != .None {
		delete(out)
		return nil
	}
	defer delete(frontier)
	_, _ = append(&frontier, parent_session_id)

	seen, serr := make(map[string]struct{}, 8, allocator)
	if serr != .None {
		delete(out)
		return nil
	}
	defer delete(seen)
	seen[parent_session_id] = {}

	head := 0
	for head < len(frontier) {
		cur_parent := frontier[head]
		head += 1
		for _, cf in c.child_frames {
			if cf.parent_session_id != cur_parent {
				continue
			}
			if _, dup := seen[cf.session_id]; dup {
				continue
			}
			seen[cf.session_id] = {}
			_, _ = append(&frontier, cf.session_id)
			p_c, _ := strings.clone(cf.parent_session_id, allocator)
			s_c, _ := strings.clone(cf.session_id, allocator)
			t_c, _ := strings.clone(cf.target_id, allocator)
			u_c, _ := strings.clone(cf.url, allocator)
			ti_c, _ := strings.clone(cf.title, allocator)
			_, _ = append(&out, Child_Frame_Session{
				parent_session_id = p_c,
				session_id        = s_c,
				target_id         = t_c,
				url               = u_c,
				title             = ti_c,
				seq               = cf.seq,
			})
		}
	}

	if len(out) > 1 {
		slice.sort_by(out[:], proc(a, b: Child_Frame_Session) -> bool {
			return a.seq < b.seq
		})
	}
	return out[:]
}

@(require_results)
child_frame_exists :: proc(c: ^Client, parent_session_id, child_session_id: string) -> bool {
	if c == nil || len(child_session_id) == 0 {
		return false
	}
	frames := child_frames_for_parent(c, parent_session_id, c.allocator)
	defer child_frame_sessions_destroy(frames, c.allocator)
	for f in frames {
		if f.session_id == child_session_id {
			return true
		}
	}
	return false
}

child_frames_remove_for_parent :: proc(c: ^Client, parent_session_id: string) {
	if c == nil || len(parent_session_id) == 0 {
		return
	}
	frames := child_frames_for_parent(c, parent_session_id, c.allocator)
	defer child_frame_sessions_destroy(frames, c.allocator)
	for f in frames {
		remove_child_frame_by_session(c, f.session_id)
	}
}

child_frame_sessions_destroy :: proc(entries: []Child_Frame_Session, allocator: mem.Allocator) {
	for cf in entries {
		delete(cf.parent_session_id, allocator)
		delete(cf.session_id, allocator)
		delete(cf.target_id, allocator)
		delete(cf.url, allocator)
		delete(cf.title, allocator)
	}
	delete(entries, allocator)
}

@(private = "file")
has_child_frame_target :: proc(c: ^Client, parent_session_id, target_id: string) -> bool {
	if c == nil || len(target_id) == 0 {
		return false
	}
	sync.mutex_lock(&c.child_frames_mu)
	defer sync.mutex_unlock(&c.child_frames_mu)
	for _, cf in c.child_frames {
		if cf.target_id == target_id && (len(parent_session_id) == 0 || cf.parent_session_id == parent_session_id) {
			return true
		}
	}
	return false
}

@(private = "file")
evict_inflight_for_frame :: proc(c: ^Client, session_id, frame_id: string) {
	if c == nil || len(frame_id) == 0 {
		return
	}
	tel := session_telemetry_acquire(c, session_id, false)
	if tel == nil {
		return
	}
	defer session_telemetry_release(c, tel)

	sync.mutex_lock(&tel.mu)
	defer sync.mutex_unlock(&tel.mu)

	if len(tel.inflight_requests) == 0 {
		return
	}
	to_remove, err := make([dynamic]string, 0, 4, tel.allocator)
	if err != .None {
		return
	}
	defer delete(to_remove)
	for k, v in tel.inflight_requests {
		if v.frame_id == frame_id {
			_, _ = append(&to_remove, k)
		}
	}
	if len(to_remove) == 0 {
		return
	}
	for k in to_remove {
		if v, ok := tel.inflight_requests[k]; ok {
			delete_key(&tel.inflight_requests, k)
			delete(k, tel.allocator)
			delete(v.frame_id, tel.allocator)
			if tel.inflight_count > 0 {
				tel.inflight_count -= 1
			}
		}
	}
	tel.last_network_ns = time.tick_now()._nsec
}

@(private = "file")
evict_completed_document_inflight :: proc(tel: ^Session_Telemetry) {
	if tel == nil || len(tel.inflight_requests) == 0 {
		return
	}
	to_remove, err := make([dynamic]string, 0, 4, tel.allocator)
	if err != .None {
		return
	}
	defer delete(to_remove)
	for k, v in tel.inflight_requests {
		if !v.is_document {
			continue
		}
		if v.slot >= 0 && v.slot < NETWORK_RING_CAP &&
		   tel.network_ring[v.slot].request_id == k &&
		   tel.network_ring[v.slot].status > 0 {
			_, _ = append(&to_remove, k)
		}
	}
	if len(to_remove) == 0 {
		return
	}
	for k in to_remove {
		if v, ok := tel.inflight_requests[k]; ok {
			delete_key(&tel.inflight_requests, k)
			delete(k, tel.allocator)
			delete(v.frame_id, tel.allocator)
			if tel.inflight_count > 0 {
				tel.inflight_count -= 1
			}
		}
	}
	tel.last_network_ns = time.tick_now()._nsec
}

@(private = "file")
remove_inflight :: proc(tel: ^Session_Telemetry, req_id: string) {
	found_k := ""
	found := false
	found_v: Inflight_Request
	for k, v in tel.inflight_requests {
		if k == req_id {
			found_k = k
			found_v = v
			found = true
			break
		}
	}
	if found {
		delete_key(&tel.inflight_requests, found_k)
		delete(found_k, tel.allocator)
		delete(found_v.frame_id, tel.allocator)
		if tel.inflight_count > 0 {
			tel.inflight_count -= 1
		}
	}
}
