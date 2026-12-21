#+vet explicit-allocators
package lint_plugin

import "base:runtime"
import "core:dynlib"
import "core:fmt"
import "core:mem"
import "core:strings"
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

	for rel_path in opts.registered_plugins {
		abs_path, res_ok := resolve_plugin_path(opts.project_root, rel_path, errors, alloc)
		if !res_ok {
			all_ok = false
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
		raw_name := from_mimir_str(info.name)
		cloned_name := ""
		if len(raw_name) > 0 {
			cloned_name, _ = strings.clone(raw_name, alloc)
		}
		raw_ver := from_mimir_str(info.version)
		cloned_ver := ""
		if len(raw_ver) > 0 {
			cloned_ver, _ = strings.clone(raw_ver, alloc)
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
		odin_ctx        = context,
		alloc           = alloc,
		source_id       = sf.id if sf != nil else sp.SOURCE_ID_NONE,
		base_offset     = sf.desc.base_offset if sf != nil else u32(0),
		src_len         = u32(min(uint(len(src)), uint(max(u32)))),
		max_diagnostics = bag.max_diagnostics,
		unlimited       = bag.unlimited,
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
_MAX_PLUGIN_FIX_EDITS :: u32(1024)

@(private = "file")
_Emit_Context :: struct {
	odin_ctx:        runtime.Context,
	tmp_bag:         diag.Diag_Bag,
	alloc:           mem.Allocator,
	plugin_name:     string,
	source_id:       sp.Source_Id,
	base_offset:     u32,
	src_len:         u32,
	max_diagnostics: u32,
	unlimited:       bool,
	tmp_bag_inited:  bool,
	tag_buf:         [256]u8,
	edits_buf:       [16]diag.Fix_Edit,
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

	// Format canonical `plugin/<rule_name>` tag so inline suppressions match natively.
	raw_rule := from_mimir_str(raw_diag.rule_name)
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

	msg := from_mimir_str(raw_diag.message)
	fix_desc := from_mimir_str(raw_diag.fix_desc)

	d := diag.Diagnostic{
		span      = clamped_span,
		source_id = ctx.source_id,
		code      = code,
		severity  = sev,
		tag       = tag,
		hint      = msg if len(msg) > 0 else fix_desc,
		expected  = fix_desc if len(msg) > 0 && len(fix_desc) > 0 else "",
	}

	// Copy and clamp optional fix edits; bag_push clones all replacement strings immediately.
	edits_heap: []diag.Fix_Edit
	defer if edits_heap != nil {
		delete(edits_heap, ctx.alloc)
	}

	if raw_diag.fix_kind != MIMIR_FIX_NONE && raw_diag.edit_count > 0 && raw_diag.edits != nil {
		safety := diag.Fix_Safety.Safe if raw_diag.fix_kind == MIMIR_FIX_SAFE else diag.Fix_Safety.Suggestion
		count := int(min(raw_diag.edit_count, _MAX_PLUGIN_FIX_EDITS))
		dst_edits: []diag.Fix_Edit
		if count <= len(ctx.edits_buf) {
			dst_edits = ctx.edits_buf[:count]
		} else {
			buf, err := make([]diag.Fix_Edit, count, ctx.alloc)
			if err == .None {
				edits_heap = buf
				dst_edits = buf
			}
		}

		if len(dst_edits) == count {
			for i in 0 ..< count {
				pe := raw_diag.edits[i]
				es := min(pe.start, ctx.src_len)
				ee := min(pe.end, ctx.src_len)
				if ee < es {
					ee = es
				}
				dst_edits[i] = diag.Fix_Edit{
					span        = sp.from_bounds(ctx.base_offset + es, ctx.base_offset + ee),
					replacement = from_mimir_str(pe.replacement),
				}
			}
			diag.diag_set_fixes(&d, dst_edits, safety)
		}
	}

	// tmp_bag.owns_cloned_strings == true guarantees every string and fix slice is cloned before return.
	diag.bag_push(&ctx.tmp_bag, d)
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
