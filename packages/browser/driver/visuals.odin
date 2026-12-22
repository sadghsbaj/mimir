#+vet explicit-allocators
package browser_driver

import "core:encoding/base64"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "mimir:arena"
import json "../../json"
import cdp "mimir_browser:cdp"
import bproc "mimir_browser:proc"

Screenshot_Mode :: enum u8 {
	Viewport  = 0,
	Full_Page = 1,
	Selector  = 2,
}

Screenshot_Format :: enum u8 {
	PNG  = 0,
	JPEG = 1,
}

Screenshot_Options :: struct {
	mode:     Screenshot_Mode,
	format:   Screenshot_Format,
	selector: string,
	quality:  int, // 1..100 for JPEG
}

Screencast_Options :: struct {
	quality:         int, // default 75
	max_width:       int,
	max_height:      int,
	every_nth_frame: int, // default 1
}

Screencast_Frame_Meta :: struct {
	filename:  string,
	timestamp: f64,
}

Screencast_State :: struct {
	mu:         sync.Mutex,
	frames_dir: string,
	session_id: string,
	frames:     [dynamic]Screencast_Frame_Meta,
	active:     bool,
	allocator:  mem.Allocator,
}

Recording_Result :: struct {
	frames_dir:    string,
	ffconcat_path: string,
	mp4_path:      string,
	frame_count:   int,
	mp4_assembled: bool,
	allocator:     mem.Allocator,
}

recording_result_destroy :: proc(r: ^Recording_Result) {
	if r == nil || r.allocator.procedure == nil {
		return
	}
	a := r.allocator
	delete(r.frames_dir, a)
	delete(r.ffconcat_path, a)
	delete(r.mp4_path, a)
	r^ = {}
}

// Ensure `<dir>/.gitignore` exists with `"*\n"` so ephemeral E2E artifacts are never committed.
ensure_artifacts_gitignore :: proc(dir: string, allocator: mem.Allocator) {
	if len(dir) == 0 {
		return
	}
	if !os.is_directory(dir) {
		if mk_err := os.make_directory_all(dir, os.perm(0o755)); mk_err != nil && !os.is_directory(dir) {
			return
		}
	}
	gi_path, err := filepath.join({dir, ".gitignore"}, allocator)
	if err != .None {
		return
	}
	defer delete(gi_path, allocator)
	if !os.exists(gi_path) {
		_ = os.write_entire_file(gi_path, transmute([]u8)string("*\n"))
	}
}

// Capture a PNG/JPEG screenshot (`viewport`, `full_page`, or `selector`) to `out_path`.
@(require_results)
screenshot :: proc(
	s: ^Session,
	out_path: string,
	opts: Screenshot_Options = {},
) -> Driver_Error {
	if s == nil || len(out_path) == 0 {
		return .Invalid_Argument
	}

	parent := filepath.dir(out_path)
	if len(parent) > 0 && parent != "." && !os.is_directory(parent) {
		if mk_err := os.make_directory_all(parent, os.perm(0o755)); mk_err != nil && !os.is_directory(parent) {
			return .IO_Error
		}
	}

	has_clip := false
	clip_x, clip_y, clip_w, clip_h: f64
	if opts.mode == .Selector {
		if len(opts.selector) == 0 {
			return .Invalid_Argument
		}
		tgt, terr := wait_actionable(
			s,
			opts.selector,
			Actionability_Req{need_visible = true, need_scroll = true, need_stable = true},
			0,
		)
		defer {
			action_target_destroy(&tgt)
			release_step_objects(s)
		}
		if terr != .None {
			return terr
		}
		has_clip = true
		clip_x = tgt.left
		clip_y = tgt.top
		clip_w = tgt.width
		clip_h = tgt.height
	}

	w: cdp.JSON_Writer
	if cdp.jw_init(&w, 256, s.allocator) != .None {
		return .Alloc_Failed
	}
	defer cdp.jw_destroy(&w)

	cdp.jw_begin_object(&w)
	cdp.jw_kv_string(&w, "format", "jpeg" if opts.format == .JPEG else "png")
	if opts.format == .JPEG {
		q := opts.quality if (opts.quality >= 1 && opts.quality <= 100) else 80
		cdp.jw_kv_int(&w, "quality", i64(q))
	}
	if opts.mode == .Full_Page {
		cdp.jw_kv_bool(&w, "captureBeyondViewport", true)
	}
	if has_clip {
		cdp.jw_key(&w, "clip")
		cdp.jw_begin_object(&w)
		cdp.jw_kv_float(&w, "x", clip_x)
		cdp.jw_kv_float(&w, "y", clip_y)
		cdp.jw_kv_float(&w, "width", clip_w)
		cdp.jw_kv_float(&w, "height", clip_h)
		cdp.jw_kv_float(&w, "scale", 1.0)
		cdp.jw_end_object(&w)
	}
	cdp.jw_end_object(&w)

	res, cerr := cdp.call(
		s.cdp,
		s.session_id,
		"Page.captureScreenshot",
		cdp.jw_string(&w),
		15_000,
		s.allocator,
	)
	defer cdp.call_result_destroy(&res)
	if cerr != .None || !res.ok {
		set_session_error(s, res.remote_error_msg)
		return .CDP_Failed
	}

	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 8 * mem.Megabyte}) != nil {
		return .Alloc_Failed
	}
	defer arena.destroy(&a)

	obj, ok := cdp.parse_result_object(&a, res.raw_frame)
	if !ok {
		return .CDP_Failed
	}
	b64_data, has_data := json.object_get_string(obj, "data")
	if !has_data || len(b64_data) == 0 {
		return .CDP_Failed
	}

	raw_img, derr := base64.decode(b64_data, allocator = s.allocator)
	if derr != nil {
		return .IO_Error
	}
	defer delete(raw_img, s.allocator)

	if werr := os.write_entire_file(out_path, raw_img); werr != nil {
		return .IO_Error
	}
	return .None
}

