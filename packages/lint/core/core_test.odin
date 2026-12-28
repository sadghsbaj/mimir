#+vet explicit-allocators
package lint_core

import "base:runtime"
import "core:mem"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"

// ============================================================================
// 1. Registry & Config Tests
// ============================================================================

@(test)
test_registry_invariants_and_roundtrips :: proc(t: ^testing.T) {
	seen_names := make(map[string]Rule_Id, len(Rule_Id), context.allocator)
	defer delete(seen_names)
	seen_codes := make(map[u16]Rule_Id, len(Rule_Id), context.allocator)
	defer delete(seen_codes)

	count := 0
	for id in Rule_Id {
		meta := ALL_RULES[id]
		count += 1

		testing.expect_value(t, meta.id, id)
		testing.expect(t, len(meta.name) > 0, "rule name must be non-empty")
		testing.expect(t, len(meta.summary) > 0, "rule summary must be non-empty")
		testing.expect(t, is_lint_code(meta.code), "rule code must lie in 10001..=18999")
		testing.expect(t, !is_plugin_code(meta.code), "built-in rule code must not be in plugin range")
		testing.expect(t, meta.default_severity != .Off, "strict defaults: no built-in rule starts Off")

		_, dup_name := seen_names[meta.name]
		testing.expect(t, !dup_name, "rule names must be unique")
		seen_names[meta.name] = id

		_, dup_code := seen_codes[meta.code]
		testing.expect(t, !dup_code, "rule codes must be unique")
		seen_codes[meta.code] = id

		found_by_name, name_ok := find_rule_by_name(meta.name)
		testing.expect(t, name_ok, "find_rule_by_name must succeed for every built-in rule")
		testing.expect_value(t, found_by_name, id)

		found_by_code, code_ok := find_rule_by_code(meta.code)
		testing.expect(t, code_ok, "find_rule_by_code must succeed for every built-in rule")
		testing.expect_value(t, found_by_code, id)

		testing.expect(t, is_valid_rule_pattern(meta.name), "exact rule name must be valid pattern")
	}

	testing.expect_value(t, count, 113)

	// Negative lookups & boundary checks.
	_, bad_name := find_rule_by_name("no-such-rule")
	testing.expect(t, !bad_name)
	_, bad_empty := find_rule_by_name("")
	testing.expect(t, !bad_empty)
	_, bad_code_lo := find_rule_by_code(10000)
	testing.expect(t, !bad_code_lo)
	_, bad_code_hi := find_rule_by_code(18001)
	testing.expect(t, !bad_code_hi)

	testing.expect(t, !is_lint_code(10000))
	testing.expect(t, is_lint_code(10001))
	testing.expect(t, is_lint_code(18999))
	testing.expect(t, !is_lint_code(19000))
	testing.expect(t, !is_plugin_code(18000))
	testing.expect(t, is_plugin_code(18001))
	testing.expect(t, is_plugin_code(18999))
	testing.expect(t, !is_plugin_code(19000))
}

@(test)
test_default_severities_and_config_helpers :: proc(t: ^testing.T) {
	cfg := default_rule_config()

	// Spot-check required defaults across every domain.
	testing.expect_value(t, rule_severity(&cfg, .No_Undef), Rule_Severity.Error)
	testing.expect_value(t, rule_severity(&cfg, .No_Invalid_Remove_Event_Listener), Rule_Severity.Error)
	testing.expect_value(t, rule_severity(&cfg, .Throw_New_Error), Rule_Severity.Error)
	testing.expect_value(t, ALL_RULES[.Throw_New_Error].fixable, Fix_Capability.Safe)
	testing.expect_value(t, rule_severity(&cfg, .No_Non_Null_Assertion), Rule_Severity.Warning)
	testing.expect_value(t, rule_severity(&cfg, .Prefer_Const), Rule_Severity.Warning)
	testing.expect_value(t, ALL_RULES[.Prefer_Const].fixable, Fix_Capability.Safe)
	testing.expect_value(t, rule_severity(&cfg, .No_Console), Rule_Severity.Warning)
	testing.expect_value(t, rule_severity(&cfg, .Explicit_Function_Return_Type), Rule_Severity.Warning)
	testing.expect_value(t, rule_severity(&cfg, .Prefer_Node_Protocol), Rule_Severity.Warning)
	testing.expect_value(t, ALL_RULES[.Prefer_Node_Protocol].fixable, Fix_Capability.Safe)
	testing.expect_value(t, rule_severity(&cfg, .No_Useless_Promise_Resolve_Reject), Rule_Severity.Warning)
	testing.expect_value(t, rule_severity(&cfg, .Security_No_Eval), Rule_Severity.Error)
	testing.expect_value(t, rule_severity(&cfg, .No_Shadow_Restricted_Names), Rule_Severity.Error)
	testing.expect_value(t, rule_severity(&cfg, .No_Unused_Vars), Rule_Severity.Warning)
	testing.expect_value(t, rule_severity(&cfg, .No_Debugger), Rule_Severity.Warning)
	testing.expect_value(t, rule_severity(&cfg, .Perf_No_Await_In_Loop), Rule_Severity.Warning)
	testing.expect_value(t, rule_severity(&cfg, .Html_Require_Img_Alt), Rule_Severity.Warning)
	testing.expect_value(t, rule_severity(&cfg, .Html_No_Duplicate_Id), Rule_Severity.Error)
	testing.expect_value(t, rule_severity(&cfg, .Svelte_No_State_Mutated_In_Derived), Rule_Severity.Error)
	testing.expect_value(t, rule_severity(&cfg, .Svelte_No_Debug_Tag), Rule_Severity.Warning)
	testing.expect_value(t, ALL_RULES[.Svelte_No_Debug_Tag].fixable, Fix_Capability.Safe)
	testing.expect_value(t, rule_severity(&cfg, .Svelte_No_Class_Directive), Rule_Severity.Warning)
	testing.expect_value(t, rule_severity(&cfg, .Svelte_No_Use_Action), Rule_Severity.Warning)
	testing.expect_value(t, rule_severity(&cfg, .Svelte_No_Legacy_Context), Rule_Severity.Warning)
	testing.expect_value(t, rule_severity(&cfg, .Svelte_No_Document_Query), Rule_Severity.Warning)
	testing.expect_value(t, rule_severity(&cfg, .Svelte_No_Const_Tag), Rule_Severity.Warning)
	testing.expect_value(t, rule_severity(&cfg, .Svelte_No_Reactive_Template_Const), Rule_Severity.Error)
	testing.expect_value(t, rule_severity(&cfg, .Svelte_Require_Rune_In_Template_Let), Rule_Severity.Error)
	testing.expect_value(t, rule_severity(&cfg, .Svelte_No_Event_Directive), Rule_Severity.Warning)
	testing.expect_value(t, rule_severity(&cfg, .Svelte_No_Let_Directive), Rule_Severity.Warning)
	testing.expect_value(t, rule_severity(&cfg, .Svelte_No_Script_Context_Module), Rule_Severity.Warning)
	testing.expect_value(t, ALL_RULES[.Svelte_No_Script_Context_Module].fixable, Fix_Capability.Safe)
	testing.expect_value(t, rule_severity(&cfg, .Svelte_No_Legacy_Slots), Rule_Severity.Warning)
	testing.expect_value(t, rule_severity(&cfg, .Svelte_No_Svelte_Component), Rule_Severity.Warning)
	testing.expect_value(t, rule_severity(&cfg, .Svelte_No_Svelte_Self), Rule_Severity.Warning)
	testing.expect_value(t, rule_severity(&cfg, .Svelte_No_Legacy_Options), Rule_Severity.Warning)
	testing.expect_value(t, rule_severity(&cfg, .Astro_No_Non_Serializable_Client_Prop), Rule_Severity.Error)
	testing.expect_value(t, rule_severity(&cfg, .Astro_No_Deprecated_Astro_Glob), Rule_Severity.Warning)
	testing.expect_value(t, ALL_RULES[.Astro_No_Deprecated_Astro_Glob].fixable, Fix_Capability.None)
	testing.expect_value(t, rule_severity(&cfg, .Astro_No_Deprecated_View_Transitions), Rule_Severity.Warning)
	testing.expect_value(t, ALL_RULES[.Astro_No_Deprecated_View_Transitions].fixable, Fix_Capability.Safe)
	testing.expect_value(t, rule_severity(&cfg, .Astro_No_Deprecated_Zod_Import), Rule_Severity.Warning)
	testing.expect_value(t, ALL_RULES[.Astro_No_Deprecated_Zod_Import].fixable, Fix_Capability.Safe)
	testing.expect_value(t, rule_severity(&cfg, .Astro_No_Deprecated_Entry_Render), Rule_Severity.Warning)
	testing.expect_value(t, ALL_RULES[.Astro_No_Deprecated_Entry_Render].fixable, Fix_Capability.None)
	testing.expect_value(t, rule_severity(&cfg, .Astro_No_Set_Html_Directive), Rule_Severity.Error)
	testing.expect_value(t, ALL_RULES[.Astro_No_Set_Html_Directive].fixable, Fix_Capability.None)
	testing.expect_value(t, rule_severity(&cfg, .Astro_No_Conflict_Set_Directives), Rule_Severity.Error)
	testing.expect_value(t, ALL_RULES[.Astro_No_Conflict_Set_Directives].fixable, Fix_Capability.None)
	testing.expect_value(t, rule_severity(&cfg, .React_Rules_Of_Hooks), Rule_Severity.Error)
	testing.expect_value(t, rule_severity(&cfg, .React_Jsx_Key), Rule_Severity.Error)
	testing.expect_value(t, rule_severity(&cfg, .React_Jsx_No_Duplicate_Props), Rule_Severity.Error)
	testing.expect_value(t, rule_severity(&cfg, .React_No_Nested_Component_Definitions), Rule_Severity.Error)
	testing.expect_value(t, rule_severity(&cfg, .React_No_Danger_With_Children), Rule_Severity.Error)
	testing.expect_value(t, rule_severity(&cfg, .React_Void_Dom_Elements_No_Children), Rule_Severity.Error)
	testing.expect_value(t, rule_severity(&cfg, .React_No_Set_State_In_Render), Rule_Severity.Error)
	testing.expect_value(t, rule_severity(&cfg, .React_Exhaustive_Deps), Rule_Severity.Warning)
	testing.expect_value(t, rule_severity(&cfg, .React_No_Set_State_In_Effect), Rule_Severity.Warning)
	testing.expect_value(t, rule_severity(&cfg, .React_No_Refs_During_Render), Rule_Severity.Warning)
	testing.expect_value(t, rule_severity(&cfg, .React_No_Leaked_Conditional_Rendering), Rule_Severity.Warning)
	testing.expect_value(t, ALL_RULES[.React_No_Leaked_Conditional_Rendering].domain, Rule_Domain.Type_Aware)
	testing.expect_value(t, ALL_RULES[.React_No_Leaked_Conditional_Rendering].category, Rule_Category.Type_Aware)
	testing.expect_value(t, ALL_RULES[.React_No_Leaked_Conditional_Rendering].fixable, Fix_Capability.Suggestion)
	testing.expect_value(t, rule_severity(&cfg, .React_No_Array_Index_Key), Rule_Severity.Warning)
	testing.expect_value(t, rule_severity(&cfg, .React_No_Unstable_Default_Props), Rule_Severity.Warning)
	testing.expect_value(t, rule_severity(&cfg, .React_No_Children_Prop), Rule_Severity.Warning)
	testing.expect_value(t, rule_severity(&cfg, .Ts_No_Floating_Promises), Rule_Severity.Error)
	testing.expect_value(t, rule_severity(&cfg, .Ts_Return_Await), Rule_Severity.Warning)
	testing.expect_value(t, rule_severity(&cfg, .Typos_No_Misspelling), Rule_Severity.Warning)
	testing.expect_value(t, rule_severity(&cfg, .Unused_Unlisted_Dependencies), Rule_Severity.Error)
	testing.expect_value(t, rule_severity(&cfg, .Unused_Unresolved_Imports), Rule_Severity.Error)
	testing.expect_value(t, rule_severity(&cfg, .Unused_Exports), Rule_Severity.Warning)
	testing.expect_value(t, rule_severity(&cfg, .Lint_Unknown_Suppression), Rule_Severity.Warning)
	testing.expect_value(t, rule_severity(&cfg, .Lint_Unused_Suppression), Rule_Severity.Warning)
	testing.expect_value(t, ALL_RULES[.Lint_Unused_Suppression].fixable, Fix_Capability.Safe)

	// Nil config falls back safely to defaults.
	testing.expect_value(t, rule_severity(nil, .No_Undef), Rule_Severity.Error)
	testing.expect(t, rule_enabled(&cfg, .No_Undef))

	// Parse severity strings.
	s_off, ok_off := parse_rule_severity("off")
	testing.expect(t, ok_off && s_off == .Off)
	s_warn, ok_warn := parse_rule_severity("warn")
	testing.expect(t, ok_warn && s_warn == .Warning)
	s_err, ok_err := parse_rule_severity("error")
	testing.expect(t, ok_err && s_err == .Error)
	_, ok_bad := parse_rule_severity("fatal")
	testing.expect(t, !ok_bad)

	// Conversion to diag.Severity.
	_, en_off := to_diag_severity(.Off)
	testing.expect(t, !en_off)
	d_warn, en_warn := to_diag_severity(.Warning)
	testing.expect(t, en_warn && d_warn == .Warning)
	d_err, en_err := to_diag_severity(.Error)
	testing.expect(t, en_err && d_err == .Error)

	opts := default_lint_options()
	testing.expect_value(t, opts.parts, LINT_PARTS_ALL)
	testing.expect(t, !opts.warnings_as_errors)
}

