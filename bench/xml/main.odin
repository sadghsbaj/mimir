package main

import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"
import "mimir:arena"
import "mimir:source"
import sp "mimir:span"
import mimir_xml "../../packages/xml"

TARGET_CORPUS_BYTES :: 400 * 1024
WARMUP_ITERS        :: 3
TRIALS              :: 5
ITERS_PER_TRIAL     :: 10

Workload :: struct {
	name:     string,
	filename: string,
	text:     string,
}

Trial_Stats :: struct {
	median_mb_s: f64,
	best_mb_s:   f64,
	median_ms:   f64,
}

compute_stats :: proc(trial_ns: []f64, total_bytes_per_trial: f64) -> Trial_Stats {
	sorted := make([]f64, len(trial_ns), context.allocator)
	defer delete(sorted, context.allocator)
	copy(sorted, trial_ns)
	slice.sort(sorted)

	best_sec := sorted[0] / 1e9
	median_sec := sorted[len(sorted) / 2] / 1e9
	total_mb := total_bytes_per_trial / 1e6

	return Trial_Stats{
		median_mb_s = total_mb / median_sec,
		best_mb_s   = total_mb / best_sec,
		median_ms   = (median_sec * 1000.0) / f64(ITERS_PER_TRIAL),
	}
}

// =============================================================================
// 1. SVG Icon Sprite Sheet (~400 KiB: attributes, paths, namespaces, comments)
// =============================================================================

make_svg_icons_xml :: proc(allocator: mem.Allocator) -> string {
	sb, _ := strings.builder_make_len_cap(0, TARGET_CORPUS_BYTES + 8192, allocator)
	strings.write_string(&sb, `<?xml version="1.0" encoding="UTF-8"?>
<!-- Mimir UI Vector Icon Sprite Sheet -->
<svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" viewBox="0 0 24 24" width="24" height="24">
  <defs>
    <linearGradient id="accent-grad" x1="0%" y1="0%" x2="100%" y2="100%">
      <stop offset="0%" stop-color="#38bdf8" stop-opacity="1"/>
      <stop offset="100%" stop-color="#6366f1" stop-opacity="0.95"/>
    </linearGradient>
  </defs>
`)
	idx := 0
	for strings.builder_len(sb) < TARGET_CORPUS_BYTES {
		fmt.sbprintf(
			&sb,
			`  <symbol id="icon-%04d" viewBox="0 0 24 24" data-category="compiler" data-weight="regular">
    <title>Compiler Icon %04d</title>
    <g fill="none" stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round">
      <rect x="3" y="3" width="18" height="18" rx="3" ry="3"/>
      <path d="M7 9l3 3-3 3M13 15h4" opacity="0.92"/>
      <circle cx="17.5" cy="7.5" r="1.5" fill="url(#accent-grad)"/>
      <use xlink:href="#accent-grad" x="0" y="0"/>
    </g>
  </symbol>
`,
			idx, idx,
		)
		idx += 1
	}
	strings.write_string(&sb, "</svg>\n")
	return strings.to_string(sb)
}

// =============================================================================
// 2. Maven POM Config XML (~400 KiB: deeply structured build/dependency XML)
// =============================================================================

