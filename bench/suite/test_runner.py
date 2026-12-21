"""Unit & integration tests for Mimir's unified benchmark platform (Track A).

Run via: python3 -m unittest bench/suite/test_runner.py
Python 3 stdlib only.
"""

from __future__ import annotations

import contextlib
import io
import json
import os
from pathlib import Path
import stat
import sys
import tempfile
import tomllib
import unittest
import xml.etree.ElementTree as ET

SUITE_DIR = Path(__file__).resolve().parent
if str(SUITE_DIR) not in sys.path:
    sys.path.insert(0, str(SUITE_DIR))

import fixtures  # noqa: E402
import runner  # noqa: E402
import schema  # noqa: E402
import suites  # noqa: E402


class TestSuitesRegistry(unittest.TestCase):
    def test_all_15_suites_present_with_exact_names(self) -> None:
        expected = (
            "core",
            "check",
            "svelte",
            "svelte-check",
            "astro",
            "astro-check",
            "css",
            "html",
            "json",
            "yaml",
            "xml",
            "md",
            "toml",
            "fmt",
            "lint",
        )
        self.assertEqual(suites.SUITE_NAMES, expected)
        self.assertEqual(len(suites.SUITES), 15)

    def test_exact_case_names_and_multi_competitor_contracts(self) -> None:
        core_cases = [c.name for c in suites.SUITE_BY_NAME["core"].cases]
        self.assertEqual(
            core_cases,
            [
                "parse_js_500k",
                "parse_minified_js_500k",
                "parse_ts_500k",
                "parse_tsx_500k",
                "parse_jsx_500k",
                "parse_large_ts_2mb",
                "e2e_compiler_js_500k",
                "e2e_compiler_minified_js_500k",
                "e2e_compiler_ts_500k",
                "e2e_compiler_tsx_500k",
                "e2e_compiler_jsx_500k",
                "e2e_compiler_large_ts_2mb",
                "e2e_linter_js_500k",
                "e2e_linter_ts_500k",
                "e2e_linter_tsx_500k",
                "e2e_linter_large_ts_2mb",
                "batch_e2e_1000",
            ],
        )
        self.assertTrue(suites.SUITE_BY_NAME["core"].verify_sink)
        self.assertEqual(suites.SUITE_BY_NAME["core"].cases[-1].extra_kind, "physical_cores")

        fmt_cases = [c.name for c in suites.SUITE_BY_NAME["fmt"].cases]
        self.assertEqual(
            fmt_cases,
            [
                "fmt_js_500k",
                "fmt_ts_500k",
                "fmt_tsx_500k",
                "fmt_jsx_500k",
                "fmt_css_400k",
                "fmt_json_400k",
                "fmt_html_500k",
                "fmt_md_500k",
                "fmt_toml_400k",
            ],
        )
        expected_fmt_competitors = {
            "fmt_js_500k": ("biome", "oxfmt"),
            "fmt_ts_500k": ("biome", "oxfmt"),
            "fmt_tsx_500k": ("biome", "oxfmt"),
            "fmt_jsx_500k": ("biome", "oxfmt"),
            "fmt_css_400k": ("biome", "lightningcss"),
            "fmt_json_400k": ("biome", "serde_json"),
            "fmt_html_500k": ("biome", "markup_fmt"),
            "fmt_md_500k": ("dprint-md",),
            "fmt_toml_400k": ("toml",),
        }
        for fmt_case in suites.SUITE_BY_NAME["fmt"].cases:
            self.assertEqual(
                fmt_case.competitors,
                expected_fmt_competitors[fmt_case.name],
                f"fmt/{fmt_case.name} competitors mismatch",
            )

        lint_cases = [c.name for c in suites.SUITE_BY_NAME["lint"].cases]
        self.assertEqual(
            lint_cases,
            [
                "lint_js_500k",
                "lint_ts_500k",
                "lint_tsx_500k",
                "lint_jsx_500k",
                "lint_css_400k",
                "lint_typos_ts_500k",
                "lint_typos_md_500k",
            ],
        )
        expected_lint_competitors = {
            "lint_js_500k": ("biome", "oxlint"),
            "lint_ts_500k": ("biome", "oxlint"),
            "lint_tsx_500k": ("biome", "oxlint"),
            "lint_jsx_500k": ("biome", "oxlint"),
            "lint_css_400k": ("biome",),
            "lint_typos_ts_500k": ("typos",),
            "lint_typos_md_500k": ("typos",),
        }
        for lint_case in suites.SUITE_BY_NAME["lint"].cases:
            self.assertEqual(
                lint_case.competitors,
                expected_lint_competitors[lint_case.name],
                f"lint/{lint_case.name} competitors mismatch",
            )

        # Multi-competitor Rust suites must pass competitor name as arg 5.
        for suite_name in ("css", "json", "yaml", "fmt", "lint"):
            for case in suites.SUITE_BY_NAME[suite_name].cases:
                self.assertTrue(
                    case.pass_competitor_arg,
                    f"{suite_name}/{case.name} must set pass_competitor_arg=True",
                )

        # Cold-CLI suites must have rounds=1 and warmup>=1.
        for suite_name in ("check", "svelte-check", "astro-check"):
            spec = suites.SUITE_BY_NAME[suite_name]
            self.assertEqual(spec.mode, "cold_cli")
            self.assertGreaterEqual(spec.warmup, 1)
            for case in spec.cases:
                self.assertEqual(case.rounds, 1)

    def test_every_case_fixture_has_builder(self) -> None:
        for spec in suites.SUITES:
            for case in spec.cases:
                self.assertIn(
                    case.fixture,
                    fixtures.FIXTURE_BUILDERS,
                    f"Missing fixture builder for {spec.name}/{case.name} -> {case.fixture}",
                )

    def test_resolve_suites_and_filter_cases(self) -> None:
        self.assertEqual(len(suites.resolve_suites("all")), 15)
        subset = suites.resolve_suites("core,json,core")
        self.assertEqual([s.name for s in subset], ["core", "json"])
        with self.assertRaises(ValueError):
            suites.resolve_suites("core,nonexistent")

        filtered = suites.filter_cases(suites.SUITE_BY_NAME["css"], "lex_")
        self.assertEqual([c.name for c in filtered], ["lex_modern_400k", "lex_minified_400k"])


