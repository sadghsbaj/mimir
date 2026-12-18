package main

import "core:fmt"
import "core:mem"
import "core:time"
import "mimir:arena"
import "mimir:diag"
import "mimir:regex"

Pattern_Case :: struct {
	pattern: string,
	flags:   string,
}

Suite_Spec :: struct {
	name:   string,
	cases:  []Pattern_Case,
	rounds: int,
}

Bench_State :: struct {
	ar:             ^arena.Arena,
	cases:          []Pattern_Case,
	total_patterns: u64,
	checksum:       u64,
}

run_regex_bench :: proc(spec: Suite_Spec) {
	ar: arena.Arena
	assert(arena.init(&ar) == nil)
	defer arena.destroy(&ar)

	suite_bytes := 0
	for tc in spec.cases {
		suite_bytes += len(tc.pattern) + len(tc.flags)
	}

	// Warmup + correctness check: every pattern must parse with 0 diagnostics.
	bag: diag.Diag_Bag
	assert(diag.bag_init(&bag, {}, arena.allocator(&ar)) == .None)
	for tc in spec.cases {
		res := regex.parse_literal(&ar, tc.pattern, tc.flags, {}, &bag)
		if res.has_errors || res.pattern == nil || len(bag.items) > 0 {
			fmt.eprintf("ERROR: suite %s failed on /%s/%s\n", spec.name, tc.pattern, tc.flags)
			assert(!res.has_errors && res.pattern != nil)
		}
	}
	arena.reset(&ar)

	st := Bench_State{
		ar    = &ar,
		cases = spec.cases,
	}

	opts := time.Benchmark_Options{
		rounds    = spec.rounds,
		bytes     = suite_bytes,
		user_data = &st,
		bench     = proc(o: ^time.Benchmark_Options, _: mem.Allocator) -> time.Benchmark_Error {
			s := (^Bench_State)(o.user_data)
			total_patterns: u64
			checksum: u64

			for _ in 0 ..< o.rounds {
				for tc in s.cases {
					res := regex.parse_literal(s.ar, tc.pattern, tc.flags)
					if res.has_errors || res.pattern == nil {
						return .Allocation_Error
					}
					total_patterns += 1
					checksum ~= u64(res.pattern.span.end) + u64(res.num_capturing_groups)
				}
				arena.reset(s.ar)
			}

			s.total_patterns = total_patterns
			s.checksum = checksum
			o.processed = o.rounds * o.bytes
			return nil
		},
	}

	assert(time.benchmark(&opts) == nil)
	if st.checksum == max(u64) {
		fmt.println(st.checksum)
	}

	secs := time.duration_seconds(opts.duration)
	k_pats_per_sec := (f64(st.total_patterns) / secs) / 1e3
	ns_per_pat := f64(time.duration_nanoseconds(opts.duration)) / f64(st.total_patterns)

	fmt.printf(
		"%-28s : %7.1f MB/s | %8.1f K pat/s | %6.0f ns/pat  (%d pats, %d B, %v / %d rounds)\n",
		spec.name,
		opts.megabytes_per_second,
		k_pats_per_sec,
		ns_per_pat,
		len(spec.cases),
		suite_bytes,
		opts.duration,
		opts.rounds,
	)
}

