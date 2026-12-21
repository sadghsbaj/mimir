#+vet explicit-allocators
package lint_plugin

import "core:os"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:unicode/utf8"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import lint_core "mimir_lint:core"

@(private = "file")
_NO_FOO_PLUGIN_SRC :: `package plugin_no_foo

Mimir_Str :: struct {
	ptr:  [^]u8,
	len:  u32,
	_pad: u32,
}

Mimir_Span :: struct {
	start: u32,
	end:   u32,
}

Mimir_Plugin_Token :: struct {
	kind:  u16,
	_pad:  u16,
	start: u32,
	end:   u32,
}

Mimir_Plugin_Fix_Edit :: struct {
	start:       u32,
	end:         u32,
	replacement: Mimir_Str,
}

Mimir_Plugin_Diag :: struct {
	code:       u16,
	severity:   u8,
	fix_kind:   u8,
	_pad0:      u32,
	span:       Mimir_Span,
	rule_name:  Mimir_Str,
	message:    Mimir_Str,
	fix_desc:   Mimir_Str,
	edits:      [^]Mimir_Plugin_Fix_Edit,
	edit_count: u32,
	_pad1:      u32,
}

Mimir_Plugin_File_View :: struct {
	path:        Mimir_Str,
	src:         Mimir_Str,
	dialect:     u8,
	_pad0:       [3]u8,
	line_count:  u32,
	tokens:      [^]Mimir_Plugin_Token,
	token_count: u32,
	_pad1:       u32,
}

Mimir_Plugin_Info :: struct {
	abi_version:  u32,
	dialect_mask: u32,
	name:         Mimir_Str,
	version:      Mimir_Str,
}

Mimir_Plugin_Emit_Fn :: #type proc "c" (host_ctx: rawptr, diag: ^Mimir_Plugin_Diag)

@(private = "file")
_str :: #force_inline proc "contextless" (s: string) -> Mimir_Str {
	if len(s) == 0 {
		return {}
	}
	return Mimir_Str{ptr = raw_data(s), len = u32(len(s))}
}

@(export)
mimir_plugin_info :: proc "c" () -> Mimir_Plugin_Info {
	return Mimir_Plugin_Info{
		abi_version  = 1,
		dialect_mask = 1 << 0, // MIMIR_DIALECT_MASK_JS
		name         = _str("no-foo"),
		version      = _str("1.0.0"),
	}
}

@(export)
mimir_plugin_lint :: proc "c" (
	file: ^Mimir_Plugin_File_View,
	emit: Mimir_Plugin_Emit_Fn,
	host_ctx: rawptr,
) {
	if file == nil || emit == nil || file.src.ptr == nil || file.src.len == 0 {
		return
	}
	needle := "FORBIDDEN_TOKEN"
	src := file.src.ptr[:file.src.len]
	if len(src) < len(needle) {
		return
	}
	for i := 0; i <= len(src) - len(needle); i += 1 {
		matched := true
		for j := 0; j < len(needle); j += 1 {
			if src[i + j] != needle[j] {
				matched = false
				break
			}
		}
		if matched {
			edit := Mimir_Plugin_Fix_Edit{
				start       = u32(i),
				end         = u32(i + len(needle)),
				replacement = _str("ALLOWED_TOKEN"),
			}
			d := Mimir_Plugin_Diag{
				code       = 18001,
				severity   = 2, // MIMIR_SEV_ERROR
				fix_kind   = 1, // MIMIR_FIX_SAFE
				span       = Mimir_Span{start = u32(i), end = u32(i + len(needle))},
				rule_name  = _str("no-foo"),
				message    = _str("forbidden token detected"),
				fix_desc   = _str("replace with ALLOWED_TOKEN"),
				edits      = &edit,
				edit_count = 1,
			}
			emit(host_ctx, &d)
			i += len(needle) - 1
		}
	}
}
`

@(private = "file")
_BAD_ABI_PLUGIN_SRC :: `package plugin_bad_abi

Mimir_Str :: struct {
	ptr:  [^]u8,
	len:  u32,
	_pad: u32,
}

Mimir_Plugin_Info :: struct {
	abi_version:  u32,
	dialect_mask: u32,
	name:         Mimir_Str,
	version:      Mimir_Str,
}

@(export)
mimir_plugin_info :: proc "c" () -> Mimir_Plugin_Info {
	name := "future-plugin"
	return Mimir_Plugin_Info{
		abi_version  = 999,
		dialect_mask = 0xFFFF_FFFF,
		name         = Mimir_Str{ptr = raw_data(name), len = u32(len(name))},
	}
}

@(export)
mimir_plugin_lint :: proc "c" (file: rawptr, emit: rawptr, host_ctx: rawptr) {
	_ = file
	_ = emit
	_ = host_ctx
}
`

@(private = "file")
_MISSING_SYM_PLUGIN_SRC :: `package plugin_missing_sym

@(export)
some_unrelated_symbol :: proc "c" () -> u32 {
	return 42
}
`

@(private = "file")
_SPOOF_PLUGIN_SRC :: `package plugin_spoof

Mimir_Str :: struct {
	ptr:  [^]u8,
	len:  u32,
	_pad: u32,
}

Mimir_Span :: struct {
	start: u32,
	end:   u32,
}

Mimir_Plugin_Diag :: struct {
	code:       u16,
	severity:   u8,
	fix_kind:   u8,
	_pad0:      u32,
	span:       Mimir_Span,
	rule_name:  Mimir_Str,
	message:    Mimir_Str,
	fix_desc:   Mimir_Str,
	edits:      rawptr,
	edit_count: u32,
	_pad1:      u32,
}

Mimir_Plugin_Info :: struct {
	abi_version:  u32,
	dialect_mask: u32,
	name:         Mimir_Str,
	version:      Mimir_Str,
}

Mimir_Plugin_Emit_Fn :: #type proc "c" (host_ctx: rawptr, diag: ^Mimir_Plugin_Diag)

@(private = "file")
_str :: #force_inline proc "contextless" (s: string) -> Mimir_Str {
	return Mimir_Str{ptr = raw_data(s), len = u32(len(s))}
}

@(export)
mimir_plugin_info :: proc "c" () -> Mimir_Plugin_Info {
	return Mimir_Plugin_Info{
		abi_version  = 1,
		dialect_mask = 0xFFFF_FFFF,
		name         = _str("spoof-tester"),
		version      = _str("0.1.0"),
	}
}

@(export)
mimir_plugin_lint :: proc "c" (file: rawptr, emit: Mimir_Plugin_Emit_Fn, host_ctx: rawptr) {
	_ = file
	if emit == nil {
		return
	}
	// 1. Attempt to spoof built-in no-undef (10001) + out-of-bounds reversed span.
	d1 := Mimir_Plugin_Diag{
		code      = 10001,
		severity  = 2,
		span      = Mimir_Span{start = 9999, end = 5000},
		rule_name = _str("spoof-builtin"),
		message   = _str("attempted spoof"),
	}
	emit(host_ctx, &d1)

	// 2. Zero code should default to 18001.
	d2 := Mimir_Plugin_Diag{
		code      = 0,
		severity  = 1,
		span      = Mimir_Span{start = 0, end = 3},
		rule_name = _str("zero-code"),
		message   = _str("zero code fallback"),
	}
	emit(host_ctx, &d2)

	// 3. Valid custom plugin code 18042 should be preserved verbatim.
	d3 := Mimir_Plugin_Diag{
		code      = 18042,
		severity  = 1,
		span      = Mimir_Span{start = 1, end = 4},
		rule_name = _str("plugin/custom-42"),
		message   = _str("valid custom code"),
	}
	emit(host_ctx, &d3)
}
`