@(test)
test_patterns_levenshtein_and_overrides :: proc(t: ^testing.T) {
	// Valid patterns.
	testing.expect(t, is_valid_rule_pattern("*"))
	testing.expect(t, is_valid_rule_pattern("security/*"))
	testing.expect(t, is_valid_rule_pattern("ts/*"))
	testing.expect(t, is_valid_rule_pattern("html/*"))
	testing.expect(t, is_valid_rule_pattern("css/*"))
	testing.expect(t, is_valid_rule_pattern("svelte/*"))
	testing.expect(t, is_valid_rule_pattern("astro/*"))
	testing.expect(t, is_valid_rule_pattern("react/*"))
	testing.expect_value(t, pattern_required_parts("react/*"), Lint_Domain_Mask{.Rules, .Type_Aware})
	testing.expect(t, is_valid_rule_pattern("perf/*"))
	testing.expect(t, is_valid_rule_pattern("unused/*"))
	testing.expect(t, is_valid_rule_pattern("typos/*"))
	testing.expect(t, is_valid_rule_pattern("plugin/*"))
	testing.expect(t, is_valid_rule_pattern("plugin/my-custom-rule"))
	testing.expect(t, !is_valid_rule_pattern("unknown/*"))
	testing.expect(t, !is_valid_rule_pattern("plugin/"))
	testing.expect(t, !is_valid_rule_pattern("plugin/bad rule"))
	testing.expect(t, !is_valid_rule_pattern(""))

	// Zero-allocation Levenshtein suggestion check (proves zero heap use via panic_allocator).
	{
		prev_alloc := context.allocator
		context.allocator = runtime.panic_allocator()
		defer context.allocator = prev_alloc

		sugg, ok := closest_rule_name("no-undf")
		testing.expect(t, ok)
		testing.expect_value(t, sugg, "no-undef")

		sugg2, ok2 := closest_rule_name("eqeqe")
		testing.expect(t, ok2)
		testing.expect_value(t, sugg2, "eqeqeq")

		sugg3, ok3 := closest_rule_name("ts/await-thenabl")
		testing.expect(t, ok3)
		testing.expect_value(t, sugg3, "ts/await-thenable")

		_, ok_far := closest_rule_name("completely-unrelated-rule-xyz")
		testing.expect(t, !ok_far)

		_, v_sugg, v_ok := validate_rule_name("no-debugr")
		testing.expect(t, !v_ok)
		testing.expect_value(t, v_sugg, "no-debugger")
	}

	// apply_rule_overrides with exact, glob, and typo emitting fixable diag.
	cfg := default_rule_config()
	bag: diag.Diag_Bag
	err := diag.bag_init(&bag, {}, context.allocator)
	testing.expect_value(t, err, mem.Allocator_Error.None)
	defer diag.bag_destroy(&bag)

	overrides := []Rule_Override{
		{pattern = "no-debugger", severity = .Off, span = sp.from_bounds(0, 11)},
		{pattern = "perf/*", severity = .Error, span = sp.from_bounds(12, 18)},
		{pattern = "no-undf", severity = .Warning, span = sp.from_bounds(20, 27)},
	}
	apply_rule_overrides(&cfg, overrides, &bag)

	testing.expect_value(t, rule_severity(&cfg, .No_Debugger), Rule_Severity.Off)
	testing.expect_value(t, rule_severity(&cfg, .Perf_No_Await_In_Loop), Rule_Severity.Error)
	testing.expect_value(t, rule_severity(&cfg, .Perf_No_Delete), Rule_Severity.Error)
	testing.expect_value(t, len(bag.items), 1)
	testing.expect_value(t, bag.items[0].expected, "no-undef")
	edits := diag.diag_fix_edits(&bag.items[0])
	testing.expect_value(t, len(edits), 1)
	testing.expect_value(t, edits[0].replacement, "no-undef")
}

