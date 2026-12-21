#+vet explicit-allocators
package fmt_js

import "core:log"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "mimir:arena"
import "mimir:diag"
import "mimir:source"
import sp "mimir:span"
import ir "mimir_fmt:ir"

@(private = "file")
_DEFAULT_IMPORT_ORDER_TOML :: `
sort_specifiers = true
blank_lines_between_groups = true
type_imports = "separate-after"

[[group]]
name = "builtins"
patterns = ["node:*"]

[[group]]
name = "external"
patterns = ["*"]

[[group]]
name = "framework"
patterns = ["$app/*", "$env/*", "$lib/*", "$service-worker", "astro:*", "virtual:*"]

[[group]]
name = "alias"
patterns = ["@/*", "~/*"]

[[group]]
name = "parent"
patterns = ["../*", ".."]

[[group]]
name = "sibling"
patterns = ["./*", "."]
`

@(private = "file")
_must_parse_import_order :: proc(t: ^testing.T, toml_src: string, loc := #caller_location) -> Import_Order_Config {
	alloc := context.allocator
	cfg, bag, sf, ok := parse_import_order("import-order.toml", toml_src, alloc)
	defer diag.bag_destroy(&bag)
	defer source.destroy(&sf)
	if !ok || bag.error_count != 0 {
		for d in bag.items {
			log.errorf("unexpected parse_import_order diag: code=%v tag=%s found=%q expected=%q hint=%s",
				d.code, d.tag, d.found, d.expected, d.hint)
		}
		testing.expect(t, false, "expected valid import-order.toml", loc = loc)
	}
	return cfg
}

@(private = "file")
_assert_sorted_eq_and_idempotent :: proc(
	t: ^testing.T,
	src: string,
	expected: string,
	desc: source.Source_Descriptor,
	cfg: ^Import_Order_Config,
	base_opts: ir.Format_Options = ir.DEFAULT_FORMAT_OPTIONS,
	label: string = "",
	loc := #caller_location,
) {
	alloc := context.allocator
	diags: diag.Diag_Bag
	_ = diag.bag_init(&diags, {}, alloc)
	defer diag.bag_destroy(&diags)

	js_opts := Js_Format_Options{
		format       = base_opts,
		import_order = cfg,
	}

	r1 := format_js_with_options(src, desc, js_opts, nil, &diags, sp.SOURCE_ID_NONE, alloc)
	defer if len(r1.output) > 0 {
		delete(r1.output, alloc)
	}
	if !r1.ok {
		for d in diags.items {
			log.errorf("[%s] pass1 diag: code=%v tag=%s hint=%s", label, d.code, d.tag, d.hint)
		}
		testing.expectf(t, false, "[%s] format_js_with_options failed (skipped=%v c_in=%d c_out=%d)",
			label, r1.skipped_syntax_error, r1.comments_in, r1.comments_out, loc = loc)
		return
	}
	testing.expect_value(t, r1.comments_out, r1.comments_in, loc = loc)
	if r1.output != expected {
		log.errorf("[%s] output mismatch!\n--- EXPECTED ---\n%s--- ACTUAL ---\n%s", label, expected, r1.output)
		testing.expect(t, false, "formatted output mismatch", loc = loc)
		return
	}

	// Strict idempotency check: fmt(fmt(src)) == fmt(src).
	r2 := format_js_with_options(r1.output, desc, js_opts, nil, &diags, sp.SOURCE_ID_NONE, alloc)
	defer if len(r2.output) > 0 {
		delete(r2.output, alloc)
	}
	testing.expectf(t, r2.ok, "[%s] pass2 failed", label, loc = loc)
	if r2.output != r1.output {
		log.errorf("[%s] NOT IDEMPOTENT!\n--- PASS 1 ---\n%s--- PASS 2 ---\n%s", label, r1.output, r2.output)
		testing.expect(t, false, "second format pass diverged", loc = loc)
	}
	testing.expectf(t, !r2.changed, "[%s] pass2 must report changed == false", label, loc = loc)
	testing.expect_value(t, r2.comments_out, r1.comments_in, loc = loc)
}

// =============================================================================
// 1. Config Parser Tests (Template, Missing Keys, Unknown Keys, Levenshtein Fixes)
// =============================================================================

