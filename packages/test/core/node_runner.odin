#+vet explicit-allocators
package test_core

import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "mimir:arena"

// Options for building `node --test` argv with setup_files (`--import`) and TypeScript transform support.
Node_Test_Arg_Options :: struct {
	node_bin:               string,
	setup_files:            []string,
	targets:                []string,
	filter_pattern:         string,
	enable_transform_types: bool,
}

@(private = "file")
_Node_Transform_Cache :: struct {
	mu:        sync.Mutex,
	bin_buf:   [256]u8,
	bin_len:   int,
	valid:     bool,
	supported: bool,
}

@(private = "file")
g_node_transform_cache: _Node_Transform_Cache

// Parses a Node.js version string (e.g. "v22.23.4\n") and returns true iff it supports
// `--experimental-transform-types` (Node.js >= v22.7.0).
@(require_results)
parse_node_version_supports_transform_types :: proc "contextless" (ver_str: string) -> bool {
	s := ver_str
	for len(s) > 0 && (s[0] == ' ' || s[0] == '\t' || s[0] == '\r' || s[0] == '\n') {
		s = s[1:]
	}
	if len(s) > 0 && (s[0] == 'v' || s[0] == 'V') {
		s = s[1:]
	}
	if len(s) == 0 {
		return false
	}
	major := 0
	i := 0
	for i < len(s) && s[i] >= '0' && s[i] <= '9' {
		major = major * 10 + int(s[i] - '0')
		i += 1
	}
	if i == 0 || i >= len(s) || s[i] != '.' {
		return false
	}
	i += 1
	minor := 0
	m_start := i
	for i < len(s) && s[i] >= '0' && s[i] <= '9' {
		minor = minor * 10 + int(s[i] - '0')
		i += 1
	}
	if i == m_start {
		return false
	}
	return major > 22 || (major == 22 && minor >= 7)
}

// Probes `node_bin --version` once (cached in a zero-heap static buffer) to determine
// whether the installed Node runtime supports `--experimental-transform-types`.
@(require_results)
node_supports_transform_types :: proc(node_bin: string, alloc: mem.Allocator) -> bool {
	if len(node_bin) == 0 {
		return false
	}
	if len(node_bin) <= len(g_node_transform_cache.bin_buf) {
		sync.mutex_lock(&g_node_transform_cache.mu)
		cached_hit := g_node_transform_cache.valid &&
			g_node_transform_cache.bin_len == len(node_bin) &&
			string(g_node_transform_cache.bin_buf[:g_node_transform_cache.bin_len]) == node_bin
		cached_val := g_node_transform_cache.supported
		sync.mutex_unlock(&g_node_transform_cache.mu)
		if cached_hit {
			return cached_val
		}
	}

	state, stdout, stderr, err := os.process_exec(
		os.Process_Desc{command = {node_bin, "--version"}},
		alloc,
	)
	defer delete(stdout, alloc)
	defer delete(stderr, alloc)

	supported := err == nil && state.exited && state.exit_code == 0 &&
		parse_node_version_supports_transform_types(string(stdout))

	if len(node_bin) <= len(g_node_transform_cache.bin_buf) {
		sync.mutex_lock(&g_node_transform_cache.mu)
		copy(g_node_transform_cache.bin_buf[:len(node_bin)], node_bin)
		g_node_transform_cache.bin_len = len(node_bin)
		g_node_transform_cache.supported = supported
		g_node_transform_cache.valid = true
		sync.mutex_unlock(&g_node_transform_cache.mu)
	}
	return supported
}

