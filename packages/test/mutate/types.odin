#+vet explicit-allocators
package test_mutate

import "core:mem"
import "mimir:arena"
import "mimir:diag"
import sp "mimir:span"
import cfg "../../config"

// =============================================================================
// Diagnostic Code Partition (X9420..=X9449)
// =============================================================================

MUTATE_DIAG_CODE_MIN :: diag.Diag_Code(9420)
MUTATE_DIAG_CODE_MAX :: diag.Diag_Code(9449)

DIAG_X_MUTATE_BASELINE_FAILED :: diag.Diag_Code(9420)
DIAG_X_MUTATE_NO_TARGETS      :: diag.Diag_Code(9421)
DIAG_X_MUTATE_RUNNER_UNAVAIL  :: diag.Diag_Code(9422)
DIAG_X_MUTATE_SCHEMATA_ERROR  :: diag.Diag_Code(9423)
DIAG_X_MUTATE_WORKER_ERROR    :: diag.Diag_Code(9424)
DIAG_X_MUTATE_INVALID_OPTS    :: diag.Diag_Code(9425)
DIAG_X_MUTATE_CACHE_ERROR     :: diag.Diag_Code(9426)

#assert(DIAG_X_MUTATE_BASELINE_FAILED >= MUTATE_DIAG_CODE_MIN && DIAG_X_MUTATE_BASELINE_FAILED <= MUTATE_DIAG_CODE_MAX)
#assert(DIAG_X_MUTATE_NO_TARGETS      >= MUTATE_DIAG_CODE_MIN && DIAG_X_MUTATE_NO_TARGETS      <= MUTATE_DIAG_CODE_MAX)
#assert(DIAG_X_MUTATE_RUNNER_UNAVAIL  >= MUTATE_DIAG_CODE_MIN && DIAG_X_MUTATE_RUNNER_UNAVAIL  <= MUTATE_DIAG_CODE_MAX)
#assert(DIAG_X_MUTATE_SCHEMATA_ERROR  >= MUTATE_DIAG_CODE_MIN && DIAG_X_MUTATE_SCHEMATA_ERROR  <= MUTATE_DIAG_CODE_MAX)
#assert(DIAG_X_MUTATE_WORKER_ERROR    >= MUTATE_DIAG_CODE_MIN && DIAG_X_MUTATE_WORKER_ERROR    <= MUTATE_DIAG_CODE_MAX)
#assert(DIAG_X_MUTATE_INVALID_OPTS    >= MUTATE_DIAG_CODE_MIN && DIAG_X_MUTATE_INVALID_OPTS    <= MUTATE_DIAG_CODE_MAX)
#assert(DIAG_X_MUTATE_CACHE_ERROR     >= MUTATE_DIAG_CODE_MIN && DIAG_X_MUTATE_CACHE_ERROR     <= MUTATE_DIAG_CODE_MAX)

// Return true iff `code` lies within the mutation testing diagnostic partition (X9420..=X9449).
@(require_results)
is_mutate_diag_code :: #force_inline proc "contextless" (code: diag.Diag_Code) -> bool {
	return code >= MUTATE_DIAG_CODE_MIN && code <= MUTATE_DIAG_CODE_MAX
}

// =============================================================================
// Core Enums & Names
// =============================================================================

Mutant_Status :: enum u8 {
	Pending = 0,
	Killed,
	Survived,
	No_Coverage,
	Timeout,
	Compile_Error,
	Runtime_Error,
	Ignored,
}

@(rodata)
MUTANT_STATUS_NAMES := [Mutant_Status]string{
	.Pending       = "pending",
	.Killed        = "killed",
	.Survived      = "survived",
	.No_Coverage   = "no_coverage",
	.Timeout       = "timeout",
	.Compile_Error = "compile_error",
	.Runtime_Error = "runtime_error",
	.Ignored       = "ignored",
}

@(require_results)
mutant_status_name :: #force_inline proc "contextless" (s: Mutant_Status) -> string {
	return MUTANT_STATUS_NAMES[s]
}

