#+vet explicit-allocators
package mimir_config

import "core:mem"
import "core:strconv"
import "core:strings"
import "mimir:arena"
import sp "mimir:span"
import toml "../toml"

// Classification category for a single structural config diff entry.
Config_Diff_Category :: enum u8 {
	Missing_Required      = 0,
	Missing_Optional      = 1,
	Unknown_Or_Deprecated = 2,
	Customized            = 3,
}

// Return canonical snake_case name for Config_Diff_Category.
@(require_results)
config_diff_category_name :: proc "contextless" (cat: Config_Diff_Category) -> string {
	switch cat {
	case .Missing_Required:
		return "missing_required"
	case .Missing_Optional:
		return "missing_optional"
	case .Unknown_Or_Deprecated:
		return "unknown_or_deprecated"
	case .Customized:
		return "customized"
	}
	return "unknown"
}

// Single deterministic structural diff entry comparing project mimir.toml against canonical template & schema.
Config_Diff_Item :: struct {
	category:    Config_Diff_Category,
	section:     string, // e.g. "workspace", "fmt", "lint.rules", "overrides", or unknown section name
	key:         string, // empty when representing a whole section (is_section == true)
	current_val: string, // canonical TOML representation of project value (empty when missing)
	default_val: string, // canonical TOML representation of template/schema default (empty when unknown)
	is_section:  bool,   // true when item represents an entire [section] block
}

// Optional hooks for structural config diff computation.
Config_Diff_Options :: struct {
	// Optional validator for [lint.rules] and [overrides.lint.rules] rule names/patterns.
	// When nil, all non-empty rule names are treated as valid (matching packages/config/validate.odin).
	is_known_lint_rule: proc "contextless" (pattern: string) -> bool,
}

// Result of semantically diffing a project mimir.toml against the canonical template and schema.
// All item strings and slices live in diff.arena; caller must destroy via config_diff_destroy.
Config_Diff :: struct {
	template_status:        Managed_Template_Status,
	items:                  []Config_Diff_Item,
	missing_required_count: int,
	missing_optional_count: int,
	unknown_count:          int,
	customized_count:       int,
	has_schema_errors:      bool, // true when structural type errors exist (e.g. non-table section, non-array overrides)
	project_parse_error:    bool,
	template_parse_error:   bool,
	oom_hit:                bool,
	arena:                  arena.Arena,
	allocator:              mem.Allocator,
}

// Release all memory owned by diff and zero diff.
config_diff_destroy :: proc(diff: ^Config_Diff) {
	if diff == nil {
		return
	}
	arena.destroy(&diff.arena)
	diff^ = {}
}

// Return true iff diff contains any actionable difference or structural schema error.
@(require_results)
config_diff_has_actionable :: proc "contextless" (diff: ^Config_Diff) -> bool {
	if diff == nil {
		return false
	}
	return diff.missing_required_count > 0 || diff.missing_optional_count > 0 || diff.unknown_count > 0 || diff.has_schema_errors
}

