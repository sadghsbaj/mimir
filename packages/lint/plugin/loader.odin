#+vet explicit-allocators
package lint_plugin

import "base:runtime"
import "core:dynlib"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:unicode/utf8"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import lint_core "mimir_lint:core"

// Loaded native Odin plugin handle and cached C-ABI metadata/entry point.
Loaded_Plugin :: struct {
	rel_path:     string,
	abs_path:     string,
	so_path:      string,
	name:         string,
	version:      string,
	lib:          dynlib.Library,
	lint_fn:      Mimir_Plugin_Lint_Fn,
	dialect_mask: u32,
	cache_hit:    bool,
}

// Configuration options for loading a Plugin_Host.
Plugin_Host_Options :: struct {
	project_root:       string,
	registered_plugins: []string,
	cache_dir:          string,
	odin_exe:           string,
	check_unregistered: bool,
}

// Immutable-after-load host owning dynamically loaded plugins (safe for concurrent read-only runs).
Plugin_Host :: struct {
	plugins: [dynamic]Loaded_Plugin,
	alloc:   mem.Allocator,
}

// Return Plugin_Host_Options with check_unregistered enabled by default.
@(require_results)
default_plugin_host_options :: proc "contextless" (
	project_root: string,
	registered_plugins: []string,
) -> Plugin_Host_Options {
	return Plugin_Host_Options{
		project_root       = project_root,
		registered_plugins = registered_plugins,
		check_unregistered = true,
	}
}

