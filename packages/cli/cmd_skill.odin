#+vet explicit-allocators
package mimir_cli

import "core:io"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"

// Compile-time embedded agent skill file descriptor.
Embedded_Skill_File :: struct {
	rel_path: string,
	content:  string,
}

// Single source of truth for Mimir's embedded agent skill files.
@(rodata)
EMBEDDED_SKILL_FILES := [12]Embedded_Skill_File{
	{
		rel_path = "SKILL.md",
		content  = #load("../../skills/mimir/SKILL.md", string),
	},
	{
		rel_path = "references/config.md",
		content  = #load("../../skills/mimir/references/config.md", string),
	},
	{
		rel_path = "references/check.md",
		content  = #load("../../skills/mimir/references/check.md", string),
	},
	{
		rel_path = "references/fmt.md",
		content  = #load("../../skills/mimir/references/fmt.md", string),
	},
	{
		rel_path = "references/lint.md",
		content  = #load("../../skills/mimir/references/lint.md", string),
	},
	{
		rel_path = "references/plugins.md",
		content  = #load("../../skills/mimir/references/plugins.md", string),
	},
	{
		rel_path = "references/map.md",
		content  = #load("../../skills/mimir/references/map.md", string),
	},
	{
		rel_path = "references/refactor.md",
		content  = #load("../../skills/mimir/references/refactor.md", string),
	},
	{
		rel_path = "references/test.md",
		content  = #load("../../skills/mimir/references/test.md", string),
	},
	{
		rel_path = "references/browser.md",
		content  = #load("../../skills/mimir/references/browser.md", string),
	},
	{
		rel_path = "references/perf.md",
		content  = #load("../../skills/mimir/references/perf.md", string),
	},
	{
		rel_path = "references/report.md",
		content  = #load("../../skills/mimir/references/report.md", string),
	},
}

// Single source of truth for the embedded Odin `dev-2026-12` agent skill files.
@(rodata)
EMBEDDED_ODIN_SKILL_FILES := [3]Embedded_Skill_File{
	{
		rel_path = "SKILL.md",
		content  = #load("../../.agents/skills/odin-modern/SKILL.md", string),
	},
	{
		rel_path = "references/dev-2026-12.md",
		content  = #load("../../.agents/skills/odin-modern/references/dev-2026-12.md", string),
	},
	{
		rel_path = "references/perf-patterns.md",
		content  = #load("../../.agents/skills/odin-modern/references/perf-patterns.md", string),
	},
}

@(private = "file")
DEFAULT_SKILLS_BASE_DIR :: ".agents/skills"

@(private = "file")
SKILL_DIR_NAME :: "mimir"

@(private = "file")
ODIN_SKILL_DIR_NAME :: "odin-modern"

@(private = "file")
SKILL_MANIFEST_FILENAME :: ".mimir-skill-manifest"

@(private = "file")
MAX_SKILL_MANIFEST_BYTES :: 64 * 1024 // 64 KiB guard

