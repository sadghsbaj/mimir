#+vet explicit-allocators
package lint_arch

import "core:strconv"
import "mimir:arena"
import "mimir:diag"
import lint_core "mimir_lint:core"
import lint_unused "mimir_lint:unused"
import config "../../config"
import workspace "../../workspace"

@(private = "file")
_Compiled_Boundary :: struct {
	label:            string,
	from_set:         workspace.Glob_Set,
	deny_set:         workspace.Glob_Set,
	allow_set:        workspace.Glob_Set,
	has_deny:         bool,
	has_allow:        bool,
	ignore_type_only: bool,
	valid:            bool,
}

@(private = "file")
_Boundary_Dedup_Key :: struct {
	file_idx: int,
	dst_idx:  int,
	start:    u32,
	end:      u32,
}

// Enforce declarative `[[boundaries]]` rules against every resolved workspace-internal import edge
// (`src_rel -> dst_rel`, `src_rel != dst_rel`).
//
// Semantics:
//   - A rule applies to `src_rel` when `src_rel` matches any glob in `rule.from`.
//   - Rules are evaluated in declaration order; the first violating rule emits a diagnostic for
//     that import edge (keeping `boundary_hits` consistent with downstream span deduplication).
//   - If `rule.ignore_type_only && edge.is_type_only`: edge is skipped.
//   - If `len(rule.deny) > 0` and `dst_rel` matches `rule.deny`: violation (takes precedence over `allow`/`from`).
//   - Else if `len(rule.allow) > 0` and `dst_rel` matches NEITHER `rule.allow` NOR `rule.from`
//     (same-layer imports matching `rule.from` are implicitly allowed unless explicitly denied): violation.
@(private = "package")
check_boundaries :: proc(
	graph: ^lint_unused.Project_Graph,
	boundaries: []config.Boundary_Rule,
	out_arena: ^arena.Arena,
	scratch: ^arena.Arena,
	severity: diag.Severity,
	diags: ^[dynamic]Arch_Diagnostic,
	boundary_hits: ^u32,
	oom_hit: ^bool,
) {
	files := graph.files
	if len(files) == 0 || len(boundaries) == 0 {
		return
	}

	scratch_alloc := arena.allocator(scratch)

	// 1. Pre-compile every boundary rule's glob sets once on `scratch` (non-backtracking, zero ReDoS).
	compiled, c_err := make([]_Compiled_Boundary, len(boundaries), scratch_alloc)
	if c_err != .None {
		oom_hit^ = true
		return
	}

	for b, bi in boundaries {
		cb := &compiled[bi]
		cb.ignore_type_only = b.ignore_type_only

		if len(b.name) > 0 {
			cb.label = b.name
		} else {
			idx_buf: [24]u8 = ---
			idx_s := strconv.write_int(idx_buf[:], i64(bi), 10)
			lbl, lerr := arena.alloc_concat(scratch, "boundaries[", idx_s, "]")
			if lerr != nil {
				oom_hit^ = true
				return
			}
			cb.label = lbl
		}

		from_set, from_ok := workspace.glob_set_init(b.from, scratch_alloc)
		if !from_ok || len(b.from) == 0 {
			continue
		}
		cb.from_set = from_set

		if len(b.deny) > 0 {
			deny_set, deny_ok := workspace.glob_set_init(b.deny, scratch_alloc)
			if !deny_ok {
				continue
			}
			cb.deny_set = deny_set
			cb.has_deny = true
		}
		if len(b.allow) > 0 {
			allow_set, allow_ok := workspace.glob_set_init(b.allow, scratch_alloc)
			if !allow_ok {
				continue
			}
			cb.allow_set = allow_set
			cb.has_allow = true
		}

		if cb.has_deny || cb.has_allow {
			cb.valid = true
		}
	}

	// 2. Evaluate edges against all matching boundary rules in declaration order.
	matched_rules, mr_err := make([dynamic]int, 0, len(boundaries), scratch_alloc)
	seen, seen_err := make(map[_Boundary_Dedup_Key]struct{}, 32, scratch_alloc)
	if mr_err != .None || seen_err != .None {
		oom_hit^ = true
		return
	}

	for &src_f, src_idx in files {
		if len(src_f.edges) == 0 {
			continue
		}

		// Fast path: collect rules whose `from` matches `src_f.rel_path`.
		clear(&matched_rules)
		for &cb, ri in compiled {
			if !cb.valid {
				continue
			}
			if workspace.glob_set_matches(&cb.from_set, src_f.rel_path) {
				if _, err := append(&matched_rules, ri); err != .None {
					oom_hit^ = true
					return
				}
			}
		}
		if len(matched_rules) == 0 {
			continue
		}

		for e in src_f.edges {
			dst_idx := e.target_file
			if dst_idx < 0 || dst_idx >= len(files) || dst_idx == src_idx {
				continue
			}
			dst_rel := files[dst_idx].rel_path
			if dst_rel == src_f.rel_path {
				continue
			}

			for ri in matched_rules {
				cb := &compiled[ri]
				if cb.ignore_type_only && e.is_type_only {
					continue
				}

				violated_deny := cb.has_deny && workspace.glob_set_matches(&cb.deny_set, dst_rel)
				violated_allow := false
				if !violated_deny && cb.has_allow {
					in_allow := workspace.glob_set_matches(&cb.allow_set, dst_rel)
					in_same_layer := workspace.glob_set_matches(&cb.from_set, dst_rel)
					if !in_allow && !in_same_layer {
						violated_allow = true
					}
				}

				if !violated_deny && !violated_allow {
					continue
				}

				dkey := _Boundary_Dedup_Key{
					file_idx = src_idx,
					dst_idx  = dst_idx,
					start    = e.span.start,
					end      = e.span.end,
				}
				if dkey in seen {
					break
				}
				seen[dkey] = {}

				owned_path, perr := arena.alloc_string(out_arena, src_f.abs_path)
				found_s, ferr := arena.alloc_concat(out_arena, src_f.rel_path, " -> ", dst_rel)
				if perr != nil || ferr != nil {
					oom_hit^ = true
					return
				}

				expected_s := ""
				hint_s := ""
				if violated_deny {
					exp_s, e1 := arena.alloc_concat(out_arena, "not matching boundary '", cb.label, "' deny")
					h_s, e2 := arena.alloc_concat(
						out_arena,
						"import violates boundary '",
						cb.label,
						"' (denied target); refactor or move shared code",
					)
					if e1 != nil || e2 != nil {
						oom_hit^ = true
						return
					}
					expected_s = exp_s
					hint_s = h_s
				} else {
					exp_s, e1 := arena.alloc_concat(out_arena, "matching boundary '", cb.label, "' allow")
					h_s, e2 := arena.alloc_concat(
						out_arena,
						"import violates boundary '",
						cb.label,
						"' (outside allow list); refactor or update [[boundaries]]",
					)
					if e1 != nil || e2 != nil {
						oom_hit^ = true
						return
					}
					expected_s = exp_s
					hint_s = h_s
				}

				if _, err := append(diags, Arch_Diagnostic{
					file_path = owned_path,
					diag      = diag.Diagnostic{
						span     = e.span,
						code     = lint_core.DIAG_X_LINT_ARCH_NO_BOUNDARY_VIOLATION,
						severity = severity,
						tag      = "arch/no-boundary-violation",
						expected = expected_s,
						found    = found_s,
						hint     = hint_s,
					},
				}); err != .None {
					oom_hit^ = true
					return
				}
				boundary_hits^ += 1
				break
			}
		}
	}
}
