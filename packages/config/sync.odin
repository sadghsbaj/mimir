#+vet explicit-allocators
package mimir_config

import "core:io"
import "core:mem"
import "core:strconv"
import "core:strings"
import "mimir:arena"
import sp "mimir:span"
import toml "../toml"

// Outcome of merge_config_with_template.
Config_Merge_Status :: enum u8 {
	Ok                   = 0, // merged additions applied in memory and passed strict validation
	No_Changes           = 1, // nothing missing to add and existing config passed strict validation
	Project_Parse_Error  = 2, // project mimir.toml failed TOML parsing
	Template_Parse_Error = 3, // template mimir.toml failed TOML parsing
	Validation_Failed    = 4, // merged (or unchanged) config failed strict parse_and_validate_bytes
	OOM                  = 5,
}

// Options controlling safe additive config merging.
Config_Merge_Options :: struct {
	// When true, ONLY insert Missing_Required keys (and [workspace] if missing); never add optional sections/keys.
	required_only: bool,
}

// Single added key or section recorded by merge_config_with_template.
Config_Merge_Addition :: struct {
	section:    string, // static schema section name (or "lint.rules")
	key:        string, // static schema key name, or owned rule name when key_owned == true
	is_section: bool,
	key_owned:  bool,
}

// Output of merge_config_with_template; caller must destroy via config_merge_result_destroy.
Config_Merge_Result :: struct {
	status:         Config_Merge_Status,
	merged:         string,
	additions:      []Config_Merge_Addition,
	added_keys:     int,
	added_sections: int,
	removed_keys:   int,
	migrated_keys:  int,
	validated_cfg:  Config,
	allocator:      mem.Allocator,
}

// Release all memory owned by res and zero res.
config_merge_result_destroy :: proc(res: ^Config_Merge_Result) {
	if res == nil {
		return
	}
	if res.allocator.procedure != nil {
		if len(res.merged) > 0 {
			delete(res.merged, res.allocator)
		}
		if res.additions != nil {
			for a in res.additions {
				if a.key_owned && len(a.key) > 0 {
					delete(a.key, res.allocator)
				}
			}
			delete(res.additions, res.allocator)
		}
	}
	config_destroy(&res.validated_cfg)
	res^ = {}
}