@(private = "file")
_make_temp_workspace :: proc(t: ^testing.T) -> (root: string, cache_dir: string) {
	alloc := context.allocator
	r, err := os.make_directory_temp("", "mimir-lint-plugin-test-*", alloc)
	testing.expect(t, err == nil, "make_directory_temp should succeed")
	c, jerr := os.join_path({r, "cache"}, alloc)
	testing.expect(t, jerr == nil, "join cache path should succeed")
	return r, c
}

@(test)
test_abi_layout_and_helpers :: proc(t: ^testing.T) {
	testing.expect_value(t, size_of(Mimir_Str), 16)
	testing.expect_value(t, size_of(Mimir_Span), 8)
	testing.expect_value(t, size_of(Mimir_Plugin_Token), 12)
	testing.expect_value(t, size_of(Mimir_Plugin_Fix_Edit), 24)
	testing.expect_value(t, size_of(Mimir_Plugin_Diag), 80)
	testing.expect_value(t, size_of(Mimir_Plugin_File_View), 56)
	testing.expect_value(t, size_of(Mimir_Plugin_Info), 40)

	// Empty string round-trip.
	empty := to_mimir_str("")
	testing.expect(t, empty.ptr == nil, "empty Mimir_Str ptr should be nil")
	testing.expect_value(t, empty.len, u32(0))
	testing.expect_value(t, from_mimir_str(empty), "")

	// Non-empty string round-trip.
	orig := "hello-plugin-abi"
	ms := to_mimir_str(orig)
	testing.expect_value(t, ms.len, u32(len(orig)))
	testing.expect_value(t, from_mimir_str(ms), orig)

	// Dialect mask mapping.
	testing.expect_value(t, dialect_to_mask(0), u32(0))
	testing.expect_value(t, dialect_to_mask(MIMIR_DIALECT_JS), MIMIR_DIALECT_MASK_JS)
	testing.expect_value(t, dialect_to_mask(MIMIR_DIALECT_TS), MIMIR_DIALECT_MASK_TS)
	testing.expect_value(t, dialect_to_mask(MIMIR_DIALECT_CSS), MIMIR_DIALECT_MASK_CSS)
	testing.expect_value(t, dialect_to_mask(MIMIR_DIALECT_MARKDOWN), MIMIR_DIALECT_MASK_MARKDOWN)
	testing.expect_value(t, dialect_to_mask(99), u32(0))
}

@(test)
test_cache_key_determinism_and_invalidation :: proc(t: ^testing.T) {
	alloc := context.allocator
	src_a := transmute([]u8)string("package p\n")
	src_b := transmute([]u8)string("package p\n// changed\n")

	k1 := compute_plugin_cache_key(src_a, "dev-2026-12", alloc)
	defer delete(k1, alloc)
	k2 := compute_plugin_cache_key(src_a, "dev-2026-12", alloc)
	defer delete(k2, alloc)
	k3 := compute_plugin_cache_key(src_b, "dev-2026-12", alloc)
	defer delete(k3, alloc)
	k4 := compute_plugin_cache_key(src_a, "dev-2027-01", alloc)
	defer delete(k4, alloc)

	testing.expect_value(t, len(k1), 64)
	testing.expect_value(t, k1, k2)
	testing.expect(t, k1 != k3, "different plugin source must produce different SHA-256 key")
	testing.expect(t, k1 != k4, "different Odin version must invalidate SHA-256 key")

	def_dir := resolve_default_cache_dir(alloc)
	defer delete(def_dir, alloc)
	testing.expect(t, len(def_dir) > 0, "default cache dir should be non-empty")
}

@(test)
test_e2e_compile_load_run_cache_hit_and_suppression :: proc(t: ^testing.T) {
	alloc := context.allocator
	root, cache_dir := _make_temp_workspace(t)
	defer {
		_ = os.remove_all(root)
		delete(root, alloc)
		delete(cache_dir, alloc)
	}

	plugins_dir, _ := os.join_path({root, ".mimir", "plugins"}, alloc)
	defer delete(plugins_dir, alloc)
	testing.expect(t, os.make_directory_all(plugins_dir) == nil, "create .mimir/plugins")

	plugin_file, _ := os.join_path({plugins_dir, "no_foo.odin"}, alloc)
	defer delete(plugin_file, alloc)
	testing.expect(t, os.write_entire_file(plugin_file, _NO_FOO_PLUGIN_SRC) == nil, "write no_foo.odin")

	registered := [?]string{"./.mimir/plugins/no_foo.odin"}
	errors := make([dynamic]Plugin_Load_Error, 0, 4, alloc)
	defer plugin_load_errors_destroy(&errors, alloc)

	opts := default_plugin_host_options(root, registered[:])
	opts.cache_dir = cache_dir

	// 1. First load: cold compile (cache_hit == false).
	host, ok := plugin_host_load(opts, &errors, alloc)
	defer plugin_host_destroy(&host)
	testing.expect(t, ok, "plugin_host_load should succeed on first compile")
	testing.expect_value(t, len(errors), 0)
	testing.expect_value(t, len(host.plugins), 1)
	if len(host.plugins) == 1 {
		p := host.plugins[0]
		testing.expect_value(t, p.cache_hit, false)
		testing.expect_value(t, p.name, "no-foo")
		testing.expect_value(t, p.version, "1.0.0")
		testing.expect_value(t, p.dialect_mask, MIMIR_DIALECT_MASK_JS)
	}

	// 2. Run on JS source containing FORBIDDEN_TOKEN (with a pre-existing borrowed diagnostic in bag).
	js_src := "const x = FORBIDDEN_TOKEN;\n"
	sf, sf_err := source.from_string(sp.Source_Id(7), "app.js", js_src, {})
	testing.expect(t, sf_err == nil, "Source_File creation should succeed")

	bag: diag.Diag_Bag
	testing.expect(t, diag.bag_init(&bag, {}, alloc) == .None, "bag_init")
	defer diag.bag_destroy(&bag)

	// Pre-populate a borrowed diagnostic to verify bag_merge_cloned promotes it safely without leaks/bad-frees.
	diag.bag_push(
		&bag,
		diag.Diagnostic{
			span      = sp.from_bounds(0, 5),
			source_id = sf.id,
			code      = lint_core.DIAG_X_LINT_NO_VAR,
			severity  = .Warning,
			tag       = "no-var",
			hint      = "use let or const",
		},
	)

	rules := lint_core.default_rule_config()
	plugin_host_run_file(&host, "app.js", js_src, MIMIR_DIALECT_JS, nil, &sf, &rules, &bag, alloc)

	testing.expect_value(t, len(bag.items), 2)
	if len(bag.items) == 2 {
		d := &bag.items[1]
		testing.expect_value(t, d.code, lint_core.DIAG_X_LINT_PLUGIN_DEFAULT)
		testing.expect_value(t, d.severity, diag.Severity.Error)
		testing.expect_value(t, d.source_id, sp.Source_Id(7))
		testing.expect_value(t, d.span, sp.from_bounds(10, 25))
		testing.expect_value(t, d.tag, "plugin/no-foo")
		testing.expect_value(t, d.hint, "forbidden token detected")
		testing.expect_value(t, d.expected, "replace with ALLOWED_TOKEN")

		safety, has_fix := diag.diag_fix_safety(d)
		testing.expect(t, has_fix, "plugin diagnostic should have a fix")
		testing.expect_value(t, safety, diag.Fix_Safety.Safe)
		edits := diag.diag_fix_edits(d)
		testing.expect_value(t, len(edits), 1)
		if len(edits) == 1 {
			testing.expect_value(t, edits[0].span, sp.from_bounds(10, 25))
			testing.expect_value(t, edits[0].replacement, "ALLOWED_TOKEN")
		}
	}

	// 3. Dialect filtering: plugin targets JS only, so CSS must produce zero diagnostics.
	css_bag: diag.Diag_Bag
	testing.expect(t, diag.bag_init(&css_bag, {}, alloc) == .None, "css bag_init")
	defer diag.bag_destroy(&css_bag)
	css_src := ".FORBIDDEN_TOKEN { color: red; }\n"
	plugin_host_run_file(&host, "app.css", css_src, MIMIR_DIALECT_CSS, nil, nil, &rules, &css_bag, alloc)
	testing.expect_value(t, len(css_bag.items), 0)

	// 4. Inline suppression interoperability (`// mimir-lint-disable-next-line plugin/no-foo`).
	sup_src := "// mimir-lint-disable-next-line plugin/no-foo\nconst y = FORBIDDEN_TOKEN;\n"
	sup_sf, _ := source.from_string(sp.Source_Id(8), "sup.js", sup_src, {})
	sup_bag: diag.Diag_Bag
	testing.expect(t, diag.bag_init(&sup_bag, {}, alloc) == .None, "sup bag_init")
	defer diag.bag_destroy(&sup_bag)

	plugin_host_run_file(&host, "sup.js", sup_src, MIMIR_DIALECT_JS, nil, &sup_sf, &rules, &sup_bag, alloc)
	testing.expect_value(t, len(sup_bag.items), 1)
	sup_res := lint_core.apply_suppressions(sup_src, &sup_sf, &sup_bag, lint_core.LINT_PARTS_ALL, &rules, nil, alloc)
	testing.expect_value(t, sup_res.suppressed_count, 1)
	testing.expect_value(t, sup_res.unused_count, 0)
	testing.expect_value(t, len(sup_bag.items), 0)

	// 5. Second load with same cache_dir: instant cache hit (cache_hit == true).
	host2, ok2 := plugin_host_load(opts, &errors, alloc)
	defer plugin_host_destroy(&host2)
	testing.expect(t, ok2, "second plugin_host_load should succeed")
	testing.expect_value(t, len(errors), 0)
	testing.expect_value(t, len(host2.plugins), 1)
	if len(host2.plugins) == 1 {
		testing.expect_value(t, host2.plugins[0].cache_hit, true)
	}
}

