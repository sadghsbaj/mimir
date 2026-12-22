#+vet explicit-allocators
package mimir_config

import "core:crypto/hash"
import "core:mem"
import "core:os"
import "core:strings"
import "mimir:arena"
import "mimir:diag"
import sp "mimir:span"

// Line-1 header prefix for self-verifying Mimir-managed templates (e.g., .mimir/fmt/*.toml).
MANAGED_TEMPLATE_HASH_PREFIX :: "# mimir-template-sha256: "

@(private = "file")
_DEFAULT_MIMIR_CONFIG_TEMPLATE :: #load("../../templates/mimir.toml", string)

@(private = "file")
_DEFAULT_CSS_ORDER_TEMPLATE :: #load("../../templates/fmt/css-order.toml", string)

@(private = "file")
_DEFAULT_IMPORT_ORDER_TEMPLATE :: #load("../../templates/fmt/import-order.toml", string)

// Return the compile-time embedded canonical mimir.toml template (`templates/mimir.toml`).
@(require_results)
default_mimir_config_template :: proc "contextless" () -> string {
	return _DEFAULT_MIMIR_CONFIG_TEMPLATE
}

// Return the compile-time embedded canonical CSS property order template (`templates/fmt/css-order.toml`).
@(require_results)
default_css_order_template :: proc "contextless" () -> string {
	return _DEFAULT_CSS_ORDER_TEMPLATE
}

// Return the compile-time embedded canonical JS/TS import order template (`templates/fmt/import-order.toml`).
@(require_results)
default_import_order_template :: proc "contextless" () -> string {
	return _DEFAULT_IMPORT_ORDER_TEMPLATE
}

// Load a central template from `$XDG_CONFIG_HOME/mimir/<rel_subpath>` (or `$HOME/.config/mimir/<rel_subpath>`),
// falling back cleanly to `embedded_fallback` (`owned == false`) if missing, unreadable, directory, or oversized.
// Caller must `delete(content, allocator)` when `owned == true`.
@(require_results)
load_central_template :: proc(
	rel_subpath: string,
	embedded_fallback: string,
	allocator: mem.Allocator = context.allocator,
) -> (
	content: string,
	owned: bool,
) {
	if len(rel_subpath) == 0 {
		return embedded_fallback, false
	}

	central_path := ""
	has_path := false

	if xdg, xdg_found := os.lookup_env("XDG_CONFIG_HOME", allocator); xdg_found {
		defer delete(xdg, allocator)
		if len(xdg) > 0 {
			if joined, err := os.join_path({xdg, "mimir", rel_subpath}, allocator); err == .None {
				central_path = joined
				has_path = true
			}
		}
	}

	if !has_path {
		if home, home_found := os.lookup_env("HOME", allocator); home_found {
			defer delete(home, allocator)
			if len(home) > 0 {
				if joined, err := os.join_path({home, ".config", "mimir", rel_subpath}, allocator); err == .None {
					central_path = joined
					has_path = true
				}
			}
		}
	}

	if !has_path {
		return embedded_fallback, false
	}
	defer delete(central_path, allocator)

	fi, stat_err := os.stat(central_path, allocator)
	if stat_err != nil {
		return embedded_fallback, false
	}
	defer os.file_info_delete(fi, allocator)

	if fi.type == .Directory || fi.size > MAX_CONFIG_FILE_BYTES {
		return embedded_fallback, false
	}

	raw, read_err := os.read_entire_file(central_path, allocator)
	if read_err != nil {
		return embedded_fallback, false
	}
	return string(raw), true
}

// Outcome of resolving a canonical mimir.toml template via resolve_mimir_config_template.
Template_Load_Status :: enum u8 {
	Ok        = 0,
	Not_Found = 1,
	Too_Large = 2,
	IO_Error  = 3,
}

// Resolved canonical mimir.toml template content along with its true source path/label.
// Caller must destroy via resolved_template_destroy.
Resolved_Template :: struct {
	content:       string,
	source_label:  string, // explicit path, central ~/.config/mimir/mimir.toml path, or "<embedded:templates/mimir.toml>"
	content_owned: bool,
	label_owned:   bool,
	status:        Template_Load_Status,
	err_detail:    string,
	allocator:     mem.Allocator,
}