@(test)
test_parse_import_order_template_file :: proc(t: ^testing.T) {
	alloc := context.allocator
	raw, read_err := os.read_entire_file("templates/fmt/import-order.toml", alloc)
	testing.expectf(t, read_err == nil, "failed to read templates/fmt/import-order.toml: %v", read_err)
	defer delete(raw, alloc)

	cfg, bag, sf, ok := parse_import_order("templates/fmt/import-order.toml", string(raw), alloc)
	defer import_order_destroy(&cfg)
	defer diag.bag_destroy(&bag)
	defer source.destroy(&sf)

	testing.expect(t, ok, "templates/fmt/import-order.toml must parse cleanly")
	testing.expect_value(t, len(bag.items), 0)
	testing.expect_value(t, bag.error_count, u32(0))
	testing.expect_value(t, cfg.sort_specifiers, true)
	testing.expect_value(t, cfg.blank_lines_between_groups, true)
	testing.expect_value(t, cfg.type_imports, Type_Import_Position.Separate_After)
	testing.expect_value(t, len(cfg.groups), 6)
	testing.expect_value(t, cfg.groups[0].name, "builtins")
	testing.expect_value(t, cfg.groups[1].name, "external")
	testing.expect_value(t, cfg.groups[2].name, "framework")
	testing.expect_value(t, cfg.groups[3].name, "alias")
	testing.expect_value(t, cfg.groups[4].name, "parent")
	testing.expect_value(t, cfg.groups[5].name, "sibling")
}

@(test)
test_parse_import_order_errors_and_levenshtein_fixes :: proc(t: ^testing.T) {
	alloc := context.allocator

	// 1. Missing required top-level keys (zero silent defaults).
	{
		cfg, bag, sf, ok := parse_import_order("empty.toml", "", alloc)
		defer import_order_destroy(&cfg)
		defer diag.bag_destroy(&bag)
		defer source.destroy(&sf)

		testing.expect(t, !ok, "empty import-order.toml must fail")
		testing.expect_value(t, len(bag.items), 4)
		saw_missing_spec := false
		saw_missing_blank := false
		saw_missing_type := false
		saw_empty_groups := false
		for d in bag.items {
			if d.code == DIAG_F_IMPORT_ORDER_MISSING_KEY && d.expected == "sort_specifiers" {
				saw_missing_spec = true
			}
			if d.code == DIAG_F_IMPORT_ORDER_MISSING_KEY && d.expected == "blank_lines_between_groups" {
				saw_missing_blank = true
			}
			if d.code == DIAG_F_IMPORT_ORDER_MISSING_KEY && d.expected == "type_imports" {
				saw_missing_type = true
			}
			if d.code == DIAG_F_IMPORT_ORDER_EMPTY_GROUPS {
				saw_empty_groups = true
			}
		}
		testing.expect(t, saw_missing_spec)
		testing.expect(t, saw_missing_blank)
		testing.expect(t, saw_missing_type)
		testing.expect(t, saw_empty_groups)
	}

	// 2. Typo in `type_imports` emits Levenshtein Fix_Edit suggestion.
	{
		bad_enum := `
sort_specifiers = true
blank_lines_between_groups = true
type_imports = "seperate-after"

[[group]]
name = "external"
patterns = ["*"]
`
		cfg, bag, sf, ok := parse_import_order("bad-enum.toml", bad_enum, alloc)
		defer import_order_destroy(&cfg)
		defer diag.bag_destroy(&bag)
		defer source.destroy(&sf)

		testing.expect(t, !ok)
		testing.expect_value(t, len(bag.items), 1)
		d := bag.items[0]
		testing.expect_value(t, d.code, DIAG_F_IMPORT_ORDER_INVALID_VALUE)
		testing.expect_value(t, d.found, "seperate-after")
		testing.expect(t, .Fix_Inline in d.flags, "typo in type_imports must provide Fix_Edit suggestion")
		testing.expect(t, .Fix_Suggestion in d.flags, "fix must be marked .Fix_Suggestion")
		testing.expect_value(t, d.fix.single.replacement, `"separate-after"`)
		testing.expect_value(t, bad_enum[d.fix.single.span.start:d.fix.single.span.end], `"seperate-after"`)
	}

	// 3. Unknown top-level key and unknown group key are rejected with Fix_Edit suggestions.
	{
		bad_keys := `
sort_specifier = true
sort_specifiers = true
blank_lines_between_groups = false
type_imports = "inline"

[[group]]
name = "builtins"
pattern = ["node:*"]
patterns = ["node:*"]
`
		cfg, bag, sf, ok := parse_import_order("bad-keys.toml", bad_keys, alloc)
		defer import_order_destroy(&cfg)
		defer diag.bag_destroy(&bag)
		defer source.destroy(&sf)

		testing.expect(t, !ok)
		testing.expect_value(t, len(bag.items), 2)
		testing.expect_value(t, bag.items[0].code, DIAG_F_IMPORT_ORDER_UNKNOWN_KEY)
		testing.expect(t, .Fix_Inline in bag.items[0].flags)
		testing.expect_value(t, bag.items[0].fix.single.replacement, "sort_specifiers")
		testing.expect_value(t, bag.items[1].code, DIAG_F_IMPORT_ORDER_UNKNOWN_KEY)
		testing.expect(t, .Fix_Inline in bag.items[1].flags)
		testing.expect_value(t, bag.items[1].fix.single.replacement, "patterns")
	}

	// 4. Empty group name, empty patterns array, empty pattern string, wrong types.
	{
		bad_group := `
sort_specifiers = "yes"
blank_lines_between_groups = true
type_imports = "separate-before"

[[group]]
name = "   "
patterns = []

[[group]]
name = "ok"
patterns = [""]
`
		cfg, bag, sf, ok := parse_import_order("bad-group.toml", bad_group, alloc)
		defer import_order_destroy(&cfg)
		defer diag.bag_destroy(&bag)
		defer source.destroy(&sf)

		testing.expect(t, !ok)
		testing.expect_value(t, len(bag.items), 4)
		testing.expect_value(t, bag.items[0].code, DIAG_F_IMPORT_ORDER_TYPE_MISMATCH)
		testing.expect_value(t, bag.items[1].code, DIAG_F_IMPORT_ORDER_INVALID_VALUE)
		testing.expect_value(t, bag.items[2].code, DIAG_F_IMPORT_ORDER_INVALID_VALUE)
		testing.expect_value(t, bag.items[3].code, DIAG_F_IMPORT_ORDER_INVALID_VALUE)
	}

	// 5. TOML syntax error propagates cleanly without leaking cfg.arena.
	{
		cfg, bag, sf, ok := parse_import_order("syntax.toml", "sort_specifiers = [unclosed", alloc)
		defer import_order_destroy(&cfg)
		defer diag.bag_destroy(&bag)
		defer source.destroy(&sf)

		testing.expect(t, !ok)
		testing.expect(t, len(bag.items) > 0)
	}
}

