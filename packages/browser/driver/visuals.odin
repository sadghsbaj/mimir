#+vet explicit-allocators
package browser_driver

import "core:encoding/base64"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:time"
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
	mode:       Screenshot_Mode,
	format:     Screenshot_Format,
	selector:   string,
	quality:    int, // 1..100 for JPEG
	timeout_ms: int,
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

// Hard bounds on screencast frames & disk bytes to prevent unbounded disk/RAM growth.
MAX_SCREENCAST_FRAMES :: 3600
MAX_SCREENCAST_TOTAL_BYTES :: 256 * 1024 * 1024

Screencast_State :: struct {
	mu:          sync.Mutex,
	frames_dir:  string,
	session_id:  string,
	frames:      [dynamic]Screencast_Frame_Meta,
	next_seq:    int,
	total_bytes: i64,
	cap_reached: bool,
	active:      bool,
	allocator:   mem.Allocator,
}

// Pure cap predicate for screencast frames & total bytes (unit-testable without Chrome).
@(require_results)
screencast_should_accept_frame :: proc "contextless" (
	recorded_frames: int,
	total_bytes: i64,
	next_frame_bytes: int,
) -> bool {
	if next_frame_bytes <= 0 {
		return false
	}
	if recorded_frames < 0 || recorded_frames >= MAX_SCREENCAST_FRAMES {
		return false
	}
	if total_bytes < 0 || i64(next_frame_bytes) > i64(MAX_SCREENCAST_TOTAL_BYTES) - total_bytes {
		return false
	}
	return true
}

