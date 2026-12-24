#+vet explicit-allocators
package browser_cdp

import "core:mem"
import "core:sync"
import "mimir:arena"
import "mimir:source"
import json "../../json"

CONSOLE_RING_CAP :: 256
EXCEPTION_RING_CAP :: 128
NETWORK_RING_CAP :: 512
DIALOG_RING_CAP :: 64
DOWNLOAD_RING_CAP :: 64
ASYNC_QUEUE_CAP :: 256
STYLESHEET_MAP_CAP :: 512

// Concept Red-Team B7: Chrome CDP payloads can contain JS lone UTF-16 surrogates
// and deep DOM/AX trees -> parse with allow_lone_surrogates = true and max_depth = 512.
CDP_JSON_PARSE_OPTIONS :: json.Parse_Options{
	allow_lone_surrogates = true,
	max_depth             = 512,
}

CDP_Error :: enum u8 {
	None = 0,
	Not_Connected,
	Closed,
	Timeout,
	Send_Failed,
	Protocol_Error,
	Remote_Error,
	Invalid_Response,
	Alloc_Failed,
}

Call_Result :: struct {
	raw_frame:         string,
	remote_error_msg:  string,
	remote_error_code: i64,
	allocator:         mem.Allocator,
	ok:                bool,
}

call_result_destroy :: proc(r: ^Call_Result) {
	if r == nil || r.allocator.procedure == nil {
		return
	}
	if len(r.raw_frame) > 0 {
		delete(r.raw_frame, r.allocator)
	}
	if len(r.remote_error_msg) > 0 {
		delete(r.remote_error_msg, r.allocator)
	}
	r^ = {}
}

// Parse a CDP response frame into `a` with B7 options and return its `"result"` object.
@(require_results)
parse_result_object :: proc(a: ^arena.Arena, raw_frame: string) -> (^json.Object, bool) {
	if a == nil || len(raw_frame) == 0 {
		return nil, false
	}
	sf := source.Source_File{text = raw_frame}
	pr := json.parse(a, &sf, nil, CDP_JSON_PARSE_OPTIONS)
	if pr.has_errors || pr.doc == nil || !pr.doc.has_root {
		return nil, false
	}
	root_obj, root_ok := json.value_object(&pr.doc.root)
	if !root_ok {
		return nil, false
	}
	res_obj, res_ok := json.object_get_object(root_obj, "result")
	return res_obj, res_ok
}

Console_Entry :: struct {
	level:        string,
	text:         string,
	source:       string,
	url:          string,
	timestamp_ms: f64,
	seq:          u64,
}

Exception_Entry :: struct {
	text:   string,
	url:    string,
	line:   i64,
	column: i64,
	seq:    u64,
}

Network_Entry :: struct {
	request_id:     string,
	method:         string,
	url:            string,
	resource_type:  string,
	error_text:     string,
	status:         i64,
	failed:         bool,
	seq:            u64,
	post_data_hash: u64,
	post_data_len:  int,
	timestamp_ms:   f64,
}

Dialog_Entry :: struct {
	dialog_type:    string,
	message:        string,
	default_prompt: string,
	handled:        bool,
	accepted:       bool,
}

Dialog_Policy :: enum u8 {
	Auto_Dismiss = 0,
	Auto_Accept  = 1,
}

Style_Sheet_Meta :: struct {
	style_sheet_id: string,
	source_url:     string,
	origin:         string,
	title:          string,
	start_line:     i64,
	start_column:   i64,
	is_inline:      bool,
	has_source_url: bool,
}

style_sheet_meta_destroy :: proc(m: ^Style_Sheet_Meta, allocator: mem.Allocator) {
	if m == nil || allocator.procedure == nil {
		return
	}
	delete(m.style_sheet_id, allocator)
	delete(m.source_url, allocator)
	delete(m.origin, allocator)
	delete(m.title, allocator)
	m^ = {}
}

Inflight_Request :: struct {
	slot:        int,
	frame_id:    string,
	is_document: bool,
}