@(test)
test_unregistered_plugin_guard :: proc(t: ^testing.T) {
	alloc := context.allocator
	root, cache_dir := _make_temp_workspace(t)
	defer {
		_ = os.remove_all(root)
		delete(root, alloc)
		delete(cache_dir, alloc)
	}

	nested_dir, _ := os.join_path({root, ".mimir", "plugins", "nested"}, alloc)
	defer delete(nested_dir, alloc)
	testing.expect(t, os.make_directory_all(nested_dir) == nil, "create nested plugins dir")

	rogue1, _ := os.join_path({root, ".mimir", "plugins", "rogue.odin"}, alloc)
	defer delete(rogue1, alloc)
	testing.expect(t, os.write_entire_file(rogue1, "package rogue\n") == nil, "write rogue.odin")

	rogue2, _ := os.join_path({nested_dir, "sneaky.odin"}, alloc)
	defer delete(rogue2, alloc)
	testing.expect(t, os.write_entire_file(rogue2, "package sneaky\n") == nil, "write sneaky.odin")

	// Non-.odin files (like README.md) must be ignored.
	readme, _ := os.join_path({root, ".mimir", "plugins", "README.md"}, alloc)
	defer delete(readme, alloc)
	testing.expect(t, os.write_entire_file(readme, "# plugins\n") == nil, "write README.md")

	errors := make([dynamic]Plugin_Load_Error, 0, 4, alloc)
	defer plugin_load_errors_destroy(&errors, alloc)

	opts := default_plugin_host_options(root, nil)
	opts.cache_dir = cache_dir

	host, ok := plugin_host_load(opts, &errors, alloc)
	defer plugin_host_destroy(&host)

	testing.expect(t, !ok, "plugin_host_load must fail when unregistered plugins exist")
	testing.expect_value(t, len(errors), 2)
	if len(errors) == 2 {
		testing.expect_value(t, errors[0].code, lint_core.DIAG_X_LINT_UNREGISTERED_PLUGIN)
		testing.expect_value(t, errors[0].plugin_path, ".mimir/plugins/nested/sneaky.odin")
		testing.expect(t, strings.contains(errors[0].message, "[lint].plugins"), "actionable message")

		testing.expect_value(t, errors[1].code, lint_core.DIAG_X_LINT_UNREGISTERED_PLUGIN)
		testing.expect_value(t, errors[1].plugin_path, ".mimir/plugins/rogue.odin")
	}
}

@(test)
test_path_traversal_and_symlink_escape_guards :: proc(t: ^testing.T) {
	alloc := context.allocator
	root, unused_cache := _make_temp_workspace(t)
	defer {
		_ = os.remove_all(root)
		delete(root, alloc)
		delete(unused_cache, alloc)
	}

	outside_dir, oerr := os.make_directory_temp("", "mimir-lint-plugin-outside-*", alloc)
	testing.expect(t, oerr == nil, "create outside dir")
	defer {
		_ = os.remove_all(outside_dir)
		delete(outside_dir, alloc)
	}

	outside_plugin, _ := os.join_path({outside_dir, "evil.odin"}, alloc)
	defer delete(outside_plugin, alloc)
	testing.expect(t, os.write_entire_file(outside_plugin, "package evil\n") == nil, "write outside evil.odin")

	plugins_dir, _ := os.join_path({root, ".mimir", "plugins"}, alloc)
	defer delete(plugins_dir, alloc)
	testing.expect(t, os.make_directory_all(plugins_dir) == nil, "create plugins dir")

	symlink_path, _ := os.join_path({plugins_dir, "escape_link.odin"}, alloc)
	defer delete(symlink_path, alloc)
	testing.expect(t, os.symlink(outside_plugin, symlink_path) == nil, "create escaping symlink")

	bad_paths := [?]string{
		"../escape.odin",
		".mimir/plugins/../../escape.odin",
		"/etc/passwd.odin",
		".mimir/plugins/bad\x00name.odin",
		".mimir/plugins/not_odin.txt",
		".mimir/plugins/escape_link.odin",
	}

	for bp in bad_paths {
		errors := make([dynamic]Plugin_Load_Error, 0, 2, alloc)
		defer plugin_load_errors_destroy(&errors, alloc)

		resolved, ok := resolve_plugin_path(root, bp, &errors, alloc)
		defer if len(resolved) > 0 {
			delete(resolved, alloc)
		}
		testing.expect(t, !ok, "unsafe plugin path must be rejected")
		testing.expect_value(t, len(errors), 1)
		if len(errors) == 1 {
			testing.expect_value(t, errors[0].code, lint_core.DIAG_X_LINT_PLUGIN_PATH_ESCAPE)
		}
	}
}

