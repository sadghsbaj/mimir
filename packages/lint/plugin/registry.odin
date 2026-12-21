#+vet explicit-allocators
package lint_plugin

import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "mimir:diag"
import lint_core "mimir_lint:core"

// Structured error reported while discovering, validating, building, or loading plugins.
Plugin_Load_Error :: struct {
	code:        diag.Diag_Code,
	plugin_path: string,
	message:     string,
}

// Free owned strings inside a single Plugin_Load_Error and zero it.
plugin_load_error_destroy :: proc(e: ^Plugin_Load_Error, alloc := context.allocator) {
	if e == nil {
		return
	}
	if len(e.plugin_path) > 0 {
		delete(e.plugin_path, alloc)
	}
	if len(e.message) > 0 {
		delete(e.message, alloc)
	}
	e^ = {}
}

// Free all owned strings inside errors and delete the backing dynamic array.
plugin_load_errors_destroy :: proc(errors: ^[dynamic]Plugin_Load_Error, alloc := context.allocator) {
	if errors == nil {
		return
	}
	for &e in errors^ {
		plugin_load_error_destroy(&e, alloc)
	}
	delete(errors^)
	errors^ = nil
}

// Walk `<project_root>/.mimir/plugins` recursively and verify every discovered `*.odin` file
// (excluding standard Odin unit test files ending in `*_test.odin`) is explicitly listed in
// `registered_plugins`. Appends X17101 errors for any unregistered plugin.
@(require_results)
check_unregistered_plugins :: proc(
	project_root: string,
	registered_plugins: []string,
	errors: ^[dynamic]Plugin_Load_Error,
	alloc := context.allocator,
) -> bool {
	if len(project_root) == 0 {
		return true
	}

	plugins_dir, join_err := os.join_path({project_root, ".mimir", "plugins"}, alloc)
	if join_err != nil {
		return true
	}
	defer delete(plugins_dir, alloc)

	if !os.is_dir(plugins_dir) {
		return true
	}

	// Normalize all registered plugin paths once for deterministic comparison.
	norm_registered, reg_err := make([]string, len(registered_plugins), alloc)
	if reg_err != .None {
		return false
	}
	defer {
		for s in norm_registered {
			if len(s) > 0 {
				delete(s, alloc)
			}
		}
		delete(norm_registered, alloc)
	}
	for rp, i in registered_plugins {
		norm_registered[i] = _normalize_rel_path(rp, alloc)
	}

	// Iteratively traverse `.mimir/plugins` so we never follow directory symlinks into cycles
	// and keep deterministic lexicographical ordering.
	Dir_Frame :: struct {
		abs_dir: string,
		rel_dir: string,
	}

	stack, stack_err := make([dynamic]Dir_Frame, 0, 8, alloc)
	if stack_err != .None {
		return false
	}
	defer {
		for frame in stack {
			delete(frame.abs_dir, alloc)
			delete(frame.rel_dir, alloc)
		}
		delete(stack)
	}

	init_abs, _ := strings.clone(plugins_dir, alloc)
	init_rel, _ := strings.clone(".mimir/plugins", alloc)
	_, _ = append(&stack, Dir_Frame{abs_dir = init_abs, rel_dir = init_rel})

	discovered, disc_err := make([dynamic]string, 0, 8, alloc)
	if disc_err != .None {
		return false
	}
	defer {
		for p in discovered {
			delete(p, alloc)
		}
		delete(discovered)
	}

	for len(stack) > 0 {
		frame := pop(&stack)
		entries, rd_err := os.read_all_directory_by_path(frame.abs_dir, alloc)
		if rd_err == nil {
			for fi in entries {
				if len(fi.name) == 0 || fi.name == "." || fi.name == ".." {
					continue
				}
				child_rel := _join_rel_slash(frame.rel_dir, fi.name, alloc)
				if fi.type == .Directory {
					child_abs, child_err := os.join_path({frame.abs_dir, fi.name}, alloc)
					if child_err == nil {
						_, _ = append(&stack, Dir_Frame{abs_dir = child_abs, rel_dir = child_rel})
					} else {
						delete(child_rel, alloc)
					}
				} else if strings.has_suffix(fi.name, ".odin") && !strings.has_suffix(fi.name, "_test.odin") {
					_, _ = append(&discovered, child_rel)
				} else {
					delete(child_rel, alloc)
				}
			}
			os.file_info_slice_delete(entries, alloc)
		}
		delete(frame.abs_dir, alloc)
		delete(frame.rel_dir, alloc)
	}

	if len(discovered) > 1 {
		slice.sort(discovered[:])
	}

	all_registered := true
	for rel in discovered {
		found := false
		for reg in norm_registered {
			if reg == rel {
				found = true
				break
			}
		}
		if !found {
			all_registered = false
			if errors != nil {
				msg := fmt.aprintf(
					"unregistered plugin `%s`: add it to `[lint].plugins` in mimir.toml or remove the file",
					rel,
					allocator = alloc,
				)
				_push_load_error(errors, lint_core.DIAG_X_LINT_UNREGISTERED_PLUGIN, rel, msg, alloc)
			}
		}
	}

	return all_registered
}