// Validate, build (or cache-hit), dlopen, and ABI-verify all registered native Odin plugins.
// Cleans up all partially loaded libraries on any error so callers never leak handles.
@(require_results)
plugin_host_load :: proc(
	opts: Plugin_Host_Options,
	errors: ^[dynamic]Plugin_Load_Error,
	alloc := context.allocator,
) -> (
	host: Plugin_Host,
	ok: bool,
) {
	plugins, mk_err := make([dynamic]Loaded_Plugin, 0, len(opts.registered_plugins), alloc)
	if mk_err != .None {
		return {}, false
	}
	host = Plugin_Host{
		plugins = plugins,
		alloc   = alloc,
	}

	all_ok := true

	if opts.check_unregistered {
		if !check_unregistered_plugins(opts.project_root, opts.registered_plugins, errors, alloc) {
			all_ok = false
		}
	}

	seen_abs, seen_err := make(map[string]struct{}, max(4, len(opts.registered_plugins)), alloc)
	if seen_err != .None {
		plugin_host_destroy(&host)
		return {}, false
	}
	defer delete(seen_abs)

	for rel_path in opts.registered_plugins {
		abs_path, res_ok := resolve_plugin_path(opts.project_root, rel_path, errors, alloc)
		if !res_ok {
			all_ok = false
			continue
		}

		// Deduplicate duplicate entries in `[lint].plugins` (e.g. `.mimir/plugins/a.odin` and `./.mimir/plugins/a.odin`).
		if abs_path in seen_abs {
			delete(abs_path, alloc)
			continue
		}

		so_path, cache_hit, build_ok := ensure_plugin_built(
			abs_path,
			opts.cache_dir,
			opts.odin_exe,
			errors,
			alloc,
		)
		if !build_ok {
			delete(abs_path, alloc)
			all_ok = false
			continue
		}

		lib, loaded := dynlib.load_library(so_path, false, alloc)
		if !loaded {
			if errors != nil {
				dl_err := dynlib.last_error()
				msg := fmt.aprintf(
					"failed to load plugin `%s` (`%s`): %s",
					rel_path,
					so_path,
					dl_err if len(dl_err) > 0 else "dlopen failed",
					allocator = alloc,
				)
				_push_load_error(errors, lint_core.DIAG_X_LINT_PLUGIN_LOAD_FAILED, rel_path, msg, alloc)
			}
			delete(abs_path, alloc)
			delete(so_path, alloc)
			all_ok = false
			continue
		}

		info_ptr, info_found := dynlib.symbol_address(lib, "mimir_plugin_info", alloc)
		lint_ptr, lint_found := dynlib.symbol_address(lib, "mimir_plugin_lint", alloc)
		if !info_found || info_ptr == nil || !lint_found || lint_ptr == nil {
			_ = dynlib.unload_library(lib)
			if errors != nil {
				missing := "mimir_plugin_info and mimir_plugin_lint"
				if info_found && info_ptr != nil {
					missing = "mimir_plugin_lint"
				} else if lint_found && lint_ptr != nil {
					missing = "mimir_plugin_info"
				}
				msg := fmt.aprintf(
					"plugin `%s` is missing required C-ABI symbol(s): %s",
					rel_path,
					missing,
					allocator = alloc,
				)
				_push_load_error(errors, lint_core.DIAG_X_LINT_PLUGIN_LOAD_FAILED, rel_path, msg, alloc)
			}
			delete(abs_path, alloc)
			delete(so_path, alloc)
			all_ok = false
			continue
		}

		info_fn := cast(Mimir_Plugin_Info_Fn)info_ptr
		lint_fn := cast(Mimir_Plugin_Lint_Fn)lint_ptr
		info := info_fn()

		if info.abi_version != MIMIR_PLUGIN_ABI_VERSION {
			_ = dynlib.unload_library(lib)
			if errors != nil {
				msg := fmt.aprintf(
					"plugin `%s` ABI version mismatch: expected v%d, found v%d",
					rel_path,
					MIMIR_PLUGIN_ABI_VERSION,
					info.abi_version,
					allocator = alloc,
				)
				_push_load_error(errors, lint_core.DIAG_X_LINT_PLUGIN_ABI_MISMATCH, rel_path, msg, alloc)
			}
			delete(abs_path, alloc)
			delete(so_path, alloc)
			all_ok = false
			continue
		}

		cloned_rel, _ := strings.clone(rel_path, alloc)
		meta_buf: [MAX_PLUGIN_META_STR_LEN * 3]u8 = ---
		raw_name, raw_name_owned := _sanitize_plugin_str(info.name, MAX_PLUGIN_META_STR_LEN, meta_buf[:], alloc)
		cloned_name := ""
		if len(raw_name) > 0 {
			cloned_name, _ = strings.clone(raw_name, alloc)
		}
		if raw_name_owned {
			delete(raw_name, alloc)
		}
		raw_ver, raw_ver_owned := _sanitize_plugin_str(info.version, MAX_PLUGIN_META_STR_LEN, meta_buf[:], alloc)
		cloned_ver := ""
		if len(raw_ver) > 0 {
			cloned_ver, _ = strings.clone(raw_ver, alloc)
		}
		if raw_ver_owned {
			delete(raw_ver, alloc)
		}

		_, app_err := append(
			&host.plugins,
			Loaded_Plugin{
				rel_path     = cloned_rel,
				abs_path     = abs_path,
				so_path      = so_path,
				name         = cloned_name,
				version      = cloned_ver,
				lib          = lib,
				lint_fn      = lint_fn,
				dialect_mask = info.dialect_mask,
				cache_hit    = cache_hit,
			},
		)
		if app_err != .None {
			_ = dynlib.unload_library(lib)
			delete(cloned_rel, alloc)
			delete(abs_path, alloc)
			delete(so_path, alloc)
			if len(cloned_name) > 0 {
				delete(cloned_name, alloc)
			}
			if len(cloned_ver) > 0 {
				delete(cloned_ver, alloc)
			}
			all_ok = false
			continue
		}
		// Record canonical abs_path only after host.plugins takes ownership (avoids dangling map key on failure).
		seen_abs[abs_path] = {}
	}

	if !all_ok {
		plugin_host_destroy(&host)
		return {}, false
	}

	return host, true
}

