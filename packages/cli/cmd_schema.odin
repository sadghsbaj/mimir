#+vet explicit-allocators
package mimir_cli

import config "../config"

// Handle `mimir schema [section]`.
// Never walks the workspace or loads TypeScript libs.
@(private = "package", require_results)
_cmd_schema :: proc(args: []string, io_ctx: Run_IO) -> Exit_Code {
	section := ""
	for arg in args {
		if arg == "-h" || arg == "--help" {
			_, err := write_command_help(io_ctx.stdout, "schema")
			return .IO_Error if err != .None else .Ok
		}
		if len(arg) > 0 && arg[0] == '-' {
			_write_err_line(io_ctx.stderr, "error: unknown flag '", arg, "' for 'schema'; run 'mimir help schema'")
			return .Usage_Or_Config
		}
		if len(section) > 0 {
			_write_err_line(io_ctx.stderr, "error: unexpected argument '", arg, "'; usage: mimir schema [section]")
			return .Usage_Or_Config
		}
		section = arg
	}

	ok, io_err := config.write_schema(io_ctx.stdout, section)
	if !ok {
		_write_err_line(
			io_ctx.stderr,
			"error: unknown schema section '",
			section,
			"'; valid sections: workspace, check, fmt, lint, lint.complexity, map, test, test.mutate, test.fuzz, test.e2e, test.e2e.chaos, skill, overrides, boundaries",
		)
		return .Usage_Or_Config
	}
	if io_err != .None {
		return .IO_Error
	}
	return .Ok
}
