#+vet explicit-allocators
package browser_driver

import "core:fmt"
import "core:mem"
import "core:strings"
import "core:unicode/utf8"
import "mimir:arena"
import json "../../json"
import cdp "mimir_browser:cdp"

AX_MAX_RAW_RECURSION :: 256
AX_MAX_TOTAL_VISITS :: 16_384

Snapshot_Options :: struct {
	interactive_only: bool,
	scope:            string,
	max_depth:        int,
	max_bytes:        int,
	timeout_ms:       int,
}

AX_Node :: struct {
	node_id:         string,
	role:            string,
	name:            string,
	value:           string,
	frame_id:        string,
	child_ids:       []string,
	backend_node_id: i64,
	level:           int,
	ignored:         bool,
	has_checked:     bool,
	checked:         bool,
	has_disabled:    bool,
	disabled:        bool,
	has_expanded:    bool,
	expanded:        bool,
	has_selected:    bool,
	selected:        bool,
}

@(require_results)
is_interactive_role :: proc "contextless" (role: string) -> bool {
	switch role {
	case "button", "link", "textbox", "searchbox", "checkbox", "radio", "combobox",
	     "listbox", "option", "switch", "tab", "menuitem", "menuitemcheckbox",
	     "menuitemradio", "slider", "spinbutton", "treeitem":
		return true
	}
	return false
}

@(require_results)
is_noise_role :: proc "contextless" (role: string) -> bool {
	switch role {
	case "", "none", "generic", "GenericContainer", "InlineTextBox", "LineBreak", "LayoutTable",
	     "LayoutTableRow", "LayoutTableCell", "StaticText", "Ignored", "presentation":
		return true
	}
	return false
}

@(require_results)
is_semantic_landmark_or_content :: proc "contextless" (role: string) -> bool {
	switch role {
	case "RootWebArea", "document", "heading", "navigation", "main", "banner", "contentinfo",
	     "form", "region", "dialog", "alert", "status", "list", "listitem", "table", "row",
	     "cell", "columnheader", "img", "article", "complementary", "tabpanel", "tablist",
	     "Iframe", "iframe":
		return true
	}
	return false
}

@(require_results)
normalize_ax_role :: proc "contextless" (role: string) -> string {
	switch role {
	case "RootWebArea":
		return "document"
	case "Iframe":
		return "iframe"
	}
	return role
}

@(private = "file")
collect_frame_tree_ids :: proc(
	frame_tree_obj: ^json.Object,
	out: ^[dynamic]string,
	allocator: mem.Allocator,
) {
	if frame_tree_obj == nil {
		return
	}
	if frame_obj, ok := json.object_get_object(frame_tree_obj, "frame"); ok {
		fid, fok := json.object_get_string(frame_obj, "id")
		if fok && len(fid) > 0 {
			cloned, cerr := strings.clone(fid, allocator)
			if cerr == .None {
				_, _ = append(out, cloned)
			}
		}
	}
	if children, cok := json.object_get_array(frame_tree_obj, "childFrames"); cok {
		for i in 0 ..< len(children) {
			if child_obj, ook := json.value_object(&children[i]); ook {
				collect_frame_tree_ids(child_obj, out, allocator)
			}
		}
	}
}