// Parse both project_content and template_content with Mimir's TOML parser and classify every
// section and key deterministically against schema.odin into 4 categories:
//   - Missing_Required
//   - Missing_Optional
//   - Unknown_Or_Deprecated
//   - Customized
// Caller must destroy the returned Config_Diff via config_diff_destroy.
@(require_results)
compute_config_diff :: proc(
	project_content: string,
	template_content: string,
	opts: Config_Diff_Options = {},
	allocator: mem.Allocator = context.allocator,
) -> Config_Diff {
	diff: Config_Diff
	diff.allocator = allocator
	diff.template_status = inspect_managed_template(project_content, template_content)

	arena_opts := arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 256 * mem.Kilobyte,
		commit_size  = 64 * mem.Kilobyte,
	}
	if arena.init(&diff.arena, arena_opts) != nil {
		diff.oom_hit = true
		return diff
	}

	// Parse both documents into temporary scratch arenas so diff.arena holds only final output strings.
	parse_arena: arena.Arena
	if arena.init(&parse_arena, arena_opts) != nil {
		diff.oom_hit = true
		return diff
	}
	defer arena.destroy(&parse_arena)

	proj_res := toml.parse_string(&parse_arena, project_content)
	if proj_res.oom_hit {
		diff.oom_hit = true
		return diff
	}
	if proj_res.has_errors || proj_res.doc == nil || proj_res.doc.root == nil {
		diff.project_parse_error = true
		return diff
	}

	tpl_res := toml.parse_string(&parse_arena, template_content)
	if tpl_res.oom_hit {
		diff.oom_hit = true
		return diff
	}
	if tpl_res.has_errors || tpl_res.doc == nil || tpl_res.doc.root == nil {
		diff.template_parse_error = true
		return diff
	}

	proj_root := proj_res.doc.root
	tpl_root := tpl_res.doc.root

	items, items_err := make([dynamic]Config_Diff_Item, 0, 32, allocator)
	if items_err != .None {
		diff.oom_hit = true
		return diff
	}
	defer delete(items)

	// 1. Registered schema sections in canonical schema.odin order.
	for i in 0 ..< len(REGISTERED_SECTIONS) {
		spec := &REGISTERED_SECTIONS[i]
		proj_tbl, has_proj := toml.table_get_table(proj_root, spec.name)
		tpl_tbl, has_tpl := toml.table_get_table(tpl_root, spec.name)

		// If key exists in project root but is NOT a table (type mismatch), skip section-missing logic
		// and let strict validator report X9108; still check if absent.
		_, has_proj_any := toml.table_get(proj_root, spec.name)

		if !has_proj_any {
			if spec.required {
				def_block := _get_template_or_schema_section_block(&diff.arena, template_content, tpl_root, tpl_tbl, spec, allocator)
				_push_diff_item(&diff, &items, Config_Diff_Item{
					category    = .Missing_Required,
					section     = spec.name,
					key         = "",
					default_val = def_block,
					is_section  = true,
				})
			} else if has_tpl {
				def_block := _get_template_or_schema_section_block(&diff.arena, template_content, tpl_root, tpl_tbl, spec, allocator)
				_push_diff_item(&diff, &items, Config_Diff_Item{
					category    = .Missing_Optional,
					section     = spec.name,
					key         = "",
					default_val = def_block,
					is_section  = true,
				})
			}
			continue
		}

		if !has_proj {
			// Known section key exists in project root but is NOT a TOML table (e.g. `fmt = "bad"`).
			diff.has_schema_errors = true
			continue
		}

		// Section exists in project: inspect schema fields in exact schema.odin order.
		for &field in spec.fields {
			if field.kind == .Table && spec.name == "lint" && field.name == "rules" {
				_diff_lint_rules_table(
					&diff,
					&items,
					"lint.rules",
					proj_tbl,
					tpl_tbl,
					opts,
					allocator,
				)
				continue
			}
			if field.kind == .Table && len(field.sub_fields) > 0 {
				_diff_fixed_subtable(
					&diff,
					&items,
					field.sub_section,
					field.name,
					field.sub_fields,
					proj_tbl,
					tpl_tbl,
					template_content,
					tpl_root,
					allocator,
				)
				continue
			}

			proj_entry, in_proj := toml.table_get(proj_tbl, field.name)
			tpl_entry, in_tpl := toml.table_get(tpl_tbl, field.name)

			if !in_proj {
				if field.required {
					def_str := _get_key_default_value(&diff.arena, tpl_entry, in_tpl, spec.name, field.name, allocator)
					_push_diff_item(&diff, &items, Config_Diff_Item{
						category    = .Missing_Required,
						section     = spec.name,
						key         = field.name,
						default_val = def_str,
					})
				} else if in_tpl {
					def_str := _get_key_default_value(&diff.arena, tpl_entry, true, spec.name, field.name, allocator)
					_push_diff_item(&diff, &items, Config_Diff_Item{
						category    = .Missing_Optional,
						section     = spec.name,
						key         = field.name,
						default_val = def_str,
					})
				}
				continue
			}

			// Key exists in project.
			if in_tpl {
				if !_toml_values_equal(&proj_entry.value, &tpl_entry.value) {
					cur_str := _format_toml_value_arena(&diff.arena, &proj_entry.value, allocator)
					def_str := _format_toml_value_arena(&diff.arena, &tpl_entry.value, allocator)
					_push_diff_item(&diff, &items, Config_Diff_Item{
						category    = .Customized,
						section     = spec.name,
						key         = field.name,
						current_val = cur_str,
						default_val = def_str,
					})
				}
			} else {
				// Valid schema key present in project but absent from template (e.g. check.lib_dir or [map] keys).
				// Keep default_val empty so callers do not print a misleading "(template: ...)" suffix.
				cur_str := _format_toml_value_arena(&diff.arena, &proj_entry.value, allocator)
				_push_diff_item(&diff, &items, Config_Diff_Item{
					category    = .Customized,
					section     = spec.name,
					key         = field.name,
					current_val = cur_str,
				})
			}
		}

		// Unknown / deprecated keys inside this known section (sorted lexicographically).
		_collect_unknown_table_keys(&diff, &items, spec.name, proj_tbl, spec.fields, allocator)
	}

	// 2. [[overrides]] entries (always informational Customized; also check unknown override keys/rules).
	if ov_entry, has_ov := toml.table_get(proj_root, "overrides"); has_ov {
		if ov_entry.value.kind != .Array {
			diff.has_schema_errors = true
		} else {
			_diff_overrides(&diff, &items, ov_entry.value.array, opts, allocator)
		}
	}

	// 2b. [[boundaries]] entries (always informational Customized; also check unknown boundary keys).
	if bd_entry, has_bd := toml.table_get(proj_root, "boundaries"); has_bd {
		if bd_entry.value.kind != .Array {
			diff.has_schema_errors = true
		} else {
			_diff_boundaries(&diff, &items, bd_entry.value.array, allocator)
		}
	}

	// 3. Unknown / deprecated top-level sections & keys (sorted lexicographically).
	_collect_unknown_root_entries(&diff, &items, proj_root, allocator)

	// Copy finalized items slice into diff.arena.
	if len(items) > 0 {
		out_slice, sl_err := arena.alloc_slice(&diff.arena, Config_Diff_Item, len(items))
		if sl_err != nil {
			diff.oom_hit = true
			return diff
		}
		copy(out_slice, items[:])
		diff.items = out_slice
	}

	return diff
}

// =============================================================================
// Internal Diff Helpers
// =============================================================================

@(private = "file")
_push_diff_item :: proc(
	diff: ^Config_Diff,
	items: ^[dynamic]Config_Diff_Item,
	item: Config_Diff_Item,
) {
	if _, err := append(items, item); err != .None {
		return
	}
	switch item.category {
	case .Missing_Required:
		diff.missing_required_count += 1
	case .Missing_Optional:
		diff.missing_optional_count += 1
	case .Unknown_Or_Deprecated:
		diff.unknown_count += 1
	case .Customized:
		diff.customized_count += 1
	}
}

@(private = "file", require_results)
_field_exists_in_spec :: proc "contextless" (fields: []Field_Spec, name: string) -> bool {
	for &f in fields {
		if f.name == name {
			return true
		}
	}
	return false
}

@(private = "file")
_collect_unknown_table_keys :: proc(
	diff: ^Config_Diff,
	items: ^[dynamic]Config_Diff_Item,
	section_name: string,
	tbl: ^toml.Table,
	known_fields: []Field_Spec,
	allocator: mem.Allocator,
) {
	if tbl == nil || len(tbl.entries) == 0 {
		return
	}

	unknown_indices, err := make([dynamic]int, 0, 4, allocator)
	if err != .None {
		return
	}
	defer delete(unknown_indices)

	for &entry, idx in tbl.entries {
		if !_field_exists_in_spec(known_fields, entry.key) {
			_, _ = append(&unknown_indices, idx)
		}
	}
	if len(unknown_indices) == 0 {
		return
	}

	_sort_entry_indices(tbl, unknown_indices[:])

	for idx in unknown_indices {
		entry := &tbl.entries[idx]
		owned_key := _clone_str_arena(&diff.arena, entry.key)
		cur_str := _format_toml_value_arena(&diff.arena, &entry.value, allocator)
		_push_diff_item(diff, items, Config_Diff_Item{
			category    = .Unknown_Or_Deprecated,
			section     = section_name,
			key         = owned_key,
			current_val = cur_str,
		})
	}
}

