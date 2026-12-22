#+vet explicit-allocators
package mimir_map

import "core:hash/xxhash"
import "core:mem"
import "mimir:arena"
import config "../config"
import workspace "../workspace"

// Sentinel index indicating absence in dense u32 index slices.
INDEX_NONE :: max(u32)

// SQLite index schema version stored in `PRAGMA user_version` and `meta`.
SCHEMA_VERSION :: 2

// Subdirectory and fixed filenames inside `<cache_dir>/map/`.
MAP_SUBDIR        :: "map"
MAP_DB_FILENAME   :: "index.v1.sqlite"
MAP_LOCK_FILENAME :: "index.v1.lock"

// Files modified within 2 seconds of wall-clock time are always content-verified
// (handles coarse filesystem mtime granularity & same-second edits).
RACY_WINDOW_NS :: i64(2_000_000_000)

// Maximum barrel re-export hop depth before stopping cycle traversal.
MAX_REEXPORT_DEPTH :: 32

// Compact text field bounds for token-efficient AI-agent output.
MAX_SIGNATURE_BYTES :: 200
MAX_DOC_BYTES       :: 160

// Default query result limits.
DEFAULT_OVERVIEW_LIMIT :: 20
DEFAULT_OUTLINE_LIMIT  :: 500
DEFAULT_FIND_LIMIT     :: 50
DEFAULT_REFS_LIMIT     :: 100
DEFAULT_CALLERS_LIMIT  :: 100
DEFAULT_IMPACT_LIMIT   :: 200
DEFAULT_HOTSPOTS_LIMIT :: 20
DEFAULT_SQL_LIMIT      :: 200
DEFAULT_SQL_TIMEOUT_MS :: i32(3000)

// =============================================================================
// Error & Classification Enums
// =============================================================================

Map_Error :: enum u8 {
	None = 0,
	Invalid_Options,
	Walk_Error,
	Lock_Error,
	DB_Error,
	Index_Missing,
	Schema_Invalid,
	SQL_Denied,
	SQL_Timeout,
	SQL_Error,
	Not_Found,
	Ambiguous_Target,
	IO_Error,
	Write_Error,
	OOM,
}

Symbol_Kind :: enum u8 {
	Module = 0,
	Function,
	Class,
	Constructor,
	Method,
	Getter,
	Setter,
	Property,
	Variable,
	Const,
	Type,
	Interface,
	Enum,
	Enum_Member,
	Namespace,
	Component,
	Prop,
	Snippet,
	Css_Var,
	Keyframe,
	Layer,
	Selector,
	Heading,
	Element_Id,
	Key,
	Section,
	Reexport,
	Export_Alias,
}

Visibility :: enum u8 {
	Local = 0,
	Internal,
	Exported,
	Default_Export,
	Reexport,
}

Target_Namespace :: enum u8 {
	Value = 0,
	Type,
	Any,
}

Edge_Kind :: enum u8 {
	Import = 0,
	Import_Type,
	Side_Effect,
	Dynamic_Import,
	Require,
	Reexport_Named,
	Reexport_All,
	Reexport_Ns,
	Css_Import,
	Script_Src,
	Link_Href,
	Md_Link,
	Tsconfig_Extends,
	Glob_Import,
}

Target_Kind :: enum u8 {
	Workspace_File = 0,
	External_Pkg,
	Node_Builtin,
	Virtual,
	Asset,
	Unresolved,
	Dynamic,
}

Ref_Kind :: enum u8 {
	Call = 0,
	Read,
	Write,
	Type,
	Value_As_Type,
	Extends,
	Implements,
	New,
	Jsx_Tag,
	Component_Tag,
	Export_Ref,
	Css_Var_Ref,
}

Confidence :: enum u8 {
	Exact = 0,
	Heuristic,
}

Output_Format :: enum u8 {
	Compact = 0,
	Json,
	Tsv,
}

Callers_Direction :: enum u8 {
	In = 0,
	Out,
}

Hotspots_Sort :: enum u8 {
	Risk = 0,
	Cognitive,
	Cyclomatic,
	Nesting,
	Lines,
}