@(test)
test_write_rule_list :: proc(t: ^testing.T) {
	sb := strings.builder_make(context.allocator)
	defer strings.builder_destroy(&sb)

	err := write_rule_list(strings.to_writer(&sb))
	testing.expect_value(t, err, nil)

	out := strings.to_string(sb)
	testing.expect(t, strings.has_prefix(out, "code | rule | domain | default | fix | summary\n"))
	testing.expect(t, strings.contains(out, "X10001 | no-undef | js | error | none |"))
	testing.expect(t, strings.contains(out, "X10018 | throw-new-error | js | error | safe |"))
	testing.expect(t, strings.contains(out, "X12011 | prefer-const | js | warn | safe |"))
	testing.expect(t, strings.contains(out, "X12014 | prefer-node-protocol | js | warn | safe |"))
	testing.expect(t, strings.contains(out, "X12015 | no-useless-promise-resolve-reject | js | warn | none |"))
	testing.expect(t, strings.contains(out, "X12999 | lint/unused-suppression | meta | warn | safe |"))
	testing.expect(t, strings.contains(out, "X14403 | svelte/no-debug-tag | web | warn | safe |"))
	testing.expect(t, strings.contains(out, "X14404 | svelte/no-class-directive | web | warn | none |"))
	testing.expect(t, strings.contains(out, "X14409 | svelte/no-reactive-template-const | web | error | none |"))
	testing.expect(t, strings.contains(out, "X14410 | svelte/require-rune-in-template-let | web | error | none |"))
	testing.expect(t, strings.contains(out, "X14413 | svelte/no-script-context-module | web | warn | safe |"))
	testing.expect(t, strings.contains(out, "X14417 | svelte/no-legacy-options | web | warn | none |"))
	testing.expect(t, strings.contains(out, "X14603 | astro/no-deprecated-astro-glob | web | warn | none |"))
	testing.expect(t, strings.contains(out, "X14604 | astro/no-deprecated-view-transitions | web | warn | safe |"))
	testing.expect(t, strings.contains(out, "X14605 | astro/no-deprecated-zod-import | web | warn | safe |"))
	testing.expect(t, strings.contains(out, "X14606 | astro/no-deprecated-entry-render | web | warn | none |"))
	testing.expect(t, strings.contains(out, "X14607 | astro/no-set-html-directive | web | error | none |"))
	testing.expect(t, strings.contains(out, "X14608 | astro/no-conflict-set-directives | web | error | none |"))
	testing.expect(t, strings.contains(out, "X14801 | react/rules-of-hooks | web | error | none |"))
	testing.expect(t, strings.contains(out, "X14802 | react/jsx-key | web | error | none |"))
	testing.expect(t, strings.contains(out, "X14803 | react/jsx-no-duplicate-props | web | error | none |"))
	testing.expect(t, strings.contains(out, "X14804 | react/no-nested-component-definitions | web | error | none |"))
	testing.expect(t, strings.contains(out, "X14805 | react/no-danger-with-children | web | error | none |"))
	testing.expect(t, strings.contains(out, "X14806 | react/void-dom-elements-no-children | web | error | none |"))
	testing.expect(t, strings.contains(out, "X14807 | react/no-set-state-in-render | web | error | none |"))
	testing.expect(t, strings.contains(out, "X14808 | react/exhaustive-deps | web | warn | none |"))
	testing.expect(t, strings.contains(out, "X14809 | react/no-set-state-in-effect | web | warn | none |"))
	testing.expect(t, strings.contains(out, "X14810 | react/no-refs-during-render | web | warn | none |"))
	testing.expect(t, strings.contains(out, "X14811 | react/no-leaked-conditional-rendering | type-aware | warn | suggestion |"))
	testing.expect(t, strings.contains(out, "X14812 | react/no-array-index-key | web | warn | none |"))
	testing.expect(t, strings.contains(out, "X14813 | react/no-unstable-default-props | web | warn | none |"))
	testing.expect(t, strings.contains(out, "X14814 | react/no-children-prop | web | warn | none |"))
	testing.expect(t, strings.contains(out, "X17008 | unused/unresolved-imports | unused | error | none |"))
	testing.expect(t, strings.contains(out, "X13501 | complexity/max-cognitive | js | warn | none |"))
	testing.expect(t, strings.contains(out, "X13502 | complexity/max-nesting | js | warn | none |"))
	testing.expect(t, strings.contains(out, "X17501 | arch/no-cycles | arch | error | none |"))
	testing.expect(t, strings.contains(out, "X17502 | arch/no-boundary-violation | arch | error | none |"))

	// Header + 113 rule lines = 114 lines.
	lines := strings.count(out, "\n")
	testing.expect_value(t, lines, 114)
}

// ============================================================================
// 2. Suppression Engine Tests
// ============================================================================

@(private = "file")
make_test_sf :: proc(src: string, base_offset: u32 = 0) -> source.Source_File {
	desc := source.descriptor_ts(.Module)
	desc.base_offset = base_offset
	sf, _ := source.from_string(sp.Source_Id(1), "test.ts", src, desc)
	return sf
}

@(test)
test_suppression_fast_path_zero_alloc :: proc(t: ^testing.T) {
	src := "const x = foo();\nconsole.log(x);\n"
	sf := make_test_sf(src)
	cfg := default_rule_config()

	bag: diag.Diag_Bag
	_ = diag.bag_init(&bag, {}, context.allocator)
	defer diag.bag_destroy(&bag)
	diag.bag_push(&bag, diag.Diagnostic{
		span      = sp.from_bounds(10, 13),
		source_id = sf.id,
		code      = DIAG_X_LINT_NO_UNDEF,
		severity  = .Error,
		tag       = "no-undef",
	})

	// Prove zero allocations on fast path using panic_allocator.
	res := apply_suppressions(src, &sf, &bag, LINT_PARTS_ALL, &cfg, nil, runtime.panic_allocator())
	testing.expect_value(t, res.directives_parsed, 0)
	testing.expect_value(t, res.suppressed_count, 0)
	testing.expect_value(t, len(bag.items), 1)
}

@(test)
test_suppression_next_line_and_same_line :: proc(t: ^testing.T) {
	src :=
		"// mimir-lint-disable-next-line no-undef -- legacy global\n" +
		"foo();\n" +
		"debugger; // mimir-lint-disable-line no-debugger\n" +
		"bar();\n"
	sf := make_test_sf(src)
	cfg := default_rule_config()

	bag: diag.Diag_Bag
	_ = diag.bag_init(&bag, {}, context.allocator)
	defer diag.bag_destroy(&bag)

	foo_off := u32(strings.index(src, "foo"))
	dbg_off := u32(strings.index(src, "debugger"))
	bar_off := u32(strings.index(src, "bar"))

	diag.bag_push(&bag, diag.Diagnostic{span = sp.from_bounds(foo_off, foo_off + 3), code = DIAG_X_LINT_NO_UNDEF, severity = .Error})
	diag.bag_push(&bag, diag.Diagnostic{span = sp.from_bounds(dbg_off, dbg_off + 8), code = DIAG_X_LINT_NO_DEBUGGER, severity = .Warning})
	diag.bag_push(&bag, diag.Diagnostic{span = sp.from_bounds(bar_off, bar_off + 3), code = DIAG_X_LINT_NO_UNDEF, severity = .Error})

	res := apply_suppressions(src, &sf, &bag, LINT_PARTS_ALL, &cfg, nil, context.allocator)
	testing.expect_value(t, res.directives_parsed, 2)
	testing.expect_value(t, res.suppressed_count, 2)
	testing.expect_value(t, res.unused_count, 0)
	testing.expect_value(t, res.unknown_count, 0)
	testing.expect_value(t, len(bag.items), 1)
	testing.expect_value(t, bag.items[0].span.start, bar_off)
	testing.expect_value(t, bag.error_count, u32(1))
	testing.expect_value(t, bag.warning_count, u32(0))
}

