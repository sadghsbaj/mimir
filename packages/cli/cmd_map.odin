#+vet explicit-allocators
package mimir_cli

import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "mimir:diag"
import mimir_map "mimir_map:."
import config "../config"
import workspace "../workspace"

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
	Show,
	Hotspots,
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
_MAP_SHOW_BUDGET_MAX :: 1_000_000

@(private = "file")
_MAX_SYMLINK_HOPS :: 40

@(private = "file")
@(rodata)
_MAP_SUBCMD_HELP := [_Map_Subcmd]string{
	.Overview = "usage: mimir map [path] [--depth <N>] [--limit <N>] [--lang <lang>] [--config <path>] [--threads <N>] [--json] [--no-sync]\n" +
		"Show codebase overview: file/symbol/edge/ref counts, dirs, entry points, hubs, and top exports.\n" +
		"flags:\n" +
		"  --depth <N>      Max directory depth in dirs list (1..64)\n" +
		"  --limit <N>      Max rows per section (1..10000; default 20)\n" +
		"  --lang <lang>    Filter overview by language (js, ts, tsx, d.ts, svelte, astro, css, ...)\n" +
		"  --config <path>  Explicit path to mimir.toml\n" +
		"  --threads <N>    Worker threads (0..256; 0 = auto)\n" +
		"  --json           Output strict RFC 8259 JSONL\n" +
		"  --no-sync        Query existing index without syncing; exit 1 if missing\n" +
		"  -h, --help       Show help\n",
	.Outline = "usage: mimir map outline <file|dir> [--exported] [--locals] [--kind <kind>] [--depth <N>] [--limit <N>] [--config <path>] [--threads <N>] [--json] [--no-sync]\n" +
		"List symbols, signatures, line ranges, and doc summaries for a file or directory.\n" +
		"flags:\n" +
		"  --exported       Only show exported symbols\n" +
		"  --locals         Include non-callable block-local variables (non-rebuilding)\n" +
		"  --kind <kind>    Filter by symbol kind (fn, class, method, iface, type, const, prop, ...)\n" +
		"  --depth <N>      Max symbol parent nesting depth (1..64)\n" +
		"  --limit <N>      Max symbols returned (1..10000; default 500)\n" +
		"  --config <path>  Explicit path to mimir.toml\n" +
		"  --threads <N>    Worker threads (0..256; 0 = auto)\n" +
		"  --json           Output strict RFC 8259 JSONL\n" +
		"  --no-sync        Query existing index without syncing; exit 1 if missing\n" +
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
		"  --no-sync        Query existing index without syncing; exit 1 if missing\n" +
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
		"  --no-sync        Query existing index without syncing; exit 1 if missing\n" +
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
		"  --no-sync            Query existing index without syncing; exit 1 if missing\n" +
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
		"  --no-sync        Query existing index without syncing; exit 1 if missing\n" +
		"  -h, --help       Show help\n",
	.Show = "usage: mimir map show <target> [--with-types] [--with-callers] [--budget <tokens>] [--config <path>] [--threads <N>] [--json] [--no-sync]\n" +
		"Show exact source block for <target> (`file:line[:col]`, `file#qualname`, or bare `symbol`) with optional context.\n" +
		"flags:\n" +
		"  --with-types       Include referenced type/interface/enum/class definitions and direct callee signatures\n" +
		"  --with-callers     Include compact list of direct exact callers\n" +
		"  --budget <tokens>  Approximate token budget (1..1000000; omit for unlimited)\n" +
		"  --config <path>    Explicit path to mimir.toml\n" +
		"  --threads <N>      Worker threads (0..256; 0 = auto)\n" +
		"  --json             Output strict RFC 8259 JSONL\n" +
		"  --no-sync          Query existing index without syncing; exit 1 if missing\n" +
		"  -h, --help         Show help\n",
	.Hotspots = "usage: mimir map hotspots [path] [--sort risk|cognitive|cyclomatic|nesting|lines] [--min-cognitive <N>] [--lang <lang>] [--include-tests] [--limit <N>] [--config <path>] [--threads <N>] [--json] [--no-sync]\n" +
		"Rank complex functions and methods by risk (cognitive * (1 + exact_refs)) or individual complexity metrics.\n" +
		"flags:\n" +
		"  --sort <key>         Sort order: risk (default), cognitive, cyclomatic, nesting, lines\n" +
		"  --min-cognitive <N>  Minimum cognitive complexity (default: 1 for risk/cognitive, 0 otherwise)\n" +
		"  --lang <lang>        Filter by language (js, ts, tsx, svelte, astro, ...)\n" +
		"  --include-tests      Include test files (excluded by default)\n" +
		"  --limit <N>          Max hotspots returned (1..10000; default 20)\n" +
		"  --config <path>      Explicit path to mimir.toml\n" +
		"  --threads <N>        Worker threads (0..256; 0 = auto)\n" +
		"  --json               Output strict RFC 8259 JSONL\n" +
		"  --no-sync            Query existing index without syncing; exit 1 if missing\n" +
		"  -h, --help           Show help\n",
	.Sql = "usage: mimir map sql \"<SELECT ...>\" [--format compact|tsv|json] [--limit <N>] [--timeout-ms <N>] [--config <path>] [--threads <N>] [--json] [--no-sync]\n" +
		"Run a single sandboxed read-only SQL/FTS5 query against the map index.\n" +
		"flags:\n" +
		"  --format <fmt>     Output format: compact (default), tsv, or json\n" +
		"  --limit <N>        Max rows returned (1..10000; default 200)\n" +
		"  --timeout-ms <N>   Query execution deadline in milliseconds (1..60000; default 3000)\n" +
		"  --config <path>    Explicit path to mimir.toml\n" +
		"  --threads <N>      Worker threads (0..256; 0 = auto)\n" +
		"  --json             Alias for --format json\n" +
		"  --no-sync          Query existing index without syncing; exit 1 if missing\n" +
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
	with_types:           bool,
	with_callers:         bool,
	budget:               int,
	has_budget:           bool,
	sql_format:           mimir_map.Output_Format,
	has_sql_format:       bool,
	timeout_ms:           i32,
	has_timeout_ms:       bool,
	hotspots_sort:        mimir_map.Hotspots_Sort,
	min_cognitive:        int,
	has_min_cognitive:    bool,
	include_tests:        bool,
}