@(rodata)
HOTSPOTS_SORT_NAMES := [Hotspots_Sort]string{
	.Risk       = "risk",
	.Cognitive  = "cognitive",
	.Cyclomatic = "cyclomatic",
	.Nesting    = "nesting",
	.Lines      = "lines",
}

@(require_results)
hotspots_sort_name :: #force_inline proc "contextless" (s: Hotspots_Sort) -> string {
	return HOTSPOTS_SORT_NAMES[s]
}

@(rodata)
SYMBOL_KIND_NAMES := [Symbol_Kind]string{
	.Module      = "module",
	.Function    = "fn",
	.Class       = "class",
	.Constructor = "ctor",
	.Method      = "method",
	.Getter      = "get",
	.Setter      = "set",
	.Property    = "prop",
	.Variable    = "var",
	.Const       = "const",
	.Type        = "type",
	.Interface   = "iface",
	.Enum        = "enum",
	.Enum_Member = "enummem",
	.Namespace   = "ns",
	.Component   = "component",
	.Prop        = "prop",
	.Snippet     = "snippet",
	.Css_Var     = "cssvar",
	.Keyframe    = "keyframe",
	.Layer       = "layer",
	.Selector    = "selector",
	.Heading     = "heading",
	.Element_Id  = "element_id",
	.Key          = "key",
	.Section      = "section",
	.Reexport     = "reexport",
	.Export_Alias = "export_alias",
}

@(rodata)
VISIBILITY_NAMES := [Visibility]string{
	.Local          = "local",
	.Internal       = "internal",
	.Exported       = "exported",
	.Default_Export = "default",
	.Reexport       = "reexport",
}

@(rodata)
TARGET_NS_NAMES := [Target_Namespace]string{
	.Value = "value",
	.Type  = "type",
	.Any   = "any",
}

@(rodata)
EDGE_KIND_NAMES := [Edge_Kind]string{
	.Import           = "import",
	.Import_Type      = "import_type",
	.Side_Effect      = "side_effect",
	.Dynamic_Import   = "dynamic_import",
	.Require          = "require",
	.Reexport_Named   = "reexport_named",
	.Reexport_All     = "reexport_all",
	.Reexport_Ns      = "reexport_ns",
	.Css_Import       = "css_import",
	.Script_Src       = "script_src",
	.Link_Href        = "link_href",
	.Md_Link          = "md_link",
	.Tsconfig_Extends = "tsconfig_extends",
	.Glob_Import      = "glob_import",
}

@(rodata)
TARGET_KIND_NAMES := [Target_Kind]string{
	.Workspace_File = "workspace_file",
	.External_Pkg   = "external_pkg",
	.Node_Builtin   = "node_builtin",
	.Virtual        = "virtual",
	.Asset          = "asset",
	.Unresolved     = "unresolved",
	.Dynamic        = "dynamic",
}

@(rodata)
REF_KIND_NAMES := [Ref_Kind]string{
	.Call          = "call",
	.Read          = "read",
	.Write         = "write",
	.Type          = "type",
	.Value_As_Type = "value_as_type",
	.Extends       = "extends",
	.Implements    = "implements",
	.New           = "new",
	.Jsx_Tag       = "jsx_tag",
	.Component_Tag = "component_tag",
	.Export_Ref    = "export_ref",
	.Css_Var_Ref   = "css_var_ref",
}

@(rodata)
CONFIDENCE_NAMES := [Confidence]string{
	.Exact     = "exact",
	.Heuristic = "heuristic",
}

@(require_results)
symbol_kind_name :: #force_inline proc "contextless" (k: Symbol_Kind) -> string {
	return SYMBOL_KIND_NAMES[k]
}

@(require_results)
visibility_name :: #force_inline proc "contextless" (v: Visibility) -> string {
	return VISIBILITY_NAMES[v]
}

@(require_results)
target_ns_name :: #force_inline proc "contextless" (ns: Target_Namespace) -> string {
	return TARGET_NS_NAMES[ns]
}

@(require_results)
edge_kind_name :: #force_inline proc "contextless" (k: Edge_Kind) -> string {
	return EDGE_KIND_NAMES[k]
}

@(require_results)
target_kind_name :: #force_inline proc "contextless" (k: Target_Kind) -> string {
	return TARGET_KIND_NAMES[k]
}