// Returns true iff `--experimental-transform-types` should be enabled for a `node --test` run.
// Respects explicit `--no-experimental-transform-types` in `NODE_OPTIONS`.
@(require_results)
should_enable_node_transform_types :: proc(
	targets: []string,
	setup_files: []string,
	node_options_env: string,
) -> bool {
	if strings.contains(node_options_env, "--no-experimental-transform-types") {
		return false
	}
	if len(targets) == 0 || len(setup_files) > 0 {
		return true
	}
	for t in targets {
		if len(t) == 0 {
			continue
		}
		if strings.has_suffix(t, ".ts") || strings.has_suffix(t, ".mts") || strings.has_suffix(t, ".cts") {
			return true
		}
		// Directory targets (no JS extension) may contain TypeScript test files.
		if !strings.has_suffix(t, ".js") && !strings.has_suffix(t, ".mjs") && !strings.has_suffix(t, ".cjs") {
			return true
		}
	}
	return false
}

// Normalizes a workspace-relative `setup_files` entry into a Node `--import` specifier
// (`scripts/hook.mjs` -> `./scripts/hook.mjs`) so Node never misinterprets it as an npm package.
@(require_results)
normalize_node_import_specifier :: proc(setup_file: string, alloc: mem.Allocator) -> (string, bool) {
	trimmed := strings.trim_space(setup_file)
	if len(trimmed) == 0 {
		return "", true
	}
	if strings.has_prefix(trimmed, "file://") || strings.has_prefix(trimmed, "data:") {
		c, err := strings.clone(trimmed, alloc)
		return c, err == .None
	}
	norm, nok := normalize_target_path(trimmed, alloc)
	if !nok || len(norm) == 0 {
		if len(norm) > 0 {
			delete(norm, alloc)
		}
		return "", nok
	}
	if strings.has_prefix(norm, "/") || strings.has_prefix(norm, "./") || strings.has_prefix(norm, "../") {
		return norm, true
	}
	prefixed, perr := strings.concatenate({"./", norm}, alloc)
	delete(norm, alloc)
	return prefixed, perr == .None
}

// Builds the deterministic `node --test` argv with optional `--experimental-transform-types`,
// `--import <setup_file>` entries, `--test-reporter=tap`, filter pattern, and targets.
// Caller owns all returned strings and the slice (free via `destroy_string_slice`).
@(require_results)
build_node_test_args :: proc(opts: Node_Test_Arg_Options, alloc: mem.Allocator) -> (argv: []string, ok: bool) {
	if len(opts.node_bin) == 0 {
		return nil, false
	}

	args, mk_err := make([dynamic]string, 0, len(opts.setup_files) * 2 + len(opts.targets) + 8, alloc)
	if mk_err != .None {
		return nil, false
	}
	cleanup := true
	defer if cleanup {
		for s in args {
			delete(s, alloc)
		}
		delete(args)
	}

	push_clone :: proc(dst: ^[dynamic]string, s: string, alloc: mem.Allocator) -> bool {
		c, cerr := strings.clone(s, alloc)
		if cerr != .None {
			return false
		}
		if _, aerr := append(dst, c); aerr != .None {
			delete(c, alloc)
			return false
		}
		return true
	}

	if !push_clone(&args, opts.node_bin, alloc) {
		return nil, false
	}

	if opts.enable_transform_types {
		if !push_clone(&args, "--experimental-transform-types", alloc) {
			return nil, false
		}
	}

	for sf in opts.setup_files {
		spec_str, sok := normalize_node_import_specifier(sf, alloc)
		if !sok {
			return nil, false
		}
		if len(spec_str) == 0 {
			continue
		}
		if !push_clone(&args, "--import", alloc) {
			delete(spec_str, alloc)
			return nil, false
		}
		if _, aerr := append(&args, spec_str); aerr != .None {
			delete(spec_str, alloc)
			return nil, false
		}
	}

	if !push_clone(&args, "--test", alloc) || !push_clone(&args, "--test-reporter=tap", alloc) {
		return nil, false
	}

	if len(opts.filter_pattern) > 0 {
		if !push_clone(&args, "--test-name-pattern", alloc) || !push_clone(&args, opts.filter_pattern, alloc) {
			return nil, false
		}
	}

	for t in opts.targets {
		if len(t) == 0 {
			continue
		}
		if t[0] == '-' {
			prefixed, perr := strings.concatenate({"./", t}, alloc)
			if perr != .None {
				return nil, false
			}
			if _, aerr := append(&args, prefixed); aerr != .None {
				delete(prefixed, alloc)
				return nil, false
			}
		} else {
			if !push_clone(&args, t, alloc) {
				return nil, false
			}
		}
	}

	cleanup = false
	return args[:], true
}

