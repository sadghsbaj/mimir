#+vet explicit-allocators
package test_core

import "core:mem"
import "mimir:arena"
import "mimir:diag"

// Diagnostic code partition for packages/test/core (X9400..=X9449).
TEST_CORE_DIAG_CODE_MIN :: diag.Diag_Code(9400)
TEST_CORE_DIAG_CODE_MAX :: diag.Diag_Code(9449)

DIAG_X_TEST_RUNNER_NOT_FOUND :: diag.Diag_Code(9401)
DIAG_X_TEST_RUNNER_FAILED    :: diag.Diag_Code(9402)
DIAG_X_TEST_TIMEOUT          :: diag.Diag_Code(9403)
DIAG_X_TEST_REPORT_INVALID   :: diag.Diag_Code(9404)
DIAG_X_TEST_COV_FAILED       :: diag.Diag_Code(9405)

// Bounded AI-compact output defaults.
DEFAULT_TEST_TIMEOUT_MS :: i64(60_000)
DEFAULT_KILL_GRACE_MS   :: i64(250)
MAX_STACK_FRAMES        :: 3
MAX_DIFF_VALUE_BYTES    :: 160
MAX_MESSAGE_BYTES       :: 512
MAX_STDIO_TAIL_BYTES    :: 4096

// Return true iff code lies within the test_core diagnostic partition (X9400..=X9449).
@(require_results)
is_test_core_diag_code :: #force_inline proc "contextless" (code: diag.Diag_Code) -> bool {
	return code >= TEST_CORE_DIAG_CODE_MIN && code <= TEST_CORE_DIAG_CODE_MAX
}

Runner_Kind :: enum u8 {
	Auto = 0,
	Vitest,
	Node,
	Custom,
}

Coverage_Provider_Kind :: enum u8 {
	None = 0,
	Vitest_V8,
	Vitest_Istanbul,
	Mimir_V8,
}

Output_Format :: enum u8 {
	Compact = 0,
	Jsonl,
}

Test_Status :: enum u8 {
	Pass = 0,
	Fail,
	Timeout,
	Runner_Error,
	No_Tests,
}

Failure_Kind :: enum u8 {
	Assertion = 0,
	Suite_Error,
	Transform_Error,
	Timeout,
	Unhandled_Error,
}

Discovery_Error :: enum u8 {
	None = 0,
	Runner_Not_Found,
	Invalid_Root,
	OOM,
}

Proc_Error :: enum u8 {
	None = 0,
	Invalid_Command,
	Executable_Not_Found,
	Spawn_Failed,
	Exec_Failed,
	IO_Error,
	Timeout,
	OOM,
}

@(rodata)
RUNNER_KIND_NAMES := [Runner_Kind]string{
	.Auto   = "auto",
	.Vitest = "vitest",
	.Node   = "node",
	.Custom = "custom",
}

@(rodata)
COVERAGE_PROVIDER_NAMES := [Coverage_Provider_Kind]string{
	.None            = "none",
	.Vitest_V8       = "vitest-v8",
	.Vitest_Istanbul = "vitest-istanbul",
	.Mimir_V8        = "mimir-v8",
}

@(rodata)
TEST_STATUS_NAMES := [Test_Status]string{
	.Pass         = "pass",
	.Fail         = "fail",
	.Timeout      = "timeout",
	.Runner_Error = "runner_error",
	.No_Tests     = "no_tests",
}

@(rodata)
FAILURE_KIND_NAMES := [Failure_Kind]string{
	.Assertion       = "assertion",
	.Suite_Error     = "suite_error",
	.Transform_Error = "transform_error",
	.Timeout         = "timeout",
	.Unhandled_Error = "unhandled_error",
}

@(require_results)
runner_kind_name :: #force_inline proc "contextless" (k: Runner_Kind) -> string {
	return RUNNER_KIND_NAMES[k]
}

@(require_results)
coverage_provider_name :: #force_inline proc "contextless" (k: Coverage_Provider_Kind) -> string {
	return COVERAGE_PROVIDER_NAMES[k]
}

@(require_results)
test_status_name :: #force_inline proc "contextless" (s: Test_Status) -> string {
	return TEST_STATUS_NAMES[s]
}

@(require_results)
failure_kind_name :: #force_inline proc "contextless" (k: Failure_Kind) -> string {
	return FAILURE_KIND_NAMES[k]
}

Env_Var :: struct {
	key:   string,
	value: string,
}

// Resolved test runner invocation specification (heap-owned; destroy with `runner_spec_destroy`).
Runner_Spec :: struct {
	kind:              Runner_Kind,
	argv:              []string,
	display_name:      string,
	project_root:      string,
	working_dir:       string,
	vitest_bin_path:   string,
	coverage_provider: Coverage_Provider_Kind,
	hint:              string,
	_arena:            ^arena.Arena,
	_alloc:            mem.Allocator,
}

