#!/usr/bin/env python3
"""On-demand official Microsoft TypeScript conformance differential runner.

Compares `mimir check` directly against live `tsgo` across Microsoft's official
`references/typescript/tests/cases/conformance/` suite (4,500-5,900 tests).
Intended for on-demand Fedora validation & structural gap analysis (never run
inside `odin test`).

Features:
- Faithful TS harness directive parsing (`// @filename:`, `@target:`, `@strict:`,
  `@strictNullChecks:`, `@noImplicitAny:`, `@exactOptionalPropertyTypes:`,
  `@noUncheckedIndexedAccess:`, `@jsx:`, `@lib:`, `@module:`, etc.).
- Identical `tsconfig.json` and official TS bundled `.d.ts` libs for both `tsgo`
  and `mimir` (apples-to-apples stdlib).
- Cached `tsgo` oracle in `/tmp/mimir-official-tsgo-oracle-v1.json` keyed by
  `(rel_path, file_sha256, tsgo_version, normalized_tsconfig)` so re-runs take
  only ~10-20s across 12 cores in `/dev/shm`.
- Optional `--mmap-torture` (`GLIBC_TUNABLES=glibc.malloc.mmap_threshold=64`)
  for continuous UAF / memory-safety stress testing.
- Rich structural breakdown: pass rate overall & per category, FP vs FN counts,
  Top-25 `tsgo` `TSxxxx` FN clusters, Top-25 Mimir FP clusters, and CRASH/TIMEOUT.
"""

from __future__ import annotations

import argparse
import collections
import concurrent.futures
import hashlib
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
DEFAULT_CONFORMANCE_DIR = REPO_ROOT / "references" / "typescript" / "tests" / "cases" / "conformance"
DEFAULT_LIB_DIR = REPO_ROOT / "references" / "typescript-go" / "internal" / "bundled" / "libs"
DEFAULT_MIMIR_BIN = REPO_ROOT / "bin" / "mimir"
DEFAULT_TSGO_BIN = Path("/home/colin/.cache/mimir-bench/bin/tsgo")
DEFAULT_ORACLE_CACHE = Path("/tmp/mimir-official-tsgo-oracle-v1.json")

DIRECTIVE_RE = re.compile(r"^\s*//\s*@([a-zA-Z0-9_]+)\s*:\s*(.*?)\s*$")
TS_CODE_RE = re.compile(r"\bTS(\d{4,5})\b")
MIMIR_DIAG_RE = re.compile(r"\bE\[([A-Z]\d{4,5})\]\s+([a-zA-Z0-9_./-]+)")

# Directories that test JS codegen, `.d.ts` emit, JS/JSDoc salsa, or legacy stage-2 decorators
# rather than modern TypeScript type-checking.
CORE_SKIP_TOP_DIRS = {
    "emitter",
    "declarationEmit",
    "salsa",
    "jsdoc",
    "decorators",
}

UNSUPPORTED_DIRECTIVES = {
    "allowjs",
    "checkjs",
    "experimentaldecorators",
    "emitdecoratormetadata",
    "isolateddeclarations",
    "outfile",
    "symlink",
    "link",
    "currentdirectory",
    "rootdirs",
    "types",
    "typeroots",
    "modulenamespace",
}

SUPPORTED_TARGETS = {
    "es3": "es2015",
    "es5": "es2015",
    "es6": "es2015",
    "es2015": "es2015",
    "es2016": "es2016",
    "es2017": "es2017",
    "es2018": "es2018",
    "es2019": "es2019",
    "es2020": "es2020",
    "es2021": "es2021",
    "es2022": "es2022",
    "es2023": "es2023",
    "es2024": "es2024",
    "es2025": "es2025",
    "esnext": "esnext",
}

SUPPORTED_MODULES = {
    "commonjs": "commonjs",
    "es6": "es2015",
    "es2015": "es2015",
    "es2020": "es2020",
    "es2022": "es2022",
    "esnext": "esnext",
    "node16": "node16",
    "nodenext": "nodenext",
    "preserve": "preserve",
    "none": "none",
}

SUPPORTED_JSX = {
    "preserve": "preserve",
    "react": "react",
    "react-native": "react-native",
    "react-jsx": "react-jsx",
    "react-jsxdev": "react-jsxdev",
}