@(private = "file")
parse_ax_nodes_from_json :: proc(
	nodes_arr: []json.Value,
	frame_id: string,
	a: ^arena.Arena,
) -> []AX_Node {
	if len(nodes_arr) == 0 {
		return nil
	}
	alloc := arena.allocator(a)
	out, err := make([]AX_Node, len(nodes_arr), alloc)
	if err != .None {
		return nil
	}

	for i in 0 ..< len(nodes_arr) {
		no, ok := json.value_object(&nodes_arr[i])
		if !ok {
			continue
		}
		node: AX_Node
		node.frame_id = frame_id
		node.node_id, _ = json.object_get_string(no, "nodeId")
		node.ignored, _ = json.object_get_bool(no, "ignored")
		node.backend_node_id, _ = json.object_get_int(no, "backendDOMNodeId")

		if role_obj, rok := json.object_get_object(no, "role"); rok {
			node.role, _ = json.object_get_string(role_obj, "value")
		}
		if name_obj, nok := json.object_get_object(no, "name"); nok {
			node.name, _ = json.object_get_string(name_obj, "value")
		}
		if val_obj, vok := json.object_get_object(no, "value"); vok {
			node.value, _ = json.object_get_string(val_obj, "value")
		}
		if cids, cok := json.object_get_array(no, "childIds"); cok && len(cids) > 0 {
			slice_cids, cerr := make([]string, len(cids), alloc)
			if cerr == .None {
				for j in 0 ..< len(cids) {
					slice_cids[j], _ = json.value_string(&cids[j])
				}
				node.child_ids = slice_cids
			}
		}
		if props, pok := json.object_get_array(no, "properties"); pok {
			for j in 0 ..< len(props) {
				po, pook := json.value_object(&props[j])
				if !pook {
					continue
				}
				pname, _ := json.object_get_string(po, "name")
				pval_obj, pvok := json.object_get_object(po, "value")
				if !pvok {
					continue
				}
				switch pname {
				case "level":
					lv, lok := json.object_get_int(pval_obj, "value")
					if lok {
						node.level = int(lv)
					}
				case "checked":
					if s, sok := json.object_get_string(pval_obj, "value"); sok {
						node.has_checked = true
						node.checked = (s == "true")
					} else if bv, bok := json.object_get_bool(pval_obj, "value"); bok {
						node.has_checked = true
						node.checked = bv
					}
				case "disabled":
					if bv, bok := json.object_get_bool(pval_obj, "value"); bok {
						node.has_disabled = true
						node.disabled = bv
					}
				case "expanded":
					if bv, bok := json.object_get_bool(pval_obj, "value"); bok {
						node.has_expanded = true
						node.expanded = bv
					}
				case "selected":
					if bv, bok := json.object_get_bool(pval_obj, "value"); bok {
						node.has_selected = true
						node.selected = bv
					}
				}
			}
		}
		out[i] = node
	}
	return out
}

@(private = "file")
AX_Emit_Ctx :: struct {
	b:            ^strings.Builder,
	refs:         ^[dynamic]Snapshot_Ref,
	by_id:        map[string]int,
	nodes:        []AX_Node,
	visited:      []bool,
	opts:         Snapshot_Options,
	max_depth:    int,
	max_bytes:    int,
	next_ref:     int,
	total_visits: int,
	truncated:    bool,
	allocator:    mem.Allocator,
}

// B-P0-9: UTF-8 rune-safe compact string writer (never slices mid-rune, strips/escapes control chars < 0x20).
@(private = "file")
write_compact_string :: proc(b: ^strings.Builder, s: string, max_runes: int) {
	strings.write_byte(b, '"')
	written_runes := 0
	prev_space := false
	i := 0
	for i < len(s) {
		r, width := utf8.decode_rune_in_string(s[i:])
		if r == utf8.RUNE_ERROR && width == 1 {
			i += 1
			r = 0xFFFD
		} else {
			i += width
		}
		if r == '\r' || r == '\n' || r == '\t' || r == ' ' {
			if written_runes == 0 || prev_space {
				continue
			}
			prev_space = true
			if written_runes < max_runes {
				strings.write_byte(b, ' ')
				written_runes += 1
			}
			continue
		}
		if r < 0x20 || r == 0x7F {
			// Skip raw control chars to keep snapshot clean & safe.
			continue
		}
		prev_space = false
		if written_runes >= max_runes {
			strings.write_string(b, "...")
			break
		}
		if r == '"' || r == '\\' {
			strings.write_byte(b, '\\')
			strings.write_byte(b, u8(r))
		} else {
			strings.write_rune(b, r)
		}
		written_runes += 1
	}
	strings.write_byte(b, '"')
}

