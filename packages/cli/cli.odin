#+vet explicit-allocators
package mimir_cli

import "core:io"
import "core:mem"
import "core:os"
import "core:strings"
import "core:unicode/utf8"
import report "../report"

// Semantic version of the Mimir CLI and engine.
MIMIR_VERSION :: report.MIMIR_VERSION

// Deterministic process exit codes for Mimir CLI commands.
Exit_Code :: enum int {
	Ok              = 0,
	Diag_Error      = 1,
	Usage_Or_Config = 2,
	IO_Error        = 3,
}

// Explicit I/O and working-directory context passed to `run` (zero global state).
Run_IO :: struct {
	stdout:         io.Writer,
	stderr:         io.Writer,
	cwd:            string,
	stdin_data:     string,
	has_stdin_data: bool,
}

// Registered top-level CLI commands (add future build commands here).
Command_Id :: enum u8 {
	Check,
	Fmt,
	Lint,
	Verify,
	Map,
	Refactor,
	Test,
	Browser,
	Perf,
	Report,
	Config,
	Validate,
	Init,
	Schema,
	Skill,
	Version,
	Help,
}

// Immutable metadata for a registered CLI command.
Command_Meta :: struct {
	id:      Command_Id,
	name:    string,
	summary: string,
	usage:   string,
	details: string,
}

