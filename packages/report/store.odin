#+vet explicit-allocators
package mimir_report

import "core:crypto"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"
import cfg_pkg "../config"
import driver "mimir_browser:driver"

// =============================================================================
// Symlink-Safe Bounded File I/O Primitives
// =============================================================================

// Read a regular file with strict lstat + fstat regular-file checks and a hard byte cap.
// Rejects symlinks, FIFOs, sockets, device files, and directories.
@(require_results)
read_regular_file_bounded :: proc(
	path: string,
	max_bytes: i64,
	allocator: mem.Allocator,
) -> (
	[]u8,
	Report_Error,
) {
	if len(path) == 0 {
		return nil, report_err_make(.Usage_Or_Config, "file path is empty", "", allocator)
	}

	fi, stat_err := os.stat_do_not_follow_links(path, allocator)
	if stat_err != nil {
		if stat_err == .Not_Exist {
			return nil, report_err_makef(.Not_Found, "", allocator, "file not found: %s", path)
		}
		return nil, report_err_makef(
			.IO_Error,
			"",
			allocator,
			"failed to stat '%s': %s",
			path,
			os.error_string(stat_err),
		)
	}
	defer os.file_info_delete(fi, allocator)

	if fi.type != .Regular {
		return nil, report_err_makef(
			.IO_Error,
			"symlinks, directories, and special files are not allowed",
			allocator,
			"refusing to read non-regular file: %s",
			path,
		)
	}
	if fi.size > max_bytes {
		return nil, report_err_makef(
			.Invalid_Format,
			"",
			allocator,
			"file '%s' exceeds maximum size of %d bytes",
			path,
			max_bytes,
		)
	}

	f, open_err := os.open(path, os.O_RDONLY)
	if open_err != nil {
		if open_err == .Not_Exist {
			return nil, report_err_makef(.Not_Found, "", allocator, "file not found: %s", path)
		}
		return nil, report_err_makef(
			.IO_Error,
			"",
			allocator,
			"failed to open '%s': %s",
			path,
			os.error_string(open_err),
		)
	}
	defer os.close(f)

	fi2, fstat_err := os.fstat(f, allocator)
	if fstat_err != nil {
		return nil, report_err_makef(
			.IO_Error,
			"",
			allocator,
			"failed to fstat '%s': %s",
			path,
			os.error_string(fstat_err),
		)
	}
	defer os.file_info_delete(fi2, allocator)

	if fi2.type != .Regular {
		return nil, report_err_makef(
			.IO_Error,
			"file changed type while opening",
			allocator,
			"refusing to read non-regular file: %s",
			path,
		)
	}
	if fi2.size > max_bytes {
		return nil, report_err_makef(
			.Invalid_Format,
			"",
			allocator,
			"file '%s' exceeds maximum size of %d bytes",
			path,
			max_bytes,
		)
	}

	cap_hint := int(fi2.size) if fi2.size > 0 else 256
	buf, mk_err := make([dynamic]u8, 0, cap_hint, allocator)
	if mk_err != .None {
		return nil, report_err_make(.IO_Error, "out of memory reading file", "", allocator)
	}

	chunk: [4096]u8 = ---
	for {
		n, rerr := os.read(f, chunk[:])
		if n > 0 {
			if i64(len(buf)) + i64(n) > max_bytes {
				delete(buf)
				return nil, report_err_makef(
					.Invalid_Format,
					"",
					allocator,
					"file '%s' exceeded maximum read size of %d bytes",
					path,
					max_bytes,
				)
			}
			if _, aerr := append(&buf, ..chunk[:n]); aerr != .None {
				delete(buf)
				return nil, report_err_make(.IO_Error, "out of memory growing file buffer", "", allocator)
			}
		}
		if rerr != nil {
			if rerr == .EOF {
				break
			}
			delete(buf)
			return nil, report_err_makef(
				.IO_Error,
				"",
				allocator,
				"failed reading '%s': %s",
				path,
				os.error_string(rerr),
			)
		}
		if n == 0 {
			break
		}
	}

	return buf[:], {}
}