// Handle `mimir skill [sync] [--dir <path>] [--no-odin]`.
@(private = "package", require_results)
_cmd_skill :: proc(
	args: []string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	explicit_dir := ""
	seen_subcmd := false
	no_odin := false

	for i := 0; i < len(args); i += 1 {
		arg := args[i]
		if arg == "-h" || arg == "--help" {
			_, err := write_command_help(io_ctx.stdout, "skill")
			return .IO_Error if err != .None else .Ok
		}
		if arg == "--no-odin" {
			no_odin = true
			continue
		}
		if val, matched, ok := _parse_flag_value(args, &i, "--dir"); matched {
			if !ok {
				_write_err_line(io_ctx.stderr, "error: '--dir' requires a non-empty directory path")
				return .Usage_Or_Config
			}
			if _string_has_nul(val) {
				_write_err_line(io_ctx.stderr, "error: '--dir' path must not contain NUL bytes")
				return .Usage_Or_Config
			}
			explicit_dir = val
			continue
		}
		if len(arg) > 0 && arg[0] == '-' {
			_write_err_line(io_ctx.stderr, "error: unknown flag '", arg, "' for 'skill'; run 'mimir help skill'")
			return .Usage_Or_Config
		}
		if seen_subcmd {
			_write_err_line(io_ctx.stderr, "error: unexpected argument '", arg, "' for 'skill'; usage: mimir skill [sync] [--dir <path>] [--no-odin]")
			return .Usage_Or_Config
		}
		if arg != "sync" {
			_write_err_line(io_ctx.stderr, "error: unknown subcommand '", arg, "' for 'skill'; usage: mimir skill [sync] [--dir <path>] [--no-odin]")
			return .Usage_Or_Config
		}
		seen_subcmd = true
	}

	base_arg := explicit_dir if len(explicit_dir) > 0 else DEFAULT_SKILLS_BASE_DIR
	cwd := io_ctx.cwd if len(io_ctx.cwd) > 0 else "."

	resolved_base, base_owned, base_ok := _resolve_path_from_dir(cwd, base_arg, allocator)
	if !base_ok {
		_write_err_line(io_ctx.stderr, "error: failed to resolve skills directory")
		return .IO_Error
	}
	defer if base_owned {
		delete(resolved_base, allocator)
	}

	// 1. Always sync `<base_dir>/mimir`.
	mimir_files := EMBEDDED_SKILL_FILES
	if code := _sync_embedded_skill_dir(resolved_base, base_arg, SKILL_DIR_NAME, mimir_files[:], io_ctx, allocator); code != .Ok {
		return code
	}

	// 2. Unless `--no-odin` is passed, provision or update `<base_dir>/odin-modern` without
	//    touching any existing user-authored Odin skill directory.
	if !no_odin {
		return _sync_odin_skill_if_needed(resolved_base, base_arg, io_ctx, allocator)
	}

	return .Ok
}

// --- Internal Skill Sync Helpers ---

@(private = "file", require_results)
_sync_odin_skill_if_needed :: proc(
	resolved_base: string,
	base_arg: string,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	odin_files := EMBEDDED_ODIN_SKILL_FILES

	// If `<base_dir>/odin-modern/.mimir-skill-manifest` exists as a regular file, it is
	// Mimir-managed -> sync/update it cleanly.
	odin_mf_path, mf_join_err := os.join_path({resolved_base, ODIN_SKILL_DIR_NAME, SKILL_MANIFEST_FILENAME}, allocator)
	if mf_join_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer delete(odin_mf_path, allocator)

	odin_managed := false
	if om_fi, om_st_err := os.stat_do_not_follow_links(odin_mf_path, allocator); om_st_err == nil {
		odin_managed = om_fi.type == .Regular
		os.file_info_delete(om_fi, allocator)
	}
	if odin_managed {
		return _sync_embedded_skill_dir(resolved_base, base_arg, ODIN_SKILL_DIR_NAME, odin_files[:], io_ctx, allocator)
	}

	// Otherwise, check if the user already has any Odin skill directory (`odin`, `odin-*`, `odin_*`).
	existing_name, has_existing, scan_ok := _find_existing_user_odin_skill(resolved_base, allocator)
	if !scan_ok {
		_write_err_line(io_ctx.stderr, "error: failed to inspect skills directory for existing Odin skills")
		return .IO_Error
	}
	if has_existing {
		defer delete(existing_name, allocator)
		display_existing, disp_ok := _format_display_target(base_arg, existing_name, allocator)
		if !disp_ok {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return .IO_Error
		}
		defer delete(display_existing, allocator)
		if _write_kept_odin_summary(io_ctx.stdout, display_existing) != .None {
			return .IO_Error
		}
		return .Ok
	}

	// No Odin skill exists yet -> install and manifest-track `odin-modern`.
	return _sync_embedded_skill_dir(resolved_base, base_arg, ODIN_SKILL_DIR_NAME, odin_files[:], io_ctx, allocator)
}

