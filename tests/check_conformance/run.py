#!/usr/bin/env python3
"""Automated TSC differential conformance harness for `mimir check`.

Zero external dependencies (Python 3 stdlib only). Runs each conformance case in
an isolated temporary workspace with per-case `tsconfig.json` and `mimir.toml`,
compares `mimir check` against either `tsgo` (`--oracle tsgo`) or the case's
TSC-verified ground truth (`--oracle expected`), and enforces per-case timeouts
so hangs are cleanly caught as `TIMEOUT`.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import copy
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parents[2]
DEFAULT_CASES_DIR = Path(__file__).resolve().parent / "cases"
DEFAULT_EXTENDED_DIR = Path(__file__).resolve().parent / "extended"
DEFAULT_MIMIR_BIN = REPO_ROOT / "bin" / "mimir"
DEFAULT_TSGO_CACHE = Path.home() / ".cache" / "mimir-bench" / "bin" / "tsgo"

DEFAULT_TSCONFIG: dict[str, Any] = {
    "compilerOptions": {
        "target": "ES2022",
        "module": "ESNext",
        "moduleResolution": "Bundler",
        "strict": True,
        "noEmit": True,
        "skipLibCheck": True,
        "lib": ["ES2022"],
    },
    "include": ["**/*"],
}

TS_CODE_RE = re.compile(r"\bTS\d{4,5}\b")
MIMIR_CODE_RE = re.compile(r"\b(?:TS\d{4,5}|T\d{4}|check/[a-z0-9_-]+)\b", re.IGNORECASE)


@dataclass(frozen=True)
class ConformanceCase:
    id: str
    category: str
    description: str
    expect_error: bool
    files: dict[str, str]
    tsconfig: dict[str, Any] = field(default_factory=dict)
    mimir_config: dict[str, Any] = field(default_factory=dict)
    check_paths: list[str] = field(default_factory=list)
    tags: list[str] = field(default_factory=list)
    timeout_s: float | None = None
    source_file: str = ""


@dataclass
class CaseResult:
    case: ConformanceCase
    status: str  # PASS, FP, FN, TIMEOUT, CRASH
    oracle_error: bool
    mimir_error: bool | None
    mimir_rc: int | None
    elapsed_ms: float
    mimir_codes: list[str] = field(default_factory=list)
    oracle_codes: list[str] = field(default_factory=list)
    mimir_snippet: str = ""
    oracle_snippet: str = ""
    gt_mismatch: bool = False
    gt_detail: str = ""


def resolve_mimir(path_arg: str | None) -> Path:
    if path_arg:
        p = Path(path_arg)
        if not p.is_absolute():
            p = (Path.cwd() / p).resolve()
        if not p.is_file() or not os.access(p, os.X_OK):
            raise SystemExit(f"error: mimir binary not found or not executable: {p}")
        return p
    candidates = [
        Path.cwd() / "bin" / "mimir",
        DEFAULT_MIMIR_BIN,
    ]
    for c in candidates:
        if c.is_file() and os.access(c, os.X_OK):
            return c.resolve()
    which = shutil.which("mimir")
    if which:
        return Path(which).resolve()
    raise SystemExit(
        f"error: mimir binary not found (tried {DEFAULT_MIMIR_BIN}; run 'make build' or pass --mimir)"
    )


def resolve_tsgo(path_arg: str | None) -> Path:
    if path_arg:
        p = Path(path_arg).expanduser().resolve()
        if not p.is_file() or not os.access(p, os.X_OK):
            raise SystemExit(f"error: tsgo binary not found or not executable: {p}")
        return p
    env_tsgo = os.environ.get("TSGO", "").strip()
    if env_tsgo:
        p = Path(env_tsgo).expanduser().resolve()
        if p.is_file() and os.access(p, os.X_OK):
            return p
    if DEFAULT_TSGO_CACHE.is_file() and os.access(DEFAULT_TSGO_CACHE, os.X_OK):
        return DEFAULT_TSGO_CACHE
    which = shutil.which("tsgo")
    if which:
        return Path(which).resolve()
    raise SystemExit(
        f"error: tsgo binary not found (checked {DEFAULT_TSGO_CACHE} and PATH; pass --tsgo or use --oracle expected)"
    )


def load_cases(
    cases_dirs: Path | list[Path], filter_substr: str | None = None
) -> list[ConformanceCase]:
    dirs = [cases_dirs] if isinstance(cases_dirs, Path) else list(cases_dirs)
    for d in dirs:
        if not d.is_dir():
            raise SystemExit(f"error: cases directory not found: {d}")

    cases: list[ConformanceCase] = []
    seen_ids: set[str] = set()
    needle = filter_substr.lower() if filter_substr else None

    for cases_dir in dirs:
        for path in sorted(cases_dir.glob("*.json")):
            raw = json.loads(path.read_text(encoding="utf-8"))
            if isinstance(raw, dict) and "cases" in raw:
                default_cat = str(raw.get("category", path.stem))
                items = raw["cases"]
            elif isinstance(raw, list):
                default_cat = path.stem
                items = raw
            else:
                raise SystemExit(f"error: invalid case file schema in {path}")

            for idx, item in enumerate(items):
                cid = str(item.get("id", "")).strip()
                if not cid:
                    raise SystemExit(f"error: missing case id at {path}[{idx}]")
                if cid in seen_ids:
                    raise SystemExit(f"error: duplicate case id '{cid}' in {path}")
                seen_ids.add(cid)

                cat = str(item.get("category", default_cat))
                tags = [str(t) for t in item.get("tags", [])]
                files = item.get("files")
                if not isinstance(files, dict) or not files:
                    raise SystemExit(f"error: case '{cid}' in {path} must define non-empty 'files' map")

                case = ConformanceCase(
                    id=cid,
                    category=cat,
                    description=str(item.get("description", cid)),
                    expect_error=bool(item["expect_error"]),
                    files={str(k): str(v) for k, v in files.items()},
                    tsconfig=dict(item.get("tsconfig", {})),
                    mimir_config=dict(item.get("mimir_config", {})),
                    check_paths=[str(p) for p in item.get("check_paths", [])],
                    tags=tags,
                    timeout_s=float(item["timeout_s"]) if "timeout_s" in item and item["timeout_s"] is not None else None,
                    source_file=path.name,
                )

                if needle:
                    haystack = " ".join([case.id, case.category, case.description, *case.tags]).lower()
                    if needle not in haystack:
                        continue

                cases.append(case)

    return cases


def merge_tsconfig(override: dict[str, Any]) -> dict[str, Any]:
    cfg = copy.deepcopy(DEFAULT_TSCONFIG)
    for k, v in override.items():
        if k == "compilerOptions" and isinstance(v, dict):
            cfg["compilerOptions"].update(v)
        else:
            cfg[k] = copy.deepcopy(v)
    return cfg


def render_mimir_toml(override: dict[str, Any]) -> str:
    check_cfg = {
        "tsconfig": "tsconfig.json",
        "svelte": False,
        "astro": False,
        "jsx": True,
        "skip_lib_check": True,
        "warnings_as_errors": False,
    }
    if isinstance(override.get("check"), dict):
        check_cfg.update(override["check"])

    def toml_val(v: Any) -> str:
        if isinstance(v, bool):
            return "true" if v else "false"
        if isinstance(v, int):
            return str(v)
        if isinstance(v, str):
            return json.dumps(v)
        if isinstance(v, list):
            return "[" + ", ".join(toml_val(x) for x in v) + "]"
        raise ValueError(f"unsupported mimir_config value: {v!r}")

    lines = [
        "[workspace]",
        'include = ["**/*"]',
        'ignore = [".git/**", "node_modules/**"]',
        "respect_gitignore = false",
        "threads = 1",
        "",
        "[check]",
    ]
    for k, v in check_cfg.items():
        lines.append(f"{k} = {toml_val(v)}")
    lines.append("")
    return "\n".join(lines)


def first_diag_snippet(output: str, max_len: int = 160) -> str:
    for line in output.splitlines():
        s = line.strip()
        if not s:
            continue
        if s.startswith("{") and s.endswith("}"):
            try:
                obj = json.loads(s)
                code = obj.get("code", "")
                msg = obj.get("message", "")
                path = obj.get("file", obj.get("path", ""))
                if code or msg:
                    s = f"{path}: {code} {msg}".strip(": ")
            except Exception:
                pass
        if len(s) > max_len:
            return s[: max_len - 3] + "..."
        return s
    return ""


def extract_codes(output: str, regex: re.Pattern[str]) -> list[str]:
    seen: list[str] = []
    for m in regex.findall(output):
        if m not in seen:
            seen.append(m)
    return seen


def run_case(
    case: ConformanceCase,
    mimir_bin: Path,
    oracle_mode: str,
    tsgo_bin: Path | None,
    default_timeout_s: float,
) -> CaseResult:
    effective_timeout = default_timeout_s
    if case.timeout_s is not None:
        effective_timeout = min(default_timeout_s, case.timeout_s)

    with tempfile.TemporaryDirectory(prefix=f"mimir-conf-{case.id[:24]}-") as tmp:
        root = Path(tmp)
        for rel_path, content in case.files.items():
            dest = root / rel_path
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_text(content, encoding="utf-8")

        tsconfig_obj = merge_tsconfig(case.tsconfig)
        (root / "tsconfig.json").write_text(json.dumps(tsconfig_obj, indent=2) + "\n", encoding="utf-8")
        (root / "mimir.toml").write_text(render_mimir_toml(case.mimir_config), encoding="utf-8")

        # 1. Oracle evaluation
        oracle_error = case.expect_error
        oracle_codes: list[str] = []
        oracle_snippet = ""
        gt_mismatch = False
        gt_detail = ""

        if oracle_mode == "tsgo":
            assert tsgo_bin is not None
            tsgo_cmd = [str(tsgo_bin), "--project", str(root / "tsconfig.json"), "--noEmit"]
            try:
                tp = subprocess.run(
                    tsgo_cmd,
                    cwd=root,
                    capture_output=True,
                    text=True,
                    timeout=max(15.0, effective_timeout * 3.0),
                )
                tsgo_out = (tp.stdout + "\n" + tp.stderr).strip()
                oracle_error = tp.returncode != 0
                oracle_codes = extract_codes(tsgo_out, TS_CODE_RE)
                oracle_snippet = first_diag_snippet(tsgo_out)
                if oracle_error != case.expect_error:
                    gt_mismatch = True
                    gt_detail = (
                        f"expect_error={case.expect_error} vs tsgo={oracle_error} "
                        f"codes={oracle_codes} msg={oracle_snippet!r}"
                    )
            except subprocess.TimeoutExpired:
                gt_mismatch = True
                gt_detail = "tsgo oracle timed out"
                oracle_snippet = "tsgo TIMEOUT"

        # 2. Mimir evaluation
        mimir_cmd = [str(mimir_bin), "check", "--threads", "1", *case.check_paths]
        t0 = time.perf_counter()
        try:
            mp = subprocess.run(
                mimir_cmd,
                cwd=root,
                capture_output=True,
                text=True,
                timeout=effective_timeout,
            )
            elapsed_ms = (time.perf_counter() - t0) * 1000.0
            mimir_out = (mp.stdout + "\n" + mp.stderr).strip()
            mimir_codes = extract_codes(mimir_out, MIMIR_CODE_RE)
            mimir_snippet = first_diag_snippet(mimir_out)

            if mp.returncode == 0:
                mimir_error: bool | None = False
            elif mp.returncode == 1:
                mimir_error = True
            else:
                return CaseResult(
                    case=case,
                    status="CRASH",
                    oracle_error=oracle_error,
                    mimir_error=None,
                    mimir_rc=mp.returncode,
                    elapsed_ms=elapsed_ms,
                    mimir_codes=mimir_codes,
                    oracle_codes=oracle_codes,
                    mimir_snippet=mimir_snippet or f"exit_code={mp.returncode}",
                    oracle_snippet=oracle_snippet,
                    gt_mismatch=gt_mismatch,
                    gt_detail=gt_detail,
                )

            if mimir_error == oracle_error:
                status = "PASS"
            elif mimir_error and not oracle_error:
                status = "FP"
            else:
                status = "FN"

            return CaseResult(
                case=case,
                status=status,
                oracle_error=oracle_error,
                mimir_error=mimir_error,
                mimir_rc=mp.returncode,
                elapsed_ms=elapsed_ms,
                mimir_codes=mimir_codes,
                oracle_codes=oracle_codes,
                mimir_snippet=mimir_snippet,
                oracle_snippet=oracle_snippet,
                gt_mismatch=gt_mismatch,
                gt_detail=gt_detail,
            )
        except subprocess.TimeoutExpired:
            elapsed_ms = (time.perf_counter() - t0) * 1000.0
            return CaseResult(
                case=case,
                status="TIMEOUT",
                oracle_error=oracle_error,
                mimir_error=None,
                mimir_rc=None,
                elapsed_ms=elapsed_ms,
                oracle_codes=oracle_codes,
                mimir_snippet=f"exceeded {effective_timeout:.2f}s",
                oracle_snippet=oracle_snippet,
                gt_mismatch=gt_mismatch,
                gt_detail=gt_detail,
            )


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(
        description="Automated TSC differential conformance harness for `mimir check`."
    )
    p.add_argument(
        "--mimir",
        default=None,
        help="Path to mimir CLI binary (default: ./bin/mimir)",
    )
    p.add_argument(
        "--oracle",
        choices=["expected", "tsgo"],
        default="expected",
        help="Oracle mode: 'expected' (verified ground truth) or 'tsgo' (live differential check)",
    )
    p.add_argument(
        "--tsgo",
        default=None,
        help="Explicit path to tsgo binary (auto-detected if omitted)",
    )
    p.add_argument(
        "--cases-dir",
        default=None,
        help="Directory containing conformance case JSON files (default: cases/)",
    )
    p.add_argument(
        "--extended",
        action="store_true",
        help="Run ONLY the extended TS 5.x stress suite (tests/check_conformance/extended/*.json)",
    )
    p.add_argument(
        "--all",
        action="store_true",
        help="Run BOTH core cases (cases/) and extended TS 5.x stress suite (extended/)",
    )
    p.add_argument(
        "--filter",
        default=None,
        help="Run only cases whose id, category, description, or tags contain this substring",
    )
    p.add_argument(
        "--timeout",
        type=float,
        default=5.0,
        help="Default per-case timeout in seconds (default: 5.0)",
    )
    p.add_argument(
        "--jobs",
        type=int,
        default=min(12, os.cpu_count() or 4),
        help="Parallel worker count (default: min(12, cpu_count))",
    )
    p.add_argument(
        "--min-parity",
        type=float,
        default=None,
        help="Exit non-zero if parity percentage is below this threshold (0..100)",
    )
    p.add_argument(
        "--json",
        action="store_true",
        help="Emit compact machine-readable JSON summary to stdout",
    )
    p.add_argument(
        "--verbose",
        action="store_true",
        help="Include per-category breakdown and timing stats",
    )
    return p


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    if args.extended and args.all:
        raise SystemExit("error: --extended and --all are mutually exclusive")
    if args.cases_dir is not None and (args.extended or args.all):
        raise SystemExit("error: --cases-dir cannot be combined with --extended or --all")

    if args.all:
        cases_dirs = [DEFAULT_CASES_DIR, DEFAULT_EXTENDED_DIR]
    elif args.extended:
        cases_dirs = [DEFAULT_EXTENDED_DIR]
    elif args.cases_dir is not None:
        cases_dirs = [Path(args.cases_dir)]
    else:
        cases_dirs = [DEFAULT_CASES_DIR]

    mimir_bin = resolve_mimir(args.mimir)
    tsgo_bin = resolve_tsgo(args.tsgo) if args.oracle == "tsgo" else None
    cases = load_cases(cases_dirs, args.filter)

    if not cases:
        raise SystemExit("error: no conformance cases matched")

    t_start = time.perf_counter()
    results: list[CaseResult] = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=max(1, args.jobs)) as pool:
        future_map = {
            pool.submit(run_case, c, mimir_bin, args.oracle, tsgo_bin, args.timeout): idx
            for idx, c in enumerate(cases)
        }
        ordered: list[CaseResult | None] = [None] * len(cases)
        for fut in concurrent.futures.as_completed(future_map):
            ordered[future_map[fut]] = fut.result()
        results = [r for r in ordered if r is not None]
    elapsed_s = time.perf_counter() - t_start

    total = len(results)
    passed = sum(1 for r in results if r.status == "PASS")
    fps = [r for r in results if r.status == "FP"]
    fns = [r for r in results if r.status == "FN"]
    timeouts = [r for r in results if r.status == "TIMEOUT"]
    crashes = [r for r in results if r.status == "CRASH"]
    gt_mismatches = [r for r in results if r.gt_mismatch]
    parity_pct = (passed / total) * 100.0 if total > 0 else 0.0

    # Per-category summary
    cat_stats: dict[str, dict[str, int]] = {}
    for r in results:
        st = cat_stats.setdefault(
            r.case.category,
            {"total": 0, "pass": 0, "fp": 0, "fn": 0, "timeout": 0, "crash": 0},
        )
        st["total"] += 1
        st[r.status.lower()] += 1

    if args.json:
        payload = {
            "oracle": args.oracle,
            "mimir": str(mimir_bin),
            "tsgo": str(tsgo_bin) if tsgo_bin else None,
            "total": total,
            "passed": passed,
            "parity_pct": round(parity_pct, 2),
            "fp": len(fps),
            "fn": len(fns),
            "timeout": len(timeouts),
            "crash": len(crashes),
            "gt_mismatch": len(gt_mismatches),
            "elapsed_s": round(elapsed_s, 3),
            "categories": cat_stats,
            "failures": {
                "fp": [
                    {
                        "id": r.case.id,
                        "category": r.case.category,
                        "elapsed_ms": round(r.elapsed_ms, 1),
                        "mimir_codes": r.mimir_codes,
                        "mimir_snippet": r.mimir_snippet,
                    }
                    for r in fps
                ],
                "fn": [
                    {
                        "id": r.case.id,
                        "category": r.case.category,
                        "elapsed_ms": round(r.elapsed_ms, 1),
                        "oracle_codes": r.oracle_codes,
                        "oracle_snippet": r.oracle_snippet,
                    }
                    for r in fns
                ],
                "timeout": [
                    {
                        "id": r.case.id,
                        "category": r.case.category,
                        "elapsed_ms": round(r.elapsed_ms, 1),
                        "detail": r.mimir_snippet,
                    }
                    for r in timeouts
                ],
                "crash": [
                    {
                        "id": r.case.id,
                        "category": r.case.category,
                        "rc": r.mimir_rc,
                        "detail": r.mimir_snippet,
                    }
                    for r in crashes
                ],
            },
            "gt_mismatches": [
                {"id": r.case.id, "detail": r.gt_detail} for r in gt_mismatches
            ],
        }
        print(json.dumps(payload, indent=2))
    else:
        summary = (
            f"conformance: {passed}/{total} ({parity_pct:.1f}%) "
            f"| fp={len(fps)} fn={len(fns)} timeout={len(timeouts)}"
        )
        if crashes:
            summary += f" crash={len(crashes)}"
        if args.oracle == "tsgo":
            summary += f" gt_mismatch={len(gt_mismatches)}"
        summary += f" | elapsed={elapsed_s:.2f}s"
        print(summary)

        if args.verbose:
            print("categories:")
            for cat, st in cat_stats.items():
                cpct = (st["pass"] / st["total"]) * 100.0 if st["total"] else 0.0
                print(
                    f"  {cat}: {st['pass']}/{st['total']} ({cpct:.1f}%) "
                    f"fp={st['fp']} fn={st['fn']} timeout={st['timeout']} crash={st['crash']}"
                )

        if gt_mismatches:
            print(f"GT_MISMATCH ({len(gt_mismatches)}):")
            for r in gt_mismatches:
                print(f"  [GT] {r.case.id} ({r.case.source_file}): {r.gt_detail}")

        if timeouts:
            print(f"TIMEOUT ({len(timeouts)}):")
            for r in timeouts:
                print(f"  [TIMEOUT] {r.case.id} ({r.case.category}) {r.elapsed_ms:.0f}ms: {r.mimir_snippet}")

        if crashes:
            print(f"CRASH ({len(crashes)}):")
            for r in crashes:
                print(f"  [CRASH] {r.case.id} ({r.case.category}) rc={r.mimir_rc}: {r.mimir_snippet}")

        if fps:
            print(f"FP ({len(fps)}):")
            for r in fps:
                codes = ",".join(r.mimir_codes) if r.mimir_codes else "-"
                print(f"  [FP] {r.case.id} ({r.case.category}) [{codes}] {r.mimir_snippet}")

        if fns:
            print(f"FN ({len(fns)}):")
            for r in fns:
                codes = ",".join(r.oracle_codes) if r.oracle_codes else "-"
                snippet = f" {r.oracle_snippet}" if r.oracle_snippet else ""
                print(f"  [FN] {r.case.id} ({r.case.category}) [{codes}]{snippet}")

    exit_code = 0
    if gt_mismatches:
        exit_code = 1
    if args.min_parity is not None and parity_pct < args.min_parity:
        if not args.json:
            print(
                f"FAIL: parity {parity_pct:.2f}% < --min-parity {args.min_parity:.2f}%",
                file=sys.stderr,
            )
        exit_code = 1
    return exit_code


if __name__ == "__main__":
    sys.exit(main())