@(test)
test_suppression_disable_enable_region_and_disable_file :: proc(t: ^testing.T) {
	// Region disable/enable with wildcard disable + selective re-enable.
	src :=
		"/* mimir-lint-disable */\n" +
		"a();\n" +
		"/* mimir-lint-enable no-undef */\n" +
		"b();\n" +
		"debugger;\n" +
		"/* mimir-lint-enable */\n" +
		"debugger;\n"
	sf := make_test_sf(src)
	cfg := default_rule_config()

	bag: diag.Diag_Bag
	_ = diag.bag_init(&bag, {}, context.allocator)
	defer diag.bag_destroy(&bag)

	a_off := u32(strings.index(src, "a();"))
	b_off := u32(strings.index(src, "b();"))
	dbg1_off := u32(strings.index(src, "debugger;"))
	dbg2_off := u32(strings.last_index(src, "debugger;"))

	diag.bag_push(&bag, diag.Diagnostic{span = sp.from_bounds(a_off, a_off + 1), code = DIAG_X_LINT_NO_UNDEF, severity = .Error})
	diag.bag_push(&bag, diag.Diagnostic{span = sp.from_bounds(b_off, b_off + 1), code = DIAG_X_LINT_NO_UNDEF, severity = .Error})
	diag.bag_push(&bag, diag.Diagnostic{span = sp.from_bounds(dbg1_off, dbg1_off + 8), code = DIAG_X_LINT_NO_DEBUGGER, severity = .Warning})
	diag.bag_push(&bag, diag.Diagnostic{span = sp.from_bounds(dbg2_off, dbg2_off + 8), code = DIAG_X_LINT_NO_DEBUGGER, severity = .Warning})

	res := apply_suppressions(src, &sf, &bag, LINT_PARTS_ALL, &cfg, nil, context.allocator)
	testing.expect_value(t, res.suppressed_count, 2) // a() and dbg1
	testing.expect_value(t, len(bag.items), 2)       // b() and dbg2
	testing.expect_value(t, bag.items[0].span.start, b_off)
	testing.expect_value(t, bag.items[1].span.start, dbg2_off)

	// disable-file suppresses matching rules anywhere in the file.
	src_file := "// mimir-lint-disable-file security/*\neval('1');\nfoo();\n"
	sf2 := make_test_sf(src_file)
	diag.bag_reset(&bag)
	eval_off := u32(strings.index(src_file, "eval"))
	foo_off := u32(strings.index(src_file, "foo"))
	diag.bag_push(&bag, diag.Diagnostic{span = sp.from_bounds(eval_off, eval_off + 4), code = DIAG_X_LINT_SECURITY_NO_EVAL, severity = .Error})
	diag.bag_push(&bag, diag.Diagnostic{span = sp.from_bounds(foo_off, foo_off + 3), code = DIAG_X_LINT_NO_UNDEF, severity = .Error})

	res2 := apply_suppressions(src_file, &sf2, &bag, LINT_PARTS_ALL, &cfg, nil, context.allocator)
	testing.expect_value(t, res2.suppressed_count, 1)
	testing.expect_value(t, res2.unused_count, 0)
	testing.expect_value(t, len(bag.items), 1)
	testing.expect_value(t, bag.items[0].code, DIAG_X_LINT_NO_UNDEF)
}

@(test)
test_suppression_html_comments_and_strings_ignored :: proc(t: ^testing.T) {
	// HTML comment suppresses next line even after an apostrophe on an earlier line.
	html_src :=
		"<p>Don't break here</p>\n" +
		"<!-- mimir-lint-disable-next-line html/require-img-alt -->\n" +
		"<img src=\"hero.png\">\n"
	sf_html := make_test_sf(html_src)
	cfg := default_rule_config()

	bag: diag.Diag_Bag
	_ = diag.bag_init(&bag, {}, context.allocator)
	defer diag.bag_destroy(&bag)

	img_off := u32(strings.index(html_src, "<img"))
	diag.bag_push(&bag, diag.Diagnostic{span = sp.from_bounds(img_off, img_off + 20), code = DIAG_X_LINT_HTML_REQUIRE_IMG_ALT, severity = .Warning})

	res_html := apply_suppressions(html_src, &sf_html, &bag, LINT_PARTS_ALL, &cfg, nil, context.allocator)
	testing.expect_value(t, res_html.suppressed_count, 1)
	testing.expect_value(t, len(bag.items), 0)

	// String and template literals containing "mimir-lint-disable" MUST NOT suppress!
	str_src :=
		"const a = \"// mimir-lint-disable-next-line no-undef\";\n" +
		"foo();\n" +
		"const b = `\n// mimir-lint-disable-next-line no-undef\n`;\n" +
		"bar();\n"
	sf_str := make_test_sf(str_src)
	diag.bag_reset(&bag)

	foo_off := u32(strings.index(str_src, "foo"))
	bar_off := u32(strings.index(str_src, "bar"))
	diag.bag_push(&bag, diag.Diagnostic{span = sp.from_bounds(foo_off, foo_off + 3), code = DIAG_X_LINT_NO_UNDEF, severity = .Error})
	diag.bag_push(&bag, diag.Diagnostic{span = sp.from_bounds(bar_off, bar_off + 3), code = DIAG_X_LINT_NO_UNDEF, severity = .Error})

	res_str := apply_suppressions(str_src, &sf_str, &bag, LINT_PARTS_ALL, &cfg, nil, context.allocator)
	testing.expect_value(t, res_str.directives_parsed, 0)
	testing.expect_value(t, res_str.suppressed_count, 0)
	testing.expect_value(t, len(bag.items), 2)
}

@(test)
test_suppression_never_suppresses_parser_semantic_or_typechecker :: proc(t: ^testing.T) {
	src := "// mimir-lint-disable-file\nconst x = ;\n"
	sf := make_test_sf(src)
	cfg := default_rule_config()

	bag: diag.Diag_Bag
	_ = diag.bag_init(&bag, {}, context.allocator)
	defer diag.bag_destroy(&bag)

	line1 := u32(strings.index(src, "const"))
	diag.bag_push(&bag, diag.Diagnostic{span = sp.from_bounds(line1, line1 + 5), code = diag.DIAG_P_UNEXPECTED_TOKEN, severity = .Error})
	diag.bag_push(&bag, diag.Diagnostic{span = sp.from_bounds(line1, line1 + 5), code = diag.DIAG_S_CONST_REASSIGNMENT, severity = .Error})
	diag.bag_push(&bag, diag.Diagnostic{span = sp.from_bounds(line1, line1 + 5), code = diag.DIAG_T_TYPE_NOT_ASSIGNABLE, severity = .Error})
	diag.bag_push(&bag, diag.Diagnostic{span = sp.from_bounds(line1, line1 + 5), code = DIAG_X_LINT_NO_UNDEF, severity = .Error})

	res := apply_suppressions(src, &sf, &bag, LINT_PARTS_ALL, &cfg, nil, context.allocator)
	testing.expect_value(t, res.suppressed_count, 1) // Only X10001 suppressed!
	testing.expect_value(t, len(bag.items), 3)
	testing.expect_value(t, bag.items[0].code, diag.DIAG_P_UNEXPECTED_TOKEN)
	testing.expect_value(t, bag.items[1].code, diag.DIAG_S_CONST_REASSIGNMENT)
	testing.expect_value(t, bag.items[2].code, diag.DIAG_T_TYPE_NOT_ASSIGNABLE)
}

@(test)
test_suppression_unknown_unused_and_active_domain_guard :: proc(t: ^testing.T) {
	// 1. Unknown rule emits X12998 with Levenshtein suggestion and .Suggestion fix.
	src_unk := "// mimir-lint-disable-next-line no-undf\nfoo();\n"
	sf_unk := make_test_sf(src_unk)
	cfg := default_rule_config()

	bag: diag.Diag_Bag
	_ = diag.bag_init(&bag, {}, context.allocator)
	defer diag.bag_destroy(&bag)

	res_unk := apply_suppressions(src_unk, &sf_unk, &bag, LINT_PARTS_ALL, &cfg, nil, context.allocator)
	testing.expect_value(t, res_unk.unknown_count, 1)
	testing.expect_value(t, res_unk.unused_count, 0) // No double-report on unknown-only directive.
	testing.expect_value(t, len(bag.items), 1)
	testing.expect_value(t, bag.items[0].code, DIAG_X_LINT_UNKNOWN_SUPPRESSION)
	testing.expect_value(t, bag.items[0].found, "no-undf")
	testing.expect_value(t, bag.items[0].expected, "no-undef")
	unk_safety, unk_has_fix := diag.diag_fix_safety(&bag.items[0])
	testing.expect(t, unk_has_fix && unk_safety == .Suggestion)

	// 2. Unused suppression emits X12999 with .Safe fix deleting the standalone directive line.
	src_unused := "const a = 1;\n// mimir-lint-disable-next-line no-debugger\nconst b = 2;\n"
	sf_unused := make_test_sf(src_unused)
	diag.bag_reset(&bag)

	res_unused := apply_suppressions(src_unused, &sf_unused, &bag, LINT_PARTS_ALL, &cfg, nil, context.allocator)
	testing.expect_value(t, res_unused.unused_count, 1)
	testing.expect_value(t, len(bag.items), 1)
	testing.expect_value(t, bag.items[0].code, DIAG_X_LINT_UNUSED_SUPPRESSION)
	safety, has_fix := diag.diag_fix_safety(&bag.items[0])
	testing.expect(t, has_fix && safety == .Safe)

	edits := diag.diag_fix_edits(&bag.items[0])
	fixed, fix_err := source.apply_edits(src_unused, edits, context.allocator)
	testing.expect_value(t, fix_err, nil)
	defer delete(fixed, context.allocator)
	testing.expect_value(t, fixed, "const a = 1;\nconst b = 2;\n")

	// 3. Active-domain guard: disabling .Type_Aware suppresses unused-suppression on ts/* rules.
	src_ts := "// mimir-lint-disable-next-line ts/no-floating-promises\nfetch('/api');\n"
	sf_ts := make_test_sf(src_ts)
	diag.bag_reset(&bag)

	parts_no_ts := LINT_PARTS_ALL - {.Type_Aware}
	res_no_ts := apply_suppressions(src_ts, &sf_ts, &bag, parts_no_ts, &cfg, nil, context.allocator)
	testing.expect_value(t, res_no_ts.unused_count, 0)
	testing.expect_value(t, len(bag.items), 0)

	// With .Type_Aware active, it IS reported as unused.
	res_with_ts := apply_suppressions(src_ts, &sf_ts, &bag, LINT_PARTS_ALL, &cfg, nil, context.allocator)
	testing.expect_value(t, res_with_ts.unused_count, 1)
	testing.expect_value(t, len(bag.items), 1)
	testing.expect_value(t, bag.items[0].code, DIAG_X_LINT_UNUSED_SUPPRESSION)

	// 4. Turning off lint/unused-suppression in Rule_Config suppresses X12999 emission.
	cfg_off := default_rule_config()
	cfg_off.severities[.Lint_Unused_Suppression] = .Off
	diag.bag_reset(&bag)
	_ = apply_suppressions(src_unused, &sf_unused, &bag, LINT_PARTS_ALL, &cfg_off, nil, context.allocator)
	testing.expect_value(t, len(bag.items), 0)
}

