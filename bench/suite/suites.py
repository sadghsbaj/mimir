"""Declarative registry of all 15 Mimir benchmark suites and their exact cases.

Python 3 stdlib only. Shared by fixtures.py, runner.py, and test_runner.py.
"""

from __future__ import annotations

from dataclasses import dataclass
from typing import Optional


@dataclass(frozen=True)
class CaseSpec:
    """One benchmark case within a suite."""

    name: str
    fixture: str  # Relative path inside the fixture root
    competitors: tuple[str, ...]
    rounds: int = 15
    extra_kind: str = ""  # "" | "physical_cores" | "ts_lib_dir"
    pass_competitor_arg: bool = False  # Pass competitor name as arg 5 to Rust driver


@dataclass(frozen=True)
class SuiteSpec:
    """Declarative specification for one benchmark suite."""

    name: str
    description: str
    driver: str  # "rust" | "tsgo" | "astro_rs" | "node" | "node_cold_cli"
    mode: str  # "inproc" | "cold_cli"
    trials: int  # Outer interleaved A/B trials
    warmup: int  # Unmeasured warmup runs per tool (Cold-CLI)
    expected_diags: Optional[int]
    verify_sink: bool
    fairness_note: str
    cases: tuple[CaseSpec, ...]


SUITES: tuple[SuiteSpec, ...] = (
    SuiteSpec(
        name="core",
        description="JS/TS/JSX/TSX parse, compiler E2E, linter E2E, and 1000-file parallel batch vs Oxc",
        driver="rust",
        mode="inproc",
        trials=3,
        warmup=0,
        expected_diags=0,
        verify_sink=True,
        fairness_note="Mimir validates RegExps; Oxc ParseOptions::default() skips RegExp validation (favors Oxc).",
        cases=(
            CaseSpec("parse_js_500k", "core/sample_500k.js", ("oxc",), rounds=15),
            CaseSpec("parse_minified_js_500k", "core/minified_500k.js", ("oxc",), rounds=15),
            CaseSpec("parse_ts_500k", "core/sample_500k.ts", ("oxc",), rounds=15),
            CaseSpec("parse_tsx_500k", "core/sample_500k.tsx", ("oxc",), rounds=15),
            CaseSpec("parse_jsx_500k", "core/sample_500k.jsx", ("oxc",), rounds=15),
            CaseSpec("parse_large_ts_2mb", "core/large_2mb.ts", ("oxc",), rounds=6),
            CaseSpec("e2e_compiler_js_500k", "core/sample_500k.js", ("oxc",), rounds=12),
            CaseSpec("e2e_compiler_minified_js_500k", "core/minified_500k.js", ("oxc",), rounds=12),
            CaseSpec("e2e_compiler_ts_500k", "core/sample_500k.ts", ("oxc",), rounds=12),
            CaseSpec("e2e_compiler_tsx_500k", "core/sample_500k.tsx", ("oxc",), rounds=12),
            CaseSpec("e2e_compiler_jsx_500k", "core/sample_500k.jsx", ("oxc",), rounds=12),
            CaseSpec("e2e_compiler_large_ts_2mb", "core/large_2mb.ts", ("oxc",), rounds=5),
            CaseSpec("e2e_linter_js_500k", "core/sample_500k.js", ("oxc",), rounds=12),
            CaseSpec("e2e_linter_ts_500k", "core/sample_500k.ts", ("oxc",), rounds=12),
            CaseSpec("e2e_linter_tsx_500k", "core/sample_500k.tsx", ("oxc",), rounds=12),
            CaseSpec("e2e_linter_large_ts_2mb", "core/large_2mb.ts", ("oxc",), rounds=5),
            CaseSpec(
                "batch_e2e_1000",
                "core/batch_1000",
                ("oxc",),
                rounds=5,
                extra_kind="physical_cores",
            ),
        ),
    ),
    SuiteSpec(
        name="check",
        description="Cold-CLI strict ES2022 TypeScript typechecking vs tsgo",
        driver="tsgo",
        mode="cold_cli",
        trials=5,
        warmup=1,
        expected_diags=0,
        verify_sink=False,
        fairness_note="Both run cold-CLI with strict ES2022 + skipLibCheck + noEmit; Mimir reads TS src/lib from disk while tsgo embeds libs (favors tsgo).",
        cases=(
            CaseSpec("ts_project_100", "check/ts_project_100/tsconfig.json", ("tsgo",), rounds=1, extra_kind="ts_lib_dir"),
            CaseSpec("ts_project_500", "check/ts_project_500/tsconfig.json", ("tsgo",), rounds=1, extra_kind="ts_lib_dir"),
        ),
    ),
    SuiteSpec(
        name="svelte",
        description="Svelte 5 runes SFC parsing vs svelte/compiler (Node)",
        driver="node",
        mode="inproc",
        trials=3,
        warmup=0,
        expected_diags=0,
        verify_sink=False,
        fairness_note="Mimir parses full Svelte 5 + embedded TS/CSS; svelte/compiler runs in V8 with warmup.",
        cases=(
            CaseSpec("parse_dashboard_500k", "svelte/dashboard_500k.svelte", ("svelte",), rounds=10),
            CaseSpec("parse_template_heavy_500k", "svelte/template_heavy_500k.svelte", ("svelte",), rounds=10),
        ),
    ),
    SuiteSpec(
        name="svelte-check",
        description="Cold-CLI Svelte 5 + TypeScript project typechecking vs svelte-check (Node)",
        driver="node_cold_cli",
        mode="cold_cli",
        trials=3,
        warmup=1,
        expected_diags=0,
        verify_sink=False,
        fairness_note="Both run cold-CLI typechecking 50 strict Svelte 5 + TS files with 0 diagnostics.",
        cases=(
            CaseSpec(
                "svelte_project_50",
                "svelte-check/svelte_project_50/tsconfig.json",
                ("svelte-check",),
                rounds=1,
                extra_kind="ts_lib_dir",
            ),
        ),
    ),
    SuiteSpec(
        name="astro",
        description="Astro template + frontmatter parsing vs astro-compiler-rs",
        driver="astro_rs",
        mode="inproc",
        trials=3,
        warmup=0,
        expected_diags=0,
        verify_sink=False,
        fairness_note="Mimir parses frontmatter TS + embedded JS/CSS; astro-compiler-rs skips CSS parsing (favors astro-compiler-rs).",
        cases=(
            CaseSpec("parse_dashboard_500k", "astro/dashboard_500k.astro", ("astro-compiler-rs",), rounds=10),
            CaseSpec("parse_component_heavy_500k", "astro/component_heavy_500k.astro", ("astro-compiler-rs",), rounds=10),
        ),
    ),
    SuiteSpec(
        name="astro-check",
        description="Cold-CLI Astro + TypeScript project typechecking vs @astrojs/check (Node)",
        driver="node_cold_cli",
        mode="cold_cli",
        trials=3,
        warmup=1,
        expected_diags=0,
        verify_sink=False,
        fairness_note="Both run cold-CLI typechecking 50 strict Astro + TS files with 0 diagnostics.",
        cases=(
            CaseSpec(
                "astro_project_50",
                "astro-check/astro_project_50/tsconfig.json",
                ("astro-check",),
                rounds=1,
                extra_kind="ts_lib_dir",
            ),
        ),
    ),
    SuiteSpec(
        name="css",
        description="Modern CSS lexing (vs cssparser) and parsing (vs lightningcss)",
        driver="rust",
        mode="inproc",
        trials=3,
        warmup=0,
        expected_diags=0,
        verify_sink=False,
        fairness_note="Lex cases compare raw CSS tokenizers (cssparser); parse cases compare full modern CSS AST parsing (lightningcss).",
        cases=(
            CaseSpec("lex_modern_400k", "css/modern_400k.css", ("cssparser",), rounds=20, pass_competitor_arg=True),
            CaseSpec("lex_minified_400k", "css/minified_400k.css", ("cssparser",), rounds=20, pass_competitor_arg=True),
            CaseSpec("parse_modern_400k", "css/modern_400k.css", ("lightningcss",), rounds=15, pass_competitor_arg=True),
            CaseSpec("parse_minified_400k", "css/minified_400k.css", ("lightningcss",), rounds=15, pass_competitor_arg=True),
            CaseSpec("parse_utility_400k", "css/utility_400k.css", ("lightningcss",), rounds=15, pass_competitor_arg=True),
            CaseSpec("parse_selector_400k", "css/selector_400k.css", ("lightningcss",), rounds=15, pass_competitor_arg=True),
        ),
    ),
    SuiteSpec(
        name="html",
        description="WHATWG HTML5 parsing vs html5ever",
        driver="rust",
        mode="inproc",
        trials=3,
        warmup=0,
        expected_diags=0,
        verify_sink=False,
        fairness_note="Both implement WHATWG HTML5 tokenization and tree construction.",
        cases=(
            CaseSpec("parse_spa_500k", "html/spa_500k.html", ("html5ever",), rounds=15),
            CaseSpec("parse_entity_heavy_500k", "html/entity_heavy_500k.html", ("html5ever",), rounds=15),
            CaseSpec("parse_table_500k", "html/table_500k.html", ("html5ever",), rounds=15),
        ),
    ),
    SuiteSpec(
        name="json",
        description="JSON & JSONC parsing vs serde_json, simd_json, and jsonc_parser",
        driver="rust",
        mode="inproc",
        trials=3,
        warmup=0,
        expected_diags=0,
        verify_sink=False,
        fairness_note="Mimir builds a full span-preserving AST; serde_json/simd_json build Values without spans (favors serde_json/simd_json).",
        cases=(
            CaseSpec(
                "parse_api_objects_400k",
                "json/api_objects_400k.json",
                ("serde_json", "simd_json"),
                rounds=25,
                pass_competitor_arg=True,
            ),
            CaseSpec(
                "parse_geo_floats_400k",
                "json/geo_floats_400k.json",
                ("serde_json", "simd_json"),
                rounds=25,
                pass_competitor_arg=True,
            ),
            CaseSpec(
                "parse_minified_ast_400k",
                "json/minified_ast_400k.json",
                ("serde_json", "simd_json"),
                rounds=25,
                pass_competitor_arg=True,
            ),
            CaseSpec(
                "parse_tsconfig_jsonc_400k",
                "json/tsconfig_jsonc_400k.jsonc",
                ("jsonc_parser",),
                rounds=25,
                pass_competitor_arg=True,
            ),
        ),
    ),
    SuiteSpec(
        name="yaml",
        description="YAML 1.2 parsing vs saphyr and libyaml",
        driver="rust",
        mode="inproc",
        trials=3,
        warmup=0,
        expected_diags=0,
        verify_sink=False,
        fairness_note="Mimir and saphyr produce full YAML 1.2 trees with spans; libyaml is a C event-stream parser (favors libyaml).",
        cases=(
            CaseSpec(
                "parse_github_actions_400k",
                "yaml/github_actions_400k.yaml",
                ("saphyr", "libyaml"),
                rounds=15,
                pass_competitor_arg=True,
            ),
            CaseSpec(
                "parse_k8s_multidoc_400k",
                "yaml/k8s_multidoc_400k.yaml",
                ("saphyr", "libyaml"),
                rounds=15,
                pass_competitor_arg=True,
            ),
            CaseSpec(
                "parse_openapi_400k",
                "yaml/openapi_400k.yaml",
                ("saphyr", "libyaml"),
                rounds=15,
                pass_competitor_arg=True,
            ),
        ),
    ),
    SuiteSpec(
        name="xml",
        description="XML 1.0 DOM parsing vs roxmltree",
        driver="rust",
        mode="inproc",
        trials=3,
        warmup=0,
        expected_diags=0,
        verify_sink=False,
        fairness_note="Both build read-only XML DOM trees with zero-copy slices and namespace/entity validation.",
        cases=(
            CaseSpec("parse_svg_icons_400k", "xml/svg_icons_400k.xml", ("roxmltree",), rounds=20),
            CaseSpec("parse_maven_pom_400k", "xml/maven_pom_400k.xml", ("roxmltree",), rounds=20),
            CaseSpec("parse_rss_feed_400k", "xml/rss_feed_400k.xml", ("roxmltree",), rounds=20),
            CaseSpec("parse_cdata_400k", "xml/cdata_400k.xml", ("roxmltree",), rounds=20),
        ),
    ),
    SuiteSpec(
        name="md",
        description="CommonMark + GFM parsing and HTML rendering vs pulldown-cmark",
        driver="rust",
        mode="inproc",
        trials=3,
        warmup=0,
        expected_diags=0,
        verify_sink=False,
        fairness_note="Both enable GFM extensions; Mimir builds a full AST while pulldown-cmark streams events (favors pulldown_cmark on parse).",
        cases=(
            CaseSpec("parse_gfm_docs_500k", "md/gfm_docs_500k.md", ("pulldown_cmark",), rounds=15),
            CaseSpec("parse_prose_links_500k", "md/prose_links_500k.md", ("pulldown_cmark",), rounds=15),
            CaseSpec("html_gfm_docs_500k", "md/gfm_docs_500k.md", ("pulldown_cmark",), rounds=15),
            CaseSpec("html_prose_links_500k", "md/prose_links_500k.md", ("pulldown_cmark",), rounds=15),
        ),
    ),
    SuiteSpec(
        name="toml",
        description="TOML 1.0 parsing vs Rust toml crate",
        driver="rust",
        mode="inproc",
        trials=3,
        warmup=0,
        expected_diags=0,
        verify_sink=False,
        fairness_note="Mimir builds a span-preserving TOML 1.0 AST; Rust toml crate deserializes into toml::Table.",
        cases=(
            CaseSpec("parse_cargo_workspace_400k", "toml/cargo_workspace_400k.toml", ("toml",), rounds=15),
            CaseSpec("parse_nested_config_400k", "toml/nested_config_400k.toml", ("toml",), rounds=15),
        ),
    ),
    SuiteSpec(
        name="fmt",
        description="Multi-language formatting vs Biome & oxfmt (JS/TS/JSX/TSX), Biome & lightningcss (CSS), Biome & serde_json (JSON), Biome & markup_fmt (HTML), dprint-md (Markdown), and toml (TOML)",
        driver="rust",
        mode="inproc",
        trials=3,
        warmup=0,
        expected_diags=0,
        verify_sink=False,
        fairness_note=(
            "Same line_width=100, indent=2 spaces, double quotes, semicolons=always, trailing_commas=all, html_whitespace=css. "
            "JS/TS/JSX/TSX, CSS, JSON, HTML compare full Wadler-Lindig formatters (Mimir vs Biome, oxfmt, markup_fmt); "
            "Markdown compares Mimir vs dprint-md. Mimir also formats embedded <style>/<script> in HTML and fenced ```ts blocks "
            "in Markdown while Biome HTML, markup_fmt, and dprint-md pass embedded blocks through raw (favors competitors); "
            "lightningcss/serde_json/toml pretty-print without Wadler-Lindig wrapping (favors competitors)."
        ),
        cases=(
            CaseSpec("fmt_js_500k", "core/sample_500k.js", ("biome", "oxfmt"), rounds=10, pass_competitor_arg=True),
            CaseSpec("fmt_ts_500k", "core/sample_500k.ts", ("biome", "oxfmt"), rounds=10, pass_competitor_arg=True),
            CaseSpec("fmt_tsx_500k", "core/sample_500k.tsx", ("biome", "oxfmt"), rounds=10, pass_competitor_arg=True),
            CaseSpec("fmt_jsx_500k", "core/sample_500k.jsx", ("biome", "oxfmt"), rounds=10, pass_competitor_arg=True),
            CaseSpec("fmt_css_400k", "css/modern_400k.css", ("biome", "lightningcss"), rounds=10, pass_competitor_arg=True),
            CaseSpec("fmt_json_400k", "json/api_objects_400k.json", ("biome", "serde_json"), rounds=15, pass_competitor_arg=True),
            CaseSpec("fmt_html_500k", "html/spa_500k.html", ("biome", "markup_fmt"), rounds=10, pass_competitor_arg=True),
            CaseSpec("fmt_md_500k", "md/gfm_docs_500k.md", ("dprint-md",), rounds=10, pass_competitor_arg=True),
            CaseSpec("fmt_toml_400k", "toml/cargo_workspace_400k.toml", ("toml",), rounds=15, pass_competitor_arg=True),
        ),
    ),
    SuiteSpec(
        name="lint",
        description="Multi-language linting vs Biome & oxlint (JS/TS/JSX/TSX), Biome (CSS), and typos (code-aware spellcheck)",
        driver="rust",
        mode="inproc",
        trials=3,
        warmup=0,
        expected_diags=None,
        verify_sink=False,
        fairness_note=(
            "JS/TS/JSX/TSX: Mimir runs all 38 built-in rules (lint_js.lint_source) + inline suppression check "
            "(lint_core.apply_suppressions) with reusable scratch_arena; Biome runs recommended lint rules "
            "(biome_js_analyze); oxlint runs default correctness rules (oxc_linter ConfigStoreBuilder::default()). "
            "CSS: Mimir runs lint_web.lint_css_source + inline suppressions vs Biome recommended CSS lint rules "
            "(biome_css_analyze). Typos: Mimir runs dialect-aware lint_typos.lint_typos vs Rust typos + typos-dict."
        ),
        cases=(
            CaseSpec("lint_js_500k", "core/sample_500k.js", ("biome", "oxlint"), rounds=10, pass_competitor_arg=True),
            CaseSpec("lint_ts_500k", "core/sample_500k.ts", ("biome", "oxlint"), rounds=10, pass_competitor_arg=True),
            CaseSpec("lint_tsx_500k", "core/sample_500k.tsx", ("biome", "oxlint"), rounds=10, pass_competitor_arg=True),
            CaseSpec("lint_jsx_500k", "core/sample_500k.jsx", ("biome", "oxlint"), rounds=10, pass_competitor_arg=True),
            CaseSpec("lint_css_400k", "css/modern_400k.css", ("biome",), rounds=15, pass_competitor_arg=True),
            CaseSpec("lint_typos_ts_500k", "core/sample_500k.ts", ("typos",), rounds=15, pass_competitor_arg=True),
            CaseSpec("lint_typos_md_500k", "md/gfm_docs_500k.md", ("typos",), rounds=15, pass_competitor_arg=True),
        ),
    ),
)