// Single source of truth for registered CLI commands (read-only, zero mutable globals).
@(rodata)
REGISTERED_COMMANDS := [17]Command_Meta{
	{
		id      = .Check,
		name    = "check",
		summary = "Type-check TypeScript, Svelte, and Astro files",
		usage   = "mimir check [paths...] [--config <path>] [--threads <N>] [--json]",
		details = "flags:\n" +
			"  --config <path>  Explicit path to mimir.toml\n" +
			"  --threads <N>    Worker threads (0..256; 0 = auto)\n" +
			"  --json           Output diagnostics as mimir:diag JSONL\n" +
			"  -h, --help       Show help\n",
	},
	{
		id      = .Fmt,
		name    = "fmt",
		summary = "Format JS/TS/Svelte/Astro/CSS/HTML/JSON/TOML/YAML/XML/MD files",
		usage   = "mimir fmt [paths...] [--check] [--write] [--diff] [--stdin <filename>] [--config <path>] [--threads <N>] [--json]\n       mimir fmt order <diff|sync> [flags]",
		details = "flags:\n" +
			"  --write             Format and overwrite changed files in place (default)\n" +
			"  --check             Check formatting without modifying files (exit 1 if unformatted)\n" +
			"  --diff              Print unified diff for unformatted files (exit 1 if unformatted)\n" +
			"  --stdin <filename>  Read source from stdin using filename for dialect and overrides\n" +
			"  --config <path>     Explicit path to mimir.toml\n" +
			"  --threads <N>       Worker threads (0..256; 0 = auto)\n" +
			"  --json              Output diagnostics as mimir:diag JSONL\n" +
			"  -h, --help          Show help\n" +
			"subcommands:\n" +
			"  order diff [--json] [--config <path>]\n" +
			"                      Show missing standard CSS properties in css_order\n" +
			"  order sync [--dry-run] [--merge] [--reset] [--yes] [--config <path>]\n" +
			"                      Upgrade or semantically merge managed order templates\n",
	},
	{
		id      = .Lint,
		name    = "lint",
		summary = "Lint JS/TS/Svelte/Astro/HTML/CSS/data files (rules, type-aware, typos, unused, arch, plugins)",
		usage   = "mimir lint [paths...] [--fix] [--fix-unsafe] [--only <parts>] [--no-type-aware] [--no-typos] [--no-unused] [--no-arch] [--list-rules] [--config <path>] [--threads <N>] [--json]",
		details = "flags:\n" +
			"  --fix            Apply safe auto-fixes in place\n" +
			"  --fix-unsafe     Apply safe and suggestion auto-fixes in place\n" +
			"  --only <parts>   Run subset of: rules,type-aware,typos,unused,arch,plugins\n" +
			"  --no-type-aware  Disable type-aware ts/* rules\n" +
			"  --no-typos       Disable typos/no-misspelling\n" +
			"  --no-unused      Disable project-wide unused/* (Knip) analysis\n" +
			"  --no-arch        Disable project-wide arch/* cycle and boundary checks\n" +
			"  --list-rules     Print all 113 built-in rules and exit 0\n" +
			"  --config <path>  Explicit path to mimir.toml\n" +
			"  --threads <N>    Worker threads (0..256; 0 = auto)\n" +
			"  --json           Output diagnostics as mimir:diag JSONL\n" +
			"  -h, --help       Show help\n",
	},
	{
		id      = .Verify,
		name    = "verify",
		summary = "Run unified fmt + check + lint pipeline (with optional --fix and --changed blast-radius)",
		usage   = "mimir verify [paths...] [--fix] [--fix-unsafe] [--changed] [--base <ref>] [--no-fmt] [--no-check] [--no-lint] [--config <path>] [--threads <N>] [--json]",
		details = "flags:\n" +
			"  --fix            Apply safe lint auto-fixes, then format, then re-verify\n" +
			"  --fix-unsafe     Apply safe and suggestion lint auto-fixes, then format, then re-verify\n" +
			"  --changed        Scope to git-changed files plus reverse dependents via mimir map\n" +
			"  --base <ref>     Include files changed in <ref>...HEAD (requires --changed)\n" +
			"  --no-fmt         Skip formatting phase\n" +
			"  --no-check       Skip type-checking phase\n" +
			"  --no-lint        Skip linting phase\n" +
			"  --config <path>  Explicit path to mimir.toml\n" +
			"  --threads <N>    Worker threads (0..256; 0 = auto)\n" +
			"  --json           Output deduplicated mimir:diag JSONL + verify_summary JSONL\n" +
			"  -h, --help       Show help\n",
	},
	{
		id      = .Map,
		name    = "map",
		summary = "Query auto-synced codebase symbol, call, and dependency map",
		usage   = "mimir map [path|outline|find|refs|callers|impact|show|hotspots|sql|status|rebuild] [args] [flags]",
		details = "subcommands:\n" +
			"  [path]              Overview: counts, dirs, entries, hubs, top exports (--depth, --limit, --lang)\n" +
			"  outline <file|dir>  File/dir symbol outline (--exported, --locals, --kind, --depth, --limit)\n" +
			"  find <query>        Ranked symbol search (--kind, --exported, --in, --exact, --limit)\n" +
			"  refs <target>       Exact + heuristic refs (--kind, --exact-only, --all, --in, --limit)\n" +
			"  callers <target>    Cycle-safe call graph (--direction in|out, --depth, --include-heuristic, --limit)\n" +
			"  impact <file|sym>   Reverse dependency blast radius (--depth, --runtime-only, --limit)\n" +
			"  show <target>       Exact symbol source + optional context (--with-types, --with-callers, --budget)\n" +
			"  hotspots [path]     Rank complex functions/methods (--sort, --min-cognitive, --lang, --include-tests, --limit)\n" +
			"  sql \"<SELECT ...>\"  Sandboxed read-only SQL/FTS5 query (--format compact|tsv|json, --limit, --timeout-ms)\n" +
			"  status              Non-mutating index health & staleness check\n" +
			"  rebuild             Force atomic full cold rebuild of index\n" +
			"targets: file:line[:col], file#qualname, or bare symbol (run 'mimir map <subcommand> --help')\n" +
			"shared flags:\n" +
			"  --config <path>  Explicit path to mimir.toml\n" +
			"  --threads <N>    Worker threads (0..256; 0 = auto)\n" +
			"  --json           Output strict RFC 8259 JSONL\n" +
			"  --no-sync        Require existing index; exit 1 if missing\n" +
			"  -h, --help       Show help\n",
	},
	{
		id      = .Refactor,
		name    = "refactor",
		summary = "AST-exact, syntax-verified atomic multi-file refactorings",
		usage   = "mimir refactor <move|rename> [args] [flags]",
		details = "subcommands:\n" +
			"  move <src> <dst> [--dry-run] [--no-verify] [--config <path>] [--threads <N>] [--json]\n" +
			"                      Move file and rewrite outgoing & incoming imports atomically\n" +
			"  rename <target> <newName> [--dry-run] [--no-verify] [--config <path>] [--threads <N>] [--json]\n" +
			"                      AST-exact symbol rename across files, barrels, shorthands, and dialects\n" +
			"flags:\n" +
			"  --dry-run           Preview changes and unified diffs without writing to disk\n" +
			"  --no-verify         Skip in-memory pre-write parse/semantic verification\n" +
			"  --config <path>     Explicit path to mimir.toml\n" +
			"  --threads <N>       Worker threads (0..256; 0 = auto)\n" +
			"  --json              Output strict RFC 8259 JSONL\n" +
			"  -h, --help          Show help (also 'mimir refactor <subcommand> --help')\n",
	},
	{
		id      = .Test,
		name    = "test",
		summary = "Run unit tests (--changed, --coverage), E2E scenarios, UI chaos, mutation, and fuzzing",
		usage   = "mimir test [paths...] [--changed] [--base <ref>] [--coverage] [--coverage-provider <p>] [--filter|-t <pat>] [--bail] [--timeout-ms <N>] [--runner <r>] [--config <path>] [--json]\n       mimir test <e2e|chaos|mutate|fuzz> [args] [flags]",
		details = "subcommands:\n" +
			"  e2e [files|dirs...] Run declarative .e2e.toml E2E scenarios via native Chrome-CDP (supports --chaos)\n" +
			"  chaos [url]         Run coverage-guided autonomous UI chaos exploration (or --replay <seed|file>)\n" +
			"  mutate [paths...]   Native AST mutation testing (schemata + warm Vitest workers)\n" +
			"  fuzz [targets...]   Coverage-guided property & fuzz testing (V8 edge feedback + shrinker)\n" +
			"unit test flags (default = all tests):\n" +
			"  --changed                 Scope via git changes + mimir map blast radius (auto-escalates on config edits)\n" +
			"  --base <ref>              Include commits in <ref>...HEAD (requires --changed)\n" +
			"  --coverage                Informative-only coverage + uncovered exports (never fails passing tests)\n" +
			"  --coverage-provider <p>   auto|v8|istanbul|mimir-v8\n" +
			"  --filter, -t <pattern>    Test name filter forwarded to runner\n" +
			"  --bail                    Stop after first test failure\n" +
			"  --timeout-ms <N>          Test execution timeout in ms\n" +
			"  --runner <r>              auto|vitest|node|custom\n" +
			"  --config <path>           Explicit path to mimir.toml\n" +
			"  --json                    Output strict RFC 8259 JSONL\n" +
			"  -h, --help                Show help (also 'mimir test <e2e|chaos|mutate|fuzz> --help')\n",
	},
	{
		id      = .Browser,
		name    = "browser",
		summary = "Control a persistent interactive Chrome-CDP daemon session for AI agents",
		usage   = "mimir browser <start|run|snapshot|screenshot|inspect|audit|status|stop> [args] [flags]",
		details = "subcommands:\n" +
			"  start [--session <name>] [--url <url>] [--browser <path>] [--headed|--headless] [--viewport <v>] [--idle-timeout <s>] [--no-sandbox <m>] [--json]\n" +
			"  run [--session <name>] [--timeout-ms <N>] (--steps <json> | --file <path> | <action> [args...]) [--json]\n" +
			"  snapshot [--session <name>] [--scope <sel>] [-i|--interactive-only] [--diff] [--max-depth <N>] [--max-bytes <N>] [--json]\n" +
			"  screenshot [--session <name>] [--out <path>] [--selector <sel>] [--full-page] [--format png|jpeg] [--quality <1..100>] [--json]\n" +
			"  inspect <selector> [--props <preset|csv>] [--matched] [--vars] [--include-ua] [--session <name>] [--timeout-ms <N>] [--json]\n" +
			"  audit [--selector <sel>] [--checks <csv>] [--session <name>] [--timeout-ms <N>] [--json]\n" +
			"  status [--session <name>] [--json]\n" +
			"  stop [--session <name>] [--json]\n" +
			"flags:\n" +
			"  --config <path>     Explicit path to mimir.toml\n" +
			"  -h, --help          Show help (also 'mimir browser <subcommand> --help')\n",
	},
	{
		id      = .Perf,
		name    = "perf",
		summary = "Profile JS/TS CPU, allocations, leaks, Web Vitals, and SQLite baselines",
		usage   = "mimir perf [run] [targets...] [--save <name>] [--compare <name>] [--fail-on-regression] [--fail-on-leak] [--json]\n       mimir perf e2e [scenario.e2e.toml] [--url <url>] [--runs <N>] [--cpu] [--leak] [--save <name>] [--compare <name>] [--json]\n       mimir perf <list|delete> [name] [--json]",
		details = "subcommands:\n" +
			"  run [targets...]    Profile Node JS/TS targets (file.ts#export or *.bench.ts/*.perf.ts) [default]\n" +
			"  e2e [scenario]      Profile browser Web Vitals, layout/style metrics, JS CPU (--cpu), and DOM/heap leaks (--leak)\n" +
			"  list                List saved SQLite performance baselines\n" +
			"  delete <name>       Delete a saved SQLite performance baseline\n" +
			"shared flags:\n" +
			"  --save <name>          Persist baseline + raw samples in <cache_dir>/perf/perf.v1.sqlite\n" +
			"  --compare <name>       Compare against baseline via tie-corrected Mann-Whitney U\n" +
			"  --threshold <pct>      Min delta % for FASTER/SLOWER verdict (default: 5.0)\n" +
			"  --fail-on-regression   Exit 1 on statistically significant regression (X19206)\n" +
			"  --fail-on-leak         Exit 1 on detected heap/DOM/listener leak suspect (X19205)\n" +
			"  --config <path>        Explicit path to mimir.toml\n" +
			"  --json                 Output strict RFC 8259 JSONL\n" +
			"  -h, --help             Show help (also 'mimir perf <subcommand> --help')\n",
	},
	{
		id      = .Report,
		name    = "report",
		summary = "Create, push, sync, triage, resolve, and verify Mimir bug reports",
		usage   = "mimir report <config|new|list|push|sync|inbox|show|resolve|verify|reopen|delete> [args] [flags]",
		details = "subcommands:\n" +
			"  config [--backend github|local] [--repo <owner/name>] [--local-dir <path>] [--label <name>] [--show] [--json]\n" +
			"  new --title <text> [--cmd <cmd>] [--code <code>] [--repro <cmd>] [--expected <text>] [--observed <text>] [--workaround <text>] [--body-file <path>] [--push] [--allow-secrets] [--config <path>] [--json]\n" +
			"  list [--status all|actionable|draft|open|fixed|verified|reopened] [--limit <N>] [--config <path>] [--json]\n" +
			"  push [id_or_file] [--dry-run] [--allow-secrets] [--config <path>] [--json]\n" +
			"  sync [--config <path>] [--json]\n" +
			"  inbox [--status actionable|open|fixed|reopened|verified|all] [--project <name>] [--limit <N>] [--json]\n" +
			"  show <id> [--config <path>] [--json]\n" +
			"  resolve <id> [--commit <sha>] [--commit-time <utc>] --note <text> [--config <path>] [--json]\n" +
			"  verify <id> [--run-repro] [--timeout-ms <N>] [--keep-local] [--note <text>] [--config <path>] [--json]\n" +
			"  reopen <id> --note <text> [--config <path>] [--json]\n" +
			"  delete <id> [--config <path>] [--json]\n" +
			"flags:\n" +
			"  --json       Output strict RFC 8259 minified JSONL\n" +
			"  -h, --help   Show help (also 'mimir report <subcommand> --help')\n",
	},
	{
		id      = .Config,
		name    = "config",
		summary = "Inspect, diff, and safely sync mimir.toml with canonical template",
		usage   = "mimir config <status|diff|sync> [flags]",
		details = "subcommands:\n" +
			"  status [--config <path>] [--template <path>] [--json]\n" +
			"                      Report template sync status, validity, and diff counts\n" +
			"  diff [--config <path>] [--template <path>] [--json]\n" +
			"                      Show 4-category structural diff against canonical template/schema\n" +
			"  sync [--merge] [--required-only] [--dry-run] [--reset] [--config <path>] [--template <path>] [--json]\n" +
			"                      Upgrade clean templates 1:1, additively --merge missing keys, or --reset\n" +
			"flags:\n" +
			"  -h, --help          Show help (also 'mimir config <subcommand> --help')\n",
	},
	{
		id      = .Validate,
		name    = "validate",
		summary = "Validate mimir.toml against strict schema",
		usage   = "mimir validate [--config <path>] [--json]",
		details = "flags:\n" +
			"  --config <path>  Explicit path to mimir.toml\n" +
			"  --json           Output diagnostics/result as JSONL\n" +
			"  -h, --help       Show help\n",
	},
	{
		id      = .Init,
		name    = "init",
		summary = "Initialize mimir.toml from template and create .mimir/",
		usage   = "mimir init [--force] [--template <path>]",
		details = "template resolution: --template <path> -> ~/.config/mimir/mimir.toml -> embedded default\n" +
			"flags:\n" +
			"  --force            Overwrite existing mimir.toml\n" +
			"  --template <path>  Explicit template mimir.toml path\n" +
			"  -h, --help         Show help\n",
	},
	{
		id      = .Schema,
		name    = "schema",
		summary = "Print strict mimir.toml schema [section]",
		usage   = "mimir schema [section]",
		details = "sections: workspace, check, fmt, lint, lint.complexity, map, test, test.mutate, test.fuzz, test.e2e, test.e2e.chaos, skill, overrides, boundaries (omit for all)\n" +
			"flags:\n" +
			"  -h, --help  Show help\n",
	},
	{
		id      = .Skill,
		name    = "skill",
		summary = "Sync, inspect, or locate embedded Mimir agent skills",
		usage   = "mimir skill [sync|status|path] [--dir <path>] [--no-odin] [--prune] [--config <path>] [--json]",
		details = "subcommands:\n" +
			"  sync             Install or update embedded skills (default)\n" +
			"  status           Inspect installed packs, drift, stale ghosts, and workspace overlap\n" +
			"  path             Print the resolved skills base directory\n" +
			"flags:\n" +
			"  --dir <path>     One-off base skills directory override (skips project-level stale/legacy pruning)\n" +
			"  --no-odin        Skip installing/updating the embedded odin-modern skill for this run\n" +
			"  --prune          Remove Mimir-managed files from stale legacy or disabled packs (sync only)\n" +
			"  --config <path>  Explicit path to mimir.toml\n" +
			"  --json           Output strict RFC 8259 JSON (status only)\n" +
			"  -h, --help       Show help\n",
	},
	{
		id      = .Version,
		name    = "version",
		summary = "Print version, build metadata, and target platform",
		usage   = "mimir version [--json]",
		details = "flags:\n" +
			"  --json      Output version and build metadata as strict RFC 8259 JSONL\n" +
			"  -h, --help  Show help\n",
	},
	{
		id      = .Help,
		name    = "help",
		summary = "Print help for mimir or a command",
		usage   = "mimir help [command]",
		details = "",
	},
}