// Read up to max_bytes from a capture file (e.g. subprocess stdout/stderr), setting truncated=true if more bytes exist.
@(private = "package", require_results)
_read_capture_file_bounded :: proc(
	path: string,
	max_bytes: int,
	allocator: mem.Allocator,
) -> (
	text: string,
	truncated: bool,
) {
	if len(path) == 0 || max_bytes <= 0 {
		return "", false
	}
	f, open_err := os.open(path, os.O_RDONLY)
	if open_err != nil {
		return "", false
	}
	defer os.close(f)

	buf, mk_err := make([dynamic]u8, 0, 1024, allocator)
	if mk_err != .None {
		return "", false
	}

	chunk: [4096]u8 = ---
	for {
		n, rerr := os.read(f, chunk[:])
		if n > 0 {
			remaining := max_bytes - len(buf)
			if remaining <= 0 {
				truncated = true
				break
			}
			take := n if n <= remaining else remaining
			if take < n {
				truncated = true
			}
			if _, aerr := append(&buf, ..chunk[:take]); aerr != .None {
				break
			}
			if truncated {
				break
			}
		}
		if rerr != nil || n == 0 {
			break
		}
	}

	if len(buf) == 0 {
		delete(buf)
		return "", truncated
	}
	return string(buf[:]), truncated
}

// Atomically write data to path via a 0600 same-directory temp file + rename.
// Refuses to overwrite a symlink or non-regular file at path.
@(require_results)
atomic_write_file_no_symlink :: proc(
	path: string,
	data: []u8,
	perm: os.Permissions,
	allocator: mem.Allocator,
) -> Report_Error {
	if len(path) == 0 {
		return report_err_make(.Usage_Or_Config, "target file path is empty", "", allocator)
	}

	// Refuse if target already exists as a symlink or non-regular file.
	if fi, serr := os.stat_do_not_follow_links(path, allocator); serr == nil {
		ftype := fi.type
		os.file_info_delete(fi, allocator)
		if ftype != .Regular {
			return report_err_makef(
				.IO_Error,
				"remove symlink or special file before writing",
				allocator,
				"refusing to overwrite non-regular file: %s",
				path,
			)
		}
	} else if serr != .Not_Exist {
		return report_err_makef(
			.IO_Error,
			"",
			allocator,
			"failed to stat target '%s': %s",
			path,
			os.error_string(serr),
		)
	}

	dir := os.dir(path)
	if len(dir) == 0 {
		dir = "."
	}

	tmp_file, terr := os.create_temp_file(dir, ".mimir-tmp-*")
	if terr != nil {
		return report_err_makef(
			.IO_Error,
			"check write permissions on target directory",
			allocator,
			"failed to create temp file in '%s': %s",
			dir,
			os.error_string(terr),
		)
	}

	tmp_path := _clone_str_or_empty(os.name(tmp_file), allocator)
	defer delete(tmp_path, allocator)

	remove_tmp := true
	defer if remove_tmp && len(tmp_path) > 0 {
		_ = os.remove(tmp_path)
	}

	if chmod_err := os.fchange_mode(tmp_file, perm); chmod_err != nil {
		os.close(tmp_file)
		return report_err_makef(
			.IO_Error,
			"",
			allocator,
			"failed to set file permissions on temp file: %s",
			os.error_string(chmod_err),
		)
	}

	written := 0
	for written < len(data) {
		n, werr := os.write(tmp_file, data[written:])
		if werr != nil {
			os.close(tmp_file)
			return report_err_makef(
				.IO_Error,
				"",
				allocator,
				"failed writing temp file '%s': %s",
				tmp_path,
				os.error_string(werr),
			)
		}
		if n <= 0 {
			os.close(tmp_file)
			return report_err_make(.IO_Error, "short write to temp file", "", allocator)
		}
		written += n
	}

	if cerr := os.close(tmp_file); cerr != nil {
		return report_err_makef(
			.IO_Error,
			"",
			allocator,
			"failed closing temp file: %s",
			os.error_string(cerr),
		)
	}

	// Re-check target right before rename to narrow TOCTOU symlink swaps.
	if fi2, serr2 := os.stat_do_not_follow_links(path, allocator); serr2 == nil {
		ftype2 := fi2.type
		os.file_info_delete(fi2, allocator)
		if ftype2 != .Regular {
			return report_err_makef(
				.IO_Error,
				"target changed to non-regular file before rename",
				allocator,
				"refusing to overwrite non-regular file: %s",
				path,
			)
		}
	}

	if rerr := os.rename(tmp_path, path); rerr != nil {
		return report_err_makef(
			.IO_Error,
			"",
			allocator,
			"failed to atomically rename '%s' to '%s': %s",
			tmp_path,
			path,
			os.error_string(rerr),
		)
	}
	remove_tmp = false
	return {}
}

