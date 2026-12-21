#+vet explicit-allocators
package mimir_cli

import "core:fmt"
import "core:io"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "mimir:arena"
import "mimir:diag"
import mimir_map "mimir_map:."
import sqlite "mimir_sqlite:."
import config "../config"

// =============================================================================
// Subcommand Classification & Per-Subcommand Help Texts
// =============================================================================

@(private = "file")
_Map_Subcmd :: enum u8 {
	Overview = 0,
	Outline,
	Find,
	Refs,
	Callers,
	Impact,
	Sql,
	Status,
	Rebuild,
}

@(private = "file")
_MAP_LIMIT_MAX :: 10_000

@(private = "file")
_MAP_DEPTH_MAX_TREE :: 64

@(private = "file")
_MAP_DEPTH_MAX_CALLERS :: 10

@(private = "file")
_MAP_DEPTH_MAX_IMPACT :: 32

@(private = "file")
_MAP_SQL_TIMEOUT_MAX_MS :: 60_000

@(private = "file")
@(rodata)
_MAP_SUBCMD_HELP := [_Map_Subcmd]string{
	.Overview = "usage: mimir map [path] [--depth <N>] [--limit <N>] [--lang <lang>] [--config <path>] [--threads <N>] [--json] [--no-sync]\n" +
		"Show codebase overview: file/symbol/edge/ref counts, dirs, entry points, hubs, and top exports.\n" +
		"flags:\n" +
		"  --depth <N>      Max directory depth in dirs list (1..64)\n" +
		"  --limit <N>      Max rows per section (1..10000; default 20)\n" +
		"  --lang <lang>    Filter entry points by language (e.g. ts, js, svelte, astro, css)\n" +
		"  --config <path>  Explicit path to mimir.toml\n" +
		"  --threads <N>    Worker threads (0..256; 0 = auto)\n" +
		"  --json           Output strict RFC 8259 JSONL\n" +
		"  --no-sync        Require existing index; exit 1 if missing\n" +
		"  -h, --help       Show help\n",
	.Outline = "usage: mimir map outline <file|dir> [--exported] [--locals] [--kind <kind>] [--depth <N>] [--limit <N>] [--config <path>] [--threads <N>] [--json] [--no-sync]\n" +
		"List symbols, signatures, line ranges, and doc summaries for a file or directory.\n" +
		"flags:\n" +
		"  --exported       Only show exported symbols\n" +
		"  --locals         Include non-callable block-local variables\n" +
		"  --kind <kind>    Filter by symbol kind (fn, class, method, iface, type, const, prop, ...)\n" +
		"  --depth <N>      Max symbol nesting depth (1..64)\n" +
		"  --limit <N>      Max symbols returned (1..10000; default 500)\n" +
		"  --config <path>  Explicit path to mimir.toml\n" +
		"  --threads <N>    Worker threads (0..256; 0 = auto)\n" +
		"  --json           Output strict RFC 8259 JSONL\n" +
		"  --no-sync        Require existing index; exit 1 if missing\n" +
		"  -h, --help       Show help\n",
	.Find = "usage: mimir map find <query> [--kind <kind>] [--exported] [--in <path>] [--exact] [--limit <N>] [--config <path>] [--threads <N>] [--json] [--no-sync]\n" +
		"Ranked symbol search (exact -> nocase -> prefix -> FTS5 BM25).\n" +
		"flags:\n" +
		"  --kind <kind>    Filter by symbol kind (fn, class, iface, type, const, component, ...)\n" +
		"  --exported       Only match exported symbols\n" +
		"  --in <path>      Restrict search to file or directory subtree\n" +
		"  --exact          Only return exact name/qualname matches\n" +
		"  --limit <N>      Max results returned (1..10000; default 50)\n" +
		"  --config <path>  Explicit path to mimir.toml\n" +
		"  --threads <N>    Worker threads (0..256; 0 = auto)\n" +
		"  --json           Output strict RFC 8259 JSONL\n" +
		"  --no-sync        Require existing index; exit 1 if missing\n" +
		"  -h, --help       Show help\n",
	.Refs = "usage: mimir map refs <target> [--kind <ref_kind>] [--exact-only|--all] [--in <path>] [--limit <N>] [--config <path>] [--threads <N>] [--json] [--no-sync]\n" +
		"Find incoming references to <target> (`file:line[:col]`, `file#qualname`, or bare `symbol`).\n" +
		"flags:\n" +
		"  --kind <kind>    Filter by reference kind (call, read, write, type, new, component_tag, ...)\n" +
		"  --exact-only     Only show statically resolved exact references\n" +
		"  --all            Include both exact and heuristic references\n" +
		"  --in <path>      Restrict references to file or directory subtree\n" +
		"  --limit <N>      Max references per section (1..10000; default 100)\n" +
		"  --config <path>  Explicit path to mimir.toml\n" +
		"  --threads <N>    Worker threads (0..256; 0 = auto)\n" +
		"  --json           Output strict RFC 8259 JSONL\n" +
		"  --no-sync        Require existing index; exit 1 if missing\n" +
		"  -h, --help       Show help\n",
	.Callers = "usage: mimir map callers <target> [--direction in|out] [--depth <N>] [--include-heuristic] [--limit <N>] [--config <path>] [--threads <N>] [--json] [--no-sync]\n" +
		"Traverse cycle-safe incoming callers or outgoing callees for <target>.\n" +
		"flags:\n" +
		"  --direction <d>      Traversal direction: in (default) or out\n" +
		"  --depth <N>          Max traversal hops (1..10; default 2)\n" +
		"  --include-heuristic  Also follow heuristic name-matched incoming refs\n" +
		"  --limit <N>          Max nodes returned (1..10000; default 100)\n" +
		"  --config <path>      Explicit path to mimir.toml\n" +
		"  --threads <N>        Worker threads (0..256; 0 = auto)\n" +
		"  --json               Output strict RFC 8259 JSONL\n" +
		"  --no-sync            Require existing index; exit 1 if missing\n" +
		"  -h, --help           Show help\n",
	.Impact = "usage: mimir map impact <file|symbol> [--depth <N>] [--runtime-only] [--limit <N>] [--config <path>] [--threads <N>] [--json] [--no-sync]\n" +
		"Compute direct/transitive reverse dependents, affected entry points, and affected tests.\n" +
		"flags:\n" +
		"  --depth <N>      Max reverse dependency hops (1..32; default 10)\n" +
		"  --runtime-only   Exclude type-only imports (`import type`) from impact graph\n" +
		"  --limit <N>      Max dependent files listed (1..10000; default 200)\n" +
		"  --config <path>  Explicit path to mimir.toml\n" +
		"  --threads <N>    Worker threads (0..256; 0 = auto)\n" +
		"  --json           Output strict RFC 8259 JSONL\n" +
		"  --no-sync        Require existing index; exit 1 if missing\n" +
		"  -h, --help       Show help\n",
	.Sql = "usage: mimir map sql \"<SELECT ...>\" [--format compact|tsv|json] [--limit <N>] [--timeout-ms <N>] [--config <path>] [--threads <N>] [--json] [--no-sync]\n" +
		"Run a single sandboxed read-only SQL/FTS5 query against the map index.\n" +
		"flags:\n" +
		"  --format <fmt>     Output format: compact (default), tsv, or json\n" +
		"  --limit <N>        Max rows returned (1..10000; default 200)\n" +
		"  --timeout-ms <N>   Query execution deadline in milliseconds (1..60000; default 3000)\n" +
		"  --config <path>    Explicit path to mimir.toml\n" +
		"  --threads <N>      Worker threads (0..256; 0 = auto)\n" +
		"  --json             Alias for --format json\n" +
		"  --no-sync          Require existing index; exit 1 if missing\n" +
		"  -h, --help         Show help\n",
	.Status = "usage: mimir map status [--config <path>] [--threads <N>] [--json] [--no-sync]\n" +
		"Inspect index existence, schema, generation, counts, and staleness without modifying disk.\n" +
		"flags:\n" +
		"  --config <path>  Explicit path to mimir.toml\n" +
		"  --threads <N>    Worker threads (0..256; 0 = auto)\n" +
		"  --json           Output strict RFC 8259 JSONL\n" +
		"  --no-sync        Exit 1 if index is missing or schema-invalid\n" +
		"  -h, --help       Show help\n",
	.Rebuild = "usage: mimir map rebuild [--config <path>] [--threads <N>] [--json]\n" +
		"Force an atomic full cold rebuild of the workspace map index.\n" +
		"flags:\n" +
		"  --config <path>  Explicit path to mimir.toml\n" +
		"  --threads <N>    Worker threads (0..256; 0 = auto)\n" +
		"  --json           Output strict RFC 8259 JSONL\n" +
		"  -h, --help       Show help\n",
}

// =============================================================================
// Parsed CLI Arguments for `mimir map`
// =============================================================================

@(private = "file")
_Map_Args :: struct {
	subcmd:               _Map_Subcmd,
	positional:           string,
	has_positional:       bool,
	explicit_cfg:         string,
	threads_override:     int,
	has_threads_override: bool,
	json_mode:            bool,
	no_sync:              bool,
	// Subcommand-specific options
	depth:                int,
	has_depth:            bool,
	limit:                int,
	has_limit:            bool,
	lang:                 string,
	kind:                 string,
	in_path:              string,
	exported_only:        bool,
	locals:               bool,
	exact:                bool,
	exact_only:           bool,
	all_refs:             bool,
	direction:            mimir_map.Callers_Direction,
	include_heuristic:    bool,
	runtime_only:         bool,
	sql_format:           mimir_map.Output_Format,
	has_sql_format:       bool,
	timeout_ms:           i32,
	has_timeout_ms:       bool,
}