// Release all memory owned by rt and zero rt.
resolved_template_destroy :: proc(rt: ^Resolved_Template) {
	if rt == nil {
		return
	}
	if rt.allocator.procedure != nil {
		if rt.content_owned && len(rt.content) > 0 {
			delete(rt.content, rt.allocator)
		}
		if rt.label_owned && len(rt.source_label) > 0 {
			delete(rt.source_label, rt.allocator)
		}
	}
	rt^ = {}
}

// Resolve canonical mimir.toml template content and its real source label:
//   - If explicit_template_path != "", read that exact file (failing if missing/dir/oversized/unreadable).
//   - Otherwise check $XDG_CONFIG_HOME/mimir/mimir.toml or $HOME/.config/mimir/mimir.toml, returning
//     its actual path as source_label if readable and within size limits.
//   - Otherwise fall back cleanly to the compile-time embedded templates/mimir.toml.
// Caller must destroy returned Resolved_Template via resolved_template_destroy.
@(require_results)
resolve_mimir_config_template :: proc(
	explicit_template_path: string = "",
	allocator: mem.Allocator = context.allocator,
) -> Resolved_Template {
	rt := Resolved_Template{allocator = allocator}

	if len(explicit_template_path) == 0 {
		if central_path, has_central := default_template_path(allocator); has_central {
			fi, stat_err := os.stat(central_path, allocator)
			if stat_err == nil {
				ftype := fi.type
				fsize := fi.size
				os.file_info_delete(fi, allocator)
				if ftype != .Directory && fsize <= MAX_CONFIG_FILE_BYTES {
					if raw, read_err := os.read_entire_file(central_path, allocator); read_err == nil {
						rt.content = string(raw)
						rt.content_owned = true
						rt.source_label = central_path
						rt.label_owned = true
						rt.status = .Ok
						return rt
					}
				}
			}
			delete(central_path, allocator)
		}
		rt.content = default_mimir_config_template()
		rt.source_label = "<embedded:templates/mimir.toml>"
		rt.status = .Ok
		return rt
	}

	rt.source_label = explicit_template_path

	fi, stat_err := os.stat(explicit_template_path, allocator)
	if stat_err != nil {
		if stat_err == .Not_Exist {
			rt.status = .Not_Found
			rt.err_detail = "template file not found"
			return rt
		}
		rt.status = .IO_Error
		rt.err_detail = os.error_string(stat_err)
		return rt
	}
	defer os.file_info_delete(fi, allocator)

	if fi.type == .Directory {
		rt.status = .IO_Error
		rt.err_detail = "template path points to a directory"
		return rt
	}
	if fi.size > MAX_CONFIG_FILE_BYTES {
		rt.status = .Too_Large
		rt.err_detail = "template mimir.toml exceeds 1 MiB size limit"
		return rt
	}

	raw, read_err := os.read_entire_file(explicit_template_path, allocator)
	if read_err != nil {
		if read_err == .Not_Exist {
			rt.status = .Not_Found
			rt.err_detail = "template file not found"
			return rt
		}
		rt.status = .IO_Error
		rt.err_detail = os.error_string(read_err)
		return rt
	}
	rt.content = string(raw)
	rt.content_owned = true
	rt.status = .Ok
	return rt
}

// Sync status of a project-local Mimir-managed template compared against the latest repo template.
Managed_Template_Status :: enum u8 {
	Up_To_Date       = 0,
	Clean_Outdated   = 1,
	Modified_By_User = 2,
	Unmanaged        = 3,
}

// Return canonical snake_case name for Managed_Template_Status.
@(require_results)
managed_template_status_name :: proc "contextless" (s: Managed_Template_Status) -> string {
	switch s {
	case .Up_To_Date:
		return "up_to_date"
	case .Clean_Outdated:
		return "clean_outdated"
	case .Modified_By_User:
		return "modified_by_user"
	case .Unmanaged:
		return "unmanaged"
	}
	return "unmanaged"
}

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