// =============================================================================
// 2. Deterministic Specificity-Based Group Matching Tests
// =============================================================================

@(test)
test_match_import_group_specificity :: proc(t: ^testing.T) {
	cfg := _must_parse_import_order(t, _DEFAULT_IMPORT_ORDER_TOML)
	defer import_order_destroy(&cfg)

	// Group indices: 0=builtins, 1=external, 2=framework, 3=alias, 4=parent, 5=sibling, 6=unmatched
	testing.expect_value(t, match_import_group(&cfg, "node:fs"), 0)
	testing.expect_value(t, match_import_group(&cfg, "node:fs/promises"), 0)
	testing.expect_value(t, match_import_group(&cfg, "react"), 1)
	testing.expect_value(t, match_import_group(&cfg, "svelte"), 1)
	testing.expect_value(t, match_import_group(&cfg, "@tanstack/query"), 1)
	testing.expect_value(t, match_import_group(&cfg, "$lib/foo"), 2)
	testing.expect_value(t, match_import_group(&cfg, "$app/navigation"), 2)
	testing.expect_value(t, match_import_group(&cfg, "$service-worker"), 2)
	testing.expect_value(t, match_import_group(&cfg, "astro:content"), 2)
	testing.expect_value(t, match_import_group(&cfg, "virtual:routes"), 2)
	testing.expect_value(t, match_import_group(&cfg, "@/utils"), 3)
	testing.expect_value(t, match_import_group(&cfg, "~/components/Card"), 3)
	testing.expect_value(t, match_import_group(&cfg, "../a"), 4)
	testing.expect_value(t, match_import_group(&cfg, "../../config"), 4)
	testing.expect_value(t, match_import_group(&cfg, ".."), 4)
	testing.expect_value(t, match_import_group(&cfg, "./b"), 5)
	testing.expect_value(t, match_import_group(&cfg, "./nested/file"), 5)
	testing.expect_value(t, match_import_group(&cfg, "."), 5)

	// Bare wildcard "*" must NEVER match absolute paths; unmatched lands cleanly at len(cfg.groups).
	testing.expect_value(t, match_import_group(&cfg, "/abs/path"), 6)

	// Specificity beats group ordering: even when "*" is group 0, more specific later groups still win;
	// exact literal match beats prefix glob; equal specificity tie goes to earlier group.
	reordered_toml := `
sort_specifiers = true
blank_lines_between_groups = true
type_imports = "separate-after"

[[group]]
name = "catchall"
patterns = ["*"]

[[group]]
name = "prefix_a"
patterns = ["@acme/*"]

[[group]]
name = "prefix_b"
patterns = ["@acme/*"]

[[group]]
name = "exact"
patterns = ["@acme/core"]
`
	cfg2 := _must_parse_import_order(t, reordered_toml)
	defer import_order_destroy(&cfg2)

	testing.expect_value(t, match_import_group(&cfg2, "lodash"), 0)
	testing.expect_value(t, match_import_group(&cfg2, "@acme/utils"), 1) // earlier group wins equal-specificity tie
	testing.expect_value(t, match_import_group(&cfg2, "@acme/core"), 3)  // exact literal beats prefix glob
}