// Async callback invoked on CDP's async worker thread AFTER Page.screencastFrameAck was already sent.
@(private = "file")
screencast_frame_callback :: proc(
	client: ^cdp.Client,
	ev: ^cdp.Screencast_Frame_Event,
	user_data: rawptr,
) {
	_ = client
	st := (^Screencast_State)(user_data)
	if st == nil || ev == nil || len(ev.data_b64) == 0 {
		return
	}
	alloc := st.allocator

	sync.mutex_lock(&st.mu)
	if !st.active || ev.session_id != st.session_id {
		sync.mutex_unlock(&st.mu)
		return
	}
	frame_num := len(st.frames) + 1
	fname := fmt.aprintf("frame-%04d.jpg", frame_num, allocator = alloc)
	fpath, jerr := filepath.join({st.frames_dir, fname}, alloc)
	if jerr != .None {
		delete(fname, alloc)
		sync.mutex_unlock(&st.mu)
		return
	}
	_, app_err := append(&st.frames, Screencast_Frame_Meta{
		filename  = fname,
		timestamp = ev.timestamp,
	})
	sync.mutex_unlock(&st.mu)

	if app_err != .None {
		delete(fname, alloc)
		delete(fpath, alloc)
		return
	}

	raw_jpg, derr := base64.decode(ev.data_b64, allocator = alloc)
	if derr == nil {
		_ = os.write_entire_file(fpath, raw_jpg)
		delete(raw_jpg, alloc)
	}
	delete(fpath, alloc)
}

record_start :: proc(
	s: ^Session,
	frames_dir: string,
	opts: Screencast_Options = {},
) -> Driver_Error {
	if s == nil || len(frames_dir) == 0 {
		return .Invalid_Argument
	}
	if s.screencast != nil {
		prev, _ := record_stop(s, "")
		recording_result_destroy(&prev)
	}
	if !os.is_directory(frames_dir) {
		if mk_err := os.make_directory_all(frames_dir, os.perm(0o755)); mk_err != nil && !os.is_directory(frames_dir) {
			return .IO_Error
		}
	}

	st, err := new(Screencast_State, s.allocator)
	if err != .None {
		return .Alloc_Failed
	}
	frames, ferr := make([dynamic]Screencast_Frame_Meta, 0, 64, s.allocator)
	if ferr != .None {
		free(st, s.allocator)
		return .Alloc_Failed
	}
	dir_c, _ := strings.clone(frames_dir, s.allocator)
	sid_c, _ := strings.clone(s.session_id, s.allocator)
	st.frames_dir = dir_c
	st.session_id = sid_c
	st.frames = frames
	st.active = true
	st.allocator = s.allocator
	s.screencast = st

	cdp.set_screencast_handler(s.cdp, screencast_frame_callback, st)

	w: cdp.JSON_Writer
	if cdp.jw_init(&w, 160, s.allocator) != .None {
		return .Alloc_Failed
	}
	defer cdp.jw_destroy(&w)

	q := opts.quality if (opts.quality >= 1 && opts.quality <= 100) else 75
	mw := opts.max_width if opts.max_width > 0 else s.viewport_width
	mh := opts.max_height if opts.max_height > 0 else s.viewport_height
	nth := opts.every_nth_frame if opts.every_nth_frame > 0 else 1

	cdp.jw_begin_object(&w)
	cdp.jw_kv_string(&w, "format", "jpeg")
	cdp.jw_kv_int(&w, "quality", i64(q))
	cdp.jw_kv_int(&w, "maxWidth", i64(mw))
	cdp.jw_kv_int(&w, "maxHeight", i64(mh))
	cdp.jw_kv_int(&w, "everyNthFrame", i64(nth))
	cdp.jw_end_object(&w)

	res, cerr := cdp.call(
		s.cdp,
		s.session_id,
		"Page.startScreencast",
		cdp.jw_string(&w),
		5000,
		s.allocator,
	)
	defer cdp.call_result_destroy(&res)
	if cerr != .None || !res.ok {
		set_session_error(s, res.remote_error_msg)
		return .CDP_Failed
	}
	return .None
}