@(test)
test_suppression_reusable_scratch_arena_and_cloned_bag :: proc(t: ^testing.T) {
	scratch: arena.Arena
	a_err := arena.init(&scratch, {mode = .Growing_VM})
	testing.expect_value(t, a_err, nil)
	defer arena.destroy(&scratch)

	src :=
		"// mimir-lint-disable-next-line no-undef\n" +
		"foo();\n" +
		"// mimir-lint-disable-next-line no-debugger\n" +
		"const x = 1;\n"
	sf := make_test_sf(src)
	cfg := default_rule_config()
	foo_off := u32(strings.index(src, "foo"))

	// Multi-iteration reuse + cloned-strings bag verification under ASan.
	for _ in 0 ..< 4 {
		src_bag: diag.Diag_Bag
		_ = diag.bag_init(&src_bag, {}, context.allocator)
		defer diag.bag_destroy(&src_bag)
		diag.bag_push(&src_bag, diag.Diagnostic{
			span     = sp.from_bounds(foo_off, foo_off + 3),
			code     = DIAG_X_LINT_NO_UNDEF,
			severity = .Error,
			tag      = "no-undef",
		})

		cloned_bag: diag.Diag_Bag
		_ = diag.bag_init(&cloned_bag, {}, context.allocator)
		defer diag.bag_destroy(&cloned_bag)
		_ = diag.bag_merge_cloned(&cloned_bag, &src_bag)

		res := apply_suppressions(src, &sf, &cloned_bag, LINT_PARTS_ALL, &cfg, &scratch, context.allocator)
		testing.expect_value(t, res.suppressed_count, 1)
		testing.expect_value(t, res.unused_count, 1)
		testing.expect_value(t, len(cloned_bag.items), 1)
		testing.expect_value(t, cloned_bag.items[0].code, DIAG_X_LINT_UNUSED_SUPPRESSION)
		testing.expect_value(t, arena.total_used(&scratch), uint(0))
	}
}

// ============================================================================
// 3. Auto-Fix Engine Tests
// ============================================================================

@(test)
test_collect_applicable_edits_safety_and_atomic_overlap :: proc(t: ^testing.T) {
	// Build diagnostics: Safe, Suggestion, Dangerous, and an overlapping multi-edit fix.
	d_safe := diag.Diagnostic{code = DIAG_X_LINT_NO_DEBUGGER, severity = .Warning}
	diag.diag_set_fix(&d_safe, diag.Fix_Edit{span = sp.from_bounds(0, 9), replacement = ""}, .Safe)

	d_sugg := diag.Diagnostic{code = DIAG_X_LINT_EQEQEQ, severity = .Warning}
	diag.diag_set_fix(&d_sugg, diag.Fix_Edit{span = sp.from_bounds(10, 12), replacement = "==="}, .Suggestion)

	d_danger := diag.Diagnostic{code = DIAG_X_LINT_NO_VAR, severity = .Warning}
	diag.diag_set_fix(&d_danger, diag.Fix_Edit{span = sp.from_bounds(20, 23), replacement = "let"}, .Dangerous)

	// Multi-edit fix where edit #1 overlaps d_safe [0, 9) and edit #2 is disjoint [30, 35).
	// Atomic rejection MUST reject BOTH edits of d_multi!
	multi_edits := []diag.Fix_Edit{
		{span = sp.from_bounds(5, 10), replacement = "X"},
		{span = sp.from_bounds(30, 35), replacement = "Y"},
	}
	d_multi := diag.Diagnostic{code = DIAG_X_LINT_NO_SELF_ASSIGN, severity = .Error}
	diag.diag_set_fixes(&d_multi, multi_edits, .Safe)

	diags := []diag.Diagnostic{d_multi, d_danger, d_sugg, d_safe}

	// .Safe_Only skips Suggestion, Dangerous, and overlapping multi-edit fix.
	safe_edits := collect_applicable_edits(diags, .Safe_Only, context.allocator, 100)
	defer delete(safe_edits, context.allocator)
	testing.expect_value(t, len(safe_edits), 1)
	testing.expect_value(t, safe_edits[0].span, sp.from_bounds(0, 9))

	// .Include_Suggestions accepts Safe + Suggestion, skips Dangerous and overlapping multi-edit.
	all_edits := collect_applicable_edits(diags, .Include_Suggestions, context.allocator, 100)
	defer delete(all_edits, context.allocator)
	testing.expect_value(t, len(all_edits), 2)
	testing.expect_value(t, all_edits[0].span, sp.from_bounds(0, 9))
	testing.expect_value(t, all_edits[1].span, sp.from_bounds(10, 12))
}

@(test)
test_fix_loop_multipass_convergence :: proc(t: ^testing.T) {
	// Pass 1 removes "debugger;\n" revealing an unused suppression comment,
	// Pass 2 removes the now-unused suppression comment.
	cb :: proc(src: string, _: rawptr, bag: ^diag.Diag_Bag) -> int {
		if idx := strings.index(src, "debugger;\n"); idx >= 0 {
			d := diag.Diagnostic{
				span     = sp.from_bounds(u32(idx), u32(idx + len("debugger;\n"))),
				code     = DIAG_X_LINT_NO_DEBUGGER,
				severity = .Warning,
			}
			diag.diag_set_fix(&d, diag.Fix_Edit{span = d.span, replacement = ""}, .Safe)
			diag.bag_push(bag, d)
			return 0
		}
		if idx := strings.index(src, "// unused\n"); idx >= 0 {
			d := diag.Diagnostic{
				span     = sp.from_bounds(u32(idx), u32(idx + len("// unused\n"))),
				code     = DIAG_X_LINT_UNUSED_SUPPRESSION,
				severity = .Warning,
			}
			diag.diag_set_fix(&d, diag.Fix_Edit{span = d.span, replacement = ""}, .Safe)
			diag.bag_push(bag, d)
		}
		return 0
	}

	scratch: arena.Arena
	_ = arena.init(&scratch, {mode = .Growing_VM})
	defer arena.destroy(&scratch)

	initial := "// unused\ndebugger;\nconst x = 1;\n"
	res := run_fix_loop(initial, .Safe_Only, cb, nil, context.allocator, &scratch)
	defer if res.changed {
		delete(res.output, context.allocator)
	}

	testing.expect(t, res.changed)
	testing.expect_value(t, res.passes_run, 2)
	testing.expect_value(t, res.edits_applied, 2)
	testing.expect(t, !res.stopped_on_cycle)
	testing.expect(t, !res.stopped_on_syntax_regression)
	testing.expect_value(t, res.output, "const x = 1;\n")
	testing.expect_value(t, arena.total_used(&scratch), uint(0))
}

@(test)
test_fix_loop_cycle_detection :: proc(t: ^testing.T) {
	// Oscillating A <-> B rule must be detected and halted without looping forever.
	cb :: proc(src: string, _: rawptr, bag: ^diag.Diag_Bag) -> int {
		if src == "const a = 1;" {
			d := diag.Diagnostic{span = sp.from_bounds(6, 7), code = DIAG_X_LINT_NO_VAR, severity = .Warning}
			diag.diag_set_fix(&d, diag.Fix_Edit{span = d.span, replacement = "b"}, .Safe)
			diag.bag_push(bag, d)
		} else if src == "const b = 1;" {
			d := diag.Diagnostic{span = sp.from_bounds(6, 7), code = DIAG_X_LINT_NO_VAR, severity = .Warning}
			diag.diag_set_fix(&d, diag.Fix_Edit{span = d.span, replacement = "a"}, .Safe)
			diag.bag_push(bag, d)
		}
		return 0
	}

	res := run_fix_loop("const a = 1;", .Safe_Only, cb, nil, context.allocator)
	defer if res.changed {
		delete(res.output, context.allocator)
	}

	testing.expect(t, res.changed)
	testing.expect(t, res.stopped_on_cycle)
	testing.expect(t, !res.stopped_on_syntax_regression)
	testing.expect_value(t, res.passes_run, 1)
	testing.expect_value(t, res.output, "const b = 1;")
}