@(require_results)
ref_kind_name :: #force_inline proc "contextless" (k: Ref_Kind) -> string {
	return REF_KIND_NAMES[k]
}

@(require_results)
confidence_name :: #force_inline proc "contextless" (c: Confidence) -> string {
	return CONFIDENCE_NAMES[c]
}

@(require_results)
parse_target_ns :: proc "contextless" (s: string) -> Target_Namespace {
	switch s {
	case "value":
		return .Value
	case "type":
		return .Type
	case:
		return .Any
	}
}

// =============================================================================
// Public Options & Result Structs
// =============================================================================

// Unified workspace & map index configuration passed to all map operations.
Map_Options :: struct {
	project_root:          string,
	cfg:                   ^config.Config,
	cache_dir:             string,
	include:               []string,
	ignore:                []string,
	test_patterns:         []string,
	entry_points:          []string,
	max_file_size:         i64,
	threads:               int,
	include_locals:        bool,
	has_include_locals:    bool,
	respect_gitignore:     bool,
	has_respect_gitignore: bool,
	no_sync:               bool,
}

// Precision/completeness caveats reported alongside every map result.
Caveats :: struct {
	parse_errors:        i64,
	unresolved_edges:    i64,
	dynamic_imports:     i64,
	ambiguous_reexports: i64,
	skipped_large:       i64,
	skipped_binary:      i64,
	readonly_immutable:  bool,
}

// Outcome of synchronizing or rebuilding the workspace map index.
Sync_Result :: struct {
	total_files:        i64,
	added_files:        i64,
	updated_files:      i64,
	deleted_files:      i64,
	unchanged_files:    i64,
	generation:         i64,
	elapsed_ms:         i64,
	rebuilt:            bool,
	fast_path:          bool,
	readonly_immutable: bool,
	caveats:            Caveats,
}

// Outcome of non-mutating status inspection.
Status_Result :: struct {
	generation:        i64,
	indexed_files:     i64,
	indexed_symbols:   i64,
	indexed_edges:     i64,
	indexed_refs:      i64,
	added_count:       i64,
	modified_count:    i64,
	deleted_count:     i64,
	db_size_bytes:     i64,
	exists:            bool,
	schema_ok:         bool,
	stale:             bool,
	config_changed:    bool,
	manifests_changed: bool,
	caveats:           Caveats,
}

// =============================================================================
// Query Command Options
// =============================================================================

Overview_Options :: struct {
	path:   string,
	lang:   string,
	depth:  int,
	limit:  int,
	format: Output_Format,
}

Outline_Options :: struct {
	target:         string,
	kind:           string,
	exported_only:  bool,
	include_locals: bool,
	depth:          int,
	limit:          int,
	format:         Output_Format,
}

Find_Options :: struct {
	query:         string,
	kind:          string,
	in_path:       string,
	exported_only: bool,
	exact:         bool,
	limit:         int,
	format:        Output_Format,
}

Refs_Options :: struct {
	target:            string,
	kind:              string,
	in_path:           string,
	include_heuristic: bool,
	limit:             int,
	format:            Output_Format,
}

Callers_Options :: struct {
	target:            string,
	direction:         Callers_Direction,
	depth:             int,
	include_heuristic: bool,
	limit:             int,
	format:            Output_Format,
}

Impact_Options :: struct {
	target:       string,
	runtime_only: bool,
	depth:        int,
	limit:        int,
	format:       Output_Format,
}

Show_Options :: struct {
	target:       string,
	with_types:   bool, // include exact definitions of referenced types/interfaces/enums/classes + direct callee signatures
	with_callers: bool, // optional: also include compact list of direct exact callers (file:line qualname)
	budget:       int,  // optional approximate token budget (0 = unlimited; est tokens = (bytes + 3) / 4)
	format:       Output_Format,
}

Hotspots_Options :: struct {
	path:              string,
	lang:              string,
	sort:              Hotspots_Sort,
	min_cognitive:     int,
	has_min_cognitive: bool,
	include_tests:     bool,
	limit:             int,
	format:            Output_Format,
}

Sql_Options :: struct {
	query:      string,
	timeout_ms: i32,
	limit:      int,
	format:     Output_Format,
}

Status_Options :: struct {
	format: Output_Format,
}

