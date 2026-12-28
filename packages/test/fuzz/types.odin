#+vet explicit-allocators
package fuzz

import "core:mem"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import config "../../config"

// Diagnostic code partition for Mimir's native coverage-guided fuzzer (X19100..=X19199).
FUZZ_DIAG_CODE_MIN :: diag.Diag_Code(19100)
FUZZ_DIAG_CODE_MAX :: diag.Diag_Code(19199)

DIAG_X_FUZZ_TARGET_NOT_FOUND :: diag.Diag_Code(19100)
DIAG_X_FUZZ_UNSUPPORTED_SIG  :: diag.Diag_Code(19101)
DIAG_X_FUZZ_NODE_UNSUPPORTED :: diag.Diag_Code(19102)
DIAG_X_FUZZ_WORKER_ERROR     :: diag.Diag_Code(19103)
DIAG_X_FUZZ_CRASH_FOUND      :: diag.Diag_Code(19104)
DIAG_X_FUZZ_HANG_FOUND       :: diag.Diag_Code(19105)
DIAG_X_FUZZ_PROTO_POLLUTION  :: diag.Diag_Code(19106)
DIAG_X_FUZZ_REPRO_FAILED     :: diag.Diag_Code(19107)
DIAG_X_FUZZ_INVALID_TARGET   :: diag.Diag_Code(19108)
DIAG_X_FUZZ_IO_ERROR         :: diag.Diag_Code(19109)

#assert(DIAG_X_FUZZ_TARGET_NOT_FOUND >= FUZZ_DIAG_CODE_MIN && DIAG_X_FUZZ_TARGET_NOT_FOUND <= FUZZ_DIAG_CODE_MAX)
#assert(DIAG_X_FUZZ_UNSUPPORTED_SIG  >= FUZZ_DIAG_CODE_MIN && DIAG_X_FUZZ_UNSUPPORTED_SIG  <= FUZZ_DIAG_CODE_MAX)
#assert(DIAG_X_FUZZ_NODE_UNSUPPORTED >= FUZZ_DIAG_CODE_MIN && DIAG_X_FUZZ_NODE_UNSUPPORTED <= FUZZ_DIAG_CODE_MAX)
#assert(DIAG_X_FUZZ_WORKER_ERROR     >= FUZZ_DIAG_CODE_MIN && DIAG_X_FUZZ_WORKER_ERROR     <= FUZZ_DIAG_CODE_MAX)
#assert(DIAG_X_FUZZ_CRASH_FOUND      >= FUZZ_DIAG_CODE_MIN && DIAG_X_FUZZ_CRASH_FOUND      <= FUZZ_DIAG_CODE_MAX)
#assert(DIAG_X_FUZZ_HANG_FOUND       >= FUZZ_DIAG_CODE_MIN && DIAG_X_FUZZ_HANG_FOUND       <= FUZZ_DIAG_CODE_MAX)
#assert(DIAG_X_FUZZ_PROTO_POLLUTION  >= FUZZ_DIAG_CODE_MIN && DIAG_X_FUZZ_PROTO_POLLUTION  <= FUZZ_DIAG_CODE_MAX)
#assert(DIAG_X_FUZZ_REPRO_FAILED     >= FUZZ_DIAG_CODE_MIN && DIAG_X_FUZZ_REPRO_FAILED     <= FUZZ_DIAG_CODE_MAX)
#assert(DIAG_X_FUZZ_INVALID_TARGET   >= FUZZ_DIAG_CODE_MIN && DIAG_X_FUZZ_INVALID_TARGET   <= FUZZ_DIAG_CODE_MAX)
#assert(DIAG_X_FUZZ_IO_ERROR         >= FUZZ_DIAG_CODE_MIN && DIAG_X_FUZZ_IO_ERROR         <= FUZZ_DIAG_CODE_MAX)

// Classification of failure oracles detected during fuzz execution.
Fuzz_Oracle_Kind :: enum u8 {
	None                = 0,
	Threw_Error         = 1,
	Async_Rejection     = 2,
	Hang_Timeout        = 3,
	Prototype_Pollution = 4,
	Worker_Crash        = 5,
}

