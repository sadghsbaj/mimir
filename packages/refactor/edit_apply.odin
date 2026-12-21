#+vet explicit-allocators
package mimir_refactor

import "core:io"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "mimir:arena"
import "mimir:diag"
import "mimir:parser"
import "mimir:source"
import sp "mimir:span"
import css_parser "mimir_css:parser"
import ir "mimir_fmt:ir"
import astro "../astro"
import svelte "../svelte"
import workspace "../workspace"

// =============================================================================
// Byte-Span Edit Validation, Descending Sort & In-Memory Application
// =============================================================================

// Validate, sort in descending byte order, reject overlapping or out-of-bounds spans,
// and apply `edits` in memory to `old_text`. Caller owns the returned `new_text`.
@(require_results)
apply_text_edits :: proc(
	old_text: string,
	edits: []Text_Edit,
	alloc: mem.Allocator,
) -> (
	new_text: string,
	err: Refactor_Error,
) {
	if len(edits) == 0 {
		cloned, c_err := strings.clone(old_text, alloc)
		if c_err != .None {
			return "", .OOM
		}
		return cloned, .None
	}

	text_len := u64(len(old_text))
	sorted, s_err := make([]Text_Edit, len(edits), alloc)
	if s_err != .None {
		return "", .OOM
	}
	defer delete(sorted, alloc)

	for e, i in edits {
		if e.byte_start > e.byte_end || u64(e.byte_end) > text_len {
			return "", .Edit_Out_Of_Bounds
		}
		sorted[i] = e
	}

	// Sort in descending byte order (`byte_start` desc, then `byte_end` desc).
	slice.sort_by(sorted, proc(a, b: Text_Edit) -> bool {
		if a.byte_start != b.byte_start {
			return a.byte_start > b.byte_start
		}
		return a.byte_end > b.byte_end
	})

	// Reject any overlapping or duplicate-position edits.
	// In descending order, `prev` has `prev.byte_start >= curr.byte_start`.
	// Overlap occurs whenever `curr.byte_end > prev.byte_start` OR both are identical spans.
	for i in 1 ..< len(sorted) {
		prev := sorted[i - 1]
		curr := sorted[i]
		if curr.byte_end > prev.byte_start {
			return "", .Edit_Overlap
		}
		if curr.byte_start == prev.byte_start && curr.byte_end == prev.byte_end {
			return "", .Edit_Overlap
		}
	}

	// Compute exact output length and splice cleanly in one allocation.
	// Reverse-iterating `sorted` visits edits in strictly ascending byte order.
	out_len := len(old_text)
	for e in sorted {
		span_len := int(e.byte_end - e.byte_start)
		out_len = out_len - span_len + len(e.new_text)
	}

	buf, b_err := make([]u8, out_len, alloc)
	if b_err != .None {
		return "", .OOM
	}

	src_cursor := 0
	dst_cursor := 0
	for i := len(sorted) - 1; i >= 0; i -= 1 {
		e := sorted[i]
		es := int(e.byte_start)
		ee := int(e.byte_end)
		if es > src_cursor {
			n := es - src_cursor
			copy(buf[dst_cursor:dst_cursor + n], old_text[src_cursor:es])
			dst_cursor += n
		}
		if len(e.new_text) > 0 {
			copy(buf[dst_cursor:dst_cursor + len(e.new_text)], e.new_text)
			dst_cursor += len(e.new_text)
		}
		src_cursor = ee
	}
	if src_cursor < len(old_text) {
		n := len(old_text) - src_cursor
		copy(buf[dst_cursor:dst_cursor + n], old_text[src_cursor:])
		dst_cursor += n
	}

	return string(buf[:dst_cursor]), .None
}

// =============================================================================
// Mandatory In-Memory Pre-Write Syntax Verification
// =============================================================================

// Re-parse `old_text` and `new_text` with Mimir's real dialect parser and assert that
// ZERO new syntax errors were introduced by the refactoring edits.
@(require_results)
verify_buffer_syntax :: proc(
	rel_path: string,
	old_text: string,
	new_text: string,
	kind: workspace.File_Kind,
	alloc: mem.Allocator,
) -> (
	ok: bool,
	detail: string,
) {
	if !_kind_supports_parse_verify(kind) {
		return true, ""
	}

	old_errs, old_first, old_ok := _count_syntax_errors(rel_path, old_text, kind, alloc)
	if len(old_first) > 0 {
		delete(old_first, alloc)
	}
	if !old_ok {
		msg, _ := strings.clone("internal OOM during pre-write syntax verification", alloc)
		return false, msg
	}

	new_errs, new_first, new_ok := _count_syntax_errors(rel_path, new_text, kind, alloc)
	if !new_ok {
		if len(new_first) > 0 {
			delete(new_first, alloc)
		}
		msg, _ := strings.clone("internal OOM during pre-write syntax verification", alloc)
		return false, msg
	}

	if new_errs > old_errs {
		sb: strings.Builder
		strings.builder_init(&sb, alloc)
		strings.write_string(&sb, "pre-write verification failed for '")
		strings.write_string(&sb, rel_path)
		strings.write_string(&sb, "': edit introduced syntax error")
		if len(new_first) > 0 {
			strings.write_string(&sb, " (")
			strings.write_string(&sb, new_first)
			strings.write_byte(&sb, ')')
			delete(new_first, alloc)
		}
		return false, strings.to_string(sb)
	}

	if len(new_first) > 0 {
		delete(new_first, alloc)
	}
	return true, ""
}