// =============================================================================
// 3. Full Multi-Group Sorting & Blank-Line Modes
// =============================================================================

@(test)
test_import_sort_multi_group_and_blank_lines :: proc(t: ^testing.T) {
	desc := source.descriptor_ts(.Module)

	src := strings.concatenate({
		`import { localZ } from "./z";`, "\n",
		`import { localA } from "./a";`, "\n",
		`import { parentCfg } from "../config";`, "\n",
		`import { util } from "@/utils";`, "\n",
		`import Button from "$lib/Button.svelte";`, "\n",
		`import { useQuery } from "@tanstack/query";`, "\n",
		`import React from "react";`, "\n",
		`import path from "node:path";`, "\n",
		`import fs from "node:fs";`, "\n",
		"\n",
		`export const ok = true;`, "\n",
	}, context.allocator)
	defer delete(src, context.allocator)

	// blank_lines_between_groups = true
	{
		cfg := _must_parse_import_order(t, _DEFAULT_IMPORT_ORDER_TOML)
		defer import_order_destroy(&cfg)

		expected := strings.concatenate({
			`import fs from "node:fs";`, "\n",
			`import path from "node:path";`, "\n",
			"\n",
			`import { useQuery } from "@tanstack/query";`, "\n",
			`import React from "react";`, "\n",
			"\n",
			`import Button from "$lib/Button.svelte";`, "\n",
			"\n",
			`import { util } from "@/utils";`, "\n",
			"\n",
			`import { parentCfg } from "../config";`, "\n",
			"\n",
			`import { localA } from "./a";`, "\n",
			`import { localZ } from "./z";`, "\n",
			"\n",
			`export const ok = true;`, "\n",
		}, context.allocator)
		defer delete(expected, context.allocator)

		_assert_sorted_eq_and_idempotent(t, src, expected, desc, &cfg, ir.DEFAULT_FORMAT_OPTIONS, "multi_group_blank_true")
	}

	// blank_lines_between_groups = false
	{
		no_blank_toml, _ := strings.replace(_DEFAULT_IMPORT_ORDER_TOML, "blank_lines_between_groups = true", "blank_lines_between_groups = false", 1, context.allocator)
		defer delete(no_blank_toml, context.allocator)

		cfg := _must_parse_import_order(t, no_blank_toml)
		defer import_order_destroy(&cfg)

		expected := strings.concatenate({
			`import fs from "node:fs";`, "\n",
			`import path from "node:path";`, "\n",
			`import { useQuery } from "@tanstack/query";`, "\n",
			`import React from "react";`, "\n",
			`import Button from "$lib/Button.svelte";`, "\n",
			`import { util } from "@/utils";`, "\n",
			`import { parentCfg } from "../config";`, "\n",
			`import { localA } from "./a";`, "\n",
			`import { localZ } from "./z";`, "\n",
			"\n",
			`export const ok = true;`, "\n",
		}, context.allocator)
		defer delete(expected, context.allocator)

		_assert_sorted_eq_and_idempotent(t, src, expected, desc, &cfg, ir.DEFAULT_FORMAT_OPTIONS, "multi_group_blank_false")
	}
}

// =============================================================================
// 4. All 3 `type_imports` Modes + Named Specifier Sorting
// =============================================================================