// Unload all plugin shared libraries and free every owned string and slice in host.
plugin_host_destroy :: proc(host: ^Plugin_Host) {
	if host == nil {
		return
	}
	alloc := host.alloc
	for p in host.plugins {
		if p.lib != nil {
			_ = dynlib.unload_library(p.lib)
		}
		if alloc.procedure != nil {
			if len(p.rel_path) > 0 {
				delete(p.rel_path, alloc)
			}
			if len(p.abs_path) > 0 {
				delete(p.abs_path, alloc)
			}
			if len(p.so_path) > 0 {
				delete(p.so_path, alloc)
			}
			if len(p.name) > 0 {
				delete(p.name, alloc)
			}
			if len(p.version) > 0 {
				delete(p.version, alloc)
			}
		}
	}
	if host.plugins != nil || cap(host.plugins) > 0 {
		delete(host.plugins)
	}
	host^ = {}
}

// Invoke all dialect-matching plugins on a single file.
// Strictly thread-safe and read-only on `host`: per-call state lives on the caller's stack.
plugin_host_run_file :: proc(
	host: ^Plugin_Host,
	file_path: string,
	src: string,
	dialect: u8,
	tokens: []Mimir_Plugin_Token,
	sf: ^source.Source_File,
	rules: ^lint_core.Rule_Config,
	bag: ^diag.Diag_Bag,
	alloc := context.allocator,
	plugin_overrides: []lint_core.Rule_Override = nil,
) {
	_ = rules
	if host == nil || bag == nil || len(host.plugins) == 0 {
		return
	}

	dmask := dialect_to_mask(dialect)
	has_matching := false
	for p in host.plugins {
		if _plugin_matches_dialect(p.dialect_mask, dmask) {
			has_matching = true
			break
		}
	}
	if !has_matching {
		return
	}

	file_view := Mimir_Plugin_File_View{
		path        = to_mimir_str(file_path),
		src         = to_mimir_str(src),
		dialect     = dialect,
		line_count  = _count_lines(src, sf),
		tokens      = raw_data(tokens) if len(tokens) > 0 else nil,
		token_count = u32(min(uint(len(tokens)), uint(max(u32)))),
	}

	emit_ctx := _Emit_Context{
		odin_ctx         = context,
		alloc            = alloc,
		plugin_overrides = plugin_overrides,
		src              = src,
		source_id        = sf.id if sf != nil else sp.SOURCE_ID_NONE,
		base_offset      = sf.desc.base_offset if sf != nil else u32(0),
		src_len          = u32(min(uint(len(src)), uint(max(u32)))),
		max_diagnostics  = bag.max_diagnostics,
		unlimited        = bag.unlimited,
	}
	defer if emit_ctx.tmp_bag_inited {
		diag.bag_destroy(&emit_ctx.tmp_bag)
	}

	for p in host.plugins {
		if !_plugin_matches_dialect(p.dialect_mask, dmask) {
			continue
		}
		if p.lint_fn == nil {
			continue
		}
		emit_ctx.plugin_name = p.name
		p.lint_fn(&file_view, _plugin_emit_trampoline, rawptr(&emit_ctx))
	}

	if emit_ctx.tmp_bag_inited && (len(emit_ctx.tmp_bag.items) > 0 || emit_ctx.tmp_bag.truncated) {
		_ = diag.bag_merge_cloned(bag, &emit_ctx.tmp_bag)
	}
}

// --- Internal C-ABI emit trampoline & helpers ---

@(private = "file")
_Emit_Context :: struct {
	odin_ctx:         runtime.Context,
	tmp_bag:          diag.Diag_Bag,
	alloc:            mem.Allocator,
	plugin_overrides: []lint_core.Rule_Override,
	plugin_name:      string,
	src:              string,
	source_id:       sp.Source_Id,
	base_offset:     u32,
	src_len:         u32,
	max_diagnostics: u32,
	unlimited:       bool,
	tmp_bag_inited:  bool,
	tag_buf:         [256]u8,
	rule_san_buf:    [512]u8,
	msg_san_buf:     [512]u8,
	fix_san_buf:     [512]u8,
	edits_buf:       [MAX_PLUGIN_EDITS_PER_DIAG]diag.Fix_Edit,
	edit_repl_owned: [MAX_PLUGIN_EDITS_PER_DIAG]string,
}