@(private = "file", require_results)
_kind_supports_parse_verify :: proc "contextless" (kind: workspace.File_Kind) -> bool {
	#partial switch kind {
	case .JS, .MJS, .CJS, .JSX, .TS, .MTS, .CTS, .TSX, .D_TS, .Svelte, .Astro, .CSS:
		return true
	}
	return false
}

@(private = "package", require_results)
_source_descriptor_for_kind :: proc "contextless" (kind: workspace.File_Kind) -> source.Source_Descriptor {
	#partial switch kind {
	case .JS, .MJS:
		return source.descriptor_js(.Unambiguous)
	case .CJS:
		return source.descriptor_js(.CommonJS)
	case .JSX:
		return source.descriptor_jsx(.Unambiguous)
	case .TS, .MTS:
		return source.descriptor_ts(.Unambiguous)
	case .CTS:
		return source.descriptor_ts(.CommonJS)
	case .TSX:
		return source.descriptor_tsx(.Unambiguous)
	case .D_TS:
		return source.descriptor_dts(.Module)
	}
	return source.descriptor_ts(.Unambiguous)
}

@(private = "file", require_results)
_count_syntax_errors :: proc(
	rel_path: string,
	text: string,
	kind: workspace.File_Kind,
	alloc: mem.Allocator,
) -> (
	err_count: int,
	first_msg: string,
	ok: bool,
) {
	scratch: arena.Arena
	if a_err := arena.init(&scratch, {mode = .Growing_VM, reserve_size = 2 * mem.Megabyte}); a_err != nil {
		return 0, "", false
	}
	defer arena.destroy(&scratch)
	salloc := arena.allocator(&scratch)

	bag: diag.Diag_Bag
	if b_err := diag.bag_init(&bag, diag.Bag_Options{}, salloc); b_err != .None {
		return 0, "", false
	}

	has_err := false
	#partial switch kind {
	case .JS, .MJS, .CJS, .JSX, .TS, .MTS, .CTS, .TSX, .D_TS:
		desc := _source_descriptor_for_kind(kind)
		sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, rel_path, text, desc)
		if sf_err != nil {
			return 1, "", true
		}
		res := parser.parse(&scratch, &sf, &bag, parser.Parse_Options{
			recovery_mode      = .Sync_Statements,
			skip_module_record = true,
		})
		has_err = res.has_errors

	case .Svelte:
		sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, rel_path, text, {})
		if sf_err != nil {
			return 1, "", true
		}
		res := svelte.parse(&scratch, &sf, &bag, svelte.SVELTE_OPTIONS_DEFAULT)
		has_err = res.has_errors

	case .Astro:
		sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, rel_path, text, {})
		if sf_err != nil {
			return 1, "", true
		}
		res := astro.parse(&scratch, &sf, &bag, astro.ASTRO_OPTIONS_DEFAULT)
		has_err = res.has_errors

	case .CSS:
		sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, rel_path, text, {})
		if sf_err != nil {
			return 1, "", true
		}
		res := css_parser.parse(&scratch, &sf, &bag, {})
		has_err = res.has_errors
	}

	cnt := 0
	first := ""
	for d in bag.items {
		if d.severity == .Error {
			if cnt == 0 && len(d.tag) > 0 {
				first = d.tag
			}
			cnt += 1
		}
	}
	if cnt == 0 && has_err {
		cnt = 1
	}

	owned_first := ""
	if len(first) > 0 {
		cloned, c_err := strings.clone(first, alloc)
		if c_err == .None {
			owned_first = cloned
		}
	}
	return cnt, owned_first, true
}

// =============================================================================
// Unified Diff Helpers
// =============================================================================

// Write a deterministic unified diff (`--- a/<path>`, `+++ b/<path>`, `@@ ... @@` hunks).
@(require_results)
write_refactor_unified_diff :: proc(
	w: io.Writer,
	path: string,
	old_text: string,
	new_text: string,
	alloc: mem.Allocator,
) -> io.Error {
	return ir.write_unified_diff(w, path, old_text, new_text, alloc)
}

