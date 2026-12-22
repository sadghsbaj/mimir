#+vet explicit-allocators
package browser_proc

import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"

@(private = "file")
PATH_BROWSER_NAMES := [4]string{
	"chromium",
	"chromium-browser",
	"google-chrome",
	"google-chrome-stable",
}

@(private = "file")
LINUX_WELL_KNOWN_PATHS := [7]string{
	"/usr/bin/chromium",
	"/usr/bin/chromium-browser",
	"/usr/bin/google-chrome",
	"/usr/bin/google-chrome-stable",
	"/snap/bin/chromium",
	"/usr/local/bin/chromium",
	"/usr/local/bin/google-chrome",
}

@(private = "file")
MACOS_WELL_KNOWN_PATHS := [4]string{
	"/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
	"/Applications/Chromium.app/Contents/MacOS/Chromium",
	"/Applications/Google Chrome Canary.app/Contents/MacOS/Google Chrome Canary",
	"/Applications/Brave Browser.app/Contents/MacOS/Brave Browser",
}

@(require_results)
is_executable_file :: proc(path: string, allocator: mem.Allocator) -> bool {
	if len(path) == 0 {
		return false
	}
	fi, err := os.stat(path, allocator)
	if err != nil {
		return false
	}
	defer os.file_info_delete(fi, allocator)
	if fi.type == .Directory {
		return false
	}
	exec_bits := os.Permissions{.Execute_User, .Execute_Group, .Execute_Other}
	return (fi.mode & exec_bits) != {}
}

@(require_results)
find_in_path :: proc(name: string, allocator: mem.Allocator) -> (string, bool) {
	if len(name) == 0 {
		return "", false
	}
	if strings.index_byte(name, '/') >= 0 {
		if is_executable_file(name, allocator) {
			cloned, err := strings.clone(name, allocator)
			if err != .None {
				return "", false
			}
			return cloned, true
		}
		return "", false
	}

	path_env, found := os.lookup_env_alloc("PATH", allocator)
	if !found {
		return "", false
	}
	defer delete(path_env, allocator)

	rest := path_env
	for len(rest) > 0 {
		colon := strings.index_byte(rest, ':')
		dir := rest[:colon] if colon >= 0 else rest
		if len(dir) > 0 {
			candidate, jerr := filepath.join({dir, name}, allocator)
			if jerr == .None {
				if is_executable_file(candidate, allocator) {
					return candidate, true
				}
				delete(candidate, allocator)
			}
		}
		if colon < 0 {
			break
		}
		rest = rest[colon + 1:]
	}
	return "", false
}

@(private = "file")
append_checked :: proc(checked: ^[dynamic]string, entry: string, allocator: mem.Allocator) {
	cloned, err := strings.clone(entry, allocator)
	if err == .None {
		_, _ = append(checked, cloned)
	}
}

@(private = "file")
try_explicit_candidate :: proc(
	raw: string,
	label: string,
	checked: ^[dynamic]string,
	allocator: mem.Allocator,
) -> (string, bool) {
	trimmed := strings.trim_space(raw)
	if len(trimmed) == 0 {
		return "", false
	}
	note := fmt.aprintf("%s=%s", label, trimmed, allocator = allocator)
	defer delete(note, allocator)
	append_checked(checked, note, allocator)

	if strings.index_byte(trimmed, '/') >= 0 {
		if is_executable_file(trimmed, allocator) {
			cloned, err := strings.clone(trimmed, allocator)
			if err == .None {
				return cloned, true
			}
		}
		return "", false
	}
	return find_in_path(trimmed, allocator)
}