@(test)
test_fix_loop_syntax_regression_rollback :: proc(t: ^testing.T) {
	// Pass 1 emits a broken fix that introduces a syntax error -> must roll back cleanly.
	cb_pass1_broken :: proc(src: string, _: rawptr, bag: ^diag.Diag_Bag) -> int {
		if strings.contains(src, "BROKEN") {
			return 1
		}
		d := diag.Diagnostic{span = sp.from_bounds(0, 3), code = DIAG_X_LINT_NO_VAR, severity = .Warning}
		diag.diag_set_fix(&d, diag.Fix_Edit{span = d.span, replacement = "BROKEN"}, .Safe)
		diag.bag_push(bag, d)
		return 0
	}

	initial := "var x = 1;"
	res := run_fix_loop(initial, .Safe_Only, cb_pass1_broken, nil, context.allocator)
	testing.expect(t, !res.changed)
	testing.expect(t, res.stopped_on_syntax_regression)
	testing.expect(t, !res.stopped_on_cycle)
	testing.expect_value(t, res.passes_run, 0)
	testing.expect_value(t, res.edits_applied, 0)
	testing.expect_value(t, res.output, initial)

	// Pass 1 succeeds cleanly, Pass 2 introduces a syntax error -> keeps Pass 1 output.
	cb_pass2_broken :: proc(src: string, _: rawptr, bag: ^diag.Diag_Bag) -> int {
		if strings.contains(src, "BROKEN") {
			return 1
		}
		if strings.has_prefix(src, "var ") {
			d := diag.Diagnostic{span = sp.from_bounds(0, 3), code = DIAG_X_LINT_NO_VAR, severity = .Warning}
			diag.diag_set_fix(&d, diag.Fix_Edit{span = d.span, replacement = "let"}, .Safe)
			diag.bag_push(bag, d)
		} else if strings.has_prefix(src, "let ") {
			d := diag.Diagnostic{span = sp.from_bounds(0, 3), code = DIAG_X_LINT_NO_VAR, severity = .Warning}
			diag.diag_set_fix(&d, diag.Fix_Edit{span = d.span, replacement = "BROKEN"}, .Safe)
			diag.bag_push(bag, d)
		}
		return 0
	}

	res2 := run_fix_loop(initial, .Safe_Only, cb_pass2_broken, nil, context.allocator)
	defer if res2.changed {
		delete(res2.output, context.allocator)
	}
	testing.expect(t, res2.changed)
	testing.expect(t, res2.stopped_on_syntax_regression)
	testing.expect_value(t, res2.passes_run, 1)
	testing.expect_value(t, res2.edits_applied, 1)
	testing.expect_value(t, res2.output, "let x = 1;")
}

@(test)
test_suppression_embedded_offset_plugin_and_partial_unused :: proc(t: ^testing.T) {
	base :: u32(100)
	src :=
		"const x = 1; // mimir-lint-disable-line no-debugger\r\n" +
		"// mimir-lint-disable-next-line no-undef, no-var\r\n" +
		"foo();\r\n" +
		"// mimir-lint-disable-next-line plugin/my-rule\r\n" +
		"bar();\r\n"
	sf := make_test_sf(src, base)
	cfg := default_rule_config()

	bag: diag.Diag_Bag
	_ = diag.bag_init(&bag, {}, context.allocator)
	defer diag.bag_destroy(&bag)

	foo_off := base + u32(strings.index(src, "foo"))
	bar_off := base + u32(strings.index(src, "bar"))
	diag.bag_push(&bag, diag.Diagnostic{
		span      = sp.from_bounds(foo_off, foo_off + 3),
		source_id = sf.id,
		code      = DIAG_X_LINT_NO_UNDEF,
		severity  = .Error,
		tag       = "no-undef",
	})
	diag.bag_push(&bag, diag.Diagnostic{
		span      = sp.from_bounds(bar_off, bar_off + 3),
		source_id = sf.id,
		code      = DIAG_X_LINT_PLUGIN_DEFAULT,
		severity  = .Warning,
		tag       = "plugin/my-rule",
	})

	res := apply_suppressions(src, &sf, &bag, LINT_PARTS_ALL, &cfg, nil, context.allocator)
	testing.expect_value(t, res.suppressed_count, 2)
	testing.expect_value(t, res.unused_count, 2) // inline no-debugger + partial no-var
	testing.expect_value(t, len(bag.items), 2)

	// First unused diagnostic is the inline trailing comment -> safe fix strips trailing comment only.
	testing.expect_value(t, bag.items[0].code, DIAG_X_LINT_UNUSED_SUPPRESSION)
	inline_edits := diag.diag_fix_edits(&bag.items[0])
	testing.expect_value(t, len(inline_edits), 1)
	fixed, f_err := source.apply_edits(src, inline_edits, context.allocator, base)
	testing.expect_value(t, f_err, nil)
	defer delete(fixed, context.allocator)
	testing.expect(t, strings.has_prefix(fixed, "const x = 1;\r\n"))

	// Second unused diagnostic is the unused rule token "no-var" on the partially-used directive (no destructive whole-line delete).
	testing.expect_value(t, bag.items[1].code, DIAG_X_LINT_UNUSED_SUPPRESSION)
	testing.expect_value(t, bag.items[1].found, "no-var")
	testing.expect_value(t, diag.diag_fix_count(&bag.items[1]), 0)
}

@(test)
test_fix_oob_zero_width_conflicts_and_scratch_aliasing :: proc(t: ^testing.T) {
	// Duplicate zero-width insertions at offset 5 conflict; out-of-bounds edit rejected.
	d_ins1 := diag.Diagnostic{code = DIAG_X_LINT_NO_DEBUGGER, severity = .Warning}
	diag.diag_set_fix(&d_ins1, diag.Fix_Edit{span = sp.empty_at(5), replacement = "A"}, .Safe)

	d_ins2 := diag.Diagnostic{code = DIAG_X_LINT_NO_DEBUGGER, severity = .Warning}
	diag.diag_set_fix(&d_ins2, diag.Fix_Edit{span = sp.empty_at(5), replacement = "B"}, .Safe)

	d_oob := diag.Diagnostic{code = DIAG_X_LINT_NO_DEBUGGER, severity = .Warning}
	diag.diag_set_fix(&d_oob, diag.Fix_Edit{span = sp.from_bounds(0, 999), replacement = ""}, .Safe)

	diags := []diag.Diagnostic{d_ins1, d_ins2, d_oob}
	edits := collect_applicable_edits(diags, .Safe_Only, context.allocator, 20)
	defer delete(edits, context.allocator)
	testing.expect_value(t, len(edits), 1)
	testing.expect_value(t, edits[0].replacement, "A")

	// P11 aliasing test: passing the same arena as both alloc and scratch_arena must NOT rewind output!
	a: arena.Arena
	_ = arena.init(&a, {mode = .Growing_VM})
	defer arena.destroy(&a)

	cb :: proc(src: string, _: rawptr, bag: ^diag.Diag_Bag) -> int {
		if idx := strings.index(src, "debugger;"); idx >= 0 {
			d := diag.Diagnostic{span = sp.from_bounds(u32(idx), u32(idx + 9)), code = DIAG_X_LINT_NO_DEBUGGER, severity = .Warning}
			diag.diag_set_fix(&d, diag.Fix_Edit{span = d.span, replacement = ""}, .Safe)
			diag.bag_push(bag, d)
		}
		return 0
	}

	res := run_fix_loop("debugger;const ok = 1;", .Safe_Only, cb, nil, arena.allocator(&a), &a)
	testing.expect(t, res.changed)
	testing.expect_value(t, res.output, "const ok = 1;")
}