// Write a unified diff for a moved file (`--- a/<old_path>`, `+++ b/<new_path>`).
// When content is unchanged, writes nothing; callers print the move header line separately.
@(require_results)
write_refactor_moved_diff :: proc(
	w: io.Writer,
	old_path: string,
	new_path: string,
	old_text: string,
	new_text: string,
	alloc: mem.Allocator,
) -> io.Error {
	if old_text == new_text {
		return .None
	}
	sb: strings.Builder
	strings.builder_init(&sb, alloc)
	defer strings.builder_destroy(&sb)

	if err := ir.write_unified_diff(strings.to_writer(&sb), new_path, old_text, new_text, alloc); err != .None {
		return err
	}
	rendered := strings.to_string(sb)
	// Replace leading `--- a/<new_path>\n` with `--- a/<old_path>\n` to display the move clearly.
	prefix_sb: strings.Builder
	strings.builder_init(&prefix_sb, alloc)
	defer strings.builder_destroy(&prefix_sb)
	strings.write_string(&prefix_sb, "--- a/")
	strings.write_string(&prefix_sb, new_path)
	strings.write_byte(&prefix_sb, '\n')
	old_header := strings.to_string(prefix_sb)

	if strings.has_prefix(rendered, old_header) {
		if _, err := io.write_string(w, "--- a/"); err != .None {
			return err
		}
		if _, err := io.write_string(w, old_path); err != .None {
			return err
		}
		if err := io.write_byte(w, '\n'); err != .None {
			return err
		}
		_, err := io.write_string(w, rendered[len(old_header):])
		return err
	}
	_, err := io.write_string(w, rendered)
	return err
}

// =============================================================================
// Atomic Symlink-Safe File Write & Multi-File Commit with Rollback
// =============================================================================