@(test)
test_missing_build_fail_missing_sym_and_abi_mismatch :: proc(t: ^testing.T) {
	alloc := context.allocator
	root, cache_dir := _make_temp_workspace(t)
	defer {
		_ = os.remove_all(root)
		delete(root, alloc)
		delete(cache_dir, alloc)
	}

	plugins_dir, _ := os.join_path({root, ".mimir", "plugins"}, alloc)
	defer delete(plugins_dir, alloc)
	testing.expect(t, os.make_directory_all(plugins_dir) == nil, "create plugins dir")

	// 1. Missing plugin -> X17103.
	{
		errors := make([dynamic]Plugin_Load_Error, 0, 2, alloc)
		defer plugin_load_errors_destroy(&errors, alloc)
		reg := [?]string{".mimir/plugins/missing.odin"}
		opts := Plugin_Host_Options{
			project_root       = root,
			registered_plugins = reg[:],
			cache_dir          = cache_dir,
			check_unregistered = false,
		}
		host, ok := plugin_host_load(opts, &errors, alloc)
		defer plugin_host_destroy(&host)
		testing.expect(t, !ok, "missing plugin must fail")
		testing.expect_value(t, len(errors), 1)
		if len(errors) == 1 {
			testing.expect_value(t, errors[0].code, lint_core.DIAG_X_LINT_PLUGIN_NOT_FOUND)
		}
	}

	// 2. Broken syntax plugin -> X17104.
	broken_file, _ := os.join_path({plugins_dir, "broken.odin"}, alloc)
	defer delete(broken_file, alloc)
	testing.expect(t, os.write_entire_file(broken_file, "package broken\nfunc ??? {{{ invalid\n") == nil, "write broken")
	{
		errors := make([dynamic]Plugin_Load_Error, 0, 2, alloc)
		defer plugin_load_errors_destroy(&errors, alloc)
		reg := [?]string{".mimir/plugins/broken.odin"}
		opts := Plugin_Host_Options{
			project_root       = root,
			registered_plugins = reg[:],
			cache_dir          = cache_dir,
			check_unregistered = false,
		}
		host, ok := plugin_host_load(opts, &errors, alloc)
		defer plugin_host_destroy(&host)
		testing.expect(t, !ok, "broken plugin must fail build")
		testing.expect_value(t, len(errors), 1)
		if len(errors) == 1 {
			testing.expect_value(t, errors[0].code, lint_core.DIAG_X_LINT_PLUGIN_BUILD_FAILED)
			testing.expect(t, len(errors[0].message) > 20, "build failure should include compiler stderr")
		}
	}

	// 3. Missing required C-ABI symbols -> X17105.
	nosym_file, _ := os.join_path({plugins_dir, "nosym.odin"}, alloc)
	defer delete(nosym_file, alloc)
	testing.expect(t, os.write_entire_file(nosym_file, _MISSING_SYM_PLUGIN_SRC) == nil, "write nosym")
	{
		errors := make([dynamic]Plugin_Load_Error, 0, 2, alloc)
		defer plugin_load_errors_destroy(&errors, alloc)
		reg := [?]string{".mimir/plugins/nosym.odin"}
		opts := Plugin_Host_Options{
			project_root       = root,
			registered_plugins = reg[:],
			cache_dir          = cache_dir,
			check_unregistered = false,
		}
		host, ok := plugin_host_load(opts, &errors, alloc)
		defer plugin_host_destroy(&host)
		testing.expect(t, !ok, "missing symbols must fail load")
		testing.expect_value(t, len(errors), 1)
		if len(errors) == 1 {
			testing.expect_value(t, errors[0].code, lint_core.DIAG_X_LINT_PLUGIN_LOAD_FAILED)
		}
	}

	// 4. ABI version mismatch (abi_version = 999) -> X17106.
	bad_abi_file, _ := os.join_path({plugins_dir, "bad_abi.odin"}, alloc)
	defer delete(bad_abi_file, alloc)
	testing.expect(t, os.write_entire_file(bad_abi_file, _BAD_ABI_PLUGIN_SRC) == nil, "write bad_abi")
	{
		errors := make([dynamic]Plugin_Load_Error, 0, 2, alloc)
		defer plugin_load_errors_destroy(&errors, alloc)
		reg := [?]string{".mimir/plugins/bad_abi.odin"}
		opts := Plugin_Host_Options{
			project_root       = root,
			registered_plugins = reg[:],
			cache_dir          = cache_dir,
			check_unregistered = false,
		}
		host, ok := plugin_host_load(opts, &errors, alloc)
		defer plugin_host_destroy(&host)
		testing.expect(t, !ok, "ABI mismatch must fail load")
		testing.expect_value(t, len(errors), 1)
		if len(errors) == 1 {
			testing.expect_value(t, errors[0].code, lint_core.DIAG_X_LINT_PLUGIN_ABI_MISMATCH)
		}
	}
}

@(test)
test_code_spoofing_and_span_clamping_guard :: proc(t: ^testing.T) {
	alloc := context.allocator
	root, cache_dir := _make_temp_workspace(t)
	defer {
		_ = os.remove_all(root)
		delete(root, alloc)
		delete(cache_dir, alloc)
	}

	plugins_dir, _ := os.join_path({root, ".mimir", "plugins"}, alloc)
	defer delete(plugins_dir, alloc)
	testing.expect(t, os.make_directory_all(plugins_dir) == nil, "create plugins dir")

	spoof_file, _ := os.join_path({plugins_dir, "spoof.odin"}, alloc)
	defer delete(spoof_file, alloc)
	testing.expect(t, os.write_entire_file(spoof_file, _SPOOF_PLUGIN_SRC) == nil, "write spoof.odin")

	reg := [?]string{".mimir/plugins/spoof.odin"}
	errors := make([dynamic]Plugin_Load_Error, 0, 4, alloc)
	defer plugin_load_errors_destroy(&errors, alloc)

	opts := default_plugin_host_options(root, reg[:])
	opts.cache_dir = cache_dir

	host, ok := plugin_host_load(opts, &errors, alloc)
	defer plugin_host_destroy(&host)
	testing.expect(t, ok, "spoof plugin should load cleanly")

	src := "const a = 1;"
	bag: diag.Diag_Bag
	testing.expect(t, diag.bag_init(&bag, {}, alloc) == .None, "bag_init")
	defer diag.bag_destroy(&bag)

	plugin_host_run_file(&host, "test.js", src, MIMIR_DIALECT_JS, nil, nil, nil, &bag, alloc)

	testing.expect_value(t, len(bag.items), 3)
	if len(bag.items) == 3 {
		// 1. Code 10001 clamped to 18001, span 9999..5000 clamped to len(src)..len(src).
		testing.expect_value(t, bag.items[0].code, lint_core.DIAG_X_LINT_PLUGIN_DEFAULT)
		testing.expect_value(t, bag.items[0].span, sp.from_bounds(u32(len(src)), u32(len(src))))
		testing.expect_value(t, bag.items[0].tag, "plugin/spoof-builtin")

		// 2. Code 0 defaulted to 18001.
		testing.expect_value(t, bag.items[1].code, lint_core.DIAG_X_LINT_PLUGIN_DEFAULT)
		testing.expect_value(t, bag.items[1].severity, diag.Severity.Warning)
		testing.expect_value(t, bag.items[1].tag, "plugin/zero-code")

		// 3. Valid custom code 18042 preserved verbatim, existing `plugin/` prefix not doubled.
		testing.expect_value(t, bag.items[2].code, diag.Diag_Code(18042))
		testing.expect_value(t, bag.items[2].tag, "plugin/custom-42")
	}
}