@(private = "file")
_collect_unknown_root_entries :: proc(
	diff: ^Config_Diff,
	items: ^[dynamic]Config_Diff_Item,
	root: ^toml.Table,
	allocator: mem.Allocator,
) {
	if root == nil || len(root.entries) == 0 {
		return
	}

	unknown_indices, err := make([dynamic]int, 0, 4, allocator)
	if err != .None {
		return
	}
	defer delete(unknown_indices)

	for &entry, idx in root.entries {
		if entry.key == "overrides" || entry.key == "boundaries" {
			continue
		}
		if _, found := find_section_spec(entry.key); found {
			continue
		}
		_, _ = append(&unknown_indices, idx)
	}
	if len(unknown_indices) == 0 {
		return
	}

	_sort_entry_indices(root, unknown_indices[:])

	for idx in unknown_indices {
		entry := &root.entries[idx]
		owned_name := _clone_str_arena(&diff.arena, entry.key)
		is_sec := entry.value.kind == .Table
		cur_str := ""
		if !is_sec {
			cur_str = _format_toml_value_arena(&diff.arena, &entry.value, allocator)
		}
		_push_diff_item(diff, items, Config_Diff_Item{
			category    = .Unknown_Or_Deprecated,
			section     = owned_name if is_sec else "",
			key         = "" if is_sec else owned_name,
			current_val = cur_str,
			is_section  = is_sec,
		})
	}
}

@(private = "file", require_results)
_field_allowed_in_override :: proc "contextless" (fields: []Field_Spec, name: string) -> bool {
	for &f in fields {
		if f.name == name {
			return f.allow_in_override
		}
	}
	return false
}

@(private = "file")
_diff_fixed_subtable :: proc(
	diff: ^Config_Diff,
	items: ^[dynamic]Config_Diff_Item,
	sub_section: string,
	sub_key: string,
	sub_fields: []Field_Spec,
	proj_parent: ^toml.Table,
	tpl_parent: ^toml.Table,
	template_content: string,
	tpl_root: ^toml.Table,
	allocator: mem.Allocator,
) {
	_, has_proj_any := toml.table_get(proj_parent, sub_key)
	proj_sub, has_proj := toml.table_get_table(proj_parent, sub_key)
	tpl_sub: ^toml.Table
	has_tpl := false
	if tpl_parent != nil {
		tpl_sub, has_tpl = toml.table_get_table(tpl_parent, sub_key)
	}

	if !has_proj_any {
		if has_tpl && len(tpl_sub.entries) > 0 {
			def_block := _get_template_or_schema_subtable_block(
				&diff.arena,
				template_content,
				tpl_root,
				tpl_sub,
				sub_section,
				sub_fields,
				allocator,
			)
			_push_diff_item(diff, items, Config_Diff_Item{
				category    = .Missing_Optional,
				section     = sub_section,
				key         = "",
				default_val = def_block,
				is_section  = true,
			})
		}
		return
	}

	if !has_proj {
		diff.has_schema_errors = true
		return
	}

	for &sf in sub_fields {
		if sf.kind == .Table && len(sf.sub_fields) > 0 {
			_diff_fixed_subtable(
				diff,
				items,
				sf.sub_section,
				sf.name,
				sf.sub_fields,
				proj_sub,
				tpl_sub,
				template_content,
				tpl_root,
				allocator,
			)
			continue
		}

		proj_entry, in_proj := toml.table_get(proj_sub, sf.name)
		tpl_entry: ^toml.Entry
		in_tpl := false
		if tpl_sub != nil {
			tpl_entry, in_tpl = toml.table_get(tpl_sub, sf.name)
		}

		if !in_proj {
			if sf.required {
				def_str := _get_key_default_value(&diff.arena, tpl_entry, in_tpl, sub_section, sf.name, allocator)
				_push_diff_item(diff, items, Config_Diff_Item{
					category    = .Missing_Required,
					section     = sub_section,
					key         = sf.name,
					default_val = def_str,
				})
			} else if in_tpl {
				def_str := _get_key_default_value(&diff.arena, tpl_entry, true, sub_section, sf.name, allocator)
				_push_diff_item(diff, items, Config_Diff_Item{
					category    = .Missing_Optional,
					section     = sub_section,
					key         = sf.name,
					default_val = def_str,
				})
			}
			continue
		}

		if in_tpl {
			if !_toml_values_equal(&proj_entry.value, &tpl_entry.value) {
				cur_str := _format_toml_value_arena(&diff.arena, &proj_entry.value, allocator)
				def_str := _format_toml_value_arena(&diff.arena, &tpl_entry.value, allocator)
				_push_diff_item(diff, items, Config_Diff_Item{
					category    = .Customized,
					section     = sub_section,
					key         = sf.name,
					current_val = cur_str,
					default_val = def_str,
				})
			}
		} else {
			cur_str := _format_toml_value_arena(&diff.arena, &proj_entry.value, allocator)
			_push_diff_item(diff, items, Config_Diff_Item{
				category    = .Customized,
				section     = sub_section,
				key         = sf.name,
				current_val = cur_str,
			})
		}
	}

	_collect_unknown_table_keys(diff, items, sub_section, proj_sub, sub_fields, allocator)
}