@(private = "file")
emit_ax_subtree :: proc(ctx: ^AX_Emit_Ctx, idx: int, depth: int, raw_depth: int, parent_name: string) {
	if ctx.truncated || idx < 0 || idx >= len(ctx.nodes) {
		return
	}
	if ctx.visited[idx] || raw_depth > AX_MAX_RAW_RECURSION || ctx.total_visits >= AX_MAX_TOTAL_VISITS {
		return
	}
	if depth > ctx.max_depth {
		return
	}
	if strings.builder_len(ctx.b^) >= ctx.max_bytes {
		ctx.truncated = true
		return
	}

	ctx.visited[idx] = true
	ctx.total_visits += 1

	node := &ctx.nodes[idx]
	role := normalize_ax_role(node.role)
	interactive := is_interactive_role(role)
	semantic := is_semantic_landmark_or_content(role)
	trimmed_name := strings.trim_space(node.name)
	has_name := len(trimmed_name) > 0

	should_emit := false
	if !node.ignored {
		if ctx.opts.interactive_only {
			should_emit = interactive
		} else if interactive {
			should_emit = true
		} else if !is_noise_role(role) && (semantic || has_name) {
			should_emit = true
		} else if role == "StaticText" && has_name {
			// B-P1-10: Keep StaticText at any depth unless it duplicates parent's accessible name!
			should_emit = (trimmed_name != parent_name)
		}
	}

	child_depth := depth
	next_parent_name := parent_name
	if should_emit {
		for _ in 0 ..< depth {
			strings.write_string(ctx.b, "  ")
		}
		strings.write_string(ctx.b, role)
		if has_name {
			strings.write_byte(ctx.b, ' ')
			write_compact_string(ctx.b, node.name, 80)
			next_parent_name = trimmed_name
		}
		if len(node.value) > 0 && node.value != node.name {
			strings.write_string(ctx.b, " val=")
			write_compact_string(ctx.b, node.value, 60)
		}
		if node.level > 0 {
			fmt.sbprintf(ctx.b, " [level=%d]", node.level)
		}
		if node.has_checked {
			fmt.sbprintf(ctx.b, " [checked=%v]", node.checked)
		}
		if node.has_disabled && node.disabled {
			strings.write_string(ctx.b, " [disabled]")
		}
		if node.has_expanded {
			fmt.sbprintf(ctx.b, " [expanded=%v]", node.expanded)
		}
		if node.has_selected && node.selected {
			strings.write_string(ctx.b, " [selected]")
		}

		if (interactive || (semantic && has_name)) && node.backend_node_id > 0 {
			ctx.next_ref += 1
			ref_id := fmt.aprintf("@e%d", ctx.next_ref, allocator = ctx.allocator)
			strings.write_byte(ctx.b, ' ')
			strings.write_string(ctx.b, ref_id)

			role_c, _ := strings.clone(role, ctx.allocator)
			name_c, _ := strings.clone(node.name, ctx.allocator)
			fid_c, _ := strings.clone(node.frame_id, ctx.allocator)
			_, _ = append(ctx.refs, Snapshot_Ref{
				ref_id          = ref_id,
				backend_node_id = node.backend_node_id,
				role            = role_c,
				name            = name_c,
				frame_id        = fid_c,
			})
		}
		strings.write_byte(ctx.b, '\n')
		child_depth = depth + 1
	}

	for cid in node.child_ids {
		if cidx, ok := ctx.by_id[cid]; ok {
			emit_ax_subtree(ctx, cidx, child_depth, raw_depth + 1, next_parent_name)
			if ctx.truncated {
				return
			}
		}
	}
}

