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
	extra_source_extensions:       []string,
	resolve_json_module:           bool,
	allow_importing_ts_extensions: bool,
	allow_arbitrary_extensions:    bool,
	preserve_symlinks:             bool,
	disable_default_type_roots:    bool,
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
	resolved_path:                       string,
	package_name:                        string,
	matched_ambient:                     string,
	kind:                                Resolved_Module_Kind,
	is_external_library:                 bool,
	resolved_using_ts_extension:         bool,
	is_arbitrary_extension_substitution: bool,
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

// Return default OS-backed FS_Hooks (direct Linux syscalls on Linux, core:os elsewhere).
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
_os_realpath :: proc(_: rawptr, path: string, a: ^arena.Arena) -> (string, bool) {
	if len(path) == 0 || a == nil {
		return "", false
	}

	MAX_SYMLINK_HOPS :: 40
	tmp := arena.temp_begin(a)
	alloc := arena.allocator(a)

	cur := path
	if cur[0] != '/' {
		abs, abs_err := os.get_absolute_path(cur, alloc)
		if abs_err != nil || len(abs) == 0 {
			arena.temp_end(tmp)
			return "", false
		}
		cur = abs
	}

	if cur[0] != '/' {
		norm := normalize_path(a, cur)
		if len(norm) <= 4096 {
			out_buf: [4096]u8 = ---
			copy(out_buf[:len(norm)], norm)
			out_len := len(norm)
			arena.temp_end(tmp)
			final, a_err := arena.alloc_string(a, string(out_buf[:out_len]))
			if a_err != nil {
				return "", false
			}
			return final, true
		}
		return norm, true
	}

	resolved := "/"
	rest := cur[1:]
	hops := 0

	for len(rest) > 0 {
		skip := 0
		for skip < len(rest) && rest[skip] == '/' {
			skip += 1
		}
		rest = rest[skip:]
		if len(rest) == 0 {
			break
		}

		sep := 0
		for sep < len(rest) && rest[sep] != '/' {
			sep += 1
		}
		comp := rest[:sep]
		if sep < len(rest) {
			rest = rest[sep + 1:]
		} else {
			rest = ""
		}

		if comp == "." {
			continue
		}
		if comp == ".." {
			resolved = dirname(resolved)
			continue
		}

		next: string
		if resolved == "/" {
			n_str, n_err := arena.alloc_concat(a, "/", comp)
			if n_err != nil {
				arena.temp_end(tmp)
				return "", false
			}
			next = n_str
		} else {
			n_str, n_err := arena.alloc_concat(a, resolved, "/", comp)
			if n_err != nil {
				arena.temp_end(tmp)
				return "", false
			}
			next = n_str
		}

		if target, link_err := os.read_link(next, alloc); link_err == nil {
			hops += 1
			if hops > MAX_SYMLINK_HOPS {
				arena.temp_end(tmp)
				return "", false
			}
			if len(target) == 0 {
				continue
			}
			if target[0] == '/' {
				resolved = "/"
				t_rel := target[1:]
				if len(rest) > 0 {
					joined, j_err := arena.alloc_concat(a, t_rel, "/", rest)
					if j_err != nil {
						arena.temp_end(tmp)
						return "", false
					}
					rest = joined
				} else {
					rest = t_rel
				}
			} else {
				if len(rest) > 0 {
					joined, j_err := arena.alloc_concat(a, target, "/", rest)
					if j_err != nil {
						arena.temp_end(tmp)
						return "", false
					}
					rest = joined
				} else {
					rest = target
				}
			}
		} else {
			resolved = next
		}
	}

	if len(resolved) <= 4096 {
		out_buf: [4096]u8 = ---
		copy(out_buf[:len(resolved)], resolved)
		out_len := len(resolved)
		arena.temp_end(tmp)
		final, a_err := arena.alloc_string(a, string(out_buf[:out_len]))
		if a_err != nil {
			return "", false
		}
		return final, true
	}
	return resolved, true
}