@(test)
test_concurrent_run_and_partial_load_cleanup :: proc(t: ^testing.T) {
	alloc := context.allocator
	root, cache_dir := _make_temp_workspace(t)
	defer {
		_ = os.remove_all(root)
		delete(root, alloc)
		delete(cache_dir, alloc)
	}

	plugins_dir, _ := os.join_path({root, ".mimir", "plugins"}, alloc)
	defer delete(plugins_dir, alloc)
	testing.expect(t, os.make_directory_all(plugins_dir) == nil, "create plugins dir")

	good_file, _ := os.join_path({plugins_dir, "no_foo.odin"}, alloc)
	defer delete(good_file, alloc)
	testing.expect(t, os.write_entire_file(good_file, _NO_FOO_PLUGIN_SRC) == nil, "write no_foo.odin")

	bad_file, _ := os.join_path({plugins_dir, "bad_abi.odin"}, alloc)
	defer delete(bad_file, alloc)
	testing.expect(t, os.write_entire_file(bad_file, _BAD_ABI_PLUGIN_SRC) == nil, "write bad_abi.odin")

	// 1. Partial load failure (1st succeeds, 2nd fails ABI check) must unload 1st plugin with zero leaks.
	{
		errors := make([dynamic]Plugin_Load_Error, 0, 4, alloc)
		defer plugin_load_errors_destroy(&errors, alloc)
		reg := [?]string{".mimir/plugins/no_foo.odin", ".mimir/plugins/bad_abi.odin"}
		opts := default_plugin_host_options(root, reg[:])
		opts.cache_dir = cache_dir
		host, ok := plugin_host_load(opts, &errors, alloc)
		defer plugin_host_destroy(&host)
		testing.expect(t, !ok, "partial failure must fail overall host load")
		testing.expect_value(t, len(host.plugins), 0)
		testing.expect_value(t, len(errors), 1)
		if len(errors) == 1 {
			testing.expect_value(t, errors[0].code, lint_core.DIAG_X_LINT_PLUGIN_ABI_MISMATCH)
		}
	}

	// 2. Concurrent read-only execution across 4 worker threads on a shared Plugin_Host.
	{
		errors := make([dynamic]Plugin_Load_Error, 0, 2, alloc)
		defer plugin_load_errors_destroy(&errors, alloc)
		reg := [?]string{".mimir/plugins/no_foo.odin"}
		opts := Plugin_Host_Options{
			project_root       = root,
			registered_plugins = reg[:],
			cache_dir          = cache_dir,
			check_unregistered = false,
		}
		host, ok := plugin_host_load(opts, &errors, alloc)
		defer plugin_host_destroy(&host)
		testing.expect(t, ok, "good plugin should load from cache")

		Worker_Arg :: struct {
			host:  ^Plugin_Host,
			count: int,
		}

		worker_proc :: proc(th: ^thread.Thread) {
			arg := (^Worker_Arg)(th.data)
			bag: diag.Diag_Bag
			if diag.bag_init(&bag, {}, context.allocator) != .None {
				return
			}
			defer diag.bag_destroy(&bag)
			for _ in 0 ..< 16 {
				diag.bag_reset(&bag)
				plugin_host_run_file(
					arg.host,
					"worker.js",
					"const a = FORBIDDEN_TOKEN; const b = FORBIDDEN_TOKEN;\n",
					MIMIR_DIALECT_JS,
					nil,
					nil,
					nil,
					&bag,
					context.allocator,
				)
				arg.count += len(bag.items)
			}
		}

		NUM_WORKERS :: 4
		args: [NUM_WORKERS]Worker_Arg
		threads: [NUM_WORKERS]^thread.Thread
		for i in 0 ..< NUM_WORKERS {
			args[i].host = &host
			threads[i] = thread.create(worker_proc)
			threads[i].data = &args[i]
			thread.start(threads[i])
		}
		for i in 0 ..< NUM_WORKERS {
			thread.join(threads[i])
			thread.destroy(threads[i])
			testing.expect_value(t, args[i].count, 32)
		}
	}
}

@(private = "file")
_FUZZ_HOSTILE_PLUGIN_SRC :: `package plugin_fuzz_hostile

Mimir_Str :: struct {
	ptr:  [^]u8,
	len:  u32,
	_pad: u32,
}

Mimir_Span :: struct {
	start: u32,
	end:   u32,
}

Mimir_Plugin_Fix_Edit :: struct {
	start:       u32,
	end:         u32,
	replacement: Mimir_Str,
}

Mimir_Plugin_Diag :: struct {
	code:       u16,
	severity:   u8,
	fix_kind:   u8,
	_pad0:      u32,
	span:       Mimir_Span,
	rule_name:  Mimir_Str,
	message:    Mimir_Str,
	fix_desc:   Mimir_Str,
	edits:      [^]Mimir_Plugin_Fix_Edit,
	edit_count: u32,
	_pad1:      u32,
}

Mimir_Plugin_Info :: struct {
	abi_version:  u32,
	dialect_mask: u32,
	name:         Mimir_Str,
	version:      Mimir_Str,
}

Mimir_Plugin_Emit_Fn :: #type proc "c" (host_ctx: rawptr, diag: ^Mimir_Plugin_Diag)

@(private = "file")
_bad_meta_name := [?]u8{'f', 'u', 'z', 0xFF, 0x00, 'z'}

@(export)
mimir_plugin_info :: proc "c" () -> Mimir_Plugin_Info {
	ver := "1.0"
	return Mimir_Plugin_Info{
		abi_version  = 1,
		dialect_mask = 0xFFFF_FFFF,
		name         = Mimir_Str{ptr = &_bad_meta_name[0], len = u32(len(_bad_meta_name))},
		version      = Mimir_Str{ptr = raw_data(ver), len = u32(len(ver))},
	}
}

@(export)
mimir_plugin_lint :: proc "c" (file: rawptr, emit: Mimir_Plugin_Emit_Fn, host_ctx: rawptr) {
	_ = file
	if emit == nil {
		return
	}

	// 1. nil pointers with absurd non-zero lengths + edit_count > 0 with nil edits pointer.
	d1 := Mimir_Plugin_Diag{
		code       = 18010,
		severity   = 2,
		fix_kind   = 1,
		span       = Mimir_Span{start = 0, end = 4},
		rule_name  = Mimir_Str{ptr = nil, len = 0xFFFF_FFFF},
		message    = Mimir_Str{ptr = nil, len = 12345},
		fix_desc   = Mimir_Str{ptr = nil, len = 999},
		edits      = nil,
		edit_count = 0xFFFF_FFFF,
	}
	emit(host_ctx, &d1)

	// 2. Huge edit_count (0xFFFF_FFFF) with non-nil edits pointer -> must NOT OOM, drops fix atomically.
	ok_repl := "ok"
	e_ok := Mimir_Plugin_Fix_Edit{
		start       = 0,
		end         = 2,
		replacement = Mimir_Str{ptr = raw_data(ok_repl), len = u32(len(ok_repl))},
	}
	r2 := "huge-edits"
	d2 := Mimir_Plugin_Diag{
		code       = 18011,
		severity   = 1,
		fix_kind   = 1,
		span       = Mimir_Span{start = 0, end = 2},
		rule_name  = Mimir_Str{ptr = raw_data(r2), len = u32(len(r2))},
		edits      = &e_ok,
		edit_count = 0xFFFF_FFFF,
	}
	emit(host_ctx, &d2)

	// 3. Inverted edit span (start > end) & OOB edit -> drops corrupted fix atomically.
	e_bad := [2]Mimir_Plugin_Fix_Edit{
		{start = 8, end = 2, replacement = Mimir_Str{ptr = raw_data(ok_repl), len = 2}},
		{start = 0, end = 9999, replacement = Mimir_Str{ptr = raw_data(ok_repl), len = 2}},
	}
	r3 := "bad-edit-span"
	d3 := Mimir_Plugin_Diag{
		code       = 18012,
		severity   = 1,
		fix_kind   = 1,
		span       = Mimir_Span{start = 0, end = 2},
		rule_name  = Mimir_Str{ptr = raw_data(r3), len = u32(len(r3))},
		edits      = raw_data(e_bad[:]),
		edit_count = 2,
	}
	emit(host_ctx, &d3)

	// 4. Giant rule_name (400 bytes) + invalid UTF-8 + embedded NUL in message + unknown fix_kind = 99.
	giant_rule: [400]u8
	for i in 0 ..< len(giant_rule) {
		giant_rule[i] = 'x'
	}
	bad_msg := [?]u8{'b', 'a', 'd', 0xFF, 0xFE, 0x00, 'm', 's', 'g'}
	d4 := Mimir_Plugin_Diag{
		code       = 18013,
		severity   = 2,
		fix_kind   = 99,
		span       = Mimir_Span{start = 1, end = 5},
		rule_name  = Mimir_Str{ptr = raw_data(giant_rule[:]), len = u32(len(giant_rule))},
		message    = Mimir_Str{ptr = raw_data(bad_msg[:]), len = u32(len(bad_msg))},
		edits      = &e_ok,
		edit_count = 1,
	}
	emit(host_ctx, &d4)
}
`