// Perform a strictly additive, comment-preserving merge of missing schema/template keys and
// sections into project_content without modifying, reordering, or deleting ANY existing user
// values, comments, blank lines, or [[overrides]] blocks.
//
// Handles all TOML v1.0.0 table forms (.Standard, .Implicit_Super, .Implicit_Dotted, .Inline)
// as well as template [lint.rules] entries, UTF-8 BOM, CRLF, and managed SHA-256 headers.
//
// Runs strict in-memory validation via parse_and_validate_bytes BEFORE returning .Ok:
// if validation fails, returns .Validation_Failed with exact diagnostics in res.validated_cfg
// so callers NEVER write an invalid mimir.toml to disk.
//
// Does NOT forge a clean `# mimir-template-sha256:` header on user-modified files.
@(require_results)
merge_config_with_template :: proc(
	config_path: string,
	project_content: string,
	template_content: string,
	opts: Config_Merge_Options = {},
	allocator: mem.Allocator = context.allocator,
) -> Config_Merge_Result {
	res: Config_Merge_Result
	res.allocator = allocator

	parse_arena: arena.Arena
	if arena.init(&parse_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 256 * mem.Kilobyte,
		commit_size  = 64 * mem.Kilobyte,
	}) != nil {
		res.status = .OOM
		return res
	}
	defer arena.destroy(&parse_arena)

	proj_res := toml.parse_string(&parse_arena, project_content)
	if proj_res.oom_hit {
		res.status = .OOM
		return res
	}
	if proj_res.has_errors || proj_res.doc == nil || proj_res.doc.root == nil {
		cfg, _ := parse_and_validate_bytes(config_path, transmute([]u8)project_content, allocator)
		res.validated_cfg = cfg
		res.status = .Project_Parse_Error
		return res
	}

	tpl_res := toml.parse_string(&parse_arena, template_content)
	if tpl_res.oom_hit {
		res.status = .OOM
		return res
	}
	if tpl_res.has_errors || tpl_res.doc == nil || tpl_res.doc.root == nil {
		res.status = .Template_Parse_Error
		return res
	}

	proj_root := proj_res.doc.root
	tpl_root := tpl_res.doc.root
	nl := _detect_newline(project_content)
	bom_end := _bom_prefix_len(project_content)

	inserts, ins_err := make([dynamic]_Text_Insert, 0, 8, allocator)
	if ins_err != .None {
		res.status = .OOM
		return res
	}
	defer {
		for ins in inserts {
			if len(ins.text) > 0 {
				delete(ins.text, allocator)
			}
		}
		delete(inserts)
	}

	additions, add_err := make([dynamic]Config_Merge_Addition, 0, 16, allocator)
	if add_err != .None {
		res.status = .OOM
		return res
	}
	additions_ownership_transferred := false
	defer {
		if !additions_ownership_transferred {
			for a in additions {
				if a.key_owned && len(a.key) > 0 {
					delete(a.key, allocator)
				}
			}
		}
		delete(additions)
	}

	headers, hdrs_ok := _collect_doc_headers(&parse_arena, project_content, proj_root, bom_end, allocator)
	if !hdrs_ok {
		res.status = .OOM
		return res
	}
	defer delete(headers)

	pending_sections, ps_err := make([dynamic]_Pending_Section, 0, 4, allocator)
	if ps_err != .None {
		res.status = .OOM
		return res
	}
	defer {
		for ps in pending_sections {
			if len(ps.text) > 0 {
				delete(ps.text, allocator)
			}
		}
		delete(pending_sections)
	}

	order_seq := 0
	eof_key_insert_ends_nl := false

	// 0. Detect deprecated `[map].cache_dir` (string value only) and migrate its value + inline comment
	//    into `[workspace].cache_dir` so `mimir config sync --merge` upgrades pre-unification configs cleanly.
	migrated_cache_dir_val: ^toml.Value = nil
	migrated_cache_dir_comment := ""
	has_migrated_cache_dir := false
	map_cache_del_start := -1
	map_cache_del_end := -1
	if proj_map_tbl, has_proj_map := toml.table_get_table(proj_root, "map"); has_proj_map {
		if old_cd, has_old_cd := toml.table_get(proj_map_tbl, "cache_dir"); has_old_cd && old_cd.value.kind == .String {
			if del_s, del_e, del_ok := _find_entry_delete_span(project_content, proj_map_tbl, old_cd, bom_end); del_ok {
				has_migrated_cache_dir = true
				migrated_cache_dir_val = &old_cd.value
				if proj_map_tbl.kind != .Inline && !sp.is_none(old_cd.span) {
					migrated_cache_dir_comment = _extract_trailing_inline_comment(project_content, int(old_cd.span.end))
				}
				map_cache_del_start = del_s
				map_cache_del_end = del_e
				res.removed_keys += 1
				if _, a_err := append(&inserts, _Text_Insert{
					offset     = del_s,
					delete_end = del_e,
					order      = order_seq,
					text       = "",
				}); a_err != .None {
					res.status = .OOM
					return res
				}
				order_seq += 1
			}
		}
	}

	// 1. Inspect every registered schema section in canonical order.
	for i in 0 ..< len(REGISTERED_SECTIONS) {
		spec := &REGISTERED_SECTIONS[i]
		proj_tbl, has_proj := toml.table_get_table(proj_root, spec.name)
		_, has_proj_any := toml.table_get(proj_root, spec.name)
		tpl_tbl, has_tpl := toml.table_get_table(tpl_root, spec.name)

		if !has_proj_any {
			should_add_section := spec.required || (!opts.required_only && has_tpl)
			if !should_add_section {
				continue
			}

			ws_override_cd := migrated_cache_dir_val if (spec.name == "workspace" && has_migrated_cache_dir) else nil
			ws_override_comment := migrated_cache_dir_comment if ws_override_cd != nil else ""
			sec_block, blk_ok := _build_missing_section_block(
				template_content,
				tpl_root,
				tpl_tbl,
				spec,
				nl,
				!opts.required_only,
				allocator,
				ws_override_cd,
				ws_override_comment,
			)
			if !blk_ok {
				res.status = .OOM
				return res
			}
			if ws_override_cd != nil {
				res.migrated_keys += 1
			}
			if !_append_pending_section(project_content, headers[:], &pending_sections, spec.name, sec_block) {
				delete(sec_block, allocator)
				res.status = .OOM
				return res
			}
			if _, a_err := append(&additions, Config_Merge_Addition{
				section    = spec.name,
				key        = "",
				is_section = true,
			}); a_err != .None {
				res.status = .OOM
				return res
			}
			res.added_sections += 1
			continue
		}

		if !has_proj {
			// Project has a non-table entry under a section name (type error); let strict validator reject it.
			continue
		}

		// Dispatch explicitly on proj_tbl.kind so we NEVER generate invalid TOML (M7204/M7207).
		switch proj_tbl.kind {
		case .Implicit_Super:
			// E.g. user wrote `[lint.rules]` without `[lint]`: emitting `[lint]` header is valid TOML.
			sb: strings.Builder
			strings.builder_init(&sb, allocator)
			added_here := 0
			for &field in spec.fields {
				if field.kind == .Table {
					continue
				}
				if toml.table_has_key(proj_tbl, field.name) {
					continue
				}
				is_migrating_cd := spec.name == "workspace" && field.name == "cache_dir" && has_migrated_cache_dir
				in_tpl := has_tpl && toml.table_has_key(tpl_tbl, field.name)
				if !field.required && !is_migrating_cd && (opts.required_only || !in_tpl) {
					continue
				}
				if added_here == 0 {
					strings.write_byte(&sb, '[')
					strings.write_string(&sb, spec.name)
					strings.write_byte(&sb, ']')
				}
				strings.write_string(&sb, nl)
				if is_migrating_cd {
					strings.write_string(&sb, "cache_dir = ")
					_write_toml_value(&sb, migrated_cache_dir_val)
					strings.write_string(&sb, migrated_cache_dir_comment)
					res.migrated_keys += 1
				} else {
					_append_key_assignment_line(&sb, template_content, tpl_tbl, spec.name, field.name, nl)
				}
				if _, a_err := append(&additions, Config_Merge_Addition{
					section = spec.name,
					key     = field.name,
				}); a_err != .None {
					strings.builder_destroy(&sb)
					res.status = .OOM
					return res
				}
				res.added_keys += 1
				added_here += 1
			}
			if added_here > 0 {
				blk := strings.to_string(sb)
				if !_append_pending_section(project_content, headers[:], &pending_sections, spec.name, blk) {
					strings.builder_destroy(&sb)
					res.status = .OOM
					return res
				}
			} else {
				strings.builder_destroy(&sb)
			}

		case .Implicit_Dotted:
			// E.g. `fmt.line_width = 80` in root scope: MUST emit dotted assignments (`fmt.<key> = <val>`),
			// inserted after the last dotted entry of this table strictly before the first `[header]`.
			insert_pos := _find_dotted_table_insert_offset(project_content, proj_root, proj_tbl)
			needs_leading_nl := insert_pos == len(project_content) && !eof_key_insert_ends_nl && (insert_pos > bom_end && project_content[insert_pos - 1] != '\n')
			if spec.name == "map" && has_migrated_cache_dir && insert_pos == map_cache_del_end &&
				map_cache_del_start > bom_end && project_content[map_cache_del_start - 1] == '\n' {
				needs_leading_nl = false
			}

			sb: strings.Builder
			strings.builder_init(&sb, allocator)
			added_here := 0
			for &field in spec.fields {
				if field.kind == .Table {
					continue
				}
				if toml.table_has_key(proj_tbl, field.name) {
					continue
				}
				is_migrating_cd := spec.name == "workspace" && field.name == "cache_dir" && has_migrated_cache_dir
				in_tpl := has_tpl && toml.table_has_key(tpl_tbl, field.name)
				if !field.required && !is_migrating_cd && (opts.required_only || !in_tpl) {
					continue
				}
				if added_here == 0 && needs_leading_nl {
					strings.write_string(&sb, nl)
				}
				strings.write_string(&sb, spec.name)
				strings.write_byte(&sb, '.')
				if is_migrating_cd {
					strings.write_string(&sb, "cache_dir = ")
					_write_toml_value(&sb, migrated_cache_dir_val)
					strings.write_string(&sb, migrated_cache_dir_comment)
					res.migrated_keys += 1
				} else {
					_append_key_assignment_line(&sb, template_content, tpl_tbl, spec.name, field.name, nl)
				}
				strings.write_string(&sb, nl)
				if _, a_err := append(&additions, Config_Merge_Addition{
					section = spec.name,
					key     = field.name,
				}); a_err != .None {
					strings.builder_destroy(&sb)
					res.status = .OOM
					return res
				}
				res.added_keys += 1
				added_here += 1
			}
			if added_here > 0 {
				if insert_pos == len(project_content) {
					eof_key_insert_ends_nl = true
				}
				if _, a_err := append(&inserts, _Text_Insert{
					offset = insert_pos,
					order  = order_seq,
					text   = strings.to_string(sb),
				}); a_err != .None {
					strings.builder_destroy(&sb)
					res.status = .OOM
					return res
				}
				order_seq += 1
			} else {
				strings.builder_destroy(&sb)
			}

		case .Inline:
			// E.g. `workspace = { include = ["src/**"], ... }`: inline tables are immutable in TOML v1.0.0,
			// so insert single-line `key = val` pairs directly inside `{ ... }` before closing `}`.
			close_pos, has_close := _find_inline_table_insert_offset(project_content, proj_tbl)
			if has_close {
				sb: strings.Builder
				strings.builder_init(&sb, allocator)
				added_here := 0
				existing_count := len(proj_tbl.entries) - (1 if (spec.name == "map" && has_migrated_cache_dir) else 0)
				has_existing := existing_count > 0

				for &field in spec.fields {
					if field.kind == .Table {
						continue
					}
					if toml.table_has_key(proj_tbl, field.name) {
						continue
					}
					is_migrating_cd := spec.name == "workspace" && field.name == "cache_dir" && has_migrated_cache_dir
					in_tpl := has_tpl && toml.table_has_key(tpl_tbl, field.name)
					if !field.required && !is_migrating_cd && (opts.required_only || !in_tpl) {
						continue
					}
					if added_here > 0 || has_existing {
						strings.write_string(&sb, ", ")
					} else {
						strings.write_byte(&sb, ' ')
					}
					if is_migrating_cd {
						strings.write_string(&sb, "cache_dir = ")
						_write_toml_value(&sb, migrated_cache_dir_val)
						res.migrated_keys += 1
					} else {
						_append_inline_key_assignment(&sb, tpl_tbl, spec.name, field.name)
					}
					if _, a_err := append(&additions, Config_Merge_Addition{
						section = spec.name,
						key     = field.name,
					}); a_err != .None {
						strings.builder_destroy(&sb)
						res.status = .OOM
						return res
					}
					res.added_keys += 1
					added_here += 1
				}

				// If lint is an inline table and template has [lint.rules] and project lacks rules,
				// add `rules = { ... }` inside the same inline table so TOML remains strictly valid.
				if spec.name == "lint" && !opts.required_only && has_tpl {
					if tpl_rules, has_tpl_rules := toml.table_get_table(tpl_tbl, "rules"); has_tpl_rules && len(tpl_rules.entries) > 0 {
						if !toml.table_has_key(proj_tbl, "rules") {
							if added_here > 0 || has_existing {
								strings.write_string(&sb, ", ")
							} else {
								strings.write_byte(&sb, ' ')
							}
							if !_append_inline_rules_assignment(&sb, tpl_rules, &additions, &res.added_keys, allocator) {
								strings.builder_destroy(&sb)
								res.status = .OOM
								return res
							}
							added_here += 1
						}
					}
				}

				// If this section is an inline table and template defines any fixed-schema nested subtables
				// (e.g. [test.e2e]) absent in project, add `<sub_name> = { ... }` inside the inline table.
				if !opts.required_only && has_tpl {
					for &field in spec.fields {
						if field.kind != .Table || len(field.sub_fields) == 0 {
							continue
						}
						tpl_sub, has_tpl_sub := toml.table_get_table(tpl_tbl, field.name)
						if !has_tpl_sub || len(tpl_sub.entries) == 0 {
							continue
						}
						if toml.table_has_key(proj_tbl, field.name) {
							continue
						}
						if added_here > 0 || has_existing {
							strings.write_string(&sb, ", ")
						} else {
							strings.write_byte(&sb, ' ')
						}
						if !_append_inline_fixed_subtable_assignment(&sb, &field, tpl_sub, &additions, &res.added_sections) {
							strings.builder_destroy(&sb)
							res.status = .OOM
							return res
						}
						added_here += 1
					}
				}

				if added_here > 0 {
					if !has_existing {
						strings.write_byte(&sb, ' ')
					}
					if _, a_err := append(&inserts, _Text_Insert{
						offset = close_pos,
						order  = order_seq,
						text   = strings.to_string(sb),
					}); a_err != .None {
						strings.builder_destroy(&sb)
						res.status = .OOM
						return res
					}
					order_seq += 1
				} else {
					strings.builder_destroy(&sb)
				}
			}

		case .Standard, .Root, .Array_Element:
			// Standard existing `[section]`: append missing keys at the exact end of this section's body.
			if sp.is_none(proj_tbl.header_span) {
				continue
			}
			insert_pos := _find_existing_section_insert_offset(project_content, proj_root, proj_tbl)
			needs_leading_nl := insert_pos == len(project_content) && !eof_key_insert_ends_nl && (insert_pos > bom_end && project_content[insert_pos - 1] != '\n')
			if spec.name == "map" && has_migrated_cache_dir && insert_pos == map_cache_del_end &&
				map_cache_del_start > bom_end && project_content[map_cache_del_start - 1] == '\n' {
				needs_leading_nl = false
			}

			sb: strings.Builder
			strings.builder_init(&sb, allocator)
			added_here := 0

			for &field in spec.fields {
				if field.kind == .Table {
					continue
				}
				if toml.table_has_key(proj_tbl, field.name) {
					continue
				}
				is_migrating_cd := spec.name == "workspace" && field.name == "cache_dir" && has_migrated_cache_dir
				in_tpl := has_tpl && toml.table_has_key(tpl_tbl, field.name)
				if !field.required && !is_migrating_cd && (opts.required_only || !in_tpl) {
					continue
				}

				if added_here == 0 && needs_leading_nl {
					strings.write_string(&sb, nl)
				}
				if is_migrating_cd {
					strings.write_string(&sb, "cache_dir = ")
					_write_toml_value(&sb, migrated_cache_dir_val)
					strings.write_string(&sb, migrated_cache_dir_comment)
					res.migrated_keys += 1
				} else {
					_append_key_assignment_line(&sb, template_content, tpl_tbl, spec.name, field.name, nl)
				}
				strings.write_string(&sb, nl)

				if _, a_err := append(&additions, Config_Merge_Addition{
					section = spec.name,
					key     = field.name,
				}); a_err != .None {
					strings.builder_destroy(&sb)
					res.status = .OOM
					return res
				}
				res.added_keys += 1
				added_here += 1
			}

			if added_here > 0 {
				if insert_pos == len(project_content) {
					eof_key_insert_ends_nl = true
				}
				if _, a_err := append(&inserts, _Text_Insert{
					offset = insert_pos,
					order  = order_seq,
					text   = strings.to_string(sb),
				}); a_err != .None {
					strings.builder_destroy(&sb)
					res.status = .OOM
					return res
				}
				order_seq += 1
			} else {
				strings.builder_destroy(&sb)
			}
		}

		// Sync missing optional [lint.rules] entries when project has [lint] (non-inline) and template has [lint.rules].
		if spec.name == "lint" && !opts.required_only && has_tpl && proj_tbl.kind != .Inline {
			if tpl_rules, has_tpl_rules := toml.table_get_table(tpl_tbl, "rules"); has_tpl_rules && len(tpl_rules.entries) > 0 {
				ok_rules := _merge_missing_lint_rules(
					project_content,
					template_content,
					proj_root,
					proj_tbl,
					tpl_rules,
					nl,
					bom_end,
					&inserts,
					headers[:],
					&pending_sections,
					&additions,
					&res.added_keys,
					&order_seq,
					&eof_key_insert_ends_nl,
					allocator,
				)
				if !ok_rules {
					res.status = .OOM
					return res
				}
			}
		}

		// Sync missing fixed-schema nested subtables (e.g. [test.mutate], [test.fuzz], [test.e2e])
		// whenever template defines them (handles .Standard, .Implicit_Super, .Implicit_Dotted, and .Inline).
		if !opts.required_only && has_tpl {
			for &field in spec.fields {
				if field.kind != .Table || len(field.sub_fields) == 0 {
					continue
				}
				tpl_sub, has_tpl_sub := toml.table_get_table(tpl_tbl, field.name)
				if !has_tpl_sub || len(tpl_sub.entries) == 0 {
					continue
				}
				// Missing subtables on an inline parent were already inserted above inside `{ ... }`.
				if proj_tbl.kind == .Inline && !toml.table_has_key(proj_tbl, field.name) {
					continue
				}
				ok_sub := _merge_missing_fixed_subtable(
					project_content,
					template_content,
					proj_root,
					tpl_root,
					proj_tbl,
					&field,
					tpl_sub,
					nl,
					bom_end,
					&inserts,
					headers[:],
					&pending_sections,
					&additions,
					&res.added_keys,
					&res.added_sections,
					&order_seq,
					&eof_key_insert_ends_nl,
					allocator,
				)
				if !ok_sub {
					res.status = .OOM
					return res
				}
			}
		}
	}

	// 2. Group pending missing sections by their logical insertion offset (ordered by canonical rank)
	//    and emit one comment-preserving section-block insert per distinct offset.
	if len(pending_sections) > 0 {
		for i := 1; i < len(pending_sections); i += 1 {
			cur := pending_sections[i]
			j := i - 1
			for j >= 0 && (pending_sections[j].offset > cur.offset ||
				(pending_sections[j].offset == cur.offset &&
					(pending_sections[j].rank > cur.rank ||
						(pending_sections[j].rank == cur.rank && pending_sections[j].seq > cur.seq)))) {
				pending_sections[j + 1] = pending_sections[j]
				j -= 1
			}
			pending_sections[j + 1] = cur
		}

		gi := 0
		for gi < len(pending_sections) {
			sec_offset := pending_sections[gi].offset
			ge := gi + 1
			for ge < len(pending_sections) && pending_sections[ge].offset == sec_offset {
				ge += 1
			}

			sec_text := ""
			if ge - gi == 1 {
				sec_text = pending_sections[gi].text
				pending_sections[gi].text = ""
			} else {
				sb: strings.Builder
				strings.builder_init(&sb, allocator)
				for k in gi ..< ge {
					if k > gi {
						strings.write_string(&sb, nl)
						strings.write_string(&sb, nl)
					}
					strings.write_string(&sb, pending_sections[k].text)
				}
				sec_text = strings.to_string(sb)
			}

			if _, a_err := append(&inserts, _Text_Insert{
				offset           = sec_offset,
				order            = order_seq,
				text             = sec_text,
				is_section_block = true,
			}); a_err != .None {
				delete(sec_text, allocator)
				res.status = .OOM
				return res
			}
			order_seq += 1
			gi = ge
		}
	}

	// 3. If nothing to add, still run strict validation so broken configs are caught cleanly.
	if len(inserts) == 0 {
		cfg, st := parse_and_validate_bytes(config_path, transmute([]u8)project_content, allocator)
		res.validated_cfg = cfg
		if st == .Ok && cfg.valid {
			res.status = .No_Changes
		} else {
			res.status = .Validation_Failed
		}
		return res
	}

	// 4. Sort inserts stably by (offset, order) and stitch verbatim original slices + inserts.
	for i := 1; i < len(inserts); i += 1 {
		cur := inserts[i]
		j := i - 1
		for j >= 0 && (inserts[j].offset > cur.offset || (inserts[j].offset == cur.offset && inserts[j].order > cur.order)) {
			inserts[j + 1] = inserts[j]
			j -= 1
		}
		inserts[j + 1] = cur
	}

	total_cap := len(project_content)
	for ins in inserts {
		total_cap += len(ins.text)
		if ins.is_section_block {
			total_cap += 4 * len(nl)
		}
	}
	out_sb: strings.Builder
	if _, b_err := strings.builder_init_len_cap(&out_sb, 0, total_cap, allocator); b_err != .None {
		res.status = .OOM
		return res
	}

	cursor := 0
	for ins in inserts {
		off := clamp(ins.offset, cursor, len(project_content))
		if off > cursor {
			strings.write_string(&out_sb, project_content[cursor:off])
		}
		if ins.is_section_block {
			written := strings.to_string(out_sb)
			has_prior_content := false
			for ci in bom_end ..< len(written) {
				if written[ci] != '\n' && written[ci] != '\r' {
					has_prior_content = true
					break
				}
			}
			if has_prior_content {
				trailing_nls := _count_trailing_newlines(written)
				if trailing_nls == 0 {
					strings.write_string(&out_sb, nl)
					strings.write_string(&out_sb, nl)
				} else if trailing_nls == 1 {
					strings.write_string(&out_sb, nl)
				}
			}
			strings.write_string(&out_sb, ins.text)
			if off < len(project_content) {
				leading_nls := _count_leading_newlines(project_content[off:])
				if leading_nls == 0 {
					strings.write_string(&out_sb, nl)
					strings.write_string(&out_sb, nl)
				} else if leading_nls == 1 {
					strings.write_string(&out_sb, nl)
				}
			} else {
				strings.write_string(&out_sb, nl)
			}
		} else {
			strings.write_string(&out_sb, ins.text)
		}
		if ins.delete_end > off {
			cursor = clamp(ins.delete_end, off, len(project_content))
		} else {
			cursor = off
		}
	}
	if cursor < len(project_content) {
		strings.write_string(&out_sb, project_content[cursor:])
	}
	merged_str := strings.to_string(out_sb)

	// 5. Mandatory strict in-memory pre-write validation before ever allowing a write to disk.
	cfg, st := parse_and_validate_bytes(config_path, transmute([]u8)merged_str, allocator)
	res.validated_cfg = cfg
	res.merged = merged_str

	add_slice, sl_err := make([]Config_Merge_Addition, len(additions), allocator)
	if sl_err == .None {
		copy(add_slice, additions[:])
		res.additions = add_slice
		additions_ownership_transferred = true
	}

	if st != .Ok || !cfg.valid {
		res.status = .Validation_Failed
		return res
	}

	res.status = .Ok
	return res
}