main :: proc() {
	fmt.println("=== mimir Phase 5 (regex) Benchmarks (-o:speed) ===")

	simple_cases := [?]Pattern_Case{
		{`^[a-zA-Z0-9_]+$`, ""},
		{`\d{4}-\d{2}-\d{2}`, "g"},
		{`^\s+|\s+$`, "g"},
		{`foo|bar|baz|qux`, "i"},
		{`^/api/v(\d+)/users/([0-9a-f-]+)$`, "i"},
		{`\.min\.(js|css)$`, "i"},
		{`[A-Z][a-z]+(?:[A-Z][a-z]+)*`, ""},
		{`(?:\r\n|\r|\n)`, "g"},
	}

	unicode_cases := [?]Pattern_Case{
		{`^[\p{ID_Start}_$][\p{ID_Continue}$\u200C\u200D]*$`, "u"},
		{`\p{Script=Greek}+|\p{Script=Cyrillic}+|\p{Script=Han}+`, "gu"},
		{`\p{General_Category=Letter}\p{General_Category=Decimal_Number}*`, "u"},
		{`\P{ASCII}+`, "gu"},
		{`(?<word>\p{L}+)(?:\s+\k<word>)+`, "giu"},
		{`\A[\p{Lu}\p{Ll}\p{Lt}][\p{L}\p{Nd}_]*\z`, "u"},
	}

	v_mode_cases := [?]Pattern_Case{
		{`[\p{ASCII}--[0-9]--[_]]+`, "v"},
		{`[\p{Script_Extensions=Greek}&&\p{Letter}]+`, "v"},
		{`[\p{RGI_Emoji}\q{foo|bar|baz}]`, "gv"},
		{`[[a-zA-Z0-9]--[aeiouAEIOU]--[0-9]]+`, "v"},
		{`(?i-m:[\p{Decimal_Number}&&\p{ASCII}]+)`, "v"},
		{`[\q{a|bb|ccc}&&\p{Basic_Emoji}]`, "v"},
	}

	complex_cases := [?]Pattern_Case{
		// RFC-like email matcher
		{`^(?<local>[a-zA-Z0-9.!#$%&'*+/=?^_` + "`" + `{|}~-]+)@(?<domain>[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(?:\.[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)*)$`, ""},
		// URL matcher with named groups
		{`^(?<scheme>https?|ftp)://(?:(?<user>[^:@/\s]+)(?::(?<pass>[^@/\s]*))?@)?(?<host>[a-zA-Z0-9.-]+|\[[0-9a-fA-F:]+\])(?::(?<port>\d{1,5}))?(?<path>/[^\s?#]*)?(?:\?(?<query>[^\s#]*))?(?:#(?<frag>[^\s]*))?$`, "i"},
		// JS/TS tokenizer alternation
		{`(?<ws>\s+)|(?<comment>//[^\n]*|/\*[\s\S]*?\*/)|(?<str>"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*')|(?<num>0[xX][0-9a-fA-F_]+|0[bB][01_]+|0[oO][0-7_]+|\d+(?:\.\d+)?(?:[eE][+-]?\d+)?)|(?<id>[$_\p{ID_Start}][$\u200C\u200D\p{ID_Continue}]*)|(?<op>[+\-*/%&|^~!=<>?:]+|[(){}\[\],;.])`, "gu"},
		// SemVer 2.0.0
		{`^(?<major>0|[1-9]\d*)\.(?<minor>0|[1-9]\d*)\.(?<patch>0|[1-9]\d*)(?:-(?<prerelease>(?:0|[1-9]\d*|\d*[a-zA-Z-][0-9a-zA-Z-]*)(?:\.(?:0|[1-9]\d*|\d*[a-zA-Z-][0-9a-zA-Z-]*))*))?(?:\+(?<build>[0-9a-zA-Z-]+(?:\.[0-9a-zA-Z-]+)*))?$`, ""},
		// ES2025 duplicate named date alternatives + modifiers
		{`^(?:(?<y>\d{4})-(?<m>\d{2})-(?<d>\d{2})|(?<d>\d{2})/(?<m>\d{2})/(?<y>\d{4})|(?i:(?<m>jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec))\s+(?<d>\d{1,2}),\s*(?<y>\d{4}))$`, "u"},
	}

	suites := [?]Suite_Spec{
		{name = "regex_simple", cases = simple_cases[:], rounds = 20000},
		{name = "regex_unicode_props", cases = unicode_cases[:], rounds = 20000},
		{name = "regex_v_mode_sets", cases = v_mode_cases[:], rounds = 20000},
		{name = "regex_complex_realworld", cases = complex_cases[:], rounds = 10000},
	}

	for spec in suites {
		run_regex_bench(spec)
	}
}
