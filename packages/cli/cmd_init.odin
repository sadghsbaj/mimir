#+vet explicit-allocators
package mimir_cli

import "core:mem"
import "core:os"
import "mimir:diag"
import config "../config"

// Handle `mimir init [--force] [--template <path>]`.
@(private = "package", require_results)
_cmd_init :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	force := false
	explicit_template := ""

	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			_, err := write_command_help(io_ctx.stdout, "init")
			return .IO_Error if err != .None else .Ok
		}
		if arg == "--force" {
			force = true
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--template"); matched {
			if !ok {
				_write_err_line(io_ctx.stderr, "error: '--template' requires a non-empty file path")
				return .Usage_Or_Config
			}
			explicit_template = val
			continue
		}
		if len(arg) > 0 && arg[0] == '-' {
			_write_err_line(io_ctx.stderr, "error: unknown flag '", arg, "' for 'init'; run 'mimir help init'")
		} else {
			_write_err_line(io_ctx.stderr, "error: unexpected argument '", arg, "' for 'init'; usage: mimir init [--force] [--template <path>]")
		}
		return .Usage_Or_Config
	}

	tpl_path := ""
	tpl_owned := false
	if len(explicit_template) > 0 {
		resolved, owned, ok := _resolve_path_from_dir(io_ctx.cwd, explicit_template, allocator)
		if !ok {
			_write_err_line(io_ctx.stderr, "error: failed to resolve template path")
			return .IO_Error
		}
		tpl_path = resolved
		tpl_owned = owned
	} else {
		def_path, found := config.default_template_path(allocator)
		if !found {
			_write_err_line(
				io_ctx.stderr,
				"error: cannot resolve default template path (XDG_CONFIG_HOME and HOME unset); run 'make install' or pass '--template <path>'",
			)
			return .Usage_Or_Config
		}
		tpl_path = def_path
		tpl_owned = true
	}
	defer if tpl_owned {
		delete(tpl_path, allocator)
	}

	target_dir := io_ctx.cwd if len(io_ctx.cwd) > 0 else "."
	res := config.init_project(target_dir, tpl_path, force, allocator)
	defer config.init_result_destroy(&res)

	switch res.status {
	case .Ok:
		if !_init_mimir_subdirs_and_order_templates(res.mimir_dir, force, io_ctx, allocator) {
			return .IO_Error
		}
		if _write_str(io_ctx.stdout, "ok: initialized mimir.toml and .mimir/\n") != .None {
			return .IO_Error
		}
		return .Ok

	case .Template_Not_Found:
		_write_err_line(
			io_ctx.stderr,
			"error: template not found at '",
			tpl_path,
			"'; run 'make install' or pass '--template <path>'",
		)
		return .Usage_Or_Config

	case .Template_Invalid:
		_write_err_line(io_ctx.stderr, "error: template '", tpl_path, "' failed strict validation:")
		if len(res.template_cfg.diags.items) > 0 {
			_ = diag.format_bag_compact(io_ctx.stderr, &res.template_cfg.diags, &res.template_cfg.sf)
		}
		return .Usage_Or_Config

	case .Config_Already_Exists:
		_write_err_line(
			io_ctx.stderr,
			"error: mimir.toml already exists at '",
			res.config_path,
			"'; pass '--force' to overwrite",
		)
		return .Usage_Or_Config

	case .IO_Error:
		_write_err_line(io_ctx.stderr, "error: failed to initialize project in '", target_dir, "'")
		if len(res.template_cfg.diags.items) > 0 {
			_ = diag.format_bag_compact(io_ctx.stderr, &res.template_cfg.diags, &res.template_cfg.sf)
		}
		return .IO_Error
	}

	return .IO_Error
}

@(private = "file", require_results)
_init_mimir_subdirs_and_order_templates :: proc(
	mimir_dir: string,
	force: bool,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> bool {
	subdirs := [3]string{"plugins", "fmt", "lint"}
	fmt_dir := ""
	defer if len(fmt_dir) > 0 {
		delete(fmt_dir, allocator)
	}

	for sub in subdirs {
		sub_path, j_err := os.join_path({mimir_dir, sub}, allocator)
		if j_err != .None {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return false
		}
		if sub == "fmt" {
			fmt_dir = sub_path
		}
		defer if sub != "fmt" {
			delete(sub_path, allocator)
		}

		if !os.exists(sub_path) {
			if mk_err := os.make_directory(sub_path); mk_err != nil && mk_err != .Exist {
				_write_err_line(io_ctx.stderr, "error: failed to create directory '", sub_path, "': ", os.error_string(mk_err))
				return false
			}
		} else if !os.is_directory(sub_path) {
			_write_err_line(io_ctx.stderr, "error: '", sub_path, "' exists and is not a directory")
			return false
		}
	}

	Order_Template_Spec :: struct {
		filename:    string,
		rel_subpath: string,
		embedded:    string,
	}

	specs := [2]Order_Template_Spec{
		{
			filename    = "css-order.toml",
			rel_subpath = "fmt/css-order.toml",
			embedded    = config.default_css_order_template(),
		},
		{
			filename    = "import-order.toml",
			rel_subpath = "fmt/import-order.toml",
			embedded    = config.default_import_order_template(),
		},
	}

	for spec in specs {
		dst_path, j_err := os.join_path({fmt_dir, spec.filename}, allocator)
		if j_err != .None {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return false
		}
		defer delete(dst_path, allocator)

		// Never overwrite existing .mimir/fmt/*.toml unless --force is passed.
		if os.exists(dst_path) && !force {
			continue
		}

		tpl_raw, tpl_owned := config.load_central_template(spec.rel_subpath, spec.embedded, allocator)
		defer if tpl_owned {
			delete(tpl_raw, allocator)
		}

		stamped, stamp_err := config.stamp_managed_template(tpl_raw, allocator)
		if stamp_err != .None {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return false
		}
		defer delete(stamped, allocator)

		if w_err := os.write_entire_file(dst_path, stamped); w_err != nil {
			_write_err_line(io_ctx.stderr, "error: failed to write '", dst_path, "': ", os.error_string(w_err))
			return false
		}
	}

	return true
}