// =============================================================================
// Unified Diff Preview Helper (Self-Contained, Zero Leaks)
// =============================================================================

@(private = "file")
_DIFF_CONTEXT_LINES :: 3

@(private = "file")
_DIFF_MAX_DP_CELLS :: 4_000_000 // ~16 MiB cap before graceful fallback

@(private = "file")
_Diff_Op_Kind :: enum u8 {
	Equal  = 0,
	Delete = 1,
	Insert = 2,
}

@(private = "file")
_Diff_Op :: struct {
	kind:    _Diff_Op_Kind,
	old_idx: int,
	new_idx: int,
}

// Write a deterministic standard unified diff (`--- a/<path>`, `+++ b/<path>`, `@@ ... @@`)
// with 3 lines of context. Writes nothing when old_text == new_text or when all line ops are equal.
@(require_results)
write_config_unified_diff :: proc(
	w: io.Writer,
	path: string,
	old_text: string,
	new_text: string,
	allocator: mem.Allocator = context.allocator,
) -> io.Error {
	if old_text == new_text {
		return .None
	}

	old_lines, old_ends_nl, old_ok := _split_diff_lines(old_text, allocator)
	if !old_ok {
		return .Unknown
	}
	defer delete(old_lines, allocator)

	new_lines, new_ends_nl, new_ok := _split_diff_lines(new_text, allocator)
	if !new_ok {
		return .Unknown
	}
	defer delete(new_lines, allocator)

	n_old := len(old_lines)
	n_new := len(new_lines)

	prefix := 0
	min_len := min(n_old, n_new)
	for prefix < min_len && _diff_line_eq(old_lines, prefix, old_ends_nl, new_lines, prefix, new_ends_nl) {
		prefix += 1
	}

	suffix := 0
	rem_min := min(n_old - prefix, n_new - prefix)
	for suffix < rem_min &&
		_diff_line_eq(old_lines, n_old - 1 - suffix, old_ends_nl, new_lines, n_new - 1 - suffix, new_ends_nl) {
		suffix += 1
	}

	ops, ops_err := make([dynamic]_Diff_Op, 0, max(n_old, n_new) + 8, allocator)
	if ops_err != .None {
		return .Unknown
	}
	defer delete(ops)

	for i in 0 ..< prefix {
		_, _ = append(&ops, _Diff_Op{kind = .Equal, old_idx = i, new_idx = i})
	}

	old_mid := old_lines[prefix:n_old - suffix]
	new_mid := new_lines[prefix:n_new - suffix]
	old_mid_ends_nl := true if suffix > 0 else old_ends_nl
	new_mid_ends_nl := true if suffix > 0 else new_ends_nl
	if len(old_mid) > 0 || len(new_mid) > 0 {
		if !_diff_middle_lcs(&ops, old_mid, old_mid_ends_nl, new_mid, new_mid_ends_nl, prefix, prefix, allocator) {
			return .Unknown
		}
	}

	old_suf_start := n_old - suffix
	new_suf_start := n_new - suffix
	for i in 0 ..< suffix {
		_, _ = append(&ops, _Diff_Op{
			kind    = .Equal,
			old_idx = old_suf_start + i,
			new_idx = new_suf_start + i,
		})
	}

	// Do not emit empty diff headers when every line op is equal (e.g. CRLF-only differences).
	has_change := false
	for op in ops {
		if op.kind != .Equal {
			has_change = true
			break
		}
	}
	if !has_change {
		return .None
	}

	_diff_write_str(w, "--- a/") or_return
	_diff_write_str(w, path) or_return
	io.write_byte(w, '\n') or_return
	_diff_write_str(w, "+++ b/") or_return
	_diff_write_str(w, path) or_return
	io.write_byte(w, '\n') or_return

	n_ops := len(ops)
	i := 0
	for i < n_ops {
		for i < n_ops && ops[i].kind == .Equal {
			i += 1
		}
		if i >= n_ops {
			break
		}

		hunk_start := max(i - _DIFF_CONTEXT_LINES, 0)
		hunk_end := i
		for hunk_end < n_ops {
			for hunk_end < n_ops && ops[hunk_end].kind != .Equal {
				hunk_end += 1
			}
			eq_start := hunk_end
			for hunk_end < n_ops && ops[hunk_end].kind == .Equal {
				hunk_end += 1
			}
			eq_len := hunk_end - eq_start
			if hunk_end >= n_ops {
				hunk_end = min(eq_start + _DIFF_CONTEXT_LINES, n_ops)
				break
			}
			if eq_len > 2 * _DIFF_CONTEXT_LINES {
				hunk_end = eq_start + _DIFF_CONTEXT_LINES
				break
			}
		}

		_write_diff_hunk(w, ops[hunk_start:hunk_end], old_lines, new_lines, old_ends_nl, new_ends_nl) or_return
		i = hunk_end
	}

	return .None
}

// =============================================================================
// Internal Merge & Offset Helpers
// =============================================================================

@(private = "file", require_results)
_bom_prefix_len :: proc "contextless" (s: string) -> int {
	if len(s) >= 3 && s[0] == 0xEF && s[1] == 0xBB && s[2] == 0xBF {
		return 3
	}
	return 0
}

@(private = "file", require_results)
_detect_newline :: proc "contextless" (s: string) -> string {
	for i := 0; i + 1 < len(s); i += 1 {
		if s[i] == '\r' && s[i + 1] == '\n' {
			return "\r\n"
		}
		if s[i] == '\n' {
			return "\n"
		}
	}
	return "\n"
}

@(private = "file", require_results)
_count_leading_newlines :: proc "contextless" (s: string) -> int {
	count := 0
	p := 0
	n := len(s)
	for p < n {
		if s[p] == '\r' && p + 1 < n && s[p + 1] == '\n' {
			count += 1
			p += 2
		} else if s[p] == '\n' {
			count += 1
			p += 1
		} else {
			break
		}
	}
	return count
}

@(private = "file", require_results)
_count_trailing_newlines :: proc "contextless" (s: string) -> int {
	count := 0
	p := len(s)
	for p > 0 {
		if s[p - 1] == '\n' {
			count += 1
			p -= 1
			if p > 0 && s[p - 1] == '\r' {
				p -= 1
			}
		} else {
			break
		}
	}
	return count
}

@(private = "file")
_write_normalized_newlines :: proc(sb: ^strings.Builder, text: string, nl: string) {
	i := 0
	n := len(text)
	for i < n {
		if text[i] == '\r' && i + 1 < n && text[i + 1] == '\n' {
			strings.write_string(sb, nl)
			i += 2
		} else if text[i] == '\n' {
			strings.write_string(sb, nl)
			i += 1
		} else {
			strings.write_byte(sb, text[i])
			i += 1
		}
	}
}

