#+vet explicit-allocators
package mimir_config

import "core:mem"
import "core:os"
import "core:strings"
import "mimir:arena"
import "mimir:diag"
import sp "mimir:span"

// Outcome of initializing a project via init_project.
Init_Status :: enum u8 {
	Ok                    = 0,
	Template_Not_Found    = 1,
	Template_Invalid      = 2,
	Config_Already_Exists = 3,
	IO_Error              = 4,
}

// Output of init_project; caller must destroy via init_result_destroy.
Init_Result :: struct {
	status:        Init_Status,
	config_path:   string,
	mimir_dir:     string,
	template_path: string,
	template_cfg:  Config,
	allocator:     mem.Allocator,
}

// Release all memory owned by res and zero res.
init_result_destroy :: proc(res: ^Init_Result) {
	if res == nil {
		return
	}
	if res.allocator.procedure != nil {
		if len(res.config_path) > 0 {
			delete(res.config_path, res.allocator)
		}
		if len(res.mimir_dir) > 0 {
			delete(res.mimir_dir, res.allocator)
		}
		if len(res.template_path) > 0 {
			delete(res.template_path, res.allocator)
		}
	}
	config_destroy(&res.template_cfg)
	res^ = {}
}

// Resolve the user's central template path:
// 1. $XDG_CONFIG_HOME/mimir/mimir.toml (if XDG_CONFIG_HOME is set and non-empty)
// 2. $HOME/.config/mimir/mimir.toml (if HOME is set and non-empty)
// Caller owns returned path on allocator when ok == true.
@(require_results)
default_template_path :: proc(allocator: mem.Allocator = context.allocator) -> (path: string, ok: bool) {
	if xdg, xdg_found := os.lookup_env("XDG_CONFIG_HOME", allocator); xdg_found {
		defer delete(xdg, allocator)
		if len(xdg) > 0 {
			joined, err := os.join_path({xdg, "mimir", CONFIG_FILENAME}, allocator)
			if err != .None {
				return "", false
			}
			return joined, true
		}
	}

	if home, home_found := os.lookup_env("HOME", allocator); home_found {
		defer delete(home, allocator)
		if len(home) > 0 {
			joined, err := os.join_path({home, ".config", "mimir", CONFIG_FILENAME}, allocator)
			if err != .None {
				return "", false
			}
			return joined, true
		}
	}

	return "", false
}