Rebuild_Options :: struct {
	format: Output_Format,
}

// =============================================================================
// Extraction Intermediate Representation (Arena-Allocated Per File)
// =============================================================================

Extracted_Symbol :: struct {
	symbol_key:           string,
	name:                 string,
	qualname:             string,
	export_name:          string,
	signature:            string,
	doc:                  string,
	reexport_target_name: string,
	parent_idx:           u32,
	reexport_edge_idx:    u32,
	local_canonical_idx:  u32,
	start_line:           u32,
	start_col:            u32,
	end_line:             u32,
	end_col:              u32,
	byte_start:            u32,
	byte_end:              u32,
	cognitive_complexity:  u32,
	cyclomatic_complexity: u32,
	max_nesting:           u32,
	param_count:           u32,
	kind:                  Symbol_Kind,
	visibility:           Visibility,
	ns:                   Target_Namespace,
	has_export:           bool,
	has_local_canonical:  bool,
	is_async:             bool,
	is_default:           bool,
}

Extracted_Edge :: struct {
	specifier:      string,
	imported_name:  string,
	exported_name:  string,
	glob_positives: []string,
	glob_negatives: []string,
	line:           u32,
	col:            u32,
	kind:           Edge_Kind,
	is_type_only:   bool,
	is_dynamic:     bool,
}

Extracted_Ref :: struct {
	target_name:       string,
	src_sym_idx:       u32,
	local_dst_sym_idx: u32,
	import_edge_idx:   u32,
	line:              u32,
	col:               u32,
	target_ns:         Target_Namespace,
	kind:              Ref_Kind,
	confidence:        Confidence,
}

Extracted_File :: struct {
	rel_path:           string,
	abs_path:           string,
	dir_path:           string,
	language:           string,
	skipped_reason:     string,
	symbols:            []Extracted_Symbol,
	edges:              []Extracted_Edge,
	refs:               []Extracted_Ref,
	size_bytes:         i64,
	mtime_ns:           i64,
	ctime_ns:           i64,
	dev:                u64,
	ino:                u64,
	content_hash:       u64,
	export_hash:        u64,
	line_count:         u32,
	parse_errors:       u32,
	file_kind:          workspace.File_Kind,
	has_dynamic_import: bool,
	skipped_large:      bool,
	skipped_binary:     bool,
}

// =============================================================================
// Extensible Language Indexer Registry
// =============================================================================

Extract_Proc :: #type proc(
	out_arena: ^arena.Arena,
	scratch: ^arena.Arena,
	abs_path: string,
	rel_path: string,
	text: string,
	kind: workspace.File_Kind,
	include_locals: bool,
) -> Extracted_File

Language_Indexer :: struct {
	name:    string,
	kinds:   bit_set[workspace.File_Kind; u32],
	extract: Extract_Proc,
}

@(require_results)
find_indexer :: proc "contextless" (kind: workspace.File_Kind) -> (Language_Indexer, bool) {
	JS_KINDS :: bit_set[workspace.File_Kind; u32]{
		.JS, .MJS, .CJS, .JSX, .TS, .MTS, .CTS, .TSX, .D_TS,
	}
	WEB_KINDS :: bit_set[workspace.File_Kind; u32]{
		.Svelte, .Astro, .CSS, .HTML, .MD, .JSON, .JSONC, .TOML, .YAML, .XML,
	}
	if kind in JS_KINDS {
		return Language_Indexer{
			name    = "js_ts",
			kinds   = JS_KINDS,
			extract = extract_js_file,
		}, true
	}
	if kind in WEB_KINDS {
		return Language_Indexer{
			name    = "web_data",
			kinds   = WEB_KINDS,
			extract = extract_web_file,
		}, true
	}
	return {}, false
}

// =============================================================================
// Shared Low-Level Helpers (Empty-Slice-Safe XXH3_64, Path & String Utilities)
// =============================================================================

@(private = "package", require_results)
_xxh3_64_bytes :: #force_inline proc(data: []u8) -> u64 {
	if len(data) == 0 {
		empty: [1]u8
		return xxhash.XXH3_64(empty[:0])
	}
	return xxhash.XXH3_64(data)
}

@(private = "package", require_results)
_xxh3_64_str :: #force_inline proc(s: string) -> u64 {
	return _xxh3_64_bytes(transmute([]u8)s)
}