@(test)
test_redteam_suppressions_empty_malformed_utf8_crlf_and_leading_block :: proc(t: ^testing.T) {
	cfg := default_rule_config()

	// 1. Empty 0-byte file: fast path returns empty result without panic or leak.
	{
		sf := make_test_sf("")
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, context.allocator)
		defer diag.bag_destroy(&bag)
		res := apply_suppressions("", &sf, &bag, LINT_PARTS_ALL, &cfg, nil, context.allocator)
		testing.expect_value(t, res.directives_parsed, 0)
		testing.expect_value(t, len(bag.items), 0)
	}

	// 2. Malformed UTF-8 bytes before directive + CRLF line endings: must NOT panic and must suppress cleanly.
	{
		bad_utf8 := "\xff\xfe// mimir-lint-disable-next-line no-debugger\r\ndebugger;\r\n"
		sf := make_test_sf(bad_utf8)
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, context.allocator)
		defer diag.bag_destroy(&bag)
		dbg_off := u32(strings.index(bad_utf8, "debugger;"))
		diag.bag_push(&bag, diag.Diagnostic{
			span      = sp.from_bounds(dbg_off, dbg_off + 9),
			source_id = sf.id,
			code      = DIAG_X_LINT_NO_DEBUGGER,
			severity  = .Error,
			tag       = "no-debugger",
		})
		res := apply_suppressions(bad_utf8, &sf, &bag, LINT_PARTS_ALL, &cfg, nil, context.allocator)
		testing.expect_value(t, res.suppressed_count, 1)
		testing.expect_value(t, res.unused_count, 0)
		testing.expect_value(t, len(bag.items), 0)
	}

	// 3. CRLF X12999 deletion: standalone line deletes cleanly WITH `\r\n`,
	//    and leading-on-line block comment preserves indentation!
	{
		src :=
			"// mimir-lint-disable-next-line no-debugger\r\n" +
			"const a = 1;\r\n" +
			"    /* mimir-lint-disable-line no-debugger */ const b = 2;\r\n"
		sf := make_test_sf(src)
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, context.allocator)
		defer diag.bag_destroy(&bag)

		res := apply_suppressions(src, &sf, &bag, LINT_PARTS_ALL, &cfg, nil, context.allocator)
		testing.expect_value(t, res.unused_count, 2)
		testing.expect_value(t, len(bag.items), 2)

		edits := collect_applicable_edits(bag.items[:], .Safe_Only, context.allocator, u32(len(src)))
		defer delete(edits, context.allocator)
		testing.expect_value(t, len(edits), 2)

		fixed, ferr := source.apply_edits(src, edits, context.allocator)
		testing.expect_value(t, ferr, nil)
		defer delete(fixed, context.allocator)
		testing.expect_value(t, fixed, "const a = 1;\r\n    const b = 2;\r\n")
	}

	// 4. `run_fix_loop` on 0-byte empty file AND fix that empties entire file must NOT crash `XXH3_64`!
	{
		noop_cb :: proc(src: string, _: rawptr, bag: ^diag.Diag_Bag) -> int {
			_ = src
			_ = bag
			return 0
		}
		empty_res := run_fix_loop("", .Safe_Only, noop_cb, nil, context.allocator)
		testing.expect(t, !empty_res.changed)
		testing.expect_value(t, empty_res.output, "")

		delete_all_cb :: proc(src: string, _: rawptr, bag: ^diag.Diag_Bag) -> int {
			if src == "debugger;" {
				d := diag.Diagnostic{span = sp.from_bounds(0, 9), code = DIAG_X_LINT_NO_DEBUGGER, severity = .Error}
				diag.diag_set_fix(&d, diag.Fix_Edit{span = d.span, replacement = ""}, .Safe)
				diag.bag_push(bag, d)
			}
			return 0
		}
		del_res := run_fix_loop("debugger;", .Safe_Only, delete_all_cb, nil, context.allocator)
		defer if del_res.changed && len(del_res.output) > 0 {
			delete(del_res.output, context.allocator)
		}
		testing.expect(t, del_res.changed)
		testing.expect_value(t, del_res.output, "")
	}
}

@(test)
test_suppression_jsx_astro_containers_token_fusion_regex_and_markup :: proc(t: ^testing.T) {
	cfg := default_rule_config()

	// 1. TSX `{/* mimir-lint-disable-next-line ... */}` safe delete removes the entire container
	//    (never leaves illegal `{}`), while JS `function f() { /* ... */ }` preserves `{}`!
	{
		tsx_src :=
			"export function App() {\n" +
			"  function noop() { /* mimir-lint-disable-line no-debugger */ }\n" +
			"  return (\n" +
			"    <div>\n" +
			"      {/* mimir-lint-disable-next-line no-debugger */}\n" +
			"      <span>hi</span>{/* mimir-lint-disable-line no-debugger */}\n" +
			"    </div>\n" +
			"  );\n" +
			"}\n"
		desc := source.descriptor_ts(.Module)
		desc.host = .JSX
		desc.features += {.JSX}
		sf, _ := source.from_string(sp.Source_Id(1), "App.tsx", tsx_src, desc)
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, context.allocator)
		defer diag.bag_destroy(&bag)

		res := apply_suppressions(tsx_src, &sf, &bag, LINT_PARTS_ALL, &cfg, nil, context.allocator)
		testing.expect_value(t, res.unused_count, 3)

		edits := collect_applicable_edits(bag.items[:], .Safe_Only, context.allocator, u32(len(tsx_src)), 0, tsx_src)
		defer delete(edits, context.allocator)
		fixed, ferr := source.apply_edits(tsx_src, edits, context.allocator)
		testing.expect_value(t, ferr, nil)
		defer delete(fixed, context.allocator)
		testing.expect_value(
			t,
			fixed,
			"export function App() {\n" +
			"  function noop() { }\n" +
			"  return (\n" +
			"    <div>\n" +
			"      <span>hi</span>\n" +
			"    </div>\n" +
			"  );\n" +
			"}\n",
		)
	}

	// 2. Astro `{/* mimir-lint-disable-next-line ... */}` safe delete removes entire container cleanly.
	{
		astro_src :=
			"---\n" +
			"const x = 1;\n" +
			"---\n" +
			"<div>\n" +
			"  {/* mimir-lint-disable-next-line html/require-img-alt */}\n" +
			"  <p>{x}</p>\n" +
			"</div>\n"
		sf, _ := source.from_string(sp.Source_Id(2), "Page.astro", astro_src, {})
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, context.allocator)
		defer diag.bag_destroy(&bag)

		res := apply_suppressions(astro_src, &sf, &bag, LINT_PARTS_ALL, &cfg, nil, context.allocator)
		testing.expect_value(t, res.unused_count, 1)

		edits := collect_applicable_edits(bag.items[:], .Safe_Only, context.allocator, u32(len(astro_src)), 0, astro_src)
		defer delete(edits, context.allocator)
		fixed, ferr := source.apply_edits(astro_src, edits, context.allocator)
		testing.expect_value(t, ferr, nil)
		defer delete(fixed, context.allocator)
		testing.expect_value(
			t,
			fixed,
			"---\n" +
			"const x = 1;\n" +
			"---\n" +
			"<div>\n" +
			"  <p>{x}</p>\n" +
			"</div>\n",
		)
	}

	// 3. Embedded `/* ... */` token-fusion guard: `return /* ... */value;` -> `return value;` and `a-/* ... */-b` -> `a- -b`.
	{
		src :=
			"function f(value: number) {\n" +
			"  return /* mimir-lint-disable-line no-debugger */value;\n" +
			"}\n" +
			"const y = a-/* mimir-lint-disable-line no-debugger */-b;\n"
		sf := make_test_sf(src)
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, context.allocator)
		defer diag.bag_destroy(&bag)

		res := apply_suppressions(src, &sf, &bag, LINT_PARTS_ALL, &cfg, nil, context.allocator)
		testing.expect_value(t, res.unused_count, 2)

		edits := collect_applicable_edits(bag.items[:], .Safe_Only, context.allocator, u32(len(src)), 0, src)
		defer delete(edits, context.allocator)
		fixed, ferr := source.apply_edits(src, edits, context.allocator)
		testing.expect_value(t, ferr, nil)
		defer delete(fixed, context.allocator)
		testing.expect_value(
			t,
			fixed,
			"function f(value: number) {\n" +
			"  return value;\n" +
			"}\n" +
			"const y = a- -b;\n",
		)
	}

	// 4. JS regex literals `/\`/` and `/'/` MUST NOT enter template/string scanning and swallow suppressions!
	{
		src :=
			"const r1 = /\\`/;\n" +
			"// mimir-lint-disable-next-line no-debugger\n" +
			"debugger;\n" +
			"const r2 = /'/; // mimir-lint-disable-line no-debugger\n" +
			"debugger;\n"
		sf := make_test_sf(src)
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, context.allocator)
		defer diag.bag_destroy(&bag)

		dbg1 := u32(strings.index(src, "debugger;"))
		r2_line := u32(strings.index(src, "const r2"))
		diag.bag_push(&bag, diag.Diagnostic{span = sp.from_bounds(dbg1, dbg1 + 9), code = DIAG_X_LINT_NO_DEBUGGER, severity = .Warning})
		diag.bag_push(&bag, diag.Diagnostic{span = sp.from_bounds(r2_line, r2_line + 8), code = DIAG_X_LINT_NO_DEBUGGER, severity = .Warning})

		res := apply_suppressions(src, &sf, &bag, LINT_PARTS_ALL, &cfg, nil, context.allocator)
		testing.expect_value(t, res.directives_parsed, 2)
		testing.expect_value(t, res.suppressed_count, 2)
		testing.expect_value(t, res.unused_count, 0)
		testing.expect_value(t, len(bag.items), 0)
	}

	// 5. HTML/Markup prose apostrophes and backticks on the SAME line MUST NOT swallow `<!-- ... -->`!
	{
		html_src := "<p>Don't touch `code` <!-- mimir-lint-disable-line html/require-img-alt --><img src=\"x.png\"></p>\n"
		sf, _ := source.from_string(sp.Source_Id(3), "index.html", html_src, {})
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {}, context.allocator)
		defer diag.bag_destroy(&bag)

		img_off := u32(strings.index(html_src, "<img"))
		diag.bag_push(&bag, diag.Diagnostic{span = sp.from_bounds(img_off, img_off + 17), code = DIAG_X_LINT_HTML_REQUIRE_IMG_ALT, severity = .Warning})

		res := apply_suppressions(html_src, &sf, &bag, LINT_PARTS_ALL, &cfg, nil, context.allocator)
		testing.expect_value(t, res.directives_parsed, 1)
		testing.expect_value(t, res.suppressed_count, 1)
		testing.expect_value(t, res.unused_count, 0)
		testing.expect_value(t, len(bag.items), 0)
	}

	// 6. `collect_applicable_edits` with `src` rejects edits whose start/end lands on a UTF-8 continuation byte!
	{
		// "café" -> 'c'(0) 'a'(1) 'f'(2) 0xC3(3) 0xA9(4); offset 4 is a continuation byte!
		utf8_src := "café"
		d_bad_start := diag.Diagnostic{span = sp.from_bounds(0, 5), code = DIAG_X_LINT_NO_DEBUGGER, severity = .Warning}
		diag.diag_set_fix(&d_bad_start, diag.Fix_Edit{span = sp.from_bounds(4, 5), replacement = "e"}, .Safe)
		d_bad_end := diag.Diagnostic{span = sp.from_bounds(0, 5), code = DIAG_X_LINT_NO_DEBUGGER, severity = .Warning}
		diag.diag_set_fix(&d_bad_end, diag.Fix_Edit{span = sp.from_bounds(3, 4), replacement = "e"}, .Safe)
		d_good := diag.Diagnostic{span = sp.from_bounds(0, 5), code = DIAG_X_LINT_NO_DEBUGGER, severity = .Warning}
		diag.diag_set_fix(&d_good, diag.Fix_Edit{span = sp.from_bounds(3, 5), replacement = "e"}, .Safe)

		diags := [?]diag.Diagnostic{d_bad_start, d_bad_end, d_good}
		edits := collect_applicable_edits(diags[:], .Safe_Only, context.allocator, u32(len(utf8_src)), 0, utf8_src)
		defer delete(edits, context.allocator)
		testing.expect_value(t, len(edits), 1)
		if len(edits) == 1 {
			testing.expect_value(t, edits[0].span, sp.from_bounds(3, 5))
		}
	}
}