@(private = "file")
_diff_lint_rules_table :: proc(
	diff: ^Config_Diff,
	items: ^[dynamic]Config_Diff_Item,
	section_label: string,
	proj_parent: ^toml.Table,
	tpl_parent: ^toml.Table,
	opts: Config_Diff_Options,
	allocator: mem.Allocator,
) {
	if rules_entry, has_rules_any := toml.table_get(proj_parent, "rules"); has_rules_any {
		if rules_entry.value.kind != .Table || rules_entry.value.table == nil {
			diff.has_schema_errors = true
		}
	}
	proj_rules, has_proj := toml.table_get_table(proj_parent, "rules")
	tpl_rules, has_tpl := toml.table_get_table(tpl_parent, "rules")

	if has_proj && len(proj_rules.entries) > 0 {
		indices, err := make([dynamic]int, len(proj_rules.entries), allocator)
		if err == .None {
			defer delete(indices)
			for i in 0 ..< len(proj_rules.entries) {
				indices[i] = i
			}
			_sort_entry_indices(proj_rules, indices[:])

			for idx in indices {
				re := &proj_rules.entries[idx]
				owned_key := _clone_str_arena(&diff.arena, re.key)
				cur_str := _format_toml_value_arena(&diff.arena, &re.value, allocator)

				if opts.is_known_lint_rule != nil && !opts.is_known_lint_rule(re.key) {
					_push_diff_item(diff, items, Config_Diff_Item{
						category    = .Unknown_Or_Deprecated,
						section     = section_label,
						key         = owned_key,
						current_val = cur_str,
					})
					continue
				}

				if has_tpl {
					if tpl_re, in_tpl := toml.table_get(tpl_rules, re.key); in_tpl {
						if !_toml_values_equal(&re.value, &tpl_re.value) {
							def_str := _format_toml_value_arena(&diff.arena, &tpl_re.value, allocator)
							_push_diff_item(diff, items, Config_Diff_Item{
								category    = .Customized,
								section     = section_label,
								key         = owned_key,
								current_val = cur_str,
								default_val = def_str,
							})
						}
						continue
					}
				}

				_push_diff_item(diff, items, Config_Diff_Item{
					category    = .Customized,
					section     = section_label,
					key         = owned_key,
					current_val = cur_str,
				})
			}
		}
	}

	// Optional rules present in template [lint.rules] but absent in project [lint.rules].
	if has_tpl && len(tpl_rules.entries) > 0 {
		indices, err := make([dynamic]int, 0, len(tpl_rules.entries), allocator)
		if err == .None {
			defer delete(indices)
			for &re, i in tpl_rules.entries {
				if !has_proj || !toml.table_has_key(proj_rules, re.key) {
					_, _ = append(&indices, i)
				}
			}
			if len(indices) > 0 {
				_sort_entry_indices(tpl_rules, indices[:])
				for idx in indices {
					re := &tpl_rules.entries[idx]
					owned_key := _clone_str_arena(&diff.arena, re.key)
					def_str := _format_toml_value_arena(&diff.arena, &re.value, allocator)
					_push_diff_item(diff, items, Config_Diff_Item{
						category    = .Missing_Optional,
						section     = section_label,
						key         = owned_key,
						default_val = def_str,
					})
				}
			}
		}
	}
}

@(private = "file")
_diff_overrides :: proc(
	diff: ^Config_Diff,
	items: ^[dynamic]Config_Diff_Item,
	ov_array: []toml.Value,
	opts: Config_Diff_Options,
	allocator: mem.Allocator,
) {
	for &elem, i in ov_array {
		if elem.kind != .Table || elem.table == nil {
			diff.has_schema_errors = true
			continue
		}
		tbl := elem.table

		// Emit informational Customized entry for each [[overrides]] rule.
		idx_buf: [24]u8 = ---
		idx_str := strconv.write_int(idx_buf[:], i64(i), 10)
		key_sb: strings.Builder
		strings.builder_init(&key_sb, allocator)
		strings.write_byte(&key_sb, '[')
		strings.write_string(&key_sb, idx_str)
		strings.write_byte(&key_sb, ']')
		owned_ov_key := _clone_str_arena(&diff.arena, strings.to_string(key_sb))
		strings.builder_destroy(&key_sb)

		files_val_str := ""
		if files_entry, has_files := toml.table_get(tbl, "files"); has_files {
			files_val_str = _format_toml_value_arena(&diff.arena, &files_entry.value, allocator)
		}
		_push_diff_item(diff, items, Config_Diff_Item{
			category    = .Customized,
			section     = "overrides",
			key         = owned_ov_key,
			current_val = files_val_str,
		})

		// Detect unknown keys inside [[overrides]] and its nested tool override tables.
		unknown_sub, u_err := make([dynamic]int, 0, 4, allocator)
		if u_err == .None {
			defer delete(unknown_sub)
			for &sub, si in tbl.entries {
				switch sub.key {
				case "files":
					// Known required key.
				case "check", "fmt", "lint":
					if sub.value.kind == .Table && sub.value.table != nil {
						if spec, ok := find_section_spec(sub.key); ok {
							sec_label := "overrides.check"
							if sub.key == "fmt" {
								sec_label = "overrides.fmt"
							} else if sub.key == "lint" {
								sec_label = "overrides.lint"
							}
							_collect_unknown_override_tool_keys(diff, items, sec_label, sub.value.table, spec.fields, allocator)
							if sub.key == "lint" {
								if opts.is_known_lint_rule != nil {
									if rules_tbl, has_r := toml.table_get_table(sub.value.table, "rules"); has_r {
										_collect_unknown_override_lint_rules(diff, items, rules_tbl, opts.is_known_lint_rule, allocator)
									}
								}
								if comp_entry, has_c := toml.table_get(sub.value.table, "complexity"); has_c {
									if comp_entry.value.kind != .Table || comp_entry.value.table == nil {
										diff.has_schema_errors = true
									} else if comp_spec, ok_cs := find_subtable_spec("lint.complexity"); ok_cs {
										_collect_unknown_override_tool_keys(
											diff, items, "overrides.lint.complexity",
											comp_entry.value.table, comp_spec.sub_fields, allocator,
										)
									}
								}
							}
						}
					}
				case:
					_, _ = append(&unknown_sub, si)
				}
			}
			if len(unknown_sub) > 0 {
				_sort_entry_indices(tbl, unknown_sub[:])
				for si in unknown_sub {
					sub := &tbl.entries[si]
					owned_k := _clone_str_arena(&diff.arena, sub.key)
					cur_str := _format_toml_value_arena(&diff.arena, &sub.value, allocator)
					_push_diff_item(diff, items, Config_Diff_Item{
						category    = .Unknown_Or_Deprecated,
						section     = "overrides",
						key         = owned_k,
						current_val = cur_str,
					})
				}
			}
		}
	}
}