// Confine candidate path strictly inside root using mimir_browser:driver.confine_path_to_workspace.
@(require_results)
confine_report_path :: proc(
	root: string,
	candidate: string,
	allocator: mem.Allocator,
) -> (
	string,
	Report_Error,
) {
	confined, err := driver.confine_path_to_workspace(root, candidate, allocator)
	if err != .None {
		return "", report_err_makef(
			.IO_Error,
			"path escapes workspace/reports directory or traverses a symlink",
			allocator,
			"refused unsafe path '%s' under '%s'",
			candidate,
			root,
		)
	}
	return confined, {}
}

// =============================================================================
// Project Reports Directory Resolution (Strictly Read-Only!)
// =============================================================================

// Resolve (project_root, cache_dir, reports_dir) without creating any directories or files.
// Respects [workspace].cache_dir from mimir.toml when present.
@(require_results)
resolve_project_reports_dir :: proc(
	cwd: string,
	explicit_config: string,
	allocator: mem.Allocator,
) -> (
	project_root: string,
	cache_dir: string,
	reports_dir: string,
	err: Report_Error,
) {
	start_dir := cwd if len(cwd) > 0 else "."

	rel_cache := cfg_pkg.DEFAULT_WORKSPACE_CACHE_DIR
	owns_rel_cache := false
	defer if owns_rel_cache {
		delete(rel_cache, allocator)
	}

	if len(explicit_config) > 0 {
		loaded, status := cfg_pkg.load_config_file(explicit_config, allocator)
		defer cfg_pkg.config_destroy(&loaded)
		if status != .Ok {
			return "", "", "", report_err_makef(
				.Usage_Or_Config,
				"fix mimir.toml or omit --config",
				allocator,
				"failed to load explicit config '%s'",
				explicit_config,
			)
		}
		project_root = _clone_str_or_empty(loaded.project_root, allocator)
		if len(loaded.workspace.cache_dir) > 0 {
			rel_cache = _clone_str_or_empty(loaded.workspace.cache_dir, allocator)
			owns_rel_cache = true
		}
	} else if found_cfg_path, found := cfg_pkg.discover_config(start_dir, allocator); found {
		defer delete(found_cfg_path, allocator)
		loaded, status := cfg_pkg.load_config_file(found_cfg_path, allocator)
		defer cfg_pkg.config_destroy(&loaded)
		if status == .Ok {
			project_root = _clone_str_or_empty(loaded.project_root, allocator)
			if len(loaded.workspace.cache_dir) > 0 {
				rel_cache = _clone_str_or_empty(loaded.workspace.cache_dir, allocator)
				owns_rel_cache = true
			}
		} else {
			// Still allow reporting bugs even if mimir.toml has a validation/parse error.
			project_root = _clone_str_or_empty(os.dir(found_cfg_path), allocator)
		}
	} else {
		// No mimir.toml found: try git toplevel, else absolute start_dir.
		abs_start, aerr := os.get_absolute_path(start_dir, allocator)
		if aerr != nil {
			return "", "", "", report_err_makef(
				.IO_Error,
				"",
				allocator,
				"failed to resolve working directory '%s': %s",
				start_dir,
				os.error_string(aerr),
			)
		}
		if git_top, git_ok := _run_short_git_cmd(abs_start, {"rev-parse", "--show-toplevel"}, allocator); git_ok {
			delete(abs_start, allocator)
			project_root = git_top
		} else {
			project_root = abs_start
		}
	}

	if len(project_root) == 0 {
		return "", "", "", report_err_make(.IO_Error, "could not resolve project root", "", allocator)
	}

	// Canonicalize project_root if it exists so downstream confinements match realpath.
	if canon_root, rerr := driver.confine_path_to_workspace(project_root, ".", allocator); rerr == .None {
		delete(project_root, allocator)
		project_root = canon_root
	}

	c_dir, c_err := confine_report_path(project_root, rel_cache, allocator)
	if !report_err_ok(c_err) {
		delete(project_root, allocator)
		return "", "", "", c_err
	}

	r_dir, r_err := confine_report_path(c_dir, "reports", allocator)
	if !report_err_ok(r_err) {
		delete(project_root, allocator)
		delete(c_dir, allocator)
		return "", "", "", r_err
	}

	return project_root, c_dir, r_dir, {}
}