// Target discovery mode.
Fuzz_Target_Mode :: enum u8 {
	Export_Fn     = 0, // Mode A: file#exportName
	Property_File = 1, // Mode B: *.fuzz.ts / *.prop.ts
}

// Public execution options integrating mimir.toml [test.fuzz] + [workspace] config and CLI overrides.
Fuzz_Options :: struct {
	cfg:                         config.Test_Fuzz_Config,
	has_cfg:                     bool,
	workspace_include:           []string,
	workspace_ignore:            []string,
	workspace_respect_gitignore: bool,
	has_workspace_gitignore:     bool,
	targets:                     []string,
	project_root:                string,
	cache_dir:                   string,
	tsconfig_path:               string,
	lib_dir:                     string,
	node_binary:                 string,
	time_ms:                     int,
	has_time_ms:                 bool,
	runs:                        int,
	has_runs:                    bool,
	seed:                        u64,
	has_seed:                    bool,
	timeout_ms:                  int,
	has_timeout_ms:              bool,
	allow_throws:                string,
	has_allow_throws:            bool,
	loader:                      config.Test_Fuzz_Loader,
	has_loader:                  bool,
	stub_assets:                 bool,
	has_stub_assets:             bool,
	repro_path:                  string,
	regression:                  bool,
	no_shrink:                   bool,
	workers:                     int,
	json:                        bool,
}

// Single counterexample discovered (or replayed) for a fuzz target.
Fuzz_Finding :: struct {
	target_id:        string,
	file_path:        string,
	export_name:      string,
	line:             u32, // 1-based start line of exported target (0 if unavailable)
	col:              u32, // 1-based UTF-16 start column of exported target (0 if unavailable)
	span:             sp.Span,
	oracle:           Fuzz_Oracle_Kind,
	diag_code:        diag.Diag_Code,
	error_name:       string,
	error_message:    string,
	stack:            string,
	polluted_target:  string,
	polluted_key:     string,
	seed:             u64,
	run_index:        u64,
	args_js:          string,
	original_args_js: string,
	wire_payload:     []u8,
	shrink_steps:     u32,
	crash_file:       string,
}

// Per-target execution metrics and verdict.
Fuzz_Target_Result :: struct {
	target_id:     string,
	file_path:     string,
	export_name:   string,
	mode:          Fuzz_Target_Mode,
	seed:          u64,
	runs:          u64,
	elapsed_ms:    u64,
	edges_covered: u32,
	corpus_size:   u32,
	finding_index: int, // -1 if passed with no finding
	passed:        bool,
}

// Complete owned fuzz run report. Release via `fuzz_report_destroy`.
Fuzz_Report :: struct {
	seed:         u64,
	elapsed_ms:   u64,
	total_runs:   u64,
	total_edges:  u32,
	targets:      [dynamic]Fuzz_Target_Result,
	findings:     [dynamic]Fuzz_Finding,
	diags:        diag.Diag_Bag,
	diag_sources: [dynamic]source.Source_File,
	passed:       bool,
	allocator:    mem.Allocator,
}

// Parameter value schema lowered from TypeScript types, JSDoc annotations, or Mode B descriptors.
Fuzz_Schema_Kind :: enum u8 {
	Any            = 0,
	Unknown        = 1,
	Undefined      = 2,
	Null           = 3,
	Boolean        = 4,
	Number         = 5,
	Int            = 6,
	Float          = 7,
	String         = 8,
	BigInt         = 9,
	Bytes          = 10,
	Date           = 11,
	Literal_String = 12,
	Literal_Number = 13,
	Literal_Bool   = 14,
	Union          = 15,
	Array          = 16,
	Tuple          = 17,
	Object         = 18,
	Record         = 19,
	Map            = 20,
	Set            = 21,
	Optional       = 22,
	Nullable       = 23,
}

Fuzz_Schema_Field :: struct {
	name:     string,
	schema:   ^Fuzz_Schema,
	optional: bool,
}

Fuzz_Schema :: struct {
	kind:        Fuzz_Schema_Kind,
	name:        string,
	lit_str:     string,
	lit_num:     f64,
	lit_bool:    bool,
	has_min:     bool,
	min_val:     f64,
	has_max:     bool,
	max_val:     f64,
	has_min_len: bool,
	min_len:     int,
	has_max_len: bool,
	max_len:     int,
	pattern:     string,
	elem:        ^Fuzz_Schema,
	key_schema:  ^Fuzz_Schema,
	val_schema:  ^Fuzz_Schema,
	variants:    []^Fuzz_Schema,
	fields:      []Fuzz_Schema_Field,
	optional:    bool,
	is_rest:     bool,
}