destroy_string_slice :: proc(items: []string, alloc: mem.Allocator) {
	for s in items {
		delete(s, alloc)
	}
	delete(items, alloc)
}

// Structured error extracted from Node.js stderr or TAP `# ` diagnostic comment lines
// when a test file crashes during module load (e.g. `ERR_UNSUPPORTED_TYPESCRIPT_SYNTAX`,
// `ERR_MODULE_NOT_FOUND`, `SyntaxError`, or top-level uncaught throw).
Node_Stderr_Error :: struct {
	message: string,
	file:    string,
	line:    u32,
	col:     u32,
	kind:    Failure_Kind,
	frames:  []Stack_Frame,
	found:   bool,
}

@(require_results)
is_node_warning_noise_line :: proc(trimmed: string) -> bool {
	if len(trimmed) == 0 {
		return true
	}
	if strings.contains(trimmed, "ExperimentalWarning:") ||
	   strings.contains(trimmed, "DeprecationWarning:") ||
	   strings.contains(trimmed, "--trace-warnings") ||
	   strings.has_prefix(trimmed, "Node.js v") {
		return true
	}
	return false
}

// Extracts an actionable error message, failing source location, and stack frames from
// Node.js stderr lines (or TAP `# ` comment lines forwarded from a crashed test child).
@(require_results)
extract_node_stderr_error :: proc(
	a: ^arena.Arena,
	raw_lines: []string,
	project_root: string,
	alloc: mem.Allocator,
) -> Node_Stderr_Error {
	if a == nil || len(raw_lines) == 0 {
		return {}
	}

	frames_dyn, ferr := make([dynamic]Stack_Frame, 0, MAX_STACK_FRAMES, alloc)
	if ferr != .None {
		return {}
	}
	defer delete(frames_dyn)

	err_msg := ""
	fallback_msg := ""
	loc_file := ""
	loc_line: u32 = 0
	loc_col: u32 = 0

	for raw in raw_lines {
		s := strings.trim_space(raw)
		if is_node_warning_noise_line(s) {
			continue
		}

		// Stack trace line: `at fn (file:line:col)` or `at file:line:col`.
		if strings.has_prefix(s, "at ") {
			if len(frames_dyn) < MAX_STACK_FRAMES {
				if fr, ok := _node_parse_stack_frame(a, s, project_root); ok {
					_, _ = append(&frames_dyn, fr)
				}
			}
			continue
		}

		// Node source location header line printed above error snippets:
		// e.g. `file:///repo/src/domain/core-events.ts:9` or `/repo/src/foo.ts:12:4`
		if len(loc_file) == 0 && _looks_like_node_source_loc_line(s) {
			f, ln, col := _node_parse_file_line_col(a, s, project_root)
			if len(f) > 0 && ln > 0 && !_is_node_internal_path(f) {
				loc_file = f
				loc_line = ln
				loc_col = col
				continue
			}
		}

		// Primary Node error headline (`SyntaxError [ERR_...]: ...`, `Error [ERR_...]: ...`, `TypeError: ...`).
		if _looks_like_node_error_headline(s) {
			err_msg = s
			continue
		}

		// Skip Node caret/source-snippet decoration lines when choosing a fallback message.
		if len(fallback_msg) == 0 &&
		   !strings.has_prefix(s, "^") &&
		   !strings.has_prefix(s, ">") &&
		   !strings.has_prefix(s, "node:internal/") &&
		   !strings.has_prefix(s, "triggerUncaughtException") &&
		   s != "{" && s != "}" {
			fallback_msg = s
		}
	}

	chosen_msg := err_msg if len(err_msg) > 0 else fallback_msg
	if len(chosen_msg) == 0 {
		return {}
	}

	// If no user-space `at ...` stack frames existed (common for `SyntaxError` /
	// `ERR_UNSUPPORTED_TYPESCRIPT_SYNTAX` where all stack frames are `node:internal/*`),
	// synthesize a frame from the Node source location header line so agents jump right to it!
	if len(frames_dyn) == 0 && len(loc_file) > 0 && loc_line > 0 {
		_, _ = append(&frames_dyn, Stack_Frame{
			file = loc_file,
			line = loc_line,
			col  = loc_col,
		})
	}

	out_file := loc_file
	out_line := loc_line
	out_col := loc_col
	if len(out_file) == 0 && len(frames_dyn) > 0 {
		out_file = frames_dyn[0].file
		out_line = frames_dyn[0].line
		out_col = frames_dyn[0].col
	}

	kind := Failure_Kind.Suite_Error
	if strings.contains(chosen_msg, "SyntaxError") ||
	   strings.contains(chosen_msg, "ERR_UNSUPPORTED_TYPESCRIPT_SYNTAX") ||
	   strings.contains(chosen_msg, "ERR_INVALID_TYPESCRIPT_SYNTAX") {
		kind = .Transform_Error
	} else if strings.contains(chosen_msg, "AssertionError") || strings.contains(chosen_msg, "ERR_ASSERTION") {
		kind = .Assertion
	}

	out_frames: []Stack_Frame
	if len(frames_dyn) > 0 {
		if cloned, cerr := arena.alloc_slice_clone(a, frames_dyn[:]); cerr == nil {
			out_frames = cloned
		}
	}

	return Node_Stderr_Error{
		message = _node_alloc_capped(a, chosen_msg, MAX_MESSAGE_BYTES),
		file    = out_file,
		line    = out_line,
		col     = out_col,
		kind    = kind,
		frames  = out_frames,
		found   = true,
	}
}