Session_Telemetry :: struct {
	mu:                     sync.Mutex,
	allocator:              mem.Allocator,
	ref_count:              i64,  // Protected by Client.sessions_mu (eliminates remove vs reader UAF!)
	removed:                bool, // Protected by Client.sessions_mu

	console_ring:           [CONSOLE_RING_CAP]Console_Entry,
	console_head:           int,
	console_count:          int,
	console_seq:            u64,

	exception_ring:         [EXCEPTION_RING_CAP]Exception_Entry,
	exception_head:         int,
	exception_count:        int,
	exception_seq:          u64,

	network_ring:           [NETWORK_RING_CAP]Network_Entry,
	network_head:           int,
	network_count:          int,
	network_seq:            u64,

	dialog_ring:            [DIALOG_RING_CAP]Dialog_Entry,
	dialog_head:            int,
	dialog_count:           int,

	inflight_requests:      map[string]Inflight_Request, // requestId -> ring slot + frame metadata
	inflight_count:         i64,
	last_network_ns:        i64,

	style_sheets:           map[string]Style_Sheet_Meta, // styleSheetId -> header metadata (bounded at STYLESHEET_MAP_CAP)

	main_frame_id:          string,
	frame_navigated_seq:    u64,
	within_doc_seq:         u64,
	load_event_fired:       bool,
	dom_content_loaded:     bool,
	lifecycle_network_idle: bool,

	dialog_policy:          Dialog_Policy,
	has_next_dialog_action: bool,
	next_dialog_accept:     bool,
	has_next_dialog_prompt: bool,
	next_dialog_prompt:     string,
}

Fetch_Paused_Event :: struct {
	session_id:           string,
	request_id:           string,
	network_id:           string,
	url:                  string,
	method:               string,
	resource_type:        string,
	response_status_code: i64,
	allocator:            mem.Allocator,
}

Screencast_Frame_Event :: struct {
	session_id:    string,
	data_b64:      string,
	frame_session: i64,
	timestamp:     f64,
	device_width:  i64,
	device_height: i64,
	allocator:     mem.Allocator,
}

Dialog_Opening_Event :: struct {
	session_id:      string,
	accept:          bool,
	has_prompt_text: bool,
	prompt_text:     string,
	allocator:       mem.Allocator,
}

Download_State :: enum u8 {
	In_Progress = 0,
	Completed,
	Canceled,
}

Download_Entry :: struct {
	guid:               string,
	url:                string,
	suggested_filename: string,
	frame_id:           string,
	session_id:         string,
	total_bytes:        i64,
	received_bytes:     i64,
	state:              Download_State,
	seq:                u64,
}

Target_Info :: struct {
	target_id:          string,
	target_type:        string,
	title:              string,
	url:                string,
	browser_context_id: string,
	opener_id:          string,
	seq:                u64,
}

Child_Frame_Session :: struct {
	parent_session_id: string,
	session_id:        string,
	target_id:         string,
	url:               string,
	title:             string,
	seq:               u64,
}

@(private)
Child_Frame_Attach_Event :: struct {
	child_session_id: string,
	allocator:        mem.Allocator,
}

Fetch_Handler :: #type proc(client: ^Client, ev: ^Fetch_Paused_Event, user_data: rawptr)
Screencast_Handler :: #type proc(client: ^Client, ev: ^Screencast_Frame_Event, user_data: rawptr)

@(private)
Fetch_Handler_Entry :: struct {
	handler:   Fetch_Handler,
	user_data: rawptr,
}

@(private)
Screencast_Handler_Entry :: struct {
	handler:   Screencast_Handler,
	user_data: rawptr,
}

@(private)
Async_Event_Kind :: enum u8 {
	Fetch_Paused = 0,
	Screencast_Frame,
	Dialog_Handle,
	Child_Frame_Attach,
}

@(private)
Async_Event :: struct {
	kind:        Async_Event_Kind,
	fetch:       Fetch_Paused_Event,
	screencast:  Screencast_Frame_Event,
	dialog:      Dialog_Opening_Event,
	child_frame: Child_Frame_Attach_Event,
}

@(private)
async_event_destroy :: proc(ev: ^Async_Event) {
	switch ev.kind {
	case .Fetch_Paused:
		a := ev.fetch.allocator
		if a.procedure != nil {
			delete(ev.fetch.session_id, a)
			delete(ev.fetch.request_id, a)
			delete(ev.fetch.network_id, a)
			delete(ev.fetch.url, a)
			delete(ev.fetch.method, a)
			delete(ev.fetch.resource_type, a)
		}
	case .Screencast_Frame:
		a := ev.screencast.allocator
		if a.procedure != nil {
			delete(ev.screencast.session_id, a)
			delete(ev.screencast.data_b64, a)
		}
	case .Dialog_Handle:
		a := ev.dialog.allocator
		if a.procedure != nil {
			delete(ev.dialog.session_id, a)
			delete(ev.dialog.prompt_text, a)
		}
	case .Child_Frame_Attach:
		a := ev.child_frame.allocator
		if a.procedure != nil {
			delete(ev.child_frame.child_session_id, a)
		}
	}
}
