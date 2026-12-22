#+vet explicit-allocators
package fuzz

import "core:os"
import "core:strings"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"

// Return true iff code lies strictly inside the fuzz diagnostic partition X19100..=X19199.
@(require_results)
is_fuzz_diag_code :: #force_inline proc "contextless" (code: diag.Diag_Code) -> bool {
	return code >= FUZZ_DIAG_CODE_MIN && code <= FUZZ_DIAG_CODE_MAX
}

// Map a Fuzz_Oracle_Kind to its canonical diagnostic code in X19100..=X19199.
@(require_results)
oracle_to_diag_code :: proc "contextless" (oracle: Fuzz_Oracle_Kind) -> diag.Diag_Code {
	switch oracle {
	case .None:
		return diag.DIAG_NONE
	case .Threw_Error, .Async_Rejection:
		return DIAG_X_FUZZ_CRASH_FOUND
	case .Hang_Timeout:
		return DIAG_X_FUZZ_HANG_FOUND
	case .Prototype_Pollution:
		return DIAG_X_FUZZ_PROTO_POLLUTION
	case .Worker_Crash:
		return DIAG_X_FUZZ_WORKER_ERROR
	}
	return DIAG_X_FUZZ_CRASH_FOUND
}

// Compact canonical string name for a Fuzz_Oracle_Kind.
@(require_results)
oracle_name :: proc "contextless" (oracle: Fuzz_Oracle_Kind) -> string {
	switch oracle {
	case .None:
		return "none"
	case .Threw_Error:
		return "threw_error"
	case .Async_Rejection:
		return "async_rejection"
	case .Hang_Timeout:
		return "hang_timeout"
	case .Prototype_Pollution:
		return "prototype_pollution"
	case .Worker_Crash:
		return "worker_crash"
	}
	return "unknown"
}

// Parse a canonical oracle string back into Fuzz_Oracle_Kind.
@(require_results)
oracle_from_name :: proc "contextless" (name: string) -> Fuzz_Oracle_Kind {
	switch name {
	case "threw_error", "Threw_Error":
		return .Threw_Error
	case "async_rejection", "Async_Rejection":
		return .Async_Rejection
	case "hang_timeout", "Hang_Timeout":
		return .Hang_Timeout
	case "prototype_pollution", "Prototype_Pollution":
		return .Prototype_Pollution
	case "worker_crash", "Worker_Crash":
		return .Worker_Crash
	case "none", "None":
		return .None
	}
	return .None
}

// Register a Source_File on `report` so formatted diagnostics populate `"f":"<file_path>"`
// and resolve real 1-based line:col locations from byte spans (falling back cleanly to a
// path-only entry when the file does not exist or is not readable).
@(require_results)
register_fuzz_diag_source :: proc(report: ^Fuzz_Report, file_path: string) -> sp.Source_Id {
	if report == nil || len(file_path) == 0 || report.allocator.procedure == nil {
		return sp.SOURCE_ID_NONE
	}
	for sf in report.diag_sources {
		if sf.path == file_path {
			return sf.id
		}
	}
	if cap(report.diag_sources) == 0 {
		srcs, merr := make([dynamic]source.Source_File, 0, 4, report.allocator)
		if merr != .None {
			return sp.SOURCE_ID_NONE
		}
		report.diag_sources = srcs
	}
	id := sp.Source_Id(len(report.diag_sources))
	if os.is_file(file_path) {
		if sf, lerr := source.load_file(id, file_path, report.allocator); lerr == nil {
			_ = source.line_index_ensure(&sf, report.allocator)
			if _, aerr := append(&report.diag_sources, sf); aerr != .None {
				source.destroy(&sf)
				return sp.SOURCE_ID_NONE
			}
			return id
		}
	}
	cloned, cerr := strings.clone(file_path, report.allocator)
	if cerr != .None {
		return sp.SOURCE_ID_NONE
	}
	fallback := source.Source_File{
		id        = id,
		path      = cloned,
		allocator = report.allocator,
		owns_path = true,
	}
	if _, aerr := append(&report.diag_sources, fallback); aerr != .None {
		source.destroy(&fallback)
		return sp.SOURCE_ID_NONE
	}
	return id
}

// Push a structured fuzz diagnostic into `bag` (with cloned owned strings).
push_fuzz_diag :: proc(
	bag: ^diag.Diag_Bag,
	code: diag.Diag_Code,
	severity: diag.Severity,
	msg: string,
	expected: string = "",
	found: string = "",
	hint: string = "",
	source_id: sp.Source_Id = sp.SOURCE_ID_NONE,
	span: sp.Span = {},
) {
	if bag == nil {
		return
	}
	assert(is_fuzz_diag_code(code))
	bag.owns_cloned_strings = true
	d := diag.Diagnostic{
		code      = code,
		severity  = severity,
		source_id = source_id,
		span      = span,
		tag       = msg,
		expected  = expected,
		found     = found,
		hint      = hint,
	}
	diag.bag_push(bag, d)
}