@(private = "package", require_results)
_str_has_prefix :: #force_inline proc "contextless" (s, prefix: string) -> bool {
	return len(s) >= len(prefix) && s[:len(prefix)] == prefix
}

@(private = "package", require_results)
_str_has_suffix :: #force_inline proc "contextless" (s, suffix: string) -> bool {
	return len(s) >= len(suffix) && s[len(s) - len(suffix):] == suffix
}

@(private = "package", require_results)
_rel_dir_of :: proc "contextless" (rel_path: string) -> string {
	for i := len(rel_path) - 1; i >= 0; i -= 1 {
		if rel_path[i] == '/' {
			return rel_path[:i]
		}
	}
	return "."
}

@(private = "package", require_results)
_path_basename :: proc "contextless" (path: string) -> string {
	for i := len(path) - 1; i >= 0; i -= 1 {
		if path[i] == '/' || path[i] == '\\' {
			return path[i + 1:]
		}
	}
	return path
}

@(private = "package", require_results)
_file_stem :: proc "contextless" (path: string) -> string {
	base := _path_basename(path)
	for i := len(base) - 1; i > 0; i -= 1 {
		if base[i] == '.' {
			return base[:i]
		}
	}
	return base
}

@(private = "package", require_results)
_count_lines :: proc "contextless" (text: string) -> u32 {
	if len(text) == 0 {
		return 0
	}
	lines: u32 = 1
	for i in 0 ..< len(text) {
		if text[i] == '\n' {
			lines += 1
		}
	}
	return lines
}

@(private = "package", require_results)
_clone_arena_str :: proc(a: ^arena.Arena, s: string) -> string {
	if len(s) == 0 {
		return ""
	}
	out, err := arena.alloc_string(a, s)
	if err != nil {
		return ""
	}
	return out
}

@(private = "package", require_results)
_normalize_rel_path :: proc(raw: string, alloc: mem.Allocator) -> (string, bool) {
	if len(raw) == 0 {
		return "", true
	}
	buf, err := make([]u8, len(raw), alloc)
	if err != .None {
		return "", false
	}
	w := 0
	prev_slash := false
	for i in 0 ..< len(raw) {
		ch := '/' if raw[i] == '\\' else raw[i]
		if ch == '/' {
			if prev_slash {
				continue
			}
			prev_slash = true
		} else {
			prev_slash = false
		}
		buf[w] = ch
		w += 1
	}
	s := string(buf[:w])
	for len(s) >= 2 && s[0] == '.' && s[1] == '/' {
		s = s[2:]
	}
	for len(s) > 0 && s[0] == '/' {
		s = s[1:]
	}
	for len(s) > 1 && s[len(s) - 1] == '/' {
		s = s[:len(s) - 1]
	}
	if s == "." {
		delete(buf, alloc)
		return "", true
	}
	if raw_data(s) == raw_data(buf) && len(s) == len(buf) {
		return s, true
	}
	out, cerr := make([]u8, len(s), alloc)
	if cerr != .None {
		delete(buf, alloc)
		return "", false
	}
	copy(out, s)
	delete(buf, alloc)
	return string(out), true
}

@(private = "package", require_results)
_join_path_alloc :: proc(a, b: string, alloc: mem.Allocator) -> (string, bool) {
	if len(a) == 0 {
		buf, err := make([]u8, len(b), alloc)
		if err != .None {
			return "", false
		}
		copy(buf, b)
		return string(buf), true
	}
	if len(b) == 0 {
		buf, err := make([]u8, len(a), alloc)
		if err != .None {
			return "", false
		}
		copy(buf, a)
		return string(buf), true
	}
	a_slash := a[len(a) - 1] == '/'
	b_slash := b[0] == '/'
	b_part := b[1:] if b_slash else b
	need_sep := !a_slash
	total := len(a) + len(b_part) + (1 if need_sep else 0)
	buf, err := make([]u8, total, alloc)
	if err != .None {
		return "", false
	}
	copy(buf[:len(a)], a)
	off := len(a)
	if need_sep {
		buf[off] = '/'
		off += 1
	}
	copy(buf[off:], b_part)
	return string(buf), true
}