// Stop screencast, emit `ffconcat.txt`, and optionally assemble `.mp4` via direct `execve` of `ffmpeg` (zero shell!).
@(require_results)
record_stop :: proc(
	s: ^Session,
	mp4_out_path: string = "",
	allocator: mem.Allocator = {},
) -> (Recording_Result, Driver_Error) {
	if s == nil || s.screencast == nil {
		return {}, .None
	}
	out_alloc := allocator if allocator.procedure != nil else s.allocator

	res_stop, _ := cdp.call(s.cdp, s.session_id, "Page.stopScreencast", "{}", 5000, s.allocator)
	cdp.call_result_destroy(&res_stop)

	st := s.screencast
	s.screencast = nil

	sync.mutex_lock(&st.mu)
	st.active = false
	sync.mutex_unlock(&st.mu)

	cdp.set_screencast_handler(s.cdp, nil, nil)

	// Build ffconcat.txt from collected frames.
	ffconcat_path, jerr := filepath.join({st.frames_dir, "ffconcat.txt"}, out_alloc)
	if jerr != .None {
		destroy_screencast_state(st)
		return {}, .Alloc_Failed
	}

	frame_count := len(st.frames)
	if frame_count > 0 {
		b := strings.builder_make(0, 512, out_alloc)
		defer strings.builder_destroy(&b)
		strings.write_string(&b, "ffconcat version 1.0\n")
		for f, i in st.frames {
			fmt.sbprintf(&b, "file '%s'\n", f.filename)
			dur := 0.1
			if i + 1 < frame_count && st.frames[i + 1].timestamp > f.timestamp {
				d := st.frames[i + 1].timestamp - f.timestamp
				if d >= 0.01 && d <= 10.0 {
					dur = d
				}
			}
			fmt.sbprintf(&b, "duration %.3f\n", dur)
		}
		// Repeat last file per ffmpeg concat demuxer requirement so final frame holds duration.
		fmt.sbprintf(&b, "file '%s'\n", st.frames[frame_count - 1].filename)
		_ = os.write_entire_file(ffconcat_path, transmute([]u8)strings.to_string(b))
	}

	mp4_assembled := false
	mp4_final := ""
	if len(mp4_out_path) > 0 && frame_count > 0 {
		if ffmpeg_bin, ok := bproc.find_in_path("ffmpeg", out_alloc); ok {
			defer delete(ffmpeg_bin, out_alloc)
			mp4_dir := filepath.dir(mp4_out_path)
			if len(mp4_dir) > 0 && mp4_dir != "." {
				_ = os.make_directory_all(mp4_dir, os.perm(0o755))
			}

			argv := [?]string{
				ffmpeg_bin,
				"-y",
				"-f", "concat",
				"-safe", "0",
				"-i", ffconcat_path,
				"-vf", "pad=ceil(iw/2)*2:ceil(ih/2)*2",
				"-c:v", "libx264",
				"-pix_fmt", "yuv420p",
				"-movflags", "+faststart",
				mp4_out_path,
			}
			child, serr := bproc.spawn_process(
				bproc.Spawn_Options{
					argv                 = argv[:],
					merge_stdout_to_null = true,
					capture_stderr       = true,
					new_process_group    = true,
					pdeathsig_kill       = true,
				},
				out_alloc,
			)
			if serr == .None {
				// Drain stderr while waiting up to 15s for ffmpeg to finish.
				drain: [1024]u8 = ---
				for _ in 0 ..< 300 {
					n, eof, _, _ := bproc.poll_fd_read(child.stderr_fd, drain[:], 50)
					_ = n
					if bproc.try_wait(&child) || eof {
						break
					}
				}
				if !bproc.wait_timeout(&child, 1000) {
					_ = bproc.signal_process_group(child.pgid, .Kill)
					_ = bproc.wait_timeout(&child, 500)
				}
				bproc.close_fd(child.stderr_fd)
				if !child.alive && child.exit_code == 0 && os.is_file(mp4_out_path) {
					mp4_assembled = true
					mp4_final, _ = strings.clone(mp4_out_path, out_alloc)
				}
			}
		}
	}

	dir_out, _ := strings.clone(st.frames_dir, out_alloc)
	destroy_screencast_state(st)

	return Recording_Result{
		frames_dir    = dir_out,
		ffconcat_path = ffconcat_path,
		mp4_path      = mp4_final,
		frame_count   = frame_count,
		mp4_assembled = mp4_assembled,
		allocator     = out_alloc,
	}, .None
}

@(private = "file")
destroy_screencast_state :: proc(st: ^Screencast_State) {
	if st == nil {
		return
	}
	a := st.allocator
	for f in st.frames {
		delete(f.filename, a)
	}
	delete(st.frames)
	delete(st.frames_dir, a)
	delete(st.session_id, a)
	free(st, a)
}