// Ensure directory exists (creating parents if needed). Rejects non-directories/symlinks at path.
@(private = "package", require_results)
_ensure_dir_all :: proc(
	path: string,
	perm: os.Permissions,
	allocator: mem.Allocator,
) -> Report_Error {
	if len(path) == 0 {
		return {}
	}
	if fi, serr := os.stat_do_not_follow_links(path, allocator); serr == nil {
		ftype := fi.type
		os.file_info_delete(fi, allocator)
		if ftype == .Directory {
			return {}
		}
		return report_err_makef(
			.IO_Error,
			"expected a directory",
			allocator,
			"path exists and is not a directory: %s",
			path,
		)
	}
	if mk_err := os.make_directory_all(path, perm); mk_err != nil && mk_err != .Exist {
		return report_err_makef(
			.IO_Error,
			"check directory permissions",
			allocator,
			"failed to create directory '%s': %s",
			path,
			os.error_string(mk_err),
		)
	}
	if !os.is_directory(path) {
		return report_err_makef(
			.IO_Error,
			"expected a directory",
			allocator,
			"failed to ensure directory '%s'",
			path,
		)
	}
	return {}
}

// Create <cache_dir>, <cache_dir>/.gitignore (only if missing), <reports_dir>, and _template.md.
// Call ONLY on write operations; read-only commands must NEVER call this.
@(require_results)
ensure_reports_dir :: proc(
	project_root: string,
	cache_dir: string,
	reports_dir: string,
	allocator: mem.Allocator,
) -> Report_Error {
	if len(project_root) == 0 || len(cache_dir) == 0 || len(reports_dir) == 0 {
		return report_err_make(.Usage_Or_Config, "project_root, cache_dir, and reports_dir are required", "", allocator)
	}

	confined_cache, cerr := confine_report_path(project_root, cache_dir, allocator)
	if !report_err_ok(cerr) {
		return cerr
	}
	defer delete(confined_cache, allocator)

	confined_reports, rerr := confine_report_path(confined_cache, reports_dir, allocator)
	if !report_err_ok(rerr) {
		return rerr
	}
	defer delete(confined_reports, allocator)

	if mk_err := _ensure_dir_all(confined_cache, os.perm_number(0o755), allocator); !report_err_ok(mk_err) {
		return mk_err
	}

	// Atomically create <cache_dir>/.gitignore with "*\n" only if absent.
	gitignore_path, gi_err := confine_report_path(confined_cache, ".gitignore", allocator)
	if !report_err_ok(gi_err) {
		return gi_err
	}
	defer delete(gitignore_path, allocator)

	if fi, serr := os.stat_do_not_follow_links(gitignore_path, allocator); serr == .Not_Exist {
		ignore_body := "*\n"
		if werr := atomic_write_file_no_symlink(
			gitignore_path,
			transmute([]u8)ignore_body,
			os.perm_number(0o644),
			allocator,
		); !report_err_ok(werr) {
			return werr
		}
	} else if serr == nil {
		ftype := fi.type
		os.file_info_delete(fi, allocator)
		if ftype != .Regular {
			return report_err_makef(
				.IO_Error,
				"",
				allocator,
				"refusing to use non-regular .gitignore: %s",
				gitignore_path,
			)
		}
	}

	if mk_err2 := _ensure_dir_all(confined_reports, os.perm_number(0o755), allocator); !report_err_ok(mk_err2) {
		return mk_err2
	}

	// Create _template.md if absent.
	tmpl_path, terr := confine_report_path(confined_reports, TEMPLATE_FILENAME, allocator)
	if !report_err_ok(terr) {
		return terr
	}
	defer delete(tmpl_path, allocator)

	if fi, serr := os.stat_do_not_follow_links(tmpl_path, allocator); serr == .Not_Exist {
		tmpl := render_template_markdown(allocator)
		defer delete(tmpl, allocator)
		if werr := atomic_write_file_no_symlink(
			tmpl_path,
			transmute([]u8)tmpl,
			os.perm_number(0o644),
			allocator,
		); !report_err_ok(werr) {
			return werr
		}
	} else if serr == nil {
		os.file_info_delete(fi, allocator)
	}

	return {}
}

// =============================================================================
// ID Generation & Project-Local Report CRUD
// =============================================================================

