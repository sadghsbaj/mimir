#+vet explicit-allocators
package fuzz

import "mimir:diag"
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
