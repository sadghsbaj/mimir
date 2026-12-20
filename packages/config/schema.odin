#+vet explicit-allocators
package mimir_config

import "core:io"
import "core:strconv"

// Schema value kind for declarative mimir.toml field validation and documentation.
Field_Type :: enum u8 {
	Bool         = 0,
	Int          = 1,
	String       = 2,
	String_Array = 3,
	Glob_Array   = 4,
}

// Declarative schema specification for a single field inside a mimir.toml section.
Field_Spec :: struct {
	name:              string,
	desc:              string,
	min_val:           i64,
	max_val:           i64,
	kind:              Field_Type,
	required:          bool,
	allow_in_override: bool,
	has_range:         bool,
	non_empty:         bool,
}

// Declarative schema specification for a top-level mimir.toml section.
Section_Spec :: struct {
	name:              string,
	desc:              string,
	fields:            []Field_Spec,
	required:          bool,
	allow_in_override: bool,
}

@(private = "file")
@(rodata)
WORKSPACE_FIELDS := [4]Field_Spec{
	{
		name     = "include",
		kind     = .Glob_Array,
		required = true,
		desc     = "glob patterns of workspace files to include",
	},
	{
		name     = "ignore",
		kind     = .Glob_Array,
		required = true,
		desc     = "glob patterns of paths to exclude",
	},
	{
		name     = "respect_gitignore",
		kind     = .Bool,
		required = true,
		desc     = "honor .gitignore rules during discovery",
	},
	{
		name      = "threads",
		kind      = .Int,
		required  = true,
		has_range = true,
		min_val   = 0,
		max_val   = MAX_THREADS,
		desc      = "worker threads (0 = auto)",
	},
}

@(private = "file")
@(rodata)
CHECK_FIELDS := [7]Field_Spec{
	{
		name     = "tsconfig",
		kind     = .String,
		required = true,
		desc     = "path to tsconfig.json relative to project root",
	},
	{
		name     = "lib_dir",
		kind     = .String,
		required = false,
		desc     = "optional custom TS lib.*.d.ts directory",
	},
	{
		name              = "svelte",
		kind              = .Bool,
		required          = true,
		allow_in_override = true,
		desc              = "enable Svelte component checking",
	},
	{
		name              = "astro",
		kind              = .Bool,
		required          = true,
		allow_in_override = true,
		desc              = "enable Astro component checking",
	},
	{
		name              = "jsx",
		kind              = .Bool,
		required          = true,
		allow_in_override = true,
		desc              = "enable JSX/TSX checking",
	},
	{
		name              = "skip_lib_check",
		kind              = .Bool,
		required          = true,
		allow_in_override = true,
		desc              = "skip type checking of .d.ts declaration files",
	},
	{
		name              = "warnings_as_errors",
		kind              = .Bool,
		required          = true,
		allow_in_override = true,
		desc              = "treat warnings as hard errors",
	},
}

// Single Source of Truth for registered mimir.toml sections.
// Future tool sections (e.g. "fmt", "lint", "build", "test") register here.
REGISTERED_SECTIONS := [2]Section_Spec{
	{
		name              = "workspace",
		required          = true,
		allow_in_override = false,
		desc              = "Workspace discovery and execution",
		fields            = WORKSPACE_FIELDS[:],
	},
	{
		name              = "check",
		required          = false,
		allow_in_override = true,
		desc              = "TypeScript and framework typechecker",
		fields            = CHECK_FIELDS[:],
	},
}

// Look up a registered section specification by exact name.
@(require_results)
find_section_spec :: proc "contextless" (name: string) -> (^Section_Spec, bool) {
	for i in 0 ..< len(REGISTERED_SECTIONS) {
		if REGISTERED_SECTIONS[i].name == name {
			return &REGISTERED_SECTIONS[i], true
		}
	}
	return nil, false
}