@(private = "file", require_results)
_sync_embedded_skill_dir :: proc(
	resolved_base: string,
	base_arg: string,
	skill_dir_name: string,
	files: []Embedded_Skill_File,
	io_ctx: Run_IO,
	allocator: mem.Allocator,
) -> Exit_Code {
	fs_target_dir, join_err := os.join_path({resolved_base, skill_dir_name}, allocator)
	if join_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer delete(fs_target_dir, allocator)

	display_target, disp_ok := _format_display_target(base_arg, skill_dir_name, allocator)
	if !disp_ok {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer delete(display_target, allocator)

	// 1. Ensure <base_dir>/<skill_dir_name> exists and is a directory.
	if os.exists(fs_target_dir) {
		if !os.is_directory(fs_target_dir) {
			_write_err_line(io_ctx.stderr, "error: skill target exists and is not a directory: '", fs_target_dir, "'")
			return .IO_Error
		}
	} else {
		if mk_err := os.make_directory_all(fs_target_dir); mk_err != nil {
			_write_err_line(io_ctx.stderr, "error: failed to create skill directory '", fs_target_dir, "': ", os.error_string(mk_err))
			return .IO_Error
		}
	}

	// 2. Read previous manifest (if present) without following symlinks.
	manifest_path, mf_join_err := os.join_path({fs_target_dir, SKILL_MANIFEST_FILENAME}, allocator)
	if mf_join_err != .None {
		_write_err_line(io_ctx.stderr, "error: out of memory")
		return .IO_Error
	}
	defer delete(manifest_path, allocator)

	prev_manifest: []u8
	has_prev_manifest := false
	defer if has_prev_manifest {
		delete(prev_manifest, allocator)
	}

	mf_fi, mf_stat_err := os.stat_do_not_follow_links(manifest_path, allocator)
	if mf_stat_err == nil {
		mf_type := mf_fi.type
		mf_size := mf_fi.size
		os.file_info_delete(mf_fi, allocator)
		if mf_type != .Regular {
			_write_err_line(io_ctx.stderr, "error: skill manifest is not a regular file: '", manifest_path, "'")
			return .IO_Error
		}
		if mf_size > MAX_SKILL_MANIFEST_BYTES {
			_write_err_line(io_ctx.stderr, "error: skill manifest exceeds 64 KiB limit: '", manifest_path, "'")
			return .IO_Error
		}
		data, read_err := os.read_entire_file(manifest_path, allocator)
		if read_err != nil {
			_write_err_line(io_ctx.stderr, "error: failed to read skill manifest: ", os.error_string(read_err))
			return .IO_Error
		}
		prev_manifest = data
		has_prev_manifest = true
	} else if mf_stat_err != .Not_Exist {
		_write_err_line(io_ctx.stderr, "error: failed to stat skill manifest: ", os.error_string(mf_stat_err))
		return .IO_Error
	}

	// 3. Sync embedded skill files (idempotent: skip rewriting unchanged files).
	written := 0
	unchanged := 0
	removed := 0

	for i in 0 ..< len(files) {
		ef := files[i]
		if !_is_safe_skill_rel_path(ef.rel_path) {
			_write_err_line(io_ctx.stderr, "error: internal invalid embedded skill path: '", ef.rel_path, "'")
			return .IO_Error
		}

		dst_path, dst_ok := _join_skill_rel_path(fs_target_dir, ef.rel_path, allocator)
		if !dst_ok {
			_write_err_line(io_ctx.stderr, "error: out of memory")
			return .IO_Error
		}

		parent := os.dir(dst_path)
		if len(parent) > 0 && parent != fs_target_dir {
			if os.exists(parent) {
				if !os.is_directory(parent) {
					delete(dst_path, allocator)
					_write_err_line(io_ctx.stderr, "error: skill parent path is not a directory: '", parent, "'")
					return .IO_Error
				}
			} else {
				if mk_err := os.make_directory_all(parent); mk_err != nil {
					delete(dst_path, allocator)
					_write_err_line(io_ctx.stderr, "error: failed to create directory '", parent, "': ", os.error_string(mk_err))
					return .IO_Error
				}
			}
		}

		needs_write := true
		fi, st_err := os.stat_do_not_follow_links(dst_path, allocator)
		if st_err == nil {
			ftype := fi.type
			fsize := fi.size
			os.file_info_delete(fi, allocator)
			if ftype != .Regular {
				delete(dst_path, allocator)
				_write_err_line(io_ctx.stderr, "error: skill file path is not a regular file: '", dst_path, "'")
				return .IO_Error
			}
			if fsize == i64(len(ef.content)) {
				existing, r_err := os.read_entire_file(dst_path, allocator)
				if r_err != nil {
					delete(dst_path, allocator)
					_write_err_line(io_ctx.stderr, "error: failed to read existing skill file: ", os.error_string(r_err))
					return .IO_Error
				}
				if string(existing) == ef.content {
					needs_write = false
				}
				delete(existing, allocator)
			}
		} else if st_err != .Not_Exist {
			delete(dst_path, allocator)
			_write_err_line(io_ctx.stderr, "error: failed to stat skill file: ", os.error_string(st_err))
			return .IO_Error
		}

		if needs_write {
			if w_err := os.write_entire_file(dst_path, ef.content); w_err != nil {
				delete(dst_path, allocator)
				_write_err_line(io_ctx.stderr, "error: failed to write skill file '", ef.rel_path, "': ", os.error_string(w_err))
				return .IO_Error
			}
			written += 1
		} else {
			unchanged += 1
		}
		delete(dst_path, allocator)
	}

	// 4. Remove ONLY previously managed files listed in previous manifest that are no longer embedded.
	//    Strictly reject any unsafe/traversal manifest entry; NEVER delete untracked user files.
	if has_prev_manifest {
		raw := string(prev_manifest)
		pos := 0
		for pos < len(raw) {
			line_start := pos
			for pos < len(raw) && raw[pos] != '\n' {
				pos += 1
			}
			line_end := pos
			if pos < len(raw) && raw[pos] == '\n' {
				pos += 1
			}
			if line_end > line_start && raw[line_end - 1] == '\r' {
				line_end -= 1
			}
			entry := raw[line_start:line_end]
			if len(entry) == 0 {
				continue
			}
			if !_is_safe_skill_rel_path(entry) {
				continue
			}
			if _is_embedded_skill_file(entry, files) {
				continue
			}

			stale_path, sp_ok := _join_skill_rel_path(fs_target_dir, entry, allocator)
			if !sp_ok {
				_write_err_line(io_ctx.stderr, "error: out of memory")
				return .IO_Error
			}

			s_fi, s_err := os.stat_do_not_follow_links(stale_path, allocator)
			if s_err == nil {
				stype := s_fi.type
				os.file_info_delete(s_fi, allocator)
				if stype == .Regular {
					rm_err := os.remove(stale_path)
					if rm_err == nil {
						removed += 1
					} else if rm_err != .Not_Exist {
						delete(stale_path, allocator)
						_write_err_line(io_ctx.stderr, "error: failed to remove stale skill file '", entry, "': ", os.error_string(rm_err))
						return .IO_Error
					}
				}
			} else if s_err != .Not_Exist {
				delete(stale_path, allocator)
				_write_err_line(io_ctx.stderr, "error: failed to stat stale skill file '", entry, "': ", os.error_string(s_err))
				return .IO_Error
			}
			delete(stale_path, allocator)
		}
	}

	// 5. Write canonical manifest only if newly created or changed.
	mf_sb: strings.Builder
	strings.builder_init(&mf_sb, allocator)
	defer strings.builder_destroy(&mf_sb)
	for i in 0 ..< len(files) {
		strings.write_string(&mf_sb, files[i].rel_path)
		strings.write_byte(&mf_sb, '\n')
	}
	new_manifest := strings.to_string(mf_sb)

	if !has_prev_manifest || string(prev_manifest) != new_manifest {
		if w_err := os.write_entire_file(manifest_path, new_manifest); w_err != nil {
			_write_err_line(io_ctx.stderr, "error: failed to write skill manifest: ", os.error_string(w_err))
			return .IO_Error
		}
	}

	// 6. Emit compact summary line on stdout.
	if _write_skill_summary(io_ctx.stdout, skill_dir_name, display_target, len(files), written, unchanged, removed) != .None {
		return .IO_Error
	}
	return .Ok
}

// Match lowercase directory names equal to "odin" or starting with "odin-" / "odin_".
@(private = "package", require_results)
_is_odin_skill_dir_name :: proc "contextless" (name: string) -> bool {
	if len(name) < 4 {
		return false
	}
	to_lower :: #force_inline proc "contextless" (b: u8) -> u8 {
		if b >= 'A' && b <= 'Z' {
			return b + ('a' - 'A')
		}
		return b
	}
	if to_lower(name[0]) != 'o' ||
	   to_lower(name[1]) != 'd' ||
	   to_lower(name[2]) != 'i' ||
	   to_lower(name[3]) != 'n' {
		return false
	}
	if len(name) == 4 {
		return true
	}
	return name[4] == '-' || name[4] == '_'
}