// Splits `stderr_text` by lines and extracts a `Node_Stderr_Error`.
@(require_results)
extract_node_stderr_error_from_text :: proc(
	a: ^arena.Arena,
	stderr_text: string,
	project_root: string,
	alloc: mem.Allocator,
) -> Node_Stderr_Error {
	if a == nil || len(stderr_text) == 0 {
		return {}
	}
	lines, lerr := make([dynamic]string, 0, 32, alloc)
	if lerr != .None {
		return {}
	}
	defer delete(lines)

	rest := stderr_text
	for len(rest) > 0 {
		nl := strings.index_byte(rest, '\n')
		ln: string
		if nl < 0 {
			ln = rest
			rest = ""
		} else {
			ln = rest[:nl]
			rest = rest[nl + 1:]
		}
		if len(ln) > 0 && ln[len(ln) - 1] == '\r' {
			ln = ln[:len(ln) - 1]
		}
		_, _ = append(&lines, ln)
	}
	return extract_node_stderr_error(a, lines[:], project_root, alloc)
}

@(private = "file", require_results)
_is_node_internal_path :: proc(p: string) -> bool {
	return strings.has_prefix(p, "node:") ||
		strings.has_prefix(p, "internal/") ||
		strings.contains(p, "/node_modules/") ||
		strings.contains(p, "\\node_modules\\")
}

@(private = "file", require_results)
_looks_like_node_source_loc_line :: proc(s: string) -> bool {
	if len(s) < 3 || strings.contains(s, " ") {
		return false
	}
	if strings.has_prefix(s, "file://") || strings.has_prefix(s, "/") ||
	   (len(s) >= 3 && s[1] == ':' && (s[2] == '\\' || s[2] == '/')) {
		colon := strings.last_index_byte(s, ':')
		if colon > 1 && colon + 1 < len(s) {
			if n, ok := strconv.parse_int(s[colon + 1:], 10); ok && n > 0 {
				return true
			}
		}
	}
	return false
}