make_maven_pom_config_xml :: proc(allocator: mem.Allocator) -> string {
	sb, _ := strings.builder_make_len_cap(0, TARGET_CORPUS_BYTES + 8192, allocator)
	strings.write_string(&sb, `<?xml version="1.0" encoding="UTF-8"?>
<project xmlns="http://maven.apache.org/POM/4.0.0"
         xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"
         xsi:schemaLocation="http://maven.apache.org/POM/4.0.0 http://maven.apache.org/xsd/maven-4.0.0.xsd">
  <modelVersion>4.0.0</modelVersion>
  <groupId>dev.mimir.compiler</groupId>
  <artifactId>mimir-platform</artifactId>
  <version>2.4.0-SNAPSHOT</version>
  <packaging>pom</packaging>
  <properties>
    <project.build.sourceEncoding>UTF-8</project.build.sourceEncoding>
    <maven.compiler.release>21</maven.compiler.release>
    <junit.version>5.11.0</junit.version>
  </properties>
  <dependencies>
`)
	idx := 0
	for strings.builder_len(sb) < TARGET_CORPUS_BYTES - 1024 {
		fmt.sbprintf(
			&sb,
			`    <dependency>
      <groupId>dev.mimir.module</groupId>
      <artifactId>mimir-subpkg-%04d</artifactId>
      <version>1.%d.4</version>
      <scope>compile</scope>
      <optional>false</optional>
      <exclusions>
        <exclusion>
          <groupId>commons-logging</groupId>
          <artifactId>commons-logging</artifactId>
        </exclusion>
      </exclusions>
    </dependency>
`,
			idx, idx % 10,
		)
		idx += 1
	}
	strings.write_string(&sb, `  </dependencies>
  <build>
    <plugins>
      <plugin>
        <groupId>org.apache.maven.plugins</groupId>
        <artifactId>maven-compiler-plugin</artifactId>
        <version>3.13.0</version>
        <configuration>
          <release>21</release>
          <parameters>true</parameters>
        </configuration>
      </plugin>
    </plugins>
  </build>
</project>
`)
	return strings.to_string(sb)
}

// =============================================================================
// 3. RSS / Atom Feed XML (~400 KiB: text-heavy + XML entities + namespaces)
// =============================================================================

make_rss_atom_feed_xml :: proc(allocator: mem.Allocator) -> string {
	sb, _ := strings.builder_make_len_cap(0, TARGET_CORPUS_BYTES + 8192, allocator)
	strings.write_string(&sb, `<?xml version="1.0" encoding="UTF-8"?>
<feed xmlns="http://www.w3.org/2005/Atom" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:media="http://search.yahoo.com/mrss/" xml:lang="en">
  <title>Mimir Engineering &amp; Compiler Notes</title>
  <subtitle>Zero-copy parsers, SIMD scanners &amp; arena architectures &#x2014; ARM64 benchmarks</subtitle>
  <id>urn:uuid:60a76c80-d399-11d9-b93c-0003939e0af6</id>
  <updated>2026-12-18T19:00:00Z</updated>
  <link rel="self" type="application/atom+xml" href="https://mimir.internal/feed.xml"/>
`)
	idx := 0
	for strings.builder_len(sb) < TARGET_CORPUS_BYTES {
		fmt.sbprintf(
			&sb,
			`  <entry>
    <title type="text">Release %04d: &lt;NEON&gt; SIMD &amp; &quot;Zero-Copy&quot; Arena AST</title>
    <id>urn:mimir:post:%04d</id>
    <updated>2026-12-18T12:%02d:00Z</updated>
    <author><name>Mimir Core Team</name><email>core@mimir.internal</email></author>
    <dc:creator>compiler-bot</dc:creator>
    <category term="compilers" label="Compilers &amp; Tooling"/>
    <summary type="html">&lt;p&gt;Post #%04d covers &lt;code&gt;u8x16&lt;/code&gt; NEON scanning, &amp;apos;strict&amp;apos; UTF-8 validation, and O(1) duplicate attribute hashing &#x2014; zero heap leaks.&lt;/p&gt;</summary>
    <media:thumbnail url="https://mimir.internal/img/%04d.png" width="640" height="360"/>
  </entry>
`,
			idx, idx, idx % 60, idx, idx,
		)
		idx += 1
	}
	strings.write_string(&sb, "</feed>\n")
	return strings.to_string(sb)
}

// =============================================================================
// 4. Deep Namespaces XML (~400 KiB: SOAP/enterprise, shadowing & unbinding)
// =============================================================================

