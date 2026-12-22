#+vet explicit-allocators
package test_mutate

import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"
import "mimir:arena"
import "mimir:diag"
import "mimir:parser"
import "mimir:source"
import sp "mimir:span"
import astro "../../astro"
import svelte "../../svelte"
import workspace "../../workspace"

// =============================================================================
// O(N) Recursive Span-Tree Mutant Schemata Generator
// =============================================================================

@(private = "file")
_Span_Node :: struct {
	start:         u32,
	end:           u32,
	mutants_start: int,
	mutants_end:   int,
	first_child:   int,
	last_child:    int,
	next_sibling:  int,
}

@(private = "file")
_Span_Index_Entry :: struct {
	idx:   int,
	start: u32,
	end:   u32,
	id:    u32,
}

// Generates a single instrumented Mutant Schemata source string in O(N) time using a
// Recursive Span-Tree over all active (non-`Compile_Error`, non-`Ignored`) mutants.
//
// Invariants:
// - ALWAYS emits `globalThis.__mm(id)` directly — NEVER emits a local `const __mm = ...`
//   declaration (preserves Astro `getStaticPaths` hoisting and avoids collisions across
//   Svelte `<script module>` + `<script>`!).
// - `globalThis.__mm(id)` unifies dry-run hit recording (`activeId === 0` -> records hit
//   and returns `false`) and mutant activation (`activeId === id` -> returns `true`).
// - Nested child mutants live inside the original (`else` / `:`) branch so every active
//   mutant can trigger independently and every mutant's coverage is recorded in 1 dry-run.
// - Caller owns returned string and must free it with `delete(out, alloc)`.
@(require_results)
generate_schemata :: proc(
	source_text: string,
	mutants: []Mutant,
	alloc: mem.Allocator,
) -> (
	schemata: string,
	active_count: int,
	ok: bool,
) {
	src_len := u32(len(source_text))
	entries, mk_err := make([dynamic]_Span_Index_Entry, 0, len(mutants), alloc)
	if mk_err != .None {
		return "", 0, false
	}
	defer delete(entries)

	for m, i in mutants {
		if m.status == .Ignored || m.status == .Compile_Error {
			continue
		}
		if !sp.is_valid(m.span) || sp.is_empty(m.span) || m.span.end > src_len {
			continue
		}
		if _, aerr := append(&entries, _Span_Index_Entry{
			idx   = i,
			start = m.span.start,
			end   = m.span.end,
			id    = m.id,
		}); aerr != .None {
			return "", 0, false
		}
	}

	if len(entries) == 0 {
		cloned, cerr := strings.clone(source_text, alloc)
		return cloned, 0, cerr == .None
	}

	// Sort: start ASC, end DESC (wider enclosing span before nested inner span), id ASC.
	slice.sort_by(entries[:], proc(a, b: _Span_Index_Entry) -> bool {
		if a.start != b.start {
			return a.start < b.start
		}
		if a.end != b.end {
			return a.end > b.end
		}
		return a.id < b.id
	})

	// Group identical `(start, end)` spans into flat `_Span_Node` array.
	nodes, n_err := make([dynamic]_Span_Node, 0, len(entries), alloc)
	if n_err != .None {
		return "", 0, false
	}
	defer delete(nodes)

	i := 0
	for i < len(entries) {
		s := entries[i].start
		e := entries[i].end
		j := i + 1
		for j < len(entries) && entries[j].start == s && entries[j].end == e {
			j += 1
		}
		if _, aerr := append(&nodes, _Span_Node{
			start         = s,
			end           = e,
			mutants_start = i,
			mutants_end   = j,
			first_child   = -1,
			last_child    = -1,
			next_sibling  = -1,
		}); aerr != .None {
			return "", 0, false
		}
		i = j
	}

	// Build forest in O(G) using a monotone ancestor stack.
	stack, s_err := make([dynamic]int, 0, 32, alloc)
	if s_err != .None {
		return "", 0, false
	}
	defer delete(stack)

	first_root := -1
	last_root := -1

	for g_idx in 0 ..< len(nodes) {
		for len(stack) > 0 && nodes[stack[len(stack) - 1]].end <= nodes[g_idx].start {
			_ = pop(&stack)
		}
		if len(stack) > 0 {
			parent_idx := stack[len(stack) - 1]
			// Defensively skip strictly partial overlap (cannot occur for valid AST spans).
			if nodes[g_idx].end > nodes[parent_idx].end {
				continue
			}
			// Guard: Method_Property nodes are leaves; skip anything malformed inside them.
			parent_m0 := mutants[entries[nodes[parent_idx].mutants_start].idx]
			if parent_m0.schemata_kind == .Method_Property {
				continue
			}
			if nodes[parent_idx].first_child == -1 {
				nodes[parent_idx].first_child = g_idx
			} else {
				nodes[nodes[parent_idx].last_child].next_sibling = g_idx
			}
			nodes[parent_idx].last_child = g_idx
		} else {
			if first_root == -1 {
				first_root = g_idx
			} else {
				nodes[last_root].next_sibling = g_idx
			}
			last_root = g_idx
		}
		if _, aerr := append(&stack, g_idx); aerr != .None {
			return "", 0, false
		}
	}

	// Pre-reserve builder capacity (~2x source + 48 bytes per mutant) to minimize reallocations.
	est_cap := len(source_text) * 2 + len(entries) * 64 + 64
	b, berr := strings.builder_make(0, est_cap, alloc)
	if berr != .None {
		return "", 0, false
	}

	emit_ctx := _Emit_Ctx{
		b           = &b,
		source_text = source_text,
		mutants     = mutants,
		entries     = entries[:],
		nodes       = nodes[:],
	}
	_emit_span_range(&emit_ctx, 0, src_len, first_root, false)

	return strings.to_string(b), len(entries), true
}