// Non-.d.ts workspace-only module resolution mapping handed to the Node worker.
Resolve_Edge :: struct {
	from_file:   string,
	specifier:   string,
	target_file: string,
}

File_Format_Entry :: struct {
	file_path: string,
	format:    string, // "module" or "commonjs"
}

// Lowered target descriptor ready for worker execution.
Fuzz_Target_Spec :: struct {
	arena:                 arena.Arena,
	allocator:             mem.Allocator,
	target_id:             string,
	file_path:             string,
	decl_file_path:        string,
	export_name:           string,
	export_span:           sp.Span,
	export_line:           u32, // 1-based start line (0 if unavailable)
	export_col:            u32, // 1-based UTF-16 start column (0 if unavailable)
	mode:                  Fuzz_Target_Mode,
	is_descriptor_obj:     bool,
	needs_runtime_schema:  bool,
	has_rest_param:        bool,
	has_runs_override:     bool,
	params:                []^Fuzz_Schema,
	resolve_edges:         []Resolve_Edge,
	file_formats:          []File_Format_Entry,
	workspace_files:       []string,
	allow_throws_override: string,
	runs_override:         int,
	time_ms_override:      int,
	dict:                  Fuzz_Dict,
}

// Destroy a Fuzz_Finding and release all owned strings and payload buffers.
fuzz_finding_destroy :: proc(f: ^Fuzz_Finding, allocator: mem.Allocator) {
	if f == nil {
		return
	}
	if len(f.target_id) > 0 {
		delete(f.target_id, allocator)
	}
	if len(f.file_path) > 0 {
		delete(f.file_path, allocator)
	}
	if len(f.export_name) > 0 {
		delete(f.export_name, allocator)
	}
	if len(f.error_name) > 0 {
		delete(f.error_name, allocator)
	}
	if len(f.error_message) > 0 {
		delete(f.error_message, allocator)
	}
	if len(f.stack) > 0 {
		delete(f.stack, allocator)
	}
	if len(f.polluted_target) > 0 {
		delete(f.polluted_target, allocator)
	}
	if len(f.polluted_key) > 0 {
		delete(f.polluted_key, allocator)
	}
	if len(f.args_js) > 0 {
		delete(f.args_js, allocator)
	}
	if len(f.original_args_js) > 0 {
		delete(f.original_args_js, allocator)
	}
	if len(f.wire_payload) > 0 {
		delete(f.wire_payload, allocator)
	}
	if len(f.crash_file) > 0 {
		delete(f.crash_file, allocator)
	}
	f^ = {}
}

// Release all memory owned by report and zero report.
fuzz_report_destroy :: proc(report: ^Fuzz_Report) {
	if report == nil {
		return
	}
	alloc := report.allocator
	if alloc.procedure != nil {
		for &tr in report.targets {
			if len(tr.target_id) > 0 {
				delete(tr.target_id, alloc)
			}
			if len(tr.file_path) > 0 {
				delete(tr.file_path, alloc)
			}
			if len(tr.export_name) > 0 {
				delete(tr.export_name, alloc)
			}
		}
		for &f in report.findings {
			fuzz_finding_destroy(&f, alloc)
		}
		for &sf in report.diag_sources {
			if sf.allocator.procedure != nil {
				source.destroy(&sf)
			} else {
				source.line_index_destroy(&sf.line_index)
				if len(sf.path) > 0 {
					delete(sf.path, alloc)
				}
			}
		}
	}
	delete(report.targets)
	delete(report.findings)
	delete(report.diag_sources)
	diag.bag_destroy(&report.diags)
	report^ = {}
}

// Release all memory owned by spec and zero spec.
fuzz_target_spec_destroy :: proc(spec: ^Fuzz_Target_Spec) {
	if spec == nil {
		return
	}
	fuzz_dict_destroy(&spec.dict)
	arena.destroy(&spec.arena)
	spec^ = {}
}