class TestSchemaAndBaselineDiff(unittest.TestCase):
    def test_parse_driver_json_line_and_errors(self) -> None:
        line = (
            '{"tool":"mimir","competitor":"mimir","suite":"core","case":"e2e_compiler_ts_500k",'
            '"bytes":525398,"rounds":20,"median_ms":8.191,"min_ms":8.050,"max_ms":8.420,'
            '"mb_s":64.15,"peak_rss_mib":14.20,"arena_mib":6.87,"diags":0,"sink":375260}'
        )
        sample = schema.parse_driver_json_line("some warning\n" + line + "\n")
        self.assertEqual(sample.tool, "mimir")
        self.assertEqual(sample.bytes, 525398)
        self.assertAlmostEqual(sample.median_ms, 8.191)
        self.assertEqual(sample.sink, 375260)

        with self.assertRaises(ValueError):
            schema.parse_driver_json_line("not json at all")

        with self.assertRaises(ValueError):
            schema.parse_driver_json_line('{"tool":"mimir"}')

    def test_framed_json_survives_bashrc_banner(self) -> None:
        payload = {"host_id": "ryzen5-7600-x86_64", "status": "ok", "results": []}
        framed = "WARNING: Fedora interactive shell banner!\n" + schema.emit_framed_json(payload) + "bye\n"
        extracted = schema.extract_framed_json(framed)
        self.assertEqual(extracted, payload)

        with self.assertRaises(ValueError):
            schema.extract_framed_json("no markers here")

    def test_trial_aggregation_and_fairness_warnings(self) -> None:
        s1 = schema.DriverSample("mimir", "mimir", "core", "parse_ts_500k", 500_000, 10, 2.0, 1.9, 2.2, 250.0, 12.0, 4.0, 0, 0)
        s2 = schema.DriverSample("mimir", "mimir", "core", "parse_ts_500k", 500_000, 10, 2.5, 2.4, 2.7, 200.0, 13.0, 4.2, 1, 0)
        s3 = schema.DriverSample("mimir", "mimir", "core", "parse_ts_500k", 500_000, 10, 3.0, 2.8, 3.1, 166.7, 14.0, 4.5, 0, 0)
        mimir = schema.TrialSummary.from_samples([s1, s2, s3])
        self.assertAlmostEqual(mimir.median_ms, 2.5)
        self.assertAlmostEqual(mimir.mb_s, 200.0)
        self.assertAlmostEqual(mimir.peak_rss_mib, 13.0)
        self.assertEqual(mimir.diags, 1)

        other = schema.TrialSummary.from_samples(
            [schema.DriverSample("rust", "oxc", "core", "parse_ts_500k", 500_000, 10, 5.0, 4.8, 5.2, 100.0, 26.0, 0.0, 0, 42)]
        )
        row = schema.ComparisonRow.build(
            suite="core",
            case="parse_ts_500k",
            competitor="oxc",
            mode="inproc",
            byte_size=500_000,
            mimir=mimir,
            other=other,
            expected_diags=0,
            verify_sink=True,
        )
        self.assertAlmostEqual(row.speedup or 0.0, 2.0)
        self.assertAlmostEqual(row.rss_ratio or 0.0, 2.0)
        self.assertEqual(len(row.fairness_warnings), 2)

    def test_baseline_diff_flags_speed_and_rss_regressions(self) -> None:
        def make_report(cases: list[tuple[str, float, float, float]]) -> schema.HostRunReport:
            rows = []
            for name, ms, mb_s, rss in cases:
                m = schema.TrialSummary("mimir", "mimir", "ok", bytes=500_000, rounds=10, trials=3, median_ms=ms, mb_s=mb_s, peak_rss_mib=rss)
                o = schema.TrialSummary("rust", "oxc", "ok", bytes=500_000, rounds=10, trials=3, median_ms=ms * 2, mb_s=mb_s / 2, peak_rss_mib=rss * 2)
                rows.append(schema.ComparisonRow.build(suite="core", case=name, competitor="oxc", mode="inproc", byte_size=500_000, mimir=m, other=o))
            return schema.HostRunReport(host_id="pi5-arm64", status="ok", timestamp_utc="2026-12-20T00:00:00Z", results=rows)

        base = make_report([
            ("c_regress_speed", 10.0, 100.0, 20.0),
            ("c_regress_rss", 10.0, 100.0, 20.0),
            ("c_improved", 10.0, 100.0, 20.0),
            ("c_neutral", 10.0, 100.0, 20.0),
        ])
        curr = make_report([
            ("c_regress_speed", 11.0, 90.0, 20.0),   # -10% speed -> REGRESSION
            ("c_regress_rss", 9.0, 111.0, 23.0),     # +15% RSS -> REGRESSION even though faster
            ("c_improved", 8.5, 117.6, 20.5),        # +17.6% speed, +2.5% RSS -> IMPROVED
            ("c_neutral", 10.1, 99.0, 20.4),         # -1% speed, +2% RSS -> NEUTRAL
            ("c_new", 5.0, 200.0, 15.0),             # NEW
        ])
        diff = schema.compare_against_baseline(curr, base)
        by_case = {e.case: e for e in diff.entries}
        self.assertEqual(by_case["c_regress_speed"].status, "REGRESSION")
        self.assertEqual(by_case["c_regress_rss"].status, "REGRESSION")
        self.assertEqual(by_case["c_improved"].status, "IMPROVED")
        self.assertEqual(by_case["c_neutral"].status, "NEUTRAL")
        self.assertEqual(by_case["c_new"].status, "NEW")
        self.assertEqual(len(diff.regressions), 2)
        self.assertEqual(len(diff.improvements), 1)

        # Round-trip CombinedReport serialization
        comb = schema.CombinedReport(
            timestamp_utc="2026-12-20T00:00:00Z",
            git_sha="abc123def456",
            git_dirty=False,
            suites_requested=["core"],
            hosts=[curr],
        )
        restored = schema.CombinedReport.from_dict(comb.to_dict())
        self.assertEqual(restored.git_sha, "abc123def456")
        self.assertEqual(len(restored.hosts[0].results), 5)