// Inspect `resolved_base` for any existing subdirectory whose lowercase name is "odin"
// or starts with "odin-" / "odin_". Returns the lexicographically first match (owned) if found.
@(private = "file", require_results)
_find_existing_user_odin_skill :: proc(
	resolved_base: string,
	allocator: mem.Allocator,
) -> (
	name: string,
	found: bool,
	ok: bool,
) {
	entries, rd_err := os.read_all_directory_by_path(resolved_base, allocator)
	if rd_err != nil {
		return "", false, false
	}
	defer os.file_info_slice_delete(entries, allocator)

	best := ""
	for fi in entries {
		if len(fi.name) == 0 || fi.name == "." || fi.name == ".." {
			continue
		}
		if !_is_odin_skill_dir_name(fi.name) {
			continue
		}
		is_dir := fi.type == .Directory
		if !is_dir && fi.type == .Symlink {
			child_path, join_err := os.join_path({resolved_base, fi.name}, allocator)
			if join_err == .None {
				is_dir = os.is_directory(child_path)
				delete(child_path, allocator)
			}
		}
		if !is_dir {
			continue
		}
		if len(best) == 0 || fi.name < best {
			best = fi.name
		}
	}

	if len(best) == 0 {
		return "", false, true
	}
	cloned, c_err := strings.clone(best, allocator)
	if c_err != .None {
		return "", false, false
	}
	return cloned, true, true
}