@(private = "file")
_diff_boundaries :: proc(
	diff: ^Config_Diff,
	items: ^[dynamic]Config_Diff_Item,
	bd_array: []toml.Value,
	allocator: mem.Allocator,
) {
	for &elem, i in bd_array {
		if elem.kind != .Table || elem.table == nil {
			diff.has_schema_errors = true
			continue
		}
		tbl := elem.table

		// Emit informational Customized entry for each [[boundaries]] rule.
		idx_buf: [24]u8 = ---
		idx_str := strconv.write_int(idx_buf[:], i64(i), 10)
		key_sb: strings.Builder
		strings.builder_init(&key_sb, allocator)
		strings.write_byte(&key_sb, '[')
		strings.write_string(&key_sb, idx_str)
		strings.write_byte(&key_sb, ']')
		owned_bd_key := _clone_str_arena(&diff.arena, strings.to_string(key_sb))
		strings.builder_destroy(&key_sb)

		from_val_str := ""
		if from_entry, has_from := toml.table_get(tbl, "from"); has_from {
			from_val_str = _format_toml_value_arena(&diff.arena, &from_entry.value, allocator)
		}
		_push_diff_item(diff, items, Config_Diff_Item{
			category    = .Customized,
			section     = "boundaries",
			key         = owned_bd_key,
			current_val = from_val_str,
		})

		// Detect unknown keys inside [[boundaries]].
		unknown_sub, u_err := make([dynamic]int, 0, 4, allocator)
		if u_err == .None {
			defer delete(unknown_sub)
			for &sub, si in tbl.entries {
				switch sub.key {
				case "name", "from", "deny", "allow", "ignore_type_only":
				case:
					_, _ = append(&unknown_sub, si)
				}
			}
			if len(unknown_sub) > 0 {
				_sort_entry_indices(tbl, unknown_sub[:])
				for si in unknown_sub {
					sub := &tbl.entries[si]
					owned_k := _clone_str_arena(&diff.arena, sub.key)
					cur_str := _format_toml_value_arena(&diff.arena, &sub.value, allocator)
					_push_diff_item(diff, items, Config_Diff_Item{
						category    = .Unknown_Or_Deprecated,
						section     = "boundaries",
						key         = owned_k,
						current_val = cur_str,
					})
				}
			}
		}
	}
}

@(private = "file")
_collect_unknown_override_tool_keys :: proc(
	diff: ^Config_Diff,
	items: ^[dynamic]Config_Diff_Item,
	section_label: string,
	tbl: ^toml.Table,
	known_fields: []Field_Spec,
	allocator: mem.Allocator,
) {
	unknown_indices, err := make([dynamic]int, 0, 4, allocator)
	if err != .None {
		return
	}
	defer delete(unknown_indices)

	for &entry, idx in tbl.entries {
		if !_field_allowed_in_override(known_fields, entry.key) {
			_, _ = append(&unknown_indices, idx)
		}
	}
	if len(unknown_indices) == 0 {
		return
	}
	_sort_entry_indices(tbl, unknown_indices[:])
	for idx in unknown_indices {
		entry := &tbl.entries[idx]
		owned_k := _clone_str_arena(&diff.arena, entry.key)
		cur_str := _format_toml_value_arena(&diff.arena, &entry.value, allocator)
		_push_diff_item(diff, items, Config_Diff_Item{
			category    = .Unknown_Or_Deprecated,
			section     = section_label,
			key         = owned_k,
			current_val = cur_str,
		})
	}
}

@(private = "file")
_collect_unknown_override_lint_rules :: proc(
	diff: ^Config_Diff,
	items: ^[dynamic]Config_Diff_Item,
	rules_tbl: ^toml.Table,
	is_known: proc "contextless" (pattern: string) -> bool,
	allocator: mem.Allocator,
) {
	unknown_indices, err := make([dynamic]int, 0, 4, allocator)
	if err != .None {
		return
	}
	defer delete(unknown_indices)

	for &entry, idx in rules_tbl.entries {
		if !is_known(entry.key) {
			_, _ = append(&unknown_indices, idx)
		}
	}
	if len(unknown_indices) == 0 {
		return
	}
	_sort_entry_indices(rules_tbl, unknown_indices[:])
	for idx in unknown_indices {
		entry := &rules_tbl.entries[idx]
		owned_k := _clone_str_arena(&diff.arena, entry.key)
		cur_str := _format_toml_value_arena(&diff.arena, &entry.value, allocator)
		_push_diff_item(diff, items, Config_Diff_Item{
			category    = .Unknown_Or_Deprecated,
			section     = "overrides.lint.rules",
			key         = owned_k,
			current_val = cur_str,
		})
	}
}

@(private = "package")
_sort_entry_indices :: proc(tbl: ^toml.Table, indices: []int) {
	if len(indices) <= 1 {
		return
	}
	// Simple insertion sort (sections have at most a few dozen keys; zero context needed).
	for i := 1; i < len(indices); i += 1 {
		cur := indices[i]
		cur_key := tbl.entries[cur].key
		j := i - 1
		for j >= 0 && tbl.entries[indices[j]].key > cur_key {
			indices[j + 1] = indices[j]
			j -= 1
		}
		indices[j + 1] = cur
	}
}

@(private = "package", require_results)
_clone_str_arena :: proc(a: ^arena.Arena, s: string) -> string {
	if len(s) == 0 {
		return ""
	}
	if cloned, err := arena.alloc_string(a, s); err == nil {
		return cloned
	}
	return ""
}

// Semantic equality between two parsed TOML values (ignores formatting, whitespace, and comments).
@(private = "package", require_results)
_toml_values_equal :: proc(a, b: ^toml.Value) -> bool {
	if a == nil || b == nil {
		return a == b
	}
	if a.kind != b.kind {
		return false
	}
	switch a.kind {
	case .String:
		return a.str_val == b.str_val
	case .Integer:
		return a.int_val == b.int_val
	case .Float:
		return a.float_val == b.float_val
	case .Bool:
		return a.bool_val == b.bool_val
	case .Offset_Date_Time, .Local_Date_Time, .Local_Date, .Local_Time:
		return a.dt_val == b.dt_val
	case .Array:
		if len(a.array) != len(b.array) {
			return false
		}
		for i in 0 ..< len(a.array) {
			if !_toml_values_equal(&a.array[i], &b.array[i]) {
				return false
			}
		}
		return true
	case .Table:
		if a.table == nil || b.table == nil {
			return a.table == b.table
		}
		if len(a.table.entries) != len(b.table.entries) {
			return false
		}
		for &ea in a.table.entries {
			eb, ok := toml.table_get(b.table, ea.key)
			if !ok || !_toml_values_equal(&ea.value, &eb.value) {
				return false
			}
		}
		return true
	}
	return false
}