// Generate a unique idempotency key: "rpt_<unix_secs>_<hex8>".
@(require_results)
generate_report_id :: proc(allocator: mem.Allocator) -> string {
	now_unix := time.time_to_unix(time.now())
	rand_buf: [4]u8
	crypto.rand_bytes(rand_buf[:])
	hex_part := _bytes_to_lower_hex(rand_buf[:], allocator)
	defer delete(hex_part, allocator)
	return fmt.aprintf("rpt_%d_%s", now_unix, hex_part, allocator = allocator)
}

// Compute the next zero-padded 4-digit local ID ("0001", "0002", ...) by scanning reports_dir.
@(require_results)
next_local_id :: proc(reports_dir: string, allocator: mem.Allocator) -> (string, Report_Error) {
	max_num: i64 = 0

	if len(reports_dir) > 0 && os.is_directory(reports_dir) {
		entries, derr := os.read_all_directory_by_path(reports_dir, allocator)
		if derr != nil && derr != .Not_Exist {
			return "", report_err_makef(
				.IO_Error,
				"",
				allocator,
				"failed to read reports directory '%s': %s",
				reports_dir,
				os.error_string(derr),
			)
		}
		defer os.file_info_slice_delete(entries, allocator)

		for entry in entries {
			if !_is_report_markdown_filename(entry.name) {
				continue
			}
			if n, ok := _parse_leading_uint(entry.name); ok && n > max_num {
				max_num = n
			}
		}
	}

	return fmt.aprintf("%04d", max_num + 1, allocator = allocator), {}
}

// List local project reports matching filter, sorted deterministically by local_id / filename.
// Strictly read-only: returns empty slice if reports_dir does not exist.
@(require_results)
list_local_reports :: proc(
	reports_dir: string,
	filter: Status_Filter,
	allocator: mem.Allocator,
) -> (
	[]Report_Doc,
	Report_Error,
) {
	if len(reports_dir) == 0 {
		return nil, {}
	}
	fi, serr := os.stat_do_not_follow_links(reports_dir, allocator)
	if serr == .Not_Exist {
		return nil, {}
	}
	if serr != nil {
		return nil, report_err_makef(
			.IO_Error,
			"",
			allocator,
			"failed to stat reports dir '%s': %s",
			reports_dir,
			os.error_string(serr),
		)
	}
	ftype := fi.type
	os.file_info_delete(fi, allocator)
	if ftype != .Directory {
		return nil, report_err_makef(
			.IO_Error,
			"reports path must be a real directory (not a symlink)",
			allocator,
			"refusing to read non-directory reports path: %s",
			reports_dir,
		)
	}

	entries, derr := os.read_all_directory_by_path(reports_dir, allocator)
	if derr != nil {
		return nil, report_err_makef(
			.IO_Error,
			"",
			allocator,
			"failed to list reports dir '%s': %s",
			reports_dir,
			os.error_string(derr),
		)
	}
	defer os.file_info_slice_delete(entries, allocator)

	docs, mk_err := make([dynamic]Report_Doc, 0, len(entries), allocator)
	if mk_err != .None {
		return nil, report_err_make(.IO_Error, "out of memory listing reports", "", allocator)
	}
	cleanup := true
	defer if cleanup {
		for i in 0 ..< len(docs) {
			report_doc_destroy(&docs[i])
		}
		delete(docs)
	}

	for entry in entries {
		if !_is_report_markdown_filename(entry.name) {
			continue
		}
		fpath, ferr := confine_report_path(reports_dir, entry.name, allocator)
		if !report_err_ok(ferr) {
			report_error_destroy(&ferr)
			continue
		}
		raw, rerr := read_regular_file_bounded(fpath, MAX_REPORT_FILE_BYTES, allocator)
		if !report_err_ok(rerr) {
			report_error_destroy(&rerr)
			delete(fpath, allocator)
			continue
		}
		meta, body, perr := parse_report_markdown(string(raw), allocator)
		delete(raw, allocator)
		if !report_err_ok(perr) {
			report_error_destroy(&perr)
			delete(fpath, allocator)
			continue
		}

		if !status_filter_matches(filter, meta.status) {
			report_meta_destroy(&meta)
			_delete_str(body, allocator)
			delete(fpath, allocator)
			continue
		}

		doc := Report_Doc{
			meta      = meta,
			body      = body,
			file_path = fpath,
			allocator = allocator,
		}
		if _, aerr := append(&docs, doc); aerr != .None {
			report_doc_destroy(&doc)
			return nil, report_err_make(.IO_Error, "out of memory appending report doc", "", allocator)
		}
	}

	slice.sort_by(docs[:], proc(a, b: Report_Doc) -> bool {
		if a.meta.local_id != b.meta.local_id {
			return a.meta.local_id < b.meta.local_id
		}
		return a.file_path < b.file_path
	})

	cleanup = false
	if len(docs) == 0 {
		delete(docs)
		return nil, {}
	}
	return docs[:], {}
}