class TestFixturesDeterminismAndSyntax(unittest.TestCase):
    def test_deterministic_generation_caching_and_syntax_validity(self) -> None:
        with tempfile.TemporaryDirectory() as tmp1, tempfile.TemporaryDirectory() as tmp2:
            c1 = Path(tmp1)
            c2 = Path(tmp2)

            m1 = fixtures.ensure_fixtures(cache_dir=c1)
            self.assertEqual(len(m1.regenerated), len(fixtures.FIXTURE_BUILDERS))
            self.assertEqual(len(m1.reused), 0)

            # Second call against same cache skips regeneration 100%.
            m1_cached = fixtures.ensure_fixtures(cache_dir=c1)
            self.assertEqual(len(m1_cached.regenerated), 0)
            self.assertEqual(len(m1_cached.reused), len(fixtures.FIXTURE_BUILDERS))
            self.assertEqual(m1.manifest_sha256, m1_cached.manifest_sha256)

            # Fresh generation in a separate directory yields identical SHA-256 manifest.
            m2 = fixtures.ensure_fixtures(cache_dir=c2)
            self.assertEqual(m1.manifest_sha256, m2.manifest_sha256)

            # Validate JSON fixtures with stdlib json.loads.
            for rel in (
                "json/api_objects_400k.json",
                "json/geo_floats_400k.json",
                "json/minified_ast_400k.json",
            ):
                parsed = json.loads(m1.path_for(rel).read_text(encoding="utf-8"))
                self.assertIsInstance(parsed, dict)
            jsonc_text = m1.path_for("json/tsconfig_jsonc_400k.jsonc").read_text(encoding="utf-8")
            self.assertIn("//", jsonc_text)
            self.assertIn("/*", jsonc_text)

            # Validate XML fixtures with stdlib ElementTree.
            for rel in (
                "xml/svg_icons_400k.xml",
                "xml/maven_pom_400k.xml",
                "xml/rss_feed_400k.xml",
                "xml/cdata_400k.xml",
            ):
                root = ET.fromstring(m1.path_for(rel).read_text(encoding="utf-8"))
                self.assertIsNotNone(root.tag)

            # Validate TOML fixtures with stdlib tomllib.
            for rel in ("toml/cargo_workspace_400k.toml", "toml/nested_config_400k.toml"):
                parsed_toml = tomllib.loads(m1.path_for(rel).read_text(encoding="utf-8"))
                self.assertIsInstance(parsed_toml, dict)

            # Validate directory/project file counts.
            batch_files = sorted(p.name for p in m1.path_for("core/batch_1000").iterdir())
            self.assertEqual(len(batch_files), 1000)
            self.assertEqual(batch_files[0], "mod_0000.ts")
            self.assertEqual(batch_files[-1], "mod_0999.tsx")

            self.assertEqual(m1.entries["check/ts_project_100/tsconfig.json"].file_count, 101)
            self.assertEqual(m1.entries["check/ts_project_500/tsconfig.json"].file_count, 501)
            self.assertEqual(m1.entries["svelte-check/svelte_project_50/tsconfig.json"].file_count, 51)
            self.assertEqual(m1.entries["astro-check/astro_project_50/tsconfig.json"].file_count, 51)

            # Tampering with a cached fixture triggers selective regeneration.
            tampered = m1.path_for("toml/cargo_workspace_400k.toml")
            tampered.write_text("# corrupted\n", encoding="utf-8")
            m1_repaired = fixtures.ensure_fixtures(cache_dir=c1)
            self.assertEqual(m1_repaired.regenerated, ["toml/cargo_workspace_400k.toml"])
            self.assertEqual(m1_repaired.manifest_sha256, m1.manifest_sha256)