// Canonical schema default TOML value literal for every registered field in schema.odin.
// Used when a required/optional key must be synthesized and is absent from a custom template.
@(private = "package", require_results)
_schema_default_toml :: proc "contextless" (section: string, key: string) -> (val: string, ok: bool) {
	switch section {
	case "workspace":
		switch key {
		case "include":
			return `["src/**"]`, true
		case "ignore":
			return `[".git/**", "node_modules/**", "dist/**", "build/**"]`, true
		case "cache_dir":
			return `".mimir/cache"`, true
		case "respect_gitignore":
			return "true", true
		case "threads":
			return "0", true
		}
	case "check":
		switch key {
		case "tsconfig":
			return `"tsconfig.json"`, true
		case "lib_dir":
			return `""`, true
		case "svelte":
			return "true", true
		case "astro":
			return "true", true
		case "jsx":
			return "true", true
		case "skip_lib_check":
			return "true", true
		case "warnings_as_errors":
			return "false", true
		}
	case "fmt":
		switch key {
		case "line_width":
			return "100", true
		case "indent_style":
			return `"space"`, true
		case "indent_width":
			return "2", true
		case "quotes":
			return `"double"`, true
		case "semicolons":
			return `"always"`, true
		case "trailing_commas":
			return `"all"`, true
		case "html_whitespace":
			return `"css"`, true
		case "import_order":
			return `".mimir/fmt/import-order.toml"`, true
		case "css_order":
			return `".mimir/fmt/css-order.toml"`, true
		}
	case "lint":
		switch key {
		case "type_aware":
			return "true", true
		case "typos":
			return "true", true
		case "unused":
			return "true", true
		case "entry_points":
			return "[]", true
		case "ignore_words":
			return "[]", true
		case "plugins":
			return "[]", true
		case "warnings_as_errors":
			return "false", true
		}
	case "lint.complexity":
		switch key {
		case "cognitive_warn":
			return "15", true
		case "cognitive_error":
			return "25", true
		case "nesting_warn":
			return "4", true
		case "nesting_error":
			return "6", true
		}
	case "map":
		switch key {
		case "include_locals":
			return "false", true
		case "max_file_size":
			return "4194304", true
		case "test_patterns":
			return `["**/*.test.*", "**/*.spec.*", "**/__tests__/**"]`, true
		case "entry_points":
			return "[]", true
		}
	case "test":
		switch key {
		case "runner":
			return `"auto"`, true
		case "runner_cmd":
			return "[]", true
		case "test_patterns":
			return `["**/*.test.*", "**/*.spec.*", "**/__tests__/**"]`, true
		case "timeout_ms":
			return "30000", true
		case "coverage_provider":
			return `"mimir-v8"`, true
		case "setup_files":
			return "[]", true
		}
	case "test.mutate":
		switch key {
		case "include":
			return `["src/**"]`, true
		case "exclude":
			return `["**/*.test.*", "**/*.spec.*", "**/__tests__/**", "**/*.d.ts", "**/*.config.*"]`, true
		case "mutators":
			return `["all"]`, true
		case "budget":
			return "0", true
		case "timeout_ms":
			return "5000", true
		case "timeout_factor":
			return "3", true
		case "workers":
			return "0", true
		case "type_check":
			return "true", true
		case "cache":
			return "true", true
		case "dry_run_timeout_ms":
			return "60000", true
		}
	case "test.fuzz":
		switch key {
		case "patterns":
			return `["**/*.fuzz.*", "**/*.prop.*"]`, true
		case "default_time_ms":
			return "5000", true
		case "default_runs":
			return "5000", true
		case "timeout_ms":
			return "250", true
		case "allow_throws":
			return `"custom"`, true
		case "loader":
			return `"auto"`, true
		case "stub_assets":
			return "false", true
		}
	case "test.e2e":
		switch key {
		case "dir":
			return `"tests/e2e"`, true
		case "pattern":
			return `["**/*.e2e.toml"]`, true
		case "url":
			return `"http://127.0.0.1:5173"`, true
		case "start_command":
			return "[]", true
		case "cwd":
			return `""`, true
		case "ready_path":
			return `"/"`, true
		case "ready_contains":
			return `""`, true
		case "ready_url_pattern":
			return `""`, true
		case "ready_timeout_ms":
			return "30000", true
		case "reuse_existing_server":
			return "false", true
		case "browser":
			return `""`, true
		case "chrome_args":
			return "[]", true
		case "headless":
			return "true", true
		case "no_sandbox":
			return `"auto"`, true
		case "viewport":
			return `"1280x720"`, true
		case "testid_attr":
			return `"data-testid"`, true
		case "action_timeout_ms":
			return "5000", true
		case "expect_timeout_ms":
			return "5000", true
		case "navigation_timeout_ms":
			return "30000", true
		case "launch_timeout_ms":
			return "15000", true
		case "fail_on_console_error":
			return "true", true
		case "fail_on_network_error":
			return "false", true
		case "ignore_console_errors":
			return "[]", true
		case "ignore_network_urls":
			return "[]", true
		case "screenshot_on_failure":
			return "true", true
		case "max_runs":
			return "20", true
		case "idle_timeout_s":
			return "900", true
		}
	case "test.e2e.chaos":
		switch key {
		case "profiles":
			return `["double-click", "network-race", "interrupt", "input-edge"]`, true
		case "steps":
			return "40", true
		case "hold_ms":
			return "600", true
		case "duplicate_post":
			return `"error"`, true
		case "duplicate_post_window_ms":
			return "1000", true
		case "ignore_selectors":
			return "[]", true
		case "ignore_duplicate_post_urls":
			return "[]", true
		}
	case "skill":
		switch key {
		case "dir":
			return `".agents/skills"`, true
		case "packs":
			return `["mimir", "odin-modern"]`, true
		}
	}
	return "", false
}

@(private = "file", require_results)
_get_key_default_value :: proc(
	a: ^arena.Arena,
	tpl_entry: ^toml.Entry,
	in_tpl: bool,
	section: string,
	key: string,
	scratch_alloc: mem.Allocator,
) -> string {
	if in_tpl && tpl_entry != nil {
		return _format_toml_value_arena(a, &tpl_entry.value, scratch_alloc)
	}
	if def, ok := _schema_default_toml(section, key); ok {
		return def
	}
	return ""
}