@dataclass(frozen=True)
class ParsedOfficialCase:
    rel_path: str
    category: str
    sha256: str
    files: dict[str, str]
    compiler_options: dict[str, Any]
    skip_reason: str = ""


@dataclass
class EvalResult:
    rel_path: str
    category: str
    status: str  # PASS, FP, FN, CRASH, TIMEOUT, SKIP_TSGO_OPT
    tsgo_err: bool
    mimir_err: bool
    mimir_rc: int
    tsgo_codes: list[str] = field(default_factory=list)
    mimir_codes: list[str] = field(default_factory=list)
    tsgo_snippet: str = ""
    mimir_snippet: str = ""
    elapsed_ms: float = 0.0


def _pick_option_value(raw: str, prefer_latest_target: bool = False) -> str:
    parts = [p.strip() for p in raw.split(",") if p.strip()]
    if not parts:
        return ""
    if prefer_latest_target:
        # Prefer modern non-deprecated targets when a test specifies a target matrix (e.g. "es5, es2015").
        for p in reversed(parts):
            low = p.lower()
            if low in SUPPORTED_TARGETS and low not in ("es3", "es5"):
                return p
    return parts[0]


def _parse_bool(raw: str) -> bool | None:
    v = _pick_option_value(raw).lower()
    if v in ("true", "1"):
        return True
    if v in ("false", "0"):
        return False
    return None


def _sanitize_rel_filename(name: str) -> str | None:
    s = name.strip().replace("\\", "/")
    while s.startswith("./"):
        s = s[2:]
    if not s or s.startswith("/") or ".." in s.split("/"):
        return None
    return s