// Pure AX tree pruner + compact formatter (cycle-safe, UTF-8 rune-safe, unit-tested without Chrome!).
// When `scope_backend_node_id > 0`, matches the AX node with that exact `backendDOMNodeId`;
// otherwise falls back to AX role / accessible name matching against `opts.scope`.
@(require_results)
prune_and_format_ax_nodes :: proc(
	nodes: []AX_Node,
	opts: Snapshot_Options,
	allocator: mem.Allocator,
	start_ref_num: int = 0,
	scope_backend_node_id: i64 = 0,
) -> (text: string, refs: []Snapshot_Ref, scope_matched: bool) {
	if len(nodes) == 0 {
		return "", nil, len(opts.scope) == 0 && scope_backend_node_id <= 0
	}

	root_idx := 0
	if scope_backend_node_id > 0 {
		found_scope := false
		for i in 0 ..< len(nodes) {
			if nodes[i].backend_node_id == scope_backend_node_id {
				root_idx = i
				found_scope = true
				break
			}
		}
		if !found_scope {
			return "", nil, false
		}
	} else if len(opts.scope) > 0 {
		found_scope := false
		for i in 0 ..< len(nodes) {
			r := normalize_ax_role(nodes[i].role)
			if r == opts.scope || nodes[i].name == opts.scope ||
			   strings.contains(nodes[i].name, opts.scope) {
				root_idx = i
				found_scope = true
				break
			}
		}
		if !found_scope {
			return "", nil, false
		}
	}

	b := strings.builder_make(0, 1024, allocator)
	refs_dyn, rerr := make([dynamic]Snapshot_Ref, 0, 32, allocator)
	if rerr != .None {
		strings.builder_destroy(&b)
		return "", nil, false
	}
	by_id, merr := make(map[string]int, len(nodes) * 2, allocator)
	if merr != .None {
		delete(refs_dyn)
		strings.builder_destroy(&b)
		return "", nil, false
	}
	defer delete(by_id)

	visited, verr := make([]bool, len(nodes), allocator)
	if verr != .None {
		delete(refs_dyn)
		strings.builder_destroy(&b)
		return "", nil, false
	}
	defer delete(visited, allocator)

	for i in 0 ..< len(nodes) {
		if len(nodes[i].node_id) > 0 {
			by_id[nodes[i].node_id] = i
		}
	}

	ctx := AX_Emit_Ctx{
		b         = &b,
		refs      = &refs_dyn,
		by_id     = by_id,
		nodes     = nodes,
		visited   = visited,
		opts      = opts,
		max_depth = opts.max_depth if opts.max_depth > 0 else 12,
		max_bytes = opts.max_bytes if opts.max_bytes > 0 else 4096,
		next_ref  = start_ref_num,
		allocator = allocator,
	}

	emit_ax_subtree(&ctx, root_idx, 0, 0, "")
	if ctx.truncated {
		strings.write_string(&b, "... (truncated)\n")
	}

	out_str, _ := strings.clone(strings.to_string(b), allocator)
	strings.builder_destroy(&b)
	return out_str, refs_dyn[:], true
}

snapshot_refs_destroy :: proc(refs: []Snapshot_Ref, allocator: mem.Allocator) {
	for r in refs {
		delete(r.ref_id, allocator)
		delete(r.role, allocator)
		delete(r.name, allocator)
		delete(r.frame_id, allocator)
		delete(r.owner_session_id, allocator)
	}
	delete(refs, allocator)
}

// Atomically replace `s.ref_table` and advance snapshot generation/nav_seq ONLY after a snapshot
// succeeds. Takes ownership of every `Snapshot_Ref` string field in `staged` (allocated with `s.allocator`).
@(private)
commit_staged_snapshot_refs :: proc(s: ^Session, staged: []Snapshot_Ref, nav_seq: u64) {
	clear_ref_table(s)
	s.snapshot_gen += 1
	s.snapshot_nav_seq = nav_seq
	for r in staged {
		key_c, _ := strings.clone(r.ref_id, s.allocator)
		s.ref_table[key_c] = r
	}
}