@(private = "file")
_Emit_Ctx :: struct {
	b:           ^strings.Builder,
	source_text: string,
	mutants:     []Mutant,
	entries:     []_Span_Index_Entry,
	nodes:       []_Span_Node,
}

@(private = "file")
_emit_span_range :: proc(
	ctx: ^_Emit_Ctx,
	range_start: u32,
	range_end: u32,
	first_child: int,
	in_expr_parens: bool,
) {
	cursor := range_start
	child := first_child

	for child != -1 {
		node := ctx.nodes[child]
		child = node.next_sibling

		if node.start < cursor || node.end > range_end {
			continue
		}

		m0 := ctx.mutants[ctx.entries[node.mutants_start].idx]

		switch m0.schemata_kind {
		case .Method_Property:
			// Emit verbatim up to `.` (non-optional) or right after `?.` (optional).
			emit_until := node.start
			if !m0.is_optional_method && m0.schemata_aux_offset >= cursor && m0.schemata_aux_offset <= node.start {
				emit_until = m0.schemata_aux_offset
			} else if m0.is_optional_method && m0.schemata_aux_offset >= cursor && m0.schemata_aux_offset <= node.start {
				emit_until = m0.schemata_aux_offset
			}
			if emit_until > cursor {
				_ = strings.write_string(ctx.b, ctx.source_text[cursor:emit_until])
			}
			_ = strings.write_byte(ctx.b, '[')
			for k in node.mutants_start ..< node.mutants_end {
				m := ctx.mutants[ctx.entries[k].idx]
				fmt.sbprintf(ctx.b, `globalThis.__mm(%d) ? "%s" : `, m.id, m.replacement)
			}
			fmt.sbprintf(ctx.b, `"%s"]`, m0.original)
			cursor = node.end

		case .Statement_Block:
			if node.start > cursor {
				_ = strings.write_string(ctx.b, ctx.source_text[cursor:node.start])
			}
			inner_start := node.start + 1
			if m0.schemata_aux_offset > node.start && m0.schemata_aux_offset < node.end {
				inner_start = m0.schemata_aux_offset
			}
			// Keep outer `{ ... }` so Function_Body / try / catch / finally remain syntactically valid!
			_ = strings.write_byte(ctx.b, '{')
			if inner_start > node.start + 1 {
				_ = strings.write_string(ctx.b, ctx.source_text[node.start + 1:inner_start])
				if ctx.source_text[inner_start - 1] != ';' {
					_ = strings.write_byte(ctx.b, ';')
				}
			}
			_ = strings.write_string(ctx.b, "if (")
			for k in node.mutants_start ..< node.mutants_end {
				if k > node.mutants_start {
					_ = strings.write_string(ctx.b, " || ")
				}
				m := ctx.mutants[ctx.entries[k].idx]
				fmt.sbprintf(ctx.b, "globalThis.__mm(%d)", m.id)
			}
			_ = strings.write_string(ctx.b, ") {} else {")
			_emit_span_range(ctx, inner_start, node.end - 1, node.first_child, false)
			_ = strings.write_string(ctx.b, "}}")
			cursor = node.end

		case .Switch_Case_Body:
			if node.start > cursor {
				_ = strings.write_string(ctx.b, ctx.source_text[cursor:node.start])
			}
			colon_end := m0.schemata_aux_offset
			if colon_end <= node.start || colon_end >= node.end {
				_ = strings.write_string(ctx.b, ctx.source_text[node.start:node.end])
				cursor = node.end
				continue
			}
			// Emit `case <test>:` / `default:` (preserving any nested mutants inside `<test>`).
			_emit_span_range(ctx, node.start, colon_end, node.first_child, false)
			_ = strings.write_string(ctx.b, " if (")
			for k in node.mutants_start ..< node.mutants_end {
				if k > node.mutants_start {
					_ = strings.write_string(ctx.b, " || ")
				}
				m := ctx.mutants[ctx.entries[k].idx]
				fmt.sbprintf(ctx.b, "globalThis.__mm(%d)", m.id)
			}
			_ = strings.write_string(ctx.b, ") {} else {")
			_emit_span_range(ctx, colon_end, node.end, node.first_child, false)
			_ = strings.write_string(ctx.b, "}")
			cursor = node.end

		case .Expr, .Optional_Chain:
			if node.start > cursor {
				_ = strings.write_string(ctx.b, ctx.source_text[cursor:node.start])
			}
			// Prevent JS ASI merge when an outermost expression mutant begins a statement-list Expr_Stmt.
			if !in_expr_parens {
				need_semi := false
				for k in node.mutants_start ..< node.mutants_end {
					if ctx.mutants[ctx.entries[k].idx].needs_stmt_semi {
						need_semi = true
						break
					}
				}
				if need_semi {
					_ = strings.write_byte(ctx.b, ';')
				}
			}
			_ = strings.write_byte(ctx.b, '(')
			for k in node.mutants_start ..< node.mutants_end {
				m := ctx.mutants[ctx.entries[k].idx]
				fmt.sbprintf(ctx.b, "globalThis.__mm(%d) ? (", m.id)
				_ = strings.write_string(ctx.b, m.replacement)
				_ = strings.write_string(ctx.b, ") : ")
			}
			_ = strings.write_byte(ctx.b, '(')
			_emit_span_range(ctx, node.start, node.end, node.first_child, true)
			_ = strings.write_string(ctx.b, "))")
			cursor = node.end
		}
	}

	if range_end > cursor {
		_ = strings.write_string(ctx.b, ctx.source_text[cursor:range_end])
	}
}

