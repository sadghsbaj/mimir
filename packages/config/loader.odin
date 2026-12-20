#+vet explicit-allocators
package mimir_config

import "core:mem"
import "core:os"
import "mimir:arena"
import "mimir:diag"
import sp "mimir:span"

// Walk upward from start_dir looking for mimir.toml.
// Stops after checking the directory containing a .git entry (file or directory) or the filesystem root.
// Never silently walks above a .git repository boundary.
// Caller owns returned path on allocator when found == true.
@(require_results)
discover_config :: proc(
	start_dir: string,
	allocator: mem.Allocator = context.allocator,
) -> (
	path: string,
	found: bool,
) {
	raw_start := start_dir if len(start_dir) > 0 else "."
	abs_start, abs_err := os.get_absolute_path(raw_start, allocator)
	if abs_err != nil {
		return "", false
	}
	defer delete(abs_start, allocator)

	cur := abs_start
	if !os.is_directory(cur) {
		if os.is_file(cur) {
			cur = os.dir(cur)
		} else {
			return "", false
		}
	}

	for len(cur) > 0 {
		candidate, join_err := os.join_path({cur, CONFIG_FILENAME}, allocator)
		if join_err != .None {
			return "", false
		}
		if os.is_file(candidate) {
			return candidate, true
		}
		delete(candidate, allocator)

		// Stop after inspecting the directory that holds .git (directory or worktree/submodule file).
		git_marker, git_join_err := os.join_path({cur, ".git"}, allocator)
		if git_join_err != .None {
			return "", false
		}
		at_git_root := os.exists(git_marker)
		delete(git_marker, allocator)
		if at_git_root {
			return "", false
		}

		parent := os.dir(cur)
		if len(parent) == 0 || parent == cur {
			return "", false
		}
		cur = parent
	}

	return "", false
}

// Read, parse, and strictly validate a mimir.toml file at path.
// Enforces MAX_CONFIG_FILE_BYTES before reading file contents into memory.
// Caller must destroy the returned Config via config_destroy.
@(require_results)
load_config_file :: proc(
	path: string,
	allocator: mem.Allocator = context.allocator,
) -> (
	Config,
	Load_Status,
) {
	if len(path) == 0 {
		return _make_load_error_config(
			allocator,
			DIAG_X_CFG_NOT_FOUND,
			"config.not_found",
			CONFIG_FILENAME,
			"empty path",
			"pass a valid path to mimir.toml",
		), .Not_Found
	}

	fi, stat_err := os.stat(path, allocator)
	if stat_err != nil {
		if stat_err == .Not_Exist {
			return _make_load_error_config(
				allocator,
				DIAG_X_CFG_NOT_FOUND,
				"config.not_found",
				CONFIG_FILENAME,
				path,
				"run 'mimir init' or pass '--config <path>'",
			), .Not_Found
		}
		return _make_load_error_config(
			allocator,
			DIAG_X_CFG_IO_ERROR,
			"config.io_error",
			"readable file",
			os.error_string(stat_err),
			"failed to stat configuration file",
		), .IO_Error
	}
	defer os.file_info_delete(fi, allocator)

	if fi.type == .Directory {
		return _make_load_error_config(
			allocator,
			DIAG_X_CFG_IO_ERROR,
			"config.io_error",
			"regular file",
			"directory",
			"config path points to a directory, expected mimir.toml file",
		), .IO_Error
	}

	if fi.size > MAX_CONFIG_FILE_BYTES {
		return _make_load_error_config(
			allocator,
			DIAG_X_CFG_TOO_LARGE,
			"config.too_large",
			"<= 1048576 bytes",
			"file too large",
			"mimir.toml exceeds 1 MiB size limit",
		), .Too_Large
	}

	canonical_path := path
	abs_path, abs_err := os.get_absolute_path(path, allocator)
	if abs_err == nil {
		canonical_path = abs_path
	}
	defer if abs_err == nil {
		delete(abs_path, allocator)
	}

	raw, read_err := os.read_entire_file(canonical_path, allocator)
	if read_err != nil {
		if read_err == .Not_Exist {
			return _make_load_error_config(
				allocator,
				DIAG_X_CFG_NOT_FOUND,
				"config.not_found",
				CONFIG_FILENAME,
				canonical_path,
				"run 'mimir init' or pass '--config <path>'",
			), .Not_Found
		}
		return _make_load_error_config(
			allocator,
			DIAG_X_CFG_IO_ERROR,
			"config.io_error",
			"readable file",
			os.error_string(read_err),
			"failed to read configuration file",
		), .IO_Error
	}
	defer delete(raw, allocator)

	cfg, status := parse_and_validate_bytes(canonical_path, raw, allocator)
	if len(cfg.config_path) > 0 {
		cfg.project_root = os.dir(cfg.config_path)
	}
	return cfg, status
}

// Discover and load mimir.toml starting from start_dir, or load explicit_path directly if non-empty.
// Strictly fail-fast: never synthesizes hidden runtime defaults when mimir.toml is missing.
// Caller must destroy the returned Config via config_destroy.
@(require_results)
load_config_discover :: proc(
	start_dir: string,
	explicit_path: string = "",
	allocator: mem.Allocator = context.allocator,
) -> (
	Config,
	Load_Status,
) {
	if len(explicit_path) > 0 {
		return load_config_file(explicit_path, allocator)
	}

	found_path, found := discover_config(start_dir, allocator)
	if !found {
		return _make_load_error_config(
			allocator,
			DIAG_X_CFG_NOT_FOUND,
			"config.not_found",
			CONFIG_FILENAME,
			"missing",
			"run 'mimir init' or pass '--config <path>'",
		), .Not_Found
	}
	defer delete(found_path, allocator)

	return load_config_file(found_path, allocator)
}

// --- Internal Helpers ---

@(private, require_results)
_make_load_error_config :: proc(
	allocator: mem.Allocator,
	code: diag.Diag_Code,
	tag: string,
	expected: string,
	found: string,
	hint: string,
) -> Config {
	cfg: Config
	cfg.allocator = allocator

	if diag.bag_init(&cfg.diags, {}, allocator) != .None {
		return cfg
	}

	// Clone dynamic `found` string into cfg.arena so cfg.diags never holds a caller-borrowed pointer.
	stored_found := found
	if len(found) > 0 {
		arena_opts := arena.Arena_Options{
			mode         = .Growing_VM,
			reserve_size = 64 * mem.Kilobyte,
			commit_size  = 16 * mem.Kilobyte,
		}
		if arena.init(&cfg.arena, arena_opts) == nil {
			if cloned, err := arena.alloc_string(&cfg.arena, found); err == nil {
				stored_found = cloned
			}
		}
	}

	diag.bag_push(&cfg.diags, diag.Diagnostic{
		span      = sp.SPAN_EMPTY,
		source_id = CONFIG_SOURCE_ID,
		code      = code,
		severity  = .Error,
		flags     = {.Fatal},
		tag       = tag,
		expected  = expected,
		found     = stored_found,
		hint      = hint,
	})
	return cfg
}
