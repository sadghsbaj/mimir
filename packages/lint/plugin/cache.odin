#+vet explicit-allocators
package lint_plugin

import "core:crypto/hash"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import lint_core "mimir_lint:core"

// Process-wide monotonic nonce to guarantee collision-free temp build artifacts across concurrent threads.
@(private = "file")
_tmp_build_seq: u64

// Resolve default plugin build cache directory:
// `$XDG_CACHE_HOME/mimir/plugins` -> `$HOME/.cache/mimir/plugins` -> temp dir fallback.
@(require_results)
resolve_default_cache_dir :: proc(alloc := context.allocator) -> string {
	if xdg, ok := os.lookup_env("XDG_CACHE_HOME", alloc); ok {
		defer delete(xdg, alloc)
		if len(xdg) > 0 {
			joined, err := os.join_path({xdg, "mimir", "plugins"}, alloc)
			if err == nil {
				return joined
			}
		}
	}

	if home, ok := os.lookup_env("HOME", alloc); ok {
		defer delete(home, alloc)
		if len(home) > 0 {
			joined, err := os.join_path({home, ".cache", "mimir", "plugins"}, alloc)
			if err == nil {
				return joined
			}
		}
	}

	if tmp, tmp_err := os.temp_directory(alloc); tmp_err == nil {
		defer delete(tmp, alloc)
		if len(tmp) > 0 {
			joined, err := os.join_path({tmp, "mimir", "plugins"}, alloc)
			if err == nil {
				return joined
			}
		}
	}

	fallback, _ := strings.clone(".mimir-plugin-cache", alloc)
	return fallback
}

// Compute a deterministic 64-char lowercase hex SHA-256 cache key covering:
// MIMIR_PLUGIN_ABI_VERSION, ODIN_OS, ODIN_ARCH, odin_version_str, and plugin source bytes.
@(require_results)
compute_plugin_cache_key :: proc(
	source_bytes: []u8,
	odin_version_str: string,
	alloc := context.allocator,
) -> string {
	ctx: hash.Context
	hash.init(&ctx, .SHA256)

	abi_le: [4]u8 = {
		u8(MIMIR_PLUGIN_ABI_VERSION),
		u8(MIMIR_PLUGIN_ABI_VERSION >> 8),
		u8(MIMIR_PLUGIN_ABI_VERSION >> 16),
		u8(MIMIR_PLUGIN_ABI_VERSION >> 24),
	}
	os_id := u32(ODIN_OS)
	os_le: [4]u8 = {u8(os_id), u8(os_id >> 8), u8(os_id >> 16), u8(os_id >> 24)}
	arch_id := u32(ODIN_ARCH)
	arch_le: [4]u8 = {u8(arch_id), u8(arch_id >> 8), u8(arch_id >> 16), u8(arch_id >> 24)}
	ver_len := u32(len(odin_version_str))
	ver_len_le: [4]u8 = {u8(ver_len), u8(ver_len >> 8), u8(ver_len >> 16), u8(ver_len >> 24)}

	sep: [1]u8 = {0}
	hash.update(&ctx, abi_le[:])
	hash.update(&ctx, os_le[:])
	hash.update(&ctx, arch_le[:])
	hash.update(&ctx, ver_len_le[:])
	hash.update(&ctx, transmute([]u8)odin_version_str)
	hash.update(&ctx, sep[:])
	hash.update(&ctx, source_bytes)

	digest: [32]u8
	hash.final(&ctx, digest[:])

	hex_buf, err := make([]u8, 64, alloc)
	if err != .None {
		return ""
	}
	for b, i in digest {
		hex_buf[i * 2] = _HEX_DIGITS[b >> 4]
		hex_buf[i * 2 + 1] = _HEX_DIGITS[b & 0x0F]
	}
	return string(hex_buf)
}