make_deep_namespaces_xml :: proc(allocator: mem.Allocator) -> string {
	sb, _ := strings.builder_make_len_cap(0, TARGET_CORPUS_BYTES + 8192, allocator)
	strings.write_string(&sb, `<?xml version="1.0" encoding="UTF-8"?>
<soap:Envelope xmlns:soap="http://www.w3.org/2003/05/soap-envelope"
               xmlns:wsse="http://docs.oasis-open.org/wss/2004/01/oasis-200401-wss-wssecurity-secext-1.0.xsd"
               xmlns:m="urn:mimir:telemetry:v2"
               xmlns:t="urn:mimir:types:v1">
  <soap:Header>
    <wsse:Security soap:mustUnderstand="true">
      <wsse:UsernameToken><wsse:Username>service-node-01</wsse:Username></wsse:UsernameToken>
    </wsse:Security>
  </soap:Header>
  <soap:Body>
    <m:BatchReport xmlns="urn:mimir:default:v1" m:region="eu-central-1">
`)
	idx := 0
	for strings.builder_len(sb) < TARGET_CORPUS_BYTES {
		fmt.sbprintf(
			&sb,
			`      <m:SpanRecord t:id="sp-%05d" t:severity="info" xml:space="preserve">
        <meta xmlns="urn:mimir:meta:v2" xmlns:t="urn:mimir:types:v2">
          <service t:code="200" t:unit="ns">parser-xml</service>
          <payload xmlns="">
            <rawMetric name="throughput_mbs" value="842.5"/>
            <m:MetricTag t:key="arch" t:val="arm64"/>
          </payload>
        </meta>
      </m:SpanRecord>
`,
			idx,
		)
		idx += 1
	}
	strings.write_string(&sb, `    </m:BatchReport>
  </soap:Body>
</soap:Envelope>
`)
	return strings.to_string(sb)
}

// =============================================================================
// 5. CDATA & AI Prompts XML (~400 KiB: agent conversations, Markdown, CDATA)
// =============================================================================

make_cdata_ai_prompts_xml :: proc(allocator: mem.Allocator) -> string {
	sb, _ := strings.builder_make_len_cap(0, TARGET_CORPUS_BYTES + 8192, allocator)
	strings.write_string(&sb, `<?xml version="1.0" encoding="UTF-8"?>
<prompt_session version="1.0" model="mimir-agent">
  <system role="compiler_architect">
## Core Rules
- Preserve exact byte spans across XML, Markdown, HTML, CSS, JSON, and JS/TS.
- Never allocate from implicit context.allocator inside library parsers.
  </system>
`)
	idx := 0
	for strings.builder_len(sb) < TARGET_CORPUS_BYTES {
		fmt.sbprintf(
			&sb,
			`  <turn id="%04d" role="assistant">
    <instructions priority="high">
### Step %04d: Verify SIMD Boundary Invariants
1. Validate UTF-8 and XML 1.0 Char ranges in one NEON pass.
2. Hand off exact body_span offsets to downstream parsers.
    </instructions>
    <tool_call name="edit_file" target="packages/xml/parser.odin">
      <patch><![CDATA[
if a < b && c > d && raw[i] != '<' {
    // Literal <tags> & &entities; stay untouched inside CDATA!
    return sp.from_bounds(base + u32(start), base + u32(end))
}
]]></patch>
    </tool_call>
    <tool_result status="ok" duration_ms="14">All 19 unit and ASan tests passed.</tool_result>
  </turn>
`,
			idx, idx,
		)
		idx += 1
	}
	strings.write_string(&sb, "</prompt_session>\n")
	return strings.to_string(sb)
}

bench_mimir_xml :: proc(sf: ^source.Source_File) -> (Trial_Stats, u32, f64) {
	a: arena.Arena
	assert(arena.init(&a, arena.Arena_Options{
		mode         = .Static_VM,
		reserve_size = 64 * mem.Megabyte,
		commit_size  = 4 * mem.Megabyte,
	}) == nil)
	defer arena.destroy(&a)

	sink: u64
	node_count: u32
	arena_used: uint

	for r in 0 ..< WARMUP_ITERS {
		arena.reset(&a)
		res := mimir_xml.parse(&a, sf, nil, mimir_xml.XML_OPTIONS_DEFAULT)
		assert(!res.has_errors && !res.oom_hit && res.doc != nil, "XML fixture failed to parse cleanly")
		if r == 0 {
			node_count = res.doc.node_count
			arena_used = arena.total_used(&a)
		}
		sink += u64(res.doc.node_count)
	}

	trials: [TRIALS]f64
	for tr in 0 ..< TRIALS {
		t0 := time.tick_now()
		for _ in 0 ..< ITERS_PER_TRIAL {
			arena.reset(&a)
			res := mimir_xml.parse(&a, sf, nil, mimir_xml.XML_OPTIONS_DEFAULT)
			sink += u64(res.doc.node_count)
		}
		trials[tr] = f64(time.duration_nanoseconds(time.tick_since(t0)))
	}
	if sink == 0xFFFFFFFFFFFFFFFF {
		fmt.println(sink)
	}

	ratio := f64(arena_used) / f64(len(sf.text))
	return compute_stats(trials[:], f64(len(sf.text)) * f64(ITERS_PER_TRIAL)), node_count, ratio
}