@(private = "file")
_append_key_assignment_line :: proc(
	sb: ^strings.Builder,
	tpl_src: string,
	tpl_tbl: ^toml.Table,
	section: string,
	key: string,
	nl: string,
) {
	if tpl_tbl != nil && tpl_tbl.kind == .Standard {
		if raw_line, ok := _extract_template_entry_line(tpl_src, tpl_tbl, key); ok {
			_write_normalized_newlines(sb, raw_line, nl)
			return
		}
	}
	if tpl_tbl != nil {
		if entry, found := toml.table_get(tpl_tbl, key); found {
			_write_toml_key(sb, key)
			strings.write_string(sb, " = ")
			_write_toml_value(sb, &entry.value)
			return
		}
	}
	strings.write_string(sb, key)
	strings.write_string(sb, " = ")
	if def, ok := _schema_default_toml(section, key); ok {
		strings.write_string(sb, def)
	}
}

// Single-line `key = val` serializer safe for insertion inside TOML inline tables `{ ... }`.
@(private = "file")
_append_inline_key_assignment :: proc(
	sb: ^strings.Builder,
	tpl_tbl: ^toml.Table,
	section: string,
	key: string,
) {
	_write_toml_key(sb, key)
	strings.write_string(sb, " = ")
	if tpl_tbl != nil {
		if entry, found := toml.table_get(tpl_tbl, key); found {
			_write_toml_value(sb, &entry.value)
			return
		}
	}
	if def, ok := _schema_default_toml(section, key); ok {
		strings.write_string(sb, def)
	}
}

@(private = "file", require_results)
_append_inline_rules_assignment :: proc(
	sb: ^strings.Builder,
	tpl_rules: ^toml.Table,
	additions: ^[dynamic]Config_Merge_Addition,
	added_keys: ^int,
	allocator: mem.Allocator,
) -> bool {
	n := len(tpl_rules.entries)
	indices, err := make([]int, n, allocator)
	if err != .None {
		return false
	}
	defer delete(indices, allocator)
	for i in 0 ..< n {
		indices[i] = i
	}
	_sort_entry_indices(tpl_rules, indices)

	strings.write_string(sb, "rules = { ")
	for idx, i in indices {
		if i > 0 {
			strings.write_string(sb, ", ")
		}
		re := &tpl_rules.entries[idx]
		_write_toml_key(sb, re.key)
		strings.write_string(sb, " = ")
		_write_toml_value(sb, &re.value)

		cloned_key, c_err := strings.clone(re.key, allocator)
		if c_err != .None {
			return false
		}
		if _, a_err := append(additions, Config_Merge_Addition{
			section   = "lint.rules",
			key       = cloned_key,
			key_owned = true,
		}); a_err != .None {
			delete(cloned_key, allocator)
			return false
		}
		added_keys^ += 1
	}
	strings.write_string(sb, " }")
	return true
}

@(private = "file")
_write_inline_fixed_subtable_body :: proc(
	sb: ^strings.Builder,
	field: ^Field_Spec,
	tpl_sub: ^toml.Table,
) {
	strings.write_string(sb, "{ ")
	wrote := 0
	for &sf in field.sub_fields {
		if sf.kind == .Table {
			if len(sf.sub_fields) == 0 {
				continue
			}
			tpl_nested, has_nested := toml.table_get_table(tpl_sub, sf.name)
			if !has_nested || len(tpl_nested.entries) == 0 {
				continue
			}
			if wrote > 0 {
				strings.write_string(sb, ", ")
			}
			_write_toml_key(sb, sf.name)
			strings.write_string(sb, " = ")
			_write_inline_fixed_subtable_body(sb, &sf, tpl_nested)
			wrote += 1
			continue
		}
		entry, found := toml.table_get(tpl_sub, sf.name)
		if !found {
			continue
		}
		if wrote > 0 {
			strings.write_string(sb, ", ")
		}
		_write_toml_key(sb, sf.name)
		strings.write_string(sb, " = ")
		_write_toml_value(sb, &entry.value)
		wrote += 1
	}
	strings.write_string(sb, " }")
}

@(private = "file", require_results)
_append_inline_fixed_subtable_assignment :: proc(
	sb: ^strings.Builder,
	field: ^Field_Spec,
	tpl_sub: ^toml.Table,
	additions: ^[dynamic]Config_Merge_Addition,
	added_sections: ^int,
) -> bool {
	_write_toml_key(sb, field.name)
	strings.write_string(sb, " = ")
	_write_inline_fixed_subtable_body(sb, field, tpl_sub)

	if _, a_err := append(additions, Config_Merge_Addition{
		section    = field.sub_section,
		key        = "",
		is_section = true,
	}); a_err != .None {
		return false
	}
	added_sections^ += 1
	return true
}

@(private = "file", require_results)
_build_missing_fixed_subtable_block :: proc(
	tpl_src: string,
	tpl_root: ^toml.Table,
	tpl_sub: ^toml.Table,
	field: ^Field_Spec,
	nl: string,
	allocator: mem.Allocator,
) -> (
	string,
	bool,
) {
	sb: strings.Builder
	if _, err := strings.builder_init_len_cap(&sb, 0, 128, allocator); err != .None {
		return "", false
	}

	wrote_raw := false
	if tpl_sub != nil && tpl_sub.kind == .Standard {
		if raw_blk, ok := _extract_template_section_block(tpl_src, tpl_root, tpl_sub); ok {
			_write_normalized_newlines(&sb, raw_blk, nl)
			wrote_raw = true
		}
	}

	if !wrote_raw {
		strings.write_byte(&sb, '[')
		strings.write_string(&sb, field.sub_section)
		strings.write_byte(&sb, ']')
		for &sf in field.sub_fields {
			if sf.kind == .Table {
				continue
			}
			if tpl_sub != nil {
				if entry, found := toml.table_get(tpl_sub, sf.name); found {
					strings.write_string(&sb, nl)
					_write_toml_key(&sb, sf.name)
					strings.write_string(&sb, " = ")
					_write_toml_value(&sb, &entry.value)
				}
			}
		}
	}

	// Recursively include deeper fixed-schema subtables defined in template (e.g. [test.e2e.chaos] under [test.e2e]).
	if tpl_sub != nil {
		for &sf in field.sub_fields {
			if sf.kind != .Table || len(sf.sub_fields) == 0 {
				continue
			}
			tpl_nested, has_nested := toml.table_get_table(tpl_sub, sf.name)
			if !has_nested || len(tpl_nested.entries) == 0 {
				continue
			}
			if wrote_raw && (tpl_nested.kind == .Inline || tpl_nested.kind == .Implicit_Dotted) {
				continue
			}
			nested_blk, n_ok := _build_missing_fixed_subtable_block(tpl_src, tpl_root, tpl_nested, &sf, nl, allocator)
			if !n_ok {
				strings.builder_destroy(&sb)
				return "", false
			}
			strings.write_string(&sb, nl)
			strings.write_string(&sb, nl)
			strings.write_string(&sb, nested_blk)
			delete(nested_blk, allocator)
		}
	}
	return strings.to_string(sb), true
}

