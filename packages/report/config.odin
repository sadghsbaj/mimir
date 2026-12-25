#+vet explicit-allocators
package mimir_report

import "core:mem"
import "core:os"
import "core:strings"
import "mimir:arena"
import toml "../toml"

// =============================================================================
// Strict Input Validators (Security Hardening)
// =============================================================================

// Validate GitHub "owner/repo": ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$,
// no leading '-', no "..", no NUL, len(owner) in 1..39, len(name) in 1..100.
@(require_results)
validate_github_repo :: proc "contextless" (repo: string) -> bool {
	if len(repo) == 0 || len(repo) > 140 {
		return false
	}
	slash_idx := -1
	for i in 0 ..< len(repo) {
		c := repo[i]
		if c == 0 {
			return false
		}
		if c == '/' {
			if slash_idx >= 0 {
				return false
			}
			slash_idx = i
			continue
		}
		is_valid :=
			(c >= 'A' && c <= 'Z') ||
			(c >= 'a' && c <= 'z') ||
			(c >= '0' && c <= '9') ||
			c == '_' || c == '.' || c == '-'
		if !is_valid {
			return false
		}
		if c == '.' && i + 1 < len(repo) && repo[i + 1] == '.' {
			return false
		}
	}
	if slash_idx <= 0 || slash_idx >= len(repo) - 1 {
		return false
	}
	owner := repo[:slash_idx]
	name := repo[slash_idx + 1:]
	if len(owner) < 1 || len(owner) > 39 {
		return false
	}
	if len(name) < 1 || len(name) > 100 {
		return false
	}
	if owner[0] == '-' || name[0] == '-' {
		return false
	}
	if owner == "." || name == "." {
		return false
	}
	return true
}

// Validate a report title: non-empty after trim, <= 200 bytes, no control chars or newlines.
@(require_results)
validate_title :: proc "contextless" (title: string) -> bool {
	trimmed := _trim_ascii_ws(title)
	if len(trimmed) == 0 || len(trimmed) > 200 {
		return false
	}
	for i in 0 ..< len(title) {
		c := title[i]
		if c < 0x20 || c == 0x7f {
			return false
		}
	}
	return true
}

// Validate a GitHub/report label: non-empty after trim, <= 50 bytes, no leading '-',
// no commas, no NUL/newlines/control chars.
@(require_results)
validate_label :: proc "contextless" (label: string) -> bool {
	trimmed := _trim_ascii_ws(label)
	if len(trimmed) == 0 || len(trimmed) > 50 {
		return false
	}
	if trimmed[0] == '-' {
		return false
	}
	for i in 0 ..< len(label) {
		c := label[i]
		if c < 0x20 || c == 0x7f || c == ',' {
			return false
		}
	}
	return true
}

// Validate a positive issue ID in 1..999_999_999 (rejects flags, NUL, newlines, whitespace).
@(require_results)
validate_issue_id :: proc "contextless" (raw: string) -> (i64, bool) {
	if len(raw) == 0 || len(raw) > 9 {
		return 0, false
	}
	val: i64 = 0
	for i in 0 ..< len(raw) {
		c := raw[i]
		if c < '0' || c > '9' {
			return 0, false
		}
		val = val * 10 + i64(c - '0')
	}
	if val < 1 || val > 999_999_999 {
		return 0, false
	}
	return val, true
}