// Dispatch Mimir CLI arguments against explicit I/O streams and working directory.
// Pure with respect to `io_ctx` (never mutates global state or process cwd).
@(require_results)
run :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator = context.allocator,
) -> Exit_Code {
	if len(args) == 0 {
		_ = write_help(io_ctx.stderr)
		return .Usage_Or_Config
	}

	first := args[0]
	rest := args[1:]

	if first == "-h" || first == "--help" {
		if len(rest) > 0 {
			_write_err_line(io_ctx.stderr, "error: unexpected argument '", rest[0], "' after '", first, "'")
			return .Usage_Or_Config
		}
		if write_help(io_ctx.stdout) != .None {
			return .IO_Error
		}
		return .Ok
	}

	if first == "-V" || first == "--version" {
		if len(rest) > 0 {
			_write_err_line(io_ctx.stderr, "error: unexpected argument '", rest[0], "' after '", first, "'")
			return .Usage_Or_Config
		}
		if write_version(io_ctx.stdout) != .None {
			return .IO_Error
		}
		return .Ok
	}

	if len(first) > 0 && first[0] == '-' {
		_write_err_line(io_ctx.stderr, "error: unknown flag '", first, "'; run 'mimir help'")
		return .Usage_Or_Config
	}

	meta, found := _find_command(first)
	if !found {
		_write_err_line(io_ctx.stderr, "error: unknown command '", first, "'; run 'mimir help'")
		return .Usage_Or_Config
	}

	return _dispatch_command(meta.id, rest, io_ctx, allocator)
}