@(test)
test_redteam_abi_fuzzing_caps_and_utf8_sanitization :: proc(t: ^testing.T) {
	alloc := context.allocator
	root, cache_dir := _make_temp_workspace(t)
	defer {
		_ = os.remove_all(root)
		delete(root, alloc)
		delete(cache_dir, alloc)
	}

	plugins_dir, _ := os.join_path({root, ".mimir", "plugins"}, alloc)
	defer delete(plugins_dir, alloc)
	testing.expect(t, os.make_directory_all(plugins_dir) == nil)

	fuzz_file, _ := os.join_path({plugins_dir, "fuzz.odin"}, alloc)
	defer delete(fuzz_file, alloc)
	testing.expect(t, os.write_entire_file(fuzz_file, _FUZZ_HOSTILE_PLUGIN_SRC) == nil)

	reg := [?]string{".mimir/plugins/fuzz.odin"}
	errors := make([dynamic]Plugin_Load_Error, 0, 4, alloc)
	defer plugin_load_errors_destroy(&errors, alloc)

	opts := default_plugin_host_options(root, reg[:])
	opts.cache_dir = cache_dir

	host, ok := plugin_host_load(opts, &errors, alloc)
	defer plugin_host_destroy(&host)
	err_msg := errors[0].message if len(errors) > 0 else ""
	testing.expectf(t, ok, "hostile fuzz plugin should load safely with sanitized metadata (err=%s)", err_msg)
	testing.expect_value(t, len(host.plugins), 1)
	if len(host.plugins) == 1 {
		testing.expect(t, utf8.valid_string(host.plugins[0].name), "plugin name must be sanitized to valid UTF-8")
		testing.expect(t, !strings.contains(host.plugins[0].name, "\x00"), "plugin name must not contain NUL")
	}

	bag: diag.Diag_Bag
	testing.expect(t, diag.bag_init(&bag, {unlimited = true}, alloc) == .None)
	defer diag.bag_destroy(&bag)

	plugin_host_run_file(&host, "fuzz.js", "const a = 1;", MIMIR_DIALECT_JS, nil, nil, nil, &bag, alloc)
	testing.expect_value(t, len(bag.items), 4)
	if len(bag.items) == 4 {
		// All 4 diagnostics must have valid UTF-8 strings, zero NUL bytes, and ZERO corrupted fixes!
		for &d in bag.items {
			testing.expect(t, utf8.valid_string(d.tag), "tag must be valid UTF-8")
			testing.expect(t, utf8.valid_string(d.hint), "hint must be valid UTF-8")
			testing.expect(t, !strings.contains(d.tag, "\x00"), "tag must not contain NUL")
			testing.expect(t, !strings.contains(d.hint, "\x00"), "hint must not contain NUL")
			testing.expect_value(t, diag.diag_fix_count(&d), 0)
		}
		// Giant 400-byte rule_name must be capped to `len("plugin/") + MAX_PLUGIN_RULE_NAME_LEN`.
		testing.expect(t, len(bag.items[3].tag) <= len("plugin/") + int(MAX_PLUGIN_RULE_NAME_LEN))
	}
}

@(test)
test_redteam_duplicate_registration_nested_paths_and_concurrent_build :: proc(t: ^testing.T) {
	alloc := context.allocator
	root, cache_dir := _make_temp_workspace(t)
	defer {
		_ = os.remove_all(root)
		delete(root, alloc)
		delete(cache_dir, alloc)
	}

	sub_dir, _ := os.join_path({root, ".mimir", "plugins", "sub"}, alloc)
	defer delete(sub_dir, alloc)
	testing.expect(t, os.make_directory_all(sub_dir) == nil)

	rule_file, _ := os.join_path({sub_dir, "rule.odin"}, alloc)
	defer delete(rule_file, alloc)
	testing.expect(t, os.write_entire_file(rule_file, _NO_FOO_PLUGIN_SRC) == nil)

	// 1. Duplicate + mixed POSIX/Windows/dot-segment entries must normalize, pass registry check,
	//    and load ONCE without duplicating diagnostics!
	reg := [?]string{
		".mimir/plugins/sub/rule.odin",
		"./.mimir/plugins/sub/rule.odin",
		".mimir/./plugins/sub/./rule.odin",
		".mimir\\plugins\\sub\\rule.odin",
	}
	errors := make([dynamic]Plugin_Load_Error, 0, 4, alloc)
	defer plugin_load_errors_destroy(&errors, alloc)

	opts := default_plugin_host_options(root, reg[:])
	opts.cache_dir = cache_dir
	host, ok := plugin_host_load(opts, &errors, alloc)
	defer plugin_host_destroy(&host)
	testing.expect(t, ok, "duplicate normalized entries should load cleanly")
	testing.expect_value(t, len(errors), 0)
	testing.expect_value(t, len(host.plugins), 1)

	bag: diag.Diag_Bag
	testing.expect(t, diag.bag_init(&bag, {}, alloc) == .None)
	defer diag.bag_destroy(&bag)
	plugin_host_run_file(&host, "app.js", "const x = FORBIDDEN_TOKEN;\n", MIMIR_DIALECT_JS, nil, nil, nil, &bag, alloc)
	testing.expect_value(t, len(bag.items), 1)

	// 2. Windows drive-letter & backslash traversal must be rejected with X17102.
	for bad in ([?]string{"C:\\evil.odin", "\\\\server\\share\\evil.odin", ".mimir\\plugins\\..\\..\\evil.odin"}) {
		perrs := make([dynamic]Plugin_Load_Error, 0, 2, alloc)
		defer plugin_load_errors_destroy(&perrs, alloc)
		res_p, res_ok := resolve_plugin_path(root, bad, &perrs, alloc)
		defer if len(res_p) > 0 { delete(res_p, alloc) }
		testing.expect(t, !res_ok)
		testing.expect_value(t, len(perrs), 1)
		if len(perrs) == 1 {
			testing.expect_value(t, perrs[0].code, lint_core.DIAG_X_LINT_PLUGIN_PATH_ESCAPE)
		}
	}

	// 3. Concurrent cold cache compilation across 4 threads into a fresh cache dir must all succeed cleanly!
	fresh_cache, _ := os.join_path({root, "concurrent_cache"}, alloc)
	defer delete(fresh_cache, alloc)

	Build_Arg :: struct {
		abs_plugin: string,
		cache_dir:  string,
		ok:         bool,
	}

	build_worker :: proc(th: ^thread.Thread) {
		arg := (^Build_Arg)(th.data)
		errs := make([dynamic]Plugin_Load_Error, 0, 2, context.allocator)
		defer plugin_load_errors_destroy(&errs, context.allocator)
		so_p, _, built := ensure_plugin_built(arg.abs_plugin, arg.cache_dir, "", &errs, context.allocator)
		if len(so_p) > 0 {
			delete(so_p, context.allocator)
		}
		arg.ok = built && len(errs) == 0
	}

	BUILD_WORKERS :: 4
	b_args: [BUILD_WORKERS]Build_Arg
	b_threads: [BUILD_WORKERS]^thread.Thread
	for i in 0 ..< BUILD_WORKERS {
		b_args[i] = Build_Arg{abs_plugin = rule_file, cache_dir = fresh_cache}
		b_threads[i] = thread.create(build_worker)
		b_threads[i].data = &b_args[i]
		thread.start(b_threads[i])
	}
	for i in 0 ..< BUILD_WORKERS {
		thread.join(b_threads[i])
		thread.destroy(b_threads[i])
		testing.expect(t, b_args[i].ok, "concurrent cache build must succeed atomically")
	}
}

