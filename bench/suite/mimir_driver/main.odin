#+vet explicit-allocators
package main

import "core:os"

main :: proc() {
	alloc := context.allocator
	args := os.args

	if len(args) < 5 {
		fail("usage: mimir-bench-driver <suite> <case> <fixture_path> <rounds> [extra_arg]")
	}

	suite := args[1]
	case_name := args[2]
	fixture_path := args[3]
	rounds, ok := parse_positive_int(args[4])
	if !ok {
		fail("invalid rounds argument %q (must be >= 1)", args[4])
	}
	extra_arg := args[5] if len(args) >= 6 else ""

	res: Bench_Result
	switch suite {
	case "core":
		res = run_suite_core(case_name, fixture_path, rounds, extra_arg, alloc)
	case "check", "svelte-check", "astro-check":
		res = run_suite_check(suite, case_name, fixture_path, rounds, extra_arg, alloc)
	case "svelte", "astro", "css", "html":
		res = run_suite_web(suite, case_name, fixture_path, rounds, alloc)
	case "json", "yaml", "xml", "md", "toml":
		res = run_suite_data(suite, case_name, fixture_path, rounds, alloc)
	case "fmt":
		res = run_suite_fmt(case_name, fixture_path, rounds, alloc)
	case "lint":
		res = run_suite_lint(case_name, fixture_path, rounds, alloc)
	case:
		fail("unknown suite %q", suite)
	}

	res.peak_rss_mib = read_peak_rss_mib(alloc)
	emit_json_result(res, alloc)
}