// Initialize a Mimir project in target_dir by validating template_path and copying it verbatim
// to <target_dir>/mimir.toml, then creating <target_dir>/.mimir (with NO .gitignore inside).
// Caller must destroy the returned Init_Result via init_result_destroy.
@(require_results)
init_project :: proc(
	target_dir: string,
	template_path: string,
	force: bool = false,
	allocator: mem.Allocator = context.allocator,
) -> Init_Result {
	res: Init_Result
	res.allocator = allocator

	dir := target_dir if len(target_dir) > 0 else "."

	if len(template_path) > 0 {
		if cloned_tpl, err := strings.clone(template_path, allocator); err == .None {
			res.template_path = cloned_tpl
		} else {
			res.status = .IO_Error
			return res
		}
	}

	cfg_path, cfg_join_err := os.join_path({dir, CONFIG_FILENAME}, allocator)
	if cfg_join_err != .None {
		res.status = .IO_Error
		return res
	}
	res.config_path = cfg_path

	mimir_dir, dir_join_err := os.join_path({dir, MIMIR_DIRNAME}, allocator)
	if dir_join_err != .None {
		res.status = .IO_Error
		return res
	}
	res.mimir_dir = mimir_dir

	// 1. Fail fast if template_path is missing or unreadable.
	if len(template_path) == 0 {
		res.template_cfg = _make_load_error_config(
			allocator,
			DIAG_X_CFG_TEMPLATE_ERROR,
			"config.template_not_found",
			"template path",
			"empty",
			"create ~/.config/mimir/mimir.toml or pass an explicit template path",
		)
		res.status = .Template_Not_Found
		return res
	}

	fi, stat_err := os.stat(template_path, allocator)
	if stat_err != nil {
		if stat_err == .Not_Exist {
			res.template_cfg = _make_load_error_config(
				allocator,
				DIAG_X_CFG_TEMPLATE_ERROR,
				"config.template_not_found",
				"readable template file",
				template_path,
				"create ~/.config/mimir/mimir.toml from templates/mimir.toml",
			)
			res.status = .Template_Not_Found
			return res
		}
		res.template_cfg = _make_load_error_config(
			allocator,
			DIAG_X_CFG_IO_ERROR,
			"config.io_error",
			"readable template file",
			os.error_string(stat_err),
			"failed to stat template file",
		)
		res.status = .IO_Error
		return res
	}
	defer os.file_info_delete(fi, allocator)

	if fi.type == .Directory {
		res.template_cfg = _make_load_error_config(
			allocator,
			DIAG_X_CFG_TEMPLATE_ERROR,
			"config.template_error",
			"regular file",
			"directory",
			"template path points to a directory",
		)
		res.status = .IO_Error
		return res
	}

	if fi.size > MAX_CONFIG_FILE_BYTES {
		res.template_cfg = _make_load_error_config(
			allocator,
			DIAG_X_CFG_TOO_LARGE,
			"config.too_large",
			"<= 1048576 bytes",
			"file too large",
			"template mimir.toml exceeds 1 MiB size limit",
		)
		res.status = .Template_Invalid
		return res
	}

	raw, read_err := os.read_entire_file(template_path, allocator)
	if read_err != nil {
		if read_err == .Not_Exist {
			res.template_cfg = _make_load_error_config(
				allocator,
				DIAG_X_CFG_TEMPLATE_ERROR,
				"config.template_not_found",
				"readable template file",
				template_path,
				"create ~/.config/mimir/mimir.toml from templates/mimir.toml",
			)
			res.status = .Template_Not_Found
			return res
		}
		res.template_cfg = _make_load_error_config(
			allocator,
			DIAG_X_CFG_IO_ERROR,
			"config.io_error",
			"readable template file",
			os.error_string(read_err),
			"failed to read template file",
		)
		res.status = .IO_Error
		return res
	}
	defer delete(raw, allocator)

	// 2. Strictly validate template bytes before touching target_dir.
	tpl_cfg, load_status := parse_and_validate_bytes(template_path, raw, allocator)
	res.template_cfg = tpl_cfg
	if load_status != .Ok || !res.template_cfg.valid {
		res.status = .Template_Invalid
		return res
	}

	// 3. Refuse to overwrite an existing mimir.toml unless force == true.
	if os.exists(res.config_path) && !force {
		stored_path := res.config_path
		if cloned, err := arena.alloc_string(&res.template_cfg.arena, res.config_path); err == nil {
			stored_path = cloned
		}
		diag.bag_push(&res.template_cfg.diags, diag.Diagnostic{
			span      = sp.SPAN_EMPTY,
			source_id = CONFIG_SOURCE_ID,
			code      = DIAG_X_CFG_ALREADY_EXISTS,
			severity  = .Error,
			flags     = {.Fatal},
			tag       = "config.already_exists",
			expected  = "no existing mimir.toml",
			found     = stored_path,
			hint      = "pass '--force' to overwrite existing mimir.toml",
		})
		res.status = .Config_Already_Exists
		return res
	}

	if !os.is_directory(dir) {
		diag.bag_push(&res.template_cfg.diags, diag.Diagnostic{
			span      = sp.SPAN_EMPTY,
			source_id = CONFIG_SOURCE_ID,
			code      = DIAG_X_CFG_IO_ERROR,
			severity  = .Error,
			flags     = {.Fatal},
			tag       = "config.io_error",
			expected  = "existing target directory",
			found     = "missing or not a directory",
			hint      = "target directory must exist before running mimir init",
		})
		res.status = .IO_Error
		return res
	}

	// 4. Copy template bytes verbatim to <target_dir>/mimir.toml.
	if write_err := os.write_entire_file(res.config_path, raw); write_err != nil {
		diag.bag_push(&res.template_cfg.diags, diag.Diagnostic{
			span      = sp.SPAN_EMPTY,
			source_id = CONFIG_SOURCE_ID,
			code      = DIAG_X_CFG_IO_ERROR,
			severity  = .Error,
			flags     = {.Fatal},
			tag       = "config.io_error",
			expected  = "writable mimir.toml",
			found     = os.error_string(write_err),
			hint      = "failed to write mimir.toml",
		})
		res.status = .IO_Error
		return res
	}

	// 5. Create version-controlled <target_dir>/.mimir directory (with NO .gitignore inside).
	if !os.exists(res.mimir_dir) {
		if mkdir_err := os.make_directory(res.mimir_dir); mkdir_err != nil && mkdir_err != .Exist {
			diag.bag_push(&res.template_cfg.diags, diag.Diagnostic{
				span      = sp.SPAN_EMPTY,
				source_id = CONFIG_SOURCE_ID,
				code      = DIAG_X_CFG_IO_ERROR,
				severity  = .Error,
				flags     = {.Fatal},
				tag       = "config.io_error",
				expected  = "writable .mimir directory",
				found     = os.error_string(mkdir_err),
				hint      = "failed to create .mimir directory",
			})
			res.status = .IO_Error
			return res
		}
	} else if !os.is_directory(res.mimir_dir) {
		diag.bag_push(&res.template_cfg.diags, diag.Diagnostic{
			span      = sp.SPAN_EMPTY,
			source_id = CONFIG_SOURCE_ID,
			code      = DIAG_X_CFG_IO_ERROR,
			severity  = .Error,
			flags     = {.Fatal},
			tag       = "config.io_error",
			expected  = ".mimir directory",
			found     = "non-directory file",
			hint      = ".mimir exists and is not a directory",
		})
		res.status = .IO_Error
		return res
	}

	res.status = .Ok
	return res
}