@(test)
test_plugin_rule_severity_overrides :: proc(t: ^testing.T) {
	alloc := context.allocator
	root, cache_dir := _make_temp_workspace(t)
	defer {
		_ = os.remove_all(root)
		delete(root, alloc)
		delete(cache_dir, alloc)
	}

	plug_dir, _ := os.join_path({root, ".mimir", "plugins"}, alloc)
	defer delete(plug_dir, alloc)
	testing.expect(t, os.make_directory_all(plug_dir) == nil)

	rule_file, _ := os.join_path({plug_dir, "no_foo.odin"}, alloc)
	defer delete(rule_file, alloc)
	testing.expect(t, os.write_entire_file(rule_file, _NO_FOO_PLUGIN_SRC) == nil)

	reg := [1]string{".mimir/plugins/no_foo.odin"}
	opts := default_plugin_host_options(root, reg[:])
	opts.cache_dir = cache_dir

	errs := make([dynamic]Plugin_Load_Error, 0, 2, alloc)
	defer plugin_load_errors_destroy(&errs, alloc)

	host, loaded := plugin_host_load(opts, &errs, alloc)
	testing.expect(t, loaded)
	defer plugin_host_destroy(&host)

	src := "const x = FORBIDDEN_TOKEN;\n"
	sf, _ := source.from_string(sp.SOURCE_ID_FIRST, "app.js", src, source.descriptor_js())
	rules := lint_core.default_rule_config()

	// 1. `"plugin/no-foo" = .Off` suppresses plugin diagnostic.
	{
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, diag.Bag_Options{unlimited = true}, alloc)
		bag.owns_cloned_strings = true
		defer diag.bag_destroy(&bag)
		ovs := [1]lint_core.Rule_Override{{pattern = "plugin/no-foo", severity = .Off}}
		plugin_host_run_file(&host, "app.js", src, MIMIR_DIALECT_JS, nil, &sf, &rules, &bag, alloc, ovs[:])
		testing.expect_value(t, len(bag.items), 0)
	}

	// 2. `"plugin/*" = .Off` followed by `"plugin/no-foo" = .Error` re-enables as Error.
	{
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, diag.Bag_Options{unlimited = true}, alloc)
		bag.owns_cloned_strings = true
		defer diag.bag_destroy(&bag)
		ovs := [2]lint_core.Rule_Override{
			{pattern = "plugin/*", severity = .Off},
			{pattern = "plugin/no-foo", severity = .Error},
		}
		plugin_host_run_file(&host, "app.js", src, MIMIR_DIALECT_JS, nil, &sf, &rules, &bag, alloc, ovs[:])
		testing.expect_value(t, len(bag.items), 1)
		if len(bag.items) == 1 {
			testing.expect_value(t, bag.items[0].severity, diag.Severity.Error)
			testing.expect_value(t, bag.items[0].tag, "plugin/no-foo")
		}
	}
}

@(test)
test_unregistered_plugin_exempts_test_odin :: proc(t: ^testing.T) {
	alloc := context.allocator
	root, cache_dir := _make_temp_workspace(t)
	defer {
		_ = os.remove_all(root)
		delete(root, alloc)
		delete(cache_dir, alloc)
	}

	nested_dir, _ := os.join_path({root, ".mimir", "plugins", "nested"}, alloc)
	defer delete(nested_dir, alloc)
	testing.expect(t, os.make_directory_all(nested_dir) == nil, "create nested plugins dir")

	// Registered plugin + unregistered `*_test.odin` unit test files (top-level & nested).
	reg_file, _ := os.join_path({root, ".mimir", "plugins", "no_foo.odin"}, alloc)
	defer delete(reg_file, alloc)
	testing.expect(t, os.write_entire_file(reg_file, _NO_FOO_PLUGIN_SRC) == nil, "write no_foo.odin")

	test_file, _ := os.join_path({root, ".mimir", "plugins", "no_foo_test.odin"}, alloc)
	defer delete(test_file, alloc)
	testing.expect(t, os.write_entire_file(test_file, "package plugin_no_foo\n") == nil, "write no_foo_test.odin")

	nested_test, _ := os.join_path({nested_dir, "helper_test.odin"}, alloc)
	defer delete(nested_test, alloc)
	testing.expect(t, os.write_entire_file(nested_test, "package plugin_nested\n") == nil, "write helper_test.odin")

	registered := [1]string{".mimir/plugins/no_foo.odin"}

	// 1. `*_test.odin` files MUST NOT trigger X17101.
	{
		errors := make([dynamic]Plugin_Load_Error, 0, 4, alloc)
		defer plugin_load_errors_destroy(&errors, alloc)
		ok := check_unregistered_plugins(root, registered[:], &errors, alloc)
		testing.expect(t, ok, "*_test.odin files in .mimir/plugins/ must be exempted from X17101")
		testing.expect_value(t, len(errors), 0)
	}

	// 2. Adding a regular unregistered `.odin` file (`rogue.odin`) MUST still fail fast with X17101.
	rogue_file, _ := os.join_path({root, ".mimir", "plugins", "rogue.odin"}, alloc)
	defer delete(rogue_file, alloc)
	testing.expect(t, os.write_entire_file(rogue_file, "package rogue\n") == nil, "write rogue.odin")

	{
		errors := make([dynamic]Plugin_Load_Error, 0, 4, alloc)
		defer plugin_load_errors_destroy(&errors, alloc)
		ok := check_unregistered_plugins(root, registered[:], &errors, alloc)
		testing.expect(t, !ok, "regular unregistered rogue.odin must still fail with X17101")
		testing.expect_value(t, len(errors), 1)
		if len(errors) == 1 {
			testing.expect_value(t, errors[0].code, lint_core.DIAG_X_LINT_UNREGISTERED_PLUGIN)
			testing.expect_value(t, errors[0].plugin_path, ".mimir/plugins/rogue.odin")
		}
	}
}

