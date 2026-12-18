#+vet explicit-allocators
package resolver

import "core:os"
import "mimir:arena"

// Module resolution algorithm matching TypeScript compilerOptions.moduleResolution.
Resolution_Mode :: enum u8 {
	Bundler  = 0,
	Node16   = 1,
	NodeNext = 2,
	Node10   = 3,
}

// Syntactic origin of an import or reference request.
Import_Kind :: enum u8 {
	ESM_Import         = 0,
	CJS_Require        = 1,
	Type_Import        = 2,
	Dynamic_Import     = 3,
	Triple_Slash_Path  = 4,
	Triple_Slash_Types = 5,
}

// Single tsconfig `paths` mapping rule (exact or single-`*` wildcard pattern).
Path_Rule :: struct {
	pattern: string,
	targets: []string,
}

// Self-contained configuration for module and type-reference resolution.
Resolve_Options :: struct {
	mode:                          Resolution_Mode,
	base_dir:                      string,
	paths_base_dir:                string,
	paths:                         []Path_Rule,
	root_dirs:                     []string,
	type_roots:                    []string,
	custom_conditions:             []string,
	ambient_modules:               []string,
	resolve_json_module:           bool,
	allow_importing_ts_extensions: bool,
	preserve_symlinks:             bool,
}

// Classification of a resolved module target.
Resolved_Module_Kind :: enum u8 {
	Unresolved     = 0,
	Source_TS      = 1,
	Source_DTS     = 2,
	Source_JS      = 3,
	Json           = 4,
	Ambient_Module = 5,
}

// Outcome of resolving a module specifier or type reference directive.
Resolved_Module :: struct {
	resolved_path:               string,
	package_name:                string,
	matched_ambient:             string,
	kind:                        Resolved_Module_Kind,
	is_external_library:         bool,
	resolved_using_ts_extension: bool,
}

// Return true iff m resolved to a file or ambient module declaration.
@(require_results)
resolved_is_found :: #force_inline proc "contextless" (m: Resolved_Module) -> bool {
	return m.kind != .Unresolved
}

// Virtual filesystem hooks enabling zero-I/O in-memory testing and custom hosts.
// `read_file` and `realpath` may allocate returned strings from `a` (or return borrowed slices
// that outlive the Resolver). `realpath` may be nil to treat paths as canonical.
FS_Hooks :: struct {
	user_data:   rawptr,
	file_exists: proc(user_data: rawptr, path: string) -> bool,
	dir_exists:  proc(user_data: rawptr, path: string) -> bool,
	read_file:   proc(user_data: rawptr, path: string, a: ^arena.Arena) -> (string, bool),
	realpath:    proc(user_data: rawptr, path: string, a: ^arena.Arena) -> (string, bool),
}

// Return default OS-backed FS_Hooks using core:os.
@(require_results)
os_fs_hooks :: proc "contextless" () -> FS_Hooks {
	return FS_Hooks{
		user_data   = nil,
		file_exists = _os_file_exists,
		dir_exists  = _os_dir_exists,
		read_file   = _os_read_file,
		realpath    = _os_realpath,
	}
}

@(private = "file")
_os_file_exists :: proc(_: rawptr, path: string) -> bool {
	if len(path) == 0 {
		return false
	}
	return os.is_file(path)
}

@(private = "file")
_os_dir_exists :: proc(_: rawptr, path: string) -> bool {
	if len(path) == 0 {
		return false
	}
	return os.is_directory(path)
}

@(private = "file")
_os_read_file :: proc(_: rawptr, path: string, a: ^arena.Arena) -> (string, bool) {
	if len(path) == 0 || a == nil {
		return "", false
	}
	data, err := os.read_entire_file(path, arena.allocator(a))
	if err != nil {
		return "", false
	}
	return string(data), true
}

@(private = "file")
_os_realpath :: proc(_: rawptr, path: string, a: ^arena.Arena) -> (string, bool) {
	if len(path) == 0 || a == nil {
		return "", false
	}

	MAX_SYMLINK_HOPS :: 40
	alloc := arena.allocator(a)

	cur := path
	if cur[0] != '/' {
		abs, abs_err := os.get_absolute_path(cur, alloc)
		if abs_err == nil && len(abs) > 0 {
			cur = abs
		}
	}

	for _ in 0 ..< MAX_SYMLINK_HOPS {
		target, link_err := os.read_link(cur, alloc)
		if link_err != nil {
			break
		}
		if len(target) > 0 && target[0] == '/' {
			cur = normalize_path(a, target)
		} else {
			cur = join_path(a, dirname(cur), target)
		}
	}

	return normalize_path(a, cur), true
}