dump_fixtures :: proc(dir: string, workloads: []Workload) {
	if !os.exists(dir) {
		mk_err := os.make_directory_all(dir)
		if mk_err != nil {
			fmt.eprintfln("error: failed to create fixture directory %q: %v", dir, mk_err)
			os.exit(1)
		}
	}
	for w in workloads {
		path := fmt.tprintf("%s/%s", dir, w.filename)
		werr := os.write_entire_file(path, transmute([]u8)w.text)
		if werr != nil {
			fmt.eprintfln("error: failed to write %q: %v", path, werr)
			os.exit(1)
		}
		fmt.printfln("[dump] %s (%d bytes)", path, len(w.text))
	}
}

main :: proc() {
	dump_dir := ""
	dump_only := false

	args := os.args[1:]
	for i := 0; i < len(args); i += 1 {
		if args[i] == "--dump-fixtures" && i + 1 < len(args) {
			dump_dir = args[i + 1]
			i += 1
		} else if args[i] == "--dump-only" {
			dump_only = true
		}
	}

	workloads := [5]Workload{
		{
			name     = "svg_icons_xml",
			filename = "svg_icons_xml.xml",
			text     = make_svg_icons_xml(context.allocator),
		},
		{
			name     = "maven_pom_config_xml",
			filename = "maven_pom_config_xml.xml",
			text     = make_maven_pom_config_xml(context.allocator),
		},
		{
			name     = "rss_atom_feed_xml",
			filename = "rss_atom_feed_xml.xml",
			text     = make_rss_atom_feed_xml(context.allocator),
		},
		{
			name     = "deep_namespaces_xml",
			filename = "deep_namespaces_xml.xml",
			text     = make_deep_namespaces_xml(context.allocator),
		},
		{
			name     = "cdata_ai_prompts_xml",
			filename = "cdata_ai_prompts_xml.xml",
			text     = make_cdata_ai_prompts_xml(context.allocator),
		},
	}
	defer {
		for w in workloads {
			delete(w.text, context.allocator)
		}
	}

	if len(dump_dir) > 0 {
		dump_fixtures(dump_dir, workloads[:])
		if dump_only {
			return
		}
	}

	fmt.println("==============================================================================================")
	fmt.println("Mimir XML 1.0 + Namespaces 1.0 Benchmark (ARM64 NEON, -o:speed, 5 trials x 10 iters)")
	fmt.println("==============================================================================================")
	fmt.printfln(
		"%-24s %9s %7s | %11s %11s | %8s | %7s",
		"Workload", "Bytes", "Nodes", "mimir med", "mimir best", "ms/iter", "ArenaX",
	)
	fmt.println("----------------------------------------------------------------------------------------------")

	for w in workloads {
		sf, sf_err := source.from_string(sp.SOURCE_ID_FIRST, w.filename, w.text, {})
		assert(sf_err == nil, "source.from_string failed")
		stats, nodes, arena_x := bench_mimir_xml(&sf)
		fmt.printfln(
			"%-24s %9d %7d | %8.1f MB/s %8.1f MB/s | %6.2fms | %5.2fx",
			w.name, len(w.text), nodes, stats.median_mb_s, stats.best_mb_s, stats.median_ms, arena_x,
		)
	}
	fmt.println("==============================================================================================")
}