@(test)
test_import_sort_type_modes_and_specifiers :: proc(t: ^testing.T) {
	desc := source.descriptor_ts(.Module)

	src := strings.concatenate({
		`import type { TypeA } from "./a";`, "\n",
		`import { z, a, type B, m as renamed } from "./b";`, "\n",
		`import { valA } from "./a";`, "\n",
		`import type { FsOpts } from "node:fs";`, "\n",
		`import fs from "node:fs";`, "\n",
	}, context.allocator)
	defer delete(src, context.allocator)

	// 1. separate-after + sort_specifiers = true
	{
		cfg := _must_parse_import_order(t, _DEFAULT_IMPORT_ORDER_TOML)
		defer import_order_destroy(&cfg)

		expected := strings.concatenate({
			`import fs from "node:fs";`, "\n",
			`import type { FsOpts } from "node:fs";`, "\n",
			"\n",
			`import { valA } from "./a";`, "\n",
			`import { a, m as renamed, z, type B } from "./b";`, "\n",
			`import type { TypeA } from "./a";`, "\n",
		}, context.allocator)
		defer delete(expected, context.allocator)

		_assert_sorted_eq_and_idempotent(t, src, expected, desc, &cfg, ir.DEFAULT_FORMAT_OPTIONS, "type_separate_after")
	}

	// 2. separate-before + sort_specifiers = true
	{
		toml_before, _ := strings.replace(_DEFAULT_IMPORT_ORDER_TOML, `"separate-after"`, `"separate-before"`, 1, context.allocator)
		defer delete(toml_before, context.allocator)
		cfg := _must_parse_import_order(t, toml_before)
		defer import_order_destroy(&cfg)

		expected := strings.concatenate({
			`import type { FsOpts } from "node:fs";`, "\n",
			`import fs from "node:fs";`, "\n",
			"\n",
			`import type { TypeA } from "./a";`, "\n",
			`import { valA } from "./a";`, "\n",
			`import { type B, a, m as renamed, z } from "./b";`, "\n",
		}, context.allocator)
		defer delete(expected, context.allocator)

		_assert_sorted_eq_and_idempotent(t, src, expected, desc, &cfg, ir.DEFAULT_FORMAT_OPTIONS, "type_separate_before")
	}

	// 3. inline + sort_specifiers = true
	{
		toml_inline, _ := strings.replace(_DEFAULT_IMPORT_ORDER_TOML, `"separate-after"`, `"inline"`, 1, context.allocator)
		defer delete(toml_inline, context.allocator)
		cfg := _must_parse_import_order(t, toml_inline)
		defer import_order_destroy(&cfg)

		expected := strings.concatenate({
			`import fs from "node:fs";`, "\n",
			`import type { FsOpts } from "node:fs";`, "\n",
			"\n",
			`import { valA } from "./a";`, "\n",
			`import type { TypeA } from "./a";`, "\n",
			`import { a, type B, m as renamed, z } from "./b";`, "\n",
		}, context.allocator)
		defer delete(expected, context.allocator)

		_assert_sorted_eq_and_idempotent(t, src, expected, desc, &cfg, ir.DEFAULT_FORMAT_OPTIONS, "type_inline")
	}

	// 4. sort_specifiers = false preserves specifier order (even on single imports)
	{
		toml_nospec, _ := strings.replace(_DEFAULT_IMPORT_ORDER_TOML, "sort_specifiers = true", "sort_specifiers = false", 1, context.allocator)
		defer delete(toml_nospec, context.allocator)
		cfg := _must_parse_import_order(t, toml_nospec)
		defer import_order_destroy(&cfg)

		single := `import { z, a, type B, m as renamed } from "pkg";` + "\n"
		_assert_sorted_eq_and_idempotent(t, single, single, desc, &cfg, ir.DEFAULT_FORMAT_OPTIONS, "single_no_sort_specifiers")
	}

	// 5. sort_specifiers = true sorts specifiers even on a non-reordered single import!
	{
		cfg := _must_parse_import_order(t, _DEFAULT_IMPORT_ORDER_TOML)
		defer import_order_destroy(&cfg)

		single_in := `import React, { useState, useEffect, type FC } from "react";` + "\n"
		single_out := `import React, { useEffect, useState, type FC } from "react";` + "\n"
		_assert_sorted_eq_and_idempotent(t, single_in, single_out, desc, &cfg, ir.DEFAULT_FORMAT_OPTIONS, "single_sort_specifiers")
	}
}

// =============================================================================
// 5. Side-Effect Import Barriers, Directives & Comment Preservation
// =============================================================================

@(test)
test_import_sort_side_effect_barriers :: proc(t: ^testing.T) {
	desc := source.descriptor_ts(.Module)
	cfg := _must_parse_import_order(t, _DEFAULT_IMPORT_ORDER_TOML)
	defer import_order_destroy(&cfg)

	src := strings.concatenate({
		`import z from "./z";`, "\n",
		`import fs from "node:fs";`, "\n",
		`import "./a.css";`, "\n",
		`import y from "./y";`, "\n",
		`import react from "react";`, "\n",
		`import "reflect-metadata";`, "\n",
		`import x from "./x";`, "\n",
		`import path from "node:path";`, "\n",
	}, context.allocator)
	defer delete(src, context.allocator)

	expected := strings.concatenate({
		`import fs from "node:fs";`, "\n",
		"\n",
		`import z from "./z";`, "\n",
		`import "./a.css";`, "\n",
		`import react from "react";`, "\n",
		"\n",
		`import y from "./y";`, "\n",
		`import "reflect-metadata";`, "\n",
		`import path from "node:path";`, "\n",
		"\n",
		`import x from "./x";`, "\n",
	}, context.allocator)
	defer delete(expected, context.allocator)

	_assert_sorted_eq_and_idempotent(t, src, expected, desc, &cfg, ir.DEFAULT_FORMAT_OPTIONS, "side_effect_barriers")
}