@(test)
test_redteam_suppression_tsx_and_astro_structural_invariants :: proc(t: ^testing.T) {
	cfg := default_rule_config()

	tsx_desc := source.descriptor_ts(.Module)
	tsx_desc.host = .JSX
	tsx_desc.features += {.JSX}

	// 1. BLOCKER 1: Real JS/TS `{ ... }` braces in `.tsx` MUST NEVER be deleted!
	{
		tsx_src :=
			"import { /* mimir-lint-disable-line no-debugger */ } from \"react\";\n" +
			"const { /* mimir-lint-disable-line no-debugger */ } = obj;\n" +
			"function noop1(): void { /* mimir-lint-disable-line no-debugger */ }\n" +
			"function noop2(): Array<string> { /* mimir-lint-disable-line no-debugger */ }\n" +
			"class Foo {\n" +
			"  static { /* mimir-lint-disable-line no-debugger */ }\n" +
			"}\n" +
			"class Empty { /* mimir-lint-disable-line no-debugger */ }\n" +
			"interface Props { /* mimir-lint-disable-line no-debugger */ }\n" +
			"try { run(); } catch { /* mimir-lint-disable-line no-debugger */ }\n" +
			"declare module \"foo\" { /* mimir-lint-disable-line no-debugger */ }\n"
		sf, _ := source.from_string(sp.Source_Id(10), "Guards.tsx", tsx_src, tsx_desc)
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {unlimited = true}, context.allocator)
		defer diag.bag_destroy(&bag)

		res := apply_suppressions(tsx_src, &sf, &bag, LINT_PARTS_ALL, &cfg, nil, context.allocator)
		testing.expect_value(t, res.unused_count, 9)

		edits := collect_applicable_edits(bag.items[:], .Safe_Only, context.allocator, u32(len(tsx_src)), 0, tsx_src)
		defer delete(edits, context.allocator)
		fixed, ferr := source.apply_edits(tsx_src, edits, context.allocator)
		testing.expect_value(t, ferr, nil)
		defer delete(fixed, context.allocator)
		testing.expect_value(
			t,
			fixed,
			"import { } from \"react\";\n" +
			"const { } = obj;\n" +
			"function noop1(): void { }\n" +
			"function noop2(): Array<string> { }\n" +
			"class Foo {\n" +
			"  static { }\n" +
			"}\n" +
			"class Empty { }\n" +
			"interface Props { }\n" +
			"try { run(); } catch { }\n" +
			"declare module \"foo\" { }\n",
		)
	}

	// 2. BLOCKER 3: `<Input value={x}/>{/* ... */}`, JSX text backticks (`Press \` to open`),
	//    and JSX text apostrophes (`Don't {/* ... */}`) MUST work cleanly!
	{
		tsx_src :=
			"export const View = () => (\n" +
			"  <div>\n" +
			"    <Input value={x}/>{/* mimir-lint-disable-line no-debugger */}\n" +
			"    <p>Press ` to open</p>\n" +
			"    <p>Don't {/* mimir-lint-disable-line no-debugger */}</p>\n" +
			"  </div>\n" +
			");\n"
		sf, _ := source.from_string(sp.Source_Id(11), "View.tsx", tsx_src, tsx_desc)
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {unlimited = true}, context.allocator)
		defer diag.bag_destroy(&bag)

		res := apply_suppressions(tsx_src, &sf, &bag, LINT_PARTS_ALL, &cfg, nil, context.allocator)
		testing.expect_value(t, res.directives_parsed, 2)
		testing.expect_value(t, res.unused_count, 2)

		edits := collect_applicable_edits(bag.items[:], .Safe_Only, context.allocator, u32(len(tsx_src)), 0, tsx_src)
		defer delete(edits, context.allocator)
		fixed, ferr := source.apply_edits(tsx_src, edits, context.allocator)
		testing.expect_value(t, ferr, nil)
		defer delete(fixed, context.allocator)
		testing.expect_value(
			t,
			fixed,
			"export const View = () => (\n" +
			"  <div>\n" +
			"    <Input value={x}/>\n" +
			"    <p>Press ` to open</p>\n" +
			"    <p>Don't</p>\n" +
			"  </div>\n" +
			");\n",
		)
	}

	// 3. BLOCKER 2 & MINOR 1: Astro template `{items.map(() => { /* ... */ })}` preserves inner JS braces,
	//    `<div>{"/* ... */"}</div>` and `<p>Use /* ... */ in CSS</p>` are ignored, AND frontmatter
	//    template literal containing `\n---\n` + leading `<!-- ... -->` before `---` do NOT break frontmatter!
	{
		astro_src :=
			"<!-- header comment -->\n" +
			"---\n" +
			"const md = `\n---\n`;\n" +
			"// mimir-lint-disable-next-line no-debugger\n" +
			"debugger;\n" +
			"---\n" +
			"<div>{\"/* mimir-lint-disable-line no-debugger */\"}</div>\n" +
			"<p>Use /* mimir-lint-disable-next-line no-debugger */ in CSS</p>\n" +
			"{items.map(() => { /* mimir-lint-disable-line no-debugger */ })}\n" +
			"{/* mimir-lint-disable-next-line no-debugger */}\n" +
			"<span>ok</span>\n"
		sf, _ := source.from_string(sp.Source_Id(12), "Complex.astro", astro_src, {})
		bag: diag.Diag_Bag
		_ = diag.bag_init(&bag, {unlimited = true}, context.allocator)
		defer diag.bag_destroy(&bag)

		dbg_off := u32(strings.index(astro_src, "debugger;"))
		diag.bag_push(&bag, diag.Diagnostic{span = sp.from_bounds(dbg_off, dbg_off + 9), code = DIAG_X_LINT_NO_DEBUGGER, severity = .Warning})

		res := apply_suppressions(astro_src, &sf, &bag, LINT_PARTS_ALL, &cfg, nil, context.allocator)
		// 3 real directives: frontmatter `// ...` (used), map inner `/* ... */` (unused), template `{/* ... */}` (unused).
		// String `{"/* ... */"}` and prose `<p>Use /* ... */ in CSS</p>` MUST be ignored!
		testing.expect_value(t, res.directives_parsed, 3)
		testing.expect_value(t, res.suppressed_count, 1)
		testing.expect_value(t, res.unused_count, 2)

		edits := collect_applicable_edits(bag.items[:], .Safe_Only, context.allocator, u32(len(astro_src)), 0, astro_src)
		defer delete(edits, context.allocator)
		fixed, ferr := source.apply_edits(astro_src, edits, context.allocator)
		testing.expect_value(t, ferr, nil)
		defer delete(fixed, context.allocator)
		testing.expect_value(
			t,
			fixed,
			"<!-- header comment -->\n" +
			"---\n" +
			"const md = `\n---\n`;\n" +
			"// mimir-lint-disable-next-line no-debugger\n" +
			"debugger;\n" +
			"---\n" +
			"<div>{\"/* mimir-lint-disable-line no-debugger */\"}</div>\n" +
			"<p>Use /* mimir-lint-disable-next-line no-debugger */ in CSS</p>\n" +
			"{items.map(() => { })}\n" +
			"<span>ok</span>\n",
		)
	}
}
