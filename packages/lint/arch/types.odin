#+vet explicit-allocators
package lint_arch

import "mimir:arena"
import "mimir:diag"
import lint_core "mimir_lint:core"
import config "../../config"

// Configuration for whole-project architecture guardrails (`arch/no-cycles` + `arch/no-boundary-violation`).
Arch_Options :: struct {
	rules:      ^lint_core.Rule_Config,
	boundaries: []config.Boundary_Rule,
}

// Diagnostic paired with its owning file path (both backed by `Arch_Result._arena`).
Arch_Diagnostic :: struct {
	file_path: string,
	diag:      diag.Diagnostic,
}

// Complete output of `analyze_arch`. Release with `arch_result_destroy`.
Arch_Result :: struct {
	diagnostics:   []Arch_Diagnostic,
	cycles_found:  u32,
	boundary_hits: u32,
	error_count:   u32,
	warning_count: u32,
	oom_hit:       bool,
	_arena:        arena.Arena,
}

// Release all arena-backed memory owned by `res` and zero `res^`.
arch_result_destroy :: proc(res: ^Arch_Result) {
	if res == nil {
		return
	}
	arena.destroy(&res._arena)
	res^ = {}
}