@(private = "file", require_results)
_string_has_nul :: proc "contextless" (s: string) -> bool {
	for i in 0 ..< len(s) {
		if s[i] == 0 {
			return true
		}
	}
	return false
}

// Validate that `rel` is a strictly safe relative POSIX path within `<base_dir>/<skill_dir>`.
// Rejects empty paths, leading `/`, any `\`, any NUL byte, empty segments (`//` or trailing `/`),
// `.` or `..` segments, Windows drive prefixes (`C:...`), and the manifest file itself.
@(private = "package", require_results)
_is_safe_skill_rel_path :: proc "contextless" (rel: string) -> bool {
	n := len(rel)
	if n == 0 || rel == SKILL_MANIFEST_FILENAME {
		return false
	}
	if rel[0] == '/' || rel[0] == '\\' {
		return false
	}
	if n >= 2 && rel[1] == ':' {
		return false
	}

	seg_start := 0
	for i := 0; i <= n; i += 1 {
		if i < n {
			b := rel[i]
			if b == 0 || b == '\\' {
				return false
			}
			if b != '/' {
				continue
			}
		}
		seg := rel[seg_start:i]
		if len(seg) == 0 || seg == "." || seg == ".." {
			return false
		}
		seg_start = i + 1
	}
	return true
}

@(private = "file", require_results)
_is_embedded_skill_file :: proc "contextless" (rel: string, files: []Embedded_Skill_File) -> bool {
	for i in 0 ..< len(files) {
		if files[i].rel_path == rel {
			return true
		}
	}
	return false
}