@(private = "file", require_results)
_merge_missing_fixed_subtable :: proc(
	project_content: string,
	template_content: string,
	proj_root: ^toml.Table,
	tpl_root: ^toml.Table,
	proj_parent: ^toml.Table,
	field: ^Field_Spec,
	tpl_sub: ^toml.Table,
	nl: string,
	bom_end: int,
	inserts: ^[dynamic]_Text_Insert,
	headers: []_Doc_Header,
	pending_sections: ^[dynamic]_Pending_Section,
	additions: ^[dynamic]Config_Merge_Addition,
	added_keys: ^int,
	added_sections: ^int,
	order_seq: ^int,
	eof_key_insert_ends_nl: ^bool,
	allocator: mem.Allocator,
) -> bool {
	proj_sub, has_proj_sub := toml.table_get_table(proj_parent, field.name)
	_, has_proj_sub_any := toml.table_get(proj_parent, field.name)
	if has_proj_sub_any && !has_proj_sub {
		// Non-table subtable value in project (type error); let strict validator report it.
		return true
	}

	if !has_proj_sub {
		blk, blk_ok := _build_missing_fixed_subtable_block(template_content, tpl_root, tpl_sub, field, nl, allocator)
		if !blk_ok {
			return false
		}
		if !_append_pending_section(project_content, headers, pending_sections, field.sub_section, blk) {
			delete(blk, allocator)
			return false
		}
		if _, a_err := append(additions, Config_Merge_Addition{
			section    = field.sub_section,
			key        = "",
			is_section = true,
		}); a_err != .None {
			return false
		}
		added_sections^ += 1
		return true
	}

	// Collect schema subfields present in template but absent in project subtable.
	missing_fields, mf_err := make([dynamic]int, 0, len(field.sub_fields), allocator)
	if mf_err != .None {
		return false
	}
	defer delete(missing_fields)

	for &sf, i in field.sub_fields {
		if sf.kind == .Table {
			continue
		}
		if toml.table_has_key(proj_sub, sf.name) {
			continue
		}
		if !toml.table_has_key(tpl_sub, sf.name) {
			continue
		}
		if _, a_err := append(&missing_fields, i); a_err != .None {
			return false
		}
	}
	if len(missing_fields) > 0 {
		for fi in missing_fields {
			sf := &field.sub_fields[fi]
			if _, a_err := append(additions, Config_Merge_Addition{
				section = field.sub_section,
				key     = sf.name,
			}); a_err != .None {
				return false
			}
			added_keys^ += 1
		}

		switch proj_sub.kind {
		case .Inline:
			close_pos, has_close := _find_inline_table_insert_offset(project_content, proj_sub)
			if has_close {
				sb: strings.Builder
				strings.builder_init(&sb, allocator)
				has_existing := len(proj_sub.entries) > 0
				for fi, i in missing_fields {
					sf := &field.sub_fields[fi]
					if i > 0 || has_existing {
						strings.write_string(&sb, ", ")
					} else {
						strings.write_byte(&sb, ' ')
					}
					_append_inline_key_assignment(&sb, tpl_sub, field.sub_section, sf.name)
				}
				if !has_existing {
					strings.write_byte(&sb, ' ')
				}
				if _, a_err := append(inserts, _Text_Insert{
					offset = close_pos,
					order  = order_seq^,
					text   = strings.to_string(sb),
				}); a_err != .None {
					strings.builder_destroy(&sb)
					return false
				}
				order_seq^ += 1
			}

		case .Implicit_Dotted:
			// When the dotted subtable lives inside an inline parent (e.g. `test = { e2e.url = "..." }`),
			// we MUST insert single-line `, <sub_name>.<key> = <val>` pairs inside `proj_parent`'s `{ ... }`
			// rather than emitting top-level lines after `}`.
			if proj_parent.kind == .Inline {
				close_pos, has_close := _find_inline_table_insert_offset(project_content, proj_parent)
				if has_close {
					sb: strings.Builder
					strings.builder_init(&sb, allocator)
					has_existing := len(proj_parent.entries) > 0
					for fi, i in missing_fields {
						sf := &field.sub_fields[fi]
						if i > 0 || has_existing {
							strings.write_string(&sb, ", ")
						} else {
							strings.write_byte(&sb, ' ')
						}
						_write_toml_key(&sb, field.name)
						strings.write_byte(&sb, '.')
						_append_inline_key_assignment(&sb, tpl_sub, field.sub_section, sf.name)
					}
					if _, a_err := append(inserts, _Text_Insert{
						offset = close_pos,
						order  = order_seq^,
						text   = strings.to_string(sb),
					}); a_err != .None {
						strings.builder_destroy(&sb)
						return false
					}
					order_seq^ += 1
				}
			} else {
				insert_pos := _find_dotted_table_insert_offset(project_content, proj_root, proj_sub)
				needs_leading_nl := insert_pos == len(project_content) && !eof_key_insert_ends_nl^ && (insert_pos > bom_end && project_content[insert_pos - 1] != '\n')

				sb: strings.Builder
				strings.builder_init(&sb, allocator)
				if needs_leading_nl {
					strings.write_string(&sb, nl)
				}
				for fi in missing_fields {
					sf := &field.sub_fields[fi]
					if proj_parent.kind == .Implicit_Dotted {
						strings.write_string(&sb, field.sub_section)
						strings.write_byte(&sb, '.')
					} else {
						strings.write_string(&sb, field.name)
						strings.write_byte(&sb, '.')
					}
					_append_key_assignment_line(&sb, template_content, tpl_sub, field.sub_section, sf.name, nl)
					strings.write_string(&sb, nl)
				}
				if insert_pos == len(project_content) {
					eof_key_insert_ends_nl^ = true
				}
				if _, a_err := append(inserts, _Text_Insert{
					offset = insert_pos,
					order  = order_seq^,
					text   = strings.to_string(sb),
				}); a_err != .None {
					strings.builder_destroy(&sb)
					return false
				}
				order_seq^ += 1
			}

		case .Implicit_Super:
			sb: strings.Builder
			strings.builder_init(&sb, allocator)
			strings.write_byte(&sb, '[')
			strings.write_string(&sb, field.sub_section)
			strings.write_byte(&sb, ']')
			for fi in missing_fields {
				sf := &field.sub_fields[fi]
				strings.write_string(&sb, nl)
				_append_key_assignment_line(&sb, template_content, tpl_sub, field.sub_section, sf.name, nl)
			}
			if !_append_pending_section(project_content, headers, pending_sections, field.sub_section, strings.to_string(sb)) {
				strings.builder_destroy(&sb)
				return false
			}

		case .Standard, .Root, .Array_Element:
			if !sp.is_none(proj_sub.header_span) {
				insert_pos := _find_existing_section_insert_offset(project_content, proj_root, proj_sub)
				needs_leading_nl := insert_pos == len(project_content) && !eof_key_insert_ends_nl^ && (insert_pos > bom_end && project_content[insert_pos - 1] != '\n')

				sb: strings.Builder
				strings.builder_init(&sb, allocator)
				if needs_leading_nl {
					strings.write_string(&sb, nl)
				}
				for fi in missing_fields {
					sf := &field.sub_fields[fi]
					_append_key_assignment_line(&sb, template_content, tpl_sub, field.sub_section, sf.name, nl)
					strings.write_string(&sb, nl)
				}
				if insert_pos == len(project_content) {
					eof_key_insert_ends_nl^ = true
				}
				if _, a_err := append(inserts, _Text_Insert{
					offset = insert_pos,
					order  = order_seq^,
					text   = strings.to_string(sb),
				}); a_err != .None {
					strings.builder_destroy(&sb)
					return false
				}
				order_seq^ += 1
			}
		}
	}

	// Recurse into any deeper fixed-schema nested subtables (e.g. [test.e2e.chaos] under [test.e2e])
	// whenever the template defines them.
	if proj_sub.kind == .Inline {
		close_pos, has_close := _find_inline_table_insert_offset(project_content, proj_sub)
		if has_close {
			sb: strings.Builder
			strings.builder_init(&sb, allocator)
			has_existing := len(proj_sub.entries) > 0 || len(missing_fields) > 0
			wrote_nested := 0
			for &sf in field.sub_fields {
				if sf.kind != .Table || len(sf.sub_fields) == 0 {
					continue
				}
				tpl_nested, has_tpl_nested := toml.table_get_table(tpl_sub, sf.name)
				if !has_tpl_nested || len(tpl_nested.entries) == 0 {
					continue
				}
				if _, exists := toml.table_get(proj_sub, sf.name); exists {
					continue
				}
				if wrote_nested > 0 || has_existing {
					strings.write_string(&sb, ", ")
				} else {
					strings.write_byte(&sb, ' ')
				}
				if !_append_inline_fixed_subtable_assignment(&sb, &sf, tpl_nested, additions, added_sections) {
					strings.builder_destroy(&sb)
					return false
				}
				wrote_nested += 1
			}
			if wrote_nested > 0 {
				if !has_existing {
					strings.write_byte(&sb, ' ')
				}
				if _, a_err := append(inserts, _Text_Insert{
					offset = close_pos,
					order  = order_seq^,
					text   = strings.to_string(sb),
				}); a_err != .None {
					strings.builder_destroy(&sb)
					return false
				}
				order_seq^ += 1
			} else {
				strings.builder_destroy(&sb)
			}
		}
	} else if proj_sub.kind == .Implicit_Dotted && proj_parent.kind == .Inline {
		close_pos, has_close := _find_inline_table_insert_offset(project_content, proj_parent)
		if has_close {
			sb: strings.Builder
			strings.builder_init(&sb, allocator)
			has_existing := len(proj_parent.entries) > 0 || len(missing_fields) > 0
			wrote_nested := 0
			for &sf in field.sub_fields {
				if sf.kind != .Table || len(sf.sub_fields) == 0 {
					continue
				}
				tpl_nested, has_tpl_nested := toml.table_get_table(tpl_sub, sf.name)
				if !has_tpl_nested || len(tpl_nested.entries) == 0 {
					continue
				}
				if _, exists := toml.table_get(proj_sub, sf.name); exists {
					continue
				}
				if wrote_nested > 0 || has_existing {
					strings.write_string(&sb, ", ")
				} else {
					strings.write_byte(&sb, ' ')
				}
				_write_toml_key(&sb, field.name)
				strings.write_byte(&sb, '.')
				if !_append_inline_fixed_subtable_assignment(&sb, &sf, tpl_nested, additions, added_sections) {
					strings.builder_destroy(&sb)
					return false
				}
				wrote_nested += 1
			}
			if wrote_nested > 0 {
				if _, a_err := append(inserts, _Text_Insert{
					offset = close_pos,
					order  = order_seq^,
					text   = strings.to_string(sb),
				}); a_err != .None {
					strings.builder_destroy(&sb)
					return false
				}
				order_seq^ += 1
			} else {
				strings.builder_destroy(&sb)
			}
		}
	} else {
		for &sf in field.sub_fields {
			if sf.kind != .Table || len(sf.sub_fields) == 0 {
				continue
			}
			tpl_nested, has_tpl_nested := toml.table_get_table(tpl_sub, sf.name)
			if !has_tpl_nested || len(tpl_nested.entries) == 0 {
				continue
			}
			if !_merge_missing_fixed_subtable(
				project_content,
				template_content,
				proj_root,
				tpl_root,
				proj_sub,
				&sf,
				tpl_nested,
				nl,
				bom_end,
				inserts,
				headers,
				pending_sections,
				additions,
				added_keys,
				added_sections,
				order_seq,
				eof_key_insert_ends_nl,
				allocator,
			) {
				return false
			}
		}
	}

	return true
}

@(private = "file", require_results)
_merge_missing_lint_rules :: proc(
	project_content: string,
	template_content: string,
	proj_root: ^toml.Table,
	proj_lint: ^toml.Table,
	tpl_rules: ^toml.Table,
	nl: string,
	bom_end: int,
	inserts: ^[dynamic]_Text_Insert,
	headers: []_Doc_Header,
	pending_sections: ^[dynamic]_Pending_Section,
	additions: ^[dynamic]Config_Merge_Addition,
	added_keys: ^int,
	order_seq: ^int,
	eof_key_insert_ends_nl: ^bool,
	allocator: mem.Allocator,
) -> bool {
	proj_rules, has_proj_rules := toml.table_get_table(proj_lint, "rules")
	_, has_proj_rules_any := toml.table_get(proj_lint, "rules")
	if has_proj_rules_any && !has_proj_rules {
		// Non-table `rules` entry in [lint] (type error); let strict validator report it.
		return true
	}

	missing_idx, m_err := make([dynamic]int, 0, len(tpl_rules.entries), allocator)
	if m_err != .None {
		return false
	}
	defer delete(missing_idx)

	for &re, i in tpl_rules.entries {
		if !has_proj_rules || !toml.table_has_key(proj_rules, re.key) {
			if _, a_err := append(&missing_idx, i); a_err != .None {
				return false
			}
		}
	}
	if len(missing_idx) == 0 {
		return true
	}
	_sort_entry_indices(tpl_rules, missing_idx[:])

	// Record additions first (owned clones of rule keys).
	for idx in missing_idx {
		re := &tpl_rules.entries[idx]
		cloned_key, c_err := strings.clone(re.key, allocator)
		if c_err != .None {
			return false
		}
		if _, a_err := append(additions, Config_Merge_Addition{
			section   = "lint.rules",
			key       = cloned_key,
			key_owned = true,
		}); a_err != .None {
			delete(cloned_key, allocator)
			return false
		}
		added_keys^ += 1
	}

	if !has_proj_rules {
		// Emit a new `[lint.rules]` block into pending_sections right after `[lint]`.
		sb: strings.Builder
		strings.builder_init(&sb, allocator)
		strings.write_string(&sb, "[lint.rules]")
		for idx in missing_idx {
			re := &tpl_rules.entries[idx]
			strings.write_string(&sb, nl)
			_append_rule_entry_line(&sb, template_content, tpl_rules, re, nl)
		}
		if !_append_pending_section(project_content, headers, pending_sections, "lint.rules", strings.to_string(sb)) {
			strings.builder_destroy(&sb)
			return false
		}
		return true
	}

	switch proj_rules.kind {
	case .Inline:
		close_pos, has_close := _find_inline_table_insert_offset(project_content, proj_rules)
		if !has_close {
			return true
		}
		sb: strings.Builder
		strings.builder_init(&sb, allocator)
		has_existing := len(proj_rules.entries) > 0
		for idx, i in missing_idx {
			if i > 0 || has_existing {
				strings.write_string(&sb, ", ")
			} else {
				strings.write_byte(&sb, ' ')
			}
			re := &tpl_rules.entries[idx]
			_write_toml_key(&sb, re.key)
			strings.write_string(&sb, " = ")
			_write_toml_value(&sb, &re.value)
		}
		if !has_existing {
			strings.write_byte(&sb, ' ')
		}
		if _, a_err := append(inserts, _Text_Insert{
			offset = close_pos,
			order  = order_seq^,
			text   = strings.to_string(sb),
		}); a_err != .None {
			strings.builder_destroy(&sb)
			return false
		}
		order_seq^ += 1
		return true

	case .Implicit_Dotted:
		insert_pos := _find_dotted_table_insert_offset(project_content, proj_root, proj_rules)
		needs_leading_nl := insert_pos == len(project_content) && !eof_key_insert_ends_nl^ && (insert_pos > bom_end && project_content[insert_pos - 1] != '\n')
		prefix := "lint.rules." if proj_lint.kind == .Implicit_Dotted else "rules."

		sb: strings.Builder
		strings.builder_init(&sb, allocator)
		if needs_leading_nl {
			strings.write_string(&sb, nl)
		}
		for idx in missing_idx {
			re := &tpl_rules.entries[idx]
			strings.write_string(&sb, prefix)
			_write_toml_key(&sb, re.key)
			strings.write_string(&sb, " = ")
			_write_toml_value(&sb, &re.value)
			strings.write_string(&sb, nl)
		}
		if insert_pos == len(project_content) {
			eof_key_insert_ends_nl^ = true
		}
		if _, a_err := append(inserts, _Text_Insert{
			offset = insert_pos,
			order  = order_seq^,
			text   = strings.to_string(sb),
		}); a_err != .None {
			strings.builder_destroy(&sb)
			return false
		}
		order_seq^ += 1
		return true

	case .Standard, .Implicit_Super, .Root, .Array_Element:
		if sp.is_none(proj_rules.header_span) {
			return true
		}
		insert_pos := _find_existing_section_insert_offset(project_content, proj_root, proj_rules)
		needs_leading_nl := insert_pos == len(project_content) && !eof_key_insert_ends_nl^ && (insert_pos > bom_end && project_content[insert_pos - 1] != '\n')

		sb: strings.Builder
		strings.builder_init(&sb, allocator)
		if needs_leading_nl {
			strings.write_string(&sb, nl)
		}
		for idx in missing_idx {
			re := &tpl_rules.entries[idx]
			_append_rule_entry_line(&sb, template_content, tpl_rules, re, nl)
			strings.write_string(&sb, nl)
		}
		if insert_pos == len(project_content) {
			eof_key_insert_ends_nl^ = true
		}
		if _, a_err := append(inserts, _Text_Insert{
			offset = insert_pos,
			order  = order_seq^,
			text   = strings.to_string(sb),
		}); a_err != .None {
			strings.builder_destroy(&sb)
			return false
		}
		order_seq^ += 1
		return true
	}

	return true
}