@(private = "file")
_plugin_emit_trampoline :: proc "c" (host_ctx: rawptr, raw_diag: ^Mimir_Plugin_Diag) {
	if host_ctx == nil || raw_diag == nil {
		return
	}
	ctx := (^_Emit_Context)(host_ctx)
	context = ctx.odin_ctx

	if !ctx.tmp_bag_inited {
		opts := diag.Bag_Options{
			max_diagnostics = ctx.max_diagnostics,
			initial_cap     = 8,
			unlimited       = ctx.unlimited,
		}
		if init_err := diag.bag_init(&ctx.tmp_bag, opts, ctx.alloc); init_err != .None {
			return
		}
		ctx.tmp_bag.owns_cloned_strings = true
		ctx.tmp_bag_inited = true
	}

	// Clamp diagnostic code strictly into plugin range 18001..=18999 (prevents spoofing built-in codes).
	code := lint_core.DIAG_X_LINT_PLUGIN_DEFAULT
	if raw_diag.code >= lint_core.PLUGIN_CODE_MIN && raw_diag.code <= lint_core.PLUGIN_CODE_MAX {
		code = diag.Diag_Code(raw_diag.code)
	}

	sev := diag.Severity.Warning
	if raw_diag.severity == MIMIR_SEV_ERROR {
		sev = .Error
	} else if raw_diag.severity == MIMIR_SEV_WARNING {
		sev = .Warning
	}

	// Clamp byte span into [0, src_len] and enforce start <= end.
	s := min(raw_diag.span.start, ctx.src_len)
	e := min(raw_diag.span.end, ctx.src_len)
	if e < s {
		e = s
	}
	clamped_span := sp.from_bounds(ctx.base_offset + s, ctx.base_offset + e)

	// Format canonical `plugin/<rule_name>` tag (length-capped and UTF-8 sanitized).
	raw_rule, rule_owned := _sanitize_plugin_str(raw_diag.rule_name, MAX_PLUGIN_RULE_NAME_LEN, ctx.rule_san_buf[:], ctx.alloc)
	defer if rule_owned {
		delete(raw_rule, ctx.alloc)
	}
	if len(raw_rule) == 0 {
		raw_rule = ctx.plugin_name
	}
	tag_heap: string
	defer if len(tag_heap) > 0 {
		delete(tag_heap, ctx.alloc)
	}
	tag: string
	if len(raw_rule) == 0 {
		tag = "plugin/custom"
	} else if strings.has_prefix(raw_rule, "plugin/") {
		tag = raw_rule
	} else {
		prefix :: "plugin/"
		need := len(prefix) + len(raw_rule)
		if need <= len(ctx.tag_buf) {
			copy(ctx.tag_buf[:len(prefix)], prefix)
			copy(ctx.tag_buf[len(prefix):need], raw_rule)
			tag = string(ctx.tag_buf[:need])
		} else {
			buf, err := make([]u8, need, ctx.alloc)
			if err == .None {
				copy(buf[:len(prefix)], prefix)
				copy(buf[len(prefix):need], raw_rule)
				tag_heap = string(buf)
				tag = tag_heap
			} else {
				tag = "plugin/custom"
			}
		}
	}

	if len(ctx.plugin_overrides) > 0 {
		matched_override := false
		ov_sev := lint_core.Rule_Severity.Warning
		for ov in ctx.plugin_overrides {
			if ov.pattern == "*" || ov.pattern == "plugin/*" || ov.pattern == tag {
				matched_override = true
				ov_sev = ov.severity
			}
		}
		if matched_override {
			switch ov_sev {
			case .Off:
				return
			case .Warning:
				sev = .Warning
			case .Error:
				sev = .Error
			}
		}
	}

	msg, msg_owned := _sanitize_plugin_str(raw_diag.message, MAX_PLUGIN_MESSAGE_LEN, ctx.msg_san_buf[:], ctx.alloc)
	defer if msg_owned {
		delete(msg, ctx.alloc)
	}
	fix_desc, fix_desc_owned := _sanitize_plugin_str(raw_diag.fix_desc, MAX_PLUGIN_FIX_DESC_LEN, ctx.fix_san_buf[:], ctx.alloc)
	defer if fix_desc_owned {
		delete(fix_desc, ctx.alloc)
	}

	d := diag.Diagnostic{
		span      = clamped_span,
		source_id = ctx.source_id,
		code      = code,
		severity  = sev,
		tag       = tag,
		hint      = msg if len(msg) > 0 else fix_desc,
		expected  = fix_desc if len(msg) > 0 && len(fix_desc) > 0 else "",
	}

	// Strictly validate optional fix edits atomically so a broken plugin can never OOM or corrupt user files.
	owned_repl_count := 0
	defer {
		for i in 0 ..< owned_repl_count {
			if len(ctx.edit_repl_owned[i]) > 0 {
				delete(ctx.edit_repl_owned[i], ctx.alloc)
				ctx.edit_repl_owned[i] = ""
			}
		}
	}

	valid_fix_kind := raw_diag.fix_kind == MIMIR_FIX_SAFE || raw_diag.fix_kind == MIMIR_FIX_SUGGESTION
	if valid_fix_kind &&
	   raw_diag.edit_count > 0 &&
	   raw_diag.edit_count <= MAX_PLUGIN_EDITS_PER_DIAG &&
	   raw_diag.edits != nil {
		safety := diag.Fix_Safety.Safe if raw_diag.fix_kind == MIMIR_FIX_SAFE else diag.Fix_Safety.Suggestion
		count := int(raw_diag.edit_count)
		dst_edits := ctx.edits_buf[:count]
		all_edits_valid := true

		for i in 0 ..< count {
			pe := raw_diag.edits[i]
			if pe.start > pe.end || pe.end > ctx.src_len {
				all_edits_valid = false
				break
			}
			if !_is_utf8_codepoint_boundary(ctx.src, pe.start) || !_is_utf8_codepoint_boundary(ctx.src, pe.end) {
				all_edits_valid = false
				break
			}
			if pe.replacement.len > MAX_PLUGIN_EDIT_REPL_LEN || (pe.replacement.len > 0 && pe.replacement.ptr == nil) {
				all_edits_valid = false
				break
			}
			repl, repl_owned := _sanitize_plugin_str(pe.replacement, MAX_PLUGIN_EDIT_REPL_LEN, nil, ctx.alloc)
			if repl_owned {
				ctx.edit_repl_owned[owned_repl_count] = repl
				owned_repl_count += 1
			}
			dst_edits[i] = diag.Fix_Edit{
				span        = sp.from_bounds(ctx.base_offset + pe.start, ctx.base_offset + pe.end),
				replacement = repl,
			}
		}

		if all_edits_valid {
			diag.diag_set_fixes(&d, dst_edits, safety)
		}
	}

	// tmp_bag.owns_cloned_strings == true guarantees every string and fix slice is cloned before return.
	diag.bag_push(&ctx.tmp_bag, d)
}