// Return true for long-running commands whose stdout/stderr should stream live instead of
// buffering in memory until process exit.
@(private = "package", require_results)
_is_streaming_command :: proc "contextless" (args: []string) -> bool {
	if len(args) == 0 {
		return false
	}
	return args[0] == "test" || args[0] == "browser" || args[0] == "perf"
}

// Run the Mimir CLI against OS process stdout/stderr and current working directory.
// Streams live directly to os.stdout / os.stderr for long-running commands ("test", "browser"),
// and buffers once in memory for fast batch commands to minimize syscalls.
@(require_results)
run_process :: proc(
	args: []string,
	allocator: mem.Allocator = context.allocator,
) -> Exit_Code {
	cwd, cwd_err := os.get_working_directory(allocator)
	cwd_owned := cwd_err == nil
	if cwd_err != nil {
		cwd = "."
	}
	defer if cwd_owned {
		delete(cwd, allocator)
	}

	if _is_streaming_command(args) {
		io_ctx := Run_IO{
			stdout = os.to_stream(os.stdout),
			stderr = os.to_stream(os.stderr),
			cwd    = cwd,
		}
		return run(args, io_ctx, allocator)
	}

	out_sb: strings.Builder
	strings.builder_init(&out_sb, allocator)
	defer strings.builder_destroy(&out_sb)

	err_sb: strings.Builder
	strings.builder_init(&err_sb, allocator)
	defer strings.builder_destroy(&err_sb)

	io_ctx := Run_IO{
		stdout = strings.to_writer(&out_sb),
		stderr = strings.to_writer(&err_sb),
		cwd    = cwd,
	}

	code := run(args, io_ctx, allocator)

	out_bytes := transmute([]u8)strings.to_string(out_sb)
	if len(out_bytes) > 0 {
		if !_write_all_file(os.stdout, out_bytes) && code == .Ok {
			code = .IO_Error
		}
	}

	err_bytes := transmute([]u8)strings.to_string(err_sb)
	if len(err_bytes) > 0 {
		_ = _write_all_file(os.stderr, err_bytes)
	}

	return code
}