// Initialize a Mimir project in target_dir from raw template bytes (already loaded or embedded),
// validating strictly, writing stamped `<target_dir>/mimir.toml`, and creating `<target_dir>/.mimir`
// (with NO .gitignore inside). Caller must destroy returned Init_Result via init_result_destroy.
@(require_results)
init_project_from_bytes :: proc(
	target_dir: string,
	template_label: string,
	raw: []u8,
	force: bool = false,
	allocator: mem.Allocator = context.allocator,
) -> Init_Result {
	res: Init_Result
	res.allocator = allocator

	dir := target_dir if len(target_dir) > 0 else "."

	if len(template_label) > 0 {
		if cloned_tpl, err := strings.clone(template_label, allocator); err == .None {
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

	if len(raw) > MAX_CONFIG_FILE_BYTES {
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

	// 1. Strictly validate template bytes before touching target_dir.
	tpl_cfg, load_status := parse_and_validate_bytes(template_label, raw, allocator)
	res.template_cfg = tpl_cfg
	if load_status != .Ok || !res.template_cfg.valid {
		res.status = .Template_Invalid
		return res
	}

	// 2. Refuse to overwrite an existing mimir.toml unless force == true.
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

	// 3. Stamp template with managed SHA-256 header (idempotent) and write to <target_dir>/mimir.toml.
	stamped, stamp_err := stamp_managed_template(string(raw), allocator)
	if stamp_err != .None {
		diag.bag_push(&res.template_cfg.diags, diag.Diagnostic{
			span      = sp.SPAN_EMPTY,
			source_id = CONFIG_SOURCE_ID,
			code      = diag.DIAG_X_ENGINE_OOM,
			severity  = .Error,
			flags     = {.Fatal},
			tag       = "config.oom",
			expected  = "stamped mimir.toml",
			found     = "out of memory",
			hint      = "failed to allocate stamped mimir.toml buffer",
		})
		res.status = .IO_Error
		return res
	}
	defer delete(stamped, allocator)

	if write_err := os.write_entire_file(res.config_path, stamped); write_err != nil {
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

	// 4. Create version-controlled <target_dir>/.mimir directory (with NO .gitignore inside).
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

@(private = "package", require_results)
_init_project_resolved_with_central :: proc(
	target_dir: string,
	explicit_template_path: string,
	central_path: string,
	force: bool,
	allocator: mem.Allocator,
) -> Init_Result {
	if len(explicit_template_path) > 0 {
		return init_project(target_dir, explicit_template_path, force, allocator)
	}
	if len(central_path) > 0 && os.exists(central_path) {
		return init_project(target_dir, central_path, force, allocator)
	}
	emb := default_mimir_config_template()
	return init_project_from_bytes(
		target_dir,
		"<embedded:templates/mimir.toml>",
		transmute([]u8)emb,
		force,
		allocator,
	)
}

// Initialize a Mimir project in target_dir using 3-tier template resolution:
//   1. explicit_template_path != "" -> read & validate that exact file (fail-fast if missing/invalid).
//   2. $XDG_CONFIG_HOME/mimir/mimir.toml or $HOME/.config/mimir/mimir.toml if present on disk (fail-fast if invalid).
//   3. Compile-time embedded default templates/mimir.toml fallback (standalone zero-setup mode).
@(require_results)
init_project_resolved :: proc(
	target_dir: string,
	explicit_template_path: string = "",
	force: bool = false,
	allocator: mem.Allocator = context.allocator,
) -> Init_Result {
	if len(explicit_template_path) > 0 {
		return init_project(target_dir, explicit_template_path, force, allocator)
	}
	central_path, has_central := default_template_path(allocator)
	defer if has_central {
		delete(central_path, allocator)
	}
	return _init_project_resolved_with_central(target_dir, "", central_path if has_central else "", force, allocator)
}

// Initialize a Mimir project in target_dir by validating template_path and writing it stamped
// with `# mimir-template-sha256: <hex>` to <target_dir>/mimir.toml, then creating <target_dir>/.mimir
// (with NO .gitignore inside). Caller must destroy the returned Init_Result via init_result_destroy.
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

	init_result_destroy(&res)
	return init_project_from_bytes(dir, template_path, raw, force, allocator)
}

// --- Self-Verifying Managed Template SHA-256 Helpers ---

// Compute lowercase 64-char SHA-256 hex of body with CRLF ("\r\n") normalized to LF ("\n").
// Streaming and zero-allocation; writes into out_hex and returns string(out_hex[:]).
@(require_results)
compute_template_body_sha256 :: proc(body: string, out_hex: ^[64]u8) -> string {
	if out_hex == nil {
		return ""
	}

	ctx: hash.Context
	hash.init(&ctx, .SHA256)

	bytes := transmute([]u8)body
	n := len(bytes)
	seg_start := 0
	for i := 0; i < n; i += 1 {
		if bytes[i] == '\r' && i + 1 < n && bytes[i + 1] == '\n' {
			if i > seg_start {
				hash.update(&ctx, bytes[seg_start:i])
			}
			// Skip '\r'; the next segment starts at '\n' (i + 1).
			seg_start = i + 1
		}
	}
	if seg_start < n {
		hash.update(&ctx, bytes[seg_start:])
	}

	digest: [32]u8 = ---
	hash.final(&ctx, digest[:])

	hex_lower := "0123456789abcdef"
	for b, idx in digest {
		out_hex[idx * 2] = hex_lower[b >> 4]
		out_hex[idx * 2 + 1] = hex_lower[b & 0x0F]
	}
	return string(out_hex[:])
}

// Parse and strip a valid line-1 managed template SHA-256 header:
//   "# mimir-template-sha256: <64 lowercase hex digits>\n" (or "\r\n").
// Returns ("", content, false) if absent or malformed.
@(require_results)
strip_managed_template_header :: proc "contextless" (
	content: string,
) -> (
	recorded_hex: string,
	body: string,
	has_header: bool,
) {
	PREFIX_LEN :: len(MANAGED_TEMPLATE_HASH_PREFIX)
	HEX_LEN :: 64
	HEADER_END :: PREFIX_LEN + HEX_LEN

	if len(content) < HEADER_END + 1 {
		return "", content, false
	}
	if content[:PREFIX_LEN] != MANAGED_TEMPLATE_HASH_PREFIX {
		return "", content, false
	}

	for i in PREFIX_LEN ..< HEADER_END {
		c := content[i]
		if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) {
			return "", content, false
		}
	}

	if content[HEADER_END] == '\n' {
		return content[PREFIX_LEN:HEADER_END], content[HEADER_END + 1:], true
	}
	if content[HEADER_END] == '\r' && HEADER_END + 1 < len(content) && content[HEADER_END + 1] == '\n' {
		return content[PREFIX_LEN:HEADER_END], content[HEADER_END + 2:], true
	}

	return "", content, false
}

// Stamp body with "# mimir-template-sha256: <64-hex>\n<body>".
// Idempotent: if body already starts with a valid managed header, strips it first.
// Caller owns returned string on allocator when err == .None.
@(require_results)
stamp_managed_template :: proc(
	body: string,
	allocator := context.allocator,
) -> (
	string,
	mem.Allocator_Error,
) {
	_, clean_body, _ := strip_managed_template_header(body)

	hex_buf: [64]u8 = ---
	hex := compute_template_body_sha256(clean_body, &hex_buf)

	PREFIX_LEN :: len(MANAGED_TEMPLATE_HASH_PREFIX)
	total_len := PREFIX_LEN + 64 + 1 + len(clean_body)
	out, alloc_err := make([]u8, total_len, allocator)
	if alloc_err != .None {
		return "", alloc_err
	}

	copy(out[:PREFIX_LEN], MANAGED_TEMPLATE_HASH_PREFIX)
	copy(out[PREFIX_LEN:PREFIX_LEN + 64], hex)
	out[PREFIX_LEN + 64] = '\n'
	copy(out[PREFIX_LEN + 65:], clean_body)
	return string(out), .None
}

// Inspect a project-local managed template against the latest canonical template body.
// Accepts either raw or already-stamped latest_template_body; zero heap allocations.
@(require_results)
inspect_managed_template :: proc(
	project_content: string,
	latest_template_body: string,
) -> Managed_Template_Status {
	_, latest_body, _ := strip_managed_template_header(latest_template_body)

	latest_hex_buf: [64]u8 = ---
	latest_hex := compute_template_body_sha256(latest_body, &latest_hex_buf)

	recorded_hex, proj_body, has_header := strip_managed_template_header(project_content)

	actual_hex_buf: [64]u8 = ---
	actual_hex := compute_template_body_sha256(proj_body, &actual_hex_buf)

	if actual_hex == latest_hex {
		return .Up_To_Date
	}
	if !has_header {
		return .Unmanaged
	}
	if actual_hex == recorded_hex {
		return .Clean_Outdated
	}
	return .Modified_By_User
}