@(private = "file", require_results)
_get_template_or_schema_section_block :: proc(
	a: ^arena.Arena,
	tpl_src: string,
	tpl_root: ^toml.Table,
	tpl_tbl: ^toml.Table,
	spec: ^Section_Spec,
	scratch_alloc: mem.Allocator,
) -> string {
	if tpl_tbl == nil {
		return _synthesize_schema_section_block(a, spec, scratch_alloc)
	}

	sb: strings.Builder
	strings.builder_init(&sb, scratch_alloc)
	defer strings.builder_destroy(&sb)

	wrote_main := false
	if tpl_tbl.kind == .Standard {
		if raw_block, ok := _extract_template_section_block(tpl_src, tpl_root, tpl_tbl); ok {
			strings.write_string(&sb, raw_block)
			wrote_main = true
		}
	}

	if !wrote_main {
		strings.write_byte(&sb, '[')
		strings.write_string(&sb, spec.name)
		strings.write_byte(&sb, ']')
		for &f in spec.fields {
			if f.kind == .Table {
				continue
			}
			if entry, found := toml.table_get(tpl_tbl, f.name); found {
				strings.write_byte(&sb, '\n')
				_write_toml_key(&sb, f.name)
				strings.write_string(&sb, " = ")
				_write_toml_value(&sb, &entry.value)
				continue
			}
			if !f.required && spec.name != "map" && spec.name != "test" && spec.name != "skill" {
				continue
			}
			if def, ok := _schema_default_toml(spec.name, f.name); ok {
				strings.write_byte(&sb, '\n')
				strings.write_string(&sb, f.name)
				strings.write_string(&sb, " = ")
				strings.write_string(&sb, def)
			}
		}
	}

	// Include template fixed-schema subtables (e.g. [test.mutate], [test.fuzz], [test.e2e])
	// matching `_build_missing_section_block` in sync.odin unless `wrote_main` already copied
	// an inline or dotted subtable verbatim inside `[section]`.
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
		strings.write_string(&sb, "\n\n")
		_append_template_or_schema_subtable_block(&sb, tpl_src, tpl_root, tpl_sub, f.sub_section, f.sub_fields)
	}

	return _clone_str_arena(a, strings.to_string(sb))
}

@(private = "file")
_append_template_or_schema_subtable_block :: proc(
	sb: ^strings.Builder,
	tpl_src: string,
	tpl_root: ^toml.Table,
	tpl_sub: ^toml.Table,
	sub_section: string,
	sub_fields: []Field_Spec,
) {
	wrote_raw := false
	if tpl_sub != nil {
		if raw_block, ok := _extract_template_section_block(tpl_src, tpl_root, tpl_sub); ok {
			strings.write_string(sb, raw_block)
			wrote_raw = true
		}
	}

	if !wrote_raw {
		strings.write_byte(sb, '[')
		strings.write_string(sb, sub_section)
		strings.write_byte(sb, ']')
		for &sf in sub_fields {
			if sf.kind == .Table {
				continue
			}
			if tpl_sub != nil {
				if entry, found := toml.table_get(tpl_sub, sf.name); found {
					strings.write_byte(sb, '\n')
					_write_toml_key(sb, sf.name)
					strings.write_string(sb, " = ")
					_write_toml_value(sb, &entry.value)
					continue
				}
			}
			if def, ok := _schema_default_toml(sub_section, sf.name); ok {
				strings.write_byte(sb, '\n')
				strings.write_string(sb, sf.name)
				strings.write_string(sb, " = ")
				strings.write_string(sb, def)
			}
		}
	}

	if tpl_sub != nil {
		for &sf in sub_fields {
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
			strings.write_string(sb, "\n\n")
			_append_template_or_schema_subtable_block(sb, tpl_src, tpl_root, tpl_nested, sf.sub_section, sf.sub_fields)
		}
	}
}

@(private = "file", require_results)
_get_template_or_schema_subtable_block :: proc(
	a: ^arena.Arena,
	tpl_src: string,
	tpl_root: ^toml.Table,
	tpl_sub: ^toml.Table,
	sub_section: string,
	sub_fields: []Field_Spec,
	scratch_alloc: mem.Allocator,
) -> string {
	if tpl_sub != nil {
		if raw_block, ok := _extract_template_section_block(tpl_src, tpl_root, tpl_sub); ok {
			return _clone_str_arena(a, raw_block)
		}
	}
	sb: strings.Builder
	strings.builder_init(&sb, scratch_alloc)
	defer strings.builder_destroy(&sb)

	_append_template_or_schema_subtable_block(&sb, tpl_src, tpl_root, tpl_sub, sub_section, sub_fields)
	return _clone_str_arena(a, strings.to_string(sb))
}

@(private = "package", require_results)
_synthesize_schema_section_block :: proc(
	a: ^arena.Arena,
	spec: ^Section_Spec,
	scratch_alloc: mem.Allocator,
) -> string {
	sb: strings.Builder
	strings.builder_init(&sb, scratch_alloc)
	defer strings.builder_destroy(&sb)

	strings.write_byte(&sb, '[')
	strings.write_string(&sb, spec.name)
	strings.write_byte(&sb, ']')
	for &f in spec.fields {
		if f.kind == .Table {
			continue
		}
		if !f.required && spec.name != "map" && spec.name != "test" && spec.name != "skill" {
			continue
		}
		if def, ok := _schema_default_toml(spec.name, f.name); ok {
			strings.write_byte(&sb, '\n')
			strings.write_string(&sb, f.name)
			strings.write_string(&sb, " = ")
			strings.write_string(&sb, def)
		}
	}
	return _clone_str_arena(a, strings.to_string(sb))
}

// Find the exact byte offset of the next TOML table header (`[...]` or `[[...]]`) strictly after `after_pos`,
// using parsed Table.header_span offsets (immune to brackets inside strings/arrays/comments).
@(private = "package", require_results)
_find_next_table_header_pos :: proc(root: ^toml.Table, after_pos: int, src_len: int) -> int {
	best := src_len
	_walk_table_headers_for_next(root, after_pos, &best)
	return best
}

@(private = "file")
_walk_table_headers_for_next :: proc(tbl: ^toml.Table, after_pos: int, best: ^int) {
	if tbl == nil {
		return
	}
	if !sp.is_none(tbl.header_span) {
		pos := int(tbl.header_span.start)
		if pos > after_pos && pos < best^ {
			best^ = pos
		}
	}
	for &e in tbl.entries {
		if e.value.kind == .Table && e.value.table != nil {
			_walk_table_headers_for_next(e.value.table, after_pos, best)
		} else if e.value.kind == .Array {
			for &el in e.value.array {
				if el.kind == .Table && el.table != nil {
					_walk_table_headers_for_next(el.table, after_pos, best)
				}
			}
		}
	}
}