@(private = "file")
_Text_Insert :: struct {
	offset:           int,
	delete_end:       int, // when > offset, replaces project_content[offset:delete_end] with text
	order:            int,
	text:             string,
	is_section_block: bool, // when true, text holds [section] block(s) without outer blank-line padding
}

@(private = "file")
_Pending_Section :: struct {
	offset: int,
	rank:   int,
	seq:    int,
	text:   string, // raw block text starting with `[...]`, no leading/trailing blank lines
}

@(private = "file")
_Doc_Header :: struct {
	path:       string, // canonical dotted path, e.g. "lint", "lint.rules", "test.e2e", "overrides"
	rank:       int,
	hdr_start:  int,
	attach_pos: int, // comment-preserved line start before this header
	body_end:   int, // end of this section's direct body (after last direct entry's line)
	tbl:        ^toml.Table,
}

@(private = "file", require_results)
_find_entry_delete_span :: proc(
	src: string,
	tbl: ^toml.Table,
	entry: ^toml.Entry,
	bom_end: int,
) -> (
	del_start: int,
	del_end: int,
	ok: bool,
) {
	if tbl == nil || entry == nil || sp.is_none(entry.span) {
		return 0, 0, false
	}
	start := int(entry.span.start)
	end := int(entry.span.end)
	if start < bom_end || end < start || end > len(src) {
		return 0, 0, false
	}

	if tbl.kind == .Inline {
		if sp.is_none(tbl.span) {
			return 0, 0, false
		}
		tbl_start := int(tbl.span.start)
		tbl_end := int(tbl.span.end)
		if tbl_start < 0 || tbl_end <= tbl_start + 1 || tbl_end > len(src) {
			return 0, 0, false
		}
		entry_idx := -1
		for &e, idx in tbl.entries {
			if e.key == entry.key {
				entry_idx = idx
				break
			}
		}
		if entry_idx < 0 {
			return 0, 0, false
		}
		if len(tbl.entries) == 1 {
			close_pos, has_close := _find_inline_table_insert_offset(src, tbl)
			if !has_close {
				return tbl_start + 1, tbl_end - 1, true
			}
			return tbl_start + 1, close_pos, true
		}
		if entry_idx + 1 < len(tbl.entries) {
			p := end
			for p < tbl_end && (src[p] == ' ' || src[p] == '\t') {
				p += 1
			}
			if p < tbl_end && src[p] == ',' {
				p += 1
				for p < tbl_end && (src[p] == ' ' || src[p] == '\t') {
					p += 1
				}
			}
			return start, p, true
		}
		p := start
		for p > tbl_start + 1 && (src[p - 1] == ' ' || src[p - 1] == '\t') {
			p -= 1
		}
		if p > tbl_start + 1 && src[p - 1] == ',' {
			p -= 1
		}
		return p, end, true
	}

	// Standard or dotted assignment on its own line: remove entire line from line start through line ending
	// (handles dotted prefixes like `map.cache_dir = ...` where entry.span begins at leaf `cache_dir`).
	ls := start
	for ls > bom_end && src[ls - 1] != '\n' {
		ls -= 1
	}
	le := _line_full_end(src, end)
	return ls, le, true
}

@(private = "file")
_append_rule_entry_line :: proc(
	sb: ^strings.Builder,
	tpl_src: string,
	tpl_rules: ^toml.Table,
	re: ^toml.Entry,
	nl: string,
) {
	if tpl_rules.kind == .Standard && !sp.is_none(re.span) {
		start := int(re.span.start)
		end := int(re.span.end)
		if start >= 0 && end >= start && end <= len(tpl_src) {
			_write_normalized_newlines(sb, tpl_src[start:end], nl)
			return
		}
	}
	_write_toml_key(sb, re.key)
	strings.write_string(sb, " = ")
	_write_toml_value(sb, &re.value)
}

@(private = "file", require_results)
_extract_trailing_inline_comment :: proc "contextless" (src: string, val_end: int) -> string {
	if val_end < 0 || val_end >= len(src) {
		return ""
	}
	le := val_end
	for le < len(src) && src[le] != '\n' && src[le] != '\r' {
		le += 1
	}
	tail := src[val_end:le]
	for i in 0 ..< len(tail) {
		if tail[i] == '#' {
			return tail
		}
	}
	return ""
}

@(private = "file", require_results)
_build_missing_section_block :: proc(
	tpl_src: string,
	tpl_root: ^toml.Table,
	tpl_tbl: ^toml.Table,
	spec: ^Section_Spec,
	nl: string,
	include_optional_subtables: bool,
	allocator: mem.Allocator,
	override_cache_dir: ^toml.Value = nil,
	override_cache_dir_comment: string = "",
) -> (
	string,
	bool,
) {
	sb: strings.Builder
	if _, err := strings.builder_init_len_cap(&sb, 0, 128, allocator); err != .None {
		return "", false
	}

	wrote_main := false
	if override_cache_dir == nil && tpl_tbl != nil && tpl_tbl.kind == .Standard {
		if raw_blk, ok := _extract_template_section_block(tpl_src, tpl_root, tpl_tbl); ok {
			_write_normalized_newlines(&sb, raw_blk, nl)
			wrote_main = true
		}
	}

	if !wrote_main {
		// Synthesize canonical [section] using parsed template entries first (if tpl_tbl is non-standard
		// such as dotted or inline), falling back to schema.odin defaults for required keys.
		strings.write_byte(&sb, '[')
		strings.write_string(&sb, spec.name)
		strings.write_byte(&sb, ']')
		for &f in spec.fields {
			if f.kind == .Table {
				continue
			}
			if spec.name == "workspace" && f.name == "cache_dir" && override_cache_dir != nil {
				strings.write_string(&sb, nl)
				strings.write_string(&sb, "cache_dir = ")
				_write_toml_value(&sb, override_cache_dir)
				strings.write_string(&sb, override_cache_dir_comment)
				continue
			}
			if tpl_tbl != nil {
				if entry, found := toml.table_get(tpl_tbl, f.name); found {
					strings.write_string(&sb, nl)
					_write_toml_key(&sb, f.name)
					strings.write_string(&sb, " = ")
					_write_toml_value(&sb, &entry.value)
					continue
				}
			}
			if !f.required && spec.name != "map" && spec.name != "test" && spec.name != "skill" {
				continue
			}
			if def, ok := _schema_default_toml(spec.name, f.name); ok {
				strings.write_string(&sb, nl)
				strings.write_string(&sb, f.name)
				strings.write_string(&sb, " = ")
				strings.write_string(&sb, def)
			}
		}
	}

	// If inserting `[lint]` and template also defines `[lint.rules]`, include it right below `[lint]`
	// unless `wrote_main` already copied an inline or dotted `rules` definition verbatim inside `[lint]`.
	if spec.name == "lint" && include_optional_subtables && tpl_tbl != nil {
		if tpl_rules, has_rules := toml.table_get_table(tpl_tbl, "rules"); has_rules && len(tpl_rules.entries) > 0 {
			if !(wrote_main && (tpl_rules.kind == .Inline || tpl_rules.kind == .Implicit_Dotted)) {
				n := len(tpl_rules.entries)
				indices, err := make([]int, n, allocator)
				if err != .None {
					strings.builder_destroy(&sb)
					return "", false
				}
				defer delete(indices, allocator)
				for i in 0 ..< n {
					indices[i] = i
				}
				_sort_entry_indices(tpl_rules, indices)

				strings.write_string(&sb, nl)
				strings.write_string(&sb, nl)
				strings.write_string(&sb, "[lint.rules]")
				for idx in indices {
					re := &tpl_rules.entries[idx]
					strings.write_string(&sb, nl)
					_append_rule_entry_line(&sb, tpl_src, tpl_rules, re, nl)
				}
			}
		}
	}

	// If inserting a top-level section whose template also defines fixed-schema subtables
	// (e.g. [test.mutate], [test.fuzz], [test.e2e]), include them right below the section
	// unless `wrote_main` already copied an inline or dotted subtable verbatim inside `[section]`.
	if include_optional_subtables && tpl_tbl != nil {
		for &f in spec.fields {
			if f.kind != .Table || len(f.sub_fields) == 0 {
				continue
			}
			tpl_sub, has_sub := toml.table_get_table(tpl_tbl, f.name)
			if !has_sub || len(tpl_sub.entries) == 0 {
				continue
			}
			if wrote_main && (tpl_sub.kind == .Inline || tpl_sub.kind == .Implicit_Dotted) {
				continue
			}
			sub_blk, sub_ok := _build_missing_fixed_subtable_block(tpl_src, tpl_root, tpl_sub, &f, nl, allocator)
			if !sub_ok {
				strings.builder_destroy(&sb)
				return "", false
			}
			strings.write_string(&sb, nl)
			strings.write_string(&sb, nl)
			strings.write_string(&sb, sub_blk)
			delete(sub_blk, allocator)
		}
	}

	return strings.to_string(sb), true
}

