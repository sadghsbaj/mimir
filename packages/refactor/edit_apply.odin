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
import mimir_fmt "mimir_fmt:."
import ir "mimir_fmt:ir"
import fmt_js "mimir_fmt:js"
import fmt_order "mimir_fmt:order"
import astro "../astro"
import config "../config"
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

// Re-parse `old_text` and `new_text` with Mimir's real dialect parser.
// Refuses files with pre-existing syntax errors (preventing blind edits under Fail_Fast
// embedded parsers unless `--no-verify` is explicitly passed) and asserts ZERO syntax
// errors in the rewritten `new_text`.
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
	if !old_ok {
		if len(old_first) > 0 {
			delete(old_first, alloc)
		}
		msg, _ := strings.clone("internal OOM during pre-write syntax verification", alloc)
		return false, msg
	}

	if old_errs > 0 {
		sb: strings.Builder
		strings.builder_init(&sb, alloc)
		strings.write_string(&sb, "pre-write verification refused for '")
		strings.write_string(&sb, rel_path)
		strings.write_string(&sb, "': file already contains syntax error(s)")
		if len(old_first) > 0 {
			strings.write_string(&sb, " (")
			strings.write_string(&sb, old_first)
			strings.write_byte(&sb, ')')
			delete(old_first, alloc)
		}
		strings.write_string(&sb, "; fix syntax or pass --no-verify")
		return false, strings.to_string(sb)
	}
	if len(old_first) > 0 {
		delete(old_first, alloc)
	}

	new_errs, new_first, new_ok := _count_syntax_errors(rel_path, new_text, kind, alloc)
	if !new_ok {
		if len(new_first) > 0 {
			delete(new_first, alloc)
		}
		msg, _ := strings.clone("internal OOM during pre-write syntax verification", alloc)
		return false, msg
	}

	if new_errs > 0 {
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
		if !has_err && res.doc != nil {
			if res.doc.module_script != nil && res.doc.module_script.parse.has_errors {
				has_err = true
			}
			if res.doc.instance_script != nil && res.doc.instance_script.parse.has_errors {
				has_err = true
			}
			if res.doc.style != nil && res.doc.style.parse.has_errors {
				has_err = true
			}
		}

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
// In-Process Post-Edit Workspace Formatting (`[fmt]` + Overrides + Order Files)
// =============================================================================

@(private = "file")
_Refactor_Css_Order_Entry :: struct {
	rel_path: string,
	cfg:      fmt_order.Css_Order_Config,
}

@(private = "file")
_Refactor_Import_Order_Entry :: struct {
	rel_path: string,
	cfg:      fmt_js.Import_Order_Config,
}

@(private = "package")
_Refactor_Fmt_Session :: struct {
	enabled:       bool,
	cfg:           ^config.Config,
	base_opts:     ir.Format_Options,
	css_orders:    [dynamic]_Refactor_Css_Order_Entry,
	import_orders: [dynamic]_Refactor_Import_Order_Entry,
	alloc:         mem.Allocator,
}

@(private = "file", require_results)
_refactor_str_in_slice :: proc "contextless" (list: []string, target: string) -> bool {
	for s in list {
		if s == target {
			return true
		}
	}
	return false
}

// Initializes an in-process formatter session bound to the workspace's `mimir.toml` `[fmt]`
// configuration (including `[overrides.fmt]`, `css_order`, and `import_order`).
// No-op (zero allocations) when `cfg == nil || !cfg.has_fmt`.
@(private = "package", require_results)
_refactor_fmt_session_init :: proc(cfg: ^config.Config, alloc: mem.Allocator) -> _Refactor_Fmt_Session {
	if cfg == nil || !cfg.has_fmt {
		return {}
	}
	sess := _Refactor_Fmt_Session{
		enabled   = true,
		cfg       = cfg,
		base_opts = mimir_fmt.options_from_config(cfg.fmt),
		alloc     = alloc,
	}

	if len(cfg.project_root) == 0 {
		return sess
	}

	css_paths := make([dynamic]string, 0, 2, alloc)
	defer delete(css_paths)
	imp_paths := make([dynamic]string, 0, 2, alloc)
	defer delete(imp_paths)

	if len(cfg.fmt.css_order) > 0 {
		_, _ = append(&css_paths, cfg.fmt.css_order)
	}
	if len(cfg.fmt.import_order) > 0 {
		_, _ = append(&imp_paths, cfg.fmt.import_order)
	}
	for rule in cfg.overrides {
		if !rule.has_fmt {
			continue
		}
		if rule.fmt.has_css_order && len(rule.fmt.css_order) > 0 && !_refactor_str_in_slice(css_paths[:], rule.fmt.css_order) {
			_, _ = append(&css_paths, rule.fmt.css_order)
		}
		if rule.fmt.has_import_order && len(rule.fmt.import_order) > 0 && !_refactor_str_in_slice(imp_paths[:], rule.fmt.import_order) {
			_, _ = append(&imp_paths, rule.fmt.import_order)
		}
	}

	if len(css_paths) > 0 {
		if list, err := make([dynamic]_Refactor_Css_Order_Entry, 0, len(css_paths), alloc); err == .None {
			sess.css_orders = list
			for rel in css_paths {
				abs_p, j_err := os.join_path({cfg.project_root, rel}, alloc)
				if j_err != nil {
					continue
				}
				raw, r_err := os.read_entire_file(abs_p, alloc)
				delete(abs_p, alloc)
				if r_err != nil {
					continue
				}
				css_cfg, bag, sf, ok := fmt_order.parse_css_order(rel, string(raw), alloc)
				diag.bag_destroy(&bag)
				source.destroy(&sf)
				delete(raw, alloc)
				if !ok {
					fmt_order.css_order_destroy(&css_cfg)
					continue
				}
				if _, a_err := append(&sess.css_orders, _Refactor_Css_Order_Entry{rel_path = rel, cfg = css_cfg}); a_err != .None {
					fmt_order.css_order_destroy(&css_cfg)
				}
			}
		}
	}

	if len(imp_paths) > 0 {
		if list, err := make([dynamic]_Refactor_Import_Order_Entry, 0, len(imp_paths), alloc); err == .None {
			sess.import_orders = list
			for rel in imp_paths {
				abs_p, j_err := os.join_path({cfg.project_root, rel}, alloc)
				if j_err != nil {
					continue
				}
				raw, r_err := os.read_entire_file(abs_p, alloc)
				delete(abs_p, alloc)
				if r_err != nil {
					continue
				}
				imp_cfg, bag, sf, ok := fmt_js.parse_import_order(rel, string(raw), alloc)
				diag.bag_destroy(&bag)
				source.destroy(&sf)
				delete(raw, alloc)
				if !ok {
					fmt_js.import_order_destroy(&imp_cfg)
					continue
				}
				if _, a_err := append(&sess.import_orders, _Refactor_Import_Order_Entry{rel_path = rel, cfg = imp_cfg}); a_err != .None {
					fmt_js.import_order_destroy(&imp_cfg)
				}
			}
		}
	}

	return sess
}

@(private = "package")
_refactor_fmt_session_destroy :: proc(sess: ^_Refactor_Fmt_Session) {
	if sess == nil {
		return
	}
	for &e in sess.css_orders {
		fmt_order.css_order_destroy(&e.cfg)
	}
	delete(sess.css_orders)
	for &e in sess.import_orders {
		fmt_js.import_order_destroy(&e.cfg)
	}
	delete(sess.import_orders)
	sess^ = {}
}

@(private = "file", require_results)
_refactor_fmt_lookup_css_order :: proc(sess: ^_Refactor_Fmt_Session, rel: string) -> ^fmt_order.Css_Order_Config {
	if sess == nil || len(rel) == 0 {
		return nil
	}
	for i in 0 ..< len(sess.css_orders) {
		if sess.css_orders[i].rel_path == rel {
			return &sess.css_orders[i].cfg
		}
	}
	return nil
}

@(private = "file", require_results)
_refactor_fmt_lookup_import_order :: proc(sess: ^_Refactor_Fmt_Session, rel: string) -> ^fmt_js.Import_Order_Config {
	if sess == nil || len(rel) == 0 {
		return nil
	}
	for i in 0 ..< len(sess.import_orders) {
		if sess.import_orders[i].rel_path == rel {
			return &sess.import_orders[i].cfg
		}
	}
	return nil
}

// Formats an in-memory modified buffer with Mimir's formatter using the workspace `[fmt]`
// configuration. Returns `(formatted, true)` (caller owns `formatted` on `alloc`) only when
// formatting succeeded, changed the buffer, and introduces zero syntax errors; otherwise
// returns `(text, false)` without leaking.
@(private = "package", require_results)
_refactor_format_buffer_if_enabled :: proc(
	sess: ^_Refactor_Fmt_Session,
	rel_path: string,
	text: string,
	kind: workspace.File_Kind,
	alloc: mem.Allocator,
) -> (
	formatted: string,
	did_format: bool,
) {
	if sess == nil || !sess.enabled || sess.cfg == nil || !mimir_fmt.is_formattable_kind(kind) {
		return text, false
	}

	eff_opts := mimir_fmt.apply_config_overrides(sess.base_opts, rel_path, sess.cfg.overrides)
	css_path, imp_path := mimir_fmt.resolve_order_paths(sess.cfg.fmt, rel_path, sess.cfg.overrides)
	css_ord := _refactor_fmt_lookup_css_order(sess, css_path)
	imp_ord := _refactor_fmt_lookup_import_order(sess, imp_path)

	fres := mimir_fmt.format_source(
		text,
		kind,
		eff_opts,
		nil,
		nil,
		sp.SOURCE_ID_FIRST,
		alloc,
		nil,
		css_ord,
		imp_ord,
	)
	if !fres.ok || len(fres.output) == 0 {
		if len(fres.output) > 0 {
			delete(fres.output, alloc)
		}
		return text, false
	}
	if fres.output == text {
		delete(fres.output, alloc)
		return text, false
	}

	// Guard cleanly: never keep formatted output if formatting introduced a syntax error.
	if _kind_supports_parse_verify(kind) {
		errs, first_msg, v_ok := _count_syntax_errors(rel_path, fres.output, kind, alloc)
		if len(first_msg) > 0 {
			delete(first_msg, alloc)
		}
		if !v_ok || errs > 0 {
			delete(fres.output, alloc)
			return text, false
		}
	}

	return fres.output, true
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
// Symlink-Safe Path Canonicalization & Root Confinement Helpers
// =============================================================================

// Symlink-aware absolute path canonicalizer (handles non-existent leaf/subdirs cleanly).
@(private = "package", require_results)
_canonicalize_abs_path :: proc(abs_path: string, alloc: mem.Allocator) -> (string, bool) {
	if len(abs_path) == 0 {
		return "", false
	}

	drive := ""
	rest := abs_path
	if len(rest) >= 2 && rest[1] == ':' {
		drive = rest[:2]
		rest = rest[2:]
	}
	has_leading_slash := len(rest) > 0 && (rest[0] == '/' || rest[0] == '\\')

	pending, p_err := make([dynamic]string, 0, 16, alloc)
	if p_err != .None {
		return "", false
	}
	defer delete(pending)

	if !_split_path_segments(rest, &pending) {
		return "", false
	}

	resolved_segs, r_err := make([dynamic]string, 0, 16, alloc)
	if r_err != .None {
		return "", false
	}
	defer delete(resolved_segs)

	owned_bufs, o_err := make([dynamic]string, 0, 4, alloc)
	if o_err != .None {
		return "", false
	}
	defer {
		for s in owned_bufs {
			delete(s, alloc)
		}
		delete(owned_bufs)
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
		if fi, st_err := os.stat_do_not_follow_links(cand, alloc); st_err == nil {
			is_link := fi.type == .Symlink
			os.file_info_delete(fi, alloc)
			if is_link {
				hops += 1
				if hops > MAX_SYMLINK_HOPS {
					delete(cand, alloc)
					return "", false
				}
				link_target, rl_err := os.read_link(cand, alloc)
				delete(cand, alloc)
				if rl_err != nil {
					return "", false
				}
				if _, ob_err := append(&owned_bufs, link_target); ob_err != .None {
					delete(link_target, alloc)
					return "", false
				}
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

@(private = "package", require_results)
_split_path_segments :: proc(path: string, out: ^[dynamic]string) -> bool {
	start := 0
	for i := 0; i <= len(path); i += 1 {
		if i == len(path) || path[i] == '/' || path[i] == '\\' {
			if i > start {
				if _, err := append(out, path[start:i]); err != .None {
					return false
				}
			}
			start = i + 1
		}
	}
	return true
}

@(private = "package", require_results)
_join_canon_path :: proc(drive: string, leading_slash: bool, segs: []string, alloc: mem.Allocator) -> (string, bool) {
	sb: strings.Builder
	strings.builder_init(&sb, alloc)
	if len(drive) > 0 {
		strings.write_string(&sb, drive)
	}
	if leading_slash {
		strings.write_byte(&sb, '/')
	}
	for s, i in segs {
		if i > 0 {
			strings.write_byte(&sb, '/')
		}
		strings.write_string(&sb, s)
	}
	return strings.to_string(sb), true
}

@(private = "package", require_results)
_rel_from_canon_root :: proc(
	canon_cand: string,
	canon_root: string,
	alloc: mem.Allocator,
) -> (
	rel: string,
	inside: bool,
	ok: bool,
) {
	if canon_cand == canon_root {
		return "", true, true
	}
	if len(canon_cand) > len(canon_root) && strings.has_prefix(canon_cand, canon_root) {
		if canon_root == "/" {
			cloned, c_err := strings.clone(canon_cand[1:], alloc)
			if c_err != .None {
				return "", false, false
			}
			return cloned, true, true
		}
		if canon_cand[len(canon_root)] == '/' {
			cloned, c_err := strings.clone(canon_cand[len(canon_root) + 1:], alloc)
			if c_err != .None {
				return "", false, false
			}
			return cloned, true, true
		}
	}
	return "", false, true
}

@(private = "file", require_results)
_path_is_confined_to_root :: proc(path: string, canon_root: string, alloc: mem.Allocator) -> bool {
	if len(canon_root) == 0 {
		return true
	}
	canon, c_ok := _canonicalize_abs_path(path, alloc)
	if !c_ok {
		return false
	}
	defer delete(canon, alloc)
	rel, inside, r_ok := _rel_from_canon_root(canon, canon_root, alloc)
	if len(rel) > 0 {
		delete(rel, alloc)
	}
	return r_ok && inside && len(rel) > 0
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
// Symlink-safe: resolves existing symlink chains so symlinks remain intact, and when
// `canon_root` is non-empty verifies the canonical target remains strictly inside `canon_root`.
// Preserves file permissions and removes temp files on any failure.
@(require_results)
atomic_write_file :: proc(
	dst_path: string,
	content: string,
	alloc: mem.Allocator,
	default_perm: os.Permissions = os.Permissions_Read_All + {.Write_User},
	canon_root: string = "",
) -> os.Error {
	real_dst, dst_owned, link_err := _resolve_symlink_target(dst_path, alloc)
	if link_err != nil {
		return link_err
	}
	defer if dst_owned {
		delete(real_dst, alloc)
	}

	if len(canon_root) > 0 && !_path_is_confined_to_root(real_dst, canon_root, alloc) {
		return .Permission_Denied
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

// Collect directories from `dst_parent` upward that do NOT yet exist so rollback
// can remove newly created empty directories bottom-up without touching pre-existing dirs.
@(private = "file", require_results)
_collect_missing_parent_dirs :: proc(dst_parent: string, alloc: mem.Allocator) -> ([dynamic]string, bool) {
	dirs, err := make([dynamic]string, 0, 4, alloc)
	if err != .None {
		return dirs, false
	}
	cur := dst_parent
	for len(cur) > 0 && cur != "/" && cur != "." {
		if os.exists(cur) {
			break
		}
		cloned, c_err := strings.clone(cur, alloc)
		if c_err != .None {
			for d in dirs {
				delete(d, alloc)
			}
			delete(dirs)
			return {}, false
		}
		if _, a_err := append(&dirs, cloned); a_err != .None {
			delete(cloned, alloc)
			for d in dirs {
				delete(d, alloc)
			}
			delete(dirs)
			return {}, false
		}
		parent := os.dir(cur)
		if parent == cur {
			break
		}
		cur = parent
	}
	return dirs, true
}

@(private = "file")
_remove_created_empty_dirs :: proc(created_dirs: []string) {
	// `created_dirs` is ordered deepest-first (`dst_parent`, then parent, ...), so removing in
	// forward order cleans newly created empty directories bottom-up!
	for dir in created_dirs {
		if rm_err := os.remove(dir); rm_err != nil {
			break
		}
	}
}

// Atomically commit a file move (`src_abs` -> `dst_abs` with `moved_new_text`) and all
// modified importer files (`importers`). On ANY I/O failure mid-commit, rolls back every
// modified file from its in-memory `old_text` backup, removes any newly created `dst_abs`,
// and cleans up newly created empty destination parent directories bottom-up.
@(require_results)
commit_move_atomic :: proc(
	src_abs: string,
	dst_abs: string,
	moved_new_text: string,
	importers: []File_Edit_Plan,
	alloc: mem.Allocator,
	canon_root: string = "",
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

	// 1. Track missing ancestor dirs and create destination parent directory if needed.
	dst_parent := os.dir(dst_abs)
	created_dirs, cd_ok := _collect_missing_parent_dirs(dst_parent, alloc)
	if !cd_ok {
		return .OOM, false, ""
	}
	defer {
		for d in created_dirs {
			delete(d, alloc)
		}
		delete(created_dirs)
	}

	if len(dst_parent) > 0 && !os.is_directory(dst_parent) {
		if mk_err := os.make_directory_all(dst_parent); mk_err != nil {
			_remove_created_empty_dirs(created_dirs[:])
			msg, _ := strings.concatenate({"failed to create destination directory: ", os.error_string(mk_err)}, alloc)
			return .IO_Error, false, msg
		}
	}

	// 2. Final non-overwrite guard right before creating destination.
	if fi, st_err := os.stat_do_not_follow_links(dst_abs, alloc); st_err == nil {
		os.file_info_delete(fi, alloc)
		_remove_created_empty_dirs(created_dirs[:])
		msg, _ := strings.clone("destination file appeared before commit; refusing to overwrite", alloc)
		return .Dest_Exists, false, msg
	}

	// 3. Write destination file atomically.
	if w_err := atomic_write_file(dst_abs, moved_new_text, alloc, src_perm, canon_root); w_err != nil {
		_remove_created_empty_dirs(created_dirs[:])
		msg, _ := strings.concatenate({"failed to write destination file: ", os.error_string(w_err)}, alloc)
		return .IO_Error, len(created_dirs) > 0, msg
	}

	// 4. Write all modified importers atomically, tracking how many succeeded for rollback.
	written_count := 0
	for &plan in importers {
		if plan.is_moved {
			continue
		}
		if w_err := atomic_write_file(plan.abs_path, plan.new_text, alloc, os.Permissions_Read_All + {.Write_User}, canon_root); w_err != nil {
			// Roll back every importer written so far, remove dst, and remove newly created empty dirs.
			_rollback_importers(importers, written_count, true, canon_root, alloc)
			_ = os.remove(dst_abs)
			_remove_created_empty_dirs(created_dirs[:])
			msg, _ := strings.concatenate({"failed to update importer '", plan.rel_path, "': ", os.error_string(w_err), " (rolled back)"}, alloc)
			return .IO_Error, true, msg
		}
		written_count += 1
	}

	// 5. Remove original source file only AFTER destination and all importers are safely on disk.
	if rm_err := os.remove(src_abs); rm_err != nil {
		// Roll back all importers, remove destination, and remove newly created empty dirs while source stays intact.
		_rollback_importers(importers, written_count, true, canon_root, alloc)
		_ = os.remove(dst_abs)
		_remove_created_empty_dirs(created_dirs[:])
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
	canon_root: string = "",
) -> (
	err: Refactor_Error,
	rollback_done: bool,
	detail: string,
) {
	written_count := 0
	for &plan in plans {
		if w_err := atomic_write_file(plan.abs_path, plan.new_text, alloc, os.Permissions_Read_All + {.Write_User}, canon_root); w_err != nil {
			_rollback_importers(plans, written_count, false, canon_root, alloc)
			msg, _ := strings.concatenate({"failed to update file '", plan.rel_path, "': ", os.error_string(w_err), " (rolled back)"}, alloc)
			return .IO_Error, true, msg
		}
		written_count += 1
	}
	return .None, false, ""
}

@(private = "file")
_rollback_importers :: proc(
	plans: []File_Edit_Plan,
	written_count: int,
	skip_moved: bool,
	canon_root: string,
	alloc: mem.Allocator,
) {
	restored := 0
	for &plan in plans {
		if skip_moved && plan.is_moved {
			continue
		}
		if restored >= written_count {
			break
		}
		_ = atomic_write_file(plan.abs_path, plan.old_text, alloc, os.Permissions_Read_All + {.Write_User}, canon_root)
		restored += 1
	}
}