// Handle `mimir map [subcommand] [args] [flags]`.
@(private = "package", require_results)
_cmd_map :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	// Reject NUL bytes in any CLI argument upfront (Red-Team B5).
	for arg in args {
		if _str_has_nul(arg) {
			_write_err_line(io_ctx.stderr, "error: argument must not contain NUL bytes")
			return .Usage_Or_Config
		}
	}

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
		case "show":
			subcmd = .Show
			sub_args = args[1:]
		case "hotspots":
			subcmd = .Hotspots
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

	// 2. Build Map_Options from loaded config + CLI overrides (native `no_sync`; never rebuild on `outline --locals`!).
	map_opts := mimir_map.Map_Options{
		project_root = cfg.project_root,
		cfg          = &cfg,
		threads      = parsed.threads_override if parsed.has_threads_override else cfg.workspace.threads,
		no_sync      = parsed.no_sync,
	}

	// 3. Canonicalize and validate path/target arguments relative to canonical `cfg.project_root` (symlink-safe!).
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
			_write_err_line(io_ctx.stderr, "error: failed to resolve path '", parsed.in_path, "'")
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
	case .Overview, .Outline, .Hotspots:
		if parsed.has_positional {
			rel, escaped, ok := _normalize_path_within_root(parsed.positional, start_dir, cfg.project_root, allocator)
			if !ok {
				_write_err_line(io_ctx.stderr, "error: failed to resolve path '", parsed.positional, "'")
				return .IO_Error
			}
			if escaped {
				_write_err_line(io_ctx.stderr, "error: path '", parsed.positional, "' escapes project root")
				return .Usage_Or_Config
			}
			norm_pos = rel
			norm_pos_owned = len(rel) > 0
		}
	case .Refs, .Callers, .Show:
		if parsed.has_positional {
			nt, owned, t_status, ok := _normalize_target_within_root(parsed.positional, start_dir, cfg.project_root, false, allocator)
			if !ok {
				_write_err_line(io_ctx.stderr, "error: failed to resolve target '", parsed.positional, "'")
				return .IO_Error
			}
			if t_status == .Escaped {
				_write_err_line(io_ctx.stderr, "error: target path '", parsed.positional, "' escapes project root")
				return .Usage_Or_Config
			}
			if t_status == .Invalid_Root_File {
				_write_err_line(io_ctx.stderr, "error: invalid target '", parsed.positional, "': file part must refer to a file, not the project root")
				return .Usage_Or_Config
			}
			norm_pos = nt
			norm_pos_owned = owned
		}
	case .Impact:
		if parsed.has_positional {
			nt, owned, t_status, ok := _normalize_target_within_root(parsed.positional, start_dir, cfg.project_root, true, allocator)
			if !ok {
				_write_err_line(io_ctx.stderr, "error: failed to resolve target '", parsed.positional, "'")
				return .IO_Error
			}
			if t_status == .Escaped {
				_write_err_line(io_ctx.stderr, "error: target path '", parsed.positional, "' escapes project root")
				return .Usage_Or_Config
			}
			if t_status == .Invalid_Root_File {
				_write_err_line(io_ctx.stderr, "error: invalid target '", parsed.positional, "': file part must refer to a file, not the project root")
				return .Usage_Or_Config
			}
			norm_pos = nt
			norm_pos_owned = owned
		}
	case .Find, .Sql, .Status, .Rebuild:
		norm_pos = parsed.positional
	}

	// 4. Execute subcommand into memory buffer so errors/disambiguation route cleanly to stderr.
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
			lang   = parsed.lang,
			depth  = parsed.depth,
			limit  = parsed.limit,
			format = out_fmt,
		}, allocator)
	case .Outline:
		map_err = mimir_map.run_outline(buf_w, map_opts, mimir_map.Outline_Options{
			target         = norm_pos,
			kind           = parsed.kind,
			exported_only  = parsed.exported_only,
			include_locals = parsed.locals,
			depth          = parsed.depth,
			limit          = parsed.limit,
			format         = out_fmt,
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
		include_heur := !parsed.exact_only
		if parsed.all_refs {
			include_heur = true
		}
		map_err = mimir_map.run_refs(buf_w, map_opts, mimir_map.Refs_Options{
			target            = norm_pos,
			kind              = parsed.kind,
			in_path           = norm_in,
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
		map_err = mimir_map.run_impact(buf_w, map_opts, mimir_map.Impact_Options{
			target       = norm_pos,
			runtime_only = parsed.runtime_only,
			depth        = parsed.depth,
			limit        = parsed.limit,
			format       = out_fmt,
		}, allocator)
	case .Show:
		map_err = mimir_map.run_show(buf_w, map_opts, mimir_map.Show_Options{
			target       = norm_pos,
			with_types   = parsed.with_types,
			with_callers = parsed.with_callers,
			budget       = parsed.budget,
			format       = out_fmt,
		}, allocator)
	case .Hotspots:
		map_err = mimir_map.run_hotspots(buf_w, map_opts, mimir_map.Hotspots_Options{
			path              = norm_pos,
			lang              = parsed.lang,
			sort              = parsed.hotspots_sort,
			min_cognitive     = parsed.min_cognitive,
			has_min_cognitive = parsed.has_min_cognitive,
			include_tests     = parsed.include_tests,
			limit             = parsed.limit,
			format            = out_fmt,
		}, allocator)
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

	if _write_str(io_ctx.stdout, raw_out) != .None {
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
	label := _map_subcmd_label(subcmd)
	end_of_flags := false

	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if !end_of_flags {
			if arg == "--" {
				end_of_flags = true
				continue
			}
			if arg == "-h" || arg == "--help" {
				if i + 1 < len(args) {
					_write_err_line(io_ctx.stderr, "error: unexpected argument '", args[i + 1], "' after '", arg, "'")
					return {}, false, .Usage_Or_Config
				}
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
			if subcmd != .Status && subcmd != .Rebuild && subcmd != .Show {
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
						_write_err_line(io_ctx.stderr, "error: '--lang' requires a valid language name")
						return {}, false, .Usage_Or_Config
					}
					if !_is_valid_map_lang(val) {
						_write_err_line(
							io_ctx.stderr,
							"error: invalid '--lang' value '",
							val,
							"' (valid: js, mjs, cjs, jsx, ts, mts, cts, tsx, d.ts, svelte, astro, css, html, json, jsonc, yaml, xml, md, toml)",
						)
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
						_write_err_line(io_ctx.stderr, "error: '--kind' requires a valid symbol kind")
						return {}, false, .Usage_Or_Config
					}
					if !_is_valid_symbol_kind(val) {
						_write_err_line(
							io_ctx.stderr,
							"error: invalid '--kind' value '",
							val,
							"' (valid: fn, class, ctor, method, get, set, prop, var, const, type, iface, enum, enummem, ns, component, snippet, cssvar, keyframe, layer, selector, heading, element_id, key, section, reexport, export_alias, module)",
						)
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
						_write_err_line(io_ctx.stderr, "error: '--kind' requires a valid symbol kind")
						return {}, false, .Usage_Or_Config
					}
					if !_is_valid_symbol_kind(val) {
						_write_err_line(
							io_ctx.stderr,
							"error: invalid '--kind' value '",
							val,
							"' (valid: fn, class, ctor, method, get, set, prop, var, const, type, iface, enum, enummem, ns, component, snippet, cssvar, keyframe, layer, selector, heading, element_id, key, section, reexport, export_alias, module)",
						)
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
						_write_err_line(io_ctx.stderr, "error: '--kind' requires a valid reference kind")
						return {}, false, .Usage_Or_Config
					}
					if !_is_valid_ref_kind(val) {
						_write_err_line(
							io_ctx.stderr,
							"error: invalid '--kind' value '",
							val,
							"' (valid: call, read, write, type, value_as_type, extends, implements, new, jsx_tag, component_tag, export_ref, css_var_ref)",
						)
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
			case .Show:
				if arg == "--with-types" {
					out.with_types = true
					continue
				}
				if arg == "--with-callers" {
					out.with_callers = true
					continue
				}
				if val, matched, ok := _parse_flag_value(args, &i, "--budget"); matched {
					if !ok {
						_write_err_line(io_ctx.stderr, "error: '--budget' requires an integer in 1..1000000")
						return {}, false, .Usage_Or_Config
					}
					n, p_ok := _parse_pos_int_suffix(val)
					if !p_ok || n < 1 || n > _MAP_SHOW_BUDGET_MAX {
						_write_err_line(io_ctx.stderr, "error: invalid '--budget' value '", val, "' (expected integer 1..1000000)")
						return {}, false, .Usage_Or_Config
					}
					out.budget = int(n)
					out.has_budget = true
					continue
				}
			case .Hotspots:
				if arg == "--include-tests" {
					out.include_tests = true
					continue
				}
				if val, matched, ok := _parse_flag_value(args, &i, "--sort"); matched {
					if !ok {
						_write_err_line(io_ctx.stderr, "error: '--sort' requires risk, cognitive, cyclomatic, nesting, or lines")
						return {}, false, .Usage_Or_Config
					}
					switch val {
					case "risk":
						out.hotspots_sort = .Risk
					case "cognitive":
						out.hotspots_sort = .Cognitive
					case "cyclomatic":
						out.hotspots_sort = .Cyclomatic
					case "nesting":
						out.hotspots_sort = .Nesting
					case "lines":
						out.hotspots_sort = .Lines
					case:
						_write_err_line(io_ctx.stderr, "error: invalid '--sort' value '", val, "' (expected risk, cognitive, cyclomatic, nesting, or lines)")
						return {}, false, .Usage_Or_Config
					}
					continue
				}
				if val, matched, ok := _parse_flag_value(args, &i, "--min-cognitive"); matched {
					if !ok {
						_write_err_line(io_ctx.stderr, "error: '--min-cognitive' requires an integer >= 0")
						return {}, false, .Usage_Or_Config
					}
					n, p_ok := strconv.parse_int(val, 10)
					if !p_ok || n < 0 || n > 1_000_000 {
						_write_err_line(io_ctx.stderr, "error: invalid '--min-cognitive' value '", val, "' (expected integer 0..1000000)")
						return {}, false, .Usage_Or_Config
					}
					out.min_cognitive = n
					out.has_min_cognitive = true
					continue
				}
				if val, matched, ok := _parse_flag_value(args, &i, "--lang"); matched {
					if !ok {
						_write_err_line(io_ctx.stderr, "error: '--lang' requires a valid language name")
						return {}, false, .Usage_Or_Config
					}
					if !_is_valid_map_lang(val) {
						_write_err_line(
							io_ctx.stderr,
							"error: invalid '--lang' value '",
							val,
							"' (valid: js, mjs, cjs, jsx, ts, mts, cts, tsx, d.ts, svelte, astro, css, html, json, jsonc, yaml, xml, md, toml)",
						)
						return {}, false, .Usage_Or_Config
					}
					out.lang = val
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
				_write_err_line(io_ctx.stderr, "error: unknown flag '", arg, "' for '", label, "'; run 'mimir ", label, " --help'")
				return {}, false, .Usage_Or_Config
			}
		}

		// Positional argument validation.
		if subcmd == .Status || subcmd == .Rebuild {
			_write_err_line(io_ctx.stderr, "error: unexpected argument '", arg, "' for '", label, "'")
			return {}, false, .Usage_Or_Config
		}
		if out.has_positional {
			_write_err_line(io_ctx.stderr, "error: unexpected extra argument '", arg, "' for '", label, "'")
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
	case .Show:
		if !out.has_positional || len(out.positional) == 0 {
			_write_err_line(io_ctx.stderr, "error: 'map show' requires <target>; run 'mimir map show --help'")
			return {}, false, .Usage_Or_Config
		}
	case .Sql:
		if !out.has_positional || len(out.positional) == 0 {
			_write_err_line(io_ctx.stderr, "error: 'map sql' requires \"<SELECT ...>\"; run 'mimir map sql --help'")
			return {}, false, .Usage_Or_Config
		}
	case .Overview, .Hotspots, .Status, .Rebuild:
	}

	return out, false, .Ok
}

@(private = "file", require_results)
_map_subcmd_label :: proc "contextless" (s: _Map_Subcmd) -> string {
	switch s {
	case .Overview:
		return "map"
	case .Outline:
		return "map outline"
	case .Find:
		return "map find"
	case .Refs:
		return "map refs"
	case .Callers:
		return "map callers"
	case .Impact:
		return "map impact"
	case .Show:
		return "map show"
	case .Hotspots:
		return "map hotspots"
	case .Sql:
		return "map sql"
	case .Status:
		return "map status"
	case .Rebuild:
		return "map rebuild"
	}
	return "map"
}

@(private = "file", require_results)
_is_valid_symbol_kind :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	for k in mimir_map.Symbol_Kind {
		if mimir_map.symbol_kind_name(k) == s {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_is_valid_ref_kind :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	for k in mimir_map.Ref_Kind {
		if mimir_map.ref_kind_name(k) == s {
			return true
		}
	}
	return false
}

@(private = "file", require_results)
_is_valid_map_lang :: proc "contextless" (s: string) -> bool {
	if len(s) == 0 {
		return false
	}
	for k in workspace.File_Kind {
		if k == .Unknown {
			continue
		}
		if workspace.file_kind_name(k) == s {
			return true
		}
	}
	return false
}

@(private = "package", require_results)
_str_has_nul :: proc "contextless" (s: string) -> bool {
	for i in 0 ..< len(s) {
		if s[i] == 0 {
			return true
		}
	}
	return false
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
	case .Index_Missing:
		_write_err_line(io_ctx.stderr, "error: map index not found; run 'mimir map' without '--no-sync' to build it")
		return .Diag_Error
	case .Schema_Invalid:
		_write_err_line(io_ctx.stderr, "error: map index schema is invalid or incompatible; run 'mimir map rebuild'")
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
	case .IO_Error:
		_write_err_line(io_ctx.stderr, "error: failed to read source file")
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
// Symlink-Safe Path & Target Normalization Relative to Canonical `project_root`
// =============================================================================

@(private = "file")
_Target_Norm_Status :: enum u8 {
	Ok = 0,
	Escaped,
	Invalid_Root_File,
}

@(private = "file", require_results)
_split_path_segments :: proc(s: string, out: ^[dynamic]string) -> bool {
	pos := 0
	for pos < len(s) {
		for pos < len(s) && (s[pos] == '/' || s[pos] == '\\') {
			pos += 1
		}
		if pos >= len(s) {
			break
		}
		start := pos
		for pos < len(s) && s[pos] != '/' && s[pos] != '\\' {
			pos += 1
		}
		if _, err := append(out, s[start:pos]); err != .None {
			return false
		}
	}
	return true
}

@(private = "file", require_results)
_join_canon_path :: proc(drive: string, has_leading_slash: bool, segs: []string, alloc: mem.Allocator) -> (string, bool) {
	b: strings.Builder
	strings.builder_init(&b, alloc)
	if len(drive) > 0 {
		strings.write_string(&b, drive)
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

// Resolves all symlinks along an absolute path (including dangling symlinks and nonexistent leaves
// beneath symlinked ancestors) using pure `core:os` APIs. Protects against symlink loops.
@(private = "file", require_results)
_canonicalize_abs_path :: proc(raw_abs: string, alloc: mem.Allocator) -> (string, bool) {
	if len(raw_abs) == 0 {
		return "", true
	}

	drive := ""
	rest := raw_abs
	if len(raw_abs) >= 2 && raw_abs[1] == ':' {
		drive = raw_abs[:2]
		rest = raw_abs[2:]
	}
	has_leading_slash := len(rest) > 0 && (rest[0] == '/' || rest[0] == '\\')

	resolved_segs, rs_err := make([dynamic]string, 0, 16, alloc)
	if rs_err != .None {
		return "", false
	}
	defer delete(resolved_segs)

	pending, p_err := make([dynamic]string, 0, 16, alloc)
	if p_err != .None {
		return "", false
	}
	defer delete(pending)

	// Keep allocated symlink target strings alive until canonicalization completes.
	owned_bufs, ob_err := make([dynamic]string, 0, 4, alloc)
	if ob_err != .None {
		return "", false
	}
	defer {
		for s in owned_bufs {
			delete(s, alloc)
		}
		delete(owned_bufs)
	}

	if !_split_path_segments(rest, &pending) {
		return "", false
	}

	hops := 0
	for len(pending) > 0 {
		seg := pending[0]
		ordered_remove(&pending, 0)

		if len(seg) == 0 || seg == "." {
			continue
		}
		if seg == ".." {
			if len(resolved_segs) > 0 {
				pop(&resolved_segs)
			}
			continue
		}

		if _, a_err := append(&resolved_segs, seg); a_err != .None {
			return "", false
		}
		cand, j_ok := _join_canon_path(drive, has_leading_slash, resolved_segs[:], alloc)
		if !j_ok {
			return "", false
		}

		fi, st_err := os.stat_do_not_follow_links(cand, alloc)
		if st_err == nil {
			is_sym := fi.type == .Symlink
			os.file_info_delete(fi, alloc)
			if is_sym {
				hops += 1
				if hops > _MAX_SYMLINK_HOPS {
					delete(cand, alloc)
					return "", false
				}
				link_target, rl_err := os.read_link(cand, alloc)
				delete(cand, alloc)
				if rl_err != nil {
					return "", false
				}
				if _, o_err := append(&owned_bufs, link_target); o_err != .None {
					delete(link_target, alloc)
					return "", false
				}

				// Pop symlink segment itself before expanding its target.
				pop(&resolved_segs)

				link_rest := link_target
				if os.is_absolute_path(link_target) {
					clear(&resolved_segs)
					if len(link_target) >= 2 && link_target[1] == ':' {
						drive = link_target[:2]
						link_rest = link_target[2:]
					}
					has_leading_slash = len(link_rest) > 0 && (link_rest[0] == '/' || link_rest[0] == '\\')
				}

				// Prepend symlink target segments ahead of remaining `pending` segments.
				link_segs, ls_err := make([dynamic]string, 0, 8, alloc)
				if ls_err != .None {
					return "", false
				}
				defer delete(link_segs)
				if !_split_path_segments(link_rest, &link_segs) {
					return "", false
				}
				for idx := len(link_segs) - 1; idx >= 0; idx -= 1 {
					if !inject_at(&pending, 0, link_segs[idx]) {
						return "", false
					}
				}
				continue
			}
		}
		delete(cand, alloc)
	}

	return _join_canon_path(drive, has_leading_slash, resolved_segs[:], alloc)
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
_rel_from_canon_root :: proc(canon_cand: string, canon_root: string, alloc: mem.Allocator) -> (rel: string, inside: bool, ok: bool) {
	if canon_cand == canon_root {
		return "", true, true
	}
	if len(canon_cand) > len(canon_root) && strings.has_prefix(canon_cand, canon_root) {
		if canon_root == "/" {
			cloned, cerr := strings.clone(canon_cand[1:], alloc)
			if cerr != .None {
				return "", false, false
			}
			return cloned, true, true
		}
		if canon_cand[len(canon_root)] == '/' {
			cloned, cerr := strings.clone(canon_cand[len(canon_root) + 1:], alloc)
			if cerr != .None {
				return "", false, false
			}
			return cloned, true, true
		}
	}
	return "", false, true
}

@(private = "file", require_results)
_path_exists_or_symlink :: proc(p: string, alloc: mem.Allocator) -> bool {
	if fi, err := os.stat_do_not_follow_links(p, alloc); err == nil {
		os.file_info_delete(fi, alloc)
		return true
	}
	return os.exists(p)
}

@(private = "package", require_results)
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
	canon_root, cr_ok := _canonicalize_abs_path(abs_root_raw, alloc)
	if !cr_ok {
		return "", false, false
	}
	defer delete(canon_root, alloc)

	abs_cwd_raw, c_err := os.get_absolute_path(cwd, alloc)
	if c_err != nil {
		return "", false, false
	}
	defer delete(abs_cwd_raw, alloc)
	canon_cwd, cc_ok := _canonicalize_abs_path(abs_cwd_raw, alloc)
	if !cc_ok {
		return "", false, false
	}
	defer delete(canon_cwd, alloc)

	if os.is_absolute_path(raw_path) {
		canon_cand, ca_ok := _canonicalize_abs_path(raw_path, alloc)
		if !ca_ok {
			return "", false, false
		}
		defer delete(canon_cand, alloc)
		out_rel, inside, r_ok := _rel_from_canon_root(canon_cand, canon_root, alloc)
		if !r_ok {
			return "", false, false
		}
		if !inside {
			return "", true, true
		}
		return out_rel, false, true
	}

	// Try resolving relative to canonical `cwd` first (handles symlinked `cwd` AND symlinks inside `cwd`).
	cwd_joined, cj_err := os.join_path({canon_cwd, raw_path}, alloc)
	if cj_err != .None {
		return "", false, false
	}
	defer delete(cwd_joined, alloc)

	cwd_exists := _path_exists_or_symlink(cwd_joined, alloc)
	canon_cwd_cand, ccc_ok := _canonicalize_abs_path(cwd_joined, alloc)
	if !ccc_ok {
		return "", false, false
	}
	defer delete(canon_cwd_cand, alloc)

	if cwd_exists {
		out_rel, inside, r_ok := _rel_from_canon_root(canon_cwd_cand, canon_root, alloc)
		if !r_ok {
			return "", false, false
		}
		if !inside {
			return "", true, true
		}
		return out_rel, false, true
	}

	// If `cwd` is nested inside `project_root` and the user passed a project-root-relative path
	// (not starting with `.` or `..`), allow matching against `canon_root` if it exists there!
	if canon_cwd != canon_root && !_starts_with_dot_rel(raw_path) {
		root_joined, rj_err := os.join_path({canon_root, raw_path}, alloc)
		if rj_err == .None {
			defer delete(root_joined, alloc)
			if _path_exists_or_symlink(root_joined, alloc) {
				canon_root_cand, crc_ok := _canonicalize_abs_path(root_joined, alloc)
				if !crc_ok {
					return "", false, false
				}
				defer delete(canon_root_cand, alloc)
				out_rel, inside, r_ok := _rel_from_canon_root(canon_root_cand, canon_root, alloc)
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

	// Fall back to canonicalized `cwd`-relative resolution (catches `../../outside` & dangling symlinks!).
	out_rel, inside, r_ok := _rel_from_canon_root(canon_cwd_cand, canon_root, alloc)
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

// Returns true iff `file_part` before `#` looks like a JS private field receiver (e.g. `Counter.` in `Counter.#secret`)
// rather than a relative/absolute path (`"."`, `".."`, `"./"`, `"a/."`).
@(private = "file", require_results)
_is_js_private_field_prefix :: proc "contextless" (file_part: string) -> bool {
	n := len(file_part)
	if n < 2 || file_part[n - 1] != '.' {
		return false
	}
	// `".."`, `"a/."`, `"a/.."`, `"a\\."` are paths, not JS class qualifiers.
	prev := file_part[n - 2]
	if prev == '.' || prev == '/' || prev == '\\' {
		return false
	}
	return true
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
	status: _Target_Norm_Status,
	ok: bool,
) {
	// Form 1: `file#qualname` (guard against JS private fields like `Counter.#secret`!).
	if hash_idx := strings.index_byte(raw_target, '#'); hash_idx > 0 && hash_idx + 1 < len(raw_target) {
		file_part := raw_target[:hash_idx]
		if !_is_js_private_field_prefix(file_part) {
			qual_part := raw_target[hash_idx:]
			rel, esc, r_ok := _normalize_path_within_root(file_part, cwd, project_root, alloc)
			if !r_ok {
				return "", false, .Ok, false
			}
			if esc {
				return "", false, .Escaped, true
			}
			if len(rel) == 0 {
				return "", false, .Invalid_Root_File, true
			}
			defer delete(rel, alloc)
			joined, j_err := strings.concatenate({rel, qual_part}, alloc)
			if j_err != .None {
				return "", false, .Ok, false
			}
			return joined, true, .Ok, true
		}
	}

	// Form 2: `file:line` or `file:line:col`
	if file_part, loc_suffix, is_loc := _split_target_file_loc(raw_target); is_loc {
		rel, esc, r_ok := _normalize_path_within_root(file_part, cwd, project_root, alloc)
		if !r_ok {
			return "", false, .Ok, false
		}
		if esc {
			return "", false, .Escaped, true
		}
		if len(rel) == 0 {
			return "", false, .Invalid_Root_File, true
		}
		defer delete(rel, alloc)
		joined, j_err := strings.concatenate({rel, loc_suffix}, alloc)
		if j_err != .None {
			return "", false, .Ok, false
		}
		return joined, true, .Ok, true
	}

	// Form 3: Bare file path (for `impact`) or bare symbol name.
	if allow_bare_file {
		looks_like_path := os.is_absolute_path(raw_target) ||
			_starts_with_dot_rel(raw_target) ||
			strings.contains_any(raw_target, "/\\")
		if looks_like_path {
			rel, esc, r_ok := _normalize_path_within_root(raw_target, cwd, project_root, alloc)
			if !r_ok {
				return "", false, .Ok, false
			}
			if esc {
				return "", false, .Escaped, true
			}
			return rel, len(rel) > 0, .Ok, true
		}
		// Check if a bare filename (or symlink!) exists in `cwd` (e.g. `mimir map impact math.ts` from `cwd=src`).
		cwd_file, cf_err := os.join_path({cwd, raw_target}, alloc)
		if cf_err == .None {
			exists_here := _path_exists_or_symlink(cwd_file, alloc)
			delete(cwd_file, alloc)
			if exists_here {
				rel, esc, r_ok := _normalize_path_within_root(raw_target, cwd, project_root, alloc)
				if !r_ok {
					return "", false, .Ok, false
				}
				if esc {
					return "", false, .Escaped, true
				}
				return rel, len(rel) > 0, .Ok, true
			}
		}
	}

	return raw_target, false, .Ok, true
}