// Safely convert a plugin-provided Mimir_Str with strict length cap, NUL-byte rejection,
// and UTF-8 sanitization (zero allocations on the common valid UTF-8 fast path).
@(private = "file", require_results)
_sanitize_plugin_str :: proc(
	ms: Mimir_Str,
	max_len: u32,
	scratch_buf: []u8,
	alloc: mem.Allocator,
) -> (
	res: string,
	owned: bool,
) {
	if ms.ptr == nil || ms.len == 0 || max_len == 0 {
		return "", false
	}
	capped := int(min(ms.len, max_len))
	raw_bytes := ms.ptr[:capped]

	// Trim any trailing incomplete multi-byte UTF-8 sequence when truncated at max_len.
	if ms.len > max_len {
		for len(raw_bytes) > 0 && (raw_bytes[len(raw_bytes) - 1] & 0xC0) == 0x80 {
			raw_bytes = raw_bytes[:len(raw_bytes) - 1]
		}
		if len(raw_bytes) > 0 {
			r, sz := utf8.decode_last_rune(raw_bytes)
			if r == utf8.RUNE_ERROR && sz == 1 {
				raw_bytes = raw_bytes[:len(raw_bytes) - 1]
			}
		}
	}

	raw := string(raw_bytes)
	has_nul := false
	for b in raw_bytes {
		if b == 0 {
			has_nul = true
			break
		}
	}
	if !has_nul && utf8.valid_string(raw) {
		return raw, false
	}

	// Slow path: invalid UTF-8 or embedded NUL -> replace invalid bytes/NULs with U+FFFD.
	// Worst-case expansion is 3 bytes per byte (0xEF 0xBF 0xBD).
	worst_len := len(raw_bytes) * 3
	if worst_len <= len(scratch_buf) {
		w := _write_sanitized_utf8(scratch_buf, raw_bytes)
		return string(scratch_buf[:w]), false
	}
	heap_buf, err := make([]u8, worst_len, alloc)
	if err != .None {
		return "", false
	}
	w := _write_sanitized_utf8(heap_buf, raw_bytes)
	if w == len(heap_buf) {
		return string(heap_buf), true
	}
	shrunk, s_err := strings.clone(string(heap_buf[:w]), alloc)
	delete(heap_buf, alloc)
	if s_err != .None {
		return "", false
	}
	return shrunk, true
}