// Validate a git commit SHA (7..40 hex chars, no flags/control chars).
@(require_results)
validate_commit_sha :: proc "contextless" (sha: string) -> bool {
	if len(sha) < 7 || len(sha) > 40 {
		return false
	}
	for i in 0 ..< len(sha) {
		c := sha[i]
		is_hex := (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')
		if !is_hex {
			return false
		}
	}
	return true
}

// Validate all fields of a User_Config before persisting or executing backend calls.
@(require_results)
validate_user_config :: proc(cfg: ^User_Config, allocator: mem.Allocator) -> Report_Error {
	if cfg == nil {
		return report_err_make(.Usage_Or_Config, "user config is nil", "", allocator)
	}
	if cfg.backend == .Github {
		if !validate_github_repo(cfg.github_repo) {
			return report_err_make(
				.Usage_Or_Config,
				"invalid or missing github_repo for github backend",
				"expected 'owner/repo' (e.g. 'org/mimir') with no leading '-' or '..'",
				allocator,
			)
		}
	} else if len(cfg.github_repo) > 0 && !validate_github_repo(cfg.github_repo) {
		return report_err_make(
			.Usage_Or_Config,
			"invalid github_repo value",
			"expected 'owner/repo' with [A-Za-z0-9_.-] characters",
			allocator,
		)
	}
	if len(cfg.label) > 0 && !validate_label(cfg.label) {
		return report_err_make(
			.Usage_Or_Config,
			"invalid report label",
			"label must be 1..50 printable chars, no leading '-', no commas or control chars",
			allocator,
		)
	}
	if _has_ctrl_or_nul(cfg.local_dir) {
		return report_err_make(
			.Usage_Or_Config,
			"invalid local_dir path containing control characters",
			"",
			allocator,
		)
	}
	return {}
}

// =============================================================================
// Global Config & Default Local Dir Resolution
// =============================================================================

// Resolve global user config path:
// 1. MIMIR_REPORT_CONFIG env var
// 2. $XDG_CONFIG_HOME/mimir/report.toml
// 3. $HOME/.config/mimir/report.toml
@(require_results)
resolve_user_config_path :: proc(allocator: mem.Allocator) -> (string, Report_Error) {
	if override, found := os.lookup_env("MIMIR_REPORT_CONFIG", allocator); found {
		trimmed := strings.trim_space(override)
		if len(trimmed) > 0 {
			if _has_ctrl_or_nul(trimmed) {
				delete(override, allocator)
				return "", report_err_make(
					.Usage_Or_Config,
					"MIMIR_REPORT_CONFIG contains invalid control characters",
					"",
					allocator,
				)
			}
			out := _clone_str_or_empty(trimmed, allocator)
			delete(override, allocator)
			return out, {}
		}
		delete(override, allocator)
	}

	if xdg, found := os.lookup_env("XDG_CONFIG_HOME", allocator); found {
		trimmed := strings.trim_space(xdg)
		if len(trimmed) > 0 {
			joined, jerr := os.join_path({trimmed, "mimir", "report.toml"}, allocator)
			delete(xdg, allocator)
			if jerr != .None {
				return "", report_err_make(.IO_Error, "failed to join XDG_CONFIG_HOME path", "", allocator)
			}
			return joined, {}
		}
		delete(xdg, allocator)
	}

	if home, found := os.lookup_env("HOME", allocator); found {
		trimmed := strings.trim_space(home)
		if len(trimmed) > 0 {
			joined, jerr := os.join_path({trimmed, ".config", "mimir", "report.toml"}, allocator)
			delete(home, allocator)
			if jerr != .None {
				return "", report_err_make(.IO_Error, "failed to join HOME config path", "", allocator)
			}
			return joined, {}
		}
		delete(home, allocator)
	}

	return "", report_err_make(
		.Usage_Or_Config,
		"cannot resolve report config path: HOME, XDG_CONFIG_HOME, and MIMIR_REPORT_CONFIG are all unset",
		"set HOME or MIMIR_REPORT_CONFIG",
		allocator,
	)
}

// Resolve default local store directory:
// 1. $XDG_DATA_HOME/mimir/reports
// 2. $HOME/.local/share/mimir/reports
@(require_results)
resolve_default_local_dir :: proc(allocator: mem.Allocator) -> (string, Report_Error) {
	if xdg, found := os.lookup_env("XDG_DATA_HOME", allocator); found {
		trimmed := strings.trim_space(xdg)
		if len(trimmed) > 0 {
			joined, jerr := os.join_path({trimmed, "mimir", "reports"}, allocator)
			delete(xdg, allocator)
			if jerr != .None {
				return "", report_err_make(.IO_Error, "failed to join XDG_DATA_HOME path", "", allocator)
			}
			return joined, {}
		}
		delete(xdg, allocator)
	}

	if home, found := os.lookup_env("HOME", allocator); found {
		trimmed := strings.trim_space(home)
		if len(trimmed) > 0 {
			joined, jerr := os.join_path({trimmed, ".local", "share", "mimir", "reports"}, allocator)
			delete(home, allocator)
			if jerr != .None {
				return "", report_err_make(.IO_Error, "failed to join HOME data path", "", allocator)
			}
			return joined, {}
		}
		delete(home, allocator)
	}

	return "", report_err_make(
		.Usage_Or_Config,
		"cannot resolve default local reports directory: HOME and XDG_DATA_HOME are unset",
		"set HOME, XDG_DATA_HOME, or local_dir in report.toml",
		allocator,
	)
}

// =============================================================================
// Load & Save User Config
// =============================================================================

// Load global user report config from disk. Missing file is NOT an error:
// succeeds with exists=false, backend=.Local, label=DEFAULT_LABEL.
@(require_results)
load_user_config :: proc(allocator: mem.Allocator) -> (User_Config, Report_Error) {
	cfg_path, path_err := resolve_user_config_path(allocator)
	if !report_err_ok(path_err) {
		return {}, path_err
	}

	cfg := User_Config{
		backend     = .Local,
		label       = _clone_str_or_empty(DEFAULT_LABEL, allocator),
		config_path = cfg_path,
		exists      = false,
		allocator   = allocator,
	}

	raw_bytes, read_err := read_regular_file_bounded(cfg_path, MAX_CONFIG_FILE_BYTES, allocator)
	if read_err.kind == .Not_Found {
		report_error_destroy(&read_err)
		resolved, dir_err := _resolve_effective_local_dir("", allocator)
		if !report_err_ok(dir_err) {
			user_config_destroy(&cfg)
			return {}, dir_err
		}
		cfg.resolved_local_dir = resolved
		return cfg, {}
	}
	if !report_err_ok(read_err) {
		user_config_destroy(&cfg)
		return {}, read_err
	}
	defer delete(raw_bytes, allocator)

	cfg.exists = true

	parse_arena: arena.Arena
	if arena.init(&parse_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 256 * mem.Kilobyte,
		commit_size  = 16 * mem.Kilobyte,
	}) != nil {
		user_config_destroy(&cfg)
		return {}, report_err_make(.IO_Error, "failed to initialize TOML parse arena", "", allocator)
	}
	defer arena.destroy(&parse_arena)

	parsed := toml.parse_string(&parse_arena, string(raw_bytes))
	if parsed.has_errors || parsed.doc == nil || parsed.doc.root == nil {
		user_config_destroy(&cfg)
		return {}, report_err_make(
			.Usage_Or_Config,
			"invalid TOML syntax in report config",
			"fix syntax or regenerate with 'mimir report config'",
			allocator,
		)
	}

	root := parsed.doc.root
	for entry in root.entries {
		switch entry.key {
		case "backend":
			if entry.value.kind != .String {
				user_config_destroy(&cfg)
				return {}, report_err_make(.Usage_Or_Config, "report.toml: 'backend' must be a string", "", allocator)
			}
			bk, ok := parse_backend_kind(entry.value.str_val)
			if !ok {
				user_config_destroy(&cfg)
				return {}, report_err_make(
					.Usage_Or_Config,
					"report.toml: unknown backend value",
					"expected 'local' or 'github'",
					allocator,
				)
			}
			cfg.backend = bk
		case "github_repo":
			if entry.value.kind != .String {
				user_config_destroy(&cfg)
				return {}, report_err_make(.Usage_Or_Config, "report.toml: 'github_repo' must be a string", "", allocator)
			}
			_replace_str(&cfg.github_repo, entry.value.str_val, allocator)
		case "label":
			if entry.value.kind != .String {
				user_config_destroy(&cfg)
				return {}, report_err_make(.Usage_Or_Config, "report.toml: 'label' must be a string", "", allocator)
			}
			if len(entry.value.str_val) > 0 {
				_replace_str(&cfg.label, entry.value.str_val, allocator)
			}
		case "local_dir":
			if entry.value.kind != .String {
				user_config_destroy(&cfg)
				return {}, report_err_make(.Usage_Or_Config, "report.toml: 'local_dir' must be a string", "", allocator)
			}
			_replace_str(&cfg.local_dir, entry.value.str_val, allocator)
		case:
			user_config_destroy(&cfg)
			return {}, report_err_makef(
				.Usage_Or_Config,
				"allowed keys: backend, github_repo, label, local_dir",
				allocator,
				"report.toml: unknown key '%s'",
				entry.key,
			)
		}
	}

	if val_err := validate_user_config(&cfg, allocator); !report_err_ok(val_err) {
		user_config_destroy(&cfg)
		return {}, val_err
	}

	resolved, dir_err := _resolve_effective_local_dir(cfg.local_dir, allocator)
	if !report_err_ok(dir_err) {
		// Only require local_dir resolution when backend is local or local_dir is set.
		if cfg.backend == .Local || len(cfg.local_dir) > 0 {
			user_config_destroy(&cfg)
			return {}, dir_err
		}
		report_error_destroy(&dir_err)
	} else {
		cfg.resolved_local_dir = resolved
	}

	return cfg, {}
}