// Find the byte offset of the end of a line containing `pos` (including any inline comment, excluding line ending).
@(private = "package", require_results)
_line_content_end :: proc "contextless" (src: string, pos: int) -> int {
	n := len(src)
	p := clamp(pos, 0, n)
	for p < n && src[p] != '\n' && src[p] != '\r' {
		p += 1
	}
	return p
}

// Find the byte offset immediately after the newline terminating the line containing `pos` (or len(src) at EOF).
@(private = "package", require_results)
_line_full_end :: proc "contextless" (src: string, pos: int) -> int {
	n := len(src)
	p := _line_content_end(src, pos)
	if p < n && src[p] == '\r' {
		p += 1
	}
	if p < n && src[p] == '\n' {
		p += 1
	}
	return p
}

// Extract the exact raw `[section]` block from `tpl_src` (header through last direct entry line,
// trimmed of trailing blank lines and comments belonging to the following section).
@(private = "package", require_results)
_extract_template_section_block :: proc(
	tpl_src: string,
	tpl_root: ^toml.Table,
	tpl_tbl: ^toml.Table,
) -> (
	block: string,
	ok: bool,
) {
	if tpl_tbl == nil || tpl_tbl.kind != .Standard || sp.is_none(tpl_tbl.header_span) {
		return "", false
	}
	n := len(tpl_src)
	start := int(tpl_tbl.header_span.start)
	if start < 0 || start >= n {
		return "", false
	}

	next_hdr := _find_next_table_header_pos(tpl_root, start, n)
	last_end := int(tpl_tbl.header_span.end)
	for &e in tpl_tbl.entries {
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

	end := _line_content_end(tpl_src, last_end)
	if end < start {
		return "", false
	}
	return tpl_src[start:end], true
}

// Extract the raw `key = <value>` text (without trailing newline) for `key` inside `tpl_tbl`.
@(private = "package", require_results)
_extract_template_entry_line :: proc(
	tpl_src: string,
	tpl_tbl: ^toml.Table,
	key: string,
) -> (
	line: string,
	ok: bool,
) {
	if tpl_tbl == nil {
		return "", false
	}
	entry, found := toml.table_get(tpl_tbl, key)
	if !found || sp.is_none(entry.span) {
		return "", false
	}
	start := int(entry.span.start)
	end := int(entry.span.end)
	if start < 0 || end < start || end > len(tpl_src) {
		return "", false
	}
	return tpl_src[start:end], true
}

// Format a parsed TOML value into canonical compact TOML syntax inside arena `a`.
@(private = "package", require_results)
_format_toml_value_arena :: proc(
	a: ^arena.Arena,
	v: ^toml.Value,
	scratch_alloc: mem.Allocator,
) -> string {
	if v == nil {
		return ""
	}
	sb: strings.Builder
	strings.builder_init(&sb, scratch_alloc)
	defer strings.builder_destroy(&sb)

	_write_toml_value(&sb, v)
	return _clone_str_arena(a, strings.to_string(sb))
}

@(private = "package")
_write_toml_value :: proc(sb: ^strings.Builder, v: ^toml.Value) {
	if v == nil {
		return
	}
	switch v.kind {
	case .String:
		_write_toml_quoted_string(sb, v.str_val)
	case .Integer:
		buf: [32]u8 = ---
		strings.write_string(sb, strconv.write_int(buf[:], v.int_val, 10))
	case .Float:
		buf: [64]u8 = ---
		strings.write_string(sb, strconv.write_float(buf[:], v.float_val, 'g', -1, 64))
	case .Bool:
		strings.write_string(sb, "true" if v.bool_val else "false")
	case .Array:
		strings.write_byte(sb, '[')
		for &el, i in v.array {
			if i > 0 {
				strings.write_string(sb, ", ")
			}
			_write_toml_value(sb, &el)
		}
		strings.write_byte(sb, ']')
	case .Table:
		strings.write_byte(sb, '{')
		if v.table != nil {
			// Emit entries in deterministic key order.
			n := len(v.table.entries)
			if n > 0 {
				indices, err := make([]int, n, sb.buf.allocator)
				if err == .None {
					defer delete(indices, sb.buf.allocator)
					for i in 0 ..< n {
						indices[i] = i
					}
					_sort_entry_indices(v.table, indices)
					for idx, i in indices {
						if i > 0 {
							strings.write_string(sb, ", ")
						}
						e := &v.table.entries[idx]
						_write_toml_key(sb, e.key)
						strings.write_string(sb, " = ")
						_write_toml_value(sb, &e.value)
					}
				}
			}
		}
		strings.write_byte(sb, '}')
	case .Offset_Date_Time, .Local_Date_Time, .Local_Date, .Local_Time:
		strings.write_string(sb, "<datetime>")
	}
}

@(private = "package")
_write_toml_key :: proc(sb: ^strings.Builder, key: string) {
	bare := len(key) > 0
	for i in 0 ..< len(key) {
		c := key[i]
		is_ok := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-'
		if !is_ok {
			bare = false
			break
		}
	}
	if bare {
		strings.write_string(sb, key)
	} else {
		_write_toml_quoted_string(sb, key)
	}
}

@(private = "file")
_write_toml_quoted_string :: proc(sb: ^strings.Builder, s: string) {
	hex := "0123456789ABCDEF"
	strings.write_byte(sb, '"')
	for i in 0 ..< len(s) {
		c := s[i]
		switch c {
		case '"':
			strings.write_string(sb, `\"`)
		case '\\':
			strings.write_string(sb, `\\`)
		case '\b':
			strings.write_string(sb, `\b`)
		case '\f':
			strings.write_string(sb, `\f`)
		case '\n':
			strings.write_string(sb, `\n`)
		case '\r':
			strings.write_string(sb, `\r`)
		case '\t':
			strings.write_string(sb, `\t`)
		case:
			if c < 0x20 || c == 0x7F {
				esc := [6]u8{'\\', 'u', '0', '0', hex[(c >> 4) & 0xF], hex[c & 0xF]}
				strings.write_string(sb, string(esc[:]))
			} else {
				strings.write_byte(sb, c)
			}
		}
	}
	strings.write_byte(sb, '"')
}