def parse_official_test(root: Path, path: Path, profile: str) -> ParsedOfficialCase:
    rel = path.relative_to(root).as_posix()
    parts = rel.split("/")
    category = parts[0] if len(parts) > 1 else "_root"

    raw_bytes = path.read_bytes()
    sha = hashlib.sha256(raw_bytes).hexdigest()[:16]

    if profile == "core" and category in CORE_SKIP_TOP_DIRS:
        return ParsedOfficialCase(rel, category, sha, {}, {}, skip_reason=f"dir:{category}")

    try:
        text = raw_bytes.decode("utf-8-sig")
    except UnicodeDecodeError:
        return ParsedOfficialCase(rel, category, sha, {}, {}, skip_reason="non_utf8")

    lines = text.splitlines(keepends=True)
    directives: dict[str, str] = {}
    file_chunks: list[tuple[str, list[str]]] = []
    cur_file: str | None = None
    cur_lines: list[str] = []

    for line in lines:
        m = DIRECTIVE_RE.match(line)
        if m:
            key = m.group(1).lower()
            val = m.group(2).strip()
            if key == "filename":
                if cur_file is not None:
                    file_chunks.append((cur_file, cur_lines))
                elif cur_lines and any(l.strip() and not DIRECTIVE_RE.match(l) for l in cur_lines):
                    file_chunks.append((path.name, cur_lines))
                cur_file = val
                cur_lines = []
                continue
            if cur_file is None:
                directives[key] = val
            continue
        cur_lines.append(line)

    if cur_file is not None:
        file_chunks.append((cur_file, cur_lines))
    else:
        file_chunks.append((path.name, cur_lines))

    if profile == "core":
        for bad in UNSUPPORTED_DIRECTIVES:
            if bad in directives:
                bval = _parse_bool(directives[bad])
                # Skip only if enabled or non-boolean directive
                if bval is None or bval is True:
                    return ParsedOfficialCase(rel, category, sha, {}, {}, skip_reason=f"dir:@{bad}")

    files: dict[str, str] = {}
    for fname, flines in file_chunks:
        clean = _sanitize_rel_filename(fname)
        if clean is None:
            return ParsedOfficialCase(rel, category, sha, {}, {}, skip_reason="abs_or_parent_filename")
        # Skip tests with virtual node_modules / package.json harness tricks in core profile
        if profile == "core" and (clean.startswith("node_modules/") or "/node_modules/" in clean):
            return ParsedOfficialCase(rel, category, sha, {}, {}, skip_reason="virtual_node_modules")
        if profile == "core" and clean.endswith((".js", ".jsx", ".mjs", ".cjs")):
            return ParsedOfficialCase(rel, category, sha, {}, {}, skip_reason="js_file")
        files[clean] = "".join(flines)

    if not files or not any(k.endswith((".ts", ".tsx", ".mts", ".cts")) for k in files):
        return ParsedOfficialCase(rel, category, sha, {}, {}, skip_reason="no_ts_files")

    opts: dict[str, Any] = {
        "target": "es2022",
        "noEmit": True,
        "skipLibCheck": True,
        "strict": False,
    }

    if "target" in directives:
        t_raw = _pick_option_value(directives["target"], prefer_latest_target=True).lower()
        if t_raw in SUPPORTED_TARGETS:
            opts["target"] = SUPPORTED_TARGETS[t_raw]
        else:
            return ParsedOfficialCase(rel, category, sha, {}, {}, skip_reason=f"target:{t_raw}")

    if "module" in directives:
        m_raw = _pick_option_value(directives["module"]).lower()
        if m_raw in SUPPORTED_MODULES:
            opts["module"] = SUPPORTED_MODULES[m_raw]
        else:
            return ParsedOfficialCase(rel, category, sha, {}, {}, skip_reason=f"module:{m_raw}")

    if "moduleresolution" in directives:
        mr = _pick_option_value(directives["moduleresolution"]).lower()
        if mr in ("bundler", "node16", "nodenext", "node", "node10"):
            opts["moduleResolution"] = "node10" if mr == "node" else mr
        else:
            return ParsedOfficialCase(rel, category, sha, {}, {}, skip_reason=f"modres:{mr}")

    if "jsx" in directives:
        j_raw = _pick_option_value(directives["jsx"]).lower()
        if j_raw in SUPPORTED_JSX:
            opts["jsx"] = SUPPORTED_JSX[j_raw]
        else:
            return ParsedOfficialCase(rel, category, sha, {}, {}, skip_reason=f"jsx:{j_raw}")
    elif any(k.endswith(".tsx") for k in files):
        opts["jsx"] = "preserve"

    if "lib" in directives:
        libs = [x.strip() for x in directives["lib"].split(",") if x.strip()]
        if libs:
            opts["lib"] = libs

    bool_map = {
        "strict": "strict",
        "strictnullchecks": "strictNullChecks",
        "noimplicitany": "noImplicitAny",
        "strictfunctiontypes": "strictFunctionTypes",
        "strictbindcallapply": "strictBindCallApply",
        "strictpropertyinitialization": "strictPropertyInitialization",
        "noimplicitthis": "noImplicitThis",
        "alwaysstrict": "alwaysStrict",
        "useunknownincatchvariables": "useUnknownInCatchVariables",
        "exactoptionalpropertytypes": "exactOptionalPropertyTypes",
        "nouncheckedindexedaccess": "noUncheckedIndexedAccess",
        "nopropertyaccessfromindexsignature": "noPropertyAccessFromIndexSignature",
        "noimplicitoverride": "noImplicitOverride",
        "noimplicitreturns": "noImplicitReturns",
        "nofallthroughcasesinswitch": "noFallthroughCasesInSwitch",
        "usedefineforclassfields": "useDefineForClassFields",
        "esmoduleinterop": "esModuleInterop",
        "allowsyntheticdefaultimports": "allowSyntheticDefaultImports",
        "resolvejsonmodule": "resolveJsonModule",
        "isolatedmodules": "isolatedModules",
        "verbatimmodulesyntax": "verbatimModuleSyntax",
        "nolib": "noLib",
        "allowunreachablecode": "allowUnreachableCode",
        "allowunusedlabels": "allowUnusedLabels",
        "skipdefaultlibcheck": "skipDefaultLibCheck",
        "skiplibcheck": "skipLibCheck",
    }
    for dkey, tskey in bool_map.items():
        if dkey in directives:
            bv = _parse_bool(directives[dkey])
            if bv is not None:
                opts[tskey] = bv

    if "jsximportsource" in directives:
        opts["jsxImportSource"] = _pick_option_value(directives["jsximportsource"])
    if "jsxfactory" in directives:
        opts["jsxFactory"] = _pick_option_value(directives["jsxfactory"])
    if "jsxfragmentfactory" in directives:
        opts["jsxFragmentFactory"] = _pick_option_value(directives["jsxfragmentfactory"])

    return ParsedOfficialCase(rel, category, sha, files, opts)


