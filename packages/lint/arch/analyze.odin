#+vet explicit-allocators
package lint_arch

import "core:mem"
import "core:slice"
import "mimir:arena"
import lint_core "mimir_lint:core"
import lint_unused "mimir_lint:unused"

// Run architecture guardrails (`arch/no-cycles` X17501 and `arch/no-boundary-violation` X17502)
// over an already-resolved `lint_unused.Project_Graph` (zero duplicate file parsing!).
// Accepts an optional reusable P11 `scratch_arena` for temporary graph/glob buffers.
// Release the returned `Arch_Result` with `arch_result_destroy`.
@(require_results)
analyze_arch :: proc(
	graph: ^lint_unused.Project_Graph,
	opts: Arch_Options,
	scratch_arena: ^arena.Arena = nil,
) -> Arch_Result {
	res: Arch_Result
	if graph == nil || len(graph.files) == 0 {
		return res
	}

	cycles_sev, run_cycles := lint_core.to_diag_severity(lint_core.rule_severity(opts.rules, .Arch_No_Cycles))
	boundary_sev, boundary_rule_on := lint_core.to_diag_severity(lint_core.rule_severity(opts.rules, .Arch_No_Boundary_Violation))
	run_boundaries := boundary_rule_on && len(opts.boundaries) > 0

	if !run_cycles && !run_boundaries {
		return res
	}

	if a_err := arena.init(&res._arena, {
		mode         = .Growing_VM,
		reserve_size = 1 * mem.Megabyte,
	}); a_err != nil {
		res.oom_hit = true
		return res
	}

	// P11 reusable scratch arena with aliasing guard against `res._arena`.
	owned_scratch: arena.Arena
	scratch := scratch_arena
	owns_scratch := false
	if scratch == nil || scratch == &res._arena {
		if s_err := arena.init(&owned_scratch, {
			mode         = .Growing_VM,
			reserve_size = 2 * mem.Megabyte,
		}); s_err != nil {
			res.oom_hit = true
			return res
		}
		scratch = &owned_scratch
		owns_scratch = true
	}
	defer if owns_scratch {
		arena.destroy(&owned_scratch)
	}

	scratch_tmp := arena.temp_begin(scratch)
	defer arena.temp_end(scratch_tmp)

	out_alloc := arena.allocator(&res._arena)
	diags, d_err := make([dynamic]Arch_Diagnostic, 0, 16, out_alloc)
	if d_err != .None {
		res.oom_hit = true
		return res
	}

	if run_cycles {
		detect_runtime_cycles(graph, &res._arena, scratch, cycles_sev, &diags, &res.cycles_found, &res.oom_hit)
	}

	if run_boundaries && !res.oom_hit {
		check_boundaries(graph, opts.boundaries, &res._arena, scratch, boundary_sev, &diags, &res.boundary_hits, &res.oom_hit)
	}

	// Deterministic ordering by `(file_path, span.start, span.end, code, found)`.
	if len(diags) > 1 {
		slice.sort_by(diags[:], proc(a, b: Arch_Diagnostic) -> bool {
			if a.file_path != b.file_path {
				return a.file_path < b.file_path
			}
			if a.diag.span.start != b.diag.span.start {
				return a.diag.span.start < b.diag.span.start
			}
			if a.diag.span.end != b.diag.span.end {
				return a.diag.span.end < b.diag.span.end
			}
			if a.diag.code != b.diag.code {
				return u16(a.diag.code) < u16(b.diag.code)
			}
			return a.diag.found < b.diag.found
		})
	}

	for d in diags {
		#partial switch d.diag.severity {
		case .Error:
			res.error_count += 1
		case .Warning:
			res.warning_count += 1
		}
	}

	res.diagnostics = diags[:]
	return res
}