@(require_results)
mutant_status_from_string :: proc "contextless" (s: string) -> (Mutant_Status, bool) {
	switch s {
	case "pending":
		return .Pending, true
	case "killed":
		return .Killed, true
	case "survived":
		return .Survived, true
	case "no_coverage":
		return .No_Coverage, true
	case "timeout":
		return .Timeout, true
	case "compile_error":
		return .Compile_Error, true
	case "runtime_error":
		return .Runtime_Error, true
	case "ignored":
		return .Ignored, true
	}
	return .Pending, false
}

// Internal schemata emission strategy for each collected mutant.
Schemata_Kind :: enum u8 {
	Expr = 0,
	Statement_Block,
	Method_Property,
	Optional_Chain,
	Switch_Case_Body,
}

// =============================================================================
// Mutant, Options, Summary, Diagnostics & Result
// =============================================================================

Mutant :: struct {
	id:                  u32,
	hash:                u64,
	file_rel:            string,
	file_abs:            string,
	mutator:             string,
	span:                sp.Span,
	line:                u32,
	col:                 u32,
	end_line:            u32,
	end_col:             u32,
	original:            string,
	replacement:         string,
	is_statement:        bool,
	schemata_kind:       Schemata_Kind,
	schemata_aux_offset: u32,
	is_optional_method:  bool,
	needs_stmt_semi:     bool,
	status:              Mutant_Status,
	killing_test:        string,
	error_message:       string,
	duration_ms:         i64,
	covering_tests:      []string,
	is_static_hit:       bool,
	from_cache:          bool,
}

// Mutation testing options integrating `[test.mutate]`, `[test]`, `[workspace]`, and CLI overrides.
Mutate_Options :: struct {
	project_root:                string,
	cache_dir:                   string,
	test_cfg:                    cfg.Test_Config,
	has_test_cfg:                bool,
	mutate_cfg:                  cfg.Test_Mutate_Config,
	has_mutate_cfg:              bool,
	workspace_include:           []string,
	workspace_ignore:            []string,
	workspace_respect_gitignore: bool,
	has_workspace_gitignore:     bool,
	target_files:                []string,
	include:                     []string,
	exclude:                     []string,
	changed_only:                bool,
	changed_files:               []string,
	budget:                      int,
	mutators:                    []string,
	workers:                     int,
	timeout_ms:                  int,
	timeout_factor:              int,
	dry_run_timeout_ms:          int,
	type_check:                  bool,
	has_type_check:              bool,
	use_cache:                   bool,
	has_use_cache:               bool,
	dry_run_only:                bool,
	json:                        bool,
	keep_sandbox:                bool,
	config_path:                 string,
	mimir_config_path:           string,
	map_synced:                  bool,
}

// Returns canonical zero-allocation default `Mutate_Options`.
@(require_results)
default_mutate_options :: proc "contextless" () -> Mutate_Options {
	mc := cfg.default_test_mutate_config()
	return Mutate_Options{
		test_cfg           = cfg.default_test_config(),
		mutate_cfg         = mc,
		include            = mc.include,
		exclude            = mc.exclude,
		mutators           = mc.mutators,
		budget             = mc.budget,
		timeout_ms         = mc.timeout_ms,
		timeout_factor     = mc.timeout_factor,
		workers            = mc.workers,
		dry_run_timeout_ms = mc.dry_run_timeout_ms,
		type_check         = mc.type_check,
		use_cache          = mc.cache,
	}
}

Mutate_Summary :: struct {
	total:            int,
	killed:           int,
	timeout:          int,
	survived:         int,
	no_coverage:      int,
	compile_error:    int,
	runtime_error:    int,
	ignored:          int,
	pending:          int,
	cache_hits:       int,
	files_analyzed:   int,
	budget_truncated: bool,
	score:            f64,
	has_score:        bool,
	duration_ms:      i64,
	dry_run_ms:       i64,
}