// Validate and atomically save global user config (symlink-safe, 0600 permissions).
@(require_results)
save_user_config :: proc(cfg: ^User_Config, allocator: mem.Allocator) -> Report_Error {
	if val_err := validate_user_config(cfg, allocator); !report_err_ok(val_err) {
		return val_err
	}

	target_path := cfg.config_path
	owns_target := false
	if len(target_path) == 0 {
		resolved, err := resolve_user_config_path(allocator)
		if !report_err_ok(err) {
			return err
		}
		target_path = resolved
		owns_target = true
	}
	defer if owns_target {
		delete(target_path, allocator)
	}

	parent_dir := os.dir(target_path)
	if len(parent_dir) > 0 {
		if mk_err := _ensure_dir_all(parent_dir, os.perm_number(0o700), allocator); !report_err_ok(mk_err) {
			return mk_err
		}
	}

	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	defer strings.builder_destroy(&sb)

	strings.write_string(&sb, "backend = ")
	write_toml_escaped_string(&sb, backend_kind_name(cfg.backend))
	strings.write_byte(&sb, '\n')

	if len(cfg.github_repo) > 0 {
		strings.write_string(&sb, "github_repo = ")
		write_toml_escaped_string(&sb, cfg.github_repo)
		strings.write_byte(&sb, '\n')
	}

	eff_label := cfg.label if len(cfg.label) > 0 else DEFAULT_LABEL
	strings.write_string(&sb, "label = ")
	write_toml_escaped_string(&sb, eff_label)
	strings.write_byte(&sb, '\n')

	if len(cfg.local_dir) > 0 {
		strings.write_string(&sb, "local_dir = ")
		write_toml_escaped_string(&sb, cfg.local_dir)
		strings.write_byte(&sb, '\n')
	}

	content := strings.to_string(sb)
	return atomic_write_file_no_symlink(
		target_path,
		transmute([]u8)content,
		os.perm_number(0o600),
		allocator,
	)
}