@(private = "file", require_results)
_write_sanitized_utf8 :: proc "contextless" (dst: []u8, src: []u8) -> int {
	w := 0
	i := 0
	n := len(src)
	for i < n {
		b := src[i]
		if b == 0 {
			dst[w] = 0xEF
			dst[w + 1] = 0xBF
			dst[w + 2] = 0xBD
			w += 3
			i += 1
			continue
		}
		if b < 0x80 {
			dst[w] = b
			w += 1
			i += 1
			continue
		}
		r, sz := utf8.decode_rune(src[i:])
		if r == utf8.RUNE_ERROR && sz <= 1 {
			dst[w] = 0xEF
			dst[w + 1] = 0xBF
			dst[w + 2] = 0xBD
			w += 3
			i += 1
			continue
		}
		copy(dst[w:w + sz], src[i:i + sz])
		w += sz
		i += sz
	}
	return w
}

@(private = "file", require_results)
_is_utf8_codepoint_boundary :: #force_inline proc "contextless" (src: string, off: u32) -> bool {
	idx := int(off)
	if idx < 0 || idx > len(src) {
		return false
	}
	if idx == 0 || idx == len(src) {
		return true
	}
	#no_bounds_check return (src[idx] & 0xC0) != 0x80
}

@(private = "file", require_results)
_plugin_matches_dialect :: #force_inline proc "contextless" (plugin_mask, file_mask: u32) -> bool {
	if plugin_mask == MIMIR_DIALECT_MASK_ALL {
		return true
	}
	return (plugin_mask & file_mask) != 0
}

@(private = "file", require_results)
_count_lines :: proc "contextless" (src: string, sf: ^source.Source_File) -> u32 {
	if sf != nil && sf.line_index.built {
		return u32(len(sf.line_index.line_starts))
	}
	if len(src) == 0 {
		return 0
	}
	lines: u32 = 1
	for i := 0; i < len(src); i += 1 {
		if src[i] == '\n' {
			lines += 1
		}
	}
	return lines
}