// Releases all arena-backed memory owned by `spec` and zeroes `spec^`.
runner_spec_destroy :: proc(spec: ^Runner_Spec) {
	if spec == nil {
		return
	}
	if spec._arena != nil {
		arena.destroy(spec._arena)
		free(spec._arena, spec._alloc)
	}
	spec^ = {}
}

// Self-contained test run options (zero circular dependency on `packages/config`).
Run_Options :: struct {
	project_root:       string,
	working_dir:        string, // Optional execution & runner-discovery directory (defaults to `project_root`)
	boundary_root:      string, // Optional upper-bound directory stopping upward discovery walks (defaults to `project_root` when `working_dir` is set)
	cache_dir:          string,
	runner_kind:        Runner_Kind,
	runner_cmd:         []string,
	targets:            []string, // Raw normalized relative test paths (NEVER regex-escaped!)
	filter:             string,
	timeout_ms:         i64,
	kill_grace_ms:      i64,
	max_workers:        int,
	bail:               bool,
	pass_with_no_tests: bool,
	config_path:        string,
	coverage_enabled:   bool,
	coverage_dir:       string,
	coverage_provider:  Coverage_Provider_Kind,
	extra_args:         []string,
	extra_env:          []Env_Var,
	keep_sandbox:       bool,
}

Stack_Frame :: struct {
	file: string,
	line: u32,
	col:  u32,
	func: string,
}

Test_Failure :: struct {
	file:     string,
	line:     u32,
	col:      u32,
	suite:    string,
	name:     string,
	kind:     Failure_Kind,
	message:  string,
	expected: string,
	got:      string,
	frames:   []Stack_Frame,
}

Test_Diagnostic :: struct {
	code:    diag.Diag_Code,
	message: string,
	hint:    string,
	file:    string,
}

Scope_Summary :: struct {
	scope:             string,
	escalated:         bool,
	escalation_reason: string,
	changed_files:     []string,
	impacted_tests:    []string,
}

// Arena-owned test run result; always release via `test_run_result_destroy`.
Test_Run_Result :: struct {
	status:        Test_Status,
	runner:        Runner_Kind,
	exit_code:     int,
	signal:        int,
	timed_out:     bool,
	duration_ms:   i64,
	passed:        int,
	failed:        int,
	skipped:       int,
	todo:          int,
	total:         int,
	suites_passed: int,
	suites_failed: int,
	suites_total:  int,
	failures:      []Test_Failure,
	diagnostics:   []Test_Diagnostic,
	scope:         Scope_Summary,
	has_scope:     bool,
	stdout_tail:   string,
	stderr_tail:   string,
	report_valid:  bool,
	_arena:        ^arena.Arena,
	_alloc:        mem.Allocator,
}

// Initializes a new heap-hosted arena on `res` so `res` remains pointer-safe if returned by value.
@(private = "package", require_results)
_test_run_result_init_arena :: proc(res: ^Test_Run_Result, alloc: mem.Allocator) -> bool {
	a, err := new(arena.Arena, alloc)
	if err != .None {
		return false
	}
	if aerr := arena.init(a, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 1 * mem.Megabyte,
		commit_size  = 64 * mem.Kilobyte,
	}); aerr != nil {
		free(a, alloc)
		return false
	}
	res._arena = a
	res._alloc = alloc
	return true
}

// Releases all arena-backed memory owned by `res` and zeroes `res^`.
test_run_result_destroy :: proc(res: ^Test_Run_Result) {
	if res == nil {
		return
	}
	if res._arena != nil {
		arena.destroy(res._arena)
		free(res._arena, res._alloc)
	}
	res^ = {}
}

// Copies a `Scope_Summary` into `res`'s owned arena and marks `res.has_scope = true`.
test_run_result_set_scope :: proc(res: ^Test_Run_Result, scope: Scope_Summary) -> bool {
	if res == nil || res._arena == nil {
		return false
	}
	a := res._arena
	s_name, err1 := arena.alloc_string(a, scope.scope)
	if err1 != nil {
		return false
	}
	reason, err2 := arena.alloc_string(a, scope.escalation_reason)
	if err2 != nil {
		return false
	}
	changed: []string
	if len(scope.changed_files) > 0 {
		s, serr := arena.alloc_slice(a, string, len(scope.changed_files))
		if serr != nil {
			return false
		}
		for f, i in scope.changed_files {
			cf, cerr := arena.alloc_string(a, f)
			if cerr != nil {
				return false
			}
			s[i] = cf
		}
		changed = s
	}
	impacted: []string
	if len(scope.impacted_tests) > 0 {
		s, serr := arena.alloc_slice(a, string, len(scope.impacted_tests))
		if serr != nil {
			return false
		}
		for f, i in scope.impacted_tests {
			cf, cerr := arena.alloc_string(a, f)
			if cerr != nil {
				return false
			}
			s[i] = cf
		}
		impacted = s
	}
	res.scope = Scope_Summary{
		scope             = s_name,
		escalated         = scope.escalated,
		escalation_reason = reason,
		changed_files     = changed,
		impacted_tests    = impacted,
	}
	res.has_scope = true
	return true
}