// --- Package-Internal Command Dispatch & Shared Utilities ---

@(private = "file", require_results)
_find_command :: proc "contextless" (name: string) -> (Command_Meta, bool) {
	for i in 0 ..< len(REGISTERED_COMMANDS) {
		if REGISTERED_COMMANDS[i].name == name {
			return REGISTERED_COMMANDS[i], true
		}
	}
	return {}, false
}

@(private = "file", require_results)
_dispatch_command :: proc(
	id: Command_Id,
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	switch id {
	case .Check:
		return _cmd_check(args, io_ctx, allocator)
	case .Fmt:
		return _cmd_fmt(args, io_ctx, allocator)
	case .Lint:
		return _cmd_lint(args, io_ctx, allocator)
	case .Verify:
		return _cmd_verify(args, io_ctx, allocator)
	case .Map:
		return _cmd_map(args, io_ctx, allocator)
	case .Refactor:
		return _cmd_refactor(args, io_ctx, allocator)
	case .Test:
		return _cmd_test(args, io_ctx, allocator)
	case .Browser:
		return _cmd_browser(args, io_ctx, allocator)
	case .Perf:
		return _cmd_perf(args, io_ctx, allocator)
	case .Report:
		return _cmd_report(args, io_ctx, allocator)
	case .Config:
		return _cmd_config(args, io_ctx, allocator)
	case .Validate:
		return _cmd_validate(args, io_ctx, allocator)
	case .Init:
		return _cmd_init(args, io_ctx, allocator)
	case .Schema:
		return _cmd_schema(args, io_ctx)
	case .Skill:
		return _cmd_skill(args, io_ctx, allocator)
	case .Version:
		return _cmd_version(args, io_ctx)
	case .Help:
		return _cmd_help(args, io_ctx)
	}
	return .Usage_Or_Config
}