// Validate and canonicalize `rel_path` strictly inside `project_root`.
// Rejects absolute paths, `..` traversal, NUL bytes, non-`.odin` suffixes, and symlink escapes.
@(require_results)
resolve_plugin_path :: proc(
	project_root: string,
	rel_path: string,
	errors: ^[dynamic]Plugin_Load_Error,
	alloc := context.allocator,
) -> (
	abs_path: string,
	ok: bool,
) {
	if !_is_safe_rel_plugin_path(rel_path) {
		if errors != nil {
			msg := fmt.aprintf(
				"invalid plugin path `%s`: must be a relative `.odin` path within project root without `..` or NUL bytes",
				rel_path,
				allocator = alloc,
			)
			_push_load_error(errors, lint_core.DIAG_X_LINT_PLUGIN_PATH_ESCAPE, rel_path, msg, alloc)
		}
		return "", false
	}

	if len(project_root) == 0 {
		if errors != nil {
			msg := fmt.aprintf("plugin `%s` cannot be resolved: empty project root", rel_path, allocator = alloc)
			_push_load_error(errors, lint_core.DIAG_X_LINT_PLUGIN_NOT_FOUND, rel_path, msg, alloc)
		}
		return "", false
	}

	canon_root, root_err := os.get_absolute_path(project_root, alloc)
	if root_err != nil {
		if errors != nil {
			msg := fmt.aprintf(
				"failed to canonicalize project root `%s` for plugin `%s`: %s",
				project_root,
				rel_path,
				os.error_string(root_err),
				allocator = alloc,
			)
			_push_load_error(errors, lint_core.DIAG_X_LINT_PLUGIN_NOT_FOUND, rel_path, msg, alloc)
		}
		return "", false
	}
	defer delete(canon_root, alloc)

	norm_rel := _normalize_rel_path(rel_path, alloc)
	defer delete(norm_rel, alloc)

	joined, join_err := os.join_path({canon_root, norm_rel}, alloc)
	if join_err != nil {
		if errors != nil {
			msg := fmt.aprintf("failed to join plugin path `%s`", rel_path, allocator = alloc)
			_push_load_error(errors, lint_core.DIAG_X_LINT_PLUGIN_NOT_FOUND, rel_path, msg, alloc)
		}
		return "", false
	}
	defer delete(joined, alloc)

	if !os.exists(joined) {
		// Distinguish a dangling symlink escaping project_root from a genuinely missing file.
		if lfi, lerr := os.lstat(joined, alloc); lerr == nil {
			is_sym := lfi.type == .Symlink
			os.file_info_delete(lfi, alloc)
			if is_sym {
				if target, rl_err := os.read_link(joined, alloc); rl_err == nil {
					defer delete(target, alloc)
					if os.is_absolute_path(target) || strings.contains(target, "..") {
						if errors != nil {
							msg := fmt.aprintf(
								"plugin symlink `%s` escapes project root",
								rel_path,
								allocator = alloc,
							)
							_push_load_error(
								errors,
								lint_core.DIAG_X_LINT_PLUGIN_PATH_ESCAPE,
								rel_path,
								msg,
								alloc,
							)
						}
						return "", false
					}
				}
			}
		}

		if errors != nil {
			msg := fmt.aprintf("plugin file not found: `%s`", rel_path, allocator = alloc)
			_push_load_error(errors, lint_core.DIAG_X_LINT_PLUGIN_NOT_FOUND, rel_path, msg, alloc)
		}
		return "", false
	}

	if !os.is_file(joined) {
		if errors != nil {
			msg := fmt.aprintf("plugin path is not a regular file: `%s`", rel_path, allocator = alloc)
			_push_load_error(errors, lint_core.DIAG_X_LINT_PLUGIN_NOT_FOUND, rel_path, msg, alloc)
		}
		return "", false
	}

	canon_plugin, plug_err := os.get_absolute_path(joined, alloc)
	if plug_err != nil {
		if errors != nil {
			msg := fmt.aprintf(
				"failed to canonicalize plugin `%s`: %s",
				rel_path,
				os.error_string(plug_err),
				allocator = alloc,
			)
			_push_load_error(errors, lint_core.DIAG_X_LINT_PLUGIN_NOT_FOUND, rel_path, msg, alloc)
		}
		return "", false
	}

	if !_is_strictly_inside(canon_root, canon_plugin) {
		delete(canon_plugin, alloc)
		if errors != nil {
			msg := fmt.aprintf(
				"plugin `%s` resolves outside project root (symlink or path escape)",
				rel_path,
				allocator = alloc,
			)
			_push_load_error(errors, lint_core.DIAG_X_LINT_PLUGIN_PATH_ESCAPE, rel_path, msg, alloc)
		}
		return "", false
	}

	return canon_plugin, true
}