@(test)
test_import_sort_directive_header_and_attached_comments :: proc(t: ^testing.T) {
	desc := source.descriptor_tsx(.Module)
	cfg := _must_parse_import_order(t, _DEFAULT_IMPORT_ORDER_TOML)
	defer import_order_destroy(&cfg)

	// Directive + file-header comment (separated by blank line) stay at top;
	// directly-attached leading comments and trailing inline comments move WITH their import;
	// EOF comment after last import stays at EOF!
	src := strings.concatenate({
		`"use client";`, "\n",
		"\n",
		`// Copyright 2026 Mimir Contributors`, "\n",
		`// SPDX-License-Identifier: MIT`, "\n",
		"\n",
		`// @ts-expect-error untyped legacy module`, "\n",
		`import legacy from "./legacy"; // legacy note`, "\n",
		`// mimir-lint-disable-next-line no-restricted-imports`, "\n",
		`import fs from "node:fs"; /* node builtin */`, "\n",
		`import { z, a } from "react";`, "\n",
		`// trailing file note`, "\n",
	}, context.allocator)
	defer delete(src, context.allocator)

	expected := strings.concatenate({
		`"use client";`, "\n",
		"\n",
		`// Copyright 2026 Mimir Contributors`, "\n",
		`// SPDX-License-Identifier: MIT`, "\n",
		"\n",
		`// mimir-lint-disable-next-line no-restricted-imports`, "\n",
		`import fs from "node:fs"; /* node builtin */`, "\n",
		"\n",
		`import { a, z } from "react";`, "\n",
		"\n",
		`// @ts-expect-error untyped legacy module`, "\n",
		`import legacy from "./legacy"; // legacy note`, "\n",
		`// trailing file note`, "\n",
	}, context.allocator)
	defer delete(expected, context.allocator)

	_assert_sorted_eq_and_idempotent(t, src, expected, desc, &cfg, ir.DEFAULT_FORMAT_OPTIONS, "directive_header_comments")

	// File starting directly with a file-header comment (no directive) + attached comment on first import.
	src_top := strings.concatenate({
		`/* File banner */`, "\n",
		"\n",
		`// attached to z`, "\n",
		`import z from "./z";`, "\n",
		`import a from "node:fs";`, "\n",
		"\n",
		`export const App = () => <div />;`, "\n",
	}, context.allocator)
	defer delete(src_top, context.allocator)

	expected_top := strings.concatenate({
		`/* File banner */`, "\n",
		"\n",
		`import a from "node:fs";`, "\n",
		"\n",
		`// attached to z`, "\n",
		`import z from "./z";`, "\n",
		"\n",
		`export const App = () => <div />;`, "\n",
	}, context.allocator)
	defer delete(expected_top, context.allocator)

	_assert_sorted_eq_and_idempotent(t, src_top, expected_top, desc, &cfg, ir.DEFAULT_FORMAT_OPTIONS, "file_header_no_directive")

	// Interleaved block comments inside `{ ... }` fall back cleanly without breaking idempotency or losing comments.
	src_block_spec := strings.concatenate({
		`import { b, /* keep order */ a } from "./z";`, "\n",
		`import fs from "node:fs";`, "\n",
	}, context.allocator)
	defer delete(src_block_spec, context.allocator)

	expected_block_spec := strings.concatenate({
		`import fs from "node:fs";`, "\n",
		"\n",
		`import { b, /* keep order */ a } from "./z";`, "\n",
	}, context.allocator)
	defer delete(expected_block_spec, context.allocator)

	_assert_sorted_eq_and_idempotent(t, src_block_spec, expected_block_spec, desc, &cfg, ir.DEFAULT_FORMAT_OPTIONS, "block_comment_in_specifiers")
}

// =============================================================================
// 6. Dialects (JS, JSX, Embedded Base Offset), Large Runs (>32) & P11 Scratch Arena Reuse
// =============================================================================