Recording_Result :: struct {
	frames_dir:    string,
	ffconcat_path: string,
	mp4_path:      string,
	warning:       string,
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
	delete(r.warning, a)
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

// B-P0-4: Enforce confinement for driver artifact paths whenever `s.artifacts_dir` or `s.workspace_root` is set.
@(private = "file")
confine_driver_output :: proc(s: ^Session, out_path: string, allocator: mem.Allocator) -> (string, Driver_Error) {
	root := s.artifacts_dir if len(s.artifacts_dir) > 0 else s.workspace_root
	if len(root) == 0 {
		c, err := strings.clone(out_path, allocator)
		if err != .None {
			return "", .Alloc_Failed
		}
		return c, .None
	}
	return confine_path_to_workspace(root, out_path, allocator)
}

// Capture a PNG/JPEG screenshot (`viewport`, `full_page`, or `selector`) to `out_path`.
// B-P0-2: Selector screenshots use top-document `(doc_left, doc_top)` + `captureBeyondViewport: true`!
@(require_results)
screenshot :: proc(
	s: ^Session,
	out_path: string,
	opts: Screenshot_Options = {},
) -> Driver_Error {
	if s == nil || len(out_path) == 0 {
		return .Invalid_Argument
	}
	clear_session_error(s)

	safe_path, perr := confine_driver_output(s, out_path, s.allocator)
	if perr != .None {
		msg := fmt.aprintf("screenshot path %q escapes workspace root", out_path, allocator = s.allocator)
		set_session_error(s, msg)
		delete(msg, s.allocator)
		return perr
	}
	defer delete(safe_path, s.allocator)

	parent := filepath.dir(safe_path)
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
			opts.timeout_ms,
		)
		defer {
			release_step_objects_on(s, tgt.owner_session_id)
			action_target_destroy(&tgt)
		}
		if terr != .None {
			return terr
		}
		has_clip = true
		clip_x = tgt.doc_left
		clip_y = tgt.doc_top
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
	if opts.mode == .Full_Page || has_clip {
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

	call_to := opts.timeout_ms if opts.timeout_ms > 0 else 15_000
	res, cerr := cdp.call(
		s.cdp,
		s.session_id,
		"Page.captureScreenshot",
		cdp.jw_string(&w),
		call_to,
		s.allocator,
	)
	defer cdp.call_result_destroy(&res)
	if cerr != .None || !res.ok {
		set_session_error(s, res.remote_error_msg)
		return .Timeout if cerr == .Timeout else .CDP_Failed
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

	if werr := os.write_entire_file(safe_path, raw_img); werr != nil {
		return .IO_Error
	}
	return .None
}

// B-P0-1: Executed on CDP async worker thread AFTER Page.screencastFrameAck was already sent.
// Writes JPEG bytes to disk BEFORE appending metadata to `st.frames` (so ffmpeg never sees half-written files!).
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
	if !st.active || st.cap_reached || ev.session_id != st.session_id {
		sync.mutex_unlock(&st.mu)
		return
	}
	if len(st.frames) >= MAX_SCREENCAST_FRAMES || st.next_seq >= MAX_SCREENCAST_FRAMES || st.total_bytes >= i64(MAX_SCREENCAST_TOTAL_BYTES) {
		st.cap_reached = true
		sync.mutex_unlock(&st.mu)
		return
	}
	st.next_seq += 1
	frame_num := st.next_seq
	frames_dir_copy, d_err := strings.clone(st.frames_dir, alloc)
	sync.mutex_unlock(&st.mu)
	if d_err != .None {
		return
	}
	defer delete(frames_dir_copy, alloc)

	fname := fmt.aprintf("frame-%04d.jpg", frame_num, allocator = alloc)
	fpath, jerr := filepath.join({frames_dir_copy, fname}, alloc)
	if jerr != .None {
		delete(fname, alloc)
		return
	}
	defer delete(fpath, alloc)

	raw_jpg, derr := base64.decode(ev.data_b64, allocator = alloc)
	if derr != nil {
		delete(fname, alloc)
		return
	}
	jpg_len := len(raw_jpg)

	// Enforce frame-count & aggregate-byte caps BEFORE writing to disk.
	sync.mutex_lock(&st.mu)
	if !st.active || st.cap_reached || !screencast_should_accept_frame(len(st.frames), st.total_bytes, jpg_len) {
		st.cap_reached = true
		sync.mutex_unlock(&st.mu)
		delete(raw_jpg, alloc)
		delete(fname, alloc)
		return
	}
	st.total_bytes += i64(jpg_len)
	sync.mutex_unlock(&st.mu)

	werr := os.write_entire_file(fpath, raw_jpg)
	delete(raw_jpg, alloc)
	if werr != nil {
		sync.mutex_lock(&st.mu)
		st.total_bytes -= i64(jpg_len)
		sync.mutex_unlock(&st.mu)
		delete(fname, alloc)
		return
	}

	// Only record frame in `st.frames` AFTER write succeeded!
	sync.mutex_lock(&st.mu)
	if !st.active || len(st.frames) >= MAX_SCREENCAST_FRAMES {
		st.cap_reached = true
		sync.mutex_unlock(&st.mu)
		delete(fname, alloc)
		return
	}
	_, app_err := append(&st.frames, Screencast_Frame_Meta{
		filename  = fname,
		timestamp = ev.timestamp,
	})
	sync.mutex_unlock(&st.mu)
	if app_err != .None {
		delete(fname, alloc)
	}
}

record_start :: proc(
	s: ^Session,
	frames_dir: string,
	opts: Screencast_Options = {},
) -> Driver_Error {
	if s == nil || len(frames_dir) == 0 {
		return .Invalid_Argument
	}
	clear_session_error(s)
	safe_dir, perr := confine_driver_output(s, frames_dir, s.allocator)
	if perr != .None {
		set_session_error(s, "record_start frames_dir escapes artifacts/workspace root")
		return perr
	}
	defer delete(safe_dir, s.allocator)

	if s.screencast != nil {
		prev, _ := record_stop(s, "")
		recording_result_destroy(&prev)
	}
	if !os.is_directory(safe_dir) {
		if mk_err := os.make_directory_all(safe_dir, os.perm(0o755)); mk_err != nil && !os.is_directory(safe_dir) {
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
	dir_c, _ := strings.clone(safe_dir, s.allocator)
	sid_c, _ := strings.clone(s.session_id, s.allocator)
	st.frames_dir = dir_c
	st.session_id = sid_c
	st.frames = frames
	st.active = true
	st.allocator = s.allocator
	s.screencast = st

	cdp.set_screencast_handler(s.cdp, screencast_frame_callback, st, s.session_id)

	w: cdp.JSON_Writer
	if cdp.jw_init(&w, 160, s.allocator) != .None {
		cdp.set_screencast_handler(s.cdp, nil, nil, s.session_id)
		s.screencast = nil
		destroy_screencast_state(st)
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
		// B-P1-8: Clean up handler & state immediately if Page.startScreencast fails!
		cdp.set_screencast_handler(s.cdp, nil, nil, s.session_id)
		s.screencast = nil
		destroy_screencast_state(st)
		set_session_error(s, res.remote_error_msg)
		return .CDP_Failed
	}
	return .None
}

// B-P1-8: Spawn `argv` in its own PGID with continuous stderr drain up to a real wall-clock deadline!
// Never aborts healthy long-output encodes based on read count, and SIGKILLs + reaps on deadline expiry.
@(private)
run_argv_with_deadline :: proc(
	argv: []string,
	timeout_ms: int,
	allocator: mem.Allocator,
) -> (exit_code: i32, timed_out: bool, err: bproc.Proc_Error) {
	child, serr := bproc.spawn_process(
		bproc.Spawn_Options{
			argv                 = argv,
			merge_stdout_to_null = true,
			capture_stderr       = true,
			new_process_group    = true,
			pdeathsig_kill       = true,
		},
		allocator,
	)
	if serr != .None {
		return -1, false, serr
	}

	eff_ms := timeout_ms if timeout_ms > 0 else 15_000
	deadline := time.Tick{
		_nsec = time.tick_now()._nsec + i64(eff_ms) * i64(time.Millisecond),
	}
	drain: [2048]u8 = ---
	for {
		if bproc.try_wait(&child) {
			bproc.close_fd(child.stderr_fd)
			return child.exit_code, false, .None
		}
		now := time.tick_now()
		if now._nsec >= deadline._nsec {
			break
		}
		rem_ms := int(time.tick_diff(now, deadline) / time.Millisecond)
		if rem_ms <= 0 {
			break
		}
		if child.stderr_fd >= 0 {
			_, eof, _, rerr := bproc.poll_fd_read(child.stderr_fd, drain[:], min(rem_ms, 100))
			if eof || rerr {
				bproc.close_fd(child.stderr_fd)
				child.stderr_fd = -1
			}
		} else {
			if bproc.wait_timeout(&child, rem_ms) {
				return child.exit_code, false, .None
			}
			break
		}
	}

	_ = bproc.signal_process_group(child.pgid, .Kill)
	_ = bproc.wait_timeout(&child, 500)
	bproc.close_fd(child.stderr_fd)
	return child.exit_code, true, .None
}

// Escape single quotes inside ffconcat `file '...'` entries (`'` -> `'\''`).
@(private)
write_ffconcat_file_line :: proc(b: ^strings.Builder, name: string) {
	strings.write_string(b, "file '")
	for i in 0 ..< len(name) {
		if name[i] == '\'' {
			strings.write_string(b, `'\''`)
		} else {
			strings.write_byte(b, name[i])
		}
	}
	strings.write_string(b, "'\n")
}

// Stop screencast, wait for all in-flight frame writes (B-P0-1), emit `ffconcat.txt` (when frames > 0),
// and optionally assemble `.mp4` via direct `execve` of `ffmpeg` using a real 15s wall-clock deadline (B-P1-8)!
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

	safe_mp4 := ""
	if len(mp4_out_path) > 0 {
		p, perr := confine_driver_output(s, mp4_out_path, out_alloc)
		if perr != .None {
			set_session_error(s, "record_stop mp4_out_path escapes artifacts/workspace root")
			return {}, perr
		}
		safe_mp4 = p
	}
	defer if len(safe_mp4) > 0 {
		delete(safe_mp4, out_alloc)
	}

	st := s.screencast
	s.screencast = nil
	sid := st.session_id

	// P0-1: Always stop & unregister on `st.session_id` (NOT `s.session_id`, which may have switched tabs!)
	res_stop, _ := cdp.call(s.cdp, sid, "Page.stopScreencast", "{}", 5000, s.allocator)
	cdp.call_result_destroy(&res_stop)

	// B-P0-1: Mark inactive AND unregister per-session handler which waits for ALL in-flight
	// screencast callbacks to finish writing JPEG files BEFORE touching `st.frames` or spawning `ffmpeg`!
	sync.mutex_lock(&st.mu)
	st.active = false
	sync.mutex_unlock(&st.mu)
	cdp.set_screencast_handler(s.cdp, nil, nil, sid)

	frame_count := len(st.frames)
	ffconcat_path := ""
	if frame_count > 0 {
		fp, jerr := filepath.join({st.frames_dir, "ffconcat.txt"}, out_alloc)
		if jerr != .None {
			destroy_screencast_state(st)
			return {}, .Alloc_Failed
		}
		b := strings.builder_make(0, 512, out_alloc)
		defer strings.builder_destroy(&b)
		strings.write_string(&b, "ffconcat version 1.0\n")
		for f, i in st.frames {
			write_ffconcat_file_line(&b, f.filename)
			dur := 0.1
			if i + 1 < frame_count && st.frames[i + 1].timestamp > f.timestamp {
				d := st.frames[i + 1].timestamp - f.timestamp
				if d >= 0.01 && d <= 10.0 {
					dur = d
				}
			}
			fmt.sbprintf(&b, "duration %.3f\n", dur)
		}
		write_ffconcat_file_line(&b, st.frames[frame_count - 1].filename)
		if os.write_entire_file(fp, transmute([]u8)strings.to_string(b)) == nil {
			ffconcat_path = fp
		} else {
			delete(fp, out_alloc)
		}
	}

	mp4_assembled := false
	mp4_final := ""
	warning := ""

	if len(safe_mp4) > 0 && frame_count > 0 && len(ffconcat_path) > 0 {
		if ffmpeg_bin, ok := bproc.find_in_path("ffmpeg", out_alloc); ok {
			defer delete(ffmpeg_bin, out_alloc)
			mp4_dir := filepath.dir(safe_mp4)
			if len(mp4_dir) > 0 && mp4_dir != "." && !os.is_directory(mp4_dir) {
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
				safe_mp4,
			}
			exit_code, timed_out, serr := run_argv_with_deadline(argv[:], 15_000, out_alloc)
			if serr == .None {
				if !timed_out && exit_code == 0 && os.is_file(safe_mp4) {
					mp4_assembled = true
					mp4_final, _ = strings.clone(safe_mp4, out_alloc)
				} else if timed_out {
					warning = fmt.aprintf(
						"ffmpeg timed out after 15000ms; raw JPEG keyframes kept in %s",
						st.frames_dir,
						allocator = out_alloc,
					)
				} else {
					warning = fmt.aprintf(
						"ffmpeg failed (exit=%d); raw JPEG keyframes kept in %s",
						exit_code,
						st.frames_dir,
						allocator = out_alloc,
					)
				}
			} else {
				warning = fmt.aprintf(
					"ffmpeg spawn failed (%v); raw JPEG keyframes kept in %s",
					serr,
					st.frames_dir,
					allocator = out_alloc,
				)
			}
		} else {
			warning = fmt.aprintf(
				"ffmpeg not found on PATH; raw JPEG keyframes kept in %s",
				st.frames_dir,
				allocator = out_alloc,
			)
		}
	}

	dir_out, _ := strings.clone(st.frames_dir, out_alloc)
	destroy_screencast_state(st)

	return Recording_Result{
		frames_dir    = dir_out,
		ffconcat_path = ffconcat_path,
		mp4_path      = mp4_final,
		warning       = warning,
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
