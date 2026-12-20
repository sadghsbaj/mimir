#+vet explicit-allocators
package mimir_cli

import "core:io"

// Write compact top-level CLI help to `w` (zero heap allocations).
@(require_results)
write_help :: proc(w: io.Writer) -> io.Error {
	_write_str(w, "mimir ") or_return
	_write_str(w, MIMIR_VERSION) or_return
	_write_str(w, " - JS/TS/Svelte/Astro compiler & tooling engine\n") or_return
	_write_str(w, "usage: mimir <command> [args] [flags]\n\ncommands:\n") or_return

	for i in 0 ..< len(REGISTERED_COMMANDS) {
		cmd := REGISTERED_COMMANDS[i]
		_write_str(w, "  ") or_return
		_write_str(w, cmd.name) or_return
		pad := 10 - len(cmd.name)
		for pad > 0 {
			_write_str(w, " ") or_return
			pad -= 1
		}
		_write_str(w, cmd.summary) or_return
		_write_str(w, "\n") or_return
	}

	_write_str(w, "\nflags:\n  -h, --help     Show help\n  -V, --version  Show version\n") or_return
	_write_str(w, "\nexit codes: 0=ok, 1=diagnostics, 2=usage/config, 3=io\n") or_return
	return .None
}

// Write compact help for a single registered command to `w`.
// Returns `(false, .None)` if `cmd_name` is unknown.
@(require_results)
write_command_help :: proc(w: io.Writer, cmd_name: string) -> (found: bool, err: io.Error) {
	for i in 0 ..< len(REGISTERED_COMMANDS) {
		cmd := REGISTERED_COMMANDS[i]
		if cmd.name == cmd_name {
			if e := _write_str(w, "usage: "); e != .None {
				return true, e
			}
			if e := _write_str(w, cmd.usage); e != .None {
				return true, e
			}
			if e := _write_str(w, "\n"); e != .None {
				return true, e
			}
			if e := _write_str(w, cmd.summary); e != .None {
				return true, e
			}
			if e := _write_str(w, ".\n"); e != .None {
				return true, e
			}
			if len(cmd.details) > 0 {
				if e := _write_str(w, cmd.details); e != .None {
					return true, e
				}
			}
			return true, .None
		}
	}
	return false, .None
}

// Write `mimir <version> (<os>/<arch>)\n` to `w` (zero heap allocations).
@(require_results)
write_version :: proc(w: io.Writer) -> io.Error {
	_write_str(w, "mimir ") or_return
	_write_str(w, MIMIR_VERSION) or_return
	_write_str(w, " (") or_return
	_write_str(w, _os_name()) or_return
	_write_str(w, "/") or_return
	_write_str(w, _arch_name()) or_return
	_write_str(w, ")\n") or_return
	return .None
}

// --- Command Handlers ---

@(private = "package", require_results)
_cmd_version :: proc(args: []string, io_ctx: Run_IO) -> Exit_Code {
	for arg in args {
		if arg == "-h" || arg == "--help" {
			_, err := write_command_help(io_ctx.stdout, "version")
			return .IO_Error if err != .None else .Ok
		}
		if len(arg) > 0 && arg[0] == '-' {
			_write_err_line(io_ctx.stderr, "error: unknown flag '", arg, "' for 'version'")
		} else {
			_write_err_line(io_ctx.stderr, "error: unexpected argument '", arg, "' for 'version'")
		}
		return .Usage_Or_Config
	}
	if write_version(io_ctx.stdout) != .None {
		return .IO_Error
	}
	return .Ok
}

@(private = "package", require_results)
_cmd_help :: proc(args: []string, io_ctx: Run_IO) -> Exit_Code {
	if len(args) == 0 {
		if write_help(io_ctx.stdout) != .None {
			return .IO_Error
		}
		return .Ok
	}

	target := ""
	for arg in args {
		if arg == "-h" || arg == "--help" {
			if write_help(io_ctx.stdout) != .None {
				return .IO_Error
			}
			return .Ok
		}
		if len(arg) > 0 && arg[0] == '-' {
			_write_err_line(io_ctx.stderr, "error: unknown flag '", arg, "' for 'help'")
			return .Usage_Or_Config
		}
		if len(target) > 0 {
			_write_err_line(io_ctx.stderr, "error: unexpected argument '", arg, "'; usage: mimir help [command]")
			return .Usage_Or_Config
		}
		target = arg
	}

	found, err := write_command_help(io_ctx.stdout, target)
	if !found {
		_write_err_line(io_ctx.stderr, "error: unknown command '", target, "'; run 'mimir help'")
		return .Usage_Or_Config
	}
	if err != .None {
		return .IO_Error
	}
	return .Ok
}

@(private = "file", require_results)
_os_name :: proc "contextless" () -> string {
	#partial switch ODIN_OS {
	case .Linux:
		return "linux"
	case .Darwin:
		return "darwin"
	case .Windows:
		return "windows"
	case .FreeBSD:
		return "freebsd"
	case .OpenBSD:
		return "openbsd"
	case .NetBSD:
		return "netbsd"
	}
	return "unknown"
}

@(private = "file", require_results)
_arch_name :: proc "contextless" () -> string {
	#partial switch ODIN_ARCH {
	case .amd64:
		return "amd64"
	case .arm64:
		return "arm64"
	case .i386:
		return "i386"
	case .arm32:
		return "arm32"
	case .riscv64:
		return "riscv64"
	}
	return "unknown"
}