@(test)
test_all_13_dialect_ids_match_abi_and_skill_docs :: proc(t: ^testing.T) {
	PLUGIN_DOCS :: #load("../../../skills/mimir/references/plugins.md", string)

	Dialect_Spec :: struct {
		id:           u8,
		mask:         u32,
		expected_row: string,
	}

	specs := [13]Dialect_Spec{
		{MIMIR_DIALECT_JS, MIMIR_DIALECT_MASK_JS, "| `1` | `u32(1) << 0` (`0x0001`) | JS "},
		{MIMIR_DIALECT_TS, MIMIR_DIALECT_MASK_TS, "| `2` | `u32(1) << 1` (`0x0002`) | TS "},
		{MIMIR_DIALECT_JSX, MIMIR_DIALECT_MASK_JSX, "| `3` | `u32(1) << 2` (`0x0004`) | JSX "},
		{MIMIR_DIALECT_TSX, MIMIR_DIALECT_MASK_TSX, "| `4` | `u32(1) << 3` (`0x0008`) | TSX "},
		{MIMIR_DIALECT_HTML, MIMIR_DIALECT_MASK_HTML, "| `5` | `u32(1) << 4` (`0x0010`) | HTML "},
		{MIMIR_DIALECT_CSS, MIMIR_DIALECT_MASK_CSS, "| `6` | `u32(1) << 5` (`0x0020`) | CSS "},
		{MIMIR_DIALECT_SVELTE, MIMIR_DIALECT_MASK_SVELTE, "| `7` | `u32(1) << 6` (`0x0040`) | Svelte "},
		{MIMIR_DIALECT_ASTRO, MIMIR_DIALECT_MASK_ASTRO, "| `8` | `u32(1) << 7` (`0x0080`) | Astro "},
		{MIMIR_DIALECT_JSON, MIMIR_DIALECT_MASK_JSON, "| `9` | `u32(1) << 8` (`0x0100`) | JSON "},
		{MIMIR_DIALECT_TOML, MIMIR_DIALECT_MASK_TOML, "| `10` | `u32(1) << 9` (`0x0200`) | TOML "},
		{MIMIR_DIALECT_YAML, MIMIR_DIALECT_MASK_YAML, "| `11` | `u32(1) << 10` (`0x0400`) | YAML "},
		{MIMIR_DIALECT_XML, MIMIR_DIALECT_MASK_XML, "| `12` | `u32(1) << 11` (`0x0800`) | XML "},
		{MIMIR_DIALECT_MARKDOWN, MIMIR_DIALECT_MASK_MARKDOWN, "| `13` | `u32(1) << 12` (`0x1000`) | Markdown "},
	}

	testing.expect_value(t, dialect_to_mask(0), u32(0))
	testing.expect_value(t, dialect_to_mask(14), u32(0))

	for spec, idx in specs {
		testing.expect_value(t, spec.id, u8(idx + 1))
		expected_mask := u32(1) << u32(spec.id - 1)
		testing.expect_value(t, spec.mask, expected_mask)
		testing.expect_value(t, dialect_to_mask(spec.id), expected_mask)
		testing.expectf(
			t,
			strings.contains(PLUGIN_DOCS, spec.expected_row),
			"skills/mimir/references/plugins.md must contain exact dialect row: %s",
			spec.expected_row,
		)
	}
}

@(private = "file")
_UTF8_BOUNDARY_PLUGIN_SRC :: `package plugin_utf8_boundary

Mimir_Str :: struct {
	ptr:  [^]u8,
	len:  u32,
	_pad: u32,
}

Mimir_Span :: struct {
	start: u32,
	end:   u32,
}

Mimir_Plugin_Token :: struct {
	kind:  u16,
	_pad:  u16,
	start: u32,
	end:   u32,
}

Mimir_Plugin_Fix_Edit :: struct {
	start:       u32,
	end:         u32,
	replacement: Mimir_Str,
}

Mimir_Plugin_Diag :: struct {
	code:       u16,
	severity:   u8,
	fix_kind:   u8,
	_pad0:      u32,
	span:       Mimir_Span,
	rule_name:  Mimir_Str,
	message:    Mimir_Str,
	fix_desc:   Mimir_Str,
	edits:      [^]Mimir_Plugin_Fix_Edit,
	edit_count: u32,
	_pad1:      u32,
}

Mimir_Plugin_File_View :: struct {
	path:        Mimir_Str,
	src:         Mimir_Str,
	dialect:     u8,
	_pad0:       [3]u8,
	line_count:  u32,
	tokens:      [^]Mimir_Plugin_Token,
	token_count: u32,
	_pad1:       u32,
}

Mimir_Plugin_Info :: struct {
	abi_version:  u32,
	dialect_mask: u32,
	name:         Mimir_Str,
	version:      Mimir_Str,
}

Mimir_Plugin_Emit_Fn :: #type proc "c" (host_ctx: rawptr, diag: ^Mimir_Plugin_Diag)

@(private = "file")
_str :: #force_inline proc "contextless" (s: string) -> Mimir_Str {
	if len(s) == 0 {
		return {}
	}
	return Mimir_Str{ptr = raw_data(s), len = u32(len(s))}
}

@(export)
mimir_plugin_info :: proc "c" () -> Mimir_Plugin_Info {
	return Mimir_Plugin_Info{
		abi_version  = 1,
		dialect_mask = 0xFFFF_FFFF,
		name         = _str("utf8-boundary"),
		version      = _str("1.0.0"),
	}
}

@(export)
mimir_plugin_lint :: proc "c" (file: ^Mimir_Plugin_File_View, emit: Mimir_Plugin_Emit_Fn, ctx: rawptr) {
	// Target source: const s = "café"; -> 'é' is 2 bytes at [14, 16), byte 15 is continuation 0xA9!
	if file == nil || emit == nil || file.src.len < 16 { return }

	e1 := Mimir_Plugin_Fix_Edit{start = 15, end = 16, replacement = _str("e")}
	d1 := Mimir_Plugin_Diag{
		code = 18050, severity = 1, fix_kind = 1,
		span = {14, 16}, rule_name = _str("bad-start"),
		message = _str("utf8 test"), edits = &e1, edit_count = 1,
	}
	emit(ctx, &d1)

	e2 := Mimir_Plugin_Fix_Edit{start = 14, end = 15, replacement = _str("e")}
	d2 := Mimir_Plugin_Diag{
		code = 18051, severity = 1, fix_kind = 1,
		span = {14, 16}, rule_name = _str("bad-end"),
		message = _str("utf8 test"), edits = &e2, edit_count = 1,
	}
	emit(ctx, &d2)

	e3 := Mimir_Plugin_Fix_Edit{start = 14, end = 16, replacement = _str("e")}
	d3 := Mimir_Plugin_Diag{
		code = 18052, severity = 1, fix_kind = 1,
		span = {14, 16}, rule_name = _str("good-boundary"),
		message = _str("utf8 test"), edits = &e3, edit_count = 1,
	}
	emit(ctx, &d3)
}
`

@(test)
test_plugin_utf8_codepoint_boundary_edit_rejection :: proc(t: ^testing.T) {
	alloc := context.allocator
	root, cache_dir := _make_temp_workspace(t)
	defer {
		_ = os.remove_all(root)
		delete(root, alloc)
		delete(cache_dir, alloc)
	}

	plugins_dir, _ := os.join_path({root, ".mimir", "plugins"}, alloc)
	defer delete(plugins_dir, alloc)
	testing.expect(t, os.make_directory_all(plugins_dir) == nil, "create plugins dir")

	plug_file, _ := os.join_path({plugins_dir, "utf8_boundary.odin"}, alloc)
	defer delete(plug_file, alloc)
	testing.expect(t, os.write_entire_file(plug_file, _UTF8_BOUNDARY_PLUGIN_SRC) == nil, "write utf8_boundary.odin")

	reg := [?]string{".mimir/plugins/utf8_boundary.odin"}
	errors := make([dynamic]Plugin_Load_Error, 0, 4, alloc)
	defer plugin_load_errors_destroy(&errors, alloc)

	opts := default_plugin_host_options(root, reg[:])
	opts.cache_dir = cache_dir

	host, ok := plugin_host_load(opts, &errors, alloc)
	defer plugin_host_destroy(&host)
	testing.expect(t, ok, "utf8_boundary plugin should load cleanly")

	src := "const s = \"café\";"
	bag: diag.Diag_Bag
	testing.expect(t, diag.bag_init(&bag, {}, alloc) == .None, "bag_init")
	defer diag.bag_destroy(&bag)

	plugin_host_run_file(&host, "test.js", src, MIMIR_DIALECT_JS, nil, nil, nil, &bag, alloc)
	testing.expect_value(t, len(bag.items), 3)
	if len(bag.items) == 3 {
		testing.expect_value(t, diag.diag_fix_count(&bag.items[0]), 0)
		testing.expect_value(t, diag.diag_fix_count(&bag.items[1]), 0)
		testing.expect_value(t, diag.diag_fix_count(&bag.items[2]), 1)
	}
}