@(private = "file", require_results)
_looks_like_node_error_headline :: proc(s: string) -> bool {
	colon := strings.index_byte(s, ':')
	if colon <= 0 {
		return false
	}
	prefix := s[:colon]
	// Reject file paths (`file:///...` or `C:\...`) and stack frames (`at ...`).
	if strings.has_prefix(s, "file://") || strings.has_prefix(s, "http://") ||
	   strings.has_prefix(s, "https://") || strings.has_prefix(s, "at ") ||
	   strings.has_prefix(s, "/") || strings.has_prefix(s, "node:") {
		return false
	}
	return strings.contains(prefix, "Error") ||
		strings.contains(prefix, "ERR_") ||
		strings.contains(prefix, "Exception")
}

@(private = "file", require_results)
_node_alloc_capped :: proc(a: ^arena.Arena, s: string, max_bytes: int) -> string {
	if len(s) == 0 {
		return ""
	}
	trimmed := s
	if len(trimmed) > max_bytes {
		cut := max_bytes
		for cut > 0 && (trimmed[cut] & 0xc0) == 0x80 {
			cut -= 1
		}
		trimmed = trimmed[:cut]
	}
	out, _ := arena.alloc_string(a, trimmed)
	return out
}

@(private = "file", require_results)
_node_parse_stack_frame :: proc(
	a: ^arena.Arena,
	line: string,
	project_root: string,
) -> (
	frame: Stack_Frame,
	ok: bool,
) {
	s := strings.trim_space(line)
	if strings.has_prefix(s, "at ") {
		s = strings.trim_space(s[3:])
	}
	if len(s) == 0 {
		return {}, false
	}

	func_name := ""
	loc_part := s
	if open := strings.last_index_byte(s, '('); open >= 0 && strings.has_suffix(s, ")") {
		func_name = strings.trim_space(s[:open])
		loc_part = strings.trim_space(s[open + 1 : len(s) - 1])
	}

	if _is_node_internal_path(loc_part) || loc_part == "<anonymous>" {
		return {}, false
	}

	file, ln, col := _node_parse_file_line_col(a, loc_part, project_root)
	if len(file) == 0 || ln == 0 {
		return {}, false
	}
	fn_a := ""
	if len(func_name) > 0 {
		fn_a, _ = arena.alloc_string(a, func_name)
	}
	return Stack_Frame{
		file = file,
		line = ln,
		col  = col,
		func = fn_a,
	}, true
}

@(private = "file", require_results)
_node_parse_file_line_col :: proc(
	a: ^arena.Arena,
	raw_loc: string,
	project_root: string,
) -> (
	file: string,
	line: u32,
	col: u32,
) {
	s := strings.trim_space(raw_loc)
	if len(s) == 0 {
		return "", 0, 0
	}

	c2 := strings.last_index_byte(s, ':')
	if c2 > 1 {
		if v2, ok2 := strconv.parse_int(s[c2 + 1:], 10); ok2 && v2 > 0 {
			prefix := s[:c2]
			c1 := strings.last_index_byte(prefix, ':')
			if c1 > 1 {
				if v1, ok1 := strconv.parse_int(prefix[c1 + 1:], 10); ok1 && v1 > 0 {
					line = u32(v1)
					col = u32(v2)
					s = prefix[:c1]
				} else {
					line = u32(v2)
					s = prefix
				}
			} else {
				line = u32(v2)
				s = prefix
			}
		}
	}

	if strings.has_prefix(s, "file://localhost/") {
		s = s[len("file://localhost"):]
	} else if strings.has_prefix(s, "file://") {
		s = s[len("file://"):]
	}
	if len(s) >= 3 && s[0] == '/' && s[2] == ':' {
		s = s[1:]
	}

	if len(project_root) > 0 {
		root := project_root
		for len(root) > 1 && (root[len(root) - 1] == '/' || root[len(root) - 1] == '\\') {
			root = root[:len(root) - 1]
		}
		if len(s) > len(root) && strings.has_prefix(s, root) && (s[len(root)] == '/' || s[len(root)] == '\\') {
			s = s[len(root) + 1:]
		}
	}
	file, _ = arena.alloc_string(a, s)
	return file, line, col
}