// Discover Chromium / Google Chrome executable in priority order:
//   1. --browser (opts.cli_browser)
//   2. MIMIR_BROWSER env var
//   3. config browser (opts.config_browser)
//   4. PATH (chromium, chromium-browser, google-chrome, google-chrome-stable)
//   5. OS well-known install paths (Linux + macOS)
// Returns crisp X9451 error message listing all checked candidates if none found.
@(require_results)
discover_browser :: proc(
	opts: Discover_Options,
	allocator: mem.Allocator,
) -> (Discover_Result, Proc_Error) {
	checked, merr := make([dynamic]string, 0, 16, allocator)
	if merr != .None {
		return {}, .Alloc_Failed
	}

	// 1. Explicit --browser flag.
	if len(strings.trim_space(opts.cli_browser)) > 0 {
		if found_path, ok := try_explicit_candidate(opts.cli_browser, "--browser", &checked, allocator); ok {
			return Discover_Result{
				path      = found_path,
				checked   = checked[:],
				allocator = allocator,
			}, .None
		}
		return make_not_found_result(&checked, allocator), .Browser_Not_Found
	}

	// 2. MIMIR_BROWSER environment variable.
	if env_browser, env_ok := os.lookup_env_alloc("MIMIR_BROWSER", allocator); env_ok {
		defer delete(env_browser, allocator)
		if len(strings.trim_space(env_browser)) > 0 {
			if found_path, ok := try_explicit_candidate(env_browser, "MIMIR_BROWSER", &checked, allocator); ok {
				return Discover_Result{
					path      = found_path,
					checked   = checked[:],
					allocator = allocator,
				}, .None
			}
			return make_not_found_result(&checked, allocator), .Browser_Not_Found
		}
	}

	// 3. Config browser.
	if len(strings.trim_space(opts.config_browser)) > 0 {
		if found_path, ok := try_explicit_candidate(opts.config_browser, "config.browser", &checked, allocator); ok {
			return Discover_Result{
				path      = found_path,
				checked   = checked[:],
				allocator = allocator,
			}, .None
		}
		return make_not_found_result(&checked, allocator), .Browser_Not_Found
	}

	// 4. PATH candidates.
	for name in PATH_BROWSER_NAMES {
		note := fmt.aprintf("PATH:%s", name, allocator = allocator)
		append_checked(&checked, note, allocator)
		delete(note, allocator)
		if found_path, ok := find_in_path(name, allocator); ok {
			return Discover_Result{
				path      = found_path,
				checked   = checked[:],
				allocator = allocator,
			}, .None
		}
	}

	// 5. OS well-known install paths.
	when ODIN_OS == .Darwin {
		for p in MACOS_WELL_KNOWN_PATHS {
			append_checked(&checked, p, allocator)
			if is_executable_file(p, allocator) {
				cloned, cerr := strings.clone(p, allocator)
				if cerr != .None {
					res := make_not_found_result(&checked, allocator)
					discover_result_destroy(&res)
					return {}, .Alloc_Failed
				}
				return Discover_Result{
					path      = cloned,
					checked   = checked[:],
					allocator = allocator,
				}, .None
			}
		}
	} else {
		for p in LINUX_WELL_KNOWN_PATHS {
			append_checked(&checked, p, allocator)
			if is_executable_file(p, allocator) {
				cloned, cerr := strings.clone(p, allocator)
				if cerr != .None {
					res := make_not_found_result(&checked, allocator)
					discover_result_destroy(&res)
					return {}, .Alloc_Failed
				}
				return Discover_Result{
					path      = cloned,
					checked   = checked[:],
					allocator = allocator,
				}, .None
			}
		}
	}

	return make_not_found_result(&checked, allocator), .Browser_Not_Found
}

@(private = "file")
make_not_found_result :: proc(
	checked: ^[dynamic]string,
	allocator: mem.Allocator,
) -> Discover_Result {
	b := strings.builder_make(0, 256, allocator)
	defer strings.builder_destroy(&b)
	fmt.sbprintf(
		&b,
		"E[%s] browser_not_found hint=\"install Chromium/Chrome or set --browser / MIMIR_BROWSER\" checked=[",
		DIAG_X_BROWSER_NOT_FOUND,
	)
	for c, i in checked {
		if i > 0 {
			strings.write_string(&b, ",")
		}
		strings.write_string(&b, c)
	}
	strings.write_byte(&b, ']')
	msg, _ := strings.clone(strings.to_string(b), allocator)
	return Discover_Result{
		checked    = checked[:],
		error_code = DIAG_X_BROWSER_NOT_FOUND,
		error_msg  = msg,
		allocator  = allocator,
	}
}

// Returns true when `--no-sandbox` should be added to Chrome launch flags.
@(require_results)
should_disable_sandbox :: proc(mode: Sandbox_Mode, allocator: mem.Allocator) -> bool {
	switch mode {
	case .Always:
		return false
	case .Never:
		return true
	case .Auto:
		return is_running_as_root() || is_in_container(allocator)
	}
	return false
}