// --- Internal helpers ---

@(private = "package")
_push_load_error :: proc(
	errors: ^[dynamic]Plugin_Load_Error,
	code: diag.Diag_Code,
	plugin_path: string,
	owned_message: string,
	alloc: mem.Allocator,
) {
	if errors == nil {
		if len(owned_message) > 0 {
			delete(owned_message, alloc)
		}
		return
	}
	cloned_path := ""
	if len(plugin_path) > 0 {
		cloned_path, _ = strings.clone(plugin_path, alloc)
	}
	_, err := append(
		errors,
		Plugin_Load_Error{
			code        = code,
			plugin_path = cloned_path,
			message     = owned_message,
		},
	)
	if err != .None {
		if len(cloned_path) > 0 {
			delete(cloned_path, alloc)
		}
		if len(owned_message) > 0 {
			delete(owned_message, alloc)
		}
	}
}

@(private = "file", require_results)
_is_safe_rel_plugin_path :: proc "contextless" (path: string) -> bool {
	if len(path) == 0 {
		return false
	}
	// Reject absolute paths (POSIX `/` or Windows `\` / drive letter `C:`).
	if path[0] == '/' || path[0] == '\\' {
		return false
	}
	if len(path) >= 2 && path[1] == ':' {
		return false
	}
	// Reject NUL bytes and any `..` path segment.
	seg_start := 0
	for i := 0; i <= len(path); i += 1 {
		if i < len(path) && path[i] == 0 {
			return false
		}
		if i == len(path) || path[i] == '/' || path[i] == '\\' {
			seg := path[seg_start:i]
			if seg == ".." {
				return false
			}
			seg_start = i + 1
		}
	}
	// Require `.odin` file extension (and at least one character before `.odin`).
	if len(path) <= len(".odin") {
		return false
	}
	return path[len(path) - len(".odin"):] == ".odin"
}

@(private = "file", require_results)
_normalize_rel_path :: proc(path: string, alloc: mem.Allocator) -> string {
	b: strings.Builder
	strings.builder_init_len_cap(&b, 0, len(path), alloc)

	// Normalize separators (`\` -> `/`), collapse duplicate slashes, and drop `.` segments
	// (both leading `./` and interior `/./`) so `.mimir/./plugins/a.odin` matches `.mimir/plugins/a.odin`.
	first := true
	seg_start := 0
	for i := 0; i <= len(path); i += 1 {
		if i < len(path) && path[i] != '/' && path[i] != '\\' {
			continue
		}
		seg := path[seg_start:i]
		seg_start = i + 1
		if len(seg) == 0 || seg == "." {
			continue
		}
		if !first {
			strings.write_byte(&b, '/')
		}
		strings.write_string(&b, seg)
		first = false
	}

	return strings.to_string(b)
}

@(private = "file", require_results)
_join_rel_slash :: proc(dir, name: string, alloc: mem.Allocator) -> string {
	buf, err := make([]u8, len(dir) + 1 + len(name), alloc)
	if err != .None {
		return ""
	}
	copy(buf[:len(dir)], dir)
	buf[len(dir)] = '/'
	copy(buf[len(dir) + 1:], name)
	return string(buf)
}

@(private = "file", require_results)
_is_strictly_inside :: proc "contextless" (canon_root, canon_path: string) -> bool {
	root := canon_root
	for len(root) > 1 && (root[len(root) - 1] == '/' || root[len(root) - 1] == '\\') {
		root = root[:len(root) - 1]
	}
	if len(root) == 0 {
		return false
	}
	if len(root) == 1 && (root[0] == '/' || root[0] == '\\') {
		return len(canon_path) > 1 && (canon_path[0] == '/' || canon_path[0] == '\\')
	}
	if len(canon_path) <= len(root) + 1 {
		return false
	}
	if canon_path[:len(root)] != root {
		return false
	}
	sep := canon_path[len(root)]
	return sep == '/' || sep == '\\'
}