@(private = "package", require_results)
_write_all_file :: proc(f: ^os.File, data: []u8) -> bool {
	if f == nil || len(data) == 0 {
		return true
	}
	rem := data
	for len(rem) > 0 {
		n, err := os.write(f, rem)
		if err != nil || n <= 0 {
			return false
		}
		rem = rem[n:]
	}
	return true
}

@(private = "package", require_results)
_write_str :: #force_inline proc(w: io.Writer, s: string) -> io.Error {
	if len(s) == 0 {
		return .None
	}
	_, err := io.write_string(w, s)
	return err
}

@(private = "package")
_write_err_line :: proc(w: io.Writer, parts: ..string) {
	for p in parts {
		if len(p) > 0 {
			_, _ = io.write_string(w, p)
		}
	}
	_, _ = io.write_string(w, "\n")
}

// Parse `--flag <val>` or `--flag=<val>` at `args[idx^]`.
// Returns `(val, matched=true, ok=true)` on success, `("", true, false)` if value is missing/empty,
// or `("", false, false)` if `args[idx^]` does not match `flag_name`.
@(private = "package", require_results)
_parse_flag_value :: proc(
	args: []string,
	idx: ^int,
	flag_name: string,
) -> (
	val: string,
	matched: bool,
	ok: bool,
) {
	arg := args[idx^]
	if arg == flag_name {
		if idx^ + 1 >= len(args) || len(args[idx^ + 1]) == 0 {
			return "", true, false
		}
		idx^ += 1
		return args[idx^], true, true
	}
	if len(arg) > len(flag_name) && strings.has_prefix(arg, flag_name) && arg[len(flag_name)] == '=' {
		v := arg[len(flag_name) + 1:]
		if len(v) == 0 {
			return "", true, false
		}
		return v, true, true
	}
	return "", false, false
}