// Capture a compact A11y tree snapshot across the main frame and same-origin iframes.
// Assigns deterministic `@e1..@eN` refs, and updates `s.ref_table`, `s.snapshot_gen`, and `s.snapshot_nav_seq`
// atomically ONLY once snapshot capture and `--scope` matching succeed (preserving existing refs on failure).
@(require_results)
snapshot :: proc(
	s: ^Session,
	opts: Snapshot_Options = {},
	allocator: mem.Allocator = {},
) -> (string, Driver_Error) {
	if s == nil {
		return "", .Invalid_Argument
	}
	alloc := allocator if allocator.procedure != nil else s.allocator
	call_timeout := opts.timeout_ms if opts.timeout_ms > 0 else 10_000

	a: arena.Arena
	if arena.init(&a, {mode = .Growing_VM, reserve_size = 4 * mem.Megabyte}) != nil {
		return "", .Alloc_Failed
	}
	defer arena.destroy(&a)

	// 0. If `--scope` is specified, first try resolving it via Mimir's locator engine (CSS, testid=,
	// role=, text=, @eN, etc.) to get its exact `backendNodeId`. If that doesn't uniquely resolve,
	// clear the transient locator error and fall back to AX role / accessible name matching.
	scope_backend_node_id: i64 = 0
	scope_owner_sid := ""
	defer delete(scope_owner_sid, alloc)
	if len(opts.scope) > 0 {
		rt, rerr := resolve_locator_target(s, opts.scope, alloc)
		if rerr == .None {
			bid := rt.backend_node_id
			if bid <= 0 && len(rt.object_id) > 0 {
				bid = describe_object_backend_id(s, rt.owner_session_id, rt.object_id, alloc)
			}
			if bid > 0 {
				scope_backend_node_id = bid
				scope_owner_sid, _ = strings.clone(rt.owner_session_id, alloc)
			}
			release_step_objects_on(s, rt.owner_session_id)
			resolved_target_object_destroy(&rt)
		} else {
			clear_session_error(s)
		}
	}

	// 1. Collect main frame + same-origin child frames via Page.getFrameTree.
	frame_ids, ferr := make([dynamic]string, 0, 4, alloc)
	if ferr != .None {
		return "", .Alloc_Failed
	}
	defer {
		for fid in frame_ids {
			delete(fid, alloc)
		}
		delete(frame_ids)
	}

	ft_res, ft_err := cdp.call(s.cdp, s.session_id, "Page.getFrameTree", "{}", min(call_timeout, 5000), alloc)
	defer cdp.call_result_destroy(&ft_res)
	if ft_err == .None && ft_res.ok {
		if ft_obj, ok := cdp.parse_result_object(&a, ft_res.raw_frame); ok {
			if tree, tok := json.object_get_object(ft_obj, "frameTree"); tok {
				collect_frame_tree_ids(tree, &frame_ids, alloc)
			}
		}
	}

	if len(frame_ids) == 0 {
		empty_id, _ := strings.clone("", alloc)
		_, _ = append(&frame_ids, empty_id)
	}

	// Stage new refs in a temporary buffer so failed captures or unmatched `--scope` NEVER wipe existing valid `@eN` refs!
	main_nav_seq := cdp.session_nav_seq(s.cdp, s.session_id)
	staged_refs, sref_err := make([dynamic]Snapshot_Ref, 0, 32, s.allocator)
	if sref_err != .None {
		return "", .Alloc_Failed
	}
	committed := false
	defer if !committed {
		for r in staged_refs {
			delete(r.ref_id, s.allocator)
			delete(r.role, s.allocator)
			delete(r.name, s.allocator)
			delete(r.frame_id, s.allocator)
			delete(r.owner_session_id, s.allocator)
		}
		delete(staged_refs)
	}

	out_b := strings.builder_make(0, 2048, alloc)
	defer strings.builder_destroy(&out_b)

	ref_counter := 0
	any_scope_matched := len(opts.scope) == 0
	max_bytes := opts.max_bytes if opts.max_bytes > 0 else 4096

	check_main_session := (scope_backend_node_id <= 0) || (scope_owner_sid == s.session_id)
	if check_main_session {
		for fid, fi in frame_ids {
			if strings.builder_len(out_b) >= max_bytes {
				break
			}

			pw: cdp.JSON_Writer
			if cdp.jw_init(&pw, 128, alloc) != .None {
				return "", .Alloc_Failed
			}
			cdp.jw_begin_object(&pw)
			if len(fid) > 0 && fi > 0 {
				cdp.jw_kv_string(&pw, "frameId", fid)
			}
			cdp.jw_end_object(&pw)

			ax_res, ax_err := cdp.call(
				s.cdp,
				s.session_id,
				"Accessibility.getFullAXTree",
				cdp.jw_string(&pw),
				call_timeout,
				alloc,
			)
			cdp.jw_destroy(&pw)
			if ax_err != .None || !ax_res.ok {
				cdp.call_result_destroy(&ax_res)
				if fi == 0 {
					return "", .CDP_Failed
				}
				continue
			}

			arena.reset(&a)
			if ax_obj, ok := cdp.parse_result_object(&a, ax_res.raw_frame); ok {
				if nodes_arr, nok := json.object_get_array(ax_obj, "nodes"); nok {
					// Leave `frame_id` empty for main frame (`fi == 0`) so `len(ref.frame_id) > 0`
					// unambiguously identifies child iframe elements (for DOM.getFrameOwner).
					ax_fid := fid if fi > 0 else ""
					ax_nodes := parse_ax_nodes_from_json(nodes_arr, ax_fid, &a)
					sub_opts := opts
					sub_opts.max_bytes = max_bytes - strings.builder_len(out_b)
					part_txt, part_refs, matched := prune_and_format_ax_nodes(
						ax_nodes,
						sub_opts,
						alloc,
						ref_counter,
						scope_backend_node_id,
					)
					if matched {
						any_scope_matched = true
					}
					if fi > 0 && len(part_txt) > 0 {
						fmt.sbprintf(&out_b, "--- iframe %s ---\n", fid)
					}
					strings.write_string(&out_b, part_txt)
					delete(part_txt, alloc)

					for r in part_refs {
						ref_counter += 1
						rid_c, _ := strings.clone(r.ref_id, s.allocator)
						role_c, _ := strings.clone(r.role, s.allocator)
						name_c, _ := strings.clone(r.name, s.allocator)
						fid_c, _ := strings.clone(r.frame_id, s.allocator)
						osid_c, _ := strings.clone(s.session_id, s.allocator)
						_, _ = append(&staged_refs, Snapshot_Ref{
							ref_id           = rid_c,
							backend_node_id  = r.backend_node_id,
							role             = role_c,
							name             = name_c,
							frame_id         = fid_c,
							owner_session_id = osid_c,
							owner_nav_seq    = main_nav_seq,
						})
					}
					snapshot_refs_destroy(part_refs, alloc)
				}
			}
			cdp.call_result_destroy(&ax_res)
		}
	}

	// Traverse attached Cross-Origin OOPIF child sessions so interactive `@eN` elements inside
	// cross-origin iframes are surfaced directly in `snapshot` and clickable via `@eN`!
	child_frames := cdp.child_frames_for_parent(s.cdp, s.session_id, alloc)
	defer cdp.child_frame_sessions_destroy(child_frames, alloc)

	for cf in child_frames {
		if strings.builder_len(out_b) >= max_bytes {
			break
		}
		if scope_backend_node_id > 0 && scope_owner_sid != cf.session_id {
			continue
		}
		ensure_child_dom_enabled(s, cf.session_id)
		_ = cdp.send_fire_and_forget(s.cdp, cf.session_id, "Accessibility.enable", "{}")
		cf_nav_seq := cdp.session_nav_seq(s.cdp, cf.session_id)

		ax_res, ax_err := cdp.call(
			s.cdp,
			cf.session_id,
			"Accessibility.getFullAXTree",
			"{}",
			call_timeout,
			alloc,
		)
		if ax_err != .None || !ax_res.ok {
			cdp.call_result_destroy(&ax_res)
			continue
		}

		arena.reset(&a)
		if ax_obj, ok := cdp.parse_result_object(&a, ax_res.raw_frame); ok {
			if nodes_arr, nok := json.object_get_array(ax_obj, "nodes"); nok {
				ax_nodes := parse_ax_nodes_from_json(nodes_arr, cf.target_id, &a)
				sub_opts := opts
				sub_opts.max_bytes = max_bytes - strings.builder_len(out_b)
				part_txt, part_refs, matched := prune_and_format_ax_nodes(
					ax_nodes,
					sub_opts,
					alloc,
					ref_counter,
					scope_backend_node_id,
				)
				if matched {
					any_scope_matched = true
				}
				if len(part_txt) > 0 {
					fmt.sbprintf(&out_b, "--- oopif %s (%s) ---\n", cf.target_id, cf.url)
					strings.write_string(&out_b, part_txt)
				}
				delete(part_txt, alloc)

				for r in part_refs {
					ref_counter += 1
					rid_c, _ := strings.clone(r.ref_id, s.allocator)
					role_c, _ := strings.clone(r.role, s.allocator)
					name_c, _ := strings.clone(r.name, s.allocator)
					fid_c, _ := strings.clone(cf.target_id, s.allocator)
					osid_c, _ := strings.clone(cf.session_id, s.allocator)
					_, _ = append(&staged_refs, Snapshot_Ref{
						ref_id           = rid_c,
						backend_node_id  = r.backend_node_id,
						role             = role_c,
						name             = name_c,
						frame_id         = fid_c,
						owner_session_id = osid_c,
						owner_nav_seq    = cf_nav_seq,
					})
				}
				snapshot_refs_destroy(part_refs, alloc)
			}
		}
		cdp.call_result_destroy(&ax_res)
	}

	if !any_scope_matched {
		msg := fmt.aprintf("snapshot scope %q matched no AX node", opts.scope, allocator = alloc)
		set_session_error(s, msg)
		delete(msg, alloc)
		return "", .Element_Not_Found
	}

	result_str, cerr := strings.clone(strings.to_string(out_b), alloc)
	if cerr != .None {
		return "", .Alloc_Failed
	}

	commit_staged_snapshot_refs(s, staged_refs[:], main_nav_seq)
	delete(staged_refs)
	committed = true
	return result_str, .None
}