// Compile `abs_plugin_path` into a cached shared library under `cache_dir` (or default cache dir).
// Returns immediately with `cache_hit = true` and zero compiler invocation when the cached binary exists.
@(require_results)
ensure_plugin_built :: proc(
	abs_plugin_path: string,
	cache_dir: string,
	odin_exe: string,
	errors: ^[dynamic]Plugin_Load_Error,
	alloc := context.allocator,
) -> (
	so_path: string,
	cache_hit: bool,
	ok: bool,
) {
	source_bytes, read_err := os.read_entire_file(abs_plugin_path, alloc)
	if read_err != nil {
		if errors != nil {
			msg := fmt.aprintf(
				"failed to read plugin source `%s`: %s",
				abs_plugin_path,
				os.error_string(read_err),
				allocator = alloc,
			)
			_push_load_error(errors, lint_core.DIAG_X_LINT_PLUGIN_NOT_FOUND, abs_plugin_path, msg, alloc)
		}
		return "", false, false
	}
	defer delete(source_bytes, alloc)

	key := compute_plugin_cache_key(source_bytes, ODIN_VERSION, alloc)
	if len(key) == 0 {
		if errors != nil {
			msg := fmt.aprintf("failed to compute cache key for `%s`", abs_plugin_path, allocator = alloc)
			_push_load_error(errors, lint_core.DIAG_X_LINT_PLUGIN_BUILD_FAILED, abs_plugin_path, msg, alloc)
		}
		return "", false, false
	}
	defer delete(key, alloc)

	eff_cache_dir := cache_dir
	owns_cache_dir := false
	if len(eff_cache_dir) == 0 {
		eff_cache_dir = resolve_default_cache_dir(alloc)
		owns_cache_dir = true
	}
	defer if owns_cache_dir {
		delete(eff_cache_dir, alloc)
	}

	ext := _plugin_shared_ext()
	so_name := fmt.aprintf("%s%s", key, ext, allocator = alloc)
	defer delete(so_name, alloc)

	target_path, join_err := os.join_path({eff_cache_dir, so_name}, alloc)
	if join_err != nil {
		if errors != nil {
			msg := fmt.aprintf("failed to construct cache path for `%s`", abs_plugin_path, allocator = alloc)
			_push_load_error(errors, lint_core.DIAG_X_LINT_PLUGIN_BUILD_FAILED, abs_plugin_path, msg, alloc)
		}
		return "", false, false
	}

	// Fast path: cache hit (zero compiler invocation).
	if os.is_file(target_path) {
		return target_path, true, true
	}

	if !os.is_dir(eff_cache_dir) {
		if mk_err := os.make_directory_all(eff_cache_dir); mk_err != nil && !os.is_dir(eff_cache_dir) {
			delete(target_path, alloc)
			if errors != nil {
				msg := fmt.aprintf(
					"failed to create plugin cache directory `%s`: %s",
					eff_cache_dir,
					os.error_string(mk_err),
					allocator = alloc,
				)
				_push_load_error(errors, lint_core.DIAG_X_LINT_PLUGIN_BUILD_FAILED, abs_plugin_path, msg, alloc)
			}
			return "", false, false
		}
	}

	pid := os.get_pid()
	tid := os.get_current_thread_id()
	seq := sync.atomic_add(&_tmp_build_seq, 1)
	tmp_name := fmt.aprintf(".tmp_%s_%d_%d_%d%s", key, pid, tid, seq, ext, allocator = alloc)
	defer delete(tmp_name, alloc)

	tmp_path, tmp_join_err := os.join_path({eff_cache_dir, tmp_name}, alloc)
	if tmp_join_err != nil {
		delete(target_path, alloc)
		if errors != nil {
			msg := fmt.aprintf("failed to construct temp build path for `%s`", abs_plugin_path, allocator = alloc)
			_push_load_error(errors, lint_core.DIAG_X_LINT_PLUGIN_BUILD_FAILED, abs_plugin_path, msg, alloc)
		}
		return "", false, false
	}
	defer delete(tmp_path, alloc)

	out_flag := fmt.aprintf("-out:%s", tmp_path, allocator = alloc)
	defer delete(out_flag, alloc)

	exe := _resolve_odin_exe(odin_exe, alloc)
	defer delete(exe, alloc)

	cmd := [?]string{
		exe,
		"build",
		abs_plugin_path,
		"-file",
		"-build-mode:shared",
		"-o:speed",
		out_flag,
	}

	state, stdout, stderr, exec_err := os.process_exec(
		os.Process_Desc{command = cmd[:]},
		alloc,
	)
	defer {
		if len(stdout) > 0 {
			delete(stdout, alloc)
		}
		if len(stderr) > 0 {
			delete(stderr, alloc)
		}
	}

	if exec_err != nil || !state.exited || state.exit_code != 0 {
		if os.exists(tmp_path) {
			_ = os.remove(tmp_path)
		}
		delete(target_path, alloc)

		if errors != nil {
			detail := strings.trim_space(string(stderr))
			if len(detail) == 0 {
				detail = strings.trim_space(string(stdout))
			}
			if len(detail) == 0 && exec_err != nil {
				detail = os.error_string(exec_err)
			}
			MAX_DETAIL :: 2048
			if len(detail) > MAX_DETAIL {
				detail = detail[:MAX_DETAIL]
			}
			msg := fmt.aprintf(
				"plugin build failed for `%s`: %s",
				abs_plugin_path,
				detail if len(detail) > 0 else "non-zero compiler exit",
				allocator = alloc,
			)
			_push_load_error(errors, lint_core.DIAG_X_LINT_PLUGIN_BUILD_FAILED, abs_plugin_path, msg, alloc)
		}
		return "", false, false
	}

	if ren_err := os.rename(tmp_path, target_path); ren_err != nil {
		// Handle concurrent build race cleanly if another process already atomically placed target_path.
		if os.is_file(target_path) {
			if os.exists(tmp_path) {
				_ = os.remove(tmp_path)
			}
			return target_path, false, true
		}
		if os.exists(tmp_path) {
			_ = os.remove(tmp_path)
		}
		delete(target_path, alloc)
		if errors != nil {
			msg := fmt.aprintf(
				"failed to commit cached plugin binary `%s`: %s",
				abs_plugin_path,
				os.error_string(ren_err),
				allocator = alloc,
			)
			_push_load_error(errors, lint_core.DIAG_X_LINT_PLUGIN_BUILD_FAILED, abs_plugin_path, msg, alloc)
		}
		return "", false, false
	}

	return target_path, false, true
}