@(test)
test_import_sort_dialects_large_run_and_scratch_reuse :: proc(t: ^testing.T) {
	alloc := context.allocator
	cfg := _must_parse_import_order(t, _DEFAULT_IMPORT_ORDER_TOML)
	defer import_order_destroy(&cfg)

	// 1. Plain JS + JSX + embedded non-zero base_offset (Svelte/Astro <script> simulation).
	js_src := "import z from './z';\nimport a from 'node:url';\nexport const x = a;\n"
	js_expected := "import a from \"node:url\";\n\nimport z from \"./z\";\nexport const x = a;\n"
	_assert_sorted_eq_and_idempotent(t, js_src, js_expected, source.descriptor_js(.Module), &cfg, ir.DEFAULT_FORMAT_OPTIONS, "dialect_js")

	embedded_desc := source.descriptor_ts(.Module)
	embedded_desc.base_offset = 128
	_assert_sorted_eq_and_idempotent(t, js_src, js_expected, embedded_desc, &cfg, ir.DEFAULT_FORMAT_OPTIONS, "embedded_base_offset")

	// 2. Large run (> 32 imports) exercises arena spill + heapsort path.
	b_in: strings.Builder
	strings.builder_init(&b_in, alloc)
	defer strings.builder_destroy(&b_in)
	for i := 39; i >= 0; i -= 1 {
		strings.write_string(&b_in, "import x")
		strings.write_int(&b_in, i)
		strings.write_string(&b_in, " from \"./mod_")
		if i < 10 {
			strings.write_byte(&b_in, '0')
		}
		strings.write_int(&b_in, i)
		strings.write_string(&b_in, "\";\n")
	}

	b_exp: strings.Builder
	strings.builder_init(&b_exp, alloc)
	defer strings.builder_destroy(&b_exp)
	for i in 0 ..< 40 {
		strings.write_string(&b_exp, "import x")
		strings.write_int(&b_exp, i)
		strings.write_string(&b_exp, " from \"./mod_")
		if i < 10 {
			strings.write_byte(&b_exp, '0')
		}
		strings.write_int(&b_exp, i)
		strings.write_string(&b_exp, "\";\n")
	}

	_assert_sorted_eq_and_idempotent(
		t,
		strings.to_string(b_in),
		strings.to_string(b_exp),
		source.descriptor_ts(.Module),
		&cfg,
		ir.DEFAULT_FORMAT_OPTIONS,
		"large_run_heapsort",
	)

	// 3. P11 reusable scratch_arena across multiple iterations produces identical output with zero leaks.
	shared_scratch: arena.Arena
	testing.expect(t, arena.init(&shared_scratch, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 4 * mem.Megabyte,
		commit_size  = 64 * mem.Kilobyte,
	}) == nil)
	defer arena.destroy(&shared_scratch)

	out_arena: arena.Arena
	testing.expect(t, arena.init(&out_arena, arena.Arena_Options{
		mode         = .Growing_VM,
		reserve_size = 1 * mem.Megabyte,
		commit_size  = 64 * mem.Kilobyte,
	}) == nil)
	defer arena.destroy(&out_arena)

	for iter in 0 ..< 8 {
		arena.reset(&out_arena)
		r := format_js(
			js_src,
			source.descriptor_ts(.Module),
			ir.DEFAULT_FORMAT_OPTIONS,
			out_arena     = &out_arena,
			alloc         = alloc,
			scratch_arena = &shared_scratch,
			import_order  = &cfg,
		)
		testing.expectf(t, r.ok, "scratch reuse iter %d failed", iter)
		testing.expect_value(t, r.output, js_expected)
	}
}

// =============================================================================
// 7. Edge Cases: Ignore Barrier, Floating Section Comment, ASI, Hashbang, Specifier Line Comments
// =============================================================================