def _first_line(text: str, max_len: int = 160) -> str:
    for ln in text.splitlines():
        s = ln.strip()
        if s:
            return s[:max_len]
    return ""


def _write_case_workspace(base: Path, case: ParsedOfficialCase, lib_dir: Path | None) -> tuple[Path, Path]:
    for rel, content in case.files.items():
        p = base / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text(content, encoding="utf-8")

    # Exclude tsconfig.json unless case explicitly provided one.
    tsconfig_path = base / "tsconfig.json"
    if "tsconfig.json" not in case.files:
        include_files = [k for k in sorted(case.files.keys()) if k.endswith((".ts", ".tsx", ".mts", ".cts", ".d.ts"))]
        tsconfig_obj = {
            "compilerOptions": case.compiler_options,
            "files": include_files,
        }
        tsconfig_path.write_text(json.dumps(tsconfig_obj), encoding="utf-8")

    lib_line = f'lib_dir = "{lib_dir.as_posix()}"\n' if lib_dir is not None else ""
    mimir_toml = base / "mimir.toml"
    mimir_toml.write_text(
        "[workspace]\n"
        'include = ["**/*"]\n'
        'ignore = [".git/**", "node_modules/**"]\n'
        "respect_gitignore = false\n"
        "threads = 1\n\n"
        "[check]\n"
        'tsconfig = "tsconfig.json"\n'
        "svelte = false\n"
        "astro = false\n"
        "jsx = true\n"
        "skip_lib_check = true\n"
        "warnings_as_errors = false\n"
        + lib_line,
        encoding="utf-8",
    )
    return tsconfig_path, mimir_toml


def _run_one_case(
    case: ParsedOfficialCase,
    mimir_bin: Path,
    tsgo_bin: Path,
    lib_dir: Path | None,
    cached_oracle: dict[str, Any] | None,
    timeout_s: float,
    mmap_torture: bool,
    tmp_root: str,
) -> tuple[EvalResult, dict[str, Any] | None]:
    t0 = time.perf_counter()
    with tempfile.TemporaryDirectory(prefix="tsconf_", dir=tmp_root) as td:
        base = Path(td)
        tsconfig_path, mimir_toml = _write_case_workspace(base, case, lib_dir)

        oracle_out: dict[str, Any] | None = cached_oracle
        new_oracle_entry: dict[str, Any] | None = None

        if oracle_out is None:
            try:
                r = subprocess.run(
                    [str(tsgo_bin), "--noEmit", "-p", str(tsconfig_path)],
                    cwd=base,
                    capture_output=True,
                    text=True,
                    timeout=timeout_s,
                )
                combined = (r.stdout or "") + "\n" + (r.stderr or "")
                codes = sorted(set(f"TS{m}" for m in TS_CODE_RE.findall(combined)))
                # Option-level errors (TS5xxx) indicate an unsupported tsgo option combination, not a type-checker test.
                has_opt_err = any(c.startswith("TS5") for c in codes)
                oracle_out = {
                    "err": r.returncode != 0,
                    "codes": codes,
                    "snippet": _first_line(combined),
                    "opt_err": has_opt_err,
                }
                new_oracle_entry = oracle_out
            except subprocess.TimeoutExpired:
                oracle_out = {"err": False, "codes": ["TIMEOUT"], "snippet": "tsgo timeout", "opt_err": True}
                new_oracle_entry = oracle_out

        if oracle_out.get("opt_err"):
            return (
                EvalResult(
                    rel_path=case.rel_path,
                    category=case.category,
                    status="SKIP_TSGO_OPT",
                    tsgo_err=bool(oracle_out["err"]),
                    mimir_err=False,
                    mimir_rc=0,
                    tsgo_codes=list(oracle_out.get("codes", [])),
                    tsgo_snippet=str(oracle_out.get("snippet", "")),
                    elapsed_ms=(time.perf_counter() - t0) * 1000.0,
                ),
                new_oracle_entry,
            )

        env = os.environ.copy()
        if mmap_torture:
            env["GLIBC_TUNABLES"] = "glibc.malloc.mmap_threshold=64"

        try:
            mr = subprocess.run(
                [str(mimir_bin), "check", "--config", str(mimir_toml), "--threads", "1"],
                cwd=base,
                capture_output=True,
                text=True,
                timeout=timeout_s,
                env=env,
            )
        except subprocess.TimeoutExpired:
            return (
                EvalResult(
                    rel_path=case.rel_path,
                    category=case.category,
                    status="TIMEOUT",
                    tsgo_err=bool(oracle_out["err"]),
                    mimir_err=False,
                    mimir_rc=-999,
                    tsgo_codes=list(oracle_out.get("codes", [])),
                    tsgo_snippet=str(oracle_out.get("snippet", "")),
                    mimir_snippet="mimir timeout",
                    elapsed_ms=(time.perf_counter() - t0) * 1000.0,
                ),
                new_oracle_entry,
            )

        elapsed_ms = (time.perf_counter() - t0) * 1000.0
        m_out = (mr.stdout or "") + "\n" + (mr.stderr or "")
        if mr.returncode < 0 or mr.returncode >= 128:
            return (
                EvalResult(
                    rel_path=case.rel_path,
                    category=case.category,
                    status="CRASH",
                    tsgo_err=bool(oracle_out["err"]),
                    mimir_err=True,
                    mimir_rc=mr.returncode,
                    tsgo_codes=list(oracle_out.get("codes", [])),
                    mimir_snippet=f"rc={mr.returncode} {_first_line(m_out)}",
                    elapsed_ms=elapsed_ms,
                ),
                new_oracle_entry,
            )

        m_codes = sorted(set(f"{c}:{name}" for c, name in MIMIR_DIAG_RE.findall(m_out)))
        m_err = mr.returncode != 0
        t_err = bool(oracle_out["err"])

        if m_err == t_err:
            status = "PASS"
        elif m_err and not t_err:
            status = "FP"
        else:
            status = "FN"

        return (
            EvalResult(
                rel_path=case.rel_path,
                category=case.category,
                status=status,
                tsgo_err=t_err,
                mimir_err=m_err,
                mimir_rc=mr.returncode,
                tsgo_codes=list(oracle_out.get("codes", [])),
                mimir_codes=m_codes,
                tsgo_snippet=str(oracle_out.get("snippet", "")),
                mimir_snippet=_first_line(m_out),
                elapsed_ms=elapsed_ms,
            ),
            new_oracle_entry,
        )