// Handle `mimir map [subcommand] [args] [flags]`.
@(private = "package", require_results)
_cmd_map :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	// Top-level `mimir map -h` / `mimir map --help` prints full `map` command help.
	if len(args) > 0 && (args[0] == "-h" || args[0] == "--help") {
		if len(args) > 1 {
			_write_err_line(io_ctx.stderr, "error: unexpected argument '", args[1], "' after '", args[0], "'")
			return .Usage_Or_Config
		}
		_, err := write_command_help(io_ctx.stdout, "map")
		return .IO_Error if err != .None else .Ok
	}

	subcmd := _Map_Subcmd.Overview
	sub_args := args
	if len(args) > 0 {
		switch args[0] {
		case "outline":
			subcmd = .Outline
			sub_args = args[1:]
		case "find":
			subcmd = .Find
			sub_args = args[1:]
		case "refs":
			subcmd = .Refs
			sub_args = args[1:]
		case "callers":
			subcmd = .Callers
			sub_args = args[1:]
		case "impact":
			subcmd = .Impact
			sub_args = args[1:]
		case "sql":
			subcmd = .Sql
			sub_args = args[1:]
		case "status":
			subcmd = .Status
			sub_args = args[1:]
		case "rebuild":
			subcmd = .Rebuild
			sub_args = args[1:]
		}
	}

	parsed, help_requested, parse_code := _parse_map_args(subcmd, sub_args, io_ctx)
	if parse_code != .Ok {
		return parse_code
	}
	if help_requested {
		if _write_str(io_ctx.stdout, _MAP_SUBCMD_HELP[subcmd]) != .None {
			return .IO_Error
		}
		return .Ok
	}

	// 1. Discover and strictly validate mimir.toml (works with [workspace] alone; respects [map]).
	resolved_cfg, cfg_owned, cfg_res_ok := _resolve_path_from_dir(io_ctx.cwd, parsed.explicit_cfg, allocator)
	if !cfg_res_ok {
		_write_err_line(io_ctx.stderr, "error: failed to resolve config path")
		return .IO_Error
	}
	defer if cfg_owned {
		delete(resolved_cfg, allocator)
	}

	start_dir := io_ctx.cwd if len(io_ctx.cwd) > 0 else "."
	cfg, cfg_status := config.load_config_discover(start_dir, resolved_cfg, allocator)
	defer config.config_destroy(&cfg)

	effective_json := parsed.json_mode || (parsed.subcmd == .Sql && parsed.has_sql_format && parsed.sql_format == .Json)

	switch cfg_status {
	case .Not_Found:
		_write_err_line(io_ctx.stderr, "error: mimir.toml not found; run 'mimir init' or pass '--config <path>'")
		return .Usage_Or_Config
	case .IO_Error:
		_write_err_line(io_ctx.stderr, "error: failed to read configuration file")
		if len(cfg.diags.items) > 0 {
			_ = diag.format_bag_compact(io_ctx.stderr, &cfg.diags, &cfg.sf)
		}
		return .IO_Error
	case .Too_Large, .Invalid:
		fmt_err := diag.format_bag_jsonl(io_ctx.stdout, &cfg.diags, &cfg.sf) if effective_json else diag.format_bag_compact(io_ctx.stdout, &cfg.diags, &cfg.sf)
		if fmt_err != .None {
			return .IO_Error
		}
		return .Diag_Error
	case .Ok:
	}

	// 2. Build Map_Options from loaded config + CLI overrides.
	map_opts := mimir_map.Map_Options{
		project_root = cfg.project_root,
		cfg          = &cfg,
		threads      = parsed.threads_override if parsed.has_threads_override else cfg.workspace.threads,
	}
	if parsed.locals {
		map_opts.include_locals = true
		map_opts.has_include_locals = true
	}

	// 3. Normalize path/target arguments relative to cfg.project_root (rejecting escapes with exit 2!).
	norm_pos := ""
	norm_pos_owned := false
	defer if norm_pos_owned {
		delete(norm_pos, allocator)
	}

	norm_in := ""
	norm_in_owned := false
	defer if norm_in_owned {
		delete(norm_in, allocator)
	}

	if len(parsed.in_path) > 0 {
		rel, escaped, ok := _normalize_path_within_root(parsed.in_path, start_dir, cfg.project_root, allocator)
		if !ok {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return .IO_Error
		}
		if escaped {
			_write_err_line(io_ctx.stderr, "error: path '", parsed.in_path, "' escapes project root")
			return .Usage_Or_Config
		}
		norm_in = rel
		norm_in_owned = len(rel) > 0
	}

	switch parsed.subcmd {
	case .Overview, .Outline:
		if parsed.has_positional {
			rel, escaped, ok := _normalize_path_within_root(parsed.positional, start_dir, cfg.project_root, allocator)
			if !ok {
				_write_err_line(io_ctx.stderr, "error: out of memory")
				return .IO_Error
			}
			if escaped {
				_write_err_line(io_ctx.stderr, "error: path '", parsed.positional, "' escapes project root")
				return .Usage_Or_Config
			}
			norm_pos = rel
			norm_pos_owned = len(rel) > 0
		}
	case .Refs, .Callers:
		if parsed.has_positional {
			nt, owned, escaped, ok := _normalize_target_within_root(parsed.positional, start_dir, cfg.project_root, false, allocator)
			if !ok {
				_write_err_line(io_ctx.stderr, "error: out of memory")
				return .IO_Error
			}
			if escaped {
				_write_err_line(io_ctx.stderr, "error: target path '", parsed.positional, "' escapes project root")
				return .Usage_Or_Config
			}
			norm_pos = nt
			norm_pos_owned = owned
		}
	case .Impact:
		if parsed.has_positional {
			nt, owned, escaped, ok := _normalize_target_within_root(parsed.positional, start_dir, cfg.project_root, true, allocator)
			if !ok {
				_write_err_line(io_ctx.stderr, "error: out of memory")
				return .IO_Error
			}
			if escaped {
				_write_err_line(io_ctx.stderr, "error: target path '", parsed.positional, "' escapes project root")
				return .Usage_Or_Config
			}
			norm_pos = nt
			norm_pos_owned = owned
		}
	case .Find, .Sql, .Status, .Rebuild:
		norm_pos = parsed.positional
	}

	// 4. Enforce `--no-sync` cleanly (never create or initialize a missing DB; exit 1 if missing/invalid).
	if parsed.no_sync {
		st, st_err := mimir_map.status_workspace(map_opts, allocator)
		if st_err != .None {
			return _report_map_error(st_err, "", "", io_ctx)
		}
		if !st.exists {
			_write_err_line(io_ctx.stderr, "error: map index not found; run 'mimir map' without '--no-sync' to build it")
			return .Diag_Error
		}
		if !st.schema_ok {
			_write_err_line(io_ctx.stderr, "error: map index schema is invalid or incompatible; run 'mimir map rebuild'")
			return .Diag_Error
		}
	}

	// 5. Execute subcommand into memory buffer so errors/disambiguation route cleanly to stderr!
	out_sb: strings.Builder
	strings.builder_init(&out_sb, allocator)
	defer strings.builder_destroy(&out_sb)
	buf_w := strings.to_writer(&out_sb)

	out_fmt := mimir_map.Output_Format.Json if parsed.json_mode else mimir_map.Output_Format.Compact
	map_err := mimir_map.Map_Error.None

	switch parsed.subcmd {
	case .Overview:
		map_err = mimir_map.run_overview(buf_w, map_opts, mimir_map.Overview_Options{
			path   = norm_pos,
			limit  = parsed.limit,
			format = out_fmt,
		}, allocator)
	case .Outline:
		map_err = mimir_map.run_outline(buf_w, map_opts, mimir_map.Outline_Options{
			target        = norm_pos,
			kind          = parsed.kind,
			exported_only = parsed.exported_only,
			limit         = parsed.limit,
			format        = out_fmt,
		}, allocator)
	case .Find:
		map_err = mimir_map.run_find(buf_w, map_opts, mimir_map.Find_Options{
			query         = norm_pos,
			kind          = parsed.kind,
			in_path       = norm_in,
			exported_only = parsed.exported_only,
			exact         = parsed.exact,
			limit         = parsed.limit,
			format        = out_fmt,
		}, allocator)
	case .Refs:
		// Default includes both exact & clearly separated heuristic sections; `--exact-only` hides heuristic.
		include_heur := !parsed.exact_only
		if parsed.all_refs {
			include_heur = true
		}
		map_err = mimir_map.run_refs(buf_w, map_opts, mimir_map.Refs_Options{
			target            = norm_pos,
			include_heuristic = include_heur,
			limit             = parsed.limit,
			format            = out_fmt,
		}, allocator)
	case .Callers:
		map_err = mimir_map.run_callers(buf_w, map_opts, mimir_map.Callers_Options{
			target            = norm_pos,
			direction         = parsed.direction,
			depth             = parsed.depth,
			include_heuristic = parsed.include_heuristic,
			limit             = parsed.limit,
			format            = out_fmt,
		}, allocator)
	case .Impact:
		if parsed.runtime_only {
			map_err = _run_impact_runtime_only(buf_w, map_opts, mimir_map.Impact_Options{
				target = norm_pos,
				depth  = parsed.depth,
				limit  = parsed.limit,
				format = out_fmt,
			}, parsed.no_sync, allocator)
		} else {
			map_err = mimir_map.run_impact(buf_w, map_opts, mimir_map.Impact_Options{
				target = norm_pos,
				depth  = parsed.depth,
				limit  = parsed.limit,
				format = out_fmt,
			}, allocator)
		}
	case .Sql:
		sql_fmt := mimir_map.Output_Format.Compact
		if parsed.has_sql_format {
			sql_fmt = parsed.sql_format
		} else if parsed.json_mode {
			sql_fmt = .Json
		}
		map_err = mimir_map.run_sql(buf_w, map_opts, mimir_map.Sql_Options{
			query      = norm_pos,
			timeout_ms = parsed.timeout_ms,
			limit      = parsed.limit,
			format     = sql_fmt,
		}, allocator)
	case .Status:
		map_err = mimir_map.run_status(buf_w, map_opts, mimir_map.Status_Options{
			format = out_fmt,
		}, allocator)
	case .Rebuild:
		map_err = mimir_map.run_rebuild(buf_w, map_opts, mimir_map.Rebuild_Options{
			format = out_fmt,
		}, allocator)
	}

	raw_out := strings.to_string(out_sb)
	if map_err != .None {
		return _report_map_error(map_err, parsed.positional, raw_out, io_ctx)
	}

	// 6. Apply optional CLI-level post-filters cleanly (--depth/--lang on overview, --depth on outline, --kind/--in on refs).
	final_out := raw_out
	filtered_sb: strings.Builder
	has_filtered := false
	defer if has_filtered {
		strings.builder_destroy(&filtered_sb)
	}

	if parsed.subcmd == .Overview && (parsed.has_depth || len(parsed.lang) > 0) {
		strings.builder_init(&filtered_sb, allocator)
		has_filtered = true
		_filter_overview_output(&filtered_sb, raw_out, parsed.has_depth, parsed.depth, parsed.lang, parsed.json_mode)
		final_out = strings.to_string(filtered_sb)
	} else if parsed.subcmd == .Outline && parsed.has_depth {
		strings.builder_init(&filtered_sb, allocator)
		has_filtered = true
		_filter_outline_depth(&filtered_sb, raw_out, parsed.depth, parsed.json_mode)
		final_out = strings.to_string(filtered_sb)
	} else if parsed.subcmd == .Refs && (len(parsed.kind) > 0 || len(norm_in) > 0) {
		strings.builder_init(&filtered_sb, allocator)
		has_filtered = true
		_filter_refs_output(&filtered_sb, raw_out, parsed.kind, norm_in, parsed.json_mode)
		final_out = strings.to_string(filtered_sb)
	}

	if _write_str(io_ctx.stdout, final_out) != .None {
		return .IO_Error
	}
	return .Ok
}

