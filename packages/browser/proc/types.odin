#+vet explicit-allocators
package browser_proc

import "core:mem"
import "core:sync"
import "core:thread"

DIAG_X_BROWSER_NOT_FOUND :: "X9451"
STDERR_RING_CAP :: 16 * 1024 // 16 KiB bounded ring buffer

Proc_Error :: enum u8 {
	None = 0,
	Browser_Not_Found,
	Invalid_Args,
	Spawn_Failed,
	Exec_Failed,
	Startup_Timeout,
	Premature_Exit,
	DevTools_Parse_Failed,
	Dev_Server_Not_Ready,
	Profile_Dir_Failed,
	Unsupported_Platform,
	Alloc_Failed,
}

Sandbox_Mode :: enum u8 {
	Auto   = 0, // Auto-detect container / root -> adds --no-sandbox when needed.
	Always = 1, // Always run with sandbox enabled (never add --no-sandbox).
	Never  = 2, // Always pass --no-sandbox.
}

Process_Signal :: enum u8 {
	Term = 0,
	Kill = 1,
	Zero = 2,
}

Spawn_Options :: struct {
	argv:                   []string,
	cwd:                    string,
	env:                    []string, // Optional KEY=VALUE overrides appended to current environ.
	merge_stdout_to_null:   bool,
	merge_stdout_to_stderr: bool,
	capture_stderr:         bool,
	capture_stdout:         bool,
	new_process_group:      bool,
	pdeathsig_kill:         bool,
}

Child_Process :: struct {
	pid:       i32,
	pgid:      i32,
	stderr_fd: i32,
	stdout_fd: i32,
	exit_code: i32,
	signal:    i32,
	alive:     bool,
	signaled:  bool,
}

// Bounded 16 KiB circular ring buffer for continuous child stderr draining.
Stderr_Ring :: struct {
	mu:    sync.Mutex,
	buf:   [STDERR_RING_CAP]u8,
	head:  int, // Next write index in [0, STDERR_RING_CAP)
	count: int, // Valid bytes stored in [0, STDERR_RING_CAP]
}

stderr_ring_write :: proc(r: ^Stderr_Ring, data: []u8) {
	if r == nil || len(data) == 0 {
		return
	}
	sync.mutex_lock(&r.mu)
	defer sync.mutex_unlock(&r.mu)

	src := data
	if len(src) >= STDERR_RING_CAP {
		src = src[len(src) - STDERR_RING_CAP:]
		copy(r.buf[:], src)
		r.head = 0
		r.count = STDERR_RING_CAP
		return
	}

	first := min(len(src), STDERR_RING_CAP - r.head)
	copy(r.buf[r.head:r.head + first], src[:first])
	rem := len(src) - first
	if rem > 0 {
		copy(r.buf[:rem], src[first:])
	}
	r.head = (r.head + len(src)) % STDERR_RING_CAP
	r.count = min(r.count + len(src), STDERR_RING_CAP)
}

@(require_results)
stderr_ring_snapshot :: proc(r: ^Stderr_Ring, allocator: mem.Allocator) -> string {
	if r == nil {
		return ""
	}
	sync.mutex_lock(&r.mu)
	defer sync.mutex_unlock(&r.mu)

	if r.count == 0 {
		return ""
	}
	out, err := make([]u8, r.count, allocator)
	if err != .None {
		return ""
	}
	if r.count < STDERR_RING_CAP {
		start := (r.head - r.count + STDERR_RING_CAP) % STDERR_RING_CAP
		first := min(r.count, STDERR_RING_CAP - start)
		copy(out[:first], r.buf[start:start + first])
		if first < r.count {
			copy(out[first:], r.buf[:r.count - first])
		}
	} else {
		first := STDERR_RING_CAP - r.head
		copy(out[:first], r.buf[r.head:])
		if first < STDERR_RING_CAP {
			copy(out[first:], r.buf[:r.head])
		}
	}
	return string(out)
}

Discover_Options :: struct {
	cli_browser:    string,
	config_browser: string,
}

Discover_Result :: struct {
	path:       string,
	checked:    []string,
	error_code: string,
	error_msg:  string,
	allocator:  mem.Allocator,
}

discover_result_destroy :: proc(r: ^Discover_Result) {
	if r == nil || r.allocator.procedure == nil {
		return
	}
	if len(r.path) > 0 {
		delete(r.path, r.allocator)
	}
	for c in r.checked {
		delete(c, r.allocator)
	}
	delete(r.checked, r.allocator)
	if len(r.error_msg) > 0 {
		delete(r.error_msg, r.allocator)
	}
	r^ = {}
}

Chrome_Options :: struct {
	browser_path:       string,
	cli_browser:        string,
	config_browser:     string,
	profile_root:       string,
	extra_args:         []string,
	sandbox:            Sandbox_Mode,
	startup_timeout_ms: int,
	viewport_width:     int,
	viewport_height:    int,
	headed:             bool,
}

Chrome_Process :: struct {
	child:        Child_Process,
	ws_url:       string,
	profile_dir:  string,
	browser_path: string,
	stderr_ring:  ^Stderr_Ring,
	drain_thread: ^thread.Thread,
	stop_drain:   bool,
	allocator:    mem.Allocator,
}

Dev_Server_Options :: struct {
	url:                string,
	ready_path:         string,
	ready_contains:     string,
	ready_url_pattern:  string,
	start_command:      []string,
	cwd:                string,
	env:                []string,
	startup_timeout_ms: int,
	poll_interval_ms:   int,
	reuse_existing:     bool,
}

Dev_Server :: struct {
	child:          Child_Process,
	url:            string,
	ready_url:      string,
	port:           int,
	stderr_ring:    ^Stderr_Ring,
	drain_thread:   ^thread.Thread,
	stop_drain:     bool,
	reused:         bool,
	started:        bool,
	ephemeral_port: bool,
	allocator:      mem.Allocator,
}

@(require_results)
parse_sandbox_mode :: proc "contextless" (s: string) -> (Sandbox_Mode, bool) {
	switch s {
	case "", "auto":
		return .Auto, true
	case "always":
		return .Always, true
	case "never":
		return .Never, true
	}
	return .Auto, false
}