// Find the exact byte offset at the end of an existing [section]'s own body (after its last direct
// entry's line including any inline comment, strictly before any sub-table or next [section] header).
@(private = "file", require_results)
_find_existing_section_insert_offset :: proc(
	src: string,
	root: ^toml.Table,
	tbl: ^toml.Table,
) -> int {
	hdr_start := int(tbl.header_span.start)
	next_hdr := _find_next_table_header_pos(root, hdr_start, len(src))

	last_end := int(tbl.header_span.end)
	for &e in tbl.entries {
		if e.value.kind == .Table && e.value.table != nil &&
		   (e.value.table.kind == .Standard || e.value.table.kind == .Implicit_Super) {
			continue
		}
		if !sp.is_none(e.span) {
			e_end := int(e.span.end)
			if e_end > last_end && e_end <= next_hdr {
				last_end = e_end
			}
		}
	}

	return _line_full_end(src, last_end)
}

// Find the exact byte offset immediately after the last dotted entry of an `.Implicit_Dotted` table
// (staying strictly before the next `[table]` header following the table's span start).
@(private = "file", require_results)
_find_dotted_table_insert_offset :: proc(
	src: string,
	root: ^toml.Table,
	tbl: ^toml.Table,
) -> int {
	anchor_start := int(tbl.span.start) if !sp.is_none(tbl.span) else 0
	next_hdr := _find_next_table_header_pos(root, anchor_start, len(src))

	last_end := anchor_start
	for &e in tbl.entries {
		if e.value.kind == .Table && e.value.table != nil &&
		   (e.value.table.kind == .Standard || e.value.table.kind == .Implicit_Super) {
			continue
		}
		if !sp.is_none(e.span) {
			e_end := int(e.span.end)
			if e_end > last_end && e_end <= next_hdr {
				last_end = e_end
			}
		}
	}
	return _line_full_end(src, last_end)
}

// Find the exact byte offset immediately before the closing `}` (skipping trailing inline spaces/tabs)
// of an `.Inline` TOML table `{ ... }`.
@(private = "file", require_results)
_find_inline_table_insert_offset :: proc(
	src: string,
	tbl: ^toml.Table,
) -> (
	offset: int,
	ok: bool,
) {
	if tbl == nil || sp.is_none(tbl.span) {
		return 0, false
	}
	end := int(tbl.span.end)
	start := int(tbl.span.start)
	if start < 0 || end <= start + 1 || end > len(src) || src[end - 1] != '}' {
		return 0, false
	}
	pos := end - 1
	for pos > start + 1 && (src[pos - 1] == ' ' || src[pos - 1] == '\t') {
		pos -= 1
	}
	return pos, true
}

// True iff `path` is a strict dotted descendant of `ancestor` (e.g. "test.e2e" under "test").
@(private = "file", require_results)
_is_section_descendant :: proc "contextless" (path: string, ancestor: string) -> bool {
	if len(ancestor) == 0 || len(path) <= len(ancestor) + 1 {
		return false
	}
	return path[:len(ancestor)] == ancestor && path[len(ancestor)] == '.'
}

// Return the immediate dotted parent of `path` (e.g. "test.e2e" for "test.e2e.chaos"), or "" for top-level.
@(private = "file", require_results)
_parent_section_path :: proc "contextless" (path: string) -> string {
	for i := len(path) - 1; i >= 0; i -= 1 {
		if path[i] == '.' {
			return path[:i]
		}
	}
	return ""
}

@(private = "file", require_results)
_match_dotted_path :: proc "contextless" (path: string, prefix: string, leaf: string) -> bool {
	if len(prefix) == 0 {
		return path == leaf
	}
	if len(path) != len(prefix) + 1 + len(leaf) {
		return false
	}
	return path[:len(prefix)] == prefix && path[len(prefix)] == '.' && path[len(prefix) + 1:] == leaf
}

@(private = "file", require_results)
_find_rank_in_fields :: proc "contextless" (
	path: string,
	parent_path: string,
	fields: []Field_Spec,
	cur_rank: ^int,
) -> (
	rank: int,
	found: bool,
) {
	for i in 0 ..< len(fields) {
		f := &fields[i]
		if f.kind != .Table {
			continue
		}
		my_rank := cur_rank^
		cur_rank^ += 1
		if len(f.sub_section) > 0 {
			if path == f.sub_section {
				return my_rank, true
			}
			if r, ok := _find_rank_in_fields(path, f.sub_section, f.sub_fields, cur_rank); ok {
				return r, true
			}
		} else {
			if _match_dotted_path(path, parent_path, f.name) {
				return my_rank, true
			}
		}
	}
	return 0, false
}

// Compute canonical schema rank for any section or subtable path directly from REGISTERED_SECTIONS:
// workspace < check < fmt < lint < lint.rules < lint.complexity < map < test < test.mutate <
// test.fuzz < test.e2e < test.e2e.chaos < skill < overrides < boundaries < unknown.
@(private = "file", require_results)
_canonical_section_rank :: proc "contextless" (path: string) -> int {
	cur_rank := 0
	for i in 0 ..< len(REGISTERED_SECTIONS) {
		spec := &REGISTERED_SECTIONS[i]
		sec_rank := cur_rank
		cur_rank += 1
		if path == spec.name {
			return sec_rank
		}
		if r, ok := _find_rank_in_fields(path, spec.name, spec.fields, &cur_rank); ok {
			return r
		}
	}
	if path == "overrides" || _is_section_descendant(path, "overrides") {
		return cur_rank
	}
	if path == "boundaries" || _is_section_descendant(path, "boundaries") {
		return cur_rank + 1
	}
	return cur_rank + 2
}

// Find the comment-preserving insertion offset immediately before a TOML header starting at `hdr_start`:
// walks backward over immediately attached `# ...` comment lines while strictly respecting `bom_end`,
// `min_attach` (previous section body or root-level entries), and line-1 `# mimir-template-sha256:`.
@(private = "file", require_results)
_find_header_attach_offset :: proc "contextless" (
	src: string,
	hdr_start: int,
	bom_end: int,
	min_attach: int,
) -> int {
	line_start := max(hdr_start, bom_end)
	for line_start > bom_end && src[line_start - 1] != '\n' {
		line_start -= 1
	}

	floor := clamp(min_attach, bom_end, line_start)
	attach := line_start
	for attach > floor {
		if src[attach - 1] != '\n' {
			break
		}
		prev_end := attach - 1 // points at '\n'
		if prev_end > floor && src[prev_end - 1] == '\r' {
			prev_end -= 1
		}
		prev_start := prev_end
		for prev_start > floor && src[prev_start - 1] != '\n' {
			prev_start -= 1
		}
		// Never steal a line-1 managed SHA-256 header into a section's comment block.
		if prev_start == bom_end {
			line := src[prev_start:prev_end]
			if len(line) >= len(MANAGED_TEMPLATE_HASH_PREFIX) && line[:len(MANAGED_TEMPLATE_HASH_PREFIX)] == MANAGED_TEMPLATE_HASH_PREFIX {
				break
			}
		}
		p := prev_start
		for p < prev_end && (src[p] == ' ' || src[p] == '\t') {
			p += 1
		}
		if p < prev_end && src[p] == '#' {
			attach = prev_start
			continue
		}
		break
	}
	return attach
}

@(private = "file", require_results)
_collect_doc_headers_walk :: proc(
	a: ^arena.Arena,
	tbl: ^toml.Table,
	parent_path: string,
	out: ^[dynamic]_Doc_Header,
) -> bool {
	if tbl == nil {
		return true
	}
	for &e in tbl.entries {
		if e.value.kind == .Table && e.value.table != nil {
			sub := e.value.table
			if sub.kind == .Inline {
				continue
			}
			cur_path := e.key
			if len(parent_path) > 0 {
				p, err := arena.alloc_concat(a, parent_path, ".", e.key)
				if err != nil {
					return false
				}
				cur_path = p
			}
			if !sp.is_none(sub.header_span) {
				if _, a_err := append(out, _Doc_Header{
					path      = cur_path,
					rank      = _canonical_section_rank(cur_path),
					hdr_start = int(sub.header_span.start),
					tbl       = sub,
				}); a_err != .None {
					return false
				}
			}
			if !_collect_doc_headers_walk(a, sub, cur_path, out) {
				return false
			}
		} else if e.value.kind == .Array {
			cur_path := ""
			for &el in e.value.array {
				if el.kind != .Table || el.table == nil {
					continue
				}
				if len(cur_path) == 0 {
					cur_path = e.key
					if len(parent_path) > 0 {
						p, err := arena.alloc_concat(a, parent_path, ".", e.key)
						if err != nil {
							return false
						}
						cur_path = p
					}
				}
				if !sp.is_none(el.table.header_span) {
					if _, a_err := append(out, _Doc_Header{
						path      = cur_path,
						rank      = _canonical_section_rank(cur_path),
						hdr_start = int(el.table.header_span.start),
						tbl       = el.table,
					}); a_err != .None {
						return false
					}
				}
				if !_collect_doc_headers_walk(a, el.table, cur_path, out) {
					return false
				}
			}
		}
	}
	return true
}

// Collect every explicit TOML table/array-of-tables header in `root` sorted in document order,
// precomputing each header's comment-preserving `attach_pos` and direct `body_end`.
@(private = "file", require_results)
_collect_doc_headers :: proc(
	a: ^arena.Arena,
	src: string,
	root: ^toml.Table,
	bom_end: int,
	allocator: mem.Allocator,
) -> (
	headers: [dynamic]_Doc_Header,
	ok: bool,
) {
	h_err: mem.Allocator_Error
	headers, h_err = make([dynamic]_Doc_Header, 0, 16, allocator)
	if h_err != .None {
		return nil, false
	}
	if !_collect_doc_headers_walk(a, root, "", &headers) {
		delete(headers)
		return nil, false
	}

	// Insertion sort ascending by document header byte offset.
	for i := 1; i < len(headers); i += 1 {
		cur := headers[i]
		j := i - 1
		for j >= 0 && headers[j].hdr_start > cur.hdr_start {
			headers[j + 1] = headers[j]
			j -= 1
		}
		headers[j + 1] = cur
	}

	if len(headers) == 0 {
		return headers, true
	}

	// Never let the first header's comment-preserving attach_pos cross above root-scope key-value entries.
	first_hdr := headers[0].hdr_start
	max_root_end := bom_end
	for &e in root.entries {
		if e.value.kind == .Table && e.value.table != nil &&
		   (e.value.table.kind == .Standard || e.value.table.kind == .Implicit_Super) {
			continue
		}
		if e.value.kind == .Array {
			is_aot := false
			for &el in e.value.array {
				if el.kind == .Table && el.table != nil && !sp.is_none(el.table.header_span) {
					is_aot = true
					break
				}
			}
			if is_aot {
				continue
			}
		}
		if !sp.is_none(e.span) {
			e_end := int(e.span.end)
			if e_end <= first_hdr && e_end > max_root_end {
				max_root_end = e_end
			}
		}
	}
	root_entries_end := _line_full_end(src, max_root_end) if max_root_end > bom_end else bom_end

	for i in 0 ..< len(headers) {
		headers[i].body_end = _find_existing_section_insert_offset(src, root, headers[i].tbl)
		min_attach := root_entries_end if i == 0 else headers[i - 1].body_end
		headers[i].attach_pos = _find_header_attach_offset(src, headers[i].hdr_start, bom_end, min_attach)
	}
	return headers, true
}