// --- Internal helpers ---

@(private = "file", rodata)
_HEX_DIGITS := [16]u8{'0', '1', '2', '3', '4', '5', '6', '7', '8', '9', 'a', 'b', 'c', 'd', 'e', 'f'}

@(private = "file", require_results)
_plugin_shared_ext :: #force_inline proc "contextless" () -> string {
	when ODIN_OS == .Darwin {
		return ".dylib"
	} else when ODIN_OS == .Windows {
		return ".dll"
	} else {
		return ".so"
	}
}

@(private = "file", require_results)
_resolve_odin_exe :: proc(odin_exe: string, alloc: mem.Allocator) -> string {
	if len(odin_exe) > 0 {
		cloned, _ := strings.clone(odin_exe, alloc)
		return cloned
	}

	if env_odin, ok := os.lookup_env("ODIN", alloc); ok {
		if len(env_odin) > 0 {
			return env_odin
		}
		delete(env_odin, alloc)
	}

	if found, ok := _find_odin_in_path(alloc); ok {
		return found
	}

	when ODIN_OS != .Windows {
		if home, ok := os.lookup_env("HOME", alloc); ok {
			defer delete(home, alloc)
			if len(home) > 0 {
				candidate, _ := strings.concatenate({home, "/.local/bin/odin"}, alloc)
				if os.is_file(candidate) {
					return candidate
				}
				delete(candidate, alloc)
			}
		}
	}

	cloned, _ := strings.clone("odin", alloc)
	return cloned
}

@(private = "file", require_results)
_find_odin_in_path :: proc(alloc: mem.Allocator) -> (string, bool) {
	path_env, ok := os.lookup_env("PATH", alloc)
	if !ok {
		return "", false
	}
	defer delete(path_env, alloc)

	exe_name := "odin.exe" when ODIN_OS == .Windows else "odin"
	sep := u8(';') when ODIN_OS == .Windows else u8(':')

	start := 0
	for i := 0; i <= len(path_env); i += 1 {
		if i == len(path_env) || path_env[i] == sep {
			dir := path_env[start:i]
			start = i + 1
			if len(dir) == 0 {
				continue
			}
			cand, err := os.join_path({dir, exe_name}, alloc)
			if err != nil {
				continue
			}
			if os.is_file(cand) {
				return cand, true
			}
			delete(cand, alloc)
		}
	}
	return "", false
}