Mutate_Diagnostic :: struct {
	code:    diag.Diag_Code,
	message: string,
	hint:    string,
	file:    string,
}

// Arena-owned mutation testing result; always release via `mutate_result_destroy`.
Mutate_Result :: struct {
	ok:          bool,
	mutants:     []Mutant,
	summary:     Mutate_Summary,
	diagnostics: []Mutate_Diagnostic,
	_arena:      ^arena.Arena,
	_alloc:      mem.Allocator,
}

@(private = "package", require_results)
_mutate_result_init_arena :: proc(res: ^Mutate_Result, alloc: mem.Allocator) -> bool {
	a, err := new(arena.Arena, alloc)
	if err != .None {
		return false
	}
	if aerr := arena.init(a, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 2 * mem.Megabyte,
		commit_size  = 128 * mem.Kilobyte,
	}); aerr != nil {
		free(a, alloc)
		return false
	}
	res._arena = a
	res._alloc = alloc
	return true
}

// Releases all arena-backed memory owned by `res` and zeroes `res^`.
mutate_result_destroy :: proc(res: ^Mutate_Result) {
	if res == nil {
		return
	}
	if res._arena != nil {
		arena.destroy(res._arena)
		free(res._arena, res._alloc)
	}
	res^ = {}
}

// Standard StrykerJS mutation score formula:
//   score = (killed + timeout) * 100.0 / (killed + timeout + survived + no_coverage)
// Returns `(0.0, false)` when denominator is 0 (no scorable mutants).
@(require_results)
compute_mutation_score :: proc "contextless" (
	killed: int,
	timeout: int,
	survived: int,
	no_coverage: int,
) -> (
	score: f64,
	has_score: bool,
) {
	detected := killed + timeout
	denom := detected + survived + no_coverage
	if denom <= 0 {
		return 0.0, false
	}
	return (f64(detected) * 100.0) / f64(denom), true
}

// Recomputes aggregate counts and Stryker score over `mutants`.
@(require_results)
compute_mutate_summary :: proc "contextless" (
	mutants: []Mutant,
	files_analyzed: int = 0,
	budget_truncated: bool = false,
	duration_ms: i64 = 0,
	dry_run_ms: i64 = 0,
) -> Mutate_Summary {
	s := Mutate_Summary{
		total            = len(mutants),
		files_analyzed   = files_analyzed,
		budget_truncated = budget_truncated,
		duration_ms      = duration_ms,
		dry_run_ms       = dry_run_ms,
	}
	for m in mutants {
		if m.from_cache {
			s.cache_hits += 1
		}
		switch m.status {
		case .Pending:
			s.pending += 1
		case .Killed:
			s.killed += 1
		case .Survived:
			s.survived += 1
		case .No_Coverage:
			s.no_coverage += 1
		case .Timeout:
			s.timeout += 1
		case .Compile_Error:
			s.compile_error += 1
		case .Runtime_Error:
			s.runtime_error += 1
		case .Ignored:
			s.ignored += 1
		}
	}
	s.score, s.has_score = compute_mutation_score(s.killed, s.timeout, s.survived, s.no_coverage)
	return s
}

@(private = "package")
_append_mutate_diag :: proc(
	res: ^Mutate_Result,
	code: diag.Diag_Code,
	message: string,
	hint: string,
	file: string,
) {
	if res == nil || res._arena == nil {
		return
	}
	a := res._arena
	msg_s, _ := arena.alloc_string(a, message)
	hint_s, _ := arena.alloc_string(a, hint)
	file_s, _ := arena.alloc_string(a, file)
	n := len(res.diagnostics)
	next, err := arena.alloc_slice(a, Mutate_Diagnostic, n + 1)
	if err != nil {
		return
	}
	if n > 0 {
		copy(next[:n], res.diagnostics)
	}
	next[n] = Mutate_Diagnostic{
		code    = code,
		message = msg_s,
		hint    = hint_s,
		file    = file_s,
	}
	res.diagnostics = next
}