// =============================================================================
// Strict Flag & Argument Parser
// =============================================================================

@(private = "file", require_results)
_parse_map_args :: proc(
	subcmd: _Map_Subcmd,
	args: []string,
	io_ctx: Run_IO,
) -> (
	out: _Map_Args,
	help_requested: bool,
	code: Exit_Code,
) {
	out.subcmd = subcmd
	end_of_flags := false

	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if !end_of_flags {
			if arg == "--" {
				end_of_flags = true
				continue
			}
			if arg == "-h" || arg == "--help" {
				return out, true, .Ok
			}

			// Shared flags across subcommands.
			if arg == "--json" {
				out.json_mode = true
				continue
			}
			if arg == "--no-sync" {
				if subcmd == .Rebuild {
					_write_err_line(io_ctx.stderr, "error: '--no-sync' cannot be combined with 'map rebuild'")
					return {}, false, .Usage_Or_Config
				}
				out.no_sync = true
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--config"); matched {
				if !ok {
					_write_err_line(io_ctx.stderr, "error: '--config' requires a non-empty file path")
					return {}, false, .Usage_Or_Config
				}
				out.explicit_cfg = val
				continue
			}
			if val, matched, ok := _parse_flag_value(args, &i, "--threads"); matched {
				if !ok {
					_write_err_line(io_ctx.stderr, "error: '--threads' requires an integer in 0..256")
					return {}, false, .Usage_Or_Config
				}
				parsed_n, p_ok := strconv.parse_int(val, 10)
				if !p_ok || parsed_n < 0 || parsed_n > config.MAX_THREADS {
					_write_err_line(io_ctx.stderr, "error: invalid '--threads' value '", val, "' (expected integer 0..256)")
					return {}, false, .Usage_Or_Config
				}
				out.threads_override = parsed_n
				out.has_threads_override = true
				continue
			}

			// Subcommand-specific flags.
			if subcmd != .Status && subcmd != .Rebuild {
				if val, matched, ok := _parse_flag_value(args, &i, "--limit"); matched {
					if !ok {
						_write_err_line(io_ctx.stderr, "error: '--limit' requires an integer in 1..10000")
						return {}, false, .Usage_Or_Config
					}
					n, p_ok := strconv.parse_int(val, 10)
					if !p_ok || n < 1 || n > _MAP_LIMIT_MAX {
						_write_err_line(io_ctx.stderr, "error: invalid '--limit' value '", val, "' (expected integer 1..10000)")
						return {}, false, .Usage_Or_Config
					}
					out.limit = n
					out.has_limit = true
					continue
				}
			}

			switch subcmd {
			case .Overview:
				if val, matched, ok := _parse_flag_value(args, &i, "--depth"); matched {
					if !ok {
						_write_err_line(io_ctx.stderr, "error: '--depth' requires an integer in 1..64")
						return {}, false, .Usage_Or_Config
					}
					n, p_ok := strconv.parse_int(val, 10)
					if !p_ok || n < 1 || n > _MAP_DEPTH_MAX_TREE {
						_write_err_line(io_ctx.stderr, "error: invalid '--depth' value '", val, "' (expected integer 1..64)")
						return {}, false, .Usage_Or_Config
					}
					out.depth = n
					out.has_depth = true
					continue
				}
				if val, matched, ok := _parse_flag_value(args, &i, "--lang"); matched {
					if !ok {
						_write_err_line(io_ctx.stderr, "error: '--lang' requires a non-empty language name")
						return {}, false, .Usage_Or_Config
					}
					out.lang = val
					continue
				}
			case .Outline:
				if arg == "--exported" {
					out.exported_only = true
					continue
				}
				if arg == "--locals" {
					out.locals = true
					continue
				}
				if val, matched, ok := _parse_flag_value(args, &i, "--kind"); matched {
					if !ok {
						_write_err_line(io_ctx.stderr, "error: '--kind' requires a non-empty symbol kind")
						return {}, false, .Usage_Or_Config
					}
					out.kind = val
					continue
				}
				if val, matched, ok := _parse_flag_value(args, &i, "--depth"); matched {
					if !ok {
						_write_err_line(io_ctx.stderr, "error: '--depth' requires an integer in 1..64")
						return {}, false, .Usage_Or_Config
					}
					n, p_ok := strconv.parse_int(val, 10)
					if !p_ok || n < 1 || n > _MAP_DEPTH_MAX_TREE {
						_write_err_line(io_ctx.stderr, "error: invalid '--depth' value '", val, "' (expected integer 1..64)")
						return {}, false, .Usage_Or_Config
					}
					out.depth = n
					out.has_depth = true
					continue
				}
			case .Find:
				if arg == "--exported" {
					out.exported_only = true
					continue
				}
				if arg == "--exact" {
					out.exact = true
					continue
				}
				if val, matched, ok := _parse_flag_value(args, &i, "--kind"); matched {
					if !ok {
						_write_err_line(io_ctx.stderr, "error: '--kind' requires a non-empty symbol kind")
						return {}, false, .Usage_Or_Config
					}
					out.kind = val
					continue
				}
				if val, matched, ok := _parse_flag_value(args, &i, "--in"); matched {
					if !ok {
						_write_err_line(io_ctx.stderr, "error: '--in' requires a non-empty path")
						return {}, false, .Usage_Or_Config
					}
					out.in_path = val
					continue
				}
			case .Refs:
				if arg == "--exact-only" {
					out.exact_only = true
					continue
				}
				if arg == "--all" {
					out.all_refs = true
					continue
				}
				if val, matched, ok := _parse_flag_value(args, &i, "--kind"); matched {
					if !ok {
						_write_err_line(io_ctx.stderr, "error: '--kind' requires a non-empty reference kind")
						return {}, false, .Usage_Or_Config
					}
					out.kind = val
					continue
				}
				if val, matched, ok := _parse_flag_value(args, &i, "--in"); matched {
					if !ok {
						_write_err_line(io_ctx.stderr, "error: '--in' requires a non-empty path")
						return {}, false, .Usage_Or_Config
					}
					out.in_path = val
					continue
				}
			case .Callers:
				if arg == "--include-heuristic" {
					out.include_heuristic = true
					continue
				}
				if val, matched, ok := _parse_flag_value(args, &i, "--direction"); matched {
					if !ok {
						_write_err_line(io_ctx.stderr, "error: '--direction' requires 'in' or 'out'")
						return {}, false, .Usage_Or_Config
					}
					if val == "in" {
						out.direction = .In
					} else if val == "out" {
						out.direction = .Out
					} else {
						_write_err_line(io_ctx.stderr, "error: invalid '--direction' value '", val, "' (expected 'in' or 'out')")
						return {}, false, .Usage_Or_Config
					}
					continue
				}
				if val, matched, ok := _parse_flag_value(args, &i, "--depth"); matched {
					if !ok {
						_write_err_line(io_ctx.stderr, "error: '--depth' requires an integer in 1..10")
						return {}, false, .Usage_Or_Config
					}
					n, p_ok := strconv.parse_int(val, 10)
					if !p_ok || n < 1 || n > _MAP_DEPTH_MAX_CALLERS {
						_write_err_line(io_ctx.stderr, "error: invalid '--depth' value '", val, "' (expected integer 1..10)")
						return {}, false, .Usage_Or_Config
					}
					out.depth = n
					out.has_depth = true
					continue
				}
			case .Impact:
				if arg == "--runtime-only" {
					out.runtime_only = true
					continue
				}
				if val, matched, ok := _parse_flag_value(args, &i, "--depth"); matched {
					if !ok {
						_write_err_line(io_ctx.stderr, "error: '--depth' requires an integer in 1..32")
						return {}, false, .Usage_Or_Config
					}
					n, p_ok := strconv.parse_int(val, 10)
					if !p_ok || n < 1 || n > _MAP_DEPTH_MAX_IMPACT {
						_write_err_line(io_ctx.stderr, "error: invalid '--depth' value '", val, "' (expected integer 1..32)")
						return {}, false, .Usage_Or_Config
					}
					out.depth = n
					out.has_depth = true
					continue
				}
			case .Sql:
				if val, matched, ok := _parse_flag_value(args, &i, "--format"); matched {
					if !ok {
						_write_err_line(io_ctx.stderr, "error: '--format' requires 'compact', 'tsv', or 'json'")
						return {}, false, .Usage_Or_Config
					}
					switch val {
					case "compact":
						out.sql_format = .Compact
					case "tsv":
						out.sql_format = .Tsv
					case "json":
						out.sql_format = .Json
					case:
						_write_err_line(io_ctx.stderr, "error: invalid '--format' value '", val, "' (expected compact, tsv, or json)")
						return {}, false, .Usage_Or_Config
					}
					out.has_sql_format = true
					continue
				}
				if val, matched, ok := _parse_flag_value(args, &i, "--timeout-ms"); matched {
					if !ok {
						_write_err_line(io_ctx.stderr, "error: '--timeout-ms' requires an integer in 1..60000")
						return {}, false, .Usage_Or_Config
					}
					n, p_ok := strconv.parse_int(val, 10)
					if !p_ok || n < 1 || n > _MAP_SQL_TIMEOUT_MAX_MS {
						_write_err_line(io_ctx.stderr, "error: invalid '--timeout-ms' value '", val, "' (expected integer 1..60000)")
						return {}, false, .Usage_Or_Config
					}
					out.timeout_ms = i32(n)
					out.has_timeout_ms = true
					continue
				}
			case .Status, .Rebuild:
			}

			if len(arg) > 0 && arg[0] == '-' {
				_write_err_line(io_ctx.stderr, "error: unknown flag '", arg, "' for 'map ", _map_subcmd_name(subcmd), "'; run 'mimir map ", _map_subcmd_name(subcmd), " --help'")
				return {}, false, .Usage_Or_Config
			}
		}

		// Positional argument validation.
		if subcmd == .Status || subcmd == .Rebuild {
			_write_err_line(io_ctx.stderr, "error: unexpected argument '", arg, "' for 'map ", _map_subcmd_name(subcmd), "'")
			return {}, false, .Usage_Or_Config
		}
		if out.has_positional {
			_write_err_line(io_ctx.stderr, "error: unexpected extra argument '", arg, "' for 'map ", _map_subcmd_name(subcmd), "'")
			return {}, false, .Usage_Or_Config
		}
		out.positional = arg
		out.has_positional = true
	}

	// Cross-flag & required positional checks.
	if subcmd == .Refs && out.exact_only && out.all_refs {
		_write_err_line(io_ctx.stderr, "error: '--exact-only' and '--all' cannot be combined")
		return {}, false, .Usage_Or_Config
	}
	if subcmd == .Sql && out.json_mode && out.has_sql_format && out.sql_format != .Json {
		_write_err_line(io_ctx.stderr, "error: '--json' conflicts with '--format' (use '--format json' or omit '--json')")
		return {}, false, .Usage_Or_Config
	}

	switch subcmd {
	case .Outline:
		if !out.has_positional || len(out.positional) == 0 {
			_write_err_line(io_ctx.stderr, "error: 'map outline' requires <file|dir>; run 'mimir map outline --help'")
			return {}, false, .Usage_Or_Config
		}
	case .Find:
		if !out.has_positional || len(out.positional) == 0 {
			_write_err_line(io_ctx.stderr, "error: 'map find' requires <query>; run 'mimir map find --help'")
			return {}, false, .Usage_Or_Config
		}
	case .Refs:
		if !out.has_positional || len(out.positional) == 0 {
			_write_err_line(io_ctx.stderr, "error: 'map refs' requires <target>; run 'mimir map refs --help'")
			return {}, false, .Usage_Or_Config
		}
	case .Callers:
		if !out.has_positional || len(out.positional) == 0 {
			_write_err_line(io_ctx.stderr, "error: 'map callers' requires <target>; run 'mimir map callers --help'")
			return {}, false, .Usage_Or_Config
		}
	case .Impact:
		if !out.has_positional || len(out.positional) == 0 {
			_write_err_line(io_ctx.stderr, "error: 'map impact' requires <file|symbol>; run 'mimir map impact --help'")
			return {}, false, .Usage_Or_Config
		}
	case .Sql:
		if !out.has_positional || len(out.positional) == 0 {
			_write_err_line(io_ctx.stderr, "error: 'map sql' requires \"<SELECT ...>\"; run 'mimir map sql --help'")
			return {}, false, .Usage_Or_Config
		}
	case .Overview, .Status, .Rebuild:
	}

	return out, false, .Ok
}