@(private = "file", require_results)
_after_header_offset :: proc "contextless" (src: string, headers: []_Doc_Header, idx: int) -> int {
	if idx + 1 < len(headers) {
		return headers[idx + 1].attach_pos
	}
	return len(src)
}

// Compute the logical, comment-preserving byte offset for inserting a missing `[section]` or
// `[parent.subtable]` without ever reordering existing user sections or detaching leading comments.
@(private = "file", require_results)
_find_logical_section_insert_offset :: proc "contextless" (
	src: string,
	headers: []_Doc_Header,
	section_path: string,
	rank: int,
) -> int {
	// 1. Synthesized implicit-super header (e.g. `[lint]` when `[lint.rules]` exists, or `[test]`
	//    when `[test.e2e]` exists): insert directly before its first existing descendant header.
	for h in headers {
		if _is_section_descendant(h.path, section_path) {
			return h.attach_pos
		}
	}

	// 2. Nested subtable (e.g. `[test.e2e.chaos]`, `[test.fuzz]`, `[lint.complexity]`, `[lint.rules]`):
	//    walk up the ancestor chain to stay logically grouped with the parent (and ordered relative to
	//    contiguous existing sibling subtables), backing up over the next section's attached comments.
	anc := _parent_section_path(section_path)
	for len(anc) > 0 {
		// 2a. Explicit parent header exists in the document.
		parent_idx := -1
		for h, idx in headers {
			if h.path == anc {
				parent_idx = idx
				break
			}
		}
		if parent_idx >= 0 {
			anchor := parent_idx
			for k := parent_idx + 1; k < len(headers); k += 1 {
				if !_is_section_descendant(headers[k].path, anc) {
					break
				}
				if headers[k].rank > rank {
					break
				}
				anchor = k
			}
			return _after_header_offset(src, headers, anchor)
		}

		// 2b. Parent is implicit-super (no explicit header, e.g. only `[test.e2e]` exists):
		//     position relative to its contiguous existing descendant headers in canonical rank order.
		first_desc := -1
		for h, idx in headers {
			if _is_section_descendant(h.path, anc) {
				first_desc = idx
				break
			}
		}
		if first_desc >= 0 {
			last_earlier := -1
			for k := first_desc; k < len(headers) && _is_section_descendant(headers[k].path, anc); k += 1 {
				if headers[k].rank > rank {
					if last_earlier >= 0 {
						return _after_header_offset(src, headers, last_earlier)
					}
					return headers[k].attach_pos
				}
				last_earlier = k
			}
			if last_earlier >= 0 {
				return _after_header_offset(src, headers, last_earlier)
			}
		}

		anc = _parent_section_path(anc)
	}

	// 3. Top-level missing section (or subtable with no explicit ancestor headers, e.g. dotted root):
	//    insert before the first existing header with strictly greater canonical rank (including
	//    `[[overrides]]` / `[[boundaries]]`), preserving its attached comments, or at EOF.
	for h in headers {
		if h.rank > rank {
			return h.attach_pos
		}
	}
	return len(src)
}

@(private = "file", require_results)
_append_pending_section :: proc(
	src: string,
	headers: []_Doc_Header,
	pending: ^[dynamic]_Pending_Section,
	section_path: string,
	block_text: string,
) -> bool {
	rank := _canonical_section_rank(section_path)
	offset := _find_logical_section_insert_offset(src, headers, section_path, rank)
	if _, err := append(pending, _Pending_Section{
		offset = offset,
		rank   = rank,
		seq    = len(pending^),
		text   = block_text,
	}); err != .None {
		return false
	}
	return true
}

// =============================================================================
// Internal Unified Diff Implementation
// =============================================================================

@(private = "file", require_results)
_diff_write_str :: #force_inline proc(w: io.Writer, s: string) -> io.Error {
	if len(s) == 0 {
		return .None
	}
	_, err := io.write_string(w, s)
	return err
}

@(private = "file", require_results)
_split_diff_lines :: proc(
	text: string,
	allocator: mem.Allocator,
) -> (
	lines: []string,
	ends_with_nl: bool,
	ok: bool,
) {
	if len(text) == 0 {
		return nil, true, true
	}

	ends_with_nl = text[len(text) - 1] == '\n'
	count := 0
	for i in 0 ..< len(text) {
		if text[i] == '\n' {
			count += 1
		}
	}
	if !ends_with_nl {
		count += 1
	}

	out, err := make([]string, count, allocator)
	if err != .None {
		return nil, false, false
	}

	idx := 0
	start := 0
	for i in 0 ..< len(text) {
		if text[i] == '\n' {
			end := i
			if end > start && text[end - 1] == '\r' {
				end -= 1
			}
			out[idx] = text[start:end]
			idx += 1
			start = i + 1
		}
	}
	if start < len(text) {
		end := len(text)
		if end > start && text[end - 1] == '\r' {
			end -= 1
		}
		out[idx] = text[start:end]
	}
	return out, ends_with_nl, true
}

@(private = "file", require_results)
_diff_line_eq :: #force_inline proc "contextless" (
	old_lines: []string,
	oi: int,
	old_ends_nl: bool,
	new_lines: []string,
	ni: int,
	new_ends_nl: bool,
) -> bool {
	if old_lines[oi] != new_lines[ni] {
		return false
	}
	old_has_nl := old_ends_nl || oi + 1 < len(old_lines)
	new_has_nl := new_ends_nl || ni + 1 < len(new_lines)
	return old_has_nl == new_has_nl
}

@(private = "file", require_results)
_diff_middle_lcs :: proc(
	ops: ^[dynamic]_Diff_Op,
	old_mid: []string,
	old_ends_nl: bool,
	new_mid: []string,
	new_ends_nl: bool,
	old_base: int,
	new_base: int,
	allocator: mem.Allocator,
) -> bool {
	m := len(old_mid)
	n := len(new_mid)
	if m == 0 {
		for j in 0 ..< n {
			if _, err := append(ops, _Diff_Op{kind = .Insert, new_idx = new_base + j}); err != .None {
				return false
			}
		}
		return true
	}
	if n == 0 {
		for i in 0 ..< m {
			if _, err := append(ops, _Diff_Op{kind = .Delete, old_idx = old_base + i}); err != .None {
				return false
			}
		}
		return true
	}

	if i64(m + 1) * i64(n + 1) > _DIFF_MAX_DP_CELLS {
		for i in 0 ..< m {
			if _, err := append(ops, _Diff_Op{kind = .Delete, old_idx = old_base + i}); err != .None {
				return false
			}
		}
		for j in 0 ..< n {
			if _, err := append(ops, _Diff_Op{kind = .Insert, new_idx = new_base + j}); err != .None {
				return false
			}
		}
		return true
	}

	stride := n + 1
	dp, dp_err := make([]u32, (m + 1) * stride, allocator)
	if dp_err != .None {
		return false
	}
	defer delete(dp, allocator)

	for i := m - 1; i >= 0; i -= 1 {
		for j := n - 1; j >= 0; j -= 1 {
			if _diff_line_eq(old_mid, i, old_ends_nl, new_mid, j, new_ends_nl) {
				dp[i * stride + j] = dp[(i + 1) * stride + (j + 1)] + 1
			} else {
				down := dp[(i + 1) * stride + j]
				right := dp[i * stride + (j + 1)]
				dp[i * stride + j] = down if down >= right else right
			}
		}
	}

	i := 0
	j := 0
	for i < m || j < n {
		if i < m && j < n && _diff_line_eq(old_mid, i, old_ends_nl, new_mid, j, new_ends_nl) {
			if _, err := append(ops, _Diff_Op{kind = .Equal, old_idx = old_base + i, new_idx = new_base + j}); err != .None {
				return false
			}
			i += 1
			j += 1
		} else if i < m && (j == n || dp[(i + 1) * stride + j] >= dp[i * stride + (j + 1)]) {
			if _, err := append(ops, _Diff_Op{kind = .Delete, old_idx = old_base + i}); err != .None {
				return false
			}
			i += 1
		} else {
			if _, err := append(ops, _Diff_Op{kind = .Insert, new_idx = new_base + j}); err != .None {
				return false
			}
			j += 1
		}
	}
	return true
}

@(private = "file", require_results)
_write_diff_hunk :: proc(
	w: io.Writer,
	hunk: []_Diff_Op,
	old_lines: []string,
	new_lines: []string,
	old_ends_nl: bool,
	new_ends_nl: bool,
) -> io.Error {
	old_count := 0
	new_count := 0
	old_start := -1
	new_start := -1

	for op in hunk {
		switch op.kind {
		case .Equal:
			if old_start < 0 {
				old_start = op.old_idx + 1
			}
			if new_start < 0 {
				new_start = op.new_idx + 1
			}
			old_count += 1
			new_count += 1
		case .Delete:
			if old_start < 0 {
				old_start = op.old_idx + 1
			}
			old_count += 1
		case .Insert:
			if new_start < 0 {
				new_start = op.new_idx + 1
			}
			new_count += 1
		}
	}

	if old_start < 0 {
		old_start = 0
	}
	if new_start < 0 {
		new_start = 0
	}

	buf: [32]u8 = ---
	_diff_write_str(w, "@@ -") or_return
	_diff_write_str(w, strconv.write_int(buf[:], i64(old_start), 10)) or_return
	_diff_write_str(w, ",") or_return
	_diff_write_str(w, strconv.write_int(buf[:], i64(old_count), 10)) or_return
	_diff_write_str(w, " +") or_return
	_diff_write_str(w, strconv.write_int(buf[:], i64(new_start), 10)) or_return
	_diff_write_str(w, ",") or_return
	_diff_write_str(w, strconv.write_int(buf[:], i64(new_count), 10)) or_return
	_diff_write_str(w, " @@\n") or_return

	for op in hunk {
		switch op.kind {
		case .Equal:
			io.write_byte(w, ' ') or_return
			_diff_write_str(w, old_lines[op.old_idx]) or_return
			io.write_byte(w, '\n') or_return
			if !old_ends_nl && op.old_idx == len(old_lines) - 1 {
				_diff_write_str(w, "\\ No newline at end of file\n") or_return
			}
		case .Delete:
			io.write_byte(w, '-') or_return
			_diff_write_str(w, old_lines[op.old_idx]) or_return
			io.write_byte(w, '\n') or_return
			if !old_ends_nl && op.old_idx == len(old_lines) - 1 {
				_diff_write_str(w, "\\ No newline at end of file\n") or_return
			}
		case .Insert:
			io.write_byte(w, '+') or_return
			_diff_write_str(w, new_lines[op.new_idx]) or_return
			io.write_byte(w, '\n') or_return
			if !new_ends_nl && op.new_idx == len(new_lines) - 1 {
				_diff_write_str(w, "\\ No newline at end of file\n") or_return
			}
		}
	}
	return .None
}