@(test)
test_import_sort_edge_cases_and_adversarial :: proc(t: ^testing.T) {
	desc := source.descriptor_ts(.Module)
	cfg := _must_parse_import_order(t, _DEFAULT_IMPORT_ORDER_TOML)
	defer import_order_destroy(&cfg)

	// 1. `mimir-fmt-ignore` acts as a hard barrier and preserves raw import verbatim.
	{
		src := strings.concatenate({
			`import z from "./z";`, "\n",
			`import a from "node:fs";`, "\n",
			`// mimir-fmt-ignore`, "\n",
			`import   {  raw  }   from   'untouched'`, "\n",
			`import y from "./y";`, "\n",
			`import b from "react";`, "\n",
		}, context.allocator)
		defer delete(src, context.allocator)

		expected := strings.concatenate({
			`import a from "node:fs";`, "\n",
			"\n",
			`import z from "./z";`, "\n",
			`// mimir-fmt-ignore`, "\n",
			`import   {  raw  }   from   'untouched'`, "\n",
			`import b from "react";`, "\n",
			"\n",
			`import y from "./y";`, "\n",
		}, context.allocator)
		defer delete(expected, context.allocator)

		_assert_sorted_eq_and_idempotent(t, src, expected, desc, &cfg, ir.DEFAULT_FORMAT_OPTIONS, "fmt_ignore_barrier")
	}

	// 2. Floating detached comment (separated by blank line before next import) acts as a section barrier.
	{
		src := strings.concatenate({
			`import z from "./z";`, "\n",
			`import a from "node:fs";`, "\n",
			"\n",
			`// Feature modules`, "\n",
			"\n",
			`import y from "./y";`, "\n",
			`import b from "react";`, "\n",
		}, context.allocator)
		defer delete(src, context.allocator)

		expected := strings.concatenate({
			`import a from "node:fs";`, "\n",
			"\n",
			`import z from "./z";`, "\n",
			"\n",
			`// Feature modules`, "\n",
			"\n",
			`import b from "react";`, "\n",
			"\n",
			`import y from "./y";`, "\n",
		}, context.allocator)
		defer delete(expected, context.allocator)

		_assert_sorted_eq_and_idempotent(t, src, expected, desc, &cfg, ir.DEFAULT_FORMAT_OPTIONS, "floating_section_comment")
	}

	// 3. ASI safety in `semicolons = .As_Needed` mode right after a sorted import run.
	{
		asi_opts := ir.DEFAULT_FORMAT_OPTIONS
		asi_opts.semicolons = .As_Needed

		src := strings.concatenate({
			`import z from "./z"`, "\n",
			`import a from "node:fs"`, "\n",
			`;[1, 2].forEach(console.log)`, "\n",
		}, context.allocator)
		defer delete(src, context.allocator)

		expected := strings.concatenate({
			`import a from "node:fs"`, "\n",
			"\n",
			`import z from "./z"`, "\n",
			`;[1, 2].forEach(console.log)`, "\n",
		}, context.allocator)
		defer delete(expected, context.allocator)

		_assert_sorted_eq_and_idempotent(t, src, expected, desc, &cfg, asi_opts, "asi_as_needed")
	}

	// 4. Hashbang + header comment + sorted imports + `with { type: "json" }`.
	{
		src := strings.concatenate({
			`#!/usr/bin/env node`, "\n",
			`// CLI entrypoint`, "\n",
			"\n",
			`import data from "./data.json" with { type: "json" };`, "\n",
			`import * as fs from "node:fs";`, "\n",
		}, context.allocator)
		defer delete(src, context.allocator)

		expected := strings.concatenate({
			`#!/usr/bin/env node`, "\n",
			`// CLI entrypoint`, "\n",
			"\n",
			`import * as fs from "node:fs";`, "\n",
			"\n",
			`import data from "./data.json" with { type: "json" };`, "\n",
		}, context.allocator)
		defer delete(expected, context.allocator)

		_assert_sorted_eq_and_idempotent(t, src, expected, desc, &cfg, ir.DEFAULT_FORMAT_OPTIONS, "hashbang_and_with_clause")
	}

	// 5. Named specifiers with `//` line comments inside `{ ... }` move cleanly with their specifier.
	{
		src := strings.concatenate({
			`import {`, "\n",
			`  // note on z`, "\n",
			`  z,`, "\n",
			`  a, // note on a`, "\n",
			`} from "pkg";`, "\n",
		}, context.allocator)
		defer delete(src, context.allocator)

		expected := strings.concatenate({
			`import {`, "\n",
			`  a, // note on a`, "\n",
			`  // note on z`, "\n",
			`  z,`, "\n",
			`} from "pkg";`, "\n",
		}, context.allocator)
		defer delete(expected, context.allocator)

		_assert_sorted_eq_and_idempotent(t, src, expected, desc, &cfg, ir.DEFAULT_FORMAT_OPTIONS, "named_spec_line_comments")
	}

	// 6. Case-insensitive primary, case-sensitive tie-break, and stable duplicate specifiers.
	{
		src := strings.concatenate({
			`import b1 from "./beta";`, "\n",
			`import a1 from "./alpha";`, "\n",
			`import B1 from "./Beta";`, "\n",
			`import A1 from "./Alpha";`, "\n",
			`import defPkg from "pkg";`, "\n",
			`import { namedPkg } from "pkg";`, "\n",
		}, context.allocator)
		defer delete(src, context.allocator)

		expected := strings.concatenate({
			`import defPkg from "pkg";`, "\n",
			`import { namedPkg } from "pkg";`, "\n",
			"\n",
			`import A1 from "./Alpha";`, "\n",
			`import a1 from "./alpha";`, "\n",
			`import B1 from "./Beta";`, "\n",
			`import b1 from "./beta";`, "\n",
		}, context.allocator)
		defer delete(expected, context.allocator)

		_assert_sorted_eq_and_idempotent(t, src, expected, desc, &cfg, ir.DEFAULT_FORMAT_OPTIONS, "ci_cs_and_stability")
	}

	// 7. `import {} from "mod"` is treated as a side-effect barrier; ES2022 string export names sort cleanly.
	{
		src := strings.concatenate({
			`import { "z-k" as zk, "a-k" as ak, m } from "./x";`, "\n",
			`import fs from "node:fs";`, "\n",
			`import {} from "./side-effect";`, "\n",
			`import y from "./y";`, "\n",
			`import path from "node:path";`, "\n",
		}, context.allocator)
		defer delete(src, context.allocator)

		expected := strings.concatenate({
			`import fs from "node:fs";`, "\n",
			"\n",
			`import { "a-k" as ak, m, "z-k" as zk } from "./x";`, "\n",
			`import {} from "./side-effect";`, "\n",
			`import path from "node:path";`, "\n",
			"\n",
			`import y from "./y";`, "\n",
		}, context.allocator)
		defer delete(expected, context.allocator)

		_assert_sorted_eq_and_idempotent(t, src, expected, desc, &cfg, ir.DEFAULT_FORMAT_OPTIONS, "empty_braces_and_string_export_names")
	}
}