class TestRunnerOrchestration(unittest.TestCase):
    def test_run_measured_wait4_and_host_config(self) -> None:
        res = runner.run_measured([sys.executable, "-c", "print('hello_wait4')"])
        self.assertEqual(res.returncode, 0)
        self.assertEqual(res.stdout.strip(), "hello_wait4")
        self.assertGreater(res.wall_ms, 0.0)
        self.assertGreater(res.peak_rss_mib, 0.0)

        with tempfile.TemporaryDirectory() as tmp:
            cfg_path = Path(tmp) / "bench-hosts.json"
            runner.write_host_config(
                config_path=cfg_path,
                self_id="pi5-arm64",
                peer_id="ryzen5-7600-x86_64",
                peer_ssh="fedora",
                peer_repo="/remote/mimir",
            )
            loaded = runner.load_host_config(cfg_path)
            self.assertEqual(loaded.self_id, "pi5-arm64")
            self.assertIsNotNone(loaded.peer)
            assert loaded.peer is not None
            self.assertEqual(loaded.peer.id, "ryzen5-7600-x86_64")
            self.assertEqual(loaded.peer.ssh, "fedora")
            self.assertEqual(loaded.peer.repo, "/remote/mimir")

    def test_interleaved_run_case_with_mock_drivers_and_skipped_competitor(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            mat = fixtures.ensure_fixtures(cache_dir=tmp_path, suites=[suites.SUITE_BY_NAME["toml"]])

            mock_mimir = tmp_path / "mock-mimir"
            mock_mimir.write_text(
                "#!/usr/bin/env python3\n"
                "import json, sys\n"
                "suite, case, path, rounds = sys.argv[1:5]\n"
                "print(json.dumps({'tool':'mimir','competitor':'mimir','suite':suite,'case':case,"
                "'bytes':410000,'rounds':int(rounds),'median_ms':2.0,'min_ms':1.9,'max_ms':2.1,"
                "'mb_s':205.0,'peak_rss_mib':10.5,'arena_mib':2.1,'diags':0,'sink':999}))\n",
                encoding="utf-8",
            )
            mock_mimir.chmod(mock_mimir.stat().st_mode | stat.S_IEXEC)

            mock_rust = tmp_path / "mock-rust"
            mock_rust.write_text(
                "#!/usr/bin/env python3\n"
                "import json, sys\n"
                "suite, case, path, rounds = sys.argv[1:5]\n"
                "print(json.dumps({'tool':'rust','competitor':'toml','suite':suite,'case':case,"
                "'bytes':410000,'rounds':int(rounds),'median_ms':6.0,'min_ms':5.8,'max_ms':6.2,"
                "'mb_s':68.3,'peak_rss_mib':18.0,'arena_mib':0.0,'diags':0,'sink':999}))\n",
                encoding="utf-8",
            )
            mock_rust.chmod(mock_rust.stat().st_mode | stat.S_IEXEC)

            suite_spec = suites.SUITE_BY_NAME["toml"]
            case_spec = suite_spec.cases[0]

            rows = runner.run_case(
                suite=suite_spec,
                case=case_spec,
                fixtures=mat,
                mimir_status=runner.DriverStatus(True, path=str(mock_mimir)),
                comp_status=runner.DriverStatus(True, path=str(mock_rust)),
                repo_root=tmp_path,
                physical_cores=4,
                ts_lib_dir=None,
                rounds_override=5,
                trials_override=2,
            )
            self.assertEqual(len(rows), 1)
            self.assertEqual(rows[0].mimir.status, "ok")
            self.assertEqual(rows[0].other.status, "ok")
            self.assertAlmostEqual(rows[0].speedup or 0.0, 3.0)

            # Graceful skip when competitor driver is unavailable
            skipped_rows = runner.run_case(
                suite=suite_spec,
                case=case_spec,
                fixtures=mat,
                mimir_status=runner.DriverStatus(True, path=str(mock_mimir)),
                comp_status=runner.DriverStatus(False, reason="skipped (cargo not installed)"),
                repo_root=tmp_path,
                physical_cores=4,
                ts_lib_dir=None,
                rounds_override=5,
                trials_override=1,
            )
            self.assertEqual(skipped_rows[0].mimir.status, "ok")
            self.assertEqual(skipped_rows[0].other.status, "skipped")
            self.assertIsNone(skipped_rows[0].speedup)

    def test_markdown_report_and_diff_cli_exit_codes(self) -> None:
        m = schema.TrialSummary("mimir", "mimir", "ok", bytes=500_000, rounds=10, trials=3, median_ms=4.0, mb_s=125.0, peak_rss_mib=12.0)
        o = schema.TrialSummary("rust", "oxc", "ok", bytes=500_000, rounds=10, trials=3, median_ms=8.0, mb_s=62.5, peak_rss_mib=24.0)
        row = schema.ComparisonRow.build(suite="core", case="parse_ts_500k", competitor="oxc", mode="inproc", byte_size=500_000, mimir=m, other=o)
        host_a = schema.HostRunReport(
            host_id="pi5-arm64",
            status="ok",
            timestamp_utc="2026-12-20T12:00:00Z",
            host=schema.HostInfo("pi5-arm64", "pi5", "linux", "arm64", "Cortex-A76", 4, 4, 8.0, {"odin": "dev-2026-12"}, "abc123", False, "main"),
            suites_requested=["core"],
            results=[row],
        )
        host_b = schema.HostRunReport(
            host_id="ryzen5-7600-x86_64",
            status="offline",
            reason="SSH unreachable (fedora)",
            timestamp_utc="2026-12-20T12:00:00Z",
            suites_requested=["core"],
        )
        comb = schema.CombinedReport("2026-12-20T12:00:00Z", "abc123", False, ["core"], [host_a, host_b])
        md = runner.render_markdown_report(comb)
        self.assertIn("pi5-arm64", md)
        self.assertIn("offline", md)
        self.assertIn("**2.00x**", md)

        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = Path(tmp)
            base_dir = tmp_path / "baselines"
            runner.save_host_baseline(host_a, base_dir)

            # Slower current report triggers exit code 2 with --fail-on-regression
            slow_m = schema.TrialSummary("mimir", "mimir", "ok", bytes=500_000, rounds=10, trials=3, median_ms=5.0, mb_s=100.0, peak_rss_mib=12.0)
            slow_row = schema.ComparisonRow.build(suite="core", case="parse_ts_500k", competitor="oxc", mode="inproc", byte_size=500_000, mimir=slow_m, other=o)
            curr_report = schema.HostRunReport(host_id="pi5-arm64", status="ok", timestamp_utc="2026-12-20T13:00:00Z", results=[slow_row])
            curr_path = tmp_path / "latest.json"
            curr_path.write_text(json.dumps(curr_report.to_dict()), encoding="utf-8")

            buf = io.StringIO()
            with contextlib.redirect_stdout(buf):
                rc = runner.main([
                    "diff",
                    "--current", str(curr_path),
                    "--baselines-dir", str(base_dir),
                    "--fail-on-regression",
                    "--json",
                ])
            self.assertEqual(rc, 2)
            diff_json = json.loads(buf.getvalue())
            self.assertEqual(diff_json[0]["regression_count"], 1)


if __name__ == "__main__":
    unittest.main()