SUITE_BY_NAME: dict[str, SuiteSpec] = {s.name: s for s in SUITES}
SUITE_NAMES: tuple[str, ...] = tuple(s.name for s in SUITES)


def resolve_suites(selector: str | list[str] | None) -> list[SuiteSpec]:
    """Resolve 'all', None, or comma-separated suite names to ordered SuiteSpecs."""
    if selector is None:
        return list(SUITES)
    if isinstance(selector, str):
        raw = [part.strip() for part in selector.split(",") if part.strip()]
    else:
        raw = []
        for item in selector:
            raw.extend(part.strip() for part in item.split(",") if part.strip())

    if not raw or "all" in raw:
        return list(SUITES)

    unknown = [name for name in raw if name not in SUITE_BY_NAME]
    if unknown:
        valid = ", ".join(SUITE_NAMES)
        raise ValueError(f"Unknown suite(s): {', '.join(unknown)} (valid: all, {valid})")

    selected: list[SuiteSpec] = []
    seen: set[str] = set()
    for name in raw:
        if name not in seen:
            seen.add(name)
            selected.append(SUITE_BY_NAME[name])
    return selected


def filter_cases(suite: SuiteSpec, case_filter: str | None) -> list[CaseSpec]:
    """Filter cases within a suite by exact name or comma-separated substring match."""
    if not case_filter:
        return list(suite.cases)
    needles = [p.strip() for p in case_filter.split(",") if p.strip()]
    if not needles:
        return list(suite.cases)
    out: list[CaseSpec] = []
    for c in suite.cases:
        if any(n == c.name or n in c.name for n in needles):
            out.append(c)
    return out