@(private = "file", require_results)
_write_all_os_file :: proc(f: ^os.File, data: []u8) -> bool {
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

// Resolve symlink chains up to MAX_SYMLINK_HOPS so atomic writes preserve symlinks
// by updating their target file rather than replacing the symlink entry itself.
@(private = "package", require_results)
_resolve_symlink_target :: proc(
	path: string,
	alloc: mem.Allocator,
) -> (
	resolved: string,
	owned: bool,
	err: os.Error,
) {
	cur := path
	cur_owned := false

	for _ in 0 ..< MAX_SYMLINK_HOPS {
		fi, st_err := os.stat_do_not_follow_links(cur, alloc)
		if st_err != nil {
			if st_err == .Not_Exist {
				return cur, cur_owned, nil
			}
			if cur_owned {
				delete(cur, alloc)
			}
			return "", false, st_err
		}
		is_link := fi.type == .Symlink
		os.file_info_delete(fi, alloc)
		if !is_link {
			return cur, cur_owned, nil
		}

		target, rl_err := os.read_link(cur, alloc)
		if rl_err != nil {
			if cur_owned {
				delete(cur, alloc)
			}
			return "", false, rl_err
		}

		next := target
		if !os.is_absolute_path(target) {
			parent := os.dir(cur)
			if len(parent) > 0 {
				joined, j_err := os.join_path({parent, target}, alloc)
				delete(target, alloc)
				if j_err != .None {
					if cur_owned {
						delete(cur, alloc)
					}
					return "", false, .Unknown
				}
				next = joined
			}
		}

		if cur_owned {
			delete(cur, alloc)
		}
		cur = next
		cur_owned = true
	}

	if cur_owned {
		delete(cur, alloc)
	}
	return "", false, .Unknown
}

// Atomically write `content` to `dst_path` via sibling temp file + `os.rename`.
// Symlink-safe: resolves existing symlink chains so symlinks remain intact.
// Preserves file permissions and removes temp files on any failure.
@(require_results)
atomic_write_file :: proc(
	dst_path: string,
	content: string,
	alloc: mem.Allocator,
	default_perm: os.Permissions = os.Permissions_Read_All + {.Write_User},
) -> os.Error {
	real_dst, dst_owned, link_err := _resolve_symlink_target(dst_path, alloc)
	if link_err != nil {
		return link_err
	}
	defer if dst_owned {
		delete(real_dst, alloc)
	}

	perm := default_perm
	if fi, st_err := os.stat(real_dst, alloc); st_err == nil {
		perm = fi.mode
		os.file_info_delete(fi, alloc)
	}

	parent := os.dir(real_dst)
	if len(parent) == 0 {
		parent = "."
	}

	tmp_file, create_err := os.create_temp_file(parent, ".mimir-refactor-*.tmp")
	if create_err != nil {
		return create_err
	}

	tmp_path, clone_err := strings.clone(os.name(tmp_file), alloc)
	if clone_err != .None {
		_ = os.remove(os.name(tmp_file))
		_ = os.close(tmp_file)
		return .Unknown
	}
	defer delete(tmp_path, alloc)

	write_ok := _write_all_os_file(tmp_file, transmute([]u8)content)
	if write_ok {
		_ = os.fchange_mode(tmp_file, perm)
	}
	close_err := os.close(tmp_file)
	if !write_ok || close_err != nil {
		_ = os.remove(tmp_path)
		return close_err if close_err != nil else .Unknown
	}

	if ren_err := os.rename(tmp_path, real_dst); ren_err != nil {
		_ = os.remove(tmp_path)
		return ren_err
	}
	return nil
}

// Atomically commit a file move (`src_abs` -> `dst_abs` with `moved_new_text`) and all
// modified importer files (`importers`). On ANY I/O failure mid-commit, rolls back every
// modified file from its in-memory `old_text` backup and removes any newly created `dst_abs`.
@(require_results)
commit_move_atomic :: proc(
	src_abs: string,
	dst_abs: string,
	moved_new_text: string,
	importers: []File_Edit_Plan,
	alloc: mem.Allocator,
) -> (
	err: Refactor_Error,
	rollback_done: bool,
	detail: string,
) {
	// Capture source permissions so the moved file preserves executable/mode bits.
	src_perm := os.Permissions_Read_All + {.Write_User}
	if fi, st_err := os.stat(src_abs, alloc); st_err == nil {
		src_perm = fi.mode
		os.file_info_delete(fi, alloc)
	}

	// 1. Ensure destination parent directory exists.
	dst_parent := os.dir(dst_abs)
	if len(dst_parent) > 0 && !os.is_directory(dst_parent) {
		if mk_err := os.make_directory_all(dst_parent); mk_err != nil {
			msg, _ := strings.concatenate({"failed to create destination directory: ", os.error_string(mk_err)}, alloc)
			return .IO_Error, false, msg
		}
	}

	// 2. Final non-overwrite guard right before creating destination.
	if fi, st_err := os.stat_do_not_follow_links(dst_abs, alloc); st_err == nil {
		os.file_info_delete(fi, alloc)
		msg, _ := strings.clone("destination file appeared before commit; refusing to overwrite", alloc)
		return .Dest_Exists, false, msg
	}

	// 3. Write destination file atomically.
	if w_err := atomic_write_file(dst_abs, moved_new_text, alloc, src_perm); w_err != nil {
		msg, _ := strings.concatenate({"failed to write destination file: ", os.error_string(w_err)}, alloc)
		return .IO_Error, false, msg
	}

	// 4. Write all modified importers atomically, tracking how many succeeded for rollback.
	written_count := 0
	for &plan in importers {
		if plan.is_moved {
			continue
		}
		if w_err := atomic_write_file(plan.abs_path, plan.new_text, alloc); w_err != nil {
			// Roll back every importer written so far and remove newly created destination.
			_rollback_importers(importers, written_count, alloc)
			_ = os.remove(dst_abs)
			msg, _ := strings.concatenate({"failed to update importer '", plan.rel_path, "': ", os.error_string(w_err), " (rolled back)"}, alloc)
			return .IO_Error, true, msg
		}
		written_count += 1
	}

	// 5. Remove original source file only AFTER destination and all importers are safely on disk.
	if rm_err := os.remove(src_abs); rm_err != nil {
		// Roll back all importers and remove destination while source remains intact.
		_rollback_importers(importers, written_count, alloc)
		_ = os.remove(dst_abs)
		msg, _ := strings.concatenate({"failed to remove source file: ", os.error_string(rm_err), " (rolled back)"}, alloc)
		return .IO_Error, true, msg
	}

	return .None, false, ""
}

// Atomically commit in-place multi-file edits (reusable by `rename` and other refactorings).
// On ANY I/O failure mid-commit, rolls back every previously written file from its `old_text` backup.
@(require_results)
commit_edits_atomic :: proc(
	plans: []File_Edit_Plan,
	alloc: mem.Allocator,
) -> (
	err: Refactor_Error,
	rollback_done: bool,
	detail: string,
) {
	written_count := 0
	for &plan in plans {
		if w_err := atomic_write_file(plan.abs_path, plan.new_text, alloc); w_err != nil {
			_rollback_importers(plans, written_count, alloc)
			msg, _ := strings.concatenate({"failed to update file '", plan.rel_path, "': ", os.error_string(w_err), " (rolled back)"}, alloc)
			return .IO_Error, true, msg
		}
		written_count += 1
	}
	return .None, false, ""
}

@(private = "file")
_rollback_importers :: proc(plans: []File_Edit_Plan, written_count: int, alloc: mem.Allocator) {
	restored := 0
	for &plan in plans {
		if plan.is_moved {
			continue
		}
		if restored >= written_count {
			break
		}
		_ = atomic_write_file(plan.abs_path, plan.old_text, alloc)
		restored += 1
	}
}