// Return the canonical compact type name for a Field_Type.
@(require_results)
field_type_name :: proc "contextless" (kind: Field_Type) -> string {
	switch kind {
	case .Bool:
		return "bool"
	case .Int:
		return "int"
	case .String:
		return "string"
	case .String_Array:
		return "string[]"
	case .Glob_Array:
		return "glob[]"
	}
	return "unknown"
}

// Write compact, deterministic AI-first mimir.toml schema to w.
// If section_filter != "" and does not match a registered section or "overrides", writes nothing and returns (false, .None).
@(require_results)
write_schema :: proc(w: io.Writer, section_filter: string = "") -> (ok: bool, io_err: io.Error) {
	if section_filter != "" {
		if section_filter == "overrides" {
			err := _write_overrides_schema(w)
			return true, err
		}
		spec, found := find_section_spec(section_filter)
		if !found {
			return false, .None
		}
		err := _write_section_schema(w, spec)
		return true, err
	}

	if err := _write_str(w, "# mimir.toml schema (strict; no runtime defaults)\n"); err != .None {
		return true, err
	}

	for i in 0 ..< len(REGISTERED_SECTIONS) {
		if i > 0 {
			if err := _write_str(w, "\n"); err != .None {
				return true, err
			}
		}
		if err := _write_section_schema(w, &REGISTERED_SECTIONS[i]); err != .None {
			return true, err
		}
	}

	if err := _write_str(w, "\n"); err != .None {
		return true, err
	}
	if err := _write_overrides_schema(w); err != .None {
		return true, err
	}
	return true, .None
}

// --- Internal schema writers (zero heap allocations) ---

@(private = "file", require_results)
_write_str :: #force_inline proc(w: io.Writer, s: string) -> io.Error {
	_, err := io.write_string(w, s)
	return err
}

@(private = "file", require_results)
_write_i64 :: proc(w: io.Writer, v: i64) -> io.Error {
	buf: [24]u8 = ---
	s := strconv.write_int(buf[:], v, 10)
	return _write_str(w, s)
}

@(private = "file", require_results)
_write_section_schema :: proc(w: io.Writer, spec: ^Section_Spec) -> io.Error {
	_write_str(w, "[") or_return
	_write_str(w, spec.name) or_return
	_write_str(w, "] (") or_return
	_write_str(w, "required" if spec.required else "optional") or_return
	if spec.allow_in_override {
		_write_str(w, ", overridable") or_return
	}
	_write_str(w, ") - ") or_return
	_write_str(w, spec.desc) or_return
	_write_str(w, "\n") or_return

	for &f in spec.fields {
		_write_str(w, "  ") or_return
		_write_str(w, f.name) or_return
		_write_str(w, ": ") or_return
		_write_str(w, field_type_name(f.kind)) or_return
		if f.has_range {
			_write_str(w, "[") or_return
			_write_i64(w, f.min_val) or_return
			_write_str(w, "..") or_return
			_write_i64(w, f.max_val) or_return
			_write_str(w, "]") or_return
		}
		_write_str(w, " (") or_return
		_write_str(w, "required" if f.required else "optional") or_return
		if f.non_empty {
			_write_str(w, ", non-empty") or_return
		}
		if f.allow_in_override {
			_write_str(w, ", override") or_return
		}
		_write_str(w, ") - ") or_return
		_write_str(w, f.desc) or_return
		_write_str(w, "\n") or_return
	}
	return .None
}

@(private = "file", require_results)
_write_overrides_schema :: proc(w: io.Writer) -> io.Error {
	_write_str(w, "[[overrides]] (optional) - Per-glob tool overrides\n") or_return
	_write_str(w, "  files: glob[] (required, non-empty) - target file globs\n") or_return
	for i in 0 ..< len(REGISTERED_SECTIONS) {
		spec := &REGISTERED_SECTIONS[i]
		if !spec.allow_in_override {
			continue
		}
		_write_str(w, "  ") or_return
		_write_str(w, spec.name) or_return
		_write_str(w, ": table (optional) - override fields from [") or_return
		_write_str(w, spec.name) or_return
		_write_str(w, "]\n") or_return
	}
	return .None
}