// =============================================================================
// Schemata Syntax Validation Helper (Re-Parses with Mimir's Own Parsers!)
// =============================================================================

// Validates that generated schemata text parses cleanly with zero syntax errors
// under Mimir's JS/TS/JSX/TSX, Svelte, or Astro parser.
@(require_results)
validate_schemata_syntax :: proc(
	file_path: string,
	schemata_text: string,
	kind: workspace.File_Kind,
	alloc: mem.Allocator,
) -> (
	valid: bool,
) {
	desc := _descriptor_for_kind(kind)
	sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, file_path, schemata_text, desc)
	if sf_err != nil {
		return false
	}
	defer source.destroy(&sf)

	a: arena.Arena
	if arena.init(&a, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 2 * mem.Megabyte,
		commit_size  = 64 * mem.Kilobyte,
	}) != nil {
		return false
	}
	defer arena.destroy(&a)

	bag: diag.Diag_Bag
	if diag.bag_init(&bag, {}, alloc) != .None {
		return false
	}
	defer diag.bag_destroy(&bag)

	#partial switch kind {
	case .Svelte:
		res := svelte.parse(&a, &sf, &bag, svelte.SVELTE_OPTIONS_DEFAULT)
		return !res.oom_hit && !res.has_errors && !diag.bag_has_errors(&bag)
	case .Astro:
		res := astro.parse(&a, &sf, &bag, astro.ASTRO_OPTIONS_DEFAULT)
		return !res.oom_hit && !res.has_errors && !diag.bag_has_errors(&bag)
	case:
		res := parser.parse(&a, &sf, &bag, parser.Parse_Options{
			skip_module_record = true,
		})
		return !res.has_fatal_error && !res.has_errors && !diag.bag_has_errors(&bag)
	}
}