// Find a single local report by filename, report_id, local_id (with/without leading zeros),
// remote_id (with/without '#'), or unique filename stem prefix.
@(require_results)
find_local_report :: proc(
	reports_dir: string,
	query: string,
	allocator: mem.Allocator,
) -> (
	Report_Doc,
	Report_Error,
) {
	trimmed := strings.trim_space(query)
	if len(trimmed) == 0 {
		return {}, report_err_make(.Usage_Or_Config, "report query cannot be empty", "", allocator)
	}

	docs, err := list_local_reports(reports_dir, .All, allocator)
	if !report_err_ok(err) {
		return {}, err
	}
	if len(docs) == 0 {
		return {}, report_err_makef(.Not_Found, "", allocator, "report '%s' not found", trimmed)
	}

	is_remote_hash_query := strings.has_prefix(trimmed, "#")
	stripped_hash := trimmed[1:] if is_remote_hash_query else trimmed
	query_num, query_is_num := _parse_exact_uint(stripped_hash)

	match_idx := -1

	if is_remote_hash_query {
		// Explicit '#<N>' queries MUST ONLY match local reports tracking that remote_id
		// (strictly normalized integer match) — never fall back to local_id or filename!
		if len(stripped_hash) > 0 {
			for i in 0 ..< len(docs) {
				if len(docs[i].meta.remote_id) == 0 {
					continue
				}
				if docs[i].meta.remote_id == stripped_hash {
					match_idx = i
					break
				}
				if query_is_num {
					if rid_num, rid_ok := _parse_exact_uint(docs[i].meta.remote_id); rid_ok && rid_num == query_num {
						match_idx = i
						break
					}
				}
			}
		}
	} else {
		// Pass 1: exact basename, exact report_id, exact local_id, or exact remote_id.
		for i in 0 ..< len(docs) {
			base := os.base(docs[i].file_path)
			if base == trimmed || docs[i].meta.report_id == trimmed || docs[i].meta.local_id == trimmed {
				match_idx = i
				break
			}
			if len(docs[i].meta.remote_id) > 0 && docs[i].meta.remote_id == stripped_hash {
				match_idx = i
				break
			}
		}

		// Pass 2: numeric equivalence on local_id (e.g. "1" matches "0001") or filename stem match.
		if match_idx < 0 {
			for i in 0 ..< len(docs) {
				if query_is_num && len(docs[i].meta.local_id) > 0 {
					if lid_num, lid_ok := _parse_exact_uint(docs[i].meta.local_id); lid_ok && lid_num == query_num {
						match_idx = i
						break
					}
				}
				base := os.base(docs[i].file_path)
				stem := strings.trim_suffix(base, ".md")
				if stem == trimmed {
					match_idx = i
					break
				}
			}
		}
	}

	if match_idx < 0 {
		report_docs_destroy(docs, allocator)
		return {}, report_err_makef(.Not_Found, "", allocator, "report '%s' not found", trimmed)
	}

	found := docs[match_idx]
	for i in 0 ..< len(docs) {
		if i != match_idx {
			report_doc_destroy(&docs[i])
		}
	}
	delete(docs, allocator)
	return found, {}
}