def main() -> int:
    ap = argparse.ArgumentParser(description="Official Microsoft TS conformance differential runner for mimir check")
    ap.add_argument("--mimir", type=Path, default=DEFAULT_MIMIR_BIN)
    ap.add_argument("--tsgo", type=Path, default=DEFAULT_TSGO_BIN)
    ap.add_argument("--conformance-dir", type=Path, default=DEFAULT_CONFORMANCE_DIR)
    ap.add_argument("--lib-dir", type=Path, default=DEFAULT_LIB_DIR)
    ap.add_argument("--no-lib-dir", action="store_true", help="Use built-in prelude instead of bundled TS libs")
    ap.add_argument("--profile", choices=("core", "all"), default="core")
    ap.add_argument("--category", default="", help="Filter by top-level category prefix (comma-separated)")
    ap.add_argument("--limit", type=int, default=0, help="Limit number of evaluated cases (0 = all)")
    ap.add_argument("--workers", type=int, default=min(12, os.cpu_count() or 4))
    ap.add_argument("--timeout", type=float, default=8.0)
    ap.add_argument("--oracle-cache", type=Path, default=DEFAULT_ORACLE_CACHE)
    ap.add_argument("--no-oracle-cache", action="store_true")
    ap.add_argument("--mmap-torture", action="store_true", help="Run mimir with GLIBC_TUNABLES=glibc.malloc.mmap_threshold=64")
    ap.add_argument("--report", type=Path, default=None, help="Write full JSON report to path")
    ap.add_argument("--top", type=int, default=20, help="Top N clusters to print")
    args = ap.parse_args()

    if not args.conformance_dir.is_dir():
        print(f"error: official conformance dir not found: {args.conformance_dir}", file=sys.stderr)
        print("hint: git -C references/typescript sparse-checkout add /tests/cases/conformance", file=sys.stderr)
        return 2
    if not args.mimir.is_file():
        print(f"error: mimir binary not found: {args.mimir}", file=sys.stderr)
        return 2
    if not args.tsgo.is_file():
        print(f"error: tsgo binary not found: {args.tsgo}", file=sys.stderr)
        return 2

    tsgo_ver = subprocess.run([str(args.tsgo), "--version"], capture_output=True, text=True).stdout.strip()
    lib_dir = None if args.no_lib_dir else (args.lib_dir if args.lib_dir.is_dir() else None)

    raw_paths = sorted(
        p for p in args.conformance_dir.rglob("*")
        if p.is_file() and p.suffix in (".ts", ".tsx")
    )

    cat_filters = [c.strip().lower() for c in args.category.split(",") if c.strip()]
    cases: list[ParsedOfficialCase] = []
    skip_reasons: collections.Counter[str] = collections.Counter()

    for p in raw_paths:
        c = parse_official_test(args.conformance_dir, p, args.profile)
        if cat_filters and not any(c.category.lower().startswith(cf) for cf in cat_filters):
            continue
        if c.skip_reason:
            skip_reasons[c.skip_reason] += 1
            continue
        cases.append(c)

    if args.limit > 0:
        cases = cases[: args.limit]

    oracle_cache: dict[str, dict[str, Any]] = {}
    if not args.no_oracle_cache and args.oracle_cache.is_file():
        try:
            loaded = json.loads(args.oracle_cache.read_text(encoding="utf-8"))
            if isinstance(loaded, dict) and loaded.get("_tsgo_version") == tsgo_ver:
                oracle_cache = loaded.get("entries", {})
        except Exception:
            oracle_cache = {}

    tmp_root = "/dev/shm" if Path("/dev/shm").is_dir() else tempfile.gettempdir()
    t_start = time.perf_counter()

    results: list[EvalResult] = []
    cache_dirty = False

    def _cache_key(c: ParsedOfficialCase) -> str:
        opts_hash = hashlib.sha256(json.dumps(c.compiler_options, sort_keys=True).encode()).hexdigest()[:12]
        return f"{c.rel_path}|{c.sha256}|{opts_hash}"

    with concurrent.futures.ThreadPoolExecutor(max_workers=args.workers) as pool:
        futs = []
        for c in cases:
            ck = _cache_key(c)
            futs.append(
                (
                    ck,
                    pool.submit(
                        _run_one_case,
                        c,
                        args.mimir,
                        args.tsgo,
                        lib_dir,
                        oracle_cache.get(ck),
                        args.timeout,
                        args.mmap_torture,
                        tmp_root,
                    ),
                )
            )
        for ck, fut in futs:
            res, new_entry = fut.result()
            results.append(res)
            if new_entry is not None:
                oracle_cache[ck] = new_entry
                cache_dirty = True

    if cache_dirty and not args.no_oracle_cache:
        args.oracle_cache.parent.mkdir(parents=True, exist_ok=True)
        tmp_cache = args.oracle_cache.with_suffix(".tmp")
        tmp_cache.write_text(
            json.dumps({"_tsgo_version": tsgo_ver, "entries": oracle_cache}),
            encoding="utf-8",
        )
        tmp_cache.replace(args.oracle_cache)

    elapsed = time.perf_counter() - t_start

    # Tally metrics
    opt_skipped = [r for r in results if r.status == "SKIP_TSGO_OPT"]
    evaluated = [r for r in results if r.status != "SKIP_TSGO_OPT"]
    passed = [r for r in evaluated if r.status == "PASS"]
    fps = [r for r in evaluated if r.status == "FP"]
    fns = [r for r in evaluated if r.status == "FN"]
    crashes = [r for r in evaluated if r.status == "CRASH"]
    timeouts = [r for r in evaluated if r.status == "TIMEOUT"]

    total = len(evaluated)
    pct = (100.0 * len(passed) / total) if total else 0.0

    print(
        f"official_ts_conformance | profile={args.profile} | workers={args.workers} | "
        f"elapsed={elapsed:.2f}s | mmap_torture={args.mmap_torture}"
    )
    print(
        f"TOTAL: {len(passed)}/{total} ({pct:.2f}%) | "
        f"FP={len(fps)} FN={len(fns)} CRASH={len(crashes)} TIMEOUT={len(timeouts)} | "
        f"skipped_harness={sum(skip_reasons.values())} skipped_tsgo_opt={len(opt_skipped)}"
    )

    # Per-category table sorted by total failures descending
    cat_stats: dict[str, dict[str, int]] = collections.defaultdict(
        lambda: {"total": 0, "pass": 0, "fp": 0, "fn": 0, "crash": 0, "timeout": 0}
    )
    for r in evaluated:
        st = cat_stats[r.category]
        st["total"] += 1
        st[r.status.lower()] += 1

    print("\nCategory Breakdown (sorted by failures):")
    print(f"{'Category':<24} {'Pass/Total':>12} {'Rate':>7} {'FP':>5} {'FN':>5} {'CRASH':>6} {'TO':>4}")
    print("-" * 68)
    for cat, st in sorted(
        cat_stats.items(),
        key=lambda kv: (kv[1]["total"] - kv[1]["pass"], kv[1]["total"]),
        reverse=True,
    ):
        rate = 100.0 * st["pass"] / st["total"] if st["total"] else 0.0
        print(
            f"{cat:<24} {st['pass']:>5}/{st['total']:<6} {rate:>6.1f}% "
            f"{st['fp']:>5} {st['fn']:>5} {st['crash']:>6} {st['timeout']:>4}"
        )

    # Top FN clusters by tsgo TSxxxx code
    fn_code_counts: collections.Counter[str] = collections.Counter()
    fn_code_examples: dict[str, list[str]] = collections.defaultdict(list)
    for r in fns:
        for code in r.tsgo_codes or ["NO_CODE"]:
            fn_code_counts[code] += 1
            if len(fn_code_examples[code]) < 3:
                fn_code_examples[code].append(f"{r.rel_path} :: {r.tsgo_snippet}")

    print(f"\nTop-{args.top} FN Clusters (tsgo errors missed by mimir):")
    for code, cnt in fn_code_counts.most_common(args.top):
        ex = fn_code_examples[code][0] if fn_code_examples[code] else ""
        print(f"  {code:<10} {cnt:>4}x  | {ex[:110]}")

    # Top FP clusters by mimir code
    fp_code_counts: collections.Counter[str] = collections.Counter()
    fp_code_examples: dict[str, list[str]] = collections.defaultdict(list)
    for r in fps:
        for code in r.mimir_codes or ["NO_CODE"]:
            fp_code_counts[code] += 1
            if len(fp_code_examples[code]) < 3:
                fp_code_examples[code].append(f"{r.rel_path} :: {r.mimir_snippet}")

    print(f"\nTop-{args.top} FP Clusters (mimir false positives where tsgo=0):")
    for code, cnt in fp_code_counts.most_common(args.top):
        ex = fp_code_examples[code][0] if fp_code_examples[code] else ""
        print(f"  {code:<32} {cnt:>4}x  | {ex[:95]}")

    if crashes:
        print("\nCRASHES (P0):")
        for r in crashes[:20]:
            print(f"  {r.rel_path}: {r.mimir_snippet}")
    if timeouts:
        print("\nTIMEOUTS (P0):")
        for r in timeouts[:20]:
            print(f"  {r.rel_path}: {r.mimir_snippet}")

    if args.report:
        args.report.parent.mkdir(parents=True, exist_ok=True)
        payload = {
            "profile": args.profile,
            "tsgo_version": tsgo_ver,
            "total": total,
            "pass": len(passed),
            "pass_rate_pct": round(pct, 3),
            "fp": len(fps),
            "fn": len(fns),
            "crash": len(crashes),
            "timeout": len(timeouts),
            "skipped_harness": dict(skip_reasons),
            "skipped_tsgo_opt": len(opt_skipped),
            "categories": dict(cat_stats),
            "fn_clusters": [
                {"code": c, "count": n, "examples": fn_code_examples[c]}
                for c, n in fn_code_counts.most_common(50)
            ],
            "fp_clusters": [
                {"code": c, "count": n, "examples": fp_code_examples[c]}
                for c, n in fp_code_counts.most_common(50)
            ],
            "failures": [
                {
                    "rel_path": r.rel_path,
                    "category": r.category,
                    "status": r.status,
                    "tsgo_codes": r.tsgo_codes,
                    "mimir_codes": r.mimir_codes,
                    "tsgo_snippet": r.tsgo_snippet,
                    "mimir_snippet": r.mimir_snippet,
                }
                for r in evaluated
                if r.status != "PASS"
            ],
        }
        args.report.write_text(json.dumps(payload, indent=2), encoding="utf-8")
        print(f"\nWrote full JSON report: {args.report}")

    return 0 if (not crashes and not timeouts) else 1


if __name__ == "__main__":
    raise SystemExit(main())
