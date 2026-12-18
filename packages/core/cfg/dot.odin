#+vet explicit-allocators
package cfg

import "core:io"

// Write g in Graphviz DOT format to w with zero heap allocations.
@(require_results)
format_dot :: proc(w: io.Writer, g: ^Graph) -> io.Error {
	if _, err := io.write_string(w, "digraph {\n"); err != nil {
		return err
	}
	if g == nil {
		_, err := io.write_string(w, "}\n")
		return err
	}

	entry := g.entry_block
	if block_id_is_none(entry) && len(g.blocks) > 0 {
		entry = Block_Id(0)
	}

	// Emit basic blocks in ascending Block_Id order.
	for i in 0 ..< len(g.blocks) {
		id := Block_Id(i)
		if _, err := io.write_string(w, "    bb"); err != nil {
			return err
		}
		if _, err := io.write_uint(w, uint(i)); err != nil {
			return err
		}
		if _, err := io.write_string(w, " [ label = \""); err != nil {
			return err
		}

		first := true
		for instr_id := g.blocks.instr_head[i];
		    !instruction_id_is_none(instr_id);
		    instr_id = g.instructions.next_in_block[instr_id] {
			if !first {
				if _, err := io.write_string(w, "\\n"); err != nil {
					return err
				}
			}
			first = false
			if _, err := io.write_string(w, instruction_kind_name(g.instructions.kind[instr_id])); err != nil {
				return err
			}
		}

		if _, err := io.write_string(w, "\""); err != nil {
			return err
		}
		if id == entry {
			if _, err := io.write_string(w, ", color=\"green\""); err != nil {
				return err
			}
		}
		if .Unreachable in g.blocks.flags[i] {
			if _, err := io.write_string(w, ", style=\"dotted\""); err != nil {
				return err
			}
		}
		if _, err := io.write_string(w, " ];\n"); err != nil {
			return err
		}
	}

	// Emit edges in deterministic insertion order.
	for i in 0 ..< len(g.edges) {
		from := g.edges.from[i]
		to := g.edges.to[i]
		kind := g.edges.kind[i]

		if _, err := io.write_string(w, "    bb"); err != nil {
			return err
		}
		if _, err := io.write_uint(w, uint(from)); err != nil {
			return err
		}
		if _, err := io.write_string(w, " -> bb"); err != nil {
			return err
		}
		if _, err := io.write_uint(w, uint(to)); err != nil {
			return err
		}
		if _, err := io.write_string(w, " [ label = \""); err != nil {
			return err
		}
		if _, err := io.write_string(w, edge_kind_name(kind)); err != nil {
			return err
		}
		if _, err := io.write_string(w, "\""); err != nil {
			return err
		}

		if kind == .Unreachable || (.Unreachable in g.blocks.flags[from]) {
			if _, err := io.write_string(w, ", style=\"dotted\""); err != nil {
				return err
			}
		} else if edge_kind_is_error(kind) {
			if _, err := io.write_string(w, ", color=\"red\""); err != nil {
				return err
			}
		} else if kind == .Jump || kind == .True_Branch {
			if _, err := io.write_string(w, ", color=\"green\""); err != nil {
				return err
			}
		} else if kind == .Backedge {
			if _, err := io.write_string(w, ", color=\"grey\""); err != nil {
				return err
			}
		}

		if _, err := io.write_string(w, " ];\n"); err != nil {
			return err
		}
	}

	_, err := io.write_string(w, "}\n")
	return err
}