@(private = "file", require_results)
_map_subcmd_name :: proc "contextless" (s: _Map_Subcmd) -> string {
	switch s {
	case .Overview:
		return "overview"
	case .Outline:
		return "outline"
	case .Find:
		return "find"
	case .Refs:
		return "refs"
	case .Callers:
		return "callers"
	case .Impact:
		return "impact"
	case .Sql:
		return "sql"
	case .Status:
		return "status"
	case .Rebuild:
		return "rebuild"
	}
	return ""
}

// =============================================================================
// Error Reporting & Exit Code Mapping
// =============================================================================

@(private = "file", require_results)
_report_map_error :: proc(
	err: mimir_map.Map_Error,
	target_label: string,
	buffered_out: string,
	io_ctx: Run_IO,
) -> Exit_Code {
	switch err {
	case .None:
		return .Ok
	case .Ambiguous_Target:
		if len(buffered_out) > 0 {
			_ = _write_str(io_ctx.stderr, buffered_out)
		} else {
			_write_err_line(io_ctx.stderr, "error: ambiguous target '", target_label, "'; specify file#qualname or file:line")
		}
		return .Diag_Error
	case .Not_Found:
		if len(target_label) > 0 {
			_write_err_line(io_ctx.stderr, "error: target not found: '", target_label, "'")
		} else {
			_write_err_line(io_ctx.stderr, "error: target not found")
		}
		return .Diag_Error
	case .SQL_Denied:
		_write_err_line(io_ctx.stderr, "error: SQL query denied by read-only sandbox (only single read-only SELECT/FTS5 statements are permitted)")
		return .Diag_Error
	case .SQL_Timeout:
		_write_err_line(io_ctx.stderr, "error: SQL query exceeded timeout limit")
		return .Diag_Error
	case .SQL_Error:
		_write_err_line(io_ctx.stderr, "error: SQL query failed (syntax error or resource limit exceeded)")
		return .Diag_Error
	case .Invalid_Options:
		_write_err_line(io_ctx.stderr, "error: invalid map options")
		return .Usage_Or_Config
	case .Walk_Error:
		_write_err_line(io_ctx.stderr, "error: failed to walk workspace")
		return .IO_Error
	case .Lock_Error:
		_write_err_line(io_ctx.stderr, "error: failed to acquire map index lock")
		return .IO_Error
	case .DB_Error:
		_write_err_line(io_ctx.stderr, "error: map index database error")
		return .IO_Error
	case .Write_Error:
		_write_err_line(io_ctx.stderr, "error: failed to write output")
		return .IO_Error
	case .OOM:
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	return .IO_Error
}

// =============================================================================
// Path & Target Normalization Relative to `project_root` (Escape-Guarded!)
// =============================================================================

@(private = "file", require_results)
_clean_abs_path :: proc(raw: string, alloc: mem.Allocator) -> (string, bool) {
	if len(raw) == 0 {
		return "", true
	}

	// Normalize separators to `/`.
	norm, n_err := make([]u8, len(raw), alloc)
	if n_err != .None {
		return "", false
	}
	defer delete(norm, alloc)
	for i in 0 ..< len(raw) {
		norm[i] = '/' if raw[i] == '\\' else raw[i]
	}
	s := string(norm)

	prefix := ""
	rest := s
	if len(s) >= 2 && s[1] == ':' {
		prefix = s[:2]
		rest = s[2:]
	}
	has_leading_slash := len(rest) > 0 && rest[0] == '/'

	segs, s_err := make([dynamic]string, 0, 16, alloc)
	if s_err != .None {
		return "", false
	}
	defer delete(segs)

	pos := 0
	for pos < len(rest) {
		for pos < len(rest) && rest[pos] == '/' {
			pos += 1
		}
		if pos >= len(rest) {
			break
		}
		start := pos
		for pos < len(rest) && rest[pos] != '/' {
			pos += 1
		}
		seg := rest[start:pos]
		if seg == "." {
			continue
		}
		if seg == ".." {
			if len(segs) > 0 {
				pop(&segs)
			}
			continue
		}
		if _, a_err := append(&segs, seg); a_err != .None {
			return "", false
		}
	}

	b: strings.Builder
	strings.builder_init(&b, alloc)
	if len(prefix) > 0 {
		strings.write_string(&b, prefix)
	}
	if has_leading_slash {
		strings.write_byte(&b, '/')
	}
	for seg, idx in segs {
		if idx > 0 {
			strings.write_byte(&b, '/')
		}
		strings.write_string(&b, seg)
	}
	return strings.to_string(b), true
}

@(private = "file", require_results)
_starts_with_dot_rel :: proc "contextless" (p: string) -> bool {
	if p == "." || p == ".." {
		return true
	}
	if len(p) >= 2 && p[0] == '.' && (p[1] == '/' || p[1] == '\\') {
		return true
	}
	if len(p) >= 3 && p[0] == '.' && p[1] == '.' && (p[2] == '/' || p[2] == '\\') {
		return true
	}
	return false
}

@(private = "file", require_results)
_rel_from_clean_root :: proc(clean_cand: string, clean_root: string, alloc: mem.Allocator) -> (rel: string, inside: bool, ok: bool) {
	if clean_cand == clean_root {
		return "", true, true
	}
	if len(clean_cand) > len(clean_root) && strings.has_prefix(clean_cand, clean_root) {
		if clean_root == "/" {
			cloned, cerr := strings.clone(clean_cand[1:], alloc)
			if cerr != .None {
				return "", false, false
			}
			return cloned, true, true
		}
		if clean_cand[len(clean_root)] == '/' {
			cloned, cerr := strings.clone(clean_cand[len(clean_root) + 1:], alloc)
			if cerr != .None {
				return "", false, false
			}
			return cloned, true, true
		}
	}
	return "", false, true
}

@(private = "file", require_results)
_normalize_path_within_root :: proc(
	raw_path: string,
	cwd: string,
	project_root: string,
	alloc: mem.Allocator,
) -> (
	rel: string,
	escaped: bool,
	ok: bool,
) {
	if len(raw_path) == 0 {
		return "", false, true
	}

	abs_root_raw, r_err := os.get_absolute_path(project_root, alloc)
	if r_err != nil {
		return "", false, false
	}
	defer delete(abs_root_raw, alloc)
	clean_root, cr_ok := _clean_abs_path(abs_root_raw, alloc)
	if !cr_ok {
		return "", false, false
	}
	defer delete(clean_root, alloc)

	abs_cwd_raw, c_err := os.get_absolute_path(cwd, alloc)
	if c_err != nil {
		return "", false, false
	}
	defer delete(abs_cwd_raw, alloc)
	clean_cwd, cc_ok := _clean_abs_path(abs_cwd_raw, alloc)
	if !cc_ok {
		return "", false, false
	}
	defer delete(clean_cwd, alloc)

	if os.is_absolute_path(raw_path) {
		clean_cand, ca_ok := _clean_abs_path(raw_path, alloc)
		if !ca_ok {
			return "", false, false
		}
		defer delete(clean_cand, alloc)
		out_rel, inside, r_ok := _rel_from_clean_root(clean_cand, clean_root, alloc)
		if !r_ok {
			return "", false, false
		}
		if !inside {
			return "", true, true
		}
		return out_rel, false, true
	}

	// Try resolving relative to `cwd` first.
	cwd_joined, cj_err := os.join_path({clean_cwd, raw_path}, alloc)
	if cj_err != .None {
		return "", false, false
	}
	defer delete(cwd_joined, alloc)
	clean_cwd_cand, ccc_ok := _clean_abs_path(cwd_joined, alloc)
	if !ccc_ok {
		return "", false, false
	}
	defer delete(clean_cwd_cand, alloc)

	if os.exists(clean_cwd_cand) {
		out_rel, inside, r_ok := _rel_from_clean_root(clean_cwd_cand, clean_root, alloc)
		if !r_ok {
			return "", false, false
		}
		if !inside {
			return "", true, true
		}
		return out_rel, false, true
	}

	// If `cwd` is nested inside `project_root` and the user passed a project-root-relative path
	// (not starting with `.` or `..`), allow matching against `project_root` if it exists there!
	if clean_cwd != clean_root && !_starts_with_dot_rel(raw_path) {
		root_joined, rj_err := os.join_path({clean_root, raw_path}, alloc)
		if rj_err == .None {
			defer delete(root_joined, alloc)
			clean_root_cand, crc_ok := _clean_abs_path(root_joined, alloc)
			if crc_ok {
				defer delete(clean_root_cand, alloc)
				if os.exists(clean_root_cand) {
					out_rel, inside, r_ok := _rel_from_clean_root(clean_root_cand, clean_root, alloc)
					if !r_ok {
						return "", false, false
					}
					if !inside {
						return "", true, true
					}
					return out_rel, false, true
				}
			}
		}
	}

	// Fall back to `cwd`-relative lexical resolution (catches `../../outside` even if nonexistent!).
	out_rel, inside, r_ok := _rel_from_clean_root(clean_cwd_cand, clean_root, alloc)
	if !r_ok {
		return "", false, false
	}
	if !inside {
		return "", true, true
	}
	return out_rel, false, true
}

@(private = "file", require_results)
_parse_pos_int_suffix :: proc "contextless" (s: string) -> (i64, bool) {
	if len(s) == 0 {
		return 0, false
	}
	val := i64(0)
	for i in 0 ..< len(s) {
		ch := s[i]
		if ch < '0' || ch > '9' {
			return 0, false
		}
		val = val * 10 + i64(ch - '0')
		if val > 1_000_000_000 {
			return 0, false
		}
	}
	return val, val > 0
}

@(private = "file", require_results)
_split_target_file_loc :: proc "contextless" (raw: string) -> (file_part: string, suffix: string, is_loc: bool) {
	last_colon := -1
	prev_colon := -1
	for i := len(raw) - 1; i >= 0; i -= 1 {
		if raw[i] == ':' {
			if last_colon < 0 {
				last_colon = i
			} else {
				prev_colon = i
				break
			}
		}
	}
	if last_colon <= 0 || last_colon + 1 >= len(raw) {
		return "", "", false
	}
	if _, ok1 := _parse_pos_int_suffix(raw[last_colon + 1:]); !ok1 {
		return "", "", false
	}
	if prev_colon > 0 && prev_colon + 1 < last_colon {
		if _, ok0 := _parse_pos_int_suffix(raw[prev_colon + 1:last_colon]); ok0 {
			return raw[:prev_colon], raw[prev_colon:], true
		}
	}
	return raw[:last_colon], raw[last_colon:], true
}

@(private = "file", require_results)
_normalize_target_within_root :: proc(
	raw_target: string,
	cwd: string,
	project_root: string,
	allow_bare_file: bool,
	alloc: mem.Allocator,
) -> (
	norm: string,
	owned: bool,
	escaped: bool,
	ok: bool,
) {
	// Form 1: `file#qualname`
	if hash_idx := strings.index_byte(raw_target, '#'); hash_idx > 0 && hash_idx + 1 < len(raw_target) {
		file_part := raw_target[:hash_idx]
		qual_part := raw_target[hash_idx:]
		rel, esc, r_ok := _normalize_path_within_root(file_part, cwd, project_root, alloc)
		if !r_ok {
			return "", false, false, false
		}
		if esc {
			return "", false, true, true
		}
		defer if len(rel) > 0 {
			delete(rel, alloc)
		}
		joined, j_err := strings.concatenate({rel, qual_part}, alloc)
		if j_err != .None {
			return "", false, false, false
		}
		return joined, true, false, true
	}

	// Form 2: `file:line` or `file:line:col`
	if file_part, loc_suffix, is_loc := _split_target_file_loc(raw_target); is_loc {
		rel, esc, r_ok := _normalize_path_within_root(file_part, cwd, project_root, alloc)
		if !r_ok {
			return "", false, false, false
		}
		if esc {
			return "", false, true, true
		}
		defer if len(rel) > 0 {
			delete(rel, alloc)
		}
		joined, j_err := strings.concatenate({rel, loc_suffix}, alloc)
		if j_err != .None {
			return "", false, false, false
		}
		return joined, true, false, true
	}

	// Form 3: Bare file path (for `impact`) or bare symbol name.
	if allow_bare_file {
		looks_like_path := os.is_absolute_path(raw_target) ||
			_starts_with_dot_rel(raw_target) ||
			strings.contains_any(raw_target, "/\\")
		if looks_like_path {
			rel, esc, r_ok := _normalize_path_within_root(raw_target, cwd, project_root, alloc)
			if !r_ok {
				return "", false, false, false
			}
			if esc {
				return "", false, true, true
			}
			return rel, len(rel) > 0, false, true
		}
		// Check if a bare filename exists in `cwd` (e.g. `mimir map impact math.ts` from `cwd=src`).
		cwd_file, cf_err := os.join_path({cwd, raw_target}, alloc)
		if cf_err == .None {
			exists_here := os.is_file(cwd_file)
			delete(cwd_file, alloc)
			if exists_here {
				rel, esc, r_ok := _normalize_path_within_root(raw_target, cwd, project_root, alloc)
				if !r_ok {
					return "", false, false, false
				}
				if esc {
					return "", false, true, true
				}
				return rel, len(rel) > 0, false, true
			}
		}
	}

	return raw_target, false, false, true
}

// =============================================================================
// CLI-Level Output Post-Filters (`--depth`, `--lang`, `refs --kind`/`--in`)
// =============================================================================

@(private = "file", require_results)
_rel_path_depth :: proc "contextless" (dir_path: string) -> int {
	if len(dir_path) == 0 || dir_path == "." {
		return 0
	}
	d := 1
	for i in 0 ..< len(dir_path) {
		if dir_path[i] == '/' {
			d += 1
		}
	}
	return d
}

@(private = "file", require_results)
_qualname_depth :: proc "contextless" (qn: string) -> int {
	if len(qn) == 0 {
		return 0
	}
	d := 1
	for i in 0 ..< len(qn) {
		if qn[i] == '.' {
			d += 1
		}
	}
	return d
}

@(private = "file", require_results)
_path_matches_prefix :: proc "contextless" (rel_path: string, prefix: string) -> bool {
	if len(prefix) == 0 {
		return true
	}
	if rel_path == prefix {
		return true
	}
	return len(rel_path) > len(prefix) && rel_path[:len(prefix)] == prefix && rel_path[len(prefix)] == '/'
}

// Extract a simple JSON string field value `"<key>":"<val>"` from a minified JSONL line.
@(private = "file", require_results)
_extract_json_str_field :: proc "contextless" (line: string, field_prefix: string) -> (string, bool) {
	idx := strings.index(line, field_prefix)
	if idx < 0 {
		return "", false
	}
	start := idx + len(field_prefix)
	i := start
	for i < len(line) {
		if line[i] == '\\' && i + 1 < len(line) {
			i += 2
			continue
		}
		if line[i] == '"' {
			return line[start:i], true
		}
		i += 1
	}
	return "", false
}

@(private = "file")
_filter_overview_output :: proc(
	dst: ^strings.Builder,
	raw: string,
	has_depth: bool,
	max_depth: int,
	lang_filter: string,
	json_mode: bool,
) {
	if json_mode {
		pos := 0
		for pos < len(raw) {
			end := pos
			for end < len(raw) && raw[end] != '\n' {
				end += 1
			}
			line := raw[pos:end]
			pos = end + 1
			if len(line) == 0 {
				continue
			}
			keep := true
			if has_depth && strings.has_prefix(line, `{"type":"dir",`) {
				if p, ok := _extract_json_str_field(line, `"path":"`); ok {
					keep = _rel_path_depth(p) <= max_depth
				}
			} else if len(lang_filter) > 0 && strings.has_prefix(line, `{"type":"entry",`) {
				if l, ok := _extract_json_str_field(line, `"language":"`); ok {
					keep = l == lang_filter
				}
			}
			if keep {
				strings.write_string(dst, line)
				strings.write_byte(dst, '\n')
			}
		}
		return
	}

	section := ""
	pending_header := ""
	pos := 0
	for pos < len(raw) {
		end := pos
		for end < len(raw) && raw[end] != '\n' {
			end += 1
		}
		line := raw[pos:end]
		pos = end + 1

		if line == "dirs:" || line == "entries:" || line == "hubs:" || line == "exports:" {
			section = line
			pending_header = line
			continue
		}
		if !strings.has_prefix(line, "  ") {
			section = ""
			pending_header = ""
			strings.write_string(dst, line)
			strings.write_byte(dst, '\n')
			continue
		}

		keep := true
		body := line[2:]
		if section == "dirs:" && has_depth {
			sp_idx := strings.index_byte(body, ' ')
			dir_p := body[:sp_idx] if sp_idx > 0 else body
			keep = _rel_path_depth(dir_p) <= max_depth
		} else if section == "entries:" && len(lang_filter) > 0 {
			lp := strings.index(body, " (")
			if lp >= 0 {
				rest := body[lp + 2:]
				rp := strings.index_byte(rest, ')')
				if rp >= 0 {
					keep = rest[:rp] == lang_filter
				}
			}
		}

		if keep {
			if len(pending_header) > 0 {
				strings.write_string(dst, pending_header)
				strings.write_byte(dst, '\n')
				pending_header = ""
			}
			strings.write_string(dst, line)
			strings.write_byte(dst, '\n')
		}
	}
}

@(private = "file")
_filter_outline_depth :: proc(
	dst: ^strings.Builder,
	raw: string,
	max_depth: int,
	json_mode: bool,
) {
	if json_mode {
		pos := 0
		for pos < len(raw) {
			end := pos
			for end < len(raw) && raw[end] != '\n' {
				end += 1
			}
			line := raw[pos:end]
			pos = end + 1
			if len(line) == 0 {
				continue
			}
			keep := true
			if qn, ok := _extract_json_str_field(line, `"qualname":"`); ok {
				keep = _qualname_depth(qn) <= max_depth
			}
			if keep {
				strings.write_string(dst, line)
				strings.write_byte(dst, '\n')
			}
		}
		return
	}

	pending_file := ""
	pos := 0
	for pos < len(raw) {
		end := pos
		for end < len(raw) && raw[end] != '\n' {
			end += 1
		}
		line := raw[pos:end]
		pos = end + 1
		if !strings.has_prefix(line, "  ") {
			pending_file = line
			continue
		}
		// Compact format: `  L1-L5 [exported fn] Qual.Name :: sig`
		keep := true
		rb := strings.index(line, "] ")
		if rb >= 0 {
			rest := line[rb + 2:]
			sp := strings.index_byte(rest, ' ')
			qn := rest[:sp] if sp > 0 else rest
			keep = _qualname_depth(qn) <= max_depth
		}
		if keep {
			if len(pending_file) > 0 {
				strings.write_string(dst, pending_file)
				strings.write_byte(dst, '\n')
				pending_file = ""
			}
			strings.write_string(dst, line)
			strings.write_byte(dst, '\n')
		}
	}
}

@(private = "file")
_filter_refs_output :: proc(
	dst: ^strings.Builder,
	raw: string,
	kind_filter: string,
	in_prefix: string,
	json_mode: bool,
) {
	if json_mode {
		pos := 0
		for pos < len(raw) {
			end := pos
			for end < len(raw) && raw[end] != '\n' {
				end += 1
			}
			line := raw[pos:end]
			pos = end + 1
			if len(line) == 0 {
				continue
			}
			if !strings.has_prefix(line, `{"type":"ref",`) {
				strings.write_string(dst, line)
				strings.write_byte(dst, '\n')
				continue
			}
			keep := true
			if len(in_prefix) > 0 {
				if p, ok := _extract_json_str_field(line, `"path":"`); ok {
					keep = _path_matches_prefix(p, in_prefix)
				}
			}
			if keep && len(kind_filter) > 0 {
				if k, ok := _extract_json_str_field(line, `"kind":"`); ok {
					keep = k == kind_filter
				}
			}
			if keep {
				strings.write_string(dst, line)
				strings.write_byte(dst, '\n')
			}
		}
		return
	}

	pending_section := ""
	pos := 0
	for pos < len(raw) {
		end := pos
		for end < len(raw) && raw[end] != '\n' {
			end += 1
		}
		line := raw[pos:end]
		pos = end + 1

		if line == "exact:" || line == "heuristic:" {
			pending_section = line
			continue
		}
		if !strings.has_prefix(line, "  ") {
			pending_section = ""
			strings.write_string(dst, line)
			strings.write_byte(dst, '\n')
			continue
		}

		// Compact format: `  <rel_path>:<line>:<col> [<kind>] in <src_q>`
		body := line[2:]
		keep := true
		if len(in_prefix) > 0 {
			if c_idx := strings.index_byte(body, ':'); c_idx > 0 {
				keep = _path_matches_prefix(body[:c_idx], in_prefix)
			}
		}
		if keep && len(kind_filter) > 0 {
			lb := strings.index(body, " [")
			if lb >= 0 {
				rest := body[lb + 2:]
				rb := strings.index_byte(rest, ']')
				if rb >= 0 {
					keep = rest[:rb] == kind_filter
				}
			}
		}
		if keep {
			if len(pending_section) > 0 {
				strings.write_string(dst, pending_section)
				strings.write_byte(dst, '\n')
				pending_section = ""
			}
			strings.write_string(dst, line)
			strings.write_byte(dst, '\n')
		}
	}
}

// =============================================================================
// Runtime-Only Impact Query (`mimir map impact <file|symbol> --runtime-only`)
// =============================================================================

@(private = "file")
_RT_Resolved_Sym :: struct {
	id:                  i64,
	canonical_symbol_id: i64,
	file_id:             i64,
	rel_path:            string,
	qualname:            string,
	kind:                string,
	start_line:          i64,
}

@(private = "file", require_results)
_run_impact_runtime_only :: proc(
	w: io.Writer,
	opts: mimir_map.Map_Options,
	iopts: mimir_map.Impact_Options,
	no_sync: bool,
	alloc: mem.Allocator,
) -> mimir_map.Map_Error {
	caveats: mimir_map.Caveats
	if !no_sync {
		sres, serr := mimir_map.sync_workspace(opts, alloc)
		if serr != .None {
			return serr
		}
		caveats = sres.caveats
	} else {
		st, serr := mimir_map.status_workspace(opts, alloc)
		if serr != .None {
			return serr
		}
		caveats = st.caveats
	}

	cache_dir := config.DEFAULT_MAP_CACHE_DIR
	if len(opts.cache_dir) > 0 {
		cache_dir = opts.cache_dir
	} else if opts.cfg != nil && len(opts.cfg.map_cfg.cache_dir) > 0 {
		cache_dir = opts.cfg.map_cfg.cache_dir
	}

	db_path, dp_err := os.join_path({opts.project_root, cache_dir, mimir_map.MAP_DB_FILENAME}, alloc)
	if dp_err != .None {
		return .OOM
	}
	defer delete(db_path, alloc)

	db, rc := sqlite.open(db_path, sqlite.Open_Flags{.Read_Only, .No_Follow, .Ex_Res_Code}, alloc)
	if rc != .OK {
		return .DB_Error
	}
	defer _ = sqlite.close(&db)
	_ = sqlite.busy_timeout(&db, 5000)

	max_depth := clamp(iopts.depth if iopts.depth > 0 else 10, 1, 32)
	limit := iopts.limit if iopts.limit > 0 else mimir_map.DEFAULT_IMPACT_LIMIT

	work: arena.Arena
	if aerr := arena.init(&work, {mode = .Growing_VM, reserve_size = 512 * mem.Kilobyte}); aerr != nil {
		return .OOM
	}
	defer arena.destroy(&work)
	walloc := arena.allocator(&work)

	seed_file_id := i64(0)
	seed_label := ""
	seed_kind := "file"

	if len(iopts.target) > 0 {
		fstmt, _, frc := sqlite.prepare(&db, "SELECT id, rel_path FROM files WHERE rel_path = ?;")
		if frc == .OK {
			_ = sqlite.bind_text(&fstmt, 1, iopts.target)
			if sqlite.step(&fstmt) == .ROW {
				seed_file_id = sqlite.column_int64(&fstmt, 0)
				seed_label, _ = arena.alloc_string(&work, sqlite.column_text(&fstmt, 1))
			}
			_ = sqlite.finalize(&fstmt)
		}
	}

	if seed_file_id == 0 {
		sym, cands, sym_err := _rt_resolve_symbol(&db, &work, iopts.target)
		if sym_err == .Ambiguous_Target {
			if iopts.format == .Json {
				for c in cands {
					_, _ = io.write_string(w, `{"type":"disambiguate","target":`)
					_ = io.write_byte(w, '"')
					_, _ = io.write_string(w, c.rel_path)
					_ = io.write_byte(w, '#')
					_, _ = io.write_string(w, c.qualname)
					_, _ = io.write_string(w, `","kind":`)
					_ = _write_json_string(w, c.kind)
					_ = fmt.wprintf(w, `,"line":%d}` + "\n", c.start_line)
				}
			} else {
				_, _ = io.write_string(w, "ambiguous target; specify one of:\n")
				for c in cands {
					_ = fmt.wprintf(w, "  %s#%s (%s L%d)\n", c.rel_path, c.qualname, c.kind, c.start_line)
				}
			}
			return .Ambiguous_Target
		}
		if sym_err != .None {
			return sym_err
		}
		seed_file_id = sym.file_id
		seed_kind = "symbol"
		seed_label, _ = arena.alloc_concat(&work, sym.rel_path, "#", sym.qualname)
	}

	File_Meta :: struct {
		id:       i64,
		rel_path: string,
		is_entry: bool,
		is_test:  bool,
	}
	meta_by_id := make(map[i64]File_Meta, 64, walloc)
	{
		stmt, _, prc := sqlite.prepare(&db, "SELECT id, rel_path, is_entry, is_test FROM files;")
		if prc != .OK {
			return .DB_Error
		}
		defer _ = sqlite.finalize(&stmt)
		for sqlite.step(&stmt) == .ROW {
			fid := sqlite.column_int64(&stmt, 0)
			rp, _ := arena.alloc_string(&work, sqlite.column_text(&stmt, 1))
			meta_by_id[fid] = File_Meta{
				id       = fid,
				rel_path = rp,
				is_entry = sqlite.column_int64(&stmt, 2) != 0,
				is_test  = sqlite.column_int64(&stmt, 3) != 0,
			}
		}
	}

	// Runtime-only reverse adjacency: exclude `is_type_only = 1` and `kind = 'import_type'`!
	rev_adj := make(map[i64][dynamic]i64, 64, walloc)
	{
		stmt, _, prc := sqlite.prepare(
			&db,
			"SELECT DISTINCT src_file_id, dst_file_id FROM edges WHERE dst_file_id IS NOT NULL AND is_type_only = 0 AND kind != 'import_type';",
		)
		if prc != .OK {
			return .DB_Error
		}
		defer _ = sqlite.finalize(&stmt)
		for sqlite.step(&stmt) == .ROW {
			sfid := sqlite.column_int64(&stmt, 0)
			dfid := sqlite.column_int64(&stmt, 1)
			_, list_ptr, ins, _ := map_entry(&rev_adj, dfid)
			if list_ptr != nil {
				if ins {
					list_ptr^ = make([dynamic]i64, 0, 4, walloc)
				}
				_, _ = append(list_ptr, sfid)
			}
		}
	}

	Impact_Item :: struct {
		rel_path: string,
		depth:    int,
		is_entry: bool,
		is_test:  bool,
	}

	visited := make(map[i64]struct{}, 64, walloc)
	visited[seed_file_id] = {}
	Queue_Item :: struct {
		fid:   i64,
		depth: int,
	}
	queue := make([dynamic]Queue_Item, 0, 64, walloc)
	_, _ = append(&queue, Queue_Item{fid = seed_file_id, depth = 0})

	direct := make([dynamic]Impact_Item, 0, 16, walloc)
	transitive := make([dynamic]Impact_Item, 0, 32, walloc)
	entries := make([dynamic]string, 0, 16, walloc)
	tests := make([dynamic]string, 0, 16, walloc)

	if sm, has_sm := meta_by_id[seed_file_id]; has_sm {
		if sm.is_test {
			_, _ = append(&tests, sm.rel_path)
		} else if sm.is_entry {
			_, _ = append(&entries, sm.rel_path)
		}
	}

	head := 0
	for head < len(queue) {
		cur := queue[head]
		head += 1
		if cur.depth >= max_depth {
			continue
		}
		if srcs, ok := rev_adj[cur.fid]; ok {
			for sfid in srcs {
				if sfid in visited {
					continue
				}
				visited[sfid] = {}
				d := cur.depth + 1
				_, _ = append(&queue, Queue_Item{fid = sfid, depth = d})
				if fm, has_fm := meta_by_id[sfid]; has_fm {
					item := Impact_Item{
						rel_path = fm.rel_path,
						depth    = d,
						is_entry = fm.is_entry,
						is_test  = fm.is_test,
					}
					if d == 1 {
						_, _ = append(&direct, item)
					} else {
						_, _ = append(&transitive, item)
					}
					if fm.is_test {
						_, _ = append(&tests, fm.rel_path)
					} else if fm.is_entry {
						_, _ = append(&entries, fm.rel_path)
					}
				}
			}
		}
	}

	slice.sort_by(direct[:], proc(a, b: Impact_Item) -> bool { return a.rel_path < b.rel_path })
	slice.sort_by(transitive[:], proc(a, b: Impact_Item) -> bool {
		if a.depth != b.depth {
			return a.depth < b.depth
		}
		return a.rel_path < b.rel_path
	})
	slice.sort(entries[:])
	slice.sort(tests[:])

	if iopts.format == .Json {
		_, _ = io.write_string(w, `{"type":"impact_target","kind":`)
		_ = _write_json_string(w, seed_kind)
		_, _ = io.write_string(w, `,"target":`)
		_ = _write_json_string(w, seed_label)
		_ = fmt.wprintf(w, `,"direct_count":%d,"transitive_count":%d,"affected_entries":%d,"affected_tests":%d}` + "\n",
			len(direct), len(transitive), len(entries), len(tests))
		shown := 0
		for &it in direct {
			if shown >= limit {
				break
			}
			_, _ = io.write_string(w, `{"type":"direct","path":`)
			_ = _write_json_string(w, it.rel_path)
			_ = fmt.wprintf(w, `,"depth":%d,"is_entry":%s,"is_test":%s}` + "\n",
				it.depth, "true" if it.is_entry else "false", "true" if it.is_test else "false")
			shown += 1
		}
		for &it in transitive {
			if shown >= limit {
				break
			}
			_, _ = io.write_string(w, `{"type":"transitive","path":`)
			_ = _write_json_string(w, it.rel_path)
			_ = fmt.wprintf(w, `,"depth":%d,"is_entry":%s,"is_test":%s}` + "\n",
				it.depth, "true" if it.is_entry else "false", "true" if it.is_test else "false")
			shown += 1
		}
		for ep in entries {
			_, _ = io.write_string(w, `{"type":"affected_entry","path":`)
			_ = _write_json_string(w, ep)
			_, _ = io.write_string(w, "}\n")
		}
		for tp in tests {
			_, _ = io.write_string(w, `{"type":"affected_test","path":`)
			_ = _write_json_string(w, tp)
			_, _ = io.write_string(w, "}\n")
		}
		_ = fmt.wprintf(
			w,
			`{{"type":"caveats","parse_errors":%d,"unresolved_edges":%d,"dynamic_imports":%d,"ambiguous_reexports":%d,"skipped_large":%d,"skipped_binary":%d,"readonly_immutable":%s}}` + "\n",
			caveats.parse_errors, caveats.unresolved_edges, caveats.dynamic_imports,
			caveats.ambiguous_reexports, caveats.skipped_large, caveats.skipped_binary,
			"true" if caveats.readonly_immutable else "false",
		)
	} else {
		_ = fmt.wprintf(w, "impact (%s): %s (direct=%d transitive=%d entries=%d tests=%d)\n",
			seed_kind, seed_label, len(direct), len(transitive), len(entries), len(tests))
		if len(direct) > 0 {
			_, _ = io.write_string(w, "direct:\n")
			for it, i in direct {
				if i >= limit {
					break
				}
				_ = fmt.wprintf(w, "  %s\n", it.rel_path)
			}
		}
		if len(transitive) > 0 {
			_, _ = io.write_string(w, "transitive:\n")
			for it, i in transitive {
				if i >= limit {
					break
				}
				_ = fmt.wprintf(w, "  [d=%d] %s\n", it.depth, it.rel_path)
			}
		}
		if len(entries) > 0 {
			_, _ = io.write_string(w, "affected_entries:\n")
			for ep in entries {
				_ = fmt.wprintf(w, "  %s\n", ep)
			}
		}
		if len(tests) > 0 {
			_, _ = io.write_string(w, "affected_tests:\n")
			for tp in tests {
				_ = fmt.wprintf(w, "  %s\n", tp)
			}
		}
		if caveats.parse_errors > 0 || caveats.unresolved_edges > 0 || caveats.dynamic_imports > 0 ||
		   caveats.ambiguous_reexports > 0 || caveats.skipped_large > 0 || caveats.skipped_binary > 0 ||
		   caveats.readonly_immutable {
			_, _ = io.write_string(w, "caveats:")
			if caveats.parse_errors > 0 {
				_ = fmt.wprintf(w, " parse_errors=%d", caveats.parse_errors)
			}
			if caveats.unresolved_edges > 0 {
				_ = fmt.wprintf(w, " unresolved_edges=%d", caveats.unresolved_edges)
			}
			if caveats.dynamic_imports > 0 {
				_ = fmt.wprintf(w, " dynamic_imports=%d", caveats.dynamic_imports)
			}
			if caveats.ambiguous_reexports > 0 {
				_ = fmt.wprintf(w, " ambiguous_reexports=%d", caveats.ambiguous_reexports)
			}
			if caveats.skipped_large > 0 {
				_ = fmt.wprintf(w, " skipped_large=%d", caveats.skipped_large)
			}
			if caveats.skipped_binary > 0 {
				_ = fmt.wprintf(w, " skipped_binary=%d", caveats.skipped_binary)
			}
			if caveats.readonly_immutable {
				_, _ = io.write_string(w, " readonly_immutable=true")
			}
			_ = io.write_byte(w, '\n')
		}
	}

	return .None
}

@(private = "file", require_results)
_rt_resolve_symbol :: proc(
	db: ^sqlite.DB,
	work: ^arena.Arena,
	raw_target: string,
) -> (
	sym: _RT_Resolved_Sym,
	candidates: []_RT_Resolved_Sym,
	err: mimir_map.Map_Error,
) {
	if len(raw_target) == 0 {
		return {}, nil, .Not_Found
	}
	walloc := arena.allocator(work)

	if hash_idx := strings.index_byte(raw_target, '#'); hash_idx > 0 && hash_idx + 1 < len(raw_target) {
		f_norm := raw_target[:hash_idx]
		q_raw := raw_target[hash_idx + 1:]
		stmt, _, rc := sqlite.prepare(
			db,
			`SELECT s.id, COALESCE(s.canonical_symbol_id, 0), s.file_id, f.rel_path, s.qualname, s.kind, s.start_line
			FROM symbols s JOIN files f ON f.id = s.file_id
			WHERE f.rel_path = ? AND (s.qualname = ? OR s.name = ?)
			ORDER BY (s.qualname = ?) DESC, s.start_line ASC;`,
		)
		if rc != .OK {
			return {}, nil, .DB_Error
		}
		defer _ = sqlite.finalize(&stmt)
		_ = sqlite.bind_text(&stmt, 1, f_norm)
		_ = sqlite.bind_text(&stmt, 2, q_raw)
		_ = sqlite.bind_text(&stmt, 3, q_raw)
		_ = sqlite.bind_text(&stmt, 4, q_raw)
		cands := _rt_read_syms(&stmt, work, walloc)
		if len(cands) == 0 {
			return {}, nil, .Not_Found
		}
		return _rt_follow_canonical(db, work, cands[0]), nil, .None
	}

	if file_part, loc_suffix, is_loc := _split_target_file_loc(raw_target); is_loc {
		// Parse `:line` or `:line:col`
		line_num := i64(0)
		col_num := i64(0)
		body := loc_suffix[1:]
		if c2 := strings.index_byte(body, ':'); c2 > 0 {
			line_num, _ = _parse_pos_int_suffix(body[:c2])
			col_num, _ = _parse_pos_int_suffix(body[c2 + 1:])
		} else {
			line_num, _ = _parse_pos_int_suffix(body)
		}
		stmt, _, rc := sqlite.prepare(
			db,
			`SELECT s.id, COALESCE(s.canonical_symbol_id, 0), s.file_id, f.rel_path, s.qualname, s.kind, s.start_line
			FROM symbols s JOIN files f ON f.id = s.file_id
			WHERE f.rel_path = ? AND s.kind != 'module'
			  AND s.start_line <= ? AND s.end_line >= ?
			  AND (? = 0 OR s.start_line < ? OR s.start_col <= ?)
			ORDER BY (s.end_line - s.start_line) ASC, (s.byte_end - s.byte_start) ASC LIMIT 1;`,
		)
		if rc != .OK {
			return {}, nil, .DB_Error
		}
		defer _ = sqlite.finalize(&stmt)
		_ = sqlite.bind_text(&stmt, 1, file_part)
		_ = sqlite.bind_int64(&stmt, 2, line_num)
		_ = sqlite.bind_int64(&stmt, 3, line_num)
		_ = sqlite.bind_int64(&stmt, 4, col_num)
		_ = sqlite.bind_int64(&stmt, 5, line_num)
		_ = sqlite.bind_int64(&stmt, 6, col_num)
		cands := _rt_read_syms(&stmt, work, walloc)
		if len(cands) == 0 {
			return {}, nil, .Not_Found
		}
		return _rt_follow_canonical(db, work, cands[0]), nil, .None
	}

	stmt, _, rc := sqlite.prepare(
		db,
		`SELECT s.id, COALESCE(s.canonical_symbol_id, 0), s.file_id, f.rel_path, s.qualname, s.kind, s.start_line
		FROM symbols s JOIN files f ON f.id = s.file_id
		WHERE s.kind != 'module' AND s.kind != 'reexport' AND (s.qualname = ? OR s.name = ?)
		ORDER BY (s.qualname = ?) DESC, (s.export_name IS NOT NULL) DESC, f.rel_path ASC, s.start_line ASC LIMIT 16;`,
	)
	if rc != .OK {
		return {}, nil, .DB_Error
	}
	defer _ = sqlite.finalize(&stmt)
	_ = sqlite.bind_text(&stmt, 1, raw_target)
	_ = sqlite.bind_text(&stmt, 2, raw_target)
	_ = sqlite.bind_text(&stmt, 3, raw_target)

	cands := _rt_read_syms(&stmt, work, walloc)
	if len(cands) == 0 {
		return {}, nil, .Not_Found
	}
	if len(cands) == 1 {
		return cands[0], nil, .None
	}
	exact_qual_cnt := 0
	exact_qual_idx := 0
	for c, i in cands {
		if c.qualname == raw_target {
			exact_qual_cnt += 1
			exact_qual_idx = i
		}
	}
	if exact_qual_cnt == 1 {
		return cands[exact_qual_idx], nil, .None
	}
	return {}, cands, .Ambiguous_Target
}

@(private = "file", require_results)
_rt_read_syms :: proc(stmt: ^sqlite.Stmt, work: ^arena.Arena, alloc: mem.Allocator) -> []_RT_Resolved_Sym {
	out := make([dynamic]_RT_Resolved_Sym, 0, 8, alloc)
	for sqlite.step(stmt) == .ROW {
		rp, _ := arena.alloc_string(work, sqlite.column_text(stmt, 3))
		qn, _ := arena.alloc_string(work, sqlite.column_text(stmt, 4))
		k, _ := arena.alloc_string(work, sqlite.column_text(stmt, 5))
		_, _ = append(&out, _RT_Resolved_Sym{
			id                  = sqlite.column_int64(stmt, 0),
			canonical_symbol_id = sqlite.column_int64(stmt, 1),
			file_id             = sqlite.column_int64(stmt, 2),
			rel_path            = rp,
			qualname            = qn,
			kind                = k,
			start_line          = sqlite.column_int64(stmt, 6),
		})
	}
	return out[:]
}

@(private = "file", require_results)
_rt_follow_canonical :: proc(db: ^sqlite.DB, work: ^arena.Arena, sym: _RT_Resolved_Sym) -> _RT_Resolved_Sym {
	if sym.canonical_symbol_id <= 0 {
		return sym
	}
	stmt, _, rc := sqlite.prepare(
		db,
		`SELECT s.id, COALESCE(s.canonical_symbol_id, 0), s.file_id, f.rel_path, s.qualname, s.kind, s.start_line
		FROM symbols s JOIN files f ON f.id = s.file_id WHERE s.id = ?;`,
	)
	if rc != .OK {
		return sym
	}
	defer _ = sqlite.finalize(&stmt)
	_ = sqlite.bind_int64(&stmt, 1, sym.canonical_symbol_id)
	if sqlite.step(&stmt) == .ROW {
		rp, _ := arena.alloc_string(work, sqlite.column_text(&stmt, 3))
		qn, _ := arena.alloc_string(work, sqlite.column_text(&stmt, 4))
		k, _ := arena.alloc_string(work, sqlite.column_text(&stmt, 5))
		return _RT_Resolved_Sym{
			id                  = sqlite.column_int64(&stmt, 0),
			canonical_symbol_id = sqlite.column_int64(&stmt, 1),
			file_id             = sqlite.column_int64(&stmt, 2),
			rel_path            = rp,
			qualname            = qn,
			kind                = k,
			start_line          = sqlite.column_int64(&stmt, 6),
		}
	}
	return sym
}