// Resolve `path` relative to `base_dir` unless `path` is already absolute or `base_dir` is empty.
@(private = "package", require_results)
_resolve_path_from_dir :: proc(
	base_dir: string,
	path: string,
	allocator: mem.Allocator,
) -> (
	resolved: string,
	owned: bool,
	ok: bool,
) {
	if len(path) == 0 {
		return "", false, true
	}
	if len(base_dir) == 0 || os.is_absolute_path(path) {
		return path, false, true
	}
	joined, err := os.join_path({base_dir, path}, allocator)
	if err != .None {
		return "", false, false
	}
	return joined, true, true
}

// Write a strict RFC 8259 JSON-quoted string to `w` (zero heap allocations).
// Validates non-ASCII bytes as UTF-8 and replaces any invalid byte with `\uFFFD`.
@(private = "package", require_results)
_write_json_string :: proc(w: io.Writer, s: string) -> io.Error {
	hex := "0123456789abcdef"
	_write_str(w, `"`) or_return
	start := 0
	i := 0
	n := len(s)
	for i < n {
		b := s[i]
		if b >= 0x20 && b < 0x80 && b != '"' && b != '\\' {
			i += 1
			continue
		}
		if b >= 0x80 {
			r, size := utf8.decode_rune_in_string(s[i:])
			if r == utf8.RUNE_ERROR && size == 1 {
				if i > start {
					_write_str(w, s[start:i]) or_return
				}
				_write_str(w, `\uFFFD`) or_return
				i += 1
				start = i
			} else {
				i += size
			}
			continue
		}
		if i > start {
			_write_str(w, s[start:i]) or_return
		}
		switch b {
		case '"':
			_write_str(w, `\"`) or_return
		case '\\':
			_write_str(w, `\\`) or_return
		case '\b':
			_write_str(w, `\b`) or_return
		case '\f':
			_write_str(w, `\f`) or_return
		case '\n':
			_write_str(w, `\n`) or_return
		case '\r':
			_write_str(w, `\r`) or_return
		case '\t':
			_write_str(w, `\t`) or_return
		case:
			esc := [6]u8{'\\', 'u', '0', '0', hex[(b >> 4) & 0xF], hex[b & 0xF]}
			_write_str(w, string(esc[:])) or_return
		}
		i += 1
		start = i
	}
	if start < n {
		_write_str(w, s[start:]) or_return
	}
	return _write_str(w, `"`)
}