// Serialize and atomically write a local report into reports_dir (confined & symlink-safe).
@(require_results)
write_local_report :: proc(
	project_root: string,
	reports_dir: string,
	doc: ^Report_Doc,
	allocator: mem.Allocator,
) -> (
	file_path: string,
	err: Report_Error,
) {
	if doc == nil {
		return "", report_err_make(.Usage_Or_Config, "report doc is nil", "", allocator)
	}
	if len(doc.body) > MAX_REPORT_BODY_BYTES {
		return "", report_err_make(.Invalid_Format, "report body exceeds 64 KiB limit", "", allocator)
	}

	// Confine reports_dir to project_root when project_root is provided.
	if len(project_root) > 0 {
		cr, cerr := confine_report_path(project_root, reports_dir, allocator)
		if !report_err_ok(cerr) {
			return "", cerr
		}
		delete(cr, allocator)
	}

	target_cand := ""
	owns_cand := false
	if len(doc.file_path) > 0 {
		target_cand = doc.file_path
	} else {
		lid := doc.meta.local_id if len(doc.meta.local_id) > 0 else "0001"
		slug := slugify_title(doc.meta.title, allocator)
		defer delete(slug, allocator)
		target_cand = fmt.aprintf("%s-%s.md", lid, slug, allocator = allocator)
		owns_cand = true
	}
	defer if owns_cand {
		delete(target_cand, allocator)
	}

	confined_path, perr := confine_report_path(reports_dir, target_cand, allocator)
	if !report_err_ok(perr) {
		return "", perr
	}

	serialized := serialize_report_markdown(&doc.meta, doc.body, allocator)
	defer delete(serialized, allocator)

	if len(serialized) > MAX_REPORT_FILE_BYTES {
		delete(confined_path, allocator)
		return "", report_err_make(.Invalid_Format, "serialized report exceeds 128 KiB limit", "", allocator)
	}

	if werr := atomic_write_file_no_symlink(
		confined_path,
		transmute([]u8)serialized,
		os.perm_number(0o644),
		allocator,
	); !report_err_ok(werr) {
		delete(confined_path, allocator)
		return "", werr
	}

	return confined_path, {}
}

// Delete a local report file, strictly confined to reports_dir and refusing symlinks.
@(require_results)
delete_local_report :: proc(
	project_root: string,
	reports_dir: string,
	file_path: string,
	allocator: mem.Allocator,
) -> Report_Error {
	if len(project_root) > 0 {
		cr, cerr := confine_report_path(project_root, reports_dir, allocator)
		if !report_err_ok(cerr) {
			return cerr
		}
		delete(cr, allocator)
	}

	confined, perr := confine_report_path(reports_dir, file_path, allocator)
	if !report_err_ok(perr) {
		return perr
	}
	defer delete(confined, allocator)

	fi, serr := os.stat_do_not_follow_links(confined, allocator)
	if serr == .Not_Exist {
		return report_err_makef(.Not_Found, "", allocator, "report file not found: %s", confined)
	}
	if serr != nil {
		return report_err_makef(
			.IO_Error,
			"",
			allocator,
			"failed to stat report file '%s': %s",
			confined,
			os.error_string(serr),
		)
	}
	ftype := fi.type
	os.file_info_delete(fi, allocator)
	if ftype != .Regular {
		return report_err_makef(
			.IO_Error,
			"",
			allocator,
			"refusing to delete non-regular file: %s",
			confined,
		)
	}

	if rerr := os.remove(confined); rerr != nil {
		return report_err_makef(
			.IO_Error,
			"",
			allocator,
			"failed to remove '%s': %s",
			confined,
			os.error_string(rerr),
		)
	}
	return {}
}

// =============================================================================
// Internal Helpers
// =============================================================================

@(private = "file", require_results)
_is_report_markdown_filename :: proc "contextless" (name: string) -> bool {
	if len(name) < 4 {
		return false
	}
	if name[0] == '.' || name[0] == '_' || name == TEMPLATE_FILENAME {
		return false
	}
	return name[len(name) - 3:] == ".md"
}

@(private = "file", require_results)
_parse_leading_uint :: proc "contextless" (s: string) -> (i64, bool) {
	val: i64 = 0
	digits := 0
	for i in 0 ..< len(s) {
		c := s[i]
		if c < '0' || c > '9' {
			break
		}
		if digits >= 9 {
			break
		}
		val = val * 10 + i64(c - '0')
		digits += 1
	}
	if digits == 0 {
		return 0, false
	}
	return val, true
}

@(private = "package", require_results)
_parse_exact_uint :: proc "contextless" (s: string) -> (i64, bool) {
	if len(s) == 0 || len(s) > 9 {
		return 0, false
	}
	val: i64 = 0
	for i in 0 ..< len(s) {
		c := s[i]
		if c < '0' || c > '9' {
			return 0, false
		}
		val = val * 10 + i64(c - '0')
	}
	return val, true
}