// Join `fs_target_dir` with a validated `/`-separated `rel_path` using OS path separators.
@(private = "file", require_results)
_join_skill_rel_path :: proc(
	fs_target_dir: string,
	rel_path: string,
	allocator: mem.Allocator,
) -> (
	string,
	bool,
) {
	// Count segments (typically 1 or 2).
	seg_count := 1
	for i in 0 ..< len(rel_path) {
		if rel_path[i] == '/' {
			seg_count += 1
		}
	}

	parts, p_err := make([]string, seg_count + 1, allocator)
	if p_err != .None {
		return "", false
	}
	defer delete(parts, allocator)

	parts[0] = fs_target_dir
	idx := 1
	seg_start := 0
	for i := 0; i <= len(rel_path); i += 1 {
		if i == len(rel_path) || rel_path[i] == '/' {
			parts[idx] = rel_path[seg_start:i]
			idx += 1
			seg_start = i + 1
		}
	}

	joined, j_err := os.join_path(parts, allocator)
	if j_err != .None {
		return "", false
	}
	return joined, true
}

@(private = "file", require_results)
_format_display_target :: proc(base_arg: string, skill_dir_name: string, allocator: mem.Allocator) -> (string, bool) {
	end := len(base_arg)
	for end > 1 && (base_arg[end - 1] == '/' || base_arg[end - 1] == '\\') {
		end -= 1
	}
	trimmed := base_arg[:end]

	sb: strings.Builder
	strings.builder_init(&sb, allocator)
	if trimmed == "/" || trimmed == "\\" {
		strings.write_string(&sb, trimmed)
		strings.write_string(&sb, skill_dir_name)
	} else {
		strings.write_string(&sb, trimmed)
		strings.write_byte(&sb, '/')
		strings.write_string(&sb, skill_dir_name)
	}
	return strings.to_string(sb), true
}

@(private = "file", require_results)
_write_skill_summary :: proc(
	w: io.Writer,
	skill_name: string,
	target_dir: string,
	total: int,
	written: int,
	unchanged: int,
	removed: int,
) -> io.Error {
	t_buf: [24]u8 = ---
	w_buf: [24]u8 = ---
	u_buf: [24]u8 = ---
	r_buf: [24]u8 = ---

	_write_str(w, "ok: synced ") or_return
	_write_str(w, skill_name) or_return
	_write_str(w, " skill -> ") or_return
	_write_str(w, target_dir) or_return
	_write_str(w, " (") or_return
	_write_str(w, strconv.write_int(t_buf[:], i64(total), 10)) or_return
	_write_str(w, " files: ") or_return
	_write_str(w, strconv.write_int(w_buf[:], i64(written), 10)) or_return
	_write_str(w, " written, ") or_return
	_write_str(w, strconv.write_int(u_buf[:], i64(unchanged), 10)) or_return
	_write_str(w, " unchanged, ") or_return
	_write_str(w, strconv.write_int(r_buf[:], i64(removed), 10)) or_return
	_write_str(w, " removed)\n") or_return
	return .None
}

@(private = "file", require_results)
_write_kept_odin_summary :: proc(w: io.Writer, target_dir: string) -> io.Error {
	_write_str(w, "ok: kept existing user Odin skill -> ") or_return
	_write_str(w, target_dir) or_return
	_write_str(w, "\n") or_return
	return .None
}