// =============================================================================
// Internal Helpers
// =============================================================================

@(private = "file", require_results)
_resolve_effective_local_dir :: proc(
	configured: string,
	allocator: mem.Allocator,
) -> (
	string,
	Report_Error,
) {
	trimmed := strings.trim_space(configured)
	if len(trimmed) == 0 {
		return resolve_default_local_dir(allocator)
	}
	if strings.has_prefix(trimmed, "~/") {
		if home, found := os.lookup_env("HOME", allocator); found {
			defer delete(home, allocator)
			if len(home) > 0 {
				joined, jerr := os.join_path({home, trimmed[2:]}, allocator)
				if jerr != .None {
					return "", report_err_make(.IO_Error, "failed to expand ~/ in local_dir", "", allocator)
				}
				return joined, {}
			}
		}
	}
	abs_dir, aerr := os.get_absolute_path(trimmed, allocator)
	if aerr == nil && len(abs_dir) > 0 {
		return abs_dir, {}
	}
	cleaned, cerr := os.clean_path(trimmed, allocator)
	if cerr != nil {
		return _clone_str_or_empty(trimmed, allocator), {}
	}
	return cleaned, {}
}

@(private = "package", require_results)
_trim_ascii_ws :: proc "contextless" (s: string) -> string {
	start := 0
	for start < len(s) && (s[start] == ' ' || s[start] == '\t' || s[start] == '\r' || s[start] == '\n') {
		start += 1
	}
	end := len(s)
	for end > start && (s[end - 1] == ' ' || s[end - 1] == '\t' || s[end - 1] == '\r' || s[end - 1] == '\n') {
		end -= 1
	}
	return s[start:end]
}

@(private = "package", require_results)
_has_ctrl_or_nul :: proc "contextless" (s: string) -> bool {
	for i in 0 ..< len(s) {
		if s[i] < 0x20 || s[i] == 0x7f {
			return true
		}
	}
	return false
}
