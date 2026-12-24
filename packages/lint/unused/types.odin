#+vet explicit-allocators
package lint_unused

import "mimir:arena"
import "mimir:ast"
import "mimir:diag"
import sp "mimir:span"
import "mimir:syntax"
import "mimir_check:resolver"
import lint_core "mimir_lint:core"
import workspace "../../workspace"

// Optional caller-supplied pre-parsed file data to avoid re-reading or re-parsing files.
Preparsed_File :: struct {
	path:          string,
	text:          string,
	program:       ^ast.Program,
	module_record: ^syntax.Module_Record,
}

// Internal prefix accepted in `Unused_Options.ignore` so orchestrators forwarding through
// `ignore` can also pass `[workspace].include` globs to whole-project unused/graph discovery.
INCLUDE_GLOB_PREFIX :: "\x01include:"

// Configuration for whole-project unused-code / Knip analysis.
Unused_Options :: struct {
	root_dir:          string,
	rules:             ^lint_core.Rule_Config,
	entry_points:      []string,
	files:             []string,
	include:           []string,
	ignore:            []string,
	preparsed_files:   []Preparsed_File,
	respect_gitignore: bool,
}

// Diagnostic paired with its owning file path (both backed by Unused_Result._arena).
Unused_Diagnostic :: struct {
	file_path: string,
	diag:      diag.Diagnostic,
}

// Complete output of `analyze_unused`. Free with `unused_result_destroy`.
Unused_Result :: struct {
	diagnostics:       []Unused_Diagnostic,
	files_analyzed:    u32,
	workspaces_found:  u32,
	entry_files_count: u32,
	error_count:       u32,
	warning_count:     u32,
	oom_hit:           bool,
	_arena:            arena.Arena,
}

// Release all arena-backed memory owned by `res` and zero `res^`.
unused_result_destroy :: proc(res: ^Unused_Result) {
	if res == nil {
		return
	}
	arena.destroy(&res._arena)
	res^ = {}
}

// Compact resolved workspace-internal import edge in `Project_Graph`.
Graph_Edge :: struct {
	target_file:  int,     // index into `Project_Graph.files`
	specifier:    string,  // raw import specifier (e.g. "./b", "$lib/db")
	span:         sp.Span, // exact host-file byte span of the specifier
	is_type_only: bool,    // true iff every binding on this edge is type-only
}

// Compact resolved source file node in `Project_Graph`.
Graph_File :: struct {
	abs_path: string,
	rel_path: string, // '/'-normalized path relative to `Project_Graph.root_dir`
	edges:    []Graph_Edge,
}

// Reusable whole-project resolved module graph snapshot shared by `unused` and `arch`.
// Release with `project_graph_destroy`.
Project_Graph :: struct {
	root_dir: string,
	files:    []Graph_File,
	oom_hit:  bool,
	_arena:   arena.Arena,
}

// Release all arena-backed memory owned by `g` and zero `g^`.
project_graph_destroy :: proc(g: ^Project_Graph) {
	if g == nil {
		return
	}
	arena.destroy(&g._arena)
	g^ = {}
}

// =============================================================================
// Internal Workspace & Module Graph Structures
// =============================================================================

@(private = "package")
Dep_Section :: enum u8 {
	Dependencies          = 0,
	Dev_Dependencies      = 1,
	Peer_Dependencies     = 2,
	Optional_Dependencies = 3,
}

@(private = "package")
Dep_Entry :: struct {
	name:    string,
	version: string,
	span:    sp.Span,
	section: Dep_Section,
}

@(private = "package")
Script_Entry :: struct {
	name:       string,
	command:    string,
	key_span:   sp.Span,
	value_span: sp.Span,
}

@(private = "package")
Subpath_Import :: struct {
	pattern: string,
	targets: []string,
	span:    sp.Span,
}

@(private = "package")
Export_Map_Entry :: struct {
	subpath: string,
	targets: []string,
}

@(private = "package")
Workspace_Pkg :: struct {
	dir:                      string,
	rel_dir:                  string,
	pkg_json_path:            string,
	name:                     string,
	deps:                     []Dep_Entry,
	scripts:                  []Script_Entry,
	entry_specs:              []string,
	export_entries:           []Export_Map_Entry,
	subpath_imports:          []Subpath_Import,
	workspace_globs:          []string,
	tsconfig_paths:           []resolver.Path_Rule,
	tsconfig_base_dir:        string,
	tsconfig_types:           []string,
	tsconfig_extends:         []string,
	tsconfig_jsx_import_src:  string,
	mimir_test_patterns:      []string,
	mimir_fuzz_patterns:      []string,
	is_root:                  bool,
	has_pkg_json:             bool,
	has_tsconfig:             bool,
	has_tsconfig_base_url:    bool,
	has_svelte_dep:           bool,
	has_sveltekit_dep:        bool,
	has_astro_dep:            bool,
	has_svelte_files:         bool,
	has_sveltekit_files:      bool,
	has_astro_files:          bool,
	has_ts_files:             bool,
	has_jsx_files:            bool,
}

@(private = "package")
Import_Ref_Kind :: enum u8 {
	Named               = 0,
	Default             = 1,
	Namespace           = 2,
	Side_Effect         = 3,
	Dynamic             = 4,
	Re_Export_Named     = 5,
	Re_Export_Star      = 6,
	Re_Export_Namespace = 7,
	Ts_Import_Equals    = 8,
}

@(private = "package")
Glob_Import_Call :: struct {
	positives: []string,
	negatives: []string,
	span:      sp.Span,
}

@(private = "package")
Import_Ref :: struct {
	specifier:            string,
	imported_name:        string,
	local_name:           string,
	ns_members:           []string,
	span:                 sp.Span,
	target_file:          int, // -1 if external / unresolved / non-source asset
	kind:                 Import_Ref_Kind,
	is_type:              bool,
	ns_escaped:           bool,
	resolved_via_baseurl: bool,
}

@(private = "package")
Export_Decl :: struct {
	export_name: string,
	local_name:  string,
	span:        sp.Span,
	is_type:     bool,
	is_public:   bool,
	is_reexport: bool,
}

@(private = "package")
Duplicate_Export_Info :: struct {
	local_name:        string,
	first_export_name: string,
	dup_export_name:   string,
	first_span:        sp.Span,
	dup_span:          sp.Span,
}

@(private = "package")
File_Module_Info :: struct {
	abs_path:            string,
	rel_path:            string,
	pkg_rel_path:        string,
	imports:             []Import_Ref,
	glob_calls:          []Glob_Import_Call,
	exports:             []Export_Decl,
	duplicate_exports:   []Duplicate_Export_Info,
	export_used:         []bool,
	pkg_idx:             int,
	kind:                workspace.File_Kind,
	is_entry:            bool,
	is_reachable:        bool,
	is_declaration_only: bool,
	has_module_syntax:   bool,
	all_exports_used:    bool,
}

@(private = "package")
Script_Binary_Ref :: struct {
	name:        string,
	script_name: string,
	span:        sp.Span,
}

@(private = "package")
Script_File_Ref :: struct {
	path:        string,
	script_name: string,
	span:        sp.Span,
}
